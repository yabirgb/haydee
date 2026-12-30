package haydee_gfx

import "core:math"

// All 16 standard PDF blend modes (ISO 32000-1 §11.3.5) plus Compatible.
Blend_Mode :: enum u8 {
	Normal,
	Compatible,
	Multiply,
	Screen,
	Overlay,
	Darken,
	Lighten,
	Color_Dodge,
	Color_Burn,
	Hard_Light,
	Soft_Light,
	Difference,
	Exclusion,
	Hue,
	Saturation,
	Color,
	Luminosity,
}

blend_mode_is_separable :: #force_inline proc "contextless" (mode: Blend_Mode) -> bool {
	#partial switch mode {
	case .Hue, .Saturation, .Color, .Luminosity:
		return false
	}
	return true
}

// blend_channel evaluates a separable PDF blend mode B(cb, cs) for one component in [0, 1].
blend_channel :: proc "contextless" (mode: Blend_Mode, cb, cs: f64) -> f64 {
	b := clamp01(cb)
	s := clamp01(cs)

	switch mode {
	case .Normal, .Compatible:
		return s
	case .Multiply:
		return b * s
	case .Screen:
		return b + s - b * s
	case .Overlay:
		// HardLight(cs, cb)
		if b <= 0.5 {
			return 2.0 * b * s
		}
		return 1.0 - 2.0 * (1.0 - b) * (1.0 - s)
	case .Darken:
		return min(b, s)
	case .Lighten:
		return max(b, s)
	case .Color_Dodge:
		if b == 0.0 {
			return 0.0
		}
		if s >= 1.0 {
			return 1.0
		}
		return min(1.0, b / (1.0 - s))
	case .Color_Burn:
		if b >= 1.0 {
			return 1.0
		}
		if s <= 0.0 {
			return 0.0
		}
		return 1.0 - min(1.0, (1.0 - b) / s)
	case .Hard_Light:
		if s <= 0.5 {
			return 2.0 * b * s
		}
		return 1.0 - 2.0 * (1.0 - b) * (1.0 - s)
	case .Soft_Light:
		if s <= 0.5 {
			return b - (1.0 - 2.0 * s) * b * (1.0 - b)
		}
		d := ((16.0 * b - 12.0) * b + 4.0) * b if b <= 0.25 else math.sqrt(b)
		return b + (2.0 * s - 1.0) * (d - b)
	case .Difference:
		return abs(b - s)
	case .Exclusion:
		return b + s - 2.0 * b * s
	case .Hue, .Saturation, .Color, .Luminosity:
		return s
	}
	return s
}

// luminosity_rgb implements Lum(C) per ISO 32000-1 §11.3.5.3 and §11.6.5.3.
luminosity_rgb :: #force_inline proc "contextless" (c: [3]f64) -> f64 {
	return 0.30 * c[0] + 0.59 * c[1] + 0.11 * c[2]
}

@(private)
sat_rgb :: #force_inline proc "contextless" (c: [3]f64) -> f64 {
	return max(c[0], max(c[1], c[2])) - min(c[0], min(c[1], c[2]))
}

@(private)
clip_color_rgb :: proc "contextless" (c_in: [3]f64) -> [3]f64 {
	c := c_in
	l := luminosity_rgb(c)
	n := min(c[0], min(c[1], c[2]))
	x := max(c[0], max(c[1], c[2]))
	if n < 0.0 && (l - n) > 1e-12 {
		scale := l / (l - n)
		c[0] = l + (c[0] - l) * scale
		c[1] = l + (c[1] - l) * scale
		c[2] = l + (c[2] - l) * scale
	}
	if x > 1.0 && (x - l) > 1e-12 {
		scale := (1.0 - l) / (x - l)
		c[0] = l + (c[0] - l) * scale
		c[1] = l + (c[1] - l) * scale
		c[2] = l + (c[2] - l) * scale
	}
	return [3]f64{clamp01(c[0]), clamp01(c[1]), clamp01(c[2])}
}

@(private)
set_lum_rgb :: #force_inline proc "contextless" (c: [3]f64, l: f64) -> [3]f64 {
	d := l - luminosity_rgb(c)
	return clip_color_rgb([3]f64{c[0] + d, c[1] + d, c[2] + d})
}

@(private)
set_sat_rgb :: proc "contextless" (c: [3]f64, s: f64) -> [3]f64 {
	idx := [3]int{0, 1, 2}
	if c[idx[0]] > c[idx[1]] { idx[0], idx[1] = idx[1], idx[0] }
	if c[idx[1]] > c[idx[2]] { idx[1], idx[2] = idx[2], idx[1] }
	if c[idx[0]] > c[idx[1]] { idx[0], idx[1] = idx[1], idx[0] }

	out: [3]f64
	c_min := c[idx[0]]
	c_mid := c[idx[1]]
	c_max := c[idx[2]]

	if c_max > c_min {
		out[idx[1]] = ((c_mid - c_min) * s) / (c_max - c_min)
		out[idx[2]] = s
	} else {
		out[idx[1]] = 0.0
		out[idx[2]] = 0.0
	}
	out[idx[0]] = 0.0
	return out
}

// blend_rgb evaluates B(Cb, Cs) for all 16 PDF blend modes on [0, 1] RGB triples.
blend_rgb :: proc "contextless" (mode: Blend_Mode, cb, cs: [3]f64) -> [3]f64 {
	b := [3]f64{clamp01(cb[0]), clamp01(cb[1]), clamp01(cb[2])}
	s := [3]f64{clamp01(cs[0]), clamp01(cs[1]), clamp01(cs[2])}

	switch mode {
	case .Hue:
		return set_lum_rgb(set_sat_rgb(s, sat_rgb(b)), luminosity_rgb(b))
	case .Saturation:
		return set_lum_rgb(set_sat_rgb(b, sat_rgb(s)), luminosity_rgb(b))
	case .Color:
		return set_lum_rgb(s, luminosity_rgb(b))
	case .Luminosity:
		return set_lum_rgb(b, luminosity_rgb(s))
	case .Normal, .Compatible, .Multiply, .Screen, .Overlay,
	     .Darken, .Lighten, .Color_Dodge, .Color_Burn, .Hard_Light,
	     .Soft_Light, .Difference, .Exclusion:
		return [3]f64{
			blend_channel(mode, b[0], s[0]),
			blend_channel(mode, b[1], s[1]),
			blend_channel(mode, b[2], s[2]),
		}
	}
	return s
}

// composite_premul_pixel performs exact ISO 32000-1 §11.3.3 compositing on premultiplied
// backdrop (pb) and straight source (cs, alpha_s).
composite_premul_pixel :: proc "contextless" (
	mode: Blend_Mode,
	pb: RGBA_F64,
	cs: [3]f64,
	alpha_s: f64,
) -> RGBA_F64 {
	as := clamp01(alpha_s)
	if as <= 0.0 {
		return pb
	}
	ab := clamp01(pb.a)
	if ab <= 1e-7 {
		return RGBA_F64{
			r = clamp01(cs[0]) * as,
			g = clamp01(cs[1]) * as,
			b = clamp01(cs[2]) * as,
			a = as,
		}
	}

	if mode == .Normal || mode == .Compatible {
		one_minus_as := 1.0 - as
		return RGBA_F64{
			r = one_minus_as * pb.r + as * clamp01(cs[0]),
			g = one_minus_as * pb.g + as * clamp01(cs[1]),
			b = one_minus_as * pb.b + as * clamp01(cs[2]),
			a = ab + as - ab * as,
		}
	}

	inv_ab := 1.0 / ab
	cb := [3]f64{
		clamp01(pb.r * inv_ab),
		clamp01(pb.g * inv_ab),
		clamp01(pb.b * inv_ab),
	}
	s := [3]f64{clamp01(cs[0]), clamp01(cs[1]), clamp01(cs[2])}
	blended := blend_rgb(mode, cb, s)

	one_minus_as := 1.0 - as
	one_minus_ab := 1.0 - ab
	ab_as := ab * as

	return RGBA_F64{
		r = one_minus_as * pb.r + one_minus_ab * (as * s[0]) + ab_as * blended[0],
		g = one_minus_as * pb.g + one_minus_ab * (as * s[1]) + ab_as * blended[1],
		b = one_minus_as * pb.b + one_minus_ab * (as * s[2]) + ab_as * blended[2],
		a = ab + as - ab_as,
	}
}
