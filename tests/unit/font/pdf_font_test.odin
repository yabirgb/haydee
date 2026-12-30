package test_haydee_font

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "core:time"

import font "../../../src/font"
import pdf "../../../src/pdf"

// -----------------------------------------------------------------------------
// Compact In-Memory PDF Builder for High-Level Font Loader Tests
// -----------------------------------------------------------------------------

_Pdf_Obj_Def :: struct {
	num:  u32,
	body: []u8,
}

_build_pdf_bytes :: proc(objs: []_Pdf_Obj_Def, alloc := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	append(&out, ..transmute([]u8)string("%PDF-1.7\n%\xE2\xE3\xCF\xD3\n"))

	max_num := u32(0)
	for o in objs {
		if o.num > max_num { max_num = o.num }
	}
	offsets := make([]u64, int(max_num) + 1, alloc)

	for o in objs {
		offsets[o.num] = u64(len(out))
		hdr := fmt.tprintf("%d 0 obj\n", o.num)
		append(&out, ..transmute([]u8)hdr)
		append(&out, ..o.body)
		append(&out, ..transmute([]u8)string("\nendobj\n"))
	}

	xref_off := u64(len(out))
	xref_hdr := fmt.tprintf("xref\n0 %d\n0000000000 65535 f \n", max_num + 1)
	append(&out, ..transmute([]u8)xref_hdr)
	for i in u32(1)..=max_num {
		if offsets[i] != 0 {
			line := fmt.tprintf("%010d 00000 n \n", offsets[i])
			append(&out, ..transmute([]u8)line)
		} else {
			append(&out, ..transmute([]u8)string("0000000000 65535 f \n"))
		}
	}
	trl := fmt.tprintf("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", max_num + 1, xref_off)
	append(&out, ..transmute([]u8)trl)
	return out[:]
}

_make_pdf_stream :: proc(dict_extra: string, payload: []u8, alloc := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	if len(dict_extra) > 0 {
		s := fmt.tprintf("<< /Length %d %s >>\nstream\n", len(payload), dict_extra)
		append(&out, ..transmute([]u8)s)
	} else {
		s := fmt.tprintf("<< /Length %d >>\nstream\n", len(payload))
		append(&out, ..transmute([]u8)s)
	}
	append(&out, ..payload)
	append(&out, ..transmute([]u8)string("\nendstream"))
	return out[:]
}

_make_rle_encoded :: proc(raw: []u8, alloc := context.temp_allocator) -> []u8 {
	// PDF RunLengthDecode literal runs of up to 128 bytes + EOD byte 0x80.
	out := make([dynamic]u8, alloc)
	pos := 0
	for pos < len(raw) {
		chunk := min(128, len(raw) - pos)
		append(&out, u8(chunk - 1))
		append(&out, ..raw[pos:pos + chunk])
		pos += chunk
	}
	append(&out, 0x80)
	return out[:]
}

_make_minimal_caja_ttf :: proc(alloc := context.temp_allocator) -> []u8 {
	g1 := _make_box_simple_glyph(-200, -300, 1200, 1200, nil, alloc)
	glyf := make([dynamic]u8, alloc)
	append(&glyf, ..g1)
	loca := make([dynamic]u8, alloc)
	_push_u32be(&loca, 0)
	_push_u32be(&loca, 0)
	_push_u32be(&loca, u32(len(g1)))

	hmtx := make([dynamic]u8, alloc)
	_push_u16be(&hmtx, 1000); _push_i16be(&hmtx, 0)
	_push_u16be(&hmtx, 1000); _push_i16be(&hmtx, -200)

	cmap := _make_cmap_fmt4(3, 1, 'A', 1, alloc)
	return _build_sfnt([]_SFNT_Entry{
		{"cmap", cmap, 0, 0, false},
		{"glyf", glyf[:], 0, 0, false},
		{"head", _make_head(1000, 1, alloc), 0, 0, false},
		{"hhea", _make_hhea(2, alloc), 0, 0, false},
		{"hmtx", hmtx[:], 0, 0, false},
		{"loca", loca[:], 0, 0, false},
		{"maxp", _make_maxp(2, alloc), 0, 0, false},
	}, alloc)
}

_make_minimal_cff_font :: proc(is_cid: bool, alloc := context.temp_allocator) -> []u8 {
	// CFF v1 minimal font with 2 glyphs (0: .notdef, 1: A / CID 1) drawing a 500x700 box.
	cs0 := [1]u8{14} // endchar
	cs1 := make([dynamic]u8, alloc)
	_t2_num_bytes(&cs1, 600) // width (if needed, or relative)
	_t2_num_bytes(&cs1, 0); _t2_num_bytes(&cs1, 0); append(&cs1, 21) // rmoveto
	_t2_num_bytes(&cs1, 500); append(&cs1, 6) // hlineto
	_t2_num_bytes(&cs1, 700); append(&cs1, 7) // vlineto
	_t2_num_bytes(&cs1, -500); append(&cs1, 6) // hlineto
	append(&cs1, 14) // endchar

	cs_idx := _cff_build_index([][]u8{cs0[:], cs1[:]}, alloc)
	g_subr_idx := _cff_build_index(nil, alloc)
	name_idx := _cff_build_index([][]u8{transmute([]u8)string("TestCFF")}, alloc)
	str_idx := _cff_build_index([][]u8{transmute([]u8)string("Adobe"), transmute([]u8)string("Identity")}, alloc)

	priv := [?]u8{139, 20, 139, 21}

	_build_cff_blob :: proc(
		is_cid: bool,
		name_idx, str_idx, g_subr_idx, cs_idx: []u8,
		priv: []u8,
		charset_off, cs_off, priv_off, fda_off, fds_off: i32,
		alloc := context.temp_allocator,
	) -> []u8 {
		top := make([dynamic]u8, alloc)
		if is_cid {
			// ROS: SID 391 (Adobe), SID 392 (Identity), 0 -> 12 30
			_cff_num_bytes(&top, 391); _cff_num_bytes(&top, 392); _cff_num_bytes(&top, 0)
			append(&top, 12, 30)
			// FDArray (12 36), FDSelect (12 37)
			append(&top, 29); _push_i32be(&top, fda_off); append(&top, 12, 36)
			append(&top, 29); _push_i32be(&top, fds_off); append(&top, 12, 37)
		} else {
			// Private: size, off -> 18
			append(&top, 29); _push_i32be(&top, i32(len(priv)))
			append(&top, 29); _push_i32be(&top, priv_off); append(&top, 18)
		}
		// charset -> 15, CharStrings -> 17
		append(&top, 29); _push_i32be(&top, charset_off); append(&top, 15)
		append(&top, 29); _push_i32be(&top, cs_off); append(&top, 17)

		top_idx := _cff_build_index([][]u8{top[:]}, alloc)
		// charset format 0: [0, sid_hi, sid_lo] (3 bytes)
		charset := [?]u8{0, 0, 34} // SID 34 = "A" (or CID 34 if is_cid!)
		fd_select := [?]u8{3, 0, 1, 0, 0, 0, 0, 2} // format 3: 1 range, first=0, fd=0, sentinel=2

		fd_dict := make([dynamic]u8, alloc)
		append(&fd_dict, 29); _push_i32be(&fd_dict, i32(len(priv)))
		append(&fd_dict, 29); _push_i32be(&fd_dict, priv_off); append(&fd_dict, 18)
		fd_arr := _cff_build_index([][]u8{fd_dict[:]}, alloc)

		out := make([dynamic]u8, alloc)
		append(&out, 1, 0, 4, 4) // CFF header
		append(&out, ..name_idx)
		append(&out, ..top_idx)
		append(&out, ..str_idx)
		append(&out, ..g_subr_idx)
		// charset
		append(&out, ..charset[:])
		if is_cid {
			append(&out, ..fd_arr)
			append(&out, ..fd_select[:])
		}
		append(&out, ..cs_idx)
		append(&out, ..priv)
		return out[:]
	}

	// Pass 1 to get exact offsets (all top ops use fixed 5-byte integers so offsets don't shift lengths!).
	p1 := _build_cff_blob(is_cid, name_idx, str_idx, g_subr_idx, cs_idx, priv[:], 0, 0, 0, 0, 0, alloc)
	_ = p1
	top_dummy := _build_cff_blob(is_cid, name_idx, str_idx, g_subr_idx, cs_idx, priv[:], 1, 1, 1, 1, 1, alloc)
	_ = top_dummy

	// Compute exact deterministic offsets
	top_test := make([dynamic]u8, alloc)
	if is_cid {
		_cff_num_bytes(&top_test, 391); _cff_num_bytes(&top_test, 392); _cff_num_bytes(&top_test, 0); append(&top_test, 12, 30)
		append(&top_test, 29, 0, 0, 0, 0, 12, 36)
		append(&top_test, 29, 0, 0, 0, 0, 12, 37)
	} else {
		append(&top_test, 29, 0, 0, 0, 0, 29, 0, 0, 0, 0, 18)
	}
	append(&top_test, 29, 0, 0, 0, 0, 15, 29, 0, 0, 0, 0, 17)
	top_idx_len := len(_cff_build_index([][]u8{top_test[:]}, alloc))

	base := 4 + len(name_idx) + top_idx_len + len(str_idx) + len(g_subr_idx)
	charset_off := i32(base)
	cur := base + 3
	fda_off := i32(0)
	fds_off := i32(0)
	if is_cid {
		fda_off = i32(cur)
		fd_dict_len := 11 // 29 + 4 + 29 + 4 + 18
		fd_arr_len := 3 + 4 + 4 + fd_dict_len
		cur += fd_arr_len
		fds_off = i32(cur)
		cur += 8
	}
	cs_off := i32(cur)
	priv_off := cs_off + i32(len(cs_idx))
	return _build_cff_blob(is_cid, name_idx, str_idx, g_subr_idx, cs_idx, priv[:], charset_off, cs_off, priv_off, fda_off, fds_off, alloc)
}

// -----------------------------------------------------------------------------
// 1. Predefined CJK CMaps Tests
// -----------------------------------------------------------------------------

@(test)
test_cjk_predefined_cmaps_and_unicode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	required := [?]string{
		"Identity-H", "Identity-V",
		"UniJIS-UCS2-H", "UniJIS-UCS2-V",
		"UniGB-UCS2-H", "UniGB-UCS2-V",
		"UniCNS-UCS2-H", "UniCNS-UCS2-V",
		"UniKS-UCS2-H", "UniKS-UCS2-V",
		"90ms-RKSJ-H", "90ms-RKSJ-V",
		"EUC-H", "EUC-V",
		"GBK-EUC-H", "GBK-EUC-V",
		"B5pc-H", "B5pc-V",
		"KSCms-UHC-H", "KSCms-UHC-V",
	}

	for name in required {
		testing.expect(t, font.cjk_cmap_is_predefined(name), name)
		cm: font.CMap_Table
		info, err := font.cjk_cmap_build(&cm, name)
		testing.expect_value(t, err, font.Font_Error.None)
		want_v := strings.has_suffix(name, "-V")
		testing.expect_value(t, cm.wmode, font.CMap_Writing_Mode.Vertical if want_v else font.CMap_Writing_Mode.Horizontal)
		testing.expect_value(t, info.wmode, cm.wmode)
		font.cmap_destroy(&cm)
	}

	// Verify Shift-JIS mixed 1-byte/2-byte segmentation and JIS X 0208 Hiragana decoding (`90ms-RKSJ-H`)
	{
		cm: font.CMap_Table
		info, err := font.cjk_cmap_build(&cm, "90ms-RKSJ-H")
		testing.expect_value(t, err, font.Font_Error.None)
		defer font.cmap_destroy(&cm)

		stream := [?]u8{'A', 0xB1, 0x82, 0xA0} // 'A' (1B), halfwidth 'ｱ' (1B), Hiragana 'あ' (2B)
		c0, u0, ok0 := font.cmap_next_cid(&cm, stream[0:])
		testing.expect(t, ok0 && u0 == 1 && c0 == 34) // 'A' = CID 34
		r0, rok0 := font.cjk_code_to_rune(info.kind, stream[0:1])
		testing.expect(t, rok0 && r0 == 'A')

		c1, u1, ok1 := font.cmap_next_cid(&cm, stream[1:])
		testing.expect(t, ok1 && u1 == 1 && c1 == 342) // 0xB1 = 0xA1 + 16 -> 326 + 16
		r1, rok1 := font.cjk_code_to_rune(info.kind, stream[1:2])
		testing.expect(t, rok1 && r1 == 'ｱ')

		_, u2, _ := font.cmap_next_cid(&cm, stream[2:])
		testing.expect_value(t, u2, 2)
		r2, rok2 := font.cjk_code_to_rune(info.kind, stream[2:4])
		testing.expect(t, rok2 && r2 == 'あ')
	}

	// Verify EUC-JP (`EUC-V`), UniJIS-UCS2-H, GBK-EUC-H, B5pc-H, KSCms-UHC-V
	{
		cm: font.CMap_Table
		info, err := font.cjk_cmap_build(&cm, "EUC-V")
		testing.expect_value(t, err, font.Font_Error.None)
		defer font.cmap_destroy(&cm)
		testing.expect_value(t, cm.wmode, font.CMap_Writing_Mode.Vertical)
		euc_stream := [?]u8{'B', 0x8E, 0xB1, 0xA4, 0xA2}
		_, l0, ok0 := font.cmap_next_cid(&cm, euc_stream[0:])
		_, l1, ok1 := font.cmap_next_cid(&cm, euc_stream[1:])
		_, l2, _   := font.cmap_next_cid(&cm, euc_stream[3:])
		testing.expect(t, ok0 && l0 == 1 && ok1 && l1 == 2 && l2 == 2)
		r2, rok2 := font.cjk_code_to_rune(info.kind, euc_stream[3:5])
		testing.expect(t, rok2 && r2 == 'あ')
	}
	{
		cm: font.CMap_Table
		info, err := font.cjk_cmap_build(&cm, "UniJIS-UCS2-H")
		testing.expect_value(t, err, font.Font_Error.None)
		defer font.cmap_destroy(&cm)
		runes: [4]rune
		cnt, ok := font.cmap_lookup_unicode(&cm, []u8{0x30, 0x42}, runes[:])
		testing.expect(t, ok && cnt == 1 && runes[0] == 'あ')
		r, rok := font.cjk_code_to_rune(info.kind, []u8{0x6F, 0x22})
		testing.expect(t, rok && r == '漢')
	}
	{
		cm: font.CMap_Table
		info, err := font.cjk_cmap_build(&cm, "GBK-EUC-H")
		testing.expect_value(t, err, font.Font_Error.None)
		defer font.cmap_destroy(&cm)
		_, used, _ := font.cmap_next_cid(&cm, []u8{0xA3, 0xC1})
		testing.expect_value(t, used, 2)
		r, ok := font.cjk_code_to_rune(info.kind, []u8{0xA3, 0xC1})
		testing.expect(t, ok && r == 'Ａ')
	}
	{
		cm: font.CMap_Table
		info, err := font.cjk_cmap_build(&cm, "B5pc-H")
		testing.expect_value(t, err, font.Font_Error.None)
		defer font.cmap_destroy(&cm)
		_, used, _ := font.cmap_next_cid(&cm, []u8{0xA1, 0x40})
		testing.expect_value(t, used, 2)
		r, ok := font.cjk_code_to_rune(info.kind, []u8{0xA1, 0x40})
		testing.expect(t, ok && r == '\u3000')
	}
	{
		cm: font.CMap_Table
		info, err := font.cjk_cmap_build(&cm, "KSCms-UHC-V")
		testing.expect_value(t, err, font.Font_Error.None)
		defer font.cmap_destroy(&cm)
		testing.expect_value(t, cm.wmode, font.CMap_Writing_Mode.Vertical)
		_, used, _ := font.cmap_next_cid(&cm, []u8{0x81, 0x41})
		testing.expect_value(t, used, 2)
		r, ok := font.cjk_code_to_rune(info.kind, []u8{0xA3, 0xC1})
		testing.expect(t, ok && r == 'Ａ')
	}
}

// -----------------------------------------------------------------------------
// 2. Standard-14 Font Metrics, Aliases, TTC, and System/Geometric Fallbacks
// -----------------------------------------------------------------------------

@(test)
test_standard14_widths_aliases_and_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect_value(t, font.std14_canonical_id("Helvetica-Bold"), font.Std14_ID.Helvetica_Bold)
	testing.expect_value(t, font.std14_canonical_id("Arial-BoldMT"), font.Std14_ID.Helvetica_Bold)
	testing.expect_value(t, font.std14_canonical_id("TimesNewRomanPS-ItalicMT"), font.Std14_ID.Times_Italic)
	testing.expect_value(t, font.std14_canonical_id("CourierNewPSMT"), font.Std14_ID.Courier)
	testing.expect_value(t, font.std14_canonical_id("SymbolMT"), font.Std14_ID.Symbol)
	testing.expect_value(t, font.std14_canonical_id("ZapfDingbatsITC"), font.Std14_ID.ZapfDingbats)
	testing.expect_value(t, font.std14_canonical_id("ABCDEF+Helvetica"), font.Std14_ID.Helvetica)

	w_m, ok_m := font.std14_glyph_width(.Helvetica_Bold, "M")
	w_i, ok_i := font.std14_glyph_width(.Helvetica_Bold, "I")
	w_c, ok_c := font.std14_glyph_width(.Courier, "W")
	w_s, ok_s := font.std14_glyph_width(.Symbol, "alpha")
	w_z, ok_z := font.std14_glyph_width(.ZapfDingbats, "a1")
	testing.expect(t, ok_m && w_m == 833)
	testing.expect(t, ok_i && w_i == 278)
	testing.expect(t, ok_c && w_c == 600)
	testing.expect(t, ok_s && w_s == 631)
	testing.expect(t, ok_z && w_z == 974)

	// PDF matching `conforme.py` `fuente_estandar`: Helvetica-Bold with NO /Widths or /FontDescriptor
	pdf_bytes := _build_pdf_bytes([]_Pdf_Obj_Def{
		{1, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, transmute([]u8)string("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")},
		{3, transmute([]u8)string("<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 5 0 R >> >> >>")},
		{5, transmute([]u8)string("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>")},
	})

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	reg: font.Fallback_Registry
	font.fallback_registry_init(&reg)
	defer font.fallback_registry_destroy(&reg)

	rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 5, gen = 0}, pdf.Obj_Ref{num = 5, gen = 0}, &reg)
	testing.expect_value(t, ferr, font.Font_Error.None)
	defer font.font_destroy(&rf)

	out: font.Outline
	font.outline_init(&out)
	defer font.outline_destroy(&out)

	fc_m, _ := font.font_next_code(&rf, []u8{'M'})
	testing.expect(t, math.abs(font.font_code_advance_text(&rf, fc_m, &reg).x - 0.833) < 1e-6)
	oerr := font.font_extract_code_outline(&rf, fc_m, &out, fallbacks = &reg)
	testing.expect_value(t, oerr, font.Font_Error.None)
	testing.expect(t, len(out.segments) > 0)
	testing.expect(t, math.abs(out.advance_width - 0.833) < 1e-6)

	// Verify geometric .notdef box directly when fallbacks = nil
	fc_i, _ := font.font_next_code(&rf, []u8{'I'})
	testing.expect(t, math.abs(font.font_code_advance_text(&rf, fc_i).x - 0.278) < 1e-6)
	testing.expect_value(t, font.font_extract_code_outline(&rf, fc_i, &out, fallbacks = nil), font.Font_Error.None)
	testing.expect(t, len(out.segments) >= 8) // hollow rectangle box (outer + inner contours)
	testing.expect(t, math.abs(out.advance_width - 0.278) < 1e-6)
}

// -----------------------------------------------------------------------------
// 3. Synthetic TTC Collection Parsing & System TTC Caching
// -----------------------------------------------------------------------------

@(test)
test_ttc_parsing_and_face_selection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Build two SFNT faces packed inside one `ttcf` TrueType Collection
	// Face 0: UPM 1000 box [0..500]
	// Face 1: UPM 2000 box [0..1000]
	build_raw_tables :: proc(upm: u16, box_w: i16, alloc := context.temp_allocator) -> []_SFNT_Entry {
		g1 := _make_box_simple_glyph(0, 0, box_w, box_w, nil, alloc)
		loca := make([dynamic]u8, alloc)
		_push_u32be(&loca, 0); _push_u32be(&loca, 0); _push_u32be(&loca, u32(len(g1)))
		hmtx := make([dynamic]u8, alloc)
		_push_u16be(&hmtx, upm); _push_i16be(&hmtx, 0)
		_push_u16be(&hmtx, upm / 2); _push_i16be(&hmtx, 0)
		res := make([]_SFNT_Entry, 7, alloc)
		res[0] = {"cmap", _make_cmap_fmt4(3, 1, 'A', 1, alloc), 0, 0, false}
		res[1] = {"glyf", g1, 0, 0, false}
		res[2] = {"head", _make_head(upm, 1, alloc), 0, 0, false}
		res[3] = {"hhea", _make_hhea(2, alloc), 0, 0, false}
		res[4] = {"hmtx", hmtx[:], 0, 0, false}
		res[5] = {"loca", loca[:], 0, 0, false}
		res[6] = {"maxp", _make_maxp(2, alloc), 0, 0, false}
		return res
	}

	f0 := build_raw_tables(1000, 400)
	f1 := build_raw_tables(2000, 900)

	// TTC layout: [ttcf 12B + 2 offsets 8B = 20B] | [dir0 12+7*16=124B] | [dir1 124B] | [data0...] | [data1...]
	ttc := make([dynamic]u8, context.temp_allocator)
	append(&ttc, 't', 't', 'c', 'f')
	_push_u32be(&ttc, 0x00010000)
	_push_u32be(&ttc, 2)
	dir0_off := u32(20)
	dir1_off := u32(20 + 12 + len(f0) * 16)
	_push_u32be(&ttc, dir0_off)
	_push_u32be(&ttc, dir1_off)

	data_cursor := u32(20 + 2 * (12 + len(f0) * 16))
	resize(&ttc, int(data_cursor))

	write_sfnt_dir :: proc(buf: ^[dynamic]u8, dir_off: u32, entries: []_SFNT_Entry, cursor: ^u32) {
		p := int(dir_off)
		// version 0x00010000, numTables=7, searchRange=64, entrySelector=2, rangeShift=48
		buf[p+0] = 0; buf[p+1] = 1; buf[p+2] = 0; buf[p+3] = 0
		buf[p+4] = 0; buf[p+5] = u8(len(entries))
		buf[p+6] = 0; buf[p+7] = 64
		buf[p+8] = 0; buf[p+9] = 2
		buf[p+10] = 0; buf[p+11] = u8(len(entries) * 16 - 64)
		p += 12
		for e in entries {
			off := cursor^
			buf[p+0] = e.tag[0]; buf[p+1] = e.tag[1]; buf[p+2] = e.tag[2]; buf[p+3] = e.tag[3]
			buf[p+8]  = u8(off >> 24); buf[p+9]  = u8(off >> 16); buf[p+10] = u8(off >> 8); buf[p+11] = u8(off)
			ln := u32(len(e.data))
			buf[p+12] = u8(ln >> 24); buf[p+13] = u8(ln >> 16); buf[p+14] = u8(ln >> 8); buf[p+15] = u8(ln)
			p += 16
			append(buf, ..e.data)
			pad := (4 - (len(e.data) % 4)) % 4
			for _ in 0..<pad { append(buf, 0) }
			cursor^ = u32(len(buf))
		}
	}
	write_sfnt_dir(&ttc, dir0_off, f0, &data_cursor)
	write_sfnt_dir(&ttc, dir1_off, f1, &data_cursor)

	cnt, is_ttc := font.sfnt_ttc_count(ttc[:])
	testing.expect(t, is_ttc && cnt == 2)

	sf0, err0 := font.sfnt_parse_face(ttc[:], 0)
	testing.expect_value(t, err0, font.Font_Error.None)
	defer font.sfnt_destroy(&sf0)
	testing.expect_value(t, sf0.units_per_em, u16(1000))

	sf1, err1 := font.sfnt_parse_face(ttc[:], 1)
	testing.expect_value(t, err1, font.Font_Error.None)
	defer font.sfnt_destroy(&sf1)
	testing.expect_value(t, sf1.units_per_em, u16(2000))

	out: font.Outline
	font.outline_init(&out)
	defer font.outline_destroy(&out)
	testing.expect_value(t, font.sfnt_extract_glyph_outline(&sf1, 1, &out), font.Font_Error.None)
	testing.expect_value(t, out.bbox.x1, 900.0)
}

// -----------------------------------------------------------------------------
// 4. Type0 Mixed Embedded CMap (`type0_cmap`) & Vertical (`identity_v`) Tests
// -----------------------------------------------------------------------------

@(test)
test_pdf_type0_mixed_cmap_and_identity_v :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ttf := _make_minimal_caja_ttf()

	// Embedded mixed 1-byte `<00><7F>` + 2-byte `<8000><FFFF>` CMap matching `conforme.py` `type0_cmap`
	cmap_src := `/CIDInit /ProcSet findresource begin 12 dict begin begincmap
/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> def
/CMapName /Mixta def
/CMapType 1 def
2 begincodespacerange
<00> <7F>
<8000> <FFFF>
endcodespacerange
1 begincidrange
<8123> <8123> 1
endcidrange
endcmap CMapName currentdict /CMap defineresource pop end end`

	pdf_bytes := _build_pdf_bytes([]_Pdf_Obj_Def{
		{1, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, transmute([]u8)string("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")},
		{3, transmute([]u8)string("<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 5 0 R /F2 9 0 R >> >> >>")},
		{5, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /Caja /Encoding 8 0 R /DescendantFonts [6 0 R] >>")},
		{6, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Caja /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /CIDToGIDMap /Identity /DW 1000 /FontDescriptor 7 0 R >>")},
		{7, transmute([]u8)fmt.tprintf("<< /Type /FontDescriptor /FontName /Caja /Flags 4 /FontBBox [-200 -300 1200 1200] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 /FontFile2 10 0 R >>")},
		{8, _make_pdf_stream("", transmute([]u8)cmap_src)},
		{9, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /CajaV /Encoding /Identity-V /DescendantFonts [11 0 R] >>")},
		{10, _make_pdf_stream(fmt.tprintf("/Length1 %d", len(ttf)), ttf)},
		{11, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /CajaV /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /CIDToGIDMap /Identity /DW 1000 /W2 [10 10 -900 450 800] /FontDescriptor 7 0 R >>")},
	})

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	// Test mixed CMap Type0 font (/F1 = obj 5)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 5, gen = 0}, pdf.Obj_Ref{num = 5, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		fc, used := font.font_next_code(&rf, []u8{0x81, 0x23})
		testing.expect_value(t, used, 2)
		testing.expect(t, fc.cid_mapped && fc.cid == 1)
		testing.expect(t, !font.font_is_vertical(&rf))

		out: font.Outline
		font.outline_init(&out)
		defer font.outline_destroy(&out)
		testing.expect_value(t, font.font_extract_code_outline(&rf, fc, &out), font.Font_Error.None)
		testing.expect(t, len(out.segments) > 0)
		// Box [-200..1200] at 1000 UPM -> [-0.2 .. 1.2] in 1-pt text space
		testing.expect(t, math.abs(out.bbox.x0 - (-0.2)) < 1e-6)
		testing.expect(t, math.abs(out.bbox.x1 - 1.2) < 1e-6)
	}

	// Test Identity-V vertical Type0 font (/F2 = obj 9)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 9, gen = 0}, pdf.Obj_Ref{num = 9, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		testing.expect(t, font.font_is_vertical(&rf))

		// CID 1 -> default DW2 [880 -1000], DW 1000 => origin (-0.5, -0.88), advance (0, -1.0)
		fc1, u1 := font.font_next_code(&rf, []u8{0x00, 0x01})
		testing.expect_value(t, u1, 2)
		orig1 := font.font_code_vertical_origin_text(&rf, fc1)
		adv1  := font.font_code_advance_text(&rf, fc1)
		testing.expect(t, math.abs(orig1.x - (-0.5)) < 1e-6 && math.abs(orig1.y - (-0.88)) < 1e-6)
		testing.expect(t, math.abs(adv1.x) < 1e-6 && math.abs(adv1.y - (-1.0)) < 1e-6)

		// CID 10 -> explicit W2 [10 10 -900 450 800] => origin (-0.45, -0.8), advance (0, -0.9)
		fc10, u10 := font.font_next_code(&rf, []u8{0x00, 0x0A})
		testing.expect_value(t, u10, 2)
		orig10 := font.font_code_vertical_origin_text(&rf, fc10)
		adv10  := font.font_code_advance_text(&rf, fc10)
		testing.expect(t, math.abs(orig10.x - (-0.45)) < 1e-6 && math.abs(orig10.y - (-0.8)) < 1e-6)
		testing.expect(t, math.abs(adv10.x) < 1e-6 && math.abs(adv10.y - (-0.9)) < 1e-6)
	}
}

// -----------------------------------------------------------------------------
// 5. Type3, /Differences, RunLength Codec Fallback, Type1, CFF, and ToUnicode
// -----------------------------------------------------------------------------

@(test)
test_pdf_type3_differences_codec_fallback_cff_and_type1 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ttf := _make_minimal_caja_ttf()
	rle_ttf := _make_rle_encoded(ttf)
	cff_simple := _make_minimal_cff_font(false)
	cff_cid := _make_minimal_cff_font(true)

	// Minimal PFA Type1 font with cleartext encoding + encrypted Private section containing 1 glyph `/B`
	pfa_claro := "%!PS-AdobeFont-1.0: TestT1 1.0\n/FontMatrix [0.001 0 0 0.001 0 0] readonly def\n/Encoding StandardEncoding def\ncurrentfile eexec\n"
	cs_raw := [?]u8{0x11, 0x22, 0x33, 0x44, 139, 248, 236, 13, 14} // 4B IV + hsbw(0, 600) + endchar (9 bytes!)
	cs_enc := _t1_encrypt(cs_raw[:], 4330)
	priv_buf := make([dynamic]u8, context.temp_allocator)
	append(&priv_buf, ..transmute([]u8)string("\xAA\xBB\xCC\xDD/lenIV 4 def\n/CharStrings 1 dict dup begin\n/B 9 RD "))
	append(&priv_buf, ..cs_enc)
	append(&priv_buf, ..transmute([]u8)string(" ND\nend\n"))
	eexec_enc := _t1_encrypt(priv_buf[:], 55665)
	pfa := make([dynamic]u8, context.temp_allocator)
	append(&pfa, ..transmute([]u8)pfa_claro)
	append(&pfa, ..eexec_enc)

	tounicode := `/CIDInit /ProcSet findresource begin 12 dict begin begincmap
/CMapName /TestTU def
/CMapType 2 def
1 begincodespacerange <00> <FF> endcodespacerange
1 beginbfchar <41> <0058> endbfchar
endcmap CMapName currentdict /CMap defineresource pop end end`

	pdf_bytes := _build_pdf_bytes([]_Pdf_Obj_Def{
		{1, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, transmute([]u8)string("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")},
		{3, transmute([]u8)string("<< /Type /Page /Parent 2 0 R >>")},
		// 5: Type3 font
		{5, transmute([]u8)string("<< /Type /Font /Subtype /Type3 /FontBBox [0 0 100 100] /FontMatrix [0.01 0 0 0.01 0 0] /CharProcs << /Box 6 0 R >> /Encoding << /Type /Encoding /Differences [65 /Box] >> /FirstChar 65 /LastChar 65 /Widths [80] /Resources << /ProcSet [/PDF] >> >>")},
		{6, _make_pdf_stream("", transmute([]u8)string("80 0 0 0 80 80 d1 0 0 80 80 re f"))},
		// 7: TrueType via RunLengthDecode (/Filter /RunLengthDecode -> codec fallback!) + ToUnicode
		{7, transmute([]u8)string("<< /Type /Font /Subtype /TrueType /BaseFont /CajaRLE /FirstChar 65 /LastChar 65 /Widths [1000] /Encoding /WinAnsiEncoding /FontDescriptor 8 0 R /ToUnicode 15 0 R >>")},
		{8, transmute([]u8)string("<< /Type /FontDescriptor /FontName /CajaRLE /Flags 32 /FontFile2 9 0 R >>")},
		{9, _make_pdf_stream("/Filter /RunLengthDecode", rle_ttf)},
		// 10: Type1 with /FontFile3 /Type1C (CFF) + /Differences
		{10, transmute([]u8)string("<< /Type /Font /Subtype /Type1 /BaseFont /TestCFF /Encoding << /Type /Encoding /BaseEncoding /WinAnsiEncoding /Differences [66 /A] >> /FontDescriptor 11 0 R >>")},
		{11, transmute([]u8)string("<< /Type /FontDescriptor /FontName /TestCFF /Flags 32 /FontFile3 12 0 R >>")},
		{12, _make_pdf_stream("/Subtype /Type1C", cff_simple)},
		// 13: Type1 with /FontFile (PFA)
		{13, transmute([]u8)string("<< /Type /Font /Subtype /Type1 /BaseFont /TestT1 /FontDescriptor 14 0 R >>")},
		{14, transmute([]u8)fmt.tprintf("<< /Type /FontDescriptor /FontName /TestT1 /Flags 32 /FontFile 16 0 R >>")},
		{15, _make_pdf_stream("", transmute([]u8)tounicode)},
		{16, _make_pdf_stream(fmt.tprintf("/Length1 %d /Length2 %d /Length3 0", len(pfa_claro), len(eexec_enc)), pfa[:])},
		// 17: Type0 CIDFontType0 with /CIDFontType0C
		{17, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /TestCIDCFF /Encoding /Identity-H /DescendantFonts [18 0 R] >>")},
		{18, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /TestCIDCFF /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 500 /W [34 34 620] /FontDescriptor 19 0 R >>")},
		{19, transmute([]u8)string("<< /Type /FontDescriptor /FontName /TestCIDCFF /Flags 4 /FontFile3 20 0 R >>")},
		{20, _make_pdf_stream("/Subtype /CIDFontType0C", cff_cid)},
	})

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	// Verify Type3 font (obj 5)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 5, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		fc, _ := font.font_next_code(&rf, []u8{'A'})
		adv := font.font_code_advance_text(&rf, fc)
		testing.expect(t, math.abs(adv.x - 0.8) < 1e-6) // 80 * FontMatrix.a (0.01) = 0.8
		gp, has_gp := font.font_type3_charproc(&rf, 'A')
		testing.expect(t, has_gp && gp.name == "Box")
		res_dict, has_res := font.font_type3_resources(&rf)
		testing.expect(t, has_res && len(res_dict.entries) == 1)
	}

	// Verify RunLength-decoded FontFile2 TrueType + ToUnicode (obj 7)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 7, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		testing.expect_value(t, rf.embedded_kind, font.Embedded_Font_Kind.TrueType)
		fc, _ := font.font_next_code(&rf, []u8{'A'})
		runes: [4]rune
		testing.expect_value(t, font.font_code_to_unicode(&rf, fc, runes[:]), 1)
		testing.expect_value(t, runes[0], 'X') // ToUnicode mapped 0x41 -> U+0058 ('X')!

		out: font.Outline
		font.outline_init(&out)
		defer font.outline_destroy(&out)
		testing.expect_value(t, font.font_extract_code_outline(&rf, fc, &out), font.Font_Error.None)
		testing.expect(t, len(out.segments) > 0)
	}

	// Verify CFF Type1C + /Differences remapping code 66 ('B') -> /A (obj 10)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 10, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		testing.expect_value(t, rf.embedded_kind, font.Embedded_Font_Kind.CFF)
		fc, _ := font.font_next_code(&rf, []u8{'B'})
		out: font.Outline
		font.outline_init(&out)
		defer font.outline_destroy(&out)
		testing.expect_value(t, font.font_extract_code_outline(&rf, fc, &out), font.Font_Error.None)
		testing.expect(t, len(out.segments) > 0 && math.abs(out.bbox.x1 - 0.5) < 1e-6)
	}

	// Verify PFA Type1 (obj 13)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 13, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		testing.expect_value(t, rf.embedded_kind, font.Embedded_Font_Kind.Type1)
		testing.expect(t, math.abs(font.font_simple_width_units(&rf, 'B') - 600.0) < 1e-6)
	}

	// Verify CIDFontType0 /CIDFontType0C (obj 17)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 17, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		testing.expect_value(t, rf.embedded_kind, font.Embedded_Font_Kind.CFF)
		fc, _ := font.font_next_code(&rf, []u8{0x00, 34})
		testing.expect(t, math.abs(font.font_code_advance_text(&rf, fc).x - 0.620) < 1e-6)
		out: font.Outline
		font.outline_init(&out)
		defer font.outline_destroy(&out)
		testing.expect_value(t, font.font_extract_code_outline(&rf, fc, &out), font.Font_Error.None)
		testing.expect(t, len(out.segments) > 0)
	}
}

// -----------------------------------------------------------------------------
// 6. Hostile Bounds: cadena_repetida, giant /W & /W2, 250k /W, Font_Cache
// -----------------------------------------------------------------------------

@(test)
test_hostile_widths_giant_cid_ranges_and_250k_w_cache :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// (a) cadena_repetida + giant 9-quintillion /W + max-i64 /W2
	rep_refs := strings.repeat("6 0 R ", 50_000, context.temp_allocator)
	huge_str := strings.repeat("x", 65536, context.temp_allocator)

	// Build 250,000 /W entries `c [1]` inline (`fuente_directa` / `fuentes_alias` pattern)
	w_250k := make([dynamic]u8, 0, 2_400_000, context.temp_allocator)
	append(&w_250k, ..transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /F250K /Encoding /Identity-H /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /F250K /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /CIDToGIDMap /Identity /DW 500 /W ["))
	for k in 0..<250_000 {
		// Encode integer + ` [1] ` without fmt overhead per iteration
		buf: [16]u8
		n := 0
		v := k
		if v == 0 {
			buf[0] = '0'; n = 1
		} else {
			rev: [16]u8
			rn := 0
			for v > 0 {
				rev[rn] = u8('0' + (v % 10))
				rn += 1
				v /= 10
			}
			for j in 0..<rn {
				buf[j] = rev[rn - 1 - j]
			}
			n = rn
		}
		append(&w_250k, ..buf[:n])
		w_val := u8('1' + (k % 9))
		append(&w_250k, ' ', '[', w_val, ']', ' ')
	}
	append(&w_250k, ..transmute([]u8)string("] >>] >>"))

	pdf_bytes := _build_pdf_bytes([]_Pdf_Obj_Def{
		{1, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, transmute([]u8)string("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")},
		{3, transmute([]u8)string("<< /Type /Page /Parent 2 0 R >>")},
		// cadena_repetida font
		{5, transmute([]u8)fmt.tprintf("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 0 /LastChar 255 /Widths [%s] >>", rep_refs)},
		{6, transmute([]u8)fmt.tprintf("(%s)", huge_str)},
		// giant 9e18 /W and max-i64 /W2
		{7, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /GiantW /Encoding /Identity-V /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /GiantW /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /CIDToGIDMap /Identity /DW 600 /W [-9000000000000000000 9000000000000000000 500] /W2 [9223372036854775807 9223372036854775807 -1000 500 880] >>] >>")},
		// 250k /W entries
		{8, w_250k[:]},
	})

	opts := pdf.DEFAULT_OPEN_OPTIONS
	opts.max_tokens_per_obj = 2_000_000
	doc, derr := pdf.open_bytes(pdf_bytes, opts)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	t0 := time.now()

	// cadena_repetida resolves cleanly without expanding 50k copies of the 64KB string
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 5, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)
		// Non-numeric width slot degrades cleanly to Helvetica's MissingWidth (278)
		testing.expect_value(t, font.font_simple_width_units(&rf, 'A'), 278.0)
	}

	// Giant 9e18 /W and 9223372036854775807 /W2 resolve instantly
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 7, gen = 0})
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		fc, _ := font.font_next_code(&rf, []u8{0x12, 0x34})
		// Horizontal /W returns 500 (`w0 = 500`), so default vertical vx = 250 (`-0.25`) and advance = -1.0
		orig := font.font_code_vertical_origin_text(&rf, fc)
		adv  := font.font_code_advance_text(&rf, fc)
		testing.expect(t, math.abs(orig.x - (-0.25)) < 1e-6 && math.abs(orig.y - (-0.88)) < 1e-6)
		testing.expect(t, math.abs(adv.y - (-1.0)) < 1e-6)
	}

	// 250,000 /W entries + Font_Cache across 100,000 lookups
	{
		cache: font.Resolved_Font_Cache
		font.font_cache_init(&cache)
		defer font.font_cache_destroy(&cache)

		ref8 := pdf.Obj_Ref{num = 8, gen = 0}
		rf, ferr := font.font_cache_get_or_resolve(&cache, &doc, ref8, ref8)
		testing.expect_value(t, ferr, font.Font_Error.None)
		if ferr == .None {
			// Lookup CID 0xABCD (43981): expected width = `1 + (43981 % 9)` = 7 -> 0.007 in text space
			fc, _ := font.font_next_code(rf, []u8{0xAB, 0xCD})
			want_w := f64(1 + (43981 % 9)) * 0.001
			testing.expect(t, math.abs(font.font_code_advance_text(rf, fc).x - want_w) < 1e-9)

			// Simulate 100,000 cached `Tf` lookups
			for _ in 0..<100_000 {
				cached_rf, cerr := font.font_cache_get_or_resolve(&cache, &doc, ref8, ref8)
				if cerr != .None || cached_rf != rf {
					testing.fail_now(t, "cache hit mismatch")
				}
			}
		}
	}

	elapsed_ms := time.duration_milliseconds(time.since(t0))
	testing.expect(t, elapsed_ms < 5000.0)
}

// -----------------------------------------------------------------------------
// 7. /FontFile3 /OpenType (OTTO CFF) and Symbol/ZapfDingbats/CJK Fallbacks
// -----------------------------------------------------------------------------

@(test)
test_pdf_opentype_cff_and_symbol_zapf_cjk_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Build minimal OTTO SFNT wrapping CFF table (`CFF `)
	cff_blob := _make_minimal_cff_font(false)
	hmtx := make([dynamic]u8, context.temp_allocator)
	_push_u16be(&hmtx, 1000); _push_i16be(&hmtx, 0)
	_push_u16be(&hmtx, 600);  _push_i16be(&hmtx, 0)

	otf_raw := _build_sfnt([]_SFNT_Entry{
		{"CFF ", cff_blob, 0, 0, false},
		{"cmap", _make_cmap_fmt4(3, 1, 'A', 1), 0, 0, false},
		{"head", _make_head(1000, 1), 0, 0, false},
		{"hhea", _make_hhea(2), 0, 0, false},
		{"hmtx", hmtx[:], 0, 0, false},
		{"maxp", _make_maxp(2), 0, 0, false},
	})
	// Patch SFNT magic 0x00010000 -> 'OTTO'
	otf := make([]u8, len(otf_raw), context.temp_allocator)
	copy(otf, otf_raw)
	otf[0] = 'O'; otf[1] = 'T'; otf[2] = 'T'; otf[3] = 'O'

	pdf_bytes := _build_pdf_bytes([]_Pdf_Obj_Def{
		{1, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, transmute([]u8)string("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")},
		{3, transmute([]u8)string("<< /Type /Page /Parent 2 0 R >>")},
		// /FontFile3 /OpenType
		{5, transmute([]u8)string("<< /Type /Font /Subtype /TrueType /BaseFont /TestOTF /Encoding /WinAnsiEncoding /FontDescriptor 6 0 R >>")},
		{6, transmute([]u8)string("<< /Type /FontDescriptor /FontName /TestOTF /Flags 32 /FontFile3 7 0 R >>")},
		{7, _make_pdf_stream("/Subtype /OpenType", otf)},
		// Standard-14 Symbol & ZapfDingbats
		{8, transmute([]u8)string("<< /Type /Font /Subtype /Type1 /BaseFont /Symbol >>")},
		{9, transmute([]u8)string("<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats >>")},
		// Unembedded CJK Type0 (`UniJIS-UCS2-H` + `Adobe-Japan1`)
		{10, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /Ryumin-Light /Encoding /UniJIS-UCS2-H /DescendantFonts [11 0 R] >>")},
		{11, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Ryumin-Light /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> /DW 1000 >>")},
	})

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	reg: font.Fallback_Registry
	font.fallback_registry_init(&reg)
	defer font.fallback_registry_destroy(&reg)

	out: font.Outline
	font.outline_init(&out)
	defer font.outline_destroy(&out)

	// OpenType /FontFile3 /OpenType
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 5, gen = 0}, pdf.Obj_Ref{num = 5, gen = 0}, &reg)
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)
		testing.expect_value(t, rf.embedded_kind, font.Embedded_Font_Kind.OpenType_CFF)

		fc, _ := font.font_next_code(&rf, []u8{'A'})
		testing.expect(t, math.abs(font.font_code_advance_text(&rf, fc).x - 0.600) < 1e-6)
		testing.expect_value(t, font.font_extract_code_outline(&rf, fc, &out), font.Font_Error.None)
		testing.expect(t, len(out.segments) > 0 && math.abs(out.bbox.x1 - 0.5) < 1e-6)
	}

	// Symbol ('a' = 0x61 = alpha, width 631)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 8, gen = 0}, pdf.Obj_Ref{num = 8, gen = 0}, &reg)
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		fc, _ := font.font_next_code(&rf, []u8{'a'})
		testing.expect(t, math.abs(font.font_code_advance_text(&rf, fc, &reg).x - 0.631) < 1e-6)
		testing.expect_value(t, font.font_extract_code_outline(&rf, fc, &out, fallbacks = &reg), font.Font_Error.None)
		testing.expect(t, len(out.segments) > 0)
	}

	// ZapfDingbats (0x21 = a1 U+2701, width 974)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 9, gen = 0}, pdf.Obj_Ref{num = 9, gen = 0}, &reg)
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		fc, _ := font.font_next_code(&rf, []u8{0x21})
		testing.expect(t, math.abs(font.font_code_advance_text(&rf, fc, &reg).x - 0.974) < 1e-6)
		testing.expect_value(t, font.font_extract_code_outline(&rf, fc, &out, fallbacks = &reg), font.Font_Error.None)
		testing.expect(t, len(out.segments) > 0)
	}

	// Unembedded CJK Type0 (`UniJIS-UCS2-H` + `Adobe-Japan1`)
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 10, gen = 0}, pdf.Obj_Ref{num = 10, gen = 0}, &reg)
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		fc, used := font.font_next_code(&rf, []u8{0x30, 0x42}) // U+3042 Hiragana 'あ'
		testing.expect_value(t, used, 2)
		runes: [4]rune
		testing.expect_value(t, font.font_code_to_unicode(&rf, fc, runes[:]), 1)
		testing.expect_value(t, runes[0], 'あ')
		testing.expect_value(t, font.font_extract_code_outline(&rf, fc, &out, fallbacks = &reg), font.Font_Error.None)
		testing.expect(t, len(out.segments) > 0)
	}
}

@(test)
test_cjk_predefined_2byte_tables_and_v_overrides :: proc(t: ^testing.T) {
	pdf_bytes := _build_pdf_bytes([]_Pdf_Obj_Def{
		{1, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, transmute([]u8)string("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")},
		{3, transmute([]u8)string("<< /Type /Page /Parent 2 0 R >>")},
		// GBK-EUC-H (GB1)
		{10, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /GBK /Encoding /GBK-EUC-H /DescendantFonts [20 0 R] >>")},
		{20, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /GBK /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 4 >> /DW 1000 >>")},
		// ETen-B5-H & ETen-B5-V (CNS1)
		{11, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /ETenH /Encoding /ETen-B5-H /DescendantFonts [21 0 R] >>")},
		{12, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /ETenV /Encoding /ETen-B5-V /DescendantFonts [21 0 R] >>")},
		{21, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /ETen /CIDSystemInfo << /Registry (Adobe) /Ordering (CNS1) /Supplement 4 >> /DW 1000 >>")},
		// B5pc-H (CNS1)
		{13, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /B5pc /Encoding /B5pc-H /DescendantFonts [21 0 R] >>")},
		// KSC-EUC-H, KSC-EUC-V, KSCms-UHC-H (Korea1)
		{14, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /KSC_H /Encoding /KSC-EUC-H /DescendantFonts [22 0 R] >>")},
		{15, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /KSC_V /Encoding /KSC-EUC-V /DescendantFonts [22 0 R] >>")},
		{16, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /UHC /Encoding /KSCms-UHC-H /DescendantFonts [22 0 R] >>")},
		{22, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /KSC /CIDSystemInfo << /Registry (Adobe) /Ordering (Korea1) /Supplement 2 >> /DW 1000 >>")},
		// 90ms-RKSJ-H, 90ms-RKSJ-V, 83pv-RKSJ-H, EUC-H, EUC-V (Japan1)
		{17, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /RKSJ_H /Encoding /90ms-RKSJ-H /DescendantFonts [23 0 R] >>")},
		{18, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /RKSJ_V /Encoding /90ms-RKSJ-V /DescendantFonts [23 0 R] >>")},
		{19, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /PV83 /Encoding /83pv-RKSJ-H /DescendantFonts [23 0 R] >>")},
		{24, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /EUC_H /Encoding /EUC-H /DescendantFonts [23 0 R] >>")},
		{25, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /EUC_V /Encoding /EUC-V /DescendantFonts [23 0 R] >>")},
		{23, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Mincho /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> /DW 1000 >>")},
	})

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	reg: font.Fallback_Registry
	font.fallback_registry_init(&reg)
	defer font.fallback_registry_destroy(&reg)

	Check_Case :: struct {
		obj_num: u32,
		bytes:   [2]u8,
		cid:     u32,
	}
	cases := []Check_Case{
		{10, {0x81, 0x40}, 10072}, // GBK-EUC-H
		{11, {0xA1, 0x4B}, 110},   // ETen-B5-H (0xA140 + 11 -> 99 + 11 = 110)
		{12, {0xA1, 0x4B}, 13646}, // ETen-B5-V vertical override
		{13, {0xA1, 0x40}, 99},    // B5pc-H
		{14, {0xA1, 0xA2}, 102},   // KSC-EUC-H
		{15, {0xA1, 0xA2}, 8056},  // KSC-EUC-V vertical override
		{16, {0x81, 0x41}, 9333},  // KSCms-UHC-H
		{17, {0x82, 0x9F}, 842},   // 90ms-RKSJ-H Hiragana 'ぁ'
		{18, {0x82, 0x9F}, 7918},  // 90ms-RKSJ-V vertical override
		{19, {0x82, 0x9F}, 842},   // 83pv-RKSJ-H
		{24, {0xA4, 0xA1}, 842},   // EUC-H Hiragana 'ぁ'
		{25, {0xA4, 0xA1}, 7918},  // EUC-V vertical override
	}

	for c in cases {
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = c.obj_num, gen = 0}, pdf.Obj_Ref{num = c.obj_num, gen = 0}, &reg)
		testing.expect_value(t, ferr, font.Font_Error.None)
		buf := c.bytes
		fc, used := font.font_next_code(&rf, buf[:])
		testing.expect_value(t, used, 2)
		testing.expect_value(t, fc.cid, c.cid)
		font.font_destroy(&rf)
	}
}

@(test)
test_usecmap_inheritance_stream_and_cycle_guard :: proc(t: ^testing.T) {
	// CMap A: keyword usecmap + local override on <829F> -> 7777
	cmap_kw := "/CIDInit /ProcSet findresource begin 12 dict begin begincmap " +
		"/90ms-RKSJ-H usecmap " +
		"1 begincidchar <829F> 7777 endcidchar " +
		"endcmap CMapName currentdict /CMap defineresource pop end end"

	// Parent CMap stream B: dict /UseCMap /EUC-H + maps <A4A2> -> 8888
	cmap_parent := "/CIDInit /ProcSet findresource begin 12 dict begin begincmap " +
		"1 begincidchar <A4A2> 8888 endcidchar " +
		"endcmap CMapName currentdict /CMap defineresource pop end end"

	// Child CMap stream C: dict /UseCMap -> 31 0 R (parent B) + overrides <A4A3> -> 9999
	cmap_child := "/CIDInit /ProcSet findresource begin 12 dict begin begincmap " +
		"1 begincidchar <A4A3> 9999 endcidchar " +
		"endcmap CMapName currentdict /CMap defineresource pop end end"

	// Hostile cycle: 40 0 R /UseCMap 41 0 R, 41 0 R /UseCMap 40 0 R
	cmap_cyc := "/CIDInit /ProcSet findresource begin 12 dict begin begincmap " +
		"1 begincodespacerange <00> <FF> endcodespacerange " +
		"1 begincidchar <41> 5 endcidchar " +
		"endcmap CMapName currentdict /CMap defineresource pop end end"

	pdf_bytes := _build_pdf_bytes([]_Pdf_Obj_Def{
		{1, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, transmute([]u8)string("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")},
		{3, transmute([]u8)string("<< /Type /Page /Parent 2 0 R >>")},
		{10, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /F1 /Encoding 30 0 R /DescendantFonts [20 0 R] >>")},
		{11, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /F2 /Encoding 32 0 R /DescendantFonts [20 0 R] >>")},
		{12, transmute([]u8)string("<< /Type /Font /Subtype /Type0 /BaseFont /F3 /Encoding 40 0 R /DescendantFonts [20 0 R] >>")},
		{20, transmute([]u8)string("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Mincho /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> /DW 1000 >>")},
		{30, _make_pdf_stream("", transmute([]u8)cmap_kw)},
		{31, _make_pdf_stream("/UseCMap /EUC-H", transmute([]u8)cmap_parent)},
		{32, _make_pdf_stream("/UseCMap 31 0 R", transmute([]u8)cmap_child)},
		{40, _make_pdf_stream("/UseCMap 41 0 R", transmute([]u8)cmap_cyc)},
		{41, _make_pdf_stream("/UseCMap 40 0 R", transmute([]u8)cmap_cyc)},
	})

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	reg: font.Fallback_Registry
	font.fallback_registry_init(&reg)
	defer font.fallback_registry_destroy(&reg)

	// 1. Keyword usecmap inherits /90ms-RKSJ-H while child override wins
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 10, gen = 0}, pdf.Obj_Ref{num = 10, gen = 0}, &reg)
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		fc_ovr, used_o := font.font_next_code(&rf, []u8{0x82, 0x9F})
		testing.expect_value(t, used_o, 2)
		testing.expect_value(t, fc_ovr.cid, u32(7777))

		fc_inh, used_i := font.font_next_code(&rf, []u8{0x82, 0xA0})
		testing.expect_value(t, used_i, 2)
		testing.expect_value(t, fc_inh.cid, u32(843))

		fc_1b, used_1 := font.font_next_code(&rf, []u8{'A'})
		testing.expect_value(t, used_1, 1)
		testing.expect_value(t, fc_1b.cid, u32(34))
	}

	// 2. Indirect /UseCMap stream chain child -> parent -> /EUC-H
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 11, gen = 0}, pdf.Obj_Ref{num = 11, gen = 0}, &reg)
		testing.expect_value(t, ferr, font.Font_Error.None)
		defer font.font_destroy(&rf)

		fc_c, _ := font.font_next_code(&rf, []u8{0xA4, 0xA3})
		testing.expect_value(t, fc_c.cid, u32(9999))

		fc_p, _ := font.font_next_code(&rf, []u8{0xA4, 0xA2})
		testing.expect_value(t, fc_p.cid, u32(8888))

		fc_b, _ := font.font_next_code(&rf, []u8{0xA4, 0xA1})
		testing.expect_value(t, fc_b.cid, u32(842))
	}

	// 3. Circular /UseCMap chain terminates cleanly with error and zero memory leak
	{
		rf, ferr := font.font_resolve_pdf_font(&doc, pdf.Obj_Ref{num = 12, gen = 0}, pdf.Obj_Ref{num = 12, gen = 0}, &reg)
		testing.expect_value(t, ferr, font.Font_Error.Corrupt_Header)
		font.font_destroy(&rf)
	}
}

@(test)
test_font_cache_negative_cache_hostile_differences :: proc(t: ^testing.T) {
	// Font 5 fails resolution because /Differences has > 1M tokens (exceeds pdf parser limit);
	// font_cache_get_or_resolve must negative-cache the failure so 2,000 repeated Tf lookups finish in O(1).
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /Type /Encoding /Differences [")
	for _ in 0..<520_000 {
		strings.write_string(&sb, "65 /A ")
	}
	strings.write_string(&sb, "] >> >>")

	pdf_bytes := _build_pdf_bytes([]_Pdf_Obj_Def{
		{1, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, transmute([]u8)string("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")},
		{3, transmute([]u8)string("<< /Type /Page /Parent 2 0 R >>")},
		{5, transmute([]u8)strings.to_string(sb)},
		{6, transmute([]u8)string("<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>")},
	})

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	reg: font.Fallback_Registry
	font.fallback_registry_init(&reg)
	defer font.fallback_registry_destroy(&reg)

	cache: font.Resolved_Font_Cache
	font.font_cache_init(&cache)
	defer font.font_cache_destroy(&cache)

	start := time.now()
	for _ in 0..<2000 {
		_, ferr := font.font_cache_get_or_resolve(&cache, &doc, pdf.Obj_Ref{num = 5, gen = 0}, pdf.Obj_Ref{num = 5, gen = 0}, &reg)
		testing.expect(t, ferr != .None, "Hostile >1M token Differences fails cleanly")
		rf_ok, ok_err := font.font_cache_get_or_resolve(&cache, &doc, pdf.Obj_Ref{num = 6, gen = 0}, pdf.Obj_Ref{num = 6, gen = 0}, &reg)
		testing.expect_value(t, ok_err, font.Font_Error.None)
		testing.expect(t, rf_ok != nil, "Valid font still cached cleanly alongside negative-cached failure")
	}
	elapsed_ms := time.duration_milliseconds(time.diff(start, time.now()))
	testing.expect(t, elapsed_ms < 2000.0, "2,000 cached font lookups + negative hits completed quickly")
}



