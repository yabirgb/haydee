package haydee_raster

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:thread"
import gfx "../gfx"

DEFAULT_BAND_HEIGHT :: 32

Cmd_Kind :: enum u8 {
	Fill_Path,
	Stroke_Path,
	Clip_Path,
	Save_State,
	Restore_State,
	Begin_Group,
	End_Group,
	Begin_SMask,
	End_SMask,
	Clear_SMask,
	Fill_Shading,
	Fill_Pattern,
}

Render_Cmd :: struct {
	kind:                 Cmd_Kind,
	path:                 Path,
	rule:                 Fill_Rule,
	stroke_style:         Stroke_Style,
	ctm:                  gfx.Matrix_2D,
	flatness:             f64,
	color:                gfx.RGBA_F64,
	blend_mode:           gfx.Blend_Mode,
	alpha_is_shape:       bool,

	// Group fields (Begin_Group)
	isolated:             bool,
	knockout:             bool,
	group_alpha:          f64,

	// Soft Mask fields (Begin_SMask)
	smask:                gfx.Soft_Mask,

	// Shading fields (Fill_Shading)
	shading:              ^Shading_Desc,
	has_shading_shape:    bool,

	// Tiling Pattern fields (Fill_Pattern)
	pattern:              ^Tiling_Pattern_Desc,
	has_pattern_base_ctm: bool,
	pattern_base_ctm:     gfx.Matrix_2D,
}

Framebuffer :: struct {
	width:      int,
	height:     int,
	stride:     int, // bytes per row (>= width * 4)
	pixels:     []u8,
	alpha_mode: Output_Alpha_Mode,
}

Band_Config :: struct {
	band_height:  int, // default 32
	thread_count: int, // 0 = auto core count; 1 = single-threaded inline
	clear_color:  gfx.RGBA_F64,
}

Render_Error :: enum u8 {
	None,
	Invalid_Target,
	Overflow_Dimensions,
	Alloc_Failed,
}

Render_Stats :: struct {
	bands_rendered: int,
	threads_used:   int,
}

framebuffer_alloc :: proc(
	fb: ^Framebuffer,
	width, height: int,
	alpha_mode := Output_Alpha_Mode.Straight_RGBA8,
	allocator := context.allocator,
) -> Render_Error {
	if fb == nil || width <= 0 || height <= 0 {
		return .Invalid_Target
	}
	stride, ov1 := intrinsics.overflow_mul(width, 4)
	if ov1 || stride <= 0 {
		return .Overflow_Dimensions
	}
	total, ov2 := intrinsics.overflow_mul(stride, height)
	if ov2 || total <= 0 {
		return .Overflow_Dimensions
	}
	buf, err := make([]u8, total, allocator)
	if err != nil {
		return .Alloc_Failed
	}
	fb^ = Framebuffer{
		width      = width,
		height     = height,
		stride     = stride,
		pixels     = buf,
		alpha_mode = alpha_mode,
	}
	return .None
}

framebuffer_destroy :: proc(fb: ^Framebuffer, allocator := context.allocator) {
	if fb == nil {
		return
	}
	delete(fb.pixels, allocator)
	fb^ = {}
}

@(private)
cmd_band_intersects :: proc(cmd: Render_Cmd, eff_ctm: gfx.Matrix_2D, band_y0, band_y1, band_w: f64, pre_bbox: ^gfx.Rect_F64 = nil) -> bool {
	if cmd.kind != .Fill_Path && cmd.kind != .Stroke_Path && cmd.kind != .Clip_Path && cmd.kind != .Fill_Pattern {
		return true
	}
	if len(cmd.path.points) == 0 {
		return false
	}
	bbox := pre_bbox^ if pre_bbox != nil else path_compute_bbox(cmd.path)
	if bbox.x1 < bbox.x0 || bbox.y1 < bbox.y0 {
		return cmd.kind == .Clip_Path
	}
	// Zero-area paths (e.g. horizontal/vertical lines or single points) still have positive area when stroked
	if (cmd.kind == .Fill_Path || cmd.kind == .Fill_Pattern) && (bbox.x1 <= bbox.x0 || bbox.y1 <= bbox.y0) {
		return false
	}
	// Transform corners directly without gfx.matrix_transform_rect (which treats zero-width/height bboxes as empty)
	c0 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{bbox.x0, bbox.y0})
	c1 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{bbox.x1, bbox.y0})
	c2 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{bbox.x0, bbox.y1})
	c3 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{bbox.x1, bbox.y1})
	dev_y0 := min(min(c0.y, c1.y), min(c2.y, c3.y))
	dev_y1 := max(max(c0.y, c1.y), max(c2.y, c3.y))
	dev_x0 := min(min(c0.x, c1.x), min(c2.x, c3.x))
	dev_x1 := max(max(c0.x, c1.x), max(c2.x, c3.x))
	margin := 0.0
	if cmd.kind == .Stroke_Path {
		scale := max(gfx.matrix_max_scale(eff_ctm), 1.0)
		w := max(cmd.stroke_style.line_width, 1.0)
		miter := max(cmd.stroke_style.miter_limit, 1.0)
		margin = 0.5 * w * scale * miter + 2.0
	}
	if dev_y1 + margin <= band_y0 || dev_y0 - margin >= band_y1 {
		return cmd.kind == .Clip_Path
	}
	if cmd.kind == .Stroke_Path && (dev_x0 - margin >= band_w || dev_x1 + margin <= 0.0) {
		return false
	}
	return true
}

@(private)
is_axis_aligned_rect_path :: proc(path: Path, ctm: gfx.Matrix_2D) -> (r: gfx.Rect_F64, ok: bool) {
	if abs(ctm.b) > 1e-12 || abs(ctm.c) > 1e-12 {
		return {}, false
	}
	if len(path.verbs) != 5 || len(path.points) != 4 {
		return {}, false
	}
	if path.verbs[0] != .Move_To || path.verbs[1] != .Line_To ||
	   path.verbs[2] != .Line_To || path.verbs[3] != .Line_To ||
	   path.verbs[4] != .Close {
		return {}, false
	}
	p0 := gfx.matrix_transform_point(ctm, path.points[0])
	p1 := gfx.matrix_transform_point(ctm, path.points[1])
	p2 := gfx.matrix_transform_point(ctm, path.points[2])
	p3 := gfx.matrix_transform_point(ctm, path.points[3])

	horiz_first := abs(p0.y - p1.y) <= 1e-12 && abs(p1.x - p2.x) <= 1e-12 &&
	               abs(p2.y - p3.y) <= 1e-12 && abs(p3.x - p0.x) <= 1e-12
	vert_first  := abs(p0.x - p1.x) <= 1e-12 && abs(p1.y - p2.y) <= 1e-12 &&
	               abs(p2.x - p3.x) <= 1e-12 && abs(p3.y - p0.y) <= 1e-12
	if !horiz_first && !vert_first {
		return {}, false
	}
	return gfx.rect_normalize(gfx.Rect_F64{p0.x, p0.y, p2.x, p2.y}), true
}

@(private)
MAX_SMASK_DEPTH :: 16

@(private)
Band_State_Stack_Frame :: struct {
	has_smask: bool,
	smask_cov: []f32,
}

@(private)
Exec_Layer :: struct {
	surf_stack:         [dynamic]^Band_Surface,
	clip_state:         ^Band_Clip_State,
	smask_stack:        [dynamic]Band_State_Stack_Frame,
	group_saved_smasks: [dynamic][]f32,
	active_smask:       []f32,
	smask_desc:         gfx.Soft_Mask,
}

@(private)
exec_cmds_onto_surface :: proc(
	root_surf: ^Band_Surface,
	cmds: []Render_Cmd,
	parent_ctm: gfx.Matrix_2D,
	band_y0_i, band_w, band_h: int,
	pat_ctx: ^Pattern_Exec_Ctx,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
	pre_clip: ^Band_Clip_State = nil,
	pre_bboxes: []gfx.Rect_F64 = nil,
) {
	alloc := virtual.arena_allocator(arena)
	band_y0 := f64(band_y0_i)
	band_y1 := f64(band_y0_i + band_h)

	active_clip_root := pre_clip
	if active_clip_root == nil {
		active_clip_root, _ = new(Band_Clip_State, alloc)
		band_clip_init(active_clip_root, band_w, band_h, alloc)
	}

	layers := make([dynamic]Exec_Layer, 0, 4, alloc)
	root_layer := Exec_Layer{
		surf_stack         = make([dynamic]^Band_Surface, 0, 8, alloc),
		clip_state         = active_clip_root,
		smask_stack        = make([dynamic]Band_State_Stack_Frame, 0, 16, alloc),
		group_saved_smasks = make([dynamic][]f32, 0, 8, alloc),
	}
	append(&root_layer.surf_stack, root_surf)
	append(&layers, root_layer)
	skip_smask_depth := 0

	scratch: Scanline_Scratch
	scanline_scratch_init(&scratch, band_w, alloc)

	edges := make([dynamic]Band_Edge, 0, 256, alloc)
	cov_buf := make([]f32, band_w * band_h, alloc)
	dot_cov_buf: []f32
	dot_cov_zeroed := false

	for cmd, cmd_idx in cmds {
		pre_bb: ^gfx.Rect_F64 = &pre_bboxes[cmd_idx] if cmd_idx < len(pre_bboxes) else nil
		if skip_smask_depth > 0 {
			if cmd.kind == .Begin_SMask {
				skip_smask_depth += 1
			} else if cmd.kind == .End_SMask {
				skip_smask_depth -= 1
			}
			continue
		}

		cmd_tmp := virtual.arena_temp_begin(scratch_arena)
		defer virtual.arena_temp_end(cmd_tmp)

		cur := &layers[len(layers) - 1]
		cur_surf := cur.surf_stack[len(cur.surf_stack) - 1]
		cur_clip := cur.clip_state
		eff_ctm := gfx.matrix_multiply(cmd.ctm, parent_ctm)

		eff_color := cmd.color
		if pat_ctx != nil && pat_ctx.is_uncolored {
			eff_color.r = pat_ctx.uncolored_rgb[0]
			eff_color.g = pat_ctx.uncolored_rgb[1]
			eff_color.b = pat_ctx.uncolored_rgb[2]
		}

		switch cmd.kind {
		case .Save_State:
			band_clip_save(cur_clip)
			append(&cur.smask_stack, Band_State_Stack_Frame{
				has_smask = cur.active_smask != nil,
				smask_cov = cur.active_smask,
			})

		case .Restore_State:
			band_clip_restore(cur_clip)
			if len(cur.smask_stack) > 0 {
				frame := pop(&cur.smask_stack)
				cur.active_smask = frame.smask_cov if frame.has_smask else nil
			}

		case .Begin_SMask:
			if len(layers) >= MAX_SMASK_DEPTH {
				skip_smask_depth = 1
				continue
			}
			s_surf, ok_sm := band_surface_alloc(band_w, band_h, true, false, 1.0, .Normal, alloc)
			if !ok_sm {
				skip_smask_depth = 1
				continue
			}
			s_ptr, _ := new(Band_Surface, alloc)
			s_ptr^ = s_surf
			s_clip, _ := new(Band_Clip_State, alloc)
			band_clip_init(s_clip, band_w, band_h, alloc)

			new_layer := Exec_Layer{
				surf_stack         = make([dynamic]^Band_Surface, 0, 4, alloc),
				clip_state         = s_clip,
				smask_stack        = make([dynamic]Band_State_Stack_Frame, 0, 8, alloc),
				group_saved_smasks = make([dynamic][]f32, 0, 4, alloc),
				smask_desc         = cmd.smask,
			}
			append(&new_layer.surf_stack, s_ptr)
			append(&layers, new_layer)

		case .End_SMask:
			if len(layers) <= 1 {
				continue
			}
			finished := pop(&layers)
			for len(finished.surf_stack) > 1 {
				ch := pop(&finished.surf_stack)
				pr := finished.surf_stack[len(finished.surf_stack) - 1]
				composite_group_onto_parent(ch, pr, band_w, band_h, finished.clip_state)
			}
			new_mask := make([]f32, band_w * band_h, alloc)
			evaluate_smask_band(finished.smask_desc, finished.surf_stack[0], band_w, band_h, new_mask)
			layers[len(layers) - 1].active_smask = new_mask

		case .Clear_SMask:
			cur.active_smask = nil

		case .Begin_Group:
			if len(cur.surf_stack) >= MAX_GROUP_DEPTH {
				continue
			}
			grp, ok_grp := band_surface_alloc(
				band_w,
				band_h,
				cmd.isolated,
				cmd.knockout,
				cmd.group_alpha,
				cmd.blend_mode,
				alloc,
			)
			if !ok_grp {
				continue
			}
			parent := cur.surf_stack[len(cur.surf_stack) - 1]
			if !cmd.isolated {
				copy(grp.pixels, parent.pixels)
				copy(grp.initial_backdrop, parent.pixels)
			}
			append(&cur.group_saved_smasks, cur.active_smask)
			if cur.active_smask != nil {
				grp.has_smask = true
				grp.smask_cov = cur.active_smask
				cur.active_smask = nil
			}
			grp_ptr, _ := new(Band_Surface, alloc)
			grp_ptr^ = grp
			append(&cur.surf_stack, grp_ptr)

		case .End_Group:
			if len(cur.surf_stack) <= 1 {
				continue
			}
			child := pop(&cur.surf_stack)
			parent := cur.surf_stack[len(cur.surf_stack) - 1]
			composite_group_onto_parent(child, parent, band_w, band_h, cur_clip)
			if len(cur.group_saved_smasks) > 0 {
				cur.active_smask = pop(&cur.group_saved_smasks)
			}

		case .Clip_Path:
			if cur_clip.kind == .Empty {
				continue
			}
			if r, is_rect := is_axis_aligned_rect_path(cmd.path, eff_ctm); is_rect {
				band_clip_apply_rect(cur_clip, r.x0, r.y0 - band_y0, r.x1, r.y1 - band_y0)
				continue
			}
			clear(&edges)
			flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(&edges, cmd.path, eff_ctm, 0.0, band_y0, band_w, band_h, flatness)
			band_clip_apply_edges(cur_clip, edges[:], cmd.rule)

		case .Fill_Path:
			if cur_clip.kind == .Empty || eff_color.a <= 0.0 {
				continue
			}
			if !cmd_band_intersects(cmd, eff_ctm, band_y0, band_y1, f64(band_w), pre_bb) {
				continue
			}
			clear(&edges)
			flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(&edges, cmd.path, eff_ctm, 0.0, band_y0, band_w, band_h, flatness)
			if len(edges) == 0 {
				continue
			}
			rasterize_band_edges(edges[:], cmd.rule, band_w, band_h, &scratch, cov_buf, 1.0)
			cur_smask := cur.active_smask
			for row in 0..<band_h {
				row_cov := cov_buf[row * band_w : (row + 1) * band_w]
				band_clip_mask_row(cur_clip, row, row_cov)
				sm_row: []f32 = nil
				if cur_smask != nil {
					sm_row = cur_smask[row * band_w : (row + 1) * band_w]
				}
				composite_coverage_row(
					cur_surf,
					row,
					band_w,
					row_cov,
					sm_row,
					eff_color,
					cmd.alpha_is_shape,
					cmd.blend_mode,
				)
			}

		case .Stroke_Path:
			if cur_clip.kind == .Empty || eff_color.a <= 0.0 {
				continue
			}
			if !cmd_band_intersects(cmd, eff_ctm, band_y0, band_y1, f64(band_w), pre_bb) {
				continue
			}
			clear(&edges)
			if cmd.stroke_style.line_cap == .Round && len(dot_cov_buf) == 0 {
				dot_cov_buf = make([]f32, band_w * band_h, alloc)
			}
			flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
			cov_scale, has_dots := flatten_stroke_with_dot_cov(
				&edges,
				dot_cov_buf,
				&dot_cov_zeroed,
				cmd.path,
				cmd.stroke_style,
				eff_ctm,
				0.0,
				band_y0,
				band_w,
				band_h,
				flatness,
			)
			if (len(edges) == 0 && !has_dots) || cov_scale <= 0.0 {
				if has_dots { dot_cov_zeroed = false }
				continue
			}

			use_cov := cov_buf
			if len(edges) > 0 {
				rasterize_band_edges(edges[:], .Non_Zero, band_w, band_h, &scratch, cov_buf, cov_scale)
				if has_dots {
					scale_f := f32(gfx.clamp01(cov_scale))
					for i in 0..<band_w * band_h {
						if dot_cov_buf[i] > 0.0 {
							cov_buf[i] = min(1.0, cov_buf[i] + dot_cov_buf[i] * scale_f)
						}
					}
					dot_cov_zeroed = false
				}
			} else {
				use_cov = dot_cov_buf
				if cov_scale < 1.0 {
					scale_f := f32(gfx.clamp01(cov_scale))
					for i in 0..<band_w * band_h {
						use_cov[i] *= scale_f
					}
				}
				dot_cov_zeroed = false
			}

			cur_smask := cur.active_smask
			for row in 0..<band_h {
				row_cov := use_cov[row * band_w : (row + 1) * band_w]
				band_clip_mask_row(cur_clip, row, row_cov)
				sm_row: []f32 = nil
				if cur_smask != nil {
					sm_row = cur_smask[row * band_w : (row + 1) * band_w]
				}
				composite_coverage_row(
					cur_surf,
					row,
					band_w,
					row_cov,
					sm_row,
					eff_color,
					cmd.alpha_is_shape,
					cmd.blend_mode,
				)
			}

		case .Fill_Shading:
			if cur_clip.kind == .Empty || cmd.shading == nil || eff_color.a <= 0.0 {
				continue
			}
			sh_alpha := eff_color.a
			cur_smask := cur.active_smask
			if cmd.has_shading_shape {
				clear(&edges)
				flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
				flatten_path_to_band_edges(&edges, cmd.path, eff_ctm, 0.0, band_y0, band_w, band_h, flatness)
				if len(edges) == 0 {
					continue
				}
				rasterize_band_edges(edges[:], cmd.rule, band_w, band_h, &scratch, cov_buf, 1.0)
				sh_ctm := parent_ctm
				if cmd.has_pattern_base_ctm {
					sh_ctm = gfx.matrix_multiply(cmd.pattern_base_ctm, parent_ctm)
				}
				rasterize_shading_band(
					cur_surf,
					cmd.shading,
					sh_ctm,
					band_y0_i,
					band_w,
					band_h,
					cur_clip,
					cur_smask,
					cov_buf,
					sh_alpha,
					cmd.blend_mode,
					virtual.arena_allocator(scratch_arena),
				)
			} else {
				rasterize_shading_band(
					cur_surf,
					cmd.shading,
					eff_ctm,
					band_y0_i,
					band_w,
					band_h,
					cur_clip,
					cur_smask,
					nil,
					sh_alpha,
					cmd.blend_mode,
					virtual.arena_allocator(scratch_arena),
				)
			}

		case .Fill_Pattern:
			if cur_clip.kind == .Empty || cmd.pattern == nil || eff_color.a <= 0.0 {
				continue
			}
			if !cmd_band_intersects(cmd, eff_ctm, band_y0, band_y1, f64(band_w), pre_bb) {
				continue
			}
			clear(&edges)
			flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(&edges, cmd.path, eff_ctm, 0.0, band_y0, band_w, band_h, flatness)
			if len(edges) == 0 {
				continue
			}
			rasterize_band_edges(edges[:], cmd.rule, band_w, band_h, &scratch, cov_buf, 1.0)

			bb_local := pre_bb^ if pre_bb != nil else path_compute_bbox(cmd.path)
			shape_bbox_dev := gfx.matrix_transform_rect(eff_ctm, bb_local)
			base_ctm := parent_ctm
			if cmd.has_pattern_base_ctm {
				base_ctm = gfx.matrix_multiply(cmd.pattern_base_ctm, parent_ctm)
			}
			cur_smask := cur.active_smask
			render_pattern_fill_onto_surface(
				cur_surf,
				cmd.pattern,
				cov_buf,
				shape_bbox_dev,
				base_ctm,
				band_y0_i,
				band_w,
				band_h,
				cur_clip,
				cur_smask,
				eff_color,
				cmd.blend_mode,
				pat_ctx,
				arena,
				scratch_arena,
			)
		}
	}

	for len(layers) > 1 {
		finished := pop(&layers)
		for len(finished.surf_stack) > 1 {
			ch := pop(&finished.surf_stack)
			pr := finished.surf_stack[len(finished.surf_stack) - 1]
			composite_group_onto_parent(ch, pr, band_w, band_h, finished.clip_state)
		}
	}
	root_l := &layers[0]
	for len(root_l.surf_stack) > 1 {
		child := pop(&root_l.surf_stack)
		parent := root_l.surf_stack[len(root_l.surf_stack) - 1]
		composite_group_onto_parent(child, parent, band_w, band_h, root_l.clip_state)
	}
}

@(private)
exec_tile_cmds_with_clip :: proc(
	pat_surf: ^Band_Surface,
	tile_clip_cmd: Render_Cmd,
	pat_cmds: []Render_Cmd,
	tile_mat: gfx.Matrix_2D,
	band_y0_i, band_w, band_h: int,
	pat_ctx: ^Pattern_Exec_Ctx,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
) {
	tile_mark := virtual.arena_temp_begin(arena)
	defer virtual.arena_temp_end(tile_mark)

	alloc := virtual.arena_allocator(arena)
	tile_clip: Band_Clip_State
	band_clip_init(&tile_clip, band_w, band_h, alloc)

	// Apply tile BBox clip in tile_mat space
	edges := make([dynamic]Band_Edge, 0, 16, alloc)
	flatten_path_to_band_edges(&edges, tile_clip_cmd.path, tile_mat, 0.0, f64(band_y0_i), band_w, band_h, 1.0)
	band_clip_apply_edges(&tile_clip, edges[:], .Non_Zero)
	if tile_clip.kind == .Empty {
		return
	}

	exec_cmds_onto_surface(
		pat_surf,
		pat_cmds,
		tile_mat,
		band_y0_i,
		band_w,
		band_h,
		pat_ctx,
		arena,
		scratch_arena,
		&tile_clip,
	)
}

@(private)
render_single_band :: proc(
	fb: ^Framebuffer,
	cmds: []Render_Cmd,
	clear_color: gfx.RGBA_F64,
	band_y0_i, band_h: int,
	pat_cache: ^Pattern_Measure_Cache,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
	pre_bboxes: []gfx.Rect_F64 = nil,
) {
	virtual.arena_free_all(arena)
	virtual.arena_free_all(scratch_arena)
	alloc := virtual.arena_allocator(arena)
	scratch_alloc := virtual.arena_allocator(scratch_arena)

	prev_temp := context.temp_allocator
	context.temp_allocator = scratch_alloc
	defer context.temp_allocator = prev_temp

	band_w := fb.width
	root_surf, ok_root := band_surface_alloc(band_w, band_h, true, false, 1.0, .Normal, alloc)
	if !ok_root {
		return
	}
	band_surface_clear_rgba(&root_surf, clear_color)

	band_memo: Band_Pattern_Memo
	band_pattern_memo_init(&band_memo)
	defer band_pattern_memo_destroy(&band_memo)

	pat_calls := 0
	pat_ctx := Pattern_Exec_Ctx{
		cache      = pat_cache,
		band_memo  = &band_memo,
		call_count = &pat_calls,
	}
	exec_cmds_onto_surface(
		&root_surf,
		cmds,
		gfx.MATRIX_IDENTITY,
		band_y0_i,
		band_w,
		band_h,
		&pat_ctx,
		arena,
		scratch_arena,
		nil,
		pre_bboxes,
	)

	for row in 0..<band_h {
		dst_y := band_y0_i + row
		dst_off := dst_y * fb.stride
		row_px := root_surf.pixels[row * band_w : (row + 1) * band_w]
		pack_band_rgba8(row_px, fb.pixels[dst_off : dst_off + band_w * 4], fb.alpha_mode)
	}
}

@(private)
Band_Job_Shared :: struct {
	fb:          ^Framebuffer,
	cmds:        []Render_Cmd,
	pre_bboxes:  []gfx.Rect_F64,
	clear_color: gfx.RGBA_F64,
	band_height: int,
	total_bands: int,
	next_band:   int, // atomic cursor
	pat_cache:   ^Pattern_Measure_Cache,
}

@(private)
Worker_Task_Arg :: struct {
	shared:        ^Band_Job_Shared,
	arena:         virtual.Arena,
	scratch_arena: virtual.Arena,
}

@(private)
Persistent_Worker_Arena :: struct {
	arena:         virtual.Arena,
	scratch_arena: virtual.Arena,
}

@(private)
Persistent_Task_Arg :: struct {
	shared:     ^Band_Job_Shared,
	worker_idx: int,
}

@(private)
Persistent_Band_Pool :: struct {
	mu:         sync.Mutex,
	inited:     bool,
	failed:     bool,
	pool:       thread.Pool,
	workers:    []Persistent_Worker_Arena,
}

@(private)
g_band_pool: Persistent_Band_Pool

@(private)
ensure_persistent_pool :: proc() -> bool {
	if g_band_pool.inited {
		return true
	}
	if g_band_pool.failed {
		return false
	}
	max_workers := clamp(os.get_processor_core_count(), 2, 16)
	workers, err := make([]Persistent_Worker_Arena, max_workers, runtime.heap_allocator())
	if err != nil {
		g_band_pool.failed = true
		return false
	}
	inited_w := 0
	for i in 0..<max_workers {
		if a_err := virtual.arena_init_growing(&workers[i].arena, 2 * mem.Megabyte); a_err != nil {
			for j in 0..<inited_w {
				virtual.arena_destroy(&workers[j].arena)
				virtual.arena_destroy(&workers[j].scratch_arena)
			}
			delete(workers, runtime.heap_allocator())
			g_band_pool.failed = true
			return false
		}
		if s_err := virtual.arena_init_growing(&workers[i].scratch_arena, 1 * mem.Megabyte); s_err != nil {
			virtual.arena_destroy(&workers[i].arena)
			for j in 0..<inited_w {
				virtual.arena_destroy(&workers[j].arena)
				virtual.arena_destroy(&workers[j].scratch_arena)
			}
			delete(workers, runtime.heap_allocator())
			g_band_pool.failed = true
			return false
		}
		inited_w += 1
	}
	g_band_pool.workers = workers
	thread.pool_init(&g_band_pool.pool, runtime.heap_allocator(), max_workers)
	thread.pool_start(&g_band_pool.pool)
	g_band_pool.inited = true
	return true
}

@(fini)
destroy_persistent_band_pool :: proc "contextless" () {
	context = runtime.default_context()
	if !g_band_pool.inited {
		return
	}
	thread.pool_finish(&g_band_pool.pool)
	thread.pool_destroy(&g_band_pool.pool)
	for &w in g_band_pool.workers {
		virtual.arena_destroy(&w.arena)
		virtual.arena_destroy(&w.scratch_arena)
	}
	delete(g_band_pool.workers, runtime.heap_allocator())
	g_band_pool.inited = false
}

@(private)
band_worker_proc :: proc(task: thread.Task) {
	arg := (^Worker_Task_Arg)(task.data)
	shared := arg.shared
	for {
		band_idx := intrinsics.atomic_add(&shared.next_band, 1)
		if band_idx >= shared.total_bands {
			break
		}
		y0 := band_idx * shared.band_height
		bh := min(shared.band_height, shared.fb.height - y0)
		if bh > 0 {
			render_single_band(shared.fb, shared.cmds, shared.clear_color, y0, bh, shared.pat_cache, &arg.arena, &arg.scratch_arena, shared.pre_bboxes)
		}
	}
}

@(private)
persistent_band_worker_proc :: proc(task: thread.Task) {
	arg := (^Persistent_Task_Arg)(task.data)
	shared := arg.shared
	w := &g_band_pool.workers[arg.worker_idx]
	for {
		band_idx := intrinsics.atomic_add(&shared.next_band, 1)
		if band_idx >= shared.total_bands {
			break
		}
		y0 := band_idx * shared.band_height
		bh := min(shared.band_height, shared.fb.height - y0)
		if bh > 0 {
			render_single_band(shared.fb, shared.cmds, shared.clear_color, y0, bh, shared.pat_cache, &w.arena, &w.scratch_arena, shared.pre_bboxes)
		}
	}
}

// render_bands_parallel rasterizes cmds across horizontal bands in parallel using
// core:thread and per-worker Worker_Band_Arena (virtual.Arena), guaranteeing
// deterministic bit-identical output independent of thread count.
render_bands_parallel :: proc(
	fb: ^Framebuffer,
	cmds: []Render_Cmd,
	cfg := Band_Config{},
) -> (stats: Render_Stats, err: Render_Error) {
	if fb == nil || fb.width <= 0 || fb.height <= 0 || fb.stride < fb.width * 4 {
		return stats, .Invalid_Target
	}
	if len(fb.pixels) < fb.stride * fb.height {
		return stats, .Invalid_Target
	}

	band_h := cfg.band_height if cfg.band_height > 0 else DEFAULT_BAND_HEIGHT
	band_h = clamp(band_h, 1, fb.height)
	total_bands := (fb.height + band_h - 1) / band_h

	n_threads := cfg.thread_count
	if n_threads <= 0 {
		n_threads = max(os.get_processor_core_count(), 1)
	}
	n_threads = min(n_threads, total_bands)

	pat_cache: Pattern_Measure_Cache
	pattern_cache_init(&pat_cache)
	defer pattern_cache_destroy(&pat_cache)

	// Precompute command bounding boxes once across all bands
	pre_bboxes: []gfx.Rect_F64
	if len(cmds) > 0 && total_bands > 1 {
		pre_bboxes = make([]gfx.Rect_F64, len(cmds))
		for cmd, i in cmds {
			if cmd.kind == .Fill_Path || cmd.kind == .Stroke_Path || cmd.kind == .Clip_Path || cmd.kind == .Fill_Pattern {
				if len(cmd.path.points) > 0 {
					pre_bboxes[i] = path_compute_bbox(cmd.path)
				} else {
					pre_bboxes[i] = gfx.RECT_EMPTY
				}
			} else {
				pre_bboxes[i] = gfx.RECT_EMPTY
			}
		}
	}
	defer delete(pre_bboxes)

	if n_threads <= 1 {
		if sync.mutex_try_lock(&g_band_pool.mu) {
			ok_p := ensure_persistent_pool()
			if ok_p {
				w0 := &g_band_pool.workers[0]
				for b in 0..<total_bands {
					y0 := b * band_h
					bh := min(band_h, fb.height - y0)
					render_single_band(fb, cmds, cfg.clear_color, y0, bh, &pat_cache, &w0.arena, &w0.scratch_arena, pre_bboxes)
				}
				sync.mutex_unlock(&g_band_pool.mu)
				return Render_Stats{bands_rendered = total_bands, threads_used = 1}, .None
			}
			sync.mutex_unlock(&g_band_pool.mu)
		}

		arena: virtual.Arena
		scratch_arena: virtual.Arena
		if a_err := virtual.arena_init_growing(&arena, 2 * mem.Megabyte); a_err != nil {
			return stats, .Alloc_Failed
		}
		defer virtual.arena_destroy(&arena)
		if s_err := virtual.arena_init_growing(&scratch_arena, 1 * mem.Megabyte); s_err != nil {
			return stats, .Alloc_Failed
		}
		defer virtual.arena_destroy(&scratch_arena)

		for b in 0..<total_bands {
			y0 := b * band_h
			bh := min(band_h, fb.height - y0)
			render_single_band(fb, cmds, cfg.clear_color, y0, bh, &pat_cache, &arena, &scratch_arena, pre_bboxes)
		}
		return Render_Stats{bands_rendered = total_bands, threads_used = 1}, .None
	}

	shared := Band_Job_Shared{
		fb          = fb,
		cmds        = cmds,
		pre_bboxes  = pre_bboxes,
		clear_color = cfg.clear_color,
		band_height = band_h,
		total_bands = total_bands,
		next_band   = 0,
		pat_cache   = &pat_cache,
	}

	// Fast path: reuse persistent worker pool and per-worker virtual arenas when uncontested
	if sync.mutex_try_lock(&g_band_pool.mu) {
		ok_p := ensure_persistent_pool()
		if ok_p && n_threads <= len(g_band_pool.workers) {
			task_args := make([]Persistent_Task_Arg, n_threads, runtime.heap_allocator())
			for i in 0..<n_threads {
				task_args[i] = Persistent_Task_Arg{shared = &shared, worker_idx = i}
				thread.pool_add_task(&g_band_pool.pool, runtime.heap_allocator(), persistent_band_worker_proc, &task_args[i], i)
			}
			for task in thread.pool_pop_waiting(&g_band_pool.pool) {
				thread.pool_do_work(&g_band_pool.pool, task)
			}
			done_cnt := 0
			for done_cnt < n_threads {
				if _, ok_d := thread.pool_pop_done(&g_band_pool.pool); ok_d {
					done_cnt += 1
				} else {
					thread.yield()
				}
			}
			delete(task_args, runtime.heap_allocator())
			sync.mutex_unlock(&g_band_pool.mu)
			return Render_Stats{bands_rendered = total_bands, threads_used = n_threads}, .None
		}
		sync.mutex_unlock(&g_band_pool.mu)
	}

	worker_args := make([]Worker_Task_Arg, n_threads)
	defer delete(worker_args)

	inited_arenas := 0
	defer {
		for i in 0..<inited_arenas {
			virtual.arena_destroy(&worker_args[i].arena)
			virtual.arena_destroy(&worker_args[i].scratch_arena)
		}
	}

	for i in 0..<n_threads {
		worker_args[i].shared = &shared
		if a_err := virtual.arena_init_growing(&worker_args[i].arena, 2 * mem.Megabyte); a_err != nil {
			return stats, .Alloc_Failed
		}
		if s_err := virtual.arena_init_growing(&worker_args[i].scratch_arena, 1 * mem.Megabyte); s_err != nil {
			virtual.arena_destroy(&worker_args[i].arena)
			return stats, .Alloc_Failed
		}
		inited_arenas += 1
	}

	pool: thread.Pool
	thread.pool_init(&pool, context.allocator, n_threads)
	defer thread.pool_destroy(&pool)

	for i in 0..<n_threads {
		thread.pool_add_task(&pool, context.allocator, band_worker_proc, &worker_args[i], i)
	}
	thread.pool_start(&pool)
	thread.pool_finish(&pool)

	return Render_Stats{bands_rendered = total_bands, threads_used = n_threads}, .None
}
