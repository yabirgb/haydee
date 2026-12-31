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

@(private)
Row_Active_Edge :: struct {
	x0:    f64,
	y0:    f64,
	x1:    f64,
	y1:    f64,
	slope: f64,
	dir:   i8,
}

// Scanline_Scratch holds reusable per-band temporary buffers for analytic + fallback rasterization.
Scanline_Scratch :: struct {
	area:        []f64,
	cover:       []f64,
	crossings:   []u16,
	last_y0:     []f64,
	last_y1:     []f64,
	last_dir:    []i8,
	needs_dense: []bool,
	dense_acc:   []f64,
	row_edges:   #soa[dynamic]Row_Active_Edge,
	allocator:   mem.Allocator,
}

scanline_scratch_init :: proc(s: ^Scanline_Scratch, band_w: int, allocator := context.allocator) {
	w := max(band_w, 1)
	s.allocator = allocator
	s.area = make([]f64, w, allocator)
	s.cover = make([]f64, w + 1, allocator)
	s.crossings = make([]u16, w, allocator)
	s.last_y0 = make([]f64, w, allocator)
	s.last_y1 = make([]f64, w, allocator)
	s.last_dir = make([]i8, w, allocator)
	s.needs_dense = make([]bool, w, allocator)
	s.dense_acc = make([]f64, w, allocator)
	s.row_edges = make(#soa[dynamic]Row_Active_Edge, 0, 256, allocator)
}

scanline_scratch_destroy :: proc(s: ^Scanline_Scratch) {
	if s == nil {
		return
	}
	delete(s.area, s.allocator)
	delete(s.cover, s.allocator)
	delete(s.crossings, s.allocator)
	delete(s.last_y0, s.allocator)
	delete(s.last_y1, s.allocator)
	delete(s.last_dir, s.allocator)
	delete(s.needs_dense, s.allocator)
	delete(s.dense_acc, s.allocator)
	delete(s.row_edges)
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
	row_has_dense: ^bool,
) {
	if local_px < 0 || local_px >= vw {
		return
	}
	dy_signed := (ay1 - ay0) * f64(dir)
	xm := clamp(0.5 * (ax0 + ax1) - px_world_f64, 0.0, 1.0)
	scratch.area[local_px] += dy_signed * (1.0 - xm)
	scratch.cover[local_px] += dy_signed
	c := scratch.crossings[local_px]
	if c == 0 {
		scratch.crossings[local_px] = 1
		scratch.last_y0[local_px] = ay0
		scratch.last_y1[local_px] = ay1
		scratch.last_dir[local_px] = dir
		scratch.needs_dense[local_px] = false
	} else {
		if c < max(u16) {
			scratch.crossings[local_px] = c + 1
		}
		if !scratch.needs_dense[local_px] {
			if dir == scratch.last_dir[local_px] && (ay0 >= scratch.last_y1[local_px] - 1e-12 || ay1 <= scratch.last_y0[local_px] + 1e-12) {
				if ay0 < scratch.last_y0[local_px] { scratch.last_y0[local_px] = ay0 }
				if ay1 > scratch.last_y1[local_px] { scratch.last_y1[local_px] = ay1 }
			} else {
				scratch.needs_dense[local_px] = true
				row_has_dense^ = true
			}
		}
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
	row_has_dense: ^bool,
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

	// Fast single-column path (true for ~80% of curve/glyph/vertical segments):
	// avoids f64 division, math.floor, and pixel-stepping loop entirely!
	px0 := clamp(int(ax0 - x_lo), 0, vw - 1)
	px1 := clamp(int(ax1 - x_lo), 0, vw - 1)
	if px0 == px1 {
		accumulate_pixel_slice(scratch, px0, f64(vx0 + px0), ax0, ay0, ax1, ay1, dir, vw, row_has_dense)
		return
	}

	if abs(ax1 - ax0) <= 1e-12 {
		lpx := clamp(int(math.floor(0.5 * (ax0 + ax1) - x_lo)), 0, vw - 1)
		accumulate_pixel_slice(scratch, lpx, f64(vx0 + lpx), ax0, ay0, ax1, ay1, dir, vw, row_has_dense)
		return
	}

	dx_tot := ax1 - ax0
	dy_tot := ay1 - ay0
	slope_yx := dy_tot / dx_tot

	cur_x := ax0
	cur_y := ay0

	if dx_tot > 0.0 {
		lpx := px0
		for lpx < vw {
			wpx := f64(vx0 + lpx)
			next_x := min(wpx + 1.0, ax1)
			next_y := ay1 if next_x >= ax1 else (ay0 + (next_x - ax0) * slope_yx)
			accumulate_pixel_slice(scratch, lpx, wpx, cur_x, cur_y, next_x, next_y, dir, vw, row_has_dense)
			cur_x = next_x
			cur_y = next_y
			if next_x >= ax1 - 1e-15 {
				break
			}
			lpx += 1
		}
	} else {
		lpx := px0
		if cur_x == f64(vx0 + lpx) && lpx > 0 {
			lpx -= 1
		}
		for lpx >= 0 {
			wpx := f64(vx0 + lpx)
			next_x := max(wpx, ax1)
			next_y := ay1 if next_x <= ax1 else (ay0 + (next_x - ax0) * slope_yx)
			accumulate_pixel_slice(scratch, lpx, wpx, cur_x, cur_y, next_x, next_y, dir, vw, row_has_dense)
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
	dense_edges: #soa[]Row_Active_Edge,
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
	if cap(crossings) < len(dense_edges) {
		reserve(crossings, len(dense_edges))
	}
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
	#no_bounds_check for di in 0..<n_de {
		y0v := de_y0[di]
		if y0v <= y_sub && y_sub < de_y1[di] {
			xc := de_x0[di] + (y_sub - y0v) * de_sl[di]
			d_i8 := de_dr[di]
			if xc <= x_lo {
				w_left += int(d_i8)
			} else if xc < x_hi {
				lpx := int(xc - x_lo)
				if lpx < 0 { lpx = 0 } else if lpx >= vw { lpx = vw - 1 }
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
			#no_bounds_check for lpx in 0..<vw {
				out_cov[lpx] += weight
			}
		}
		return
	}

	acc_off := 0
	#no_bounds_check for lpx in 0..<vw {
		cnt := counts[lpx]
		offsets[lpx] = acc_off
		acc_off += cnt
	}
	offsets[vw] = acc_off
	copy(cursors, offsets[:vw])

	resize(sorted, n_cross)
	sorted_buf := sorted[:]
	#no_bounds_check for i in 0..<n_cross {
		cx := cross_buf.x[i]
		lpx := int(cx - x_lo)
		if lpx < 0 { lpx = 0 } else if lpx >= vw { lpx = vw - 1 }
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
	row_edges: #soa[]Row_Active_Edge,
	row_y0, row_y1: f64,
	rule: Fill_Rule,
	vx0: int,
	vw: int,
	scratch: ^Scanline_Scratch,
	out_cov: []f32,
	crossings: ^#soa[dynamic]Dense_Crossing,
	sorted: ^#soa[dynamic]Dense_Crossing,
	radix_tmp: ^#soa[dynamic]Dense_Crossing,
	offsets: []int,
	ys: ^[dynamic]f64,
) {
	acc := scratch.dense_acc[:vw]
	mem.zero_slice(acc)

	n_re := len(row_edges)
	re_y0 := row_edges.y0[:n_re]
	re_y1 := row_edges.y1[:n_re]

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
				eval_subscanline_1d_fast(row_edges, 0.5 * (prev_y + cur_y), slab_h, rule, vx0, vw, acc, crossings, sorted, radix_tmp, offsets)
				prev_y = cur_y
			}
		}
	} else {
		w := 1.0 / f64(DENSE_SUBSCANLINES)
		for s in 0..<DENSE_SUBSCANLINES {
			y_sub := row_y0 + (f64(s) + 0.5) * w
			eval_subscanline_1d_fast(row_edges, y_sub, w, rule, vx0, vw, acc, crossings, sorted, radix_tmp, offsets)
		}
	}

	for lpx in 0..<vw {
		out_cov[lpx] = f32(gfx.clamp01(acc[lpx]))
	}
}

@(private)
eval_single_pixel_subscanline :: #force_inline proc "contextless" (
	local_edges: []Dense_Edge,
	left_partials: []Dense_Edge,
	base_w_left: int,
	px_lo: f64,
	y_sub: f64,
	rule: Fill_Rule,
	cross_x: []f64,
	cross_d: []i8,
) -> f64 {
	w := base_w_left
	for e in left_partials {
		if e.y0 <= y_sub && y_sub < e.y1 {
			w += int(e.dir)
		}
	}

	px_hi := px_lo + 1.0
	nc := 0
	for e in local_edges {
		if e.y0 <= y_sub && y_sub < e.y1 {
			xc := e.x0 + (y_sub - e.y0) * e.slope
			if xc <= px_lo {
				w += int(e.dir)
			} else if xc < px_hi {
				cross_x[nc] = xc
				cross_d[nc] = e.dir
				nc += 1
			}
		}
	}

	if nc == 0 {
		filled := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
		return 1.0 if filled else 0.0
	}

	// Insertion sort tiny crossing array (typically 1..8 crossings)
	for i in 1..<nc {
		kx := cross_x[i]
		kd := cross_d[i]
		j := i - 1
		for j >= 0 && cross_x[j] > kx {
			cross_x[j + 1] = cross_x[j]
			cross_d[j + 1] = cross_d[j]
			j -= 1
		}
		cross_x[j + 1] = kx
		cross_d[j + 1] = kd
	}

	cov_px := 0.0
	prev_x := px_lo
	for i in 0..<nc {
		cx := cross_x[i]
		if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
			cov_px += cx - prev_x
		}
		w += int(cross_d[i])
		prev_x = cx
	}
	if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
		cov_px += px_hi - prev_x
	}
	return cov_px
}

@(private)
Clipped_Row_Edge :: struct {
	sx0:   f64,
	sy0:   f64,
	sy1:   f64,
	slope: f64,
	x_min: f64,
	x_max: f64,
	dir:   i8,
	full:  bool,
}

@(private)
refine_single_dense_pixel :: proc(
	clipped: []Clipped_Row_Edge,
	row_y0, row_y1: f64,
	rule: Fill_Rule,
	px_world: int,
	analytic_cov: f32,
) -> (cov: f32, used_analytic: bool) {
	px_lo := f64(px_world)
	px_hi := px_lo + 1.0

	LOCAL_STACK_CAP :: 64
	local_stack: [LOCAL_STACK_CAP]Dense_Edge = ---
	left_stack:  [LOCAL_STACK_CAP]Dense_Edge = ---
	n_local := 0
	n_left := 0
	local_dyn: [dynamic]Dense_Edge
	left_dyn:  [dynamic]Dense_Edge
	use_local_dyn := false
	use_left_dyn := false
	defer {
		if use_local_dyn { delete(local_dyn) }
		if use_left_dyn  { delete(left_dyn) }
	}

	base_w_left := 0
	for ce in clipped {
		if ce.x_min >= px_hi {
			continue
		}
		if ce.x_max <= px_lo {
			if ce.full {
				base_w_left += int(ce.dir)
			} else {
				de := Dense_Edge{x0 = ce.sx0, y0 = ce.sy0, y1 = ce.sy1, slope = ce.slope, dir = ce.dir}
				if !use_left_dyn && n_left < LOCAL_STACK_CAP {
					left_stack[n_left] = de
					n_left += 1
				} else {
					if !use_left_dyn {
						left_dyn = make([dynamic]Dense_Edge, 0, LOCAL_STACK_CAP * 2, context.temp_allocator)
						append(&left_dyn, ..left_stack[:n_left])
						use_left_dyn = true
					}
					append(&left_dyn, de)
				}
			}
			continue
		}

		de := Dense_Edge{x0 = ce.sx0, y0 = ce.sy0, y1 = ce.sy1, slope = ce.slope, dir = ce.dir}
		if !use_local_dyn && n_local < LOCAL_STACK_CAP {
			local_stack[n_local] = de
			n_local += 1
		} else {
			if !use_local_dyn {
				local_dyn = make([dynamic]Dense_Edge, 0, LOCAL_STACK_CAP * 2, context.temp_allocator)
				append(&local_dyn, ..local_stack[:n_local])
				use_local_dyn = true
			}
			append(&local_dyn, de)
		}
	}

	local_slice := local_dyn[:] if use_local_dyn else local_stack[:n_local]
	left_slice  := left_dyn[:]  if use_left_dyn  else left_stack[:n_left]

	// Exact analytic fast-accept checks when incoming winding is constant across y:
	if len(left_slice) == 0 {
		if len(local_slice) == 0 {
			filled := (base_w_left != 0) if rule == .Non_Zero else ((abs(base_w_left) & 1) != 0)
			return (1.0 if filled else 0.0), false
		}
		if len(local_slice) == 2 {
			e0 := local_slice[0]
			e1 := local_slice[1]
			// Case A: Monotonic vertex chain (same direction, disjoint y-intervals) -> W only takes {w, w+dir}
			if e0.dir == e1.dir && (e0.y1 <= e1.y0 + 1e-12 || e1.y1 <= e0.y0 + 1e-12) {
				if rule == .Even_Odd || base_w_left == 0 || base_w_left + int(e0.dir) == 0 {
					return analytic_cov, true
				}
				return 1.0, false
			}
			// Case B: Non-crossing thin stroke/needle (opposite dirs, identical y-span, w_left == 0) -> W only in {0, ±1}
			if base_w_left == 0 && e0.dir == -e1.dir &&
			   abs(e0.y0 - e1.y0) <= 1e-12 && abs(e0.y1 - e1.y1) <= 1e-12 {
				e0_x1 := e0.x0 + (e0.y1 - e0.y0) * e0.slope
				e1_x1 := e1.x0 + (e1.y1 - e1.y0) * e1.slope
				if (e0.x0 - e1.x0) * (e0_x1 - e1_x1) >= 0.0 {
					return analytic_cov, true
				}
			}
		} else if base_w_left == 0 && len(local_slice) >= 3 && len(local_slice) <= 16 {
			// Case C (Exact Green's Theorem fast-accept for simple monotone polygons, e.g. rotated
			// rectangles and convex/star-shaped polygons): if all +1 edges have pairwise-disjoint
			// y-intervals, all -1 edges have pairwise-disjoint y-intervals, every overlapping (+1,-1)
			// pair stays on the same side (no crossing), and the dominant-sign chain covers the
			// opposite chain's y-intervals, then W(x,y) is strictly in {0,+1} or {0,-1} everywhere
			// in the pixel -> analytic_cov is 100% mathematically exact.
			n_loc := len(local_slice)
			ok_mono := true
			n_pos := 0
			n_neg := 0
			pos_y0, pos_y1 := max(f64), -max(f64)
			neg_y0, neg_y1 := max(f64), -max(f64)
			pos_dy := 0.0
			neg_dy := 0.0
			for i in 0..<n_loc {
				ei := local_slice[i]
				if ei.dir > 0 {
					n_pos += 1
					if ei.y0 < pos_y0 { pos_y0 = ei.y0 }
					if ei.y1 > pos_y1 { pos_y1 = ei.y1 }
					pos_dy += ei.y1 - ei.y0
				} else {
					n_neg += 1
					if ei.y0 < neg_y0 { neg_y0 = ei.y0 }
					if ei.y1 > neg_y1 { neg_y1 = ei.y1 }
					neg_dy += ei.y1 - ei.y0
				}
			}
			// Check pairwise y-disjointness within same-sign chains
			for i in 0..<n_loc {
				ei := local_slice[i]
				for j in (i + 1)..<n_loc {
					ej := local_slice[j]
					if ei.dir == ej.dir {
						if ei.y0 < ej.y1 - 1e-12 && ej.y0 < ei.y1 - 1e-12 {
							ok_mono = false
							break
						}
					}
				}
				if !ok_mono { break }
			}
			if ok_mono {
				if n_pos == 0 || n_neg == 0 {
					// Single monotone chain with base_w_left == 0: W strictly in {0, dir}
					return analytic_cov, true
				}
				// Both +1 and -1 chains present: check consistent side & coverage
				side := 0 // -1 means +1 is left of -1 (W in {0,+1}); +1 means -1 is left of +1 (W in {0,-1})
				for i in 0..<n_loc {
					ei := local_slice[i]
					if ei.dir <= 0 { continue }
					for j in 0..<n_loc {
						ej := local_slice[j]
						if ej.dir >= 0 { continue }
						oy0 := max(ei.y0, ej.y0)
						oy1 := min(ei.y1, ej.y1)
						if oy1 <= oy0 + 1e-12 { continue }
						d0 := (ei.x0 + (oy0 - ei.y0) * ei.slope) - (ej.x0 + (oy0 - ej.y0) * ej.slope)
						d1 := (ei.x0 + (oy1 - ei.y0) * ei.slope) - (ej.x0 + (oy1 - ej.y0) * ej.slope)
						if d0 <= 1e-12 && d1 <= 1e-12 {
							if side == 1 { ok_mono = false; break }
							side = -1
						} else if d0 >= -1e-12 && d1 >= -1e-12 {
							if side == -1 { ok_mono = false; break }
							side = 1
						} else {
							ok_mono = false
							break
						}
					}
					if !ok_mono { break }
				}
				if ok_mono && side != 0 {
					// Verify the leading chain is gap-free and spans the trailing chain's y-range
					// so no y-slab has only a trailing edge (which would flip W's sign).
					if side == -1 {
						pos_contiguous := abs((pos_y1 - pos_y0) - pos_dy) <= 1e-9
						if pos_contiguous && pos_y0 <= neg_y0 + 1e-9 && pos_y1 >= neg_y1 - 1e-9 {
							return analytic_cov, true
						}
					} else {
						neg_contiguous := abs((neg_y1 - neg_y0) - neg_dy) <= 1e-9
						if neg_contiguous && neg_y0 <= pos_y0 + 1e-9 && neg_y1 >= pos_y1 - 1e-9 {
							return analytic_cov, true
						}
					}
				}
			}
		}
	}

	// Evaluate exact pixel coverage using stack crossing buffers when small
	cross_x_stack: [LOCAL_STACK_CAP]f64 = ---
	cross_d_stack: [LOCAL_STACK_CAP]i8 = ---
	cross_x: []f64
	cross_d: []i8
	if len(local_slice) <= LOCAL_STACK_CAP {
		cross_x = cross_x_stack[:]
		cross_d = cross_d_stack[:]
	} else {
		cross_x = make([]f64, len(local_slice), context.temp_allocator)
		cross_d = make([]i8, len(local_slice), context.temp_allocator)
	}
	defer if len(local_slice) > LOCAL_STACK_CAP {
		delete(cross_x, context.temp_allocator)
		delete(cross_d, context.temp_allocator)
	}

	total_cov := 0.0
	total_edges := len(local_slice) + len(left_slice)
	if total_edges <= 8 {
		// Check if 2 local edges (and no left partials) are non-crossing: if so, cov(y) is
		// piecewise-linear between edge endpoints and needs 0 uniform subscanlines (100% exact).
		need_uniform := true
		if len(left_slice) == 0 && len(local_slice) == 2 {
			e0 := local_slice[0]
			e1 := local_slice[1]
			oy0 := max(e0.y0, e1.y0)
			oy1 := min(e0.y1, e1.y1)
			if oy1 <= oy0 + 1e-12 {
				need_uniform = false
			} else {
				x0a := e0.x0 + (oy0 - e0.y0) * e0.slope
				x0b := e0.x0 + (oy1 - e0.y0) * e0.slope
				x1a := e1.x0 + (oy0 - e1.y0) * e1.slope
				x1b := e1.x0 + (oy1 - e1.y0) * e1.slope
				if (x0a - x1a) * (x0b - x1b) >= 0.0 {
					need_uniform = false
				}
			}
		}

		PIXEL_UNIFORM_SUBS :: 4
		ys_stack: [PIXEL_UNIFORM_SUBS + 2 + 16]f64 = ---
		ny := 0
		ys_stack[ny] = row_y0; ny += 1
		ys_stack[ny] = row_y1; ny += 1
		if need_uniform {
			for s in 1..<PIXEL_UNIFORM_SUBS {
				ys_stack[ny] = row_y0 + f64(s) / f64(PIXEL_UNIFORM_SUBS)
				ny += 1
			}
		}
		for e in local_slice {
			if e.y0 > row_y0 && e.y0 < row_y1 { ys_stack[ny] = e.y0; ny += 1 }
			if e.y1 > row_y0 && e.y1 < row_y1 { ys_stack[ny] = e.y1; ny += 1 }
		}
		for e in left_slice {
			if e.y0 > row_y0 && e.y0 < row_y1 { ys_stack[ny] = e.y0; ny += 1 }
			if e.y1 > row_y0 && e.y1 < row_y1 { ys_stack[ny] = e.y1; ny += 1 }
		}
		// Insertion sort small y-event list
		for i in 1..<ny {
			k := ys_stack[i]
			j := i - 1
			for j >= 0 && ys_stack[j] > k {
				ys_stack[j + 1] = ys_stack[j]
				j -= 1
			}
			ys_stack[j + 1] = k
		}
		prev_y := ys_stack[0]
		for i in 1..<ny {
			cur_y := ys_stack[i]
			slab_h := cur_y - prev_y
			if slab_h > 1e-13 {
				total_cov += slab_h * eval_single_pixel_subscanline(local_slice, left_slice, base_w_left, px_lo, 0.5 * (prev_y + cur_y), rule, cross_x, cross_d)
				prev_y = cur_y
			}
		}
	} else {
		FAST_PIXEL_SUBS :: 8
		w_sub := 1.0 / f64(FAST_PIXEL_SUBS)
		for s in 0..<FAST_PIXEL_SUBS {
			y_sub := row_y0 + (f64(s) + 0.5) * w_sub
			total_cov += w_sub * eval_single_pixel_subscanline(local_slice, left_slice, base_w_left, px_lo, y_sub, rule, cross_x, cross_d)
		}
	}

	return f32(gfx.clamp01(total_cov)), false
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
	micro_hairline := false,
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

	// Fast path for single-pixel subpixel shapes (e.g. tiny glyphs, 1M+ abismo buildings):
	// avoids scratch buffer memsets and row_edges copying entirely.
	if vw == 1 && vh == 1 && len(edges) <= 64 {
		row_y0 := f64(vy0)
		row_y1 := row_y0 + 1.0
		px_lo := f64(vx0)
		px_hi := px_lo + 1.0
		clipped_buf: [64]Clipped_Row_Edge
		n_clipped := 0
		for e in edges {
			sy0 := max(e.y0, row_y0)
			sy1 := min(e.y1, row_y1)
			if sy1 <= sy0 {
				continue
			}
			dy := e.y1 - e.y0
			slope := (e.x1 - e.x0) / dy if dy > 1e-18 else 0.0
			sx0 := e.x0 + (sy0 - e.y0) * slope if sy0 != e.y0 else e.x0
			sx1 := e.x0 + (sy1 - e.y0) * slope if sy1 != e.y1 else e.x1
			x_min := min(sx0, sx1)
			if x_min >= px_hi {
				continue
			}
			clipped_buf[n_clipped] = Clipped_Row_Edge{
				sx0   = sx0,
				sy0   = sy0,
				sy1   = sy1,
				slope = slope,
				x_min = x_min,
				x_max = max(sx0, sx1),
				dir   = e.dir,
				full  = sy0 <= row_y0 + 1e-12 && sy1 >= row_y1 - 1e-12,
			}
			n_clipped += 1
		}
		if n_clipped == 0 {
			out_cov[0] = 0.0
			return
		}
		cov, _ := refine_single_dense_pixel(clipped_buf[:n_clipped], row_y0, row_y1, rule, vx0, 0.0)
		out_cov[0] = cov * scale_f32 if scale_f32 < 1.0 else cov
		return
	}

	use_aet := len(edges) > 64 && vh > 1

	// Avoid growing scratch.row_edges inside the worker's virtual.Arena on extreme paths (e.g. ovillo 1M edges).
	use_heap_re := len(edges) > 4096
	heap_row_edges: #soa[dynamic]Row_Active_Edge
	if use_heap_re {
		heap_row_edges = make(#soa[dynamic]Row_Active_Edge, 0, min(len(edges), 16384), context.allocator)
	}
	defer if use_heap_re {
		delete(heap_row_edges)
	}
	row_edges := &heap_row_edges if use_heap_re else &scratch.row_edges
	clear(row_edges)

	dense_inited := false
	dense_crossings: #soa[dynamic]Dense_Crossing
	dense_sorted: #soa[dynamic]Dense_Crossing
	radix_tmp: #soa[dynamic]Dense_Crossing
	dense_offsets: []int
	dense_ys: [dynamic]f64
	// For huge edge counts (>4096), allocate dense scratch on heap so virtual.Arena
	// does not retain 2x doubling high-water marks across workers.
	dense_alloc := context.allocator if len(edges) > 4096 else context.temp_allocator
	defer if dense_inited {
		delete(dense_crossings)
		delete(dense_sorted)
		delete(radix_tmp)
		delete(dense_offsets, dense_alloc)
		delete(dense_ys)
	}

	bucket_head_stack: [64]int = ---
	edge_next_stack:   [512]int = ---
	bucket_head: []int
	edge_next: []int
	bucket_head_heap := false
	edge_next_heap := false
	if use_aet {
		if vh <= len(bucket_head_stack) {
			bucket_head = bucket_head_stack[:vh]
		} else {
			bucket_head = make([]int, vh, context.temp_allocator)
			bucket_head_heap = true
		}
		if len(edges) <= len(edge_next_stack) {
			edge_next = edge_next_stack[:len(edges)]
		} else {
			edge_next = make([]int, len(edges), context.temp_allocator)
			edge_next_heap = true
		}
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
	defer {
		if bucket_head_heap { delete(bucket_head, context.temp_allocator) }
		if edge_next_heap   { delete(edge_next, context.temp_allocator) }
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
					unordered_remove(row_edges, idx)
				} else {
					idx += 1
				}
			}
			cur := bucket_head[lrow]
			for cur != -1 {
				e := edges[cur]
				dy := e.y1 - e.y0
				append(row_edges, Row_Active_Edge{
					x0    = e.x0,
					y0    = e.y0,
					x1    = e.x1,
					y1    = e.y1,
					slope = (e.x1 - e.x0) / dy if dy > 1e-18 else 0.0,
					dir   = e.dir,
				})
				cur = edge_next[cur]
			}
		} else {
			clear(row_edges)
			for e in edges {
				if e.y0 < row_y1 && e.y1 > row_y0 {
					dy := e.y1 - e.y0
					append(row_edges, Row_Active_Edge{
						x0    = e.x0,
						y0    = e.y0,
						x1    = e.x1,
						y1    = e.y1,
						slope = (e.x1 - e.x0) / dy if dy > 1e-18 else 0.0,
						dir   = e.dir,
					})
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
		row_has_dense := false

		re_x0 := row_edges.x0[:n_re]
		re_y0 := row_edges.y0[:n_re]
		re_x1 := row_edges.x1[:n_re]
		re_y1 := row_edges.y1[:n_re]
		re_sl := row_edges.slope[:n_re]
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
				slope := re_sl[ri]
				if sy0 != ey0 {
					sx0 = ex0 + (sy0 - ey0) * slope
				}
				if sy1 != ey1 {
					sx1 = ex0 + (sy1 - ey0) * slope
				}
			}
			accumulate_row_segment(scratch, &start_winding, sx0, sy0, sx1, sy1, re_dr[ri], vx0, vw, &row_has_dense)
		}

		// Always compute the fast analytic pass for all non-dense pixels (and as reference for fast-accept)
		w := start_winding
		if rule == .Non_Zero {
			for lpx in 0..<vw {
				cov_val := w + scratch.area[lpx]
				w += scratch.cover[lpx]
				row_out[lpx] = f32(gfx.clamp01(abs(cov_val)))
			}
		} else {
			for lpx in 0..<vw {
				cov_val := w + scratch.area[lpx]
				w += scratch.cover[lpx]
				row_out[lpx] = f32(even_odd_triangle_cov(cov_val))
			}
		}

		if row_has_dense {
			dense_count := 0
			max_cross := u16(0)
			dense_x0 := vw
			dense_x1 := 0
			for lpx in 0..<vw {
				if scratch.crossings[lpx] >= 2 && scratch.needs_dense[lpx] {
					dense_count += 1
					if scratch.crossings[lpx] > max_cross { max_cross = scratch.crossings[lpx] }
					if lpx < dense_x0 { dense_x0 = lpx }
					dense_x1 = lpx + 1
				}
			}
			// For micro-hairline strokes (< 0.05 px wide) with sparse crossings per pixel (<= 16),
			// exact trapezoidal analytic coverage is strictly more accurate than 16-subscanline
			// sampling (whose 0.0625 px spacing aliases hairlines) while avoiding dense fallback.
			if dense_count > 0 && !(micro_hairline && rule == .Non_Zero && max_cross <= 16) {
			if dense_count <= 32 && n_re <= 256 {
				clipped_buf: [256]Clipped_Row_Edge = ---
				n_clipped := 0
				dx1_world := f64(vx0 + dense_x1)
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
					slope := re_sl[ri]
					sx0 := ex0 + (sy0 - ey0) * slope if sy0 != ey0 else ex0
					sx1 := ex0 + (sy1 - ey0) * slope if sy1 != ey1 else ex1
					x_min := min(sx0, sx1)
					if x_min >= dx1_world {
						continue
					}
					clipped_buf[n_clipped] = Clipped_Row_Edge{
						sx0   = sx0,
						sy0   = sy0,
						sy1   = sy1,
						slope = slope,
						x_min = x_min,
						x_max = max(sx0, sx1),
						dir   = re_dr[ri],
						full  = sy0 <= row_y0 + 1e-12 && sy1 >= row_y1 - 1e-12,
					}
					n_clipped += 1
				}
				clipped_slice := clipped_buf[:n_clipped]
				for lpx in dense_x0..<dense_x1 {
					if scratch.crossings[lpx] >= 2 && scratch.needs_dense[lpx] {
						row_out[lpx], _ = refine_single_dense_pixel(clipped_slice, row_y0, row_y1, rule, vx0 + lpx, row_out[lpx])
					}
				}
			} else {
				if !dense_inited {
					dense_crossings = make(#soa[dynamic]Dense_Crossing, 0, min(max(n_re, 128), len(edges)), dense_alloc)
					dense_sorted = make(#soa[dynamic]Dense_Crossing, 0, 0, dense_alloc)
					radix_tmp = make(#soa[dynamic]Dense_Crossing, 0, 0, dense_alloc)
					dense_offsets = make([]int, 5 * vw + 1, dense_alloc)
					dense_ys = make([dynamic]f64, 0, 96, dense_alloc)
					dense_inited = true
				}
				rasterize_dense_row_fallback(row_edges[:], row_y0, row_y1, rule, vx0 + dense_x0, dense_x1 - dense_x0, scratch, row_out[dense_x0:dense_x1], &dense_crossings, &dense_sorted, &radix_tmp, dense_offsets, &dense_ys)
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
