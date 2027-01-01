package haydee_raster

import "core:math"
import "core:mem"
import "core:simd"
import "core:slice"
import gfx "../gfx"

DENSE_SUBSCANLINES         :: 16
DENSE_EXACT_EDGE_THRESHOLD :: 32

@(private)
Row_Active_Edge :: struct {
	x0:    f64,
	y0:    f64,
	y1:    f64,
	slope: f64,
	dir:   i8,
}

@(private)
Dense_Full_Edge :: struct {
	x_rel:   f32,
	step_x:  f32,
	dir_bit: u8, // 1 if dir > 0, 0 if dir < 0
}

@(private)
Dense_Scratch :: struct {
	cross_packed: [dynamic]u32, // (u32(lpx) << 16) | u32(packed_u16)
	sorted_val:   [dynamic]u16, // packed (frac_u15 << 1) | dir_bit
	sort_tmp:     [dynamic]u16,
	full_edges:   #soa[dynamic]Dense_Full_Edge,
	part_idx:     [dynamic]int,
	px_cnt_pos:   []u64,        // length vw: low 32 bits = cnt, high 32 bits = pos_cnt
	px_meta:      []u32,        // length 2 * vw + 1: offsets[vw+1], cursors[vw]
	ys:           [dynamic]f64,
	alloc:        mem.Allocator,
	inited:       bool,
}

@(private)
dense_scratch_destroy :: proc(ds: ^Dense_Scratch) {
	if !ds.inited {
		return
	}
	delete(ds.cross_packed)
	delete(ds.sorted_val)
	delete(ds.sort_tmp)
	delete(ds.full_edges)
	delete(ds.part_idx)
	delete(ds.px_cnt_pos, ds.alloc)
	delete(ds.px_meta, ds.alloc)
	delete(ds.ys)
	ds.inited = false
}

// Compact_Page_Edge stores a vertically clipped page-space edge in 16 bytes
// so giant paths (e.g. ovillo 1.6M edges) can be shared read-only across all band workers
// with zero per-worker Band_Edge / Row_Active_Edge duplication.
@(private)
Compact_Page_Edge :: struct {
	x0:        f32, // x at y0 (after vertical clipping to [0, page_h])
	y0:        f32, // >= 0.0
	y1_signed: f32, // abs = y1 > y0; sign = dir (+y1 if dir > 0, -y1 if dir < 0)
	slope:     f32, // dx / dy
}

@(private)
emit_compact_page_edge :: #force_inline proc(
	out: ^[dynamic]Compact_Page_Edge,
	p0, p1: gfx.Vec2,
	page_w, page_h: f64,
) {
	if !gfx.is_finite_f64(p0.x) || !gfx.is_finite_f64(p0.y) ||
	   !gfx.is_finite_f64(p1.x) || !gfx.is_finite_f64(p1.y) {
		return
	}
	dy := p1.y - p0.y
	if abs(dy) <= 1e-12 {
		return
	}
	dir_pos := dy > 0.0
	a := p0
	b := p1
	if !dir_pos {
		a, b = p1, p0
	}
	if b.y <= 0.0 || a.y >= page_h {
		return
	}
	if a.x >= page_w && b.x >= page_w {
		return
	}
	seg_dy := b.y - a.y
	slope_f64 := (b.x - a.x) / seg_dy
	if a.y < 0.0 {
		a.x += (-a.y) * slope_f64
		a.y = 0.0
	}
	if b.y > page_h {
		b.x = a.x + (page_h - a.y) * slope_f64
		b.y = page_h
	}
	if b.y <= a.y || (a.x >= page_w && b.x >= page_w) {
		return
	}
	y0_f := f32(a.y)
	y1_f := f32(b.y)
	if y1_f <= y0_f {
		return
	}
	append(out, Compact_Page_Edge{
		x0        = f32(a.x),
		y0        = y0_f,
		y1_signed = y1_f if dir_pos else -y1_f,
		slope     = f32(slope_f64),
	})
}

@(private)
flatten_quad_compact :: proc(
	out: ^[dynamic]Compact_Page_Edge,
	p0, p1, p2: gfx.Vec2,
	tol, page_w, page_h: f64,
) {
	Item :: struct {
		a, b, c: gfx.Vec2,
		depth:   u8,
	}
	tol_sq := tol * tol
	stack: [MAX_BEZIER_DEPTH + 1]Item = ---
	sp := 1
	stack[0] = Item{p0, p1, p2, 0}
	for sp > 0 {
		sp -= 1
		it := stack[sp]
		max_y := max(it.a.y, max(it.b.y, it.c.y))
		min_y := min(it.a.y, min(it.b.y, it.c.y))
		if max_y <= 0.0 || min_y >= page_h { continue }
		if min(it.a.x, min(it.b.x, it.c.x)) >= page_w { continue }
		if it.depth >= MAX_BEZIER_DEPTH || point_within_line_tol(it.b, it.a, it.c, tol, tol_sq) {
			emit_compact_page_edge(out, it.a, it.c, page_w, page_h)
			continue
		}
		m01 := gfx.Vec2{0.5 * (it.a.x + it.b.x), 0.5 * (it.a.y + it.b.y)}
		m12 := gfx.Vec2{0.5 * (it.b.x + it.c.x), 0.5 * (it.b.y + it.c.y)}
		mid := gfx.Vec2{0.5 * (m01.x + m12.x), 0.5 * (m01.y + m12.y)}
		stack[sp] = Item{mid, m12, it.c, it.depth + 1}; sp += 1
		stack[sp] = Item{it.a, m01, mid, it.depth + 1}; sp += 1
	}
}

@(private)
flatten_cubic_compact :: proc(
	out: ^[dynamic]Compact_Page_Edge,
	p0, p1, p2, p3: gfx.Vec2,
	tol, page_w, page_h: f64,
) {
	Item :: struct {
		a, b, c, d: gfx.Vec2,
		depth:      u8,
	}
	tol_sq := tol * tol
	stack: [MAX_BEZIER_DEPTH + 1]Item = ---
	sp := 1
	stack[0] = Item{p0, p1, p2, p3, 0}
	for sp > 0 {
		sp -= 1
		it := stack[sp]
		max_y := max(max(it.a.y, it.b.y), max(it.c.y, it.d.y))
		min_y := min(min(it.a.y, it.b.y), min(it.c.y, it.d.y))
		if max_y <= 0.0 || min_y >= page_h { continue }
		if min(min(it.a.x, it.b.x), min(it.c.x, it.d.x)) >= page_w { continue }
		if it.depth >= MAX_BEZIER_DEPTH ||
		   (point_within_line_tol(it.b, it.a, it.d, tol, tol_sq) &&
		    point_within_line_tol(it.c, it.a, it.d, tol, tol_sq)) {
			emit_compact_page_edge(out, it.a, it.d, page_w, page_h)
			continue
		}
		m01 := gfx.Vec2{0.5 * (it.a.x + it.b.x), 0.5 * (it.a.y + it.b.y)}
		m12 := gfx.Vec2{0.5 * (it.b.x + it.c.x), 0.5 * (it.b.y + it.c.y)}
		m23 := gfx.Vec2{0.5 * (it.c.x + it.d.x), 0.5 * (it.c.y + it.d.y)}
		q01 := gfx.Vec2{0.5 * (m01.x + m12.x), 0.5 * (m01.y + m12.y)}
		q12 := gfx.Vec2{0.5 * (m12.x + m23.x), 0.5 * (m12.y + m23.y)}
		mid := gfx.Vec2{0.5 * (q01.x + q12.x), 0.5 * (q01.y + q12.y)}
		stack[sp] = Item{mid, q12, m23, it.d, it.depth + 1}; sp += 1
		stack[sp] = Item{it.a, m01, q01, mid, it.depth + 1}; sp += 1
	}
}

// flatten_path_to_compact_page_edges flattens any giant Fill_Path into a single
// shared 16-byte-per-edge page array.
@(private)
flatten_path_to_compact_page_edges :: proc(
	out: ^[dynamic]Compact_Page_Edge,
	path: Path,
	ctm: gfx.Matrix_2D,
	page_w, page_h: f64,
	flatness := 1.0,
) -> bool {
	tol := clamp(flatness * 0.05, 0.01, 0.25)
	reserve(out, len(path.verbs))
	has_sub := false
	sub_start: gfx.Vec2
	cur: gfx.Vec2
	pi := 0
	for v in path.verbs {
		switch v {
		case .Move_To:
			if has_sub && cur != sub_start {
				emit_compact_page_edge(out, cur, sub_start, page_w, page_h)
			}
			pt := path.points[pi]
			p := gfx.Vec2{ctm.a * pt.x + ctm.c * pt.y + ctm.e, ctm.b * pt.x + ctm.d * pt.y + ctm.f}
			pi += 1
			sub_start = p
			cur = p
			has_sub = true
		case .Line_To:
			pt := path.points[pi]
			p := gfx.Vec2{ctm.a * pt.x + ctm.c * pt.y + ctm.e, ctm.b * pt.x + ctm.d * pt.y + ctm.f}
			pi += 1
			if has_sub {
				emit_compact_page_edge(out, cur, p, page_w, page_h)
				cur = p
			} else {
				sub_start = p
				cur = p
				has_sub = true
			}
		case .Quad_To:
			pt1 := path.points[pi]; pt2 := path.points[pi + 1]; pi += 2
			p1 := gfx.Vec2{ctm.a * pt1.x + ctm.c * pt1.y + ctm.e, ctm.b * pt1.x + ctm.d * pt1.y + ctm.f}
			p2 := gfx.Vec2{ctm.a * pt2.x + ctm.c * pt2.y + ctm.e, ctm.b * pt2.x + ctm.d * pt2.y + ctm.f}
			if has_sub {
				flatten_quad_compact(out, cur, p1, p2, tol, page_w, page_h)
				cur = p2
			}
		case .Cubic_To:
			pt1 := path.points[pi]; pt2 := path.points[pi + 1]; pt3 := path.points[pi + 2]; pi += 3
			p1 := gfx.Vec2{ctm.a * pt1.x + ctm.c * pt1.y + ctm.e, ctm.b * pt1.x + ctm.d * pt1.y + ctm.f}
			p2 := gfx.Vec2{ctm.a * pt2.x + ctm.c * pt2.y + ctm.e, ctm.b * pt2.x + ctm.d * pt2.y + ctm.f}
			p3 := gfx.Vec2{ctm.a * pt3.x + ctm.c * pt3.y + ctm.e, ctm.b * pt3.x + ctm.d * pt3.y + ctm.f}
			if has_sub {
				flatten_cubic_compact(out, cur, p1, p2, p3, tol, page_w, page_h)
				cur = p3
			}
		case .Close:
			if has_sub && cur != sub_start {
				emit_compact_page_edge(out, cur, sub_start, page_w, page_h)
				cur = sub_start
			}
		}
	}
	if has_sub && cur != sub_start {
		emit_compact_page_edge(out, cur, sub_start, page_w, page_h)
	}
	return true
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
	c := scratch.crossings[local_px]
	if c == 0 {
		scratch.area[local_px] = dy_signed * (1.0 - xm)
		scratch.cover[local_px] = dy_signed
		scratch.crossings[local_px] = 1
		scratch.last_y0[local_px] = ay0
		scratch.last_y1[local_px] = ay1
		scratch.last_dir[local_px] = dir
		scratch.needs_dense[local_px] = false
	} else {
		scratch.area[local_px] += dy_signed * (1.0 - xm)
		scratch.cover[local_px] += dy_signed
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
PACKED_X15_SCALE :: 32768.0 // 2^15 (1/32768 px = 3.05e-5 px precision)
PACKED_X15_INV   :: 1.0 / 32768.0

@(private)
pack_dense_crossing_u16 :: #force_inline proc "contextless" (frac: f64, dir_bit: u32) -> u32 {
	f := frac
	if f < 0.0 { f = 0.0 }
	u := u32(f * PACKED_X15_SCALE)
	if u > 0x7FFF { u = 0x7FFF }
	return (u << 1) | dir_bit
}

@(private)
pack_dense_crossing_u16_f32 :: #force_inline proc "contextless" (frac: f32, dir_bit: u32) -> u32 {
	f := frac
	if f < 0.0 { f = 0.0 }
	u := u32(f * 32768.0)
	if u > 0x7FFF { u = 0x7FFF }
	return (u << 1) | dir_bit
}

@(private)
sort_u16_insertion :: #force_inline proc "contextless" (s: []u16) {
	n := len(s)
	#no_bounds_check for i in 1..<n {
		kv := s[i]
		j := i - 1
		for j >= 0 && s[j] > kv {
			s[j + 1] = s[j]
			j -= 1
		}
		s[j + 1] = kv
	}
}

@(private)
sort_u16_qsort :: proc "contextless" (slice_in: []u16) {
	s := slice_in
	for len(s) > 24 {
		n := len(s)
		mid := n / 2
		#no_bounds_check {
			if s[mid] < s[0] { s[0], s[mid] = s[mid], s[0] }
			if s[n - 1] < s[0] { s[0], s[n - 1] = s[n - 1], s[0] }
			if s[n - 1] < s[mid] { s[mid], s[n - 1] = s[n - 1], s[mid] }
			pivot := s[mid]
			s[mid], s[n - 2] = s[n - 2], s[mid]

			i := 1
			j := n - 3
			for {
				for i < n - 1 && s[i] < pivot { i += 1 }
				for j > 0 && s[j] > pivot { j -= 1 }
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
					sort_u16_qsort(s[:i])
				}
				s = s[i + 1:]
			} else {
				if n - 1 - i > 1 {
					sort_u16_qsort(s[i + 1:])
				}
				s = s[:i]
			}
		}
	}
	if len(s) > 1 {
		sort_u16_insertion(s)
	}
}

@(private)
sort_u16_bin :: #force_inline proc "contextless" (sub: []u16) {
	bc := len(sub)
	#no_bounds_check {
		if bc == 2 {
			if sub[0] > sub[1] { sub[0], sub[1] = sub[1], sub[0] }
		} else if bc == 3 {
			if sub[0] > sub[1] { sub[0], sub[1] = sub[1], sub[0] }
			if sub[1] > sub[2] { sub[1], sub[2] = sub[2], sub[1] }
			if sub[0] > sub[1] { sub[0], sub[1] = sub[1], sub[0] }
		} else if bc <= 24 {
			sort_u16_insertion(sub)
		} else {
			sort_u16_qsort(sub)
		}
	}
}

// finish_subscanline_packed scatters packed u16 crossings by pixel, sorts each non-trivial
// pixel bucket using a 64/256/1024-bin MSB bucket sort, and accumulates branchless integer
// coverage into out_cov.
@(private)
finish_subscanline_packed :: proc(
	n_cross: int,
	w_left: int,
	weight: f64,
	rule: Fill_Rule,
	vw: int,
	out_cov: []f64,
	ds: ^Dense_Scratch,
) {
	if n_cross == 0 {
		filled := (w_left != 0) if rule == .Non_Zero else ((abs(w_left) & 1) != 0)
		if filled {
			#no_bounds_check for lpx in 0..<vw {
				out_cov[lpx] += weight
			}
		}
		return
	}

	cnt_pos := ds.px_cnt_pos[:vw]
	offsets := ds.px_meta[:vw + 1]
	cursors := ds.px_meta[vw + 1 : 2 * vw + 1]

	acc_off: u32 = 0
	#no_bounds_check for lpx in 0..<vw {
		cnt := u32(cnt_pos[lpx])
		offsets[lpx] = acc_off
		acc_off += cnt
	}
	offsets[vw] = acc_off
	copy(cursors, offsets[:vw])

	if cap(ds.sorted_val) < n_cross {
		reserve(&ds.sorted_val, n_cross)
	}
	resize(&ds.sorted_val, n_cross)
	sorted_buf := ds.sorted_val[:]
	c_packed := ds.cross_packed[:n_cross]
	#no_bounds_check for i in 0..<n_cross {
		p := c_packed[i]
		lpx := p >> 16
		idx := cursors[lpx]
		cursors[lpx] = idx + 1
		sorted_buf[idx] = u16(p)
	}

	scale_w := PACKED_X15_INV * weight
	sort_tmp_small: [1024]u16 = ---

	w := w_left
	#no_bounds_check for lpx in 0..<vw {
		start := int(offsets[lpx])
		end := int(offsets[lpx + 1])
		cnt := end - start
		if cnt == 0 {
			filled := (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0)
			if filled {
				out_cov[lpx] += weight
			}
			continue
		}
		if rule == .Non_Zero {
			p := int(cnt_pos[lpx] >> 32)
			n_neg := cnt - p
			if (w > 0 && w - n_neg > 0) || (w < 0 && w + p < 0) {
				out_cov[lpx] += weight
				w += 2 * p - cnt
				continue
			}
		}
		if cnt == 1 {
			v := u32(sorted_buf[start])
			cx := v >> 1
			cov_u32: u32 = 0
			if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
				cov_u32 += cx
			}
			w += int((v & 1) << 1) - 1
			if (w != 0) if rule == .Non_Zero else ((abs(w) & 1) != 0) {
				cov_u32 += u32(0x8000) - cx
			}
			out_cov[lpx] += f64(cov_u32) * scale_w
			continue
		}

		bucket := sorted_buf[start:end]
		ordered: []u16
		if cnt <= 24 {
			sort_u16_insertion(bucket)
			ordered = bucket
		} else if cnt <= 256 {
			// 64-bin MSB bucket sort (avg <= 4 elems/bin)
			bcounts: [64]u16 = {}
			#no_bounds_check for v in bucket {
				bcounts[v >> 10] += 1
			}
			boffs: [64]u16 = ---
			bacc: u16 = 0
			#no_bounds_check for b in 0..<64 {
				boffs[b] = bacc
				bacc += bcounts[b]
			}
			bcur := boffs
			#no_bounds_check for v in bucket {
				b := v >> 10
				idx := bcur[b]
				bcur[b] = idx + 1
				sort_tmp_small[idx] = v
			}
			#no_bounds_check for b in 0..<64 {
				bc := int(bcounts[b])
				if bc > 1 {
					bs := int(boffs[b])
					sort_u16_bin(sort_tmp_small[bs : bs + bc])
				}
			}
			ordered = sort_tmp_small[:cnt]
		} else if cnt <= 2048 {
			// 256-bin MSB bucket sort (avg <= 8 elems/bin, 512B L1 histogram)
			if cap(ds.sort_tmp) < cnt {
				reserve(&ds.sort_tmp, cnt)
			}
			resize(&ds.sort_tmp, cnt)
			dst := sort_tmp_small[:cnt] if cnt <= len(sort_tmp_small) else ds.sort_tmp[:cnt]
			bcounts: [256]u16 = {}
			#no_bounds_check for v in bucket {
				bcounts[v >> 8] += 1
			}
			boffs: [256]u16 = ---
			bacc: u16 = 0
			#no_bounds_check for b in 0..<256 {
				boffs[b] = bacc
				bacc += bcounts[b]
			}
			bcur := boffs
			#no_bounds_check for v in bucket {
				b := v >> 8
				idx := bcur[b]
				bcur[b] = idx + 1
				dst[idx] = v
			}
			#no_bounds_check for b in 0..<256 {
				bc := int(bcounts[b])
				if bc > 1 {
					bs := int(boffs[b])
					sort_u16_bin(dst[bs : bs + bc])
				}
			}
			ordered = dst
		} else {
			// 1024-bin MSB bucket sort into reusable ds.sort_tmp (4KB L1 histogram)
			if cap(ds.sort_tmp) < cnt {
				reserve(&ds.sort_tmp, cnt)
			}
			resize(&ds.sort_tmp, cnt)
			dst := ds.sort_tmp[:cnt]
			bcounts: [1024]u32 = {}
			#no_bounds_check for v in bucket {
				bcounts[v >> 6] += 1
			}
			boffs: [1024]u32 = ---
			bacc: u32 = 0
			#no_bounds_check for b in 0..<1024 {
				boffs[b] = bacc
				bacc += bcounts[b]
			}
			bcur := boffs
			#no_bounds_check for v in bucket {
				b := v >> 6
				idx := bcur[b]
				bcur[b] = idx + 1
				dst[idx] = v
			}
			#no_bounds_check for b in 0..<1024 {
				bc := int(bcounts[b])
				if bc > 1 {
					bs := int(boffs[b])
					sort_u16_bin(dst[bs : bs + bc])
				}
			}
			ordered = dst
		}

		cov_u32: u32 = 0
		prev_x: u32 = 0
		if rule == .Non_Zero {
			#no_bounds_check for bi in 0..<cnt {
				v := u32(ordered[bi])
				cx := v >> 1
				mask := u32(-i32(w != 0))
				cov_u32 += (cx - prev_x) & mask
				w += int((v & 1) << 1) - 1
				prev_x = cx
			}
			if w != 0 {
				cov_u32 += u32(0x8000) - prev_x
			}
		} else {
			#no_bounds_check for bi in 0..<cnt {
				v := u32(ordered[bi])
				cx := v >> 1
				mask := u32(-i32((w & 1) != 0))
				cov_u32 += (cx - prev_x) & mask
				w += int((v & 1) << 1) - 1
				prev_x = cx
			}
			if (w & 1) != 0 {
				cov_u32 += u32(0x8000) - prev_x
			}
		}
		out_cov[lpx] += f64(cov_u32) * scale_w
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
	ds: ^Dense_Scratch,
) {
	n_de := len(dense_edges)
	if cap(ds.cross_packed) < n_de {
		reserve(&ds.cross_packed, n_de)
	}
	resize(&ds.cross_packed, n_de)
	c_packed := ds.cross_packed[:]
	n_cross := 0

	x_lo := f64(vx0)
	x_hi := f64(vx0 + vw)
	w_left := 0
	cnt_pos := ds.px_cnt_pos[:vw]
	mem.zero_slice(cnt_pos)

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
				x_rel := xc - x_lo
				lpx := int(x_rel)
				if lpx < 0 { lpx = 0 } else if lpx >= vw { lpx = vw - 1 }
				dir_bit := u32(1) if d_i8 > 0 else u32(0)
				cnt_pos[lpx] += 1 | (u64(dir_bit) << 32)
				c_packed[n_cross] = (u32(lpx) << 16) | pack_dense_crossing_u16(x_rel - f64(lpx), dir_bit)
				n_cross += 1
			}
		}
	}

	finish_subscanline_packed(n_cross, w_left, weight, rule, vw, out_cov, ds)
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
	ds: ^Dense_Scratch,
) {
	acc := scratch.dense_acc[:vw]
	mem.zero_slice(acc)

	n_re := len(row_edges)
	re_y0 := row_edges.y0[:n_re]
	re_y1 := row_edges.y1[:n_re]

	if n_re <= DENSE_EXACT_EDGE_THRESHOLD {
		clear(&ds.ys)
		append(&ds.ys, row_y0, row_y1)
		for s in 1..<DENSE_SUBSCANLINES {
			append(&ds.ys, row_y0 + f64(s) / f64(DENSE_SUBSCANLINES))
		}
		for ri in 0..<n_re {
			ey0 := re_y0[ri]
			ey1 := re_y1[ri]
			if ey0 > row_y0 && ey0 < row_y1 {
				append(&ds.ys, ey0)
			}
			if ey1 > row_y0 && ey1 < row_y1 {
				append(&ds.ys, ey1)
			}
		}
		slice.sort(ds.ys[:])

		prev_y := ds.ys[0]
		for i in 1..<len(ds.ys) {
			cur_y := ds.ys[i]
			slab_h := cur_y - prev_y
			if slab_h > 1e-13 {
				eval_subscanline_1d_fast(row_edges, 0.5 * (prev_y + cur_y), slab_h, rule, vx0, vw, acc, ds)
				prev_y = cur_y
			}
		}
	} else {
		// Partition row_edges once per row into:
		//  - constant full-left edges (folded into base_w_left, skipped for all 16 subscanlines)
		//  - full-right edges (skipped completely)
		//  - full-row edges spanning [row_y0, row_y1] with incremental x_rel += step_x
		//  - partial edges starting/ending inside (row_y0, row_y1)
		w :: 1.0 / f64(DENSE_SUBSCANLINES)
		y_sub0 := row_y0 + 0.5 * w
		x_lo := f64(vx0)
		x_hi := f64(vx0 + vw)

		clear(&ds.full_edges)
		clear(&ds.part_idx)
		base_w_left := 0

		re_x0 := row_edges.x0[:n_re]
		re_sl := row_edges.slope[:n_re]
		re_dr := row_edges.dir[:n_re]

		#no_bounds_check for ri in 0..<n_re {
			ey0 := re_y0[ri]
			ey1 := re_y1[ri]
			ex0 := re_x0[ri]
			sl  := re_sl[ri]
			dr  := re_dr[ri]

			if ey0 <= row_y0 && ey1 >= row_y1 {
				xa := ex0 + (row_y0 - ey0) * sl
				xb := xa + sl
				if xa <= x_lo && xb <= x_lo {
					base_w_left += int(dr)
					continue
				}
				if xa >= x_hi && xb >= x_hi {
					continue
				}
				x_rel0 := (ex0 + (y_sub0 - ey0) * sl) - x_lo
				step_x := sl * w
				x_rel0_f := f32(x_rel0)
				step_x_f := f32(step_x)
				x_rel15_f := x_rel0_f + 15.0 * step_x_f
				guard_f := max(f32(1e-3), f32(vw) * 1e-5)
				vw_f := f32(vw)
				if x_rel0_f >= guard_f && x_rel0_f <= vw_f - guard_f && x_rel15_f >= guard_f && x_rel15_f <= vw_f - guard_f {
					append(&ds.full_edges, Dense_Full_Edge{
						x_rel   = x_rel0_f,
						step_x  = step_x_f,
						dir_bit = u8(1) if dr > 0 else u8(0),
					})
					continue
				}
			} else {
				// Partial edge: still cull if completely right of x_hi over [max(ey0,row_y0), min(ey1,row_y1)]
				sy0 := max(ey0, row_y0)
				sy1 := min(ey1, row_y1)
				if sy1 <= sy0 {
					continue
				}
				xa := ex0 + (sy0 - ey0) * sl
				xb := ex0 + (sy1 - ey0) * sl
				if xa >= x_hi && xb >= x_hi {
					continue
				}
			}
			append(&ds.part_idx, ri)
		}

		n_full := len(ds.full_edges)
		n_part := len(ds.part_idx)
		max_c := n_full + n_part
		if cap(ds.cross_packed) < max_c {
			reserve(&ds.cross_packed, max_c)
		}
		resize(&ds.cross_packed, max_c)
		c_packed := ds.cross_packed[:]

		fx := ds.full_edges.x_rel[:n_full]
		fs := ds.full_edges.step_x[:n_full]
		fd := ds.full_edges.dir_bit[:n_full]
		pidx := ds.part_idx[:n_part]

		cnt_pos := ds.px_cnt_pos[:vw]

		for s in 0..<DENSE_SUBSCANLINES {
			mem.zero_slice(cnt_pos)
			w_left := base_w_left

			// Branchless hot loop for strictly interior full-row edges (99.9% of edges)
			#no_bounds_check for i in 0..<n_full {
				xr := fx[i]
				fx[i] = xr + fs[i]
				lpx := int(xr)
				db := u32(fd[i])
				cnt_pos[lpx] += 1 | (u64(db) << 32)
				c_packed[i] = (u32(lpx) << 16) | (u32((xr - f32(lpx)) * 32767.0) << 1) | db
			}
			n_cross := n_full

			if n_part > 0 {
				y_sub := row_y0 + (f64(s) + 0.5) * w
				#no_bounds_check for pi in 0..<n_part {
					ri := pidx[pi]
					y0v := re_y0[ri]
					if y0v <= y_sub && y_sub < re_y1[ri] {
						xc := re_x0[ri] + (y_sub - y0v) * re_sl[ri]
						d_i8 := re_dr[ri]
						if xc <= x_lo {
							w_left += int(d_i8)
						} else if xc < x_hi {
							x_rel := xc - x_lo
							lpx := int(x_rel)
							if lpx < 0 { lpx = 0 } else if lpx >= vw { lpx = vw - 1 }
							dir_bit := u32(1) if d_i8 > 0 else u32(0)
							cnt_pos[lpx] += 1 | (u64(dir_bit) << 32)
							c_packed[n_cross] = (u32(lpx) << 16) | pack_dense_crossing_u16(x_rel - f64(lpx), dir_bit)
							n_cross += 1
						}
					}
				}
			}

			finish_subscanline_packed(n_cross, w_left, w, rule, vw, acc, ds)
		}
	}

	for lpx in 0..<vw {
		out_cov[lpx] = f32(gfx.clamp01(acc[lpx]))
	}
}

// rasterize_compact_page_edges_window rasterizes a shared read-only []Compact_Page_Edge array
// over a band window [vx0..vx1) x [vy0..vy1) (band-local y, page-space y = band_y0 + vy)
// without per-worker Band_Edge or Row_Active_Edge duplication.
@(private)
rasterize_compact_page_edges_window :: proc(
	page_edges: []Compact_Page_Edge,
	rule: Fill_Rule,
	band_y0: int,
	vx0, vy0, vx1, vy1: int,
	scratch: ^Scanline_Scratch,
	out_cov: []f32,
) {
	vw := vx1 - vx0
	vh := vy1 - vy0
	if vw <= 0 || vh <= 0 || len(out_cov) < vw * vh {
		return
	}
	if len(page_edges) == 0 {
		mem.zero_slice(out_cov[:vw * vh])
		return
	}

	win_y0 := f32(band_y0 + vy0)
	win_y1 := f32(band_y0 + vy1)
	x_hi_f := f32(vx1)

	// Single sequential scan over shared read-only 16-byte page_edges:
	//  - edges already active at win_y0 go straight into active_idx
	//  - edges starting strictly inside (win_y0, win_y1) go into per-row start buckets
	active_idx := make([dynamic]u32, 0, min(len(page_edges) / 2 + 64, len(page_edges)), context.allocator)
	defer delete(active_idx)

	bucket_head_stack: [64]i32 = ---
	bucket_head: []i32
	bucket_head_heap := false
	if vh <= len(bucket_head_stack) {
		bucket_head = bucket_head_stack[:vh]
	} else {
		bucket_head = make([]i32, vh, context.allocator)
		bucket_head_heap = true
	}
	defer if bucket_head_heap { delete(bucket_head, context.allocator) }
	for &bh in bucket_head {
		bh = -1
	}

	start_edge_idx := make([dynamic]u32, 0, 1024, context.allocator)
	start_next := make([dynamic]i32, 0, 1024, context.allocator)
	defer delete(start_edge_idx)
	defer delete(start_next)

	n_pe := len(page_edges)
	#no_bounds_check for ei in 0..<n_pe {
		e := page_edges[ei]
		y1 := abs(e.y1_signed)
		if y1 <= win_y0 || e.y0 >= win_y1 {
			continue
		}
		if e.y0 < win_y0 + 1.0 {
			append(&active_idx, u32(ei))
		} else {
			r := int(e.y0 - win_y0)
			if r < 1 { r = 1 } else if r >= vh { r = vh - 1 }
			node := i32(len(start_edge_idx))
			append(&start_edge_idx, u32(ei))
			append(&start_next, bucket_head[r])
			bucket_head[r] = node
		}
	}

	ds: Dense_Scratch
	ds.alloc = context.allocator
	init_cap := max(len(active_idx), 128)
	ds.cross_packed = make([dynamic]u32, 0, init_cap, context.allocator)
	ds.sorted_val   = make([dynamic]u16, 0, init_cap, context.allocator)
	ds.sort_tmp     = make([dynamic]u16, 0, 2048, context.allocator)
	ds.full_edges   = make(#soa[dynamic]Dense_Full_Edge, 0, min(init_cap, 4096), context.allocator)
	ds.part_idx     = make([dynamic]int, 0, 64, context.allocator)
	ds.px_cnt_pos   = make([]u64, vw, context.allocator)
	ds.px_meta      = make([]u32, 2 * vw + 1, context.allocator)
	ds.ys           = make([dynamic]f64, 0, 64, context.allocator)
	ds.inited       = true
	defer dense_scratch_destroy(&ds)

	x_lo_f := f32(vx0)
	vw_f := f32(vw)
	acc := scratch.dense_acc[:vw]

	// Reusable L1/L2-friendly differential winding buffer for ultra-dense rows (16 sub-pixels/px,
	// exact winding rule for both Non_Zero and Even_Odd with zero crossing sorting).
	// For n_subs == 8, store interleaved [dw_len][8]i32 so all 8 subscanlines accumulate in parallel
	// via SIMD and vertical/steep edges hit a single cache line.
	DW_SX :: 16
	dw_len := vw * DW_SX
	dw_buf: []i32
	dw_acc_i32: []i32
	dw_inited := false
	defer if dw_inited {
		delete(dw_buf, context.allocator)
		delete(dw_acc_i32, context.allocator)
	}

	for lrow in 0..<vh {
		row_y0 := f32(band_y0 + vy0 + lrow)
		row_y1 := row_y0 + 1.0
		row_out := out_cov[lrow * vw : (lrow + 1) * vw]

		if lrow > 0 {
			// Insert edges starting in this row
			cur := bucket_head[lrow]
			#no_bounds_check for cur != -1 {
				append(&active_idx, start_edge_idx[cur])
				cur = start_next[cur]
			}
		}

		n_act := len(active_idx)
		if n_act == 0 {
			mem.zero_slice(row_out)
			continue
		}

		// On extreme rows with >= 100K active edges (~100+ edges per pixel), 8 stratified
		// subscanlines (0.125 px spacing) preserves exact winding on all pixel-aligned features
		// and < 0.05/255 mean difference on dense tangles while halving crossing work.
		n_subs := 8 if n_act >= 100_000 else DENSE_SUBSCANLINES
		row_w_f64 := 1.0 / f64(n_subs)
		row_w_f32 := f32(row_w_f64)

		use_dw := n_act >= max(vw * 16, 4096) && vw <= 4096
		sx_scale := f32(DW_SX) if use_dw else f32(1.0)
		max_xr := vw_f * sx_scale
		guard_f := f32(0.6) if use_dw else max(f32(1e-3), vw_f * 1e-5)

		fused := use_dw && n_subs == 8
		need_dw := dw_len * 8
		if use_dw && !dw_inited {
			dw_buf = make([]i32, need_dw, context.allocator)
			dw_acc_i32 = make([]i32, vw, context.allocator)
			dw_inited = true
		}
		if fused {
			mem.zero_slice(dw_buf)
		} else if cap(ds.full_edges) < n_act {
			reserve(&ds.full_edges, n_act)
		}
		clear(&ds.full_edges)
		clear(&ds.part_idx)
		base_w_left := 0
		y_sub0 := row_y0 + 0.5 * row_w_f32
		n_subs_m1_f := f32(n_subs - 1)

		// Keep survivors in the same index array while the edge is hot.
		// Expiration at the next row must precede all horizontal culling.
		survivors := 0
		act_slice := active_idx[:n_act]
		#no_bounds_check for ai in 0..<n_act {
			ei := act_slice[ai]
			e := page_edges[ei]
			y1 := abs(e.y1_signed)
			if y1 > row_y1 {
				act_slice[survivors] = ei
				survivors += 1
			}
			dir_pos := e.y1_signed > 0.0
			if e.y0 <= row_y0 && y1 >= row_y1 {
				xa := e.x0 + (row_y0 - e.y0) * e.slope
				xb := xa + e.slope
				if xa <= x_lo_f && xb <= x_lo_f {
					base_w_left += 1 if dir_pos else -1
					continue
				}
				if xa >= x_hi_f && xb >= x_hi_f {
					continue
				}
				x_rel0 := ((e.x0 + (y_sub0 - e.y0) * e.slope) - x_lo_f) * sx_scale
				step_x := e.slope * row_w_f32 * sx_scale
				x_rel_last := x_rel0 + n_subs_m1_f * step_x
				if x_rel0 >= guard_f && x_rel0 <= max_xr - guard_f && x_rel_last >= guard_f && x_rel_last <= max_xr - guard_f {
					if fused {
						// Integer winding sums commute. Emit all eight crossings
						// without a second pass through a per-row edge array.
						xr := x_rel0 + 0.5
						delta := i32(1) if dir_pos else i32(-1)
						#unroll for sub in 0..<8 {
							dw_buf[(int(xr) << 3) + sub] += delta
							xr += step_x
						}
						continue
					}
					append(&ds.full_edges, Dense_Full_Edge{
						x_rel   = x_rel0,
						step_x  = step_x,
						dir_bit = 1 if dir_pos else 0,
					})
					continue
				}
			} else {
				sy0 := max(e.y0, row_y0)
				sy1 := min(y1, row_y1)
				if sy1 <= sy0 {
					continue
				}
				xa := e.x0 + (sy0 - e.y0) * e.slope
				xb := e.x0 + (sy1 - e.y0) * e.slope
				if xa >= x_hi_f && xb >= x_hi_f {
					continue
				}
			}
			append(&ds.part_idx, int(ei))
		}

		resize(&active_idx, survivors)
		n_full := len(ds.full_edges)
		n_part := len(ds.part_idx)
		fx := ds.full_edges.x_rel[:n_full]
		fs := ds.full_edges.step_x[:n_full]
		fd := ds.full_edges.dir_bit[:n_full]
		pidx := ds.part_idx[:n_part]

		if use_dw {
			dw_max := dw_len - 1
			if n_subs == 8 {
				w_left_s: [8]i32
				#unroll for s in 0..<8 {
					w_left_s[s] = i32(base_w_left)
				}
				if n_part > 0 {
					#no_bounds_check for pi in 0..<n_part {
						e := page_edges[pidx[pi]]
						y1 := abs(e.y1_signed)
						delta := i32(1) if e.y1_signed > 0.0 else i32(-1)
						#unroll for s in 0..<8 {
							y_sub := row_y0 + (f32(s) + 0.5) * row_w_f32
							if e.y0 <= y_sub && y_sub < y1 {
								xc := e.x0 + (y_sub - e.y0) * e.slope
								if xc <= x_lo_f {
									w_left_s[s] += delta
								} else if xc < x_hi_f {
									idx := int((xc - x_lo_f) * sx_scale + 0.5)
									if idx < 0 { idx = 0 } else if idx > dw_max { idx = dw_max }
									dw_buf[(idx << 3) + s] += delta
								}
							}
						}
					}
				}

				w0 := simd.i32x4{w_left_s[0], w_left_s[1], w_left_s[2], w_left_s[3]}
				w1 := simd.i32x4{w_left_s[4], w_left_s[5], w_left_s[6], w_left_s[7]}
				ones := simd.i32x4{1, 1, 1, 1}
				zeros := simd.i32x4{0, 0, 0, 0}
				inv_tot := f32(1.0) / f32(8 * DW_SX)
				#no_bounds_check for lpx in 0..<vw {
					base := (lpx * DW_SX) << 3
					c0 := zeros
					c1 := zeros
					if rule == .Non_Zero {
						for k in 0..<DW_SX {
							off := base + (k << 3)
							d0 := simd.from_slice(simd.i32x4, dw_buf[off : off + 4])
							d1 := simd.from_slice(simd.i32x4, dw_buf[off + 4 : off + 8])
							w0 += d0
							w1 += d1
							c0 -= transmute(simd.i32x4)simd.lanes_ne(w0, zeros)
							c1 -= transmute(simd.i32x4)simd.lanes_ne(w1, zeros)
						}
						tot_vec := c0 + c1
						row_out[lpx] = f32(simd.reduce_add_ordered(tot_vec)) * inv_tot
					} else {
						for k in 0..<DW_SX {
							off := base + (k << 3)
							d0 := simd.from_slice(simd.i32x4, dw_buf[off : off + 4])
							d1 := simd.from_slice(simd.i32x4, dw_buf[off + 4 : off + 8])
							w0 += d0
							w1 += d1
							c0 += w0 & ones
							c1 += w1 & ones
						}
						tot_vec := c0 + c1
						row_out[lpx] = f32(simd.reduce_add_ordered(tot_vec)) * inv_tot
					}
				}
				continue
			}

			// n_subs == 16: two passes of 8 interleaved subscanlines
			mem.zero_slice(dw_acc_i32)
			for pass in 0..<2 {
				s_base := pass * 8
				mem.zero_slice(dw_buf[:need_dw])
				w_left_s: [8]i32
				#unroll for s in 0..<8 {
					w_left_s[s] = i32(base_w_left)
				}
				#no_bounds_check for i in 0..<n_full {
					st := fs[i]
					xr := fx[i] + 0.5
					if pass == 1 {
						xr += 8.0 * st
					}
					dl := i32(fd[i] << 1) - 1
					#unroll for s in 0..<8 {
						dw_buf[(int(xr) << 3) + s] += dl
						xr += st
					}
				}
				if n_part > 0 {
					#no_bounds_check for pi in 0..<n_part {
						e := page_edges[pidx[pi]]
						y1 := abs(e.y1_signed)
						delta := i32(1) if e.y1_signed > 0.0 else i32(-1)
						#unroll for s in 0..<8 {
							y_sub := row_y0 + (f32(s_base + s) + 0.5) * row_w_f32
							if e.y0 <= y_sub && y_sub < y1 {
								xc := e.x0 + (y_sub - e.y0) * e.slope
								if xc <= x_lo_f {
									w_left_s[s] += delta
								} else if xc < x_hi_f {
									idx := int((xc - x_lo_f) * sx_scale + 0.5)
									if idx < 0 { idx = 0 } else if idx > dw_max { idx = dw_max }
									dw_buf[(idx << 3) + s] += delta
								}
							}
						}
					}
				}
				w0 := simd.i32x4{w_left_s[0], w_left_s[1], w_left_s[2], w_left_s[3]}
				w1 := simd.i32x4{w_left_s[4], w_left_s[5], w_left_s[6], w_left_s[7]}
				ones := simd.i32x4{1, 1, 1, 1}
				zeros := simd.i32x4{0, 0, 0, 0}
				#no_bounds_check for lpx in 0..<vw {
					base := (lpx * DW_SX) << 3
					c0 := zeros
					c1 := zeros
					if rule == .Non_Zero {
						for k in 0..<DW_SX {
							off := base + (k << 3)
							d0 := simd.from_slice(simd.i32x4, dw_buf[off : off + 4])
							d1 := simd.from_slice(simd.i32x4, dw_buf[off + 4 : off + 8])
							w0 += d0
							w1 += d1
							c0 -= transmute(simd.i32x4)simd.lanes_ne(w0, zeros)
							c1 -= transmute(simd.i32x4)simd.lanes_ne(w1, zeros)
						}
						dw_acc_i32[lpx] += simd.reduce_add_ordered(c0 + c1)
					} else {
						for k in 0..<DW_SX {
							off := base + (k << 3)
							d0 := simd.from_slice(simd.i32x4, dw_buf[off : off + 4])
							d1 := simd.from_slice(simd.i32x4, dw_buf[off + 4 : off + 8])
							w0 += d0
							w1 += d1
							c0 += w0 & ones
							c1 += w1 & ones
						}
						dw_acc_i32[lpx] += simd.reduce_add_ordered(c0 + c1)
					}
				}
			}
			inv_tot := f32(1.0) / f32(n_subs * DW_SX)
			#no_bounds_check for lpx in 0..<vw {
				row_out[lpx] = f32(dw_acc_i32[lpx]) * inv_tot
			}
			continue
		}

		mem.zero_slice(acc)
		max_c := n_full + n_part
		if cap(ds.cross_packed) < max_c {
			reserve(&ds.cross_packed, max_c)
		}
		resize(&ds.cross_packed, max_c)
		c_packed := ds.cross_packed[:]

		cnt_pos := ds.px_cnt_pos[:vw]

		for s in 0..<n_subs {
			mem.zero_slice(cnt_pos)
			w_left := base_w_left

			#no_bounds_check for i in 0..<n_full {
				xr := fx[i]
				fx[i] = xr + fs[i]
				lpx := int(xr)
				db := u32(fd[i])
				cnt_pos[lpx] += 1 | (u64(db) << 32)
				c_packed[i] = (u32(lpx) << 16) | (u32((xr - f32(lpx)) * 32767.0) << 1) | db
			}
			n_cross := n_full

			if n_part > 0 {
				y_sub := row_y0 + (f32(s) + 0.5) * row_w_f32
				#no_bounds_check for pi in 0..<n_part {
					e := page_edges[pidx[pi]]
					y1 := abs(e.y1_signed)
					if e.y0 <= y_sub && y_sub < y1 {
						xc := e.x0 + (y_sub - e.y0) * e.slope
						db := u32(1) if e.y1_signed > 0.0 else u32(0)
						if xc <= x_lo_f {
							w_left += int(db << 1) - 1
						} else if xc < x_hi_f {
							x_rel := xc - x_lo_f
							lpx := int(x_rel)
							if lpx < 0 { lpx = 0 } else if lpx >= vw { lpx = vw - 1 }
							cnt_pos[lpx] += 1 | (u64(db) << 32)
							c_packed[n_cross] = (u32(lpx) << 16) | pack_dense_crossing_u16_f32(x_rel - f32(lpx), db)
							n_cross += 1
						}
					}
				}
			}

			finish_subscanline_packed(n_cross, w_left, row_w_f64, rule, vw, acc, &ds)
		}

		#no_bounds_check for lpx in 0..<vw {
			row_out[lpx] = f32(gfx.clamp01(acc[lpx]))
		}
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
		} else if len(local_slice) >= 3 && len(local_slice) <= 64 {
			// Single-direction monotone chain check for ANY base_w_left (e.g. flattened Bezier boundary):
			// if all edges share the same dir and have pairwise-disjoint y-intervals, W only takes {w, w+dir}.
			n_loc := len(local_slice)
			first_dir := local_slice[0].dir
			same_dir := true
			for i in 1..<n_loc {
				if local_slice[i].dir != first_dir {
					same_dir = false
					break
				}
			}
			if same_dir {
				disjoint := true
				for i in 0..<n_loc {
					ei := local_slice[i]
					for j in (i + 1)..<n_loc {
						ej := local_slice[j]
						if ei.y0 < ej.y1 - 1e-12 && ej.y0 < ei.y1 - 1e-12 {
							disjoint = false
							break
						}
					}
					if !disjoint { break }
				}
				if disjoint {
					if rule == .Even_Odd || base_w_left == 0 || base_w_left + int(first_dir) == 0 {
						return analytic_cov, true
					}
					return 1.0, false
				}
			} else if base_w_left == 0 && n_loc <= 16 {
			// Case C (Exact Green's Theorem fast-accept for simple monotone polygons, e.g. rotated
			// rectangles and convex/star-shaped polygons): if all +1 edges have pairwise-disjoint
			// y-intervals, all -1 edges have pairwise-disjoint y-intervals, every overlapping (+1,-1)
			// pair stays on the same side (no crossing), and the dominant-sign chain covers the
			// opposite chain's y-intervals, then W(x,y) is strictly in {0,+1} or {0,-1} everywhere
			// in the pixel -> analytic_cov is 100% mathematically exact.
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

	dense_scratch: Dense_Scratch
	// For huge edge counts (>4096), allocate dense scratch on heap so virtual.Arena
	// does not retain 2x doubling high-water marks across workers.
	dense_alloc := context.allocator if len(edges) > 4096 else context.temp_allocator
	defer dense_scratch_destroy(&dense_scratch)

	bucket_head_stack: [64]i32 = ---
	edge_next_stack:   [512]i32 = ---
	bucket_head: []i32
	edge_next: []i32
	bucket_head_heap := false
	edge_next_heap := false
	aet_alloc := context.allocator if len(edges) > 4096 else context.temp_allocator
	if use_aet {
		if vh <= len(bucket_head_stack) {
			bucket_head = bucket_head_stack[:vh]
		} else {
			bucket_head = make([]i32, vh, aet_alloc)
			bucket_head_heap = true
		}
		if len(edges) <= len(edge_next_stack) {
			edge_next = edge_next_stack[:len(edges)]
		} else {
			edge_next = make([]i32, len(edges), aet_alloc)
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
			bucket_head[r0] = i32(ei)
		}
	}
	defer {
		if bucket_head_heap { delete(bucket_head, aet_alloc) }
		if edge_next_heap   { delete(edge_next, aet_alloc) }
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

		// Only zero crossings (2B/px); area & cover are assigned on first touch (c == 0).
		mem.zero_slice(scratch.crossings[:vw])
		start_winding := 0.0
		row_has_dense := false

		re_x0 := row_edges.x0[:n_re]
		re_y0 := row_edges.y0[:n_re]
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
			slope := re_sl[ri]
			sx0 := ex0 + (sy0 - ey0) * slope if sy0 != ey0 else ex0
			sx1 := ex0 + (sy1 - ey0) * slope
			accumulate_row_segment(scratch, &start_winding, sx0, sy0, sx1, sy1, re_dr[ri], vx0, vw, &row_has_dense)
		}

		// Fast prefix-sum pass: skip runs of 4 zero-crossing pixels without touching area/cover.
		w := start_winding
		cross := scratch.crossings[:vw]
		area := scratch.area[:vw]
		cover := scratch.cover[:vw]
		if rule == .Non_Zero {
			w_cov := f32(gfx.clamp01(abs(w)))
			lpx := 0
			#no_bounds_check for lpx + 4 <= vw {
				if (^u64)(&cross[lpx])^ == 0 {
					row_out[lpx]     = w_cov
					row_out[lpx + 1] = w_cov
					row_out[lpx + 2] = w_cov
					row_out[lpx + 3] = w_cov
					lpx += 4
					continue
				}
				for k in 0..<4 {
					idx := lpx + k
					if cross[idx] == 0 {
						row_out[idx] = w_cov
					} else {
						cov_val := w + area[idx]
						w += cover[idx]
						row_out[idx] = f32(gfx.clamp01(abs(cov_val)))
						w_cov = f32(gfx.clamp01(abs(w)))
					}
				}
				lpx += 4
			}
			#no_bounds_check for lpx < vw {
				if cross[lpx] == 0 {
					row_out[lpx] = w_cov
				} else {
					cov_val := w + area[lpx]
					w += cover[lpx]
					row_out[lpx] = f32(gfx.clamp01(abs(cov_val)))
					w_cov = f32(gfx.clamp01(abs(w)))
				}
				lpx += 1
			}
		} else {
			w_cov := f32(even_odd_triangle_cov(w))
			lpx := 0
			#no_bounds_check for lpx + 4 <= vw {
				if (^u64)(&cross[lpx])^ == 0 {
					row_out[lpx]     = w_cov
					row_out[lpx + 1] = w_cov
					row_out[lpx + 2] = w_cov
					row_out[lpx + 3] = w_cov
					lpx += 4
					continue
				}
				for k in 0..<4 {
					idx := lpx + k
					if cross[idx] == 0 {
						row_out[idx] = w_cov
					} else {
						cov_val := w + area[idx]
						w += cover[idx]
						row_out[idx] = f32(even_odd_triangle_cov(cov_val))
						w_cov = f32(even_odd_triangle_cov(w))
					}
				}
				lpx += 4
			}
			#no_bounds_check for lpx < vw {
				if cross[lpx] == 0 {
					row_out[lpx] = w_cov
				} else {
					cov_val := w + area[lpx]
					w += cover[lpx]
					row_out[lpx] = f32(even_odd_triangle_cov(cov_val))
					w_cov = f32(even_odd_triangle_cov(w))
				}
				lpx += 1
			}
		}

		if row_has_dense {
			dense_count := 0
			max_cross := u16(0)
			dense_x0 := vw
			dense_x1 := 0
			dlpx := 0
			#no_bounds_check for dlpx + 4 <= vw {
				if (^u64)(&cross[dlpx])^ == 0 {
					dlpx += 4
					continue
				}
				for k in 0..<4 {
					idx := dlpx + k
					c := cross[idx]
					if c >= 2 && scratch.needs_dense[idx] {
						dense_count += 1
						if c > max_cross { max_cross = c }
						if idx < dense_x0 { dense_x0 = idx }
						dense_x1 = idx + 1
					}
				}
				dlpx += 4
			}
			#no_bounds_check for dlpx < vw {
				c := cross[dlpx]
				if c >= 2 && scratch.needs_dense[dlpx] {
					dense_count += 1
					if c > max_cross { max_cross = c }
					if dlpx < dense_x0 { dense_x0 = dlpx }
					dense_x1 = dlpx + 1
				}
				dlpx += 1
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
					slope := re_sl[ri]
					sx0 := ex0 + (sy0 - ey0) * slope if sy0 != ey0 else ex0
					sx1 := ex0 + (sy1 - ey0) * slope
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
				if !dense_scratch.inited {
					init_cap := min(max(n_re, 128), len(edges))
					dense_scratch.alloc        = dense_alloc
					dense_scratch.cross_packed = make([dynamic]u32, 0, init_cap, dense_alloc)
					dense_scratch.sorted_val   = make([dynamic]u16, 0, 0, dense_alloc)
					dense_scratch.sort_tmp     = make([dynamic]u16, 0, 0, dense_alloc)
					dense_scratch.full_edges   = make(#soa[dynamic]Dense_Full_Edge, 0, init_cap, dense_alloc)
					dense_scratch.part_idx     = make([dynamic]int, 0, 64, dense_alloc)
					dense_scratch.px_cnt_pos   = make([]u64, vw, dense_alloc)
					dense_scratch.px_meta      = make([]u32, 2 * vw + 1, dense_alloc)
					dense_scratch.ys           = make([dynamic]f64, 0, 96, dense_alloc)
					dense_scratch.inited       = true
				}
				rasterize_dense_row_fallback(row_edges[:], row_y0, row_y1, rule, vx0 + dense_x0, dense_x1 - dense_x0, scratch, row_out[dense_x0:dense_x1], &dense_scratch)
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
