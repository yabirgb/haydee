package haydee_raster

import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:simd"
import gfx "../gfx"

STRIP_TILE_W :: 8
STRIP_SOLID_MIN_RUN :: 2

Surf_Window :: struct {
	x0: int,
	y0: int,
	x1: int,
	y1: int,
}

@(private)
surf_window_intersect :: #force_inline proc "contextless" (a, b: Surf_Window) -> Surf_Window {
	return Surf_Window{
		x0 = max(a.x0, b.x0),
		y0 = max(a.y0, b.y0),
		x1 = min(a.x1, b.x1),
		y1 = min(a.y1, b.y1),
	}
}

@(private)
surf_window_empty :: #force_inline proc "contextless" (w: Surf_Window) -> bool {
	return w.x1 <= w.x0 || w.y1 <= w.y0
}

Strip_Kind :: enum u8 {
	Empty = 0,
	Solid = 1,
	Alpha = 2,
}

Sparse_Strip_Run :: struct {
	row:       i32,
	x0:        i32,
	x1:        i32,
	kind:      Strip_Kind,
	solid_cov: f32,
	alpha_off: i32,
}

Sparse_Strip_Band :: struct {
	win:         Surf_Window,
	row_start:   []i32,
	row_end:     []i32,
	runs:        #soa[dynamic]Sparse_Strip_Run,
	alpha_pool:  [dynamic]f32,
	row_scratch: []f32,
	sm_scratch:  []f32,
	allocator:   mem.Allocator,
}

sparse_strip_band_init :: proc(sb: ^Sparse_Strip_Band, max_w, max_h: int, allocator := context.allocator) {
	w := max(max_w, 1)
	h := max(max_h, 1)
	sb^ = Sparse_Strip_Band{
		row_start   = make([]i32, h, allocator),
		row_end     = make([]i32, h, allocator),
		runs        = make(#soa[dynamic]Sparse_Strip_Run, 0, max(h * 4, 64), allocator),
		alpha_pool  = make([dynamic]f32, 0, max(w * 4, 256), allocator),
		row_scratch = make([]f32, w, allocator),
		sm_scratch  = make([]f32, w, allocator),
		allocator   = allocator,
	}
}

sparse_strip_band_destroy :: proc(sb: ^Sparse_Strip_Band) {
	if sb == nil {
		return
	}
	delete(sb.row_start, sb.allocator)
	delete(sb.row_end, sb.allocator)
	delete(sb.runs)
	delete(sb.alpha_pool)
	delete(sb.row_scratch, sb.allocator)
	delete(sb.sm_scratch, sb.allocator)
	sb^ = {}
}

@(private)
sparse_strip_reset_window :: proc(sb: ^Sparse_Strip_Band, win: Surf_Window) {
	sb.win = win
	h := win.y1 - win.y0
	if h > len(sb.row_start) {
		delete(sb.row_start, sb.allocator)
		delete(sb.row_end, sb.allocator)
		sb.row_start = make([]i32, h, sb.allocator)
		sb.row_end = make([]i32, h, sb.allocator)
	}
	w := win.x1 - win.x0
	if w > len(sb.row_scratch) {
		delete(sb.row_scratch, sb.allocator)
		sb.row_scratch = make([]f32, w, sb.allocator)
	}
	if w > len(sb.sm_scratch) {
		delete(sb.sm_scratch, sb.allocator)
		sb.sm_scratch = make([]f32, w, sb.allocator)
	}
	for r in 0..<h {
		sb.row_start[r] = 0
		sb.row_end[r] = 0
	}
	clear(&sb.runs)
	clear(&sb.alpha_pool)
}

@(private)
sparse_emit_solid_run :: proc(sb: ^Sparse_Strip_Band, row, x0, x1: int, cov: f32) {
	if x1 <= x0 || cov <= 0.0 {
		return
	}
	c := min(cov, 1.0)
	// Coalesce with preceding Solid run on the same row if identical coverage
	if len(sb.runs) > 0 {
		last := len(sb.runs) - 1
		if int(sb.runs.row[last]) == row && sb.runs.kind[last] == .Solid && int(sb.runs.x1[last]) == x0 && abs(sb.runs.solid_cov[last] - c) <= 1e-6 {
			sb.runs.x1[last] = i32(x1)
			return
		}
	}
	append(&sb.runs, Sparse_Strip_Run{
		row       = i32(row),
		x0        = i32(x0),
		x1        = i32(x1),
		kind      = .Solid,
		solid_cov = c,
	})
}

@(private)
sparse_emit_alpha_run :: proc(sb: ^Sparse_Strip_Band, row, x0: int, vals: []f32) {
	n := len(vals)
	if n <= 0 {
		return
	}
	// If the run is uniform across all pixels and >= STRIP_SOLID_MIN_RUN, store as .Solid
	if n >= STRIP_SOLID_MIN_RUN {
		v0 := vals[0]
		uniform := true
		for i in 1..<n {
			if abs(vals[i] - v0) > 1e-6 {
				uniform = false
				break
			}
		}
		if uniform {
			sparse_emit_solid_run(sb, row, x0, x0 + n, v0)
			return
		}
	}
	off := i32(len(sb.alpha_pool))
	append(&sb.alpha_pool, ..vals)
	append(&sb.runs, Sparse_Strip_Run{
		row       = i32(row),
		x0        = i32(x0),
		x1        = i32(x0 + n),
		kind      = .Alpha,
		alpha_off = off,
	})
}

// sparse_strips_from_rect encodes an axis-aligned rectangle [rx0, ry0, rx1, ry1) in band
// coordinates directly into coalesced .Solid / .Alpha runs clipped by `win` and `clip`,
// skipping edge flattening and per-pixel scanline loops.
sparse_strips_from_rect :: proc(
	sb: ^Sparse_Strip_Band,
	rx0, ry0, rx1, ry1: f64,
	win: Surf_Window,
	clip: ^Band_Clip_State,
	cov_scale := 1.0,
) {
	eff_rx0, eff_ry0, eff_rx1, eff_ry1 := rx0, ry0, rx1, ry1
	exact_clipped := false
	if clip != nil {
		if clip.kind == .Empty {
			sparse_strip_reset_window(sb, Surf_Window{})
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
	if eff_rx1 <= eff_rx0 || eff_ry1 <= eff_ry0 || cov_scale <= 0.0 || surf_window_empty(win) {
		sparse_strip_reset_window(sb, Surf_Window{})
		return
	}

	ix0 := max(int(math.floor(eff_rx0)), win.x0)
	ix1 := min(int(math.ceil(eff_rx1)), win.x1)
	iy0 := max(int(math.floor(eff_ry0)), win.y0)
	iy1 := min(int(math.ceil(eff_ry1)), win.y1)
	eff_win := Surf_Window{ix0, iy0, ix1, iy1}
	sparse_strip_reset_window(sb, eff_win)
	if surf_window_empty(eff_win) {
		return
	}

	w := ix1 - ix0
	if w > len(sb.row_scratch) {
		delete(sb.row_scratch, sb.allocator)
		sb.row_scratch = make([]f32, w, sb.allocator)
	}
	scale_f := gfx.clamp01(cov_scale)

	mid_x0 := max(int(math.ceil(eff_rx0)), ix0)
	mid_x1 := min(int(math.floor(eff_rx1)), ix1)

	for row in iy0..<iy1 {
		lrow := row - iy0
		start_idx := i32(len(sb.runs))
		y_cov := gfx.clamp01(min(eff_ry1, f64(row + 1)) - max(eff_ry0, f64(row))) * scale_f
		if y_cov <= 0.0 {
			sb.row_start[lrow] = start_idx
			sb.row_end[lrow] = start_idx
			continue
		}
		yc32 := f32(y_cov)

		if clip == nil || clip.kind == .Unclipped || exact_clipped {
			if ix0 < mid_x0 && ix0 < ix1 {
				xc := gfx.clamp01(min(eff_rx1, f64(ix0 + 1)) - max(eff_rx0, f64(ix0)))
				v := f32(xc * y_cov)
				if v > 0.0 {
					sparse_emit_alpha_run(sb, row, ix0, {v})
				}
			}
			if mid_x1 > mid_x0 {
				sparse_emit_solid_run(sb, row, mid_x0, mid_x1, yc32)
			}
			if ix1 > mid_x1 && ix1 - 1 >= mid_x0 {
				rx_last := ix1 - 1
				xc := gfx.clamp01(min(eff_rx1, f64(rx_last + 1)) - max(eff_rx0, f64(rx_last)))
				v := f32(xc * y_cov)
				if v > 0.0 {
					sparse_emit_alpha_run(sb, row, rx_last, {v})
				}
			}
		} else {
			spans := band_clip_active_row(clip, row)
			if len(spans) > 0 {
				for sp in spans {
					s0 := max(int(sp.x0), ix0)
					s1 := min(int(sp.x1), ix1)
					if s1 <= s0 {
						continue
					}
					clip_c := clip_mask_coverage(sp.mask)
					if clip_c <= 0.0 {
						continue
					}
					// Left fractional edge overlapping this clip span
					if s0 < mid_x0 {
						e1 := min(s1, mid_x0)
						for px in s0..<e1 {
							xc := gfx.clamp01(min(eff_rx1, f64(px + 1)) - max(eff_rx0, f64(px)))
							v := f32(xc * y_cov) * clip_c
							if v > 0.0 {
								sparse_emit_alpha_run(sb, row, px, {v})
							}
						}
					}
					// Solid interior overlapping this clip span
					m0 := max(s0, mid_x0)
					m1 := min(s1, mid_x1)
					if m1 > m0 {
						sparse_emit_solid_run(sb, row, m0, m1, yc32 * clip_c)
					}
					// Right fractional edge overlapping this clip span
					if s1 > mid_x1 {
						e0 := max(s0, mid_x1)
						for px in e0..<s1 {
							xc := gfx.clamp01(min(eff_rx1, f64(px + 1)) - max(eff_rx0, f64(px)))
							v := f32(xc * y_cov) * clip_c
							if v > 0.0 {
								sparse_emit_alpha_run(sb, row, px, {v})
							}
						}
					}
				}
			}
		}

		sb.row_start[lrow] = start_idx
		sb.row_end[lrow] = i32(len(sb.runs))
	}
}

// sparse_strips_from_cov_window masks dense coverage `cov_win` by `clip` strictly inside `win`
// and packs active pixels into .Solid and .Alpha sparse runs.
sparse_strips_from_cov_window :: proc(
	sb: ^Sparse_Strip_Band,
	cov_win: []f32,
	win: Surf_Window,
	clip: ^Band_Clip_State,
) {
	sparse_strip_reset_window(sb, win)
	if surf_window_empty(win) || (clip != nil && clip.kind == .Empty) {
		return
	}
	vw := win.x1 - win.x0
	vh := win.y1 - win.y0
	if len(cov_win) < vw * vh {
		return
	}

	for row in win.y0..<win.y1 {
		lrow := row - win.y0
		row_cov := cov_win[lrow * vw : (lrow + 1) * vw]
		if clip != nil && clip.kind != .Unclipped {
			band_clip_mask_row_window(clip, row, win.x0, win.x1, row_cov)
		}

		start_idx := i32(len(sb.runs))
		px := 0
		for px < vw {
			c := row_cov[px]
			if c <= 0.0 {
				px += 1
				continue
			}
			// Check for uniform run (solid or constant fractional coverage >= STRIP_SOLID_MIN_RUN)
			run_end := px + 1
			if c >= 0.999999 {
				for run_end < vw && row_cov[run_end] >= 0.999999 {
					run_end += 1
				}
				if run_end - px >= STRIP_SOLID_MIN_RUN {
					sparse_emit_solid_run(sb, row, win.x0 + px, win.x0 + run_end, 1.0)
					px = run_end
					continue
				}
			} else {
				for run_end < vw && abs(row_cov[run_end] - c) <= 1e-6 {
					run_end += 1
				}
				if run_end - px >= STRIP_SOLID_MIN_RUN {
					sparse_emit_solid_run(sb, row, win.x0 + px, win.x0 + run_end, c)
					px = run_end
					continue
				}
			}

			// Collect contiguous non-zero mixed AA pixels until gap or solid run
			alpha_end := px + 1
			for alpha_end < vw && row_cov[alpha_end] > 0.0 {
				if alpha_end + 1 < vw && row_cov[alpha_end] >= 0.999999 && row_cov[alpha_end + 1] >= 0.999999 {
					break
				}
				alpha_end += 1
			}
			sparse_emit_alpha_run(sb, row, win.x0 + px, row_cov[px:alpha_end])
			px = alpha_end
		}

		sb.row_start[lrow] = start_idx
		sb.row_end[lrow] = i32(len(sb.runs))
	}
}

// SMask_Ref provides ref-counted, tight-window pooled storage for nested/chained SMasks.
SMask_Ref :: struct {
	ref_cnt:     int,
	win:         Surf_Window,
	outside_val: f32,
	const_only:  bool,
	data:        []f32,
	backing:     []f32,
}

@(private)
smask_ref_sample :: #force_inline proc "contextless" (r: ^SMask_Ref, x, y: int) -> f32 {
	if r == nil {
		return 1.0
	}
	if r.const_only || x < r.win.x0 || x >= r.win.x1 || y < r.win.y0 || y >= r.win.y1 {
		return r.outside_val
	}
	w := r.win.x1 - r.win.x0
	return r.data[(y - r.win.y0) * w + (x - r.win.x0)]
}

@(private)
smask_ref_fill_row :: proc "contextless" (r: ^SMask_Ref, row, x0, x1: int, out: []f32) {
	span := x1 - x0
	if span <= 0 || len(out) < span {
		return
	}
	if r == nil {
		for i in 0..<span {
			out[i] = 1.0
		}
		return
	}
	if r.const_only || row < r.win.y0 || row >= r.win.y1 || x1 <= r.win.x0 || x0 >= r.win.x1 {
		v := r.outside_val
		for i in 0..<span {
			out[i] = v
		}
		return
	}
	in_x0 := max(x0, r.win.x0)
	in_x1 := min(x1, r.win.x1)
	ov := r.outside_val
	for x in x0..<in_x0 {
		out[x - x0] = ov
	}
	w := r.win.x1 - r.win.x0
	src_off := (row - r.win.y0) * w + (in_x0 - r.win.x0)
	copy(out[in_x0 - x0 : in_x1 - x0], r.data[src_off : src_off + (in_x1 - in_x0)])
	for x in in_x1..<x1 {
		out[x - x0] = ov
	}
}

// composite_sparse_strips_onto_surf composites Sparse_Strip_Band runs directly onto `surf`,
// skipping empty pixels and using SIMD direct stores for solid opaque runs.
sparse_composite_strips_onto_surf :: proc(
	sb: ^Sparse_Strip_Band,
	surf: ^Band_Surface,
	surf_win: Surf_Window,
	smask_ref: ^SMask_Ref,
	src_rgba: gfx.RGBA_F64,
	alpha_is_shape: bool,
	blend_mode: gfx.Blend_Mode,
) {
	if sb == nil || surf == nil || surf_window_empty(sb.win) || surf_window_empty(surf_win) {
		return
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 && (!surf.knockout || alpha_is_shape) {
		return
	}
	if smask_ref != nil && smask_ref.const_only && smask_ref.outside_val <= 0.0 && (!surf.knockout || alpha_is_shape) {
		return
	}

	surf_w := surf_win.x1 - surf_win.x0
	surf_h := surf_win.y1 - surf_win.y0
	src_r := f32(gfx.clamp01(src_rgba.r))
	src_g := f32(gfx.clamp01(src_rgba.g))
	src_b := f32(gfx.clamp01(src_rgba.b))
	src_unit := simd.f32x4{src_r, src_g, src_b, 1.0}
	obj_a32 := f32(obj_alpha)
	fast_normal := !surf.knockout && (blend_mode == .Normal || blend_mode == .Compatible)
	has_shape_buf := surf.track_shape && len(surf.group_shape) >= surf_w * surf_h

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
		const_sm := f32(1.0)
		if smask_ref != nil && !has_var_smask {
			const_sm = smask_ref.outside_val
			if const_sm <= 0.0 && (!surf.knockout || alpha_is_shape) {
				continue
			}
		}

		for r_idx in rs..<re {
			rx0_raw := int(sb.runs.x0[r_idx])
			rx1_raw := int(sb.runs.x1[r_idx])
			rx0 := max(rx0_raw, surf_win.x0)
			rx1 := min(rx1_raw, surf_win.x1)
			if rx1 <= rx0 {
				continue
			}
			span := rx1 - rx0
			lx0 := rx0 - surf_win.x0

			if sb.runs.kind[r_idx] == .Solid {
				scov := sb.runs.solid_cov[r_idx]
				if fast_normal && !has_var_smask {
					a_eff := scov * obj_a32 * const_sm
					if has_shape_buf {
						sh := min(a_eff if alpha_is_shape else scov, 1.0)
						gs_row := surf.group_shape[s_base + lx0 : s_base + lx0 + span]
						for i in 0..<span {
							gs_row[i] = gs_row[i] + sh - gs_row[i] * sh
						}
					}
					if a_eff <= 0.0 {
						continue
					}
					dst_row := surf.pixels[s_base + lx0 : s_base + lx0 + span]
					ga_row  := surf.group_alpha[s_base + lx0 : s_base + lx0 + span]
					if a_eff >= 0.999999 {
						solid_px := gfx.RGBA_F32{src_r, src_g, src_b, 1.0}
						for i in 0..<span {
							dst_row[i] = solid_px
							ga_row[i] = 1.0
						}
					} else {
						src_pm := src_unit * simd.f32x4{a_eff, a_eff, a_eff, a_eff}
						inv_a := 1.0 - a_eff
						for i in 0..<span {
							dst_row[i] = simd_blend_normal_premul_pixel(dst_row[i], src_pm, inv_a)
							ag := ga_row[i]
							ga_row[i] = ag + a_eff - ag * a_eff
						}
					}
					continue
				}

				if span > len(sb.row_scratch) {
					delete(sb.row_scratch, sb.allocator)
					sb.row_scratch = make([]f32, span, sb.allocator)
				}
				for i in 0..<span {
					sb.row_scratch[i] = scov
				}
				sm_row: []f32 = nil
				if smask_ref != nil {
					if span > len(sb.sm_scratch) {
						delete(sb.sm_scratch, sb.allocator)
						sb.sm_scratch = make([]f32, span, sb.allocator)
					}
					sm_slice := sb.sm_scratch[:span]
					smask_ref_fill_row(smask_ref, row, rx0, rx1, sm_slice)
					sm_row = sm_slice
				}
				composite_coverage_row_win(surf, surf_win.x0, surf_win.y0, surf_w, row, rx0, rx1, sb.row_scratch[:span], sm_row, src_rgba, alpha_is_shape, blend_mode)
			} else {
				off := int(sb.runs.alpha_off[r_idx]) + (rx0 - rx0_raw)
				vals := sb.alpha_pool[off : off + span]
				if smask_ref == nil {
					composite_coverage_row_win(surf, surf_win.x0, surf_win.y0, surf_w, row, rx0, rx1, vals, nil, src_rgba, alpha_is_shape, blend_mode)
				} else if !has_var_smask {
					if span > len(sb.row_scratch) {
						delete(sb.row_scratch, sb.allocator)
						sb.row_scratch = make([]f32, span, sb.allocator)
					}
					if surf.knockout && !alpha_is_shape {
						for i in 0..<span {
							sb.row_scratch[i] = const_sm
						}
						composite_coverage_row_win(surf, surf_win.x0, surf_win.y0, surf_w, row, rx0, rx1, vals, sb.row_scratch[:span], src_rgba, alpha_is_shape, blend_mode)
					} else {
						for i in 0..<span {
							sb.row_scratch[i] = vals[i] * const_sm
						}
						composite_coverage_row_win(surf, surf_win.x0, surf_win.y0, surf_w, row, rx0, rx1, sb.row_scratch[:span], nil, src_rgba, alpha_is_shape, blend_mode)
					}
				} else {
					if span > len(sb.sm_scratch) {
						delete(sb.sm_scratch, sb.allocator)
						sb.sm_scratch = make([]f32, span, sb.allocator)
					}
					sm_slice := sb.sm_scratch[:span]
					smask_ref_fill_row(smask_ref, row, rx0, rx1, sm_slice)
					composite_coverage_row_win(surf, surf_win.x0, surf_win.y0, surf_w, row, rx0, rx1, vals, sm_slice, src_rgba, alpha_is_shape, blend_mode)
				}
			}
		}
	}
}

@(private)
Pool_Surf_Slot :: struct {
	pixels:           []gfx.RGBA_F32,
	group_alpha:      []f32,
	initial_backdrop: []gfx.RGBA_F32,
	group_shape:      []f32,
}

@(private)
Pooled_Surface :: struct {
	surf:      Band_Surface,
	backing:   Pool_Surf_Slot,
	win:       Surf_Window,
	smask_ref: ^SMask_Ref,
	from_pool: bool,
}

// Band_Resource_Pool recycles Band_Surface, SMask_Ref, and Band_Clip_State buffers across
// sequential/nested Begin_Group and Begin_SMask frames so 5,000+ groups use O(depth) RAM.
@(private)
Band_Resource_Pool :: struct {
	arena:           ^virtual.Arena,
	alloc:           mem.Allocator,
	free_surfs:      [dynamic]Pool_Surf_Slot,
	free_clips:      [dynamic]^Band_Clip_State,
	free_mask_bufs:  [dynamic][]f32,
	free_smask_refs: [dynamic]^SMask_Ref,
}

@(private)
band_pool_init :: proc(p: ^Band_Resource_Pool, arena: ^virtual.Arena) {
	alloc := virtual.arena_allocator(arena)
	p^ = Band_Resource_Pool{
		arena           = arena,
		alloc           = alloc,
		free_surfs      = make([dynamic]Pool_Surf_Slot, 0, 16, alloc),
		free_clips      = make([dynamic]^Band_Clip_State, 0, 8, alloc),
		free_mask_bufs  = make([dynamic][]f32, 0, 16, alloc),
		free_smask_refs = make([dynamic]^SMask_Ref, 0, 16, alloc),
	}
}

@(private)
band_pool_acquire_surface :: proc(
	p: ^Band_Resource_Pool,
	win: Surf_Window,
	isolated, knockout: bool,
	alpha: f64,
	blend_mode: gfx.Blend_Mode,
	track_shape := false,
	alpha_is_shape := false,
) -> (ps: Pooled_Surface, ok: bool) {
	w := win.x1 - win.x0
	h := win.y1 - win.y0
	n := w * h
	if n <= 0 {
		return {}, false
	}
	need_bd := !isolated || knockout

	best_idx := -1
	best_cap := max(int)
	for slot, i in p.free_surfs {
		if len(slot.pixels) >= n && len(slot.group_alpha) >= n {
			if len(slot.pixels) < best_cap {
				best_cap = len(slot.pixels)
				best_idx = i
			}
		}
	}

	slot: Pool_Surf_Slot
	if best_idx >= 0 {
		slot = p.free_surfs[best_idx]
		unordered_remove(&p.free_surfs, best_idx)
		if need_bd && len(slot.initial_backdrop) < n {
			bd, err_bd := make([]gfx.RGBA_F32, len(slot.pixels), p.alloc)
			if err_bd != nil {
				append(&p.free_surfs, slot)
				return {}, false
			}
			slot.initial_backdrop = bd
		}
		if track_shape && len(slot.group_shape) < n {
			gs, err_gs := make([]f32, len(slot.pixels), p.alloc)
			if err_gs != nil {
				append(&p.free_surfs, slot)
				return {}, false
			}
			slot.group_shape = gs
		}
	} else {
		px, e1 := make([]gfx.RGBA_F32, n, p.alloc)
		if e1 != nil { return {}, false }
		ga, e2 := make([]f32, n, p.alloc)
		if e2 != nil { return {}, false }
		bd: []gfx.RGBA_F32
		if need_bd {
			e3: mem.Allocator_Error
			bd, e3 = make([]gfx.RGBA_F32, n, p.alloc)
			if e3 != nil { return {}, false }
		}
		gs: []f32
		if track_shape {
			e4: mem.Allocator_Error
			gs, e4 = make([]f32, n, p.alloc)
			if e4 != nil { return {}, false }
		}
		slot = Pool_Surf_Slot{pixels = px, group_alpha = ga, initial_backdrop = bd, group_shape = gs}
	}

	px_sub := slot.pixels[:n]
	ga_sub := slot.group_alpha[:n]
	bd_sub: []gfx.RGBA_F32 = slot.initial_backdrop[:n] if need_bd else nil
	gs_sub: []f32 = slot.group_shape[:n] if track_shape else nil
	mem.zero_slice(ga_sub)
	if track_shape {
		mem.zero_slice(gs_sub)
	}
	if isolated {
		mem.zero_slice(px_sub)
		if need_bd {
			mem.zero_slice(bd_sub)
		}
	}

	return Pooled_Surface{
		surf = Band_Surface{
			pixels           = px_sub,
			group_alpha      = ga_sub,
			initial_backdrop = bd_sub,
			isolated         = isolated,
			knockout         = knockout,
			alpha            = f32(gfx.clamp01(alpha)),
			blend_mode       = blend_mode,
			group_shape      = gs_sub,
			track_shape      = track_shape,
			alpha_is_shape   = alpha_is_shape,
		},
		backing   = slot,
		win       = win,
		from_pool = true,
	}, true
}

@(private)
band_pool_release_surface :: proc(p: ^Band_Resource_Pool, ps: ^Pooled_Surface) {
	if p == nil || ps == nil || !ps.from_pool {
		return
	}
	append(&p.free_surfs, ps.backing)
	ps.from_pool = false
}

@(private)
band_pool_acquire_clip :: proc(p: ^Band_Resource_Pool, band_w, band_h: int) -> ^Band_Clip_State {
	for cs, i in p.free_clips {
		if cs.band_w == band_w && cs.band_h == band_h {
			unordered_remove(&p.free_clips, i)
			band_clip_reset(cs)
			return cs
		}
	}
	cs, _ := new(Band_Clip_State, p.alloc)
	band_clip_init(cs, band_w, band_h, p.alloc)
	return cs
}

@(private)
band_pool_release_clip :: proc(p: ^Band_Resource_Pool, cs: ^Band_Clip_State) {
	if p == nil || cs == nil {
		return
	}
	band_clip_reset(cs)
	append(&p.free_clips, cs)
}

@(private)
band_pool_retain_smask :: #force_inline proc "contextless" (ref: ^SMask_Ref) -> ^SMask_Ref {
	if ref != nil {
		ref.ref_cnt += 1
	}
	return ref
}

@(private)
band_pool_release_smask :: proc(p: ^Band_Resource_Pool, ref_ptr: ^^SMask_Ref) {
	if ref_ptr == nil || ref_ptr^ == nil {
		return
	}
	r := ref_ptr^
	ref_ptr^ = nil
	r.ref_cnt -= 1
	if r.ref_cnt > 0 || p == nil {
		return
	}
	if len(r.backing) > 0 {
		append(&p.free_mask_bufs, r.backing)
	}
	r^ = {}
	append(&p.free_smask_refs, r)
}

@(private)
band_pool_create_const_smask :: proc(p: ^Band_Resource_Pool, val: f32) -> ^SMask_Ref {
	ref: ^SMask_Ref
	if len(p.free_smask_refs) > 0 {
		ref = pop(&p.free_smask_refs)
	} else {
		ref, _ = new(SMask_Ref, p.alloc)
	}
	ref^ = SMask_Ref{
		ref_cnt     = 1,
		outside_val = val,
		const_only  = true,
	}
	return ref
}

@(private)
band_pool_evaluate_smask_win :: proc(
	p: ^Band_Resource_Pool,
	sm: gfx.Soft_Mask,
	sm_surf: ^Band_Surface,
	sm_win: Surf_Window,
) -> ^SMask_Ref {
	sm_copy := sm
	outside := f32(gfx.smask_eval_luminosity(&sm_copy, gfx.RGBA_F64{0, 0, 0, 0}))
	if surf_window_empty(sm_win) || sm_surf == nil {
		return band_pool_create_const_smask(p, outside)
	}

	w := sm_win.x1 - sm_win.x0
	h := sm_win.y1 - sm_win.y0
	n := w * h

	backing: []f32
	best_idx := -1
	best_cap := max(int)
	for buf, i in p.free_mask_bufs {
		if len(buf) >= n && len(buf) < best_cap {
			best_cap = len(buf)
			best_idx = i
		}
	}
	if best_idx >= 0 {
		backing = p.free_mask_bufs[best_idx]
		unordered_remove(&p.free_mask_bufs, best_idx)
	} else {
		backing, _ = make([]f32, n, p.alloc)
	}

	data := backing[:n]
	all_const := true
	for i in 0..<n {
		px := sm_surf.pixels[i]
		p64 := gfx.RGBA_F64{f64(px.r), f64(px.g), f64(px.b), f64(px.a)}
		v := f32(gfx.smask_eval_luminosity(&sm_copy, p64))
		data[i] = v
		if abs(v - outside) > 1e-6 {
			all_const = false
		}
	}
	if all_const {
		append(&p.free_mask_bufs, backing)
		return band_pool_create_const_smask(p, outside)
	}

	ref: ^SMask_Ref
	if len(p.free_smask_refs) > 0 {
		ref = pop(&p.free_smask_refs)
	} else {
		ref, _ = new(SMask_Ref, p.alloc)
	}
	ref^ = SMask_Ref{
		ref_cnt     = 1,
		win         = sm_win,
		outside_val = outside,
		const_only  = false,
		data        = data,
		backing     = backing,
	}
	return ref
}

// Subpixel_Conflation_Buf accumulates non-overlapping opaque subpixel geometries (e.g. 0.025x0.025
// rects in tinta_diminuta or 0.05px strips in imagenes_finas) with additive coverage union before
// one Porter-Duff Over flush onto the active surface, preventing (1 - a)^N background bleed.
@(private)
Subpixel_Conflation_Buf :: struct {
	pixels:     []gfx.RGBA_F32,
	band_w:     int,
	band_h:     int,
	active_win: Surf_Window,
	has_data:   bool,
	line_axis:  u8, // 0 = single/none, 1 = horiz strip, 2 = vert strip
	line_bb:    gfx.Rect_F64,
	prev_bb:    gfx.Rect_F64,
	alloc:      mem.Allocator,
}

@(private)
subpixel_conflate_disjoint :: #force_inline proc "contextless" (a, b: gfx.Rect_F64) -> bool {
	if gfx.rect_is_empty(a) || gfx.rect_is_empty(b) {
		return true
	}
	EPS :: 1e-6
	return a.x0 >= b.x1 - EPS || a.x1 <= b.x0 + EPS || a.y0 >= b.y1 - EPS || a.y1 <= b.y0 + EPS
}

@(private)
subpixel_conflate_ensure :: proc(cb: ^Subpixel_Conflation_Buf, band_w, band_h: int, alloc: mem.Allocator) -> bool {
	n := band_w * band_h
	if n <= 0 {
		return false
	}
	if len(cb.pixels) < n {
		buf, err := make([]gfx.RGBA_F32, n, alloc)
		if err != nil {
			return false
		}
		cb.pixels = buf
		cb.band_w = band_w
		cb.band_h = band_h
		cb.alloc = alloc
	}
	return true
}

@(private)
subpixel_conflate_flush :: proc(cb: ^Subpixel_Conflation_Buf, surf: ^Band_Surface, surf_win: Surf_Window) {
	if cb == nil {
		return
	}
	if !cb.has_data || surf == nil || surf_window_empty(cb.active_win) {
		cb.has_data = false
		cb.active_win = {}
		cb.line_bb = gfx.RECT_EMPTY
		cb.prev_bb = gfx.RECT_EMPTY
		return
	}
	w_win := surf_window_intersect(cb.active_win, surf_win)
	surf_w := surf_win.x1 - surf_win.x0
	has_shape := surf.track_shape && len(surf.group_shape) >= surf_w * (surf_win.y1 - surf_win.y0)

	for row in w_win.y0..<w_win.y1 {
		cb_off := row * cb.band_w
		s_off := (row - surf_win.y0) * surf_w - surf_win.x0
		for px in w_win.x0..<w_win.x1 {
			p := cb.pixels[cb_off + px]
			if p.a <= 0.0 {
				continue
			}
			cb.pixels[cb_off + px] = {}
			s_idx := s_off + px
			if p.a >= 0.999999 {
				inv := 1.0 / p.a
				px_norm := gfx.RGBA_F32{
					r = min(p.r * inv, 1.0),
					g = min(p.g * inv, 1.0),
					b = min(p.b * inv, 1.0),
					a = 1.0,
				}
				surf.pixels[s_idx] = px_norm
				surf.group_alpha[s_idx] = 1.0
				if has_shape {
					surf.group_shape[s_idx] = 1.0
				}
			} else {
				a_eff := p.a
				src_vec := simd.f32x4{min(p.r, a_eff), min(p.g, a_eff), min(p.b, a_eff), a_eff}
				surf.pixels[s_idx] = simd_blend_normal_premul_pixel(surf.pixels[s_idx], src_vec, 1.0 - a_eff)
				ag := surf.group_alpha[s_idx]
				surf.group_alpha[s_idx] = ag + a_eff - ag * a_eff
				if has_shape {
					surf.group_shape[s_idx] = surf.group_shape[s_idx] + a_eff - surf.group_shape[s_idx] * a_eff
				}
			}
		}
	}

	// Zero any leftover pixels outside surf_win if active_win was wider
	if w_win != cb.active_win {
		for row in cb.active_win.y0..<cb.active_win.y1 {
			mem.zero_slice(cb.pixels[row * cb.band_w + cb.active_win.x0 : row * cb.band_w + cb.active_win.x1])
		}
	}
	cb.has_data = false
	cb.active_win = {}
	cb.line_axis = 0
	cb.line_bb = gfx.RECT_EMPTY
	cb.prev_bb = gfx.RECT_EMPTY
}

@(private)
subpixel_conflate_prepare_bbox :: proc(
	cb: ^Subpixel_Conflation_Buf,
	dev_bb: gfx.Rect_F64,
	surf: ^Band_Surface,
	surf_win: Surf_Window,
) {
	if !cb.has_data {
		cb.line_bb = dev_bb
		cb.prev_bb = gfx.RECT_EMPTY
		cb.line_axis = 0
		return
	}
	if !subpixel_conflate_disjoint(dev_bb, cb.line_bb) || !subpixel_conflate_disjoint(dev_bb, cb.prev_bb) {
		subpixel_conflate_flush(cb, surf, surf_win)
		cb.line_bb = dev_bb
		cb.prev_bb = gfx.RECT_EMPTY
		cb.line_axis = 0
		return
	}
	EPS :: 1e-6
	cand_line := gfx.rect_union(cb.line_bb, dev_bb)
	horiz_ok := (cb.line_axis == 0 || cb.line_axis == 1) && dev_bb.y0 < cb.line_bb.y1 - EPS && dev_bb.y1 > cb.line_bb.y0 + EPS
	vert_ok := (cb.line_axis == 0 || cb.line_axis == 2) && dev_bb.x0 < cb.line_bb.x1 - EPS && dev_bb.x1 > cb.line_bb.x0 + EPS
	if (horiz_ok || vert_ok) && subpixel_conflate_disjoint(cand_line, cb.prev_bb) {
		cb.line_bb = cand_line
		cb.line_axis = 1 if horiz_ok else 2
	} else {
		cb.prev_bb = gfx.rect_union(cb.prev_bb, cb.line_bb)
		cb.line_bb = dev_bb
		cb.line_axis = 0
	}
}

@(private)
subpixel_conflate_add_rect :: proc(
	cb: ^Subpixel_Conflation_Buf,
	rx0, ry0, rx1, ry1: f64,
	win: Surf_Window,
	clip: ^Band_Clip_State,
	smask_ref: ^SMask_Ref,
	src_rgba: gfx.RGBA_F64,
) {
	if rx1 <= rx0 || ry1 <= ry0 || surf_window_empty(win) {
		return
	}
	ix0 := max(int(math.floor(rx0)), win.x0)
	ix1 := min(int(math.ceil(rx1)), win.x1)
	iy0 := max(int(math.floor(ry0)), win.y0)
	iy1 := min(int(math.ceil(ry1)), win.y1)
	if ix1 <= ix0 || iy1 <= iy0 {
		return
	}

	sr := f32(gfx.clamp01(src_rgba.r))
	sg := f32(gfx.clamp01(src_rgba.g))
	sb_c := f32(gfx.clamp01(src_rgba.b))
	sa := f32(gfx.clamp01(src_rgba.a))

	for row in iy0..<iy1 {
		yc := gfx.clamp01(min(ry1, f64(row + 1)) - max(ry0, f64(row)))
		if yc <= 0.0 {
			continue
		}
		cb_off := row * cb.band_w
		for px in ix0..<ix1 {
			xc := gfx.clamp01(min(rx1, f64(px + 1)) - max(rx0, f64(px)))
			cov := f32(xc * yc) * sa
			if cov <= 0.0 {
				continue
			}
			if clip != nil && clip.kind != .Unclipped {
				cov *= band_clip_row_coverage(clip, row, px)
				if cov <= 0.0 {
					continue
				}
			}
			if smask_ref != nil {
				cov *= smask_ref_sample(smask_ref, px, row)
				if cov <= 0.0 {
					continue
				}
			}
			cur := &cb.pixels[cb_off + px]
			cur.r += sr * cov
			cur.g += sg * cov
			cur.b += sb_c * cov
			cur.a += cov
		}
	}

	add_win := Surf_Window{ix0, iy0, ix1, iy1}
	cb.active_win = add_win if !cb.has_data else Surf_Window{
		x0 = min(cb.active_win.x0, add_win.x0),
		y0 = min(cb.active_win.y0, add_win.y0),
		x1 = max(cb.active_win.x1, add_win.x1),
		y1 = max(cb.active_win.y1, add_win.y1),
	}
	cb.has_data = true
}

@(private)
subpixel_conflate_add_cov_window :: proc(
	cb: ^Subpixel_Conflation_Buf,
	cov_win: []f32,
	win: Surf_Window,
	clip: ^Band_Clip_State,
	smask_ref: ^SMask_Ref,
	src_rgba: gfx.RGBA_F64,
) {
	if surf_window_empty(win) {
		return
	}
	vw := win.x1 - win.x0
	sr := f32(gfx.clamp01(src_rgba.r))
	sg := f32(gfx.clamp01(src_rgba.g))
	sb_c := f32(gfx.clamp01(src_rgba.b))
	sa := f32(gfx.clamp01(src_rgba.a))

	for row in win.y0..<win.y1 {
		r_off := (row - win.y0) * vw
		cb_off := row * cb.band_w
		for px in win.x0..<win.x1 {
			cov := cov_win[r_off + (px - win.x0)] * sa
			if cov <= 0.0 {
				continue
			}
			if clip != nil && clip.kind != .Unclipped {
				cov *= band_clip_row_coverage(clip, row, px)
				if cov <= 0.0 {
					continue
				}
			}
			if smask_ref != nil {
				cov *= smask_ref_sample(smask_ref, px, row)
				if cov <= 0.0 {
					continue
				}
			}
			cur := &cb.pixels[cb_off + px]
			cur.r += sr * cov
			cur.g += sg * cov
			cur.b += sb_c * cov
			cur.a += cov
		}
	}

	cb.active_win = win if !cb.has_data else Surf_Window{
		x0 = min(cb.active_win.x0, win.x0),
		y0 = min(cb.active_win.y0, win.y0),
		x1 = max(cb.active_win.x1, win.x1),
		y1 = max(cb.active_win.y1, win.y1),
	}
	cb.has_data = true
}
