package haydee_gfx

import "core:math"

// Vec2 represents a 2D point or vector in double precision (f64).
Vec2 :: struct {
	x: f64,
	y: f64,
}

// Rect_F64 represents an axis-aligned rectangle [x0, x1) x [y0, y1) in f64.
Rect_F64 :: struct {
	x0: f64,
	y0: f64,
	x1: f64,
	y1: f64,
}

// Matrix_2D represents a PDF 3x3 affine transformation matrix [a b 0; c d 0; e f 1].
// Point transformation: x' = a*x + c*y + e, y' = b*x + d*y + f.
Matrix_2D :: struct {
	a: f64,
	b: f64,
	c: f64,
	d: f64,
	e: f64,
	f: f64,
}

MATRIX_IDENTITY :: Matrix_2D{1, 0, 0, 1, 0, 0}
RECT_EMPTY    :: Rect_F64{math.INF_F64, math.INF_F64, -math.INF_F64, -math.INF_F64}
RECT_INFINITE :: Rect_F64{-math.INF_F64, -math.INF_F64, math.INF_F64, math.INF_F64}

is_finite_f64 :: #force_inline proc "contextless" (v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}

sanitize_f64 :: #force_inline proc "contextless" (v: f64, fallback := 0.0) -> f64 {
	if is_finite_f64(v) {
		return v
	}
	return fallback
}

clamp01 :: #force_inline proc "contextless" (v: f64) -> f64 {
	if math.is_nan(v) || v <= 0.0 {
		return 0.0
	}
	if v >= 1.0 {
		return 1.0
	}
	return v
}

matrix_identity :: #force_inline proc "contextless" () -> Matrix_2D {
	return MATRIX_IDENTITY
}

matrix_is_finite :: #force_inline proc "contextless" (m: Matrix_2D) -> bool {
	return is_finite_f64(m.a) && is_finite_f64(m.b) &&
	       is_finite_f64(m.c) && is_finite_f64(m.d) &&
	       is_finite_f64(m.e) && is_finite_f64(m.f)
}

// matrix_multiply computes m1 * m2 in PDF row-vector convention:
// applying m1 first, then m2: p' = (p * m1) * m2.
matrix_multiply :: proc "contextless" (m1, m2: Matrix_2D) -> Matrix_2D {
	return Matrix_2D{
		a = m1.a * m2.a + m1.b * m2.c,
		b = m1.a * m2.b + m1.b * m2.d,
		c = m1.c * m2.a + m1.d * m2.c,
		d = m1.c * m2.b + m1.d * m2.d,
		e = m1.e * m2.a + m1.f * m2.c + m2.e,
		f = m1.e * m2.b + m1.f * m2.d + m2.f,
	}
}

// matrix_concat updates ctm <- m * ctm (ISO 32000-1 `cm` operator semantics).
matrix_concat :: proc "contextless" (ctm: ^Matrix_2D, m: Matrix_2D) -> bool {
	if !matrix_is_finite(m) {
		return false
	}
	next := matrix_multiply(m, ctm^)
	if !matrix_is_finite(next) {
		return false
	}
	ctm^ = next
	return true
}

matrix_determinant :: #force_inline proc "contextless" (m: Matrix_2D) -> f64 {
	return m.a * m.d - m.b * m.c
}

matrix_invert :: proc "contextless" (m: Matrix_2D) -> (inv: Matrix_2D, ok: bool) {
	if !matrix_is_finite(m) {
		return MATRIX_IDENTITY, false
	}
	ad := m.a * m.d
	bc := m.b * m.c
	det := ad - bc
	mag := abs(ad) + abs(bc)
	if !is_finite_f64(det) || !is_finite_f64(mag) || abs(det) <= 1e-300 || abs(det) <= 1e-12 * mag {
		return MATRIX_IDENTITY, false
	}
	inv_det := 1.0 / det
	if !is_finite_f64(inv_det) {
		return MATRIX_IDENTITY, false
	}
	inv = Matrix_2D{
		a =  m.d * inv_det,
		b = -m.b * inv_det,
		c = -m.c * inv_det,
		d =  m.a * inv_det,
	}
	inv.e = -(inv.a * m.e + inv.c * m.f)
	inv.f = -(inv.b * m.e + inv.d * m.f)
	if !matrix_is_finite(inv) {
		return MATRIX_IDENTITY, false
	}
	return inv, true
}

matrix_transform_point :: #force_inline proc "contextless" (m: Matrix_2D, p: Vec2) -> Vec2 {
	return Vec2{
		x = m.a * p.x + m.c * p.y + m.e,
		y = m.b * p.x + m.d * p.y + m.f,
	}
}

matrix_transform_vector :: #force_inline proc "contextless" (m: Matrix_2D, v: Vec2) -> Vec2 {
	return Vec2{
		x = m.a * v.x + m.c * v.y,
		y = m.b * v.x + m.d * v.y,
	}
}

// matrix_max_scale returns an upper-bound scale factor (spectral norm / Frobenius bound)
// suitable for flatness tolerances and subpixel threshold checks.
matrix_max_scale :: proc "contextless" (m: Matrix_2D) -> f64 {
	sx := math.hypot(m.a, m.b)
	sy := math.hypot(m.c, m.d)
	return max(sx, sy)
}

// matrix_rms_scale returns the RMS isotropic scale sqrt(0.5 * (a^2 + b^2 + c^2 + d^2)).
matrix_rms_scale :: proc "contextless" (m: Matrix_2D) -> f64 {
	return math.sqrt(0.5 * (m.a * m.a + m.b * m.b + m.c * m.c + m.d * m.d))
}

rect_is_empty :: #force_inline proc "contextless" (r: Rect_F64) -> bool {
	return math.is_nan(r.x0) || math.is_nan(r.y0) || math.is_nan(r.x1) || math.is_nan(r.y1) ||
	       r.x1 <= r.x0 || r.y1 <= r.y0
}

rect_normalize :: #force_inline proc "contextless" (r: Rect_F64) -> Rect_F64 {
	if math.is_nan(r.x0) || math.is_nan(r.y0) || math.is_nan(r.x1) || math.is_nan(r.y1) ||
	   (math.is_inf(r.x0, 1)) || (math.is_inf(r.y0, 1)) ||
	   (math.is_inf(r.x1, -1)) || (math.is_inf(r.y1, -1)) {
		return RECT_EMPTY
	}
	return Rect_F64{
		x0 = min(r.x0, r.x1),
		y0 = min(r.y0, r.y1),
		x1 = max(r.x0, r.x1),
		y1 = max(r.y0, r.y1),
	}
}

rect_intersect :: proc "contextless" (a, b: Rect_F64) -> Rect_F64 {
	if rect_is_empty(a) || rect_is_empty(b) {
		return RECT_EMPTY
	}
	res := Rect_F64{
		x0 = max(a.x0, b.x0),
		y0 = max(a.y0, b.y0),
		x1 = min(a.x1, b.x1),
		y1 = min(a.y1, b.y1),
	}
	if res.x1 <= res.x0 || res.y1 <= res.y0 {
		return RECT_EMPTY
	}
	return res
}

rect_union :: proc "contextless" (a, b: Rect_F64) -> Rect_F64 {
	if rect_is_empty(a) {
		return b
	}
	if rect_is_empty(b) {
		return a
	}
	return Rect_F64{
		x0 = min(a.x0, b.x0),
		y0 = min(a.y0, b.y0),
		x1 = max(a.x1, b.x1),
		y1 = max(a.y1, b.y1),
	}
}

rect_expand_point :: proc "contextless" (r: Rect_F64, p: Vec2) -> Rect_F64 {
	if !is_finite_f64(p.x) || !is_finite_f64(p.y) {
		return r
	}
	if r.x0 > r.x1 || r.y0 > r.y1 {
		return Rect_F64{p.x, p.y, p.x, p.y}
	}
	return Rect_F64{
		x0 = min(r.x0, p.x),
		y0 = min(r.y0, p.y),
		x1 = max(r.x1, p.x),
		y1 = max(r.y1, p.y),
	}
}

matrix_transform_rect :: proc "contextless" (m: Matrix_2D, r: Rect_F64) -> Rect_F64 {
	if rect_is_empty(r) {
		return RECT_EMPTY
	}
	corners := [4]Vec2{
		matrix_transform_point(m, Vec2{r.x0, r.y0}),
		matrix_transform_point(m, Vec2{r.x1, r.y0}),
		matrix_transform_point(m, Vec2{r.x0, r.y1}),
		matrix_transform_point(m, Vec2{r.x1, r.y1}),
	}
	out := Rect_F64{corners[0].x, corners[0].y, corners[0].x, corners[0].y}
	for i in 1..<4 {
		out.x0 = min(out.x0, corners[i].x)
		out.y0 = min(out.y0, corners[i].y)
		out.x1 = max(out.x1, corners[i].x)
		out.y1 = max(out.y1, corners[i].y)
	}
	return out
}
