package haydee_font

import "core:math"
import "core:strconv"
import "core:strings"
import common "../common"

// CFF (Type1C / OpenType CFF) parser & Type 2 charstring interpreter (ADR-008).
// Guards against corrupt/out-of-order INDEX offsets (cff_indice_desordenado),
// empty-stack operators (cff_sin_operandos), subroutine call bombs (subrs_ramas),
// and recursive `seac` cycles (seac_ciclo).

MAX_CFF_DICT_STACK :: 48
MAX_T2_STACK       :: 48
MAX_T2_SUBR_DEPTH  :: 10
MAX_T2_OPS         :: 65_536
MAX_CFF_SEAC_DEPTH :: 4

CFF_Index :: struct {
	raw:           []byte,
	count:         u16,
	off_size:      u8,
	offsets_start: u64,
	data_base:     u64,
	end_offset:    u64,
}

CFF_FD :: struct {
	private_slice:  []byte,
	local_subrs:     CFF_Index,
	default_width:   f64,
	nominal_width:   f64,
	font_matrix:     common.Matrix,
	has_font_matrix: bool,
}

CFF_Font :: struct {
	raw:            []byte,
	font_name:      string,
	font_matrix:    common.Matrix,
	font_bbox:      common.Rect,
	is_cid:         bool,

	strings:        CFF_Index,
	global_subrs:   CFF_Index,
	charstrings:    CFF_Index,
	local_subrs:    CFF_Index,

	default_width:  f64,
	nominal_width:  f64,

	// GID -> SID/CID (0 = .notdef)
	charset_sids:   [dynamic]u16,
	// Byte code 0..255 -> GID
	encoding_gids:  [256]u16,

	// O(1) lookup indices built during cff_parse
	name_to_gid:    map[string]u16,
	cid_to_gid:     map[u16]u16,

	// CID-keyed CFF support
	fd_array:       [dynamic]CFF_FD,
	fd_select_data: []byte,
	fd_select_fmt:  u8,
	has_fd_select:  bool,
}

cff_parse :: proc(data: []byte, allocator := context.allocator) -> (font: CFF_Font, err: Font_Error) {
	if len(data) < 4 {
		return {}, .Truncated_Data
	}
	major := data[0]
	hdr_size := u64(data[2])
	if major != 1 || hdr_size < 4 || hdr_size > u64(len(data)) {
		return {}, .Corrupt_Header
	}

	font = CFF_Font{
		raw          = data,
		font_matrix  = common.Matrix{0.001, 0, 0, 0.001, 0, 0},
		font_bbox    = common.RECT_EMPTY,
		charset_sids = make([dynamic]u16, allocator),
		name_to_gid  = make(map[string]u16, 64, allocator),
		cid_to_gid   = make(map[u16]u16, 64, allocator),
		fd_array     = make([dynamic]CFF_FD, allocator),
	}
	defer if err != .None {
		cff_destroy(&font)
	}

	name_idx := _cff_parse_index(data, hdr_size) or_return
	if name_idx.count == 0 {
		return font, .Corrupt_Header
	}
	if name_bytes, ok := _cff_index_item(&name_idx, 0); ok {
		font.font_name = string(name_bytes)
	}

	top_idx := _cff_parse_index(data, name_idx.end_offset) or_return
	if top_idx.count == 0 {
		return font, .Corrupt_Header
	}
	top_dict_bytes, top_ok := _cff_index_item(&top_idx, 0)
	if !top_ok {
		return font, .Corrupt_Header
	}

	font.strings = _cff_parse_index(data, top_idx.end_offset) or_return
	font.global_subrs = _cff_parse_index(data, font.strings.end_offset) or_return

	td := _cff_parse_dict(top_dict_bytes) or_return
	font.font_matrix = td.font_matrix
	font.font_bbox = td.font_bbox
	font.is_cid = td.is_cid

	if td.charstrings_off <= 0 || td.charstrings_off >= i64(len(data)) {
		return font, .Missing_Required_Table
	}
	font.charstrings = _cff_parse_index(data, u64(td.charstrings_off)) or_return

	num_glyphs := int(font.charstrings.count)
	if num_glyphs == 0 {
		return font, .Corrupt_Header
	}

	_cff_parse_charset(&font, td.charset_off, num_glyphs) or_return
	_cff_build_lookup_maps(&font)
	if !font.is_cid {
		_cff_parse_encoding(&font, td.encoding_off) or_return
	}

	if td.private_size > 0 && td.private_off > 0 {
		priv_slice := subslice_u64(data, u64(td.private_off), u64(td.private_size)) or_return
		pd := _cff_parse_dict(priv_slice) or_return
		font.default_width = pd.default_width
		font.nominal_width = pd.nominal_width
		if pd.subrs_off > 0 {
			sub_abs, add_ok := common.checked_add(u64(td.private_off), u64(pd.subrs_off))
			if !add_ok || sub_abs >= u64(len(data)) {
				return font, .Offset_Overflow
			}
			font.local_subrs = _cff_parse_index(data, sub_abs) or_return
		}
	}

	if font.is_cid && td.fd_array_off > 0 {
		if u64(td.fd_array_off) >= u64(len(data)) {
			return font, .Offset_Overflow
		}
		fda := _cff_parse_index(data, u64(td.fd_array_off)) or_return
		for i in 0..<fda.count {
			fd_bytes, ok := _cff_index_item(&fda, i)
			if !ok { continue }
			fdict := _cff_parse_dict(fd_bytes) or_return
			entry := CFF_FD{
				font_matrix     = fdict.font_matrix,
				has_font_matrix = fdict.has_font_matrix,
			}
			if fdict.private_size > 0 && fdict.private_off > 0 {
				ps := subslice_u64(data, u64(fdict.private_off), u64(fdict.private_size)) or_return
				p_parsed := _cff_parse_dict(ps) or_return
				entry.private_slice = ps
				entry.default_width = p_parsed.default_width
				entry.nominal_width = p_parsed.nominal_width
				if p_parsed.subrs_off > 0 {
					sub_abs, add_ok := common.checked_add(u64(fdict.private_off), u64(p_parsed.subrs_off))
					if !add_ok || sub_abs >= u64(len(data)) {
						return font, .Offset_Overflow
					}
					entry.local_subrs = _cff_parse_index(data, sub_abs) or_return
				}
			}
			_, _ = append(&font.fd_array, entry)
		}
		if td.fd_select_off > 0 {
			if u64(td.fd_select_off) >= u64(len(data)) {
				return font, .Offset_Overflow
			}
			font.fd_select_data = data[uint(td.fd_select_off):]
			if len(font.fd_select_data) >= 1 {
				font.fd_select_fmt = font.fd_select_data[0]
				font.has_fd_select = true
			}
		}
	}

	return font, .None
}

cff_destroy :: proc(font: ^CFF_Font) {
	if font == nil {
		return
	}
	delete(font.charset_sids)
	delete(font.name_to_gid)
	delete(font.cid_to_gid)
	delete(font.fd_array)
	font^ = {}
}

@(require_results)
cff_glyph_count :: proc "contextless" (font: ^CFF_Font) -> u16 {
	return font.charstrings.count if font != nil else 0
}

@(require_results)
cff_sid_string :: proc "contextless" (font: ^CFF_Font, sid: u16) -> string {
	if int(sid) < len(CFF_STANDARD_STRINGS) {
		return CFF_STANDARD_STRINGS[sid]
	}
	if font == nil {
		return ".notdef"
	}
	idx := int(sid) - len(CFF_STANDARD_STRINGS)
	if idx < 0 || idx >= int(font.strings.count) {
		return ".notdef"
	}
	if item, ok := _cff_index_item(&font.strings, u16(idx)); ok {
		return string(item)
	}
	return ".notdef"
}

@(require_results)
cff_find_gid_by_name :: proc "contextless" (font: ^CFF_Font, name: string) -> (gid: u16, found: bool) {
	if font == nil || len(name) == 0 || font.is_cid {
		return 0, false
	}
	g, ok := font.name_to_gid[name]
	return g, ok
}

@(require_results)
cff_find_gid_by_cid :: proc "contextless" (font: ^CFF_Font, cid: u16) -> (gid: u16, found: bool) {
	if font == nil || !font.is_cid {
		return 0, false
	}
	g, ok := font.cid_to_gid[cid]
	return g, ok
}

@(require_results)
cff_resolve_pdf_code :: proc "contextless" (font: ^CFF_Font, code: u8, encoding: ^Encoding_Table) -> u16 {
	if font == nil {
		return 0
	}
	if encoding != nil {
		name := encoding_glyph_name(encoding, code)
		if g, ok := cff_find_gid_by_name(font, name); ok {
			return g
		}
	}
	g := font.encoding_gids[code]
	if g < font.charstrings.count {
		return g
	}
	return 0
}

// Extracts an outline for CFF glyph `gid` in design units (typically 1000 UPM via FontMatrix).
cff_extract_glyph_outline :: proc(font: ^CFF_Font, gid: u16, out: ^Outline) -> Font_Error {
	if font == nil || out == nil {
		return .Invalid_Argument
	}
	if gid >= font.charstrings.count {
		return .Invalid_Glyph_Id
	}

	outline_clear(out)
	state := _T2_State{
		font          = font,
		out           = out,
		ops_remaining = MAX_T2_OPS,
	}
	visited: [MAX_CFF_SEAC_DEPTH]u16
	_t2_exec_glyph(&state, gid, common.Vec2{0, 0}, true, visited[:0], 0) or_return
	return .None
}

// -----------------------------------------------------------------------------
// INDEX & DICT Parsers
// -----------------------------------------------------------------------------

// Validates every offset monotonically in O(count) so corrupt/out-of-order INDEX
// entries (e.g. `cff_indice_desordenado`) are rejected immediately.
@(private="file", require_results)
_cff_parse_index :: proc(data: []byte, start_off: u64) -> (idx: CFF_Index, err: Font_Error) {
	if start_off + 2 > u64(len(data)) {
		return {}, .Truncated_Data
	}
	count := read_u16be(data, start_off) or_return
	if count == 0 {
		return CFF_Index{raw = data, count = 0, end_offset = start_off + 2}, .None
	}
	off_size := read_u8(data, start_off + 2) or_return
	if off_size < 1 || off_size > 4 {
		return {}, .Invalid_Index
	}

	offsets_start := start_off + 3
	n_offsets := u64(count) + 1
	off_bytes, mul_ok := common.checked_mul(n_offsets, u64(off_size))
	if !mul_ok {
		return {}, .Offset_Overflow
	}
	data_base, add_ok := common.checked_add(offsets_start, off_bytes)
	if !add_ok || data_base > u64(len(data)) {
		return {}, .Truncated_Data
	}

	prev_off := read_offset_n(data, offsets_start, off_size) or_return
	if prev_off != 1 {
		return {}, .Invalid_Index
	}
	for i in u64(1)..=u64(count) {
		cur_off := read_offset_n(data, offsets_start + i * u64(off_size), off_size) or_return
		if cur_off < prev_off {
			return {}, .Invalid_Index
		}
		// 1-based relative to data_base - 1
		item_rel_end := cur_off - 1
		item_abs_end, e_ok := common.checked_add(data_base, item_rel_end)
		if !e_ok || item_abs_end > u64(len(data)) {
			return {}, .Offset_Overflow
		}
		prev_off = cur_off
	}

	final_end := data_base + (prev_off - 1)
	return CFF_Index{
		raw           = data,
		count         = count,
		off_size      = off_size,
		offsets_start = offsets_start,
		data_base     = data_base,
		end_offset    = final_end,
	}, .None
}

@(private="file", require_results)
_cff_index_item :: proc "contextless" (idx: ^CFF_Index, item_i: u16) -> (slice: []byte, ok: bool) {
	if idx == nil || item_i >= idx.count {
		return nil, false
	}
	o_off := idx.offsets_start + u64(item_i) * u64(idx.off_size)
	o0, e0 := read_offset_n(idx.raw, o_off, idx.off_size)
	o1, e1 := read_offset_n(idx.raw, o_off + u64(idx.off_size), idx.off_size)
	if e0 != .None || e1 != .None || o0 < 1 || o1 < o0 {
		return nil, false
	}
	start := idx.data_base + (o0 - 1)
	length := o1 - o0
	sub, serr := subslice_u64(idx.raw, start, length)
	if serr != .None {
		return nil, false
	}
	return sub, true
}

@(private="file")
_CFF_Dict_Vals :: struct {
	font_matrix:     common.Matrix,
	has_font_matrix: bool,
	font_bbox:       common.Rect,
	charset_off:     i64,
	encoding_off:    i64,
	charstrings_off: i64,
	private_size:    i64,
	private_off:     i64,
	subrs_off:       i64,
	fd_array_off:    i64,
	fd_select_off:   i64,
	default_width:   f64,
	nominal_width:   f64,
	is_cid:          bool,
}

@(private="file", require_results)
_cff_parse_dict :: proc(data: []byte) -> (vals: _CFF_Dict_Vals, err: Font_Error) {
	vals = _CFF_Dict_Vals{
		font_matrix = common.Matrix{0.001, 0, 0, 0.001, 0, 0},
		font_bbox   = common.RECT_EMPTY,
	}

	stack: [MAX_CFF_DICT_STACK]f64
	sp := 0
	pos := 0

	for pos < len(data) {
		b0 := data[pos]
		if b0 >= 32 && b0 <= 246 {
			if sp >= MAX_CFF_DICT_STACK { return vals, .Stack_Overflow }
			stack[sp] = f64(i32(b0) - 139)
			sp += 1
			pos += 1
		} else if b0 >= 247 && b0 <= 250 {
			if pos + 1 >= len(data) { return vals, .Truncated_Data }
			if sp >= MAX_CFF_DICT_STACK { return vals, .Stack_Overflow }
			b1 := i32(data[pos + 1])
			stack[sp] = f64((i32(b0) - 247) * 256 + b1 + 108)
			sp += 1
			pos += 2
		} else if b0 >= 251 && b0 <= 254 {
			if pos + 1 >= len(data) { return vals, .Truncated_Data }
			if sp >= MAX_CFF_DICT_STACK { return vals, .Stack_Overflow }
			b1 := i32(data[pos + 1])
			stack[sp] = f64(-(i32(b0) - 251) * 256 - b1 - 108)
			sp += 1
			pos += 2
		} else if b0 == 28 {
			if pos + 2 >= len(data) { return vals, .Truncated_Data }
			if sp >= MAX_CFF_DICT_STACK { return vals, .Stack_Overflow }
			v := i16((u16(data[pos + 1]) << 8) | u16(data[pos + 2]))
			stack[sp] = f64(v)
			sp += 1
			pos += 3
		} else if b0 == 29 {
			if pos + 4 >= len(data) { return vals, .Truncated_Data }
			if sp >= MAX_CFF_DICT_STACK { return vals, .Stack_Overflow }
			v := i32((u32(data[pos + 1]) << 24) | (u32(data[pos + 2]) << 16) | (u32(data[pos + 3]) << 8) | u32(data[pos + 4]))
			stack[sp] = f64(v)
			sp += 1
			pos += 5
		} else if b0 == 30 {
			if sp >= MAX_CFF_DICT_STACK { return vals, .Stack_Overflow }
			fval, next_pos := _cff_parse_real(data, pos + 1) or_return
			stack[sp] = fval
			sp += 1
			pos = next_pos
		} else if b0 <= 21 {
			op := u16(b0)
			pos += 1
			if b0 == 12 {
				if pos >= len(data) { return vals, .Truncated_Data }
				op = 0x0C00 | u16(data[pos])
				pos += 1
			}
			switch op {
			case 5: // FontBBox
				if sp >= 4 {
					vals.font_bbox = common.rect_normalize(common.Rect{stack[0], stack[1], stack[2], stack[3]})
				}
			case 0x0C07: // FontMatrix
				if sp >= 6 {
					vals.font_matrix = common.Matrix{stack[0], stack[1], stack[2], stack[3], stack[4], stack[5]}
					vals.has_font_matrix = true
				}
			case 15: // charset
				if sp >= 1 { vals.charset_off = i64(stack[sp - 1]) }
			case 16: // Encoding
				if sp >= 1 { vals.encoding_off = i64(stack[sp - 1]) }
			case 17: // CharStrings
				if sp >= 1 { vals.charstrings_off = i64(stack[sp - 1]) }
			case 18: // Private [size offset]
				if sp >= 2 {
					vals.private_size = i64(stack[sp - 2])
					vals.private_off  = i64(stack[sp - 1])
				}
			case 19: // Subrs (local, relative to Private)
				if sp >= 1 { vals.subrs_off = i64(stack[sp - 1]) }
			case 20: // defaultWidthX
				if sp >= 1 { vals.default_width = stack[sp - 1] }
			case 21: // nominalWidthX
				if sp >= 1 { vals.nominal_width = stack[sp - 1] }
			case 0x0C1E: // ROS
				vals.is_cid = true
			case 0x0C24: // FDArray
				if sp >= 1 { vals.fd_array_off = i64(stack[sp - 1]) }
			case 0x0C25: // FDSelect
				if sp >= 1 { vals.fd_select_off = i64(stack[sp - 1]) }
			}
			sp = 0
		} else {
			pos += 1
		}
	}
	return vals, .None
}

@(private="file", require_results)
_cff_parse_real :: proc(data: []byte, start: int) -> (val: f64, next_pos: int, err: Font_Error) {
	buf: [64]u8
	blen := 0
	pos := start
	done := false
	for pos < len(data) && !done {
		byte_v := data[pos]
		pos += 1
		nibs := [2]u8{byte_v >> 4, byte_v & 0xF}
		for nib in nibs {
			if nib == 0xF {
				done = true
				break
			}
			append_str: string
			switch nib {
			case 0..=9:
				if blen < len(buf) {
					buf[blen] = '0' + nib
					blen += 1
				}
			case 0xA:
				if blen < len(buf) {
					buf[blen] = '.'
					blen += 1
				}
			case 0xB: append_str = "E"
			case 0xC: append_str = "E-"
			case 0xE:
				if blen < len(buf) {
					buf[blen] = '-'
					blen += 1
				}
			}
			for ch in transmute([]u8)append_str {
				if blen < len(buf) {
					buf[blen] = ch
					blen += 1
				}
			}
		}
	}
	if !done {
		return 0, pos, .Truncated_Data
	}
	f, ok := strconv.parse_f64(string(buf[:blen]))
	return f if ok else 0, pos, .None
}

@(private="file")
_cff_build_lookup_maps :: proc(font: ^CFF_Font) {
	if font.is_cid {
		reserve(&font.cid_to_gid, len(font.charset_sids))
		for cid, g in font.charset_sids {
			if cid not_in font.cid_to_gid {
				font.cid_to_gid[cid] = u16(g)
			}
		}
		return
	}
	reserve(&font.name_to_gid, len(font.charset_sids))
	for sid, g in font.charset_sids {
		name := cff_sid_string(font, sid)
		if len(name) > 0 && name not_in font.name_to_gid {
			font.name_to_gid[name] = u16(g)
		}
	}
}

@(private="file")
_cff_parse_charset :: proc(font: ^CFF_Font, off: i64, num_glyphs: int) -> Font_Error {
	resize(&font.charset_sids, num_glyphs)
	font.charset_sids[0] = 0

	if off <= 2 {
		// Predefined charsets per CFF spec #5176 Appendix C (0=ISOAdobe, 1=Expert, 2=ExpertSubset)
		switch off {
		case 0:
			for g in 1..<min(num_glyphs, 229) {
				font.charset_sids[g] = u16(g)
			}
		case 1:
			limit := min(num_glyphs - 1, len(CFF_EXPERT_CHARSET_SIDS))
			for i in 0..<limit {
				font.charset_sids[i + 1] = CFF_EXPERT_CHARSET_SIDS[i]
			}
		case 2:
			limit := min(num_glyphs - 1, len(CFF_EXPERT_SUBSET_SIDS))
			for i in 0..<limit {
				font.charset_sids[i + 1] = CFF_EXPERT_SUBSET_SIDS[i]
			}
		}
		return .None
	}

	if u64(off) >= u64(len(font.raw)) {
		return .Offset_Overflow
	}
	pos := u64(off)
	fmt := read_u8(font.raw, pos) or_return
	pos += 1

	gid := 1
	switch fmt {
	case 0:
		for gid < num_glyphs {
			sid := read_u16be(font.raw, pos) or_return
			pos += 2
			font.charset_sids[gid] = sid
			gid += 1
		}
	case 1, 2:
		for gid < num_glyphs {
			first := read_u16be(font.raw, pos) or_return
			pos += 2
			n_left: u32
			if fmt == 1 {
				n8 := read_u8(font.raw, pos) or_return
				pos += 1
				n_left = u32(n8)
			} else {
				n16 := read_u16be(font.raw, pos) or_return
				pos += 2
				n_left = u32(n16)
			}
			for k := u32(0); k <= n_left && gid < num_glyphs; k += 1 {
				font.charset_sids[gid] = u16(u32(first) + k)
				gid += 1
			}
		}
	case:
		return .Unsupported_Format
	}
	return .None
}

@(private="file")
_cff_parse_encoding :: proc(font: ^CFF_Font, off: i64) -> Font_Error {
	if off == 0 {
		// StandardEncoding
		for code in 0..<256 {
			name := STANDARD_ENCODING[code]
			if len(name) > 0 {
				if g, ok := cff_find_gid_by_name(font, name); ok {
					font.encoding_gids[code] = g
				}
			}
		}
		return .None
	}
	if off == 1 {
		// ExpertEncoding (CFF spec #5176 Appendix B)
		for code in 0..<256 {
			sid := CFF_EXPERT_ENCODING_SIDS[code]
			if sid != 0 {
				if g, ok := cff_find_gid_by_name(font, cff_sid_string(font, sid)); ok {
					font.encoding_gids[code] = g
				}
			}
		}
		return .None
	}
	if off < 0 || u64(off) >= u64(len(font.raw)) {
		return .Offset_Overflow
	}
	pos := u64(off)
	fmt_raw := read_u8(font.raw, pos) or_return
	pos += 1
	fmt := fmt_raw & 0x7F
	gid := u16(1)
	switch fmt {
	case 0:
		n := int(read_u8(font.raw, pos) or_return)
		pos += 1
		for _ in 0..<n {
			code := read_u8(font.raw, pos) or_return
			pos += 1
			if gid < font.charstrings.count {
				font.encoding_gids[code] = gid
			}
			gid += 1
		}
	case 1:
		nr := int(read_u8(font.raw, pos) or_return)
		pos += 1
		for _ in 0..<nr {
			first := read_u8(font.raw, pos) or_return
			n_left := read_u8(font.raw, pos + 1) or_return
			pos += 2
			for k := 0; k <= int(n_left); k += 1 {
				c := int(first) + k
				if c < 256 && gid < font.charstrings.count {
					font.encoding_gids[c] = gid
				}
				gid += 1
			}
		}
	}
	if (fmt_raw & 0x80) != 0 {
		ns := int(read_u8(font.raw, pos) or_return)
		pos += 1
		for _ in 0..<ns {
			code := read_u8(font.raw, pos) or_return
			sid := read_u16be(font.raw, pos + 1) or_return
			pos += 3
			if g, ok := cff_find_gid_by_name(font, cff_sid_string(font, sid)); ok {
				font.encoding_gids[code] = g
			}
		}
	}
	return .None
}

// -----------------------------------------------------------------------------
// Type 2 Charstring Interpreter
// -----------------------------------------------------------------------------

@(private="file")
_T2_State :: struct {
	font:          ^CFF_Font,
	out:           ^Outline,
	stack:         [MAX_T2_STACK]f64,
	sp:            int,
	trans:         [32]f64,
	cur:           common.Vec2,
	has_width:     bool,
	in_path:       bool,
	num_stems:     int,
	ops_remaining: int,
}

@(private="file")
_t2_subr_bias :: proc "contextless" (count: u16) -> i32 {
	if count < 1240 { return 107 }
	if count < 33900 { return 1131 }
	return 32768
}

@(private="file", require_results)
_t2_fd_index_for_gid :: proc "contextless" (font: ^CFF_Font, gid: u16) -> int {
	if !font.is_cid || len(font.fd_array) == 0 {
		return -1
	}
	fd_idx := 0
	if font.has_fd_select && len(font.fd_select_data) > 0 {
		if font.fd_select_fmt == 0 && int(gid) + 1 < len(font.fd_select_data) {
			fd_idx = int(font.fd_select_data[1 + int(gid)])
		} else if font.fd_select_fmt == 3 && len(font.fd_select_data) >= 3 {
			nr, _ := read_u16be(font.fd_select_data, 1)
			for r in 0..<u64(nr) {
				off := 3 + r * 3
				if off + 5 > u64(len(font.fd_select_data)) { break }
				first, _ := read_u16be(font.fd_select_data, off)
				fd, _    := read_u8(font.fd_select_data, off + 2)
				next_f, _ := read_u16be(font.fd_select_data, off + 3)
				if gid >= first && gid < next_f {
					fd_idx = int(fd)
					break
				}
			}
		}
	}
	if fd_idx < 0 || fd_idx >= len(font.fd_array) {
		fd_idx = 0
	}
	return fd_idx
}

// Returns the effective FontMatrix for `gid`, concatenating the Top DICT FontMatrix
// with the glyph's FDArray FontMatrix when present (CFF Tech Note #5176 §18).
@(require_results)
cff_glyph_font_matrix :: proc "contextless" (font: ^CFF_Font, gid: u16) -> common.Matrix {
	if font == nil {
		return common.Matrix{0.001, 0, 0, 0.001, 0, 0}
	}
	fd_idx := _t2_fd_index_for_gid(font, gid)
	if fd_idx >= 0 && font.fd_array[fd_idx].has_font_matrix {
		return common.mat_mul(font.font_matrix, font.fd_array[fd_idx].font_matrix)
	}
	return font.font_matrix
}

@(private="file", require_results)
_t2_fd_for_gid :: proc "contextless" (font: ^CFF_Font, gid: u16) -> (local_subrs: ^CFF_Index, def_w, nom_w: f64) {
	fd_idx := _t2_fd_index_for_gid(font, gid)
	if fd_idx < 0 {
		return &font.local_subrs, font.default_width, font.nominal_width
	}
	fd := &font.fd_array[fd_idx]
	return &fd.local_subrs, fd.default_width, fd.nominal_width
}

@(private="file", require_results)
_t2_exec_glyph :: proc(
	s: ^_T2_State,
	gid: u16,
	origin_offset: common.Vec2,
	set_width: bool,
	visited: []u16,
	seac_depth: int,
) -> Font_Error {
	if seac_depth >= MAX_CFF_SEAC_DEPTH {
		return .Cycle_Detected
	}
	for v in visited {
		if v == gid {
			return .Cycle_Detected
		}
	}
	cs_bytes, ok := _cff_index_item(&s.font.charstrings, gid)
	if !ok {
		return .Invalid_Glyph_Id
	}

	local_subrs, def_w, nom_w := _t2_fd_for_gid(s.font, gid)
	if set_width {
		s.out.advance_width = def_w
	}

	var_visited: [MAX_CFF_SEAC_DEPTH]u16
	copy(var_visited[:], visited)
	var_visited[len(visited)] = gid
	next_visited := var_visited[:len(visited) + 1]

	s.cur = origin_offset
	s.sp = 0
	s.has_width = !set_width
	s.in_path = false
	s.num_stems = 0

	return _t2_exec_stream(s, cs_bytes, local_subrs, def_w, nom_w, next_visited, seac_depth, 0)
}

@(private="file", require_results)
_t2_exec_stream :: proc(
	s: ^_T2_State,
	code: []byte,
	local_subrs: ^CFF_Index,
	def_w, nom_w: f64,
	visited: []u16,
	seac_depth: int,
	subr_depth: int,
) -> Font_Error {
	if subr_depth > MAX_T2_SUBR_DEPTH {
		return .Stack_Overflow
	}
	pos := 0

	for pos < len(code) {
		if s.ops_remaining <= 0 {
			return .Step_Limit_Exceeded
		}
		s.ops_remaining -= 1

		b0 := code[pos]
		if b0 >= 32 && b0 <= 246 {
			if s.sp >= MAX_T2_STACK { return .Stack_Overflow }
			s.stack[s.sp] = f64(i32(b0) - 139)
			s.sp += 1
			pos += 1
			continue
		}
		if b0 >= 247 && b0 <= 250 {
			if pos + 1 >= len(code) { return .Truncated_Data }
			if s.sp >= MAX_T2_STACK { return .Stack_Overflow }
			s.stack[s.sp] = f64((i32(b0) - 247) * 256 + i32(code[pos + 1]) + 108)
			s.sp += 1
			pos += 2
			continue
		}
		if b0 >= 251 && b0 <= 254 {
			if pos + 1 >= len(code) { return .Truncated_Data }
			if s.sp >= MAX_T2_STACK { return .Stack_Overflow }
			s.stack[s.sp] = f64(-(i32(b0) - 251) * 256 - i32(code[pos + 1]) - 108)
			s.sp += 1
			pos += 2
			continue
		}
		if b0 == 28 {
			if pos + 2 >= len(code) { return .Truncated_Data }
			if s.sp >= MAX_T2_STACK { return .Stack_Overflow }
			v := i16((u16(code[pos + 1]) << 8) | u16(code[pos + 2]))
			s.stack[s.sp] = f64(v)
			s.sp += 1
			pos += 3
			continue
		}
		if b0 == 255 {
			if pos + 4 >= len(code) { return .Truncated_Data }
			if s.sp >= MAX_T2_STACK { return .Stack_Overflow }
			v := i32((u32(code[pos + 1]) << 24) | (u32(code[pos + 2]) << 16) | (u32(code[pos + 3]) << 8) | u32(code[pos + 4]))
			s.stack[s.sp] = f64(v) / 65536.0
			s.sp += 1
			pos += 5
			continue
		}

		pos += 1
		switch b0 {
		case 1, 3, 18, 23: // hstem, vstem, hstemhm, vstemhm
			if s.sp < 2 { return .Stack_Underflow }
			if !s.has_width && (s.sp & 1) == 1 {
				s.out.advance_width = nom_w + s.stack[0]
				_t2_shift_stack(s, 1)
			}
			s.has_width = true
			s.num_stems += s.sp / 2
			s.sp = 0

		case 19, 20: // hintmask, cntrmask
			if !s.has_width && (s.sp & 1) == 1 {
				s.out.advance_width = nom_w + s.stack[0]
				_t2_shift_stack(s, 1)
			}
			s.has_width = true
			s.num_stems += s.sp / 2
			s.sp = 0
			mask_bytes := (s.num_stems + 7) / 8
			if pos + mask_bytes > len(code) { return .Truncated_Data }
			pos += mask_bytes

		case 21: // rmoveto
			if s.sp < 2 { return .Stack_Underflow }
			idx := 0
			if !s.has_width {
				if s.sp > 2 {
					s.out.advance_width = nom_w + s.stack[0]
					idx = 1
				}
				s.has_width = true
			}
			if s.sp - idx < 2 { return .Stack_Underflow }
			if s.in_path { outline_close(s.out) or_return }
			s.cur.x += s.stack[idx]
			s.cur.y += s.stack[idx + 1]
			outline_move_to(s.out, s.cur) or_return
			s.in_path = true
			s.sp = 0

		case 22: // hmoveto
			if s.sp < 1 { return .Stack_Underflow }
			idx := 0
			if !s.has_width {
				if s.sp > 1 {
					s.out.advance_width = nom_w + s.stack[0]
					idx = 1
				}
				s.has_width = true
			}
			if s.sp - idx < 1 { return .Stack_Underflow }
			if s.in_path { outline_close(s.out) or_return }
			s.cur.x += s.stack[idx]
			outline_move_to(s.out, s.cur) or_return
			s.in_path = true
			s.sp = 0

		case 4: // vmoveto
			if s.sp < 1 { return .Stack_Underflow }
			idx := 0
			if !s.has_width {
				if s.sp > 1 {
					s.out.advance_width = nom_w + s.stack[0]
					idx = 1
				}
				s.has_width = true
			}
			if s.sp - idx < 1 { return .Stack_Underflow }
			if s.in_path { outline_close(s.out) or_return }
			s.cur.y += s.stack[idx]
			outline_move_to(s.out, s.cur) or_return
			s.in_path = true
			s.sp = 0

		case 5: // rlineto
			if s.sp < 2 { return .Stack_Underflow }
			for i := 0; i + 2 <= s.sp; i += 2 {
				s.cur.x += s.stack[i]
				s.cur.y += s.stack[i + 1]
				outline_line_to(s.out, s.cur) or_return
				s.in_path = true
			}
			s.sp = 0

		case 6: // hlineto
			if s.sp < 1 { return .Stack_Underflow }
			horiz := true
			for i := 0; i < s.sp; i += 1 {
				if horiz { s.cur.x += s.stack[i] } else { s.cur.y += s.stack[i] }
				outline_line_to(s.out, s.cur) or_return
				s.in_path = true
				horiz = !horiz
			}
			s.sp = 0

		case 7: // vlineto
			if s.sp < 1 { return .Stack_Underflow }
			horiz := false
			for i := 0; i < s.sp; i += 1 {
				if horiz { s.cur.x += s.stack[i] } else { s.cur.y += s.stack[i] }
				outline_line_to(s.out, s.cur) or_return
				s.in_path = true
				horiz = !horiz
			}
			s.sp = 0

		case 8: // rrcurveto
			if s.sp < 6 { return .Stack_Underflow }
			for i := 0; i + 6 <= s.sp; i += 6 {
				_t2_rel_cubic(s, s.stack[i], s.stack[i+1], s.stack[i+2], s.stack[i+3], s.stack[i+4], s.stack[i+5]) or_return
				s.in_path = true
			}
			s.sp = 0

		case 24: // rcurveline
			if s.sp < 8 { return .Stack_Underflow }
			i := 0
			for ; i + 8 <= s.sp; i += 6 {
				_t2_rel_cubic(s, s.stack[i], s.stack[i+1], s.stack[i+2], s.stack[i+3], s.stack[i+4], s.stack[i+5]) or_return
			}
			if i + 2 <= s.sp {
				s.cur.x += s.stack[i]
				s.cur.y += s.stack[i + 1]
				outline_line_to(s.out, s.cur) or_return
				s.in_path = true
			}
			s.sp = 0

		case 25: // rlinecurve
			if s.sp < 8 { return .Stack_Underflow }
			i := 0
			for ; i + 8 <= s.sp; i += 2 {
				s.cur.x += s.stack[i]
				s.cur.y += s.stack[i + 1]
				outline_line_to(s.out, s.cur) or_return
			}
			if i + 6 <= s.sp {
				_t2_rel_cubic(s, s.stack[i], s.stack[i+1], s.stack[i+2], s.stack[i+3], s.stack[i+4], s.stack[i+5]) or_return
				s.in_path = true
			}
			s.sp = 0

		case 26: // vvcurveto
			if s.sp < 4 { return .Stack_Underflow }
			i := 0
			dx1 := 0.0
			if (s.sp % 4) == 1 {
				dx1 = s.stack[0]
				i = 1
			}
			for ; i + 4 <= s.sp; i += 4 {
				_t2_rel_cubic(s, dx1, s.stack[i], s.stack[i+1], s.stack[i+2], 0, s.stack[i+3]) or_return
				dx1 = 0
				s.in_path = true
			}
			s.sp = 0

		case 27: // hhcurveto
			if s.sp < 4 { return .Stack_Underflow }
			i := 0
			dy1 := 0.0
			if (s.sp % 4) == 1 {
				dy1 = s.stack[0]
				i = 1
			}
			for ; i + 4 <= s.sp; i += 4 {
				_t2_rel_cubic(s, s.stack[i], dy1, s.stack[i+1], s.stack[i+2], s.stack[i+3], 0) or_return
				dy1 = 0
				s.in_path = true
			}
			s.sp = 0

		case 30: // vhcurveto
			if s.sp < 4 { return .Stack_Underflow }
			i := 0
			vert := true
			for i + 4 <= s.sp {
				if vert {
					dy3 := s.stack[i + 4] if i + 5 == s.sp else 0.0
					_t2_rel_cubic(s, 0, s.stack[i], s.stack[i+1], s.stack[i+2], s.stack[i+3], dy3) or_return
				} else {
					dx3 := s.stack[i + 4] if i + 5 == s.sp else 0.0
					_t2_rel_cubic(s, s.stack[i], 0, s.stack[i+1], s.stack[i+2], dx3, s.stack[i+3]) or_return
				}
				s.in_path = true
				i += 4
				if i + 1 == s.sp { break }
				vert = !vert
			}
			s.sp = 0

		case 31: // hvcurveto
			if s.sp < 4 { return .Stack_Underflow }
			i := 0
			horiz := true
			for i + 4 <= s.sp {
				if horiz {
					dx3 := s.stack[i + 4] if i + 5 == s.sp else 0.0
					_t2_rel_cubic(s, s.stack[i], 0, s.stack[i+1], s.stack[i+2], dx3, s.stack[i+3]) or_return
				} else {
					dy3 := s.stack[i + 4] if i + 5 == s.sp else 0.0
					_t2_rel_cubic(s, 0, s.stack[i], s.stack[i+1], s.stack[i+2], s.stack[i+3], dy3) or_return
				}
				s.in_path = true
				i += 4
				if i + 1 == s.sp { break }
				horiz = !horiz
			}
			s.sp = 0

		case 10: // callsubr
			if s.sp < 1 { return .Stack_Underflow }
			s.sp -= 1
			raw_subr := s.stack[s.sp]
			if math.is_nan(raw_subr) || raw_subr < -1e9 || raw_subr > 1e9 { return .Invalid_Index }
			idx := i32(raw_subr) + _t2_subr_bias(local_subrs.count)
			if idx < 0 || idx >= i32(local_subrs.count) { return .Invalid_Index }
			sub_code, ok := _cff_index_item(local_subrs, u16(idx))
			if !ok { return .Invalid_Index }
			_t2_exec_stream(s, sub_code, local_subrs, def_w, nom_w, visited, seac_depth, subr_depth + 1) or_return

		case 29: // callgsubr
			if s.sp < 1 { return .Stack_Underflow }
			s.sp -= 1
			raw_subr := s.stack[s.sp]
			if math.is_nan(raw_subr) || raw_subr < -1e9 || raw_subr > 1e9 { return .Invalid_Index }
			idx := i32(raw_subr) + _t2_subr_bias(s.font.global_subrs.count)
			if idx < 0 || idx >= i32(s.font.global_subrs.count) { return .Invalid_Index }
			sub_code, ok := _cff_index_item(&s.font.global_subrs, u16(idx))
			if !ok { return .Invalid_Index }
			_t2_exec_stream(s, sub_code, local_subrs, def_w, nom_w, visited, seac_depth, subr_depth + 1) or_return

		case 11: // return
			return .None

		case 14: // endchar (supports optional width and deprecated 4-arg `seac`)
			if !s.has_width && (s.sp == 1 || s.sp == 5) {
				s.out.advance_width = nom_w + s.stack[0]
				_t2_shift_stack(s, 1)
				s.has_width = true
			}
			if s.sp >= 4 {
				adx := s.stack[s.sp - 4]
				ady := s.stack[s.sp - 3]
				b_code := int(s.stack[s.sp - 2])
				a_code := int(s.stack[s.sp - 1])
				s.sp = 0
				if b_code >= 0 && b_code < 256 && a_code >= 0 && a_code < 256 {
					b_name := STANDARD_ENCODING[b_code]
					a_name := STANDARD_ENCODING[a_code]
					if b_gid, b_ok := cff_find_gid_by_name(s.font, b_name); b_ok {
						_t2_exec_glyph(s, b_gid, common.Vec2{0, 0}, false, visited, seac_depth + 1) or_return
					}
					if a_gid, a_ok := cff_find_gid_by_name(s.font, a_name); a_ok {
						_t2_exec_glyph(s, a_gid, common.Vec2{adx, ady}, false, visited, seac_depth + 1) or_return
					}
				}
				return .None
			}
			if s.in_path { outline_close(s.out) or_return }
			s.in_path = false
			s.sp = 0
			return .None

		case 12: // two-byte escape
			if pos >= len(code) { return .Truncated_Data }
			esc := code[pos]
			pos += 1
			switch esc {
			case 3: // and
				if s.sp < 2 { return .Stack_Underflow }
				s.sp -= 1
				s.stack[s.sp - 1] = 1.0 if s.stack[s.sp - 1] != 0 && s.stack[s.sp] != 0 else 0.0
			case 4: // or
				if s.sp < 2 { return .Stack_Underflow }
				s.sp -= 1
				s.stack[s.sp - 1] = 1.0 if s.stack[s.sp - 1] != 0 || s.stack[s.sp] != 0 else 0.0
			case 5: // not
				if s.sp < 1 { return .Stack_Underflow }
				s.stack[s.sp - 1] = 1.0 if s.stack[s.sp - 1] == 0 else 0.0
			case 9: // abs
				if s.sp < 1 { return .Stack_Underflow }
				s.stack[s.sp - 1] = abs(s.stack[s.sp - 1])
			case 10: // add
				if s.sp < 2 { return .Stack_Underflow }
				s.sp -= 1
				s.stack[s.sp - 1] += s.stack[s.sp]
			case 11: // sub
				if s.sp < 2 { return .Stack_Underflow }
				s.sp -= 1
				s.stack[s.sp - 1] -= s.stack[s.sp]
			case 12: // div
				if s.sp < 2 { return .Stack_Underflow }
				s.sp -= 1
				if s.stack[s.sp] == 0 { return .Division_By_Zero }
				s.stack[s.sp - 1] /= s.stack[s.sp]
			case 14: // neg
				if s.sp < 1 { return .Stack_Underflow }
				s.stack[s.sp - 1] = -s.stack[s.sp - 1]
			case 15: // eq
				if s.sp < 2 { return .Stack_Underflow }
				s.sp -= 1
				s.stack[s.sp - 1] = 1.0 if s.stack[s.sp - 1] == s.stack[s.sp] else 0.0
			case 18: // drop
				if s.sp < 1 { return .Stack_Underflow }
				s.sp -= 1
			case 20: // put
				if s.sp < 2 { return .Stack_Underflow }
				idx_f := s.stack[s.sp - 1]
				val := s.stack[s.sp - 2]
				s.sp -= 2
				if !math.is_nan(idx_f) && idx_f >= 0 && idx_f < f64(len(s.trans)) {
					s.trans[int(idx_f)] = val
				}
			case 21: // get
				if s.sp < 1 { return .Stack_Underflow }
				idx_f := s.stack[s.sp - 1]
				if !math.is_nan(idx_f) && idx_f >= 0 && idx_f < f64(len(s.trans)) {
					s.stack[s.sp - 1] = s.trans[int(idx_f)]
				} else {
					s.stack[s.sp - 1] = 0
				}
			case 22: // ifelse
				if s.sp < 4 { return .Stack_Underflow }
				v2 := s.stack[s.sp - 1]
				v1 := s.stack[s.sp - 2]
				s2 := s.stack[s.sp - 3]
				s1 := s.stack[s.sp - 4]
				s.sp -= 3
				s.stack[s.sp - 1] = s1 if v1 <= v2 else s2
			case 23: // random
				if s.sp >= MAX_T2_STACK { return .Stack_Overflow }
				s.stack[s.sp] = 0.5
				s.sp += 1
			case 24: // mul
				if s.sp < 2 { return .Stack_Underflow }
				s.sp -= 1
				s.stack[s.sp - 1] *= s.stack[s.sp]
			case 26: // sqrt
				if s.sp < 1 { return .Stack_Underflow }
				v := s.stack[s.sp - 1]
				s.stack[s.sp - 1] = math.sqrt(v) if v >= 0 else 0
			case 27: // dup
				if s.sp < 1 { return .Stack_Underflow }
				if s.sp >= MAX_T2_STACK { return .Stack_Overflow }
				s.stack[s.sp] = s.stack[s.sp - 1]
				s.sp += 1
			case 28: // exch
				if s.sp < 2 { return .Stack_Underflow }
				s.stack[s.sp - 1], s.stack[s.sp - 2] = s.stack[s.sp - 2], s.stack[s.sp - 1]
			case 29: // index
				if s.sp < 2 { return .Stack_Underflow }
				kf := s.stack[s.sp - 1]
				k := int(kf) if !math.is_nan(kf) && kf >= -1e9 && kf <= 1e9 else -1
				if k < 0 || k >= s.sp - 1 {
					s.stack[s.sp - 1] = s.stack[0]
				} else {
					s.stack[s.sp - 1] = s.stack[s.sp - 2 - k]
				}
			case 30: // roll
				if s.sp < 2 { return .Stack_Underflow }
				jf := s.stack[s.sp - 1]
				nf := s.stack[s.sp - 2]
				s.sp -= 2
				if !math.is_nan(jf) && !math.is_nan(nf) && jf >= -1e9 && jf <= 1e9 && nf >= 1 && nf <= f64(s.sp) {
					j := int(jf)
					n := int(nf)
					shift := ((j % n) + n) % n
					tmp: [MAX_T2_STACK]f64
					base := s.sp - n
					for k in 0..<n {
						tmp[(k + shift) % n] = s.stack[base + k]
					}
					for k in 0..<n {
						s.stack[base + k] = tmp[k]
					}
				}
			case 34: // hflex (7 operands)
				if s.sp < 7 { return .Stack_Underflow }
				dx1, dx2, dy2, dx3, dx4, dx5, dx6 := s.stack[0], s.stack[1], s.stack[2], s.stack[3], s.stack[4], s.stack[5], s.stack[6]
				_t2_rel_cubic(s, dx1, 0, dx2, dy2, dx3, 0) or_return
				_t2_rel_cubic(s, dx4, 0, dx5, -dy2, dx6, 0) or_return
				s.in_path = true
				s.sp = 0
			case 35: // flex (13 operands)
				if s.sp < 13 { return .Stack_Underflow }
				_t2_rel_cubic(s, s.stack[0], s.stack[1], s.stack[2], s.stack[3], s.stack[4], s.stack[5]) or_return
				_t2_rel_cubic(s, s.stack[6], s.stack[7], s.stack[8], s.stack[9], s.stack[10], s.stack[11]) or_return
				s.in_path = true
				s.sp = 0
			case 36: // hflex1 (9 operands: dx1 dy1 dx2 dy2 dx3 dx4 dx5 dy5 dx6)
				if s.sp < 9 { return .Stack_Underflow }
				dy1, dy2, dy5 := s.stack[1], s.stack[3], s.stack[7]
				dy6 := -(dy1 + dy2 + dy5)
				_t2_rel_cubic(s, s.stack[0], dy1, s.stack[2], dy2, s.stack[4], 0) or_return
				_t2_rel_cubic(s, s.stack[5], 0, s.stack[6], dy5, s.stack[8], dy6) or_return
				s.in_path = true
				s.sp = 0
			case 37: // flex1 (11 operands)
				if s.sp < 11 { return .Stack_Underflow }
				dx := s.stack[0] + s.stack[2] + s.stack[4] + s.stack[6] + s.stack[8]
				dy := s.stack[1] + s.stack[3] + s.stack[5] + s.stack[7] + s.stack[9]
				d6x := s.stack[10] if abs(dx) > abs(dy) else -dx
				d6y := -dy         if abs(dx) > abs(dy) else s.stack[10]
				_t2_rel_cubic(s, s.stack[0], s.stack[1], s.stack[2], s.stack[3], s.stack[4], s.stack[5]) or_return
				_t2_rel_cubic(s, s.stack[6], s.stack[7], s.stack[8], s.stack[9], d6x, d6y) or_return
				s.in_path = true
				s.sp = 0
			case:
				return .Unsupported_Format
			}

		case:
			return .Unsupported_Format
		}
	}
	return .None
}

@(private="file")
_t2_shift_stack :: proc "contextless" (s: ^_T2_State, count: int) {
	if count <= 0 || count >= s.sp {
		s.sp = 0
		return
	}
	for i := 0; i < s.sp - count; i += 1 {
		s.stack[i] = s.stack[i + count]
	}
	s.sp -= count
}

@(private="file", require_results)
_t2_rel_cubic :: proc(s: ^_T2_State, dx1, dy1, dx2, dy2, dx3, dy3: f64) -> Font_Error {
	c1 := common.Vec2{s.cur.x + dx1, s.cur.y + dy1}
	c2 := common.Vec2{c1.x + dx2, c1.y + dy2}
	p  := common.Vec2{c2.x + dx3, c2.y + dy3}
	s.cur = p
	return outline_cubic_to(s.out, c1, c2, p)
}

// -----------------------------------------------------------------------------
// CFF Standard Strings (SID 0..390)
// -----------------------------------------------------------------------------

CFF_STANDARD_STRINGS := [391]string{
	".notdef", "space", "exclam", "quotedbl", "numbersign", "dollar", "percent", "ampersand",
	"quoteright", "parenleft", "parenright", "asterisk", "plus", "comma", "hyphen", "period",
	"slash", "zero", "one", "two", "three", "four", "five", "six",
	"seven", "eight", "nine", "colon", "semicolon", "less", "equal", "greater",
	"question", "at", "A", "B", "C", "D", "E", "F",
	"G", "H", "I", "J", "K", "L", "M", "N",
	"O", "P", "Q", "R", "S", "T", "U", "V",
	"W", "X", "Y", "Z", "bracketleft", "backslash", "bracketright", "asciicircum",
	"underscore", "quoteleft", "a", "b", "c", "d", "e", "f",
	"g", "h", "i", "j", "k", "l", "m", "n",
	"o", "p", "q", "r", "s", "t", "u", "v",
	"w", "x", "y", "z", "braceleft", "bar", "braceright", "asciitilde",
	"exclamdown", "cent", "sterling", "fraction", "yen", "florin", "section", "currency",
	"quotesingle", "quotedblleft", "guillemotleft", "guilsinglleft", "guilsinglright", "fi", "fl", "endash",
	"dagger", "daggerdbl", "periodcentered", "paragraph", "bullet", "quotesinglbase", "quotedblbase", "quotedblright",
	"guillemotright", "ellipsis", "perthousand", "questiondown", "grave", "acute", "circumflex", "tilde",
	"macron", "breve", "dotaccent", "dieresis", "ring", "cedilla", "hungarumlaut", "ogonek",
	"caron", "emdash", "AE", "ordfeminine", "Lslash", "Oslash", "OE", "ordmasculine",
	"ae", "dotlessi", "lslash", "oslash", "oe", "germandbls", "onesuperior", "logicalnot",
	"mu", "trademark", "Eth", "onehalf", "plusminus", "Thorn", "onequarter", "divide",
	"brokenbar", "degree", "thorn", "threequarters", "twosuperior", "registered", "minus", "eth",
	"multiply", "threesuperior", "copyright", "Aacute", "Acircumflex", "Adieresis", "Agrave", "Aring",
	"Atilde", "Ccedilla", "Eacute", "Ecircumflex", "Edieresis", "Egrave", "Iacute", "Icircumflex",
	"Idieresis", "Igrave", "Ntilde", "Oacute", "Ocircumflex", "Odieresis", "Ograve", "Otilde",
	"Scaron", "Uacute", "Ucircumflex", "Udieresis", "Ugrave", "Yacute", "Ydieresis", "Zcaron",
	"aacute", "acircumflex", "adieresis", "agrave", "aring", "atilde", "ccedilla", "eacute",
	"ecircumflex", "edieresis", "egrave", "iacute", "icircumflex", "idieresis", "igrave", "ntilde",
	"oacute", "ocircumflex", "odieresis", "ograve", "otilde", "scaron", "uacute", "ucircumflex",
	"udieresis", "ugrave", "yacute", "ydieresis", "zcaron", "exclamsmall", "Hungarumlautsmall", "dollaroldstyle",
	"dollarsuperior", "ampersandsmall", "Acutesmall", "parenleftsuperior", "parenrightsuperior", "twodotenleader", "onedotenleader", "zerooldstyle",
	"oneoldstyle", "twooldstyle", "threeoldstyle", "fouroldstyle", "fiveoldstyle", "sixoldstyle", "sevenoldstyle", "eightoldstyle",
	"nineoldstyle", "commasuperior", "threequartersemdash", "periodsuperior", "questionsmall", "asuperior", "bsuperior", "centsuperior",
	"dsuperior", "esuperior", "isuperior", "lsuperior", "msuperior", "nsuperior", "osuperior", "rsuperior",
	"ssuperior", "tsuperior", "ff", "ffi", "ffl", "parenleftinferior", "parenrightinferior", "Circumflexsmall",
	"hyphensuperior", "Gravesmall", "Asmall", "Bsmall", "Csmall", "Dsmall", "Esmall", "Fsmall",
	"Gsmall", "Hsmall", "Ismall", "Jsmall", "Ksmall", "Lsmall", "Msmall", "Nsmall",
	"Osmall", "Psmall", "Qsmall", "Rsmall", "Ssmall", "Tsmall", "Usmall", "Vsmall",
	"Wsmall", "Xsmall", "Ysmall", "Zsmall", "colonmonetary", "onefitted", "rupiah", "Tildesmall",
	"exclamdownsmall", "centoldstyle", "Lslashsmall", "Scaronsmall", "Zcaronsmall", "Dieresissmall", "Brevesmall", "Caronsmall",
	"Dotaccentsmall", "Macronsmall", "figuredash", "hypheninferior", "Ogoneksmall", "Ringsmall", "Cedillasmall", "questiondownsmall",
	"oneeighth", "threeeighths", "fiveeighths", "seveneighths", "onethird", "twothirds", "zerosuperior", "foursuperior",
	"fivesuperior", "sixsuperior", "sevensuperior", "eightsuperior", "ninesuperior", "zeroinferior", "oneinferior", "twoinferior",
	"threeinferior", "fourinferior", "fiveinferior", "sixinferior", "seveninferior", "eightinferior", "nineinferior", "centinferior",
	"dollarinferior", "periodinferior", "commainferior", "Agravesmall", "Aacutesmall", "Acircumflexsmall", "Atildesmall", "Adieresissmall",
	"Aringsmall", "AEsmall", "Ccedillasmall", "Egravesmall", "Eacutesmall", "Ecircumflexsmall", "Edieresissmall", "Igravesmall",
	"Iacutesmall", "Icircumflexsmall", "Idieresissmall", "Ethsmall", "Ntildesmall", "Ogravesmall", "Oacutesmall", "Ocircumflexsmall",
	"Otildesmall", "Odieresissmall", "OEsmall", "Oslashsmall", "Ugravesmall", "Uacutesmall", "Ucircumflexsmall", "Udieresissmall",
	"Yacutesmall", "Thornsmall", "Ydieresissmall", "001.000", "001.001", "001.002", "001.003", "Black",
	"Bold", "Book", "Light", "Medium", "Regular", "Roman", "Semibold",
}

// Predefined Expert Charset SIDs (CFF Tech Note #5176 Appendix C)
@(private="file")
CFF_EXPERT_CHARSET_SIDS := [?]u16{
	1,
	229, 230, 231, 232, 233, 234, 235, 236, 237, 238,
	13, 14, 15, 99,
	239, 240, 241, 242, 243, 244, 245, 246, 247, 248,
	27, 28,
	249, 250, 251, 252, 253, 254, 255, 256, 257, 258,
	259, 260, 261, 262, 263, 264, 265, 266,
	109, 110,
	267, 268, 269, 270, 271, 272, 273, 274, 275, 276,
	277, 278, 279, 280, 281, 282, 283, 284, 285, 286,
	287, 288, 289, 290, 291, 292, 293, 294, 295, 296,
	297, 298, 299, 300, 301, 302, 303, 304, 305, 306,
	307, 308, 309, 310, 311, 312, 313, 314, 315, 316,
	317, 318,
	158, 155, 163,
	319, 320, 321, 322, 323, 324, 325, 326,
	150, 164, 169,
	327, 328, 329, 330, 331, 332, 333, 334, 335, 336,
	337, 338, 339, 340, 341, 342, 343, 344, 345, 346,
	347, 348, 349, 350, 351, 352, 353, 354, 355, 356,
	357, 358, 359, 360, 361, 362, 363, 364, 365, 366,
	367, 368, 369, 370, 371, 372, 373, 374, 375, 376,
	377, 378,
}

// Predefined ExpertSubset Charset SIDs (CFF Tech Note #5176 Appendix C)
@(private="file")
CFF_EXPERT_SUBSET_SIDS := [?]u16{
	1, 231, 232, 235, 236, 237, 238, 13, 14, 15, 99,
	239, 240, 241, 242, 243, 244, 245, 246, 247, 248,
	27, 28,
	249, 250, 251, 252, 253, 254, 255, 256, 257, 258,
	259, 260, 261, 262, 263, 264, 265, 266,
	109, 110,
	267, 268, 269, 270, 272, 300, 301, 302, 305, 314, 315,
	158, 155, 163,
	320, 321, 322, 323, 324, 325, 326,
	150, 164, 169,
	327, 328, 329, 330, 331, 332, 333, 334, 335, 336,
	337, 338, 339, 340, 341, 342, 343, 344, 345, 346,
}

// Predefined ExpertEncoding (CFF Tech Note #5176 Appendix B): code -> SID
@(private="file")
CFF_EXPERT_ENCODING_SIDS := [256]u16{
	32  = 1,   33  = 229, 34  = 230, 36  = 231, 37  = 232, 38  = 233,
	39  = 234, 40  = 235, 41  = 236, 42  = 237, 43  = 238, 44  = 13,
	45  = 14,  46  = 15,  47  = 99,  48  = 239, 49  = 240, 50  = 241,
	51  = 242, 52  = 243, 53  = 244, 54  = 245, 55  = 246, 56  = 247,
	57  = 248, 58  = 27,  59  = 28,  60  = 249, 61  = 250, 62  = 251,
	63  = 252, 65  = 253, 66  = 254, 67  = 255, 68  = 256, 69  = 257,
	73  = 258, 76  = 259, 77  = 260, 78  = 261, 79  = 262, 82  = 263,
	83  = 264, 84  = 265, 86  = 266, 87  = 109, 88  = 110, 89  = 267,
	90  = 268, 91  = 269, 93  = 270, 94  = 271, 95  = 272, 96  = 273,
	97  = 274, 98  = 275, 99  = 276, 100 = 277, 101 = 278, 102 = 279,
	103 = 280, 104 = 281, 105 = 282, 106 = 283, 107 = 284, 108 = 285,
	109 = 286, 110 = 287, 111 = 288, 112 = 289, 113 = 290, 114 = 291,
	115 = 292, 116 = 293, 117 = 294, 118 = 295, 119 = 296, 120 = 297,
	121 = 298, 122 = 299, 123 = 300, 124 = 301, 125 = 302, 126 = 303,
	161 = 304, 162 = 305, 163 = 306, 166 = 307, 167 = 308, 168 = 309,
	169 = 310, 170 = 311, 172 = 312, 175 = 313, 178 = 314, 179 = 315,
	182 = 316, 183 = 317, 184 = 318, 188 = 158, 189 = 155, 190 = 163,
	191 = 319, 192 = 320, 193 = 321, 194 = 322, 195 = 323, 196 = 324,
	197 = 325, 200 = 326, 201 = 150, 202 = 164, 203 = 169, 204 = 327,
	205 = 328, 206 = 329, 207 = 330, 208 = 331, 209 = 332, 210 = 333,
	211 = 334, 212 = 335, 213 = 336, 214 = 337, 215 = 338, 216 = 339,
	217 = 340, 218 = 341, 219 = 342, 220 = 343, 221 = 344, 222 = 345,
	223 = 346, 224 = 347, 225 = 348, 226 = 349, 227 = 350, 228 = 351,
	229 = 352, 230 = 353, 231 = 354, 232 = 355, 233 = 356, 234 = 357,
	235 = 358, 236 = 359, 237 = 360, 238 = 361, 239 = 362, 240 = 363,
	241 = 364, 242 = 365, 243 = 366, 244 = 367, 245 = 368, 246 = 369,
	247 = 370, 248 = 371, 249 = 372, 250 = 373, 251 = 374, 252 = 375,
	253 = 376, 254 = 377, 255 = 378,
}

_ :: strings.Builder
