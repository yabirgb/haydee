package haydee_gfx

import "core:math"

MAX_COLOR_COMPONENTS :: 32
MAX_COLOR_DEPTH      :: 8

// RGBA_F64 represents an sRGB color in [0, 1] with alpha in [0, 1].
RGBA_F64 :: struct {
	r: f64,
	g: f64,
	b: f64,
	a: f64,
}

// RGBA_F32 represents single-precision premultiplied or straight RGBA.
RGBA_F32 :: struct {
	r: f32,
	g: f32,
	b: f32,
	a: f32,
}

Color_Space_Kind :: enum u8 {
	Device_Gray,
	Device_RGB,
	Device_CMYK,
	Cal_Gray,
	Cal_RGB,
	Lab,
	Indexed,
	Separation,
	DeviceN,
	ICC_Based,
}

Rendering_Intent :: enum u8 {
	Relative_Colorimetric,
	Absolute_Colorimetric,
	Saturation,
	Perceptual,
}

// Tint_Transform_Proc maps input colorant components in [0, 1] to alternate color space components.
Tint_Transform_Proc :: #type proc(inputs: []f64, outputs: []f64, user_data: rawptr) -> bool

Cal_Gray_Params :: struct {
	white_point: [3]f64,
	black_point: [3]f64,
	gamma:       f64,
}

Cal_RGB_Params :: struct {
	white_point: [3]f64,
	black_point: [3]f64,
	gamma:       [3]f64,
	// Column-major per ISO 32000-1 §8.6.5.3: [XA, YA, ZA, XB, YB, ZB, XC, YC, ZC].
	xyz_matrix:  [9]f64,
}

Lab_Params :: struct {
	white_point: [3]f64,
	black_point: [3]f64,
	// [amin, amax, bmin, bmax]
	range:       [4]f64,
}

Indexed_Params :: struct {
	base:   ^Color_Space,
	hival:  int, // 0..255
	lookup: []u8,
}

Separation_Params :: struct {
	name:           string,
	alternate:      ^Color_Space,
	tint_proc:      Tint_Transform_Proc,
	tint_user_data: rawptr,
}

DeviceN_Params :: struct {
	names:          []string,
	alternate:      ^Color_Space,
	tint_proc:      Tint_Transform_Proc,
	tint_user_data: rawptr,
}

ICC_Based_Params :: struct {
	n_components: int,
	profile:      ^ICC_Profile,
	alternate:    ^Color_Space,
}

Color_Space :: struct {
	kind:       Color_Space_Kind,
	cal_gray:   Cal_Gray_Params,
	cal_rgb:    Cal_RGB_Params,
	lab:        Lab_Params,
	indexed:    Indexed_Params,
	separation: Separation_Params,
	devicen:    DeviceN_Params,
	icc_based:  ICC_Based_Params,
}

Color_Value :: struct {
	components: [MAX_COLOR_COMPONENTS]f64,
	count:      u8,
}

@(rodata)
DEVICE_GRAY_CS := Color_Space{kind = .Device_Gray}

@(rodata)
DEVICE_RGB_CS := Color_Space{kind = .Device_RGB}

@(rodata)
DEVICE_CMYK_CS := Color_Space{kind = .Device_CMYK}

D65_WHITE :: [3]f64{0.95047, 1.00000, 1.08883}
D50_WHITE :: [3]f64{0.96422, 1.00000, 0.82521}

color_value_gray :: #force_inline proc "contextless" (g: f64) -> Color_Value {
	cv := Color_Value{count = 1}
	cv.components[0] = clamp01(g)
	return cv
}

color_value_rgb :: #force_inline proc "contextless" (r, g, b: f64) -> Color_Value {
	cv := Color_Value{count = 3}
	cv.components[0] = clamp01(r)
	cv.components[1] = clamp01(g)
	cv.components[2] = clamp01(b)
	return cv
}

color_value_cmyk :: #force_inline proc "contextless" (c, m, y, k: f64) -> Color_Value {
	cv := Color_Value{count = 4}
	cv.components[0] = clamp01(c)
	cv.components[1] = clamp01(m)
	cv.components[2] = clamp01(y)
	cv.components[3] = clamp01(k)
	return cv
}

color_value_lab :: #force_inline proc "contextless" (l_star, a_star, b_star: f64) -> Color_Value {
	cv := Color_Value{count = 3}
	cv.components[0] = sanitize_f64(l_star, 0.0)
	cv.components[1] = sanitize_f64(a_star, 0.0)
	cv.components[2] = sanitize_f64(b_star, 0.0)
	return cv
}

color_value_slice :: proc "contextless" (vals: []f64) -> Color_Value {
	cv := Color_Value{}
	n := min(len(vals), MAX_COLOR_COMPONENTS)
	cv.count = u8(n)
	for i in 0..<n {
		cv.components[i] = sanitize_f64(vals[i], 0.0)
	}
	return cv
}

color_space_num_components :: proc "contextless" (cs: ^Color_Space) -> int {
	if cs == nil {
		return 1
	}
	switch cs.kind {
	case .Device_Gray, .Cal_Gray, .Indexed, .Separation:
		return 1
	case .Device_RGB, .Cal_RGB, .Lab:
		return 3
	case .Device_CMYK:
		return 4
	case .DeviceN:
		return clamp(len(cs.devicen.names), 1, MAX_COLOR_COMPONENTS)
	case .ICC_Based:
		if cs.icc_based.profile != nil && cs.icc_based.profile.valid {
			return clamp(cs.icc_based.profile.n_components, 1, MAX_COLOR_COMPONENTS)
		}
		if cs.icc_based.n_components > 0 {
			return clamp(cs.icc_based.n_components, 1, MAX_COLOR_COMPONENTS)
		}
		return color_space_num_components(cs.icc_based.alternate)
	}
	return 1
}

color_space_component_range :: proc "contextless" (cs: ^Color_Space, idx: int) -> (lo, hi: f64) {
	if cs == nil {
		return 0.0, 1.0
	}
	if cs.kind == .Lab {
		switch idx {
		case 0:
			return 0.0, 100.0
		case 1:
			amin := sanitize_f64(cs.lab.range[0], -100.0)
			amax := sanitize_f64(cs.lab.range[1], 100.0)
			if amax < amin {
				amin, amax = -100.0, 100.0
			}
			return amin, amax
		case 2:
			bmin := sanitize_f64(cs.lab.range[2], -100.0)
			bmax := sanitize_f64(cs.lab.range[3], 100.0)
			if bmax < bmin {
				bmin, bmax = -100.0, 100.0
			}
			return bmin, bmax
		}
	}
	if cs.kind == .Indexed {
		return 0.0, f64(clamp(cs.indexed.hival, 0, 255))
	}
	return 0.0, 1.0
}

srgb_to_linear :: #force_inline proc "contextless" (c: f64) -> f64 {
	v := clamp01(c)
	if v <= 0.04045 {
		return v / 12.92
	}
	return math.pow((v + 0.055) / 1.055, 2.4)
}

LINEAR_TO_SRGB_LUT_N :: 2048
YN_POW_LUT_N         :: 1024
YN_POW_LUT_MAX       :: 1.25

@(private)
LINEAR_TO_SRGB_LUT: [LINEAR_TO_SRGB_LUT_N + 1]f64
@(private)
YN_POW_LUT: [YN_POW_LUT_N + 1]f64

linear_to_srgb :: #force_inline proc "contextless" (c: f64) -> f64 {
	v := clamp01(c)
	if v <= 0.0031308 {
		return 12.92 * v
	}
	scaled := v * f64(LINEAR_TO_SRGB_LUT_N)
	idx := int(scaled)
	if idx >= LINEAR_TO_SRGB_LUT_N {
		return 1.0
	}
	frac := scaled - f64(idx)
	return LINEAR_TO_SRGB_LUT[idx] + frac * (LINEAR_TO_SRGB_LUT[idx + 1] - LINEAR_TO_SRGB_LUT[idx])
}

@(private)
fast_pow_yn :: #force_inline proc "contextless" (x: f64) -> f64 {
	if x <= 0.0 {
		return 0.0
	}
	if x <= YN_POW_LUT_MAX {
		scaled := x * (f64(YN_POW_LUT_N) / YN_POW_LUT_MAX)
		idx := int(scaled)
		if idx >= YN_POW_LUT_N {
			return YN_POW_LUT[YN_POW_LUT_N]
		}
		frac := scaled - f64(idx)
		return YN_POW_LUT[idx] + frac * (YN_POW_LUT[idx + 1] - YN_POW_LUT[idx])
	}
	return math.pow(x, YN_N)
}

// Bradford chromatic adaptation matrix M_A and its inverse M_A^-1.
@(private)
BRADFORD_FWD := [9]f64{
	 0.8951000,  0.2664000, -0.1614000,
	-0.7502000,  1.7135000,  0.0367000,
	 0.0389000, -0.0685000,  1.0296000,
}

@(private)
BRADFORD_INV := [9]f64{
	 0.9869929, -0.1470543,  0.1599627,
	 0.4323053,  0.5183603,  0.0492912,
	-0.0085287,  0.0400428,  0.9684867,
}

@(private)
mat3_mul_vec3 :: #force_inline proc "contextless" (m: [9]f64, v: [3]f64) -> [3]f64 {
	return [3]f64{
		m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
		m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
		m[6] * v[0] + m[7] * v[1] + m[8] * v[2],
	}
}

@(private)
BRADFORD_CONE_D65: [3]f64
@(private)
BRADFORD_D50_TO_D65: [9]f64
@(private)
FOGRA39_CORNERS_XYZ_YN: [16][3]f64
@(private)
CMYK_BPC_BP: [3]f64
@(private)
CMYK_BPC_SCALE: [3]f64

@(init, private="file")
init_color_tables :: proc "contextless" () {
	BRADFORD_CONE_D65 = mat3_mul_vec3(BRADFORD_FWD, D65_WHITE)

	// Precompute exact 3x3 Bradford D50 -> D65 matrix: BRADFORD_INV * diag(scale) * BRADFORD_FWD
	cone_d50 := mat3_mul_vec3(BRADFORD_FWD, D50_WHITE)
	s0 := BRADFORD_CONE_D65[0] / cone_d50[0]
	s1 := BRADFORD_CONE_D65[1] / cone_d50[1]
	s2 := BRADFORD_CONE_D65[2] / cone_d50[2]
	scaled_fwd := [9]f64{
		BRADFORD_FWD[0] * s0, BRADFORD_FWD[1] * s0, BRADFORD_FWD[2] * s0,
		BRADFORD_FWD[3] * s1, BRADFORD_FWD[4] * s1, BRADFORD_FWD[5] * s1,
		BRADFORD_FWD[6] * s2, BRADFORD_FWD[7] * s2, BRADFORD_FWD[8] * s2,
	}
	for r in 0..<3 {
		for c in 0..<3 {
			BRADFORD_D50_TO_D65[r * 3 + c] =
				BRADFORD_INV[r * 3 + 0] * scaled_fwd[0 * 3 + c] +
				BRADFORD_INV[r * 3 + 1] * scaled_fwd[1 * 3 + c] +
				BRADFORD_INV[r * 3 + 2] * scaled_fwd[2 * 3 + c]
		}
	}

	for idx in 0..<16 {
		lab := FOGRA39_CORNERS_LAB[idx]
		xyz := lab_to_xyz(lab[0], lab[1], lab[2], D50_WHITE)
		FOGRA39_CORNERS_XYZ_YN[idx] = [3]f64{
			math.pow(max(xyz[0], 0.0), YN_INV_N),
			math.pow(max(xyz[1], 0.0), YN_INV_N),
			math.pow(max(xyz[2], 0.0), YN_INV_N),
		}
	}

	CMYK_BPC_BP = lab_to_xyz(9.0, 0.0, 0.0, D50_WHITE)
	CMYK_BPC_SCALE = [3]f64{
		D50_WHITE[0] / (D50_WHITE[0] - CMYK_BPC_BP[0]),
		D50_WHITE[1] / (D50_WHITE[1] - CMYK_BPC_BP[1]),
		D50_WHITE[2] / (D50_WHITE[2] - CMYK_BPC_BP[2]),
	}

	for i in 0..=LINEAR_TO_SRGB_LUT_N {
		v := f64(i) / f64(LINEAR_TO_SRGB_LUT_N)
		LINEAR_TO_SRGB_LUT[i] = 12.92 * v if v <= 0.0031308 else (1.055 * math.pow(v, 1.0 / 2.4) - 0.055)
	}
	for i in 0..=YN_POW_LUT_N {
		v := (f64(i) / f64(YN_POW_LUT_N)) * YN_POW_LUT_MAX
		YN_POW_LUT[i] = math.pow(v, YN_N)
	}
}

// bradford_adapt_to_d65 chromatically adapts XYZ from src_wp to D65.
bradford_adapt_to_d65 :: proc "contextless" (xyz: [3]f64, src_wp: [3]f64) -> [3]f64 {
	wp := src_wp
	if !is_finite_f64(wp[0]) || !is_finite_f64(wp[1]) || !is_finite_f64(wp[2]) ||
	   wp[0] <= 1e-6 || wp[1] <= 1e-6 || wp[2] <= 1e-6 {
		wp = D65_WHITE
	}
	if abs(wp[0] - D65_WHITE[0]) < 1e-7 &&
	   abs(wp[1] - D65_WHITE[1]) < 1e-7 &&
	   abs(wp[2] - D65_WHITE[2]) < 1e-7 {
		return xyz
	}
	if wp[0] == D50_WHITE[0] && wp[1] == D50_WHITE[1] && wp[2] == D50_WHITE[2] {
		return mat3_mul_vec3(BRADFORD_D50_TO_D65, xyz)
	}

	cone_src := mat3_mul_vec3(BRADFORD_FWD, wp)
	cone_dst := BRADFORD_CONE_D65
	cone_xyz := mat3_mul_vec3(BRADFORD_FWD, xyz)

	scale := [3]f64{
		cone_dst[0] / cone_src[0] if abs(cone_src[0]) > 1e-12 else 1.0,
		cone_dst[1] / cone_src[1] if abs(cone_src[1]) > 1e-12 else 1.0,
		cone_dst[2] / cone_src[2] if abs(cone_src[2]) > 1e-12 else 1.0,
	}

	adapted_cone := [3]f64{
		cone_xyz[0] * scale[0],
		cone_xyz[1] * scale[1],
		cone_xyz[2] * scale[2],
	}
	return mat3_mul_vec3(BRADFORD_INV, adapted_cone)
}

// xyz_d65_to_srgb converts D65 CIE XYZ to clamped sRGB [0, 1].
xyz_d65_to_srgb :: proc "contextless" (xyz: [3]f64) -> [3]f64 {
	// Standard IEC 61966-2-1 XYZ (D65) -> linear sRGB matrix
	lr :=  3.2404542 * xyz[0] - 1.5371385 * xyz[1] - 0.4985314 * xyz[2]
	lg := -0.9692660 * xyz[0] + 1.8760108 * xyz[1] + 0.0415560 * xyz[2]
	lb :=  0.0556434 * xyz[0] - 0.2040259 * xyz[1] + 1.0572252 * xyz[2]

	return [3]f64{
		linear_to_srgb(lr),
		linear_to_srgb(lg),
		linear_to_srgb(lb),
	}
}

@(private)
lab_f_inv :: #force_inline proc "contextless" (t: f64) -> f64 {
	DELTA :: 6.0 / 29.0
	if t >= DELTA {
		return t * t * t
	}
	return (108.0 / 841.0) * (t - 4.0 / 29.0)
}

// lab_to_xyz converts CIE L*a*b* with given white point to CIE XYZ.
lab_to_xyz :: proc "contextless" (l_star, a_star, b_star: f64, wp: [3]f64) -> [3]f64 {
	m := (l_star + 16.0) / 116.0
	l := m + a_star / 500.0
	n := m - b_star / 200.0
	return [3]f64{
		wp[0] * lab_f_inv(l),
		wp[1] * lab_f_inv(m),
		wp[2] * lab_f_inv(n),
	}
}

// Calibrated FOGRA39L (ISO Coated v2) 16 ink-overprint corners in D50 Lab
// normalized to media white = D50 white (L=100, a=0, b=0), indexed by
// bitmask (C<<0 | M<<1 | Y<<2 | K<<3).
@(private, rodata)
FOGRA39_CORNERS_LAB := [16][3]f64{
	// 0: 0000 White
	{100.0,   0.0,   0.0},
	// 1: 1000 Cyan
	{ 57.0, -37.0, -48.0},
	// 2: 0100 Magenta
	{ 49.0,  74.0,  -2.0},
	// 3: 1100 C+M (Blue)
	{ 25.0,  22.0, -46.0},
	// 4: 0010 Yellow
	{ 91.0,  -4.0,  93.0},
	// 5: 1010 C+Y (Green)
	{ 52.0, -66.0,  26.0},
	// 6: 0110 M+Y (Red)
	{ 48.0,  68.0,  48.0},
	// 7: 1110 C+M+Y (3-color dark neutral)
	{ 24.0,   0.0,   0.0},
	// 8: 0001 Black (K)
	{ 16.0,   0.0,   0.0},
	// 9: 1001 C+K
	{ 14.0,  -8.0, -12.0},
	// 10: 0101 M+K
	{ 13.0,  14.0,  -1.0},
	// 11: 1101 C+M+K
	{ 11.0,   4.0, -10.0},
	// 12: 0011 Y+K
	{ 15.0,  -1.0,  16.0},
	// 13: 1011 C+Y+K
	{ 12.0, -12.0,   4.0},
	// 14: 0111 M+Y+K
	{ 12.0,  12.0,   8.0},
	// 15: 1111 C+M+Y+K (Rich Black)
	{  9.0,   0.0,   0.0},
}

// Yule-Nielsen exponent n = 1.7 for perceptual ink-on-paper mixing.
@(private)
YN_N     :: 1.7
@(private)
YN_INV_N :: 1.0 / 1.7

// cmyk_to_srgb performs perceptual DeviceCMYK -> D50 CIEXYZ (Yule-Nielsen Demichel-Neugebauer
// over calibrated FOGRA39L ink corners) with ISO 18619 Black-Point Compensation -> D65 sRGB.
cmyk_to_srgb :: proc "contextless" (c, m, y, k: f64) -> [3]f64 {
	cc := clamp01(c)
	mm := clamp01(m)
	yy := clamp01(y)
	kk := clamp01(k)

	// Fast exact endpoints
	if cc == 0.0 && mm == 0.0 && yy == 0.0 && kk == 0.0 {
		return [3]f64{1.0, 1.0, 1.0}
	}
	if cc == 1.0 && mm == 1.0 && yy == 1.0 && kk == 1.0 {
		return [3]f64{0.0, 0.0, 0.0}
	}

	// Mild ISO 12647 tone value increase (dot gain) preserves natural midtone weight.
	// Note: 0 and 1 are fixed points; K-only neutrals remain strictly neutral.
	tvi :: #force_inline proc "contextless" (x: f64) -> f64 {
		return x + 0.12 * x * (1.0 - x)
	}
	tc := tvi(cc)
	tm := tvi(mm)
	ty := tvi(yy)
	tk := tvi(kk)

	// Unrolled quadrilinear contraction over FOGRA39_CORNERS_XYZ_YN (15 lerps, 0 branches)
	lerp3 :: #force_inline proc "contextless" (a, b: [3]f64, t: f64) -> [3]f64 {
		return [3]f64{a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1]), a[2] + t * (b[2] - a[2])}
	}
	c000 := lerp3(FOGRA39_CORNERS_XYZ_YN[0],  FOGRA39_CORNERS_XYZ_YN[1],  tc)
	c001 := lerp3(FOGRA39_CORNERS_XYZ_YN[2],  FOGRA39_CORNERS_XYZ_YN[3],  tc)
	c010 := lerp3(FOGRA39_CORNERS_XYZ_YN[4],  FOGRA39_CORNERS_XYZ_YN[5],  tc)
	c011 := lerp3(FOGRA39_CORNERS_XYZ_YN[6],  FOGRA39_CORNERS_XYZ_YN[7],  tc)
	c100 := lerp3(FOGRA39_CORNERS_XYZ_YN[8],  FOGRA39_CORNERS_XYZ_YN[9],  tc)
	c101 := lerp3(FOGRA39_CORNERS_XYZ_YN[10], FOGRA39_CORNERS_XYZ_YN[11], tc)
	c110 := lerp3(FOGRA39_CORNERS_XYZ_YN[12], FOGRA39_CORNERS_XYZ_YN[13], tc)
	c111 := lerp3(FOGRA39_CORNERS_XYZ_YN[14], FOGRA39_CORNERS_XYZ_YN[15], tc)

	m00 := lerp3(c000, c001, tm)
	m01 := lerp3(c010, c011, tm)
	m10 := lerp3(c100, c101, tm)
	m11 := lerp3(c110, c111, tm)

	y0 := lerp3(m00, m01, ty)
	y1 := lerp3(m10, m11, ty)
	acc := lerp3(y0, y1, tk)

	xyz_d50 := [3]f64{
		fast_pow_yn(acc[0]),
		fast_pow_yn(acc[1]),
		fast_pow_yn(acc[2]),
	}

	// ISO 18619 Black-Point Compensation in D50 XYZ:
	// Source black point is FOGRA39 rich black L*=9, a*=0, b*=0.
	xyz_bpc := [3]f64{
		max((xyz_d50[0] - CMYK_BPC_BP[0]) * CMYK_BPC_SCALE[0], 0.0),
		max((xyz_d50[1] - CMYK_BPC_BP[1]) * CMYK_BPC_SCALE[1], 0.0),
		max((xyz_d50[2] - CMYK_BPC_BP[2]) * CMYK_BPC_SCALE[2], 0.0),
	}

	xyz_d65 := mat3_mul_vec3(BRADFORD_D50_TO_D65, xyz_bpc)
	return xyz_d65_to_srgb(xyz_d65)
}

@(private)
convert_color_depth :: proc(cs: ^Color_Space, cv: Color_Value, alpha: f64, depth: int) -> RGBA_F64 {
	a := clamp01(alpha)
	if cs == nil || depth >= MAX_COLOR_DEPTH {
		g := clamp01(cv.components[0]) if cv.count > 0 else 0.0
		return RGBA_F64{g, g, g, a}
	}

	switch cs.kind {
	case .Device_Gray:
		g := clamp01(cv.components[0]) if cv.count > 0 else 0.0
		return RGBA_F64{g, g, g, a}

	case .Device_RGB:
		r := clamp01(cv.components[0]) if cv.count > 0 else 0.0
		g := clamp01(cv.components[1]) if cv.count > 1 else 0.0
		b := clamp01(cv.components[2]) if cv.count > 2 else 0.0
		return RGBA_F64{r, g, b, a}

	case .Device_CMYK:
		c := clamp01(cv.components[0]) if cv.count > 0 else 0.0
		m := clamp01(cv.components[1]) if cv.count > 1 else 0.0
		y := clamp01(cv.components[2]) if cv.count > 2 else 0.0
		k := clamp01(cv.components[3]) if cv.count > 3 else 0.0
		rgb := cmyk_to_srgb(c, m, y, k)
		return RGBA_F64{rgb[0], rgb[1], rgb[2], a}

	case .Cal_Gray:
		val := clamp01(cv.components[0]) if cv.count > 0 else 0.0
		gamma := sanitize_f64(cs.cal_gray.gamma, 1.0)
		if gamma <= 0.0 {
			gamma = 1.0
		}
		ag := math.pow(val, gamma) if val > 0.0 else 0.0
		wp := cs.cal_gray.white_point
		if wp[0] <= 0.0 || wp[1] <= 0.0 || wp[2] <= 0.0 {
			wp = D65_WHITE
		}
		xyz := [3]f64{wp[0] * ag, wp[1] * ag, wp[2] * ag}
		xyz_d65 := bradford_adapt_to_d65(xyz, wp)
		rgb := xyz_d65_to_srgb(xyz_d65)
		return RGBA_F64{rgb[0], rgb[1], rgb[2], a}

	case .Cal_RGB:
		a_val := clamp01(cv.components[0]) if cv.count > 0 else 0.0
		b_val := clamp01(cv.components[1]) if cv.count > 1 else 0.0
		c_val := clamp01(cv.components[2]) if cv.count > 2 else 0.0
		g := cs.cal_rgb.gamma
		for i in 0..<3 {
			if !is_finite_f64(g[i]) || g[i] <= 0.0 {
				g[i] = 1.0
			}
		}
		ar := math.pow(a_val, g[0]) if a_val > 0.0 else 0.0
		bg := math.pow(b_val, g[1]) if b_val > 0.0 else 0.0
		cb := math.pow(c_val, g[2]) if c_val > 0.0 else 0.0
		m := cs.cal_rgb.xyz_matrix
		// Column-major: col0=(m[0..2]), col1=(m[3..5]), col2=(m[6..8])
		xyz := [3]f64{
			m[0] * ar + m[3] * bg + m[6] * cb,
			m[1] * ar + m[4] * bg + m[7] * cb,
			m[2] * ar + m[5] * bg + m[8] * cb,
		}
		wp := cs.cal_rgb.white_point
		if wp[0] <= 0.0 || wp[1] <= 0.0 || wp[2] <= 0.0 {
			wp = D65_WHITE
		}
		xyz_d65 := bradford_adapt_to_d65(xyz, wp)
		rgb := xyz_d65_to_srgb(xyz_d65)
		return RGBA_F64{rgb[0], rgb[1], rgb[2], a}

	case .Lab:
		l_raw := sanitize_f64(cv.components[0] if cv.count > 0 else 0.0, 0.0)
		a_raw := sanitize_f64(cv.components[1] if cv.count > 1 else 0.0, 0.0)
		b_raw := sanitize_f64(cv.components[2] if cv.count > 2 else 0.0, 0.0)
		_, _ = color_space_component_range(cs, 0)
		amin, amax := color_space_component_range(cs, 1)
		bmin, bmax := color_space_component_range(cs, 2)
		l_clamped := clamp(l_raw, 0.0, 100.0)
		a_clamped := clamp(a_raw, amin, amax)
		b_clamped := clamp(b_raw, bmin, bmax)
		wp := cs.lab.white_point
		if wp[0] <= 0.0 || wp[1] <= 0.0 || wp[2] <= 0.0 {
			wp = D50_WHITE
		}
		xyz := lab_to_xyz(l_clamped, a_clamped, b_clamped, wp)
		xyz_d65 := bradford_adapt_to_d65(xyz, wp)
		rgb := xyz_d65_to_srgb(xyz_d65)
		return RGBA_F64{rgb[0], rgb[1], rgb[2], a}

	case .Indexed:
		base := cs.indexed.base
		if base == nil || base.kind == .Indexed {
			return RGBA_F64{0.0, 0.0, 0.0, a}
		}
		hival := clamp(cs.indexed.hival, 0, 255)
		idx_f := sanitize_f64(cv.components[0] if cv.count > 0 else 0.0, 0.0)
		idx := clamp(int(math.floor(idx_f + 0.5)), 0, hival)
		n_base := color_space_num_components(base)
		offset := idx * n_base
		if offset + n_base > len(cs.indexed.lookup) {
			return RGBA_F64{0.0, 0.0, 0.0, a}
		}
		base_cv := Color_Value{count = u8(n_base)}
		for j in 0..<n_base {
			lo, hi := color_space_component_range(base, j)
			t := f64(cs.indexed.lookup[offset + j]) / 255.0
			base_cv.components[j] = lo + t * (hi - lo)
		}
		return convert_color_depth(base, base_cv, a, depth + 1)

	case .Separation:
		if cs.separation.name == "None" {
			return RGBA_F64{0.0, 0.0, 0.0, 0.0}
		}
		tint := clamp01(cv.components[0]) if cv.count > 0 else 1.0
		alt := cs.separation.alternate
		if alt != nil && cs.separation.tint_proc != nil {
			n_alt := color_space_num_components(alt)
			in_arr := [1]f64{tint}
			out_buf: [MAX_COLOR_COMPONENTS]f64
			if cs.separation.tint_proc(in_arr[:], out_buf[:n_alt], cs.separation.tint_user_data) {
				alt_cv := color_value_slice(out_buf[:n_alt])
				return convert_color_depth(alt, alt_cv, a, depth + 1)
			}
		}
		// Fallback for "All" or missing tint proc
		if cs.separation.name == "All" {
			g := 1.0 - tint
			return RGBA_F64{g, g, g, a}
		}
		g := 1.0 - tint
		return RGBA_F64{g, g, g, a}

	case .DeviceN:
		all_none := len(cs.devicen.names) > 0
		for name in cs.devicen.names {
			if name != "None" {
				all_none = false
				break
			}
		}
		if all_none {
			return RGBA_F64{0.0, 0.0, 0.0, 0.0}
		}
		n_in := clamp(len(cs.devicen.names), 1, MAX_COLOR_COMPONENTS)
		in_buf: [MAX_COLOR_COMPONENTS]f64
		for i in 0..<n_in {
			in_buf[i] = clamp01(cv.components[i]) if i < int(cv.count) else 0.0
		}
		alt := cs.devicen.alternate
		if alt != nil && cs.devicen.tint_proc != nil {
			n_alt := color_space_num_components(alt)
			out_buf: [MAX_COLOR_COMPONENTS]f64
			if cs.devicen.tint_proc(in_buf[:n_in], out_buf[:n_alt], cs.devicen.tint_user_data) {
				alt_cv := color_value_slice(out_buf[:n_alt])
				return convert_color_depth(alt, alt_cv, a, depth + 1)
			}
		}
		// Subtractive ink fallback if no alternate/tint proc was supplied
		sum_tint := 0.0
		for i in 0..<n_in {
			sum_tint += in_buf[i]
		}
		g := clamp01(1.0 - sum_tint / f64(n_in))
		return RGBA_F64{g, g, g, a}

	case .ICC_Based:
		n_in := color_space_num_components(cs)
		if cs.icc_based.profile != nil && cs.icc_based.profile.valid {
			in_buf: [MAX_COLOR_COMPONENTS]f64
			for i in 0..<n_in {
				in_buf[i] = sanitize_f64(cv.components[i], 0.0) if i < int(cv.count) else 0.0
			}
			if rgb, ok := icc_profile_eval_srgb(cs.icc_based.profile, in_buf[:n_in]); ok {
				return RGBA_F64{rgb[0], rgb[1], rgb[2], a}
			}
		}
		if cs.icc_based.alternate != nil {
			return convert_color_depth(cs.icc_based.alternate, cv, a, depth + 1)
		}
		switch n_in {
		case 1:
			g := clamp01(cv.components[0]) if cv.count > 0 else 0.0
			return RGBA_F64{g, g, g, a}
		case 3:
			r := clamp01(cv.components[0]) if cv.count > 0 else 0.0
			g := clamp01(cv.components[1]) if cv.count > 1 else 0.0
			b := clamp01(cv.components[2]) if cv.count > 2 else 0.0
			return RGBA_F64{r, g, b, a}
		case 4:
			c := clamp01(cv.components[0]) if cv.count > 0 else 0.0
			m := clamp01(cv.components[1]) if cv.count > 1 else 0.0
			y := clamp01(cv.components[2]) if cv.count > 2 else 0.0
			k := clamp01(cv.components[3]) if cv.count > 3 else 0.0
			rgb := cmyk_to_srgb(c, m, y, k)
			return RGBA_F64{rgb[0], rgb[1], rgb[2], a}
		}
		return RGBA_F64{0.0, 0.0, 0.0, a}
	}

	return RGBA_F64{0.0, 0.0, 0.0, a}
}

// color_to_srgb_rgba converts any Color_Space + Color_Value + alpha into clamped sRGB RGBA_F64.
color_to_srgb_rgba :: proc(cs: ^Color_Space, cv: Color_Value, alpha := 1.0) -> RGBA_F64 {
	return convert_color_depth(cs, cv, alpha, 0)
}
