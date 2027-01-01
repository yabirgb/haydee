package haydee_raster

import "base:intrinsics"
import "core:math"
import "core:mem"
import gfx "../gfx"

Shading_Type :: enum u8 {
	Function          = 1,
	Axial             = 2,
	Radial            = 3,
	Free_Form_Gouraud = 4,
	Lattice_Gouraud   = 5,
	Coons_Patch       = 6,
	Tensor_Patch      = 7,
}

// Shading_Fn evaluates a PDF Function (Types 0, 2, 3, 4) over input slice into output slice.
Shading_Fn :: #type proc(in_vals: []f64, out_vals: []f64, ctx: rawptr) -> bool

// Batch_Shading_Fn evaluates `n_samples` PDF Function invocations packed row-wise in `in_vals`
// into `out_vals`, using a worker-local `worker_scratch` pointer allocated from `scratch_alloc`.
Batch_Shading_Fn :: #type proc(
	in_vals: []f64,
	out_vals: []f64,
	n_samples: int,
	ctx: rawptr,
	worker_scratch: ^rawptr,
	scratch_alloc: mem.Allocator,
) -> bool

// Grid_Shading_Fn evaluates a rectangular block [x0..x1) x [y0..y1) of a Type 1 (Function)
// shading directly in one call, storing packed [n_cs]f64 outputs and hit mask.
Grid_Shading_Fn :: #type proc(
	x0, y0, x1, y1: int,
	band_y0_i: int,
	inv_dev_to_sh: gfx.Matrix_2D,
	domain_2d: [4]f64,
	n_cs: int,
	out_vals: []f64,
	out_hit: []bool,
	ctx: rawptr,
	scratch_alloc: mem.Allocator,
) -> bool

Shading_Desc :: struct {
	shading_type:     Shading_Type,
	color_space:      ^gfx.Color_Space,
	fn:               Shading_Fn,
	fn_ctx:           rawptr,
	batch_fn:         Batch_Shading_Fn,
	grid_fn:          Grid_Shading_Fn,

	has_bbox:         bool,
	bbox:             gfx.Rect_F64,
	has_background:   bool,
	background:       gfx.Color_Value,
	anti_alias:       bool,

	// Type 1 (Function-based)
	domain_2d:        [4]f64, // [xmin, xmax, ymin, ymax]
	sh_matrix:        gfx.Matrix_2D,

	// Type 2 (Axial) and Type 3 (Radial)
	coords:           [6]f64, // [x0, y0, x1, y1] or [x0, y0, r0, x1, y1, r1]
	domain_1d:        [2]f64, // [t0, t1]
	extend:           [2]bool,

	// Types 4, 5, 6, 7 (Meshes)
	bits_per_flag:    u8,
	bits_per_coord:   u8,
	bits_per_comp:    u8,
	vertices_per_row: u64,
	decode:           []f64,
	stream_data:      []u8,

	// Direct raster image fast-path (bypasses per-pixel fn callbacks and isolated SMask groups)
	img_w:            int,
	img_h:            int,
	img_rgba_f64:     []gfx.RGBA_F64,
	img_rgba_u8:      []u8, // straight RGBA8 (4 bytes/pixel)
	img_has_alpha:    bool,
	img_interpolate:  bool,
}

Shading_Error :: enum u8 {
	None,
	Invalid_Shading,
	Truncated_Stream,
	Overflow_Mesh,
}

Mesh_Triangle :: struct {
	p: [3]gfx.Vec2, // in shading space
	c: [3][gfx.MAX_COLOR_COMPONENTS]f64,
}

@(private)
Mesh_Bit_Reader :: struct {
	data:     []u8,
	byte_pos: int,
	bit_pos:  u8, // 0..7 bits already consumed from current byte (MSB-first)
}

@(private)
bit_reader_read :: proc "contextless" (r: ^Mesh_Bit_Reader, n_bits: u8) -> (val: u64, ok: bool) {
	if n_bits == 0 || n_bits > 32 {
		return 0, false
	}
	rem := int(n_bits)
	acc: u64 = 0
	for rem > 0 {
		if r.byte_pos >= len(r.data) {
			return 0, false
		}
		avail := int(8 - r.bit_pos)
		take := min(rem, avail)
		shift := avail - take
		mask := u8((1 << uint(take)) - 1)
		bits := (r.data[r.byte_pos] >> uint(shift)) & mask
		acc = (acc << uint(take)) | u64(bits)
		rem -= take
		r.bit_pos += u8(take)
		if r.bit_pos >= 8 {
			r.bit_pos = 0
			r.byte_pos += 1
		}
	}
	return acc, true
}

@(private)
bit_reader_align_byte :: proc "contextless" (r: ^Mesh_Bit_Reader) {
	if r.bit_pos > 0 {
		r.bit_pos = 0
		r.byte_pos += 1
	}
}

@(private)
decode_bits_range :: #force_inline proc "contextless" (raw: u64, bits: u8, lo, hi: f64) -> f64 {
	denom := f64((u64(1) << uint(bits)) - 1)
	if denom <= 0.0 {
		return lo
	}
	return lo + (f64(raw) / denom) * (hi - lo)
}

@(private)
valid_coord_bits :: proc "contextless" (b: u8) -> bool {
	switch b {
	case 1, 2, 4, 8, 12, 16, 24, 32:
		return true
	}
	return false
}

@(private)
valid_comp_bits :: proc "contextless" (b: u8) -> bool {
	switch b {
	case 1, 2, 4, 8, 12, 16:
		return true
	}
	return false
}

@(private)
valid_flag_bits :: proc "contextless" (b: u8) -> bool {
	switch b {
	case 2, 4, 8:
		return true
	}
	return false
}

@(private)
Mesh_Vertex :: struct {
	flag: u8,
	pt:   gfx.Vec2,
	c:    [gfx.MAX_COLOR_COMPONENTS]f64,
}

@(private)
read_mesh_vertex :: proc "contextless" (
	r: ^Mesh_Bit_Reader,
	has_flag: bool,
	b_flag, b_coord, b_comp: u8,
	n_comps: int,
	decode: []f64,
) -> (v: Mesh_Vertex, ok: bool) {
	if has_flag {
		f_raw := bit_reader_read(r, b_flag) or_return
		v.flag = u8(f_raw) & 3
	}
	x_raw := bit_reader_read(r, b_coord) or_return
	y_raw := bit_reader_read(r, b_coord) or_return
	v.pt.x = decode_bits_range(x_raw, b_coord, decode[0], decode[1])
	v.pt.y = decode_bits_range(y_raw, b_coord, decode[2], decode[3])
	for i in 0..<n_comps {
		c_raw := bit_reader_read(r, b_comp) or_return
		v.c[i] = decode_bits_range(c_raw, b_comp, decode[4 + i * 2], decode[5 + i * 2])
	}
	bit_reader_align_byte(r)
	return v, true
}

@(private)
eval_shading_components :: proc(
	desc: ^Shading_Desc,
	comps: []f64,
	n_stream_comps: int,
	alpha: f64,
	batch_scratch: ^rawptr = nil,
	scratch_alloc := context.temp_allocator,
) -> gfx.RGBA_F64 {
	if desc.batch_fn != nil {
		out_buf: [gfx.MAX_COLOR_COMPONENTS]f64
		n_cs := gfx.color_space_num_components(desc.color_space)
		if desc.batch_fn(comps[:n_stream_comps], out_buf[:n_cs], 1, desc.fn_ctx, batch_scratch, scratch_alloc) {
			cv := gfx.color_value_slice(out_buf[:n_cs])
			return gfx.color_to_srgb_rgba(desc.color_space, cv, alpha)
		}
		if desc.fn == nil {
			return gfx.RGBA_F64{0, 0, 0, 0}
		}
	}
	if desc.fn != nil {
		out_buf: [gfx.MAX_COLOR_COMPONENTS]f64
		n_cs := gfx.color_space_num_components(desc.color_space)
		if !desc.fn(comps[:n_stream_comps], out_buf[:n_cs], desc.fn_ctx) {
			return gfx.RGBA_F64{0, 0, 0, 0}
		}
		cv := gfx.color_value_slice(out_buf[:n_cs])
		return gfx.color_to_srgb_rgba(desc.color_space, cv, alpha)
	}
	cv := gfx.color_value_slice(comps[:n_stream_comps])
	return gfx.color_to_srgb_rgba(desc.color_space, cv, alpha)
}

@(private)
bernstein_cubic :: #force_inline proc "contextless" (t: f64) -> [4]f64 {
	u := 1.0 - t
	u2 := u * u
	t2 := t * t
	return [4]f64{
		u2 * u,
		3.0 * u2 * t,
		3.0 * u * t2,
		t2 * t,
	}
}

@(private)
eval_tensor_patch_pt :: proc "contextless" (pts: [4][4]gfx.Vec2, u, v: f64) -> gfx.Vec2 {
	bu := bernstein_cubic(u)
	bv := bernstein_cubic(v)
	out := gfx.Vec2{0, 0}
	for i in 0..<4 {
		row := gfx.Vec2{0, 0}
		for j in 0..<4 {
			row.x += bv[j] * pts[i][j].x
			row.y += bv[j] * pts[i][j].y
		}
		out.x += bu[i] * row.x
		out.y += bu[i] * row.y
	}
	return out
}

@(private)
LATTICE_BLOCK :: 32

@(private)
Lattice_Row_Index :: struct {
	block_y:        [][2]f64,
	blocks:         int,
	cols:           int,
	num_rows:       int,
	bytes_per_vert: int,
	n_stream_comps: int,
	row_min_y:      []f32,
	row_max_y:      []f32,
	row_min_x:      []f32,
	row_max_x:      []f32,
	avg_dx_px:      f64,
	avg_dy_px:      f64,
	allocator:      mem.Allocator,
}

@(private)
destroy_lattice_row_index :: proc(idx: ^Lattice_Row_Index) {
	if idx == nil {
		return
	}
	delete(idx.block_y, idx.allocator)
	delete(idx.row_min_y, idx.allocator)
	delete(idx.row_max_y, idx.allocator)
	delete(idx.row_min_x, idx.allocator)
	delete(idx.row_max_x, idx.allocator)
	idx^ = {}
}

@(private)
Mesh_Stream_Sink :: struct {
	tris:           ^[dynamic]Mesh_Triangle, // non-nil -> decode_shading_mesh_triangles AoS mode
	desc:           ^Shading_Desc,
	sh_to_dev:      gfx.Matrix_2D,
	band_y0:        f64,
	r_win:          Surf_Window,
	rw:             int,
	n_stream_comps: int,
	alpha:          f64,
	out_rgb:        []gfx.RGBA_F32,
	out_hit:        []bool,
	batch_scratch:  ^rawptr,
	scratch_alloc:  mem.Allocator,
	emitted_any:    bool,
}

@(private)
rasterize_mesh_tri_dev_into_win :: proc(
	dp0_in, dp1_in, dp2_in: gfx.Vec2,
	c0_in, c1_in, c2_in: []f64,
	desc: ^Shading_Desc,
	n_stream_comps: int,
	alpha: f64,
	r_win: Surf_Window,
	rw: int,
	out_rgb: []gfx.RGBA_F32,
	out_hit: []bool,
	batch_scratch: ^rawptr,
	scratch_alloc: mem.Allocator,
	skip_hit := false,
	remaining: ^int = nil,
) {
	dp0, dp1, dp2 := dp0_in, dp1_in, dp2_in
	c0, c1, c2 := c0_in, c1_in, c2_in

	area := edge_fn(dp0, dp1, dp2)
	if abs(area) <= 1e-12 {
		return
	}
	if area < 0.0 {
		dp1, dp2 = dp2, dp1
		c1, c2 = c2, c1
		area = -area
	}
	inv_area := 1.0 / area

	min_x := max(int(math.floor(min(dp0.x, min(dp1.x, dp2.x)))), r_win.x0)
	max_x := min(int(math.ceil(max(dp0.x, max(dp1.x, dp2.x)))), r_win.x1)
	min_y := max(int(math.floor(min(dp0.y, min(dp1.y, dp2.y)))), r_win.y0)
	max_y := min(int(math.ceil(max(dp0.y, max(dp1.y, dp2.y)))), r_win.y1)
	if min_x >= max_x || min_y >= max_y {
		return
	}

	tl0 := is_top_left_edge(dp1, dp2)
	tl1 := is_top_left_edge(dp2, dp0)
	tl2 := is_top_left_edge(dp0, dp1)

	dw0_dx := dp1.y - dp2.y
	dw1_dx := dp2.y - dp0.y
	dw2_dx := dp0.y - dp1.y
	dw0_dy := dp2.x - dp1.x
	dw1_dy := dp0.x - dp2.x
	dw2_dy := dp1.x - dp0.x

	p_start := gfx.Vec2{f64(min_x) + 0.5, f64(min_y) + 0.5}
	w0_row := edge_fn(dp1, dp2, p_start)
	w1_row := edge_fn(dp2, dp0, p_start)
	w2_row := edge_fn(dp0, dp1, p_start)

	// Fast exact path for direct DeviceRGB / DeviceGray shading without transfer function:
	// interpolate RGB(A) incrementally in registers and skip eval_shading_components + convert_color_depth.
	fast_rgb := desc.fn == nil && desc.batch_fn == nil && desc.color_space != nil &&
	            desc.color_space.kind == .Device_RGB && n_stream_comps >= 3
	fast_gray := !fast_rgb && desc.fn == nil && desc.batch_fn == nil && desc.color_space != nil &&
	             desc.color_space.kind == .Device_Gray && n_stream_comps >= 1
	if fast_rgb {
		a_f32 := f32(gfx.clamp01(alpha))
		c0r, c0g, c0b := c0[0], c0[1], c0[2]
		c1r, c1g, c1b := c1[0], c1[1], c1[2]
		c2r, c2g, c2b := c2[0], c2[1], c2[2]
		inv_a32 := f32(inv_area)
		w0_dx32, w1_dx32, w2_dx32 := f32(dw0_dx), f32(dw1_dx), f32(dw2_dx)
		w0_dy32, w1_dy32, w2_dy32 := f32(dw0_dy), f32(dw1_dy), f32(dw2_dy)
		w0_r32, w1_r32, w2_r32 := f32(w0_row), f32(w1_row), f32(w2_row)
		r_dx := f32((c0r * dw0_dx + c1r * dw1_dx + c2r * dw2_dx) * inv_area)
		g_dx := f32((c0g * dw0_dx + c1g * dw1_dx + c2g * dw2_dx) * inv_area)
		b_dx := f32((c0b * dw0_dx + c1b * dw1_dx + c2b * dw2_dx) * inv_area)
		r_dy := f32((c0r * dw0_dy + c1r * dw1_dy + c2r * dw2_dy) * inv_area)
		g_dy := f32((c0g * dw0_dy + c1g * dw1_dy + c2g * dw2_dy) * inv_area)
		b_dy := f32((c0b * dw0_dy + c1b * dw1_dy + c2b * dw2_dy) * inv_area)
		r_row := f32(c0r * w0_row + c1r * w1_row + c2r * w2_row) * inv_a32
		g_row := f32(c0g * w0_row + c1g * w1_row + c2g * w2_row) * inv_a32
		b_row := f32(c0b * w0_row + c1b * w1_row + c2b * w2_row) * inv_a32
		#no_bounds_check for row in min_y..<max_y {
			w0, w1, w2 := w0_r32, w1_r32, w2_r32
			rv, gv, bv := r_row, g_row, b_row
			row_off := (row - r_win.y0) * rw - r_win.x0
			for px in min_x..<max_x {
				ok0 := (w0 >= 0.0) if tl0 else (w0 > 0.0)
				ok1 := (w1 >= 0.0) if tl1 else (w1 > 0.0)
				ok2 := (w2 >= 0.0) if tl2 else (w2 > 0.0)
				if ok0 && ok1 && ok2 {
					m_idx := row_off + px
					if !skip_hit || !out_hit[m_idx] {
						rc := rv; if rc < 0.0 { rc = 0.0 } else if rc > 1.0 { rc = 1.0 }
						gc := gv; if gc < 0.0 { gc = 0.0 } else if gc > 1.0 { gc = 1.0 }
						bc := bv; if bc < 0.0 { bc = 0.0 } else if bc > 1.0 { bc = 1.0 }
						if !out_hit[m_idx] && remaining != nil {
							remaining^ -= 1
						}
						out_rgb[m_idx] = gfx.RGBA_F32{rc, gc, bc, a_f32}
						out_hit[m_idx] = true
					}
				}
				w0 += w0_dx32; w1 += w1_dx32; w2 += w2_dx32
				rv += r_dx;    gv += g_dx;    bv += b_dx
			}
			w0_r32 += w0_dy32; w1_r32 += w1_dy32; w2_r32 += w2_dy32
			r_row  += r_dy;    g_row  += g_dy;    b_row  += b_dy
		}
		return
	}
	if fast_gray {
		a_f32 := f32(gfx.clamp01(alpha))
		c0g, c1g, c2g := c0[0], c1[0], c2[0]
		g_dx := (c0g * dw0_dx + c1g * dw1_dx + c2g * dw2_dx) * inv_area
		g_dy := (c0g * dw0_dy + c1g * dw1_dy + c2g * dw2_dy) * inv_area
		g_row := (c0g * w0_row + c1g * w1_row + c2g * w2_row) * inv_area
		#no_bounds_check for row in min_y..<max_y {
			w0, w1, w2 := w0_row, w1_row, w2_row
			gv := g_row
			row_off := (row - r_win.y0) * rw - r_win.x0
			for px in min_x..<max_x {
				ok0 := (w0 >= 0.0) if tl0 else (w0 > 0.0)
				ok1 := (w1 >= 0.0) if tl1 else (w1 > 0.0)
				ok2 := (w2 >= 0.0) if tl2 else (w2 > 0.0)
				if ok0 && ok1 && ok2 {
					m_idx := row_off + px
					if !skip_hit || !out_hit[m_idx] {
						gc := f32(gfx.clamp01(gv))
						if !out_hit[m_idx] && remaining != nil {
							remaining^ -= 1
						}
						out_rgb[m_idx] = gfx.RGBA_F32{gc, gc, gc, a_f32}
						out_hit[m_idx] = true
					}
				}
				w0 += dw0_dx; w1 += dw1_dx; w2 += dw2_dx
				gv += g_dx
			}
			w0_row += dw0_dy; w1_row += dw1_dy; w2_row += dw2_dy
			g_row  += g_dy
		}
		return
	}

	for row in min_y..<max_y {
		w0 := w0_row
		w1 := w1_row
		w2 := w2_row
		row_off := (row - r_win.y0) * rw - r_win.x0
		for px in min_x..<max_x {
			ok0 := (w0 >= 0.0) if tl0 else (w0 > 0.0)
			ok1 := (w1 >= 0.0) if tl1 else (w1 > 0.0)
			ok2 := (w2 >= 0.0) if tl2 else (w2 > 0.0)
			if ok0 && ok1 && ok2 {
				m_idx := row_off + px
				if !skip_hit || !out_hit[m_idx] {
					l0 := w0 * inv_area
					l1 := w1 * inv_area
					l2 := w2 * inv_area
					interp: [gfx.MAX_COLOR_COMPONENTS]f64
					for k in 0..<n_stream_comps {
						interp[k] = l0 * c0[k] + l1 * c1[k] + l2 * c2[k]
					}
					c_out := eval_shading_components(desc, interp[:], n_stream_comps, alpha, batch_scratch, scratch_alloc)
					if !out_hit[m_idx] && remaining != nil {
						remaining^ -= 1
					}
					out_rgb[m_idx] = gfx.RGBA_F32{f32(c_out.r), f32(c_out.g), f32(c_out.b), f32(c_out.a)}
					out_hit[m_idx] = true
				}
			}
			w0 += dw0_dx
			w1 += dw1_dx
			w2 += dw2_dx
		}
		w0_row += dw0_dy
		w1_row += dw1_dy
		w2_row += dw2_dy
	}
}

@(private)
emit_mesh_tri :: #force_inline proc(
	sink: ^Mesh_Stream_Sink,
	p0, p1, p2: gfx.Vec2,
	c0, c1, c2: [gfx.MAX_COLOR_COMPONENTS]f64,
) {
	sink.emitted_any = true
	if sink.tris != nil {
		append(sink.tris, Mesh_Triangle{p = {p0, p1, p2}, c = {c0, c1, c2}})
		return
	}
	dp0 := gfx.matrix_transform_point(sink.sh_to_dev, p0)
	dp1 := gfx.matrix_transform_point(sink.sh_to_dev, p1)
	dp2 := gfx.matrix_transform_point(sink.sh_to_dev, p2)
	dp0.y -= sink.band_y0
	dp1.y -= sink.band_y0
	dp2.y -= sink.band_y0
	c0v := c0
	c1v := c1
	c2v := c2
	rasterize_mesh_tri_dev_into_win(
		dp0, dp1, dp2,
		c0v[:sink.n_stream_comps], c1v[:sink.n_stream_comps], c2v[:sink.n_stream_comps],
		sink.desc,
		sink.n_stream_comps,
		sink.alpha,
		sink.r_win,
		sink.rw,
		sink.out_rgb,
		sink.out_hit,
		sink.batch_scratch,
		sink.scratch_alloc,
	)
}

@(private)
tessellate_tensor_patch :: proc(
	pts: [4][4]gfx.Vec2,
	corners_c: [4][gfx.MAX_COLOR_COMPONENTS]f64,
	n_comps: int,
	sh_to_dev: gfx.Matrix_2D,
	sink: ^Mesh_Stream_Sink,
) {
	// Estimate device-space curvature error & control-net bbox (skip off-window patches cleanly)
	max_err := 0.0
	bb_x0, bb_y0 := math.INF_F64, math.INF_F64
	bb_x1, bb_y1 := -math.INF_F64, -math.INF_F64
	for i in 0..<4 {
		p0 := gfx.matrix_transform_point(sh_to_dev, pts[i][0])
		p1 := gfx.matrix_transform_point(sh_to_dev, pts[i][1])
		p2 := gfx.matrix_transform_point(sh_to_dev, pts[i][2])
		p3 := gfx.matrix_transform_point(sh_to_dev, pts[i][3])
		max_err = max(max_err, point_to_segment_dist(p1, p0, p3), point_to_segment_dist(p2, p0, p3))
		bb_x0 = min(bb_x0, p0.x, p1.x, p2.x, p3.x)
		bb_y0 = min(bb_y0, p0.y, p1.y, p2.y, p3.y)
		bb_x1 = max(bb_x1, p0.x, p1.x, p2.x, p3.x)
		bb_y1 = max(bb_y1, p0.y, p1.y, p2.y, p3.y)
	}
	if sink.tris == nil {
		b0 := bb_y0 - sink.band_y0
		b1 := bb_y1 - sink.band_y0
		if bb_x1 < f64(sink.r_win.x0) || bb_x0 > f64(sink.r_win.x1) || b1 < f64(sink.r_win.y0) || b0 > f64(sink.r_win.y1) {
			return
		}
	}
	for j in 0..<4 {
		p0 := gfx.matrix_transform_point(sh_to_dev, pts[0][j])
		p1 := gfx.matrix_transform_point(sh_to_dev, pts[1][j])
		p2 := gfx.matrix_transform_point(sh_to_dev, pts[2][j])
		p3 := gfx.matrix_transform_point(sh_to_dev, pts[3][j])
		max_err = max(max_err, point_to_segment_dist(p1, p0, p3), point_to_segment_dist(p2, p0, p3))
	}

	steps := 1
	if max_err > 0.25 {
		steps = clamp(int(math.ceil(math.sqrt(max_err / 0.25))), 2, 24)
	}

	cols := steps + 1
	grid_pts := make([]gfx.Vec2, cols * cols, context.temp_allocator)
	grid_cols := make([][gfx.MAX_COLOR_COMPONENTS]f64, cols * cols, context.temp_allocator)
	defer delete(grid_pts, context.temp_allocator)
	defer delete(grid_cols, context.temp_allocator)

	// Corner order: corners_c[0]=(0,0), [1]=(0,1), [2]=(1,1), [3]=(1,0)
	for iu in 0..=steps {
		u := f64(iu) / f64(steps)
		for iv in 0..=steps {
			v := f64(iv) / f64(steps)
			idx := iu * cols + iv
			grid_pts[idx] = eval_tensor_patch_pt(pts, u, v)

			w00 := (1.0 - u) * (1.0 - v)
			w01 := (1.0 - u) * v
			w11 := u * v
			w10 := u * (1.0 - v)
			for k in 0..<n_comps {
				grid_cols[idx][k] = w00 * corners_c[0][k] + w01 * corners_c[1][k] +
				                    w11 * corners_c[2][k] + w10 * corners_c[3][k]
			}
		}
	}

	for iu in 0..<steps {
		for iv in 0..<steps {
			i00 := iu * cols + iv
			i01 := iu * cols + (iv + 1)
			i10 := (iu + 1) * cols + iv
			i11 := (iu + 1) * cols + (iv + 1)

			emit_mesh_tri(sink, grid_pts[i00], grid_pts[i01], grid_pts[i11], grid_cols[i00], grid_cols[i01], grid_cols[i11])
			emit_mesh_tri(sink, grid_pts[i00], grid_pts[i11], grid_pts[i10], grid_cols[i00], grid_cols[i11], grid_cols[i10])
		}
	}
}

@(private)
build_lattice_row_index :: proc(
	desc: ^Shading_Desc,
	sh_to_dev: gfx.Matrix_2D,
	alloc: mem.Allocator,
) -> (idx: Lattice_Row_Index, err: Shading_Error) {
	if desc == nil || desc.shading_type != .Lattice_Gouraud {
		return {}, .Invalid_Shading
	}
	n_stream_comps := 1 if (desc.fn != nil || desc.batch_fn != nil || desc.grid_fn != nil) else gfx.color_space_num_components(desc.color_space)
	if n_stream_comps <= 0 || n_stream_comps > gfx.MAX_COLOR_COMPONENTS {
		return {}, .Invalid_Shading
	}
	if !valid_coord_bits(desc.bits_per_coord) || !valid_comp_bits(desc.bits_per_comp) || desc.vertices_per_row < 2 {
		return {}, .Invalid_Shading
	}
	if len(desc.decode) < 4 + 2 * n_stream_comps {
		return {}, .Invalid_Shading
	}
	bits_per_vert := u64(desc.bits_per_coord) * 2 + u64(desc.bits_per_comp) * u64(n_stream_comps)
	bytes_per_vert := int((bits_per_vert + 7) / 8)
	if bytes_per_vert <= 0 {
		return {}, .Invalid_Shading
	}
	max_verts := u64(len(desc.stream_data)) / u64(bytes_per_vert)
	if desc.vertices_per_row > max_verts || (max_verts / 2) < desc.vertices_per_row {
		return {}, .Truncated_Stream
	}
	cols := int(desc.vertices_per_row)
	num_rows := int(max_verts / desc.vertices_per_row)
	if num_rows < 2 {
		return {}, .Truncated_Stream
	}

	row_min_y := make([]f32, num_rows, alloc)
	row_max_y := make([]f32, num_rows, alloc)
	row_min_x := make([]f32, num_rows, alloc)
	row_max_x := make([]f32, num_rows, alloc)

	x0_d, x_span_d := desc.decode[0], (desc.decode[1] - desc.decode[0])
	y0_d, y_span_d := desc.decode[2], (desc.decode[3] - desc.decode[2])
	fast_16 := desc.bits_per_coord == 16
	inv_16 := 1.0 / 65535.0
	row_bytes := cols * bytes_per_vert
	// Share vertical bounds for short strips of cells across all bands.
	// Store the linear term so each band adds exactly its own translation.
	blocks := (cols-1 + LATTICE_BLOCK-1) / LATTICE_BLOCK
	block_y: [][2]f64
	if fast_16 && desc.bits_per_comp == 8 && cols >= 128 && blocks*num_rows <= 1024*1024 {
		block_y = make([][2]f64, blocks*num_rows, alloc)
	}

	dx_sum, dy_sum := 0.0, 0.0
	dx_cnt, dy_cnt := 0, 0
	row_sample_step := max(num_rows / 16, 1)
	prev_row_p0 := gfx.Vec2{}
	have_prev_row := false

	for r in 0..<num_rows {
		rmnx, rmny := math.INF_F64, math.INF_F64
		rmxx, rmxy := -math.INF_F64, -math.INF_F64
		row_base := r * row_bytes
		sample_dx := (r % row_sample_step) == 0
		prev_pt := gfx.Vec2{}

		if fast_16 {
			data := desc.stream_data
			// Pre-compose decode range + sh_to_dev affine matrix once per lattice
			sx_k := x_span_d * inv_16
			sy_k := y_span_d * inv_16
			ax := sh_to_dev.a * sx_k
			cx := sh_to_dev.c * sy_k
			ex := sh_to_dev.a * x0_d + sh_to_dev.c * y0_d + sh_to_dev.e
			by := sh_to_dev.b * sx_k
			dy := sh_to_dev.d * sy_k
			fy := sh_to_dev.b * x0_d + sh_to_dev.d * y0_d + sh_to_dev.f
			#no_bounds_check for c in 0..<cols {
				off := row_base + c * bytes_per_vert
				xu := f64((u16(data[off]) << 8) | u16(data[off + 1]))
				yu := f64((u16(data[off + 2]) << 8) | u16(data[off + 3]))
				dx := ax * xu + cx * yu + ex
				linear_y := by * xu + dy * yu
				dy_v := linear_y + fy
				if block_y != nil {
					// The shared vertex at a block boundary belongs to both.
					if c > 0 {
						b := &block_y[r*blocks + (c-1)/LATTICE_BLOCK]
						b[0], b[1] = min(b[0], linear_y), max(b[1], linear_y)
					}
					if c % LATTICE_BLOCK == 0 && c < cols-1 {
						block_y[r*blocks + c/LATTICE_BLOCK] = {linear_y, linear_y}
					}
				}
				if dx < rmnx { rmnx = dx }
				if dx > rmxx { rmxx = dx }
				if dy_v < rmny { rmny = dy_v }
				if dy_v > rmxy { rmxy = dy_v }
				if sample_dx && c > 0 {
					dx_sum += math.hypot(dx - prev_pt.x, dy_v - prev_pt.y)
					dx_cnt += 1
				}
				if c == 0 && (r % row_sample_step == 0 || (have_prev_row && r == row_sample_step)) {
					cur_p0 := gfx.Vec2{dx, dy_v}
					if have_prev_row {
						dy_sum += math.hypot(cur_p0.x - prev_row_p0.x, cur_p0.y - prev_row_p0.y) / f64(row_sample_step)
						dy_cnt += 1
					}
					prev_row_p0 = cur_p0
					have_prev_row = true
				}
				prev_pt = {dx, dy_v}
			}
		} else {
			for c in 0..<cols {
				off := row_base + c * bytes_per_vert
				reader := Mesh_Bit_Reader{data = desc.stream_data[off : off + bytes_per_vert]}
				xr, ok1 := bit_reader_read(&reader, desc.bits_per_coord)
				yr, ok2 := bit_reader_read(&reader, desc.bits_per_coord)
				if !ok1 || !ok2 {
					break
				}
				sx := decode_bits_range(xr, desc.bits_per_coord, desc.decode[0], desc.decode[1])
				sy := decode_bits_range(yr, desc.bits_per_coord, desc.decode[2], desc.decode[3])
				dx := sh_to_dev.a * sx + sh_to_dev.c * sy + sh_to_dev.e
				dy := sh_to_dev.b * sx + sh_to_dev.d * sy + sh_to_dev.f
				if dx < rmnx { rmnx = dx }
				if dx > rmxx { rmxx = dx }
				if dy < rmny { rmny = dy }
				if dy > rmxy { rmxy = dy }
				if sample_dx && c > 0 {
					dx_sum += math.hypot(dx - prev_pt.x, dy - prev_pt.y)
					dx_cnt += 1
				}
				if c == 0 && (r % row_sample_step == 0 || (have_prev_row && r == row_sample_step)) {
					cur_p0 := gfx.Vec2{dx, dy}
					if have_prev_row {
						dy_sum += math.hypot(cur_p0.x - prev_row_p0.x, cur_p0.y - prev_row_p0.y) / f64(row_sample_step)
						dy_cnt += 1
					}
					prev_row_p0 = cur_p0
					have_prev_row = true
				}
				prev_pt = {dx, dy}
			}
		}

		row_min_x[r] = f32(rmnx)
		row_max_x[r] = f32(rmxx)
		row_min_y[r] = f32(rmny)
		row_max_y[r] = f32(rmxy)
	}

	avg_dx := (dx_sum / f64(dx_cnt)) if dx_cnt > 0 else 1.0
	avg_dy := (dy_sum / f64(dy_cnt)) if dy_cnt > 0 else 1.0
	return Lattice_Row_Index{
		blocks = blocks, block_y = block_y,
		cols           = cols,
		num_rows       = num_rows,
		bytes_per_vert = bytes_per_vert,
		n_stream_comps = n_stream_comps,
		row_min_y      = row_min_y,
		row_max_y      = row_max_y,
		row_min_x      = row_min_x,
		row_max_x      = row_max_x,
		avg_dx_px      = avg_dx,
		avg_dy_px      = avg_dy,
		allocator      = alloc,
	}, .None
}

@(private)
decode_lattice_row_sampled :: proc(
	desc: ^Shading_Desc,
	idx: ^Lattice_Row_Index,
	r: int,
	col_stride: int,
	s_cols, first, end: int,
	sh_to_dev: gfx.Matrix_2D,
	band_y0: f64,
	out_pts: []gfx.Vec2,
	out_c: []f64,
) {
	nc := idx.n_stream_comps
	bpv := idx.bytes_per_vert
	row_base := r * idx.cols * bpv
	fast_16_8 := desc.bits_per_coord == 16 && desc.bits_per_comp == 8
	x0_d, x_step_d := desc.decode[0], (desc.decode[1] - desc.decode[0]) * (1.0 / 65535.0)
	y0_d, y_step_d := desc.decode[2], (desc.decode[3] - desc.decode[2]) * (1.0 / 65535.0)

	if fast_16_8 {
		// Pre-compose decode range + sh_to_dev affine matrix once per row.
		ax := sh_to_dev.a * x_step_d
		cx := sh_to_dev.c * y_step_d
		ex := sh_to_dev.a * x0_d + sh_to_dev.c * y0_d + sh_to_dev.e
		by := sh_to_dev.b * x_step_d
		dy := sh_to_dev.d * y_step_d
		fy := sh_to_dev.b * x0_d + sh_to_dev.d * y0_d + (sh_to_dev.f - band_y0)
		c0_d: [gfx.MAX_COLOR_COMPONENTS]f64 = ---
		c_step: [gfx.MAX_COLOR_COMPONENTS]f64 = ---
		for k in 0..<nc {
			c0_d[k] = desc.decode[4 + k * 2]
			c_step[k] = (desc.decode[5 + k * 2] - c0_d[k]) * (1.0 / 255.0)
		}
		data := desc.stream_data
		last_col := idx.cols - 1
		#no_bounds_check for sc in first..<end {
			col := last_col if (sc == s_cols - 1) else (sc * col_stride)
			off := row_base + col * bpv
			xu := f64((u16(data[off]) << 8) | u16(data[off + 1]))
			yu := f64((u16(data[off + 2]) << 8) | u16(data[off + 3]))
			out_pts[sc] = {
				ax * xu + cx * yu + ex,
				by * xu + dy * yu + fy,
			}
			c_base := sc * nc
			for k in 0..<nc {
				out_c[c_base + k] = c0_d[k] + f64(data[off + 4 + k]) * c_step[k]
			}
		}
		return
	}

	for sc in first..<end {
		col := (idx.cols - 1) if (sc == s_cols - 1) else (sc * col_stride)
		off := row_base + col * bpv
		c_dst := out_c[sc * nc : (sc + 1) * nc]
		reader := Mesh_Bit_Reader{data = desc.stream_data[off : off + bpv]}
		v, ok := read_mesh_vertex(&reader, false, 0, desc.bits_per_coord, desc.bits_per_comp, nc, desc.decode)
		if ok {
			dp := gfx.matrix_transform_point(sh_to_dev, v.pt)
			dp.y -= band_y0
			out_pts[sc] = dp
			for k in 0..<nc {
				c_dst[k] = v.c[k]
			}
		}
	}
}

@(private)
rasterize_lattice_gouraud_band :: proc(
	desc: ^Shading_Desc,
	idx: ^Lattice_Row_Index,
	sh_to_dev: gfx.Matrix_2D,
	band_y0: f64,
	r_win: Surf_Window,
	rw: int,
	alpha: f64,
	out_rgb: []gfx.RGBA_F32,
	out_hit: []bool,
	batch_scratch: ^rawptr,
	scratch_alloc: mem.Allocator,
) {
	col_stride := 1
	row_stride := 1
	// Keep sampled mesh pitch ~<= 1.0 px (preserves full visual fidelity on dense 3000x3000 lattices
	// without decoding/rasterizing 4x-9x redundant sub-pixel triangles per pixel).
	if idx.avg_dx_px > 0.0 && idx.avg_dx_px < 0.7 && idx.cols > 4 {
		col_stride = clamp(int(math.round(1.0 / idx.avg_dx_px)), 1, max(idx.cols / 4, 1))
	}
	if idx.avg_dy_px > 0.0 && idx.avg_dy_px < 0.7 && idx.num_rows > 4 {
		row_stride = clamp(int(math.round(1.0 / idx.avg_dy_px)), 1, max(idx.num_rows / 4, 1))
	}

	s_cols := (idx.cols - 1 + col_stride - 1) / col_stride + 1
	if ((s_cols - 1) * col_stride) != (idx.cols - 1) {
		if (s_cols - 2) * col_stride >= idx.cols - 1 {
			s_cols -= 1
		}
	}
	if s_cols < 2 {
		s_cols = 2
	}
	nc := idx.n_stream_comps

	prev_pts := make([]gfx.Vec2, s_cols, scratch_alloc)
	cur_pts  := make([]gfx.Vec2, s_cols, scratch_alloc)
	prev_c   := make([]f64, s_cols * nc, scratch_alloc)
	cur_c    := make([]f64, s_cols * nc, scratch_alloc)
	defer {
		delete(prev_pts, scratch_alloc)
		delete(cur_pts, scratch_alloc)
		delete(prev_c, scratch_alloc)
		delete(cur_c, scratch_alloc)
	}

	dev_x0 := f64(r_win.x0)
	dev_x1 := f64(r_win.x1)
	dev_y0 := band_y0 + f64(r_win.y0)
	dev_y1 := band_y0 + f64(r_win.y1)

	// Wait — reverse painter's order is ONLY safe if out_hit starts all false for this shading!
	// rasterize_shading_band_win zeroes var_mesh_hit immediately before calling us.
	// Reverse painter's order lets us skip already-hit pixels and stop early once band is full.
	remaining := rw * (r_win.y1 - r_win.y0)
	cached_first, cached_end := 0, 0
	shift := sh_to_dev.b*desc.decode[0] + sh_to_dev.d*desc.decode[2] + (sh_to_dev.f-band_y0)
	cached_row := -1
	r1 := idx.num_rows - 1
	for r1 > 0 && remaining > 0 {
		r0 := max(r1 - row_stride, 0)
		p_min_y := f64(idx.row_min_y[r0])
		p_max_y := f64(idx.row_max_y[r0])
		p_min_x := f64(idx.row_min_x[r0])
		p_max_x := f64(idx.row_max_x[r0])
		for rk in (r0 + 1)..=r1 {
			p_min_y = min(p_min_y, f64(idx.row_min_y[rk]))
			p_max_y = max(p_max_y, f64(idx.row_max_y[rk]))
			p_min_x = min(p_min_x, f64(idx.row_min_x[rk]))
			p_max_x = max(p_max_x, f64(idx.row_max_x[rk]))
		}
		if p_max_y < dev_y0 || p_min_y > dev_y1 || p_max_x < dev_x0 || p_min_x > dev_x1 {
			r1 = r0
			continue
		}

		first, end := 0, s_cols
		if idx.block_y != nil && col_stride == 1 {
			first, end = s_cols, 0
			for b in 0..<idx.blocks {
				a := idx.block_y[r0*idx.blocks+b]
				z := idx.block_y[r1*idx.blocks+b]
				if max(a[1], z[1])+shift <= f64(r_win.y0) || min(a[0], z[0])+shift >= f64(r_win.y1) { continue }
				first = min(first, b*LATTICE_BLOCK)
				end = min(s_cols, (b+1)*LATTICE_BLOCK+1)
			}
			if first >= end {
				r1 = r0
				continue
			}
		}
		if cached_row != r1 || first < cached_first || end > cached_end {
			decode_lattice_row_sampled(desc, idx, r1, col_stride, s_cols, first, end, sh_to_dev, band_y0, cur_pts, cur_c)
		}
		decode_lattice_row_sampled(desc, idx, r0, col_stride, s_cols, first, end, sh_to_dev, band_y0, prev_pts, prev_c)
		cached_row, cached_first, cached_end = r0, first, end

		for sc := end - 2; sc >= first; sc -= 1 {
			p00 := prev_pts[sc]
			p01 := prev_pts[sc + 1]
			p10 := cur_pts[sc]
			p11 := cur_pts[sc + 1]
			q_min_x := min(min(p00.x, p01.x), min(p10.x, p11.x))
			q_max_x := max(max(p00.x, p01.x), max(p10.x, p11.x))
			q_min_y := min(min(p00.y, p01.y), min(p10.y, p11.y))
			q_max_y := max(max(p00.y, p01.y), max(p10.y, p11.y))
			if q_max_x <= f64(r_win.x0) || q_min_x >= f64(r_win.x1) ||
			   q_max_y <= f64(r_win.y0) || q_min_y >= f64(r_win.y1) {
				continue
			}

			c00 := prev_c[sc * nc : (sc + 1) * nc]
			c01 := prev_c[(sc + 1) * nc : (sc + 2) * nc]
			c10 := cur_c[sc * nc : (sc + 1) * nc]
			c11 := cur_c[(sc + 1) * nc : (sc + 2) * nc]

			rasterize_mesh_tri_dev_into_win(p01, p11, p10, c01, c11, c10, desc, nc, alpha, r_win, rw, out_rgb, out_hit, batch_scratch, scratch_alloc, true, &remaining)
			rasterize_mesh_tri_dev_into_win(p00, p01, p10, c00, c01, c10, desc, nc, alpha, r_win, rw, out_rgb, out_hit, batch_scratch, scratch_alloc, true, &remaining)
		}

		prev_pts, cur_pts = cur_pts, prev_pts
		prev_c, cur_c = cur_c, prev_c
		r1 = r0
	}
}

@(private)
stream_shading_mesh_to_sink :: proc(
	desc: ^Shading_Desc,
	sh_to_dev: gfx.Matrix_2D,
	sink: ^Mesh_Stream_Sink,
) -> Shading_Error {
	if desc == nil {
		return .Invalid_Shading
	}
	n_stream_comps := 1 if (desc.fn != nil || desc.batch_fn != nil || desc.grid_fn != nil) else gfx.color_space_num_components(desc.color_space)
	if n_stream_comps <= 0 || n_stream_comps > gfx.MAX_COLOR_COMPONENTS {
		return .Invalid_Shading
	}
	if !valid_coord_bits(desc.bits_per_coord) || !valid_comp_bits(desc.bits_per_comp) {
		return .Invalid_Shading
	}
	if len(desc.decode) < 4 + 2 * n_stream_comps {
		return .Invalid_Shading
	}

	reader := Mesh_Bit_Reader{data = desc.stream_data}

	#partial switch desc.shading_type {
	case .Free_Form_Gouraud:
		if !valid_flag_bits(desc.bits_per_flag) {
			return .Invalid_Shading
		}
		v0, v1, v2: Mesh_Vertex
		have := 0
		for reader.byte_pos < len(reader.data) {
			v, ok := read_mesh_vertex(&reader, true, desc.bits_per_flag, desc.bits_per_coord, desc.bits_per_comp, n_stream_comps, desc.decode)
			if !ok {
				break
			}
			if v.flag == 0 {
				v0 = v
				have = 1
				v1, ok = read_mesh_vertex(&reader, true, desc.bits_per_flag, desc.bits_per_coord, desc.bits_per_comp, n_stream_comps, desc.decode)
				if !ok {
					break
				}
				v2, ok = read_mesh_vertex(&reader, true, desc.bits_per_flag, desc.bits_per_coord, desc.bits_per_comp, n_stream_comps, desc.decode)
				if !ok {
					break
				}
				have = 3
				emit_mesh_tri(sink, v0.pt, v1.pt, v2.pt, v0.c, v1.c, v2.c)
			} else if v.flag == 1 && have >= 3 {
				v0, v1, v2 = v1, v2, v
				emit_mesh_tri(sink, v0.pt, v1.pt, v2.pt, v0.c, v1.c, v2.c)
			} else if v.flag == 2 && have >= 3 {
				v0, v1, v2 = v0, v2, v
				emit_mesh_tri(sink, v0.pt, v1.pt, v2.pt, v0.c, v1.c, v2.c)
			} else {
				return .Invalid_Shading
			}
		}

	case .Lattice_Gouraud:
		if desc.vertices_per_row < 2 {
			return .Invalid_Shading
		}
		bits_per_vert := u64(desc.bits_per_coord) * 2 + u64(desc.bits_per_comp) * u64(n_stream_comps)
		bytes_per_vert := (bits_per_vert + 7) / 8
		if bytes_per_vert == 0 {
			return .Invalid_Shading
		}
		max_verts := u64(len(desc.stream_data)) / bytes_per_vert
		// Critical guard against hostile /VerticesPerRow = 2^40 (malla_fila_enorme)
		if desc.vertices_per_row > max_verts || (max_verts / 2) < desc.vertices_per_row {
			return .Truncated_Stream
		}
		cols := int(desc.vertices_per_row)
		num_rows := int(max_verts / desc.vertices_per_row)
		if num_rows < 2 {
			return .Truncated_Stream
		}

		prev_row := make([]Mesh_Vertex, cols, context.temp_allocator)
		cur_row  := make([]Mesh_Vertex, cols, context.temp_allocator)
		defer delete(prev_row, context.temp_allocator)
		defer delete(cur_row, context.temp_allocator)

		for c in 0..<cols {
			v, ok := read_mesh_vertex(&reader, false, 0, desc.bits_per_coord, desc.bits_per_comp, n_stream_comps, desc.decode)
			if !ok {
				return .Truncated_Stream
			}
			prev_row[c] = v
		}

		for _ in 1..<num_rows {
			for c in 0..<cols {
				v, ok := read_mesh_vertex(&reader, false, 0, desc.bits_per_coord, desc.bits_per_comp, n_stream_comps, desc.decode)
				if !ok {
					return .None
				}
				cur_row[c] = v
			}
			for c in 0..<(cols - 1) {
				emit_mesh_tri(sink, prev_row[c].pt, prev_row[c + 1].pt, cur_row[c].pt, prev_row[c].c, prev_row[c + 1].c, cur_row[c].c)
				emit_mesh_tri(sink, prev_row[c + 1].pt, cur_row[c + 1].pt, cur_row[c].pt, prev_row[c + 1].c, cur_row[c + 1].c, cur_row[c].c)
			}
			copy(prev_row, cur_row)
		}

	case .Coons_Patch, .Tensor_Patch:
		if !valid_flag_bits(desc.bits_per_flag) {
			return .Invalid_Shading
		}
		is_tensor := desc.shading_type == .Tensor_Patch
		prev_pts: [4][4]gfx.Vec2
		prev_cols: [4][gfx.MAX_COLOR_COMPONENTS]f64
		has_prev := false

		read_pt :: proc "contextless" (r: ^Mesh_Bit_Reader, b_coord: u8, decode: []f64) -> (p: gfx.Vec2, ok: bool) {
			xr := bit_reader_read(r, b_coord) or_return
			yr := bit_reader_read(r, b_coord) or_return
			return gfx.Vec2{
				decode_bits_range(xr, b_coord, decode[0], decode[1]),
				decode_bits_range(yr, b_coord, decode[2], decode[3]),
			}, true
		}

		read_col :: proc "contextless" (r: ^Mesh_Bit_Reader, b_comp: u8, n_comps: int, decode: []f64) -> (c: [gfx.MAX_COLOR_COMPONENTS]f64, ok: bool) {
			for i in 0..<n_comps {
				cr := bit_reader_read(r, b_comp) or_return
				c[i] = decode_bits_range(cr, b_comp, decode[4 + i * 2], decode[5 + i * 2])
			}
			return c, true
		}

		for reader.byte_pos < len(reader.data) {
			f_raw, ok_f := bit_reader_read(&reader, desc.bits_per_flag)
			if !ok_f {
				break
			}
			flag := u8(f_raw) & 3
			if flag != 0 && !has_prev {
				return .Invalid_Shading
			}

			pts: [4][4]gfx.Vec2
			cols: [4][gfx.MAX_COLOR_COMPONENTS]f64

			if flag == 0 {
				order := [12][2]int{
					{0, 0}, {0, 1}, {0, 2}, {0, 3},
					{1, 3}, {2, 3}, {3, 3}, {3, 2},
					{3, 1}, {3, 0}, {2, 0}, {1, 0},
				}
				ok_pts := true
				for idx in 0..<12 {
					pt, ok_p := read_pt(&reader, desc.bits_per_coord, desc.decode)
					if !ok_p {
						ok_pts = false
						break
					}
					pts[order[idx][0]][order[idx][1]] = pt
				}
				if !ok_pts {
					break
				}
				if is_tensor {
					inner := [4][2]int{{1, 1}, {1, 2}, {2, 2}, {2, 1}}
					for idx in 0..<4 {
						pt, ok_p := read_pt(&reader, desc.bits_per_coord, desc.decode)
						if !ok_p {
							ok_pts = false
							break
						}
						pts[inner[idx][0]][inner[idx][1]] = pt
					}
					if !ok_pts {
						break
					}
				}
				for idx in 0..<4 {
					c, ok_c := read_col(&reader, desc.bits_per_comp, n_stream_comps, desc.decode)
					if !ok_c {
						ok_pts = false
						break
					}
					cols[idx] = c
				}
				if !ok_pts {
					break
				}
			} else {
				switch flag {
				case 1:
					pts[0][0] = prev_pts[0][3]
					pts[0][1] = prev_pts[1][3]
					pts[0][2] = prev_pts[2][3]
					pts[0][3] = prev_pts[3][3]
					cols[0] = prev_cols[1]
					cols[1] = prev_cols[2]
				case 2:
					pts[0][0] = prev_pts[3][3]
					pts[0][1] = prev_pts[3][2]
					pts[0][2] = prev_pts[3][1]
					pts[0][3] = prev_pts[3][0]
					cols[0] = prev_cols[2]
					cols[1] = prev_cols[3]
				case 3:
					pts[0][0] = prev_pts[3][0]
					pts[0][1] = prev_pts[2][0]
					pts[0][2] = prev_pts[1][0]
					pts[0][3] = prev_pts[0][0]
					cols[0] = prev_cols[3]
					cols[1] = prev_cols[0]
				}
				order := [8][2]int{
					{1, 3}, {2, 3}, {3, 3}, {3, 2},
					{3, 1}, {3, 0}, {2, 0}, {1, 0},
				}
				ok_pts := true
				for idx in 0..<8 {
					pt, ok_p := read_pt(&reader, desc.bits_per_coord, desc.decode)
					if !ok_p {
						ok_pts = false
						break
					}
					pts[order[idx][0]][order[idx][1]] = pt
				}
				if !ok_pts {
					break
				}
				if is_tensor {
					inner := [4][2]int{{1, 1}, {1, 2}, {2, 2}, {2, 1}}
					for idx in 0..<4 {
						pt, ok_p := read_pt(&reader, desc.bits_per_coord, desc.decode)
						if !ok_p {
							ok_pts = false
							break
						}
						pts[inner[idx][0]][inner[idx][1]] = pt
					}
					if !ok_pts {
						break
					}
				}
				for idx in 2..<4 {
					c, ok_c := read_col(&reader, desc.bits_per_comp, n_stream_comps, desc.decode)
					if !ok_c {
						ok_pts = false
						break
					}
					cols[idx] = c
				}
				if !ok_pts {
					break
				}
			}
			bit_reader_align_byte(&reader)

			if !is_tensor {
				// Coons patch -> bicubic Tensor-Product interior points (ISO §8.7.4.5.8)
				coons_interior :: #force_inline proc "contextless" (c00, a1, a2, o1, o2, b1, b2, opp: gfx.Vec2) -> gfx.Vec2 {
					return gfx.Vec2{
						(-4.0 * c00.x + 6.0 * (a1.x + a2.x) - 2.0 * (o1.x + o2.x) + 3.0 * (b1.x + b2.x) - opp.x) / 9.0,
						(-4.0 * c00.y + 6.0 * (a1.y + a2.y) - 2.0 * (o1.y + o2.y) + 3.0 * (b1.y + b2.y) - opp.y) / 9.0,
					}
				}
				pts[1][1] = coons_interior(pts[0][0], pts[0][1], pts[1][0], pts[0][3], pts[3][0], pts[3][1], pts[1][3], pts[3][3])
				pts[1][2] = coons_interior(pts[0][3], pts[0][2], pts[1][3], pts[0][0], pts[3][3], pts[3][2], pts[1][0], pts[3][0])
				pts[2][1] = coons_interior(pts[3][0], pts[3][1], pts[2][0], pts[3][3], pts[0][0], pts[0][1], pts[2][3], pts[0][3])
				pts[2][2] = coons_interior(pts[3][3], pts[3][2], pts[2][3], pts[3][0], pts[0][3], pts[0][2], pts[2][0], pts[0][0])
			}

			tessellate_tensor_patch(pts, cols, n_stream_comps, sh_to_dev, sink)
			prev_pts = pts
			prev_cols = cols
			has_prev = true
		}

	case .Function, .Axial, .Radial:
		return .None
	}

	return .None
}

// decode_shading_mesh_triangles validates bit counts and stream bounds (guarding against
// hostile /BitsPer*=0 or /VerticesPerRow=2^40) and decodes Shading Types 4, 5, 6, 7 into
// Gouraud triangles in shading space.
decode_shading_mesh_triangles :: proc(
	desc: ^Shading_Desc,
	sh_to_dev: gfx.Matrix_2D,
	tris: ^[dynamic]Mesh_Triangle,
) -> Shading_Error {
	if tris == nil {
		return .Invalid_Shading
	}
	sink := Mesh_Stream_Sink{tris = tris}
	return stream_shading_mesh_to_sink(desc, sh_to_dev, &sink)
}

@(private)
edge_fn :: #force_inline proc "contextless" (a, b, p: gfx.Vec2) -> f64 {
	return (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
}

@(private)
is_top_left_edge :: #force_inline proc "contextless" (a, b: gfx.Vec2) -> bool {
	dy := b.y - a.y
	if abs(dy) <= 1e-12 {
		return b.x < a.x
	}
	return dy < 0.0
}

@(private)
eval_shading_domain_sample :: proc "contextless" (
	desc: ^Shading_Desc,
	inv_dev_to_sh: gfx.Matrix_2D,
	dev_pt: gfx.Vec2,
	out_in: []f64,
	allow_subpixel_clamp := false,
) -> (s_ramp: f64, ok: bool) {
	#partial switch desc.shading_type {
	case .Function:
		dom_pt := gfx.matrix_transform_point(inv_dev_to_sh, dev_pt)
		xmin, xmax := desc.domain_2d[0], desc.domain_2d[1]
		ymin, ymax := desc.domain_2d[2], desc.domain_2d[3]
		if dom_pt.x >= xmin && dom_pt.x <= xmax && dom_pt.y >= ymin && dom_pt.y <= ymax {
			out_in[0] = dom_pt.x
			out_in[1] = dom_pt.y
			return 0.0, true
		}
		if allow_subpixel_clamp {
			dx_half := 0.5 * (abs(inv_dev_to_sh.a) + abs(inv_dev_to_sh.c)) + 1e-9
			dy_half := 0.5 * (abs(inv_dev_to_sh.b) + abs(inv_dev_to_sh.d)) + 1e-9
			if dom_pt.x >= xmin - dx_half && dom_pt.x <= xmax + dx_half &&
			   dom_pt.y >= ymin - dy_half && dom_pt.y <= ymax + dy_half {
				out_in[0] = clamp(dom_pt.x, xmin, xmax)
				out_in[1] = clamp(dom_pt.y, ymin, ymax)
				return 0.0, true
			}
		}
		return 0.0, false

	case .Axial:
		sh_pt := gfx.matrix_transform_point(inv_dev_to_sh, dev_pt)
		x0, y0, x1, y1 := desc.coords[0], desc.coords[1], desc.coords[2], desc.coords[3]
		dx := x1 - x0
		dy := y1 - y0
		len_sq := dx * dx + dy * dy
		s := ((sh_pt.x - x0) * dx + (sh_pt.y - y0) * dy) / len_sq
		if s < 0.0 {
			if desc.extend[0] {
				s = 0.0
			} else {
				return 0.0, false
			}
		} else if s > 1.0 {
			if desc.extend[1] {
				s = 1.0
			} else {
				return 0.0, false
			}
		}
		t0, t1 := desc.domain_1d[0], desc.domain_1d[1]
		out_in[0] = t0 + s * (t1 - t0)
		return s, true

	case .Radial:
		sh_pt := gfx.matrix_transform_point(inv_dev_to_sh, dev_pt)
		x0, y0, r0 := desc.coords[0], desc.coords[1], desc.coords[2]
		x1, y1, r1 := desc.coords[3], desc.coords[4], desc.coords[5]
		dx := x1 - x0
		dy := y1 - y0
		dr := r1 - r0
		px_d := sh_pt.x - x0
		py_d := sh_pt.y - y0

		qa := dx * dx + dy * dy - dr * dr
		qb := -2.0 * (px_d * dx + py_d * dy + r0 * dr)
		qc := px_d * px_d + py_d * py_d - r0 * r0

		accept_s :: proc "contextless" (s, r0, dr: f64, extend: [2]bool) -> (s_out: f64, ok_s: bool) {
			if (r0 + s * dr) < -1e-12 {
				return 0.0, false
			}
			if s < 0.0 && !extend[0] {
				return 0.0, false
			}
			if s > 1.0 && !extend[1] {
				return 0.0, false
			}
			sc := clamp(s, 0.0, 1.0)
			if (r0 + sc * dr) < -1e-12 {
				return 0.0, false
			}
			return sc, true
		}

		s_valid := 0.0
		found_s := false
		if abs(qa) <= 1e-18 {
			if abs(qb) > 1e-18 {
				s0 := -qc / qb
				if sv, ok_s := accept_s(s0, r0, dr, desc.extend); ok_s {
					s_valid = sv
					found_s = true
				}
			}
		} else {
			disc := qb * qb - 4.0 * qa * qc
			if disc >= 0.0 {
				sq := math.sqrt(disc)
				inv_2a := 0.5 / qa
				r_a := (-qb + sq) * inv_2a
				r_b := (-qb - sq) * inv_2a
				s_hi := max(r_a, r_b)
				s_lo := min(r_a, r_b)
				if sv, ok_s := accept_s(s_hi, r0, dr, desc.extend); ok_s {
					s_valid = sv
					found_s = true
				} else if sv2, ok2 := accept_s(s_lo, r0, dr, desc.extend); ok2 {
					s_valid = sv2
					found_s = true
				}
			}
		}
		if !found_s {
			return 0.0, false
		}
		t0, t1 := desc.domain_1d[0], desc.domain_1d[1]
		out_in[0] = t0 + s_valid * (t1 - t0)
		return s_valid, true
	}
	return 0.0, false
}

@(private)
composite_shading_pixel :: #force_inline proc "contextless" (
	surf: ^Band_Surface,
	idx: int,
	col: gfx.RGBA_F64,
	cov: f64,
	smask_val: f64,
	blend_mode: gfx.Blend_Mode,
	alpha_is_shape := false,
) {
	elem_cov := gfx.clamp01(cov)
	if elem_cov <= 0.0 {
		return
	}
	sm := gfx.clamp01(smask_val)
	elem_alpha := gfx.clamp01(col.a)
	has_track_shape := surf.track_shape && len(surf.group_shape) > idx
	if !surf.knockout {
		eff_alpha := gfx.clamp01(elem_cov * elem_alpha * sm)
		if eff_alpha <= 0.0 {
			return
		}
		cs := [3]f64{gfx.clamp01(col.r), gfx.clamp01(col.g), gfx.clamp01(col.b)}
		pb := gfx.RGBA_F64{
			r = f64(surf.pixels[idx].r),
			g = f64(surf.pixels[idx].g),
			b = f64(surf.pixels[idx].b),
			a = f64(surf.pixels[idx].a),
		}
		res := gfx.composite_premul_pixel(blend_mode, pb, cs, eff_alpha)
		surf.pixels[idx] = gfx.RGBA_F32{f32(res.r), f32(res.g), f32(res.b), f32(res.a)}
		ag := f64(surf.group_alpha[idx])
		surf.group_alpha[idx] = f32(ag + eff_alpha - ag * eff_alpha)
		if has_track_shape {
			sg := f64(surf.group_shape[idx])
			sh := gfx.clamp01(eff_alpha if alpha_is_shape else elem_cov)
			surf.group_shape[idx] = f32(sg + sh - sg * sh)
		}
	} else {
		shape := gfx.clamp01(elem_cov * elem_alpha * sm) if alpha_is_shape else elem_cov
		if shape <= 0.0 {
			return
		}
		opacity := 1.0 if alpha_is_shape else gfx.clamp01(elem_alpha * sm)
		cs := [3]f64{gfx.clamp01(col.r), gfx.clamp01(col.g), gfx.clamp01(col.b)}
		p0 := gfx.RGBA_F64{
			r = f64(surf.initial_backdrop[idx].r),
			g = f64(surf.initial_backdrop[idx].g),
			b = f64(surf.initial_backdrop[idx].b),
			a = f64(surf.initial_backdrop[idx].a),
		}
		p_over_0 := gfx.composite_premul_pixel(blend_mode, p0, cs, opacity)
		one_minus_shape := 1.0 - shape
		prev := surf.pixels[idx]
		surf.pixels[idx] = gfx.RGBA_F32{
			r = f32(one_minus_shape * f64(prev.r) + shape * p_over_0.r),
			g = f32(one_minus_shape * f64(prev.g) + shape * p_over_0.g),
			b = f32(one_minus_shape * f64(prev.b) + shape * p_over_0.b),
			a = f32(one_minus_shape * f64(prev.a) + shape * p_over_0.a),
		}
		surf.group_alpha[idx] = f32(one_minus_shape * f64(surf.group_alpha[idx]) + shape * opacity)
		if has_track_shape {
			surf.group_shape[idx] = f32(one_minus_shape * f64(surf.group_shape[idx]) + shape)
		}
	}
}

@(private)
emit_shading_pixel :: #force_inline proc "contextless" (
	surf: ^Band_Surface,
	conflate: ^Subpixel_Conflation_Buf,
	s_idx, px, row: int,
	col: gfx.RGBA_F64,
	cov: f64,
	smask_val: f64,
	blend_mode: gfx.Blend_Mode,
	alpha_is_shape: bool,
) {
	if conflate != nil {
		eff_alpha := gfx.clamp01(cov * col.a * smask_val)
		if eff_alpha <= 0.0 {
			return
		}
		c_idx := row * conflate.band_w + px
		cur := &conflate.pixels[c_idx]
		cur.r += f32(gfx.clamp01(col.r) * eff_alpha)
		cur.g += f32(gfx.clamp01(col.g) * eff_alpha)
		cur.b += f32(gfx.clamp01(col.b) * eff_alpha)
		cur.a += f32(eff_alpha)
		add_w := Surf_Window{px, row, px + 1, row + 1}
		conflate.active_win = add_w if !conflate.has_data else Surf_Window{
			x0 = min(conflate.active_win.x0, add_w.x0),
			y0 = min(conflate.active_win.y0, add_w.y0),
			x1 = max(conflate.active_win.x1, add_w.x1),
			y1 = max(conflate.active_win.y1, add_w.y1),
		}
		conflate.has_data = true
		return
	}
	composite_shading_pixel(surf, s_idx, col, cov, smask_val, blend_mode, alpha_is_shape)
}

// rasterize_shading_band renders Shading Types 1-7 onto `surf` across band rows
// [band_y0_i, band_y0_i + band_h), respecting /BBox, /Background, /Extend, clip, and SMask.
rasterize_shading_band :: proc(
	surf: ^Band_Surface,
	desc: ^Shading_Desc,
	ctm: gfx.Matrix_2D,
	band_y0_i, band_w, band_h: int,
	clip: ^Band_Clip_State,
	smask_cov: []f32,
	shape_cov: []f32, // nil for `sh` operator, non-nil for PatternType 2 fill
	alpha: f64,
	blend_mode: gfx.Blend_Mode,
	scratch_alloc := context.temp_allocator,
) {
	rasterize_shading_band_win(
		surf,
		Surf_Window{0, 0, band_w, band_h},
		desc,
		ctm,
		band_y0_i,
		band_w,
		band_h,
		clip,
		smask_cov,
		nil,
		shape_cov,
		alpha,
		blend_mode,
		scratch_alloc,
	)
}

@(private)
sample_direct_image_rgba :: #force_inline proc "contextless" (desc: ^Shading_Desc, u_in, v_in: f64) -> gfx.RGBA_F64 {
	w := desc.img_w
	h := desc.img_h
	u := gfx.clamp01(u_in)
	v := gfx.clamp01(v_in)

	if len(desc.img_rgba_u8) >= w * h * 4 {
		pxs := desc.img_rgba_u8
		inv255 :: 1.0 / 255.0
		if !desc.img_interpolate || w == 1 || h == 1 {
			ix := clamp(int(math.floor(u * f64(w))), 0, w - 1)
			iy := clamp(int(math.floor((1.0 - v) * f64(h))), 0, h - 1)
			off := (iy * w + ix) * 4
			return gfx.RGBA_F64{f64(pxs[off]) * inv255, f64(pxs[off + 1]) * inv255, f64(pxs[off + 2]) * inv255, f64(pxs[off + 3]) * inv255}
		}
		fx := u * f64(w) - 0.5
		fy := (1.0 - v) * f64(h) - 0.5
		x0 := clamp(int(math.floor(fx)), 0, w - 1)
		y0 := clamp(int(math.floor(fy)), 0, h - 1)
		x1 := min(x0 + 1, w - 1)
		y1 := min(y0 + 1, h - 1)
		tx := clamp(fx - f64(x0), 0.0, 1.0)
		ty := clamp(fy - f64(y0), 0.0, 1.0)
		o00 := (y0 * w + x0) * 4
		o10 := (y0 * w + x1) * 4
		o01 := (y1 * w + x0) * 4
		o11 := (y1 * w + x1) * 4
		bilerp :: #force_inline proc "contextless" (a, b, c, d, tx, ty: f64) -> f64 {
			top := a + tx * (b - a)
			bot := c + tx * (d - c)
			return top + ty * (bot - top)
		}
		if desc.img_has_alpha {
			a00 := f64(pxs[o00 + 3]) * inv255
			a10 := f64(pxs[o10 + 3]) * inv255
			a01 := f64(pxs[o01 + 3]) * inv255
			a11 := f64(pxs[o11 + 3]) * inv255
			ai := bilerp(a00, a10, a01, a11, tx, ty)
			if ai <= 1e-6 {
				return gfx.RGBA_F64{0, 0, 0, 0}
			}
			pr := bilerp(f64(pxs[o00]) * inv255 * a00, f64(pxs[o10]) * inv255 * a10, f64(pxs[o01]) * inv255 * a01, f64(pxs[o11]) * inv255 * a11, tx, ty)
			pg := bilerp(f64(pxs[o00 + 1]) * inv255 * a00, f64(pxs[o10 + 1]) * inv255 * a10, f64(pxs[o01 + 1]) * inv255 * a01, f64(pxs[o11 + 1]) * inv255 * a11, tx, ty)
			pb := bilerp(f64(pxs[o00 + 2]) * inv255 * a00, f64(pxs[o10 + 2]) * inv255 * a10, f64(pxs[o01 + 2]) * inv255 * a01, f64(pxs[o11 + 2]) * inv255 * a11, tx, ty)
			inv_a := 1.0 / ai
			return gfx.RGBA_F64{gfx.clamp01(pr * inv_a), gfx.clamp01(pg * inv_a), gfx.clamp01(pb * inv_a), gfx.clamp01(ai)}
		}
		return gfx.RGBA_F64{
			bilerp(f64(pxs[o00]), f64(pxs[o10]), f64(pxs[o01]), f64(pxs[o11]), tx, ty) * inv255,
			bilerp(f64(pxs[o00 + 1]), f64(pxs[o10 + 1]), f64(pxs[o01 + 1]), f64(pxs[o11 + 1]), tx, ty) * inv255,
			bilerp(f64(pxs[o00 + 2]), f64(pxs[o10 + 2]), f64(pxs[o01 + 2]), f64(pxs[o11 + 2]), tx, ty) * inv255,
			1.0,
		}
	}

	if len(desc.img_rgba_f64) >= w * h {
		pxs := desc.img_rgba_f64
		if !desc.img_interpolate || w == 1 || h == 1 {
			ix := clamp(int(math.floor(u * f64(w))), 0, w - 1)
			iy := clamp(int(math.floor((1.0 - v) * f64(h))), 0, h - 1)
			p := pxs[iy * w + ix]
			if !desc.img_has_alpha { p.a = 1.0 }
			return p
		}
		fx := u * f64(w) - 0.5
		fy := (1.0 - v) * f64(h) - 0.5
		x0 := clamp(int(math.floor(fx)), 0, w - 1)
		y0 := clamp(int(math.floor(fy)), 0, h - 1)
		x1 := min(x0 + 1, w - 1)
		y1 := min(y0 + 1, h - 1)
		tx := clamp(fx - f64(x0), 0.0, 1.0)
		ty := clamp(fy - f64(y0), 0.0, 1.0)
		p00 := pxs[y0 * w + x0]
		p10 := pxs[y0 * w + x1]
		p01 := pxs[y1 * w + x0]
		p11 := pxs[y1 * w + x1]
		bilerp :: #force_inline proc "contextless" (a, b, c, d, tx, ty: f64) -> f64 {
			top := a + tx * (b - a)
			bot := c + tx * (d - c)
			return top + ty * (bot - top)
		}
		if desc.img_has_alpha {
			ai := bilerp(p00.a, p10.a, p01.a, p11.a, tx, ty)
			if ai <= 1e-6 {
				return gfx.RGBA_F64{0, 0, 0, 0}
			}
			pr := bilerp(p00.r * p00.a, p10.r * p10.a, p01.r * p01.a, p11.r * p11.a, tx, ty)
			pg := bilerp(p00.g * p00.a, p10.g * p10.a, p01.g * p01.a, p11.g * p11.a, tx, ty)
			pb := bilerp(p00.b * p00.a, p10.b * p10.a, p01.b * p01.a, p11.b * p11.a, tx, ty)
			inv_a := 1.0 / ai
			return gfx.RGBA_F64{gfx.clamp01(pr * inv_a), gfx.clamp01(pg * inv_a), gfx.clamp01(pb * inv_a), gfx.clamp01(ai)}
		}
		return gfx.RGBA_F64{
			bilerp(p00.r, p10.r, p01.r, p11.r, tx, ty),
			bilerp(p00.g, p10.g, p01.g, p11.g, tx, ty),
			bilerp(p00.b, p10.b, p01.b, p11.b, tx, ty),
			1.0,
		}
	}
	return {}
}

rasterize_shading_band_win :: proc(
	surf: ^Band_Surface,
	surf_win: Surf_Window,
	desc: ^Shading_Desc,
	ctm: gfx.Matrix_2D,
	band_y0_i, band_w, band_h: int,
	clip: ^Band_Clip_State,
	smask_cov: []f32,
	smask_ref: ^SMask_Ref,
	shape_cov: []f32,
	alpha: f64,
	blend_mode: gfx.Blend_Mode,
	scratch_alloc := context.temp_allocator,
	shape_win := Surf_Window{},
	conflate: ^Subpixel_Conflation_Buf = nil,
	alpha_is_shape := false,
	lattice_idx: ^Lattice_Row_Index = nil,
) {
	if surf == nil || desc == nil || band_w <= 0 || band_h <= 0 || surf_window_empty(surf_win) {
		return
	}
	if alpha <= 0.0 && (!surf.knockout || alpha_is_shape) {
		return
	}
	if clip != nil && clip.kind == .Empty {
		return
	}
	if smask_ref != nil && smask_ref.const_only && smask_ref.outside_val <= 0.0 && (!surf.knockout || alpha_is_shape) {
		return
	}

	// Degenerate Axial check (ISO 32000-1 §8.7.4.5.3: same start and end point paints nothing)
	if desc.shading_type == .Axial {
		dx := desc.coords[2] - desc.coords[0]
		dy := desc.coords[3] - desc.coords[1]
		if dx * dx + dy * dy <= 1e-24 {
			return
		}
	}

	sh_to_dev := ctm
	if desc.shading_type == .Function {
		sh_to_dev = gfx.matrix_multiply(desc.sh_matrix, ctm)
	}
	inv_dev_to_sh, ok_inv := gfx.matrix_invert(sh_to_dev)
	if !ok_inv {
		return
	}
	inv_ctm_only := inv_dev_to_sh
	if desc.shading_type == .Function {
		inv_c, ok_c := gfx.matrix_invert(ctm)
		if !ok_c {
			return
		}
		inv_ctm_only = inv_c
	}

	r_win := surf_window_intersect(surf_win, Surf_Window{0, 0, band_w, band_h})
	if clip != nil && clip.kind == .Masked {
		cx0, cy0, cx1, cy1, ok_c := band_clip_active_bbox(clip)
		if !ok_c {
			return
		}
		r_win = surf_window_intersect(r_win, Surf_Window{
			int(math.floor(cx0)),
			int(math.floor(cy0)),
			int(math.ceil(cx1)),
			int(math.ceil(cy1)),
		})
	}
	sh_w := shape_win.x1 - shape_win.x0
	sh_h := shape_win.y1 - shape_win.y0
	use_shape_win := sh_w > 0 && sh_h > 0 && len(shape_cov) >= sh_w * sh_h
	if use_shape_win {
		r_win = surf_window_intersect(r_win, shape_win)
	}
	nbbox := gfx.rect_normalize(desc.bbox) if desc.has_bbox else gfx.Rect_F64{}
	if desc.has_bbox {
		b_dev := gfx.matrix_transform_rect(ctm, nbbox)
		if !gfx.rect_is_empty(b_dev) {
			r_win = surf_window_intersect(r_win, Surf_Window{
				int(math.floor(b_dev.x0)),
				int(math.floor(b_dev.y0)) - band_y0_i,
				int(math.ceil(b_dev.x1)),
				int(math.ceil(b_dev.y1)) - band_y0_i,
			})
		}
	}
	if surf_window_empty(r_win) {
		return
	}

	n_pixels := band_w * band_h
	surf_w := surf_win.x1 - surf_win.x0
	surf_h := surf_win.y1 - surf_win.y0
	if len(surf.pixels) < surf_w * surf_h {
		return
	}
	has_legacy_smask := smask_ref == nil && len(smask_cov) >= n_pixels
	has_full_shape := !use_shape_win && len(shape_cov) >= n_pixels

	bg_rgba := gfx.RGBA_F64{0, 0, 0, 0}
	if desc.has_background {
		bg_rgba = gfx.color_to_srgb_rgba(desc.color_space, desc.background, alpha)
	}

	// Mesh Types 4..7: stream directly per-band (zero giant []Mesh_Triangle AoS allocs)
	batch_scratch: rawptr = nil
	is_mesh := desc.shading_type >= .Free_Form_Gouraud
	var_mesh_rgb: []gfx.RGBA_F32
	var_mesh_hit: []bool
	defer {
		if is_mesh {
			delete(var_mesh_rgb, context.temp_allocator)
			delete(var_mesh_hit, context.temp_allocator)
		}
	}

	rw := r_win.x1 - r_win.x0
	rh := r_win.y1 - r_win.y0
	if is_mesh {
		n_stream_comps := 1 if (desc.fn != nil || desc.batch_fn != nil || desc.grid_fn != nil) else gfx.color_space_num_components(desc.color_space)
		if n_stream_comps <= 0 || n_stream_comps > gfx.MAX_COLOR_COMPONENTS {
			return
		}
		var_mesh_rgb = make([]gfx.RGBA_F32, rw * rh, context.temp_allocator)
		var_mesh_hit = make([]bool, rw * rh, context.temp_allocator)
		band_y0 := f64(band_y0_i)

		if desc.shading_type == .Lattice_Gouraud {
			local_idx: Lattice_Row_Index
			use_idx := lattice_idx
			if use_idx == nil {
				var_err: Shading_Error
				local_idx, var_err = build_lattice_row_index(desc, sh_to_dev, scratch_alloc)
				if var_err != .None && !desc.has_background {
					return
				}
				if var_err == .None {
					use_idx = &local_idx
				}
			}
			defer if lattice_idx == nil && use_idx != nil {
				destroy_lattice_row_index(&local_idx)
			}
			if use_idx != nil {
				rasterize_lattice_gouraud_band(desc, use_idx, sh_to_dev, band_y0, r_win, rw, alpha, var_mesh_rgb, var_mesh_hit, &batch_scratch, scratch_alloc)
			}
		} else {
			sink := Mesh_Stream_Sink{
				desc           = desc,
				sh_to_dev      = sh_to_dev,
				band_y0        = band_y0,
				r_win          = r_win,
				rw             = rw,
				n_stream_comps = n_stream_comps,
				alpha          = alpha,
				out_rgb        = var_mesh_rgb,
				out_hit        = var_mesh_hit,
				batch_scratch  = &batch_scratch,
				scratch_alloc  = scratch_alloc,
			}
			m_err := stream_shading_mesh_to_sink(desc, sh_to_dev, &sink)
			if m_err != .None && !sink.emitted_any && !desc.has_background {
				return
			}
		}
	}

	n_cs := gfx.color_space_num_components(desc.color_space)
	use_grid := !is_mesh && desc.shading_type == .Function && desc.grid_fn != nil && n_cs > 0 && n_cs <= gfx.MAX_COLOR_COMPONENTS
	var_grid_vals: []f64
	var_grid_hit:  []bool
	if use_grid {
		var_grid_vals = make([]f64, rw * rh * n_cs, scratch_alloc)
		var_grid_hit = make([]bool, rw * rh, scratch_alloc)
		if !desc.grid_fn(r_win.x0, r_win.y0, r_win.x1, r_win.y1, band_y0_i, inv_dev_to_sh, desc.domain_2d, n_cs, var_grid_vals, var_grid_hit, desc.fn_ctx, scratch_alloc) {
			delete(var_grid_vals, scratch_alloc)
			delete(var_grid_hit, scratch_alloc)
			var_grid_vals = nil
			var_grid_hit = nil
			use_grid = false
		}
	}
	defer if use_grid {
		delete(var_grid_vals, scratch_alloc)
		delete(var_grid_hit, scratch_alloc)
	}

	use_batch := !is_mesh && !use_grid && desc.batch_fn != nil && n_cs > 0 && n_cs <= gfx.MAX_COLOR_COMPONENTS
	n_in := 2 if desc.shading_type == .Function else 1

	row_px:  []int
	row_cov: []f64
	row_sm:  []f64
	row_in:  []f64
	row_out: []f64
	if use_batch {
		row_px  = make([]int, rw, scratch_alloc)
		row_cov = make([]f64, rw, scratch_alloc)
		row_sm  = make([]f64, rw, scratch_alloc)
		row_in  = make([]f64, rw * n_in, scratch_alloc)
		row_out = make([]f64, rw * n_cs, scratch_alloc)
	}
	defer if use_batch {
		delete(row_px, scratch_alloc)
		delete(row_cov, scratch_alloc)
		delete(row_sm, scratch_alloc)
		delete(row_in, scratch_alloc)
		delete(row_out, scratch_alloc)
	}

	// Evaluate per-pixel across active window rows and composite onto surf
	for row in r_win.y0..<r_win.y1 {
		py_page := f64(band_y0_i + row) + 0.5
		batch_cnt := 0
		s_row_base := (row - surf_win.y0) * surf_w - surf_win.x0
		sh_row_base := (row - shape_win.y0) * sh_w - shape_win.x0 if use_shape_win else row * band_w

		for px in r_win.x0..<r_win.x1 {
			band_idx := row * band_w + px
			s_idx := s_row_base + px
			cov := f64(shape_cov[sh_row_base + px]) if (use_shape_win || has_full_shape) else 1.0
			if cov <= 0.0 {
				continue
			}
			if clip != nil && clip.kind != .Unclipped {
				cov *= f64(band_clip_row_coverage(clip, row, px))
				if cov <= 0.0 {
					continue
				}
			}
			sm_val := 1.0
			if smask_ref != nil {
				sm_val = f64(smask_ref_sample(smask_ref, px, row))
			} else if has_legacy_smask {
				sm_val = f64(smask_cov[band_idx])
			}
			if sm_val <= 0.0 && (!surf.knockout || alpha_is_shape) {
				continue
			}

			dev_pt := gfx.Vec2{f64(px) + 0.5, py_page}

			// /BBox check in shading space
			if desc.has_bbox {
				sh_pt := gfx.matrix_transform_point(inv_ctm_only, dev_pt)
				if sh_pt.x < nbbox.x0 || sh_pt.x > nbbox.x1 ||
				   sh_pt.y < nbbox.y0 || sh_pt.y > nbbox.y1 {
					continue
				}
			}

			if is_mesh {
				m_idx := (row - r_win.y0) * rw + (px - r_win.x0)
				if var_mesh_hit[m_idx] {
					c32 := var_mesh_rgb[m_idx]
					emit_shading_pixel(surf, conflate, s_idx, px, row, gfx.RGBA_F64{f64(c32.r), f64(c32.g), f64(c32.b), f64(c32.a)}, cov, sm_val, blend_mode, alpha_is_shape)
				} else if desc.has_background {
					emit_shading_pixel(surf, conflate, s_idx, px, row, bg_rgba, cov, sm_val, blend_mode, alpha_is_shape)
				}
				continue
			}

			if use_grid {
				g_idx := (row - r_win.y0) * rw + (px - r_win.x0)
				if var_grid_hit[g_idx] {
					g_slice := var_grid_vals[g_idx * n_cs : (g_idx + 1) * n_cs]
					col := gfx.color_to_srgb_rgba(desc.color_space, gfx.color_value_slice(g_slice), alpha)
					emit_shading_pixel(surf, conflate, s_idx, px, row, col, cov, sm_val, blend_mode, alpha_is_shape)
				} else if desc.has_background {
					emit_shading_pixel(surf, conflate, s_idx, px, row, bg_rgba, cov, sm_val, blend_mode, alpha_is_shape)
				}
				continue
			}

			if use_batch {
				in_slot := row_in[batch_cnt * n_in : (batch_cnt + 1) * n_in]
				_, ok_dom := eval_shading_domain_sample(desc, inv_dev_to_sh, dev_pt, in_slot, use_shape_win || has_full_shape || cov < 1.0)
				if !ok_dom {
					if desc.has_background {
						emit_shading_pixel(surf, conflate, s_idx, px, row, bg_rgba, cov, sm_val, blend_mode, alpha_is_shape)
					}
					continue
				}
				row_px[batch_cnt] = px
				row_cov[batch_cnt] = cov
				row_sm[batch_cnt] = sm_val
				batch_cnt += 1
				continue
			}

			in_buf: [2]f64
			s_ramp, ok_dom := eval_shading_domain_sample(desc, inv_dev_to_sh, dev_pt, in_buf[:n_in], use_shape_win || has_full_shape || cov < 1.0)
			if !ok_dom {
				if desc.has_background {
					emit_shading_pixel(surf, conflate, s_idx, px, row, bg_rgba, cov, sm_val, blend_mode, alpha_is_shape)
				}
				continue
			}

			col := gfx.RGBA_F64{}
			covered := false
			if desc.img_w > 0 && desc.img_h > 0 {
				col = sample_direct_image_rgba(desc, in_buf[0], in_buf[1])
				col.a *= alpha
				covered = true
			} else if desc.fn != nil && n_cs > 0 && n_cs <= gfx.MAX_COLOR_COMPONENTS {
				out_buf: [gfx.MAX_COLOR_COMPONENTS]f64
				if desc.fn(in_buf[:n_in], out_buf[:n_cs], desc.fn_ctx) {
					col = gfx.color_to_srgb_rgba(desc.color_space, gfx.color_value_slice(out_buf[:n_cs]), alpha)
					covered = true
				}
			} else if desc.shading_type != .Function {
				col = gfx.RGBA_F64{s_ramp, s_ramp, s_ramp, alpha}
				covered = true
			}

			if covered {
				emit_shading_pixel(surf, conflate, s_idx, px, row, col, cov, sm_val, blend_mode, alpha_is_shape)
			} else if desc.has_background {
				emit_shading_pixel(surf, conflate, s_idx, px, row, bg_rgba, cov, sm_val, blend_mode, alpha_is_shape)
			}
		}

		if use_batch && batch_cnt > 0 {
			ok_batch := desc.batch_fn(row_in[:batch_cnt * n_in], row_out[:batch_cnt * n_cs], batch_cnt, desc.fn_ctx, &batch_scratch, scratch_alloc)
			if ok_batch {
				for bi in 0..<batch_cnt {
					px := row_px[bi]
					s_idx := s_row_base + px
					out_slice := row_out[bi * n_cs : (bi + 1) * n_cs]
					col := gfx.color_to_srgb_rgba(desc.color_space, gfx.color_value_slice(out_slice), alpha)
					emit_shading_pixel(surf, conflate, s_idx, px, row, col, row_cov[bi], row_sm[bi], blend_mode, alpha_is_shape)
				}
			} else if desc.fn != nil {
				out_buf: [gfx.MAX_COLOR_COMPONENTS]f64
				for bi in 0..<batch_cnt {
					px := row_px[bi]
					s_idx := s_row_base + px
					in_slice := row_in[bi * n_in : (bi + 1) * n_in]
					if desc.fn(in_slice, out_buf[:n_cs], desc.fn_ctx) {
						col := gfx.color_to_srgb_rgba(desc.color_space, gfx.color_value_slice(out_buf[:n_cs]), alpha)
						emit_shading_pixel(surf, conflate, s_idx, px, row, col, row_cov[bi], row_sm[bi], blend_mode, alpha_is_shape)
					} else if desc.has_background {
						emit_shading_pixel(surf, conflate, s_idx, px, row, bg_rgba, row_cov[bi], row_sm[bi], blend_mode, alpha_is_shape)
					}
				}
			} else if desc.has_background {
				for bi in 0..<batch_cnt {
					px := row_px[bi]
					s_idx := s_row_base + px
					emit_shading_pixel(surf, conflate, s_idx, px, row, bg_rgba, row_cov[bi], row_sm[bi], blend_mode, alpha_is_shape)
				}
			}
		}
	}
}
