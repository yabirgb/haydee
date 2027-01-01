package test_haydee_font

import "core:testing"
import font "../../../src/font"

@(private="file")
_append_u16be :: proc(b: ^[dynamic]u8, v: u16) {
	append(b, u8(v >> 8), u8(v))
}

@(private="file")
_append_u32be :: proc(b: ^[dynamic]u8, v: u32) {
	append(b, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

@(private="file")
_Sfnt_Table_Input :: struct {
	tag:  u32,
	data: []u8,
}

@(private="file")
_build_sfnt :: proc(tables: []_Sfnt_Table_Input) -> [dynamic]u8 {
	buf := make([dynamic]u8, 0, 512)
	n := u16(len(tables))
	_append_u32be(&buf, 0x00010000)
	_append_u16be(&buf, n)
	_append_u16be(&buf, 0)
	_append_u16be(&buf, 0)
	_append_u16be(&buf, 0)

	dir_start := len(buf)
	for _ in 0..<len(tables) {
		for _ in 0..<16 {
			append(&buf, 0)
		}
	}

	for tbl, i in tables {
		off := u32(len(buf))
		append(&buf, ..tbl.data)
		for len(buf) % 4 != 0 {
			append(&buf, 0)
		}
		rec := dir_start + i * 16
		buf[rec + 0] = u8(tbl.tag >> 24)
		buf[rec + 1] = u8(tbl.tag >> 16)
		buf[rec + 2] = u8(tbl.tag >> 8)
		buf[rec + 3] = u8(tbl.tag)
		buf[rec + 8]  = u8(off >> 24)
		buf[rec + 9]  = u8(off >> 16)
		buf[rec + 10] = u8(off >> 8)
		buf[rec + 11] = u8(off)
		l := u32(len(tbl.data))
		buf[rec + 12] = u8(l >> 24)
		buf[rec + 13] = u8(l >> 16)
		buf[rec + 14] = u8(l >> 8)
		buf[rec + 15] = u8(l)
	}
	return buf
}

@(private="file")
_make_head_table :: proc(upem: u16) -> [54]u8 {
	h: [54]u8
	h[18] = u8(upem >> 8)
	h[19] = u8(upem)
	return h
}

@(private="file")
_make_maxp_table :: proc(num_glyphs: u16) -> [6]u8 {
	m: [6]u8
	m[1] = 0x50 // 0x00005000
	m[4] = u8(num_glyphs >> 8)
	m[5] = u8(num_glyphs)
	return m
}

@(test)
test_fallback_roles_emoji_symbols_historic :: proc(t: ^testing.T) {
	testing.expect_value(t, font.fallback_role_for_rune('😀'), font.Fallback_Role.Emoji)
	testing.expect_value(t, font.fallback_role_for_rune('🚀'), font.Fallback_Role.Emoji)
	testing.expect_value(t, font.fallback_role_for_rune('∑'), font.Fallback_Role.Script_Symbols)
	testing.expect_value(t, font.fallback_role_for_rune('𓀀'), font.Fallback_Role.Script_Historic)
}

@(test)
test_sfnt_colr_v0_cpal :: proc(t: ^testing.T) {
	head := _make_head_table(1000)
	maxp := _make_maxp_table(4)
	loca: [10]u8
	glyf: [4]u8

	// COLR: 1 base glyph (gid 1 -> layer 0, count 2)
	colr := make([dynamic]u8, 0, 32)
	defer delete(colr)
	_append_u16be(&colr, 0)  // version
	_append_u16be(&colr, 1)  // numBaseGlyphRecords
	_append_u32be(&colr, 14) // baseGlyphRecordsOffset
	_append_u32be(&colr, 20) // layerRecordsOffset
	_append_u16be(&colr, 2)  // numLayerRecords
	// BaseGlyphRecord: gid=1, firstLayer=0, numLayers=2
	_append_u16be(&colr, 1)
	_append_u16be(&colr, 0)
	_append_u16be(&colr, 2)
	// LayerRecords: (gid=2, pal=0), (gid=3, pal=0xFFFF foreground)
	_append_u16be(&colr, 2)
	_append_u16be(&colr, 0)
	_append_u16be(&colr, 3)
	_append_u16be(&colr, 0xFFFF)

	// CPAL: 1 palette, 1 entry (BGRA = 0x11, 0x22, 0x33, 0xFF)
	cpal := make([dynamic]u8, 0, 20)
	defer delete(cpal)
	_append_u16be(&cpal, 0)  // version
	_append_u16be(&cpal, 1)  // numPaletteEntries
	_append_u16be(&cpal, 1)  // numPalettes
	_append_u16be(&cpal, 1)  // numColorRecords
	_append_u32be(&cpal, 14) // colorRecordsArrayOffset
	_append_u16be(&cpal, 0)  // colorRecordIndices[0]
	append(&cpal, 0x00, 0x80, 0xFF, 0xFF) // B=0, G=128, R=255, A=255

	sfnt_bytes := _build_sfnt({
		{font.make_tag('h','e','a','d'), head[:]},
		{font.make_tag('m','a','x','p'), maxp[:]},
		{font.make_tag('l','o','c','a'), loca[:]},
		{font.make_tag('g','l','y','f'), glyf[:]},
		{font.make_tag('C','O','L','R'), colr[:]},
		{font.make_tag('C','P','A','L'), cpal[:]},
	})
	defer delete(sfnt_bytes)

	sf, err := font.sfnt_parse(sfnt_bytes[:], false)
	defer font.sfnt_destroy(&sf)
	testing.expect_value(t, err, font.Font_Error.None)

	layers := make([dynamic]font.COLR_Layer)
	defer delete(layers)
	ok := font.sfnt_colr_layers(&sf, 1, &layers)
	testing.expect(t, ok, "expected COLR layers for gid 1")
	testing.expect_value(t, len(layers), 2)
	testing.expect_value(t, layers[0].gid, u16(2))
	testing.expect(t, !layers[0].use_foreground, "layer 0 should use palette color")
	testing.expect(t, layers[0].r > 0.99 && layers[0].b < 0.01, "expected red=1, blue=0")
	testing.expect_value(t, layers[1].gid, u16(3))
	testing.expect(t, layers[1].use_foreground, "layer 1 should use foreground color")
}

@(test)
test_sfnt_sbix_bitmap_no_glyf :: proc(t: ^testing.T) {
	head := _make_head_table(1000)
	maxp := _make_maxp_table(3)

	// Fake 24-byte PNG header with 32x32 dims
	fake_png := [24]u8{
		137, 80, 78, 71, 13, 10, 26, 10,
		0, 0, 0, 13, 'I', 'H', 'D', 'R',
		0, 0, 0, 32, // width = 32
		0, 0, 0, 32, // height = 32
	}

	// sbix: 1 strike (ppem=64), gid 1 = png, gid 2 = dupe -> 1
	sbix := make([dynamic]u8, 0, 128)
	defer delete(sbix)
	_append_u16be(&sbix, 1)  // version
	_append_u16be(&sbix, 1)  // flags
	_append_u32be(&sbix, 1)  // numStrikes
	_append_u32be(&sbix, 12) // strikeOffsets[0] = 12
	// Strike at offset 12:
	_append_u16be(&sbix, 64) // ppem
	_append_u16be(&sbix, 72) // ppi
	// glyphDataOffsets[4] (num_glyphs+1 = 4, 16 bytes -> starts at strike+20)
	_append_u32be(&sbix, 20) // gid 0 start (empty)
	_append_u32be(&sbix, 20) // gid 1 start
	_append_u32be(&sbix, 52) // gid 2 start (20 + 8 + 24 = 52)
	_append_u32be(&sbix, 62) // end (52 + 8 + 2 = 62)
	// gid 1: ox=4, oy=-8, 'png ', fake_png
	_append_u16be(&sbix, 4)
	_append_u16be(&sbix, transmute(u16)(i16(-8)))
	append(&sbix, 'p', 'n', 'g', ' ')
	append(&sbix, ..fake_png[:])
	// gid 2: ox=0, oy=0, 'dupe', target=1
	_append_u16be(&sbix, 0)
	_append_u16be(&sbix, 0)
	append(&sbix, 'd', 'u', 'p', 'e')
	_append_u16be(&sbix, 1)

	sfnt_bytes := _build_sfnt({
		{font.make_tag('h','e','a','d'), head[:]},
		{font.make_tag('m','a','x','p'), maxp[:]},
		{font.make_tag('s','b','i','x'), sbix[:]},
	})
	defer delete(sfnt_bytes)

	sf, err := font.sfnt_parse(sfnt_bytes[:], false)
	defer font.sfnt_destroy(&sf)
	testing.expect_value(t, err, font.Font_Error.None)

	bm1, ok1 := font.sfnt_sbix_bitmap(&sf, 1, 48.0)
	testing.expect(t, ok1, "expected sbix bitmap for gid 1")
	testing.expect_value(t, bm1.ppem, u16(64))
	testing.expect_value(t, bm1.width_px, 32)
	testing.expect_value(t, bm1.height_px, 32)
	testing.expect_value(t, bm1.w_em, 0.5)
	testing.expect_value(t, bm1.h_em, 0.5)

	bm2, ok2 := font.sfnt_sbix_bitmap(&sf, 2, 48.0)
	testing.expect(t, ok2, "expected sbix dupe redirect for gid 2")
	testing.expect_value(t, bm2.width_px, 32)
}

@(test)
test_sfnt_cbdt_cblc_bitmap_no_glyf :: proc(t: ^testing.T) {
	head := _make_head_table(1000)
	maxp := _make_maxp_table(3)

	fake_png := [24]u8{
		137, 80, 78, 71, 13, 10, 26, 10,
		0, 0, 0, 13, 'I', 'H', 'D', 'R',
		0, 0, 0, 16, // width = 16
		0, 0, 0, 16, // height = 16
	}

	// CBLC: header (8B) + 1 BitmapSizeTable (48B) + 1 IndexSubTableArray entry (8B) + IndexSubTable1 (16B)
	cblc := make([dynamic]u8, 0, 80)
	defer delete(cblc)
	_append_u16be(&cblc, 3) // major
	_append_u16be(&cblc, 0) // minor
	_append_u32be(&cblc, 1) // numSizes
	// BitmapSizeTable at 8 (48 bytes):
	_append_u32be(&cblc, 56) // indexSubTableArrayOffset
	_append_u32be(&cblc, 24) // indexTablesSize
	_append_u32be(&cblc, 1)  // numberOfIndexSubTables
	_append_u32be(&cblc, 0)  // colorRef
	for _ in 0..<24 { append(&cblc, 0) } // hori + vert SbitLineMetrics
	_append_u16be(&cblc, 1)  // startGlyphIndex
	_append_u16be(&cblc, 1)  // endGlyphIndex
	append(&cblc, 32, 32, 32, 1) // ppemX=32, ppemY=32, bitDepth=32, flags=1
	// IndexSubTableArray[0] at 56 (8 bytes):
	_append_u16be(&cblc, 1) // firstGlyphIndex
	_append_u16be(&cblc, 1) // lastGlyphIndex
	_append_u32be(&cblc, 8) // additionalOffsetToIndexSubtable -> 64
	// IndexSubTable1 at 64:
	_append_u16be(&cblc, 1)  // indexFormat = 1
	_append_u16be(&cblc, 17) // imageFormat = 17 (SmallGlyphMetrics + PNG)
	_append_u32be(&cblc, 4)  // imageDataOffset in CBDT
	_append_u32be(&cblc, 0)  // sbitOffsets[0]
	_append_u32be(&cblc, 33) // sbitOffsets[1] (5 + 4 + 24 = 33)

	// CBDT: 4B version + glyph at offset 4
	cbdt := make([dynamic]u8, 0, 40)
	defer delete(cbdt)
	_append_u32be(&cbdt, 0x00030000)
	// SmallGlyphMetrics: h=16, w=16, bx=0, by=14, adv=16
	append(&cbdt, 16, 16, 0, 14, 16)
	_append_u32be(&cbdt, 24)
	append(&cbdt, ..fake_png[:])

	sfnt_bytes := _build_sfnt({
		{font.make_tag('h','e','a','d'), head[:]},
		{font.make_tag('m','a','x','p'), maxp[:]},
		{font.make_tag('C','B','L','C'), cblc[:]},
		{font.make_tag('C','B','D','T'), cbdt[:]},
	})
	defer delete(sfnt_bytes)

	sf, err := font.sfnt_parse(sfnt_bytes[:], false)
	defer font.sfnt_destroy(&sf)
	testing.expect_value(t, err, font.Font_Error.None)

	bm, ok := font.sfnt_cbdt_bitmap(&sf, 1, 32.0)
	testing.expect(t, ok, "expected CBDT bitmap for gid 1")
	testing.expect_value(t, bm.ppem, u16(32))
	testing.expect_value(t, bm.width_px, 16)
	testing.expect_value(t, bm.height_px, 16)
	testing.expect_value(t, bm.w_em, 0.5)
	testing.expect_value(t, bm.h_em, 0.5)
}

@(test)
test_sbix_hostile_u32_offset_wrap_rejected :: proc(t: ^testing.T) {
	head := _make_head_table(1000)
	maxp := _make_maxp_table(2)

	// Build sbix strike with o0 = 0xFFFF_FFF8, o1 = 2 (o0 + 8 would wrap u32 to 0 < o1).
	sbix := make([dynamic]u8, 0, 64)
	defer delete(sbix)
	_append_u16be(&sbix, 1) // version
	_append_u16be(&sbix, 0) // flags
	_append_u32be(&sbix, 1) // numStrikes
	_append_u32be(&sbix, 12) // strike[0] offset = 12
	_append_u16be(&sbix, 32) // ppem = 32
	_append_u16be(&sbix, 72) // ppi = 72
	// 3 glyph offsets (num_glyphs + 1 = 3): gid0, gid1, gid2
	_append_u32be(&sbix, 0)
	_append_u32be(&sbix, 0xFFFF_FFF8)
	_append_u32be(&sbix, 2)

	sfnt_bytes := _build_sfnt({
		{font.make_tag('h','e','a','d'), head[:]},
		{font.make_tag('m','a','x','p'), maxp[:]},
		{font.make_tag('s','b','i','x'), sbix[:]},
	})
	defer delete(sfnt_bytes)

	sf, err := font.sfnt_parse(sfnt_bytes[:], false)
	defer font.sfnt_destroy(&sf)
	testing.expect_value(t, err, font.Font_Error.None)

	_, ok := font.sfnt_sbix_bitmap(&sf, 1, 32.0)
	testing.expect(t, !ok)
}
