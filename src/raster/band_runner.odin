package haydee_raster

import "base:intrinsics"
import "base:runtime"
import "core:math"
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
cmd_dev_bbox_for_ctm :: proc(cmd: Render_Cmd, eff_ctm: gfx.Matrix_2D, pre_bbox: ^gfx.Rect_F64 = nil) -> (dbb: gfx.Rect_F64, ok: bool) {
	is_sh_shape := cmd.kind == .Fill_Shading && cmd.has_shading_shape
	if cmd.kind != .Fill_Path && cmd.kind != .Stroke_Path && cmd.kind != .Clip_Path && cmd.kind != .Fill_Pattern && !is_sh_shape {
		return gfx.RECT_EMPTY, false
	}
	if len(cmd.path.points) == 0 {
		return gfx.RECT_EMPTY, false
	}
	bbox := pre_bbox^ if pre_bbox != nil else path_compute_bbox(cmd.path)
	if bbox.x1 < bbox.x0 || bbox.y1 < bbox.y0 {
		return gfx.RECT_EMPTY, false
	}
	if (cmd.kind == .Fill_Path || cmd.kind == .Fill_Pattern || is_sh_shape) && (bbox.x1 <= bbox.x0 || bbox.y1 <= bbox.y0) {
		return gfx.RECT_EMPTY, false
	}
	c0 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{bbox.x0, bbox.y0})
	c1 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{bbox.x1, bbox.y0})
	c2 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{bbox.x0, bbox.y1})
	c3 := gfx.matrix_transform_point(eff_ctm, gfx.Vec2{bbox.x1, bbox.y1})
	out := gfx.Rect_F64{
		min(min(c0.x, c1.x), min(c2.x, c3.x)),
		min(min(c0.y, c1.y), min(c2.y, c3.y)),
		max(max(c0.x, c1.x), max(c2.x, c3.x)),
		max(max(c0.y, c1.y), max(c2.y, c3.y)),
	}
	if cmd.kind == .Stroke_Path {
		scale := max(gfx.matrix_max_scale(eff_ctm), 1.0)
		w := max(cmd.stroke_style.line_width, 1.0)
		miter := max(cmd.stroke_style.miter_limit, 1.0)
		margin := 0.5 * w * scale * miter + 2.0
		out.x0 -= margin
		out.y0 -= margin
		out.x1 += margin
		out.y1 += margin
	}
	return out, true
}

@(private)
cmd_band_intersects :: proc(cmd: Render_Cmd, eff_ctm: gfx.Matrix_2D, band_y0, band_y1, band_w: f64, pre_bbox: ^gfx.Rect_F64 = nil) -> bool {
	is_sh_shape := cmd.kind == .Fill_Shading && cmd.has_shading_shape
	if cmd.kind != .Fill_Path && cmd.kind != .Stroke_Path && cmd.kind != .Clip_Path && cmd.kind != .Fill_Pattern && !is_sh_shape {
		return true
	}
	dev_bbox, ok_bb := cmd_dev_bbox_for_ctm(cmd, eff_ctm, pre_bbox)
	if !ok_bb {
		return cmd.kind == .Clip_Path
	}
	if dev_bbox.y1 <= band_y0 || dev_bbox.y0 >= band_y1 {
		return cmd.kind == .Clip_Path
	}
	if cmd.kind == .Stroke_Path && (dev_bbox.x0 >= band_w || dev_bbox.x1 <= 0.0) {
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
	surf_stack:         [dynamic]Pooled_Surface,
	clip_state:         ^Band_Clip_State,
	clip_from_pool:     bool,
	smask_stack:        [dynamic]^SMask_Ref,
	group_saved_smasks: [dynamic]^SMask_Ref,
	active_smask_ref:   ^SMask_Ref,
	smask_desc:         gfx.Soft_Mask,
}

@(private)
clip_intersect_surf_window :: proc(win: Surf_Window, clip: ^Band_Clip_State) -> Surf_Window {
	if clip == nil || clip.kind == .Unclipped {
		return win
	}
	if clip.kind == .Empty {
		return Surf_Window{}
	}
	cx0, cy0, cx1, cy1, ok_c := band_clip_active_bbox(clip)
	if !ok_c {
		return Surf_Window{}
	}
	return surf_window_intersect(win, Surf_Window{
		x0 = int(math.floor(cx0)),
		y0 = int(math.floor(cy0)),
		x1 = int(math.ceil(cx1)),
		y1 = int(math.ceil(cy1)),
	})
}

@(private)
exec_single_draw_cmd :: proc(
	cmd: Render_Cmd,
	cmd_idx: int,
	cur_frame: ^Pooled_Surface,
	cur_clip: ^Band_Clip_State,
	cur_smask: ^SMask_Ref,
	parent_ctm: gfx.Matrix_2D,
	eff_ctm: gfx.Matrix_2D,
	eff_color: gfx.RGBA_F64,
	band_y0_i, band_w, band_h: int,
	scratch: ^Scanline_Scratch,
	strips: ^Sparse_Strip_Band,
	edges: ^[dynamic]Band_Edge,
	cov_buf: []f32,
	dot_cov_buf: ^[]f32,
	dot_cov_zeroed: ^bool,
	pat_ctx: ^Pattern_Exec_Ctx,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
	pre_bb: ^gfx.Rect_F64,
	meta: ^Shortcut_Cmd_Meta,
	conflate: ^Subpixel_Conflation_Buf = nil,
) {
	band_y0 := f64(band_y0_i)
	band_y1 := f64(band_y0_i + band_h)
	surf_w := cur_frame.win.x1 - cur_frame.win.x0
	allow_zero_ko := cur_frame.surf.knockout && !cmd.alpha_is_shape

	#partial switch cmd.kind {
	case .Fill_Path:
		if cur_clip.kind == .Empty || (eff_color.a <= 0.0 && !allow_zero_ko) || surf_window_empty(cur_frame.win) {
			return
		}
		if cur_smask != nil && cur_smask.const_only && cur_smask.outside_val <= 0.0 && !allow_zero_ko {
			return
		}
		dev_bb: gfx.Rect_F64
		ok_bb := false
		if meta != nil {
			dev_bb = meta.dev_bbox
			ok_bb = !gfx.rect_is_empty(dev_bb)
		} else {
			dev_bb, ok_bb = cmd_dev_bbox_for_ctm(cmd, eff_ctm, pre_bb)
		}
		if !ok_bb || dev_bb.y1 <= band_y0 || dev_bb.y0 >= band_y1 {
			return
		}
		draw_win := clip_intersect_surf_window(cur_frame.win, cur_clip)
		draw_win = surf_window_intersect(draw_win, Surf_Window{
			x0 = int(math.floor(dev_bb.x0)),
			y0 = int(math.floor(dev_bb.y0)) - band_y0_i,
			x1 = int(math.ceil(dev_bb.x1)),
			y1 = int(math.ceil(dev_bb.y1)) - band_y0_i,
		})
		if surf_window_empty(draw_win) {
			return
		}

		subpixel_eligible := conflate != nil &&
		                     !cur_frame.surf.knockout &&
		                     cmd.blend_mode == .Normal &&
		                     !cmd.alpha_is_shape &&
		                     eff_color.a > 0.0 &&
		                     (dev_bb.x1 - dev_bb.x0 < 1.5 || dev_bb.y1 - dev_bb.y0 < 1.5) &&
		                     subpixel_conflate_ensure(conflate, band_w, band_h, virtual.arena_allocator(arena))

		if subpixel_eligible {
			subpixel_conflate_prepare_bbox(conflate, dev_bb, &cur_frame.surf, cur_frame.win)
			if meta != nil && meta.is_rect {
				r := meta.rect_dev
				subpixel_conflate_add_rect(conflate, r.x0, r.y0 - band_y0, r.x1, r.y1 - band_y0, draw_win, cur_clip, cur_smask, eff_color)
				return
			}
			if r, is_rect := is_axis_aligned_rect_path(cmd.path, eff_ctm); is_rect {
				subpixel_conflate_add_rect(conflate, r.x0, r.y0 - band_y0, r.x1, r.y1 - band_y0, draw_win, cur_clip, cur_smask, eff_color)
				return
			}
			clear(edges)
			flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(edges, cmd.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
			if len(edges^) == 0 {
				return
			}
			rasterize_band_edges_window(edges^[:], cmd.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
			subpixel_conflate_add_cov_window(conflate, cov_buf, draw_win, cur_clip, cur_smask, eff_color)
			return
		}

		if conflate != nil {
			subpixel_conflate_flush(conflate, &cur_frame.surf, cur_frame.win)
		}

		// Axis-aligned rect fast path directly into Sparse_Strip_Band (zero edges/scanline loops)
		if meta != nil && meta.is_rect {
			r := meta.rect_dev
			sparse_strips_from_rect(strips, r.x0, r.y0 - band_y0, r.x1, r.y1 - band_y0, draw_win, cur_clip, 1.0)
			sparse_composite_strips_onto_surf(strips, &cur_frame.surf, cur_frame.win, cur_smask, eff_color, cmd.alpha_is_shape, cmd.blend_mode)
			return
		}
		if r, is_rect := is_axis_aligned_rect_path(cmd.path, eff_ctm); is_rect {
			sparse_strips_from_rect(strips, r.x0, r.y0 - band_y0, r.x1, r.y1 - band_y0, draw_win, cur_clip, 1.0)
			sparse_composite_strips_onto_surf(strips, &cur_frame.surf, cur_frame.win, cur_smask, eff_color, cmd.alpha_is_shape, cmd.blend_mode)
			return
		}

		clear(edges)
		flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
		flatten_path_to_band_edges(edges, cmd.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
		if len(edges^) == 0 {
			return
		}
		rasterize_band_edges_window(edges^[:], cmd.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
		sparse_strips_from_cov_window(strips, cov_buf, draw_win, cur_clip)
		sparse_composite_strips_onto_surf(strips, &cur_frame.surf, cur_frame.win, cur_smask, eff_color, cmd.alpha_is_shape, cmd.blend_mode)

	case .Stroke_Path:
		if cur_clip.kind == .Empty || (eff_color.a <= 0.0 && !allow_zero_ko) || surf_window_empty(cur_frame.win) {
			return
		}
		if cur_smask != nil && cur_smask.const_only && cur_smask.outside_val <= 0.0 && !allow_zero_ko {
			return
		}
		dev_bb: gfx.Rect_F64
		ok_bb := false
		if meta != nil {
			dev_bb = meta.dev_bbox
			ok_bb = !gfx.rect_is_empty(dev_bb)
		} else {
			dev_bb, ok_bb = cmd_dev_bbox_for_ctm(cmd, eff_ctm, pre_bb)
		}
		if !ok_bb || dev_bb.y1 <= band_y0 || dev_bb.y0 >= band_y1 || dev_bb.x0 >= f64(band_w) || dev_bb.x1 <= 0.0 {
			return
		}
		draw_win := clip_intersect_surf_window(cur_frame.win, cur_clip)
		draw_win = surf_window_intersect(draw_win, Surf_Window{
			x0 = int(math.floor(dev_bb.x0)),
			y0 = int(math.floor(dev_bb.y0)) - band_y0_i,
			x1 = int(math.ceil(dev_bb.x1)),
			y1 = int(math.ceil(dev_bb.y1)) - band_y0_i,
		})
		if surf_window_empty(draw_win) {
			return
		}

		clear(edges)
		if cmd.stroke_style.line_cap == .Round && len(dot_cov_buf^) == 0 {
			dot_cov_buf^ = make([]f32, band_w * band_h, virtual.arena_allocator(arena))
		}
		flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
		cov_scale, has_dots := flatten_stroke_with_dot_cov(
			edges,
			dot_cov_buf^,
			dot_cov_zeroed,
			cmd.path,
			cmd.stroke_style,
			eff_ctm,
			0.0,
			band_y0,
			band_w,
			band_h,
			flatness,
		)
		if (len(edges^) == 0 && !has_dots) || cov_scale <= 0.0 {
			if has_dots { dot_cov_zeroed^ = false }
			return
		}

		dw := draw_win.x1 - draw_win.x0
		if conflate != nil {
			subpixel_conflate_flush(conflate, &cur_frame.surf, cur_frame.win)
		}
		if len(edges^) > 0 {
			rasterize_band_edges_window(edges^[:], .Non_Zero, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, cov_scale)
			if has_dots {
				scale_f := f32(gfx.clamp01(cov_scale))
				for row in draw_win.y0..<draw_win.y1 {
					d_off := (row - draw_win.y0) * dw
					b_off := row * band_w + draw_win.x0
					for x in 0..<dw {
						dc := dot_cov_buf^[b_off + x]
						if dc > 0.0 {
							cov_buf[d_off + x] = min(1.0, cov_buf[d_off + x] + dc * scale_f)
						}
					}
				}
				dot_cov_zeroed^ = false
			}
			sparse_strips_from_cov_window(strips, cov_buf, draw_win, cur_clip)
			sparse_composite_strips_onto_surf(strips, &cur_frame.surf, cur_frame.win, cur_smask, eff_color, cmd.alpha_is_shape, cmd.blend_mode)
		} else {
			scale_f := f32(gfx.clamp01(cov_scale))
			sm_tmp: []f32
			if cur_smask != nil {
				sm_tmp = make([]f32, dw, context.temp_allocator)
			}
			defer if cur_smask != nil {
				delete(sm_tmp, context.temp_allocator)
			}
			for row in draw_win.y0..<draw_win.y1 {
				row_cov := dot_cov_buf^[row * band_w + draw_win.x0 : row * band_w + draw_win.x1]
				if scale_f < 1.0 {
					for &v in row_cov {
						v *= scale_f
					}
				}
				if cur_clip.kind != .Unclipped {
					band_clip_mask_row_window(cur_clip, row, draw_win.x0, draw_win.x1, row_cov)
				}
				sm_row: []f32 = nil
				if cur_smask != nil {
					smask_ref_fill_row(cur_smask, row, draw_win.x0, draw_win.x1, sm_tmp)
					sm_row = sm_tmp
				}
				composite_coverage_row_win(
					&cur_frame.surf,
					cur_frame.win.x0,
					cur_frame.win.y0,
					surf_w,
					row,
					draw_win.x0,
					draw_win.x1,
					row_cov,
					sm_row,
					eff_color,
					cmd.alpha_is_shape,
					cmd.blend_mode,
				)
			}
			dot_cov_zeroed^ = false
		}

	case .Fill_Shading:
		if cur_clip.kind == .Empty || cmd.shading == nil || (eff_color.a <= 0.0 && !allow_zero_ko) || surf_window_empty(cur_frame.win) {
			return
		}
		if cur_smask != nil && cur_smask.const_only && cur_smask.outside_val <= 0.0 && !allow_zero_ko {
			return
		}
		sh_alpha := eff_color.a
		scratch_alloc := virtual.arena_allocator(scratch_arena)

		sh_dev_bb: gfx.Rect_F64
		has_sh_bb := false
		if cmd.has_shading_shape {
			if meta != nil {
				sh_dev_bb = meta.dev_bbox
				has_sh_bb = !gfx.rect_is_empty(sh_dev_bb)
			} else {
				sh_dev_bb, has_sh_bb = cmd_dev_bbox_for_ctm(cmd, eff_ctm, pre_bb)
			}
			if !has_sh_bb || sh_dev_bb.y1 <= band_y0 || sh_dev_bb.y0 >= band_y1 {
				return
			}
		} else {
			if cur_clip.kind == .Masked {
				if cx0, cy0, cx1, cy1, ok_c := band_clip_active_bbox(cur_clip); ok_c {
					sh_dev_bb = gfx.Rect_F64{cx0, cy0 + band_y0, cx1, cy1 + band_y0}
					has_sh_bb = true
				}
			}
			if cmd.shading.has_bbox {
				sh_xform := eff_ctm
				bb_dev := gfx.matrix_transform_rect(sh_xform, gfx.rect_normalize(cmd.shading.bbox))
				if !gfx.rect_is_empty(bb_dev) {
					if has_sh_bb {
						sh_dev_bb = gfx.rect_intersect(sh_dev_bb, bb_dev)
					} else {
						sh_dev_bb = bb_dev
						has_sh_bb = true
					}
				}
			}
			if has_sh_bb && (gfx.rect_is_empty(sh_dev_bb) || sh_dev_bb.y1 <= band_y0 || sh_dev_bb.y0 >= band_y1) {
				return
			}
		}

		conflate_sh: ^Subpixel_Conflation_Buf = nil
		if has_sh_bb && conflate != nil &&
		   !cur_frame.surf.knockout &&
		   cmd.blend_mode == .Normal &&
		   !cmd.alpha_is_shape &&
		   eff_color.a > 0.0 &&
		   (sh_dev_bb.x1 - sh_dev_bb.x0 < 1.5 || sh_dev_bb.y1 - sh_dev_bb.y0 < 1.5) &&
		   subpixel_conflate_ensure(conflate, band_w, band_h, virtual.arena_allocator(arena)) {
			subpixel_conflate_prepare_bbox(conflate, sh_dev_bb, &cur_frame.surf, cur_frame.win)
			conflate_sh = conflate
		} else if conflate != nil {
			subpixel_conflate_flush(conflate, &cur_frame.surf, cur_frame.win)
		}

		if cmd.has_shading_shape {
			draw_win := clip_intersect_surf_window(cur_frame.win, cur_clip)
			draw_win = surf_window_intersect(draw_win, Surf_Window{
				x0 = int(math.floor(sh_dev_bb.x0)),
				y0 = int(math.floor(sh_dev_bb.y0)) - band_y0_i,
				x1 = int(math.ceil(sh_dev_bb.x1)),
				y1 = int(math.ceil(sh_dev_bb.y1)) - band_y0_i,
			})
			if surf_window_empty(draw_win) {
				return
			}

			r_rect: gfx.Rect_F64
			is_rect := false
			if meta != nil && meta.is_rect {
				r_rect = meta.rect_dev
				is_rect = true
			} else {
				r_rect, is_rect = is_axis_aligned_rect_path(cmd.path, eff_ctm)
			}

			if is_rect {
				dw := draw_win.x1 - draw_win.x0
				ry0 := r_rect.y0 - band_y0
				ry1 := r_rect.y1 - band_y0
				for row in draw_win.y0..<draw_win.y1 {
					yc := gfx.clamp01(min(ry1, f64(row + 1)) - max(ry0, f64(row)))
					r_off := (row - draw_win.y0) * dw
					if yc <= 0.0 {
						mem.zero_slice(cov_buf[r_off : r_off + dw])
						continue
					}
					for px in draw_win.x0..<draw_win.x1 {
						xc := gfx.clamp01(min(r_rect.x1, f64(px + 1)) - max(r_rect.x0, f64(px)))
						cov_buf[r_off + (px - draw_win.x0)] = f32(xc * yc)
					}
				}
			} else {
				clear(edges)
				flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
				flatten_path_to_band_edges(edges, cmd.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
				if len(edges^) == 0 {
					return
				}
				rasterize_band_edges_window(edges^[:], cmd.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
			}
			sh_ctm := parent_ctm
			if cmd.has_pattern_base_ctm {
				sh_ctm = gfx.matrix_multiply(cmd.pattern_base_ctm, parent_ctm)
			}
			rasterize_shading_band_win(
				&cur_frame.surf,
				cur_frame.win,
				cmd.shading,
				sh_ctm,
				band_y0_i,
				band_w,
				band_h,
				cur_clip,
				nil,
				cur_smask,
				cov_buf,
				sh_alpha,
				cmd.blend_mode,
				scratch_alloc,
				draw_win,
				conflate_sh,
				cmd.alpha_is_shape,
			)
		} else {
			rasterize_shading_band_win(
				&cur_frame.surf,
				cur_frame.win,
				cmd.shading,
				eff_ctm,
				band_y0_i,
				band_w,
				band_h,
				cur_clip,
				nil,
				cur_smask,
				nil,
				sh_alpha,
				cmd.blend_mode,
				scratch_alloc,
				Surf_Window{},
				conflate_sh,
				cmd.alpha_is_shape,
			)
		}

	case .Fill_Pattern:
		if cur_clip.kind == .Empty || cmd.pattern == nil || (eff_color.a <= 0.0 && !allow_zero_ko) || surf_window_empty(cur_frame.win) {
			return
		}
		if cur_smask != nil && cur_smask.const_only && cur_smask.outside_val <= 0.0 && !allow_zero_ko {
			return
		}
		if !cmd_band_intersects(cmd, eff_ctm, band_y0, band_y1, f64(band_w), pre_bb) {
			return
		}
		if conflate != nil {
			subpixel_conflate_flush(conflate, &cur_frame.surf, cur_frame.win)
		}
		clear(edges)
		flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
		flatten_path_to_band_edges(edges, cmd.path, eff_ctm, 0.0, band_y0, band_w, band_h, flatness)
		if len(edges^) == 0 {
			return
		}
		rasterize_band_edges(edges^[:], cmd.rule, band_w, band_h, scratch, cov_buf, 1.0)

		bb_local := pre_bb^ if pre_bb != nil else path_compute_bbox(cmd.path)
		shape_bbox_dev := gfx.matrix_transform_rect(eff_ctm, bb_local)
		base_ctm := parent_ctm
		if cmd.has_pattern_base_ctm {
			base_ctm = gfx.matrix_multiply(cmd.pattern_base_ctm, parent_ctm)
		}
		render_pattern_fill_onto_surface(
			&cur_frame.surf,
			cmd.pattern,
			cov_buf,
			shape_bbox_dev,
			base_ctm,
			band_y0_i,
			band_w,
			band_h,
			cur_clip,
			nil,
			eff_color,
			cmd.blend_mode,
			pat_ctx,
			arena,
			scratch_arena,
			cur_frame.win,
			cur_smask,
		)
	}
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
	plan: ^Shortcut_Plan = nil,
) {
	alloc := virtual.arena_allocator(arena)
	band_y0 := f64(band_y0_i)

	pool: Band_Resource_Pool
	band_pool_init(&pool, arena)

	active_clip_root := pre_clip
	if active_clip_root == nil {
		active_clip_root = band_pool_acquire_clip(&pool, band_w, band_h)
	}

	root_win := Surf_Window{0, 0, band_w, band_h}
	layers := make([dynamic]Exec_Layer, 0, 4, alloc)
	root_layer := Exec_Layer{
		surf_stack         = make([dynamic]Pooled_Surface, 0, 8, alloc),
		clip_state         = active_clip_root,
		clip_from_pool     = pre_clip == nil,
		smask_stack        = make([dynamic]^SMask_Ref, 0, 16, alloc),
		group_saved_smasks = make([dynamic]^SMask_Ref, 0, 8, alloc),
	}
	append(&root_layer.surf_stack, Pooled_Surface{
		surf      = root_surf^,
		win       = root_win,
		from_pool = false,
	})
	append(&layers, root_layer)
	skip_smask_depth := 0

	scratch: Scanline_Scratch
	scanline_scratch_init(&scratch, band_w, alloc)

	strips: Sparse_Strip_Band
	sparse_strip_band_init(&strips, band_w, band_h, alloc)

	conflate: Subpixel_Conflation_Buf

	edges := make([dynamic]Band_Edge, 0, 256, alloc)
	cov_buf := make([]f32, band_w * band_h, alloc)
	run_cmds := make([dynamic]int, 0, 64, alloc)
	dot_cov_buf: []f32
	dot_cov_zeroed := false

	use_plan := plan != nil && len(plan.metas) == len(cmds) &&
	            parent_ctm.a == 1 && parent_ctm.b == 0 && parent_ctm.c == 0 &&
	            parent_ctm.d == 1 && parent_ctm.e == 0 && parent_ctm.f == 0

	cmd_idx := 0
	for cmd_idx < len(cmds) {
		cmd := cmds[cmd_idx]
		if skip_smask_depth > 0 {
			if cmd.kind == .Begin_SMask {
				skip_smask_depth += 1
			} else if cmd.kind == .End_SMask {
				skip_smask_depth -= 1
			}
			cmd_idx += 1
			continue
		}

		// Fast path: execute pruned pure-draw BVH run with opaque occluder culling
		if use_plan && plan.run_by_cmd[cmd_idx] >= 0 {
			run_idx := int(plan.run_by_cmd[cmd_idx])
			cur := &layers[len(layers) - 1]
			cur_frame := &cur.surf_stack[len(cur.surf_stack) - 1]
			cur_clip := cur.clip_state
			active_win := clip_intersect_surf_window(cur_frame.win, cur_clip)
			can_occlude := cur_frame.surf.isolated && !cur_frame.surf.knockout &&
			               (cur.active_smask_ref == nil || (cur.active_smask_ref.const_only && cur.active_smask_ref.outside_val >= 0.999999))

			run_tmp := virtual.arena_temp_begin(scratch_arena)
			shortcut_query_draw_run(plan, run_idx, active_win, band_y0_i, band_w, band_h, cur_clip, can_occlude, &run_cmds)
			virtual.arena_temp_end(run_tmp)

			for k in run_cmds {
				draw_tmp := virtual.arena_temp_begin(scratch_arena)
				dcmd := cmds[k]
				eff_color := dcmd.color
				if pat_ctx != nil && pat_ctx.is_uncolored {
					eff_color.r = pat_ctx.uncolored_rgb[0]
					eff_color.g = pat_ctx.uncolored_rgb[1]
					eff_color.b = pat_ctx.uncolored_rgb[2]
				}
				pre_bb: ^gfx.Rect_F64 = &pre_bboxes[k] if k < len(pre_bboxes) else nil
				exec_single_draw_cmd(
					dcmd,
					k,
					cur_frame,
					cur_clip,
					cur.active_smask_ref,
					parent_ctm,
					dcmd.ctm,
					eff_color,
					band_y0_i,
					band_w,
					band_h,
					&scratch,
					&strips,
					&edges,
					cov_buf,
					&dot_cov_buf,
					&dot_cov_zeroed,
					pat_ctx,
					arena,
					scratch_arena,
					pre_bb,
					&plan.metas[k],
					&conflate,
				)
				virtual.arena_temp_end(draw_tmp)
			}

			cmd_idx = int(plan.runs[run_idx].end_cmd)
			continue
		}

		cmd_tmp := virtual.arena_temp_begin(scratch_arena)
		pre_bb: ^gfx.Rect_F64 = &pre_bboxes[cmd_idx] if cmd_idx < len(pre_bboxes) else nil

		cur := &layers[len(layers) - 1]
		cur_frame := &cur.surf_stack[len(cur.surf_stack) - 1]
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
			append(&cur.smask_stack, band_pool_retain_smask(cur.active_smask_ref))

		case .Restore_State:
			band_clip_restore(cur_clip)
			if len(cur.smask_stack) > 0 {
				band_pool_release_smask(&pool, &cur.active_smask_ref)
				cur.active_smask_ref = pop(&cur.smask_stack)
			}

		case .Begin_SMask:
			if len(layers) >= MAX_SMASK_DEPTH {
				skip_smask_depth = 1
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}

			sm_win := root_win
			if use_plan {
				tw, ok_tw := shortcut_subtree_window(plan, cmd_idx, band_y0_i, band_w, band_h, root_win, nil, false)
				if ok_tw {
					if surf_window_empty(tw) {
						sm_copy := cmd.smask
						outside := f32(gfx.smask_eval_luminosity(&sm_copy, gfx.RGBA_F64{0, 0, 0, 0}))
						band_pool_release_smask(&pool, &cur.active_smask_ref)
						cur.active_smask_ref = band_pool_create_const_smask(&pool, outside)
						virtual.arena_temp_end(cmd_tmp)
						cmd_idx = int(plan.metas[cmd_idx].match_idx) + 1
						continue
					}
					sm_win = tw
				}
			}

			s_ps, ok_sm := band_pool_acquire_surface(&pool, sm_win, true, false, 1.0, .Normal)
			if !ok_sm {
				skip_smask_depth = 1
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}
			subpixel_conflate_flush(&conflate, &cur_frame.surf, cur_frame.win)
			s_clip := band_pool_acquire_clip(&pool, band_w, band_h)

			new_layer := Exec_Layer{
				surf_stack         = make([dynamic]Pooled_Surface, 0, 4, alloc),
				clip_state         = s_clip,
				clip_from_pool     = true,
				smask_stack        = make([dynamic]^SMask_Ref, 0, 8, alloc),
				group_saved_smasks = make([dynamic]^SMask_Ref, 0, 4, alloc),
				smask_desc         = cmd.smask,
			}
			append(&new_layer.surf_stack, s_ps)
			append(&layers, new_layer)

		case .End_SMask:
			if len(layers) <= 1 {
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}
			subpixel_conflate_flush(&conflate, &cur_frame.surf, cur_frame.win)
			finished := pop(&layers)
			for len(finished.surf_stack) > 1 {
				ch := pop(&finished.surf_stack)
				pr := &finished.surf_stack[len(finished.surf_stack) - 1]
				composite_group_onto_parent_win(
					&ch.surf, ch.win.x0, ch.win.y0, ch.win.x1 - ch.win.x0, ch.win.y1 - ch.win.y0,
					&pr.surf, pr.win.x0, pr.win.y0, pr.win.x1 - pr.win.x0, pr.win.y1 - pr.win.y0,
					finished.clip_state,
					ch.smask_ref,
				)
				band_pool_release_smask(&pool, &ch.smask_ref)
				band_pool_release_surface(&pool, &ch)
			}
			sm_frame := &finished.surf_stack[0]
			new_ref := band_pool_evaluate_smask_win(&pool, finished.smask_desc, &sm_frame.surf, sm_frame.win)
			band_pool_release_surface(&pool, sm_frame)
			if finished.clip_from_pool {
				band_pool_release_clip(&pool, finished.clip_state)
			}
			for &sref in finished.smask_stack {
				band_pool_release_smask(&pool, &sref)
			}
			for &sref in finished.group_saved_smasks {
				band_pool_release_smask(&pool, &sref)
			}
			band_pool_release_smask(&pool, &finished.active_smask_ref)

			top_l := &layers[len(layers) - 1]
			band_pool_release_smask(&pool, &top_l.active_smask_ref)
			top_l.active_smask_ref = new_ref

		case .Clear_SMask:
			band_pool_release_smask(&pool, &cur.active_smask_ref)

		case .Begin_Group:
			if len(cur.surf_stack) >= MAX_GROUP_DEPTH {
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}

			parent_win := cur_frame.win
			gw := parent_win
			if use_plan {
				tw, ok_tw := shortcut_subtree_window(plan, cmd_idx, band_y0_i, band_w, band_h, parent_win, cur_clip, true)
				if ok_tw {
					if surf_window_empty(tw) {
						virtual.arena_temp_end(cmd_tmp)
						cmd_idx = int(plan.metas[cmd_idx].match_idx) + 1
						continue
					}
					gw = tw
				}
			}

			grp, ok_grp := band_pool_acquire_surface(
				&pool,
				gw,
				cmd.isolated,
				cmd.knockout,
				cmd.group_alpha,
				cmd.blend_mode,
				track_shape    = cur_frame.surf.track_shape || cmd.knockout,
				alpha_is_shape = cmd.alpha_is_shape,
			)
			if !ok_grp {
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}
			subpixel_conflate_flush(&conflate, &cur_frame.surf, cur_frame.win)
			if !cmd.isolated {
				band_surface_copy_backdrop_win(
					&grp.surf,
					gw.x0, gw.y0, gw.x1 - gw.x0, gw.y1 - gw.y0,
					&cur_frame.surf,
					parent_win.x0, parent_win.y0, parent_win.x1 - parent_win.x0, parent_win.y1 - parent_win.y0,
					cur_frame.surf.knockout,
				)
			}
			append(&cur.group_saved_smasks, cur.active_smask_ref)
			if cur.active_smask_ref != nil {
				grp.smask_ref = band_pool_retain_smask(cur.active_smask_ref)
				cur.active_smask_ref = nil
			}
			append(&cur.surf_stack, grp)

		case .End_Group:
			if len(cur.surf_stack) <= 1 {
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}
			subpixel_conflate_flush(&conflate, &cur_frame.surf, cur_frame.win)
			child := pop(&cur.surf_stack)
			parent := &cur.surf_stack[len(cur.surf_stack) - 1]
			composite_group_onto_parent_win(
				&child.surf, child.win.x0, child.win.y0, child.win.x1 - child.win.x0, child.win.y1 - child.win.y0,
				&parent.surf, parent.win.x0, parent.win.y0, parent.win.x1 - parent.win.x0, parent.win.y1 - parent.win.y0,
				cur_clip,
				child.smask_ref,
			)
			band_pool_release_smask(&pool, &child.smask_ref)
			band_pool_release_surface(&pool, &child)
			band_pool_release_smask(&pool, &cur.active_smask_ref)
			if len(cur.group_saved_smasks) > 0 {
				cur.active_smask_ref = pop(&cur.group_saved_smasks)
			}

		case .Clip_Path:
			if cur_clip.kind == .Empty {
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}
			if r, is_rect := is_axis_aligned_rect_path(cmd.path, eff_ctm); is_rect {
				band_clip_apply_rect(cur_clip, r.x0, r.y0 - band_y0, r.x1, r.y1 - band_y0)
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}
			clear(&edges)
			flatness := cmd.flatness if cmd.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(&edges, cmd.path, eff_ctm, 0.0, band_y0, band_w, band_h, flatness)
			band_clip_apply_edges(cur_clip, edges[:], cmd.rule)

		case .Fill_Path, .Stroke_Path, .Fill_Shading, .Fill_Pattern:
			meta_ptr: ^Shortcut_Cmd_Meta = &plan.metas[cmd_idx] if use_plan else nil
			exec_single_draw_cmd(
				cmd,
				cmd_idx,
				cur_frame,
				cur_clip,
				cur.active_smask_ref,
				parent_ctm,
				eff_ctm,
				eff_color,
				band_y0_i,
				band_w,
				band_h,
				&scratch,
				&strips,
				&edges,
				cov_buf,
				&dot_cov_buf,
				&dot_cov_zeroed,
				pat_ctx,
				arena,
				scratch_arena,
				pre_bb,
				meta_ptr,
				&conflate,
			)
		}

		virtual.arena_temp_end(cmd_tmp)
		cmd_idx += 1
	}

	if len(layers) > 0 {
		tl := &layers[len(layers) - 1]
		if len(tl.surf_stack) > 0 {
			tf := &tl.surf_stack[len(tl.surf_stack) - 1]
			subpixel_conflate_flush(&conflate, &tf.surf, tf.win)
		}
	}

	for len(layers) > 1 {
		finished := pop(&layers)
		for len(finished.surf_stack) > 1 {
			ch := pop(&finished.surf_stack)
			pr := &finished.surf_stack[len(finished.surf_stack) - 1]
			composite_group_onto_parent_win(
				&ch.surf, ch.win.x0, ch.win.y0, ch.win.x1 - ch.win.x0, ch.win.y1 - ch.win.y0,
				&pr.surf, pr.win.x0, pr.win.y0, pr.win.x1 - pr.win.x0, pr.win.y1 - pr.win.y0,
				finished.clip_state,
				ch.smask_ref,
			)
			band_pool_release_smask(&pool, &ch.smask_ref)
			band_pool_release_surface(&pool, &ch)
		}
		band_pool_release_smask(&pool, &finished.active_smask_ref)
	}
	root_l := &layers[0]
	for len(root_l.surf_stack) > 1 {
		child := pop(&root_l.surf_stack)
		parent := &root_l.surf_stack[len(root_l.surf_stack) - 1]
		composite_group_onto_parent_win(
			&child.surf, child.win.x0, child.win.y0, child.win.x1 - child.win.x0, child.win.y1 - child.win.y0,
			&parent.surf, parent.win.x0, parent.win.y0, parent.win.x1 - parent.win.x0, parent.win.y1 - parent.win.y0,
			root_l.clip_state,
			child.smask_ref,
		)
		band_pool_release_smask(&pool, &child.smask_ref)
		band_pool_release_surface(&pool, &child)
	}
	root_surf^ = root_l.surf_stack[0].surf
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
	if r_clip, ok_r := is_axis_aligned_rect_path(tile_clip_cmd.path, tile_mat); ok_r {
		band_clip_apply_rect(&tile_clip, r_clip.x0, r_clip.y0 - f64(band_y0_i), r_clip.x1, r_clip.y1 - f64(band_y0_i))
	} else {
		edges := make([dynamic]Band_Edge, 0, 16, alloc)
		flatten_path_to_band_edges(&edges, tile_clip_cmd.path, tile_mat, 0.0, f64(band_y0_i), band_w, band_h, 1.0)
		band_clip_apply_edges(&tile_clip, edges[:], .Non_Zero)
	}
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
	plan: ^Shortcut_Plan = nil,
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
	band_surface_clear_rgba(&root_surf, gfx.RGBA_F64{0, 0, 0, 0})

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
		plan,
	)

	for row in 0..<band_h {
		dst_y := band_y0_i + row
		dst_off := dst_y * fb.stride
		row_px := root_surf.pixels[row * band_w : (row + 1) * band_w]
		pack_band_over_paper_rgba8(row_px, clear_color, fb.pixels[dst_off : dst_off + band_w * 4], fb.alpha_mode)
	}
}

@(private)
Band_Job_Shared :: struct {
	fb:          ^Framebuffer,
	cmds:        []Render_Cmd,
	pre_bboxes:  []gfx.Rect_F64,
	plan:        ^Shortcut_Plan,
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
			render_single_band(shared.fb, shared.cmds, shared.clear_color, y0, bh, shared.pat_cache, &arg.arena, &arg.scratch_arena, shared.pre_bboxes, shared.plan)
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
			render_single_band(shared.fb, shared.cmds, shared.clear_color, y0, bh, shared.pat_cache, &w.arena, &w.scratch_arena, shared.pre_bboxes, shared.plan)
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

	// Build Shortcut_Plan once per page when multi-command (supports BVH culling, opaque occlusion & tight groups)
	plan_buf: Shortcut_Plan
	plan_ptr: ^Shortcut_Plan = nil
	if len(cmds) >= SHORTCUT_MIN_PLAN_CMDS {
		plan_buf = shortcut_plan_build(cmds)
		plan_ptr = &plan_buf
	}
	defer if plan_ptr != nil {
		shortcut_plan_destroy(&plan_buf)
	}

	// Precompute command bounding boxes once across all bands
	pre_bboxes: []gfx.Rect_F64
	if len(cmds) > 0 && total_bands > 1 {
		pre_bboxes = make([]gfx.Rect_F64, len(cmds))
		for cmd, i in cmds {
			if cmd.kind == .Fill_Path || cmd.kind == .Stroke_Path || cmd.kind == .Clip_Path || cmd.kind == .Fill_Pattern || (cmd.kind == .Fill_Shading && cmd.has_shading_shape) {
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
					render_single_band(fb, cmds, cfg.clear_color, y0, bh, &pat_cache, &w0.arena, &w0.scratch_arena, pre_bboxes, plan_ptr)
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
			render_single_band(fb, cmds, cfg.clear_color, y0, bh, &pat_cache, &arena, &scratch_arena, pre_bboxes, plan_ptr)
		}
		return Render_Stats{bands_rendered = total_bands, threads_used = 1}, .None
	}

	shared := Band_Job_Shared{
		fb          = fb,
		cmds        = cmds,
		pre_bboxes  = pre_bboxes,
		plan        = plan_ptr,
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
