package test_raster

import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"
import gfx "../../../src/gfx"
import raster "../../../src/raster"

@(test)
test_monster_perf_helipuerto_round_dots :: proc(t: ^testing.T) {
	DOT_COUNT :: 1_000_000
	W :: 256
	H :: 256

	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)

	// Reserve upfront so test setup stays O(1) realloc
	reserve(&pb.verbs, DOT_COUNT * 2)
	reserve(&pb.points, DOT_COUNT * 2)

	// Sentinel dot at (128.5, 128.5) with radius 3.0; keep [120..137)x[120..137) clear of other dots
	raster.path_move_to(&pb, 128.5, 128.5)
	raster.path_line_to(&pb, 128.5, 128.5)

	for i in 1..<DOT_COUNT {
		// Deterministic scattered grid inside [6, 250) excluding sentinel window
		x := 6.0 + f64((i * 73) % 244)
		y := 6.0 + f64(((i / 244) * 41 + i * 17) % 244)
		if x >= 118.0 && x <= 138.0 && y >= 118.0 && y <= 138.0 {
			x = 20.5
			y = 20.5
		}
		raster.path_move_to(&pb, x, y)
		raster.path_line_to(&pb, x, y)
	}

	fb4: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb4, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb4)

	cmds := [1]raster.Render_Cmd{
		{
			kind         = .Stroke_Path,
			path         = raster.path_builder_as_path(&pb),
			ctm          = gfx.MATRIX_IDENTITY,
			stroke_style = raster.Stroke_Style{
				line_width  = 6.0,
				line_cap    = .Round,
				line_join   = .Round,
				miter_limit = 4.0,
			},
			color      = gfx.RGBA_F64{1, 0, 0, 1},
			blend_mode = .Normal,
		},
	}

	t0 := time.now()
	_, err4 := raster.render_bands_parallel(&fb4, cmds[:], raster.Band_Config{
		band_height  = 32,
		thread_count = 4,
		clear_color  = {1, 1, 1, 1},
	})
	dt_ms := time.duration_milliseconds(time.since(t0))
	testing.expect_value(t, err4, raster.Render_Error.None)

	// Center of sentinel dot (128, 128) must be solid red; (134, 128) must remain pure white
	idx_in := (128 * W + 128) * 4
	idx_out := (128 * W + 134) * 4
	testing.expect_value(t, fb4.pixels[idx_in + 0], u8(255))
	testing.expect_value(t, fb4.pixels[idx_in + 1], u8(0))
	testing.expect_value(t, fb4.pixels[idx_in + 2], u8(0))
	testing.expect_value(t, fb4.pixels[idx_out + 0], u8(255))
	testing.expect_value(t, fb4.pixels[idx_out + 1], u8(255))
	testing.expect_value(t, fb4.pixels[idx_out + 2], u8(255))

	// Check 1-thread vs 4-thread bit-identical output on 100k zero-length dots
	pb_det: raster.Path_Builder
	raster.path_builder_init(&pb_det)
	defer raster.path_builder_destroy(&pb_det)
	reserve(&pb_det.verbs, 200_000)
	reserve(&pb_det.points, 200_000)
	for i in 0..<100_000 {
		x := 4.25 + f64((i * 29) % 240)
		y := 4.75 + f64(((i / 100) * 19 + i * 7) % 240)
		raster.path_move_to(&pb_det, x, y)
		raster.path_line_to(&pb_det, x, y)
	}
	fb_s, fb_p: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_s, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb_p, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_s)
	defer raster.framebuffer_destroy(&fb_p)

	det_cmds := [1]raster.Render_Cmd{cmds[0]}
	det_cmds[0].path = raster.path_builder_as_path(&pb_det)
	_, err_s := raster.render_bands_parallel(&fb_s, det_cmds[:], raster.Band_Config{band_height = 32, thread_count = 1, clear_color = {1, 1, 1, 1}})
	_, err_p := raster.render_bands_parallel(&fb_p, det_cmds[:], raster.Band_Config{band_height = 32, thread_count = 4, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err_s, raster.Render_Error.None)
	testing.expect_value(t, err_p, raster.Render_Error.None)
	testing.expect(t, slice.equal(fb_s.pixels, fb_p.pixels))

	fmt.printf("[PERF] helipuerto (1,000,000 round dots, 256x256, 4T): %.2f ms (22M equiv: %.1f ms)\n", dt_ms, dt_ms * 22.0)
}

@(test)
test_monster_perf_cebolla_100k_clips :: proc(t: ^testing.T) {
	CLIP_COUNT :: 100_000
	RECT_LEVELS :: 1_000
	W :: 256
	H :: 256

	rects := make([]raster.Path_Builder, RECT_LEVELS)
	defer {
		for &rb in rects {
			raster.path_builder_destroy(&rb)
		}
		delete(rects)
	}
	for i in 0..<RECT_LEVELS {
		raster.path_builder_init(&rects[i])
		// Shrink smoothly from [0, 256) down to [64, 192)
		inset := 64.0 * f64(i) / f64(RECT_LEVELS - 1)
		raster.path_rect(&rects[i], inset, inset, 256.0 - 2.0 * inset, 256.0 - 2.0 * inset)
	}

	// Non-rect diamond clip containing [64, 192) inside its interior (vertices at 128 +/- 140)
	pb_diamond: raster.Path_Builder
	raster.path_builder_init(&pb_diamond)
	defer raster.path_builder_destroy(&pb_diamond)
	raster.path_move_to(&pb_diamond, 128, -12)
	raster.path_line_to(&pb_diamond, 268, 128)
	raster.path_line_to(&pb_diamond, 128, 268)
	raster.path_line_to(&pb_diamond, -12, 128)
	raster.path_close(&pb_diamond)

	pb_full: raster.Path_Builder
	raster.path_builder_init(&pb_full)
	defer raster.path_builder_destroy(&pb_full)
	raster.path_rect(&pb_full, 0, 0, W, H)

	cmds := make([]raster.Render_Cmd, CLIP_COUNT + 1)
	defer delete(cmds)

	for i in 0..<CLIP_COUNT {
		p: raster.Path
		if i == 0 || i == CLIP_COUNT - 1 || (i % 25_000) == 12_500 {
			p = raster.path_builder_as_path(&pb_diamond)
		} else {
			idx := i if i < RECT_LEVELS else (RECT_LEVELS - 1 - (i % 100))
			p = raster.path_builder_as_path(&rects[idx])
		}
		cmds[i] = raster.Render_Cmd{
			kind = .Clip_Path,
			path = p,
			rule = .Non_Zero,
			ctm  = gfx.MATRIX_IDENTITY,
		}
	}
	cmds[CLIP_COUNT] = raster.Render_Cmd{
		kind       = .Fill_Path,
		path       = raster.path_builder_as_path(&pb_full),
		rule       = .Non_Zero,
		ctm        = gfx.MATRIX_IDENTITY,
		color      = gfx.RGBA_F64{0, 0, 1, 1},
		blend_mode = .Normal,
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	t0 := time.now()
	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{
		band_height  = 64,
		thread_count = 4,
		clear_color  = {1, 1, 1, 1},
	})
	dt_ms := time.duration_milliseconds(time.since(t0))
	testing.expect_value(t, err, raster.Render_Error.None)

	// Center (128, 128) is inside [64, 192) & diamond -> blue (0, 0, 255)
	idx_in := (128 * W + 128) * 4
	testing.expect_value(t, fb.pixels[idx_in + 0], u8(0))
	testing.expect_value(t, fb.pixels[idx_in + 1], u8(0))
	testing.expect_value(t, fb.pixels[idx_in + 2], u8(255))

	// Outside [64, 192) at (10, 10) -> unclipped white (255, 255, 255)
	idx_out := (10 * W + 10) * 4
	testing.expect_value(t, fb.pixels[idx_out + 0], u8(255))
	testing.expect_value(t, fb.pixels[idx_out + 1], u8(255))
	testing.expect_value(t, fb.pixels[idx_out + 2], u8(255))

	fmt.printf("[PERF] cebolla (100,000 chained clips + fill, 256x256, 4T): %.2f ms\n", dt_ms)
}

@(test)
test_monster_perf_ovillo_dense_and_guiones_dashes :: proc(t: ^testing.T) {
	// 1. ovillo: 200,000 dense crisscrossing edges in a single 128x64 band -> AET + 16-subscanline fallback
	QUAD_COUNT :: 50_000 // 4 slanted edges each -> 200,000 non-horizontal edges
	pb_ovillo: raster.Path_Builder
	raster.path_builder_init(&pb_ovillo)
	defer raster.path_builder_destroy(&pb_ovillo)
	reserve(&pb_ovillo.verbs, QUAD_COUNT * 5)
	reserve(&pb_ovillo.points, QUAD_COUNT * 4)

	for i in 0..<QUAD_COUNT {
		ox := f64(i % 100) * 0.65
		oy := f64((i / 100) % 40) * 0.8
		x0 := 18.0 + ox
		y0 := 8.0 + oy
		raster.path_move_to(&pb_ovillo, x0, y0)
		raster.path_line_to(&pb_ovillo, x0 + 28.0, y0 + 2.0)
		raster.path_line_to(&pb_ovillo, x0 + 26.0, y0 + 22.0)
		raster.path_line_to(&pb_ovillo, x0 - 2.0, y0 + 20.0)
		raster.path_close(&pb_ovillo)
	}

	fb_ov: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_ov, 128, 64), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_ov)

	ov_cmds := [1]raster.Render_Cmd{
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_ovillo),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0, 0, 0, 1},
			blend_mode = .Normal,
		},
	}

	t0_ov := time.now()
	_, err_ov := raster.render_bands_parallel(&fb_ov, ov_cmds[:], raster.Band_Config{
		band_height  = 64,
		thread_count = 1,
		clear_color  = {1, 1, 1, 1},
	})
	dt_ov_ms := time.duration_milliseconds(time.since(t0_ov))
	testing.expect_value(t, err_ov, raster.Render_Error.None)

	// Center region (40, 32) is densely covered -> black (0,0,0); corner (2, 2) untouched -> white (255,255,255)
	idx_ov_in := (32 * 128 + 40) * 4
	idx_ov_out := (2 * 128 + 2) * 4
	testing.expect_value(t, fb_ov.pixels[idx_ov_in + 0], u8(0))
	testing.expect_value(t, fb_ov.pixels[idx_ov_out + 0], u8(255))

	// 2. guiones: subpixel dash attenuation + giant off-band dash skip (> MAX_DASH_SEGMENTS)
	pb_sub, pb_long: raster.Path_Builder
	raster.path_builder_init(&pb_sub)
	raster.path_builder_init(&pb_long)
	defer raster.path_builder_destroy(&pb_sub)
	defer raster.path_builder_destroy(&pb_long)

	for i in 0..<200 {
		y := 24.5 + f64(i % 16) * 0.25
		raster.path_move_to(&pb_sub, -5000.0, y)
		raster.path_line_to(&pb_sub, 5000.0, y)
	}
	for i in 0..<20 {
		y := 120.5 + f64(i % 4) * 0.25
		raster.path_move_to(&pb_long, -100_000.0, y)
		raster.path_line_to(&pb_long, 100_000.0, y)
	}

	fb_gu: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_gu, 256, 256), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_gu)

	sub_dash := [2]f64{0.04, 0.06} // period = 0.1 < 0.25 -> fraction = 0.4
	long_dash := [2]f64{0.2, 0.3}  // period = 0.5 >= 0.25, far exceeds MAX_DASH_SEGMENTS -> O(1) modular fallback fraction = 0.4
	gu_cmds := [2]raster.Render_Cmd{
		{
			kind         = .Stroke_Path,
			path         = raster.path_builder_as_path(&pb_sub),
			ctm          = gfx.MATRIX_IDENTITY,
			stroke_style = raster.Stroke_Style{
				line_width   = 10.0,
				line_cap     = .Butt,
				line_join    = .Miter,
				miter_limit  = 4.0,
				dash_pattern = sub_dash[:],
			},
			color      = gfx.RGBA_F64{0, 0, 0, 1},
			blend_mode = .Normal,
		},
		{
			kind         = .Stroke_Path,
			path         = raster.path_builder_as_path(&pb_long),
			ctm          = gfx.MATRIX_IDENTITY,
			stroke_style = raster.Stroke_Style{
				line_width   = 10.0,
				line_cap     = .Butt,
				line_join    = .Miter,
				miter_limit  = 4.0,
				dash_pattern = long_dash[:],
			},
			color      = gfx.RGBA_F64{0, 0, 0, 1},
			blend_mode = .Normal,
		},
	}

	// Render single-pass verification with 1 line each for exact 0.4 fractional alpha assertion
	pb_exact_sub, pb_exact_long: raster.Path_Builder
	raster.path_builder_init(&pb_exact_sub)
	raster.path_builder_init(&pb_exact_long)
	defer raster.path_builder_destroy(&pb_exact_sub)
	defer raster.path_builder_destroy(&pb_exact_long)
	raster.path_move_to(&pb_exact_sub, -5000.0, 24.5)
	raster.path_line_to(&pb_exact_sub, 5000.0, 24.5)
	raster.path_move_to(&pb_exact_long, -100_000.0, 120.5)
	raster.path_line_to(&pb_exact_long, 100_000.0, 120.5)

	exact_cmds := gu_cmds
	exact_cmds[0].path = raster.path_builder_as_path(&pb_exact_sub)
	exact_cmds[1].path = raster.path_builder_as_path(&pb_exact_long)
	_, err_exact := raster.render_bands_parallel(&fb_gu, exact_cmds[:], raster.Band_Config{band_height = 32, thread_count = 4, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err_exact, raster.Render_Error.None)

	// Black with alpha 0.4 over white -> gray ~153
	idx_sub := (24 * 256 + 128) * 4
	idx_long := (120 * 256 + 128) * 4
	testing.expect(t, abs(int(fb_gu.pixels[idx_sub + 0]) - 153) <= 2)
	testing.expect(t, abs(int(fb_gu.pixels[idx_long + 0]) - 153) <= 2)

	// Verify qsort (25..2047 crossings in 1 pixel) and radix (>= 2048 crossings in 1 pixel) under Even-Odd
	pb_qsort, pb_radix: raster.Path_Builder
	raster.path_builder_init(&pb_qsort)
	raster.path_builder_init(&pb_radix)
	defer raster.path_builder_destroy(&pb_qsort)
	defer raster.path_builder_destroy(&pb_radix)
	for _ in 0..<101 {
		raster.path_rect(&pb_qsort, 5.1, 1.0, 0.3, 6.0)
	}
	for _ in 0..<1_100 {
		raster.path_rect(&pb_radix, 5.1, 1.0, 0.25, 6.0)
	}
	raster.path_rect(&pb_radix, 5.5, 1.0, 0.3, 6.0)

	eo_scratch: raster.Scanline_Scratch
	raster.scanline_scratch_init(&eo_scratch, 16)
	defer raster.scanline_scratch_destroy(&eo_scratch)
	eo_edges := make([dynamic]raster.Band_Edge, 0, 2400)
	defer delete(eo_edges)
	eo_cov := make([]f32, 16 * 8)
	defer delete(eo_cov)

	raster.flatten_path_to_band_edges(&eo_edges, raster.path_builder_as_path(&pb_qsort), gfx.MATRIX_IDENTITY, 0, 0, 16, 8)
	raster.rasterize_band_edges(eo_edges[:], .Even_Odd, 16, 8, &eo_scratch, eo_cov)
	testing.expect(t, abs(eo_cov[3 * 16 + 5] - 0.3) < 1e-3)

	clear(&eo_edges)
	raster.flatten_path_to_band_edges(&eo_edges, raster.path_builder_as_path(&pb_radix), gfx.MATRIX_IDENTITY, 0, 0, 16, 8)
	raster.rasterize_band_edges(eo_edges[:], .Even_Odd, 16, 8, &eo_scratch, eo_cov)
	testing.expect(t, abs(eo_cov[3 * 16 + 5] - 0.3) < 1e-3)

	t0_gu := time.now()
	_, err_gu := raster.render_bands_parallel(&fb_gu, gu_cmds[:], raster.Band_Config{band_height = 32, thread_count = 4, clear_color = {1, 1, 1, 1}})
	dt_gu_ms := time.duration_milliseconds(time.since(t0_gu))
	testing.expect_value(t, err_gu, raster.Render_Error.None)

	fmt.printf("[PERF] ovillo (200k dense edges, 128x64, 1T): %.2f ms (1M equiv: %.1f ms)\n", dt_ov_ms, dt_ov_ms * 5.0)
	fmt.printf("[PERF] guiones (220 long subpixel/100k-px dashed strokes, 256x256, 4T): %.2f ms\n", dt_gu_ms)
}

@(test)
test_monster_perf_pergamino_pool_reuse :: proc(t: ^testing.T) {
	FRAMES :: 60
	W :: 512
	H :: 512

	pb_clip, pb_bg, pb_curve, pb_dots: raster.Path_Builder
	raster.path_builder_init(&pb_clip)
	raster.path_builder_init(&pb_bg)
	raster.path_builder_init(&pb_curve)
	raster.path_builder_init(&pb_dots)
	defer raster.path_builder_destroy(&pb_clip)
	defer raster.path_builder_destroy(&pb_bg)
	defer raster.path_builder_destroy(&pb_curve)
	defer raster.path_builder_destroy(&pb_dots)

	raster.path_rect(&pb_clip, 16, 16, 480, 480)
	raster.path_rect(&pb_bg, 0, 0, 512, 512)
	raster.path_move_to(&pb_curve, 32, 64)
	for i in 0..<24 {
		y := 64.0 + f64(i) * 16.0
		raster.path_cubic_to(&pb_curve, 160, y + 40, 352, y - 40, 480, y + 12)
	}
	for i in 0..<500 {
		x := 30.0 + f64((i * 37) % 450)
		y := 30.0 + f64((i * 53) % 450)
		raster.path_move_to(&pb_dots, x, y)
		raster.path_line_to(&pb_dots, x, y)
	}

	cmds := [6]raster.Render_Cmd{
		{
			kind = .Save_State,
		},
		{
			kind = .Clip_Path,
			path = raster.path_builder_as_path(&pb_clip),
			rule = .Non_Zero,
			ctm  = gfx.MATRIX_IDENTITY,
		},
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_bg),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0.92, 0.94, 0.98, 1.0},
			blend_mode = .Normal,
		},
		{
			kind         = .Stroke_Path,
			path         = raster.path_builder_as_path(&pb_curve),
			ctm          = gfx.MATRIX_IDENTITY,
			stroke_style = raster.Stroke_Style{line_width = 3.0, line_cap = .Round, line_join = .Round, miter_limit = 4.0},
			color        = gfx.RGBA_F64{0.1, 0.3, 0.7, 0.8},
			blend_mode   = .Multiply,
		},
		{
			kind         = .Stroke_Path,
			path         = raster.path_builder_as_path(&pb_dots),
			ctm          = gfx.MATRIX_IDENTITY,
			stroke_style = raster.Stroke_Style{line_width = 4.0, line_cap = .Round, line_join = .Round, miter_limit = 4.0},
			color        = gfx.RGBA_F64{0.8, 0.2, 0.1, 1.0},
			blend_mode   = .Normal,
		},
		{
			kind = .Restore_State,
		},
	}

	fb_ref, fb_pool: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_ref, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb_pool, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_ref)
	defer raster.framebuffer_destroy(&fb_pool)

	_, err_ref := raster.render_bands_parallel(&fb_ref, cmds[:], raster.Band_Config{
		band_height  = 32,
		thread_count = 1,
		clear_color  = {1, 1, 1, 1},
	})
	testing.expect_value(t, err_ref, raster.Render_Error.None)

	t0 := time.now()
	for _ in 0..<FRAMES {
		_, err_p := raster.render_bands_parallel(&fb_pool, cmds[:], raster.Band_Config{
			band_height  = 32,
			thread_count = 8,
			clear_color  = {1, 1, 1, 1},
		})
		testing.expect_value(t, err_p, raster.Render_Error.None)
		testing.expect(t, slice.equal(fb_ref.pixels, fb_pool.pixels))
	}
	dt_ms := time.duration_milliseconds(time.since(t0))

	fmt.printf("[PERF] pergamino (%d frames, 512x512, 8T persistent pool): %.2f ms total (%.3f ms/frame)\n", FRAMES, dt_ms, dt_ms / f64(FRAMES))
}
