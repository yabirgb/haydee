package haydee_raster

import "core:math"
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
	group_shape:      []f32,
	track_shape:      bool,
	alpha_is_shape:   bool,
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
	composite_coverage_row_win(surf, 0, 0, band_w, row, 0, band_w, geom_cov, smask_row, src_rgba, alpha_is_shape, blend_mode)
}

@(private)
composite_coverage_row_win :: proc(
	surf: ^Band_Surface,
	surf_ox, surf_oy, surf_w: int,
	row_band_y, x0, x1: int,
	geom_cov: []f32, // aligned to [x0..x1) (length >= x1 - x0)
	smask_row: []f32, // nil or aligned to [x0..x1)
	src_rgba: gfx.RGBA_F64,
	alpha_is_shape: bool,
	blend_mode: gfx.Blend_Mode,
) {
	if surf == nil || surf_w <= 0 || x1 <= x0 {
		return
	}
	lrow := row_band_y - surf_oy
	lx0 := x0 - surf_ox
	lx1 := x1 - surf_ox
	if lrow < 0 || lx0 < 0 || lx1 > surf_w {
		return
	}
	base := lrow * surf_w
	if base + surf_w > len(surf.pixels) {
		return
	}

	src_rgb := [3]f64{
		gfx.clamp01(src_rgba.r),
		gfx.clamp01(src_rgba.g),
		gfx.clamp01(src_rgba.b),
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 && (!surf.knockout || alpha_is_shape) {
		return
	}

	span_len := x1 - x0
	has_smask := len(smask_row) >= span_len
	dst_row := surf.pixels[base + lx0 : base + lx1]
	ga_row  := surf.group_alpha[base + lx0 : base + lx1]
	has_shape_buf := surf.track_shape && len(surf.group_shape) >= base + surf_w
	gs_row := surf.group_shape[base + lx0 : base + lx1] if has_shape_buf else nil

	if !surf.knockout {
		if blend_mode == .Normal || blend_mode == .Compatible {
			src_unit := simd.f32x4{f32(src_rgb[0]), f32(src_rgb[1]), f32(src_rgb[2]), 1.0}
			obj_a32 := f32(obj_alpha)
			for i in 0..<span_len {
				gcov := geom_cov[i]
				if gcov <= 0.0 {
					continue
				}
				m := smask_row[i] if has_smask else 1.0
				a_eff := gcov * obj_a32 * m
				if has_shape_buf {
					sh := min(a_eff if alpha_is_shape else gcov, 1.0)
					gs_row[i] = gs_row[i] + sh - gs_row[i] * sh
				}
				if a_eff <= 0.0 {
					continue
				}
				if a_eff >= 0.999999 {
					dst_row[i] = gfx.RGBA_F32{f32(src_rgb[0]), f32(src_rgb[1]), f32(src_rgb[2]), 1.0}
					ga_row[i] = 1.0
					continue
				}
				a_vec := simd.f32x4{a_eff, a_eff, a_eff, a_eff}
				dst_row[i] = simd_blend_normal_premul_pixel(dst_row[i], src_unit * a_vec, 1.0 - a_eff)
				ag := ga_row[i]
				ga_row[i] = ag + a_eff - ag * a_eff
			}
			return
		}

		for i in 0..<span_len {
			gcov := f64(geom_cov[i])
			if gcov <= 0.0 {
				continue
			}
			m := f64(smask_row[i]) if has_smask else 1.0
			a_eff := gfx.clamp01(gcov * obj_alpha * m)
			if has_shape_buf {
				sh := f32(a_eff if alpha_is_shape else gfx.clamp01(gcov))
				gs_row[i] = gs_row[i] + sh - gs_row[i] * sh
			}
			if a_eff <= 0.0 {
				continue
			}
			pb := gfx.RGBA_F64{
				r = f64(dst_row[i].r),
				g = f64(dst_row[i].g),
				b = f64(dst_row[i].b),
				a = f64(dst_row[i].a),
			}
			res := gfx.composite_premul_pixel(blend_mode, pb, src_rgb, a_eff)
			dst_row[i] = gfx.RGBA_F32{f32(res.r), f32(res.g), f32(res.b), f32(res.a)}
			ag := f64(ga_row[i])
			ga_row[i] = f32(ag + a_eff - ag * a_eff)
		}
		return
	}

	init_row := surf.initial_backdrop[base + lx0 : base + lx1]
	for i in 0..<span_len {
		gcov := gfx.clamp01(f64(geom_cov[i]))
		if gcov <= 0.0 {
			continue
		}
		m := gfx.clamp01(f64(smask_row[i])) if has_smask else 1.0
		shape := gcov * obj_alpha * m if alpha_is_shape else gcov
		opacity := 1.0 if alpha_is_shape else gfx.clamp01(obj_alpha * m)
		if shape <= 0.0 {
			continue
		}
		if has_shape_buf {
			sh := f32(shape)
			gs_row[i] = gs_row[i] + sh - gs_row[i] * sh
		}

		p0 := gfx.RGBA_F64{
			r = f64(init_row[i].r),
			g = f64(init_row[i].g),
			b = f64(init_row[i].b),
			a = f64(init_row[i].a),
		}
		p_over_0 := gfx.composite_premul_pixel(blend_mode, p0, src_rgb, opacity)
		one_minus_shape := 1.0 - shape

		prev := dst_row[i]
		dst_row[i] = gfx.RGBA_F32{
			r = f32(one_minus_shape * f64(prev.r) + shape * p_over_0.r),
			g = f32(one_minus_shape * f64(prev.g) + shape * p_over_0.g),
			b = f32(one_minus_shape * f64(prev.b) + shape * p_over_0.b),
			a = f32(one_minus_shape * f64(prev.a) + shape * p_over_0.a),
		}
		ga_row[i] = f32(one_minus_shape * f64(ga_row[i]) + shape * opacity)
	}
}

// composite_group_onto_parent closes a transparency group (Isolated or Non-Isolated,
// optional Knockout, optional group SMask) and composites it onto parent per ISO §11.4.
composite_group_onto_parent :: proc(
	child, parent: ^Band_Surface,
	band_w, band_h: int,
	clip: ^Band_Clip_State,
) {
	composite_group_onto_parent_win(child, 0, 0, band_w, band_h, parent, 0, 0, band_w, band_h, clip)
}

@(private)
composite_group_onto_parent_win :: proc(
	child: ^Band_Surface,
	c_ox, c_oy, c_w, c_h: int,
	parent: ^Band_Surface,
	p_ox, p_oy, p_w, p_h: int,
	clip: ^Band_Clip_State,
	smask_ref: ^SMask_Ref = nil,
) {
	if child == nil || parent == nil || c_w <= 0 || c_h <= 0 || p_w <= 0 || p_h <= 0 {
		return
	}
	cn := c_w * c_h
	pn := p_w * p_h
	if len(child.pixels) < cn || len(parent.pixels) < pn {
		return
	}

	group_alpha := f64(child.alpha)
	has_legacy_smask := child.has_smask && len(child.smask_cov) >= pn
	use_clip := clip != nil && clip.kind != .Unclipped
	if clip != nil && clip.kind == .Empty {
		return
	}

	x_start := max(c_ox, p_ox)
	x_end   := min(c_ox + c_w, p_ox + p_w)
	y_start := max(c_oy, p_oy)
	y_end   := min(c_oy + c_h, p_oy + p_h)
	if x_start >= x_end || y_start >= y_end {
		return
	}
	child_has_shape := child.track_shape && !child.alpha_is_shape && len(child.group_shape) >= cn
	parent_has_shape := parent.track_shape && len(parent.group_shape) >= pn
	use_exact_rect_clip := use_clip && clip.has_exact_rect
	if use_exact_rect_clip {
		rx0 := max(int(math.floor(clip.exact_rect.x0)), x_start)
		rx1 := min(int(math.ceil(clip.exact_rect.x1)), x_end)
		ry0 := max(int(math.floor(clip.exact_rect.y0)), y_start)
		ry1 := min(int(math.ceil(clip.exact_rect.y1)), y_end)
		if rx0 >= rx1 || ry0 >= ry1 {
			return
		}
		x_start, x_end = rx0, rx1
		y_start, y_end = ry0, ry1
	}
	fast_normal := !parent.knockout && (child.blend_mode == .Normal || child.blend_mode == .Compatible)

	for row in y_start..<y_end {
		c_row := row - c_oy
		p_row := row - p_oy
		row_yc := f64(1.0)
		row_spans: []Clip_Span
		span_idx := 0
		if use_exact_rect_clip {
			row_yc = gfx.clamp01(min(clip.exact_rect.y1, f64(row + 1)) - max(clip.exact_rect.y0, f64(row)))
			if row_yc <= 0.0 {
				continue
			}
		} else if use_clip {
			row_spans = band_clip_active_row(clip, row)
			if len(row_spans) == 0 {
				continue
			}
		}

		for x in x_start..<x_end {
			c_idx := c_row * c_w + (x - c_ox)
			p_idx := p_row * p_w + (x - p_ox)
			ag := gfx.clamp01(f64(child.group_alpha[c_idx]))
			fg_raw := f64(child.group_shape[c_idx]) if child_has_shape else ag
			if ag <= 1e-7 && (!parent.knockout || fg_raw <= 1e-7) {
				continue
			}

			clip_cov := 1.0
			if use_exact_rect_clip {
				fx := f64(x)
				xc := gfx.clamp01(min(clip.exact_rect.x1, fx + 1.0) - max(clip.exact_rect.x0, fx))
				clip_cov = xc * row_yc
				if clip_cov <= 0.0 {
					continue
				}
			} else if use_clip {
				xi := i32(x)
				for span_idx < len(row_spans) && row_spans[span_idx].x1 <= xi {
					span_idx += 1
				}
				if span_idx >= len(row_spans) {
					break
				}
				sp := row_spans[span_idx]
				if xi < sp.x0 {
					continue
				}
				clip_cov = f64(clip_mask_coverage(sp.mask))
				if clip_cov <= 0.0 {
					continue
				}
			}

			smask_val := 1.0
			if smask_ref != nil {
				smask_val = f64(smask_ref_sample(smask_ref, x, row))
			} else if has_legacy_smask {
				smask_val = f64(child.smask_cov[p_idx])
			}

			if fast_normal {
				if parent_has_shape {
					sh := f32(gfx.clamp01(fg_raw * clip_cov))
					parent.group_shape[p_idx] = parent.group_shape[p_idx] + sh - parent.group_shape[p_idx] * sh
				}
				scale := gfx.clamp01(clip_cov * group_alpha * smask_val)
				eff_alpha := gfx.clamp01(ag * scale)
				if eff_alpha <= 0.0 {
					continue
				}
				pr, pg, pb_c: f64
				if child.isolated {
					px_c := child.pixels[c_idx]
					pr = clamp(f64(px_c.r), 0.0, ag)
					pg = clamp(f64(px_c.g), 0.0, ag)
					pb_c = clamp(f64(px_c.b), 0.0, ag)
				} else {
					p_n := child.pixels[c_idx]
					p_0 := child.initial_backdrop[c_idx]
					one_minus_ag := 1.0 - ag
					pr = clamp(f64(p_n.r) - one_minus_ag * f64(p_0.r), 0.0, ag)
					pg = clamp(f64(p_n.g) - one_minus_ag * f64(p_0.g), 0.0, ag)
					pb_c = clamp(f64(p_n.b) - one_minus_ag * f64(p_0.b), 0.0, ag)
				}
				src_pm := simd.f32x4{f32(pr * scale), f32(pg * scale), f32(pb_c * scale), f32(eff_alpha)}
				parent.pixels[p_idx] = simd_blend_normal_premul_pixel(parent.pixels[p_idx], src_pm, f32(1.0 - eff_alpha))
				pag := f64(parent.group_alpha[p_idx])
				parent.group_alpha[p_idx] = f32(pag + eff_alpha - pag * eff_alpha)
				continue
			}

			// Backdrop removal for Non-Isolated groups (ISO 32000-1 §11.4.5)
			c_g := [3]f64{0, 0, 0}
			if ag > 1e-7 {
				p_g: gfx.RGBA_F64
				if child.isolated {
					p_g = gfx.RGBA_F64{
						r = f64(child.pixels[c_idx].r),
						g = f64(child.pixels[c_idx].g),
						b = f64(child.pixels[c_idx].b),
						a = f64(child.pixels[c_idx].a),
					}
				} else {
					p_n := child.pixels[c_idx]
					p_0 := child.initial_backdrop[c_idx]
					one_minus_ag := 1.0 - ag
					p_g = gfx.RGBA_F64{
						r = f64(p_n.r) - one_minus_ag * f64(p_0.r),
						g = f64(p_n.g) - one_minus_ag * f64(p_0.g),
						b = f64(p_n.b) - one_minus_ag * f64(p_0.b),
						a = ag,
					}
				}

				inv_ag := 1.0 / ag
				c_g = [3]f64{
					gfx.clamp01(p_g.r * inv_ag),
					gfx.clamp01(p_g.g * inv_ag),
					gfx.clamp01(p_g.b * inv_ag),
				}
			}

			if !parent.knockout {
				eff_alpha := gfx.clamp01(ag * clip_cov * group_alpha * smask_val)
				if parent_has_shape {
					sh := f32(gfx.clamp01(fg_raw * clip_cov))
					parent.group_shape[p_idx] = parent.group_shape[p_idx] + sh - parent.group_shape[p_idx] * sh
				}
				if eff_alpha <= 0.0 {
					continue
				}
				pb := gfx.RGBA_F64{
					r = f64(parent.pixels[p_idx].r),
					g = f64(parent.pixels[p_idx].g),
					b = f64(parent.pixels[p_idx].b),
					a = f64(parent.pixels[p_idx].a),
				}
				res := gfx.composite_premul_pixel(child.blend_mode, pb, c_g, eff_alpha)
				parent.pixels[p_idx] = gfx.RGBA_F32{f32(res.r), f32(res.g), f32(res.b), f32(res.a)}
				pag := f64(parent.group_alpha[p_idx])
				parent.group_alpha[p_idx] = f32(pag + eff_alpha - pag * eff_alpha)
			} else {
				shape_group := gfx.clamp01(fg_raw * clip_cov)
				if shape_group <= 1e-7 {
					continue
				}
				opacity_group := 0.0
				if ag > 1e-7 && fg_raw > 1e-7 {
					opacity_group = gfx.clamp01((ag / fg_raw) * group_alpha * smask_val)
				}
				if parent_has_shape {
					sh := f32(shape_group)
					parent.group_shape[p_idx] = parent.group_shape[p_idx] + sh - parent.group_shape[p_idx] * sh
				}
				p0 := gfx.RGBA_F64{
					r = f64(parent.initial_backdrop[p_idx].r),
					g = f64(parent.initial_backdrop[p_idx].g),
					b = f64(parent.initial_backdrop[p_idx].b),
					a = f64(parent.initial_backdrop[p_idx].a),
				}
				p_over_0 := gfx.composite_premul_pixel(child.blend_mode, p0, c_g, opacity_group)
				one_minus_shape := 1.0 - shape_group
				prev := parent.pixels[p_idx]
				parent.pixels[p_idx] = gfx.RGBA_F32{
					r = f32(one_minus_shape * f64(prev.r) + shape_group * p_over_0.r),
					g = f32(one_minus_shape * f64(prev.g) + shape_group * p_over_0.g),
					b = f32(one_minus_shape * f64(prev.b) + shape_group * p_over_0.b),
					a = f32(one_minus_shape * f64(prev.a) + shape_group * p_over_0.a),
				}
				parent.group_alpha[p_idx] = f32(one_minus_shape * f64(parent.group_alpha[p_idx]) + shape_group * opacity_group)
			}
		}
	}
}

@(private)
band_surface_copy_backdrop_win :: proc "contextless" (
	dst: ^Band_Surface,
	d_ox, d_oy, d_w, d_h: int,
	src: ^Band_Surface,
	s_ox, s_oy, s_w, s_h: int,
	from_src_initial := false,
) {
	x_start := max(d_ox, s_ox)
	x_end   := min(d_ox + d_w, s_ox + s_w)
	y_start := max(d_oy, s_oy)
	y_end   := min(d_oy + d_h, s_oy + s_h)
	if x_start >= x_end || y_start >= y_end {
		return
	}
	src_buf := src.initial_backdrop if (from_src_initial && len(src.initial_backdrop) >= s_w * s_h) else src.pixels
	span := x_end - x_start
	for row in y_start..<y_end {
		d_off := (row - d_oy) * d_w + (x_start - d_ox)
		s_off := (row - s_oy) * s_w + (x_start - s_ox)
		if !dst.isolated {
			copy(dst.pixels[d_off : d_off + span], src_buf[s_off : s_off + span])
		}
		if len(dst.initial_backdrop) >= d_off + span {
			copy(dst.initial_backdrop[d_off : d_off + span], src_buf[s_off : s_off + span])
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

// pack_band_over_paper_rgba8 composites the isolated page group onto paper_rgba (clear_color)
// and packs to 8-bit RGBA using SIMD (preserving ISO §11.4.7 Page Group blend semantics).
@(private)
pack_band_over_paper_rgba8 :: proc(
	pixels: []gfx.RGBA_F32,
	paper_rgba: gfx.RGBA_F64,
	out_rgba: []u8,
	alpha_mode: Output_Alpha_Mode,
) {
	n := len(pixels)
	if n == 0 || len(out_rgba) < n * 4 {
		return
	}
	pa := f32(gfx.clamp01(paper_rgba.a))
	pr := f32(gfx.clamp01(paper_rgba.r))
	pg := f32(gfx.clamp01(paper_rgba.g))
	pb := f32(gfx.clamp01(paper_rgba.b))
	paper_pm := simd.f32x4{pr * pa, pg * pa, pb * pa, pa}

	// Precompute quantized paper RGBA8 for the fast empty-pixel path (p.a == 0)
	paper_u8: [4]u8
	if alpha_mode == .Straight_RGBA8 {
		if pa <= 1e-6 {
			paper_u8 = {0, 0, 0, 0}
		} else {
			paper_u8 = {
				u8(clamp(int(pr * 255.0 + 0.5), 0, 255)),
				u8(clamp(int(pg * 255.0 + 0.5), 0, 255)),
				u8(clamp(int(pb * 255.0 + 0.5), 0, 255)),
				u8(clamp(int(pa * 255.0 + 0.5), 0, 255)),
			}
		}
	} else {
		paper_u8 = {
			u8(clamp(int(pr * pa * 255.0 + 0.5), 0, 255)),
			u8(clamp(int(pg * pa * 255.0 + 0.5), 0, 255)),
			u8(clamp(int(pb * pa * 255.0 + 0.5), 0, 255)),
			u8(clamp(int(pa * 255.0 + 0.5), 0, 255)),
		}
	}

	zero  := simd.f32x4{0.0, 0.0, 0.0, 0.0}
	one   := simd.f32x4{1.0, 1.0, 1.0, 1.0}
	scale := simd.f32x4{255.0, 255.0, 255.0, 255.0}
	half  := simd.f32x4{0.5, 0.5, 0.5, 0.5}

	out_u32 := ([^]u32)(raw_data(out_rgba))
	paper_packed := transmute(u32)paper_u8

	for i in 0..<n {
		p := pixels[i]
		if p.a <= 1e-6 {
			out_u32[i] = paper_packed
			continue
		}
		if p.a >= 0.999999 {
			vec := transmute(simd.f32x4)p
			clamped := simd.clamp(vec, zero, one)
			quant := simd.fma(clamped, scale, half)
			arr := simd.to_array(quant)
			px_u8 := [4]u8{u8(arr[0]), u8(arr[1]), u8(arr[2]), 255}
			out_u32[i] = transmute(u32)px_u8
			continue
		}
		inv_a := 1.0 - p.a
		vec := simd.fma(paper_pm, simd.f32x4{inv_a, inv_a, inv_a, inv_a}, transmute(simd.f32x4)p)
		out_a := simd.extract(vec, 3)
		if alpha_mode == .Straight_RGBA8 && out_a > 1e-6 && out_a < 0.999999 {
			inv_oa := 1.0 / out_a
			vec = simd.f32x4{simd.extract(vec, 0) * inv_oa, simd.extract(vec, 1) * inv_oa, simd.extract(vec, 2) * inv_oa, out_a}
		} else if alpha_mode == .Straight_RGBA8 && out_a <= 1e-6 {
			vec = zero
		}
		clamped := simd.clamp(vec, zero, one)
		quant := simd.fma(clamped, scale, half)
		arr := simd.to_array(quant)
		px_u8 := [4]u8{u8(arr[0]), u8(arr[1]), u8(arr[2]), u8(arr[3])}
		out_u32[i] = transmute(u32)px_u8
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
