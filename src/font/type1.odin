package haydee_font

import "core:strconv"
import "core:strings"
import common "../common"

// Adobe Type 1 (PFA / PFB) parser, eexec decryptor, and Type 1 charstring VM (ADR-008).
// Guards against `type1_subrs` exponential call bombs and `seac` recursion cycles.

MAX_T1_STACK      :: 24
MAX_T1_PS_STACK   :: 24
MAX_T1_SUBR_DEPTH :: 16
MAX_T1_OPS        :: 65_536
MAX_T1_SEAC_DEPTH :: 4
MAX_T1_SUBRS      :: 65_536
MAX_T1_GLYPHS     :: 65_536

Type1_Font :: struct {
	font_matrix:   common.Matrix,
	font_bbox:     common.Rect,
	len_iv:        i32,
	encoding:      [256]string,
	subrs:         [dynamic][]byte,
	charstrings:   map[string][]byte,
	decrypted_buf: [dynamic]u8,
	claro_buf:     [dynamic]u8,
	string_arena:  common.Bounded_Arena,
}

type1_parse :: proc(data: []byte, allocator := context.allocator) -> (font: Type1_Font, err: Font_Error) {
	if len(data) < 16 {
		return {}, .Truncated_Data
	}

	font = Type1_Font{
		font_matrix = common.Matrix{0.001, 0, 0, 0.001, 0, 0},
		font_bbox   = common.RECT_EMPTY,
		len_iv      = 4,
		subrs       = make([dynamic][]byte, allocator),
		charstrings = make(map[string][]byte, 64, allocator),
		decrypted_buf = make([dynamic]u8, allocator),
		claro_buf     = make([dynamic]u8, allocator),
	}
	if aerr := common.bounded_arena_init(&font.string_arena, 2 * 1024 * 1024, single_thread = true); aerr != nil {
		type1_destroy(&font)
		return {}, .Out_Of_Budget
	}
	defer if err != .None {
		type1_destroy(&font)
	}

	for i in 0..<256 {
		font.encoding[i] = STANDARD_ENCODING[i]
	}

	work := data
	if data[0] == 0x80 {
		work = _pfb_reassemble(data, &font.claro_buf) or_return
	}

	eexec_pos := _find_eexec_marker(work)
	claro := work if eexec_pos < 0 else work[:eexec_pos]
	_t1_parse_claro(&font, claro)

	if eexec_pos >= 0 {
		enc_start := eexec_pos
		for enc_start < len(work) && (work[enc_start] == ' ' || work[enc_start] == '\t' || work[enc_start] == '\r' || work[enc_start] == '\n') {
			enc_start += 1
		}
		// Skip single whitespace immediately following `eexec` when binary data starts with whitespace?
		//Wait: `_find_eexec_marker` returns index immediately after `eexec` + single delimiter byte!
		_t1_decrypt_eexec(work[eexec_pos:], &font.decrypted_buf) or_return
		if len(font.decrypted_buf) > 4 {
			_t1_parse_private(&font, font.decrypted_buf[4:]) or_return
		}
	}

	return font, .None
}

type1_destroy :: proc(font: ^Type1_Font) {
	if font == nil {
		return
	}
	delete(font.subrs)
	delete(font.charstrings)
	delete(font.decrypted_buf)
	delete(font.claro_buf)
	common.bounded_arena_destroy(&font.string_arena)
	font^ = {}
}

@(require_results)
type1_glyph_name_for_code :: proc "contextless" (font: ^Type1_Font, code: u8, override_enc: ^Encoding_Table = nil) -> string {
	if override_enc != nil {
		name := encoding_glyph_name(override_enc, code)
		if name != ".notdef" {
			return name
		}
	}
	if font == nil {
		return ".notdef"
	}
	name := font.encoding[code]
	return name if len(name) > 0 else ".notdef"
}

type1_extract_glyph_outline :: proc(font: ^Type1_Font, glyph_name: string, out: ^Outline) -> Font_Error {
	if font == nil || out == nil || len(glyph_name) == 0 {
		return .Invalid_Argument
	}
	outline_clear(out)

	state := _T1_State{
		font          = font,
		out           = out,
		ops_remaining = MAX_T1_OPS,
	}
	visited: [MAX_T1_SEAC_DEPTH]string
	return _t1_exec_glyph(&state, glyph_name, common.Vec2{0, 0}, true, visited[:0], 0)
}

// -----------------------------------------------------------------------------
// PFB Reassembly, eexec Decryption, and Dictionary Parsing
// -----------------------------------------------------------------------------

@(private="file", require_results)
_pfb_reassemble :: proc(data: []byte, out: ^[dynamic]u8) -> (res: []byte, err: Font_Error) {
	pos := u64(0)
	for pos < u64(len(data)) {
		marker := read_u8(data, pos) or_return
		if marker != 0x80 {
			return nil, .Corrupt_Header
		}
		seg_type := read_u8(data, pos + 1) or_return
		pos += 2
		if seg_type == 3 { // EOF segment
			break
		}
		if seg_type != 1 && seg_type != 2 {
			return nil, .Corrupt_Header
		}
		if pos + 4 > u64(len(data)) {
			return nil, .Truncated_Data
		}
		u := uint(pos)
		seg_len := u64(data[u]) | (u64(data[u + 1]) << 8) | (u64(data[u + 2]) << 16) | (u64(data[u + 3]) << 24)
		pos += 4
		chunk := subslice_u64(data, pos, seg_len) or_return
		if _, err := append(out, ..chunk); err != nil {
			return nil, .Out_Of_Budget
		}
		pos += seg_len
	}
	return out^[:], .None
}

@(private="file", require_results)
_find_eexec_marker :: proc "contextless" (data: []byte) -> int {
	needle := transmute([]u8)string("eexec")
	for i := 0; i + len(needle) < len(data); i += 1 {
		match := true
		for j in 0..<len(needle) {
			if data[i + j] != needle[j] {
				match = false
				break
			}
		}
		if !match {
			continue
		}
		// Must be preceded by whitespace (or start) and followed by whitespace
		if i > 0 && !_is_t1_ws(data[i - 1]) {
			continue
		}
		after := i + len(needle)
		if after < len(data) && _is_t1_ws(data[after]) {
			// Skip single whitespace delimiter (`\n`, `\r`, or space; handle `\r\n`).
			if data[after] == '\r' && after + 1 < len(data) && data[after + 1] == '\n' {
				return after + 2
			}
			return after + 1
		}
	}
	return -1
}

@(private="file", require_results)
_is_t1_ws :: proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == '\f' || b == 0
}

@(private="file", require_results)
_t1_decrypt_eexec :: proc(enc: []byte, out: ^[dynamic]u8) -> Font_Error {
	if len(enc) == 0 {
		return .Truncated_Data
	}

	// Auto-detect ASCII hex eexec vs binary eexec: check first 8 non-ws bytes.
	is_hex := true
	hex_checked := 0
	for b in enc {
		if _is_t1_ws(b) { continue }
		is_h := (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F')
		if !is_h {
			is_hex = false
			break
		}
		hex_checked += 1
		if hex_checked >= 8 { break }
	}
	if hex_checked < 8 {
		is_hex = false
	}

	r := u16(55665)
	if !is_hex {
		reserve(out, len(enc))
		for c in enc {
			p := c ~ u8(r >> 8)
			r = u16(((u32(c) + u32(r)) * 52845 + 22719) & 0xFFFF)
			if _, err := append(out, p); err != nil {
				return .Out_Of_Budget
			}
		}
		return .None
	}

	hi := true
	cur := u8(0)
	for b in enc {
		if _is_t1_ws(b) { continue }
		nib: u8
		switch b {
		case '0'..='9': nib = b - '0'
		case 'a'..='f': nib = b - 'a' + 10
		case 'A'..='F': nib = b - 'A' + 10
		case:
			// Trailing cleartext (`0000...` or `cleartomark`) reached
			return .None
		}
		if hi {
			cur = nib << 4
			hi = false
		} else {
			c := cur | nib
			p := c ~ u8(r >> 8)
			r = u16(((u32(c) + u32(r)) * 52845 + 22719) & 0xFFFF)
			if _, err := append(out, p); err != nil {
				return .Out_Of_Budget
			}
			hi = true
		}
	}
	return .None
}

@(private="file")
_t1_parse_claro :: proc(font: ^Type1_Font, claro: []byte) {
	pos := 0
	for pos < len(claro) {
		tok, next_p := _t1_next_token(claro, pos)
		pos = next_p
		if len(tok) == 0 {
			break
		}
		switch tok {
		case "/FontMatrix":
			// Parse [a b c d e f]
			nums: [6]f64
			n_cnt := 0
			for n_cnt < 6 && pos < len(claro) {
				t, np := _t1_next_token(claro, pos)
				pos = np
				if len(t) == 0 || t == "]" || t == "def" { break }
				if t == "[" || t == "{" { continue }
				if f, ok := strconv.parse_f64(t); ok {
					nums[n_cnt] = f
					n_cnt += 1
				}
			}
			if n_cnt == 6 {
				font.font_matrix = common.Matrix{nums[0], nums[1], nums[2], nums[3], nums[4], nums[5]}
			}
		case "/FontBBox":
			nums: [4]f64
			n_cnt := 0
			for n_cnt < 4 && pos < len(claro) {
				t, np := _t1_next_token(claro, pos)
				pos = np
				if len(t) == 0 || t == "}" || t == "]" || t == "def" { break }
				if t == "{" || t == "[" { continue }
				if f, ok := strconv.parse_f64(t); ok {
					nums[n_cnt] = f
					n_cnt += 1
				}
			}
			if n_cnt == 4 {
				font.font_bbox = common.rect_normalize(common.Rect{nums[0], nums[1], nums[2], nums[3]})
			}
		case "/Encoding":
			// Look for `StandardEncoding` or `dup <code> /<name> put` entries until `def`
			t, np := _t1_next_token(claro, pos)
			if t == "StandardEncoding" {
				pos = np
				for i in 0..<256 { font.encoding[i] = STANDARD_ENCODING[i] }
			} else {
				for pos < len(claro) {
					et, enp := _t1_next_token(claro, pos)
					pos = enp
					if len(et) == 0 || et == "def" { break }
					if et == "dup" {
						c_tok, p1 := _t1_next_token(claro, pos)
						n_tok, p2 := _t1_next_token(claro, p1)
						put_tok, p3 := _t1_next_token(claro, p2)
						if c_val, ok := strconv.parse_int(c_tok, 10); ok && c_val >= 0 && c_val < 256 && len(n_tok) > 1 && n_tok[0] == '/' {
							if cloned, cerr := common.arena_clone_string(&font.string_arena, n_tok[1:]); cerr == nil {
								font.encoding[c_val] = cloned
							}
						}
						if put_tok == "put" {
							pos = p3
						}
					}
				}
			}
		}
	}
}

@(private="file", require_results)
_t1_parse_private :: proc(font: ^Type1_Font, body: []byte) -> Font_Error {
	pos := 0
	for pos < len(body) {
		tok, next_p := _t1_next_token(body, pos)
		pos = next_p
		if len(tok) == 0 {
			break
		}
		switch tok {
		case "/lenIV":
			val_tok, np := _t1_next_token(body, pos)
			pos = np
			if v, ok := strconv.parse_int(val_tok, 10); ok && v >= -1 && v <= 16 {
				font.len_iv = i32(v)
			}
		case "/Subrs":
			cnt_tok, p1 := _t1_next_token(body, pos)
			arr_tok, p2 := _t1_next_token(body, p1)
			cnt, ok := strconv.parse_int(cnt_tok, 10)
			if !ok || cnt < 0 || cnt > MAX_T1_SUBRS || arr_tok != "array" {
				continue
			}
			pos = p2
			resize(&font.subrs, cnt)
			for pos < len(body) {
				st, sp1 := _t1_next_token(body, pos)
				if len(st) == 0 || st == "ND" || st == "|-" || st == "def" || st == "noaccess" || st == "readonly" || strings.has_prefix(st, "/") {
					if st == "/CharStrings" {
						break
					}
					pos = sp1
					if st == "ND" || st == "|-" || st == "def" {
						break
					}
					continue
				}
				if st == "dup" {
					idx_tok, ip := _t1_next_token(body, sp1)
					len_tok, lp := _t1_next_token(body, ip)
					rd_tok, rp := _t1_next_token(body, lp)
					sidx, ok_idx := strconv.parse_int(idx_tok, 10)
					slen, ok_len := strconv.parse_int(len_tok, 10)
					if ok_idx && ok_len && (rd_tok == "RD" || rd_tok == "-|") && slen >= 0 {
						// rp points right after RD/|-; skip exactly 1 delimiter byte
						data_start := rp + 1 if rp < len(body) else rp
						if sub, sub_err := subslice_u64(body, u64(data_start), u64(slen)); sub_err == .None {
							if sidx >= 0 && sidx < len(font.subrs) {
								font.subrs[sidx] = sub
							}
							pos = data_start + len(sub)
							continue
						}
					}
				}
				pos = sp1
			}
		case "/CharStrings":
			for pos < len(body) {
				nt, np1 := _t1_next_token(body, pos)
				if len(nt) == 0 || nt == "end" {
					pos = np1
					break
				}
				if nt[0] == '/' && len(nt) > 1 {
					len_tok, np2 := _t1_next_token(body, np1)
					rd_tok, np3 := _t1_next_token(body, np2)
					slen, ok_len := strconv.parse_int(len_tok, 10)
					if ok_len && (rd_tok == "RD" || rd_tok == "-|") && slen >= 0 {
						data_start := np3 + 1 if np3 < len(body) else np3
						if sub, sub_err := subslice_u64(body, u64(data_start), u64(slen)); sub_err == .None && len(font.charstrings) < MAX_T1_GLYPHS {
							if gname, cerr := common.arena_clone_string(&font.string_arena, nt[1:]); cerr == nil {
								font.charstrings[gname] = sub
							}
							pos = data_start + len(sub)
							continue
						}
					}
				}
				pos = np1
			}
		}
	}
	return .None
}

// Returns `(token, pos_immediately_after_token)` so `RD` knows exact single-byte delimiter boundary.
@(private="file", require_results)
_t1_next_token :: proc "contextless" (data: []byte, start: int) -> (tok: string, end_pos: int) {
	pos := start
	for pos < len(data) {
		b := data[pos]
		if b == '%' {
			for pos < len(data) && data[pos] != '\n' && data[pos] != '\r' {
				pos += 1
			}
			continue
		}
		if _is_t1_ws(b) {
			pos += 1
			continue
		}
		break
	}
	if pos >= len(data) {
		return "", pos
	}

	b := data[pos]
	if b == '[' || b == ']' || b == '{' || b == '}' {
		return string(data[pos:pos + 1]), pos + 1
	}
	if b == '(' {
		pos += 1
		s := pos
		depth := 1
		for pos < len(data) && depth > 0 {
			if data[pos] == '\\' && pos + 1 < len(data) {
				pos += 2
				continue
			}
			if data[pos] == '(' { depth += 1 }
			else if data[pos] == ')' {
				depth -= 1
				if depth == 0 { break }
			}
			pos += 1
		}
		res := string(data[s:pos])
		if pos < len(data) && data[pos] == ')' { pos += 1 }
		return res, pos
	}

	tok_start := pos
	if b == '/' {
		pos += 1
	}
	for pos < len(data) {
		c := data[pos]
		if _is_t1_ws(c) || c == '[' || c == ']' || c == '{' || c == '}' || c == '(' || c == ')' || c == '/' || c == '%' {
			break
		}
		pos += 1
	}
	return string(data[tok_start:pos]), pos
}

// -----------------------------------------------------------------------------
// Type 1 Charstring VM
// -----------------------------------------------------------------------------

@(private="file")
_T1_State :: struct {
	font:          ^Type1_Font,
	out:           ^Outline,
	stack:         [MAX_T1_STACK]f64,
	sp:            int,
	ps_stack:      [MAX_T1_PS_STACK]f64,
	ps_sp:         int,
	cur:           common.Vec2,
	sb:            common.Vec2,
	flex_pts:      [7]common.Vec2,
	flex_count:    int,
	in_flex:       bool,
	in_path:       bool,
	ops_remaining: int,
}

@(private="file", require_results)
_t1_decrypt_charstring :: proc(enc: []byte, len_iv: i32, out: []byte) -> (plain: []byte, ok: bool) {
	if len_iv < 0 {
		n := min(len(enc), len(out))
		copy(out[:n], enc[:n])
		return out[:n], len(enc) <= len(out)
	}
	if len(enc) < int(len_iv) || len(enc) > len(out) {
		return nil, false
	}
	r := u16(4330)
	for c, i in enc {
		p := c ~ u8(r >> 8)
		r = u16(((u32(c) + u32(r)) * 52845 + 22719) & 0xFFFF)
		out[i] = p
	}
	return out[int(len_iv):len(enc)], true
}

@(private="file", require_results)
_t1_exec_glyph :: proc(
	s: ^_T1_State,
	glyph_name: string,
	origin_offset: common.Vec2,
	set_width: bool,
	visited: []string,
	seac_depth: int,
) -> Font_Error {
	if seac_depth >= MAX_T1_SEAC_DEPTH {
		return .Cycle_Detected
	}
	for v in visited {
		if v == glyph_name {
			return .Cycle_Detected
		}
	}
	enc_cs, found := s.font.charstrings[glyph_name]
	if !found {
		return .Invalid_Glyph_Id
	}

	var_visited: [MAX_T1_SEAC_DEPTH]string
	copy(var_visited[:], visited)
	var_visited[len(visited)] = glyph_name
	next_visited := var_visited[:len(visited) + 1]

	plain_buf: [16384]u8
	cs, dec_ok := _t1_decrypt_charstring(enc_cs, s.font.len_iv, plain_buf[:])
	if !dec_ok {
		return .Truncated_Data
	}

	s.cur = origin_offset
	s.sb  = origin_offset
	s.sp  = 0
	s.ps_sp = 0
	s.flex_count = 0
	s.in_flex = false
	s.in_path = false

	return _t1_exec_stream(s, cs, set_width, next_visited, seac_depth, 0)
}

@(private="file", require_results)
_t1_exec_stream :: proc(
	s: ^_T1_State,
	code: []byte,
	set_width: bool,
	visited: []string,
	seac_depth: int,
	subr_depth: int,
) -> Font_Error {
	if subr_depth > MAX_T1_SUBR_DEPTH {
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
			if s.sp >= MAX_T1_STACK { return .Stack_Overflow }
			s.stack[s.sp] = f64(i32(b0) - 139)
			s.sp += 1
			pos += 1
			continue
		}
		if b0 >= 247 && b0 <= 250 {
			if pos + 1 >= len(code) { return .Truncated_Data }
			if s.sp >= MAX_T1_STACK { return .Stack_Overflow }
			s.stack[s.sp] = f64((i32(b0) - 247) * 256 + i32(code[pos + 1]) + 108)
			s.sp += 1
			pos += 2
			continue
		}
		if b0 >= 251 && b0 <= 254 {
			if pos + 1 >= len(code) { return .Truncated_Data }
			if s.sp >= MAX_T1_STACK { return .Stack_Overflow }
			s.stack[s.sp] = f64(-(i32(b0) - 251) * 256 - i32(code[pos + 1]) - 108)
			s.sp += 1
			pos += 2
			continue
		}
		if b0 == 255 {
			if pos + 4 >= len(code) { return .Truncated_Data }
			if s.sp >= MAX_T1_STACK { return .Stack_Overflow }
			v := i32((u32(code[pos + 1]) << 24) | (u32(code[pos + 2]) << 16) | (u32(code[pos + 3]) << 8) | u32(code[pos + 4]))
			s.stack[s.sp] = f64(v)
			s.sp += 1
			pos += 5
			continue
		}

		pos += 1
		switch b0 {
		case 1, 3: // hstem, vstem
			if s.sp < 2 { return .Stack_Underflow }
			s.sp = 0
		case 13: // hsbw: sbx wx
			if s.sp < 2 { return .Stack_Underflow }
			sbx := s.stack[s.sp - 2]
			wx  := s.stack[s.sp - 1]
			s.sp = 0
			s.cur.x = s.sb.x + sbx
			s.cur.y = s.sb.y
			if set_width {
				s.out.advance_width = wx
				s.out.lsb = sbx
			}
		case 21: // rmoveto
			if s.sp < 2 { return .Stack_Underflow }
			dx := s.stack[s.sp - 2]
			dy := s.stack[s.sp - 1]
			s.sp = 0
			s.cur.x += dx
			s.cur.y += dy
			if s.in_flex {
				if s.flex_count < 7 {
					s.flex_pts[s.flex_count] = s.cur
					s.flex_count += 1
				}
			} else {
				outline_move_to(s.out, s.cur) or_return
				s.in_path = true
			}
		case 22: // hmoveto
			if s.sp < 1 { return .Stack_Underflow }
			dx := s.stack[s.sp - 1]
			s.sp = 0
			s.cur.x += dx
			if s.in_flex {
				if s.flex_count < 7 {
					s.flex_pts[s.flex_count] = s.cur
					s.flex_count += 1
				}
			} else {
				outline_move_to(s.out, s.cur) or_return
				s.in_path = true
			}
		case 4: // vmoveto
			if s.sp < 1 { return .Stack_Underflow }
			dy := s.stack[s.sp - 1]
			s.sp = 0
			s.cur.y += dy
			if s.in_flex {
				if s.flex_count < 7 {
					s.flex_pts[s.flex_count] = s.cur
					s.flex_count += 1
				}
			} else {
				outline_move_to(s.out, s.cur) or_return
				s.in_path = true
			}
		case 5: // rlineto
			if s.sp < 2 { return .Stack_Underflow }
			s.cur.x += s.stack[s.sp - 2]
			s.cur.y += s.stack[s.sp - 1]
			s.sp = 0
			outline_line_to(s.out, s.cur) or_return
			s.in_path = true
		case 6: // hlineto
			if s.sp < 1 { return .Stack_Underflow }
			s.cur.x += s.stack[s.sp - 1]
			s.sp = 0
			outline_line_to(s.out, s.cur) or_return
			s.in_path = true
		case 7: // vlineto
			if s.sp < 1 { return .Stack_Underflow }
			s.cur.y += s.stack[s.sp - 1]
			s.sp = 0
			outline_line_to(s.out, s.cur) or_return
			s.in_path = true
		case 8: // rrcurveto
			if s.sp < 6 { return .Stack_Underflow }
			_t1_rel_cubic(s, s.stack[0], s.stack[1], s.stack[2], s.stack[3], s.stack[4], s.stack[5]) or_return
			s.sp = 0
			s.in_path = true
		case 30: // vhcurveto: dy1 dx2 dy2 dx3
			if s.sp < 4 { return .Stack_Underflow }
			_t1_rel_cubic(s, 0, s.stack[0], s.stack[1], s.stack[2], s.stack[3], 0) or_return
			s.sp = 0
			s.in_path = true
		case 31: // hvcurveto: dx1 dx2 dy2 dy3
			if s.sp < 4 { return .Stack_Underflow }
			_t1_rel_cubic(s, s.stack[0], 0, s.stack[1], s.stack[2], 0, s.stack[3]) or_return
			s.sp = 0
			s.in_path = true
		case 9: // closepath
			outline_close(s.out) or_return
			s.in_path = false
			s.sp = 0
		case 10: // callsubr
			if s.sp < 1 { return .Stack_Underflow }
			s.sp -= 1
			idx := int(s.stack[s.sp])
			if idx < 0 || idx >= len(s.font.subrs) { return .Invalid_Index }
			sub_enc := s.font.subrs[idx]
			if len(sub_enc) == 0 { continue }
			sub_plain: [8192]u8
			sub_cs, dec_ok := _t1_decrypt_charstring(sub_enc, s.font.len_iv, sub_plain[:])
			if !dec_ok { return .Truncated_Data }
			_t1_exec_stream(s, sub_cs, set_width, visited, seac_depth, subr_depth + 1) or_return
		case 11: // return
			return .None
		case 14: // endchar
			if s.in_path { outline_close(s.out) or_return }
			s.in_path = false
			s.sp = 0
			return .None

		case 12:
			if pos >= len(code) { return .Truncated_Data }
			esc := code[pos]
			pos += 1
			switch esc {
			case 0, 1, 2: // dotsection, vstem3, hstem3
				s.sp = 0
			case 6: // seac: asb adx ady bchar achar
				if s.sp < 5 { return .Stack_Underflow }
				asb    := s.stack[s.sp - 5]
				adx    := s.stack[s.sp - 4]
				ady    := s.stack[s.sp - 3]
				b_code := int(s.stack[s.sp - 2])
				a_code := int(s.stack[s.sp - 1])
				s.sp = 0
				if b_code >= 0 && b_code < 256 && a_code >= 0 && a_code < 256 {
					b_name := STANDARD_ENCODING[b_code]
					a_name := STANDARD_ENCODING[a_code]
					_t1_exec_glyph(s, b_name, s.sb, false, visited, seac_depth + 1) or_return
					_t1_exec_glyph(s, a_name, common.Vec2{s.sb.x + adx - asb, s.sb.y + ady}, false, visited, seac_depth + 1) or_return
				}
				return .None
			case 7: // sbw: sbx sby wx wy
				if s.sp < 4 { return .Stack_Underflow }
				sbx, sby := s.stack[0], s.stack[1]
				wx       := s.stack[2]
				s.sp = 0
				s.cur = common.Vec2{s.sb.x + sbx, s.sb.y + sby}
				if set_width {
					s.out.advance_width = wx
					s.out.lsb = sbx
				}
			case 12: // div
				if s.sp < 2 { return .Stack_Underflow }
				s.sp -= 1
				if s.stack[s.sp] == 0 { return .Division_By_Zero }
				s.stack[s.sp - 1] /= s.stack[s.sp]
			case 16: // callothersubr: arg1..argn n othersubr#
				if s.sp < 2 { return .Stack_Underflow }
				subr_num := int(s.stack[s.sp - 1])
				n_args   := int(s.stack[s.sp - 2])
				s.sp -= 2
				if n_args < 0 || n_args > s.sp { return .Stack_Underflow }
				// Push args in reverse onto ps_stack for `pop`
				for k := 0; k < n_args; k += 1 {
					if s.ps_sp < MAX_T1_PS_STACK {
						s.ps_stack[s.ps_sp] = s.stack[s.sp - 1 - k]
						s.ps_sp += 1
					}
				}
				s.sp -= n_args
				switch subr_num {
				case 1: // begin flex
					s.in_flex = true
					s.flex_count = 0
				case 2: // flex point (already captured via rmoveto)
				case 0: // end flex
					if s.in_flex && s.flex_count == 7 {
						outline_cubic_to(s.out, s.flex_pts[1], s.flex_pts[2], s.flex_pts[3]) or_return
						outline_cubic_to(s.out, s.flex_pts[4], s.flex_pts[5], s.flex_pts[6]) or_return
						s.cur = s.flex_pts[6]
						s.in_path = true
					}
					s.in_flex = false
					s.flex_count = 0
					if s.ps_sp >= 2 {
						// Return final x, y on ps_stack as Type 1 spec expects
						s.ps_sp = 2
						s.ps_stack[0] = s.cur.y
						s.ps_stack[1] = s.cur.x
					}
				}
			case 17: // pop (from ps_stack to charstring stack)
				if s.sp >= MAX_T1_STACK { return .Stack_Overflow }
				if s.ps_sp > 0 {
					s.ps_sp -= 1
					s.stack[s.sp] = s.ps_stack[s.ps_sp]
				} else {
					s.stack[s.sp] = 0
				}
				s.sp += 1
			case 33: // setcurrentpoint
				if s.sp < 2 { return .Stack_Underflow }
				s.cur = common.Vec2{s.stack[s.sp - 2], s.stack[s.sp - 1]}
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

@(private="file", require_results)
_t1_rel_cubic :: proc(s: ^_T1_State, dx1, dy1, dx2, dy2, dx3, dy3: f64) -> Font_Error {
	c1 := common.Vec2{s.cur.x + dx1, s.cur.y + dy1}
	c2 := common.Vec2{c1.x + dx2, c1.y + dy2}
	p  := common.Vec2{c2.x + dx3, c2.y + dy3}
	s.cur = p
	return outline_cubic_to(s.out, c1, c2, p)
}
