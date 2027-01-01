package haydee_raster

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:simd"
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
	preserve_fb:  bool, // when true, composite over existing fb.pixels instead of clear_color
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
	zero_init := true,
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
	buf: []u8
	err: mem.Allocator_Error
	if zero_init {
		buf, err = make([]u8, total, allocator)
	} else {
		buf, err = mem.alloc_bytes_non_zeroed(total, 16, allocator)
	}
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
Lattice_Index_Key :: struct {
	shading_ptr: rawptr,
	sh_to_dev:   gfx.Matrix_2D,
}

@(private)
Lattice_Band_Cache :: struct {
	indices: map[Lattice_Index_Key]int,
	items:   [dynamic]Lattice_Row_Index,
}

@(private)
destroy_lattice_cache :: proc(cache: ^Lattice_Band_Cache) {
	if cache == nil {
		return
	}
	for &item in cache.items {
		destroy_lattice_row_index(&item)
	}
	delete(cache.items)
	delete(cache.indices)
	cache^ = {}
}

@(private)
build_lattice_cache_for_soa :: proc(hot: ^Hot_Cmd_SoA, cold: ^Cold_Cmd_Payloads) -> Lattice_Band_Cache {
	cache := Lattice_Band_Cache{}
	if hot == nil || cold == nil || hot.count <= 0 {
		return cache
	}
	kinds := hot.kinds
	flags := hot.flags
	pids  := hot.payload_ids
	cids  := hot.ctm_ids
	for i in 0..<hot.count {
		if kinds[i] != .Fill_Shading {
			continue
		}
		draw := &cold.draws[pids[i]]
		if draw.shading == nil || draw.shading.shading_type != .Lattice_Gouraud {
			continue
		}
		sh_ctm: gfx.Matrix_2D
		if hot_flag_has(flags[i], .Has_Shading_Shape) {
			sh_ctm = draw.pattern_base_ctm if hot_flag_has(flags[i], .Has_Pattern_Base_Ctm) else gfx.MATRIX_IDENTITY
		} else {
			sh_ctm = cold.ctms[cids[i]]
		}
		key := Lattice_Index_Key{shading_ptr = rawptr(draw.shading), sh_to_dev = sh_ctm}
		if key in cache.indices {
			continue
		}
		idx, err := build_lattice_row_index(draw.shading, sh_ctm, context.allocator)
		if err == .None {
			slot := len(cache.items)
			append(&cache.items, idx)
			cache.indices[key] = slot
		}
	}
	return cache
}

@(private)
lookup_lattice_index :: proc(cache: ^Lattice_Band_Cache, sh: ^Shading_Desc, sh_ctm: gfx.Matrix_2D) -> ^Lattice_Row_Index {
	if cache == nil || len(cache.indices) == 0 || sh == nil {
		return nil
	}
	if slot, ok := cache.indices[Lattice_Index_Key{shading_ptr = rawptr(sh), sh_to_dev = sh_ctm}]; ok {
		return &cache.items[slot]
	}
	return nil
}

// Giant_Path_Edge_Cache pre-flattens giant straight-segment Fill_Path commands (>= 100K verbs)
// into a single shared read-only []Compact_Page_Edge (16 B/edge) so band workers avoid
// duplicating 40 B/edge Band_Edge + 33 B/edge Row_Active_Edge buffers per thread.
@(private)
Giant_Path_Entry :: struct {
	cmd_idx: int,
	edges:   [dynamic]Compact_Page_Edge,
}

@(private)
Giant_Path_Edge_Cache :: struct {
	entries: [dynamic]Giant_Path_Entry,
}

@(private)
destroy_giant_path_cache :: proc(cache: ^Giant_Path_Edge_Cache) {
	if cache == nil {
		return
	}
	for &ent in cache.entries {
		delete(ent.edges)
	}
	delete(cache.entries)
	cache^ = {}
}

@(private)
build_giant_path_cache_for_soa :: proc(hot: ^Hot_Cmd_SoA, cold: ^Cold_Cmd_Payloads, page_w, page_h: int) -> Giant_Path_Edge_Cache {
	cache := Giant_Path_Edge_Cache{}
	if page_w > 16384 || page_h > 16384 {
		return cache
	}
	for i in 0..<hot.count {
		if hot.kinds[i] != .Fill_Path {
			continue
		}
		draw := &cold.draws[hot.payload_ids[i]]
		if draw.color.a <= 0.0 || len(draw.path.verbs) < 100_000 {
			continue
		}
		ctm := cold.ctms[hot.ctm_ids[i]]
		flatness := draw.flatness if draw.flatness > 0.0 else 1.0
		edges: [dynamic]Compact_Page_Edge
		if flatten_path_to_compact_page_edges(&edges, draw.path, ctm, f64(page_w), f64(page_h), flatness) {
			append(&cache.entries, Giant_Path_Entry{
				cmd_idx = i,
				edges   = edges,
			})
		} else {
			delete(edges)
		}
	}
	return cache
}

@(private)
lookup_giant_path_edges :: #force_inline proc "contextless" (cache: ^Giant_Path_Edge_Cache, cmd_idx: int) -> ([]Compact_Page_Edge, bool) {
	if cache == nil {
		return nil, false
	}
	for &ent in cache.entries {
		if ent.cmd_idx == cmd_idx {
			return ent.edges[:], true
		}
	}
	return nil, false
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
same_draw_cmd_for_repeat :: #force_inline proc "contextless" (
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	a, b: int,
) -> bool {
	if hot.kinds[a] != hot.kinds[b] || hot.ctm_ids[a] != hot.ctm_ids[b] ||
	   hot.clip_layer_ids[a] != hot.clip_layer_ids[b] || hot.flags[a] != hot.flags[b] {
		return false
	}
	kind := hot.kinds[a]
	if kind != .Stroke_Path && kind != .Fill_Path {
		return false
	}
	da := &cold.draws[hot.payload_ids[a]]
	db := &cold.draws[hot.payload_ids[b]]
	if da.blend_mode != .Normal || db.blend_mode != .Normal || da.color != db.color || da.flatness != db.flatness {
		return false
	}
	if len(da.path.verbs) != len(db.path.verbs) || len(da.path.points) != len(db.path.points) ||
	   raw_data(da.path.verbs) != raw_data(db.path.verbs) || raw_data(da.path.points) != raw_data(db.path.points) {
		return false
	}
	if kind == .Fill_Path {
		return da.rule == db.rule
	}
	sa := da.stroke_style
	sb := db.stroke_style
	return sa.line_width == sb.line_width && sa.line_cap == sb.line_cap &&
	       sa.line_join == sb.line_join && sa.miter_limit == sb.miter_limit &&
	       sa.dash_phase == sb.dash_phase && len(sa.dash_pattern) == len(sb.dash_pattern) &&
	       raw_data(sa.dash_pattern) == raw_data(sb.dash_pattern)
}

@(private)
pow_f64_int :: #force_inline proc "contextless" (base: f64, exp: int) -> f64 {
	res := 1.0
	b := base
	e := exp
	for e > 0 {
		if (e & 1) != 0 {
			res *= b
		}
		e >>= 1
		if e > 0 {
			b *= b
		}
	}
	return res
}

@(private)
sparse_composite_repeated_strips_onto_surf :: proc(
	sb: ^Sparse_Strip_Band,
	surf: ^Band_Surface,
	surf_win: Surf_Window,
	smask_ref: ^SMask_Ref,
	src_rgba: gfx.RGBA_F64,
	repeat_count: int,
) {
	if sb == nil || surf == nil || surf_window_empty(sb.win) || surf_window_empty(surf_win) || repeat_count <= 1 {
		return
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 {
		return
	}
	if smask_ref != nil && smask_ref.const_only && smask_ref.outside_val <= 0.0 {
		return
	}
	surf_w := surf_win.x1 - surf_win.x0
	src_r := f32(gfx.clamp01(src_rgba.r))
	src_g := f32(gfx.clamp01(src_rgba.g))
	src_b := f32(gfx.clamp01(src_rgba.b))
	y0 := max(sb.win.y0, surf_win.y0)
	y1 := min(sb.win.y1, surf_win.y1)

	for row in y0..<y1 {
		lrow := row - sb.win.y0
		rs := sb.row_start[lrow]
		re := sb.row_end[lrow]
		if re <= rs {
			continue
		}
		s_base := (row - surf_win.y0) * surf_w
		has_var_smask := smask_ref != nil && !smask_ref.const_only && row >= smask_ref.win.y0 && row < smask_ref.win.y1
		const_sm := smask_ref.outside_val if (smask_ref != nil && !has_var_smask) else f32(1.0)
		if smask_ref != nil && !has_var_smask && const_sm <= 0.0 {
			continue
		}
		for r_idx in rs..<re {
			rx0 := max(int(sb.runs.x0[r_idx]), surf_win.x0)
			rx1 := min(int(sb.runs.x1[r_idx]), surf_win.x1)
			if rx1 <= rx0 {
				continue
			}
			span := rx1 - rx0
			lx0 := rx0 - surf_win.x0
			if sb.runs.kind[r_idx] == .Solid && !has_var_smask {
				p := f64(sb.runs.solid_cov[r_idx]) * obj_alpha * f64(const_sm)
				if p <= 0.0 {
					continue
				}
				a_eff := f32(1.0 - pow_f64_int(max(1.0 - p, 0.0), repeat_count))
				dst_row := surf.pixels[s_base + lx0 : s_base + lx0 + span]
				ga_row  := surf.group_alpha[s_base + lx0 : s_base + lx0 + span]
				if a_eff >= 0.999999 {
					solid_px := gfx.RGBA_F32{src_r, src_g, src_b, 1.0}
					for i in 0..<span {
						dst_row[i] = solid_px
						ga_row[i] = 1.0
					}
				} else {
					src_pm := simd.f32x4{src_r * a_eff, src_g * a_eff, src_b * a_eff, a_eff}
					inv_a := 1.0 - a_eff
					for i in 0..<span {
						dst_row[i] = simd_blend_normal_premul_pixel(dst_row[i], src_pm, inv_a)
						ag := ga_row[i]
						ga_row[i] = ag + a_eff - ag * a_eff
					}
				}
				continue
			}

			// Variable coverage and/or variable SMask
			off := 0
			if sb.runs.kind[r_idx] != .Solid {
				off = int(sb.runs.alpha_off[r_idx]) + (rx0 - int(sb.runs.x0[r_idx]))
			}
			dst_row := surf.pixels[s_base + lx0 : s_base + lx0 + span]
			ga_row  := surf.group_alpha[s_base + lx0 : s_base + lx0 + span]
			for i in 0..<span {
				c := f64(sb.runs.solid_cov[r_idx]) if sb.runs.kind[r_idx] == .Solid else f64(sb.alpha_pool[off + i])
				if c <= 0.0 {
					continue
				}
				sm := f64(smask_ref_sample(smask_ref, rx0 + i, row)) if has_var_smask else f64(const_sm)
				p := c * obj_alpha * sm
				if p <= 0.0 {
					continue
				}
				a_eff := f32(1.0 - pow_f64_int(max(1.0 - p, 0.0), repeat_count))
				src_pm := simd.f32x4{src_r * a_eff, src_g * a_eff, src_b * a_eff, a_eff}
				dst_row[i] = simd_blend_normal_premul_pixel(dst_row[i], src_pm, 1.0 - a_eff)
				ag := ga_row[i]
				ga_row[i] = ag + a_eff - ag * a_eff
			}
		}
	}
}

@(private)
composite_cov_window_direct :: proc(
	surf: ^Band_Surface,
	surf_win: Surf_Window,
	cov_win: []f32,
	draw_win: Surf_Window,
	clip: ^Band_Clip_State,
	smask_ref: ^SMask_Ref,
	src_rgba: gfx.RGBA_F64,
	alpha_is_shape: bool,
	blend_mode: gfx.Blend_Mode,
	sm_scratch: []f32,
) {
	if surf == nil || surf_window_empty(draw_win) || surf_window_empty(surf_win) {
		return
	}
	if clip != nil && clip.kind == .Empty {
		return
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 && (!surf.knockout || alpha_is_shape) {
		return
	}
	if smask_ref != nil && smask_ref.const_only && smask_ref.outside_val <= 0.0 && (!surf.knockout || alpha_is_shape) {
		return
	}

	dw := draw_win.x1 - draw_win.x0
	surf_w := surf_win.x1 - surf_win.x0
	y0 := max(draw_win.y0, surf_win.y0)
	y1 := min(draw_win.y1, surf_win.y1)
	x0 := max(draw_win.x0, surf_win.x0)
	x1 := min(draw_win.x1, surf_win.x1)
	if y1 <= y0 || x1 <= x0 {
		return
	}
	span := x1 - x0
	cx_off := x0 - draw_win.x0
	lx0 := x0 - surf_win.x0
	use_clip := clip != nil && clip.kind != .Unclipped

	fast_normal := !surf.knockout && !surf.track_shape && (blend_mode == .Normal || blend_mode == .Compatible)
	src_r := f32(gfx.clamp01(src_rgba.r))
	src_g := f32(gfx.clamp01(src_rgba.g))
	src_b := f32(gfx.clamp01(src_rgba.b))
	obj_a32 := f32(obj_alpha)
	src_unit := simd.f32x4{src_r, src_g, src_b, 1.0}
	solid_px := gfx.RGBA_F32{src_r, src_g, src_b, 1.0}

	for row in y0..<y1 {
		lrow := row - draw_win.y0
		row_cov := cov_win[lrow * dw + cx_off : lrow * dw + cx_off + span]
		if use_clip {
			band_clip_mask_row_window(clip, row, x0, x1, row_cov)
		}

		has_var_smask := smask_ref != nil && !smask_ref.const_only && row >= smask_ref.win.y0 && row < smask_ref.win.y1
		const_sm := f32(1.0)
		if smask_ref != nil && !has_var_smask {
			const_sm = smask_ref.outside_val
			if const_sm <= 0.0 && (!surf.knockout || alpha_is_shape) {
				continue
			}
		}

		if fast_normal && !has_var_smask {
			eff_mul := obj_a32 * const_sm
			if eff_mul <= 0.0 {
				continue
			}
			s_base := (row - surf_win.y0) * surf_w + lx0
			dst_row := surf.pixels[s_base : s_base + span]
			ga_row  := surf.group_alpha[s_base : s_base + span]
			if eff_mul >= 0.999999 {
				i := 0
				for i + 4 <= span {
					c0 := row_cov[i]
					c1 := row_cov[i + 1]
					c2 := row_cov[i + 2]
					c3 := row_cov[i + 3]
					if c0 <= 0.0 && c1 <= 0.0 && c2 <= 0.0 && c3 <= 0.0 {
						i += 4
						continue
					}
					if c0 >= 0.999999 && c1 >= 0.999999 && c2 >= 0.999999 && c3 >= 0.999999 {
						dst_row[i]     = solid_px
						dst_row[i + 1] = solid_px
						dst_row[i + 2] = solid_px
						dst_row[i + 3] = solid_px
						ga_row[i]     = 1.0
						ga_row[i + 1] = 1.0
						ga_row[i + 2] = 1.0
						ga_row[i + 3] = 1.0
						i += 4
						continue
					}
					for k in 0..<4 {
						c := row_cov[i + k]
						if c <= 0.0 {
							continue
						}
						if c >= 0.999999 {
							dst_row[i + k] = solid_px
							ga_row[i + k] = 1.0
						} else {
							a_vec := simd.f32x4{c, c, c, c}
							dst_row[i + k] = simd_blend_normal_premul_pixel(dst_row[i + k], src_unit * a_vec, 1.0 - c)
							ag := ga_row[i + k]
							ga_row[i + k] = ag + c - ag * c
						}
					}
					i += 4
				}
				for i < span {
					c := row_cov[i]
					if c > 0.0 {
						if c >= 0.999999 {
							dst_row[i] = solid_px
							ga_row[i] = 1.0
						} else {
							a_vec := simd.f32x4{c, c, c, c}
							dst_row[i] = simd_blend_normal_premul_pixel(dst_row[i], src_unit * a_vec, 1.0 - c)
							ag := ga_row[i]
							ga_row[i] = ag + c - ag * c
						}
					}
					i += 1
				}
			} else {
				for i in 0..<span {
					c := row_cov[i]
					if c <= 0.0 {
						continue
					}
					a_eff := c * eff_mul
					a_vec := simd.f32x4{a_eff, a_eff, a_eff, a_eff}
					dst_row[i] = simd_blend_normal_premul_pixel(dst_row[i], src_unit * a_vec, 1.0 - a_eff)
					ag := ga_row[i]
					ga_row[i] = ag + a_eff - ag * a_eff
				}
			}
			continue
		}

		sm_row: []f32 = nil
		if smask_ref != nil && len(sm_scratch) >= span {
			smask_ref_fill_row(smask_ref, row, x0, x1, sm_scratch[:span])
			sm_row = sm_scratch[:span]
		}
		composite_coverage_row_win(
			surf,
			surf_win.x0,
			surf_win.y0,
			surf_w,
			row,
			x0,
			x1,
			row_cov,
			sm_row,
			src_rgba,
			alpha_is_shape,
			blend_mode,
		)
	}
}

@(private)
exec_single_draw_cmd_soa :: proc(
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	cmd_idx: int,
	cur_frame: ^Pooled_Surface,
	cur_clip: ^Band_Clip_State,
	cur_smask: ^SMask_Ref,
	parent_ctm: gfx.Matrix_2D,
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
	conflate: ^Subpixel_Conflation_Buf = nil,
	lattice_cache: ^Lattice_Band_Cache = nil,
	repeat_count: int = 1,
	giant_cache: ^Giant_Path_Edge_Cache = nil,
	glyph_plan: ^Page_Glyph_Plan = nil,
) {
	if cur_clip.kind == .Empty || surf_window_empty(cur_frame.win) {
		return
	}

	kind   := hot.kinds[cmd_idx]
	dev_bb := hot.bboxes[cmd_idx]
	flags  := hot.flags[cmd_idx]
	band_y0 := f64(band_y0_i)
	band_y1 := f64(band_y0_i + band_h)

	// Hot-only early band-row culling BEFORE touching cold draw payloads or CTM
	if !hot_flag_has(flags, .Is_Unbounded) {
		if gfx.rect_is_empty(dev_bb) || dev_bb.y1 <= band_y0 || dev_bb.y0 >= band_y1 {
			return
		}
		if kind == .Stroke_Path && (dev_bb.x0 >= f64(band_w) || dev_bb.x1 <= 0.0) {
			return
		}
	}

	alpha_is_shape := hot_flag_has(flags, .Alpha_Is_Shape)
	allow_zero_ko := cur_frame.surf.knockout && !alpha_is_shape
	if cur_smask != nil && cur_smask.const_only && cur_smask.outside_val <= 0.0 && !allow_zero_ko {
		return
	}

	draw := &cold.draws[hot.payload_ids[cmd_idx]]
	eff_color := draw.color
	if pat_ctx != nil && pat_ctx.is_uncolored {
		eff_color.r = pat_ctx.uncolored_rgb[0]
		eff_color.g = pat_ctx.uncolored_rgb[1]
		eff_color.b = pat_ctx.uncolored_rgb[2]
	}
	if eff_color.a <= 0.0 && !allow_zero_ko {
		return
	}

	eff_ctm := cold.ctms[hot.ctm_ids[cmd_idx]]
	surf_w := cur_frame.win.x1 - cur_frame.win.x0

	#partial switch kind {
	case .Fill_Path:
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

		is_rect := hot_flag_has(flags, .Is_Rect)
		subpixel_eligible := conflate != nil &&
		                     !cur_frame.surf.knockout &&
		                     draw.blend_mode == .Normal &&
		                     !alpha_is_shape &&
		                     eff_color.a > 0.0 &&
		                     (dev_bb.x1 - dev_bb.x0 < 1.5 || dev_bb.y1 - dev_bb.y0 < 1.5) &&
		                     subpixel_conflate_ensure(conflate, band_w, band_h, virtual.arena_allocator(arena))

		if subpixel_eligible {
			subpixel_conflate_prepare_bbox(conflate, dev_bb, &cur_frame.surf, cur_frame.win)
			if is_rect {
				subpixel_conflate_add_rect(conflate, dev_bb.x0, dev_bb.y0 - band_y0, dev_bb.x1, dev_bb.y1 - band_y0, draw_win, cur_clip, cur_smask, eff_color)
				return
			}
			// Fast exact Shoelace area for a single simple polygon (including collinear-Bezier sides
			// like abismo's curved buildings) lying completely inside 1 pixel.
			if draw.rule == .Non_Zero && draw_win.x1 - draw_win.x0 == 1 && draw_win.y1 - draw_win.y0 == 1 &&
			   dev_bb.x0 >= f64(draw_win.x0) && dev_bb.x1 <= f64(draw_win.x1) &&
			   dev_bb.y0 >= f64(band_y0_i + draw_win.y0) && dev_bb.y1 <= f64(band_y0_i + draw_win.y1) &&
			   len(draw.path.verbs) >= 4 && len(draw.path.verbs) <= 24 && len(draw.path.points) >= 3 &&
			   draw.path.verbs[0] == .Move_To {
				pts := draw.path.points
				n_pts := len(pts)
				p0 := gfx.matrix_transform_point(eff_ctm, pts[0])
				prev := p0
				area2 := 0.0
				pi := 1
				simple_poly := true
				for vi in 1..<len(draw.path.verbs) {
					switch draw.path.verbs[vi] {
					case .Line_To:
						if pi >= n_pts { simple_poly = false; break }
						cur := gfx.matrix_transform_point(eff_ctm, pts[pi])
						pi += 1
						area2 += prev.x * cur.y - cur.x * prev.y
						prev = cur
					case .Quad_To:
						if pi + 1 >= n_pts { simple_poly = false; break }
						c1 := gfx.matrix_transform_point(eff_ctm, pts[pi])
						cur := gfx.matrix_transform_point(eff_ctm, pts[pi + 1])
						pi += 2
						if !point_within_line_tol(c1, prev, cur, 0.05, 0.0025) {
							simple_poly = false
							break
						}
						area2 += prev.x * cur.y - cur.x * prev.y
						prev = cur
					case .Cubic_To:
						if pi + 2 >= n_pts { simple_poly = false; break }
						c1 := gfx.matrix_transform_point(eff_ctm, pts[pi])
						c2 := gfx.matrix_transform_point(eff_ctm, pts[pi + 1])
						cur := gfx.matrix_transform_point(eff_ctm, pts[pi + 2])
						pi += 3
						if !point_within_line_tol(c1, prev, cur, 0.05, 0.0025) ||
						   !point_within_line_tol(c2, prev, cur, 0.05, 0.0025) {
							simple_poly = false
							break
						}
						area2 += prev.x * cur.y - cur.x * prev.y
						prev = cur
					case .Close:
						area2 += prev.x * p0.y - p0.x * prev.y
						prev = p0
					case .Move_To:
						simple_poly = false
					}
					if !simple_poly {
						break
					}
				}
				if simple_poly {
					if prev != p0 {
						area2 += prev.x * p0.y - p0.x * prev.y
					}
					cov_buf[0] = f32(gfx.clamp01(0.5 * abs(area2)))
					subpixel_conflate_add_cov_window(conflate, cov_buf, draw_win, cur_clip, cur_smask, eff_color)
					return
				}
			}
			clear(edges)
			flatness := draw.flatness if draw.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(edges, draw.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
			if len(edges^) == 0 {
				return
			}
			rasterize_band_edges_window(edges^[:], draw.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
			subpixel_conflate_add_cov_window(conflate, cov_buf, draw_win, cur_clip, cur_smask, eff_color)
			return
		}

		if conflate != nil {
			subpixel_conflate_flush(conflate, &cur_frame.surf, cur_frame.win)
		}

		if is_rect {
			sparse_strips_from_rect(strips, dev_bb.x0, dev_bb.y0 - band_y0, dev_bb.x1, dev_bb.y1 - band_y0, draw_win, cur_clip, 1.0)
			if repeat_count > 1 && !cur_frame.surf.knockout && !alpha_is_shape && draw.blend_mode == .Normal {
				sparse_composite_repeated_strips_onto_surf(strips, &cur_frame.surf, cur_frame.win, cur_smask, eff_color, repeat_count)
			} else {
				sparse_composite_strips_onto_surf(strips, &cur_frame.surf, cur_frame.win, cur_smask, eff_color, alpha_is_shape, draw.blend_mode)
			}
			return
		}

		used_glyph_mask := false
		if glyph_plan != nil && cmd_idx < len(glyph_plan.cmd_slot) && parent_ctm.a == 1 && parent_ctm.b == 0 && parent_ctm.c == 0 && parent_ctm.d == 1 && parent_ctm.e == 0 && parent_ctm.f == 0 {
			if gslot := glyph_plan.cmd_slot[cmd_idx]; gslot >= 0 {
				gmask := glyph_plan.masks[gslot]
				if ok_gm, non_empty := fill_cov_window_from_glyph_mask(gmask, int(math.floor(eff_ctm.e)), int(math.floor(eff_ctm.f)), band_y0_i, draw_win, cov_buf); ok_gm {
					if !non_empty {
						return
					}
					used_glyph_mask = true
				}
			}
		}
		if !used_glyph_mask {
			if gp_edges, ok_gp := lookup_giant_path_edges(giant_cache, cmd_idx); ok_gp && parent_ctm.a == 1 && parent_ctm.b == 0 && parent_ctm.c == 0 && parent_ctm.d == 1 && parent_ctm.e == 0 && parent_ctm.f == 0 {
				if len(gp_edges) == 0 {
					return
				}
				rasterize_compact_page_edges_window(gp_edges, draw.rule, band_y0_i, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf)
			} else {
				clear(edges)
				flatness := draw.flatness if draw.flatness > 0.0 else 1.0
				flatten_path_to_band_edges(edges, draw.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
				if len(edges^) == 0 {
					return
				}
				rasterize_band_edges_window(edges^[:], draw.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
			}
		}
		if repeat_count > 1 && !cur_frame.surf.knockout && !alpha_is_shape && draw.blend_mode == .Normal {
			sparse_strips_from_cov_window(strips, cov_buf, draw_win, cur_clip)
			sparse_composite_repeated_strips_onto_surf(strips, &cur_frame.surf, cur_frame.win, cur_smask, eff_color, repeat_count)
		} else {
			composite_cov_window_direct(&cur_frame.surf, cur_frame.win, cov_buf, draw_win, cur_clip, cur_smask, eff_color, alpha_is_shape, draw.blend_mode, strips.sm_scratch)
		}

	case .Stroke_Path:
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
		if draw.stroke_style.line_cap == .Round && len(dot_cov_buf^) == 0 {
			dot_cov_buf^ = make([]f32, band_w * band_h, virtual.arena_allocator(arena))
		}
		flatness := draw.flatness if draw.flatness > 0.0 else 1.0
		cov_scale, has_dots := flatten_stroke_with_dot_cov(
			edges,
			dot_cov_buf^,
			dot_cov_zeroed,
			draw.path,
			draw.stroke_style,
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
		dev_width := draw.stroke_style.line_width * gfx.matrix_max_scale(eff_ctm)
		stroke_subpixel_eligible := conflate != nil &&
		                            !cur_frame.surf.knockout &&
		                            draw.blend_mode == .Normal &&
		                            !alpha_is_shape &&
		                            eff_color.a >= 1.0 - 1e-6 &&
		                            repeat_count == 1 &&
		                            !has_dots &&
		                            len(edges^) > 0 &&
		                            dev_width > 0.0 && dev_width < 1.0 &&
		                            subpixel_conflate_ensure(conflate, band_w, band_h, virtual.arena_allocator(arena))
		if stroke_subpixel_eligible {
			// Compute tight stroke bbox inset by 0.25*dev_width so adjacent hatching/grid strokes
			// conflate without seams while identical overlapping strokes still flush.
			ex0 := max(f64); ey0 := max(f64); ex1 := -max(f64); ey1 := -max(f64)
			for e in edges^ {
				ex0 = min(ex0, min(e.x0, e.x1))
				ex1 = max(ex1, max(e.x0, e.x1))
				ey0 = min(ey0, e.y0)
				ey1 = max(ey1, e.y1)
			}
			inset := 0.25 * dev_width
			core_bb := gfx.Rect_F64{
				x0 = min(ex0 + inset, 0.5 * (ex0 + ex1)),
				y0 = min(ey0 + inset, 0.5 * (ey0 + ey1)) + band_y0,
				x1 = max(ex1 - inset, 0.5 * (ex0 + ex1)),
				y1 = max(ey1 - inset, 0.5 * (ey0 + ey1)) + band_y0,
			}
			subpixel_conflate_prepare_bbox(conflate, core_bb, &cur_frame.surf, cur_frame.win)
			rasterize_band_edges_window(edges^[:], .Non_Zero, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, cov_scale, micro_hairline = (dev_width < 0.05))
			subpixel_conflate_add_cov_window(conflate, cov_buf, draw_win, cur_clip, cur_smask, eff_color)
			return
		}
		if conflate != nil {
			subpixel_conflate_flush(conflate, &cur_frame.surf, cur_frame.win)
		}
		if len(edges^) > 0 {
			rasterize_band_edges_window(edges^[:], .Non_Zero, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, cov_scale, micro_hairline = (dev_width > 0.0 && dev_width < 0.05))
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
				clear_dot_cov_after_draw(dot_cov_buf^, dot_cov_zeroed, dev_bb, band_y0_i, band_w, band_h)
			}
			if repeat_count > 1 && !cur_frame.surf.knockout && !alpha_is_shape && draw.blend_mode == .Normal {
				sparse_strips_from_cov_window(strips, cov_buf, draw_win, cur_clip)
				sparse_composite_repeated_strips_onto_surf(strips, &cur_frame.surf, cur_frame.win, cur_smask, eff_color, repeat_count)
			} else {
				composite_cov_window_direct(&cur_frame.surf, cur_frame.win, cov_buf, draw_win, cur_clip, cur_smask, eff_color, alpha_is_shape, draw.blend_mode, strips.sm_scratch)
			}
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
					alpha_is_shape,
					draw.blend_mode,
				)
			}
			clear_dot_cov_after_draw(dot_cov_buf^, dot_cov_zeroed, dev_bb, band_y0_i, band_w, band_h)
		}

	case .Fill_Shading:
		if draw.shading == nil {
			return
		}
		sh_alpha := eff_color.a
		scratch_alloc := virtual.arena_allocator(scratch_arena)
		has_sh_shape := hot_flag_has(flags, .Has_Shading_Shape)

		sh_dev_bb: gfx.Rect_F64
		has_sh_bb := false
		if has_sh_shape {
			sh_dev_bb = dev_bb
			has_sh_bb = !gfx.rect_is_empty(sh_dev_bb)
			if !has_sh_bb {
				return
			}
		} else {
			if cur_clip.kind == .Masked {
				if cx0, cy0, cx1, cy1, ok_c := band_clip_active_bbox(cur_clip); ok_c {
					sh_dev_bb = gfx.Rect_F64{cx0, cy0 + band_y0, cx1, cy1 + band_y0}
					has_sh_bb = true
				}
			}
			if !hot_flag_has(flags, .Is_Unbounded) && !gfx.rect_is_empty(dev_bb) {
				if has_sh_bb {
					sh_dev_bb = gfx.rect_intersect(sh_dev_bb, dev_bb)
				} else {
					sh_dev_bb = dev_bb
					has_sh_bb = true
				}
			}
			if has_sh_bb && (gfx.rect_is_empty(sh_dev_bb) || sh_dev_bb.y1 <= band_y0 || sh_dev_bb.y0 >= band_y1) {
				return
			}
		}

		conflate_sh: ^Subpixel_Conflation_Buf = nil
		if has_sh_bb && conflate != nil &&
		   !cur_frame.surf.knockout &&
		   draw.blend_mode == .Normal &&
		   !alpha_is_shape &&
		   eff_color.a > 0.0 &&
		   (sh_dev_bb.x1 - sh_dev_bb.x0 < 1.5 || sh_dev_bb.y1 - sh_dev_bb.y0 < 1.5) &&
		   subpixel_conflate_ensure(conflate, band_w, band_h, virtual.arena_allocator(arena)) {
			subpixel_conflate_prepare_bbox(conflate, sh_dev_bb, &cur_frame.surf, cur_frame.win)
			conflate_sh = conflate
		} else if conflate != nil {
			subpixel_conflate_flush(conflate, &cur_frame.surf, cur_frame.win)
		}

		if has_sh_shape {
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

			if hot_flag_has(flags, .Is_Rect) {
				dw := draw_win.x1 - draw_win.x0
				ry0 := sh_dev_bb.y0 - band_y0
				ry1 := sh_dev_bb.y1 - band_y0
				for row in draw_win.y0..<draw_win.y1 {
					yc := gfx.clamp01(min(ry1, f64(row + 1)) - max(ry0, f64(row)))
					r_off := (row - draw_win.y0) * dw
					if yc <= 0.0 {
						mem.zero_slice(cov_buf[r_off : r_off + dw])
						continue
					}
					for px in draw_win.x0..<draw_win.x1 {
						xc := gfx.clamp01(min(sh_dev_bb.x1, f64(px + 1)) - max(sh_dev_bb.x0, f64(px)))
						cov_buf[r_off + (px - draw_win.x0)] = f32(xc * yc)
					}
				}
			} else {
				clear(edges)
				flatness := draw.flatness if draw.flatness > 0.0 else 1.0
				flatten_path_to_band_edges(edges, draw.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
				if len(edges^) == 0 {
					return
				}
				rasterize_band_edges_window(edges^[:], draw.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
			}
			sh_ctm := parent_ctm
			if hot_flag_has(flags, .Has_Pattern_Base_Ctm) {
				sh_ctm = gfx.matrix_multiply(draw.pattern_base_ctm, parent_ctm)
			}
			lat_idx := lookup_lattice_index(lattice_cache, draw.shading, sh_ctm)
			rasterize_shading_band_win(
				&cur_frame.surf,
				cur_frame.win,
				draw.shading,
				sh_ctm,
				band_y0_i,
				band_w,
				band_h,
				cur_clip,
				nil,
				cur_smask,
				cov_buf,
				sh_alpha,
				draw.blend_mode,
				scratch_alloc,
				draw_win,
				conflate_sh,
				alpha_is_shape,
				lat_idx,
			)
		} else {
			lat_idx := lookup_lattice_index(lattice_cache, draw.shading, eff_ctm)
			rasterize_shading_band_win(
				&cur_frame.surf,
				cur_frame.win,
				draw.shading,
				eff_ctm,
				band_y0_i,
				band_w,
				band_h,
				cur_clip,
				nil,
				cur_smask,
				nil,
				sh_alpha,
				draw.blend_mode,
				scratch_alloc,
				Surf_Window{},
				conflate_sh,
				alpha_is_shape,
				lat_idx,
			)
		}

	case .Fill_Pattern:
		if draw.pattern == nil {
			return
		}
		if conflate != nil {
			subpixel_conflate_flush(conflate, &cur_frame.surf, cur_frame.win)
		}
		clear(edges)
		flatness := draw.flatness if draw.flatness > 0.0 else 1.0
		flatten_path_to_band_edges(edges, draw.path, eff_ctm, 0.0, band_y0, band_w, band_h, flatness)
		if len(edges^) == 0 {
			return
		}
		rasterize_band_edges(edges^[:], draw.rule, band_w, band_h, scratch, cov_buf, 1.0)

		base_ctm := gfx.matrix_multiply(draw.pattern_base_ctm, parent_ctm) if hot_flag_has(flags, .Has_Pattern_Base_Ctm) else parent_ctm
		render_pattern_fill_onto_surface(
			&cur_frame.surf,
			draw.pattern,
			cov_buf,
			dev_bb,
			base_ctm,
			band_y0_i,
			band_w,
			band_h,
			cur_clip,
			nil,
			eff_color,
			draw.blend_mode,
			pat_ctx,
			arena,
			scratch_arena,
			cur_frame.win,
			cur_smask,
		)
	}
}

@(private)
exec_cmds_onto_surface_soa :: proc(
	root_surf: ^Band_Surface,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	parent_ctm: gfx.Matrix_2D,
	band_y0_i, band_w, band_h: int,
	pat_ctx: ^Pattern_Exec_Ctx,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
	pre_clip: ^Band_Clip_State = nil,
	plan: ^Shortcut_Plan = nil,
	lattice_cache: ^Lattice_Band_Cache = nil,
	giant_cache: ^Giant_Path_Edge_Cache = nil,
	glyph_plan: ^Page_Glyph_Plan = nil,
) {
	if hot == nil || cold == nil || hot.count <= 0 {
		return
	}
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
	cov_bytes, _ := mem.alloc_bytes_non_zeroed(band_w * band_h * size_of(f32), align_of(f32), alloc)
	cov_buf := ([^]f32)(raw_data(cov_bytes))[:band_w * band_h] if len(cov_bytes) > 0 else nil
	run_cmds := make([dynamic]int, 0, 64, alloc)
	dot_cov_buf: []f32
	dot_cov_zeroed := false

	use_plan := plan != nil && len(plan.run_by_cmd) == hot.count &&
	            parent_ctm.a == 1 && parent_ctm.b == 0 && parent_ctm.c == 0 &&
	            parent_ctm.d == 1 && parent_ctm.e == 0 && parent_ctm.f == 0

	kinds := hot.kinds
	flags := hot.flags
	bboxes := hot.bboxes
	pids := hot.payload_ids
	cids := hot.ctm_ids

	cmd_idx := 0
	for cmd_idx < hot.count {
		kind := kinds[cmd_idx]
		if skip_smask_depth > 0 {
			if kind == .Begin_SMask {
				skip_smask_depth += 1
			} else if kind == .End_SMask {
				skip_smask_depth -= 1
			}
			cmd_idx += 1
			continue
		}

		// Fast path: execute pruned pure-draw BVH run scanning ONLY Hot_Cmd_SoA
		if use_plan && plan.run_by_cmd[cmd_idx] >= 0 {
			run_idx := int(plan.run_by_cmd[cmd_idx])
			cur := &layers[len(layers) - 1]
			cur_frame := &cur.surf_stack[len(cur.surf_stack) - 1]
			cur_clip := cur.clip_state
			active_win := clip_intersect_surf_window(cur_frame.win, cur_clip)
			can_occlude := cur_frame.surf.isolated && !cur_frame.surf.knockout &&
			               (cur.active_smask_ref == nil || (cur.active_smask_ref.const_only && cur.active_smask_ref.outside_val >= 0.999999))

			run_tmp := virtual.arena_temp_begin(scratch_arena)
			shortcut_query_draw_run_soa(plan, hot, run_idx, active_win, band_y0_i, band_w, band_h, cur_clip, can_occlude, &run_cmds)
			virtual.arena_temp_end(run_tmp)

			ri := 0
			for ri < len(run_cmds) {
				k := run_cmds[ri]
				rep := 1
				if !cur_frame.surf.knockout && !cur_frame.surf.track_shape && !hot_flag_has(hot.flags[k], .Alpha_Is_Shape) {
					for ri + rep < len(run_cmds) && same_draw_cmd_for_repeat(hot, cold, k, run_cmds[ri + rep]) {
						rep += 1
					}
				}
				draw_tmp := virtual.arena_temp_begin(scratch_arena)
				exec_single_draw_cmd_soa(
					hot,
					cold,
					k,
					cur_frame,
					cur_clip,
					cur.active_smask_ref,
					parent_ctm,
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
					&conflate,
					lattice_cache,
					rep,
					giant_cache,
					glyph_plan,
				)
				virtual.arena_temp_end(draw_tmp)
				ri += rep
			}

			cmd_idx = int(plan.runs[run_idx].end_cmd)
			continue
		}

		cmd_tmp := virtual.arena_temp_begin(scratch_arena)
		cur := &layers[len(layers) - 1]
		cur_frame := &cur.surf_stack[len(cur.surf_stack) - 1]
		cur_clip := cur.clip_state
		f := flags[cmd_idx]
		pid := pids[cmd_idx]

		switch kind {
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

			sm_desc := cold.smasks[pid]
			sm_win := root_win
			if use_plan {
				tw, ok_tw := shortcut_subtree_window(plan, cmd_idx, band_y0_i, band_w, band_h, root_win, nil, false)
				if ok_tw {
					if surf_window_empty(tw) {
						sm_copy := sm_desc
						outside := f32(gfx.smask_eval_luminosity(&sm_copy, gfx.RGBA_F64{0, 0, 0, 0}))
						band_pool_release_smask(&pool, &cur.active_smask_ref)
						cur.active_smask_ref = band_pool_create_const_smask(&pool, outside)
						virtual.arena_temp_end(cmd_tmp)
						cmd_idx = int(plan.scopes[cmd_idx].match_idx) + 1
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
				smask_desc         = sm_desc,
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
						cmd_idx = int(plan.scopes[cmd_idx].match_idx) + 1
						continue
					}
					gw = tw
				}
			}

			grp_p := cold.groups[pid]
			isolated := hot_flag_has(f, .Isolated)
			knockout := hot_flag_has(f, .Knockout)
			alpha_is_shape := hot_flag_has(f, .Alpha_Is_Shape)
			grp, ok_grp := band_pool_acquire_surface(
				&pool,
				gw,
				isolated,
				knockout,
				grp_p.group_alpha,
				grp_p.blend_mode,
				track_shape    = cur_frame.surf.track_shape || knockout,
				alpha_is_shape = alpha_is_shape,
			)
			if !ok_grp {
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}
			subpixel_conflate_flush(&conflate, &cur_frame.surf, cur_frame.win)
			if !isolated {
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
			if hot_flag_has(f, .Is_Rect) {
				r := bboxes[cmd_idx]
				band_clip_apply_rect(cur_clip, r.x0, r.y0 - band_y0, r.x1, r.y1 - band_y0)
				virtual.arena_temp_end(cmd_tmp)
				cmd_idx += 1
				continue
			}
			draw := &cold.draws[pid]
			eff_ctm := cold.ctms[cids[cmd_idx]]
			clear(&edges)
			flatness := draw.flatness if draw.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(&edges, draw.path, eff_ctm, 0.0, band_y0, band_w, band_h, flatness)
			band_clip_apply_edges(cur_clip, edges[:], draw.rule)

		case .Fill_Path, .Stroke_Path, .Fill_Shading, .Fill_Pattern:
			exec_single_draw_cmd_soa(
				hot,
				cold,
				cmd_idx,
				cur_frame,
				cur_clip,
				cur.active_smask_ref,
				parent_ctm,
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
				&conflate,
				lattice_cache,
				1,
				giant_cache,
				glyph_plan,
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
	_ = pre_bboxes
	_ = plan
	if len(cmds) == 0 {
		return
	}
	mark := virtual.arena_temp_begin(arena)
	defer virtual.arena_temp_end(mark)
	hot, cold := render_cmds_to_soa(cmds, parent_ctm, virtual.arena_allocator(arena))
	exec_cmds_onto_surface_soa(
		root_surf,
		&hot,
		&cold,
		parent_ctm,
		band_y0_i,
		band_w,
		band_h,
		pat_ctx,
		arena,
		scratch_arena,
		pre_clip,
		nil,
		nil,
	)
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

@(private="file")
pack_band_over_fb_rgba8 :: proc(src_row: []gfx.RGBA_F32, dst_bytes: []u8, alpha_mode: Output_Alpha_Mode) {
	inv255 := f32(1.0 / 255.0)
	for i in 0..<len(src_row) {
		p := src_row[i]
		if p.a <= 0.0 {
			continue
		}
		off := i * 4
		if p.a >= 1.0 - 1e-6 {
			dst_bytes[off + 0] = u8(clamp(int(p.r * 255.0 + 0.5), 0, 255))
			dst_bytes[off + 1] = u8(clamp(int(p.g * 255.0 + 0.5), 0, 255))
			dst_bytes[off + 2] = u8(clamp(int(p.b * 255.0 + 0.5), 0, 255))
			dst_bytes[off + 3] = 255
			continue
		}
		da := f32(dst_bytes[off + 3]) * inv255
		dr := f32(dst_bytes[off + 0]) * inv255
		dg := f32(dst_bytes[off + 1]) * inv255
		db := f32(dst_bytes[off + 2]) * inv255
		if alpha_mode == .Straight_RGBA8 {
			dr *= da
			dg *= da
			db *= da
		}
		inv_sa := 1.0 - p.a
		or := p.r + dr * inv_sa
		og := p.g + dg * inv_sa
		ob := p.b + db * inv_sa
		oa := p.a + da * inv_sa
		if alpha_mode == .Straight_RGBA8 && oa > 1e-6 {
			inv_oa := 1.0 / oa
			or *= inv_oa
			og *= inv_oa
			ob *= inv_oa
		}
		dst_bytes[off + 0] = u8(clamp(int(or * 255.0 + 0.5), 0, 255))
		dst_bytes[off + 1] = u8(clamp(int(og * 255.0 + 0.5), 0, 255))
		dst_bytes[off + 2] = u8(clamp(int(ob * 255.0 + 0.5), 0, 255))
		dst_bytes[off + 3] = u8(clamp(int(oa * 255.0 + 0.5), 0, 255))
	}
}

@(private)
render_single_band_soa :: proc(
	fb: ^Framebuffer,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	clear_color: gfx.RGBA_F64,
	preserve_fb: bool,
	band_y0_i, band_h: int,
	pat_cache: ^Pattern_Measure_Cache,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
	plan: ^Shortcut_Plan = nil,
	lattice_cache: ^Lattice_Band_Cache = nil,
	giant_cache: ^Giant_Path_Edge_Cache = nil,
	glyph_plan: ^Page_Glyph_Plan = nil,
) {
	virtual.arena_free_all(arena)
	virtual.arena_free_all(scratch_arena)
	alloc := virtual.arena_allocator(arena)
	scratch_alloc := virtual.arena_allocator(scratch_arena)

	prev_temp := context.temp_allocator
	context.temp_allocator = scratch_alloc
	defer context.temp_allocator = prev_temp

	band_w := fb.width
	// Fast empty-band check: if no draw command overlaps [band_y0_i, band_y0_i + band_h),
	// fill fb.pixels directly with paper color and skip all band surface/scratch allocations.
	if !preserve_fb && hot != nil {
		has_any_in_band := false
		if hot.count > 0 {
			by0 := f64(band_y0_i)
			by1 := f64(band_y0_i + band_h)
			kinds := hot.kinds
			flags := hot.flags
			bboxes := hot.bboxes
			for ci in 0..<hot.count {
				k := kinds[ci]
				if k != .Fill_Path && k != .Stroke_Path && k != .Fill_Shading && k != .Fill_Pattern {
					continue
				}
				if hot_flag_has(flags[ci], .Is_Unbounded) {
					has_any_in_band = true
					break
				}
				bb := bboxes[ci]
				if bb.y1 > by0 && bb.y0 < by1 && bb.x1 > 0.0 && bb.x0 < f64(band_w) {
					has_any_in_band = true
					break
				}
			}
		}
		if !has_any_in_band {
			pa := f32(gfx.clamp01(clear_color.a))
			pr := f32(gfx.clamp01(clear_color.r))
			pg := f32(gfx.clamp01(clear_color.g))
			pb := f32(gfx.clamp01(clear_color.b))
			paper_u8: [4]u8
			if fb.alpha_mode == .Straight_RGBA8 {
				if pa <= 1e-6 {
					paper_u8 = {0, 0, 0, 0}
				} else {
					paper_u8 = {
						u8(clamp(int(pr * 255.0 + 0.5), 0, 255)),
						u8(clamp(int(pg * 255.0 + 0.5), 0, 255)),
						u8(clamp(int(pb * 255.0 + 0.5), 0, 255)),
						u8(clamp(int(pa * 255.0 + 0.5), 0, 255)),
					}
				}
			} else {
				paper_u8 = {
					u8(clamp(int(pr * pa * 255.0 + 0.5), 0, 255)),
					u8(clamp(int(pg * pa * 255.0 + 0.5), 0, 255)),
					u8(clamp(int(pb * pa * 255.0 + 0.5), 0, 255)),
					u8(clamp(int(pa * 255.0 + 0.5), 0, 255)),
				}
			}
			paper_packed := transmute(u32)paper_u8
			for row in 0..<band_h {
				dst_off := (band_y0_i + row) * fb.stride
				dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + band_w * 4]))
				for x in 0..<band_w {
					dst_u32[x] = paper_packed
				}
			}
			return
		}
	}

	root_surf, ok_root := band_surface_alloc(band_w, band_h, true, false, 1.0, .Normal, alloc)
	if !ok_root {
		return
	}
	// Note: band_surface_alloc already zero-initializes pixels and group_alpha via `make`.

	band_memo: Band_Pattern_Memo
	band_pattern_memo_init(&band_memo)
	defer band_pattern_memo_destroy(&band_memo)

	pat_calls := 0
	pat_ctx := Pattern_Exec_Ctx{
		cache      = pat_cache,
		band_memo  = &band_memo,
		call_count = &pat_calls,
	}
	exec_cmds_onto_surface_soa(
		&root_surf,
		hot,
		cold,
		gfx.MATRIX_IDENTITY,
		band_y0_i,
		band_w,
		band_h,
		&pat_ctx,
		arena,
		scratch_arena,
		nil,
		plan,
		lattice_cache,
		giant_cache,
		glyph_plan,
	)

	for row in 0..<band_h {
		dst_y := band_y0_i + row
		dst_off := dst_y * fb.stride
		row_px := root_surf.pixels[row * band_w : (row + 1) * band_w]
		if preserve_fb {
			pack_band_over_fb_rgba8(row_px, fb.pixels[dst_off : dst_off + band_w * 4], fb.alpha_mode)
		} else {
			pack_band_over_paper_rgba8(row_px, clear_color, fb.pixels[dst_off : dst_off + band_w * 4], fb.alpha_mode)
		}
	}
}

@(private)
clear_dot_cov_after_draw :: #force_inline proc "contextless" (
	dot_cov: []f32,
	dot_cov_zeroed: ^bool,
	dev_bb: gfx.Rect_F64,
	band_y0_i, band_w, band_h: int,
) {
	cx0 := clamp(int(math.floor(dev_bb.x0)) - 2, 0, band_w)
	cy0 := clamp(int(math.floor(dev_bb.y0)) - band_y0_i - 2, 0, band_h)
	cx1 := clamp(int(math.ceil(dev_bb.x1)) + 2, 0, band_w)
	cy1 := clamp(int(math.ceil(dev_bb.y1)) - band_y0_i + 2, 0, band_h)
	if (cx1 - cx0) * (cy1 - cy0) * 4 < band_w * band_h {
		for r in cy0..<cy1 {
			mem.zero_slice(dot_cov[r * band_w + cx0 : r * band_w + cx1])
		}
	} else {
		dot_cov_zeroed^ = false
	}
}

@(private)
can_use_direct_rgba8 :: proc(
	fb: ^Framebuffer,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	cfg: Band_Config,
) -> bool {
	if fb == nil || hot == nil || cold == nil {
		return false
	}
	if fb.alpha_mode != .Straight_RGBA8 || cfg.preserve_fb || cfg.clear_color.a < 0.999999 {
		return false
	}
	kinds := hot.kinds
	flags := hot.flags
	pids  := hot.payload_ids
	bboxes := hot.bboxes
	for i in 0..<hot.count {
		k := kinds[i]
		#partial switch k {
		case .Fill_Path, .Stroke_Path:
			if hot_flag_has(flags[i], .Alpha_Is_Shape) {
				return false
			}
			d := &cold.draws[pids[i]]
			if d.blend_mode != .Normal && d.blend_mode != .Compatible {
				return false
			}
			// Keep RGBA_F32 for ultra-low-alpha accumulations (e.g. CA=0.002) where 8-bit quantization drifts
			if d.color.a > 0.0 && d.color.a < 0.05 {
				return false
			}
			// Keep RGBA_F32 when subpixel conflation could apply (< 1.5px fills)
			if k == .Fill_Path {
				bb := bboxes[i]
				if bb.x1 - bb.x0 < 1.5 || bb.y1 - bb.y0 < 1.5 {
					return false
				}
			}
		case .Fill_Shading:
			if hot_flag_has(flags[i], .Alpha_Is_Shape) || !hot_flag_has(flags[i], .Has_Shading_Shape) {
				return false
			}
			d := &cold.draws[pids[i]]
			if d.shading == nil || d.shading.img_w <= 0 || d.shading.img_h <= 0 {
				return false
			}
			if d.blend_mode != .Normal && d.blend_mode != .Compatible {
				return false
			}
			if d.color.a > 0.0 && d.color.a < 0.05 {
				return false
			}
			bb := bboxes[i]
			if bb.x1 - bb.x0 < 1.5 || bb.y1 - bb.y0 < 1.5 {
				return false
			}
		case .Clip_Path, .Save_State, .Restore_State:
			// Supported directly in RGBA8 path
		case:
			return false
		}
	}
	return true
}

@(private)
pack_opaque_rgba8 :: #force_inline proc "contextless" (r, g, b: f64) -> u32 {
	px := [4]u8{
		u8(clamp(int(gfx.clamp01(r) * 255.0 + 0.5), 0, 255)),
		u8(clamp(int(gfx.clamp01(g) * 255.0 + 0.5), 0, 255)),
		u8(clamp(int(gfx.clamp01(b) * 255.0 + 0.5), 0, 255)),
		255,
	}
	return transmute(u32)px
}

@(private)
blend_rgba8_over_opaque :: #force_inline proc "contextless" (dst_px: u32, sr, sg, sb, ia: u32) -> u32 {
	inv := 255 - ia
	d := transmute([4]u8)dst_px
	r := sr * ia + u32(d[0]) * inv + 127
	g := sg * ia + u32(d[1]) * inv + 127
	b := sb * ia + u32(d[2]) * inv + 127
	out := [4]u8{
		u8((r + 1 + (r >> 8)) >> 8),
		u8((g + 1 + (g >> 8)) >> 8),
		u8((b + 1 + (b >> 8)) >> 8),
		255,
	}
	return transmute(u32)out
}

@(private)
composite_rect_rgba8 :: proc(
	fb: ^Framebuffer,
	band_y0_i: int,
	rx0, ry0, rx1, ry1: f64,
	win: Surf_Window,
	clip: ^Band_Clip_State,
	src_rgba: gfx.RGBA_F64,
	repeat_count: int,
) {
	eff_rx0, eff_ry0, eff_rx1, eff_ry1 := rx0, ry0, rx1, ry1
	exact_clipped := false
	if clip != nil {
		if clip.kind == .Empty {
			return
		}
		if clip.kind == .Masked && clip.has_exact_rect {
			eff_rx0 = max(eff_rx0, clip.exact_rect.x0)
			eff_ry0 = max(eff_ry0, clip.exact_rect.y0)
			eff_rx1 = min(eff_rx1, clip.exact_rect.x1)
			eff_ry1 = min(eff_ry1, clip.exact_rect.y1)
			exact_clipped = true
		}
	}
	if eff_rx1 <= eff_rx0 || eff_ry1 <= eff_ry0 || surf_window_empty(win) {
		return
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 {
		return
	}

	ix0 := max(int(math.floor(eff_rx0)), win.x0)
	ix1 := min(int(math.ceil(eff_rx1)), win.x1)
	iy0 := max(int(math.floor(eff_ry0)), win.y0)
	iy1 := min(int(math.ceil(eff_ry1)), win.y1)
	if ix1 <= ix0 || iy1 <= iy0 {
		return
	}

	sr := u32(clamp(int(gfx.clamp01(src_rgba.r) * 255.0 + 0.5), 0, 255))
	sg := u32(clamp(int(gfx.clamp01(src_rgba.g) * 255.0 + 0.5), 0, 255))
	sb := u32(clamp(int(gfx.clamp01(src_rgba.b) * 255.0 + 0.5), 0, 255))
	solid_px := transmute(u32)[4]u8{u8(sr), u8(sg), u8(sb), 255}

	mid_x0 := max(int(math.ceil(eff_rx0)), ix0)
	mid_x1 := min(int(math.floor(eff_rx1)), ix1)

	eff_a_from_cov :: #force_inline proc "contextless" (cov, alpha: f64, rep: int) -> f64 {
		p := cov * alpha
		if rep > 1 {
			return 1.0 - pow_f64_int(max(1.0 - p, 0.0), rep)
		}
		return p
	}

	for row in iy0..<iy1 {
		y_cov := gfx.clamp01(min(eff_ry1, f64(row + 1)) - max(eff_ry0, f64(row)))
		if y_cov <= 0.0 {
			continue
		}
		dst_off := (band_y0_i + row) * fb.stride
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + fb.width * 4]))

		if clip == nil || clip.kind == .Unclipped || exact_clipped {
			if ix0 < mid_x0 && ix0 < ix1 {
				xc := gfx.clamp01(min(eff_rx1, f64(ix0 + 1)) - max(eff_rx0, f64(ix0)))
				ae := eff_a_from_cov(xc * y_cov, obj_alpha, repeat_count)
				ia := u32(ae * 255.0 + 0.5)
				if ia >= 255 {
					dst_u32[ix0] = solid_px
				} else if ia > 0 {
					dst_u32[ix0] = blend_rgba8_over_opaque(dst_u32[ix0], sr, sg, sb, ia)
				}
			}
			if mid_x1 > mid_x0 {
				ae := eff_a_from_cov(y_cov, obj_alpha, repeat_count)
				ia := u32(ae * 255.0 + 0.5)
				if ia >= 255 {
					for x in mid_x0..<mid_x1 {
						dst_u32[x] = solid_px
					}
				} else if ia > 0 {
					for x in mid_x0..<mid_x1 {
						dst_u32[x] = blend_rgba8_over_opaque(dst_u32[x], sr, sg, sb, ia)
					}
				}
			}
			if ix1 > mid_x1 && ix1 - 1 >= mid_x0 {
				rx_last := ix1 - 1
				xc := gfx.clamp01(min(eff_rx1, f64(rx_last + 1)) - max(eff_rx0, f64(rx_last)))
				ae := eff_a_from_cov(xc * y_cov, obj_alpha, repeat_count)
				ia := u32(ae * 255.0 + 0.5)
				if ia >= 255 {
					dst_u32[rx_last] = solid_px
				} else if ia > 0 {
					dst_u32[rx_last] = blend_rgba8_over_opaque(dst_u32[rx_last], sr, sg, sb, ia)
				}
			}
		} else {
			spans := band_clip_active_row(clip, row)
			for sp in spans {
				s0 := max(int(sp.x0), ix0)
				s1 := min(int(sp.x1), ix1)
				if s1 <= s0 {
					continue
				}
				clip_c := f64(clip_mask_coverage(sp.mask))
				if clip_c <= 0.0 {
					continue
				}
				for x in s0..<s1 {
					xc := gfx.clamp01(min(eff_rx1, f64(x + 1)) - max(eff_rx0, f64(x)))
					ae := eff_a_from_cov(xc * y_cov * clip_c, obj_alpha, repeat_count)
					ia := u32(ae * 255.0 + 0.5)
					if ia >= 255 {
						dst_u32[x] = solid_px
					} else if ia > 0 {
						dst_u32[x] = blend_rgba8_over_opaque(dst_u32[x], sr, sg, sb, ia)
					}
				}
			}
		}
	}
}

@(private="file")
Clip_Seam_Cache :: struct {
	valid:  bool,
	edge_x: f64,
	px:     int,
	y0, y1: int,
	bg:     [DEFAULT_BAND_HEIGHT][4]u8,
	fg:     [3]f32,
	cov1:   [DEFAULT_BAND_HEIGHT]f32,
}

@(private)
composite_cov_window_rgba8 :: proc(
	fb: ^Framebuffer,
	band_y0_i: int,
	cov_win: []f32,
	draw_win: Surf_Window,
	clip: ^Band_Clip_State,
	src_rgba: gfx.RGBA_F64,
	repeat_count: int,
	seam: ^Clip_Seam_Cache = nil,
) {
	if surf_window_empty(draw_win) || (clip != nil && clip.kind == .Empty) {
		return
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 {
		return
	}
	dw := draw_win.x1 - draw_win.x0
	use_clip := clip != nil && clip.kind != .Unclipped

	sr := u32(clamp(int(gfx.clamp01(src_rgba.r) * 255.0 + 0.5), 0, 255))
	sg := u32(clamp(int(gfx.clamp01(src_rgba.g) * 255.0 + 0.5), 0, 255))
	sb := u32(clamp(int(gfx.clamp01(src_rgba.b) * 255.0 + 0.5), 0, 255))
	solid_px := transmute(u32)[4]u8{u8(sr), u8(sg), u8(sb), 255}
	obj_a32 := f32(obj_alpha)
	opaque_src := obj_a32 >= 0.999999 && repeat_count <= 1

	match_seam := false
	record_seam := false
	rec_edge_x := 0.0
	rec_px := -1
	if seam != nil {
		if opaque_src && use_clip && clip.has_exact_rect && draw_win.y1 <= DEFAULT_BAND_HEIGHT {
			r := clip.exact_rect
			if seam.valid &&
			   (abs(r.x0 - seam.edge_x) <= 1e-3 || abs(r.x1 - seam.edge_x) <= 1e-3) &&
			   seam.px >= draw_win.x0 && seam.px < draw_win.x1 {
				match_seam = true
			} else {
				f1 := r.x1 - math.floor(r.x1)
				f0 := r.x0 - math.floor(r.x0)
				if f1 > 1e-4 && f1 < 1.0 - 1e-4 {
					px := int(math.floor(r.x1))
					if px >= draw_win.x0 && px < draw_win.x1 {
						record_seam = true
						rec_edge_x = r.x1
						rec_px = px
					}
				} else if f0 > 1e-4 && f0 < 1.0 - 1e-4 {
					px := int(math.floor(r.x0))
					if px >= draw_win.x0 && px < draw_win.x1 {
						record_seam = true
						rec_edge_x = r.x0
						rec_px = px
					}
				}
			}
		}
		if !match_seam {
			seam.valid = false
		}
	}

	if record_seam {
		seam.edge_x = rec_edge_x
		seam.px = rec_px
		seam.y0 = draw_win.y0
		seam.y1 = draw_win.y1
		seam.fg = {f32(sr), f32(sg), f32(sb)}
		for row in draw_win.y0..<draw_win.y1 {
			off := (band_y0_i + row) * fb.stride + rec_px * 4
			seam.bg[row] = {fb.pixels[off], fb.pixels[off + 1], fb.pixels[off + 2], fb.pixels[off + 3]}
		}
	}

	for row in draw_win.y0..<draw_win.y1 {
		lrow := row - draw_win.y0
		row_cov := cov_win[lrow * dw : (lrow + 1) * dw]
		if use_clip {
			band_clip_mask_row_window(clip, row, draw_win.x0, draw_win.x1, row_cov)
		}

		dst_off := (band_y0_i + row) * fb.stride + draw_win.x0 * 4
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + dw * 4]))

		if opaque_src {
			i := 0
			#no_bounds_check for i + 4 <= dw {
				if i + 8 <= dw {
					z0 := (^u64)(&row_cov[i])^ | (^u64)(&row_cov[i + 2])^
					z1 := (^u64)(&row_cov[i + 4])^ | (^u64)(&row_cov[i + 6])^
					if (z0 | z1) == 0 {
						i += 8
						continue
					}
				}
				if ((^u64)(&row_cov[i])^ | (^u64)(&row_cov[i + 2])^) == 0 {
					i += 4
					continue
				}
				c0 := row_cov[i]
				c1 := row_cov[i + 1]
				c2 := row_cov[i + 2]
				c3 := row_cov[i + 3]
				if c0 >= 0.999999 && c1 >= 0.999999 && c2 >= 0.999999 && c3 >= 0.999999 {
					dst_u32[i]     = solid_px
					dst_u32[i + 1] = solid_px
					dst_u32[i + 2] = solid_px
					dst_u32[i + 3] = solid_px
					i += 4
					continue
				}
				for k in 0..<4 {
					c := row_cov[i + k]
					if c <= 0.0 {
						continue
					}
					if c >= 0.999999 {
						dst_u32[i + k] = solid_px
					} else {
						ia := u32(c * 255.0 + 0.5)
						if ia >= 255 {
							dst_u32[i + k] = solid_px
						} else if ia > 0 {
							dst_u32[i + k] = blend_rgba8_over_opaque(dst_u32[i + k], sr, sg, sb, ia)
						}
					}
				}
				i += 4
			}
			for i < dw {
				c := row_cov[i]
				if c > 0.0 {
					if c >= 0.999999 {
						dst_u32[i] = solid_px
					} else {
						ia := u32(c * 255.0 + 0.5)
						if ia >= 255 {
							dst_u32[i] = solid_px
						} else if ia > 0 {
							dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
						}
					}
				}
				i += 1
			}
		} else if repeat_count <= 1 {
			for i in 0..<dw {
				c := row_cov[i]
				if c <= 0.0 {
					continue
				}
				ia := u32(c * obj_a32 * 255.0 + 0.5)
				if ia >= 255 {
					dst_u32[i] = solid_px
				} else if ia > 0 {
					dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
				}
			}
		} else {
			for i in 0..<dw {
				c := row_cov[i]
				if c <= 0.0 {
					continue
				}
				p := f64(c) * obj_alpha
				ae := 1.0 - pow_f64_int(max(1.0 - p, 0.0), repeat_count)
				ia := u32(ae * 255.0 + 0.5)
				if ia >= 255 {
					dst_u32[i] = solid_px
				} else if ia > 0 {
					dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
				}
			}
		}

		if record_seam {
			seam.cov1[row] = row_cov[rec_px - draw_win.x0]
		} else if match_seam && row >= seam.y0 && row < seam.y1 {
			c1 := seam.cov1[row]
			c2 := row_cov[seam.px - draw_win.x0]
			if c1 > 0.0 && c2 > 0.0 {
				c_tot := min(f32(1.0), c1 + c2)
				rem := max(f32(0.0), 1.0 - c_tot)
				bg := seam.bg[row]
				or := clamp(int(c1 * seam.fg[0] + c2 * f32(sr) + rem * f32(bg[0]) + 0.5), 0, 255)
				og := clamp(int(c1 * seam.fg[1] + c2 * f32(sg) + rem * f32(bg[1]) + 0.5), 0, 255)
				ob := clamp(int(c1 * seam.fg[2] + c2 * f32(sb) + rem * f32(bg[2]) + 0.5), 0, 255)
				dst_u32[seam.px - draw_win.x0] = transmute(u32)[4]u8{u8(or), u8(og), u8(ob), 255}
			}
		}
	}
	if record_seam {
		seam.valid = true
	} else if match_seam {
		seam.valid = false
	}
}

// composite_image_rgba8 composites a direct-image Shading_Desc directly onto an RGBA8 framebuffer
// without per-pixel shading callbacks, f64 Band_Surface, isolated groups, or SMasks.
@(private)
composite_image_rgba8 :: proc(
	fb: ^Framebuffer,
	band_y0_i: int,
	sh: ^Shading_Desc,
	eff_ctm: gfx.Matrix_2D,
	draw_win: Surf_Window,
	clip: ^Band_Clip_State,
	alpha: f64,
	cov_buf: []f32,
	has_cov_buf: bool,
) {
	if sh == nil || sh.img_w <= 0 || sh.img_h <= 0 || alpha <= 0.0 {
		return
	}
	inv_ctm, ok_inv := gfx.matrix_invert(eff_ctm)
	if !ok_inv {
		return
	}
	dw := draw_win.x1 - draw_win.x0
	if dw <= 0 || draw_win.y1 <= draw_win.y0 {
		return
	}
	use_clip := clip != nil && clip.kind == .Masked
	opaque_alpha := alpha >= 0.999999

	// Ultra-fast 1:1 axis-aligned RGBA8 sprite blit (e.g. cached shared Form XObjects like pergamino /Al3)
	is_axis := abs(inv_ctm.b) < 1e-9 && abs(inv_ctm.c) < 1e-9
	if is_axis && !use_clip && !has_cov_buf && len(sh.img_rgba_u8) >= sh.img_w * sh.img_h * 4 {
		iw := sh.img_w
		ih := sh.img_h
		du := inv_ctm.a * f64(iw)
		dv := -inv_ctm.d * f64(ih)
		if abs(du - 1.0) < 1e-3 && abs(dv - 1.0) < 1e-3 && opaque_alpha {
			// Exact 1:1 forward pixel-aligned copy/blend!
			u_start := (inv_ctm.a * (f64(draw_win.x0) + 0.5) + inv_ctm.e) * f64(iw)
			ix0 := int(math.floor(u_start))
			pxs := sh.img_rgba_u8
			for row in draw_win.y0..<draw_win.y1 {
				y_dev := f64(band_y0_i + row) + 0.5
				v_f := (1.0 - (inv_ctm.d * y_dev + inv_ctm.f)) * f64(ih)
				iy := int(math.floor(v_f))
				if iy < 0 || iy >= ih {
					continue
				}
				dst_off := (band_y0_i + row) * fb.stride + draw_win.x0 * 4
				dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + dw * 4]))
				src_row_base := iy * iw
				#no_bounds_check for i in 0..<dw {
					ix := ix0 + i
					if ix < 0 || ix >= iw {
						continue
					}
					soff := (src_row_base + ix) * 4
					a := u32(pxs[soff + 3])
					if a == 0 {
						continue
					}
					if a == 255 {
						dst_u32[i] = (^u32)(&pxs[soff])^
					} else {
						dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], u32(pxs[soff]), u32(pxs[soff + 1]), u32(pxs[soff + 2]), a)
					}
				}
			}
			return
		}
	}

	// General direct RGBA8 image rasterization (supports arbitrary CTM, scaling, interpolation, clip, shape cov)
	for row in draw_win.y0..<draw_win.y1 {
		lrow := row - draw_win.y0
		row_cov: []f32
		if has_cov_buf {
			row_cov = cov_buf[lrow * dw : (lrow + 1) * dw]
			if use_clip {
				band_clip_mask_row_window(clip, row, draw_win.x0, draw_win.x1, row_cov)
			}
		} else if use_clip {
			row_cov = cov_buf[lrow * dw : (lrow + 1) * dw]
			for i in 0..<dw { row_cov[i] = 1.0 }
			band_clip_mask_row_window(clip, row, draw_win.x0, draw_win.x1, row_cov)
		}

		y_dev := f64(band_y0_i + row) + 0.5
		dst_off := (band_y0_i + row) * fb.stride + draw_win.x0 * 4
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + dw * 4]))

		u := inv_ctm.a * (f64(draw_win.x0) + 0.5) + inv_ctm.c * y_dev + inv_ctm.e
		v := inv_ctm.b * (f64(draw_win.x0) + 0.5) + inv_ctm.d * y_dev + inv_ctm.f
		du_dx := inv_ctm.a
		dv_dx := inv_ctm.b

		#no_bounds_check for i in 0..<dw {
			c := row_cov[i] if (has_cov_buf || use_clip) else f32(1.0)
			if c > 0.0 && u >= -1e-6 && u <= 1.0 + 1e-6 && v >= -1e-6 && v <= 1.0 + 1e-6 {
				col := sample_direct_image_rgba(sh, u, v)
				eff_a := col.a * f64(c)
				if !opaque_alpha {
					eff_a *= alpha
				}
				ia := u32(clamp(int(eff_a * 255.0 + 0.5), 0, 255))
				if ia >= 255 {
					dst_u32[i] = pack_opaque_rgba8(col.r, col.g, col.b)
				} else if ia > 0 {
					sr := u32(clamp(int(gfx.clamp01(col.r) * 255.0 + 0.5), 0, 255))
					sg := u32(clamp(int(gfx.clamp01(col.g) * 255.0 + 0.5), 0, 255))
					sb := u32(clamp(int(gfx.clamp01(col.b) * 255.0 + 0.5), 0, 255))
					dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
				}
			}
			u += du_dx
			v += dv_dx
		}
	}
}

@(private)
exec_single_draw_cmd_rgba8 :: proc(
	fb: ^Framebuffer,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	cmd_idx: int,
	cur_clip: ^Band_Clip_State,
	band_y0_i, band_w, band_h: int,
	scratch: ^Scanline_Scratch,
	edges: ^[dynamic]Band_Edge,
	cov_buf: []f32,
	dot_cov_buf: ^[]f32,
	dot_cov_zeroed: ^bool,
	arena: ^virtual.Arena,
	repeat_count: int = 1,
	seam: ^Clip_Seam_Cache = nil,
	giant_cache: ^Giant_Path_Edge_Cache = nil,
	glyph_plan: ^Page_Glyph_Plan = nil,
) {
	if cur_clip.kind == .Empty {
		return
	}
	kind   := hot.kinds[cmd_idx]
	dev_bb := hot.bboxes[cmd_idx]
	flags  := hot.flags[cmd_idx]
	band_y0 := f64(band_y0_i)
	band_y1 := f64(band_y0_i + band_h)

	if !hot_flag_has(flags, .Is_Unbounded) {
		if gfx.rect_is_empty(dev_bb) || dev_bb.y1 <= band_y0 || dev_bb.y0 >= band_y1 {
			return
		}
		if kind == .Stroke_Path && (dev_bb.x0 >= f64(band_w) || dev_bb.x1 <= 0.0) {
			return
		}
	}

	draw := &cold.draws[hot.payload_ids[cmd_idx]]
	if draw.color.a <= 0.0 {
		return
	}
	eff_ctm := cold.ctms[hot.ctm_ids[cmd_idx]]
	root_win := Surf_Window{0, 0, band_w, band_h}
	draw_win := clip_intersect_surf_window(root_win, cur_clip)
	draw_win = surf_window_intersect(draw_win, Surf_Window{
		x0 = int(math.floor(dev_bb.x0)),
		y0 = int(math.floor(dev_bb.y0)) - band_y0_i,
		x1 = int(math.ceil(dev_bb.x1)),
		y1 = int(math.ceil(dev_bb.y1)) - band_y0_i,
	})
	if surf_window_empty(draw_win) {
		return
	}

	#partial switch kind {
	case .Fill_Path:
		if hot_flag_has(flags, .Is_Rect) {
			if seam != nil { seam.valid = false }
			composite_rect_rgba8(fb, band_y0_i, dev_bb.x0, dev_bb.y0 - band_y0, dev_bb.x1, dev_bb.y1 - band_y0, draw_win, cur_clip, draw.color, repeat_count)
			return
		}
		if glyph_plan != nil && cmd_idx < len(glyph_plan.cmd_slot) {
			if gslot := glyph_plan.cmd_slot[cmd_idx]; gslot >= 0 {
				if composite_glyph_mask_rgba8(fb, band_y0_i, glyph_plan.masks[gslot], int(math.floor(eff_ctm.e)), int(math.floor(eff_ctm.f)), draw_win, cur_clip, draw.color, repeat_count) {
					if seam != nil { seam.valid = false }
					return
				}
			}
		}
		if gp_edges, ok_gp := lookup_giant_path_edges(giant_cache, cmd_idx); ok_gp {
			if len(gp_edges) == 0 {
				return
			}
			rasterize_compact_page_edges_window(gp_edges, draw.rule, band_y0_i, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf)
		} else {
			clear(edges)
			flatness := draw.flatness if draw.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(edges, draw.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
			if len(edges^) == 0 {
				return
			}
			rasterize_band_edges_window(edges^[:], draw.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
		}
		composite_cov_window_rgba8(fb, band_y0_i, cov_buf, draw_win, cur_clip, draw.color, repeat_count, seam)

	case .Stroke_Path:
		clear(edges)
		if draw.stroke_style.line_cap == .Round && len(dot_cov_buf^) == 0 {
			dot_cov_buf^ = make([]f32, band_w * band_h, virtual.arena_allocator(arena))
		}
		flatness := draw.flatness if draw.flatness > 0.0 else 1.0
		cov_scale, has_dots := flatten_stroke_with_dot_cov(
			edges,
			dot_cov_buf^,
			dot_cov_zeroed,
			draw.path,
			draw.stroke_style,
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
		dev_width := draw.stroke_style.line_width * gfx.matrix_max_scale(eff_ctm)
		if len(edges^) > 0 {
			rasterize_band_edges_window(edges^[:], .Non_Zero, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, cov_scale, micro_hairline = (dev_width > 0.0 && dev_width < 0.05))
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
				clear_dot_cov_after_draw(dot_cov_buf^, dot_cov_zeroed, dev_bb, band_y0_i, band_w, band_h)
			}
			composite_cov_window_rgba8(fb, band_y0_i, cov_buf, draw_win, cur_clip, draw.color, repeat_count)
		} else {
			scale_f := f32(gfx.clamp01(cov_scale))
			for row in draw_win.y0..<draw_win.y1 {
				d_off := (row - draw_win.y0) * dw
				b_off := row * band_w + draw_win.x0
				for x in 0..<dw {
					cov_buf[d_off + x] = dot_cov_buf^[b_off + x] * scale_f
				}
			}
			clear_dot_cov_after_draw(dot_cov_buf^, dot_cov_zeroed, dev_bb, band_y0_i, band_w, band_h)
			composite_cov_window_rgba8(fb, band_y0_i, cov_buf, draw_win, cur_clip, draw.color, repeat_count)
		}

	case .Fill_Shading:
		if draw.shading == nil || draw.shading.img_w <= 0 || draw.shading.img_h <= 0 {
			return
		}
		if seam != nil { seam.valid = false }
		sh_ctm := draw.pattern_base_ctm if hot_flag_has(flags, .Has_Pattern_Base_Ctm) else eff_ctm
		if hot_flag_has(flags, .Is_Rect) {
			aligned := abs(dev_bb.x0 - math.round(dev_bb.x0)) < 1e-4 &&
			           abs(dev_bb.y0 - math.round(dev_bb.y0)) < 1e-4 &&
			           abs(dev_bb.x1 - math.round(dev_bb.x1)) < 1e-4 &&
			           abs(dev_bb.y1 - math.round(dev_bb.y1)) < 1e-4
			if aligned {
				composite_image_rgba8(fb, band_y0_i, draw.shading, sh_ctm, draw_win, cur_clip, draw.color.a, cov_buf, false)
			} else {
				dw := draw_win.x1 - draw_win.x0
				ry0 := dev_bb.y0 - band_y0
				ry1 := dev_bb.y1 - band_y0
				for row in draw_win.y0..<draw_win.y1 {
					yc := gfx.clamp01(min(ry1, f64(row + 1)) - max(ry0, f64(row)))
					r_off := (row - draw_win.y0) * dw
					if yc <= 0.0 {
						mem.zero_slice(cov_buf[r_off : r_off + dw])
						continue
					}
					for px in draw_win.x0..<draw_win.x1 {
						xc := gfx.clamp01(min(dev_bb.x1, f64(px + 1)) - max(dev_bb.x0, f64(px)))
						cov_buf[r_off + (px - draw_win.x0)] = f32(xc * yc)
					}
				}
				composite_image_rgba8(fb, band_y0_i, draw.shading, sh_ctm, draw_win, cur_clip, draw.color.a, cov_buf, true)
			}
		} else {
			clear(edges)
			flatness := draw.flatness if draw.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(edges, draw.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
			if len(edges^) == 0 {
				return
			}
			rasterize_band_edges_window(edges^[:], draw.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
			composite_image_rgba8(fb, band_y0_i, draw.shading, sh_ctm, draw_win, cur_clip, draw.color.a, cov_buf, true)
		}
	}
}

@(private)
render_single_band_rgba8 :: proc(
	fb: ^Framebuffer,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	clear_color: gfx.RGBA_F64,
	band_y0_i, band_h: int,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
	plan: ^Shortcut_Plan = nil,
	giant_cache: ^Giant_Path_Edge_Cache = nil,
	glyph_plan: ^Page_Glyph_Plan = nil,
) {
	band_w := fb.width
	paper_packed := pack_opaque_rgba8(clear_color.r, clear_color.g, clear_color.b)
	paper_v4 := #simd[4]u32{paper_packed, paper_packed, paper_packed, paper_packed}
	for row in 0..<band_h {
		dst_off := (band_y0_i + row) * fb.stride
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + band_w * 4]))
		x := 0
		#no_bounds_check for x + 4 <= band_w {
			(^#simd[4]u32)(&dst_u32[x])^ = paper_v4
			x += 4
		}
		#no_bounds_check for x < band_w {
			dst_u32[x] = paper_packed
			x += 1
		}
	}

	if hot == nil || cold == nil || hot.count <= 0 {
		return
	}

	// Quick band-overlap check before touching arenas/scratch buffers
	has_any_in_band := false
	by0 := f64(band_y0_i)
	by1 := f64(band_y0_i + band_h)
	kinds := hot.kinds
	flags := hot.flags
	bboxes := hot.bboxes
	for ci in 0..<hot.count {
		k := kinds[ci]
		if k != .Fill_Path && k != .Stroke_Path && k != .Fill_Shading {
			continue
		}
		if hot_flag_has(flags[ci], .Is_Unbounded) {
			has_any_in_band = true
			break
		}
		bb := bboxes[ci]
		if bb.y1 > by0 && bb.y0 < by1 && bb.x1 > 0.0 && bb.x0 < f64(band_w) {
			has_any_in_band = true
			break
		}
	}
	if !has_any_in_band {
		return
	}

	virtual.arena_free_all(arena)
	virtual.arena_free_all(scratch_arena)
	alloc := virtual.arena_allocator(arena)
	scratch_alloc := virtual.arena_allocator(scratch_arena)

	prev_temp := context.temp_allocator
	context.temp_allocator = scratch_alloc
	defer context.temp_allocator = prev_temp

	cur_clip: Band_Clip_State
	band_clip_init(&cur_clip, band_w, band_h, alloc)

	scratch: Scanline_Scratch
	scanline_scratch_init(&scratch, band_w, alloc)

	edges := make([dynamic]Band_Edge, 0, 256, alloc)
	cov_bytes, _ := mem.alloc_bytes_non_zeroed(band_w * band_h * size_of(f32), align_of(f32), alloc)
	cov_buf := ([^]f32)(raw_data(cov_bytes))[:band_w * band_h] if len(cov_bytes) > 0 else nil
	run_cmds := make([dynamic]int, 0, 64, alloc)
	dot_cov_buf: []f32
	dot_cov_zeroed := false
	seam: Clip_Seam_Cache

	use_plan := plan != nil && len(plan.run_by_cmd) == hot.count
	root_win := Surf_Window{0, 0, band_w, band_h}
	pids := hot.payload_ids
	cids := hot.ctm_ids

	cmd_idx := 0
	for cmd_idx < hot.count {
		if use_plan && plan.run_by_cmd[cmd_idx] >= 0 {
			run_idx := int(plan.run_by_cmd[cmd_idx])
			active_win := clip_intersect_surf_window(root_win, &cur_clip)
			run_tmp := virtual.arena_temp_begin(scratch_arena)
			shortcut_query_draw_run_soa(plan, hot, run_idx, active_win, band_y0_i, band_w, band_h, &cur_clip, true, &run_cmds)
			virtual.arena_temp_end(run_tmp)

			ri := 0
			for ri < len(run_cmds) {
				k := run_cmds[ri]
				rep := 1
				for ri + rep < len(run_cmds) && same_draw_cmd_for_repeat(hot, cold, k, run_cmds[ri + rep]) {
					rep += 1
				}
				draw_tmp := virtual.arena_temp_begin(scratch_arena)
				exec_single_draw_cmd_rgba8(fb, hot, cold, k, &cur_clip, band_y0_i, band_w, band_h, &scratch, &edges, cov_buf, &dot_cov_buf, &dot_cov_zeroed, arena, rep, &seam, giant_cache, glyph_plan)
				virtual.arena_temp_end(draw_tmp)
				ri += rep
			}
			cmd_idx = int(plan.runs[run_idx].end_cmd)
			continue
		}

		cmd_tmp := virtual.arena_temp_begin(scratch_arena)
		kind := kinds[cmd_idx]
		#partial switch kind {
		case .Save_State:
			band_clip_save(&cur_clip)
		case .Restore_State:
			band_clip_restore(&cur_clip)
		case .Clip_Path:
			if cur_clip.kind != .Empty {
				if hot_flag_has(flags[cmd_idx], .Is_Rect) {
					r := bboxes[cmd_idx]
					band_clip_apply_rect(&cur_clip, r.x0, r.y0 - by0, r.x1, r.y1 - by0)
				} else {
					draw := &cold.draws[pids[cmd_idx]]
					eff_ctm := cold.ctms[cids[cmd_idx]]
					clear(&edges)
					flatness := draw.flatness if draw.flatness > 0.0 else 1.0
					flatten_path_to_band_edges(&edges, draw.path, eff_ctm, 0.0, by0, band_w, band_h, flatness)
					band_clip_apply_edges(&cur_clip, edges[:], draw.rule)
				}
			}
		case .Fill_Path, .Stroke_Path, .Fill_Shading:
			exec_single_draw_cmd_rgba8(fb, hot, cold, cmd_idx, &cur_clip, band_y0_i, band_w, band_h, &scratch, &edges, cov_buf, &dot_cov_buf, &dot_cov_zeroed, arena, 1, &seam, giant_cache, glyph_plan)
		}
		virtual.arena_temp_end(cmd_tmp)
		cmd_idx += 1
	}
}

@(private)
Band_Job_Shared :: struct {
	fb:            ^Framebuffer,
	hot:           ^Hot_Cmd_SoA,
	cold:          ^Cold_Cmd_Payloads,
	plan:          ^Shortcut_Plan,
	lattice_cache: ^Lattice_Band_Cache,
	giant_cache:   ^Giant_Path_Edge_Cache,
	glyph_plan:    ^Page_Glyph_Plan,
	clear_color:   gfx.RGBA_F64,
	preserve_fb:   bool,
	direct_rgba8:  bool,
	band_height:   int,
	total_bands:   int,
	next_band:     int, // atomic cursor
	pat_cache:     ^Pattern_Measure_Cache,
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
	wg:         ^sync.Wait_Group,
}

@(private)
Persistent_Band_Pool :: struct {
	mu:      sync.Mutex,
	inited:  bool,
	failed:  bool,
	pool:    thread.Pool,
	workers: []Persistent_Worker_Arena,
}

@(private)
g_band_pool: Persistent_Band_Pool

@(private)
ensure_persistent_pool :: proc() -> bool {
	if sync.atomic_load_explicit(&g_band_pool.inited, .Acquire) {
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
		if a_err := virtual.arena_init_growing(&workers[i].arena, 256 * mem.Kilobyte); a_err != nil {
			for j in 0..<inited_w {
				virtual.arena_destroy(&workers[j].arena)
				virtual.arena_destroy(&workers[j].scratch_arena)
			}
			delete(workers, runtime.heap_allocator())
			g_band_pool.failed = true
			return false
		}
		workers[i].arena.flags += {.Single_Thread}
		if s_err := virtual.arena_init_growing(&workers[i].scratch_arena, 128 * mem.Kilobyte); s_err != nil {
			virtual.arena_destroy(&workers[i].arena)
			for j in 0..<inited_w {
				virtual.arena_destroy(&workers[j].arena)
				virtual.arena_destroy(&workers[j].scratch_arena)
			}
			delete(workers, runtime.heap_allocator())
			g_band_pool.failed = true
			return false
		}
		workers[i].scratch_arena.flags += {.Single_Thread}
		inited_w += 1
	}
	g_band_pool.workers = workers
	thread.pool_init(&g_band_pool.pool, runtime.heap_allocator(), max_workers)
	thread.pool_start(&g_band_pool.pool)
	sync.atomic_store_explicit(&g_band_pool.inited, true, .Release)
	return true
}

@(fini)
destroy_persistent_band_pool :: proc "contextless" () {
	context = runtime.default_context()
	if !sync.atomic_load_explicit(&g_band_pool.inited, .Acquire) {
		return
	}
	thread.pool_finish(&g_band_pool.pool)
	thread.pool_destroy(&g_band_pool.pool)
	for &w in g_band_pool.workers {
		virtual.arena_destroy(&w.arena)
		virtual.arena_destroy(&w.scratch_arena)
	}
	delete(g_band_pool.workers, runtime.heap_allocator())
	sync.atomic_store_explicit(&g_band_pool.inited, false, .Release)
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
			if shared.direct_rgba8 {
				render_single_band_rgba8(shared.fb, shared.hot, shared.cold, shared.clear_color, y0, bh, &arg.arena, &arg.scratch_arena, shared.plan, shared.giant_cache, shared.glyph_plan)
			} else {
				render_single_band_soa(shared.fb, shared.hot, shared.cold, shared.clear_color, shared.preserve_fb, y0, bh, shared.pat_cache, &arg.arena, &arg.scratch_arena, shared.plan, shared.lattice_cache, shared.giant_cache, shared.glyph_plan)
			}
		}
	}
}

@(private)
persistent_band_worker_proc :: proc(task: thread.Task) {
	arg := (^Persistent_Task_Arg)(task.data)
	defer if arg.wg != nil {
		sync.wait_group_done(arg.wg)
	}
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
			if shared.direct_rgba8 {
				render_single_band_rgba8(shared.fb, shared.hot, shared.cold, shared.clear_color, y0, bh, &w.arena, &w.scratch_arena, shared.plan, shared.giant_cache, shared.glyph_plan)
			} else {
				render_single_band_soa(shared.fb, shared.hot, shared.cold, shared.clear_color, shared.preserve_fb, y0, bh, shared.pat_cache, &w.arena, &w.scratch_arena, shared.plan, shared.lattice_cache, shared.giant_cache, shared.glyph_plan)
			}
		}
	}
}

// render_soa_parallel rasterizes pre-split Hot_Cmd_SoA + Cold_Cmd_Payloads across horizontal bands
// in parallel, scanning only compact hot arrays during BVH/occluder culling and band dispatch.
render_soa_parallel :: proc(
	fb: ^Framebuffer,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	cfg := Band_Config{},
) -> (stats: Render_Stats, err: Render_Error) {
	if fb == nil || fb.width <= 0 || fb.height <= 0 || fb.stride < fb.width * 4 {
		return stats, .Invalid_Target
	}
	if len(fb.pixels) < fb.stride * fb.height {
		return stats, .Invalid_Target
	}
	if hot == nil || cold == nil {
		return stats, .Invalid_Target
	}
	if hot.count > 0 && (len(hot.kinds) < hot.count || len(hot.bboxes) < hot.count || len(hot.flags) < hot.count || len(hot.ctm_ids) < hot.count || len(hot.payload_ids) < hot.count) {
		return stats, .Invalid_Target
	}

	band_h := cfg.band_height if cfg.band_height > 0 else DEFAULT_BAND_HEIGHT
	band_h = clamp(band_h, 1, fb.height)
	total_bands := (fb.height + band_h - 1) / band_h

	n_threads := cfg.thread_count
	if n_threads <= 0 {
		n_threads = clamp(os.get_processor_core_count(), 1, 16)
	}
	giant_cache := build_giant_path_cache_for_soa(hot, cold, fb.width, fb.height)
	defer destroy_giant_path_cache(&giant_cache)
	giant_ptr: ^Giant_Path_Edge_Cache = &giant_cache if len(giant_cache.entries) > 0 else nil

	// Cap concurrency on extreme uncached single-path edge counts to bound per-worker peak RSS.
	if cfg.thread_count <= 0 && n_threads > 2 {
		max_uncached_verbs := 0
		for i in 0..<hot.count {
			if hot.kinds[i] == .Fill_Path || hot.kinds[i] == .Stroke_Path || hot.kinds[i] == .Clip_Path {
				if _, ok_gp := lookup_giant_path_edges(giant_ptr, i); ok_gp {
					continue
				}
				nv := len(cold.draws[hot.payload_ids[i]].path.verbs)
				if nv > max_uncached_verbs {
					max_uncached_verbs = nv
				}
			}
		}
		if max_uncached_verbs >= 2_000_000 {
			n_threads = min(n_threads, 2)
		} else if max_uncached_verbs >= 100_000 {
			n_threads = min(n_threads, 4)
		} else if giant_ptr != nil {
			n_threads = min(n_threads, 8)
		}
	}
	n_threads = min(n_threads, total_bands)

	pat_cache: Pattern_Measure_Cache
	pattern_cache_init(&pat_cache)
	defer pattern_cache_destroy(&pat_cache)

	// Build Shortcut_Plan scanning only hot.kinds/bboxes/flags
	plan_buf: Shortcut_Plan
	plan_ptr: ^Shortcut_Plan = nil
	if hot.count >= SHORTCUT_MIN_PLAN_CMDS {
		plan_buf = shortcut_plan_build_soa(hot)
		plan_ptr = &plan_buf
	}
	defer if plan_ptr != nil {
		shortcut_plan_destroy(&plan_buf)
	}

	lattice_cache := build_lattice_cache_for_soa(hot, cold)
	defer destroy_lattice_cache(&lattice_cache)
	lattice_ptr: ^Lattice_Band_Cache = &lattice_cache if len(lattice_cache.indices) > 0 else nil

	glyph_plan := build_page_glyph_plan(hot, cold, n_threads)
	defer destroy_page_glyph_plan(&glyph_plan)
	glyph_ptr: ^Page_Glyph_Plan = &glyph_plan if len(glyph_plan.cmd_slot) > 0 else nil

	direct_rgba8 := can_use_direct_rgba8(fb, hot, cold, cfg)

	// Avoid spawning/waking the persistent thread pool for truly trivial pages
	// (empty pages, or a handful of simple axis-aligned fills / tiny thumbnails)
	// while preserving full parallelism for curve-heavy pages like pergamino.
	if cfg.thread_count <= 0 && n_threads > 1 && hot.count <= 16 && lattice_ptr == nil && giant_ptr == nil {
		lightweight := true
		total_verbs := 0
		all_simple_rects := direct_rgba8
		for i in 0..<hot.count {
			k := hot.kinds[i]
			#partial switch k {
			case .Fill_Shading, .Fill_Pattern, .Begin_Group, .Begin_SMask:
				lightweight = false
			case .Fill_Path, .Stroke_Path, .Clip_Path:
				nv := len(cold.draws[hot.payload_ids[i]].path.verbs)
				total_verbs += nv
				if k != .Fill_Path || !hot_flag_has(hot.flags[i], .Is_Rect) {
					all_simple_rects = false
				}
			}
			if !lightweight || total_verbs > 64 {
				lightweight = false
				break
			}
		}
		if lightweight && (hot.count == 0 || all_simple_rects || fb.width * fb.height <= 262_144) {
			n_threads = 1
		}
	}

	if n_threads <= 1 {
		if sync.atomic_load_explicit(&g_band_pool.inited, .Acquire) && sync.mutex_try_lock(&g_band_pool.mu) {
			if g_band_pool.inited {
				w0 := &g_band_pool.workers[0]
				for b in 0..<total_bands {
					y0 := b * band_h
					bh := min(band_h, fb.height - y0)
					if direct_rgba8 {
						render_single_band_rgba8(fb, hot, cold, cfg.clear_color, y0, bh, &w0.arena, &w0.scratch_arena, plan_ptr, giant_ptr, glyph_ptr)
					} else {
						render_single_band_soa(fb, hot, cold, cfg.clear_color, cfg.preserve_fb, y0, bh, &pat_cache, &w0.arena, &w0.scratch_arena, plan_ptr, lattice_ptr, giant_ptr, glyph_ptr)
					}
				}
				virtual.arena_free_all(&w0.arena)
				virtual.arena_trim(&w0.arena, 256 * mem.Kilobyte)
				virtual.arena_free_all(&w0.scratch_arena)
				virtual.arena_trim(&w0.scratch_arena, 128 * mem.Kilobyte)
				sync.mutex_unlock(&g_band_pool.mu)
				return Render_Stats{bands_rendered = total_bands, threads_used = 1}, .None
			}
			sync.mutex_unlock(&g_band_pool.mu)
		}

		arena: virtual.Arena
		scratch_arena: virtual.Arena
		if a_err := virtual.arena_init_growing(&arena, 256 * mem.Kilobyte); a_err != nil {
			return stats, .Alloc_Failed
		}
		arena.flags += {.Single_Thread}
		defer virtual.arena_destroy(&arena)
		if s_err := virtual.arena_init_growing(&scratch_arena, 128 * mem.Kilobyte); s_err != nil {
			return stats, .Alloc_Failed
		}
		scratch_arena.flags += {.Single_Thread}
		defer virtual.arena_destroy(&scratch_arena)

		for b in 0..<total_bands {
			y0 := b * band_h
			bh := min(band_h, fb.height - y0)
			if direct_rgba8 {
				render_single_band_rgba8(fb, hot, cold, cfg.clear_color, y0, bh, &arena, &scratch_arena, plan_ptr, giant_ptr, glyph_ptr)
			} else {
				render_single_band_soa(fb, hot, cold, cfg.clear_color, cfg.preserve_fb, y0, bh, &pat_cache, &arena, &scratch_arena, plan_ptr, lattice_ptr, giant_ptr, glyph_ptr)
			}
		}
		return Render_Stats{bands_rendered = total_bands, threads_used = 1}, .None
	}

	shared := Band_Job_Shared{
		fb            = fb,
		hot           = hot,
		cold          = cold,
		plan          = plan_ptr,
		lattice_cache = lattice_ptr,
		giant_cache   = giant_ptr,
		glyph_plan    = glyph_ptr,
		clear_color   = cfg.clear_color,
		preserve_fb   = cfg.preserve_fb,
		direct_rgba8  = direct_rgba8,
		band_height   = band_h,
		total_bands   = total_bands,
		next_band     = 0,
		pat_cache     = &pat_cache,
	}

	if sync.mutex_try_lock(&g_band_pool.mu) {
		ok_p := ensure_persistent_pool()
		if ok_p && n_threads <= len(g_band_pool.workers) {
			wg: sync.Wait_Group
			sync.wait_group_add(&wg, n_threads)
			task_args := make([]Persistent_Task_Arg, n_threads, runtime.heap_allocator())
			for i in 0..<n_threads {
				task_args[i] = Persistent_Task_Arg{shared = &shared, worker_idx = i, wg = &wg}
				thread.pool_add_task(&g_band_pool.pool, runtime.heap_allocator(), persistent_band_worker_proc, &task_args[i], i)
			}
			for task in thread.pool_pop_waiting(&g_band_pool.pool) {
				thread.pool_do_work(&g_band_pool.pool, task)
			}
			sync.wait_group_wait(&wg)
			done_cnt := 0
			for done_cnt < n_threads {
				if _, ok_d := thread.pool_pop_done(&g_band_pool.pool); ok_d {
					done_cnt += 1
				} else {
					thread.yield()
				}
			}
			delete(task_args, runtime.heap_allocator())
			for i in 0..<n_threads {
				w := &g_band_pool.workers[i]
				virtual.arena_free_all(&w.arena)
				virtual.arena_trim(&w.arena, 256 * mem.Kilobyte)
				virtual.arena_free_all(&w.scratch_arena)
				virtual.arena_trim(&w.scratch_arena, 128 * mem.Kilobyte)
			}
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
		if a_err := virtual.arena_init_growing(&worker_args[i].arena, 256 * mem.Kilobyte); a_err != nil {
			return stats, .Alloc_Failed
		}
		if s_err := virtual.arena_init_growing(&worker_args[i].scratch_arena, 128 * mem.Kilobyte); s_err != nil {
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

// render_bands_parallel rasterizes cmds across horizontal bands in parallel using
// core:thread and per-worker virtual.Arena, guaranteeing deterministic bit-identical output.
render_bands_parallel :: proc(
	fb: ^Framebuffer,
	cmds: []Render_Cmd,
	cfg := Band_Config{},
) -> (stats: Render_Stats, err: Render_Error) {
	hot, cold := render_cmds_to_soa(cmds, gfx.MATRIX_IDENTITY)
	defer hot_cmd_soa_destroy(&hot)
	defer cold_cmd_payloads_destroy(&cold)
	return render_soa_parallel(fb, &hot, &cold, cfg)
}
