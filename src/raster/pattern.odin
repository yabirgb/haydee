package haydee_raster

import "base:runtime"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:sync"
import gfx "../gfx"

MAX_PATTERN_DEPTH            :: 128
MAX_PATTERN_TILES_PER_AXIS   :: 16384
MAX_PATTERN_TILES_PER_BAND   :: 4096
MAX_PATTERN_CALLS_PER_BAND   :: 16384
MAX_BAND_PATTERN_CACHE_BYTES :: 4 * 1024 * 1024
SUBPIXEL_PATTERN_THRESHOLD   :: 0.25
SUBPIXEL_CELL_SAMPLE_RES     :: 32

Pattern_Paint_Type :: enum u8 {
	Colored   = 1,
	Uncolored = 2,
}

Tiling_Pattern_Desc :: struct {
	id:          u64,
	paint_type:  Pattern_Paint_Type,
	tiling_type: u8, // 1, 2, or 3
	bbox:        gfx.Rect_F64,
	x_step:      f64,
	y_step:      f64,
	pat_matrix:  gfx.Matrix_2D,
	cmds:        []Render_Cmd,
}

Pattern_Cache_Key :: struct {
	pattern_id: u64,
	level:      u32,
}

// Pattern_Measure_Cache caches converged subpixel unit-cell area-weighted RGBA_F64
// keyed by (pattern_id, level), thread-safe across parallel band workers.
Pattern_Measure_Cache :: struct {
	mutex:     sync.Mutex,
	entries:   map[Pattern_Cache_Key]gfx.RGBA_F64,
	allocator: mem.Allocator,
}

pattern_cache_init :: proc(c: ^Pattern_Measure_Cache, allocator := context.allocator) {
	c.allocator = allocator
	c.entries = make(map[Pattern_Cache_Key]gfx.RGBA_F64, 64, allocator)
}

pattern_cache_destroy :: proc(c: ^Pattern_Measure_Cache) {
	if c == nil {
		return
	}
	delete(c.entries)
	c^ = {}
}

pattern_cache_lookup :: proc(c: ^Pattern_Measure_Cache, id: u64, level: u32) -> (rgba: gfx.RGBA_F64, ok: bool) {
	if c == nil {
		return {}, false
	}
	sync.guard(&c.mutex)
	return c.entries[Pattern_Cache_Key{id, level}]
}

pattern_cache_store :: proc(c: ^Pattern_Measure_Cache, id: u64, level: u32, rgba: gfx.RGBA_F64) {
	if c == nil {
		return
	}
	sync.guard(&c.mutex)
	c.entries[Pattern_Cache_Key{id, level}] = rgba
}

Band_Pattern_Key :: struct {
	eff_id:       u64,
	mat_bits:     [6]u64,
	band_y0:      int,
	band_w:       int,
	band_h:       int,
	is_uncolored: bool,
	uncol_bits:   [3]u64,
}

Band_Pattern_Entry :: struct {
	covered_rect: gfx.Rect_F64,
	win:          Surf_Window,
	pixels:       []gfx.RGBA_F32,
	group_alpha:  []f32,
}

// Band_Pattern_Memo memoizes rendered non-subpixel pattern surfaces per band so
// exponential pattern DAGs (e.g. patrones_dobles, 2^40 invocations) evaluate in O(N) time.
Band_Pattern_Memo :: struct {
	entries:    map[Band_Pattern_Key]Band_Pattern_Entry,
	used_bytes: int,
	allocator:  mem.Allocator,
}

band_pattern_memo_init :: proc(m: ^Band_Pattern_Memo, allocator := context.allocator) {
	m^ = Band_Pattern_Memo{
		allocator = allocator,
	}
}

band_pattern_memo_reset :: proc(m: ^Band_Pattern_Memo) {
	if m == nil {
		return
	}
	for _, entry in m.entries {
		delete(entry.pixels, m.allocator)
		delete(entry.group_alpha, m.allocator)
	}
	clear(&m.entries)
	m.used_bytes = 0
}

band_pattern_memo_destroy :: proc(m: ^Band_Pattern_Memo) {
	if m == nil {
		return
	}
	band_pattern_memo_reset(m)
	delete(m.entries)
	m^ = {}
}

@(private)
make_band_pattern_key :: proc "contextless" (
	eff_id: u64,
	pat_to_dev: gfx.Matrix_2D,
	band_y0_i, band_w, band_h: int,
	is_uncolored: bool,
	uncol_rgb: [3]f64,
) -> Band_Pattern_Key {
	k := Band_Pattern_Key{
		eff_id = eff_id,
		mat_bits = {
			transmute(u64)pat_to_dev.a,
			transmute(u64)pat_to_dev.b,
			transmute(u64)pat_to_dev.c,
			transmute(u64)pat_to_dev.d,
			transmute(u64)pat_to_dev.e,
			transmute(u64)pat_to_dev.f,
		},
		band_y0      = band_y0_i,
		band_w       = band_w,
		band_h       = band_h,
		is_uncolored = is_uncolored,
	}
	if is_uncolored {
		k.uncol_bits = {
			transmute(u64)uncol_rgb[0],
			transmute(u64)uncol_rgb[1],
			transmute(u64)uncol_rgb[2],
		}
	}
	return k
}

@(private)
Pattern_Exec_Ctx :: struct {
	cache:             ^Pattern_Measure_Cache,
	band_memo:         ^Band_Pattern_Memo,
	call_count:        ^int,
	visited_ids:       [MAX_PATTERN_DEPTH]u64,
	depth:             int,
	uncolored_rgb:     [3]f64,
	is_uncolored:      bool,
	in_converged_eval: bool,
}

@(private)
pattern_effective_id :: #force_inline proc "contextless" (pat: ^Tiling_Pattern_Desc) -> u64 {
	if pat.id != 0 {
		return pat.id
	}
	return u64(uintptr(pat))
}

@(private)
pattern_is_active_cycle :: proc "contextless" (ctx: ^Pattern_Exec_Ctx, id: u64) -> bool {
	for i in 0..<ctx.depth {
		if ctx.visited_ids[i] == id {
			return true
		}
	}
	return false
}

@(private)
pattern_is_subpixel :: proc "contextless" (pat: ^Tiling_Pattern_Desc, pat_to_dev: gfx.Matrix_2D, in_converged := false) -> bool {
	sx := abs(pat.x_step)
	sy := abs(pat.y_step)
	vx := gfx.matrix_transform_vector(pat_to_dev, gfx.Vec2{sx, 0.0})
	vy := gfx.matrix_transform_vector(pat_to_dev, gfx.Vec2{0.0, sy})
	w_px := math.hypot(vx.x, vx.y)
	h_px := math.hypot(vy.x, vy.y)
	thresh := 4.0 if in_converged else SUBPIXEL_PATTERN_THRESHOLD
	return w_px < thresh && h_px < thresh
}

// pattern_converged_measure evaluates the area-weighted average premultiplied color + alpha
// of one tiling unit cell, caching by (pattern_id, level) for O(1) reuse across nested trees.
pattern_converged_measure :: proc(
	pat: ^Tiling_Pattern_Desc,
	level: u32,
	ctx: ^Pattern_Exec_Ctx,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
) -> gfx.RGBA_F64 {
	if pat == nil || ctx.depth >= MAX_PATTERN_DEPTH {
		return gfx.RGBA_F64{0, 0, 0, 0}
	}
	eff_id := pattern_effective_id(pat)
	if pattern_is_active_cycle(ctx, eff_id) {
		return gfx.RGBA_F64{0, 0, 0, 0}
	}
	if cached, found := pattern_cache_lookup(ctx.cache, eff_id, level); found {
		return cached
	}

	sx := abs(pat.x_step)
	sy := abs(pat.y_step)
	bbox := gfx.rect_normalize(pat.bbox)
	bw_pat := bbox.x1 - bbox.x0
	bh_pat := bbox.y1 - bbox.y0
	if sx <= 1e-300 || sy <= 1e-300 || bw_pat <= 1e-300 || bh_pat <= 1e-300 {
		return gfx.RGBA_F64{0, 0, 0, 0}
	}
	if !gfx.is_finite_f64(bw_pat) || !gfx.is_finite_f64(bh_pat) || bw_pat > 1e15 || bh_pat > 1e15 {
		pattern_cache_store(ctx.cache, eff_id, level, gfx.RGBA_F64{0, 0, 0, 0})
		return gfx.RGBA_F64{0, 0, 0, 0}
	}

	// A single solid rectangle in a non-overlapping colored cell
	// integrates exactly. Keep the recursive evaluator for other cells.
	if len(pat.cmds) == 1 && pat.paint_type == .Colored && bw_pat <= sx && bh_pat <= sy {
		cmd := &pat.cmds[0]
		if cmd.kind == .Fill_Path && cmd.blend_mode == .Normal && !cmd.alpha_is_shape {
			if rect, ok := is_axis_aligned_rect_path(cmd.path, cmd.ctm); ok {
				r := gfx.rect_intersect(rect, bbox)
				col := cmd.color
				col.a = 0
				if !gfx.rect_is_empty(r) {
					col.a = gfx.clamp01(cmd.color.a) * ((r.x1-r.x0)/sx) * ((r.y1-r.y0)/sy)
				}
				pattern_cache_store(ctx.cache, eff_id, level, col)
				return col
			}
		}
	}

	RES :: SUBPIXEL_CELL_SAMPLE_RES
	cell_mark := virtual.arena_temp_begin(arena)
	defer virtual.arena_temp_end(cell_mark)

	alloc := virtual.arena_allocator(arena)
	cell_surf, ok_surf := band_surface_alloc(RES, RES, true, false, 1.0, .Normal, alloc)
	if !ok_surf {
		return gfx.RGBA_F64{0, 0, 0, 0}
	}
	band_surface_clear_rgba(&cell_surf, gfx.RGBA_F64{0, 0, 0, 0})

	scale_x := f64(RES) / bw_pat
	scale_y := f64(RES) / bh_pat
	cell_ctm := gfx.Matrix_2D{
		a = scale_x,
		b = 0.0,
		c = 0.0,
		d = scale_y,
		e = -bbox.x0 * scale_x,
		f = -bbox.y0 * scale_y,
	}

	sub_ctx := ctx^
	sub_ctx.visited_ids[sub_ctx.depth] = eff_id
	sub_ctx.depth += 1
	sub_ctx.in_converged_eval = true
	if pat.paint_type == .Uncolored {
		sub_ctx.is_uncolored = true
		sub_ctx.uncolored_rgb = {1.0, 1.0, 1.0}
	} else {
		sub_ctx.is_uncolored = false
	}

	exec_cmds_onto_surface(
		&cell_surf,
		pat.cmds,
		cell_ctm,
		0,
		RES,
		RES,
		&sub_ctx,
		arena,
		scratch_arena,
	)

	sum_r, sum_g, sum_b, sum_a := 0.0, 0.0, 0.0, 0.0
	for p in cell_surf.pixels {
		sum_r += f64(p.r)
		sum_g += f64(p.g)
		sum_b += f64(p.b)
		sum_a += f64(p.a)
	}
	area_ratio := (bw_pat / sx) * (bh_pat / sy)
	inv_n := area_ratio / f64(RES * RES)
	raw_a := sum_a * inv_n
	avg_a := gfx.clamp01(raw_a)

	result := gfx.RGBA_F64{0, 0, 0, 0}
	if avg_a > 1e-7 {
		inv_a := 1.0 / raw_a
		result = gfx.RGBA_F64{
			r = gfx.clamp01((sum_r * inv_n) * inv_a),
			g = gfx.clamp01((sum_g * inv_n) * inv_a),
			b = gfx.clamp01((sum_b * inv_n) * inv_a),
			a = avg_a,
		}
	}
	pattern_cache_store(ctx.cache, eff_id, level, result)
	return result
}

@(private)
composite_pat_pixels_onto_dst :: proc(
	dst_surf: ^Band_Surface,
	dst_win: Surf_Window,
	vis_win: Surf_Window,
	pat_pixels: []gfx.RGBA_F32,
	pat_ga: []f32,
	pat_win: Surf_Window,
	shape_cov: []f32,
	band_w, band_h: int,
	clip: ^Band_Clip_State,
	smask_cov: []f32,
	smask_ref: ^SMask_Ref,
	alpha: f64,
	blend_mode: gfx.Blend_Mode,
) {
	n_pixels := band_w * band_h
	dst_w := dst_win.x1 - dst_win.x0
	dst_h := dst_win.y1 - dst_win.y0
	pat_w := pat_win.x1 - pat_win.x0
	if dst_w <= 0 || dst_h <= 0 || pat_w <= 0 || len(dst_surf.pixels) < dst_w * dst_h {
		return
	}
	has_legacy_smask := smask_ref == nil && len(smask_cov) >= n_pixels
	has_track_shape := dst_surf.track_shape && len(dst_surf.group_shape) >= dst_w * dst_h
	r_win := surf_window_intersect(surf_window_intersect(dst_win, vis_win), pat_win)
	if surf_window_empty(r_win) {
		return
	}
	rw := r_win.x1 - r_win.x0

	clip_stack: [2048]f32 = ---
	sm_stack: [2048]f32 = ---
	clip_heap: []f32
	sm_heap: []f32
	clip_row: []f32
	sm_row_buf: []f32
	use_clip_buf := clip != nil && clip.kind != .Unclipped
	if use_clip_buf {
		if rw <= len(clip_stack) {
			clip_row = clip_stack[:rw]
		} else {
			clip_heap = make([]f32, rw, runtime.heap_allocator())
			clip_row = clip_heap
		}
	}
	if smask_ref != nil {
		if rw <= len(sm_stack) {
			sm_row_buf = sm_stack[:rw]
		} else {
			sm_heap = make([]f32, rw, runtime.heap_allocator())
			sm_row_buf = sm_heap
		}
	}
	defer {
		if len(clip_heap) > 0 { delete(clip_heap, runtime.heap_allocator()) }
		if len(sm_heap) > 0 { delete(sm_heap, runtime.heap_allocator()) }
	}

	for row in r_win.y0..<r_win.y1 {
		d_base := (row - dst_win.y0) * dst_w - dst_win.x0
		p_base := (row - pat_win.y0) * pat_w - pat_win.x0
		s_base := row * band_w
		if use_clip_buf {
			for k in 0..<rw { clip_row[k] = 1.0 }
			band_clip_mask_row_window(clip, row, r_win.x0, r_win.x1, clip_row)
		}
		if smask_ref != nil {
			smask_ref_fill_row(smask_ref, row, r_win.x0, r_win.x1, sm_row_buf)
		}
		#no_bounds_check for px in r_win.x0..<r_win.x1 {
			lx := px - r_win.x0
			idx := s_base + px
			p_idx := p_base + px
			d_idx := d_base + px
			ag := gfx.clamp01(f64(pat_ga[p_idx]))
			if ag <= 1e-7 {
				continue
			}
			cov := f64(shape_cov[idx])
			if cov <= 0.0 {
				continue
			}
			if use_clip_buf {
				cov *= f64(clip_row[lx])
				if cov <= 0.0 {
					continue
				}
			}
			sm_val := 1.0
			if smask_ref != nil {
				sm_val = f64(sm_row_buf[lx])
			} else if has_legacy_smask {
				sm_val = f64(smask_cov[idx])
			}
			if sm_val <= 0.0 && !dst_surf.knockout {
				continue
			}

			pg := pat_pixels[p_idx]
			inv_ag := 1.0 / ag
			c_pat := [3]f64{
				gfx.clamp01(f64(pg.r) * inv_ag),
				gfx.clamp01(f64(pg.g) * inv_ag),
				gfx.clamp01(f64(pg.b) * inv_ag),
			}

			if !dst_surf.knockout {
				eff_alpha := gfx.clamp01(ag * cov * alpha * sm_val)
				if eff_alpha <= 0.0 {
					continue
				}
				pb := gfx.RGBA_F64{
					r = f64(dst_surf.pixels[d_idx].r),
					g = f64(dst_surf.pixels[d_idx].g),
					b = f64(dst_surf.pixels[d_idx].b),
					a = f64(dst_surf.pixels[d_idx].a),
				}
				res := gfx.composite_premul_pixel(blend_mode, pb, c_pat, eff_alpha)
				dst_surf.pixels[d_idx] = gfx.RGBA_F32{f32(res.r), f32(res.g), f32(res.b), f32(res.a)}
				pag := f64(dst_surf.group_alpha[d_idx])
				dst_surf.group_alpha[d_idx] = f32(pag + eff_alpha - pag * eff_alpha)
				if has_track_shape {
					sg := f64(dst_surf.group_shape[d_idx])
					dst_surf.group_shape[d_idx] = f32(sg + cov - sg * cov)
				}
			} else {
				p0 := gfx.RGBA_F64{
					r = f64(dst_surf.initial_backdrop[d_idx].r),
					g = f64(dst_surf.initial_backdrop[d_idx].g),
					b = f64(dst_surf.initial_backdrop[d_idx].b),
					a = f64(dst_surf.initial_backdrop[d_idx].a),
				}
				op_pat := gfx.clamp01(ag * alpha * sm_val)
				p_over_0 := gfx.composite_premul_pixel(blend_mode, p0, c_pat, op_pat)
				one_minus_shape := 1.0 - cov
				prev := dst_surf.pixels[d_idx]
				dst_surf.pixels[d_idx] = gfx.RGBA_F32{
					r = f32(one_minus_shape * f64(prev.r) + cov * p_over_0.r),
					g = f32(one_minus_shape * f64(prev.g) + cov * p_over_0.g),
					b = f32(one_minus_shape * f64(prev.b) + cov * p_over_0.b),
					a = f32(one_minus_shape * f64(prev.a) + cov * p_over_0.a),
				}
				dst_surf.group_alpha[d_idx] = f32(one_minus_shape * f64(dst_surf.group_alpha[d_idx]) + cov * op_pat)
				if has_track_shape {
					dst_surf.group_shape[d_idx] = f32(one_minus_shape * f64(dst_surf.group_shape[d_idx]) + cov)
				}
			}
		}
	}
}

@(private)
render_pattern_fill_onto_surface :: proc(
	dst_surf: ^Band_Surface,
	pat: ^Tiling_Pattern_Desc,
	shape_cov: []f32,
	shape_bbox_dev: gfx.Rect_F64,
	base_ctm: gfx.Matrix_2D,
	band_y0_i, band_w, band_h: int,
	clip: ^Band_Clip_State,
	smask_cov: []f32,
	uncolored_color: gfx.RGBA_F64,
	blend_mode: gfx.Blend_Mode,
	ctx: ^Pattern_Exec_Ctx,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
	surf_win := Surf_Window{},
	smask_ref: ^SMask_Ref = nil,
) {
	if dst_surf == nil || pat == nil || band_w <= 0 || band_h <= 0 {
		return
	}
	eff_id := pattern_effective_id(pat)
	if ctx.depth >= MAX_PATTERN_DEPTH || pattern_is_active_cycle(ctx, eff_id) {
		return
	}
	if ctx.call_count != nil {
		if ctx.call_count^ >= MAX_PATTERN_CALLS_PER_BAND {
			return
		}
		ctx.call_count^ += 1
	}

	bbox := gfx.rect_normalize(pat.bbox)
	sx := abs(pat.x_step)
	sy := abs(pat.y_step)
	if gfx.rect_is_empty(bbox) || sx <= 1e-300 || sy <= 1e-300 {
		return
	}

	pat_to_dev := gfx.matrix_multiply(pat.pat_matrix, base_ctm)
	if !gfx.matrix_is_finite(pat_to_dev) {
		return
	}

	dst_win := surf_win if !surf_window_empty(surf_win) else Surf_Window{0, 0, band_w, band_h}
	dst_w := dst_win.x1 - dst_win.x0
	dst_h := dst_win.y1 - dst_win.y0
	if dst_w <= 0 || dst_h <= 0 || len(dst_surf.pixels) < dst_w * dst_h {
		return
	}

	n_pixels := band_w * band_h
	has_legacy_smask := smask_ref == nil && len(smask_cov) >= n_pixels
	alpha := gfx.clamp01(uncolored_color.a)

	emit_converged_pattern :: proc(
		dst_surf: ^Band_Surface,
		dst_win: Surf_Window,
		dst_w: int,
		shape_cov: []f32,
		band_w, band_h: int,
		clip: ^Band_Clip_State,
		smask_cov: []f32,
		smask_ref: ^SMask_Ref,
		has_legacy_smask: bool,
		final_col: gfx.RGBA_F64,
		blend_mode: gfx.Blend_Mode,
	) {
		row_stack: [2048]f32 = ---
		sm_stack: [2048]f32 = ---
		row_heap: []f32
		sm_heap: []f32
		row_cov_tmp: []f32
		sm_tmp: []f32
		if dst_w <= len(row_stack) {
			row_cov_tmp = row_stack[:dst_w]
			sm_tmp = sm_stack[:dst_w]
		} else {
			heap := runtime.heap_allocator()
			row_heap = make([]f32, dst_w, heap)
			sm_heap = make([]f32, dst_w, heap)
			row_cov_tmp = row_heap
			sm_tmp = sm_heap
		}
		defer if len(row_heap) > 0 {
			heap := runtime.heap_allocator()
			delete(row_heap, heap)
			delete(sm_heap, heap)
		}
		for row in dst_win.y0..<dst_win.y1 {
			src_row := shape_cov[row * band_w + dst_win.x0 : row * band_w + dst_win.x1]
			copy(row_cov_tmp, src_row)
			if clip != nil {
				band_clip_mask_row_window(clip, row, dst_win.x0, dst_win.x1, row_cov_tmp)
			}
			sm_row: []f32 = nil
			if smask_ref != nil {
				smask_ref_fill_row(smask_ref, row, dst_win.x0, dst_win.x1, sm_tmp)
				sm_row = sm_tmp
			} else if has_legacy_smask {
				sm_row = smask_cov[row * band_w + dst_win.x0 : row * band_w + dst_win.x1]
			}
			composite_coverage_row_win(dst_surf, dst_win.x0, dst_win.y0, dst_w, row, dst_win.x0, dst_win.x1, row_cov_tmp, sm_row, final_col, false, blend_mode)
		}
	}

	// Band-local visible rect intersection with shape's device bbox & dst_win -> culling in pattern space
	band_rect := gfx.Rect_F64{f64(dst_win.x0), f64(band_y0_i + dst_win.y0), f64(dst_win.x1), f64(band_y0_i + dst_win.y1)}
	vis_dev := gfx.rect_intersect(band_rect, shape_bbox_dev)
	if gfx.rect_is_empty(vis_dev) {
		return
	}
	vis_win := Surf_Window{
		x0 = max(int(math.floor(vis_dev.x0)), dst_win.x0),
		y0 = max(int(math.floor(vis_dev.y0)) - band_y0_i, dst_win.y0),
		x1 = min(int(math.ceil(vis_dev.x1)), dst_win.x1),
		y1 = min(int(math.ceil(vis_dev.y1)) - band_y0_i, dst_win.y1),
	}
	if surf_window_empty(vis_win) {
		return
	}

	if paint_rect_pattern(pat, pat_to_dev, dst_surf, dst_win, vis_win, band_y0_i, band_w, band_h,
	                      shape_cov, smask_cov, clip, smask_ref, alpha, blend_mode, arena) { return }

	// Subpixel measure convergence fast path
	if pattern_is_subpixel(pat, pat_to_dev, ctx.in_converged_eval) {
		conv := pattern_converged_measure(pat, u32(ctx.depth), ctx, arena, scratch_arena)
		if conv.a <= 0.0 && !dst_surf.knockout {
			return
		}
		final_col := gfx.RGBA_F64{
			r = gfx.clamp01(uncolored_color.r) if pat.paint_type == .Uncolored else conv.r,
			g = gfx.clamp01(uncolored_color.g) if pat.paint_type == .Uncolored else conv.g,
			b = gfx.clamp01(uncolored_color.b) if pat.paint_type == .Uncolored else conv.b,
			a = gfx.clamp01(conv.a * alpha),
		}
		emit_converged_pattern(dst_surf, dst_win, dst_w, shape_cov, band_w, band_h, clip, smask_cov, smask_ref, has_legacy_smask, final_col, blend_mode)
		return
	}

	uncol_rgb := [3]f64{
		gfx.clamp01(uncolored_color.r),
		gfx.clamp01(uncolored_color.g),
		gfx.clamp01(uncolored_color.b),
	}
	is_uncol := pat.paint_type == .Uncolored
	memo_key := make_band_pattern_key(eff_id, pat_to_dev, band_y0_i, band_w, band_h, is_uncol, uncol_rgb)

	// Per-band memoization lookup (eliminates 2^N DAG blowup like patrones_dobles)
	if ctx.band_memo != nil {
		if entry, found := ctx.band_memo.entries[memo_key]; found {
			ew := entry.win.x1 - entry.win.x0
			eh := entry.win.y1 - entry.win.y0
			if ew > 0 && eh > 0 && len(entry.pixels) == ew * eh &&
			   vis_win.x0 >= entry.win.x0 && vis_win.y0 >= entry.win.y0 &&
			   vis_win.x1 <= entry.win.x1 && vis_win.y1 <= entry.win.y1 {
				composite_pat_pixels_onto_dst(
					dst_surf,
					dst_win,
					vis_win,
					entry.pixels,
					entry.group_alpha,
					entry.win,
					shape_cov,
					band_w,
					band_h,
					clip,
					smask_cov,
					smask_ref,
					alpha,
					blend_mode,
				)
				return
			}
		}
	}

	inv_dev_to_pat, ok_inv := gfx.matrix_invert(pat_to_dev)
	if !ok_inv {
		return
	}
	vis_pat := gfx.matrix_transform_rect(inv_dev_to_pat, vis_dev)
	if gfx.rect_is_empty(vis_pat) {
		return
	}

	// Compute tile index bounds in f64 FIRST to prevent int overflow/wraparound (mosaico_lejisimos)
	ix_min_f := math.floor((vis_pat.x0 - bbox.x1) / sx)
	ix_max_f := math.ceil((vis_pat.x1 - bbox.x0) / sx)
	iy_min_f := math.floor((vis_pat.y0 - bbox.y1) / sy)
	iy_max_f := math.ceil((vis_pat.y1 - bbox.y0) / sy)

	if !gfx.is_finite_f64(ix_min_f) || !gfx.is_finite_f64(ix_max_f) ||
	   !gfx.is_finite_f64(iy_min_f) || !gfx.is_finite_f64(iy_max_f) {
		return
	}
	if ix_max_f < ix_min_f || iy_max_f < iy_min_f {
		return
	}

	nx_f := ix_max_f - ix_min_f + 1.0
	ny_f := iy_max_f - iy_min_f + 1.0
	vx := gfx.matrix_transform_vector(pat_to_dev, gfx.Vec2{sx, 0.0})
	vy := gfx.matrix_transform_vector(pat_to_dev, gfx.Vec2{0.0, sy})
	w_px := math.hypot(vx.x, vx.y)
	h_px := math.hypot(vy.x, vy.y)

	// 1D strip-collapsed periodic pattern rendering for non-overlapping subpixel-step 1D strips (e.g. mosaico_estrecho, mosaico_bajo)
	axis_aligned_pat := abs(pat_to_dev.b) <= 1e-9 && abs(pat_to_dev.c) <= 1e-9
	collapse_x := axis_aligned_pat && w_px < 1.0 && h_px >= 1.0 &&
	              abs(iy_min_f) <= 1e15 && abs(iy_max_f) <= 1e15 && ny_f <= f64(MAX_PATTERN_TILES_PER_BAND) &&
	              ((bbox.x1 - bbox.x0) * abs(pat_to_dev.a)) <= w_px + 1e-6 && abs(pat_to_dev.a) > 1e-18
	collapse_y := axis_aligned_pat && h_px < 1.0 && w_px >= 1.0 &&
	              abs(ix_min_f) <= 1e15 && abs(ix_max_f) <= 1e15 && nx_f <= f64(MAX_PATTERN_TILES_PER_BAND) &&
	              ((bbox.y1 - bbox.y0) * abs(pat_to_dev.d)) <= h_px + 1e-6 && abs(pat_to_dev.d) > 1e-18

	both_subpixel_dense := (w_px < 1.0 && h_px < 1.0 && nx_f * ny_f > 256.0)
	excessive_tiles := !collapse_x && !collapse_y && (
	                   abs(ix_min_f) > 1e15 || abs(ix_max_f) > 1e15 ||
	                   abs(iy_min_f) > 1e15 || abs(iy_max_f) > 1e15 ||
	                   nx_f > f64(MAX_PATTERN_TILES_PER_AXIS) ||
	                   ny_f > f64(MAX_PATTERN_TILES_PER_AXIS) ||
	                   (nx_f * ny_f > f64(MAX_PATTERN_TILES_PER_BAND)) ||
	                   both_subpixel_dense)

	if excessive_tiles {
		conv := pattern_converged_measure(pat, u32(ctx.depth), ctx, arena, scratch_arena)
		if conv.a <= 0.0 && !dst_surf.knockout {
			return
		}
		final_col := gfx.RGBA_F64{
			r = uncol_rgb[0] if is_uncol else conv.r,
			g = uncol_rgb[1] if is_uncol else conv.g,
			b = uncol_rgb[2] if is_uncol else conv.b,
			a = gfx.clamp01(conv.a * alpha),
		}
		emit_converged_pattern(dst_surf, dst_win, dst_w, shape_cov, band_w, band_h, clip, smask_cov, smask_ref, has_legacy_smask, final_col, blend_mode)
		return
	}

	ix_min := int(ix_min_f)
	ix_max := int(ix_max_f)
	iy_min := int(iy_min_f)
	iy_max := int(iy_max_f)

	pat_mark := virtual.arena_temp_begin(arena)
	defer virtual.arena_temp_end(pat_mark)
	alloc := virtual.arena_allocator(arena)

	// Parent and child tiles can coexist at every nesting depth. Give
	// each layer just its visible rectangle, using local storage offsets
	// while keeping tile placement in the original device coordinates.
	pw, ph := vis_win.x1-vis_win.x0, vis_win.y1-vis_win.y0
	pat_surf, ok_ps := band_surface_alloc(pw, ph, true, false, 1.0, .Normal, alloc)
	if !ok_ps {
		return
	}

	sub_ctx := ctx^
	sub_ctx.visited_ids[sub_ctx.depth] = eff_id
	sub_ctx.depth += 1
	sub_ctx.in_converged_eval = true
	if is_uncol {
		sub_ctx.is_uncolored = true
		sub_ctx.uncolored_rgb = uncol_rgb
	} else {
		sub_ctx.is_uncolored = false
	}

	bbox_path_verbs := [5]Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}
	bbox_path_pts := [4]gfx.Vec2{
		{bbox.x0, bbox.y0},
		{bbox.x1, bbox.y0},
		{bbox.x1, bbox.y1},
		{bbox.x0, bbox.y1},
	}
	bbox_path := Path{verbs = bbox_path_verbs[:], points = bbox_path_pts[:]}
	tile_clip_cmd := Render_Cmd{
		kind = .Clip_Path,
		path = bbox_path,
		rule = .Non_Zero,
		ctm  = gfx.MATRIX_IDENTITY,
	}

	if collapse_x {
		RES_X :: 16
		vh := vis_win.y1 - vis_win.y0
		strip_surf, ok_sx := band_surface_alloc(RES_X, vh, true, false, 1.0, .Normal, alloc)
		if ok_sx {
			band_surface_clear_rgba(&strip_surf, gfx.RGBA_F64{0, 0, 0, 0})
			x_scale := f64(RES_X) / sx
			strip_ctx := sub_ctx
			strip_ctx.band_memo = nil
			for iy in iy_min..=iy_max {
				ty := f64(iy) * sy
				tile_mat := gfx.Matrix_2D{
					a = x_scale,
					b = 0,
					c = 0,
					d = pat_to_dev.d,
					e = -bbox.x0 * x_scale,
					f = ty * pat_to_dev.d + pat_to_dev.f,
				}
				exec_tile_cmds_with_clip(&strip_surf, tile_clip_cmd, pat.cmds, tile_mat, band_y0_i + vis_win.y0, RES_X, vh, &strip_ctx, arena, scratch_arena)
			}
			inv_rx := 1.0 / f32(RES_X)
			for row in vis_win.y0..<vis_win.y1 {
				sr_off := (row - vis_win.y0) * RES_X
				sr, sg, sb_c, sa, sga: f32
				for k in 0..<RES_X {
					p := strip_surf.pixels[sr_off + k]
					sr += p.r
					sg += p.g
					sb_c += p.b
					sa += p.a
					sga += strip_surf.group_alpha[sr_off + k]
				}
				avg_px := gfx.RGBA_F32{sr * inv_rx, sg * inv_rx, sb_c * inv_rx, sa * inv_rx}
				avg_ga := sga * inv_rx
				d_off := (row-vis_win.y0)*pw - vis_win.x0
				for px in vis_win.x0..<vis_win.x1 {
					pat_surf.pixels[d_off + px] = avg_px
					pat_surf.group_alpha[d_off + px] = avg_ga
				}
			}
			composite_pat_pixels_onto_dst(dst_surf, dst_win, vis_win, pat_surf.pixels, pat_surf.group_alpha, vis_win, shape_cov, band_w, band_h, clip, smask_cov, smask_ref, alpha, blend_mode)
			return
		}
	}

	if collapse_y {
		RES_Y :: 16
		vw := vis_win.x1 - vis_win.x0
		strip_surf, ok_sy := band_surface_alloc(vw, RES_Y, true, false, 1.0, .Normal, alloc)
		if ok_sy {
			band_surface_clear_rgba(&strip_surf, gfx.RGBA_F64{0, 0, 0, 0})
			y_scale := f64(RES_Y) / sy
			strip_ctx := sub_ctx
			strip_ctx.band_memo = nil
			for ix in ix_min..=ix_max {
				tx := f64(ix) * sx
				tile_mat := gfx.Matrix_2D{
					a = pat_to_dev.a,
					b = 0,
					c = 0,
					d = y_scale,
					e = tx * pat_to_dev.a + pat_to_dev.e - f64(vis_win.x0),
					f = -bbox.y0 * y_scale,
				}
				exec_tile_cmds_with_clip(&strip_surf, tile_clip_cmd, pat.cmds, tile_mat, 0, vw, RES_Y, &strip_ctx, arena, scratch_arena)
			}
			inv_ry := 1.0 / f32(RES_Y)
			for px in vis_win.x0..<vis_win.x1 {
				lx := px - vis_win.x0
				sr, sg, sb_c, sa, sga: f32
				for k in 0..<RES_Y {
					p := strip_surf.pixels[k * vw + lx]
					sr += p.r
					sg += p.g
					sb_c += p.b
					sa += p.a
					sga += strip_surf.group_alpha[k * vw + lx]
				}
				avg_px := gfx.RGBA_F32{sr * inv_ry, sg * inv_ry, sb_c * inv_ry, sa * inv_ry}
				avg_ga := sga * inv_ry
				for row in vis_win.y0..<vis_win.y1 {
					idx := (row-vis_win.y0)*pw + lx
					pat_surf.pixels[idx] = avg_px
					pat_surf.group_alpha[idx] = avg_ga
				}
			}
			composite_pat_pixels_onto_dst(dst_surf, dst_win, vis_win, pat_surf.pixels, pat_surf.group_alpha, vis_win, shape_cov, band_w, band_h, clip, smask_cov, smask_ref, alpha, blend_mode)
			return
		}
	}

	// Fast canonical tile blit for non-overlapping, integer-step, non-nested tiling patterns.
	// Per ISO 32000-1 §8.7.3.1 (Table 75), TilingType 1 permits snapping a near-1px step to 1 device pixel
	// to avoid subpixel tile-boundary seams when cell height/width is ~1 device pixel.
	has_nested_pat := false
	for pc in pat.cmds {
		if pc.kind == .Fill_Pattern {
			has_nested_pat = true
			break
		}
	}
	can_canonical_blit := false
	cell0_dev := gfx.matrix_transform_rect(pat_to_dev, bbox)
	step_x_dev := sx * pat_to_dev.a
	step_y_dev := sy * pat_to_dev.d
	int_sx := int(math.round(abs(step_x_dev)))
	int_sy := int(math.round(abs(step_y_dev)))
	snap_x_ok := abs(abs(step_x_dev) - f64(int_sx)) <= 1e-5 || (int_sx == 1 && abs(abs(step_x_dev) - 1.0) <= 0.05)
	snap_y_ok := abs(abs(step_y_dev) - f64(int_sy)) <= 1e-5 || (int_sy == 1 && abs(abs(step_y_dev) - 1.0) <= 0.05)
	if pat.tiling_type == 1 && !has_nested_pat && !gfx.rect_is_empty(cell0_dev) &&
	   abs(pat_to_dev.b) <= 1e-9 && abs(pat_to_dev.c) <= 1e-9 &&
	   int_sx >= 1 && int_sy >= 1 && int_sx <= 256 && int_sy <= 256 &&
	   snap_x_ok && snap_y_ok &&
	   (cell0_dev.x1 - cell0_dev.x0) <= abs(step_x_dev) + 1e-5 &&
	   (cell0_dev.y1 - cell0_dev.y0) <= abs(step_y_dev) + 1e-5 &&
	   (ix_max - ix_min + 1) * (iy_max - iy_min + 1) > 4 {
		eff_mat := pat_to_dev
		eff_cell0 := cell0_dev
		if int_sx == 1 && abs(abs(step_x_dev) - 1.0) > 1e-5 {
			eff_mat.a = (1.0 if pat_to_dev.a >= 0.0 else -1.0) / sx
			cx0_snap := math.round(cell0_dev.x0)
			min_bx := min(bbox.x0 * eff_mat.a, bbox.x1 * eff_mat.a)
			eff_mat.e = cx0_snap - min_bx
			eff_cell0 = gfx.matrix_transform_rect(eff_mat, bbox)
		}
		if int_sy == 1 && abs(abs(step_y_dev) - 1.0) > 1e-5 {
			eff_mat.d = (1.0 if pat_to_dev.d >= 0.0 else -1.0) / sy
			cy0_snap := math.round(cell0_dev.y0)
			min_by := min(bbox.y0 * eff_mat.d, bbox.y1 * eff_mat.d)
			eff_mat.f = cy0_snap - min_by
			eff_cell0 = gfx.matrix_transform_rect(eff_mat, bbox)
		}
		cx0 := int(math.floor(eff_cell0.x0))
		cy0 := int(math.floor(eff_cell0.y0))
		cx1 := int(math.ceil(eff_cell0.x1))
		cy1 := int(math.ceil(eff_cell0.y1))
		cw := cx1 - cx0
		ch := cy1 - cy0
		if cw > 0 && ch > 0 && cw <= int_sx && ch <= int_sy {
			can_canonical_blit = true
			cell_surf, ok_cs := band_surface_alloc(cw, ch, true, false, 1.0, .Normal, alloc)
			if ok_cs {
				band_surface_clear_rgba(&cell_surf, gfx.RGBA_F64{0, 0, 0, 0})
				cell_mat := eff_mat
				cell_mat.e -= f64(cx0)
				exec_tile_cmds_with_clip(&cell_surf, tile_clip_cmd, pat.cmds, cell_mat, cy0, cw, ch, &sub_ctx, arena, scratch_arena)

				sign_x := int_sx if step_x_dev >= 0.0 else -int_sx
				sign_y := int_sy if step_y_dev >= 0.0 else -int_sy
				blit_ix_min := ix_min
				blit_ix_max := ix_max
				blit_iy_min := iy_min
				blit_iy_max := iy_max
				if int_sx == 1 && abs(abs(step_x_dev) - 1.0) > 1e-5 {
					if sign_x > 0 {
						blit_ix_min = vis_win.x0 - cx1
						blit_ix_max = vis_win.x1 - cx0
					} else {
						blit_ix_min = cx0 - vis_win.x1
						blit_ix_max = cx1 - vis_win.x0
					}
				}
				if int_sy == 1 && abs(abs(step_y_dev) - 1.0) > 1e-5 {
					if sign_y > 0 {
						blit_iy_min = band_y0_i + vis_win.y0 - cy1
						blit_iy_max = band_y0_i + vis_win.y1 - cy0
					} else {
						blit_iy_min = cy0 - (band_y0_i + vis_win.y1)
						blit_iy_max = cy1 - (band_y0_i + vis_win.y0)
					}
				}
				for iy in blit_iy_min..=blit_iy_max {
					dy_px := iy * sign_y
					ty0 := cy0 + dy_px - band_y0_i
					ty1 := cy1 + dy_px - band_y0_i
					oy0 := max(ty0, vis_win.y0)
					oy1 := min(ty1, vis_win.y1)
					if oy1 <= oy0 {
						continue
					}
					for ix in blit_ix_min..=blit_ix_max {
						dx_px := ix * sign_x
						tx0 := cx0 + dx_px
						tx1 := cx1 + dx_px
						ox0 := max(tx0, vis_win.x0)
						ox1 := min(tx1, vis_win.x1)
						if ox1 <= ox0 {
							continue
						}
						span := ox1 - ox0
						for row in oy0..<oy1 {
							src_off := (row - ty0) * cw + (ox0 - tx0)
							dst_off := (row-vis_win.y0)*pw + ox0-vis_win.x0
							copy(pat_surf.pixels[dst_off : dst_off + span], cell_surf.pixels[src_off : src_off + span])
							copy(pat_surf.group_alpha[dst_off : dst_off + span], cell_surf.group_alpha[src_off : src_off + span])
						}
					}
				}
			} else {
				can_canonical_blit = false
			}
		}
	}

	if !can_canonical_blit {
		for iy in iy_min..=iy_max {
			ty := f64(iy) * sy
			for ix in ix_min..=ix_max {
				tx := f64(ix) * sx
				tile_shift := gfx.Matrix_2D{1, 0, 0, 1, tx, ty}
				tile_mat := gfx.matrix_multiply(tile_shift, pat_to_dev)
				tile_dev_bbox := gfx.matrix_transform_rect(tile_mat, bbox)
				tile_vis := gfx.rect_intersect(tile_dev_bbox, vis_dev)
				if gfx.rect_is_empty(tile_vis) {
					continue
				}
				tx0 := max(int(math.floor(tile_vis.x0)), vis_win.x0)
				ty0 := max(int(math.floor(tile_vis.y0)) - band_y0_i, vis_win.y0)
				tx1 := min(int(math.ceil(tile_vis.x1)), vis_win.x1)
				ty1 := min(int(math.ceil(tile_vis.y1)) - band_y0_i, vis_win.y1)
				tw := tx1 - tx0
				th := ty1 - ty0
				if tw <= 0 || th <= 0 {
					continue
				}

				if tw == band_w && th == band_h && tx0 == 0 && ty0 == 0 {
					exec_tile_cmds_with_clip(
						&pat_surf,
						tile_clip_cmd,
						pat.cmds,
						tile_mat,
						band_y0_i,
						band_w,
						band_h,
						&sub_ctx,
						arena,
						scratch_arena,
					)
				} else {
					t_mark := virtual.arena_temp_begin(arena)
					t_alloc := virtual.arena_allocator(arena)
					tile_surf, ok_ts := band_surface_alloc(tw, th, true, false, 1.0, .Normal, t_alloc)
					if ok_ts {
						// Copy current pat_surf content inside [tx0..tx1) x [ty0..ty1) so overlapping tiles blend identically
						for r in ty0..<ty1 {
							s_off := (r-vis_win.y0)*pw + tx0-vis_win.x0
							d_off := (r - ty0) * tw
							copy(tile_surf.pixels[d_off : d_off + tw], pat_surf.pixels[s_off : s_off + tw])
							copy(tile_surf.group_alpha[d_off : d_off + tw], pat_surf.group_alpha[s_off : s_off + tw])
						}
						shifted_mat := tile_mat
						shifted_mat.e -= f64(tx0)
						exec_tile_cmds_with_clip(
							&tile_surf,
							tile_clip_cmd,
							pat.cmds,
							shifted_mat,
							band_y0_i + ty0,
							tw,
							th,
							&sub_ctx,
							arena,
							scratch_arena,
						)
						for r in ty0..<ty1 {
							s_off := (r - ty0) * tw
							d_off := (r-vis_win.y0)*pw + tx0-vis_win.x0
							copy(pat_surf.pixels[d_off : d_off + tw], tile_surf.pixels[s_off : s_off + tw])
							copy(pat_surf.group_alpha[d_off : d_off + tw], tile_surf.group_alpha[s_off : s_off + tw])
						}
					}
					virtual.arena_temp_end(t_mark)
				}
			}
		}
	}

	// Store ONLY the vis_win region into per-band memo cache (within byte budget)
	if ctx.band_memo != nil {
		vw := vis_win.x1 - vis_win.x0
		vh := vis_win.y1 - vis_win.y0
		entry_pixels := vw * vh
		entry_bytes := entry_pixels * (size_of(gfx.RGBA_F32) + size_of(f32))
		if entry_pixels > 0 && ctx.band_memo.used_bytes + entry_bytes <= MAX_BAND_PATTERN_CACHE_BYTES {
			if prev_entry, had := ctx.band_memo.entries[memo_key]; had {
				ctx.band_memo.used_bytes -= len(prev_entry.pixels) * size_of(gfx.RGBA_F32) + len(prev_entry.group_alpha) * size_of(f32)
				delete(prev_entry.pixels, ctx.band_memo.allocator)
				delete(prev_entry.group_alpha, ctx.band_memo.allocator)
			}
			px_copy, e1 := make([]gfx.RGBA_F32, entry_pixels, ctx.band_memo.allocator)
			ga_copy, e2 := make([]f32, entry_pixels, ctx.band_memo.allocator)
			if e1 == nil && e2 == nil {
				copy(px_copy, pat_surf.pixels)
				copy(ga_copy, pat_surf.group_alpha)
				if cap(ctx.band_memo.entries) == 0 {
					ctx.band_memo.entries = make(map[Band_Pattern_Key]Band_Pattern_Entry, 32, ctx.band_memo.allocator)
				}
				ctx.band_memo.entries[memo_key] = Band_Pattern_Entry{
					covered_rect = vis_dev,
					win          = vis_win,
					pixels       = px_copy,
					group_alpha  = ga_copy,
				}
				ctx.band_memo.used_bytes += entry_bytes
			} else {
				delete(px_copy, ctx.band_memo.allocator)
				delete(ga_copy, ctx.band_memo.allocator)
			}
		}
	}

	composite_pat_pixels_onto_dst(
		dst_surf,
		dst_win,
		vis_win,
		pat_surf.pixels,
		pat_surf.group_alpha,
		vis_win,
		shape_cov,
		band_w,
		band_h,
		clip,
		smask_cov,
		smask_ref,
		alpha,
		blend_mode,
	)
}

// Integral over [x, x+1) of a periodic interval train. Split the pixel
// into whole periods and at most two fragments, including negative origins.
@(private)
periodic_coverage :: proc "contextless" (x, start, extent, step: f64) -> f64 {
	if extent >= step { return 1 }
	phase := x-start - math.floor((x-start)/step)*step
	whole := math.floor(1/step)
	end := phase + (1-whole*step)
	return clamp(whole*extent + min(end, extent)-min(phase, extent) + clamp(end-step, 0, extent), 0, 1)
}

// Integrate disjoint rectangular marks within non-overlapping cells.
// Their blend functions see the page backdrop, not a transparent tile.
// A pixel straddling several marks receives their area-weighted sum.
@(private)
paint_rect_pattern :: proc(
	pat: ^Tiling_Pattern_Desc, m: gfx.Matrix_2D, dst: ^Band_Surface, win, vis: Surf_Window,
	band_y, band_w, band_h: int, shape, smask: []f32, clip: ^Band_Clip_State,
	sm: ^SMask_Ref, alpha: f64, mode: gfx.Blend_Mode, arena: ^virtual.Arena,
) -> bool {
	if pat.paint_type != .Colored || m.b != 0 || m.c != 0 || dst.knockout ||
	   mode != .Normal || len(pat.cmds) > 16 { return false }
	sx, sy := abs(m.a*pat.x_step), abs(m.d*pat.y_step)
	if sx < 1e-10 || sy < 1e-10 || !gfx.is_finite_f64(sx) || !gfx.is_finite_f64(sy) ||
	   pat.bbox.x1-pat.bbox.x0 > abs(pat.x_step) || pat.bbox.y1-pat.bbox.y0 > abs(pat.y_step) { return false }
	rects: [16]gfx.Rect_F64
	marks: [16]^Render_Cmd
	n := 0
	for &cmd in pat.cmds {
		if cmd.kind == .Save_State || cmd.kind == .Restore_State { continue }
		if cmd.kind != .Fill_Path || cmd.alpha_is_shape { return false }
		r, ok := is_axis_aligned_rect_path(cmd.path, cmd.ctm)
		if !ok { return false }
		r = gfx.rect_intersect(r, pat.bbox)
		if gfx.rect_is_empty(r) { continue }
		for prev in rects[:n] {
			if !gfx.rect_is_empty(gfx.rect_intersect(prev, r)) { return false }
		}
		rects[n], marks[n] = r, &cmd
		n += 1
	}
	if n == 0 { return false }
	// Keep the established source-over treatment of antialiased tile
	// boundaries for ordinary, resolved Normal cells. Below two samples
	// per period the coverage of adjacent copies must be integrated.
	if sx >= 2 && sy >= 2 {
		needs_backdrop := false
		for cmd in marks[:n] {
			if cmd.blend_mode != .Normal { needs_backdrop = true; break }
		}
		if !needs_backdrop { return false }
	}
	mark := virtual.arena_temp_begin(arena)
	defer virtual.arena_temp_end(mark)
	alloc := virtual.arena_allocator(arena)
	w, h := vis.x1-vis.x0, vis.y1-vis.y0
	src, ok := band_surface_alloc(w, h, true, false, 1, .Normal, alloc)
	if !ok { return false }
	x_cov := make([]f64, w, alloc)
	for cmd, i in marks[:n] {
		r := gfx.matrix_transform_rect(m, rects[i])
		for &v, x in x_cov { v = periodic_coverage(f64(vis.x0+x), r.x0, r.x1-r.x0, sx) }
		for y in vis.y0..<vis.y1 {
			ay := periodic_coverage(f64(y+band_y), r.y0, r.y1-r.y0, sy)*cmd.color.a
			if ay <= 0 { continue }
			for ax, x in x_cov {
				if ax <= 0 { continue }
				c := [3]f64{cmd.color.r, cmd.color.g, cmd.color.b}
				if cmd.blend_mode != .Normal {
					p := dst.pixels[(y-win.y0)*(win.x1-win.x0)+x+vis.x0-win.x0]
					if p.a > 0 {
						b := gfx.blend_rgb(cmd.blend_mode, {f64(p.r)/f64(p.a), f64(p.g)/f64(p.a), f64(p.b)/f64(p.a)}, c)
						c += (b-c)*f64(p.a)
					}
				}
				k := (y-vis.y0)*w+x
				a := ax*ay
				src.pixels[k].r += f32(a*c[0])
				src.pixels[k].g += f32(a*c[1])
				src.pixels[k].b += f32(a*c[2])
				src.group_alpha[k] += f32(a)
			}
		}
	}
	composite_pat_pixels_onto_dst(dst, win, vis, src.pixels, src.group_alpha, vis, shape, band_w, band_h, clip, smask, sm, alpha, mode)
	return true
}

// Inlining is exact when a colored tile simply forwards its whole cell
// to the same grid with no transform, overlap, opacity or blend change.
flatten_identity_pattern :: proc(pat: ^Tiling_Pattern_Desc) {
	cmds := pat.cmds
	if len(cmds) == 3 && cmds[0].kind == .Save_State && cmds[2].kind == .Restore_State {
		cmds = cmds[1:2]
	}
	if len(cmds) != 1 || pat.paint_type != .Colored { return }
	cmd := &cmds[0]
	sub := cmd.pattern
	if cmd.kind != .Fill_Pattern || sub == nil || sub.paint_type != .Colored ||
	   cmd.color.a != 1 || cmd.blend_mode != .Normal || cmd.alpha_is_shape ||
	   sub.pat_matrix != gfx.MATRIX_IDENTITY || (cmd.has_pattern_base_ctm && cmd.pattern_base_ctm != gfx.MATRIX_IDENTITY) ||
	   sub.bbox != pat.bbox || sub.x_step != pat.x_step || sub.y_step != pat.y_step ||
	   pat.bbox.x1-pat.bbox.x0 > abs(pat.x_step) || pat.bbox.y1-pat.bbox.y0 > abs(pat.y_step) { return }
	if r, ok := is_axis_aligned_rect_path(cmd.path, cmd.ctm); ok && r == pat.bbox {
		pat.cmds = sub.cmds
	}
}
