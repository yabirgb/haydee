package haydee_raster

import "core:math"
import "core:mem"
import gfx "../gfx"

SUBPIXEL_DASH_THRESHOLD :: 0.25
MAX_DASH_SEGMENTS       :: 100_000
MAX_BEZIER_DEPTH        :: 16

Path_Verb :: enum u8 {
	Move_To,
	Line_To,
	Quad_To,
	Cubic_To,
	Close,
}

Fill_Rule :: enum u8 {
	Non_Zero,
	Even_Odd,
}

Path :: struct {
	verbs:  []Path_Verb,
	points: []gfx.Vec2,
}

Path_Builder :: struct {
	verbs:     [dynamic]Path_Verb,
	points:    [dynamic]gfx.Vec2,
	allocator: mem.Allocator,
}

Stroke_Style :: struct {
	line_width:   f64,
	line_cap:     gfx.Line_Cap,
	line_join:    gfx.Line_Join,
	miter_limit:  f64,
	dash_pattern: []f64,
	dash_phase:   f64,
}

Band_Edge :: struct {
	x0:  f64, // point at smaller y (y0 < y1)
	y0:  f64,
	x1:  f64, // point at larger y
	y1:  f64,
	dir: i8,  // +1 if downward (orig_y1 > orig_y0), -1 if upward
}

path_builder_init :: proc(pb: ^Path_Builder, allocator := context.allocator) {
	pb.allocator = allocator
	pb.verbs  = make([dynamic]Path_Verb, 0, 64, allocator)
	pb.points = make([dynamic]gfx.Vec2, 0, 128, allocator)
}

path_builder_destroy :: proc(pb: ^Path_Builder) {
	if pb == nil {
		return
	}
	delete(pb.verbs)
	delete(pb.points)
	pb.verbs = nil
	pb.points = nil
}

path_builder_reset :: proc(pb: ^Path_Builder) {
	clear(&pb.verbs)
	clear(&pb.points)
}

path_builder_as_path :: #force_inline proc "contextless" (pb: ^Path_Builder) -> Path {
	return Path{
		verbs  = pb.verbs[:],
		points = pb.points[:],
	}
}

path_move_to :: proc(pb: ^Path_Builder, x, y: f64) {
	append(&pb.verbs, Path_Verb.Move_To)
	append(&pb.points, gfx.Vec2{x, y})
}

path_line_to :: proc(pb: ^Path_Builder, x, y: f64) {
	append(&pb.verbs, Path_Verb.Line_To)
	append(&pb.points, gfx.Vec2{x, y})
}

path_quad_to :: proc(pb: ^Path_Builder, cx, cy, x, y: f64) {
	append(&pb.verbs, Path_Verb.Quad_To)
	append(&pb.points, gfx.Vec2{cx, cy}, gfx.Vec2{x, y})
}

path_cubic_to :: proc(pb: ^Path_Builder, cx1, cy1, cx2, cy2, x, y: f64) {
	append(&pb.verbs, Path_Verb.Cubic_To)
	append(&pb.points, gfx.Vec2{cx1, cy1}, gfx.Vec2{cx2, cy2}, gfx.Vec2{x, y})
}

path_close :: proc(pb: ^Path_Builder) {
	append(&pb.verbs, Path_Verb.Close)
}

// path_rect appends a closed PDF rectangle subpath (`re` operator).
path_rect :: proc(pb: ^Path_Builder, x, y, w, h: f64) {
	path_move_to(pb, x, y)
	path_line_to(pb, x + w, y)
	path_line_to(pb, x + w, y + h)
	path_line_to(pb, x, y + h)
	path_close(pb)
}

// path_compute_bbox returns the conservative control-point bounding box in user space.
path_compute_bbox :: proc "contextless" (path: Path) -> gfx.Rect_F64 {
	if len(path.points) == 0 {
		return gfx.RECT_EMPTY
	}
	r := gfx.RECT_EMPTY
	for p in path.points {
		r = gfx.rect_expand_point(r, p)
	}
	return r
}

@(private)
emit_edge_clipped_to_band :: proc(
	edges: ^[dynamic]Band_Edge,
	p0, p1: gfx.Vec2,
	band_w, band_h: f64,
) {
	if !gfx.is_finite_f64(p0.x) || !gfx.is_finite_f64(p0.y) ||
	   !gfx.is_finite_f64(p1.x) || !gfx.is_finite_f64(p1.y) {
		return
	}
	dy := p1.y - p0.y
	if abs(dy) <= 1e-12 {
		return
	}

	dir: i8 = 1
	a := p0
	b := p1
	if dy < 0.0 {
		dir = -1
		a, b = p1, p0
	}

	// Vertical band culling
	if b.y <= 0.0 || a.y >= band_h {
		return
	}
	// Strictly right of band: cannot affect pixels in [0, band_w)
	if a.x >= band_w && b.x >= band_w {
		return
	}

	// Clip vertically to [0, band_h] in f64 for maximum precision
	seg_dy := b.y - a.y
	inv_dy := 1.0 / seg_dy
	dx := b.x - a.x

	if a.y < 0.0 {
		t := -a.y * inv_dy
		a.x += dx * t
		a.y = 0.0
	}
	if b.y > band_h {
		t := (band_h - a.y) / (b.y - a.y)
		b.x = a.x + (b.x - a.x) * t
		b.y = band_h
	}
	if b.y <= a.y {
		return
	}
	if a.x >= band_w && b.x >= band_w {
		return
	}

	append(edges, Band_Edge{
		x0  = a.x,
		y0  = a.y,
		x1  = b.x,
		y1  = b.y,
		dir = dir,
	})
}

@(private)
point_to_segment_dist :: proc "contextless" (p, a, b: gfx.Vec2) -> f64 {
	vx := b.x - a.x
	vy := b.y - a.y
	len_sq := vx * vx + vy * vy
	if len_sq <= 1e-24 {
		return math.hypot(p.x - a.x, p.y - a.y)
	}
	// Perpendicular distance to infinite line through a->b
	cross := abs((p.x - a.x) * vy - (p.y - a.y) * vx)
	return cross / math.sqrt(len_sq)
}

@(private)
point_within_line_tol :: #force_inline proc "contextless" (p, a, b: gfx.Vec2, tol, tol_sq: f64) -> bool {
	vx := b.x - a.x
	vy := b.y - a.y
	len_sq := vx * vx + vy * vy
	if len_sq <= 1e-24 {
		dx := p.x - a.x
		dy := p.y - a.y
		return dx * dx + dy * dy <= tol_sq
	}
	if len_sq > 1e150 {
		return point_to_segment_dist(p, a, b) <= tol
	}
	cross := (p.x - a.x) * vy - (p.y - a.y) * vx
	return cross * cross <= tol_sq * len_sq
}

@(private)
flatten_quad_band :: proc(
	edges: ^[dynamic]Band_Edge,
	p0, p1, p2: gfx.Vec2,
	tol, band_w, band_h: f64,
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
		if max_y <= 0.0 || min_y >= band_h {
			continue
		}
		if min(it.a.x, min(it.b.x, it.c.x)) >= band_w {
			continue
		}

		if it.depth >= MAX_BEZIER_DEPTH || point_within_line_tol(it.b, it.a, it.c, tol, tol_sq) {
			emit_edge_clipped_to_band(edges, it.a, it.c, band_w, band_h)
			continue
		}

		m01 := gfx.Vec2{0.5 * (it.a.x + it.b.x), 0.5 * (it.a.y + it.b.y)}
		m12 := gfx.Vec2{0.5 * (it.b.x + it.c.x), 0.5 * (it.b.y + it.c.y)}
		mid := gfx.Vec2{0.5 * (m01.x + m12.x), 0.5 * (m01.y + m12.y)}

		stack[sp] = Item{mid, m12, it.c, it.depth + 1}
		sp += 1
		stack[sp] = Item{it.a, m01, mid, it.depth + 1}
		sp += 1
	}
}

@(private)
flatten_cubic_band :: proc(
	edges: ^[dynamic]Band_Edge,
	p0, p1, p2, p3: gfx.Vec2,
	tol, band_w, band_h: f64,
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
		if max_y <= 0.0 || min_y >= band_h {
			continue
		}
		if min(min(it.a.x, it.b.x), min(it.c.x, it.d.x)) >= band_w {
			continue
		}

		if it.depth >= MAX_BEZIER_DEPTH ||
		   (point_within_line_tol(it.b, it.a, it.d, tol, tol_sq) &&
		    point_within_line_tol(it.c, it.a, it.d, tol, tol_sq)) {
			emit_edge_clipped_to_band(edges, it.a, it.d, band_w, band_h)
			continue
		}

		m01 := gfx.Vec2{0.5 * (it.a.x + it.b.x), 0.5 * (it.a.y + it.b.y)}
		m12 := gfx.Vec2{0.5 * (it.b.x + it.c.x), 0.5 * (it.b.y + it.c.y)}
		m23 := gfx.Vec2{0.5 * (it.c.x + it.d.x), 0.5 * (it.c.y + it.d.y)}
		q01 := gfx.Vec2{0.5 * (m01.x + m12.x), 0.5 * (m01.y + m12.y)}
		q12 := gfx.Vec2{0.5 * (m12.x + m23.x), 0.5 * (m12.y + m23.y)}
		mid := gfx.Vec2{0.5 * (q01.x + q12.x), 0.5 * (q01.y + q12.y)}

		stack[sp] = Item{mid, q12, m23, it.d, it.depth + 1}
		sp += 1
		stack[sp] = Item{it.a, m01, q01, mid, it.depth + 1}
		sp += 1
	}
}

// flatten_path_to_band_edges transforms path coordinates in f64 by ctm, subtracts
// (band_x0, band_y0) in f64 before flattening curves, and appends band-clipped edges.
flatten_path_to_band_edges :: proc(
	edges: ^[dynamic]Band_Edge,
	path: Path,
	ctm: gfx.Matrix_2D,
	band_x0, band_y0: f64,
	band_w, band_h: int,
	flatness := 1.0,
) {
	if len(path.verbs) == 0 || band_w <= 0 || band_h <= 0 {
		return
	}

	to_band :: #force_inline proc "contextless" (m: gfx.Matrix_2D, p: gfx.Vec2, bx, by: f64) -> gfx.Vec2 {
		tp := gfx.matrix_transform_point(m, p)
		return gfx.Vec2{tp.x - bx, tp.y - by}
	}

	tol := clamp(flatness * 0.05, 0.01, 0.25)
	bw := f64(band_w)
	bh := f64(band_h)

	pt_idx := 0
	has_cur := false
	sub_start := gfx.Vec2{}
	cur := gfx.Vec2{}

	for v in path.verbs {
		switch v {
		case .Move_To:
			if pt_idx >= len(path.points) {
				return
			}
			if has_cur {
				emit_edge_clipped_to_band(edges, cur, sub_start, bw, bh)
			}
			p := to_band(ctm, path.points[pt_idx], band_x0, band_y0)
			pt_idx += 1
			sub_start = p
			cur = p
			has_cur = true

		case .Line_To:
			if pt_idx >= len(path.points) {
				return
			}
			p := to_band(ctm, path.points[pt_idx], band_x0, band_y0)
			pt_idx += 1
			if has_cur {
				emit_edge_clipped_to_band(edges, cur, p, bw, bh)
				cur = p
			} else {
				sub_start = p
				cur = p
				has_cur = true
			}

		case .Quad_To:
			if pt_idx + 1 >= len(path.points) {
				return
			}
			c1 := to_band(ctm, path.points[pt_idx], band_x0, band_y0)
			p  := to_band(ctm, path.points[pt_idx + 1], band_x0, band_y0)
			pt_idx += 2
			if has_cur {
				flatten_quad_band(edges, cur, c1, p, tol, bw, bh)
				cur = p
			} else {
				sub_start = p
				cur = p
				has_cur = true
			}

		case .Cubic_To:
			if pt_idx + 2 >= len(path.points) {
				return
			}
			c1 := to_band(ctm, path.points[pt_idx], band_x0, band_y0)
			c2 := to_band(ctm, path.points[pt_idx + 1], band_x0, band_y0)
			p  := to_band(ctm, path.points[pt_idx + 2], band_x0, band_y0)
			pt_idx += 3
			if has_cur {
				flatten_cubic_band(edges, cur, c1, c2, p, tol, bw, bh)
				cur = p
			} else {
				sub_start = p
				cur = p
				has_cur = true
			}

		case .Close:
			if has_cur {
				emit_edge_clipped_to_band(edges, cur, sub_start, bw, bh)
				cur = sub_start
			}
		}
	}

	if has_cur {
		emit_edge_clipped_to_band(edges, cur, sub_start, bw, bh)
	}
}

// ---------- Stroke Expansion, Zero-Length Round Cap, and Subpixel Dash Integration ----------

@(private)
Dash_Metrics :: struct {
	has_dash:    bool,
	on_sum:      f64,
	off_sum:     f64,
	period:      f64,
	fraction:    f64,
	period_dev:  f64,
	is_subpixel: bool,
}

analyze_dash_pattern :: proc(style: Stroke_Style, ctm_scale: f64) -> Dash_Metrics {
	if len(style.dash_pattern) == 0 {
		return Dash_Metrics{has_dash = false, fraction = 1.0}
	}

	n := len(style.dash_pattern)
	step_cnt := n if (n & 1) == 0 else (n * 2)
	cap_pad := max(style.line_width, 0.0) if (style.line_cap == .Square || style.line_cap == .Round) else 0.0

	on_sum := 0.0
	off_sum := 0.0
	eff_on_sum := 0.0
	eff_off_sum := 0.0

	for i := 0; i < step_cnt; i += 2 {
		d_on := max(gfx.sanitize_f64(style.dash_pattern[i % n], 0.0), 0.0)
		d_off := max(gfx.sanitize_f64(style.dash_pattern[(i + 1) % n], 0.0), 0.0)
		on_sum += d_on
		off_sum += d_off

		if cap_pad > 0.0 && (d_on > 0.0 || style.line_cap == .Round) {
			rem_off := max(d_off - cap_pad, 0.0)
			eff_on_sum += d_on + (d_off - rem_off)
			eff_off_sum += rem_off
		} else {
			eff_on_sum += d_on
			eff_off_sum += d_off
		}
	}

	period := on_sum + off_sum
	if period <= 1e-18 {
		return Dash_Metrics{has_dash = false, fraction = 1.0}
	}

	fraction := clamp(eff_on_sum / period, 0.0, 1.0)
	period_dev := period * max(ctm_scale, 0.0)
	if eff_off_sum <= 1e-18 && period_dev < SUBPIXEL_DASH_THRESHOLD && (on_sum > 0.0 || style.line_cap == .Round) {
		return Dash_Metrics{
			has_dash    = true,
			on_sum      = period,
			off_sum     = 0.0,
			period      = period,
			fraction    = 1.0,
			period_dev  = period_dev,
			is_subpixel = true,
		}
	}

	return Dash_Metrics{
		has_dash    = true,
		on_sum      = on_sum,
		off_sum     = off_sum,
		period      = period,
		fraction    = fraction,
		period_dev  = period_dev,
		is_subpixel = period_dev < SUBPIXEL_DASH_THRESHOLD,
	}
}

@(private)
emit_ccw_poly_band :: proc(
	edges: ^[dynamic]Band_Edge,
	pts: []gfx.Vec2,
	ctm: gfx.Matrix_2D,
	band_x0, band_y0, band_w, band_h: f64,
	in_device_space: bool,
) {
	if len(pts) < 3 {
		return
	}
	prev := pts[len(pts) - 1]
	if !in_device_space {
		prev = gfx.matrix_transform_point(ctm, prev)
		prev.x -= band_x0
		prev.y -= band_y0
	} else {
		prev.x -= band_x0
		prev.y -= band_y0
	}

	for p_raw in pts {
		cur := p_raw
		if !in_device_space {
			cur = gfx.matrix_transform_point(ctm, cur)
		}
		cur.x -= band_x0
		cur.y -= band_y0
		emit_edge_clipped_to_band(edges, prev, cur, band_w, band_h)
		prev = cur
	}
}

@(private)
emit_ccw_tri_or_quad :: proc(
	edges: ^[dynamic]Band_Edge,
	pts: []gfx.Vec2,
	ctm: gfx.Matrix_2D,
	band_x0, band_y0, band_w, band_h: f64,
	in_device_space: bool,
) {
	if len(pts) < 3 {
		return
	}
	// Ensure consistent CCW orientation in construction space so non-zero winding never cancels
	area2 := 0.0
	for i in 0..<len(pts) {
		j := (i + 1) % len(pts)
		area2 += pts[i].x * pts[j].y - pts[j].x * pts[i].y
	}
	if abs(area2) <= 1e-24 {
		return
	}
	if area2 > 0.0 {
		emit_ccw_poly_band(edges, pts, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
	} else {
		rev: [8]gfx.Vec2
		n := min(len(pts), 8)
		for i in 0..<n {
			rev[i] = pts[n - 1 - i]
		}
		emit_ccw_poly_band(edges, rev[:n], ctm, band_x0, band_y0, band_w, band_h, in_device_space)
	}
}

@(private)
is_conformal_ctm :: #force_inline proc "contextless" (m: gfx.Matrix_2D) -> bool {
	s0 := m.a * m.a + m.b * m.b
	s1 := m.c * m.c + m.d * m.d
	dot := m.a * m.c + m.b * m.d
	smax := max(max(s0, s1), 1.0)
	return abs(s0 - s1) <= 1e-6 * smax && abs(dot) <= 1e-6 * smax
}

@(private)
stamp_round_dot_cov :: proc "contextless" (
	dot_cov: []f32,
	cx, cy, dev_r: f64,
	band_w, band_h: int,
) {
	if dev_r <= 0.0 || band_w <= 0 || band_h <= 0 {
		return
	}
	if dev_r <= 0.5 {
		x0 := max(int(math.floor(cx - dev_r)), 0)
		x1 := min(int(math.ceil(cx + dev_r)), band_w)
		y0 := max(int(math.floor(cy - dev_r)), 0)
		y1 := min(int(math.ceil(cy + dev_r)), band_h)
		for py in y0..<y1 {
			fy := max(min(cy + dev_r, f64(py + 1)) - max(cy - dev_r, f64(py)), 0.0)
			if fy <= 0.0 { continue }
			row_off := py * band_w
			for px in x0..<x1 {
				fx := max(min(cx + dev_r, f64(px + 1)) - max(cx - dev_r, f64(px)), 0.0)
				if fx <= 0.0 { continue }
				c := f32(min(1.0, fx * fy * (math.PI * 0.25)))
				idx := row_off + px
				dot_cov[idx] = min(dot_cov[idx] + c, 1.0)
			}
		}
		return
	}

	r_out := dev_r + 0.5
	r_in := max(dev_r - 0.5, 0.0)
	r_in_sq := r_in * r_in
	r_out_sq := r_out * r_out
	x0 := max(int(math.floor(cx - r_out)), 0)
	x1 := min(int(math.ceil(cx + r_out)), band_w)
	y0 := max(int(math.floor(cy - r_out)), 0)
	y1 := min(int(math.ceil(cy + r_out)), band_h)
	for py in y0..<y1 {
		dy := f64(py) + 0.5 - cy
		dy2 := dy * dy
		row_off := py * band_w
		for px in x0..<x1 {
			dx := f64(px) + 0.5 - cx
			d2 := dx * dx + dy2
			if d2 <= r_in_sq {
				dot_cov[row_off + px] = 1.0
			} else if d2 < r_out_sq {
				c := f32(clamp(r_out - math.sqrt(d2), 0.0, 1.0))
				idx := row_off + px
				dot_cov[idx] = min(dot_cov[idx] + c, 1.0)
			}
		}
	}
}

@(private)
emit_round_disk :: proc(
	edges: ^[dynamic]Band_Edge,
	center: gfx.Vec2,
	radius: f64,
	dev_radius: f64,
	ctm: gfx.Matrix_2D,
	band_x0, band_y0, band_w, band_h: f64,
	in_device_space: bool,
) {
	if radius <= 0.0 {
		return
	}
	dc := center if in_device_space else gfx.matrix_transform_point(ctm, center)
	dcx := dc.x - band_x0
	dcy := dc.y - band_y0
	pad := dev_radius + 1.0
	if dcy + pad <= 0.0 || dcy - pad >= band_h || dcx + pad <= 0.0 || dcx - pad >= band_w {
		return
	}
	n := clamp(int(math.ceil(math.PI * math.sqrt(max(dev_radius, 1.0) * 4.0))), 12, 64)
	step := (2.0 * math.PI) / f64(n)
	cos_s := math.cos(step)
	sin_s := math.sin(step)
	start := gfx.Vec2{center.x + radius, center.y}
	if !in_device_space {
		start = gfx.matrix_transform_point(ctm, start)
	}
	start.x -= band_x0
	start.y -= band_y0
	prev := start
	rx := radius
	ry := 0.0

	for i in 1..=n {
		p: gfx.Vec2
		if i == n {
			p = start
		} else {
			nrx := rx * cos_s - ry * sin_s
			nry := rx * sin_s + ry * cos_s
			rx, ry = nrx, nry
			p = gfx.Vec2{center.x + rx, center.y + ry}
			if !in_device_space {
				p = gfx.matrix_transform_point(ctm, p)
			}
			p.x -= band_x0
			p.y -= band_y0
		}
		emit_edge_clipped_to_band(edges, prev, p, band_w, band_h)
		prev = p
	}
}

@(private)
flatten_polyline_user_quad :: proc(
	out: ^[dynamic]gfx.Vec2,
	p0, p1, p2: gfx.Vec2,
	tol: f64,
) {
	Item :: struct { a, b, c: gfx.Vec2, depth: u8 }
	stack: [MAX_BEZIER_DEPTH + 1]Item
	sp := 1
	stack[0] = Item{p0, p1, p2, 0}

	for sp > 0 {
		sp -= 1
		it := stack[sp]
		if point_to_segment_dist(it.b, it.a, it.c) <= tol || it.depth >= MAX_BEZIER_DEPTH {
			append(out, it.c)
			continue
		}
		m01 := gfx.Vec2{0.5 * (it.a.x + it.b.x), 0.5 * (it.a.y + it.b.y)}
		m12 := gfx.Vec2{0.5 * (it.b.x + it.c.x), 0.5 * (it.b.y + it.c.y)}
		mid := gfx.Vec2{0.5 * (m01.x + m12.x), 0.5 * (m01.y + m12.y)}
		stack[sp] = Item{mid, m12, it.c, it.depth + 1}
		sp += 1
		stack[sp] = Item{it.a, m01, mid, it.depth + 1}
		sp += 1
	}
}

@(private)
flatten_polyline_user_cubic :: proc(
	out: ^[dynamic]gfx.Vec2,
	p0, p1, p2, p3: gfx.Vec2,
	tol: f64,
) {
	Item :: struct { a, b, c, d: gfx.Vec2, depth: u8 }
	stack: [MAX_BEZIER_DEPTH + 1]Item
	sp := 1
	stack[0] = Item{p0, p1, p2, p3, 0}

	for sp > 0 {
		sp -= 1
		it := stack[sp]
		d1 := point_to_segment_dist(it.b, it.a, it.d)
		d2 := point_to_segment_dist(it.c, it.a, it.d)
		if max(d1, d2) <= tol || it.depth >= MAX_BEZIER_DEPTH {
			append(out, it.d)
			continue
		}
		m01 := gfx.Vec2{0.5 * (it.a.x + it.b.x), 0.5 * (it.a.y + it.b.y)}
		m12 := gfx.Vec2{0.5 * (it.b.x + it.c.x), 0.5 * (it.b.y + it.c.y)}
		m23 := gfx.Vec2{0.5 * (it.c.x + it.d.x), 0.5 * (it.c.y + it.d.y)}
		q01 := gfx.Vec2{0.5 * (m01.x + m12.x), 0.5 * (m01.y + m12.y)}
		q12 := gfx.Vec2{0.5 * (m12.x + m23.x), 0.5 * (m12.y + m23.y)}
		mid := gfx.Vec2{0.5 * (q01.x + q12.x), 0.5 * (q01.y + q12.y)}
		stack[sp] = Item{mid, q12, m23, it.d, it.depth + 1}
		sp += 1
		stack[sp] = Item{it.a, m01, q01, mid, it.depth + 1}
		sp += 1
	}
}

@(private)
stroke_polyline_segments :: proc(
	edges: ^[dynamic]Band_Edge,
	pts: []gfx.Vec2,
	closed: bool,
	radius: f64,
	dev_radius: f64,
	style: Stroke_Style,
	ctm: gfx.Matrix_2D,
	band_x0, band_y0, band_w, band_h: f64,
	in_device_space: bool,
) {
	n := len(pts)
	if n < 2 {
		return
	}

	seg_count := n if closed else (n - 1)
	if seg_count <= 0 {
		return
	}

	// Build non-degenerate segments (stack-allocated for small polylines like rectangles/quads
	// to avoid leaking millions of temp_allocator slices in giant multi-subpath strokes like abismo).
	Segment :: struct {
		p0, p1: gfx.Vec2,
		u:      gfx.Vec2, // unit tangent
		n:      gfx.Vec2, // left normal (-u.y, u.x)
	}
	segs_stack: [32]Segment
	segs_heap: [dynamic]Segment
	use_heap_segs := seg_count > len(segs_stack)
	if use_heap_segs {
		segs_heap = make([dynamic]Segment, 0, seg_count, context.allocator)
	}
	defer if use_heap_segs {
		delete(segs_heap)
	}
	n_segs_stack := 0

	for i in 0..<seg_count {
		a := pts[i]
		b := pts[(i + 1) % n]
		dx := b.x - a.x
		dy := b.y - a.y
		len_ab := math.hypot(dx, dy)
		if len_ab <= 1e-12 {
			continue
		}
		inv_l := 1.0 / len_ab
		ux := dx * inv_l
		uy := dy * inv_l
		seg := Segment{
			p0 = a,
			p1 = b,
			u  = gfx.Vec2{ux, uy},
			n  = gfx.Vec2{-uy, ux},
		}
		if use_heap_segs {
			append(&segs_heap, seg)
		} else {
			segs_stack[n_segs_stack] = seg
			n_segs_stack += 1
		}
	}
	segs := segs_heap[:] if use_heap_segs else segs_stack[:n_segs_stack]

	if len(segs) == 0 {
		// Degenerate zero-length subpath -> round cap produces disk per ISO 8.5.3.2
		if style.line_cap == .Round {
			emit_round_disk(edges, pts[0], radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
		}
		return
	}

	// Segment quads (culling strictly off-band segments before building polygons)
	dev_margin := dev_radius * (1.5 if style.line_cap == .Square else 1.0) + 2.0
	for s in segs {
		ay := (s.p0.y if in_device_space else (ctm.b * s.p0.x + ctm.d * s.p0.y + ctm.f)) - band_y0
		by := (s.p1.y if in_device_space else (ctm.b * s.p1.x + ctm.d * s.p1.y + ctm.f)) - band_y0
		if max(ay, by) < -dev_margin || min(ay, by) > band_h + dev_margin {
			continue
		}
		nx := s.n.x * radius
		ny := s.n.y * radius
		quad := [4]gfx.Vec2{
			gfx.Vec2{s.p0.x - nx, s.p0.y - ny},
			gfx.Vec2{s.p1.x - nx, s.p1.y - ny},
			gfx.Vec2{s.p1.x + nx, s.p1.y + ny},
			gfx.Vec2{s.p0.x + nx, s.p0.y + ny},
		}
		emit_ccw_tri_or_quad(edges, quad[:], ctm, band_x0, band_y0, band_w, band_h, in_device_space)
	}

	// Caps for open subpaths
	if !closed {
		first := segs[0]
		last := segs[len(segs) - 1]
		switch style.line_cap {
		case .Butt:
			// nothing extra
		case .Square:
			// Extend start backward by first.u * radius
			s0 := first.p0
			ext0 := gfx.Vec2{s0.x - first.u.x * radius, s0.y - first.u.y * radius}
			nx0 := first.n.x * radius
			ny0 := first.n.y * radius
			q0 := [4]gfx.Vec2{
				gfx.Vec2{ext0.x - nx0, ext0.y - ny0},
				gfx.Vec2{s0.x - nx0, s0.y - ny0},
				gfx.Vec2{s0.x + nx0, s0.y + ny0},
				gfx.Vec2{ext0.x + nx0, ext0.y + ny0},
			}
			emit_ccw_tri_or_quad(edges, q0[:], ctm, band_x0, band_y0, band_w, band_h, in_device_space)

			// Extend end forward by last.u * radius
			s1 := last.p1
			ext1 := gfx.Vec2{s1.x + last.u.x * radius, s1.y + last.u.y * radius}
			nx1 := last.n.x * radius
			ny1 := last.n.y * radius
			q1 := [4]gfx.Vec2{
				gfx.Vec2{s1.x - nx1, s1.y - ny1},
				gfx.Vec2{ext1.x - nx1, ext1.y - ny1},
				gfx.Vec2{ext1.x + nx1, ext1.y + ny1},
				gfx.Vec2{s1.x + nx1, s1.y + ny1},
			}
			emit_ccw_tri_or_quad(edges, q1[:], ctm, band_x0, band_y0, band_w, band_h, in_device_space)
		case .Round:
			emit_round_disk(edges, first.p0, radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
			emit_round_disk(edges, last.p1, radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
		}
	}

	// Joins
	join_count := len(segs) if closed else (len(segs) - 1)
	miter_lim := max(style.miter_limit, 1.0)
	join_margin := dev_radius * miter_lim + 2.0
	for i in 0..<join_count {
		s_in  := segs[i]
		s_out := segs[(i + 1) % len(segs)]
		v := s_in.p1
		vy := (v.y if in_device_space else (ctm.b * v.x + ctm.d * v.y + ctm.f)) - band_y0
		if vy < -join_margin || vy > band_h + join_margin {
			continue
		}
		dot_u := s_in.u.x * s_out.u.x + s_in.u.y * s_out.u.y
		if dot_u > 1.0 - 1e-12 {
			continue
		}

		switch style.line_join {
		case .Round:
			emit_round_disk(edges, v, radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)

		case .Bevel, .Miter:
			cross_u := s_in.u.x * s_out.u.y - s_in.u.y * s_out.u.x
			// Outer normal is -n if turning left (cross_u > 0), +n if turning right (cross_u < 0)
			sign := -1.0 if cross_u >= 0.0 else 1.0
			p_a := gfx.Vec2{v.x + sign * s_in.n.x * radius, v.y + sign * s_in.n.y * radius}
			p_b := gfx.Vec2{v.x + sign * s_out.n.x * radius, v.y + sign * s_out.n.y * radius}

			use_miter := false
			if style.line_join == .Miter {
				half_sin2 := 0.5 * (1.0 + dot_u) if dot_u >= 0.0 else (0.5 * (cross_u * cross_u) / max(1.0 - dot_u, 1e-18))
				if half_sin2 > 1e-18 && (half_sin2 * miter_lim * miter_lim) >= 1.0 {
					use_miter = true
				}
			}

			if use_miter {
				// Intersect line through p_a dir s_in.u and line through p_b dir s_out.u
				denom := s_in.u.x * s_out.u.y - s_in.u.y * s_out.u.x
				if abs(denom) > 1e-18 {
					dx := p_b.x - p_a.x
					dy := p_b.y - p_a.y
					t := (dx * s_out.u.y - dy * s_out.u.x) / denom
					m_pt := gfx.Vec2{p_a.x + t * s_in.u.x, p_a.y + t * s_in.u.y}
					quad := [4]gfx.Vec2{v, p_a, m_pt, p_b}
					emit_ccw_tri_or_quad(edges, quad[:], ctm, band_x0, band_y0, band_w, band_h, in_device_space)
				} else {
					tri := [3]gfx.Vec2{v, p_a, p_b}
					emit_ccw_tri_or_quad(edges, tri[:], ctm, band_x0, band_y0, band_w, band_h, in_device_space)
				}
			} else {
				tri := [3]gfx.Vec2{v, p_a, p_b}
				emit_ccw_tri_or_quad(edges, tri[:], ctm, band_x0, band_y0, band_w, band_h, in_device_space)
			}
		}
	}
}

@(private)
emit_dashed_subpath :: proc(
	edges: ^[dynamic]Band_Edge,
	pts: []gfx.Vec2,
	closed: bool,
	radius, dev_radius: f64,
	style: Stroke_Style,
	dm: Dash_Metrics,
	ctm: gfx.Matrix_2D,
	band_x0, band_y0, band_w, band_h: f64,
	in_device_space: bool,
) -> (attenuated_fallback: bool) {
	if len(pts) < 2 {
		return false
	}

	// Build flat expanded pattern array (stack buffer for <= 128, temp heap slice for long patterns like guion_mil)
	pat_stack: [128]f64
	pat_dyn: []f64
	defer if len(pat_dyn) > 0 {
		delete(pat_dyn, context.temp_allocator)
	}
	pat_buf: []f64
	pat_len := 0
	if (len(style.dash_pattern) & 1) == 0 {
		pat_len = len(style.dash_pattern)
		if pat_len <= len(pat_stack) {
			pat_buf = pat_stack[:pat_len]
		} else {
			pat_dyn = make([]f64, pat_len, context.temp_allocator)
			pat_buf = pat_dyn
		}
		for i in 0..<pat_len {
			pat_buf[i] = max(gfx.sanitize_f64(style.dash_pattern[i], 0.0), 0.0)
		}
	} else {
		n_raw := len(style.dash_pattern)
		pat_len = n_raw * 2
		if pat_len <= len(pat_stack) {
			pat_buf = pat_stack[:pat_len]
		} else {
			pat_dyn = make([]f64, pat_len, context.temp_allocator)
			pat_buf = pat_dyn
		}
		for i in 0..<n_raw {
			val := max(gfx.sanitize_f64(style.dash_pattern[i], 0.0), 0.0)
			pat_buf[i] = val
			pat_buf[i + n_raw] = val
		}
	}
	if pat_len == 0 || dm.period <= 1e-18 {
		stroke_polyline_segments(edges, pts, closed, radius, dev_radius, style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
		return false
	}

	// Normalize phase in O(1)
	phase := math.mod(gfx.sanitize_f64(style.dash_phase, 0.0), dm.period)
	if phase < 0.0 {
		phase += dm.period
	}

	dash_idx := 0
	dash_rem := pat_buf[0]
	for phase > 0.0 {
		if phase < dash_rem {
			dash_rem -= phase
			phase = 0.0
			break
		}
		phase -= dash_rem
		dash_idx = (dash_idx + 1) % pat_len
		dash_rem = pat_buf[dash_idx]
	}

	segment_band_t_range :: #force_inline proc "contextless" (ay, by, y_lo, y_hi: f64) -> (t0, t1: f64, visible: bool) {
		if max(ay, by) < y_lo || min(ay, by) > y_hi {
			return 0.0, 0.0, false
		}
		t0 = 0.0
		t1 = 1.0
		dy_dev := by - ay
		if abs(dy_dev) > 1e-12 {
			ta := (y_lo - ay) / dy_dev
			tb := (y_hi - ay) / dy_dev
			t0 = max(0.0, min(ta, tb))
			t1 = min(1.0, max(ta, tb))
		}
		return t0, t1, t1 > t0 + 1e-12
	}

	advance_dash_state :: #force_inline proc "contextless" (
		dist: f64,
		period: f64,
		pat_buf: []f64,
		pat_len: int,
		dash_idx: ^int,
		dash_rem: ^f64,
	) {
		adv := math.mod(dist, period)
		for adv > 0.0 {
			if adv < dash_rem^ {
				dash_rem^ -= adv
				break
			}
			adv -= dash_rem^
			dash_idx^ = (dash_idx^ + 1) % pat_len
			dash_rem^ = pat_buf[dash_idx^]
		}
	}

	// Check clipped-to-band segment piece count against safety cap so adversarial lines cannot hang
	// while huge off-band dashed paths (e.g. abismo) still render exact dashes in visible bands.
	total_len := 0.0
	visible_len := 0.0
	dev_margin := dev_radius * max(style.miter_limit, 1.5 if style.line_cap == .Square else 1.0) + 2.0
	y_lo := -dev_margin
	y_hi := band_h + dev_margin
	seg_count := len(pts) if closed else (len(pts) - 1)
	for i in 0..<seg_count {
		a := pts[i]
		b := pts[(i + 1) % len(pts)]
		sl := math.hypot(b.x - a.x, b.y - a.y)
		total_len += sl
		ay := (a.y if in_device_space else (ctm.b * a.x + ctm.d * a.y + ctm.f)) - band_y0
		by := (b.y if in_device_space else (ctm.b * b.x + ctm.d * b.y + ctm.f)) - band_y0
		t0, t1, vis := segment_band_t_range(ay, by, y_lo, y_hi)
		if vis {
			visible_len += (t1 - t0) * sl
		}
	}
	if total_len <= 1e-12 {
		if (dash_idx & 1) == 0 && style.line_cap == .Round {
			emit_round_disk(edges, pts[0], radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
		}
		return false
	}

	est_pieces := visible_len / dm.period
	if est_pieces > f64(MAX_DASH_SEGMENTS) {
		stroke_polyline_segments(edges, pts, closed, radius, dev_radius, style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
		return true
	}

	cur_dash := make([dynamic]gfx.Vec2, 0, 16, context.temp_allocator)
	defer delete(cur_dash)

	if (dash_idx & 1) == 0 {
		append(&cur_dash, pts[0])
	}

	for i in 0..<seg_count {
		a := pts[i]
		b := pts[(i + 1) % len(pts)]
		seg_dx := b.x - a.x
		seg_dy := b.y - a.y
		seg_len := math.hypot(seg_dx, seg_dy)
		if seg_len <= 1e-12 {
			continue
		}

		ay := (a.y if in_device_space else (ctm.b * a.x + ctm.d * a.y + ctm.f)) - band_y0
		by := (b.y if in_device_space else (ctm.b * b.x + ctm.d * b.y + ctm.f)) - band_y0
		t0, t1, vis := segment_band_t_range(ay, by, y_lo, y_hi)
		if !vis {
			if len(cur_dash) >= 2 {
				stroke_polyline_segments(edges, cur_dash[:], false, radius, dev_radius, style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
			}
			clear(&cur_dash)
			advance_dash_state(seg_len, dm.period, pat_buf[:], pat_len, &dash_idx, &dash_rem)
			if (dash_idx & 1) == 0 {
				append(&cur_dash, b)
			}
			continue
		}

		pos := t0 * seg_len
		end_pos := t1 * seg_len
		if t0 > 1e-12 {
			if len(cur_dash) >= 2 {
				stroke_polyline_segments(edges, cur_dash[:], false, radius, dev_radius, style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
			}
			clear(&cur_dash)
			advance_dash_state(pos, dm.period, pat_buf[:], pat_len, &dash_idx, &dash_rem)
			if (dash_idx & 1) == 0 {
				append(&cur_dash, gfx.Vec2{a.x + seg_dx * t0, a.y + seg_dy * t0})
			}
		}

		for pos < end_pos - 1e-12 {
			for dash_rem <= 1e-12 {
				if (dash_idx & 1) == 0 && len(cur_dash) >= 2 {
					stroke_polyline_segments(edges, cur_dash[:], false, radius, dev_radius, style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
					clear(&cur_dash)
				} else if (dash_idx & 1) == 0 && len(cur_dash) == 1 {
					if style.line_cap == .Round {
						emit_round_disk(edges, cur_dash[0], radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
					}
					clear(&cur_dash)
				}
				dash_idx = (dash_idx + 1) % pat_len
				dash_rem = pat_buf[dash_idx]
				if (dash_idx & 1) == 0 {
					t := pos / seg_len
					append(&cur_dash, gfx.Vec2{a.x + seg_dx * t, a.y + seg_dy * t})
				}
			}

			rem_seg := end_pos - pos
			step := min(rem_seg, dash_rem)
			pos += step
			dash_rem -= step
			t := pos / seg_len
			pt := gfx.Vec2{a.x + seg_dx * t, a.y + seg_dy * t}

			if (dash_idx & 1) == 0 {
				if len(cur_dash) == 0 {
					t_prev := (pos - step) / seg_len
					append(&cur_dash, gfx.Vec2{a.x + seg_dx * t_prev, a.y + seg_dy * t_prev})
				}
				append(&cur_dash, pt)
			}

			if dash_rem <= 1e-12 {
				if (dash_idx & 1) == 0 {
					if len(cur_dash) >= 2 {
						stroke_polyline_segments(edges, cur_dash[:], false, radius, dev_radius, style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
					} else if len(cur_dash) == 1 && style.line_cap == .Round {
						emit_round_disk(edges, cur_dash[0], radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
					}
					clear(&cur_dash)
				}
				dash_idx = (dash_idx + 1) % pat_len
				dash_rem = pat_buf[dash_idx]
				if (dash_idx & 1) == 0 && pos < end_pos - 1e-12 {
					append(&cur_dash, pt)
				}
			}
		}

		if t1 < 1.0 - 1e-12 {
			if len(cur_dash) >= 2 {
				stroke_polyline_segments(edges, cur_dash[:], false, radius, dev_radius, style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
			}
			clear(&cur_dash)
			advance_dash_state((1.0 - t1) * seg_len, dm.period, pat_buf[:], pat_len, &dash_idx, &dash_rem)
			if (dash_idx & 1) == 0 {
				append(&cur_dash, b)
			}
		}
	}

	if len(cur_dash) >= 2 {
		stroke_polyline_segments(edges, cur_dash[:], false, radius, dev_radius, style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
	} else if len(cur_dash) == 1 && style.line_cap == .Round {
		emit_round_disk(edges, cur_dash[0], radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
	}
	return false
}

// flatten_stroke_to_band_edges expands a stroked path (including ISO 8.5.3.2 zero-length
// round caps, joins, miters, and dashes) into band-relative fill edges, and returns
// `coverage_scale` (equals 1.0 normally, or `on/(on+off)` for subpixel dash integration).
flatten_stroke_to_band_edges :: proc(
	edges: ^[dynamic]Band_Edge,
	path: Path,
	style: Stroke_Style,
	ctm: gfx.Matrix_2D,
	band_x0, band_y0: f64,
	band_w, band_h: int,
	flatness := 1.0,
) -> (coverage_scale: f64) {
	dummy_zero := false
	cov, _ := flatten_stroke_with_dot_cov(edges, nil, &dummy_zero, path, style, ctm, band_x0, band_y0, band_w, band_h, flatness)
	return cov
}

@(private)
flatten_stroke_with_dot_cov :: proc(
	edges: ^[dynamic]Band_Edge,
	dot_cov: []f32,
	dot_cov_zeroed: ^bool,
	path: Path,
	style: Stroke_Style,
	ctm: gfx.Matrix_2D,
	band_x0, band_y0: f64,
	band_w, band_h: int,
	flatness := 1.0,
) -> (coverage_scale: f64, has_dots: bool) {
	if len(path.verbs) == 0 || band_w <= 0 || band_h <= 0 {
		return 1.0, false
	}

	ctm_scale := max(gfx.matrix_max_scale(ctm), 1e-12)
	hairline := style.line_width <= 0.0
	in_device_space := hairline

	radius := 0.5 if hairline else 0.5 * style.line_width
	dev_radius := 0.5 if hairline else 0.5 * style.line_width * ctm_scale

	dm := analyze_dash_pattern(style, ctm_scale)
	coverage_scale = 1.0
	// The phase restarts at each move. A line shorter than one period
	// can lie entirely inside a dash or a gap, so averaging is invalid.
	if dm.has_dash && dm.is_subpixel && !hairline && len(path.verbs) == len(path.points) &&
	   len(path.verbs)%2 == 0 && len(path.verbs) <= MAX_DASH_SEGMENTS / len(style.dash_pattern) {
		short_lines := true
		for i := 0; i < len(path.verbs); i += 2 {
			a, b := path.points[i], path.points[i+1]
			if path.verbs[i] != .Move_To || path.verbs[i+1] != .Line_To ||
			   math.hypot(b.x-a.x, b.y-a.y) > dm.period {
				short_lines = false
				break
			}
		}
		if short_lines { dm.is_subpixel = false }
	}
	if dm.has_dash && dm.is_subpixel {
		coverage_scale = dm.fraction
	}

	tol_dev := clamp(flatness * 0.05, 0.01, 0.25)
	tol := tol_dev if in_device_space else max(tol_dev / ctm_scale, 1e-12)

	bw := f64(band_w)
	bh := f64(band_h)
	can_stamp_dots := dot_cov != nil && len(dot_cov) >= band_w * band_h && style.line_cap == .Round && (in_device_space || is_conformal_ctm(ctm))
	dot_pad := dev_radius + 1.0
	axis_aligned_user := !in_device_space && abs(ctm.b) <= 1e-12 && abs(ctm.c) <= 1e-12 && abs(ctm.a) > 1e-18 && abs(ctm.d) > 1e-18
	ux_min, ux_max, uy_min, uy_max: f64
	if axis_aligned_user {
		ux0 := (band_x0 - dot_pad - ctm.e) / ctm.a
		ux1 := (band_x0 + bw + dot_pad - ctm.e) / ctm.a
		ux_min = min(ux0, ux1)
		ux_max = max(ux0, ux1)
		uy0 := (band_y0 - dot_pad - ctm.f) / ctm.d
		uy1 := (band_y0 + bh + dot_pad - ctm.f) / ctm.d
		uy_min = min(uy0, uy1)
		uy_max = max(uy0, uy1)
	}

	xform :: #force_inline proc "contextless" (p: gfx.Vec2, m: gfx.Matrix_2D, dev: bool) -> gfx.Vec2 {
		return gfx.matrix_transform_point(m, p) if dev else p
	}

	sub_pts_alloc := context.allocator if len(path.verbs) >= 16_384 else context.temp_allocator
	sub_pts := make([dynamic]gfx.Vec2, 0, 64, sub_pts_alloc)
	defer delete(sub_pts)
	has_seg_or_close := false

	stamp_dot :: #force_inline proc(
		dot_cov: []f32,
		dot_cov_zeroed: ^bool,
		has_dots: ^bool,
		p: gfx.Vec2,
		dev_radius: f64,
		ctm: gfx.Matrix_2D,
		band_x0, band_y0: f64,
		band_w, band_h: int,
		in_device_space: bool,
	) {
		dc := p if in_device_space else gfx.matrix_transform_point(ctm, p)
		dcx := dc.x - band_x0
		dcy := dc.y - band_y0
		pad := dev_radius + 1.0
		if dcy + pad <= 0.0 || dcy - pad >= f64(band_h) || dcx + pad <= 0.0 || dcx - pad >= f64(band_w) {
			return
		}
		if !dot_cov_zeroed^ {
			mem.zero_slice(dot_cov[:band_w * band_h])
			dot_cov_zeroed^ = true
		}
		stamp_round_dot_cov(dot_cov, dcx, dcy, dev_radius, band_w, band_h)
		has_dots^ = true
	}

	flush_subpath :: proc(
		edges: ^[dynamic]Band_Edge,
		dot_cov: []f32,
		dot_cov_zeroed: ^bool,
		has_dots: ^bool,
		can_stamp_dots: bool,
		pts: ^[dynamic]gfx.Vec2,
		closed: bool,
		has_seg: bool,
		radius, dev_radius: f64,
		style: Stroke_Style,
		dm: Dash_Metrics,
		ctm: gfx.Matrix_2D,
		band_x0, band_y0, band_w, band_h: f64,
		bw_i, bh_i: int,
		in_device_space: bool,
	) -> (att_fallback: bool) {
		if len(pts) == 0 || !has_seg {
			clear(pts)
			return false
		}
		// Fast per-subpath device-space band culling before hypot/stroke/join expansion!
		// Crucial for giant multi-subpath strokes (e.g. abismo with 1M+ subpaths in one path).
		dev_margin := dev_radius * max(style.miter_limit, 1.5 if style.line_cap == .Square else 1.0) + 2.0
		sub_x0 := max(f64)
		sub_y0 := max(f64)
		sub_x1 := -max(f64)
		sub_y1 := -max(f64)
		if in_device_space {
			for p in pts^ {
				if p.x < sub_x0 { sub_x0 = p.x }
				if p.x > sub_x1 { sub_x1 = p.x }
				if p.y < sub_y0 { sub_y0 = p.y }
				if p.y > sub_y1 { sub_y1 = p.y }
			}
		} else {
			for p in pts^ {
				dx := ctm.a * p.x + ctm.c * p.y + ctm.e
				dy := ctm.b * p.x + ctm.d * p.y + ctm.f
				if dx < sub_x0 { sub_x0 = dx }
				if dx > sub_x1 { sub_x1 = dx }
				if dy < sub_y0 { sub_y0 = dy }
				if dy > sub_y1 { sub_y1 = dy }
			}
		}
		if sub_y1 + dev_margin <= band_y0 || sub_y0 - dev_margin >= band_y0 + band_h ||
		   sub_x1 + dev_margin <= band_x0 || sub_x0 - dev_margin >= band_x0 + band_w {
			clear(pts)
			return false
		}
		// Compute total polyline length to check zero-length subpath (ISO 8.5.3.2)
		total_len := 0.0
		seg_count := len(pts) if closed else (len(pts) - 1)
		for i in 0..<seg_count {
			a := pts[i]
			b := pts[(i + 1) % len(pts)]
			total_len += math.hypot(b.x - a.x, b.y - a.y)
		}
		if total_len <= 1e-12 {
			if style.line_cap == .Round {
				if can_stamp_dots {
					// Check dash phase at subpath start if dashed
					dot_on := true
					if dm.has_dash && !dm.is_subpixel && len(style.dash_pattern) > 0 && dm.period > 1e-18 {
						ph := math.mod(gfx.sanitize_f64(style.dash_phase, 0.0), dm.period)
						if ph < 0.0 { ph += dm.period }
						idx := 0
						n_raw := len(style.dash_pattern)
						eff_n := n_raw if (n_raw & 1) == 0 else n_raw * 2
						for ph > 0.0 && idx < eff_n * 2 {
							val := max(gfx.sanitize_f64(style.dash_pattern[idx % n_raw], 0.0), 0.0)
							if ph < val { break }
							ph -= val
							idx += 1
						}
						dot_on = (idx & 1) == 0
					}
					if dot_on {
						dc := pts[0] if in_device_space else gfx.matrix_transform_point(ctm, pts[0])
						dcx := dc.x - band_x0
						dcy := dc.y - band_y0
						pad := dev_radius + 1.0
						if dcy + pad > 0.0 && dcy - pad < band_h && dcx + pad > 0.0 && dcx - pad < band_w {
							if !dot_cov_zeroed^ {
								mem.zero_slice(dot_cov[:bw_i * bh_i])
								dot_cov_zeroed^ = true
							}
							stamp_round_dot_cov(dot_cov, dcx, dcy, dev_radius, bw_i, bh_i)
							has_dots^ = true
						}
					}
				} else {
					emit_round_disk(edges, pts[0], radius, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
				}
			}
			clear(pts)
			return false
		}

		if dm.has_dash && !dm.is_subpixel {
			if emit_dashed_subpath(edges, pts[:], closed, radius, dev_radius, style, dm, ctm, band_x0, band_y0, band_w, band_h, in_device_space) {
				clear(pts)
				return true
			}
		} else {
			eff_style := style
			if dev_radius < 0.25 {
				if eff_style.line_join == .Round { eff_style.line_join = .Bevel }
				if eff_style.line_cap == .Round  { eff_style.line_cap = .Butt }
			}
			stroke_polyline_segments(edges, pts[:], closed, radius, dev_radius, eff_style, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
		}
		clear(pts)
		return false
	}

	pt_idx := 0
	n_verbs := len(path.verbs)
	v_idx := 0
	for v_idx < n_verbs {
		v := path.verbs[v_idx]
		switch v {
		case .Move_To:
			if pt_idx >= len(path.points) {
				return coverage_scale, has_dots
			}
			if flush_subpath(edges, dot_cov, dot_cov_zeroed, &has_dots, can_stamp_dots, &sub_pts, false, has_seg_or_close, radius, dev_radius, style, dm, ctm, band_x0, band_y0, bw, bh, band_w, band_h, in_device_space) {
				coverage_scale = dm.fraction
			}
			p := xform(path.points[pt_idx], ctm, in_device_space)
			pt_idx += 1
			has_seg_or_close = false

			// Fast zero-alloc path for helipuerto (22M dots): `Move_To + Line_To(same)` or `Move_To + Close`
			if can_stamp_dots && !dm.has_dash && v_idx + 1 < n_verbs {
				nv := path.verbs[v_idx + 1]
				after_ok := (v_idx + 2 >= n_verbs) || (path.verbs[v_idx + 2] == .Move_To)
				if nv == .Close && after_ok {
					if !axis_aligned_user || (p.y >= uy_min && p.y <= uy_max && p.x >= ux_min && p.x <= ux_max) {
						stamp_dot(dot_cov, dot_cov_zeroed, &has_dots, p, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
					}
					v_idx += 2
					continue
				}
				if nv == .Line_To && pt_idx < len(path.points) && after_ok {
					raw1 := path.points[pt_idx]
					is_zero_dot := false
					if in_device_space {
						p1 := gfx.matrix_transform_point(ctm, raw1)
						is_zero_dot = (p1.x == p.x && p1.y == p.y) || (abs(p1.x - p.x) <= 1e-12 && abs(p1.y - p.y) <= 1e-12 && math.hypot(p1.x - p.x, p1.y - p.y) <= 1e-12)
					} else {
						is_zero_dot = (raw1.x == p.x && raw1.y == p.y) || (abs(raw1.x - p.x) <= 1e-12 && abs(raw1.y - p.y) <= 1e-12 && math.hypot(raw1.x - p.x, raw1.y - p.y) <= 1e-12)
					}
					if is_zero_dot {
						if !axis_aligned_user || (p.y >= uy_min && p.y <= uy_max && p.x >= ux_min && p.x <= ux_max) {
							stamp_dot(dot_cov, dot_cov_zeroed, &has_dots, p, dev_radius, ctm, band_x0, band_y0, band_w, band_h, in_device_space)
						}
						pt_idx += 1
						v_idx += 2
						continue
					}
				}
			}

			append(&sub_pts, p)

		case .Line_To:
			if pt_idx >= len(path.points) {
				return coverage_scale, has_dots
			}
			p := xform(path.points[pt_idx], ctm, in_device_space)
			pt_idx += 1
			if len(sub_pts) == 0 {
				append(&sub_pts, p)
			} else {
				append(&sub_pts, p)
				has_seg_or_close = true
			}

		case .Quad_To:
			if pt_idx + 1 >= len(path.points) {
				return coverage_scale, has_dots
			}
			c1 := xform(path.points[pt_idx], ctm, in_device_space)
			p  := xform(path.points[pt_idx + 1], ctm, in_device_space)
			pt_idx += 2
			if len(sub_pts) == 0 {
				append(&sub_pts, p)
			} else {
				flatten_polyline_user_quad(&sub_pts, sub_pts[len(sub_pts) - 1], c1, p, tol)
				has_seg_or_close = true
			}

		case .Cubic_To:
			if pt_idx + 2 >= len(path.points) {
				return coverage_scale, has_dots
			}
			c1 := xform(path.points[pt_idx], ctm, in_device_space)
			c2 := xform(path.points[pt_idx + 1], ctm, in_device_space)
			p  := xform(path.points[pt_idx + 2], ctm, in_device_space)
			pt_idx += 3
			if len(sub_pts) == 0 {
				append(&sub_pts, p)
			} else {
				flatten_polyline_user_cubic(&sub_pts, sub_pts[len(sub_pts) - 1], c1, c2, p, tol)
				has_seg_or_close = true
			}

		case .Close:
			if len(sub_pts) > 0 {
				has_seg_or_close = true
				if flush_subpath(edges, dot_cov, dot_cov_zeroed, &has_dots, can_stamp_dots, &sub_pts, true, has_seg_or_close, radius, dev_radius, style, dm, ctm, band_x0, band_y0, bw, bh, band_w, band_h, in_device_space) {
					coverage_scale = dm.fraction
				}
				has_seg_or_close = false
			}
		}
		v_idx += 1
	}

	if flush_subpath(edges, dot_cov, dot_cov_zeroed, &has_dots, can_stamp_dots, &sub_pts, false, has_seg_or_close, radius, dev_radius, style, dm, ctm, band_x0, band_y0, bw, bh, band_w, band_h, in_device_space) {
		coverage_scale = dm.fraction
	}
	return coverage_scale, has_dots
}
