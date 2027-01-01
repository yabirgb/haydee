package haydee_perceptual

import "core:math"
import "core:simd"
import "core:strings"
import "core:unicode/utf8"

Color_Vision_Mode :: enum u8 {
	None = 0,
	Protanopia,
	Deuteranopia,
	Tritanopia,
	Protanomaly,
	Deuteranomaly,
	Tritanomaly,
}

Rect_I32 :: struct {
	x0, y0, x1, y1: i32,
}

// Viénot 1999 / Brettel 1997 LMS color-vision deficiency simulation in Linear sRGB.
simulate_cvd_linear :: proc "contextless" (lin: [3]f32, mode: Color_Vision_Mode) -> [3]f32 {
	if mode == .None {
		return lin
	}
	lms := linear_srgb_to_lms(lin)
	sim := lms
	severity: f32 = 1.0

	switch mode {
	case .None:
		return lin
	case .Protanopia:
		sim.l = 0.0 * lms.l + 1.05118294 * lms.m - 0.05116099 * lms.s
	case .Protanomaly:
		severity = 0.65
		sim.l = 1.05118294 * lms.m - 0.05116099 * lms.s
	case .Deuteranopia:
		sim.m = 0.95130920 * lms.l + 0.0 * lms.m + 0.04866992 * lms.s
	case .Deuteranomaly:
		severity = 0.65
		sim.m = 0.95130920 * lms.l + 0.04866992 * lms.s
	case .Tritanopia:
		// Brettel 2-plane projection anchored on D65 neutral axis and 575nm/475nm primaries
		if 0.34467 * lms.m - 0.35785 * lms.l >= 0 {
			sim.s = -0.01224491 * lms.l + 0.86703520 * lms.m
		} else {
			sim.s = -0.49523285 * lms.l + 1.45622850 * lms.m
		}
	case .Tritanomaly:
		severity = 0.65
		if 0.34467 * lms.m - 0.35785 * lms.l >= 0 {
			sim.s = -0.01224491 * lms.l + 0.86703520 * lms.m
		} else {
			sim.s = -0.49523285 * lms.l + 1.45622850 * lms.m
		}
	}

	if severity < 1.0 {
		sim.l = lms.l + severity * (sim.l - lms.l)
		sim.m = lms.m + severity * (sim.m - lms.m)
		sim.s = lms.s + severity * (sim.s - lms.s)
	}
	return lms_to_linear_srgb(sim)
}

simulate_cvd_srgb :: proc "contextless" (srgb: [3]f32, mode: Color_Vision_Mode) -> [3]f32 {
	return linear_to_srgb(simulate_cvd_linear(srgb_to_linear(srgb), mode))
}

// compensate_cvd_srgb applies Daltonization (error projection into preserved opponent channels)
// so red/green or blue/yellow distinctions remain distinguishable for CVD observers.
compensate_cvd_srgb :: proc "contextless" (srgb: [3]f32, mode: Color_Vision_Mode, strength: f32 = 1.0) -> [3]f32 {
	if mode == .None || strength <= 0.0 {
		return srgb
	}
	lin := srgb_to_linear(srgb)
	sim := simulate_cvd_linear(lin, mode)
	err := [3]f32{lin[0] - sim[0], lin[1] - sim[1], lin[2] - sim[2]}
	k := clamp(strength, 0.0, 2.0)

	// Shift lost channel differences into preserved opponent axes (blue-yellow vs red-green)
	shift: [3]f32
	switch mode {
	case .None:
	case .Protanopia, .Protanomaly:
		shift = [3]f32{
			0.0,
			0.35 * err[0] + 1.0 * err[1],
			1.10 * err[0] + 1.0 * err[2],
		}
	case .Deuteranopia, .Deuteranomaly:
		shift = [3]f32{
			0.50 * err[1] + 1.0 * err[0],
			0.0,
			1.10 * err[1] + 1.0 * err[2],
		}
	case .Tritanopia, .Tritanomaly:
		shift = [3]f32{
			1.0 * err[0] + 0.85 * err[2],
			1.0 * err[1] - 0.35 * err[2],
			0.0,
		}
	}

	out_lin := [3]f32{
		clamp(lin[0] + k * shift[0], 0.0, 1.0),
		clamp(lin[1] + k * shift[1], 0.0, 1.0),
		clamp(lin[2] + k * shift[2], 0.0, 1.0),
	}
	return linear_to_srgb(out_lin)
}

Adaptive_Contrast_Params :: struct {
	target_ratio:     f32,    // Default 7.0 (WCAG AAA)
	paper_bg:         [3]u8,  // Effective background color (e.g. [255, 255, 255] or [16, 16, 18] dark mode)
	preserve_images:  bool,   // Keep raster image regions intact
	cvd_mode:         Color_Vision_Mode,
	cvd_strength:     f32,
}

DEFAULT_ADAPTIVE_CONTRAST :: Adaptive_Contrast_Params{
	target_ratio    = 7.0,
	paper_bg        = {255, 255, 255},
	preserve_images = true,
	cvd_mode        = .None,
	cvd_strength    = 1.0,
}

// simd_scale_bias_4px transforms 4 RGBA pixels in parallel using core:simd f32x4 vectors.
@(private)
simd_apply_matrix_4px :: proc "contextless" (
	rgba_4px: []u8,
	r_row, g_row, b_row: [3]f32,
) {
	// Load 4 RGBA pixels -> SOA f32x4 channels
	r := simd.f32x4{f32(rgba_4px[0]), f32(rgba_4px[4]), f32(rgba_4px[8]), f32(rgba_4px[12])} / simd.f32x4(255.0)
	g := simd.f32x4{f32(rgba_4px[1]), f32(rgba_4px[5]), f32(rgba_4px[9]), f32(rgba_4px[13])} / simd.f32x4(255.0)
	b := simd.f32x4{f32(rgba_4px[2]), f32(rgba_4px[6]), f32(rgba_4px[10]), f32(rgba_4px[14])} / simd.f32x4(255.0)

	out_r := simd.clamp(simd.f32x4(r_row[0])*r + simd.f32x4(r_row[1])*g + simd.f32x4(r_row[2])*b, simd.f32x4(0.0), simd.f32x4(1.0)) * simd.f32x4(255.0)
	out_g := simd.clamp(simd.f32x4(g_row[0])*r + simd.f32x4(g_row[1])*g + simd.f32x4(g_row[2])*b, simd.f32x4(0.0), simd.f32x4(1.0)) * simd.f32x4(255.0)
	out_b := simd.clamp(simd.f32x4(b_row[0])*r + simd.f32x4(b_row[1])*g + simd.f32x4(b_row[2])*b, simd.f32x4(0.0), simd.f32x4(1.0)) * simd.f32x4(255.0)

	ra := simd.to_array(out_r)
	ga := simd.to_array(out_g)
	ba := simd.to_array(out_b)
	for i := 0; i < 4; i += 1 {
		rgba_4px[i*4 + 0] = u8(clamp(ra[i] + 0.5, 0.0, 255.0))
		rgba_4px[i*4 + 1] = u8(clamp(ga[i] + 0.5, 0.0, 255.0))
		rgba_4px[i*4 + 2] = u8(clamp(ba[i] + 0.5, 0.0, 255.0))
	}
}

@(private)
point_in_image_regions :: #force_inline proc "contextless" (x, y: i32, regions: []Rect_I32) -> bool {
	for r in regions {
		if x >= r.x0 && x < r.x1 && y >= r.y0 && y < r.y1 {
			return true
		}
	}
	return false
}

// boost_oklab_contrast_to_wcag_linear adjusts linear-sRGB pixel OKLab lightness L toward black or white
// (whichever achieves target_ratio against bg_lum) in linear space (zero pow calls in the search loop).
@(private)
boost_oklab_contrast_to_wcag_linear :: proc "contextless" (fg_lin: [3]f32, bg_lum: f32, target_ratio: f32) -> [3]f32 {
	if wcag_contrast_ratio_lum(relative_luminance_linear(fg_lin), bg_lum) >= target_ratio {
		return fg_lin
	}
	lab := linear_srgb_to_oklab(fg_lin)

	// Decide direction: darken if background is light (bg_lum > 0.18), lighten if dark
	darken := bg_lum > 0.18
	lo: f32 = 0.0
	hi: f32 = lab.l
	if !darken {
		lo = lab.l
		hi = 1.0
	}

	// Binary search OKLab L in 12 iterations to hit exact target contrast ratio
	best_lin := fg_lin
	for iter := 0; iter < 12; iter += 1 {
		mid := 0.5 * (lo + hi)
		// Gently taper chroma near extreme L=0/1 so neutral high-contrast inks remain crisp
		chroma_scale := clamp(1.0 - abs(mid - lab.l) * 0.5, 0.25, 1.0)
		cand_lin := oklab_to_linear_srgb(OKLab{l = mid, a = lab.a * chroma_scale, b = lab.b * chroma_scale})
		cr := wcag_contrast_ratio_lum(relative_luminance_linear(cand_lin), bg_lum)
		if darken {
			if cr >= target_ratio {
				best_lin = cand_lin
				lo = mid
			} else {
				hi = mid
			}
		} else {
			if cr >= target_ratio {
				best_lin = cand_lin
				hi = mid
			} else {
				lo = mid
			}
		}
	}
	if wcag_contrast_ratio_lum(relative_luminance_linear(best_lin), bg_lum) < target_ratio {
		return [3]f32{0.0, 0.0, 0.0} if darken else [3]f32{1.0, 1.0, 1.0}
	}
	return best_lin
}

// boost_oklab_contrast_to_wcag adjusts pixel OKLab lightness L toward black or white
// (whichever achieves target_ratio against bg_srgb) while preserving hue/chroma as much as possible.
boost_oklab_contrast_to_wcag :: proc "contextless" (fg_srgb, bg_srgb: [3]f32, target_ratio: f32) -> [3]f32 {
	fg_lin := srgb_to_linear(fg_srgb)
	bg_lum := relative_luminance_srgb(bg_srgb)
	if wcag_contrast_ratio_lum(relative_luminance_linear(fg_lin), bg_lum) >= target_ratio {
		return fg_srgb
	}
	return linear_to_srgb(boost_oklab_contrast_to_wcag_linear(fg_lin, bg_lum, target_ratio))
}

// apply_perceptual_lens transforms an RGBA framebuffer in-place (stride = width * 4):
// - Applies CVD compensation (daltonism) when cvd_mode != .None
// - Boosts non-background, non-image foreground ink/text to WCAG AAA (>= target_ratio) in OKLab
// - Preserves raster photographs inside `image_regions` (or `is_image_mask` if provided).
apply_perceptual_lens :: proc(
	rgba: []u8,
	width, height: i32,
	params: Adaptive_Contrast_Params = DEFAULT_ADAPTIVE_CONTRAST,
	image_regions: []Rect_I32 = nil,
	is_image_mask: []bool = nil,
) {
	max_px := len(rgba) / 4
	if width <= 0 || height <= 0 || int(width) > max_px || int(height) > max_px / int(width) {
		return
	}
	bg_srgb := [3]f32{
		f32(params.paper_bg[0]) / 255.0,
		f32(params.paper_bg[1]) / 255.0,
		f32(params.paper_bg[2]) / 255.0,
	}
	bg_lum := relative_luminance_linear(u8_to_linear_srgb([4]u8{params.paper_bg[0], params.paper_bg[1], params.paper_bg[2], 255}))
	darken := bg_lum > 0.18
	target := params.target_ratio if params.target_ratio > 1.0 else 7.0
	search_target := min(target + 0.18, f32(20.9)) if target < 20.9 else target

	// Small direct-mapped RGB cache on stack for repeated non-image ink colors (text/rules).
	RGB_Cache_Entry :: struct {
		key:   u32, // 0x01_RR_GG_BB (top bit set = valid)
		out_r: u8,
		out_g: u8,
		out_b: u8,
	}
	rgb_cache: [256]RGB_Cache_Entry

	// Fast SIMD batch path when only linear daltonism matrix adjustment without per-pixel photo/WCAG branching is needed?
	// Here we use SIMD for 4-pixel non-image rows or pixel-exact OKLab when contrast boost is active.
	for y := i32(0); y < height; y += 1 {
		row_off := int(y) * int(width) * 4

		// When preserve_images is false and target_ratio <= 1.0 and cvd_mode != .None, use SIMD 4-px batches!
		if !params.preserve_images && params.target_ratio <= 1.0 && params.cvd_mode != .None && len(is_image_mask) == 0 {
			// Apply SIMD 4-px contrast/channel scaling when possible
			x := i32(0)
			for x + 4 <= width {
				off := row_off + int(x) * 4
				if params.cvd_mode == .Protanopia {
					simd_apply_matrix_4px(rgba[off:off+16], {0.567, 0.433, 0.0}, {0.558, 0.442, 0.0}, {0.0, 0.242, 0.758})
				} else if params.cvd_mode == .Deuteranopia {
					simd_apply_matrix_4px(rgba[off:off+16], {0.625, 0.375, 0.0}, {0.70, 0.30, 0.0}, {0.0, 0.30, 0.70})
				} else {
					break
				}
				x += 4
			}
			for ; x < width; x += 1 {
				off := row_off + int(x) * 4
				px := [4]u8{rgba[off], rgba[off+1], rgba[off+2], rgba[off+3]}
				comp := compensate_cvd_srgb(u8_to_srgb(px), params.cvd_mode, params.cvd_strength)
				out := srgb_to_u8(comp, px[3])
				rgba[off], rgba[off+1], rgba[off+2] = out[0], out[1], out[2]
			}
			continue
		}

		for x := i32(0); x < width; x += 1 {
			pix_idx := int(y) * int(width) + int(x)
			off := row_off + int(x) * 4
			px := [4]u8{rgba[off], rgba[off+1], rgba[off+2], rgba[off+3]}
			if px[3] == 0 {
				continue
			}

			is_img := false
			if params.preserve_images {
				if len(is_image_mask) > pix_idx && is_image_mask[pix_idx] {
					is_img = true
				} else if len(image_regions) > 0 && point_in_image_regions(x, y, image_regions) {
					is_img = true
				}
			}

			if is_img {
				// Preserve raster photographs faithfully (only apply optional CVD daltonization if requested)
				if params.cvd_mode != .None {
					comp := compensate_cvd_srgb(u8_to_srgb(px), params.cvd_mode, params.cvd_strength * 0.5)
					out := srgb_to_u8(comp, px[3])
					rgba[off], rgba[off+1], rgba[off+2] = out[0], out[1], out[2]
				}
				continue
			}

			rgb_key := u32(0x01000000) | (u32(px[0]) << 16) | (u32(px[1]) << 8) | u32(px[2])
			slot := ((u32(px[0]) * 73) ~ (u32(px[1]) * 151) ~ (u32(px[2]) * 283)) & 255
			if rgb_cache[slot].key == rgb_key {
				rgba[off], rgba[off+1], rgba[off+2] = rgb_cache[slot].out_r, rgb_cache[slot].out_g, rgb_cache[slot].out_b
				continue
			}

			srgb := u8_to_srgb(px)
			if params.cvd_mode != .None {
				srgb = compensate_cvd_srgb(srgb, params.cvd_mode, params.cvd_strength)
			}

			// Do not darken near-paper background pixels (within 5% Euclidean distance of paper_bg)
			dr := srgb[0] - bg_srgb[0]
			dg := srgb[1] - bg_srgb[1]
			db := srgb[2] - bg_srgb[2]
			out: [4]u8
			if dr*dr + dg*dg + db*db <= 0.004 {
				out = srgb_to_u8(srgb, px[3])
			} else {
				fg_lin := u8_to_linear_srgb(px) if params.cvd_mode == .None else srgb_to_linear(srgb)
				boosted_lin := boost_oklab_contrast_to_wcag_linear(fg_lin, bg_lum, search_target)
				out = srgb_to_u8(linear_to_srgb(boosted_lin), px[3])
				// Verify after 8-bit quantization; nudge toward black/white if u8 rounding dipped below target
				if wcag_contrast_ratio_lum(relative_luminance_linear(u8_to_linear_srgb(out)), bg_lum) < target {
					for step := 0; step < 8 && wcag_contrast_ratio_lum(relative_luminance_linear(u8_to_linear_srgb(out)), bg_lum) < target; step += 1 {
						if darken {
							if out[0] > 0 { out[0] -= 1 }
							if out[1] > 0 { out[1] -= 1 }
							if out[2] > 0 { out[2] -= 1 }
						} else {
							if out[0] < 255 { out[0] += 1 }
							if out[1] < 255 { out[1] += 1 }
							if out[2] < 255 { out[2] += 1 }
						}
					}
				}
			}
			rgb_cache[slot] = RGB_Cache_Entry{key = rgb_key, out_r = out[0], out_g = out[1], out_b = out[2]}
			rgba[off], rgba[off+1], rgba[off+2] = out[0], out[1], out[2]
		}
	}
}

// 4x4 normalized Bayer threshold matrix [0..15] / 16.0.
@(rodata)
BAYER_4X4 := [4][4]u8{
	{ 0,  8,  2, 10},
	{12,  4, 14,  6},
	{ 3, 11,  1,  9},
	{15,  7, 13,  5},
}

// 8x8 normalized Bayer threshold matrix [0..63] / 64.0.
@(rodata)
BAYER_8X8 := [8][8]u8{
	{ 0, 32,  8, 40,  2, 34, 10, 42},
	{48, 16, 56, 24, 50, 18, 58, 26},
	{12, 44,  4, 36, 14, 46,  6, 38},
	{60, 28, 52, 20, 62, 30, 54, 22},
	{ 3, 35, 11, 43,  1, 33,  9, 41},
	{51, 19, 59, 27, 49, 17, 57, 25},
	{15, 47,  7, 39, 13, 45,  5, 37},
	{63, 31, 55, 23, 61, 29, 53, 21},
}

// eink_dither_rgba applies deterministic Bayer ordered dithering in-place for E-Ink displays.
// `levels` >= 2 (2 = 1-bit B&W, 4 = 2-bit 4-gray, 16 = 4-bit 16-gray); `use_8x8` selects 8x8 vs 4x4 matrix.
// Uses SIMD 4-pixel luminance conversion on rows.
eink_dither_rgba :: proc(rgba: []u8, width, height: i32, levels: int = 2, use_8x8: bool = true) {
	max_px := len(rgba) / 4
	if width <= 0 || height <= 0 || int(width) > max_px || int(height) > max_px / int(width) {
		return
	}
	lvl := max(levels, 2)
	denom := f32(lvl - 1)
	w_r := simd.f32x4(0.2126 / 255.0)
	w_g := simd.f32x4(0.7152 / 255.0)
	w_b := simd.f32x4(0.0722 / 255.0)

	for y := i32(0); y < height; y += 1 {
		row_off := int(y) * int(width) * 4
		x := i32(0)

		for x + 4 <= width {
			off := row_off + int(x) * 4
			r := simd.f32x4{f32(rgba[off+0]), f32(rgba[off+4]), f32(rgba[off+8]), f32(rgba[off+12])}
			g := simd.f32x4{f32(rgba[off+1]), f32(rgba[off+5]), f32(rgba[off+9]), f32(rgba[off+13])}
			b := simd.f32x4{f32(rgba[off+2]), f32(rgba[off+6]), f32(rgba[off+10]), f32(rgba[off+14])}
			lums := simd.to_array(r*w_r + g*w_g + b*w_b)

			for k := i32(0); k < 4; k += 1 {
				t: f32
				if use_8x8 {
					t = (f32(BAYER_8X8[y & 7][(x + k) & 7]) + 0.5) / 64.0 - 0.5
				} else {
					t = (f32(BAYER_4X4[y & 3][(x + k) & 3]) + 0.5) / 16.0 - 0.5
				}
				// Apply perceptual gamma before quantizing for crisp E-Ink midtones
				p := math.sqrt(clamp(lums[k], 0.0, 1.0))
				q := math.round(clamp(p * denom + t, 0.0, denom)) / denom
				gray := u8(clamp(q * 255.0 + 0.5, 0.0, 255.0))
				poff := off + int(k) * 4
				rgba[poff+0] = gray
				rgba[poff+1] = gray
				rgba[poff+2] = gray
			}
			x += 4
		}

		for ; x < width; x += 1 {
			off := row_off + int(x) * 4
			lum := (0.2126 * f32(rgba[off+0]) + 0.7152 * f32(rgba[off+1]) + 0.0722 * f32(rgba[off+2])) / 255.0
			t: f32
			if use_8x8 {
				t = (f32(BAYER_8X8[y & 7][x & 7]) + 0.5) / 64.0 - 0.5
			} else {
				t = (f32(BAYER_4X4[y & 3][x & 3]) + 0.5) / 16.0 - 0.5
			}
			p := math.sqrt(clamp(lum, 0.0, 1.0))
			q := math.round(clamp(p * denom + t, 0.0, denom)) / denom
			gray := u8(clamp(q * 255.0 + 0.5, 0.0, 255.0))
			rgba[off+0] = gray
			rgba[off+1] = gray
			rgba[off+2] = gray
		}
	}
}

// Vector Paragraph Reflow for Low-Vision Zoom.

Reflow_Input_Block :: struct {
	text:          string,
	is_heading:    bool,
	heading_level: int,
	is_list_item:  bool,
	list_marker:   string,
	bold:          bool,
	italic:        bool,
}

Reflow_Line :: struct {
	x:           f64,
	y:           f64,
	width:       f64,
	font_size:   f64,
	is_heading:  bool,
	bold:        bool,
	italic:      bool,
	text:        string,
}

Reflow_Layout :: struct {
	viewport_width: f64,
	total_height:   f64,
	lines:          []Reflow_Line,
}

Reflow_Options :: struct {
	viewport_width:   f64,
	margin_x:         f64,
	margin_y:         f64,
	base_font_size:   f64,
	zoom_scale:       f64, // e.g. 2.5x for low-vision magnification
	line_height_mult: f64, // e.g. 1.45
	paragraph_gap:    f64,
	avg_char_width:   f64, // fraction of font_size, default 0.54
}

DEFAULT_REFLOW_OPTIONS :: Reflow_Options{
	viewport_width   = 600.0,
	margin_x         = 24.0,
	margin_y         = 24.0,
	base_font_size   = 12.0,
	zoom_scale       = 2.0,
	line_height_mult = 1.45,
	paragraph_gap    = 10.0,
	avg_char_width   = 0.54,
}

// reflow_paragraphs wraps and positions paragraphs/headings/lists within viewport_width
// at scaled font size so low-vision readers never need horizontal scrolling.
reflow_paragraphs :: proc(
	blocks: []Reflow_Input_Block,
	opts: Reflow_Options = DEFAULT_REFLOW_OPTIONS,
	allocator := context.allocator,
) -> Reflow_Layout {
	vw := opts.viewport_width if opts.viewport_width > 40.0 else 600.0
	mx := clamp(opts.margin_x, 0.0, vw * 0.4)
	my := max(0.0, opts.margin_y)
	base_fs := opts.base_font_size if opts.base_font_size > 1.0 else 12.0
	scale := opts.zoom_scale if opts.zoom_scale > 0.1 else 1.0
	lh_mult := opts.line_height_mult if opts.line_height_mult >= 1.0 else 1.45
	char_w_ratio := opts.avg_char_width if opts.avg_char_width > 0.1 else 0.54
	usable_w := max(20.0, vw - 2.0 * mx)

	out_lines := make([dynamic]Reflow_Line, 0, len(blocks) * 2, allocator)
	cur_y := my

	clone_str_local :: proc(s: string, allocator := context.allocator) -> string {
		if len(s) == 0 { return "" }
		b := make([]u8, len(s), allocator)
		copy(b, s)
		return string(b)
	}

	for b, bi in blocks {
		fs := base_fs * scale
		if b.is_heading {
			mult := 1.25
			switch b.heading_level {
			case 1: mult = 1.60
			case 2: mult = 1.40
			case 3: mult = 1.25
			case:   mult = 1.15
			}
			fs *= mult
		}

		indent := 0.0
		if b.is_list_item {
			indent = fs * 1.4
		}
		avail_w := max(20.0, usable_w - indent)
		char_w := fs * char_w_ratio
		line_h := fs * lh_mult

		words := strings.fields(b.text, context.temp_allocator)

		// Prepend list marker onto first word/line
		prefix := ""
		if b.is_list_item {
			prefix = b.list_marker if len(b.list_marker) > 0 else "•"
		}

		if len(words) == 0 {
			delete(words, context.temp_allocator)
			if len(prefix) > 0 {
				append(&out_lines, Reflow_Line{
					x          = mx,
					y          = cur_y,
					width      = f64(len(prefix)) * char_w,
					font_size  = fs,
					is_heading = b.is_heading,
					bold       = b.bold || b.is_heading,
					italic     = b.italic,
					text       = clone_str_local(prefix, allocator),
				})
				cur_y += line_h
			}
			continue
		}

		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		cur_w := 0.0
		first_line := true

		if len(prefix) > 0 {
			strings.write_string(&sb, prefix)
			strings.write_byte(&sb, ' ')
			cur_w = f64(utf8.rune_count_in_string(prefix) + 1) * char_w
		}

		for w in words {
			w_width := f64(utf8.rune_count_in_string(w)) * char_w
			space_w := char_w if strings.builder_len(sb) > 0 else 0.0
			if strings.builder_len(sb) > 0 && cur_w + space_w + w_width > avail_w {
				line_x := mx if (first_line || !b.is_list_item) else (mx + indent)
				append(&out_lines, Reflow_Line{
					x          = line_x,
					y          = cur_y,
					width      = cur_w,
					font_size  = fs,
					is_heading = b.is_heading,
					bold       = b.bold || b.is_heading,
					italic     = b.italic,
					text       = clone_str_local(strings.to_string(sb), allocator),
				})
				cur_y += line_h
				first_line = false
				strings.builder_reset(&sb)
				cur_w = 0.0
			}
			// If a single word exceeds avail_w at extreme zoom, split rune-by-rune so it never overflows viewport
			if w_width > avail_w {
				for r in w {
					if strings.builder_len(sb) > 0 && cur_w + char_w > avail_w {
						line_x := mx if (first_line || !b.is_list_item) else (mx + indent)
						append(&out_lines, Reflow_Line{
							x          = line_x,
							y          = cur_y,
							width      = cur_w,
							font_size  = fs,
							is_heading = b.is_heading,
							bold       = b.bold || b.is_heading,
							italic     = b.italic,
							text       = clone_str_local(strings.to_string(sb), allocator),
						})
						cur_y += line_h
						first_line = false
						strings.builder_reset(&sb)
						cur_w = 0.0
					}
					strings.write_rune(&sb, r)
					cur_w += char_w
				}
				continue
			}
			if strings.builder_len(sb) > 0 {
				strings.write_byte(&sb, ' ')
				cur_w += char_w
			}
			strings.write_string(&sb, w)
			cur_w += w_width
		}

		if strings.builder_len(sb) > 0 {
			line_x := mx if (first_line || !b.is_list_item) else (mx + indent)
			append(&out_lines, Reflow_Line{
				x          = line_x,
				y          = cur_y,
				width      = cur_w,
				font_size  = fs,
				is_heading = b.is_heading,
				bold       = b.bold || b.is_heading,
				italic     = b.italic,
				text       = clone_str_local(strings.to_string(sb), allocator),
			})
			cur_y += line_h
		}
		strings.builder_destroy(&sb)
		delete(words, context.temp_allocator)

		if bi + 1 < len(blocks) {
			cur_y += opts.paragraph_gap * scale
		}
	}

	cur_y += my
	res_lines := out_lines[:]
	if len(res_lines) == 0 {
		delete(out_lines)
		res_lines = nil
	}
	return Reflow_Layout{
		viewport_width = vw,
		total_height   = cur_y,
		lines          = res_lines,
	}
}

free_reflow_layout :: proc(layout: ^Reflow_Layout, allocator := context.allocator) {
	if layout == nil {
		return
	}
	for ln in layout.lines {
		if len(ln.text) > 0 {
			delete(ln.text, allocator)
		}
	}
	if len(layout.lines) > 0 {
		delete(layout.lines, allocator)
	}
	layout^ = {}
}
