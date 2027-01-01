package haydee_raster

import "base:runtime"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:sync"
import "core:thread"
import gfx "../gfx"

@(private)
GLYPH_SUBPX_N     :: 4
@(private)
GLYPH_MAX_DIM     :: 128
@(private)
GLYPH_MAX_VERBS   :: 256
@(private)
GLYPH_CACHE_CAP   :: 4096
@(private)
GLYPH_CACHE_BYTES :: 8 * 1024 * 1024

@(private)
Glyph_Mask_Key :: struct {
	path_hash: u64,
	a_bits:    u32,
	b_bits:    u32,
	c_bits:    u32,
	d_bits:    u32,
	rule:      Fill_Rule,
	sub_x:     u8,
	sub_y:     u8,
}

@(private)
Glyph_Mask_Entry :: struct {
	w:     i32,
	h:     i32,
	ox:    i32, // pixel origin x relative to floor(ctm.e)
	oy:    i32, // pixel origin y relative to floor(ctm.f)
	alpha: []u8,
}

@(private)
Global_Glyph_Cache :: struct {
	rw:          sync.RW_Mutex,
	entries:     map[Glyph_Mask_Key]Glyph_Mask_Entry,
	total_bytes: int,
	inited:      bool,
}

@(private)
g_glyph_cache: Global_Glyph_Cache

@(fini)
destroy_global_glyph_cache :: proc "contextless" () {
	context = runtime.default_context()
	sync.rw_mutex_lock(&g_glyph_cache.rw)
	defer sync.rw_mutex_unlock(&g_glyph_cache.rw)
	if !g_glyph_cache.inited {
		return
	}
	heap := runtime.heap_allocator()
	for _, ent in g_glyph_cache.entries {
		delete(ent.alpha, heap)
	}
	delete(g_glyph_cache.entries)
	g_glyph_cache.total_bytes = 0
	g_glyph_cache.inited = false
}

@(private)
Page_Glyph_Plan :: struct {
	// Parallel to hot.count: -1 if not cached, else index into masks[]
	cmd_slot: []i32,
	masks:    []Glyph_Mask_Entry,
	locked:   bool,
}

@(private)
destroy_page_glyph_plan :: proc(plan: ^Page_Glyph_Plan) {
	if plan == nil {
		return
	}
	if plan.locked {
		sync.rw_mutex_shared_unlock(&g_glyph_cache.rw)
		plan.locked = false
	}
	delete(plan.cmd_slot)
	delete(plan.masks)
	plan^ = {}
}

@(private)
fnv1a_path_hash :: #force_inline proc "contextless" (path: Path) -> u64 {
	h: u64 = 14695981039346656037
	p: u64 = 1099511628211
	nv := len(path.verbs)
	np := len(path.points)
	h = (h ~ u64(nv)) * p
	h = (h ~ u64(np)) * p
	vb := mem.slice_to_bytes(path.verbs)
	#no_bounds_check for b in vb {
		h = (h ~ u64(b)) * p
	}
	pb := mem.slice_to_bytes(path.points)
	#no_bounds_check for i := 0; i + 8 <= len(pb); i += 8 {
		w := (^u64)(raw_data(pb[i:]))^
		h = (h ~ w) * p
	}
	return h
}

@(private)
rasterize_single_glyph_mask :: proc(
	path: Path,
	ctm: gfx.Matrix_2D,
	rule: Fill_Rule,
	flatness: f64,
	sub_x, sub_y: u8,
	allocator: mem.Allocator,
	scratch_allocator := mem.Allocator{},
) -> (entry: Glyph_Mask_Entry, ok: bool) {
	s_alloc := scratch_allocator if scratch_allocator.procedure != nil else runtime.heap_allocator()
	sub_ctm := gfx.Matrix_2D{
		a = ctm.a,
		b = ctm.b,
		c = ctm.c,
		d = ctm.d,
		e = (f64(sub_x) + 0.5) / f64(GLYPH_SUBPX_N),
		f = (f64(sub_y) + 0.5) / f64(GLYPH_SUBPX_N),
	}

	// Compute tight transformed bounding box of control points
	if len(path.points) == 0 {
		return {}, false
	}
	min_x := max(f64)
	min_y := max(f64)
	max_x := -max(f64)
	max_y := -max(f64)
	for pt in path.points {
		tx := sub_ctm.a * pt.x + sub_ctm.c * pt.y + sub_ctm.e
		ty := sub_ctm.b * pt.x + sub_ctm.d * pt.y + sub_ctm.f
		if tx < min_x { min_x = tx }
		if tx > max_x { max_x = tx }
		if ty < min_y { min_y = ty }
		if ty > max_y { max_y = ty }
	}
	if !gfx.is_finite_f64(min_x) || !gfx.is_finite_f64(max_x) || !gfx.is_finite_f64(min_y) || !gfx.is_finite_f64(max_y) {
		return {}, false
	}

	x0 := int(math.floor(min_x))
	y0 := int(math.floor(min_y))
	x1 := int(math.ceil(max_x))
	y1 := int(math.ceil(max_y))
	w := x1 - x0
	h := y1 - y0
	if w <= 0 || h <= 0 || w > GLYPH_MAX_DIM || h > GLYPH_MAX_DIM {
		return {}, false
	}

	local_ctm := sub_ctm
	local_ctm.e -= f64(x0)
	local_ctm.f -= f64(y0)

	edges := make([dynamic]Band_Edge, 0, len(path.verbs) * 2 + 16, s_alloc)
	defer delete(edges)
	fl := flatness if flatness > 0.0 else 1.0
	flatten_path_to_band_edges(&edges, path, local_ctm, 0.0, 0.0, w, h, fl)
	if len(edges) == 0 {
		return Glyph_Mask_Entry{w = 0, h = 0, ox = i32(x0), oy = i32(y0), alpha = nil}, true
	}

	scratch: Scanline_Scratch
	scanline_scratch_init(&scratch, w, s_alloc)
	defer scanline_scratch_destroy(&scratch)

	cov_buf := make([]f32, w * h, s_alloc)
	defer delete(cov_buf, s_alloc)

	rasterize_band_edges_window(edges[:], rule, w, h, 0, 0, w, h, &scratch, cov_buf, 1.0)

	alpha := make([]u8, w * h, allocator)
	#no_bounds_check for i in 0..<w * h {
		c := cov_buf[i]
		if c <= 0.0 {
			alpha[i] = 0
		} else if c >= 0.999999 {
			alpha[i] = 255
		} else {
			ia := int(c * 255.0 + 0.5)
			if ia > 255 { ia = 255 }
			alpha[i] = u8(ia)
		}
	}

	return Glyph_Mask_Entry{
		w     = i32(w),
		h     = i32(h),
		ox    = i32(x0),
		oy    = i32(y0),
		alpha = alpha,
	}, true
}

@(private)
Glyph_Miss_Job :: struct {
	key:      Glyph_Mask_Key,
	path:     Path,
	ctm:      gfx.Matrix_2D,
	rule:     Fill_Rule,
	flatness: f64,
	out:      Glyph_Mask_Entry,
	ok:       bool,
}

@(private)
Glyph_Miss_Worker_Arg :: struct {
	jobs:   []Glyph_Miss_Job,
	cursor: ^int,
	wg:     ^sync.Wait_Group,
}

@(private)
glyph_miss_worker_proc :: proc(task: thread.Task) {
	arg := (^Glyph_Miss_Worker_Arg)(task.data)
	defer sync.wait_group_done(arg.wg)
	heap := runtime.heap_allocator()
	local_arena: virtual.Arena
	has_arena := virtual.arena_init_growing(&local_arena, 64 * mem.Kilobyte) == nil
	defer if has_arena {
		virtual.arena_destroy(&local_arena)
	}
	scratch_alloc := virtual.arena_allocator(&local_arena) if has_arena else heap
	for {
		idx := sync.atomic_add(arg.cursor, 1)
		if idx >= len(arg.jobs) {
			break
		}
		j := &arg.jobs[idx]
		j.out, j.ok = rasterize_single_glyph_mask(j.path, j.ctm, j.rule, j.flatness, j.key.sub_x, j.key.sub_y, heap, scratch_alloc)
		if has_arena {
			virtual.arena_free_all(&local_arena)
		}
	}
}

@(private)
build_page_glyph_plan :: proc(hot: ^Hot_Cmd_SoA, cold: ^Cold_Cmd_Payloads, n_threads: int) -> Page_Glyph_Plan {
	plan := Page_Glyph_Plan{}
	if hot == nil || cold == nil || hot.count < 16 {
		return plan
	}

	// Quick count of small non-rect Fill_Path commands (typical glyphs)
	n_candidates := 0
	for i in 0..<hot.count {
		if hot.kinds[i] != .Fill_Path || hot_flag_has(hot.flags[i], .Is_Rect) {
			continue
		}
		bb := hot.bboxes[i]
		bw := bb.x1 - bb.x0
		bh := bb.y1 - bb.y0
		if bw <= 0.0 || bh <= 0.0 || bw > f64(GLYPH_MAX_DIM - 2) || bh > f64(GLYPH_MAX_DIM - 2) {
			continue
		}
		draw := &cold.draws[hot.payload_ids[i]]
		nv := len(draw.path.verbs)
		if nv >= 3 && nv <= GLYPH_MAX_VERBS && draw.color.a > 0.0 {
			n_candidates += 1
		}
	}
	if n_candidates < 16 {
		return plan
	}

	Path_Id :: struct {
		ptr: rawptr,
		nv:  int,
		np:  int,
	}
	Path_Info :: struct {
		hash:  u64,
		count: int,
	}

	path_map := make(map[Path_Id]Path_Info, 128, context.allocator)
	defer delete(path_map)

	// Pass 1: deduplicate shared path slices and count per-page reuse (zero hashing yet!)
	has_repeated := false
	for i in 0..<hot.count {
		if hot.kinds[i] != .Fill_Path || hot_flag_has(hot.flags[i], .Is_Rect) {
			continue
		}
		bb := hot.bboxes[i]
		bw := bb.x1 - bb.x0
		bh := bb.y1 - bb.y0
		if bw <= 0.0 || bh <= 0.0 || bw > f64(GLYPH_MAX_DIM - 2) || bh > f64(GLYPH_MAX_DIM - 2) {
			continue
		}
		draw := &cold.draws[hot.payload_ids[i]]
		nv := len(draw.path.verbs)
		if nv < 3 || nv > GLYPH_MAX_VERBS || draw.color.a <= 0.0 {
			continue
		}
		pid := Path_Id{ptr = raw_data(draw.path.verbs), nv = nv, np = len(draw.path.points)}
		if info, ok := &path_map[pid]; ok {
			info.count += 1
			has_repeated = true
		} else {
			path_map[pid] = Path_Info{hash = 0, count = 1}
		}
	}

	sync.rw_mutex_shared_lock(&g_glyph_cache.rw)
	cache_ready := g_glyph_cache.inited && len(g_glyph_cache.entries) > 0
	if !has_repeated && !cache_ready {
		sync.rw_mutex_shared_unlock(&g_glyph_cache.rw)
		return {}
	}

	// Pass 2: lookup keys in global cache under shared lock, collect misses for repeated paths
	cmd_slot := make([]i32, hot.count, context.allocator)
	for &s in cmd_slot {
		s = -1
	}

	page_key_to_slot := make(map[Glyph_Mask_Key]i32, 256, context.allocator)
	defer delete(page_key_to_slot)
	page_masks := make([dynamic]Glyph_Mask_Entry, 0, 256, context.allocator)
	misses := make([dynamic]Glyph_Miss_Job, 0, 128, context.allocator)
	defer delete(misses)
	miss_slot_idx := make([dynamic]i32, 0, 128, context.allocator)
	defer delete(miss_slot_idx)

	for i in 0..<hot.count {
		if hot.kinds[i] != .Fill_Path || hot_flag_has(hot.flags[i], .Is_Rect) {
			continue
		}
		bb := hot.bboxes[i]
		bw := bb.x1 - bb.x0
		bh := bb.y1 - bb.y0
		if bw <= 0.0 || bh <= 0.0 || bw > f64(GLYPH_MAX_DIM - 2) || bh > f64(GLYPH_MAX_DIM - 2) {
			continue
		}
		draw := &cold.draws[hot.payload_ids[i]]
		nv := len(draw.path.verbs)
		if nv < 3 || nv > GLYPH_MAX_VERBS || draw.color.a <= 0.0 {
			continue
		}
		pid := Path_Id{ptr = raw_data(draw.path.verbs), nv = nv, np = len(draw.path.points)}
		pinfo, pok := &path_map[pid]
		if !pok {
			continue
		}
		if pinfo.count < 2 && !cache_ready {
			continue
		}
		if pinfo.hash == 0 {
			pinfo.hash = fnv1a_path_hash(draw.path)
			if pinfo.hash == 0 { pinfo.hash = 1 }
		}
		ctm := cold.ctms[hot.ctm_ids[i]]
		fx := ctm.e - math.floor(ctm.e)
		fy := ctm.f - math.floor(ctm.f)
		sx := u8(clamp(int(fx * f64(GLYPH_SUBPX_N)), 0, GLYPH_SUBPX_N - 1))
		sy := u8(clamp(int(fy * f64(GLYPH_SUBPX_N)), 0, GLYPH_SUBPX_N - 1))
		key := Glyph_Mask_Key{
			path_hash = pinfo.hash,
			a_bits    = transmute(u32)f32(ctm.a),
			b_bits    = transmute(u32)f32(ctm.b),
			c_bits    = transmute(u32)f32(ctm.c),
			d_bits    = transmute(u32)f32(ctm.d),
			rule      = draw.rule,
			sub_x     = sx,
			sub_y     = sy,
		}
		if slot, ok := page_key_to_slot[key]; ok {
			cmd_slot[i] = slot
			continue
		}
		if cache_ready {
			if hit, found := g_glyph_cache.entries[key]; found {
				slot := i32(len(page_masks))
				append(&page_masks, hit)
				page_key_to_slot[key] = slot
				cmd_slot[i] = slot
				continue
			}
		}
		// Only rasterize & cache misses for paths that appear >= 2 times on this page
		// (so single-use non-glyph shapes never pollute the cache).
		if pinfo.count >= 2 {
			slot := i32(len(page_masks))
			append(&page_masks, Glyph_Mask_Entry{})
			page_key_to_slot[key] = slot
			cmd_slot[i] = slot
			append(&misses, Glyph_Miss_Job{
				key      = key,
				path     = draw.path,
				ctm      = ctm,
				rule     = draw.rule,
				flatness = draw.flatness,
			})
			append(&miss_slot_idx, slot)
		}
	}

	if len(misses) == 0 {
		if len(page_masks) == 0 {
			sync.rw_mutex_shared_unlock(&g_glyph_cache.rw)
			delete(cmd_slot)
			delete(page_masks)
			return {}
		}
		return Page_Glyph_Plan{
			cmd_slot = cmd_slot,
			masks    = page_masks[:],
			locked   = true,
		}
	}

	// Release shared lock before rasterizing misses and updating global cache
	sync.rw_mutex_shared_unlock(&g_glyph_cache.rw)

	// Rasterize misses (in parallel across persistent pool when >= 16 misses)
	heap := runtime.heap_allocator()
	if len(misses) >= 16 && n_threads > 1 && sync.mutex_try_lock(&g_band_pool.mu) {
		ok_p := ensure_persistent_pool()
		if ok_p {
			nw := min(n_threads, min(len(misses), len(g_band_pool.workers)))
			cursor := 0
			wg: sync.Wait_Group
			sync.wait_group_add(&wg, nw)
			wargs := make([]Glyph_Miss_Worker_Arg, nw, heap)
			for wi in 0..<nw {
				wargs[wi] = Glyph_Miss_Worker_Arg{jobs = misses[:], cursor = &cursor, wg = &wg}
				thread.pool_add_task(&g_band_pool.pool, heap, glyph_miss_worker_proc, &wargs[wi], wi)
			}
			for task in thread.pool_pop_waiting(&g_band_pool.pool) {
				thread.pool_do_work(&g_band_pool.pool, task)
			}
			sync.wait_group_wait(&wg)
			done_cnt := 0
			for done_cnt < nw {
				if _, ok_d := thread.pool_pop_done(&g_band_pool.pool); ok_d {
					done_cnt += 1
				} else {
					thread.yield()
				}
			}
			delete(wargs, heap)
			sync.mutex_unlock(&g_band_pool.mu)
		} else {
			sync.mutex_unlock(&g_band_pool.mu)
			for &j in misses {
				j.out, j.ok = rasterize_single_glyph_mask(j.path, j.ctm, j.rule, j.flatness, j.key.sub_x, j.key.sub_y, heap)
			}
		}
	} else {
		for &j in misses {
			j.out, j.ok = rasterize_single_glyph_mask(j.path, j.ctm, j.rule, j.flatness, j.key.sub_x, j.key.sub_y, heap)
		}
	}

	// Insert newly rasterized masks into global cache under exclusive lock
	sync.rw_mutex_lock(&g_glyph_cache.rw)
	if !g_glyph_cache.inited {
		g_glyph_cache.entries = make(map[Glyph_Mask_Key]Glyph_Mask_Entry, 512, heap)
		g_glyph_cache.inited = true
	}
	if len(g_glyph_cache.entries) + len(misses) > GLYPH_CACHE_CAP || g_glyph_cache.total_bytes > GLYPH_CACHE_BYTES {
		for _, ent in g_glyph_cache.entries {
			delete(ent.alpha, heap)
		}
		clear(&g_glyph_cache.entries)
		g_glyph_cache.total_bytes = 0
	}
	for mi in 0..<len(misses) {
		j := &misses[mi]
		slot := miss_slot_idx[mi]
		if !j.ok {
			// Mark invalid so band workers fall back to normal vector rasterization
			page_masks[slot] = Glyph_Mask_Entry{w = -1}
			continue
		}
		if existing, exists := g_glyph_cache.entries[j.key]; exists {
			delete(j.out.alpha, heap)
			page_masks[slot] = existing
		} else {
			g_glyph_cache.entries[j.key] = j.out
			g_glyph_cache.total_bytes += len(j.out.alpha)
			page_masks[slot] = j.out
		}
	}
	sync.rw_mutex_unlock(&g_glyph_cache.rw)

	// Re-acquire shared lock for the duration of band rendering
	sync.rw_mutex_shared_lock(&g_glyph_cache.rw)
	// Refresh any pre-existing hits in case eviction happened while unlocked
	for key, slot in page_key_to_slot {
		if ent, ok := g_glyph_cache.entries[key]; ok {
			page_masks[slot] = ent
		} else {
			page_masks[slot] = Glyph_Mask_Entry{w = -1}
		}
	}

	return Page_Glyph_Plan{
		cmd_slot = cmd_slot,
		masks    = page_masks[:],
		locked   = true,
	}
}

// composite_glyph_mask_rgba8 blits a cached u8 alpha glyph mask directly into an RGBA8 framebuffer.
@(private)
composite_glyph_mask_rgba8 :: proc(
	fb: ^Framebuffer,
	band_y0_i: int,
	mask: Glyph_Mask_Entry,
	base_x, base_y: int,
	draw_win: Surf_Window,
	clip: ^Band_Clip_State,
	color: gfx.RGBA_F64,
	repeat_count: int = 1,
) -> bool {
	if mask.w < 0 {
		return false
	}
	if mask.w == 0 || mask.h == 0 || len(mask.alpha) == 0 {
		return true
	}
	// Fall back for unusual repeat counts or complex clips
	if repeat_count > 1 || (clip != nil && clip.kind != .Unclipped) {
		return false
	}

	gx0 := base_x + int(mask.ox)
	gy0 := base_y + int(mask.oy) - band_y0_i
	gx1 := gx0 + int(mask.w)
	gy1 := gy0 + int(mask.h)

	x0 := max(gx0, draw_win.x0)
	y0 := max(gy0, draw_win.y0)
	x1 := min(gx1, draw_win.x1)
	y1 := min(gy1, draw_win.y1)
	if x0 >= x1 || y0 >= y1 {
		return true
	}

	sr := u32(clamp(int(color.r * 255.0 + 0.5), 0, 255))
	sg := u32(clamp(int(color.g * 255.0 + 0.5), 0, 255))
	sb := u32(clamp(int(color.b * 255.0 + 0.5), 0, 255))
	sa := color.a
	opaque_src := sa >= 0.999999
	solid_px := pack_opaque_rgba8(color.r, color.g, color.b)
	sa_u32 := u32(clamp(int(sa * 255.0 + 0.5), 0, 255))

	mw := int(mask.w)
	sx_off := x0 - gx0
	w_span := x1 - x0

	#no_bounds_check for row in y0..<y1 {
		src_row := mask.alpha[(row - gy0) * mw + sx_off:]
		dst_off := (band_y0_i + row) * fb.stride + x0 * 4
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + w_span * 4]))
		if opaque_src {
			for i in 0..<w_span {
				a := u32(src_row[i])
				if a == 0 {
					continue
				}
				if a == 255 {
					dst_u32[i] = solid_px
				} else {
					dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, a)
				}
			}
		} else {
			for i in 0..<w_span {
				a := u32(src_row[i])
				if a == 0 {
					continue
				}
				ia := (a * sa_u32 + 127) / 255
				if ia >= 255 {
					dst_u32[i] = solid_px
				} else if ia > 0 {
					dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
				}
			}
		}
	}
	return true
}

// fill_cov_window_from_glyph_mask unpacks a cached u8 glyph mask into cov_buf for the general
// Band_Surface compositing path (transparency, blend modes, clips, soft masks, groups).
@(private)
fill_cov_window_from_glyph_mask :: proc(
	mask: Glyph_Mask_Entry,
	base_x, base_y, band_y0_i: int,
	draw_win: Surf_Window,
	cov_buf: []f32,
) -> (ok: bool, non_empty: bool) {
	if mask.w < 0 {
		return false, false
	}
	if mask.w == 0 || mask.h == 0 || len(mask.alpha) == 0 {
		return true, false
	}
	dw := draw_win.x1 - draw_win.x0
	dh := draw_win.y1 - draw_win.y0
	if dw <= 0 || dh <= 0 {
		return true, false
	}
	mem.zero_slice(cov_buf[:dw * dh])

	gx0 := base_x + int(mask.ox)
	gy0 := base_y + int(mask.oy) - band_y0_i
	gx1 := gx0 + int(mask.w)
	gy1 := gy0 + int(mask.h)

	x0 := max(gx0, draw_win.x0)
	y0 := max(gy0, draw_win.y0)
	x1 := min(gx1, draw_win.x1)
	y1 := min(gy1, draw_win.y1)
	if x0 >= x1 || y0 >= y1 {
		return true, false
	}

	mw := int(mask.w)
	sx_off := x0 - gx0
	dx_off := x0 - draw_win.x0
	w_span := x1 - x0
	inv255 :: f32(1.0 / 255.0)
	#no_bounds_check for row in y0..<y1 {
		src_row := mask.alpha[(row - gy0) * mw + sx_off:]
		dst_row := cov_buf[(row - draw_win.y0) * dw + dx_off:]
		for i in 0..<w_span {
			a := src_row[i]
			if a != 0 {
				dst_row[i] = f32(a) * inv255
			}
		}
	}
	return true, true
}
