package haydee_raster

import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:sync"
import gfx "../gfx"

MAX_PATTERN_DEPTH            :: 128
MAX_PATTERN_TILES_PER_AXIS   :: 16384
MAX_PATTERN_CALLS_PER_BAND   :: 4096
MAX_BAND_PATTERN_CACHE_BYTES :: 16 * 1024 * 1024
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
	is_uncolored: bool,
	uncol_bits:   [3]u64,
}

Band_Pattern_Entry :: struct {
	covered_rect: gfx.Rect_F64,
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
		entries   = make(map[Band_Pattern_Key]Band_Pattern_Entry, 32, allocator),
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
	cache:         ^Pattern_Measure_Cache,
	band_memo:     ^Band_Pattern_Memo,
	call_count:    ^int,
	visited_ids:   [MAX_PATTERN_DEPTH]u64,
	depth:         int,
	uncolored_rgb: [3]f64,
	is_uncolored:  bool,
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
pattern_is_subpixel :: proc "contextless" (pat: ^Tiling_Pattern_Desc, pat_to_dev: gfx.Matrix_2D) -> bool {
	sx := abs(pat.x_step)
	sy := abs(pat.y_step)
	vx := gfx.matrix_transform_vector(pat_to_dev, gfx.Vec2{sx, 0.0})
	vy := gfx.matrix_transform_vector(pat_to_dev, gfx.Vec2{0.0, sy})
	w_px := math.hypot(vx.x, vx.y)
	h_px := math.hypot(vy.x, vy.y)
	area_px := abs(vx.x * vy.y - vx.y * vx.x)
	return w_px < SUBPIXEL_PATTERN_THRESHOLD || h_px < SUBPIXEL_PATTERN_THRESHOLD ||
	       area_px < (SUBPIXEL_PATTERN_THRESHOLD * SUBPIXEL_PATTERN_THRESHOLD)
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
	if sx <= 1e-12 || sy <= 1e-12 || bw_pat <= 1e-12 || bh_pat <= 1e-12 {
		return gfx.RGBA_F64{0, 0, 0, 0}
	}
	if !gfx.is_finite_f64(bw_pat) || !gfx.is_finite_f64(bh_pat) || bw_pat > 1e15 || bh_pat > 1e15 {
		pattern_cache_store(ctx.cache, eff_id, level, gfx.RGBA_F64{0, 0, 0, 0})
		return gfx.RGBA_F64{0, 0, 0, 0}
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
	area_ratio := (bw_pat * bh_pat) / (sx * sy)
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
	pat_pixels: []gfx.RGBA_F32,
	pat_ga: []f32,
	shape_cov: []f32,
	band_w, band_h: int,
	clip: ^Band_Clip_State,
	smask_cov: []f32,
	alpha: f64,
	blend_mode: gfx.Blend_Mode,
) {
	n_pixels := band_w * band_h
	has_smask := len(smask_cov) >= n_pixels
	for row in 0..<band_h {
		for px in 0..<band_w {
			idx := row * band_w + px
			pg := pat_pixels[idx]
			ag := gfx.clamp01(f64(pat_ga[idx]))
			if ag <= 1e-7 {
				continue
			}
			cov := f64(shape_cov[idx])
			if cov <= 0.0 {
				continue
			}
			if clip != nil && clip.kind != .Unclipped {
				cov *= f64(band_clip_row_coverage(clip, row, px))
				if cov <= 0.0 {
					continue
				}
			}
			if has_smask {
				cov *= f64(smask_cov[idx])
				if cov <= 0.0 {
					continue
				}
			}

			inv_ag := 1.0 / ag
			c_pat := [3]f64{
				gfx.clamp01(f64(pg.r) * inv_ag),
				gfx.clamp01(f64(pg.g) * inv_ag),
				gfx.clamp01(f64(pg.b) * inv_ag),
			}
			eff_alpha := gfx.clamp01(ag * cov * alpha)
			if eff_alpha <= 0.0 {
				continue
			}

			if !dst_surf.knockout {
				pb := gfx.RGBA_F64{
					r = f64(dst_surf.pixels[idx].r),
					g = f64(dst_surf.pixels[idx].g),
					b = f64(dst_surf.pixels[idx].b),
					a = f64(dst_surf.pixels[idx].a),
				}
				res := gfx.composite_premul_pixel(blend_mode, pb, c_pat, eff_alpha)
				dst_surf.pixels[idx] = gfx.RGBA_F32{f32(res.r), f32(res.g), f32(res.b), f32(res.a)}
				pag := f64(dst_surf.group_alpha[idx])
				dst_surf.group_alpha[idx] = f32(pag + eff_alpha - pag * eff_alpha)
			} else {
				p0 := gfx.RGBA_F64{
					r = f64(dst_surf.initial_backdrop[idx].r),
					g = f64(dst_surf.initial_backdrop[idx].g),
					b = f64(dst_surf.initial_backdrop[idx].b),
					a = f64(dst_surf.initial_backdrop[idx].a),
				}
				op_pat := gfx.clamp01(ag * alpha)
				p_over_0 := gfx.composite_premul_pixel(blend_mode, p0, c_pat, op_pat)
				one_minus_shape := 1.0 - cov
				prev := dst_surf.pixels[idx]
				dst_surf.pixels[idx] = gfx.RGBA_F32{
					r = f32(one_minus_shape * f64(prev.r) + cov * p_over_0.r),
					g = f32(one_minus_shape * f64(prev.g) + cov * p_over_0.g),
					b = f32(one_minus_shape * f64(prev.b) + cov * p_over_0.b),
					a = f32(one_minus_shape * f64(prev.a) + cov * p_over_0.a),
				}
				dst_surf.group_alpha[idx] = f32(one_minus_shape * f64(dst_surf.group_alpha[idx]) + cov * op_pat)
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
	if gfx.rect_is_empty(bbox) || sx <= 1e-12 || sy <= 1e-12 {
		return
	}

	pat_to_dev := gfx.matrix_multiply(pat.pat_matrix, base_ctm)
	if !gfx.matrix_is_finite(pat_to_dev) {
		return
	}

	n_pixels := band_w * band_h
	has_smask := len(smask_cov) >= n_pixels
	alpha := gfx.clamp01(uncolored_color.a)

	// Subpixel measure convergence fast path
	if pattern_is_subpixel(pat, pat_to_dev) {
		conv := pattern_converged_measure(pat, u32(ctx.depth), ctx, arena, scratch_arena)
		if conv.a <= 0.0 {
			return
		}
		final_col := gfx.RGBA_F64{
			r = gfx.clamp01(uncolored_color.r) if pat.paint_type == .Uncolored else conv.r,
			g = gfx.clamp01(uncolored_color.g) if pat.paint_type == .Uncolored else conv.g,
			b = gfx.clamp01(uncolored_color.b) if pat.paint_type == .Uncolored else conv.b,
			a = gfx.clamp01(conv.a * alpha),
		}
		for row in 0..<band_h {
			row_cov := shape_cov[row * band_w : (row + 1) * band_w]
			if clip != nil {
				band_clip_mask_row(clip, row, row_cov)
			}
			sm_row := smask_cov[row * band_w : (row + 1) * band_w] if has_smask else nil
			composite_coverage_row(dst_surf, row, band_w, row_cov, sm_row, final_col, false, blend_mode)
		}
		return
	}

	// Band-local visible rect intersection with shape's device bbox -> culling in pattern space
	band_rect := gfx.Rect_F64{0.0, f64(band_y0_i), f64(band_w), f64(band_y0_i + band_h)}
	vis_dev := gfx.rect_intersect(band_rect, shape_bbox_dev)
	if gfx.rect_is_empty(vis_dev) {
		return
	}

	uncol_rgb := [3]f64{
		gfx.clamp01(uncolored_color.r),
		gfx.clamp01(uncolored_color.g),
		gfx.clamp01(uncolored_color.b),
	}
	is_uncol := pat.paint_type == .Uncolored
	memo_key := make_band_pattern_key(eff_id, pat_to_dev, is_uncol, uncol_rgb)

	// Per-band memoization lookup (eliminates 2^N DAG blowup like patrones_dobles)
	if ctx.band_memo != nil {
		if entry, found := ctx.band_memo.entries[memo_key]; found {
			if vis_dev.x0 >= entry.covered_rect.x0 - 1e-9 &&
			   vis_dev.y0 >= entry.covered_rect.y0 - 1e-9 &&
			   vis_dev.x1 <= entry.covered_rect.x1 + 1e-9 &&
			   vis_dev.y1 <= entry.covered_rect.y1 + 1e-9 {
				composite_pat_pixels_onto_dst(
					dst_surf,
					entry.pixels,
					entry.group_alpha,
					shape_cov,
					band_w,
					band_h,
					clip,
					smask_cov,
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

	excessive_tiles := abs(ix_min_f) > 1e15 || abs(ix_max_f) > 1e15 ||
	                   abs(iy_min_f) > 1e15 || abs(iy_max_f) > 1e15 ||
	                   (ix_max_f - ix_min_f + 1.0) > f64(MAX_PATTERN_TILES_PER_AXIS) ||
	                   (iy_max_f - iy_min_f + 1.0) > f64(MAX_PATTERN_TILES_PER_AXIS)

	if excessive_tiles {
		conv := pattern_converged_measure(pat, u32(ctx.depth), ctx, arena, scratch_arena)
		if conv.a <= 0.0 {
			return
		}
		final_col := gfx.RGBA_F64{
			r = uncol_rgb[0] if is_uncol else conv.r,
			g = uncol_rgb[1] if is_uncol else conv.g,
			b = uncol_rgb[2] if is_uncol else conv.b,
			a = gfx.clamp01(conv.a * alpha),
		}
		for row in 0..<band_h {
			row_cov := shape_cov[row * band_w : (row + 1) * band_w]
			if clip != nil {
				band_clip_mask_row(clip, row, row_cov)
			}
			sm_row := smask_cov[row * band_w : (row + 1) * band_w] if has_smask else nil
			composite_coverage_row(dst_surf, row, band_w, row_cov, sm_row, final_col, false, blend_mode)
		}
		return
	}

	ix_min := int(ix_min_f)
	ix_max := int(ix_max_f)
	iy_min := int(iy_min_f)
	iy_max := int(iy_max_f)

	pat_mark := virtual.arena_temp_begin(arena)
	defer virtual.arena_temp_end(pat_mark)
	alloc := virtual.arena_allocator(arena)

	pat_surf, ok_ps := band_surface_alloc(band_w, band_h, true, false, 1.0, .Normal, alloc)
	if !ok_ps {
		return
	}
	band_surface_clear_rgba(&pat_surf, gfx.RGBA_F64{0, 0, 0, 0})

	sub_ctx := ctx^
	sub_ctx.visited_ids[sub_ctx.depth] = eff_id
	sub_ctx.depth += 1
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

	for iy in iy_min..=iy_max {
		ty := f64(iy) * sy
		for ix in ix_min..=ix_max {
			tx := f64(ix) * sx
			tile_shift := gfx.Matrix_2D{1, 0, 0, 1, tx, ty}
			tile_mat := gfx.matrix_multiply(tile_shift, pat_to_dev)
			tile_dev_bbox := gfx.matrix_transform_rect(tile_mat, bbox)
			if gfx.rect_is_empty(gfx.rect_intersect(tile_dev_bbox, vis_dev)) {
				continue
			}

			tile_clip_cmds := [1]Render_Cmd{
				{
					kind = .Clip_Path,
					path = bbox_path,
					rule = .Non_Zero,
					ctm  = gfx.MATRIX_IDENTITY,
				},
			}
			exec_tile_cmds_with_clip(
				&pat_surf,
				tile_clip_cmds[0],
				pat.cmds,
				tile_mat,
				band_y0_i,
				band_w,
				band_h,
				&sub_ctx,
				arena,
				scratch_arena,
			)
		}
	}

	// Store rendered surface into per-band memo cache (within byte budget)
	if ctx.band_memo != nil {
		entry_bytes := len(pat_surf.pixels) * size_of(gfx.RGBA_F32) + len(pat_surf.group_alpha) * size_of(f32)
		if ctx.band_memo.used_bytes + entry_bytes <= MAX_BAND_PATTERN_CACHE_BYTES {
			if prev_entry, had := ctx.band_memo.entries[memo_key]; had {
				ctx.band_memo.used_bytes -= len(prev_entry.pixels) * size_of(gfx.RGBA_F32) + len(prev_entry.group_alpha) * size_of(f32)
				delete(prev_entry.pixels, ctx.band_memo.allocator)
				delete(prev_entry.group_alpha, ctx.band_memo.allocator)
			}
			px_copy, e1 := make([]gfx.RGBA_F32, len(pat_surf.pixels), ctx.band_memo.allocator)
			ga_copy, e2 := make([]f32, len(pat_surf.group_alpha), ctx.band_memo.allocator)
			if e1 == nil && e2 == nil {
				copy(px_copy, pat_surf.pixels)
				copy(ga_copy, pat_surf.group_alpha)
				ctx.band_memo.entries[memo_key] = Band_Pattern_Entry{
					covered_rect = vis_dev,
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
		pat_surf.pixels,
		pat_surf.group_alpha,
		shape_cov,
		band_w,
		band_h,
		clip,
		smask_cov,
		alpha,
		blend_mode,
	)
}
