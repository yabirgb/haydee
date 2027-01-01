package haydee_ps4

import "base:intrinsics"
import "core:math"
import "core:thread"

// Affine_Form represents a sound 2D Reduced Affine Arithmetic form:
//   x(eps1, eps2) in center + e1*eps1 + e2*eps2 + [-rem, +rem]
// for normalized tile coordinates (eps1, eps2) in [-1, 1]^2.
Affine_Form :: struct {
	center: f64,
	e1:     f64,
	e2:     f64,
	rem:    f64,
}

// RAA_Affine_Box defines the affine mapping from integer pixel coordinates (px, py)
// in [0..<width] x [0..<height] to the 2D input space (in0, in1):
//   in0(px, py) = x0 + f64(px)*dx_x + f64(py)*dy_x
//   in1(px, py) = y0 + f64(px)*dx_y + f64(py)*dy_y
RAA_Affine_Box :: struct {
	x0, y0:     f64,
	dx_x, dx_y: f64,
	dy_x, dy_y: f64,
}

RAA_Stats :: struct {
	total_pixels:     int,
	collapsed_tiles:  int,
	collapsed_pixels: int,
	leaf_tiles:       int,
	evaluated_pixels: int,
	guard_skips:      int,
	bailouts:         int,
	skipped_raa:      bool,
}

// make_raa_domain_box constructs an axis-aligned RAA_Affine_Box over `domain` ([x0, x1, y0, y1])
// for a grid of `width x height` samples.
make_raa_domain_box :: proc "contextless" (domain: []f64, width, height: int, pixel_centers := true) -> RAA_Affine_Box {
	if len(domain) < 4 || width <= 0 || height <= 0 {
		return {}
	}
	dx := (domain[1] - domain[0]) / f64(width)
	dy := (domain[3] - domain[2]) / f64(height)
	off := 0.5 if pixel_centers else 0.0
	return RAA_Affine_Box{
		x0   = domain[0] + off * dx,
		y0   = domain[2] + off * dy,
		dx_x = dx,
		dx_y = 0.0,
		dy_x = 0.0,
		dy_y = dy,
	}
}

@(private)
RAA_ROOT_TILE :: 32
@(private)
RAA_LEAF_TILE :: 4

@(private)
RAA_EPS_ADD :: 2.2204460492503131e-16 // 2^-52 (> 0.5 ulp + margin for single op)
@(private)
RAA_EPS_WIDE :: 1.7763568394002505e-15 // 2^-49 (safe bound for chained rounding steps)
@(private)
RAA_ETA :: 1e-315 // Subnormal outward safety floor

@(private)
RAA_Kind :: enum u8 {
	Real,
	Int,
	Bool,
	Dyn,
}

@(private)
RAA_Bool_State :: enum u8 {
	False = 0,
	True  = 1,
	Maybe = 2,
}

@(private)
RAA_Val :: struct {
	kind:            RAA_Kind,
	using form:      Affine_Form,
	lo:              f64,
	hi:              f64,
	min_abs:         f64,
	is_const:        bool,
	zero_sign_ambig: bool,
	i_lo:            i64,
	i_hi:            i64,
	b_state:         RAA_Bool_State,
}

@(private)
RAA_Worker_State :: struct {
	regs:               []RAA_Val,
	outs:               []RAA_Val,
	out_set:            []bool,
	int_mix_ops:        int,
	trap_maybe:         bool,
	bail_checked:       bool,
	guard_skips:        int,
	bailouts:           int,
	tile_w:             int,
	tile_h:             int,
	true_cnt:           int,
	false_cnt:          int,
	maybe_cnt:          int,
	first_maybe_idx:        int,
	last_bail_idx:          int,
	has_4x4_sat_trig:       bool,
	bail_cannot_reach_thresh: bool,
	leaf_in:                []f64,
	leaf_out:           []f64,
	leaf_errs:          []Eval_Error,
}

@(private)
RAA_If_Skip_Info :: struct {
	skip_target: u32,
	guard_start: u32,
	guard_end:   u32,
	has_select:  bool,
	sel_start:   u32,
	sel_idx:     u32,
	sel_dst_reg: u32,
	sel_const:   f64,
	reads_mask:  u64,
}

@(private)
RAA_Plan :: struct {
	active:       bool,
	if_info:      []RAA_If_Skip_Info,
	has_bail:     bool,
	iter_reg:     u32,
	tail_if_idx:  u32,
	tail_else_id: u32,
	tail_thresh:  i64,
	rem_inc:      []u32,
}

@(private)
raa_bump_up :: #force_inline proc "contextless" (x: f64) -> f64 {
	if !ps_is_finite(x) {
		return x
	}
	return x + (math.abs(x) * RAA_EPS_ADD + RAA_ETA)
}

@(private)
raa_bump_down :: #force_inline proc "contextless" (x: f64) -> f64 {
	if !ps_is_finite(x) {
		return x
	}
	return x - (math.abs(x) * RAA_EPS_ADD + RAA_ETA)
}

@(private)
raa_err_ulp :: #force_inline proc "contextless" (x: f64) -> f64 {
	return math.abs(x) * RAA_EPS_ADD + RAA_ETA
}

@(private)
raa_const_real :: #force_inline proc "contextless" (v: f64, zero_ambig := false) -> (RAA_Val, bool) {
	if !ps_is_finite(v) {
		return {}, false
	}
	return RAA_Val{
		kind            = .Real,
		form            = Affine_Form{center = v},
		lo              = v,
		hi              = v,
		min_abs         = math.abs(v),
		is_const        = true,
		zero_sign_ambig = zero_ambig,
	}, true
}

@(private)
raa_const_int :: #force_inline proc "contextless" (v: i32) -> RAA_Val {
	vf := f64(v)
	return RAA_Val{
		kind     = .Int,
		form     = Affine_Form{center = vf},
		lo       = vf,
		hi       = vf,
		min_abs  = math.abs(vf),
		is_const = true,
		i_lo     = i64(v),
		i_hi     = i64(v),
	}
}

@(private)
raa_const_bool :: #force_inline proc "contextless" (b: bool) -> RAA_Val {
	return RAA_Val{
		kind     = .Bool,
		is_const = true,
		b_state  = .True if b else .False,
	}
}

@(private)
raa_sync_bounds :: #force_inline proc "contextless" (v: ^RAA_Val, op_lo, op_hi: f64) -> bool {
	if v.is_const {
		if !ps_is_finite(v.center) {
			return false
		}
		v.lo = v.center
		v.hi = v.center
		v.min_abs = math.abs(v.center)
		return true
	}
	if !ps_is_finite(v.center) || !ps_is_finite(v.e1) || !ps_is_finite(v.e2) || !ps_is_finite(v.rem) {
		return false
	}
	if v.rem < 0.0 {
		v.rem = 0.0
	}
	rad := (math.abs(v.e1) + math.abs(v.e2) + v.rem) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	a_lo := v.center - rad
	a_lo -= math.abs(a_lo) * RAA_EPS_WIDE + RAA_ETA
	a_hi := v.center + rad
	a_hi += math.abs(a_hi) * RAA_EPS_WIDE + RAA_ETA
	if !ps_is_finite(a_lo) || !ps_is_finite(a_hi) {
		return false
	}
	lo := a_lo
	hi := a_hi
	if ps_is_finite(op_lo) && op_lo > lo {
		lo = op_lo
	}
	if ps_is_finite(op_hi) && op_hi < hi {
		hi = op_hi
	}
	if lo > hi {
		lo = min(a_lo, op_lo) if ps_is_finite(op_lo) else a_lo
		hi = max(a_hi, op_hi) if ps_is_finite(op_hi) else a_hi
		if !ps_is_finite(lo) || !ps_is_finite(hi) {
			return false
		}
	}
	v.lo = lo
	v.hi = hi
	if lo > 0.0 || hi < 0.0 {
		v.min_abs = min(math.abs(lo), math.abs(hi))
	} else {
		v.min_abs = 0.0
	}
	return true
}

@(private)
raa_val_rad :: #force_inline proc "contextless" (v: RAA_Val) -> f64 {
	if v.is_const {
		return 0.0
	}
	aff_rad := (math.abs(v.e1) + math.abs(v.e2) + v.rem) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	int_rad := max(math.abs(v.lo - v.center), math.abs(v.hi - v.center)) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	return min(aff_rad, int_rad)
}

@(private)
raa_neg_f64 :: #force_inline proc "contextless" (a: RAA_Val) -> (RAA_Val, bool) {
	if a.is_const {
		return raa_const_real(-a.center, a.zero_sign_ambig)
	}
	res := RAA_Val{
		kind            = .Real,
		form            = Affine_Form{center = -a.center, e1 = -a.e1, e2 = -a.e2, rem = a.rem},
		lo              = -a.hi,
		hi              = -a.lo,
		min_abs         = a.min_abs,
		zero_sign_ambig = a.zero_sign_ambig,
	}
	if !ps_is_finite(res.lo) || !ps_is_finite(res.hi) || !ps_is_finite(res.center) {
		return {}, false
	}
	return res, true
}

@(private)
raa_add_f64 :: #force_inline proc "contextless" (a, b: RAA_Val) -> (RAA_Val, bool) {
	if a.is_const && b.is_const {
		sum := a.center + b.center
		ambig := (sum == 0.0) && (a.zero_sign_ambig || b.zero_sign_ambig)
		return raa_const_real(sum, ambig)
	}
	c := a.center + b.center
	e1 := a.e1 + b.e1
	e2 := a.e2 + b.e2
	err := raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
	rem := (a.rem + b.rem + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	op_lo := raa_bump_down(a.lo + b.lo)
	op_hi := raa_bump_up(a.hi + b.hi)
	if !ps_is_finite(op_lo) || !ps_is_finite(op_hi) {
		return {}, false
	}
	res := RAA_Val{
		kind            = .Real,
		form            = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
		zero_sign_ambig = a.zero_sign_ambig || b.zero_sign_ambig || (op_lo <= 0.0 && op_hi >= 0.0),
	}
	if !raa_sync_bounds(&res, op_lo, op_hi) {
		return {}, false
	}
	return res, true
}

@(private)
raa_sub_f64 :: #force_inline proc "contextless" (a, b: RAA_Val, same_reg := false) -> (RAA_Val, bool) {
	if same_reg {
		// x - x == +0.0 for all finite x under IEEE-754 round-to-nearest-even.
		return raa_const_real(0.0, false)
	}
	nb, ok_nb := raa_neg_f64(b)
	if !ok_nb {
		return {}, false
	}
	return raa_add_f64(a, nb)
}

@(private)
raa_mul_f64 :: #force_inline proc "contextless" (a, b: RAA_Val, same_reg := false) -> (RAA_Val, bool) {
	if a.is_const && b.is_const {
		p := a.center * b.center
		ambig := (p == 0.0) && (a.zero_sign_ambig || b.zero_sign_ambig)
		return raa_const_real(p, ambig)
	}
	if a.is_const || b.is_const {
		ca := a if b.is_const else b
		k := b.center if b.is_const else a.center
		if k == 0.0 {
			ambig := ca.zero_sign_ambig || (ca.lo <= 0.0 && ca.hi >= 0.0) || math.sign_bit(k)
			return raa_const_real(0.0, ambig)
		}
		c := ca.center * k
		e1 := ca.e1 * k
		e2 := ca.e2 * k
		err := raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
		rem := (ca.rem * math.abs(k) + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
		p1 := ca.lo * k
		p2 := ca.hi * k
		op_lo := raa_bump_down(min(p1, p2))
		op_hi := raa_bump_up(max(p1, p2))
		if !ps_is_finite(op_lo) || !ps_is_finite(op_hi) {
			return {}, false
		}
		res := RAA_Val{
			kind            = .Real,
			form            = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
			zero_sign_ambig = ca.zero_sign_ambig || (op_lo <= 0.0 && op_hi >= 0.0),
		}
		if !raa_sync_bounds(&res, op_lo, op_hi) {
			return {}, false
		}
		return res, true
	}

	if same_reg {
		ua := raa_val_rad(a)
		half_q := 0.5 * ua * ua * (1.0 + RAA_EPS_WIDE) + RAA_ETA
		c := a.center * a.center + half_q
		e1 := 2.0 * a.center * a.e1
		e2 := 2.0 * a.center * a.e2
		err := raa_err_ulp(a.center * a.center) + raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
		rem := (2.0 * math.abs(a.center) * a.rem + half_q + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
		op_lo := max(0.0, raa_bump_down(a.min_abs * a.min_abs))
		max_abs := max(math.abs(a.lo), math.abs(a.hi))
		op_hi := raa_bump_up(max_abs * max_abs)
		if !ps_is_finite(op_hi) {
			return {}, false
		}
		res := RAA_Val{
			kind = .Real,
			form = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
			// Note: (-x)*(-x) == +0.0 even when x == -0.0; only 0.0*x ambiguity matters if already present? Wait: (-0.0)*(-0.0) is +0.0!
			zero_sign_ambig = false,
		}
		if !raa_sync_bounds(&res, op_lo, op_hi) {
			return {}, false
		}
		return res, true
	}

	ua := raa_val_rad(a)
	ub := raa_val_rad(b)
	c := a.center * b.center
	t1a := a.center * b.e1
	t1b := b.center * a.e1
	e1 := t1a + t1b
	t2a := a.center * b.e2
	t2b := b.center * a.e2
	e2 := t2a + t2b
	err := raa_err_ulp(c) + raa_err_ulp(t1a) + raa_err_ulp(t1b) + raa_err_ulp(e1) +
		raa_err_ulp(t2a) + raa_err_ulp(t2b) + raa_err_ulp(e2)
	rem := (math.abs(a.center)*b.rem + math.abs(b.center)*a.rem + ua*ub + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	p1 := a.lo * b.lo
	p2 := a.lo * b.hi
	p3 := a.hi * b.lo
	p4 := a.hi * b.hi
	op_lo := raa_bump_down(min(min(p1, p2), min(p3, p4)))
	op_hi := raa_bump_up(max(max(p1, p2), max(p3, p4)))
	if !ps_is_finite(op_lo) || !ps_is_finite(op_hi) {
		return {}, false
	}
	res := RAA_Val{
		kind            = .Real,
		form            = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
		zero_sign_ambig = a.zero_sign_ambig || b.zero_sign_ambig || (op_lo <= 0.0 && op_hi >= 0.0),
	}
	if !raa_sync_bounds(&res, op_lo, op_hi) {
		return {}, false
	}
	return res, true
}

@(private)
raa_inv_f64 :: #force_inline proc "contextless" (b: RAA_Val) -> (RAA_Val, bool) {
	// Zero divisor straddling -> trap_maybe
	if b.lo <= 0.0 && b.hi >= 0.0 && b.min_abs == 0.0 {
		return {}, false
	}
	if b.is_const {
		inv := 1.0 / b.center
		return raa_const_real(inv, b.zero_sign_ambig)
	}
	if b.lo <= 0.0 && b.hi >= 0.0 {
		// Opposite-sign merge (min_abs > 0) still cannot be bounded by a single continuous reciprocal affine form.
		inv_lo := -1.0 / b.min_abs
		inv_hi := 1.0 / b.min_abs
		if !ps_is_finite(inv_lo) || !ps_is_finite(inv_hi) {
			return {}, false
		}
		res := RAA_Val{
			kind = .Real,
			form = Affine_Form{center = 0.0, rem = raa_bump_up(inv_hi)},
		}
		if !raa_sync_bounds(&res, raa_bump_down(inv_lo), raa_bump_up(inv_hi)) {
			return {}, false
		}
		return res, true
	}

	// Strictly same sign on [l, u]: Chebyshev linear enclosure of f(x) = 1/x
	l := b.lo
	u := b.hi
	sign := 1.0 if l > 0.0 else -1.0
	al := math.abs(l) if sign > 0.0 else math.abs(u)
	au := math.abs(u) if sign > 0.0 else math.abs(l)
	// f(x) = 1/x on [al, au] (with al <= au): chord slope = -1 / (al * au)
	alpha := -1.0 / (al * au)
	// Tangent point where -1/x^2 = alpha => x* = sqrt(al * au)
	xs := math.sqrt(al * au)
	// Tangent value vs chord value at x*: gap = (2/sqrt(al*au)) - (1/al + 1/au) ... wait:
	// On positive [al, au]: 1/x <= 1/al + alpha*(x - al) = (al + au - x)/(al*au) (convex!).
	// Max gap at x*: (al + au - 2*sqrt(al*au)) / (al * au) = ((sqrt(au)-sqrt(al))^2)/(al*au).
	sa := math.sqrt(al)
	sb := math.sqrt(au)
	gap := ((sb - sa) * (sb - sa)) / (al * au)
	half_gap := 0.5 * gap * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	// Midpoint affine shift for f(x) ~ (1/al + alpha*(x - al)) - 0.5*gap = (al+au)/(al*au) - 0.5*gap + alpha*x
	zeta := sign * ((al + au) / (al * au) - 0.5 * gap)
	_ = xs

	// Wait: for negative [l, u] = [-au, -al], f(x) = 1/x = - (1/|x|).
	// On positive [al, au], 1/x in [L_pos(x) - half_gap, L_pos(x) + half_gap] where L_pos(x) = (al+au)/(al*au) - 0.5*gap + alpha*x.
	// Substituting x_pos = sign * x: f(x) = sign * L_pos(sign * x) = zeta + alpha * x!
	c := zeta + alpha * b.center
	e1 := alpha * b.e1
	e2 := alpha * b.e2
	err := raa_err_ulp(zeta) + raa_err_ulp(alpha * b.center) + raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
	rem := (math.abs(alpha)*b.rem + half_gap + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	inv1 := 1.0 / l
	inv2 := 1.0 / u
	op_lo := raa_bump_down(min(inv1, inv2))
	op_hi := raa_bump_up(max(inv1, inv2))
	if !ps_is_finite(op_lo) || !ps_is_finite(op_hi) {
		return {}, false
	}
	res := RAA_Val{
		kind = .Real,
		form = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
	}
	if !raa_sync_bounds(&res, op_lo, op_hi) {
		return {}, false
	}
	return res, true
}

@(private)
raa_div_f64 :: #force_inline proc "contextless" (a, b: RAA_Val, check_trap: bool) -> (RAA_Val, bool) {
	if a.is_const && b.is_const {
		if b.center == 0.0 {
			return {}, false
		}
		q := a.center / b.center
		ambig := (q == 0.0) && (a.zero_sign_ambig || b.zero_sign_ambig)
		return raa_const_real(q, ambig)
	}
	_ = check_trap
	inv_b, ok_inv := raa_inv_f64(b)
	if !ok_inv {
		return {}, false
	}
	return raa_mul_f64(a, inv_b)
}

@(private)
raa_abs_f64 :: #force_inline proc "contextless" (a: RAA_Val) -> (RAA_Val, bool) {
	if a.is_const {
		return raa_const_real(math.abs(a.center), false)
	}
	if a.lo >= 0.0 {
		res := a
		res.zero_sign_ambig = false
		return res, true
	}
	if a.hi <= 0.0 {
		res, ok := raa_neg_f64(a)
		res.zero_sign_ambig = false
		return res, ok
	}
	op_lo := a.min_abs
	op_hi := raa_bump_up(max(math.abs(a.lo), math.abs(a.hi)))
	mid := 0.5 * (op_lo + op_hi)
	half := 0.5 * (op_hi - op_lo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	res := RAA_Val{
		kind = .Real,
		form = Affine_Form{center = mid, rem = half},
	}
	if !raa_sync_bounds(&res, op_lo, op_hi) {
		return {}, false
	}
	return res, true
}

@(private)
raa_sqrt_f64 :: #force_inline proc "contextless" (a: RAA_Val) -> (RAA_Val, bool) {
	if a.lo < 0.0 {
		return {}, false
	}
	if a.is_const {
		s, err := ps_sqrt_f64(a.center)
		if err != .None {
			return {}, false
		}
		return raa_const_real(s, a.zero_sign_ambig && a.center == 0.0)
	}
	l := max(0.0, a.lo)
	u := max(l, a.hi)
	sl := math.sqrt(l)
	su := math.sqrt(u)
	op_lo := max(0.0, raa_bump_down(sl))
	op_hi := raa_bump_up(su)
	if !ps_is_finite(op_hi) {
		return {}, false
	}
	if su == sl {
		res := RAA_Val{
			kind = .Real,
			form = Affine_Form{center = 0.5 * (op_lo + op_hi), rem = 0.5 * (op_hi - op_lo) + RAA_ETA},
			zero_sign_ambig = a.zero_sign_ambig && (op_lo == 0.0),
		}
		if !raa_sync_bounds(&res, op_lo, op_hi) {
			return {}, false
		}
		return res, true
	}

	alpha := 1.0 / (sl + su)
	delta := (su - sl) * (su - sl) / (4.0 * (sl + su))
	half_gap := 0.5 * delta * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	zeta := sl - alpha * l + half_gap
	c := zeta + alpha * a.center
	e1 := alpha * a.e1
	e2 := alpha * a.e2
	err := raa_err_ulp(zeta) + raa_err_ulp(alpha * a.center) + raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
	rem := (alpha * a.rem + half_gap + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	res := RAA_Val{
		kind = .Real,
		form = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
		zero_sign_ambig = a.zero_sign_ambig && (op_lo == 0.0),
	}
	if !raa_sync_bounds(&res, op_lo, op_hi) {
		return {}, false
	}
	return res, true
}

@(private)
raa_has_phase_in_interval :: #force_inline proc "contextless" (l, u, phase: f64) -> bool {
	if u - l >= 360.0 || math.abs(l) > 1e11 || math.abs(u) > 1e11 {
		return true
	}
	k_min := math.ceil((l - phase) * (1.0 / 360.0) - 1e-7)
	k_max := math.floor((u - phase) * (1.0 / 360.0) + 1e-7)
	return k_max >= k_min
}

@(private)
raa_fast_deg_sincos :: #force_inline proc "contextless" (deg: f64, is_cos: bool) -> (val, deriv: f64, ok: bool) {
	if math.abs(deg) <= 1e9 {
		k := math.round(deg * (1.0 / 360.0))
		rem := deg - k * 360.0
		rad := rem * (math.PI / 180.0)
		s := math.sin(rad)
		c := math.cos(rad)
		return (c if is_cos else s), (s if is_cos else c), true
	}
	trig_fn := ps_cos_f64 if is_cos else ps_sin_f64
	deriv_fn := ps_sin_f64 if is_cos else ps_cos_f64
	v, ev := trig_fn(deg)
	d, ed := deriv_fn(deg)
	return v, d, (ev == .None && ed == .None)
}

@(private)
raa_sin_cos_f64 :: proc "contextless" (a: RAA_Val, is_cos: bool) -> (RAA_Val, bool) {
	if !ps_is_finite(a.lo) || !ps_is_finite(a.hi) {
		return {}, false
	}
	trig_fn := ps_cos_f64 if is_cos else ps_sin_f64
	if a.is_const {
		v, err := trig_fn(a.center)
		if err != .None {
			return {}, false
		}
		return raa_const_real(v, false)
	}
	l := a.lo
	u := a.hi
	span := u - l
	if span >= 360.0 {
		res := RAA_Val{
			kind    = .Real,
			form    = Affine_Form{center = 0.0, rem = 1.0 + 3.5527136788005009e-15},
			lo      = -1.0,
			hi      = 1.0,
			min_abs = 0.0,
		}
		return res, true
	}

	max_phase := 0.0 if is_cos else 90.0
	min_phase := 180.0 if is_cos else 270.0
	has_max := raa_has_phase_in_interval(l, u, max_phase)
	has_min := raa_has_phase_in_interval(l, u, min_phase)

	if span > 90.0 {
		vl, _, okl := raa_fast_deg_sincos(l, is_cos)
		vu, _, oku := raa_fast_deg_sincos(u, is_cos)
		if !okl || !oku {
			return {}, false
		}
		s_lo := 1.0 if !has_min else -1.0
		if !has_min {
			s_lo = max(-1.0, min(vl, vu) - 1e-9)
		}
		s_hi := -1.0 if !has_max else 1.0
		if !has_max {
			s_hi = min(1.0, max(vl, vu) + 1e-9)
		}
		mid_s := 0.5 * (s_lo + s_hi)
		half := 0.5 * (s_hi - s_lo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
		res := RAA_Val{
			kind = .Real,
			form = Affine_Form{center = mid_s, rem = half},
		}
		if !raa_sync_bounds(&res, s_lo, s_hi) {
			return {}, false
		}
		return res, true
	}

	// Local Taylor linear enclosure around mid = 0.5*(l + u) using a single fast angle reduction:
	// f(x) = f(mid) + f'(mid)*(x - mid) + R2, |R2| <= 0.5 * (PI/180 * half_span)^2
	mid := 0.5 * (l + u)
	k_rad :: math.PI / 180.0
	vm, dm, okm := raa_fast_deg_sincos(mid, is_cos)
	if !okm {
		return {}, false
	}
	half_rad := 0.5 * span * k_rad
	sh := math.sin(half_rad)
	ch := math.cos(half_rad)
	vl := (vm * ch + dm * sh) if is_cos else (vm * ch - dm * sh)
	vu := (vm * ch - dm * sh) if is_cos else (vm * ch + dm * sh)
	s_lo := -1.0 if has_min else max(-1.0, min(vl, vu) - 1e-9)
	s_hi := 1.0 if has_max else min(1.0, max(vl, vu) + 1e-9)

	slope := (-dm if is_cos else dm) * k_rad
	rem_t := 0.5 * half_rad * half_rad * (1.0 + RAA_EPS_WIDE) + 1e-9

	shift := a.center - mid
	c := vm + slope * shift
	e1 := slope * a.e1
	e2 := slope * a.e2
	err := raa_err_ulp(shift) + raa_err_ulp(slope * shift) + raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
	rem := (math.abs(slope)*a.rem + rem_t + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	res := RAA_Val{
		kind = .Real,
		form = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
	}
	if !raa_sync_bounds(&res, s_lo, s_hi) {
		return {}, false
	}
	return res, true
}

@(private)
raa_ln_log_f64 :: proc "contextless" (a: RAA_Val, is_log10: bool) -> (RAA_Val, bool) {
	if a.lo <= 0.0 {
		return {}, false
	}
	if a.is_const {
		log_fn := ps_log_f64 if is_log10 else ps_ln_f64
		v, err := log_fn(a.center)
		if err != .None {
			return {}, false
		}
		return raa_const_real(v, false)
	}
	l := a.lo
	u := a.hi
	fl := math.log10(l) if is_log10 else math.ln(l)
	fu := math.log10(u) if is_log10 else math.ln(u)
	op_lo := raa_bump_down(fl)
	op_hi := raa_bump_up(fu)
	if !ps_is_finite(op_lo) || !ps_is_finite(op_hi) {
		return {}, false
	}
	if u <= l {
		mid := 0.5 * (op_lo + op_hi)
		half := 0.5 * (op_hi - op_lo) + RAA_ETA
		res := RAA_Val{kind = .Real, form = Affine_Form{center = mid, rem = half}}
		if !raa_sync_bounds(&res, op_lo, op_hi) {
			return {}, false
		}
		return res, true
	}

	alpha := (fu - fl) / (u - l)
	scale := (1.0 / math.LN10) if is_log10 else 1.0
	xs := scale / alpha
	// Clamp xs into [l, u] safely
	xs = clamp(xs, l, u)
	fxs := math.log10(xs) if is_log10 else math.ln(xs)
	gap := max(0.0, fxs - (fl + alpha * (xs - l)))
	half_gap := 0.5 * gap * (1.0 + RAA_EPS_WIDE) + 1e-12
	zeta := fl - alpha * l + half_gap

	c := zeta + alpha * a.center
	e1 := alpha * a.e1
	e2 := alpha * a.e2
	err := raa_err_ulp(zeta) + raa_err_ulp(alpha * a.center) + raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
	rem := (alpha * a.rem + half_gap + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	res := RAA_Val{
		kind = .Real,
		form = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
	}
	if !raa_sync_bounds(&res, op_lo, op_hi) {
		return {}, false
	}
	return res, true
}

@(private)
raa_exp_f64 :: proc "contextless" (base, exponent: RAA_Val) -> (RAA_Val, bool) {
	if base.is_const && exponent.is_const {
		v, err := ps_exp_f64(base.center, exponent.center)
		if err != .None {
			return {}, false
		}
		return raa_const_real(v, false)
	}
	// Negative or zero base traps unless exponent is an integer (and base != 0 for exp < 0).
	if base.lo <= 0.0 {
		if !exponent.is_const || math.floor(exponent.center) != exponent.center {
			return {}, false
		}
		if base.lo <= 0.0 && base.hi >= 0.0 && exponent.center < 0.0 {
			return {}, false
		}
	}

	// Evaluate all 4 extreme corners conservatively when continuous over the box.
	e_vals := [2]f64{exponent.lo, exponent.hi}
	b_vals := [2]f64{base.lo, base.hi}
	r_lo := math.INF_F64
	r_hi := -math.INF_F64
	for bv in b_vals {
		for ev in e_vals {
			v, err := ps_exp_f64(bv, ev)
			if err != .None {
				return {}, false
			}
			r_lo = min(r_lo, v)
			r_hi = max(r_hi, v)
		}
	}
	// If base could cross 1.0 or -1.0 or 0.0 with negative/even exponent, interior extremum at 0.0:
	if base.lo <= 0.0 && base.hi >= 0.0 {
		for ev in e_vals {
			v, err := ps_exp_f64(0.0, ev)
			if err != .None {
				return {}, false
			}
			r_lo = min(r_lo, v)
			r_hi = max(r_hi, v)
		}
	}
	op_lo := raa_bump_down(r_lo)
	op_hi := raa_bump_up(r_hi)
	if !ps_is_finite(op_lo) || !ps_is_finite(op_hi) {
		return {}, false
	}

	// Linearize in affine space when base > 0 and exponent is constant (common gamma curve x^g!)
	if base.lo > 0.0 && exponent.is_const {
		p := exponent.center
		mid := 0.5 * (base.lo + base.hi)
		vm := math.pow(mid, p)
		slope := p * math.pow(mid, p - 1.0)
		// Max error over [base.lo, base.hi] bounded rigorously by interval endpoints if we fall back,
		// or conservative global derivative |f''| <= |p*(p-1)| * max(base.lo^(p-2), base.hi^(p-2)).
		d2_lo := math.pow(base.lo, p - 2.0)
		d2_hi := math.pow(base.hi, p - 2.0)
		if ps_is_finite(vm) && ps_is_finite(slope) && ps_is_finite(d2_lo) && ps_is_finite(d2_hi) {
			half_w := 0.5 * (base.hi - base.lo)
			rem_t := 0.5 * math.abs(p * (p - 1.0)) * max(d2_lo, d2_hi) * half_w * half_w * (1.0 + RAA_EPS_WIDE) + 1e-12
			if ps_is_finite(rem_t) && rem_t < (op_hi - op_lo) {
				shift := base.center - mid
				c := vm + slope * shift
				e1 := slope * base.e1
				e2 := slope * base.e2
				err := raa_err_ulp(shift) + raa_err_ulp(slope * shift) + raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
				rem := (math.abs(slope)*base.rem + rem_t + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
				res := RAA_Val{
					kind = .Real,
					form = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
				}
				if raa_sync_bounds(&res, op_lo, op_hi) {
					return res, true
				}
			}
		}
	}

	mid := 0.5 * (op_lo + op_hi)
	half := 0.5 * (op_hi - op_lo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	res := RAA_Val{
		kind = .Real,
		form = Affine_Form{center = mid, rem = half},
	}
	if !raa_sync_bounds(&res, op_lo, op_hi) {
		return {}, false
	}
	return res, true
}

@(private)
raa_atan_f64 :: proc "contextless" (num, den: RAA_Val) -> (RAA_Val, bool) {
	if num.is_const && den.is_const {
		v, err := ps_atan_f64(num.center, den.center)
		if err != .None {
			return {}, false
		}
		return raa_const_real(v, false)
	}
	if num.lo <= 0.0 && num.hi >= 0.0 && den.lo <= 0.0 && den.hi >= 0.0 {
		return {}, false
	}
	// If box does not straddle the branch cut (num == 0 with den < 0) OR (num == 0 with den > 0 -> 0 deg):
	// Notice ps_atan_f64 wraps 360 -> 0 along num == 0, den > 0 (actually +0 -> 0, -0 -> 360 -> wrapped to 0;
	// near num ~ 0, den > 0, +eps gives ~0 while -eps gives ~360!), so the jump discontinuity is on {num=0, den>0}!!
	if num.lo > 0.0 || num.hi < 0.0 || den.hi < 0.0 {
		// Continuous quadrant! Sample 4 corners safely.
		n_vals := [2]f64{num.lo, num.hi}
		d_vals := [2]f64{den.lo, den.hi}
		r_lo := 360.0
		r_hi := 0.0
		for nv in n_vals {
			for dv in d_vals {
				v, err := ps_atan_f64(nv, dv)
				if err != .None {
					return {}, false
				}
				r_lo = min(r_lo, v)
				r_hi = max(r_hi, v)
			}
		}
		op_lo := max(0.0, raa_bump_down(r_lo) - 1e-11)
		op_hi := min(360.0, raa_bump_up(r_hi) + 1e-11)
		mid := 0.5 * (op_lo + op_hi)
		half := 0.5 * (op_hi - op_lo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
		res := RAA_Val{kind = .Real, form = Affine_Form{center = mid, rem = half}}
		if !raa_sync_bounds(&res, op_lo, op_hi) {
			return {}, false
		}
		return res, true
	}

	res := RAA_Val{
		kind    = .Real,
		form    = Affine_Form{center = 180.0, rem = 180.0 + 1e-9},
		lo      = 0.0,
		hi      = 360.0,
		min_abs = 0.0,
	}
	return res, true
}

@(private)
raa_round_mono_f64 :: proc "contextless" (a: RAA_Val, mode: enum { Trunc, Floor, Ceil, Round }) -> (RAA_Val, bool) {
	if !ps_is_finite(a.lo) || !ps_is_finite(a.hi) {
		return {}, false
	}
	apply := #force_inline proc "contextless" (x: f64, mode: enum { Trunc, Floor, Ceil, Round }) -> f64 {
		switch mode {
		case .Trunc: return math.trunc(x)
		case .Floor: return math.floor(x)
		case .Ceil:  return math.ceil(x)
		case .Round: return math.abs(x) < F64_EXACT_INT_BOUND ? math.floor(x + 0.5) : x
		}
		return x
	}
	if a.is_const {
		v := apply(a.center, mode)
		return raa_const_real(v, a.zero_sign_ambig && v == 0.0)
	}
	fl := apply(a.lo, mode)
	fu := apply(a.hi, mode)
	if fl == fu {
		ambig := (fl == 0.0) && (a.zero_sign_ambig || (a.lo < 0.0 && a.hi >= 0.0))
		return raa_const_real(fl, ambig)
	}
	mid := 0.5 * (fl + fu)
	half := 0.5 * (fu - fl) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	res := RAA_Val{
		kind            = .Real,
		form            = Affine_Form{center = mid, rem = half},
		zero_sign_ambig = (fl <= 0.0 && fu >= 0.0),
	}
	if !raa_sync_bounds(&res, fl, fu) {
		return {}, false
	}
	return res, true
}

@(private)
raa_cvi_real :: #force_inline proc "contextless" (a: RAA_Val) -> (RAA_Val, bool) {
	if a.is_const {
		iv, err := ps_cvi_f64(a.center)
		if err != .None {
			return {}, false
		}
		return raa_const_int(iv), true
	}
	if !ps_is_finite(a.lo) || !ps_is_finite(a.hi) {
		return {}, false
	}
	tl := math.trunc(a.lo)
	tu := math.trunc(a.hi)
	if tl < MIN_I32_F64 || tu > MAX_I32_F64 {
		return {}, false
	}
	ilo := i64(tl)
	ihi := i64(tu)
	if ilo == ihi {
		return raa_const_int(i32(ilo)), true
	}
	lo_f := f64(ilo)
	hi_f := f64(ihi)
	mid := 0.5 * (lo_f + hi_f)
	half := 0.5 * (hi_f - lo_f) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	return RAA_Val{
		kind = .Int,
		form = Affine_Form{center = mid, rem = half},
		lo   = lo_f,
		hi   = hi_f,
		i_lo = ilo,
		i_hi = ihi,
	}, true
}

@(private)
raa_cvr_int :: #force_inline proc "contextless" (a: RAA_Val) -> RAA_Val {
	if a.is_const {
		res, _ := raa_const_real(f64(a.i_lo), false)
		return res
	}
	lo_f := f64(a.i_lo)
	hi_f := f64(a.i_hi)
	mid := 0.5 * (lo_f + hi_f)
	half := 0.5 * (hi_f - lo_f) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	res := RAA_Val{
		kind = .Real,
		form = Affine_Form{center = mid, rem = half},
	}
	_ = raa_sync_bounds(&res, lo_f, hi_f)
	return res
}

@(private)
raa_int_bounds_val :: #force_inline proc "contextless" (lo, hi: i64) -> RAA_Val {
	cl := clamp(lo, i64(min(i32)), i64(max(i32)))
	ch := clamp(hi, i64(min(i32)), i64(max(i32)))
	if cl == ch {
		return raa_const_int(i32(cl))
	}
	lo_f := f64(cl)
	hi_f := f64(ch)
	mid := 0.5 * (lo_f + hi_f)
	half := 0.5 * (hi_f - lo_f) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	res := RAA_Val{
		kind = .Int,
		form = Affine_Form{center = mid, rem = half},
		lo   = lo_f,
		hi   = hi_f,
		i_lo = cl,
		i_hi = ch,
	}
	if cl > 0 || ch < 0 {
		res.min_abs = min(math.abs(lo_f), math.abs(hi_f))
	}
	return res
}

@(private)
raa_cmp_f64 :: #force_inline proc "contextless" (op: SSA_Op, a, b: RAA_Val, same_reg: bool) -> (RAA_Val, bool) {
	if a.is_const && b.is_const {
		res_b := false
		#partial switch op {
		case .Eq_F64: res_b = (a.center == b.center)
		case .Ne_F64: res_b = (a.center != b.center)
		case .Lt_F64: res_b = (a.center <  b.center)
		case .Le_F64: res_b = (a.center <= b.center)
		case .Gt_F64: res_b = (a.center >  b.center)
		case .Ge_F64: res_b = (a.center >= b.center)
		}
		return raa_const_bool(res_b), true
	}
	if same_reg {
		#partial switch op {
		case .Eq_F64, .Le_F64, .Ge_F64: return raa_const_bool(true), true
		case .Ne_F64, .Lt_F64, .Gt_F64: return raa_const_bool(false), true
		}
	}
	d, ok := raa_sub_f64(a, b, false)
	if !ok {
		return {}, false
	}
	state: RAA_Bool_State = .Maybe
	#partial switch op {
	case .Lt_F64:
		if d.hi < 0.0 { state = .True } else if d.lo >= 0.0 { state = .False }
	case .Le_F64:
		if d.hi <= 0.0 { state = .True } else if d.lo > 0.0 { state = .False }
	case .Gt_F64:
		if d.lo > 0.0 { state = .True } else if d.hi <= 0.0 { state = .False }
	case .Ge_F64:
		if d.lo >= 0.0 { state = .True } else if d.hi < 0.0 { state = .False }
	case .Eq_F64:
		if d.lo > 0.0 || d.hi < 0.0 { state = .False } else if d.lo == 0.0 && d.hi == 0.0 { state = .True }
	case .Ne_F64:
		if d.lo > 0.0 || d.hi < 0.0 { state = .True } else if d.lo == 0.0 && d.hi == 0.0 { state = .False }
	}
	return RAA_Val{kind = .Bool, is_const = (state != .Maybe), b_state = state}, true
}

@(private)
raa_cmp_i32 :: #force_inline proc "contextless" (op: SSA_Op, a, b: RAA_Val, same_reg: bool) -> RAA_Val {
	if same_reg {
		#partial switch op {
		case .Eq_I32, .Le_I32, .Ge_I32: return raa_const_bool(true)
		case .Ne_I32, .Lt_I32, .Gt_I32: return raa_const_bool(false)
		}
	}
	state: RAA_Bool_State = .Maybe
	#partial switch op {
	case .Eq_I32:
		if a.i_lo == a.i_hi && b.i_lo == b.i_hi && a.i_lo == b.i_lo { state = .True } else if a.i_hi < b.i_lo || a.i_lo > b.i_hi { state = .False }
	case .Ne_I32:
		if a.i_lo == a.i_hi && b.i_lo == b.i_hi && a.i_lo == b.i_lo { state = .False } else if a.i_hi < b.i_lo || a.i_lo > b.i_hi { state = .True }
	case .Lt_I32:
		if a.i_hi < b.i_lo { state = .True } else if a.i_lo >= b.i_hi { state = .False }
	case .Le_I32:
		if a.i_hi <= b.i_lo { state = .True } else if a.i_lo > b.i_hi { state = .False }
	case .Gt_I32:
		if a.i_lo > b.i_hi { state = .True } else if a.i_hi <= b.i_lo { state = .False }
	case .Ge_I32:
		if a.i_lo >= b.i_hi { state = .True } else if a.i_hi < b.i_lo { state = .False }
	}
	return RAA_Val{kind = .Bool, is_const = (state != .Maybe), b_state = state}
}

@(private)
raa_merge_val :: proc "contextless" (t, e: RAA_Val) -> (RAA_Val, bool) {
	if t.kind == .Bool && e.kind == .Bool {
		if t.b_state == e.b_state {
			return t, true
		}
		return RAA_Val{kind = .Bool, b_state = .Maybe}, true
	}
	if t.kind == .Int && e.kind == .Int {
		if t.is_const && e.is_const && t.i_lo == e.i_lo {
			return t, true
		}
		ilo := min(t.i_lo, e.i_lo)
		ihi := max(t.i_hi, e.i_hi)
		res := raa_int_bounds_val(ilo, ihi)
		res.min_abs = min(t.min_abs, e.min_abs)
		return res, true
	}
	if t.kind == .Real && e.kind == .Real {
		if t.is_const && e.is_const && transmute(u64)t.center == transmute(u64)e.center && !t.zero_sign_ambig && !e.zero_sign_ambig {
			return t, true
		}
		lo := min(t.lo, e.lo)
		hi := max(t.hi, e.hi)
		if !ps_is_finite(lo) || !ps_is_finite(hi) {
			return {}, false
		}
		c := 0.5 * (t.center + e.center)
		e1 := 0.5 * (t.e1 + e.e1)
		e2 := 0.5 * (t.e2 + e.e2)
		dc := 0.5 * math.abs(t.center - e.center)
		de1 := 0.5 * math.abs(t.e1 - e.e1)
		de2 := 0.5 * math.abs(t.e2 - e.e2)
		err := raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2) + raa_err_ulp(dc) + raa_err_ulp(de1) + raa_err_ulp(de2)
		rem_aff := (dc + de1 + de2 + max(t.rem, e.rem) + err) * (1.0 + RAA_EPS_WIDE) + RAA_ETA

		// Compare hull interval against averaged affine form and pick the tighter representation
		rad_aff := math.abs(e1) + math.abs(e2) + rem_aff
		mid_i := 0.5 * (lo + hi)
		rad_i := 0.5 * (hi - lo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
		use_hull := rad_i < rad_aff
		res := RAA_Val{
			kind            = .Real,
			form            = Affine_Form{center = mid_i, rem = rad_i} if use_hull else Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem_aff},
			lo              = lo,
			hi              = hi,
			min_abs         = min(t.min_abs, e.min_abs),
			zero_sign_ambig = t.zero_sign_ambig || e.zero_sign_ambig || (lo <= 0.0 && hi >= 0.0),
		}
		if !ps_is_finite(res.rem) || !ps_is_finite(res.center) {
			return {}, false
		}
		return res, true
	}

	// Mixed dynamic fallback: stay .Dyn conservatively unless both are numeric Int/Real with identical value?
	// Keep .Dyn so downstream typed/dynamic ops see ambiguity and mark trap_maybe or bail out safely.
	if (t.kind == .Int || t.kind == .Real) && (e.kind == .Int || e.kind == .Real) {
		lo := min(t.lo, e.lo)
		hi := max(t.hi, e.hi)
		if !ps_is_finite(lo) || !ps_is_finite(hi) {
			return {}, false
		}
		mid := 0.5 * (lo + hi)
		half := 0.5 * (hi - lo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
		return RAA_Val{
			kind            = .Dyn,
			form            = Affine_Form{center = mid, rem = half},
			lo              = lo,
			hi              = hi,
			min_abs         = min(t.min_abs, e.min_abs),
			zero_sign_ambig = true,
		}, true
	}
	return RAA_Val{kind = .Dyn, b_state = .Maybe, zero_sign_ambig = true}, true
}

@(private)
raa_mix64 :: #force_inline proc "contextless" (x: u64) -> u64 {
	z := x
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

@(private)
raa_mix3 :: #force_inline proc "contextless" (a, b, c: u64) -> u64 {
	return raa_mix64(a ~ raa_mix64(b ~ raa_mix64(c)))
}

@(private)
raa_reg_bit :: #force_inline proc "contextless" (r: u32) -> u64 {
	return u64(1) << u64(r) if r != INVALID_REG && r < 64 else 0
}

@(private)
raa_is_pure_guard_op :: #force_inline proc "contextless" (ins: ^SSA_Instr) -> bool {
	if (ins.flags & SSA_FLAG_CAN_TRAP) != 0 {
		return false
	}
	#partial switch ins.op {
	case .Const_Int, .Const_Real, .Const_Bool,
	     .Cvr_Int, .Add_I32, .Sub_I32, .Mul_I32, .Neg_I32, .Abs_I32,
	     .And_I32, .Or_I32, .Xor_I32, .Not_I32,
	     .Add_F64, .Sub_F64, .Mul_F64, .Neg_F64, .Abs_F64,
	     .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32,
	     .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64,
	     .Eq_Bool, .Ne_Bool, .And_Bool, .Or_Bool, .Xor_Bool, .Not_Bool:
		return true
	}
	return false
}

@(private)
raa_is_safe_sel_cond_op :: #force_inline proc "contextless" (ins: ^SSA_Instr) -> bool {
	if raa_is_pure_guard_op(ins) {
		return true
	}
	#partial switch ins.op {
	case .Sin_F64, .Cos_F64:
		return true
	}
	return false
}

@(private)
raa_eval_pure_slice :: proc "contextless" (
	fn: ^Compiled_Function,
	start_idx, end_idx: int,
	regs: []RAA_Val,
) -> bool {
	for idx in start_idx ..< end_idx {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		#partial switch ins.op {
		case .Const_Int:
			regs[ins.phys_dst] = raa_const_int(ins.imm_i32)
		case .Const_Real:
			v, ok := raa_const_real(ins.imm_f64, false)
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Const_Bool:
			regs[ins.phys_dst] = raa_const_bool(ins.imm_bool)
		case .Add_F64:
			v, ok := raa_add_f64(regs[ins.phys_a], regs[ins.phys_b])
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Sub_F64:
			v, ok := raa_sub_f64(regs[ins.phys_a], regs[ins.phys_b], ins.phys_a == ins.phys_b)
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Mul_F64:
			v, ok := raa_mul_f64(regs[ins.phys_a], regs[ins.phys_b], ins.phys_a == ins.phys_b)
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Neg_F64:
			v, ok := raa_neg_f64(regs[ins.phys_a])
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Abs_F64:
			v, ok := raa_abs_f64(regs[ins.phys_a])
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Sin_F64:
			v, ok := raa_sin_cos_f64(regs[ins.phys_a], false)
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Cos_F64:
			v, ok := raa_sin_cos_f64(regs[ins.phys_a], true)
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64:
			v, ok := raa_cmp_f64(ins.op, regs[ins.phys_a], regs[ins.phys_b], ins.phys_a == ins.phys_b)
			if !ok { return false }
			regs[ins.phys_dst] = v
		case .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32:
			regs[ins.phys_dst] = raa_cmp_i32(ins.op, regs[ins.phys_a], regs[ins.phys_b], ins.phys_a == ins.phys_b)
		case .Eq_Bool, .Ne_Bool:
			a := regs[ins.phys_a].b_state
			b := regs[ins.phys_b].b_state
			if ins.phys_a == ins.phys_b {
				regs[ins.phys_dst] = raa_const_bool(ins.op == .Eq_Bool)
			} else if a != .Maybe && b != .Maybe {
				eq := (a == b)
				regs[ins.phys_dst] = raa_const_bool(eq if ins.op == .Eq_Bool else !eq)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}
		case .And_Bool:
			a := regs[ins.phys_a].b_state
			b := regs[ins.phys_b].b_state
			if a == .False || b == .False {
				regs[ins.phys_dst] = raa_const_bool(false)
			} else if a == .True && b == .True {
				regs[ins.phys_dst] = raa_const_bool(true)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}
		case .Or_Bool:
			a := regs[ins.phys_a].b_state
			b := regs[ins.phys_b].b_state
			if a == .True || b == .True {
				regs[ins.phys_dst] = raa_const_bool(true)
			} else if a == .False && b == .False {
				regs[ins.phys_dst] = raa_const_bool(false)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}
		case .Not_Bool:
			a := regs[ins.phys_a].b_state
			if a == .True {
				regs[ins.phys_dst] = raa_const_bool(false)
			} else if a == .False {
				regs[ins.phys_dst] = raa_const_bool(true)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}
		case:
			return false
		}
	}
	return true
}

@(private)
raa_hull_with_const :: #force_inline proc "contextless" (v: RAA_Val, k: f64) -> (RAA_Val, bool) {
	if !ps_is_finite(k) || !ps_is_finite(v.lo) || !ps_is_finite(v.hi) {
		return {}, false
	}
	if v.is_const && transmute(u64)v.center == transmute(u64)k && !v.zero_sign_ambig {
		return v, true
	}
	lo := min(v.lo, k)
	hi := max(v.hi, k)
	min_abs := min(v.min_abs, math.abs(k))
	mid := 0.5 * (lo + hi)
	half := 0.5 * (hi - lo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
	return RAA_Val{
		kind            = .Real,
		form            = Affine_Form{center = mid, rem = half},
		lo              = lo,
		hi              = hi,
		min_abs         = min_abs,
		zero_sign_ambig = v.zero_sign_ambig || (lo <= 0.0 && hi >= 0.0),
	}, true
}

@(private)
raa_hash_out_reg :: proc "contextless" (
	fn: ^Compiled_Function,
	start_idx, end_idx: int,
	target_reg: u32,
	allow_sin_cos: bool,
	skip_reg: u32 = INVALID_REG,
) -> (
	res_hash: u64,
	ext_reads: u64,
	writes:    u64,
	ok:        bool,
) {
	if target_reg >= 64 {
		return 0, 0, 0, false
	}
	vhash: [64]u64
	for r in 0 ..< 64 {
		vhash[r] = raa_mix64(0x9e3779b97f4a7c15 ~ u64(r))
	}
	for idx in start_idx ..< end_idx {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		if !(allow_sin_cos ? raa_is_safe_sel_cond_op(ins) : raa_is_pure_guard_op(ins)) {
			return 0, 0, 0, false
		}
		if ins.phys_dst == INVALID_REG || ins.phys_dst >= 64 || ins.phys_dst == skip_reg {
			return 0, 0, 0, false
		}

		ha, hb: u64
		if ins.phys_a != INVALID_REG {
			if ins.phys_a >= 64 { return 0, 0, 0, false }
			ba := raa_reg_bit(ins.phys_a)
			if (writes & ba) == 0 { ext_reads |= ba }
			ha = vhash[ins.phys_a]
		}
		if ins.phys_b != INVALID_REG {
			if ins.phys_b >= 64 { return 0, 0, 0, false }
			bb := raa_reg_bit(ins.phys_b)
			if (writes & bb) == 0 { ext_reads |= bb }
			hb = vhash[ins.phys_b]
		}
		if ins.phys_c != INVALID_REG {
			return 0, 0, 0, false
		}

		h: u64
		#partial switch ins.op {
		case .Const_Int:
			h = raa_mix3(u64(ins.op), u64(u32(ins.imm_i32)), 1)
		case .Const_Real:
			h = raa_mix3(u64(ins.op), transmute(u64)ins.imm_f64, 2)
		case .Const_Bool:
			h = raa_mix3(u64(ins.op), u64(ins.imm_bool ? 1 : 0), 3)
		case .Add_F64, .Mul_F64, .Add_I32, .Mul_I32, .Eq_I32, .Ne_I32, .Eq_F64, .Ne_F64,
		     .Eq_Bool, .Ne_Bool, .And_Bool, .Or_Bool, .Xor_Bool, .And_I32, .Or_I32, .Xor_I32:
			h = raa_mix3(u64(ins.op), min(ha, hb), max(ha, hb))
		case .Gt_F64:
			h = raa_mix3(u64(SSA_Op.Lt_F64), hb, ha)
		case .Ge_F64:
			h = raa_mix3(u64(SSA_Op.Le_F64), hb, ha)
		case .Gt_I32:
			h = raa_mix3(u64(SSA_Op.Lt_I32), hb, ha)
		case .Ge_I32:
			h = raa_mix3(u64(SSA_Op.Le_I32), hb, ha)
		case:
			h = raa_mix3(u64(ins.op), ha, hb)
		}
		vhash[ins.phys_dst] = h
		writes |= raa_reg_bit(ins.phys_dst)
	}
	return vhash[target_reg], ext_reads, writes, true
}

@(private)
raa_build_plan :: proc(fn: ^Compiled_Function) -> RAA_Plan {
	plan: RAA_Plan
	if fn == nil || fn.num_phys_regs > 64 || len(fn.blocks) <= 1 || len(fn.instrs) == 0 {
		return plan
	}

	n_blk := len(fn.blocks)
	blk_reads := make([]u64, n_blk)
	blk_writes := make([]u64, n_blk)
	defer {
		delete(blk_reads)
		delete(blk_writes)
	}

	// Bottom-up block summaries (SSA blocks are DAG-ordered, recurse safely for general ordering).
	blk_done := make([]bool, n_blk)
	defer delete(blk_done)
	compute_rw :: proc(fn: ^Compiled_Function, bid: int, br, bw: []u64, done: []bool, depth: int) {
		if bid < 0 || bid >= len(fn.blocks) || done[bid] || depth > 128 {
			return
		}
		done[bid] = true
		blk := fn.blocks[bid]
		r_mask, w_mask: u64
		for idx in int(blk.instr_start) ..< int(blk.instr_start + blk.instr_len) {
			ins := &fn.instrs[idx]
			if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
				continue
			}
			rm := raa_reg_bit(ins.phys_a) | raa_reg_bit(ins.phys_b) | raa_reg_bit(ins.phys_c)
			wm := raa_reg_bit(ins.phys_dst)
			if ins.op == .If_Block {
				then_w, else_w: u64
				if ins.imm0 != INVALID_REG && int(ins.imm0) < len(fn.blocks) {
					compute_rw(fn, int(ins.imm0), br, bw, done, depth + 1)
					rm |= br[ins.imm0]
					then_w = bw[ins.imm0]
				}
				if ins.imm1 != INVALID_REG && int(ins.imm1) < len(fn.blocks) {
					compute_rw(fn, int(ins.imm1), br, bw, done, depth + 1)
					rm |= br[ins.imm1]
					else_w = bw[ins.imm1]
				}
				ms := int(ins.extra_start)
				ml := int(ins.extra_len)
				for m_i in 0 ..< ml {
					wm |= raa_reg_bit(fn.phys_merge_dst[ms + m_i])
					rm |= (raa_reg_bit(fn.phys_merge_then[ms + m_i]) & ~then_w) |
					      (raa_reg_bit(fn.phys_merge_else[ms + m_i]) & ~else_w)
				}
				wm |= then_w | else_w
			}
			r_mask |= rm & ~w_mask
			w_mask |= wm
		}
		br[bid] = r_mask
		bw[bid] = w_mask
	}
	for bid in 1 ..< n_blk {
		compute_rw(fn, bid, blk_reads, blk_writes, blk_done, 0)
	}

	b0 := fn.blocks[0]
	b0_start := int(b0.instr_start)
	b0_end := b0_start + int(b0.instr_len)
	live_after := make([]u64, len(fn.instrs))
	defer delete(live_after)

	live: u64 = 0
	for idx := b0_end - 1; idx >= b0_start; idx -= 1 {
		live_after[idx] = live
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		rm := raa_reg_bit(ins.phys_a) | raa_reg_bit(ins.phys_b) | raa_reg_bit(ins.phys_c)
		wm := raa_reg_bit(ins.phys_dst)
		if ins.op == .If_Block {
			then_w, else_w: u64
			if ins.imm0 != INVALID_REG && int(ins.imm0) < n_blk {
				rm |= blk_reads[ins.imm0]
				then_w = blk_writes[ins.imm0]
			}
			if ins.imm1 != INVALID_REG && int(ins.imm1) < n_blk {
				rm |= blk_reads[ins.imm1]
				else_w = blk_writes[ins.imm1]
			}
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				wm |= raa_reg_bit(fn.phys_merge_dst[ms + m_i])
				rm |= (raa_reg_bit(fn.phys_merge_then[ms + m_i]) & ~then_w) |
				      (raa_reg_bit(fn.phys_merge_else[ms + m_i]) & ~else_w)
			}
			wm |= then_w | else_w
		}
		live = (live & ~wm) | rm
	}

	Step_Desc :: struct {
		if_idx:      int,
		valid:       bool,
		guard_hash:  u64,
		guard_reads: u64,
		has_select:  bool,
		sel_hash:    u64,
		sel_reads:   u64,
		sel_dst_reg: u32,
		sel_const:   f64,
	}

	steps := make([dynamic]Step_Desc, 0, 256)
	defer delete(steps)

	prev_if := b0_start - 1
	for idx in b0_start ..< b0_end {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop || ins.op != .If_Block {
			continue
		}
		seg_start := prev_if + 1
		prev_if = idx

		sd := Step_Desc{if_idx = idx}
		merges_noop_else := ins.imm1 == INVALID_REG
		if merges_noop_else {
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			for m_i in 0 ..< ml {
				if fn.phys_merge_dst[ms + m_i] != fn.phys_merge_else[ms + m_i] {
					merges_noop_else = false
					break
				}
			}
		}
		if !merges_noop_else || ins.phys_a >= 64 {
			append(&steps, sd)
			continue
		}

		// Look for an optional single Select(dst=r, a=cond, b=Const_Real, c=r) inside [seg_start ..< idx]
		sel_pos := -1
		sel_cnt := 0
		for j in seg_start ..< idx {
			jins := &fn.instrs[j]
			if (jins.flags & SSA_FLAG_DEAD) != 0 || jins.op == .Nop {
				continue
			}
			if jins.op == .Select {
				sel_pos = j
				sel_cnt += 1
			}
		}

		if sel_cnt == 0 {
			gh, gr, gw, g_ok := raa_hash_out_reg(fn, seg_start, idx, ins.phys_a, false)
			if g_ok && (gw & live_after[idx]) == 0 && (gw & gr) == 0 {
				sd.valid = true
				sd.guard_hash = gh
				sd.guard_reads = gr
			}
			append(&steps, sd)
		} else if sel_cnt == 1 && sel_pos > seg_start {
			sins := &fn.instrs[sel_pos]
			// Locate preceding Const_Real setting sins.phys_b
			c_pos := -1
			for j := sel_pos - 1; j >= seg_start; j -= 1 {
				jins := &fn.instrs[j]
				if (jins.flags & SSA_FLAG_DEAD) != 0 || jins.op == .Nop {
					continue
				}
				if jins.phys_dst == sins.phys_b && jins.op == .Const_Real {
					c_pos = j
					break
				}
				break
			}
			if c_pos >= seg_start && sins.phys_dst < 64 && sins.phys_c == sins.phys_dst && sins.phys_a < 64 {
				c_val := fn.instrs[c_pos].imm_f64
				sh, sr, sw, s_ok := raa_hash_out_reg(fn, seg_start, c_pos, sins.phys_a, true, sins.phys_dst)
				gh, gr, gw, g_ok := raa_hash_out_reg(fn, sel_pos + 1, idx, ins.phys_a, false)
				sel_bit := raa_reg_bit(sins.phys_dst)
				// Verify `sw` temps are disjoint from `sel_reads` and overwritten by `gw` or dead after `idx`,
				// and `gw` temps are dead after `idx` and disjoint from `gr`.
				if s_ok && g_ok && (sw & live_after[idx]) == 0 && (sw & sr) == 0 &&
				   (gw & live_after[idx]) == 0 && (gw & gr) == 0 && (gr & sel_bit) != 0 {
					sd.valid = true
					sd.guard_hash = gh
					sd.guard_reads = gr
					sd.has_select = true
					sd.sel_hash = sh
					sd.sel_reads = sr
					sd.sel_dst_reg = sins.phys_dst
					sd.sel_const = c_val
				}
			}
			append(&steps, sd)
		} else {
			append(&steps, sd)
		}
	}

	plan.if_info = make([]RAA_If_Skip_Info, len(fn.instrs))
	if len(steps) > 0 {
		chain_end := make([]int, len(steps))
		defer delete(chain_end)
		chain_end[len(steps) - 1] = len(steps) - 1
		for k := len(steps) - 2; k >= 0; k -= 1 {
			cur := steps[k]
			nxt := steps[k + 1]
			if cur.valid && nxt.valid && cur.guard_hash == nxt.guard_hash && cur.guard_reads == nxt.guard_reads &&
			   cur.has_select == nxt.has_select &&
			   (!cur.has_select || (cur.sel_hash == nxt.sel_hash && cur.sel_reads == nxt.sel_reads &&
			   cur.sel_dst_reg == nxt.sel_dst_reg && transmute(u64)cur.sel_const == transmute(u64)nxt.sel_const)) {
				chain_end[k] = chain_end[k + 1]
			} else {
				chain_end[k] = k
			}
		}

		for k in 0 ..< len(steps) {
			cur := steps[k]
			if !cur.valid {
				continue
			}
			// Guard start / sel start for runtime re-evaluation
			g_start := b0_start if k == 0 else steps[k - 1].if_idx + 1
			s_start := u32(g_start)
			s_idx := u32(0)
			if cur.has_select {
				for j in g_start ..< cur.if_idx {
					if (fn.instrs[j].flags & SSA_FLAG_DEAD) == 0 && fn.instrs[j].op == .Select {
						s_idx = u32(j)
						g_start = j + 1
						break
					}
				}
			}
			target_idx := u32(0)
			if chain_end[k] > k {
				target_idx = u32(steps[chain_end[k]].if_idx + 1)
			}
			// Also allow chaining a plain !has_select step k right up to the start of a has_select step
			if !cur.has_select && chain_end[k] < len(steps) - 1 && !steps[chain_end[k]].has_select {
				// Already stopped cleanly at last !has_select step (`steps[chain_end[k]].if_idx + 1`)
			}
			plan.if_info[cur.if_idx] = RAA_If_Skip_Info{
				skip_target = target_idx,
				guard_start = u32(g_start),
				guard_end   = u32(cur.if_idx),
				has_select  = cur.has_select,
				sel_start   = s_start,
				sel_idx     = s_idx,
				sel_dst_reg = cur.sel_dst_reg,
				sel_const   = cur.sel_const,
				reads_mask  = cur.guard_reads | cur.sel_reads,
			}
		}
	}

	// Sound monotone tail bailout detection:
	// Look for trailing Ge_I32(r_iter, Const_Int(T)) -> If_Block(then: Consts, else: pure continuous color of r_iter) -> Output_Store*
	tail_if := -1
	only_out := true
	for idx := b0_end - 1; idx >= b0_start; idx -= 1 {
		ins := &fn.instrs[idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		if ins.op == .Output_Store {
			continue
		}
		if ins.op == .If_Block {
			tail_if = idx
			break
		}
		only_out = false
		break
	}
	if only_out && tail_if > b0_start {
		t_if := &fn.instrs[tail_if]
		if t_if.imm0 != INVALID_REG && t_if.imm1 != INVALID_REG &&
		   int(t_if.imm0) < n_blk && int(t_if.imm1) < n_blk {
			// Find Ge_I32(r_iter, c_reg) before tail_if
			r_iter := u32(INVALID_REG)
			thresh_val: i64 = 0
			ge_ok := false
			for j := tail_if - 1; j >= b0_start; j -= 1 {
				jins := &fn.instrs[j]
				if (jins.flags & SSA_FLAG_DEAD) != 0 || jins.op == .Nop {
					continue
				}
				if jins.op == .Ge_I32 && jins.phys_dst == t_if.phys_a && jins.phys_a < 64 {
					// Check Const_Int setting jins.phys_b right before
					for c_i := j - 1; c_i >= b0_start; c_i -= 1 {
						cins := &fn.instrs[c_i]
						if (cins.flags & SSA_FLAG_DEAD) != 0 || cins.op == .Nop {
							continue
						}
						if cins.op == .Const_Int && cins.phys_dst == jins.phys_b {
							r_iter = jins.phys_a
							thresh_val = i64(cins.imm_i32)
							ge_ok = true
						}
						break
					}
				}
				break
			}

			if ge_ok && r_iter < 64 {
				// Validate then_block is constants-only and else_block is non-quantizing continuous math reading only r_iter
				then_const_ok := true
				tb := fn.blocks[t_if.imm0]
				for k in int(tb.instr_start) ..< int(tb.instr_start + tb.instr_len) {
					kins := &fn.instrs[k]
					if (kins.flags & SSA_FLAG_DEAD) != 0 || kins.op == .Nop { continue }
					if kins.op != .Const_Int && kins.op != .Const_Real && kins.op != .Const_Bool {
						then_const_ok = false
						break
					}
				}
				else_cont_ok := true
				eb := fn.blocks[t_if.imm1]
				if (blk_reads[t_if.imm1] & ~raa_reg_bit(r_iter)) != 0 {
					else_cont_ok = false
				}
				for k in int(eb.instr_start) ..< int(eb.instr_start + eb.instr_len) {
					kins := &fn.instrs[k]
					if (kins.flags & SSA_FLAG_DEAD) != 0 || kins.op == .Nop { continue }
					#partial switch kins.op {
					case .Const_Int, .Const_Real, .Const_Bool, .Cvr_Int,
					     .Add_F64, .Sub_F64, .Mul_F64, .Div_F64, .Neg_F64, .Abs_F64,
					     .Sqrt_F64, .Sin_F64, .Cos_F64:
						if kins.op == .Div_F64 && (kins.flags & SSA_FLAG_CAN_TRAP) != 0 {
							else_cont_ok = false
						}
					case:
						else_cont_ok = false
					}
					if !else_cont_ok { break }
				}

				// Verify every instruction in [b0_start ..< tail_if] writes r_iter ONLY via +1 conditional merges
				if then_const_ok && else_cont_ok {
					iter_bit := raa_reg_bit(r_iter)
					iter_inc_ok := true
					seen_init := false
					rem_inc := make([]u32, len(fn.instrs))
					acc_inc: u32 = 0
					for idx := tail_if - 1; idx >= b0_start; idx -= 1 {
						rem_inc[idx] = acc_inc
						ins := &fn.instrs[idx]
						if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop { continue }
						if ins.op == .If_Block {
							ms := int(ins.extra_start)
							ml := int(ins.extra_len)
							writes_iter := false
							for m_i in 0 ..< ml {
								if fn.phys_merge_dst[ms + m_i] == r_iter {
									writes_iter = true
									if ins.imm1 != INVALID_REG || fn.phys_merge_else[ms + m_i] != r_iter {
										iter_inc_ok = false
									}
									break
								}
							}
							if (ins.imm0 != INVALID_REG && (blk_writes[ins.imm0] & iter_bit) != 0) ||
							   (ins.imm1 != INVALID_REG && (blk_writes[ins.imm1] & iter_bit) != 0) {
								iter_inc_ok = false
							}
							if writes_iter {
								// Verify then_reg comes from Add_I32(r_iter, 1) inside imm0? Wait: check imm0 writes `then_reg`!
								if ins.imm0 == INVALID_REG || int(ins.imm0) >= n_blk {
									iter_inc_ok = false
								} else {
									itb := fn.blocks[ins.imm0]
									then_r := u32(INVALID_REG)
									for m_i in 0 ..< ml {
										if fn.phys_merge_dst[ms + m_i] == r_iter {
											then_r = fn.phys_merge_then[ms + m_i]
											break
										}
									}
									found_plus1 := false
									const_vals: [64]i32
									const_ok: [64]bool
									for k in int(itb.instr_start) ..< int(itb.instr_start + itb.instr_len) {
										kins := &fn.instrs[k]
										if (kins.flags & SSA_FLAG_DEAD) != 0 || kins.op == .Nop { continue }
										if kins.op == .Const_Int && kins.phys_dst < 64 {
											const_vals[kins.phys_dst] = kins.imm_i32
											const_ok[kins.phys_dst] = true
										} else if kins.phys_dst == then_r && kins.op == .Add_I32 {
											if (kins.phys_a == r_iter && kins.phys_b < 64 && const_ok[kins.phys_b] && const_vals[kins.phys_b] == 1) ||
											   (kins.phys_b == r_iter && kins.phys_a < 64 && const_ok[kins.phys_a] && const_vals[kins.phys_a] == 1) {
												found_plus1 = true
											} else {
												found_plus1 = false
											}
										} else if kins.phys_dst == then_r && kins.op == .Sub_I32 &&
										          kins.phys_a == r_iter && kins.phys_b < 64 && const_ok[kins.phys_b] && const_vals[kins.phys_b] == -1 {
											found_plus1 = true
										} else if kins.phys_dst == then_r {
											found_plus1 = false
										}
									}
									if !found_plus1 {
										iter_inc_ok = false
									} else {
										acc_inc += 1
									}
								}
							}
						} else if ins.phys_dst == r_iter {
							if ins.op == .Const_Int && !seen_init && ins.imm_i32 >= 0 {
								seen_init = true
							} else if ins.op == .Select && ins.phys_c == r_iter {
								// Accept Select(cond, Const_Int(<= 2), r_iter) or Select(cond, Add_I32/Sub_I32(r_iter, +/-1), r_iter)
								sel_ok := false
								for k := idx - 1; k >= b0_start; k -= 1 {
									kins := &fn.instrs[k]
									if (kins.flags & SSA_FLAG_DEAD) != 0 || kins.op == .Nop { continue }
									if kins.phys_dst == ins.phys_b {
										if kins.op == .Const_Int && kins.imm_i32 >= 0 && kins.imm_i32 <= 2 {
											sel_ok = true
										} else if kins.op == .Add_I32 && (kins.phys_a == r_iter || kins.phys_b == r_iter) {
											c_reg := kins.phys_b if kins.phys_a == r_iter else kins.phys_a
											for kc := k - 1; kc >= b0_start; kc -= 1 {
												kcins := &fn.instrs[kc]
												if (kcins.flags & SSA_FLAG_DEAD) != 0 || kcins.op == .Nop { continue }
												if kcins.phys_dst == c_reg && kcins.op == .Const_Int && kcins.imm_i32 == 1 {
													sel_ok = true
												}
												break
											}
										} else if kins.op == .Sub_I32 && kins.phys_a == r_iter {
											for kc := k - 1; kc >= b0_start; kc -= 1 {
												kcins := &fn.instrs[kc]
												if (kcins.flags & SSA_FLAG_DEAD) != 0 || kcins.op == .Nop { continue }
												if kcins.phys_dst == kins.phys_b && kcins.op == .Const_Int && kcins.imm_i32 == -1 {
													sel_ok = true
												}
												break
											}
										}
									}
									break
								}
								if !sel_ok {
									iter_inc_ok = false
								} else {
									acc_inc += 1
								}
							} else {
								iter_inc_ok = false
							}
						}
						if !iter_inc_ok { break }
					}
					if iter_inc_ok && acc_inc > 0 {
						plan.has_bail = true
						plan.iter_reg = r_iter
						plan.tail_if_idx = u32(tail_if)
						plan.tail_else_id = t_if.imm1
						plan.tail_thresh = thresh_val
						plan.rem_inc = rem_inc
					} else {
						delete(rem_inc)
					}
				}
			}
		}
	}

	plan.active = true
	return plan
}

@(private)
raa_destroy_plan :: proc(plan: ^RAA_Plan) {
	if plan == nil {
		return
	}
	delete(plan.if_info)
	delete(plan.rem_inc)
	plan^ = {}
}

@(private)
raa_eval_block :: proc(
	fn: ^Compiled_Function,
	block_id: u32,
	in_x, in_y: RAA_Val,
	st: ^RAA_Worker_State,
	plan: ^RAA_Plan,
	depth: int,
) -> bool {
	if depth > 128 || block_id == INVALID_REG || int(block_id) >= len(fn.blocks) {
		st.trap_maybe = true
		return false
	}
	blk := fn.blocks[block_id]
	regs := st.regs
	end_idx := int(blk.instr_start + blk.instr_len)

	idx := int(blk.instr_start)
	for idx < end_idx {
		cur_idx := idx
		idx += 1
		ins := &fn.instrs[cur_idx]
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}

		switch ins.op {
		case .Nop:

		case .Const_Int:
			regs[ins.phys_dst] = raa_const_int(ins.imm_i32)

		case .Const_Real:
			v, ok := raa_const_real(ins.imm_f64, false)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Const_Bool:
			regs[ins.phys_dst] = raa_const_bool(ins.imm_bool)

		case .Load_Input:
			ch := int(ins.imm0)
			if ch == 0 {
				regs[ins.phys_dst] = in_x
			} else if ch == 1 {
				regs[ins.phys_dst] = in_y
			} else {
				st.trap_maybe = true
				return false
			}

		case .Cvi_Real:
			v, ok := raa_cvi_real(regs[ins.phys_a])
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Cvr_Int:
			regs[ins.phys_dst] = raa_cvr_int(regs[ins.phys_a])

		case .Trunc_Real:
			v, ok := raa_round_mono_f64(regs[ins.phys_a], .Trunc)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Floor_Real:
			v, ok := raa_round_mono_f64(regs[ins.phys_a], .Floor)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Ceil_Real:
			v, ok := raa_round_mono_f64(regs[ins.phys_a], .Ceil)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Round_Real:
			v, ok := raa_round_mono_f64(regs[ins.phys_a], .Round)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Add_I32:
			a := regs[ins.phys_a]
			b := regs[ins.phys_b]
			if a.is_const && b.is_const {
				regs[ins.phys_dst] = raa_const_int(i32(a.i_lo) + i32(b.i_lo))
			} else {
				lo := a.i_lo + b.i_lo
				hi := a.i_hi + b.i_hi
				if lo < i64(min(i32)) || hi > i64(max(i32)) {
					regs[ins.phys_dst] = raa_int_bounds_val(i64(min(i32)), i64(max(i32)))
				} else {
					regs[ins.phys_dst] = raa_int_bounds_val(lo, hi)
				}
			}

		case .Sub_I32:
			a := regs[ins.phys_a]
			b := regs[ins.phys_b]
			if ins.phys_a == ins.phys_b {
				regs[ins.phys_dst] = raa_const_int(0)
			} else if a.is_const && b.is_const {
				regs[ins.phys_dst] = raa_const_int(i32(a.i_lo) - i32(b.i_lo))
			} else {
				lo := a.i_lo - b.i_hi
				hi := a.i_hi - b.i_lo
				if lo < i64(min(i32)) || hi > i64(max(i32)) {
					regs[ins.phys_dst] = raa_int_bounds_val(i64(min(i32)), i64(max(i32)))
				} else {
					regs[ins.phys_dst] = raa_int_bounds_val(lo, hi)
				}
			}

		case .Mul_I32:
			a := regs[ins.phys_a]
			b := regs[ins.phys_b]
			if a.is_const && b.is_const {
				regs[ins.phys_dst] = raa_const_int(i32(a.i_lo) * i32(b.i_lo))
			} else {
				p1 := a.i_lo * b.i_lo
				p2 := a.i_lo * b.i_hi
				p3 := a.i_hi * b.i_lo
				p4 := a.i_hi * b.i_hi
				lo := min(min(p1, p2), min(p3, p4))
				hi := max(max(p1, p2), max(p3, p4))
				if lo < i64(min(i32)) || hi > i64(max(i32)) {
					regs[ins.phys_dst] = raa_int_bounds_val(i64(min(i32)), i64(max(i32)))
				} else {
					regs[ins.phys_dst] = raa_int_bounds_val(lo, hi)
				}
			}

		case .Neg_I32:
			a := regs[ins.phys_a]
			if a.is_const {
				regs[ins.phys_dst] = raa_const_int(-i32(a.i_lo))
			} else if -a.i_hi >= i64(min(i32)) && -a.i_lo <= i64(max(i32)) {
				regs[ins.phys_dst] = raa_int_bounds_val(-a.i_hi, -a.i_lo)
			} else {
				regs[ins.phys_dst] = raa_int_bounds_val(i64(min(i32)), i64(max(i32)))
			}

		case .Abs_I32:
			a := regs[ins.phys_a]
			if a.is_const {
				regs[ins.phys_dst] = raa_const_int(abs(i32(a.i_lo)))
			} else if a.i_lo > i64(min(i32)) {
				if a.i_lo >= 0 {
					regs[ins.phys_dst] = a
				} else if a.i_hi <= 0 {
					regs[ins.phys_dst] = raa_int_bounds_val(-a.i_hi, -a.i_lo)
				} else {
					regs[ins.phys_dst] = raa_int_bounds_val(0, max(-a.i_lo, a.i_hi))
				}
			} else {
				regs[ins.phys_dst] = raa_int_bounds_val(i64(min(i32)), i64(max(i32)))
			}

		case .Idiv_I32:
			a := regs[ins.phys_a]
			b := regs[ins.phys_b]
			if b.i_lo <= 0 && b.i_hi >= 0 {
				st.trap_maybe = true; return false
			}
			if a.i_lo <= i64(min(i32)) && b.i_lo <= -1 && b.i_hi >= -1 {
				st.trap_maybe = true; return false
			}
			if a.is_const && b.is_const {
				regs[ins.phys_dst] = raa_const_int(i32(a.i_lo) / i32(b.i_lo))
			} else {
				st.int_mix_ops += 1
				if st.int_mix_ops > 256 { st.trap_maybe = true; return false }
				q1 := a.i_lo / b.i_lo
				q2 := a.i_lo / b.i_hi
				q3 := a.i_hi / b.i_lo
				q4 := a.i_hi / b.i_hi
				regs[ins.phys_dst] = raa_int_bounds_val(min(min(q1, q2), min(q3, q4)), max(max(q1, q2), max(q3, q4)))
			}

		case .Mod_I32:
			a := regs[ins.phys_a]
			b := regs[ins.phys_b]
			if b.i_lo <= 0 && b.i_hi >= 0 {
				st.trap_maybe = true; return false
			}
			if a.is_const && b.is_const {
				r := i32(0) if i32(b.i_lo) == -1 else i32(a.i_lo) % i32(b.i_lo)
				regs[ins.phys_dst] = raa_const_int(r)
			} else {
				st.int_mix_ops += 1
				if st.int_mix_ops > 256 { st.trap_maybe = true; return false }
				mb := max(abs(b.i_lo), abs(b.i_hi)) - 1
				lo := i64(0) if a.i_lo >= 0 else -mb
				hi := i64(0) if a.i_hi <= 0 else mb
				regs[ins.phys_dst] = raa_int_bounds_val(lo, hi)
			}

		case .And_I32, .Or_I32, .Xor_I32, .Bitshift_I32:
			a := regs[ins.phys_a]
			b := regs[ins.phys_b]
			if a.is_const && b.is_const {
				va := i32(a.i_lo)
				vb := i32(b.i_lo)
				out_i: i32
				#partial switch ins.op {
				case .And_I32:      out_i = va & vb
				case .Or_I32:       out_i = va | vb
				case .Xor_I32:      out_i = va ~ vb
				case .Bitshift_I32: out_i = ps_bitshift_i32(va, vb)
				}
				regs[ins.phys_dst] = raa_const_int(out_i)
			} else {
				st.int_mix_ops += 1
				if st.int_mix_ops > 256 { st.trap_maybe = true; return false }
				regs[ins.phys_dst] = raa_int_bounds_val(i64(min(i32)), i64(max(i32)))
			}

		case .Not_I32:
			a := regs[ins.phys_a]
			if a.is_const {
				regs[ins.phys_dst] = raa_const_int(~i32(a.i_lo))
			} else {
				regs[ins.phys_dst] = raa_int_bounds_val(-a.i_hi - 1, -a.i_lo - 1)
			}

		case .Add_Int_Checked, .Sub_Int_Checked, .Mul_Int_Checked:
			a := regs[ins.phys_a]
			b := regs[ins.phys_b]
			if a.is_const && b.is_const {
				r64: i64
				rf: f64
				#partial switch ins.op {
				case .Add_Int_Checked: r64 = a.i_lo + b.i_lo; rf = f64(r64)
				case .Sub_Int_Checked: r64 = a.i_lo - b.i_lo; rf = f64(r64)
				case .Mul_Int_Checked: r64 = a.i_lo * b.i_lo; rf = f64(a.i_lo) * f64(b.i_lo)
				}
				if r64 >= i64(min(i32)) && r64 <= i64(max(i32)) {
					regs[ins.phys_dst] = raa_const_int(i32(r64))
				} else {
					v, ok := raa_const_real(rf, false)
					if !ok { st.trap_maybe = true; return false }
					regs[ins.phys_dst] = v
				}
			} else {
				lo, hi: i64
				#partial switch ins.op {
				case .Add_Int_Checked:
					lo = a.i_lo + b.i_lo
					hi = a.i_hi + b.i_hi
				case .Sub_Int_Checked:
					lo = a.i_lo - b.i_hi
					hi = a.i_hi - b.i_lo
				case .Mul_Int_Checked:
					p1 := f64(a.i_lo) * f64(b.i_lo)
					p2 := f64(a.i_lo) * f64(b.i_hi)
					p3 := f64(a.i_hi) * f64(b.i_lo)
					p4 := f64(a.i_hi) * f64(b.i_hi)
					flo := min(min(p1, p2), min(p3, p4))
					fhi := max(max(p1, p2), max(p3, p4))
					if flo >= f64(min(i32)) && fhi <= f64(max(i32)) {
						regs[ins.phys_dst] = raa_int_bounds_val(i64(flo), i64(fhi))
					} else {
						regs[ins.phys_dst] = RAA_Val{
							kind            = .Dyn,
							form            = Affine_Form{center = 0.5 * (flo + fhi), rem = 0.5 * (fhi - flo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA},
							lo              = flo,
							hi              = fhi,
							zero_sign_ambig = true,
						}
					}
					continue
				}
				if lo >= i64(min(i32)) && hi <= i64(max(i32)) {
					regs[ins.phys_dst] = raa_int_bounds_val(lo, hi)
				} else {
					flo := f64(lo)
					fhi := f64(hi)
					regs[ins.phys_dst] = RAA_Val{
						kind            = .Dyn,
						form            = Affine_Form{center = 0.5 * (flo + fhi), rem = 0.5 * (fhi - flo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA},
						lo              = flo,
						hi              = fhi,
						zero_sign_ambig = true,
					}
				}
			}

		case .Neg_Int_Checked, .Abs_Int_Checked:
			a := regs[ins.phys_a]
			if a.is_const {
				v := i32(a.i_lo)
				if v == min(i32) {
					rv, _ := raa_const_real(2147483648.0, false)
					regs[ins.phys_dst] = rv
				} else {
					regs[ins.phys_dst] = raa_const_int(-v if ins.op == .Neg_Int_Checked else abs(v))
				}
			} else if a.i_lo > i64(min(i32)) {
				if ins.op == .Neg_Int_Checked {
					regs[ins.phys_dst] = raa_int_bounds_val(-a.i_hi, -a.i_lo)
				} else if a.i_lo >= 0 {
					regs[ins.phys_dst] = a
				} else if a.i_hi <= 0 {
					regs[ins.phys_dst] = raa_int_bounds_val(-a.i_hi, -a.i_lo)
				} else {
					regs[ins.phys_dst] = raa_int_bounds_val(0, max(-a.i_lo, a.i_hi))
				}
			} else {
				regs[ins.phys_dst] = RAA_Val{
					kind            = .Dyn,
					form            = Affine_Form{center = 0.0, rem = 2147483648.0},
					lo              = -2147483648.0,
					hi              = 2147483648.0,
					zero_sign_ambig = true,
				}
			}

		case .Add_F64:
			v, ok := raa_add_f64(regs[ins.phys_a], regs[ins.phys_b])
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Sub_F64:
			v, ok := raa_sub_f64(regs[ins.phys_a], regs[ins.phys_b], ins.phys_a == ins.phys_b)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Mul_F64:
			v, ok := raa_mul_f64(regs[ins.phys_a], regs[ins.phys_b], ins.phys_a == ins.phys_b)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Div_F64:
			v, ok := raa_div_f64(regs[ins.phys_a], regs[ins.phys_b], (ins.flags & SSA_FLAG_CAN_TRAP) != 0)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Neg_F64:
			v, ok := raa_neg_f64(regs[ins.phys_a])
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Abs_F64:
			v, ok := raa_abs_f64(regs[ins.phys_a])
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Sqrt_F64:
			v, ok := raa_sqrt_f64(regs[ins.phys_a])
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Sin_F64:
			a := regs[ins.phys_a]
			if !a.is_const && st.tile_w > 0 && st.tile_h > 0 {
				s4 := math.abs(a.e1) * (f64(RAA_LEAF_TILE - 1) / max(f64(st.tile_w - 1), 1.0)) +
				      math.abs(a.e2) * (f64(RAA_LEAF_TILE - 1) / max(f64(st.tile_h - 1), 1.0))
				if s4 >= 120.0 {
					st.has_4x4_sat_trig = true
					if st.maybe_cnt >= 3 {
						st.bailouts += 1
						st.last_bail_idx = cur_idx
						return false
					}
				}
			}
			v, ok := raa_sin_cos_f64(a, false)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Cos_F64:
			a := regs[ins.phys_a]
			if !a.is_const && st.tile_w > 0 && st.tile_h > 0 {
				s4 := math.abs(a.e1) * (f64(RAA_LEAF_TILE - 1) / max(f64(st.tile_w - 1), 1.0)) +
				      math.abs(a.e2) * (f64(RAA_LEAF_TILE - 1) / max(f64(st.tile_h - 1), 1.0))
				if s4 >= 120.0 {
					st.has_4x4_sat_trig = true
					if st.maybe_cnt >= 3 {
						st.bailouts += 1
						st.last_bail_idx = cur_idx
						return false
					}
				}
			}
			v, ok := raa_sin_cos_f64(a, true)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Atan_F64:
			v, ok := raa_atan_f64(regs[ins.phys_a], regs[ins.phys_b])
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Exp_F64:
			v, ok := raa_exp_f64(regs[ins.phys_a], regs[ins.phys_b])
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Ln_F64:
			v, ok := raa_ln_log_f64(regs[ins.phys_a], false)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Log_F64:
			v, ok := raa_ln_log_f64(regs[ins.phys_a], true)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Eq_I32, .Ne_I32, .Lt_I32, .Le_I32, .Gt_I32, .Ge_I32:
			regs[ins.phys_dst] = raa_cmp_i32(ins.op, regs[ins.phys_a], regs[ins.phys_b], ins.phys_a == ins.phys_b)

		case .Eq_F64, .Ne_F64, .Lt_F64, .Le_F64, .Gt_F64, .Ge_F64:
			v, ok := raa_cmp_f64(ins.op, regs[ins.phys_a], regs[ins.phys_b], ins.phys_a == ins.phys_b)
			if !ok { st.trap_maybe = true; return false }
			regs[ins.phys_dst] = v

		case .Eq_Bool, .Ne_Bool:
			a := regs[ins.phys_a].b_state
			b := regs[ins.phys_b].b_state
			if ins.phys_a == ins.phys_b {
				regs[ins.phys_dst] = raa_const_bool(ins.op == .Eq_Bool)
			} else if a != .Maybe && b != .Maybe {
				eq := (a == b)
				regs[ins.phys_dst] = raa_const_bool(eq if ins.op == .Eq_Bool else !eq)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}

		case .And_Bool:
			a := regs[ins.phys_a].b_state
			b := regs[ins.phys_b].b_state
			if a == .False || b == .False {
				regs[ins.phys_dst] = raa_const_bool(false)
			} else if a == .True && b == .True {
				regs[ins.phys_dst] = raa_const_bool(true)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}

		case .Or_Bool:
			a := regs[ins.phys_a].b_state
			b := regs[ins.phys_b].b_state
			if a == .True || b == .True {
				regs[ins.phys_dst] = raa_const_bool(true)
			} else if a == .False && b == .False {
				regs[ins.phys_dst] = raa_const_bool(false)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}

		case .Xor_Bool:
			a := regs[ins.phys_a].b_state
			b := regs[ins.phys_b].b_state
			if a != .Maybe && b != .Maybe {
				regs[ins.phys_dst] = raa_const_bool(a != b)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}

		case .Not_Bool:
			a := regs[ins.phys_a].b_state
			if a == .True {
				regs[ins.phys_dst] = raa_const_bool(false)
			} else if a == .False {
				regs[ins.phys_dst] = raa_const_bool(true)
			} else {
				regs[ins.phys_dst] = RAA_Val{kind = .Bool, b_state = .Maybe}
			}

		case .Select:
			cond := regs[ins.phys_a].b_state
			if cond == .True {
				st.true_cnt += 1
				regs[ins.phys_dst] = regs[ins.phys_b]
			} else if cond == .False {
				st.false_cnt += 1
				regs[ins.phys_dst] = regs[ins.phys_c]
			} else {
				st.maybe_cnt += 1
				if st.first_maybe_idx < 0 && depth == 0 {
					st.first_maybe_idx = cur_idx
				}
				m, ok := raa_merge_val(regs[ins.phys_b], regs[ins.phys_c])
				if !ok { st.trap_maybe = true; return false }
				regs[ins.phys_dst] = m
			}
			if depth == 0 && plan != nil && plan.has_bail && !st.bail_checked && ins.phys_dst == plan.iter_reg && u32(cur_idx) < plan.tail_if_idx {
				rv := regs[plan.iter_reg]
				if rv.kind == .Int && rv.i_lo < rv.i_hi && (rv.i_lo + i64(plan.rem_inc[cur_idx])) < plan.tail_thresh {
					if raa_check_bail_cannot_collapse(fn, plan, rv, u32(cur_idx), in_x, in_y) {
						st.bailouts += 1
						st.last_bail_idx = cur_idx
						st.bail_cannot_reach_thresh = (rv.i_hi + i64(plan.rem_inc[cur_idx])) < plan.tail_thresh
						return false
					}
					st.bail_checked = true
				}
			}

		case .If_Block:
			cond := regs[ins.phys_a].b_state
			ms := int(ins.extra_start)
			ml := int(ins.extra_len)
			switch cond {
			case .True:
				st.true_cnt += 1
				if ins.imm0 != INVALID_REG {
					if !raa_eval_block(fn, ins.imm0, in_x, in_y, st, plan, depth + 1) {
						return false
					}
				}
				for m_i in 0 ..< ml {
					pd := fn.phys_merge_dst[ms + m_i]
					pt := fn.phys_merge_then[ms + m_i]
					regs[pd] = regs[pt]
				}
			case .False:
				st.false_cnt += 1
				if ins.imm1 != INVALID_REG {
					if !raa_eval_block(fn, ins.imm1, in_x, in_y, st, plan, depth + 1) {
						return false
					}
				}
				for m_i in 0 ..< ml {
					pd := fn.phys_merge_dst[ms + m_i]
					pe := fn.phys_merge_else[ms + m_i]
					regs[pd] = regs[pe]
				}
				if depth == 0 && plan != nil && plan.active && cur_idx < len(plan.if_info) {
					info := plan.if_info[cur_idx]
					if info.skip_target > u32(idx) {
						if !info.has_select {
							st.guard_skips += 1
							idx = int(info.skip_target)
						} else {
							// Inductively test whether {regs[sel_dst_reg], sel_const} stays .False across the Select loop.
							r_hull, ok_h := raa_hull_with_const(regs[info.sel_dst_reg], info.sel_const)
							if ok_h {
								regs_test: [64]RAA_Val
								m := info.reads_mask
								for m != 0 {
									r := intrinsics.count_trailing_zeros(m)
									m &= m - 1
									regs_test[r] = regs[r]
								}
								regs_test[info.sel_dst_reg] = r_hull
								sel_safe := raa_eval_pure_slice(fn, int(info.sel_start), int(info.sel_idx), regs_test[:])
								guard_ok := sel_safe && raa_eval_pure_slice(fn, int(info.guard_start), int(info.guard_end), regs_test[:])
								if guard_ok && regs_test[ins.phys_a].b_state == .False {
									regs[info.sel_dst_reg] = r_hull
									st.guard_skips += 1
									idx = int(info.skip_target)
								}
							}
						}
					}
				}
			case .Maybe:
				st.maybe_cnt += 1
				if st.first_maybe_idx < 0 && depth == 0 {
					st.first_maybe_idx = cur_idx
				}
				if ins.imm0 != INVALID_REG {
					if !raa_eval_block(fn, ins.imm0, in_x, in_y, st, plan, depth + 1) {
						return false
					}
				}
				if ins.imm1 != INVALID_REG {
					if !raa_eval_block(fn, ins.imm1, in_x, in_y, st, plan, depth + 1) {
						return false
					}
				}
				for m_i in 0 ..< ml {
					pd := fn.phys_merge_dst[ms + m_i]
					pt := fn.phys_merge_then[ms + m_i]
					pe := fn.phys_merge_else[ms + m_i]
					m, ok := raa_merge_val(regs[pt], regs[pe])
					if !ok { st.trap_maybe = true; return false }
					regs[pd] = m
				}
				if depth == 0 && plan != nil && plan.has_bail && !st.bail_checked && u32(cur_idx) < plan.tail_if_idx {
					rv := regs[plan.iter_reg]
					if rv.kind == .Int && rv.i_lo < rv.i_hi && (rv.i_lo + i64(plan.rem_inc[cur_idx])) < plan.tail_thresh {
						if raa_check_bail_cannot_collapse(fn, plan, rv, u32(cur_idx), in_x, in_y) {
							st.bailouts += 1
							st.last_bail_idx = cur_idx
							st.bail_cannot_reach_thresh = (rv.i_hi + i64(plan.rem_inc[cur_idx])) < plan.tail_thresh
							return false
						}
						st.bail_checked = true
					}
				}
			}

		case .Trap:
			st.trap_maybe = true
			return false

		case .Output_Store:
			ch := int(ins.imm0)
			v := regs[ins.phys_a]
			if v.kind == .Bool || v.kind == .Dyn {
				// Dynamic type could be Bool -> Type_Mismatch; bail out safely
				st.trap_maybe = true
				return false
			}
			if !ps_is_finite(v.lo) || !ps_is_finite(v.hi) {
				st.trap_maybe = true
				return false
			}
			if fn.clamp_inputs && 2*ch + 1 < len(fn.range) {
				rlo := fn.range[2 * ch]
				rhi := fn.range[2*ch + 1]
				if v.hi < rlo {
					c, ok := raa_const_real(rlo, false)
					if !ok { st.trap_maybe = true; return false }
					v = c
				} else if v.lo > rhi {
					c, ok := raa_const_real(rhi, false)
					if !ok { st.trap_maybe = true; return false }
					v = c
				} else if v.lo == rlo && v.hi == rlo && !v.zero_sign_ambig {
					c, _ := raa_const_real(rlo, false)
					v = c
				} else if v.lo == rhi && v.hi == rhi && !v.zero_sign_ambig {
					c, _ := raa_const_real(rhi, false)
					v = c
				}
			}
			st.outs[ch] = v
			st.out_set[ch] = true

		case .Dyn_Add, .Dyn_Sub, .Dyn_Mul, .Dyn_Div, .Dyn_Neg, .Dyn_Abs,
		     .Dyn_Floor, .Dyn_Ceil, .Dyn_Round, .Dyn_Trunc, .Dyn_Cvi, .Dyn_Cvr,
		     .Dyn_Idiv, .Dyn_Mod, .Dyn_And, .Dyn_Or, .Dyn_Xor, .Dyn_Not,
		     .Dyn_Bitshift, .Dyn_Sqrt, .Dyn_Sin, .Dyn_Cos, .Dyn_Atan, .Dyn_Exp,
		     .Dyn_Ln, .Dyn_Log, .Dyn_Eq, .Dyn_Ne, .Dyn_Lt, .Dyn_Le, .Dyn_Gt, .Dyn_Ge,
		     .Dyn_Check_Bool, .Dyn_Index, .Dyn_Roll:
			// Dynamic ops indicate ambiguous runtime types or non-const shuffles that may trap;
			// bail out to exact per-pixel evaluator.
			st.trap_maybe = true
			return false
		}
	}
	return true
}

@(private)
raa_tile_input_pair :: #force_inline proc "contextless" (
	fn: ^Compiled_Function,
	box: RAA_Affine_Box,
	px0, py0, tw, th: int,
) -> (in_x, in_y: RAA_Val, ok: bool) {
	u_mid := f64(px0) + 0.5 * f64(tw - 1)
	v_mid := f64(py0) + 0.5 * f64(th - 1)
	hu := 0.5 * f64(tw - 1)
	hv := 0.5 * f64(th - 1)

	make_axis :: proc "contextless" (base, ddx, ddy, u_mid, v_mid, hu, hv: f64, do_clamp: bool, d_lo, d_hi: f64) -> (RAA_Val, bool) {
		if hu == 0.0 && hv == 0.0 {
			val := base + u_mid * ddx + v_mid * ddy
			if !ps_is_finite(val) {
				return {}, false
			}
			ambig := false
			if do_clamp {
				if val < d_lo {
					val = d_lo
				} else if val > d_hi {
					val = d_hi
				}
			}
			return raa_const_real(val, ambig)
		}

		c := base + u_mid * ddx + v_mid * ddy
		e1 := hu * ddx
		e2 := hv * ddy
		err := raa_err_ulp(base) + raa_err_ulp(u_mid * ddx) + raa_err_ulp(v_mid * ddy) +
			raa_err_ulp(base + u_mid * ddx) + raa_err_ulp(c) + raa_err_ulp(e1) + raa_err_ulp(e2)
		rem := err * (1.0 + RAA_EPS_WIDE) + RAA_ETA

		// Exact corner bounds for linear mapping over [u0..u1] x [v0..v1]
		u0 := u_mid - hu
		u1 := u_mid + hu
		v0 := v_mid - hv
		v1 := v_mid + hv
		c00 := base + u0 * ddx + v0 * ddy
		c10 := base + u1 * ddx + v0 * ddy
		c01 := base + u0 * ddx + v1 * ddy
		c11 := base + u1 * ddx + v1 * ddy
		op_lo := raa_bump_down(min(min(c00, c10), min(c01, c11)))
		op_hi := raa_bump_up(max(max(c00, c10), max(c01, c11)))
		if !ps_is_finite(op_lo) || !ps_is_finite(op_hi) {
			return {}, false
		}

		if do_clamp {
			if op_hi < d_lo {
				return raa_const_real(d_lo, false)
			}
			if op_lo > d_hi {
				return raa_const_real(d_hi, false)
			}
			if op_lo >= d_lo && op_hi <= d_hi {
				// Strictly inside domain: keep exact correlated affine form!
				ambig := (op_lo == 0.0 && d_lo == 0.0) || (op_hi == 0.0 && d_hi == 0.0)
				res := RAA_Val{
					kind            = .Real,
					form            = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
					zero_sign_ambig = ambig || (op_lo <= 0.0 && op_hi >= 0.0),
				}
				if !raa_sync_bounds(&res, op_lo, op_hi) {
					return {}, false
				}
				return res, true
			}
			// Partially outside domain: tighten interval conservatively.
			cl_lo := max(op_lo, d_lo)
			cl_hi := min(op_hi, d_hi)
			mid := 0.5 * (cl_lo + cl_hi)
			half := 0.5 * (cl_hi - cl_lo) * (1.0 + RAA_EPS_WIDE) + RAA_ETA
			res := RAA_Val{
				kind            = .Real,
				form            = Affine_Form{center = mid, rem = half},
				zero_sign_ambig = (cl_lo <= 0.0 && cl_hi >= 0.0),
			}
			if !raa_sync_bounds(&res, cl_lo, cl_hi) {
				return {}, false
			}
			return res, true
		}

		res := RAA_Val{
			kind            = .Real,
			form            = Affine_Form{center = c, e1 = e1, e2 = e2, rem = rem},
			zero_sign_ambig = (op_lo <= 0.0 && op_hi >= 0.0),
		}
		if !raa_sync_bounds(&res, op_lo, op_hi) {
			return {}, false
		}
		return res, true
	}

	d0_lo := fn.domain[0] if fn.clamp_inputs && len(fn.domain) >= 2 else 0.0
	d0_hi := fn.domain[1] if fn.clamp_inputs && len(fn.domain) >= 2 else 0.0
	d1_lo := fn.domain[2] if fn.clamp_inputs && len(fn.domain) >= 4 else 0.0
	d1_hi := fn.domain[3] if fn.clamp_inputs && len(fn.domain) >= 4 else 0.0

	x, ok_x := make_axis(box.x0, box.dx_x, box.dy_x, u_mid, v_mid, hu, hv, fn.clamp_inputs, d0_lo, d0_hi)
	if !ok_x {
		return {}, {}, false
	}
	y, ok_y := make_axis(box.y0, box.dx_y, box.dy_y, u_mid, v_mid, hu, hv, fn.clamp_inputs, d1_lo, d1_hi)
	if !ok_y {
		return {}, {}, false
	}
	return x, y, true
}

// raa_is_prunable detects statically whether `fn` can benefit from RAA quadtree pruning.
// Chaotic integer/bitops kernels without conditional control flow (e.g. `enigma`) or pure
// continuous straight-line functions are skipped cleanly with near-zero overhead.
raa_is_prunable :: proc(fn: ^Compiled_Function) -> bool {
	if fn == nil || fn.num_inputs != 2 || fn.num_outputs <= 0 || len(fn.blocks) == 0 {
		return false
	}
	// When the ARM64 JIT has rolled a huge unrolled function (>= 10k SSA ops) into a compact
	// L1-hot loop (<= 8 KiB) with early-exit/cycle detection, direct JIT execution is 10x+ faster than RAA.
	if fn.jit.active && fn.jit.code_len > 0 && fn.jit.code_len <= 8192 && fn.opt_instr_count >= 10_000 {
		return false
	}
	has_branch := len(fn.blocks) > 1
	has_select := false
	has_quantize := false
	has_int_mix := false
	int_mix_count := 0
	trig_count := 0

	for &ins in fn.instrs {
		if (ins.flags & SSA_FLAG_DEAD) != 0 || ins.op == .Nop {
			continue
		}
		#partial switch ins.op {
		case .If_Block:
			has_branch = true
		case .Select:
			has_select = true
		case .Sin_F64, .Cos_F64:
			trig_count += 1
			// Iterated high-frequency trig traps (e.g. firmamento with 19k sin ops) saturate
			// interval arithmetic on every sub-tile; bypass RAA directly to native JIT.
			if trig_count >= 128 {
				return false
			}
		case .Cvi_Real, .Trunc_Real, .Floor_Real, .Ceil_Real, .Round_Real:
			has_quantize = true
		case .Idiv_I32, .Mod_I32, .And_I32, .Or_I32, .Xor_I32, .Bitshift_I32,
		     .Dyn_Idiv, .Dyn_Mod, .Dyn_And, .Dyn_Or, .Dyn_Xor, .Dyn_Bitshift:
			has_int_mix = true
			int_mix_count += 1
			// Early bailout on large chaotic straight-line integer crypto kernels (e.g. enigma).
			if !has_branch && !has_select && int_mix_count >= 16 {
				return false
			}
		}
	}

	if has_int_mix && !has_branch && !has_select {
		return false
	}
	if int_mix_count > 64 && !has_branch {
		return false
	}
	return has_branch || has_select || has_quantize || fn.clamp_inputs
}

@(private)
raa_tile_is_const_output :: proc "contextless" (fn: ^Compiled_Function, st: ^RAA_Worker_State) -> bool {
	if st.trap_maybe {
		return false
	}
	k := fn.num_outputs
	for ch in 0 ..< k {
		if !st.out_set[ch] {
			return false
		}
		ov := st.outs[ch]
		if ov.kind != .Real || !ov.is_const {
			return false
		}
		if ov.center == 0.0 && ov.zero_sign_ambig {
			return false
		}
	}
	return true
}

@(private)
raa_eval_leaf_tile :: proc(
	fn: ^Compiled_Function,
	box: RAA_Affine_Box,
	px0, py0, tw, th, width: int,
	outputs: []f64,
	scratch: ^Eval_Scratch,
	st: ^RAA_Worker_State,
	lane_errors: []Eval_Error,
	first_err: ^Eval_Error,
) -> Eval_Error {
	m := fn.num_inputs
	k := fn.num_outputs
	cnt := tw * th

	in_buf: [RAA_LEAF_TILE * RAA_LEAF_TILE * 2]f64
	out_buf: [RAA_LEAF_TILE * RAA_LEAF_TILE * 8]f64
	err_buf: [RAA_LEAF_TILE * RAA_LEAF_TILE]Eval_Error
	in_dyn: []f64
	out_dyn: []f64
	err_dyn: []Eval_Error

	inp := in_buf[:cnt * m] if cnt * m <= len(in_buf) else (st.leaf_in[:cnt * m] if st != nil && cnt * m <= len(st.leaf_in) else nil)
	outp := out_buf[:cnt * k] if cnt * k <= len(out_buf) else (st.leaf_out[:cnt * k] if st != nil && cnt * k <= len(st.leaf_out) else nil)
	if inp == nil {
		in_dyn = make([]f64, cnt * m)
		inp = in_dyn
	}
	if outp == nil {
		out_dyn = make([]f64, cnt * k)
		outp = out_dyn
	}
	var_errs: []Eval_Error = nil
	if lane_errors != nil {
		if cnt <= len(err_buf) {
			var_errs = err_buf[:cnt]
		} else if st != nil && cnt <= len(st.leaf_errs) {
			var_errs = st.leaf_errs[:cnt]
		} else {
			err_dyn = make([]Eval_Error, cnt)
			var_errs = err_dyn
		}
	}
	defer {
		if len(in_dyn) > 0 { delete(in_dyn) }
		if len(out_dyn) > 0 { delete(out_dyn) }
		if len(err_dyn) > 0 { delete(err_dyn) }
	}

	idx := 0
	for r in 0 ..< th {
		fy := f64(py0 + r)
		for c in 0 ..< tw {
			fx := f64(px0 + c)
			inp[idx*m + 0] = box.x0 + fx * box.dx_x + fy * box.dy_x
			inp[idx*m + 1] = box.y0 + fx * box.dx_y + fy * box.dy_y
			idx += 1
		}
	}

	err := raa_eval_batch_fast(fn, inp, outp, scratch, var_errs)
	if err != .None && first_err^ == .None {
		first_err^ = err
	}
	if err != .None && lane_errors == nil {
		return err
	}

	idx = 0
	for r in 0 ..< th {
		py := py0 + r
		for c in 0 ..< tw {
			px := px0 + c
			copy(outputs[(py*width + px)*k : (py*width + px + 1)*k], outp[idx*k : (idx + 1)*k])
			if lane_errors != nil {
				lane_errors[py*width + px] = var_errs[idx]
			}
			idx += 1
		}
	}
	return .None if lane_errors != nil else err
}

@(private)
raa_fill_const_tile :: proc(
	fn: ^Compiled_Function,
	box: RAA_Affine_Box,
	px0, py0, tw, th, width: int,
	outputs: []f64,
	scratch: ^Eval_Scratch,
	lane_errors: []Eval_Error,
	first_err: ^Eval_Error,
) -> (ok: bool, err: Eval_Error) {
	m := fn.num_inputs
	k := fn.num_outputs

	c_in_buf: [8]f64
	c_out_buf: [16]f64
	c_in_dyn: []f64
	c_out_dyn: []f64
	c_in := c_in_buf[:m] if m <= len(c_in_buf) else nil
	c_out := c_out_buf[:k] if k <= len(c_out_buf) else nil
	if c_in == nil {
		c_in_dyn = make([]f64, m)
		c_in = c_in_dyn
	}
	if c_out == nil {
		c_out_dyn = make([]f64, k)
		c_out = c_out_dyn
	}
	defer {
		if len(c_in_dyn) > 0 { delete(c_in_dyn) }
		if len(c_out_dyn) > 0 { delete(c_out_dyn) }
	}

	fx := f64(px0 + tw / 2)
	fy := f64(py0 + th / 2)
	c_in[0] = box.x0 + fx * box.dx_x + fy * box.dy_x
	c_in[1] = box.y0 + fx * box.dx_y + fy * box.dy_y

	c_err: [1]Eval_Error
	e := raa_eval_batch_fast(fn, c_in, c_out, scratch, c_err[:])
	if e != .None || c_err[0] != .None {
		// Defense in depth: never collapse a tile if single-sample eval encountered an error
		return false, .None
	}

	for r in 0 ..< th {
		row_base := ((py0 + r) * width + px0) * k
		for c in 0 ..< tw {
			copy(outputs[row_base + c*k : row_base + (c + 1)*k], c_out)
			if lane_errors != nil {
				lane_errors[(py0 + r)*width + (px0 + c)] = .None
			}
		}
	}
	_ = first_err
	return true, .None
}

@(private)
raa_check_bail_cannot_collapse :: proc(
	fn: ^Compiled_Function,
	plan: ^RAA_Plan,
	rv: RAA_Val,
	cur_idx: u32,
	in_x, in_y: RAA_Val,
) -> bool {
	hi_bound := min(rv.i_hi + i64(plan.rem_inc[cur_idx]), plan.tail_thresh - 1)
	if hi_bound <= rv.i_lo {
		return false
	}
	regs_buf: [64]RAA_Val
	outs_buf: [16]RAA_Val
	out_set_buf: [16]bool
	out_dyn: []RAA_Val
	set_dyn: []bool
	k := fn.num_outputs
	outs := outs_buf[:k] if k <= len(outs_buf) else nil
	out_set := out_set_buf[:k] if k <= len(out_set_buf) else nil
	if outs == nil { out_dyn = make([]RAA_Val, k); outs = out_dyn }
	if out_set == nil { set_dyn = make([]bool, k); out_set = set_dyn }
	defer {
		if len(out_dyn) > 0 { delete(out_dyn) }
		if len(set_dyn) > 0 { delete(set_dyn) }
	}

	tmp_st := RAA_Worker_State{
		regs    = regs_buf[:],
		outs    = outs,
		out_set = out_set,
	}
	regs_buf[plan.iter_reg] = raa_int_bounds_val(rv.i_lo, hi_bound)
	if !raa_eval_block(fn, plan.tail_else_id, in_x, in_y, &tmp_st, nil, 1) || tmp_st.trap_maybe {
		return false
	}
	t_if := &fn.instrs[plan.tail_if_idx]
	ms := int(t_if.extra_start)
	ml := int(t_if.extra_len)
	for m_i in 0 ..< ml {
		pd := fn.phys_merge_dst[ms + m_i]
		pe := fn.phys_merge_else[ms + m_i]
		regs_buf[pd] = regs_buf[pe]
	}
	b0 := fn.blocks[0]
	b0_end := int(b0.instr_start + b0.instr_len)
	for i in int(plan.tail_if_idx) + 1 ..< b0_end {
		oins := &fn.instrs[i]
		if (oins.flags & SSA_FLAG_DEAD) != 0 || oins.op != .Output_Store { continue }
		ch := int(oins.imm0)
		v := regs_buf[oins.phys_a]
		if v.kind == .Bool || v.kind == .Dyn || !ps_is_finite(v.lo) || !ps_is_finite(v.hi) {
			return false
		}
		if fn.clamp_inputs && 2*ch + 1 < len(fn.range) {
			rlo := fn.range[2 * ch]
			rhi := fn.range[2*ch + 1]
			if v.hi <= rlo || v.lo >= rhi {
				return false
			}
		}
		outs[ch] = v
		out_set[ch] = true
	}
	return !raa_tile_is_const_output(fn, &tmp_st)
}

@(private)
raa_process_tile :: proc(
	fn: ^Compiled_Function,
	box: RAA_Affine_Box,
	px0, py0, tw, th, width: int,
	outputs: []f64,
	scratch: ^Eval_Scratch,
	st: ^RAA_Worker_State,
	plan: ^RAA_Plan,
	lane_errors: []Eval_Error,
	first_err: ^Eval_Error,
	stats: ^RAA_Stats,
	no_prune_streak: int = 0,
	prev_maybe_cnt: int = -1,
	prev_first_maybe: int = -1,
	prev_bail_idx: int = -1,
) -> Eval_Error {
	if tw <= 0 || th <= 0 {
		return .None
	}

	next_streak := 0
	cur_maybe_cnt := -1
	cur_first_maybe := -1
	cur_bail_idx := -1

	// Only pay RAA overhead when tile has > 1 pixel; attempt O(1) constant collapse.
	if tw * th > 1 {
		in_x, in_y, ok_in := raa_tile_input_pair(fn, box, px0, py0, tw, th)
		if ok_in {
			st.trap_maybe = false
			st.bail_checked = false
			st.int_mix_ops = 0
			st.guard_skips = 0
			st.bailouts = 0
			st.tile_w = tw
			st.tile_h = th
			st.true_cnt = 0
			st.false_cnt = 0
			st.maybe_cnt = 0
			st.first_maybe_idx = -1
			st.last_bail_idx = -1
			st.has_4x4_sat_trig = false
			st.bail_cannot_reach_thresh = false
			for ch in 0 ..< fn.num_outputs {
				st.out_set[ch] = false
			}
			eval_ok := raa_eval_block(fn, 0, in_x, in_y, st, plan, 0)
			if stats != nil {
				stats.guard_skips += st.guard_skips
				stats.bailouts += st.bailouts
			}
			if eval_ok && raa_tile_is_const_output(fn, st) {
				filled, ferr := raa_fill_const_tile(fn, box, px0, py0, tw, th, width, outputs, scratch, lane_errors, first_err)
				if filled {
					if stats != nil {
						stats.collapsed_tiles += 1
						stats.collapsed_pixels += tw * th
					}
					return ferr
				}
			}

			cur_maybe_cnt = st.maybe_cnt
			cur_first_maybe = st.first_maybe_idx
			cur_bail_idx = st.last_bail_idx

			// Early bail when consecutive quadtree depths make zero pruning progress (or high-freq trig saturates all sub-tiles).
			no_progress := false
			if st.bailouts > 0 && prev_bail_idx >= 0 && cur_bail_idx <= prev_bail_idx &&
			   cur_maybe_cnt >= prev_maybe_cnt && (cur_first_maybe >= 0 && (prev_first_maybe < 0 || cur_first_maybe <= prev_first_maybe)) {
				no_progress = true
			} else if eval_ok && prev_maybe_cnt > 0 && cur_maybe_cnt >= prev_maybe_cnt &&
			          (prev_first_maybe < 0 || (cur_first_maybe >= 0 && cur_first_maybe <= prev_first_maybe)) {
				no_progress = true
			}
			if no_progress {
				next_streak = no_prune_streak + 1
			}

			early_bail := (st.has_4x4_sat_trig && st.bailouts > 0) ||
			              (st.bail_cannot_reach_thresh && st.has_4x4_sat_trig && st.bailouts > 0 && next_streak >= 1 && tw <= 16 && th <= 16)
			if early_bail {
				if stats != nil {
					stats.leaf_tiles += 1
					stats.evaluated_pixels += tw * th
				}
				return raa_eval_leaf_tile(fn, box, px0, py0, tw, th, width, outputs, scratch, st, lane_errors, first_err)
			}
		}
	}

	if tw <= RAA_LEAF_TILE && th <= RAA_LEAF_TILE {
		if stats != nil {
			stats.leaf_tiles += 1
			stats.evaluated_pixels += tw * th
		}
		return raa_eval_leaf_tile(fn, box, px0, py0, tw, th, width, outputs, scratch, st, lane_errors, first_err)
	}

	// Subdivide quadtree cleanly (`32 -> 16 -> 8 -> 4`), handling non-multiple edge tiles.
	mx := tw / 2 if tw > RAA_LEAF_TILE else tw
	my := th / 2 if th > RAA_LEAF_TILE else th
	sub_boxes := [4][4]int{
		{px0, py0, mx, my},
		{px0 + mx, py0, tw - mx, my},
		{px0, py0 + my, mx, th - my},
		{px0 + mx, py0 + my, tw - mx, th - my},
	}
	for sb in sub_boxes {
		if sb[2] <= 0 || sb[3] <= 0 {
			continue
		}
		err := raa_process_tile(fn, box, sb[0], sb[1], sb[2], sb[3], width, outputs, scratch, st, plan, lane_errors, first_err, stats,
			next_streak, cur_maybe_cnt, cur_first_maybe, cur_bail_idx)
		if err != .None && lane_errors == nil {
			return err
		}
	}
	return .None
}

@(private)
raa_eval_direct_band :: proc(
	fn: ^Compiled_Function,
	box: RAA_Affine_Box,
	y_start, y_end, width: int,
	outputs: []f64,
	scratch: ^Eval_Scratch,
	lane_errors: []Eval_Error,
	first_err: ^Eval_Error,
) -> Eval_Error {
	m := fn.num_inputs
	k := fn.num_outputs
	row_in := make([]f64, width * m)
	defer delete(row_in)

	for py in y_start ..< y_end {
		fy := f64(py)
		for px in 0 ..< width {
			fx := f64(px)
			row_in[px*m + 0] = box.x0 + fx * box.dx_x + fy * box.dy_x
			row_in[px*m + 1] = box.y0 + fx * box.dx_y + fy * box.dy_y
		}
		out_row := outputs[py*width*k : (py + 1)*width*k]
		err_row := lane_errors[py*width : (py + 1)*width] if lane_errors != nil else nil
		err := raa_eval_batch_fast(fn, row_in, out_row, scratch, err_row)
		if err != .None {
			if first_err^ == .None {
				first_err^ = err
			}
			if lane_errors == nil {
				return err
			}
		}
	}
	return .None
}

// raa_eval_batch_fast dispatches to jit_eval_batch directly with the worker's
// pre-allocated Eval_Scratch, avoiding per-tile eval_scratch_init instruction scans.
@(private)
raa_eval_batch_fast :: #force_inline proc(
	fn: ^Compiled_Function,
	inputs: []f64,
	outputs: []f64,
	scratch: ^Eval_Scratch,
	lane_errors: []Eval_Error,
) -> Eval_Error {
	if fn.feistel.active {
		return feistel_eval_batch(fn, inputs, outputs, lane_errors)
	}
	if fn.escape_loop.active {
		return escape_loop_eval_batch(fn, inputs, outputs, lane_errors)
	}
	if fn.jit.active && scratch != nil {
		return jit_eval_batch(fn, inputs, outputs, scratch.jit_regs, lane_errors)
	}
	return eval_batch(fn, inputs, outputs, scratch, lane_errors)
}

@(private)
raa_eval_band :: proc(
	fn: ^Compiled_Function,
	box: RAA_Affine_Box,
	y_start, y_end, width: int,
	outputs: []f64,
	scratch: ^Eval_Scratch,
	plan: ^RAA_Plan,
	lane_errors: []Eval_Error,
	use_raa: bool,
	stats: ^RAA_Stats,
) -> Eval_Error {
	first_err: Eval_Error = .None
	if !use_raa {
		err := raa_eval_direct_band(fn, box, y_start, y_end, width, outputs, scratch, lane_errors, &first_err)
		if stats != nil {
			n_px := (y_end - y_start) * width
			stats.total_pixels += n_px
			stats.evaluated_pixels += n_px
			stats.skipped_raa = true
		}
		return first_err if first_err != .None else err
	}

	max_leaf_px := RAA_ROOT_TILE * RAA_ROOT_TILE
	st := RAA_Worker_State{
		regs      = make([]RAA_Val, max(int(fn.num_phys_regs), 1)),
		outs      = make([]RAA_Val, fn.num_outputs),
		out_set   = make([]bool, fn.num_outputs),
		leaf_in   = make([]f64, max_leaf_px * fn.num_inputs),
		leaf_out  = make([]f64, max_leaf_px * fn.num_outputs),
		leaf_errs = make([]Eval_Error, max_leaf_px) if lane_errors != nil else nil,
	}
	defer {
		delete(st.regs)
		delete(st.outs)
		delete(st.out_set)
		delete(st.leaf_in)
		delete(st.leaf_out)
		if st.leaf_errs != nil { delete(st.leaf_errs) }
	}

	py := y_start
	for py < y_end {
		th := min(RAA_ROOT_TILE, y_end - py)
		px := 0
		for px < width {
			tw := min(RAA_ROOT_TILE, width - px)
			err := raa_process_tile(fn, box, px, py, tw, th, width, outputs, scratch, &st, plan, lane_errors, &first_err, stats)
			if err != .None && lane_errors == nil {
				return err
			}
			px += tw
		}
		py += th
	}
	if stats != nil {
		stats.total_pixels += (y_end - y_start) * width
	}
	return first_err
}

@(private)
RAA_Shared_Work :: struct {
	fn:          ^Compiled_Function,
	box:         RAA_Affine_Box,
	width:       int,
	height:      int,
	root_tile:   int,
	tiles_x:     int,
	total_tiles: int,
	row_chunks:  int,
	next_item:   int,
	outputs:     []f64,
	plan:        ^RAA_Plan,
	lane_errors: []Eval_Error,
	use_raa:     bool,
}

@(private)
RAA_Thread_Ctx :: struct {
	shared: ^RAA_Shared_Work,
	stats:  RAA_Stats,
	err:    Eval_Error,
}

@(private)
raa_worker_proc :: proc(t: ^thread.Thread) {
	w := (^RAA_Thread_Ctx)(t.data)
	sh := w.shared
	sc: Eval_Scratch
	eval_scratch_init(&sc, sh.fn)
	defer eval_scratch_destroy(&sc)

	first_err: Eval_Error = .None
	if !sh.use_raa {
		m := sh.fn.num_inputs
		k := sh.fn.num_outputs
		row_in := make([]f64, sh.width * m)
		defer delete(row_in)
		for {
			chunk := intrinsics.atomic_add(&sh.next_item, 1)
			if chunk >= sh.row_chunks {
				break
			}
			y0 := chunk * 4
			y1 := min(sh.height, y0 + 4)
			for py in y0 ..< y1 {
				fy := f64(py)
				for px in 0 ..< sh.width {
					fx := f64(px)
					row_in[px*m + 0] = sh.box.x0 + fx * sh.box.dx_x + fy * sh.box.dy_x
					row_in[px*m + 1] = sh.box.y0 + fx * sh.box.dx_y + fy * sh.box.dy_y
				}
				out_row := sh.outputs[py*sh.width*k : (py + 1)*sh.width*k]
				err_row := sh.lane_errors[py*sh.width : (py + 1)*sh.width] if sh.lane_errors != nil else nil
				err := raa_eval_batch_fast(sh.fn, row_in, out_row, &sc, err_row)
				if err != .None {
					if first_err == .None { first_err = err }
					if sh.lane_errors == nil {
						w.err = first_err
						return
					}
				}
			}
			w.stats.total_pixels += (y1 - y0) * sh.width
			w.stats.evaluated_pixels += (y1 - y0) * sh.width
			w.stats.skipped_raa = true
		}
		w.err = first_err
		return
	}

	max_leaf_px := sh.root_tile * sh.root_tile
	st := RAA_Worker_State{
		regs      = make([]RAA_Val, max(int(sh.fn.num_phys_regs), 1)),
		outs      = make([]RAA_Val, sh.fn.num_outputs),
		out_set   = make([]bool, sh.fn.num_outputs),
		leaf_in   = make([]f64, max_leaf_px * sh.fn.num_inputs),
		leaf_out  = make([]f64, max_leaf_px * sh.fn.num_outputs),
		leaf_errs = make([]Eval_Error, max_leaf_px) if sh.lane_errors != nil else nil,
	}
	defer {
		delete(st.regs)
		delete(st.outs)
		delete(st.out_set)
		delete(st.leaf_in)
		delete(st.leaf_out)
		if st.leaf_errs != nil { delete(st.leaf_errs) }
	}

	for {
		tidx := intrinsics.atomic_add(&sh.next_item, 1)
		if tidx >= sh.total_tiles {
			break
		}
		ty := tidx / sh.tiles_x
		tx := tidx % sh.tiles_x
		px := tx * sh.root_tile
		py := ty * sh.root_tile
		tw := min(sh.root_tile, sh.width - px)
		th := min(sh.root_tile, sh.height - py)
		err := raa_process_tile(sh.fn, sh.box, px, py, tw, th, sh.width, sh.outputs, &sc, &st, sh.plan, sh.lane_errors, &first_err, &w.stats)
		w.stats.total_pixels += tw * th
		if err != .None && sh.lane_errors == nil {
			w.err = err
			return
		}
	}
	w.err = first_err
}

// eval_grid_raa evaluates `fn` across a `width x height` 2D grid defined by affine `box`
// using hierarchical Reduced Affine Arithmetic (`32x32 -> 16x16 -> 8x8 -> 4x4`) tile pruning.
// Unresolved leaf tiles dispatch cleanly via `eval_batch` (which calls `jit_eval_batch` when active).
// When `fn` is statically chaotic/non-prunable (e.g. `enigma`), RAA is bypassed with zero overhead.
eval_grid_raa :: proc(
	fn: ^Compiled_Function,
	box: RAA_Affine_Box,
	width, height: int,
	outputs: []f64,
	scratch: ^Eval_Scratch = nil,
	lane_errors: []Eval_Error = nil,
	stats: ^RAA_Stats = nil,
	num_threads: int = 1,
) -> Eval_Error {
	if fn == nil || fn.num_inputs <= 0 || fn.num_outputs <= 0 || (!fn.feistel.active && !fn.escape_loop.active && len(fn.blocks) == 0) {
		return .Invalid_Function
	}
	if width < 0 || height < 0 {
		return .Invalid_Arg_Count
	}
	total_pixels := width * height
	if len(outputs) != total_pixels * fn.num_outputs {
		return .Invalid_Arg_Count
	}
	if lane_errors != nil && len(lane_errors) != total_pixels {
		return .Invalid_Arg_Count
	}
	if stats != nil {
		stats^ = {}
	}
	if total_pixels == 0 {
		return .None
	}

	if fn.num_inputs != 2 {
		return .Invalid_Arg_Count
	}

	use_raa := raa_is_prunable(fn)
	plan: RAA_Plan
	if use_raa {
		plan = raa_build_plan(fn)
	}
	defer raa_destroy_plan(&plan)

	root_tile := RAA_ROOT_TILE
	tiles_x := (width + root_tile - 1) / root_tile
	tiles_y := (height + root_tile - 1) / root_tile
	total_tiles := tiles_x * tiles_y
	if use_raa && num_threads > 1 && total_tiles < num_threads * 4 {
		root_tile = 16
		tiles_x = (width + root_tile - 1) / root_tile
		tiles_y = (height + root_tile - 1) / root_tile
		total_tiles = tiles_x * tiles_y
	}
	row_chunks := (height + 3) / 4
	max_items := total_tiles if use_raa else row_chunks
	eff_threads := min(max(num_threads, 1), max_items)

	if eff_threads <= 1 {
		local_sc: Eval_Scratch
		eff_sc := scratch
		if eff_sc == nil {
			eval_scratch_init(&local_sc, fn)
			eff_sc = &local_sc
		} else {
			eval_scratch_init(eff_sc, fn)
		}
		defer if scratch == nil {
			eval_scratch_destroy(&local_sc)
		}
		return raa_eval_band(fn, box, 0, height, width, outputs, eff_sc, &plan, lane_errors, use_raa, stats)
	}

	shared := RAA_Shared_Work{
		fn          = fn,
		box         = box,
		width       = width,
		height      = height,
		root_tile   = root_tile,
		tiles_x     = tiles_x,
		total_tiles = total_tiles,
		row_chunks  = row_chunks,
		outputs     = outputs,
		plan        = &plan,
		lane_errors = lane_errors,
		use_raa     = use_raa,
	}

	workers := make([]RAA_Thread_Ctx, eff_threads)
	threads := make([]^thread.Thread, eff_threads)
	defer {
		delete(workers)
		delete(threads)
	}

	for ti in 0 ..< eff_threads {
		workers[ti] = RAA_Thread_Ctx{shared = &shared}
		threads[ti] = thread.create(raa_worker_proc)
		threads[ti].data = &workers[ti]
		thread.start(threads[ti])
	}

	first_err: Eval_Error = .None
	for ti in 0 ..< eff_threads {
		thread.join(threads[ti])
		thread.destroy(threads[ti])
		if workers[ti].err != .None && first_err == .None {
			first_err = workers[ti].err
		}
		if stats != nil {
			stats.total_pixels += workers[ti].stats.total_pixels
			stats.collapsed_tiles += workers[ti].stats.collapsed_tiles
			stats.collapsed_pixels += workers[ti].stats.collapsed_pixels
			stats.leaf_tiles += workers[ti].stats.leaf_tiles
			stats.evaluated_pixels += workers[ti].stats.evaluated_pixels
			stats.guard_skips += workers[ti].stats.guard_skips
			stats.bailouts += workers[ti].stats.bailouts
			stats.skipped_raa = stats.skipped_raa || workers[ti].stats.skipped_raa
		}
	}
	return first_err
}
