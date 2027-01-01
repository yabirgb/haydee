package haydee_raster

import "core:mem"
import "core:mem/virtual"
import "core:slice"
import common "../common"
import gfx "../gfx"
import ir "../ir"

@(private)
ir_blend_to_gfx :: #force_inline proc "contextless" (m: ir.Blend_Mode) -> gfx.Blend_Mode {
	switch m {
	case .Normal:      return .Normal
	case .Multiply:    return .Multiply
	case .Screen:      return .Screen
	case .Overlay:     return .Overlay
	case .Darken:      return .Darken
	case .Lighten:     return .Lighten
	case .Color_Dodge: return .Color_Dodge
	case .Color_Burn:  return .Color_Burn
	case .Hard_Light:  return .Hard_Light
	case .Soft_Light:  return .Soft_Light
	case .Difference:  return .Difference
	case .Exclusion:   return .Exclusion
	case .Hue:         return .Hue
	case .Saturation:  return .Saturation
	case .Color:       return .Color
	case .Luminosity:  return .Luminosity
	}
	return .Normal
}

@(private)
ir_rule_to_raster :: #force_inline proc "contextless" (r: ir.Fill_Rule) -> Fill_Rule {
	return .Even_Odd if r == .Even_Odd else .Non_Zero
}

@(private)
ir_cap_to_gfx :: #force_inline proc "contextless" (c: ir.Line_Cap) -> gfx.Line_Cap {
	switch c {
	case .Butt:   return .Butt
	case .Round:  return .Round
	case .Square: return .Square
	}
	return .Butt
}

@(private)
ir_join_to_gfx :: #force_inline proc "contextless" (j: ir.Line_Join) -> gfx.Line_Join {
	switch j {
	case .Miter: return .Miter
	case .Round: return .Round
	case .Bevel: return .Bevel
	}
	return .Miter
}

@(private)
ir_matrix_to_gfx :: #force_inline proc "contextless" (m: common.Matrix) -> gfx.Matrix_2D {
	return gfx.Matrix_2D{m.a, m.b, m.c, m.d, m.e, m.f}
}

@(private)
ir_path_materialize :: proc(
	l: ^ir.Display_Ledger,
	path_id: u32,
	cache: []Path,
	bb_cache: []gfx.Rect_F64,
	has_cache: []bool,
	alloc: mem.Allocator,
) -> (Path, gfx.Rect_F64) {
	if int(path_id) < len(cache) && has_cache[path_id] {
		return cache[path_id], bb_cache[path_id]
	}
	pd, ok := ir.ledger_get_path(l, path_id)
	if !ok || pd.verb_count == 0 {
		return {}, gfx.RECT_EMPTY
	}
	#assert(size_of(Path_Verb) == size_of(ir.Path_Verb))
	#assert(u8(Path_Verb.Move_To) == u8(ir.Path_Verb.Move_To))
	#assert(u8(Path_Verb.Line_To) == u8(ir.Path_Verb.Line_To))
	#assert(u8(Path_Verb.Quad_To) == u8(ir.Path_Verb.Quad_To))
	#assert(u8(Path_Verb.Cubic_To) == u8(ir.Path_Verb.Cubic_To))
	#assert(u8(Path_Verb.Close) == u8(ir.Path_Verb.Close))
	#assert(size_of(gfx.Vec2) == size_of(common.Vec2))
	#assert(offset_of(gfx.Vec2, x) == 0 && offset_of(gfx.Vec2, y) == size_of(f64))
	verbs: []Path_Verb
	if sv, ok_sv := ir.ledger_get_path_verbs_slice(l, pd.verb_offset, pd.verb_count); ok_sv {
		verbs = transmute([]Path_Verb)sv
	} else {
		verbs = make([]Path_Verb, pd.verb_count, alloc)
		_ = ir.ledger_copy_path_verbs(l, pd.verb_offset, transmute([]ir.Path_Verb)verbs)
	}
	pts: []gfx.Vec2
	if sp, ok_sp := ir.ledger_get_path_points_slice(l, pd.point_offset, pd.point_count); ok_sp {
		pts = transmute([]gfx.Vec2)sp
	} else {
		pts = make([]gfx.Vec2, pd.point_count, alloc)
		_ = ir.ledger_copy_path_points(l, pd.point_offset, transmute([]common.Vec2)pts)
	}
	out := Path{verbs = verbs, points = pts}
	lbb := gfx.Rect_F64{pd.bbox.x0, pd.bbox.y0, pd.bbox.x1, pd.bbox.y1}
	if int(path_id) < len(cache) {
		cache[path_id] = out
		bb_cache[path_id] = lbb
		has_cache[path_id] = true
	}
	return out, lbb
}

@(private)
ir_dashes_materialize :: proc(
	l: ^ir.Display_Ledger,
	style_id: u32,
	st: ir.Style_Desc,
	cache: [][]f64,
	has_cache: []bool,
	alloc: mem.Allocator,
) -> []f64 {
	if st.dash_count == 0 {
		return nil
	}
	if int(style_id) < len(cache) && has_cache[style_id] {
		return cache[style_id]
	}
	arr := make([]f64, st.dash_count, alloc)
	for di in 0..<st.dash_count {
		v, ok := ir.ledger_get_dash(l, st.dash_start + di)
		if ok {
			arr[di] = v
		}
	}
	if int(style_id) < len(cache) {
		cache[style_id] = arr
		has_cache[style_id] = true
	}
	return arr
}

// ledger_to_soa converts an IR Display_Ledger directly into Hot_Cmd_SoA + Cold_Cmd_Payloads
// without creating an intermediate []Render_Cmd AoS array.
@(private)
ledger_to_soa :: proc(
	l: ^ir.Display_Ledger,
	arena_alloc: mem.Allocator,
) -> (hot: Hot_Cmd_SoA, cold: Cold_Cmd_Payloads) {
	if l == nil || l.prim_count == 0 {
		return {}, {}
	}
	n := int(l.prim_count)

	// Copy CTM table directly (index 0 = CTM_IDENTITY)
	n_ctms := max(int(l.ctm_count), 1)
	ctms := make([]gfx.Matrix_2D, n_ctms, arena_alloc)
	ctms[0] = gfx.MATRIX_IDENTITY
	for cid in 0..<l.ctm_count {
		m, ok := ir.ledger_get_ctm(l, cid)
		if ok {
			ctms[cid] = ir_matrix_to_gfx(m)
		}
	}

	path_cache := make([]Path, l.path_count, arena_alloc)
	path_bb_cache := make([]gfx.Rect_F64, l.path_count, arena_alloc)
	path_cached := make([]bool, l.path_count, arena_alloc)
	dash_cache := make([][]f64, l.style_count, arena_alloc)
	dash_cached := make([]bool, l.style_count, arena_alloc)

	kinds_dyn  := make([dynamic]Cmd_Kind, 0, n, arena_alloc)
	bboxes_dyn := make([dynamic]gfx.Rect_F64, 0, n, arena_alloc)
	flags_dyn  := make([dynamic]u8, 0, n, arena_alloc)
	clids_dyn  := make([dynamic]u32, 0, n, arena_alloc)
	ctmids_dyn := make([dynamic]u32, 0, n, arena_alloc)
	pids_dyn   := make([dynamic]u32, 0, n, arena_alloc)

	draws_dyn  := make([dynamic]Cold_Draw_Payload, 0, n, arena_alloc)
	groups_dyn := make([dynamic]Cold_Group_Payload, 0, max(int(l.group_count), 4), arena_alloc)
	smasks_dyn := make([dynamic]gfx.Soft_Mask, 0, max(int(l.smask_count), 4), arena_alloc)

	clip_stack := make([dynamic]u32, 0, 32, arena_alloc)
	cur_clip_layer: u32 = 0
	next_clip_layer: u32 = 1

	append_hot :: #force_inline proc(
		kinds: ^[dynamic]Cmd_Kind,
		bboxes: ^[dynamic]gfx.Rect_F64,
		flags: ^[dynamic]u8,
		clids: ^[dynamic]u32,
		ctmids: ^[dynamic]u32,
		pids: ^[dynamic]u32,
		k: Cmd_Kind,
		bb: gfx.Rect_F64,
		f: u8,
		cl, ctm_id, pid: u32,
	) {
		append(kinds, k)
		append(bboxes, bb)
		append(flags, f)
		append(clids, cl)
		append(ctmids, ctm_id)
		append(pids, pid)
	}

	stroke_count := 0
	cur := ir.ledger_iter_prims(l)
	for view, ok := ir.ledger_prim_cursor_next(&cur); ok; view, ok = ir.ledger_prim_cursor_next(&cur) {
		ctm_id := view.ctm_id if int(view.ctm_id) < len(ctms) else 0
		eff_ctm := ctms[ctm_id]

		switch view.kind {
		case .Path_Fill, .Path_Stroke, .Path_Fill_Stroke:
			st, _ := ir.ledger_get_style(l, view.style_id)
			path, local_bb := ir_path_materialize(l, view.payload_id, path_cache, path_bb_cache, path_cached, arena_alloc)
			bm := ir_blend_to_gfx(st.blend_mode)
			ais := st.alpha_is_shape || (.Alpha_Is_Shape in view.flags)
			rule: Fill_Rule = .Non_Zero if (.Non_Zero_Fill in view.flags) else .Even_Odd

			if view.kind == .Path_Fill || view.kind == .Path_Fill_Stroke {
				col := gfx.RGBA_F64{f64(st.fill_color[0]), f64(st.fill_color[1]), f64(st.fill_color[2]), f64(st.fill_color[3])}
				dbb := gfx.RECT_EMPTY
				is_r := false
				if len(path.points) > 0 && local_bb.x1 > local_bb.x0 && local_bb.y1 > local_bb.y0 {
					if r, ok_r := is_axis_aligned_rect_path(path, eff_ctm); ok_r {
						dbb = r
						is_r = true
					} else {
						c0 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x0, local_bb.y0})
						c1 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x1, local_bb.y0})
						c2 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x0, local_bb.y1})
						c3 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x1, local_bb.y1})
						dbb = gfx.Rect_F64{
							min(min(c0.x, c1.x), min(c2.x, c3.x)),
							min(min(c0.y, c1.y), min(c2.y, c3.y)),
							max(max(c0.x, c1.x), max(c2.x, c3.x)),
							max(max(c0.y, c1.y), max(c2.y, c3.y)),
						}
					}
				}
				f: u8 = 0
				if is_r {
					f |= hot_flag_bit(.Is_Rect)
					if col.a >= 1.0 - 1e-9 && (bm == .Normal || bm == .Compatible) {
						f |= hot_flag_bit(.Is_Opaque_Rect)
					}
				}
				if ais { f |= hot_flag_bit(.Alpha_Is_Shape) }

				pid := u32(len(draws_dyn))
				append(&draws_dyn, Cold_Draw_Payload{
					path       = path,
					rule       = rule,
					flatness   = st.flatness,
					color      = col,
					blend_mode = bm,
				})
				append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Fill_Path, dbb, f, cur_clip_layer, ctm_id, pid)
			}
			if view.kind == .Path_Stroke || view.kind == .Path_Fill_Stroke {
				col := gfx.RGBA_F64{f64(st.stroke_color[0]), f64(st.stroke_color[1]), f64(st.stroke_color[2]), f64(st.stroke_color[3])}
				dashes := ir_dashes_materialize(l, view.style_id, st, dash_cache, dash_cached, arena_alloc)
				ss := Stroke_Style{
					line_width   = st.line_width,
					line_cap     = ir_cap_to_gfx(st.line_cap),
					line_join    = ir_join_to_gfx(st.line_join),
					miter_limit  = st.miter_limit,
					dash_pattern = dashes,
					dash_phase   = st.dash_offset,
				}
				// Keep local bounds until all command indices are stable.
				dbb := local_bb
				stroke_count += 1
				f: u8 = hot_flag_bit(.Alpha_Is_Shape) if ais else 0
				pid := u32(len(draws_dyn))
				append(&draws_dyn, Cold_Draw_Payload{
					path         = path,
					stroke_style = ss,
					flatness     = st.flatness,
					color        = col,
					blend_mode   = bm,
				})
				append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Stroke_Path, dbb, f, cur_clip_layer, ctm_id, pid)
			}

		case .Clip_Path:
			cn, ok_c := ir.ledger_get_clip(l, view.payload_id)
			if !ok_c {
				continue
			}
			c_ctm_id := cn.ctm_id if int(cn.ctm_id) < len(ctms) else 0
			c_ctm := ctms[c_ctm_id]
			path, _ := ir_path_materialize(l, cn.path_id, path_cache, path_bb_cache, path_cached, arena_alloc)
			rule := ir_rule_to_raster(cn.rule)
			tmp_cmd := Render_Cmd{kind = .Clip_Path, path = path, rule = rule}
			dbb, is_r, _ := compute_cmd_bbox_for_ctm(tmp_cmd, c_ctm)
			// No command can observe the intermediate clip between two
			// adjacent W n operations. Both band backends use device bounds
			// for rects, including inverted bounds for a disjoint intersection.
			last := len(kinds_dyn)-1
			if is_r && last >= 0 && kinds_dyn[last] == .Clip_Path && hot_flag_has(flags_dyn[last], .Is_Rect) {
				prev := &bboxes_dyn[last]
				prev.x0, prev.y0 = max(prev.x0, dbb.x0), max(prev.y0, dbb.y0)
				prev.x1, prev.y1 = min(prev.x1, dbb.x1), min(prev.y1, dbb.y1)
				continue
			}
			f: u8 = hot_flag_bit(.Is_Rect) if is_r else 0
			cur_clip_layer = next_clip_layer
			next_clip_layer += 1
			pid := u32(len(draws_dyn))
			append(&draws_dyn, Cold_Draw_Payload{
				path     = path,
				rule     = rule,
				flatness = cn.flatness,
			})
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Clip_Path, dbb, f, cur_clip_layer, c_ctm_id, pid)

		case .Save_State:
			append(&clip_stack, cur_clip_layer)
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Save_State, gfx.RECT_EMPTY, 0, cur_clip_layer, 0, 0)

		case .Restore_State:
			if len(clip_stack) > 0 {
				cur_clip_layer = pop(&clip_stack)
			}
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Restore_State, gfx.RECT_EMPTY, 0, cur_clip_layer, 0, 0)

		case .Begin_Group:
			gd, ok_g := ir.ledger_get_group(l, view.payload_id)
			if !ok_g {
				continue
			}
			f: u8 = 0
			if gd.isolated { f |= hot_flag_bit(.Isolated) }
			if gd.knockout { f |= hot_flag_bit(.Knockout) }
			if .Alpha_Is_Shape in view.flags { f |= hot_flag_bit(.Alpha_Is_Shape) }
			pid := u32(len(groups_dyn))
			append(&groups_dyn, Cold_Group_Payload{
				group_alpha = f64(gd.alpha),
				blend_mode  = ir_blend_to_gfx(gd.blend_mode),
			})
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Begin_Group, gfx.RECT_EMPTY, f, cur_clip_layer, 0, pid)

		case .End_Group:
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .End_Group, gfx.RECT_EMPTY, 0, cur_clip_layer, 0, 0)

		case .Begin_SMask:
			smd, ok_sm := ir.ledger_get_smask(l, view.payload_id)
			if !ok_sm {
				continue
			}
			pid := u32(len(smasks_dyn))
			append(&smasks_dyn, gfx.Soft_Mask{
				kind         = .Luminosity if smd.kind == .Luminosity else .Alpha,
				has_bc       = smd.has_bc,
				bc           = smd.bc,
				tr_proc      = gfx.Transfer_Proc(smd.tr_proc),
				tr_user_data = smd.tr_user_data,
			})
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Begin_SMask, gfx.RECT_EMPTY, 0, cur_clip_layer, 0, pid)

		case .End_SMask:
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .End_SMask, gfx.RECT_EMPTY, 0, cur_clip_layer, 0, 0)

		case .Clear_SMask:
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Clear_SMask, gfx.RECT_EMPTY, 0, cur_clip_layer, 0, 0)

		case .Shading:
			sd, ok_s := ir.ledger_get_shading_draw(l, view.payload_id)
			if !ok_s || sd.shading_ptr == nil {
				continue
			}
			st, _ := ir.ledger_get_style(l, view.style_id)
			sh_ptr := (^Shading_Desc)(sd.shading_ptr)
			has_shape := sd.has_shape || (.Has_Shading_Shape in view.flags)
			has_pbc := sd.has_pattern_base_ctm || (.Has_Pattern_Base_CTM in view.flags)
			ais := st.alpha_is_shape || (.Alpha_Is_Shape in view.flags)
			path: Path
			if has_shape {
				path, _ = ir_path_materialize(l, sd.path_id, path_cache, path_bb_cache, path_cached, arena_alloc)
			}
			rule := ir_rule_to_raster(sd.rule)
			col := gfx.RGBA_F64{f64(st.fill_color[0]), f64(st.fill_color[1]), f64(st.fill_color[2]), f64(st.fill_color[3])}
			bm := ir_blend_to_gfx(st.blend_mode)
			pbc := ir_matrix_to_gfx(sd.pattern_base_ctm)

			tmp_cmd := Render_Cmd{
				kind              = .Fill_Shading,
				path              = path,
				rule              = rule,
				shading           = sh_ptr,
				has_shading_shape = has_shape,
			}
			dbb, is_r, unb := compute_cmd_bbox_for_ctm(tmp_cmd, eff_ctm)
			f: u8 = 0
			if is_r { f |= hot_flag_bit(.Is_Rect) }
			if unb { f |= hot_flag_bit(.Is_Unbounded) }
			if ais { f |= hot_flag_bit(.Alpha_Is_Shape) }
			if has_shape { f |= hot_flag_bit(.Has_Shading_Shape) }
			if has_pbc { f |= hot_flag_bit(.Has_Pattern_Base_Ctm) }

			pid := u32(len(draws_dyn))
			append(&draws_dyn, Cold_Draw_Payload{
				path             = path,
				rule             = rule,
				flatness         = st.flatness,
				color            = col,
				blend_mode       = bm,
				shading          = sh_ptr,
				pattern_base_ctm = pbc,
			})
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Fill_Shading, dbb, f, cur_clip_layer, ctm_id, pid)

		case .Fill_Pattern:
			pd, ok_p := ir.ledger_get_pattern_draw(l, view.payload_id)
			if !ok_p || pd.pattern_ptr == nil {
				continue
			}
			st, _ := ir.ledger_get_style(l, view.style_id)
			pat_ptr := (^Tiling_Pattern_Desc)(pd.pattern_ptr)
			path, _ := ir_path_materialize(l, pd.path_id, path_cache, path_bb_cache, path_cached, arena_alloc)
			rule := ir_rule_to_raster(pd.rule)
			has_pbc := pd.has_base_ctm || (.Has_Pattern_Base_CTM in view.flags)
			ais := st.alpha_is_shape || (.Alpha_Is_Shape in view.flags)
			col := gfx.RGBA_F64{f64(st.fill_color[0]), f64(st.fill_color[1]), f64(st.fill_color[2]), f64(st.fill_color[3])}
			bm := ir_blend_to_gfx(st.blend_mode)
			pbc := ir_matrix_to_gfx(pd.base_ctm)

			tmp_cmd := Render_Cmd{kind = .Fill_Pattern, path = path, rule = rule, pattern = pat_ptr}
			dbb, _, unb := compute_cmd_bbox_for_ctm(tmp_cmd, eff_ctm)
			f: u8 = 0
			if unb { f |= hot_flag_bit(.Is_Unbounded) }
			if ais { f |= hot_flag_bit(.Alpha_Is_Shape) }
			if has_pbc { f |= hot_flag_bit(.Has_Pattern_Base_Ctm) }

			pid := u32(len(draws_dyn))
			append(&draws_dyn, Cold_Draw_Payload{
				path             = path,
				rule             = rule,
				flatness         = st.flatness,
				color            = col,
				blend_mode       = bm,
				pattern          = pat_ptr,
				pattern_base_ctm = pbc,
			})
			append_hot(&kinds_dyn, &bboxes_dyn, &flags_dyn, &clids_dyn, &ctmids_dyn, &pids_dyn, .Fill_Pattern, dbb, f, cur_clip_layer, ctm_id, pid)

		case .Glyph_Run, .Image:
			// Handled via lowered paths/images in exec_graphics
		}
	}

	cnt := len(kinds_dyn)
	hot = Hot_Cmd_SoA{
		count          = cnt,
		kinds          = kinds_dyn[:],
		bboxes         = bboxes_dyn[:],
		flags          = flags_dyn[:],
		clip_layer_ids = clids_dyn[:],
		ctm_ids        = ctmids_dyn[:],
		payload_ids    = pids_dyn[:],
		allocator      = arena_alloc,
	}
	cold = Cold_Cmd_Payloads{
		ctms      = ctms,
		draws     = draws_dyn[:],
		groups    = groups_dyn[:],
		smasks    = smasks_dyn[:],
		allocator = arena_alloc,
	}
	if stroke_count > 0 {
		batch := Stroke_Bounds{&hot, &cold, min(8, 1 + stroke_count / 2048)}
		prepare_parallel(prepare_stroke_bounds, &batch, batch.jobs)
	}
	return hot, cold
}

@(private)
Stroke_Bounds :: struct {
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	jobs: int,
}

@(private)
prepare_stroke_bounds :: proc(ctx: rawptr, job: int) {
	b := (^Stroke_Bounds)(ctx)
	h := b.hot
	for i in job*h.count/b.jobs..<(job+1)*h.count/b.jobs {
		if h.kinds[i] != .Stroke_Path { continue }
		draw := &b.cold.draws[h.payload_ids[i]]
		path, ss := draw.path, draw.stroke_style
		eff_ctm := b.cold.ctms[h.ctm_ids[i]]
		local_bb := h.bboxes[i]
		dbb := gfx.RECT_EMPTY
		if len(path.points) > 0 && local_bb.x1 >= local_bb.x0 && local_bb.y1 >= local_bb.y0 {
			c0 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x0, local_bb.y0})
			c1 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x1, local_bb.y0})
			c2 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x0, local_bb.y1})
			c3 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x1, local_bb.y1})
			dbb = gfx.Rect_F64{
				min(min(c0.x, c1.x), min(c2.x, c3.x)),
				min(min(c0.y, c1.y), min(c2.y, c3.y)),
				max(max(c0.x, c1.x), max(c2.x, c3.x)),
				max(max(c0.y, c1.y), max(c2.y, c3.y)),
			}
			scale := gfx.matrix_max_scale(eff_ctm)
			dev_w := max(ss.line_width * scale, 1.0)
			miter := max(ss.miter_limit, 1.0) if ss.line_join == .Miter else (1.5 if ss.line_cap == .Square else 1.0)
			margin := 0.5 * dev_w * miter + 2.0
			dbb.x0 -= margin
			dbb.y0 -= margin
			dbb.x1 += margin
			dbb.y1 += margin
		}
		h.bboxes[i] = dbb
	}
}

// A Form invocation introduces q, its bounding clip and Q. When all
// clips cover the framebuffer and every paint is the same opaque fill,
// these scopes have no observable effect. Share the geometry so both
// backends can use their repeated source-over path (including AA edges).
@(private)
compact_repeated_fills :: proc(h: ^Hot_Cmd_SoA, cold: ^Cold_Cmd_Payloads, width, height: int) {
	first, count := -1, 0
	for i in 0..<h.count {
		bb := h.bboxes[i]
		#partial switch h.kinds[i] {
		case .Save_State, .Restore_State:
		case .Clip_Path:
			if !hot_flag_has(h.flags[i], .Is_Rect) ||
			   !(bb.x0 <= 0 && bb.y0 <= 0 && bb.x1 >= f64(width) && bb.y1 >= f64(height)) { return }
		case .Fill_Path:
			if h.flags[i] != 0 || bb.x1-bb.x0 < 1.5 || bb.y1-bb.y0 < 1.5 { return }
			d := &cold.draws[h.payload_ids[i]]
			if first < 0 {
				if d.color.a != 1 || d.blend_mode != .Normal { return }
				first = i
			} else {
				prev := &cold.draws[h.payload_ids[first]]
				if h.ctm_ids[i] != h.ctm_ids[first] || bb != h.bboxes[first] ||
				   prev.color != d.color || prev.blend_mode != d.blend_mode ||
				   prev.rule != d.rule || prev.flatness != d.flatness ||
				   !slice.equal(prev.path.verbs, d.path.verbs) ||
				   !slice.equal(prev.path.points, d.path.points) { return }
			}
			count += 1
		case:
			return
		}
	}
	if count < SHORTCUT_MIN_PLAN_CMDS { return }
	cold.draws[h.payload_ids[first]].opaque_repetitions = count
	h.count = 1
	h.kinds = h.kinds[first:first+1]
	h.bboxes = h.bboxes[first:first+1]
	h.flags = h.flags[first:first+1]
	h.clip_layer_ids = h.clip_layer_ids[first:first+1]
	h.ctm_ids = h.ctm_ids[first:first+1]
	h.payload_ids = h.payload_ids[first:first+1]
}

// render_ledger_parallel consumes an IR Display_Ledger directly via Hot_Cmd_SoA + Cold_Cmd_Payloads
// without creating an intermediate []Render_Cmd AoS array.
render_ledger_parallel :: proc(
	fb: ^Framebuffer,
	ledger: ^ir.Display_Ledger,
	cfg := Band_Config{},
) -> (stats: Render_Stats, err: Render_Error) {
	if fb == nil || fb.width <= 0 || fb.height <= 0 || fb.stride < fb.width * 4 {
		return stats, .Invalid_Target
	}
	if len(fb.pixels) < fb.stride * fb.height {
		return stats, .Invalid_Target
	}
	if ledger == nil {
		return stats, .Invalid_Target
	}

	arena: virtual.Arena
	if a_err := virtual.arena_init_growing(&arena, 256 * mem.Kilobyte); a_err != nil {
		return stats, .Alloc_Failed
	}
	defer virtual.arena_destroy(&arena)

	hot, cold := ledger_to_soa(ledger, virtual.arena_allocator(&arena))
	compact_repeated_fills(&hot, &cold, fb.width, fb.height)
	if hot.count == 0 {
		empty_hot := Hot_Cmd_SoA{}
		empty_cold := Cold_Cmd_Payloads{}
		return render_soa_parallel(fb, &empty_hot, &empty_cold, cfg)
	}
	return render_soa_parallel(fb, &hot, &cold, cfg)
}
