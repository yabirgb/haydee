package test_raster

import "core:math"
import "core:testing"
import gfx "../../../src/gfx"

@(test)
test_device_gray_and_rgb :: proc(t: ^testing.T) {
	g := gfx.color_to_srgb_rgba(&gfx.DEVICE_GRAY_CS, gfx.color_value_gray(0.35), 0.8)
	testing.expect(t, abs(g.r - 0.35) < 1e-12 && abs(g.g - 0.35) < 1e-12 && abs(g.b - 0.35) < 1e-12)
	testing.expect(t, abs(g.a - 0.8) < 1e-12)

	rgb := gfx.color_to_srgb_rgba(&gfx.DEVICE_RGB_CS, gfx.color_value_rgb(1.5, -0.2, 0.5), 1.2)
	testing.expect_value(t, rgb.r, 1.0)
	testing.expect_value(t, rgb.g, 0.0)
	testing.expect_value(t, rgb.b, 0.5)
	testing.expect_value(t, rgb.a, 1.0)
}

@(test)
test_device_cmyk_perceptual_and_bpc :: proc(t: ^testing.T) {
	// Paper white -> pure sRGB white
	w := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(0, 0, 0, 0))
	testing.expect(t, abs(w.r - 1.0) < 1e-9 && abs(w.g - 1.0) < 1e-9 && abs(w.b - 1.0) < 1e-9)

	// Rich black -> pure sRGB black via BPC
	rb := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(1, 1, 1, 1))
	testing.expect(t, abs(rb.r) < 1e-9 && abs(rb.g) < 1e-9 && abs(rb.b) < 1e-9)

	// K-only neutral ramp stays strictly neutral and monotonic
	prev_y := 2.0
	for i in 0..=10 {
		k := f64(i) * 0.1
		col := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(0, 0, 0, k))
		testing.expect(t, abs(col.r - col.g) < 0.005)
		testing.expect(t, abs(col.g - col.b) < 0.005)
		lum := 0.2126 * col.r + 0.7152 * col.g + 0.0722 * col.b
		testing.expect(t, lum <= prev_y)
		prev_y = lum
	}

	// Process primaries & overprints preserve authentic CMYK hues
	cyan    := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(1, 0, 0, 0))
	magenta := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(0, 1, 0, 0))
	yellow  := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(0, 0, 1, 0))
	blue    := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(1, 1, 0, 0))
	green   := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(1, 0, 1, 0))
	red     := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, gfx.color_value_cmyk(0, 1, 1, 0))

	testing.expect(t, cyan.b > cyan.g && cyan.g > cyan.r)
	testing.expect(t, magenta.r > magenta.b && magenta.b > magenta.g)
	testing.expect(t, yellow.r > 0.9 && yellow.g > 0.8 && yellow.b < 0.2)
	testing.expect(t, blue.b > blue.r && blue.b > blue.g)
	testing.expect(t, green.g > green.r && green.g > green.b)
	testing.expect(t, red.r > red.g && red.r > red.b)
}

@(test)
test_calgray_calrgb_and_lab :: proc(t: ^testing.T) {
	cal_gray := gfx.Color_Space{
		kind = .Cal_Gray,
		cal_gray = gfx.Cal_Gray_Params{
			white_point = gfx.D50_WHITE,
			gamma       = 2.2,
		},
	}
	cg1 := gfx.color_to_srgb_rgba(&cal_gray, gfx.color_value_gray(1.0))
	testing.expect(t, abs(cg1.r - 1.0) < 1e-4 && abs(cg1.g - 1.0) < 1e-4 && abs(cg1.b - 1.0) < 1e-4)
	cg0 := gfx.color_to_srgb_rgba(&cal_gray, gfx.color_value_gray(0.0))
	testing.expect(t, abs(cg0.r) < 1e-9 && abs(cg0.g) < 1e-9 && abs(cg0.b) < 1e-9)

	// CalRGB configured with exact sRGB primaries in D65 (column-major!)
	cal_rgb := gfx.Color_Space{
		kind = .Cal_RGB,
		cal_rgb = gfx.Cal_RGB_Params{
			white_point = gfx.D65_WHITE,
			gamma       = {2.2, 2.2, 2.2},
			xyz_matrix  = {
				0.4124564, 0.2126729, 0.0193339,
				0.3575761, 0.7151522, 0.1191920,
				0.1804375, 0.0721750, 0.9503041,
			},
		},
	}
	cr_red := gfx.color_to_srgb_rgba(&cal_rgb, gfx.color_value_rgb(1.0, 0.0, 0.0))
	testing.expect(t, abs(cr_red.r - 1.0) < 1e-3 && cr_red.g < 1e-3 && cr_red.b < 1e-3)
	cr_white := gfx.color_to_srgb_rgba(&cal_rgb, gfx.color_value_rgb(1.0, 1.0, 1.0))
	testing.expect(t, abs(cr_white.r - 1.0) < 1e-3 && abs(cr_white.g - 1.0) < 1e-3 && abs(cr_white.b - 1.0) < 1e-3)

	// Lab space
	lab_cs := gfx.Color_Space{
		kind = .Lab,
		lab = gfx.Lab_Params{
			white_point = gfx.D50_WHITE,
			range       = {-100, 100, -100, 100},
		},
	}
	lab_w := gfx.color_to_srgb_rgba(&lab_cs, gfx.color_value_lab(100.0, 0.0, 0.0))
	testing.expect(t, abs(lab_w.r - 1.0) < 1e-4 && abs(lab_w.g - 1.0) < 1e-4 && abs(lab_w.b - 1.0) < 1e-4)
	lab_k := gfx.color_to_srgb_rgba(&lab_cs, gfx.color_value_lab(0.0, 0.0, 0.0))
	testing.expect(t, abs(lab_k.r) < 1e-6 && abs(lab_k.g) < 1e-6 && abs(lab_k.b) < 1e-6)
	lab_green := gfx.color_to_srgb_rgba(&lab_cs, gfx.color_value_lab(60.0, -60.0, 30.0))
	testing.expect(t, lab_green.g > lab_green.r && lab_green.g > lab_green.b)
}

@(test)
test_indexed_separation_and_devicen :: proc(t: ^testing.T) {
	// Indexed over Lab (non-unit component ranges!)
	lab_base := gfx.Color_Space{
		kind = .Lab,
		lab = gfx.Lab_Params{
			white_point = gfx.D50_WHITE,
			range       = {-128, 127, -128, 127},
		},
	}
	// Entry 0: L=0 -> (0,128,128); Entry 1: L=100, a=0, b=0 -> (255, 128, 128) approx
	lookup := [6]u8{0, 128, 128, 255, 128, 128}
	idx_cs := gfx.Color_Space{
		kind = .Indexed,
		indexed = gfx.Indexed_Params{
			base   = &lab_base,
			hival  = 1,
			lookup = lookup[:],
		},
	}
	c0 := gfx.color_to_srgb_rgba(&idx_cs, gfx.color_value_gray(0.0))
	c1 := gfx.color_to_srgb_rgba(&idx_cs, gfx.color_value_gray(1.0))
	c_clamped := gfx.color_to_srgb_rgba(&idx_cs, gfx.color_value_gray(99.0))
	testing.expect(t, c0.r < 0.05 && c0.g < 0.05 && c0.b < 0.05)
	testing.expect(t, c1.r > 0.95 && c1.g > 0.95 && c1.b > 0.95)
	testing.expect(t, abs(c1.r - c_clamped.r) < 1e-12)

	// Separation "None" produces zero alpha
	sep_none := gfx.Color_Space{
		kind = .Separation,
		separation = gfx.Separation_Params{name = "None", alternate = &gfx.DEVICE_RGB_CS},
	}
	cn := gfx.color_to_srgb_rgba(&sep_none, gfx.color_value_gray(1.0), 1.0)
	testing.expect_value(t, cn.a, 0.0)

	// Separation with custom tint proc -> DeviceRGB orange spot
	spot_tint :: proc(inputs, outputs: []f64, _: rawptr) -> bool {
		tint := inputs[0]
		outputs[0] = 1.0
		outputs[1] = 1.0 - 0.5 * tint
		outputs[2] = 1.0 - tint
		return true
	}
	sep_spot := gfx.Color_Space{
		kind = .Separation,
		separation = gfx.Separation_Params{
			name      = "PantoneOrange",
			alternate = &gfx.DEVICE_RGB_CS,
			tint_proc = spot_tint,
		},
	}
	cs_full := gfx.color_to_srgb_rgba(&sep_spot, gfx.color_value_gray(1.0))
	testing.expect(t, abs(cs_full.r - 1.0) < 1e-9 && abs(cs_full.g - 0.5) < 1e-9 && abs(cs_full.b) < 1e-9)

	// DeviceN with 2 colorants -> DeviceRGB
	dn_tint :: proc(inputs, outputs: []f64, _: rawptr) -> bool {
		c := inputs[0]
		y := inputs[1]
		outputs[0] = 1.0 - c
		outputs[1] = 1.0
		outputs[2] = 1.0 - y
		return true
	}
	dn_cs := gfx.Color_Space{
		kind = .DeviceN,
		devicen = gfx.DeviceN_Params{
			names     = {"Cyan", "Yellow"},
			alternate = &gfx.DEVICE_RGB_CS,
			tint_proc = dn_tint,
		},
	}
	dn_col := gfx.color_to_srgb_rgba(&dn_cs, gfx.color_value_slice([]f64{1.0, 1.0}))
	testing.expect(t, abs(dn_col.r) < 1e-9 && abs(dn_col.g - 1.0) < 1e-9 && abs(dn_col.b) < 1e-9)
	testing.expect(t, !math.is_nan(dn_col.r))
}
