package haydee_pdf_test

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import pdf "../../../src/pdf"

@(test)
test_pages_inheritance_mediabox_cropbox_rotate_resources :: proc(t: ^testing.T) {
	// Root Pages (2): MediaBox [0 0 612 792], Rotate 90, Resources 10 0 R
	//   -> Child Pages (3): CropBox [500 700 10 20] (unnormalized!), Rotate -90 (270)
	//        -> Page (4): inherits MediaBox [0 0 612 792], CropBox [10 20 500 700], Rotate 270, Resources (from 10 0 R)
	//        -> Page (5): overrides MediaBox [0 0 300 400], Rotate 0, inline Resources << /Font << /F1 11 0 R >> >>
	//   -> Child Page (6): inherits MediaBox [0 0 612 792], default CropBox = MediaBox, Rotate 90, inline ancestor Resources
	objs := [?]Pdf_Obj_Entry{
		{1, 0, "<< /Type /Catalog /Pages 2 0 R >>"},
		{2, 0, "<< /Type /Pages /Count 3 /Kids [3 0 R 6 0 R] /MediaBox [0 0 612 792] /Rotate 90 /Resources 10 0 R >>"},
		{3, 0, "<< /Type /Pages /Count 2 /Parent 2 0 R /Kids [4 0 R 5 0 R] /CropBox [500 700 10 20] /Rotate -90 >>"},
		{4, 0, "<< /Type /Page /Parent 3 0 R >>"},
		{5, 0, "<< /Type /Page /Parent 3 0 R /MediaBox [0 0 300 400] /Rotate 0 /Resources << /Font << /F1 11 0 R >> >> >>"},
		{6, 0, "<< /Type /Page /Parent 2 0 R >>"},
		{10, 0, "<< /ProcSet [/PDF /Text] >>"},
		{11, 0, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"},
	}

	data := build_classic_pdf(objs[:], 1)
	defer delete(data)

	doc, err := pdf.open_bytes(data)
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(3))

	// Page 0 (obj 4)
	p0, e0 := pdf.get_page(&doc, 0)
	testing.expect_value(t, e0, pdf.Error.None)
	defer pdf.free_page_info(&p0)
	testing.expect_value(t, p0.ref.num, u32(4))
	testing.expect_value(t, p0.media_box, [4]f64{0, 0, 612, 792})
	testing.expect(t, p0.has_explicit_crop_box)
	testing.expect_value(t, p0.crop_box, [4]f64{10, 20, 500, 700})
	testing.expect_value(t, p0.rotate, i32(270))
	testing.expect(t, p0.has_resources)
	r0_dict, r0_ok := p0.resources.(pdf.Dict)
	testing.expect(t, r0_ok)
	_, has_ps := pdf.dict_get_array(r0_dict, "ProcSet")
	testing.expect(t, has_ps)

	// Page 1 (obj 5)
	p1, e1 := pdf.get_page(&doc, 1)
	testing.expect_value(t, e1, pdf.Error.None)
	defer pdf.free_page_info(&p1)
	testing.expect_value(t, p1.ref.num, u32(5))
	testing.expect_value(t, p1.media_box, [4]f64{0, 0, 300, 400})
	testing.expect_value(t, p1.rotate, i32(0))
	r1_dict, r1_ok := p1.resources.(pdf.Dict)
	testing.expect(t, r1_ok)
	_, has_font := pdf.dict_get_dict(r1_dict, "Font")
	testing.expect(t, has_font)

	// Page 2 (obj 6): CropBox defaults to MediaBox when absent!
	p2, e2 := pdf.get_page(&doc, 2)
	testing.expect_value(t, e2, pdf.Error.None)
	defer pdf.free_page_info(&p2)
	testing.expect_value(t, p2.ref.num, u32(6))
	testing.expect_value(t, p2.media_box, [4]f64{0, 0, 612, 792})
	testing.expect(t, !p2.has_explicit_crop_box)
	testing.expect_value(t, p2.crop_box, [4]f64{0, 0, 612, 792})
	testing.expect_value(t, p2.rotate, i32(90))

	// Out of bounds page index
	_, e_oob := pdf.get_page(&doc, 3)
	testing.expect_value(t, e_oob, pdf.Error.Page_Out_Of_Bounds)
	_, e_neg := pdf.get_page(&doc, -1)
	testing.expect_value(t, e_neg, pdf.Error.Page_Out_Of_Bounds)
}

@(test)
test_pages_floyd_cycle_detection :: proc(t: ^testing.T) {
	// 1. Direct self-loop: Pages 2 -> [2 0 R]
	{
		objs := [?]Pdf_Obj_Entry{
			{1, 0, "<< /Type /Catalog /Pages 2 0 R >>"},
			{2, 0, "<< /Type /Pages /Count 5 /Kids [2 0 R] >>"},
		}
		data := build_classic_pdf(objs[:], 1)
		defer delete(data)
		doc, err := pdf.open_bytes(data)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		_, perr := pdf.get_page(&doc, 0)
		testing.expect_value(t, perr, pdf.Error.Page_Tree_Cycle)
	}

	// 2. Tail + 2-node cycle with drifting remaining_index!
	// Root (2) -> Pages (3) -> [Leaf (4, count=1), Pages (5)]
	// Pages (5) -> [Leaf (6, count=1), Pages (3)]  (Cycle 3 <-> 5 while rem decreases!)
	{
		objs := [?]Pdf_Obj_Entry{
			{1, 0, "<< /Type /Catalog /Pages 2 0 R >>"},
			{2, 0, "<< /Type /Pages /Count 100000 /Kids [3 0 R] >>"},
			{3, 0, "<< /Type /Pages /Count 100000 /Kids [4 0 R 5 0 R] >>"},
			{4, 0, "<< /Type /Page /Parent 3 0 R /MediaBox [0 0 100 100] >>"},
			{5, 0, "<< /Type /Pages /Count 99999 /Kids [6 0 R 3 0 R] >>"},
			{6, 0, "<< /Type /Page /Parent 5 0 R /MediaBox [0 0 100 100] >>"},
		}
		data := build_classic_pdf(objs[:], 1)
		defer delete(data)
		doc, err := pdf.open_bytes(data)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		_, perr := pdf.get_page(&doc, 50_000)
		testing.expect_value(t, perr, pdf.Error.Page_Tree_Cycle)
	}
}

@(test)
test_pages_million_dag_o1_open :: proc(t: ^testing.T) {
	// Binary DAG with 2^20 = 1,048,576 pages in ~23 objects!
	// Open must take O(1) memory and pages 0, 524287, 1048575 must resolve cleanly.
	objs := make([dynamic]Pdf_Obj_Entry, 0, 32, context.temp_allocator)
	append(&objs, Pdf_Obj_Entry{1, 0, "<< /Type /Catalog /Pages 2 0 R >>"})
	// Leaf page = obj 22 (since levels 0..19 occupy objects 21..2)
	append(&objs, Pdf_Obj_Entry{22, 0, "<< /Type /Page /MediaBox [0 0 612 792] >>"})

	// Level k = 0..19 -> obj (22 - k), Count = 2^(k+1), Kids = [(23-k) (23-k)]
	// Root = obj 2 (level 19, Count = 2^20 = 1,048,576)
	for lvl := 0; lvl < 20; lvl += 1 {
		obj_num := u32(2 + (19 - lvl))
		child_num := obj_num + 1
		cnt := i64(1) << u32(lvl + 1)
		extra := ""
		if obj_num == 2 {
			extra = "/Rotate 180 /Resources << /ProcSet [/PDF] >>"
		}
		append(&objs, Pdf_Obj_Entry{
			obj_num, 0,
			fmt.tprintf("<< /Type /Pages /Count %d /Kids [%d 0 R %d 0 R] %s >>", cnt, child_num, child_num, extra),
		})
	}

	data := build_classic_pdf(objs[:], 1)
	defer delete(data)

	doc, err := pdf.open_bytes(data)
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(1 << 20))
	// Bounded arena memory on open (must stay << 4 MiB)
	testing.expect(t, doc.index_arena.total_used < 2 * 1024 * 1024)

	indices := [?]i64{0, 524_287, (1 << 20) - 1}
	for idx in indices {
		p, perr := pdf.get_page(&doc, idx)
		testing.expect_value(t, perr, pdf.Error.None)
		testing.expect_value(t, p.ref.num, u32(22))
		testing.expect_value(t, p.media_box, [4]f64{0, 0, 612, 792})
		testing.expect_value(t, p.rotate, i32(180))
		testing.expect(t, p.has_resources)
		pdf.free_page_info(&p)
	}
}

@(test)
test_pages_million_deep_linear_and_million_wide_o1_open :: proc(t: ^testing.T) {
	// Test 1: 1,000,000-deep linear /Pages chain via procedural Reader_At (O(1) memory on open + iterative traversal!)
	// Object layout (fixed record sizes so every byte offset is computed in O(1) without storing 1M offsets!):
	//   obj 1 (Catalog): 64 bytes
	//   obj 2..1,000,001 (/Pages chain): 96 bytes each (Count 1, Kids [(N+1) 0 R])
	//   obj 1,000,002 (/Page leaf): 96 bytes
	//   xref 0..1,000,003 (1,000,003 * 20 bytes)
	//   trailer + startxref
	DEEP_DEPTH :: i64(1_000_000)

	Deep_Gen :: struct {
		header_len:  i64,
		cat_off:     i64,
		chain_off:   i64,
		leaf_off:    i64,
		xref_off:    i64,
		trailer_off: i64,
		trailer:     string,
		total_size:  i64,
		bytes_read:  i64,
	}

	PAD_REC :: 96
	CAT_REC :: 64
	header := "%PDF-1.7\n"
	cat_off := i64(len(header))
	chain_off := cat_off + CAT_REC
	leaf_off := chain_off + DEEP_DEPTH * PAD_REC
	xref_off := leaf_off + PAD_REC
	xref_hdr := fmt.tprintf("xref\n0 %d\n", DEEP_DEPTH + 3)
	xref_entries_off := xref_off + i64(len(xref_hdr))
	trailer_off := xref_entries_off + (DEEP_DEPTH + 3) * 20
	trailer_str := fmt.tprintf("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", DEEP_DEPTH + 3, xref_off)

	dg := Deep_Gen{
		header_len  = i64(len(header)),
		cat_off     = cat_off,
		chain_off   = chain_off,
		leaf_off    = leaf_off,
		xref_off    = xref_off,
		trailer_off = trailer_off,
		trailer     = trailer_str,
		total_size  = trailer_off + i64(len(trailer_str)),
	}

	deep_read :: proc(ctx: rawptr, offset: i64, dst: []u8) -> (int, pdf.Error) {
		g := (^Deep_Gen)(ctx)
		if offset < 0 || offset >= g.total_size {
			return 0, .Unexpected_EOF
		}
		avail := int(min(i64(len(dst)), g.total_size - offset))
		done := 0
		tmp: [128]u8
		for done < avail {
			pos := offset + i64(done)
			if pos < g.cat_off {
				hdr := "%PDF-1.7\n"
				n := min(avail - done, int(g.cat_off - pos))
				mem.copy(&dst[done], raw_data(hdr[pos:]), n)
				done += n
			} else if pos < g.chain_off {
				rec := "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
				in_rec := int(pos - g.cat_off)
				n := min(avail - done, CAT_REC - in_rec)
				for k := 0; k < n; k += 1 {
					idx := in_rec + k
					dst[done + k] = rec[idx] if idx < len(rec) else ' '
				}
				done += n
			} else if pos < g.leaf_off {
				node_idx := (pos - g.chain_off) / PAD_REC
				obj_num := node_idx + 2
				in_rec := int((pos - g.chain_off) % PAD_REC)
				extra := "/MediaBox [0 0 500 700] " if obj_num == 2 else ""
				s := fmt.bprintf(tmp[:], "%d 0 obj\n<< /Type /Pages /Count 1 %s/Kids [%d 0 R] >>\nendobj\n", obj_num, extra, obj_num + 1)
				n := min(avail - done, PAD_REC - in_rec)
				for k := 0; k < n; k += 1 {
					idx := in_rec + k
					dst[done + k] = s[idx] if idx < len(s) else ' '
				}
				done += n
			} else if pos < g.xref_off {
				in_rec := int(pos - g.leaf_off)
				s := fmt.bprintf(tmp[:], "%d 0 obj\n<< /Type /Page /Rotate 90 >>\nendobj\n", DEEP_DEPTH + 2)
				n := min(avail - done, PAD_REC - in_rec)
				for k := 0; k < n; k += 1 {
					idx := in_rec + k
					dst[done + k] = s[idx] if idx < len(s) else ' '
				}
				done += n
			} else if pos < g.trailer_off {
				xhdr := fmt.bprintf(tmp[:], "xref\n0 %d\n", DEEP_DEPTH + 3)
				xent_off := g.xref_off + i64(len(xhdr))
				if pos < xent_off {
					in_h := int(pos - g.xref_off)
					n := min(avail - done, len(xhdr) - in_h)
					mem.copy(&dst[done], raw_data(xhdr[in_h:]), n)
					done += n
				} else {
					ent_idx := (pos - xent_off) / 20
					in_ent := int((pos - xent_off) % 20)
					var_ent: string
					if ent_idx == 0 {
						var_ent = "0000000000 65535 f \n"
					} else if ent_idx == 1 {
						var_ent = fmt.bprintf(tmp[:], "%010d 00000 n \n", g.cat_off)
					} else if ent_idx <= DEEP_DEPTH + 1 {
						off := g.chain_off + (ent_idx - 2) * PAD_REC
						var_ent = fmt.bprintf(tmp[:], "%010d 00000 n \n", off)
					} else {
						var_ent = fmt.bprintf(tmp[:], "%010d 00000 n \n", g.leaf_off)
					}
					n := min(avail - done, 20 - in_ent)
					mem.copy(&dst[done], raw_data(var_ent[in_ent:]), n)
					done += n
				}
			} else {
				in_tr := int(pos - g.trailer_off)
				n := min(avail - done, len(g.trailer) - in_tr)
				mem.copy(&dst[done], raw_data(g.trailer[in_tr:]), n)
				done += n
			}
		}
		g.bytes_read += i64(avail)
		return avail, .None
	}

	// Use smaller page_cache_nodes (e.g. 64) to exercise bounded LRU eviction across 1,000,000 nodes!
	opts := pdf.DEFAULT_OPEN_OPTIONS
	opts.page_cache_nodes = 64
	doc_deep, derr := pdf.open_reader_at(dg.total_size, deep_read, &dg, opts)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc_deep)

	testing.expect_value(t, pdf.page_count(&doc_deep), DEEP_DEPTH > 0 ? i64(1) : i64(0))
	// O(1) open: tiny arena usage and tiny bytes read (< 64 KiB for a >115 MB virtual PDF!)
	testing.expect(t, doc_deep.index_arena.total_used < 256 * 1024)
	testing.expect(t, dg.bytes_read <= 64 * 1024)

	// Traverse all 1,000,000 levels iteratively with Floyd cycle detection + bounded cache!
	used_before := doc_deep.index_arena.total_used
	page, perr := pdf.get_page(&doc_deep, 0)
	testing.expect_value(t, perr, pdf.Error.None)
	defer pdf.free_page_info(&page)
	testing.expect_value(t, page.ref.num, u32(DEEP_DEPTH + 2))
	testing.expect_value(t, page.media_box, [4]f64{0, 0, 500, 700})
	testing.expect_value(t, page.rotate, i32(90))
	// Zero arena growth during 1,000,000-deep descent!
	testing.expect_value(t, doc_deep.index_arena.total_used, used_before)

	// Test 2: 1,000,000-wide flat /Pages node (/Count 1000000 BEFORE /Kids [3 0 R ... 1000002 0 R])
	// Verify O(1) memory & O(1) reads on open(), AND O(1) memory get_page(0) & get_page(5000)!
	WIDE_COUNT :: i64(1_000_000)
	KID_SLOT_W :: 12 // e.g. "1000002 0 R " (12 bytes fixed width)
	PAGE_REC_W :: 64

	Wide_Gen :: struct {
		cat_off:      i64,
		pages_off:    i64,
		kids_arr_off: i64,
		kids_end_off: i64,
		pages_end:    i64,
		pages_first_off: i64,
		xref_off:     i64,
		trailer_off:  i64,
		trailer:      string,
		total_size:   i64,
		bytes_read:   i64,
	}

	w_hdr := "%PDF-1.7\n"
	w_cat_off := i64(len(w_hdr))
	w_pages_off := w_cat_off + CAT_REC
	w_pages_prefix := fmt.tprintf("2 0 obj\n<< /Type /Pages /Count %d /MediaBox [0 0 612 792] /Kids [", WIDE_COUNT)
	w_kids_arr_off := w_pages_off + i64(len(w_pages_prefix))
	w_kids_end_off := w_kids_arr_off + WIDE_COUNT * KID_SLOT_W
	w_pages_suffix := "] >>\nendobj\n"
	w_pages_first_off := w_kids_end_off + i64(len(w_pages_suffix))
	w_xref_off := w_pages_first_off + WIDE_COUNT * PAGE_REC_W
	w_xhdr := fmt.tprintf("xref\n0 %d\n", WIDE_COUNT + 3)
	w_trailer_off := w_xref_off + i64(len(w_xhdr)) + (WIDE_COUNT + 3) * 20
	w_trailer := fmt.tprintf("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", WIDE_COUNT + 3, w_xref_off)

	wg := Wide_Gen{
		cat_off         = w_cat_off,
		pages_off       = w_pages_off,
		kids_arr_off    = w_kids_arr_off,
		kids_end_off    = w_kids_end_off,
		pages_end       = w_pages_first_off,
		pages_first_off = w_pages_first_off,
		xref_off        = w_xref_off,
		trailer_off     = w_trailer_off,
		trailer         = w_trailer,
		total_size      = w_trailer_off + i64(len(w_trailer)),
	}

	wide_read :: proc(ctx: rawptr, offset: i64, dst: []u8) -> (int, pdf.Error) {
		g := (^Wide_Gen)(ctx)
		if offset < 0 || offset >= g.total_size {
			return 0, .Unexpected_EOF
		}
		avail := int(min(i64(len(dst)), g.total_size - offset))
		done := 0
		tmp: [160]u8
		for done < avail {
			pos := offset + i64(done)
			if pos < g.cat_off {
				hdr := "%PDF-1.7\n"
				n := min(avail - done, int(g.cat_off - pos))
				mem.copy(&dst[done], raw_data(hdr[pos:]), n)
				done += n
			} else if pos < g.pages_off {
				rec := "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
				in_rec := int(pos - g.cat_off)
				n := min(avail - done, CAT_REC - in_rec)
				for k := 0; k < n; k += 1 {
					idx := in_rec + k
					dst[done + k] = rec[idx] if idx < len(rec) else ' '
				}
				done += n
			} else if pos < g.kids_arr_off {
				pre := fmt.bprintf(tmp[:], "2 0 obj\n<< /Type /Pages /Count %d /MediaBox [0 0 612 792] /Kids [", WIDE_COUNT)
				in_p := int(pos - g.pages_off)
				n := min(avail - done, len(pre) - in_p)
				mem.copy(&dst[done], raw_data(pre[in_p:]), n)
				done += n
			} else if pos < g.kids_end_off {
				kid_idx := (pos - g.kids_arr_off) / KID_SLOT_W
				in_k := int((pos - g.kids_arr_off) % KID_SLOT_W)
				s := fmt.bprintf(tmp[:], "%d 0 R", kid_idx + 3)
				n := min(avail - done, KID_SLOT_W - in_k)
				for k := 0; k < n; k += 1 {
					idx := in_k + k
					dst[done + k] = s[idx] if idx < len(s) else ' '
				}
				done += n
			} else if pos < g.pages_first_off {
				suf := "] >>\nendobj\n"
				in_s := int(pos - g.kids_end_off)
				n := min(avail - done, len(suf) - in_s)
				mem.copy(&dst[done], raw_data(suf[in_s:]), n)
				done += n
			} else if pos < g.xref_off {
				p_idx := (pos - g.pages_first_off) / PAGE_REC_W
				in_p := int((pos - g.pages_first_off) % PAGE_REC_W)
				s := fmt.bprintf(tmp[:], "%d 0 obj\n<< /Type /Page /Parent 2 0 R >>\nendobj\n", p_idx + 3)
				n := min(avail - done, PAGE_REC_W - in_p)
				for k := 0; k < n; k += 1 {
					idx := in_p + k
					dst[done + k] = s[idx] if idx < len(s) else ' '
				}
				done += n
			} else if pos < g.trailer_off {
				xhdr := fmt.bprintf(tmp[:], "xref\n0 %d\n", WIDE_COUNT + 3)
				xent_off := g.xref_off + i64(len(xhdr))
				if pos < xent_off {
					in_h := int(pos - g.xref_off)
					n := min(avail - done, len(xhdr) - in_h)
					mem.copy(&dst[done], raw_data(xhdr[in_h:]), n)
					done += n
				} else {
					ent_idx := (pos - xent_off) / 20
					in_ent := int((pos - xent_off) % 20)
					var_ent: string
					if ent_idx == 0 {
						var_ent = "0000000000 65535 f \n"
					} else if ent_idx == 1 {
						var_ent = fmt.bprintf(tmp[:], "%010d 00000 n \n", g.cat_off)
					} else if ent_idx == 2 {
						var_ent = fmt.bprintf(tmp[:], "%010d 00000 n \n", g.pages_off)
					} else {
						off := g.pages_first_off + (ent_idx - 3) * PAGE_REC_W
						var_ent = fmt.bprintf(tmp[:], "%010d 00000 n \n", off)
					}
					n := min(avail - done, 20 - in_ent)
					mem.copy(&dst[done], raw_data(var_ent[in_ent:]), n)
					done += n
				}
			} else {
				in_tr := int(pos - g.trailer_off)
				n := min(avail - done, len(g.trailer) - in_tr)
				mem.copy(&dst[done], raw_data(g.trailer[in_tr:]), n)
				done += n
			}
		}
		g.bytes_read += i64(avail)
		return avail, .None
	}

	doc_wide, werr := pdf.open_reader_at(wg.total_size, wide_read, &wg, opts)
	testing.expect_value(t, werr, pdf.Error.None)
	defer pdf.close(&doc_wide)

	testing.expect_value(t, pdf.page_count(&doc_wide), WIDE_COUNT)
	// On open(), a 1,000,000-wide PDF (~96 MB) must read < 64 KiB and use < 256 KiB arena!
	testing.expect(t, doc_wide.index_arena.total_used < 256 * 1024)
	testing.expect(t, wg.bytes_read <= 64 * 1024)

	used_wide_before := doc_wide.index_arena.total_used
	wp0, wpe0 := pdf.get_page(&doc_wide, 0)
	testing.expect_value(t, wpe0, pdf.Error.None)
	testing.expect_value(t, wp0.ref.num, u32(3))
	testing.expect_value(t, wp0.media_box, [4]f64{0, 0, 612, 792})
	pdf.free_page_info(&wp0)

	// Access page 5000 on the 1,000,000-wide array: exercises checkpointing with zero arena growth!
	wp5k, wpe5k := pdf.get_page(&doc_wide, 5000)
	testing.expect_value(t, wpe5k, pdf.Error.None)
	testing.expect_value(t, wp5k.ref.num, u32(5003))
	pdf.free_page_info(&wp5k)
	testing.expect_value(t, doc_wide.index_arena.total_used, used_wide_before)
}

@(test)
test_pages_indirect_wide_kids_array :: proc(t: ^testing.T) {
	// Indirect /Kids reference (100 0 R) with 45 > PAGE_SMALL_KIDS_CAP pages must resolve without OOM or error.
	N_PAGES :: 45
	objs := make([dynamic]Pdf_Obj_Entry, 0, N_PAGES + 4, context.temp_allocator)
	append(&objs, Pdf_Obj_Entry{1, 0, "<< /Type /Catalog /Pages 2 0 R >>"})
	append(&objs, Pdf_Obj_Entry{2, 0, fmt.tprintf("<< /Type /Pages /Count %d /Kids 100 0 R >>", N_PAGES)})

	kb: strings.Builder
	strings.builder_init(&kb, context.temp_allocator)
	strings.write_byte(&kb, '[')
	for i in 0..<N_PAGES {
		pnum := u32(10 + i)
		if i > 0 {
			strings.write_byte(&kb, ' ')
		}
		fmt.sbprintf(&kb, "%d 0 R", pnum)
		append(&objs, Pdf_Obj_Entry{
			pnum, 0,
			fmt.tprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %d 200] >>", 100 + i),
		})
	}
	strings.write_byte(&kb, ']')
	append(&objs, Pdf_Obj_Entry{100, 0, strings.to_string(kb)})

	data := build_classic_pdf(objs[:], 1)
	defer delete(data)

	doc, err := pdf.open_bytes(data)
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(N_PAGES))
	for idx in ([?]i64{0, 31, 32, N_PAGES - 1}) {
		p, perr := pdf.get_page(&doc, idx)
		testing.expect_value(t, perr, pdf.Error.None)
		testing.expect_value(t, p.ref.num, u32(10 + idx))
		testing.expect_value(t, p.media_box[2], f64(100 + idx))
		pdf.free_page_info(&p)
	}
}
