package tests_ps4

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import ps4 "../../../src/ps4"

SplitMix64 :: struct {
	state: u64,
}

rng_next :: proc(r: ^SplitMix64) -> u64 {
	r.state += 0x9e3779b97f4a7c15
	z := r.state
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

rng_range :: proc(r: ^SplitMix64, n: u64) -> u64 {
	return rng_next(r) % n
}

rng_f64 :: proc(r: ^SplitMix64, lo, hi: f64) -> f64 {
	u := f64(rng_next(r) >> 11) / f64(u64(1) << 53)
	return lo + u * (hi - lo)
}

@(test)
test_simd_batch_lengths_branches_and_interior_traps :: proc(t: ^testing.T) {
	// Function with divergent branches AND an interior trap at x == 0.5 (never skip blocks by boundary sampling!)
	// Note: boundaries x=0.0 and x=1.0 succeed and yield 0.0, while x=0.5 divides by zero!
	src := "{ dup 0.5 sub abs 1e-6 lt { pop 1 0 div } { dup 0.25 lt { 2 mul } { 0.5 mul } ifelse } ifelse }"
	dom := []f64{0, 1}
	rng := []f64{-10, 10}

	fn, err := ps4.compile(transmute([]u8)src, dom, rng)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, ps4.Compile_Error.None)

	ast, _ := ps4.parse_program(transmute([]u8)src)
	defer ps4.destroy_ast(&ast)

	// Batch where boundary samples (0.0 and 1.0) are safe, but interior sample (0.5) traps!
	in_trap := []f64{0.0, 0.2, 0.5, 1.0}
	out_trap := make([]f64, 4)
	errs := make([]ps4.Eval_Error, 4)
	defer { delete(out_trap); delete(errs) }

	// Without lane_errors: must NOT skip interior sample, must return Division_By_Zero
	testing.expect_value(t, ps4.eval_batch(&fn, in_trap, out_trap), ps4.Eval_Error.Division_By_Zero)

	// With lane_errors: lane 2 records Division_By_Zero while lanes 0, 1, 3 produce exact reference values!
	testing.expect_value(t, ps4.eval_batch(&fn, in_trap, out_trap, nil, errs), ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, errs[0], ps4.Eval_Error.None)
	testing.expect_value(t, errs[1], ps4.Eval_Error.None)
	testing.expect_value(t, errs[2], ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, errs[3], ps4.Eval_Error.None)
	testing.expect_value(t, out_trap[0], 0.0)
	testing.expect_value(t, out_trap[1], 0.4)
	testing.expect_value(t, out_trap[3], 0.5)

	// Test batch lengths 0, 1, 2, 3, 4, 5, 7, 8, 17, 1023 on safe multi-input/multi-output divergent branches
	m_src := "{ 2 copy gt { exch sin exch cos } { exch 0.5 add sqrt exch 1 add ln } ifelse }"
	m_dom := []f64{0, 10, 0, 10}
	m_rng := []f64{-10, 10, -10, 10}

	m_fn, m_err := ps4.compile(transmute([]u8)m_src, m_dom, m_rng)
	defer ps4.destroy(&m_fn)
	testing.expect_value(t, m_err, ps4.Compile_Error.None)

	m_ast, _ := ps4.parse_program(transmute([]u8)m_src)
	defer ps4.destroy_ast(&m_ast)

	scratch: ps4.Eval_Scratch
	defer ps4.eval_scratch_destroy(&scratch)

	prng := SplitMix64{state = 0x123456789abcdef0}
	lengths := []int{0, 1, 2, 3, 4, 5, 7, 8, 17, 1023}
	for n in lengths {
		in_aos := make([]f64, n * 2)
		out_aos := make([]f64, n * 2)
		in_p0 := make([]f64, n)
		in_p1 := make([]f64, n)
		out_p0 := make([]f64, n)
		out_p1 := make([]f64, n)
		defer {
			delete(in_aos); delete(out_aos)
			delete(in_p0); delete(in_p1); delete(out_p0); delete(out_p1)
		}

		for i in 0 ..< n {
			x0 := rng_f64(&prng, -1.0, 11.0)
			x1 := rng_f64(&prng, -1.0, 11.0)
			in_aos[2*i] = x0
			in_aos[2*i + 1] = x1
			in_p0[i] = x0
			in_p1[i] = x1
		}

		testing.expect_value(t, ps4.eval_batch(&m_fn, in_aos, out_aos, &scratch), ps4.Eval_Error.None)
		in_planar := [][]f64{in_p0, in_p1}
		out_planar := [][]f64{out_p0, out_p1}
		testing.expect_value(t, ps4.eval_batch_planar(&m_fn, in_planar, out_planar, &scratch), ps4.Eval_Error.None)

		for i in 0 ..< n {
			ref_out := [2]f64{}
			testing.expect_value(t, ps4.eval_reference(&m_ast, m_dom, m_rng, in_aos[2*i:2*i+2], ref_out[:]), ps4.Eval_Error.None)
			testing.expect_value(t, out_aos[2*i], ref_out[0])
			testing.expect_value(t, out_aos[2*i + 1], ref_out[1])
			testing.expect_value(t, out_p0[i], ref_out[0])
			testing.expect_value(t, out_p1[i], ref_out[1])
		}
	}
}

@(test)
test_deeply_unrolled_10k_plus_ops :: proc(t: ^testing.T) {
	// Build a deeply unrolled 12,000+ op Type 4 program mixing arithmetic, cvi/mod, and sequential branches!
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "{ ")
	// 1,500 iterations * ~9 tokens each = 13,500+ tokens!
	for i in 0 ..< 1500 {
		if i % 3 == 0 {
			strings.write_string(&b, "dup 0.5 gt { 0.97 mul 0.13 add } { 1.03 mul 0.07 add } ifelse ")
		} else if i % 3 == 1 {
			strings.write_string(&b, "1000.0 mul cvi 7 add 997 mod cvr 1000.0 div ")
		} else {
			strings.write_string(&b, "dup mul 0.5 mul 0.25 add ")
		}
	}
	strings.write_string(&b, "}")

	src := strings.to_string(b)
	dom := []f64{0, 1}
	rng := []f64{0, 1}

	fn, err := ps4.compile(transmute([]u8)src, dom, rng)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, ps4.Compile_Error.None)
	testing.expect(t, fn.ast_token_count > 10_000)
	// Linear-scan register allocator should compact thousands of SSA vregs into a small L1 register file!
	testing.expect(t, fn.num_phys_regs <= 32)

	ast, aerr := ps4.parse_program(transmute([]u8)src)
	defer ps4.destroy_ast(&ast)
	testing.expect_value(t, aerr, ps4.Compile_Error.None)

	samples := []f64{0.0, 0.125, 0.333, 0.5, 0.71, 0.875, 0.999, 1.0, -0.5, 1.5}
	out_simd := make([]f64, len(samples))
	defer delete(out_simd)

	testing.expect_value(t, ps4.eval_batch(&fn, samples, out_simd), ps4.Eval_Error.None)

	for s, idx in samples {
		ref := [1]f64{}
		testing.expect_value(t, ps4.eval_reference(&ast, dom, rng, []f64{s}, ref[:]), ps4.Eval_Error.None)
		testing.expect_value(t, out_simd[idx], ref[0])
	}
}

@(test)
test_differential_fuzz_simd_vs_scalar_reference :: proc(t: ^testing.T) {
	prng := SplitMix64{state = 0xdeadbeefcafebabe}

	// Generate 80 random well-typed Type 4 programs (2 inputs -> 2 outputs) including:
	// - float arithmetic, trig, sqrt/ln/exp (via safe abs + offset)
	// - cvi + modular integer arithmetic (idiv, mod, bitshift, and, or, xor)
	// - stack shuffles (dup, exch, index, roll, copy)
	// - nested if / ifelse branches with divergent paths
	dom := []f64{-10, 10, -10, 10}
	rng := []f64{-1e6, 1e6, -1e6, 1e6}

	scratch: ps4.Eval_Scratch
	defer ps4.eval_scratch_destroy(&scratch)

	for prog_idx in 0 ..< 80 {
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "{ ")

		emit_body :: proc(b: ^strings.Builder, r: ^SplitMix64, depth: int) {
			steps := 6 + int(rng_range(r, 10))
			for _ in 0 ..< steps {
				kind := rng_range(r, 10)
				switch kind {
				case 0: // float binary op on top 2 (keeping stack depth 2)
					ops := []string{"add", "sub", "mul"}
					fmt.sbprintf(b, "2 copy %s 3 1 roll pop ", ops[rng_range(r, u64(len(ops)))])
				case 1: // safe div / atan / sqrt / ln / cos / sin / round / floor / ceiling / truncate
					choice := rng_range(r, 8)
					switch choice {
					case 0: strings.write_string(b, "dup mul 0.1 add sqrt ")
					case 1: strings.write_string(b, "abs 0.01 add ln ")
					case 2: strings.write_string(b, "abs 0.01 add log ")
					case 3: strings.write_string(b, "18.0 mul sin ")
					case 4: strings.write_string(b, "18.0 mul cos ")
					case 5: strings.write_string(b, "round ")
					case 6: strings.write_string(b, "dup 1.0 atan exch pop ")
					case 7: strings.write_string(b, "exch dup dup mul 0.5 add 3 1 roll div ")
					}
				case 2: // cvi + modular integer arithmetic sequence
					m := 1 + int(rng_range(r, 64))
					sh := -4 + int(rng_range(r, 9))
					fmt.sbprintf(b, "10.0 mul cvi 7 add %d mod 255 and %d bitshift 1 or cvr 0.01 mul ", m, sh)
				case 3: // stack shuffles preserving depth 2
					switch rng_range(r, 4) {
					case 0: strings.write_string(b, "exch ")
					case 1: strings.write_string(b, "2 1 roll ")
					case 2: strings.write_string(b, "2 -1 roll ")
					case 3: strings.write_string(b, "1 index add exch ")
					}
				case 4: // copy + pop preserving depth 2
					strings.write_string(b, "2 copy add 3 1 roll pop ")
				case 5, 6: // conditional if / ifelse
					if depth < 2 {
						thresh := rng_f64(r, -5.0, 5.0)
						if rng_range(r, 2) == 0 {
							fmt.sbprintf(b, "dup %.4f gt ", thresh)
							strings.write_string(b, "{ ")
							emit_body(b, r, depth + 1)
							strings.write_string(b, "} if ")
						} else {
							strings.write_string(b, "2 copy le { ")
							emit_body(b, r, depth + 1)
							strings.write_string(b, "} { ")
							emit_body(b, r, depth + 1)
							strings.write_string(b, "} ifelse ")
						}
					}
				case 7: // potentially trapping conditional branch!
					if depth < 2 {
						strings.write_string(b, "dup 0.0 gt { 1.0 exch div } { abs sqrt } ifelse ")
					}
				case 8: // int comparison + boolean logic + ifelse
					if depth < 2 {
						strings.write_string(b, "2 copy gt 1 index cvi 0 eq not and { neg } { 1.0 add } ifelse ")
					}
				case 9: // exp with safe positive base
					strings.write_string(b, "abs 0.1 add 1.5 exp 1e6 div ")
				}
			}
		}

		emit_body(&b, &prng, 0)
		strings.write_string(&b, "}")
		src := strings.to_string(b)

		fn, err := ps4.compile(transmute([]u8)src, dom, rng)
		defer ps4.destroy(&fn)
		if err != .None {
			testing.fail_now(t, fmt.tprintf("fuzz prog %d failed compile: %v\nsrc=%s", prog_idx, err, src))
		}

		ast, aerr := ps4.parse_program(transmute([]u8)src)
		defer ps4.destroy_ast(&ast)
		testing.expect_value(t, aerr, ps4.Compile_Error.None)

		NUM_SAMPLES :: 37 // intentionally not divisible by 4!
		in_aos := make([]f64, NUM_SAMPLES * 2)
		out_aos := make([]f64, NUM_SAMPLES * 2)
		lane_errs := make([]ps4.Eval_Error, NUM_SAMPLES)
		defer { delete(in_aos); delete(out_aos); delete(lane_errs) }

		for i in 0 ..< NUM_SAMPLES {
			in_aos[2*i] = rng_f64(&prng, -12.0, 12.0)
			in_aos[2*i + 1] = rng_f64(&prng, -12.0, 12.0)
		}

		_ = ps4.eval_batch(&fn, in_aos, out_aos, &scratch, lane_errs)

		unopt_opts := ps4.DEFAULT_COMPILE_OPTIONS
		unopt_opts.optimize = false
		fn_unopt, _ := ps4.compile(transmute([]u8)src, dom, rng, unopt_opts)
		defer ps4.destroy(&fn_unopt)
		out_unopt := make([]f64, NUM_SAMPLES * 2)
		errs_unopt := make([]ps4.Eval_Error, NUM_SAMPLES)
		defer { delete(out_unopt); delete(errs_unopt) }
		_ = ps4.eval_batch(&fn_unopt, in_aos, out_unopt, nil, errs_unopt)

		for i in 0 ..< NUM_SAMPLES {
			ref_out := [2]f64{}
			ref_err := ps4.eval_reference(&ast, dom, rng, in_aos[2*i:2*i+2], ref_out[:])
			if lane_errs[i] != ref_err {
				testing.fail_now(t, fmt.tprintf("fuzz prog %d sample %d err mismatch: simd=%v unopt=%v ref=%v\nsrc=%s", prog_idx, i, lane_errs[i], errs_unopt[i], ref_err, src))
			}
			if ref_err == .None {
				if out_aos[2*i] != ref_out[0] || out_aos[2*i + 1] != ref_out[1] {
					testing.fail_now(t, fmt.tprintf("fuzz prog %d sample %d value mismatch: simd=[%v,%v] unopt=[%v,%v] ref=[%v,%v]\nin=[%v,%v]", prog_idx, i, out_aos[2*i], out_aos[2*i+1], out_unopt[2*i], out_unopt[2*i+1], ref_out[0], ref_out[1], in_aos[2*i], in_aos[2*i+1]))
				}
			}
		}
	}
}

@(test)
test_eval_error_guards_and_planar_lane_errors :: proc(t: ^testing.T) {
	// Zero-initialized Compiled_Function -> Invalid_Function
	empty_fn: ps4.Compiled_Function
	out1 := [1]f64{}
	testing.expect_value(t, ps4.eval_batch(&empty_fn, []f64{0}, out1[:]), ps4.Eval_Error.Invalid_Function)
	testing.expect_value(t, ps4.eval_batch_planar(&empty_fn, [][]f64{{0}}, [][]f64{out1[:]}), ps4.Eval_Error.Invalid_Function)

	dom := []f64{0, 10}
	rng := []f64{-100, 100}
	src := "{ dup 2.0 eq { pop 1 0 div } { dup 5.0 eq { pop -1 sqrt } { 3 mul } ifelse } ifelse }"
	fn, err := ps4.compile(transmute([]u8)src, dom, rng)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, ps4.Compile_Error.None)

	// Invalid arg counts & non-finite input
	testing.expect_value(t, ps4.eval_batch(&fn, []f64{1, 2}, out1[:]), ps4.Eval_Error.Invalid_Arg_Count)
	testing.expect_value(t, ps4.eval_batch(&fn, []f64{math.nan_f64()}, out1[:]), ps4.Eval_Error.Non_Finite_Input)
	testing.expect_value(t, ps4.eval_batch(&fn, []f64{math.inf_f64(1)}, out1[:]), ps4.Eval_Error.Non_Finite_Input)

	// Planar batch with nested traps + valid lanes (length 5 -> 2 chunks)
	in_p := [][]f64{{1.0, 2.0, 5.0, 3.0, 4.0}}
	out_p := [][]f64{{0.0, 0.0, 0.0, 0.0, 0.0}}
	lerrs := make([]ps4.Eval_Error, 5)
	defer delete(lerrs)

	testing.expect_value(t, ps4.eval_batch_planar(&fn, in_p, out_p, nil, lerrs), ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, lerrs[0], ps4.Eval_Error.None)
	testing.expect_value(t, lerrs[1], ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, lerrs[2], ps4.Eval_Error.Domain_Math_Error)
	testing.expect_value(t, lerrs[3], ps4.Eval_Error.None)
	testing.expect_value(t, lerrs[4], ps4.Eval_Error.None)
	testing.expect_value(t, out_p[0][0], 3.0)
	testing.expect_value(t, out_p[0][3], 9.0)
	testing.expect_value(t, out_p[0][4], 12.0)

	// Scalar reference step budget guard
	ast, _ := ps4.parse_program(transmute([]u8)string("{ 1 add 2 mul 3 sub }"))
	defer ps4.destroy_ast(&ast)
	testing.expect_value(t, ps4.eval_reference(&ast, dom, rng, []f64{1.0}, out1[:], true, 64, 2), ps4.Eval_Error.Step_Limit_Exceeded)
}

@(test)
test_enigma_feistel_and_oraculo_mandelbrot_patterns :: proc(t: ^testing.T) {
	// 1. Enigma-style Feistel network (cvi + square + xor + 4096 mod -> bitwise AND reduction)
	eb := strings.builder_make()
	defer strings.builder_destroy(&eb)
	strings.write_string(&eb, "{ cvi exch cvi exch ")
	for r in 0 ..< 800 {
		k := (r * 173 + 41) % 4096
		if r % 2 == 0 {
			fmt.sbprintf(&eb, "dup dup mul %d add 3 -1 roll add 4093 mod ", k)
		} else {
			fmt.sbprintf(&eb, "dup dup mul %d add 3 -1 roll xor 4096 mod ", k)
		}
	}
	strings.write_string(&eb, "exch 4095 div exch 4095 div 1 2 index sub }")
	esrc := strings.to_string(eb)
	edom := []f64{0, 1000, 0, 1000}
	erng := []f64{0, 1, 0, 1, 0, 1}

	efn, eerr := ps4.compile(transmute([]u8)esrc, edom, erng)
	defer ps4.destroy(&efn)
	testing.expect_value(t, eerr, ps4.Compile_Error.None)
	testing.expect(t, efn.num_phys_regs <= 16)

	east, _ := ps4.parse_program(transmute([]u8)esrc)
	defer ps4.destroy_ast(&east)

	ein := []f64{10.0, 20.0, 123.0, 456.0, 999.0, 1.0, 0.0, 0.0, 512.0, 512.0}
	eout := make([]f64, 5 * 3)
	defer delete(eout)
	testing.expect_value(t, ps4.eval_batch(&efn, ein, eout), ps4.Eval_Error.None)
	for i in 0 ..< 5 {
		ref := [3]f64{}
		testing.expect_value(t, ps4.eval_reference(&east, edom, erng, ein[2*i:2*i+2], ref[:]), ps4.Eval_Error.None)
		testing.expect_value(t, eout[3*i], ref[0])
		testing.expect_value(t, eout[3*i + 1], ref[1])
		testing.expect_value(t, eout[3*i + 2], ref[2])
	}

	// 2. Firmamento/Oraculo-style unrolled Mandelbrot with interior lattice trap (never skipped by boundary sampling!)
	mb := strings.builder_make()
	defer strings.builder_destroy(&mb)
	strings.write_string(&mb, "{ 0 0 0 ")
	for iter in 0 ..< 400 {
		strings.write_string(&mb, "2 copy dup mul exch dup mul add 4 lt { 2 copy mul 2 mul 3 1 roll dup mul exch dup mul sub neg 4 index add exch 3 index add 3 -1 roll 1 add 3 1 roll } if ")
		if iter >= 10 {
			strings.write_string(&mb, "2 copy 16000 mul sin exch 16000 mul sin mul 0.85 gt { exch pop 100 exch } if ")
		}
	}
	strings.write_string(&mb, "pop pop 3 1 roll pop pop dup 400 ge { pop 0 0 0 } { sqrt 40 mul dup sin 1 add 2 div exch dup 50 add sin 1 add 2 div exch 110 add sin 1 add 2 div } ifelse }")
	msrc := strings.to_string(mb)
	mdom := []f64{-0.8, 0.4, -0.6, 0.6}

	mfn, merr := ps4.compile(transmute([]u8)msrc, mdom, erng)
	defer ps4.destroy(&mfn)
	testing.expect_value(t, merr, ps4.Compile_Error.None)
	testing.expect(t, mfn.ast_token_count > 10_000)

	mast, _ := ps4.parse_program(transmute([]u8)msrc)
	defer ps4.destroy_ast(&mast)

	// Mix cardioid interior points (including trap hits) and exterior points in one SIMD batch!
	min_pts := []f64{-0.1, 0.0, -0.105625, 0.005625, -0.75, 0.1, 0.3, 0.5}
	mout := make([]f64, 4 * 3)
	defer delete(mout)
	testing.expect_value(t, ps4.eval_batch(&mfn, min_pts, mout), ps4.Eval_Error.None)
	for i in 0 ..< 4 {
		ref := [3]f64{}
		testing.expect_value(t, ps4.eval_reference(&mast, mdom, erng, min_pts[2*i:2*i+2], ref[:]), ps4.Eval_Error.None)
		testing.expect_value(t, mout[3*i], ref[0])
		testing.expect_value(t, mout[3*i + 1], ref[1])
		testing.expect_value(t, mout[3*i + 2], ref[2])
	}
}

@(test)
test_cross_branch_constant_merge_and_early_trap_abort :: proc(t: ^testing.T) {
	dom := []f64{-10, 10}
	rng := []f64{-100, 100}

	// Regression: trapping non-if-convertible `then_block` returning the same constant as `else_block`
	// evaluated on a 4-lane batch where ALL lanes take `else_block` (`then_active == 0`).
	src1 := "{ dup 0.0 gt { 1.0 exch div pop 42.0 } { pop 42.0 } ifelse }"
	fn1, err1 := ps4.compile(transmute([]u8)src1, dom, rng)
	defer ps4.destroy(&fn1)
	testing.expect_value(t, err1, ps4.Compile_Error.None)

	all_false := []f64{0.0, -1.0, -2.5, -10.0}
	out1 := make([]f64, 4)
	defer delete(out1)
	testing.expect_value(t, ps4.eval_batch(&fn1, all_false, out1), ps4.Eval_Error.None)
	for v in out1 {
		testing.expect_value(t, v, 42.0)
	}

	// Also when a downstream operation consumes the cross-branch constant merge AND when then_block traps on 0 div
	src2 := "{ dup 0.0 gt { pop 1.0 0.0 div pop 42.0 } { pop 42.0 } ifelse 1.0 add }"
	fn2, err2 := ps4.compile(transmute([]u8)src2, dom, rng)
	defer ps4.destroy(&fn2)
	testing.expect_value(t, err2, ps4.Compile_Error.None)
	testing.expect_value(t, ps4.eval_batch(&fn2, all_false, out1), ps4.Eval_Error.None)
	for v in out1 {
		testing.expect_value(t, v, 43.0)
	}

	// Mixed batch: lane 0 traps in then_block, lanes 1..3 take else_block; with !collect_per_lane returns immediately,
	// with collect_per_lane returns error on lane 0 and 43.0 on lanes 1..3.
	mixed := []f64{1.0, -1.0, 0.0, -3.0}
	testing.expect_value(t, ps4.eval_batch(&fn2, mixed, out1), ps4.Eval_Error.Division_By_Zero)
	lerrs2 := make([]ps4.Eval_Error, 4)
	defer delete(lerrs2)
	testing.expect_value(t, ps4.eval_batch(&fn2, mixed, out1, nil, lerrs2), ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, lerrs2[0], ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, lerrs2[1], ps4.Eval_Error.None)
	testing.expect_value(t, lerrs2[2], ps4.Eval_Error.None)
	testing.expect_value(t, lerrs2[3], ps4.Eval_Error.None)
	testing.expect_value(t, out1[1], 43.0)
	testing.expect_value(t, out1[2], 43.0)
	testing.expect_value(t, out1[3], 43.0)

	// Divergent trap in then_block while else_block would also trap `sqrt(-1)` if executed
	src4 := "{ dup 0.0 gt { pop 1.0 0.0 div } { pop -1.0 sqrt } ifelse }"
	fn4, err4 := ps4.compile(transmute([]u8)src4, dom, rng)
	defer ps4.destroy(&fn4)
	testing.expect_value(t, err4, ps4.Compile_Error.None)
	// All lanes take then_block and trap Division_By_Zero immediately without executing else_block
	testing.expect_value(t, ps4.eval_batch(&fn4, []f64{1.0, 2.0, 3.0, 4.0}, out1), ps4.Eval_Error.Division_By_Zero)
	// Mixed lanes: lane 0 traps Division_By_Zero in then_block, lane 1 traps Domain_Math_Error in else_block
	lerrs := make([]ps4.Eval_Error, 4)
	defer delete(lerrs)
	testing.expect_value(t, ps4.eval_batch(&fn4, []f64{1.0, -1.0, 2.0, -2.0}, out1, nil, lerrs), ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, lerrs[0], ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, lerrs[1], ps4.Eval_Error.Domain_Math_Error)
	testing.expect_value(t, lerrs[2], ps4.Eval_Error.Division_By_Zero)
	testing.expect_value(t, lerrs[3], ps4.Eval_Error.Domain_Math_Error)
}

@(test)
test_escape_disk_matches_scalar_orbit :: proc(t: ^testing.T) {
	fn := ps4.Compiled_Function{
		domain = []f64{-2, 2, -2, 2},
		range = []f64{0, 100, 0, 100, 0, 100},
		escape_loop = {
			active = true, max_iters = 80, im_scale = 2, iter_step = 1,
			escape_r2 = 4, ge_thresh = 80, ge_rgb = {80, 80, 80},
			epilogue_len = 2, epilogue_ops = {0 = {.Dup, 0}, 1 = {.Dup, 0}},
		},
	}
	input := []f64{0.24, 0, -0.15, 0.18}
	for k in 0..<4 {
		fn.escape_loop.abs_re = k%2 != 0
		if k == 2 { fn.escape_loop.escape_r2 = 0.04 }
		pair: [6]f64
		testing.expect_value(t, ps4.escape_loop_eval_batch(&fn, input, pair[:]), ps4.Eval_Error.None)
		for i in 0..<2 {
			one: [3]f64
			testing.expect_value(t, ps4.escape_loop_eval_batch(&fn, input[2*i:2*i+2], one[:]), ps4.Eval_Error.None)
			for j in 0..<3 { testing.expect_value(t, pair[3*i+j], one[j]) }
			testing.expect_value(t, one[0], f64(80) if k < 2 else f64(1))
		}
	}
}
