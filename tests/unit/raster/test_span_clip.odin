package test_raster

import "core:mem"
import "core:mem/virtual"
import "core:testing"
import gfx "../../../src/gfx"
import raster "../../../src/raster"

@(test)
test_clip_span_intersection_and_save_restore :: proc(t: ^testing.T) {
	a := []raster.Clip_Span{
		{2, 10, raster.CLIP_MASK_FULL},
		{15, 20, 0x0F0F_0F0F_0F0F_0F0F},
	}
	b := []raster.Clip_Span{
		{5, 18, raster.CLIP_MASK_FULL},
	}
	out: [8]raster.Clip_Span
	cnt := raster.clip_intersect_row_spans(a, b, out[:])
	testing.expect_value(t, cnt, 2)
	testing.expect_value(t, out[0], raster.Clip_Span{5, 10, raster.CLIP_MASK_FULL})
	testing.expect_value(t, out[1], raster.Clip_Span{15, 18, 0x0F0F_0F0F_0F0F_0F0F})

	// Test save/restore with W and W*
	cs: raster.Band_Clip_State
	raster.band_clip_init(&cs, 32, 16)
	defer raster.band_clip_destroy(&cs)

	raster.band_clip_save(&cs)
	raster.band_clip_apply_rect(&cs, 4, 2, 12, 10)
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 5, 8), f32(1.0))
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 5, 2), f32(0.0))

	// Even-Odd nested path clip inside q
	raster.band_clip_save(&cs)
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)
	raster.path_rect(&pb, 4, 2, 8, 8)
	raster.path_rect(&pb, 6, 4, 4, 4) // inner hole under Even-Odd W*
	edges := make([dynamic]raster.Band_Edge, 0, 16)
	defer delete(edges)
	raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb), gfx.MATRIX_IDENTITY, 0, 0, 32, 16)
	raster.band_clip_apply_edges(&cs, edges[:], .Even_Odd)

	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 6, 8), f32(0.0)) // hole!
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 3, 5), f32(1.0)) // ring!

	testing.expect(t, raster.band_clip_restore(&cs))
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 6, 8), f32(1.0)) // restored before W*

	testing.expect(t, raster.band_clip_restore(&cs))
	testing.expect_value(t, cs.kind, raster.Clip_Kind.Unclipped)
}

@(test)
test_nested_q_Q_lazy_clip_regression :: proc(t: ^testing.T) {
	// Regression: W(A) -> q -> q -> W(B) -> Q -> W(C) -> Q must restore A, not leave C active!
	cs: raster.Band_Clip_State
	raster.band_clip_init(&cs, 32, 16)
	defer raster.band_clip_destroy(&cs)

	// W(A): [2, 30) x [2, 14)
	raster.band_clip_apply_rect(&cs, 2, 2, 30, 14)
	// q (snap1) -> q (snap2)
	raster.band_clip_save(&cs)
	raster.band_clip_save(&cs)
	// W(B): [4, 10) x [2, 14)
	raster.band_clip_apply_rect(&cs, 4, 2, 10, 14)
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 8, 6), f32(1.0))
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 8, 20), f32(0.0))

	// Q: restores A ([2, 30))
	testing.expect(t, raster.band_clip_restore(&cs))
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 8, 20), f32(1.0))

	// W(C): [20, 26) x [2, 14)
	raster.band_clip_apply_rect(&cs, 20, 2, 26, 14)
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 8, 6), f32(0.0))
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 8, 22), f32(1.0))

	// Q: must pop snap1 and restore A ([2, 30)), NOT leave W(C) active!
	testing.expect(t, raster.band_clip_restore(&cs))
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 8, 6), f32(1.0))
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 8, 22), f32(1.0))
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 8, 1), f32(0.0))
}

@(test)
test_100k_chained_clips_o_row_width_memory :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect_value(t, virtual.arena_init_growing(&arena, 2 * mem.Megabyte), mem.Allocator_Error.None)
	defer virtual.arena_destroy(&arena)

	BAND_W :: 512
	BAND_H :: 16

	cs: raster.Band_Clip_State
	raster.band_clip_init(&cs, BAND_W, BAND_H, virtual.arena_allocator(&arena))

	// Apply first rect clip -> exact-rect fast path avoids allocating ping-pong span buffers
	raster.band_clip_apply_rect(&cs, 10.5, 2.25, 100.5, 12.75)
	used_after_rect := virtual.arena_total_used(&arena)
	testing.expect(t, used_after_rect <= 8192)

	// Chain 100,000 W/W* clips without q/Q (shrinking gradually to [20.5, 40.5) x [4.25, 8.75))
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)
	edges := make([dynamic]raster.Band_Edge, 0, 16)
	defer delete(edges)

	// Mix 99,990 rect clips + 10 general path edge clips without q/Q
	used_after_first_edge: uint = 0
	for i in 1..=100_000 {
		frac := f64(i) / 100_000.0
		x0 := 10.5 + 10.0 * frac // ends at 20.5
		x1 := 100.5 - 60.0 * frac // ends at 40.5
		y0 := 2.25 + 2.0 * frac  // ends at 4.25
		y1 := 12.75 - 4.0 * frac // ends at 8.75
		if i % 10_000 == 0 {
			raster.path_builder_reset(&pb)
			raster.path_rect(&pb, x0, y0, x1 - x0, y1 - y0)
			clear(&edges)
			raster.flatten_path_to_band_edges(&edges, raster.path_builder_as_path(&pb), gfx.MATRIX_IDENTITY, 0, 0, BAND_W, BAND_H)
			raster.band_clip_apply_edges(&cs, edges[:], .Non_Zero)
			if used_after_first_edge == 0 {
				used_after_first_edge = virtual.arena_total_used(&arena)
				testing.expect(t, used_after_first_edge > 0)
				testing.expect(t, used_after_first_edge <= 512 * 1024) // strictly O(band_h * row_width)
			}
		} else {
			raster.band_clip_apply_rect(&cs, x0, y0, x1, y1)
		}
	}

	used_after_100k := virtual.arena_total_used(&arena)
	// Memory MUST NOT grow with number of clips (0 extra bytes beyond initial ping-pong + 1 scratch crossing capacity)
	testing.expect(t, used_after_100k <= used_after_first_edge + 8192)

	// Verify exact final subpixel boundaries with ZERO coverage decay!
	// Pixel row 6 (inside y [4.25, 8.75)):
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 6, 19), f32(0.0))
	testing.expect(t, abs(raster.band_clip_row_coverage(&cs, 6, 20) - 0.5) < 1e-6) // x >= 20.5
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 6, 30), f32(1.0))      // interior
	testing.expect(t, abs(raster.band_clip_row_coverage(&cs, 6, 40) - 0.5) < 1e-6) // x < 40.5
	testing.expect_value(t, raster.band_clip_row_coverage(&cs, 6, 41), f32(0.0))

	// Top edge pixel row 4 (y >= 4.25 -> 6/8 = 0.75) at interior x=30
	testing.expect(t, abs(raster.band_clip_row_coverage(&cs, 4, 30) - 0.75) < 1e-6)
}

@(test)
test_paired_crossings_match_general_scan :: proc(t: ^testing.T) {
	// Coincident opposite crossings cancel, forcing the general converter
	// without changing either fill rule. The first pair crosses mid-band.
	edges := []raster.Band_Edge{
		{1.0625, 0, 13.0625, 8, 1}, {14.9375, 0, 2.9375, 8, -1},
		{7, 0, 7, 8, 1}, {7, 0, 7, 8, -1},
	}
	rules := []raster.Fill_Rule{.Even_Odd, .Non_Zero}
	for rule in rules {
		states: [2]raster.Band_Clip_State
		for &cs, i in states {
			raster.band_clip_init(&cs, 16, 8)
			raster.band_clip_apply_rect(&cs, 2.25, 0, 12.75, 8)
			raster.band_clip_apply_edges(&cs, edges[:2+2*i], rule)
		}
		for y in 0..<8 {
			for x in 0..<16 {
				testing.expect_value(t, raster.band_clip_row_coverage(&states[0], y, x), raster.band_clip_row_coverage(&states[1], y, x))
			}
		}
		for &cs in states { raster.band_clip_destroy(&cs) }
	}
}
