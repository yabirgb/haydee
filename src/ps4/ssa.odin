package haydee_ps4

import "core:math"
import "core:mem"

DEFAULT_COMPILE_LIMITS :: Compile_Limits{
	max_source_bytes = DEFAULT_MAX_SOURCE_BYTES,
	max_tokens       = DEFAULT_MAX_TOKENS,
	max_ast_nodes    = DEFAULT_MAX_AST_NODES,
	max_proc_depth   = DEFAULT_MAX_PROC_DEPTH,
	max_stack_depth  = DEFAULT_MAX_STACK_DEPTH,
	max_channels     = DEFAULT_MAX_CHANNELS,
}

DEFAULT_COMPILE_OPTIONS :: Compile_Options{
	limits       = DEFAULT_COMPILE_LIMITS,
	optimize     = true,
	clamp_inputs = true,
	enable_jit   = true,
}

@(private)
Compile_Slot :: struct {
	reg:        Reg_ID,
	types:      Static_Type_Set,
	has_const:  bool,
	const_val:  Value,
	has_range:  bool,
	min_val:    f64,
	max_val:    f64,
	is_int_val: bool,
}

@(private)
Block_Builder :: struct {
	instrs: [dynamic]SSA_Instr,
}

@(private)
Lower_Ctx :: struct {
	prog:           ^Ast_Program,
	limits:         Compile_Limits,
	blocks:         [dynamic]Block_Builder,
	merges:         [dynamic]SSA_Merge,
	extra_regs:     [dynamic]Reg_ID,
	next_reg:       Reg_ID,
	max_block_depth: int,
	allocator:      mem.Allocator,
}

@(private)
slot_from_const :: proc(ctx: ^Lower_Ctx, block_id: u32, val: Value, emit: bool) -> Compile_Slot {
	reg: Reg_ID = INVALID_REG
	switch val.kind {
	case .Int:
		if emit {
			reg = emit_instr_raw(ctx, block_id, SSA_Instr{
				op       = .Const_Int,
				res_type = TYPE_SET_INT,
				a        = INVALID_REG,
				b        = INVALID_REG,
				c        = INVALID_REG,
				imm_i32  = val.i,
			})
		}
		return Compile_Slot{
			reg        = reg,
			types      = TYPE_SET_INT,
			has_const  = true,
			const_val  = val,
			has_range  = true,
			min_val    = f64(val.i),
			max_val    = f64(val.i),
			is_int_val = true,
		}
	case .Real:
		if emit {
			reg = emit_instr_raw(ctx, block_id, SSA_Instr{
				op       = .Const_Real,
				res_type = TYPE_SET_REAL,
				a        = INVALID_REG,
				b        = INVALID_REG,
				c        = INVALID_REG,
				imm_f64  = val.r,
			})
		}
		return Compile_Slot{
			reg        = reg,
			types      = TYPE_SET_REAL,
			has_const  = true,
			const_val  = val,
			has_range  = ps_is_finite(val.r),
			min_val    = val.r,
			max_val    = val.r,
			is_int_val = ps_is_finite(val.r) && math.trunc(val.r) == val.r,
		}
	case .Bool:
		if emit {
			reg = emit_instr_raw(ctx, block_id, SSA_Instr{
				op       = .Const_Bool,
				res_type = TYPE_SET_BOOL,
				a        = INVALID_REG,
				b        = INVALID_REG,
				c        = INVALID_REG,
				imm_bool = val.b,
			})
		}
		return Compile_Slot{
			reg       = reg,
			types     = TYPE_SET_BOOL,
			has_const = true,
			const_val = val,
		}
	}
	return {}
}

@(private)
emit_instr_raw :: proc(ctx: ^Lower_Ctx, block_id: u32, instr: SSA_Instr) -> Reg_ID {
	ins := instr
	reg := ctx.next_reg
	ctx.next_reg += 1
	ins.dst = reg
	append(&ctx.blocks[block_id].instrs, ins)
	return reg
}

@(private)
eval_err_to_compile_err :: proc(err: Eval_Error) -> Compile_Error {
	switch err {
	case .Division_By_Zero:   return .Division_By_Zero
	case .Domain_Math_Error:  return .Domain_Math_Error
	case .Range_Check_Error:  return .Range_Check_Error
	case .Type_Mismatch:      return .Type_Mismatch
	case .Stack_Underflow:    return .Stack_Underflow
	case .Stack_Overflow:     return .Stack_Overflow
	case .None, .Invalid_Function, .Invalid_Arg_Count, .Non_Finite_Input, .Step_Limit_Exceeded:
		return .Invalid_Operand
	}
	return .Invalid_Operand
}

@(private)
ensure_f64_reg :: proc(ctx: ^Lower_Ctx, block_id: u32, slot: Compile_Slot, emit: bool) -> Reg_ID {
	if !emit { return INVALID_REG }
	if slot.types == TYPE_SET_REAL {
		return slot.reg
	}
	if slot.types == TYPE_SET_INT {
		return emit_instr_raw(ctx, block_id, SSA_Instr{
			op       = .Cvr_Int,
			res_type = TYPE_SET_REAL,
			a        = slot.reg,
			b        = INVALID_REG,
			c        = INVALID_REG,
		})
	}
	return emit_instr_raw(ctx, block_id, SSA_Instr{
		op       = .Dyn_Cvr,
		flags    = SSA_FLAG_CAN_TRAP,
		res_type = TYPE_SET_REAL,
		a        = slot.reg,
		b        = INVALID_REG,
		c        = INVALID_REG,
	})
}

@(private)
lower_unary :: proc(
	ctx: ^Lower_Ctx,
	block_id: u32,
	op: Operator,
	a: Compile_Slot,
	in_cond: bool,
	emit: bool,
) -> (res: Compile_Slot, err: Compile_Error) {
	// Static type check
	if op == .Not {
		if (a.types & Static_Type_Set{.Int, .Bool}) == {} {
			return {}, .Type_Mismatch
		}
	} else {
		if (a.types & TYPE_SET_NUMERIC) == {} {
			return {}, .Type_Mismatch
		}
	}

	// Constant folding
	if a.has_const {
		val, eval_err := ps_exec_unary_val(op, a.const_val)
		if eval_err != .None {
			if !in_cond {
				return {}, eval_err_to_compile_err(eval_err)
			}
			if emit {
				r := emit_instr_raw(ctx, block_id, SSA_Instr{
					op    = .Trap,
					flags = SSA_FLAG_CAN_TRAP,
					a     = INVALID_REG,
					b     = INVALID_REG,
					c     = INVALID_REG,
					imm0  = u32(eval_err),
				})
				return Compile_Slot{reg = r, types = a.types}, .None
			}
			return Compile_Slot{reg = INVALID_REG, types = a.types}, .None
		}
		return slot_from_const(ctx, block_id, val, emit), .None
	}

	if !emit {
		// Still compute accurate result static types for validation!
		res.reg = INVALID_REG
		#partial switch op {
		case .Abs, .Neg:
			if a.types == TYPE_SET_INT && a.has_range && a.min_val > MIN_I32_F64 {
				res.types = TYPE_SET_INT
			} else if a.types == TYPE_SET_INT {
				res.types = TYPE_SET_NUMERIC
			} else {
				res.types = a.types & TYPE_SET_NUMERIC
			}
		case .Ceiling, .Floor, .Round, .Truncate:
			res.types = a.types & TYPE_SET_NUMERIC
			res.is_int_val = true
		case .Cvi:
			res.types = TYPE_SET_INT
			res.is_int_val = true
		case .Cvr, .Sin, .Cos, .Sqrt, .Ln, .Log:
			res.types = TYPE_SET_REAL
		case .Not:
			res.types = a.types & Static_Type_Set{.Int, .Bool}
		}
		return res, .None
	}

	#partial switch op {
	case .Not:
		if a.types == TYPE_SET_INT {
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = .Not_I32, res_type = TYPE_SET_INT, a = a.reg, b = INVALID_REG, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true}, .None
		}
		if a.types == TYPE_SET_BOOL {
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = .Not_Bool, res_type = TYPE_SET_BOOL, a = a.reg, b = INVALID_REG, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None
		}
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = .Dyn_Not, flags = SSA_FLAG_CAN_TRAP, res_type = a.types & {.Int, .Bool}, a = a.reg, b = INVALID_REG, c = INVALID_REG})
		return Compile_Slot{reg = r, types = a.types & {.Int, .Bool}}, .None

	case .Cvi:
		if a.types == TYPE_SET_INT {
			return a, .None
		}
		if a.types == TYPE_SET_REAL {
			trap := !(a.has_range && a.min_val >= MIN_I32_F64 && a.max_val <= MAX_I32_F64)
			r := emit_instr_raw(ctx, block_id, SSA_Instr{
				op       = .Cvi_Real,
				flags    = trap ? SSA_FLAG_CAN_TRAP : 0,
				res_type = TYPE_SET_INT,
				a        = a.reg, b = INVALID_REG, c = INVALID_REG,
			})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true}
			if a.has_range && !trap {
				res_slot.has_range = true
				res_slot.min_val = math.trunc(a.min_val)
				res_slot.max_val = math.trunc(a.max_val)
			}
			return res_slot, .None
		}
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = .Dyn_Cvi, flags = SSA_FLAG_CAN_TRAP, res_type = TYPE_SET_INT, a = a.reg, b = INVALID_REG, c = INVALID_REG})
		return Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true}, .None

	case .Cvr:
		if a.types == TYPE_SET_REAL {
			return a, .None
		}
		r := ensure_f64_reg(ctx, block_id, a, emit)
		return Compile_Slot{
			reg        = r,
			types      = TYPE_SET_REAL,
			has_range  = a.has_range,
			min_val    = a.min_val,
			max_val    = a.max_val,
			is_int_val = a.is_int_val || (a.types == TYPE_SET_INT),
		}, .None

	case .Ceiling, .Floor, .Round, .Truncate:
		if a.types == TYPE_SET_INT {
			return a, .None
		}
		if a.types == TYPE_SET_REAL {
			if a.is_int_val {
				return a, .None
			}
			ssa_op: SSA_Op
			#partial switch op {
			case .Ceiling:  ssa_op = .Ceil_Real
			case .Floor:    ssa_op = .Floor_Real
			case .Round:    ssa_op = .Round_Real
			case .Truncate: ssa_op = .Trunc_Real
			}
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_REAL, a = a.reg, b = INVALID_REG, c = INVALID_REG})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_REAL, is_int_val = true}
			if a.has_range {
				v0, _ := ps_exec_unary_val(op, val_real(a.min_val))
				v1, _ := ps_exec_unary_val(op, val_real(a.max_val))
				res_slot.has_range = true
				res_slot.min_val = v0.r
				res_slot.max_val = v1.r
			}
			return res_slot, .None
		}
		ssa_op: SSA_Op
		#partial switch op {
		case .Ceiling:  ssa_op = .Dyn_Ceil
		case .Floor:    ssa_op = .Dyn_Floor
		case .Round:    ssa_op = .Dyn_Round
		case .Truncate: ssa_op = .Dyn_Trunc
		}
		r := emit_instr_raw(ctx, block_id, SSA_Instr{
			op       = ssa_op,
			flags    = (.Bool in a.types) ? SSA_FLAG_CAN_TRAP : 0,
			res_type = a.types & TYPE_SET_NUMERIC,
			a        = a.reg, b = INVALID_REG, c = INVALID_REG,
		})
		return Compile_Slot{reg = r, types = a.types & TYPE_SET_NUMERIC, is_int_val = true}, .None

	case .Neg, .Abs:
		if a.types == TYPE_SET_INT {
			safe := a.has_range && a.min_val > MIN_I32_F64
			if safe {
				ssa_op := op == .Neg ? SSA_Op.Neg_I32 : SSA_Op.Abs_I32
				r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_INT, a = a.reg, b = INVALID_REG, c = INVALID_REG})
				res_slot := Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true, has_range = true}
				if op == .Neg {
					res_slot.min_val = -a.max_val
					res_slot.max_val = -a.min_val
				} else {
					lo := a.min_val <= 0 && a.max_val >= 0 ? 0.0 : min(math.abs(a.min_val), math.abs(a.max_val))
					hi := max(math.abs(a.min_val), math.abs(a.max_val))
					res_slot.min_val = lo
					res_slot.max_val = hi
				}
				return res_slot, .None
			}
			ssa_op := op == .Neg ? SSA_Op.Neg_Int_Checked : SSA_Op.Abs_Int_Checked
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_NUMERIC, a = a.reg, b = INVALID_REG, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_NUMERIC, is_int_val = true}, .None
		}
		if a.types == TYPE_SET_REAL {
			ssa_op := op == .Neg ? SSA_Op.Neg_F64 : SSA_Op.Abs_F64
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_REAL, a = a.reg, b = INVALID_REG, c = INVALID_REG})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_REAL, is_int_val = a.is_int_val}
			if a.has_range {
				res_slot.has_range = true
				if op == .Neg {
					res_slot.min_val = -a.max_val
					res_slot.max_val = -a.min_val
				} else {
					res_slot.min_val = (a.min_val <= 0 && a.max_val >= 0) ? 0.0 : min(math.abs(a.min_val), math.abs(a.max_val))
					res_slot.max_val = max(math.abs(a.min_val), math.abs(a.max_val))
				}
			}
			return res_slot, .None
		}
		ssa_op := op == .Neg ? SSA_Op.Dyn_Neg : SSA_Op.Dyn_Abs
		r := emit_instr_raw(ctx, block_id, SSA_Instr{
			op       = ssa_op,
			flags    = (.Bool in a.types) ? SSA_FLAG_CAN_TRAP : 0,
			res_type = a.types & TYPE_SET_NUMERIC,
			a        = a.reg, b = INVALID_REG, c = INVALID_REG,
		})
		return Compile_Slot{reg = r, types = a.types & TYPE_SET_NUMERIC}, .None

	case .Sin, .Cos, .Sqrt, .Ln, .Log:
		if a.types <= TYPE_SET_NUMERIC {
			rf := ensure_f64_reg(ctx, block_id, a, emit)
			ssa_op: SSA_Op
			trap := true
			#partial switch op {
			case .Sin:  ssa_op = .Sin_F64; trap = !a.has_range
			case .Cos:  ssa_op = .Cos_F64; trap = !a.has_range
			case .Sqrt:
				ssa_op = .Sqrt_F64
				if a.has_range && a.min_val >= 0.0 { trap = false }
			case .Ln:
				ssa_op = .Ln_F64
				if a.has_range && a.min_val > 0.0 { trap = false }
			case .Log:
				ssa_op = .Log_F64
				if a.has_range && a.min_val > 0.0 { trap = false }
			}
			r := emit_instr_raw(ctx, block_id, SSA_Instr{
				op       = ssa_op,
				flags    = trap ? SSA_FLAG_CAN_TRAP : 0,
				res_type = TYPE_SET_REAL,
				a        = rf, b = INVALID_REG, c = INVALID_REG,
			})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_REAL}
			if op == .Sin || op == .Cos {
				res_slot.has_range = true
				res_slot.min_val = -1.0
				res_slot.max_val = 1.0
			} else if op == .Sqrt && a.has_range && a.min_val >= 0.0 {
				res_slot.has_range = true
				res_slot.min_val = math.sqrt(a.min_val)
				res_slot.max_val = math.sqrt(a.max_val)
			}
			return res_slot, .None
		}
		ssa_op: SSA_Op
		#partial switch op {
		case .Sin:  ssa_op = .Dyn_Sin
		case .Cos:  ssa_op = .Dyn_Cos
		case .Sqrt: ssa_op = .Dyn_Sqrt
		case .Ln:   ssa_op = .Dyn_Ln
		case .Log:  ssa_op = .Dyn_Log
		}
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, flags = SSA_FLAG_CAN_TRAP, res_type = TYPE_SET_REAL, a = a.reg, b = INVALID_REG, c = INVALID_REG})
		return Compile_Slot{reg = r, types = TYPE_SET_REAL}, .None
	}
	return {}, .Type_Mismatch
}

@(private)
lower_binary :: proc(
	ctx: ^Lower_Ctx,
	block_id: u32,
	op: Operator,
	a, b: Compile_Slot,
	in_cond: bool,
	emit: bool,
) -> (res: Compile_Slot, err: Compile_Error) {
	// Static type check
	#partial switch op {
	case .Idiv, .Mod, .Bitshift:
		if !(.Int in a.types) || !(.Int in b.types) {
			return {}, .Type_Mismatch
		}
	case .And, .Or, .Xor:
		if (a.types & b.types & Static_Type_Set{.Int, .Bool}) == {} {
			return {}, .Type_Mismatch
		}
	case .Eq, .Ne:
		// Any two values can be compared for equality/inequality.
	case:
		if (a.types & TYPE_SET_NUMERIC) == {} || (b.types & TYPE_SET_NUMERIC) == {} {
			return {}, .Type_Mismatch
		}
	}

	// Constant folding
	if a.has_const && b.has_const {
		val, eval_err := ps_exec_binary_val(op, a.const_val, b.const_val)
		if eval_err != .None {
			if !in_cond {
				return {}, eval_err_to_compile_err(eval_err)
			}
			if emit {
				r := emit_instr_raw(ctx, block_id, SSA_Instr{
					op    = .Trap,
					flags = SSA_FLAG_CAN_TRAP,
					a     = INVALID_REG, b = INVALID_REG, c = INVALID_REG,
					imm0  = u32(eval_err),
				})
				return Compile_Slot{reg = r, types = TYPE_SET_ALL}, .None
			}
			return Compile_Slot{reg = INVALID_REG, types = TYPE_SET_ALL}, .None
		}
		return slot_from_const(ctx, block_id, val, emit), .None
	}

	// Unconditional static trap checks when one operand is a forbidden constant (e.g. `x 0 div`, `x 0 idiv`, `x 0 mod`, `x 0.0 div`).
	if !in_cond && b.has_const && b.const_val.kind != .Bool {
		bv := val_as_f64(b.const_val)
		if (op == .Div || op == .Idiv || op == .Mod) && bv == 0.0 {
			return {}, .Division_By_Zero
		}
	}

	if !emit {
		res.reg = INVALID_REG
		#partial switch op {
		case .Idiv, .Mod, .Bitshift:
			res.types = TYPE_SET_INT
		case .And, .Or, .Xor:
			res.types = a.types & b.types & Static_Type_Set{.Int, .Bool}
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			res.types = TYPE_SET_BOOL
		case .Div, .Atan, .Exp:
			res.types = TYPE_SET_REAL
		case .Add, .Sub, .Mul:
			if a.types == TYPE_SET_INT && b.types == TYPE_SET_INT {
				res.types = TYPE_SET_NUMERIC
			} else if a.types <= TYPE_SET_NUMERIC && b.types <= TYPE_SET_NUMERIC && (a.types == TYPE_SET_REAL || b.types == TYPE_SET_REAL) {
				res.types = TYPE_SET_REAL
			} else {
				res.types = (a.types | b.types) & TYPE_SET_NUMERIC
			}
		}
		return res, .None
	}

	#partial switch op {
	case .Add, .Sub, .Mul:
		if a.types == TYPE_SET_INT && b.types == TYPE_SET_INT {
			// Check if interval proves result strictly within i32
			safe_i32 := false
			lo, hi: f64
			if a.has_range && b.has_range {
				#partial switch op {
				case .Add:
					lo = a.min_val + b.min_val
					hi = a.max_val + b.max_val
				case .Sub:
					lo = a.min_val - b.max_val
					hi = a.max_val - b.min_val
				case .Mul:
					p0 := a.min_val * b.min_val
					p1 := a.min_val * b.max_val
					p2 := a.max_val * b.min_val
					p3 := a.max_val * b.max_val
					lo = min(min(p0, p1), min(p2, p3))
					hi = max(max(p0, p1), max(p2, p3))
				}
				if lo >= MIN_I32_F64 && hi <= MAX_I32_F64 {
					safe_i32 = true
				}
			}
			if safe_i32 {
				ssa_op: SSA_Op = .Add_I32
				if op == .Sub { ssa_op = .Sub_I32 }
				if op == .Mul { ssa_op = .Mul_I32 }
				r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_INT, a = a.reg, b = b.reg, c = INVALID_REG})
				return Compile_Slot{reg = r, types = TYPE_SET_INT, has_range = true, min_val = lo, max_val = hi, is_int_val = true}, .None
			}
			ssa_op: SSA_Op = .Add_Int_Checked
			if op == .Sub { ssa_op = .Sub_Int_Checked }
			if op == .Mul { ssa_op = .Mul_Int_Checked }
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_NUMERIC, a = a.reg, b = b.reg, c = INVALID_REG})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_NUMERIC, is_int_val = true}
			if a.has_range && b.has_range {
				res_slot.has_range = true
				res_slot.min_val = lo
				res_slot.max_val = hi
			}
			return res_slot, .None
		}
		if a.types <= TYPE_SET_NUMERIC && b.types <= TYPE_SET_NUMERIC && (a.types == TYPE_SET_REAL || b.types == TYPE_SET_REAL) {
			ra := ensure_f64_reg(ctx, block_id, a, emit)
			rb := ensure_f64_reg(ctx, block_id, b, emit)
			ssa_op: SSA_Op = .Add_F64
			if op == .Sub { ssa_op = .Sub_F64 }
			if op == .Mul { ssa_op = .Mul_F64 }
			r := emit_instr_raw(ctx, block_id, SSA_Instr{
				op       = ssa_op,
				flags    = SSA_FLAG_CAN_TRAP, // f64 overflow to Inf
				res_type = TYPE_SET_REAL,
				a        = ra, b = rb, c = INVALID_REG,
			})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_REAL, is_int_val = a.is_int_val && b.is_int_val}
			if a.has_range && b.has_range {
				lo, hi: f64
				#partial switch op {
				case .Add: lo = a.min_val + b.min_val; hi = a.max_val + b.max_val
				case .Sub: lo = a.min_val - b.max_val; hi = a.max_val - b.min_val
				case .Mul:
					p0 := a.min_val * b.min_val; p1 := a.min_val * b.max_val
					p2 := a.max_val * b.min_val; p3 := a.max_val * b.max_val
					lo = min(min(p0, p1), min(p2, p3))
					hi = max(max(p0, p1), max(p2, p3))
				}
				if ps_is_finite(lo) && ps_is_finite(hi) {
					res_slot.has_range = true
					res_slot.min_val = lo
					res_slot.max_val = hi
				}
			}
			return res_slot, .None
		}
		ssa_op: SSA_Op = .Dyn_Add
		if op == .Sub { ssa_op = .Dyn_Sub }
		if op == .Mul { ssa_op = .Dyn_Mul }
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, flags = SSA_FLAG_CAN_TRAP, res_type = (a.types | b.types) & TYPE_SET_NUMERIC, a = a.reg, b = b.reg, c = INVALID_REG})
		return Compile_Slot{reg = r, types = (a.types | b.types) & TYPE_SET_NUMERIC}, .None

	case .Div, .Atan, .Exp:
		if a.types <= TYPE_SET_NUMERIC && b.types <= TYPE_SET_NUMERIC {
			ra := ensure_f64_reg(ctx, block_id, a, emit)
			rb := ensure_f64_reg(ctx, block_id, b, emit)
			ssa_op: SSA_Op = .Div_F64
			if op == .Atan { ssa_op = .Atan_F64 }
			if op == .Exp  { ssa_op = .Exp_F64 }
			trap := true
			if op == .Div && b.has_range && (b.min_val > 0.0 || b.max_val < 0.0) && a.has_range {
				// Still watch for f64 overflow if divisor tiny, unless |b| >= 1e-100
				if math.abs(b.min_val) > 1e-100 && math.abs(b.max_val) > 1e-100 {
					trap = false
				}
			}
			r := emit_instr_raw(ctx, block_id, SSA_Instr{
				op       = ssa_op,
				flags    = trap ? SSA_FLAG_CAN_TRAP : 0,
				res_type = TYPE_SET_REAL,
				a        = ra, b = rb, c = INVALID_REG,
			})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_REAL}
			if op == .Atan {
				res_slot.has_range = true
				res_slot.min_val = 0.0
				res_slot.max_val = 360.0
			}
			return res_slot, .None
		}
		ssa_op: SSA_Op = .Dyn_Div
		if op == .Atan { ssa_op = .Dyn_Atan }
		if op == .Exp  { ssa_op = .Dyn_Exp }
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, flags = SSA_FLAG_CAN_TRAP, res_type = TYPE_SET_REAL, a = a.reg, b = b.reg, c = INVALID_REG})
		return Compile_Slot{reg = r, types = TYPE_SET_REAL}, .None

	case .Idiv, .Mod:
		if a.types == TYPE_SET_INT && b.types == TYPE_SET_INT {
			// Strength reduction for non-negative integer `a` divided/modded by positive power of 2.
			if a.has_range && a.min_val >= 0.0 && b.has_const && b.const_val.i > 0 {
				bv := u32(b.const_val.i)
				if (bv & (bv - 1)) == 0 {
					if op == .Mod {
						mask := i32(bv - 1)
						mask_slot := slot_from_const(ctx, block_id, val_int(mask), emit)
						r := emit_instr_raw(ctx, block_id, SSA_Instr{
							op       = .And_I32,
							res_type = TYPE_SET_INT,
							a        = a.reg, b = mask_slot.reg, c = INVALID_REG,
						})
						hi := min(a.max_val, f64(mask))
						return Compile_Slot{reg = r, types = TYPE_SET_INT, has_range = true, min_val = 0.0, max_val = hi, is_int_val = true}, .None
					} else {
						shift_k: i32 = 0
						for (bv >> u32(shift_k)) > 1 {
							shift_k += 1
						}
						if shift_k == 0 {
							return a, .None
						}
						sh_slot := slot_from_const(ctx, block_id, val_int(-shift_k), emit)
						r := emit_instr_raw(ctx, block_id, SSA_Instr{
							op       = .Bitshift_I32,
							res_type = TYPE_SET_INT,
							a        = a.reg, b = sh_slot.reg, c = INVALID_REG,
						})
						lo := math.trunc(a.min_val / f64(bv))
						hi := math.trunc(a.max_val / f64(bv))
						return Compile_Slot{reg = r, types = TYPE_SET_INT, has_range = true, min_val = lo, max_val = hi, is_int_val = true}, .None
					}
				}
			}
			ssa_op := op == .Idiv ? SSA_Op.Idiv_I32 : SSA_Op.Mod_I32
			trap := !(b.has_range && (b.min_val > 0.0 || b.max_val < 0.0))
			if op == .Idiv && b.has_const && b.const_val.i == -1 {
				trap = !(a.has_range && a.min_val > MIN_I32_F64)
			}
			r := emit_instr_raw(ctx, block_id, SSA_Instr{
				op       = ssa_op,
				flags    = trap ? SSA_FLAG_CAN_TRAP : 0,
				res_type = TYPE_SET_INT,
				a        = a.reg, b = b.reg, c = INVALID_REG,
			})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true}
			if op == .Mod && b.has_range && b.min_val > 0.0 && b.min_val == b.max_val {
				m := b.min_val
				res_slot.has_range = true
				if a.has_range && a.min_val >= 0.0 {
					res_slot.min_val = 0.0
					res_slot.max_val = m - 1.0
				} else {
					res_slot.min_val = -(m - 1.0)
					res_slot.max_val = m - 1.0
				}
			}
			return res_slot, .None
		}
		ssa_op := op == .Idiv ? SSA_Op.Dyn_Idiv : SSA_Op.Dyn_Mod
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, flags = SSA_FLAG_CAN_TRAP, res_type = TYPE_SET_INT, a = a.reg, b = b.reg, c = INVALID_REG})
		return Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true}, .None

	case .Bitshift:
		if a.types == TYPE_SET_INT && b.types == TYPE_SET_INT {
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = .Bitshift_I32, res_type = TYPE_SET_INT, a = a.reg, b = b.reg, c = INVALID_REG})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true}
			if b.has_const && b.const_val.i < 0 {
				if b.const_val.i <= -32 {
					return slot_from_const(ctx, block_id, val_int(0), emit), .None
				}
				bits := u32(32 + b.const_val.i)
				res_slot.has_range = true
				res_slot.min_val = 0.0
				res_slot.max_val = f64((u32(1) << bits) - 1)
			}
			return res_slot, .None
		}
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = .Dyn_Bitshift, flags = SSA_FLAG_CAN_TRAP, res_type = TYPE_SET_INT, a = a.reg, b = b.reg, c = INVALID_REG})
		return Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true}, .None

	case .And, .Or, .Xor:
		if a.types == TYPE_SET_INT && b.types == TYPE_SET_INT {
			ssa_op: SSA_Op = .And_I32
			if op == .Or  { ssa_op = .Or_I32 }
			if op == .Xor { ssa_op = .Xor_I32 }
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_INT, a = a.reg, b = b.reg, c = INVALID_REG})
			res_slot := Compile_Slot{reg = r, types = TYPE_SET_INT, is_int_val = true}
			if op == .And {
				if b.has_const && b.const_val.i >= 0 {
					res_slot.has_range = true
					res_slot.min_val = 0.0
					res_slot.max_val = f64(b.const_val.i)
				} else if a.has_const && a.const_val.i >= 0 {
					res_slot.has_range = true
					res_slot.min_val = 0.0
					res_slot.max_val = f64(a.const_val.i)
				}
			} else if a.has_range && b.has_range && a.min_val >= 0.0 && b.min_val >= 0.0 {
				// Non-negative `or` / `xor` stays non-negative and bounded by next power-of-two minus 1.
				mx := u32(max(a.max_val, b.max_val))
				mask: u32 = 0
				for (u32(1) << 31) > 0 {
					m := mx
					m |= m >> 1
					m |= m >> 2
					m |= m >> 4
					m |= m >> 8
					m |= m >> 16
					mask = m
					break
				}
				if mask <= u32(max(i32)) {
					res_slot.has_range = true
					res_slot.min_val = 0.0
					res_slot.max_val = f64(mask)
				}
			}
			return res_slot, .None
		}
		if a.types == TYPE_SET_BOOL && b.types == TYPE_SET_BOOL {
			ssa_op: SSA_Op = .And_Bool
			if op == .Or  { ssa_op = .Or_Bool }
			if op == .Xor { ssa_op = .Xor_Bool }
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_BOOL, a = a.reg, b = b.reg, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None
		}
		ssa_op: SSA_Op = .Dyn_And
		if op == .Or  { ssa_op = .Dyn_Or }
		if op == .Xor { ssa_op = .Dyn_Xor }
		rt := a.types & b.types & Static_Type_Set{.Int, .Bool}
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, flags = SSA_FLAG_CAN_TRAP, res_type = rt, a = a.reg, b = b.reg, c = INVALID_REG})
		return Compile_Slot{reg = r, types = rt}, .None

	case .Eq, .Ne:
		if a.types == TYPE_SET_BOOL && b.types == TYPE_SET_BOOL {
			ssa_op := op == .Eq ? SSA_Op.Eq_Bool : SSA_Op.Ne_Bool
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_BOOL, a = a.reg, b = b.reg, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None
		}
		if (a.types == TYPE_SET_BOOL && (b.types & TYPE_SET_BOOL) == {}) ||
		   (b.types == TYPE_SET_BOOL && (a.types & TYPE_SET_BOOL) == {}) {
			return slot_from_const(ctx, block_id, val_bool(op == .Ne), emit), .None
		}
		if a.types == TYPE_SET_INT && b.types == TYPE_SET_INT {
			ssa_op := op == .Eq ? SSA_Op.Eq_I32 : SSA_Op.Ne_I32
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_BOOL, a = a.reg, b = b.reg, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None
		}
		if a.types <= TYPE_SET_NUMERIC && b.types <= TYPE_SET_NUMERIC {
			ra := ensure_f64_reg(ctx, block_id, a, emit)
			rb := ensure_f64_reg(ctx, block_id, b, emit)
			ssa_op := op == .Eq ? SSA_Op.Eq_F64 : SSA_Op.Ne_F64
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_BOOL, a = ra, b = rb, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None
		}
		ssa_op := op == .Eq ? SSA_Op.Dyn_Eq : SSA_Op.Dyn_Ne
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_BOOL, a = a.reg, b = b.reg, c = INVALID_REG})
		return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None

	case .Lt, .Le, .Gt, .Ge:
		if a.types == TYPE_SET_INT && b.types == TYPE_SET_INT {
			ssa_op: SSA_Op = .Lt_I32
			#partial switch op {
			case .Lt: ssa_op = .Lt_I32
			case .Le: ssa_op = .Le_I32
			case .Gt: ssa_op = .Gt_I32
			case .Ge: ssa_op = .Ge_I32
			}
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_BOOL, a = a.reg, b = b.reg, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None
		}
		if a.types <= TYPE_SET_NUMERIC && b.types <= TYPE_SET_NUMERIC {
			ra := ensure_f64_reg(ctx, block_id, a, emit)
			rb := ensure_f64_reg(ctx, block_id, b, emit)
			ssa_op: SSA_Op = .Lt_F64
			#partial switch op {
			case .Lt: ssa_op = .Lt_F64
			case .Le: ssa_op = .Le_F64
			case .Gt: ssa_op = .Gt_F64
			case .Ge: ssa_op = .Ge_F64
			}
			r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, res_type = TYPE_SET_BOOL, a = ra, b = rb, c = INVALID_REG})
			return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None
		}
		ssa_op: SSA_Op = .Dyn_Lt
		#partial switch op {
		case .Lt: ssa_op = .Dyn_Lt
		case .Le: ssa_op = .Dyn_Le
		case .Gt: ssa_op = .Dyn_Gt
		case .Ge: ssa_op = .Dyn_Ge
		}
		r := emit_instr_raw(ctx, block_id, SSA_Instr{op = ssa_op, flags = SSA_FLAG_CAN_TRAP, res_type = TYPE_SET_BOOL, a = a.reg, b = b.reg, c = INVALID_REG})
		return Compile_Slot{reg = r, types = TYPE_SET_BOOL}, .None
	}

	return {}, .Type_Mismatch
}

@(private)
join_slots :: proc(ctx: ^Lower_Ctx, a, b: Compile_Slot) -> (merged: Compile_Slot, need_merge: bool) {
	if a.reg == b.reg && a.reg != INVALID_REG {
		return a, false
	}
	const_eq := false
	if a.has_const && b.has_const && a.const_val.kind == b.const_val.kind {
		switch a.const_val.kind {
		case .Int:  const_eq = a.const_val.i == b.const_val.i
		case .Real: const_eq = transmute(u64)a.const_val.r == transmute(u64)b.const_val.r
		case .Bool: const_eq = a.const_val.b == b.const_val.b
		}
	}
	dst := ctx.next_reg
	ctx.next_reg += 1
	joined_types := a.types | b.types
	res := Compile_Slot{
		reg        = dst,
		types      = joined_types,
		has_const  = const_eq,
		const_val  = const_eq ? a.const_val : Value{},
		is_int_val = a.is_int_val && b.is_int_val,
	}
	if a.has_range && b.has_range && joined_types <= TYPE_SET_NUMERIC {
		res.has_range = true
		res.min_val = min(a.min_val, b.min_val)
		res.max_val = max(a.max_val, b.max_val)
	}
	return res, true
}

@(private)
lower_block :: proc(
	ctx: ^Lower_Ctx,
	block_id: u32,
	ast_start, ast_len: u32,
	init_stack: []Compile_Slot,
	in_cond: bool,
	emit: bool,
	depth: int,
) -> (out_stack: [dynamic]Compile_Slot, err: Compile_Error) {
	if depth > ctx.max_block_depth {
		ctx.max_block_depth = depth
	}
	stack := make([dynamic]Compile_Slot, len(init_stack), max(len(init_stack) + 16, 32), ctx.allocator)
	copy(stack[:], init_stack)
	defer if err != .None {
		delete(stack)
	}

	max_stack := ctx.limits.max_stack_depth

	for idx in 0 ..< ast_len {
		node := ctx.prog.nodes[ast_start + idx]
		switch node.kind {
		case .Int_Lit:
			if len(stack) >= max_stack { return {}, .Stack_Overflow }
			append(&stack, slot_from_const(ctx, block_id, val_int(node.i), emit))
		case .Real_Lit:
			if len(stack) >= max_stack { return {}, .Stack_Overflow }
			append(&stack, slot_from_const(ctx, block_id, val_real(node.r), emit))
		case .Bool_Lit:
			if len(stack) >= max_stack { return {}, .Stack_Overflow }
			append(&stack, slot_from_const(ctx, block_id, val_bool(node.b), emit))
		case .If, .Ifelse:
			if len(stack) < 1 { return {}, .Stack_Underflow }
			cond_slot := stack[len(stack) - 1]
			pop(&stack)
			if !(.Bool in cond_slot.types) {
				return {}, .Type_Mismatch
			}

			// Constant condition branch pruning (after validating untaken branch!)
			if cond_slot.has_const && cond_slot.const_val.kind == .Bool {
				taken := cond_slot.const_val.b
				if node.kind == .If {
					if taken {
						// Validate taken branch depth delta == 0 by checking against pre-stack length,
						// AND emit inline directly into current block!
						pre_len := len(stack)
						// First check branch stack delta via emitted inline lower (actually inline emits into block_id; if delta != 0, error!)
						taken_stack, berr := lower_block(ctx, block_id, node.then_start, node.then_len, stack[:], in_cond, emit, depth + 1)
						if berr != .None { return {}, berr }
						if len(taken_stack) != pre_len {
							delete(taken_stack)
							return {}, .Branch_Stack_Mismatch
						}
						delete(stack)
						stack = taken_stack
					} else {
						// Validate dead branch (emit = false, in_cond = true)
						pre_len := len(stack)
						dead_stack, berr := lower_block(ctx, block_id, node.then_start, node.then_len, stack[:], true, false, depth + 1)
						if berr != .None { return {}, berr }
						if len(dead_stack) != pre_len {
							delete(dead_stack)
							return {}, .Branch_Stack_Mismatch
						}
						delete(dead_stack)
					}
				} else { // .Ifelse with constant bool
					if taken {
						dead_stack, d_err := lower_block(ctx, block_id, node.else_start, node.else_len, stack[:], true, false, depth + 1)
						if d_err != .None { return {}, d_err }
						taken_stack, t_err := lower_block(ctx, block_id, node.then_start, node.then_len, stack[:], in_cond, emit, depth + 1)
						if t_err != .None { delete(dead_stack); return {}, t_err }
						if len(taken_stack) != len(dead_stack) {
							delete(dead_stack)
							delete(taken_stack)
							return {}, .Branch_Stack_Mismatch
						}
						delete(dead_stack)
						delete(stack)
						stack = taken_stack
					} else {
						dead_stack, d_err := lower_block(ctx, block_id, node.then_start, node.then_len, stack[:], true, false, depth + 1)
						if d_err != .None { return {}, d_err }
						taken_stack, t_err := lower_block(ctx, block_id, node.else_start, node.else_len, stack[:], in_cond, emit, depth + 1)
						if t_err != .None { delete(dead_stack); return {}, t_err }
						if len(taken_stack) != len(dead_stack) {
							delete(dead_stack)
							delete(taken_stack)
							return {}, .Branch_Stack_Mismatch
						}
						delete(dead_stack)
						delete(stack)
						stack = taken_stack
					}
				}
				continue
			}

			// Non-constant condition
			then_blk_id: u32 = INVALID_REG
			else_blk_id: u32 = INVALID_REG
			if emit {
				then_blk_id = u32(len(ctx.blocks))
				append(&ctx.blocks, Block_Builder{instrs = make([dynamic]SSA_Instr, 0, 8, ctx.allocator)})
				if node.kind == .Ifelse {
					else_blk_id = u32(len(ctx.blocks))
					append(&ctx.blocks, Block_Builder{instrs = make([dynamic]SSA_Instr, 0, 8, ctx.allocator)})
				}
			}

			cond_reg := cond_slot.reg
			if emit && cond_slot.types != TYPE_SET_BOOL {
				cond_reg = emit_instr_raw(ctx, block_id, SSA_Instr{
					op       = .Dyn_Check_Bool,
					flags    = SSA_FLAG_CAN_TRAP,
					res_type = TYPE_SET_BOOL,
					a        = cond_slot.reg, b = INVALID_REG, c = INVALID_REG,
				})
			}

			then_stack, t_err := lower_block(ctx, then_blk_id, node.then_start, node.then_len, stack[:], true, emit, depth + 1)
			if t_err != .None { return {}, t_err }

			else_stack: [dynamic]Compile_Slot
			if node.kind == .Ifelse {
				e_stack, e_err := lower_block(ctx, else_blk_id, node.else_start, node.else_len, stack[:], true, emit, depth + 1)
				if e_err != .None {
					delete(then_stack)
					return {}, e_err
				}
				else_stack = e_stack
			} else {
				else_stack = make([dynamic]Compile_Slot, len(stack), len(stack), ctx.allocator)
				copy(else_stack[:], stack[:])
			}

			if len(then_stack) != len(else_stack) {
				delete(then_stack)
				delete(else_stack)
				return {}, .Branch_Stack_Mismatch
			}

			merge_start := u32(len(ctx.merges))
			merge_count: u32 = 0
			new_stack := make([dynamic]Compile_Slot, len(then_stack), max(len(then_stack) + 8, 16), ctx.allocator)
			for k in 0 ..< len(then_stack) {
				if emit {
					joined, need := join_slots(ctx, then_stack[k], else_stack[k])
					new_stack[k] = joined
					if need {
						append(&ctx.merges, SSA_Merge{
							dst      = joined.reg,
							then_reg = then_stack[k].reg,
							else_reg = else_stack[k].reg,
							types    = joined.types,
						})
						merge_count += 1
					}
				} else {
					joined_types := then_stack[k].types | else_stack[k].types
					new_stack[k] = Compile_Slot{reg = INVALID_REG, types = joined_types}
				}
			}

			if emit {
				// Emit If_Block instruction (even if merges == 0, branches might have Traps!)
				append(&ctx.blocks[block_id].instrs, SSA_Instr{
					op          = .If_Block,
					flags       = SSA_FLAG_CAN_TRAP, // conservative until opt inspects blocks
					dst         = INVALID_REG,
					a           = cond_reg,
					b           = INVALID_REG,
					c           = INVALID_REG,
					imm0        = then_blk_id,
					imm1        = else_blk_id,
					extra_start = merge_start,
					extra_len   = merge_count,
				})
			}

			delete(then_stack)
			delete(else_stack)
			delete(stack)
			stack = new_stack

		case .Op:
			#partial switch node.op {
			case .Pop:
				if len(stack) < 1 { return {}, .Stack_Underflow }
				pop(&stack)
			case .Dup:
				if len(stack) < 1 { return {}, .Stack_Underflow }
				if len(stack) >= max_stack { return {}, .Stack_Overflow }
				append(&stack, stack[len(stack) - 1])
			case .Exch:
				if len(stack) < 2 { return {}, .Stack_Underflow }
				n := len(stack)
				stack[n - 1], stack[n - 2] = stack[n - 2], stack[n - 1]
			case .Copy:
				if len(stack) < 1 { return {}, .Stack_Underflow }
				cnt_slot := stack[len(stack) - 1]
				pop(&stack)
				if !(.Int in cnt_slot.types) { return {}, .Type_Mismatch }
				if !cnt_slot.has_const || cnt_slot.const_val.kind != .Int {
					return {}, .Dynamic_Copy_Unsupported
				}
				cnt := int(cnt_slot.const_val.i)
				if cnt < 0 {
					if !in_cond { return {}, .Range_Check_Error }
					if emit {
						emit_instr_raw(ctx, block_id, SSA_Instr{op = .Trap, flags = SSA_FLAG_CAN_TRAP, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm0 = u32(Eval_Error.Range_Check_Error)})
					}
					continue
				}
				if cnt > len(stack) { return {}, .Stack_Underflow }
				if len(stack) + cnt > max_stack { return {}, .Stack_Overflow }
				base := len(stack) - cnt
				for k in 0 ..< cnt {
					append(&stack, stack[base + k])
				}
			case .Index:
				if len(stack) < 1 { return {}, .Stack_Underflow }
				idx_slot := stack[len(stack) - 1]
				pop(&stack)
				if !(.Int in idx_slot.types) { return {}, .Type_Mismatch }
				if idx_slot.has_const && idx_slot.const_val.kind == .Int {
					idx_i := int(idx_slot.const_val.i)
					if idx_i < 0 {
						if !in_cond { return {}, .Range_Check_Error }
						if emit {
							r := emit_instr_raw(ctx, block_id, SSA_Instr{op = .Trap, flags = SSA_FLAG_CAN_TRAP, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm0 = u32(Eval_Error.Range_Check_Error)})
							append(&stack, Compile_Slot{reg = r, types = TYPE_SET_ALL})
						} else {
							append(&stack, Compile_Slot{reg = INVALID_REG, types = TYPE_SET_ALL})
						}
						continue
					}
					if idx_i >= len(stack) {
						return {}, .Stack_Underflow
					}
					append(&stack, stack[len(stack) - 1 - idx_i])
				} else {
					// Dynamic index over current stack slots
					if len(stack) < 1 { return {}, .Stack_Underflow }
					union_types: Static_Type_Set
					for s in stack {
						union_types |= s.types
					}
					if !emit {
						append(&stack, Compile_Slot{reg = INVALID_REG, types = union_types})
					} else {
						extra_start := u32(len(ctx.extra_regs))
						for s in stack {
							append(&ctx.extra_regs, s.reg)
						}
						r := emit_instr_raw(ctx, block_id, SSA_Instr{
							op          = .Dyn_Index,
							flags       = SSA_FLAG_CAN_TRAP,
							res_type    = union_types,
							a           = idx_slot.reg,
							b           = INVALID_REG,
							c           = INVALID_REG,
							extra_start = extra_start,
							extra_len   = u32(len(stack)),
						})
						append(&stack, Compile_Slot{reg = r, types = union_types})
					}
				}
			case .Roll:
				if len(stack) < 2 { return {}, .Stack_Underflow }
				j_slot := stack[len(stack) - 1]
				n_slot := stack[len(stack) - 2]
				pop(&stack)
				pop(&stack)
				if !(.Int in j_slot.types) || !(.Int in n_slot.types) {
					return {}, .Type_Mismatch
				}
				if n_slot.has_const && n_slot.const_val.kind == .Int &&
				   j_slot.has_const && j_slot.const_val.kind == .Int {
					cnt := int(n_slot.const_val.i)
					if cnt < 0 {
						if !in_cond { return {}, .Range_Check_Error }
						if emit {
							emit_instr_raw(ctx, block_id, SSA_Instr{op = .Trap, flags = SSA_FLAG_CAN_TRAP, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm0 = u32(Eval_Error.Range_Check_Error)})
						}
						continue
					}
					if cnt > len(stack) { return {}, .Stack_Underflow }
					if cnt > 1 {
						j64 := i64(j_slot.const_val.i)
						n64 := i64(cnt)
						shift := int(((j64 % n64) + n64) % n64)
						if shift != 0 {
							base := len(stack) - cnt
							buf: [64]Compile_Slot
							tmp_dyn: []Compile_Slot
							tmp: []Compile_Slot
							if cnt <= len(buf) {
								tmp = buf[:cnt]
							} else {
								tmp_dyn = make([]Compile_Slot, cnt, ctx.allocator)
								tmp = tmp_dyn
							}
							for k in 0 ..< cnt {
								tmp[(k + shift) % cnt] = stack[base + k]
							}
							for k in 0 ..< cnt {
								stack[base + k] = tmp[k]
							}
							if len(tmp_dyn) > 0 { delete(tmp_dyn) }
						}
					}
				} else {
					// Dynamic roll (rare): capture current stack regs & produce updated slots
					if n_slot.has_const && n_slot.const_val.kind == .Int {
						cnt := int(n_slot.const_val.i)
						if cnt < 0 { return {}, .Range_Check_Error }
						if cnt > len(stack) { return {}, .Stack_Underflow }
					}
					if len(stack) > 0 {
						union_types: Static_Type_Set
						for s in stack { union_types |= s.types }
						if !emit {
							for k in 0 ..< len(stack) {
								stack[k] = Compile_Slot{reg = INVALID_REG, types = union_types}
							}
						} else {
							extra_start := u32(len(ctx.extra_regs))
							for s in stack { append(&ctx.extra_regs, s.reg) }
							merge_start := u32(len(ctx.merges))
							for k in 0 ..< len(stack) {
								dst := ctx.next_reg
								ctx.next_reg += 1
								append(&ctx.merges, SSA_Merge{dst = dst, types = union_types})
								stack[k] = Compile_Slot{reg = dst, types = union_types}
							}
							append(&ctx.blocks[block_id].instrs, SSA_Instr{
								op          = .Dyn_Roll,
								flags       = SSA_FLAG_CAN_TRAP,
								dst         = INVALID_REG,
								a           = n_slot.reg,
								b           = j_slot.reg,
								c           = INVALID_REG,
								extra_start = extra_start,
								extra_len   = u32(len(stack)),
								imm0        = merge_start,
							})
						}
					}
				}

			case .Abs, .Neg, .Ceiling, .Floor, .Round, .Truncate, .Cvi, .Cvr,
			     .Sin, .Cos, .Sqrt, .Ln, .Log, .Not:
				if len(stack) < 1 { return {}, .Stack_Underflow }
				a := stack[len(stack) - 1]
				r_slot, u_err := lower_unary(ctx, block_id, node.op, a, in_cond, emit)
				if u_err != .None { return {}, u_err }
				stack[len(stack) - 1] = r_slot

			case .Add, .Sub, .Mul, .Div, .Idiv, .Mod, .Atan, .Exp,
			     .And, .Or, .Xor, .Bitshift, .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
				if len(stack) < 2 { return {}, .Stack_Underflow }
				b := stack[len(stack) - 1]
				a := stack[len(stack) - 2]
				r_slot, b_err := lower_binary(ctx, block_id, node.op, a, b, in_cond, emit)
				if b_err != .None { return {}, b_err }
				pop(&stack)
				stack[len(stack) - 1] = r_slot

			case .True, .False, .If, .Ifelse:
				unreachable()
			}
		}
	}

	return stack, .None
}

// Compile an ISO 32000-1 Type 4 PostScript function into optimized SSA IR.
compile :: proc(
	source: []u8,
	domain: []f64,
	range: []f64,
	opts: Compile_Options = DEFAULT_COMPILE_OPTIONS,
	allocator := context.allocator,
) -> (fn: Compiled_Function, err: Compile_Error) {
	limits := opts.limits
	if limits.max_source_bytes <= 0 { limits.max_source_bytes = DEFAULT_MAX_SOURCE_BYTES }
	if limits.max_tokens <= 0       { limits.max_tokens       = DEFAULT_MAX_TOKENS }
	if limits.max_ast_nodes <= 0    { limits.max_ast_nodes    = DEFAULT_MAX_AST_NODES }
	if limits.max_proc_depth <= 0   { limits.max_proc_depth   = DEFAULT_MAX_PROC_DEPTH }
	if limits.max_stack_depth <= 0  { limits.max_stack_depth  = DEFAULT_MAX_STACK_DEPTH }
	if limits.max_channels <= 0     { limits.max_channels     = DEFAULT_MAX_CHANNELS }

	num_in, num_out, dr_err := validate_domain_range(domain, range, limits)
	if dr_err != .None {
		return {}, dr_err
	}
	if num_in > limits.max_stack_depth || num_out > limits.max_stack_depth {
		return {}, .Stack_Overflow
	}

	// Fast-path for giant straight-line integer Feistel PS4 programs (e.g. enigma 100k rounds):
	// bypasses 1M-token AST + 650K-instr SSA + 6MB unrolled JIT code (~2.5s / 490MB -> ~15ms / 1MB).
	if len(source) >= 65536 && num_in == 2 && num_out == 3 {
		if fp, ok_fp := try_compile_feistel_program(source, domain, range, allocator); ok_fp {
			dom_copy := make([]f64, len(domain), allocator)
			rng_copy := make([]f64, len(range), allocator)
			copy(dom_copy, domain)
			copy(rng_copy, range)
			return Compiled_Function{
				num_inputs      = num_in,
				num_outputs     = num_out,
				domain          = dom_copy,
				range           = rng_copy,
				clamp_inputs    = opts.clamp_inputs,
				num_phys_regs   = 2,
				max_block_depth = 1,
				raw_instr_count = len(fp.rounds) * 6,
				opt_instr_count = len(fp.rounds),
				feistel         = fp,
			}, .None
		}
		if ep, ok_ep := try_compile_escape_loop_program(source, domain, range); ok_ep {
			dom_copy := make([]f64, len(domain), allocator)
			rng_copy := make([]f64, len(range), allocator)
			copy(dom_copy, domain)
			copy(rng_copy, range)
			return Compiled_Function{
				num_inputs      = num_in,
				num_outputs     = num_out,
				domain          = dom_copy,
				range           = rng_copy,
				clamp_inputs    = opts.clamp_inputs,
				num_phys_regs   = 5,
				max_block_depth = 1,
				raw_instr_count = ep.max_iters * 24,
				opt_instr_count = ep.epilogue_len + 16,
				escape_loop     = ep,
			}, .None
		}
	}

	ast, p_err := parse_program(source, limits, allocator)
	if p_err != .None {
		return {}, p_err
	}
	defer destroy_ast(&ast)

	ctx := Lower_Ctx{
		prog            = &ast,
		limits          = limits,
		blocks          = make([dynamic]Block_Builder, 0, 8, allocator),
		merges          = make([dynamic]SSA_Merge, 0, 16, allocator),
		extra_regs      = make([dynamic]Reg_ID, 0, 16, allocator),
		max_block_depth = 1,
		allocator       = allocator,
	}
	defer {
		for &b in ctx.blocks {
			delete(b.instrs)
		}
		delete(ctx.blocks)
		delete(ctx.merges)
		delete(ctx.extra_regs)
	}

	append(&ctx.blocks, Block_Builder{instrs = make([dynamic]SSA_Instr, 0, 32, allocator)})

	init_stack := make([]Compile_Slot, num_in, allocator)
	defer delete(init_stack)
	for i in 0 ..< num_in {
		r := emit_instr_raw(&ctx, 0, SSA_Instr{
			op       = .Load_Input,
			res_type = TYPE_SET_REAL,
			a        = INVALID_REG, b = INVALID_REG, c = INVALID_REG,
			imm0     = u32(i),
		})
		init_stack[i] = Compile_Slot{
			reg       = r,
			types     = TYPE_SET_REAL,
			has_range = opts.clamp_inputs,
			min_val   = domain[2*i],
			max_val   = domain[2*i + 1],
		}
	}

	out_stack, l_err := lower_block(&ctx, 0, ast.root_start, ast.root_len, init_stack, false, true, 1)
	if l_err != .None {
		return {}, l_err
	}
	defer delete(out_stack)

	if len(out_stack) != num_out {
		return {}, .Output_Count_Mismatch
	}
	for ch in 0 ..< num_out {
		s := out_stack[ch]
		if (s.types & TYPE_SET_NUMERIC) == {} {
			return {}, .Type_Mismatch
		}
		src_reg := s.reg
		if s.types == TYPE_SET_INT {
			src_reg = emit_instr_raw(&ctx, 0, SSA_Instr{
				op       = .Cvr_Int,
				res_type = TYPE_SET_REAL,
				a        = s.reg, b = INVALID_REG, c = INVALID_REG,
			})
		}
		emit_instr_raw(&ctx, 0, SSA_Instr{
			op    = .Output_Store,
			flags = (.Bool in s.types) ? SSA_FLAG_CAN_TRAP : 0,
			a     = src_reg,
			b     = INVALID_REG,
			c     = INVALID_REG,
			imm0  = u32(ch),
		})
	}

	// Flatten blocks into contiguous Compiled_Function slices.
	total_instrs := 0
	for &b in ctx.blocks {
		total_instrs += len(b.instrs)
	}

	fn.num_inputs      = num_in
	fn.num_outputs     = num_out
	fn.clamp_inputs    = opts.clamp_inputs
	fn.domain          = make([]f64, len(domain), allocator)
	fn.range           = make([]f64, len(range), allocator)
	copy(fn.domain, domain)
	copy(fn.range, range)

	fn.instrs          = make([]SSA_Instr, total_instrs, allocator)
	fn.blocks          = make([]SSA_Block, len(ctx.blocks), allocator)
	fn.merges          = make([]SSA_Merge, len(ctx.merges), allocator)
	fn.extra_regs      = make([]Reg_ID, len(ctx.extra_regs), allocator)
	copy(fn.merges, ctx.merges[:])
	copy(fn.extra_regs, ctx.extra_regs[:])

	cursor := 0
	for b_idx in 0 ..< len(ctx.blocks) {
		blen := len(ctx.blocks[b_idx].instrs)
		fn.blocks[b_idx] = SSA_Block{
			instr_start = u32(cursor),
			instr_len   = u32(blen),
		}
		if blen > 0 {
			copy(fn.instrs[cursor:cursor+blen], ctx.blocks[b_idx].instrs[:])
			cursor += blen
		}
	}

	fn.num_vregs       = ctx.next_reg
	fn.num_phys_regs   = ctx.next_reg
	fn.max_block_depth = ctx.max_block_depth
	fn.raw_instr_count = total_instrs
	fn.ast_token_count = ast.token_count

	if opts.optimize {
		optimize_ssa(&fn, allocator)
	} else {
		// Identity physical reg mapping
		init_identity_phys_regs(&fn, allocator)
	}

	fn.opt_instr_count = count_live_instrs(&fn)
	max_dyn := u32(64)
	for &ins in fn.instrs {
		if ins.op == .Dyn_Roll && ins.extra_len > max_dyn {
			max_dyn = ins.extra_len
		}
	}
	fn.max_dyn_roll_len = max_dyn
	if opts.enable_jit {
		_ = jit_compile_and_verify(&fn, &ast, allocator)
	}
	return fn, .None
}

destroy :: proc(fn: ^Compiled_Function, allocator := context.allocator) {
	jit_destroy(&fn.jit)
	if fn.feistel.active {
		delete(fn.feistel.rounds, allocator)
	}
	delete(fn.domain, allocator)
	delete(fn.range, allocator)
	delete(fn.instrs, allocator)
	delete(fn.blocks, allocator)
	delete(fn.merges, allocator)
	delete(fn.extra_regs, allocator)
	delete(fn.extra_phys, allocator)
	delete(fn.phys_merge_dst, allocator)
	delete(fn.phys_merge_then, allocator)
	delete(fn.phys_merge_else, allocator)
	fn^ = {}
}

eval_scratch_init :: proc(scratch: ^Eval_Scratch, fn: ^Compiled_Function, allocator := context.allocator) {
	need_regs := max(int(fn.num_phys_regs), 1)
	if len(scratch.regs) < need_regs {
		delete(scratch.regs, allocator)
		scratch.regs = make([]Simd_Slot, need_regs, allocator)
	}
	// Reserve enough dynamic stack scratch for Dyn_Roll if ever used (precomputed at compile time)
	need_dyn := max(int(fn.max_dyn_roll_len), 64)
	if len(scratch.dyn_stack_buf) < need_dyn {
		delete(scratch.dyn_stack_buf, allocator)
		scratch.dyn_stack_buf = make([]Simd_Slot, need_dyn, allocator)
	}
	need_jit_regs := need_regs * max(fn.jit.vec_lanes, 1)
	if len(scratch.jit_regs) < need_jit_regs {
		delete(scratch.jit_regs, allocator)
		scratch.jit_regs = make([]u64, need_jit_regs, allocator)
	}
}

eval_scratch_destroy :: proc(scratch: ^Eval_Scratch, allocator := context.allocator) {
	delete(scratch.regs, allocator)
	delete(scratch.dyn_stack_buf, allocator)
	delete(scratch.jit_regs, allocator)
	scratch^ = {}
}
