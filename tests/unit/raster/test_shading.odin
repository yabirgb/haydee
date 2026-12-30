package test_raster

import "core:math"
import "core:mem"
import "core:slice"
import "core:testing"
import gfx "../../../src/gfx"
import raster "../../../src/raster"

@(private)
pack_u16_be :: proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8(v >> 8), u8(v & 0xFF))
}

@(test)
test_shading_type1_type2_type3_bbox_background_degenerate :: proc(t: ^testing.T) {
	W :: 32
	H :: 32

	// 1. Type 1 Function-Based Shading: f(u, v) = (u, v, 0.5)
	fn_t1 :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		out_vals[0] = clamp(in_vals[0], 0.0, 1.0)
		out_vals[1] = clamp(in_vals[1], 0.0, 1.0)
		out_vals[2] = 0.5
		return true
	}
	sh1 := raster.Shading_Desc{
		shading_type = .Function,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_t1,
		domain_2d    = {0, 1, 0, 1},
		sh_matrix    = gfx.Matrix_2D{32, 0, 0, 32, 0, 0},
	}

	fb1: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb1, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb1)

	cmds1 := []raster.Render_Cmd{{kind = .Fill_Shading, shading = &sh1, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}}}
	_, err1 := raster.render_bands_parallel(&fb1, cmds1, raster.Band_Config{band_height = 8, thread_count = 2, clear_color = {0, 0, 0, 1}})
	testing.expect_value(t, err1, raster.Render_Error.None)
	// Near (24, 8): u ~ 0.76, v ~ 0.26 -> R > 180, G ~ 68, B ~ 128
	idx1 := (8 * W + 24) * 4
	testing.expect(t, fb1.pixels[idx1 + 0] > 180 && abs(int(fb1.pixels[idx1 + 1]) - 68) <= 6 && abs(int(fb1.pixels[idx1 + 2]) - 128) <= 2)

	// 2. Type 2 Axial with /Extend [false false], /Background, and /BBox (fondo_patron + patron_bbox)
	fn_axial :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		s := clamp(in_vals[0], 0.0, 1.0)
		out_vals[0] = s
		out_vals[1] = 1.0 - s
		out_vals[2] = 0.0
		return true
	}
	sh2 := raster.Shading_Desc{
		shading_type   = .Axial,
		color_space    = &gfx.DEVICE_RGB_CS,
		fn             = fn_axial,
		coords         = {8, 0, 16, 0, 0, 0},
		domain_1d      = {0, 1},
		extend         = {false, false},
		has_background = true,
		background     = gfx.color_value_rgb(0.0, 0.0, 1.0), // blue outside [8, 16]
		has_bbox       = true,
		bbox           = gfx.Rect_F64{0, 0, 24, 32}, // outside x>24 paints nothing!
	}

	fb2: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb2, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb2)

	cmds2 := []raster.Render_Cmd{{kind = .Fill_Shading, shading = &sh2, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}}}
	_, err2 := raster.render_bands_parallel(&fb2, cmds2, raster.Band_Config{band_height = 8, thread_count = 2, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err2, raster.Render_Error.None)

	// x=4 (inside BBox, outside axis [8,16]) -> Background blue (0,0,255)
	p_bg := (10 * W + 4) * 4
	testing.expect_value(t, fb2.pixels[p_bg + 0], u8(0))
	testing.expect_value(t, fb2.pixels[p_bg + 2], u8(255))
	// x=12 (midpoint of [8,16]) -> ~(128, 128, 0)
	p_mid := (10 * W + 12) * 4
	testing.expect(t, abs(int(fb2.pixels[p_mid + 0]) - 144) <= 20 && fb2.pixels[p_mid + 2] == 0)
	// x=28 (outside BBox [0,24]) -> page clear white (255,255,255)
	p_out := (10 * W + 28) * 4
	testing.expect_value(t, fb2.pixels[p_out + 0], u8(255))
	testing.expect_value(t, fb2.pixels[p_out + 1], u8(255))
	testing.expect_value(t, fb2.pixels[p_out + 2], u8(255))

	// Degenerate Axial (coords start == end -> paints NOTHING, axial_nulo)
	sh2_null := sh2
	sh2_null.coords = {10, 10, 10, 10, 0, 0}
	fb2n: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb2n, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb2n)
	_, _ = raster.render_bands_parallel(&fb2n, []raster.Render_Cmd{{kind = .Fill_Shading, shading = &sh2_null, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}}}, raster.Band_Config{clear_color = {0.2, 0.4, 0.6, 1}})
	testing.expect_value(t, fb2n.pixels[0], u8(51))

	// Radial Extend negative-radius half-cone guard (ISO §8.7.4.5.4):
	// r0=0 at (20, 16), r1=10 at (10, 16) with extend={true, true}.
	// At x=26, y=16: dx=-10, dr=10, px=6 -> A=0, B=-2*(6*(-10)+0) = 120, C=36 -> s=-36/120=-0.3 -> r(-0.3)=-3 < 0 -> MUST NOT paint!
	sh3_cone := raster.Shading_Desc{
		shading_type = .Radial,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_axial,
		coords       = {20, 16, 0, 10, 16, 10},
		domain_1d    = {0, 1},
		extend       = {true, true},
	}
	fb3c: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb3c, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb3c)
	_, _ = raster.render_bands_parallel(&fb3c, []raster.Render_Cmd{{kind = .Fill_Shading, shading = &sh3_cone, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}}}, raster.Band_Config{band_height = 8, thread_count = 1, clear_color = {0.1, 0.2, 0.3, 1}})
	p_neg := (16 * W + 26) * 4
	testing.expect(t, abs(int(fb3c.pixels[p_neg + 0]) - 26) <= 1 && abs(int(fb3c.pixels[p_neg + 2]) - 77) <= 1)

	// 3. Type 3 Radial Shading centered at (16, 16), r0=0 -> r1=10
	sh3 := raster.Shading_Desc{
		shading_type = .Radial,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_axial,
		coords       = {16, 16, 0, 16, 16, 10},
		domain_1d    = {0, 1},
		extend       = {false, false},
	}
	fb3: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb3, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb3)
	_, _ = raster.render_bands_parallel(&fb3, []raster.Render_Cmd{{kind = .Fill_Shading, shading = &sh3, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}}}, raster.Band_Config{band_height = 8, thread_count = 2, clear_color = {0, 0, 0, 1}})
	// Center (16, 16) -> t near 0 -> green!
	p_c := (16 * W + 16) * 4
	testing.expect(t, fb3.pixels[p_c + 1] > 230 && fb3.pixels[p_c + 0] < 30)
	// Outside radius 10 at (30, 30) -> untouched black
	p_far := (30 * W + 30) * 4
	testing.expect_value(t, fb3.pixels[p_far + 0], u8(0))
	testing.expect_value(t, fb3.pixels[p_far + 1], u8(0))
}

@(test)
test_shading_type4_type5_type6_type7_and_bit_padding :: proc(t: ^testing.T) {
	W :: 32
	H :: 32

	// Type 4 with /BitsPerFlag 2 (58 bits padded to 8 bytes per vertex, malla_relleno!)
	stream4 := make([dynamic]u8, 0, 64)
	defer delete(stream4)
	pack_v_bpf2 :: proc(buf: ^[dynamic]u8, x, y: f64, r, g, b: u8) {
		ex := u64(math.round(x / 32.0 * 65535.0))
		ey := u64(math.round(y / 32.0 * 65535.0))
		word := (ex << 40) | (ey << 24) | (u64(r) << 16) | (u64(g) << 8) | u64(b)
		shifted := word << 6 // 2 MSB flag bits = 00, 6 LSB pad bits = 0
		for i := 7; i >= 0; i -= 1 {
			append(buf, u8((shifted >> uint(i * 8)) & 0xFF))
		}
	}
	// Two triangles covering [0, 32] x [0, 32] with color (200, 80, 60)
	verts4 := [6][2]f64{{0, 0}, {32, 0}, {32, 32}, {0, 0}, {32, 32}, {0, 32}}
	for p in verts4 {
		pack_v_bpf2(&stream4, p[0], p[1], 200, 80, 60)
	}
	sh4 := raster.Shading_Desc{
		shading_type   = .Free_Form_Gouraud,
		color_space    = &gfx.DEVICE_RGB_CS,
		bits_per_flag  = 2,
		bits_per_coord = 16,
		bits_per_comp  = 8,
		decode         = {0, 32, 0, 32, 0, 1, 0, 1, 0, 1},
		stream_data    = stream4[:],
	}

	// Type 5 Lattice 2x2 covering [0, 32] x [0, 32] with color (60, 160, 180)
	stream5 := make([dynamic]u8, 0, 32)
	defer delete(stream5)
	for y in ([]f64{0, 32}) {
		for x in ([]f64{0, 32}) {
			pack_u16_be(&stream5, u16(math.round(x / 32.0 * 65535.0)))
			pack_u16_be(&stream5, u16(math.round(y / 32.0 * 65535.0)))
			append(&stream5, 60, 160, 180)
		}
	}
	sh5 := raster.Shading_Desc{
		shading_type     = .Lattice_Gouraud,
		color_space      = &gfx.DEVICE_RGB_CS,
		bits_per_coord   = 16,
		bits_per_comp    = 8,
		vertices_per_row = 2,
		decode           = {0, 32, 0, 32, 0, 1, 0, 1, 0, 1},
		stream_data      = stream5[:],
	}

	// Type 6 Coons patch (straight borders, color (200, 90, 40))
	stream6 := make([dynamic]u8, 0, 80)
	defer delete(stream6)
	append(&stream6, 0) // flag 0
	w3, h3 := 32.0 / 3.0, 32.0 / 3.0
	pts6 := [12][2]f64{
		{0, 0}, {0, h3}, {0, 2 * h3},
		{0, 32}, {w3, 32}, {2 * w3, 32},
		{32, 32}, {32, 2 * h3}, {32, h3},
		{32, 0}, {2 * w3, 0}, {w3, 0},
	}
	for p in pts6 {
		pack_u16_be(&stream6, u16(math.round(p[0] / 32.0 * 65535.0)))
		pack_u16_be(&stream6, u16(math.round(p[1] / 32.0 * 65535.0)))
	}
	for _ in 0..<4 {
		append(&stream6, 200, 90, 40)
	}
	sh6 := raster.Shading_Desc{
		shading_type   = .Coons_Patch,
		color_space    = &gfx.DEVICE_RGB_CS,
		bits_per_flag  = 8,
		bits_per_coord = 16,
		bits_per_comp  = 8,
		decode         = {0, 32, 0, 32, 0, 1, 0, 1, 0, 1},
		stream_data    = stream6[:],
	}

	// Type 7 Tensor patch (16 points, color (150, 70, 170))
	stream7 := make([dynamic]u8, 0, 100)
	defer delete(stream7)
	append(&stream7, 0)
	for p in pts6 {
		pack_u16_be(&stream7, u16(math.round(p[0] / 32.0 * 65535.0)))
		pack_u16_be(&stream7, u16(math.round(p[1] / 32.0 * 65535.0)))
	}
	inner7 := [4][2]f64{{w3, h3}, {w3, 2 * h3}, {2 * w3, 2 * h3}, {2 * w3, h3}}
	for p in inner7 {
		pack_u16_be(&stream7, u16(math.round(p[0] / 32.0 * 65535.0)))
		pack_u16_be(&stream7, u16(math.round(p[1] / 32.0 * 65535.0)))
	}
	for _ in 0..<4 {
		append(&stream7, 150, 70, 170)
	}
	sh7 := raster.Shading_Desc{
		shading_type   = .Tensor_Patch,
		color_space    = &gfx.DEVICE_RGB_CS,
		bits_per_flag  = 8,
		bits_per_coord = 16,
		bits_per_comp  = 8,
		decode         = {0, 32, 0, 32, 0, 1, 0, 1, 0, 1},
		stream_data    = stream7[:],
	}

	check_solid_mesh :: proc(t: ^testing.T, sh: ^raster.Shading_Desc, exp_r, exp_g, exp_b: u8) {
		fb: raster.Framebuffer
		testing.expect_value(t, raster.framebuffer_alloc(&fb, 32, 32), raster.Render_Error.None)
		defer raster.framebuffer_destroy(&fb)
		_, err := raster.render_bands_parallel(&fb, []raster.Render_Cmd{{kind = .Fill_Shading, shading = sh, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}}}, raster.Band_Config{band_height = 8, thread_count = 2, clear_color = {0, 0, 0, 1}})
		testing.expect_value(t, err, raster.Render_Error.None)
		// Check center AND diagonal pixel (16, 16) for zero shared-edge seam!
		for pt in ([2][2]int{{16, 16}, {8, 20}}) {
			idx := (pt[1] * 32 + pt[0]) * 4
			testing.expect(t, abs(int(fb.pixels[idx + 0]) - int(exp_r)) <= 1)
			testing.expect(t, abs(int(fb.pixels[idx + 1]) - int(exp_g)) <= 1)
			testing.expect(t, abs(int(fb.pixels[idx + 2]) - int(exp_b)) <= 1)
		}
	}

	check_solid_mesh(t, &sh4, 200, 80, 60)
	check_solid_mesh(t, &sh5, 60, 160, 180)
	check_solid_mesh(t, &sh6, 200, 90, 40)
	check_solid_mesh(t, &sh7, 150, 70, 170)
}

@(test)
test_shading_hostile_malla_fila_enorme_and_sin_bits :: proc(t: ^testing.T) {
	// malla_fila_enorme: /VerticesPerRow = 2^40 (1099511627776) with 70 bytes data
	dummy := [70]u8{}
	sh_giant_row := raster.Shading_Desc{
		shading_type     = .Lattice_Gouraud,
		color_space      = &gfx.DEVICE_RGB_CS,
		bits_per_coord   = 16,
		bits_per_comp    = 8,
		vertices_per_row = 1099511627776,
		decode           = {0, 600, 0, 600, 0, 1, 0, 1, 0, 1},
		stream_data      = dummy[:],
	}
	tris := make([dynamic]raster.Mesh_Triangle, 0, 4)
	defer delete(tris)
	err_giant := raster.decode_shading_mesh_triangles(&sh_giant_row, gfx.MATRIX_IDENTITY, &tris)
	testing.expect_value(t, err_giant, raster.Shading_Error.Truncated_Stream)
	testing.expect_value(t, len(tris), 0)

	// malla_sin_bits: all BitsPer* == 0
	sh_zero_bits := raster.Shading_Desc{
		shading_type   = .Free_Form_Gouraud,
		color_space    = &gfx.DEVICE_RGB_CS,
		bits_per_flag  = 0,
		bits_per_coord = 0,
		bits_per_comp  = 0,
		decode         = {0, 500, 0, 500, 0, 1, 0, 1, 0, 1},
		stream_data    = dummy[:],
	}
	err_zero := raster.decode_shading_mesh_triangles(&sh_zero_bits, gfx.MATRIX_IDENTITY, &tris)
	testing.expect_value(t, err_zero, raster.Shading_Error.Invalid_Shading)
	testing.expect_value(t, len(tris), 0)
}

@(test)
test_shading_pattern_type2_shape_and_chained_coons_patch :: proc(t: ^testing.T) {
	// PatternType 2: shape [0, 32]x[0, 32] filled with Axial shading clipped by /BBox [0, 16]x[0, 32]
	fn_solid :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		_ = in_vals
		out_vals[0], out_vals[1], out_vals[2] = 0.35, 0.2, 0.65
		return true
	}
	sh_pat := raster.Shading_Desc{
		shading_type = .Axial,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_solid,
		coords       = {0, 0, 32, 0, 0, 0},
		domain_1d    = {0, 1},
		extend       = {true, true},
		has_bbox     = true,
		bbox         = gfx.Rect_F64{0, 0, 16, 32},
	}

	pb: raster.Path_Builder
	raster.path_builder_init(&pb)
	defer raster.path_builder_destroy(&pb)
	raster.path_rect(&pb, 0, 0, 32, 32)

	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 32, 32), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	cmds := []raster.Render_Cmd{
		{
			kind              = .Fill_Shading,
			path              = raster.path_builder_as_path(&pb),
			rule              = .Non_Zero,
			ctm               = gfx.MATRIX_IDENTITY,
			color             = {0, 0, 0, 1},
			shading           = &sh_pat,
			has_shading_shape = true,
			blend_mode        = .Normal,
		},
	}
	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{band_height = 8, thread_count = 2, clear_color = {0.8, 0.8, 0.4, 1}})
	testing.expect_value(t, err, raster.Render_Error.None)

	// Inside BBox (8, 16): shading color (~89, 51, 166)
	p_in := (16 * 32 + 8) * 4
	testing.expect(t, abs(int(fb.pixels[p_in + 0]) - 89) <= 2 && abs(int(fb.pixels[p_in + 2]) - 166) <= 2)
	// Outside BBox (24, 16): clear background (~204, 204, 102)
	p_out := (16 * 32 + 24) * 4
	testing.expect(t, abs(int(fb.pixels[p_out + 0]) - 204) <= 1 && abs(int(fb.pixels[p_out + 2]) - 102) <= 1)

	// Chained Coons Patch: flag 0 patch [0, 16]x[0, 32] + flag 1 continuation patch [16, 32]x[0, 32]
	stream_chain := make([dynamic]u8, 0, 160)
	defer delete(stream_chain)
	append(&stream_chain, 0)
	h3 := 32.0 / 3.0
	p0_pts := [12][2]f64{
		{0, 0}, {0, h3}, {0, 2 * h3},
		{0, 32}, {16.0 / 3.0, 32}, {32.0 / 3.0, 32},
		{16, 32}, {16, 2 * h3}, {16, h3},
		{16, 0}, {32.0 / 3.0, 0}, {16.0 / 3.0, 0},
	}
	for p in p0_pts {
		pack_u16_be(&stream_chain, u16(math.round(p[0] / 32.0 * 65535.0)))
		pack_u16_be(&stream_chain, u16(math.round(p[1] / 32.0 * 65535.0)))
	}
	for _ in 0..<4 {
		append(&stream_chain, 40, 200, 120)
	}
	// Flag 1 continuation attaches along p0[3..6] = (0,32)->(16,32)? No, shared edge is p[0..3][3] = (0,32)..(16,32) -> extend upward/right!
	// Let's attach flag 1 with 8 boundary points extending x to 32
	append(&stream_chain, 1)
	p1_pts := [8][2]f64{
		{21, 32}, {26, 32}, {32, 32},
		{32, 21}, {32, 11}, {32, 0},
		{26, 0}, {21, 0},
	}
	for p in p1_pts {
		pack_u16_be(&stream_chain, u16(math.round(p[0] / 32.0 * 65535.0)))
		pack_u16_be(&stream_chain, u16(math.round(p[1] / 32.0 * 65535.0)))
	}
	for _ in 0..<2 {
		append(&stream_chain, 40, 200, 120)
	}
	sh_chain := raster.Shading_Desc{
		shading_type   = .Coons_Patch,
		color_space    = &gfx.DEVICE_RGB_CS,
		bits_per_flag  = 8,
		bits_per_coord = 16,
		bits_per_comp  = 8,
		decode         = {0, 32, 0, 32, 0, 1, 0, 1, 0, 1},
		stream_data    = stream_chain[:],
	}
	tris := make([dynamic]raster.Mesh_Triangle, 0, 16)
	defer delete(tris)
	testing.expect_value(t, raster.decode_shading_mesh_triangles(&sh_chain, gfx.MATRIX_IDENTITY, &tris), raster.Shading_Error.None)
	testing.expect(t, len(tris) >= 4)
}

@(test)
test_shading_alpha_zero_skipped :: proc(t: ^testing.T) {
	fn_red :: proc(in_vals, out_vals: []f64, _: rawptr) -> bool {
		_ = in_vals
		out_vals[0], out_vals[1], out_vals[2] = 1.0, 0.0, 0.0
		return true
	}
	sh := raster.Shading_Desc{
		shading_type = .Axial,
		color_space  = &gfx.DEVICE_RGB_CS,
		fn           = fn_red,
		coords       = {0, 0, 16, 0, 0, 0},
		domain_1d    = {0, 1},
		extend       = {true, true},
	}
	fb: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb, 16, 16), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb)

	cmds := []raster.Render_Cmd{{kind = .Fill_Shading, shading = &sh, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 0.0}}}
	_, err := raster.render_bands_parallel(&fb, cmds, raster.Band_Config{band_height = 8, thread_count = 1, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err, raster.Render_Error.None)
	// Backdrop must stay solid white (zero alpha does NOT fall back to 1.0!)
	testing.expect_value(t, fb.pixels[0], u8(255))
	testing.expect_value(t, fb.pixels[1], u8(255))
	testing.expect_value(t, fb.pixels[2], u8(255))
}

@(test)
test_shading_batch_fn_parallel_consistency :: proc(t: ^testing.T) {
	W :: 128
	H :: 128

	// Axial gradient with /BBox + /Background and a trap sample at t ~= 0.5 that exercises
	// batch->scalar fallback for that single row while worker_scratch caches allocations per band.
	batch_eval :: proc(
		in_vals: []f64,
		out_vals: []f64,
		n_samples: int,
		ctx: rawptr,
		worker_scratch: ^rawptr,
		scratch_alloc: mem.Allocator,
	) -> bool {
		_ = ctx
		tag: ^int
		if worker_scratch != nil {
			if worker_scratch^ == nil {
				p, err := new(int, scratch_alloc)
				if err == nil {
					p^ = 0x1234
					worker_scratch^ = p
				}
			}
			tag = (^int)(worker_scratch^)
		}
		if tag != nil && tag^ != 0x1234 {
			return false
		}
		for i in 0..<n_samples {
			u := in_vals[i]
			if abs(u - 0.5) < 0.01 {
				return false // Simulate single-sample trap to test row fallback
			}
			out_vals[i * 3 + 0] = clamp(u, 0.0, 1.0)
			out_vals[i * 3 + 1] = clamp(1.0 - u, 0.0, 1.0)
			out_vals[i * 3 + 2] = 0.25
		}
		return true
	}

	scalar_eval :: proc(in_vals, out_vals: []f64, ctx: rawptr) -> bool {
		_ = ctx
		u := in_vals[0]
		if abs(u - 0.5) < 0.01 {
			return false // Pixel traps -> paints /Background on this pixel only
		}
		out_vals[0] = clamp(u, 0.0, 1.0)
		out_vals[1] = clamp(1.0 - u, 0.0, 1.0)
		out_vals[2] = 0.25
		return true
	}

	sh_axial := raster.Shading_Desc{
		shading_type   = .Axial,
		color_space    = &gfx.DEVICE_RGB_CS,
		fn             = scalar_eval,
		batch_fn       = batch_eval,
		coords         = {16, 0, 112, 0, 0, 0},
		domain_1d      = {0, 1},
		extend         = {false, true},
		has_bbox       = true,
		bbox           = gfx.Rect_F64{8, 8, 120, 120},
		has_background = true,
		background     = gfx.color_value_rgb(0.9, 0.1, 0.8),
	}

	fn2_batch :: proc(
		in_vals: []f64,
		out_vals: []f64,
		n_samples: int,
		ctx: rawptr,
		worker_scratch: ^rawptr,
		scratch_alloc: mem.Allocator,
	) -> bool {
		_ = ctx
		_ = worker_scratch
		_ = scratch_alloc
		for i in 0..<n_samples {
			x := in_vals[i * 2 + 0]
			y := in_vals[i * 2 + 1]
			out_vals[i * 3 + 0] = clamp(x, 0.0, 1.0)
			out_vals[i * 3 + 1] = clamp(y, 0.0, 1.0)
			out_vals[i * 3 + 2] = 0.5
		}
		return true
	}

	sh_fn := raster.Shading_Desc{
		shading_type = .Function,
		color_space  = &gfx.DEVICE_RGB_CS,
		batch_fn     = fn2_batch,
		domain_2d    = {0, 1, 0, 1},
		sh_matrix    = gfx.Matrix_2D{64, 0, 0, 64, 32, 32},
		has_bbox     = true,
		bbox         = gfx.Rect_F64{32, 32, 96, 96},
	}

	cmds := []raster.Render_Cmd{
		{kind = .Fill_Shading, shading = &sh_axial, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 1}, blend_mode = .Normal},
		{kind = .Fill_Shading, shading = &sh_fn, ctm = gfx.MATRIX_IDENTITY, color = {0, 0, 0, 0.5}, blend_mode = .Normal},
	}

	fb1, fb8: raster.Framebuffer
	testing.expect_value(t, raster.framebuffer_alloc(&fb1, W, H), raster.Render_Error.None)
	testing.expect_value(t, raster.framebuffer_alloc(&fb8, W, H), raster.Render_Error.None)
	defer raster.framebuffer_destroy(&fb1)
	defer raster.framebuffer_destroy(&fb8)

	_, err1 := raster.render_bands_parallel(&fb1, cmds, raster.Band_Config{band_height = 8, thread_count = 1, clear_color = {1, 1, 1, 1}})
	_, err8 := raster.render_bands_parallel(&fb8, cmds, raster.Band_Config{band_height = 8, thread_count = 8, clear_color = {1, 1, 1, 1}})
	testing.expect_value(t, err1, raster.Render_Error.None)
	testing.expect_value(t, err8, raster.Render_Error.None)
	testing.expect(t, slice.equal(fb1.pixels, fb8.pixels))

	// Outside /BBox (2, 2) stays white clear color; left of coords extend[0]=false (10, 16) uses /Background (230, 26, 204)
	p_bbox := (2 * W + 2) * 4
	p_bg := (16 * W + 10) * 4
	testing.expect_value(t, fb8.pixels[p_bbox + 0], u8(255))
	testing.expect_value(t, fb8.pixels[p_bg + 0], u8(230))
	testing.expect_value(t, fb8.pixels[p_bg + 1], u8(26))
	testing.expect_value(t, fb8.pixels[p_bg + 2], u8(204))
}
