package tests_ps4

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import ps4 "../../../src/ps4"

@(test)
test_pdf_arena_conforme_ps4_cases :: proc(t: ^testing.T) {
	// 1. bitshift (conforme.py:2463)
	r, g, b := i32(72), i32(195), i32(140)
	bs_src := fmt.aprintf(
		"{{ pop %d 3 bitshift 255 div %d -4 bitshift 255 div %d 2 bitshift 255 div }}",
		r >> 3, (g << 4) | 9, b >> 2,
	)
	defer delete(bs_src)
	check_ps4_eval(t, bs_src, []f64{0, 1}, []f64{0, 1, 0, 1, 0, 1}, []f64{0.5}, []f64{f64(r) / 255.0, f64(g) / 255.0, f64(b) / 255.0})

	// 2. funcion_grande (conforme.py:2474): intermediate products > 2^31 stay Real
	fg_src := "{ pop 100000.0 100000.0 mul 25.0 mul 500000.0 div 500000.0 div 0.23529 mul " +
	          "100000.0 100000.0 mul 25.0 mul 500000.0 div 500000.0 div 0.70588 mul " +
	          "100000.0 100000.0 mul 25.0 mul 500000.0 div 500000.0 div 0.50980 mul }"
	check_ps4_eval(t, fg_src, []f64{0, 1}, []f64{0, 1, 0, 1, 0, 1}, []f64{1.0}, []f64{0.23529, 0.70588, 0.50980})

	// 3. funcion_mas (conforme.py:2485): leading '+' on integers and reals
	fm_src := "{ +1 sub +0.6667 add +0.2353 +0.7843 }"
	check_ps4_eval(t, fm_src, []f64{0, 1}, []f64{0, 1, 0, 1, 0, 1}, []f64{1.0}, []f64{0.6667, 0.2353, 0.7843})

	// 4. funcion_not (conforme.py:2498): logical `not` on booleans (not bitwise!)
	fn_src := "{ dup 0.5 ge not { 0.7843 } { 0.2353 } ifelse exch dup 0.5 lt not { 0.6667 } { 0.3137 } ifelse exch 0.5 gt not { 0.8627 } { 0.3529 } ifelse }"
	check_ps4_eval(t, fn_src, []f64{0, 1}, []f64{0, 1, 0, 1, 0, 1}, []f64{0.25}, []f64{0.7843, 0.3137, 0.8627})
	check_ps4_eval(t, fn_src, []f64{0, 1}, []f64{0, 1, 0, 1, 0, 1}, []f64{0.75}, []f64{0.2353, 0.6667, 0.3529})
}

@(test)
test_pdf_arena_hostile_ps4_cases :: proc(t: ^testing.T) {
	dom2 := []f64{0, 1, 0, 1}
	rng3 := []f64{0, 1, 0, 1, 0, 1}

	// 1. ps4_pila (hostil.py:358): 400 literals + 300 copy + 300 1 roll -> Output_Count_Mismatch (no stack OOB!)
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "{ ")
		for _ in 0 ..< 400 { strings.write_string(&b, "1 ") }
		strings.write_string(&b, "300 copy 300 1 roll }")
		expect_compile_err(t, strings.to_string(b), dom2, rng3, .Output_Count_Mismatch)

		// And when valid (pops extra items down to 3 outputs), executes cleanly without stack corruption!
		b2 := strings.builder_make()
		defer strings.builder_destroy(&b2)
		strings.write_string(&b2, "{ ")
		for _ in 0 ..< 400 { strings.write_string(&b2, "1 ") }
		strings.write_string(&b2, "300 copy 300 1 roll ")
		for _ in 0 ..< 700 { strings.write_string(&b2, "pop ") }
		strings.write_string(&b2, "0.5 }")
		check_ps4_eval(t, strings.to_string(b2), dom2, rng3, []f64{0.2, 0.3}, []f64{0.2, 0.3, 0.5}, tol = 0.0)
	}

	// 2. ps4_vacia (hostil.py:712): 8x `dup 0 gt { add } if` drains stack inside `if`
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "{ ")
		for _ in 0 ..< 8 { strings.write_string(&b, "dup 0 gt { add } if ") }
		strings.write_string(&b, "dup dup }")
		expect_compile_err(t, strings.to_string(b), dom2, rng3, .Branch_Stack_Mismatch)
	}

	// 3. ps4_negada(80) (hostil.py:719): DAG with 2^80 naive tree paths must compile & run in O(n)
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "{ pop ")
		for _ in 0 ..< 80 { strings.write_string(&b, "dup 1 add add ") }
		strings.write_string(&b, "neg sin abs dup dup }")
		src := strings.to_string(b)
		fn, err := ps4.compile(transmute([]u8)src, dom2, rng3)
		defer ps4.destroy(&fn)
		testing.expect_value(t, err, ps4.Compile_Error.None)

		ast, _ := ps4.parse_program(transmute([]u8)src)
		defer ps4.destroy_ast(&ast)
		in_b := []f64{0.0, 0.0, 0.25, 0.5, 0.75, 0.2, 1.0, 1.0}
		out_b := make([]f64, 4 * 3)
		defer delete(out_b)
		testing.expect_value(t, ps4.eval_batch(&fn, in_b, out_b), ps4.Eval_Error.None)
		for i in 0 ..< 4 {
			ref := [3]f64{}
			testing.expect_value(t, ps4.eval_reference(&ast, dom2, rng3, in_b[2*i:2*i+2], ref[:]), ps4.Eval_Error.None)
			testing.expect_value(t, out_b[3*i], ref[0])
			testing.expect_value(t, out_b[3*i + 1], ref[1])
			testing.expect_value(t, out_b[3*i + 2], ref[2])
		}
	}

	// 4. ps4_cuadrados(80) (hostil.py:933): 2x 80 squaring ops inside sequential `if`s
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "{ pop ")
		for _ in 0 ..< 2 {
			strings.write_string(&b, "dup 0.5 gt { ")
			for _ in 0 ..< 80 { strings.write_string(&b, "dup mul ") }
			strings.write_string(&b, "} if ")
		}
		strings.write_string(&b, "dup dup }")
		src := strings.to_string(b)
		fn, err := ps4.compile(transmute([]u8)src, dom2, rng3)
		defer ps4.destroy(&fn)
		testing.expect_value(t, err, ps4.Compile_Error.None)

		ast, _ := ps4.parse_program(transmute([]u8)src)
		defer ps4.destroy_ast(&ast)
		in_b := []f64{0.25, 0.0, 0.6, 0.0, 0.99, 0.0, 1.0, 0.0}
		out_b := make([]f64, 4 * 3)
		defer delete(out_b)
		testing.expect_value(t, ps4.eval_batch(&fn, in_b, out_b), ps4.Eval_Error.None)
		for i in 0 ..< 4 {
			ref := [3]f64{}
			testing.expect_value(t, ps4.eval_reference(&ast, dom2, rng3, in_b[2*i:2*i+2], ref[:]), ps4.Eval_Error.None)
			testing.expect_value(t, out_b[3*i], ref[0])
		}
	}

	// 5. ps4_ramas(64) (hostil.py:994): 64 deeply nested `if` blocks with divergent pixels
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "{ pop dup ")
		for i in 0 ..< 64 {
			fmt.sbprintf(&b, "dup %.4f gt ", f64(i) / 64.0 / 2.0)
			strings.write_string(&b, "{ 0.0001 add ")
		}
		for _ in 0 ..< 64 {
			strings.write_string(&b, "} if ")
		}
		strings.write_string(&b, "dup }")
		src := strings.to_string(b)
		fn, err := ps4.compile(transmute([]u8)src, dom2, rng3)
		defer ps4.destroy(&fn)
		testing.expect_value(t, err, ps4.Compile_Error.None)

		ast, _ := ps4.parse_program(transmute([]u8)src)
		defer ps4.destroy_ast(&ast)
		in_b := []f64{0.0, 0.0, 0.1, 0.0, 0.3, 0.0, 0.9, 0.0}
		out_b := make([]f64, 4 * 3)
		defer delete(out_b)
		testing.expect_value(t, ps4.eval_batch(&fn, in_b, out_b), ps4.Eval_Error.None)
		for i in 0 ..< 4 {
			ref := [3]f64{}
			testing.expect_value(t, ps4.eval_reference(&ast, dom2, rng3, in_b[2*i:2*i+2], ref[:]), ps4.Eval_Error.None)
			testing.expect_value(t, out_b[3*i], ref[0])
			testing.expect_value(t, out_b[3*i + 1], ref[1])
			testing.expect_value(t, out_b[3*i + 2], ref[2])
		}
	}

	// 6. funcion_enorme(50000) (hostil.py:445): `{ pop pop false { <50000 distinct adds> pop } if 0 0 0 }`
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "{ pop pop false { 0.0 ")
		for i in 0 ..< 50_000 {
			fmt.sbprintf(&b, "%.9f add ", 1000000.0 + f64(i)*3.1400009 + f64(i*i)*1e-6)
		}
		strings.write_string(&b, "pop } if 0 0 0 }")
		src := strings.to_string(b)
		fn, err := ps4.compile(transmute([]u8)src, dom2, rng3)
		defer ps4.destroy(&fn)
		testing.expect_value(t, err, ps4.Compile_Error.None)
		out := [3]f64{}
		testing.expect_value(t, ps4.eval_scalar(&fn, []f64{0.2, 0.8}, out[:]), ps4.Eval_Error.None)
		testing.expect_value(t, out[0], 0.0)
		testing.expect_value(t, out[1], 0.0)
		testing.expect_value(t, out[2], 0.0)
	}
}

@(test)
test_jit_arm64_equivalence_and_large_forward_branch :: proc(t: ^testing.T) {
	when ODIN_ARCH == .arm64 && (ODIN_OS == .Darwin || ODIN_OS == .Linux) {
		dom := []f64{0, 10}
		rng := []f64{-1e9, 1e9}

		// 1. Verify Tier-2 JIT activates cleanly and matches Tier-1 & reference across all major ops
		src := "{ dup 5.0 gt { dup 12.0 mul sin exch 1.5 add sqrt add round } { 10.0 mul cvi 7 add 13 mod -1 bitshift 255 and cvr } ifelse }"
		fn_jit, err := ps4.compile(transmute([]u8)src, dom, rng)
		defer ps4.destroy(&fn_jit)
		testing.expect_value(t, err, ps4.Compile_Error.None)
		testing.expect(t, fn_jit.jit.active)

		opts_simd := ps4.DEFAULT_COMPILE_OPTIONS
		opts_simd.enable_jit = false
		fn_simd, _ := ps4.compile(transmute([]u8)src, dom, rng, opts_simd)
		defer ps4.destroy(&fn_simd)
		testing.expect(t, !fn_simd.jit.active)

		ast, _ := ps4.parse_program(transmute([]u8)src)
		defer ps4.destroy_ast(&ast)

		pts := []f64{0.0, 1.3, 4.9, 5.0, 5.1, 7.25, 9.99, 10.0, 2.718}
		out_jit  := make([]f64, len(pts))
		out_simd := make([]f64, len(pts))
		defer { delete(out_jit); delete(out_simd) }

		testing.expect_value(t, ps4.eval_batch(&fn_jit, pts, out_jit), ps4.Eval_Error.None)
		testing.expect_value(t, ps4.eval_batch(&fn_simd, pts, out_simd), ps4.Eval_Error.None)
		for i in 0 ..< len(pts) {
			ref := [1]f64{}
			testing.expect_value(t, ps4.eval_reference(&ast, dom, rng, pts[i:i+1], ref[:]), ps4.Eval_Error.None)
			testing.expect_value(t, transmute(u64)out_jit[i], transmute(u64)ref[0])
			testing.expect_value(t, transmute(u64)out_simd[i], transmute(u64)ref[0])
		}

		// 2. Non-constant forward conditional branch spanning > 1 MiB of ARM64 machine code!
		// Must NOT truncate imm19 (uses CBNZ + imm26 B) and must execute both branches accurately.
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "{ dup 5.0 gt { ")
		for i in 0 ..< 65_000 {
			fmt.sbprintf(&b, "%.7f add ", 0.0001 + f64(i)*1e-7)
		}
		strings.write_string(&b, "} if }")
		big_src := strings.to_string(b)

		fn_big, berr := ps4.compile(transmute([]u8)big_src, dom, rng)
		defer ps4.destroy(&fn_big)
		testing.expect_value(t, berr, ps4.Compile_Error.None)
		testing.expect(t, fn_big.jit.active)
		testing.expect(t, fn_big.jit.code_len > 1_048_576)

		ast_big, _ := ps4.parse_program(transmute([]u8)big_src)
		defer ps4.destroy_ast(&ast_big)

		big_in := []f64{1.0, 8.0, 5.0, 9.5}
		big_out := make([]f64, 4)
		defer delete(big_out)
		testing.expect_value(t, ps4.eval_batch(&fn_big, big_in, big_out), ps4.Eval_Error.None)
		for i in 0 ..< 4 {
			ref := [1]f64{}
			testing.expect_value(t, ps4.eval_reference(&ast_big, dom, rng, big_in[i:i+1], ref[:]), ps4.Eval_Error.None)
			testing.expect_value(t, transmute(u64)big_out[i], transmute(u64)ref[0])
		}

		// 3. Fallback when program exceeds JIT_MAX_CODE_BYTES (> 8 MiB) or uses Dyn_* ops
		dyn_src := "{ dup 0 gt { pop 1 } { pop 2.5 } ifelse 2 idiv }"
		fn_dyn, derr := ps4.compile(transmute([]u8)dyn_src, []f64{-1, 1}, []f64{-10, 10})
		defer ps4.destroy(&fn_dyn)
		testing.expect_value(t, derr, ps4.Compile_Error.None)
		testing.expect(t, !fn_dyn.jit.active) // cleanly falls back to Tier-1
	}
}

@(private)
Bench_Worker_Ctx :: struct {
	fn:  ^ps4.Compiled_Function,
	inp: []f64,
	out: []f64,
	err: ps4.Eval_Error,
}

@(private)
bench_worker_proc :: proc(t: ^thread.Thread) {
	w := (^Bench_Worker_Ctx)(t.data)
	sc: ps4.Eval_Scratch
	defer ps4.eval_scratch_destroy(&sc)
	w.err = ps4.eval_batch(w.fn, w.inp, w.out, &sc)
}

@(private)
run_eval_multicore :: proc(fn: ^ps4.Compiled_Function, inp, out: []f64, num_threads: int, m, k: int) -> (time.Duration, ps4.Eval_Error) {
	total_samples := len(inp) / m
	workers := make([]Bench_Worker_Ctx, num_threads)
	threads := make([]^thread.Thread, num_threads)
	defer {
		delete(workers)
		delete(threads)
	}
	chunk := total_samples / num_threads
	rem := total_samples % num_threads
	off := 0
	for ti in 0 ..< num_threads {
		cnt := chunk + (ti < rem ? 1 : 0)
		workers[ti] = Bench_Worker_Ctx{
			fn  = fn,
			inp = inp[off*m : (off+cnt)*m],
			out = out[off*k : (off+cnt)*k],
		}
		off += cnt
	}
	t0 := time.tick_now()
	for ti in 0 ..< num_threads {
		threads[ti] = thread.create(bench_worker_proc)
		threads[ti].data = &workers[ti]
		thread.start(threads[ti])
	}
	for ti in 0 ..< num_threads {
		thread.join(threads[ti])
		thread.destroy(threads[ti])
	}
	dt := time.tick_since(t0)
	for w in workers {
		if w.err != .None {
			return dt, w.err
		}
	}
	return dt, .None
}

@(test)
test_benchmark_tier1_simd_vs_tier2_jit :: proc(t: ^testing.T) {
	opts_t1 := ps4.DEFAULT_COMPILE_OPTIONS; opts_t1.enable_jit = false

	// 1. Unrolled trig/poly workload (firmamento style, 250 iters)
	mb := strings.builder_make()
	defer strings.builder_destroy(&mb)
	strings.write_string(&mb, "{ 0 0 0 ")
	for iter in 0 ..< 250 {
		strings.write_string(&mb, "2 copy dup mul exch dup mul add 4 lt { 2 copy mul 2 mul 3 1 roll dup mul exch dup mul sub neg 4 index add exch 3 index add 3 -1 roll 1 add 3 1 roll } if ")
		if iter >= 10 {
			strings.write_string(&mb, "2 copy 16000 mul sin exch 16000 mul sin mul 0.85 gt { exch pop 100 exch } if ")
		}
	}
	strings.write_string(&mb, "pop pop 3 1 roll pop pop dup 250 ge { pop 0 0 0 } { sqrt 40 mul dup sin 1 add 2 div exch dup 50 add sin 1 add 2 div exch 110 add sin 1 add 2 div } ifelse }")
	msrc := strings.to_string(mb)
	mdom := []f64{-0.8, 0.4, -0.6, 0.6}
	mrng := []f64{0, 1, 0, 1, 0, 1}

	tc1_0 := time.tick_now()
	fn_t1, e1 := ps4.compile(transmute([]u8)msrc, mdom, mrng, opts_t1)
	dt_c1 := time.tick_since(tc1_0)
	defer ps4.destroy(&fn_t1)
	testing.expect_value(t, e1, ps4.Compile_Error.None)

	tc2_0 := time.tick_now()
	fn_t2, e2 := ps4.compile(transmute([]u8)msrc, mdom, mrng)
	dt_c2 := time.tick_since(tc2_0)
	defer ps4.destroy(&fn_t2)
	testing.expect_value(t, e2, ps4.Compile_Error.None)

	SAMPLES :: 128
	in_m := make([]f64, SAMPLES * 2)
	out_t1 := make([]f64, SAMPLES * 3)
	out_t2 := make([]f64, SAMPLES * 3)
	defer { delete(in_m); delete(out_t1); delete(out_t2) }
	for i in 0 ..< SAMPLES {
		in_m[2*i]     = -0.8 + 1.2 * f64(i % 16) / 15.0
		in_m[2*i + 1] = -0.6 + 1.2 * f64(i / 16) / 7.0
	}

	sc1, sc2: ps4.Eval_Scratch
	defer { ps4.eval_scratch_destroy(&sc1); ps4.eval_scratch_destroy(&sc2) }

	t0 := time.tick_now()
	testing.expect_value(t, ps4.eval_batch(&fn_t1, in_m, out_t1, &sc1), ps4.Eval_Error.None)
	dt1 := time.tick_since(t0)

	t1 := time.tick_now()
	testing.expect_value(t, ps4.eval_batch(&fn_t2, in_m, out_t2, &sc2), ps4.Eval_Error.None)
	dt2 := time.tick_since(t1)

	for i in 0 ..< SAMPLES * 3 {
		testing.expect_value(t, transmute(u64)out_t2[i], transmute(u64)out_t1[i])
	}

	// 2. Full 10k-iter Mandelbrot (oraculo style)
	ob := strings.builder_make()
	defer strings.builder_destroy(&ob)
	strings.write_string(&ob, "{ 0 0 0 ")
	for _ in 0 ..< 10_000 {
		strings.write_string(&ob, "2 copy dup mul exch dup mul add 4 lt { 2 copy mul 2 mul 3 1 roll dup mul exch dup mul sub neg 4 index add exch 3 index add 3 -1 roll 1 add 3 1 roll } if ")
	}
	strings.write_string(&ob, "pop pop 3 1 roll pop pop dup 10000 ge { pop 0 0 0 } { sqrt 40 mul dup sin 1 add 2 div exch dup 50 add sin 1 add 2 div exch 110 add sin 1 add 2 div } ifelse }")
	osrc := strings.to_string(ob)
	odom := []f64{-2.0, 1.0, -1.5, 1.5}

	toc1 := time.tick_now()
	ofn_t1, oe1 := ps4.compile(transmute([]u8)osrc, odom, mrng, opts_t1)
	odt_c1 := time.tick_since(toc1)
	defer ps4.destroy(&ofn_t1)
	testing.expect_value(t, oe1, ps4.Compile_Error.None)

	toc2 := time.tick_now()
	ofn_t2, oe2 := ps4.compile(transmute([]u8)osrc, odom, mrng)
	odt_c2 := time.tick_since(toc2)
	defer ps4.destroy(&ofn_t2)
	testing.expect_value(t, oe2, ps4.Compile_Error.None)

	OSAMPLES :: 64
	in_o := make([]f64, OSAMPLES * 2)
	oout_t1 := make([]f64, OSAMPLES * 3)
	defer { delete(in_o); delete(oout_t1) }
	for i in 0 ..< OSAMPLES {
		// Mix interior (cardioid, all 10k iters) and exterior points
		in_o[2*i]     = -0.9 + 1.4 * f64(i % 8) / 7.0
		in_o[2*i + 1] = -0.8 + 1.6 * f64(i / 8) / 7.0
	}

	to0 := time.tick_now()
	testing.expect_value(t, ps4.eval_batch(&ofn_t1, in_o, oout_t1, &sc1), ps4.Eval_Error.None)
	odt1 := time.tick_since(to0)

	OSAMPLES_BENCH :: 1024
	in_o_big := make([]f64, OSAMPLES_BENCH * 2)
	oout_t2_big := make([]f64, OSAMPLES_BENCH * 3)
	oout_mt_big := make([]f64, OSAMPLES_BENCH * 3)
	defer { delete(in_o_big); delete(oout_t2_big); delete(oout_mt_big) }
	for i in 0 ..< OSAMPLES_BENCH {
		base := i % OSAMPLES
		in_o_big[2*i]     = in_o[2*base]
		in_o_big[2*i + 1] = in_o[2*base + 1]
	}

	to1 := time.tick_now()
	testing.expect_value(t, ps4.eval_batch(&ofn_t2, in_o_big, oout_t2_big, &sc2), ps4.Eval_Error.None)
	odt2 := time.tick_since(to1)

	odt_mt, oerr_mt := run_eval_multicore(&ofn_t2, in_o_big, oout_mt_big, 8, 2, 3)
	testing.expect_value(t, oerr_mt, ps4.Eval_Error.None)

	for i in 0 ..< OSAMPLES_BENCH {
		base := i % OSAMPLES
		for c in 0 ..< 3 {
			testing.expect_value(t, transmute(u64)oout_t2_big[3*i + c], transmute(u64)oout_t1[3*base + c])
			testing.expect_value(t, transmute(u64)oout_mt_big[3*i + c], transmute(u64)oout_t1[3*base + c])
		}
	}

	// 3. Full 100k-round Integer Feistel (enigma style: half mod p, half xor/add + 4096 mod)
	eb := strings.builder_make()
	defer strings.builder_destroy(&eb)
	strings.write_string(&eb, "{ cvi exch cvi exch ")
	for r in 0 ..< 100_000 {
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

	tec1 := time.tick_now()
	efn_t1, ee1 := ps4.compile(transmute([]u8)esrc, edom, mrng, opts_t1)
	edt_c1 := time.tick_since(tec1)
	defer ps4.destroy(&efn_t1)
	testing.expect_value(t, ee1, ps4.Compile_Error.None)

	tec2 := time.tick_now()
	efn_t2, ee2 := ps4.compile(transmute([]u8)esrc, edom, mrng)
	edt_c2 := time.tick_since(tec2)
	defer ps4.destroy(&efn_t2)
	testing.expect_value(t, ee2, ps4.Compile_Error.None)

	ESAMPLES :: 64
	in_e := make([]f64, ESAMPLES * 2)
	eout_t1 := make([]f64, ESAMPLES * 3)
	defer { delete(in_e); delete(eout_t1) }
	for i in 0 ..< ESAMPLES {
		in_e[2*i] = f64((i * 37) % 1000)
		in_e[2*i + 1] = f64((i * 73) % 1000)
	}

	te0 := time.tick_now()
	testing.expect_value(t, ps4.eval_batch(&efn_t1, in_e, eout_t1, &sc1), ps4.Eval_Error.None)
	edt1 := time.tick_since(te0)

	ESAMPLES_BENCH :: 1024
	in_e_big := make([]f64, ESAMPLES_BENCH * 2)
	eout_t2_big := make([]f64, ESAMPLES_BENCH * 3)
	eout_mt_big := make([]f64, ESAMPLES_BENCH * 3)
	defer { delete(in_e_big); delete(eout_t2_big); delete(eout_mt_big) }
	for i in 0 ..< ESAMPLES_BENCH {
		base := i % ESAMPLES
		in_e_big[2*i]     = in_e[2*base]
		in_e_big[2*i + 1] = in_e[2*base + 1]
	}

	te1 := time.tick_now()
	testing.expect_value(t, ps4.eval_batch(&efn_t2, in_e_big, eout_t2_big, &sc2), ps4.Eval_Error.None)
	edt2 := time.tick_since(te1)

	edt_mt, eerr_mt := run_eval_multicore(&efn_t2, in_e_big, eout_mt_big, 8, 2, 3)
	testing.expect_value(t, eerr_mt, ps4.Eval_Error.None)

	for i in 0 ..< ESAMPLES_BENCH {
		base := i % ESAMPLES
		for c in 0 ..< 3 {
			testing.expect_value(t, transmute(u64)eout_t2_big[3*i + c], transmute(u64)eout_t1[3*base + c])
			testing.expect_value(t, transmute(u64)eout_mt_big[3*i + c], transmute(u64)eout_t1[3*base + c])
		}
	}

	scale_1m :: 1_000_000.0 / 1000.0
	fmt.printf("[BENCH] trig_poly(tokens=%d, n=%d): cT1=%.2fms cT2=%.2fms | eT1=%.3fms eT2=%.3fms (jit=%v,lanes=%d,kb=%d) | 1M_1c=%.2fs\n",
		fn_t2.ast_token_count, SAMPLES, time.duration_milliseconds(dt_c1), time.duration_milliseconds(dt_c2),
		time.duration_milliseconds(dt1), time.duration_milliseconds(dt2), fn_t2.jit.active, fn_t2.jit.vec_lanes, fn_t2.jit.code_len / 1024,
		(time.duration_milliseconds(dt2) / f64(SAMPLES)) * scale_1m)
	fmt.printf("[BENCH] oraculo_10k(tokens=%d, nT1=%d, nT2=%d): cT1=%.2fms cT2=%.2fms | eT1=%.3fms eT2=%.3fms eT2_8c=%.3fms (jit=%v,lanes=%d,kb=%d,phys=%d) | 1M_1c=%.2fs 1M_8c=%.2fs\n",
		ofn_t2.ast_token_count, OSAMPLES, OSAMPLES_BENCH, time.duration_milliseconds(odt_c1), time.duration_milliseconds(odt_c2),
		time.duration_milliseconds(odt1), time.duration_milliseconds(odt2), time.duration_milliseconds(odt_mt),
		ofn_t2.jit.active, ofn_t2.jit.vec_lanes, ofn_t2.jit.code_len / 1024, ofn_t2.num_phys_regs,
		(time.duration_milliseconds(odt2) / f64(OSAMPLES_BENCH)) * scale_1m,
		(time.duration_milliseconds(odt_mt) / f64(OSAMPLES_BENCH)) * scale_1m)
	fmt.printf("[BENCH] enigma_100k(tokens=%d, nT1=%d, nT2=%d): cT1=%.2fms cT2=%.2fms | eT1=%.3fms eT2=%.3fms eT2_8c=%.3fms (jit=%v,lanes=%d,kb=%d,phys=%d) | 1M_1c=%.2fs 1M_8c=%.2fs\n",
		efn_t2.ast_token_count, ESAMPLES, ESAMPLES_BENCH, time.duration_milliseconds(edt_c1), time.duration_milliseconds(edt_c2),
		time.duration_milliseconds(edt1), time.duration_milliseconds(edt2), time.duration_milliseconds(edt_mt),
		efn_t2.jit.active, efn_t2.jit.vec_lanes, efn_t2.jit.code_len / 1024, efn_t2.num_phys_regs,
		(time.duration_milliseconds(edt2) / f64(ESAMPLES_BENCH)) * scale_1m,
		(time.duration_milliseconds(edt_mt) / f64(ESAMPLES_BENCH)) * scale_1m)
}

@(test)
test_nested_ifelse_cvr_alias_resolution :: proc(t: ^testing.T) {
	dom := []f64{-10, 10}
	rng := []f64{-100, 100}

	// 1. 5-level nested ifelse unfolding Select/CSE one layer per iteration until
	// (x+1 == x+1) folds to true, collapsing { pop 1 } { pop false } ifelse from {.Int,.Bool} to .Int,
	// so Dyn_Cvr promotes late and aliases downstream output -> Output_Store.
	src5 := `{
		dup
		dup 0.1 gt {
			dup 0.2 gt {
				dup 0.3 gt {
					dup 0.4 gt {
						dup 0.5 gt { 1.0 add } { 1.0 add } ifelse
					} { 1.0 add } ifelse
				} { 1.0 add } ifelse
			} { 1.0 add } ifelse
		} { 1.0 add } ifelse
		exch 1.0 add eq { 1 } { false } ifelse
		cvr 7.0 add
	}`

	// 2. Direct mixed Int/Real 5-level nested ifelse -> Dyn_Cvr -> Output_Store
	src5_mix := `{
		dup 0.1 gt {
			dup 0.2 gt {
				dup 0.3 gt {
					dup 0.4 gt {
						dup 0.5 gt { pop 1 } { pop 2.5 } ifelse
					} { pop 3 } ifelse
				} { pop 4.5 } ifelse
			} { pop 5 } ifelse
		} { pop 6.5 } ifelse
		cvr
	}`

	// 3. 20-level nested ifelse exceeding the 16-iteration optimizer cap -> Dyn_Cvr -> arithmetic -> Output_Store
	b20 := strings.builder_make()
	defer strings.builder_destroy(&b20)
	strings.write_string(&b20, "{ ")
	for lvl in 0 ..< 20 {
		strings.write_string(&b20, "dup ")
		fmt.sbprintf(&b20, "%.2f", f64(lvl) * 0.4)
		strings.write_string(&b20, " gt { ")
	}
	strings.write_string(&b20, "pop 42 ")
	for lvl := 19; lvl >= 0; lvl -= 1 {
		strings.write_string(&b20, "} { pop ")
		if lvl % 2 == 0 {
			fmt.sbprintf(&b20, "%d", lvl + 1)
		} else {
			fmt.sbprintf(&b20, "%.2f", f64(lvl) + 0.25)
		}
		strings.write_string(&b20, " } ifelse ")
	}
	strings.write_string(&b20, "cvr 0.5 add }")
	src20 := strings.to_string(b20)

	cases := [3]string{src5, src5_mix, src20}
	pts := []f64{-5.0, 0.05, 0.15, 0.25, 0.35, 0.45, 0.55, 2.0, 6.5, 9.0}
	opts_simd := ps4.DEFAULT_COMPILE_OPTIONS
	opts_simd.enable_jit = false

	out_jit := make([]f64, len(pts))
	out_simd := make([]f64, len(pts))
	defer { delete(out_jit); delete(out_simd) }

	for src in cases {
		fn_jit, err_j := ps4.compile(transmute([]u8)src, dom, rng)
		defer ps4.destroy(&fn_jit)
		testing.expect_value(t, err_j, ps4.Compile_Error.None)
		when ODIN_ARCH == .arm64 && (ODIN_OS == .Darwin || ODIN_OS == .Linux) {
			testing.expect(t, fn_jit.jit.active)
		}

		fn_simd, err_s := ps4.compile(transmute([]u8)src, dom, rng, opts_simd)
		defer ps4.destroy(&fn_simd)
		testing.expect_value(t, err_s, ps4.Compile_Error.None)

		ast, perr := ps4.parse_program(transmute([]u8)src)
		defer ps4.destroy_ast(&ast)
		testing.expect_value(t, perr, ps4.Compile_Error.None)

		testing.expect_value(t, ps4.eval_batch(&fn_jit, pts, out_jit), ps4.Eval_Error.None)
		testing.expect_value(t, ps4.eval_batch(&fn_simd, pts, out_simd), ps4.Eval_Error.None)
		for i in 0 ..< len(pts) {
			ref := [1]f64{}
			testing.expect_value(t, ps4.eval_reference(&ast, dom, rng, pts[i:i+1], ref[:]), ps4.Eval_Error.None)
			testing.expect_value(t, transmute(u64)out_jit[i], transmute(u64)ref[0])
			testing.expect_value(t, transmute(u64)out_simd[i], transmute(u64)ref[0])
		}
	}
}

@(test)
test_neon_batch_edge_cases_and_traps :: proc(t: ^testing.T) {
	when ODIN_ARCH == .arm64 && (ODIN_OS == .Darwin || ODIN_OS == .Linux) {
		dom := []f64{-1000, 1000}
		rng := []f64{-100000, 100000}
		rng2 := []f64{-1e9, 1e9, -1e9, 1e9}

		// Quick diagnostic isolation of which sub-expression hits scalar fallback vs vec_lanes=4
		sub_cases := [4]string{
			"{ cvi 13 mod cvr }",
			"{ cvi -7 idiv cvr }",
			"{ cvi dup 2 bitshift exch -3 bitshift xor cvr }",
			"{ cvi 0 lt { 1.5 } { 2.5 } ifelse }",
		}
		for sc_src in sub_cases {
			sfn, serr := ps4.compile(transmute([]u8)sc_src, dom, rng)
			testing.expect_value(t, serr, ps4.Compile_Error.None)
			testing.expect(t, sfn.jit.active)
			testing.expect_value(t, sfn.jit.vec_lanes, 4)
			ps4.destroy(&sfn)
		}

		// 1. Signed negative Mod_I32 / Idiv_I32 magic, Bitshift_I32, Select(F64), non-multiple-of-8 count (11)
		src := "{ cvi dup 13 mod cvr exch dup -7 idiv exch -3 bitshift xor dup 0 lt { 1.5 } { 2.5 } ifelse exch 2 bitshift cvr add }"
		fn_jit, err_j := ps4.compile(transmute([]u8)src, dom, rng2)
		defer ps4.destroy(&fn_jit)
		testing.expect_value(t, err_j, ps4.Compile_Error.None)
		testing.expect(t, fn_jit.jit.active)
		testing.expect_value(t, fn_jit.jit.vec_lanes, 4)

		ast, _ := ps4.parse_program(transmute([]u8)src)
		defer ps4.destroy_ast(&ast)

		pts := []f64{-999.7, -409.0, -13.5, -7.0, -1.2, 0.0, 1.8, 13.0, 42.3, 128.9, 999.0}
		out_jit := make([]f64, len(pts) * 2)
		out_p0 := make([]f64, len(pts))
		out_p1 := make([]f64, len(pts))
		defer { delete(out_jit); delete(out_p0); delete(out_p1) }

		testing.expect_value(t, ps4.eval_batch(&fn_jit, pts, out_jit), ps4.Eval_Error.None)
		in_p := [][]f64{pts}
		out_p := [][]f64{out_p0, out_p1}
		testing.expect_value(t, ps4.eval_batch_planar(&fn_jit, in_p, out_p), ps4.Eval_Error.None)

		for i in 0 ..< len(pts) {
			ref := [2]f64{}
			testing.expect_value(t, ps4.eval_reference(&ast, dom, rng2, pts[i:i+1], ref[:]), ps4.Eval_Error.None)
			testing.expect_value(t, transmute(u64)out_jit[2*i], transmute(u64)ref[0])
			testing.expect_value(t, transmute(u64)out_jit[2*i + 1], transmute(u64)ref[1])
			testing.expect_value(t, transmute(u64)out_p0[i], transmute(u64)ref[0])
			testing.expect_value(t, transmute(u64)out_p1[i], transmute(u64)ref[1])
		}

		// 2. Per-lane traps (Sqrt_F64 negative domain error) on vectorized batch (chunk + odd tail = 11 samples)
		trap_src := "{ sqrt 1.0 add }"
		fn_trap, err_t := ps4.compile(transmute([]u8)trap_src, dom, rng)
		defer ps4.destroy(&fn_trap)
		testing.expect_value(t, err_t, ps4.Compile_Error.None)
		testing.expect(t, fn_trap.jit.active && fn_trap.jit.vec_lanes == 4)

		trap_pts := []f64{4.0, -1.0, 9.0, 16.0, 25.0, -0.5, 0.0, 36.0, -9.0, 49.0, 64.0}
		trap_out := make([]f64, len(trap_pts))
		trap_errs := make([]ps4.Eval_Error, len(trap_pts))
		defer { delete(trap_out); delete(trap_errs) }

		got_err := ps4.eval_batch(&fn_trap, trap_pts, trap_out, nil, trap_errs)
		testing.expect_value(t, got_err, ps4.Eval_Error.Domain_Math_Error)
		for i in 0 ..< len(trap_pts) {
			if trap_pts[i] < 0.0 {
				testing.expect_value(t, trap_errs[i], ps4.Eval_Error.Domain_Math_Error)
			} else {
				testing.expect_value(t, trap_errs[i], ps4.Eval_Error.None)
			}
		}

		// 3. Zero and min(i32) constant-divisor Mod_I32 / Idiv_I32 regression (#76):
		// Must never crash compile-time NEON/magic lowering under -integer-division-by-zero:trap.
		div0_direct := [2]string{"{ cvi 0 mod cvr }", "{ cvi 0 idiv cvr }"}
		for dsrc in div0_direct {
			dfn, derr := ps4.compile(transmute([]u8)dsrc, dom, rng)
			defer ps4.destroy(&dfn)
			testing.expect_value(t, derr, ps4.Compile_Error.Division_By_Zero)
		}

		div0_folded := [2]string{
			"{ cvi dup dup xor mod cvr }",
			"{ cvi dup dup xor idiv cvr }",
		}
		for dsrc in div0_folded {
			dfn, derr := ps4.compile(transmute([]u8)dsrc, dom, rng)
			defer ps4.destroy(&dfn)
			testing.expect_value(t, derr, ps4.Compile_Error.None)
			dout := [1]f64{}
			testing.expect_value(t, ps4.eval_scalar(&dfn, []f64{42.0}, dout[:]), ps4.Eval_Error.Division_By_Zero)
		}

		div0_cond := "{ dup 0 gt { cvi 1 1 sub mod cvr } { pop 5.0 } ifelse }"
		cfn, cerr := ps4.compile(transmute([]u8)div0_cond, dom, rng)
		defer ps4.destroy(&cfn)
		testing.expect_value(t, cerr, ps4.Compile_Error.None)
		cout := [1]f64{}
		testing.expect_value(t, ps4.eval_scalar(&cfn, []f64{-1.0}, cout[:]), ps4.Eval_Error.None)
		testing.expect_value(t, cout[0], 5.0)
		testing.expect_value(t, ps4.eval_scalar(&cfn, []f64{1.0}, cout[:]), ps4.Eval_Error.Division_By_Zero)

		min_div_cases := [2]string{
			"{ cvi -2147483647 1 sub mod cvr }",
			"{ cvi -2147483647 1 sub idiv cvr }",
		}
		min_dom := []f64{-2147483648.0, 2147483647.0}
		min_rng := []f64{-2147483648.0, 2147483647.0}
		min_pts := []f64{-2147483648.0, -42.0, 0.0, 42.0, 2147483647.0}
		min_out := make([]f64, len(min_pts))
		defer delete(min_out)
		for msrc in min_div_cases {
			mfn, merr := ps4.compile(transmute([]u8)msrc, min_dom, min_rng)
			defer ps4.destroy(&mfn)
			testing.expect_value(t, merr, ps4.Compile_Error.None)

			mast, _ := ps4.parse_program(transmute([]u8)msrc)
			defer ps4.destroy_ast(&mast)

			testing.expect_value(t, ps4.eval_batch(&mfn, min_pts, min_out), ps4.Eval_Error.None)
			for i in 0 ..< len(min_pts) {
				ref := [1]f64{}
				testing.expect_value(t, ps4.eval_reference(&mast, min_dom, min_rng, min_pts[i:i+1], ref[:]), ps4.Eval_Error.None)
				testing.expect_value(t, transmute(u64)min_out[i], transmute(u64)ref[0])
			}
		}
	}
}
