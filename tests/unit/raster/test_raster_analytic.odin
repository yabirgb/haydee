package test_raster

import "core:math"
import "core:testing"
import gfx "../../../src/gfx"
import raster "../../../src/raster"

@(test)
test_nonzero_vs_evenodd_and_subpixel_area :: proc(t: ^testing.T) {
	// Nested same-winding squares: outer [2,14)x[2,14), inner [5,11)x[5,11)
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)
	raster.path_rect(&pb, 2, 2, 12, 12)
	raster.path_rect(&pb, 5, 5, 6, 6)
	path := raster.path_builder_as_path(&pb)

	scratch: raster.Scanline_Scratch
	raster.scanline_scratch_init(&scratch, 16)
	defer raster.scanline_scratch_destroy(&scratch)

	edges := make([dynamic]raster.Band_Edge, 0, 16)
	defer delete(edges)
	raster.flatten_path_to_band_edges(&edges, path, gfx.MATRIX_IDENTITY, 0, 0, 16, 16)

	cov_nz := make([]f32, 16 * 16)
	cov_eo := make([]f32, 16 * 16)
	defer delete(cov_nz)
	defer delete(cov_eo)

	raster.rasterize_band_edges(edges[:], .Non_Zero, 16, 16, &scratch, cov_nz)
	raster.rasterize_band_edges(edges[:], .Even_Odd, 16, 16, &scratch, cov_eo)

	// Center pixel (8, 8) has winding 2 -> Non-Zero=1.0, Even-Odd=0.0
	testing.expect(t, abs(cov_nz[8 * 16 + 8] - 1.0) < 1e-6)
	testing.expect(t, abs(cov_eo[8 * 16 + 8] - 0.0) < 1e-6)
	// Outer ring pixel (3, 3) has winding 1 -> both 1.0
	testing.expect(t, abs(cov_nz[3 * 16 + 3] - 1.0) < 1e-6)
	testing.expect(t, abs(cov_eo[3 * 16 + 3] - 1.0) < 1e-6)

	// Subpixel diagonal triangle covering bottom-right half of [0, 10)x[0, 10)
	pb_tri: raster.Path_Builder
	raster.path_builder_init(&pb_tri)
	defer raster.path_builder_destroy(&pb_tri)
	raster.path_move_to(&pb_tri, 0, 10)
	raster.path_line_to(&pb_tri, 10, 0)
	raster.path_line_to(&pb_tri, 10, 10)
	raster.path_close(&pb_tri)

	clear(&edges)
	raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb_tri), gfx.MATRIX_IDENTITY, 0, 0, 16, 16)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 16, 16, &scratch, cov_nz)
	// Diagonal pixel (5, 4) -> y goes 4..5, x_diag goes 6..5 -> triangle half = 0.5!
	testing.expect(t, abs(cov_nz[4 * 16 + 5] - 0.5) < 1e-5)
}

@(test)
test_f64_extreme_offset_precision :: proc(t: ^testing.T) {
	// User coordinates at 1e12 translated back into [0, 16) via CTM.
	// In f32, 1e12 + 4.25 loses all fractional precision; in f64 it stays exact.
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)

	OFFSET :: 1e12
	raster.path_rect(&pb, OFFSET + 4.25, OFFSET + 2.0, 4.0, 4.0)
	ctm := gfx.Matrix_2D{1, 0, 0, 1, -OFFSET, -OFFSET}

	scratch: raster.Scanline_Scratch
	raster.scanline_scratch_init(&scratch, 16)
	defer raster.scanline_scratch_destroy(&scratch)

	edges := make([dynamic]raster.Band_Edge, 0, 8)
	defer delete(edges)
	raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb), ctm, 0, 0, 16, 8)

	cov := make([]f32, 16 * 8)
	defer delete(cov)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 16, 8, &scratch, cov)

	// Left edge at x=4.25 -> pixel 4 has 0.75 coverage; pixel 8 (right edge 8.25) has 0.25 coverage
	testing.expect(t, abs(cov[3 * 16 + 4] - 0.75) < 1e-4)
	testing.expect(t, abs(cov[3 * 16 + 5] - 1.00) < 1e-4)
	testing.expect(t, abs(cov[3 * 16 + 8] - 0.25) < 1e-4)
}

@(test)
test_zero_length_stroke_round_cap_iso_8532 :: proc(t: ^testing.T) {
	// Subpath 1: m(10, 10) l(10, 10) (zero length) -> Round Cap emits disk; Butt/Square omit!
	// Subpath 2: m(10, 10) h (zero length) -> Round Cap emits disk!
	// Subpath 3: bare m(10, 10) -> NO output even with Round Cap!
	pb_ml, pb_mh, pb_m: raster.Path_Builder
	raster.path_builder_init(&pb_ml)
	raster.path_builder_init(&pb_mh)
	raster.path_builder_init(&pb_m)
	defer raster.path_builder_destroy(&pb_ml)
	defer raster.path_builder_destroy(&pb_mh)
	defer raster.path_builder_destroy(&pb_m)

	raster.path_move_to(&pb_ml, 10, 10)
	raster.path_line_to(&pb_ml, 10, 10)

	raster.path_move_to(&pb_mh, 10, 10)
	raster.path_close(&pb_mh)

	raster.path_move_to(&pb_m, 10, 10)

	scratch: raster.Scanline_Scratch
	raster.scanline_scratch_init(&scratch, 20)
	defer raster.scanline_scratch_destroy(&scratch)
	cov := make([]f32, 20 * 20)
	defer delete(cov)
	edges := make([dynamic]raster.Band_Edge, 0, 64)
	defer delete(edges)

	style_round := raster.Stroke_Style{line_width = 6.0, line_cap = .Round, miter_limit = 10.0}
	style_butt  := raster.Stroke_Style{line_width = 6.0, line_cap = .Butt, miter_limit = 10.0}
	style_sq    := raster.Stroke_Style{line_width = 6.0, line_cap = .Square, miter_limit = 10.0}

	// m + l with Round cap -> center (10,10) covered, outside radius 3 (e.g. (15,10)) = 0
	clear(&edges)
	_ = raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb_ml), style_round, gfx.MATRIX_IDENTITY, 0, 0, 20, 20)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 20, 20, &scratch, cov)
	testing.expect(t, cov[10 * 20 + 10] > 0.99)
	testing.expect(t, cov[10 * 20 + 15] == 0.0)

	// m + h with Round cap -> disk covered
	clear(&edges)
	_ = raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb_mh), style_round, gfx.MATRIX_IDENTITY, 0, 0, 20, 20)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 20, 20, &scratch, cov)
	testing.expect(t, cov[10 * 20 + 10] > 0.99)

	// m + l with Butt or Square cap -> 0 edges / 0 coverage
	clear(&edges)
	_ = raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb_ml), style_butt, gfx.MATRIX_IDENTITY, 0, 0, 20, 20)
	testing.expect_value(t, len(edges), 0)

	clear(&edges)
	_ = raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb_ml), style_sq, gfx.MATRIX_IDENTITY, 0, 0, 20, 20)
	testing.expect_value(t, len(edges), 0)

	// Bare moveto with Round cap -> 0 edges
	clear(&edges)
	_ = raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb_m), style_round, gfx.MATRIX_IDENTITY, 0, 0, 20, 20)
	testing.expect_value(t, len(edges), 0)
}

@(test)
test_subpixel_dash_coverage_integration :: proc(t: ^testing.T) {
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)
	raster.path_move_to(&pb, 2, 10)
	raster.path_line_to(&pb, 30, 10)

	scratch: raster.Scanline_Scratch
	raster.scanline_scratch_init(&scratch, 32)
	defer raster.scanline_scratch_destroy(&scratch)
	cov := make([]f32, 32 * 20)
	defer delete(cov)
	edges := make([dynamic]raster.Band_Edge, 0, 64)
	defer delete(edges)

	// Case 1: Even dash array [0.005, 0.015] -> period 0.02 < 0.05 -> on/(on+off) = 0.25
	style1 := raster.Stroke_Style{
		line_width   = 4.0,
		line_cap     = .Butt,
		dash_pattern = []f64{0.005, 0.015},
	}
	scale1 := raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb), style1, gfx.MATRIX_IDENTITY, 0, 0, 32, 20)
	testing.expect(t, abs(scale1 - 0.25) < 1e-12)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 32, 20, &scratch, cov, scale1)
	testing.expect(t, abs(cov[10 * 32 + 15] - 0.25) < 1e-5)

	// Case 2: Odd dash array [0.01] -> [0.01, 0.01] -> fraction 0.5
	clear(&edges)
	style2 := raster.Stroke_Style{
		line_width   = 4.0,
		line_cap     = .Butt,
		dash_pattern = []f64{0.01},
	}
	scale2 := raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb), style2, gfx.MATRIX_IDENTITY, 0, 0, 32, 20)
	testing.expect(t, abs(scale2 - 0.5) < 1e-12)

	// Case 3: Macroscopic dash with huge phase (must reduce O(1) without hanging)
	clear(&edges)
	style3 := raster.Stroke_Style{
		line_width   = 4.0,
		line_cap     = .Butt,
		dash_pattern = []f64{4.0, 4.0},
		dash_phase   = 1_000_000_004.0, // equiv to phase 4 -> starts in OFF gap [2..6), ON [6..10)
	}
	scale3 := raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb), style3, gfx.MATRIX_IDENTITY, 0, 0, 32, 20)
	testing.expect_value(t, scale3, 1.0)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 32, 20, &scratch, cov, scale3)
	testing.expect(t, cov[10 * 32 + 4] < 0.05)  // OFF gap
	testing.expect(t, cov[10 * 32 + 8] > 0.95)  // ON dash
}

@(test)
test_dense_subpixel_crossings_fallback :: proc(t: ^testing.T) {
	// 250 overlapping thin vertical needles inside pixel column x = 5:
	// First 100 occupy [5.1, 5.4] (width 0.3), next 150 occupy [5.3, 5.7] (width 0.4).
	// Total union is [5.1, 5.7] -> Non-Zero coverage MUST equal 0.6 (NOT >1 or double-painted!).
	// Even-Odd with 2 identical overlapping rects inside pixel 5 must cancel to 0!
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)

	for _ in 0..<100 {
		raster.path_rect(&pb, 5.1, 1.0, 0.3, 6.0)
	}
	for _ in 0..<150 {
		raster.path_rect(&pb, 5.3, 1.0, 0.4, 6.0)
	}

	scratch: raster.Scanline_Scratch
	raster.scanline_scratch_init(&scratch, 16)
	defer raster.scanline_scratch_destroy(&scratch)
	edges := make([dynamic]raster.Band_Edge, 0, 1024)
	defer delete(edges)
	raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb), gfx.MATRIX_IDENTITY, 0, 0, 16, 8)

	cov_nz := make([]f32, 16 * 8)
	defer delete(cov_nz)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 16, 8, &scratch, cov_nz)
	testing.expect(t, abs(cov_nz[3 * 16 + 5] - 0.6) < 1e-3)
	testing.expect(t, cov_nz[3 * 16 + 4] == 0.0)
	testing.expect(t, cov_nz[3 * 16 + 6] == 0.0)

	// Even-Odd: 100 copies of [5.1, 5.4] (even!) + 151 copies of [5.5, 5.8] (odd!) -> 0.3 total!
	pb_eo: raster.Path_Builder
	raster.path_builder_init(&pb_eo)
	defer raster.path_builder_destroy(&pb_eo)
	for _ in 0..<100 {
		raster.path_rect(&pb_eo, 5.1, 1.0, 0.3, 6.0)
	}
	for _ in 0..<151 {
		raster.path_rect(&pb_eo, 5.5, 1.0, 0.3, 6.0)
	}

	clear(&edges)
	raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb_eo), gfx.MATRIX_IDENTITY, 0, 0, 16, 8)
	cov_eo := make([]f32, 16 * 8)
	defer delete(cov_eo)
	raster.rasterize_band_edges(edges[:], .Even_Odd, 16, 8, &scratch, cov_eo)
	testing.expect(t, abs(cov_eo[3 * 16 + 5] - 0.3) < 1e-3)
	testing.expect(t, !math.is_nan(cov_eo[3 * 16 + 5]))

	// Small dense count (<= 128 edges) with subpixel sliver height [3.50, 3.52] -> exact slab area = 0.02 * 0.6 = 0.012
	pb_sliver: raster.Path_Builder
	raster.path_builder_init(&pb_sliver)
	defer raster.path_builder_destroy(&pb_sliver)
	raster.path_rect(&pb_sliver, 5.1, 3.50, 0.6, 0.02)
	raster.path_rect(&pb_sliver, 5.2, 3.50, 0.4, 0.02)
	clear(&edges)
	raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb_sliver), gfx.MATRIX_IDENTITY, 0, 0, 16, 8)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 16, 8, &scratch, cov_nz)
	testing.expect(t, abs(cov_nz[3 * 16 + 5] - 0.012) < 1e-5)
}

@(test)
test_cubic_bezier_circle_area_and_joins_hairline :: proc(t: ^testing.T) {
	// Approximate circle radius R=10 centered at (16, 16) using 4 cubic Beziers (k = 0.5522847498)
	K :: 0.5522847498307936
	R :: 10.0
	CX :: 16.0
	CY :: 16.0

	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)

	raster.path_move_to(&pb, CX + R, CY)
	raster.path_cubic_to(&pb, CX + R, CY + R * K, CX + R * K, CY + R, CX, CY + R)
	raster.path_cubic_to(&pb, CX - R * K, CY + R, CX - R, CY + R * K, CX - R, CY)
	raster.path_cubic_to(&pb, CX - R, CY - R * K, CX - R * K, CY - R, CX, CY - R)
	raster.path_cubic_to(&pb, CX + R * K, CY - R, CX + R, CY - R * K, CX + R, CY)
	raster.path_close(&pb)

	scratch: raster.Scanline_Scratch
	raster.scanline_scratch_init(&scratch, 32)
	defer raster.scanline_scratch_destroy(&scratch)
	edges := make([dynamic]raster.Band_Edge, 0, 256)
	defer delete(edges)
	raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb), gfx.MATRIX_IDENTITY, 0, 0, 32, 32)

	cov := make([]f32, 32 * 32)
	defer delete(cov)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 32, 32, &scratch, cov)

	total_area := 0.0
	for v in cov {
		total_area += f64(v)
	}
	expected_area := math.PI * R * R
	testing.expect(t, abs(total_area - expected_area) < 0.8)

	// Miter vs Bevel fallback on acute corner + hairline stroke (line_width = 0)
	pb_corner: raster.Path_Builder
	raster.path_builder_init(&pb_corner)
	defer raster.path_builder_destroy(&pb_corner)
	raster.path_move_to(&pb_corner, 4, 24)
	raster.path_line_to(&pb_corner, 16, 8)
	raster.path_line_to(&pb_corner, 20, 24)

	clear(&edges)
	style_miter := raster.Stroke_Style{line_width = 4.0, line_cap = .Butt, line_join = .Miter, miter_limit = 10.0}
	_ = raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb_corner), style_miter, gfx.MATRIX_IDENTITY, 0, 0, 32, 32)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 32, 32, &scratch, cov)
	tip_miter := cov[5 * 32 + 16] // extended miter spike above vertex y=8

	clear(&edges)
	style_bevel := raster.Stroke_Style{line_width = 4.0, line_cap = .Butt, line_join = .Miter, miter_limit = 1.4}
	_ = raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb_corner), style_bevel, gfx.MATRIX_IDENTITY, 0, 0, 32, 32)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 32, 32, &scratch, cov)
	tip_bevel := cov[5 * 32 + 16]

	testing.expect(t, tip_miter > 0.5 && tip_bevel == 0.0)

	// Hairline stroke (line_width = 0) must still render 1px line
	pb_hair: raster.Path_Builder
	raster.path_builder_init(&pb_hair)
	defer raster.path_builder_destroy(&pb_hair)
	raster.path_move_to(&pb_hair, 4, 10.5)
	raster.path_line_to(&pb_hair, 28, 10.5)

	clear(&edges)
	_ = raster.flatten_stroke_to_band_edges(&edges, raster.path_builder_as_path(&pb_hair), raster.Stroke_Style{line_width = 0.0}, gfx.MATRIX_IDENTITY, 0, 0, 32, 32)
	raster.rasterize_band_edges(edges[:], .Non_Zero, 32, 32, &scratch, cov)
	testing.expect(t, cov[10 * 32 + 16] > 0.99)
}

@(test)
test_dense_edge_right_boundary_wide_window :: proc(t: ^testing.T) {
	// vw = 2048 > 1024 -> f32(vw) - 1e-4 == f32(vw). Ensure edges near x = 2048 - 1e-5
	// never cause out-of-bounds cnt_pos[vw] writes in dense fallback or compact page edges.
	VW :: 2048
	VH :: 4
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)

	for i in 0..<200 {
		off := f64(i % 13) * 1e-5
		raster.path_move_to(&pb, f64(VW) - 2e-5 - off, 0.0)
		raster.path_line_to(&pb, f64(VW) - 5e-6, f64(VH))
		raster.path_line_to(&pb, f64(VW) - 0.5, f64(VH))
		raster.path_line_to(&pb, f64(VW) - 0.5, 0.0)
		raster.path_close(&pb)
	}

	scratch: raster.Scanline_Scratch
	raster.scanline_scratch_init(&scratch, VW)
	defer raster.scanline_scratch_destroy(&scratch)
	cov := make([]f32, VW * VH)
	defer delete(cov)

	edges := make([dynamic]raster.Band_Edge, 0, 1024)
	defer delete(edges)
	raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb), gfx.MATRIX_IDENTITY, 0, 0, VW, VH)
	raster.rasterize_band_edges(edges[:], .Non_Zero, VW, VH, &scratch, cov)
	testing.expect(t, cov[VW - 1] >= 0.0 && cov[VW - 1] <= 1.0)

	// Exercise Giant_Path_Edge_Cache -> rasterize_compact_page_edges_window on vw=2048.
	pb_giant: raster.Path_Builder
	raster.path_builder_init(&pb_giant)
	defer raster.path_builder_destroy(&pb_giant)
	for i in 0..<26_000 {
		off := f64(i % 13) * 1e-5
		raster.path_move_to(&pb_giant, f64(VW) - 2e-5 - off, 0.0)
		raster.path_line_to(&pb_giant, f64(VW) - 5e-6, f64(VH))
		raster.path_line_to(&pb_giant, f64(VW) - 0.5, f64(VH))
		raster.path_close(&pb_giant)
	}
	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, VW, VH), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)
	cmds := []raster.Render_Cmd{{
		kind       = .Fill_Path,
		path       = raster.path_builder_as_path(&pb_giant),
		rule       = .Non_Zero,
		ctm        = gfx.MATRIX_IDENTITY,
		color      = gfx.RGBA_F64{0.1, 0.2, 0.3, 1.0},
		blend_mode = .Normal,
	}}
	_, rerr := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{band_height = VH, thread_count = 1, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, rerr, raster.Render_Error.None)
}

@(test)
test_dense_winding_survivors :: proc(t: ^testing.T) {
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)
	// First two rows use eight interleaved samples. Only one rectangle
	// survives on row two. Check both winding rules at the transition.
	for _ in 0..<50_000 { raster.path_rect(&pb, 1, 0, 3, 2) }
	raster.path_rect(&pb, 6, 0, 2, 3)
	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 10, 4), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)
	cmds := []raster.Render_Cmd{{
		kind = .Fill_Path, path = raster.path_builder_as_path(&pb),
		ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, blend_mode = .Normal,
	}}
	for rule in ([2]raster.Fill_Rule{.Even_Odd, .Non_Zero}) {
		cmds[0].rule = rule
		_, err := raster.render_bands_parallel(&fb, cmds, {band_height = 4, thread_count = 1, clear_color = {1, 1, 1, 1}})
		testing.expect_value(t, err, raster.Render_Error.None)
		for y in 0..<4 {
			for x in 0..<10 {
				black := (y < 3 && x >= 6 && x < 8) || (rule == .Non_Zero && y < 2 && x >= 1 && x < 4)
				testing.expect_value(t, fb.pixels[y*fb.stride+4*x], u8(0) if black else u8(255))
			}
		}
	}
}
