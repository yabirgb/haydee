package test_engine

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "core:time"

import engine "../../../src/engine"
import pdf "../../../src/pdf"
import raster "../../../src/raster"
import sem "../../../src/semantic"

// -----------------------------------------------------------------------------
// Compact Self-Contained Font Fixture Builders
// -----------------------------------------------------------------------------

_px_rgba :: proc(fb: ^raster.Framebuffer, x, y: int) -> [4]u8 {
	if x < 0 || x >= fb.width || y < 0 || y >= fb.height {
		return {0, 0, 0, 0}
	}
	off := y * fb.stride + x * 4
	return {fb.pixels[off + 0], fb.pixels[off + 1], fb.pixels[off + 2], fb.pixels[off + 3]}
}

_push_u16 :: proc(b: ^[dynamic]u8, v: u16) {
	append(b, u8(v >> 8), u8(v))
}

_push_i16 :: proc(b: ^[dynamic]u8, v: i16) {
	_push_u16(b, u16(v))
}

_push_u32 :: proc(b: ^[dynamic]u8, v: u32) {
	append(b, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

_make_caja_ttf :: proc(x0, y0, x1, y1: i16, adv: u16 = 1000, alloc := context.temp_allocator) -> []u8 {
	// TrueType box glyph covering [x0..x1, y0..y1] in 1000 UPM at GID 1 (mapped to 'A' and GID 1 for Identity).
	g1 := make([dynamic]u8, alloc)
	_push_i16(&g1, 1)
	_push_i16(&g1, x0); _push_i16(&g1, y0); _push_i16(&g1, x1); _push_i16(&g1, y1)
	_push_u16(&g1, 3)
	_push_u16(&g1, 0)
	for _ in 0..<4 { append(&g1, 0x01) }
	xs := [4]i16{x0, x1, x1, x0}
	ys := [4]i16{y0, y0, y1, y1}
	px := i16(0)
	for x in xs { _push_i16(&g1, x - px); px = x }
	py := i16(0)
	for y in ys { _push_i16(&g1, y - py); py = y }

	loca := make([dynamic]u8, alloc)
	_push_u32(&loca, 0); _push_u32(&loca, 0); _push_u32(&loca, u32(len(g1)))

	hmtx := make([dynamic]u8, alloc)
	_push_u16(&hmtx, adv); _push_i16(&hmtx, 0)
	_push_u16(&hmtx, adv); _push_i16(&hmtx, x0)

	head := make([]u8, 54, alloc)
	head[0] = 0; head[1] = 1
	head[12] = 0x5F; head[13] = 0x0F; head[14] = 0x3C; head[15] = 0xF5
	head[18] = u8(u16(1000) >> 8); head[19] = u8(u16(1000) & 0xFF)
	head[50] = 0; head[51] = 1 // long loca

	maxp := make([]u8, 32, alloc)
	maxp[0] = 0; maxp[1] = 1
	maxp[4] = 0; maxp[5] = 2 // 2 glyphs

	hhea := make([]u8, 36, alloc)
	hhea[0] = 0; hhea[1] = 1
	hhea[4] = u8(u16(800) >> 8); hhea[5] = u8(u16(800) & 0xFF)
	dsc := transmute(u16)i16(-200)
	hhea[6] = u8(dsc >> 8); hhea[7] = u8(dsc & 0xFF)
	hhea[34] = 0; hhea[35] = 2 // 2 hMetrics

	cmap := make([dynamic]u8, alloc)
	_push_u16(&cmap, 0); _push_u16(&cmap, 1)
	_push_u16(&cmap, 3); _push_u16(&cmap, 1); _push_u32(&cmap, 12)
	_push_u16(&cmap, 4); _push_u16(&cmap, 32); _push_u16(&cmap, 0)
	_push_u16(&cmap, 4); _push_u16(&cmap, 4); _push_u16(&cmap, 1); _push_u16(&cmap, 0)
	_push_u16(&cmap, 'A'); _push_u16(&cmap, 0xFFFF)
	_push_u16(&cmap, 0)
	_push_u16(&cmap, 'A'); _push_u16(&cmap, 0xFFFF)
	delta := i16(1 - i32('A'))
	_push_i16(&cmap, delta); _push_i16(&cmap, 1)
	_push_u16(&cmap, 0); _push_u16(&cmap, 0)

	Tbl :: struct { tag: string, data: []u8 }
	tbls := [?]Tbl{
		{"cmap", cmap[:]},
		{"glyf", g1[:]},
		{"head", head},
		{"hhea", hhea},
		{"hmtx", hmtx[:]},
		{"loca", loca[:]},
		{"maxp", maxp},
	}

	out := make([dynamic]u8, alloc)
	n := len(tbls)
	_push_u32(&out, 0x00010000)
	_push_u16(&out, u16(n)); _push_u16(&out, 64); _push_u16(&out, 2); _push_u16(&out, u16(n * 16 - 64))
	cur_off := u32(12 + n * 16)
	for t in tbls {
		append(&out, t.tag[0], t.tag[1], t.tag[2], t.tag[3])
		_push_u32(&out, 0); _push_u32(&out, cur_off); _push_u32(&out, u32(len(t.data)))
		pad := (4 - (len(t.data) % 4)) % 4
		cur_off += u32(len(t.data) + pad)
	}
	for t in tbls {
		append(&out, ..t.data)
		pad := (4 - (len(t.data) % 4)) % 4
		for _ in 0..<pad { append(&out, 0) }
	}
	return out[:]
}

_t2_enc_int :: proc(b: ^[dynamic]u8, v: i32) {
	if v >= -107 && v <= 107 {
		append(b, u8(v + 139))
	} else if v >= 108 && v <= 1131 {
		vv := v - 108
		append(b, u8(247 + (vv >> 8)), u8(vv & 0xFF))
	} else if v >= -1131 && v <= -108 {
		vv := -v - 108
		append(b, u8(251 + (vv >> 8)), u8(vv & 0xFF))
	}
}

_cff_idx :: proc(items: [][]u8, alloc := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	_push_u16(&out, u16(len(items)))
	if len(items) == 0 { return out[:] }
	append(&out, 4)
	off := u32(1)
	_push_u32(&out, off)
	for it in items { off += u32(len(it)); _push_u32(&out, off) }
	for it in items { append(&out, ..it) }
	return out[:]
}

_make_box_cff :: proc(alloc := context.temp_allocator) -> []u8 {
	// CFF Type1C font with GID 1 (`A`) filling [100..900, 100..900] in 1000-unit space.
	cs0 := [1]u8{14}
	cs1 := make([dynamic]u8, alloc)
	_t2_enc_int(&cs1, 1000)
	_t2_enc_int(&cs1, 100); _t2_enc_int(&cs1, 100); append(&cs1, 21) // rmoveto
	_t2_enc_int(&cs1, 800); append(&cs1, 6)  // hlineto
	_t2_enc_int(&cs1, 800); append(&cs1, 7)  // vlineto
	_t2_enc_int(&cs1, -800); append(&cs1, 6) // hlineto
	append(&cs1, 14)

	name_idx := _cff_idx([][]u8{transmute([]u8)string("BoxCFF")}, alloc)
	str_idx  := _cff_idx(nil, alloc)
	gsub_idx := _cff_idx(nil, alloc)
	cs_idx   := _cff_idx([][]u8{cs0[:], cs1[:]}, alloc)
	priv     := [?]u8{139, 20, 139, 21}
	charset  := [?]u8{0, 0, 34} // SID 34 = 'A'

	top_len_probe := len(_cff_idx([][]u8{make([]u8, 23, alloc)}, alloc))
	base := 4 + len(name_idx) + top_len_probe + len(str_idx) + len(gsub_idx)
	ch_off   := i32(base)
	cs_off   := ch_off + i32(len(charset))
	priv_off := cs_off + i32(len(cs_idx))

	top := make([dynamic]u8, alloc)
	append(&top, 29); _push_u32(&top, u32(i32(len(priv))))
	append(&top, 29); _push_u32(&top, u32(priv_off)); append(&top, 18)
	append(&top, 29); _push_u32(&top, u32(ch_off));   append(&top, 15)
	append(&top, 29); _push_u32(&top, u32(cs_off));   append(&top, 17)
	top_idx := _cff_idx([][]u8{top[:]}, alloc)

	out := make([dynamic]u8, alloc)
	append(&out, 1, 0, 4, 4)
	append(&out, ..name_idx)
	append(&out, ..top_idx)
	append(&out, ..str_idx)
	append(&out, ..gsub_idx)
	append(&out, ..charset[:])
	append(&out, ..cs_idx)
	append(&out, ..priv[:])
	return out[:]
}

_t1_enc :: proc(plain: []u8, r_init: u16, alloc := context.temp_allocator) -> []u8 {
	out := make([]u8, len(plain), alloc)
	r := r_init
	for b, i in plain {
		c := b ~ u8(r >> 8)
		out[i] = c
		r = u16(((u32(c) + u32(r)) * 52845 + 22719) & 0xFFFF)
	}
	return out[:]
}

_make_box_type1_pfa :: proc(alloc := context.temp_allocator) -> []u8 {
	// Type 1 PFA with charstring `/A` drawing [100..900, 100..900] box.
	claro := "%!PS-AdobeFont-1.0: BoxT1 1.0\n/FontMatrix [0.001 0 0 0.001 0 0] readonly def\n/Encoding StandardEncoding def\ncurrentfile eexec\n"
	cs_a := make([dynamic]u8, alloc)
	append(&cs_a, 0x11, 0x22, 0x33, 0x44) // IV
	_t2_enc_int(&cs_a, 0); _t2_enc_int(&cs_a, 1000); append(&cs_a, 13) // hsbw(0, 1000)
	_t2_enc_int(&cs_a, 100); _t2_enc_int(&cs_a, 100); append(&cs_a, 21) // rmoveto
	_t2_enc_int(&cs_a, 800); append(&cs_a, 6)  // hlineto
	_t2_enc_int(&cs_a, 800); append(&cs_a, 7)  // vlineto
	_t2_enc_int(&cs_a, -800); append(&cs_a, 6) // hlineto
	append(&cs_a, 9)  // closepath
	append(&cs_a, 14) // endchar
	cs_enc := _t1_enc(cs_a[:], 4330, alloc)

	priv := make([dynamic]u8, alloc)
	append(&priv, ..transmute([]u8)fmt.tprintf("\xAA\xBB\xCC\xDD/lenIV 4 def\n/CharStrings 1 dict dup begin\n/A %d RD ", len(cs_enc)))
	append(&priv, ..cs_enc)
	append(&priv, ..transmute([]u8)string(" ND\nend\n"))
	eexec := _t1_enc(priv[:], 55665, alloc)

	out := make([dynamic]u8, alloc)
	append(&out, ..transmute([]u8)claro)
	append(&out, ..eexec)
	return out[:]
}

// -----------------------------------------------------------------------------
// 1. Standard-14 (fuente_estandar) & Render_Session Multi-Page Caching
// -----------------------------------------------------------------------------

@(test)
test_engine_text_standard14_and_render_session :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Conforms to `fuente_estandar`: Helvetica-Bold without /Widths or /FontDescriptor.
	// Draw 'I' at x=0, y=0 at 200pt (width=278 -> stem centered at x=0.139*200=27.8 px; vertical pixels around y=100),
	// followed by 'M' at 200pt (advances from 55.6 pt onward across [55..222]).
	cs1 := builder_add_stream(&b, "", transmute([]u8)string(
		"1 1 1 rg 0 0 250 200 re f " +
		"0.1 0.2 0.8 rg BT /F1 200 Tf 0 20 Td (IM) Tj ET",
	))
	cs2 := builder_add_stream(&b, "", transmute([]u8)string(
		"1 1 1 rg 0 0 250 200 re f " +
		"0.8 0.1 0.1 rg BT /F1 200 Tf 20 20 Td (M) Tj ET",
	))

	f_id := builder_add_obj(&b, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>")
	res  := fmt.tprintf("<< /Font << /F1 %d 0 R >> >>", f_id)
	p1   := builder_add_obj(&b, fmt.tprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 250 200] /Resources %s /Contents %d 0 R >>", res, cs1))
	p2   := builder_add_obj(&b, fmt.tprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 250 200] /Resources %s /Contents %d 0 R >>", res, cs2))
	builder_set_obj(&b, 1, "<< /Type /Catalog /Pages 2 0 R >>")
	builder_set_obj(&b, 2, fmt.tprintf("<< /Type /Pages /Kids [%d 0 R %d 0 R] /Count 2 >>", p1, p2))

	pdf_bytes := builder_finish(&b, 1)
	defer delete(pdf_bytes)

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	sess: engine.Render_Session
	engine.session_init(&sess)
	defer engine.session_destroy(&sess)

	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 250
	opts.height_px = 200

	fb1: raster.Framebuffer
	_, rerr1 := engine.session_render_page_index(&sess, &doc, 0, &fb1, opts)
	testing.expect_value(t, rerr1, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb1)

	// Scan for non-white blue ink in the 'I' region (x=10..50) AND 'M' region (x=60..215)
	ink_i := 0
	ink_m := 0
	for y in 20..<180 {
		for x in 10..<50 {
			p := _px_rgba(&fb1, x, y)
			if p[2] > p[0] + 40 { ink_i += 1 }
		}
		for x in 60..<215 {
			p := _px_rgba(&fb1, x, y)
			if p[2] > p[0] + 40 { ink_m += 1 }
		}
	}
	testing.expect(t, ink_i > 20, "Helvetica-Bold 'I' painted ink pixels")
	testing.expect(t, ink_m > 50, "Helvetica-Bold 'M' painted ink pixels using exact width advance")

	// Render page 2 reusing cached font in Render_Session
	fb2: raster.Framebuffer
	_, rerr2 := engine.session_render_page_index(&sess, &doc, 1, &fb2, opts)
	testing.expect_value(t, rerr2, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb2)

	red_ink := 0
	for y in 20..<180 {
		for x in 20..<200 {
			p := _px_rgba(&fb2, x, y)
			if p[0] > p[2] + 40 { red_ink += 1 }
		}
	}
	testing.expect(t, red_ink > 50, "page 2 rendered via Render_Session cache")
}

// -----------------------------------------------------------------------------
// 2. Embedded TrueType, CFF (/Type1C), and Type1 (PFA)
// -----------------------------------------------------------------------------

@(test)
test_engine_embedded_truetype_cff_and_type1 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	ttf  := _make_caja_ttf(100, 100, 900, 900)
	cff  := _make_box_cff()
	pfa  := _make_box_type1_pfa()

	s_tt  := builder_add_stream(&b, fmt.tprintf("/Length1 %d", len(ttf)), ttf)
	fd_tt := builder_add_obj(&b, fmt.tprintf("<< /Type /FontDescriptor /FontName /BoxTT /Flags 32 /FontFile2 %d 0 R >>", s_tt))
	f_tt  := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /TrueType /BaseFont /BoxTT /Encoding /WinAnsiEncoding /FontDescriptor %d 0 R >>", fd_tt))

	s_cf  := builder_add_stream(&b, "/Subtype /Type1C", cff)
	fd_cf := builder_add_obj(&b, fmt.tprintf("<< /Type /FontDescriptor /FontName /BoxCFF /Flags 32 /FontFile3 %d 0 R >>", s_cf))
	f_cf  := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /Type1 /BaseFont /BoxCFF /Encoding /StandardEncoding /FontDescriptor %d 0 R >>", fd_cf))

	s_t1  := builder_add_stream(&b, "", pfa)
	fd_t1 := builder_add_obj(&b, fmt.tprintf("<< /Type /FontDescriptor /FontName /BoxT1 /Flags 32 /FontFile %d 0 R >>", s_t1))
	f_t1  := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /Type1 /BaseFont /BoxT1 /Encoding /StandardEncoding /FontDescriptor %d 0 R >>", fd_t1))

	// Draw three 50pt glyphs in 3 non-overlapping quadrants of a 200x200 page:
	// - TT (red) at (10, 10) -> box [15..55, 15..55] PDF (top-down y: [145..185])
	// - CFF (green) at (70, 10) -> box [75..115, 15..55] PDF
	// - T1 (blue) at (130, 10) -> box [135..175, 15..55] PDF
	cs := builder_add_stream(&b, "", transmute([]u8)string(
		"1 1 1 rg 0 0 200 200 re f " +
		"1 0 0 rg BT /FT 50 Tf 10 10 Td (A) Tj ET " +
		"0 1 0 rg BT /FC 50 Tf 70 10 Td (A) Tj ET " +
		"0 0 1 rg BT /F1 50 Tf 130 10 Td (A) Tj ET",
	))
	res := fmt.tprintf("/Font << /FT %d 0 R /FC %d 0 R /F1 %d 0 R >>", f_tt, f_cf, f_t1)
	pdf_bytes := build_single_page_pdf(&b, "[0 0 200 200]", res, fmt.tprintf("%d 0 R", cs))
	defer delete(pdf_bytes)

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 200
	opts.height_px = 200
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Center y in top-down coords: 200 - 35 = 165.
	p_tt := _px_rgba(&fb, 35, 165)
	p_cf := _px_rgba(&fb, 95, 165)
	p_t1 := _px_rgba(&fb, 155, 165)
	p_bg := _px_rgba(&fb, 35, 50)
	testing.expect(t, p_tt[0] > 230 && p_tt[1] < 20 && p_tt[2] < 20, "TrueType glyph filled red")
	testing.expect(t, p_cf[1] > 230 && p_cf[0] < 20 && p_cf[2] < 20, "CFF Type1C glyph filled green")
	testing.expect(t, p_t1[2] > 230 && p_t1[0] < 20 && p_t1[1] < 20, "Type1 PFA glyph filled blue")
	testing.expect(t, p_bg[0] > 240 && p_bg[1] > 240 && p_bg[2] > 240, "background untouched")
}

// -----------------------------------------------------------------------------
// 3. Type0 Mixed Embedded CMap (`type0_cmap`) & Vertical (`identity_v`)
// -----------------------------------------------------------------------------

@(test)
test_engine_type0_mixed_cmap_and_identity_v :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	ttf := _make_caja_ttf(100, 100, 900, 900, 1000)
	s_ff := builder_add_stream(&b, fmt.tprintf("/Length1 %d", len(ttf)), ttf)
	fd   := builder_add_obj(&b, fmt.tprintf("<< /Type /FontDescriptor /FontName /Caja /Flags 4 /FontFile2 %d 0 R >>", s_ff))

	// Mixed 1-byte `<00><7F>` and 2-byte `<8000><FFFF>` CMap where `<8123> -> CID 1`
	cmap_src := "/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n" +
		"/CMapName /Mix def /CMapType 1 def\n" +
		"2 begincodespacerange\n<00> <7F>\n<8000> <FFFF>\nendcodespacerange\n" +
		"1 begincidrange\n<8123> <8123> 1\nendcidrange\n" +
		"endcmap CMapName currentdict /CMap defineresource pop end end"
	s_cm := builder_add_stream(&b, "", transmute([]u8)cmap_src)

	cid_f := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Caja /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /CIDToGIDMap /Identity /DW 1000 /FontDescriptor %d 0 R >>", fd))
	f_mix := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /Type0 /BaseFont /Caja /Encoding %d 0 R /DescendantFonts [%d 0 R] >>", s_cm, cid_f))
	f_iv  := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /Type0 /BaseFont /CajaV /Encoding /Identity-V /DescendantFonts [%d 0 R] >>", cid_f))

	// Top left (`type0_cmap`): BT /FM 50 Tf 10 140 Td <8123> Tj ET -> [15..55, 145..185] PDF (y_dev = 15..55)
	// Vertical (`identity_v`) at (150, 180) at 100pt:
	//   Glyph 1 origin offset = (-50, -88) -> box [100..200] shifted -> x=[110..190], y_pdf=[102..182] (y_dev=[18..98])
	//   Pen advances by dy = -100 -> Glyph 2 origin at (150, 80), offset (-50, -88) -> y_pdf=[2..82] (y_dev=[118..198])!
	cs := builder_add_stream(&b, "", transmute([]u8)string(
		"1 1 1 rg 0 0 200 200 re f " +
		"0.2 0.6 0.2 rg BT /FM 50 Tf 10 140 Td <8123> Tj ET " +
		"0.1 0.1 0.9 rg BT /FV 100 Tf 150 180 Td <00010001> Tj ET",
	))
	res := fmt.tprintf("/Font << /FM %d 0 R /FV %d 0 R >>", f_mix, f_iv)
	pdf_bytes := build_single_page_pdf(&b, "[0 0 200 200]", res, fmt.tprintf("%d 0 R", cs))
	defer delete(pdf_bytes)

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 200
	opts.height_px = 200
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	p_mix := _px_rgba(&fb, 35, 35)
	testing.expect(t, p_mix[1] > 140 && p_mix[0] < 70, "type0_cmap <8123> rendered green box glyph")

	p_v1 := _px_rgba(&fb, 150, 55)
	p_v2 := _px_rgba(&fb, 150, 155)
	p_horiz_wrong := _px_rgba(&fb, 195, 155) // Would stay empty if Identity-V properly moved downward instead of rightward
	_ = p_horiz_wrong
	testing.expect(t, p_v1[2] > 210 && p_v1[0] < 40, "Identity-V glyph 1 painted centered vertically")
	testing.expect(t, p_v2[2] > 210 && p_v2[0] < 40, "Identity-V glyph 2 stepped downward by DW2 -1000")
}

// -----------------------------------------------------------------------------
// 4. Text Clipping (`texto_recorte`, `Tr 7`), Render Modes 1..6, TJ/'/"
// -----------------------------------------------------------------------------

@(test)
test_engine_texto_recorte_and_render_modes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Conforms to `texto_recorte`: box glyph covers [-200..1200, -300..1200].
	// At 200pt with `Td -140 0`, box covers x=[-180..100, -60..240] -> left half of 200x200 page!
	ttf := _make_caja_ttf(-200, -300, 1200, 1200, 1000)
	s_ff := builder_add_stream(&b, fmt.tprintf("/Length1 %d", len(ttf)), ttf)
	fd   := builder_add_obj(&b, fmt.tprintf("<< /Type /FontDescriptor /FontName /Caja /Flags 32 /FontFile2 %d 0 R >>", s_ff))
	f_tt := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /TrueType /BaseFont /Caja /Encoding /WinAnsiEncoding /FontDescriptor %d 0 R >>", fd))

	// Paint full page A=(220, 40, 40), then `q BT /F1 200 Tf 7 Tr -140 0 Td (A) Tj ET`,
	// then paint full page B=(40, 40, 220), then `Q`. Left half (x=50, y=100) must be B, right half (x=150, y=100) must remain A!
	cs := builder_add_stream(&b, "", transmute([]u8)string(
		"0.86 0.16 0.16 rg 0 0 200 200 re f " +
		"q BT /F1 200 Tf 7 Tr -140 0 Td (A) Tj ET " +
		"0.16 0.16 0.86 rg 0 0 200 200 re f Q",
	))
	res := fmt.tprintf("/Font << /F1 %d 0 R >>", f_tt)
	pdf_bytes := build_single_page_pdf(&b, "[0 0 200 200]", res, fmt.tprintf("%d 0 R", cs))
	defer delete(pdf_bytes)

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 200
	opts.height_px = 200
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	p_left  := _px_rgba(&fb, 50, 100)
	p_right := _px_rgba(&fb, 150, 100)
	testing.expect(t, p_left[2] > 200 && p_left[0] < 60, "left half clipped to glyph received blue B")
	testing.expect(t, p_right[0] > 200 && p_right[2] < 60, "right half outside text clip stayed red A")
}

@(test)
test_engine_text_operators_render_modes_and_positioning :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Empty-hole box glyph [100..900, 100..900] with advance 1000.
	ttf := _make_caja_ttf(100, 100, 900, 900, 1000)
	s_ff := builder_add_stream(&b, fmt.tprintf("/Length1 %d", len(ttf)), ttf)
	fd   := builder_add_obj(&b, fmt.tprintf("<< /Type /FontDescriptor /FontName /Caja /Flags 32 /FontFile2 %d 0 R >>", s_ff))
	f_tt := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /TrueType /BaseFont /Caja /Encoding /WinAnsiEncoding /FontDescriptor %d 0 R >>", fd))

	// Page is 300x300 (y_top = 300 - y_pdf):
	// Row 1 (y_pdf=240, 40pt -> outline [24..56, 244..276] at x=20):
	//   - x=20,  1 Tr (stroke only): green stroke (w=4), white interior at (40, 40)
	//   - x=80,  2 Tr (fill+stroke): red interior at (100, 40), green stroke at (84, 40)
	//   - x=140, 3 Tr (invisible): stays white at (160, 40)
	// Row 2 (y_pdf=180, 40pt, 0 Tr, 200 Tz, 10 Ts -> x=[28..92], y_pdf=[194..226], y_top=[74..106]):
	//   - (85, 78) [y_pdf=222] blue ONLY if both Tz=200 and Ts=10 apply!
	// Left column (20pt, 30 TL, 0 Tr, Tz=100, Ts=0):
	//   - 20 140 Td (A) Tj -> y_pdf=140..160 (y_top=150)
	//   - T* (A) Tj        -> y_pdf=110..130 (y_top=180)
	//   - (A) '            -> y_pdf=80..100  (y_top=210)
	//   - 10 20 (A A) "    -> y_pdf=50..70, Tw=10, Tc=20 -> 2nd 'A' at x=110..130 (center x=120, y_top=240), while x=100 white!
	// Right column (20pt, 0 Tc, 0 Tw):
	//   - 150 140 Td 10 Tc [(A) -1000 (A)] TJ -> 1st A [152..168], adv=20+10=30 -> 180, -1000 -> +20 -> 2nd A [202..218] (center 210, y_top=150)
	//   - 20 -30 TD (A) Tj -> moves line origin to (170, 110) -> center (180, y_top=180)
	cs := builder_add_stream(&b, "", transmute([]u8)string(
		"1 1 1 rg 0 0 300 300 re f " +
		"1 0 0 rg 0 0.8 0 RG 4 w " +
		"BT /F1 40 Tf 1 0 0 1 20 240 Tm 1 Tr (A) Tj " +
		"1 0 0 1 80 240 Tm 2 Tr (A) Tj " +
		"1 0 0 1 140 240 Tm 3 Tr (A) Tj ET " +
		"0 0 0.9 rg BT /F1 40 Tf 0 Tr 1 0 0 1 20 180 Tm 200 Tz 10 Ts (A) Tj ET " +
		"0 0 0 rg BT /F1 20 Tf 100 Tz 0 Ts 30 TL 20 140 Td (A) Tj T* (A) Tj (A) ' 10 20 (A A) \" ET " +
		"0.5 0 0.5 rg BT /F1 20 Tf 0 Tw 0 Tc 150 140 Td 10 Tc [(A) -1000 (A)] TJ 20 -30 TD (A) Tj ET",
	))
	res := fmt.tprintf("/Font << /F1 %d 0 R >>", f_tt)
	pdf_bytes := build_single_page_pdf(&b, "[0 0 300 300]", res, fmt.tprintf("%d 0 R", cs))
	defer delete(pdf_bytes)

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 300
	opts.height_px = 300
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// 1 Tr: interior white, stroke green
	p_tr1_in  := _px_rgba(&fb, 40, 40)
	p_tr1_edg := _px_rgba(&fb, 24, 40)
	testing.expect(t, p_tr1_in[0] > 240 && p_tr1_in[1] > 240 && p_tr1_in[2] > 240, "1 Tr interior unfilled")
	testing.expect(t, p_tr1_edg[1] > 180 && p_tr1_edg[0] < 30 && p_tr1_edg[2] < 30, "1 Tr outline stroked green")

	// 2 Tr: red interior + green stroke
	p_tr2_in  := _px_rgba(&fb, 100, 40)
	p_tr2_edg := _px_rgba(&fb, 84, 40)
	testing.expect(t, p_tr2_in[0] > 230 && p_tr2_in[1] < 30 && p_tr2_in[2] < 30, "2 Tr interior filled red")
	testing.expect(t, p_tr2_edg[1] > 180 && p_tr2_edg[0] < 30 && p_tr2_edg[2] < 30, "2 Tr outline stroked green")

	// 3 Tr: invisible
	p_tr3 := _px_rgba(&fb, 160, 40)
	testing.expect(t, p_tr3[0] > 240 && p_tr3[1] > 240 && p_tr3[2] > 240, "3 Tr invisible leaves background white")

	// 200 Tz + 10 Ts
	p_tz_ts := _px_rgba(&fb, 85, 78)
	testing.expect(t, p_tz_ts[2] > 210 && p_tz_ts[0] < 30, "200 Tz + 10 Ts shifted & scaled glyph to (85, 78)")

	// TL + T* + ' + " (Tw + Tc)
	p_td := _px_rgba(&fb, 30, 150)
	p_ts := _px_rgba(&fb, 30, 180)
	p_sq := _px_rgba(&fb, 30, 210)
	p_dq_1st := _px_rgba(&fb, 30, 240)
	p_dq_gap := _px_rgba(&fb, 100, 240)
	p_dq_2nd := _px_rgba(&fb, 120, 240)
	testing.expect(t, p_td[0] < 20 && p_td[1] < 20 && p_td[2] < 20, "Td first row black")
	testing.expect(t, p_ts[0] < 20 && p_ts[1] < 20 && p_ts[2] < 20, "T* stepped by -TL")
	testing.expect(t, p_sq[0] < 20 && p_sq[1] < 20 && p_sq[2] < 20, "' stepped by -TL and showed glyph")
	testing.expect(t, p_dq_1st[0] < 20 && p_dq_2nd[0] < 20 && p_dq_2nd[2] < 20, "\" set Tw/Tc and positioned 2nd glyph")
	testing.expect(t, p_dq_gap[0] > 240 && p_dq_gap[1] > 240 && p_dq_gap[2] > 240, "\" Tw+Tc spacing left gap clear")

	// TJ + TD
	p_tj2 := _px_rgba(&fb, 210, 150)
	p_td2 := _px_rgba(&fb, 180, 180)
	testing.expect(t, p_tj2[0] > 110 && p_tj2[2] > 110 && p_tj2[1] < 20, "TJ array kerning + Tc positioned 2nd purple glyph")
	testing.expect(t, p_td2[0] > 110 && p_td2[2] > 110 && p_td2[1] < 20, "TD positioned next line purple glyph")
}

// -----------------------------------------------------------------------------
// 5. Type 3 Fonts (`fuente_type3`) & Recursive Cycle Guard (`type3_anidado`)
// -----------------------------------------------------------------------------

@(test)
test_engine_type3_charprocs_and_cyclic_guard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Type3 font with FontMatrix [0.01 0 0 0.01 0 0] and CharProc `/Box` drawing a square [0..80, 0..80] in CharProc units.
	cp_box := builder_add_stream(&b, "", transmute([]u8)string("80 0 0 0 80 80 d1 0 0 80 80 re f"))
	// Cyclic CharProc `/Loop` invoking `/FT3` `'L'` recursively (`type3_anidado`)!
	cp_loop_id := builder_reserve_obj(&b)
	f_t3_id    := builder_reserve_obj(&b)

	builder_set_stream(&b, cp_loop_id, "", transmute([]u8)string("50 0 d0 BT /FT3 10 Tf (L) Tj ET"))
	builder_set_obj(&b, f_t3_id, fmt.tprintf(
		"<< /Type /Font /Subtype /Type3 /FontBBox [0 0 100 100] /FontMatrix [0.01 0 0 0.01 0 0] " +
		"/CharProcs << /Box %d 0 R /Loop %d 0 R >> " +
		"/Encoding << /Type /Encoding /Differences [66 /Box 76 /Loop] >> " +
		"/FirstChar 66 /LastChar 76 /Widths [100 0 0 0 0 0 0 0 0 0 100] " +
		"/Resources << /Font << /FT3 %d 0 R >> >> >>",
		cp_box, cp_loop_id, f_t3_id,
	))

	// Draw two `/Box` ('B') glyphs separated by advance 100*0.01*50 = 50pt, plus invoke cyclic 'L' (`type3_anidado`) cleanly!
	cs := builder_add_stream(&b, "", transmute([]u8)string(
		"1 1 1 rg 0 0 200 200 re f " +
		"0 0.7 0.2 rg BT /FT3 50 Tf 20 100 Td (BB) Tj (L) Tj ET",
	))
	res := fmt.tprintf("/Font << /FT3 %d 0 R >>", f_t3_id)
	pdf_bytes := build_single_page_pdf(&b, "[0 0 200 200]", res, fmt.tprintf("%d 0 R", cs))
	defer delete(pdf_bytes)

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 200
	opts.height_px = 200
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Box 1 at x=[20..60], Box 2 at x=[70..110], y_pdf=[100..140] -> y_dev=[60..100]
	p1 := _px_rgba(&fb, 40, 80)
	p2 := _px_rgba(&fb, 90, 80)
	gap := _px_rgba(&fb, 65, 80)
	testing.expect(t, p1[1] > 160 && p1[0] < 30, "Type3 glyph 1 painted green")
	testing.expect(t, p2[1] > 160 && p2[0] < 30, "Type3 glyph 2 painted after FontMatrix advance")
	testing.expect(t, gap[0] > 240 && gap[1] > 240, "advance spacing gap between Type3 boxes stayed white")
}

// -----------------------------------------------------------------------------
// 6. Hostile Performance: `fuente_directa` & `fuentes_alias` (100k /W + 50k Tf)
// -----------------------------------------------------------------------------

@(test)
test_engine_hostile_fuentes_alias_and_large_w :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	ttf := _make_caja_ttf(100, 100, 900, 900, 1000)
	s_ff := builder_add_stream(&b, fmt.tprintf("/Length1 %d", len(ttf)), ttf)
	fd   := builder_add_obj(&b, fmt.tprintf("<< /Type /FontDescriptor /FontName /BigW /Flags 4 /FontFile2 %d 0 R >>", s_ff))

	// Build Type0 font with 50,000 /W entries `k [500]` inline (`fuente_directa` / `fuentes_alias` pattern)
	f_sb := make([dynamic]u8, 0, 512_000, context.temp_allocator)
	append(&f_sb, ..transmute([]u8)fmt.tprintf(
		"<< /Type /Font /Subtype /Type0 /BaseFont /BigW /Encoding /Identity-H /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /BigW /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /CIDToGIDMap /Identity /DW 500 /FontDescriptor %d 0 R /W [",
		fd,
	))
	for k in 0..<50_000 {
		buf: [16]u8
		n := 0
		v := k
		if v == 0 { buf[0] = '0'; n = 1 } else {
			rev: [16]u8; rn := 0
			for v > 0 { rev[rn] = u8('0' + (v % 10)); rn += 1; v /= 10 }
			for j in 0..<rn { buf[j] = rev[rn - 1 - j] }
			n = rn
		}
		append(&f_sb, ..buf[:n])
		append(&f_sb, ' ', '[', '5', '0', '0', ']', ' ')
	}
	append(&f_sb, ..transmute([]u8)string("] >>] >>"))
	f_big := builder_add_obj(&b, string(f_sb[:]))

	// Content stream executing 50,000 repeated `/F1 20 Tf` calls (`fuentes_alias`) + glyph draw
	tf_rep := strings.repeat("/F1 20 Tf ", 50_000, context.temp_allocator)
	cs_str := fmt.tprintf("1 1 1 rg 0 0 100 100 re f 0 0 0 rg BT 10 20 Td %s <0001> Tj ET", tf_rep)
	cs_id  := builder_add_stream(&b, "", transmute([]u8)cs_str)
	res    := fmt.tprintf("/Font << /F1 %d 0 R >>", f_big)
	pdf_bytes := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(pdf_bytes)

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	t0 := time.now()
	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 100
	opts.height_px = 100
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	elapsed_ms := time.duration_milliseconds(time.since(t0))
	testing.expect(t, elapsed_ms < 5000.0)
	p := _px_rgba(&fb, 20, 70)
	testing.expect(t, p[0] < 30 && p[1] < 30 && p[2] < 30, "50k Tf + 50k /W rendered black glyph cleanly")
}

// -----------------------------------------------------------------------------
// 7. Semantic_Sink Capture & `semantic.reconstruct_document` Integration
// -----------------------------------------------------------------------------

@(test)
test_engine_semantic_sink_tounicode_mcid_and_rules :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Embed ToUnicode CMap mapping 0x41 -> U+03A9 ('Ω')
	tu_src := "/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n" +
		"1 begincodespacerange <00> <FF> endcodespacerange\n" +
		"1 beginbfchar <41> <03A9> endbfchar\nendcmap CMapName currentdict /CMap defineresource pop end end"
	s_tu := builder_add_stream(&b, "", transmute([]u8)tu_src)

	f_bold   := builder_add_obj(&b, fmt.tprintf("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding /ToUnicode %d 0 R >>", s_tu))
	f_italic := builder_add_obj(&b, "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Italic /Encoding /WinAnsiEncoding >>")

	img_data := [12]u8{255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 0}
	im1 := builder_add_stream(&b, "/Type /XObject /Subtype /Image /Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8", img_data[:])

	// Heading at top (`y=700`, 24pt bold red), body paragraph (`y=640`, 12pt italic inside `/P << /MCID 7 >> BDC`),
	// invisible `3 Tr` OCR layer (`y=580`), horizontal Vector_Rule line at `y=680`, and 2x2 Image XObject (`Im1`).
	cs := builder_add_stream(&b, "", transmute([]u8)string(
		"1 1 1 rg 0 0 612 792 re f " +
		"0.8 0.1 0.2 rg BT /FB 24 Tf 72 700 Td (A) Tj ET " +
		"0 0 0 RG 2 w 72 680 m 540 680 l S " +
		"/P << /MCID 7 >> BDC 0.1 0.1 0.1 rg BT /FI 12 Tf 72 640 Td (Body text) Tj ET EMC " +
		"BT /FI 10 Tf 72 580 Td 3 Tr (Hidden OCR) Tj ET " +
		"q 40 0 0 20 72 500 cm /Im1 Do Q",
	))
	res := fmt.tprintf("/Font << /FB %d 0 R /FI %d 0 R >> /XObject << /Im1 %d 0 R >>", f_bold, f_italic, im1)
	pdf_bytes := build_single_page_pdf(&b, "[0 0 612 792]", res, fmt.tprintf("%d 0 R", cs))
	defer delete(pdf_bytes)

	doc, derr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	sink: engine.Semantic_Sink
	engine.semantic_sink_init(&sink)
	defer engine.semantic_sink_destroy(&sink)

	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.target_side_px = 792
	opts.semantic_sink = &sink

	fb: raster.Framebuffer
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	pi := engine.semantic_sink_as_page_input(&sink, 0, 3)
	testing.expect_value(t, len(pi.spans), 3)
	testing.expect_value(t, len(pi.rules), 1)
	testing.expect_value(t, len(pi.images), 1)
	if len(pi.spans) == 3 {
		s0 := pi.spans[0]
		s1 := pi.spans[1]
		s2 := pi.spans[2]
		testing.expect_value(t, s0.text, "Ω")
		testing.expect(t, s0.is_bold && !s0.is_italic)
		testing.expect(t, math.abs(s0.font_size - 24.0) < 0.25)
		testing.expect(t, math.abs(s0.fg_rgb[0] - 0.8) < 0.02)
		testing.expect_value(t, s0.mcid, i64(-1))

		testing.expect_value(t, s1.text, "Body text")
		testing.expect(t, !s1.is_bold && s1.is_italic)
		testing.expect_value(t, s1.mcid, i64(7))
		testing.expect(t, s0.bbox.y0 < s1.bbox.y0, "top-down page space has heading above body")

		testing.expect_value(t, s2.text, "Hidden OCR")
	}

	// Verify Semantic_Sink Page_Input works directly with `semantic.reconstruct_document`
	sem_doc, serr := sem.reconstruct_document([]sem.Page_Input{pi}, nil)
	testing.expect_value(t, serr, sem.Error.None)
	defer sem.free_semantic_document(&sem_doc)
	testing.expect(t, len(sem_doc.blocks) >= 1)
}
