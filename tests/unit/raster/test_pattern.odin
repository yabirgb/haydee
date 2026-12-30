package test_raster

import "core:slice"
import "core:testing"
import gfx "../../../src/gfx"
import raster "../../../src/raster"

@(test)
test_colored_and_uncolored_tiling_patterns :: proc(t: ^testing.T) {
	// Cell [0, 16] x [0, 16] paints left half [0, 8] x [0, 16], leaving right half [8, 16] transparent!
	pb_half, pb_page: raster.Path_Builder
	raster.path_builder_init(&pb_half)
	raster.path_builder_init(&pb_page)
	defer raster.path_builder_destroy(&pb_half)
	defer raster.path_builder_destroy(&pb_page)

	raster.path_rect(&pb_half, 0, 0, 8, 16)
	raster.path_rect(&pb_page, 0, 0, 32, 32)

	pat_colored := raster.Tiling_Pattern_Desc{
		id          = 101,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{0, 0, 16, 16},
		x_step      = 16,
		y_step      = 16,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = []raster.Render_Cmd{
			{
				kind       = .Fill_Path,
				path       = raster.path_builder_as_path(&pb_half),
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = gfx.RGBA_F64{1, 0, 0, 1},
				blend_mode = .Normal,
			},
		},
	}

	pat_uncolored := raster.Tiling_Pattern_Desc{
		id          = 102,
		paint_type  = .Uncolored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{0, 0, 16, 16},
		x_step      = 16,
		y_step      = 16,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = []raster.Render_Cmd{
			{
				kind       = .Fill_Path,
				path       = raster.path_builder_as_path(&pb_half),
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = gfx.RGBA_F64{0, 0, 0, 1}, // RGB overridden by base color!
				blend_mode = .Normal,
			},
		},
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 32, 32), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Background green, then colored red pattern on top
	cmds := []raster.Render_Cmd{
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_page),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0, 1, 0, 1},
			blend_mode = .Normal,
		},
		{
			kind       = .Fill_Pattern,
			path       = raster.path_builder_as_path(&pb_page),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			pattern    = &pat_colored,
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		},
	}
	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{band_height = 8, thread_count = 2})
	testing.expect_value(t, err, raster.Render_Error.None)

	// (4, 4) and (20, 20) inside painted left halves of tiles -> RED
	p_red := (20 * 32 + 20) * 4
	testing.expect_value(t, fb.pixels[p_red + 0], u8(255))
	testing.expect_value(t, fb.pixels[p_red + 1], u8(0))
	// (12, 4) and (28, 20) inside transparent holes -> GREEN backdrop shows through!
	p_green := (20 * 32 + 28) * 4
	testing.expect_value(t, fb.pixels[p_green + 0], u8(0))
	testing.expect_value(t, fb.pixels[p_green + 1], u8(255))

	// Uncolored pattern painted with blue base color -> painted halves become BLUE
	cmds[1].pattern = &pat_uncolored
	cmds[1].color = gfx.RGBA_F64{0, 0, 1, 1}
	_, err2 := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{band_height = 8, thread_count = 2})
	testing.expect_value(t, err2, raster.Render_Error.None)
	testing.expect_value(t, fb.pixels[p_red + 0], u8(0))
	testing.expect_value(t, fb.pixels[p_red + 2], u8(255))
	testing.expect_value(t, fb.pixels[p_green + 1], u8(255))
}

@(test)
test_nested_pattern_holes_and_cycle_guard :: proc(t: ^testing.T) {
	// Outer pattern P fills cell [0, 32]x[0, 32] with orange (230, 90, 40), then fills with inner pattern Q
	// which paints half its [0, 16]x[0, 16] cell blue (40, 110, 200) -> outer orange must show through Q's holes!
	pb_full, pb_half: raster.Path_Builder
	raster.path_builder_init(&pb_full)
	raster.path_builder_init(&pb_half)
	defer raster.path_builder_destroy(&pb_full)
	defer raster.path_builder_destroy(&pb_half)

	raster.path_rect(&pb_full, 0, 0, 32, 32)
	raster.path_rect(&pb_half, 0, 0, 8, 16)

	pat_inner := raster.Tiling_Pattern_Desc{
		id          = 202,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{0, 0, 16, 16},
		x_step      = 16,
		y_step      = 16,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = []raster.Render_Cmd{
			{
				kind       = .Fill_Path,
				path       = raster.path_builder_as_path(&pb_half),
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = gfx.RGBA_F64{40.0 / 255.0, 110.0 / 255.0, 200.0 / 255.0, 1.0},
				blend_mode = .Normal,
			},
		},
	}

	pat_outer := raster.Tiling_Pattern_Desc{
		id          = 201,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{0, 0, 32, 32},
		x_step      = 32,
		y_step      = 32,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = []raster.Render_Cmd{
			{
				kind       = .Fill_Path,
				path       = raster.path_builder_as_path(&pb_full),
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = gfx.RGBA_F64{230.0 / 255.0, 90.0 / 255.0, 40.0 / 255.0, 1.0},
				blend_mode = .Normal,
			},
			{
				kind       = .Fill_Pattern,
				path       = raster.path_builder_as_path(&pb_full),
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				pattern    = &pat_inner,
				color      = gfx.RGBA_F64{1, 1, 1, 1},
				blend_mode = .Normal,
			},
		},
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 32, 32), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	cmds := []raster.Render_Cmd{
		{
			kind       = .Fill_Pattern,
			path       = raster.path_builder_as_path(&pb_full),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			pattern    = &pat_outer,
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		},
	}
	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{band_height = 8, thread_count = 2, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err, raster.Render_Error.None)

	// (4, 4) -> inner blue (40, 110, 200)
	p_blue := (4 * 32 + 4) * 4
	testing.expect_value(t, fb.pixels[p_blue + 0], u8(40))
	testing.expect_value(t, fb.pixels[p_blue + 2], u8(200))
	// (12, 4) -> outer orange (230, 90, 40), NOT white background!
	p_org := (4 * 32 + 12) * 4
	testing.expect_value(t, fb.pixels[p_org + 0], u8(230))
	testing.expect_value(t, fb.pixels[p_org + 1], u8(90))
	testing.expect_value(t, fb.pixels[p_org + 2], u8(40))

	// patron_propio cycle guard: self-referential pattern P -> P terminates cleanly without crash/hang!
	pat_cycle := raster.Tiling_Pattern_Desc{
		id          = 999,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{0, 0, 32, 32},
		x_step      = 32,
		y_step      = 32,
		pat_matrix  = gfx.MATRIX_IDENTITY,
	}
	cycle_cmds := [2]raster.Render_Cmd{
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_half),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0, 0, 1, 1},
			blend_mode = .Normal,
		},
		{
			kind       = .Fill_Pattern,
			path       = raster.path_builder_as_path(&pb_full),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			pattern    = &pat_cycle,
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		},
	}
	pat_cycle.cmds = cycle_cmds[:]

	_, err_cyc := raster.render_bands_parallel(&fb, []raster.Render_Cmd{cycle_cmds[1]}, raster.Band_Config{band_height = 16, thread_count = 1, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err_cyc, raster.Render_Error.None)
	testing.expect_value(t, fb.pixels[p_blue + 2], u8(255))
}

@(test)
test_subpixel_pattern_measure_convergence_and_cache :: proc(t: ^testing.T) {
	// Cell [0, 20]x[0, 20] paints half red (1, 0, 0, 1) and half transparent, scaled by 0.005
	// (0.1 px tile size -> below 0.25 px threshold). Must converge in O(1) to 50% red over white = (255, 128, 128)!
	pb_half, pb_page: raster.Path_Builder
	raster.path_builder_init(&pb_half)
	raster.path_builder_init(&pb_page)
	defer raster.path_builder_destroy(&pb_half)
	defer raster.path_builder_destroy(&pb_page)

	raster.path_rect(&pb_half, 0, 0, 10, 20)
	raster.path_rect(&pb_page, 0, 0, 32, 32)

	pat_sub := raster.Tiling_Pattern_Desc{
		id          = 505,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{0, 0, 20, 20},
		x_step      = 20,
		y_step      = 20,
		pat_matrix  = gfx.Matrix_2D{0.005, 0, 0, 0.005, 0, 0},
		cmds        = []raster.Render_Cmd{
			{
				kind       = .Fill_Path,
				path       = raster.path_builder_as_path(&pb_half),
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = gfx.RGBA_F64{1, 0, 0, 1},
				blend_mode = .Normal,
			},
		},
	}

	fb1, fb4: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb1, 32, 32), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb4, 32, 32), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb1)
	defer raster.framebuffer_destroy(&fb4)

	cmds := []raster.Render_Cmd{
		{
			kind       = .Fill_Pattern,
			path       = raster.path_builder_as_path(&pb_page),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			pattern    = &pat_sub,
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		},
	}

	_, err1 := raster.render_bands_parallel(&fb1, cmds, raster.Band_Config{band_height = 8, thread_count = 1, clear_color = {1, 1, 1, 1}})
	_, err4 := raster.render_bands_parallel(&fb4, cmds, raster.Band_Config{band_height = 8, thread_count = 4, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err1, raster.Render_Error.None)
	testing.expect_value(t, err4, raster.Render_Error.None)
	testing.expect(t, slice.equal(fb1.pixels, fb4.pixels))

	idx := (16 * 32 + 16) * 4
	testing.expect_value(t, fb1.pixels[idx + 0], u8(255))
	testing.expect(t, abs(int(fb1.pixels[idx + 1]) - 128) <= 2)
	testing.expect(t, abs(int(fb1.pixels[idx + 2]) - 128) <= 2)
}

@(test)
test_deep_96_nested_patterns_and_overlapping_bbox :: proc(t: ^testing.T) {
	// 96-level deep pattern chain (patrones_formularios style) must succeed cleanly within MAX_PATTERN_DEPTH
	CHAIN_LEN :: 96
	pb_cell, pb_page: raster.Path_Builder
	raster.path_builder_init(&pb_cell)
	raster.path_builder_init(&pb_page)
	defer raster.path_builder_destroy(&pb_cell)
	defer raster.path_builder_destroy(&pb_page)

	raster.path_rect(&pb_cell, 0, 0, 16, 16)
	raster.path_rect(&pb_page, 0, 0, 16, 16)

	pats := make([]raster.Tiling_Pattern_Desc, CHAIN_LEN)
	cmds_storage := make([][1]raster.Render_Cmd, CHAIN_LEN)
	defer delete(pats)
	defer delete(cmds_storage)

	// Base leaf pattern paints solid green (30, 190, 90)
	cmds_storage[0][0] = raster.Render_Cmd{
		kind       = .Fill_Path,
		path       = raster.path_builder_as_path(&pb_cell),
		rule       = .Non_Zero,
		ctm        = gfx.MATRIX_IDENTITY,
		color      = gfx.RGBA_F64{30.0 / 255.0, 190.0 / 255.0, 90.0 / 255.0, 1.0},
		blend_mode = .Normal,
	}
	pats[0] = raster.Tiling_Pattern_Desc{
		id          = 1000,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{0, 0, 16, 16},
		x_step      = 16,
		y_step      = 16,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = cmds_storage[0][:],
	}
	for k in 1..<CHAIN_LEN {
		cmds_storage[k][0] = raster.Render_Cmd{
			kind       = .Fill_Pattern,
			path       = raster.path_builder_as_path(&pb_cell),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			pattern    = &pats[k - 1],
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		}
		pats[k] = raster.Tiling_Pattern_Desc{
			id          = u64(1000 + k),
			paint_type  = .Colored,
			tiling_type = 1,
			bbox        = gfx.Rect_F64{0, 0, 16, 16},
			x_step      = 16,
			y_step      = 16,
			pat_matrix  = gfx.MATRIX_IDENTITY,
			cmds        = cmds_storage[k][:],
		}
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 16, 16), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	top_cmd := [1]raster.Render_Cmd{
		{
			kind       = .Fill_Pattern,
			path       = raster.path_builder_as_path(&pb_page),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			pattern    = &pats[CHAIN_LEN - 1],
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		},
	}
	_, err := raster.render_bands_parallel(&fb, top_cmd[:], raster.Band_Config{band_height = 16, thread_count = 1, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err, raster.Render_Error.None)

	idx := (8 * 16 + 8) * 4
	testing.expect_value(t, fb.pixels[idx + 0], u8(30))
	testing.expect_value(t, fb.pixels[idx + 1], u8(190))
	testing.expect_value(t, fb.pixels[idx + 2], u8(90))
}

@(test)
test_hostile_mosaico_lejisimos_and_patrones_dobles_dag :: proc(t: ^testing.T) {
	// 1. mosaico_lejisimos: BBox [1e30, 0, 2e30, 10] and [-1e30, 0, 1e30, 10] with step 10 -> zero int overflow / hang!
	pb_small, pb_page: raster.Path_Builder
	raster.path_builder_init(&pb_small)
	raster.path_builder_init(&pb_page)
	defer raster.path_builder_destroy(&pb_small)
	defer raster.path_builder_destroy(&pb_page)

	raster.path_rect(&pb_small, 0, 0, 5, 5)
	raster.path_rect(&pb_page, 0, 0, 32, 32)

	pat_far1 := raster.Tiling_Pattern_Desc{
		id          = 2001,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{1e30, 0, 2e30, 10},
		x_step      = 10,
		y_step      = 10,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = []raster.Render_Cmd{
			{
				kind       = .Fill_Path,
				path       = raster.path_builder_as_path(&pb_small),
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = gfx.RGBA_F64{1, 0, 0, 1},
				blend_mode = .Normal,
			},
		},
	}
	pat_far2 := pat_far1
	pat_far2.id = 2002
	pat_far2.bbox = gfx.Rect_F64{-1e30, 0, 1e30, 10}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 32, 32), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	for p_ptr in ([]^raster.Tiling_Pattern_Desc{&pat_far1, &pat_far2}) {
		cmds := [1]raster.Render_Cmd{
			{
				kind       = .Fill_Pattern,
				path       = raster.path_builder_as_path(&pb_page),
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				pattern    = p_ptr,
				color      = gfx.RGBA_F64{1, 1, 1, 1},
				blend_mode = .Normal,
			},
		}
		_, err := raster.render_bands_parallel(&fb, cmds[:], raster.Band_Config{band_height = 16, thread_count = 2, clear_color = {1, 1, 1, 1}})
		testing.expect_value(t, err, raster.Render_Error.None)
	}

	// 2. patrones_dobles: 40-level pattern DAG where every level invokes the next level TWICE (2^40 potential calls!).
	// Per-band memoization must resolve in milliseconds and produce the leaf color!
	DAG_DEPTH :: 40
	pats := make([]raster.Tiling_Pattern_Desc, DAG_DEPTH)
	leaf_cmds := [1]raster.Render_Cmd{
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_page),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0.2, 0.4, 0.8, 1.0},
			blend_mode = .Normal,
		},
	}
	pats[0] = raster.Tiling_Pattern_Desc{
		id          = 3000,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = gfx.Rect_F64{0, 0, 32, 32},
		x_step      = 32,
		y_step      = 32,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = leaf_cmds[:],
	}
	dag_cmds := make([][2]raster.Render_Cmd, DAG_DEPTH)
	defer delete(pats)
	defer delete(dag_cmds)

	for k in 1..<DAG_DEPTH {
		c := raster.Render_Cmd{
			kind       = .Fill_Pattern,
			path       = raster.path_builder_as_path(&pb_page),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			pattern    = &pats[k - 1],
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		}
		dag_cmds[k][0] = c
		dag_cmds[k][1] = c
		pats[k] = raster.Tiling_Pattern_Desc{
			id          = u64(3000 + k),
			paint_type  = .Colored,
			tiling_type = 1,
			bbox        = gfx.Rect_F64{0, 0, 32, 32},
			x_step      = 32,
			y_step      = 32,
			pat_matrix  = gfx.MATRIX_IDENTITY,
			cmds        = dag_cmds[k][:],
		}
	}

	top_dag := [1]raster.Render_Cmd{
		{
			kind       = .Fill_Pattern,
			path       = raster.path_builder_as_path(&pb_page),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			pattern    = &pats[DAG_DEPTH - 1],
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		},
	}
	_, err_dag := raster.render_bands_parallel(&fb, top_dag[:], raster.Band_Config{band_height = 16, thread_count = 2, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err_dag, raster.Render_Error.None)

	idx := (16 * 32 + 16) * 4
	testing.expect_value(t, fb.pixels[idx + 0], u8(51))
	testing.expect_value(t, fb.pixels[idx + 1], u8(102))
	testing.expect_value(t, fb.pixels[idx + 2], u8(204))
}
