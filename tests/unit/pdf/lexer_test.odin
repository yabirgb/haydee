package haydee_pdf_test

import "core:fmt"
import "core:strings"
import "core:testing"
import pdf "../../../src/pdf"

@(test)
test_lexer_names_hex_escapes :: proc(t: ^testing.T) {
	raw := "/A#20B /Lime#20Green /#23hash /#2Fslash / /#41#42"
	src := pdf.source_from_bytes(transmute([]u8)raw)
	l := pdf.lexer_init(&src)

	expected := [?]string{"A B", "Lime Green", "#hash", "/slash", "", "AB"}
	for exp in expected {
		tok, err := pdf.lexer_next_token(&l)
		testing.expect_value(t, err, pdf.Error.None)
		testing.expect_value(t, tok.kind, pdf.Token_Kind.Name)
		testing.expect_value(t, tok.text, exp)
		if len(tok.text) > 0 {
			delete(tok.text)
		}
	}
	eof_tok, eof_err := pdf.lexer_next_token(&l)
	testing.expect_value(t, eof_err, pdf.Error.None)
	testing.expect_value(t, eof_tok.kind, pdf.Token_Kind.EOF)

	// Hostile hex name vectors: incomplete # escape, invalid hex, #00 forbidden, oversized name
	bad_names := [?]string{"/A#", "/A#2", "/A#ZZ", "/A#00B"}
	for bn in bad_names {
		bsrc := pdf.source_from_bytes(transmute([]u8)bn)
		bl := pdf.lexer_init(&bsrc)
		_, berr := pdf.lexer_next_token(&bl)
		testing.expect_value(t, berr, pdf.Error.Malformed_Name)
	}

	// Oversized name (> MAX_NAME_LEN)
	big_name_buf := make([]u8, pdf.MAX_NAME_LEN + 8)
	defer delete(big_name_buf)
	big_name_buf[0] = '/'
	for i := 1; i < len(big_name_buf); i += 1 {
		big_name_buf[i] = 'a'
	}
	nsrc := pdf.source_from_bytes(big_name_buf)
	nl := pdf.lexer_init(&nsrc)
	_, nerr := pdf.lexer_next_token(&nl)
	testing.expect_value(t, nerr, pdf.Error.Malformed_Name)
}

@(test)
test_lexer_literal_and_hex_strings :: proc(t: ^testing.T) {
	// Nested parens, escapes, octal, line continuation, CRLF->LF normalization
	raw := "(hello (world (1)) \\n\\r\\t\\b\\f\\(\\)\\\\ \\053\\53\\5\\400 \\\nnext\\\r\nline\\\rend\r\nx\ry\\z) () <48656c6c6f> < 90 1F A > <>"
	src := pdf.source_from_bytes(transmute([]u8)raw)
	l := pdf.lexer_init(&src)

	t1, e1 := pdf.lexer_next_token(&l)
	testing.expect_value(t, e1, pdf.Error.None)
	testing.expect_value(t, t1.kind, pdf.Token_Kind.String)
	testing.expect(t, !t1.is_hex)
	expected1 := "hello (world (1)) \n\r\t\b\f()\\ ++\x05\x00 nextlineend\nx\nyz"
	testing.expect_value(t, string(t1.bytes), expected1)
	delete(t1.bytes)

	// Empty literal string ()
	t2, e2 := pdf.lexer_next_token(&l)
	testing.expect_value(t, e2, pdf.Error.None)
	testing.expect_value(t, len(t2.bytes), 0)

	// Hex string <48656c6c6f>
	t3, e3 := pdf.lexer_next_token(&l)
	testing.expect_value(t, e3, pdf.Error.None)
	testing.expect(t, t3.is_hex)
	testing.expect_value(t, string(t3.bytes), "Hello")
	delete(t3.bytes)

	// Odd hex string < 90 1F A > -> 0x90, 0x1F, 0xA0
	t4, e4 := pdf.lexer_next_token(&l)
	testing.expect_value(t, e4, pdf.Error.None)
	testing.expect_value(t, len(t4.bytes), 3)
	testing.expect_value(t, t4.bytes[0], u8(0x90))
	testing.expect_value(t, t4.bytes[1], u8(0x1F))
	testing.expect_value(t, t4.bytes[2], u8(0xA0))
	delete(t4.bytes)

	// Empty hex string <>
	t5, e5 := pdf.lexer_next_token(&l)
	testing.expect_value(t, e5, pdf.Error.None)
	testing.expect_value(t, len(t5.bytes), 0)

	// Truncated / malformed strings
	bad := [?]struct{s: string, err: pdf.Error}{
		{"(unterminated", .Unexpected_EOF},
		{"(abc\\", .Unexpected_EOF},
		{"<1234", .Unexpected_EOF},
		{"<12G4>", .Malformed_String},
	}
	for b in bad {
		bs := pdf.source_from_bytes(transmute([]u8)b.s)
		bl := pdf.lexer_init(&bs)
		_, berr := pdf.lexer_next_token(&bl)
		testing.expect_value(t, berr, b.err)
	}

	// Hostile paren depth > MAX_STRING_DEPTH
	deep := make([]u8, pdf.MAX_STRING_DEPTH + 10)
	defer delete(deep)
	for i := 0; i < len(deep); i += 1 {
		deep[i] = '('
	}
	ds := pdf.source_from_bytes(deep)
	dl := pdf.lexer_init(&ds)
	_, derr := pdf.lexer_next_token(&dl)
	testing.expect_value(t, derr, pdf.Error.Malformed_String)
}

@(test)
test_lexer_numbers_no_signed_overflow :: proc(t: ^testing.T) {
	// Valid extremes including min(i64) and max(i64)
	valid := "0 -0 +42 9223372036854775807 -9223372036854775808 .5 -.25 123. -0.001"
	src := pdf.source_from_bytes(transmute([]u8)valid)
	l := pdf.lexer_init(&src)

	check_int :: proc(t: ^testing.T, l: ^pdf.Lexer, exp: i64) {
		tok, err := pdf.lexer_next_token(l)
		testing.expect_value(t, err, pdf.Error.None)
		testing.expect_value(t, tok.kind, pdf.Token_Kind.Int)
		testing.expect_value(t, tok.int_val, exp)
	}
	check_real :: proc(t: ^testing.T, l: ^pdf.Lexer, exp: f64) {
		tok, err := pdf.lexer_next_token(l)
		testing.expect_value(t, err, pdf.Error.None)
		testing.expect_value(t, tok.kind, pdf.Token_Kind.Real)
		testing.expect(t, abs(tok.real_val - exp) < 1e-12)
	}

	check_int(t, &l, 0)
	check_int(t, &l, 0)
	check_int(t, &l, 42)
	check_int(t, &l, max(i64))
	check_int(t, &l, min(i64))
	check_real(t, &l, 0.5)
	check_real(t, &l, -0.25)
	check_real(t, &l, 123.0)
	check_real(t, &l, -0.001)

	// Hostile integer overflows must fail cleanly without wrapping or trapping
	overflows := [?]string{
		"9223372036854775808",
		"-9223372036854775809",
		"99999999999999999999999999999999999999",
		"-99999999999999999999999999999999999999",
	}
	for ov in overflows {
		osrc := pdf.source_from_bytes(transmute([]u8)ov)
		ol := pdf.lexer_init(&osrc)
		_, oerr := pdf.lexer_next_token(&ol)
		testing.expect_value(t, oerr, pdf.Error.Integer_Overflow)
	}

	// Hostile oversized real / invalid number
	bad_reals := [?]string{"1.2.3", "1e400", "9999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999.0"}
	for br in bad_reals {
		rsrc := pdf.source_from_bytes(transmute([]u8)br)
		rl := pdf.lexer_init(&rsrc)
		_, rerr := pdf.lexer_next_token(&rl)
		testing.expect(t, rerr == .Invalid_Number || rerr == .Integer_Overflow)
	}
}

@(test)
test_objects_containers_and_depth_guard :: proc(t: ^testing.T) {
	raw := "<< /Type /Catalog /Nums [1 2.5 true false null (hi) <4142> 7 0 R] /Sub << /K /V >> >>"
	src := pdf.source_from_bytes(transmute([]u8)raw)
	l := pdf.lexer_init(&src)

	obj, err := pdf.parse_object(&l)
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.free_object(&obj)

	d, is_d := obj.(pdf.Dict)
	testing.expect(t, is_d)
	tp, ok_tp := pdf.dict_get_name(d, "Type")
	testing.expect(t, ok_tp && tp == "Catalog")

	arr, ok_arr := pdf.dict_get_array(d, "Nums")
	testing.expect(t, ok_arr)
	testing.expect_value(t, len(arr.items), 8)
	testing.expect_value(t, arr.items[0].(i64), i64(1))
	testing.expect_value(t, arr.items[2].(bool), true)
	testing.expect(t, arr.items[4] == nil)
	testing.expect_value(t, arr.items[7].(pdf.Obj_Ref), pdf.Obj_Ref{num = 7, gen = 0})

	// Deep nesting beyond MAX_CONTAINER_DEPTH must fail cleanly with zero leaks!
	deep_sb: strings.Builder
	strings.builder_init(&deep_sb)
	defer strings.builder_destroy(&deep_sb)
	for i := 0; i < 200; i += 1 {
		strings.write_byte(&deep_sb, '[')
	}
	for i := 0; i < 200; i += 1 {
		strings.write_byte(&deep_sb, ']')
	}
	dsrc := pdf.source_from_bytes(transmute([]u8)strings.to_string(deep_sb))
	dl := pdf.lexer_init(&dsrc)
	bad_obj, derr := pdf.parse_object(&dl, 64)
	testing.expect_value(t, derr, pdf.Error.Container_Too_Deep)
	testing.expect(t, bad_obj == nil)

	// Hostile truncated / malformed containers must also clean up all partial allocations
	mal := [?]string{
		"<< /A [1 2 (x) << /B /C",
		"<< /A 1 2 >>",
		"<< /A >>",
		"<< 1 2 >>",
		"[ 1 2 3",
		"[ 1 R ]",
	}
	for m in mal {
		msrc := pdf.source_from_bytes(transmute([]u8)m)
		ml := pdf.lexer_init(&msrc)
		mobj, merr := pdf.parse_object(&ml)
		testing.expect(t, merr != .None)
		testing.expect(t, mobj == nil)
	}
}

@(test)
test_lazy_reader_at_and_stream_eol :: proc(t: ^testing.T) {
	// Construct a 10 MiB virtual PDF via Reader_At where object 4 has a 10 MiB stream,
	// and verify `open_reader_at` + `get_page` NEVER read the 10 MiB stream payload!
	STREAM_SIZE :: i64(10 * 1024 * 1024)

	Virtual_PDF :: struct {
		prefix:      []u8,
		stream_off:  i64,
		stream_end:  i64,
		suffix:      []u8,
		total_size:  i64,
		bytes_read:  i64,
		read_stream: bool,
	}

	// Build prefix up to `stream\n`
	p_sb: strings.Builder
	strings.builder_init(&p_sb)
	defer strings.builder_destroy(&p_sb)
	strings.write_string(&p_sb, "%PDF-1.7\n")
	off1 := i64(strings.builder_len(p_sb))
	strings.write_string(&p_sb, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
	off2 := i64(strings.builder_len(p_sb))
	strings.write_string(&p_sb, "2 0 obj\n<< /Type /Pages /Count 1 /Kids [3 0 R] >>\nendobj\n")
	off3 := i64(strings.builder_len(p_sb))
	strings.write_string(&p_sb, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>\nendobj\n")
	off4 := i64(strings.builder_len(p_sb))
	fmt.sbprintf(&p_sb, "4 0 obj\n<< /Length %d >>\nstream\n", STREAM_SIZE)

	prefix := transmute([]u8)strings.to_string(p_sb)
	stream_off := i64(len(prefix))
	stream_end := stream_off + STREAM_SIZE

	s_sb: strings.Builder
	strings.builder_init(&s_sb)
	defer strings.builder_destroy(&s_sb)
	strings.write_string(&s_sb, "\nendstream\nendobj\n")
	xref_off := stream_end + i64(strings.builder_len(s_sb))
	strings.write_string(&s_sb, "xref\n0 5\n0000000000 65535 f \n")
	fmt.sbprintf(&s_sb, "%010d 00000 n \n", off1)
	fmt.sbprintf(&s_sb, "%010d 00000 n \n", off2)
	fmt.sbprintf(&s_sb, "%010d 00000 n \n", off3)
	fmt.sbprintf(&s_sb, "%010d 00000 n \n", off4)
	fmt.sbprintf(&s_sb, "trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", xref_off)
	suffix := transmute([]u8)strings.to_string(s_sb)

	vpdf := Virtual_PDF{
		prefix     = prefix,
		stream_off = stream_off,
		stream_end = stream_end,
		suffix     = suffix,
		total_size = stream_end + i64(len(suffix)),
	}

	read_fn :: proc(ctx: rawptr, offset: i64, dst: []u8) -> (int, pdf.Error) {
		v := (^Virtual_PDF)(ctx)
		if offset < 0 || offset >= v.total_size {
			return 0, .Unexpected_EOF
		}
		avail := int(min(i64(len(dst)), v.total_size - offset))
		for i := 0; i < avail; i += 1 {
			pos := offset + i64(i)
			if pos < v.stream_off {
				dst[i] = v.prefix[pos]
			} else if pos < v.stream_end {
				// Ignore the 16 KiB header/trailer cache windows overlapping stream start/end.
				if pos >= v.stream_off + 32 * 1024 && pos < v.stream_end - 32 * 1024 {
					v.read_stream = true
				}
				dst[i] = u8('A' + (pos % 26))
			} else {
				dst[i] = v.suffix[pos - v.stream_end]
			}
		}
		v.bytes_read += i64(avail)
		return avail, .None
	}

	doc, oerr := pdf.open_reader_at(vpdf.total_size, read_fn, &vpdf)
	testing.expect_value(t, oerr, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(1))
	page, perr := pdf.get_page(&doc, 0)
	testing.expect_value(t, perr, pdf.Error.None)
	defer pdf.free_page_info(&page)

	// Opening + resolving the page MUST NOT read the 10 MiB stream interior!
	testing.expect(t, !vpdf.read_stream)
	testing.expect(t, vpdf.bytes_read < 64 * 1024)

	// Resolving object 4 returns Stream_Ref lazily without reading payload either
	obj4, rerr := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 4, gen = 0})
	testing.expect_value(t, rerr, pdf.Error.None)
	defer pdf.free_object(&obj4)
	stm4, is_stm := obj4.(pdf.Stream_Ref)
	testing.expect(t, is_stm)
	testing.expect(t, !vpdf.read_stream)
	testing.expect_value(t, stm4.length_val, STREAM_SIZE)

	// Now reading the stream explicitly pulls the 10 MiB payload
	raw_stm, serr := pdf.read_stream_raw(&doc, stm4, pdf.Obj_Ref{num = 4, gen = 0})
	testing.expect_value(t, serr, pdf.Error.None)
	defer delete(raw_stm)
	testing.expect(t, vpdf.read_stream)
	testing.expect_value(t, i64(len(raw_stm)), STREAM_SIZE)
	testing.expect_value(t, raw_stm[0], u8('A' + (stream_off % 26)))

	// Bare CR after `stream` keyword must be rejected per ISO 32000-1 §7.3.8.1
	bare_cr := "<< /Length 3 >>\nstream\rabc\nendstream"
	cr_src := pdf.source_from_bytes(transmute([]u8)bare_cr)
	cr_l := pdf.lexer_init(&cr_src)
	_, cr_err := pdf.parse_object(&cr_l, allow_stream = true)
	testing.expect_value(t, cr_err, pdf.Error.Invalid_Stream)
}
