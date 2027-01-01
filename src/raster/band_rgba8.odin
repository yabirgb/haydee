package haydee_raster

import "core:math"
import "core:mem"
import "core:mem/virtual"
import gfx "../gfx"

@(private)
can_use_direct_rgba8 :: proc(
	fb: ^Framebuffer,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	cfg: Band_Config,
) -> bool {
	if fb == nil || hot == nil || cold == nil {
		return false
	}
	if fb.alpha_mode != .Straight_RGBA8 || cfg.preserve_fb || cfg.clear_color.a < 0.999999 {
		return false
	}
	kinds := hot.kinds
	flags := hot.flags
	pids  := hot.payload_ids
	bboxes := hot.bboxes
	for i in 0..<hot.count {
		k := kinds[i]
		#partial switch k {
		case .Fill_Path, .Stroke_Path:
			if hot_flag_has(flags[i], .Alpha_Is_Shape) {
				return false
			}
			d := &cold.draws[pids[i]]
			if d.blend_mode != .Normal && d.blend_mode != .Compatible {
				return false
			}
			// Keep RGBA_F32 for ultra-low-alpha accumulations (e.g. CA=0.002) where 8-bit quantization drifts
			if d.color.a > 0.0 && d.color.a < 0.05 {
				return false
			}
			// Keep RGBA_F32 when subpixel conflation could apply (< 1.5px fills)
			if k == .Fill_Path {
				bb := bboxes[i]
				if bb.x1 - bb.x0 < 1.5 || bb.y1 - bb.y0 < 1.5 {
					return false
				}
			}
		case .Fill_Shading:
			if hot_flag_has(flags[i], .Alpha_Is_Shape) || !hot_flag_has(flags[i], .Has_Shading_Shape) {
				return false
			}
			d := &cold.draws[pids[i]]
			if d.shading == nil || d.shading.img_w <= 0 || d.shading.img_h <= 0 {
				return false
			}
			if d.blend_mode != .Normal && d.blend_mode != .Compatible {
				return false
			}
			if d.color.a > 0.0 && d.color.a < 0.05 {
				return false
			}
			bb := bboxes[i]
			if bb.x1 - bb.x0 < 1.5 || bb.y1 - bb.y0 < 1.5 {
				return false
			}
		case .Clip_Path, .Save_State, .Restore_State:
			// Supported directly in RGBA8 path
		case:
			return false
		}
	}
	return true
}

@(private)
pack_opaque_rgba8 :: #force_inline proc "contextless" (r, g, b: f64) -> u32 {
	px := [4]u8{
		u8(clamp(int(gfx.clamp01(r) * 255.0 + 0.5), 0, 255)),
		u8(clamp(int(gfx.clamp01(g) * 255.0 + 0.5), 0, 255)),
		u8(clamp(int(gfx.clamp01(b) * 255.0 + 0.5), 0, 255)),
		255,
	}
	return transmute(u32)px
}

@(private)
blend_rgba8_over_opaque :: #force_inline proc "contextless" (dst_px: u32, sr, sg, sb, ia: u32) -> u32 {
	inv := 255 - ia
	d := transmute([4]u8)dst_px
	r := sr * ia + u32(d[0]) * inv + 127
	g := sg * ia + u32(d[1]) * inv + 127
	b := sb * ia + u32(d[2]) * inv + 127
	out := [4]u8{
		u8((r + 1 + (r >> 8)) >> 8),
		u8((g + 1 + (g >> 8)) >> 8),
		u8((b + 1 + (b >> 8)) >> 8),
		255,
	}
	return transmute(u32)out
}

@(private)
composite_rect_rgba8 :: proc(
	fb: ^Framebuffer,
	band_y0_i: int,
	rx0, ry0, rx1, ry1: f64,
	win: Surf_Window,
	clip: ^Band_Clip_State,
	src_rgba: gfx.RGBA_F64,
	repeat_count: int,
) {
	eff_rx0, eff_ry0, eff_rx1, eff_ry1 := rx0, ry0, rx1, ry1
	exact_clipped := false
	if clip != nil {
		if clip.kind == .Empty {
			return
		}
		if clip.kind == .Masked && clip.has_exact_rect {
			eff_rx0 = max(eff_rx0, clip.exact_rect.x0)
			eff_ry0 = max(eff_ry0, clip.exact_rect.y0)
			eff_rx1 = min(eff_rx1, clip.exact_rect.x1)
			eff_ry1 = min(eff_ry1, clip.exact_rect.y1)
			exact_clipped = true
		}
	}
	if eff_rx1 <= eff_rx0 || eff_ry1 <= eff_ry0 || surf_window_empty(win) {
		return
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 {
		return
	}

	ix0 := max(int(math.floor(eff_rx0)), win.x0)
	ix1 := min(int(math.ceil(eff_rx1)), win.x1)
	iy0 := max(int(math.floor(eff_ry0)), win.y0)
	iy1 := min(int(math.ceil(eff_ry1)), win.y1)
	if ix1 <= ix0 || iy1 <= iy0 {
		return
	}

	sr := u32(clamp(int(gfx.clamp01(src_rgba.r) * 255.0 + 0.5), 0, 255))
	sg := u32(clamp(int(gfx.clamp01(src_rgba.g) * 255.0 + 0.5), 0, 255))
	sb := u32(clamp(int(gfx.clamp01(src_rgba.b) * 255.0 + 0.5), 0, 255))
	solid_px := transmute(u32)[4]u8{u8(sr), u8(sg), u8(sb), 255}

	mid_x0 := max(int(math.ceil(eff_rx0)), ix0)
	mid_x1 := min(int(math.floor(eff_rx1)), ix1)

	eff_a_from_cov :: #force_inline proc "contextless" (cov, alpha: f64, rep: int) -> f64 {
		p := cov * alpha
		if rep > 1 {
			return 1.0 - pow_f64_int(max(1.0 - p, 0.0), rep)
		}
		return p
	}

	for row in iy0..<iy1 {
		y_cov := gfx.clamp01(min(eff_ry1, f64(row + 1)) - max(eff_ry0, f64(row)))
		if y_cov <= 0.0 {
			continue
		}
		dst_off := (band_y0_i + row) * fb.stride
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + fb.width * 4]))

		if clip == nil || clip.kind == .Unclipped || exact_clipped {
			if ix0 < mid_x0 && ix0 < ix1 {
				xc := gfx.clamp01(min(eff_rx1, f64(ix0 + 1)) - max(eff_rx0, f64(ix0)))
				ae := eff_a_from_cov(xc * y_cov, obj_alpha, repeat_count)
				ia := u32(ae * 255.0 + 0.5)
				if ia >= 255 {
					dst_u32[ix0] = solid_px
				} else if ia > 0 {
					dst_u32[ix0] = blend_rgba8_over_opaque(dst_u32[ix0], sr, sg, sb, ia)
				}
			}
			if mid_x1 > mid_x0 {
				ae := eff_a_from_cov(y_cov, obj_alpha, repeat_count)
				ia := u32(ae * 255.0 + 0.5)
				if ia >= 255 {
					for x in mid_x0..<mid_x1 {
						dst_u32[x] = solid_px
					}
				} else if ia > 0 {
					for x in mid_x0..<mid_x1 {
						dst_u32[x] = blend_rgba8_over_opaque(dst_u32[x], sr, sg, sb, ia)
					}
				}
			}
			if ix1 > mid_x1 && ix1 - 1 >= mid_x0 {
				rx_last := ix1 - 1
				xc := gfx.clamp01(min(eff_rx1, f64(rx_last + 1)) - max(eff_rx0, f64(rx_last)))
				ae := eff_a_from_cov(xc * y_cov, obj_alpha, repeat_count)
				ia := u32(ae * 255.0 + 0.5)
				if ia >= 255 {
					dst_u32[rx_last] = solid_px
				} else if ia > 0 {
					dst_u32[rx_last] = blend_rgba8_over_opaque(dst_u32[rx_last], sr, sg, sb, ia)
				}
			}
		} else {
			spans := band_clip_active_row(clip, row)
			for sp in spans {
				s0 := max(int(sp.x0), ix0)
				s1 := min(int(sp.x1), ix1)
				if s1 <= s0 {
					continue
				}
				clip_c := f64(clip_mask_coverage(sp.mask))
				if clip_c <= 0.0 {
					continue
				}
				for x in s0..<s1 {
					xc := gfx.clamp01(min(eff_rx1, f64(x + 1)) - max(eff_rx0, f64(x)))
					ae := eff_a_from_cov(xc * y_cov * clip_c, obj_alpha, repeat_count)
					ia := u32(ae * 255.0 + 0.5)
					if ia >= 255 {
						dst_u32[x] = solid_px
					} else if ia > 0 {
						dst_u32[x] = blend_rgba8_over_opaque(dst_u32[x], sr, sg, sb, ia)
					}
				}
			}
		}
	}
}

@(private="file")
Clip_Seam_Cache :: struct {
	valid:  bool,
	edge_x: f64,
	px:     int,
	y0, y1: int,
	bg:     [DEFAULT_BAND_HEIGHT][4]u8,
	fg:     [3]f32,
	cov1:   [DEFAULT_BAND_HEIGHT]f32,
}

@(private)
composite_cov_window_rgba8 :: proc(
	fb: ^Framebuffer,
	band_y0_i: int,
	cov_win: []f32,
	draw_win: Surf_Window,
	clip: ^Band_Clip_State,
	src_rgba: gfx.RGBA_F64,
	repeat_count: int,
	seam: ^Clip_Seam_Cache = nil,
) {
	if surf_window_empty(draw_win) || (clip != nil && clip.kind == .Empty) {
		return
	}
	obj_alpha := gfx.clamp01(src_rgba.a)
	if obj_alpha <= 0.0 {
		return
	}
	dw := draw_win.x1 - draw_win.x0
	use_clip := clip != nil && clip.kind != .Unclipped

	sr := u32(clamp(int(gfx.clamp01(src_rgba.r) * 255.0 + 0.5), 0, 255))
	sg := u32(clamp(int(gfx.clamp01(src_rgba.g) * 255.0 + 0.5), 0, 255))
	sb := u32(clamp(int(gfx.clamp01(src_rgba.b) * 255.0 + 0.5), 0, 255))
	solid_px := transmute(u32)[4]u8{u8(sr), u8(sg), u8(sb), 255}
	obj_a32 := f32(obj_alpha)
	opaque_src := obj_a32 >= 0.999999 && repeat_count <= 1

	match_seam := false
	record_seam := false
	rec_edge_x := 0.0
	rec_px := -1
	if seam != nil {
		if opaque_src && use_clip && clip.has_exact_rect && draw_win.y1 <= DEFAULT_BAND_HEIGHT {
			r := clip.exact_rect
			if seam.valid &&
			   (abs(r.x0 - seam.edge_x) <= 1e-3 || abs(r.x1 - seam.edge_x) <= 1e-3) &&
			   seam.px >= draw_win.x0 && seam.px < draw_win.x1 {
				match_seam = true
			} else {
				f1 := r.x1 - math.floor(r.x1)
				f0 := r.x0 - math.floor(r.x0)
				if f1 > 1e-4 && f1 < 1.0 - 1e-4 {
					px := int(math.floor(r.x1))
					if px >= draw_win.x0 && px < draw_win.x1 {
						record_seam = true
						rec_edge_x = r.x1
						rec_px = px
					}
				} else if f0 > 1e-4 && f0 < 1.0 - 1e-4 {
					px := int(math.floor(r.x0))
					if px >= draw_win.x0 && px < draw_win.x1 {
						record_seam = true
						rec_edge_x = r.x0
						rec_px = px
					}
				}
			}
		}
		if !match_seam {
			seam.valid = false
		}
	}

	if record_seam {
		seam.edge_x = rec_edge_x
		seam.px = rec_px
		seam.y0 = draw_win.y0
		seam.y1 = draw_win.y1
		seam.fg = {f32(sr), f32(sg), f32(sb)}
		for row in draw_win.y0..<draw_win.y1 {
			off := (band_y0_i + row) * fb.stride + rec_px * 4
			seam.bg[row] = {fb.pixels[off], fb.pixels[off + 1], fb.pixels[off + 2], fb.pixels[off + 3]}
		}
	}

	for row in draw_win.y0..<draw_win.y1 {
		lrow := row - draw_win.y0
		row_cov := cov_win[lrow * dw : (lrow + 1) * dw]
		if use_clip {
			band_clip_mask_row_window(clip, row, draw_win.x0, draw_win.x1, row_cov)
		}

		dst_off := (band_y0_i + row) * fb.stride + draw_win.x0 * 4
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + dw * 4]))

		if opaque_src {
			i := 0
			#no_bounds_check for i + 4 <= dw {
				if i + 8 <= dw {
					z0 := (^u64)(&row_cov[i])^ | (^u64)(&row_cov[i + 2])^
					z1 := (^u64)(&row_cov[i + 4])^ | (^u64)(&row_cov[i + 6])^
					if (z0 | z1) == 0 {
						i += 8
						continue
					}
				}
				if ((^u64)(&row_cov[i])^ | (^u64)(&row_cov[i + 2])^) == 0 {
					i += 4
					continue
				}
				c0 := row_cov[i]
				c1 := row_cov[i + 1]
				c2 := row_cov[i + 2]
				c3 := row_cov[i + 3]
				if c0 >= 0.999999 && c1 >= 0.999999 && c2 >= 0.999999 && c3 >= 0.999999 {
					dst_u32[i]     = solid_px
					dst_u32[i + 1] = solid_px
					dst_u32[i + 2] = solid_px
					dst_u32[i + 3] = solid_px
					i += 4
					continue
				}
				for k in 0..<4 {
					c := row_cov[i + k]
					if c <= 0.0 {
						continue
					}
					if c >= 0.999999 {
						dst_u32[i + k] = solid_px
					} else {
						ia := u32(c * 255.0 + 0.5)
						if ia >= 255 {
							dst_u32[i + k] = solid_px
						} else if ia > 0 {
							dst_u32[i + k] = blend_rgba8_over_opaque(dst_u32[i + k], sr, sg, sb, ia)
						}
					}
				}
				i += 4
			}
			for i < dw {
				c := row_cov[i]
				if c > 0.0 {
					if c >= 0.999999 {
						dst_u32[i] = solid_px
					} else {
						ia := u32(c * 255.0 + 0.5)
						if ia >= 255 {
							dst_u32[i] = solid_px
						} else if ia > 0 {
							dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
						}
					}
				}
				i += 1
			}
		} else if repeat_count <= 1 {
			for i in 0..<dw {
				c := row_cov[i]
				if c <= 0.0 {
					continue
				}
				ia := u32(c * obj_a32 * 255.0 + 0.5)
				if ia >= 255 {
					dst_u32[i] = solid_px
				} else if ia > 0 {
					dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
				}
			}
		} else {
			for i in 0..<dw {
				c := row_cov[i]
				if c <= 0.0 {
					continue
				}
				p := f64(c) * obj_alpha
				ae := 1.0 - pow_f64_int(max(1.0 - p, 0.0), repeat_count)
				ia := u32(ae * 255.0 + 0.5)
				if ia >= 255 {
					dst_u32[i] = solid_px
				} else if ia > 0 {
					dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
				}
			}
		}

		if record_seam {
			seam.cov1[row] = row_cov[rec_px - draw_win.x0]
		} else if match_seam && row >= seam.y0 && row < seam.y1 {
			c1 := seam.cov1[row]
			c2 := row_cov[seam.px - draw_win.x0]
			if c1 > 0.0 && c2 > 0.0 {
				c_tot := min(f32(1.0), c1 + c2)
				rem := max(f32(0.0), 1.0 - c_tot)
				bg := seam.bg[row]
				or := clamp(int(c1 * seam.fg[0] + c2 * f32(sr) + rem * f32(bg[0]) + 0.5), 0, 255)
				og := clamp(int(c1 * seam.fg[1] + c2 * f32(sg) + rem * f32(bg[1]) + 0.5), 0, 255)
				ob := clamp(int(c1 * seam.fg[2] + c2 * f32(sb) + rem * f32(bg[2]) + 0.5), 0, 255)
				dst_u32[seam.px - draw_win.x0] = transmute(u32)[4]u8{u8(or), u8(og), u8(ob), 255}
			}
		}
	}
	if record_seam {
		seam.valid = true
	} else if match_seam {
		seam.valid = false
	}
}

// composite_image_rgba8 composites a direct-image Shading_Desc directly onto an RGBA8 framebuffer
// without per-pixel shading callbacks, f64 Band_Surface, isolated groups, or SMasks.
@(private)
composite_image_rgba8 :: proc(
	fb: ^Framebuffer,
	band_y0_i: int,
	sh: ^Shading_Desc,
	eff_ctm: gfx.Matrix_2D,
	draw_win: Surf_Window,
	clip: ^Band_Clip_State,
	alpha: f64,
	cov_buf: []f32,
	has_cov_buf: bool,
) {
	if sh == nil || sh.img_w <= 0 || sh.img_h <= 0 || alpha <= 0.0 {
		return
	}
	inv_ctm, ok_inv := gfx.matrix_invert(eff_ctm)
	if !ok_inv {
		return
	}
	dw := draw_win.x1 - draw_win.x0
	if dw <= 0 || draw_win.y1 <= draw_win.y0 {
		return
	}
	use_clip := clip != nil && clip.kind == .Masked
	opaque_alpha := alpha >= 0.999999

	// Ultra-fast 1:1 axis-aligned RGBA8 sprite blit (e.g. cached shared Form XObjects like pergamino /Al3)
	is_axis := abs(inv_ctm.b) < 1e-9 && abs(inv_ctm.c) < 1e-9
	if is_axis && !use_clip && !has_cov_buf && len(sh.img_rgba_u8) >= sh.img_w * sh.img_h * 4 {
		iw := sh.img_w
		ih := sh.img_h
		du := inv_ctm.a * f64(iw)
		dv := -inv_ctm.d * f64(ih)
		if abs(du - 1.0) < 1e-3 && abs(dv - 1.0) < 1e-3 && opaque_alpha {
			// Exact 1:1 forward pixel-aligned copy/blend!
			u_start := (inv_ctm.a * (f64(draw_win.x0) + 0.5) + inv_ctm.e) * f64(iw)
			ix0 := int(math.floor(u_start))
			pxs := sh.img_rgba_u8
			for row in draw_win.y0..<draw_win.y1 {
				y_dev := f64(band_y0_i + row) + 0.5
				v_f := (1.0 - (inv_ctm.d * y_dev + inv_ctm.f)) * f64(ih)
				iy := int(math.floor(v_f))
				if iy < 0 || iy >= ih {
					continue
				}
				dst_off := (band_y0_i + row) * fb.stride + draw_win.x0 * 4
				dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + dw * 4]))
				src_row_base := iy * iw
				#no_bounds_check for i in 0..<dw {
					ix := ix0 + i
					if ix < 0 || ix >= iw {
						continue
					}
					soff := (src_row_base + ix) * 4
					a := u32(pxs[soff + 3])
					if a == 0 {
						continue
					}
					if a == 255 {
						dst_u32[i] = (^u32)(&pxs[soff])^
					} else {
						dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], u32(pxs[soff]), u32(pxs[soff + 1]), u32(pxs[soff + 2]), a)
					}
				}
			}
			return
		}
	}

	// General direct RGBA8 image rasterization (supports arbitrary CTM, scaling, interpolation, clip, shape cov)
	for row in draw_win.y0..<draw_win.y1 {
		lrow := row - draw_win.y0
		row_cov: []f32
		if has_cov_buf {
			row_cov = cov_buf[lrow * dw : (lrow + 1) * dw]
			if use_clip {
				band_clip_mask_row_window(clip, row, draw_win.x0, draw_win.x1, row_cov)
			}
		} else if use_clip {
			row_cov = cov_buf[lrow * dw : (lrow + 1) * dw]
			for i in 0..<dw { row_cov[i] = 1.0 }
			band_clip_mask_row_window(clip, row, draw_win.x0, draw_win.x1, row_cov)
		}

		y_dev := f64(band_y0_i + row) + 0.5
		dst_off := (band_y0_i + row) * fb.stride + draw_win.x0 * 4
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + dw * 4]))

		u := inv_ctm.a * (f64(draw_win.x0) + 0.5) + inv_ctm.c * y_dev + inv_ctm.e
		v := inv_ctm.b * (f64(draw_win.x0) + 0.5) + inv_ctm.d * y_dev + inv_ctm.f
		du_dx := inv_ctm.a
		dv_dx := inv_ctm.b

		#no_bounds_check for i in 0..<dw {
			c := row_cov[i] if (has_cov_buf || use_clip) else f32(1.0)
			if c > 0.0 && u >= -1e-6 && u <= 1.0 + 1e-6 && v >= -1e-6 && v <= 1.0 + 1e-6 {
				col := sample_direct_image_rgba(sh, u, v)
				eff_a := col.a * f64(c)
				if !opaque_alpha {
					eff_a *= alpha
				}
				ia := u32(clamp(int(eff_a * 255.0 + 0.5), 0, 255))
				if ia >= 255 {
					dst_u32[i] = pack_opaque_rgba8(col.r, col.g, col.b)
				} else if ia > 0 {
					sr := u32(clamp(int(gfx.clamp01(col.r) * 255.0 + 0.5), 0, 255))
					sg := u32(clamp(int(gfx.clamp01(col.g) * 255.0 + 0.5), 0, 255))
					sb := u32(clamp(int(gfx.clamp01(col.b) * 255.0 + 0.5), 0, 255))
					dst_u32[i] = blend_rgba8_over_opaque(dst_u32[i], sr, sg, sb, ia)
				}
			}
			u += du_dx
			v += dv_dx
		}
	}
}

@(private)
exec_single_draw_cmd_rgba8 :: proc(
	fb: ^Framebuffer,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	cmd_idx: int,
	cur_clip: ^Band_Clip_State,
	band_y0_i, band_w, band_h: int,
	scratch: ^Scanline_Scratch,
	edges: ^[dynamic]Band_Edge,
	cov_buf: []f32,
	dot_cov_buf: ^[]f32,
	dot_cov_zeroed: ^bool,
	arena: ^virtual.Arena,
	repeat_count: int = 1,
	seam: ^Clip_Seam_Cache = nil,
	giant_cache: ^Giant_Path_Edge_Cache = nil,
	glyph_plan: ^Page_Glyph_Plan = nil,
) {
	if cur_clip.kind == .Empty {
		return
	}
	kind   := hot.kinds[cmd_idx]
	dev_bb := hot.bboxes[cmd_idx]
	flags  := hot.flags[cmd_idx]
	band_y0 := f64(band_y0_i)
	band_y1 := f64(band_y0_i + band_h)

	if !hot_flag_has(flags, .Is_Unbounded) {
		if gfx.rect_is_empty(dev_bb) || dev_bb.y1 <= band_y0 || dev_bb.y0 >= band_y1 {
			return
		}
		if kind == .Stroke_Path && (dev_bb.x0 >= f64(band_w) || dev_bb.x1 <= 0.0) {
			return
		}
	}

	draw := &cold.draws[hot.payload_ids[cmd_idx]]
	if draw.color.a <= 0.0 {
		return
	}
	eff_ctm := cold.ctms[hot.ctm_ids[cmd_idx]]
	root_win := Surf_Window{0, 0, band_w, band_h}
	draw_win := clip_intersect_surf_window(root_win, cur_clip)
	draw_win = surf_window_intersect(draw_win, Surf_Window{
		x0 = int(math.floor(dev_bb.x0)),
		y0 = int(math.floor(dev_bb.y0)) - band_y0_i,
		x1 = int(math.ceil(dev_bb.x1)),
		y1 = int(math.ceil(dev_bb.y1)) - band_y0_i,
	})
	if surf_window_empty(draw_win) {
		return
	}

	#partial switch kind {
	case .Fill_Path:
		if hot_flag_has(flags, .Is_Rect) {
			if seam != nil { seam.valid = false }
			composite_rect_rgba8(fb, band_y0_i, dev_bb.x0, dev_bb.y0 - band_y0, dev_bb.x1, dev_bb.y1 - band_y0, draw_win, cur_clip, draw.color, repeat_count)
			return
		}
		if glyph_plan != nil && cmd_idx < len(glyph_plan.cmd_slot) {
			if gslot := glyph_plan.cmd_slot[cmd_idx]; gslot >= 0 {
				if composite_glyph_mask_rgba8(fb, band_y0_i, glyph_plan.masks[gslot], int(math.floor(eff_ctm.e)), int(math.floor(eff_ctm.f)), draw_win, cur_clip, draw.color, repeat_count) {
					if seam != nil { seam.valid = false }
					return
				}
			}
		}
		if gp_edges, ok_gp := lookup_giant_path_edges(giant_cache, cmd_idx); ok_gp {
			if len(gp_edges) == 0 {
				return
			}
			rasterize_compact_page_edges_window(gp_edges, draw.rule, band_y0_i, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf)
		} else {
			clear(edges)
			flatness := draw.flatness if draw.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(edges, draw.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
			if len(edges^) == 0 {
				return
			}
			rasterize_band_edges_window(edges^[:], draw.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
		}
		if draw.opaque_repetitions > 1 {
			// Preserve the regular RGBA8 rounding at each paint. A fixed
			// point stays fixed for every remaining copy of this fill.
			sr := u32(gfx.clamp01(draw.color.r)*255 + 0.5)
			sg := u32(gfx.clamp01(draw.color.g)*255 + 0.5)
			sb := u32(gfx.clamp01(draw.color.b)*255 + 0.5)
			w := draw_win.x1-draw_win.x0
			for y in draw_win.y0..<draw_win.y1 {
				row := ([^]u32)(raw_data(fb.pixels[(band_y0_i+y)*fb.stride:]))
				for x in draw_win.x0..<draw_win.x1 {
					c := cov_buf[(y-draw_win.y0)*w+x-draw_win.x0]
					if c <= 0 { continue }
					alpha := u32(c*255 + 0.5)
					if alpha >= 255 {
						row[x] = pack_opaque_rgba8(draw.color.r, draw.color.g, draw.color.b)
						continue
					}
					v := row[x]
					for _ in 0..<draw.opaque_repetitions {
						next := blend_rgba8_over_opaque(v, sr, sg, sb, alpha)
						if next == v { break }
						v = next
					}
					row[x] = v
				}
			}
			return
		}
		composite_cov_window_rgba8(fb, band_y0_i, cov_buf, draw_win, cur_clip, draw.color, repeat_count, seam)

	case .Stroke_Path:
		clear(edges)
		if draw.stroke_style.line_cap == .Round && len(dot_cov_buf^) == 0 {
			dot_cov_buf^ = make([]f32, band_w * band_h, virtual.arena_allocator(arena))
		}
		flatness := draw.flatness if draw.flatness > 0.0 else 1.0
		cov_scale, has_dots := flatten_stroke_with_dot_cov(
			edges,
			dot_cov_buf^,
			dot_cov_zeroed,
			draw.path,
			draw.stroke_style,
			eff_ctm,
			0.0,
			band_y0,
			band_w,
			band_h,
			flatness,
		)
		if (len(edges^) == 0 && !has_dots) || cov_scale <= 0.0 {
			if has_dots { dot_cov_zeroed^ = false }
			return
		}
		dw := draw_win.x1 - draw_win.x0
		dev_width := draw.stroke_style.line_width * gfx.matrix_max_scale(eff_ctm)
		if len(edges^) > 0 {
			rasterize_band_edges_window(edges^[:], .Non_Zero, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, cov_scale, micro_hairline = (dev_width > 0.0 && dev_width < 0.05))
			if has_dots {
				scale_f := f32(gfx.clamp01(cov_scale))
				for row in draw_win.y0..<draw_win.y1 {
					d_off := (row - draw_win.y0) * dw
					b_off := row * band_w + draw_win.x0
					for x in 0..<dw {
						dc := dot_cov_buf^[b_off + x]
						if dc > 0.0 {
							cov_buf[d_off + x] = min(1.0, cov_buf[d_off + x] + dc * scale_f)
						}
					}
				}
				clear_dot_cov_after_draw(dot_cov_buf^, dot_cov_zeroed, dev_bb, band_y0_i, band_w, band_h)
			}
			composite_cov_window_rgba8(fb, band_y0_i, cov_buf, draw_win, cur_clip, draw.color, repeat_count)
		} else {
			scale_f := f32(gfx.clamp01(cov_scale))
			for row in draw_win.y0..<draw_win.y1 {
				d_off := (row - draw_win.y0) * dw
				b_off := row * band_w + draw_win.x0
				for x in 0..<dw {
					cov_buf[d_off + x] = dot_cov_buf^[b_off + x] * scale_f
				}
			}
			clear_dot_cov_after_draw(dot_cov_buf^, dot_cov_zeroed, dev_bb, band_y0_i, band_w, band_h)
			composite_cov_window_rgba8(fb, band_y0_i, cov_buf, draw_win, cur_clip, draw.color, repeat_count)
		}

	case .Fill_Shading:
		if draw.shading == nil || draw.shading.img_w <= 0 || draw.shading.img_h <= 0 {
			return
		}
		if seam != nil { seam.valid = false }
		sh_ctm := draw.pattern_base_ctm if hot_flag_has(flags, .Has_Pattern_Base_Ctm) else eff_ctm
		if hot_flag_has(flags, .Is_Rect) {
			aligned := abs(dev_bb.x0 - math.round(dev_bb.x0)) < 1e-4 &&
			           abs(dev_bb.y0 - math.round(dev_bb.y0)) < 1e-4 &&
			           abs(dev_bb.x1 - math.round(dev_bb.x1)) < 1e-4 &&
			           abs(dev_bb.y1 - math.round(dev_bb.y1)) < 1e-4
			if aligned {
				composite_image_rgba8(fb, band_y0_i, draw.shading, sh_ctm, draw_win, cur_clip, draw.color.a, cov_buf, false)
			} else {
				dw := draw_win.x1 - draw_win.x0
				ry0 := dev_bb.y0 - band_y0
				ry1 := dev_bb.y1 - band_y0
				for row in draw_win.y0..<draw_win.y1 {
					yc := gfx.clamp01(min(ry1, f64(row + 1)) - max(ry0, f64(row)))
					r_off := (row - draw_win.y0) * dw
					if yc <= 0.0 {
						mem.zero_slice(cov_buf[r_off : r_off + dw])
						continue
					}
					for px in draw_win.x0..<draw_win.x1 {
						xc := gfx.clamp01(min(dev_bb.x1, f64(px + 1)) - max(dev_bb.x0, f64(px)))
						cov_buf[r_off + (px - draw_win.x0)] = f32(xc * yc)
					}
				}
				composite_image_rgba8(fb, band_y0_i, draw.shading, sh_ctm, draw_win, cur_clip, draw.color.a, cov_buf, true)
			}
		} else {
			clear(edges)
			flatness := draw.flatness if draw.flatness > 0.0 else 1.0
			flatten_path_to_band_edges(edges, draw.path, eff_ctm, 0.0, band_y0, draw_win.x1, band_h, flatness)
			if len(edges^) == 0 {
				return
			}
			rasterize_band_edges_window(edges^[:], draw.rule, band_w, band_h, draw_win.x0, draw_win.y0, draw_win.x1, draw_win.y1, scratch, cov_buf, 1.0)
			composite_image_rgba8(fb, band_y0_i, draw.shading, sh_ctm, draw_win, cur_clip, draw.color.a, cov_buf, true)
		}
	}
}

@(private)
render_single_band_rgba8 :: proc(
	fb: ^Framebuffer,
	hot: ^Hot_Cmd_SoA,
	cold: ^Cold_Cmd_Payloads,
	clear_color: gfx.RGBA_F64,
	band_y0_i, band_h: int,
	arena: ^virtual.Arena,
	scratch_arena: ^virtual.Arena,
	plan: ^Shortcut_Plan = nil,
	giant_cache: ^Giant_Path_Edge_Cache = nil,
	glyph_plan: ^Page_Glyph_Plan = nil,
) {
	band_w := fb.width
	paper_packed := pack_opaque_rgba8(clear_color.r, clear_color.g, clear_color.b)
	paper_v4 := #simd[4]u32{paper_packed, paper_packed, paper_packed, paper_packed}
	for row in 0..<band_h {
		dst_off := (band_y0_i + row) * fb.stride
		dst_u32 := ([^]u32)(raw_data(fb.pixels[dst_off : dst_off + band_w * 4]))
		x := 0
		#no_bounds_check for x + 4 <= band_w {
			(^#simd[4]u32)(&dst_u32[x])^ = paper_v4
			x += 4
		}
		#no_bounds_check for x < band_w {
			dst_u32[x] = paper_packed
			x += 1
		}
	}

	if hot == nil || cold == nil || hot.count <= 0 {
		return
	}

	// Quick band-overlap check before touching arenas/scratch buffers
	has_any_in_band := false
	by0 := f64(band_y0_i)
	by1 := f64(band_y0_i + band_h)
	kinds := hot.kinds
	flags := hot.flags
	bboxes := hot.bboxes
	for ci in 0..<hot.count {
		k := kinds[ci]
		if k != .Fill_Path && k != .Stroke_Path && k != .Fill_Shading {
			continue
		}
		if hot_flag_has(flags[ci], .Is_Unbounded) {
			has_any_in_band = true
			break
		}
		bb := bboxes[ci]
		if bb.y1 > by0 && bb.y0 < by1 && bb.x1 > 0.0 && bb.x0 < f64(band_w) {
			has_any_in_band = true
			break
		}
	}
	if !has_any_in_band {
		return
	}

	virtual.arena_free_all(arena)
	virtual.arena_free_all(scratch_arena)
	alloc := virtual.arena_allocator(arena)
	scratch_alloc := virtual.arena_allocator(scratch_arena)

	prev_temp := context.temp_allocator
	context.temp_allocator = scratch_alloc
	defer context.temp_allocator = prev_temp

	cur_clip: Band_Clip_State
	band_clip_init(&cur_clip, band_w, band_h, alloc)

	scratch: Scanline_Scratch
	scanline_scratch_init(&scratch, band_w, alloc)

	edges := make([dynamic]Band_Edge, 0, 256, alloc)
	cov_bytes, _ := mem.alloc_bytes_non_zeroed(band_w * band_h * size_of(f32), align_of(f32), alloc)
	cov_buf := ([^]f32)(raw_data(cov_bytes))[:band_w * band_h] if len(cov_bytes) > 0 else nil
	run_cmds := make([dynamic]int, 0, 64, alloc)
	dot_cov_buf: []f32
	dot_cov_zeroed := false
	seam: Clip_Seam_Cache

	use_plan := plan != nil && len(plan.run_by_cmd) == hot.count
	root_win := Surf_Window{0, 0, band_w, band_h}
	pids := hot.payload_ids
	cids := hot.ctm_ids

	cmd_idx := 0
	for cmd_idx < hot.count {
		if use_plan && cur_clip.kind == .Empty && kinds[cmd_idx] == .Clip_Path {
			cmd_idx = int(plan.scopes[cmd_idx].empty_clip_end)
			continue
		}
		if use_plan && plan.run_by_cmd[cmd_idx] >= 0 {
			run_idx := int(plan.run_by_cmd[cmd_idx])
			active_win := clip_intersect_surf_window(root_win, &cur_clip)
			run_tmp := virtual.arena_temp_begin(scratch_arena)
			shortcut_query_draw_run_soa(plan, hot, run_idx, active_win, band_y0_i, band_w, band_h, &cur_clip, true, &run_cmds)
			virtual.arena_temp_end(run_tmp)

			ri := 0
			for ri < len(run_cmds) {
				k := run_cmds[ri]
				rep := 1
				for ri + rep < len(run_cmds) && same_draw_cmd_for_repeat(hot, cold, k, run_cmds[ri + rep]) {
					rep += 1
				}
				draw_tmp := virtual.arena_temp_begin(scratch_arena)
				exec_single_draw_cmd_rgba8(fb, hot, cold, k, &cur_clip, band_y0_i, band_w, band_h, &scratch, &edges, cov_buf, &dot_cov_buf, &dot_cov_zeroed, arena, rep, &seam, giant_cache, glyph_plan)
				virtual.arena_temp_end(draw_tmp)
				ri += rep
			}
			cmd_idx = int(plan.runs[run_idx].end_cmd)
			continue
		}

		cmd_tmp := virtual.arena_temp_begin(scratch_arena)
		kind := kinds[cmd_idx]
		#partial switch kind {
		case .Save_State:
			band_clip_save(&cur_clip)
		case .Restore_State:
			band_clip_restore(&cur_clip)
		case .Clip_Path:
			if cur_clip.kind != .Empty {
				r := bboxes[cmd_idx]
				if hot_flag_has(flags[cmd_idx], .Is_Rect) {
					band_clip_apply_rect(&cur_clip, r.x0, r.y0 - by0, r.x1, r.y1 - by0)
				} else {
					by0_rel := r.y0 - by0
					by1_rel := r.y1 - by0
					if r.x1 <= 0.0 || r.x0 >= f64(band_w) || by1_rel <= 0.0 || by0_rel >= f64(band_h) {
						band_clip_set_empty(&cur_clip)
					} else {
						skip := false
						if cur_clip.kind == .Masked {
							bx0, act_by0, bx1, act_by1, ok_bb := band_clip_active_bbox(&cur_clip)
							if !ok_bb || r.x1 <= bx0 || r.x0 >= bx1 || by1_rel <= act_by0 || by0_rel >= act_by1 {
								band_clip_set_empty(&cur_clip)
								skip = true
							}
						}
						if !skip {
							draw := &cold.draws[pids[cmd_idx]]
							eff_ctm := cold.ctms[cids[cmd_idx]]
							clear(&edges)
							flatness := draw.flatness if draw.flatness > 0.0 else 1.0
							flatten_path_to_band_edges(&edges, draw.path, eff_ctm, 0.0, by0, band_w, band_h, flatness)
							band_clip_apply_edges(&cur_clip, edges[:], draw.rule)
						}
					}
				}
			}
		case .Fill_Path, .Stroke_Path, .Fill_Shading:
			exec_single_draw_cmd_rgba8(fb, hot, cold, cmd_idx, &cur_clip, band_y0_i, band_w, band_h, &scratch, &edges, cov_buf, &dot_cov_buf, &dot_cov_zeroed, arena, 1, &seam, giant_cache, glyph_plan)
		}
		virtual.arena_temp_end(cmd_tmp)
		cmd_idx += 1
	}
}
