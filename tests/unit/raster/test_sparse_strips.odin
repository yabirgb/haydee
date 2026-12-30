package test_raster

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import common "../../../src/common"
import gfx "../../../src/gfx"
import ir "../../../src/ir"
import raster "../../../src/raster"

scale_translate :: #force_inline proc "contextless" (sx, sy, tx, ty: f64) -> gfx.Matrix_2D {
	return gfx.Matrix_2D{sx, 0, 0, sy, tx, ty}
}

@(test)
test_shortcut_tree_bvh_occluder_parity_and_rellenos_miles :: proc(t: ^testing.T) {
	// 1. Parity & edge safety test: fractional occluder + clip state + rotated stroke + outer visible rects
	W :: 128
	H :: 128
	pb_bg, pb_occ, pb_top, pb_clip, pb_tri: raster.Path_Builder
	raster.path_builder_init(&pb_bg)
	raster.path_builder_init(&pb_occ)
	raster.path_builder_init(&pb_top)
	raster.path_builder_init(&pb_clip)
	raster.path_builder_init(&pb_tri)
	defer raster.path_builder_destroy(&pb_bg)
	defer raster.path_builder_destroy(&pb_occ)
	defer raster.path_builder_destroy(&pb_top)
	defer raster.path_builder_destroy(&pb_clip)
	defer raster.path_builder_destroy(&pb_tri)

	raster.path_rect(&pb_bg, 0, 0, 128, 128)
	// Fractional occluder [31.5, 96.5] x [31.5, 96.5]: tiles along [31,32) and [96,97) must NOT be culled!
	raster.path_rect(&pb_occ, 31.5, 31.5, 65.0, 65.0)
	raster.path_rect(&pb_top, 50, 50, 16, 16)
	raster.path_rect(&pb_clip, 0, 0, 110, 110)

	raster.path_move_to(&pb_tri, 20, 20)
	raster.path_line_to(&pb_tri, 100, 30)
	raster.path_line_to(&pb_tri, 40, 100)
	raster.path_close(&pb_tri)

	cmds_small := make([dynamic]raster.Render_Cmd, 0, 128)
	defer delete(cmds_small)

	// Under-occluder green fill + blue triangle inside [32, 96) that gets occluded in interior [48, 80), visible at border
	append(&cmds_small, raster.Render_Cmd{
		kind = .Fill_Path, path = raster.path_builder_as_path(&pb_bg), rule = .Non_Zero,
		ctm = gfx.MATRIX_IDENTITY, color = {0, 1, 0, 1}, blend_mode = .Normal,
	})
	for i in 0..<40 {
		append(&cmds_small, raster.Render_Cmd{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_tri), rule = .Non_Zero,
			ctm = scale_translate(1, 1, f64(i % 3) * 0.2, 0), color = {0.2, 0.3, 0.9, 1}, blend_mode = .Normal,
		})
	}
	// Opaque white occluder covering [31.5, 96.5] x [31.5, 96.5]
	append(&cmds_small, raster.Render_Cmd{
		kind = .Fill_Path, path = raster.path_builder_as_path(&pb_occ), rule = .Non_Zero,
		ctm = gfx.MATRIX_IDENTITY, color = {1, 1, 1, 1}, blend_mode = .Normal,
	})
	// Red square on top of occluder at [50, 66] x [50, 66]
	append(&cmds_small, raster.Render_Cmd{
		kind = .Fill_Path, path = raster.path_builder_as_path(&pb_top), rule = .Non_Zero,
		ctm = gfx.MATRIX_IDENTITY, color = {1, 0, 0, 1}, blend_mode = .Normal,
	})

	// Reference without Shortcut_Plan vs full Shortcut_Plan:
	// Wrapping draw commands inside Save_State/Restore_State breaks pure-draw BVH run merging if we want non-BVH baseline,
	// OR using alpha=0.999999 prevents is_opaque_rect pruning while matching within 1 LSB. Better: run 1 thread vs 4 threads + check sentinels + near-opaque baseline!
	cmds_ref := make([dynamic]raster.Render_Cmd, 0, len(cmds_small))
	defer delete(cmds_ref)
	for c in cmds_small {
		rc := c
		rc.color.a = 0.999999 // bypasses opaque occluder culling, checks exact pixels
		append(&cmds_ref, rc)
	}

	fb_plan, fb_ref: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_plan, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb_ref, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_plan)
	defer raster.framebuffer_destroy(&fb_ref)

	_, err_p := raster.render_bands_parallel(&fb_plan, cmds_small[:], raster.Band_Config{band_height = 16, thread_count = 4, clear_color = {0, 0, 0, 1}})
	_, err_r := raster.render_bands_parallel(&fb_ref, cmds_ref[:], raster.Band_Config{band_height = 16, thread_count = 1, clear_color = {0, 0, 0, 1}})
	testing.expect_value(t, err_p, raster.Render_Error.None)
	testing.expect_value(t, err_r, raster.Render_Error.None)

	max_diff := 0
	for i in 0..<len(fb_plan.pixels) {
		d := abs(int(fb_plan.pixels[i]) - int(fb_ref.pixels[i]))
		if d > max_diff {
			max_diff = d
		}
	}
	testing.expect(t, max_diff <= 1)

	// Sentinel (31, 90): outside pb_tri (triangle x>=37.5 at y=90), half green / half white on boundary pixel x in [31, 32)
	b_idx := (90 * W + 31) * 4
	testing.expect(t, abs(int(fb_plan.pixels[b_idx + 0]) - 128) <= 2)
	testing.expect(t, abs(int(fb_plan.pixels[b_idx + 1]) - 255) <= 1)
	// Sentinel (58, 58): red top square
	t_idx := (58 * W + 58) * 4
	testing.expect_value(t, fb_plan.pixels[t_idx + 0], u8(255))
	testing.expect_value(t, fb_plan.pixels[t_idx + 1], u8(0))
	// Sentinel (40, 40): white occluder
	o_idx := (40 * W + 40) * 4
	testing.expect_value(t, fb_plan.pixels[o_idx + 0], u8(255))
	testing.expect_value(t, fb_plan.pixels[o_idx + 1], u8(255))

	// 2. rellenos_miles scale benchmark: 50,000 overlapping opaque rects on 256x256
	MW :: 256
	MH :: 256
	N_FILLS :: 50_000
	pb_unit: raster.Path_Builder
	raster.path_builder_init(&pb_unit)
	defer raster.path_builder_destroy(&pb_unit)
	raster.path_rect(&pb_unit, 0, 0, 1, 1)
	unit_p := raster.path_builder_as_path(&pb_unit)

	m_cmds := make([]raster.Render_Cmd, N_FILLS)
	defer delete(m_cmds)
	for i in 0..<N_FILLS - 2 {
		rx := f64(i % 192)
		ry := f64((i / 192) % 192)
		m_cmds[i] = raster.Render_Cmd{
			kind       = .Fill_Path,
			path       = unit_p,
			rule       = .Non_Zero,
			ctm        = scale_translate(64, 64, rx, ry),
			color      = {f64(i % 17) / 16.0, 0.25, 0.75, 1.0},
			blend_mode = .Normal,
		}
	}
	m_cmds[N_FILLS - 2] = raster.Render_Cmd{
		kind       = .Fill_Path,
		path       = unit_p,
		rule       = .Non_Zero,
		ctm        = scale_translate(256, 256, 0, 0),
		color      = {0.1, 0.2, 0.3, 1.0},
		blend_mode = .Normal,
	}
	m_cmds[N_FILLS - 1] = raster.Render_Cmd{
		kind       = .Fill_Path,
		path       = unit_p,
		rule       = .Non_Zero,
		ctm        = scale_translate(20, 20, 100, 100),
		color      = {1.0, 0.5, 0.0, 1.0},
		blend_mode = .Normal,
	}

	fb_m: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_m, MW, MH), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_m)

	t0 := time.now()
	_, err_m := raster.render_bands_parallel(&fb_m, m_cmds, raster.Band_Config{band_height = 32, thread_count = 4})
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	testing.expect_value(t, err_m, raster.Render_Error.None)
	fmt.printf("[PERF] rellenos_miles (50,000 overlapping rects, 256x256, 4T): %.2f ms\n", elapsed_ms)

	s1 := (110 * MW + 110) * 4
	testing.expect_value(t, fb_m.pixels[s1 + 0], u8(255))
	testing.expect(t, abs(int(fb_m.pixels[s1 + 1]) - 128) <= 1)
	s2 := (20 * MW + 20) * 4
	testing.expect(t, abs(int(fb_m.pixels[s2 + 0]) - 26) <= 1)
}

@(test)
test_grupos_cinco_mil_and_mascara_cinco_mil :: proc(t: ^testing.T) {
	W :: 512
	H :: 512
	N_ITEMS :: 5_000

	pb_unit: raster.Path_Builder
	raster.path_builder_init(&pb_unit)
	defer raster.path_builder_destroy(&pb_unit)
	raster.path_rect(&pb_unit, 0, 0, 1, 1)
	unit_p := raster.path_builder_as_path(&pb_unit)

	// 5,000 sequential tight 8x8 groups (grupos_cinco_mil)
	g_cmds := make([dynamic]raster.Render_Cmd, 0, N_ITEMS * 3 + 2)
	defer delete(g_cmds)

	for i in 0..<N_ITEMS {
		x := f64((i * 7) % (W - 10))
		y := f64(((i / 73) * 11) % (H - 10))
		ctm := scale_translate(8, 8, x, y)
		is_last := (i == N_ITEMS - 1)
		if is_last {
			ctm = scale_translate(16, 16, 240, 240)
		}
		append(&g_cmds, raster.Render_Cmd{
			kind        = .Begin_Group,
			isolated    = (i % 2 == 0),
			knockout    = false,
			group_alpha = 0.5 if is_last else 0.8,
			blend_mode  = .Normal,
		})
		append(&g_cmds, raster.Render_Cmd{
			kind       = .Fill_Path,
			path       = unit_p,
			rule       = .Non_Zero,
			ctm        = ctm,
			color      = {1, 0, 0, 1} if is_last else {0.1, 0.2, 0.9, 1.0},
			blend_mode = .Normal,
		})
		append(&g_cmds, raster.Render_Cmd{kind = .End_Group})
	}

	fb_g: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_g, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_g)

	tg := time.now()
	_, err_g := raster.render_bands_parallel(&fb_g, g_cmds[:], raster.Band_Config{
		band_height  = 32,
		thread_count = 4,
		clear_color  = {1, 1, 1, 1},
	})
	ms_g := time.duration_milliseconds(time.since(tg))
	testing.expect_value(t, err_g, raster.Render_Error.None)
	fmt.printf("[PERF] grupos_cinco_mil (5,000 groups, 512x512, 4T): %.2f ms\n", ms_g)

	// Last sentinel group at (248, 248): 50% red over white/backdrop -> green/blue channel reduced by 50%, red ~255 or >= 128
	gi := (248 * W + 248) * 4
	testing.expect(t, fb_g.pixels[gi + 0] >= 128 && fb_g.pixels[gi + 1] <= 129)

	// 5,000 sequential tight 8x8 SMasks (mascara_cinco_mil)
	m_cmds := make([dynamic]raster.Render_Cmd, 0, N_ITEMS * 4 + 2)
	defer delete(m_cmds)

	for i in 0..<N_ITEMS {
		x := f64((i * 13) % (W - 10))
		y := f64(((i / 37) * 9) % (H - 10))
		is_last := (i == N_ITEMS - 1)
		if is_last {
			x, y = 400, 400
		}
		ctm := scale_translate(8, 8, x, y)
		append(&m_cmds, raster.Render_Cmd{
			kind  = .Begin_SMask,
			smask = gfx.Soft_Mask{kind = .Alpha},
		})
		append(&m_cmds, raster.Render_Cmd{
			kind       = .Fill_Path,
			path       = unit_p,
			rule       = .Non_Zero,
			ctm        = ctm,
			color      = {0, 0, 0, 0.5} if is_last else {0, 0, 0, 1},
			blend_mode = .Normal,
		})
		append(&m_cmds, raster.Render_Cmd{kind = .End_SMask})
		append(&m_cmds, raster.Render_Cmd{
			kind       = .Fill_Path,
			path       = unit_p,
			rule       = .Non_Zero,
			ctm        = ctm,
			color      = {0, 0, 1, 1},
			blend_mode = .Normal,
		})
	}
	append(&m_cmds, raster.Render_Cmd{kind = .Clear_SMask})

	fb_m: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_m, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_m)

	tm := time.now()
	_, err_m := raster.render_bands_parallel(&fb_m, m_cmds[:], raster.Band_Config{
		band_height  = 32,
		thread_count = 4,
		clear_color  = {0, 0, 0, 1},
	})
	ms_m := time.duration_milliseconds(time.since(tm))
	testing.expect_value(t, err_m, raster.Render_Error.None)
	fmt.printf("[PERF] mascara_cinco_mil (5,000 SMasks, 512x512, 4T): %.2f ms\n", ms_m)

	mi := (404 * W + 404) * 4
	testing.expect(t, fb_m.pixels[mi + 2] >= 126 && fb_m.pixels[mi + 0] <= 2)
}

@(test)
test_sparse_strip_polygon_and_band_seam_parity :: proc(t: ^testing.T) {
	W :: 64
	H :: 64

	pb_star: raster.Path_Builder
	raster.path_builder_init(&pb_star)
	defer raster.path_builder_destroy(&pb_star)
	// Rotated polygon + concave self-intersecting star across multiple band heights
	raster.path_move_to(&pb_star, 32, 4)
	raster.path_line_to(&pb_star, 56, 56)
	raster.path_line_to(&pb_star, 6, 22)
	raster.path_line_to(&pb_star, 58, 22)
	raster.path_line_to(&pb_star, 8, 56)
	raster.path_close(&pb_star)

	cmds := [2]raster.Render_Cmd{
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_star),
			rule       = .Even_Odd,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = {0.2, 0.7, 0.9, 0.8},
			blend_mode = .Normal,
		},
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_star),
			rule       = .Non_Zero,
			ctm        = scale_translate(1, 1, 4.25, 3.75),
			color      = {0.9, 0.3, 0.1, 0.6},
			blend_mode = .Multiply,
		},
	}

	fb1, fb2: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb1, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb2, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb1)
	defer raster.framebuffer_destroy(&fb2)

	_, e1 := raster.render_bands_parallel(&fb1, cmds[:], raster.Band_Config{band_height = 64, thread_count = 1, clear_color = {1, 1, 1, 1}})
	_, e2 := raster.render_bands_parallel(&fb2, cmds[:], raster.Band_Config{band_height = 7, thread_count = 4, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, e1, raster.Render_Error.None)
	testing.expect_value(t, e2, raster.Render_Error.None)

	for i in 0..<len(fb1.pixels) {
		testing.expect_value(t, fb1.pixels[i], fb2.pixels[i])
	}
}

@(test)
test_conformance_fusion_papel_and_knockout_variants :: proc(t: ^testing.T) {
	W :: 32
	H :: 32

	pb_full, pb_inner: raster.Path_Builder
	raster.path_builder_init(&pb_full)
	raster.path_builder_init(&pb_inner)
	defer raster.path_builder_destroy(&pb_full)
	defer raster.path_builder_destroy(&pb_inner)
	raster.path_rect(&pb_full, 0, 0, 32, 32)
	raster.path_rect(&pb_inner, 8, 8, 16, 16)
	full_p := raster.path_builder_as_path(&pb_full)
	inner_p := raster.path_builder_as_path(&pb_inner)

	// 1. fusion_papel: Difference blend over empty page must blend with transparent Page Group {0,0,0,0}, NOT paper clear_color!
	fb_paper: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_paper, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_paper)

	cmds_paper := [1]raster.Render_Cmd{
		{
			kind       = .Fill_Path,
			path       = full_p,
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = {1, 1, 1, 0.5},
			blend_mode = .Difference,
		},
	}
	_, ep := raster.render_bands_parallel(&fb_paper, cmds_paper[:], raster.Band_Config{
		band_height  = 8,
		thread_count = 2,
		clear_color  = {0.8, 0.4, 0.2, 1.0},
	})
	testing.expect_value(t, ep, raster.Render_Error.None)
	// Difference((0,0,0), (1,1,1)) at alpha=0.5 -> premul (0.5, 0.5, 0.5, 0.5) over paper (0.8, 0.4, 0.2)
	// = (0.5 + 0.5*0.8, 0.5 + 0.5*0.4, 0.5 + 0.5*0.2) = (0.9, 0.7, 0.6) -> (230, 179, 153)
	testing.expect(t, abs(int(fb_paper.pixels[0]) - 230) <= 2)
	testing.expect(t, abs(int(fb_paper.pixels[1]) - 179) <= 2)
	testing.expect(t, abs(int(fb_paper.pixels[2]) - 153) <= 2)

	// 2. knockout_transparente: /ca 0 (alpha=0, alpha_is_shape=false) in knockout group knocks out to initial_backdrop
	fb_kt: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_kt, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_kt)

	pb_hole2: raster.Path_Builder
	raster.path_builder_init(&pb_hole2)
	defer raster.path_builder_destroy(&pb_hole2)
	raster.path_rect(&pb_hole2, 24, 24, 8, 8)
	hole2_p := raster.path_builder_as_path(&pb_hole2)

	cmds_kt := []raster.Render_Cmd{
		// Backdrop green on page
		{
			kind = .Fill_Path, path = full_p, rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 1, 0, 1}, blend_mode = .Normal,
		},
		// Non-isolated knockout group so initial_backdrop = green
		{
			kind = .Begin_Group, isolated = false, knockout = true, group_alpha = 1.0, blend_mode = .Normal,
		},
		{
			kind = .Fill_Path, path = full_p, rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {1, 0, 0, 1}, blend_mode = .Normal,
		},
		// /ca 0 with alpha_is_shape=false -> knocks red out completely back to green!
		{
			kind = .Fill_Path, path = inner_p, rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 0}, alpha_is_shape = false, blend_mode = .Normal,
		},
		// /ca 0 with alpha_is_shape=true -> zero shape, leaves red untouched!
		{
			kind = .Fill_Path, path = hole2_p, rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 0}, alpha_is_shape = true, blend_mode = .Normal,
		},
		{kind = .End_Group},
	}
	_, ekt := raster.render_bands_parallel(&fb_kt, cmds_kt, raster.Band_Config{band_height = 8, thread_count = 2})
	testing.expect_value(t, ekt, raster.Render_Error.None)
	// Outside [0..8): red
	o_kt := (2 * W + 2) * 4
	testing.expect_value(t, fb_kt.pixels[o_kt + 0], u8(255))
	testing.expect_value(t, fb_kt.pixels[o_kt + 1], u8(0))
	// Inside [8..24) knocked out to green:
	i_kt := (16 * W + 16) * 4
	testing.expect_value(t, fb_kt.pixels[i_kt + 0], u8(0))
	testing.expect_value(t, fb_kt.pixels[i_kt + 1], u8(255))
	// Inside [24..32) alpha_is_shape=true keeps red:
	s_kt := (28 * W + 28) * 4
	testing.expect_value(t, fb_kt.pixels[s_kt + 0], u8(255))
	testing.expect_value(t, fb_kt.pixels[s_kt + 1], u8(0))

	// 3. knockout_anidado: nested non-isolated group inside isolated knockout parent copies parent's initial_backdrop (transparent)
	//    instead of parent's current pixels (red), and uses group_shape to knock out red completely!
	fb_ka: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_ka, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_ka)

	cmds_ka := []raster.Render_Cmd{
		{kind = .Begin_Group, isolated = true, knockout = true, group_alpha = 1.0, blend_mode = .Normal},
		{kind = .Fill_Path, path = full_p, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {1, 0, 0, 1}, blend_mode = .Normal},
		{kind = .Begin_Group, isolated = false, knockout = false, group_alpha = 1.0, blend_mode = .Normal},
		{kind = .Fill_Path, path = inner_p, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 1, 0.5}, blend_mode = .Normal},
		{kind = .End_Group},
		{kind = .End_Group},
	}
	_, eka := raster.render_bands_parallel(&fb_ka, cmds_ka, raster.Band_Config{
		band_height  = 8,
		thread_count = 2,
		clear_color  = {1, 1, 1, 1},
	})
	testing.expect_value(t, eka, raster.Render_Error.None)
	// Inside [8..24): nested 0.5 Blue knocked out red -> 0.5*(0,0,1) + 0.5*(1,1,1) paper = (0.5, 0.5, 1.0) -> (~128, ~128, 255)
	ka_in := (16 * W + 16) * 4
	testing.expect(t, abs(int(fb_ka.pixels[ka_in + 0]) - 128) <= 2)
	testing.expect(t, abs(int(fb_ka.pixels[ka_in + 1]) - 128) <= 2)
	testing.expect_value(t, fb_ka.pixels[ka_in + 2], u8(255))
}

@(test)
test_conformance_patterns_dash_and_subpixel_conflation :: proc(t: ^testing.T) {
	// 1. mosaico_estrecho: w_px = 0.001 < 0.25, h_px = 4.0 >= 0.25 must keep vertical stripe pattern (not 2D average!)
	pb_top, pb_bot, pb_page: raster.Path_Builder
	raster.path_builder_init(&pb_top)
	raster.path_builder_init(&pb_bot)
	raster.path_builder_init(&pb_page)
	defer raster.path_builder_destroy(&pb_top)
	defer raster.path_builder_destroy(&pb_bot)
	defer raster.path_builder_destroy(&pb_page)

	raster.path_rect(&pb_top, 0, 0, 16, 8)
	raster.path_rect(&pb_bot, 0, 8, 16, 8)
	raster.path_rect(&pb_page, 0, 0, 32, 32)

	pat_narrow := raster.Tiling_Pattern_Desc{
		id          = 901,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = {0, 0, 16, 16},
		x_step      = 16,
		y_step      = 16,
		pat_matrix  = scale_translate(0.001 / 16.0, 4.0 / 16.0, 0, 0),
		cmds        = []raster.Render_Cmd{
			{kind = .Fill_Path, path = raster.path_builder_as_path(&pb_top), rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {1, 0, 0, 1}, blend_mode = .Normal},
			{kind = .Fill_Path, path = raster.path_builder_as_path(&pb_bot), rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 1, 1}, blend_mode = .Normal},
		},
	}

	fb_nar: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_nar, 32, 32), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_nar)

	_, en := raster.render_bands_parallel(&fb_nar, []raster.Render_Cmd{{
		kind = .Fill_Pattern, path = raster.path_builder_as_path(&pb_page), rule = .Non_Zero,
		ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, pattern = &pat_narrow, blend_mode = .Normal,
	}}, raster.Band_Config{band_height = 8, thread_count = 2})
	testing.expect_value(t, en, raster.Render_Error.None)

	// Row y=0, y=1: top half red (255, 0, 0); Row y=2, y=3: bottom half blue (0, 0, 255)
	row0 := (0 * 32 + 10) * 4
	row2 := (2 * 32 + 10) * 4
	testing.expect(t, fb_nar.pixels[row0 + 0] >= 250 && fb_nar.pixels[row0 + 2] <= 5)
	testing.expect(t, fb_nar.pixels[row2 + 2] >= 250 && fb_nar.pixels[row2 + 0] <= 5)

	// 2. mosaico_subpixel & mosaico_multiply: 0.45px x 0.45px dense grid on 512x512 in ms + Multiply blend
	pb_half_cell, pb_big: raster.Path_Builder
	raster.path_builder_init(&pb_half_cell)
	raster.path_builder_init(&pb_big)
	defer raster.path_builder_destroy(&pb_half_cell)
	defer raster.path_builder_destroy(&pb_big)
	raster.path_rect(&pb_half_cell, 0, 0, 10, 10) // half x half inside [0, 20]x[0, 20] -> 25% coverage
	raster.path_rect(&pb_big, 0, 0, 512, 512)

	pat_sub := raster.Tiling_Pattern_Desc{
		id          = 902,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = {0, 0, 20, 20},
		x_step      = 20,
		y_step      = 20,
		pat_matrix  = scale_translate(0.45 / 20.0, 0.45 / 20.0, 0, 0),
		cmds        = []raster.Render_Cmd{{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_half_cell), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0.4, 0.8, 0.4, 1}, blend_mode = .Normal,
		}},
	}
	fb_sub: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_sub, 512, 512), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_sub)

	ts := time.now()
	_, es := raster.render_bands_parallel(&fb_sub, []raster.Render_Cmd{
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_big), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 1, 1, 1}, blend_mode = .Normal,
		},
		{
			kind = .Fill_Pattern, path = raster.path_builder_as_path(&pb_big), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, pattern = &pat_sub, blend_mode = .Multiply,
		},
	}, raster.Band_Config{band_height = 64, thread_count = 4})
	ms_sub := time.duration_milliseconds(time.since(ts))
	testing.expect_value(t, es, raster.Render_Error.None)
	fmt.printf("[PERF] mosaico_subpixel_multiply (0.45px grid, 512x512, 4T): %.2f ms\n", ms_sub)
	// Cell premul average = (0.1, 0.2, 0.1, 0.25); Multiply over cyan (0, 1, 1, 1) -> r=0, g=0.75 + 0.2*1 = 0.95 (~242), b=0.75 + 0.1*1 = 0.85 (~217)
	sp_idx := (256 * 512 + 256) * 4
	testing.expect_value(t, fb_sub.pixels[sp_idx + 0], u8(0))
	testing.expect(t, abs(int(fb_sub.pixels[sp_idx + 1]) - 242) <= 4)
	testing.expect(t, abs(int(fb_sub.pixels[sp_idx + 2]) - 217) <= 4)

	// 3. escala (#120.4): subpixel dash [0.0007, 0.0007] with .Square cap and line_width=26 -> 100% solid black!
	pb_line: raster.Path_Builder
	raster.path_builder_init(&pb_line)
	defer raster.path_builder_destroy(&pb_line)
	raster.path_move_to(&pb_line, 0, 16)
	raster.path_line_to(&pb_line, 32, 16)

	fb_esc: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_esc, 32, 32), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_esc)

	dash_arr := [2]f64{0.0007, 0.0007}
	_, e_esc := raster.render_bands_parallel(&fb_esc, []raster.Render_Cmd{{
		kind = .Stroke_Path,
		path = raster.path_builder_as_path(&pb_line),
		ctm  = gfx.MATRIX_IDENTITY,
		stroke_style = raster.Stroke_Style{
			line_width   = 26.0,
			line_cap     = .Square,
			dash_pattern = dash_arr[:],
		},
		color      = {0, 0, 0, 1},
		blend_mode = .Normal,
	}}, raster.Band_Config{band_height = 8, thread_count = 2, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, e_esc, raster.Render_Error.None)
	ei := (16 * 32 + 16) * 4
	testing.expect_value(t, fb_esc.pixels[ei + 0], u8(0))
	testing.expect_value(t, fb_esc.pixels[ei + 1], u8(0))
	testing.expect_value(t, fb_esc.pixels[ei + 2], u8(0))

	// 4. tinta_diminuta (#120.5): 1600 adjacent 0.025x0.025 black rects tiling pixel [4..5) x [4..5) over red paper -> (0,0,0), zero red bleed!
	CW :: 64
	CH :: 32
	cmds_td := make([]raster.Render_Cmd, 1600)
	defer delete(cmds_td)
	for gy in 0..<40 {
		for gx in 0..<40 {
			cmds_td[gy * 40 + gx] = raster.Render_Cmd{
				kind       = .Fill_Path,
				path       = raster.path_builder_as_path(&pb_half_cell), // reused below only for length; build unit rect below
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = {0, 0, 0, 1},
				blend_mode = .Normal,
			}
		}
	}
	pb_unit1: raster.Path_Builder
	raster.path_builder_init(&pb_unit1)
	defer raster.path_builder_destroy(&pb_unit1)
	raster.path_rect(&pb_unit1, 0, 0, 1, 1)
	u1_p := raster.path_builder_as_path(&pb_unit1)
	for gy in 0..<40 {
		for gx in 0..<40 {
			cmds_td[gy * 40 + gx].path = u1_p
			cmds_td[gy * 40 + gx].ctm = scale_translate(
				0.025, 0.025,
				4.0 + f64(gx) * 0.025, 4.0 + f64(gy) * 0.025,
			)
		}
	}
	fb_td: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_td, CW, CH), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_td)

	_, etd := raster.render_bands_parallel(&fb_td, cmds_td, raster.Band_Config{
		band_height  = 8,
		thread_count = 2,
		clear_color  = {1, 0, 0, 1},
	})
	testing.expect_value(t, etd, raster.Render_Error.None)
	tdi := (4 * CW + 4) * 4
	testing.expect_value(t, fb_td.pixels[tdi + 0], u8(0))
	testing.expect_value(t, fb_td.pixels[tdi + 1], u8(0))
	testing.expect_value(t, fb_td.pixels[tdi + 2], u8(0))

	// 5. imagenes_finas (#120.5): 200 0.05px shading strips side-by-side over red paper (both has_shading_shape and clip+sh)
	fn_green :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		_ = in_vals
		out_vals[0], out_vals[1], out_vals[2] = 0.0, 1.0, 0.0
		return true
	}
	sh_green := raster.Shading_Desc{
		shading_type = .Axial,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_green,
		coords       = {0, 0, 64, 0, 0, 0},
		domain_1d    = {0, 1},
		extend       = {true, true},
	}

	cmds_if := make([dynamic]raster.Render_Cmd, 0, 200 + 800)
	defer delete(cmds_if)
	for i in 0..<200 {
		x0 := 10.0 + f64(i) * 0.05
		append(&cmds_if, raster.Render_Cmd{
			kind              = .Fill_Shading,
			path              = u1_p,
			rule              = .Non_Zero,
			ctm               = scale_translate(0.05, 16.0, x0, 0.0),
			color             = {0, 0, 0, 1},
			shading           = &sh_green,
			has_shading_shape = true,
			blend_mode        = .Normal,
		})
	}
	for i in 0..<200 {
		x0 := 30.0 + f64(i) * 0.05
		append(&cmds_if, raster.Render_Cmd{kind = .Save_State})
		append(&cmds_if, raster.Render_Cmd{
			kind = .Clip_Path, path = u1_p, rule = .Non_Zero,
			ctm  = scale_translate(0.05, 16.0, x0, 0.0),
		})
		append(&cmds_if, raster.Render_Cmd{
			kind = .Fill_Shading, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1},
			shading = &sh_green, has_shading_shape = false, blend_mode = .Normal,
		})
		append(&cmds_if, raster.Render_Cmd{kind = .Restore_State})
	}

	fb_if: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_if, CW, CH), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_if)

	_, eif := raster.render_bands_parallel(&fb_if, cmds_if[:], raster.Band_Config{
		band_height  = 8,
		thread_count = 2,
		clear_color  = {1, 0, 0, 1},
	})
	testing.expect_value(t, eif, raster.Render_Error.None)

	for px in 10..<20 {
		p1 := (8 * CW + px) * 4
		testing.expect_value(t, fb_if.pixels[p1 + 0], u8(0))
		testing.expect_value(t, fb_if.pixels[p1 + 1], u8(255))
	}
	for px in 30..<40 {
		p2 := (8 * CW + px) * 4
		testing.expect_value(t, fb_if.pixels[p2 + 0], u8(0))
		testing.expect_value(t, fb_if.pixels[p2 + 1], u8(255))
	}
}

@(test)
test_verifier_regressions_knockout_smask_and_pattern_blit :: proc(t: ^testing.T) {
	W :: 32
	H :: 32

	pb_full, pb_mid, pb_rect1, pb_poly, pb_stroke, pb_ais, pb_sh, pb_mix, pb_smwin: raster.Path_Builder
	raster.path_builder_init(&pb_full)
	raster.path_builder_init(&pb_mid)
	raster.path_builder_init(&pb_rect1)
	raster.path_builder_init(&pb_poly)
	raster.path_builder_init(&pb_stroke)
	raster.path_builder_init(&pb_ais)
	raster.path_builder_init(&pb_sh)
	raster.path_builder_init(&pb_mix)
	raster.path_builder_init(&pb_smwin)
	defer {
		raster.path_builder_destroy(&pb_full)
		raster.path_builder_destroy(&pb_mid)
		raster.path_builder_destroy(&pb_rect1)
		raster.path_builder_destroy(&pb_poly)
		raster.path_builder_destroy(&pb_stroke)
		raster.path_builder_destroy(&pb_ais)
		raster.path_builder_destroy(&pb_sh)
		raster.path_builder_destroy(&pb_mix)
		raster.path_builder_destroy(&pb_smwin)
	}

	raster.path_rect(&pb_full, 0, 0, 32, 32)
	raster.path_rect(&pb_mid, 8, 8, 16, 16)
	raster.path_rect(&pb_rect1, 4, 4, 4, 4)
	// Non-axis-aligned triangle covering (12, 6) so .Alpha sparse strip run path runs
	raster.path_move_to(&pb_poly, 10, 4)
	raster.path_line_to(&pb_poly, 18, 5)
	raster.path_line_to(&pb_poly, 12, 10)
	raster.path_close(&pb_poly)
	raster.path_move_to(&pb_stroke, 4, 14)
	raster.path_line_to(&pb_stroke, 28, 14)
	raster.path_rect(&pb_ais, 0, 20, 4, 4)
	raster.path_rect(&pb_sh, 4, 20, 4, 4)
	raster.path_rect(&pb_mix, 16, 20, 12, 8)
	raster.path_rect(&pb_smwin, 26, 26, 4, 4)

	// 1. Isolated + Knockout group over colored parent backdrop (ISO §11.4.4 / §11.4.6):
	//    initial_backdrop inside child must remain {0,0,0,0}, NOT copy page Cyan!
	fb1: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb1, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb1)

	cmds1 := []raster.Render_Cmd{
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_full), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 1, 1, 1}, blend_mode = .Normal,
		},
		{
			kind = .Begin_Group, isolated = true, knockout = true, group_alpha = 1.0, blend_mode = .Difference,
		},
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_full), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {1, 0, 0, 1}, blend_mode = .Normal,
		},
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_mid), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 1, 1, 0.5}, blend_mode = .Normal,
		},
		{kind = .End_Group},
	}
	_, e1 := raster.render_bands_parallel(&fb1, cmds1, raster.Band_Config{band_height = 8, thread_count = 2})
	testing.expect_value(t, e1, raster.Render_Error.None)

	// Inside [8..24)x[8..24): Difference((0,1,1), (0,1,1)@0.5) = (0, 0.5, 0.5) -> (~0, ~128, ~128)
	p1_in := (16 * W + 16) * 4
	testing.expect_value(t, fb1.pixels[p1_in + 0], u8(0))
	testing.expect(t, abs(int(fb1.pixels[p1_in + 1]) - 128) <= 2)
	testing.expect(t, abs(int(fb1.pixels[p1_in + 2]) - 128) <= 2)
	// Outside [8..24): Difference((0,1,1), (1,0,0)@1) = (255, 255, 255)
	p1_out := (2 * W + 2) * 4
	testing.expect_value(t, fb1.pixels[p1_out + 0], u8(255))
	testing.expect_value(t, fb1.pixels[p1_out + 1], u8(255))
	testing.expect_value(t, fb1.pixels[p1_out + 2], u8(255))

	// 2. Knockout + zero-opacity SMask (!alpha_is_shape) across rect, poly (.Alpha strip), stroke, and shading:
	fn_blue :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		_ = in_vals
		out_vals[0], out_vals[1], out_vals[2] = 0, 0, 1
		return true
	}
	sh_blue := raster.Shading_Desc{
		shading_type = .Axial,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_blue,
		coords       = {0, 0, 32, 0, 0, 0},
		domain_1d    = {0, 1},
		extend       = {true, true},
	}

	fb2: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb2, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb2)

	cmds2 := []raster.Render_Cmd{
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_full), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 1, 0, 1}, blend_mode = .Normal,
		},
		{kind = .Begin_Group, isolated = false, knockout = true, group_alpha = 1.0, blend_mode = .Normal},
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_full), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {1, 0, 0, 1}, blend_mode = .Normal,
		},
		// Const-only zero SMask
		{kind = .Begin_SMask, smask = gfx.Soft_Mask{kind = .Alpha}},
		{kind = .End_SMask},
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_rect1), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 1, 1}, blend_mode = .Normal,
		},
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_poly), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 1, 1}, blend_mode = .Normal,
		},
		{
			kind = .Stroke_Path, path = raster.path_builder_as_path(&pb_stroke),
			ctm = gfx.MATRIX_IDENTITY, stroke_style = raster.Stroke_Style{line_width = 4.0},
			color = {0, 0, 1, 1}, blend_mode = .Normal,
		},
		{
			kind = .Fill_Shading, path = raster.path_builder_as_path(&pb_sh), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, shading = &sh_blue,
			has_shading_shape = true, blend_mode = .Normal,
		},
		// With alpha_is_shape = true, zero opacity means zero shape -> leaves Red untouched!
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_ais), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 1, 1}, alpha_is_shape = true, blend_mode = .Normal,
		},
		// Partial SMask [26..30)x[26..30): outside window (18, 22) has outside_val=0 -> knocks out Red to Green; inside (27, 27) -> Blue
		{kind = .Begin_SMask, smask = gfx.Soft_Mask{kind = .Alpha}},
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_smwin), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, blend_mode = .Normal,
		},
		{kind = .End_SMask},
		{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_mix), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 1, 1}, blend_mode = .Normal,
		},
		{kind = .Clear_SMask},
		{kind = .End_Group},
	}
	_, e2 := raster.render_bands_parallel(&fb2, cmds2, raster.Band_Config{band_height = 8, thread_count = 2})
	testing.expect_value(t, e2, raster.Render_Error.None)

	check_green := [4][2]int{{6, 6}, {12, 6}, {16, 14}, {6, 22}}
	for pt in check_green {
		gi := (pt[1] * W + pt[0]) * 4
		testing.expect_value(t, fb2.pixels[gi + 0], u8(0))
		testing.expect_value(t, fb2.pixels[gi + 1], u8(255))
		testing.expect_value(t, fb2.pixels[gi + 2], u8(0))
	}
	ais_i := (22 * W + 2) * 4
	testing.expect_value(t, fb2.pixels[ais_i + 0], u8(255))
	testing.expect_value(t, fb2.pixels[ais_i + 1], u8(0))
	out_sm_i := (22 * W + 18) * 4
	testing.expect_value(t, fb2.pixels[out_sm_i + 0], u8(0))
	testing.expect_value(t, fb2.pixels[out_sm_i + 1], u8(255))
	in_sm_i := (27 * W + 27) * 4
	testing.expect_value(t, fb2.pixels[in_sm_i + 0], u8(0))
	testing.expect_value(t, fb2.pixels[in_sm_i + 2], u8(255))

	// 3. Fractional pattern cell [0.5, 16.5] with integer step 16 (cw=17 > int_sx=16):
	//    must NOT use destructive copy blit and clobber tile 0's right-edge pixel at x=16 / y=16!
	pb_cell, pb_cell_gap, pb_page64: raster.Path_Builder
	raster.path_builder_init(&pb_cell)
	raster.path_builder_init(&pb_cell_gap)
	raster.path_builder_init(&pb_page64)
	defer raster.path_builder_destroy(&pb_cell)
	defer raster.path_builder_destroy(&pb_cell_gap)
	defer raster.path_builder_destroy(&pb_page64)
	raster.path_rect(&pb_cell, 0.5, 0.5, 16.0, 16.0)
	raster.path_rect(&pb_cell_gap, 1.0, 1.0, 15.5, 15.5) // touches right/bottom x=16.5, leaves [16.5..17.0) transparent
	raster.path_rect(&pb_page64, 0, 0, 64, 64)

	pat_frac := raster.Tiling_Pattern_Desc{
		id          = 903,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = {0.5, 0.5, 16.5, 16.5},
		x_step      = 16.0,
		y_step      = 16.0,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = []raster.Render_Cmd{{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_cell), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, blend_mode = .Normal,
		}},
	}
	fb3: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb3, 64, 64), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb3)

	_, e3 := raster.render_bands_parallel(&fb3, []raster.Render_Cmd{{
		kind = .Fill_Pattern, path = raster.path_builder_as_path(&pb_page64), rule = .Non_Zero,
		ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, pattern = &pat_frac, blend_mode = .Normal,
	}}, raster.Band_Config{band_height = 16, thread_count = 2, clear_color = {1, 0, 0, 1}})
	testing.expect_value(t, e3, raster.Render_Error.None)

	// Adjacent [16.0, 16.5) + [16.5, 17.0) Over = 0.75 (Red ~64, NOT 0.25^2 double-clip ~143 or 255 crack)
	edge_px := (10 * 64 + 16) * 4
	testing.expect(t, abs(int(fb3.pixels[edge_px + 0]) - 64) <= 2)
	testing.expect_value(t, fb3.pixels[edge_px + 1], u8(0))

	// With left margin transparent at [16.5..17.0), tile 1 must NOT overwrite tile 0's [16.0..16.5) coverage (0.5 -> Red ~128, not 255!)
	pat_gap := raster.Tiling_Pattern_Desc{
		id          = 904,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = {0.5, 0.5, 16.5, 16.5},
		x_step      = 16.0,
		y_step      = 16.0,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = []raster.Render_Cmd{{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_cell_gap), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, blend_mode = .Normal,
		}},
	}
	fb4: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb4, 64, 64), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb4)

	_, e4 := raster.render_bands_parallel(&fb4, []raster.Render_Cmd{{
		kind = .Fill_Pattern, path = raster.path_builder_as_path(&pb_page64), rule = .Non_Zero,
		ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, pattern = &pat_gap, blend_mode = .Normal,
	}}, raster.Band_Config{band_height = 16, thread_count = 2, clear_color = {1, 0, 0, 1}})
	testing.expect_value(t, e4, raster.Render_Error.None)

	gap_x := (10 * 64 + 16) * 4
	gap_y := (16 * 64 + 10) * 4
	testing.expect(t, abs(int(fb4.pixels[gap_x + 0]) - 128) <= 2)
	testing.expect(t, abs(int(fb4.pixels[gap_y + 0]) - 128) <= 2)
}

@(test)
test_dod_render_soa_parallel_parity :: proc(t: ^testing.T) {
	W :: 64
	H :: 64

	pb_r, pb_c, pb_tri, pb_str, pb_sm, pb_pat: raster.Path_Builder
	raster.path_builder_init(&pb_r)
	raster.path_builder_init(&pb_c)
	raster.path_builder_init(&pb_tri)
	raster.path_builder_init(&pb_str)
	raster.path_builder_init(&pb_sm)
	raster.path_builder_init(&pb_pat)
	defer {
		raster.path_builder_destroy(&pb_r)
		raster.path_builder_destroy(&pb_c)
		raster.path_builder_destroy(&pb_tri)
		raster.path_builder_destroy(&pb_str)
		raster.path_builder_destroy(&pb_sm)
		raster.path_builder_destroy(&pb_pat)
	}

	raster.path_rect(&pb_r, 0, 0, 64, 64)
	raster.path_rect(&pb_c, 6, 6, 52, 52)
	raster.path_move_to(&pb_tri, 12, 8)
	raster.path_line_to(&pb_tri, 58, 30)
	raster.path_line_to(&pb_tri, 18, 56)
	raster.path_close(&pb_tri)
	raster.path_move_to(&pb_str, 8, 8)
	raster.path_line_to(&pb_str, 56, 56)
	raster.path_rect(&pb_sm, 16, 16, 32, 32)
	raster.path_rect(&pb_pat, 0, 0, 4, 4)

	pat := raster.Tiling_Pattern_Desc{
		id          = 951,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = {0, 0, 8, 8},
		x_step      = 8,
		y_step      = 8,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = []raster.Render_Cmd{{
			kind = .Fill_Path, path = raster.path_builder_as_path(&pb_pat), rule = .Non_Zero,
			ctm = gfx.MATRIX_IDENTITY, color = {0.2, 0.7, 0.3, 1}, blend_mode = .Normal,
		}},
	}

	fn_ax :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		t_v := in_vals[0]
		out_vals[0], out_vals[1], out_vals[2] = t_v, 0.3, 1.0 - t_v
		return true
	}
	sh := raster.Shading_Desc{
		shading_type = .Axial,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_ax,
		coords       = {0, 0, 64, 0, 0, 0},
		domain_1d    = {0, 1},
		extend       = {true, true},
	}

	cmds := []raster.Render_Cmd{
		{kind = .Save_State},
		{kind = .Clip_Path, path = raster.path_builder_as_path(&pb_c), rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY},
		{kind = .Fill_Path, path = raster.path_builder_as_path(&pb_r), rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0.9, 0.9, 0.85, 1}, blend_mode = .Normal},
		{kind = .Begin_SMask, smask = gfx.Soft_Mask{kind = .Alpha}},
		{kind = .Fill_Path, path = raster.path_builder_as_path(&pb_sm), rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 0.5}, blend_mode = .Normal},
		{kind = .End_SMask},
		{kind = .Begin_Group, isolated = true, knockout = false, group_alpha = 0.8, blend_mode = .Multiply},
		{kind = .Fill_Pattern, path = raster.path_builder_as_path(&pb_r), rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, pattern = &pat, blend_mode = .Normal},
		{kind = .Fill_Path, path = raster.path_builder_as_path(&pb_tri), rule = .Even_Odd, ctm = gfx.MATRIX_IDENTITY, color = {0.8, 0.2, 0.2, 0.6}, blend_mode = .Normal},
		{kind = .End_Group},
		{kind = .Clear_SMask},
		{kind = .Fill_Shading, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 0.4}, shading = &sh, blend_mode = .Normal},
		{kind = .Stroke_Path, path = raster.path_builder_as_path(&pb_str), ctm = gfx.MATRIX_IDENTITY, stroke_style = raster.Stroke_Style{line_width = 3.0, line_cap = .Round}, color = {0.1, 0.1, 0.9, 1}, blend_mode = .Normal},
		{kind = .Restore_State},
	}

	fb_aos, fb_soa: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_aos, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb_soa, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_aos)
	defer raster.framebuffer_destroy(&fb_soa)

	cfg := raster.Band_Config{band_height = 16, thread_count = 4, clear_color = {1, 1, 1, 1}}
	_, e_aos := raster.render_bands_parallel(&fb_aos, cmds, cfg)
	testing.expect_value(t, e_aos, raster.Render_Error.None)

	hot, cold := raster.render_cmds_to_soa(cmds)
	defer raster.hot_cmd_soa_destroy(&hot)
	defer raster.cold_cmd_payloads_destroy(&cold)

	testing.expect_value(t, hot.count, len(cmds))
	_, e_soa := raster.render_soa_parallel(&fb_soa, &hot, &cold, cfg)
	testing.expect_value(t, e_soa, raster.Render_Error.None)
	testing.expect(t, slice.equal(fb_aos.pixels, fb_soa.pixels))
}

@(test)
test_dod_malla_streaming_lattice_and_grid_fn :: proc(t: ^testing.T) {
	// 1. 3000 x 3000 Lattice_Gouraud mesh (9M vertices = 17,988,002 triangles, 63 MB packed stream)
	//    rendered cleanly via per-band streaming row-Y index (zero OOM / zero 14 GB triangle buffer!)
	GRID :: 3000
	BPV  :: 7 // 2x16-bit coords + 3x8-bit RGB
	total_bytes := GRID * GRID * BPV
	stream_buf := make([]u8, total_bytes)
	defer delete(stream_buf)

	for r in 0..<GRID {
		y_u16 := u16((r * 65535) / (GRID - 1))
		y_hi := u8(y_u16 >> 8)
		y_lo := u8(y_u16 & 0xFF)
		r_col := u8((r * 255) / (GRID - 1))
		row_off := r * GRID * BPV
		for c in 0..<GRID {
			x_u16 := u16((c * 65535) / (GRID - 1))
			off := row_off + c * BPV
			stream_buf[off + 0] = u8(x_u16 >> 8)
			stream_buf[off + 1] = u8(x_u16 & 0xFF)
			stream_buf[off + 2] = y_hi
			stream_buf[off + 3] = y_lo
			stream_buf[off + 4] = r_col
			stream_buf[off + 5] = u8((c * 255) / (GRID - 1))
			stream_buf[off + 6] = 128
		}
	}

	// Case A: full 1.33 px/cell density mapped [0..4000] rendered onto 512x128 crop window (no decimation!)
	sh_malla_full := raster.Shading_Desc{
		shading_type     = .Lattice_Gouraud,
		color_space      = &gfx.DEVICE_RGB_CS,
		bits_per_coord   = 16,
		bits_per_comp    = 8,
		vertices_per_row = GRID,
		decode           = {0, 4000, 0, 4000, 0, 1, 0, 1, 0, 1},
		stream_data      = stream_buf,
	}
	fb_full: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_full, 512, 128), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_full)

	t_m0 := time.now()
	_, ef := raster.render_bands_parallel(&fb_full, []raster.Render_Cmd{{
		kind = .Fill_Shading, shading = &sh_malla_full, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1},
	}}, raster.Band_Config{band_height = 32, thread_count = 4})
	ms_full := time.duration_milliseconds(time.since(t_m0))
	testing.expect_value(t, ef, raster.Render_Error.None)
	fmt.printf("[PERF] malla_3000x3000_fullres_crop (512x128, 4T, streamed): %.2f ms\n", ms_full)

	// At (400, 100): r ~ 100/4000*255=6, g ~ 400/4000*255=26, b ~ 128
	mf_i := (100 * 512 + 400) * 4
	testing.expect(t, abs(int(fb_full.pixels[mf_i + 0]) - 6) <= 2)
	testing.expect(t, abs(int(fb_full.pixels[mf_i + 1]) - 26) <= 2)
	testing.expect(t, abs(int(fb_full.pixels[mf_i + 2]) - 128) <= 2)

	// Case B: subpixel-dense 3000x3000 mapped [0..500] onto 500x500 (0.166 px/cell < 0.5 px -> decimated!)
	sh_malla_sub := sh_malla_full
	sh_malla_sub.decode = {0, 500, 0, 500, 0, 1, 0, 1, 0, 1}
	fb_sub: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_sub, 500, 500), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_sub)

	t_m1 := time.now()
	_, esub := raster.render_bands_parallel(&fb_sub, []raster.Render_Cmd{{
		kind = .Fill_Shading, shading = &sh_malla_sub, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1},
	}}, raster.Band_Config{band_height = 64, thread_count = 4})
	ms_sub := time.duration_milliseconds(time.since(t_m1))
	testing.expect_value(t, esub, raster.Render_Error.None)
	fmt.printf("[PERF] malla_3000x3000_subpixel_decimated (500x500, 4T): %.2f ms\n", ms_sub)

	// At (250, 250): ~50% x, 50% y -> (128, 128, 128)
	ms_i := (250 * 500 + 250) * 4
	testing.expect(t, abs(int(fb_sub.pixels[ms_i + 0]) - 128) <= 3)
	testing.expect(t, abs(int(fb_sub.pixels[ms_i + 1]) - 128) <= 3)
	testing.expect(t, abs(int(fb_sub.pixels[ms_i + 2]) - 128) <= 2)

	// 2. Grid_Shading_Fn (RAA hook on Type 1 Function shading) + fallback when returning false
	Grid_Test_Ctx :: struct {
		calls:       int,
		should_fail: bool,
	}
	test_grid_cb :: proc(
		x0, y0, x1, y1: int,
		band_y0_i: int,
		inv_dev_to_sh: gfx.Matrix_2D,
		domain_2d: [4]f64,
		n_cs: int,
		out_vals: []f64,
		out_hit: []bool,
		ctx: rawptr,
		scratch_alloc: mem.Allocator,
	) -> bool {
		_ = scratch_alloc
		gc := (^Grid_Test_Ctx)(ctx)
		gc.calls += 1
		if gc.should_fail {
			return false
		}
		rw := x1 - x0
		for row in y0..<y1 {
			py := f64(band_y0_i + row) + 0.5
			for px in x0..<x1 {
				px_c := f64(px) + 0.5
				u := inv_dev_to_sh.a * px_c + inv_dev_to_sh.c * py + inv_dev_to_sh.e
				v := inv_dev_to_sh.b * px_c + inv_dev_to_sh.d * py + inv_dev_to_sh.f
				gi := (row - y0) * rw + (px - x0)
				if u >= domain_2d[0] && u <= domain_2d[1] && v >= domain_2d[2] && v <= domain_2d[3] {
					out_vals[gi * n_cs + 0] = u / 32.0
					out_vals[gi * n_cs + 1] = v / 32.0
					out_vals[gi * n_cs + 2] = 0.5
					out_hit[gi] = true
				}
			}
		}
		return true
	}
	scalar_fallback_fn :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		out_vals[0] = in_vals[0] / 32.0
		out_vals[1] = in_vals[1] / 32.0
		out_vals[2] = 0.5
		return true
	}

	g_ctx := Grid_Test_Ctx{}
	sh_grid := raster.Shading_Desc{
		shading_type = .Function,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = scalar_fallback_fn,
		grid_fn      = test_grid_cb,
		fn_ctx       = &g_ctx,
		domain_2d    = {0, 32, 0, 32},
		sh_matrix    = gfx.MATRIX_IDENTITY,
		has_bbox     = true,
		bbox         = {4, 4, 28, 28},
	}

	fb_g, fb_fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_g, 32, 32), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb_fb, 32, 32), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_g)
	defer raster.framebuffer_destroy(&fb_fb)

	// 1 thread avoids data race on g_ctx.calls while testing grid_fn invocation + fallback parity
	_, eg1 := raster.render_bands_parallel(&fb_g, []raster.Render_Cmd{{
		kind = .Fill_Shading, shading = &sh_grid, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1},
	}}, raster.Band_Config{band_height = 8, thread_count = 1, clear_color = {1, 0, 0, 1}})
	testing.expect_value(t, eg1, raster.Render_Error.None)
	testing.expect(t, g_ctx.calls > 0)

	g_ctx.should_fail = true
	_, eg2 := raster.render_bands_parallel(&fb_fb, []raster.Render_Cmd{{
		kind = .Fill_Shading, shading = &sh_grid, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1},
	}}, raster.Band_Config{band_height = 8, thread_count = 1, clear_color = {1, 0, 0, 1}})
	testing.expect_value(t, eg2, raster.Render_Error.None)
	testing.expect(t, slice.equal(fb_g.pixels, fb_fb.pixels))
}

@(test)
test_dod_render_ledger_parallel_parity :: proc(t: ^testing.T) {
	W :: 64
	H :: 64

	// Build shared paths for AoS Render_Cmds
	pb_bg, pb_dash, pb_clip, pb_grp, pb_sm, pb_sh, pb_pat, pb_cell: raster.Path_Builder
	raster.path_builder_init(&pb_bg); defer raster.path_builder_destroy(&pb_bg)
	raster.path_rect(&pb_bg, 4, 4, 56, 56)
	p_bg := raster.path_builder_as_path(&pb_bg)

	raster.path_builder_init(&pb_dash); defer raster.path_builder_destroy(&pb_dash)
	raster.path_move_to(&pb_dash, 2, 10)
	raster.path_line_to(&pb_dash, 58, 46)
	p_dash := raster.path_builder_as_path(&pb_dash)

	raster.path_builder_init(&pb_clip); defer raster.path_builder_destroy(&pb_clip)
	raster.path_rect(&pb_clip, 8, 8, 40, 40)
	raster.path_rect(&pb_clip, 16, 16, 20, 20)
	p_clip := raster.path_builder_as_path(&pb_clip)

	raster.path_builder_init(&pb_grp); defer raster.path_builder_destroy(&pb_grp)
	raster.path_rect(&pb_grp, 12, 12, 36, 36)
	p_grp := raster.path_builder_as_path(&pb_grp)

	raster.path_builder_init(&pb_sm); defer raster.path_builder_destroy(&pb_sm)
	raster.path_rect(&pb_sm, 20, 20, 28, 28)
	p_sm := raster.path_builder_as_path(&pb_sm)

	raster.path_builder_init(&pb_sh); defer raster.path_builder_destroy(&pb_sh)
	raster.path_rect(&pb_sh, 30, 8, 26, 26)
	p_sh := raster.path_builder_as_path(&pb_sh)

	raster.path_builder_init(&pb_pat); defer raster.path_builder_destroy(&pb_pat)
	raster.path_rect(&pb_pat, 6, 34, 24, 24)
	p_pat := raster.path_builder_as_path(&pb_pat)

	raster.path_builder_init(&pb_cell); defer raster.path_builder_destroy(&pb_cell)
	raster.path_rect(&pb_cell, 0, 0, 4, 4)
	p_cell := raster.path_builder_as_path(&pb_cell)

	axial_fn := proc(in_vals: []f64, out_vals: []f64, ctx: rawptr) -> bool {
		t_v := clamp(in_vals[0], 0.0, 1.0)
		out_vals[0] = t_v
		out_vals[1] = 0.25
		out_vals[2] = 1.0 - t_v
		return true
	}
	sh := raster.Shading_Desc{
		shading_type = .Axial,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = axial_fn,
		coords       = {30, 8, 56, 34, 0, 0},
		domain_1d    = {0, 1},
		extend       = {true, true},
	}

	cell_cmds := []raster.Render_Cmd{{
		kind  = .Fill_Path,
		path  = p_cell,
		rule  = .Non_Zero,
		ctm   = gfx.MATRIX_IDENTITY,
		color = {0.1, 0.8, 0.3, 1.0},
	}}
	pat := raster.Tiling_Pattern_Desc{
		id         = 99,
		paint_type = .Colored,
		tiling_type = 1,
		bbox       = {0, 0, 8, 8},
		x_step     = 8,
		y_step     = 8,
		pat_matrix = gfx.MATRIX_IDENTITY,
		cmds       = cell_cmds,
	}

	dashes := []f64{6.0, 3.0}
	ctm_shift := gfx.Matrix_2D{1, 0, 0, 1, 2, -1}

	aos_cmds := []raster.Render_Cmd{
		// 1. Clipped Even-Odd fill inside Save/Restore
		{kind = .Save_State},
		{kind = .Clip_Path, path = p_clip, rule = .Even_Odd, ctm = gfx.MATRIX_IDENTITY},
		{kind = .Fill_Path, path = p_bg, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0.8, 0.2, 0.1, 0.9}},
		{kind = .Restore_State},
		// 2. Dashed stroke with non-identity CTM
		{
			kind  = .Stroke_Path,
			path  = p_dash,
			ctm   = ctm_shift,
			color = {0.1, 0.2, 0.9, 1.0},
			stroke_style = {
				line_width   = 3.0,
				line_cap     = .Round,
				line_join    = .Bevel,
				dash_pattern = dashes,
				dash_phase   = 1.5,
			},
		},
		// 3. Isolated knockout transparency group
		{kind = .Begin_Group, isolated = true, knockout = true, group_alpha = 0.65, blend_mode = .Multiply},
		{kind = .Fill_Path, path = p_grp, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0.2, 0.7, 0.5, 1.0}},
		{kind = .End_Group},
		// 4. Alpha Soft Mask
		{kind = .Begin_SMask, smask = gfx.Soft_Mask{kind = .Alpha}},
		{kind = .Fill_Path, path = p_sm, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {1, 1, 1, 0.5}},
		{kind = .End_SMask},
		{kind = .Fill_Path, path = p_bg, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0.9, 0.9, 0.1, 1.0}},
		{kind = .Clear_SMask},
		// 5. Type 2 Axial Shading with shape clip
		{
			kind                  = .Fill_Shading,
			path                  = p_sh,
			rule                  = .Non_Zero,
			ctm                   = gfx.MATRIX_IDENTITY,
			color                 = {0, 0, 0, 1},
			shading               = &sh,
			has_shading_shape     = true,
			has_pattern_base_ctm  = true,
			pattern_base_ctm      = gfx.MATRIX_IDENTITY,
		},
		// 6. Tiling pattern fill
		{
			kind                 = .Fill_Pattern,
			path                 = p_pat,
			rule                 = .Non_Zero,
			ctm                  = gfx.MATRIX_IDENTITY,
			color                = {0, 0, 0, 1},
			pattern              = &pat,
			has_pattern_base_ctm = true,
			pattern_base_ctm     = gfx.MATRIX_IDENTITY,
		},
	}

	// Build equivalent Display_Ledger
	arena: common.Page_IR_Arena
	testing.expect(t, common.page_ir_arena_init(&arena, 4 * 1024 * 1024) == nil)
	defer common.page_ir_arena_destroy(&arena)

	ledger: ir.Display_Ledger
	testing.expect_value(t, ir.ledger_init(&ledger, &arena, common.Rect{0, 0, f64(W), f64(H)}, tile_height = 16, skip_tile_bucketing = true), ir.IR_Error.None)

	add_ir_path :: proc(l: ^ir.Display_Ledger, verbs: []ir.Path_Verb, pts: []common.Vec2, bb: common.Rect) -> u32 {
		id, err := ir.ledger_add_path(l, verbs, pts, bb)
		assert(err == .None)
		return id
	}
	ir_bg := add_ir_path(&ledger, []ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}, []common.Vec2{{4, 4}, {60, 4}, {60, 60}, {4, 60}}, {4, 4, 60, 60})
	ir_dash := add_ir_path(&ledger, []ir.Path_Verb{.Move_To, .Line_To}, []common.Vec2{{2, 10}, {58, 46}}, {2, 10, 58, 46})
	ir_clip := add_ir_path(
		&ledger,
		[]ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close, .Move_To, .Line_To, .Line_To, .Line_To, .Close},
		[]common.Vec2{{8, 8}, {48, 8}, {48, 48}, {8, 48}, {16, 16}, {36, 16}, {36, 36}, {16, 36}},
		{8, 8, 48, 48},
	)
	ir_grp := add_ir_path(&ledger, []ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}, []common.Vec2{{12, 12}, {48, 12}, {48, 48}, {12, 48}}, {12, 12, 48, 48})
	ir_sm := add_ir_path(&ledger, []ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}, []common.Vec2{{20, 20}, {48, 20}, {48, 48}, {20, 48}}, {20, 20, 48, 48})
	ir_sh := add_ir_path(&ledger, []ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}, []common.Vec2{{30, 8}, {56, 8}, {56, 34}, {30, 34}}, {30, 8, 56, 34})
	ir_pat := add_ir_path(&ledger, []ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}, []common.Vec2{{6, 34}, {30, 34}, {30, 58}, {6, 58}}, {6, 34, 30, 58})

	cid_shift, cerr_s := ir.ledger_add_ctm(&ledger, common.Matrix{1, 0, 0, 1, 2, -1})
	testing.expect_value(t, cerr_s, ir.IR_Error.None)

	st_bg, _ := ir.ledger_add_style(&ledger, ir.Style_Input{fill_color = {0.8, 0.2, 0.1, 0.9}})
	st_dash, _ := ir.ledger_add_style(&ledger, ir.Style_Input{
		stroke_color = {0.1, 0.2, 0.9, 1.0},
		line_width   = 3.0,
		line_cap     = .Round,
		line_join    = .Bevel,
		dashes       = dashes,
		dash_offset  = 1.5,
	})
	st_grp, _ := ir.ledger_add_style(&ledger, ir.Style_Input{fill_color = {0.2, 0.7, 0.5, 1.0}})
	st_sm_fill, _ := ir.ledger_add_style(&ledger, ir.Style_Input{fill_color = {1, 1, 1, 0.5}})
	st_sm_use, _ := ir.ledger_add_style(&ledger, ir.Style_Input{fill_color = {0.9, 0.9, 0.1, 1.0}})
	st_black, _ := ir.ledger_add_style(&ledger, ir.Style_Input{fill_color = {0, 0, 0, 1}})

	grp_id, _ := ir.ledger_add_group(&ledger, ir.Group_Desc{
		isolated   = true,
		knockout   = true,
		alpha      = 0.65,
		blend_mode = .Multiply,
		bbox       = {0, 0, f64(W), f64(H)},
	})
	sm_id, _ := ir.ledger_add_smask(&ledger, ir.SMask_Desc{kind = .Alpha})
	sh_id, _ := ir.ledger_add_shading_draw(&ledger, ir.Shading_Draw_Desc{
		shading_ptr          = &sh,
		path_id              = ir_sh,
		has_shape            = true,
		rule                 = .Non_Zero,
		has_pattern_base_ctm = true,
		pattern_base_ctm     = common.MATRIX_IDENTITY,
	})
	pat_id, _ := ir.ledger_add_pattern_draw(&ledger, ir.Pattern_Draw_Desc{
		pattern_ptr  = &pat,
		path_id      = ir_pat,
		rule         = .Non_Zero,
		has_base_ctm = true,
		base_ctm     = common.MATRIX_IDENTITY,
	})

	clip_id, _ := ir.ledger_push_clip(&ledger, ir.CLIP_NONE, ir_clip, .Even_Odd, {8, 8, 48, 48})

	// Emit identical sequence into ledger
	_, _, _ = ir.ledger_emit_save_state(&ledger)
	_, _, _ = ir.ledger_emit_clip_path(&ledger, clip_id, {8, 8, 48, 48}, ir.CTM_IDENTITY)
	_, _, _ = ir.ledger_add_primitive(&ledger, .Path_Fill, {4, 4, 60, 60}, ir_bg, ir.CLIP_NONE, st_bg)
	_, _, _ = ir.ledger_emit_restore_state(&ledger)

	_, _, _ = ir.ledger_add_primitive(&ledger, .Path_Stroke, {0, 0, f64(W), f64(H)}, ir_dash, ir.CLIP_NONE, st_dash, ir.SEMANTIC_NONE, {}, cid_shift)

	_, _, _ = ir.ledger_emit_group_begin(&ledger, grp_id)
	_, _, _ = ir.ledger_add_primitive(&ledger, .Path_Fill, {12, 12, 48, 48}, ir_grp, ir.CLIP_NONE, st_grp)
	_, _, _ = ir.ledger_emit_group_end(&ledger, grp_id)

	_, _, _ = ir.ledger_emit_smask_begin(&ledger, sm_id)
	_, _, _ = ir.ledger_add_primitive(&ledger, .Path_Fill, {20, 20, 48, 48}, ir_sm, ir.CLIP_NONE, st_sm_fill)
	_, _, _ = ir.ledger_emit_smask_end(&ledger)
	_, _, _ = ir.ledger_add_primitive(&ledger, .Path_Fill, {4, 4, 60, 60}, ir_bg, ir.CLIP_NONE, st_sm_use)
	_, _, _ = ir.ledger_emit_smask_clear(&ledger)

	_, _, _ = ir.ledger_add_primitive(&ledger, .Shading, {30, 8, 56, 34}, sh_id, ir.CLIP_NONE, st_black)
	_, _, _ = ir.ledger_add_primitive(&ledger, .Fill_Pattern, {6, 34, 30, 58}, pat_id, ir.CLIP_NONE, st_black)

	fb_aos, fb_led: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_aos, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb_led, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_aos)
	defer raster.framebuffer_destroy(&fb_led)

	cfg := raster.Band_Config{band_height = 16, thread_count = 2, clear_color = {1, 1, 1, 1}}
	_, ea := raster.render_bands_parallel(&fb_aos, aos_cmds, cfg)
	_, el := raster.render_ledger_parallel(&fb_led, &ledger, cfg)
	testing.expect_value(t, ea, raster.Render_Error.None)
	testing.expect_value(t, el, raster.Render_Error.None)
	testing.expect(t, slice.equal(fb_aos.pixels, fb_led.pixels))
}

@(test)
test_conformance_knockout_aislado_pattern :: proc(t: ^testing.T) {
	W :: 64
	H :: 64
	pb_bg, pb_quad, pb_cell: raster.Path_Builder
	raster.path_builder_init(&pb_bg); defer raster.path_builder_destroy(&pb_bg)
	raster.path_rect(&pb_bg, 0, 0, 64, 64)
	p_bg := raster.path_builder_as_path(&pb_bg)

	raster.path_builder_init(&pb_quad); defer raster.path_builder_destroy(&pb_quad)
	raster.path_rect(&pb_quad, 16, 16, 32, 32)
	p_quad := raster.path_builder_as_path(&pb_quad)

	raster.path_builder_init(&pb_cell); defer raster.path_builder_destroy(&pb_cell)
	raster.path_rect(&pb_cell, 0, 0, 8, 8)
	p_cell := raster.path_builder_as_path(&pb_cell)

	cell_cmds := []raster.Render_Cmd{{
		kind  = .Fill_Path,
		path  = p_cell,
		rule  = .Non_Zero,
		ctm   = gfx.MATRIX_IDENTITY,
		color = {0, 1, 0, 1},
	}}
	pat := raster.Tiling_Pattern_Desc{
		id          = 171,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = {0, 0, 8, 8},
		x_step      = 8,
		y_step      = 8,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = cell_cmds,
	}

	cmds := []raster.Render_Cmd{
		// Outer knockout group K
		{kind = .Begin_Group, isolated = false, knockout = true, group_alpha = 1.0, blend_mode = .Normal},
		{kind = .Fill_Path, path = p_bg, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 1, 1}},
		// Inner isolated group N inside knockout group K -> track_shape = true
		{kind = .Begin_Group, isolated = true, knockout = false, group_alpha = 1.0, blend_mode = .Normal},
		{
			kind                 = .Fill_Pattern,
			path                 = p_quad,
			rule                 = .Non_Zero,
			ctm                  = gfx.MATRIX_IDENTITY,
			color                = {0, 0, 0, 1},
			pattern              = &pat,
			has_pattern_base_ctm = true,
			pattern_base_ctm     = gfx.MATRIX_IDENTITY,
		},
		{kind = .End_Group},
		{kind = .End_Group},
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{
		band_height  = 16,
		thread_count = 2,
		clear_color  = {1, 1, 1, 1},
	})
	testing.expect_value(t, err, raster.Render_Error.None)

	// Inside pattern quadrant (32, 32): must be green (not knocked-out blue)
	in_off := (32 * W + 32) * 4
	testing.expect(t, fb.pixels[in_off + 1] > 240 && fb.pixels[in_off + 2] < 15)
	// Outside pattern quadrant (8, 8): must be blue
	out_off := (8 * W + 8) * 4
	testing.expect(t, fb.pixels[out_off + 2] > 240 && fb.pixels[out_off + 1] < 15)
}

@(test)
test_conformance_smask_bc_luminosity_unpainted_and_empty :: proc(t: ^testing.T) {
	W :: 64
	H :: 64
	pb_left, pb_full: raster.Path_Builder
	raster.path_builder_init(&pb_left); defer raster.path_builder_destroy(&pb_left)
	raster.path_rect(&pb_left, 0, 0, 32, 64)
	p_left := raster.path_builder_as_path(&pb_left)

	raster.path_builder_init(&pb_full); defer raster.path_builder_destroy(&pb_full)
	raster.path_rect(&pb_full, 0, 0, 64, 64)
	p_full := raster.path_builder_as_path(&pb_full)

	sm_bc := gfx.Soft_Mask{kind = .Luminosity, has_bc = true, bc = {1, 1, 1}}

	// Case A: half-painted black inside Luminosity + BC=[1,1,1]
	cmds_half := []raster.Render_Cmd{
		{kind = .Begin_SMask, smask = sm_bc},
		{kind = .Fill_Path, path = p_left, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}},
		{kind = .End_SMask},
		{kind = .Fill_Path, path = p_full, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0, 1, 0, 1}},
		{kind = .Clear_SMask},
	}
	fb_a: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_a, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_a)

	_, ea := raster.render_bands_parallel(&fb_a, cmds_half, raster.Band_Config{
		band_height  = 16,
		thread_count = 2,
		clear_color  = {1, 0, 0, 1},
	})
	testing.expect_value(t, ea, raster.Render_Error.None)
	// Left half (16, 32): masked by black (lum=0) -> red paper
	l_off := (32 * W + 16) * 4
	testing.expect(t, fb_a.pixels[l_off + 0] > 240 && fb_a.pixels[l_off + 1] < 15)
	// Right half (48, 32): unpainted -> BC [1,1,1] (lum=1) -> green foreground
	r_off := (32 * W + 48) * 4
	testing.expect(t, fb_a.pixels[r_off + 1] > 240 && fb_a.pixels[r_off + 0] < 15)

	// Case B: empty SMask sub-draws with BC=[1,1,1] -> full green
	cmds_empty := []raster.Render_Cmd{
		{kind = .Begin_SMask, smask = sm_bc},
		{kind = .End_SMask},
		{kind = .Fill_Path, path = p_full, rule = .Non_Zero, ctm = gfx.MATRIX_IDENTITY, color = {0, 1, 0, 1}},
		{kind = .Clear_SMask},
	}
	fb_b: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_b, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_b)

	_, eb := raster.render_bands_parallel(&fb_b, cmds_empty, raster.Band_Config{
		band_height  = 16,
		thread_count = 2,
		clear_color  = {1, 0, 0, 1},
	})
	testing.expect_value(t, eb, raster.Render_Error.None)
	b_off := (32 * W + 48) * 4
	testing.expect(t, fb_b.pixels[b_off + 1] > 240 && fb_b.pixels[b_off + 0] < 15)
}

@(test)
test_conformance_imagenes_finas_function_shading_conflate :: proc(t: ^testing.T) {
	W :: 64
	H :: 16
	pb_unit: raster.Path_Builder
	raster.path_builder_init(&pb_unit); defer raster.path_builder_destroy(&pb_unit)
	raster.path_rect(&pb_unit, 0, 0, 1, 1)
	u1_p := raster.path_builder_as_path(&pb_unit)

	fn_green :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		_ = in_vals
		out_vals[0], out_vals[1], out_vals[2] = 0.0, 1.0, 0.0
		return true
	}
	sh_fn := raster.Shading_Desc{
		shading_type = .Function,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_green,
		domain_2d    = {0, 1, 0, 1},
		sh_matrix    = gfx.MATRIX_IDENTITY,
	}

	cmds := make([dynamic]raster.Render_Cmd, 0, 200)
	defer delete(cmds)
	for i in 0..<200 {
		x0 := 10.0 + f64(i) * 0.05
		ctm := scale_translate(0.05, 16.0, x0, 0.0)
		append(&cmds, raster.Render_Cmd{
			kind                 = .Fill_Shading,
			path                 = u1_p,
			rule                 = .Non_Zero,
			ctm                  = ctm,
			color                = {0, 0, 0, 1},
			shading              = &sh_fn,
			has_shading_shape    = true,
			has_pattern_base_ctm = true,
			pattern_base_ctm     = ctm,
			blend_mode           = .Normal,
		})
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	_, err := raster.render_bands_parallel(&fb, cmds[:], raster.Band_Config{
		band_height  = 8,
		thread_count = 2,
		clear_color  = {1, 0, 0, 1},
	})
	testing.expect_value(t, err, raster.Render_Error.None)

	for px in 10..<20 {
		off := (8 * W + px) * 4
		testing.expect(t, fb.pixels[off + 1] == 255 && fb.pixels[off + 0] == 0)
	}
}

@(test)
test_conformance_union_inglete_and_inglete_largo :: proc(t: ^testing.T) {
	W :: 200
	H :: 200
	ctm_pdf := gfx.Matrix_2D{1, 0, 0, -1, 0, f64(H)}

	// 1. union_inglete: 824w 10M miter from (-250, -250) reaches (100, 100)
	pb_mit: raster.Path_Builder
	raster.path_builder_init(&pb_mit); defer raster.path_builder_destroy(&pb_mit)
	raster.path_move_to(&pb_mit, -450, -250)
	raster.path_line_to(&pb_mit, -250, -250)
	raster.path_line_to(&pb_mit, -250, -450)
	p_mit := raster.path_builder_as_path(&pb_mit)

	fb_m: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_m, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_m)

	_, em := raster.render_bands_parallel(&fb_m, []raster.Render_Cmd{{
		kind = .Stroke_Path,
		path = p_mit,
		ctm  = ctm_pdf,
		color = {60.0 / 255.0, 40.0 / 255.0, 160.0 / 255.0, 1.0},
		stroke_style = {line_width = 824.0, line_cap = .Butt, line_join = .Miter, miter_limit = 10.0},
	}}, raster.Band_Config{band_height = 64, thread_count = 2, clear_color = {220.0 / 255.0, 220.0 / 255.0, 60.0 / 255.0, 1.0}})
	testing.expect_value(t, em, raster.Render_Error.None)
	cm := (100 * W + 100) * 4
	testing.expect(t, fb_m.pixels[cm + 0] < 70 && fb_m.pixels[cm + 2] > 150)

	// 2. inglete_largo: _IL_RAZON=300, 160w; M=600 draws miter across center, M=150 bevels off-page
	il_razon :: 300.0
	dx :: 2000.0
	dy := dx * 0.00333335185199 // tan(asin(1/300))
	pb_il: raster.Path_Builder
	raster.path_builder_init(&pb_il); defer raster.path_builder_destroy(&pb_il)
	raster.path_move_to(&pb_il, -60 - dx, 100 + dy)
	raster.path_line_to(&pb_il, -60, 100)
	raster.path_line_to(&pb_il, -60 - dx, 100 - dy)
	p_il := raster.path_builder_as_path(&pb_il)

	fb_il: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb_il, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb_il)

	_, eil := raster.render_bands_parallel(&fb_il, []raster.Render_Cmd{
		{
			kind = .Stroke_Path, path = p_il, ctm = ctm_pdf,
			color = {150.0 / 255.0, 40.0 / 255.0, 130.0 / 255.0, 1.0},
			stroke_style = {line_width = 160.0, line_cap = .Butt, line_join = .Miter, miter_limit = 2.0 * il_razon},
		},
		{
			kind = .Stroke_Path, path = p_il, ctm = ctm_pdf,
			color = {20.0 / 255.0, 200.0 / 255.0, 20.0 / 255.0, 1.0},
			stroke_style = {line_width = 160.0, line_cap = .Butt, line_join = .Miter, miter_limit = 0.5 * il_razon},
		},
	}, raster.Band_Config{band_height = 64, thread_count = 2, clear_color = {220.0 / 255.0, 230.0 / 255.0, 90.0 / 255.0, 1.0}})
	testing.expect_value(t, eil, raster.Render_Error.None)
	cil := (100 * W + 100) * 4
	testing.expect(t, fb_il.pixels[cil + 0] > 140 && fb_il.pixels[cil + 1] < 50 && fb_il.pixels[cil + 2] > 120)
}

@(test)
test_conformance_smask_bc_via_ledger :: proc(t: ^testing.T) {
	W :: 200
	H :: 200
	arena: common.Page_IR_Arena
	testing.expect(t, common.page_ir_arena_init(&arena, 2 * 1024 * 1024) == nil)
	defer common.page_ir_arena_destroy(&arena)

	ledger: ir.Display_Ledger
	testing.expect_value(t, ir.ledger_init(&ledger, &arena, common.Rect{0, 0, f64(W), f64(H)}, tile_height = 64, skip_tile_bucketing = true), ir.IR_Error.None)

	p_full, _ := ir.ledger_add_path(&ledger, []ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}, []common.Vec2{{0, 0}, {200, 0}, {200, 200}, {0, 200}}, {0, 0, 200, 200})
	p_half, _ := ir.ledger_add_path(&ledger, []ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}, []common.Vec2{{0, 0}, {100, 0}, {100, 200}, {0, 200}}, {0, 0, 100, 200})
	st_bg, _ := ir.ledger_add_style(&ledger, ir.Style_Input{fill_color = {200.0 / 255.0, 40.0 / 255.0, 40.0 / 255.0, 1}})
	st_blk, _ := ir.ledger_add_style(&ledger, ir.Style_Input{fill_color = {0, 0, 0, 1}})
	st_obj, _ := ir.ledger_add_style(&ledger, ir.Style_Input{fill_color = {40.0 / 255.0, 200.0 / 255.0, 220.0 / 255.0, 1}})
	sm_id, _ := ir.ledger_add_smask(&ledger, ir.SMask_Desc{kind = .Luminosity, has_bc = true, bc = {1, 1, 1}})
	clip_full, _ := ir.ledger_push_clip(&ledger, ir.CLIP_NONE, p_full, .Non_Zero, {0, 0, 200, 200})

	_, _, _ = ir.ledger_add_primitive(&ledger, .Path_Fill, {0, 0, 200, 200}, p_full, ir.CLIP_NONE, st_bg)
	_, _, _ = ir.ledger_emit_smask_begin(&ledger, sm_id)
	_, _, _ = ir.ledger_emit_save_state(&ledger)
	_, _, _ = ir.ledger_emit_clip_path(&ledger, clip_full, {0, 0, 200, 200}, ir.CTM_IDENTITY)
	_, _, _ = ir.ledger_add_primitive(&ledger, .Path_Fill, {0, 0, 100, 200}, p_half, ir.CLIP_NONE, st_blk)
	_, _, _ = ir.ledger_emit_restore_state(&ledger)
	_, _, _ = ir.ledger_emit_smask_end(&ledger)
	_, _, _ = ir.ledger_add_primitive(&ledger, .Path_Fill, {0, 0, 200, 200}, p_full, ir.CLIP_NONE, st_obj)

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	_, err := raster.render_ledger_parallel(&fb, &ledger, raster.Band_Config{band_height = 64, thread_count = 2, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err, raster.Render_Error.None)
	l_off := (100 * W + 50) * 4
	r_off := (100 * W + 150) * 4
	testing.expect(t, fb.pixels[l_off + 0] > 190 && fb.pixels[l_off + 1] < 50)
	testing.expect(t, fb.pixels[r_off + 1] > 190 && fb.pixels[r_off + 2] > 210)
}

@(test)
test_hostil_trazos_anchos_40k_wide_strokes :: proc(t: ^testing.T) {
	W :: 500
	H :: 500
	pb: raster.Path_Builder
	raster.path_builder_init(&pb); defer raster.path_builder_destroy(&pb)
	raster.path_move_to(&pb, 0, 0)
	raster.path_line_to(&pb, 500, 500)
	p := raster.path_builder_as_path(&pb)

	N :: 40_000
	cmds := make([]raster.Render_Cmd, N)
	defer delete(cmds)
	for i in 0..<N {
		cmds[i] = raster.Render_Cmd{
			kind         = .Stroke_Path,
			path         = p,
			ctm          = gfx.MATRIX_IDENTITY,
			color        = {1, 0, 0, 0.002},
			stroke_style = {line_width = 150, line_cap = .Butt, line_join = .Miter, miter_limit = 10},
			blend_mode   = .Normal,
		}
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	t0 := time.now()
	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{band_height = 64, thread_count = 4, clear_color = {1, 1, 1, 1}})
	ms := time.duration_milliseconds(time.since(t0))
	fmt.printf("[PERF] trazos_anchos (40,000 x 150w CA=0.002, 500x500, 4T): %.2f ms\n", ms)
	testing.expect_value(t, err, raster.Render_Error.None)
	c := (250 * W + 250) * 4
	testing.expect(t, fb.pixels[c + 0] > 240 && fb.pixels[c + 1] < 5 && fb.pixels[c + 2] < 5)
}

@(test)
test_babel_deep_42_level_nested_pattern :: proc(t: ^testing.T) {
	W :: 32
	H :: 32
	pb: raster.Path_Builder
	raster.path_builder_init(&pb); defer raster.path_builder_destroy(&pb)
	raster.path_rect(&pb, 0, 0, 1, 1)
	p_unit := raster.path_builder_as_path(&pb)

	pb_full: raster.Path_Builder
	raster.path_builder_init(&pb_full); defer raster.path_builder_destroy(&pb_full)
	raster.path_rect(&pb_full, 0, 0, f64(W), f64(H))
	p_full := raster.path_builder_as_path(&pb_full)

	// 42-level nested subpixel pattern chain (scale 1e-42 at leaf)
	LEVELS :: 42
	pats := make([]raster.Tiling_Pattern_Desc, LEVELS)
	defer delete(pats)
	cmds_storage := make([][1]raster.Render_Cmd, LEVELS)
	defer delete(cmds_storage)

	// Leaf (level 0): solid green 1x1 cell scaled to 1e-42
	leaf_s := 1e-42
	pb_leaf: raster.Path_Builder
	raster.path_builder_init(&pb_leaf); defer raster.path_builder_destroy(&pb_leaf)
	raster.path_rect(&pb_leaf, 0, 0, leaf_s, leaf_s)
	p_leaf := raster.path_builder_as_path(&pb_leaf)

	cmds_storage[0][0] = raster.Render_Cmd{
		kind  = .Fill_Path,
		path  = p_leaf,
		rule  = .Non_Zero,
		ctm   = gfx.MATRIX_IDENTITY,
		color = {0, 1, 0, 1},
	}
	pats[0] = raster.Tiling_Pattern_Desc{
		id          = 1000,
		paint_type  = .Colored,
		tiling_type = 1,
		bbox        = {0, 0, leaf_s, leaf_s},
		x_step      = leaf_s,
		y_step      = leaf_s,
		pat_matrix  = gfx.MATRIX_IDENTITY,
		cmds        = cmds_storage[0][:],
	}

	for lvl in 1..<LEVELS {
		cmds_storage[lvl][0] = raster.Render_Cmd{
			kind                 = .Fill_Pattern,
			path                 = p_unit,
			rule                 = .Non_Zero,
			ctm                  = gfx.MATRIX_IDENTITY,
			color                = {0, 0, 0, 1},
			pattern              = &pats[lvl - 1],
			has_pattern_base_ctm = true,
			pattern_base_ctm     = gfx.MATRIX_IDENTITY,
		}
		pats[lvl] = raster.Tiling_Pattern_Desc{
			id          = u64(1000 + lvl),
			paint_type  = .Colored,
			tiling_type = 1,
			bbox        = {0, 0, 1, 1},
			x_step      = 1,
			y_step      = 1,
			pat_matrix  = scale_translate(0.1, 0.1, 0, 0),
			cmds        = cmds_storage[lvl][:],
		}
	}

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	_, err := raster.render_bands_parallel(&fb, []raster.Render_Cmd{{
		kind                 = .Fill_Pattern,
		path                 = p_full,
		rule                 = .Non_Zero,
		ctm                  = gfx.MATRIX_IDENTITY,
		color                = {0, 0, 0, 1},
		pattern              = &pats[LEVELS - 1],
		has_pattern_base_ctm = true,
		pattern_base_ctm     = gfx.MATRIX_IDENTITY,
	}}, raster.Band_Config{band_height = 16, thread_count = 2, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err, raster.Render_Error.None)
	c := (16 * W + 16) * 4
	testing.expect(t, fb.pixels[c + 1] > 240 && fb.pixels[c + 0] < 15 && fb.pixels[c + 2] < 15)
}

@(test)
test_abismo_large_dashed_subpath_band_culled :: proc(t: ^testing.T) {
	W :: 64
	H :: 64
	// Huge dashed rectangle: total perimeter > 100,000 * period (would hit MAX_DASH_SEGMENTS),
	// but only 2 vertical edges pass through [0..64, 0..64], so dashes MUST remain visible (not solid).
	pb: raster.Path_Builder
	raster.path_builder_init(&pb); defer raster.path_builder_destroy(&pb)
	raster.path_move_to(&pb, 16, 10)
	raster.path_line_to(&pb, 16, 1_500_000)
	raster.path_line_to(&pb, 48, 1_500_000)
	raster.path_line_to(&pb, 48, 10)
	p := raster.path_builder_as_path(&pb)

	dashes := []f64{8.0, 8.0}
	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	_, err := raster.render_bands_parallel(&fb, []raster.Render_Cmd{{
		kind  = .Stroke_Path,
		path  = p,
		ctm   = gfx.MATRIX_IDENTITY,
		color = {0, 0, 1, 1},
		stroke_style = {line_width = 4.0, line_cap = .Butt, line_join = .Miter, miter_limit = 10, dash_pattern = dashes, dash_phase = 0},
	}}, raster.Band_Config{band_height = 32, thread_count = 2, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err, raster.Render_Error.None)

	// y=14 is inside first ON dash [10..18] -> blue
	on_off := (14 * W + 16) * 4
	testing.expect(t, fb.pixels[on_off + 2] > 240 && fb.pixels[on_off + 0] < 15)
	// y=22 is inside first OFF gap [18..26] -> white paper (not solid fallback!)
	off_off := (22 * W + 16) * 4
	testing.expect(t, fb.pixels[off_off + 0] > 240 && fb.pixels[off_off + 1] > 240 && fb.pixels[off_off + 2] > 240)
}
