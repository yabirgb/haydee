package haydee_raster

import "core:mem"
import "core:simd"
import gfx "../gfx"

MAX_GROUP_DEPTH :: 64

Output_Alpha_Mode :: enum u8 {
	Straight_RGBA8,
	Premul_RGBA8,
}

Band_Surface :: struct {
	pixels:           []gfx.RGBA_F32,
	group_alpha:      []f32,
	initial_backdrop: []gfx.RGBA_F32,
	isolated:         bool,
	knockout:         bool,
	alpha:            f32,
	blend_mode:       gfx.Blend_Mode,
	has_smask:        bool,
	smask_cov:        []f32,
}

band_surface_alloc :: proc(
	w, h: int,
	isolated, knockout: bool,
	alpha: f64,
	blend_mode: gfx.Blend_Mode,
	allocator := context.allocator,
) -> (surf: Band_Surface, ok: bool) {
	n := w * h
	if n <= 0 {
		return {}, false
	}
	pixels, err1 := make([]gfx.RGBA_F32, n, allocator)
	if err1 != nil {
		return {}, false
	}
	ga, err2 := make([]f32, n, allocator)
	if err2 != nil {
		return {}, false
	}
	init_bd: []gfx.RGBA_F32
	if !isolated || knockout {
		err3: mem.Allocator_Error
		init_bd, err3 = make([]gfx.RGBA_F32, n, allocator)
		if err3 != nil {
			return {}, false
		}
	}
	return Band_Surface{
		pixels           = pixels,
		group_alpha      = ga,
		initial_backdrop = init_bd,
		isolated         = isolated,
		knockout         = knockout,
		alpha            = f32(gfx.clamp01(alpha)),
		blend_mode       = blend_mode,
	}, true
}

band_surface_clear_rgba :: proc(surf: ^Band_Surface, clear_color: gfx.RGBA_F64) {
	if surf == nil {
		return
	}
	a := f32(gfx.clamp01(clear_color.a))
	p := gfx.RGBA_F32{
		r = f32(gfx.clamp01(clear_color.r)) * a,
		g = f32(gfx.clamp01(clear_color.g)) * a,
		b = f32(gfx.clamp01(clear_color.b)) * a,
		a = a,
	}
	for &px in surf.pixels {
		px = p
	}
	for &ga in surf.group_alpha {
		ga = a
	}
	for &ib in surf.initial_backdrop {
		ib = p
	}
}

@(private)
simd_blend_normal_premul_pixel :: #force_inline proc "contextless" (
	dst: gfx.RGBA_F32,
	src_premul: simd.f32x4,
	one_minus_a: f32,
) -> gfx.RGBA_F32 {
	d := transmute(simd.f32x4)dst
	s_inv := simd.f32x4{one_minus_a, one_minus_a, one_minus_a, one_minus_a}
	res := simd.fma(d, s_inv, src_premul)
	return transmute(gfx.RGBA_F32)res
}

// composite_coverage_row composites a constant source color with per-pixel geometric
// coverage and optional active soft mask onto surf at row `row`.
composite_coverage_row :: proc(
	surf: ^Band_Surface,
	row, band_w: int,
	geom_cov: []f32,
	smask_row: []f32,
	src_rgba: gfx.RGBA_F64,
	alpha_is_shape: bool,
	blend_mode: gfx.Blend_Mode,
) {
	if surf == nil || row < 0 || band_w <= 0 {
		return
	}
	base := row * band_w
	if base + band_w > len(surf.pixels) {
		return
	}

	src_rgb := [3]f64{
		gfx.clamp01(src_rgba.r),
		gfx.clamp01(src_rgba.g),
		gfx.clamp01(src_rgba.b),
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 {
		return
	}

	has_smask := len(smask_row) >= band_w
	dst_row := surf.pixels[base : base + band_w]
	ga_row  := surf.group_alpha[base : base + band_w]

	if !surf.knockout {
		if blend_mode == .Normal || blend_mode == .Compatible {
			src_unit := simd.f32x4{f32(src_rgb[0]), f32(src_rgb[1]), f32(src_rgb[2]), 1.0}
			obj_a32 := f32(obj_alpha)
			for x in 0..<band_w {
				gcov := geom_cov[x]
				if gcov <= 0.0 {
					continue
				}
				m := smask_row[x] if has_smask else 1.0
				a_eff := gcov * obj_a32 * m
				if a_eff <= 0.0 {
					continue
				}
				if a_eff > 1.0 {
					a_eff = 1.0
				}
				a_vec := simd.f32x4{a_eff, a_eff, a_eff, a_eff}
				dst_row[x] = simd_blend_normal_premul_pixel(dst_row[x], src_unit * a_vec, 1.0 - a_eff)
				ag := ga_row[x]
				ga_row[x] = ag + a_eff - ag * a_eff
			}
			return
		}

		// Non-Normal blend modes (all 16 ISO 32000-1 modes)
		for x in 0..<band_w {
			gcov := f64(geom_cov[x])
			if gcov <= 0.0 {
				continue
			}
			m := f64(smask_row[x]) if has_smask else 1.0
			a_eff := gfx.clamp01(gcov * obj_alpha * m)
			if a_eff <= 0.0 {
				continue
			}
			pb := gfx.RGBA_F64{
				r = f64(dst_row[x].r),
				g = f64(dst_row[x].g),
				b = f64(dst_row[x].b),
				a = f64(dst_row[x].a),
			}
			res := gfx.composite_premul_pixel(blend_mode, pb, src_rgb, a_eff)
			dst_row[x] = gfx.RGBA_F32{f32(res.r), f32(res.g), f32(res.b), f32(res.a)}
			ag := f64(ga_row[x])
			ga_row[x] = f32(ag + a_eff - ag * a_eff)
		}
		return
	}

	// Knockout group compositing (ISO 32000-1 §11.4.6):
	// Composite against group's initial_backdrop, then interpolate by shape fraction.
	init_row := surf.initial_backdrop[base : base + band_w]
	for x in 0..<band_w {
		gcov := gfx.clamp01(f64(geom_cov[x]))
		if gcov <= 0.0 {
			continue
		}
		m := gfx.clamp01(f64(smask_row[x])) if has_smask else 1.0
		shape := gcov * obj_alpha * m if alpha_is_shape else gcov
		opacity := 1.0 if alpha_is_shape else gfx.clamp01(obj_alpha * m)
		if shape <= 0.0 {
			continue
		}

		p0 := gfx.RGBA_F64{
			r = f64(init_row[x].r),
			g = f64(init_row[x].g),
			b = f64(init_row[x].b),
			a = f64(init_row[x].a),
		}
		p_over_0 := gfx.composite_premul_pixel(blend_mode, p0, src_rgb, opacity)
		one_minus_shape := 1.0 - shape

		prev := dst_row[x]
		dst_row[x] = gfx.RGBA_F32{
			r = f32(one_minus_shape * f64(prev.r) + shape * p_over_0.r),
			g = f32(one_minus_shape * f64(prev.g) + shape * p_over_0.g),
			b = f32(one_minus_shape * f64(prev.b) + shape * p_over_0.b),
			a = f32(one_minus_shape * f64(prev.a) + shape * p_over_0.a),
		}
		ga_row[x] = f32(one_minus_shape * f64(ga_row[x]) + shape * opacity)
	}
}

// composite_group_onto_parent closes a transparency group (Isolated or Non-Isolated,
// optional Knockout, optional group SMask) and composites it onto parent per ISO §11.4.
composite_group_onto_parent :: proc(
	child, parent: ^Band_Surface,
	band_w, band_h: int,
	clip: ^Band_Clip_State,
) {
	if child == nil || parent == nil {
		return
	}
	n := band_w * band_h
	if n <= 0 || len(child.pixels) < n || len(parent.pixels) < n {
		return
	}

	group_alpha := f64(child.alpha)
	has_group_smask := child.has_smask && len(child.smask_cov) >= n
	use_clip := clip != nil && clip.kind != .Unclipped

	for row in 0..<band_h {
		if clip != nil && clip.kind == .Empty {
			return
		}
		for x in 0..<band_w {
			idx := row * band_w + x
			ag := gfx.clamp01(f64(child.group_alpha[idx]))
			if ag <= 1e-7 {
				continue
			}

			// Backdrop removal for Non-Isolated groups (ISO 32000-1 §11.4.5)
			p_g: gfx.RGBA_F64
			if child.isolated {
				p_g = gfx.RGBA_F64{
					r = f64(child.pixels[idx].r),
					g = f64(child.pixels[idx].g),
					b = f64(child.pixels[idx].b),
					a = f64(child.pixels[idx].a),
				}
			} else {
				p_n := child.pixels[idx]
				p_0 := child.initial_backdrop[idx]
				one_minus_ag := 1.0 - ag
				p_g = gfx.RGBA_F64{
					r = f64(p_n.r) - one_minus_ag * f64(p_0.r),
					g = f64(p_n.g) - one_minus_ag * f64(p_0.g),
					b = f64(p_n.b) - one_minus_ag * f64(p_0.b),
					a = ag,
				}
			}

			inv_ag := 1.0 / ag
			c_g := [3]f64{
				gfx.clamp01(p_g.r * inv_ag),
				gfx.clamp01(p_g.g * inv_ag),
				gfx.clamp01(p_g.b * inv_ag),
			}

			clip_cov := f64(band_clip_row_coverage(clip, row, x)) if use_clip else 1.0
			smask_val := f64(child.smask_cov[idx]) if has_group_smask else 1.0
			shape_group := ag * clip_cov
			opacity_group := gfx.clamp01(group_alpha * smask_val)
			eff_alpha := gfx.clamp01(shape_group * opacity_group)
			if eff_alpha <= 0.0 {
				continue
			}

			if !parent.knockout {
				pb := gfx.RGBA_F64{
					r = f64(parent.pixels[idx].r),
					g = f64(parent.pixels[idx].g),
					b = f64(parent.pixels[idx].b),
					a = f64(parent.pixels[idx].a),
				}
				res := gfx.composite_premul_pixel(child.blend_mode, pb, c_g, eff_alpha)
				parent.pixels[idx] = gfx.RGBA_F32{f32(res.r), f32(res.g), f32(res.b), f32(res.a)}
				pag := f64(parent.group_alpha[idx])
				parent.group_alpha[idx] = f32(pag + eff_alpha - pag * eff_alpha)
			} else {
				p0 := gfx.RGBA_F64{
					r = f64(parent.initial_backdrop[idx].r),
					g = f64(parent.initial_backdrop[idx].g),
					b = f64(parent.initial_backdrop[idx].b),
					a = f64(parent.initial_backdrop[idx].a),
				}
				p_over_0 := gfx.composite_premul_pixel(child.blend_mode, p0, c_g, opacity_group)
				one_minus_shape := 1.0 - shape_group
				prev := parent.pixels[idx]
				parent.pixels[idx] = gfx.RGBA_F32{
					r = f32(one_minus_shape * f64(prev.r) + shape_group * p_over_0.r),
					g = f32(one_minus_shape * f64(prev.g) + shape_group * p_over_0.g),
					b = f32(one_minus_shape * f64(prev.b) + shape_group * p_over_0.b),
					a = f32(one_minus_shape * f64(prev.a) + shape_group * p_over_0.a),
				}
				parent.group_alpha[idx] = f32(one_minus_shape * f64(parent.group_alpha[idx]) + shape_group * opacity_group)
			}
		}
	}
}

// evaluate_smask_band converts a rendered isolated SMask Band_Surface into per-pixel mask
// weights [0, 1] according to Alpha or Luminosity (with Backdrop Color BC and optional TR).
evaluate_smask_band :: proc(
	sm: gfx.Soft_Mask,
	smask_surf: ^Band_Surface,
	band_w, band_h: int,
	out_mask: []f32,
) {
	n := band_w * band_h
	if n <= 0 || smask_surf == nil || len(out_mask) < n {
		return
	}
	sm_copy := sm
	for i in 0..<n {
		p := smask_surf.pixels[i]
		p64 := gfx.RGBA_F64{f64(p.r), f64(p.g), f64(p.b), f64(p.a)}
		out_mask[i] = f32(gfx.smask_eval_luminosity(&sm_copy, p64))
	}
}

// pack_band_rgba8 converts premultiplied f32 band pixels to 8-bit RGBA using SIMD (core:simd).
pack_band_rgba8 :: proc(
	pixels: []gfx.RGBA_F32,
	out_rgba: []u8,
	alpha_mode: Output_Alpha_Mode,
) {
	n := len(pixels)
	if n == 0 || len(out_rgba) < n * 4 {
		return
	}

	zero  := simd.f32x4{0.0, 0.0, 0.0, 0.0}
	one   := simd.f32x4{1.0, 1.0, 1.0, 1.0}
	scale := simd.f32x4{255.0, 255.0, 255.0, 255.0}
	half  := simd.f32x4{0.5, 0.5, 0.5, 0.5}

	for i in 0..<n {
		p := pixels[i]
		vec := transmute(simd.f32x4)p
		if alpha_mode == .Straight_RGBA8 && p.a > 1e-6 && p.a < 0.999999 {
			inv_a := 1.0 / p.a
			vec = simd.f32x4{p.r * inv_a, p.g * inv_a, p.b * inv_a, p.a}
		} else if alpha_mode == .Straight_RGBA8 && p.a <= 1e-6 {
			vec = zero
		}
		clamped := simd.clamp(vec, zero, one)
		quant := simd.fma(clamped, scale, half)
		arr := simd.to_array(quant)
		base := i * 4
		out_rgba[base + 0] = u8(arr[0])
		out_rgba[base + 1] = u8(arr[1])
		out_rgba[base + 2] = u8(arr[2])
		out_rgba[base + 3] = u8(arr[3])
	}
}
