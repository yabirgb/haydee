package test_raster

import "core:math"
import "core:testing"
import gfx "../../../src/gfx"
import raster "../../../src/raster"

@(test)
test_all_16_pdf_blend_modes :: proc(t: ^testing.T) {
	cb := [3]f64{0.2, 0.6, 0.8}
	cs := [3]f64{0.7, 0.3, 0.5}

	// Verify every single one of the 16 modes against exact ISO 32000-1 §11.3.5 formulas
	testing.expect_value(t, gfx.blend_rgb(.Normal, cb, cs), cs)

	mul := gfx.blend_rgb(.Multiply, cb, cs)
	testing.expect(t, abs(mul[0] - 0.14) < 1e-12 && abs(mul[1] - 0.18) < 1e-12 && abs(mul[2] - 0.40) < 1e-12)

	scr := gfx.blend_rgb(.Screen, cb, cs)
	testing.expect(t, abs(scr[0] - (0.2 + 0.7 - 0.14)) < 1e-12)

	ovl := gfx.blend_rgb(.Overlay, cb, cs)
	// cb[0]=0.2<=0.5 -> 2*0.2*0.7=0.28; cb[1]=0.6>0.5 -> 1-2*0.4*0.7=0.44
	testing.expect(t, abs(ovl[0] - 0.28) < 1e-12 && abs(ovl[1] - 0.44) < 1e-12)

	drk := gfx.blend_rgb(.Darken, cb, cs)
	testing.expect(t, drk == [3]f64{0.2, 0.3, 0.5})

	ltn := gfx.blend_rgb(.Lighten, cb, cs)
	testing.expect(t, ltn == [3]f64{0.7, 0.6, 0.8})

	// ColorDodge including boundary conditions (cb=0, cs=1)
	cd := gfx.blend_rgb(.Color_Dodge, [3]f64{0.0, 0.2, 0.5}, [3]f64{1.0, 1.0, 0.5})
	testing.expect(t, cd[0] == 0.0 && cd[1] == 1.0 && abs(cd[2] - 1.0) < 1e-12)

	// ColorBurn including boundary conditions (cb=1, cs=0)
	cburn := gfx.blend_rgb(.Color_Burn, [3]f64{1.0, 0.8, 0.5}, [3]f64{0.0, 0.0, 0.5})
	testing.expect(t, cburn[0] == 1.0 && cburn[1] == 0.0 && abs(cburn[2] - 0.0) < 1e-12)

	// HardLight
	hl := gfx.blend_rgb(.Hard_Light, cb, cs)
	// cs[0]=0.7>0.5 -> 1-2*(0.8)*(0.3)=0.52; cs[1]=0.3<=0.5 -> 2*0.6*0.3=0.36
	testing.expect(t, abs(hl[0] - 0.52) < 1e-12 && abs(hl[1] - 0.36) < 1e-12)

	// SoftLight: cb<=0.25 vs cb>0.25 branches
	sl := gfx.blend_rgb(.Soft_Light, [3]f64{0.2, 0.64, 0.5}, [3]f64{0.8, 0.8, 0.25})
	d0 := ((16.0 * 0.2 - 12.0) * 0.2 + 4.0) * 0.2
	exp0 := 0.2 + (2.0 * 0.8 - 1.0) * (d0 - 0.2)
	exp1 := 0.64 + (2.0 * 0.8 - 1.0) * (math.sqrt(0.64) - 0.64)
	exp2 := 0.5 - (1.0 - 2.0 * 0.25) * 0.5 * 0.5
	testing.expect(t, abs(sl[0] - exp0) < 1e-12 && abs(sl[1] - exp1) < 1e-12 && abs(sl[2] - exp2) < 1e-12)

	diff := gfx.blend_rgb(.Difference, cb, cs)
	testing.expect(t, abs(diff[0] - 0.5) < 1e-12 && abs(diff[1] - 0.3) < 1e-12 && abs(diff[2] - 0.3) < 1e-12)

	excl := gfx.blend_rgb(.Exclusion, cb, cs)
	testing.expect(t, abs(excl[0] - (0.2 + 0.7 - 0.28)) < 1e-12)

	// Non-separable modes preserve target luminosity and avoid NaN
	lum_cb := gfx.luminosity_rgb(cb)
	lum_cs := gfx.luminosity_rgb(cs)

	c_hue := gfx.blend_rgb(.Hue, cb, cs)
	c_sat := gfx.blend_rgb(.Saturation, cb, cs)
	c_col := gfx.blend_rgb(.Color, cb, cs)
	c_lum := gfx.blend_rgb(.Luminosity, cb, cs)

	testing.expect(t, abs(gfx.luminosity_rgb(c_hue) - lum_cb) < 1e-5)
	testing.expect(t, abs(gfx.luminosity_rgb(c_sat) - lum_cb) < 1e-5)
	testing.expect(t, abs(gfx.luminosity_rgb(c_col) - lum_cb) < 1e-5)
	testing.expect(t, abs(gfx.luminosity_rgb(c_lum) - lum_cs) < 1e-5)
}

@(test)
test_isolated_vs_non_isolated_groups :: proc(t: ^testing.T) {
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)
	raster.path_rect(&pb, 0, 0, 8, 8)
	rect_path := raster.path_builder_as_path(&pb)

	run_case :: proc(t: ^testing.T, rect_path: raster.Path, isolated: bool) -> [4]u8 {
		fb: raster.Framebuffer
		testing.expect_value(t, raster.framebuffer_alloc(&fb, 8, 8), raster.Render_Error.None)
		defer raster.framebuffer_destroy(&fb)

		cmds := []raster.Render_Cmd{
			// Backdrop: opaque red
			{
				kind       = .Fill_Path,
				path       = rect_path,
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = gfx.RGBA_F64{1, 0, 0, 1},
				blend_mode = .Normal,
			},
			// Transparency group (ca = 0.5, Normal blend)
			{
				kind        = .Begin_Group,
				isolated    = isolated,
				knockout    = false,
				group_alpha = 0.5,
				blend_mode  = .Normal,
			},
			// Inside group: blue with Multiply at alpha = 0.5
			{
				kind       = .Fill_Path,
				path       = rect_path,
				rule       = .Non_Zero,
				ctm        = gfx.MATRIX_IDENTITY,
				color      = gfx.RGBA_F64{0, 0, 1, 0.5},
				blend_mode = .Multiply,
			},
			{kind = .End_Group},
		}

		_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{
			band_height  = 4,
			thread_count = 1,
			clear_color  = gfx.RGBA_F64{0, 0, 0, 1},
		})
		testing.expect_value(t, err, raster.Render_Error.None)
		return [4]u8{fb.pixels[0], fb.pixels[1], fb.pixels[2], fb.pixels[3]}
	}

	// Isolated: group starts empty -> Multiply against nothing gives pure blue -> 0.25 blue + 0.75 red
	px_iso := run_case(t, rect_path, true)
	testing.expect(t, abs(int(px_iso[0]) - 191) <= 1)
	testing.expect_value(t, px_iso[1], u8(0))
	testing.expect(t, abs(int(px_iso[2]) - 64) <= 1)
	testing.expect_value(t, px_iso[3], u8(255))

	// Non-isolated: Multiply interacts with outer red backdrop -> (0,0,0) -> final (0.75, 0, 0)
	px_noniso := run_case(t, rect_path, false)
	testing.expect(t, abs(int(px_noniso[0]) - 191) <= 1)
	testing.expect_value(t, px_noniso[1], u8(0))
	testing.expect_value(t, px_noniso[2], u8(0))
	testing.expect_value(t, px_noniso[3], u8(255))
}

@(test)
test_knockout_group_and_smask_alpha_luminosity :: proc(t: ^testing.T) {
	pb_full, pb_half: raster.Path_Builder
	raster.path_builder_init(&pb_full)
	raster.path_builder_init(&pb_half)
	defer raster.path_builder_destroy(&pb_full)
	defer raster.path_builder_destroy(&pb_half)

	raster.path_rect(&pb_full, 0, 0, 16, 16)
	raster.path_rect(&pb_half, 0, 0, 8, 16)

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 16, 16), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Knockout group over white backdrop: opaque red on whole box, then 50% blue on left half.
	// In knockout group, left half MUST knock out red completely -> 50% blue over white = (0.5, 0.5, 1.0).
	cmds := []raster.Render_Cmd{
		{
			kind        = .Begin_Group,
			isolated    = false,
			knockout    = true,
			group_alpha = 1.0,
			blend_mode  = .Normal,
		},
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_full),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{1, 0, 0, 1},
			blend_mode = .Normal,
		},
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_half),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0, 0, 1, 0.5},
			blend_mode = .Normal,
		},
		{kind = .End_Group},
	}

	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{
		band_height  = 8,
		thread_count = 2,
		clear_color  = gfx.RGBA_F64{1, 1, 1, 1},
	})
	testing.expect_value(t, err, raster.Render_Error.None)

	// Left half (x=2, y=2): 0.5*white + 0.5*blue = (128, 128, 255)
	left_idx := (2 * 16 + 2) * 4
	testing.expect(t, abs(int(fb.pixels[left_idx + 0]) - 128) <= 1)
	testing.expect(t, abs(int(fb.pixels[left_idx + 1]) - 128) <= 1)
	testing.expect_value(t, fb.pixels[left_idx + 2], u8(255))

	// Right half (x=12, y=2): red (255, 0, 0)
	right_idx := (2 * 16 + 12) * 4
	testing.expect_value(t, fb.pixels[right_idx + 0], u8(255))
	testing.expect_value(t, fb.pixels[right_idx + 1], u8(0))
	testing.expect_value(t, fb.pixels[right_idx + 2], u8(0))

	// Test SMask Luminosity with custom BC = [0.5, 0.5, 0.5] and Alpha SMask
	fb2: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb2, 16, 16), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb2)

	sm_cmds := []raster.Render_Cmd{
		// Luminosity SMask with BC=[0.5, 0.5, 0.5]; left half painted white (lum=1.0), right half unpainted -> BC lum=0.5!
		{
			kind  = .Begin_SMask,
			smask = gfx.Soft_Mask{kind = .Luminosity, has_bc = true, bc = {0.5, 0.5, 0.5}},
		},
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_half),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		},
		{kind = .End_SMask},
		// Paint solid red over black backdrop using this luminosity SMask
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_full),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{1, 0, 0, 1},
			blend_mode = .Normal,
		},
	}

	_, err2 := raster.render_bands_parallel(&fb2, sm_cmds, raster.Band_Config{
		band_height  = 8,
		thread_count = 1,
		clear_color  = gfx.RGBA_F64{0, 0, 0, 1},
	})
	testing.expect_value(t, err2, raster.Render_Error.None)
	testing.expect_value(t, fb2.pixels[left_idx + 0], u8(255))
	testing.expect(t, abs(int(fb2.pixels[right_idx + 0]) - 128) <= 2)

	// Test Alpha SMask applied to a transparency group + non-Normal Difference blend mode
	fb3: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb3, 16, 16), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb3)

	alpha_sm_cmds := []raster.Render_Cmd{
		// Paint explicit page backdrop so Group Difference blends against (0.8, 0.4, 0.2) rather than paper
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_full),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0.8, 0.4, 0.2, 1.0},
			blend_mode = .Normal,
		},
		{
			kind  = .Begin_SMask,
			smask = gfx.Soft_Mask{kind = .Alpha},
		},
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_half),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0, 0, 0, 0.5}, // alpha = 0.5 on left half, 0.0 on right half!
			blend_mode = .Normal,
		},
		{kind = .End_SMask},
		{
			kind        = .Begin_Group,
			isolated    = true,
			knockout    = false,
			group_alpha = 1.0,
			blend_mode  = .Difference,
		},
		{
			kind       = .Fill_Path,
			path       = raster.path_builder_as_path(&pb_full),
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{1, 1, 1, 1},
			blend_mode = .Normal,
		},
		{kind = .End_Group},
	}

	_, err3 := raster.render_bands_parallel(&fb3, alpha_sm_cmds, raster.Band_Config{
		band_height  = 8,
		thread_count = 2,
		clear_color  = gfx.RGBA_F64{0.8, 0.4, 0.2, 1.0},
	})
	testing.expect_value(t, err3, raster.Render_Error.None)
	// Left half: 50% Difference((0.8,0.4,0.2), (1,1,1)) = 0.5*(0.2,0.6,0.8) + 0.5*(0.8,0.4,0.2) = (0.5, 0.5, 0.5)
	testing.expect(t, abs(int(fb3.pixels[left_idx + 0]) - 128) <= 2)
	testing.expect(t, abs(int(fb3.pixels[left_idx + 1]) - 128) <= 2)
	testing.expect(t, abs(int(fb3.pixels[left_idx + 2]) - 128) <= 2)
	// Right half: SMask alpha=0 -> backdrop untouched (204, 102, 51)
	testing.expect(t, abs(int(fb3.pixels[right_idx + 0]) - 204) <= 1)
	testing.expect(t, abs(int(fb3.pixels[right_idx + 1]) - 102) <= 1)
	testing.expect(t, abs(int(fb3.pixels[right_idx + 2]) - 51) <= 1)
}

@(test)
test_nested_smask_ramas :: proc(t: ^testing.T) {
	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)
	raster.path_rect(&pb, 0, 0, 16, 16)
	rect_p := raster.path_builder_as_path(&pb)

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 16, 16), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Nested SMask (smask_ramas):
	// Outer Luminosity SMask receives white (lum=1.0) painted at alpha=0.5 modulated by Inner Alpha SMask (0.5)!
	// Net outer mask = 0.25 -> opaque red painted through outer mask over black = ~64 red!
	cmds := []raster.Render_Cmd{
		{
			kind  = .Begin_SMask,
			smask = gfx.Soft_Mask{kind = .Luminosity, has_bc = true, bc = {0, 0, 0}},
		},
		{kind = .Save_State},
		{
			kind  = .Begin_SMask,
			smask = gfx.Soft_Mask{kind = .Alpha},
		},
		{
			kind       = .Fill_Path,
			path       = rect_p,
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{0, 0, 0, 0.5},
			blend_mode = .Normal,
		},
		{kind = .End_SMask},
		{
			kind       = .Fill_Path,
			path       = rect_p,
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{1, 1, 1, 0.5},
			blend_mode = .Normal,
		},
		{kind = .Restore_State},
		{kind = .End_SMask},
		{
			kind       = .Fill_Path,
			path       = rect_p,
			rule       = .Non_Zero,
			ctm        = gfx.MATRIX_IDENTITY,
			color      = gfx.RGBA_F64{1, 0, 0, 1},
			blend_mode = .Normal,
		},
	}

	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{
		band_height  = 8,
		thread_count = 2,
		clear_color  = gfx.RGBA_F64{0, 0, 0, 1},
	})
	testing.expect_value(t, err, raster.Render_Error.None)

	idx := (8 * 16 + 8) * 4
	testing.expect(t, abs(int(fb.pixels[idx + 0]) - 64) <= 3 && fb.pixels[idx + 1] == 0 && fb.pixels[idx + 2] == 0)
}
