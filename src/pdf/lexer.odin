package haydee_pdf

import "core:strconv"

Token_Kind :: enum u8 {
	EOF,
	Int,
	Real,
	Name,
	String,
	Bool,
	Null,
	Array_Start,
	Array_End,
	Dict_Start,
	Dict_End,
	Keyword,
}

Token :: struct {
	kind:     Token_Kind,
	int_val:  i64,
	real_val: f64,
	bool_val: bool,
	is_hex:   bool,
	text:     string,
	bytes:    []u8,
	offset:   i64,
}

Lexer :: struct {
	src:         ^Source,
	pos:         i64,
	limit:       i64,
	max_tokens:  int,
	token_count: int,
}

lexer_init :: proc(src: ^Source, start_offset: i64 = 0, limit: i64 = -1, max_tokens: int = 1_000_000) -> Lexer {
	lim := limit
	if lim < 0 || lim > src.size {
		lim = src.size
	}
	pos := max(start_offset, i64(0))
	if pos > lim {
		pos = lim
	}
	return Lexer{
		src        = src,
		pos        = pos,
		limit      = lim,
		max_tokens = max_tokens,
	}
}

// ISO 32000-1 §7.2.2 Table 1: White-space characters.
is_pdf_whitespace :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == 0x00 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D || b == 0x20
}

// ISO 32000-1 §7.2.2 Table 2: Delimiter characters.
is_pdf_delimiter :: #force_inline proc "contextless" (b: u8) -> bool {
	switch b {
	case '(', ')', '<', '>', '[', ']', '{', '}', '/', '%':
		return true
	}
	return false
}

is_pdf_regular :: #force_inline proc "contextless" (b: u8) -> bool {
	return !is_pdf_whitespace(b) && !is_pdf_delimiter(b)
}

@(private)
hex_val :: #force_inline proc "contextless" (b: u8) -> (u8, bool) {
	switch b {
	case '0'..='9':
		return b - '0', true
	case 'a'..='f':
		return b - 'a' + 10, true
	case 'A'..='F':
		return b - 'A' + 10, true
	}
	return 0, false
}

@(private)
lexer_peek_byte :: #force_inline proc(l: ^Lexer) -> (u8, bool) {
	if l.pos >= l.limit {
		return 0, false
	}
	return source_read_byte(l.src, l.pos)
}

@(private)
lexer_peek_byte_at :: #force_inline proc(l: ^Lexer, offset: i64) -> (u8, bool) {
	if offset < 0 || offset >= l.limit {
		return 0, false
	}
	return source_read_byte(l.src, offset)
}

// Skip PDF whitespace and % comments until next token or limit.
lexer_skip_ws_and_comments :: proc(l: ^Lexer) {
	if l.src.kind == .Slice {
		data := l.src.data
		pos := int(l.pos)
		lim := int(min(l.limit, l.src.size))
		#no_bounds_check for pos < lim {
			b := data[pos]
			if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 || b == 0x0C || b == 0x00 {
				pos += 1
				continue
			}
			if b == '%' {
				pos += 1
				for pos < lim {
					cb := data[pos]
					pos += 1
					if cb == '\r' || cb == '\n' {
						break
					}
				}
				continue
			}
			l.pos = i64(pos)
			return
		}
		l.pos = i64(pos)
		return
	}
	for l.pos < l.limit {
		b, ok := source_read_byte(l.src, l.pos)
		if !ok {
			l.pos = l.limit
			return
		}
		if is_pdf_whitespace(b) {
			l.pos += 1
			continue
		}
		if b == '%' {
			l.pos += 1
			for l.pos < l.limit {
				cb, cok := source_read_byte(l.src, l.pos)
				if !cok {
					l.pos = l.limit
					return
				}
				l.pos += 1
				if cb == '\r' || cb == '\n' {
					break
				}
			}
			continue
		}
		return
	}
}

@(private)
lexer_count_token :: #force_inline proc(l: ^Lexer) -> Error {
	if l.max_tokens > 0 && l.token_count >= l.max_tokens {
		return .Token_Limit_Exceeded
	}
	l.token_count += 1
	return .None
}

// lexer_next_token reads the next PDF token lazily from l.pos.
// Allocations occur only for Name, String, or Keyword tokens using the passed allocator.
lexer_next_token :: proc(l: ^Lexer, allocator := context.allocator) -> (tok: Token, err: Error) {
	lexer_skip_ws_and_comments(l)
	if l.pos >= l.limit {
		return Token{kind = .EOF, offset = l.pos}, .None
	}

	lexer_count_token(l) or_return

	start := l.pos
	b, ok := lexer_peek_byte(l)
	if !ok {
		return Token{kind = .EOF, offset = start}, .None
	}

	switch b {
	case '[':
		l.pos += 1
		return Token{kind = .Array_Start, offset = start}, .None
	case ']':
		l.pos += 1
		return Token{kind = .Array_End, offset = start}, .None
	case '(':
		return lex_literal_string(l, start, allocator)
	case ')':
		return Token{}, .Malformed_Object
	case '<':
		next, has_next := lexer_peek_byte_at(l, l.pos + 1)
		if has_next && next == '<' {
			l.pos += 2
			return Token{kind = .Dict_Start, offset = start}, .None
		}
		return lex_hex_string(l, start, allocator)
	case '>':
		next, has_next := lexer_peek_byte_at(l, l.pos + 1)
		if has_next && next == '>' {
			l.pos += 2
			return Token{kind = .Dict_End, offset = start}, .None
		}
		return Token{}, .Malformed_Object
	case '/':
		return lex_name(l, start, allocator)
	case '{', '}':
		// PostScript delimiters; return as 1-byte keyword if encountered in content.
		l.pos += 1
		buf, alloc_err := make([]u8, 1, allocator)
		if alloc_err != nil {
			return Token{}, .Out_Of_Memory
		}
		buf[0] = b
		return Token{kind = .Keyword, text = string(buf), offset = start}, .None
	case '+', '-', '.', '0'..='9':
		return lex_number_or_keyword(l, start, allocator)
	case:
		return lex_keyword(l, start, allocator)
	}
}

@(private)
lex_name :: proc(l: ^Lexer, start: i64, allocator := context.allocator) -> (Token, Error) {
	l.pos += 1 // skip '/'
	buf := make([dynamic]u8, 0, 32, allocator)

	for l.pos < l.limit {
		b, ok := lexer_peek_byte(l)
		if !ok || !is_pdf_regular(b) {
			break
		}
		if len(buf) >= MAX_NAME_LEN {
			delete(buf)
			return Token{}, .Malformed_Name
		}
		if b == '#' {
			h1, ok1 := lexer_peek_byte_at(l, l.pos + 1)
			h2, ok2 := lexer_peek_byte_at(l, l.pos + 2)
			if !ok1 || !ok2 {
				delete(buf)
				return Token{}, .Malformed_Name
			}
			v1, hv1 := hex_val(h1)
			v2, hv2 := hex_val(h2)
			if !hv1 || !hv2 {
				delete(buf)
				return Token{}, .Malformed_Name
			}
			decoded := (v1 << 4) | v2
			// ISO 32000-1 §7.3.5: #00 shall not be used in a name.
			if decoded == 0 {
				delete(buf)
				return Token{}, .Malformed_Name
			}
			append(&buf, decoded)
			l.pos += 3
			continue
		}
		append(&buf, b)
		l.pos += 1
	}

	if len(buf) == 0 {
		delete(buf)
		return Token{
			kind   = .Name,
			text   = "",
			offset = start,
		}, .None
	}
	return Token{
		kind   = .Name,
		text   = string(buf[:]),
		offset = start,
	}, .None
}

@(private)
lex_literal_string :: proc(l: ^Lexer, start: i64, allocator := context.allocator) -> (Token, Error) {
	l.pos += 1 // skip opening '('
	buf := make([dynamic]u8, 0, 64, allocator)
	paren_depth := 1

	for l.pos < l.limit {
		b, ok := lexer_peek_byte(l)
		if !ok {
			delete(buf)
			return Token{}, .Unexpected_EOF
		}
		l.pos += 1

		if b == '(' {
			paren_depth += 1
			if paren_depth > MAX_STRING_DEPTH {
				delete(buf)
				return Token{}, .Malformed_String
			}
			if len(buf) >= MAX_STRING_LEN {
				delete(buf)
				return Token{}, .Malformed_String
			}
			append(&buf, '(')
			continue
		}
		if b == ')' {
			paren_depth -= 1
			if paren_depth == 0 {
				res_bytes := buf[:]
				if len(res_bytes) == 0 {
					delete(buf)
					res_bytes = nil
				}
				return Token{
					kind   = .String,
					is_hex = false,
					bytes  = res_bytes,
					offset = start,
				}, .None
			}
			if len(buf) >= MAX_STRING_LEN {
				delete(buf)
				return Token{}, .Malformed_String
			}
			append(&buf, ')')
			continue
		}
		if b == '\\' {
			esc, eok := lexer_peek_byte(l)
			if !eok {
				delete(buf)
				return Token{}, .Unexpected_EOF
			}
			l.pos += 1
			switch esc {
			case 'n':
				if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
				append(&buf, '\n')
			case 'r':
				if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
				append(&buf, '\r')
			case 't':
				if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
				append(&buf, '\t')
			case 'b':
				if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
				append(&buf, '\b')
			case 'f':
				if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
				append(&buf, '\f')
			case '(', ')', '\\':
				if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
				append(&buf, esc)
			case '\r':
				// Line continuation: consume optional following '\n'
				if next, nok := lexer_peek_byte(l); nok && next == '\n' {
					l.pos += 1
				}
			case '\n':
				// Line continuation: produce nothing
			case '0'..='7':
				oct := u32(esc - '0')
				for i := 0; i < 2; i += 1 {
					d, dok := lexer_peek_byte(l)
					if dok && d >= '0' && d <= '7' {
						oct = (oct << 3) | u32(d - '0')
						l.pos += 1
					} else {
						break
					}
				}
				if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
				append(&buf, u8(oct & 0xFF))
			case:
				// ISO 32000-1 §7.3.4.2: reverse solidus before non-special char is ignored.
				if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
				append(&buf, esc)
			}
			continue
		}
		if b == '\r' {
			// Unescaped CR or CRLF normalizes to LF (0x0A).
			if next, nok := lexer_peek_byte(l); nok && next == '\n' {
				l.pos += 1
			}
			if len(buf) >= MAX_STRING_LEN { delete(buf); return Token{}, .Malformed_String }
			append(&buf, '\n')
			continue
		}

		if len(buf) >= MAX_STRING_LEN {
			delete(buf)
			return Token{}, .Malformed_String
		}
		append(&buf, b)
	}

	delete(buf)
	return Token{}, .Unexpected_EOF
}

@(private)
lex_hex_string :: proc(l: ^Lexer, start: i64, allocator := context.allocator) -> (Token, Error) {
	l.pos += 1 // skip '<'
	buf := make([dynamic]u8, 0, 32, allocator)
	have_hi := false
	hi: u8 = 0

	for l.pos < l.limit {
		b, ok := lexer_peek_byte(l)
		if !ok {
			delete(buf)
			return Token{}, .Unexpected_EOF
		}
		l.pos += 1

		if b == '>' {
			if have_hi {
				if len(buf) >= MAX_STRING_LEN {
					delete(buf)
					return Token{}, .Malformed_String
				}
				append(&buf, hi << 4)
			}
			res_bytes := buf[:]
			if len(res_bytes) == 0 {
				delete(buf)
				res_bytes = nil
			}
			return Token{
				kind   = .String,
				is_hex = true,
				bytes  = res_bytes,
				offset = start,
			}, .None
		}
		if is_pdf_whitespace(b) {
			continue
		}
		v, hv := hex_val(b)
		if !hv {
			delete(buf)
			return Token{}, .Malformed_String
		}
		if !have_hi {
			hi = v
			have_hi = true
		} else {
			if len(buf) >= MAX_STRING_LEN {
				delete(buf)
				return Token{}, .Malformed_String
			}
			append(&buf, (hi << 4) | v)
			have_hi = false
		}
	}

	delete(buf)
	return Token{}, .Unexpected_EOF
}

@(private)
lex_number_or_keyword :: proc(l: ^Lexer, start: i64, allocator := context.allocator) -> (Token, Error) {
	// Scan regular chars into fixed stack buffer to inspect whether it's a valid PDF number.
	raw: [MAX_NUMBER_LEN]u8 = ---
	raw_len := 0
	has_dot := false
	scan := l.pos
	for scan < l.limit {
		b, ok := lexer_peek_byte_at(l, scan)
		if !ok || !is_pdf_regular(b) {
			break
		}
		if b == '.' {
			has_dot = true
		}
		if raw_len >= MAX_NUMBER_LEN {
			// Real numbers with excess fractional digits (e.g. 400k-digit /Pi in filled-background):
			// ignore trailing fractional digits beyond MAX_NUMBER_LEN since f64 precision is ~17 digits.
			if has_dot && b >= '0' && b <= '9' {
				scan += 1
				continue
			}
			return Token{}, .Integer_Overflow
		}
		raw[raw_len] = b
		raw_len += 1
		scan += 1
	}

	s := string(raw[:raw_len])
	kind, iv, rv, num_err := parse_pdf_number(s)
	if num_err == .None {
		l.pos = scan
		if kind == .Int {
			return Token{kind = .Int, int_val = iv, offset = start}, .None
		}
		return Token{kind = .Real, real_val = rv, offset = start}, .None
	}
	// Tolerate missing whitespace before `endobj` glued onto a number (e.g. `55endobj` in bug1011159).
	if raw_len > 6 && s[raw_len - 6:] == "endobj" {
		prefix := s[:raw_len - 6]
		pkind, piv, prv, perr := parse_pdf_number(prefix)
		if perr == .None {
			l.pos = start + i64(raw_len - 6)
			if pkind == .Int {
				return Token{kind = .Int, int_val = piv, offset = start}, .None
			}
			return Token{kind = .Real, real_val = prv, offset = start}, .None
		}
	}
	if num_err == .Integer_Overflow || num_err == .Invalid_Number {
		// Check if it genuinely looked like a number (digits/sign/dot only) vs keyword (e.g. .notdef in PS).
		if looks_numeric(raw[:raw_len]) {
			return Token{}, num_err
		}
	}
	return lex_keyword(l, start, allocator)
}

@(private)
looks_numeric :: proc(s: []u8) -> bool {
	if len(s) == 0 {
		return false
	}
	if s[0] >= '0' && s[0] <= '9' {
		return true
	}
	i := 0
	if s[0] == '+' || s[0] == '-' {
		i = 1
		if i >= len(s) {
			return false
		}
	}
	has_digit := false
	for ; i < len(s); i += 1 {
		c := s[i]
		if c >= '0' && c <= '9' {
			has_digit = true
		} else if c != '.' && c != '+' && c != '-' {
			return false
		}
	}
	return has_digit
}

// parse_pdf_number parses an integer without signed overflow or a finite real number.
parse_pdf_number :: proc(s: string) -> (kind: Token_Kind, int_val: i64, real_val: f64, err: Error) {
	if len(s) == 0 {
		return .Keyword, 0, 0, .Invalid_Number
	}

	i := 0
	negative := false
	if s[0] == '+' {
		i = 1
	} else if s[0] == '-' {
		negative = true
		i = 1
	}
	if i >= len(s) {
		return .Keyword, 0, 0, .Invalid_Number
	}

	has_dot := false
	has_digit := false
	for j := i; j < len(s); j += 1 {
		c := s[j]
		if c >= '0' && c <= '9' {
			has_digit = true
		} else if c == '.' {
			if has_dot {
				return .Keyword, 0, 0, .Invalid_Number
			}
			has_dot = true
		} else {
			return .Keyword, 0, 0, .Invalid_Number
		}
	}
	if !has_digit {
		return .Keyword, 0, 0, .Invalid_Number
	}

	if !has_dot {
		// Parse into u64 with strict bounds check against i64 range:
		// positive max: 9223372036854775807 (max(i64))
		// negative max magnitude: 9223372036854775808 (|min(i64)|)
		limit_mag: u64 = u64(max(i64)) + 1 if negative else u64(max(i64))
		acc: u64 = 0
		for j := i; j < len(s); j += 1 {
			d := u64(s[j] - '0')
			if acc > (limit_mag - d) / 10 {
				return .Int, 0, 0, .Integer_Overflow
			}
			acc = acc * 10 + d
		}
		if negative {
			if acc == u64(max(i64)) + 1 {
				return .Int, min(i64), 0, .None
			}
			return .Int, -i64(acc), 0, .None
		}
		return .Int, i64(acc), 0, .None
	}

	val, ok := strconv.parse_f64(s)
	if !ok || is_nan_or_inf(val) {
		return .Real, 0, 0, .Invalid_Number
	}
	return .Real, 0, val, .None
}

@(private)
is_nan_or_inf :: #force_inline proc "contextless" (v: f64) -> bool {
	// NaN != NaN; +/-Inf has Inf - Inf == NaN
	return (v != v) || ((v - v) != 0)
}

@(private)
lex_keyword :: proc(l: ^Lexer, start: i64, allocator := context.allocator) -> (Token, Error) {
	// Fast stack peek first so true/false/null don't even allocate.
	buf: [64]u8 = ---
	blen := 0
	scan := l.pos
	for scan < l.limit {
		b, ok := lexer_peek_byte_at(l, scan)
		if !ok || !is_pdf_regular(b) {
			break
		}
		if blen < len(buf) {
			buf[blen] = b
		}
		blen += 1
		scan += 1
	}

	if blen == 0 {
		return Token{}, .Malformed_Object
	}

	if blen <= len(buf) {
		kw := string(buf[:blen])
		switch kw {
		case "true":
			l.pos = scan
			return Token{kind = .Bool, bool_val = true, offset = start}, .None
		case "false":
			l.pos = scan
			return Token{kind = .Bool, bool_val = false, offset = start}, .None
		case "null":
			l.pos = scan
			return Token{kind = .Null, offset = start}, .None
		}
	}

	if blen > MAX_NAME_LEN {
		return Token{}, .Malformed_Object
	}

	out, alloc_err := make([]u8, blen, allocator)
	if alloc_err != nil {
		return Token{}, .Out_Of_Memory
	}
	if blen <= len(buf) {
		copy(out, buf[:blen])
	} else {
		for idx := 0; idx < blen; idx += 1 {
			cb, cok := lexer_peek_byte_at(l, l.pos + i64(idx))
			if !cok {
				delete(out, allocator)
				return Token{}, .Unexpected_EOF
			}
			out[idx] = cb
		}
	}
	l.pos = scan
	return Token{kind = .Keyword, text = string(out), offset = start}, .None
}

// Zero-allocation value skipper for skipping huge /Kids arrays or dict entries in O(1) memory.
lexer_skip_value :: proc(l: ^Lexer, max_depth: int = MAX_CONTAINER_DEPTH) -> Error {
	depth := 0
	for {
		lexer_skip_ws_and_comments(l)
		if l.pos >= l.limit {
			if depth == 0 {
				return .Unexpected_EOF
			}
			return .Unexpected_EOF
		}

		lexer_count_token(l) or_return
		b, ok := lexer_peek_byte(l)
		if !ok {
			return .Unexpected_EOF
		}

		switch b {
		case '[':
			depth += 1
			if depth > max_depth {
				return .Container_Too_Deep
			}
			l.pos += 1
			continue
		case ']':
			if depth == 0 {
				return .Malformed_Object
			}
			l.pos += 1
			depth -= 1
			if depth == 0 {
				return .None
			}
			continue
		case '<':
			next, has_next := lexer_peek_byte_at(l, l.pos + 1)
			if has_next && next == '<' {
				depth += 1
				if depth > max_depth {
					return .Container_Too_Deep
				}
				l.pos += 2
				continue
			}
			skip_hex_string(l) or_return
			if depth == 0 {
				return .None
			}
			continue
		case '>':
			next, has_next := lexer_peek_byte_at(l, l.pos + 1)
			if !has_next || next != '>' || depth == 0 {
				return .Malformed_Object
			}
			l.pos += 2
			depth -= 1
			if depth == 0 {
				return .None
			}
			continue
		case '(':
			skip_literal_string(l) or_return
			if depth == 0 {
				return .None
			}
			continue
		case ')':
			return .Malformed_Object
		case '/':
			skip_name(l) or_return
			if depth == 0 {
				return .None
			}
			continue
		case:
			// Scalar (number, bool, null, or possibly N G R if depth == 0).
			skip_regular_token(l) or_return
			if depth == 0 {
				// Peek if this was `N G R` (two more tokens: G and 'R').
				saved := l.pos
				lexer_skip_ws_and_comments(l)
				if b2, ok2 := lexer_peek_byte(l); ok2 && b2 >= '0' && b2 <= '9' {
					skip_regular_token(l) or_return
					lexer_skip_ws_and_comments(l)
					if b3, ok3 := lexer_peek_byte(l); ok3 && b3 == 'R' {
						b4, ok4 := lexer_peek_byte_at(l, l.pos + 1)
						if !ok4 || !is_pdf_regular(b4) {
							l.pos += 1
							return .None
						}
					}
				}
				l.pos = saved
				return .None
			}
			continue
		}
	}
}

@(private)
skip_regular_token :: proc(l: ^Lexer) -> Error {
	if l.src.kind == .Slice {
		data := l.src.data
		pos := int(l.pos)
		start := pos
		lim := int(min(l.limit, l.src.size))
		#no_bounds_check for pos < lim {
			b := data[pos]
			if is_pdf_whitespace(b) || is_pdf_delimiter(b) {
				break
			}
			pos += 1
		}
		l.pos = i64(pos)
		if pos == start {
			return .Malformed_Object
		}
		return .None
	}
	count := 0
	for l.pos < l.limit {
		b, ok := lexer_peek_byte(l)
		if !ok || !is_pdf_regular(b) {
			break
		}
		l.pos += 1
		count += 1
	}
	if count == 0 {
		return .Malformed_Object
	}
	return .None
}

@(private)
skip_name :: proc(l: ^Lexer) -> Error {
	l.pos += 1
	length := 0
	for l.pos < l.limit {
		b, ok := lexer_peek_byte(l)
		if !ok || !is_pdf_regular(b) {
			break
		}
		if length >= MAX_NAME_LEN {
			return .Malformed_Name
		}
		if b == '#' {
			h1, ok1 := lexer_peek_byte_at(l, l.pos + 1)
			h2, ok2 := lexer_peek_byte_at(l, l.pos + 2)
			if !ok1 || !ok2 {
				return .Malformed_Name
			}
			v1, hv1 := hex_val(h1)
			v2, hv2 := hex_val(h2)
			if !hv1 || !hv2 || ((v1 << 4) | v2) == 0 {
				return .Malformed_Name
			}
			l.pos += 3
			length += 1
			continue
		}
		l.pos += 1
		length += 1
	}
	return .None
}

@(private)
skip_literal_string :: proc(l: ^Lexer) -> Error {
	l.pos += 1
	paren_depth := 1
	count := 0
	for l.pos < l.limit {
		b, ok := lexer_peek_byte(l)
		if !ok {
			return .Unexpected_EOF
		}
		l.pos += 1
		if b == '(' {
			paren_depth += 1
			if paren_depth > MAX_STRING_DEPTH {
				return .Malformed_String
			}
		} else if b == ')' {
			paren_depth -= 1
			if paren_depth == 0 {
				return .None
			}
		} else if b == '\\' {
			if l.pos >= l.limit {
				return .Unexpected_EOF
			}
			l.pos += 1
		}
		count += 1
		if count > MAX_STRING_LEN {
			return .Malformed_String
		}
	}
	return .Unexpected_EOF
}

@(private)
skip_hex_string :: proc(l: ^Lexer) -> Error {
	l.pos += 1
	count := 0
	for l.pos < l.limit {
		b, ok := lexer_peek_byte(l)
		if !ok {
			return .Unexpected_EOF
		}
		l.pos += 1
		if b == '>' {
			return .None
		}
		if is_pdf_whitespace(b) {
			continue
		}
		if _, hv := hex_val(b); !hv {
			return .Malformed_String
		}
		count += 1
		if count > MAX_STRING_LEN * 2 {
			return .Malformed_String
		}
	}
	return .Unexpected_EOF
}

// lexer_dict_find_value_offset searches a dictionary starting at l.pos (`<< ... >>`)
// for `target_key` without allocating memory for skipped keys/values (O(1) memory).
// Returns (true, value_offset, .None) pointing at the start of the key's value.
lexer_dict_find_value_offset :: proc(l: ^Lexer, target_key: string, max_depth: int = MAX_CONTAINER_DEPTH) -> (found: bool, val_offset: i64, err: Error) {
	lexer_skip_ws_and_comments(l)
	b0, ok0 := lexer_peek_byte(l)
	b1, ok1 := lexer_peek_byte_at(l, l.pos + 1)
	if !ok0 || !ok1 || b0 != '<' || b1 != '<' {
		return false, 0, .Malformed_Object
	}
	l.pos += 2

	key_buf: [MAX_NAME_LEN]u8 = ---
	for {
		lexer_skip_ws_and_comments(l)
		if l.pos >= l.limit {
			return false, 0, .Unexpected_EOF
		}
		kb0, kok0 := lexer_peek_byte(l)
		if !kok0 {
			return false, 0, .Unexpected_EOF
		}
		if kb0 == '>' {
			kb1, kok1 := lexer_peek_byte_at(l, l.pos + 1)
			if kok1 && kb1 == '>' {
				l.pos += 2
				return false, 0, .None
			}
			return false, 0, .Malformed_Object
		}
		if kb0 != '/' {
			return false, 0, .Malformed_Object
		}

		key_str, kerr := lex_name_into_stack(l, key_buf[:])
		if kerr != .None {
			return false, 0, kerr
		}

		lexer_skip_ws_and_comments(l)
		val_pos := l.pos
		if key_str == target_key {
			return true, val_pos, .None
		}
		lexer_skip_value(l, max_depth) or_return
	}
}

@(private)
lex_name_into_stack :: proc(l: ^Lexer, dst: []u8) -> (string, Error) {
	l.pos += 1 // skip '/'
	if l.src.kind == .Slice {
		data := l.src.data
		pos := int(l.pos)
		lim := int(min(l.limit, l.src.size))
		n := 0
		dst_len := len(dst)
		#no_bounds_check for pos < lim {
			b := data[pos]
			if !is_pdf_regular(b) {
				break
			}
			if n >= dst_len {
				l.pos = i64(pos)
				return "", .Malformed_Name
			}
			if b == '#' {
				if pos + 2 >= lim {
					l.pos = i64(pos)
					return "", .Malformed_Name
				}
				v1, hv1 := hex_val(data[pos + 1])
				v2, hv2 := hex_val(data[pos + 2])
				if !hv1 || !hv2 {
					l.pos = i64(pos)
					return "", .Malformed_Name
				}
				decoded := (v1 << 4) | v2
				if decoded == 0 {
					l.pos = i64(pos)
					return "", .Malformed_Name
				}
				dst[n] = decoded
				n += 1
				pos += 3
				continue
			}
			dst[n] = b
			n += 1
			pos += 1
		}
		l.pos = i64(pos)
		return string(dst[:n]), .None
	}
	n := 0
	for l.pos < l.limit {
		b, ok := lexer_peek_byte(l)
		if !ok || !is_pdf_regular(b) {
			break
		}
		if n >= len(dst) {
			return "", .Malformed_Name
		}
		if b == '#' {
			h1, ok1 := lexer_peek_byte_at(l, l.pos + 1)
			h2, ok2 := lexer_peek_byte_at(l, l.pos + 2)
			if !ok1 || !ok2 {
				return "", .Malformed_Name
			}
			v1, hv1 := hex_val(h1)
			v2, hv2 := hex_val(h2)
			if !hv1 || !hv2 {
				return "", .Malformed_Name
			}
			decoded := (v1 << 4) | v2
			if decoded == 0 {
				return "", .Malformed_Name
			}
			dst[n] = decoded
			n += 1
			l.pos += 3
			continue
		}
		dst[n] = b
		n += 1
		l.pos += 1
	}
	return string(dst[:n]), .None
}

// lexer_next_token_stack reads simple tokens (Int, Real, Bool, Null, Name, Keyword, delimiters)
// into caller-provided `scratch` with ZERO heap/temp allocations.
lexer_next_token_stack :: proc(l: ^Lexer, scratch: []u8) -> (tok: Token, err: Error) {
	lexer_skip_ws_and_comments(l)
	if l.pos >= l.limit {
		return Token{kind = .EOF, offset = l.pos}, .None
	}
	lexer_count_token(l) or_return

	start := l.pos
	b, ok := lexer_peek_byte(l)
	if !ok {
		return Token{kind = .EOF, offset = start}, .None
	}

	switch b {
	case '[':
		l.pos += 1
		return Token{kind = .Array_Start, offset = start}, .None
	case ']':
		l.pos += 1
		return Token{kind = .Array_End, offset = start}, .None
	case '/':
		nm, nerr := lex_name_into_stack(l, scratch)
		if nerr != .None {
			return Token{}, nerr
		}
		return Token{kind = .Name, text = nm, offset = start}, .None
	case '+', '-', '.', '0'..='9':
		raw_len := 0
		scan := l.pos
		for scan < l.limit {
			cb, cok := lexer_peek_byte_at(l, scan)
			if !cok || !is_pdf_regular(cb) {
				break
			}
			if raw_len >= len(scratch) {
				return Token{}, .Integer_Overflow
			}
			scratch[raw_len] = cb
			raw_len += 1
			scan += 1
		}
		s := string(scratch[:raw_len])
		kind, iv, rv, num_err := parse_pdf_number(s)
		if num_err == .None {
			l.pos = scan
			if kind == .Int {
				return Token{kind = .Int, int_val = iv, offset = start}, .None
			}
			return Token{kind = .Real, real_val = rv, offset = start}, .None
		}
		if looks_numeric(scratch[:raw_len]) {
			return Token{}, num_err
		}
		l.pos = scan
		return Token{kind = .Keyword, text = s, offset = start}, .None
	case '<':
		next, has_next := lexer_peek_byte_at(l, l.pos + 1)
		if has_next && next == '<' {
			l.pos += 2
			return Token{kind = .Dict_Start, offset = start}, .None
		}
		return Token{}, .Malformed_Object
	case '>':
		next, has_next := lexer_peek_byte_at(l, l.pos + 1)
		if has_next && next == '>' {
			l.pos += 2
			return Token{kind = .Dict_End, offset = start}, .None
		}
		return Token{}, .Malformed_Object
	case '(', ')', '{', '}':
		return Token{}, .Malformed_Object
	case:
		n := 0
		for l.pos < l.limit {
			cb, cok := lexer_peek_byte(l)
			if !cok || !is_pdf_regular(cb) {
				break
			}
			if n >= len(scratch) {
				return Token{}, .Malformed_Object
			}
			scratch[n] = cb
			n += 1
			l.pos += 1
		}
		if n == 0 {
			return Token{}, .Malformed_Object
		}
		kw := string(scratch[:n])
		switch kw {
		case "true":
			return Token{kind = .Bool, bool_val = true, offset = start}, .None
		case "false":
			return Token{kind = .Bool, bool_val = false, offset = start}, .None
		case "null":
			return Token{kind = .Null, offset = start}, .None
		}
		return Token{kind = .Keyword, text = kw, offset = start}, .None
	}
}
