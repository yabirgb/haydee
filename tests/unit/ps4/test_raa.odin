package tests_ps4

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import ps4 "../../../src/ps4"

@(private)
expect_grid_bit_exact :: proc(t: ^testing.T, fn: ^ps4.Compiled_Function, box: ps4.RAA_Affine_Box, width, height: int, num_threads: int) {
	total := width * height
	m := fn.num_inputs
	k := fn.num_outputs

	ref_in := make([]f64, total * m)
	ref_out := make([]f64, total * k)
	raa_out := make([]f64, total * k)
	defer {
		delete(ref_in)
		delete(ref_out)
		delete(raa_out)
	}

	for py in 0 ..< height {
		fy := f64(py)
		for px in 0 ..< width {
			fx := f64(px)
			idx := py * width + px
			ref_in[idx*m + 0] = box.x0 + fx * box.dx_x + fy * box.dy_x
			ref_in[idx*m + 1] = box.y0 + fx * box.dx_y + fy * box.dy_y
		}
	}

	sc_ref, sc_raa: ps4.Eval_Scratch
	defer {
		ps4.eval_scratch_destroy(&sc_ref)
		ps4.eval_scratch_destroy(&sc_raa)
	}

	stats: ps4.RAA_Stats
	r_err := ps4.eval_batch(fn, ref_in, ref_out, &sc_ref)
	g_err := ps4.eval_grid_raa(fn, box, width, height, raa_out, &sc_raa, nil, &stats, num_threads)
	testing.expect_value(t, g_err, r_err)
	if r_err == .None {
		for i in 0 ..< total * k {
			testing.expect_value(t, transmute(u64)raa_out[i], transmute(u64)ref_out[i])
		}
	}
}

@(test)
test_raa_unit_and_traps :: proc(t: ^testing.T) {
	dom := []f64{-2.0, 2.0, -2.0, 2.0}
	rng := []f64{-1e9, 1e9, -1e9, 1e9, -1e9, 1e9}
	rng1 := []f64{-1e9, 1e9}

	// 1. Constant-branch regions collapse efficiently across non-aligned dimensions (37x35)
	{
		// Step shader: 3 disjoint constant zones + 1 curved transition zone
		src := "{ dup mul exch dup mul add dup 0.25 lt { pop 0 0 0 } { 4.0 gt { 1 1 1 } { 0.5 0.25 0.75 } ifelse } ifelse }"
		fn, err := ps4.compile(transmute([]u8)src, dom, rng)
		defer ps4.destroy(&fn)
		testing.expect_value(t, err, ps4.Compile_Error.None)
		testing.expect(t, ps4.raa_is_prunable(&fn))

		box := ps4.make_raa_domain_box(dom, 37, 35)
		expect_grid_bit_exact(t, &fn, box, 37, 35, 1)
		expect_grid_bit_exact(t, &fn, box, 37, 35, 4)

		// On a larger 64x64 grid, verify substantial tile collapsing actually occurred
		box64 := ps4.make_raa_domain_box(dom, 64, 64)
		out64 := make([]f64, 64 * 64 * 3)
		ref64 := make([]f64, 64 * 64 * 3)
		in64 := make([]f64, 64 * 64 * 2)
		defer { delete(out64); delete(ref64); delete(in64) }
		for py in 0 ..< 64 {
			for px in 0 ..< 64 {
				idx := py * 64 + px
				in64[2*idx] = box64.x0 + f64(px)*box64.dx_x
				in64[2*idx + 1] = box64.y0 + f64(py)*box64.dy_y
			}
		}
		stats: ps4.RAA_Stats
		testing.expect_value(t, ps4.eval_grid_raa(&fn, box64, 64, 64, out64, nil, nil, &stats, 2), ps4.Eval_Error.None)
		testing.expect_value(t, ps4.eval_batch(&fn, in64, ref64), ps4.Eval_Error.None)
		for i in 0 ..< 64 * 64 * 3 {
			testing.expect_value(t, transmute(u64)out64[i], transmute(u64)ref64[i])
		}
		testing.expect(t, !stats.skipped_raa)
		testing.expect(t, stats.collapsed_pixels > 2000)
	}

	// 2. Partial traps (division by zero & negative sqrt on x < 0 only):
	// RAA must never collapse straddling or trapping tiles, preserving per-pixel lane_errors bit-identically.
	{
		trap_src := "{ pop dup 0.0 ge { 0.5 add sqrt } { 0.0 div } ifelse }"
		fn, err := ps4.compile(transmute([]u8)trap_src, dom, rng1)
		defer ps4.destroy(&fn)
		testing.expect_value(t, err, ps4.Compile_Error.None)

		W :: 36
		H :: 36
		box := ps4.make_raa_domain_box(dom, W, H)
		total := W * H
		in_g := make([]f64, total * 2)
		out_ref := make([]f64, total)
		out_raa := make([]f64, total)
		errs_ref := make([]ps4.Eval_Error, total)
		errs_raa := make([]ps4.Eval_Error, total)
		defer { delete(in_g); delete(out_ref); delete(out_raa); delete(errs_ref); delete(errs_raa) }

		for py in 0 ..< H {
			for px in 0 ..< W {
				idx := py * W + px
				in_g[2*idx] = box.x0 + f64(px)*box.dx_x
				in_g[2*idx + 1] = box.y0 + f64(py)*box.dy_y
			}
		}

		e_ref := ps4.eval_batch(&fn, in_g, out_ref, nil, errs_ref)
		stats: ps4.RAA_Stats
		e_raa := ps4.eval_grid_raa(&fn, box, W, H, out_raa, nil, errs_raa, &stats, 4)
		testing.expect_value(t, e_raa, e_ref)
		testing.expect(t, e_raa != .None)
		for i in 0 ..< total {
			testing.expect_value(t, errs_raa[i], errs_ref[i])
			if errs_ref[i] == .None {
				testing.expect_value(t, transmute(u64)out_raa[i], transmute(u64)out_ref[i])
			}
		}
		// Ensure early-stop mode (lane_errors == nil) also returns the non-.None error cleanly
		testing.expect(t, ps4.eval_grid_raa(&fn, box, W, H, out_raa, nil, nil, nil, 1) != .None)
	}

	// 3. -0.0 vs +0.0 sign ambiguity guard (`0.0 * x` across x spanning [-2, 2]) + linear cancellation (`(x + y) - x - y`)
	{
		z_src := "{ pop 0.0 mul }"
		fn_z, err_z := ps4.compile(transmute([]u8)z_src, dom, rng1)
		defer ps4.destroy(&fn_z)
		testing.expect_value(t, err_z, ps4.Compile_Error.None)
		expect_grid_bit_exact(t, &fn_z, ps4.make_raa_domain_box(dom, 32, 32), 32, 32, 1)

		cancel_src := "{ 2 copy add exch sub exch sub 5.0 add }"
		fn_c, err_c := ps4.compile(transmute([]u8)cancel_src, dom, rng1)
		defer ps4.destroy(&fn_c)
		testing.expect_value(t, err_c, ps4.Compile_Error.None)
		expect_grid_bit_exact(t, &fn_c, ps4.make_raa_domain_box(dom, 32, 32), 32, 32, 2)
	}

	// 4. Rotated affine RAA box + Sin/Cos/Atan/Exp/Ln/Log/Floor/Ceil/Round/Cvi
	{
		trans_src := "{ " +
			"2 copy dup mul exch dup mul add 1.0 add dup ln exch log add " +
			"3 1 roll " +
			"2 copy 45.0 mul sin exch 45.0 mul cos mul 0.5 gt { 1.0 } { 0.0 } ifelse " +
			"4 -1 roll add 1.1 add 2.0 exp " +
			"3 1 roll " +
			"10.0 add exch 10.0 add exch atan 360.0 div " +
			"}"
		rng2 := []f64{-1e9, 1e9, -1e9, 1e9}
		fn_t, err_t := ps4.compile(transmute([]u8)trans_src, dom, rng2)
		defer ps4.destroy(&fn_t)
		testing.expect_value(t, err_t, ps4.Compile_Error.None)

		// Skewed & rotated affine box matching PDF Shading /Matrix transforms
		rot_box := ps4.RAA_Affine_Box{
			x0   = -1.5,
			y0   = 1.2,
			dx_x = 0.03,
			dx_y = -0.025,
			dy_x = 0.025,
			dy_y = 0.03,
		}
		expect_grid_bit_exact(t, &fn_t, rot_box, 41, 39, 1)
		expect_grid_bit_exact(t, &fn_t, rot_box, 41, 39, 4)
	}

	// 5. Chaotic integer cvi + mod + xor without branches is automatically bypassed by raa_is_prunable
	{
		chaotic := "{ cvi exch cvi exch " +
			"dup dup mul 17 add 3 -1 roll add 4093 mod " +
			"dup dup mul 29 add 3 -1 roll xor 4096 mod " +
			"dup dup mul 53 add 3 -1 roll add 4093 mod " +
			"dup dup mul 71 add 3 -1 roll xor 4096 mod " +
			"dup dup mul 97 add 3 -1 roll add 4093 mod " +
			"dup dup mul 113 add 3 -1 roll xor 4096 mod " +
			"dup dup mul 131 add 3 -1 roll add 4093 mod " +
			"dup dup mul 157 add 3 -1 roll xor 4096 mod " +
			"exch 4095 div exch 4095 div 0.5 }"
		cdom := []f64{0, 1000, 0, 1000}
		crng := []f64{0, 1, 0, 1, 0, 1}
		fn_k, err_k := ps4.compile(transmute([]u8)chaotic, cdom, crng)
		defer ps4.destroy(&fn_k)
		testing.expect_value(t, err_k, ps4.Compile_Error.None)
		testing.expect(t, !ps4.raa_is_prunable(&fn_k))

		box := ps4.make_raa_domain_box(cdom, 35, 33)
		out_k := make([]f64, 35 * 33 * 3)
		defer delete(out_k)
		stats_k: ps4.RAA_Stats
		testing.expect_value(t, ps4.eval_grid_raa(&fn_k, box, 35, 33, out_k, nil, nil, &stats_k, 2), ps4.Eval_Error.None)
		testing.expect(t, stats_k.skipped_raa)
		expect_grid_bit_exact(t, &fn_k, box, 35, 33, 2)
	}
}

@(test)
test_raa_real_singularidad_parity_and_bench :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		path: string,
	}
	cases := []Case{
		{"oraculo", "/tmp/pdf-arena/out/singularidad_oraculo.pdf"},
		{"firmamento", "/tmp/pdf-arena/out/singularidad_firmamento.pdf"},
		{"enigma", "/tmp/pdf-arena/out/singularidad_enigma.pdf"},
	}

	found_any := false
	for c in cases {
		if !os.exists(c.path) {
			continue
		}
		found_any = true

		streams := collect_page0_ps4_streams(t, c.path)
		defer {
			for s in streams {
				delete(s.source)
				delete(s.domain)
				delete(s.rng)
			}
			delete(streams)
		}
		testing.expect(t, len(streams) > 0)

		for s, s_idx in streams {
			fn, err := ps4.compile(s.source, s.domain, s.rng)
			defer ps4.destroy(&fn)
			testing.expect_value(t, err, ps4.Compile_Error.None)

			ast, aerr := ps4.parse_program(s.source)
			defer ps4.destroy_ast(&ast)
			testing.expect_value(t, aerr, ps4.Compile_Error.None)

			// 1. Strict 100% bit-for-bit parity over BOTH:
			//    (a) a coarse 48x48 full-domain grid, AND
			//    (b) a 96x96 high-resolution sub-window at exact 1000x1000 pixel pitch around the center
			//        (verifying every 1-2 px interior star in firmamento#0 & boundary detail in oraculo#0).
			full_step_box := ps4.make_raa_domain_box(s.domain, 1000, 1000)
			crop_w :: 96
			crop_h :: 96
			crop_off_x :: 452
			crop_off_y :: 452
			crop_box := ps4.RAA_Affine_Box{
				x0   = full_step_box.x0 + f64(crop_off_x) * full_step_box.dx_x,
				y0   = full_step_box.y0 + f64(crop_off_y) * full_step_box.dy_y,
				dx_x = full_step_box.dx_x,
				dx_y = 0.0,
				dy_x = 0.0,
				dy_y = full_step_box.dy_y,
			}
			expect_grid_bit_exact(t, &fn, ps4.make_raa_domain_box(s.domain, 48, 48), 48, 48, 4)
			expect_grid_bit_exact(t, &fn, crop_box, crop_w, crop_h, 8)

			// 2. Real 1000x1000 pixel-pitch benchmark:
			//    With -define:RAA_FULL_1M=true runs all 1,000,000 pixels (1000x1000).
			//    Default runs 4 representative 32-row strips across the 1000x1000 frame (1000x128 = 128,000 px)
			//    so ASan stays fast while still verifying exact 1000x1000 tile pruning & projected 1M time.
			RAA_FULL_1M :: #config(RAA_FULL_1M, false)
			k := fn.num_outputs
			when RAA_FULL_1M {
				W :: 1000
				H :: 1000
				out_bench := make([]f64, W * H * k)
				defer delete(out_bench)

				stats: ps4.RAA_Stats
				t0 := time.tick_now()
				g_err := ps4.eval_grid_raa(&fn, full_step_box, W, H, out_bench, nil, nil, &stats, 8)
				dt := time.tick_since(t0)
				testing.expect_value(t, g_err, ps4.Eval_Error.None)

				ref_in: [2]f64
				ref_out := make([]f64, k)
				defer delete(ref_out)
				for i in 0 ..< 100 {
					px := (i * 97 + 13) % W
					py := (i * 193 + 29) % H
					ref_in[0] = full_step_box.x0 + f64(px) * full_step_box.dx_x
					ref_in[1] = full_step_box.y0 + f64(py) * full_step_box.dy_y
					testing.expect_value(t, ps4.eval_reference(&ast, s.domain, s.rng, ref_in[:], ref_out), ps4.Eval_Error.None)
					base := (py * W + px) * k
					for ch in 0 ..< k {
						testing.expect_value(t, transmute(u64)out_bench[base + ch], transmute(u64)ref_out[ch])
					}
				}

				pct_collapsed := 100.0 * f64(stats.collapsed_pixels) / f64(max(stats.total_pixels, 1))
				fmt.printf("[RAA-1M] %s#%d: total_1M_8c=%.3fs | collapsed=%d/%d (%.1f%%, tiles=%d), leaves=%d (%d px), skips=%d, bails=%d, skipped=%v\n",
					c.name, s_idx, time.duration_seconds(dt),
					stats.collapsed_pixels, stats.total_pixels, pct_collapsed,
					stats.collapsed_tiles, stats.leaf_tiles, stats.evaluated_pixels,
					stats.guard_skips, stats.bailouts, stats.skipped_raa)
			} else when .Address in ODIN_SANITIZER_FLAGS {
				W :: 128
				STRIP_H :: 32
				sbox := ps4.RAA_Affine_Box{
					x0   = full_step_box.x0 + 436.0 * full_step_box.dx_x,
					y0   = full_step_box.y0 + 480.0 * full_step_box.dy_y,
					dx_x = full_step_box.dx_x,
					dy_y = full_step_box.dy_y,
				}
				out_strip := make([]f64, W * STRIP_H * k)
				defer delete(out_strip)

				st_s: ps4.RAA_Stats
				t0 := time.tick_now()
				g_err := ps4.eval_grid_raa(&fn, sbox, W, STRIP_H, out_strip, nil, nil, &st_s, 8)
				dt := time.tick_since(t0)
				testing.expect_value(t, g_err, ps4.Eval_Error.None)

				ref_in: [2]f64
				ref_out := make([]f64, k)
				defer delete(ref_out)
				for i in 0 ..< 16 {
					px := (i * 19 + 5) % W
					py := (i * 11 + 3) % STRIP_H
					ref_in[0] = sbox.x0 + f64(px) * sbox.dx_x
					ref_in[1] = sbox.y0 + f64(py) * sbox.dy_y
					testing.expect_value(t, ps4.eval_reference(&ast, s.domain, s.rng, ref_in[:], ref_out), ps4.Eval_Error.None)
					base := (py * W + px) * k
					for ch in 0 ..< k {
						testing.expect_value(t, transmute(u64)out_strip[base + ch], transmute(u64)ref_out[ch])
					}
				}

				pct_collapsed := 100.0 * f64(st_s.collapsed_pixels) / f64(max(st_s.total_pixels, 1))
				fmt.printf("[RAA-ASAN-STRIP] %s#%d: dt_4k=%.3fs | collapsed=%d/%d (%.1f%%, tiles=%d), leaves=%d (%d px), skips=%d, bails=%d, skipped=%v\n",
					c.name, s_idx, time.duration_seconds(dt),
					st_s.collapsed_pixels, st_s.total_pixels, pct_collapsed,
					st_s.collapsed_tiles, st_s.leaf_tiles, st_s.evaluated_pixels,
					st_s.guard_skips, st_s.bailouts, st_s.skipped_raa)
			} else {
				W :: 1000
				STRIP_H :: 32
				strip_y0s := [4]int{64, 320, 480, 768}
				out_strip := make([]f64, W * STRIP_H * k)
				defer delete(out_strip)

				tot_stats: ps4.RAA_Stats
				tot_dt: time.Duration
				ref_in: [2]f64
				ref_out := make([]f64, k)
				defer delete(ref_out)

				for sy0 in strip_y0s {
					sbox := ps4.RAA_Affine_Box{
						x0   = full_step_box.x0,
						y0   = full_step_box.y0 + f64(sy0) * full_step_box.dy_y,
						dx_x = full_step_box.dx_x,
						dy_y = full_step_box.dy_y,
					}
					st_s: ps4.RAA_Stats
					t0 := time.tick_now()
					g_err := ps4.eval_grid_raa(&fn, sbox, W, STRIP_H, out_strip, nil, nil, &st_s, 8)
					tot_dt += time.tick_since(t0)
					testing.expect_value(t, g_err, ps4.Eval_Error.None)

					tot_stats.total_pixels += st_s.total_pixels
					tot_stats.collapsed_tiles += st_s.collapsed_tiles
					tot_stats.collapsed_pixels += st_s.collapsed_pixels
					tot_stats.leaf_tiles += st_s.leaf_tiles
					tot_stats.evaluated_pixels += st_s.evaluated_pixels
					tot_stats.guard_skips += st_s.guard_skips
					tot_stats.bailouts += st_s.bailouts
					tot_stats.skipped_raa = tot_stats.skipped_raa || st_s.skipped_raa

					for i in 0 ..< 16 {
						px := (i * 67 + 13) % W
						py := (i * 11 + 5) % STRIP_H
						ref_in[0] = sbox.x0 + f64(px) * sbox.dx_x
						ref_in[1] = sbox.y0 + f64(py) * sbox.dy_y
						testing.expect_value(t, ps4.eval_reference(&ast, s.domain, s.rng, ref_in[:], ref_out), ps4.Eval_Error.None)
						base := (py * W + px) * k
						for ch in 0 ..< k {
							testing.expect_value(t, transmute(u64)out_strip[base + ch], transmute(u64)ref_out[ch])
						}
					}
				}

				pct_collapsed := 100.0 * f64(tot_stats.collapsed_pixels) / f64(max(tot_stats.total_pixels, 1))
				proj_1m := time.duration_seconds(tot_dt) * (1_000_000.0 / f64(max(tot_stats.total_pixels, 1)))
				fmt.printf("[RAA-STRIPS] %s#%d: dt_128k=%.3fs proj_1M_8c=%.2fs | collapsed=%d/%d (%.1f%%, tiles=%d), leaves=%d (%d px), skips=%d, bails=%d, skipped=%v\n",
					c.name, s_idx, time.duration_seconds(tot_dt), proj_1m,
					tot_stats.collapsed_pixels, tot_stats.total_pixels, pct_collapsed,
					tot_stats.collapsed_tiles, tot_stats.leaf_tiles, tot_stats.evaluated_pixels,
					tot_stats.guard_skips, tot_stats.bailouts, tot_stats.skipped_raa)
			}
		}
	}

	if !found_any {
		fmt.println("[RAA-1M] skipped: no /tmp/pdf-arena/out/singularidad_{oraculo,firmamento,enigma}.pdf present")
	}
}

@(test)
test_ps4_larga_involution_parity_and_speed :: proc(t: ^testing.T) {
	dom := []f64{0.0, 1.0}
	rng := []f64{0.0, 1.0}
	unclamped_dom := []f64{-1e11, 1e11}
	unclamped_rng := []f64{-1e12, 1e12}

	for repeat_cnt in ([2]int{40_001, 40_000}) {
		rep := strings.repeat("1 exch sub ", repeat_cnt)
		defer delete(rep)
		src := fmt.aprintf("{{ %s}}", rep)
		defer delete(src)

		t0 := time.tick_now()
		fn, err := ps4.compile(transmute([]u8)src, dom, rng)
		compile_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expect_value(t, err, ps4.Compile_Error.None)
		defer ps4.destroy(&fn)

		ast, aerr := ps4.parse_program(transmute([]u8)src)
		testing.expect_value(t, aerr, ps4.Compile_Error.None)
		defer ps4.destroy_ast(&ast)

		// Compare 1024 samples (including -0.0, 0.0, 1.0, sub-ulp near 0.5) bit-for-bit against AST reference
		N :: 1024
		inp := make([]f64, N)
		out_b := make([]f64, N)
		out_r: [1]f64
		defer { delete(inp); delete(out_b) }

		inp[0] = 0.0
		inp[1] = math_neg_zero()
		inp[2] = 1.0
		inp[3] = 0.5 + 1.1102230246251565e-16
		inp[4] = 1e-12
		for i in 5 ..< N {
			inp[i] = f64(i) / f64(N - 1)
		}

		sc: ps4.Eval_Scratch
		defer ps4.eval_scratch_destroy(&sc)
		t1 := time.tick_now()
		testing.expect_value(t, ps4.eval_batch(&fn, inp, out_b, &sc), ps4.Eval_Error.None)
		eval_ms := time.duration_milliseconds(time.tick_since(t1))

		for i in 0 ..< N {
			testing.expect_value(t, ps4.eval_reference(&ast, dom, rng, inp[i:i + 1], out_r[:]), ps4.Eval_Error.None)
			testing.expect_value(t, transmute(u64)out_b[i], transmute(u64)out_r[0])
		}
		fmt.printf("[PS4_LARGA n=%d] compile=%.2fms eval_1k=%.3fms opt_instrs=%d\n", repeat_cnt, compile_ms, eval_ms, fn.opt_instr_count)
	}

	// Verify bounded large-negative/positive IEEE-754 corner inputs up to +/-1e11 match reference bit-for-bit too
	src_small := fmt.aprintf("{{ %s}}", strings.repeat("1 exch sub ", 11, context.temp_allocator))
	defer delete(src_small)
	fn_u, uerr := ps4.compile(transmute([]u8)src_small, unclamped_dom, unclamped_rng)
	testing.expect_value(t, uerr, ps4.Compile_Error.None)
	defer ps4.destroy(&fn_u)
	ast_u, uaerr := ps4.parse_program(transmute([]u8)src_small)
	testing.expect_value(t, uaerr, ps4.Compile_Error.None)
	defer ps4.destroy_ast(&ast_u)

	edge_vals := [?]f64{-1e11, -3.5, -1.0, -0.5, -1e-16, 0.0, 1e-16, 0.25 + 1e-16, 0.5, 1.0, 2.5, 1e11}
	out_eu := make([]f64, len(edge_vals))
	defer delete(out_eu)
	testing.expect_value(t, ps4.eval_batch(&fn_u, edge_vals[:], out_eu), ps4.Eval_Error.None)
	out_ur: [1]f64
	for i in 0 ..< len(edge_vals) {
		testing.expect_value(t, ps4.eval_reference(&ast_u, unclamped_dom, unclamped_rng, edge_vals[i:i + 1], out_ur[:]), ps4.Eval_Error.None)
		testing.expect_value(t, transmute(u64)out_eu[i], transmute(u64)out_ur[0])
	}
}

@(private)
math_neg_zero :: proc "contextless" () -> f64 {
	z := u64(0x8000_0000_0000_0000)
	return transmute(f64)z
}
