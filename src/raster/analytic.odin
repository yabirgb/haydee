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
	v := abs(w)
	m := v - 2.0 * math.floor(0.5 * v)
	if m > 1.0 {
		return gfx.clamp01(2.0 - m)
	}
	return gfx.clamp01(m)
}

@(private)
accumulate_pixel_slice :: #force_inline proc "contextless" (
	scratch: ^Scanline_Scratch,
	local_px: int,
	px_world_f64: f64,
	ax0, ay0, ax1, ay1: f64,
	dir: i8,
	vw: int,
) {
	if local_px < 0 || local_px >= vw {
		return
	}
	dy_signed := (ay1 - ay0) * f64(dir)
	xm := clamp(0.5 * (ax0 + ax1) - px_world_f64, 0.0, 1.0)
	scratch.area[local_px] += dy_signed * (1.0 - xm)
	scratch.cover[local_px] += dy_signed
	if scratch.crossings[local_px] < max(u16) {
		scratch.crossings[local_px] += 1
	}
}

@(private)
accumulate_row_segment :: proc(
	scratch: ^Scanline_Scratch,
	start_winding: ^f64,
	sx0, sy0, sx1, sy1: f64,
	dir: i8,
	vx0: int,
	vw: int,
) {
	x_lo := f64(vx0)
	x_hi := f64(vx0 + vw)
	ax0 := sx0
	ay0 := sy0
	ax1 := sx1
	ay1 := sy1

	// Fully left of window
	if ax0 <= x_lo && ax1 <= x_lo {
		start_winding^ += (ay1 - ay0) * f64(dir)
		return
	}
	// Fully right of window
	if ax0 >= x_hi && ax1 >= x_hi {
		return
	}

	// Clip against x = x_lo if crossing left boundary
	if ax0 < x_lo || ax1 < x_lo {
		dx := ax1 - ax0
		if abs(dx) > 1e-18 {
			t0 := (x_lo - ax0) / dx
			y_at_0 := ay0 + (ay1 - ay0) * t0
			if ax0 < x_lo {
				start_winding^ += (y_at_0 - ay0) * f64(dir)
				ax0 = x_lo
				ay0 = y_at_0
			} else {
				start_winding^ += (ay1 - y_at_0) * f64(dir)
				ax1 = x_lo
				ay1 = y_at_0
			}
		}
	}

	// Clip against x = x_hi if crossing right boundary
	if ax0 > x_hi || ax1 > x_hi {
		dx := ax1 - ax0
		if abs(dx) > 1e-18 {
			t1 := (x_hi - ax0) / dx
			y_at_hi := ay0 + (ay1 - ay0) * t1
			if ax0 > x_hi {
				ax0 = x_hi
				ay0 = y_at_hi
			} else {
				ax1 = x_hi
				ay1 = y_at_hi
			}
		}
	}

	if abs(ay1 - ay0) <= 1e-15 {
		return
	}

	if abs(ax1 - ax0) <= 1e-12 {
		lpx := clamp(int(math.floor(0.5 * (ax0 + ax1) - x_lo)), 0, vw - 1)
		accumulate_pixel_slice(scratch, lpx, f64(vx0 + lpx), ax0, ay0, ax1, ay1, dir, vw)
		return
	}

	dx_tot := ax1 - ax0
	dy_tot := ay1 - ay0
	slope_yx := dy_tot / dx_tot

	cur_x := ax0
	cur_y := ay0

	if dx_tot > 0.0 {
		lpx := clamp(int(math.floor(cur_x - x_lo)), 0, vw - 1)
		for lpx < vw {
			wpx := f64(vx0 + lpx)
			next_x := min(wpx + 1.0, ax1)
			next_y := ay1 if next_x >= ax1 else (ay0 + (next_x - ax0) * slope_yx)
			accumulate_pixel_slice(scratch, lpx, wpx, cur_x, cur_y, next_x, next_y, dir, vw)
			cur_x = next_x
			cur_y = next_y
			if next_x >= ax1 - 1e-15 {
				break
			}
			lpx += 1
		}
	} else {
		lpx := clamp(int(math.floor(cur_x - x_lo)), 0, vw - 1)
		if cur_x == f64(vx0 + lpx) && lpx > 0 {
			lpx -= 1
		}
		for lpx >= 0 {
			wpx := f64(vx0 + lpx)
			next_x := max(wpx, ax1)
			next_y := ay1 if next_x <= ax1 else (ay0 + (next_x - ax0) * slope_yx)
			accumulate_pixel_slice(scratch, lpx, wpx, cur_x, cur_y, next_x, next_y, dir, vw)
			cur_x = next_x
			cur_y = next_y
			if next_x <= ax1 + 1e-15 {
				break
			}
			lpx -= 1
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
sort_dense_crossings_small :: proc "contextless" (s: #soa[]Dense_Crossing) {
	n := len(s)
	for i in 1..<n {
		kx := s.x[i]
		kd := s.dir[i]
		j := i - 1
		for j >= 0 && s.x[j] > kx {
			s.x[j + 1] = s.x[j]
			s.dir[j + 1] = s.dir[j]
			j -= 1
		}
		s.x[j + 1] = kx
		s.dir[j + 1] = kd
	}
}

@(private)
sort_dense_crossings_qsort :: proc "contextless" (slice_in: #soa[]Dense_Crossing) {
	s := slice_in
	for len(s) > 24 {
		n := len(s)
		mid := n / 2
		if s.x[mid] < s.x[0] { s[0], s[mid] = s[mid], s[0] }
		if s.x[n - 1] < s.x[0] { s[0], s[n - 1] = s[n - 1], s[0] }
		if s.x[n - 1] < s.x[mid] { s[mid], s[n - 1] = s[n - 1], s[mid] }
		pivot := s.x[mid]
		s[mid], s[n - 2] = s[n - 2], s[mid]

		i := 1
		j := n - 3
		for {
			for i < n - 1 && s.x[i] < pivot { i += 1 }
			for j > 0 && s.x[j] > pivot { j -= 1 }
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
sort_dense_crossings_radix :: proc(s: #soa[]Dense_Crossing, tmp_buf: ^#soa[dynamic]Dense_Crossing) {
	n := len(s)
	resize(tmp_buf, n)
	src := s
	dst := tmp_buf[:]
	in_tmp := false

	counts: [256]int
	for pass in 0..<8 {
		shift := u32(pass * 8)
		mem.zero_slice(counts[:])
		for xi in src.x[:n] {
			b := (transmute(u64)xi >> shift) & 0xFF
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
		for i in 0..<n {
			xv := src.x[i]
			b := (transmute(u64)xv >> shift) & 0xFF
			idx := counts[b]
			counts[b] = idx + 1
			dst.x[idx] = xv
			dst.dir[idx] = src.dir[i]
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
	dense_edges: #soa[]Dense_Edge,
	y_sub: f64,
	weight: f64,
	rule: Fill_Rule,
	vx0: int,
	vw: int,
	out_cov: []f64,
	crossings: ^#soa[dynamic]Dense_Crossing,
	sorted: ^#soa[dynamic]Dense_Crossing,
	radix_tmp: ^#soa[dynamic]Dense_Crossing,
	px_meta: []int, // length 5 * vw + 1: offsets[vw+1], cursors[vw], pos[vw], neg[vw], net[vw]
) {
	resize(crossings, len(dense_edges))
	cross_buf := crossings[:]
	n_cross := 0

	x_lo := f64(vx0)
	x_hi := f64(vx0 + vw)
	w_left := 0
	offsets := px_meta[:vw + 1]
	cursors := px_meta[vw + 1 : 2 * vw + 1]
	pos_cnt := px_meta[2 * vw + 1 : 3 * vw + 1]
	neg_cnt := px_meta[3 * vw + 1 : 4 * vw + 1]
	net_dir := px_meta[4 * vw + 1 : 5 * vw + 1]

	counts := offsets[:vw]
	mem.zero_slice(counts)
	mem.zero_slice(pos_cnt)
	mem.zero_slice(neg_cnt)
	mem.zero_slice(net_dir)

	n_de := len(dense_edges)
	de_y0 := dense_edges.y0[:n_de]
	de_y1 := dense_edges.y1[:n_de]
	de_x0 := dense_edges.x0[:n_de]
	de_sl := dense_edges.slope[:n_de]
	de_dr := dense_edges.dir[:n_de]
	for di in 0..<n_de {
		y0v := de_y0[di]
		if y0v <= y_sub && y_sub < de_y1[di] {
			xc := de_x0[di] + (y_sub - y0v) * de_sl[di]
			d_i8 := de_dr[di]
			if xc <= x_lo {
				w_left += int(d_i8)
			} else if xc < x_hi {
				lpx := clamp(int(xc - x_lo), 0, vw - 1)
				counts[lpx] += 1
				d := int(d_i8)
				net_dir[lpx] += d
				if d > 0 {
					pos_cnt[lpx] += d
				} else {
					neg_cnt[lpx] -= d
				}
				cross_buf.x[n_cross] = xc
				cross_buf.dir[n_cross] = d_i8
				n_cross += 1
			}
		}
	}

	if n_cross == 0 {
		filled := (w_left != 0) if rule == .Non_Zero else ((abs(w_left) & 1) != 0)
		if filled {
			for lpx in 0..<vw {
				out_cov[lpx] += weight
			}
		}
		return
	}

	acc_off := 0
	for lpx in 0..<vw {
		cnt := counts[lpx]
		offsets[lpx] = acc_off
		acc_off += cnt
	}
	offsets[vw] = acc_off
	copy(cursors, offsets[:vw])

	resize(sorted, n_cross)
	sorted_buf := sorted[:]
	for i in 0..<n_cross {
		cx := cross_buf.x[i]
		lpx := clamp(int(cx - x_lo), 0, vw - 1)
		idx := cursors[lpx]
		cursors[lpx] = idx + 1
		sorted_buf.x[idx] = cx
		sorted_buf.dir[idx] = cross_buf.dir[i]
	}

	w := w_left
	for lpx in 0..<vw {
		start := offsets[lpx]
		end := offsets[lpx + 1]
		cnt := end - start
		if cnt == 0 {
			filled := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
			if filled {
				out_cov[lpx] += weight
			}
			continue
		}
		if rule == .Non_Zero {
			if (w > 0 && w - neg_cnt[lpx] > 0) || (w < 0 && w + pos_cnt[lpx] < 0) {
				out_cov[lpx] += weight
				w += net_dir[lpx]
				continue
			}
		}
		fpx0 := f64(vx0 + lpx)
		if cnt == 1 {
			cx := sorted_buf.x[start]
			cov_px := 0.0
			if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
				cov_px += cx - fpx0
			}
			w += int(sorted_buf.dir[start])
			if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
				cov_px += (fpx0 + 1.0) - cx
			}
			out_cov[lpx] += cov_px * weight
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
		prev_x := fpx0
		bx := bucket.x[:cnt]
		bdir := bucket.dir[:cnt]
		for bi in 0..<cnt {
			cx := bx[bi]
			if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
				cov_px += cx - prev_x
			}
			w += int(bdir[bi])
			prev_x = cx
		}
		if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
			cov_px += (fpx0 + 1.0) - prev_x
		}
		out_cov[lpx] += cov_px * weight
	}
}

@(private)
rasterize_dense_row_fallback :: proc(
	row_edges: #soa[]Band_Edge,
	row_y0, row_y1: f64,
	rule: Fill_Rule,
	vx0: int,
	vw: int,
	scratch: ^Scanline_Scratch,
	out_cov: []f32,
	dense_edges: ^#soa[dynamic]Dense_Edge,
	crossings: ^#soa[dynamic]Dense_Crossing,
	sorted: ^#soa[dynamic]Dense_Crossing,
	radix_tmp: ^#soa[dynamic]Dense_Crossing,
	offsets: []int,
	ys: ^[dynamic]f64,
) {
	acc := scratch.dense_acc[:vw]
	mem.zero_slice(acc)

	n_re := len(row_edges)
	resize(dense_edges, n_re)
	re_x0 := row_edges.x0[:n_re]
	re_y0 := row_edges.y0[:n_re]
	re_x1 := row_edges.x1[:n_re]
	re_y1 := row_edges.y1[:n_re]
	re_dr := row_edges.dir[:n_re]
	for ri in 0..<n_re {
		ey0 := re_y0[ri]
		ey1 := re_y1[ri]
		dy := ey1 - ey0
		slope := (re_x1[ri] - re_x0[ri]) / dy if dy > 1e-18 else 0.0
		dense_edges.x0[ri] = re_x0[ri]
		dense_edges.y0[ri] = ey0
		dense_edges.y1[ri] = ey1
		dense_edges.slope[ri] = slope
		dense_edges.dir[ri] = re_dr[ri]
	}

	if n_re <= DENSE_EXACT_EDGE_THRESHOLD {
		clear(ys)
		append(ys, row_y0, row_y1)
		for s in 1..<DENSE_SUBSCANLINES {
			append(ys, row_y0 + f64(s) / f64(DENSE_SUBSCANLINES))
		}
		for ri in 0..<n_re {
			ey0 := re_y0[ri]
			ey1 := re_y1[ri]
			if ey0 > row_y0 && ey0 < row_y1 {
				append(ys, ey0)
			}
			if ey1 > row_y0 && ey1 < row_y1 {
				append(ys, ey1)
			}
		}
		slice.sort(ys[:])

		prev_y := ys[0]
		for i in 1..<len(ys^) {
			cur_y := ys[i]
			slab_h := cur_y - prev_y
			if slab_h > 1e-13 {
				eval_subscanline_1d_fast(dense_edges[:], 0.5 * (prev_y + cur_y), slab_h, rule, vx0, vw, acc, crossings, sorted, radix_tmp, offsets)
				prev_y = cur_y
			}
		}
	} else {
		w := 1.0 / f64(DENSE_SUBSCANLINES)
		for s in 0..<DENSE_SUBSCANLINES {
			y_sub := row_y0 + (f64(s) + 0.5) * w
			eval_subscanline_1d_fast(dense_edges[:], y_sub, w, rule, vx0, vw, acc, crossings, sorted, radix_tmp, offsets)
		}
	}

	for lpx in 0..<vw {
		out_cov[lpx] = f32(gfx.clamp01(acc[lpx]))
	}
}

// rasterize_band_edges_window computes analytic pixel coverage [0, 1] for a tight window
// [vx0..vx1) x [vy0..vy1) inside [0..band_w) x [0..band_h), writing vw * vh elements to out_cov.
@(private)
rasterize_band_edges_window :: proc(
	edges: []Band_Edge,
	rule: Fill_Rule,
	band_w, band_h: int,
	vx0, vy0, vx1, vy1: int,
	scratch: ^Scanline_Scratch,
	out_cov: []f32,
	cov_scale := 1.0,
) {
	vw := vx1 - vx0
	vh := vy1 - vy0
	if band_w <= 0 || band_h <= 0 || vw <= 0 || vh <= 0 || len(out_cov) < vw * vh {
		return
	}
	if len(edges) == 0 || cov_scale <= 0.0 {
		mem.zero_slice(out_cov[:vw * vh])
		return
	}

	scale_f32 := f32(gfx.clamp01(cov_scale))
	use_aet := len(edges) > 64 && vh > 1

	row_edges := make(#soa[dynamic]Band_Edge, 0, min(len(edges), 256), context.temp_allocator)
	defer delete(row_edges)

	dense_inited := false
	dense_edges: #soa[dynamic]Dense_Edge
	dense_crossings: #soa[dynamic]Dense_Crossing
	dense_sorted: #soa[dynamic]Dense_Crossing
	radix_tmp: #soa[dynamic]Dense_Crossing
	dense_offsets: []int
	dense_ys: [dynamic]f64
	defer if dense_inited {
		delete(dense_edges)
		delete(dense_crossings)
		delete(dense_sorted)
		delete(radix_tmp)
		delete(dense_offsets, context.temp_allocator)
		delete(dense_ys)
	}

	bucket_head: []int
	edge_next: []int
	if use_aet {
		bucket_head = make([]int, vh, context.temp_allocator)
		edge_next = make([]int, len(edges), context.temp_allocator)
		for &bh in bucket_head {
			bh = -1
		}
		vy0_f := f64(vy0)
		vy1_f := f64(vy1)
		for e, ei in edges {
			if e.y1 <= vy0_f || e.y0 >= vy1_f {
				continue
			}
			r0 := clamp(int(math.floor(e.y0)), vy0, vy1 - 1) - vy0
			edge_next[ei] = bucket_head[r0]
			bucket_head[r0] = ei
		}
	}
	defer if use_aet {
		delete(bucket_head, context.temp_allocator)
		delete(edge_next, context.temp_allocator)
	}

	for row in vy0..<vy1 {
		row_y0 := f64(row)
		row_y1 := row_y0 + 1.0
		lrow := row - vy0
		row_out := out_cov[lrow * vw : (lrow + 1) * vw]

		if use_aet {
			idx := 0
			for idx < len(row_edges) {
				if row_edges.y1[idx] <= row_y0 {
					unordered_remove(&row_edges, idx)
				} else {
					idx += 1
				}
			}
			cur := bucket_head[lrow]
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

		n_re := len(row_edges)
		if n_re == 0 {
			mem.zero_slice(row_out)
			continue
		}

		mem.zero_slice(scratch.area[:vw])
		mem.zero_slice(scratch.cover[:vw + 1])
		mem.zero_slice(scratch.crossings[:vw])
		start_winding := 0.0

		re_x0 := row_edges.x0[:n_re]
		re_y0 := row_edges.y0[:n_re]
		re_x1 := row_edges.x1[:n_re]
		re_y1 := row_edges.y1[:n_re]
		re_dr := row_edges.dir[:n_re]
		for ri in 0..<n_re {
			ey0 := re_y0[ri]
			ey1 := re_y1[ri]
			sy0 := max(ey0, row_y0)
			sy1 := min(ey1, row_y1)
			if sy1 <= sy0 {
				continue
			}
			ex0 := re_x0[ri]
			ex1 := re_x1[ri]
			sx0 := ex0
			sx1 := ex1
			if sy0 != ey0 || sy1 != ey1 {
				slope := (ex1 - ex0) / (ey1 - ey0)
				if sy0 != ey0 {
					sx0 = ex0 + (sy0 - ey0) * slope
				}
				if sy1 != ey1 {
					sx1 = ex0 + (sy1 - ey0) * slope
				}
			}
			accumulate_row_segment(scratch, &start_winding, sx0, sy0, sx1, sy1, re_dr[ri], vx0, vw)
		}

		has_dense := false
		for lpx in 0..<vw {
			if scratch.crossings[lpx] >= 2 {
				has_dense = true
				break
			}
		}

		if has_dense {
			if !dense_inited {
				dense_edges = make(#soa[dynamic]Dense_Edge, 0, 0, context.temp_allocator)
				dense_crossings = make(#soa[dynamic]Dense_Crossing, 0, 128, context.temp_allocator)
				dense_sorted = make(#soa[dynamic]Dense_Crossing, 0, 0, context.temp_allocator)
				radix_tmp = make(#soa[dynamic]Dense_Crossing, 0, 0, context.temp_allocator)
				dense_offsets = make([]int, 5 * vw + 1, context.temp_allocator)
				dense_ys = make([dynamic]f64, 0, 96, context.temp_allocator)
				dense_inited = true
			}
			rasterize_dense_row_fallback(row_edges[:], row_y0, row_y1, rule, vx0, vw, scratch, row_out, &dense_edges, &dense_crossings, &dense_sorted, &radix_tmp, dense_offsets, &dense_ys)
		} else {
			w := start_winding
			for lpx in 0..<vw {
				cov_val := w + scratch.area[lpx]
				w += scratch.cover[lpx]
				if rule == .Non_Zero {
					row_out[lpx] = f32(gfx.clamp01(abs(cov_val)))
				} else {
					row_out[lpx] = f32(even_odd_triangle_cov(cov_val))
				}
			}
		}

		if scale_f32 < 1.0 {
			for lpx in 0..<vw {
				row_out[lpx] *= scale_f32
			}
		}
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
	rasterize_band_edges_window(edges, rule, band_w, band_h, 0, 0, band_w, band_h, scratch, out_cov, cov_scale)
}
