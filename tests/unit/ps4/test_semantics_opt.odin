package tests_ps4

import "core:math"
import "core:testing"
import ps4 "../../../src/ps4"

check_ps4_eval :: proc(
	t: ^testing.T,
	src: string,
	dom: []f64,
	rng: []f64,
	inputs: []f64,
	expected: []f64,
	clamp := true,
	tol := 1e-12,
	loc := #caller_location,
) {
	opts := ps4.DEFAULT_COMPILE_OPTIONS
	opts.clamp_inputs = clamp
	fn, err := ps4.compile(transmute([]u8)src, dom, rng, opts)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, ps4.Compile_Error.None, loc = loc)

	ast, aerr := ps4.parse_program(transmute([]u8)src)
	defer ps4.destroy_ast(&ast)
	testing.expect_value(t, aerr, ps4.Compile_Error.None, loc = loc)

	out_simd := make([]f64, len(expected))
	out_ref := make([]f64, len(expected))
	defer { delete(out_simd); delete(out_ref) }

	e_simd := ps4.eval_scalar(&fn, inputs, out_simd)
	e_ref := ps4.eval_reference(&ast, dom, rng, inputs, out_ref, clamp)
	testing.expect_value(t, e_simd, ps4.Eval_Error.None, loc = loc)
	testing.expect_value(t, e_ref, ps4.Eval_Error.None, loc = loc)

	for i in 0 ..< len(expected) {
		testing.expect(t, math.abs(out_simd[i] - out_ref[i]) == 0.0, loc = loc)
		testing.expect(t, math.abs(out_simd[i] - expected[i]) <= tol, loc = loc)
	}
}

@(test)
test_exact_atan_trig_and_round_semantics :: proc(t: ^testing.T) {
	dom2 := []f64{-100, 100, -100, 100}
	rng1 := []f64{-1e6, 1e6}

	// atan: num den atan -> [0, 360) degrees
	check_ps4_eval(t, "{ atan }", dom2, rng1, []f64{0, 1}, []f64{0.0})
	check_ps4_eval(t, "{ atan }", dom2, rng1, []f64{1, 1}, []f64{45.0})
	check_ps4_eval(t, "{ atan }", dom2, rng1, []f64{1, 0}, []f64{90.0})
	check_ps4_eval(t, "{ atan }", dom2, rng1, []f64{0, -1}, []f64{180.0})
	check_ps4_eval(t, "{ atan }", dom2, rng1, []f64{-1, 0}, []f64{270.0})
	check_ps4_eval(t, "{ atan }", dom2, rng1, []f64{-1, 1}, []f64{315.0})

	// sin / cos in degrees (including exact quarter-turns and multiples of 360)
	dom1 := []f64{-1e4, 1e4}
	check_ps4_eval(t, "{ sin }", dom1, rng1, []f64{0}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, "{ sin }", dom1, rng1, []f64{90}, []f64{1.0}, tol = 0.0)
	check_ps4_eval(t, "{ sin }", dom1, rng1, []f64{180}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, "{ sin }", dom1, rng1, []f64{270}, []f64{-1.0}, tol = 0.0)
	check_ps4_eval(t, "{ sin }", dom1, rng1, []f64{-90}, []f64{-1.0}, tol = 0.0)
	check_ps4_eval(t, "{ cos }", dom1, rng1, []f64{90}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, "{ cos }", dom1, rng1, []f64{180}, []f64{-1.0}, tol = 0.0)
	check_ps4_eval(t, "{ cos }", dom1, rng1, []f64{30}, []f64{math.sqrt_f64(3.0) / 2.0})

	// PostScript round: halfway rounds toward +infinity, exact on 0.5 - 1 ULP!
	check_ps4_eval(t, "{ round }", dom1, rng1, []f64{0.5}, []f64{1.0}, tol = 0.0)
	check_ps4_eval(t, "{ round }", dom1, rng1, []f64{-0.5}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, "{ round }", dom1, rng1, []f64{-1.5}, []f64{-1.0}, tol = 0.0)
	check_ps4_eval(t, "{ round }", dom1, rng1, []f64{0.49999999999999994}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, "{ round }", dom1, rng1, []f64{-0.49999999999999994}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, "{ round }", dom1, rng1, []f64{-0.5000000000000001}, []f64{-1.0}, tol = 0.0)

	// exp edge cases
	check_ps4_eval(t, "{ exp }", dom2, rng1, []f64{-2.0, 3.0}, []f64{-8.0}, tol = 0.0)
	check_ps4_eval(t, "{ exp }", dom2, rng1, []f64{0.0, 0.0}, []f64{1.0}, tol = 0.0)
}

@(test)
test_integer_idiv_mod_bitshift_and_overflow_promotion :: proc(t: ^testing.T) {
	dom2 := []f64{-1e9, 1e9, -1e9, 1e9}
	rng1 := []f64{-1e15, 1e15}

	// idiv / mod signs (truncating toward zero)
	check_ps4_eval(t, "{ cvi exch cvi exch idiv }", dom2, rng1, []f64{-7, 3}, []f64{-2.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi exch cvi exch mod }", dom2, rng1, []f64{-7, 3}, []f64{-1.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi exch cvi exch mod }", dom2, rng1, []f64{7, -3}, []f64{1.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi exch cvi exch mod }", dom2, rng1, []f64{-7, -3}, []f64{-1.0}, tol = 0.0)

	// MIN_I32 mod -1 == 0 without hardware IDIV trap!
	dom1 := []f64{-1e10, 1e10}
	check_ps4_eval(t, "{ cvi -1 mod }", dom1, rng1, []f64{-2147483648.0}, []f64{0.0}, tol = 0.0)

	// bitshift: positive left, negative logical right (zero fill!), >=32 / <=-32 -> 0
	check_ps4_eval(t, "{ pop -1 -1 bitshift }", dom1, rng1, []f64{0}, []f64{2147483647.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi exch cvi exch bitshift }", dom2, rng1, []f64{-1, -1}, []f64{2147483647.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi exch cvi exch bitshift }", dom2, rng1, []f64{1, 31}, []f64{-2147483648.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi exch cvi exch bitshift }", dom2, rng1, []f64{123, 32}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi exch cvi exch bitshift }", dom2, rng1, []f64{-1, -32}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi -2147483648 bitshift }", dom1, rng1, []f64{12345}, []f64{0.0}, tol = 0.0)

	// Integer overflow-to-Real promotion feeding subsequent operations!
	// When `x cvi 2000000000 add` overflows i32, it becomes Real; if followed by `2 idiv`, it traps Type_Mismatch!
	src_ovf := "{ cvi 2000000000 add 2 idiv }"
	fn, err := ps4.compile(transmute([]u8)src_ovf, []f64{-2e9, 2e9}, rng1)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, ps4.Compile_Error.None)

	ast, _ := ps4.parse_program(transmute([]u8)src_ovf)
	defer ps4.destroy_ast(&ast)

	out_s := [1]f64{}
	out_r := [1]f64{}
	// Within i32: 10 + 2000000000 fits in i32 -> idiv succeeds
	testing.expect_value(t, ps4.eval_scalar(&fn, []f64{10}, out_s[:]), ps4.Eval_Error.None)
	testing.expect_value(t, ps4.eval_reference(&ast, []f64{-2e9, 2e9}, rng1, []f64{10}, out_r[:]), ps4.Eval_Error.None)
	testing.expect_value(t, out_s[0], out_r[0])

	// Overflow: 2000000000 + 2000000000 -> Real(4e9) -> idiv -> Type_Mismatch!
	testing.expect_value(t, ps4.eval_scalar(&fn, []f64{2000000000}, out_s[:]), ps4.Eval_Error.Type_Mismatch)
	testing.expect_value(t, ps4.eval_reference(&ast, []f64{-2e9, 2e9}, rng1, []f64{2000000000}, out_r[:]), ps4.Eval_Error.Type_Mismatch)
}

@(test)
test_stack_shuffles_roll_copy_and_dynamic_index :: proc(t: ^testing.T) {
	dom := []f64{0, 10, 0, 10, 0, 10}
	rng := []f64{-100, 100, -100, 100, -100, 100}

	// PLRM roll examples: (a, b, c) 3 1 roll -> (c, a, b), (a, b, c) 3 -1 roll -> (b, c, a)
	check_ps4_eval(t, "{ 3 1 roll }", dom, rng, []f64{1, 2, 3}, []f64{3, 1, 2}, tol = 0.0)
	check_ps4_eval(t, "{ 3 -1 roll }", dom, rng, []f64{1, 2, 3}, []f64{2, 3, 1}, tol = 0.0)
	check_ps4_eval(t, "{ 3 0 roll }", dom, rng, []f64{1, 2, 3}, []f64{1, 2, 3}, tol = 0.0)

	// copy & index
	check_ps4_eval(t, "{ 2 copy add 3 1 roll add }", dom, rng, []f64{1, 2, 3}, []f64{1, 5, 5}, tol = 0.0)
	check_ps4_eval(t, "{ 10 20 30 40 5 -1 roll cvi index 5 1 roll pop pop pop pop }", []f64{0, 3}, []f64{0, 100}, []f64{0}, []f64{40}, tol = 0.0)
	check_ps4_eval(t, "{ 10 20 30 40 5 -1 roll cvi index 5 1 roll pop pop pop pop }", []f64{0, 3}, []f64{0, 100}, []f64{2}, []f64{20}, tol = 0.0)

	// Dynamic LUT via `index` (common Type 4 PDF idiom)
	lut_src := "{ 100.0 200.0 300.0 400.0 4 index cvi index 6 1 roll pop pop pop pop pop }"
	check_ps4_eval(t, lut_src, []f64{0, 3}, []f64{0, 500}, []f64{0}, []f64{400}, tol = 0.0)
	check_ps4_eval(t, lut_src, []f64{0, 3}, []f64{0, 500}, []f64{3}, []f64{100}, tol = 0.0)
}

@(test)
test_ssa_optimizations_and_cvi_modular_semantics :: proc(t: ^testing.T) {
	dom := []f64{0, 1}
	rng := []f64{0, 1000}

	// 1. Dead stack-shuffle elimination & algebraic identity: should simplify down to Load_Input + Output_Store (2 ops)
	id_src := "{ 1 copy pop 1.0 mul 1.0 div -0.0 add +0.0 sub neg neg }"
	fn_id, err_id := ps4.compile(transmute([]u8)id_src, dom, rng)
	defer ps4.destroy(&fn_id)
	testing.expect_value(t, err_id, ps4.Compile_Error.None)
	// Only Load_Input and Output_Store remain!
	testing.expect_value(t, fn_id.opt_instr_count, 2)

	// 2. Pure dead shuffles with extra pushes popped
	dead_src := "{ 10 20 30 3 1 roll pop pop pop }"
	fn_dead, err_dead := ps4.compile(transmute([]u8)dead_src, dom, rng)
	defer ps4.destroy(&fn_dead)
	testing.expect_value(t, err_dead, ps4.Compile_Error.None)
	testing.expect_value(t, fn_dead.opt_instr_count, 2)

	// 3. Branchless if-conversion: clamp [0, 1] should have 0 If_Blocks!
	clamp_src := "{ dup 0.0 lt { pop 0.0 } if dup 1.0 gt { pop 1.0 } if }"
	fn_clamp, err_clamp := ps4.compile(transmute([]u8)clamp_src, []f64{-10, 10}, []f64{-10, 10})
	defer ps4.destroy(&fn_clamp)
	testing.expect_value(t, err_clamp, ps4.Compile_Error.None)
	for &ins in fn_clamp.instrs {
		testing.expect(t, ins.op != .If_Block)
	}
	check_ps4_eval(t, clamp_src, []f64{-10, 10}, []f64{-10, 10}, []f64{-2.5}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, clamp_src, []f64{-10, 10}, []f64{-10, 10}, []f64{0.4}, []f64{0.4}, tol = 0.0)
	check_ps4_eval(t, clamp_src, []f64{-10, 10}, []f64{-10, 10}, []f64{3.7}, []f64{1.0}, tol = 0.0)

	// 4. cvi + modular integer arithmetic sequences MUST preserve exact truncation & modulo (not turn into float ops!)
	mod_src := "{ 100 mul cvi 7 add 13 mod 255 and cvr 12.0 div }"
	fn_mod, err_mod := ps4.compile(transmute([]u8)mod_src, dom, rng)
	defer ps4.destroy(&fn_mod)
	testing.expect_value(t, err_mod, ps4.Compile_Error.None)
	for x_i in 0 ..= 100 {
		x := f64(x_i) / 100.0
		exp := f64(((i32(x * 100.0) + 7) % 13) & 255) / 12.0
		check_ps4_eval(t, mod_src, dom, rng, []f64{x}, []f64{exp}, tol = 0.0)
	}
	// Negative cvi + mod must keep truncating remainder sign, NOT bitwise AND!
	neg_mod_src := "{ 10 mul cvi 4 mod }"
	check_ps4_eval(t, neg_mod_src, []f64{-1, 1}, []f64{-10, 10}, []f64{-0.7}, []f64{-3.0}, tol = 0.0)

	// 5. Constant folding collapses constant subtrees
	cf_src := "{ pop 3 4 add 5 mul 2 idiv 3 mod 100 add }"
	fn_cf, err_cf := ps4.compile(transmute([]u8)cf_src, dom, rng)
	defer ps4.destroy(&fn_cf)
	testing.expect_value(t, err_cf, ps4.Compile_Error.None)
	testing.expect(t, fn_cf.opt_instr_count <= 4)
	check_ps4_eval(t, cf_src, dom, rng, []f64{0.25}, []f64{102.0}, tol = 0.0)

	// 6. CSE deduplicates identical pure subexpressions
	cse_src := "{ dup 2.5 mul 1.0 add exch 2.5 mul 1.0 add mul }"
	fn_cse, err_cse := ps4.compile(transmute([]u8)cse_src, dom, rng)
	defer ps4.destroy(&fn_cse)
	testing.expect_value(t, err_cse, ps4.Compile_Error.None)
	testing.expect(t, fn_cse.opt_instr_count < fn_cse.raw_instr_count)
	check_ps4_eval(t, cse_src, dom, rng, []f64{0.6}, []f64{6.25}, tol = 0.0)

	// 7. -0.0 exact IEEE-754 sign-bit preservation: -0.5 cvi cvr == +0.0 (bit pattern 0), whereas -0.5 truncate == -0.0 (0x8000...)
	{
		fn_pos0, err_pos0 := ps4.compile(transmute([]u8)string("{ cvi cvr }"), []f64{-1, 1}, []f64{-1, 1})
		defer ps4.destroy(&fn_pos0)
		testing.expect_value(t, err_pos0, ps4.Compile_Error.None)
		out_pos0 := [1]f64{}
		testing.expect_value(t, ps4.eval_scalar(&fn_pos0, []f64{-0.5}, out_pos0[:]), ps4.Eval_Error.None)
		testing.expect_value(t, transmute(u64)out_pos0[0], u64(0))

		fn_neg0, err_neg0 := ps4.compile(transmute([]u8)string("{ truncate }"), []f64{-1, 1}, []f64{-1, 1})
		defer ps4.destroy(&fn_neg0)
		testing.expect_value(t, err_neg0, ps4.Compile_Error.None)
		out_neg0 := [1]f64{}
		testing.expect_value(t, ps4.eval_scalar(&fn_neg0, []f64{-0.5}, out_neg0[:]), ps4.Eval_Error.None)
		testing.expect_value(t, transmute(u64)out_neg0[0], u64(0x8000_0000_0000_0000))
	}

	// 8. Non-negative cvi + power-of-2 mod/idiv compiles to bitwise ops (no Mod_I32 / Idiv_I32)
	pow2_src := "{ 1000 mul cvi 256 mod 16 idiv }"
	fn_p2, err_p2 := ps4.compile(transmute([]u8)pow2_src, []f64{0, 1}, []f64{0, 100})
	defer ps4.destroy(&fn_p2)
	testing.expect_value(t, err_p2, ps4.Compile_Error.None)
	for &ins in fn_p2.instrs {
		testing.expect(t, ins.op != .Mod_I32 && ins.op != .Idiv_I32)
	}
	check_ps4_eval(t, pow2_src, []f64{0, 1}, []f64{0, 100}, []f64{0.777}, []f64{0.0}, tol = 0.0)
	check_ps4_eval(t, pow2_src, []f64{0, 1}, []f64{0, 100}, []f64{0.785}, []f64{1.0}, tol = 0.0)
}

@(test)
test_dynamic_roll_polymorphic_merges_and_checked_int :: proc(t: ^testing.T) {
	// Dynamic roll: input x determines shift count j on [10, 20, 30]
	droll_src := "{ 10 20 30 4 -1 roll cvi 3 exch roll pop pop }"
	check_ps4_eval(t, droll_src, []f64{-5, 5}, []f64{0, 100}, []f64{0}, []f64{10}, tol = 0.0)
	check_ps4_eval(t, droll_src, []f64{-5, 5}, []f64{0, 100}, []f64{1}, []f64{30}, tol = 0.0)
	check_ps4_eval(t, droll_src, []f64{-5, 5}, []f64{0, 100}, []f64{-1}, []f64{20}, tol = 0.0)

	// Polymorphic Int/Real merge feeding integer-only `idiv`
	poly_src := "{ dup 0 gt { pop 10 } { pop 2.5 } ifelse 2 idiv }"
	dom := []f64{-10, 10}
	rng := []f64{-100, 100}
	fn_poly, err_poly := ps4.compile(transmute([]u8)poly_src, dom, rng)
	defer ps4.destroy(&fn_poly)
	testing.expect_value(t, err_poly, ps4.Compile_Error.None)

	in_batch := []f64{1.0, -1.0, 5.0, 0.0}
	out_batch := make([]f64, 4)
	lane_errs := make([]ps4.Eval_Error, 4)
	defer { delete(out_batch); delete(lane_errs) }

	testing.expect_value(t, ps4.eval_batch(&fn_poly, in_batch, out_batch, nil, lane_errs), ps4.Eval_Error.Type_Mismatch)
	testing.expect_value(t, lane_errs[0], ps4.Eval_Error.None)
	testing.expect_value(t, lane_errs[1], ps4.Eval_Error.Type_Mismatch)
	testing.expect_value(t, lane_errs[2], ps4.Eval_Error.None)
	testing.expect_value(t, lane_errs[3], ps4.Eval_Error.Type_Mismatch)
	testing.expect_value(t, out_batch[0], 5.0)
	testing.expect_value(t, out_batch[2], 5.0)

	// Polymorphic Bool/Int merge feeding `if` (Dyn_Check_Bool)
	bool_poly := "{ dup 0 gt { pop true } { pop 1 } ifelse { 42 } { 99 } ifelse }"
	fn_bp, err_bp := ps4.compile(transmute([]u8)bool_poly, dom, rng)
	defer ps4.destroy(&fn_bp)
	testing.expect_value(t, err_bp, ps4.Compile_Error.None)
	testing.expect_value(t, ps4.eval_batch(&fn_bp, in_batch, out_batch, nil, lane_errs), ps4.Eval_Error.Type_Mismatch)
	testing.expect_value(t, lane_errs[0], ps4.Eval_Error.None)
	testing.expect_value(t, lane_errs[1], ps4.Eval_Error.Type_Mismatch)
	testing.expect_value(t, out_batch[0], 42.0)

	// Checked i32 arithmetic overflow across SIMD lanes (Int + Int overflowing to Real in some lanes)
	chk_src := "{ cvi 2000000000 add 1 sub }"
	fn_chk, err_chk := ps4.compile(transmute([]u8)chk_src, []f64{-2e9, 2e9}, []f64{-1e12, 1e12})
	defer ps4.destroy(&fn_chk)
	testing.expect_value(t, err_chk, ps4.Compile_Error.None)

	ast_chk, _ := ps4.parse_program(transmute([]u8)chk_src)
	defer ps4.destroy_ast(&ast_chk)

	chk_in := []f64{10.0, 2000000000.0, -2000000000.0, 147483648.0}
	chk_out := make([]f64, 4)
	defer delete(chk_out)
	testing.expect_value(t, ps4.eval_batch(&fn_chk, chk_in, chk_out), ps4.Eval_Error.None)
	for s, i in chk_in {
		r := [1]f64{}
		testing.expect_value(t, ps4.eval_reference(&ast_chk, []f64{-2e9, 2e9}, []f64{-1e12, 1e12}, []f64{s}, r[:]), ps4.Eval_Error.None)
		testing.expect_value(t, chk_out[i], r[0])
	}

	// Neg_Int_Checked / Abs_Int_Checked on MIN_I32
	min_i32_src := "{ cvi neg }"
	check_ps4_eval(t, min_i32_src, []f64{-3e9, 3e9}, []f64{-3e9, 3e9}, []f64{-2147483648.0}, []f64{2147483648.0}, tol = 0.0)
	check_ps4_eval(t, "{ cvi abs }", []f64{-3e9, 3e9}, []f64{-3e9, 3e9}, []f64{-2147483648.0}, []f64{2147483648.0}, tol = 0.0)
}
