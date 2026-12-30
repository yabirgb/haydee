// DCTDecode wrapper over core:image/jpeg supporting baseline, progressive, CMYK/YCCK,
// 12-bit, lossless SOF3, strict output budgets, and downscaled / ROI decoding helpers.
package haydee_codec

import "base:runtime"
import "core:compress"
import "core:image"
import "core:image/jpeg"
import "core:io"
import "core:math"
import "core:slice"

DCT_Image_Result :: struct {
	width:       int,
	height:      int,
	channels:    int,
	precision:   int, // 8 or 12 (or 2..16 for SOF3 lossless)
	depth:       int, // 8 or 16 bits per stored sample in `pixels`
	color_space: image.JPEG_Color_Space,
	frame_type:  image.JPEG_Marker,
	pixels:      []u8,
	allocator:   runtime.Allocator,
}

DCT_Info :: struct {
	width:            int,
	height:           int,
	channels:         int,
	precision:        int,
	depth:            int,
	color_space:      image.JPEG_Color_Space,
	frame_type:       image.JPEG_Marker,
	has_eoi:          bool,
	full_output_bytes: int,
}

DCT_ROI :: struct {
	x: int,
	y: int,
	w: int,
	h: int,
}

dct_result_destroy :: proc(res: ^DCT_Image_Result) {
	if res == nil {
		return
	}
	alloc := res.allocator if res.allocator.procedure != nil else context.allocator
	delete(res.pixels, alloc)
	res^ = {}
}

// ============================================================================
// APP14 ColorTransform Override Stream & Header Probe
// ============================================================================

@(private="file")
_JPEG_Override_State :: enum u8 {
	Emit_SOI_And_APP14,
	Copy_Stream,
}

@(private="file")
_JPEG_APP14_Override_Reader :: struct {
	src:         []u8,
	pos:         int,
	header:      [18]u8, // FF D8 + FF EE 00 0E "Adobe" 00 64 00 00 00 00 <t>
	header_pos:  int,
	state:       _JPEG_Override_State,
	in_ecs:      bool,
}

@(private="file")
_make_app14_override_reader :: proc(r: ^_JPEG_APP14_Override_Reader, src: []u8, transform: u8) -> io.Stream {
	r^ = {
		src = src,
		pos = 2, // Skip original FF D8 SOI.
		header = {
			0xFF, 0xD8,
			0xFF, 0xEE, 0x00, 0x0E,
			'A', 'd', 'o', 'b', 'e',
			0x00, 0x64, 0x00, 0x00, 0x00, 0x00, transform,
		},
		state = .Emit_SOI_And_APP14,
	}
	return io.Stream{
		procedure = _app14_override_proc,
		data      = r,
	}
}

@(private="file")
_app14_override_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	r := (^_JPEG_APP14_Override_Reader)(stream_data)
	#partial switch mode {
	case .Read:
		if len(p) == 0 {
			return 0, nil
		}
		written := 0
		for written < len(p) {
			if r.state == .Emit_SOI_And_APP14 {
				take := min(len(p) - written, len(r.header) - r.header_pos)
				copy(p[written:], r.header[r.header_pos:r.header_pos + take])
				written += take
				r.header_pos += take
				if r.header_pos >= len(r.header) {
					r.state = .Copy_Stream
				}
				continue
			}

			if r.pos >= len(r.src) {
				if written > 0 {
					return i64(written), nil
				}
				return 0, .EOF
			}

			// Advance marker-by-marker in header until SOS so any APP14 Adobe segment is stripped.
			if !r.in_ecs && r.pos + 4 <= len(r.src) && r.src[r.pos] == 0xFF {
				m := r.src[r.pos + 1]
				if m == 0x00 || (m >= 0xD0 && m <= 0xD7) || m == 0x01 || m == 0xFF {
					emit_n := min(len(p) - written, 2 if m != 0xFF else 1)
					copy(p[written:], r.src[r.pos:r.pos + emit_n])
					written += emit_n
					r.pos += emit_n
					continue
				}
				seg_len := int(u16(r.src[r.pos + 2]) << 8 | u16(r.src[r.pos + 3]))
				if m == u8(image.JPEG_Marker.APP14) && seg_len >= 7 && r.pos + 2 + seg_len <= len(r.src) {
					if string(r.src[r.pos + 4:r.pos + 9]) == "Adobe" {
						r.pos += 2 + seg_len
						continue
					}
				}
				if m == u8(image.JPEG_Marker.SOS) {
					r.in_ecs = true
				} else if seg_len >= 2 && r.pos + 2 + seg_len <= len(r.src) {
					// Copy up to the start of the next marker (so we don't skip past a later APP14).
					take := min(len(p) - written, 2 + seg_len)
					copy(p[written:], r.src[r.pos:r.pos + take])
					written += take
					r.pos += take
					continue
				}
			}

			avail := len(r.src) - r.pos
			if !r.in_ecs {
				for k := 0; k < avail; k += 1 {
					if r.src[r.pos + k] == 0xFF {
						if k > 0 {
							avail = k
						}
						break
					}
				}
			}
			take := min(len(p) - written, avail)
			copy(p[written:], r.src[r.pos:r.pos + take])
			written += take
			r.pos += take
		}
		return i64(written), nil
	case .Query:
		return io.query_utility({.Read})
	}
	return 0, .Unsupported
}

@(private="file")
_map_jpeg_err :: proc(jerr: image.Error) -> Error {
	if jerr == nil {
		return .None
	}
	switch v in jerr {
	case image.General_Image_Error:
		switch v {
		case .None:
			return .None
		case .Image_Dimensions_Too_Large, .Unable_To_Allocate_Or_Resize:
			return .Output_Budget_Exceeded
		case .Invalid_Signature, .Invalid_Input_Image, .Invalid_Image_Dimensions,
		     .Invalid_Number_Of_Channels, .Image_Does_Not_Adhere_to_Spec,
		     .Invalid_Image_Depth, .Invalid_Bit_Depth, .Invalid_Color_Space, .Corrupt:
			return .JPEG_Error
		case .Unsupported_Option, .Unsupported_Format, .Unable_To_Read_File, .Unable_To_Write_File, .Invalid_Output:
			return .JPEG_Error
		}
	case image.JPEG_Error:
		return .JPEG_Error
	case compress.Error, compress.General_Error, compress.Deflate_Error, compress.ZLIB_Error:
		return .JPEG_Error
	case io.Error:
		if v == .EOF || v == .Unexpected_EOF || v == .Short_Buffer {
			return .Truncated_Input
		}
		return .IO_Error
	case runtime.Allocator_Error:
		return .Allocation_Failed
	case image.BNG_Error, image.Netpbm_Error, image.PNG_Error, image.QOI_Error, image.BMP_Error:
		return .JPEG_Error
	}
	return .JPEG_Error
}

@(private="file")
_jpeg_core_options :: proc "contextless" (params: DCT_Params) -> image.Options {
	opts: image.Options = {.return_header}
	if !params.expand_grayscale_to_rgb {
		opts += {.do_not_expand_grayscale}
	}
	if !params.expand_12bit_to_16 {
		opts += {.do_not_expand_channels}
	}
	return opts
}

@(private="file")
_scan_jpeg_headers :: proc(src: []u8) -> (precision: int, has_eoi: bool, ok: bool) {
	if len(src) < 2 || src[0] != 0xFF || src[1] != u8(image.JPEG_Marker.SOI) {
		return 0, false, false
	}
	precision = 8
	i := 2
	for i < len(src) {
		if src[i] != 0xFF {
			i += 1
			continue
		}
		for i < len(src) && src[i] == 0xFF {
			i += 1
		}
		if i >= len(src) {
			break
		}
		m := src[i]
		i += 1
		if m == 0x00 || (m >= 0xD0 && m <= 0xD7) || m == 0x01 {
			continue
		}
		if m == u8(image.JPEG_Marker.EOI) {
			has_eoi = true
			break
		}
		if i + 2 > len(src) {
			break
		}
		seg_len := int(u16(src[i]) << 8 | u16(src[i + 1]))
		if seg_len < 2 || i + seg_len > len(src) {
			break
		}
		#partial switch image.JPEG_Marker(m) {
		case .SOF0, .SOF1, .SOF2, .SOF3, .SOF5, .SOF6, .SOF7, .SOF9, .SOF10, .SOF11, .SOF13, .SOF14, .SOF15:
			if seg_len >= 8 {
				precision = int(src[i + 2])
			}
		case .SOS:
			// Check tail for EOI marker cleanly.
			if len(src) >= 2 && src[len(src) - 2] == 0xFF && src[len(src) - 1] == u8(image.JPEG_Marker.EOI) {
				has_eoi = true
			}
			return precision, has_eoi, true
		case:
		}
		i += seg_len
	}
	return precision, has_eoi, true
}

@(private="file")
_open_jpeg_context :: proc(
	src: []u8,
	channels_hint: int,
	params: DCT_Params,
	ctx: ^compress.Context,
	override: ^_JPEG_APP14_Override_Reader,
	src_slice: ^[]u8,
) -> (needs_destroy_ctx: bool, err: Error) {
	if len(src) < 2 || src[0] != 0xFF || src[1] != u8(image.JPEG_Marker.SOI) {
		return false, .JPEG_Error
	}
	if ct, has_ct := params.color_transform.?; has_ct {
		if ct != 0 && ct != 1 {
			return false, .Invalid_Options
		}
		if channels_hint == 3 || channels_hint == 4 {
			t: u8 = 0
			if ct == 1 {
				t = 1 if channels_hint == 3 else 2
			}
			stream := _make_app14_override_reader(override, src, t)
			z_ctx, cerr := compress.init_context_from_stream(stream)
			if cerr != nil {
				return false, .Allocation_Failed
			}
			ctx^ = z_ctx
			return true, .None
		}
	}
	src_slice^ = src
	ctx^ = compress.init_context_from_slice(src_slice)
	return false, .None
}

// Inspects JPEG headers without allocating image pixel planes.
probe_dct_info :: proc(src: []u8, params := DEFAULT_DCT_PARAMS) -> (info: DCT_Info, err: Error) {
	precision, has_eoi, hdr_ok := _scan_jpeg_headers(src)
	if !hdr_ok {
		return {}, .JPEG_Error
	}
	opts := _jpeg_core_options(params) + {.do_not_decompress_image}
	img, jerr := jpeg.load_from_bytes(src, opts)
	if jerr != nil {
		return {}, _map_jpeg_err(jerr)
	}
	defer jpeg.destroy(img)

	out_channels := img.channels
	if img.channels == 1 && params.expand_grayscale_to_rgb {
		out_channels = 3
	}
	bytes_per_sample := 2 if img.depth > 8 else 1
	px_count, ok1 := checked_mul_int(img.width, img.height)
	if !ok1 {
		return {}, .Output_Budget_Exceeded
	}
	sample_count, ok2 := checked_mul_int(px_count, out_channels)
	if !ok2 {
		return {}, .Output_Budget_Exceeded
	}
	total_bytes, ok3 := checked_mul_int(sample_count, bytes_per_sample)
	if !ok3 {
		return {}, .Output_Budget_Exceeded
	}

	jmeta, has_meta := img.metadata.(^image.JPEG_Info)
	cs := jmeta.color_space if has_meta else .YCbCr
	ft := jmeta.frame_type if has_meta else .SOF0

	if ct, has_ct := params.color_transform.?; has_ct {
		if img.channels == 3 {
			cs = .RGB if ct == 0 else .YCbCr
		} else if img.channels == 4 {
			cs = .CMYK if ct == 0 else .YCCK
		}
	}

	return DCT_Info{
		width             = img.width,
		height            = img.height,
		channels          = out_channels,
		precision         = precision,
		depth             = img.depth,
		color_space       = cs,
		frame_type        = ft,
		has_eoi           = has_eoi,
		full_output_bytes = total_bytes,
	}, .None
}

decode_dct :: proc(
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_DCT_PARAMS,
	allocator := context.allocator,
) -> (res: DCT_Image_Result, err: Error) {
	if max_output_bytes < 0 {
		return {}, .Invalid_Options
	}
	info := probe_dct_info(src, params) or_return
	if params.strict_eoi && !info.has_eoi {
		return {}, .Truncated_Input
	}
	if info.full_output_bytes > max_output_bytes {
		return {}, .Output_Budget_Exceeded
	}
	if info.height == 0 {
		// Height from DNL marker: ensure decode cannot allocate unbounded pixel planes.
		if info.width <= 0 || info.channels <= 0 {
			return {}, .JPEG_Error
		}
	}

	ctx: compress.Context
	override: _JPEG_APP14_Override_Reader
	src_slice: []u8
	needs_destroy := _open_jpeg_context(src, info.channels, params, &ctx, &override, &src_slice) or_return
	defer if needs_destroy {
		compress.destroy_context(&ctx)
	}

	opts := _jpeg_core_options(params)
	img, jerr := jpeg.load_from_context(&ctx, opts, allocator)
	if jerr != nil {
		return {}, _map_jpeg_err(jerr)
	}
	defer jpeg.destroy(img)

	if len(img.pixels) > max_output_bytes {
		return {}, .Output_Budget_Exceeded
	}

	jmeta, has_meta := img.metadata.(^image.JPEG_Info)
	cs := jmeta.color_space if has_meta else info.color_space
	ft := jmeta.frame_type if has_meta else info.frame_type

	// Transfer pixel buffer ownership without clearing img.pixels.allocator so
	// jpeg.destroy(img) frees Image and JPEG_Info using the caller's allocator.
	pixels: []u8
	raw_pix := (^runtime.Raw_Dynamic_Array)(&img.pixels)
	if raw_pix.data != nil && raw_pix.len > 0 {
		pixels = ([^]u8)(raw_pix.data)[:raw_pix.len]
		raw_pix.data = nil
		raw_pix.len = 0
		raw_pix.cap = 0
	}

	return DCT_Image_Result{
		width       = img.width,
		height      = img.height,
		channels    = img.channels,
		precision   = info.precision,
		depth       = img.depth,
		color_space = cs,
		frame_type  = ft,
		pixels      = pixels,
		allocator   = allocator,
	}, .None
}

// ============================================================================
// DCT-Domain Downscaled & ROI Helpers
// ============================================================================

@(private="file")
_supports_dct_coeffs :: proc "contextless" (ft: image.JPEG_Marker) -> bool {
	#partial switch ft {
	case .SOF0, .SOF1, .SOF2, .SOF9, .SOF10:
		return true
	}
	return false
}

@(private="file")
_build_dct_downsample_table :: proc($OUT: int) -> [OUT][8]f32 {
	// Exact block-average of 8-point orthonormal IDCT over groups of 8/OUT adjacent pixels.
	tbl: [OUT][8]f32
	group := 8 / OUT
	for out_i in 0 ..< OUT {
		for u in 0 ..< 8 {
			cu: f32 = 0.7071067811865475 if u == 0 else 1.0
			sum: f32 = 0
			for g in 0 ..< group {
				x := out_i * group + g
				angle := f64((2 * x + 1) * u) * math.PI / 16.0
				sum += f32(math.cos(angle))
			}
			tbl[out_i][u] = 0.5 * cu * (sum / f32(group))
		}
	}
	return tbl
}

@(private="file")
_dct_block_to_patch_rect :: proc(
	coeffs: []i16,
	quant: ^[64]u16,
	out: []i32,
	out_stride: int,
	$OUT_W: int,
	$OUT_H: int,
	center: f32,
	maxval: i32,
) {
	when OUT_W == 1 && OUT_H == 1 {
		dc := f32(coeffs[0]) * f32(quant[0]) * 0.125 + center
		out[0] = clamp(i32(math.floor(f64(dc))), 0, maxval)
	} else {
		tbl_x := _build_dct_downsample_table(OUT_W)
		tbl_y := _build_dct_downsample_table(OUT_H)
		tmp: [8][OUT_W]f32
		for r in 0 ..< 8 {
			for j in 0 ..< OUT_W {
				acc: f32 = 0
				for u in 0 ..< 8 {
					deq := f32(coeffs[r * 8 + u]) * f32(quant[r * 8 + u])
					acc += deq * tbl_x[j][u]
				}
				tmp[r][j] = acc
			}
		}
		for i in 0 ..< OUT_H {
			for j in 0 ..< OUT_W {
				acc: f32 = center
				for v in 0 ..< 8 {
					acc += tmp[v][j] * tbl_y[i][v]
				}
				out[i * out_stride + j] = clamp(i32(math.floor(f64(acc))), 0, maxval)
			}
		}
	}
}

@(private="file")
_dct_block_to_patch :: proc(
	coeffs: []i16,
	quant: ^[64]u16,
	out: []i32,
	out_stride: int,
	$OUT: int,
	center: f32,
	maxval: i32,
) {
	_dct_block_to_patch_rect(coeffs, quant, out, out_stride, OUT, OUT, center, maxval)
}

@(private="file")
_idct_8x8_int8 :: proc(
	coeffs: []i16,
	quant: ^[64]u16,
	out: []i32,
	out_stride: int,
) {
	C1 :: 8035
	C2 :: 7568
	C3 :: 6811
	C4 :: 5793
	C5 :: 4551
	C6 :: 3135
	C7 :: 1598
	BIAS :: (128 << 16) + (1 << 15)

	pass1: [8][8]i32
	for c in 0 ..< 8 {
		x0 := i32(coeffs[0 * 8 + c]) * i32(quant[0 * 8 + c])
		x1 := i32(coeffs[1 * 8 + c]) * i32(quant[1 * 8 + c])
		x2 := i32(coeffs[2 * 8 + c]) * i32(quant[2 * 8 + c])
		x3 := i32(coeffs[3 * 8 + c]) * i32(quant[3 * 8 + c])
		x4 := i32(coeffs[4 * 8 + c]) * i32(quant[4 * 8 + c])
		x5 := i32(coeffs[5 * 8 + c]) * i32(quant[5 * 8 + c])
		x6 := i32(coeffs[6 * 8 + c]) * i32(quant[6 * 8 + c])
		x7 := i32(coeffs[7 * 8 + c]) * i32(quant[7 * 8 + c])

		e0 := (x0 + x4) * C4
		e1 := (x0 - x4) * C4
		e2 := x2 * C6 - x6 * C2
		e3 := x2 * C2 + x6 * C6
		a0 := e0 + e3 + (1 << 11)
		a3 := e0 - e3 + (1 << 11)
		a1 := e1 + e2 + (1 << 11)
		a2 := e1 - e2 + (1 << 11)
		b0 := x1 * C1 + x3 * C3 + x5 * C5 + x7 * C7
		b1 := x1 * C3 - x3 * C7 - x5 * C1 - x7 * C5
		b2 := x1 * C5 - x3 * C1 + x5 * C7 + x7 * C3
		b3 := x1 * C7 - x3 * C5 + x5 * C3 - x7 * C1

		pass1[0][c] = (a0 + b0) >> 12
		pass1[7][c] = (a0 - b0) >> 12
		pass1[1][c] = (a1 + b1) >> 12
		pass1[6][c] = (a1 - b1) >> 12
		pass1[2][c] = (a2 + b2) >> 12
		pass1[5][c] = (a2 - b2) >> 12
		pass1[3][c] = (a3 + b3) >> 12
		pass1[4][c] = (a3 - b3) >> 12
	}

	for r in 0 ..< 8 {
		x0 := pass1[r][0]
		x1 := pass1[r][1]
		x2 := pass1[r][2]
		x3 := pass1[r][3]
		x4 := pass1[r][4]
		x5 := pass1[r][5]
		x6 := pass1[r][6]
		x7 := pass1[r][7]

		e0 := (x0 + x4) * C4
		e1 := (x0 - x4) * C4
		e2 := x2 * C6 - x6 * C2
		e3 := x2 * C2 + x6 * C6
		a0 := e0 + e3 + BIAS
		a3 := e0 - e3 + BIAS
		a1 := e1 + e2 + BIAS
		a2 := e1 - e2 + BIAS
		b0 := x1 * C1 + x3 * C3 + x5 * C5 + x7 * C7
		b1 := x1 * C3 - x3 * C7 - x5 * C1 - x7 * C5
		b2 := x1 * C5 - x3 * C1 + x5 * C7 + x7 * C3
		b3 := x1 * C7 - x3 * C5 + x5 * C3 - x7 * C1

		out[r * out_stride + 0] = clamp((a0 + b0) >> 16, 0, 255)
		out[r * out_stride + 7] = clamp((a0 - b0) >> 16, 0, 255)
		out[r * out_stride + 1] = clamp((a1 + b1) >> 16, 0, 255)
		out[r * out_stride + 6] = clamp((a1 - b1) >> 16, 0, 255)
		out[r * out_stride + 2] = clamp((a2 + b2) >> 16, 0, 255)
		out[r * out_stride + 5] = clamp((a2 - b2) >> 16, 0, 255)
		out[r * out_stride + 3] = clamp((a3 + b3) >> 16, 0, 255)
		out[r * out_stride + 4] = clamp((a3 - b3) >> 16, 0, 255)
	}
}

@(private="file")
_idct_8x8_exact :: proc(
	coeffs: []i16,
	quant: ^[64]u16,
	out: []i32,
	out_stride: int,
	center: f32,
	maxval: i32,
) {
	A  :: 0.353553391
	C1 :: 0.490392640
	C2 :: 0.461939766
	C3 :: 0.415734806
	C5 :: 0.277785117
	C6 :: 0.191341716
	C7 :: 0.097545161

	pass1: [8][8]f32
	for r in 0 ..< 8 {
		x0 := f32(coeffs[r * 8 + 0]) * f32(quant[r * 8 + 0])
		x1 := f32(coeffs[r * 8 + 1]) * f32(quant[r * 8 + 1])
		x2 := f32(coeffs[r * 8 + 2]) * f32(quant[r * 8 + 2])
		x3 := f32(coeffs[r * 8 + 3]) * f32(quant[r * 8 + 3])
		x4 := f32(coeffs[r * 8 + 4]) * f32(quant[r * 8 + 4])
		x5 := f32(coeffs[r * 8 + 5]) * f32(quant[r * 8 + 5])
		x6 := f32(coeffs[r * 8 + 6]) * f32(quant[r * 8 + 6])
		x7 := f32(coeffs[r * 8 + 7]) * f32(quant[r * 8 + 7])

		t0 := (x0 + x4) * A
		t1 := (x0 - x4) * A
		t2 := x2 * C2 + x6 * C6
		t3 := x2 * C6 - x6 * C2
		e0 := t0 + t2
		e1 := t1 + t3
		e2 := t1 - t3
		e3 := t0 - t2
		o0 := x1 * C1 + x3 * C3 + x5 * C5 + x7 * C7
		o1 := x1 * C3 - x3 * C7 - x5 * C1 - x7 * C5
		o2 := x1 * C5 - x3 * C1 + x5 * C7 + x7 * C3
		o3 := x1 * C7 - x3 * C5 + x5 * C3 - x7 * C1

		pass1[r][0] = e0 + o0
		pass1[r][7] = e0 - o0
		pass1[r][1] = e1 + o1
		pass1[r][6] = e1 - o1
		pass1[r][2] = e2 + o2
		pass1[r][5] = e2 - o2
		pass1[r][3] = e3 + o3
		pass1[r][4] = e3 - o3
	}

	for col in 0 ..< 8 {
		x0 := pass1[0][col]
		x1 := pass1[1][col]
		x2 := pass1[2][col]
		x3 := pass1[3][col]
		x4 := pass1[4][col]
		x5 := pass1[5][col]
		x6 := pass1[6][col]
		x7 := pass1[7][col]

		t0 := (x0 + x4) * A
		t1 := (x0 - x4) * A
		t2 := x2 * C2 + x6 * C6
		t3 := x2 * C6 - x6 * C2
		e0 := t0 + t2
		e1 := t1 + t3
		e2 := t1 - t3
		e3 := t0 - t2
		o0 := x1 * C1 + x3 * C3 + x5 * C5 + x7 * C7
		o1 := x1 * C3 - x3 * C7 - x5 * C1 - x7 * C5
		o2 := x1 * C5 - x3 * C1 + x5 * C7 + x7 * C3
		o3 := x1 * C7 - x3 * C5 + x5 * C3 - x7 * C1

		out[0 * out_stride + col] = clamp(i32(math.floor(f64(e0 + o0 + center))), 0, maxval)
		out[7 * out_stride + col] = clamp(i32(math.floor(f64(e0 - o0 + center))), 0, maxval)
		out[1 * out_stride + col] = clamp(i32(math.floor(f64(e1 + o1 + center))), 0, maxval)
		out[6 * out_stride + col] = clamp(i32(math.floor(f64(e1 - o1 + center))), 0, maxval)
		out[2 * out_stride + col] = clamp(i32(math.floor(f64(e2 + o2 + center))), 0, maxval)
		out[5 * out_stride + col] = clamp(i32(math.floor(f64(e2 - o2 + center))), 0, maxval)
		out[3 * out_stride + col] = clamp(i32(math.floor(f64(e3 + o3 + center))), 0, maxval)
		out[4 * out_stride + col] = clamp(i32(math.floor(f64(e3 - o3 + center))), 0, maxval)
	}
}

@(private="file")
_write_converted_pixel :: #force_inline proc "contextless" (
	dst_pixels: []u8,
	px_idx: int,
	samples: [4]i32,
	cs: image.JPEG_Color_Space,
	out_channels: int,
	depth: int,
	precision: int,
	expand_12: bool,
	center: i32,
	maxval: i32,
) {
	vals: [4]i32
	switch cs {
	case .Gray:
		if out_channels == 3 {
			vals = {samples[0], samples[0], samples[0], 0}
		} else {
			vals[0] = samples[0]
		}
	case .Gray_Alpha:
		if out_channels == 4 {
			vals = {samples[0], samples[0], samples[0], samples[1]}
		} else {
			vals = {samples[0], samples[1], 0, 0}
		}
	case .RGB:
		vals = {samples[0], samples[1], samples[2], 0}
	case .CMYK:
		vals = samples
	case .YCbCr:
		l := samples[0]
		cb := samples[1] - center
		cr := samples[2] - center
		vals[0] = clamp(l + ((91881 * cr + 32768) >> 16), 0, maxval)
		vals[1] = clamp(l + ((-22554 * cb - 46802 * cr + 32768) >> 16), 0, maxval)
		vals[2] = clamp(l + ((116130 * cb + 32768) >> 16), 0, maxval)
	case .YCCK:
		l := samples[0]
		cb := samples[1] - center
		cr := samples[2] - center
		vals[0] = maxval - clamp(l + ((91881 * cr + 32768) >> 16), 0, maxval)
		vals[1] = maxval - clamp(l + ((-22554 * cb - 46802 * cr + 32768) >> 16), 0, maxval)
		vals[2] = maxval - clamp(l + ((116130 * cb + 32768) >> 16), 0, maxval)
		vals[3] = samples[3]
	}

	if depth == 8 {
		base := px_idx * out_channels
		for c in 0 ..< out_channels {
			dst_pixels[base + c] = u8(vals[c])
		}
	} else {
		dst16 := slice.reinterpret([]u16, dst_pixels)
		base := px_idx * out_channels
		for c in 0 ..< out_channels {
			v := u16(vals[c])
			if expand_12 && precision < 16 {
				v = u16((u32(v) << u32(16 - precision)) | (u32(v) >> u32(2 * precision - 16)))
			}
			dst16[base + c] = v
		}
	}
}

@(private="file")
_sample_component_upsampled :: #force_inline proc "contextless" (
	plane: []i32,
	x0, y0, pw, ph: int,
	comp_w, comp_h: int,
	h, v, hmax, vmax: int,
	px, py: int,
) -> i32 {
	at := #force_inline proc "contextless" (plane: []i32, x0, y0, pw, ph, cx, cy: int) -> i32 {
		lx := clamp(cx - x0, 0, pw - 1)
		ly := clamp(cy - y0, 0, ph - 1)
		return plane[ly * pw + lx]
	}

	if hmax % h != 0 || vmax % v != 0 {
		cx := min((px * h) / hmax, comp_w - 1)
		cy := min((py * v) / vmax, comp_h - 1)
		return at(plane, x0, y0, pw, ph, cx, cy)
	}
	hr := hmax / h
	vr := vmax / v
	switch {
	case hr == 1 && vr == 1:
		return at(plane, x0, y0, pw, ph, min(px, comp_w - 1), min(py, comp_h - 1))
	case hr == 2 && vr == 1:
		if comp_w <= 1 {
			return at(plane, x0, y0, pw, ph, 0, min(py, comp_h - 1))
		}
		i := clamp(px >> 1, 0, comp_w - 1)
		cy := min(py, comp_h - 1)
		near := at(plane, x0, y0, pw, ph, i, cy)
		if px == 0 || px == 2 * comp_w - 1 {
			return near
		}
		far_x := i - 1 if (px & 1) == 0 else min(i + 1, comp_w - 1)
		bias: i32 = 1 if (px & 1) == 0 else 2
		far := at(plane, x0, y0, pw, ph, far_x, cy)
		return (3 * near + far + bias) >> 2
	case hr == 1 && vr == 2:
		if comp_h <= 1 {
			return at(plane, x0, y0, pw, ph, min(px, comp_w - 1), 0)
		}
		j := clamp(py >> 1, 0, comp_h - 1)
		cx := min(px, comp_w - 1)
		far_y := clamp(j - 1 if (py & 1) == 0 else j + 1, 0, comp_h - 1)
		bias: i32 = 1 if (py & 1) == 0 else 2
		near := at(plane, x0, y0, pw, ph, cx, j)
		far := at(plane, x0, y0, pw, ph, cx, far_y)
		return (3 * near + far + bias) >> 2
	case hr == 2 && vr == 2:
		i := clamp(px >> 1, 0, comp_w - 1)
		j := clamp(py >> 1, 0, comp_h - 1)
		far_x := clamp(i - 1 if (px & 1) == 0 else i + 1, 0, comp_w - 1)
		far_y := clamp(j - 1 if (py & 1) == 0 else j + 1, 0, comp_h - 1)
		s_near := 3 * at(plane, x0, y0, pw, ph, i, j) + at(plane, x0, y0, pw, ph, i, far_y)
		s_far := 3 * at(plane, x0, y0, pw, ph, far_x, j) + at(plane, x0, y0, pw, ph, far_x, far_y)
		bias: i32 = 8 if (px & 1) == 0 else 7
		return (3 * s_near + s_far + bias) >> 4
	}
	cx := min(px / hr, comp_w - 1)
	cy := min(py / vr, comp_h - 1)
	return at(plane, x0, y0, pw, ph, cx, cy)
}

// Decodes a JPEG downscaled by `scale_denom` (1, 2, 4, or 8) directly in DCT domain when possible.
decode_dct_downscaled :: proc(
	src: []u8,
	scale_denom: int,
	max_output_bytes: int,
	params := DEFAULT_DCT_PARAMS,
	allocator := context.allocator,
) -> (res: DCT_Image_Result, err: Error) {
	if max_output_bytes < 0 {
		return {}, .Invalid_Options
	}
	if scale_denom != 1 && scale_denom != 2 && scale_denom != 4 && scale_denom != 8 {
		return {}, .Invalid_Options
	}
	if scale_denom == 1 {
		return decode_dct(src, max_output_bytes, params, allocator)
	}

	info := probe_dct_info(src, params) or_return
	if params.strict_eoi && !info.has_eoi {
		return {}, .Truncated_Input
	}

	dst_w := max(1, (info.width + scale_denom - 1) / scale_denom)
	dst_h := max(1, (info.height + scale_denom - 1) / scale_denom)
	bytes_per_sample := 2 if info.depth > 8 else 1
	out_bytes := checked_mul_int(dst_w * dst_h, info.channels * bytes_per_sample) or_else -1
	if out_bytes < 0 || out_bytes > max_output_bytes {
		return {}, .Output_Budget_Exceeded
	}

	if !_supports_dct_coeffs(info.frame_type) {
		// Lossless SOF3 / hierarchical fallback: decode full and box-downsample cleanly.
		full_cap := max(max_output_bytes, min(info.full_output_bytes, 64 * 1024 * 1024))
		if info.full_output_bytes > full_cap {
			return {}, .Output_Budget_Exceeded
		}
		full := decode_dct(src, full_cap, params, allocator) or_return
		defer dct_result_destroy(&full)
		return _spatial_downsample_result(&full, dst_w, dst_h, scale_denom, allocator)
	}

	ctx: compress.Context
	override: _JPEG_APP14_Override_Reader
	src_slice: []u8
	needs_destroy := _open_jpeg_context(src, info.channels, params, &ctx, &override, &src_slice) or_return
	defer if needs_destroy {
		compress.destroy_context(&ctx)
	}

	dct, derr := jpeg.load_coefficients_from_context(&ctx, allocator)
	if derr != nil {
		return {}, _map_jpeg_err(derr)
	}
	defer jpeg.destroy_coefficients(&dct)

	out_pixels, aerr := make([]u8, out_bytes, allocator)
	if aerr != nil {
		return {}, .Allocation_Failed
	}
	defer if err != .None {
		delete(out_pixels, allocator)
	}

	// Render each component at matched target resolution so chroma aligns 1:1 without blurring.
	comp_planes: [4][]i32
	comp_pw: [4]int
	comp_ph: [4]int
	comp_w: [4]int
	comp_h: [4]int
	defer for p in comp_planes {
		delete(p, allocator)
	}

	center_f := f32(int(1) << u32(dct.precision - 1)) + 0.5
	center_i := i32(1) << u32(dct.precision - 1)
	maxval := i32(1) << u32(dct.precision) - 1

	for ci in 0 ..< dct.component_count {
		c := &dct.components[ci]
		// Effective component downscale keeps chroma proportional to downscaled luma.
		comp_scale_x := clamp((scale_denom * c.h) / dct.hmax, 1, 8)
		comp_scale_y := clamp((scale_denom * c.v) / dct.vmax, 1, 8)
		// Snap to supported power-of-two patch dimensions (1, 2, 4, 8).
		pw_blk := 8 / comp_scale_x
		ph_blk := 8 / comp_scale_y
		if pw_blk != 1 && pw_blk != 2 && pw_blk != 4 && pw_blk != 8 {
			pw_blk = 4 if pw_blk >= 3 else 2
		}
		if ph_blk != 1 && ph_blk != 2 && ph_blk != 4 && ph_blk != 8 {
			ph_blk = 4 if ph_blk >= 3 else 2
		}
		pw := c.blocks_w * pw_blk
		ph := c.blocks_h * ph_blk
		plane, perr := make([]i32, pw * ph, allocator)
		if perr != nil {
			return {}, .Allocation_Failed
		}
		comp_planes[ci] = plane
		comp_pw[ci] = pw_blk
		comp_ph[ci] = ph_blk
		comp_w[ci] = pw
		comp_h[ci] = ph

		for by in 0 ..< c.blocks_h {
			for bx in 0 ..< c.blocks_w {
				coeffs := c.coefficients[(by * c.stride + bx) * 64:][:64]
				dst_off := (by * ph_blk) * pw + bx * pw_blk
				switch (pw_blk << 4) | ph_blk {
				case (1 << 4) | 1: _dct_block_to_patch(coeffs, &c.quant, plane[dst_off:], pw, 1, center_f, maxval)
				case (2 << 4) | 2: _dct_block_to_patch(coeffs, &c.quant, plane[dst_off:], pw, 2, center_f, maxval)
				case (4 << 4) | 4: _dct_block_to_patch(coeffs, &c.quant, plane[dst_off:], pw, 4, center_f, maxval)
				case (4 << 4) | 2: _dct_block_to_patch_rect(coeffs, &c.quant, plane[dst_off:], pw, 4, 2, center_f, maxval)
				case (2 << 4) | 4: _dct_block_to_patch_rect(coeffs, &c.quant, plane[dst_off:], pw, 2, 4, center_f, maxval)
				case (8 << 4) | 4: _dct_block_to_patch_rect(coeffs, &c.quant, plane[dst_off:], pw, 8, 4, center_f, maxval)
				case (4 << 4) | 8: _dct_block_to_patch_rect(coeffs, &c.quant, plane[dst_off:], pw, 4, 8, center_f, maxval)
				case (2 << 4) | 1: _dct_block_to_patch_rect(coeffs, &c.quant, plane[dst_off:], pw, 2, 1, center_f, maxval)
				case (1 << 4) | 2: _dct_block_to_patch_rect(coeffs, &c.quant, plane[dst_off:], pw, 1, 2, center_f, maxval)
				case (8 << 4) | 8:
					if dct.precision == 8 {
						_idct_8x8_int8(coeffs, &c.quant, plane[dst_off:], pw)
					} else {
						_idct_8x8_exact(coeffs, &c.quant, plane[dst_off:], pw, center_f, maxval)
					}
				case:
					_idct_8x8_exact(coeffs, &c.quant, plane[dst_off:], pw, center_f, maxval)
				}
			}
		}
	}

	cs := dct.color_space
	if ct, has_ct := params.color_transform.?; has_ct {
		if dct.component_count == 3 {
			cs = .RGB if ct == 0 else .YCbCr
		} else if dct.component_count == 4 {
			cs = .CMYK if ct == 0 else .YCCK
		}
	}

	for y in 0 ..< dst_h {
		for x in 0 ..< dst_w {
			samples: [4]i32
			for ci in 0 ..< dct.component_count {
				c := &dct.components[ci]
				raw_sx := scale_denom * c.h
				raw_sy := scale_denom * c.v
				if raw_sx >= dct.hmax && raw_sy >= dct.vmax {
					// Component patch resolution already matches dst_w x dst_h 1:1.
					sx := min(x, comp_w[ci] - 1)
					sy := min(y, comp_h[ci] - 1)
					samples[ci] = comp_planes[ci][sy * comp_w[ci] + sx]
				} else {
					eff_h := min(dct.hmax, raw_sx)
					eff_v := min(dct.vmax, raw_sy)
					cw := max(1, (dst_w * eff_h + dct.hmax - 1) / dct.hmax)
					ch := max(1, (dst_h * eff_v + dct.vmax - 1) / dct.vmax)
					samples[ci] = _sample_component_upsampled(
						comp_planes[ci],
						0, 0, comp_w[ci], comp_h[ci],
						min(cw, comp_w[ci]), min(ch, comp_h[ci]),
						eff_h, eff_v, dct.hmax, dct.vmax,
						x, y,
					)
				}
			}
			_write_converted_pixel(
				out_pixels,
				y * dst_w + x,
				samples,
				cs,
				info.channels,
				info.depth,
				dct.precision,
				params.expand_12bit_to_16,
				center_i,
				maxval,
			)
		}
	}

	return DCT_Image_Result{
		width       = dst_w,
		height      = dst_h,
		channels    = info.channels,
		precision   = dct.precision,
		depth       = info.depth,
		color_space = cs,
		frame_type  = info.frame_type,
		pixels      = out_pixels,
		allocator   = allocator,
	}, .None
}

// Decodes only the pixels intersecting `roi` with strict budget checking against the ROI size.
decode_dct_roi :: proc(
	src: []u8,
	roi: DCT_ROI,
	max_output_bytes: int,
	params := DEFAULT_DCT_PARAMS,
	allocator := context.allocator,
) -> (res: DCT_Image_Result, err: Error) {
	if max_output_bytes < 0 || roi.x < 0 || roi.y < 0 || roi.w <= 0 || roi.h <= 0 {
		return {}, .Invalid_ROI
	}
	info := probe_dct_info(src, params) or_return
	if params.strict_eoi && !info.has_eoi {
		return {}, .Truncated_Input
	}
	end_x, ok_x := checked_add_int(roi.x, roi.w)
	end_y, ok_y := checked_add_int(roi.y, roi.h)
	if !ok_x || !ok_y || end_x > info.width || end_y > info.height {
		return {}, .Invalid_ROI
	}

	bytes_per_sample := 2 if info.depth > 8 else 1
	roi_px := checked_mul_int(roi.w, roi.h) or_else -1
	out_bytes := checked_mul_int(roi_px, info.channels * bytes_per_sample) or_else -1
	if out_bytes < 0 || out_bytes > max_output_bytes {
		return {}, .Output_Budget_Exceeded
	}

	if !_supports_dct_coeffs(info.frame_type) {
		full_cap := max(max_output_bytes, min(info.full_output_bytes, 64 * 1024 * 1024))
		if info.full_output_bytes > full_cap {
			return {}, .Output_Budget_Exceeded
		}
		full := decode_dct(src, full_cap, params, allocator) or_return
		defer dct_result_destroy(&full)
		return _spatial_crop_result(&full, roi, allocator)
	}

	ctx: compress.Context
	override: _JPEG_APP14_Override_Reader
	src_slice: []u8
	needs_destroy := _open_jpeg_context(src, info.channels, params, &ctx, &override, &src_slice) or_return
	defer if needs_destroy {
		compress.destroy_context(&ctx)
	}

	dct, derr := jpeg.load_coefficients_from_context(&ctx, allocator)
	if derr != nil {
		return {}, _map_jpeg_err(derr)
	}
	defer jpeg.destroy_coefficients(&dct)

	out_pixels, aerr := make([]u8, out_bytes, allocator)
	if aerr != nil {
		return {}, .Allocation_Failed
	}
	defer if err != .None {
		delete(out_pixels, allocator)
	}

	// Run 8x8 IDCT ONLY on blocks overlapping the requested ROI for each component.
	Comp_Patch :: struct {
		data: []i32,
		x0:   int,
		y0:   int,
		w:    int,
		h:    int,
	}
	patches: [4]Comp_Patch
	defer for p in patches {
		delete(p.data, allocator)
	}

	center_f := f32(int(1) << u32(dct.precision - 1)) + 0.5
	center_i := i32(1) << u32(dct.precision - 1)
	maxval := i32(1) << u32(dct.precision) - 1

	for ci in 0 ..< dct.component_count {
		c := &dct.components[ci]
		comp_w := (dct.width * c.h + dct.hmax - 1) / dct.hmax
		comp_h := (dct.height * c.v + dct.vmax - 1) / dct.vmax
		cx0 := max(0, (roi.x * c.h) / dct.hmax - 1)
		cy0 := max(0, (roi.y * c.v) / dct.vmax - 1)
		cx1 := min(comp_w - 1, ((end_x - 1) * c.h) / dct.hmax + 1)
		cy1 := min(comp_h - 1, ((end_y - 1) * c.v) / dct.vmax + 1)

		bx0 := clamp(cx0 / 8, 0, c.blocks_w - 1)
		by0 := clamp(cy0 / 8, 0, c.blocks_h - 1)
		bx1 := clamp(cx1 / 8, 0, c.blocks_w - 1)
		by1 := clamp(cy1 / 8, 0, c.blocks_h - 1)

		pw := (bx1 - bx0 + 1) * 8
		ph := (by1 - by0 + 1) * 8
		data, perr := make([]i32, pw * ph, allocator)
		if perr != nil {
			return {}, .Allocation_Failed
		}
		patches[ci] = {
			data = data,
			x0   = bx0 * 8,
			y0   = by0 * 8,
			w    = pw,
			h    = ph,
		}
		for by in by0 ..= by1 {
			for bx in bx0 ..= bx1 {
				coeffs := c.coefficients[(by * c.stride + bx) * 64:][:64]
				off := ((by - by0) * 8) * pw + (bx - bx0) * 8
				if dct.precision == 8 {
					_idct_8x8_int8(coeffs, &c.quant, data[off:], pw)
				} else {
					_idct_8x8_exact(coeffs, &c.quant, data[off:], pw, center_f, maxval)
				}
			}
		}
	}

	cs := dct.color_space
	if ct, has_ct := params.color_transform.?; has_ct {
		if dct.component_count == 3 {
			cs = .RGB if ct == 0 else .YCbCr
		} else if dct.component_count == 4 {
			cs = .CMYK if ct == 0 else .YCCK
		}
	}

	for dy in 0 ..< roi.h {
		y := roi.y + dy
		for dx in 0 ..< roi.w {
			x := roi.x + dx
			samples: [4]i32
			for ci in 0 ..< dct.component_count {
				c := &dct.components[ci]
				p := patches[ci]
				comp_w := (dct.width * c.h + dct.hmax - 1) / dct.hmax
				comp_h := (dct.height * c.v + dct.vmax - 1) / dct.vmax
				samples[ci] = _sample_component_upsampled(
					p.data,
					p.x0, p.y0, p.w, p.h,
					comp_w, comp_h,
					c.h, c.v, dct.hmax, dct.vmax,
					x, y,
				)
			}
			_write_converted_pixel(
				out_pixels,
				dy * roi.w + dx,
				samples,
				cs,
				info.channels,
				info.depth,
				dct.precision,
				params.expand_12bit_to_16,
				center_i,
				maxval,
			)
		}
	}

	return DCT_Image_Result{
		width       = roi.w,
		height      = roi.h,
		channels    = info.channels,
		precision   = dct.precision,
		depth       = info.depth,
		color_space = cs,
		frame_type  = info.frame_type,
		pixels      = out_pixels,
		allocator   = allocator,
	}, .None
}

@(private="file")
_spatial_downsample_result :: proc(
	full: ^DCT_Image_Result,
	dst_w, dst_h, scale: int,
	allocator: runtime.Allocator,
) -> (res: DCT_Image_Result, err: Error) {
	bps := 2 if full.depth > 8 else 1
	out, aerr := make([]u8, dst_w * dst_h * full.channels * bps, allocator)
	if aerr != nil {
		return {}, .Allocation_Failed
	}
	if bps == 1 {
		for y in 0 ..< dst_h {
			for x in 0 ..< dst_w {
				sx0 := x * scale
				sy0 := y * scale
				sx1 := min(full.width, sx0 + scale)
				sy1 := min(full.height, sy0 + scale)
				count := (sx1 - sx0) * (sy1 - sy0)
				for ch in 0 ..< full.channels {
					sum := 0
					for sy in sy0 ..< sy1 {
						for sx in sx0 ..< sx1 {
							sum += int(full.pixels[(sy * full.width + sx) * full.channels + ch])
						}
					}
					out[(y * dst_w + x) * full.channels + ch] = u8(sum / count)
				}
			}
		}
	} else {
		src16 := slice.reinterpret([]u16, full.pixels)
		dst16 := slice.reinterpret([]u16, out)
		for y in 0 ..< dst_h {
			for x in 0 ..< dst_w {
				sx0 := x * scale
				sy0 := y * scale
				sx1 := min(full.width, sx0 + scale)
				sy1 := min(full.height, sy0 + scale)
				count := i64((sx1 - sx0) * (sy1 - sy0))
				for ch in 0 ..< full.channels {
					sum: i64 = 0
					for sy in sy0 ..< sy1 {
						for sx in sx0 ..< sx1 {
							sum += i64(src16[(sy * full.width + sx) * full.channels + ch])
						}
					}
					dst16[(y * dst_w + x) * full.channels + ch] = u16(sum / count)
				}
			}
		}
	}
	return DCT_Image_Result{
		width       = dst_w,
		height      = dst_h,
		channels    = full.channels,
		precision   = full.precision,
		depth       = full.depth,
		color_space = full.color_space,
		frame_type  = full.frame_type,
		pixels      = out,
		allocator   = allocator,
	}, .None
}

@(private="file")
_spatial_crop_result :: proc(
	full: ^DCT_Image_Result,
	roi: DCT_ROI,
	allocator: runtime.Allocator,
) -> (res: DCT_Image_Result, err: Error) {
	bps := 2 if full.depth > 8 else 1
	row_stride := roi.w * full.channels * bps
	src_stride := full.width * full.channels * bps
	out, aerr := make([]u8, roi.h * row_stride, allocator)
	if aerr != nil {
		return {}, .Allocation_Failed
	}
	for dy in 0 ..< roi.h {
		src_off := (roi.y + dy) * src_stride + roi.x * full.channels * bps
		copy(out[dy * row_stride:][:row_stride], full.pixels[src_off:][:row_stride])
	}
	return DCT_Image_Result{
		width       = roi.w,
		height      = roi.h,
		channels    = full.channels,
		precision   = full.precision,
		depth       = full.depth,
		color_space = full.color_space,
		frame_type  = full.frame_type,
		pixels      = out,
		allocator   = allocator,
	}, .None
}
