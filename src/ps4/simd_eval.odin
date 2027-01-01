package haydee_ps4

import "core:simd"

@(private)
Vf64 :: simd.f64x4
@(private)
Vu64 :: simd.u64x4
@(private)
Vi32 :: simd.i32x4
@(private)
Vu32 :: simd.u32x4

@(private)
ALL_ONES_U64 :: max(u64)
@(private)
ALL_ONES_U32 :: max(u32)

@(private)
vi32_to_vf64 :: #force_inline proc "contextless" (v: Vi32) -> Vf64 {
	a := simd.to_array(v)
	return simd.from_array([4]f64{f64(a[0]), f64(a[1]), f64(a[2]), f64(a[3])})
}

@(private)
vf64_trunc_to_vi32 :: #force_inline proc "contextless" (v: Vf64) -> Vi32 {
	a := simd.to_array(v)
	return simd.from_array([4]i32{i32(a[0]), i32(a[1]), i32(a[2]), i32(a[3])})
}

@(private)
u32_mask_to_u64 :: #force_inline proc "contextless" (m: Vu32) -> Vu64 {
	a := simd.to_array(m)
	return simd.from_array([4]u64{
		a[0] != 0 ? ALL_ONES_U64 : 0,
		a[1] != 0 ? ALL_ONES_U64 : 0,
		a[2] != 0 ? ALL_ONES_U64 : 0,
		a[3] != 0 ? ALL_ONES_U64 : 0,
	})
}

@(private)
u64_mask_to_u32 :: #force_inline proc "contextless" (m: Vu64) -> Vu32 {
	a := simd.to_array(m)
	return simd.from_array([4]u32{
		a[0] != 0 ? ALL_ONES_U32 : 0,
		a[1] != 0 ? ALL_ONES_U32 : 0,
		a[2] != 0 ? ALL_ONES_U32 : 0,
		a[3] != 0 ? ALL_ONES_U32 : 0,
	})
}

@(private)
simd_is_finite_f64 :: #force_inline proc "contextless" (v: Vf64) -> Vu64 {
	EXP_MASK :: u64(0x7FF0_0000_0000_0000)
	bits := simd.to_bits(v)
	exp := simd.bit_and(bits, Vu64(EXP_MASK))
	return simd.lanes_ne(exp, Vu64(EXP_MASK))
}

@(private)
simd_round_f64 :: #force_inline proc "contextless" (x: Vf64) -> Vf64 {
	abs_x := simd.abs(x)
	small := simd.lanes_lt(abs_x, Vf64(F64_EXACT_INT_BOUND))
	f := simd.floor(x)
	diff := simd.sub(x, f)
	up := simd.lanes_ge(diff, Vf64(0.5))
	rounded := simd.select(up, simd.add(f, Vf64(1.0)), f)
	return simd.select(small, rounded, x)
}

@(private)
simd_bitshift_i32 :: #force_inline proc "contextless" (val, shift: Vi32) -> Vi32 {
	ua := transmute(Vu32)val
	shl_amt := transmute(Vu32)simd.clamp(shift, Vi32(0), Vi32(31))
	l_res := simd.shl(ua, shl_amt)

	// Clamp before negating so MIN_I32 never overflows
	neg_shift := simd.neg(simd.clamp(shift, Vi32(-31), Vi32(0)))
	shr_amt := transmute(Vu32)neg_shift
	r_res := simd.shr(ua, shr_amt)

	in_l := simd.bit_and(simd.lanes_gt(shift, Vi32(0)), simd.lanes_lt(shift, Vi32(32)))
	in_r := simd.bit_and(simd.lanes_lt(shift, Vi32(0)), simd.lanes_gt(shift, Vi32(-32)))
	is_z := simd.lanes_eq(shift, Vi32(0))
	res := simd.select(is_z, ua, simd.select(in_l, l_res, simd.select(in_r, r_res, Vu32(0))))
	return transmute(Vi32)res
}

@(private)
extract_slot_val :: #force_inline proc "contextless" (slot: ^Simd_Slot, types: Static_Type_Set, lane: int) -> Value {
	f_arr := simd.to_array(slot.f)
	i_arr := simd.to_array(slot.i)
	m_arr := simd.to_array(slot.mask)
	if types == TYPE_SET_INT {
		return val_int(i_arr[lane])
	}
	if types == TYPE_SET_REAL {
		return val_real(f_arr[lane])
	}
	if types == TYPE_SET_BOOL {
		return val_bool(m_arr[lane] != 0)
	}
	k := slot.kinds[lane]
	switch k {
	case .Int:  return val_int(i_arr[lane])
	case .Real: return val_real(f_arr[lane])
	case .Bool: return val_bool(m_arr[lane] != 0)
	}
	return val_real(f_arr[lane])
}

@(private)
store_slot_val :: #force_inline proc "contextless" (slot: ^Simd_Slot, lane: int, v: Value) {
	slot.kinds[lane] = v.kind
	switch v.kind {
	case .Int:
		slot.i = simd.replace(slot.i, uint(lane), v.i)
		slot.f = simd.replace(slot.f, uint(lane), f64(v.i))
		slot.mask = simd.replace(slot.mask, uint(lane), 0)
	case .Real:
		slot.f = simd.replace(slot.f, uint(lane), v.r)
		slot.mask = simd.replace(slot.mask, uint(lane), 0)
	case .Bool:
		slot.mask = simd.replace(slot.mask, uint(lane), v.b ? ALL_ONES_U64 : 0)
	}
}

@(private)
Simd_Exec_Frame :: struct {
	block_id:    u32,
	ip:          u32,
	end_ip:      u32,
	saved_active: Vu64,
	cond_mask:   Vu64,
	if_instr:    u32,
	phase:       u8, // 0: running block, 1: running then (need else next), 2: running else (need merge next)
}

@(private)
record_lane_failure :: proc "contextless" (
	bad_mask: Vu64,
	err: Eval_Error,
	active: ^Vu64,
	lane_errs: ^[SIMD_LANES]Eval_Error,
	first_err: ^Eval_Error,
	collect_per_lane: bool,
) -> bool {
	bits := simd.extract_msbs(bad_mask)
	if bits == {} {
		return false
	}
	for l in 0 ..< SIMD_LANES {
		if l in bits {
			if lane_errs[l] == .None {
				lane_errs[l] = err
			}
			if first_err^ == .None {
				first_err^ = err
			}
		}
	}
	if !collect_per_lane {
		return true
	}
	active^ = simd.bit_and_not(active^, bad_mask)
	return simd.extract_msbs(active^) == {}
}

@(private)
eval_4_lanes :: proc(
	fn: ^Compiled_Function,
	regs: []Simd_Slot,
	dyn_buf: []Simd_Slot,
	in_vecs: []Vf64,
	out_vecs: []Vf64,
	init_active: Vu64,
	lane_errs: ^[SIMD_LANES]Eval_Error,
	collect_per_lane: bool,
) -> Eval_Error {
	active := init_active
	if simd.extract_msbs(active) == {} {
		return .None
	}

	first_err: Eval_Error = .None

	// Validate inputs finite on active lanes & clamp to Domain if enabled
	for ch in 0 ..< fn.num_inputs {
		v := in_vecs[ch]
		fin := simd_is_finite_f64(v)
		bad := simd.bit_and_not(active, fin)
		if simd.extract_msbs(bad) != {} {
			if record_lane_failure(bad, .Non_Finite_Input, &active, lane_errs, &first_err, collect_per_lane) {
				return first_err
			}
		}
		if fn.clamp_inputs {
			lo := Vf64(fn.domain[2*ch])
			hi := Vf64(fn.domain[2*ch + 1])
			in_vecs[ch] = simd.clamp(v, lo, hi)
		}
	}

	frames: [DEFAULT_MAX_PROC_DEPTH + 4]Simd_Exec_Frame
	root := fn.blocks[0]
	frames[0] = Simd_Exec_Frame{
		block_id     = 0,
		ip           = root.instr_start,
		end_ip       = root.instr_start + root.instr_len,
		saved_active = active,
		phase        = 0,
	}
	sp := 1

	for sp > 0 {
		fr := &frames[sp - 1]
		if fr.ip >= fr.end_ip {
			if sp == 1 {
				sp = 0
				break
			}
			// Returning from then or else block of parent frame's If_Block
			parent := &frames[sp - 2]
			if_ins := &fn.instrs[parent.if_instr]
			if parent.phase == 1 {
				// Finished then_block; try else_block if non-empty and any lane active in else
				else_active := simd.bit_and_not(parent.saved_active, parent.cond_mask)
				if if_ins.imm1 != INVALID_REG && simd.extract_msbs(else_active) != {} {
					eb := fn.blocks[if_ins.imm1]
					parent.phase = 2
					fr.block_id = if_ins.imm1
					fr.ip = eb.instr_start
					fr.end_ip = eb.instr_start + eb.instr_len
					active = else_active
					continue
				}
			}
			// Finished both branches (or else skipped): merge values using parent.cond_mask
			sp -= 1
			// Recompute active surviving outer lanes: parent.saved_active minus any lane that failed
			if collect_per_lane {
				surv := parent.saved_active
				for l in 0 ..< SIMD_LANES {
					if lane_errs[l] != .None {
						surv = simd.replace(surv, uint(l), 0)
					}
				}
				active = surv
			} else {
				active = parent.saved_active
			}
			parent.phase = 0
			ms := int(if_ins.extra_start)
			ml := int(if_ins.extra_len)
			cond_m := parent.cond_mask
			for m_i in 0 ..< ml {
				idx_m := ms + m_i
				pd := fn.phys_merge_dst[idx_m]
				pt := fn.phys_merge_then[idx_m]
				pe := fn.phys_merge_else[idx_m]
				t_slot := &regs[pt]
				e_slot := &regs[pe]
				d_slot := &regs[pd]
				d_slot.f = simd.select(cond_m, t_slot.f, e_slot.f)
				d_slot.i = simd.select(cond_m, t_slot.i, e_slot.i)
				d_slot.mask = simd.select(cond_m, t_slot.mask, e_slot.mask)
				m_types := fn.merges[idx_m].types
				if m_types != TYPE_SET_INT && m_types != TYPE_SET_REAL && m_types != TYPE_SET_BOOL {
					c_arr := simd.to_array(cond_m)
					for l in 0 ..< SIMD_LANES {
						if c_arr[l] != 0 {
							d_slot.kinds[l] = t_slot.kinds[l]
						} else {
							d_slot.kinds[l] = e_slot.kinds[l]
						}
					}
				} else {
					k: Val_Kind = .Real
					if m_types == TYPE_SET_INT { k = .Int }
					if m_types == TYPE_SET_BOOL { k = .Bool }
					for l in 0 ..< SIMD_LANES {
						d_slot.kinds[l] = k
					}
				}
			}
			continue
		}

		ip := fr.ip
		fr.ip += 1
		ins := &fn.instrs[ip]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}

		switch ins.op {
		case .Nop:
			// skipped

		case .Const_Int:
			d := &regs[ins.phys_dst]
			d.i = Vi32(ins.imm_i32)
			d.kinds = {.Int, .Int, .Int, .Int}

		case .Const_Real:
			d := &regs[ins.phys_dst]
			d.f = Vf64(ins.imm_f64)
			d.kinds = {.Real, .Real, .Real, .Real}

		case .Const_Bool:
			d := &regs[ins.phys_dst]
			d.mask = Vu64(ins.imm_bool ? ALL_ONES_U64 : 0)
			d.kinds = {.Bool, .Bool, .Bool, .Bool}

		case .Load_Input:
			d := &regs[ins.phys_dst]
			d.f = in_vecs[ins.imm0]
			d.kinds = {.Real, .Real, .Real, .Real}

		case .Cvi_Real:
			a := &regs[ins.phys_a]
			d := &regs[ins.phys_dst]
			t := simd.trunc(a.f)
			in_lo := simd.lanes_ge(t, Vf64(MIN_I32_F64))
			in_hi := simd.lanes_le(t, Vf64(MAX_I32_F64))
			ok := simd.bit_and(in_lo, in_hi)
			bad := simd.bit_and_not(active, ok)
			if simd.extract_msbs(bad) != {} {
				if record_lane_failure(bad, .Range_Check_Error, &active, lane_errs, &first_err, collect_per_lane) {
					if !collect_per_lane || sp == 1 { return first_err }
					fr.ip = fr.end_ip
					continue
				}
			}
			safe_t := simd.select(active, t, Vf64(0.0))
			d.i = vf64_trunc_to_vi32(safe_t)
			d.kinds = {.Int, .Int, .Int, .Int}

		case .Cvr_Int:
			a := &regs[ins.phys_a]
			d := &regs[ins.phys_dst]
			d.f = vi32_to_vf64(a.i)
			d.kinds = {.Real, .Real, .Real, .Real}

		case .Trunc_Real:
			regs[ins.phys_dst].f = simd.trunc(regs[ins.phys_a].f)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Floor_Real:
			regs[ins.phys_dst].f = simd.floor(regs[ins.phys_a].f)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Ceil_Real:
			regs[ins.phys_dst].f = simd.ceil(regs[ins.phys_a].f)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Round_Real:
			regs[ins.phys_dst].f = simd_round_f64(regs[ins.phys_a].f)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Add_I32:
			regs[ins.phys_dst].i = simd.add(regs[ins.phys_a].i, regs[ins.phys_b].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Sub_I32:
			regs[ins.phys_dst].i = simd.sub(regs[ins.phys_a].i, regs[ins.phys_b].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Mul_I32:
			regs[ins.phys_dst].i = simd.mul(regs[ins.phys_a].i, regs[ins.phys_b].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Neg_I32:
			regs[ins.phys_dst].i = simd.neg(regs[ins.phys_a].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Abs_I32:
			regs[ins.phys_dst].i = simd.abs(regs[ins.phys_a].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .And_I32:
			regs[ins.phys_dst].i = simd.bit_and(regs[ins.phys_a].i, regs[ins.phys_b].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Or_I32:
			regs[ins.phys_dst].i = simd.bit_or(regs[ins.phys_a].i, regs[ins.phys_b].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Xor_I32:
			regs[ins.phys_dst].i = simd.bit_xor(regs[ins.phys_a].i, regs[ins.phys_b].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Not_I32:
			regs[ins.phys_dst].i = simd.bit_not(regs[ins.phys_a].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Bitshift_I32:
			regs[ins.phys_dst].i = simd_bitshift_i32(regs[ins.phys_a].i, regs[ins.phys_b].i)
			regs[ins.phys_dst].kinds = {.Int, .Int, .Int, .Int}

		case .Idiv_I32:
			a := &regs[ins.phys_a]
			b := &regs[ins.phys_b]
			d := &regs[ins.phys_dst]
			zero_b := simd.bit_and(active, u32_mask_to_u64(simd.lanes_eq(b.i, Vi32(0))))
			if simd.extract_msbs(zero_b) != {} {
				if record_lane_failure(zero_b, .Division_By_Zero, &active, lane_errs, &first_err, collect_per_lane) {
					if !collect_per_lane || sp == 1 { return first_err }
					fr.ip = fr.end_ip
					continue
				}
			}
			ovf := simd.bit_and(
				active,
				u32_mask_to_u64(simd.bit_and(simd.lanes_eq(a.i, Vi32(min(i32))), simd.lanes_eq(b.i, Vi32(-1)))),
			)
			if simd.extract_msbs(ovf) != {} {
				if record_lane_failure(ovf, .Range_Check_Error, &active, lane_errs, &first_err, collect_per_lane) {
					if !collect_per_lane || sp == 1 { return first_err }
					fr.ip = fr.end_ip
					continue
				}
			}
			aa := simd.to_array(a.i)
			bb := simd.to_array(b.i)
			act_bits := simd.extract_msbs(active)
			res: [SIMD_LANES]i32
			for l in 0 ..< SIMD_LANES {
				if l in act_bits {
					res[l] = aa[l] / bb[l]
				}
			}
			d.i = simd.from_array(res)
			d.kinds = {.Int, .Int, .Int, .Int}

		case .Mod_I32:
			a := &regs[ins.phys_a]
			b := &regs[ins.phys_b]
			d := &regs[ins.phys_dst]
			zero_b := simd.bit_and(active, u32_mask_to_u64(simd.lanes_eq(b.i, Vi32(0))))
			if simd.extract_msbs(zero_b) != {} {
				if record_lane_failure(zero_b, .Division_By_Zero, &active, lane_errs, &first_err, collect_per_lane) {
					if !collect_per_lane || sp == 1 { return first_err }
					fr.ip = fr.end_ip
					continue
				}
			}
			aa := simd.to_array(a.i)
			bb := simd.to_array(b.i)
			act_bits := simd.extract_msbs(active)
			res: [SIMD_LANES]i32
			for l in 0 ..< SIMD_LANES {
				if l in act_bits {
					if bb[l] == -1 {
						res[l] = 0
					} else {
						res[l] = aa[l] % bb[l]
					}
				}
			}
			d.i = simd.from_array(res)
			d.kinds = {.Int, .Int, .Int, .Int}

		case .Add_Int_Checked, .Sub_Int_Checked, .Mul_Int_Checked:
			aa := simd.to_array(regs[ins.phys_a].i)
			bb := simd.to_array(regs[ins.phys_b].i)
			d := &regs[ins.phys_dst]
			act_bits := simd.extract_msbs(active)
			for l in 0 ..< SIMD_LANES {
				if !(l in act_bits) { continue }
				r64: i64
				rf: f64
				#partial switch ins.op {
				case .Add_Int_Checked: r64 = i64(aa[l]) + i64(bb[l]); rf = f64(r64)
				case .Sub_Int_Checked: r64 = i64(aa[l]) - i64(bb[l]); rf = f64(r64)
				case .Mul_Int_Checked: r64 = i64(aa[l]) * i64(bb[l]); rf = f64(aa[l]) * f64(bb[l])
				}
				if r64 >= i64(min(i32)) && r64 <= i64(max(i32)) {
					store_slot_val(d, l, val_int(i32(r64)))
				} else {
					store_slot_val(d, l, val_real(rf))
				}
			}

		case .Neg_Int_Checked, .Abs_Int_Checked:
			aa := simd.to_array(regs[ins.phys_a].i)
			d := &regs[ins.phys_dst]
			act_bits := simd.extract_msbs(active)
			for l in 0 ..< SIMD_LANES {
				if !(l in act_bits) { continue }
				if aa[l] == min(i32) {
					store_slot_val(d, l, val_real(2147483648.0))
				} else {
					v := ins.op == .Neg_Int_Checked ? -aa[l] : abs(aa[l])
					store_slot_val(d, l, val_int(v))
				}
			}

		case .Add_F64:
			res := simd.add(regs[ins.phys_a].f, regs[ins.phys_b].f)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				bad := simd.bit_and_not(active, simd_is_finite_f64(res))
				if simd.extract_msbs(bad) != {} {
					if record_lane_failure(bad, .Domain_Math_Error, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						fr.ip = fr.end_ip
						continue
					}
				}
			}
			regs[ins.phys_dst].f = res
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Sub_F64:
			res := simd.sub(regs[ins.phys_a].f, regs[ins.phys_b].f)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				bad := simd.bit_and_not(active, simd_is_finite_f64(res))
				if simd.extract_msbs(bad) != {} {
					if record_lane_failure(bad, .Domain_Math_Error, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						fr.ip = fr.end_ip
						continue
					}
				}
			}
			regs[ins.phys_dst].f = res
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Mul_F64:
			res := simd.mul(regs[ins.phys_a].f, regs[ins.phys_b].f)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				bad := simd.bit_and_not(active, simd_is_finite_f64(res))
				if simd.extract_msbs(bad) != {} {
					if record_lane_failure(bad, .Domain_Math_Error, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						fr.ip = fr.end_ip
						continue
					}
				}
			}
			regs[ins.phys_dst].f = res
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Div_F64:
			a := regs[ins.phys_a].f
			b := regs[ins.phys_b].f
			zero_b := simd.bit_and(active, simd.lanes_eq(b, Vf64(0.0)))
			if simd.extract_msbs(zero_b) != {} {
				if record_lane_failure(zero_b, .Division_By_Zero, &active, lane_errs, &first_err, collect_per_lane) {
					if !collect_per_lane || sp == 1 { return first_err }
					fr.ip = fr.end_ip
					continue
				}
			}
			safe_b := simd.select(active, b, Vf64(1.0))
			res := simd.div(a, safe_b)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				bad := simd.bit_and_not(active, simd_is_finite_f64(res))
				if simd.extract_msbs(bad) != {} {
					if record_lane_failure(bad, .Domain_Math_Error, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						fr.ip = fr.end_ip
						continue
					}
				}
			}
			regs[ins.phys_dst].f = res
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Neg_F64:
			regs[ins.phys_dst].f = simd.neg(regs[ins.phys_a].f)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Abs_F64:
			regs[ins.phys_dst].f = simd.abs(regs[ins.phys_a].f)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Sqrt_F64:
			a := regs[ins.phys_a].f
			ge0 := simd.bit_and(simd.lanes_ge(a, Vf64(0.0)), simd_is_finite_f64(a))
			bad := simd.bit_and_not(active, ge0)
			if simd.extract_msbs(bad) != {} {
				if record_lane_failure(bad, .Domain_Math_Error, &active, lane_errs, &first_err, collect_per_lane) {
					if !collect_per_lane || sp == 1 { return first_err }
					fr.ip = fr.end_ip
					continue
				}
			}
			safe_a := simd.select(active, a, Vf64(1.0))
			regs[ins.phys_dst].f = simd.sqrt(safe_a)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Sin_F64, .Cos_F64, .Ln_F64, .Log_F64:
			aa := simd.to_array(regs[ins.phys_a].f)
			act_bits := simd.extract_msbs(active)
			res: [SIMD_LANES]f64
			branch_dead := false
			for l in 0 ..< SIMD_LANES {
				if !(l in act_bits) { continue }
				r: f64
				e: Eval_Error
				#partial switch ins.op {
				case .Sin_F64: r, e = ps_sin_f64(aa[l])
				case .Cos_F64: r, e = ps_cos_f64(aa[l])
				case .Ln_F64:  r, e = ps_ln_f64(aa[l])
				case .Log_F64: r, e = ps_log_f64(aa[l])
				}
				if e != .None {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, e, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
				} else {
					res[l] = r
				}
			}
			if branch_dead { fr.ip = fr.end_ip; continue }
			regs[ins.phys_dst].f = simd.from_array(res)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Atan_F64, .Exp_F64:
			aa := simd.to_array(regs[ins.phys_a].f)
			bb := simd.to_array(regs[ins.phys_b].f)
			act_bits := simd.extract_msbs(active)
			res: [SIMD_LANES]f64
			branch_dead := false
			for l in 0 ..< SIMD_LANES {
				if !(l in act_bits) { continue }
				r: f64
				e: Eval_Error
				if ins.op == .Atan_F64 {
					r, e = ps_atan_f64(aa[l], bb[l])
				} else {
					r, e = ps_exp_f64(aa[l], bb[l])
				}
				if e != .None {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, e, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
				} else {
					res[l] = r
				}
			}
			if branch_dead { fr.ip = fr.end_ip; continue }
			regs[ins.phys_dst].f = simd.from_array(res)
			regs[ins.phys_dst].kinds = {.Real, .Real, .Real, .Real}

		case .Eq_I32: regs[ins.phys_dst].mask = u32_mask_to_u64(simd.lanes_eq(regs[ins.phys_a].i, regs[ins.phys_b].i)); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Ne_I32: regs[ins.phys_dst].mask = u32_mask_to_u64(simd.lanes_ne(regs[ins.phys_a].i, regs[ins.phys_b].i)); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Lt_I32: regs[ins.phys_dst].mask = u32_mask_to_u64(simd.lanes_lt(regs[ins.phys_a].i, regs[ins.phys_b].i)); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Le_I32: regs[ins.phys_dst].mask = u32_mask_to_u64(simd.lanes_le(regs[ins.phys_a].i, regs[ins.phys_b].i)); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Gt_I32: regs[ins.phys_dst].mask = u32_mask_to_u64(simd.lanes_gt(regs[ins.phys_a].i, regs[ins.phys_b].i)); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Ge_I32: regs[ins.phys_dst].mask = u32_mask_to_u64(simd.lanes_ge(regs[ins.phys_a].i, regs[ins.phys_b].i)); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}

		case .Eq_F64: regs[ins.phys_dst].mask = simd.lanes_eq(regs[ins.phys_a].f, regs[ins.phys_b].f); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Ne_F64: regs[ins.phys_dst].mask = simd.lanes_ne(regs[ins.phys_a].f, regs[ins.phys_b].f); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Lt_F64: regs[ins.phys_dst].mask = simd.lanes_lt(regs[ins.phys_a].f, regs[ins.phys_b].f); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Le_F64: regs[ins.phys_dst].mask = simd.lanes_le(regs[ins.phys_a].f, regs[ins.phys_b].f); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Gt_F64: regs[ins.phys_dst].mask = simd.lanes_gt(regs[ins.phys_a].f, regs[ins.phys_b].f); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Ge_F64: regs[ins.phys_dst].mask = simd.lanes_ge(regs[ins.phys_a].f, regs[ins.phys_b].f); regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}

		case .Eq_Bool:
			regs[ins.phys_dst].mask = simd.lanes_eq(regs[ins.phys_a].mask, regs[ins.phys_b].mask)
			regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Ne_Bool:
			regs[ins.phys_dst].mask = simd.lanes_ne(regs[ins.phys_a].mask, regs[ins.phys_b].mask)
			regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}

		case .And_Bool:
			regs[ins.phys_dst].mask = simd.bit_and(regs[ins.phys_a].mask, regs[ins.phys_b].mask)
			regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Or_Bool:
			regs[ins.phys_dst].mask = simd.bit_or(regs[ins.phys_a].mask, regs[ins.phys_b].mask)
			regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Xor_Bool:
			regs[ins.phys_dst].mask = simd.bit_xor(regs[ins.phys_a].mask, regs[ins.phys_b].mask)
			regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}
		case .Not_Bool:
			regs[ins.phys_dst].mask = simd.bit_not(regs[ins.phys_a].mask)
			regs[ins.phys_dst].kinds = {.Bool, .Bool, .Bool, .Bool}

		case .Select:
			cm := regs[ins.phys_a].mask
			tb := &regs[ins.phys_b]
			fb := &regs[ins.phys_c]
			d  := &regs[ins.phys_dst]
			d.f    = simd.select(cm, tb.f, fb.f)
			d.i    = simd.select(cm, tb.i, fb.i)
			d.mask = simd.select(cm, tb.mask, fb.mask)
			if ins.res_type == TYPE_SET_INT {
				d.kinds = {.Int, .Int, .Int, .Int}
			} else if ins.res_type == TYPE_SET_REAL {
				d.kinds = {.Real, .Real, .Real, .Real}
			} else if ins.res_type == TYPE_SET_BOOL {
				d.kinds = {.Bool, .Bool, .Bool, .Bool}
			} else {
				c_arr := simd.to_array(cm)
				for l in 0 ..< SIMD_LANES {
					d.kinds[l] = c_arr[l] != 0 ? tb.kinds[l] : fb.kinds[l]
				}
			}

		case .If_Block:
			cond_m := regs[ins.phys_a].mask
			then_active := simd.bit_and(active, cond_m)
			else_active := simd.bit_and_not(active, cond_m)

			if ins.imm0 != INVALID_REG && simd.extract_msbs(then_active) != {} {
				if sp >= len(frames) { return .Stack_Overflow }
				fr.saved_active = active
				fr.cond_mask = cond_m
				fr.if_instr = ip
				fr.phase = 1
				tb := fn.blocks[ins.imm0]
				frames[sp] = Simd_Exec_Frame{
					block_id = ins.imm0,
					ip       = tb.instr_start,
					end_ip   = tb.instr_start + tb.instr_len,
				}
				sp += 1
				active = then_active
				continue
			}

			if ins.imm1 != INVALID_REG && simd.extract_msbs(else_active) != {} {
				if sp >= len(frames) { return .Stack_Overflow }
				fr.saved_active = active
				fr.cond_mask = cond_m
				fr.if_instr = ip
				fr.phase = 2
				eb := fn.blocks[ins.imm1]
				frames[sp] = Simd_Exec_Frame{
					block_id = ins.imm1,
					ip       = eb.instr_start,
					end_ip   = eb.instr_start + eb.instr_len,
				}
				sp += 1
				active = else_active
				continue
			}

			// Neither branch ran (e.g. empty or masked): still merge registers cleanly!
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				idx_m := ms + m_i
				pd := fn.phys_merge_dst[idx_m]
				pt := fn.phys_merge_then[idx_m]
				pe := fn.phys_merge_else[idx_m]
				t_slot := &regs[pt]
				e_slot := &regs[pe]
				d_slot := &regs[pd]
				d_slot.f = simd.select(cond_m, t_slot.f, e_slot.f)
				d_slot.i = simd.select(cond_m, t_slot.i, e_slot.i)
				d_slot.mask = simd.select(cond_m, t_slot.mask, e_slot.mask)
				c_arr := simd.to_array(cond_m)
				for l in 0 ..< SIMD_LANES {
					d_slot.kinds[l] = c_arr[l] != 0 ? t_slot.kinds[l] : e_slot.kinds[l]
				}
			}

		case .Trap:
			if record_lane_failure(active, Eval_Error(ins.imm0), &active, lane_errs, &first_err, collect_per_lane) {
				if !collect_per_lane || sp == 1 { return first_err }
				fr.ip = fr.end_ip
				continue
			}

		case .Output_Store:
			a := &regs[ins.phys_a]
			ch := int(ins.imm0)
			// Check for dynamic Bool leakage or non-finite output on active lanes
			act_bits := simd.extract_msbs(active)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				for l in 0 ..< SIMD_LANES {
					if (l in act_bits) && a.kinds[l] == .Bool {
						bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
						if record_lane_failure(bad_l, .Type_Mismatch, &active, lane_errs, &first_err, collect_per_lane) {
							return first_err
						}
					}
				}
				// Ensure Int values in dynamic slots also convert into f
				f_arr := simd.to_array(a.f)
				i_arr := simd.to_array(a.i)
				for l in 0 ..< SIMD_LANES {
					if (l in act_bits) && a.kinds[l] == .Int {
						f_arr[l] = f64(i_arr[l])
					}
				}
				a.f = simd.from_array(f_arr)
			}
			fin := simd_is_finite_f64(a.f)
			bad := simd.bit_and_not(active, fin)
			if simd.extract_msbs(bad) != {} {
				if record_lane_failure(bad, .Domain_Math_Error, &active, lane_errs, &first_err, collect_per_lane) {
					return first_err
				}
			}
			out_v := a.f
			if fn.clamp_inputs {
				out_v = simd.clamp(out_v, Vf64(fn.range[2*ch]), Vf64(fn.range[2*ch + 1]))
			}
			out_vecs[ch] = out_v

		case .Dyn_Check_Bool:
			a := &regs[ins.phys_a]
			d := &regs[ins.phys_dst]
			act_bits := simd.extract_msbs(active)
			branch_dead := false
			for l in 0 ..< SIMD_LANES {
				if (l in act_bits) && a.kinds[l] != .Bool {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, .Type_Mismatch, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
				}
			}
			if branch_dead { fr.ip = fr.end_ip; continue }
			d.mask = a.mask
			d.kinds = {.Bool, .Bool, .Bool, .Bool}

		case .Dyn_Index:
			a := &regs[ins.phys_a]
			d := &regs[ins.phys_dst]
			act_bits := simd.extract_msbs(active)
			cnt := int(ins.extra_len)
			es := int(ins.extra_start)
			branch_dead := false
			for l in 0 ..< SIMD_LANES {
				if !(l in act_bits) { continue }
				idx_val := extract_slot_val(a, TYPE_SET_ALL, l)
				if idx_val.kind != .Int {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, .Type_Mismatch, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
					continue
				}
				idx_i := int(idx_val.i)
				if idx_i < 0 {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, .Range_Check_Error, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
					continue
				}
				if idx_i >= cnt {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, .Stack_Underflow, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
					continue
				}
				src_p := fn.extra_phys[es + cnt - 1 - idx_i]
				v := extract_slot_val(&regs[src_p], TYPE_SET_ALL, l)
				store_slot_val(d, l, v)
			}
			if branch_dead { fr.ip = fr.end_ip; continue }

		case .Dyn_Roll:
			n_slot := &regs[ins.phys_a]
			j_slot := &regs[ins.phys_b]
			act_bits := simd.extract_msbs(active)
			stack_len := int(ins.extra_len)
			es := int(ins.extra_start)
			ms := int(ins.imm0)
			branch_dead := false
			for l in 0 ..< SIMD_LANES {
				if !(l in act_bits) { continue }
				nv := extract_slot_val(n_slot, TYPE_SET_ALL, l)
				jv := extract_slot_val(j_slot, TYPE_SET_ALL, l)
				if nv.kind != .Int || jv.kind != .Int {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, .Type_Mismatch, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
					continue
				}
				cnt := int(nv.i)
				if cnt < 0 {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, .Range_Check_Error, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
					continue
				}
				if cnt > stack_len {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, .Stack_Underflow, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
					continue
				}
				for k in 0 ..< stack_len {
					src_p := fn.extra_phys[es + k]
					dyn_buf[k].kinds[l] = regs[src_p].kinds[l]
					v := extract_slot_val(&regs[src_p], TYPE_SET_ALL, l)
					store_slot_val(&dyn_buf[k], l, v)
				}
				if cnt > 1 {
					j64 := i64(jv.i)
					n64 := i64(cnt)
					shift := int(((j64 % n64) + n64) % n64)
					base := stack_len - cnt
					for k in 0 ..< cnt {
						dst_k := base + ((k + shift) % cnt)
						v := extract_slot_val(&dyn_buf[base + k], TYPE_SET_ALL, l)
						dp := fn.phys_merge_dst[ms + dst_k]
						store_slot_val(&regs[dp], l, v)
					}
					for k in 0 ..< base {
						v := extract_slot_val(&dyn_buf[k], TYPE_SET_ALL, l)
						dp := fn.phys_merge_dst[ms + k]
						store_slot_val(&regs[dp], l, v)
					}
				} else {
					for k in 0 ..< stack_len {
						v := extract_slot_val(&dyn_buf[k], TYPE_SET_ALL, l)
						dp := fn.phys_merge_dst[ms + k]
						store_slot_val(&regs[dp], l, v)
					}
				}
			}
			if branch_dead { fr.ip = fr.end_ip; continue }

		case .Dyn_Neg, .Dyn_Abs, .Dyn_Floor, .Dyn_Ceil, .Dyn_Round, .Dyn_Trunc,
		     .Dyn_Cvi, .Dyn_Cvr, .Dyn_Not, .Dyn_Sqrt, .Dyn_Sin, .Dyn_Cos, .Dyn_Ln, .Dyn_Log:
			ps_op, _, _ := ssa_to_ps_op(ins.op)
			a := &regs[ins.phys_a]
			d := &regs[ins.phys_dst]
			act_bits := simd.extract_msbs(active)
			branch_dead := false
			for l in 0 ..< SIMD_LANES {
				if !(l in act_bits) { continue }
				av := extract_slot_val(a, TYPE_SET_ALL, l)
				rv, e := ps_exec_unary_val(ps_op, av)
				if e != .None {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, e, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
				} else {
					store_slot_val(d, l, rv)
				}
			}
			if branch_dead { fr.ip = fr.end_ip; continue }

		case .Dyn_Add, .Dyn_Sub, .Dyn_Mul, .Dyn_Div, .Dyn_Idiv, .Dyn_Mod,
		     .Dyn_And, .Dyn_Or, .Dyn_Xor, .Dyn_Bitshift, .Dyn_Atan, .Dyn_Exp,
		     .Dyn_Eq, .Dyn_Ne, .Dyn_Lt, .Dyn_Le, .Dyn_Gt, .Dyn_Ge:
			ps_op, _, _ := ssa_to_ps_op(ins.op)
			a := &regs[ins.phys_a]
			b := &regs[ins.phys_b]
			d := &regs[ins.phys_dst]
			act_bits := simd.extract_msbs(active)
			branch_dead := false
			for l in 0 ..< SIMD_LANES {
				if !(l in act_bits) { continue }
				av := extract_slot_val(a, TYPE_SET_ALL, l)
				bv := extract_slot_val(b, TYPE_SET_ALL, l)
				rv, e := ps_exec_binary_val(ps_op, av, bv)
				if e != .None {
					bad_l := simd.replace(Vu64(0), uint(l), ALL_ONES_U64)
					if record_lane_failure(bad_l, e, &active, lane_errs, &first_err, collect_per_lane) {
						if !collect_per_lane || sp == 1 { return first_err }
						branch_dead = true
					}
				} else {
					store_slot_val(d, l, rv)
				}
			}
			if branch_dead { fr.ip = fr.end_ip; continue }
		}
	}

	return first_err
}

// Vectorized batch evaluator over interleaved samples:
// `inputs` has length `num_samples * fn.num_inputs`, `outputs` has length `num_samples * fn.num_outputs`.
// Evaluates 4 samples in parallel via core:simd without unsafe block-boundary skipping.
eval_batch :: proc(
	fn: ^Compiled_Function,
	inputs: []f64,
	outputs: []f64,
	scratch: ^Eval_Scratch = nil,
	lane_errors: []Eval_Error = nil,
) -> Eval_Error {
	if fn.num_inputs <= 0 || fn.num_outputs <= 0 || (!fn.feistel.active && !fn.escape_loop.active && len(fn.blocks) == 0) {
		return .Invalid_Function
	}
	if len(inputs) % fn.num_inputs != 0 {
		return .Invalid_Arg_Count
	}
	num_samples := len(inputs) / fn.num_inputs
	if len(outputs) != num_samples * fn.num_outputs {
		return .Invalid_Arg_Count
	}
	if lane_errors != nil && len(lane_errors) != num_samples {
		return .Invalid_Arg_Count
	}
	if num_samples == 0 {
		return .None
	}

	local_scratch: Eval_Scratch
	eff_scratch := scratch
	if eff_scratch == nil {
		eval_scratch_init(&local_scratch, fn)
		eff_scratch = &local_scratch
	} else {
		eval_scratch_init(eff_scratch, fn)
	}
	defer if scratch == nil {
		eval_scratch_destroy(&local_scratch)
	}

	if fn.feistel.active {
		return feistel_eval_batch(fn, inputs, outputs, lane_errors)
	}
	if fn.escape_loop.active {
		return escape_loop_eval_batch(fn, inputs, outputs, lane_errors)
	}
	if fn.jit.active {
		return jit_eval_batch(fn, inputs, outputs, eff_scratch.jit_regs, lane_errors)
	}

	in_vecs_buf: [64]Vf64
	out_vecs_buf: [64]Vf64
	in_vecs: []Vf64
	out_vecs: []Vf64
	in_dyn: []Vf64
	out_dyn: []Vf64
	if fn.num_inputs <= len(in_vecs_buf) {
		in_vecs = in_vecs_buf[:fn.num_inputs]
	} else {
		in_dyn = make([]Vf64, fn.num_inputs)
		in_vecs = in_dyn
	}
	if fn.num_outputs <= len(out_vecs_buf) {
		out_vecs = out_vecs_buf[:fn.num_outputs]
	} else {
		out_dyn = make([]Vf64, fn.num_outputs)
		out_vecs = out_dyn
	}
	defer {
		if len(in_dyn) > 0 { delete(in_dyn) }
		if len(out_dyn) > 0 { delete(out_dyn) }
	}

	collect_per_lane := lane_errors != nil
	overall_err: Eval_Error = .None
	m := fn.num_inputs
	k := fn.num_outputs

	s := 0
	for s < num_samples {
		cnt := min(SIMD_LANES, num_samples - s)
		active := Vu64(0)
		for l in 0 ..< cnt {
			active = simd.replace(active, uint(l), ALL_ONES_U64)
		}

		for ch in 0 ..< m {
			arr: [SIMD_LANES]f64
			for l in 0 ..< cnt {
				arr[l] = inputs[(s + l)*m + ch]
			}
			in_vecs[ch] = simd.from_array(arr)
		}

		lane_errs: [SIMD_LANES]Eval_Error
		err := eval_4_lanes(
			fn,
			eff_scratch.regs,
			eff_scratch.dyn_stack_buf,
			in_vecs,
			out_vecs,
			active,
			&lane_errs,
			collect_per_lane,
		)

		if collect_per_lane {
			for l in 0 ..< cnt {
				lane_errors[s + l] = lane_errs[l]
			}
		}
		if err != .None {
			if overall_err == .None {
				overall_err = err
			}
			if !collect_per_lane {
				return overall_err
			}
		}

		for ch in 0 ..< k {
			arr := simd.to_array(out_vecs[ch])
			for l in 0 ..< cnt {
				if !collect_per_lane || lane_errs[l] == .None {
					outputs[(s + l)*k + ch] = arr[l]
				}
			}
		}

		s += SIMD_LANES
	}

	return overall_err
}

// Vectorized batch evaluator over planar (SoA) channel slices:
// `inputs[ch]` has length `num_samples`, `outputs[ch]` has length `num_samples`.
eval_batch_planar :: proc(
	fn: ^Compiled_Function,
	inputs: [][]f64,
	outputs: [][]f64,
	scratch: ^Eval_Scratch = nil,
	lane_errors: []Eval_Error = nil,
) -> Eval_Error {
	if fn.num_inputs <= 0 || fn.num_outputs <= 0 || (!fn.feistel.active && !fn.escape_loop.active && len(fn.blocks) == 0) {
		return .Invalid_Function
	}
	if len(inputs) != fn.num_inputs || len(outputs) != fn.num_outputs {
		return .Invalid_Arg_Count
	}
	num_samples := len(inputs[0])
	for ch in 0 ..< fn.num_inputs {
		if len(inputs[ch]) != num_samples { return .Invalid_Arg_Count }
	}
	for ch in 0 ..< fn.num_outputs {
		if len(outputs[ch]) != num_samples { return .Invalid_Arg_Count }
	}
	if lane_errors != nil && len(lane_errors) != num_samples {
		return .Invalid_Arg_Count
	}
	if num_samples == 0 {
		return .None
	}

	local_scratch: Eval_Scratch
	eff_scratch := scratch
	if eff_scratch == nil {
		eval_scratch_init(&local_scratch, fn)
		eff_scratch = &local_scratch
	} else {
		eval_scratch_init(eff_scratch, fn)
	}
	defer if scratch == nil {
		eval_scratch_destroy(&local_scratch)
	}

	if fn.feistel.active || fn.escape_loop.active {
		// Planar wrapper for Feistel / Escape-loop fast-paths
		n_s := len(inputs[0])
		in_buf := make([]f64, n_s * 2, context.temp_allocator)
		out_buf := make([]f64, n_s * 3, context.temp_allocator)
		defer delete(in_buf, context.temp_allocator)
		defer delete(out_buf, context.temp_allocator)
		for i in 0 ..< n_s {
			in_buf[i * 2] = inputs[0][i]
			in_buf[i * 2 + 1] = inputs[1][i]
		}
		err_f := feistel_eval_batch(fn, in_buf, out_buf, lane_errors) if fn.feistel.active else escape_loop_eval_batch(fn, in_buf, out_buf, lane_errors)
		for i in 0 ..< n_s {
			outputs[0][i] = out_buf[i * 3 + 0]
			outputs[1][i] = out_buf[i * 3 + 1]
			outputs[2][i] = out_buf[i * 3 + 2]
		}
		return err_f
	}
	if fn.jit.active {
		return jit_eval_batch_planar(fn, inputs, outputs, eff_scratch.jit_regs, lane_errors)
	}

	in_vecs_buf: [64]Vf64
	out_vecs_buf: [64]Vf64
	in_vecs: []Vf64
	out_vecs: []Vf64
	in_dyn: []Vf64
	out_dyn: []Vf64
	if fn.num_inputs <= len(in_vecs_buf) {
		in_vecs = in_vecs_buf[:fn.num_inputs]
	} else {
		in_dyn = make([]Vf64, fn.num_inputs)
		in_vecs = in_dyn
	}
	if fn.num_outputs <= len(out_vecs_buf) {
		out_vecs = out_vecs_buf[:fn.num_outputs]
	} else {
		out_dyn = make([]Vf64, fn.num_outputs)
		out_vecs = out_dyn
	}
	defer {
		if len(in_dyn) > 0 { delete(in_dyn) }
		if len(out_dyn) > 0 { delete(out_dyn) }
	}

	collect_per_lane := lane_errors != nil
	overall_err: Eval_Error = .None

	s := 0
	for s < num_samples {
		cnt := min(SIMD_LANES, num_samples - s)
		active := Vu64(0)
		for l in 0 ..< cnt {
			active = simd.replace(active, uint(l), ALL_ONES_U64)
		}

		if cnt == SIMD_LANES {
			for ch in 0 ..< fn.num_inputs {
				in_vecs[ch] = simd.from_slice(Vf64, inputs[ch][s:s + SIMD_LANES])
			}
		} else {
			for ch in 0 ..< fn.num_inputs {
				arr: [SIMD_LANES]f64
				for l in 0 ..< cnt {
					arr[l] = inputs[ch][s + l]
				}
				in_vecs[ch] = simd.from_array(arr)
			}
		}

		lane_errs: [SIMD_LANES]Eval_Error
		err := eval_4_lanes(
			fn,
			eff_scratch.regs,
			eff_scratch.dyn_stack_buf,
			in_vecs,
			out_vecs,
			active,
			&lane_errs,
			collect_per_lane,
		)

		if collect_per_lane {
			for l in 0 ..< cnt {
				lane_errors[s + l] = lane_errs[l]
			}
		}
		if err != .None {
			if overall_err == .None {
				overall_err = err
			}
			if !collect_per_lane {
				return overall_err
			}
		}

		for ch in 0 ..< fn.num_outputs {
			arr := simd.to_array(out_vecs[ch])
			for l in 0 ..< cnt {
				if !collect_per_lane || lane_errs[l] == .None {
					outputs[ch][s + l] = arr[l]
				}
			}
		}

		s += SIMD_LANES
	}

	return overall_err
}

// Single-sample convenience wrapper using the compiled SSA evaluator.
eval_scalar :: proc(
	fn: ^Compiled_Function,
	inputs: []f64,
	outputs: []f64,
	scratch: ^Eval_Scratch = nil,
) -> Eval_Error {
	if len(inputs) != fn.num_inputs || len(outputs) != fn.num_outputs {
		return .Invalid_Arg_Count
	}
	return eval_batch(fn, inputs, outputs, scratch)
}
