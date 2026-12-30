package test_raster

import "core:math"
import "core:testing"
import gfx "../../../src/gfx"

@(private)
append_u16_be :: proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8(v >> 8), u8(v & 0xFF))
}

@(private)
append_u32_be :: proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8((v >> 24) & 0xFF), u8((v >> 16) & 0xFF), u8((v >> 8) & 0xFF), u8(v & 0xFF))
}

@(private)
append_s15f16_be :: proc(buf: ^[dynamic]u8, v: f64) {
	raw := i32(math.round(v * 65536.0))
	append_u32_be(buf, u32(raw))
}

@(private)
build_test_icc_header :: proc(buf: ^[dynamic]u8, cs, pcs: [4]u8, tag_count: u32) {
	resize(buf, 132)
	// Version 2.1
	buf[8] = 2
	buf[9] = 0x10
	// Device class 'mntr'
	buf[12], buf[13], buf[14], buf[15] = 'm', 'n', 't', 'r'
	// Color space & PCS
	buf[16], buf[17], buf[18], buf[19] = cs[0], cs[1], cs[2], cs[3]
	buf[20], buf[21], buf[22], buf[23] = pcs[0], pcs[1], pcs[2], pcs[3]
	// Magic 'acsp'
	buf[36], buf[37], buf[38], buf[39] = 'a', 'c', 's', 'p'
	// D50 illuminant at bytes 68..80
	d50 := [3]f64{0.9642, 1.0000, 0.8249}
	for i in 0..<3 {
		raw := u32(i32(math.round(d50[i] * 65536.0)))
		off := 68 + i * 4
		buf[off + 0] = u8((raw >> 24) & 0xFF)
		buf[off + 1] = u8((raw >> 16) & 0xFF)
		buf[off + 2] = u8((raw >> 8) & 0xFF)
		buf[off + 3] = u8(raw & 0xFF)
	}
	// Tag count at 128..132
	buf[128] = u8((tag_count >> 24) & 0xFF)
	buf[129] = u8((tag_count >> 16) & 0xFF)
	buf[130] = u8((tag_count >> 8) & 0xFF)
	buf[131] = u8(tag_count & 0xFF)
}

@(private)
build_xyz_tag_bytes :: proc(x, y, z: f64) -> [20]u8 {
	tmp := make([dynamic]u8, 0, 20, context.temp_allocator)
	defer delete(tmp)
	append(&tmp, 'X', 'Y', 'Z', ' ', 0, 0, 0, 0)
	append_s15f16_be(&tmp, x)
	append_s15f16_be(&tmp, y)
	append_s15f16_be(&tmp, z)
	out: [20]u8
	copy(out[:], tmp[:20])
	return out
}

@(private)
build_curv_gamma_bytes :: proc(gamma: f64) -> [14]u8 {
	tmp := make([dynamic]u8, 0, 14, context.temp_allocator)
	defer delete(tmp)
	append(&tmp, 'c', 'u', 'r', 'v', 0, 0, 0, 0)
	append_u32_be(&tmp, 1)
	append_u16_be(&tmp, u16(math.round(gamma * 256.0)))
	out: [14]u8
	copy(out[:], tmp[:14])
	return out
}

@(test)
test_icc_v2_rgb_matrix_trc_and_gray_trc :: proc(t: ^testing.T) {
	// D50-adapted sRGB primaries
	r_xyz := build_xyz_tag_bytes(0.43607, 0.22250, 0.01393)
	g_xyz := build_xyz_tag_bytes(0.38506, 0.71689, 0.09710)
	b_xyz := build_xyz_tag_bytes(0.14307, 0.06061, 0.71417)
	trc := build_curv_gamma_bytes(2.2)

	Tag_Blob :: struct {
		sig:  [4]u8,
		data: []u8,
	}
	blobs := []Tag_Blob{
		{{'r', 'X', 'Y', 'Z'}, r_xyz[:]},
		{{'g', 'X', 'Y', 'Z'}, g_xyz[:]},
		{{'b', 'X', 'Y', 'Z'}, b_xyz[:]},
		{{'r', 'T', 'R', 'C'}, trc[:]},
		{{'g', 'T', 'R', 'C'}, trc[:]},
		{{'b', 'T', 'R', 'C'}, trc[:]},
	}

	raw := make([dynamic]u8, 0, 512)
	defer delete(raw)
	build_test_icc_header(&raw, {'R', 'G', 'B', ' '}, {'X', 'Y', 'Z', ' '}, u32(len(blobs)))

	data_off := u32(132 + len(blobs) * 12)
	for b in blobs {
		append(&raw, b.sig[0], b.sig[1], b.sig[2], b.sig[3])
		append_u32_be(&raw, data_off)
		append_u32_be(&raw, u32(len(b.data)))
		data_off += u32((len(b.data) + 3) & ~int(3))
	}
	for b in blobs {
		append(&raw, ..b.data)
		for len(raw) % 4 != 0 {
			append(&raw, 0)
		}
	}
	// Update profile size header
	sz := u32(len(raw))
	raw[0], raw[1], raw[2], raw[3] = u8(sz >> 24), u8(sz >> 16), u8(sz >> 8), u8(sz)

	prof, err := gfx.icc_profile_parse(raw[:])
	testing.expect_value(t, err, gfx.ICC_Error.None)
	defer gfx.icc_profile_destroy(&prof)

	icc_cs := gfx.Color_Space{
		kind = .ICC_Based,
		icc_based = gfx.ICC_Based_Params{n_components = 3, profile = &prof, alternate = &gfx.DEVICE_RGB_CS},
	}

	red := gfx.color_to_srgb_rgba(&icc_cs, gfx.color_value_rgb(1, 0, 0))
	testing.expect(t, abs(red.r - 1.0) < 0.02 && red.g < 0.02 && red.b < 0.02)

	white := gfx.color_to_srgb_rgba(&icc_cs, gfx.color_value_rgb(1, 1, 1))
	testing.expect(t, abs(white.r - 1.0) < 0.01 && abs(white.g - 1.0) < 0.01 && abs(white.b - 1.0) < 0.01)

	// Gray TRC profile with gamma 2.0
	gray_raw := make([dynamic]u8, 0, 256)
	defer delete(gray_raw)
	build_test_icc_header(&gray_raw, {'G', 'R', 'A', 'Y'}, {'X', 'Y', 'Z', ' '}, 1)
	ktrc := build_curv_gamma_bytes(2.0)
	append(&gray_raw, 'k', 'T', 'R', 'C')
	append_u32_be(&gray_raw, 144)
	append_u32_be(&gray_raw, u32(len(ktrc)))
	append(&gray_raw, ..ktrc[:])

	gprof, gerr := gfx.icc_profile_parse(gray_raw[:])
	testing.expect_value(t, gerr, gfx.ICC_Error.None)
	defer gfx.icc_profile_destroy(&gprof)

	g_rgb, g_ok := gfx.icc_profile_eval_srgb(&gprof, []f64{0.5})
	testing.expect(t, g_ok)
	// Linear Y = 0.5^2 = 0.25 -> sRGB ~ 0.537
	testing.expect(t, abs(g_rgb[0] - 0.537) < 0.02 && abs(g_rgb[0] - g_rgb[1]) < 1e-4)
}

@(test)
test_icc_v2_mft1_mft2_and_v4_mab_luts :: proc(t: ^testing.T) {
	// 1. Test mft1 (8-bit 3D RGB -> Lab PCS)
	// Build minimal 2x2x2 CLUT mapping (1,0,0) to Lab(53.24, 80.09, 67.20) (pure sRGB red in D50!)
	mft1 := make([dynamic]u8, 0, 1024)
	defer delete(mft1)
	append(&mft1, 'm', 'f', 't', '1', 0, 0, 0, 0)
	append(&mft1, 3, 3, 2, 0) // n_in=3, n_out=3, grid=2
	for i in 0..<9 {
		v := 1.0 if (i == 0 || i == 4 || i == 8) else 0.0
		append_s15f16_be(&mft1, v)
	}
	// 3x256 identity input tables
	for _ in 0..<3 {
		for i in 0..<256 {
			append(&mft1, u8(i))
		}
	}
	// 2x2x2x3 CLUT: corner index (r<<2 | g<<1 | b)
	lab_u8 :: proc(l, a, b: f64) -> [3]u8 {
		return {
			u8(clamp(math.round(l / 100.0 * 255.0), 0, 255)),
			u8(clamp(math.round((a + 128.0)), 0, 255)),
			u8(clamp(math.round((b + 128.0)), 0, 255)),
		}
	}
	corners_mft1 := [8][3]u8{
		lab_u8(0, 0, 0),       // 000 black
		lab_u8(32, 79, -108),  // 001 blue
		lab_u8(88, -86, 83),   // 010 green
		lab_u8(91, -48, -14),  // 011 cyan
		lab_u8(53, 80, 67),    // 100 red
		lab_u8(60, 98, -61),   // 101 magenta
		lab_u8(97, -22, 94),   // 110 yellow
		lab_u8(100, 0, 0),     // 111 white
	}
	for c in corners_mft1 {
		append(&mft1, c[0], c[1], c[2])
	}
	// 3x256 identity output tables
	for _ in 0..<3 {
		for i in 0..<256 {
			append(&mft1, u8(i))
		}
	}

	raw1 := make([dynamic]u8, 0, 1200)
	defer delete(raw1)
	build_test_icc_header(&raw1, {'R', 'G', 'B', ' '}, {'L', 'a', 'b', ' '}, 1)
	append(&raw1, 'A', '2', 'B', '0')
	append_u32_be(&raw1, 144)
	append_u32_be(&raw1, u32(len(mft1)))
	append(&raw1, ..mft1[:])

	prof1, err1 := gfx.icc_profile_parse(raw1[:], .Perceptual)
	testing.expect_value(t, err1, gfx.ICC_Error.None)
	defer gfx.icc_profile_destroy(&prof1)

	rgb_red, ok1 := gfx.icc_profile_eval_srgb(&prof1, []f64{1.0, 0.0, 0.0})
	testing.expect(t, ok1)
	testing.expect(t, rgb_red[0] > 0.9 && rgb_red[1] < 0.15 && rgb_red[2] < 0.15)

	// 2. Test mft2 (16-bit 4D CMYK -> XYZ PCS)
	mft2 := make([dynamic]u8, 0, 512)
	defer delete(mft2)
	append(&mft2, 'm', 'f', 't', '2', 0, 0, 0, 0)
	append(&mft2, 4, 3, 2, 0) // 4-in CMYK, 3-out XYZ, grid=2
	for i in 0..<9 {
		v := 1.0 if (i == 0 || i == 4 || i == 8) else 0.0
		append_s15f16_be(&mft2, v)
	}
	append_u16_be(&mft2, 2) // in_entries=2
	append_u16_be(&mft2, 2) // out_entries=2
	// 4 input tables (2 u16 each: 0, 65535)
	for _ in 0..<4 {
		append_u16_be(&mft2, 0)
		append_u16_be(&mft2, 65535)
	}
	// 16 CMYK corners in XYZ PCS (0x8000 = 1.0). Index 0 (0000) = D50 white, Index 8 (1000? no, K is bit 0 in MSB-first loop -> idx 0 = white, idx 15 = black)
	for idx in 0..<16 {
		if idx == 0 {
			// White D50 * 32768
			append_u16_be(&mft2, u16(math.round(gfx.D50_WHITE[0] * 32768.0)))
			append_u16_be(&mft2, u16(math.round(gfx.D50_WHITE[1] * 32768.0)))
			append_u16_be(&mft2, u16(math.round(gfx.D50_WHITE[2] * 32768.0)))
		} else {
			append_u16_be(&mft2, 0)
			append_u16_be(&mft2, 0)
			append_u16_be(&mft2, 0)
		}
	}
	// 3 output tables (2 u16 each)
	for _ in 0..<3 {
		append_u16_be(&mft2, 0)
		append_u16_be(&mft2, 65535)
	}

	raw2 := make([dynamic]u8, 0, 512)
	defer delete(raw2)
	build_test_icc_header(&raw2, {'C', 'M', 'Y', 'K'}, {'X', 'Y', 'Z', ' '}, 1)
	append(&raw2, 'A', '2', 'B', '0')
	append_u32_be(&raw2, 144)
	append_u32_be(&raw2, u32(len(mft2)))
	append(&raw2, ..mft2[:])

	prof2, err2 := gfx.icc_profile_parse(raw2[:], .Perceptual)
	testing.expect_value(t, err2, gfx.ICC_Error.None)
	defer gfx.icc_profile_destroy(&prof2)

	w2, ok2 := gfx.icc_profile_eval_srgb(&prof2, []f64{0, 0, 0, 0})
	testing.expect(t, ok2)
	testing.expect(t, abs(w2[0] - 1.0) < 0.01 && abs(w2[1] - 1.0) < 0.01 && abs(w2[2] - 1.0) < 0.01)

	k2, ok2k := gfx.icc_profile_eval_srgb(&prof2, []f64{1, 1, 1, 1})
	testing.expect(t, ok2k)
	testing.expect(t, k2[0] < 0.01 && k2[1] < 0.01 && k2[2] < 0.01)

	// 3. Test v4 mAB (parametric B-curves + 3x4 matrix scaling to D50 XYZ PCS!)
	mab := make([dynamic]u8, 0, 256)
	defer delete(mab)
	append(&mab, 'm', 'A', 'B', ' ', 0, 0, 0, 0)
	append(&mab, 3, 3, 0, 0)
	append_u32_be(&mab, 32)  // off_b = 32 (3 parametric gamma=1 curves, 16 bytes each = 48 bytes)
	append_u32_be(&mab, 80)  // off_mat = 80 (48 bytes -> ends at 128)
	append_u32_be(&mab, 0)   // off_m = 0
	append_u32_be(&mab, 0)   // off_clut = 0
	append_u32_be(&mab, 0)   // off_a = 0
	for _ in 0..<3 {
		append(&mab, 'p', 'a', 'r', 'a', 0, 0, 0, 0)
		append_u16_be(&mab, 0) // func_type 0 (gamma)
		append_u16_be(&mab, 0)
		append_s15f16_be(&mab, 1.0)
	}
	// Matrix encoding D50_WHITE * (32768/65535) for RGB(1,1,1) -> D50 white
	scale_pcs := 32768.0 / 65535.0
	mat_vals := [12]f64{
		0.43607 * scale_pcs, 0.38506 * scale_pcs, 0.14307 * scale_pcs,
		0.22250 * scale_pcs, 0.71689 * scale_pcs, 0.06061 * scale_pcs,
		0.01393 * scale_pcs, 0.09710 * scale_pcs, 0.71417 * scale_pcs,
		0.0, 0.0, 0.0,
	}
	for mv in mat_vals {
		append_s15f16_be(&mab, mv)
	}

	raw4 := make([dynamic]u8, 0, 300)
	defer delete(raw4)
	build_test_icc_header(&raw4, {'R', 'G', 'B', ' '}, {'X', 'Y', 'Z', ' '}, 1)
	raw4[8] = 4 // v4
	append(&raw4, 'A', '2', 'B', '0')
	append_u32_be(&raw4, 144)
	append_u32_be(&raw4, u32(len(mab)))
	append(&raw4, ..mab[:])

	prof4, err4 := gfx.icc_profile_parse(raw4[:], .Perceptual)
	testing.expect_value(t, err4, gfx.ICC_Error.None)
	defer gfx.icc_profile_destroy(&prof4)

	v4_w, ok4 := gfx.icc_profile_eval_srgb(&prof4, []f64{1, 1, 1})
	testing.expect(t, ok4)
	testing.expect(t, abs(v4_w[0] - 1.0) < 0.01 && abs(v4_w[1] - 1.0) < 0.01 && abs(v4_w[2] - 1.0) < 0.01)
}

@(test)
test_icc_hostile_lejos_and_truncated :: proc(t: ^testing.T) {
	// icc_lejos: tag offset = 0xFFFFFFEC, size = 20 -> wraps 32-bit sum to 0!
	hostile := make([dynamic]u8, 0, 400)
	defer delete(hostile)
	build_test_icc_header(&hostile, {'R', 'G', 'B', ' '}, {'X', 'Y', 'Z', ' '}, 1)
	append(&hostile, 'r', 'X', 'Y', 'Z')
	append_u32_be(&hostile, 0xFFFFFFEC)
	append_u32_be(&hostile, 20)
	resize(&hostile, 400)

	_, err := gfx.icc_profile_parse(hostile[:])
	testing.expect_value(t, err, gfx.ICC_Error.Truncated_Tag)

	// Too short / bad magic
	_, err_short := gfx.icc_profile_parse([]u8{1, 2, 3})
	testing.expect_value(t, err_short, gfx.ICC_Error.Too_Short)

	bad_magic := make([]u8, 160)
	defer delete(bad_magic)
	_, err_magic := gfx.icc_profile_parse(bad_magic)
	testing.expect_value(t, err_magic, gfx.ICC_Error.Bad_Magic)

	// ICC_Based with invalid/nil profile cleanly falls back to alternate DeviceRGB
	fb_cs := gfx.Color_Space{
		kind = .ICC_Based,
		icc_based = gfx.ICC_Based_Params{n_components = 3, profile = nil, alternate = &gfx.DEVICE_RGB_CS},
	}
	col := gfx.color_to_srgb_rgba(&fb_cs, gfx.color_value_rgb(0.25, 0.5, 0.75))
	testing.expect(t, abs(col.r - 0.25) < 1e-12 && abs(col.g - 0.5) < 1e-12 && abs(col.b - 0.75) < 1e-12)
}
