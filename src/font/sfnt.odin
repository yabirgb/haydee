package haydee_font

import "core:math"
import common "../common"

// SFNT / TrueType parser (head, hhea, hmtx, maxp, loca, glyf, cmap 0/4/6/12/13/14, post, OS/2)
// and bounded compound glyph expander + ISO 32000-1 §9.6.6.4 glyph selection (ADR-008).

MAX_SFNT_TABLES       :: 256
MAX_COMPONENT_DEPTH   :: 16
MAX_TOTAL_COMPONENTS  :: 1024
MAX_GLYPH_POINTS      :: 65_536
MAX_GLYPH_CONTOURS    :: 16_384

Hint_Mode :: enum u8 {
	None = 0,
	Auto_Fallback, // run VM hinting; degrade cleanly to unhinted if VM budget trips
	Strict,        // propagate VM Step_Limit_Exceeded / errors
}

SFNT_Table_Record :: struct {
	tag:    u32,
	offset: u64,
	length: u64,
	data:   []byte,
}

SFNT_CMap_Subtable :: struct {
	platform_id: u16,
	encoding_id: u16,
	format:      u16,
	offset:      u64,
}

SFNT_Font :: struct {
	raw:              []byte,
	sfnt_version:     u32,
	is_cff_opentype:  bool,
	tables:           [dynamic]SFNT_Table_Record,

	// Parsed metrics & core slices
	units_per_em:     u16,
	index_to_loc_fmt: i16,
	num_glyphs:       u16,
	num_h_metrics:    u16,
	max_stack:        u16,
	max_storage:      u16,
	max_twilight:     u16,
	max_fdefs:        u16,
	ascent:           i16,
	descent:          i16,
	line_gap:         i16,
	bbox:             common.Rect,
	italic_angle:     f64,
	is_fixed_pitch:   bool,

	hmtx_data:        []byte,
	loca_data:        []byte,
	glyf_data:        []byte,
	cmap_data:        []byte,
	post_data:        []byte,
	fpgm_data:        []byte,
	prep_data:        []byte,
	cvt_data:         []byte,
	cff_data:         []byte,
	colr_data:        []byte,
	cpal_data:        []byte,
	sbix_data:        []byte,
	cbdt_data:        []byte,
	cblc_data:        []byte,

	cmaps:            [dynamic]SFNT_CMap_Subtable,
	post_names:       [dynamic]string,
	vm:               TT_VM,
	has_vm:           bool,
}

// Checks if `data` is a TrueType Collection (`ttcf`) and returns the number of faces.
@(require_results)
sfnt_ttc_count :: proc "contextless" (data: []byte) -> (count: u32, is_ttc: bool) {
	if len(data) < 12 {
		return 0, false
	}
	tag, err := read_u32be(data, 0)
	if err != .None || tag != make_tag('t', 't', 'c', 'f') {
		return 0, false
	}
	num_fonts, nerr := read_u32be(data, 8)
	if nerr != .None {
		return 0, true
	}
	return num_fonts, true
}

// Parses either a standalone SFNT font (`face_index == 0`) or face `face_index` of a `.ttc` collection.
sfnt_parse_face :: proc(data: []byte, face_index: u32 = 0, init_vm := true, allocator := context.allocator) -> (font: SFNT_Font, err: Font_Error) {
	if num_fonts, is_ttc := sfnt_ttc_count(data); is_ttc {
		if num_fonts == 0 {
			return {}, .Corrupt_Header
		}
		if face_index >= num_fonts {
			return {}, .Invalid_Argument
		}
		tbl_bytes, mul_ok := common.checked_mul(u64(num_fonts), u64(4))
		if !mul_ok {
			return {}, .Offset_Overflow
		}
		dir_end, add_ok := common.checked_add(u64(12), tbl_bytes)
		if !add_ok || dir_end > u64(len(data)) {
			return {}, .Truncated_Data
		}
		face_off := u64(read_u32be(data, 12 + u64(face_index) * 4) or_return)
		return _sfnt_parse_at(data, face_off, init_vm, allocator)
	}
	if face_index != 0 {
		return {}, .Invalid_Argument
	}
	return _sfnt_parse_at(data, 0, init_vm, allocator)
}

sfnt_parse :: proc(data: []byte, init_vm := true, allocator := context.allocator) -> (font: SFNT_Font, err: Font_Error) {
	return _sfnt_parse_at(data, 0, init_vm, allocator)
}

@(private="file")
_sfnt_parse_at :: proc(data: []byte, header_off: u64, init_vm := true, allocator := context.allocator) -> (font: SFNT_Font, err: Font_Error) {
	hdr_end, h_ok := common.checked_add(header_off, u64(12))
	if !h_ok || hdr_end > u64(len(data)) {
		return {}, .Truncated_Data
	}

	ver := read_u32be(data, header_off) or_return
	// 0x00010000 (TrueType), 'true', 'typ1', 'OTTO' (OpenType CFF)
	is_tto := ver == 0x00010000 || ver == make_tag('t', 'r', 'u', 'e') || ver == make_tag('t', 'y', 'p', '1')
	is_otto := ver == make_tag('O', 'T', 'T', 'O')
	if !is_tto && !is_otto {
		return {}, .Corrupt_Header
	}

	num_tables := read_u16be(data, header_off + 4) or_return
	if num_tables == 0 || int(num_tables) > MAX_SFNT_TABLES {
		return {}, .Corrupt_Header
	}
	dir_bytes, mul_ok := common.checked_mul(u64(num_tables), u64(16))
	if !mul_ok {
		return {}, .Offset_Overflow
	}
	dir_end, add_ok := common.checked_add(hdr_end, dir_bytes)
	if !add_ok || dir_end > u64(len(data)) {
		return {}, .Truncated_Data
	}

	font = SFNT_Font{
		raw             = data,
		sfnt_version    = ver,
		is_cff_opentype = is_otto,
		tables          = make([dynamic]SFNT_Table_Record, 0, int(num_tables), allocator),
		cmaps           = make([dynamic]SFNT_CMap_Subtable, allocator),
		post_names      = make([dynamic]string, allocator),
	}
	defer if err != .None {
		sfnt_destroy(&font)
	}

	for i in 0..<u64(num_tables) {
		rec_off := hdr_end + i * 16
		tag    := read_u32be(data, rec_off) or_return
		t_off  := u64(read_u32be(data, rec_off + 8) or_return)
		t_len  := u64(read_u32be(data, rec_off + 12) or_return)
		slice  := subslice_u64(data, t_off, t_len) or_return
		_, _ = append(&font.tables, SFNT_Table_Record{
			tag    = tag,
			offset = t_off,
			length = t_len,
			data   = slice,
		})
	}

	head := _find_table(&font, make_tag('h', 'e', 'a', 'd'))
	if len(head) < 54 {
		return font, .Missing_Required_Table
	}
	font.units_per_em = read_u16be(head, 18) or_return
	if font.units_per_em < 16 || font.units_per_em > 16384 {
		return font, .Corrupt_Header
	}
	x_min := read_i16be(head, 36) or_return
	y_min := read_i16be(head, 38) or_return
	x_max := read_i16be(head, 40) or_return
	y_max := read_i16be(head, 42) or_return
	font.bbox = common.rect_normalize(common.Rect{f64(x_min), f64(y_min), f64(x_max), f64(y_max)})
	font.index_to_loc_fmt = read_i16be(head, 50) or_return

	maxp := _find_table(&font, make_tag('m', 'a', 'x', 'p'))
	if len(maxp) < 6 {
		return font, .Missing_Required_Table
	}
	font.num_glyphs = read_u16be(maxp, 4) or_return
	if len(maxp) >= 32 {
		font.max_twilight, _ = read_u16be(maxp, 16)
		font.max_storage, _  = read_u16be(maxp, 18)
		font.max_fdefs, _    = read_u16be(maxp, 20)
		font.max_stack, _    = read_u16be(maxp, 24)
	}

	if hhea := _find_table(&font, make_tag('h', 'h', 'e', 'a')); len(hhea) >= 36 {
		font.ascent, _        = read_i16be(hhea, 4)
		font.descent, _       = read_i16be(hhea, 6)
		font.line_gap, _      = read_i16be(hhea, 8)
		font.num_h_metrics, _ = read_u16be(hhea, 34)
	}

	if os2 := _find_table(&font, make_tag('O', 'S', '/', '2')); len(os2) >= 78 {
		typo_asc, _ := read_i16be(os2, 68)
		typo_dsc, _ := read_i16be(os2, 70)
		if font.ascent == 0 && font.descent == 0 {
			font.ascent = typo_asc
			font.descent = typo_dsc
		}
	}

	font.hmtx_data = _find_table(&font, make_tag('h', 'm', 't', 'x'))
	font.loca_data = _find_table(&font, make_tag('l', 'o', 'c', 'a'))
	font.glyf_data = _find_table(&font, make_tag('g', 'l', 'y', 'f'))
	font.cmap_data = _find_table(&font, make_tag('c', 'm', 'a', 'p'))
	font.post_data = _find_table(&font, make_tag('p', 'o', 's', 't'))
	font.fpgm_data = _find_table(&font, make_tag('f', 'p', 'g', 'm'))
	font.prep_data = _find_table(&font, make_tag('p', 'r', 'e', 'p'))
	font.cvt_data  = _find_table(&font, make_tag('c', 'v', 't', ' '))
	font.cff_data  = _find_table(&font, make_tag('C', 'F', 'F', ' '))
	font.colr_data = _find_table(&font, make_tag('C', 'O', 'L', 'R'))
	font.cpal_data = _find_table(&font, make_tag('C', 'P', 'A', 'L'))
	font.sbix_data = _find_table(&font, make_tag('s', 'b', 'i', 'x'))
	font.cbdt_data = _find_table(&font, make_tag('C', 'B', 'D', 'T'))
	font.cblc_data = _find_table(&font, make_tag('C', 'B', 'L', 'C'))

	has_color_bitmap := font.sbix_data != nil || (font.cbdt_data != nil && font.cblc_data != nil)
	if !is_otto && !has_color_bitmap && (font.loca_data == nil || font.glyf_data == nil) {
		return font, .Missing_Required_Table
	}

	if len(font.cmap_data) >= 4 {
		_parse_cmap_directory(&font) or_return
	}
	if len(font.post_data) >= 32 {
		_parse_post_table(&font)
	}

	if init_vm && !is_otto && font.glyf_data != nil {
		vm_err := tt_vm_init(
			&font.vm,
			font.units_per_em,
			font.max_stack,
			font.max_storage,
			font.max_twilight,
			font.max_fdefs,
			font.fpgm_data,
			font.prep_data,
			font.cvt_data,
			allocator,
		)
		font.has_vm = true
		// Keep font valid even if hostile fpgm exceeded VM budget; hinting_disabled is latched.
		_ = vm_err
	}

	return font, .None
}

sfnt_destroy :: proc(font: ^SFNT_Font) {
	if font == nil {
		return
	}
	delete(font.tables)
	delete(font.cmaps)
	delete(font.post_names)
	if font.has_vm {
		tt_vm_destroy(&font.vm)
	}
	font^ = {}
}

// Returns raw bytes of an SFNT table (e.g. `name`, `OS/2`, `vhea`, `vmtx`, `CFF `), or nil.
@(require_results)
sfnt_table :: proc "contextless" (font: ^SFNT_Font, tag: u32) -> []byte {
	if font == nil {
		return nil
	}
	return _find_table(font, tag)
}

@(require_results)
sfnt_font_metrics :: proc "contextless" (font: ^SFNT_Font) -> Font_Metrics {
	if font == nil {
		return {}
	}
	return Font_Metrics{
		units_per_em   = font.units_per_em,
		ascent         = font.ascent,
		descent        = font.descent,
		line_gap       = font.line_gap,
		bbox           = font.bbox,
		num_glyphs     = font.num_glyphs,
		is_fixed_pitch = font.is_fixed_pitch,
		italic_angle   = font.italic_angle,
	}
}

@(require_results)
sfnt_glyph_advance_units :: proc "contextless" (font: ^SFNT_Font, gid: u16) -> (adv: u16, lsb: i16) {
	if font == nil || len(font.hmtx_data) == 0 || font.num_h_metrics == 0 {
		return font.units_per_em if font != nil else 1000, 0
	}
	if gid < font.num_h_metrics {
		off := u64(gid) * 4
		if off + 4 <= u64(len(font.hmtx_data)) {
			a, _ := read_u16be(font.hmtx_data, off)
			l, _ := read_i16be(font.hmtx_data, off + 2)
			return a, l
		}
	} else {
		last_off := u64(font.num_h_metrics - 1) * 4
		if last_off + 2 <= u64(len(font.hmtx_data)) {
			a, _ := read_u16be(font.hmtx_data, last_off)
			lsb_idx := u64(gid - font.num_h_metrics)
			lsb_off := u64(font.num_h_metrics) * 4 + lsb_idx * 2
			if lsb_off + 2 <= u64(len(font.hmtx_data)) {
				l, _ := read_i16be(font.hmtx_data, lsb_off)
				return a, l
			}
			return a, 0
		}
	}
	return font.units_per_em, 0
}

// Looks up a glyph ID across cmap subtables matching `(platform_id, encoding_id)`.
// If `encoding_id == 0xFFFF`, matches any encoding for `platform_id`.
@(require_results)
sfnt_cmap_lookup :: proc "contextless" (font: ^SFNT_Font, platform_id, encoding_id: u16, codepoint: u32) -> (gid: u16, found: bool) {
	if font == nil || len(font.cmap_data) == 0 {
		return 0, false
	}
	for sub in font.cmaps {
		if sub.platform_id != platform_id {
			continue
		}
		if encoding_id != 0xFFFF && sub.encoding_id != encoding_id {
			continue
		}
		if g, ok := _lookup_cmap_subtable(font.cmap_data, sub.offset, codepoint); ok {
			return g, true
		}
	}
	return 0, false
}

// Unicode Variation Sequence lookup (cmap format 14). Returns (gid, found).
@(require_results)
sfnt_cmap_lookup_uvs :: proc "contextless" (font: ^SFNT_Font, codepoint, var_selector: u32) -> (gid: u16, found: bool) {
	if font == nil || len(font.cmap_data) == 0 {
		return 0, false
	}
	for sub in font.cmaps {
		if sub.format != 14 {
			continue
		}
		if g, is_default, ok := _lookup_cmap14(font.cmap_data, sub.offset, codepoint, var_selector); ok {
			if is_default {
				return sfnt_cmap_lookup_unicode(font, codepoint)
			}
			return g, true
		}
	}
	return 0, false
}

@(require_results)
sfnt_cmap_lookup_unicode :: proc "contextless" (font: ^SFNT_Font, codepoint: u32) -> (gid: u16, found: bool) {
	// Prefer (3, 10) UCS-4, then (0, *), then (3, 1) BMP.
	if g, ok := sfnt_cmap_lookup(font, 3, 10, codepoint); ok && g != 0 { return g, true }
	if g, ok := sfnt_cmap_lookup(font, 0, 0xFFFF, codepoint); ok && g != 0 { return g, true }
	if g, ok := sfnt_cmap_lookup(font, 3, 1, codepoint); ok && g != 0 { return g, true }
	return 0, false
}

@(require_results)
sfnt_find_glyph_by_post_name :: proc "contextless" (font: ^SFNT_Font, name: string) -> (gid: u16, found: bool) {
	if font == nil || len(name) == 0 {
		return 0, false
	}
	for n, idx in font.post_names {
		if n == name && idx < int(font.num_glyphs) {
			return u16(idx), true
		}
	}
	return 0, false
}

// ISO 32000-1 §9.6.6.4 compliant code -> GID resolution for simple TrueType PDF fonts.
// Never uses `/ToUnicode` for glyph selection (`tounicode_simbolica`), and prefers
// `cmap` over `post` (`post_cambiada`).
@(require_results)
sfnt_resolve_pdf_code :: proc(font: ^SFNT_Font, code: u8, is_symbolic: bool, encoding: ^Encoding_Table) -> u16 {
	if font == nil {
		return 0
	}
	if is_symbolic {
		if g, ok := sfnt_cmap_lookup(font, 3, 0, u32(code)); ok && g != 0 { return g }
		if g, ok := sfnt_cmap_lookup(font, 3, 0, 0xF000 | u32(code)); ok && g != 0 { return g }
		if g, ok := sfnt_cmap_lookup(font, 1, 0, u32(code)); ok && g != 0 { return g }
		return 0
	}

	gname := encoding_glyph_name(encoding, code)
	runes: [4]rune
	rcnt := glyph_name_to_runes(gname, runes[:])
	if rcnt > 0 {
		if g, ok := sfnt_cmap_lookup_unicode(font, u32(runes[0])); ok && g != 0 {
			return g
		}
	}
	if encoding != nil && encoding.kind == .MacRoman {
		if g, ok := sfnt_cmap_lookup(font, 1, 0, u32(code)); ok && g != 0 {
			return g
		}
	}
	if g, ok := sfnt_find_glyph_by_post_name(font, gname); ok {
		return g
	}
	return 0
}

// Extracts an exact f64 contour outline for `gid` in FUnits (or pixel coords if `ppem > 0` and hinting enabled).
// Compound glyphs enforce both depth and cumulative component budgets.
sfnt_extract_glyph_outline :: proc(
	font: ^SFNT_Font,
	gid: u16,
	out: ^Outline,
	ppem: f64 = 0,
	hint_mode: Hint_Mode = .Auto_Fallback,
) -> Font_Error {
	if font == nil || out == nil {
		return .Invalid_Argument
	}
	if gid >= font.num_glyphs {
		return .Invalid_Glyph_Id
	}
	if font.is_cff_opentype {
		return .Unsupported_Format
	}

	outline_clear(out)
	adv, lsb := sfnt_glyph_advance_units(font, gid)
	out.advance_width = f64(adv)
	out.lsb = f64(lsb)

	use_vm := hint_mode != .None && font.has_vm && ppem >= 1.0 && !math.is_nan(ppem) && !math.is_inf(ppem)
	if use_vm {
		prep_err := tt_vm_prepare_size(&font.vm, ppem)
		if prep_err != .None && hint_mode == .Strict {
			return prep_err
		}
		if font.vm.hinting_disabled {
			use_vm = false
		}
	}

	budget := _Glyf_Budget{
		components_remaining = MAX_TOTAL_COMPONENTS,
		vm_budget = TT_VM_Budget{
			steps_remaining      = MAX_VM_STEPS_GLYPH,
			back_jumps_remaining = MAX_VM_BACK_JUMPS,
		},
	}

	visited: [MAX_COMPONENT_DEPTH]u16
	return _extract_glyf_recursive(
		font,
		gid,
		common.mat_identity(),
		out,
		ppem,
		use_vm,
		hint_mode,
		&budget,
		visited[:0],
		0,
	)
}

// -----------------------------------------------------------------------------
// Internal SFNT & `glyf` Extraction Helpers
// -----------------------------------------------------------------------------

@(private="file")
_Glyf_Budget :: struct {
	components_remaining: int,
	vm_budget:            TT_VM_Budget,
}

@(private="file")
_find_table :: proc "contextless" (font: ^SFNT_Font, tag: u32) -> []byte {
	for t in font.tables {
		if t.tag == tag {
			return t.data
		}
	}
	return nil
}

@(private="file")
_glyf_slice_for_gid :: proc "contextless" (font: ^SFNT_Font, gid: u16) -> (slice: []byte, empty: bool, err: Font_Error) {
	if gid >= font.num_glyphs {
		return nil, false, .Invalid_Glyph_Id
	}
	off0, off1: u64
	if font.index_to_loc_fmt == 0 {
		// Short format: 16-bit * 2
		idx_off := u64(gid) * 2
		v0 := read_u16be(font.loca_data, idx_off) or_return
		v1 := read_u16be(font.loca_data, idx_off + 2) or_return
		off0 = u64(v0) * 2
		off1 = u64(v1) * 2
	} else {
		// Long format: 32-bit
		idx_off := u64(gid) * 4
		v0 := read_u32be(font.loca_data, idx_off) or_return
		v1 := read_u32be(font.loca_data, idx_off + 4) or_return
		off0 = u64(v0)
		off1 = u64(v1)
	}
	if off1 < off0 {
		return nil, false, .Offset_Overflow
	}
	if off1 == off0 {
		return nil, true, .None
	}
	sub := subslice_u64(font.glyf_data, off0, off1 - off0) or_return
	return sub, false, .None
}

@(private="file")
_extract_glyf_recursive :: proc(
	font: ^SFNT_Font,
	gid: u16,
	xfm: common.Matrix,
	out: ^Outline,
	ppem: f64,
	use_vm: bool,
	hint_mode: Hint_Mode,
	budget: ^_Glyf_Budget,
	visited: []u16,
	depth: int,
) -> Font_Error {
	if depth >= MAX_COMPONENT_DEPTH {
		return .Cycle_Detected
	}
	for v in visited {
		if v == gid {
			return .Cycle_Detected
		}
	}
	if budget.components_remaining <= 0 {
		return .Step_Limit_Exceeded
	}
	budget.components_remaining -= 1

	var_visited: [MAX_COMPONENT_DEPTH]u16
	copy(var_visited[:], visited)
	var_visited[len(visited)] = gid
	next_visited := var_visited[:len(visited) + 1]

	gdata, is_empty, gerr := _glyf_slice_for_gid(font, gid)
	if gerr != .None {
		return gerr
	}
	if is_empty {
		return .None
	}
	if len(gdata) < 10 {
		return .Truncated_Data
	}

	num_contours := read_i16be(gdata, 0) or_return
	if num_contours == 0 {
		return .None
	}
	if num_contours > 0 {
		return _decode_simple_glyph(font, gdata, int(num_contours), xfm, out, ppem, use_vm, hint_mode, budget)
	}

	// Compound glyph (`num_contours < 0`)
	ARG_1_AND_2_ARE_WORDS :: u16(0x0001)
	ARGS_ARE_XY_VALUES    :: u16(0x0002)
	WE_HAVE_A_SCALE       :: u16(0x0008)
	MORE_COMPONENTS       :: u16(0x0020)
	WE_HAVE_AN_XY_SCALE   :: u16(0x0040)
	WE_HAVE_A_TWO_BY_TWO  :: u16(0x0080)
	WE_HAVE_INSTRUCTIONS  :: u16(0x0100)

	pos := u64(10)
	for {
		flags := read_u16be(gdata, pos) or_return
		comp_gid := read_u16be(gdata, pos + 2) or_return
		pos += 4

		if comp_gid >= font.num_glyphs {
			return .Invalid_Glyph_Id
		}

		dx, dy: f64
		if (flags & ARG_1_AND_2_ARE_WORDS) != 0 {
			a1 := read_i16be(gdata, pos) or_return
			a2 := read_i16be(gdata, pos + 2) or_return
			pos += 4
			if (flags & ARGS_ARE_XY_VALUES) != 0 {
				dx, dy = f64(a1), f64(a2)
			}
		} else {
			a1 := read_i8(gdata, pos) or_return
			a2 := read_i8(gdata, pos + 1) or_return
			pos += 2
			if (flags & ARGS_ARE_XY_VALUES) != 0 {
				dx, dy = f64(a1), f64(a2)
			}
		}

		comp_m := common.mat_identity()
		if (flags & WE_HAVE_A_SCALE) != 0 {
			s := read_f2dot14(gdata, pos) or_return
			pos += 2
			comp_m.a, comp_m.d = s, s
		} else if (flags & WE_HAVE_AN_XY_SCALE) != 0 {
			sx := read_f2dot14(gdata, pos) or_return
			sy := read_f2dot14(gdata, pos + 2) or_return
			pos += 4
			comp_m.a, comp_m.d = sx, sy
		} else if (flags & WE_HAVE_A_TWO_BY_TWO) != 0 {
			comp_m.a = read_f2dot14(gdata, pos) or_return
			comp_m.b = read_f2dot14(gdata, pos + 2) or_return
			comp_m.c = read_f2dot14(gdata, pos + 4) or_return
			comp_m.d = read_f2dot14(gdata, pos + 6) or_return
			pos += 8
		}
		comp_m.e = dx
		comp_m.f = dy

		combined := common.mat_mul(comp_m, xfm)
		_extract_glyf_recursive(
			font,
			comp_gid,
			combined,
			out,
			ppem,
			use_vm,
			hint_mode,
			budget,
			next_visited,
			depth + 1,
		) or_return

		if (flags & MORE_COMPONENTS) == 0 {
			if (flags & WE_HAVE_INSTRUCTIONS) != 0 && pos + 2 <= u64(len(gdata)) {
				ilen := read_u16be(gdata, pos) or_return
				_ = subslice_u64(gdata, pos + 2, u64(ilen)) or_return
			}
			break
		}
	}
	return .None
}

@(private="file")
_decode_simple_glyph :: proc(
	font: ^SFNT_Font,
	gdata: []byte,
	num_contours: int,
	xfm: common.Matrix,
	out: ^Outline,
	ppem: f64,
	use_vm: bool,
	hint_mode: Hint_Mode,
	budget: ^_Glyf_Budget,
) -> Font_Error {
	if num_contours <= 0 || num_contours > MAX_GLYPH_CONTOURS {
		return .Corrupt_Header
	}
	pos := u64(10)
	end_pts := make([]u16, num_contours, context.temp_allocator)
	defer delete(end_pts, context.temp_allocator)

	prev_end := -1
	for i in 0..<num_contours {
		ep := read_u16be(gdata, pos) or_return
		pos += 2
		if int(ep) <= prev_end {
			return .Corrupt_Header
		}
		end_pts[i] = ep
		prev_end = int(ep)
	}
	num_pts := int(end_pts[num_contours - 1]) + 1
	if num_pts <= 0 || num_pts > MAX_GLYPH_POINTS {
		return .Corrupt_Header
	}

	inst_len := read_u16be(gdata, pos) or_return
	pos += 2
	inst_slice := subslice_u64(gdata, pos, u64(inst_len)) or_return
	pos += u64(inst_len)

	flags := make([]u8, num_pts, context.temp_allocator)
	defer delete(flags, context.temp_allocator)

	idx := 0
	for idx < num_pts {
		f := read_u8(gdata, pos) or_return
		pos += 1
		flags[idx] = f
		idx += 1
		if (f & 0x08) != 0 { // Repeat flag
			rep := int(read_u8(gdata, pos) or_return)
			pos += 1
			if idx + rep > num_pts {
				return .Corrupt_Header
			}
			for _ in 0..<rep {
				flags[idx] = f
				idx += 1
			}
		}
	}

	xs := make([]i32, num_pts, context.temp_allocator)
	ys := make([]i32, num_pts, context.temp_allocator)
	defer delete(xs, context.temp_allocator)
	defer delete(ys, context.temp_allocator)

	cur_x := i32(0)
	for i in 0..<num_pts {
		f := flags[i]
		dx := i32(0)
		if (f & 0x02) != 0 {
			b := read_u8(gdata, pos) or_return
			pos += 1
			dx = i32(b) if (f & 0x10) != 0 else -i32(b)
		} else if (f & 0x10) == 0 {
			w := read_i16be(gdata, pos) or_return
			pos += 2
			dx = i32(w)
		}
		cur_x += dx
		xs[i] = cur_x
	}

	cur_y := i32(0)
	for i in 0..<num_pts {
		f := flags[i]
		dy := i32(0)
		if (f & 0x04) != 0 {
			b := read_u8(gdata, pos) or_return
			pos += 1
			dy = i32(b) if (f & 0x20) != 0 else -i32(b)
		} else if (f & 0x20) == 0 {
			w := read_i16be(gdata, pos) or_return
			pos += 2
			dy = i32(w)
		}
		cur_y += dy
		ys[i] = cur_y
	}

	pts := make([]common.Vec2, num_pts, context.temp_allocator)
	defer delete(pts, context.temp_allocator)

	hinted_ok := false
	if use_vm && len(inst_slice) > 0 && ppem > 0 && !math.is_nan(ppem) && !math.is_inf(ppem) {
		scale := (ppem * 64.0) / f64(font.units_per_em)
		if scale > 0 && !math.is_nan(scale) && !math.is_inf(scale) {
			// Append 4 phantom points per TrueType spec.
			vm_pts := make([]TT_Point, num_pts + 4, context.temp_allocator)
			defer delete(vm_pts, context.temp_allocator)
			for i in 0..<num_pts {
				px := i32(math.round(f64(xs[i]) * scale))
				py := i32(math.round(f64(ys[i]) * scale))
				vm_pts[i] = TT_Point{
					x        = px,
					y        = py,
					ox       = px,
					oy       = py,
					on_curve = (flags[i] & 0x01) != 0,
				}
			}
			vm_err := tt_vm_run_glyph(&font.vm, inst_slice, vm_pts, end_pts, &budget.vm_budget)
			if vm_err != .None && hint_mode == .Strict {
				return vm_err
			}
			if vm_err == .None {
				hinted_ok = true
				inv_scale := 1.0 / scale
				for i in 0..<num_pts {
					raw_pt := common.Vec2{f64(vm_pts[i].x) * inv_scale, f64(vm_pts[i].y) * inv_scale}
					pts[i] = common.mat_transform_point(xfm, raw_pt)
					flags[i] = (flags[i] & ~u8(1)) | (u8(1) if vm_pts[i].on_curve else u8(0))
				}
			}
		}
	}

	if !hinted_ok {
		for i in 0..<num_pts {
			pts[i] = common.mat_transform_point(xfm, common.Vec2{f64(xs[i]), f64(ys[i])})
		}
	}

	// Emit TrueType quadratic contours.
	start := 0
	for ep in end_pts {
		end := int(ep)
		count := end - start + 1
		if count < 2 {
			start = end + 1
			continue
		}

		// Find contour start point (handle first point off-curve cleanly).
		p0 := pts[start]
		on0 := (flags[start] & 0x01) != 0
		p_last := pts[end]
		on_last := (flags[end] & 0x01) != 0

		first_on: common.Vec2
		idx_start: int
		if on0 {
			first_on = p0
			idx_start = 1
		} else if on_last {
			first_on = p_last
			idx_start = 0
		} else {
			first_on = common.Vec2{(p_last.x + p0.x) * 0.5, (p_last.y + p0.y) * 0.5}
			idx_start = 0
		}

		outline_move_to(out, first_on) or_return

		has_pending_ctrl := false
		pending_ctrl: common.Vec2

		for step := idx_start; step < count; step += 1 {
			pi := start + step
			cur := pts[pi]
			cur_on := (flags[pi] & 0x01) != 0
			if has_pending_ctrl {
				if cur_on {
					outline_quad_to(out, pending_ctrl, cur) or_return
					has_pending_ctrl = false
				} else {
					mid := common.Vec2{(pending_ctrl.x + cur.x) * 0.5, (pending_ctrl.y + cur.y) * 0.5}
					outline_quad_to(out, pending_ctrl, mid) or_return
					pending_ctrl = cur
				}
			} else {
				if cur_on {
					outline_line_to(out, cur) or_return
				} else {
					pending_ctrl = cur
					has_pending_ctrl = true
				}
			}
		}

		if has_pending_ctrl {
			outline_quad_to(out, pending_ctrl, first_on) or_return
		}
		outline_close(out) or_return
		start = end + 1
	}

	return .None
}

// -----------------------------------------------------------------------------
// `cmap` & `post` Table Parsers
// -----------------------------------------------------------------------------

@(private="file")
_parse_cmap_directory :: proc(font: ^SFNT_Font) -> Font_Error {
	cmap := font.cmap_data
	num_sub := read_u16be(cmap, 2) or_return
	dir_bytes, mul_ok := common.checked_mul(u64(num_sub), u64(8))
	if !mul_ok {
		return .Offset_Overflow
	}
	dir_end, add_ok := common.checked_add(u64(4), dir_bytes)
	if !add_ok || dir_end > u64(len(cmap)) {
		return .Truncated_Data
	}

	for i in 0..<u64(num_sub) {
		rec := u64(4) + i * 8
		pid := read_u16be(cmap, rec) or_return
		eid := read_u16be(cmap, rec + 2) or_return
		off := u64(read_u32be(cmap, rec + 4) or_return)
		if off + 2 > u64(len(cmap)) {
			// Guard against out-of-bounds / wrapped offsets (e.g. `cmap_lejos` 0xFFFFFFFC).
			continue
		}
		fmt := read_u16be(cmap, off) or_return
		_, _ = append(&font.cmaps, SFNT_CMap_Subtable{
			platform_id = pid,
			encoding_id = eid,
			format      = fmt,
			offset      = off,
		})
	}
	return .None
}

@(private="file", require_results)
_lookup_cmap_subtable :: proc "contextless" (cmap: []byte, off: u64, cp: u32) -> (gid: u16, ok: bool) {
	fmt, ferr := read_u16be(cmap, off)
	if ferr != .None {
		return 0, false
	}

	switch fmt {
	case 0:
		if cp > 255 || off + 262 > u64(len(cmap)) {
			return 0, false
		}
		g, gerr := read_u8(cmap, off + 6 + u64(cp))
		return u16(g), gerr == .None

	case 4:
		if cp > 0xFFFF || off + 14 > u64(len(cmap)) {
			return 0, false
		}
		sub_len, err_len := read_u16be(cmap, off + 2)
		seg_x2, err_seg  := read_u16be(cmap, off + 6)
		if err_len != .None || err_seg != .None || seg_x2 == 0 || (seg_x2 & 1) != 0 {
			return 0, false
		}
		if off + u64(sub_len) > u64(len(cmap)) {
			return 0, false
		}
		seg_count := u64(seg_x2) / 2
		end_off := off + 14
		start_off, ok1 := common.checked_add(end_off, seg_x2_u64(seg_count) + 2)
		delta_off, ok2 := common.checked_add(start_off, seg_x2_u64(seg_count))
		range_off, ok3 := common.checked_add(delta_off, seg_x2_u64(seg_count))
		arr_end, ok4   := common.checked_add(range_off, seg_x2_u64(seg_count))
		if !ok1 || !ok2 || !ok3 || !ok4 || arr_end > u64(len(cmap)) {
			return 0, false
		}

		// Binary search segment containing `cp`
		c16 := u16(cp)
		lo := u64(0)
		hi := seg_count - 1
		for lo <= hi {
			mid := lo + (hi - lo) / 2
			end_code, e1 := read_u16be(cmap, end_off + mid * 2)
			if e1 != .None { return 0, false }
			if c16 > end_code {
				lo = mid + 1
			} else {
				start_code, e2 := read_u16be(cmap, start_off + mid * 2)
				if e2 != .None { return 0, false }
				if c16 < start_code {
					if mid == 0 { return 0, false }
					hi = mid - 1
				} else {
					id_delta, e3 := read_i16be(cmap, delta_off + mid * 2)
					id_range, e4 := read_u16be(cmap, range_off + mid * 2)
					if e3 != .None || e4 != .None { return 0, false }
					if id_range == 0 {
						return u16(i32(c16) + i32(id_delta)), true
					}
					glyph_off := range_off + mid * 2 + u64(id_range) + u64(c16 - start_code) * 2
					gval, e5 := read_u16be(cmap, glyph_off)
					if e5 != .None || gval == 0 {
						return 0, false
					}
					return u16(i32(gval) + i32(id_delta)), true
				}
			}
		}
		return 0, false

	case 6:
		if cp > 0xFFFF || off + 10 > u64(len(cmap)) {
			return 0, false
		}
		first_code, e1  := read_u16be(cmap, off + 6)
		entry_count, e2 := read_u16be(cmap, off + 8)
		if e1 != .None || e2 != .None || cp < u32(first_code) {
			return 0, false
		}
		rel := u64(cp - u32(first_code))
		if rel >= u64(entry_count) {
			return 0, false
		}
		gval, e3 := read_u16be(cmap, off + 10 + rel * 2)
		return gval, e3 == .None

	case 12, 13:
		if off + 16 > u64(len(cmap)) {
			return 0, false
		}
		num_groups, e1 := read_u32be(cmap, off + 12)
		if e1 != .None {
			return 0, false
		}
		grp_bytes, m_ok := common.checked_mul(u64(num_groups), u64(12))
		grp_end, a_ok := common.checked_add(off + 16, grp_bytes)
		if !m_ok || !a_ok || grp_end > u64(len(cmap)) {
			// Clamp num_groups safely to available bytes rather than failing whole lookup
			avail := (u64(len(cmap)) - (off + 16)) / 12
			num_groups = u32(min(u64(num_groups), avail))
		}
		if num_groups == 0 {
			return 0, false
		}

		// Binary search groups in u64 (no iteration over group spans -> immune to `cmap12_vuelta`).
		lo := u64(0)
		hi := u64(num_groups) - 1
		for lo <= hi {
			mid := lo + (hi - lo) / 2
			goff := off + 16 + mid * 12
			sc, e2 := read_u32be(cmap, goff)
			ec, e3 := read_u32be(cmap, goff + 4)
			sg, e4 := read_u32be(cmap, goff + 8)
			if e2 != .None || e3 != .None || e4 != .None || ec < sc {
				return 0, false
			}
			if cp < sc {
				if mid == 0 { return 0, false }
				hi = mid - 1
			} else if cp > ec {
				lo = mid + 1
			} else {
				if fmt == 13 {
					return u16(sg), sg <= u32(max(u16))
				}
				gid_u64 := u64(sg) + u64(cp - sc)
				if gid_u64 > u64(max(u16)) {
					return 0, false
				}
				return u16(gid_u64), true
			}
		}
		return 0, false
	}

	return 0, false
}

@(private="file", require_results)
_lookup_cmap14 :: proc "contextless" (cmap: []byte, off: u64, cp, vs: u32) -> (gid: u16, is_default: bool, ok: bool) {
	if off + 10 > u64(len(cmap)) {
		return 0, false, false
	}
	num_recs, e1 := read_u32be(cmap, off + 6)
	if e1 != .None {
		return 0, false, false
	}
	max_recs := (u64(len(cmap)) - (off + 10)) / 11
	recs := min(u64(num_recs), max_recs)
	if recs == 0 {
		return 0, false, false
	}

	lo := u64(0)
	hi := recs - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		roff := off + 10 + mid * 11
		var_sel, e2 := read_u24be(cmap, roff)
		if e2 != .None { return 0, false, false }
		if vs < var_sel {
			if mid == 0 { return 0, false, false }
			hi = mid - 1
		} else if vs > var_sel {
			lo = mid + 1
		} else {
			def_off, e3 := read_u32be(cmap, roff + 3)
			non_off, e4 := read_u32be(cmap, roff + 7)
			if e3 != .None || e4 != .None { return 0, false, false }

			if def_off != 0 && off + u64(def_off) + 4 <= u64(len(cmap)) {
				d_base := off + u64(def_off)
				cnt, e5 := read_u32be(cmap, d_base)
				if e5 == .None {
					max_r := min(u64(cnt), (u64(len(cmap)) - (d_base + 4)) / 4)
					for r in 0..<max_r {
						u_start, _ := read_u24be(cmap, d_base + 4 + r * 4)
						add_cnt, _ := read_u8(cmap, d_base + 4 + r * 4 + 3)
						if cp >= u_start && cp <= u_start + u32(add_cnt) {
							return 0, true, true
						}
					}
				}
			}

			if non_off != 0 && off + u64(non_off) + 4 <= u64(len(cmap)) {
				n_base := off + u64(non_off)
				cnt, e6 := read_u32be(cmap, n_base)
				if e6 == .None {
					max_m := min(u64(cnt), (u64(len(cmap)) - (n_base + 4)) / 5)
					for m in 0..<max_m {
						uv, _ := read_u24be(cmap, n_base + 4 + m * 5)
						if uv == cp {
							g, _ := read_u16be(cmap, n_base + 4 + m * 5 + 3)
							return g, false, true
						}
					}
				}
			}
			return 0, false, false
		}
	}
	return 0, false, false
}

@(private="file")
seg_x2_u64 :: #force_inline proc "contextless" (seg_count: u64) -> u64 {
	return seg_count * 2
}

@(private="file")
_parse_post_table :: proc(font: ^SFNT_Font) {
	post := font.post_data
	if len(post) < 32 {
		return
	}
	ver, _ := read_u32be(post, 0)
	if angle, ok := read_fixed16_16(post, 4); ok == .None {
		font.italic_angle = angle
	}
	if fp, ok := read_u32be(post, 12); ok == .None {
		font.is_fixed_pitch = fp != 0
	}

	if ver == 0x00010000 {
		for s in MAC_GLYPH_ORDER {
			_, _ = append(&font.post_names, s)
		}
		return
	}
	if ver != 0x00020000 || len(post) < 34 {
		return
	}
	num_g, e1 := read_u16be(post, 32)
	if e1 != .None {
		return
	}
	idx_bytes := u64(num_g) * 2
	names_start, add_ok := common.checked_add(u64(34), idx_bytes)
	if !add_ok || names_start > u64(len(post)) {
		return
	}

	// Collect Pascal strings in post name pool
	extra_names := make([dynamic]string, 0, 64, context.temp_allocator)
	defer delete(extra_names)
	p := names_start
	for p < u64(len(post)) {
		slen := u64(post[uint(p)])
		p += 1
		if p + slen > u64(len(post)) {
			break
		}
		_, _ = append(&extra_names, string(post[uint(p):uint(p + slen)]))
		p += slen
	}

	for i in 0..<u64(num_g) {
		nidx, e2 := read_u16be(post, 34 + i * 2)
		if e2 != .None {
			break
		}
		if int(nidx) < len(MAC_GLYPH_ORDER) {
			_, _ = append(&font.post_names, MAC_GLYPH_ORDER[nidx])
		} else {
			ex := int(nidx) - len(MAC_GLYPH_ORDER)
			if ex >= 0 && ex < len(extra_names) {
				_, _ = append(&font.post_names, extra_names[ex])
			} else {
				_, _ = append(&font.post_names, ".notdef")
			}
		}
	}
}

@(private="file")
MAC_GLYPH_ORDER := [258]string{
	".notdef", ".null", "nonmarkingreturn", "space", "exclam", "quotedbl", "numbersign", "dollar",
	"percent", "ampersand", "quotesingle", "parenleft", "parenright", "asterisk", "plus", "comma",
	"hyphen", "period", "slash", "zero", "one", "two", "three", "four",
	"five", "six", "seven", "eight", "nine", "colon", "semicolon", "less",
	"equal", "greater", "question", "at", "A", "B", "C", "D",
	"E", "F", "G", "H", "I", "J", "K", "L",
	"M", "N", "O", "P", "Q", "R", "S", "T",
	"U", "V", "W", "X", "Y", "Z", "bracketleft", "backslash",
	"bracketright", "asciicircum", "underscore", "grave", "a", "b", "c", "d",
	"e", "f", "g", "h", "i", "j", "k", "l",
	"m", "n", "o", "p", "q", "r", "s", "t",
	"u", "v", "w", "x", "y", "z", "braceleft", "bar",
	"braceright", "asciitilde", "Adieresis", "Aring", "Ccedilla", "Eacute", "Ntilde", "Odieresis",
	"Udieresis", "aacute", "agrave", "acircumflex", "adieresis", "atilde", "aring", "ccedilla",
	"eacute", "egrave", "ecircumflex", "edieresis", "iacute", "igrave", "icircumflex", "idieresis",
	"ntilde", "oacute", "ograve", "ocircumflex", "odieresis", "otilde", "uacute", "ugrave",
	"ucircumflex", "udieresis", "dagger", "degree", "cent", "sterling", "section", "bullet",
	"paragraph", "germandbls", "registered", "copyright", "trademark", "acute", "dieresis", "notequal",
	"AE", "Oslash", "infinity", "plusminus", "lessequal", "greaterequal", "yen", "mu",
	"partialdiff", "summation", "product", "pi", "integral", "ordfeminine", "ordmasculine", "Omega",
	"ae", "oslash", "questiondown", "exclamdown", "logicalnot", "radical", "florin", "approxequal",
	"Delta", "guillemotleft", "guillemotright", "ellipsis", "nonbreakingspace", "Agrave", "Atilde", "Otilde",
	"OE", "oe", "endash", "emdash", "quotedblleft", "quotedblright", "quoteleft", "quoteright",
	"divide", "lozenge", "ydieresis", "Ydieresis", "fraction", "currency", "guilsinglleft", "guilsinglright",
	"fi", "fl", "daggerdbl", "periodcentered", "quotesinglbase", "quotedblbase", "perthousand", "Acircumflex",
	"Ecircumflex", "Aacute", "Edieresis", "Egrave", "Iacute", "Icircumflex", "Idieresis", "Igrave",
	"Oacute", "Ocircumflex", "apple", "Ograve", "Uacute", "Ucircumflex", "Ugrave", "dotlessi",
	"circumflex", "tilde", "macron", "breve", "dotaccent", "ring", "cedilla", "hungarumlaut",
	"ogonek", "caron", "Lslash", "lslash", "Scaron", "scaron", "Zcaron", "zcaron",
	"brokenbar", "Eth", "eth", "Yacute", "yacute", "Thorn", "thorn", "minus",
	"multiply", "onesuperior", "twosuperior", "threesuperior", "onehalf", "onequarter", "threequarters", "franc",
	"Gbreve", "gbreve", "Idotaccent", "Scedilla", "scedilla", "Cacute", "cacute", "Ccaron",
	"ccaron", "dcroat",
}
