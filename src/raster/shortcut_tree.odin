package haydee_raster

import "core:math"
import "core:mem"
import gfx "../gfx"

SHORTCUT_TILE_PX       :: 16
SHORTCUT_LEAF_SIZE     :: 8
SHORTCUT_MIN_PLAN_CMDS :: 8

Hot_Cmd_Flag :: enum u8 {
	Is_Rect              = 0,
	Is_Opaque_Rect       = 1,
	Is_Unbounded         = 2,
	Isolated             = 3,
	Knockout             = 4,
	Alpha_Is_Shape       = 5,
	Has_Shading_Shape    = 6,
	Has_Pattern_Base_Ctm = 7,
}

hot_flag_has :: #force_inline proc "contextless" (flags: u8, bit: Hot_Cmd_Flag) -> bool {
	return (flags & (u8(1) << u8(bit))) != 0
}

hot_flag_bit :: #force_inline proc "contextless" (bit: Hot_Cmd_Flag) -> u8 {
	return u8(1) << u8(bit)
}

// Hot_Cmd_SoA holds compact hot per-command culling and dispatch arrays scanned linearly
// during BVH build, occluder testing, and per-band execution without touching cold payloads.
Hot_Cmd_SoA :: struct {
	count:          int,
	kinds:          []Cmd_Kind,
	bboxes:         []gfx.Rect_F64,
	flags:          []u8,
	clip_layer_ids: []u32,
	ctm_ids:        []u32,
	payload_ids:    []u32,
	allocator:      mem.Allocator,
}

Cold_Draw_Payload :: struct {
	opaque_repetitions: int, // whole-ledger identical fills, with per-paint rounding
	path:             Path,
	rule:             Fill_Rule,
	stroke_style:     Stroke_Style,
	flatness:         f64,
	color:            gfx.RGBA_F64,
	blend_mode:       gfx.Blend_Mode,
	shading:          ^Shading_Desc,
	pattern:          ^Tiling_Pattern_Desc,
	pattern_base_ctm: gfx.Matrix_2D,
}

Cold_Group_Payload :: struct {
	group_alpha: f64,
	blend_mode:  gfx.Blend_Mode,
}

Cold_Cmd_Payloads :: struct {
	ctms:      []gfx.Matrix_2D, // index 0 is always gfx.MATRIX_IDENTITY
	draws:     []Cold_Draw_Payload,
	groups:    []Cold_Group_Payload,
	smasks:    []gfx.Soft_Mask,
	allocator: mem.Allocator,
}

hot_cmd_soa_destroy :: proc(hot: ^Hot_Cmd_SoA) {
	if hot == nil {
		return
	}
	delete(hot.kinds, hot.allocator)
	delete(hot.bboxes, hot.allocator)
	delete(hot.flags, hot.allocator)
	delete(hot.clip_layer_ids, hot.allocator)
	delete(hot.ctm_ids, hot.allocator)
	delete(hot.payload_ids, hot.allocator)
	hot^ = {}
}

cold_cmd_payloads_destroy :: proc(cold: ^Cold_Cmd_Payloads) {
	if cold == nil {
		return
	}
	delete(cold.ctms, cold.allocator)
	delete(cold.draws, cold.allocator)
	delete(cold.groups, cold.allocator)
	delete(cold.smasks, cold.allocator)
	cold^ = {}
}

@(private)
compute_cmd_bbox_for_ctm :: proc(cmd: Render_Cmd, eff_ctm: gfx.Matrix_2D) -> (dev_bb: gfx.Rect_F64, is_rect: bool, is_unbounded: bool) {
	#partial switch cmd.kind {
	case .Fill_Path, .Stroke_Path, .Fill_Pattern, .Clip_Path:
		if len(cmd.path.points) == 0 {
			return gfx.RECT_EMPTY, false, false
		}
		local_bb := path_compute_bbox(cmd.path)
		if local_bb.x1 < local_bb.x0 || local_bb.y1 < local_bb.y0 {
			return gfx.RECT_EMPTY, false, false
		}
		if (cmd.kind == .Fill_Path || cmd.kind == .Fill_Pattern) && (local_bb.x1 <= local_bb.x0 || local_bb.y1 <= local_bb.y0) {
			return gfx.RECT_EMPTY, false, false
		}
		if cmd.kind == .Fill_Path || cmd.kind == .Clip_Path {
			if r, ok_r := is_axis_aligned_rect_path(cmd.path, eff_ctm); ok_r {
				return r, true, false
			}
		}
		c0 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x0, local_bb.y0})
		c1 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x1, local_bb.y0})
		c2 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x0, local_bb.y1})
		c3 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x1, local_bb.y1})
		dbb := gfx.Rect_F64{
			min(min(c0.x, c1.x), min(c2.x, c3.x)),
			min(min(c0.y, c1.y), min(c2.y, c3.y)),
			max(max(c0.x, c1.x), max(c2.x, c3.x)),
			max(max(c0.y, c1.y), max(c2.y, c3.y)),
		}
		if cmd.kind == .Stroke_Path {
			scale := gfx.matrix_max_scale(eff_ctm)
			dev_w := max(cmd.stroke_style.line_width * scale, 1.0)
			miter := max(cmd.stroke_style.miter_limit, 1.0) if cmd.stroke_style.line_join == .Miter else (1.5 if cmd.stroke_style.line_cap == .Square else 1.0)
			margin := 0.5 * dev_w * miter + 2.0
			dbb.x0 -= margin
			dbb.y0 -= margin
			dbb.x1 += margin
			dbb.y1 += margin
		}
		return dbb, false, false

	case .Fill_Shading:
		if cmd.has_shading_shape {
			if len(cmd.path.points) == 0 {
				return gfx.RECT_EMPTY, false, false
			}
			local_bb := path_compute_bbox(cmd.path)
			if local_bb.x1 <= local_bb.x0 || local_bb.y1 <= local_bb.y0 {
				return gfx.RECT_EMPTY, false, false
			}
			if r, ok_r := is_axis_aligned_rect_path(cmd.path, eff_ctm); ok_r {
				return r, true, false
			}
			c0 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x0, local_bb.y0})
			c1 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x1, local_bb.y0})
			c2 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x0, local_bb.y1})
			c3 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{local_bb.x1, local_bb.y1})
			dbb := gfx.Rect_F64{
				min(min(c0.x, c1.x), min(c2.x, c3.x)),
				min(min(c0.y, c1.y), min(c2.y, c3.y)),
				max(max(c0.x, c1.x), max(c2.x, c3.x)),
				max(max(c0.y, c1.y), max(c2.y, c3.y)),
			}
			return dbb, false, false
		}
		if cmd.shading != nil && cmd.shading.has_bbox {
			nb := gfx.rect_normalize(cmd.shading.bbox)
			if nb.x1 <= nb.x0 || nb.y1 <= nb.y0 {
				return gfx.RECT_EMPTY, false, false
			}
			c0 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{nb.x0, nb.y0})
			c1 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{nb.x1, nb.y0})
			c2 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{nb.x0, nb.y1})
			c3 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{nb.x1, nb.y1})
			dbb := gfx.Rect_F64{
				min(min(c0.x, c1.x), min(c2.x, c3.x)),
				min(min(c0.y, c1.y), min(c2.y, c3.y)),
				max(max(c0.x, c1.x), max(c2.x, c3.x)),
				max(max(c0.y, c1.y), max(c2.y, c3.y)),
			}
			return dbb, false, false
		}
		return gfx.RECT_EMPTY, false, true
	}
	return gfx.RECT_EMPTY, false, false
}

// render_cmds_to_soa packs AoS Render_Cmd slice into Hot_Cmd_SoA culling metadata and Cold_Cmd_Payloads.
render_cmds_to_soa :: proc(
	cmds: []Render_Cmd,
	parent_ctm := gfx.MATRIX_IDENTITY,
	allocator := context.allocator,
) -> (hot: Hot_Cmd_SoA, cold: Cold_Cmd_Payloads) {
	n := len(cmds)
	if n == 0 {
		return {}, {}
	}

	is_ident_parent := parent_ctm == gfx.MATRIX_IDENTITY

	hot = Hot_Cmd_SoA{
		count          = n,
		kinds          = make([]Cmd_Kind, n, allocator),
		bboxes         = make([]gfx.Rect_F64, n, allocator),
		flags          = make([]u8, n, allocator),
		clip_layer_ids = make([]u32, n, allocator),
		ctm_ids        = make([]u32, n, allocator),
		payload_ids    = make([]u32, n, allocator),
		allocator      = allocator,
	}

	ctms_dyn := make([dynamic]gfx.Matrix_2D, 1, max(min(n / 4, 256), 16), allocator)
	ctms_dyn[0] = gfx.MATRIX_IDENTITY

	draws_dyn  := make([dynamic]Cold_Draw_Payload, 0, n, allocator)
	groups_dyn := make([dynamic]Cold_Group_Payload, 0, 16, allocator)
	smasks_dyn := make([dynamic]gfx.Soft_Mask, 0, 16, allocator)

	clip_stack := make([dynamic]u32, 0, 32, context.temp_allocator)
	defer delete(clip_stack)
	cur_clip_layer: u32 = 0
	next_clip_layer: u32 = 1

	intern_ctm :: #force_inline proc(ctms: ^[dynamic]gfx.Matrix_2D, m: gfx.Matrix_2D) -> u32 {
		if m == gfx.MATRIX_IDENTITY {
			return 0
		}
		last := len(ctms^) - 1
		if last > 0 && ctms^[last] == m {
			return u32(last)
		}
		append(ctms, m)
		return u32(len(ctms^) - 1)
	}

	for cmd, i in cmds {
		hot.kinds[i] = cmd.kind
		hot.bboxes[i] = gfx.RECT_EMPTY
		hot.clip_layer_ids[i] = cur_clip_layer

		#partial switch cmd.kind {
		case .Fill_Path, .Stroke_Path, .Clip_Path, .Fill_Shading, .Fill_Pattern:
			eff_ctm := cmd.ctm if is_ident_parent else gfx.matrix_multiply(cmd.ctm, parent_ctm)
			dbb, is_r, unb := compute_cmd_bbox_for_ctm(cmd, eff_ctm)
			hot.bboxes[i] = dbb

			f: u8 = 0
			if is_r {
				f |= hot_flag_bit(.Is_Rect)
				if cmd.kind == .Fill_Path && cmd.color.a >= 1.0 - 1e-9 &&
				   (cmd.blend_mode == .Normal || cmd.blend_mode == .Compatible) {
					f |= hot_flag_bit(.Is_Opaque_Rect)
				}
			}
			if unb {
				f |= hot_flag_bit(.Is_Unbounded)
			}
			if cmd.alpha_is_shape {
				f |= hot_flag_bit(.Alpha_Is_Shape)
			}
			if cmd.has_shading_shape {
				f |= hot_flag_bit(.Has_Shading_Shape)
			}
			if cmd.has_pattern_base_ctm {
				f |= hot_flag_bit(.Has_Pattern_Base_Ctm)
			}
			hot.flags[i] = f
			hot.ctm_ids[i] = intern_ctm(&ctms_dyn, eff_ctm)

			pid := u32(len(draws_dyn))
			append(&draws_dyn, Cold_Draw_Payload{
				path             = cmd.path,
				rule             = cmd.rule,
				stroke_style     = cmd.stroke_style,
				flatness         = cmd.flatness,
				color            = cmd.color,
				blend_mode       = cmd.blend_mode,
				shading          = cmd.shading,
				pattern          = cmd.pattern,
				pattern_base_ctm = cmd.pattern_base_ctm,
			})
			hot.payload_ids[i] = pid

			if cmd.kind == .Clip_Path {
				cur_clip_layer = next_clip_layer
				next_clip_layer += 1
				hot.clip_layer_ids[i] = cur_clip_layer
			}

		case .Save_State:
			append(&clip_stack, cur_clip_layer)

		case .Restore_State:
			if len(clip_stack) > 0 {
				cur_clip_layer = pop(&clip_stack)
			}
			hot.clip_layer_ids[i] = cur_clip_layer

		case .Begin_Group:
			f: u8 = 0
			if cmd.isolated { f |= hot_flag_bit(.Isolated) }
			if cmd.knockout { f |= hot_flag_bit(.Knockout) }
			if cmd.alpha_is_shape { f |= hot_flag_bit(.Alpha_Is_Shape) }
			hot.flags[i] = f
			pid := u32(len(groups_dyn))
			append(&groups_dyn, Cold_Group_Payload{
				group_alpha = cmd.group_alpha,
				blend_mode  = cmd.blend_mode,
			})
			hot.payload_ids[i] = pid

		case .Begin_SMask:
			pid := u32(len(smasks_dyn))
			append(&smasks_dyn, cmd.smask)
			hot.payload_ids[i] = pid
		}
	}

	cold = Cold_Cmd_Payloads{
		ctms      = ctms_dyn[:],
		draws     = draws_dyn[:],
		groups    = groups_dyn[:],
		smasks    = smasks_dyn[:],
		allocator = allocator,
	}
	return hot, cold
}

@(private)
Shortcut_BVH_Node :: struct {
	bbox:          gfx.Rect_F64,
	has_unbounded: bool,
	left:          i32,
	right:         i32,
	cmd_lo:        i32,
	cmd_hi:        i32,
}

@(private)
Shortcut_Scope_Meta :: struct {
	empty_clip_end:        i32,
	match_idx:             i32,
	subtree_bbox:          gfx.Rect_F64,
	subtree_unbounded:     bool,
	balanced_no_clip_leak: bool,
}

@(private)
Shortcut_Run :: struct {
	start_cmd: i32,
	end_cmd:   i32,
	root_node: i32,
}

Shortcut_Plan :: struct {
	scopes:     []Shortcut_Scope_Meta,
	run_by_cmd: []i32,
	runs:       [dynamic]Shortcut_Run,
	nodes:      [dynamic]Shortcut_BVH_Node,
	allocator:  mem.Allocator,
}

@(private)
is_pure_draw_cmd_kind :: #force_inline proc "contextless" (k: Cmd_Kind) -> bool {
	return k == .Fill_Path || k == .Stroke_Path || k == .Fill_Shading || k == .Fill_Pattern
}

@(private)
build_bvh_subtree_soa :: proc(
	hot: ^Hot_Cmd_SoA,
	nodes: ^[dynamic]Shortcut_BVH_Node,
	lo, hi: int,
) -> i32 {
	if hi - lo <= SHORTCUT_LEAF_SIZE {
		bb := gfx.RECT_EMPTY
		unb := false
		bboxes := hot.bboxes
		flags  := hot.flags
		for i in lo..<hi {
			if hot_flag_has(flags[i], .Is_Unbounded) {
				unb = true
			} else if !gfx.rect_is_empty(bboxes[i]) {
				bb = gfx.rect_union(bb, bboxes[i])
			}
		}
		idx := i32(len(nodes))
		append(nodes, Shortcut_BVH_Node{
			bbox          = bb,
			has_unbounded = unb,
			left          = -1,
			right         = -1,
			cmd_lo        = i32(lo),
			cmd_hi        = i32(hi),
		})
		return idx
	}

	mid := lo + (hi - lo) / 2
	l_idx := build_bvh_subtree_soa(hot, nodes, lo, mid)
	r_idx := build_bvh_subtree_soa(hot, nodes, mid, hi)
	ln := nodes[l_idx]
	rn := nodes[r_idx]
	idx := i32(len(nodes))
	append(nodes, Shortcut_BVH_Node{
		bbox          = gfx.rect_union(ln.bbox, rn.bbox),
		has_unbounded = ln.has_unbounded || rn.has_unbounded,
		left          = l_idx,
		right         = r_idx,
		cmd_lo        = i32(lo),
		cmd_hi        = i32(hi),
	})
	return idx
}

shortcut_plan_build_soa :: proc(hot: ^Hot_Cmd_SoA, allocator := context.allocator) -> Shortcut_Plan {
	n := hot.count if hot != nil else 0
	plan := Shortcut_Plan{
		scopes     = make([]Shortcut_Scope_Meta, n, allocator),
		run_by_cmd = make([]i32, n, allocator),
		runs       = make([dynamic]Shortcut_Run, 0, 16, allocator),
		nodes      = make([dynamic]Shortcut_BVH_Node, 0, max(n / 4, 16), allocator),
		allocator  = allocator,
	}
	for &r in plan.run_by_cmd {
		r = -1
	}
	if hot == nil || n == 0 {
		return plan
	}

	Scope_Frame :: struct {
		open_idx:             i32,
		kind:                 Cmd_Kind,
		save_depth_at_entry:  int,
		smask_depth_at_entry: int,
		bbox:                 gfx.Rect_F64,
		unbounded:            bool,
		clip_leaked:          bool,
	}
	stack := make([dynamic]Scope_Frame, 0, 32, context.temp_allocator)
	defer delete(stack)

	save_depth := 0
	smask_depth := 0

	propagate_draw :: proc(stack: ^[dynamic]Scope_Frame, bb: gfx.Rect_F64, unb: bool) {
		if len(stack) == 0 {
			return
		}
		top := &stack[len(stack) - 1]
		if unb {
			top.unbounded = true
		} else if !gfx.rect_is_empty(bb) {
			top.bbox = gfx.rect_union(top.bbox, bb)
		}
	}

	kinds  := hot.kinds
	bboxes := hot.bboxes
	flags  := hot.flags

	for i in 0..<n {
		sm := &plan.scopes[i]
		sm.match_idx = -1
		sm.subtree_bbox = gfx.RECT_EMPTY

		switch kinds[i] {
		case .Fill_Path, .Stroke_Path, .Fill_Shading, .Fill_Pattern:
			propagate_draw(&stack, bboxes[i], hot_flag_has(flags[i], .Is_Unbounded))

		case .Save_State:
			append(&stack, Scope_Frame{
				open_idx             = i32(i),
				kind                 = .Save_State,
				save_depth_at_entry  = save_depth,
				smask_depth_at_entry = smask_depth,
				bbox                 = gfx.RECT_EMPTY,
			})
			save_depth += 1

		case .Restore_State:
			save_depth = max(save_depth - 1, 0)
			if len(stack) > 0 && stack[len(stack) - 1].kind == .Save_State {
				fr := pop(&stack)
				plan.scopes[fr.open_idx].match_idx = i32(i)
				plan.scopes[fr.open_idx].subtree_bbox = fr.bbox
				plan.scopes[fr.open_idx].subtree_unbounded = fr.unbounded
				propagate_draw(&stack, fr.bbox, fr.unbounded)
			} else {
				for &fr in stack {
					fr.clip_leaked = true
				}
			}

		case .Begin_Group:
			append(&stack, Scope_Frame{
				open_idx             = i32(i),
				kind                 = .Begin_Group,
				save_depth_at_entry  = save_depth,
				smask_depth_at_entry = smask_depth,
				bbox                 = gfx.RECT_EMPTY,
			})

		case .End_Group:
			if len(stack) > 0 && stack[len(stack) - 1].kind == .Begin_Group {
				fr := pop(&stack)
				om := &plan.scopes[fr.open_idx]
				om.match_idx = i32(i)
				om.subtree_bbox = fr.bbox
				om.subtree_unbounded = fr.unbounded
				om.balanced_no_clip_leak = !fr.clip_leaked &&
					(save_depth == fr.save_depth_at_entry) &&
					(smask_depth == fr.smask_depth_at_entry)
				propagate_draw(&stack, fr.bbox, fr.unbounded)
			} else {
				for &fr in stack {
					fr.clip_leaked = true
				}
			}

		case .Begin_SMask:
			append(&stack, Scope_Frame{
				open_idx             = i32(i),
				kind                 = .Begin_SMask,
				save_depth_at_entry  = save_depth,
				smask_depth_at_entry = smask_depth,
				bbox                 = gfx.RECT_EMPTY,
			})
			smask_depth += 1

		case .End_SMask:
			smask_depth = max(smask_depth - 1, 0)
			if len(stack) > 0 && stack[len(stack) - 1].kind == .Begin_SMask {
				fr := pop(&stack)
				om := &plan.scopes[fr.open_idx]
				om.match_idx = i32(i)
				om.subtree_bbox = fr.bbox
				om.subtree_unbounded = fr.unbounded
				om.balanced_no_clip_leak = (save_depth == fr.save_depth_at_entry)
			} else {
				for &fr in stack {
					fr.clip_leaked = true
				}
			}

		case .Clear_SMask:

		case .Clip_Path:
			if smask_depth == 0 {
				for &fr in stack {
					if fr.kind == .Begin_Group && save_depth <= fr.save_depth_at_entry {
						fr.clip_leaked = true
					}
				}
			}
		}
	}

	// Within each layer, intersection can only shrink. Once a band's
	// clip is empty, skip the rest of the paint/clip core in one jump.
	// State changes (including q/Q, masks and groups) delimit the layer.
	// Prefix and suffix draws retain their normal independent dispatch.
	end_layer := n
	for i := n-1; i >= 0; i -= 1 {
		if kinds[i] == .Clip_Path {
			plan.scopes[i].empty_clip_end = i32(end_layer)
		} else if !is_pure_draw_cmd_kind(kinds[i]) {
			end_layer = i
		}
	}

	// Build BVHs for contiguous pure-draw runs of length >= SHORTCUT_MIN_PLAN_CMDS scanning ONLY hot.kinds
	idx := 0
	for idx < n {
		if !is_pure_draw_cmd_kind(kinds[idx]) {
			idx += 1
			continue
		}
		end := idx + 1
		for end < n && is_pure_draw_cmd_kind(kinds[end]) {
			end += 1
		}
		if end - idx >= SHORTCUT_MIN_PLAN_CMDS {
			root := build_bvh_subtree_soa(hot, &plan.nodes, idx, end)
			run_idx := i32(len(plan.runs))
			append(&plan.runs, Shortcut_Run{
				start_cmd = i32(idx),
				end_cmd   = i32(end),
				root_node = root,
			})
			plan.run_by_cmd[idx] = run_idx
		}
		idx = end
	}

	return plan
}

shortcut_plan_build :: proc(cmds: []Render_Cmd, allocator := context.allocator) -> Shortcut_Plan {
	hot, cold := render_cmds_to_soa(cmds, gfx.MATRIX_IDENTITY, context.temp_allocator)
	defer hot_cmd_soa_destroy(&hot)
	defer cold_cmd_payloads_destroy(&cold)
	return shortcut_plan_build_soa(&hot, allocator)
}

shortcut_plan_destroy :: proc(plan: ^Shortcut_Plan) {
	if plan == nil {
		return
	}
	delete(plan.scopes, plan.allocator)
	delete(plan.run_by_cmd, plan.allocator)
	delete(plan.runs)
	delete(plan.nodes)
	plan^ = {}
}

// shortcut_subtree_window returns the tight clipped pixel Surf_Window inside [0..band_w) x [0..band_h)
// for a balanced Begin_Group or Begin_SMask command, or ok=false if static bounding cannot be proven.
@(private)
shortcut_subtree_window :: proc(
	plan: ^Shortcut_Plan,
	cmd_idx: int,
	band_y0_i, band_w, band_h: int,
	surf_win: Surf_Window,
	clip: ^Band_Clip_State,
	restrict_to_clip: bool,
) -> (win: Surf_Window, ok: bool) {
	if plan == nil || cmd_idx < 0 || cmd_idx >= len(plan.scopes) {
		return {}, false
	}
	m := &plan.scopes[cmd_idx]
	if m.match_idx <= i32(cmd_idx) || !m.balanced_no_clip_leak || m.subtree_unbounded {
		return {}, false
	}
	if gfx.rect_is_empty(m.subtree_bbox) {
		return Surf_Window{}, true
	}

	bx0 := max(int(math.floor(m.subtree_bbox.x0)), surf_win.x0)
	by0 := max(int(math.floor(m.subtree_bbox.y0)) - band_y0_i, surf_win.y0)
	bx1 := min(int(math.ceil(m.subtree_bbox.x1)), surf_win.x1)
	by1 := min(int(math.ceil(m.subtree_bbox.y1)) - band_y0_i, surf_win.y1)
	w := Surf_Window{bx0, by0, bx1, by1}

	if restrict_to_clip && clip != nil {
		if clip.kind == .Empty {
			return Surf_Window{}, true
		}
		if clip.kind == .Masked {
			cx0, cy0, cx1, cy1, ok_c := band_clip_active_bbox(clip)
			if !ok_c {
				return Surf_Window{}, true
			}
			cw := Surf_Window{
				x0 = int(math.floor(cx0)),
				y0 = int(math.floor(cy0)),
				x1 = int(math.ceil(cx1)),
				y1 = int(math.ceil(cy1)),
			}
			w = surf_window_intersect(w, cw)
		}
	}
	if surf_window_empty(w) {
		return Surf_Window{}, true
	}
	w.x0 = max(w.x0, 0)
	w.y0 = max(w.y0, 0)
	w.x1 = min(w.x1, band_w)
	w.y1 = min(w.y1, band_h)
	return w, true
}

// shortcut_query_draw_run_soa performs top-down BVH + reverse painter-order opaque occlusion
// culling purely over Hot_Cmd_SoA arrays, writing surviving command indices in ascending painter order.
@(private)
shortcut_query_draw_run_soa :: proc(
	plan: ^Shortcut_Plan,
	hot: ^Hot_Cmd_SoA,
	run_idx: int,
	active_win: Surf_Window,
	band_y0_i, band_w, band_h: int,
	clip: ^Band_Clip_State,
	can_occlude: bool,
	out_cmds: ^[dynamic]int,
) {
	clear(out_cmds)
	if plan == nil || hot == nil || run_idx < 0 || run_idx >= len(plan.runs) || surf_window_empty(active_win) {
		return
	}
	run := plan.runs[run_idx]
	nx := (band_w + SHORTCUT_TILE_PX - 1) / SHORTCUT_TILE_PX
	ny := (band_h + SHORTCUT_TILE_PX - 1) / SHORTCUT_TILE_PX
	n_tiles := nx * ny
	if nx <= 0 || ny <= 0 || n_tiles > 65536 {
		for k in int(run.start_cmd)..<int(run.end_cmd) {
			append(out_cmds, k)
		}
		return
	}

	tile_dead := make([]u8, n_tiles, context.temp_allocator)
	tile_clip_full: []bool
	if can_occlude {
		tile_clip_full = make([]bool, n_tiles, context.temp_allocator)
	}
	defer delete(tile_dead, context.temp_allocator)
	defer if can_occlude {
		delete(tile_clip_full, context.temp_allocator)
	}

	live_tiles := 0
	for ty in 0..<ny {
		y0 := ty * SHORTCUT_TILE_PX
		y1 := min(y0 + SHORTCUT_TILE_PX, band_h)
		for tx in 0..<nx {
			x0 := tx * SHORTCUT_TILE_PX
			x1 := min(x0 + SHORTCUT_TILE_PX, band_w)
			ti := ty * nx + tx
			if x1 <= active_win.x0 || x0 >= active_win.x1 || y1 <= active_win.y0 || y0 >= active_win.y1 {
				tile_dead[ti] = 1
				continue
			}
			if clip != nil && clip.kind != .Unclipped {
				if band_clip_rect_is_empty(clip, x0, y0, x1, y1) {
					tile_dead[ti] = 1
					continue
				}
				if can_occlude {
					tile_clip_full[ti] = band_clip_rect_is_full(clip, x0, y0, x1, y1)
				}
			} else if can_occlude {
				tile_clip_full[ti] = true
			}
			live_tiles += 1
		}
	}

	if live_tiles == 0 {
		return
	}

	bbox_has_live_tile :: #force_inline proc "contextless" (
		bb: gfx.Rect_F64,
		band_y0_f: f64,
		band_w, band_h, nx, ny: int,
		active_win: Surf_Window,
		tile_dead: []u8,
	) -> bool {
		if gfx.rect_is_empty(bb) {
			return false
		}
		bx0 := max(int(math.floor(bb.x0)), active_win.x0)
		by0 := max(int(math.floor(bb.y0 - band_y0_f)), active_win.y0)
		bx1 := min(int(math.ceil(bb.x1)), active_win.x1)
		by1 := min(int(math.ceil(bb.y1 - band_y0_f)), active_win.y1)
		if bx1 <= bx0 || by1 <= by0 {
			return false
		}
		tx0 := clamp(bx0 / SHORTCUT_TILE_PX, 0, nx - 1)
		tx1 := clamp((bx1 - 1) / SHORTCUT_TILE_PX, 0, nx - 1)
		ty0 := clamp(by0 / SHORTCUT_TILE_PX, 0, ny - 1)
		ty1 := clamp((by1 - 1) / SHORTCUT_TILE_PX, 0, ny - 1)
		for ty in ty0..=ty1 {
			row_off := ty * nx
			for tx in tx0..=tx1 {
				if tile_dead[row_off + tx] == 0 {
					return true
				}
			}
		}
		return false
	}

	hot_bboxes := hot.bboxes
	hot_flags  := hot.flags
	band_y0_f  := f64(band_y0_i)
	stack: [64]i32
	sp := 0
	stack[0] = run.root_node
	sp = 1

	for sp > 0 && live_tiles > 0 {
		sp -= 1
		node := plan.nodes[stack[sp]]
		if !node.has_unbounded && !bbox_has_live_tile(node.bbox, band_y0_f, band_w, band_h, nx, ny, active_win, tile_dead) {
			continue
		}
		if node.left >= 0 {
			// Push left FIRST so right pops FIRST (reverse painter's order!)
			if sp + 2 <= len(stack) {
				stack[sp] = node.left
				stack[sp + 1] = node.right
				sp += 2
			}
			continue
		}
		// Leaf: walk backward cmd_hi-1 .. cmd_lo scanning ONLY compact hot arrays
		for k := int(node.cmd_hi) - 1; k >= int(node.cmd_lo); k -= 1 {
			if live_tiles == 0 {
				break
			}
			f := hot_flags[k]
			bb := hot_bboxes[k]
			if !hot_flag_has(f, .Is_Unbounded) && !bbox_has_live_tile(bb, band_y0_f, band_w, band_h, nx, ny, active_win, tile_dead) {
				continue
			}
			append(out_cmds, k)
			if can_occlude && hot_flag_has(f, .Is_Opaque_Rect) {
				rx0 := max(bb.x0, f64(active_win.x0))
				ry0 := max(bb.y0 - band_y0_f, f64(active_win.y0))
				rx1 := min(bb.x1, f64(active_win.x1))
				ry1 := min(bb.y1 - band_y0_f, f64(active_win.y1))
				if rx1 > rx0 && ry1 > ry0 {
					pix_x0 := int(math.ceil(rx0))
					pix_y0 := int(math.ceil(ry0))
					pix_x1 := int(math.floor(rx1))
					pix_y1 := int(math.floor(ry1))
					tx0 := (pix_x0 + SHORTCUT_TILE_PX - 1) / SHORTCUT_TILE_PX
					ty0 := (pix_y0 + SHORTCUT_TILE_PX - 1) / SHORTCUT_TILE_PX
					tx1 := pix_x1 / SHORTCUT_TILE_PX
					ty1 := pix_y1 / SHORTCUT_TILE_PX
					if pix_x1 >= band_w { tx1 = nx }
					if pix_y1 >= band_h { ty1 = ny }
					for ty in ty0..<min(ty1, ny) {
						row_off := ty * nx
						for tx in tx0..<min(tx1, nx) {
							ti := row_off + tx
							if tile_dead[ti] == 0 && tile_clip_full[ti] {
								tile_dead[ti] = 1
								live_tiles -= 1
							}
						}
					}
				}
			}
		}
	}

	// Reverse out_cmds back into ascending painter's order
	i := 0
	j := len(out_cmds^) - 1
	for i < j {
		out_cmds^[i], out_cmds^[j] = out_cmds^[j], out_cmds^[i]
		i += 1
		j -= 1
	}
}
