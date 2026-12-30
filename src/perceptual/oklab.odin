package haydee_perceptual

import "core:math"

OKLab :: struct {
	l: f32, // perceptual lightness [0, 1]
	a: f32, // green-red axis
	b: f32, // blue-yellow axis
}

LMS :: struct {
	l: f32,
	m: f32,
	s: f32,
}

srgb_to_linear_channel :: #force_inline proc "contextless" (c: f32) -> f32 {
	v := clamp(c, 0.0, 1.0)
	if v <= 0.04045 {
		return v / 12.92
	}
	return math.pow((v + 0.055) / 1.055, 2.4)
}

linear_to_srgb_channel :: #force_inline proc "contextless" (c: f32) -> f32 {
	v := clamp(c, 0.0, 1.0)
	if v <= 0.0031308 {
		return v * 12.92
	}
	return 1.055 * math.pow(v, 1.0 / 2.4) - 0.055
}

srgb_to_linear :: proc "contextless" (rgb: [3]f32) -> [3]f32 {
	return [3]f32{
		srgb_to_linear_channel(rgb[0]),
		srgb_to_linear_channel(rgb[1]),
		srgb_to_linear_channel(rgb[2]),
	}
}

linear_to_srgb :: proc "contextless" (lin: [3]f32) -> [3]f32 {
	return [3]f32{
		linear_to_srgb_channel(lin[0]),
		linear_to_srgb_channel(lin[1]),
		linear_to_srgb_channel(lin[2]),
	}
}

@(private)
SRGB_U8_TO_LINEAR_LUT: [256]f32

@(init, private="file")
init_oklab_luts :: proc "contextless" () {
	for i in 0..<256 {
		SRGB_U8_TO_LINEAR_LUT[i] = srgb_to_linear_channel(f32(i) / 255.0)
	}
}

u8_to_linear_srgb :: #force_inline proc "contextless" (rgba: [4]u8) -> [3]f32 {
	return [3]f32{
		SRGB_U8_TO_LINEAR_LUT[rgba[0]],
		SRGB_U8_TO_LINEAR_LUT[rgba[1]],
		SRGB_U8_TO_LINEAR_LUT[rgba[2]],
	}
}

u8_to_srgb :: #force_inline proc "contextless" (rgba: [4]u8) -> [3]f32 {
	return [3]f32{f32(rgba[0]) / 255.0, f32(rgba[1]) / 255.0, f32(rgba[2]) / 255.0}
}

srgb_to_u8 :: #force_inline proc "contextless" (rgb: [3]f32, alpha: u8) -> [4]u8 {
	return [4]u8{
		u8(clamp(math.round(rgb[0] * 255.0), 0.0, 255.0)),
		u8(clamp(math.round(rgb[1] * 255.0), 0.0, 255.0)),
		u8(clamp(math.round(rgb[2] * 255.0), 0.0, 255.0)),
		alpha,
	}
}

// Linear sRGB -> OKLab (Björn Ottosson exact matrices).
linear_srgb_to_oklab :: proc "contextless" (c: [3]f32) -> OKLab {
	l := 0.4122214708 * c[0] + 0.5363325363 * c[1] + 0.0514459929 * c[2]
	m := 0.2119034982 * c[0] + 0.6806995451 * c[1] + 0.1073969566 * c[2]
	s := 0.0883024619 * c[0] + 0.2817188376 * c[1] + 0.6299787005 * c[2]

	l_ := math.cbrt(max(l, f32(0.0)))
	m_ := math.cbrt(max(m, f32(0.0)))
	s_ := math.cbrt(max(s, f32(0.0)))

	return OKLab{
		l = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
		a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
		b = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_,
	}
}

// OKLab -> Linear sRGB (clamped to [0, 1] gamut).
oklab_to_linear_srgb :: proc "contextless" (lab: OKLab) -> [3]f32 {
	l_ := lab.l + 0.3963377774 * lab.a + 0.2158037573 * lab.b
	m_ := lab.l - 0.1055613458 * lab.a - 0.0638541728 * lab.b
	s_ := lab.l - 0.0894841775 * lab.a - 1.2914855480 * lab.b

	l := l_ * l_ * l_
	m := m_ * m_ * m_
	s := s_ * s_ * s_

	return [3]f32{
		clamp(+4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, 0.0, 1.0),
		clamp(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s, 0.0, 1.0),
		clamp(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s, 0.0, 1.0),
	}
}

srgb_to_oklab :: proc "contextless" (rgb: [3]f32) -> OKLab {
	return linear_srgb_to_oklab(srgb_to_linear(rgb))
}

oklab_to_srgb :: proc "contextless" (lab: OKLab) -> [3]f32 {
	return linear_to_srgb(oklab_to_linear_srgb(lab))
}

// Hunt-Pointer-Estevez D65 Linear sRGB <-> LMS cone space (used in Viénot/Brettel CVD simulation).
linear_srgb_to_lms :: proc "contextless" (rgb: [3]f32) -> LMS {
	return LMS{
		l = 0.31399022 * rgb[0] + 0.63951294 * rgb[1] + 0.04649755 * rgb[2],
		m = 0.15537241 * rgb[0] + 0.75789446 * rgb[1] + 0.08670142 * rgb[2],
		s = 0.01775239 * rgb[0] + 0.10944209 * rgb[1] + 0.87256922 * rgb[2],
	}
}

lms_to_linear_srgb :: proc "contextless" (lms: LMS) -> [3]f32 {
	return [3]f32{
		clamp(+5.47221206 * lms.l - 4.64196010 * lms.m + 0.16963708 * lms.s, 0.0, 1.0),
		clamp(-1.12524190 * lms.l + 2.29317094 * lms.m - 0.16789520 * lms.s, 0.0, 1.0),
		clamp(+0.02980165 * lms.l - 0.19318073 * lms.m + 1.16364789 * lms.s, 0.0, 1.0),
	}
}

relative_luminance_linear :: #force_inline proc "contextless" (lin: [3]f32) -> f32 {
	return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]
}

relative_luminance_srgb :: #force_inline proc "contextless" (srgb: [3]f32) -> f32 {
	return relative_luminance_linear(srgb_to_linear(srgb))
}

wcag_contrast_ratio_lum :: #force_inline proc "contextless" (l1, l2: f32) -> f32 {
	hi := max(l1, l2)
	lo := min(l1, l2)
	return (hi + 0.05) / (lo + 0.05)
}

wcag_contrast_ratio :: proc "contextless" (fg_srgb, bg_srgb: [3]f32) -> f32 {
	return wcag_contrast_ratio_lum(relative_luminance_srgb(fg_srgb), relative_luminance_srgb(bg_srgb))
}
