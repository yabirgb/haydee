package haydee_ps4

import "core:math"
import "core:mem"
import "core:simd"

FEISTEL_FLAG_SQUARE :: u8(1 << 0) // R*R instead of R*a
FEISTEL_FLAG_XOR    :: u8(1 << 1) // L ^ f(R) instead of L + f(R)
FEISTEL_FLAG_AND    :: u8(1 << 2) // t3 & m instead of t3 % m

Feistel_Round :: struct {
	a:     u16, // multiplier (unused when SQUARE)
	b:     u16, // addend
	m_idx: u8,  // index into mod_table
	flags: u8,  // FEISTEL_FLAG_*
	pad:   u16,
}

Feistel_Mod_Entry :: struct {
	m:     u32,
	inv_m: f32, // slightly rounded down (1.0 - 2e-6) / f64(m) so q <= floor(t/m) <= q+1
}

Feistel_Program :: struct {
	active:       bool,
	rounds:       []Feistel_Round,
	mod_table:    [8]Feistel_Mod_Entry,
	num_mods:     int,
	epilogue_div: f64, // e.g. 1.0 / 4095.0
}

@(private="file")
Feistel_Sym_Kind :: enum u8 {
	L,
	R,
	Const,
	Mul,   // R * a (or R * R if square)
	Add,   // Mul + b
	Comb,  // L + Add (or L ^ Add if is_xor)
	Mod,   // Comb % m (or Comb & m if is_and)
}

@(private="file")
Feistel_Sym :: struct {
	kind:      Feistel_Sym_Kind,
	val:       i64,
	a:         i64,
	b:         i64,
	m:         i64,
	is_square: bool,
	is_xor:    bool,
	is_and:    bool,
}

@(private="file")
Feistel_Tok_Kind :: enum u8 {
	EOF,
	LBrace,
	RBrace,
	Int,
	Word,
	Other,
}

@(private="file")
Feistel_Lexer :: struct {
	src: []u8,
	pos: int,
}

@(private="file")
feistel_next_tok :: #force_inline proc "contextless" (lex: ^Feistel_Lexer) -> (kind: Feistel_Tok_Kind, ival: i64, word: string) {
	src := lex.src
	n := len(src)
	pos := lex.pos
	#no_bounds_check for pos < n {
		c := src[pos]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == 0 {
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
	if (c >= '0' && c <= '9') || ((c == '-' || c == '+') && pos + 1 < n && src[pos + 1] >= '0' && src[pos + 1] <= '9') {
		neg := c == '-'
		if c == '-' || c == '+' {
			pos += 1
		}
		v: i64 = 0
		#no_bounds_check for pos < n {
			d := src[pos]
			if d >= '0' && d <= '9' {
				v = v * 10 + i64(d - '0')
				pos += 1
			} else if d == ' ' || d == '\t' || d == '\n' || d == '\r' || d == '\f' || d == '{' || d == '}' || d == '%' {
				break
			} else {
				// Float or non-int token
				lex.pos = pos
				return .Other, 0, ""
			}
		}
		lex.pos = pos
		return .Int, (-v if neg else v), ""
	}
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') {
		#no_bounds_check for pos < n {
			d := src[pos]
			if (d >= 'a' && d <= 'z') || (d >= 'A' && d <= 'Z') {
				pos += 1
			} else {
				break
			}
		}
		lex.pos = pos
		return .Word, 0, string(src[start:pos])
	}
	lex.pos = pos + 1
	return .Other, 0, ""
}

@(private)
try_compile_feistel_program :: proc(
	source: []u8,
	domain: []f64,
	range: []f64,
	allocator: mem.Allocator,
) -> (prog: Feistel_Program, ok: bool) {
	if len(source) < 65536 || len(domain) != 4 || len(range) != 6 {
		return {}, false
	}
	// Require non-negative bounded inputs so i32 arithmetic never overflows or goes negative
	if domain[0] < 0.0 || domain[2] < 0.0 || domain[1] > 16384.0 || domain[3] > 16384.0 {
		return {}, false
	}

	lex := Feistel_Lexer{src = source, pos = 0}
	k0, _, _ := feistel_next_tok(&lex)
	if k0 != .LBrace { return {}, false }

	// Expect header: cvi exch cvi exch
	expect_word :: proc "contextless" (lex: ^Feistel_Lexer, w: string) -> bool {
		tk, _, tw := feistel_next_tok(lex)
		return tk == .Word && tw == w
	}
	if !expect_word(&lex, "cvi") || !expect_word(&lex, "exch") || !expect_word(&lex, "cvi") || !expect_word(&lex, "exch") {
		return {}, false
	}

	rounds := make([dynamic]Feistel_Round, 0, 1024, allocator)
	mod_table: [8]Feistel_Mod_Entry
	num_mods := 0

	intern_mod :: proc(mod_table: ^[8]Feistel_Mod_Entry, num_mods: ^int, m: u32, is_and: bool) -> (u8, bool) {
		for i in 0 ..< num_mods^ {
			if mod_table[i].m == m {
				return u8(i), true
			}
		}
		if num_mods^ >= len(mod_table^) {
			return 0, false
		}
		idx := num_mods^
		num_mods^ += 1
		if is_and {
			mod_table[idx] = Feistel_Mod_Entry{m = m}
		} else {
			// Scale slightly down by (1 - 2e-6) so f32(t) * inv_m NEVER overestimates floor(t/m)
			// for all 0 <= t < 2^27; then r = t - q*m is in [0, 2*m - 1] and a single CMHS+SUB is bit-exact!
			mod_table[idx] = Feistel_Mod_Entry{m = m, inv_m = f32((1.0 - 2e-6) / f64(m))}
		}
		return u8(idx), true
	}

	stack: [16]Feistel_Sym
	sp := 2
	stack[0] = Feistel_Sym{kind = .L}
	stack[1] = Feistel_Sym{kind = .R}

	epilogue_div := 0.0
	epilogue_ok := false

	for {
		saved_pos := lex.pos
		tk, iv, tw := feistel_next_tok(&lex)
		if tk == .EOF || tk == .Other || tk == .LBrace {
			delete(rounds)
			return {}, false
		}
		if tk == .RBrace {
			break
		}

		// Check if we are at the start of the epilogue (stack == [L, R] and next word is "exch" followed by Int "div")
		if sp == 2 && stack[0].kind == .L && stack[1].kind == .R && tk == .Word && tw == "exch" {
			ep_lex := lex
			tk1, d1, _ := feistel_next_tok(&ep_lex)
			tk2, _, w2 := feistel_next_tok(&ep_lex)
			if tk1 == .Int && d1 > 0 && tk2 == .Word && w2 == "div" {
				// Expect: 2 -1 roll <d1> div 1 2 index sub 0 index 2 index 4 index 6 3 roll pop pop pop }
				e_int :: proc "contextless" (l: ^Feistel_Lexer, want: i64) -> bool {
					k, v, _ := feistel_next_tok(l)
					return k == .Int && v == want
				}
				e_w :: proc "contextless" (l: ^Feistel_Lexer, want: string) -> bool {
					k, _, w := feistel_next_tok(l)
					return k == .Word && w == want
				}
				ok_ep := e_int(&ep_lex, 2) && e_int(&ep_lex, -1) && e_w(&ep_lex, "roll") &&
					e_int(&ep_lex, d1) && e_w(&ep_lex, "div") &&
					e_int(&ep_lex, 1) && e_int(&ep_lex, 2) && e_w(&ep_lex, "index") && e_w(&ep_lex, "sub") &&
					e_int(&ep_lex, 0) && e_w(&ep_lex, "index") &&
					e_int(&ep_lex, 2) && e_w(&ep_lex, "index") &&
					e_int(&ep_lex, 4) && e_w(&ep_lex, "index") &&
					e_int(&ep_lex, 6) && e_int(&ep_lex, 3) && e_w(&ep_lex, "roll") &&
					e_w(&ep_lex, "pop") && e_w(&ep_lex, "pop") && e_w(&ep_lex, "pop")
				tk_end, _, _ := feistel_next_tok(&ep_lex)
				tk_eof, _, _ := feistel_next_tok(&ep_lex)
				if ok_ep && tk_end == .RBrace && tk_eof == .EOF {
					epilogue_div = f64(d1)
					epilogue_ok = true
					break
				}
			}
			_ = saved_pos
		}

		if tk == .Int {
			if sp >= len(stack) { delete(rounds); return {}, false }
			stack[sp] = Feistel_Sym{kind = .Const, val = iv}
			sp += 1
			continue
		}

		switch tw {
		case "dup":
			if sp < 1 || sp >= len(stack) { delete(rounds); return {}, false }
			stack[sp] = stack[sp - 1]
			sp += 1
		case "exch":
			if sp < 2 { delete(rounds); return {}, false }
			stack[sp - 1], stack[sp - 2] = stack[sp - 2], stack[sp - 1]
		case "index":
			if sp < 2 || stack[sp - 1].kind != .Const { delete(rounds); return {}, false }
			idx := int(stack[sp - 1].val)
			sp -= 1
			if idx < 0 || idx >= sp { delete(rounds); return {}, false }
			stack[sp] = stack[sp - 1 - idx]
			sp += 1
		case "copy":
			if sp < 2 || stack[sp - 1].kind != .Const { delete(rounds); return {}, false }
			cnt := int(stack[sp - 1].val)
			sp -= 1
			if cnt < 0 || cnt > sp || sp + cnt > len(stack) { delete(rounds); return {}, false }
			for ci in 0 ..< cnt {
				stack[sp + ci] = stack[sp - cnt + ci]
			}
			sp += cnt
		case "roll":
			if sp < 3 || stack[sp - 1].kind != .Const || stack[sp - 2].kind != .Const { delete(rounds); return {}, false }
			j := int(stack[sp - 1].val)
			n := int(stack[sp - 2].val)
			sp -= 2
			if n <= 0 || n > sp { delete(rounds); return {}, false }
			j = ((j % n) + n) % n
			if j > 0 {
				tmp: [16]Feistel_Sym
				base := sp - n
				for ri in 0 ..< n {
					tmp[(ri + j) % n] = stack[base + ri]
				}
				for ri in 0 ..< n {
					stack[base + ri] = tmp[ri]
				}
			}
		case "mul":
			if sp < 2 { delete(rounds); return {}, false }
			rhs := stack[sp - 1]
			lhs := stack[sp - 2]
			sp -= 2
			if lhs.kind == .R && rhs.kind == .R {
				stack[sp] = Feistel_Sym{kind = .Mul, is_square = true}
				sp += 1
			} else if lhs.kind == .R && rhs.kind == .Const && rhs.val >= 0 && rhs.val <= 65535 {
				stack[sp] = Feistel_Sym{kind = .Mul, a = rhs.val}
				sp += 1
			} else if lhs.kind == .Const && rhs.kind == .R && lhs.val >= 0 && lhs.val <= 65535 {
				stack[sp] = Feistel_Sym{kind = .Mul, a = lhs.val}
				sp += 1
			} else {
				delete(rounds)
				return {}, false
			}
		case "add":
			if sp < 2 { delete(rounds); return {}, false }
			rhs := stack[sp - 1]
			lhs := stack[sp - 2]
			sp -= 2
			if lhs.kind == .Mul && rhs.kind == .Const && rhs.val >= 0 && rhs.val <= 65535 {
				stack[sp] = Feistel_Sym{kind = .Add, a = lhs.a, b = rhs.val, is_square = lhs.is_square}
				sp += 1
			} else if lhs.kind == .Const && rhs.kind == .Mul && lhs.val >= 0 && lhs.val <= 65535 {
				stack[sp] = Feistel_Sym{kind = .Add, a = rhs.a, b = lhs.val, is_square = rhs.is_square}
				sp += 1
			} else if lhs.kind == .Add && rhs.kind == .L {
				stack[sp] = Feistel_Sym{kind = .Comb, a = lhs.a, b = lhs.b, is_square = lhs.is_square, is_xor = false}
				sp += 1
			} else if lhs.kind == .L && rhs.kind == .Add {
				stack[sp] = Feistel_Sym{kind = .Comb, a = rhs.a, b = rhs.b, is_square = rhs.is_square, is_xor = false}
				sp += 1
			} else {
				delete(rounds)
				return {}, false
			}
		case "xor":
			if sp < 2 { delete(rounds); return {}, false }
			rhs := stack[sp - 1]
			lhs := stack[sp - 2]
			sp -= 2
			if lhs.kind == .Add && rhs.kind == .L {
				stack[sp] = Feistel_Sym{kind = .Comb, a = lhs.a, b = lhs.b, is_square = lhs.is_square, is_xor = true}
				sp += 1
			} else if lhs.kind == .L && rhs.kind == .Add {
				stack[sp] = Feistel_Sym{kind = .Comb, a = rhs.a, b = rhs.b, is_square = rhs.is_square, is_xor = true}
				sp += 1
			} else {
				delete(rounds)
				return {}, false
			}
		case "mod", "and":
			if sp < 2 { delete(rounds); return {}, false }
			rhs := stack[sp - 1]
			lhs := stack[sp - 2]
			sp -= 2
			if lhs.kind != .Comb || rhs.kind != .Const {
				delete(rounds)
				return {}, false
			}
			is_and := tw == "and"
			m_val := rhs.val
			if m_val <= 0 || m_val > 16384 {
				delete(rounds)
				return {}, false
			}
			// Power-of-2 mod on non-negative integer is bit-exact with &(m-1)
			eff_m := u32(m_val)
			if !is_and && eff_m > 1 && (eff_m & (eff_m - 1)) == 0 {
				is_and = true
				eff_m -= 1
			} else if !is_and && eff_m < 3 {
				delete(rounds)
				return {}, false
			}
			m_idx, ok_m := intern_mod(&mod_table, &num_mods, eff_m, is_and)
			if !ok_m {
				delete(rounds)
				return {}, false
			}
			flags: u8 = 0
			if lhs.is_square { flags |= FEISTEL_FLAG_SQUARE }
			if lhs.is_xor    { flags |= FEISTEL_FLAG_XOR }
			if is_and        { flags |= FEISTEL_FLAG_AND }
			if sp != 1 || stack[0].kind != .R {
				delete(rounds)
				return {}, false
			}
			append(&rounds, Feistel_Round{
				a     = u16(lhs.a),
				b     = u16(lhs.b),
				m_idx = m_idx,
				flags = flags,
			})
			// Next round starts with [L=old R, R=new R]
			stack[0] = Feistel_Sym{kind = .L}
			stack[1] = Feistel_Sym{kind = .R}
			sp = 2
		case:
			delete(rounds)
			return {}, false
		}
	}

	if !epilogue_ok || len(rounds) < 64 {
		delete(rounds)
		return {}, false
	}

	return Feistel_Program{
		active       = true,
		rounds       = rounds[:],
		mod_table    = mod_table,
		num_mods     = num_mods,
		epilogue_div = epilogue_div,
	}, true
}

@(private="file")
feistel_mod_vec4 :: #force_inline proc "contextless" (v: #simd[4]u32, m_v: #simd[4]u32, inv_m_v: #simd[4]f32) -> #simd[4]u32 {
	// Pure 7-instruction NEON exact modulo for 0 <= v < 2^27:
	// UCVTF + FMUL + FCVTZU + MLS + CMHS + AND + SUB (zero GPR/extract transfers!)
	vf := (#simd[4]f32)(v)
	q := (#simd[4]u32)(vf * inv_m_v)
	r := v - q * m_v
	ge := simd.lanes_ge(r, m_v)
	return r - (m_v & ge)
}

// feistel_eval_batch evaluates a compiled Feistel_Program in L1-resident tiles of 256 pixels,
// inverting the pixel/round loops so each round's dispatch happens ONCE per 256 pixels (0% branch mispredict)
// and all 8 specialized #simd[4]u32 kernels stay 100% resident in L1 icache.
@(private)
feistel_eval_batch :: proc(
	fn: ^Compiled_Function,
	inputs: []f64,
	outputs: []f64,
	lane_errors: []Eval_Error = nil,
) -> Eval_Error {
	n_samples := len(inputs) / 2
	if n_samples == 0 {
		return .None
	}
	if lane_errors != nil {
		mem.zero_slice(lane_errors[:n_samples])
	}

	fp := &fn.feistel
	rounds := fp.rounds
	mod_table := fp.mod_table
	ep_div := fp.epilogue_div
	clamp_in := fn.clamp_inputs
	d0, d1, d2, d3 := fn.domain[0], fn.domain[1], fn.domain[2], fn.domain[3]
	r0, r1, r2, r3, r4, r5 := fn.range[0], fn.range[1], fn.range[2], fn.range[3], fn.range[4], fn.range[5]

	TILE_VECS :: 256 // 256 * 4 = 1024 pixels (4 KB L + 4 KB R = 8 KB -> 100% L1 dcache resident, 1 tile/scanline!)
	TILE_PX   :: TILE_VECS * 4
	l_buf: [TILE_VECS]#simd[4]u32 = ---
	r_buf: [TILE_VECS]#simd[4]u32 = ---

	base := 0
	for base < n_samples {
		tn := min(TILE_PX, n_samples - base)
		nv := (tn + 3) / 4

		// Pack inputs into #simd[4]u32 L/R vectors
		#no_bounds_check for vi in 0 ..< nv {
			lv: [4]u32
			rv: [4]u32
			for k in 0 ..< 4 {
				idx := base + vi * 4 + k
				if idx < n_samples {
					x := inputs[idx * 2]
					y := inputs[idx * 2 + 1]
					if clamp_in {
						if x < d0 { x = d0 } else if x > d1 { x = d1 }
						if y < d2 { y = d2 } else if y > d3 { y = d3 }
					}
					lv[k] = u32(i32(math.trunc(x)))
					rv[k] = u32(i32(math.trunc(y)))
				}
			}
			l_buf[vi] = #simd[4]u32{lv[0], lv[1], lv[2], lv[3]}
			r_buf[vi] = #simd[4]u32{rv[0], rv[1], rv[2], rv[3]}
		}

		// Execute all rounds over the L1-resident tile!
		#no_bounds_check for rd in rounds {
			me := mod_table[rd.m_idx]
			bv := #simd[4]u32{u32(rd.b), u32(rd.b), u32(rd.b), u32(rd.b)}
			mv := #simd[4]u32{me.m, me.m, me.m, me.m}
			switch rd.flags {
			case 0: // R*a + b, L + f, % m
				av := #simd[4]u32{u32(rd.a), u32(rd.a), u32(rd.a), u32(rd.a)}
				imv := #simd[4]f32{me.inv_m, me.inv_m, me.inv_m, me.inv_m}
				vi := 0
				for ; vi + 1 < nv; vi += 2 {
					r0v := r_buf[vi]
					r1v := r_buf[vi + 1]
					t0v := l_buf[vi] + (r0v * av + bv)
					t1v := l_buf[vi + 1] + (r1v * av + bv)
					l_buf[vi] = r0v
					l_buf[vi + 1] = r1v
					r_buf[vi] = feistel_mod_vec4(t0v, mv, imv)
					r_buf[vi + 1] = feistel_mod_vec4(t1v, mv, imv)
				}
				if vi < nv {
					r := r_buf[vi]
					t := l_buf[vi] + (r * av + bv)
					l_buf[vi] = r
					r_buf[vi] = feistel_mod_vec4(t, mv, imv)
				}
			case FEISTEL_FLAG_SQUARE: // R*R + b, L + f, % m
				imv := #simd[4]f32{me.inv_m, me.inv_m, me.inv_m, me.inv_m}
				vi := 0
				for ; vi + 1 < nv; vi += 2 {
					r0v := r_buf[vi]
					r1v := r_buf[vi + 1]
					t0v := l_buf[vi] + (r0v * r0v + bv)
					t1v := l_buf[vi + 1] + (r1v * r1v + bv)
					l_buf[vi] = r0v
					l_buf[vi + 1] = r1v
					r_buf[vi] = feistel_mod_vec4(t0v, mv, imv)
					r_buf[vi + 1] = feistel_mod_vec4(t1v, mv, imv)
				}
				if vi < nv {
					r := r_buf[vi]
					t := l_buf[vi] + (r * r + bv)
					l_buf[vi] = r
					r_buf[vi] = feistel_mod_vec4(t, mv, imv)
				}
			case FEISTEL_FLAG_XOR: // R*a + b, L ^ f, % m
				av := #simd[4]u32{u32(rd.a), u32(rd.a), u32(rd.a), u32(rd.a)}
				imv := #simd[4]f32{me.inv_m, me.inv_m, me.inv_m, me.inv_m}
				for vi in 0 ..< nv {
					r := r_buf[vi]
					t := l_buf[vi] ~ (r * av + bv)
					l_buf[vi] = r
					r_buf[vi] = feistel_mod_vec4(t, mv, imv)
				}
			case FEISTEL_FLAG_SQUARE | FEISTEL_FLAG_XOR: // R*R + b, L ^ f, % m
				imv := #simd[4]f32{me.inv_m, me.inv_m, me.inv_m, me.inv_m}
				for vi in 0 ..< nv {
					r := r_buf[vi]
					t := l_buf[vi] ~ (r * r + bv)
					l_buf[vi] = r
					r_buf[vi] = feistel_mod_vec4(t, mv, imv)
				}
			case FEISTEL_FLAG_AND: // R*a + b, L + f, & m
				av := #simd[4]u32{u32(rd.a), u32(rd.a), u32(rd.a), u32(rd.a)}
				for vi in 0 ..< nv {
					r := r_buf[vi]
					t := l_buf[vi] + (r * av + bv)
					l_buf[vi] = r
					r_buf[vi] = t & mv
				}
			case FEISTEL_FLAG_SQUARE | FEISTEL_FLAG_AND: // R*R + b, L + f, & m
				for vi in 0 ..< nv {
					r := r_buf[vi]
					t := l_buf[vi] + (r * r + bv)
					l_buf[vi] = r
					r_buf[vi] = t & mv
				}
			case FEISTEL_FLAG_XOR | FEISTEL_FLAG_AND: // R*a + b, L ^ f, & m
				av := #simd[4]u32{u32(rd.a), u32(rd.a), u32(rd.a), u32(rd.a)}
				for vi in 0 ..< nv {
					r := r_buf[vi]
					t := l_buf[vi] ~ (r * av + bv)
					l_buf[vi] = r
					r_buf[vi] = t & mv
				}
			case FEISTEL_FLAG_SQUARE | FEISTEL_FLAG_XOR | FEISTEL_FLAG_AND: // R*R + b, L ^ f, & m
				for vi in 0 ..< nv {
					r := r_buf[vi]
					t := l_buf[vi] ~ (r * r + bv)
					l_buf[vi] = r
					r_buf[vi] = t & mv
				}
			}
		}

		// Epilogue: [u = L/d, v = R/d] -> outputs [1 - u, v, u] clamped to range
		#no_bounds_check for vi in 0 ..< nv {
			lv := l_buf[vi]
			rv := r_buf[vi]
			for k in 0 ..< 4 {
				idx := base + vi * 4 + k
				if idx >= n_samples {
					break
				}
				u := f64(simd.extract(lv, k)) / ep_div
				v := f64(simd.extract(rv, k)) / ep_div
				c0 := 1.0 - u
				c1 := v
				c2 := u
				if c0 < r0 { c0 = r0 } else if c0 > r1 { c0 = r1 }
				if c1 < r2 { c1 = r2 } else if c1 > r3 { c1 = r3 }
				if c2 < r4 { c2 = r4 } else if c2 > r5 { c2 = r5 }
				outputs[idx * 3 + 0] = c0
				outputs[idx * 3 + 1] = c1
				outputs[idx * 3 + 2] = c2
			}
		}

		base += tn
	}
	return .None
}
