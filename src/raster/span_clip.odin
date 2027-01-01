package haydee_raster

import "base:intrinsics"
import "core:math"
import "core:mem"
import "core:slice"
import gfx "../gfx"

// Clip_Span represents a run of horizontal pixels [x0, x1) sharing an 8x8 subpixel mask.
// When mask == ~u64(0), every pixel in [x0, x1) is 100% inside the clip region.
Clip_Span :: struct {
	x0:   i32,
	x1:   i32,
	mask: u64,
}

CLIP_MASK_FULL :: ~u64(0)

Clip_Kind :: enum u8 {
	Unclipped,
	Empty,
	Masked,
}

Clip_Snapshot :: struct {
	generation:     u64,
	kind:           Clip_Kind,
	has_exact_rect: bool,
	exact_rect:     gfx.Rect_F64,
	has_data:       bool,
	data_offset:    int,
	data_count:     int,
	lens_offset:    int,
}

Clip_Crossing :: struct {
	x:   f64,
	dir: i8,
}

// Band_Clip_State maintains a lazy RLE horizontal span clip per row inside a single band.
// Ping-pong row storage guarantees strictly O(band_height * band_width) memory even across
// 100,000+ chained W/W* clip intersections without q/Q.
Band_Clip_State :: struct {
	band_w:            int,
	band_h:            int,
	kind:              Clip_Kind,
	generation:        u64,
	has_exact_rect:    bool,
	exact_rect:        gfx.Rect_F64,
	cached_bbox_valid: bool,
	cached_bbox_gen:   u64,
	cached_bbox_ok:    bool,
	cached_bbox:       [4]f64,

	// Flat row span buffer of size band_h * band_w, allocated lazily on first clip
	buf_a:             []Clip_Span,
	row_lens:          []i32,

	// Reusable per-clip scratch buffers (size band_w each)
	scratch_new:       []Clip_Span,
	scratch_row:       []Clip_Span,
	scratch_masks:     []u64,
	scratch_crossings: [dynamic]Clip_Crossing,
	scratch_row_edges: [dynamic]Band_Edge,

	// Save/Restore stack for q/Q
	save_stack:        [dynamic]Clip_Snapshot,
	snapshot_spans:    [dynamic]Clip_Span,
	snapshot_lens:     [dynamic]i32,
	allocator:         mem.Allocator,
}

band_clip_init :: proc(cs: ^Band_Clip_State, band_w, band_h: int, allocator := context.allocator) {
	cs^ = Band_Clip_State{
		band_w     = max(band_w, 0),
		band_h     = max(band_h, 0),
		kind       = .Unclipped,
		generation = 0,
		allocator  = allocator,
	}
	cs.save_stack = make([dynamic]Clip_Snapshot, 0, 16, allocator)
	cs.snapshot_spans = make([dynamic]Clip_Span, 0, 64, allocator)
	cs.snapshot_lens = make([dynamic]i32, 0, 64, allocator)
	cs.scratch_crossings = make([dynamic]Clip_Crossing, 0, 128, allocator)
	cs.scratch_row_edges = make([dynamic]Band_Edge, 0, 0, allocator)
}

band_clip_destroy :: proc(cs: ^Band_Clip_State) {
	if cs == nil {
		return
	}
	delete(cs.buf_a, cs.allocator)
	delete(cs.row_lens, cs.allocator)
	delete(cs.scratch_new, cs.allocator)
	delete(cs.scratch_row, cs.allocator)
	delete(cs.scratch_masks, cs.allocator)
	delete(cs.scratch_crossings)
	delete(cs.scratch_row_edges)
	delete(cs.save_stack)
	delete(cs.snapshot_spans)
	delete(cs.snapshot_lens)
	cs^ = {}
}

band_clip_reset :: proc(cs: ^Band_Clip_State) {
	cs.kind = .Unclipped
	cs.generation = 0
	cs.has_exact_rect = false
	cs.exact_rect = {}
	cs.cached_bbox_valid = false
	clear(&cs.save_stack)
	clear(&cs.snapshot_spans)
	clear(&cs.snapshot_lens)
}

@(private)
band_clip_ensure_buffers :: proc(cs: ^Band_Clip_State) -> bool {
	if cs.band_w <= 0 || cs.band_h <= 0 {
		return false
	}
	if len(cs.buf_a) == cs.band_h * cs.band_w {
		return true
	}
	total, ok := intrinsics.overflow_mul(cs.band_h, cs.band_w)
	if ok || total <= 0 {
		return false
	}
	cs.buf_a = make([]Clip_Span, total, cs.allocator)
	cs.row_lens = make([]i32, cs.band_h, cs.allocator)
	cs.scratch_new = make([]Clip_Span, cs.band_w, cs.allocator)
	cs.scratch_row = make([]Clip_Span, cs.band_w, cs.allocator)
	cs.scratch_masks = make([]u64, cs.band_w, cs.allocator)
	return true
}

@(private)
band_clip_active_row :: proc(cs: ^Band_Clip_State, row: int) -> []Clip_Span {
	if row < 0 || row >= cs.band_h {
		return nil
	}
	n := int(cs.row_lens[row])
	start := row * cs.band_w
	return cs.buf_a[start : start + n]
}

@(private)
band_clip_row_storage :: proc(cs: ^Band_Clip_State, row: int) -> []Clip_Span {
	start := row * cs.band_w
	return cs.buf_a[start : start + cs.band_w]
}

band_clip_row_spans :: proc(cs: ^Band_Clip_State, row: int) -> []Clip_Span {
	if cs == nil || cs.kind == .Empty || row < 0 || row >= cs.band_h {
		return nil
	}
	if cs.kind == .Unclipped {
		return nil
	}
	if cs.has_exact_rect {
		band_clip_rasterize_exact_rect_to_spans(cs)
	}
	return band_clip_active_row(cs, row)
}

clip_span_append_coalesced :: proc "contextless" (out: []Clip_Span, count: ^int, s: Clip_Span) {
	if s.x1 <= s.x0 || s.mask == 0 || count^ >= len(out) {
		return
	}
	if count^ > 0 {
		prev := &out[count^ - 1]
		if prev.x1 == s.x0 && prev.mask == s.mask {
			prev.x1 = s.x1
			return
		}
	}
	out[count^] = s
	count^ += 1
}

// clip_intersect_row_spans intersects sorted RLE spans a and b into out in O(len(a)+len(b)),
// coalescing adjacent identical masks so output length never exceeds row width.
clip_intersect_row_spans :: proc "contextless" (a, b, out: []Clip_Span) -> int {
	if len(a) == 0 || len(b) == 0 || len(out) == 0 {
		return 0
	}
	ia := 0
	ib := 0
	cnt := 0

	for ia < len(a) && ib < len(b) {
		sa := a[ia]
		sb := b[ib]
		ox0 := max(sa.x0, sb.x0)
		ox1 := min(sa.x1, sb.x1)
		if ox0 < ox1 {
			m := sa.mask & sb.mask
			if m != 0 {
				clip_span_append_coalesced(out, &cnt, Clip_Span{ox0, ox1, m})
			}
		}
		if sa.x1 <= sb.x1 {
			ia += 1
		}
		if sb.x1 <= sa.x1 {
			ib += 1
		}
	}
	return cnt
}

// band_clip_save pushes a lazy clip state checkpoint (q).
// If no W/W* clip occurs before matching Q, zero span data is copied.
band_clip_save :: proc(cs: ^Band_Clip_State) {
	if cs == nil {
		return
	}
	append(&cs.save_stack, Clip_Snapshot{
		generation     = cs.generation,
		kind           = cs.kind,
		has_exact_rect = cs.has_exact_rect,
		exact_rect     = cs.exact_rect,
		has_data       = false,
	})
}

@(private)
band_clip_materialize_top_snapshot :: proc(cs: ^Band_Clip_State) {
	if len(cs.save_stack) == 0 {
		return
	}
	top := &cs.save_stack[len(cs.save_stack) - 1]
	if top.has_data || top.generation != cs.generation || top.kind != .Masked || top.has_exact_rect {
		return
	}
	top.has_data = true
	top.data_offset = len(cs.snapshot_spans)
	top.lens_offset = len(cs.snapshot_lens)
	total := 0
	for r in 0..<cs.band_h {
		rl := cs.row_lens[r]
		append(&cs.snapshot_lens, rl)
		row_slice := band_clip_active_row(cs, r)
		for s in row_slice {
			append(&cs.snapshot_spans, s)
			total += 1
		}
	}
	top.data_count = total
}

// band_clip_restore pops the clip state checkpoint (Q).
band_clip_restore :: proc(cs: ^Band_Clip_State) -> bool {
	if cs == nil || len(cs.save_stack) == 0 {
		return false
	}
	snap := pop(&cs.save_stack)
	if snap.generation == cs.generation && !snap.has_data {
		return true
	}
	cs.kind = snap.kind
	cs.has_exact_rect = snap.has_exact_rect
	cs.exact_rect = snap.exact_rect
	if snap.kind == .Masked && !snap.has_exact_rect && snap.has_data {
		if !band_clip_ensure_buffers(cs) {
			return false
		}
		buf := cs.buf_a
		src_idx := snap.data_offset
		for r in 0..<cs.band_h {
			rl := cs.snapshot_lens[snap.lens_offset + r]
			cs.row_lens[r] = rl
			dst := r * cs.band_w
			for j in 0..<int(rl) {
				buf[dst + j] = cs.snapshot_spans[src_idx + j]
			}
			src_idx += int(rl)
		}
		resize(&cs.snapshot_spans, snap.data_offset)
		resize(&cs.snapshot_lens, snap.lens_offset)
	}
	cs.generation = snap.generation
	cs.cached_bbox_valid = false
	return true
}

@(private)
band_clip_init_full_row :: proc(cs: ^Band_Clip_State) {
	for r in 0..<cs.band_h {
		start := r * cs.band_w
		cs.buf_a[start] = Clip_Span{0, i32(cs.band_w), CLIP_MASK_FULL}
		cs.row_lens[r] = 1
	}
}

@(private)
subrow_x_mask :: #force_inline proc "contextless" (px: int, ix0, ix1: f64, subrow: int) -> u64 {
	fx0 := f64(px)
	cx0 := max(ix0, fx0) - fx0
	cx1 := min(ix1, fx0 + 1.0) - fx0
	if cx1 <= cx0 {
		return 0
	}
	s0 := clamp(int(math.ceil(cx0 * 8.0 - 0.5)), 0, 8)
	s1 := clamp(int(math.ceil(cx1 * 8.0 - 0.5)), 0, 8)
	if s1 <= s0 {
		return 0
	}
	return (((u64(1) << u64(s1)) - (u64(1) << u64(s0)))) << u64(subrow * 8)
}

@(private)
band_clip_active_bbox :: proc(cs: ^Band_Clip_State) -> (bx0, by0, bx1, by1: f64, non_empty: bool) {
	if cs.kind == .Empty || cs.band_w <= 0 || cs.band_h <= 0 {
		return 0, 0, 0, 0, false
	}
	if cs.kind == .Unclipped {
		return 0, 0, f64(cs.band_w), f64(cs.band_h), true
	}
	if cs.has_exact_rect {
		if cs.exact_rect.x1 <= cs.exact_rect.x0 || cs.exact_rect.y1 <= cs.exact_rect.y0 {
			return 0, 0, 0, 0, false
		}
		return cs.exact_rect.x0, cs.exact_rect.y0, cs.exact_rect.x1, cs.exact_rect.y1, true
	}
	if cs.cached_bbox_valid && cs.cached_bbox_gen == cs.generation {
		return cs.cached_bbox[0], cs.cached_bbox[1], cs.cached_bbox[2], cs.cached_bbox[3], cs.cached_bbox_ok
	}
	min_x := i32(cs.band_w)
	max_x := i32(0)
	min_r := cs.band_h
	max_r := -1
	for r in 0..<cs.band_h {
		row := band_clip_active_row(cs, r)
		if len(row) == 0 {
			continue
		}
		if r < min_r { min_r = r }
		if r > max_r { max_r = r }
		if row[0].x0 < min_x { min_x = row[0].x0 }
		if row[len(row) - 1].x1 > max_x { max_x = row[len(row) - 1].x1 }
	}
	cs.cached_bbox_valid = true
	cs.cached_bbox_gen = cs.generation
	if max_r < min_r || max_x <= min_x {
		cs.cached_bbox_ok = false
		cs.cached_bbox = {}
		return 0, 0, 0, 0, false
	}
	cs.cached_bbox_ok = true
	cs.cached_bbox = {f64(min_x), f64(min_r), f64(max_x), f64(max_r + 1)}
	return cs.cached_bbox[0], cs.cached_bbox[1], cs.cached_bbox[2], cs.cached_bbox[3], true
}

@(private)
band_clip_rasterize_exact_rect_to_spans :: proc(cs: ^Band_Clip_State) -> bool {
	if cs == nil || !cs.has_exact_rect {
		return true
	}
	r := cs.exact_rect
	cs.has_exact_rect = false
	cs.kind = .Unclipped
	if !band_clip_ensure_buffers(cs) {
		return false
	}
	band_clip_apply_rect_spans(cs, r.x0, r.y0, r.x1, r.y1)
	return true
}

// band_clip_apply_rect intersects the band clip with a band-relative axis-aligned rectangle.
band_clip_apply_rect :: proc(cs: ^Band_Clip_State, rx0, ry0, rx1, ry1: f64) {
	if cs == nil || cs.kind == .Empty || cs.band_w <= 0 || cs.band_h <= 0 {
		return
	}
	x0 := max(rx0, 0.0)
	y0 := max(ry0, 0.0)
	x1 := min(rx1, f64(cs.band_w))
	y1 := min(ry1, f64(cs.band_h))

	if x1 <= x0 || y1 <= y0 {
		band_clip_materialize_top_snapshot(cs)
		cs.kind = .Empty
		cs.has_exact_rect = false
		cs.generation += 1
		return
	}

	// Trivial full-band cover check: no-op!
	if x0 <= 0.0 && y0 <= 0.0 && x1 >= f64(cs.band_w) && y1 >= f64(cs.band_h) {
		return
	}

	if cs.kind == .Unclipped || cs.has_exact_rect {
		new_r := gfx.Rect_F64{x0, y0, x1, y1}
		if cs.has_exact_rect {
			new_r = gfx.Rect_F64{
				x0 = max(cs.exact_rect.x0, x0),
				y0 = max(cs.exact_rect.y0, y0),
				x1 = min(cs.exact_rect.x1, x1),
				y1 = min(cs.exact_rect.y1, y1),
			}
			if new_r.x1 <= new_r.x0 || new_r.y1 <= new_r.y0 {
				band_clip_materialize_top_snapshot(cs)
				cs.kind = .Empty
				cs.has_exact_rect = false
				cs.generation += 1
				return
			}
			if new_r == cs.exact_rect {
				return
			}
		}
		band_clip_materialize_top_snapshot(cs)
		cs.kind = .Masked
		cs.has_exact_rect = true
		cs.exact_rect = new_r
		cs.generation += 1
		return
	}

	if cs.kind == .Masked {
		bx0, by0, bx1, by1, ok_bb := band_clip_active_bbox(cs)
		if !ok_bb || x1 <= bx0 || x0 >= bx1 || y1 <= by0 || y0 >= by1 {
			band_clip_materialize_top_snapshot(cs)
			cs.kind = .Empty
			cs.generation += 1
			return
		}
		// Rect completely covers existing masked spans -> O(1) no-op!
		if x0 <= bx0 && y0 <= by0 && x1 >= bx1 && y1 >= by1 {
			return
		}
	}

	if !band_clip_ensure_buffers(cs) {
		return
	}
	band_clip_materialize_top_snapshot(cs)
	band_clip_apply_rect_spans(cs, x0, y0, x1, y1)
}

@(private)
band_clip_apply_rect_spans :: proc(cs: ^Band_Clip_State, x0, y0, x1, y1: f64) {
	if cs.kind == .Unclipped {
		band_clip_init_full_row(cs)
		cs.kind = .Masked
	}

	any_nonempty := false
	px_start := clamp(int(math.floor(x0)), 0, cs.band_w - 1)
	px_end   := clamp(int(math.ceil(x1)), 0, cs.band_w)
	if px_end <= px_start {
		cs.kind = .Empty
		cs.generation += 1
		return
	}

	r_lo := clamp(int(math.floor(y0)), 0, cs.band_h)
	r_hi := clamp(int(math.ceil(y1)), 0, cs.band_h)
	if r_lo > 0 {
		mem.zero_slice(cs.row_lens[:r_lo])
	}
	if r_hi < cs.band_h {
		mem.zero_slice(cs.row_lens[r_hi:])
	}

	for row in r_lo..<r_hi {
		row_y0 := f64(row)
		row_y1 := row_y0 + 1.0

		subrow_bits: u64 = 0
		if y0 <= row_y0 && y1 >= row_y1 {
			subrow_bits = CLIP_MASK_FULL
		} else {
			for sr in 0..<8 {
				yc := row_y0 + (f64(sr) + 0.5) * 0.125
				if yc >= y0 && yc < y1 {
					subrow_bits |= u64(0xFF) << u64(sr * 8)
				}
			}
			// If exact subrows missed a thin sliver, still check midpoint coverage?
			// Standard 8x8 subpixel grid handles >= 1/8 px cleanly.
		}
		if subrow_bits == 0 {
			cs.row_lens[row] = 0
			continue
		}

		full_row_mask := subrow_bits

		new_cnt := 0
		if px_end == px_start + 1 {
			single_mask: u64 = 0
			for sx in 0..<8 {
				xc := f64(px_start) + (f64(sx) + 0.5) * 0.125
				if xc >= x0 && xc < x1 {
					single_mask |= u64(0x0101_0101_0101_0101) << u64(sx)
				}
			}
			single_mask &= full_row_mask
			if single_mask != 0 {
				clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(px_start), i32(px_start + 1), single_mask})
			}
		} else {
			if x0 > f64(px_start) {
				left_mask: u64 = 0
				for sx in 0..<8 {
					xc := f64(px_start) + (f64(sx) + 0.5) * 0.125
					if xc >= x0 && xc < x1 {
						left_mask |= u64(0x0101_0101_0101_0101) << u64(sx)
					}
				}
				left_mask &= full_row_mask
				if left_mask != 0 {
					clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(px_start), i32(px_start + 1), left_mask})
				}
			}

			mid_start := px_start + 1 if x0 > f64(px_start) else px_start
			mid_end := px_end - 1 if x1 < f64(px_end) else px_end
			if mid_end > mid_start {
				clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(mid_start), i32(mid_end), full_row_mask})
			}

			if x1 < f64(px_end) && px_end - 1 >= mid_end {
				right_px := px_end - 1
				right_mask: u64 = 0
				for sx in 0..<8 {
					xc := f64(right_px) + (f64(sx) + 0.5) * 0.125
					if xc >= x0 && xc < x1 {
						right_mask |= u64(0x0101_0101_0101_0101) << u64(sx)
					}
				}
				right_mask &= full_row_mask
				if right_mask != 0 {
					clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(right_px), i32(right_px + 1), right_mask})
				}
			}
		}

		cur_row := band_clip_active_row(cs, row)
		out_len := clip_intersect_row_spans(cur_row, cs.scratch_new[:new_cnt], cs.scratch_row)
		dst_row := band_clip_row_storage(cs, row)
		if out_len > 0 {
			copy(dst_row[:out_len], cs.scratch_row[:out_len])
			any_nonempty = true
		}
		cs.row_lens[row] = i32(out_len)
	}

	if !any_nonempty {
		cs.kind = .Empty
	}
	cs.generation += 1
}

band_clip_set_empty :: proc(cs: ^Band_Clip_State) {
	if cs == nil || cs.kind == .Empty {
		return
	}
	band_clip_materialize_top_snapshot(cs)
	cs.kind = .Empty
	cs.has_exact_rect = false
	cs.cached_bbox_valid = false
	cs.generation += 1
}

// band_clip_apply_edges intersects the band clip with a path's band-relative edges
// using exact 8-subrow horizontal span rasterization for Non-Zero (W) or Even-Odd (W*).
band_clip_apply_edges :: proc(
	cs: ^Band_Clip_State,
	edges: []Band_Edge,
	rule: Fill_Rule,
) {
	if cs == nil || cs.kind == .Empty || cs.band_w <= 0 || cs.band_h <= 0 {
		return
	}
	if len(edges) == 0 {
		band_clip_set_empty(cs)
		return
	}

	bw_f := f64(cs.band_w)
	bh_f := f64(cs.band_h)
	emin_x := min(edges[0].x0, edges[0].x1)
	emin_y := edges[0].y0
	emax_y := edges[0].y1
	for e in edges {
		ex := min(e.x0, e.x1)
		if ex < emin_x { emin_x = ex }
		if e.y0 < emin_y { emin_y = e.y0 }
		if e.y1 > emax_y { emax_y = e.y1 }
	}
	// Note: never check emax_x <= 0.0 because flatten_path_to_band_edges drops right edges >= band_w
	// while keeping left edges <= 0.0 so scanlines fill across [0, band_w) via w_left.
	if emin_x >= bw_f || emax_y <= 0.0 || emin_y >= bh_f {
		band_clip_set_empty(cs)
		return
	}

	bx0 := 0.0
	by0 := 0.0
	bx1 := bw_f
	by1 := bh_f
	if cs.kind == .Masked {
		ok_bb: bool
		bx0, by0, bx1, by1, ok_bb = band_clip_active_bbox(cs)
		if !ok_bb || emin_x >= bx1 || emax_y <= by0 || emin_y >= by1 {
			band_clip_set_empty(cs)
			return
		}
	}

	// Exact geometric fast path: if no edge enters the open active clip bbox (bx0,bx1)x(by0,by1),
	// the winding number is constant across the entire active clip region.
	enters_active := false
	#no_bounds_check for e in edges {
		if e.y1 <= by0 || e.y0 >= by1 {
			continue
		}
		ex0 := min(e.x0, e.x1)
		if ex0 >= bx1 {
			continue
		}
		ex1 := max(e.x0, e.x1)
		if ex1 <= bx0 {
			continue
		}
		dy := e.y1 - e.y0
		if dy <= 0.0 {
			continue
		}
		// Division-free fast accept when edge bbox overlaps inside horizontally.
		if ex0 > bx0 && ex1 < bx1 {
			enters_active = true
			break
		}
		inv_dy := 1.0 / dy
		dx := e.x1 - e.x0
		cy0 := max(e.y0, by0)
		cy1 := min(e.y1, by1)
		cx0 := e.x0 + (cy0 - e.y0) * dx * inv_dy
		cx1 := e.x0 + (cy1 - e.y0) * dx * inv_dy
		if max(cx0, cx1) > bx0 && min(cx0, cx1) < bx1 {
			enters_active = true
			break
		}
	}
	if !enters_active {
		yc := by0 + 0.5 * (by1 - by0)
		w := 0
		for e in edges {
			if e.y0 <= yc && yc < e.y1 {
				t := (yc - e.y0) / (e.y1 - e.y0)
				xc := e.x0 + t * (e.x1 - e.x0)
				if xc <= bx0 {
					w += int(e.dir)
				}
			}
		}
		filled := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
		if !filled {
			band_clip_set_empty(cs)
		}
		return
	}

	if !band_clip_ensure_buffers(cs) {
		return
	}

	band_clip_materialize_top_snapshot(cs)
	if cs.has_exact_rect {
		saved_gen := cs.generation
		band_clip_rasterize_exact_rect_to_spans(cs)
		cs.generation = saved_gen
		if cs.kind == .Empty {
			cs.generation += 1
			return
		}
	}
	if cs.kind == .Unclipped {
		band_clip_init_full_row(cs)
		cs.kind = .Masked
	}

	r_lo := clamp(int(math.floor(max(emin_y, by0))), 0, cs.band_h)
	r_hi := clamp(int(math.ceil(min(emax_y, by1))), 0, cs.band_h)
	if r_lo > 0 {
		mem.zero_slice(cs.row_lens[:r_lo])
	}
	if r_hi < cs.band_h {
		mem.zero_slice(cs.row_lens[r_hi:])
	}

	if cap(cs.scratch_row_edges) == 0 {
		cs.scratch_row_edges = make([dynamic]Band_Edge, 0, min(len(edges), 128), cs.allocator)
	}
	Row_Edge_Prep :: struct {
		y0:     f64,
		y1:     f64,
		xc:     f64,
		x_step: f64,
		dir:    i8,
	}
	prep_stack: [64]Row_Edge_Prep = ---
	prep_dyn: [dynamic]Row_Edge_Prep
	defer if cap(prep_dyn) > 0 { delete(prep_dyn) }

	// Precompute per-edge slope ONCE per clip instead of re-dividing (x1-x0)/dy on every row.
	n_edges := len(edges)
	slopes_stack: [128]f64 = ---
	slopes_dyn: []f64
	slopes_heap := false
	slopes: []f64
	if n_edges <= len(slopes_stack) {
		slopes = slopes_stack[:n_edges]
	} else {
		slopes_dyn = make([]f64, n_edges, context.temp_allocator)
		slopes = slopes_dyn
		slopes_heap = true
	}
	defer if slopes_heap { delete(slopes_dyn, context.temp_allocator) }
	#no_bounds_check for ei in 0..<n_edges {
		e := edges[ei]
		dy := e.y1 - e.y0
		slopes[ei] = (e.x1 - e.x0) / dy if dy > 0.0 else 0.0
	}

	any_nonempty := false
	for row in r_lo..<r_hi {
		cur_row := band_clip_active_row(cs, row)
		row_y0 := f64(row)
		row_y1 := row_y0 + 1.0
		if len(cur_row) == 0 {
			cs.row_lens[row] = 0
			continue
		}

		px_lo := clamp(int(cur_row[0].x0), 0, cs.band_w)
		px_hi := clamp(int(cur_row[len(cur_row) - 1].x1), 0, cs.band_w)
		if px_hi <= px_lo {
			cs.row_lens[row] = 0
			continue
		}
		px_lo_f := f64(px_lo)
		px_hi_f := f64(px_hi)

		// Collect edges overlapping [row_y0, row_y1):
		// - Edges strictly left of px_lo accumulate directly into w_left_sr[sr]
		// - Edges strictly right of px_hi are discarded immediately
		// - Only active edges inside (px_lo, px_hi) are prepared with precomputed x_step (zero div per row/subrow!)
		w_left_sr: [8]int
		n_prep := 0
		use_prep_dyn := false
		#no_bounds_check for ei in 0..<n_edges {
			e := edges[ei]
			if e.y0 >= row_y1 || e.y1 <= row_y0 {
				continue
			}
			ex_min := min(e.x0, e.x1)
			if ex_min >= px_hi_f {
				continue
			}
			ex_max := max(e.x0, e.x1)
			if ex_max <= px_lo_f {
				d := int(e.dir)
				if e.y0 <= row_y0 && e.y1 >= row_y1 {
					for sr in 0..<8 {
						w_left_sr[sr] += d
					}
				} else {
					for sr in 0..<8 {
						yc := row_y0 + (f64(sr) + 0.5) * 0.125
						if e.y0 <= yc && yc < e.y1 {
							w_left_sr[sr] += d
						}
					}
				}
				continue
			}
			if e.y1 <= e.y0 {
				continue
			}
			slope := slopes[ei]
			ep := Row_Edge_Prep{
				y0     = e.y0,
				y1     = e.y1,
				xc     = e.x0 + (row_y0 + 0.0625 - e.y0) * slope,
				x_step = slope * 0.125,
				dir    = e.dir,
			}
			if !use_prep_dyn && n_prep < len(prep_stack) {
				prep_stack[n_prep] = ep
				n_prep += 1
			} else {
				if !use_prep_dyn {
					if cap(prep_dyn) == 0 {
						prep_dyn = make([dynamic]Row_Edge_Prep, 0, 128, context.temp_allocator)
					} else {
						clear(&prep_dyn)
					}
					append(&prep_dyn, ..prep_stack[:n_prep])
					use_prep_dyn = true
				}
				append(&prep_dyn, ep)
			}
		}

		// Fast path: NO edge enters [px_lo, px_hi) on this row!
		if n_prep == 0 && !use_prep_dyn {
			row_mask: u64 = 0
			for sr in 0..<8 {
				wl := w_left_sr[sr]
				if (wl != 0) if rule == .Non_Zero else ((abs(wl) & 1) != 0) {
					row_mask |= u64(0xFF) << u64(sr * 8)
				}
			}
			if row_mask == 0 {
				cs.row_lens[row] = 0
			} else if row_mask == CLIP_MASK_FULL {
				// Current row spans are 100% preserved untouched!
				any_nonempty = true
			} else {
				dst_row := band_clip_row_storage(cs, row)
				out_n := 0
				for sp in cur_row {
					m := sp.mask & row_mask
					if m != 0 {
						clip_span_append_coalesced(dst_row, &out_n, Clip_Span{sp.x0, sp.x1, m})
					}
				}
				cs.row_lens[row] = i32(out_n)
				if out_n > 0 { any_nonempty = true }
			}
			continue
		}

		active_edges := prep_dyn[:] if use_prep_dyn else prep_stack[:n_prep]

		// Fast path: collect up to 1 filled interval [iv_l[sr], iv_r[sr]) per subrow.
		// For simple/convex polygons (99%+ of clips), this emits the entire interior as a
		// single O(1) CLIP_MASK_FULL span without touching thousands of interior pixels.
		iv_l: [8]f64
		iv_r: [8]f64
		iv_ok := true
		any_iv := false
		min_l := bw_f
		max_l := 0.0
		min_r := bw_f
		max_r := 0.0

		// Two opposite crossings spanning all sample rows enclose exactly
		// one interval under either rule. Clamp after sorting, including
		// crossings outside the active span. Keep the same recurrence as
		// the general scan converter to preserve sample-boundary ties.
		paired := len(active_edges) == 2 && active_edges[0].dir != 0 && active_edges[0].dir == -active_edges[1].dir &&
		          active_edges[0].y0 <= row_y0 && active_edges[1].y0 <= row_y0 &&
		          active_edges[0].y1 >= row_y1 && active_edges[1].y1 >= row_y1 &&
		          w_left_sr == [8]int{}
		if paired {
			a, b := active_edges[0], active_edges[1]
			for sr in 0..<8 {
				l := max(min(a.xc, b.xc), px_lo_f)
				r := min(max(a.xc, b.xc), px_hi_f)
				a.xc += a.x_step
				b.xc += b.x_step
				if r <= l { continue }
				iv_l[sr], iv_r[sr] = l, r
				min_l, max_l = min(min_l, l), max(max_l, l)
				min_r, max_r = min(min_r, r), max(max_r, r)
				any_iv = true
			}
		}

		for sr := 0; !paired && sr < 8; sr += 1 {
			yc := row_y0 + (f64(sr) + 0.5) * 0.125
			clear(&cs.scratch_crossings)
			w_left := w_left_sr[sr]

			#no_bounds_check for &e in active_edges {
				xc := e.xc
				e.xc = xc + e.x_step
				if e.y0 <= yc && yc < e.y1 {
					if xc <= px_lo_f {
						w_left += int(e.dir)
					} else if xc < px_hi_f {
						append(&cs.scratch_crossings, Clip_Crossing{xc, e.dir})
					}
				}
			}

			if len(cs.scratch_crossings) > 1 {
				if len(cs.scratch_crossings) == 2 {
					if cs.scratch_crossings[1].x < cs.scratch_crossings[0].x {
						cs.scratch_crossings[0], cs.scratch_crossings[1] = cs.scratch_crossings[1], cs.scratch_crossings[0]
					}
				} else {
					slice.sort_by(cs.scratch_crossings[:], proc(a, b: Clip_Crossing) -> bool {
						return a.x < b.x
					})
				}
			}

			// Count filled intervals on this subrow
			if iv_ok {
				w := w_left
				prev_x := px_lo_f
				sr_has := false
				sr_l := 0.0
				sr_r := 0.0
				for c in cs.scratch_crossings {
					filled := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
					if filled && c.x > prev_x {
						if !sr_has {
							sr_has = true
							sr_l = prev_x
							sr_r = c.x
						} else if abs(prev_x - sr_r) <= 0.0 {
							sr_r = c.x
						} else {
							iv_ok = false
							break
						}
					}
					w += int(c.dir)
					prev_x = c.x
				}
				if iv_ok {
					filled_tail := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
					if filled_tail && px_hi_f > prev_x {
						if !sr_has {
							sr_has = true
							sr_l = prev_x
							sr_r = px_hi_f
						} else if abs(prev_x - sr_r) <= 0.0 {
							sr_r = px_hi_f
						} else {
							iv_ok = false
						}
					}
				}
				if iv_ok {
					if sr_has {
						cl := clamp(sr_l, px_lo_f, px_hi_f)
						cr := clamp(sr_r, px_lo_f, px_hi_f)
						if cr > cl {
							iv_l[sr] = cl
							iv_r[sr] = cr
							any_iv = true
							if cl < min_l { min_l = cl }
							if cl > max_l { max_l = cl }
							if cr < min_r { min_r = cr }
							if cr > max_r { max_r = cr }
						} else {
							iv_l[sr] = 0.0
							iv_r[sr] = 0.0
						}
					} else {
						iv_l[sr] = 0.0
						iv_r[sr] = 0.0
					}
				}
			}

			if !iv_ok {
				// Fallback to full per-pixel mask rasterization for multi-interval rows.
				// Re-rasterize subrows 0..<sr from saved intervals, then this subrow.
				mem.zero_slice(cs.scratch_masks[px_lo:px_hi])
				emit_interval :: proc "contextless" (masks: []u64, x0, x1: f64, sr: int, row_byte: u64, lo, hi: int) {
					if x1 <= x0 {
						return
					}
					p0 := max(int(math.floor(x0)), lo)
					p1 := min(int(math.ceil(x1)), hi)
					if p1 <= p0 {
						return
					}
					if x0 > f64(p0) {
						masks[p0] |= subrow_x_mask(p0, x0, x1, sr)
						p0 += 1
					}
					if p1 > p0 && x1 < f64(p1) {
						masks[p1 - 1] |= subrow_x_mask(p1 - 1, x0, x1, sr)
						p1 -= 1
					}
					#no_bounds_check for px in p0..<p1 {
						masks[px] |= row_byte
					}
				}
				for psr in 0..<sr {
					if iv_r[psr] > iv_l[psr] {
						emit_interval(cs.scratch_masks, iv_l[psr], iv_r[psr], psr, u64(0xFF) << u64(psr * 8), px_lo, px_hi)
					}
				}
				// Now rasterize remaining subrows sr..<8
				for rsr in sr..<8 {
					if rsr > sr {
						ryc := row_y0 + (f64(rsr) + 0.5) * 0.125
						clear(&cs.scratch_crossings)
						w_left = w_left_sr[rsr]
						#no_bounds_check for &e in active_edges {
							xc := e.xc
							e.xc = xc + e.x_step
							if e.y0 <= ryc && ryc < e.y1 {
								if xc <= px_lo_f {
									w_left += int(e.dir)
								} else if xc < px_hi_f {
									append(&cs.scratch_crossings, Clip_Crossing{xc, e.dir})
								}
							}
						}
						if len(cs.scratch_crossings) > 1 {
							slice.sort_by(cs.scratch_crossings[:], proc(a, b: Clip_Crossing) -> bool {
								return a.x < b.x
							})
						}
					}
					w := w_left
					prev_x := px_lo_f
					row_byte := u64(0xFF) << u64(rsr * 8)
					for c in cs.scratch_crossings {
						filled := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
						if filled && c.x > prev_x {
							emit_interval(cs.scratch_masks, prev_x, c.x, rsr, row_byte, px_lo, px_hi)
						}
						w += int(c.dir)
						prev_x = c.x
					}
					filled_tail := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
					if filled_tail && px_hi_f > prev_x {
						emit_interval(cs.scratch_masks, prev_x, px_hi_f, rsr, row_byte, px_lo, px_hi)
					}
				}
				break
			}
		}

		// Compress pixel masks into RLE Clip_Spans
		new_cnt := 0
		if iv_ok {
			if !any_iv {
				cs.row_lens[row] = 0
				continue
			}
			// Check if all 8 subrows are non-empty and share a solid interior [mid_lo, mid_hi)
			all_nonempty := true
			for sr in 0..<8 {
				if iv_r[sr] <= iv_l[sr] {
					all_nonempty = false
					break
				}
			}
			left_lo := max(int(math.floor(min_l)), px_lo)
			right_hi := min(int(math.ceil(max_r)), px_hi)
			mid_lo := int(math.ceil(max_l))
			mid_hi := int(math.floor(min_r))
			if all_nonempty && mid_hi > mid_lo {
				mid_lo = max(mid_lo, left_lo)
				mid_hi = min(mid_hi, right_hi)
				// Left edge pixels [left_lo, mid_lo)
				for px in left_lo..<mid_lo {
					m: u64 = 0
					for sr in 0..<8 {
						m |= subrow_x_mask(px, iv_l[sr], iv_r[sr], sr)
					}
					if m != 0 {
						clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(px), i32(px + 1), m})
					}
				}
				// Interior solid run [mid_lo, mid_hi) in O(1)!
				clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(mid_lo), i32(mid_hi), CLIP_MASK_FULL})
				// Right edge pixels [mid_hi, right_hi)
				for px in mid_hi..<right_hi {
					m: u64 = 0
					for sr in 0..<8 {
						m |= subrow_x_mask(px, iv_l[sr], iv_r[sr], sr)
					}
					if m != 0 {
						clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(px), i32(px + 1), m})
					}
				}
			} else {
				// Partial/sliver row: compute exact masks only over [left_lo, right_hi)
				for px in left_lo..<right_hi {
					m: u64 = 0
					for sr in 0..<8 {
						if iv_r[sr] > iv_l[sr] {
							m |= subrow_x_mask(px, iv_l[sr], iv_r[sr], sr)
						}
					}
					if m != 0 {
						clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(px), i32(px + 1), m})
					}
				}
			}
		} else {
			px := px_lo
			#no_bounds_check for px < px_hi {
				m := cs.scratch_masks[px]
				if m == 0 {
					px += 1
					continue
				}
				start_px := px
				px += 1
				for px < px_hi && cs.scratch_masks[px] == m {
					px += 1
				}
				clip_span_append_coalesced(cs.scratch_new, &new_cnt, Clip_Span{i32(start_px), i32(px), m})
			}
		}

		out_len := clip_intersect_row_spans(cur_row, cs.scratch_new[:new_cnt], cs.scratch_row)
		dst_row := band_clip_row_storage(cs, row)
		if out_len > 0 {
			copy(dst_row[:out_len], cs.scratch_row[:out_len])
			any_nonempty = true
		}
		cs.row_lens[row] = i32(out_len)
	}

	if !any_nonempty {
		cs.kind = .Empty
	}
	cs.generation += 1
}

clip_mask_coverage :: #force_inline proc "contextless" (mask: u64) -> f32 {
	if mask == CLIP_MASK_FULL {
		return 1.0
	}
	if mask == 0 {
		return 0.0
	}
	return f32(intrinsics.count_ones(mask)) * (1.0 / 64.0)
}

// band_clip_row_coverage returns clip coverage in [0, 1] at (x, row).
band_clip_row_coverage :: proc(cs: ^Band_Clip_State, row, x: int) -> f32 {
	if cs == nil || cs.kind == .Empty || row < 0 || row >= cs.band_h || x < 0 || x >= cs.band_w {
		return 0.0
	}
	if cs.kind == .Unclipped {
		return 1.0
	}
	if cs.has_exact_rect {
		xc := gfx.clamp01(min(cs.exact_rect.x1, f64(x + 1)) - max(cs.exact_rect.x0, f64(x)))
		yc := gfx.clamp01(min(cs.exact_rect.y1, f64(row + 1)) - max(cs.exact_rect.y0, f64(row)))
		return f32(xc * yc)
	}
	spans := band_clip_active_row(cs, row)
	ix := i32(x)
	for sp in spans {
		if ix < sp.x0 {
			return 0.0
		}
		if ix < sp.x1 {
			return clip_mask_coverage(sp.mask)
		}
	}
	return 0.0
}

// band_clip_mask_row multiplies coverage[0..<band_w] in-place by row's clip spans.
band_clip_mask_row :: proc(cs: ^Band_Clip_State, row: int, cov: []f32) {
	if cs == nil {
		return
	}
	band_clip_mask_row_window(cs, row, 0, cs.band_w, cov)
}

@(private)
band_clip_mask_row_window :: proc(cs: ^Band_Clip_State, row, x0, x1: int, cov: []f32) {
	w := x1 - x0
	if cs == nil || w <= 0 || len(cov) < w {
		return
	}
	if cs.kind == .Unclipped {
		return
	}
	if cs.kind == .Empty || row < 0 || row >= cs.band_h {
		mem.zero_slice(cov[:w])
		return
	}
	if cs.has_exact_rect {
		yc := gfx.clamp01(min(cs.exact_rect.y1, f64(row + 1)) - max(cs.exact_rect.y0, f64(row)))
		if yc <= 0.0 {
			mem.zero_slice(cov[:w])
			return
		}
		rx0 := max(int(math.floor(cs.exact_rect.x0)), x0)
		rx1 := min(int(math.ceil(cs.exact_rect.x1)), x1)
		if rx1 <= rx0 {
			mem.zero_slice(cov[:w])
			return
		}
		for x in x0..<rx0 {
			cov[x - x0] = 0.0
		}
		for x in rx0..<rx1 {
			xc := gfx.clamp01(min(cs.exact_rect.x1, f64(x + 1)) - max(cs.exact_rect.x0, f64(x)))
			cov[x - x0] *= f32(xc * yc)
		}
		for x in rx1..<x1 {
			cov[x - x0] = 0.0
		}
		return
	}
	spans := band_clip_active_row(cs, row)
	cur_x := x0
	for sp in spans {
		s0 := max(int(sp.x0), x0)
		s1 := min(int(sp.x1), x1)
		if s1 <= cur_x {
			continue
		}
		if s0 >= x1 {
			break
		}
		for x in cur_x..<s0 {
			cov[x - x0] = 0.0
		}
		if sp.mask != CLIP_MASK_FULL {
			c := clip_mask_coverage(sp.mask)
			for x in s0..<s1 {
				cov[x - x0] *= c
			}
		}
		cur_x = s1
	}
	for x in cur_x..<x1 {
		cov[x - x0] = 0.0
	}
}

@(private)
band_clip_rect_is_full :: proc(cs: ^Band_Clip_State, x0, y0, x1, y1: int) -> bool {
	if cs == nil || cs.kind == .Empty || x1 <= x0 || y1 <= y0 {
		return false
	}
	if cs.kind == .Unclipped {
		return x0 >= 0 && y0 >= 0 && x1 <= cs.band_w && y1 <= cs.band_h
	}
	if cs.has_exact_rect {
		return f64(x0) >= cs.exact_rect.x0 && f64(x1) <= cs.exact_rect.x1 &&
		       f64(y0) >= cs.exact_rect.y0 && f64(y1) <= cs.exact_rect.y1
	}
	if y0 < 0 || y1 > cs.band_h || x0 < 0 || x1 > cs.band_w {
		return false
	}
	for r in y0..<y1 {
		spans := band_clip_active_row(cs, r)
		cover_x := x0
		for sp in spans {
			if int(sp.x1) <= cover_x {
				continue
			}
			if int(sp.x0) > cover_x {
				return false
			}
			if sp.mask != CLIP_MASK_FULL {
				return false
			}
			cover_x = int(sp.x1)
			if cover_x >= x1 {
				break
			}
		}
		if cover_x < x1 {
			return false
		}
	}
	return true
}

@(private)
band_clip_rect_is_empty :: proc(cs: ^Band_Clip_State, x0, y0, x1, y1: int) -> bool {
	if cs == nil || cs.kind == .Empty || x1 <= x0 || y1 <= y0 {
		return true
	}
	if cs.kind == .Unclipped {
		return x1 <= 0 || y1 <= 0 || x0 >= cs.band_w || y0 >= cs.band_h
	}
	if cs.has_exact_rect {
		return f64(x1) <= cs.exact_rect.x0 || f64(x0) >= cs.exact_rect.x1 ||
		       f64(y1) <= cs.exact_rect.y0 || f64(y0) >= cs.exact_rect.y1
	}
	ry0 := max(y0, 0)
	ry1 := min(y1, cs.band_h)
	for r in ry0..<ry1 {
		spans := band_clip_active_row(cs, r)
		for sp in spans {
			if int(sp.x1) <= x0 {
				continue
			}
			if int(sp.x0) >= x1 {
				break
			}
			if sp.mask != 0 {
				return false
			}
		}
	}
	return true
}
