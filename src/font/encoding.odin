package haydee_font

import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import common "../common"

// ISO 32000-1 §9.10 & Annex D encodings, Adobe Glyph List / ZapfDingbats mappings,
// and a strictly iterative, bounded CMap / ToUnicode parser.

MAX_CMAP_BRACKET_DEPTH :: 128
DEFAULT_CMAP_MAX_TOKENS :: u64(2_000_000)
MAX_CMAP_RANGES         :: 262_144

Encoding_Kind :: enum u8 {
	Standard = 0,
	WinAnsi,
	MacRoman,
	PDFDoc,
	Symbol,
	ZapfDingbats,
}

Encoding_Table :: struct {
	kind:  Encoding_Kind,
	names: [256]string,
}

encoding_init :: proc(enc: ^Encoding_Table, kind: Encoding_Kind) {
	enc.kind = kind
	switch kind {
	case .Standard:
		for i in 0..<256 { enc.names[i] = STANDARD_ENCODING[i] }
	case .WinAnsi:
		for i in 0..<256 { enc.names[i] = WINANSI_ENCODING[i] }
	case .MacRoman:
		for i in 0..<256 { enc.names[i] = MACROMAN_ENCODING[i] }
	case .PDFDoc:
		for i in 0..<256 { enc.names[i] = PDFDOC_ENCODING[i] }
	case .Symbol:
		for i in 0..<256 { enc.names[i] = SYMBOL_ENCODING[i] }
	case .ZapfDingbats:
		for i in 0..<256 { enc.names[i] = ZAPF_DINGBATS_ENCODING[i] }
	}
}

encoding_set_difference :: proc(enc: ^Encoding_Table, code: u8, glyph_name: string) {
	if enc == nil {
		return
	}
	enc.names[code] = glyph_name
}

@(require_results)
encoding_glyph_name :: proc "contextless" (enc: ^Encoding_Table, code: u8) -> string {
	if enc == nil {
		return ".notdef"
	}
	name := enc.names[code]
	return name if len(name) > 0 else ".notdef"
}

@(require_results)
encoding_code_to_rune :: proc(kind: Encoding_Kind, code: u8) -> (r: rune, ok: bool) {
	name: string
	switch kind {
	case .Standard:     name = STANDARD_ENCODING[code]
	case .WinAnsi:      name = WINANSI_ENCODING[code]
	case .MacRoman:     name = MACROMAN_ENCODING[code]
	case .PDFDoc:       name = PDFDOC_ENCODING[code]
	case .Symbol:       name = SYMBOL_ENCODING[code]
	case .ZapfDingbats: name = ZAPF_DINGBATS_ENCODING[code]
	}
	if len(name) == 0 || name == ".notdef" {
		return 0, false
	}
	var_buf: [8]rune
	n := glyph_name_to_runes(name, var_buf[:])
	if n > 0 {
		return var_buf[0], true
	}
	return 0, false
}

// -----------------------------------------------------------------------------
// Adobe Glyph List, ZapfDingbats, and Unicode-Safe `uniXXXX` / `uXXXXX` Parser
// -----------------------------------------------------------------------------

// Converts an Adobe/PDF glyph name to Unicode runes into `out`, returning the count written.
// Immune to multi-byte UTF-8 names (e.g. `glifo_uni` hostile inputs).
@(require_results)
glyph_name_to_runes :: proc(name: string, out: []rune) -> int {
	if len(name) == 0 || name == ".notdef" || len(out) == 0 {
		return 0
	}

	// Strip AGL variant suffix after '.' (unless name starts with '.').
	base := name
	if dot_idx := strings.index_byte(base, '.'); dot_idx > 0 {
		base = base[:dot_idx]
	}
	if len(base) == 0 {
		return 0
	}

	// Split ligatures on '_' into components.
	if strings.index_byte(base, '_') >= 0 {
		written := 0
		rest := base
		for len(rest) > 0 && written < len(out) {
			sep := strings.index_byte(rest, '_')
			part := rest if sep < 0 else rest[:sep]
			written += _single_glyph_name_to_runes(part, out[written:])
			if sep < 0 {
				break
			}
			rest = rest[sep + 1:]
		}
		return written
	}

	return _single_glyph_name_to_runes(base, out)
}

@(private="file", require_results)
_single_glyph_name_to_runes :: proc(part: string, out: []rune) -> int {
	if len(part) == 0 || len(out) == 0 {
		return 0
	}
	// Check explicit AGL & ZapfDingbats dictionaries first.
	if r, ok := _lookup_agl_or_dingbat(part); ok {
		out[0] = r
		return 1
	}

	// Standard Adobe Glyph List `afiiNNNNN` names (Cyrillic, Hebrew, Arabic, symbols).
	if r, ok := _lookup_afii_name(part); ok {
		out[0] = r
		return 1
	}

	// AGL §2: `uniXXXX...` (strictly ASCII hex multiples of 4, non-surrogate).
	if len(part) >= 7 && part[:3] == "uni" {
		hex_part := part[3:]
		if len(hex_part) % 4 == 0 && _is_all_ascii_hex(hex_part) {
			written := 0
			for i := 0; i < len(hex_part) && written < len(out); i += 4 {
				cp, ok := _parse_hex_u32(hex_part[i:i + 4])
				if !ok || (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x10FFFF {
					return 0
				}
				out[written] = rune(cp)
				written += 1
			}
			return written
		}
	}

	// AGL §2: `uXXXX`..`uXXXXXX` (4 to 6 strict ASCII hex digits, non-surrogate).
	if len(part) >= 5 && len(part) <= 7 && part[0] == 'u' {
		hex_part := part[1:]
		if _is_all_ascii_hex(hex_part) {
			cp, ok := _parse_hex_u32(hex_part)
			if ok && !(cp >= 0xD800 && cp <= 0xDFFF) && cp <= 0x10FFFF {
				out[0] = rune(cp)
				return 1
			}
		}
	}

	// Single ASCII letter fallback if needed? No: AGL covers A-Z, a-z, digits, etc.
	return 0
}

@(private="file", require_results)
_is_all_ascii_hex :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for b in transmute([]u8)s {
		is_hex := (b >= '0' && b <= '9') || (b >= 'A' && b <= 'F') || (b >= 'a' && b <= 'f')
		if !is_hex {
			return false
		}
	}
	return true
}

@(private="file", require_results)
_parse_hex_u32 :: proc "contextless" (s: string) -> (val: u32, ok: bool) {
	if len(s) == 0 || len(s) > 8 {
		return 0, false
	}
	acc := u32(0)
	for b in transmute([]u8)s {
		d: u32
		switch b {
		case '0'..='9': d = u32(b - '0')
		case 'A'..='F': d = u32(b - 'A' + 10)
		case 'a'..='f': d = u32(b - 'a' + 10)
		case: return 0, false
		}
		acc = (acc << 4) | d
	}
	return acc, true
}

// -----------------------------------------------------------------------------
// Strictly Iterative Bounded CMap / ToUnicode Parser
// -----------------------------------------------------------------------------

CMap_Writing_Mode :: enum u8 {
	Horizontal = 0,
	Vertical   = 1,
}

Code_Space_Range :: struct {
	lo:     [4]u8,
	hi:     [4]u8,
	lo_val: u64,
	hi_val: u64,
	len:    u8,
	seq:    u32,
}

CID_Range :: struct {
	lo:        u64,
	hi:        u64,
	code_len:  u8,
	start_cid: u32,
	seq:       u32,
}

BF_Range :: struct {
	lo:           u64,
	hi:           u64,
	code_len:     u8,
	is_array:     bool,
	base_utf16:   []u16,
	array_offset: u32,
	array_count:  u32,
	seq:          u32,
}

_Code_Space_Bucket :: struct {
	items:  [dynamic]Code_Space_Range,
	max_hi: [dynamic]u64,
}

_CID_Bucket :: struct {
	items:   [dynamic]CID_Range,
	max_hi:  [dynamic]u64,
	max_seq: [dynamic]u32,
}

_BF_Bucket :: struct {
	items:   [dynamic]BF_Range,
	max_hi:  [dynamic]u64,
	max_seq: [dynamic]u32,
}

CMap_Table :: struct {
	name:           string,
	wmode:          CMap_Writing_Mode,
	is_identity:    bool,
	codespaces:     [dynamic]Code_Space_Range,
	cid_ranges:     [dynamic]CID_Range,
	notdef_ranges:  [dynamic]CID_Range,
	bf_ranges:      [dynamic]BF_Range,
	cs_by_len:      [5]_Code_Space_Bucket,
	cid_by_len:     [9]_CID_Bucket,
	bf_by_len:      [9]_BF_Bucket,
	next_seq:       u32,
	bf_array_pool:  [dynamic][]u16,
	bf_utf16_arena: common.Bounded_Arena,
}

cmap_init_identity :: proc(cm: ^CMap_Table, vertical := false, allocator := context.allocator) -> Font_Error {
	cm^ = {}
	cm.name = "Identity-V" if vertical else "Identity-H"
	cm.wmode = .Vertical if vertical else .Horizontal
	cm.is_identity = true
	cm.codespaces = make([dynamic]Code_Space_Range, allocator)
	cm.cid_ranges = make([dynamic]CID_Range, allocator)
	cm.notdef_ranges = make([dynamic]CID_Range, allocator)
	cm.bf_ranges = make([dynamic]BF_Range, allocator)
	cm.bf_array_pool = make([dynamic][]u16, allocator)
	for k in 0..<len(cm.cs_by_len) {
		cm.cs_by_len[k].items = make([dynamic]Code_Space_Range, allocator)
		cm.cs_by_len[k].max_hi = make([dynamic]u64, allocator)
	}
	for k in 0..<len(cm.cid_by_len) {
		cm.cid_by_len[k].items = make([dynamic]CID_Range, allocator)
		cm.cid_by_len[k].max_hi = make([dynamic]u64, allocator)
		cm.cid_by_len[k].max_seq = make([dynamic]u32, allocator)
	}
	for k in 0..<len(cm.bf_by_len) {
		cm.bf_by_len[k].items = make([dynamic]BF_Range, allocator)
		cm.bf_by_len[k].max_hi = make([dynamic]u64, allocator)
		cm.bf_by_len[k].max_seq = make([dynamic]u32, allocator)
	}
	cs := Code_Space_Range{
		lo     = {0x00, 0x00, 0, 0},
		hi     = {0xFF, 0xFF, 0, 0},
		lo_val = 0x0000,
		hi_val = 0xFFFF,
		len    = 2,
		seq    = 0,
	}
	if _, err := append(&cm.codespaces, cs); err != nil {
		cmap_destroy(cm)
		return .Out_Of_Budget
	}
	_cmap_build_indices(cm)
	return .None
}

@(private="package")
_cmap_init_empty :: proc(
	cm: ^CMap_Table,
	name: string,
	wmode: CMap_Writing_Mode,
	is_identity := false,
	arena_cap := 64 * 1024,
	allocator := context.allocator,
) -> Font_Error {
	cm^ = {}
	cm.name = name
	cm.wmode = wmode
	cm.is_identity = is_identity
	cm.codespaces = make([dynamic]Code_Space_Range, allocator)
	cm.cid_ranges = make([dynamic]CID_Range, allocator)
	cm.notdef_ranges = make([dynamic]CID_Range, allocator)
	cm.bf_ranges = make([dynamic]BF_Range, allocator)
	cm.bf_array_pool = make([dynamic][]u16, allocator)
	for k in 0..<len(cm.cs_by_len) {
		cm.cs_by_len[k].items = make([dynamic]Code_Space_Range, allocator)
		cm.cs_by_len[k].max_hi = make([dynamic]u64, allocator)
	}
	for k in 0..<len(cm.cid_by_len) {
		cm.cid_by_len[k].items = make([dynamic]CID_Range, allocator)
		cm.cid_by_len[k].max_hi = make([dynamic]u64, allocator)
		cm.cid_by_len[k].max_seq = make([dynamic]u32, allocator)
	}
	for k in 0..<len(cm.bf_by_len) {
		cm.bf_by_len[k].items = make([dynamic]BF_Range, allocator)
		cm.bf_by_len[k].max_hi = make([dynamic]u64, allocator)
		cm.bf_by_len[k].max_seq = make([dynamic]u32, allocator)
	}
	if arena_cap > 0 {
		if err := common.bounded_arena_init(&cm.bf_utf16_arena, uint(arena_cap), single_thread = true); err != nil {
			cmap_destroy(cm)
			return .Out_Of_Budget
		}
	}
	return .None
}

@(private="package")
_cmap_add_codespace :: proc(cm: ^CMap_Table, lo_bytes, hi_bytes: []u8) -> Font_Error {
	if cm == nil || len(lo_bytes) == 0 || len(lo_bytes) != len(hi_bytes) || len(lo_bytes) > 4 {
		return .Invalid_Argument
	}
	if len(cm.codespaces) >= MAX_CMAP_RANGES {
		return .Out_Of_Budget
	}
	var_lo, var_hi: [4]u8
	lo_val, hi_val := u64(0), u64(0)
	for i in 0..<len(lo_bytes) {
		if lo_bytes[i] > hi_bytes[i] {
			return .Invalid_Argument
		}
		var_lo[i] = lo_bytes[i]
		var_hi[i] = hi_bytes[i]
		lo_val = (lo_val << 8) | u64(lo_bytes[i])
		hi_val = (hi_val << 8) | u64(hi_bytes[i])
	}
	seq := cm.next_seq
	cm.next_seq += 1
	if _, err := append(&cm.codespaces, Code_Space_Range{
		lo     = var_lo,
		hi     = var_hi,
		lo_val = lo_val,
		hi_val = hi_val,
		len    = u8(len(lo_bytes)),
		seq    = seq,
	}); err != nil {
		return .Out_Of_Budget
	}
	return .None
}

@(private="package")
_cmap_add_cid_range :: proc(cm: ^CMap_Table, lo, hi: u64, code_len: u8, start_cid: u32) -> Font_Error {
	if cm == nil || code_len < 1 || code_len > 8 || lo > hi {
		return .Invalid_Argument
	}
	if len(cm.cid_ranges) >= MAX_CMAP_RANGES {
		return .Out_Of_Budget
	}
	seq := cm.next_seq
	cm.next_seq += 1
	if _, err := append(&cm.cid_ranges, CID_Range{
		lo        = lo,
		hi        = hi,
		code_len  = code_len,
		start_cid = start_cid,
		seq       = seq,
	}); err != nil {
		return .Out_Of_Budget
	}
	return .None
}

@(private="package")
_cmap_add_bf_range_base :: proc(cm: ^CMap_Table, lo, hi: u64, code_len: u8, base_u16: u16) -> Font_Error {
	if cm == nil || code_len < 1 || code_len > 8 || lo > hi {
		return .Invalid_Argument
	}
	if len(cm.bf_ranges) >= MAX_CMAP_RANGES {
		return .Out_Of_Budget
	}
	dst, aerr := common.arena_make_slice(&cm.bf_utf16_arena, []u16, 1)
	if aerr != nil {
		return .Out_Of_Budget
	}
	dst[0] = base_u16
	seq := cm.next_seq
	cm.next_seq += 1
	if _, err := append(&cm.bf_ranges, BF_Range{
		lo         = lo,
		hi         = hi,
		code_len   = code_len,
		base_utf16 = dst,
		seq        = seq,
	}); err != nil {
		return .Out_Of_Budget
	}
	return .None
}

cmap_destroy :: proc(cm: ^CMap_Table) {
	if cm == nil {
		return
	}
	delete(cm.codespaces)
	delete(cm.cid_ranges)
	delete(cm.notdef_ranges)
	delete(cm.bf_ranges)
	for &b in cm.cs_by_len {
		delete(b.items)
		delete(b.max_hi)
	}
	for &b in cm.cid_by_len {
		delete(b.items)
		delete(b.max_hi)
		delete(b.max_seq)
	}
	for &b in cm.bf_by_len {
		delete(b.items)
		delete(b.max_hi)
		delete(b.max_seq)
	}
	delete(cm.bf_array_pool)
	common.bounded_arena_destroy(&cm.bf_utf16_arena)
	cm^ = {}
}

// Parses a CMap or ToUnicode stream strictly iteratively using a token budget and bounded nesting depth.
// Never recurses on `{`, `[`, or `<<`; stores ranges as intervals without expanding giant spans.
cmap_parse :: proc(
	cm: ^CMap_Table,
	data: []byte,
	max_tokens: u64 = DEFAULT_CMAP_MAX_TOKENS,
	allocator := context.allocator,
) -> Font_Error {
	_cmap_init_empty(cm, "", .Horizontal, is_identity = false, arena_cap = 4 * 1024 * 1024, allocator = allocator) or_return
	err := _cmap_parse_into(cm, data, max_tokens, resolve_usecmap = true, build_indices = true)
	if err != .None {
		cmap_destroy(cm)
	}
	return err
}

@(private="package")
_cmap_parse_into :: proc(
	cm: ^CMap_Table,
	data: []byte,
	max_tokens: u64 = DEFAULT_CMAP_MAX_TOKENS,
	resolve_usecmap := true,
	build_indices := true,
) -> Font_Error {
	br: common.Budget_Reader
	common.budget_reader_init_slice(&br, data, max_output_bytes = u64(len(data)) + 1, max_tokens = max_tokens)

	lex := _CMap_Lexer{
		data = data,
		br   = &br,
	}

	brace_depth := 0
	bracket_depth := 0
	dict_depth := 0
	prev_tokens: [4]_CMap_Token
	prev_count := 0

	for {
		tok, terr := _cmap_next_token(&lex)
		if terr != .None {
			return terr
		}
		if tok.kind == .EOF {
			break
		}

		switch tok.kind {
		case .LBrace:
			brace_depth += 1
			if brace_depth > MAX_CMAP_BRACKET_DEPTH {
				return .Stack_Overflow
			}
			continue
		case .RBrace:
			if brace_depth > 0 {
				brace_depth -= 1
			}
			continue
		case .LBracket:
			bracket_depth += 1
			if bracket_depth > MAX_CMAP_BRACKET_DEPTH {
				return .Stack_Overflow
			}
			continue
		case .RBracket:
			if bracket_depth > 0 {
				bracket_depth -= 1
			}
			continue
		case .DictBegin:
			dict_depth += 1
			if dict_depth > MAX_CMAP_BRACKET_DEPTH {
				return .Stack_Overflow
			}
			continue
		case .DictEnd:
			if dict_depth > 0 {
				dict_depth -= 1
			}
			continue
		case .EOF:
			break
		case .Word, .Name, .Hex, .Number, .String:
		}

		if tok.kind == .Word {
			switch tok.text {
			case "usecmap":
				if resolve_usecmap && prev_count >= 1 && prev_tokens[prev_count - 1].kind == .Name {
					base_name := prev_tokens[prev_count - 1].text
					if cjk_cmap_is_predefined(base_name) {
						if _, perr := _cjk_cmap_populate(cm, base_name, init_empty = false, build_indices = false); perr != .None {
							return perr
						}
					}
				}
				prev_count = 0
				continue
			case "begincodespacerange":
				count := _last_u64(prev_tokens[:prev_count], 0)
				_parse_codespace_ranges(cm, &lex, count) or_return
				prev_count = 0
				continue
			case "begincidchar":
				count := _last_u64(prev_tokens[:prev_count], 0)
				_parse_cid_chars(cm, &lex, count) or_return
				prev_count = 0
				continue
			case "begincidrange":
				count := _last_u64(prev_tokens[:prev_count], 0)
				_parse_cid_ranges(cm, &lex, count) or_return
				prev_count = 0
				continue
			case "beginnotdefchar":
				count := _last_u64(prev_tokens[:prev_count], 0)
				_parse_notdef_chars(cm, &lex, count) or_return
				prev_count = 0
				continue
			case "beginnotdefrange":
				count := _last_u64(prev_tokens[:prev_count], 0)
				_parse_notdef_ranges(cm, &lex, count) or_return
				prev_count = 0
				continue
			case "beginbfchar":
				count := _last_u64(prev_tokens[:prev_count], 0)
				_parse_bf_chars(cm, &lex, count) or_return
				prev_count = 0
				continue
			case "beginbfrange":
				count := _last_u64(prev_tokens[:prev_count], 0)
				_parse_bf_ranges(cm, &lex, count) or_return
				prev_count = 0
				continue
			case "def":
				if prev_count >= 2 && prev_tokens[prev_count - 2].kind == .Name {
					key := prev_tokens[prev_count - 2].text
					val := prev_tokens[prev_count - 1]
					if key == "WMode" && val.kind == .Number {
						cm.wmode = .Vertical if val.num == 1 else .Horizontal
					}
				}
				prev_count = 0
				continue
			case "endcmap":
				if build_indices {
					_cmap_build_indices(cm)
				}
				return .None
			}
		}

		if prev_count < len(prev_tokens) {
			prev_tokens[prev_count] = tok
			prev_count += 1
		} else {
			prev_tokens[0] = prev_tokens[1]
			prev_tokens[1] = prev_tokens[2]
			prev_tokens[2] = prev_tokens[3]
			prev_tokens[3] = tok
		}
	}

	if build_indices {
		_cmap_build_indices(cm)
	}
	return .None
}

// Looks up a CID from a raw encoded byte stream starting at `input[pos:]` in O(log N).
// Returns (cid, bytes_consumed, found).
@(require_results)
cmap_next_cid :: proc "contextless" (cm: ^CMap_Table, input: []byte) -> (cid: u32, consumed: int, ok: bool) {
	if cm == nil || len(input) == 0 {
		return 0, 0, false
	}

	if cm.is_identity {
		if len(input) < 2 {
			return 0, len(input), false
		}
		return (u32(input[0]) << 8) | u32(input[1]), 2, true
	}

	code_len := 0
	code_val := u64(0)
	max_k := min(4, len(input))
	acc := u64(0)
	for k := 1; k <= max_k; k += 1 {
		acc = (acc << 8) | u64(input[k - 1])
		b := &cm.cs_by_len[k]
		if len(b.items) > 0 && _codespace_match_tree(b, input[:k], acc) {
			code_len = k
			code_val = acc
			break
		}
	}
	if code_len == 0 {
		return 0, 1, false
	}

	if r, found := _cid_lookup_tree(&cm.cid_by_len[code_len], code_val); found {
		delta := code_val - r.lo
		if delta <= u64(max(u32) - r.start_cid) {
			return r.start_cid + u32(delta), code_len, true
		}
		return 0, code_len, false
	}
	// ISO 32000-1 §9.7.6.2: fallback to notdefchar / notdefrange (constant CID, no increment).
	for i := len(cm.notdef_ranges) - 1; i >= 0; i -= 1 {
		nr := cm.notdef_ranges[i]
		if int(nr.code_len) == code_len && code_val >= nr.lo && code_val <= nr.hi {
			return nr.start_cid, code_len, true
		}
	}
	return 0, code_len, false
}

// Looks up Unicode UTF-8 text for a character code byte sequence using ToUnicode `bfchar`/`bfrange` in O(log N).
@(require_results)
cmap_lookup_unicode :: proc(cm: ^CMap_Table, code: []byte, out_runes: []rune) -> (count: int, found: bool) {
	if cm == nil || len(code) == 0 || len(code) > 8 || len(out_runes) == 0 {
		return 0, false
	}
	code_val := u64(0)
	for b in code {
		code_val = (code_val << 8) | u64(b)
	}
	r, ok := _bf_lookup_tree(&cm.bf_by_len[len(code)], code_val)
	if !ok {
		return 0, false
	}
	offset := code_val - r.lo
	if r.is_array {
		if offset >= u64(r.array_count) {
			return 0, false
		}
		pool_idx := r.array_offset + u32(offset)
		if int(pool_idx) >= len(cm.bf_array_pool) {
			return 0, false
		}
		u16_seq := cm.bf_array_pool[pool_idx]
		return _utf16_to_runes(u16_seq, 0, out_runes), true
	}
	return _utf16_to_runes(r.base_utf16, offset, out_runes), true
}

// -----------------------------------------------------------------------------
// CMap Internal Lexer & Section Parsers
// -----------------------------------------------------------------------------

@(private="file")
_CMap_Token_Kind :: enum u8 {
	EOF = 0,
	Word,
	Name,
	Hex,
	Number,
	String,
	LBrace,
	RBrace,
	LBracket,
	RBracket,
	DictBegin,
	DictEnd,
}

@(private="file")
_CMap_Token :: struct {
	kind: _CMap_Token_Kind,
	text: string,
	num:  i64,
}

@(private="file")
_CMap_Lexer :: struct {
	data: []byte,
	pos:  int,
	br:   ^common.Budget_Reader,
}

@(private="file", require_results)
_cmap_next_token :: proc(l: ^_CMap_Lexer) -> (tok: _CMap_Token, err: Font_Error) {
	for {
		// Skip whitespace and `%` comments.
		for l.pos < len(l.data) {
			b := l.data[l.pos]
			if b == '%' {
				for l.pos < len(l.data) && l.data[l.pos] != '\n' && l.data[l.pos] != '\r' {
					l.pos += 1
				}
				continue
			}
			if b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\f' || b == 0 {
				l.pos += 1
				continue
			}
			break
		}
		if l.pos >= len(l.data) {
			return _CMap_Token{kind = .EOF}, .None
		}

		if common.budget_reader_consume_tokens(l.br, 1) != .None {
			return {}, .Out_Of_Budget
		}

		b := l.data[l.pos]
		switch b {
		case '{':
			l.pos += 1
			return _CMap_Token{kind = .LBrace, text = "{"}, .None
		case '}':
			l.pos += 1
			return _CMap_Token{kind = .RBrace, text = "}"}, .None
		case '[':
			l.pos += 1
			return _CMap_Token{kind = .LBracket, text = "["}, .None
		case ']':
			l.pos += 1
			return _CMap_Token{kind = .RBracket, text = "]"}, .None
		case '<':
			if l.pos + 1 < len(l.data) && l.data[l.pos + 1] == '<' {
				l.pos += 2
				return _CMap_Token{kind = .DictBegin, text = "<<"}, .None
			}
			l.pos += 1
			start := l.pos
			for l.pos < len(l.data) && l.data[l.pos] != '>' {
				l.pos += 1
			}
			hex_str := string(l.data[start:l.pos])
			if l.pos < len(l.data) && l.data[l.pos] == '>' {
				l.pos += 1
			}
			return _CMap_Token{kind = .Hex, text = hex_str}, .None
		case '>':
			if l.pos + 1 < len(l.data) && l.data[l.pos + 1] == '>' {
				l.pos += 2
				return _CMap_Token{kind = .DictEnd, text = ">>"}, .None
			}
			l.pos += 1
			return _CMap_Token{kind = .Word, text = ">"}, .None
		case '(':
			l.pos += 1
			start := l.pos
			paren_depth := 1
			for l.pos < len(l.data) && paren_depth > 0 {
				ch := l.data[l.pos]
				if ch == '\\' && l.pos + 1 < len(l.data) {
					l.pos += 2
					continue
				}
				if ch == '(' {
					paren_depth += 1
				} else if ch == ')' {
					paren_depth -= 1
					if paren_depth == 0 {
						break
					}
				}
				l.pos += 1
			}
			str_txt := string(l.data[start:l.pos])
			if l.pos < len(l.data) && l.data[l.pos] == ')' {
				l.pos += 1
			}
			return _CMap_Token{kind = .String, text = str_txt}, .None
		case '/':
			l.pos += 1
			start := l.pos
			for l.pos < len(l.data) && !_is_ps_delim_or_ws(l.data[l.pos]) {
				l.pos += 1
			}
			return _CMap_Token{kind = .Name, text = string(l.data[start:l.pos])}, .None
		case:
			start := l.pos
			for l.pos < len(l.data) && !_is_ps_delim_or_ws(l.data[l.pos]) {
				l.pos += 1
			}
			word := string(l.data[start:l.pos])
			if num, ok := strconv.parse_i64(word, 10); ok {
				return _CMap_Token{kind = .Number, text = word, num = num}, .None
			}
			return _CMap_Token{kind = .Word, text = word}, .None
		}
	}
}

@(private="file", require_results)
_is_ps_delim_or_ws :: proc "contextless" (b: u8) -> bool {
	switch b {
	case ' ', '\t', '\n', '\r', '\f', 0, '(', ')', '<', '>', '[', ']', '{', '}', '/', '%':
		return true
	}
	return false
}

@(private="file", require_results)
_last_u64 :: proc "contextless" (toks: []_CMap_Token, fallback: u64) -> u64 {
	if len(toks) == 0 {
		return fallback
	}
	last := toks[len(toks) - 1]
	if last.kind == .Number && last.num >= 0 {
		return u64(last.num)
	}
	return fallback
}

@(private="file", require_results)
_decode_hex_bytes :: proc(hex_s: string, out: []u8) -> (n: int, ok: bool) {
	if len(out) == 0 {
		return 0, false
	}
	hi := true
	cur := u8(0)
	for b in transmute([]u8)hex_s {
		if b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\f' {
			continue
		}
		nib: u8
		switch b {
		case '0'..='9': nib = b - '0'
		case 'A'..='F': nib = b - 'A' + 10
		case 'a'..='f': nib = b - 'a' + 10
		case: return 0, false
		}
		if hi {
			cur = nib << 4
			hi = false
		} else {
			if n >= len(out) {
				return 0, false
			}
			out[n] = cur | nib
			n += 1
			hi = true
		}
	}
	if !hi {
		if n >= len(out) {
			return 0, false
		}
		out[n] = cur
		n += 1
	}
	return n, n > 0
}

@(private="file", require_results)
_decode_hex_code_u64 :: proc(hex_s: string) -> (val: u64, byte_len: u8, ok: bool) {
	buf: [8]u8
	n, dec_ok := _decode_hex_bytes(hex_s, buf[:])
	if !dec_ok || n < 1 || n > 8 {
		return 0, 0, false
	}
	acc := u64(0)
	for i in 0..<n {
		acc = (acc << 8) | u64(buf[i])
	}
	return acc, u8(n), true
}

@(private="file", require_results)
_decode_hex_utf16 :: proc(hex_s: string, arena: ^common.Bounded_Arena) -> (u16s: []u16, ok: bool) {
	// Max 64 bytes per destination string is ample for ligatures/ToUnicode entries.
	raw: [64]u8
	n, dec_ok := _decode_hex_bytes(hex_s, raw[:])
	if !dec_ok || n < 2 {
		return nil, false
	}
	num_u16 := n / 2
	dst, aerr := common.arena_make_slice(arena, []u16, num_u16)
	if aerr != nil {
		return nil, false
	}
	for i in 0..<num_u16 {
		dst[i] = (u16(raw[i * 2]) << 8) | u16(raw[i * 2 + 1])
	}
	return dst, true
}

@(private="file", require_results)
_parse_codespace_ranges :: proc(cm: ^CMap_Table, lex: ^_CMap_Lexer, declared_count: u64) -> Font_Error {
	_ = declared_count
	for {
		t1 := _cmap_next_token(lex) or_return
		if t1.kind == .EOF || (t1.kind == .Word && t1.text == "endcodespacerange") {
			return .None
		}
		t2 := _cmap_next_token(lex) or_return
		if t2.kind == .EOF || (t2.kind == .Word && t2.text == "endcodespacerange") {
			return .None
		}
		if t1.kind == .Hex && t2.kind == .Hex && len(cm.codespaces) < MAX_CMAP_RANGES {
			var_lo, var_hi: [4]u8
			n1, ok1 := _decode_hex_bytes(t1.text, var_lo[:])
			n2, ok2 := _decode_hex_bytes(t2.text, var_hi[:])
			if ok1 && ok2 && n1 == n2 && n1 >= 1 && n1 <= 4 {
				lo_val, hi_val := u64(0), u64(0)
				valid_box := true
				for i in 0..<n1 {
					if var_lo[i] > var_hi[i] {
						valid_box = false
						break
					}
					lo_val = (lo_val << 8) | u64(var_lo[i])
					hi_val = (hi_val << 8) | u64(var_hi[i])
				}
				if valid_box {
					seq := cm.next_seq
					cm.next_seq += 1
					_, _ = append(&cm.codespaces, Code_Space_Range{
						lo     = var_lo,
						hi     = var_hi,
						lo_val = lo_val,
						hi_val = hi_val,
						len    = u8(n1),
						seq    = seq,
					})
				}
			}
		}
	}
}

@(private="file", require_results)
_parse_cid_chars :: proc(cm: ^CMap_Table, lex: ^_CMap_Lexer, declared_count: u64) -> Font_Error {
	_ = declared_count
	for {
		t1 := _cmap_next_token(lex) or_return
		if t1.kind == .EOF || (t1.kind == .Word && t1.text == "endcidchar") {
			return .None
		}
		t2 := _cmap_next_token(lex) or_return
		if t2.kind == .EOF || (t2.kind == .Word && t2.text == "endcidchar") {
			return .None
		}
		if t1.kind == .Hex && t2.kind == .Number && t2.num >= 0 && t2.num <= i64(max(u32)) {
			if code, clen, ok := _decode_hex_code_u64(t1.text); ok && len(cm.cid_ranges) < MAX_CMAP_RANGES {
				seq := cm.next_seq
				cm.next_seq += 1
				_, _ = append(&cm.cid_ranges, CID_Range{lo = code, hi = code, code_len = clen, start_cid = u32(t2.num), seq = seq})
			}
		}
	}
}

@(private="file", require_results)
_parse_cid_ranges :: proc(cm: ^CMap_Table, lex: ^_CMap_Lexer, declared_count: u64) -> Font_Error {
	_ = declared_count
	for {
		t1 := _cmap_next_token(lex) or_return
		if t1.kind == .EOF || (t1.kind == .Word && t1.text == "endcidrange") {
			return .None
		}
		t2 := _cmap_next_token(lex) or_return
		if t2.kind == .EOF || (t2.kind == .Word && t2.text == "endcidrange") {
			return .None
		}
		t3 := _cmap_next_token(lex) or_return
		if t3.kind == .EOF || (t3.kind == .Word && t3.text == "endcidrange") {
			return .None
		}
		if t1.kind == .Hex && t2.kind == .Hex && t3.kind == .Number && t3.num >= 0 && t3.num <= i64(max(u32)) {
			lo, len1, ok1 := _decode_hex_code_u64(t1.text)
			hi, len2, ok2 := _decode_hex_code_u64(t2.text)
			if ok1 && ok2 && len1 == len2 && lo <= hi && len(cm.cid_ranges) < MAX_CMAP_RANGES {
				seq := cm.next_seq
				cm.next_seq += 1
				_, _ = append(&cm.cid_ranges, CID_Range{lo = lo, hi = hi, code_len = len1, start_cid = u32(t3.num), seq = seq})
			}
		}
	}
}

@(private="file", require_results)
_parse_notdef_chars :: proc(cm: ^CMap_Table, lex: ^_CMap_Lexer, declared_count: u64) -> Font_Error {
	_ = declared_count
	for {
		t1 := _cmap_next_token(lex) or_return
		if t1.kind == .EOF || (t1.kind == .Word && t1.text == "endnotdefchar") {
			return .None
		}
		t2 := _cmap_next_token(lex) or_return
		if t2.kind == .EOF || (t2.kind == .Word && t2.text == "endnotdefchar") {
			return .None
		}
		if t1.kind == .Hex && t2.kind == .Number && t2.num >= 0 && t2.num <= i64(max(u32)) {
			if code, clen, ok := _decode_hex_code_u64(t1.text); ok && len(cm.notdef_ranges) < MAX_CMAP_RANGES {
				seq := cm.next_seq
				cm.next_seq += 1
				_, _ = append(&cm.notdef_ranges, CID_Range{lo = code, hi = code, code_len = clen, start_cid = u32(t2.num), seq = seq})
			}
		}
	}
}

@(private="file", require_results)
_parse_notdef_ranges :: proc(cm: ^CMap_Table, lex: ^_CMap_Lexer, declared_count: u64) -> Font_Error {
	_ = declared_count
	for {
		t1 := _cmap_next_token(lex) or_return
		if t1.kind == .EOF || (t1.kind == .Word && t1.text == "endnotdefrange") {
			return .None
		}
		t2 := _cmap_next_token(lex) or_return
		if t2.kind == .EOF || (t2.kind == .Word && t2.text == "endnotdefrange") {
			return .None
		}
		t3 := _cmap_next_token(lex) or_return
		if t3.kind == .EOF || (t3.kind == .Word && t3.text == "endnotdefrange") {
			return .None
		}
		if t1.kind == .Hex && t2.kind == .Hex && t3.kind == .Number && t3.num >= 0 && t3.num <= i64(max(u32)) {
			lo, len1, ok1 := _decode_hex_code_u64(t1.text)
			hi, len2, ok2 := _decode_hex_code_u64(t2.text)
			if ok1 && ok2 && len1 == len2 && lo <= hi && len(cm.notdef_ranges) < MAX_CMAP_RANGES {
				seq := cm.next_seq
				cm.next_seq += 1
				_, _ = append(&cm.notdef_ranges, CID_Range{lo = lo, hi = hi, code_len = len1, start_cid = u32(t3.num), seq = seq})
			}
		}
	}
}

@(private="file", require_results)
_parse_bf_chars :: proc(cm: ^CMap_Table, lex: ^_CMap_Lexer, declared_count: u64) -> Font_Error {
	_ = declared_count
	for {
		t1 := _cmap_next_token(lex) or_return
		if t1.kind == .EOF || (t1.kind == .Word && t1.text == "endbfchar") {
			return .None
		}
		t2 := _cmap_next_token(lex) or_return
		if t2.kind == .EOF || (t2.kind == .Word && t2.text == "endbfchar") {
			return .None
		}
		if t1.kind == .Hex && t2.kind == .Hex {
			code, clen, ok1 := _decode_hex_code_u64(t1.text)
			dst, ok2 := _decode_hex_utf16(t2.text, &cm.bf_utf16_arena)
			if ok1 && ok2 && len(cm.bf_ranges) < MAX_CMAP_RANGES {
				seq := cm.next_seq
				cm.next_seq += 1
				_, _ = append(&cm.bf_ranges, BF_Range{
					lo         = code,
					hi         = code,
					code_len   = clen,
					base_utf16 = dst,
					seq        = seq,
				})
			}
		}
	}
}

@(private="file", require_results)
_parse_bf_ranges :: proc(cm: ^CMap_Table, lex: ^_CMap_Lexer, declared_count: u64) -> Font_Error {
	_ = declared_count
	for {
		t1 := _cmap_next_token(lex) or_return
		if t1.kind == .EOF || (t1.kind == .Word && t1.text == "endbfrange") {
			return .None
		}
		t2 := _cmap_next_token(lex) or_return
		if t2.kind == .EOF || (t2.kind == .Word && t2.text == "endbfrange") {
			return .None
		}
		t3 := _cmap_next_token(lex) or_return
		if t3.kind == .EOF || (t3.kind == .Word && t3.text == "endbfrange") {
			return .None
		}

		lo: u64
		len1: u8
		ok1: bool
		if t1.kind == .Hex {
			lo, len1, ok1 = _decode_hex_code_u64(t1.text)
		}
		hi: u64
		len2: u8
		ok2: bool
		if t2.kind == .Hex {
			hi, len2, ok2 = _decode_hex_code_u64(t2.text)
		}

		if t3.kind == .Hex {
			if ok1 && ok2 && len1 == len2 && lo <= hi && len(cm.bf_ranges) < MAX_CMAP_RANGES {
				if dst, ok_u16 := _decode_hex_utf16(t3.text, &cm.bf_utf16_arena); ok_u16 {
					seq := cm.next_seq
					cm.next_seq += 1
					_, _ = append(&cm.bf_ranges, BF_Range{
						lo         = lo,
						hi         = hi,
						code_len   = len1,
						base_utf16 = dst,
						seq        = seq,
					})
				}
			}
		} else if t3.kind == .LBracket {
			arr_start := u32(len(cm.bf_array_pool))
			arr_count := u32(0)
			for {
				item := _cmap_next_token(lex) or_return
				if item.kind == .EOF || item.kind == .RBracket {
					break
				}
				if item.kind == .Hex && arr_count < 65536 {
					if dst, ok_u16 := _decode_hex_utf16(item.text, &cm.bf_utf16_arena); ok_u16 {
						_, _ = append(&cm.bf_array_pool, dst)
						arr_count += 1
					}
				}
			}
			if ok1 && ok2 && len1 == len2 && lo <= hi && arr_count > 0 && len(cm.bf_ranges) < MAX_CMAP_RANGES {
				if end_hi, add_ok := common.checked_add(lo, u64(arr_count - 1)); add_ok {
					seq := cm.next_seq
					cm.next_seq += 1
					_, _ = append(&cm.bf_ranges, BF_Range{
						lo           = lo,
						hi           = min(hi, end_hi),
						code_len     = len1,
						is_array     = true,
						array_offset = arr_start,
						array_count  = arr_count,
						seq          = seq,
					})
				}
			}
		}
	}
}

// -----------------------------------------------------------------------------
// O(log N) Augmented Interval Trees for Codespace / CID / ToUnicode Ranges
// -----------------------------------------------------------------------------

@(private="file")
_Tree_Span :: struct {
	l, r:    int,
	visited: bool,
}

@(private="package")
_cmap_build_indices :: proc(cm: ^CMap_Table) {
	for &b in cm.cs_by_len {
		clear(&b.items)
		clear(&b.max_hi)
	}
	for &b in cm.cid_by_len {
		clear(&b.items)
		clear(&b.max_hi)
		clear(&b.max_seq)
	}
	for &b in cm.bf_by_len {
		clear(&b.items)
		clear(&b.max_hi)
		clear(&b.max_seq)
	}

	for cs in cm.codespaces {
		if cs.len >= 1 && cs.len <= 4 {
			_, _ = append(&cm.cs_by_len[cs.len].items, cs)
		}
	}
	for &b in cm.cs_by_len {
		if len(b.items) == 0 { continue }
		slice.sort_by(b.items[:], proc(x, y: Code_Space_Range) -> bool {
			return x.lo_val < y.lo_val || (x.lo_val == y.lo_val && x.seq < y.seq)
		})
		resize(&b.max_hi, len(b.items))
		_build_codespace_tree(b.items[:], b.max_hi[:])
	}

	for cr in cm.cid_ranges {
		if cr.code_len >= 1 && cr.code_len <= 8 {
			_, _ = append(&cm.cid_by_len[cr.code_len].items, cr)
		}
	}
	for &b in cm.cid_by_len {
		if len(b.items) == 0 { continue }
		slice.sort_by(b.items[:], proc(x, y: CID_Range) -> bool {
			return x.lo < y.lo || (x.lo == y.lo && x.seq < y.seq)
		})
		resize(&b.max_hi, len(b.items))
		resize(&b.max_seq, len(b.items))
		_build_cid_tree(b.items[:], b.max_hi[:], b.max_seq[:])
	}

	for br in cm.bf_ranges {
		if br.code_len >= 1 && br.code_len <= 8 {
			_, _ = append(&cm.bf_by_len[br.code_len].items, br)
		}
	}
	for &b in cm.bf_by_len {
		if len(b.items) == 0 { continue }
		slice.sort_by(b.items[:], proc(x, y: BF_Range) -> bool {
			return x.lo < y.lo || (x.lo == y.lo && x.seq < y.seq)
		})
		resize(&b.max_hi, len(b.items))
		resize(&b.max_seq, len(b.items))
		_build_bf_tree(b.items[:], b.max_hi[:], b.max_seq[:])
	}
}

@(private="file")
_build_codespace_tree :: proc(items: []Code_Space_Range, max_hi: []u64) {
	stack: [128]_Tree_Span
	sp := 0
	stack[sp] = _Tree_Span{0, len(items) - 1, false}
	sp += 1
	for sp > 0 {
		sp -= 1
		cur := stack[sp]
		if cur.l > cur.r { continue }
		mid := cur.l + (cur.r - cur.l) / 2
		if !cur.visited {
			stack[sp] = _Tree_Span{cur.l, cur.r, true}; sp += 1
			if mid + 1 <= cur.r { stack[sp] = _Tree_Span{mid + 1, cur.r, false}; sp += 1 }
			if cur.l <= mid - 1 { stack[sp] = _Tree_Span{cur.l, mid - 1, false}; sp += 1 }
		} else {
			mh := items[mid].hi_val
			if cur.l <= mid - 1 {
				lm := cur.l + (mid - 1 - cur.l) / 2
				mh = max(mh, max_hi[lm])
			}
			if mid + 1 <= cur.r {
				rm := mid + 1 + (cur.r - (mid + 1)) / 2
				mh = max(mh, max_hi[rm])
			}
			max_hi[mid] = mh
		}
	}
}

@(private="file")
_build_cid_tree :: proc(items: []CID_Range, max_hi: []u64, max_seq: []u32) {
	stack: [128]_Tree_Span
	sp := 0
	stack[sp] = _Tree_Span{0, len(items) - 1, false}
	sp += 1
	for sp > 0 {
		sp -= 1
		cur := stack[sp]
		if cur.l > cur.r { continue }
		mid := cur.l + (cur.r - cur.l) / 2
		if !cur.visited {
			stack[sp] = _Tree_Span{cur.l, cur.r, true}; sp += 1
			if mid + 1 <= cur.r { stack[sp] = _Tree_Span{mid + 1, cur.r, false}; sp += 1 }
			if cur.l <= mid - 1 { stack[sp] = _Tree_Span{cur.l, mid - 1, false}; sp += 1 }
		} else {
			mh := items[mid].hi
			ms := items[mid].seq
			if cur.l <= mid - 1 {
				lm := cur.l + (mid - 1 - cur.l) / 2
				mh = max(mh, max_hi[lm])
				ms = max(ms, max_seq[lm])
			}
			if mid + 1 <= cur.r {
				rm := mid + 1 + (cur.r - (mid + 1)) / 2
				mh = max(mh, max_hi[rm])
				ms = max(ms, max_seq[rm])
			}
			max_hi[mid] = mh
			max_seq[mid] = ms
		}
	}
}

@(private="file")
_build_bf_tree :: proc(items: []BF_Range, max_hi: []u64, max_seq: []u32) {
	stack: [128]_Tree_Span
	sp := 0
	stack[sp] = _Tree_Span{0, len(items) - 1, false}
	sp += 1
	for sp > 0 {
		sp -= 1
		cur := stack[sp]
		if cur.l > cur.r { continue }
		mid := cur.l + (cur.r - cur.l) / 2
		if !cur.visited {
			stack[sp] = _Tree_Span{cur.l, cur.r, true}; sp += 1
			if mid + 1 <= cur.r { stack[sp] = _Tree_Span{mid + 1, cur.r, false}; sp += 1 }
			if cur.l <= mid - 1 { stack[sp] = _Tree_Span{cur.l, mid - 1, false}; sp += 1 }
		} else {
			mh := items[mid].hi
			ms := items[mid].seq
			if cur.l <= mid - 1 {
				lm := cur.l + (mid - 1 - cur.l) / 2
				mh = max(mh, max_hi[lm])
				ms = max(ms, max_seq[lm])
			}
			if mid + 1 <= cur.r {
				rm := mid + 1 + (cur.r - (mid + 1)) / 2
				mh = max(mh, max_hi[rm])
				ms = max(ms, max_seq[rm])
			}
			max_hi[mid] = mh
			max_seq[mid] = ms
		}
	}
}

@(private="file", require_results)
_codespace_match_tree :: proc "contextless" (b: ^_Code_Space_Bucket, prefix: []byte, code_val: u64) -> bool {
	if len(b.items) == 0 {
		return false
	}
	stack: [64][2]int
	sp := 0
	stack[sp] = {0, len(b.items) - 1}
	sp += 1

	for sp > 0 {
		sp -= 1
		l, r := stack[sp][0], stack[sp][1]
		if l > r { continue }
		mid := l + (r - l) / 2
		if code_val > b.max_hi[mid] { continue }

		cs := b.items[mid]
		if cs.lo_val <= code_val && code_val <= cs.hi_val {
			box_ok := true
			for i in 0..<len(prefix) {
				if prefix[i] < cs.lo[i] || prefix[i] > cs.hi[i] {
					box_ok = false
					break
				}
			}
			if box_ok {
				return true
			}
		}
		if cs.lo_val <= code_val && mid + 1 <= r {
			rm := mid + 1 + (r - (mid + 1)) / 2
			if b.max_hi[rm] >= code_val && sp < len(stack) {
				stack[sp] = {mid + 1, r}
				sp += 1
			}
		}
		if l <= mid - 1 {
			lm := l + (mid - 1 - l) / 2
			if b.max_hi[lm] >= code_val && sp < len(stack) {
				stack[sp] = {l, mid - 1}
				sp += 1
			}
		}
	}
	return false
}

@(private="file", require_results)
_cid_lookup_tree :: proc "contextless" (b: ^_CID_Bucket, code_val: u64) -> (res: CID_Range, found: bool) {
	if len(b.items) == 0 {
		return {}, false
	}
	stack: [64][2]int
	sp := 0
	stack[sp] = {0, len(b.items) - 1}
	sp += 1

	best_seq := u32(0)
	for sp > 0 {
		sp -= 1
		l, r := stack[sp][0], stack[sp][1]
		if l > r { continue }
		mid := l + (r - l) / 2
		if code_val > b.max_hi[mid] { continue }
		if found && b.max_seq[mid] <= best_seq { continue }

		item := b.items[mid]
		if item.lo <= code_val && code_val <= item.hi {
			if !found || item.seq > best_seq {
				res = item
				best_seq = item.seq
				found = true
			}
		}
		if l <= mid - 1 {
			lm := l + (mid - 1 - l) / 2
			if b.max_hi[lm] >= code_val && (!found || b.max_seq[lm] > best_seq) && sp < len(stack) {
				stack[sp] = {l, mid - 1}
				sp += 1
			}
		}
		if item.lo <= code_val && mid + 1 <= r {
			rm := mid + 1 + (r - (mid + 1)) / 2
			if b.max_hi[rm] >= code_val && (!found || b.max_seq[rm] > best_seq) && sp < len(stack) {
				stack[sp] = {mid + 1, r}
				sp += 1
			}
		}
	}
	return res, found
}

@(private="file", require_results)
_bf_lookup_tree :: proc "contextless" (b: ^_BF_Bucket, code_val: u64) -> (res: BF_Range, found: bool) {
	if len(b.items) == 0 {
		return {}, false
	}
	stack: [64][2]int
	sp := 0
	stack[sp] = {0, len(b.items) - 1}
	sp += 1

	best_seq := u32(0)
	for sp > 0 {
		sp -= 1
		l, r := stack[sp][0], stack[sp][1]
		if l > r { continue }
		mid := l + (r - l) / 2
		if code_val > b.max_hi[mid] { continue }
		if found && b.max_seq[mid] <= best_seq { continue }

		item := b.items[mid]
		if item.lo <= code_val && code_val <= item.hi {
			if !found || item.seq > best_seq {
				res = item
				best_seq = item.seq
				found = true
			}
		}
		if l <= mid - 1 {
			lm := l + (mid - 1 - l) / 2
			if b.max_hi[lm] >= code_val && (!found || b.max_seq[lm] > best_seq) && sp < len(stack) {
				stack[sp] = {l, mid - 1}
				sp += 1
			}
		}
		if item.lo <= code_val && mid + 1 <= r {
			rm := mid + 1 + (r - (mid + 1)) / 2
			if b.max_hi[rm] >= code_val && (!found || b.max_seq[rm] > best_seq) && sp < len(stack) {
				stack[sp] = {mid + 1, r}
				sp += 1
			}
		}
	}
	return res, found
}

@(private="file", require_results)
_utf16_to_runes :: proc "contextless" (base: []u16, offset: u64, out_runes: []rune) -> int {
	if len(base) == 0 || len(out_runes) == 0 {
		return 0
	}
	// Decode UTF-16BE units, applying `offset` to the final unit per ISO 32000-1 §9.10.3.
	units_buf: [32]u16
	n := min(len(base), len(units_buf))
	for i in 0..<n {
		units_buf[i] = base[i]
	}
	if offset > 0 {
		sum := u64(units_buf[n - 1]) + offset
		if sum > 0xFFFF {
			return 0
		}
		units_buf[n - 1] = u16(sum)
	}

	written := 0
	i := 0
	for i < n && written < len(out_runes) {
		u := units_buf[i]
		if u >= 0xD800 && u <= 0xDBFF && i + 1 < n {
			lo := units_buf[i + 1]
			if lo >= 0xDC00 && lo <= 0xDFFF {
				cp := 0x10000 + ((u32(u - 0xD800) << 10) | u32(lo - 0xDC00))
				out_runes[written] = rune(cp)
				written += 1
				i += 2
				continue
			}
		}
		if !(u >= 0xD800 && u <= 0xDFFF) {
			out_runes[written] = rune(u)
			written += 1
		}
		i += 1
	}
	_ = utf8.RUNE_SELF
	return written
}

// -----------------------------------------------------------------------------
// Static Encoding Tables (ISO 32000-1 Annex D) & AGL/ZapfDingbats Mapping
// -----------------------------------------------------------------------------

STANDARD_ENCODING := [256]string{
	0x20 = "space", 0x21 = "exclam", 0x22 = "quotedbl", 0x23 = "numbersign",
	0x24 = "dollar", 0x25 = "percent", 0x26 = "ampersand", 0x27 = "quoteright",
	0x28 = "parenleft", 0x29 = "parenright", 0x2A = "asterisk", 0x2B = "plus",
	0x2C = "comma", 0x2D = "hyphen", 0x2E = "period", 0x2F = "slash",
	0x30 = "zero", 0x31 = "one", 0x32 = "two", 0x33 = "three",
	0x34 = "four", 0x35 = "five", 0x36 = "six", 0x37 = "seven",
	0x38 = "eight", 0x39 = "nine", 0x3A = "colon", 0x3B = "semicolon",
	0x3C = "less", 0x3D = "equal", 0x3E = "greater", 0x3F = "question",
	0x40 = "at", 0x41 = "A", 0x42 = "B", 0x43 = "C", 0x44 = "D", 0x45 = "E",
	0x46 = "F", 0x47 = "G", 0x48 = "H", 0x49 = "I", 0x4A = "J", 0x4B = "K",
	0x4C = "L", 0x4D = "M", 0x4E = "N", 0x4F = "O", 0x50 = "P", 0x51 = "Q",
	0x52 = "R", 0x53 = "S", 0x54 = "T", 0x55 = "U", 0x56 = "V", 0x57 = "W",
	0x58 = "X", 0x59 = "Y", 0x5A = "Z",
	0x5B = "bracketleft", 0x5C = "backslash", 0x5D = "bracketright", 0x5E = "asciicircum",
	0x5F = "underscore", 0x60 = "quoteleft",
	0x61 = "a", 0x62 = "b", 0x63 = "c", 0x64 = "d", 0x65 = "e", 0x66 = "f",
	0x67 = "g", 0x68 = "h", 0x69 = "i", 0x6A = "j", 0x6B = "k", 0x6C = "l",
	0x6D = "m", 0x6E = "n", 0x6F = "o", 0x70 = "p", 0x71 = "q", 0x72 = "r",
	0x73 = "s", 0x74 = "t", 0x75 = "u", 0x76 = "v", 0x77 = "w", 0x78 = "x",
	0x79 = "y", 0x7A = "z",
	0x7B = "braceleft", 0x7C = "bar", 0x7D = "braceright", 0x7E = "asciitilde",
	0xA1 = "exclamdown", 0xA2 = "cent", 0xA3 = "sterling", 0xA4 = "fraction",
	0xA5 = "yen", 0xA6 = "florin", 0xA7 = "section", 0xA8 = "currency",
	0xA9 = "quotesingle", 0xAA = "quotedblleft", 0xAB = "guillemotleft", 0xAC = "guilsinglleft",
	0xAD = "guilsinglright", 0xAE = "fi", 0xAF = "fl",
	0xB1 = "endash", 0xB2 = "dagger", 0xB3 = "daggerdbl", 0xB4 = "periodcentered",
	0xB6 = "paragraph", 0xB7 = "bullet", 0xB8 = "quotesinglbase", 0xB9 = "quotedblbase",
	0xBA = "quotedblright", 0xBB = "guillemotright", 0xBC = "ellipsis", 0xBD = "perthousand",
	0xBF = "questiondown", 0xC1 = "grave", 0xC2 = "acute", 0xC3 = "circumflex",
	0xC4 = "tilde", 0xC5 = "macron", 0xC6 = "breve", 0xC7 = "dotaccent",
	0xC8 = "dieresis", 0xCA = "ring", 0xCB = "cedilla", 0xCD = "hungarumlaut",
	0xCE = "ogonek", 0xCF = "caron", 0xD0 = "emdash",
	0xE1 = "AE", 0xE3 = "ordfeminine", 0xE8 = "Lslash", 0xE9 = "Oslash",
	0xEA = "OE", 0xEB = "ordmasculine", 0xF1 = "ae", 0xF5 = "dotlessi",
	0xF8 = "lslash", 0xF9 = "oslash", 0xFA = "oe", 0xFB = "germandbls",
}

WINANSI_ENCODING := [256]string{
	0x20 = "space", 0x21 = "exclam", 0x22 = "quotedbl", 0x23 = "numbersign",
	0x24 = "dollar", 0x25 = "percent", 0x26 = "ampersand", 0x27 = "quotesingle",
	0x28 = "parenleft", 0x29 = "parenright", 0x2A = "asterisk", 0x2B = "plus",
	0x2C = "comma", 0x2D = "hyphen", 0x2E = "period", 0x2F = "slash",
	0x30 = "zero", 0x31 = "one", 0x32 = "two", 0x33 = "three",
	0x34 = "four", 0x35 = "five", 0x36 = "six", 0x37 = "seven",
	0x38 = "eight", 0x39 = "nine", 0x3A = "colon", 0x3B = "semicolon",
	0x3C = "less", 0x3D = "equal", 0x3E = "greater", 0x3F = "question",
	0x40 = "at", 0x41 = "A", 0x42 = "B", 0x43 = "C", 0x44 = "D", 0x45 = "E",
	0x46 = "F", 0x47 = "G", 0x48 = "H", 0x49 = "I", 0x4A = "J", 0x4B = "K",
	0x4C = "L", 0x4D = "M", 0x4E = "N", 0x4F = "O", 0x50 = "P", 0x51 = "Q",
	0x52 = "R", 0x53 = "S", 0x54 = "T", 0x55 = "U", 0x56 = "V", 0x57 = "W",
	0x58 = "X", 0x59 = "Y", 0x5A = "Z",
	0x5B = "bracketleft", 0x5C = "backslash", 0x5D = "bracketright", 0x5E = "asciicircum",
	0x5F = "underscore", 0x60 = "grave",
	0x61 = "a", 0x62 = "b", 0x63 = "c", 0x64 = "d", 0x65 = "e", 0x66 = "f",
	0x67 = "g", 0x68 = "h", 0x69 = "i", 0x6A = "j", 0x6B = "k", 0x6C = "l",
	0x6D = "m", 0x6E = "n", 0x6F = "o", 0x70 = "p", 0x71 = "q", 0x72 = "r",
	0x73 = "s", 0x74 = "t", 0x75 = "u", 0x76 = "v", 0x77 = "w", 0x78 = "x",
	0x79 = "y", 0x7A = "z",
	0x7B = "braceleft", 0x7C = "bar", 0x7D = "braceright", 0x7E = "asciitilde",
	0x80 = "Euro", 0x82 = "quotesinglbase", 0x83 = "florin", 0x84 = "quotedblbase",
	0x85 = "ellipsis", 0x86 = "dagger", 0x87 = "daggerdbl", 0x88 = "circumflex",
	0x89 = "perthousand", 0x8A = "Scaron", 0x8B = "guilsinglleft", 0x8C = "OE",
	0x8E = "Zcaron", 0x91 = "quoteleft", 0x92 = "quoteright", 0x93 = "quotedblleft",
	0x94 = "quotedblright", 0x95 = "bullet", 0x96 = "endash", 0x97 = "emdash",
	0x98 = "tilde", 0x99 = "trademark", 0x9A = "scaron", 0x9B = "guilsinglright",
	0x9C = "oe", 0x9E = "zcaron", 0x9F = "Ydieresis",
	0xA0 = "space", 0xA1 = "exclamdown", 0xA2 = "cent", 0xA3 = "sterling",
	0xA4 = "currency", 0xA5 = "yen", 0xA6 = "brokenbar", 0xA7 = "section",
	0xA8 = "dieresis", 0xA9 = "copyright", 0xAA = "ordfeminine", 0xAB = "guillemotleft",
	0xAC = "logicalnot", 0xAD = "hyphen", 0xAE = "registered", 0xAF = "macron",
	0xB0 = "degree", 0xB1 = "plusminus", 0xB2 = "twosuperior", 0xB3 = "threesuperior",
	0xB4 = "acute", 0xB5 = "mu", 0xB6 = "paragraph", 0xB7 = "periodcentered",
	0xB8 = "cedilla", 0xB9 = "onesuperior", 0xBA = "ordmasculine", 0xBB = "guillemotright",
	0xBC = "onequarter", 0xBD = "onehalf", 0xBE = "threequarters", 0xBF = "questiondown",
	0xC0 = "Agrave", 0xC1 = "Aacute", 0xC2 = "Acircumflex", 0xC3 = "Atilde",
	0xC4 = "Adieresis", 0xC5 = "Aring", 0xC6 = "AE", 0xC7 = "Ccedilla",
	0xC8 = "Egrave", 0xC9 = "Eacute", 0xCA = "Ecircumflex", 0xCB = "Edieresis",
	0xCC = "Igrave", 0xCD = "Iacute", 0xCE = "Icircumflex", 0xCF = "Idieresis",
	0xD0 = "Eth", 0xD1 = "Ntilde", 0xD2 = "Ograve", 0xD3 = "Oacute",
	0xD4 = "Ocircumflex", 0xD5 = "Otilde", 0xD6 = "Odieresis", 0xD7 = "multiply",
	0xD8 = "Oslash", 0xD9 = "Ugrave", 0xDA = "Uacute", 0xDB = "Ucircumflex",
	0xDC = "Udieresis", 0xDD = "Yacute", 0xDE = "Thorn", 0xDF = "germandbls",
	0xE0 = "agrave", 0xE1 = "aacute", 0xE2 = "acircumflex", 0xE3 = "atilde",
	0xE4 = "adieresis", 0xE5 = "aring", 0xE6 = "ae", 0xE7 = "ccedilla",
	0xE8 = "egrave", 0xE9 = "eacute", 0xEA = "ecircumflex", 0xEB = "edieresis",
	0xEC = "igrave", 0xED = "iacute", 0xEE = "icircumflex", 0xEF = "idieresis",
	0xF0 = "eth", 0xF1 = "ntilde", 0xF2 = "ograve", 0xF3 = "oacute",
	0xF4 = "ocircumflex", 0xF5 = "otilde", 0xF6 = "odieresis", 0xF7 = "divide",
	0xF8 = "oslash", 0xF9 = "ugrave", 0xFA = "uacute", 0xFB = "ucircumflex",
	0xFC = "udieresis", 0xFD = "yacute", 0xFE = "thorn", 0xFF = "ydieresis",
}

MACROMAN_ENCODING := [256]string{
	0x20 = "space", 0x21 = "exclam", 0x22 = "quotedbl", 0x23 = "numbersign",
	0x24 = "dollar", 0x25 = "percent", 0x26 = "ampersand", 0x27 = "quotesingle",
	0x28 = "parenleft", 0x29 = "parenright", 0x2A = "asterisk", 0x2B = "plus",
	0x2C = "comma", 0x2D = "hyphen", 0x2E = "period", 0x2F = "slash",
	0x30 = "zero", 0x31 = "one", 0x32 = "two", 0x33 = "three",
	0x34 = "four", 0x35 = "five", 0x36 = "six", 0x37 = "seven",
	0x38 = "eight", 0x39 = "nine", 0x3A = "colon", 0x3B = "semicolon",
	0x3C = "less", 0x3D = "equal", 0x3E = "greater", 0x3F = "question",
	0x40 = "at", 0x41 = "A", 0x42 = "B", 0x43 = "C", 0x44 = "D", 0x45 = "E",
	0x46 = "F", 0x47 = "G", 0x48 = "H", 0x49 = "I", 0x4A = "J", 0x4B = "K",
	0x4C = "L", 0x4D = "M", 0x4E = "N", 0x4F = "O", 0x50 = "P", 0x51 = "Q",
	0x52 = "R", 0x53 = "S", 0x54 = "T", 0x55 = "U", 0x56 = "V", 0x57 = "W",
	0x58 = "X", 0x59 = "Y", 0x5A = "Z",
	0x5B = "bracketleft", 0x5C = "backslash", 0x5D = "bracketright", 0x5E = "asciicircum",
	0x5F = "underscore", 0x60 = "grave",
	0x61 = "a", 0x62 = "b", 0x63 = "c", 0x64 = "d", 0x65 = "e", 0x66 = "f",
	0x67 = "g", 0x68 = "h", 0x69 = "i", 0x6A = "j", 0x6B = "k", 0x6C = "l",
	0x6D = "m", 0x6E = "n", 0x6F = "o", 0x70 = "p", 0x71 = "q", 0x72 = "r",
	0x73 = "s", 0x74 = "t", 0x75 = "u", 0x76 = "v", 0x77 = "w", 0x78 = "x",
	0x79 = "y", 0x7A = "z",
	0x7B = "braceleft", 0x7C = "bar", 0x7D = "braceright", 0x7E = "asciitilde",
	0x80 = "Adieresis", 0x81 = "Aring", 0x82 = "Ccedilla", 0x83 = "Eacute",
	0x84 = "Ntilde", 0x85 = "Odieresis", 0x86 = "Udieresis", 0x87 = "aacute",
	0x88 = "agrave", 0x89 = "acircumflex", 0x8A = "adieresis", 0x8B = "atilde",
	0x8C = "aring", 0x8D = "ccedilla", 0x8E = "eacute", 0x8F = "egrave",
	0x90 = "ecircumflex", 0x91 = "edieresis", 0x92 = "iacute", 0x93 = "igrave",
	0x94 = "icircumflex", 0x95 = "idieresis", 0x96 = "ntilde", 0x97 = "oacute",
	0x98 = "ograve", 0x99 = "ocircumflex", 0x9A = "odieresis", 0x9B = "otilde",
	0x9C = "uacute", 0x9D = "ugrave", 0x9E = "ucircumflex", 0x9F = "udieresis",
	0xA0 = "dagger", 0xA1 = "degree", 0xA2 = "cent", 0xA3 = "sterling",
	0xA4 = "section", 0xA5 = "bullet", 0xA6 = "paragraph", 0xA7 = "germandbls",
	0xA8 = "registered", 0xA9 = "copyright", 0xAA = "trademark", 0xAB = "acute",
	0xAC = "dieresis", 0xAD = "notequal", 0xAE = "AE", 0xAF = "Oslash",
	0xB0 = "infinity", 0xB1 = "plusminus", 0xB2 = "lessequal", 0xB3 = "greaterequal",
	0xB4 = "yen", 0xB5 = "mu", 0xB6 = "partialdiff", 0xB7 = "summation",
	0xB8 = "product", 0xB9 = "pi", 0xBA = "integral", 0xBB = "ordfeminine",
	0xBC = "ordmasculine", 0xBD = "Omega", 0xBE = "ae", 0xBF = "oslash",
	0xC0 = "questiondown", 0xC1 = "exclamdown", 0xC2 = "logicalnot", 0xC3 = "radical",
	0xC4 = "florin", 0xC5 = "approxequal", 0xC6 = "Delta", 0xC7 = "guillemotleft",
	0xC8 = "guillemotright", 0xC9 = "ellipsis", 0xCA = "space", 0xCB = "Agrave",
	0xCC = "Atilde", 0xCD = "Otilde", 0xCE = "OE", 0xCF = "oe",
	0xD0 = "endash", 0xD1 = "emdash", 0xD2 = "quotedblleft", 0xD3 = "quotedblright",
	0xD4 = "quoteleft", 0xD5 = "quoteright", 0xD6 = "divide", 0xD7 = "lozenge",
	0xD8 = "ydieresis", 0xD9 = "Ydieresis", 0xDA = "fraction", 0xDB = "currency",
	0xDC = "guilsinglleft", 0xDD = "guilsinglright", 0xDE = "fi", 0xDF = "fl",
	0xE0 = "daggerdbl", 0xE1 = "periodcentered", 0xE2 = "quotesinglbase", 0xE3 = "quotedblbase",
	0xE4 = "perthousand", 0xE5 = "Acircumflex", 0xE6 = "Ecircumflex", 0xE7 = "Aacute",
	0xE8 = "Edieresis", 0xE9 = "Egrave", 0xEA = "Iacute", 0xEB = "Icircumflex",
	0xEC = "Idieresis", 0xED = "Igrave", 0xEE = "Oacute", 0xEF = "Ocircumflex",
	0xF0 = "apple", 0xF1 = "Ograve", 0xF2 = "Uacute", 0xF3 = "Ucircumflex",
	0xF4 = "Ugrave", 0xF5 = "dotlessi", 0xF6 = "circumflex", 0xF7 = "tilde",
	0xF8 = "macron", 0xF9 = "breve", 0xFA = "dotaccent", 0xFB = "ring",
	0xFC = "cedilla", 0xFD = "hungarumlaut", 0xFE = "ogonek", 0xFF = "caron",
}

PDFDOC_ENCODING := [256]string{
	0x09 = "tab", 0x0A = "lf", 0x0D = "cr",
	0x18 = "breve", 0x19 = "caron", 0x1A = "circumflex", 0x1B = "dotaccent",
	0x1C = "hungarumlaut", 0x1D = "ogonek", 0x1E = "ring", 0x1F = "tilde",
	0x20 = "space", 0x21 = "exclam", 0x22 = "quotedbl", 0x23 = "numbersign",
	0x24 = "dollar", 0x25 = "percent", 0x26 = "ampersand", 0x27 = "quotesingle",
	0x28 = "parenleft", 0x29 = "parenright", 0x2A = "asterisk", 0x2B = "plus",
	0x2C = "comma", 0x2D = "hyphen", 0x2E = "period", 0x2F = "slash",
	0x30 = "zero", 0x31 = "one", 0x32 = "two", 0x33 = "three",
	0x34 = "four", 0x35 = "five", 0x36 = "six", 0x37 = "seven",
	0x38 = "eight", 0x39 = "nine", 0x3A = "colon", 0x3B = "semicolon",
	0x3C = "less", 0x3D = "equal", 0x3E = "greater", 0x3F = "question",
	0x40 = "at", 0x41 = "A", 0x42 = "B", 0x43 = "C", 0x44 = "D", 0x45 = "E",
	0x46 = "F", 0x47 = "G", 0x48 = "H", 0x49 = "I", 0x4A = "J", 0x4B = "K",
	0x4C = "L", 0x4D = "M", 0x4E = "N", 0x4F = "O", 0x50 = "P", 0x51 = "Q",
	0x52 = "R", 0x53 = "S", 0x54 = "T", 0x55 = "U", 0x56 = "V", 0x57 = "W",
	0x58 = "X", 0x59 = "Y", 0x5A = "Z",
	0x5B = "bracketleft", 0x5C = "backslash", 0x5D = "bracketright", 0x5E = "asciicircum",
	0x5F = "underscore", 0x60 = "grave",
	0x61 = "a", 0x62 = "b", 0x63 = "c", 0x64 = "d", 0x65 = "e", 0x66 = "f",
	0x67 = "g", 0x68 = "h", 0x69 = "i", 0x6A = "j", 0x6B = "k", 0x6C = "l",
	0x6D = "m", 0x6E = "n", 0x6F = "o", 0x70 = "p", 0x71 = "q", 0x72 = "r",
	0x73 = "s", 0x74 = "t", 0x75 = "u", 0x76 = "v", 0x77 = "w", 0x78 = "x",
	0x79 = "y", 0x7A = "z",
	0x7B = "braceleft", 0x7C = "bar", 0x7D = "braceright", 0x7E = "asciitilde",
	0x80 = "bullet", 0x81 = "dagger", 0x82 = "daggerdbl", 0x83 = "ellipsis",
	0x84 = "emdash", 0x85 = "endash", 0x86 = "florin", 0x87 = "fraction",
	0x88 = "guilsinglleft", 0x89 = "guilsinglright", 0x8A = "minus", 0x8B = "perthousand",
	0x8C = "quotedblbase", 0x8D = "quotedblleft", 0x8E = "quotedblright", 0x8F = "quoteleft",
	0x90 = "quoteright", 0x91 = "quotesinglbase", 0x92 = "trademark", 0x93 = "fi",
	0x94 = "fl", 0x95 = "Lslash", 0x96 = "OE", 0x97 = "Scaron",
	0x98 = "Ydieresis", 0x99 = "Zcaron", 0x9A = "dotlessi", 0x9B = "lslash",
	0x9C = "oe", 0x9D = "scaron", 0x9E = "zcaron", 0xA0 = "Euro",
	0xA1 = "exclamdown", 0xA2 = "cent", 0xA3 = "sterling", 0xA4 = "currency",
	0xA5 = "yen", 0xA6 = "brokenbar", 0xA7 = "section", 0xA8 = "dieresis",
	0xA9 = "copyright", 0xAA = "ordfeminine", 0xAB = "guillemotleft", 0xAC = "logicalnot",
	0xAE = "registered", 0xAF = "macron", 0xB0 = "degree", 0xB1 = "plusminus",
	0xB2 = "twosuperior", 0xB3 = "threesuperior", 0xB4 = "acute", 0xB5 = "mu",
	0xB6 = "paragraph", 0xB7 = "periodcentered", 0xB8 = "cedilla", 0xB9 = "onesuperior",
	0xBA = "ordmasculine", 0xBB = "guillemotright", 0xBC = "onequarter", 0xBD = "onehalf",
	0xBE = "threequarters", 0xBF = "questiondown",
	0xC0 = "Agrave", 0xC1 = "Aacute", 0xC2 = "Acircumflex", 0xC3 = "Atilde",
	0xC4 = "Adieresis", 0xC5 = "Aring", 0xC6 = "AE", 0xC7 = "Ccedilla",
	0xC8 = "Egrave", 0xC9 = "Eacute", 0xCA = "Ecircumflex", 0xCB = "Edieresis",
	0xCC = "Igrave", 0xCD = "Iacute", 0xCE = "Icircumflex", 0xCF = "Idieresis",
	0xD0 = "Eth", 0xD1 = "Ntilde", 0xD2 = "Ograve", 0xD3 = "Oacute",
	0xD4 = "Ocircumflex", 0xD5 = "Otilde", 0xD6 = "Odieresis", 0xD7 = "multiply",
	0xD8 = "Oslash", 0xD9 = "Ugrave", 0xDA = "Uacute", 0xDB = "Ucircumflex",
	0xDC = "Udieresis", 0xDD = "Yacute", 0xDE = "Thorn", 0xDF = "germandbls",
	0xE0 = "agrave", 0xE1 = "aacute", 0xE2 = "acircumflex", 0xE3 = "atilde",
	0xE4 = "adieresis", 0xE5 = "aring", 0xE6 = "ae", 0xE7 = "ccedilla",
	0xE8 = "egrave", 0xE9 = "eacute", 0xEA = "ecircumflex", 0xEB = "edieresis",
	0xEC = "igrave", 0xED = "iacute", 0xEE = "icircumflex", 0xEF = "idieresis",
	0xF0 = "eth", 0xF1 = "ntilde", 0xF2 = "ograve", 0xF3 = "oacute",
	0xF4 = "ocircumflex", 0xF5 = "otilde", 0xF6 = "odieresis", 0xF7 = "divide",
	0xF8 = "oslash", 0xF9 = "ugrave", 0xFA = "uacute", 0xFB = "ucircumflex",
	0xFC = "udieresis", 0xFD = "yacute", 0xFE = "thorn", 0xFF = "ydieresis",
}

SYMBOL_ENCODING := [256]string{
	0x20 = "space", 0x21 = "exclam", 0x22 = "universal", 0x23 = "numbersign",
	0x24 = "existential", 0x25 = "percent", 0x26 = "ampersand", 0x27 = "suchthat",
	0x28 = "parenleft", 0x29 = "parenright", 0x2A = "asteriskmath", 0x2B = "plus",
	0x2C = "comma", 0x2D = "minus", 0x2E = "period", 0x2F = "slash",
	0x30 = "zero", 0x31 = "one", 0x32 = "two", 0x33 = "three",
	0x34 = "four", 0x35 = "five", 0x36 = "six", 0x37 = "seven",
	0x38 = "eight", 0x39 = "nine", 0x3A = "colon", 0x3B = "semicolon",
	0x3C = "less", 0x3D = "equal", 0x3E = "greater", 0x3F = "question",
	0x40 = "congruent",
	0x41 = "Alpha", 0x42 = "Beta", 0x43 = "Chi", 0x44 = "Delta",
	0x45 = "Epsilon", 0x46 = "Phi", 0x47 = "Gamma", 0x48 = "Eta",
	0x49 = "Iota", 0x4A = "theta1", 0x4B = "Kappa", 0x4C = "Lambda",
	0x4D = "Mu", 0x4E = "Nu", 0x4F = "Omicron", 0x50 = "Pi",
	0x51 = "Theta", 0x52 = "Rho", 0x53 = "Sigma", 0x54 = "Tau",
	0x55 = "Upsilon", 0x56 = "sigma1", 0x57 = "Omega", 0x58 = "Xi",
	0x59 = "Psi", 0x5A = "Zeta",
	0x61 = "alpha", 0x62 = "beta", 0x63 = "chi", 0x64 = "delta",
	0x65 = "epsilon", 0x66 = "phi", 0x67 = "gamma", 0x68 = "eta",
	0x69 = "iota", 0x6A = "phi1", 0x6B = "kappa", 0x6C = "lambda",
	0x6D = "mu", 0x6E = "nu", 0x6F = "omicron", 0x70 = "pi",
	0x71 = "theta", 0x72 = "rho", 0x73 = "sigma", 0x74 = "tau",
	0x75 = "upsilon", 0x76 = "omega1", 0x77 = "omega", 0x78 = "xi",
	0x79 = "psi", 0x7A = "zeta",
	0xA3 = "lessequal", 0xA4 = "fraction", 0xA5 = "infinity", 0xA6 = "florin",
	0xB0 = "degree", 0xB1 = "plusminus", 0xB2 = "second", 0xB3 = "greaterequal",
	0xB4 = "multiply", 0xB5 = "proportional", 0xB6 = "partialdiff", 0xB7 = "bullet",
	0xB8 = "divide", 0xB9 = "notequal", 0xBA = "equivalence", 0xBB = "approxequal",
	0xBC = "ellipsis", 0xD6 = "radical", 0xE5 = "summation", 0xF2 = "integral",
}

ZAPF_DINGBATS_ENCODING := [256]string{
	0x20 = "space", 0x21 = "a1", 0x22 = "a2", 0x23 = "a202", 0x24 = "a3",
	0x25 = "a4", 0x26 = "a5", 0x27 = "a119", 0x28 = "a118", 0x29 = "a117",
	0x2A = "a11", 0x2B = "a12", 0x2C = "a13", 0x2D = "a14", 0x2E = "a15",
	0x2F = "a16", 0x30 = "a105", 0x31 = "a17", 0x32 = "a18", 0x33 = "a19",
	0x34 = "a20", 0x35 = "a21", 0x36 = "a22", 0x37 = "a23", 0x38 = "a24",
	0x39 = "a25", 0x3A = "a26", 0x3B = "a27", 0x3C = "a28", 0x3D = "a6",
	0x3E = "a7", 0x3F = "a8", 0x40 = "a9", 0x41 = "a10", 0x42 = "a29",
	0x43 = "a30", 0x44 = "a31", 0x45 = "a32", 0x46 = "a33", 0x47 = "a34",
	0x48 = "a35", 0x49 = "a36", 0x4A = "a37", 0x4B = "a38", 0x4C = "a39",
	0x4D = "a40", 0x4E = "a41", 0x4F = "a42", 0x50 = "a43", 0x51 = "a44",
	0x52 = "a45", 0x53 = "a46", 0x54 = "a47", 0x55 = "a48", 0x56 = "a49",
	0x57 = "a50", 0x58 = "a51", 0x59 = "a52", 0x5A = "a53", 0x5B = "a54",
	0x5C = "a55", 0x5D = "a56", 0x5E = "a57", 0x5F = "a58", 0x60 = "a59",
	0x61 = "a60", 0x62 = "a61", 0x63 = "a62", 0x64 = "a63", 0x65 = "a64",
	0x66 = "a65", 0x67 = "a66", 0x68 = "a67", 0x69 = "a68", 0x6A = "a69",
	0x6B = "a70", 0x6C = "a71", 0x6D = "a72", 0x6E = "a73", 0x6F = "a74",
	0x70 = "a203", 0x71 = "a75", 0x72 = "a204", 0x73 = "a76", 0x74 = "a77",
	0x75 = "a78", 0x76 = "a79", 0x77 = "a81", 0x78 = "a82", 0x79 = "a83",
	0x7A = "a84", 0x7B = "a97", 0x7C = "a98", 0x7D = "a99", 0x7E = "a100",
	0xA1 = "a101", 0xA2 = "a102", 0xA3 = "a103", 0xA4 = "a104",
	0xA5 = "a106", 0xA6 = "a107", 0xA7 = "a108", 0xA8 = "a112",
	0xA9 = "a111", 0xAA = "a110", 0xAB = "a109", 0xAC = "a120",
	0xAD = "a121", 0xAE = "a122", 0xAF = "a123", 0xB0 = "a124",
	0xB1 = "a125", 0xB2 = "a126", 0xB3 = "a127", 0xB4 = "a128",
	0xB5 = "a129", 0xB6 = "a130", 0xB7 = "a131", 0xB8 = "a132",
	0xB9 = "a133", 0xBA = "a134", 0xBB = "a135", 0xBC = "a136",
	0xBD = "a137", 0xBE = "a138", 0xBF = "a139", 0xC0 = "a140",
	0xC1 = "a141", 0xC2 = "a142", 0xC3 = "a143", 0xC4 = "a144",
	0xC5 = "a145", 0xC6 = "a146", 0xC7 = "a147", 0xC8 = "a148",
	0xC9 = "a149", 0xCA = "a150", 0xCB = "a151", 0xCC = "a152",
	0xCD = "a153", 0xCE = "a154", 0xCF = "a155", 0xD0 = "a156",
	0xD1 = "a157", 0xD2 = "a158", 0xD3 = "a159", 0xD4 = "a160",
	0xD5 = "a161", 0xD6 = "a163", 0xD7 = "a164", 0xD8 = "a196",
	0xD9 = "a165", 0xDA = "a192", 0xDB = "a166", 0xDC = "a167",
	0xDD = "a168", 0xDE = "a169", 0xDF = "a170", 0xE0 = "a171",
	0xE1 = "a172", 0xE2 = "a173", 0xE3 = "a162", 0xE4 = "a174",
	0xE5 = "a175", 0xE6 = "a176", 0xE7 = "a177", 0xE8 = "a178",
	0xE9 = "a179", 0xEA = "a193", 0xEB = "a180", 0xEC = "a199",
	0xED = "a181", 0xEE = "a200", 0xEF = "a182", 0xF1 = "a201",
	0xF2 = "a183", 0xF3 = "a184", 0xF4 = "a197", 0xF5 = "a185",
	0xF6 = "a194", 0xF7 = "a198", 0xF8 = "a186", 0xF9 = "a195",
	0xFA = "a187", 0xFB = "a188", 0xFC = "a189", 0xFD = "a190",
	0xFE = "a191",
}

@(private="file")
_AGL_Pair :: struct {
	name: string,
	r:    rune,
}

// Sorted by name for O(log N) binary lookup, covering ASCII, Latin-1, WinAnsi, MacRoman,
// standard Type1/Symbol, ligatures, and complete ZapfDingbats (a1..a206).
@(private="file")
_AGL_TABLE := [?]_AGL_Pair{
	{"A", 'A'}, {"AE", 'Æ'}, {"Aacute", 'Á'}, {"Abreve", 'Ă'}, {"Acircumflex", 'Â'},
	{"Adieresis", 'Ä'}, {"Agrave", 'À'}, {"Alpha", 'Α'}, {"Amacron", 'Ā'}, {"Aogonek", 'Ą'},
	{"Aring", 'Å'}, {"Atilde", 'Ã'}, {"B", 'B'}, {"Beta", 'Β'}, {"C", 'C'},
	{"Cacute", 'Ć'}, {"Ccaron", 'Č'}, {"Ccedilla", 'Ç'}, {"Chi", 'Χ'}, {"D", 'D'},
	{"Dcaron", 'Ď'}, {"Dcroat", 'Đ'}, {"Delta", 'Δ'}, {"E", 'E'}, {"Eacute", 'É'},
	{"Ecaron", 'Ě'}, {"Ecircumflex", 'Ê'}, {"Edieresis", 'Ë'}, {"Egrave", 'È'}, {"Emacron", 'Ē'},
	{"Eogonek", 'Ę'}, {"Epsilon", 'Ε'}, {"Eta", 'Η'}, {"Eth", 'Ð'}, {"Euro", '€'},
	{"F", 'F'}, {"G", 'G'}, {"Gamma", 'Γ'}, {"Gbreve", 'Ğ'}, {"H", 'H'},
	{"I", 'I'}, {"Iacute", 'Í'}, {"Icircumflex", 'Î'}, {"Idieresis", 'Ï'}, {"Idotaccent", 'İ'},
	{"Igrave", 'Ì'}, {"Imacron", 'Ī'}, {"Iogonek", 'Į'}, {"Iota", 'Ι'}, {"J", 'J'},
	{"K", 'K'}, {"Kappa", 'Κ'}, {"L", 'L'}, {"Lacute", 'Ĺ'}, {"Lambda", 'Λ'},
	{"Lcaron", 'Ľ'}, {"Lslash", 'Ł'}, {"M", 'M'}, {"Mu", 'Μ'}, {"N", 'N'},
	{"Nacute", 'Ń'}, {"Ncaron", 'Ň'}, {"Ntilde", 'Ñ'}, {"Nu", 'Ν'}, {"O", 'O'},
	{"OE", 'Œ'}, {"Oacute", 'Ó'}, {"Ocircumflex", 'Ô'}, {"Odieresis", 'Ö'}, {"Ograve", 'Ò'},
	{"Ohungarumlaut", 'Ő'}, {"Omacron", 'Ō'}, {"Omega", 'Ω'}, {"Omicron", 'Ο'}, {"Oslash", 'Ø'},
	{"Otilde", 'Õ'}, {"P", 'P'}, {"Phi", 'Φ'}, {"Pi", 'Π'}, {"Psi", 'Ψ'},
	{"Q", 'Q'}, {"R", 'R'}, {"Racute", 'Ŕ'}, {"Rcaron", 'Ř'}, {"Rho", 'Ρ'},
	{"S", 'S'}, {"Sacute", 'Ś'}, {"Scaron", 'Š'}, {"Scedilla", 'Ş'}, {"Scommaaccent", 'Ș'},
	{"Sigma", 'Σ'}, {"T", 'T'}, {"Tau", 'Τ'}, {"Tcaron", 'Ť'}, {"Tcedilla", 'Ţ'},
	{"Tcommaaccent", 'Ț'}, {"Theta", 'Θ'}, {"Thorn", 'Þ'}, {"U", 'U'}, {"Uacute", 'Ú'},
	{"Ucircumflex", 'Û'}, {"Udieresis", 'Ü'}, {"Ugrave", 'Ù'}, {"Uhungarumlaut", 'Ű'}, {"Umacron", 'Ū'},
	{"Upsilon", 'Υ'}, {"Uring", 'Ů'}, {"V", 'V'}, {"W", 'W'}, {"X", 'X'},
	{"Xi", 'Ξ'}, {"Y", 'Y'}, {"Yacute", 'Ý'}, {"Ydieresis", 'Ÿ'}, {"Z", 'Z'},
	{"Zacute", 'Ź'}, {"Zcaron", 'Ž'}, {"Zdotaccent", 'Ż'}, {"Zeta", 'Ζ'},
	{"a", 'a'}, {"a1", '✁'}, {"a10", '✡'}, {"a100", '❞'}, {"a101", '❡'},
	{"a102", '❢'}, {"a103", '❣'}, {"a104", '❤'}, {"a105", '➜'}, {"a106", '❥'},
	{"a107", '❦'}, {"a108", '❧'}, {"a109", '♣'}, {"a11", '✢'}, {"a110", '♦'},
	{"a111", '♥'}, {"a112", '♠'}, {"a117", '☎'}, {"a118", '✆'}, {"a119", '✉'},
	{"a12", '✣'}, {"a120", '①'}, {"a121", '②'}, {"a122", '③'}, {"a123", '④'},
	{"a124", '⑤'}, {"a125", '⑥'}, {"a126", '⑦'}, {"a127", '⑧'}, {"a128", '⑨'},
	{"a129", '⑩'}, {"a13", '✤'}, {"a130", '❶'}, {"a131", '❷'}, {"a132", '❸'},
	{"a133", '❹'}, {"a134", '❺'}, {"a135", '❻'}, {"a136", '❼'}, {"a137", '❽'},
	{"a138", '❾'}, {"a139", '❿'}, {"a14", '✥'}, {"a140", '➀'}, {"a141", '➁'},
	{"a142", '➂'}, {"a143", '➃'}, {"a144", '➄'}, {"a145", '➅'}, {"a146", '➆'},
	{"a147", '➇'}, {"a148", '➈'}, {"a149", '➉'}, {"a15", '✦'}, {"a150", '➊'},
	{"a151", '➋'}, {"a152", '➌'}, {"a153", '➍'}, {"a154", '➎'}, {"a155", '➏'},
	{"a156", '➐'}, {"a157", '➑'}, {"a158", '➒'}, {"a159", '➓'}, {"a16", '✧'},
	{"a160", '➔'}, {"a161", '→'}, {"a162", '➢'}, {"a163", '↔'}, {"a164", '↕'},
	{"a165", '↘'}, {"a166", '➞'}, {"a167", '➟'}, {"a168", '➠'}, {"a169", '➡'},
	{"a17", '★'}, {"a170", '➢'}, {"a171", '➣'}, {"a172", '➤'}, {"a173", '➥'},
	{"a174", '➦'}, {"a175", '➧'}, {"a176", '➨'}, {"a177", '➩'}, {"a178", '➪'},
	{"a179", '➫'}, {"a18", '✩'}, {"a180", '➬'}, {"a181", '➭'}, {"a182", '➮'},
	{"a183", '➯'}, {"a184", '➱'}, {"a185", '➲'}, {"a186", '➳'}, {"a187", '➴'},
	{"a188", '➵'}, {"a189", '➶'}, {"a19", '✪'}, {"a190", '➷'}, {"a191", '➸'},
	{"a192", '↗'}, {"a193", '➔'}, {"a194", '➳'}, {"a195", '➵'}, {"a196", '➣'},
	{"a197", '➢'}, {"a198", '➔'}, {"a199", '➥'}, {"a2", '✂'}, {"a20", '✫'},
	{"a200", '➦'}, {"a201", '➯'}, {"a202", '✃'}, {"a203", '❁'}, {"a204", '❂'},
	{"a21", '✬'}, {"a22", '✭'}, {"a23", '✮'}, {"a24", '✯'}, {"a25", '✰'},
	{"a26", '✱'}, {"a27", '✲'}, {"a28", '✳'}, {"a29", '✴'}, {"a3", '✄'},
	{"a30", '✵'}, {"a31", '✶'}, {"a32", '✷'}, {"a33", '✸'}, {"a34", '✹'},
	{"a35", '✺'}, {"a36", '✻'}, {"a37", '✼'}, {"a38", '✽'}, {"a39", '✾'},
	{"a4", '☎'}, {"a40", '✿'}, {"a41", '❀'}, {"a42", '❁'}, {"a43", '❂'},
	{"a44", '❃'}, {"a45", '❄'}, {"a46", '❅'}, {"a47", '❆'}, {"a48", '❇'},
	{"a49", '❈'}, {"a5", '✆'}, {"a50", '❉'}, {"a51", '❊'}, {"a52", '❋'},
	{"a53", '●'}, {"a54", '❍'}, {"a55", '■'}, {"a56", '❏'}, {"a57", '❐'},
	{"a58", '❑'}, {"a59", '❒'}, {"a6", '✝'}, {"a60", '▲'}, {"a61", '▼'},
	{"a62", '◆'}, {"a63", '❖'}, {"a64", '◗'}, {"a65", '❘'}, {"a66", '❙'},
	{"a67", '❚'}, {"a68", '❛'}, {"a69", '❜'}, {"a7", '✞'}, {"a70", '❝'},
	{"a71", '❞'}, {"a72", '❴'}, {"a73", '❵'}, {"a74", '➔'}, {"a75", '➜'},
	{"a76", '➝'}, {"a77", '➞'}, {"a78", '➟'}, {"a79", '➠'}, {"a8", '✟'},
	{"a81", '➔'}, {"a82", '→'}, {"a83", '↔'}, {"a84", '↕'}, {"a9", '✠'},
	{"a97", '❛'}, {"a98", '❜'}, {"a99", '❝'},
	{"aacute", 'á'}, {"abreve", 'ă'}, {"acircumflex", 'â'}, {"acute", '´'},
	{"adieresis", 'ä'}, {"ae", 'æ'}, {"agrave", 'à'}, {"alpha", 'α'}, {"amacron", 'ā'},
	{"ampersand", '&'}, {"aogonek", 'ą'}, {"apple", ''}, {"approxequal", '≈'}, {"aring", 'å'},
	{"asciicircum", '^'}, {"asciitilde", '~'}, {"asterisk", '*'}, {"asteriskmath", '∗'},
	{"at", '@'}, {"atilde", 'ã'},
	{"b", 'b'}, {"backslash", '\\'}, {"bar", '|'}, {"beta", 'β'}, {"braceleft", '{'},
	{"braceright", '}'}, {"bracketleft", '['}, {"bracketright", ']'}, {"breve", '˘'},
	{"brokenbar", '¦'}, {"bullet", '•'},
	{"c", 'c'}, {"cacute", 'ć'}, {"caron", 'ˇ'}, {"ccaron", 'č'}, {"ccedilla", 'ç'},
	{"cedilla", '¸'}, {"cent", '¢'}, {"chi", 'χ'}, {"circumflex", 'ˆ'}, {"colon", ':'},
	{"comma", ','}, {"congruent", '≅'}, {"copyright", '©'}, {"cr", '\r'}, {"currency", '¤'},
	{"d", 'd'}, {"dagger", '†'}, {"daggerdbl", '‡'}, {"dcaron", 'ď'}, {"dcroat", 'đ'},
	{"degree", '°'}, {"delta", 'δ'}, {"dieresis", '¨'}, {"divide", '÷'}, {"dollar", '$'},
	{"dotaccent", '˙'}, {"dotlessi", 'ı'},
	{"e", 'e'}, {"eacute", 'é'}, {"ecaron", 'ě'}, {"ecircumflex", 'ê'}, {"edieresis", 'ë'},
	{"egrave", 'è'}, {"eight", '8'}, {"ellipsis", '…'}, {"emacron", 'ē'}, {"emdash", '—'},
	{"endash", '–'}, {"eogonek", 'ę'}, {"epsilon", 'ε'}, {"equal", '='}, {"equivalence", '≡'},
	{"eta", 'η'}, {"eth", 'ð'}, {"exclam", '!'}, {"exclamdown", '¡'}, {"existential", '∃'},
	{"f", 'f'}, {"ff", 'ﬀ'}, {"ffi", 'ﬃ'}, {"ffl", 'ﬄ'}, {"fi", 'ﬁ'}, {"five", '5'},
	{"fl", 'ﬂ'}, {"florin", 'ƒ'}, {"four", '4'}, {"fraction", '⁄'},
	{"g", 'g'}, {"gamma", 'γ'}, {"gbreve", 'ğ'}, {"germandbls", 'ß'}, {"grave", '`'},
	{"greater", '>'}, {"greaterequal", '≥'}, {"guillemotleft", '«'}, {"guillemotright", '»'},
	{"guilsinglleft", '‹'}, {"guilsinglright", '›'},
	{"h", 'h'}, {"hungarumlaut", '˝'}, {"hyphen", '-'},
	{"i", 'i'}, {"iacute", 'í'}, {"icircumflex", 'î'}, {"idieresis", 'ï'}, {"igrave", 'ì'},
	{"imacron", 'ī'}, {"infinity", '∞'}, {"integral", '∫'}, {"iogonek", 'į'}, {"iota", 'ι'},
	{"j", 'j'}, {"k", 'k'}, {"kappa", 'κ'}, {"l", 'l'}, {"lacute", 'ĺ'}, {"lambda", 'λ'},
	{"lcaron", 'ľ'}, {"less", '<'}, {"lessequal", '≤'}, {"lf", '\n'}, {"logicalnot", '¬'},
	{"lozenge", '◊'}, {"lslash", 'ł'},
	{"m", 'm'}, {"macron", '¯'}, {"minus", '−'}, {"mu", 'μ'}, {"multiply", '×'},
	{"n", 'n'}, {"nacute", 'ń'}, {"ncaron", 'ň'}, {"nine", '9'}, {"notequal", '≠'},
	{"ntilde", 'ñ'}, {"nu", 'ν'}, {"numbersign", '#'},
	{"o", 'o'}, {"oacute", 'ó'}, {"ocircumflex", 'ô'}, {"odieresis", 'ö'}, {"oe", 'œ'},
	{"ogonek", '˛'}, {"ograve", 'ò'}, {"ohungarumlaut", 'ő'}, {"omacron", 'ō'}, {"omega", 'ω'},
	{"omega1", 'ϖ'}, {"omicron", 'ο'}, {"one", '1'}, {"onehalf", '½'}, {"onequarter", '¼'},
	{"onesuperior", '¹'}, {"ordfeminine", 'ª'}, {"ordmasculine", 'º'}, {"oslash", 'ø'},
	{"otilde", 'õ'},
	{"p", 'p'}, {"paragraph", '¶'}, {"parenleft", '('}, {"parenright", ')'}, {"partialdiff", '∂'},
	{"percent", '%'}, {"period", '.'}, {"periodcentered", '·'}, {"perthousand", '‰'},
	{"phi", 'φ'}, {"phi1", 'ϕ'}, {"pi", 'π'}, {"plus", '+'}, {"plusminus", '±'},
	{"product", '∏'}, {"proportional", '∝'}, {"psi", 'ψ'},
	{"q", 'q'}, {"question", '?'}, {"questiondown", '¿'}, {"quotedbl", '"'},
	{"quotedblbase", '„'}, {"quotedblleft", '“'}, {"quotedblright", '”'},
	{"quoteleft", '‘'}, {"quoteright", '’'}, {"quotesinglbase", '‚'}, {"quotesingle", '\''},
	{"r", 'r'}, {"racute", 'ŕ'}, {"radical", '√'}, {"rcaron", 'ř'}, {"registered", '®'},
	{"rho", 'ρ'}, {"ring", '˚'},
	{"s", 's'}, {"sacute", 'ś'}, {"scaron", 'š'}, {"scedilla", 'ş'}, {"scommaaccent", 'ș'},
	{"second", '″'}, {"section", '§'}, {"semicolon", ';'}, {"seven", '7'}, {"sigma", 'σ'},
	{"sigma1", 'ς'}, {"six", '6'}, {"slash", '/'}, {"space", ' '}, {"sterling", '£'},
	{"suchthat", '∋'}, {"summation", '∑'},
	{"t", 't'}, {"tab", '\t'}, {"tau", 'τ'}, {"tcaron", 'ť'}, {"tcedilla", 'ţ'},
	{"tcommaaccent", 'ț'}, {"theta", 'θ'}, {"theta1", 'ϑ'}, {"thorn", 'þ'}, {"three", '3'},
	{"threequarters", '¾'}, {"threesuperior", '³'}, {"tilde", '˜'}, {"trademark", '™'},
	{"two", '2'}, {"twosuperior", '²'},
	{"u", 'u'}, {"uacute", 'ú'}, {"ucircumflex", 'û'}, {"udieresis", 'ü'}, {"ugrave", 'ù'},
	{"uhungarumlaut", 'ű'}, {"umacron", 'ū'}, {"underscore", '_'}, {"universal", '∀'},
	{"upsilon", 'υ'}, {"uring", 'ů'},
	{"v", 'v'}, {"w", 'w'}, {"x", 'x'}, {"xi", 'ξ'},
	{"y", 'y'}, {"yacute", 'ý'}, {"ydieresis", 'ÿ'}, {"yen", '¥'},
	{"z", 'z'}, {"zacute", 'ź'}, {"zcaron", 'ž'}, {"zdotaccent", 'ż'}, {"zero", '0'},
	{"zeta", 'ζ'},
}

@(private="file", require_results)
_lookup_agl_or_dingbat :: proc "contextless" (name: string) -> (r: rune, ok: bool) {
	lo := 0
	hi := len(_AGL_TABLE) - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		entry := _AGL_TABLE[mid]
		if entry.name == name {
			return entry.r, true
		}
		if entry.name < name {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return 0, false
}

// Resolves standard Adobe Glyph List `afiiNNNNN` glyph names (Cyrillic, Hebrew, Arabic, common symbols).
@(private="file", require_results)
_lookup_afii_name :: proc "contextless" (name: string) -> (r: rune, ok: bool) {
	if len(name) != 9 || name[:4] != "afii" {
		return 0, false
	}
	num := u32(0)
	for i in 4..<9 {
		c := name[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		num = num * 10 + u32(c - '0')
	}
	switch {
	case num >= 10017 && num <= 10022:
		return rune(0x0410 + (num - 10017)), true // А..Е
	case num == 10023:
		return 0x0401, true // Ё
	case num >= 10024 && num <= 10049:
		return rune(0x0416 + (num - 10024)), true // Ж..Я
	case num >= 10050 && num <= 10062:
		// Extended Cyrillic uppercase (Ђ, Ѓ, Є, Ѕ, І, Ї, Ј, Љ, Њ, Ћ, Ќ, Ў, Џ)
		ext_up := [13]rune{0x0402, 0x0403, 0x0404, 0x0405, 0x0406, 0x0407, 0x0408, 0x0409, 0x040A, 0x040B, 0x040C, 0x040E, 0x040F}
		return ext_up[num - 10050], true
	case num >= 10065 && num <= 10070:
		return rune(0x0430 + (num - 10065)), true // а..е
	case num == 10071:
		return 0x0451, true // ё
	case num >= 10072 && num <= 10097:
		return rune(0x0436 + (num - 10072)), true // ж..я
	case num >= 10098 && num <= 10110:
		// Extended Cyrillic lowercase (ђ, ѓ, є, ѕ, і, ї, ј, љ, њ, ћ, ќ, ў, џ)
		ext_lo := [13]rune{0x0452, 0x0453, 0x0454, 0x0455, 0x0456, 0x0457, 0x0458, 0x0459, 0x045A, 0x045B, 0x045C, 0x045E, 0x045F}
		return ext_lo[num - 10098], true
	case num == 10145:
		return 0x0490, true // Ґ
	case num == 10193:
		return 0x0491, true // ґ
	case num >= 57664 && num <= 57690:
		return rune(0x05D0 + (num - 57664)), true // Hebrew א..ת
	case num == 61352:
		return 0x2116, true // №
	}
	return 0, false
}
