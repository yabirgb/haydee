package haydee_ps4

import "core:strconv"

@(private)
is_ps_whitespace :: #force_inline proc "contextless" (b: u8) -> bool {
	switch b {
	case 0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20:
		return true
	}
	return false
}

@(private)
is_ps_delimiter :: #force_inline proc "contextless" (b: u8) -> bool {
	switch b {
	case '(', ')', '<', '>', '[', ']', '{', '}', '/', '%':
		return true
	}
	return false
}

@(private)
lookup_operator :: proc(tok: string) -> (Operator, bool) {
	switch tok {
	case "abs":      return .Abs, true
	case "add":      return .Add, true
	case "atan":     return .Atan, true
	case "ceiling":  return .Ceiling, true
	case "cos":      return .Cos, true
	case "cvi":      return .Cvi, true
	case "cvr":      return .Cvr, true
	case "div":      return .Div, true
	case "exp":      return .Exp, true
	case "floor":    return .Floor, true
	case "idiv":     return .Idiv, true
	case "ln":       return .Ln, true
	case "log":      return .Log, true
	case "mod":      return .Mod, true
	case "mul":      return .Mul, true
	case "neg":      return .Neg, true
	case "round":    return .Round, true
	case "sin":      return .Sin, true
	case "sqrt":     return .Sqrt, true
	case "sub":      return .Sub, true
	case "truncate": return .Truncate, true

	case "and":      return .And, true
	case "bitshift": return .Bitshift, true
	case "eq":       return .Eq, true
	case "false":    return .False, true
	case "ge":       return .Ge, true
	case "gt":       return .Gt, true
	case "le":       return .Le, true
	case "lt":       return .Lt, true
	case "ne":       return .Ne, true
	case "not":      return .Not, true
	case "or":       return .Or, true
	case "true":     return .True, true
	case "xor":      return .Xor, true

	case "if":       return .If, true
	case "ifelse":   return .Ifelse, true

	case "copy":     return .Copy, true
	case "dup":      return .Dup, true
	case "exch":     return .Exch, true
	case "index":    return .Index, true
	case "pop":      return .Pop, true
	case "roll":     return .Roll, true
	}
	return .Abs, false
}

@(private)
Parse_Number_Result :: enum {
	Not_A_Number,
	Int,
	Real,
	Overflow,
	Malformed,
}

@(private)
parse_ps_number :: proc(tok: string) -> (kind: Parse_Number_Result, i_val: i32, r_val: f64) {
	n := len(tok)
	if n == 0 {
		return .Not_A_Number, 0, 0
	}

	idx := 0
	neg := false
	if tok[idx] == '+' {
		idx += 1
	} else if tok[idx] == '-' {
		neg = true
		idx += 1
	}

	if idx >= n {
		return .Not_A_Number, 0, 0
	}

	// Quick check: must start with digit or '.' followed by digit to be a number.
	first := tok[idx]
	if !((first >= '0' && first <= '9') || first == '.') {
		return .Not_A_Number, 0, 0
	}

	int_digits := 0
	has_dot := false
	frac_digits := 0
	has_exp := false

	for idx < n {
		c := tok[idx]
		if c >= '0' && c <= '9' {
			int_digits += 1
			idx += 1
		} else {
			break
		}
	}

	if idx < n && tok[idx] == '.' {
		has_dot = true
		idx += 1
		for idx < n {
			c := tok[idx]
			if c >= '0' && c <= '9' {
				frac_digits += 1
				idx += 1
			} else {
				break
			}
		}
	}

	if int_digits == 0 && frac_digits == 0 {
		return .Malformed, 0, 0
	}

	if idx < n && (tok[idx] == 'e' || tok[idx] == 'E') {
		has_exp = true
		idx += 1
		if idx < n && (tok[idx] == '+' || tok[idx] == '-') {
			idx += 1
		}
		exp_digits := 0
		for idx < n {
			c := tok[idx]
			if c >= '0' && c <= '9' {
				exp_digits += 1
				idx += 1
			} else {
				break
			}
		}
		if exp_digits == 0 {
			return .Malformed, 0, 0
		}
	}

	if idx != n {
		return .Malformed, 0, 0
	}

	if !has_dot && !has_exp {
		// Parse as exact signed 32-bit integer first; promote to Real on i32 overflow (PLRM §3.2).
		limit: u64 = neg ? 2147483648 : 2147483647
		acc: u64 = 0
		overflow_i32 := false
		start_d := (tok[0] == '+' || tok[0] == '-') ? 1 : 0
		for d_idx in start_d ..< n {
			digit := u64(tok[d_idx] - '0')
			if acc > (limit - digit) / 10 {
				overflow_i32 = true
				break
			}
			acc = acc * 10 + digit
		}
		if !overflow_i32 {
			if neg {
				if acc == 2147483648 {
					return .Int, min(i32), 0
				}
				return .Int, -i32(acc), 0
			}
			return .Int, i32(acc), 0
		}
		// Fall through to parse as Real (f64).
	}

	val, ok := strconv.parse_f64(tok)
	if !ok || !ps_is_finite(val) {
		return .Overflow, 0, 0
	}
	return .Real, 0, val
}

@(private)
Proc_Ref :: struct {
	start: u32,
	len:   u32,
}

@(private)
Parse_Frame :: struct {
	items:        [dynamic]Ast_Node,
	pending_procs: [2]Proc_Ref,
	pending_count: int,
}

// Tokenize and parse a Type 4 PostScript function stream into a flat AST.
// Strictly non-recursive (iterative brace-frame stack) and bounded by `limits`.
parse_program :: proc(
	source: []u8,
	limits: Compile_Limits = {},
	allocator := context.allocator,
) -> (prog: Ast_Program, err: Compile_Error) {
	eff_limits := limits
	if eff_limits.max_source_bytes <= 0 { eff_limits.max_source_bytes = DEFAULT_MAX_SOURCE_BYTES }
	if eff_limits.max_tokens <= 0       { eff_limits.max_tokens       = DEFAULT_MAX_TOKENS }
	if eff_limits.max_ast_nodes <= 0    { eff_limits.max_ast_nodes    = DEFAULT_MAX_AST_NODES }
	if eff_limits.max_proc_depth <= 0   { eff_limits.max_proc_depth   = DEFAULT_MAX_PROC_DEPTH }

	if len(source) == 0 {
		return {}, .Empty_Program
	}
	if len(source) > eff_limits.max_source_bytes {
		return {}, .Source_Too_Large
	}

	all_nodes := make([dynamic]Ast_Node, 0, 64, allocator)
	frames := make([dynamic]Parse_Frame, 0, 8, allocator)
	defer {
		for &f in frames {
			delete(f.items)
		}
		delete(frames)
		if err != .None {
			delete(all_nodes)
		}
	}

	pos := 0
	n := len(source)

	skip_ws_and_comments :: proc(src: []u8, p: ^int) {
		for p^ < len(src) {
			b := src[p^]
			if is_ps_whitespace(b) {
				p^ += 1
			} else if b == '%' {
				p^ += 1
				for p^ < len(src) && src[p^] != '\n' && src[p^] != '\r' {
					p^ += 1
				}
			} else {
				break
			}
		}
	}

	skip_ws_and_comments(source, &pos)
	if pos >= n {
		return {}, .Empty_Program
	}
	if source[pos] != '{' {
		return {}, .Unexpected_Token
	}

	pos += 1
	token_count := 1

	root_frame := Parse_Frame{
		items = make([dynamic]Ast_Node, 0, 32, allocator),
	}
	append(&frames, root_frame)
	closed_root := false
	root_start: u32 = 0
	root_len: u32 = 0

	for pos < n {
		skip_ws_and_comments(source, &pos)
		if pos >= n {
			break
		}

		b := source[pos]

		if b == '{' {
			token_count += 1
			if token_count > eff_limits.max_tokens {
				return {}, .Too_Many_Tokens
			}
			// Parent frame can have at most 1 pending proc before a second proc opens (for ifelse).
			top_frame := &frames[len(frames) - 1]
			if top_frame.pending_count >= 2 {
				return {}, .Unexpected_Procedure
			}
			if len(frames) >= eff_limits.max_proc_depth {
				return {}, .Proc_Nesting_Too_Deep
			}
			pos += 1
			child := Parse_Frame{
				items = make([dynamic]Ast_Node, 0, 16, allocator),
			}
			append(&frames, child)
			continue
		}

		if b == '}' {
			token_count += 1
			if token_count > eff_limits.max_tokens {
				return {}, .Too_Many_Tokens
			}
			pos += 1
			cur_idx := len(frames) - 1
			cur := frames[cur_idx]
			if cur.pending_count != 0 {
				delete(cur.items)
				pop(&frames)
				return {}, .Unexpected_Procedure
			}
			if len(all_nodes) + len(cur.items) > eff_limits.max_ast_nodes {
				delete(cur.items)
				pop(&frames)
				return {}, .Too_Many_Nodes
			}
			start_u32 := u32(len(all_nodes))
			len_u32 := u32(len(cur.items))
			for item in cur.items {
				append(&all_nodes, item)
			}
			delete(cur.items)
			pop(&frames)

			if len(frames) == 0 {
				root_start = start_u32
				root_len = len_u32
				closed_root = true
				break
			}
			parent := &frames[len(frames) - 1]
			parent.pending_procs[parent.pending_count] = Proc_Ref{start = start_u32, len = len_u32}
			parent.pending_count += 1
			continue
		}

		if is_ps_delimiter(b) {
			// Disallowed PS delimiters in Type 4: (, ), <, >, [, ], /
			return {}, .Invalid_Token
		}

		// Read regular token until whitespace or delimiter.
		start := pos
		for pos < n && !is_ps_whitespace(source[pos]) && !is_ps_delimiter(source[pos]) {
			pos += 1
		}
		token_count += 1
		if token_count > eff_limits.max_tokens {
			return {}, .Too_Many_Tokens
		}

		tok := string(source[start:pos])
		cur := &frames[len(frames) - 1]

		// Check if it is an operator first (or number).
		if op, ok := lookup_operator(tok); ok {
			#partial switch op {
			case .If:
				if cur.pending_count != 1 {
					if cur.pending_count == 0 {
						return {}, .Expected_Procedure
					}
					return {}, .Unexpected_Procedure
				}
				p0 := cur.pending_procs[0]
				cur.pending_count = 0
				append(&cur.items, Ast_Node{
					kind       = .If,
					op         = .If,
					then_start = p0.start,
					then_len   = p0.len,
				})
			case .Ifelse:
				if cur.pending_count != 2 {
					if cur.pending_count < 2 {
						return {}, .Expected_Procedure
					}
					return {}, .Unexpected_Procedure
				}
				p0 := cur.pending_procs[0]
				p1 := cur.pending_procs[1]
				cur.pending_count = 0
				append(&cur.items, Ast_Node{
					kind       = .Ifelse,
					op         = .Ifelse,
					then_start = p0.start,
					then_len   = p0.len,
					else_start = p1.start,
					else_len   = p1.len,
				})
			case .True:
				if cur.pending_count != 0 {
					return {}, .Unexpected_Procedure
				}
				append(&cur.items, Ast_Node{kind = .Bool_Lit, b = true})
			case .False:
				if cur.pending_count != 0 {
					return {}, .Unexpected_Procedure
				}
				append(&cur.items, Ast_Node{kind = .Bool_Lit, b = false})
			case:
				if cur.pending_count != 0 {
					return {}, .Unexpected_Procedure
				}
				append(&cur.items, Ast_Node{kind = .Op, op = op})
			}
			continue
		}

		if cur.pending_count != 0 {
			return {}, .Unexpected_Procedure
		}

		num_kind, i_val, r_val := parse_ps_number(tok)
		switch num_kind {
		case .Int:
			append(&cur.items, Ast_Node{kind = .Int_Lit, i = i_val})
		case .Real:
			append(&cur.items, Ast_Node{kind = .Real_Lit, r = r_val})
		case .Overflow:
			return {}, .Numeric_Overflow
		case .Malformed:
			return {}, .Invalid_Token
		case .Not_A_Number:
			return {}, .Unknown_Operator
		}
	}

	if !closed_root || len(frames) != 0 {
		return {}, .Unbalanced_Braces
	}

	skip_ws_and_comments(source, &pos)
	if pos < n {
		return {}, .Trailing_Tokens
	}

	return Ast_Program{
		nodes       = all_nodes[:],
		root_start  = root_start,
		root_len    = root_len,
		token_count = token_count,
	}, .None
}

destroy_ast :: proc(prog: ^Ast_Program) {
	delete(prog.nodes)
	prog^ = {}
}
