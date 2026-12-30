package haydee_semantic_test

import "core:math"
import "core:testing"
import perc "../../../src/perceptual"

@(test)
test_oklab_roundtrip_and_wcag_luminance :: proc(t: ^testing.T) {
	samples := [?][3]f32{
		{0.0, 0.0, 0.0},
		{1.0, 1.0, 1.0},
		{0.5, 0.5, 0.5},
		{1.0, 0.0, 0.0},
		{0.0, 1.0, 0.0},
		{0.0, 0.0, 1.0},
		{0.2, 0.65, 0.85},
		{0.92, 0.45, 0.12},
	}

	for s in samples {
		lab := perc.srgb_to_oklab(s)
		back := perc.oklab_to_srgb(lab)
		for c := 0; c < 3; c += 1 {
			testing.expect(t, abs(s[c] - back[c]) < 1e-3)
		}
	}

	// Black vs White WCAG contrast ratio == 21.0
	cr_bw := perc.wcag_contrast_ratio({0, 0, 0}, {1, 1, 1})
	testing.expect(t, abs(cr_bw - 21.0) < 0.01)

	// Same color == 1.0
	cr_same := perc.wcag_contrast_ratio({0.4, 0.5, 0.6}, {0.4, 0.5, 0.6})
	testing.expect(t, abs(cr_same - 1.0) < 0.001)
}

@(test)
test_cvd_simulation_and_daltonism_compensation :: proc(t: ^testing.T) {
	red := [3]f32{0.85, 0.10, 0.10}
	green := [3]f32{0.10, 0.65, 0.15}

	dist :: proc(a, b: [3]f32) -> f32 {
		la := perc.srgb_to_oklab(a)
		lb := perc.srgb_to_oklab(b)
		dl := la.l - lb.l
		da := la.a - lb.a
		db := la.b - lb.b
		return math.sqrt(dl*dl + da*da + db*db)
	}

	for mode in ([2]perc.Color_Vision_Mode{.Protanopia, .Deuteranopia}) {
		sim_r := perc.simulate_cvd_srgb(red, mode)
		sim_g := perc.simulate_cvd_srgb(green, mode)
		d_uncomp := dist(sim_r, sim_g)

		comp_r := perc.compensate_cvd_srgb(red, mode, 1.0)
		comp_g := perc.compensate_cvd_srgb(green, mode, 1.0)
		resim_r := perc.simulate_cvd_srgb(comp_r, mode)
		resim_g := perc.simulate_cvd_srgb(comp_g, mode)
		d_comp := dist(resim_r, resim_g)

		// Compensation significantly widens perceptual separation for CVD observer
		testing.expect(t, d_comp > d_uncomp * 1.4)
	}

	// Tritanopia: blue vs yellowish-green differentiation
	blue := [3]f32{0.10, 0.25, 0.90}
	teal := [3]f32{0.10, 0.55, 0.55}
	d_trit_raw := dist(perc.simulate_cvd_srgb(blue, .Tritanopia), perc.simulate_cvd_srgb(teal, .Tritanopia))
	d_trit_comp := dist(
		perc.simulate_cvd_srgb(perc.compensate_cvd_srgb(blue, .Tritanopia, 1.0), .Tritanopia),
		perc.simulate_cvd_srgb(perc.compensate_cvd_srgb(teal, .Tritanopia, 1.0), .Tritanopia),
	)
	testing.expect(t, d_trit_comp >= d_trit_raw)

	// Isoluminant confusion pair for Protanopia: collapses when uncompensated, separated after compensation
	iso_r := [3]f32{0.82, 0.28, 0.22}
	iso_g := [3]f32{0.32, 0.56, 0.22}
	d_iso_raw := dist(perc.simulate_cvd_srgb(iso_r, .Protanopia), perc.simulate_cvd_srgb(iso_g, .Protanopia))
	d_iso_comp := dist(
		perc.simulate_cvd_srgb(perc.compensate_cvd_srgb(iso_r, .Protanopia, 1.0), .Protanopia),
		perc.simulate_cvd_srgb(perc.compensate_cvd_srgb(iso_g, .Protanopia, 1.0), .Protanopia),
	)
	testing.expect(t, d_iso_comp > d_iso_raw * 2.0)
}

@(test)
test_adaptive_wcag_aaa_contrast_preserving_photos :: proc(t: ^testing.T) {
	// 8x4 RGBA image:
	// - Pixel (0, 0): white background [255, 255, 255]
	// - Pixel (1, 0): low-contrast light gray text [170, 170, 170] -> must boost to >= 7.0:1!
	// - Pixel (2, 0): low-contrast light blue ink [120, 165, 230] -> must darken in OKLab to >= 7.0:1!
	// - Region [4..8, 0..4]: raster photograph with mid-tone colors [170, 170, 170], [180, 120, 90] -> MUST remain untouched!
	W :: i32(8)
	H :: i32(4)
	rgba := make([]u8, int(W * H * 4))
	defer delete(rgba)

	for y := i32(0); y < H; y += 1 {
		for x := i32(0); x < W; x += 1 {
			off := int(y*W + x) * 4
			rgba[off+0], rgba[off+1], rgba[off+2], rgba[off+3] = 255, 255, 255, 255
		}
	}
	// Low-contrast text pixels outside image region
	rgba[1*4 + 0], rgba[1*4 + 1], rgba[1*4 + 2] = 170, 170, 170
	rgba[2*4 + 0], rgba[2*4 + 1], rgba[2*4 + 2] = 120, 165, 230

	// Raster photo pixels inside [4..8, 0..4]
	photo_off := int(1*W + 5) * 4
	rgba[photo_off+0], rgba[photo_off+1], rgba[photo_off+2] = 170, 170, 170
	photo_off2 := int(2*W + 6) * 4
	rgba[photo_off2+0], rgba[photo_off2+1], rgba[photo_off2+2] = 180, 120, 90

	img_regions := [?]perc.Rect_I32{{x0 = 4, y0 = 0, x1 = 8, y1 = 4}}
	perc.apply_perceptual_lens(rgba, W, H, perc.DEFAULT_ADAPTIVE_CONTRAST, img_regions[:])

	// White background stays white
	testing.expect_value(t, rgba[0], u8(255))
	testing.expect_value(t, rgba[1], u8(255))
	testing.expect_value(t, rgba[2], u8(255))

	// Low-contrast gray & blue text pixels now meet WCAG AAA (>= 7.0:1) against white
	bg := [3]f32{1, 1, 1}
	fg1 := [3]f32{f32(rgba[4])/255.0, f32(rgba[5])/255.0, f32(rgba[6])/255.0}
	fg2 := [3]f32{f32(rgba[8])/255.0, f32(rgba[9])/255.0, f32(rgba[10])/255.0}
	testing.expect(t, perc.wcag_contrast_ratio(fg1, bg) >= 7.0)
	testing.expect(t, perc.wcag_contrast_ratio(fg2, bg) >= 7.0)

	// Photo pixels inside image_regions are preserved bit-for-bit!
	testing.expect_value(t, rgba[photo_off+0], u8(170))
	testing.expect_value(t, rgba[photo_off+1], u8(170))
	testing.expect_value(t, rgba[photo_off+2], u8(170))
	testing.expect_value(t, rgba[photo_off2+0], u8(180))
	testing.expect_value(t, rgba[photo_off2+1], u8(120))
	testing.expect_value(t, rgba[photo_off2+2], u8(90))

	// Dark-mode WCAG AAA boost test
	dark_px := [4]u8{60, 60, 65, 255}
	dark_params := perc.Adaptive_Contrast_Params{
		target_ratio    = 7.0,
		paper_bg        = {16, 16, 20},
		preserve_images = false,
	}
	perc.apply_perceptual_lens(dark_px[:], 1, 1, dark_params)
	dark_bg := [3]f32{16.0/255.0, 16.0/255.0, 20.0/255.0}
	dark_fg := [3]f32{f32(dark_px[0])/255.0, f32(dark_px[1])/255.0, f32(dark_px[2])/255.0}
	testing.expect(t, perc.wcag_contrast_ratio(dark_fg, dark_bg) >= 7.0)

	// SIMD 4-pixel CVD matrix fast path (5 pixels wide -> 4 SIMD + 1 tail)
	simd_buf := make([]u8, 5 * 4)
	defer delete(simd_buf)
	for i := 0; i < 5; i += 1 {
		simd_buf[i*4+0], simd_buf[i*4+1], simd_buf[i*4+2], simd_buf[i*4+3] = 220, 40, 40, 255
	}
	simd_params := perc.Adaptive_Contrast_Params{
		target_ratio    = 1.0,
		preserve_images = false,
		cvd_mode        = .Protanopia,
		cvd_strength    = 1.0,
	}
	perc.apply_perceptual_lens(simd_buf, 5, 1, simd_params)
	testing.expect(t, simd_buf[0] != 220 || simd_buf[1] != 40)
}

@(test)
test_eink_bayer_dither_and_reflow :: proc(t: ^testing.T) {
	// 1. E-Ink deterministic Bayer dithering (9x8 exercises SIMD 4-px chunks + tail)
	W :: i32(9)
	H :: i32(8)
	buf_a := make([]u8, int(W * H * 4))
	buf_b := make([]u8, int(W * H * 4))
	defer { delete(buf_a); delete(buf_b) }

	for y := i32(0); y < H; y += 1 {
		for x := i32(0); x < W; x += 1 {
			v := u8((int(x)*25 + int(y)*10) % 256)
			off := int(y*W + x) * 4
			buf_a[off+0], buf_a[off+1], buf_a[off+2], buf_a[off+3] = v, v, v, 255
			buf_b[off+0], buf_b[off+1], buf_b[off+2], buf_b[off+3] = v, v, v, 255
		}
	}

	perc.eink_dither_rgba(buf_a, W, H, levels = 2, use_8x8 = true)
	perc.eink_dither_rgba(buf_b, W, H, levels = 2, use_8x8 = true)

	for i := 0; i < int(W * H); i += 1 {
		r := buf_a[i*4]
		testing.expect(t, r == 0 || r == 255)
		testing.expect_value(t, buf_a[i*4], buf_a[i*4+1])
		testing.expect_value(t, buf_a[i*4], buf_a[i*4+2])
		testing.expect_value(t, buf_a[i*4], buf_b[i*4]) // deterministic
	}

	// 4-level (2-bit) E-Ink quantization
	buf_4 := make([]u8, 8 * 4)
	defer delete(buf_4)
	for i := 0; i < 8; i += 1 {
		v := u8(i * 36)
		buf_4[i*4+0], buf_4[i*4+1], buf_4[i*4+2], buf_4[i*4+3] = v, v, v, 255
	}
	perc.eink_dither_rgba(buf_4, 8, 1, levels = 4, use_8x8 = false)
	for i := 0; i < 8; i += 1 {
		v := buf_4[i*4]
		testing.expect(t, v == 0 || v == 85 || v == 170 || v == 255)
	}

	// 2. Vector paragraph reflow for low-vision 2.5x zoom
	in_blocks := [?]perc.Reflow_Input_Block{
		{text = "Título de accesibilidad", is_heading = true, heading_level = 1},
		{text = "Este párrafo largo contiene información en español para comprobar el ajuste automático de líneas sin desplazamiento horizontal."},
		{text = "Primer elemento de lista con sangría colgante", is_list_item = true, list_marker = "•"},
	}
	opts := perc.Reflow_Options{
		viewport_width   = 320.0,
		margin_x         = 16.0,
		margin_y         = 16.0,
		base_font_size   = 12.0,
		zoom_scale       = 2.5,
		line_height_mult = 1.4,
		paragraph_gap    = 8.0,
		avg_char_width   = 0.54,
	}
	layout := perc.reflow_paragraphs(in_blocks[:], opts)
	defer perc.free_reflow_layout(&layout)

	testing.expect(t, len(layout.lines) >= 6)
	testing.expect(t, layout.total_height > 200.0)
	// Every line stays within usable viewport width (no horizontal overflow!)
	for ln in layout.lines {
		testing.expect(t, ln.x + ln.width <= opts.viewport_width - opts.margin_x + 1.0)
	}
	// List continuation lines have hanging indent > margin_x
	last_line := layout.lines[len(layout.lines) - 1]
	testing.expect(t, last_line.x > opts.margin_x)

	// Hostile overflowing dimensions (2_000_000_000 x 2_000_000_000) must return cleanly without OOB/overflow
	tiny := [4]u8{120, 120, 120, 255}
	perc.apply_perceptual_lens(tiny[:], 2_000_000_000, 2_000_000_000)
	perc.eink_dither_rgba(tiny[:], 2_000_000_000, 2_000_000_000)
	testing.expect_value(t, tiny[0], u8(120))
}
