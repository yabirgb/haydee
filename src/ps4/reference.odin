package haydee_ps4

import "base:intrinsics"
import "core:math"

@(private)
MIN_I32_F64 :: f64(-2147483648.0)
@(private)
MAX_I32_F64 :: f64(2147483647.0)
@(private)
F64_EXACT_INT_BOUND :: f64(4503599627370496.0) // 2^52

validate_domain_range :: proc(
	domain: []f64,
	range: []f64,
	limits: Compile_Limits = {},
) -> (num_inputs: int, num_outputs: int, err: Compile_Error) {
	eff_ch := limits.max_channels > 0 ? limits.max_channels : DEFAULT_MAX_CHANNELS
	if len(domain) == 0 || (len(domain) & 1) != 0 {
		return 0, 0, .Invalid_Domain
	}
	num_inputs = len(domain) / 2
	if num_inputs > eff_ch {
		return 0, 0, .Invalid_Domain
	}
	for i in 0 ..< num_inputs {
		dmin := domain[2*i]
		dmax := domain[2*i + 1]
		if !ps_is_finite(dmin) || !ps_is_finite(dmax) || dmin > dmax {
			return 0, 0, .Invalid_Domain
		}
	}

	if len(range) == 0 || (len(range) & 1) != 0 {
		return 0, 0, .Invalid_Range
	}
	num_outputs = len(range) / 2
	if num_outputs > eff_ch {
		return 0, 0, .Invalid_Range
	}
	for i in 0 ..< num_outputs {
		rmin := range[2*i]
		rmax := range[2*i + 1]
		if !ps_is_finite(rmin) || !ps_is_finite(rmax) || rmin > rmax {
			return 0, 0, .Invalid_Range
		}
	}
	return num_inputs, num_outputs, .None
}

@(private)
ps_is_finite :: #force_inline proc "contextless" (x: f64) -> bool {
	return (transmute(u64)x & 0x7FF0_0000_0000_0000) != 0x7FF0_0000_0000_0000
}

@(private)
ps_clamp_f64 :: #force_inline proc "contextless" (x, lo, hi: f64) -> f64 {
	if x < lo { return lo }
	if x > hi { return hi }
	return x
}

// PostScript round: nearest integer, halfway values round toward +infinity.
ps_round_f64 :: #force_inline proc "contextless" (x: f64) -> f64 {
	if !ps_is_finite(x) || math.abs(x) >= F64_EXACT_INT_BOUND {
		return x
	}
	f := math.floor(x)
	if (x - f) >= 0.5 {
		return f + 1.0
	}
	return f
}

@(rodata)
PS_FAST_SIN_CONSTS := [17]f64{
	1.0 / 180.0,               // [0]
	0.5,                       // [1]
	180.0,                     // [2]
	math.PI / 180.0,           // [3]
	-90.0,                     // [4]
	1.0,                       // [5]
	1e13,                      // [6]
	-8.22063524662432950e-18,  // [7] c19
	 2.81145725434552060e-15,  // [8] c17
	-7.64716373181981641e-13,  // [9] c15
	 1.60590438368216133e-10,  // [10] c13
	-2.50521083854417202e-08,  // [11] c11
	 2.75573192239858925e-06,  // [12] c9
	-1.98412698412698413e-04,  // [13] c7
	 8.33333333333333322e-03,  // [14] c5
	-1.66666666666666657e-01,  // [15] c3
	90.0,                      // [16]
}

ps_sin_f64 :: proc "contextless" (deg: f64) -> (f64, Eval_Error) {
	if !ps_is_finite(deg) {
		return 0, .Domain_Math_Error
	}
	if math.abs(deg) < 1e13 {
		q := math.floor(intrinsics.fused_mul_add(deg, PS_FAST_SIN_CONSTS[0], PS_FAST_SIN_CONSTS[1]))
		r_deg := deg - q * PS_FAST_SIN_CONSTS[2]
		q_odd := (u64(i64(q)) & 1) << 63
		if r_deg == 90.0 {
			return transmute(f64)(transmute(u64)f64(1.0) ~ q_odd), .None
		}
		if r_deg == -90.0 {
			return transmute(f64)(transmute(u64)f64(-1.0) ~ q_odd), .None
		}
		r := transmute(f64)(transmute(u64)(r_deg * PS_FAST_SIN_CONSTS[3]) ~ q_odd)
		r2 := r * r
		p := PS_FAST_SIN_CONSTS[7]
		p = intrinsics.fused_mul_add(p, r2, PS_FAST_SIN_CONSTS[8])
		p = intrinsics.fused_mul_add(p, r2, PS_FAST_SIN_CONSTS[9])
		p = intrinsics.fused_mul_add(p, r2, PS_FAST_SIN_CONSTS[10])
		p = intrinsics.fused_mul_add(p, r2, PS_FAST_SIN_CONSTS[11])
		p = intrinsics.fused_mul_add(p, r2, PS_FAST_SIN_CONSTS[12])
		p = intrinsics.fused_mul_add(p, r2, PS_FAST_SIN_CONSTS[13])
		p = intrinsics.fused_mul_add(p, r2, PS_FAST_SIN_CONSTS[14])
		p = intrinsics.fused_mul_add(p, r2, PS_FAST_SIN_CONSTS[15])
		r3 := r * r2
		return intrinsics.fused_mul_add(p, r3, r), .None
	}
	rem := math.mod(deg, 360.0)
	if rem == 0.0 {
		return deg == 0.0 ? deg : 0.0, .None
	}
	if rem == 90.0 || rem == -270.0  { return  1.0, .None }
	if rem == 180.0 || rem == -180.0 { return  0.0, .None }
	if rem == 270.0 || rem == -90.0  { return -1.0, .None }
	return math.sin(rem * (math.PI / 180.0)), .None
}

ps_cos_f64 :: proc "contextless" (deg: f64) -> (f64, Eval_Error) {
	if !ps_is_finite(deg) {
		return 0, .Domain_Math_Error
	}
	if math.abs(deg) < 1e13 {
		return ps_sin_f64(deg + 90.0)
	}
	rem := math.mod(deg, 360.0)
	if rem == 0.0                    { return  1.0, .None }
	if rem == 90.0 || rem == -270.0  { return  0.0, .None }
	if rem == 180.0 || rem == -180.0 { return -1.0, .None }
	if rem == 270.0 || rem == -90.0  { return  0.0, .None }
	return math.cos(rem * (math.PI / 180.0)), .None
}

// PostScript atan: num den atan -> angle in degrees in [0, 360).
ps_atan_f64 :: proc "contextless" (num, den: f64) -> (f64, Eval_Error) {
	if !ps_is_finite(num) || !ps_is_finite(den) {
		return 0, .Domain_Math_Error
	}
	if num == 0.0 && den == 0.0 {
		return 0, .Domain_Math_Error
	}
	deg := math.atan2(num, den) * (180.0 / math.PI)
	if deg < 0.0 {
		deg += 360.0
	}
	if deg >= 360.0 || deg == 0.0 {
		deg = 0.0
	}
	return deg, .None
}

ps_exp_f64 :: proc "contextless" (base, exponent: f64) -> (f64, Eval_Error) {
	if !ps_is_finite(base) || !ps_is_finite(exponent) {
		return 0, .Domain_Math_Error
	}
	if base == 0.0 && exponent < 0.0 {
		return 0, .Domain_Math_Error
	}
	if base < 0.0 && math.floor(exponent) != exponent {
		return 0, .Domain_Math_Error
	}
	res := math.pow(base, exponent)
	if !ps_is_finite(res) {
		return 0, .Domain_Math_Error
	}
	return res, .None
}

ps_ln_f64 :: proc "contextless" (x: f64) -> (f64, Eval_Error) {
	if !ps_is_finite(x) || x <= 0.0 {
		return 0, .Domain_Math_Error
	}
	return math.ln(x), .None
}

ps_log_f64 :: proc "contextless" (x: f64) -> (f64, Eval_Error) {
	if !ps_is_finite(x) || x <= 0.0 {
		return 0, .Domain_Math_Error
	}
	return math.log10(x), .None
}

ps_sqrt_f64 :: proc "contextless" (x: f64) -> (f64, Eval_Error) {
	if !ps_is_finite(x) || x < 0.0 {
		return 0, .Domain_Math_Error
	}
	return math.sqrt(x), .None
}

ps_cvi_f64 :: proc "contextless" (x: f64) -> (i32, Eval_Error) {
	if !ps_is_finite(x) {
		return 0, .Range_Check_Error
	}
	t := math.trunc(x)
	if t < MIN_I32_F64 || t > MAX_I32_F64 {
		return 0, .Range_Check_Error
	}
	return i32(t), .None
}

// Logical 32-bit shift: positive shifts left, negative shifts logically right (zero-fill).
ps_bitshift_i32 :: #force_inline proc "contextless" (val, shift: i32) -> i32 {
	if shift >= 32 || shift <= -32 {
		return 0
	}
	u := u32(val)
	if shift > 0 {
		return i32(u << u32(shift))
	}
	if shift < 0 {
		return i32(u >> u32(-shift))
	}
	return val
}

// Value-level exact PostScript operator execution (shared by scalar reference & constant folder).
ps_exec_unary_val :: proc "contextless" (op: Operator, a: Value) -> (Value, Eval_Error) {
	#partial switch op {
	case .Abs:
		switch a.kind {
		case .Int:
			if a.i == min(i32) {
				return val_real(2147483648.0), .None
			}
			return val_int(abs(a.i)), .None
		case .Real:
			return val_real(math.abs(a.r)), .None
		case .Bool:
			return {}, .Type_Mismatch
		}
	case .Neg:
		switch a.kind {
		case .Int:
			if a.i == min(i32) {
				return val_real(2147483648.0), .None
			}
			return val_int(-a.i), .None
		case .Real:
			return val_real(-a.r), .None
		case .Bool:
			return {}, .Type_Mismatch
		}
	case .Ceiling:
		switch a.kind {
		case .Int:  return a, .None
		case .Real: return val_real(math.ceil(a.r)), .None
		case .Bool: return {}, .Type_Mismatch
		}
	case .Floor:
		switch a.kind {
		case .Int:  return a, .None
		case .Real: return val_real(math.floor(a.r)), .None
		case .Bool: return {}, .Type_Mismatch
		}
	case .Round:
		switch a.kind {
		case .Int:  return a, .None
		case .Real: return val_real(ps_round_f64(a.r)), .None
		case .Bool: return {}, .Type_Mismatch
		}
	case .Truncate:
		switch a.kind {
		case .Int:  return a, .None
		case .Real: return val_real(math.trunc(a.r)), .None
		case .Bool: return {}, .Type_Mismatch
		}
	case .Cvi:
		switch a.kind {
		case .Int:  return a, .None
		case .Real:
			iv, err := ps_cvi_f64(a.r)
			if err != .None { return {}, err }
			return val_int(iv), .None
		case .Bool: return {}, .Type_Mismatch
		}
	case .Cvr:
		switch a.kind {
		case .Int:  return val_real(f64(a.i)), .None
		case .Real: return a, .None
		case .Bool: return {}, .Type_Mismatch
		}
	case .Sin:
		if a.kind == .Bool { return {}, .Type_Mismatch }
		r, err := ps_sin_f64(val_as_f64(a))
		return val_real(r), err
	case .Cos:
		if a.kind == .Bool { return {}, .Type_Mismatch }
		r, err := ps_cos_f64(val_as_f64(a))
		return val_real(r), err
	case .Sqrt:
		if a.kind == .Bool { return {}, .Type_Mismatch }
		r, err := ps_sqrt_f64(val_as_f64(a))
		return val_real(r), err
	case .Ln:
		if a.kind == .Bool { return {}, .Type_Mismatch }
		r, err := ps_ln_f64(val_as_f64(a))
		return val_real(r), err
	case .Log:
		if a.kind == .Bool { return {}, .Type_Mismatch }
		r, err := ps_log_f64(val_as_f64(a))
		return val_real(r), err
	case .Not:
		switch a.kind {
		case .Int:  return val_int(~a.i), .None
		case .Bool: return val_bool(!a.b), .None
		case .Real: return {}, .Type_Mismatch
		}
	}
	return {}, .Type_Mismatch
}

ps_exec_binary_val :: proc "contextless" (op: Operator, a, b: Value) -> (Value, Eval_Error) {
	#partial switch op {
	case .Add:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		if a.kind == .Int && b.kind == .Int {
			sum := i64(a.i) + i64(b.i)
			if sum >= i64(min(i32)) && sum <= i64(max(i32)) {
				return val_int(i32(sum)), .None
			}
			return val_real(f64(sum)), .None
		}
		res := val_as_f64(a) + val_as_f64(b)
		if !ps_is_finite(res) { return {}, .Domain_Math_Error }
		return val_real(res), .None
	case .Sub:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		if a.kind == .Int && b.kind == .Int {
			diff := i64(a.i) - i64(b.i)
			if diff >= i64(min(i32)) && diff <= i64(max(i32)) {
				return val_int(i32(diff)), .None
			}
			return val_real(f64(diff)), .None
		}
		res := val_as_f64(a) - val_as_f64(b)
		if !ps_is_finite(res) { return {}, .Domain_Math_Error }
		return val_real(res), .None
	case .Mul:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		if a.kind == .Int && b.kind == .Int {
			prod := i64(a.i) * i64(b.i)
			if prod >= i64(min(i32)) && prod <= i64(max(i32)) {
				return val_int(i32(prod)), .None
			}
			res := f64(a.i) * f64(b.i)
			if !ps_is_finite(res) { return {}, .Domain_Math_Error }
			return val_real(res), .None
		}
		res := val_as_f64(a) * val_as_f64(b)
		if !ps_is_finite(res) { return {}, .Domain_Math_Error }
		return val_real(res), .None
	case .Div:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		den := val_as_f64(b)
		if den == 0.0 { return {}, .Division_By_Zero }
		res := val_as_f64(a) / den
		if !ps_is_finite(res) { return {}, .Domain_Math_Error }
		return val_real(res), .None
	case .Idiv:
		if a.kind != .Int || b.kind != .Int { return {}, .Type_Mismatch }
		if b.i == 0 { return {}, .Division_By_Zero }
		if a.i == min(i32) && b.i == -1 { return {}, .Range_Check_Error }
		return val_int(a.i / b.i), .None
	case .Mod:
		if a.kind != .Int || b.kind != .Int { return {}, .Type_Mismatch }
		if b.i == 0 { return {}, .Division_By_Zero }
		if b.i == -1 { return val_int(0), .None }
		return val_int(a.i % b.i), .None
	case .Atan:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		r, err := ps_atan_f64(val_as_f64(a), val_as_f64(b))
		return val_real(r), err
	case .Exp:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		r, err := ps_exp_f64(val_as_f64(a), val_as_f64(b))
		return val_real(r), err
	case .And:
		if a.kind == .Int && b.kind == .Int { return val_int(a.i & b.i), .None }
		if a.kind == .Bool && b.kind == .Bool { return val_bool(a.b && b.b), .None }
		return {}, .Type_Mismatch
	case .Or:
		if a.kind == .Int && b.kind == .Int { return val_int(a.i | b.i), .None }
		if a.kind == .Bool && b.kind == .Bool { return val_bool(a.b || b.b), .None }
		return {}, .Type_Mismatch
	case .Xor:
		if a.kind == .Int && b.kind == .Int { return val_int(a.i ~ b.i), .None }
		if a.kind == .Bool && b.kind == .Bool { return val_bool(a.b != b.b), .None }
		return {}, .Type_Mismatch
	case .Bitshift:
		if a.kind != .Int || b.kind != .Int { return {}, .Type_Mismatch }
		return val_int(ps_bitshift_i32(a.i, b.i)), .None
	case .Eq:
		if a.kind == .Bool && b.kind == .Bool { return val_bool(a.b == b.b), .None }
		if a.kind == .Bool || b.kind == .Bool { return val_bool(false), .None }
		if a.kind == .Int && b.kind == .Int { return val_bool(a.i == b.i), .None }
		return val_bool(val_as_f64(a) == val_as_f64(b)), .None
	case .Ne:
		if a.kind == .Bool && b.kind == .Bool { return val_bool(a.b != b.b), .None }
		if a.kind == .Bool || b.kind == .Bool { return val_bool(true), .None }
		if a.kind == .Int && b.kind == .Int { return val_bool(a.i != b.i), .None }
		return val_bool(val_as_f64(a) != val_as_f64(b)), .None
	case .Lt:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		if a.kind == .Int && b.kind == .Int { return val_bool(a.i < b.i), .None }
		return val_bool(val_as_f64(a) < val_as_f64(b)), .None
	case .Le:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		if a.kind == .Int && b.kind == .Int { return val_bool(a.i <= b.i), .None }
		return val_bool(val_as_f64(a) <= val_as_f64(b)), .None
	case .Gt:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		if a.kind == .Int && b.kind == .Int { return val_bool(a.i > b.i), .None }
		return val_bool(val_as_f64(a) > val_as_f64(b)), .None
	case .Ge:
		if a.kind == .Bool || b.kind == .Bool { return {}, .Type_Mismatch }
		if a.kind == .Int && b.kind == .Int { return val_bool(a.i >= b.i), .None }
		return val_bool(val_as_f64(a) >= val_as_f64(b)), .None
	}
	return {}, .Type_Mismatch
}

@(private)
Ref_Frame :: struct {
	start: u32,
	len:   u32,
	pc:    u32,
}

// Exact scalar reference interpreter executing parsed AST directly.
// Uses an explicit iterative frame stack (no OS stack recursion).
eval_reference :: proc(
	prog: ^Ast_Program,
	domain: []f64,
	range: []f64,
	inputs: []f64,
	outputs: []f64,
	clamp_inputs: bool = true,
	max_stack_depth: int = DEFAULT_MAX_STACK_DEPTH,
	max_steps: int = DEFAULT_MAX_EVAL_STEPS,
) -> Eval_Error {
	num_in, num_out, derr := validate_domain_range(domain, range)
	if derr != .None {
		return .Invalid_Function
	}
	if len(inputs) != num_in || len(outputs) != num_out {
		return .Invalid_Arg_Count
	}
	stack_cap := max_stack_depth > 0 ? max_stack_depth : DEFAULT_MAX_STACK_DEPTH
	if num_in > stack_cap || num_out > stack_cap {
		return .Stack_Overflow
	}
	step_budget := max_steps > 0 ? max_steps : DEFAULT_MAX_EVAL_STEPS

	stack := make([dynamic]Value, 0, min(stack_cap, 256))
	defer delete(stack)

	for i in 0 ..< num_in {
		x := inputs[i]
		if !ps_is_finite(x) {
			return .Non_Finite_Input
		}
		if clamp_inputs {
			x = ps_clamp_f64(x, domain[2*i], domain[2*i + 1])
		}
		append(&stack, val_real(x))
	}

	frames: [DEFAULT_MAX_PROC_DEPTH + 4]Ref_Frame
	sp := 0
	frames[0] = Ref_Frame{start = prog.root_start, len = prog.root_len, pc = 0}
	sp = 1

	steps := 0
	for sp > 0 {
		frame := &frames[sp - 1]
		if frame.pc >= frame.len {
			sp -= 1
			continue
		}
		node := prog.nodes[frame.start + frame.pc]
		frame.pc += 1

		steps += 1
		if steps > step_budget {
			return .Step_Limit_Exceeded
		}

		switch node.kind {
		case .Int_Lit:
			if len(stack) >= stack_cap { return .Stack_Overflow }
			append(&stack, val_int(node.i))
		case .Real_Lit:
			if len(stack) >= stack_cap { return .Stack_Overflow }
			append(&stack, val_real(node.r))
		case .Bool_Lit:
			if len(stack) >= stack_cap { return .Stack_Overflow }
			append(&stack, val_bool(node.b))
		case .If:
			if len(stack) < 1 { return .Stack_Underflow }
			cond := stack[len(stack) - 1]
			pop(&stack)
			if cond.kind != .Bool { return .Type_Mismatch }
			if cond.b {
				if sp >= len(frames) { return .Stack_Overflow }
				frames[sp] = Ref_Frame{start = node.then_start, len = node.then_len, pc = 0}
				sp += 1
			}
		case .Ifelse:
			if len(stack) < 1 { return .Stack_Underflow }
			cond := stack[len(stack) - 1]
			pop(&stack)
			if cond.kind != .Bool { return .Type_Mismatch }
			if sp >= len(frames) { return .Stack_Overflow }
			if cond.b {
				frames[sp] = Ref_Frame{start = node.then_start, len = node.then_len, pc = 0}
			} else {
				frames[sp] = Ref_Frame{start = node.else_start, len = node.else_len, pc = 0}
			}
			sp += 1
		case .Op:
			#partial switch node.op {
			case .Pop:
				if len(stack) < 1 { return .Stack_Underflow }
				pop(&stack)
			case .Dup:
				if len(stack) < 1 { return .Stack_Underflow }
				if len(stack) >= stack_cap { return .Stack_Overflow }
				append(&stack, stack[len(stack) - 1])
			case .Exch:
				if len(stack) < 2 { return .Stack_Underflow }
				n := len(stack)
				stack[n - 1], stack[n - 2] = stack[n - 2], stack[n - 1]
			case .Copy:
				if len(stack) < 1 { return .Stack_Underflow }
				cnt_val := stack[len(stack) - 1]
				pop(&stack)
				if cnt_val.kind != .Int { return .Type_Mismatch }
				cnt := int(cnt_val.i)
				if cnt < 0 { return .Range_Check_Error }
				if cnt > len(stack) { return .Stack_Underflow }
				if len(stack) + cnt > stack_cap { return .Stack_Overflow }
				base := len(stack) - cnt
				for k in 0 ..< cnt {
					append(&stack, stack[base + k])
				}
			case .Index:
				if len(stack) < 1 { return .Stack_Underflow }
				idx_val := stack[len(stack) - 1]
				pop(&stack)
				if idx_val.kind != .Int { return .Type_Mismatch }
				idx := int(idx_val.i)
				if idx < 0 { return .Range_Check_Error }
				if idx >= len(stack) { return .Stack_Underflow }
				if len(stack) >= stack_cap { return .Stack_Overflow }
				append(&stack, stack[len(stack) - 1 - idx])
			case .Roll:
				if len(stack) < 2 { return .Stack_Underflow }
				j_val := stack[len(stack) - 1]
				n_val := stack[len(stack) - 2]
				pop(&stack)
				pop(&stack)
				if j_val.kind != .Int || n_val.kind != .Int { return .Type_Mismatch }
				cnt := int(n_val.i)
				if cnt < 0 { return .Range_Check_Error }
				if cnt > len(stack) { return .Stack_Underflow }
				if cnt > 1 {
					j := i64(j_val.i)
					n64 := i64(cnt)
					shift := int(((j % n64) + n64) % n64)
					if shift != 0 {
						base := len(stack) - cnt
						stack_buf: [64]Value
						tmp_dyn: []Value
						tmp: []Value
						if cnt <= len(stack_buf) {
							tmp = stack_buf[:cnt]
						} else {
							tmp_dyn = make([]Value, cnt)
							tmp = tmp_dyn
						}
						defer if len(tmp_dyn) > 0 { delete(tmp_dyn) }
						for k in 0 ..< cnt {
							dst_k := (k + shift) % cnt
							tmp[dst_k] = stack[base + k]
						}
						for k in 0 ..< cnt {
							stack[base + k] = tmp[k]
						}
					}
				}
			case .Abs, .Neg, .Ceiling, .Floor, .Round, .Truncate, .Cvi, .Cvr,
			     .Sin, .Cos, .Sqrt, .Ln, .Log, .Not:
				if len(stack) < 1 { return .Stack_Underflow }
				a := stack[len(stack) - 1]
				res, err := ps_exec_unary_val(node.op, a)
				if err != .None { return err }
				stack[len(stack) - 1] = res
			case .Add, .Sub, .Mul, .Div, .Idiv, .Mod, .Atan, .Exp,
			     .And, .Or, .Xor, .Bitshift, .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
				if len(stack) < 2 { return .Stack_Underflow }
				b := stack[len(stack) - 1]
				a := stack[len(stack) - 2]
				res, err := ps_exec_binary_val(node.op, a, b)
				if err != .None { return err }
				pop(&stack)
				stack[len(stack) - 1] = res
			case .True, .False, .If, .Ifelse:
				// Handled as Ast_Node_Kind variants.
				unreachable()
			}
		}
	}

	if len(stack) != num_out {
		return .Stack_Underflow
	}
	for i in 0 ..< num_out {
		v := stack[i]
		if v.kind == .Bool {
			return .Type_Mismatch
		}
		out_f := val_as_f64(v)
		if !ps_is_finite(out_f) {
			return .Domain_Math_Error
		}
		if clamp_inputs {
			out_f = ps_clamp_f64(out_f, range[2*i], range[2*i + 1])
		}
		outputs[i] = out_f
	}
	return .None
}
