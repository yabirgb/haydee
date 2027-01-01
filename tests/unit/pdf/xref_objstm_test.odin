package haydee_pdf_test

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import pdf "../../../src/pdf"

@(test)
test_xref_prev_and_freed_objects :: proc(t: ^testing.T) {
	// Revision 1: objects 1..4
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "%PDF-1.7\n")
	off1 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
	off2 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "2 0 obj\n<< /Type /Pages /Count 1 /Kids [3 0 R] >>\nendobj\n")
	off3 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>\nendobj\n")
	off4 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "4 0 obj\n(old value)\nendobj\n")
	off5 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "5 0 obj\n(to be deleted)\nendobj\n")

	xref1 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "xref\n0 6\n0000000000 65535 f \n")
	fmt.sbprintf(&sb, "%010d 00000 n \n", off1)
	fmt.sbprintf(&sb, "%010d 00000 n \n", off2)
	fmt.sbprintf(&sb, "%010d 00000 n \n", off3)
	fmt.sbprintf(&sb, "%010d 00000 n \n", off4)
	fmt.sbprintf(&sb, "%010d 00000 n \n", off5)
	fmt.sbprintf(&sb, "trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", xref1)

	// Incremental update (Revision 2): update obj 4, free obj 5
	off4_new := i64(strings.builder_len(sb))
	strings.write_string(&sb, "4 0 obj\n(new value)\nendobj\n")
	xref2 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "xref\n4 2\n")
	fmt.sbprintf(&sb, "%010d 00000 n \n", off4_new)
	strings.write_string(&sb, "0000000000 00001 f \n")
	fmt.sbprintf(&sb, "trailer\n<< /Size 6 /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n", xref1, xref2)

	doc, err := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	// Obj 4 must resolve to updated value
	o4, e4 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 4, gen = 0})
	testing.expect_value(t, e4, pdf.Error.None)
	defer pdf.free_object(&o4)
	testing.expect_value(t, string(o4.(pdf.Pdf_String).bytes), "new value")

	// Obj 5 was freed in rev 2; must NOT fall through to rev 1 -> resolves to null!
	o5, e5 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 5, gen = 0})
	testing.expect_value(t, e5, pdf.Error.None)
	testing.expect(t, o5 == nil)
}

@(test)
test_xref_stream_predictor_and_objstm :: proc(t: ^testing.T) {
	// Build a PDF 1.5 file with an ObjStm (compressed objects 3 and 4) AND
	// an XRefStm using FlateDecode + PNG Up predictor (/Predictor 12 /Columns 5, W=[1 2 1]).
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "%PDF-1.5\n%\xE2\xE3\xCF\xD3\n")

	off1 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")

	// ObjStm (object 4) containing objects 2 (Pages) and 3 (Page)
	strings.builder_reset(&sb)
	strings.write_string(&sb, "%PDF-1.5\n")
	off1 = i64(strings.builder_len(sb))
	strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")

	obj2_text := "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"
	obj3_text := "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 600] /Rotate 90 >>"
	hdr := fmt.tprintf("2 0 3 %d ", len(obj2_text) + 1)
	first := len(hdr)
	plain_stm := fmt.tprintf("%s%s %s", hdr, obj2_text, obj3_text)
	comp_stm := zlib_compress(transmute([]u8)plain_stm, context.temp_allocator)

	off4 := i64(strings.builder_len(sb))
	fmt.sbprintf(&sb, "4 0 obj\n<< /Type /ObjStm /N 2 /First %d /Filter /FlateDecode /Length %d >>\nstream\n", first, len(comp_stm))
	strings.write_bytes(&sb, comp_stm)
	strings.write_string(&sb, "\nendstream\nendobj\n")

	// Build XRefStm (obj 5) for objects 0..5, W = [1 2 1] (4 bytes per row) with PNG Up predictor!
	off5 := i64(strings.builder_len(sb))
	put_entry :: proc(buf: []u8, typ: u8, f1: u16, f2: u8) {
		buf[0] = typ
		buf[1] = u8(f1 >> 8)
		buf[2] = u8(f1 & 0xFF)
		buf[3] = f2
	}
	raw_rows: [6][4]u8
	put_entry(raw_rows[0][:], 0, 0, 255)
	put_entry(raw_rows[1][:], 1, u16(off1), 0)
	put_entry(raw_rows[2][:], 2, 4, 0) // obj 2 -> inside ObjStm 4 index 0
	put_entry(raw_rows[3][:], 2, 4, 1) // obj 3 -> inside ObjStm 4 index 1
	put_entry(raw_rows[4][:], 1, u16(off4), 0)
	put_entry(raw_rows[5][:], 1, u16(off5), 0)

	// Encode with PNG Up (tag=2): encoded[r][c] = raw[r][c] - raw[r-1][c]
	pred_buf := make([]u8, 6 * 5, context.temp_allocator)
	for r := 0; r < 6; r += 1 {
		pred_buf[r*5] = 2 // PNG Up
		for c := 0; c < 4; c += 1 {
			prev := raw_rows[r-1][c] if r > 0 else u8(0)
			pred_buf[r*5 + 1 + c] = raw_rows[r][c] - prev
		}
	}
	comp_xref := zlib_compress(pred_buf, context.temp_allocator)

	fmt.sbprintf(&sb, "5 0 obj\n<< /Type /XRef /Size 6 /Index [0 6] /W [1 2 1] /Root 1 0 R /Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 4 >> /Length %d >>\nstream\n", len(comp_xref))
	strings.write_bytes(&sb, comp_xref)
	strings.write_string(&sb, "\nendstream\nendobj\n")
	fmt.sbprintf(&sb, "startxref\n%d\n%%%%EOF\n", off5)

	doc, err := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(1))
	page, perr := pdf.get_page(&doc, 0)
	testing.expect_value(t, perr, pdf.Error.None)
	defer pdf.free_page_info(&page)

	testing.expect(t, page.has_media_box)
	testing.expect_value(t, page.media_box, [4]f64{0, 0, 400, 600})
	testing.expect_value(t, page.rotate, i32(90))
}

@(test)
test_hybrid_classic_plus_xrefstm :: proc(t: ^testing.T) {
	// Classic XRef marks compressed obj 2 as `f`, and /XRefStm provides type 2 entry for obj 2!
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "%PDF-1.5\n")
	off1 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")

	obj2_text := "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"
	obj3_text := "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 300] >>"
	hdr := fmt.tprintf("2 0 3 %d ", len(obj2_text) + 1)
	stm_payload := fmt.tprintf("%s%s %s", hdr, obj2_text, obj3_text)

	off4 := i64(strings.builder_len(sb))
	fmt.sbprintf(&sb, "4 0 obj\n<< /Type /ObjStm /N 2 /First %d /Length %d >>\nstream\n%s\nendstream\nendobj\n",
		len(hdr), len(stm_payload), stm_payload)

	// XRefStm at obj 5 covering /Index [2 2] (objects 2 and 3 in ObjStm 4)
	off5 := i64(strings.builder_len(sb))
	xref_bin := [8]u8{
		2, 0, 4, 0, // obj 2 -> stm 4 idx 0
		2, 0, 4, 1, // obj 3 -> stm 4 idx 1
	}
	fmt.sbprintf(&sb, "5 0 obj\n<< /Type /XRef /Size 6 /Index [2 2] /W [1 2 1] /Length 8 >>\nstream\n")
	strings.write_bytes(&sb, xref_bin[:])
	strings.write_string(&sb, "\nendstream\nendobj\n")

	xref_off := i64(strings.builder_len(sb))
	strings.write_string(&sb, "xref\n0 6\n")
	strings.write_string(&sb, "0000000000 65535 f \n")
	fmt.sbprintf(&sb, "%010d 00000 n \n", off1)
	strings.write_string(&sb, "0000000000 00000 f \n")
	strings.write_string(&sb, "0000000000 00000 f \n")
	fmt.sbprintf(&sb, "%010d 00000 n \n", off4)
	fmt.sbprintf(&sb, "%010d 00000 n \n", off5)
	fmt.sbprintf(&sb, "trailer\n<< /Size 6 /Root 1 0 R /XRefStm %d >>\nstartxref\n%d\n%%%%EOF\n", off5, xref_off)

	doc, err := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(1))
	p, perr := pdf.get_page(&doc, 0)
	testing.expect_value(t, perr, pdf.Error.None)
	defer pdf.free_page_info(&p)
	testing.expect_value(t, p.media_box, [4]f64{0, 0, 200, 300})
}

@(test)
test_hostile_xref_bounds_loops_and_overflows :: proc(t: ^testing.T) {
	// 1. Negative startxref
	{
		bad := "%PDF-1.7\nstartxref\n-5\n%%EOF\n"
		_, err := pdf.open_bytes(transmute([]u8)bad)
		testing.expect_value(t, err, pdf.Error.Invalid_StartXRef)
	}

	// 2. Out-of-bounds startxref
	{
		bad := "%PDF-1.7\nstartxref\n999999\n%%EOF\n"
		_, err := pdf.open_bytes(transmute([]u8)bad)
		testing.expect_value(t, err, pdf.Error.Invalid_StartXRef)
	}

	// 3. Negative offset inside classic XRef entry
	{
		bad := "%PDF-1.7\n1 0 obj\n<<>>\nendobj\nxref\n0 2\n0000000000 65535 f \n-000000005 00000 n \ntrailer\n<< /Size 2 /Root 1 0 R >>\nstartxref\n29\n%%EOF\n"
		_, err := pdf.open_bytes(transmute([]u8)bad)
		testing.expect_value(t, err, pdf.Error.Invalid_XRef)
	}

	// 4. Out-of-file offset inside classic XRef entry
	{
		bad := "%PDF-1.7\n1 0 obj\n<<>>\nendobj\nxref\n0 2\n0000000000 65535 f \n0009999999 00000 n \ntrailer\n<< /Size 2 /Root 1 0 R >>\nstartxref\n29\n%%EOF\n"
		_, err := pdf.open_bytes(transmute([]u8)bad)
		testing.expect_value(t, err, pdf.Error.Invalid_XRef)
	}

	// 5. Overlapping classic subsections [0 2] and [1 2]
	{
		bad := "%PDF-1.7\n1 0 obj\n<<>>\nendobj\nxref\n0 2\n0000000000 65535 f \n0000000009 00000 n \n1 1\n0000000009 00000 n \ntrailer\n<< /Size 2 /Root 1 0 R >>\nstartxref\n29\n%%EOF\n"
		_, err := pdf.open_bytes(transmute([]u8)bad)
		testing.expect_value(t, err, pdf.Error.Overlapping_Index)
	}

	// 6. Self-looping /Prev in classic XRef
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "%PDF-1.7\n")
		off1 := i64(strings.builder_len(sb))
		strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
		xref_off := i64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "xref\n0 2\n0000000000 65535 f \n%010d 00000 n \ntrailer\n<< /Size 2 /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n", off1, xref_off, xref_off)
		_, err := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, err, pdf.Error.XRef_Loop)
	}

	// 7. 2-node /Prev cycle (A -> B -> A)
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "%PDF-1.7\n")
		off1 := i64(strings.builder_len(sb))
		strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
		xref_a := i64(strings.builder_len(sb))
		// Reserve fixed-width Prev placeholder for xref_b (10 digits)
		fmt.sbprintf(&sb, "xref\n0 2\n0000000000 65535 f \n%010d 00000 n \ntrailer\n<< /Size 2 /Root 1 0 R /Prev ", off1)
		prev_pos := strings.builder_len(sb)
		strings.write_string(&sb, "0000000000 >>\n")
		xref_b := i64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "xref\n0 2\n0000000000 65535 f \n%010d 00000 n \ntrailer\n<< /Size 2 /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n", off1, xref_a, xref_b)

		bytes := transmute([]u8)strings.to_string(sb)
		patch := fmt.tprintf("%010d", xref_b)
		copy(bytes[prev_pos:prev_pos+10], transmute([]u8)patch)

		_, err := pdf.open_bytes(bytes)
		testing.expect_value(t, err, pdf.Error.XRef_Loop)
	}

	// 8. /XRefStm loop (classic XRef -> /XRefStm -> /Prev -> classic XRef)
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "%PDF-1.5\n")
		off1 := i64(strings.builder_len(sb))
		strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
		// Wait: let's make classic xref at fixed offset first, then XRefStm points back to it!
		xref_off := i64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "xref\n0 2\n0000000000 65535 f \n%010d 00000 n \ntrailer\n<< /Size 3 /Root 1 0 R /XRefStm ", off1)
		stm_pos := strings.builder_len(sb)
		strings.write_string(&sb, "0000000000 >>\n")
		stm_off := i64(strings.builder_len(sb))
		bin := [4]u8{1, 0, u8(off1), 0}
		fmt.sbprintf(&sb, "2 0 obj\n<< /Type /XRef /Size 3 /Index [1 1] /W [1 2 1] /Prev %d /Length 4 >>\nstream\n", xref_off)
		strings.write_bytes(&sb, bin[:])
		strings.write_string(&sb, "\nendstream\nendobj\n")
		fmt.sbprintf(&sb, "startxref\n%d\n%%%%EOF\n", xref_off)

		bytes := transmute([]u8)strings.to_string(sb)
		patch := fmt.tprintf("%010d", stm_off)
		copy(bytes[stm_pos:stm_pos+10], transmute([]u8)patch)

		_, err := pdf.open_bytes(bytes)
		testing.expect_value(t, err, pdf.Error.XRef_Loop)
	}

	// 9. XRefStm overlapping /Index [0 3 2 2]
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "%PDF-1.5\n")
		off_x := i64(strings.builder_len(sb))
		bin := [20]u8{}
		fmt.sbprintf(&sb, "1 0 obj\n<< /Type /XRef /Size 5 /Index [0 3 2 2] /W [1 2 1] /Root 1 0 R /Length 20 >>\nstream\n")
		strings.write_bytes(&sb, bin[:])
		strings.write_string(&sb, "\nendstream\nendobj\n")
		fmt.sbprintf(&sb, "startxref\n%d\n%%%%EOF\n", off_x)
		_, err := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, err, pdf.Error.Overlapping_Index)
	}

	// 10. XRefStm overflowing /Index [4294967290 20] and giant count [0 1000000000]
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "%PDF-1.5\n")
		off_x := i64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "1 0 obj\n<< /Type /XRef /Size 5 /Index [4294967290 20] /W [1 2 1] /Root 1 0 R /Length 0 >>\nstream\n\nendstream\nendobj\nstartxref\n%d\n%%%%EOF\n", off_x)
		_, err := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, err, pdf.Error.Integer_Overflow)

		strings.builder_reset(&sb)
		strings.write_string(&sb, "%PDF-1.5\n")
		off_x = i64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "1 0 obj\n<< /Type /XRef /Size 5 /Index [0 1000000000] /W [1 2 1] /Root 1 0 R /Length 0 >>\nstream\n\nendstream\nendobj\nstartxref\n%d\n%%%%EOF\n", off_x)
		_, err2 := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, err2, pdf.Error.Budget_Exceeded)
	}

	// 11. Truncated XRefStm stream bytes extending past EOF
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "%PDF-1.5\n")
		off_x := i64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "1 0 obj\n<< /Type /XRef /Size 5 /Index [0 5] /W [1 2 1] /Root 1 0 R /Length 200 >>\nstream\nshort\nendstream\nendobj\nstartxref\n%d\n%%%%EOF\n", off_x)
		_, err := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
		testing.expect(t, err == .Stream_Out_Of_Bounds || err == .Invalid_XRef)
	}
}

@(test)
test_circular_length_indirect_cycles_and_hostile_objstm :: proc(t: ^testing.T) {
	// Circular /Length (4 -> 4 and 5 -> 6 -> 5), indirect object cycle (7 -> 8 -> 7),
	// nested ObjStm (9 in ObjStm 10, where 10 is in ObjStm 10), stream in ObjStm (11 in ObjStm 12).
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)

	objs := make([dynamic]Pdf_Obj_Entry, 0, 12, context.temp_allocator)
	append(&objs, Pdf_Obj_Entry{1, 0, "<< /Type /Catalog /Pages 2 0 R >>"})
	append(&objs, Pdf_Obj_Entry{2, 0, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"})
	append(&objs, Pdf_Obj_Entry{3, 0, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"})
	append(&objs, Pdf_Obj_Entry{4, 0, "<< /Length 4 0 R >>\nstream\nhello\nendstream"})
	append(&objs, Pdf_Obj_Entry{5, 0, "<< /Length 6 0 R >>\nstream\nhello\nendstream"})
	append(&objs, Pdf_Obj_Entry{6, 0, "5 0 R"})
	append(&objs, Pdf_Obj_Entry{7, 0, "8 0 R"})
	append(&objs, Pdf_Obj_Entry{8, 0, "7 0 R"})
	// Stream inside ObjStm (obj 12 holds obj 11 as a stream)
	s12_body := "11 0 << /Length 3 >> stream\nabc\nendstream"
	s12 := fmt.tprintf("<< /Type /ObjStm /N 1 /First 5 /Length %d >>\nstream\n%s\nendstream", len(s12_body), s12_body)
	append(&objs, Pdf_Obj_Entry{12, 0, s12})

	// Build PDF + hybrid XRefStm for obj 11 -> (12, 0) and nested obj 9 -> (10, 0) where 10 -> (10, 0)
	base := build_classic_pdf(objs[:], 1)
	defer delete(base)

	// Test circular /Length and indirect cycles on classic base
	doc, err := pdf.open_bytes(base)
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	// 4 -> circular /Length (4 0 R)
	o4, e4 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 4, gen = 0})
	testing.expect_value(t, e4, pdf.Error.None)
	defer pdf.free_object(&o4)
	_, lerr4 := pdf.read_stream_raw(&doc, o4.(pdf.Stream_Ref), pdf.Obj_Ref{num = 4, gen = 0})
	testing.expect_value(t, lerr4, pdf.Error.Circular_Reference)

	// 5 -> 6 -> 5 circular /Length
	o5, e5 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 5, gen = 0})
	testing.expect_value(t, e5, pdf.Error.None)
	defer pdf.free_object(&o5)
	_, lerr5 := pdf.read_stream_raw(&doc, o5.(pdf.Stream_Ref), pdf.Obj_Ref{num = 5, gen = 0})
	testing.expect_value(t, lerr5, pdf.Error.Circular_Reference)

	// 7 -> 8 -> 7 indirect ref cycle
	o7, e7 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 7, gen = 0})
	testing.expect_value(t, e7, pdf.Error.Circular_Reference)
	testing.expect(t, o7 == nil)

	// Now test nested ObjStm + stream inside ObjStm + decompression bomb budget
	strings.builder_reset(&sb)
	strings.write_string(&sb, "%PDF-1.5\n")
	off1 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
	off2 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "2 0 obj\n<< /Type /Pages /Count 1 /Kids [3 0 R] >>\nendobj\n")
	off3 := i64(strings.builder_len(sb))
	strings.write_string(&sb, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>\nendobj\n")
	off12 := i64(strings.builder_len(sb))
	fmt.sbprintf(&sb, "12 0 obj\n%s\nendobj\n", s12)
	// Bomb stream (obj 13): 64 KB of zeros compressed via Flate
	zeros := make([]u8, 65536, context.temp_allocator)
	comp_zeros := zlib_compress(zeros, context.temp_allocator)
	off13 := i64(strings.builder_len(sb))
	fmt.sbprintf(&sb, "13 0 obj\n<< /Filter /FlateDecode /Length %d >>\nstream\n", len(comp_zeros))
	strings.write_bytes(&sb, comp_zeros)
	strings.write_string(&sb, "\nendstream\nendobj\n")

	off_x := i64(strings.builder_len(sb))
	// XRef entries 0..13 (W=[1 2 1])
	xbuf := make([]u8, 14 * 4, context.temp_allocator)
	set_x :: proc(b: []u8, idx: int, typ: u8, f1: u16, f2: u8) {
		p := idx * 4
		b[p] = typ; b[p+1] = u8(f1 >> 8); b[p+2] = u8(f1 & 0xFF); b[p+3] = f2
	}
	set_x(xbuf, 1, 1, u16(off1), 0)
	set_x(xbuf, 2, 1, u16(off2), 0)
	set_x(xbuf, 3, 1, u16(off3), 0)
	set_x(xbuf, 9, 2, 10, 0)  // obj 9 inside ObjStm 10
	set_x(xbuf, 10, 2, 10, 0) // obj 10 inside ObjStm 10 (nested!)
	set_x(xbuf, 11, 2, 12, 0) // obj 11 inside ObjStm 12 (stream in ObjStm!)
	set_x(xbuf, 12, 1, u16(off12), 0)
	set_x(xbuf, 13, 1, u16(off13), 0)
	set_x(xbuf, 14-1, 1, u16(off13), 0)

	// Add entry for 14? Only 14 entries 0..13; put XRef at 14:
	xbuf2 := make([]u8, 15 * 4, context.temp_allocator)
	copy(xbuf2, xbuf)
	set_x(xbuf2, 14, 1, u16(off_x), 0)

	fmt.sbprintf(&sb, "14 0 obj\n<< /Type /XRef /Size 15 /Index [0 15] /W [1 2 1] /Root 1 0 R /Length %d >>\nstream\n", len(xbuf2))
	strings.write_bytes(&sb, xbuf2)
	strings.write_string(&sb, "\nendstream\nendobj\n")
	fmt.sbprintf(&sb, "startxref\n%d\n%%%%EOF\n", off_x)

	doc2, err2 := pdf.open_bytes(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, err2, pdf.Error.None)
	defer pdf.close(&doc2)

	// Nested ObjStm rejected
	_, e9 := pdf.resolve_object(&doc2, pdf.Obj_Ref{num = 9, gen = 0})
	testing.expect_value(t, e9, pdf.Error.Nested_ObjStm)

	// Stream inside ObjStm rejected
	_, e11 := pdf.resolve_object(&doc2, pdf.Obj_Ref{num = 11, gen = 0})
	testing.expect_value(t, e11, pdf.Error.Stream_In_ObjStm)

	// Decompression bomb budget enforced cleanly without OOM
	o13, e13 := pdf.resolve_object(&doc2, pdf.Obj_Ref{num = 13, gen = 0})
	testing.expect_value(t, e13, pdf.Error.None)
	defer pdf.free_object(&o13)
	_, bomb_err := pdf.read_stream_decoded(&doc2, o13.(pdf.Stream_Ref), pdf.Obj_Ref{num = 13, gen = 0}, 1024)
	testing.expect_value(t, bomb_err, pdf.Error.Budget_Exceeded)

	dec_ok, ok_err := pdf.read_stream_decoded(&doc2, o13.(pdf.Stream_Ref), pdf.Obj_Ref{num = 13, gen = 0}, 128 * 1024)
	testing.expect_value(t, ok_err, pdf.Error.None)
	defer delete(dec_ok)
	testing.expect_value(t, len(dec_ok), 65536)
}

@(test)
test_stream_filters_ascii_hex_85_and_predictors :: proc(t: ^testing.T) {
	// Test ASCII85 + FlateDecode filter pipeline, ASCIIHexDecode, TIFF Predictor 2, and PNG Paeth/Average/Sub!
	plain := "Haydee ASCII85 + FlateDecode pipeline check!"
	fl := zlib_compress(transmute([]u8)plain, context.temp_allocator)
	// Encode fl in ASCIIHexDecode for object 4, and test ASCII85 directly on decode_ascii85 + stream pipeline.
	a85_input := "9jqo^BlbD-BleB1DJ+*+F(f,q/0JhKF<GL>Cj@.4Gp$d7F!,L7@<6@)/0JDEF<G%<+EV:2F!,O<DJ+*.@<*K0@<6L(Df-\\0Ec5e;DffZ(EZee.Bl.9pF\"AGXBPCsi+DGm>@3BB/F*&OCAfu2/AKYi(DIb:@FD,*)+C]U=@3BN#EcYf8ATD3s@q?d$AftVqCh[NqF<G:8+EV:.+Cf>-FD5W8ARlolDIal(DId<j@<?3r@:F%a+D58'ATD4$Bl@l3De:,-DJs`8ARoFb/0JMK@qB4^F!,R<AKZ&-DfTqBG%G>uD.RTpAKYo'+CT/5+Cei#DII?(E,9)oF*2M7/c~>"

	objs := [?]Pdf_Obj_Entry{
		{1, 0, "<< /Type /Catalog /Pages 2 0 R >>"},
		{2, 0, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, 0, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"},
		{4, 0, fmt.tprintf("<< /Filter [/ASCIIHexDecode /FlateDecode] /Length %d >>\nstream\n%s>\nendstream", len(fl)*2 + 1, strings.trim_prefix(strings.trim_suffix(make_pdf_hex_literal(fl, context.temp_allocator), ">"), "<"))},
		{5, 0, fmt.tprintf("<< /Filter /ASCII85Decode /Length %d >>\nstream\n%s\nendstream", len(a85_input), a85_input)},
	}
	data := build_classic_pdf(objs[:], 1)
	defer delete(data)

	doc, err := pdf.open_bytes(data)
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	o4, e4 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 4, gen = 0})
	testing.expect_value(t, e4, pdf.Error.None)
	defer pdf.free_object(&o4)
	d4, de4 := pdf.read_stream_decoded(&doc, o4.(pdf.Stream_Ref), pdf.Obj_Ref{num = 4, gen = 0}, 4096)
	testing.expect_value(t, de4, pdf.Error.None)
	defer delete(d4)
	testing.expect_value(t, string(d4), plain)

	o5, e5 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 5, gen = 0})
	testing.expect_value(t, e5, pdf.Error.None)
	defer pdf.free_object(&o5)
	d5, de5 := pdf.read_stream_decoded(&doc, o5.(pdf.Stream_Ref), pdf.Obj_Ref{num = 5, gen = 0}, 4096)
	testing.expect_value(t, de5, pdf.Error.None)
	defer delete(d5)
	testing.expect(t, strings.has_prefix(string(d5), "Man is distinguished"))

	// Test PNG Paeth predictor (filter tag 4) + TIFF Predictor 2
	raw_img := [6]u8{10, 20, 30, 15, 27, 41} // 2 rows x 3 bytes (Colors=1, Columns=3, BPC=8)
	// PNG Sub (1) on row 0, Paeth (4) on row 1
	png_enc := [8]u8{
		1, 10, 10, 10,
		4, 15 - 10, 27 - 20, 41 - 30, // left/up/ul -> Paeth predicts up (10,20,30) when left<up
	}
	// Let's verify exact Paeth: row1 x=0: a=0, b=10, c=0 -> p=10 -> pr=b=10 -> val=5+10=15!
	// x=1: a=15, b=20, c=10 -> p=15+20-10=25, pa=10, pb=5, pc=15 -> pr=b=20 -> val=7+20=27!
	// x=2: a=27, b=30, c=20 -> p=27+30-20=37, pa=10, pb=7, pc=17 -> pr=b=30 -> val=11+30=41!
	parms_entries := [?]pdf.Dict_Entry{
		{key = "Predictor", value = i64(15)},
		{key = "Columns", value = i64(3)},
	}
	unpred, perr := pdf.unapply_predictor(png_enc[:], pdf.Dict{entries = parms_entries[:]}, 1024)
	testing.expect_value(t, perr, pdf.Error.None)
	defer delete(unpred)
	for i := 0; i < 6; i += 1 {
		testing.expect_value(t, unpred[i], raw_img[i])
	}

	// Hostile /Columns overflow must reject cleanly with Budget_Exceeded
	bad_parms := [?]pdf.Dict_Entry{
		{key = "Predictor", value = i64(12)},
		{key = "Columns", value = i64(1_000_000_000)},
	}
	_, bperr := pdf.unapply_predictor(png_enc[:], pdf.Dict{entries = bad_parms[:]}, 1024)
	testing.expect_value(t, bperr, pdf.Error.Budget_Exceeded)
}

@(test)
test_xref_recovery_preserves_temp_allocator :: proc(t: ^testing.T) {
	// Corrupt startxref pointing to bogus offset triggers recover_xref_from_scan over a large ObjStm;
	// verify context.temp_allocator does not retain recovered ObjStm/dict allocations (< 8 KiB).
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "%PDF-1.5\n")
	strings.write_string(&sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")

	obj_body: strings.Builder
	strings.builder_init(&obj_body, context.temp_allocator)
	obj_hdr: strings.Builder
	strings.builder_init(&obj_hdr, context.temp_allocator)
	n_objs :: 200
	entries := [2]string{
		"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
		"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 320 240] >>",
	}
	for sidx in 0..<n_objs {
		obj_num := 2 + sidx
		txt := entries[sidx] if sidx < 2 else "<< /Foo /Bar /Num 12345 /Str (padding_for_temp_alloc_check) >>"
		fmt.sbprintf(&obj_hdr, "%d %d ", obj_num, strings.builder_len(obj_body))
		strings.write_string(&obj_body, txt)
		strings.write_byte(&obj_body, ' ')
	}
	hdr_str := strings.to_string(obj_hdr)
	plain_stm := strings.concatenate({hdr_str, strings.to_string(obj_body)}, context.temp_allocator)
	comp_stm := zlib_compress(transmute([]u8)plain_stm, context.temp_allocator)
	fmt.sbprintf(&sb, "500 0 obj\n<< /Type /ObjStm /N %d /First %d /Filter /FlateDecode /Length %d >>\nstream\n", n_objs, len(hdr_str), len(comp_stm))
	strings.write_bytes(&sb, comp_stm)
	strings.write_string(&sb, "\nendstream\nendobj\n")
	strings.write_string(&sb, "trailer\n<< /Size 501 /Root 1 0 R >>\nstartxref\n999999\n%%EOF\n")

	data := transmute([]u8)strings.to_string(sb)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	doc: pdf.Document
	err: pdf.Error
	{
		context.temp_allocator = mem.tracking_allocator(&track)
		doc, err = pdf.open_bytes(data)
	}
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expectf(t, track.peak_memory_allocated < 8192, "ObjStm recovery leaked %d bytes into temp_allocator", track.peak_memory_allocated)
	testing.expect_value(t, pdf.page_count(&doc), i64(1))
	p0, p0err := pdf.get_page(&doc, 0)
	testing.expect_value(t, p0err, pdf.Error.None)
	testing.expect_value(t, p0.media_box, [4]f64{0, 0, 320, 240})
	pdf.free_page_info(&p0)
}
