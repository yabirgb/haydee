package test_haydee_ir

import "core:math"
import "core:testing"

import common "../../../src/common"
import ir "../../../src/ir"

@(test)
test_ledger_band_bucketing_and_painter_order :: proc(t: ^testing.T) {
	arena: common.Page_IR_Arena
	testing.expect(t, common.page_ir_arena_init(&arena, 4 * 1024 * 1024) == nil)
	defer common.page_ir_arena_destroy(&arena)

	ledger: ir.Display_Ledger
	bounds := common.Rect{0, 0, 200, 100}
	// 1D horizontal bands of height 25 -> 1 col x 4 rows
	testing.expect(t, ir.ledger_init(&ledger, &arena, bounds, tile_height = 25) == .None)
	testing.expect(t, ledger.cols == 1 && ledger.rows == 4)

	// Path 1 in bands 0..1 (y = 10..40)
	p1, perr1 := ir.ledger_add_path(
		&ledger,
		[]ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Close},
		[]common.Vec2{{10, 10}, {50, 10}, {50, 40}},
		common.Rect{10, 10, 50, 40},
	)
	testing.expect(t, perr1 == .None)

	// Path 2 in bands 1..3 (y = 30..90)
	p2, perr2 := ir.ledger_add_path(
		&ledger,
		[]ir.Path_Verb{.Move_To, .Line_To, .Line_To, .Close},
		[]common.Vec2{{20, 30}, {80, 30}, {80, 90}},
		common.Rect{20, 30, 80, 90},
	)
	testing.expect(t, perr2 == .None)

	s1, serr1 := ir.ledger_add_style(&ledger, ir.Style_Input{
		fill_color   = {1, 0, 0, 1},
		stroke_color = {0, 0, 0, 1},
		line_width   = 2.0,
		dashes       = []f64{4.0, 2.0},
		line_cap     = .Round,
		blend_mode   = .Multiply,
	})
	testing.expect(t, serr1 == .None)

	id0, em0, err0 := ir.ledger_add_primitive(&ledger, .Path_Fill, common.Rect{10, 10, 50, 40}, p1, ir.CLIP_NONE, s1)
	testing.expect(t, err0 == .None && em0)
	id1, em1, err1 := ir.ledger_add_primitive(&ledger, .Path_Stroke, common.Rect{20, 30, 80, 90}, p2, ir.CLIP_NONE, s1)
	testing.expect(t, err1 == .None && em1)

	// Out-of-bounds primitive must be culled in O(1)
	_, em_out, err_out := ir.ledger_add_primitive(&ledger, .Path_Fill, common.Rect{210, 10, 250, 40}, p1)
	testing.expect(t, err_out == .None && !em_out)
	testing.expect(t, ledger.culled_count == 1)

	// Band 0 has only id0; Band 1 has [id0, id1] in exact painter's order; Bands 2..3 have only id1
	testing.expect(t, ir.ledger_bucket_count(&ledger, 0, 0) == 1)
	testing.expect(t, ir.ledger_bucket_count(&ledger, 0, 1) == 2)
	testing.expect(t, ir.ledger_bucket_count(&ledger, 0, 2) == 1)
	testing.expect(t, ir.ledger_bucket_count(&ledger, 0, 3) == 1)

	it := ir.ledger_iter_bucket(&ledger, 0, 1)
	got0, ok0 := ir.bucket_iter_next(&it)
	got1, ok1 := ir.bucket_iter_next(&it)
	_, ok2 := ir.bucket_iter_next(&it)
	testing.expect(t, ok0 && got0 == id0)
	testing.expect(t, ok1 && got1 == id1)
	testing.expect(t, !ok2)

	v0, pv_ok := ir.ledger_get_primitive(&ledger, id0)
	testing.expect(t, pv_ok && v0.z_order == 0 && v0.kind == .Path_Fill)
	st, st_ok := ir.ledger_get_style(&ledger, v0.style_id)
	testing.expect(t, st_ok && st.dash_count == 2 && st.blend_mode == .Multiply)
	d0, dok0 := ir.ledger_get_dash(&ledger, st.dash_start)
	d1, dok1 := ir.ledger_get_dash(&ledger, st.dash_start + 1)
	testing.expect(t, dok0 && dok1 && d0 == 4.0 && d1 == 2.0)

	pd, pd_ok := ir.ledger_get_path(&ledger, v0.payload_id)
	testing.expect(t, pd_ok && pd.verb_count == 4 && pd.point_count == 3)
	vb, vb_ok := ir.ledger_get_path_verb(&ledger, pd.verb_offset + 3)
	pt, pt_ok := ir.ledger_get_path_point(&ledger, pd.point_offset + 2)
	testing.expect(t, vb_ok && vb == .Close && pt_ok && pt.x == 50 && pt.y == 40)
}

@(test)
test_ledger_2d_tiles_deep_clips_groups_and_semantics :: proc(t: ^testing.T) {
	arena: common.Page_IR_Arena
	testing.expect(t, common.page_ir_arena_init(&arena, 8 * 1024 * 1024) == nil)
	defer common.page_ir_arena_destroy(&arena)

	ledger: ir.Display_Ledger
	bounds := common.Rect{0, 0, 128, 128}
	// 2x2 grid of 64x64 tiles
	testing.expect(t, ir.ledger_init(&ledger, &arena, bounds, tile_height = 64, tile_width = 64) == .None)
	testing.expect(t, ledger.cols == 2 && ledger.rows == 2)

	// Deep chained clips (cebolla pattern: 5000 chained W clips without q/Q) -> O(1) intersected BBox
	clip := ir.CLIP_NONE
	for i in 0..<5000 {
		inset := f64(i) * 0.001
		next_clip, cerr := ir.ledger_push_clip(&ledger, clip, u32(i + 1), .Even_Odd, common.Rect{10 + inset, 10 + inset, 120 - inset, 120 - inset})
		testing.expect(t, cerr == .None)
		clip = next_clip
	}

	// Narrow clip completely inside tile (1, 1) -> [70..110, 70..110]
	narrow_clip, nc_err := ir.ledger_push_clip(&ledger, clip, 9999, .Non_Zero, common.Rect{70, 70, 110, 110})
	testing.expect(t, nc_err == .None)
	nb, nb_ok := ir.ledger_get_clip_bbox(&ledger, narrow_clip)
	testing.expect(t, nb_ok && nb.x0 == 70 && nb.y0 == 70 && nb.x1 == 110 && nb.y1 == 110)

	// Add glyph run + semantic metadata
	run_id, rerr := ir.ledger_add_glyph_run(
		&ledger,
		font_id = 7,
		font_size = 12.0,
		transform = common.mat_identity(),
		glyphs = []ir.Glyph_Instance{
			{glyph_id = 42, x = 72, y = 80, advance_x = 6.5, advance_y = 0},
		},
	)
	testing.expect(t, rerr == .None)
	sem_id, sem_err := ir.ledger_add_semantic(&ledger, ir.Semantic_Ref{
		glyph_run_id = run_id,
		font_id      = 7,
		mcid         = 3,
		text_offset  = 0,
		text_len     = 1,
		flags        = {.Heading},
	})
	testing.expect(t, sem_err == .None)

	// Transparency group covering [0..128, 0..128]
	grp_id, gerr := ir.ledger_add_group(&ledger, ir.Group_Desc{
		isolated   = true,
		knockout   = false,
		alpha      = 0.5,
		blend_mode = .Screen,
		bbox       = bounds,
	})
	testing.expect(t, gerr == .None)

	_, bg_em, bg_err := ir.ledger_emit_group_begin(&ledger, grp_id)
	testing.expect(t, bg_err == .None && bg_em)

	// Large glyph run clipped to [70..110, 70..110] must ONLY appear in tile (1, 1)
	g_prim, g_em, g_err := ir.ledger_add_primitive(&ledger, .Glyph_Run, common.Rect{0, 0, 128, 128}, run_id, narrow_clip, ir.STYLE_NONE, sem_id)
	testing.expect(t, g_err == .None && g_em)

	_, eg_em, eg_err := ir.ledger_emit_group_end(&ledger, grp_id)
	testing.expect(t, eg_err == .None && eg_em)

	// Tiles (0,0), (1,0), (0,1) should only contain Begin_Group and End_Group (2 items each)
	testing.expect(t, ir.ledger_bucket_count(&ledger, 0, 0) == 2)
	testing.expect(t, ir.ledger_bucket_count(&ledger, 1, 0) == 2)
	testing.expect(t, ir.ledger_bucket_count(&ledger, 0, 1) == 2)
	// Tile (1,1) should contain Begin_Group, Glyph_Run, End_Group
	testing.expect(t, ir.ledger_bucket_count(&ledger, 1, 1) == 3)

	pv, pv_ok := ir.ledger_get_primitive(&ledger, g_prim)
	testing.expect(t, pv_ok && pv.semantic_id == sem_id)
	sref, sref_ok := ir.ledger_get_semantic(&ledger, pv.semantic_id)
	testing.expect(t, sref_ok && sref.mcid == 3 && .Heading in sref.flags)

	// Image & shading registration
	img_id, ierr := ir.ledger_add_image_draw(&ledger, ir.Image_Draw_Desc{
		image_id    = 11,
		transform   = common.mat_scale(64, 64),
		src_rect    = common.Rect{0, 0, 1, 1},
		interpolate = true,
	})
	testing.expect(t, ierr == .None)
	idesc, iok := ir.ledger_get_image_draw(&ledger, img_id)
	testing.expect(t, iok && idesc.image_id == 11 && idesc.interpolate)

	sh_id, sherr := ir.ledger_add_shading_draw(&ledger, ir.Shading_Draw_Desc{
		shading_id     = 5,
		transform      = common.mat_identity(),
		has_background = true,
		background     = {1, 1, 1, 1},
	})
	testing.expect(t, sherr == .None)
	shdesc, shok := ir.ledger_get_shading_draw(&ledger, sh_id)
	testing.expect(t, shok && shdesc.shading_id == 5 && shdesc.has_background)
}

@(test)
test_ledger_hostile_inputs_and_budget_exhaustion :: proc(t: ^testing.T) {
	arena: common.Page_IR_Arena
	testing.expect(t, common.page_ir_arena_init(&arena, 64 * 1024) == nil)
	defer common.page_ir_arena_destroy(&arena)

	bad_ledger: ir.Display_Ledger
	// NaN / empty bounds / <= 0 tile height / grid overflow must reject cleanly
	testing.expect(t, ir.ledger_init(&bad_ledger, &arena, common.RECT_EMPTY, 16) == .Invalid_Argument)
	testing.expect(t, ir.ledger_init(&bad_ledger, &arena, common.Rect{0, 0, math.nan_f64(), 10}, 16) == .Invalid_Argument)
	testing.expect(t, ir.ledger_init(&bad_ledger, &arena, common.Rect{0, 0, 100, 100}, 0) == .Invalid_Argument)
	testing.expect(t, ir.ledger_init(&bad_ledger, &arena, common.Rect{0, 0, 1e9, 1e9}, 1, 1) == .Grid_Overflow)

	// Tight budget exhaustion & page reset reuse
	tight_arena: common.Page_IR_Arena
	testing.expect(t, common.page_ir_arena_init(&tight_arena, 256 * 1024) == nil)
	defer common.page_ir_arena_destroy(&tight_arena)

	for page in 0..<3 {
		common.page_ir_arena_reset(&tight_arena)
		l: ir.Display_Ledger
		init_err := ir.ledger_init(&l, &tight_arena, common.Rect{0, 0, 100, 100}, 10)
		testing.expect(t, init_err == .None)
		if init_err != .None {
			continue
		}
		hit_oom := false
		for i in 0..<10_000 {
			_, _, err := ir.ledger_add_primitive(&l, .Path_Fill, common.Rect{0, 0, 100, 100}, u32(i))
			if err == .Out_Of_Budget {
				hit_oom = true
				break
			}
			testing.expect(t, err == .None)
		}
		testing.expect(t, page >= 0 && hit_oom)
	}
}

@(test)
test_ledger_unified_soa_tables_and_cursor :: proc(t: ^testing.T) {
	arena: common.Page_IR_Arena
	testing.expect(t, common.page_ir_arena_init(&arena, 2 * 1024 * 1024) == nil)
	defer common.page_ir_arena_destroy(&arena)

	l: ir.Display_Ledger
	bounds := common.Rect{0, 0, 256, 256}
	testing.expect(t, ir.ledger_init(&l, &arena, bounds, tile_height = 64, skip_tile_bucketing = true) == .None)
	testing.expect(t, !l.bucket_on_emit)

	ctm_id, cerr := ir.ledger_add_ctm(&l, common.mat_scale(2.0, 2.0))
	testing.expect(t, cerr == .None && ctm_id == 1)
	ctm, ok_ctm := ir.ledger_get_ctm(&l, ctm_id)
	testing.expect(t, ok_ctm && ctm.a == 2.0 && ctm.d == 2.0)

	sm_id, smerr := ir.ledger_add_smask(&l, ir.SMask_Desc{
		kind   = .Luminosity,
		has_bc = true,
		bc     = {0.1, 0.2, 0.3},
	})
	testing.expect(t, smerr == .None && sm_id == 1)
	sm, ok_sm := ir.ledger_get_smask(&l, sm_id)
	testing.expect(t, ok_sm && sm.kind == .Luminosity && sm.has_bc && sm.bc[2] == 0.3)

	pat_id, perr := ir.ledger_add_pattern_draw(&l, ir.Pattern_Draw_Desc{
		has_base_ctm = true,
		base_ctm     = ctm,
	})
	testing.expect(t, perr == .None)
	pat, ok_pat := ir.ledger_get_pattern_draw(&l, pat_id)
	testing.expect(t, ok_pat && pat.has_base_ctm && pat.base_ctm.a == 2.0)

	pid, path_err := ir.ledger_add_path(&l, []ir.Path_Verb{.Move_To, .Close}, []common.Vec2{{0, 0}}, common.Rect{0, 0, 10, 10})
	testing.expect(t, path_err == .None)
	clip_id, _ := ir.ledger_push_clip(&l, ir.CLIP_NONE, pid, .Even_Odd, common.Rect{0, 0, 100, 100}, ctm_id, flatness = 0.5)
	cnode, ok_cn := ir.ledger_get_clip(&l, clip_id)
	testing.expect(t, ok_cn && cnode.ctm_id == ctm_id && cnode.flatness == 0.5)

	_, _, e0 := ir.ledger_emit_save_state(&l)
	_, _, e1 := ir.ledger_emit_clip_path(&l, clip_id, common.Rect{0, 0, 100, 100}, ctm_id)
	_, _, e2 := ir.ledger_emit_smask_begin(&l, sm_id)
	_, _, e3 := ir.ledger_add_primitive(&l, .Fill_Pattern, common.Rect{0, 0, 10, 10}, pat_id, clip_id, ir.STYLE_NONE, ir.SEMANTIC_NONE, {.Alpha_Is_Shape}, ctm_id)
	_, _, e4 := ir.ledger_emit_smask_end(&l)
	_, _, e5 := ir.ledger_emit_smask_clear(&l)
	_, _, e6 := ir.ledger_emit_restore_state(&l)
	testing.expect(t, e0 == .None && e1 == .None && e2 == .None && e3 == .None && e4 == .None && e5 == .None && e6 == .None)
	testing.expect(t, ir.ledger_prim_chunk_count(&l) == 1)

	expected_kinds := [7]ir.Primitive_Kind{
		.Save_State, .Clip_Path, .Begin_SMask, .Fill_Pattern, .End_SMask, .Clear_SMask, .Restore_State,
	}
	cur := ir.ledger_iter_prims(&l)
	seen := 0
	for {
		v, ok := ir.ledger_prim_cursor_next(&cur)
		if !ok {
			break
		}
		testing.expect(t, seen < len(expected_kinds))
		testing.expect_value(t, v.kind, expected_kinds[seen])
		seen += 1
	}
	testing.expect_value(t, seen, 7)

	// Empty bbox passed to ledger_add_primitive must cull instead of flipping RECT_EMPTY into RECT_INFINITE.
	_, em_empty, empty_err := ir.ledger_add_primitive(&l, .Path_Fill, common.RECT_EMPTY, pid)
	testing.expect_value(t, empty_err, ir.IR_Error.None)
	testing.expect(t, !em_empty)
	testing.expect(t, l.culled_count >= 1)
}

