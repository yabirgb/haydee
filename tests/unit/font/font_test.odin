package test_haydee_font

import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"
import "core:time"

import font "../../../src/font"

// -----------------------------------------------------------------------------
// Binary Test Fixture Builders (SFNT, CFF, Type 1)
// -----------------------------------------------------------------------------

_push_u16be :: proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8(v >> 8), u8(v))
}

_push_i16be :: proc(buf: ^[dynamic]u8, v: i16) {
	_push_u16be(buf, u16(v))
}

_push_u32be :: proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

_push_i32be :: proc(buf: ^[dynamic]u8, v: i32) {
	_push_u32be(buf, u32(v))
}

_SFNT_Entry :: struct {
	tag:        string,
	data:       []u8,
	override_o: u32,
	override_l: u32,
	use_ovr:    bool,
}

_build_sfnt :: proc(entries: []_SFNT_Entry, allocator := context.temp_allocator) -> []u8 {
	n := len(entries)
	pot := 1
	log2 := 0
	for pot * 2 <= n {
		pot *= 2
		log2 += 1
	}

	out := make([dynamic]u8, allocator)
	_push_u32be(&out, 0x00010000)
	_push_u16be(&out, u16(n))
	_push_u16be(&out, u16(pot * 16))
	_push_u16be(&out, u16(log2))
	_push_u16be(&out, u16(n * 16 - pot * 16))

	cur_off := u32(12 + n * 16)
	for e in entries {
		append(&out, e.tag[0], e.tag[1], e.tag[2], e.tag[3])
		_push_u32be(&out, 0)
		if e.use_ovr {
			_push_u32be(&out, e.override_o)
			_push_u32be(&out, e.override_l)
		} else {
			_push_u32be(&out, cur_off)
			_push_u32be(&out, u32(len(e.data)))
			pad := (4 - (len(e.data) % 4)) % 4
			cur_off += u32(len(e.data) + pad)
		}
	}
	for e in entries {
		append(&out, ..e.data)
		pad := (4 - (len(e.data) % 4)) % 4
		for _ in 0..<pad { append(&out, 0) }
	}
	return out[:]
}

_make_head :: proc(upm: u16, loc_fmt: i16, alloc := context.temp_allocator) -> []u8 {
	b := make([dynamic]u8, 54, alloc)
	b[0] = 0; b[1] = 1
	b[12] = 0x5F; b[13] = 0x0F; b[14] = 0x3C; b[15] = 0xF5
	b[18] = u8(upm >> 8); b[19] = u8(upm)
	b[50] = u8(u16(loc_fmt) >> 8); b[51] = u8(u16(loc_fmt))
	return b[:]
}

_make_maxp :: proc(num_glyphs: u16, alloc := context.temp_allocator) -> []u8 {
	b := make([dynamic]u8, 32, alloc)
	b[0] = 0; b[1] = 1
	b[4] = u8(num_glyphs >> 8); b[5] = u8(num_glyphs)
	b[17] = 16; b[19] = 16; b[21] = 16; b[25] = 64
	return b[:]
}

_make_hhea :: proc(num_h_metrics: u16, alloc := context.temp_allocator) -> []u8 {
	b := make([dynamic]u8, 36, alloc)
	b[0] = 0; b[1] = 1
	// ascent = 800, descent = -200
	asc := u16(800)
	dsc := transmute(u16)i16(-200)
	b[4] = u8(asc >> 8); b[5] = u8(asc & 0xFF)
	b[6] = u8(dsc >> 8); b[7] = u8(dsc & 0xFF)
	b[34] = u8(num_h_metrics >> 8); b[35] = u8(num_h_metrics)
	return b[:]
}

_make_box_simple_glyph :: proc(x0, y0, x1, y1: i16, inst: []u8 = nil, alloc := context.temp_allocator) -> []u8 {
	b := make([dynamic]u8, alloc)
	_push_i16be(&b, 1) // 1 contour
	_push_i16be(&b, x0); _push_i16be(&b, y0)
	_push_i16be(&b, x1); _push_i16be(&b, y1)
	_push_u16be(&b, 3) // endPts[0] = 3
	_push_u16be(&b, u16(len(inst)))
	append(&b, ..inst)
	for _ in 0..<4 { append(&b, 0x01) } // all on-curve, 16-bit deltas
	xs := [4]i16{x0, x1, x1, x0}
	ys := [4]i16{y0, y0, y1, y1}
	prev_x := i16(0)
	for x in xs {
		_push_i16be(&b, x - prev_x)
		prev_x = x
	}
	prev_y := i16(0)
	for y in ys {
		_push_i16be(&b, y - prev_y)
		prev_y = y
	}
	return b[:]
}

_make_cmap_fmt4 :: proc(pid, eid: u16, code: u16, gid: u16, alloc := context.temp_allocator) -> []u8 {
	b := make([dynamic]u8, alloc)
	_push_u16be(&b, 0); _push_u16be(&b, 1)
	_push_u16be(&b, pid); _push_u16be(&b, eid); _push_u32be(&b, 12)
	// format 4 subtable (32 bytes)
	_push_u16be(&b, 4); _push_u16be(&b, 32); _push_u16be(&b, 0)
	_push_u16be(&b, 4); _push_u16be(&b, 4); _push_u16be(&b, 1); _push_u16be(&b, 0)
	_push_u16be(&b, code); _push_u16be(&b, 0xFFFF)
	_push_u16be(&b, 0)
	_push_u16be(&b, code); _push_u16be(&b, 0xFFFF)
	delta := i16(i32(gid) - i32(code))
	_push_i16be(&b, delta); _push_i16be(&b, 1)
	_push_u16be(&b, 0); _push_u16be(&b, 0)
	return b[:]
}

_t2_num_bytes :: proc(buf: ^[dynamic]u8, v: i32) {
	if v >= -107 && v <= 107 {
		append(buf, u8(v + 139))
	} else if v >= 108 && v <= 1131 {
		vv := v - 108
		append(buf, u8(247 + (vv >> 8)), u8(vv & 0xFF))
	} else if v >= -1131 && v <= -108 {
		vv := -v - 108
		append(buf, u8(251 + (vv >> 8)), u8(vv & 0xFF))
	} else if v >= -32768 && v <= 32767 {
		append(buf, 28)
		_push_i16be(buf, i16(v))
	} else {
		append(buf, 255)
		_push_i32be(buf, v << 16)
	}
}

_cff_num_bytes :: proc(buf: ^[dynamic]u8, v: i32) {
	if v >= -107 && v <= 107 {
		append(buf, u8(v + 139))
	} else if v >= 108 && v <= 1131 {
		vv := v - 108
		append(buf, u8(247 + (vv >> 8)), u8(vv & 0xFF))
	} else if v >= -1131 && v <= -108 {
		vv := -v - 108
		append(buf, u8(251 + (vv >> 8)), u8(vv & 0xFF))
	} else {
		append(buf, 29)
		_push_i32be(buf, v)
	}
}

_cff_build_index :: proc(items: [][]u8, alloc := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	_push_u16be(&out, u16(len(items)))
	if len(items) == 0 {
		return out[:]
	}
	append(&out, 4) // offSize = 4
	off := u32(1)
	_push_u32be(&out, off)
	for it in items {
		off += u32(len(it))
		_push_u32be(&out, off)
	}
	for it in items {
		append(&out, ..it)
	}
	return out[:]
}

_t1_encrypt :: proc(plain: []u8, r_init: u16, alloc := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, len(plain), alloc)
	r := r_init
	for b, i in plain {
		c := b ~ u8(r >> 8)
		out[i] = c
		r = u16(((u32(c) + u32(r)) * 52845 + 22719) & 0xFFFF)
	}
	return out[:]
}

// -----------------------------------------------------------------------------
// 1. SFNT / TrueType & VM Tests
// -----------------------------------------------------------------------------

@(test)
test_sfnt_basic_conformance_and_pdf_resolution :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	g1 := _make_box_simple_glyph(-200, -300, 1200, 1200)
	// Quadratic glyph 2: triangle with 1 off-curve control point
	g2 := make([dynamic]u8, context.temp_allocator)
	_push_i16be(&g2, 1)
	_push_i16be(&g2, 0); _push_i16be(&g2, 0); _push_i16be(&g2, 500); _push_i16be(&g2, 500)
	_push_u16be(&g2, 2)
	_push_u16be(&g2, 0)
	append(&g2, 0x01, 0x00, 0x01) // on, off, on
	_push_i16be(&g2, 0); _push_i16be(&g2, 250); _push_i16be(&g2, 250)
	_push_i16be(&g2, 0); _push_i16be(&g2, 500); _push_i16be(&g2, -500)

	glyf := make([dynamic]u8, context.temp_allocator)
	append(&glyf, ..g1)
	off_g2 := u32(len(glyf))
	append(&glyf, ..g2[:])
	off_end := u32(len(glyf))

	loca := make([dynamic]u8, context.temp_allocator)
	_push_u32be(&loca, 0); _push_u32be(&loca, 0); _push_u32be(&loca, off_g2); _push_u32be(&loca, off_end)

	hmtx := make([dynamic]u8, context.temp_allocator)
	_push_u16be(&hmtx, 1000); _push_i16be(&hmtx, 0)
	_push_u16be(&hmtx, 1000); _push_i16be(&hmtx, -200)
	_push_u16be(&hmtx, 500);  _push_i16be(&hmtx, 0)

	// post v2.0 intentionally swaps A and B names (`post_cambiada`), while cmap (3,1) maps 'A'(65) -> GID 1!
	post := make([dynamic]u8, 32, context.temp_allocator)
	post[1] = 2 // 0x00020000
	_push_u16be(&post, 3)
	_push_u16be(&post, 0)  // gid 0 -> .notdef
	_push_u16be(&post, 37) // gid 1 -> 'B' (swapped!)
	_push_u16be(&post, 36) // gid 2 -> 'A'

	ttf := _build_sfnt([]_SFNT_Entry{
		{tag = "cmap", data = _make_cmap_fmt4(3, 1, 'A', 1)},
		{tag = "glyf", data = glyf[:]},
		{tag = "head", data = _make_head(1000, 1)},
		{tag = "hhea", data = _make_hhea(3)},
		{tag = "hmtx", data = hmtx[:]},
		{tag = "loca", data = loca[:]},
		{tag = "maxp", data = _make_maxp(3)},
		{tag = "post", data = post[:]},
	})

	sf: font.SFNT_Font
	err: font.Font_Error
	sf, err = font.sfnt_parse(ttf)
	testing.expect(t, err == .None)
	defer font.sfnt_destroy(&sf)

	enc: font.Encoding_Table
	font.encoding_init(&enc, .WinAnsi)
	// Non-symbolic: cmap (3,1) must win over swapped `post` (`post_cambiada` rule!)
	testing.expect(t, font.sfnt_resolve_pdf_code(&sf, 'A', false, &enc) == 1)

	out: font.Outline
	font.outline_init(&out)
	defer font.outline_destroy(&out)

	testing.expect(t, font.sfnt_extract_glyph_outline(&sf, 1, &out) == .None)
	testing.expect(t, out.advance_width == 1000)
	testing.expect(t, len(out.segments) == 5) // Move + 3 Lines + Close
	testing.expect(t, out.bbox.x0 == -200 && out.bbox.x1 == 1200)

	// Quadratic glyph 2
	testing.expect(t, font.sfnt_extract_glyph_outline(&sf, 2, &out) == .None)
	has_quad := false
	for seg in out.segments {
		if seg.kind == .Quad_To { has_quad = true }
	}
	testing.expect(t, has_quad)
}

@(test)
test_sfnt_symbolic_not_using_tounicode_and_notosans :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	g1 := _make_box_simple_glyph(0, 0, 500, 500)
	loca := make([dynamic]u8, context.temp_allocator)
	_push_u32be(&loca, 0); _push_u32be(&loca, 0); _push_u32be(&loca, u32(len(g1)))
	hmtx := make([dynamic]u8, context.temp_allocator)
	_push_u16be(&hmtx, 500); _push_i16be(&hmtx, 0); _push_u16be(&hmtx, 500); _push_i16be(&hmtx, 0)

	// Symbolic (3, 0) cmap maps 0xF001 -> GID 1 (`tounicode_simbolica` rule)
	ttf := _build_sfnt([]_SFNT_Entry{
		{tag = "cmap", data = _make_cmap_fmt4(3, 0, 0xF001, 1)},
		{tag = "glyf", data = g1},
		{tag = "head", data = _make_head(1000, 1)},
		{tag = "hhea", data = _make_hhea(2)},
		{tag = "hmtx", data = hmtx[:]},
		{tag = "loca", data = loca[:]},
		{tag = "maxp", data = _make_maxp(2)},
	})

	sf, err := font.sfnt_parse(ttf)
	testing.expect(t, err == .None)
	defer font.sfnt_destroy(&sf)
	testing.expect(t, font.sfnt_resolve_pdf_code(&sf, 1, true, nil) == 1)
	testing.expect(t, font.sfnt_resolve_pdf_code(&sf, 0x41, true, nil) == 0)

	// Also verify against real NotoSans-Regular.ttf from pdf-arena if present
	noto_path := "/tmp/pdf-arena/fuentes/NotoSans-Regular.ttf"
	if os.exists(noto_path) {
		data, rerr := os.read_entire_file(noto_path, context.allocator)
		testing.expect(t, rerr == nil)
		defer delete(data)

		noto, nerr := font.sfnt_parse(data)
		testing.expect(t, nerr == .None)
		defer font.sfnt_destroy(&noto)

		gid, ok := font.sfnt_cmap_lookup_unicode(&noto, 'A')
		testing.expect(t, ok && gid > 0)

		out: font.Outline
		font.outline_init(&out)
		defer font.outline_destroy(&out)
		testing.expect(t, font.sfnt_extract_glyph_outline(&noto, gid, &out, ppem = 24.0) == .None)
		testing.expect(t, len(out.segments) > 4 && out.advance_width > 0)
	}
}

@(test)
test_sfnt_and_vm_hostile_vectors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. `tt_tabla_lejos`: table offset 0xFFFFFFF0 + length 32 wraps 32-bit unsigned addition
	g1 := _make_box_simple_glyph(0, 0, 500, 500)
	loca := make([dynamic]u8, context.temp_allocator)
	_push_u32be(&loca, 0); _push_u32be(&loca, 0); _push_u32be(&loca, u32(len(g1)))
	hmtx := make([dynamic]u8, context.temp_allocator)
	_push_u16be(&hmtx, 500); _push_i16be(&hmtx, 0); _push_u16be(&hmtx, 500); _push_i16be(&hmtx, 0)

	far_ttf := _build_sfnt([]_SFNT_Entry{
		{tag = "glyf", data = g1},
		{tag = "head", data = _make_head(1000, 1), override_o = 0xFFFFFFF0, override_l = 32, use_ovr = true},
		{tag = "hhea", data = _make_hhea(2)},
		{tag = "hmtx", data = hmtx[:]},
		{tag = "loca", data = loca[:]},
		{tag = "maxp", data = _make_maxp(2)},
	})
	_, far_err := font.sfnt_parse(far_ttf)
	testing.expect(t, far_err == .Offset_Overflow)

	// 2. `cmap12_vuelta` and `cmap_lejos`
	cmap_12 := make([dynamic]u8, context.temp_allocator)
	_push_u16be(&cmap_12, 0); _push_u16be(&cmap_12, 2)
	_push_u16be(&cmap_12, 3); _push_u16be(&cmap_12, 10); _push_u32be(&cmap_12, 20)
	_push_u16be(&cmap_12, 3); _push_u16be(&cmap_12, 1);  _push_u32be(&cmap_12, 0xFFFFFFFC) // `cmap_lejos`
	// Format 12 subtable at offset 20: group [0xFFFEFFFF, 0xFFFFFFFF] -> GID 1
	_push_u16be(&cmap_12, 12); _push_u16be(&cmap_12, 0); _push_u32be(&cmap_12, 28); _push_u32be(&cmap_12, 0); _push_u32be(&cmap_12, 1)
	_push_u32be(&cmap_12, 0xFFFEFFFF); _push_u32be(&cmap_12, 0xFFFFFFFF); _push_u32be(&cmap_12, 1)

	c12_ttf := _build_sfnt([]_SFNT_Entry{
		{tag = "cmap", data = cmap_12[:]},
		{tag = "glyf", data = g1},
		{tag = "head", data = _make_head(1000, 1)},
		{tag = "hhea", data = _make_hhea(2)},
		{tag = "hmtx", data = hmtx[:]},
		{tag = "loca", data = loca[:]},
		{tag = "maxp", data = _make_maxp(2)},
	})
	sf12, err12 := font.sfnt_parse(c12_ttf)
	testing.expect(t, err12 == .None)
	defer font.sfnt_destroy(&sf12)
	g_lo, ok_lo := font.sfnt_cmap_lookup(&sf12, 3, 10, 0xFFFEFFFF)
	testing.expect(t, ok_lo && g_lo == 1)
	g_next, ok_next := font.sfnt_cmap_lookup(&sf12, 3, 10, 0xFFFF0000)
	testing.expect(t, ok_next && g_next == 2)
	_, ok_hi := font.sfnt_cmap_lookup(&sf12, 3, 10, 0xFFFFFFFF)
	testing.expect(t, !ok_hi)

	// 3. `glifo_compuesto` (self-cycle 60x) & `glifos_cadena` (7-level 9-branch DAG bomb)
	// Build font with 10 glyphs: G0=empty, G1..G7=9-way compounds to G(k+1), G8=simple box, and G9=self-cycling
	comp_glyf := make([dynamic]u8, context.temp_allocator)
	comp_offs := make([dynamic]u32, context.temp_allocator)
	append(&comp_offs, 0) // G0 empty [0..0]
	for lvl in 1..=7 {
		append(&comp_offs, u32(len(comp_glyf)))
		_push_i16be(&comp_glyf, -1)
		_push_i16be(&comp_glyf, 0); _push_i16be(&comp_glyf, 0); _push_i16be(&comp_glyf, 500); _push_i16be(&comp_glyf, 500)
		for k in 0..<9 {
			flags := u16(0x0002 | (0x0020 if k < 8 else 0))
			_push_u16be(&comp_glyf, flags)
			_push_u16be(&comp_glyf, u16(lvl + 1))
			append(&comp_glyf, u8(k), u8(k))
		}
	}
	append(&comp_offs, u32(len(comp_glyf)))
	append(&comp_glyf, ..g1) // G8 = box
	// G9 = self-referencing compound
	append(&comp_offs, u32(len(comp_glyf)))
	_push_i16be(&comp_glyf, -1)
	_push_i16be(&comp_glyf, 0); _push_i16be(&comp_glyf, 0); _push_i16be(&comp_glyf, 500); _push_i16be(&comp_glyf, 500)
	_push_u16be(&comp_glyf, 0x0002); _push_u16be(&comp_glyf, 9); append(&comp_glyf, 1, 1)
	append(&comp_offs, u32(len(comp_glyf)))

	comp_loca := make([dynamic]u8, context.temp_allocator)
	for o in comp_offs { _push_u32be(&comp_loca, o) }
	comp_hmtx := make([dynamic]u8, context.temp_allocator)
	for _ in 0..<10 { _push_u16be(&comp_hmtx, 500); _push_i16be(&comp_hmtx, 0) }

	// 4. `tt_prep_bucle` & `tt_compuesto_bucle`: infinite loop in prep + infinite loop in compound component
	// `prep` = B0 00 13 B9 FF FA 00 00 37 1C (PUSHB[0] 0, SZP0, PUSHW -6 0, SHZ[0], JMPR)
	prep_loop := []u8{0xB0, 0x00, 0x13, 0xB9, 0xFF, 0xFA, 0x00, 0x00, 0x37, 0x1C}
	// Component glyph G8 has infinite JMPR -3 (B8 FF FD 1C) if we build a second font for VM test
	dag_ttf := _build_sfnt([]_SFNT_Entry{
		{tag = "glyf", data = comp_glyf[:]},
		{tag = "head", data = _make_head(1000, 1)},
		{tag = "hhea", data = _make_hhea(10)},
		{tag = "hmtx", data = comp_hmtx[:]},
		{tag = "loca", data = comp_loca[:]},
		{tag = "maxp", data = _make_maxp(10)},
		{tag = "prep", data = prep_loop},
	})
	sf_dag, err_dag := font.sfnt_parse(dag_ttf)
	testing.expect(t, err_dag == .None)
	defer font.sfnt_destroy(&sf_dag)

	out: font.Outline
	font.outline_init(&out)
	defer font.outline_destroy(&out)

	// Self-loop G9 fails cleanly with .Cycle_Detected
	testing.expect(t, font.sfnt_extract_glyph_outline(&sf_dag, 9, &out) == .Cycle_Detected)
	// 9^7 DAG G1 hits MAX_TOTAL_COMPONENTS cleanly with .Step_Limit_Exceeded
	testing.expect(t, font.sfnt_extract_glyph_outline(&sf_dag, 1, &out) == .Step_Limit_Exceeded)
	// `tt_prep_bucle`: strict reports .Step_Limit_Exceeded; auto_fallback extracts G8 cleanly!
	testing.expect(t, font.sfnt_extract_glyph_outline(&sf_dag, 8, &out, ppem = 16.0, hint_mode = .Strict) == .Step_Limit_Exceeded)
	testing.expect(t, font.sfnt_extract_glyph_outline(&sf_dag, 8, &out, ppem = 16.0, hint_mode = .Auto_Fallback) == .None)

	// 5. `tt_compuesto_bucle`: 1000-piece compound referencing G1 whose glyph program loops `B8 FF FD 1C`
	loop_g1 := _make_box_simple_glyph(0, 0, 500, 500, inst = []u8{0xB8, 0xFF, 0xFD, 0x1C})
	loop_comp := make([dynamic]u8, context.temp_allocator)
	_push_i16be(&loop_comp, -1)
	_push_i16be(&loop_comp, 0); _push_i16be(&loop_comp, 0); _push_i16be(&loop_comp, 500); _push_i16be(&loop_comp, 500)
	for i in 0..<200 {
		flags := u16(0x0002 | (0x0020 if i < 199 else 0))
		_push_u16be(&loop_comp, flags); _push_u16be(&loop_comp, 1)
		append(&loop_comp, 0, 0)
	}
	loop_glyf := make([dynamic]u8, context.temp_allocator)
	append(&loop_glyf, ..loop_g1)
	off_g2_l := u32(len(loop_glyf))
	append(&loop_glyf, ..loop_comp[:])
	loop_loca := make([dynamic]u8, context.temp_allocator)
	_push_u32be(&loop_loca, 0); _push_u32be(&loop_loca, 0); _push_u32be(&loop_loca, off_g2_l); _push_u32be(&loop_loca, u32(len(loop_glyf)))
	loop_hmtx := make([dynamic]u8, context.temp_allocator)
	for _ in 0..<3 { _push_u16be(&loop_hmtx, 500); _push_i16be(&loop_hmtx, 0) }
	loop_ttf := _build_sfnt([]_SFNT_Entry{
		{tag = "glyf", data = loop_glyf[:]},
		{tag = "head", data = _make_head(1000, 1)},
		{tag = "hhea", data = _make_hhea(3)},
		{tag = "hmtx", data = loop_hmtx[:]},
		{tag = "loca", data = loop_loca[:]},
		{tag = "maxp", data = _make_maxp(3)},
	})
	sf_loop, err_loop := font.sfnt_parse(loop_ttf)
	testing.expect(t, err_loop == .None)
	defer font.sfnt_destroy(&sf_loop)
	testing.expect(t, font.sfnt_extract_glyph_outline(&sf_loop, 2, &out, ppem = 20.0, hint_mode = .Strict) == .Step_Limit_Exceeded)
	// 6. TrueType VM ignores FDEF inside glyph bytecode without corrupting `vm.fdefs`
	fdef_in_glyph := []u8{0xB0, 0x00, 0x2C, 0xB0, 0x01, 0x2D} // PUSHB 0, FDEF, PUSHB 1, ENDF
	fg_g1 := _make_box_simple_glyph(0, 0, 500, 500, inst = fdef_in_glyph)
	fg_loca := make([dynamic]u8, context.temp_allocator)
	_push_u32be(&fg_loca, 0); _push_u32be(&fg_loca, 0); _push_u32be(&fg_loca, u32(len(fg_g1)))
	fg_hmtx := make([dynamic]u8, context.temp_allocator)
	_push_u16be(&fg_hmtx, 500); _push_i16be(&fg_hmtx, 0); _push_u16be(&fg_hmtx, 500); _push_i16be(&fg_hmtx, 0)
	fg_ttf := _build_sfnt([]_SFNT_Entry{
		{tag = "glyf", data = fg_g1},
		{tag = "head", data = _make_head(1000, 1)},
		{tag = "hhea", data = _make_hhea(2)},
		{tag = "hmtx", data = fg_hmtx[:]},
		{tag = "loca", data = fg_loca[:]},
		{tag = "maxp", data = _make_maxp(2)},
	})
	sf_fg, fg_err := font.sfnt_parse(fg_ttf)
	testing.expect(t, fg_err == .None)
	defer font.sfnt_destroy(&sf_fg)
	testing.expect(t, font.sfnt_extract_glyph_outline(&sf_fg, 1, &out, ppem = 16.0, hint_mode = .Strict) == .None)
	testing.expect(t, !sf_fg.vm.fdefs[0].defined)
}

// -----------------------------------------------------------------------------
// 2. CFF / Type 2 Tests (Valid + Hostile)
// -----------------------------------------------------------------------------

_build_minimal_cff :: proc(cs_items: [][]u8, subrs: [][]u8 = nil, charset_sids: []u16 = nil, alloc := context.temp_allocator) -> []u8 {
	hdr := []u8{1, 0, 4, 4}
	name_idx := _cff_build_index([][]u8{transmute([]u8)string("Caja")}, alloc)
	str_idx  := _cff_build_index([][]u8{transmute([]u8)string("box")}, alloc)
	gsubr    := _cff_build_index(nil, alloc)
	cs_idx   := _cff_build_index(cs_items, alloc)
	lsubr    := _cff_build_index(subrs, alloc) if len(subrs) > 0 else nil

	charset := make([dynamic]u8, alloc)
	append(&charset, 0) // format 0
	if len(charset_sids) > 0 {
		for s in charset_sids { _push_u16be(&charset, s) }
	} else {
		_push_u16be(&charset, 34) // 'A'
	}

	priv := make([dynamic]u8, alloc)
	_cff_num_bytes(&priv, 1000); append(&priv, 20) // defaultWidthX = 1000
	_cff_num_bytes(&priv, 0);    append(&priv, 21) // nominalWidthX = 0
	// reserve fixed 5-byte subr offset if subrs present
	priv_base_len := len(priv) + (6 if len(subrs) > 0 else 0)
	if len(subrs) > 0 {
		append(&priv, 29); _push_i32be(&priv, i32(priv_base_len)); append(&priv, 19)
	}

	make_top := proc(cs_off, cset_off, p_size, p_off: i32, a := context.temp_allocator) -> []u8 {
		td := make([dynamic]u8, a)
		append(&td, 29); _push_i32be(&td, cset_off); append(&td, 15)
		append(&td, 29); _push_i32be(&td, cs_off);   append(&td, 17)
		append(&td, 29); _push_i32be(&td, p_size); append(&td, 29); _push_i32be(&td, p_off); append(&td, 18)
		return td[:]
	}

	dummy_top := _cff_build_index([][]u8{make_top(0, 0, 0, 0, alloc)}, alloc)
	base := len(hdr) + len(name_idx) + len(dummy_top) + len(str_idx) + len(gsubr)
	cs_off := i32(base)
	cset_off := cs_off + i32(len(cs_idx))
	priv_off := cset_off + i32(len(charset))
	top_idx := _cff_build_index([][]u8{make_top(cs_off, cset_off, i32(len(priv)), priv_off, alloc)}, alloc)

	out := make([dynamic]u8, alloc)
	append(&out, ..hdr)
	append(&out, ..name_idx)
	append(&out, ..top_idx)
	append(&out, ..str_idx)
	append(&out, ..gsubr)
	append(&out, ..cs_idx)
	append(&out, ..charset[:])
	append(&out, ..priv[:])
	if len(lsubr) > 0 {
		append(&out, ..lsubr)
	}
	return out[:]
}

@(test)
test_cff_conformance_and_hostile_vectors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Valid CFF box charstring: -200 -300 rmoveto, 1400 hlineto, 1500 vlineto, -1400 hlineto, endchar
	box_cs := make([dynamic]u8, context.temp_allocator)
	_t2_num_bytes(&box_cs, -200); _t2_num_bytes(&box_cs, -300); append(&box_cs, 21)
	_t2_num_bytes(&box_cs, 1400); append(&box_cs, 6)
	_t2_num_bytes(&box_cs, 1500); append(&box_cs, 7)
	_t2_num_bytes(&box_cs, -1400); append(&box_cs, 6)
	append(&box_cs, 14)

	cff_ok := _build_minimal_cff([][]u8{{14}, box_cs[:]})
	cf, err := font.cff_parse(cff_ok)
	testing.expect(t, err == .None)
	defer font.cff_destroy(&cf)

	out: font.Outline
	font.outline_init(&out)
	defer font.outline_destroy(&out)
	testing.expect(t, font.cff_extract_glyph_outline(&cf, 1, &out) == .None)
	testing.expect(t, out.advance_width == 1000)
	testing.expect(t, out.bbox.x0 == -200 && out.bbox.x1 == 1200 && out.bbox.y0 == -300 && out.bbox.y1 == 1200)

	// 1. `seac_ciclo`: 0 0 65 65 endchar
	seac_cs := []u8{139, 139, 139 + 65, 139 + 65, 14}
	cff_seac := _build_minimal_cff([][]u8{{14}, seac_cs})
	cf_seac, seac_err := font.cff_parse(cff_seac)
	testing.expect(t, seac_err == .None)
	defer font.cff_destroy(&cf_seac)
	testing.expect(t, font.cff_extract_glyph_outline(&cf_seac, 1, &out) == .Cycle_Detected)

	// 2. `cff_sin_operandos`: exact concatenated empty-stack opcodes + single opcode tests
	empty_ops := []u8{0x04, 0x16, 0x15, 0x05, 0x06, 0x07, 0x08, 0x18, 0x19, 0x1A, 0x1B, 0x1E, 0x1F, 0x0A, 0x1D, 0x0C, 0x22, 0x0C, 0x23, 0x0C, 0x24, 0x0C, 0x25, 0x0E}
	{
		cff_concat := _build_minimal_cff([][]u8{{14}, empty_ops})
		cf_c, c_err := font.cff_parse(cff_concat)
		testing.expect(t, c_err == .None)
		testing.expect(t, font.cff_extract_glyph_outline(&cf_c, 1, &out) == .Stack_Underflow)
		font.cff_destroy(&cf_c)
	}
	for op_i := 0; op_i < len(empty_ops); {
		step := 2 if empty_ops[op_i] == 0x0C else 1
		single := []u8{empty_ops[op_i], empty_ops[op_i + 1]} if step == 2 else []u8{empty_ops[op_i]}
		cff_empty := _build_minimal_cff([][]u8{{14}, single})
		cf_e, e_err := font.cff_parse(cff_empty)
		testing.expect(t, e_err == .None)
		res_e := font.cff_extract_glyph_outline(&cf_e, 1, &out)
		if single[0] == 0x0E {
			testing.expect(t, res_e == .None)
		} else {
			testing.expect(t, res_e == .Stack_Underflow)
		}
		font.cff_destroy(&cf_e)
		op_i += step
	}

	// 3. `subrs_ramas`: 9-level subr chain calling next 30x (30^9) -> .Step_Limit_Exceeded
	subrs := make([][]u8, 10, context.temp_allocator)
	for k in 0..<9 {
		sb := make([dynamic]u8, context.temp_allocator)
		for _ in 0..<30 {
			_cff_num_bytes(&sb, i32(k + 1) - 107)
			append(&sb, 10)
		}
		append(&sb, 11)
		subrs[k] = sb[:]
	}
	subrs[9] = []u8{140, 140, 5, 11}
	caller_cs := make([dynamic]u8, context.temp_allocator)
	append(&caller_cs, 139, 139, 21) // 0 0 rmoveto
	_cff_num_bytes(&caller_cs, -107)
	append(&caller_cs, 10, 14)
	cff_bomb := _build_minimal_cff([][]u8{{14}, caller_cs[:]}, subrs = subrs)
	cf_bomb, bomb_err := font.cff_parse(cff_bomb)
	testing.expect(t, bomb_err == .None)
	defer font.cff_destroy(&cf_bomb)
	testing.expect(t, font.cff_extract_glyph_outline(&cf_bomb, 1, &out) == .Step_Limit_Exceeded)

	// 4. `cff_indice_desordenado`: bad INDEX offset 1<<30 in the middle
	bad_cff := make([dynamic]u8, context.temp_allocator)
	append(&bad_cff, ..cff_ok)
	// Directly test corrupt INDEX inside header by crafting CharStrings INDEX with 1<<30 offset
	corrupt_idx := make([dynamic]u8, context.temp_allocator)
	_push_u16be(&corrupt_idx, 3); append(&corrupt_idx, 4)
	_push_u32be(&corrupt_idx, 1)
	_push_u32be(&corrupt_idx, 1 << 30)
	_push_u32be(&corrupt_idx, (1 << 30) + 10)
	_push_u32be(&corrupt_idx, 4)
	append(&corrupt_idx, 14, 14, 14)
	// Build minimal CFF whose TopDICT points CharStrings to `corrupt_idx`
	hdr := []u8{1, 0, 4, 4}
	nidx := _cff_build_index([][]u8{transmute([]u8)string("X")})
	sidx := _cff_build_index(nil)
	gidx := _cff_build_index(nil)
	td := make([dynamic]u8, context.temp_allocator)
	append(&td, 29); _push_i32be(&td, 0); append(&td, 17)
	dummy_td := _cff_build_index([][]u8{td[:]})
	cs_off := i32(len(hdr) + len(nidx) + len(dummy_td) + len(sidx) + len(gidx))
	clear(&td); append(&td, 29); _push_i32be(&td, cs_off); append(&td, 17)
	real_td := _cff_build_index([][]u8{td[:]})
	desord := make([dynamic]u8, context.temp_allocator)
	append(&desord, ..hdr); append(&desord, ..nidx); append(&desord, ..real_td); append(&desord, ..sidx); append(&desord, ..gidx); append(&desord, ..corrupt_idx[:])
	_, bad_err := font.cff_parse(desord[:])
	testing.expect(t, bad_err == .Offset_Overflow || bad_err == .Invalid_Index)

	// 5. OpenType CFF (`OTTO` sfnt wrapping CFF table)
	otto_raw := _build_sfnt([]_SFNT_Entry{
		{tag = "CFF ", data = cff_ok},
		{tag = "head", data = _make_head(1000, 0)},
		{tag = "maxp", data = _make_maxp(2)},
	})
	otto_raw[0] = 'O'; otto_raw[1] = 'T'; otto_raw[2] = 'T'; otto_raw[3] = 'O'
	sf_otto, otto_err := font.sfnt_parse(otto_raw)
	testing.expect(t, otto_err == .None && sf_otto.is_cff_opentype)
	defer font.sfnt_destroy(&sf_otto)
	cff_from_sfnt, cff_sf_err := font.cff_parse(sf_otto.cff_data)
	testing.expect(t, cff_sf_err == .None)
	defer font.cff_destroy(&cff_from_sfnt)
	testing.expect(t, font.cff_extract_glyph_outline(&cff_from_sfnt, 1, &out) == .None)
	testing.expect(t, out.bbox.x0 == -200 && out.bbox.x1 == 1200)

	// 6. `cff_experta`: 65,000-glyph CFF with ExpertEncoding (Encoding=1) + O(1) lookups
	{
		n_exp :: 65_000
		exp_hdr := []u8{1, 0, 4, 4}
		exp_nidx := _cff_build_index([][]u8{transmute([]u8)string("Expert65k")})
		exp_sidx := _cff_build_index(nil)
		exp_gidx := _cff_build_index(nil)
		// CharStrings INDEX: 65,000 minimal `endchar` glyphs (1 byte each)
		exp_cs_idx := make([dynamic]u8, context.temp_allocator)
		_push_u16be(&exp_cs_idx, u16(n_exp))
		append(&exp_cs_idx, 3) // offSize = 3
		for i in 0..=n_exp {
			o := u32(i + 1)
			append(&exp_cs_idx, u8(o >> 16), u8(o >> 8), u8(o))
		}
		for _ in 0..<n_exp { append(&exp_cs_idx, 14) }
		// Format 1 charset: 64,999 glyphs mapped to SIDs
		exp_cset := make([dynamic]u8, context.temp_allocator)
		append(&exp_cset, 1)
		for i in 0..<(n_exp - 1) {
			_push_u16be(&exp_cset, u16(1400 + (i % 100)))
			append(&exp_cset, 0)
		}
		make_exp_top := proc(enc_off, cs_off, cset_off: i32, a := context.temp_allocator) -> []u8 {
			td := make([dynamic]u8, a)
			append(&td, 29); _push_i32be(&td, enc_off);  append(&td, 16)
			append(&td, 29); _push_i32be(&td, cset_off); append(&td, 15)
			append(&td, 29); _push_i32be(&td, cs_off);   append(&td, 17)
			return td[:]
		}
		dummy_etd := _cff_build_index([][]u8{make_exp_top(1, 0, 0)})
		base_e := len(exp_hdr) + len(exp_nidx) + len(dummy_etd) + len(exp_sidx) + len(exp_gidx)
		real_etd := _cff_build_index([][]u8{make_exp_top(1, i32(base_e), i32(base_e + len(exp_cs_idx)))})
		exp_cff := make([dynamic]u8, context.temp_allocator)
		append(&exp_cff, ..exp_hdr); append(&exp_cff, ..exp_nidx); append(&exp_cff, ..real_etd)
		append(&exp_cff, ..exp_sidx); append(&exp_cff, ..exp_gidx)
		append(&exp_cff, ..exp_cs_idx[:]); append(&exp_cff, ..exp_cset[:])

		t_start := time.tick_now()
		cf_exp, exp_err := font.cff_parse(exp_cff[:])
		testing.expect(t, exp_err == .None && font.cff_glyph_count(&cf_exp) == n_exp)
		defer font.cff_destroy(&cf_exp)
		for c in u8(0)..<255 {
			_ = font.cff_resolve_pdf_code(&cf_exp, c, nil)
		}
		testing.expect(t, time.duration_seconds(time.tick_since(t_start)) < 2.0)
	}

	// Predefined Expert Charset (1) + ExpertEncoding (1) maps 'a' (97 -> SID 274 "Asmall") to GID 55
	{
		e_hdr := []u8{1, 0, 4, 4}
		e_nidx := _cff_build_index([][]u8{transmute([]u8)string("ExpertPre")})
		e_sidx := _cff_build_index(nil)
		e_gidx := _cff_build_index(nil)
		e_cs_items := make([][]u8, 60, context.temp_allocator)
		for &it in e_cs_items { it = []u8{14} }
		e_cs := _cff_build_index(e_cs_items)
		mk_td :: proc(cs_off: i32, a := context.temp_allocator) -> []u8 {
			td := make([dynamic]u8, a)
			append(&td, 29); _push_i32be(&td, 1); append(&td, 16) // Encoding = 1 (Expert)
			append(&td, 29); _push_i32be(&td, 1); append(&td, 15) // charset = 1 (Expert)
			append(&td, 29); _push_i32be(&td, cs_off); append(&td, 17)
			return td[:]
		}
		dt := _cff_build_index([][]u8{mk_td(0)})
		pe_cs_off := i32(len(e_hdr) + len(e_nidx) + len(dt) + len(e_sidx) + len(e_gidx))
		rt := _cff_build_index([][]u8{mk_td(pe_cs_off)})
		ebuf := make([dynamic]u8, context.temp_allocator)
		append(&ebuf, ..e_hdr); append(&ebuf, ..e_nidx); append(&ebuf, ..rt)
		append(&ebuf, ..e_sidx); append(&ebuf, ..e_gidx); append(&ebuf, ..e_cs)
		cf_pe, pe_err := font.cff_parse(ebuf[:])
		testing.expect(t, pe_err == .None)
		defer font.cff_destroy(&cf_pe)
		// 'a' (97) in ExpertEncoding = SID 274 ("Asmall"), at Expert charset index 54 -> GID 55
		testing.expect(t, font.cff_resolve_pdf_code(&cf_pe, 'a', nil) == 55)
	}
}

// -----------------------------------------------------------------------------
// 3. Type 1 Tests (PFA/PFB, eexec, subrs bomb, seac cycle)
// -----------------------------------------------------------------------------

@(test)
test_type1_conformance_and_hostile :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Build Type 1 box glyph + subr bomb glyph
	cs_box := _t1_encrypt([]u8{
		0, 0, 0, 0,
		139, 247, 892 & 0xFF, 13, // 0 1000 hsbw? Wait: 1000 = 247*256 + 108 -> use 100 -> 239:
	}, 4330)
	_ = cs_box

	make_cs :: proc(ops: []u8, alloc := context.temp_allocator) -> []u8 {
		plain := make([dynamic]u8, alloc)
		append(&plain, 0, 0, 0, 0) // lenIV=4
		append(&plain, ..ops)
		return _t1_encrypt(plain[:], 4330, alloc)
	}

	box_ops := make([dynamic]u8, context.temp_allocator)
	append(&box_ops, 139, 239, 13)       // 0 100 hsbw
	append(&box_ops, 149, 149, 21)       // 10 10 rmoveto
	append(&box_ops, 189, 139, 5)        // 50 0 rlineto
	append(&box_ops, 139, 189, 5)        // 0 50 rlineto
	append(&box_ops, 89, 139, 5)         // -50 0 rlineto
	append(&box_ops, 9, 14)              // closepath endchar
	enc_box := make_cs(box_ops[:])
	enc_nd  := make_cs([]u8{139, 239, 13, 14})
	enc_seac := make_cs([]u8{139, 239, 13, 139, 139, 139, 139 + 65, 139 + 65, 12, 6}) // seac self-cycle on 'A'

	// Subr bomb: 9 subrs calling next 10x
	subr_str := make([dynamic]u8, context.temp_allocator)
	for i in 0..<9 {
		sops := make([dynamic]u8, context.temp_allocator)
		if i < 8 {
			for _ in 0..<10 {
				append(&sops, u8(139 + i + 1), 10)
			}
			append(&sops, 11)
		} else {
			append(&sops, 140, 140, 5, 11)
		}
		esub := make_cs(sops[:])
		append(&subr_str, ..transmute([]u8)string("dup "))
		append(&subr_str, u8('0' + i))
		append(&subr_str, ' ', u8('0' + len(esub) / 10) if len(esub) >= 10 else ' ')
		if len(esub) >= 10 {
			append(&subr_str, u8('0' + len(esub) % 10))
		} else {
			append(&subr_str, u8('0' + len(esub)))
		}
		append(&subr_str, ..transmute([]u8)string(" RD "))
		append(&subr_str, ..esub)
		append(&subr_str, ..transmute([]u8)string(" NP\n"))
	}

	enc_bomb := make_cs([]u8{139, 239, 13, 139, 139, 21, 139, 10, 14})

	priv := make([dynamic]u8, context.temp_allocator)
	append(&priv, 0x80, 0x00, 0x00, 0x00)
	append(&priv, ..transmute([]u8)string("dup /Private 15 dict dup begin\n/lenIV 4 def\n/Subrs 9 array\n"))
	append(&priv, ..subr_str[:])
	append(&priv, ..transmute([]u8)string("ND\n2 index /CharStrings 4 dict dup begin\n/.notdef "))
	// helper to emit entry
	emit_cs :: proc(dst: ^[dynamic]u8, name: string, cs: []u8) {
		append(dst, ..transmute([]u8)name)
		append(dst, ' ')
		if len(cs) >= 10 { append(dst, u8('0' + len(cs) / 10)) }
		append(dst, u8('0' + len(cs) % 10))
		append(dst, ..transmute([]u8)string(" RD "))
		append(dst, ..cs)
		append(dst, ..transmute([]u8)string(" ND\n"))
	}
	emit_cs(&priv, "/.notdef", enc_nd)
	// reset last manual /.notdef by rebuilding priv cleanly
	clear(&priv)
	append(&priv, 0x80, 0x00, 0x00, 0x00)
	append(&priv, ..transmute([]u8)string("dup /Private 15 dict dup begin\n/lenIV 4 def\n/Subrs 9 array\n"))
	append(&priv, ..subr_str[:])
	append(&priv, ..transmute([]u8)string("ND\n2 index /CharStrings 4 dict dup begin\n"))
	emit_cs(&priv, "/.notdef", enc_nd)
	emit_cs(&priv, "/box", enc_box)
	emit_cs(&priv, "/A", enc_seac)
	emit_cs(&priv, "/bomb", enc_bomb)
	append(&priv, ..transmute([]u8)string("end end readonly put put mark currentfile closefile\n"))

	claro := "%!PS-AdobeFont-1.0: Caja\n11 dict dup begin\n/FontMatrix [0.001 0 0 0.001 0 0] readonly def\n/Encoding 256 array\n0 1 255 {1 index exch /.notdef put} for\ndup 65 /A put\ndup 66 /box put\nreadonly def\ncurrentfile eexec\n"
	eexec_bin := _t1_encrypt(priv[:], 55665)

	t1_prog := make([dynamic]u8, context.temp_allocator)
	append(&t1_prog, ..transmute([]u8)claro)
	append(&t1_prog, ..eexec_bin)
	append(&t1_prog, ..transmute([]u8)string("\ncleartomark\n"))

	t1, err := font.type1_parse(t1_prog[:])
	testing.expect(t, err == .None)
	defer font.type1_destroy(&t1)

	testing.expect(t, font.type1_glyph_name_for_code(&t1, 'B') == "box")

	out: font.Outline
	font.outline_init(&out)
	defer font.outline_destroy(&out)

	testing.expect(t, font.type1_extract_glyph_outline(&t1, "box", &out) == .None)
	testing.expect(t, out.advance_width == 100)
	testing.expect(t, out.bbox.x0 == 10 && out.bbox.x1 == 60 && out.bbox.y0 == 10 && out.bbox.y1 == 60)

	// `seac` cycle fails cleanly
	testing.expect(t, font.type1_extract_glyph_outline(&t1, "A", &out) == .Cycle_Detected)
	// `type1_subrs` 10^9 call bomb fails cleanly
	testing.expect(t, font.type1_extract_glyph_outline(&t1, "bomb", &out) == .Step_Limit_Exceeded)

	// PFB container wrapping the exact same Type 1 program
	pfb := make([dynamic]u8, context.temp_allocator)
	append(&pfb, 0x80, 0x01)
	c_len := u32(len(claro))
	append(&pfb, u8(c_len), u8(c_len >> 8), u8(c_len >> 16), u8(c_len >> 24))
	append(&pfb, ..transmute([]u8)claro)
	append(&pfb, 0x80, 0x02)
	b_len := u32(len(eexec_bin))
	append(&pfb, u8(b_len), u8(b_len >> 8), u8(b_len >> 16), u8(b_len >> 24))
	append(&pfb, ..eexec_bin)
	append(&pfb, 0x80, 0x01)
	tail_str := "\ncleartomark\n"
	t_len := u32(len(tail_str))
	append(&pfb, u8(t_len), u8(t_len >> 8), u8(t_len >> 16), u8(t_len >> 24))
	append(&pfb, ..transmute([]u8)tail_str)
	append(&pfb, 0x80, 0x03)

	t1_pfb, pfb_err := font.type1_parse(pfb[:])
	testing.expect(t, pfb_err == .None)
	defer font.type1_destroy(&t1_pfb)
	testing.expect(t, font.type1_extract_glyph_outline(&t1_pfb, "box", &out) == .None)
	testing.expect(t, out.bbox.x0 == 10 && out.bbox.x1 == 60)

	// Overflow / negative RD lengths in /Subrs and /CharStrings must never wrap signed int or panic
	ovf_priv := "dup /Private 8 dict dup begin\n/Subrs 2 array\ndup 0 9223372036854775807 RD abc NP\ndup 1 -5 RD abc NP\nND\n/CharStrings 2 dict dup begin\n/A 9223372036854775807 RD xyz ND\n/B -1 RD xyz ND\nend end readonly put put\n"
	ovf_full := make([dynamic]u8, context.temp_allocator)
	append(&ovf_full, 0x80, 0, 0, 0)
	append(&ovf_full, ..transmute([]u8)ovf_priv)
	ovf_eexec := _t1_encrypt(ovf_full[:], 55665)
	ovf_prog := make([dynamic]u8, context.temp_allocator)
	append(&ovf_prog, ..transmute([]u8)string("%!PS-AdobeFont-1.0: Ovf\ncurrentfile eexec\n"))
	append(&ovf_prog, ..ovf_eexec)
	t1_ovf, ovf_err := font.type1_parse(ovf_prog[:])
	testing.expect(t, ovf_err == .None)
	font.type1_destroy(&t1_ovf)
}

// -----------------------------------------------------------------------------
// 4. Encodings, AGL, ZapfDingbats & Iterative CMap / ToUnicode Tests
// -----------------------------------------------------------------------------

@(test)
test_encodings_agl_dingbats_and_glifo_uni :: proc(t: ^testing.T) {
	// Verify every non-empty entry in all 6 Annex D encodings resolves cleanly via AGL/ZapfDingbats
	for kind in font.Encoding_Kind {
		enc: font.Encoding_Table
		font.encoding_init(&enc, kind)
		for code in 0..<256 {
			name := enc.names[code]
			if len(name) > 0 && name != ".notdef" {
				runes: [4]rune
				n := font.glyph_name_to_runes(name, runes[:])
				testing.expect(t, n > 0)
			}
		}
	}

	// ZapfDingbats spot check
	r_zd, ok_zd := font.encoding_code_to_rune(.ZapfDingbats, 0x22)
	testing.expect(t, ok_zd && r_zd == '✂')

	// `glifo_uni` hostile multi-byte UTF-8 glyph names must not crash or split runes
	runes: [8]rune
	testing.expect(t, font.glyph_name_to_runes("uni0\xc3\xa9\xc3\xa9", runes[:]) == 0)
	testing.expect(t, font.glyph_name_to_runes("uni\xe2\x82\xac\xe2\x82\xac", runes[:]) == 0)
	testing.expect(t, font.glyph_name_to_runes("u\xc3\xa9\xc3\xa9", runes[:]) == 0)
	testing.expect(t, font.glyph_name_to_runes("uniD800", runes[:]) == 0)

	// Valid `uniXXXX` ligatures & `uXXXXX`
	n_lig := font.glyph_name_to_runes("uni00410042", runes[:])
	testing.expect(t, n_lig == 2 && runes[0] == 'A' && runes[1] == 'B')
	n_u := font.glyph_name_to_runes("u1F600", runes[:])
	testing.expect(t, n_u == 1 && runes[0] == 0x1F600)
	n_ff := font.glyph_name_to_runes("f_f_i.liga", runes[:])
	testing.expect(t, n_ff == 3 && runes[0] == 'f' && runes[1] == 'f' && runes[2] == 'i')
}

@(test)
test_cmap_iterative_and_hostile_vectors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. `cmap_enorme`: 1,000,000 nested `{` -> stopped cleanly at MAX_CMAP_BRACKET_DEPTH
	huge_braces := make([]u8, 1_000_000, context.temp_allocator)
	for &b in huge_braces { b = '{' }
	cm_braces: font.CMap_Table
	testing.expect(t, font.cmap_parse(&cm_braces, huge_braces) == .Stack_Overflow)

	// Flat token bomb stopped cleanly via Budget_Reader token cap
	flat_toks := make([dynamic]u8, context.temp_allocator)
	for _ in 0..<15_000 { append(&flat_toks, '{', '}') }
	cm_flat: font.CMap_Table
	testing.expect(t, font.cmap_parse(&cm_flat, flat_toks[:], max_tokens = 10_000) == .Out_Of_Budget)

	// `codigos_rangos`: 200,000 codespace ranges + 100,000 lookups in O(log N)
	{
		cm_buf := make([dynamic]u8, context.temp_allocator)
		append(&cm_buf, ..transmute([]u8)string("/CMapName /C def /CMapType 1 def\n"))
		line_buf: [64]u8
		for block_start := 0; block_start < 199_999; block_start += 100 {
			cnt := min(100, 199_999 - block_start)
			hdr_s := fmt.bprintf(line_buf[:], "%d begincodespacerange\n", cnt)
			append(&cm_buf, ..transmute([]u8)hdr_s)
			for k in 0..<cnt {
				code := u32(0x01000000 + 2 * (block_start + k))
				entry_s := fmt.bprintf(line_buf[:], "<%08X> <%08X>\n", code, code)
				append(&cm_buf, ..transmute([]u8)entry_s)
			}
			append(&cm_buf, ..transmute([]u8)string("endcodespacerange\n"))
		}
		append(&cm_buf, ..transmute([]u8)string("1 begincodespacerange\n<0000> <00FF>\nendcodespacerange\n1 begincidrange\n<0000> <00FF> 0\nendcidrange\n1 begincidrange\n<01010000> <01010000> 777\nendcidrange\nendcmap"))

		t_start := time.tick_now()
		cm_200k: font.CMap_Table
		testing.expect(t, font.cmap_parse(&cm_200k, cm_buf[:]) == .None)
		defer font.cmap_destroy(&cm_200k)

		sample := [2]u8{0x00, 0x24}
		for _ in 0..<100_000 {
			cid_200k, con_200k, ok_200k := font.cmap_next_cid(&cm_200k, sample[:])
			testing.expect(t, ok_200k && con_200k == 2 && cid_200k == 0x24)
		}
		sample4 := [4]u8{0x01, 0x01, 0x00, 0x00}
		cid4, con4, ok4 := font.cmap_next_cid(&cm_200k, sample4[:])
		testing.expect(t, ok4 && con4 == 4 && cid4 == 777)
		testing.expect(t, time.duration_seconds(time.tick_since(t_start)) < 3.0)
	}

	// Overlapping bfrange/cidrange latest-wins precedence
	ov_cmap := "1 begincodespacerange <0000> <FFFF> endcodespacerange\n2 begincidrange\n<0010> <0020> 100\n<0015> <0015> 500\nendcidrange\n2 beginbfrange\n<0010> <0020> <0041>\n<0015> <0015> <005A>\nendbfrange\nendcmap"
	cm_ov: font.CMap_Table
	testing.expect(t, font.cmap_parse(&cm_ov, transmute([]u8)ov_cmap) == .None)
	defer font.cmap_destroy(&cm_ov)
	ov_cid, _, ov_ok := font.cmap_next_cid(&cm_ov, []u8{0x00, 0x15})
	testing.expect(t, ov_ok && ov_cid == 500)
	ov_out: [4]rune
	ov_rc, ov_bf_ok := font.cmap_lookup_unicode(&cm_ov, []u8{0x00, 0x15}, ov_out[:])
	testing.expect(t, ov_bf_ok && ov_rc == 1 && ov_out[0] == 'Z')

	// `beginbfrange` array form with lo near max(u64) must not wrap u64
	tu_wrap := "1 beginbfrange\n<FFFFFFFFFFFFFFFF> <FFFFFFFFFFFFFFFF> [<0041> <0042>]\nendbfrange\nendcmap"
	cm_wrap: font.CMap_Table
	testing.expect(t, font.cmap_parse(&cm_wrap, transmute([]u8)tu_wrap) == .None)
	font.cmap_destroy(&cm_wrap)

	// 2. `tounicode_largo`: 24-hex-digit codes (no float precision infinite loop)
	tu_largo := "/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n1 begincodespacerange <0000> <FFFF> endcodespacerange\n2 beginbfrange\n<FFFFFFFFFFFFFFFFFFFFFFFF> <FFFFFFFFFFFFFFFFFFFFFFFF> <0041>\n<0000> <FFFFFFFFFFFFFFFFFFFFFFFF> <0041>\nendbfrange\nendcmap end end"
	cm_largo: font.CMap_Table
	testing.expect(t, font.cmap_parse(&cm_largo, transmute([]u8)tu_largo) == .None)
	font.cmap_destroy(&cm_largo)

	// 3. `tounicode_rango`: 4.3-billion range `<00000000> <FFFFFFFF> <0041>` stored in O(1) memory & time
	tu_rango := "/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n1 begincodespacerange <00000000> <FFFFFFFF> endcodespacerange\n1 beginbfrange\n<00000000> <FFFFFFFF> <0041>\nendbfrange\nendcmap end end"
	cm_rango: font.CMap_Table
	testing.expect(t, font.cmap_parse(&cm_rango, transmute([]u8)tu_rango) == .None)
	defer font.cmap_destroy(&cm_rango)

	out_r: [4]rune
	rc, found := font.cmap_lookup_unicode(&cm_rango, []u8{0x00, 0x00, 0x00, 0x02}, out_r[:])
	testing.expect(t, found && rc == 1 && out_r[0] == 'C')

	// 4. CID CMap + bfrange array + Identity-H/V
	cid_cmap := "/CMapName /Test def /WMode 1 def\n1 begincodespacerange <0000> <FFFF> endcodespacerange\n1 begincidrange\n<0010> <0020> 100\nendcidrange\n1 beginbfrange\n<0010> <0011> [<00660069> <0066006C>]\nendbfrange\nendcmap"
	cm_cid: font.CMap_Table
	testing.expect(t, font.cmap_parse(&cm_cid, transmute([]u8)cid_cmap) == .None)
	defer font.cmap_destroy(&cm_cid)
	testing.expect(t, cm_cid.wmode == .Vertical)
	cid, consumed, cid_ok := font.cmap_next_cid(&cm_cid, []u8{0x00, 0x15})
	testing.expect(t, cid_ok && consumed == 2 && cid == 105)
	rc_arr, ok_arr := font.cmap_lookup_unicode(&cm_cid, []u8{0x00, 0x10}, out_r[:])
	testing.expect(t, ok_arr && rc_arr == 2 && out_r[0] == 'f' && out_r[1] == 'i')

	cm_id: font.CMap_Table
	testing.expect(t, font.cmap_init_identity(&cm_id, vertical = false) == .None)
	defer font.cmap_destroy(&cm_id)
	id_cid, id_con, id_ok := font.cmap_next_cid(&cm_id, []u8{0x01, 0x02})
	testing.expect(t, id_ok && id_con == 2 && id_cid == 0x0102)
}

@(test)
test_multilingual_fallback_cjk_tables_and_stem_darkening :: proc(t: ^testing.T) {
	// 1. Script-specific fallback roles for non-Latin / non-CJK scripts
	testing.expect(t, font.fallback_role_for_rune('ع') == .Script_Arabic)
	testing.expect(t, font.fallback_role_for_rune('א') == .Script_Hebrew)
	testing.expect(t, font.fallback_role_for_rune('ह') == .Script_Devanagari)
	testing.expect(t, font.fallback_role_for_rune('ก') == .Script_Thai)
	testing.expect(t, font.fallback_role_for_rune('ப') == .Script_Tamil)
	testing.expect(t, font.fallback_role_for_rune('ក') == .Script_Khmer)
	testing.expect(t, font.fallback_role_for_rune('አ') == .Script_Ethiopic)
	testing.expect(t, font.fallback_role_for_rune('ქ') == .Script_Georgian)
	testing.expect(t, font.fallback_role_for_rune('Գ') == .Script_Armenian)
	testing.expect(t, font.fallback_role_for_rune('한') == .CJK_Korea)

	// 2. CJK Serif vs Sans differentiation
	testing.expect(t, font.fallback_role_for_pdf_font("PMingLiU", 0, .CNS1, true) == .CJK_CNS_Serif)
	testing.expect(t, font.fallback_role_for_pdf_font("MS-Gothic", 0, .Japan1, true) == .CJK_Japan)
	testing.expect(t, font.fallback_role_for_pdf_font("SimSun", 0, .GB1, true) == .CJK_GB_Serif)
	testing.expect(t, font.fallback_role_for_pdf_font("Batang", 0, .Korea1, true) == .CJK_Korea_Serif)

	// 3. Full legacy CJK encoding -> Unicode ideograph lookup
	r_sjis, ok_sjis := font.cjk_code_to_rune(.RKSJ_90ms, []u8{0x88, 0x9F})
	testing.expect(t, ok_sjis && r_sjis == '亜')

	r_gbk, ok_gbk := font.cjk_code_to_rune(.GBK_EUC, []u8{0xD6, 0xD0})
	testing.expect(t, ok_gbk && r_gbk == '中')

	r_b5, ok_b5 := font.cjk_code_to_rune(.B5pc, []u8{0xBA, 0x7E})
	testing.expect(t, ok_b5 && r_b5 == '漢')

	r_uhc, ok_uhc := font.cjk_code_to_rune(.KSCms_UHC, []u8{0xC7, 0xD1})
	testing.expect(t, ok_uhc && r_uhc == '한')

	r_euc, ok_euc := font.cjk_code_to_rune(.EUC_JP, []u8{0xB0, 0xA1})
	testing.expect(t, ok_euc && r_euc == '亜')

	// 4. Stem darkening expands small ppem outlines and is a no-op at large ppem
	o: font.Outline
	font.outline_init(&o)
	defer font.outline_destroy(&o)
	// CCW square [0.1, 0.1] -> [0.5, 0.5] in 1-pt space
	_ = font.outline_move_to(&o, {0.1, 0.1})
	_ = font.outline_line_to(&o, {0.5, 0.1})
	_ = font.outline_line_to(&o, {0.5, 0.5})
	_ = font.outline_line_to(&o, {0.1, 0.5})
	_ = font.outline_close(&o)

	font.outline_stem_darken(&o, 32.0)
	testing.expect(t, o.bbox.x0 == 0.1 && o.bbox.x1 == 0.5)

	font.outline_stem_darken(&o, 8.0)
	testing.expect(t, o.bbox.x0 < 0.1 && o.bbox.x1 > 0.5)
	testing.expect(t, o.bbox.y0 < 0.1 && o.bbox.y1 > 0.5)
}

@(test)
test_tt_vm_extreme_i32_and_zero_ppem_outline :: proc(t: ^testing.T) {
	// 1. CEILING, IUP[x], and IP with extreme i32 coordinates must not overflow or trap on div-by-zero.
	vm: font.TT_VM
	testing.expect(t, font.tt_vm_init(&vm, 1000, 64, 16, 16, 16, nil, nil, nil) == .None)
	defer font.tt_vm_destroy(&vm)
	testing.expect(t, font.tt_vm_prepare_size(&vm, 12.0) == .None)

	pts := [?]font.TT_Point{
		{x = 0, ox = min(i32) / 2, y = 0, oy = 0, touched_x = true, on_curve = true},
		{x = 10, ox = 0, y = 0, oy = 0, touched_x = false, on_curve = true},
		{x = 100, ox = max(i32) / 2, y = 0, oy = 0, touched_x = true, on_curve = true},
	}
	end_pts := [?]u16{2}
	valid_code := [?]byte{
		0xB8, 0x7F, 0xFF, // PUSHW 32767
		0x67,             // CEILING
		0x21,             // POP
		0x31,             // IUP[x]
	}
	budget := font.TT_VM_Budget{steps_remaining = 1000, back_jumps_remaining = 100}
	testing.expect(t, font.tt_vm_run_glyph(&vm, valid_code[:], pts[:], end_pts[:], &budget) == .None)

	// 2. sfnt_extract_glyph_outline with ppem = 0 and glyf bytecode instructions must NOT produce NaN/Inf.
	hb: [dynamic]u8
	defer delete(hb)
	_push_i16be(&hb, 1) // 1 contour
	_push_i16be(&hb, 0); _push_i16be(&hb, 0); _push_i16be(&hb, 500); _push_i16be(&hb, 500)
	_push_u16be(&hb, 3) // endPts[0] = 3
	_push_u16be(&hb, 1) // instructionLength = 1
	append(&hb, 0x00)   // SVTCA[0]
	for _ in 0..<4 { append(&hb, 0x01) } // 4 on-curve flags
	append(&hb, 0, 0, 0x01, 0xF4, 0, 0, 0xFE, 0x0C)
	append(&hb, 0, 0, 0, 0, 0x01, 0xF4, 0xFE, 0x0C)

	loca := make([dynamic]u8, context.temp_allocator)
	_push_u32be(&loca, 0); _push_u32be(&loca, 0); _push_u32be(&loca, u32(len(hb)))
	hmtx := make([dynamic]u8, context.temp_allocator)
	_push_u16be(&hmtx, 500); _push_i16be(&hmtx, 0); _push_u16be(&hmtx, 500); _push_i16be(&hmtx, 0)
	ttf := _build_sfnt([]_SFNT_Entry{
		{tag = "glyf", data = hb[:]},
		{tag = "head", data = _make_head(1000, 1)},
		{tag = "hhea", data = _make_hhea(2)},
		{tag = "hmtx", data = hmtx[:]},
		{tag = "loca", data = loca[:]},
		{tag = "maxp", data = _make_maxp(2)},
	})
	sf, err := font.sfnt_parse(ttf)
	testing.expect(t, err == .None)
	defer font.sfnt_destroy(&sf)

	out: font.Outline
	font.outline_init(&out)
	defer font.outline_destroy(&out)
	testing.expect(t, font.sfnt_extract_glyph_outline(&sf, 1, &out, ppem = 0.0, hint_mode = .Auto_Fallback) == .None)
	testing.expect(t, !math.is_nan(out.bbox.x0) && !math.is_inf(out.bbox.x0, 0))
}
