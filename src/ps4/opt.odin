package haydee_ps4

import "core:math"

@(private)
VReg_Info :: struct {
	alias:      Reg_ID,
	has_const:  bool,
	const_val:  Value,
	types:      Static_Type_Set,
	has_range:  bool,
	min_val:    f64,
	max_val:    f64,
	is_int_val: bool,
}

@(private)
resolve_alias :: proc(vregs: []VReg_Info, r: Reg_ID) -> Reg_ID {
	if r == INVALID_REG || int(r) >= len(vregs) {
		return r
	}
	cur := r
	for {
		nxt := vregs[cur].alias
		if nxt == INVALID_REG || nxt == cur {
			break
		}
		cur = nxt
	}
	// Path compression
	c := r
	for c != cur {
		nxt := vregs[c].alias
		vregs[c].alias = cur
		c = nxt
	}
	return cur
}

@(private)
resolve_fn_aliases :: proc(fn: ^Compiled_Function, vregs: []VReg_Info) {
	for &ins in fn.instrs {
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		if ins.a != INVALID_REG { ins.a = resolve_alias(vregs, ins.a) }
		if ins.b != INVALID_REG { ins.b = resolve_alias(vregs, ins.b) }
		if ins.c != INVALID_REG { ins.c = resolve_alias(vregs, ins.c) }
	}
	for &m in fn.merges {
		if m.then_reg != INVALID_REG { m.then_reg = resolve_alias(vregs, m.then_reg) }
		if m.else_reg != INVALID_REG { m.else_reg = resolve_alias(vregs, m.else_reg) }
	}
	for &r in fn.extra_regs {
		if r != INVALID_REG { r = resolve_alias(vregs, r) }
	}
}

@(private)
is_exact_pow2_f64 :: proc(v: f64) -> bool {
	if !ps_is_finite(v) || v == 0.0 {
		return false
	}
	bits := transmute(u64)math.abs(v)
	mant := bits & 0x000F_FFFF_FFFF_FFFF
	exp := (bits >> 52) & 0x7FF
	return mant == 0 && exp > 0 && exp < 0x7FF
}

@(private)
is_exact_pow2_i32 :: proc(v: i32) -> (k: i32, ok: bool) {
	if v <= 0 {
		return 0, false
	}
	uv := u32(v)
	if (uv & (uv - 1)) != 0 {
		return 0, false
	}
	shift: i32 = 0
	for (uv >> u32(shift)) > 1 {
		shift += 1
	}
	return shift, true
}

@(private)
set_vreg_const :: proc(info: ^VReg_Info, val: Value) {
	info.has_const = true
	info.const_val = val
	switch val.kind {
	case .Int:
		info.types = TYPE_SET_INT
		info.has_range = true
		info.min_val = f64(val.i)
		info.max_val = f64(val.i)
		info.is_int_val = true
	case .Real:
		info.types = TYPE_SET_REAL
		info.has_range = ps_is_finite(val.r)
		info.min_val = val.r
		info.max_val = val.r
		info.is_int_val = ps_is_finite(val.r) && math.trunc(val.r) == val.r
	case .Bool:
		info.types = TYPE_SET_BOOL
		info.has_range = false
		info.is_int_val = false
	}
}

@(private)
make_const_instr :: proc(dst: Reg_ID, val: Value) -> SSA_Instr {
	switch val.kind {
	case .Int:
		return SSA_Instr{op = .Const_Int, res_type = TYPE_SET_INT, dst = dst, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm_i32 = val.i}
	case .Real:
		return SSA_Instr{op = .Const_Real, res_type = TYPE_SET_REAL, dst = dst, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm_f64 = val.r}
	case .Bool:
		return SSA_Instr{op = .Const_Bool, res_type = TYPE_SET_BOOL, dst = dst, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm_bool = val.b}
	}
	return SSA_Instr{op = .Nop, flags = SSA_FLAG_DEAD}
}

@(private)
CSE_Key :: struct {
	op:  SSA_Op,
	a:   Reg_ID,
	b:   Reg_ID,
	c:   Reg_ID,
	imm: u64,
}

@(private)
is_cse_eligible :: proc(ins: ^SSA_Instr) -> bool {
	if (ins.flags & (SSA_FLAG_CAN_TRAP | SSA_FLAG_DEAD)) != 0 {
		return false
	}
	#partial switch ins.op {
	case .Nop,
	     .If_Block, .Trap, .Output_Store, .Dyn_Index, .Dyn_Roll,
	     .Dyn_Add, .Dyn_Sub, .Dyn_Mul, .Dyn_Div, .Dyn_Neg, .Dyn_Abs,
	     .Dyn_Floor, .Dyn_Ceil, .Dyn_Round, .Dyn_Trunc, .Dyn_Cvi, .Dyn_Cvr,
	     .Dyn_Idiv, .Dyn_Mod, .Dyn_And, .Dyn_Or, .Dyn_Xor, .Dyn_Not,
	     .Dyn_Bitshift, .Dyn_Sqrt, .Dyn_Sin, .Dyn_Cos, .Dyn_Atan, .Dyn_Exp,
	     .Dyn_Ln, .Dyn_Log, .Dyn_Eq, .Dyn_Ne, .Dyn_Lt, .Dyn_Le, .Dyn_Gt, .Dyn_Ge,
	     .Dyn_Check_Bool:
		return false
	}
	return true
}

@(private)
make_cse_key :: proc(ins: ^SSA_Instr) -> CSE_Key {
	ka, kb := ins.a, ins.b
	if is_commutative_ssa_op(ins.op) && ka > kb {
		ka, kb = kb, ka
	}
	imm: u64 = 0
	#partial switch ins.op {
	case .Const_Int:  imm = u64(u32(ins.imm_i32))
	case .Const_Real: imm = transmute(u64)ins.imm_f64
	case .Const_Bool: imm = u64(ins.imm_bool)
	case .Load_Input: imm = u64(ins.imm0)
	}
	return CSE_Key{op = ins.op, a = ka, b = kb, c = ins.c, imm = imm}
}

@(private)
is_commutative_ssa_op :: proc(op: SSA_Op) -> bool {
	#partial switch op {
	case .Add_I32, .Mul_I32, .And_I32, .Or_I32, .Xor_I32,
	     .Add_F64, .Mul_F64,
	     .Eq_I32, .Ne_I32, .Eq_F64, .Ne_F64, .Eq_Bool, .Ne_Bool,
	     .And_Bool, .Or_Bool, .Xor_Bool:
		return true
	}
	return false
}

@(private)
simplify_block :: proc(
	fn: ^Compiled_Function,
	block_id: u32,
	vregs: []VReg_Info,
	def_idx: []int,
	cse_map: ^map[CSE_Key]Reg_ID,
	changed: ^bool,
	allocator := context.allocator,
) {
	blk := fn.blocks[block_id]
	start := int(blk.instr_start)
	end := start + int(blk.instr_len)

	// Record CSE entries inserted in this block so sibling branches don't see them.
	local_keys := make([dynamic]CSE_Key, 0, 16, allocator)
	defer {
		for k in local_keys {
			delete_key(cse_map, k)
		}
		delete(local_keys)
	}

	for idx in start ..< end {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}

		// Resolve aliases on operands
		if ins.a != INVALID_REG { ins.a = resolve_alias(vregs, ins.a) }
		if ins.b != INVALID_REG { ins.b = resolve_alias(vregs, ins.b) }
		if ins.c != INVALID_REG { ins.c = resolve_alias(vregs, ins.c) }

		if ins.op == .Dyn_Index || ins.op == .Dyn_Roll {
			for k in 0 ..< int(ins.extra_len) {
				er := &fn.extra_regs[int(ins.extra_start) + k]
				er^ = resolve_alias(vregs, er^)
			}
		}

		if ins.op == .If_Block {
			then_id := ins.imm0
			else_id := ins.imm1
			if then_id != INVALID_REG {
				// Narrow sum-of-squares bounds (x*x + y*y < C) inside then_id so bounded loops drop CAN_TRAP checks.
				narrowed := false
				rx, ry: Reg_ID = INVALID_REG, INVALID_REG
				saved_rx, saved_ry: VReg_Info
				if ins.a != INVALID_REG && int(ins.a) < len(def_idx) && def_idx[ins.a] >= 0 {
					c_ins := fn.instrs[def_idx[ins.a]]
					sum_reg := INVALID_REG
					c_val := 0.0
					if (c_ins.op == .Lt_F64 || c_ins.op == .Le_F64) &&
					   c_ins.b != INVALID_REG && vregs[c_ins.b].has_const &&
					   vregs[c_ins.b].const_val.kind == .Real {
						sum_reg = c_ins.a
						c_val = vregs[c_ins.b].const_val.r
					} else if (c_ins.op == .Gt_F64 || c_ins.op == .Ge_F64) &&
					          c_ins.a != INVALID_REG && vregs[c_ins.a].has_const &&
					          vregs[c_ins.a].const_val.kind == .Real {
						sum_reg = c_ins.b
						c_val = vregs[c_ins.a].const_val.r
					}
					if sum_reg != INVALID_REG && ps_is_finite(c_val) && c_val > 0.0 &&
					   int(sum_reg) < len(def_idx) && def_idx[sum_reg] >= 0 {
						s_ins := fn.instrs[def_idx[sum_reg]]
						if s_ins.op == .Add_F64 && s_ins.a != INVALID_REG && s_ins.b != INVALID_REG &&
						   int(s_ins.a) < len(def_idx) && def_idx[s_ins.a] >= 0 &&
						   int(s_ins.b) < len(def_idx) && def_idx[s_ins.b] >= 0 {
							sq1 := fn.instrs[def_idx[s_ins.a]]
							sq2 := fn.instrs[def_idx[s_ins.b]]
							if sq1.op == .Mul_F64 && sq1.a != INVALID_REG && sq1.a == sq1.b &&
							   sq2.op == .Mul_F64 && sq2.a != INVALID_REG && sq2.a == sq2.b {
								rx = sq1.a
								ry = sq2.a
								bound := math.sqrt(c_val)
								if ps_is_finite(bound) {
									saved_rx = vregs[rx]
									saved_ry = vregs[ry]
									vregs[rx].has_range = true
									vregs[rx].min_val = saved_rx.has_range ? max(saved_rx.min_val, -bound) : -bound
									vregs[rx].max_val = saved_rx.has_range ? min(saved_rx.max_val, bound) : bound
									if vregs[rx].min_val > vregs[rx].max_val {
										vregs[rx].min_val = -bound
										vregs[rx].max_val = bound
									}
									vregs[ry].has_range = true
									vregs[ry].min_val = saved_ry.has_range ? max(saved_ry.min_val, -bound) : -bound
									vregs[ry].max_val = saved_ry.has_range ? min(saved_ry.max_val, bound) : bound
									if vregs[ry].min_val > vregs[ry].max_val {
										vregs[ry].min_val = -bound
										vregs[ry].max_val = bound
									}
									narrowed = true
								}
							}
						}
					}
				}
				simplify_block(fn, then_id, vregs, def_idx, cse_map, changed, allocator)
				if narrowed {
					vregs[ry] = saved_ry
					vregs[rx] = saved_rx
				}
			}
			if else_id != INVALID_REG {
				simplify_block(fn, else_id, vregs, def_idx, cse_map, changed, allocator)
			}
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				m := &fn.merges[ms + m_i]
				m.then_reg = resolve_alias(vregs, m.then_reg)
				m.else_reg = resolve_alias(vregs, m.else_reg)
				if m.then_reg == m.else_reg {
					vregs[m.dst].alias = m.then_reg
					changed^ = true
					continue
				}
				if m.then_reg == INVALID_REG || m.else_reg == INVALID_REG {
					continue
				}
				ti := &vregs[m.then_reg]
				ei := &vregs[m.else_reg]
				if ti.has_const && ei.has_const && ti.const_val.kind == ei.const_val.kind {
					same := false
					switch ti.const_val.kind {
					case .Int:  same = ti.const_val.i == ei.const_val.i
					case .Real: same = transmute(u64)ti.const_val.r == transmute(u64)ei.const_val.r
					case .Bool: same = ti.const_val.b == ei.const_val.b
					}
					if same {
						if !vregs[m.dst].has_const {
							set_vreg_const(&vregs[m.dst], ti.const_val)
							changed^ = true
						}
						continue
					}
				}
				// Propagate merged interval & types
				di := &vregs[m.dst]
				if ti.types != {} && ei.types != {} {
					di.types = ti.types | ei.types
					m.types = di.types
				}
				di.is_int_val = ti.is_int_val && ei.is_int_val
				if ti.has_range && ei.has_range && di.types <= TYPE_SET_NUMERIC {
					di.has_range = true
					di.min_val = min(ti.min_val, ei.min_val)
					di.max_val = max(ti.max_val, ei.max_val)
				}
			}
			// Constant condition fold on If_Block if condition became constant!
			if ins.a != INVALID_REG && vregs[ins.a].has_const && vregs[ins.a].const_val.kind == .Bool {
				taken_true := vregs[ins.a].const_val.b
				untaken := taken_true ? else_id : then_id
				taken := taken_true ? then_id : else_id
				if untaken != INVALID_REG {
					ub := fn.blocks[untaken]
					for ui in 0 ..< int(ub.instr_len) {
						fn.instrs[int(ub.instr_start) + ui].flags |= SSA_FLAG_DEAD
					}
					if taken_true {
						ins.imm1 = INVALID_REG
					} else {
						ins.imm0 = INVALID_REG
					}
					for m_i in 0 ..< ml {
						m := &fn.merges[ms + m_i]
						if taken_true {
							m.else_reg = m.then_reg
						} else {
							m.then_reg = m.else_reg
						}
					}
					changed^ = true
				}
				taken_empty := taken == INVALID_REG
				if !taken_empty {
					tb := fn.blocks[taken]
					taken_empty = true
					for ti_idx in 0 ..< int(tb.instr_len) {
						ti_ins := &fn.instrs[int(tb.instr_start) + ti_idx]
						if (ti_ins.flags & SSA_FLAG_DEAD) == 0 && ti_ins.op != .Nop {
							taken_empty = false
							break
						}
					}
				}
				if taken_empty {
					for m_i in 0 ..< ml {
						m := &fn.merges[ms + m_i]
						vregs[m.dst].alias = taken_true ? m.then_reg : m.else_reg
					}
					ins.flags |= SSA_FLAG_DEAD
					ins.op = .Nop
					changed^ = true
				}
			}
			continue
		}

		// Record constants & ranges for sources; only CSE constants in small programs
		// so unrolled 10k-100k loops keep constants rematerializable without register pressure.
		cse_consts := len(fn.instrs) <= 256
		switch ins.op {
		case .Const_Int:
			set_vreg_const(&vregs[ins.dst], val_int(ins.imm_i32))
			if cse_consts {
				key := make_cse_key(ins)
				if existing, found := cse_map[key]; found {
					vregs[ins.dst].alias = existing
					ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true
				} else {
					cse_map[key] = ins.dst; append(&local_keys, key)
				}
			}
			continue
		case .Const_Real:
			set_vreg_const(&vregs[ins.dst], val_real(ins.imm_f64))
			if cse_consts {
				key := make_cse_key(ins)
				if existing, found := cse_map[key]; found {
					vregs[ins.dst].alias = existing
					ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true
				} else {
					cse_map[key] = ins.dst; append(&local_keys, key)
				}
			}
			continue
		case .Const_Bool:
			set_vreg_const(&vregs[ins.dst], val_bool(ins.imm_bool))
			if cse_consts {
				key := make_cse_key(ins)
				if existing, found := cse_map[key]; found {
					vregs[ins.dst].alias = existing
					ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true
				} else {
					cse_map[key] = ins.dst; append(&local_keys, key)
				}
			}
			continue
		case .Load_Input:
			ch := int(ins.imm0)
			vregs[ins.dst].types = TYPE_SET_REAL
			if fn.clamp_inputs && 2*ch + 1 < len(fn.domain) {
				vregs[ins.dst].has_range = true
				vregs[ins.dst].min_val = fn.domain[2*ch]
				vregs[ins.dst].max_val = fn.domain[2*ch + 1]
			}
			key := make_cse_key(ins)
			if existing, found := cse_map[key]; found {
				vregs[ins.dst].alias = existing
				ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true
			} else {
				cse_map[key] = ins.dst; append(&local_keys, key)
			}
			continue
		case .Trap, .Output_Store, .Nop:
			continue
		case .Dyn_Roll:
			ms := int(ins.imm0)
			ml := int(ins.extra_len)
			for k in 0 ..< ml {
				m := fn.merges[ms + k]
				vregs[m.dst].types = m.types
			}
			continue
		case .Dyn_Index:
			vregs[ins.dst].types = ins.res_type
			continue
		case .Dyn_Add, .Dyn_Sub, .Dyn_Mul, .Dyn_Div, .Dyn_Neg, .Dyn_Abs,
		     .Dyn_Floor, .Dyn_Ceil, .Dyn_Round, .Dyn_Trunc, .Dyn_Cvi, .Dyn_Cvr,
		     .Dyn_Idiv, .Dyn_Mod, .Dyn_And, .Dyn_Or, .Dyn_Xor, .Dyn_Not,
		     .Dyn_Bitshift, .Dyn_Sqrt, .Dyn_Sin, .Dyn_Cos, .Dyn_Atan, .Dyn_Exp,
		     .Dyn_Ln, .Dyn_Log, .Dyn_Eq, .Dyn_Ne, .Dyn_Lt, .Dyn_Le, .Dyn_Gt, .Dyn_Ge,
		     .Dyn_Check_Bool, .Add_Int_Checked, .Sub_Int_Checked, .Mul_Int_Checked,
		     .Neg_Int_Checked, .Abs_Int_Checked, .If_Block:
			// Handled below or left dynamic
		case .Cvi_Real, .Cvr_Int, .Trunc_Real, .Floor_Real, .Ceil_Real, .Round_Real,
		     .Add_I32, .Sub_I32, .Mul_I32, .Neg_I32, .Abs_I32, .Idiv_I32, .Mod_I32,
		     .And_I32, .Or_I32, .Xor_I32, .Not_I32, .Bitshift_I32,
		     .Add_F64, .Sub_F64, .Mul_F64, .Div_F64, .Neg_F64, .Abs_F64,
		     .Sqrt_F64, .Sin_F64, .Cos_F64, .Atan_F64, .Exp_F64, .Ln_F64, .Log_F64,
		     .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32,
		     .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64,
		     .Eq_Bool, .Ne_Bool, .And_Bool, .Or_Bool, .Xor_Bool, .Not_Bool, .Select:
			// Handled below
		}

		// Record defining instruction index
		if ins.dst != INVALID_REG && int(ins.dst) < len(def_idx) {
			def_idx[ins.dst] = idx
		}

		// Helper: try constant folding on typed ops
		a_info := ins.a != INVALID_REG ? &vregs[ins.a] : nil
		b_info := ins.b != INVALID_REG ? &vregs[ins.b] : nil
		c_info := ins.c != INVALID_REG ? &vregs[ins.c] : nil

		// Constant fold Select
		if ins.op == .Select && a_info != nil {
			if a_info.has_const && a_info.const_val.kind == .Bool {
				chosen := a_info.const_val.b ? ins.b : ins.c
				vregs[ins.dst].alias = chosen
				if vregs[chosen].has_const {
					set_vreg_const(&vregs[ins.dst], vregs[chosen].const_val)
				}
				ins.op = .Nop
				ins.flags = SSA_FLAG_DEAD
				changed^ = true
				continue
			}
			if ins.b == ins.c {
				vregs[ins.dst].alias = ins.b
				ins.op = .Nop
				ins.flags = SSA_FLAG_DEAD
				changed^ = true
				continue
			}
			if b_info != nil && c_info != nil && b_info.has_const && c_info.has_const &&
			   b_info.const_val.kind == .Bool && c_info.const_val.kind == .Bool {
				if b_info.const_val.b && !c_info.const_val.b {
					vregs[ins.dst].alias = ins.a
					ins.op = .Nop
					ins.flags = SSA_FLAG_DEAD
					changed^ = true
					continue
				}
				if !b_info.const_val.b && c_info.const_val.b {
					ins^ = SSA_Instr{op = .Not_Bool, res_type = TYPE_SET_BOOL, dst = ins.dst, a = ins.a, b = INVALID_REG, c = INVALID_REG}
					changed^ = true
				}
			}
			// Select(Not_Bool(x), t, f) -> Select(x, f, t)
			if def_idx[ins.a] >= 0 && fn.instrs[def_idx[ins.a]].op == .Not_Bool {
				inner := fn.instrs[def_idx[ins.a]].a
				ins.a = inner
				ins.b, ins.c = ins.c, ins.b
				changed^ = true
			}
		}

		// Constant fold unary/binary ops when all inputs are known constants
		ps_op, is_ps_unary, is_ps_binary := ssa_to_ps_op(ins.op)
		if is_ps_unary && a_info != nil && a_info.has_const {
			val, eval_err := ps_exec_unary_val(ps_op, a_info.const_val)
			if eval_err == .None {
				ins^ = make_const_instr(ins.dst, val)
				set_vreg_const(&vregs[ins.dst], val)
				changed^ = true
				continue
			} else {
				ins^ = SSA_Instr{op = .Trap, flags = SSA_FLAG_CAN_TRAP, dst = INVALID_REG, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm0 = u32(eval_err)}
				changed^ = true
				continue
			}
		}
		if is_ps_binary && a_info != nil && b_info != nil && a_info.has_const && b_info.has_const {
			val, eval_err := ps_exec_binary_val(ps_op, a_info.const_val, b_info.const_val)
			if eval_err == .None {
				ins^ = make_const_instr(ins.dst, val)
				set_vreg_const(&vregs[ins.dst], val)
				changed^ = true
				continue
			} else {
				ins^ = SSA_Instr{op = .Trap, flags = SSA_FLAG_CAN_TRAP, dst = INVALID_REG, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm0 = u32(eval_err)}
				changed^ = true
				continue
			}
		}

		// Algebraic & cvi/modular integer simplifications (100% IEEE-754 & integer exact)
		#partial switch ins.op {
		case .Add_I32:
			if b_info.has_const && b_info.const_val.i == 0 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && a_info.const_val.i == 0 {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Sub_I32:
			if b_info.has_const && b_info.const_val.i == 0 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if ins.a == ins.b {
				ins^ = make_const_instr(ins.dst, val_int(0)); set_vreg_const(&vregs[ins.dst], val_int(0)); changed^ = true; continue
			}
		case .Mul_I32:
			if b_info.has_const && b_info.const_val.i == 1 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && a_info.const_val.i == 1 {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if (b_info.has_const && b_info.const_val.i == 0) || (a_info.has_const && a_info.const_val.i == 0) {
				ins^ = make_const_instr(ins.dst, val_int(0)); set_vreg_const(&vregs[ins.dst], val_int(0)); changed^ = true; continue
			}
		case .Idiv_I32:
			if b_info.has_const && b_info.const_val.i == 0 {
				ins^ = SSA_Instr{op = .Trap, flags = SSA_FLAG_CAN_TRAP, dst = INVALID_REG, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm0 = u32(Eval_Error.Division_By_Zero)}
				changed^ = true
				continue
			}
			if b_info.has_const && b_info.const_val.i == 1 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if b_info.has_const && a_info.has_range && a_info.min_val >= 0.0 {
				if shift_k, ok := is_exact_pow2_i32(b_info.const_val.i); ok {
					if shift_k == 0 {
						vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
					}
					// Safe logical right shift because a >= 0!
					// Note: must have a constant (-shift_k) register? Use Bitshift only if we allocate const or keep existing;
					// Instead of allocating new const reg, emit Const? We can overwrite ins? No, need b reg.
					// Keep safe: clear CAN_TRAP flag since b > 0!
					ins.flags &~= SSA_FLAG_CAN_TRAP
				}
			}
		case .Mod_I32:
			if b_info.has_const && b_info.const_val.i == 0 {
				ins^ = SSA_Instr{op = .Trap, flags = SSA_FLAG_CAN_TRAP, dst = INVALID_REG, a = INVALID_REG, b = INVALID_REG, c = INVALID_REG, imm0 = u32(Eval_Error.Division_By_Zero)}
				changed^ = true
				continue
			}
			if b_info.has_const && (b_info.const_val.i == 1 || b_info.const_val.i == -1) {
				ins^ = make_const_instr(ins.dst, val_int(0)); set_vreg_const(&vregs[ins.dst], val_int(0)); changed^ = true; continue
			}
			if b_info.has_const && b_info.const_val.i > 0 && a_info.has_range && a_info.min_val >= 0.0 && a_info.max_val < f64(b_info.const_val.i) {
				// 0 <= x < m => x mod m == x!
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .And_I32:
			if b_info.has_const && b_info.const_val.i == -1 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && a_info.const_val.i == -1 {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if (b_info.has_const && b_info.const_val.i == 0) || (a_info.has_const && a_info.const_val.i == 0) {
				ins^ = make_const_instr(ins.dst, val_int(0)); set_vreg_const(&vregs[ins.dst], val_int(0)); changed^ = true; continue
			}
			if ins.a == ins.b {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Or_I32:
			if b_info.has_const && b_info.const_val.i == 0 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && a_info.const_val.i == 0 {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if (b_info.has_const && b_info.const_val.i == -1) || (a_info.has_const && a_info.const_val.i == -1) {
				ins^ = make_const_instr(ins.dst, val_int(-1)); set_vreg_const(&vregs[ins.dst], val_int(-1)); changed^ = true; continue
			}
			if ins.a == ins.b {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Xor_I32:
			if b_info.has_const && b_info.const_val.i == 0 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && a_info.const_val.i == 0 {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if ins.a == ins.b {
				ins^ = make_const_instr(ins.dst, val_int(0)); set_vreg_const(&vregs[ins.dst], val_int(0)); changed^ = true; continue
			}
			if b_info.has_const && b_info.const_val.i == -1 {
				ins.op = .Not_I32; ins.b = INVALID_REG; changed^ = true
			} else if a_info.has_const && a_info.const_val.i == -1 {
				ins.op = .Not_I32; ins.a = ins.b; ins.b = INVALID_REG; changed^ = true
			}
		case .Bitshift_I32:
			if b_info.has_const {
				sh := b_info.const_val.i
				if sh == 0 {
					vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
				}
				if sh >= 32 || sh <= -32 {
					ins^ = make_const_instr(ins.dst, val_int(0)); set_vreg_const(&vregs[ins.dst], val_int(0)); changed^ = true; continue
				}
			}
		case .Neg_I32:
			if def_idx[ins.a] >= 0 && fn.instrs[def_idx[ins.a]].op == .Neg_I32 {
				vregs[ins.dst].alias = fn.instrs[def_idx[ins.a]].a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Not_I32:
			if def_idx[ins.a] >= 0 && fn.instrs[def_idx[ins.a]].op == .Not_I32 {
				vregs[ins.dst].alias = fn.instrs[def_idx[ins.a]].a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Not_Bool:
			if def_idx[ins.a] >= 0 {
				src := fn.instrs[def_idx[ins.a]]
				if src.op == .Not_Bool {
					vregs[ins.dst].alias = src.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
				}
				inv: SSA_Op = .Nop
				allow_flip := false
				#partial switch src.op {
				case .Eq_I32: inv = .Ne_I32; allow_flip = true
				case .Ne_I32: inv = .Eq_I32; allow_flip = true
				case .Lt_I32: inv = .Ge_I32; allow_flip = true
				case .Le_I32: inv = .Gt_I32; allow_flip = true
				case .Gt_I32: inv = .Le_I32; allow_flip = true
				case .Ge_I32: inv = .Lt_I32; allow_flip = true
				case .Eq_F64: inv = .Ne_F64; allow_flip = src.a != INVALID_REG && src.b != INVALID_REG && vregs[src.a].has_range && vregs[src.b].has_range
				case .Ne_F64: inv = .Eq_F64; allow_flip = src.a != INVALID_REG && src.b != INVALID_REG && vregs[src.a].has_range && vregs[src.b].has_range
				case .Lt_F64: inv = .Ge_F64; allow_flip = src.a != INVALID_REG && src.b != INVALID_REG && vregs[src.a].has_range && vregs[src.b].has_range
				case .Le_F64: inv = .Gt_F64; allow_flip = src.a != INVALID_REG && src.b != INVALID_REG && vregs[src.a].has_range && vregs[src.b].has_range
				case .Gt_F64: inv = .Le_F64; allow_flip = src.a != INVALID_REG && src.b != INVALID_REG && vregs[src.a].has_range && vregs[src.b].has_range
				case .Ge_F64: inv = .Lt_F64; allow_flip = src.a != INVALID_REG && src.b != INVALID_REG && vregs[src.a].has_range && vregs[src.b].has_range
				}
				if allow_flip {
					ins.op = inv
					ins.a = src.a
					ins.b = src.b
					ins.flags = 0
					changed^ = true
				}
			}
		case .Cvi_Real:
			if def_idx[ins.a] >= 0 {
				src_ins := &fn.instrs[def_idx[ins.a]]
				if src_ins.op == .Cvr_Int {
					vregs[ins.dst].alias = src_ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
				}
				if src_ins.op == .Trunc_Real {
					ins.a = src_ins.a; changed^ = true
				}
			}
		case .Cvr_Int:
			if def_idx[ins.a] >= 0 {
				src_ins := &fn.instrs[def_idx[ins.a]]
				if src_ins.op == .Cvi_Real && (src_ins.flags & SSA_FLAG_CAN_TRAP) == 0 {
					src_a := src_ins.a != INVALID_REG ? &vregs[src_ins.a] : nil
					// Only rewrite to Trunc_Real when -0.0 cannot occur (`x > 0`), since (-0.5 cvi cvr) is +0.0 while trunc(-0.5) is -0.0!
					if src_a != nil && src_a.has_range && src_a.min_val > 0.0 {
						ins.op = .Trunc_Real
						ins.a = src_ins.a
						changed^ = true
					}
				}
			}
		case .Floor_Real, .Ceil_Real, .Round_Real, .Trunc_Real:
			if a_info.is_int_val {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if def_idx[ins.a] >= 0 && fn.instrs[def_idx[ins.a]].op == ins.op {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Add_F64:
			// Note: IEEE-754 additive identity preserving -0.0 is -0.0 (`0x8000_0000_0000_0000`)!
			if b_info.has_const && transmute(u64)b_info.const_val.r == 0x8000_0000_0000_0000 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && transmute(u64)a_info.const_val.r == 0x8000_0000_0000_0000 {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Sub_F64:
			if b_info.has_const && transmute(u64)b_info.const_val.r == 0 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			// Exact IEEE-754 identity for bounded outputs (`|y1| <= 1e12 < 2^52`):
			// if y1 = fl(1.0 - z) and y2 = fl(1.0 - y1), then fl(1.0 - y2) == y1 bit-for-bit.
			if a_info != nil && a_info.has_const && a_info.const_val.kind == .Real && a_info.const_val.r == 1.0 &&
			   ins.b != INVALID_REG && int(ins.b) < len(def_idx) && def_idx[ins.b] >= 0 {
				prev := &fn.instrs[def_idx[ins.b]]
				if prev.op == .Sub_F64 && prev.a != INVALID_REG && prev.b != INVALID_REG &&
				   vregs[prev.a].has_const && vregs[prev.a].const_val.kind == .Real && vregs[prev.a].const_val.r == 1.0 {
					y1 := resolve_alias(vregs, prev.b)
					if y1 != INVALID_REG && int(y1) < len(def_idx) && def_idx[y1] >= 0 {
						prev2 := &fn.instrs[def_idx[y1]]
						if prev2.op == .Sub_F64 && prev2.a != INVALID_REG &&
						   vregs[prev2.a].has_const && vregs[prev2.a].const_val.kind == .Real && vregs[prev2.a].const_val.r == 1.0 &&
						   vregs[y1].has_range && vregs[y1].min_val >= -1e12 && vregs[y1].max_val <= 1e12 {
							vregs[ins.dst].alias = y1
							ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
						}
					}
				}
			}
		case .Mul_F64:
			if b_info.has_const && b_info.const_val.r == 1.0 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && a_info.const_val.r == 1.0 {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if b_info.has_const && b_info.const_val.r == -1.0 {
				ins.op = .Neg_F64; ins.b = INVALID_REG; changed^ = true
			} else if a_info.has_const && a_info.const_val.r == -1.0 {
				ins.op = .Neg_F64; ins.a = ins.b; ins.b = INVALID_REG; changed^ = true
			}
		case .Div_F64:
			if b_info.has_const && b_info.const_val.r == 1.0 {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if b_info.has_const && b_info.const_val.r == -1.0 {
				ins.op = .Neg_F64; ins.b = INVALID_REG; ins.flags &~= SSA_FLAG_CAN_TRAP; changed^ = true
			}
		case .Neg_F64:
			if def_idx[ins.a] >= 0 && fn.instrs[def_idx[ins.a]].op == .Neg_F64 {
				vregs[ins.dst].alias = fn.instrs[def_idx[ins.a]].a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Abs_F64:
			if def_idx[ins.a] >= 0 {
				prev := fn.instrs[def_idx[ins.a]].op
				if prev == .Abs_F64 {
					vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
				}
				if prev == .Neg_F64 {
					ins.a = fn.instrs[def_idx[ins.a]].a; changed^ = true
				}
			}
		case .And_Bool:
			if b_info.has_const && b_info.const_val.b {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && a_info.const_val.b {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if (b_info.has_const && !b_info.const_val.b) || (a_info.has_const && !a_info.const_val.b) {
				ins^ = make_const_instr(ins.dst, val_bool(false)); set_vreg_const(&vregs[ins.dst], val_bool(false)); changed^ = true; continue
			}
			if ins.a == ins.b {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Or_Bool:
			if b_info.has_const && !b_info.const_val.b {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && !a_info.const_val.b {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if (b_info.has_const && b_info.const_val.b) || (a_info.has_const && a_info.const_val.b) {
				ins^ = make_const_instr(ins.dst, val_bool(true)); set_vreg_const(&vregs[ins.dst], val_bool(true)); changed^ = true; continue
			}
			if ins.a == ins.b {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
		case .Xor_Bool:
			if b_info.has_const && !b_info.const_val.b {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if a_info.has_const && !a_info.const_val.b {
				vregs[ins.dst].alias = ins.b; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if ins.a == ins.b {
				ins^ = make_const_instr(ins.dst, val_bool(false)); set_vreg_const(&vregs[ins.dst], val_bool(false)); changed^ = true; continue
			}
		case .Eq_I32, .Le_I32, .Ge_I32, .Eq_Bool:
			if ins.a == ins.b {
				ins^ = make_const_instr(ins.dst, val_bool(true)); set_vreg_const(&vregs[ins.dst], val_bool(true)); changed^ = true; continue
			}
		case .Ne_I32, .Lt_I32, .Gt_I32, .Ne_Bool:
			if ins.a == ins.b {
				ins^ = make_const_instr(ins.dst, val_bool(false)); set_vreg_const(&vregs[ins.dst], val_bool(false)); changed^ = true; continue
			}
		case .Eq_F64, .Le_F64, .Ge_F64:
			if ins.a == ins.b && a_info.has_range {
				ins^ = make_const_instr(ins.dst, val_bool(true)); set_vreg_const(&vregs[ins.dst], val_bool(true)); changed^ = true; continue
			}
			if a_info.has_const && !b_info.has_const {
				ins.a, ins.b = ins.b, ins.a
				if ins.op == .Le_F64 { ins.op = .Ge_F64 } else if ins.op == .Ge_F64 { ins.op = .Le_F64 }
				changed^ = true
			}
		case .Ne_F64, .Lt_F64, .Gt_F64:
			if ins.a == ins.b && a_info.has_range {
				ins^ = make_const_instr(ins.dst, val_bool(false)); set_vreg_const(&vregs[ins.dst], val_bool(false)); changed^ = true; continue
			}
			if a_info.has_const && !b_info.has_const {
				ins.a, ins.b = ins.b, ins.a
				if ins.op == .Lt_F64 { ins.op = .Gt_F64 } else if ins.op == .Gt_F64 { ins.op = .Lt_F64 }
				changed^ = true
			}
		case .Exp_F64:
			if b_info.has_const && b_info.const_val.r == 0.0 && a_info.has_range {
				ins^ = make_const_instr(ins.dst, val_real(1.0)); set_vreg_const(&vregs[ins.dst], val_real(1.0)); changed^ = true; continue
			}
			if b_info.has_const && b_info.const_val.r == 1.0 && a_info.has_range {
				vregs[ins.dst].alias = ins.a; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD; changed^ = true; continue
			}
			if b_info.has_const && b_info.const_val.r == 2.0 {
				ins.op = .Mul_F64; ins.b = ins.a; changed^ = true
			}
		}

		// Update destination range / type metadata
		update_instr_range(ins, vregs)

		// CSE lookup for pure non-trapping ops
		if is_cse_eligible(ins) && ins.dst != INVALID_REG {
			key := make_cse_key(ins)
			if existing, found := cse_map[key]; found {
				vregs[ins.dst].alias = existing
				ins.op = .Nop
				ins.flags = SSA_FLAG_DEAD
				changed^ = true
				continue
			}
			cse_map[key] = ins.dst
			append(&local_keys, key)
		}
	}
}

@(private)
update_instr_range :: proc(ins: ^SSA_Instr, vregs: []VReg_Info) {
	a := ins.a != INVALID_REG ? &vregs[ins.a] : nil
	b := ins.b != INVALID_REG ? &vregs[ins.b] : nil
	c := ins.c != INVALID_REG ? &vregs[ins.c] : nil
	if a != nil && a.has_range && a.min_val >= 0.0 {
		ins.flags |= SSA_FLAG_NONNEG_A
	} else {
		ins.flags &~= SSA_FLAG_NONNEG_A
	}
	if ins.dst == INVALID_REG { return }
	di := &vregs[ins.dst]
	di.types = ins.res_type
	#partial switch ins.op {
	case .Cvi_Real:
		di.is_int_val = true
		if a != nil && a.has_range && a.min_val >= MIN_I32_F64 && a.max_val <= MAX_I32_F64 {
			di.has_range = true
			di.min_val = math.trunc(a.min_val)
			di.max_val = math.trunc(a.max_val)
			ins.flags &~= SSA_FLAG_CAN_TRAP
		}
	case .Cvr_Int:
		di.is_int_val = true
		if a != nil && a.has_range {
			di.has_range = true
			di.min_val = a.min_val
			di.max_val = a.max_val
		}
	case .Trunc_Real, .Floor_Real, .Ceil_Real, .Round_Real:
		di.is_int_val = true
		if a != nil && a.has_range {
			ps_op, _, _ := ssa_to_ps_op(ins.op)
			v0, _ := ps_exec_unary_val(ps_op, val_real(a.min_val))
			v1, _ := ps_exec_unary_val(ps_op, val_real(a.max_val))
			di.has_range = true
			di.min_val = v0.r
			di.max_val = v1.r
		}
	case .And_I32:
		di.is_int_val = true
		if b != nil && b.has_const && b.const_val.i >= 0 {
			di.has_range = true; di.min_val = 0; di.max_val = f64(b.const_val.i)
		} else if a != nil && a.has_const && a.const_val.i >= 0 {
			di.has_range = true; di.min_val = 0; di.max_val = f64(a.const_val.i)
		}
	case .Or_I32, .Xor_I32:
		di.is_int_val = true
		if a != nil && b != nil && a.has_range && b.has_range && a.min_val >= 0 && b.min_val >= 0 {
			m := u32(max(a.max_val, b.max_val))
			m |= m >> 1; m |= m >> 2; m |= m >> 4; m |= m >> 8; m |= m >> 16
			if m <= u32(max(i32)) {
				di.has_range = true; di.min_val = 0; di.max_val = f64(m)
			}
		}
	case .Mod_I32:
		di.is_int_val = true
		if b != nil && b.has_range && (b.min_val > 0 || b.max_val < 0) {
			ins.flags &~= SSA_FLAG_CAN_TRAP
			if b.has_const && b.const_val.i > 0 {
				m := f64(b.const_val.i)
				di.has_range = true
				if a != nil && a.has_range && a.min_val >= 0 {
					di.min_val = 0; di.max_val = m - 1
				} else {
					di.min_val = -(m - 1); di.max_val = m - 1
				}
			}
		}
	case .Idiv_I32:
		di.is_int_val = true
		if b != nil && b.has_range && (b.min_val > 0 || b.max_val < 0) {
			if !(b.has_const && b.const_val.i == -1) || (a != nil && a.has_range && a.min_val > MIN_I32_F64) {
				ins.flags &~= SSA_FLAG_CAN_TRAP
			}
		}
	case .Add_I32, .Sub_I32, .Mul_I32:
		di.is_int_val = true
		if a != nil && b != nil && a.has_range && b.has_range {
			lo, hi: f64
			#partial switch ins.op {
			case .Add_I32: lo = a.min_val + b.min_val; hi = a.max_val + b.max_val
			case .Sub_I32: lo = a.min_val - b.max_val; hi = a.max_val - b.min_val
			case .Mul_I32:
				p0 := a.min_val * b.min_val; p1 := a.min_val * b.max_val
				p2 := a.max_val * b.min_val; p3 := a.max_val * b.max_val
				lo = min(min(p0, p1), min(p2, p3))
				hi = max(max(p0, p1), max(p2, p3))
			}
			if lo >= MIN_I32_F64 && hi <= MAX_I32_F64 {
				di.has_range = true; di.min_val = lo; di.max_val = hi
			}
		}
	case .Add_F64, .Sub_F64, .Mul_F64:
		if a != nil && b != nil && a.has_range && b.has_range {
			lo, hi: f64
			#partial switch ins.op {
			case .Add_F64: lo = a.min_val + b.min_val; hi = a.max_val + b.max_val
			case .Sub_F64: lo = a.min_val - b.max_val; hi = a.max_val - b.min_val
			case .Mul_F64:
				p0 := a.min_val * b.min_val; p1 := a.min_val * b.max_val
				p2 := a.max_val * b.min_val; p3 := a.max_val * b.max_val
				lo = min(min(p0, p1), min(p2, p3))
				hi = max(max(p0, p1), max(p2, p3))
			}
			if ps_is_finite(lo) && ps_is_finite(hi) {
				di.has_range = true; di.min_val = lo; di.max_val = hi
				ins.flags &~= SSA_FLAG_CAN_TRAP
			}
		}
	case .Div_F64:
		if b != nil && b.has_range && (b.min_val > 0 || b.max_val < 0) &&
		   math.abs(b.min_val) > 1e-100 && math.abs(b.max_val) > 1e-100 && a != nil && a.has_range {
			ins.flags &~= SSA_FLAG_CAN_TRAP
			// Conservative finite range
			d_lo := min(math.abs(b.min_val), math.abs(b.max_val))
			max_abs := max(math.abs(a.min_val), math.abs(a.max_val)) / d_lo
			if ps_is_finite(max_abs) {
				di.has_range = true; di.min_val = -max_abs; di.max_val = max_abs
			}
		}
	case .Sqrt_F64:
		if a != nil && a.has_range && a.min_val >= 0 {
			ins.flags &~= SSA_FLAG_CAN_TRAP
			di.has_range = true; di.min_val = math.sqrt(a.min_val); di.max_val = math.sqrt(a.max_val)
		}
	case .Ln_F64:
		if a != nil && a.has_range && a.min_val > 0 {
			ins.flags &~= SSA_FLAG_CAN_TRAP
			di.has_range = true; di.min_val = math.ln(a.min_val); di.max_val = math.ln(a.max_val)
		}
	case .Log_F64:
		if a != nil && a.has_range && a.min_val > 0 {
			ins.flags &~= SSA_FLAG_CAN_TRAP
			di.has_range = true; di.min_val = math.log10(a.min_val); di.max_val = math.log10(a.max_val)
		}
	case .Sin_F64, .Cos_F64:
		// Sin_F64/Cos_F64 trap on non-finite input, so any returned value is strictly in [-1, 1].
		di.has_range = true; di.min_val = -1.0; di.max_val = 1.0
		if a != nil && a.has_range {
			ins.flags &~= SSA_FLAG_CAN_TRAP
		}
	case .Atan_F64:
		if a != nil && b != nil && a.has_range && b.has_range {
			di.has_range = true; di.min_val = 0.0; di.max_val = 360.0
		}
	case .Neg_F64:
		if a != nil && a.has_range {
			di.has_range = true; di.min_val = -a.max_val; di.max_val = -a.min_val
		}
	case .Abs_F64:
		if a != nil && a.has_range {
			di.has_range = true
			di.max_val = max(math.abs(a.min_val), math.abs(a.max_val))
			di.min_val = (a.min_val <= 0.0 && a.max_val >= 0.0) ? 0.0 : min(math.abs(a.min_val), math.abs(a.max_val))
		}
	case .Select:
		if b != nil && c != nil && b.has_range && c.has_range && ins.res_type <= TYPE_SET_NUMERIC {
			di.has_range = true
			di.min_val = min(b.min_val, c.min_val)
			di.max_val = max(b.max_val, c.max_val)
		}
	}
}

@(private)
ssa_to_ps_op :: proc(op: SSA_Op) -> (ps: Operator, unary: bool, binary: bool) {
	#partial switch op {
	case .Cvi_Real, .Dyn_Cvi:      return .Cvi, true, false
	case .Cvr_Int, .Dyn_Cvr:       return .Cvr, true, false
	case .Trunc_Real, .Dyn_Trunc:  return .Truncate, true, false
	case .Floor_Real, .Dyn_Floor:  return .Floor, true, false
	case .Ceil_Real, .Dyn_Ceil:    return .Ceiling, true, false
	case .Round_Real, .Dyn_Round:  return .Round, true, false
	case .Neg_I32, .Neg_Int_Checked, .Neg_F64, .Dyn_Neg: return .Neg, true, false
	case .Abs_I32, .Abs_Int_Checked, .Abs_F64, .Dyn_Abs: return .Abs, true, false
	case .Not_I32, .Not_Bool, .Dyn_Not: return .Not, true, false
	case .Sqrt_F64, .Dyn_Sqrt:     return .Sqrt, true, false
	case .Sin_F64, .Dyn_Sin:       return .Sin, true, false
	case .Cos_F64, .Dyn_Cos:       return .Cos, true, false
	case .Ln_F64, .Dyn_Ln:         return .Ln, true, false
	case .Log_F64, .Dyn_Log:       return .Log, true, false

	case .Add_I32, .Add_Int_Checked, .Add_F64, .Dyn_Add: return .Add, false, true
	case .Sub_I32, .Sub_Int_Checked, .Sub_F64, .Dyn_Sub: return .Sub, false, true
	case .Mul_I32, .Mul_Int_Checked, .Mul_F64, .Dyn_Mul: return .Mul, false, true
	case .Div_F64, .Dyn_Div:       return .Div, false, true
	case .Idiv_I32, .Dyn_Idiv:     return .Idiv, false, true
	case .Mod_I32, .Dyn_Mod:       return .Mod, false, true
	case .And_I32, .And_Bool, .Dyn_And: return .And, false, true
	case .Or_I32, .Or_Bool, .Dyn_Or:    return .Or, false, true
	case .Xor_I32, .Xor_Bool, .Dyn_Xor: return .Xor, false, true
	case .Bitshift_I32, .Dyn_Bitshift:  return .Bitshift, false, true
	case .Atan_F64, .Dyn_Atan:     return .Atan, false, true
	case .Exp_F64, .Dyn_Exp:       return .Exp, false, true
	case .Eq_I32, .Eq_F64, .Eq_Bool, .Dyn_Eq: return .Eq, false, true
	case .Ne_I32, .Ne_F64, .Ne_Bool, .Dyn_Ne: return .Ne, false, true
	case .Lt_I32, .Lt_F64, .Dyn_Lt:           return .Lt, false, true
	case .Le_I32, .Le_F64, .Dyn_Le:           return .Le, false, true
	case .Gt_I32, .Gt_F64, .Dyn_Gt:           return .Gt, false, true
	case .Ge_I32, .Ge_F64, .Dyn_Ge:           return .Ge, false, true
	}
	return .Abs, false, false
}

// Dead Code Elimination: removes unused pure SSA ops and empty branches.
@(private)
dce_pass :: proc(fn: ^Compiled_Function, vregs: []VReg_Info, allocator := context.allocator) -> bool {
	uses := make([]u32, max(int(fn.num_vregs), 1), allocator)
	defer delete(uses)

	// Mark uses of a block recursively, pruning dead instructions from bottom up.
	mark_uses :: proc(fn: ^Compiled_Function, block_id: u32, uses: []u32) -> (has_trap: bool) {
		blk := fn.blocks[block_id]
		start := int(blk.instr_start)
		end := start + int(blk.instr_len)

		// First pass in block: mark uses in forward order, wait — reverse order is exact for DCE!
		// Recurse into child blocks first? No, in reverse order: first add uses of Output_Store / Trap / Dyn_* / trapping ops,
		// AND for If_Block we recursively evaluate child blocks only AFTER marking what merges are used!
		// Since in SSA uses always follow defs, reverse traversal in `block_id` knows exact uses of `merge.dst` before reaching `If_Block`!
		for idx := end - 1; idx >= start; idx -= 1 {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
				continue
			}
			if ins.op == .If_Block {
				// Filter live merges
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				live_merges := 0
				for m_i in 0 ..< ml {
					m := fn.merges[ms + m_i]
					if uses[m.dst] > 0 {
						fn.merges[ms + live_merges] = m
						live_merges += 1
						uses[m.then_reg] += 1
						uses[m.else_reg] += 1
					}
				}
				ins.extra_len = u32(live_merges)

				then_trap := false
				else_trap := false
				if ins.imm0 != INVALID_REG {
					then_trap = mark_uses(fn, ins.imm0, uses)
				}
				if ins.imm1 != INVALID_REG {
					else_trap = mark_uses(fn, ins.imm1, uses)
				}
				if !then_trap && !else_trap && live_merges == 0 {
					ins.flags |= SSA_FLAG_DEAD
					ins.op = .Nop
					continue
				}
				if then_trap || else_trap {
					ins.flags |= SSA_FLAG_CAN_TRAP
					has_trap = true
				} else {
					ins.flags &~= SSA_FLAG_CAN_TRAP
				}
				if ins.a != INVALID_REG {
					uses[ins.a] += 1
				}
				continue
			}

			is_root := ins.op == .Output_Store || ins.op == .Trap || ins.op == .Dyn_Roll ||
			           (ins.flags & SSA_FLAG_CAN_TRAP) != 0
			if !is_root && ins.dst != INVALID_REG && uses[ins.dst] == 0 {
				ins.flags |= SSA_FLAG_DEAD
				ins.op = .Nop
				continue
			}

			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 || ins.op == .Trap {
				has_trap = true
			}
			if ins.a != INVALID_REG { uses[ins.a] += 1 }
			if ins.b != INVALID_REG { uses[ins.b] += 1 }
			if ins.c != INVALID_REG { uses[ins.c] += 1 }
			if ins.op == .Dyn_Index || ins.op == .Dyn_Roll {
				for k in 0 ..< int(ins.extra_len) {
					r := fn.extra_regs[int(ins.extra_start) + k]
					if r != INVALID_REG { uses[r] += 1 }
				}
			}
		}
		return has_trap
	}

	_ = mark_uses(fn, 0, uses)
	_ = vregs
	return false
}

// Check if a block is small, pure (no Trap / CAN_TRAP / nested If_Block), eligible for branchless if-conversion.
@(private)
is_if_convertible_block :: proc(fn: ^Compiled_Function, block_id: u32, max_ops: int) -> (ok: bool, live_cnt: int) {
	if block_id == INVALID_REG {
		return true, 0
	}
	blk := fn.blocks[block_id]
	start := int(blk.instr_start)
	end := start + int(blk.instr_len)
	for idx in start ..< end {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		if ins.op == .If_Block || ins.op == .Trap || ins.op == .Dyn_Roll ||
		   (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
			return false, 0
		}
		live_cnt += 1
		if live_cnt > max_ops {
			return false, 0
		}
	}
	return true, live_cnt
}

// Flatten small, trap-free If_Blocks into straight-line code + Select instructions.
@(private)
if_convert_blocks :: proc(fn: ^Compiled_Function, allocator := context.allocator) -> bool {
	// Quick scan to see if any If_Block qualifies before allocating new arrays
	any_convertible := false
	for &ins in fn.instrs {
		if (ins.flags & SSA_FLAG_DEAD) == 0 && ins.op == .If_Block {
			ok_t, cnt_t := is_if_convertible_block(fn, ins.imm0, 8)
			ok_e, cnt_e := is_if_convertible_block(fn, ins.imm1, 8)
			if ok_t && ok_e && (cnt_t + cnt_e) <= 8 {
				any_convertible = true
				break
			}
		}
	}
	if !any_convertible {
		return false
	}

	new_instrs := make([dynamic]SSA_Instr, 0, len(fn.instrs) + 16, allocator)
	new_blocks := make([]SSA_Block, len(fn.blocks), allocator)

	emit_converted_block :: proc(
		fn: ^Compiled_Function,
		block_id: u32,
		out: ^[dynamic]SSA_Instr,
		new_blocks: []SSA_Block,
	) {
		blk := fn.blocks[block_id]
		start := int(blk.instr_start)
		end := start + int(blk.instr_len)
		out_start := u32(len(out^))

		for idx in start ..< end {
			ins := fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
				continue
			}
			if ins.op == .If_Block {
				ok_t, cnt_t := is_if_convertible_block(fn, ins.imm0, 8)
				ok_e, cnt_e := is_if_convertible_block(fn, ins.imm1, 8)
				if ok_t && ok_e && (cnt_t + cnt_e) <= 8 {
					if ins.imm0 != INVALID_REG {
						tb := fn.blocks[ins.imm0]
						for ti in 0 ..< int(tb.instr_len) {
							ti_ins := fn.instrs[int(tb.instr_start) + ti]
							if (ti_ins.flags & SSA_FLAG_DEAD) == 0 && ti_ins.op != .Nop {
								append(out, ti_ins)
							}
						}
					}
					if ins.imm1 != INVALID_REG {
						eb := fn.blocks[ins.imm1]
						for ei in 0 ..< int(eb.instr_len) {
							ei_ins := fn.instrs[int(eb.instr_start) + ei]
							if (ei_ins.flags & SSA_FLAG_DEAD) == 0 && ei_ins.op != .Nop {
								append(out, ei_ins)
							}
						}
					}
					ms := int(ins.extra_start)
					ml := int(ins.extra_len)
					for m_i in 0 ..< ml {
						m := fn.merges[ms + m_i]
						append(out, SSA_Instr{
							op       = .Select,
							res_type = m.types,
							dst      = m.dst,
							a        = ins.a,
							b        = m.then_reg,
							c        = m.else_reg,
						})
					}
					continue
				}
			}
			append(out, ins)
		}
		new_blocks[block_id] = SSA_Block{
			instr_start = out_start,
			instr_len   = u32(len(out^)) - out_start,
		}
	}

	// Emit block 0 first, then any remaining live non-inlined child blocks
	emit_converted_block(fn, 0, &new_instrs, new_blocks)
	// Identify blocks still referenced by remaining If_Blocks
	referenced := make([]bool, len(fn.blocks), allocator)
	defer delete(referenced)
	referenced[0] = true
	// Propagate reachability iteratively from block 0
	work := make([dynamic]u32, 0, len(fn.blocks), allocator)
	defer delete(work)
	append(&work, 0)
	for len(work) > 0 {
		bid := work[len(work) - 1]
		pop(&work)
		nb := new_blocks[bid]
		for k in 0 ..< int(nb.instr_len) {
			ins := new_instrs[int(nb.instr_start) + k]
			if ins.op == .If_Block {
				if ins.imm0 != INVALID_REG && !referenced[ins.imm0] {
					referenced[ins.imm0] = true
					emit_converted_block(fn, ins.imm0, &new_instrs, new_blocks)
					append(&work, ins.imm0)
				}
				if ins.imm1 != INVALID_REG && !referenced[ins.imm1] {
					referenced[ins.imm1] = true
					emit_converted_block(fn, ins.imm1, &new_instrs, new_blocks)
					append(&work, ins.imm1)
				}
			}
		}
	}

	delete(fn.instrs, allocator)
	delete(fn.blocks, allocator)
	fn.instrs = new_instrs[:]
	fn.blocks = new_blocks
	return true
}

// Compact dead instructions out of fn.instrs and remap block slices.
@(private)
compact_instrs :: proc(fn: ^Compiled_Function, allocator := context.allocator) {
	new_instrs := make([dynamic]SSA_Instr, 0, len(fn.instrs), allocator)
	new_blocks := make([]SSA_Block, len(fn.blocks), allocator)

	referenced := make([]bool, len(fn.blocks), allocator)
	defer delete(referenced)
	referenced[0] = true
	work := make([dynamic]u32, 0, len(fn.blocks), allocator)
	defer delete(work)
	append(&work, 0)

	for len(work) > 0 {
		bid := work[len(work) - 1]
		pop(&work)
		blk := fn.blocks[bid]
		out_start := u32(len(new_instrs))
		for k in 0 ..< int(blk.instr_len) {
			ins := fn.instrs[int(blk.instr_start) + k]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
				continue
			}
			append(&new_instrs, ins)
			if ins.op == .If_Block {
				if ins.imm0 != INVALID_REG && !referenced[ins.imm0] {
					referenced[ins.imm0] = true
					append(&work, ins.imm0)
				}
				if ins.imm1 != INVALID_REG && !referenced[ins.imm1] {
					referenced[ins.imm1] = true
					append(&work, ins.imm1)
				}
			}
		}
		new_blocks[bid] = SSA_Block{
			instr_start = out_start,
			instr_len   = u32(len(new_instrs)) - out_start,
		}
	}

	delete(fn.instrs, allocator)
	delete(fn.blocks, allocator)
	fn.instrs = new_instrs[:]
	fn.blocks = new_blocks
}

@(private)
init_identity_phys_regs :: proc(fn: ^Compiled_Function, allocator := context.allocator) {
	for &ins in fn.instrs {
		ins.phys_dst = ins.dst
		ins.phys_a = ins.a
		ins.phys_b = ins.b
		ins.phys_c = ins.c
	}
	if len(fn.extra_regs) > 0 {
		delete(fn.extra_phys, allocator)
		fn.extra_phys = make([]u32, len(fn.extra_regs), allocator)
		for r, i in fn.extra_regs {
			fn.extra_phys[i] = r
		}
	}
	if len(fn.merges) > 0 {
		delete(fn.phys_merge_dst, allocator)
		delete(fn.phys_merge_then, allocator)
		delete(fn.phys_merge_else, allocator)
		fn.phys_merge_dst  = make([]u32, len(fn.merges), allocator)
		fn.phys_merge_then = make([]u32, len(fn.merges), allocator)
		fn.phys_merge_else = make([]u32, len(fn.merges), allocator)
		for m, i in fn.merges {
			fn.phys_merge_dst[i]  = m.dst
			fn.phys_merge_then[i] = m.then_reg
			fn.phys_merge_else[i] = m.else_reg
		}
	}
	fn.num_phys_regs = fn.num_vregs
}

// Execution-preorder liveness & physical register slot allocator.
// Ensures 10k+ op unrolled programs reuse physical registers in L1 cache!
@(private)
alloc_physical_regs :: proc(fn: ^Compiled_Function, allocator := context.allocator) {
	nv := int(fn.num_vregs)
	if nv == 0 {
		fn.num_phys_regs = 0
		return
	}

	def_tick := make([]int, nv, allocator)
	last_use := make([]int, nv, allocator)
	defer {
		delete(def_tick)
		delete(last_use)
	}
	for i in 0 ..< nv {
		def_tick[i] = -1
		last_use[i] = -1
	}

	// Walk blocks in execution preorder to assign linear execution ticks.
	tick := 0
	record_liveness :: proc(fn: ^Compiled_Function, block_id: u32, def_tick, last_use: []int, tick: ^int) {
		blk := fn.blocks[block_id]
		start := int(blk.instr_start)
		end := start + int(blk.instr_len)
		for idx in start ..< end {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
				continue
			}
			t := tick^
			tick^ += 1

			if ins.a != INVALID_REG { last_use[ins.a] = max(last_use[ins.a], t) }
			if ins.b != INVALID_REG { last_use[ins.b] = max(last_use[ins.b], t) }
			if ins.c != INVALID_REG { last_use[ins.c] = max(last_use[ins.c], t) }
			if ins.op == .Dyn_Index || ins.op == .Dyn_Roll {
				for k in 0 ..< int(ins.extra_len) {
					r := fn.extra_regs[int(ins.extra_start) + k]
					if r != INVALID_REG { last_use[r] = max(last_use[r], t) }
				}
			}

			if ins.op == .If_Block {
				if ins.imm0 != INVALID_REG {
					record_liveness(fn, ins.imm0, def_tick, last_use, tick)
				}
				if ins.imm1 != INVALID_REG {
					record_liveness(fn, ins.imm1, def_tick, last_use, tick)
				}
				mt := tick^
				mt_after := mt + 1
				tick^ += 2
				if ins.a != INVALID_REG {
					last_use[ins.a] = max(last_use[ins.a], mt_after)
				}
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					m := fn.merges[ms + m_i]
					if m.then_reg != INVALID_REG { last_use[m.then_reg] = max(last_use[m.then_reg], mt_after) }
					if m.else_reg != INVALID_REG { last_use[m.else_reg] = max(last_use[m.else_reg], mt_after) }
					if def_tick[m.dst] < 0 { def_tick[m.dst] = mt }
					last_use[m.dst] = max(last_use[m.dst], mt_after)
				}
				continue
			}

			if ins.op == .Dyn_Roll {
				mt_after := t + 1
				tick^ += 1
				if ins.a != INVALID_REG { last_use[ins.a] = max(last_use[ins.a], mt_after) }
				if ins.b != INVALID_REG { last_use[ins.b] = max(last_use[ins.b], mt_after) }
				for k in 0 ..< int(ins.extra_len) {
					r := fn.extra_regs[int(ins.extra_start) + k]
					if r != INVALID_REG { last_use[r] = max(last_use[r], mt_after) }
				}
				ms := int(ins.imm0)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					m := fn.merges[ms + m_i]
					if def_tick[m.dst] < 0 { def_tick[m.dst] = t }
					last_use[m.dst] = max(last_use[m.dst], mt_after)
				}
				continue
			}

			if ins.dst != INVALID_REG {
				if def_tick[ins.dst] < 0 { def_tick[ins.dst] = t }
				last_use[ins.dst] = max(last_use[ins.dst], t)
			}
		}
	}

	record_liveness(fn, 0, def_tick, last_use, &tick)

	v2p := make([]u32, nv, allocator)
	vreg_bank := make([]u8, nv, allocator) // 0=Int/Bool, 1=FP, 2=Dyn
	defer {
		delete(v2p)
		delete(vreg_bank)
	}
	for i in 0 ..< nv {
		v2p[i] = INVALID_REG
	}
	for &ins in fn.instrs {
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
		if ins.op == .If_Block {
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				m := fn.merges[ms + m_i]
				if m.dst != INVALID_REG {
					vreg_bank[m.dst] = m.types == TYPE_SET_REAL ? 1 : ((m.types == TYPE_SET_INT || m.types == TYPE_SET_BOOL) ? 0 : 2)
				}
			}
			continue
		}
		if ins.op == .Dyn_Roll {
			ms := int(ins.imm0)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				m := fn.merges[ms + m_i]
				if m.dst != INVALID_REG { vreg_bank[m.dst] = 2 }
			}
			continue
		}
		if ins.dst != INVALID_REG {
			#partial switch ins.op {
			case .Const_Real, .Load_Input, .Cvr_Int,
			     .Trunc_Real, .Floor_Real, .Ceil_Real, .Round_Real,
			     .Add_F64, .Sub_F64, .Mul_F64, .Div_F64, .Neg_F64, .Abs_F64,
			     .Sqrt_F64, .Sin_F64, .Cos_F64, .Atan_F64, .Exp_F64, .Ln_F64, .Log_F64:
				vreg_bank[ins.dst] = 1
			case .Select:
				vreg_bank[ins.dst] = ins.res_type == TYPE_SET_REAL ? 1 : ((ins.res_type == TYPE_SET_INT || ins.res_type == TYPE_SET_BOOL) ? 0 : 2)
			case .Const_Int, .Const_Bool, .Cvi_Real,
			     .Add_I32, .Sub_I32, .Mul_I32, .Neg_I32, .Abs_I32,
			     .Idiv_I32, .Mod_I32, .And_I32, .Or_I32, .Xor_I32, .Not_I32, .Bitshift_I32,
			     .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32,
			     .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64,
			     .Eq_Bool, .Ne_Bool, .And_Bool, .Or_Bool, .Xor_Bool, .Not_Bool:
				vreg_bank[ins.dst] = 0
			case:
				vreg_bank[ins.dst] = 2
			}
		}
	}

	// Track end-tick and bank of each allocated physical register slot (strictly separating FP vs Int vs Dyn).
	phys_busy_until := make([dynamic]int, 0, 64, allocator)
	phys_bank := make([dynamic]u8, 0, 64, allocator)
	defer {
		delete(phys_busy_until)
		delete(phys_bank)
	}

	alloc_slot :: proc(phys_busy_until: ^[dynamic]int, phys_bank: ^[dynamic]u8, start_t, end_t: int, bank: u8) -> u32 {
		for p_i in 0 ..< len(phys_busy_until^) {
			if phys_busy_until^[p_i] <= start_t && phys_bank^[p_i] == bank {
				phys_busy_until^[p_i] = end_t
				return u32(p_i)
			}
		}
		p := u32(len(phys_busy_until^))
		append(phys_busy_until, end_t)
		append(phys_bank, bank)
		return p
	}

	assign_block :: proc(
		fn: ^Compiled_Function,
		block_id: u32,
		v2p: []u32,
		vreg_bank: []u8,
		def_tick, last_use: []int,
		phys_busy_until: ^[dynamic]int,
		phys_bank: ^[dynamic]u8,
	) {
		blk := fn.blocks[block_id]
		start := int(blk.instr_start)
		end := start + int(blk.instr_len)
		for idx in start ..< end {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
				continue
			}
			if ins.op == .If_Block {
				if ins.imm0 != INVALID_REG {
					assign_block(fn, ins.imm0, v2p, vreg_bank, def_tick, last_use, phys_busy_until, phys_bank)
				}
				if ins.imm1 != INVALID_REG {
					assign_block(fn, ins.imm1, v2p, vreg_bank, def_tick, last_use, phys_busy_until, phys_bank)
				}
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					m := fn.merges[ms + m_i]
					if v2p[m.dst] == INVALID_REG && ins.imm1 == INVALID_REG && m.else_reg != INVALID_REG {
						pe := v2p[m.else_reg]
						if pe != INVALID_REG &&
						   phys_bank[pe] == vreg_bank[m.dst] &&
						   last_use[m.else_reg] <= def_tick[m.dst] + 1 &&
						   phys_busy_until[pe] <= last_use[m.else_reg] {
							safe := m.then_reg == INVALID_REG || v2p[m.then_reg] != pe
							if safe {
								for o_i in 0 ..< ml {
									if o_i == m_i { continue }
									om := fn.merges[ms + o_i]
									if (om.else_reg != INVALID_REG && v2p[om.else_reg] == pe) ||
									   (om.then_reg != INVALID_REG && v2p[om.then_reg] == pe) {
										safe = false
										break
									}
								}
							}
							if safe {
								v2p[m.dst] = pe
								phys_busy_until[pe] = max(phys_busy_until[pe], last_use[m.dst])
							}
						}
					}
					if v2p[m.dst] == INVALID_REG {
						v2p[m.dst] = alloc_slot(phys_busy_until, phys_bank, def_tick[m.dst], last_use[m.dst], vreg_bank[m.dst])
					}
				}
				continue
			}
			if ins.op == .Dyn_Roll {
				ms := int(ins.imm0)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					m := fn.merges[ms + m_i]
					if v2p[m.dst] == INVALID_REG {
						v2p[m.dst] = alloc_slot(phys_busy_until, phys_bank, def_tick[m.dst], last_use[m.dst], vreg_bank[m.dst])
					}
				}
				continue
			}
			if ins.dst != INVALID_REG && v2p[ins.dst] == INVALID_REG {
				v2p[ins.dst] = alloc_slot(phys_busy_until, phys_bank, def_tick[ins.dst], last_use[ins.dst], vreg_bank[ins.dst])
			}
		}
	}

	assign_block(fn, 0, v2p, vreg_bank, def_tick, last_use, &phys_busy_until, &phys_bank)

	// Rewrite instructions & extra tables with physical register indices
	for &ins in fn.instrs {
		ins.phys_dst = ins.dst != INVALID_REG ? v2p[ins.dst] : INVALID_REG
		ins.phys_a   = ins.a   != INVALID_REG ? v2p[ins.a]   : INVALID_REG
		ins.phys_b   = ins.b   != INVALID_REG ? v2p[ins.b]   : INVALID_REG
		ins.phys_c   = ins.c   != INVALID_REG ? v2p[ins.c]   : INVALID_REG
	}

	delete(fn.extra_phys, allocator)
	if len(fn.extra_regs) > 0 {
		fn.extra_phys = make([]u32, len(fn.extra_regs), allocator)
		for r, i in fn.extra_regs {
			fn.extra_phys[i] = r != INVALID_REG ? v2p[r] : INVALID_REG
		}
	} else {
		fn.extra_phys = nil
	}

	delete(fn.phys_merge_dst, allocator)
	delete(fn.phys_merge_then, allocator)
	delete(fn.phys_merge_else, allocator)
	if len(fn.merges) > 0 {
		fn.phys_merge_dst  = make([]u32, len(fn.merges), allocator)
		fn.phys_merge_then = make([]u32, len(fn.merges), allocator)
		fn.phys_merge_else = make([]u32, len(fn.merges), allocator)
		for m, i in fn.merges {
			fn.phys_merge_dst[i]  = m.dst      != INVALID_REG ? v2p[m.dst]      : INVALID_REG
			fn.phys_merge_then[i] = m.then_reg != INVALID_REG ? v2p[m.then_reg] : INVALID_REG
			fn.phys_merge_else[i] = m.else_reg != INVALID_REG ? v2p[m.else_reg] : INVALID_REG
		}
	} else {
		fn.phys_merge_dst = nil
		fn.phys_merge_then = nil
		fn.phys_merge_else = nil
	}

	fn.num_phys_regs = u32(len(phys_busy_until))
}

@(private)
count_live_instrs :: proc(fn: ^Compiled_Function) -> int {
	cnt := 0
	for &ins in fn.instrs {
		if (ins.flags & SSA_FLAG_DEAD) == 0 && ins.op != .Nop {
			cnt += 1
		}
	}
	return cnt
}

@(private)
// Promote ambiguous `Int|Real` (TYPE_SET_NUMERIC) merges and ops to pure `Real` (`*_F64`)
// whenever no downstream consumer distinguishes `Int` from `Real` (idiv/mod/bitwise/bitshift/dyn_index/dyn_roll).
promote_numeric_dyn_pass :: proc(fn: ^Compiled_Function, vregs: ^[dynamic]VReg_Info, allocator := context.allocator) -> bool {
	// Quick check if any Dyn_* or TYPE_SET_NUMERIC merge exists
	has_candidate := false
	for &ins in fn.instrs {
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
		if ins.op == .If_Block {
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				m := fn.merges[ms + m_i]
				if m.types == TYPE_SET_NUMERIC { has_candidate = true; break }
			}
			if has_candidate { break }
		} else if ins.op == .Select && ins.res_type == TYPE_SET_NUMERIC {
			has_candidate = true; break
		} else if ins.op >= .Add_Int_Checked && ins.op <= .Abs_Int_Checked {
			has_candidate = true; break
		} else if ins.op >= .Dyn_Add && ins.op <= .Dyn_Ge {
			has_candidate = true; break
		}
	}
	if !has_candidate {
		return false
	}

	nv := int(fn.num_vregs)
	needs_int := make([]bool, max(nv, 1), allocator)
	defer delete(needs_int)

	mark_int_needs :: proc(fn: ^Compiled_Function, block_id: u32, needs_int: []bool) {
		blk := fn.blocks[block_id]
		start := int(blk.instr_start)
		end := start + int(blk.instr_len)
		for idx := end - 1; idx >= start; idx -= 1 {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
				continue
			}
			if ins.op == .If_Block {
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					m := fn.merges[ms + m_i]
					if m.dst != INVALID_REG && needs_int[m.dst] {
						if m.then_reg != INVALID_REG { needs_int[m.then_reg] = true }
						if m.else_reg != INVALID_REG { needs_int[m.else_reg] = true }
					}
				}
				if ins.imm1 != INVALID_REG { mark_int_needs(fn, ins.imm1, needs_int) }
				if ins.imm0 != INVALID_REG { mark_int_needs(fn, ins.imm0, needs_int) }
				continue
			}

			#partial switch ins.op {
			case .Cvr_Int,
			     .Add_I32, .Sub_I32, .Mul_I32, .Neg_I32, .Abs_I32,
			     .Idiv_I32, .Mod_I32, .And_I32, .Or_I32, .Xor_I32, .Not_I32, .Bitshift_I32,
			     .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32,
			     .Dyn_Idiv, .Dyn_Mod, .Dyn_And, .Dyn_Or, .Dyn_Xor, .Dyn_Not, .Dyn_Bitshift:
				if ins.a != INVALID_REG { needs_int[ins.a] = true }
				if ins.b != INVALID_REG { needs_int[ins.b] = true }
			case .Add_Int_Checked, .Sub_Int_Checked, .Mul_Int_Checked, .Neg_Int_Checked, .Abs_Int_Checked:
				if ins.dst != INVALID_REG && needs_int[ins.dst] {
					if ins.a != INVALID_REG { needs_int[ins.a] = true }
					if ins.b != INVALID_REG { needs_int[ins.b] = true }
				}
			case .Dyn_Index:
				if ins.a != INVALID_REG { needs_int[ins.a] = true }
				for k in 0 ..< int(ins.extra_len) {
					r := fn.extra_regs[int(ins.extra_start) + k]
					if r != INVALID_REG { needs_int[r] = true }
				}
			case .Dyn_Roll:
				if ins.a != INVALID_REG { needs_int[ins.a] = true }
				if ins.b != INVALID_REG { needs_int[ins.b] = true }
				for k in 0 ..< int(ins.extra_len) {
					r := fn.extra_regs[int(ins.extra_start) + k]
					if r != INVALID_REG { needs_int[r] = true }
				}
				ms := int(ins.imm0)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					m := fn.merges[ms + m_i]
					if m.dst != INVALID_REG && needs_int[m.dst] {
						for k in 0 ..< int(ins.extra_len) {
							r := fn.extra_regs[int(ins.extra_start) + k]
							if r != INVALID_REG { needs_int[r] = true }
						}
						break
					}
				}
			case .Select:
				if ins.dst != INVALID_REG && needs_int[ins.dst] {
					if ins.b != INVALID_REG { needs_int[ins.b] = true }
					if ins.c != INVALID_REG { needs_int[ins.c] = true }
				}
			case .Dyn_Add, .Dyn_Sub, .Dyn_Mul, .Dyn_Neg, .Dyn_Abs,
			     .Dyn_Floor, .Dyn_Ceil, .Dyn_Round, .Dyn_Trunc:
				if ins.dst != INVALID_REG && needs_int[ins.dst] {
					if ins.a != INVALID_REG { needs_int[ins.a] = true }
					if ins.b != INVALID_REG { needs_int[ins.b] = true }
				}
			}
		}
	}

	mark_int_needs(fn, 0, needs_int)

	// Rebuild blocks inserting Cvr_Int where Int flows into a promoted Real slot/op
	new_instrs := make([dynamic]SSA_Instr, 0, len(fn.instrs) + 32, allocator)
	new_blocks := make([]SSA_Block, len(fn.blocks), allocator)
	did_change := false

	alloc_cvr_to :: proc(
		fn: ^Compiled_Function,
		vregs: ^[dynamic]VReg_Info,
		out: ^[dynamic]SSA_Instr,
		src: Reg_ID,
	) -> Reg_ID {
		if src == INVALID_REG { return src }
		if vregs^[src].types == TYPE_SET_REAL { return src }
		if vregs^[src].types != TYPE_SET_INT { return src }
		nr := fn.num_vregs
		fn.num_vregs += 1
		append(vregs, VReg_Info{
			alias      = INVALID_REG,
			types      = TYPE_SET_REAL,
			has_range  = vregs^[src].has_range,
			min_val    = vregs^[src].min_val,
			max_val    = vregs^[src].max_val,
			is_int_val = true,
		})
		append(out, SSA_Instr{
			op       = .Cvr_Int,
			res_type = TYPE_SET_REAL,
			dst      = nr,
			a        = src,
			b        = INVALID_REG,
			c        = INVALID_REG,
		})
		return nr
	}

	// Track which block defined each vreg so outer-scope branch values convert before If_Block
	def_blk := make([]u32, max(nv, 1), allocator)
	defer delete(def_blk)
	for i in 0 ..< len(def_blk) { def_blk[i] = INVALID_REG }
	for b_id in 0 ..< len(fn.blocks) {
		blk := fn.blocks[b_id]
		for k in 0 ..< int(blk.instr_len) {
			ins := fn.instrs[int(blk.instr_start) + k]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
			if ins.op == .If_Block {
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					m := fn.merges[ms + m_i]
					if m.dst != INVALID_REG && int(m.dst) < len(def_blk) { def_blk[m.dst] = u32(b_id) }
				}
			} else if ins.dst != INVALID_REG && int(ins.dst) < len(def_blk) {
				def_blk[ins.dst] = u32(b_id)
			}
		}
	}

	Pending_Merge_Conv :: struct {
		merge_idx: int,
		is_then:   bool,
		orig_reg:  Reg_ID,
	}

	pending_per_blk := make([][dynamic]Pending_Merge_Conv, len(fn.blocks), allocator)
	defer {
		for &lst in pending_per_blk { delete(lst) }
		delete(pending_per_blk)
	}

	referenced := make([]bool, len(fn.blocks), allocator)
	defer delete(referenced)
	work := make([dynamic]u32, 0, len(fn.blocks), allocator)
	defer delete(work)

	referenced[0] = true
	append(&work, 0)

	// Process in BFS/top-down order from root block 0 so every parent records
	// any needed branch-exit Cvr_Int conversions before its child block is emitted.
	for wi := 0; wi < len(work); wi += 1 {
		block_id := work[wi]
		blk := fn.blocks[block_id]
		start := int(blk.instr_start)
		end := start + int(blk.instr_len)
		out_start := u32(len(new_instrs))

		for idx in start ..< end {
			ins := fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
				continue
			}
			if ins.a != INVALID_REG { ins.a = resolve_alias(vregs^[:], ins.a) }
			if ins.b != INVALID_REG { ins.b = resolve_alias(vregs^[:], ins.b) }
			if ins.c != INVALID_REG { ins.c = resolve_alias(vregs^[:], ins.c) }

			if ins.op == .If_Block {
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					m_global := ms + m_i
					m := &fn.merges[m_global]
					if m.then_reg != INVALID_REG { m.then_reg = resolve_alias(vregs^[:], m.then_reg) }
					if m.else_reg != INVALID_REG { m.else_reg = resolve_alias(vregs^[:], m.else_reg) }
					if m.types == TYPE_SET_NUMERIC && int(m.dst) < len(needs_int) && !needs_int[m.dst] {
						if m.then_reg != INVALID_REG && vregs^[m.then_reg].types == TYPE_SET_INT {
							if ins.imm0 != INVALID_REG && int(m.then_reg) < len(def_blk) && def_blk[m.then_reg] == ins.imm0 {
								append(&pending_per_blk[ins.imm0], Pending_Merge_Conv{merge_idx = m_global, is_then = true, orig_reg = m.then_reg})
							} else {
								m.then_reg = alloc_cvr_to(fn, vregs, &new_instrs, m.then_reg)
							}
						}
						if m.else_reg != INVALID_REG && vregs^[m.else_reg].types == TYPE_SET_INT {
							if ins.imm1 != INVALID_REG && int(m.else_reg) < len(def_blk) && def_blk[m.else_reg] == ins.imm1 {
								append(&pending_per_blk[ins.imm1], Pending_Merge_Conv{merge_idx = m_global, is_then = false, orig_reg = m.else_reg})
							} else {
								m.else_reg = alloc_cvr_to(fn, vregs, &new_instrs, m.else_reg)
							}
						}
						m.types = TYPE_SET_REAL
						vregs^[m.dst].types = TYPE_SET_REAL
						did_change = true
					}
				}
				append(&new_instrs, ins)
				if ins.imm0 != INVALID_REG && !referenced[ins.imm0] {
					referenced[ins.imm0] = true
					append(&work, ins.imm0)
				}
				if ins.imm1 != INVALID_REG && !referenced[ins.imm1] {
					referenced[ins.imm1] = true
					append(&work, ins.imm1)
				}
				continue
			}

			// Promote Select / Int_Checked / Dyn_* when safe
			if ins.dst != INVALID_REG && int(ins.dst) < len(needs_int) && !needs_int[ins.dst] {
				if ins.op == .Select && ins.res_type == TYPE_SET_NUMERIC && ins.b != INVALID_REG && ins.c != INVALID_REG && vregs^[ins.b].types <= TYPE_SET_NUMERIC && vregs^[ins.c].types <= TYPE_SET_NUMERIC {
					ins.b = alloc_cvr_to(fn, vregs, &new_instrs, ins.b)
					ins.c = alloc_cvr_to(fn, vregs, &new_instrs, ins.c)
					if vregs^[ins.b].types == TYPE_SET_REAL && vregs^[ins.c].types == TYPE_SET_REAL {
						ins.res_type = TYPE_SET_REAL
						vregs^[ins.dst].types = TYPE_SET_REAL
						did_change = true
					}
				} else if ins.op >= .Add_Int_Checked && ins.op <= .Abs_Int_Checked {
					ins.a = alloc_cvr_to(fn, vregs, &new_instrs, ins.a)
					if ins.b != INVALID_REG { ins.b = alloc_cvr_to(fn, vregs, &new_instrs, ins.b) }
					#partial switch ins.op {
					case .Add_Int_Checked: ins.op = .Add_F64; ins.flags |= SSA_FLAG_CAN_TRAP
					case .Sub_Int_Checked: ins.op = .Sub_F64; ins.flags |= SSA_FLAG_CAN_TRAP
					case .Mul_Int_Checked: ins.op = .Mul_F64; ins.flags |= SSA_FLAG_CAN_TRAP
					case .Neg_Int_Checked: ins.op = .Neg_F64
					case .Abs_Int_Checked: ins.op = .Abs_F64
					}
					ins.res_type = TYPE_SET_REAL
					vregs^[ins.dst].types = TYPE_SET_REAL
					did_change = true
				} else if ins.op >= .Dyn_Add && ins.op <= .Dyn_Ge {
					a_ok := ins.a != INVALID_REG && vregs^[ins.a].types <= TYPE_SET_NUMERIC
					b_ok := ins.b == INVALID_REG || vregs^[ins.b].types <= TYPE_SET_NUMERIC
					can_promote := a_ok && b_ok
					#partial switch ins.op {
					case .Dyn_Idiv, .Dyn_Mod, .Dyn_And, .Dyn_Or, .Dyn_Xor, .Dyn_Not, .Dyn_Bitshift, .Dyn_Check_Bool:
						can_promote = false
					}
					if can_promote {
						ins.a = alloc_cvr_to(fn, vregs, &new_instrs, ins.a)
						if ins.b != INVALID_REG { ins.b = alloc_cvr_to(fn, vregs, &new_instrs, ins.b) }
						a_real := vregs^[ins.a].types == TYPE_SET_REAL
						b_real := ins.b == INVALID_REG || vregs^[ins.b].types == TYPE_SET_REAL
						if a_real && b_real {
							#partial switch ins.op {
							case .Dyn_Add:   ins.op = .Add_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Sub:   ins.op = .Sub_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Mul:   ins.op = .Mul_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Div:   ins.op = .Div_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Neg:   ins.op = .Neg_F64; ins.flags = 0; ins.res_type = TYPE_SET_REAL
							case .Dyn_Abs:   ins.op = .Abs_F64; ins.flags = 0; ins.res_type = TYPE_SET_REAL
							case .Dyn_Floor: ins.op = .Floor_Real; ins.flags = 0; ins.res_type = TYPE_SET_REAL
							case .Dyn_Ceil:  ins.op = .Ceil_Real; ins.flags = 0; ins.res_type = TYPE_SET_REAL
							case .Dyn_Round: ins.op = .Round_Real; ins.flags = 0; ins.res_type = TYPE_SET_REAL
							case .Dyn_Trunc: ins.op = .Trunc_Real; ins.flags = 0; ins.res_type = TYPE_SET_REAL
							case .Dyn_Cvr:   vregs^[ins.dst].alias = ins.a; vregs^[ins.dst].types = TYPE_SET_REAL; ins.op = .Nop; ins.flags = SSA_FLAG_DEAD
							case .Dyn_Cvi:   ins.op = .Cvi_Real; ins.res_type = TYPE_SET_INT
							case .Dyn_Sqrt:  ins.op = .Sqrt_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Sin:   ins.op = .Sin_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Cos:   ins.op = .Cos_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Atan:  ins.op = .Atan_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Exp:   ins.op = .Exp_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Ln:    ins.op = .Ln_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Log:   ins.op = .Log_F64; ins.res_type = TYPE_SET_REAL
							case .Dyn_Eq:    ins.op = .Eq_F64; ins.flags = 0; ins.res_type = TYPE_SET_BOOL
							case .Dyn_Ne:    ins.op = .Ne_F64; ins.flags = 0; ins.res_type = TYPE_SET_BOOL
							case .Dyn_Lt:    ins.op = .Lt_F64; ins.flags = 0; ins.res_type = TYPE_SET_BOOL
							case .Dyn_Le:    ins.op = .Le_F64; ins.flags = 0; ins.res_type = TYPE_SET_BOOL
							case .Dyn_Gt:    ins.op = .Gt_F64; ins.flags = 0; ins.res_type = TYPE_SET_BOOL
							case .Dyn_Ge:    ins.op = .Ge_F64; ins.flags = 0; ins.res_type = TYPE_SET_BOOL
							}
							if ins.op != .Nop {
								vregs^[ins.dst].types = ins.res_type
							}
							did_change = true
						}
					}
				}
			} else if ins.op == .Output_Store && (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				if ins.a != INVALID_REG && vregs^[ins.a].types <= TYPE_SET_NUMERIC {
					ins.a = alloc_cvr_to(fn, vregs, &new_instrs, ins.a)
					if vregs^[ins.a].types == TYPE_SET_REAL {
						ins.flags &~= SSA_FLAG_CAN_TRAP
						did_change = true
					}
				}
			}

			append(&new_instrs, ins)
		}

		for pm in pending_per_blk[block_id] {
			nr := alloc_cvr_to(fn, vregs, &new_instrs, pm.orig_reg)
			if pm.is_then {
				fn.merges[pm.merge_idx].then_reg = nr
			} else {
				fn.merges[pm.merge_idx].else_reg = nr
			}
			did_change = true
		}

		new_blocks[block_id] = SSA_Block{
			instr_start = out_start,
			instr_len   = u32(len(new_instrs)) - out_start,
		}
	}

	if !did_change {
		delete(new_instrs)
		delete(new_blocks)
		return false
	}

	delete(fn.instrs, allocator)
	delete(fn.blocks, allocator)
	fn.instrs = new_instrs[:]
	fn.blocks = new_blocks
	resolve_fn_aliases(fn, vregs^[:])
	return true
}

@(private)
optimize_ssa :: proc(fn: ^Compiled_Function, allocator := context.allocator) {
	nv := max(int(fn.num_vregs), 1)
	vregs := make([dynamic]VReg_Info, nv, nv, allocator)
	def_idx := make([dynamic]int, nv, nv, allocator)
	defer {
		delete(vregs)
		delete(def_idx)
	}
	for i in 0 ..< nv {
		vregs[i].alias = INVALID_REG
		def_idx[i] = -1
	}

	cse_map := make(map[CSE_Key]Reg_ID, 64, allocator)
	defer delete(cse_map)

	settled := false
	for _ in 0 ..< 16 {
		clear(&cse_map)
		if len(vregs) > len(def_idx) {
			resize(&def_idx, len(vregs))
		}
		for i in 0 ..< len(def_idx) {
			def_idx[i] = -1
		}
		changed := false
		simplify_block(fn, 0, vregs[:], def_idx[:], &cse_map, &changed, allocator)
		resolve_fn_aliases(fn, vregs[:])
		if promote_numeric_dyn_pass(fn, &vregs, allocator) {
			changed = true
		}
		dce_pass(fn, vregs[:], allocator)
		if if_convert_blocks(fn, allocator) {
			changed = true
		}
		if !changed {
			settled = true
			break
		}
	}

	// Ensure final simplify + alias rewrite + DCE cleanup runs if the loop reached its iteration cap.
	if !settled {
		clear(&cse_map)
		if len(vregs) > len(def_idx) {
			resize(&def_idx, len(vregs))
		}
		for i in 0 ..< len(def_idx) {
			def_idx[i] = -1
		}
		final_changed := false
		simplify_block(fn, 0, vregs[:], def_idx[:], &cse_map, &final_changed, allocator)
		resolve_fn_aliases(fn, vregs[:])
		_ = promote_numeric_dyn_pass(fn, &vregs, allocator)
		dce_pass(fn, vregs[:], allocator)
	}

	resolve_fn_aliases(fn, vregs[:])
	compact_instrs(fn, allocator)
	alloc_physical_regs(fn, allocator)
}
