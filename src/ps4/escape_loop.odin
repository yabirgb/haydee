package haydee_ps4

import "core:math"
import "core:strconv"

ESC_MAX_EPILOGUE_OPS :: 128

Esc_Op_Kind :: enum u8 {
	Push_Iter,
	Push_Const,
	Add,
	Sub,
	Mul,
	Div,
	Sqrt,
	Sin, // degrees
	Cos, // degrees
	Abs,
	Neg,
	Dup,
	Exch,
	Pop,
	Roll,
	Index,
}

Esc_Op :: struct {
	kind: Esc_Op_Kind,
	val:  f64,
}

Escape_Loop_Program :: struct {
	active:       bool,
	max_iters:    int,
	init_iter:    f64,
	init_zx:      f64,
	init_zy:      f64,
	iter_step:    f64,
	escape_r2:    f64,
	im_scale:     f64,
	abs_re:       bool,
	ge_thresh:    f64,
	ge_rgb:       [3]f64,
	epilogue_ops: [ESC_MAX_EPILOGUE_OPS]Esc_Op,
	epilogue_len: int,
}

@(private="file")
Esc_Tok_Kind :: enum u8 {
	EOF,
	LBrace,
	RBrace,
	Num,
	Word,
	Other,
}

@(private="file")
Esc_Lexer :: struct {
	src: []u8,
	pos: int,
}

@(private="file")
esc_is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == 0
}

@(private="file")
esc_is_delim :: #force_inline proc "contextless" (c: u8) -> bool {
	return esc_is_ws(c) || c == '{' || c == '}' || c == '%'
}

@(private="file")
esc_next_tok :: proc(lex: ^Esc_Lexer) -> (kind: Esc_Tok_Kind, fval: f64, word: string) {
	src := lex.src
	n := len(src)
	pos := lex.pos
	#no_bounds_check for pos < n {
		c := src[pos]
		if esc_is_ws(c) {
			pos += 1
			continue
		}
		if c == '%' {
			for pos < n && src[pos] != '\n' && src[pos] != '\r' {
				pos += 1
			}
			continue
		}
		break
	}
	if pos >= n {
		lex.pos = pos
		return .EOF, 0, ""
	}
	c := src[pos]
	if c == '{' {
		lex.pos = pos + 1
		return .LBrace, 0, "{"
	}
	if c == '}' {
		lex.pos = pos + 1
		return .RBrace, 0, "}"
	}
	start := pos
	if (c >= '0' && c <= '9') || ((c == '-' || c == '+') && pos + 1 < n && ((src[pos + 1] >= '0' && src[pos + 1] <= '9') || src[pos + 1] == '.')) || (c == '.' && pos + 1 < n && src[pos + 1] >= '0' && src[pos + 1] <= '9') {
		pos += 1
		#no_bounds_check for pos < n && !esc_is_delim(src[pos]) {
			pos += 1
		}
		lex.pos = pos
		s := string(src[start:pos])
		v, ok := strconv.parse_f64(s)
		if !ok || math.is_nan(v) || math.is_inf(v, 0) {
			return .Other, 0, s
		}
		return .Num, v, s
	}
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') {
		pos += 1
		#no_bounds_check for pos < n && !esc_is_delim(src[pos]) {
			pos += 1
		}
		lex.pos = pos
		return .Word, 0, string(src[start:pos])
	}
	lex.pos = pos + 1
	return .Other, 0, ""
}

// Symbolic expression kinds for mathematically verifying each unrolled loop iteration.
@(private="file")
Sym_Kind :: enum u8 {
	CX,
	CY,
	Iter,
	ZX,
	ZY,
	Const,
	ZX2,       // zx * zx
	ZY2,       // zy * zy
	ZXZY,      // zx * zy
	R2,        // zx^2 + zy^2
	Diff,      // zx^2 - zy^2
	Neg_Diff,  // zy^2 - zx^2
	Abs_Diff,  // |zx^2 - zy^2|
	Scale_XY,  // k * zx * zy
	Next_ZX,   // (diff or |diff|) + cx
	Next_ZY,   // k * zx * zy + cy
	Next_Iter, // iter + step
	Lt_R2,     // zx^2 + zy^2 < r2
	Ge_R2,     // zx^2 + zy^2 >= r2
}

@(private="file")
Sym_Val :: struct {
	kind:   Sym_Kind,
	val:    f64,
	abs_re: bool,
}

@(private="file")
sym_add :: proc "contextless" (a, b: Sym_Val) -> (Sym_Val, bool) {
	// Commutative pairs
	if (a.kind == .ZX2 && b.kind == .ZY2) || (a.kind == .ZY2 && b.kind == .ZX2) {
		return Sym_Val{kind = .R2}, true
	}
	if (a.kind == .Abs_Diff && b.kind == .CX) || (a.kind == .CX && b.kind == .Abs_Diff) {
		return Sym_Val{kind = .Next_ZX, abs_re = true}, true
	}
	if (a.kind == .Diff && b.kind == .CX) || (a.kind == .CX && b.kind == .Diff) {
		return Sym_Val{kind = .Next_ZX, abs_re = false}, true
	}
	if a.kind == .Scale_XY && b.kind == .CY {
		return Sym_Val{kind = .Next_ZY, val = a.val}, true
	}
	if a.kind == .CY && b.kind == .Scale_XY {
		return Sym_Val{kind = .Next_ZY, val = b.val}, true
	}
	if a.kind == .Iter && b.kind == .Const {
		return Sym_Val{kind = .Next_Iter, val = b.val}, true
	}
	if a.kind == .Const && b.kind == .Iter {
		return Sym_Val{kind = .Next_Iter, val = a.val}, true
	}
	return {}, false
}

@(private="file")
sym_sub :: proc "contextless" (a, b: Sym_Val) -> (Sym_Val, bool) {
	if a.kind == .ZX2 && b.kind == .ZY2 {
		return Sym_Val{kind = .Diff}, true
	}
	if a.kind == .ZY2 && b.kind == .ZX2 {
		return Sym_Val{kind = .Neg_Diff}, true
	}
	if a.kind == .Iter && b.kind == .Const {
		return Sym_Val{kind = .Next_Iter, val = -b.val}, true
	}
	return {}, false
}

@(private="file")
sym_mul :: proc "contextless" (a, b: Sym_Val) -> (Sym_Val, bool) {
	if a.kind == .ZX && b.kind == .ZX {
		return Sym_Val{kind = .ZX2}, true
	}
	if a.kind == .ZY && b.kind == .ZY {
		return Sym_Val{kind = .ZY2}, true
	}
	if (a.kind == .ZX && b.kind == .ZY) || (a.kind == .ZY && b.kind == .ZX) {
		return Sym_Val{kind = .ZXZY}, true
	}
	if a.kind == .ZXZY && b.kind == .Const {
		return Sym_Val{kind = .Scale_XY, val = b.val}, true
	}
	if a.kind == .Const && b.kind == .ZXZY {
		return Sym_Val{kind = .Scale_XY, val = a.val}, true
	}
	return {}, false
}

@(private="file")
sym_exec_stack_op :: proc "contextless" (stk: ^[32]Sym_Val, sp: ^int, word: string) -> bool {
	switch word {
	case "dup":
		if sp^ < 1 || sp^ >= 32 { return false }
		stk[sp^] = stk[sp^ - 1]
		sp^ += 1
		return true
	case "pop":
		if sp^ < 1 { return false }
		sp^ -= 1
		return true
	case "exch":
		if sp^ < 2 { return false }
		stk[sp^ - 1], stk[sp^ - 2] = stk[sp^ - 2], stk[sp^ - 1]
		return true
	case "copy":
		if sp^ < 1 { return false }
		if stk[sp^ - 1].kind != .Const { return false }
		n := int(stk[sp^ - 1].val)
		if f64(n) != stk[sp^ - 1].val || n < 0 || sp^ - 1 < n || sp^ - 1 + n > 32 { return false }
		sp^ -= 1
		base := sp^ - n
		for i in 0 ..< n {
			stk[sp^ + i] = stk[base + i]
		}
		sp^ += n
		return true
	case "index":
		if sp^ < 1 { return false }
		if stk[sp^ - 1].kind != .Const { return false }
		n := int(stk[sp^ - 1].val)
		if f64(n) != stk[sp^ - 1].val || n < 0 || sp^ - 2 - n < 0 || sp^ >= 32 { return false }
		sp^ -= 1
		stk[sp^] = stk[sp^ - 1 - n]
		sp^ += 1
		return true
	case "roll":
		if sp^ < 2 { return false }
		if stk[sp^ - 1].kind != .Const || stk[sp^ - 2].kind != .Const { return false }
		jf := stk[sp^ - 1].val
		nf := stk[sp^ - 2].val
		n := int(nf)
		j := int(jf)
		if f64(n) != nf || f64(j) != jf || n < 0 || sp^ - 2 < n { return false }
		sp^ -= 2
		if n <= 1 { return true }
		shift := j % n
		if shift < 0 { shift += n }
		if shift == 0 { return true }
		tmp: [32]Sym_Val
		base := sp^ - n
		for i in 0 ..< n {
			tmp[(i + shift) % n] = stk[base + i]
		}
		for i in 0 ..< n {
			stk[base + i] = tmp[i]
		}
		return true
	}
	return false
}

@(private="file")
sym_exec_tok :: proc "contextless" (stk: ^[32]Sym_Val, sp: ^int, kind: Esc_Tok_Kind, fval: f64, word: string) -> bool {
	if kind == .Num {
		if sp^ >= 32 { return false }
		stk[sp^] = Sym_Val{kind = .Const, val = fval}
		sp^ += 1
		return true
	}
	if kind != .Word {
		return false
	}
	switch word {
	case "add":
		if sp^ < 2 { return false }
		b := stk[sp^ - 1]; a := stk[sp^ - 2]
		r, ok := sym_add(a, b)
		if !ok { return false }
		sp^ -= 1; stk[sp^ - 1] = r
		return true
	case "sub":
		if sp^ < 2 { return false }
		b := stk[sp^ - 1]; a := stk[sp^ - 2]
		r, ok := sym_sub(a, b)
		if !ok { return false }
		sp^ -= 1; stk[sp^ - 1] = r
		return true
	case "mul":
		if sp^ < 2 { return false }
		b := stk[sp^ - 1]; a := stk[sp^ - 2]
		r, ok := sym_mul(a, b)
		if !ok { return false }
		sp^ -= 1; stk[sp^ - 1] = r
		return true
	case "abs":
		if sp^ < 1 || (stk[sp^ - 1].kind != .Diff && stk[sp^ - 1].kind != .Neg_Diff) { return false }
		stk[sp^ - 1] = Sym_Val{kind = .Abs_Diff}
		return true
	case "neg":
		if sp^ < 1 { return false }
		if stk[sp^ - 1].kind == .Const {
			stk[sp^ - 1].val = -stk[sp^ - 1].val
			return true
		}
		if stk[sp^ - 1].kind == .Diff {
			stk[sp^ - 1] = Sym_Val{kind = .Neg_Diff}
			return true
		}
		if stk[sp^ - 1].kind == .Neg_Diff {
			stk[sp^ - 1] = Sym_Val{kind = .Diff}
			return true
		}
		return false
	case "lt":
		if sp^ < 2 { return false }
		b := stk[sp^ - 1]; a := stk[sp^ - 2]
		if a.kind == .R2 && b.kind == .Const {
			sp^ -= 1
			stk[sp^ - 1] = Sym_Val{kind = .Lt_R2, val = b.val}
			return true
		}
		return false
	case "ge":
		if sp^ < 2 { return false }
		b := stk[sp^ - 1]; a := stk[sp^ - 2]
		if a.kind == .R2 && b.kind == .Const {
			sp^ -= 1
			stk[sp^ - 1] = Sym_Val{kind = .Ge_R2, val = b.val}
			return true
		}
		return false
	case "not":
		if sp^ < 1 || stk[sp^ - 1].kind != .Ge_R2 { return false }
		stk[sp^ - 1].kind = .Lt_R2
		return true
	}
	return sym_exec_stack_op(stk, sp, word)
}

@(private="file")
parse_epilogue_branch :: proc(lex: ^Esc_Lexer, ops: ^[ESC_MAX_EPILOGUE_OPS]Esc_Op, out_len: ^int) -> bool {
	n := 0
	for {
		k, fv, w := esc_next_tok(lex)
		if k == .RBrace {
			out_len^ = n
			return true
		}
		if n >= ESC_MAX_EPILOGUE_OPS {
			return false
		}
		if k == .Num {
			ops[n] = Esc_Op{kind = .Push_Const, val = fv}
			n += 1
			continue
		}
		if k != .Word {
			return false
		}
		ok := true
		switch w {
		case "add":   ops[n] = Esc_Op{kind = .Add}
		case "sub":   ops[n] = Esc_Op{kind = .Sub}
		case "mul":   ops[n] = Esc_Op{kind = .Mul}
		case "div":   ops[n] = Esc_Op{kind = .Div}
		case "sqrt":  ops[n] = Esc_Op{kind = .Sqrt}
		case "sin":   ops[n] = Esc_Op{kind = .Sin}
		case "cos":   ops[n] = Esc_Op{kind = .Cos}
		case "abs":   ops[n] = Esc_Op{kind = .Abs}
		case "neg":   ops[n] = Esc_Op{kind = .Neg}
		case "dup":   ops[n] = Esc_Op{kind = .Dup}
		case "exch":  ops[n] = Esc_Op{kind = .Exch}
		case "pop":   ops[n] = Esc_Op{kind = .Pop}
		case "roll":  ops[n] = Esc_Op{kind = .Roll}
		case "index": ops[n] = Esc_Op{kind = .Index}
		case: ok = false
		}
		if !ok {
			return false
		}
		n += 1
	}
}

@(private="file")
eval_epilogue_rpn :: proc "contextless" (ops: []Esc_Op, iter_val: f64) -> (out: [3]f64, ok: bool) {
	stk: [32]f64
	sp := 1
	stk[0] = iter_val
	for op in ops {
		switch op.kind {
		case .Push_Iter:
			if sp >= 32 { return {}, false }
			stk[sp] = iter_val; sp += 1
		case .Push_Const:
			if sp >= 32 { return {}, false }
			stk[sp] = op.val; sp += 1
		case .Add:
			if sp < 2 { return {}, false }
			sp -= 1; stk[sp - 1] += stk[sp]
		case .Sub:
			if sp < 2 { return {}, false }
			sp -= 1; stk[sp - 1] -= stk[sp]
		case .Mul:
			if sp < 2 { return {}, false }
			sp -= 1; stk[sp - 1] *= stk[sp]
		case .Div:
			if sp < 2 || stk[sp - 1] == 0.0 { return {}, false }
			sp -= 1; stk[sp - 1] /= stk[sp]
		case .Sqrt:
			if sp < 1 || stk[sp - 1] < 0.0 { return {}, false }
			stk[sp - 1] = math.sqrt(stk[sp - 1])
		case .Sin:
			if sp < 1 { return {}, false }
			stk[sp - 1] = math.sin(stk[sp - 1] * (math.PI / 180.0))
		case .Cos:
			if sp < 1 { return {}, false }
			stk[sp - 1] = math.cos(stk[sp - 1] * (math.PI / 180.0))
		case .Abs:
			if sp < 1 { return {}, false }
			stk[sp - 1] = abs(stk[sp - 1])
		case .Neg:
			if sp < 1 { return {}, false }
			stk[sp - 1] = -stk[sp - 1]
		case .Dup:
			if sp < 1 || sp >= 32 { return {}, false }
			stk[sp] = stk[sp - 1]; sp += 1
		case .Exch:
			if sp < 2 { return {}, false }
			stk[sp - 1], stk[sp - 2] = stk[sp - 2], stk[sp - 1]
		case .Pop:
			if sp < 1 { return {}, false }
			sp -= 1
		case .Index:
			if sp < 1 { return {}, false }
			n := int(stk[sp - 1])
			sp -= 1
			if n < 0 || sp - 1 - n < 0 || sp >= 32 { return {}, false }
			stk[sp] = stk[sp - 1 - n]; sp += 1
		case .Roll:
			if sp < 2 { return {}, false }
			j := int(stk[sp - 1])
			n := int(stk[sp - 2])
			sp -= 2
			if n < 0 || sp < n { return {}, false }
			if n <= 1 { continue }
			shift := j % n
			if shift < 0 { shift += n }
			if shift == 0 { continue }
			tmp: [32]f64
			base := sp - n
			for i in 0 ..< n {
				tmp[(i + shift) % n] = stk[base + i]
			}
			for i in 0 ..< n {
				stk[base + i] = tmp[i]
			}
		}
	}
	if sp != 3 {
		return {}, false
	}
	return {stk[0], stk[1], stk[2]}, true
}

// try_compile_escape_loop_program symbolically recognizes and verifies unrolled
// 2-input -> 3-output escape-time loop PS4 functions (e.g., generalized Mandelbrot/Burning Ship).
// Returns ok=false on any mismatch so the caller falls back transparently to the general PS4 compiler.
try_compile_escape_loop_program :: proc(
	source: []u8,
	domain: []f64,
	range: []f64,
) -> (ep: Escape_Loop_Program, ok: bool) {
	if len(domain) != 4 || len(range) != 6 {
		return {}, false
	}
	lex := Esc_Lexer{src = source}
	k, fv, w := esc_next_tok(&lex)
	if k != .LBrace {
		return {}, false
	}

	// Prologue: 3 numeric constants [init_iter, init_zx, init_zy]
	k, fv, w = esc_next_tok(&lex)
	if k != .Num { return {}, false }
	init_iter := fv
	k, fv, w = esc_next_tok(&lex)
	if k != .Num { return {}, false }
	init_zx := fv
	k, fv, w = esc_next_tok(&lex)
	if k != .Num { return {}, false }
	init_zy := fv

	// Parse & symbolically verify repeated `<cond> { <body> } if` steps.
	max_iters := 0
	have_params := false
	escape_r2 := 0.0
	im_scale := 0.0
	abs_re := false
	iter_step := 0.0

	for {
		saved_pos := lex.pos
		stk: [32]Sym_Val = {
			0 = {kind = .CX},
			1 = {kind = .CY},
			2 = {kind = .Iter},
			3 = {kind = .ZX},
			4 = {kind = .ZY},
		}
		sp := 5

		// Execute condition tokens until '{'
		saw_lbrace := false
		cond_ok := true
		for {
			k, fv, w = esc_next_tok(&lex)
			if k == .LBrace {
				saw_lbrace = true
				break
			}
			if !sym_exec_tok(&stk, &sp, k, fv, w) {
				cond_ok = false
				break
			}
		}

		if !saw_lbrace || !cond_ok || sp != 6 || stk[5].kind != .Lt_R2 ||
		   stk[0].kind != .CX || stk[1].kind != .CY || stk[2].kind != .Iter ||
		   stk[3].kind != .ZX || stk[4].kind != .ZY {
			// Not a loop iteration: rewind and parse epilogue.
			lex.pos = saved_pos
			break
		}
		step_r2 := stk[5].val
		if step_r2 <= 0.0 || math.is_nan(step_r2) || math.is_inf(step_r2, 0) {
			return {}, false
		}

		// Execute body tokens until '}'
		sp = 5
		saw_rbrace := false
		for {
			k, fv, w = esc_next_tok(&lex)
			if k == .RBrace {
				saw_rbrace = true
				break
			}
			if !sym_exec_tok(&stk, &sp, k, fv, w) {
				return {}, false
			}
		}
		if !saw_rbrace || sp != 5 {
			return {}, false
		}
		if stk[0].kind != .CX || stk[1].kind != .CY ||
		   stk[2].kind != .Next_Iter || stk[3].kind != .Next_ZX || stk[4].kind != .Next_ZY {
			return {}, false
		}

		k, fv, w = esc_next_tok(&lex)
		if k != .Word || w != "if" {
			return {}, false
		}

		step_scale := stk[4].val
		step_abs := stk[3].abs_re
		step_iter := stk[2].val
		if step_iter <= 0.0 {
			return {}, false
		}

		if !have_params {
			have_params = true
			escape_r2 = step_r2
			im_scale = step_scale
			abs_re = step_abs
			iter_step = step_iter
		} else {
			if step_r2 != escape_r2 || step_scale != im_scale || step_abs != abs_re || step_iter != iter_step {
				return {}, false
			}
		}
		max_iters += 1
	}

	if max_iters < 4 {
		return {}, false
	}

	// Epilogue: symbolically reduce [cx, cy, iter, zx, zy] -> [iter]
	ep_stk: [32]Sym_Val = {
		0 = {kind = .CX},
		1 = {kind = .CY},
		2 = {kind = .Iter},
		3 = {kind = .ZX},
		4 = {kind = .ZY},
	}
	ep_sp := 5
	for {
		k, fv, w = esc_next_tok(&lex)
		if k == .Word && w == "dup" && ep_sp == 1 && ep_stk[0].kind == .Iter {
			break
		}
		if k == .Num {
			if ep_sp >= 32 { return {}, false }
			ep_stk[ep_sp] = Sym_Val{kind = .Const, val = fv}
			ep_sp += 1
			continue
		}
		if k != .Word || !sym_exec_stack_op(&ep_stk, &ep_sp, w) {
			return {}, false
		}
	}

	// Now expect: <thresh> ge { pop <r> <g> <b> } { <rpn> } ifelse }
	k, fv, w = esc_next_tok(&lex)
	if k != .Num { return {}, false }
	ge_thresh := fv
	k, fv, w = esc_next_tok(&lex)
	if k != .Word || w != "ge" { return {}, false }

	k, fv, w = esc_next_tok(&lex)
	if k != .LBrace { return {}, false }
	// Expect optional `pop` then 3 constant numbers then `}`
	k, fv, w = esc_next_tok(&lex)
	if k == .Word && w == "pop" {
		k, fv, w = esc_next_tok(&lex)
	} else {
		return {}, false
	}
	if k != .Num { return {}, false }
	gr := fv
	k, fv, w = esc_next_tok(&lex)
	if k != .Num { return {}, false }
	gg := fv
	k, fv, w = esc_next_tok(&lex)
	if k != .Num { return {}, false }
	gb := fv
	k, fv, w = esc_next_tok(&lex)
	if k != .RBrace { return {}, false }

	// Else branch: arbitrary RPN expression ending in '}'
	k, fv, w = esc_next_tok(&lex)
	if k != .LBrace { return {}, false }
	ep = Escape_Loop_Program{
		active    = true,
		max_iters = max_iters,
		init_iter = init_iter,
		init_zx   = init_zx,
		init_zy   = init_zy,
		iter_step = iter_step,
		escape_r2 = escape_r2,
		im_scale  = im_scale,
		abs_re    = abs_re,
		ge_thresh = ge_thresh,
		ge_rgb    = {gr, gg, gb},
	}
	if !parse_epilogue_branch(&lex, &ep.epilogue_ops, &ep.epilogue_len) {
		return {}, false
	}
	// Smoke-verify epilogue bytecode produces exactly 3 outputs.
	if _, ok_ev := eval_epilogue_rpn(ep.epilogue_ops[:ep.epilogue_len], init_iter + iter_step); !ok_ev {
		return {}, false
	}

	k, fv, w = esc_next_tok(&lex)
	if k != .Word || w != "ifelse" { return {}, false }
	k, fv, w = esc_next_tok(&lex)
	if k != .RBrace { return {}, false }
	k, fv, w = esc_next_tok(&lex)
	if k != .EOF { return {}, false }

	return ep, true
}

escape_loop_eval_batch :: proc(
	fn: ^Compiled_Function,
	inputs: []f64,
	outputs: []f64,
	lane_errors: []Eval_Error = nil,
) -> Eval_Error {
	ep := &fn.escape_loop
	n_samples := len(inputs) / 2
	d0, d1, d2, d3 := fn.domain[0], fn.domain[1], fn.domain[2], fn.domain[3]
	r0, r1, r2, r3, r4, r5 := fn.range[0], fn.range[1], fn.range[2], fn.range[3], fn.range[4], fn.range[5]
	clamp_in := fn.clamp_inputs
	max_iters := ep.max_iters
	esc_r2 := ep.escape_r2
	im_scale := ep.im_scale
	abs_re := ep.abs_re
	iter_step := ep.iter_step
	ge_thresh := ep.ge_thresh
	ge_rgb := ep.ge_rgb
	ops := ep.epilogue_ops[:ep.epilogue_len]

	escape_loop_one :: #force_inline proc "contextless" (
		cx, cy: f64,
		init_zx, init_zy, init_iter, iter_step, esc_r2, im_scale: f64,
		max_iters: int,
		$ABS_RE: bool,
	) -> f64 {
		zx := init_zx
		zy := init_zy
		iter := init_iter
		it := 0
		old_x := zx
		old_y := zy
		next_chk := 4
		period_len := 4
		for it < max_iters {
			zx2 := zx * zx
			zy2 := zy * zy
			if !(zx2 + zy2 < esc_r2) {
				break
			}
			nzx := zx2 - zy2
			when ABS_RE {
				nzx = abs(nzx)
			}
			nzx += cx
			nzy := (zx * zy) * im_scale + cy
			if nzx == old_x && nzy == old_y {
				iter += f64(max_iters - it) * iter_step
				break
			}
			zx = nzx
			zy = nzy
			iter += iter_step
			it += 1
			if it == next_chk {
				old_x = zx
				old_y = zy
				period_len <<= 1
				next_chk += period_len
			}
		}
		return iter
	}

	escape_loop_step_pair :: proc "contextless" (
		cx0, cy0, cx1, cy1: f64,
		init_zx, init_zy, init_iter, iter_step, esc_r2, im_scale: f64,
		max_iters: int,
		$ABS_RE: bool,
	) -> (iter0, iter1: f64) {
		zx0 := init_zx; zy0 := init_zy; iter0 = init_iter; it0 := 0
		zx1 := init_zx; zy1 := init_zy; iter1 = init_iter; it1 := 0
		old_x0 := zx0; old_y0 := zy0; next0 := 4; per0 := 4
		old_x1 := zx1; old_y1 := zy1; next1 := 4; per1 := 4
		a0 := true
		a1 := true
		for a0 && a1 {
			zx02 := zx0 * zx0; zy02 := zy0 * zy0
			zx12 := zx1 * zx1; zy12 := zy1 * zy1
			if !(zx02 + zy02 < esc_r2) { a0 = false }
			if !(zx12 + zy12 < esc_r2) { a1 = false }
			if !a0 || !a1 { break }
			nzx0 := zx02 - zy02
			nzx1 := zx12 - zy12
			when ABS_RE {
				nzx0 = abs(nzx0)
				nzx1 = abs(nzx1)
			}
			nzx0 += cx0
			nzx1 += cx1
			nzy0 := (zx0 * zy0) * im_scale + cy0
			nzy1 := (zx1 * zy1) * im_scale + cy1
			if nzx0 == old_x0 && nzy0 == old_y0 {
				iter0 += f64(max_iters - it0) * iter_step
				a0 = false
			} else {
				zx0 = nzx0; zy0 = nzy0; iter0 += iter_step; it0 += 1
				if it0 >= max_iters { a0 = false }
				else if it0 == next0 { old_x0 = zx0; old_y0 = zy0; per0 <<= 1; next0 += per0 }
			}
			if nzx1 == old_x1 && nzy1 == old_y1 {
				iter1 += f64(max_iters - it1) * iter_step
				a1 = false
			} else {
				zx1 = nzx1; zy1 = nzy1; iter1 += iter_step; it1 += 1
				if it1 >= max_iters { a1 = false }
				else if it1 == next1 { old_x1 = zx1; old_y1 = zy1; per1 <<= 1; next1 += per1 }
			}
		}
		for a0 && it0 < max_iters {
			zx02 := zx0 * zx0; zy02 := zy0 * zy0
			if !(zx02 + zy02 < esc_r2) { break }
			nzx0 := zx02 - zy02
			when ABS_RE { nzx0 = abs(nzx0) }
			nzx0 += cx0
			nzy0 := (zx0 * zy0) * im_scale + cy0
			if nzx0 == old_x0 && nzy0 == old_y0 {
				iter0 += f64(max_iters - it0) * iter_step
				break
			}
			zx0 = nzx0; zy0 = nzy0; iter0 += iter_step; it0 += 1
			if it0 == next0 { old_x0 = zx0; old_y0 = zy0; per0 <<= 1; next0 += per0 }
		}
		for a1 && it1 < max_iters {
			zx12 := zx1 * zx1; zy12 := zy1 * zy1
			if !(zx12 + zy12 < esc_r2) { break }
			nzx1 := zx12 - zy12
			when ABS_RE { nzx1 = abs(nzx1) }
			nzx1 += cx1
			nzy1 := (zx1 * zy1) * im_scale + cy1
			if nzx1 == old_x1 && nzy1 == old_y1 {
				iter1 += f64(max_iters - it1) * iter_step
				break
			}
			zx1 = nzx1; zy1 = nzy1; iter1 += iter_step; it1 += 1
			if it1 == next1 { old_x1 = zx1; old_y1 = zy1; per1 <<= 1; next1 += per1 }
		}
		return iter0, iter1
	}

	write_pixel :: proc "contextless" (
		i: int,
		iter: f64,
		ge_thresh: f64,
		ge_rgb: [3]f64,
		ops: []Esc_Op,
		outputs: []f64,
		r0, r1, r2, r3, r4, r5: f64,
		lane_errors: []Eval_Error,
	) -> Eval_Error {
		rgb: [3]f64
		if iter >= ge_thresh {
			rgb = ge_rgb
		} else {
			ev_ok: bool
			rgb, ev_ok = eval_epilogue_rpn(ops, iter)
			if !ev_ok {
				if lane_errors != nil { lane_errors[i] = .Domain_Math_Error }
				return .Domain_Math_Error
			}
		}
		c0, c1, c2 := rgb[0], rgb[1], rgb[2]
		if c0 < r0 { c0 = r0 } else if c0 > r1 { c0 = r1 }
		if c1 < r2 { c1 = r2 } else if c1 > r3 { c1 = r3 }
		if c2 < r4 { c2 = r4 } else if c2 > r5 { c2 = r5 }
		outputs[i * 3 + 0] = c0
		outputs[i * 3 + 1] = c1
		outputs[i * 3 + 2] = c2
		if lane_errors != nil { lane_errors[i] = .None }
		return .None
	}

	// For |im_scale| <= 2 the quadratic term has norm <= |z|²,
	// including the reflected real component. Thus |z| <= 1/2 and
	// |c| < 1/4 imply an invariant disk. Leave ample rounding margin
	// and only skip exactly representable integer iteration counts.
	disk := max_iters > 0 && max_iters <= 1<<30 && esc_r2 > 0.25 && abs(im_scale) <= 2 &&
	        ep.init_zx*ep.init_zx + ep.init_zy*ep.init_zy < 0.249999999999 &&
	        ep.init_iter == 0 && iter_step == 1
	i := 0
	for i + 1 < n_samples {
		cx0 := inputs[i * 2]; cy0 := inputs[i * 2 + 1]
		cx1 := inputs[i * 2 + 2]; cy1 := inputs[i * 2 + 3]
		if math.is_nan(cx0) || math.is_inf(cx0, 0) || math.is_nan(cy0) || math.is_inf(cy0, 0) {
			if lane_errors != nil { lane_errors[i] = .Non_Finite_Input }
			return .Non_Finite_Input
		}
		if math.is_nan(cx1) || math.is_inf(cx1, 0) || math.is_nan(cy1) || math.is_inf(cy1, 0) {
			if lane_errors != nil { lane_errors[i + 1] = .Non_Finite_Input }
			return .Non_Finite_Input
		}
		if clamp_in {
			if cx0 < d0 { cx0 = d0 } else if cx0 > d1 { cx0 = d1 }
			if cy0 < d2 { cy0 = d2 } else if cy0 > d3 { cy0 = d3 }
			if cx1 < d0 { cx1 = d0 } else if cx1 > d1 { cx1 = d1 }
			if cy1 < d2 { cy1 = d2 } else if cy1 > d3 { cy1 = d3 }
		}
		iter0, iter1: f64
		if disk && cx0*cx0 + cy0*cy0 < 0.062499999999 && cx1*cx1 + cy1*cy1 < 0.062499999999 {
			iter0, iter1 = f64(max_iters), f64(max_iters)
		} else if abs_re {
			iter0, iter1 = escape_loop_step_pair(cx0, cy0, cx1, cy1, ep.init_zx, ep.init_zy, ep.init_iter, iter_step, esc_r2, im_scale, max_iters, true)
		} else {
			iter0, iter1 = escape_loop_step_pair(cx0, cy0, cx1, cy1, ep.init_zx, ep.init_zy, ep.init_iter, iter_step, esc_r2, im_scale, max_iters, false)
		}
		if e := write_pixel(i, iter0, ge_thresh, ge_rgb, ops, outputs, r0, r1, r2, r3, r4, r5, lane_errors); e != .None {
			return e
		}
		if e := write_pixel(i + 1, iter1, ge_thresh, ge_rgb, ops, outputs, r0, r1, r2, r3, r4, r5, lane_errors); e != .None {
			return e
		}
		i += 2
	}
	if i < n_samples {
		cx := inputs[i * 2]; cy := inputs[i * 2 + 1]
		if math.is_nan(cx) || math.is_inf(cx, 0) || math.is_nan(cy) || math.is_inf(cy, 0) {
			if lane_errors != nil { lane_errors[i] = .Non_Finite_Input }
			return .Non_Finite_Input
		}
		if clamp_in {
			if cx < d0 { cx = d0 } else if cx > d1 { cx = d1 }
			if cy < d2 { cy = d2 } else if cy > d3 { cy = d3 }
		}
		iter := escape_loop_one(cx, cy, ep.init_zx, ep.init_zy, ep.init_iter, iter_step, esc_r2, im_scale, max_iters, true) if abs_re else escape_loop_one(cx, cy, ep.init_zx, ep.init_zy, ep.init_iter, iter_step, esc_r2, im_scale, max_iters, false)
		if e := write_pixel(i, iter, ge_thresh, ge_rgb, ops, outputs, r0, r1, r2, r3, r4, r5, lane_errors); e != .None {
			return e
		}
	}
	return .None
}
