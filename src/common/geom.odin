package haydee_common

import "core:math"

// 2D point or vector in double-precision coordinates (ADR-005).
Vec2 :: [2]f64

// Axis-aligned bounding rectangle in double-precision coordinates.
// An empty rectangle has x0 >= x1 or y0 >= y1 (or contains NaN).
Rect :: struct {
	x0, y0, x1, y1: f64,
}

RECT_EMPTY :: Rect{math.INF_F64, math.INF_F64, -math.INF_F64, -math.INF_F64}

// 2D affine matrix following ISO 32000-1 §8.3.2 row-vector convention [a b c d e f]:
//   x' = a*x + c*y + e
//   y' = b*x + d*y + f
Matrix :: struct {
	a, b, c, d, e, f: f64,
}

MATRIX_IDENTITY :: Matrix{1, 0, 0, 1, 0, 0}

@(require_results)
rect_from_xywh :: #force_inline proc "contextless" (x, y, w, h: f64) -> Rect {
	return rect_normalize(Rect{x, y, x + w, y + h})
}

@(require_results)
rect_from_points :: #force_inline proc "contextless" (p0, p1: Vec2) -> Rect {
	return rect_normalize(Rect{p0.x, p0.y, p1.x, p1.y})
}

@(require_results)
rect_normalize :: #force_inline proc "contextless" (r: Rect) -> Rect {
	if math.is_nan(r.x0) || math.is_nan(r.y0) || math.is_nan(r.x1) || math.is_nan(r.y1) ||
	   (math.is_inf(r.x0) && r.x0 > 0) || (math.is_inf(r.y0) && r.y0 > 0) ||
	   (math.is_inf(r.x1) && r.x1 < 0) || (math.is_inf(r.y1) && r.y1 < 0) {
		return RECT_EMPTY
	}
	return Rect{
		x0 = min(r.x0, r.x1),
		y0 = min(r.y0, r.y1),
		x1 = max(r.x0, r.x1),
		y1 = max(r.y0, r.y1),
	}
}

@(require_results)
rect_is_empty :: #force_inline proc "contextless" (r: Rect) -> bool {
	return !(r.x1 > r.x0 && r.y1 > r.y0)
}

@(require_results)
rect_is_finite :: #force_inline proc "contextless" (r: Rect) -> bool {
	return !math.is_nan(r.x0) && !math.is_inf(r.x0) &&
	       !math.is_nan(r.y0) && !math.is_inf(r.y0) &&
	       !math.is_nan(r.x1) && !math.is_inf(r.x1) &&
	       !math.is_nan(r.y1) && !math.is_inf(r.y1)
}

@(require_results)
rect_width :: #force_inline proc "contextless" (r: Rect) -> f64 {
	if rect_is_empty(r) {
		return 0
	}
	return r.x1 - r.x0
}

@(require_results)
rect_height :: #force_inline proc "contextless" (r: Rect) -> f64 {
	if rect_is_empty(r) {
		return 0
	}
	return r.y1 - r.y0
}

@(require_results)
rect_area :: #force_inline proc "contextless" (r: Rect) -> f64 {
	if rect_is_empty(r) {
		return 0
	}
	return (r.x1 - r.x0) * (r.y1 - r.y0)
}

@(require_results)
rect_union :: #force_inline proc "contextless" (a, b: Rect) -> Rect {
	if rect_is_empty(a) {
		return RECT_EMPTY if rect_is_empty(b) else b
	}
	if rect_is_empty(b) {
		return a
	}
	return Rect{
		x0 = min(a.x0, b.x0),
		y0 = min(a.y0, b.y0),
		x1 = max(a.x1, b.x1),
		y1 = max(a.y1, b.y1),
	}
}

@(require_results)
rect_intersect :: #force_inline proc "contextless" (a, b: Rect) -> Rect {
	if rect_is_empty(a) || rect_is_empty(b) {
		return RECT_EMPTY
	}
	res := Rect{
		x0 = max(a.x0, b.x0),
		y0 = max(a.y0, b.y0),
		x1 = min(a.x1, b.x1),
		y1 = min(a.y1, b.y1),
	}
	if rect_is_empty(res) {
		return RECT_EMPTY
	}
	return res
}

// Positive-area overlap test between two rectangles.
@(require_results)
rect_intersects :: #force_inline proc "contextless" (a, b: Rect) -> bool {
	if rect_is_empty(a) || rect_is_empty(b) {
		return false
	}
	return a.x0 < b.x1 && a.x1 > b.x0 && a.y0 < b.y1 && a.y1 > b.y0
}

// Inclusive overlap test (also returns true for zero-width/zero-height or boundary-touching normalized boxes).
@(require_results)
rect_overlaps_inclusive :: #force_inline proc "contextless" (a, b: Rect) -> bool {
	if math.is_nan(a.x0) || math.is_nan(a.y0) || math.is_nan(a.x1) || math.is_nan(a.y1) {
		return false
	}
	if math.is_nan(b.x0) || math.is_nan(b.y0) || math.is_nan(b.x1) || math.is_nan(b.y1) {
		return false
	}
	if a.x0 > a.x1 || a.y0 > a.y1 || b.x0 > b.x1 || b.y0 > b.y1 {
		return false
	}
	return a.x0 <= b.x1 && a.x1 >= b.x0 && a.y0 <= b.y1 && a.y1 >= b.y0
}

@(require_results)
rect_contains_point :: #force_inline proc "contextless" (r: Rect, p: Vec2) -> bool {
	if rect_is_empty(r) || math.is_nan(p.x) || math.is_nan(p.y) {
		return false
	}
	return p.x >= r.x0 && p.x <= r.x1 && p.y >= r.y0 && p.y <= r.y1
}

@(require_results)
rect_contains_rect :: #force_inline proc "contextless" (outer, inner: Rect) -> bool {
	if rect_is_empty(outer) || rect_is_empty(inner) {
		return false
	}
	return inner.x0 >= outer.x0 && inner.x1 <= outer.x1 && inner.y0 >= outer.y0 && inner.y1 <= outer.y1
}

@(require_results)
rect_expand :: #force_inline proc "contextless" (r: Rect, dx, dy: f64) -> Rect {
	if rect_is_empty(r) || math.is_nan(dx) || math.is_nan(dy) {
		return RECT_EMPTY
	}
	res := Rect{r.x0 - dx, r.y0 - dy, r.x1 + dx, r.y1 + dy}
	if rect_is_empty(res) {
		return RECT_EMPTY
	}
	return res
}

@(require_results)
rect_translate :: #force_inline proc "contextless" (r: Rect, dx, dy: f64) -> Rect {
	if rect_is_empty(r) || math.is_nan(dx) || math.is_nan(dy) {
		return RECT_EMPTY
	}
	return Rect{r.x0 + dx, r.y0 + dy, r.x1 + dx, r.y1 + dy}
}

// Transforms the four corners of `r` by `m` and returns the enclosing axis-aligned rectangle.
// Zero-area finite rects (horizontal/vertical lines or points) remain valid when `allow_degenerate` is true
// (needed before adding stroke margin); otherwise empty rects collapse to `RECT_EMPTY`.
@(require_results)
rect_transform_bounds :: proc "contextless" (m: Matrix, r: Rect, allow_degenerate := false) -> Rect {
	if !mat_is_finite(m) || math.is_nan(r.x0) || math.is_nan(r.y0) || math.is_nan(r.x1) || math.is_nan(r.y1) {
		return RECT_EMPTY
	}
	empty := (r.x1 < r.x0 || r.y1 < r.y0) if allow_degenerate else rect_is_empty(r)
	if empty {
		return RECT_EMPTY
	}
	p0 := mat_transform_point(m, Vec2{r.x0, r.y0})
	p1 := mat_transform_point(m, Vec2{r.x1, r.y0})
	p2 := mat_transform_point(m, Vec2{r.x1, r.y1})
	p3 := mat_transform_point(m, Vec2{r.x0, r.y1})
	res := Rect{
		x0 = min(min(p0.x, p1.x), min(p2.x, p3.x)),
		y0 = min(min(p0.y, p1.y), min(p2.y, p3.y)),
		x1 = max(max(p0.x, p1.x), max(p2.x, p3.x)),
		y1 = max(max(p0.y, p1.y), max(p2.y, p3.y)),
	}
	if math.is_nan(res.x0) || math.is_nan(res.y0) || math.is_nan(res.x1) || math.is_nan(res.y1) {
		return RECT_EMPTY
	}
	return res
}

@(require_results)
rect_transform :: proc "contextless" (m: Matrix, r: Rect) -> Rect {
	return rect_transform_bounds(m, r, allow_degenerate = false)
}

@(require_results)
mat_identity :: #force_inline proc "contextless" () -> Matrix {
	return MATRIX_IDENTITY
}

@(require_results)
mat_translate :: #force_inline proc "contextless" (tx, ty: f64) -> Matrix {
	return Matrix{1, 0, 0, 1, tx, ty}
}

@(require_results)
mat_scale :: #force_inline proc "contextless" (sx, sy: f64) -> Matrix {
	return Matrix{sx, 0, 0, sy, 0, 0}
}

@(require_results)
mat_rotate :: #force_inline proc "contextless" (radians: f64) -> Matrix {
	c := math.cos(radians)
	s := math.sin(radians)
	return Matrix{c, s, -s, c, 0, 0}
}

@(require_results)
mat_skew :: #force_inline proc "contextless" (alpha, beta: f64) -> Matrix {
	return Matrix{1, math.tan(alpha), math.tan(beta), 1, 0, 0}
}

// Row-vector matrix concatenation: transforms by `lhs` first, then `rhs`.
// Matches PDF `cm` concatenation `M_new = M_cm * CTM` via `mat_mul(m_cm, ctm)`.
@(require_results)
mat_mul :: #force_inline proc "contextless" (lhs, rhs: Matrix) -> Matrix {
	return Matrix{
		a = lhs.a * rhs.a + lhs.b * rhs.c,
		b = lhs.a * rhs.b + lhs.b * rhs.d,
		c = lhs.c * rhs.a + lhs.d * rhs.c,
		d = lhs.c * rhs.b + lhs.d * rhs.d,
		e = lhs.e * rhs.a + lhs.f * rhs.c + rhs.e,
		f = lhs.e * rhs.b + lhs.f * rhs.d + rhs.f,
	}
}

@(require_results)
mat_transform_point :: #force_inline proc "contextless" (m: Matrix, p: Vec2) -> Vec2 {
	return Vec2{
		m.a * p.x + m.c * p.y + m.e,
		m.b * p.x + m.d * p.y + m.f,
	}
}

@(require_results)
mat_transform_vector :: #force_inline proc "contextless" (m: Matrix, v: Vec2) -> Vec2 {
	return Vec2{
		m.a * v.x + m.c * v.y,
		m.b * v.x + m.d * v.y,
	}
}

@(require_results)
mat_det :: #force_inline proc "contextless" (m: Matrix) -> f64 {
	return m.a * m.d - m.b * m.c
}

@(require_results)
mat_is_finite :: #force_inline proc "contextless" (m: Matrix) -> bool {
	return !math.is_nan(m.a) && !math.is_inf(m.a) &&
	       !math.is_nan(m.b) && !math.is_inf(m.b) &&
	       !math.is_nan(m.c) && !math.is_inf(m.c) &&
	       !math.is_nan(m.d) && !math.is_inf(m.d) &&
	       !math.is_nan(m.e) && !math.is_inf(m.e) &&
	       !math.is_nan(m.f) && !math.is_inf(m.f)
}

// Inverts an affine matrix. Returns (inv, false) if singular, non-finite, or numerically degenerate.
@(require_results)
mat_invert :: proc "contextless" (m: Matrix) -> (inv: Matrix, ok: bool) {
	if !mat_is_finite(m) {
		return {}, false
	}
	det := mat_det(m)
	scale_sq := max(m.a*m.a + m.b*m.b, m.c*m.c + m.d*m.d)
	// Reject zero, subnormal, non-finite, or catastrophically ill-conditioned determinants.
	if math.is_nan(det) || math.is_inf(det) || abs(det) <= 1e-300 {
		return {}, false
	}
	if scale_sq > 0 && abs(det) <= scale_sq * 1e-15 {
		return {}, false
	}
	inv_det := 1.0 / det
	res := Matrix{
		a =  m.d * inv_det,
		b = -m.b * inv_det,
		c = -m.c * inv_det,
		d =  m.a * inv_det,
		e = (m.c * m.f - m.d * m.e) * inv_det,
		f = (m.b * m.e - m.a * m.f) * inv_det,
	}
	if !mat_is_finite(res) {
		return {}, false
	}
	return res, true
}

// Returns the maximum Euclidean axis scale factor of the linear part (useful for dash/pattern thresholds).
@(require_results)
mat_max_scale :: #force_inline proc "contextless" (m: Matrix) -> f64 {
	sx := math.hypot(m.a, m.b)
	sy := math.hypot(m.c, m.d)
	return max(sx, sy)
}

// Shifts the matrix translation into band/tile-local coordinates by subtracting (ox, oy) (ADR-005).
@(require_results)
mat_relative_to_origin :: #force_inline proc "contextless" (m: Matrix, ox, oy: f64) -> Matrix {
	return Matrix{
		a = m.a,
		b = m.b,
		c = m.c,
		d = m.d,
		e = m.e - ox,
		f = m.f - oy,
	}
}
