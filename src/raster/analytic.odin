package haydee_raster

import "core:math"
import "core:mem"
import "core:slice"
import gfx "../gfx"

DENSE_SUBSCANLINES         :: 16
DENSE_EXACT_EDGE_THRESHOLD :: 32

@(private)
Dense_Crossing :: struct {
	x:   f64,
	dir: i8,
}

// Scanline_Scratch holds reusable per-band temporary buffers for analytic + fallback rasterization.
Scanline_Scratch :: struct {
	area:      []f64,
	cover:     []f64,
	crossings: []u16,
	dense_acc: []f64,
	allocator: mem.Allocator,
}

scanline_scratch_init :: proc(s: ^Scanline_Scratch, band_w: int, allocator := context.allocator) {
	w := max(band_w, 1)
	s.allocator = allocator
	s.area = make([]f64, w, allocator)
	s.cover = make([]f64, w + 1, allocator)
	s.crossings = make([]u16, w, allocator)
	s.dense_acc = make([]f64, w, allocator)
}

scanline_scratch_destroy :: proc(s: ^Scanline_Scratch) {
	if s == nil {
		return
	}
	delete(s.area, s.allocator)
	delete(s.cover, s.allocator)
	delete(s.crossings, s.allocator)
	delete(s.dense_acc, s.allocator)
	s^ = {}
}

@(private)
even_odd_triangle_cov :: #force_inline proc "contextless" (w: f64) -> f64 {
	m := math.mod(abs(w), 2.0)
	if m > 1.0 {
		return gfx.clamp01(2.0 - m)
	}
	return gfx.clamp01(m)
}

@(private)
accumulate_pixel_slice :: #force_inline proc "contextless" (
	scratch: ^Scanline_Scratch,
	px: int,
	ax0, ay0, ax1, ay1: f64,
	dir: i8,
	band_w: int,
) {
	if px < 0 || px >= band_w {
		return
	}
	dy_signed := (ay1 - ay0) * f64(dir)
	xm := clamp(0.5 * (ax0 + ax1) - f64(px), 0.0, 1.0)
	scratch.area[px] += dy_signed * (1.0 - xm)
	scratch.cover[px] += dy_signed
	if scratch.crossings[px] < max(u16) {
		scratch.crossings[px] += 1
	}
}

@(private)
accumulate_row_segment :: proc(
	scratch: ^Scanline_Scratch,
	start_winding: ^f64,
	sx0, sy0, sx1, sy1: f64,
	dir: i8,
	band_w: int,
) {
	bw := f64(band_w)
	ax0 := sx0
	ay0 := sy0
	ax1 := sx1
	ay1 := sy1

	// Fully left of band
	if ax0 <= 0.0 && ax1 <= 0.0 {
		start_winding^ += (ay1 - ay0) * f64(dir)
		return
	}
	// Fully right of band
	if ax0 >= bw && ax1 >= bw {
		return
	}

	// Clip against x = 0.0 if crossing left boundary
	if ax0 < 0.0 || ax1 < 0.0 {
		dx := ax1 - ax0
		if abs(dx) > 1e-18 {
			t0 := (0.0 - ax0) / dx
			y_at_0 := ay0 + (ay1 - ay0) * t0
			if ax0 < 0.0 {
				start_winding^ += (y_at_0 - ay0) * f64(dir)
				ax0 = 0.0
				ay0 = y_at_0
			} else {
				start_winding^ += (ay1 - y_at_0) * f64(dir)
				ax1 = 0.0
				ay1 = y_at_0
			}
		}
	}

	// Clip against x = bw if crossing right boundary
	if ax0 > bw || ax1 > bw {
		dx := ax1 - ax0
		if abs(dx) > 1e-18 {
			t1 := (bw - ax0) / dx
			y_at_bw := ay0 + (ay1 - ay0) * t1
			if ax0 > bw {
				ax0 = bw
				ay0 = y_at_bw
			} else {
				ax1 = bw
				ay1 = y_at_bw
			}
		}
	}

	if abs(ay1 - ay0) <= 1e-15 {
		return
	}

	// Handle horizontal traversal column-by-column
	if abs(ax1 - ax0) <= 1e-12 {
		px := clamp(int(math.floor(0.5 * (ax0 + ax1))), 0, band_w - 1)
		accumulate_pixel_slice(scratch, px, ax0, ay0, ax1, ay1, dir, band_w)
		return
	}

	dx_tot := ax1 - ax0
	dy_tot := ay1 - ay0
	slope_yx := dy_tot / dx_tot

	cur_x := ax0
	cur_y := ay0

	if dx_tot > 0.0 {
		px := clamp(int(math.floor(cur_x)), 0, band_w - 1)
		for px < band_w {
			next_x := min(f64(px + 1), ax1)
			next_y := ay1 if next_x >= ax1 else (ay0 + (next_x - ax0) * slope_yx)
			accumulate_pixel_slice(scratch, px, cur_x, cur_y, next_x, next_y, dir, band_w)
			cur_x = next_x
			cur_y = next_y
			if next_x >= ax1 - 1e-15 {
				break
			}
			px += 1
		}
	} else {
		px := clamp(int(math.floor(cur_x)), 0, band_w - 1)
		if cur_x == f64(px) && px > 0 {
			px -= 1
		}
		for px >= 0 {
			next_x := max(f64(px), ax1)
			next_y := ay1 if next_x <= ax1 else (ay0 + (next_x - ax0) * slope_yx)
			accumulate_pixel_slice(scratch, px, cur_x, cur_y, next_x, next_y, dir, band_w)
			cur_x = next_x
			cur_y = next_y
			if next_x <= ax1 + 1e-15 {
				break
			}
			px -= 1
		}
	}
}

@(private)
Dense_Edge :: struct {
	x0:    f64,
	y0:    f64,
	y1:    f64,
	slope: f64,
	dir:   i8,
}

@(private)
sort_dense_crossings_small :: proc "contextless" (s: []Dense_Crossing) {
	n := len(s)
	for i in 1..<n {
		key := s[i]
		j := i - 1
		for j >= 0 && s[j].x > key.x {
			s[j + 1] = s[j]
			j -= 1
		}
		s[j + 1] = key
	}
}

@(private)
sort_dense_crossings_qsort :: proc "contextless" (slice_in: []Dense_Crossing) {
	s := slice_in
	for len(s) > 24 {
		n := len(s)
		mid := n / 2
		if s[mid].x < s[0].x { s[0], s[mid] = s[mid], s[0] }
		if s[n - 1].x < s[0].x { s[0], s[n - 1] = s[n - 1], s[0] }
		if s[n - 1].x < s[mid].x { s[mid], s[n - 1] = s[n - 1], s[mid] }
		pivot := s[mid].x
		s[mid], s[n - 2] = s[n - 2], s[mid]

		i := 1
		j := n - 3
		for {
			for i < n - 1 && s[i].x < pivot { i += 1 }
			for j > 0 && s[j].x > pivot { j -= 1 }
			if i >= j {
				break
			}
			s[i], s[j] = s[j], s[i]
			i += 1
			j -= 1
		}
		s[i], s[n - 2] = s[n - 2], s[i]

		if i < n - 1 - i {
			if i > 1 {
				sort_dense_crossings_qsort(s[:i])
			}
			s = s[i + 1:]
		} else {
			if n - 1 - i > 1 {
				sort_dense_crossings_qsort(s[i + 1:])
			}
			s = s[:i]
		}
	}
	if len(s) > 1 {
		sort_dense_crossings_small(s)
	}
}

@(private)
sort_dense_crossings_radix :: proc(s: []Dense_Crossing, tmp_buf: ^[dynamic]Dense_Crossing) {
	n := len(s)
	resize(tmp_buf, n)
	src := s
	dst := tmp_buf[:]
	in_tmp := false

	counts: [256]int
	for pass in 0..<8 {
		shift := u32(pass * 8)
		mem.zero_slice(counts[:])
		for c in src {
			b := (transmute(u64)c.x >> shift) & 0xFF
			counts[b] += 1
		}
		uniform := false
		for cnt in counts {
			if cnt == n {
				uniform = true
				break
			}
		}
		if uniform {
			continue
		}
		off := 0
		for i in 0..<256 {
			cnt := counts[i]
			counts[i] = off
			off += cnt
		}
		for c in src {
			b := (transmute(u64)c.x >> shift) & 0xFF
			idx := counts[b]
			counts[b] = idx + 1
			dst[idx] = c
		}
		src, dst = dst, src
		in_tmp = !in_tmp
	}
	if in_tmp {
		copy(s, tmp_buf[:n])
	}
}

@(private)
eval_subscanline_1d_fast :: proc(
	dense_edges: []Dense_Edge,
	y_sub: f64,
	weight: f64,
	rule: Fill_Rule,
	band_w: int,
	out_cov: []f64,
	crossings: ^[dynamic]Dense_Crossing,
	sorted: ^[dynamic]Dense_Crossing,
	radix_tmp: ^[dynamic]Dense_Crossing,
	px_meta: []int, // length 5 * band_w + 1: offsets[bw+1], cursors[bw], pos[bw], neg[bw], net[bw]
) {
	resize(crossings, len(dense_edges))
	cross_buf := crossings[:]
	n_cross := 0

	bw := f64(band_w)
	w_left := 0
	offsets := px_meta[:band_w + 1]
	cursors := px_meta[band_w + 1 : 2 * band_w + 1]
	pos_cnt := px_meta[2 * band_w + 1 : 3 * band_w + 1]
	neg_cnt := px_meta[3 * band_w + 1 : 4 * band_w + 1]
	net_dir := px_meta[4 * band_w + 1 : 5 * band_w + 1]

	counts := offsets[:band_w]
	mem.zero_slice(counts)
	mem.zero_slice(pos_cnt)
	mem.zero_slice(neg_cnt)
	mem.zero_slice(net_dir)

	for de in dense_edges {
		if de.y0 <= y_sub && y_sub < de.y1 {
			xc := de.x0 + (y_sub - de.y0) * de.slope
			if xc <= 0.0 {
				w_left += int(de.dir)
			} else if xc < bw {
				px := clamp(int(xc), 0, band_w - 1)
				counts[px] += 1
				d := int(de.dir)
				net_dir[px] += d
				if d > 0 {
					pos_cnt[px] += d
				} else {
					neg_cnt[px] -= d
				}
				cross_buf[n_cross] = Dense_Crossing{xc, de.dir}
				n_cross += 1
			}
		}
	}

	if n_cross == 0 {
		filled := (w_left != 0) if rule == .Non_Zero else ((abs(w_left) & 1) != 0)
		if filled {
			for px in 0..<band_w {
				out_cov[px] += weight
			}
		}
		return
	}

	// Prefix sum & scatter only for pixels that cannot bypass sorting
	acc_off := 0
	for px in 0..<band_w {
		cnt := counts[px]
		offsets[px] = acc_off
		acc_off += cnt
	}
	offsets[band_w] = acc_off
	copy(cursors, offsets[:band_w])

	resize(sorted, n_cross)
	sorted_buf := sorted[:]
	for i in 0..<n_cross {
		c := cross_buf[i]
		px := clamp(int(c.x), 0, band_w - 1)
		idx := cursors[px]
		cursors[px] = idx + 1
		sorted_buf[idx] = c
	}

	w := w_left
	for px in 0..<band_w {
		start := offsets[px]
		end := offsets[px + 1]
		cnt := end - start
		if cnt == 0 {
			filled := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
			if filled {
				out_cov[px] += weight
			}
			continue
		}
		if rule == .Non_Zero {
			// Exact O(1) solid pixel bypass: winding inside [px, px+1) cannot reach 0
			if (w > 0 && w - neg_cnt[px] > 0) || (w < 0 && w + pos_cnt[px] < 0) {
				out_cov[px] += weight
				w += net_dir[px]
				continue
			}
		}
		if cnt == 1 {
			c := sorted_buf[start]
			cov_px := 0.0
			fpx0 := f64(px)
			if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
				cov_px += c.x - fpx0
			}
			w += int(c.dir)
			if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
				cov_px += (fpx0 + 1.0) - c.x
			}
			out_cov[px] += cov_px * weight
			continue
		}

		bucket := sorted_buf[start:end]
		if cnt <= 24 {
			sort_dense_crossings_small(bucket)
		} else if cnt >= 2048 {
			sort_dense_crossings_radix(bucket, radix_tmp)
		} else {
			sort_dense_crossings_qsort(bucket)
		}

		cov_px := 0.0
		prev_x := f64(px)
		for c in bucket {
			if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
				cov_px += c.x - prev_x
			}
			w += int(c.dir)
			prev_x = c.x
		}
		if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
			cov_px += (f64(px) + 1.0) - prev_x
		}
		out_cov[px] += cov_px * weight
	}
}

@(private)
rasterize_dense_row_fallback :: proc(
	row_edges: []Band_Edge,
	row_y0, row_y1: f64,
	rule: Fill_Rule,
	band_w: int,
	scratch: ^Scanline_Scratch,
	out_cov: []f32,
	dense_edges: ^[dynamic]Dense_Edge,
	crossings: ^[dynamic]Dense_Crossing,
	sorted: ^[dynamic]Dense_Crossing,
	radix_tmp: ^[dynamic]Dense_Crossing,
	offsets: []int,
	ys: ^[dynamic]f64,
) {
	acc := scratch.dense_acc[:band_w]
	mem.zero_slice(acc)

	clear(dense_edges)
	reserve(dense_edges, len(row_edges))
	for e in row_edges {
		dy := e.y1 - e.y0
		slope := (e.x1 - e.x0) / dy if dy > 1e-18 else 0.0
		append(dense_edges, Dense_Edge{
			x0    = e.x0,
			y0    = e.y0,
			y1    = e.y1,
			slope = slope,
			dir   = e.dir,
		})
	}

	if len(row_edges) <= DENSE_EXACT_EDGE_THRESHOLD {
		// Exact slab integration using edge y-breakpoints merged with uniform 1/16 sub-slabs
		clear(ys)
		append(ys, row_y0, row_y1)
		for s in 1..<DENSE_SUBSCANLINES {
			append(ys, row_y0 + f64(s) / f64(DENSE_SUBSCANLINES))
		}
		for e in row_edges {
			if e.y0 > row_y0 && e.y0 < row_y1 {
				append(ys, e.y0)
			}
			if e.y1 > row_y0 && e.y1 < row_y1 {
				append(ys, e.y1)
			}
		}
		slice.sort(ys[:])

		prev_y := ys[0]
		for i in 1..<len(ys^) {
			cur_y := ys[i]
			slab_h := cur_y - prev_y
			if slab_h > 1e-13 {
				eval_subscanline_1d_fast(dense_edges[:], 0.5 * (prev_y + cur_y), slab_h, rule, band_w, acc, crossings, sorted, radix_tmp, offsets)
				prev_y = cur_y
			}
		}
	} else {
		// Deterministic 16-subscanline exact 1D sweep for massive crossing counts
		w := 1.0 / f64(DENSE_SUBSCANLINES)
		for s in 0..<DENSE_SUBSCANLINES {
			y_sub := row_y0 + (f64(s) + 0.5) * w
			eval_subscanline_1d_fast(dense_edges[:], y_sub, w, rule, band_w, acc, crossings, sorted, radix_tmp, offsets)
		}
	}

	for px in 0..<band_w {
		out_cov[px] = f32(gfx.clamp01(acc[px]))
	}
}

// rasterize_band_edges computes analytic pixel coverage [0, 1] for all rows [0..<band_h]
// in the band, automatically switching any row with dense multi-edge pixel crossings to
// deterministic exact super-sampling fallback.
rasterize_band_edges :: proc(
	edges: []Band_Edge,
	rule: Fill_Rule,
	band_w, band_h: int,
	scratch: ^Scanline_Scratch,
	out_cov: []f32,
	cov_scale := 1.0,
) {
	if band_w <= 0 || band_h <= 0 || len(out_cov) < band_w * band_h {
		return
	}
	if len(edges) == 0 || cov_scale <= 0.0 {
		mem.zero_slice(out_cov[:band_w * band_h])
		return
	}

	scale_f32 := f32(gfx.clamp01(cov_scale))
	use_aet := len(edges) > 64 && band_h > 1

	row_edges := make([dynamic]Band_Edge, 0, min(len(edges), 256), context.temp_allocator)
	defer delete(row_edges)

	dense_edges := make([dynamic]Dense_Edge, 0, 0, context.temp_allocator)
	defer delete(dense_edges)
	dense_crossings := make([dynamic]Dense_Crossing, 0, 128, context.temp_allocator)
	defer delete(dense_crossings)
	dense_sorted := make([dynamic]Dense_Crossing, 0, 0, context.temp_allocator)
	defer delete(dense_sorted)
	radix_tmp := make([dynamic]Dense_Crossing, 0, 0, context.temp_allocator)
	defer delete(radix_tmp)
	dense_offsets := make([]int, 5 * band_w + 1, context.temp_allocator)
	defer delete(dense_offsets, context.temp_allocator)
	dense_ys := make([dynamic]f64, 0, 96, context.temp_allocator)
	defer delete(dense_ys)

	bucket_head: []int
	edge_next: []int
	if use_aet {
		bucket_head = make([]int, band_h, context.temp_allocator)
		edge_next = make([]int, len(edges), context.temp_allocator)
		for &bh in bucket_head {
			bh = -1
		}
		bh_f := f64(band_h)
		for e, ei in edges {
			if e.y1 <= 0.0 || e.y0 >= bh_f {
				continue
			}
			r0 := clamp(int(math.floor(e.y0)), 0, band_h - 1)
			edge_next[ei] = bucket_head[r0]
			bucket_head[r0] = ei
		}
	}
	defer if use_aet {
		delete(bucket_head, context.temp_allocator)
		delete(edge_next, context.temp_allocator)
	}

	for row in 0..<band_h {
		row_y0 := f64(row)
		row_y1 := row_y0 + 1.0
		row_out := out_cov[row * band_w : (row + 1) * band_w]

		if use_aet {
			idx := 0
			for idx < len(row_edges) {
				if row_edges[idx].y1 <= row_y0 {
					unordered_remove(&row_edges, idx)
				} else {
					idx += 1
				}
			}
			cur := bucket_head[row]
			for cur != -1 {
				append(&row_edges, edges[cur])
				cur = edge_next[cur]
			}
		} else {
			clear(&row_edges)
			for e in edges {
				if e.y0 < row_y1 && e.y1 > row_y0 {
					append(&row_edges, e)
				}
			}
		}

		if len(row_edges) == 0 {
			mem.zero_slice(row_out)
			continue
		}

		mem.zero_slice(scratch.area[:band_w])
		mem.zero_slice(scratch.cover[:band_w + 1])
		mem.zero_slice(scratch.crossings[:band_w])
		start_winding := 0.0

		for e in row_edges {
			sy0 := max(e.y0, row_y0)
			sy1 := min(e.y1, row_y1)
			if sy1 <= sy0 {
				continue
			}
			inv_dy := 1.0 / (e.y1 - e.y0)
			sx0 := e.x0 if sy0 == e.y0 else (e.x0 + (sy0 - e.y0) * (e.x1 - e.x0) * inv_dy)
			sx1 := e.x1 if sy1 == e.y1 else (e.x0 + (sy1 - e.y0) * (e.x1 - e.x0) * inv_dy)
			accumulate_row_segment(scratch, &start_winding, sx0, sy0, sx1, sy1, e.dir, band_w)
		}

		has_dense := false
		for px in 0..<band_w {
			if scratch.crossings[px] >= 2 {
				has_dense = true
				break
			}
		}

		if has_dense {
			rasterize_dense_row_fallback(row_edges[:], row_y0, row_y1, rule, band_w, scratch, row_out, &dense_edges, &dense_crossings, &dense_sorted, &radix_tmp, dense_offsets, &dense_ys)
		} else {
			w := start_winding
			for px in 0..<band_w {
				cov_val := w + scratch.area[px]
				w += scratch.cover[px]
				if rule == .Non_Zero {
					row_out[px] = f32(gfx.clamp01(abs(cov_val)))
				} else {
					row_out[px] = f32(even_odd_triangle_cov(cov_val))
				}
			}
		}

		if scale_f32 < 1.0 {
			for px in 0..<band_w {
				row_out[px] *= scale_f32
			}
		}
	}
}
