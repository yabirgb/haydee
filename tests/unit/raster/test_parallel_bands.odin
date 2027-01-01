package test_raster

import "core:slice"
import "core:testing"
import gfx "../../../src/gfx"
import raster "../../../src/raster"

@(test)
test_parallel_bands_deterministic_equivalence :: proc(t: ^testing.T) {
	W :: 128
	H :: 160

	pb_bg, pb_curve, pb_stroke, pb_clip: raster.Path_Builder
	raster.path_builder_init(&pb_bg)
	raster.path_builder_init(&pb_curve)
	raster.path_builder_init(&pb_stroke)
	raster.path_builder_init(&pb_clip)
	defer raster.path_builder_destroy(&pb_bg)
	defer raster.path_builder_destroy(&pb_curve)
	defer raster.path_builder_destroy(&pb_stroke)
	defer raster.path_builder_destroy(&pb_clip)

	raster.path_rect(&pb_bg, 10, 10, 108, 140)

	// Cubic Bezier blob crossing multiple bands
	raster.path_move_to(&pb_curve, 20, 30)
	raster.path_cubic_to(&pb_curve, 110, 15, 115, 130, 30, 135)
	raster.path_cubic_to(&pb_curve, 5, 110, 10, 45, 20, 30)
	raster.path_close(&pb_curve)

	// Dashed polyline stroke crossing bands + zero-length round dot
	raster.path_move_to(&pb_stroke, 15, 20)
	raster.path_line_to(&pb_stroke, 110, 80)
	raster.path_line_to(&pb_stroke, 25, 145)
	raster.path_move_to(&pb_stroke, 64, 80)
	raster.path_line_to(&pb_stroke, 64, 80)

	raster.path_rect(&pb_clip, 18, 18, 92, 124)

	cmds := []raster.Render_Cmd{
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_bg),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0.9, 0.85, 0.8, 1.0},
			blend_mode = .Normal,
		},
		{kind = .Save_State},
		{
			kind = .Clip_Path,
			path = raster.path_builder_as_path(&pb_clip),
			rule = .Non_Zero,
			ctm  = gfx.MATRIX_IDENTITY,
		},
		{
			kind        = .Begin_Group,
			isolated    = false,
			knockout    = false,
			group_alpha = 0.8,
			blend_mode  = .Normal,
		},
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_curve),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0.2, 0.5, 0.9, 0.7},
			blend_mode = .Multiply,
		},
		{
			kind         = .Stroke_Path,
			path         = raster.path_builder_as_path(&pb_stroke),
			stroke_style = raster.Stroke_Style{
				line_width   = 5.0,
				line_cap     = .Round,
				line_join    = .Round,
				miter_limit  = 10.0,
				dash_pattern = []f64{8.0, 4.0},
				dash_phase   = 2.0,
			},
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0.85, 0.2, 0.25, 0.9},
			blend_mode = .Screen,
		},
		{kind = .End_Group},
		{kind = .Restore_State},
	}

	fb1, fb4, fb8: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb1, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb4, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb8, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb1)
	defer raster.framebuffer_destroy(&fb4)
	defer raster.framebuffer_destroy(&fb8)

	clear_col := gfx.RGBA_F64{1, 1, 1, 1}
	st1, err1 := raster.render_bands_parallel(&fb1, cmds, raster.Band_Config{band_height = 16, thread_count = 1, clear_color = clear_col})
	st4, err4 := raster.render_bands_parallel(&fb4, cmds, raster.Band_Config{band_height = 16, thread_count = 4, clear_color = clear_col})
	st8, err8 := raster.render_bands_parallel(&fb8, cmds, raster.Band_Config{band_height = 16, thread_count = 8, clear_color = clear_col})

	testing.expect_value(t, err1, raster.Render_Error.None)
	testing.expect_value(t, err4, raster.Render_Error.None)
	testing.expect_value(t, err8, raster.Render_Error.None)
	testing.expect_value(t, st1.bands_rendered, 10)
	testing.expect_value(t, st4.bands_rendered, 10)
	testing.expect_value(t, st8.bands_rendered, 10)

	// Output must be bit-for-bit identical across 1, 4, and 8 worker threads!
	testing.expect(t, slice.equal(fb1.pixels, fb4.pixels))
	testing.expect(t, slice.equal(fb1.pixels, fb8.pixels))

	// Check outside clip (12, 12) stays background color, inside curve (64, 80) was modified
	out_idx := (12 * W + 12) * 4
	testing.expect(t, abs(int(fb1.pixels[out_idx + 0]) - 230) <= 1)
	in_idx := (80 * W + 64) * 4
	testing.expect(t, fb1.pixels[in_idx + 0] != fb1.pixels[out_idx + 0])
}

@(test)
test_simd_pack_and_invalid_targets :: proc(t: ^testing.T) {
	px := []gfx.RGBA_F32{
		{1.0, 0.5, 0.0, 1.0},
		{0.25, 0.25, 0.25, 0.5}, // straight = (0.5, 0.5, 0.5, 0.5)
		{0.0, 0.0, 0.0, 0.0},
		{2.0, -1.0, 0.5, 1.0},   // clamped
	}
	out: [16]u8
	raster.pack_band_rgba8(px, out[:], .Straight_RGBA8)
	testing.expect_value(t, out[0], u8(255))
	testing.expect_value(t, out[1], u8(128))
	testing.expect_value(t, out[2], u8(0))
	testing.expect_value(t, out[3], u8(255))

	testing.expect(t, abs(int(out[4]) - 128) <= 1)
	testing.expect(t, abs(int(out[7]) - 128) <= 1)

	testing.expect_value(t, out[8], u8(0))
	testing.expect_value(t, out[11], u8(0))

	testing.expect_value(t, out[12], u8(255))
	testing.expect_value(t, out[13], u8(0))

	// Invalid / overflow target guards
	bad_fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&bad_fb, 0, 10), raster.Render_Error.Invalid_Target)
	testing.expect_value(t, raster.framebuffer_alloc(&bad_fb, 1 << 60, 1 << 10), raster.Render_Error.Overflow_Dimensions)
}

@(test)
test_glyph_plan_preserves_caller_temp_allocator :: proc(t: ^testing.T) {
	// Ensure sentinel stored in caller's context.temp_allocator survives parallel glyph miss rasterization.
	sentinel := make([]u8, 64, context.temp_allocator)
	for i in 0..<len(sentinel) {
		sentinel[i] = u8(0xA5 ~ u8(i))
	}

	// Build >= 16 distinct repeated curved glyph paths to trigger g_band_pool miss workers.
	W :: 256
	H :: 256
	pbs := make([]raster.Path_Builder, 20)
	defer {
		for &pb in pbs { raster.path_builder_destroy(&pb) }
		delete(pbs)
	}
	cmds := make([dynamic]raster.Render_Cmd, 0, 40)
	defer delete(cmds)

	for i in 0..<20 {
		raster.path_builder_init(&pbs[i])
		raster.path_move_to(&pbs[i], 0, 0)
		raster.path_cubic_to(&pbs[i], 12 + f64(i) * 0.25, 0, 16, 12, 16, 16)
		raster.path_line_to(&pbs[i], 0, 16)
		raster.path_close(&pbs[i])
		p := raster.path_builder_as_path(&pbs[i])
		for rep in 0..<2 {
			append(&cmds, raster.Render_Cmd{
				kind       = .Fill_Path,
				path       = p,
				rule       = .Non_Zero,
				ctm        = gfx.Matrix_2D{1, 0, 0, 1, f64(i * 12), f64(rep * 30 + 10)},
				color      = gfx.RGBA_F64{0.1, 0.2, 0.3, 1.0},
				blend_mode = .Normal,
			})
		}
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	_, err := raster.render_bands_parallel(&fb, cmds[:], raster.Band_Config{band_height = 32, thread_count = 4, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err, raster.Render_Error.None)

	for i in 0..<len(sentinel) {
		testing.expect_value(t, sentinel[i], u8(0xA5 ~ u8(i)))
	}
}
