package haydee_ps4

import "core:c"

when ODIN_ARCH == .arm64 && (ODIN_OS == .Darwin || ODIN_OS == .Linux) {

JIT_MAX_CODE_BYTES :: 32 * 1024 * 1024 // 32 MiB hard cap (safely within ARM64 +/-128 MiB imm26 range)

when ODIN_OS == .Darwin {
	foreign import jit_sys "system:System"
	foreign jit_sys {
		@(link_name="mmap")
		jit_mmap :: proc "c" (addr: rawptr, len: c.size_t, prot: c.int, flags: c.int, fd: c.int, off: c.int64_t) -> rawptr ---
		@(link_name="munmap")
		jit_munmap :: proc "c" (addr: rawptr, len: c.size_t) -> c.int ---
		pthread_jit_write_protect_np :: proc "c" (enabled: c.int) ---
		sys_icache_invalidate :: proc "c" (start: rawptr, len: c.size_t) ---
	}
	JIT_PROT_RWX  :: c.int(0x1 | 0x2 | 0x4)
	JIT_MAP_FLAGS :: c.int(0x1000 | 0x0002 | 0x0800) // MAP_ANONYMOUS | MAP_PRIVATE | MAP_JIT
} else {
	foreign import jit_libc "system:c"
	foreign jit_libc {
		@(link_name="mmap")
		jit_mmap :: proc "c" (addr: rawptr, len: c.size_t, prot: c.int, flags: c.int, fd: c.int, off: c.int64_t) -> rawptr ---
		@(link_name="munmap")
		jit_munmap :: proc "c" (addr: rawptr, len: c.size_t) -> c.int ---
		@(link_name="mprotect")
		jit_mprotect :: proc "c" (addr: rawptr, len: c.size_t, prot: c.int) -> c.int ---
		__clear_cache :: proc "c" (beg: rawptr, end: rawptr) ---
	}
	JIT_PROT_RW  :: c.int(0x1 | 0x2)
	JIT_PROT_RX  :: c.int(0x1 | 0x4)
	JIT_MAP_ANON :: c.int(0x20 | 0x02) // MAP_ANONYMOUS | MAP_PRIVATE on Linux
}

// Trampolines calling exact Type 4 math semantics (`ps_*_f64`) under C ABI.
@(private)
jit_tramp_sin :: proc "c" (deg: f64, out_err: ^u32) -> f64 {
	r, e := ps_sin_f64(deg)
	out_err^ = u32(e)
	return r
}

@(private)
jit_tramp_cos :: proc "c" (deg: f64, out_err: ^u32) -> f64 {
	r, e := ps_cos_f64(deg)
	out_err^ = u32(e)
	return r
}

@(private)
jit_tramp_ln :: proc "c" (x: f64, out_err: ^u32) -> f64 {
	r, e := ps_ln_f64(x)
	out_err^ = u32(e)
	return r
}

@(private)
jit_tramp_log :: proc "c" (x: f64, out_err: ^u32) -> f64 {
	r, e := ps_log_f64(x)
	out_err^ = u32(e)
	return r
}

@(private)
jit_tramp_atan :: proc "c" (num, den: f64, out_err: ^u32) -> f64 {
	r, e := ps_atan_f64(num, den)
	out_err^ = u32(e)
	return r
}

@(private)
jit_tramp_exp :: proc "c" (base, exponent: f64, out_err: ^u32) -> f64 {
	r, e := ps_exp_f64(base, exponent)
	out_err^ = u32(e)
	return r
}

@(private)
jit_trampolines :: #force_inline proc "contextless" () -> Jit_Trampolines {
	return Jit_Trampolines{
		sin_fn     = jit_tramp_sin,
		cos_fn     = jit_tramp_cos,
		ln_fn      = jit_tramp_ln,
		log_fn     = jit_tramp_log,
		atan_fn    = jit_tramp_atan,
		exp_fn     = jit_tramp_exp,
		sin_consts = raw_data(PS_FAST_SIN_CONSTS[:]),
	}
}

// ARM64 register numbers & condition codes
@(private)
X0 :: u32(0)
@(private)
X1 :: u32(1)
@(private)
X2 :: u32(2)
@(private)
X3 :: u32(3)
@(private)
X16 :: u32(16)
@(private)
X17 :: u32(17)
@(private)
X19 :: u32(19) // inputs
@(private)
X20 :: u32(20) // outputs
@(private)
X21 :: u32(21) // regs_buf
@(private)
X22 :: u32(22) // trampolines
@(private)
XZR :: u32(31)

@(private)
D0 :: u32(0)
@(private)
D1 :: u32(1)
@(private)
D2 :: u32(2)
@(private)
D3 :: u32(3)

// Scratch NEON registers reserved exclusively for emitters (V28..V31)
@(private)
VT0 :: u32(28)
@(private)
VT1 :: u32(29)
@(private)
VT2 :: u32(30)
@(private)
VT3 :: u32(31)

@(private)
COND_EQ :: u32(0x0)
@(private)
COND_NE :: u32(0x1)
@(private)
COND_CS :: u32(0x2)
@(private)
COND_MI :: u32(0x4)
@(private)
COND_VS :: u32(0x6)
@(private)
COND_HI :: u32(0x8)
@(private)
COND_LS :: u32(0x9)
@(private)
COND_GE :: u32(0xA)
@(private)
COND_LT :: u32(0xB)
@(private)
COND_GT :: u32(0xC)
@(private)
COND_LE :: u32(0xD)

@(private)
Jit_Trap_Ref :: struct {
	word_idx: u32,
	err:      Eval_Error,
}

@(private)
Jit_Asm :: struct {
	buf:       [^]u32,
	cap_words: u32,
	len_words: u32,
	failed:    bool,
	trap_refs: [dynamic]Jit_Trap_Ref,
}

@(private)
emit32 :: #force_inline proc(a: ^Jit_Asm, insn: u32) {
	if a.failed || a.len_words >= a.cap_words {
		a.failed = true
		return
	}
	a.buf[a.len_words] = insn
	a.len_words += 1
}

@(private)
emit_b_trap :: proc(a: ^Jit_Asm, err: Eval_Error) {
	idx := a.len_words
	emit32(a, 0x1400_0000)
	if !a.failed {
		append(&a.trap_refs, Jit_Trap_Ref{word_idx = idx, err = err})
	}
}

// Emit conditional branch to trap using fixed short skip + imm26 B (range +/-128 MiB).
@(private)
emit_bcond_trap :: proc(a: ^Jit_Asm, cond: u32, err: Eval_Error) {
	inv_cond := cond ~ 1
	emit32(a, 0x5400_0000 | (u32(2) << 5) | inv_cond) // B.!cond +8 bytes
	emit_b_trap(a, err)
}

@(private)
patch_b_imm26 :: proc(a: ^Jit_Asm, branch_idx, target_idx: u32) {
	if a.failed || branch_idx >= a.len_words || target_idx > a.len_words {
		a.failed = true
		return
	}
	delta := i64(target_idx) - i64(branch_idx)
	if delta < -(1 << 25) || delta >= (1 << 25) {
		a.failed = true
		return
	}
	a.buf[branch_idx] = 0x1400_0000 | (u32(delta) & 0x03FF_FFFF)
}

@(private)
patch_bl_imm26 :: proc(a: ^Jit_Asm, call_idx, target_idx: u32) {
	if a.failed || call_idx >= a.len_words || target_idx > a.len_words {
		a.failed = true
		return
	}
	delta := i64(target_idx) - i64(call_idx)
	if delta < -(1 << 25) || delta >= (1 << 25) {
		a.failed = true
		return
	}
	a.buf[call_idx] = 0x9400_0000 | (u32(delta) & 0x03FF_FFFF)
}

@(private)
patch_bcond_imm19 :: proc(a: ^Jit_Asm, branch_idx, target_idx, cond: u32) {
	if a.failed || branch_idx >= a.len_words || target_idx > a.len_words {
		a.failed = true
		return
	}
	delta := i64(target_idx) - i64(branch_idx)
	if delta < -(1 << 18) || delta >= (1 << 18) {
		a.failed = true
		return
	}
	a.buf[branch_idx] = 0x5400_0000 | ((u32(delta) & 0x7_FFFF) << 5) | cond
}

@(private)
emit_mov_u64 :: proc(a: ^Jit_Asm, rd: u32, val: u64) {
	if val == 0 {
		emit32(a, 0xD280_0000 | rd)
		return
	}
	first := true
	for hw in u32(0) ..< 4 {
		part := u32((val >> (hw * 16)) & 0xFFFF)
		if part != 0 {
			if first {
				emit32(a, 0xD280_0000 | (hw << 21) | (part << 5) | rd) // MOVZ Xd
				first = false
			} else {
				emit32(a, 0xF280_0000 | (hw << 21) | (part << 5) | rd) // MOVK Xd
			}
		}
	}
}

@(private)
emit_mov_u32 :: proc(a: ^Jit_Asm, rd: u32, val: u32) {
	if val == 0 {
		emit32(a, 0x5280_0000 | rd)
		return
	}
	lo := val & 0xFFFF
	hi := (val >> 16) & 0xFFFF
	if lo != 0 || hi == 0 {
		emit32(a, 0x5280_0000 | (lo << 5) | rd) // MOVZ Wd
		if hi != 0 {
			emit32(a, 0x72A0_0000 | (hi << 5) | rd) // MOVK Wd, LSL #16
		}
	} else {
		emit32(a, 0x52A0_0000 | (hi << 5) | rd) // MOVZ Wd, LSL #16
	}
}

@(private)
emit_mov_f64 :: proc(a: ^Jit_Asm, dd: u32, val: f64) {
	bits := transmute(u64)val
	if bits == 0 {
		emit32(a, 0x9E67_03E0 | dd) // FMOV Dd, XZR
		return
	}
	emit_mov_u64(a, X16, bits)
	emit32(a, 0x9E67_0000 | (X16 << 5) | dd) // FMOV Dd, X16
}

@(private)
emit_mov_x :: #force_inline proc(a: ^Jit_Asm, rd, rn: u32) {
	if rd != rn {
		emit32(a, 0xAA00_03E0 | (rn << 16) | rd) // ORR Xd, XZR, Xn
	}
}

@(private)
emit_mov_w :: #force_inline proc(a: ^Jit_Asm, rd, rn: u32) {
	if rd != rn {
		emit32(a, 0x2A00_03E0 | (rn << 16) | rd) // ORR Wd, WZR, Wn
	}
}

@(private)
emit_mov_d :: #force_inline proc(a: ^Jit_Asm, dd, dn: u32) {
	if dd != dn {
		emit32(a, 0x1E60_4000 | (dn << 5) | dd) // FMOV Dd, Dn
	}
}

@(private)
emit_ldr_x_off :: proc(a: ^Jit_Asm, rt, rn, elem_idx: u32) {
	if elem_idx < 4096 {
		emit32(a, 0xF940_0000 | (elem_idx << 10) | (rn << 5) | rt)
	} else {
		emit_mov_u64(a, X16, u64(elem_idx) * 8)
		emit32(a, 0xF860_6800 | (X16 << 16) | (rn << 5) | rt)
	}
}

@(private)
emit_str_x_off :: proc(a: ^Jit_Asm, rt, rn, elem_idx: u32) {
	if elem_idx < 4096 {
		emit32(a, 0xF900_0000 | (elem_idx << 10) | (rn << 5) | rt)
	} else {
		emit_mov_u64(a, X16, u64(elem_idx) * 8)
		emit32(a, 0xF820_6800 | (X16 << 16) | (rn << 5) | rt)
	}
}

@(private)
emit_ldr_w_slot :: proc(a: ^Jit_Asm, rt, rn, slot: u32) {
	imm12 := u64(slot) * 2 // slot * 8 / 4
	if imm12 < 4096 {
		emit32(a, 0xB940_0000 | (u32(imm12) << 10) | (rn << 5) | rt)
	} else {
		emit_mov_u64(a, X16, u64(slot) * 8)
		emit32(a, 0xB860_6800 | (X16 << 16) | (rn << 5) | rt)
	}
}

@(private)
emit_str_w_slot :: proc(a: ^Jit_Asm, rt, rn, slot: u32) {
	imm12 := u64(slot) * 2
	if imm12 < 4096 {
		emit32(a, 0xB900_0000 | (u32(imm12) << 10) | (rn << 5) | rt)
	} else {
		emit_mov_u64(a, X16, u64(slot) * 8)
		emit32(a, 0xB820_6800 | (X16 << 16) | (rn << 5) | rt)
	}
}

@(private)
emit_ldr_d_off :: proc(a: ^Jit_Asm, dt, rn, elem_idx: u32) {
	if elem_idx < 4096 {
		emit32(a, 0xFD40_0000 | (elem_idx << 10) | (rn << 5) | dt)
	} else {
		emit_mov_u64(a, X16, u64(elem_idx) * 8)
		emit32(a, 0xFC60_6800 | (X16 << 16) | (rn << 5) | dt)
	}
}

@(private)
emit_str_d_off :: proc(a: ^Jit_Asm, dt, rn, elem_idx: u32) {
	if elem_idx < 4096 {
		emit32(a, 0xFD00_0000 | (elem_idx << 10) | (rn << 5) | dt)
	} else {
		emit_mov_u64(a, X16, u64(elem_idx) * 8)
		emit32(a, 0xFC20_6800 | (X16 << 16) | (rn << 5) | dt)
	}
}

@(private)
emit_ldr_q_off :: proc(a: ^Jit_Asm, qt, rn, q_idx: u32) {
	if q_idx < 4096 {
		emit32(a, 0x3DC0_0000 | (q_idx << 10) | (rn << 5) | qt)
	} else {
		emit_mov_u64(a, X16, u64(q_idx) * 16)
		emit32(a, 0x3CE0_6800 | (X16 << 16) | (rn << 5) | qt)
	}
}

@(private)
emit_str_q_off :: proc(a: ^Jit_Asm, qt, rn, q_idx: u32) {
	if q_idx < 4096 {
		emit32(a, 0x3D80_0000 | (q_idx << 10) | (rn << 5) | qt)
	} else {
		emit_mov_u64(a, X16, u64(q_idx) * 16)
		emit32(a, 0x3CA0_6800 | (X16 << 16) | (rn << 5) | qt)
	}
}

// Fast in-FP finiteness check (reg_d must not equal D2); traps if Inf or NaN.
@(private)
emit_check_d_finite :: proc(a: ^Jit_Asm, reg_d: u32, err: Eval_Error) {
	emit32(a, 0x1E60_3800 | (reg_d << 16) | (reg_d << 5) | D2) // FSUB D2, reg_d, reg_d
	emit32(a, 0x1E60_2008 | (D2 << 5))                          // FCMP D2, #0.0
	emit_bcond_trap(a, COND_VS, err)
}

@(private)
floor_log2_u32 :: proc "contextless" (v: u32) -> u32 {
	s := u32(0)
	x := v
	for x > 1 {
		x >>= 1
		s += 1
	}
	return s
}

// Unsigned division magic multiplier for 0 <= a <= 2^31-1, d >= 3 (non-power-of-2):
// floor(a / d) == ((u64(a) * u64(M)) >> 32) >> s
@(private)
magic_u32_nonneg :: proc "contextless" (d: u32) -> (m: u32, shift: u32) {
	s := floor_log2_u32(d)
	m_u64 := ((u64(1) << (32 + s)) + u64(d) - 1) / u64(d)
	return u32(m_u64), s
}

// Hacker's Delight exact signed 32-bit magic division for |d| >= 2, d != min(i32).
@(private)
magic_i32_signed :: proc "contextless" (d: i32) -> (m: i32, shift: u32, add_sign: i8) {
	if d == 0 || d == 1 || d == -1 || d == min(i32) {
		return 0, 0, 0
	}
	ad := d < 0 ? u64(-i64(d)) : u64(d)
	t := u64(0x8000_0000) + (d < 0 ? u64(1) : u64(0))
	anc := t - 1 - (t % ad)
	p := u32(31)
	q1 := u64(0x8000_0000) / anc
	r1 := u64(0x8000_0000) - q1 * anc
	q2 := u64(0x8000_0000) / ad
	r2 := u64(0x8000_0000) - q2 * ad
	for _ in 0 ..< 32 {
		p += 1
		q1 *= 2
		r1 *= 2
		if r1 >= anc {
			q1 += 1
			r1 -= anc
		}
		q2 *= 2
		r2 *= 2
		if r2 >= ad {
			q2 += 1
			r2 -= ad
		}
		delta := ad - r2
		if !(q1 < delta || (q1 == delta && r1 == 0)) {
			break
		}
	}
	mu := i32(u32(q2 + 1))
	if d < 0 {
		mu = -mu
	}
	add_s: i8 = 0
	if d > 0 && mu < 0 {
		add_s = 1
	} else if d < 0 && mu > 0 {
		add_s = -1
	}
	return mu, p - 32, add_s
}

@(private)
Phys_Bank :: enum u8 {
	Unknown,
	Int,
	Float,
	Mixed,
}

@(private)
Pend_Kind :: enum u8 {
	None,
	Int,
	Real,
	Bool,
}

@(private)
Pend_Const :: struct {
	kind:         Pend_Kind,
	materialized: bool,
	i:            i32,
	r:            f64,
	b:            bool,
}

@(private)
Jit_Slot_Layout :: struct {
	banks:     []Phys_Bank,
	gpr_reg:   []i8, // -1 if spilled
	fp_reg:    []i8, // -1 if spilled
	has_calls: bool,
}

@(private)
mark_slot_bank :: #force_inline proc(banks: []Phys_Bank, slot: u32, want: Phys_Bank) {
	if slot == INVALID_REG || int(slot) >= len(banks) {
		return
	}
	cur := banks[slot]
	if cur == .Unknown || cur == want {
		banks[slot] = want
	} else {
		banks[slot] = .Mixed
	}
}

@(private)
analyze_jit_slots :: proc(fn: ^Compiled_Function, allocator := context.allocator) -> Jit_Slot_Layout {
	n := max(int(fn.num_phys_regs), 1)
	banks := make([]Phys_Bank, n, allocator)
	gpr_reg := make([]i8, n, allocator)
	fp_reg := make([]i8, n, allocator)
	for i in 0 ..< n {
		gpr_reg[i] = -1
		fp_reg[i] = -1
	}

	has_calls := false
	for &ins in fn.instrs {
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		#partial switch ins.op {
		case .Const_Int, .Const_Bool, .Neg_I32, .Abs_I32, .Not_I32, .Not_Bool:
			mark_slot_bank(banks, ins.phys_dst, .Int)
			if ins.op != .Const_Int && ins.op != .Const_Bool {
				mark_slot_bank(banks, ins.phys_a, .Int)
			}
		case .Add_I32, .Sub_I32, .Mul_I32, .Idiv_I32, .Mod_I32,
		     .And_I32, .Or_I32, .Xor_I32, .Bitshift_I32,
		     .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32,
		     .Eq_Bool, .Ne_Bool, .And_Bool, .Or_Bool, .Xor_Bool:
			mark_slot_bank(banks, ins.phys_dst, .Int)
			mark_slot_bank(banks, ins.phys_a, .Int)
			mark_slot_bank(banks, ins.phys_b, .Int)
		case .Cvi_Real:
			mark_slot_bank(banks, ins.phys_dst, .Int)
			mark_slot_bank(banks, ins.phys_a, .Float)
		case .Cvr_Int:
			mark_slot_bank(banks, ins.phys_dst, .Float)
			mark_slot_bank(banks, ins.phys_a, .Int)
		case .Const_Real, .Load_Input:
			mark_slot_bank(banks, ins.phys_dst, .Float)
		case .Output_Store:
			mark_slot_bank(banks, ins.phys_a, .Float)
		case .Trunc_Real, .Floor_Real, .Ceil_Real, .Round_Real, .Neg_F64, .Abs_F64, .Sqrt_F64:
			mark_slot_bank(banks, ins.phys_dst, .Float)
			mark_slot_bank(banks, ins.phys_a, .Float)
		case .Sin_F64, .Cos_F64:
			// Evaluated via zero-spill internal leaf stubs (fast_sin_stub / fast_cos_stub)
			mark_slot_bank(banks, ins.phys_dst, .Float)
			mark_slot_bank(banks, ins.phys_a, .Float)
		case .Ln_F64, .Log_F64:
			has_calls = true
			mark_slot_bank(banks, ins.phys_dst, .Float)
			mark_slot_bank(banks, ins.phys_a, .Float)
		case .Atan_F64, .Exp_F64:
			has_calls = true
			mark_slot_bank(banks, ins.phys_dst, .Float)
			mark_slot_bank(banks, ins.phys_a, .Float)
			mark_slot_bank(banks, ins.phys_b, .Float)
		case .Add_F64, .Sub_F64, .Mul_F64, .Div_F64:
			mark_slot_bank(banks, ins.phys_dst, .Float)
			mark_slot_bank(banks, ins.phys_a, .Float)
			mark_slot_bank(banks, ins.phys_b, .Float)
		case .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64:
			mark_slot_bank(banks, ins.phys_dst, .Int)
			mark_slot_bank(banks, ins.phys_a, .Float)
			mark_slot_bank(banks, ins.phys_b, .Float)
		case .Select:
			mark_slot_bank(banks, ins.phys_a, .Int)
			b := ins.res_type == TYPE_SET_REAL ? Phys_Bank.Float : Phys_Bank.Int
			mark_slot_bank(banks, ins.phys_dst, b)
			mark_slot_bank(banks, ins.phys_b, b)
			mark_slot_bank(banks, ins.phys_c, b)
		case .If_Block:
			mark_slot_bank(banks, ins.phys_a, .Int)
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				m := fn.merges[ms + m_i]
				b := m.types == TYPE_SET_REAL ? Phys_Bank.Float : Phys_Bank.Int
				mark_slot_bank(banks, fn.phys_merge_dst[ms + m_i], b)
				mark_slot_bank(banks, fn.phys_merge_then[ms + m_i], b)
				mark_slot_bank(banks, fn.phys_merge_else[ms + m_i], b)
			}
		}
	}

	// Identify the earliest root instruction in block 0 that may execute a C-ABI call (BLR).
	// Any physical slot only touched strictly before that point can safely use D16..D31 / X9..X15
	// without colliding with callee-saved lifetimes.
	block_contains_call :: proc(fn: ^Compiled_Function, block_id: u32) -> bool {
		if block_id == INVALID_REG || int(block_id) >= len(fn.blocks) { return false }
		blk := fn.blocks[block_id]
		for idx in int(blk.instr_start) ..< int(blk.instr_start + blk.instr_len) {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
			#partial switch ins.op {
			case .Ln_F64, .Log_F64, .Atan_F64, .Exp_F64:
				return true
			case .If_Block:
				if block_contains_call(fn, ins.imm0) || block_contains_call(fn, ins.imm1) {
					return true
				}
			}
		}
		return false
	}

	mark_block_slots_used :: proc(fn: ^Compiled_Function, block_id: u32, used: []bool) {
		if block_id == INVALID_REG || int(block_id) >= len(fn.blocks) { return }
		blk := fn.blocks[block_id]
		for idx in int(blk.instr_start) ..< int(blk.instr_start + blk.instr_len) {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
			if ins.phys_dst != INVALID_REG && int(ins.phys_dst) < len(used) { used[ins.phys_dst] = true }
			if ins.phys_a != INVALID_REG && int(ins.phys_a) < len(used) { used[ins.phys_a] = true }
			if ins.phys_b != INVALID_REG && int(ins.phys_b) < len(used) { used[ins.phys_b] = true }
			if ins.phys_c != INVALID_REG && int(ins.phys_c) < len(used) { used[ins.phys_c] = true }
			if ins.op == .If_Block {
				mark_block_slots_used(fn, ins.imm0, used)
				mark_block_slots_used(fn, ins.imm1, used)
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					pd := fn.phys_merge_dst[ms + m_i]
					pt := fn.phys_merge_then[ms + m_i]
					pe := fn.phys_merge_else[ms + m_i]
					if pd != INVALID_REG && int(pd) < len(used) { used[pd] = true }
					if pt != INVALID_REG && int(pt) < len(used) { used[pt] = true }
					if pe != INVALID_REG && int(pe) < len(used) { used[pe] = true }
				}
			}
		}
	}

	used_at_or_after_call := make([]bool, n, allocator)
	defer delete(used_at_or_after_call)
	if has_calls {
		root := fn.blocks[0]
		root_start := int(root.instr_start)
		root_end := root_start + int(root.instr_len)
		first_call_idx := root_end
		for idx in root_start ..< root_end {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
			is_call_op := false
			#partial switch ins.op {
			case .Ln_F64, .Log_F64, .Atan_F64, .Exp_F64:
				is_call_op = true
			case .If_Block:
				is_call_op = block_contains_call(fn, ins.imm0) || block_contains_call(fn, ins.imm1)
			}
			if is_call_op {
				first_call_idx = idx
				break
			}
		}
		for idx in first_call_idx ..< root_end {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
			if ins.phys_dst != INVALID_REG && int(ins.phys_dst) < n { used_at_or_after_call[ins.phys_dst] = true }
			if ins.phys_a != INVALID_REG && int(ins.phys_a) < n { used_at_or_after_call[ins.phys_a] = true }
			if ins.phys_b != INVALID_REG && int(ins.phys_b) < n { used_at_or_after_call[ins.phys_b] = true }
			if ins.phys_c != INVALID_REG && int(ins.phys_c) < n { used_at_or_after_call[ins.phys_c] = true }
			if ins.op == .If_Block {
				mark_block_slots_used(fn, ins.imm0, used_at_or_after_call)
				mark_block_slots_used(fn, ins.imm1, used_at_or_after_call)
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					pd := fn.phys_merge_dst[ms + m_i]
					pt := fn.phys_merge_then[ms + m_i]
					pe := fn.phys_merge_else[ms + m_i]
					if pd != INVALID_REG && int(pd) < n { used_at_or_after_call[pd] = true }
					if pt != INVALID_REG && int(pt) < n { used_at_or_after_call[pt] = true }
					if pe != INVALID_REG && int(pe) < n { used_at_or_after_call[pe] = true }
				}
			}
		}
	}

	SCALAR_GPRS_CALLEE := [6]i8{23, 24, 25, 26, 27, 28}
	SCALAR_GPRS_TEMP   := [7]i8{9, 10, 11, 12, 13, 14, 15}
	SCALAR_FPS_CALLEE  := [8]i8{8, 9, 10, 11, 12, 13, 14, 15}
	SCALAR_FPS_TEMP    := [16]i8{16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31}

	gpr_c_idx := 0
	gpr_t_idx := 0
	fp_c_idx  := 0
	fp_t_idx  := 0

	// First pass: slots that cross or run at/after any BLR call must use callee-saved regs.
	for s in 0 ..< n {
		if has_calls && !used_at_or_after_call[s] { continue }
		switch banks[s] {
		case .Int:
			if gpr_c_idx < len(SCALAR_GPRS_CALLEE) {
				gpr_reg[s] = SCALAR_GPRS_CALLEE[gpr_c_idx]
				gpr_c_idx += 1
			} else if !has_calls && gpr_t_idx < len(SCALAR_GPRS_TEMP) {
				gpr_reg[s] = SCALAR_GPRS_TEMP[gpr_t_idx]
				gpr_t_idx += 1
			}
		case .Float:
			if fp_c_idx < len(SCALAR_FPS_CALLEE) {
				fp_reg[s] = SCALAR_FPS_CALLEE[fp_c_idx]
				fp_c_idx += 1
			} else if !has_calls && fp_t_idx < len(SCALAR_FPS_TEMP) {
				fp_reg[s] = SCALAR_FPS_TEMP[fp_t_idx]
				fp_t_idx += 1
			}
		case .Unknown, .Mixed:
		}
	}

	// Second pass: pre-call slots use caller-saved D16..D31 / X9..X15 first, then leftover callee-saved regs.
	if has_calls {
		for s in 0 ..< n {
			if used_at_or_after_call[s] { continue }
			switch banks[s] {
			case .Int:
				if gpr_t_idx < len(SCALAR_GPRS_TEMP) {
					gpr_reg[s] = SCALAR_GPRS_TEMP[gpr_t_idx]
					gpr_t_idx += 1
				} else if gpr_c_idx < len(SCALAR_GPRS_CALLEE) {
					gpr_reg[s] = SCALAR_GPRS_CALLEE[gpr_c_idx]
					gpr_c_idx += 1
				}
			case .Float:
				if fp_t_idx < len(SCALAR_FPS_TEMP) {
					fp_reg[s] = SCALAR_FPS_TEMP[fp_t_idx]
					fp_t_idx += 1
				} else if fp_c_idx < len(SCALAR_FPS_CALLEE) {
					fp_reg[s] = SCALAR_FPS_CALLEE[fp_c_idx]
					fp_c_idx += 1
				}
			case .Unknown, .Mixed:
			}
		}
	}

	return Jit_Slot_Layout{
		banks     = banks,
		gpr_reg   = gpr_reg,
		fp_reg    = fp_reg,
		has_calls = has_calls,
	}
}

@(private)
destroy_slot_layout :: proc(lay: ^Jit_Slot_Layout, allocator := context.allocator) {
	delete(lay.banks, allocator)
	delete(lay.gpr_reg, allocator)
	delete(lay.fp_reg, allocator)
}

@(private)
is_jit_supported_fn :: proc(fn: ^Compiled_Function) -> bool {
	if fn.num_inputs <= 0 || fn.num_outputs <= 0 || len(fn.blocks) == 0 {
		return false
	}
	for &ins in fn.instrs {
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		switch ins.op {
		case .Nop, .Const_Int, .Const_Real, .Const_Bool, .Load_Input,
		     .Cvi_Real, .Cvr_Int, .Trunc_Real, .Floor_Real, .Ceil_Real, .Round_Real,
		     .Add_I32, .Sub_I32, .Mul_I32, .Neg_I32, .Abs_I32,
		     .Idiv_I32, .Mod_I32, .And_I32, .Or_I32, .Xor_I32, .Not_I32, .Bitshift_I32,
		     .Add_F64, .Sub_F64, .Mul_F64, .Div_F64, .Neg_F64, .Abs_F64,
		     .Sqrt_F64, .Sin_F64, .Cos_F64, .Atan_F64, .Exp_F64, .Ln_F64, .Log_F64,
		     .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32,
		     .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64,
		     .Eq_Bool, .Ne_Bool, .And_Bool, .Or_Bool, .Xor_Bool, .Not_Bool,
		     .Trap:
			// Supported directly
		case .Select:
			if ins.res_type != TYPE_SET_INT && ins.res_type != TYPE_SET_REAL && ins.res_type != TYPE_SET_BOOL {
				return false
			}
		case .If_Block:
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				mt := fn.merges[ms + m_i].types
				if mt != TYPE_SET_INT && mt != TYPE_SET_REAL && mt != TYPE_SET_BOOL {
					return false
				}
			}
		case .Output_Store:
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				return false
			}
		case .Add_Int_Checked, .Sub_Int_Checked, .Mul_Int_Checked,
		     .Neg_Int_Checked, .Abs_Int_Checked,
		     .Dyn_Add, .Dyn_Sub, .Dyn_Mul, .Dyn_Div, .Dyn_Neg, .Dyn_Abs,
		     .Dyn_Floor, .Dyn_Ceil, .Dyn_Round, .Dyn_Trunc, .Dyn_Cvi, .Dyn_Cvr,
		     .Dyn_Idiv, .Dyn_Mod, .Dyn_And, .Dyn_Or, .Dyn_Xor, .Dyn_Not,
		     .Dyn_Bitshift, .Dyn_Sqrt, .Dyn_Sin, .Dyn_Cos, .Dyn_Atan, .Dyn_Exp,
		     .Dyn_Ln, .Dyn_Log, .Dyn_Eq, .Dyn_Ne, .Dyn_Lt, .Dyn_Le, .Dyn_Gt, .Dyn_Ge,
		     .Dyn_Check_Bool, .Dyn_Index, .Dyn_Roll:
			return false
		}
	}
	return true
}

// Check if straight-line kernel qualifies for 8-wide or 4-wide NEON vectorized batch JIT.
@(private)
check_neon_eligibility :: proc(fn: ^Compiled_Function, lay: ^Jit_Slot_Layout, allocator := context.allocator) -> (ok: bool, preferred_quads: int) {
	if len(fn.blocks) == 0 || lay.has_calls {
		return false, 0
	}
	for b in lay.banks {
		if b == .Mixed {
			return false, 0
		}
	}

	// Simulate constant flow in block 0 so we verify Mod/Idiv/Bitshift divisors are constant
	// (and safe non-zero, non-min(i32) for NEON magic division) while counting Int vs FP ops.
	n_slots := max(int(fn.num_phys_regs), 1)
	const_i := make([]bool, n_slots, allocator)
	const_val := make([]i32, n_slots, allocator)
	defer {
		delete(const_i)
		delete(const_val)
	}

	blk := fn.blocks[0]
	int_ops := 0
	f64_ops := 0
	for idx in int(blk.instr_start) ..< int(blk.instr_start + blk.instr_len) {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		#partial switch ins.op {
		case .Const_Int:
			if int(ins.phys_dst) < n_slots {
				const_i[ins.phys_dst] = true
				const_val[ins.phys_dst] = ins.imm_i32
			}
			continue
		case .Const_Real, .Const_Bool, .Load_Input, .Output_Store, .Trap:
			// Supported
		case .Round_Real:
			return false, 0
		case .Cvi_Real, .Cvr_Int, .Trunc_Real, .Floor_Real, .Ceil_Real,
		     .Add_F64, .Sub_F64, .Mul_F64, .Div_F64, .Neg_F64, .Abs_F64, .Sqrt_F64,
		     .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64:
			f64_ops += 1
		case .Bitshift_I32:
			if ins.phys_b == INVALID_REG || int(ins.phys_b) >= n_slots || !const_i[ins.phys_b] {
				return false, 0
			}
			int_ops += 1
		case .Mod_I32, .Idiv_I32:
			if ins.phys_b == INVALID_REG || int(ins.phys_b) >= n_slots || !const_i[ins.phys_b] ||
			   const_val[ins.phys_b] == 0 || const_val[ins.phys_b] == min(i32) {
				return false, 0
			}
			int_ops += 1
		case .Add_I32, .Sub_I32, .Mul_I32, .Neg_I32, .Abs_I32,
		     .And_I32, .Or_I32, .Xor_I32, .Not_I32,
		     .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32,
		     .Eq_Bool, .Ne_Bool, .And_Bool, .Or_Bool, .Xor_Bool, .Not_Bool:
			int_ops += 1
		case .Select:
			if ins.res_type == TYPE_SET_REAL {
				f64_ops += 1
			} else {
				int_ops += 1
			}
		case:
			return false, 0
		}
		if ins.phys_dst != INVALID_REG && int(ins.phys_dst) < n_slots {
			const_i[ins.phys_dst] = false
		}
	}

	int_slots := 0
	fp_slots := 0
	for b in lay.banks {
		if b == .Int { int_slots += 1 } else if b == .Float { fp_slots += 1 }
	}
	if int_ops >= 64 && f64_ops <= 32 && int_slots <= 8 {
		return true, 2 // 8 lanes (2 x .4S)
	}
	if int_slots + 2 * fp_slots <= 16 || int_ops + f64_ops >= 16 {
		return true, 1 // 4 lanes (1 x .4S / 2 x .2D)
	}
	return false, 0
}

// ---------- Scalar ARM64 JIT (FP-pinned D8..D31, Int-pinned X23..X28/X9..X15, lazy constants, magic Mod/Idiv) ----------

@(private)
Loop_Exit_Mode :: enum u8 {
	None = 0,
	Single_Guard,       // Single trailing If_Block(cond, then, none): else jumps to loop_exit
	Guard_And_Trap,     // Two If_Blocks (if1: escape guard, if2: monotonic trap): if1 else & if2 then jump to loop_exit
}

@(private)
Jit_Emit_Frame :: struct {
	ip:                u32,
	end_ip:            u32,
	phase:             u8,
	if_instr:          u32,
	else_patch:        u32,
	after_patch:       u32,
	skip_else:         bool,
	is_loop:           bool,
	loop_head:         u32,
	exit_mode:         Loop_Exit_Mode,
	loop_if1:          u32,
	loop_if2:          u32,
	loop_exit_patch1:  u32,
	loop_exit_patch2:  u32,
	loop_exit_patch3:  u32,
	has_cycle_exit:    bool,
	cycle_brent:       bool, // true when x/y are dead after loop (all periods P>=1); false when x/y live (P==1 only)
	cycle_x_slot:      u32,
	cycle_y_slot:      u32,
	cycle_iter_slot:   u32,
}

@(private)
jit_is_comm_op :: #force_inline proc "contextless" (op: SSA_Op) -> bool {
	#partial switch op {
	case .Add_F64, .Mul_F64, .Add_I32, .Mul_I32,
	     .Eq_F64, .Ne_F64, .Eq_I32, .Ne_I32,
	     .And_I32, .Or_I32, .Xor_I32, .And_Bool, .Or_Bool, .Xor_Bool:
		return true
	}
	return false
}

@(private)
jit_ssa_slice_equal :: proc(fn: ^Compiled_Function, a_start, b_start, n: u32, depth := 0) -> bool {
	if depth > 4 { return false }
	if a_start == b_start { return true }
	if int(a_start + n) > len(fn.instrs) || int(b_start + n) > len(fn.instrs) { return false }

	// Track local integer constants in small physical slots so Add_I32(x, +k) matches Sub_I32(x, -k).
	const_a: [64]i32 = ---
	has_ca:  [64]bool
	const_b: [64]i32 = ---
	has_cb:  [64]bool

	for k in u32(0) ..< n {
		ia := &fn.instrs[a_start + k]
		ib := &fn.instrs[b_start + k]

		if ia.op == .Const_Int && ib.op == .Const_Int && ia.phys_dst == ib.phys_dst {
			va := ia.imm_i32
			vb := ib.imm_i32
			if ia.phys_dst < 64 {
				const_a[ia.phys_dst] = va; has_ca[ia.phys_dst] = true
				const_b[ib.phys_dst] = vb; has_cb[ib.phys_dst] = true
			}
			// Allow +k vs -k if immediately consumed by Add_I32 vs Sub_I32 next
			if va != vb {
				if !(va != min(i32) && vb == -va && k + 1 < n) {
					return false
				}
				na := &fn.instrs[a_start + k + 1]
				nb := &fn.instrs[b_start + k + 1]
				if !((na.op == .Add_I32 && nb.op == .Sub_I32) || (na.op == .Sub_I32 && nb.op == .Add_I32)) {
					return false
				}
			}
			continue
		}

		// Handle Add_I32(x, +k) vs Sub_I32(x, -k)
		if ((ia.op == .Add_I32 && ib.op == .Sub_I32) || (ia.op == .Sub_I32 && ib.op == .Add_I32)) &&
		   ia.phys_dst == ib.phys_dst && ia.flags == ib.flags && ia.res_type == ib.res_type {
			ok_add_sub := false
			if ia.phys_a == ib.phys_a && ia.phys_b < 64 && ib.phys_b < 64 && has_ca[ia.phys_b] && has_cb[ib.phys_b] &&
			   const_a[ia.phys_b] != min(i32) && const_a[ia.phys_b] == -const_b[ib.phys_b] {
				ok_add_sub = true
			} else if ia.op == .Add_I32 && ia.phys_b == ib.phys_a && ia.phys_a < 64 && ib.phys_b < 64 &&
			          has_ca[ia.phys_a] && has_cb[ib.phys_b] && const_a[ia.phys_a] != min(i32) && const_a[ia.phys_a] == -const_b[ib.phys_b] {
				ok_add_sub = true
			} else if ib.op == .Add_I32 && ib.phys_b == ia.phys_a && ib.phys_a < 64 && ia.phys_b < 64 &&
			          has_cb[ib.phys_a] && has_ca[ia.phys_b] && const_b[ib.phys_a] != min(i32) && const_b[ib.phys_a] == -const_a[ia.phys_b] {
				ok_add_sub = true
			}
			if !ok_add_sub { return false }
			if ia.phys_dst < 64 { has_ca[ia.phys_dst] = false; has_cb[ia.phys_dst] = false }
			continue
		}

		if ia.op != ib.op || ia.flags != ib.flags || ia.res_type != ib.res_type || ia.phys_dst != ib.phys_dst {
			return false
		}
		if ia.phys_dst < 64 { has_ca[ia.phys_dst] = false; has_cb[ia.phys_dst] = false }

		if ia.op == .Const_Real {
			if transmute(u64)ia.imm_f64 != transmute(u64)ib.imm_f64 { return false }
			continue
		}
		if ia.op == .Const_Bool {
			if ia.imm_bool != ib.imm_bool { return false }
			continue
		}
		if ia.op == .Load_Input || ia.op == .Output_Store || ia.op == .Trap {
			if ia.imm0 != ib.imm0 || ia.phys_a != ib.phys_a { return false }
			continue
		}
		if ia.op == .If_Block {
			if ia.phys_a != ib.phys_a || ia.extra_len != ib.extra_len { return false }
			for m_i in 0 ..< int(ia.extra_len) {
				if fn.phys_merge_dst[int(ia.extra_start) + m_i] != fn.phys_merge_dst[int(ib.extra_start) + m_i] ||
				   fn.phys_merge_then[int(ia.extra_start) + m_i] != fn.phys_merge_then[int(ib.extra_start) + m_i] ||
				   fn.phys_merge_else[int(ia.extra_start) + m_i] != fn.phys_merge_else[int(ib.extra_start) + m_i] {
					return false
				}
			}
			if (ia.imm0 == INVALID_REG) != (ib.imm0 == INVALID_REG) { return false }
			if ia.imm0 != INVALID_REG {
				ba := fn.blocks[ia.imm0]
				bb := fn.blocks[ib.imm0]
				if ba.instr_len != bb.instr_len || !jit_ssa_slice_equal(fn, ba.instr_start, bb.instr_start, ba.instr_len, depth + 1) {
					return false
				}
			}
			if (ia.imm1 == INVALID_REG) != (ib.imm1 == INVALID_REG) { return false }
			if ia.imm1 != INVALID_REG {
				ba := fn.blocks[ia.imm1]
				bb := fn.blocks[ib.imm1]
				if ba.instr_len != bb.instr_len || !jit_ssa_slice_equal(fn, ba.instr_start, bb.instr_start, ba.instr_len, depth + 1) {
					return false
				}
			}
			continue
		}

		// Regular op: compare operands (allowing commutative swap, or Sub_F64 swap right before Abs_F64)
		if ia.phys_c != ib.phys_c { return false }
		if ia.phys_a == ib.phys_a && ia.phys_b == ib.phys_b {
			continue
		}
		if ia.phys_a == ib.phys_b && ia.phys_b == ib.phys_a {
			if jit_is_comm_op(ia.op) {
				continue
			}
			if ia.op == .Sub_F64 && k + 1 < n {
				na := &fn.instrs[a_start + k + 1]
				nb := &fn.instrs[b_start + k + 1]
				if na.op == .Abs_F64 && nb.op == .Abs_F64 && na.phys_a == ia.phys_dst && nb.phys_a == ib.phys_dst {
					continue
				}
			}
		}
		return false
	}
	return true
}

@(private)
jit_block_writes_slot :: proc(fn: ^Compiled_Function, start_ip, end_ip, slot: u32) -> bool {
	for ip in start_ip ..< end_ip {
		ins := &fn.instrs[ip]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
		if ins.op == .If_Block {
			for m_i in 0 ..< int(ins.extra_len) {
				if fn.phys_merge_dst[int(ins.extra_start) + m_i] == slot { return true }
			}
		} else if ins.phys_dst == slot {
			return true
		}
	}
	return false
}

@(private)
jit_block_reads_slot :: proc(fn: ^Compiled_Function, start_ip, end_ip, slot: u32) -> bool {
	// Returns true iff `slot` may be read before being overwritten (live-in) in [start_ip ..< end_ip).
	for ip in start_ip ..< end_ip {
		ins := &fn.instrs[ip]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
		if ins.phys_a == slot || ins.phys_b == slot || ins.phys_c == slot { return true }
		if ins.op == .If_Block {
			then_writes := false
			else_writes := false
			if ins.imm0 != INVALID_REG {
				b := fn.blocks[ins.imm0]
				if jit_block_reads_slot(fn, b.instr_start, b.instr_start + b.instr_len, slot) { return true }
				then_writes = jit_block_writes_slot(fn, b.instr_start, b.instr_start + b.instr_len, slot)
			}
			if ins.imm1 != INVALID_REG {
				b := fn.blocks[ins.imm1]
				if jit_block_reads_slot(fn, b.instr_start, b.instr_start + b.instr_len, slot) { return true }
				else_writes = jit_block_writes_slot(fn, b.instr_start, b.instr_start + b.instr_len, slot)
			}
			killed := false
			for m_i in 0 ..< int(ins.extra_len) {
				pt := fn.phys_merge_then[int(ins.extra_start) + m_i]
				pe := fn.phys_merge_else[int(ins.extra_start) + m_i]
				if pt == slot && !then_writes { return true }
				if pe == slot && !else_writes { return true }
				if fn.phys_merge_dst[int(ins.extra_start) + m_i] == slot {
					killed = true
				}
			}
			if killed { return false }
		} else if ins.phys_dst == slot {
			return false
		}
	}
	return false
}

@(private)
jit_if_is_skip_else :: proc(fn: ^Compiled_Function, if_ins: ^SSA_Instr) -> bool {
	if if_ins.imm1 != INVALID_REG { return false }
	ms := int(if_ins.extra_start)
	ml := int(if_ins.extra_len)
	for m_i in 0 ..< ml {
		if fn.phys_merge_dst[ms + m_i] != fn.phys_merge_else[ms + m_i] {
			return false
		}
	}
	return true
}

@(private)
jit_detect_loop_exit :: proc(
	fn: ^Compiled_Function,
	ip, step_len, tail_start, root_end: u32,
) -> (mode: Loop_Exit_Mode, if1_ip, if2_ip: u32) {
	// Count top-level If_Blocks in [ip ..< ip + step_len]
	if_count := 0
	for k in u32(0) ..< step_len {
		ins := &fn.instrs[ip + k]
		if ins.op == .Output_Store || ins.op == .Trap { return .None, 0, 0 }
		if ins.op == .If_Block {
			if !jit_if_is_skip_else(fn, ins) { return .None, 0, 0 }
			if if_count == 0 { if1_ip = ip + k }
			else if if_count == 1 { if2_ip = ip + k }
			else { return .None, 0, 0 }
			if_count += 1
		}
	}

	if if_count == 1 && if1_ip == ip + step_len - 1 {
		// Verify all pre-if ops only write scratch slots not read before write in the step.
		written: [64]bool
		for k in u32(0) ..< (if1_ip - ip) {
			ins := &fn.instrs[ip + k]
			if ins.phys_dst >= 64 { return .None, 0, 0 }
			written[ins.phys_dst] = true
		}
		// Check if any pre-if written slot is read BEFORE being written in [ip ..< if1_ip]
		seen_w: [64]bool
		for k in u32(0) ..< (if1_ip - ip) {
			ins := &fn.instrs[ip + k]
			if ins.phys_a != INVALID_REG && ins.phys_a < 64 && written[ins.phys_a] && !seen_w[ins.phys_a] { return .None, 0, 0 }
			if ins.phys_b != INVALID_REG && ins.phys_b < 64 && written[ins.phys_b] && !seen_w[ins.phys_b] { return .None, 0, 0 }
			if ins.phys_c != INVALID_REG && ins.phys_c < 64 && written[ins.phys_c] && !seen_w[ins.phys_c] { return .None, 0, 0 }
			seen_w[ins.phys_dst] = true
		}
		// Note: when we exit on if1 FALSE, the pre-if ops HAVE ALREADY EXECUTED for the exiting
		// iteration, so all pre-if written slots hold their exact normal values at loop_exit!
		return .Single_Guard, if1_ip, 0
	}

	if if_count == 1 && if1_ip < ip + step_len - 1 {
		// Guard + if-converted monotonic Select trap (e.g. firmamento):
		//   [ip ..< if1_ip]: x*x + y*y < limit
		//   [if1_ip]:        If_Block(cond1, then, none)
		//   [if1_ip+1 ..< ip+step_len-1]: pure trap condition computation (e.g. sin*sin > u)
		//   [ip+step_len-1]: Select dst=x_slot, a=cond2, b=const_C (C*C > limit), c=x_slot
		sel_ip := ip + step_len - 1
		sel := &fn.instrs[sel_ip]
		if sel.op == .Select && sel.phys_dst == sel.phys_c {
			if1 := &fn.instrs[if1_ip]
			cond_def := INVALID_REG
			for k in ip ..< if1_ip {
				if fn.instrs[k].phys_dst == if1.phys_a { cond_def = k }
			}
			if cond_def != INVALID_REG {
				cins := &fn.instrs[cond_def]
				if cins.op == .Lt_F64 || cins.op == .Le_F64 {
					limit_val := -1.0
					has_limit := false
					sum_def := INVALID_REG
					for k in ip ..< cond_def {
						ik := &fn.instrs[k]
						if ik.phys_dst == cins.phys_b && ik.op == .Const_Real {
							limit_val = ik.imm_f64; has_limit = true
						}
						if ik.phys_dst == cins.phys_a && ik.op == .Add_F64 {
							sum_def = k
						}
					}
					if has_limit && limit_val > 0.0 && sum_def != INVALID_REG {
						sins := &fn.instrs[sum_def]
						x_slot := INVALID_REG
						y_slot := INVALID_REG
						for k in ip ..< sum_def {
							ik := &fn.instrs[k]
							if ik.phys_dst == sins.phys_a && ik.op == .Mul_F64 && ik.phys_a == ik.phys_b {
								x_slot = ik.phys_a
							}
							if ik.phys_dst == sins.phys_b && ik.op == .Mul_F64 && ik.phys_a == ik.phys_b {
								y_slot = ik.phys_a
							}
						}
						if x_slot != INVALID_REG && y_slot != INVALID_REG && x_slot != y_slot &&
						   (sel.phys_dst == x_slot || sel.phys_dst == y_slot) {
							// Check that sel.phys_b is a Const_Real C with C*C > limit_val defined in (if1_ip ..< sel_ip)
							c_val := 0.0
							has_c := false
							for k in (if1_ip + 1) ..< sel_ip {
								ik := &fn.instrs[k]
								if ik.phys_dst == sel.phys_b {
									if ik.op == .Const_Real {
										c_val = ik.imm_f64; has_c = true
									} else {
										has_c = false
									}
								}
							}
							if has_c && c_val * c_val > limit_val {
								// Allow a single trailing DCE'd final-iteration guard (e.g. iter 9999 where the
								// trap's Select was DCE'd because x_slot/y_slot are dropped, leaving only the
								// guard If_Block and dead trap-only Sin/Cos/Mul/Const ops writing unused slots).
								dead_check_start := tail_start
								for tk in tail_start ..< min(tail_start + 12, root_end) {
									if fn.instrs[tk].op == .If_Block && jit_if_is_skip_else(fn, &fn.instrs[tk]) {
										dead_check_start = tk + 1
										break
									}
								}
								// Skip trailing dead Sin/Cos trap checks whose results are never read after.
								for dead_check_start < root_end {
									di := &fn.instrs[dead_check_start]
									if di.op == .Const_Real || di.op == .Mul_F64 || di.op == .Sin_F64 || di.op == .Cos_F64 {
										// Only skip if this instruction writes a slot that is not x_slot/y_slot
										// and is not live at the end of the dead-trap run.
										if di.phys_dst != x_slot && di.phys_dst != y_slot && di.phys_dst < 32 {
											// Peek to end of contiguous Const_Real/Mul_F64/Sin_F64/Cos_F64 run
											run_end := dead_check_start + 1
											for run_end < root_end {
												ro := fn.instrs[run_end].op
												if ro == .Const_Real || ro == .Mul_F64 || ro == .Sin_F64 || ro == .Cos_F64 {
													run_end += 1
												} else {
													break
												}
											}
											all_dead := true
											for rk in dead_check_start ..< run_end {
												rd := fn.instrs[rk].phys_dst
												if rd == x_slot || rd == y_slot || jit_block_reads_slot(fn, run_end, root_end, rd) {
													all_dead = false
													break
												}
											}
											if all_dead {
												dead_check_start = run_end
												break
											}
										}
									}
									break
								}
								if !jit_block_reads_slot(fn, dead_check_start, root_end, x_slot) &&
								   !jit_block_reads_slot(fn, dead_check_start, root_end, y_slot) {
									return .Guard_And_Trap, if1_ip, sel_ip
								}
							}
						}
					}
				}
			}
		}
	}

	if if_count == 2 && if2_ip == ip + step_len - 1 {
		// Verify if1 condition is `x*x + y*y < limit` (or `<= limit`) with limit > 0,
		// if2's then-block ONLY writes a constant C with C*C >= limit into x (or y),
		// and neither x nor y (nor scratch slots) is read after the loop.
		if1 := &fn.instrs[if1_ip]
		if2 := &fn.instrs[if2_ip]
		// Parse pre-if1 condition: find the Lt_F64/Le_F64 defining if1.phys_a
		cond_def := INVALID_REG
		for k in ip ..< if1_ip {
			if fn.instrs[k].phys_dst == if1.phys_a { cond_def = k }
		}
		if cond_def == INVALID_REG { return .None, 0, 0 }
		cins := &fn.instrs[cond_def]
		if cins.op != .Lt_F64 && cins.op != .Le_F64 { return .None, 0, 0 }
		// Find limit constant (cins.phys_b) and sum (cins.phys_a)
		limit_val := -1.0
		has_limit := false
		sum_def := INVALID_REG
		for k in ip ..< cond_def {
			ik := &fn.instrs[k]
			if ik.phys_dst == cins.phys_b && ik.op == .Const_Real {
				limit_val = ik.imm_f64; has_limit = true
			}
			if ik.phys_dst == cins.phys_a && ik.op == .Add_F64 {
				sum_def = k
			}
		}
		if !has_limit || limit_val <= 0.0 || sum_def == INVALID_REG { return .None, 0, 0 }
		sins := &fn.instrs[sum_def]
		// Find x*x and y*y defining sins.phys_a and sins.phys_b
		x_slot := INVALID_REG
		y_slot := INVALID_REG
		for k in ip ..< sum_def {
			ik := &fn.instrs[k]
			if ik.phys_dst == sins.phys_a && ik.op == .Mul_F64 && ik.phys_a == ik.phys_b {
				x_slot = ik.phys_a
			}
			if ik.phys_dst == sins.phys_b && ik.op == .Mul_F64 && ik.phys_a == ik.phys_b {
				y_slot = ik.phys_a
			}
		}
		if x_slot == INVALID_REG || y_slot == INVALID_REG || x_slot == y_slot { return .None, 0, 0 }

		// Verify if2 has a single merge target writing into x_slot or y_slot,
		// and its then-block ONLY sets that target to a constant C with C*C >= limit_val!
		if if2.extra_len != 1 || if2.imm0 == INVALID_REG { return .None, 0, 0 }
		t_dst := fn.phys_merge_dst[if2.extra_start]
		t_then := fn.phys_merge_then[if2.extra_start]
		if t_dst != x_slot && t_dst != y_slot { return .None, 0, 0 }
		b2 := fn.blocks[if2.imm0]
		if b2.instr_len != 1 { return .None, 0, 0 }
		b2_ins := &fn.instrs[b2.instr_start]
		if b2_ins.op != .Const_Real || b2_ins.phys_dst != t_then { return .None, 0, 0 }
		c_val := b2_ins.imm_f64
		if !(c_val * c_val > limit_val) { return .None, 0, 0 }

		// Verify x_slot and y_slot are dead after the loop (not read in [tail_start ..< root_end])
		if jit_block_reads_slot(fn, tail_start, root_end, x_slot) ||
		   jit_block_reads_slot(fn, tail_start, root_end, y_slot) {
			return .None, 0, 0
		}
		return .Guard_And_Trap, if1_ip, if2_ip
	}

	return .None, 0, 0
}

@(private)
Sym_Op :: enum u8 {
	Var = 0,
	Const_I32,
	Const_F64,
	Const_Bool,
	Add_I32,
	Sub_I32,
	Mul_I32,
	Add_F64,
	Sub_F64,
	Mul_F64,
	Div_F64,
	Neg_F64,
	Abs_F64,
	Abs_Diff_F64,
	Sin_F64,
	Cos_F64,
	Lt_F64,
	Le_F64,
	Gt_F64,
	Ge_F64,
	Eq_F64,
	Ne_F64,
	Not_Bool,
	Select,
	If_Merge,
}

@(private)
Sym_Node :: struct {
	op:  Sym_Op,
	a:   u16,
	b:   u16,
	c:   u16,
	iv:  i32,
	fb:  u64,
}

@(private)
Sym_Arena :: struct {
	nodes: [256]Sym_Node,
	count: u16,
}

@(private)
sym_intern :: proc "contextless" (sa: ^Sym_Arena, n: Sym_Node) -> (u16, bool) {
	for i in u16(0) ..< sa.count {
		if sa.nodes[i] == n {
			return i, true
		}
	}
	if int(sa.count) >= len(sa.nodes) {
		return 0, false
	}
	id := sa.count
	sa.nodes[id] = n
	sa.count += 1
	return id, true
}

@(private)
sym_eval_slice :: proc(
	fn: ^Compiled_Function,
	start_ip, end_ip: u32,
	sa: ^Sym_Arena,
	env: ^[32]u16,
	written: ^[32]bool,
	depth := 0,
) -> bool {
	if depth > 2 { return false }
	for ip in start_ip ..< end_ip {
		ins := &fn.instrs[ip]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
		if ins.op == .Output_Store || ins.op == .Trap || ins.op == .Load_Input { return false }

		if ins.op == .If_Block {
			if ins.phys_a >= 32 || ins.imm1 != INVALID_REG { return false }
			cond_id := env[ins.phys_a]
			then_env := env^
			then_written: [32]bool
			if ins.imm0 != INVALID_REG {
				tb := fn.blocks[ins.imm0]
				if !sym_eval_slice(fn, tb.instr_start, tb.instr_start + tb.instr_len, sa, &then_env, &then_written, depth + 1) {
					return false
				}
			}
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			new_vals: [16]u16 = ---
			if ml > len(new_vals) { return false }
			for m_i in 0 ..< ml {
				pd := fn.phys_merge_dst[ms + m_i]
				pt := fn.phys_merge_then[ms + m_i]
				pe := fn.phys_merge_else[ms + m_i]
				if pd >= 32 || pt >= 32 || pe >= 32 { return false }
				tv := then_env[pt]
				ev := env[pe]
				if tv == ev {
					new_vals[m_i] = ev
				} else {
					nid, ok := sym_intern(sa, Sym_Node{op = .If_Merge, a = cond_id, b = tv, c = ev})
					if !ok { return false }
					new_vals[m_i] = nid
				}
			}
			for m_i in 0 ..< ml {
				pd := fn.phys_merge_dst[ms + m_i]
				env[pd] = new_vals[m_i]
				written[pd] = true
			}
			continue
		}

		if ins.phys_dst >= 32 { return false }
		nid: u16
		ok: bool
		#partial switch ins.op {
		case .Const_Int:
			nid, ok = sym_intern(sa, Sym_Node{op = .Const_I32, iv = ins.imm_i32})
		case .Const_Real:
			nid, ok = sym_intern(sa, Sym_Node{op = .Const_F64, fb = transmute(u64)ins.imm_f64})
		case .Const_Bool:
			nid, ok = sym_intern(sa, Sym_Node{op = .Const_Bool, iv = 1 if ins.imm_bool else 0})
		case .Add_I32:
			if ins.phys_a >= 32 || ins.phys_b >= 32 { return false }
			ea, eb := env[ins.phys_a], env[ins.phys_b]
			if ea > eb { ea, eb = eb, ea }
			nid, ok = sym_intern(sa, Sym_Node{op = .Add_I32, a = ea, b = eb})
		case .Sub_I32:
			if ins.phys_a >= 32 || ins.phys_b >= 32 { return false }
			ea, eb := env[ins.phys_a], env[ins.phys_b]
			// Canonicalize x - (-k) -> x + k
			nb := sa.nodes[eb]
			if nb.op == .Const_I32 && nb.iv < 0 && nb.iv > min(i32) {
				pos_c, ok_c := sym_intern(sa, Sym_Node{op = .Const_I32, iv = -nb.iv})
				if !ok_c { return false }
				x0, x1 := ea, pos_c
				if x0 > x1 { x0, x1 = x1, x0 }
				nid, ok = sym_intern(sa, Sym_Node{op = .Add_I32, a = x0, b = x1})
			} else {
				nid, ok = sym_intern(sa, Sym_Node{op = .Sub_I32, a = ea, b = eb})
			}
		case .Mul_I32:
			if ins.phys_a >= 32 || ins.phys_b >= 32 { return false }
			ea, eb := env[ins.phys_a], env[ins.phys_b]
			if ea > eb { ea, eb = eb, ea }
			nid, ok = sym_intern(sa, Sym_Node{op = .Mul_I32, a = ea, b = eb})
		case .Add_F64:
			if ins.phys_a >= 32 || ins.phys_b >= 32 { return false }
			ea, eb := env[ins.phys_a], env[ins.phys_b]
			if ea > eb { ea, eb = eb, ea }
			nid, ok = sym_intern(sa, Sym_Node{op = .Add_F64, a = ea, b = eb})
		case .Sub_F64:
			if ins.phys_a >= 32 || ins.phys_b >= 32 { return false }
			nid, ok = sym_intern(sa, Sym_Node{op = .Sub_F64, a = env[ins.phys_a], b = env[ins.phys_b]})
		case .Mul_F64:
			if ins.phys_a >= 32 || ins.phys_b >= 32 { return false }
			ea, eb := env[ins.phys_a], env[ins.phys_b]
			if ea > eb { ea, eb = eb, ea }
			nid, ok = sym_intern(sa, Sym_Node{op = .Mul_F64, a = ea, b = eb})
		case .Div_F64:
			if ins.phys_a >= 32 || ins.phys_b >= 32 { return false }
			nid, ok = sym_intern(sa, Sym_Node{op = .Div_F64, a = env[ins.phys_a], b = env[ins.phys_b]})
		case .Neg_F64:
			if ins.phys_a >= 32 { return false }
			nid, ok = sym_intern(sa, Sym_Node{op = .Neg_F64, a = env[ins.phys_a]})
		case .Abs_F64:
			if ins.phys_a >= 32 { return false }
			ea := env[ins.phys_a]
			na := sa.nodes[ea]
			if na.op == .Neg_F64 {
				ea = na.a
				na = sa.nodes[ea]
			}
			if na.op == .Sub_F64 {
				x0, x1 := na.a, na.b
				if x0 > x1 { x0, x1 = x1, x0 }
				nid, ok = sym_intern(sa, Sym_Node{op = .Abs_Diff_F64, a = x0, b = x1})
			} else {
				nid, ok = sym_intern(sa, Sym_Node{op = .Abs_F64, a = ea})
			}
		case .Sin_F64:
			if ins.phys_a >= 32 { return false }
			nid, ok = sym_intern(sa, Sym_Node{op = .Sin_F64, a = env[ins.phys_a]})
		case .Cos_F64:
			if ins.phys_a >= 32 { return false }
			nid, ok = sym_intern(sa, Sym_Node{op = .Cos_F64, a = env[ins.phys_a]})
		case .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64, .Eq_F64, .Ne_F64:
			if ins.phys_a >= 32 || ins.phys_b >= 32 { return false }
			ea, eb := env[ins.phys_a], env[ins.phys_b]
			sop: Sym_Op
			#partial switch ins.op {
			case .Lt_F64: sop = .Lt_F64
			case .Le_F64: sop = .Le_F64
			case .Gt_F64: sop = .Gt_F64
			case .Ge_F64: sop = .Ge_F64
			case .Eq_F64: sop = .Eq_F64; if ea > eb { ea, eb = eb, ea }
			case .Ne_F64: sop = .Ne_F64; if ea > eb { ea, eb = eb, ea }
			}
			nid, ok = sym_intern(sa, Sym_Node{op = sop, a = ea, b = eb})
		case .Not_Bool:
			if ins.phys_a >= 32 { return false }
			ea := env[ins.phys_a]
			na := sa.nodes[ea]
			flipped := false
			#partial switch na.op {
			case .Ge_F64: nid, ok = sym_intern(sa, Sym_Node{op = .Lt_F64, a = na.a, b = na.b}); flipped = true
			case .Gt_F64: nid, ok = sym_intern(sa, Sym_Node{op = .Le_F64, a = na.a, b = na.b}); flipped = true
			case .Le_F64: nid, ok = sym_intern(sa, Sym_Node{op = .Gt_F64, a = na.a, b = na.b}); flipped = true
			case .Lt_F64: nid, ok = sym_intern(sa, Sym_Node{op = .Ge_F64, a = na.a, b = na.b}); flipped = true
			}
			if !flipped {
				nid, ok = sym_intern(sa, Sym_Node{op = .Not_Bool, a = ea})
			}
		case .Select:
			if ins.phys_a >= 32 || ins.phys_b >= 32 || ins.phys_c >= 32 { return false }
			nid, ok = sym_intern(sa, Sym_Node{op = .Select, a = env[ins.phys_a], b = env[ins.phys_b], c = env[ins.phys_c]})
		case:
			return false
		}
		if !ok { return false }
		env[ins.phys_dst] = nid
		written[ins.phys_dst] = true
	}
	return true
}

@(private)
jit_steps_sym_equal :: proc(
	fn: ^Compiled_Function,
	a_start, a_end, b_start, b_end: u32,
	state_mask: u32,
) -> bool {
	sa: Sym_Arena
	env_a: [32]u16 = ---
	env_b: [32]u16 = ---
	for s in u32(0) ..< 32 {
		id, _ := sym_intern(&sa, Sym_Node{op = .Var, iv = i32(s)})
		env_a[s] = id
		env_b[s] = id
	}
	wa: [32]bool
	wb: [32]bool
	if !sym_eval_slice(fn, a_start, a_end, &sa, &env_a, &wa) { return false }
	if !sym_eval_slice(fn, b_start, b_end, &sa, &env_b, &wb) { return false }
	for s in u32(0) ..< 32 {
		if (state_mask & (u32(1) << s)) != 0 {
			if env_a[s] != env_b[s] { return false }
		}
	}
	return true
}

@(private)
jit_find_rolled_loop :: proc(fn: ^Compiled_Function, ip, end_ip: u32) -> (step_len, repeat_count, total_consumed: u32, exit_mode: Loop_Exit_Mode, if1_ip, if2_ip: u32) {
	rem := end_ip - ip
	if rem < 16 || fn.num_phys_regs > 32 { return 0, 0, 0, .None, 0, 0 }
	max_L := min(u32(36), rem / 8)
	// Candidate step ends at an .If_Block or .Select in [ip+1 ..< ip+max_L]
	for L in u32(2) ..= max_L {
		term := &fn.instrs[ip + L - 1]
		if term.op != .If_Block && term.op != .Select {
			continue
		}
		// Compute bitmask of slots read before written in [ip ..< ip+L] (the loop-carried state!)
		// plus slots written by the terminator (merge dsts or Select dst).
		state_mask := u32(0)
		written_so_far := u32(0)
		mark_reads :: proc(fn: ^Compiled_Function, s, e: u32, state_mask, written_so_far: ^u32) {
			for k in s ..< e {
				ins := &fn.instrs[k]
				if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
				if ins.phys_a < 32 && (written_so_far^ & (u32(1) << ins.phys_a)) == 0 { state_mask^ |= u32(1) << ins.phys_a }
				if ins.phys_b < 32 && (written_so_far^ & (u32(1) << ins.phys_b)) == 0 { state_mask^ |= u32(1) << ins.phys_b }
				if ins.phys_c < 32 && (written_so_far^ & (u32(1) << ins.phys_c)) == 0 { state_mask^ |= u32(1) << ins.phys_c }
				if ins.op == .If_Block {
					if ins.imm0 != INVALID_REG {
						tb := fn.blocks[ins.imm0]
						sub_w := written_so_far^
						mark_reads(fn, tb.instr_start, tb.instr_start + tb.instr_len, state_mask, &sub_w)
					}
					for m_i in 0 ..< int(ins.extra_len) {
						pd := fn.phys_merge_dst[int(ins.extra_start) + m_i]
						pe := fn.phys_merge_else[int(ins.extra_start) + m_i]
						if pe < 32 && (written_so_far^ & (u32(1) << pe)) == 0 { state_mask^ |= u32(1) << pe }
						if pd < 32 { state_mask^ |= u32(1) << pd; written_so_far^ |= u32(1) << pd }
					}
				} else if ins.phys_dst < 32 {
					written_so_far^ |= u32(1) << ins.phys_dst
				}
			}
		}
		mark_reads(fn, ip, ip + L, &state_mask, &written_so_far)
		if term.op == .Select && term.phys_dst < 32 {
			state_mask |= u32(1) << term.phys_dst
		}
		if state_mask == 0 { continue }

		// Count consecutive semantically identical steps (allowing ±4 instruction length variation from Pluma rewrites)
		cur := ip + L
		cnt := u32(1)
		for cur + 2 <= end_ip {
			// Scan for matching terminator near cur + L
			found_next := false
			min_nl := L > 4 ? L - 4 : u32(2)
			max_nl := min(L + 4, end_ip - cur)
			// Try exact length L first (fast path)
			if L <= max_nl && fn.instrs[cur + L - 1].op == term.op && fn.instrs[cur + L - 1].phys_dst == term.phys_dst {
				if jit_ssa_slice_equal(fn, ip, cur, L) || jit_steps_sym_equal(fn, ip, ip + L, cur, cur + L, state_mask) {
					cur += L
					cnt += 1
					found_next = true
				}
			}
			if !found_next {
				for nl in min_nl ..= max_nl {
					if nl == L { continue }
					nt := &fn.instrs[cur + nl - 1]
					if nt.op != term.op || nt.phys_dst != term.phys_dst { continue }
					if jit_steps_sym_equal(fn, ip, ip + L, cur, cur + nl, state_mask) {
						cur += nl
						cnt += 1
						found_next = true
						break
					}
				}
			}
			if !found_next { break }
		}
		if cnt >= 8 {
			mode, i1, i2 := jit_detect_loop_exit(fn, ip, L, cur, end_ip)
			// If this phase alignment has no early-exit (e.g. loop started at trap instead of guard),
			// check if starting at a later instruction inside [ip+1 ..< ip+L] yields an early-exit loop.
			if mode == .None && cnt >= 10 {
				for shift in u32(1) ..< L {
					sip := ip + shift
					if sip + L <= end_ip {
						t2 := &fn.instrs[sip + L - 1]
						if t2.op == .If_Block || t2.op == .Select {
							// Shifted loop ends near cur + shift (capped at end_ip)
							shifted_tail := min(cur + shift, end_ip)
							m2, _, _ := jit_detect_loop_exit(fn, sip, L, shifted_tail, end_ip)
							if m2 != .None {
								return 0, 0, 0, .None, 0, 0
							}
						}
					}
				}
			}
			return L, cnt, cur - ip, mode, i1, i2
		}
	}
	return 0, 0, 0, .None, 0, 0
}

@(private)
jit_detect_cycle_info :: proc(
	fn: ^Compiled_Function,
	ip, step_len, if1_ip, tail_start, root_end: u32,
	exit_mode: Loop_Exit_Mode,
) -> (ok: bool, brent: bool, x_slot, y_slot, iter_slot: u32) {
	if exit_mode == .None { return false, false, 0, 0, 0 }
	if1 := &fn.instrs[if1_ip]
	if if1.imm0 == INVALID_REG || if1.extra_len != 3 { return false, false, 0, 0, 0 }

	// Identify the 2 float state slots (x, y) and 1 pure +1 int counter slot (iter) from if1 merges.
	tb := fn.blocks[if1.imm0]
	ms := int(if1.extra_start)
	iter_s := INVALID_REG
	state_slots: [2]u32 = {INVALID_REG, INVALID_REG}
	n_state := 0
	for m_i in 0 ..< 3 {
		pd := fn.phys_merge_dst[ms + m_i]
		pt := fn.phys_merge_then[ms + m_i]
		pe := fn.phys_merge_else[ms + m_i]
		if pd != pe || pd >= 32 || pt >= 32 { return false, false, 0, 0, 0 }
		// Check if pt is defined inside tb as Add_I32(pd, +1) or Sub_I32(pd, -1)
		is_inc1 := false
		for k in tb.instr_start ..< tb.instr_start + tb.instr_len {
			ti := &fn.instrs[k]
			if ti.phys_dst == pt && (ti.op == .Add_I32 || ti.op == .Sub_I32) {
				other := INVALID_REG
				if ti.phys_a == pd { other = ti.phys_b }
				else if ti.op == .Add_I32 && ti.phys_b == pd { other = ti.phys_a }
				if other != INVALID_REG {
					for ck in tb.instr_start ..< k {
						ci := &fn.instrs[ck]
						if ci.phys_dst == other && ci.op == .Const_Int {
							if (ti.op == .Add_I32 && ci.imm_i32 == 1) || (ti.op == .Sub_I32 && ci.imm_i32 == -1) {
								is_inc1 = true
							}
						}
					}
				}
			}
		}
		if is_inc1 && iter_s == INVALID_REG {
			iter_s = pd
		} else if n_state < 2 {
			state_slots[n_state] = pd
			n_state += 1
		} else {
			return false, false, 0, 0, 0
		}
	}
	if iter_s == INVALID_REG || n_state != 2 { return false, false, 0, 0, 0 }

	// Verify iter_s is NOT read anywhere in [ip ..< ip + step_len] except the single +1 update inside tb!
	if jit_block_reads_slot(fn, ip, if1_ip, iter_s) { return false, false, 0, 0, 0 }
	if jit_block_reads_slot(fn, if1_ip + 1, ip + step_len, iter_s) { return false, false, 0, 0, 0 }
	iter_reads_in_tb := 0
	for k in tb.instr_start ..< tb.instr_start + tb.instr_len {
		ti := &fn.instrs[k]
		if ti.phys_a == iter_s || ti.phys_b == iter_s || ti.phys_c == iter_s {
			iter_reads_in_tb += 1
		}
	}
	if iter_reads_in_tb != 1 { return false, false, 0, 0, 0 }

	// Determine if x/y are dead after the loop (allowing full Brent cycle detection for all periods P>=1);
	// otherwise use Period-1 fixed-point detection which preserves exact (x, y) at loop_exit!
	dead_check_start := tail_start
	if exit_mode == .Guard_And_Trap {
		for tk in tail_start ..< min(tail_start + 12, root_end) {
			if fn.instrs[tk].op == .If_Block && jit_if_is_skip_else(fn, &fn.instrs[tk]) {
				dead_check_start = tk + 1
				break
			}
		}
		for dead_check_start < root_end {
			di := &fn.instrs[dead_check_start]
			if di.op == .Const_Real || di.op == .Mul_F64 || di.op == .Sin_F64 || di.op == .Cos_F64 {
				run_end := dead_check_start + 1
				for run_end < root_end {
					ro := fn.instrs[run_end].op
					if ro == .Const_Real || ro == .Mul_F64 || ro == .Sin_F64 || ro == .Cos_F64 {
						run_end += 1
					} else {
						break
					}
				}
				all_dead := true
				for rk in dead_check_start ..< run_end {
					rd := fn.instrs[rk].phys_dst
					if rd == state_slots[0] || rd == state_slots[1] || jit_block_reads_slot(fn, run_end, root_end, rd) {
						all_dead = false
						break
					}
				}
				if all_dead {
					dead_check_start = run_end
				}
			}
			break
		}
	}
	xy_dead := !jit_block_reads_slot(fn, dead_check_start, root_end, state_slots[0]) &&
	           !jit_block_reads_slot(fn, dead_check_start, root_end, state_slots[1])
	return true, xy_dead, state_slots[0], state_slots[1], iter_s
}

@(private)
jit_emit_ssa :: proc(a: ^Jit_Asm, fn: ^Compiled_Function, lay: ^Jit_Slot_Layout, allocator := context.allocator) {
	// 208-byte stack frame:
	// SP+0..15:    x29/x30
	// SP+16..95:   x19..x28
	// SP+96..159:  d8..d15
	// SP+160..163: err_out: u32
	// SP+164..167: loop_cnt: u32
	// SP+168..175: cycle_x_ref: f64
	// SP+176..183: cycle_y_ref: f64
	// SP+184..187: brent_step: u32
	// SP+188..191: brent_lim: u32
	emit32(a, 0xA9B3_7BFD) // STP x29, x30, [sp, #-208]!
	emit32(a, 0x9100_03FD) // MOV x29, sp
	emit32(a, 0xA901_53F3) // STP x19, x20, [sp, #16]
	emit32(a, 0xA902_5BF5) // STP x21, x22, [sp, #32]
	emit32(a, 0xA903_63F7) // STP x23, x24, [sp, #48]
	emit32(a, 0xA904_6BF9) // STP x25, x26, [sp, #64]
	emit32(a, 0xA905_73FB) // STP x27, x28, [sp, #80]
	emit32(a, 0x6D06_27E8) // STP d8, d9, [sp, #96]
	emit32(a, 0x6D07_2FEA) // STP d10, d11, [sp, #112]
	emit32(a, 0x6D08_37EC) // STP d12, d13, [sp, #128]
	emit32(a, 0x6D09_3FEE) // STP d14, d15, [sp, #144]
	emit32(a, 0xAA00_03F3) // MOV x19, x0 (inputs)
	emit32(a, 0xAA01_03F4) // MOV x20, x1 (outputs)
	emit32(a, 0xAA02_03F5) // MOV x21, x2 (regs_buf)
	emit32(a, 0xAA03_03F6) // MOV x22, x3 (trampolines)

	n_slots := max(int(fn.num_phys_regs), 1)
	pend := make([]Pend_Const, n_slots, allocator)
	defer delete(pend)
	sin_bl_sites := make([dynamic]u32, 0, 16, allocator)
	defer delete(sin_bl_sites)
	cos_bl_sites := make([dynamic]u32, 0, 16, allocator)
	defer delete(cos_bl_sites)

	gpr_dst := #force_inline proc(lay: ^Jit_Slot_Layout, slot, fb: u32) -> u32 {
		if slot != INVALID_REG && int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
			return u32(lay.gpr_reg[slot])
		}
		return fb
	}

	fp_dst := #force_inline proc(lay: ^Jit_Slot_Layout, slot, fb: u32) -> u32 {
		if slot != INVALID_REG && int(slot) < len(lay.fp_reg) && lay.fp_reg[slot] >= 0 {
			return u32(lay.fp_reg[slot])
		}
		return fb
	}

	emit_store_const_slot :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, slot: u32, p: Pend_Const) {
		switch p.kind {
		case .None:
		case .Int:
			if int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
				emit_mov_u32(a, u32(lay.gpr_reg[slot]), u32(p.i))
			} else {
				emit_mov_u32(a, X0, u32(p.i))
				emit_str_w_slot(a, X0, X21, slot)
			}
		case .Bool:
			v := u32(p.b ? 1 : 0)
			if int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
				emit32(a, 0x5280_0000 | (v << 5) | u32(lay.gpr_reg[slot]))
			} else {
				emit32(a, 0x5280_0000 | (v << 5) | X0)
				emit_str_w_slot(a, X0, X21, slot)
			}
		case .Real:
			if int(slot) < len(lay.fp_reg) && lay.fp_reg[slot] >= 0 {
				emit_mov_f64(a, u32(lay.fp_reg[slot]), p.r)
			} else {
				emit_mov_u64(a, X0, transmute(u64)p.r)
				emit_str_x_off(a, X0, X21, slot)
			}
		}
	}

	flush_slot :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, pend: []Pend_Const, slot: u32) {
		if slot == INVALID_REG || int(slot) >= len(pend) {
			return
		}
		if pend[slot].kind != .None && !pend[slot].materialized {
			emit_store_const_slot(a, lay, slot, pend[slot])
			pend[slot].materialized = true
		}
	}

	flush_all :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, pend: []Pend_Const) {
		for s in 0 ..< len(pend) {
			if pend[s].kind != .None && !pend[s].materialized {
				emit_store_const_slot(a, lay, u32(s), pend[s])
			}
			pend[s] = {}
		}
	}

	get_w_in :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, pend: []Pend_Const, slot, fb: u32) -> u32 {
		flush_slot(a, lay, pend, slot)
		if slot != INVALID_REG && int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
			return u32(lay.gpr_reg[slot])
		}
		emit_ldr_w_slot(a, fb, X21, slot)
		return fb
	}

	get_d_in :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, pend: []Pend_Const, slot, fb: u32) -> u32 {
		flush_slot(a, lay, pend, slot)
		if slot != INVALID_REG && int(slot) < len(lay.fp_reg) && lay.fp_reg[slot] >= 0 {
			return u32(lay.fp_reg[slot])
		}
		if slot != INVALID_REG && int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
			emit32(a, 0x9E67_0000 | (u32(lay.gpr_reg[slot]) << 5) | fb)
			return fb
		}
		emit_ldr_d_off(a, fb, X21, slot)
		return fb
	}

	get_x_raw :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, pend: []Pend_Const, slot, fb: u32) -> u32 {
		flush_slot(a, lay, pend, slot)
		if slot != INVALID_REG && int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
			return u32(lay.gpr_reg[slot])
		}
		if slot != INVALID_REG && int(slot) < len(lay.fp_reg) && lay.fp_reg[slot] >= 0 {
			emit32(a, 0x9E66_0000 | (u32(lay.fp_reg[slot]) << 5) | fb)
			return fb
		}
		emit_ldr_x_off(a, fb, X21, slot)
		return fb
	}

	commit_w :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, reg, slot: u32) {
		if slot != INVALID_REG && int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
			emit_mov_w(a, u32(lay.gpr_reg[slot]), reg)
			return
		}
		emit_str_w_slot(a, reg, X21, slot)
	}

	commit_d :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, dd, slot: u32) {
		if slot != INVALID_REG && int(slot) < len(lay.fp_reg) && lay.fp_reg[slot] >= 0 {
			emit_mov_d(a, u32(lay.fp_reg[slot]), dd)
			return
		}
		if slot != INVALID_REG && int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
			emit32(a, 0x9E66_0000 | (dd << 5) | u32(lay.gpr_reg[slot]))
			return
		}
		emit_str_d_off(a, dd, X21, slot)
	}

	commit_x_raw :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, rx, slot: u32) {
		if slot != INVALID_REG && int(slot) < len(lay.gpr_reg) && lay.gpr_reg[slot] >= 0 {
			emit_mov_x(a, u32(lay.gpr_reg[slot]), rx)
			return
		}
		if slot != INVALID_REG && int(slot) < len(lay.fp_reg) && lay.fp_reg[slot] >= 0 {
			emit32(a, 0x9E67_0000 | (rx << 5) | u32(lay.fp_reg[slot]))
			return
		}
		emit_str_x_off(a, rx, X21, slot)
	}

	emit_copy_slot :: proc(a: ^Jit_Asm, lay: ^Jit_Slot_Layout, pd, ps: u32) {
		if pd == ps {
			return
		}
		df := pd != INVALID_REG && int(pd) < len(lay.fp_reg) ? lay.fp_reg[pd] : -1
		sf := ps != INVALID_REG && int(ps) < len(lay.fp_reg) ? lay.fp_reg[ps] : -1
		if df >= 0 && sf >= 0 {
			emit_mov_d(a, u32(df), u32(sf))
			return
		}
		dg := pd != INVALID_REG && int(pd) < len(lay.gpr_reg) ? lay.gpr_reg[pd] : -1
		sg := ps != INVALID_REG && int(ps) < len(lay.gpr_reg) ? lay.gpr_reg[ps] : -1
		if dg >= 0 && sg >= 0 {
			emit_mov_x(a, u32(dg), u32(sg))
			return
		}
		// Generic fallback via X0
		rx := X0
		if sg >= 0 {
			rx = u32(sg)
		} else if sf >= 0 {
			emit32(a, 0x9E66_0000 | (u32(sf) << 5) | X0)
		} else {
			emit_ldr_x_off(a, X0, X21, ps)
		}
		if dg >= 0 {
			emit_mov_x(a, u32(dg), rx)
		} else if df >= 0 {
			emit32(a, 0x9E67_0000 | (rx << 5) | u32(df))
		} else {
			emit_str_x_off(a, rx, X21, pd)
		}
	}

	emit_const_mod_scalar :: proc(a: ^Jit_Asm, wa, wd: u32, d: i32, nonneg_a: bool) {
		if d == 0 {
			emit_b_trap(a, .Division_By_Zero)
			return
		}
		if d == 1 || d == -1 {
			emit32(a, 0x5280_0000 | wd)
			return
		}
		if d > 1 && (u32(d) & (u32(d) - 1)) == 0 && nonneg_a {
			mask := u32(d) - 1
			emit_mov_u32(a, X16, mask)
			emit32(a, 0x0A00_0000 | (X16 << 16) | (wa << 5) | wd) // AND Wd, Wa, W16
			return
		}
		if d >= 3 && nonneg_a {
			m, s := magic_u32_nonneg(u32(d))
			emit_mov_u32(a, X16, m)
			emit32(a, 0x9BA0_7C00 | (X16 << 16) | (wa << 5) | X2) // UMULL X2, Wa, W16
			emit32(a, 0xD340_FC00 | ((32 + s) << 16) | (X2 << 5) | X2) // LSR X2, X2, #(32+s)
			emit_mov_u32(a, X16, u32(d))
			emit32(a, 0x1B00_8000 | (X16 << 16) | (wa << 10) | (X2 << 5) | wd) // MSUB Wd, W2, W16, Wa
			return
		}
		if d != min(i32) {
			m, s, add_s := magic_i32_signed(d)
			emit_mov_u32(a, X16, u32(m))
			emit32(a, 0x9B20_7C00 | (X16 << 16) | (wa << 5) | X2) // SMULL X2, Wa, W16
			emit32(a, 0x9340_FC00 | (u32(32) << 16) | (X2 << 5) | X2) // ASR X2, X2, #32
			if add_s > 0 {
				emit32(a, 0x0B00_0000 | (wa << 16) | (X2 << 5) | X2) // ADD W2, W2, Wa
			} else if add_s < 0 {
				emit32(a, 0x4B00_0000 | (wa << 16) | (X2 << 5) | X2) // SUB W2, W2, Wa
			}
			if s > 0 {
				emit32(a, 0x1300_7C00 | (s << 16) | (X2 << 5) | X2) // ASR W2, W2, #s
			}
			emit32(a, 0x531F_7C00 | (X2 << 5) | X16) // LSR W16, W2, #31
			emit32(a, 0x0B00_0000 | (X16 << 16) | (X2 << 5) | X2) // ADD W2, W2, W16
			emit_mov_u32(a, X16, u32(d))
			emit32(a, 0x1B00_8000 | (X16 << 16) | (wa << 10) | (X2 << 5) | wd)
			return
		}
		emit_mov_u32(a, X16, u32(d))
		emit32(a, 0x1AC0_0C02 | (X16 << 16) | (wa << 5))
		emit32(a, 0x1B00_8000 | (X16 << 16) | (wa << 10) | (X2 << 5) | wd)
	}

	frames: [DEFAULT_MAX_PROC_DEPTH + 4]Jit_Emit_Frame
	root := fn.blocks[0]
	frames[0] = Jit_Emit_Frame{ip = root.instr_start, end_ip = root.instr_start + root.instr_len}
	sp := 1

	for sp > 0 && !a.failed {
		fr := &frames[sp - 1]
		if fr.ip >= fr.end_ip {
			if sp == 1 {
				flush_all(a, lay, pend)
				sp = 0
				break
			}
			if fr.is_loop {
				flush_all(a, lay, pend)
				if fr.has_cycle_exit {
					// Exact bit-for-bit cycle/fixed-point check:
					// If (x, y) == (x_ref, y_ref) bit-for-bit, all remaining iterations are guaranteed
					// to repeat the same non-trapping cycle, so add (loop_cnt - 1) to iter and exit!
					dx := get_d_in(a, lay, pend, fr.cycle_x_slot, D0)
					dy := get_d_in(a, lay, pend, fr.cycle_y_slot, D1)
					emit32(a, 0x9E66_0000 | (dx << 5) | X0) // FMOV X0, Dx
					emit32(a, 0xF940_57E1) // LDR X1, [SP, #168] (x_ref)
					emit32(a, 0xEB01_001F) // CMP X0, X1
					b_nc1 := a.len_words
					emit32(a, 0x5400_0000) // B.NE no_cycle
					emit32(a, 0x9E66_0000 | (dy << 5) | X0) // FMOV X0, Dy
					emit32(a, 0xF940_5BE1) // LDR X1, [SP, #176] (y_ref)
					emit32(a, 0xEB01_001F) // CMP X0, X1
					b_nc2 := a.len_words
					emit32(a, 0x5400_0000) // B.NE no_cycle
					// Cycle hit! iter += (loop_cnt - 1)
					emit32(a, 0xB940_A7E0) // LDR W0, [SP, #164]
					emit32(a, 0x5100_0400) // SUB W0, W0, #1
					wi := get_w_in(a, lay, pend, fr.cycle_iter_slot, X1)
					emit32(a, 0x0B00_0000 | (X0 << 16) | (wi << 5) | wi) // ADD Wi, Wi, W0
					commit_w(a, lay, wi, fr.cycle_iter_slot)
					fr.loop_exit_patch3 = a.len_words
					emit32(a, 0x1400_0000) // B loop_exit

					nc_idx := a.len_words
					patch_bcond_imm19(a, b_nc1, nc_idx, COND_NE)
					patch_bcond_imm19(a, b_nc2, nc_idx, COND_NE)
					if fr.cycle_brent {
						// Brent's power-of-2 tortoise update
						emit32(a, 0xB940_BBE0) // LDR W0, [SP, #184] (brent_step)
						emit32(a, 0x1100_0400) // ADD W0, W0, #1
						emit32(a, 0xB940_BFE1) // LDR W1, [SP, #188] (brent_lim)
						emit32(a, 0x6B01_001F) // CMP W0, W1
						b_bskip := a.len_words
						emit32(a, 0x5400_0000) // B.NE brent_store
						emit32(a, 0xFD00_57E0 | dx) // STR Dx, [SP, #168]
						emit32(a, 0xFD00_5BE0 | dy) // STR Dy, [SP, #176]
						emit32(a, 0x531F_7821) // LSL W1, W1, #1 (UBFM W1, W1, #31, #30)
						emit32(a, 0xB900_BFE1) // STR W1, [SP, #188]
						emit32(a, 0x5280_0000) // MOV W0, #0
						bstore_idx := a.len_words
						patch_bcond_imm19(a, b_bskip, bstore_idx, COND_NE)
						emit32(a, 0xB900_BBE0) // STR W0, [SP, #184]
					} else {
						// Period-1 fixed point only (preserves exact x, y for subsequent loop)
						emit32(a, 0xFD00_57E0 | dx) // STR Dx, [SP, #168]
						emit32(a, 0xFD00_5BE0 | dy) // STR Dy, [SP, #176]
					}
				}
				emit32(a, 0xB940_A7E0) // LDR W0, [SP, #164]
				emit32(a, 0x7100_0400) // SUBS W0, W0, #1
				emit32(a, 0xB900_A7E0) // STR W0, [SP, #164]
				b_back := a.len_words
				emit32(a, 0x5400_0000) // B.NE loop_head
				patch_bcond_imm19(a, b_back, fr.loop_head, COND_NE)
				loop_exit := a.len_words
				if fr.loop_exit_patch1 != 0 {
					patch_b_imm26(a, fr.loop_exit_patch1, loop_exit)
				}
				if fr.loop_exit_patch2 != 0 {
					patch_b_imm26(a, fr.loop_exit_patch2, loop_exit)
				}
				if fr.loop_exit_patch3 != 0 {
					patch_b_imm26(a, fr.loop_exit_patch3, loop_exit)
				}
				sp -= 1
				continue
			}
			flush_all(a, lay, pend)
			parent := &frames[sp - 2]
			if_ins := &fn.instrs[parent.if_instr]
			ms := int(if_ins.extra_start)
			ml := int(if_ins.extra_len)
			if parent.phase == 1 {
				for m_i in 0 ..< ml {
					emit_copy_slot(a, lay, fn.phys_merge_dst[ms + m_i], fn.phys_merge_then[ms + m_i])
				}
				if parent.skip_else {
					// If this is the monotonic trap (if2) inside a Guard_And_Trap rolled loop,
					// jumping directly to loop_exit after the trap fires skips all remaining iterations.
					if parent.is_loop && parent.exit_mode == .Guard_And_Trap && parent.if_instr == parent.loop_if2 {
						parent.loop_exit_patch2 = a.len_words
						emit32(a, 0x1400_0000) // B loop_exit (patched at loop end)
					}
					if parent.is_loop && ((parent.exit_mode == .Single_Guard && parent.if_instr == parent.loop_if1) ||
					   (parent.exit_mode == .Guard_And_Trap && parent.if_instr == parent.loop_if1)) {
						// Defer patching else_patch to loop_exit!
						parent.loop_exit_patch1 = parent.else_patch
					} else {
						patch_b_imm26(a, parent.else_patch, a.len_words)
					}
					parent.phase = 0
					sp -= 1
					continue
				}
				parent.after_patch = a.len_words
				emit32(a, 0x1400_0000) // B after
				patch_b_imm26(a, parent.else_patch, a.len_words)
				parent.phase = 2
				if if_ins.imm1 != INVALID_REG {
					eb := fn.blocks[if_ins.imm1]
					fr.ip = eb.instr_start
					fr.end_ip = eb.instr_start + eb.instr_len
				} else {
					fr.ip = 0
					fr.end_ip = 0
				}
				continue
			}
			for m_i in 0 ..< ml {
				emit_copy_slot(a, lay, fn.phys_merge_dst[ms + m_i], fn.phys_merge_else[ms + m_i])
			}
			patch_b_imm26(a, parent.after_patch, a.len_words)
			parent.phase = 0
			sp -= 1
			continue
		}

		// Detect and roll repeated top-level SSA step chains into compact counted ARM64 loops.
		if sp == 1 && fr.phase == 0 && !fr.is_loop {
			step_len, rep_cnt, tot_cons, exit_mode, l_if1, l_if2 := jit_find_rolled_loop(fn, fr.ip, fr.end_ip)
			if rep_cnt >= 8 {
				flush_all(a, lay, pend)
				emit_mov_u32(a, X0, rep_cnt)
				emit32(a, 0xB900_A7E0) // STR W0, [SP, #164]
				cyc_ok, cyc_brent, cyc_x, cyc_y, cyc_iter := jit_detect_cycle_info(fn, fr.ip, step_len, l_if1, fr.ip + tot_cons, fr.end_ip, exit_mode)
				if cyc_ok {
					dx := get_d_in(a, lay, pend, cyc_x, D0)
					dy := get_d_in(a, lay, pend, cyc_y, D1)
					emit32(a, 0xFD00_57E0 | dx) // STR Dx, [SP, #168]
					emit32(a, 0xFD00_5BE0 | dy) // STR Dy, [SP, #176]
					if cyc_brent {
						emit32(a, 0xB900_BBFF) // STR WZR, [SP, #184] (brent_step = 0)
						emit32(a, 0x5280_0020) // MOV W0, #1
						emit32(a, 0xB900_BFE0) // STR W0, [SP, #188] (brent_lim = 1)
					}
				}
				loop_head := a.len_words
				loop_start := fr.ip
				fr.ip += tot_cons
				frames[sp] = Jit_Emit_Frame{
					ip              = loop_start,
					end_ip          = loop_start + step_len,
					is_loop         = true,
					loop_head       = loop_head,
					exit_mode       = exit_mode,
					loop_if1        = l_if1,
					loop_if2        = l_if2,
					has_cycle_exit  = cyc_ok,
					cycle_brent     = cyc_brent,
					cycle_x_slot    = cyc_x,
					cycle_y_slot    = cyc_y,
					cycle_iter_slot = cyc_iter,
				}
				sp += 1
				continue
			}
		}

		ip := fr.ip
		fr.ip += 1
		ins := &fn.instrs[ip]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}

		#partial switch ins.op {
		case .Const_Int:
			if int(ins.phys_dst) < len(pend) {
				pend[ins.phys_dst] = Pend_Const{kind = .Int, i = ins.imm_i32}
			}
		case .Const_Real:
			if int(ins.phys_dst) < len(pend) {
				pend[ins.phys_dst] = Pend_Const{kind = .Real, r = ins.imm_f64}
			}
		case .Const_Bool:
			if int(ins.phys_dst) < len(pend) {
				pend[ins.phys_dst] = Pend_Const{kind = .Bool, b = ins.imm_bool}
			}

		case .Load_Input:
			ch := ins.imm0
			dd := fp_dst(lay, ins.phys_dst, D0)
			emit_ldr_d_off(a, dd, X19, ch)
			emit_check_d_finite(a, dd, .Non_Finite_Input)
			if fn.clamp_inputs {
				emit_mov_f64(a, D1, fn.domain[2*int(ch)])
				emit32(a, 0x1E61_2000 | (dd << 5))               // FCMP Dd, D1
				emit32(a, 0x1E60_4C20 | (dd << 16) | dd)          // FCSEL Dd, D1, Dd, MI
				emit_mov_f64(a, D1, fn.domain[2*int(ch) + 1])
				emit32(a, 0x1E61_2000 | (dd << 5))               // FCMP Dd, D1
				emit32(a, 0x1E60_CC20 | (dd << 16) | dd)          // FCSEL Dd, D1, Dd, GT
			}
			commit_d(a, lay, dd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Output_Store:
			ch := ins.imm0
			da := get_d_in(a, lay, pend, ins.phys_a, D0)
			emit_check_d_finite(a, da, .Domain_Math_Error)
			if fn.clamp_inputs {
				emit_mov_f64(a, D1, fn.range[2*int(ch)])
				emit32(a, 0x1E61_2000 | (da << 5))
				emit32(a, 0x1E60_4C20 | (da << 16) | D0)
				emit_mov_f64(a, D1, fn.range[2*int(ch) + 1])
				emit32(a, 0x1E61_2000 | (D0 << 5))
				emit32(a, 0x1E60_CC20 | (D0 << 16) | D0)
				emit_str_d_off(a, D0, X20, ch)
			} else {
				emit_str_d_off(a, da, X20, ch)
			}

		case .Cvi_Real:
			da := get_d_in(a, lay, pend, ins.phys_a, D0)
			emit32(a, 0x1E65_C000 | (da << 5) | D0) // FRINTZ D0, Da
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				emit_mov_f64(a, D1, MIN_I32_F64)
				emit32(a, 0x1E61_2000) // FCMP D0, D1
				emit_bcond_trap(a, COND_LT, .Range_Check_Error)
				emit_mov_f64(a, D1, MAX_I32_F64)
				emit32(a, 0x1E61_2000) // FCMP D0, D1
				emit_bcond_trap(a, COND_HI, .Range_Check_Error)
			}
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x1E78_0000 | wd) // FCVTZS Wd, D0
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Cvr_Int:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			dd := fp_dst(lay, ins.phys_dst, D0)
			emit32(a, 0x1E62_0000 | (wa << 5) | dd) // SCVTF Dd, Wa
			commit_d(a, lay, dd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Trunc_Real, .Floor_Real, .Ceil_Real:
			da := get_d_in(a, lay, pend, ins.phys_a, D0)
			dd := fp_dst(lay, ins.phys_dst, D0)
			base := u32(0x1E65_C000)
			if ins.op == .Floor_Real { base = 0x1E65_4000 } else if ins.op == .Ceil_Real { base = 0x1E64_C000 }
			emit32(a, base | (da << 5) | dd)
			commit_d(a, lay, dd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Round_Real:
			da := get_d_in(a, lay, pend, ins.phys_a, D0)
			emit_mov_d(a, D0, da)
			emit32(a, 0x1E60_C001) // FABS D1, D0
			emit_mov_f64(a, D2, F64_EXACT_INT_BOUND)
			emit32(a, 0x1E62_2020) // FCMP D1, D2
			skip_idx := a.len_words
			emit32(a, 0)
			emit32(a, 0x1E65_4001) // FRINTM D1, D0
			emit32(a, 0x1E61_3802) // FSUB D2, D0, D1
			emit_mov_f64(a, D3, 0.5)
			emit32(a, 0x1E63_2040) // FCMP D2, D3
			emit_mov_f64(a, D3, 1.0)
			emit32(a, 0x1E63_2822) // FADD D2, D1, D3
			emit32(a, 0x1E61_AC40) // FCSEL D0, D2, D1, GE
			if !a.failed {
				a.buf[skip_idx] = 0x5400_0000 | ((a.len_words - skip_idx) << 5) | COND_CS
			}
			commit_d(a, lay, D0, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Add_I32, .Sub_I32:
			has_cb := int(ins.phys_b) < len(pend) && pend[ins.phys_b].kind == .Int && !pend[ins.phys_b].materialized
			has_ca := ins.op == .Add_I32 && int(ins.phys_a) < len(pend) && pend[ins.phys_a].kind == .Int && !pend[ins.phys_a].materialized
			if has_cb || has_ca {
				slot_v := has_cb ? ins.phys_a : ins.phys_b
				cv := has_cb ? pend[ins.phys_b].i : pend[ins.phys_a].i
				if cv >= 0 && cv < 4096 {
					wv := get_w_in(a, lay, pend, slot_v, X0)
					wd := gpr_dst(lay, ins.phys_dst, X0)
					op_imm := ins.op == .Add_I32 ? u32(0x1100_0000) : u32(0x5100_0000)
					emit32(a, op_imm | (u32(cv) << 10) | (wv << 5) | wd)
					commit_w(a, lay, wd, ins.phys_dst)
					if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }
					continue
				}
			}
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			base := ins.op == .Add_I32 ? u32(0x0B00_0000) : u32(0x4B00_0000)
			emit32(a, base | (wb << 16) | (wa << 5) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Mul_I32:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x1B00_7C00 | (wb << 16) | (wa << 5) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Neg_I32:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x4B00_03E0 | (wa << 16) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Abs_I32:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x7100_001F | (wa << 5))
			emit32(a, 0x5A80_A400 | (wa << 16) | (wa << 5) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .And_I32, .Or_I32, .Xor_I32:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			base := u32(0x0A00_0000)
			if ins.op == .Or_I32 { base = 0x2A00_0000 } else if ins.op == .Xor_I32 { base = 0x4A00_0000 }
			emit32(a, base | (wb << 16) | (wa << 5) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Not_I32:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x2A20_03E0 | (wa << 16) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Bitshift_I32:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			emit_mov_w(a, X0, wa)
			emit_mov_w(a, X1, wb)
			emit32(a, 0x3400_0000 | (u32(13) << 5) | X1)
			emit32(a, 0x7100_803F)
			emit32(a, 0x5400_0000 | (u32(7) << 5) | COND_GE)
			emit32(a, 0x3100_803F)
			emit32(a, 0x5400_0000 | (u32(5) << 5) | COND_LE)
			emit32(a, 0x7100_003F)
			emit32(a, 0x5400_0000 | (u32(5) << 5) | COND_LT)
			emit32(a, 0x1AC1_2000)
			emit32(a, 0x1400_0005)
			emit32(a, 0x5280_0000)
			emit32(a, 0x1400_0003)
			emit32(a, 0x4B01_03E1)
			emit32(a, 0x1AC1_2400)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			commit_w(a, lay, X0, ins.phys_dst)
			_ = wd
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Idiv_I32:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				emit32(a, 0x3500_0000 | (u32(2) << 5) | wb)
				emit_b_trap(a, .Division_By_Zero)
				emit32(a, 0x3100_041F | (wb << 5))
				emit32(a, 0x5400_0000 | (u32(5) << 5) | COND_NE)
				emit32(a, 0x52A0_0002 | (0x8000 << 5))
				emit32(a, 0x6B02_001F | (wa << 5))
				emit32(a, 0x5400_0000 | (u32(2) << 5) | COND_NE)
				emit_b_trap(a, .Range_Check_Error)
			}
			emit32(a, 0x1AC0_0C00 | (wb << 16) | (wa << 5) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Mod_I32:
			if int(ins.phys_b) < len(pend) && pend[ins.phys_b].kind == .Int && pend[ins.phys_b].i != 0 {
				wa := get_w_in(a, lay, pend, ins.phys_a, X0)
				wd := gpr_dst(lay, ins.phys_dst, X0)
				emit_const_mod_scalar(a, wa, wd, pend[ins.phys_b].i, (ins.flags & SSA_FLAG_NONNEG_A) != 0)
				commit_w(a, lay, wd, ins.phys_dst)
				if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }
				continue
			}
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				emit32(a, 0x3500_0000 | (u32(2) << 5) | wb)
				emit_b_trap(a, .Division_By_Zero)
			}
			emit32(a, 0x3100_041F | (wb << 5))
			emit32(a, 0x5400_0000 | (u32(3) << 5) | COND_NE)
			emit32(a, 0x5280_0000 | wd)
			emit32(a, 0x1400_0003)
			emit32(a, 0x1AC0_0C02 | (wb << 16) | (wa << 5))
			emit32(a, 0x1B00_8000 | (wb << 16) | (wa << 10) | (X2 << 5) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Add_F64, .Sub_F64, .Mul_F64, .Div_F64:
			da: u32
			db: u32
			has_cb := int(ins.phys_b) < len(pend) && pend[ins.phys_b].kind == .Real && !pend[ins.phys_b].materialized
			has_ca := (ins.op == .Add_F64 || ins.op == .Mul_F64) && int(ins.phys_a) < len(pend) && pend[ins.phys_a].kind == .Real && !pend[ins.phys_a].materialized
			if has_cb {
				da = get_d_in(a, lay, pend, ins.phys_a, D0)
				emit_mov_f64(a, D1, pend[ins.phys_b].r)
				db = D1
			} else if has_ca {
				da = get_d_in(a, lay, pend, ins.phys_b, D0)
				emit_mov_f64(a, D1, pend[ins.phys_a].r)
				db = D1
			} else {
				da = get_d_in(a, lay, pend, ins.phys_a, D0)
				db = get_d_in(a, lay, pend, ins.phys_b, D1)
			}
			dd := fp_dst(lay, ins.phys_dst, D0)
			if ins.op == .Div_F64 && (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				emit32(a, 0x1E60_2008 | (db << 5)) // FCMP Db, #0.0
				emit_bcond_trap(a, COND_EQ, .Division_By_Zero)
			}
			base := u32(0x1E60_2800)
			#partial switch ins.op {
			case .Add_F64: base = 0x1E60_2800
			case .Sub_F64: base = 0x1E60_3800
			case .Mul_F64: base = 0x1E60_0800
			case .Div_F64: base = 0x1E60_1800
			}
			emit32(a, base | (db << 16) | (da << 5) | dd)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				emit_check_d_finite(a, dd, .Domain_Math_Error)
			}
			commit_d(a, lay, dd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Neg_F64, .Abs_F64, .Sqrt_F64:
			da := get_d_in(a, lay, pend, ins.phys_a, D0)
			dd := fp_dst(lay, ins.phys_dst, D0)
			if ins.op == .Sqrt_F64 && (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				emit32(a, 0x1E60_2008 | (da << 5)) // FCMP Da, #0.0
				emit_bcond_trap(a, COND_LT, .Domain_Math_Error)
			}
			base := u32(0x1E61_4000)
			if ins.op == .Abs_F64 { base = 0x1E60_C000 } else if ins.op == .Sqrt_F64 { base = 0x1E61_C000 }
			emit32(a, base | (da << 5) | dd)
			commit_d(a, lay, dd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Sin_F64, .Cos_F64:
			da := get_d_in(a, lay, pend, ins.phys_a, D0)
			emit_mov_d(a, D0, da)
			bl_idx := a.len_words
			emit32(a, 0x9400_0000) // BL fast_sin_stub / fast_cos_stub (patched below)
			if ins.op == .Sin_F64 {
				append(&sin_bl_sites, bl_idx)
			} else {
				append(&cos_bl_sites, bl_idx)
			}
			commit_d(a, lay, D0, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Ln_F64, .Log_F64, .Atan_F64, .Exp_F64:
			da := get_d_in(a, lay, pend, ins.phys_a, D0)
			emit_mov_d(a, D0, da)
			if ins.op == .Atan_F64 || ins.op == .Exp_F64 {
				db := get_d_in(a, lay, pend, ins.phys_b, D1)
				emit_mov_d(a, D1, db)
			}
			emit32(a, 0x9102_83E0) // ADD X0, SP, #160
			emit32(a, 0xB900_A3FF) // STR WZR, [SP, #160]
			tramp_slot: u32
			#partial switch ins.op {
			case .Sin_F64:  tramp_slot = 0
			case .Cos_F64:  tramp_slot = 1
			case .Ln_F64:   tramp_slot = 2
			case .Log_F64:  tramp_slot = 3
			case .Atan_F64: tramp_slot = 4
			case .Exp_F64:  tramp_slot = 5
			}
			emit_ldr_x_off(a, X16, X22, tramp_slot)
			emit32(a, 0xD63F_0200) // BLR X16
			emit32(a, 0xB940_A3E0) // LDR W0, [SP, #160]
			emit32(a, 0x3400_0000 | (u32(2) << 5) | X0)
			emit_b_trap(a, .None)
			commit_d(a, lay, D0, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x6B00_001F | (wb << 16) | (wa << 5))
			cond: u32 = COND_EQ
			#partial switch ins.op {
			case .Eq_I32: cond = COND_EQ
			case .Ne_I32: cond = COND_NE
			case .Lt_I32: cond = COND_LT
			case .Le_I32: cond = COND_LE
			case .Gt_I32: cond = COND_GT
			case .Ge_I32: cond = COND_GE
			}
			emit32(a, 0x1A9F_07E0 | ((cond ~ 1) << 12) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64:
			da := get_d_in(a, lay, pend, ins.phys_a, D0)
			db: u32
			if int(ins.phys_b) < len(pend) && pend[ins.phys_b].kind == .Real && !pend[ins.phys_b].materialized {
				emit_mov_f64(a, D1, pend[ins.phys_b].r)
				db = D1
			} else {
				db = get_d_in(a, lay, pend, ins.phys_b, D1)
			}
			emit32(a, 0x1E60_2000 | (db << 16) | (da << 5))
			cond: u32 = COND_EQ
			#partial switch ins.op {
			case .Eq_F64: cond = COND_EQ
			case .Ne_F64: cond = COND_NE
			case .Lt_F64: cond = COND_MI
			case .Le_F64: cond = COND_LS
			case .Gt_F64: cond = COND_GT
			case .Ge_F64: cond = COND_GE
			}
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x1A9F_07E0 | ((cond ~ 1) << 12) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Eq_Bool, .Ne_Bool:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x6B00_001F | (wb << 16) | (wa << 5))
			cond := ins.op == .Eq_Bool ? COND_EQ : COND_NE
			emit32(a, 0x1A9F_07E0 | ((cond ~ 1) << 12) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .And_Bool, .Or_Bool, .Xor_Bool:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wb := get_w_in(a, lay, pend, ins.phys_b, X1)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			base := u32(0x0A00_0000)
			if ins.op == .Or_Bool { base = 0x2A00_0000 } else if ins.op == .Xor_Bool { base = 0x4A00_0000 }
			emit32(a, base | (wb << 16) | (wa << 5) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Not_Bool:
			wa := get_w_in(a, lay, pend, ins.phys_a, X0)
			wd := gpr_dst(lay, ins.phys_dst, X0)
			emit32(a, 0x5200_0000 | (wa << 5) | wd)
			commit_w(a, lay, wd, ins.phys_dst)
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }

		case .Select:
			wc := get_w_in(a, lay, pend, ins.phys_a, X0)
			emit32(a, 0x7100_001F | (wc << 5)) // CMP Wc, #0
			if ins.res_type == TYPE_SET_REAL {
				dt := get_d_in(a, lay, pend, ins.phys_b, D0)
				df := get_d_in(a, lay, pend, ins.phys_c, D1)
				dd := fp_dst(lay, ins.phys_dst, D0)
				emit32(a, 0x1E60_1C00 | (df << 16) | (dt << 5) | dd) // FCSEL Dd, Dt, Df, NE
				commit_d(a, lay, dd, ins.phys_dst)
			} else {
				xt := get_x_raw(a, lay, pend, ins.phys_b, X1)
				xf := get_x_raw(a, lay, pend, ins.phys_c, X2)
				xd := gpr_dst(lay, ins.phys_dst, X0)
				emit32(a, 0x9A80_1000 | (xf << 16) | (xt << 5) | xd) // CSEL Xd, Xt, Xf, NE
				commit_x_raw(a, lay, xd, ins.phys_dst)
			}
			if int(ins.phys_dst) < len(pend) { pend[ins.phys_dst] = {} }
			// If this Select is the monotonic trap (loop_if2) in a Guard_And_Trap rolled loop,
			// exit the loop immediately when the trap condition (ins.phys_a) is true.
			if fr.is_loop && fr.exit_mode == .Guard_And_Trap && ip == fr.loop_if2 {
				wc_t := get_w_in(a, lay, pend, ins.phys_a, X0)
				flush_all(a, lay, pend)
				emit32(a, 0x3400_0000 | (u32(2) << 5) | wc_t) // CBZ Wc_t, +2
				fr.loop_exit_patch2 = a.len_words
				emit32(a, 0x1400_0000) // B loop_exit
			}

		case .If_Block:
			if sp >= len(frames) {
				a.failed = true
				return
			}
			wc := get_w_in(a, lay, pend, ins.phys_a, X0)
			flush_all(a, lay, pend)
			emit32(a, 0x3500_0000 | (u32(2) << 5) | wc) // CBNZ Wc, +2
			else_patch := a.len_words
			emit32(a, 0x1400_0000) // B else/after

			skip_else := ins.imm1 == INVALID_REG
			if skip_else {
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					if fn.phys_merge_dst[ms + m_i] != fn.phys_merge_else[ms + m_i] {
						skip_else = false
						break
					}
				}
			}

			fr.phase = 1
			fr.if_instr = ip
			fr.else_patch = else_patch
			fr.skip_else = skip_else
			if ins.imm0 != INVALID_REG {
				tb := fn.blocks[ins.imm0]
				frames[sp] = Jit_Emit_Frame{ip = tb.instr_start, end_ip = tb.instr_start + tb.instr_len}
			} else {
				frames[sp] = Jit_Emit_Frame{ip = 0, end_ip = 0}
			}
			sp += 1

		case .Trap:
			emit_b_trap(a, Eval_Error(ins.imm0))
		}
	}

	if a.failed {
		return
	}

	emit32(a, 0x5280_0000) // MOV W0, #0
	epilogue_idx := a.len_words
	emit32(a, 0x6D49_3FEE) // LDP d14, d15, [sp, #144]
	emit32(a, 0x6D48_37EC) // LDP d12, d13, [sp, #128]
	emit32(a, 0x6D47_2FEA) // LDP d10, d11, [sp, #112]
	emit32(a, 0x6D46_27E8) // LDP d8, d9, [sp, #96]
	emit32(a, 0xA945_73FB) // LDP x27, x28, [sp, #80]
	emit32(a, 0xA944_6BF9) // LDP x25, x26, [sp, #64]
	emit32(a, 0xA943_63F7) // LDP x23, x24, [sp, #48]
	emit32(a, 0xA942_5BF5) // LDP x21, x22, [sp, #32]
	emit32(a, 0xA941_53F3) // LDP x19, x20, [sp, #16]
	emit32(a, 0xA8CD_7BFD) // LDP x29, x30, [sp], #208
	emit32(a, 0xD65F_03C0) // RET

	// Emit shared zero-spill fast_sin_stub / fast_cos_stub if referenced (only clobbers D0..D3, X0..X1, X16).
	if len(sin_bl_sites) > 0 || len(cos_bl_sites) > 0 {
		emit_cold_tramp_call :: proc(a: ^Jit_Asm, tramp_slot: u32) {
			// Save X30 + X9..X15 + D16..D31 (208 bytes, 16-byte aligned) so caller-saved allocated regs survive.
			emit32(a, 0xD103_43FF) // SUB SP, SP, #208
			emit32(a, 0xA900_27FE) // STP X30, X9,  [SP, #0]
			emit32(a, 0xA901_2FEA) // STP X10, X11, [SP, #16]
			emit32(a, 0xA902_37EC) // STP X12, X13, [SP, #32]
			emit32(a, 0xA903_3FEE) // STP X14, X15, [SP, #48]
			emit32(a, 0x6D04_47F0) // STP D16, D17, [SP, #64]
			emit32(a, 0x6D05_4FF2) // STP D18, D19, [SP, #80]
			emit32(a, 0x6D06_57F4) // STP D20, D21, [SP, #96]
			emit32(a, 0x6D07_5FF6) // STP D22, D23, [SP, #112]
			emit32(a, 0x6D08_67F8) // STP D24, D25, [SP, #128]
			emit32(a, 0x6D09_6FFA) // STP D26, D27, [SP, #144]
			emit32(a, 0x6D0A_77FC) // STP D28, D29, [SP, #160]
			emit32(a, 0x6D0B_7FFE) // STP D30, D31, [SP, #176]
			emit32(a, 0x9103_03E0) // ADD X0, SP, #192
			emit32(a, 0xB900_C3FF) // STR WZR, [SP, #192]
			emit_ldr_x_off(a, X16, X22, tramp_slot)
			emit32(a, 0xD63F_0200) // BLR X16
			emit32(a, 0xB940_C3E0) // LDR W0, [SP, #192]
			emit32(a, 0x6D4B_7FFE) // LDP D30, D31, [SP, #176]
			emit32(a, 0x6D4A_77FC) // LDP D28, D29, [SP, #160]
			emit32(a, 0x6D49_6FFA) // LDP D26, D27, [SP, #144]
			emit32(a, 0x6D48_67F8) // LDP D24, D25, [SP, #128]
			emit32(a, 0x6D47_5FF6) // LDP D22, D23, [SP, #112]
			emit32(a, 0x6D46_57F4) // LDP D20, D21, [SP, #96]
			emit32(a, 0x6D45_4FF2) // LDP D18, D19, [SP, #80]
			emit32(a, 0x6D44_47F0) // LDP D16, D17, [SP, #64]
			emit32(a, 0xA943_3FEE) // LDP X14, X15, [SP, #48]
			emit32(a, 0xA942_37EC) // LDP X12, X13, [SP, #32]
			emit32(a, 0xA941_2FEA) // LDP X10, X11, [SP, #16]
			emit32(a, 0xA940_27FE) // LDP X30, X9,  [SP, #0]
			emit32(a, 0x9103_43FF) // ADD SP, SP, #208
			emit32(a, 0x3400_0000 | (u32(2) << 5) | X0) // CBZ W0, +2
			emit_b_trap(a, .None)
			emit32(a, 0xD65F_03C0) // RET
		}

		sin_stub_idx := a.len_words
		emit_check_d_finite(a, D0, .Domain_Math_Error)
		emit_ldr_x_off(a, X16, X22, 6) // sin_consts
		emit32(a, 0x1E60_C000 | (D0 << 5) | D1) // FABS D1, D0
		emit_ldr_d_off(a, D2, X16, 6) // 1e13
		emit32(a, 0x1E60_2000 | (D2 << 16) | (D1 << 5)) // FCMP D1, D2
		b_slow_sin := a.len_words
		emit32(a, 0x5400_0000) // B.GE slow_sin

		sin_core_idx := a.len_words
		emit_ldr_d_off(a, D1, X16, 0) // 1/180
		emit_ldr_d_off(a, D2, X16, 1) // 0.5
		emit32(a, 0x1F40_0000 | (D1 << 16) | (D2 << 10) | (D0 << 5) | D1) // FMADD D1, D0, D1, D2
		emit32(a, 0x1E65_4000 | (D1 << 5) | D1) // FRINTM D1, D1 (q)
		emit_ldr_d_off(a, D2, X16, 2) // 180.0
		emit32(a, 0x1E60_0800 | (D2 << 16) | (D1 << 5) | D3) // FMUL D3, D1, D2
		emit32(a, 0x1E60_3800 | (D3 << 16) | (D0 << 5) | D2) // FSUB D2, D0, D3 (r_deg)
		emit32(a, 0x9E78_0000 | (D1 << 5) | X0) // FCVTZS X0, D1
		emit32(a, 0x9240_0000 | (X0 << 5) | X0) // AND X0, X0, #1
		emit32(a, 0xD341_0000 | (X0 << 5) | X0) // LSL X0, X0, #63 (q_odd)
		emit32(a, 0x1E60_C000 | (D2 << 5) | D3) // FABS D3, D2 (|r_deg|)
		emit_ldr_d_off(a, D1, X16, 16) // 90.0
		emit32(a, 0x1E60_2000 | (D1 << 16) | (D3 << 5)) // FCMP D3, D1
		b_not_neg90 := a.len_words
		emit32(a, 0x5400_0000) // B.NE not_90
		emit32(a, 0x9E66_0000 | (D2 << 5) | X1) // FMOV X1, D2
		emit32(a, 0xD37F_FC21) // LSR X1, X1, #63
		emit32(a, 0xD341_0021) // LSL X1, X1, #63 (sign bit of r_deg)
		emit32(a, 0xCA00_0000 | (X0 << 16) | (X1 << 5) | X1) // EOR X1, X1, X0
		emit_ldr_d_off(a, D0, X16, 5) // +1.0
		emit32(a, 0x9E66_0000 | (D0 << 5) | X2) // FMOV X2, D0
		emit32(a, 0xAA02_0021) // ORR X1, X1, X2
		emit32(a, 0x9E67_0000 | (X1 << 5) | D0) // FMOV D0, X1
		emit32(a, 0xD65F_03C0) // RET

		not_neg90_idx := a.len_words
		patch_bcond_imm19(a, b_not_neg90, not_neg90_idx, COND_NE)
		emit_ldr_d_off(a, D3, X16, 3) // pi/180
		emit32(a, 0x1E60_0800 | (D3 << 16) | (D2 << 5) | D0) // FMUL D0, D2, D3
		emit32(a, 0x9E66_0000 | (D0 << 5) | X1) // FMOV X1, D0
		emit32(a, 0xCA00_0000 | (X0 << 16) | (X1 << 5) | X1) // EOR X1, X1, X0
		emit32(a, 0x9E67_0000 | (X1 << 5) | D0) // FMOV D0, X1 (r)
		emit32(a, 0x1E60_0800 | (D0 << 16) | (D0 << 5) | D1) // FMUL D1, D0, D0 (r2)
		emit_ldr_d_off(a, D2, X16, 7) // c19
		for c_idx in u32(8) ..= u32(15) {
			emit_ldr_d_off(a, D3, X16, c_idx)
			emit32(a, 0x1F40_0000 | (D1 << 16) | (D3 << 10) | (D2 << 5) | D2) // FMADD D2, D2, D1, D3
		}
		emit32(a, 0x1E60_0800 | (D1 << 16) | (D0 << 5) | D3) // FMUL D3, D0, D1 (r3)
		emit32(a, 0x1F40_0000 | (D3 << 16) | (D0 << 10) | (D2 << 5) | D0) // FMADD D0, D2, D3, D0
		emit32(a, 0xD65F_03C0) // RET

		slow_sin_idx := a.len_words
		patch_bcond_imm19(a, b_slow_sin, slow_sin_idx, COND_GE)
		emit_cold_tramp_call(a, 0)

		for site in sin_bl_sites {
			patch_bl_imm26(a, site, sin_stub_idx)
		}

		if len(cos_bl_sites) > 0 {
			cos_stub_idx := a.len_words
			emit_check_d_finite(a, D0, .Domain_Math_Error)
			emit_ldr_x_off(a, X16, X22, 6) // sin_consts
			emit32(a, 0x1E60_C000 | (D0 << 5) | D1) // FABS D1, D0
			emit_ldr_d_off(a, D2, X16, 6) // 1e13
			emit32(a, 0x1E60_2000 | (D2 << 16) | (D1 << 5)) // FCMP D1, D2
			b_slow_cos := a.len_words
			emit32(a, 0x5400_0000) // B.GE slow_cos
			emit_ldr_d_off(a, D1, X16, 16) // 90.0
			emit32(a, 0x1E60_2800 | (D1 << 16) | (D0 << 5) | D0) // FADD D0, D0, D1
			b_sin_core := a.len_words
			emit32(a, 0x1400_0000) // B sin_core
			patch_b_imm26(a, b_sin_core, sin_core_idx)

			slow_cos_idx := a.len_words
			patch_bcond_imm19(a, b_slow_cos, slow_cos_idx, COND_GE)
			emit_cold_tramp_call(a, 1)

			for site in cos_bl_sites {
				patch_bl_imm26(a, site, cos_stub_idx)
			}
		}
	}

	stub_idx: [Eval_Error]u32
	for tref in a.trap_refs {
		if tref.err == .None {
			patch_b_imm26(a, tref.word_idx, epilogue_idx)
			continue
		}
		if stub_idx[tref.err] == 0 {
			stub_idx[tref.err] = a.len_words
			emit_mov_u32(a, X0, u32(tref.err))
			b_ep := a.len_words
			emit32(a, 0x1400_0000)
			patch_b_imm26(a, b_ep, epilogue_idx)
		}
		patch_b_imm26(a, tref.word_idx, stub_idx[tref.err])
	}
}

// ---------- Straight-Line Vectorized ARM64 NEON Batch JIT (4-wide or 8-wide) ----------

@(private)
NEON_Cache_Entry :: struct {
	val:    i32,
	is_mod: bool,
	reg_v:  i8,
	reg_m:  i8, // magic M reg for Mod/Idiv
	shift:  u32,
	magic:  u32,
}

@(private)
emit_dup_4s_w :: #force_inline proc(a: ^Jit_Asm, vd, wn: u32) {
	emit32(a, 0x4E04_0C00 | (wn << 5) | vd) // DUP Vd.4S, Wn
}

@(private)
emit_dup_4s_i32 :: proc(a: ^Jit_Asm, vd: u32, imm: i32) {
	emit_mov_u32(a, X16, u32(imm))
	emit_dup_4s_w(a, vd, X16)
}

@(private)
emit_mov_16b :: #force_inline proc(a: ^Jit_Asm, vd, vn: u32) {
	if vd != vn {
		emit32(a, 0x4EA0_1C00 | (vn << 16) | (vn << 5) | vd) // ORR Vd.16B, Vn.16B, Vn.16B
	}
}

@(private)
emit_dup_2d_f64 :: proc(a: ^Jit_Asm, vd: u32, val: f64) {
	emit_mov_u64(a, X16, transmute(u64)val)
	emit32(a, 0x4E08_1C00 | (X16 << 5) | vd) // INS Vd.D[0], X16
	emit32(a, 0x4E18_1C00 | (X16 << 5) | vd) // INS Vd.D[1], X16
}

// Check all 2 lanes of Vd.2D are finite using VT2 and X0/X1; traps on Inf or NaN.
@(private)
emit_neon_check_2d_finite :: proc(a: ^Jit_Asm, vd: u32, err: Eval_Error) {
	emit32(a, 0x4EE0_D400 | (vd << 16) | (vd << 5) | VT2) // FSUB VT2.2D, Vd.2D, Vd.2D
	emit32(a, 0x4EE0_D800 | (VT2 << 5) | VT2)              // FCMEQ VT2.2D, VT2.2D, #0.0
	emit32(a, 0x4E08_3C00 | (VT2 << 5) | X0)               // UMOV X0, VT2.D[0]
	emit32(a, 0x4E18_3C00 | (VT2 << 5) | X1)               // UMOV X1, VT2.D[1]
	emit32(a, 0x8A01_0000)                                 // AND X0, X0, X1
	emit32(a, 0xB100_041F)                                 // CMN X0, #1
	emit_bcond_trap(a, COND_NE, err)
}

@(private)
jit_emit_neon_batch :: proc(a: ^Jit_Asm, fn: ^Compiled_Function, lay: ^Jit_Slot_Layout, vec_quads: int, allocator := context.allocator) {
	// Frame: 48 bytes (X29/X30, X19..X22). Only uses V0..V7 & V16..V31 (zero FP save/restore!).
	emit32(a, 0xA9BD_7BFD) // STP x29, x30, [sp, #-48]!
	emit32(a, 0x9100_03FD) // MOV x29, sp
	emit32(a, 0xA901_53F3) // STP x19, x20, [sp, #16]
	emit32(a, 0xA902_5BF5) // STP x21, x22, [sp, #32]
	emit32(a, 0xAA00_03F3) // MOV x19, x0 (inputs)
	emit32(a, 0xAA01_03F4) // MOV x20, x1 (outputs)
	emit32(a, 0xAA02_03F5) // MOV x21, x2 (regs_buf)
	emit32(a, 0xAA03_03F6) // MOV x22, x3

	n_slots := max(int(fn.num_phys_regs), 1)
	vec_lanes := vec_quads * 4
	num_pairs := vec_quads * 2
	pair_stride_q := u32(vec_lanes / 2) // Q-words per slot = 2 (for 4 lanes) or 4 (for 8 lanes)

	// Assign NEON pinned registers from caller-saved bank [0..7, 16..23]
	NEON_PIN_POOL := [16]i8{0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23}
	reg0 := make([]i8, n_slots, allocator)
	reg1 := make([]i8, n_slots, allocator)
	defer {
		delete(reg0)
		delete(reg1)
	}
	for i in 0 ..< n_slots {
		reg0[i] = -1
		reg1[i] = -1
	}

	pool_idx := 0
	if vec_quads == 2 {
		// Pin Int slots in pairs (2 x .4S)
		for s in 0 ..< n_slots {
			if lay.banks[s] == .Int && pool_idx + 1 < len(NEON_PIN_POOL) {
				reg0[s] = NEON_PIN_POOL[pool_idx]
				reg1[s] = NEON_PIN_POOL[pool_idx + 1]
				pool_idx += 2
			}
		}
	} else {
		// 4-wide: pin Int (1 reg) & Float (2 regs)
		for s in 0 ..< n_slots {
			if lay.banks[s] == .Int && pool_idx < len(NEON_PIN_POOL) {
				reg0[s] = NEON_PIN_POOL[pool_idx]
				pool_idx += 1
			} else if lay.banks[s] == .Float && pool_idx + 1 < len(NEON_PIN_POOL) {
				reg0[s] = NEON_PIN_POOL[pool_idx]
				reg1[s] = NEON_PIN_POOL[pool_idx + 1]
				pool_idx += 2
			}
		}
	}

	// Pre-scan most frequent nonneg non-pow2 Mod divisors & Int constants for V24..V27 cache
	Cache_Candidate :: struct {
		val:    i32,
		is_mod: bool,
		count:  int,
	}
	cands := make([dynamic]Cache_Candidate, 0, 16, allocator)
	defer delete(cands)
	add_cand :: proc(cands: ^[dynamic]Cache_Candidate, val: i32, is_mod: bool) {
		for &c in cands^ {
			if c.val == val && c.is_mod == is_mod {
				c.count += 1
				return
			}
		}
		if len(cands^) < 64 {
			append(cands, Cache_Candidate{val = val, is_mod = is_mod, count = 1})
		}
	}

	pend := make([]Pend_Const, n_slots, allocator)
	defer delete(pend)
	blk := fn.blocks[0]
	for idx in int(blk.instr_start) ..< int(blk.instr_start + blk.instr_len) {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
		if ins.op == .Const_Int {
			if int(ins.phys_dst) < n_slots {
				pend[ins.phys_dst] = Pend_Const{kind = .Int, i = ins.imm_i32}
			}
			continue
		}
		if (ins.op == .Mod_I32 || ins.op == .Idiv_I32) && int(ins.phys_b) < n_slots && pend[ins.phys_b].kind == .Int {
			d := pend[ins.phys_b].i
			if d >= 3 && (u32(d) & (u32(d) - 1)) != 0 && (ins.flags & SSA_FLAG_NONNEG_A) != 0 {
				add_cand(&cands, d, true)
			} else if d > 1 && (u32(d) & (u32(d) - 1)) == 0 && (ins.flags & SSA_FLAG_NONNEG_A) != 0 && ins.op == .Mod_I32 {
				add_cand(&cands, d - 1, false)
			}
		} else if (ins.op == .And_I32 || ins.op == .Add_I32 || ins.op == .Mul_I32 || ins.op == .Or_I32 || ins.op == .Xor_I32) &&
		          int(ins.phys_b) < n_slots && pend[ins.phys_b].kind == .Int {
			add_cand(&cands, pend[ins.phys_b].i, false)
		}
		if ins.phys_dst != INVALID_REG && int(ins.phys_dst) < n_slots {
			pend[ins.phys_dst] = {}
		}
	}

	// Pick top entries fitting in V24..V27 (4 NEON regs)
	cache: [4]NEON_Cache_Entry
	cache_len := 0
	regs_avail := 4
	next_creg := i8(24)
	for _ in 0 ..< 4 {
		best_idx := -1
		best_score := 8 // require >= 8 occurrences to bother caching in prologue
		for c, ci in cands {
			if c.count > best_score {
				need := c.is_mod ? 2 : 1
				if need <= regs_avail {
					best_idx = ci
					best_score = c.count
				}
			}
		}
		if best_idx < 0 { break }
		bc := cands[best_idx]
		cands[best_idx].count = 0
		if bc.is_mod {
			m, s := magic_u32_nonneg(u32(bc.val))
			cache[cache_len] = NEON_Cache_Entry{
				val    = bc.val,
				is_mod = true,
				reg_v  = next_creg,
				reg_m  = next_creg + 1,
				shift  = s,
				magic  = m,
			}
			emit_dup_4s_i32(a, u32(next_creg), bc.val)
			emit_dup_4s_i32(a, u32(next_creg + 1), i32(m))
			next_creg += 2
			regs_avail -= 2
		} else {
			cache[cache_len] = NEON_Cache_Entry{
				val   = bc.val,
				reg_v = next_creg,
			}
			emit_dup_4s_i32(a, u32(next_creg), bc.val)
			next_creg += 1
			regs_avail -= 1
		}
		cache_len += 1
	}

	find_cached_const :: proc(cache: []NEON_Cache_Entry, val: i32) -> (u32, bool) {
		for &e in cache {
			if !e.is_mod && e.val == val {
				return u32(e.reg_v), true
			}
		}
		return 0, false
	}

	find_cached_mod :: proc(cache: []NEON_Cache_Entry, d: i32) -> (NEON_Cache_Entry, bool) {
		for &e in cache {
			if e.is_mod && e.val == d {
				return e, true
			}
		}
		return {}, false
	}

	// Reset pending constant table for actual codegen pass
	for s in 0 ..< n_slots { pend[s] = {} }

	quad_reg :: #force_inline proc(reg0, reg1: []i8, slot: u32, q: int) -> i8 {
		if slot == INVALID_REG || int(slot) >= len(reg0) { return -1 }
		return q == 0 ? reg0[slot] : reg1[slot]
	}

	materialize_neon_slot :: proc(a: ^Jit_Asm, reg0, reg1: []i8, pair_stride_q: u32, vec_quads, num_pairs: int, pend: []Pend_Const, slot: u32) {
		if slot == INVALID_REG || int(slot) >= len(pend) { return }
		p := pend[slot]
		if p.kind == .None || p.materialized { return }
		switch p.kind {
		case .None:
		case .Int:
			for q in 0 ..< vec_quads {
				r := quad_reg(reg0, reg1, slot, q)
				if r >= 0 {
					emit_dup_4s_i32(a, u32(r), p.i)
				} else {
					emit_dup_4s_i32(a, VT0, p.i)
					emit_str_q_off(a, VT0, X21, slot * pair_stride_q + u32(q))
				}
			}
		case .Bool:
			bv := p.b ? i32(-1) : i32(0)
			for q in 0 ..< vec_quads {
				r := quad_reg(reg0, reg1, slot, q)
				if r >= 0 {
					emit_dup_4s_i32(a, u32(r), bv)
				} else {
					emit_dup_4s_i32(a, VT0, bv)
					emit_str_q_off(a, VT0, X21, slot * pair_stride_q + u32(q))
				}
			}
		case .Real:
			emit_dup_2d_f64(a, VT0, p.r)
			if vec_quads == 1 && reg0[slot] >= 0 && reg1[slot] >= 0 {
				emit_mov_16b(a, u32(reg0[slot]), VT0)
				emit_mov_16b(a, u32(reg1[slot]), VT0)
			} else {
				for pr in 0 ..< num_pairs {
					emit_str_q_off(a, VT0, X21, slot * pair_stride_q + u32(pr))
				}
			}
		}
		pend[slot].materialized = true
	}

	get_i32_q :: proc(a: ^Jit_Asm, reg0, reg1: []i8, pair_stride_q: u32, vec_quads, num_pairs: int, pend: []Pend_Const, slot: u32, q: int, fb: u32) -> u32 {
		materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, slot)
		r := quad_reg(reg0, reg1, slot, q)
		if r >= 0 { return u32(r) }
		emit_ldr_q_off(a, fb, X21, slot * pair_stride_q + u32(q))
		return fb
	}

	dst_i32_q :: #force_inline proc(reg0, reg1: []i8, slot: u32, q: int, fb: u32) -> u32 {
		r := quad_reg(reg0, reg1, slot, q)
		return r >= 0 ? u32(r) : fb
	}

	commit_i32_q :: proc(a: ^Jit_Asm, reg0, reg1: []i8, pair_stride_q: u32, reg, slot: u32, q: int) {
		r := quad_reg(reg0, reg1, slot, q)
		if r >= 0 {
			emit_mov_16b(a, u32(r), reg)
		} else {
			emit_str_q_off(a, reg, X21, slot * pair_stride_q + u32(q))
		}
	}

	get_f64_p :: proc(a: ^Jit_Asm, reg0, reg1: []i8, pair_stride_q: u32, vec_quads, num_pairs: int, pend: []Pend_Const, slot: u32, pr: int, fb: u32) -> u32 {
		materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, slot)
		if vec_quads == 1 {
			r := pr == 0 ? reg0[slot] : reg1[slot]
			if r >= 0 { return u32(r) }
		}
		emit_ldr_q_off(a, fb, X21, slot * pair_stride_q + u32(pr))
		return fb
	}

	dst_f64_p :: #force_inline proc(reg0, reg1: []i8, vec_quads: int, slot: u32, pr: int, fb: u32) -> u32 {
		if vec_quads == 1 {
			r := pr == 0 ? reg0[slot] : reg1[slot]
			if r >= 0 { return u32(r) }
		}
		return fb
	}

	commit_f64_p :: proc(a: ^Jit_Asm, reg0, reg1: []i8, pair_stride_q: u32, vec_quads: int, reg, slot: u32, pr: int) {
		if vec_quads == 1 {
			r := pr == 0 ? reg0[slot] : reg1[slot]
			if r >= 0 {
				emit_mov_16b(a, u32(r), reg)
				return
			}
		}
		emit_str_q_off(a, reg, X21, slot * pair_stride_q + u32(pr))
	}

	m := u32(fn.num_inputs)
	k := u32(fn.num_outputs)

	for idx in int(blk.instr_start) ..< int(blk.instr_start + blk.instr_len) {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }

		#partial switch ins.op {
		case .Const_Int:
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = Pend_Const{kind = .Int, i = ins.imm_i32} }
		case .Const_Real:
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = Pend_Const{kind = .Real, r = ins.imm_f64} }
		case .Const_Bool:
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = Pend_Const{kind = .Bool, b = ins.imm_bool} }

		case .Load_Input:
			ch := ins.imm0
			if fn.clamp_inputs {
				emit_dup_2d_f64(a, VT0, fn.domain[2*int(ch)])
				emit_dup_2d_f64(a, VT1, fn.domain[2*int(ch) + 1])
			}
			for pr in 0 ..< num_pairs {
				off0 := u32(2*pr) * m + ch
				off1 := u32(2*pr + 1) * m + ch
				emit_ldr_x_off(a, X0, X19, off0)
				emit_ldr_x_off(a, X1, X19, off1)
				vd := dst_f64_p(reg0, reg1, vec_quads, ins.phys_dst, pr, VT3)
				emit32(a, 0x4E08_1C00 | (X0 << 5) | vd) // INS Vd.D[0], X0
				emit32(a, 0x4E18_1C00 | (X1 << 5) | vd) // INS Vd.D[1], X1
				emit_neon_check_2d_finite(a, vd, .Non_Finite_Input)
				if fn.clamp_inputs {
					// Preserve -0.0 semantics: if (lo > val) val = lo; if (val > hi) val = hi
					emit32(a, 0x6EE0_E400 | (vd << 16) | (VT0 << 5) | VT2) // FCMGT VT2.2D, VT0(lo), Vd
					emit32(a, 0x6E60_1C00 | (vd << 16) | (VT0 << 5) | VT2) // BSL VT2.16B, VT0(lo), Vd
					emit_mov_16b(a, vd, VT2)
					emit32(a, 0x6EE0_E400 | (VT1 << 16) | (vd << 5) | VT2) // FCMGT VT2.2D, Vd, VT1(hi)
					emit32(a, 0x6E60_1C00 | (vd << 16) | (VT1 << 5) | VT2) // BSL VT2.16B, VT1(hi), Vd
					emit_mov_16b(a, vd, VT2)
				}
				commit_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, vd, ins.phys_dst, pr)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Output_Store:
			ch := ins.imm0
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
			if fn.clamp_inputs {
				emit_dup_2d_f64(a, VT0, fn.range[2*int(ch)])
				emit_dup_2d_f64(a, VT1, fn.range[2*int(ch) + 1])
			}
			for pr in 0 ..< num_pairs {
				va := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, pr, VT3)
				emit_neon_check_2d_finite(a, va, .Domain_Math_Error)
				out_v := va
				if fn.clamp_inputs {
					emit_mov_16b(a, VT3, va)
					emit32(a, 0x6EE0_E400 | (VT3 << 16) | (VT0 << 5) | VT2)
					emit32(a, 0x6E60_1C00 | (VT3 << 16) | (VT0 << 5) | VT2)
					emit_mov_16b(a, VT3, VT2)
					emit32(a, 0x6EE0_E400 | (VT1 << 16) | (VT3 << 5) | VT2)
					emit32(a, 0x6E60_1C00 | (VT3 << 16) | (VT1 << 5) | VT2)
					out_v = VT2
				}
				emit32(a, 0x4E08_3C00 | (out_v << 5) | X0) // UMOV X0, V.D[0]
				emit32(a, 0x4E18_3C00 | (out_v << 5) | X1) // UMOV X1, V.D[1]
				emit_str_x_off(a, X0, X20, u32(2*pr) * k + ch)
				emit_str_x_off(a, X1, X20, u32(2*pr + 1) * k + ch)
			}

		case .Cvi_Real:
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
			if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
				emit_dup_2d_f64(a, VT2, MIN_I32_F64)
				emit_dup_2d_f64(a, VT3, MAX_I32_F64)
			}
			for q in 0 ..< vec_quads {
				p0 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, 2*q, VT0)
				emit32(a, 0x4EE1_9800 | (p0 << 5) | VT0) // FRINTZ VT0.2D, p0.2D
				p1 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, 2*q + 1, VT1)
				emit32(a, 0x4EE1_9800 | (p1 << 5) | VT1) // FRINTZ VT1.2D, p1.2D
				if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
					// Check p0 >= MIN and p0 <= MAX, p1 >= MIN and p1 <= MAX using VT0, VT1, VT2, VT3 -> X0/X1!
					// Note: preserve VT0, VT1 so evaluate trap via UMOV on VT2/VT3? Avoid clobbering VT2/VT3 by reloading or doing one check at a time:
					emit_mov_16b(a, VT2, VT0)
					emit_dup_2d_f64(a, VT3, MIN_I32_F64)
					emit32(a, 0x6E60_E400 | (VT3 << 16) | (VT2 << 5) | VT2) // FCMGE VT2.2D, VT0, MIN
					emit_dup_2d_f64(a, VT3, MAX_I32_F64)
					emit32(a, 0x6E60_E400 | (VT0 << 16) | (VT3 << 5) | VT3) // FCMGE VT3.2D, MAX, VT0
					emit32(a, 0x4E20_1C00 | (VT3 << 16) | (VT2 << 5) | VT2) // AND VT2, VT2, VT3
					emit_dup_2d_f64(a, VT3, MIN_I32_F64)
					emit32(a, 0x6E60_E400 | (VT3 << 16) | (VT1 << 5) | VT3) // FCMGE VT3, VT1, MIN
					emit32(a, 0x4E20_1C00 | (VT3 << 16) | (VT2 << 5) | VT2)
					emit_dup_2d_f64(a, VT3, MAX_I32_F64)
					emit32(a, 0x6E60_E400 | (VT1 << 16) | (VT3 << 5) | VT3) // FCMGE VT3, MAX, VT1
					emit32(a, 0x4E20_1C00 | (VT3 << 16) | (VT2 << 5) | VT2)
					emit32(a, 0x4E08_3C00 | (VT2 << 5) | X0)
					emit32(a, 0x4E18_3C00 | (VT2 << 5) | X1)
					emit32(a, 0x8A01_0000) // AND X0, X0, X1
					emit32(a, 0xB100_041F) // CMN X0, #1
					emit_bcond_trap(a, COND_NE, .Range_Check_Error)
				}
				emit32(a, 0x4EE1_B800 | (VT0 << 5) | VT0) // FCVTZS VT0.2D, VT0.2D
				emit32(a, 0x4EE1_B800 | (VT1 << 5) | VT1) // FCVTZS VT1.2D, VT1.2D
				vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
				emit32(a, 0x0EA1_2800 | (VT0 << 5) | vd) // XTN Vd.2S, VT0.2D
				emit32(a, 0x4EA1_2800 | (VT1 << 5) | vd) // XTN2 Vd.4S, VT1.2D
				commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Cvr_Int:
			for q in 0 ..< vec_quads {
				va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
				d0 := dst_f64_p(reg0, reg1, vec_quads, ins.phys_dst, 2*q, VT1)
				emit32(a, 0x0F20_A400 | (va << 5) | d0) // SXTL D0.2D, Va.2S
				emit32(a, 0x4E61_D800 | (d0 << 5) | d0) // SCVTF D0.2D, D0.2D
				commit_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, d0, ins.phys_dst, 2*q)

				d1 := dst_f64_p(reg0, reg1, vec_quads, ins.phys_dst, 2*q + 1, VT2)
				emit32(a, 0x4F20_A400 | (va << 5) | d1) // SXTL2 D1.2D, Va.4S
				emit32(a, 0x4E61_D800 | (d1 << 5) | d1) // SCVTF D1.2D, D1.2D
				commit_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, d1, ins.phys_dst, 2*q + 1)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Add_I32, .Sub_I32, .Mul_I32, .And_I32, .Or_I32, .Xor_I32:
			has_cb := int(ins.phys_b) < n_slots && pend[ins.phys_b].kind == .Int && !pend[ins.phys_b].materialized
			has_ca := (ins.op != .Sub_I32) && int(ins.phys_a) < n_slots && pend[ins.phys_a].kind == .Int && !pend[ins.phys_a].materialized
			base := u32(0x4EA0_8400)
			#partial switch ins.op {
			case .Add_I32: base = 0x4EA0_8400
			case .Sub_I32: base = 0x6EA0_8400
			case .Mul_I32: base = 0x4EA0_9C00
			case .And_I32: base = 0x4E20_1C00
			case .Or_I32:  base = 0x4EA0_1C00
			case .Xor_I32: base = 0x6E20_1C00
			}
			if has_cb || has_ca {
				slot_v := has_cb ? ins.phys_a : ins.phys_b
				cval := has_cb ? pend[ins.phys_b].i : pend[ins.phys_a].i
				vc, ok_c := find_cached_const(cache[:cache_len], cval)
				if !ok_c {
					emit_dup_4s_i32(a, VT3, cval)
					vc = VT3
				}
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, slot_v, q, VT0)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, base | (vc << 16) | (va << 5) | vd)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else {
				materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
				materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b)
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					vb := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, q, VT1)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, base | (vb << 16) | (va << 5) | vd)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Neg_I32, .Abs_I32, .Not_I32:
			base := u32(0x6EA0_B800)
			if ins.op == .Abs_I32 { base = 0x4EA0_B800 } else if ins.op == .Not_I32 { base = 0x6E20_5800 }
			for q in 0 ..< vec_quads {
				va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
				vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
				emit32(a, base | (va << 5) | vd)
				commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Bitshift_I32:
			sh := pend[ins.phys_b].i
			if sh >= 32 || sh <= -32 {
				for q in 0 ..< vec_quads {
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x6E20_1C00 | (vd << 16) | (vd << 5) | vd) // EOR Vd, Vd, Vd
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if sh == 0 {
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit_mov_16b(a, vd, va)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if sh > 0 {
				s := u32(sh)
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x4F00_5400 | ((32 + s) << 16) | (va << 5) | vd) // SHL Vd.4S, Va.4S, #s
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else {
				s := u32(-sh)
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x6F00_0400 | ((64 - s) << 16) | (va << 5) | vd) // USHR Vd.4S, Va.4S, #s
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Mod_I32:
			if int(ins.phys_b) >= n_slots || pend[ins.phys_b].kind != .Int {
				a.failed = true
				return
			}
			d := pend[ins.phys_b].i
			if d == 0 {
				emit_b_trap(a, .Division_By_Zero)
				continue
			}
			nonneg := (ins.flags & SSA_FLAG_NONNEG_A) != 0
			if d == 1 || d == -1 {
				for q in 0 ..< vec_quads {
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x6E20_1C00 | (vd << 16) | (vd << 5) | vd)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if d > 1 && (u32(d) & (u32(d) - 1)) == 0 && nonneg {
				mask := d - 1
				vm, ok_c := find_cached_const(cache[:cache_len], mask)
				if !ok_c {
					emit_dup_4s_i32(a, VT3, mask)
					vm = VT3
				}
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x4E20_1C00 | (vm << 16) | (va << 5) | vd) // AND Vd.16B, Va.16B, Vm.16B
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if d >= 3 && nonneg {
				ce, ok_ce := find_cached_mod(cache[:cache_len], d)
				vd_const: u32
				vm_const: u32
				shift_s: u32
				if ok_ce {
					vd_const = u32(ce.reg_v)
					vm_const = u32(ce.reg_m)
					shift_s = ce.shift
				} else {
					m_u, s_u := magic_u32_nonneg(u32(d))
					emit_dup_4s_i32(a, VT3, i32(m_u))
					vm_const = VT3
					shift_s = s_u
				}
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					emit32(a, 0x2EA0_C000 | (vm_const << 16) | (va << 5) | VT1) // UMULL VT1.2D, Va.2S, Vm.2S
					emit32(a, 0x6EA0_C000 | (vm_const << 16) | (va << 5) | VT2) // UMULL2 VT2.2D, Va.4S, Vm.4S
					emit32(a, 0x4E80_5800 | (VT2 << 16) | (VT1 << 5) | VT1)       // UZP2 VT1.4S, VT1.4S, VT2.4S
					if shift_s > 0 {
						emit32(a, 0x6F00_0400 | ((64 - shift_s) << 16) | (VT1 << 5) | VT1) // USHR VT1.4S, VT1.4S, #s
					}
					if !ok_ce {
						emit_dup_4s_i32(a, VT2, d)
						vd_const = VT2
					}
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit_mov_16b(a, vd, va)
					emit32(a, 0x6EA0_9400 | (vd_const << 16) | (VT1 << 5) | vd) // MLS Vd.4S, VT1.4S, Vd_const.4S
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if d == min(i32) {
				a.failed = true
				return
			} else {
				// Signed general magic modulo (d != 0, |d| >= 2, d != min(i32))
				m_s, s_s, add_s := magic_i32_signed(d)
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					emit_dup_4s_i32(a, VT3, m_s)
					emit32(a, 0x0EA0_C000 | (VT3 << 16) | (va << 5) | VT1) // SMULL
					emit32(a, 0x4EA0_C000 | (VT3 << 16) | (va << 5) | VT2) // SMULL2
					emit32(a, 0x4E80_5800 | (VT2 << 16) | (VT1 << 5) | VT1) // UZP2
					if add_s > 0 {
						emit32(a, 0x4EA0_8400 | (va << 16) | (VT1 << 5) | VT1) // ADD
					} else if add_s < 0 {
						emit32(a, 0x6EA0_8400 | (va << 16) | (VT1 << 5) | VT1) // SUB
					}
					if s_s > 0 {
						emit32(a, 0x4F00_0400 | ((64 - s_s) << 16) | (VT1 << 5) | VT1) // SSHR
					}
					emit32(a, 0x6F00_0400 | ((64 - u32(31)) << 16) | (VT1 << 5) | VT2) // USHR VT2, VT1, #31
					emit32(a, 0x4EA0_8400 | (VT2 << 16) | (VT1 << 5) | VT1)             // ADD VT1, VT1, VT2
					emit_dup_4s_i32(a, VT2, d)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit_mov_16b(a, vd, va)
					emit32(a, 0x6EA0_9400 | (VT2 << 16) | (VT1 << 5) | vd)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Idiv_I32:
			if int(ins.phys_b) >= n_slots || pend[ins.phys_b].kind != .Int {
				a.failed = true
				return
			}
			d := pend[ins.phys_b].i
			if d == 0 {
				emit_b_trap(a, .Division_By_Zero)
				continue
			}
			nonneg := (ins.flags & SSA_FLAG_NONNEG_A) != 0
			if d == 1 {
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit_mov_16b(a, vd, va)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if d == -1 {
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
						emit_dup_4s_i32(a, VT1, min(i32))
						emit32(a, 0x6EA0_8C00 | (VT1 << 16) | (va << 5) | VT1) // CMEQ
						emit32(a, 0x6EB0_A800 | (VT1 << 5) | VT1)              // UMAXV S, VT1.4S
						emit32(a, 0x1E26_0000 | (VT1 << 5) | X0)               // FMOV W0, S
						emit32(a, 0x3400_0000 | (u32(2) << 5) | X0)
						emit_b_trap(a, .Range_Check_Error)
					}
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x6EA0_B800 | (va << 5) | vd)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if d > 1 && (u32(d) & (u32(d) - 1)) == 0 && nonneg {
				sh := floor_log2_u32(u32(d))
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x6F00_0400 | ((64 - sh) << 16) | (va << 5) | vd)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if d >= 3 && nonneg {
				ce, ok_ce := find_cached_mod(cache[:cache_len], d)
				vm_const: u32
				shift_s: u32
				if ok_ce {
					vm_const = u32(ce.reg_m)
					shift_s = ce.shift
				} else {
					m_u, s_u := magic_u32_nonneg(u32(d))
					emit_dup_4s_i32(a, VT3, i32(m_u))
					vm_const = VT3
					shift_s = s_u
				}
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					emit32(a, 0x2EA0_C000 | (vm_const << 16) | (va << 5) | VT1)
					emit32(a, 0x6EA0_C000 | (vm_const << 16) | (va << 5) | VT2)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x4E80_5800 | (VT2 << 16) | (VT1 << 5) | vd)
					if shift_s > 0 {
						emit32(a, 0x6F00_0400 | ((64 - shift_s) << 16) | (vd << 5) | vd)
					}
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			} else if d == min(i32) {
				a.failed = true
				return
			} else {
				m_s, s_s, add_s := magic_i32_signed(d)
				for q in 0 ..< vec_quads {
					va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
					emit_dup_4s_i32(a, VT3, m_s)
					emit32(a, 0x0EA0_C000 | (VT3 << 16) | (va << 5) | VT1)
					emit32(a, 0x4EA0_C000 | (VT3 << 16) | (va << 5) | VT2)
					emit32(a, 0x4E80_5800 | (VT2 << 16) | (VT1 << 5) | VT1)
					if add_s > 0 {
						emit32(a, 0x4EA0_8400 | (va << 16) | (VT1 << 5) | VT1)
					} else if add_s < 0 {
						emit32(a, 0x6EA0_8400 | (va << 16) | (VT1 << 5) | VT1)
					}
					if s_s > 0 {
						emit32(a, 0x4F00_0400 | ((64 - s_s) << 16) | (VT1 << 5) | VT1)
					}
					emit32(a, 0x6F00_0400 | ((64 - u32(31)) << 16) | (VT1 << 5) | VT2)
					vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
					emit32(a, 0x4EA0_8400 | (VT2 << 16) | (VT1 << 5) | vd)
					commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
				}
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Trunc_Real, .Floor_Real, .Ceil_Real, .Neg_F64, .Abs_F64, .Sqrt_F64:
			base := u32(0x4EE1_9800)
			#partial switch ins.op {
			case .Trunc_Real: base = 0x4EE1_9800
			case .Floor_Real: base = 0x4E61_9800
			case .Ceil_Real:  base = 0x4EE1_8800
			case .Neg_F64:    base = 0x6EE0_F800
			case .Abs_F64:    base = 0x4EE0_F800
			case .Sqrt_F64:   base = 0x6EE1_F800
			}
			for pr in 0 ..< num_pairs {
				va := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, pr, VT0)
				if ins.op == .Sqrt_F64 && (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
					emit_dup_2d_f64(a, VT1, 0.0)
					emit32(a, 0x6E60_E400 | (VT1 << 16) | (va << 5) | VT2) // FCMGE VT2.2D, Va, 0.0 (false for <0 & NaN)
					emit32(a, 0x4E08_3C00 | (VT2 << 5) | X0)
					emit32(a, 0x4E18_3C00 | (VT2 << 5) | X1)
					emit32(a, 0x8A01_0000)
					emit32(a, 0xB100_041F)
					emit_bcond_trap(a, COND_NE, .Domain_Math_Error)
				}
				vd := dst_f64_p(reg0, reg1, vec_quads, ins.phys_dst, pr, VT0)
				emit32(a, base | (va << 5) | vd)
				commit_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, vd, ins.phys_dst, pr)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Add_F64, .Sub_F64, .Mul_F64, .Div_F64:
			base := u32(0x4E60_D400)
			#partial switch ins.op {
			case .Add_F64: base = 0x4E60_D400
			case .Sub_F64: base = 0x4EE0_D400
			case .Mul_F64: base = 0x6E60_DC00
			case .Div_F64: base = 0x6E60_FC00
			}
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
			has_cb := int(ins.phys_b) < n_slots && pend[ins.phys_b].kind == .Real && !pend[ins.phys_b].materialized
			if !has_cb {
				materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b)
			} else {
				emit_dup_2d_f64(a, VT1, pend[ins.phys_b].r)
			}
			for pr in 0 ..< num_pairs {
				va := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, pr, VT0)
				vb := has_cb ? VT1 : get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, pr, VT1)
				if ins.op == .Div_F64 && (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
					emit32(a, 0x4EE0_D800 | (vb << 5) | VT2) // FCMEQ VT2.2D, Vb.2D, #0.0 (all 1s if == 0.0)
					emit32(a, 0x4E08_3C00 | (VT2 << 5) | X0)
					emit32(a, 0x4E18_3C00 | (VT2 << 5) | X1)
					emit32(a, 0xAA01_0000) // ORR X0, X0, X1
					emit32(a, 0xB500_0000 | (u32(2) << 5) | X0) // CBNZ X0, +2 -> trap
					emit32(a, 0x1400_0002) // B +2 (skip trap)
					emit_b_trap(a, .Division_By_Zero)
				}
				vd := dst_f64_p(reg0, reg1, vec_quads, ins.phys_dst, pr, VT0)
				emit32(a, base | (vb << 16) | (va << 5) | vd)
				if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
					emit_neon_check_2d_finite(a, vd, .Domain_Math_Error)
				}
				commit_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, vd, ins.phys_dst, pr)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32:
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b)
			for q in 0 ..< vec_quads {
				va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
				vb := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, q, VT1)
				vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
				#partial switch ins.op {
				case .Eq_I32:
					emit32(a, 0x6EA0_8C00 | (vb << 16) | (va << 5) | vd) // CMEQ
				case .Ne_I32:
					emit32(a, 0x6EA0_8C00 | (vb << 16) | (va << 5) | vd)
					emit32(a, 0x6E20_5800 | (vd << 5) | vd)              // MVN
				case .Gt_I32:
					emit32(a, 0x4EA0_3400 | (vb << 16) | (va << 5) | vd) // CMGT Va, Vb
				case .Ge_I32:
					emit32(a, 0x4EA0_3C00 | (vb << 16) | (va << 5) | vd) // CMGE Va, Vb
				case .Lt_I32:
					emit32(a, 0x4EA0_3400 | (va << 16) | (vb << 5) | vd) // CMGT Vb, Va
				case .Le_I32:
					emit32(a, 0x4EA0_3C00 | (va << 16) | (vb << 5) | vd) // CMGE Vb, Va
				}
				commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64:
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b)
			for q in 0 ..< vec_quads {
				lo0 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, 2*q, VT0)
				ro0 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, 2*q, VT1)
				lo1 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, 2*q + 1, VT2)
				// Perform comparison on pair 0 into VT0, then pair 1 into VT1
				emit_fcmp_pair :: proc(a: ^Jit_Asm, op: SSA_Op, lhs, rhs, dst_v: u32) {
					#partial switch op {
					case .Eq_F64:
						emit32(a, 0x4E60_E400 | (rhs << 16) | (lhs << 5) | dst_v)
					case .Ne_F64:
						emit32(a, 0x4E60_E400 | (rhs << 16) | (lhs << 5) | dst_v)
						emit32(a, 0x6E20_5800 | (dst_v << 5) | dst_v)
					case .Gt_F64:
						emit32(a, 0x6EE0_E400 | (rhs << 16) | (lhs << 5) | dst_v)
					case .Ge_F64:
						emit32(a, 0x6E60_E400 | (rhs << 16) | (lhs << 5) | dst_v)
					case .Lt_F64:
						emit32(a, 0x6EE0_E400 | (lhs << 16) | (rhs << 5) | dst_v)
					case .Le_F64:
						emit32(a, 0x6E60_E400 | (lhs << 16) | (rhs << 5) | dst_v)
					}
				}
				emit_fcmp_pair(a, ins.op, lo0, ro0, VT0)
				ro1 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, 2*q + 1, VT3)
				emit_fcmp_pair(a, ins.op, lo1, ro1, VT1)
				vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
				emit32(a, 0x4E80_1800 | (VT1 << 16) | (VT0 << 5) | vd) // UZP1 Vd.4S, VT0.4S, VT1.4S
				commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Eq_Bool, .Ne_Bool, .And_Bool, .Or_Bool, .Xor_Bool:
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b)
			for q in 0 ..< vec_quads {
				va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
				vb := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, q, VT1)
				vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
				#partial switch ins.op {
				case .Eq_Bool:
					emit32(a, 0x6EA0_8C00 | (vb << 16) | (va << 5) | vd)
				case .Ne_Bool, .Xor_Bool:
					emit32(a, 0x6E20_1C00 | (vb << 16) | (va << 5) | vd)
				case .And_Bool:
					emit32(a, 0x4E20_1C00 | (vb << 16) | (va << 5) | vd)
				case .Or_Bool:
					emit32(a, 0x4EA0_1C00 | (vb << 16) | (va << 5) | vd)
				}
				commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Not_Bool:
			for q in 0 ..< vec_quads {
				va := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT0)
				vd := dst_i32_q(reg0, reg1, ins.phys_dst, q, VT0)
				emit32(a, 0x6E20_5800 | (va << 5) | vd) // MVN
				commit_i32_q(a, reg0, reg1, pair_stride_q, vd, ins.phys_dst, q)
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Select:
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b)
			materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_c)
			if ins.res_type == TYPE_SET_REAL {
				for q in 0 ..< vec_quads {
					vc := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT3)
					emit32(a, 0x0F20_A400 | (vc << 5) | VT0) // SXTL VT0.2D, Vc.2S
					vt0 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, 2*q, VT1)
					vf0 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_c, 2*q, VT2)
					emit32(a, 0x6E60_1C00 | (vf0 << 16) | (vt0 << 5) | VT0) // BSL VT0.16B, Vt0, Vf0
					commit_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, VT0, ins.phys_dst, 2*q)

					vc2 := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT3)
					emit32(a, 0x4F20_A400 | (vc2 << 5) | VT0) // SXTL2 VT0.2D, Vc.4S
					vt1 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, 2*q + 1, VT1)
					vf1 := get_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_c, 2*q + 1, VT2)
					emit32(a, 0x6E60_1C00 | (vf1 << 16) | (vt1 << 5) | VT0)
					commit_f64_p(a, reg0, reg1, pair_stride_q, vec_quads, VT0, ins.phys_dst, 2*q + 1)
				}
			} else {
				materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a)
				materialize_neon_slot(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b)
				for q in 0 ..< vec_quads {
					vc := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_a, q, VT2)
					vt := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_b, q, VT0)
					vf := get_i32_q(a, reg0, reg1, pair_stride_q, vec_quads, num_pairs, pend, ins.phys_c, q, VT1)
					emit_mov_16b(a, VT3, vc)
					emit32(a, 0x6E60_1C00 | (vf << 16) | (vt << 5) | VT3) // BSL VT3.16B, Vt, Vf
					commit_i32_q(a, reg0, reg1, pair_stride_q, VT3, ins.phys_dst, q)
				}
			}
			if int(ins.phys_dst) < n_slots { pend[ins.phys_dst] = {} }

		case .Trap:
			emit_b_trap(a, Eval_Error(ins.imm0))
		}
	}

	if a.failed { return }

	emit32(a, 0x5280_0000) // MOV W0, #0
	epilogue_idx := a.len_words
	emit32(a, 0xA942_5BF5) // LDP x21, x22, [sp, #32]
	emit32(a, 0xA941_53F3) // LDP x19, x20, [sp, #16]
	emit32(a, 0xA8C3_7BFD) // LDP x29, x30, [sp], #48
	emit32(a, 0xD65F_03C0) // RET

	stub_idx: [Eval_Error]u32
	for tref in a.trap_refs {
		if stub_idx[tref.err] == 0 {
			stub_idx[tref.err] = a.len_words
			emit_mov_u32(a, X0, u32(tref.err))
			b_ep := a.len_words
			emit32(a, 0x1400_0000)
			patch_b_imm26(a, b_ep, epilogue_idx)
		}
		patch_b_imm26(a, tref.word_idx, stub_idx[tref.err])
	}
}

@(private)
jit_alloc_rwx :: proc(size: uint) -> rawptr {
	when ODIN_OS == .Darwin {
		p := jit_mmap(nil, c.size_t(size), JIT_PROT_RWX, JIT_MAP_FLAGS, -1, 0)
		if p == nil || uintptr(p) == ~uintptr(0) { return nil }
		return p
	} else {
		p := jit_mmap(nil, c.size_t(size), JIT_PROT_RW, JIT_MAP_ANON, -1, 0)
		if p == nil || uintptr(p) == ~uintptr(0) { return nil }
		return p
	}
}

@(private)
jit_free_rwx :: proc(ptr: rawptr, size: uint) {
	if ptr == nil || size == 0 { return }
	_ = jit_munmap(ptr, c.size_t(size))
}

jit_destroy :: proc(jit: ^Jit_State) {
	if jit.code_ptr != nil && jit.code_cap > 0 {
		jit_free_rwx(jit.code_ptr, jit.code_cap)
	}
	jit^ = {}
}

@(private)
jit_verify_equivalence :: proc(fn: ^Compiled_Function, ast: ^Ast_Program, entry: Jit_Fn, vec_lanes: int) -> bool {
	m := fn.num_inputs
	k := fn.num_outputs
	lanes := max(vec_lanes, 1)

	probe_in  := make([]f64, lanes * m)
	jit_out   := make([]f64, lanes * k)
	ref_out   := make([]f64, k)
	all_ref   := make([]f64, lanes * k)
	regs_slice := make([]u64, max(int(fn.num_phys_regs), 1) * lanes)
	defer {
		delete(probe_in)
		delete(jit_out)
		delete(ref_out)
		delete(all_ref)
		delete(regs_slice)
	}

	fill_probe :: proc(fn: ^Compiled_Function, dst: []f64, m, p_idx: int) {
		for ch in 0 ..< m {
			lo := fn.domain[2*ch]
			hi := fn.domain[2*ch + 1]
			span := hi - lo
			switch p_idx {
			case 0: dst[ch] = lo
			case 1: dst[ch] = lo + 0.5 * span
			case 2: dst[ch] = lo + ((ch & 1) == 0 ? 0.73 : 0.17) * span
			case 3: dst[ch] = hi
			case 4: dst[ch] = lo + ((ch & 1) == 0 ? 0.25 : 0.75) * span
			case 5:
				z := 0.0
				if z < lo { z = lo }
				if z > hi { z = hi }
				dst[ch] = z
			}
		}
	}

	tramp := jit_trampolines()
	num_probes := fn.ast_token_count > 50_000 ? 3 : 6
	all_ok := true

	for p_idx in 0 ..< num_probes {
		fill_probe(fn, probe_in[:m], m, p_idx)
		for l in 1 ..< lanes {
			copy(probe_in[l*m : (l+1)*m], probe_in[:m])
		}

		ref_err := eval_reference(ast, fn.domain, fn.range, probe_in[:m], ref_out, fn.clamp_inputs)
		if ref_err == .Step_Limit_Exceeded {
			return false
		}
		jit_err := Eval_Error(entry(raw_data(probe_in), raw_data(jit_out), raw_data(regs_slice), &tramp))
		if jit_err != ref_err {
			return false
		}
		if ref_err != .None {
			all_ok = false
		} else {
			for l in 0 ..< lanes {
				for ch in 0 ..< k {
					if transmute(u64)jit_out[l*k + ch] != transmute(u64)ref_out[ch] {
						return false
					}
				}
			}
			if p_idx < lanes {
				copy(all_ref[p_idx*k : (p_idx+1)*k], ref_out)
			}
		}
	}

	// For vectorized entries, also verify multi-lane independence (distinct inputs across lanes 0..<lanes)
	if vec_lanes > 1 && all_ok {
		for l in 0 ..< lanes {
			src_p := l < num_probes ? l : (l % num_probes)
			fill_probe(fn, probe_in[l*m : (l+1)*m], m, src_p)
		}
		jit_err := Eval_Error(entry(raw_data(probe_in), raw_data(jit_out), raw_data(regs_slice), &tramp))
		if jit_err != .None {
			return false
		}
		for l in 0 ..< lanes {
			src_p := l < num_probes ? l : (l % num_probes)
			for ch in 0 ..< k {
				if transmute(u64)jit_out[l*k + ch] != transmute(u64)all_ref[src_p*k + ch] {
					return false
				}
			}
		}
	}
	return true
}

@(private)
try_build_jit_code :: proc(fn: ^Compiled_Function, ast: ^Ast_Program, lay: ^Jit_Slot_Layout, vec_quads: int, allocator := context.allocator) -> (ok: bool, entry: Jit_Fn, code_ptr: rawptr, code_cap, code_len: uint) {
	live := max(fn.opt_instr_count, len(fn.instrs))
	bytes_per_op := uint(vec_quads == 2 ? 44 : (vec_quads == 1 ? 36 : 48))
	if uint(live) * 8 > JIT_MAX_CODE_BYTES {
		return false, nil, nil, 0, 0
	}
	est_bytes := min(uint(live) * bytes_per_op + 16384, JIT_MAX_CODE_BYTES)
	page_sz :: uint(16384)
	alloc_bytes := ((est_bytes + page_sz - 1) / page_sz) * page_sz
	if alloc_bytes > JIT_MAX_CODE_BYTES {
		alloc_bytes = JIT_MAX_CODE_BYTES
	}

	ptr := jit_alloc_rwx(alloc_bytes)
	if ptr == nil {
		return false, nil, nil, 0, 0
	}

	ja := Jit_Asm{
		buf       = cast([^]u32)ptr,
		cap_words = u32(alloc_bytes / 4),
		trap_refs = make([dynamic]Jit_Trap_Ref, 0, 32, allocator),
	}
	defer delete(ja.trap_refs)

	when ODIN_OS == .Darwin {
		pthread_jit_write_protect_np(0)
	}
	if vec_quads > 0 {
		jit_emit_neon_batch(&ja, fn, lay, vec_quads, allocator)
	} else {
		jit_emit_ssa(&ja, fn, lay, allocator)
	}
	when ODIN_OS == .Darwin {
		pthread_jit_write_protect_np(1)
	}

	if ja.failed || ja.len_words == 0 {
		jit_free_rwx(ptr, alloc_bytes)
		return false, nil, nil, 0, 0
	}

	cbytes := uint(ja.len_words) * 4
	when ODIN_OS == .Darwin {
		sys_icache_invalidate(ptr, c.size_t(cbytes))
	} else {
		if jit_mprotect(ptr, c.size_t(alloc_bytes), JIT_PROT_RX) != 0 {
			jit_free_rwx(ptr, alloc_bytes)
			return false, nil, nil, 0, 0
		}
		__clear_cache(ptr, rawptr(uintptr(ptr) + uintptr(cbytes)))
	}

	fn_ptr := cast(Jit_Fn)ptr
	lanes := vec_quads > 0 ? vec_quads * 4 : 0
	if !jit_verify_equivalence(fn, ast, fn_ptr, lanes) {
		jit_free_rwx(ptr, alloc_bytes)
		return false, nil, nil, 0, 0
	}
	return true, fn_ptr, ptr, alloc_bytes, cbytes
}

// Compile optimized SSA IR into native AArch64 machine code (8/4-wide NEON batch for straight-line
// kernels, or FP/GPR-pinned scalar JIT) and run the mandatory bit-for-bit equivalence gate.
jit_compile_and_verify :: proc(fn: ^Compiled_Function, ast: ^Ast_Program, allocator := context.allocator) -> bool {
	if !is_jit_supported_fn(fn) {
		return false
	}
	lay := analyze_jit_slots(fn, allocator)
	defer destroy_slot_layout(&lay, allocator)

	neon_ok, pref_quads := check_neon_eligibility(fn, &lay, allocator)
	if neon_ok {
		if ok, entry, ptr, cap_b, len_b := try_build_jit_code(fn, ast, &lay, pref_quads, allocator); ok {
			fn.jit = Jit_State{
				active    = true,
				vec_lanes = pref_quads * 4,
				entry     = entry,
				code_ptr  = ptr,
				code_cap  = cap_b,
				code_len  = len_b,
			}
			return true
		}
		if pref_quads == 2 {
			if ok, entry, ptr, cap_b, len_b := try_build_jit_code(fn, ast, &lay, 1, allocator); ok {
				fn.jit = Jit_State{
					active    = true,
					vec_lanes = 4,
					entry     = entry,
					code_ptr  = ptr,
					code_cap  = cap_b,
					code_len  = len_b,
				}
				return true
			}
		}
	}

	if ok, entry, ptr, cap_b, len_b := try_build_jit_code(fn, ast, &lay, 0, allocator); ok {
		fn.jit = Jit_State{
			active    = true,
			vec_lanes = 0,
			entry     = entry,
			code_ptr  = ptr,
			code_cap  = cap_b,
			code_len  = len_b,
		}
		return true
	}
	return false
}

jit_eval_batch :: proc(
	fn: ^Compiled_Function,
	inputs: []f64,
	outputs: []f64,
	regs_buf: []u64,
	lane_errors: []Eval_Error,
) -> Eval_Error {
	m := fn.num_inputs
	k := fn.num_outputs
	num_samples := len(inputs) / m
	tramp := jit_trampolines()
	entry := fn.jit.entry
	regs_ptr := raw_data(regs_buf)
	collect := lane_errors != nil
	first_err: Eval_Error = .None
	vec_lanes := fn.jit.vec_lanes

	if vec_lanes <= 1 {
		for s in 0 ..< num_samples {
			err := Eval_Error(entry(&inputs[s * m], &outputs[s * k], regs_ptr, &tramp))
			if collect { lane_errors[s] = err }
			if err != .None {
				if first_err == .None { first_err = err }
				if !collect { return first_err }
			}
		}
		return first_err
	}

	in_tmp_buf: [8 * 16]f64
	out_tmp_buf: [8 * 16]f64
	in_dyn: []f64
	out_dyn: []f64
	need_in := vec_lanes * m
	need_out := vec_lanes * k
	in_tmp  := need_in  <= len(in_tmp_buf)  ? in_tmp_buf[:need_in]   : nil
	out_tmp := need_out <= len(out_tmp_buf) ? out_tmp_buf[:need_out] : nil
	if in_tmp == nil  { in_dyn  = make([]f64, need_in);  in_tmp  = in_dyn }
	if out_tmp == nil { out_dyn = make([]f64, need_out); out_tmp = out_dyn }
	defer {
		if len(in_dyn) > 0  { delete(in_dyn) }
		if len(out_dyn) > 0 { delete(out_dyn) }
	}

	eval_single_lane_via_vec :: proc(
		entry: Jit_Fn,
		src_in: []f64,
		dst_out: []f64,
		m, k, vec_lanes: int,
		in_tmp, out_tmp: []f64,
		regs_ptr: [^]u64,
		tramp: ^Jit_Trampolines,
	) -> Eval_Error {
		for l in 0 ..< vec_lanes {
			copy(in_tmp[l*m : (l+1)*m], src_in)
		}
		err := Eval_Error(entry(raw_data(in_tmp), raw_data(out_tmp), regs_ptr, tramp))
		if err == .None {
			copy(dst_out, out_tmp[:k])
		}
		return err
	}

	s := 0
	for s + vec_lanes <= num_samples {
		err := Eval_Error(entry(&inputs[s * m], &outputs[s * k], regs_ptr, &tramp))
		if err == .None {
			if collect {
				for l in 0 ..< vec_lanes { lane_errors[s + l] = .None }
			}
		} else {
			if first_err == .None { first_err = err }
			if !collect { return first_err }
			for l in 0 ..< vec_lanes {
				le := eval_single_lane_via_vec(entry, inputs[(s+l)*m : (s+l+1)*m], outputs[(s+l)*k : (s+l+1)*k], m, k, vec_lanes, in_tmp, out_tmp, regs_ptr, &tramp)
				lane_errors[s + l] = le
				if le != .None && first_err == .None { first_err = le }
			}
		}
		s += vec_lanes
	}

	rem := num_samples - s
	if rem > 0 {
		for l in 0 ..< rem {
			copy(in_tmp[l*m : (l+1)*m], inputs[(s+l)*m : (s+l+1)*m])
		}
		for l in rem ..< vec_lanes {
			copy(in_tmp[l*m : (l+1)*m], inputs[s*m : (s+1)*m])
		}
		err := Eval_Error(entry(raw_data(in_tmp), raw_data(out_tmp), regs_ptr, &tramp))
		if err == .None {
			copy(outputs[s*k : num_samples*k], out_tmp[:rem*k])
			if collect {
				for l in 0 ..< rem { lane_errors[s + l] = .None }
			}
		} else {
			if !collect {
				if first_err == .None { first_err = err }
				return first_err
			}
			for l in 0 ..< rem {
				le := eval_single_lane_via_vec(entry, inputs[(s+l)*m : (s+l+1)*m], outputs[(s+l)*k : (s+l+1)*k], m, k, vec_lanes, in_tmp, out_tmp, regs_ptr, &tramp)
				lane_errors[s + l] = le
				if le != .None && first_err == .None { first_err = le }
			}
		}
	}
	return first_err
}

jit_eval_batch_planar :: proc(
	fn: ^Compiled_Function,
	inputs: [][]f64,
	outputs: [][]f64,
	regs_buf: []u64,
	lane_errors: []Eval_Error,
) -> Eval_Error {
	m := fn.num_inputs
	k := fn.num_outputs
	num_samples := len(inputs[0])
	tramp := jit_trampolines()
	entry := fn.jit.entry
	regs_ptr := raw_data(regs_buf)
	collect := lane_errors != nil
	first_err: Eval_Error = .None
	lanes := max(fn.jit.vec_lanes, 1)

	in_buf: [8 * 16]f64
	out_buf: [8 * 16]f64
	in_dyn: []f64
	out_dyn: []f64
	need_in := lanes * m
	need_out := lanes * k
	in_s  := need_in  <= len(in_buf)  ? in_buf[:need_in]   : nil
	out_s := need_out <= len(out_buf) ? out_buf[:need_out] : nil
	if in_s == nil  { in_dyn  = make([]f64, need_in);  in_s  = in_dyn }
	if out_s == nil { out_dyn = make([]f64, need_out); out_s = out_dyn }
	defer {
		if len(in_dyn) > 0  { delete(in_dyn) }
		if len(out_dyn) > 0 { delete(out_dyn) }
	}

	in_ptr  := raw_data(in_s)
	out_ptr := raw_data(out_s)

	if lanes == 1 {
		for s in 0 ..< num_samples {
			for ch in 0 ..< m { in_s[ch] = inputs[ch][s] }
			err := Eval_Error(entry(in_ptr, out_ptr, regs_ptr, &tramp))
			if collect { lane_errors[s] = err }
			if err != .None {
				if first_err == .None { first_err = err }
				if !collect { return first_err }
			} else {
				for ch in 0 ..< k { outputs[ch][s] = out_s[ch] }
			}
		}
		return first_err
	}

	s := 0
	for s < num_samples {
		chunk := min(lanes, num_samples - s)
		for l in 0 ..< chunk {
			for ch in 0 ..< m { in_s[l*m + ch] = inputs[ch][s + l] }
		}
		for l in chunk ..< lanes {
			for ch in 0 ..< m { in_s[l*m + ch] = inputs[ch][s] }
		}
		err := Eval_Error(entry(in_ptr, out_ptr, regs_ptr, &tramp))
		if err == .None {
			for l in 0 ..< chunk {
				for ch in 0 ..< k { outputs[ch][s + l] = out_s[l*k + ch] }
				if collect { lane_errors[s + l] = .None }
			}
		} else {
			if !collect { return err }
			for l in 0 ..< chunk {
				for ll in 0 ..< lanes {
					for ch in 0 ..< m { in_s[ll*m + ch] = inputs[ch][s + l] }
				}
				le := Eval_Error(entry(in_ptr, out_ptr, regs_ptr, &tramp))
				lane_errors[s + l] = le
				if le != .None {
					if first_err == .None { first_err = le }
				} else {
					for ch in 0 ..< k { outputs[ch][s + l] = out_s[ch] }
				}
			}
		}
		s += chunk
	}
	return first_err
}

} else {

jit_destroy :: proc(jit: ^Jit_State) {
	jit^ = {}
}

jit_compile_and_verify :: proc(fn: ^Compiled_Function, ast: ^Ast_Program, allocator := context.allocator) -> bool {
	return false
}

jit_eval_batch :: proc(
	fn: ^Compiled_Function,
	inputs: []f64,
	outputs: []f64,
	regs_buf: []u64,
	lane_errors: []Eval_Error,
) -> Eval_Error {
	return .Invalid_Function
}

jit_eval_batch_planar :: proc(
	fn: ^Compiled_Function,
	inputs: [][]f64,
	outputs: [][]f64,
	regs_buf: []u64,
	lane_errors: []Eval_Error,
) -> Eval_Error {
	return .Invalid_Function
}

}
