// FlateDecode wrapper around core:compress/deflate with strict budgets, chunked streaming,
// SIMD-accelerated PNG predictors (core:simd), and TIFF Predictor 2.
package haydee_codec

import "base:runtime"
import "core:bytes"
import "core:compress"
import "core:compress/deflate"
import "core:io"
import "core:mem"
import "core:os"
import "core:simd"

// ============================================================================
// FlateDecode (ISO 32000-1 §7.4.4)
// ============================================================================

Flate_Decoder :: struct {
	src:              io.Reader,
	z:                compress.Context,
	reader:           deflate.Reader,
	budget:           Output_Budget,
	format:           Flate_Format,
	allocator:        runtime.Allocator,
	ignore_checksum:  bool,
	initialized:      bool,
	eof:              bool,
	deflate_done:     bool,
	pending_byte:     u8,
	has_pending_byte: bool,
}

// Note: `d` must remain at a stable address after `flate_init` until `flate_destroy`,
// because `d.reader` stores a pointer to `d.z`.
flate_init :: proc(
	d: ^Flate_Decoder,
	src: io.Reader,
	max_output_bytes: int,
	format := Flate_Format.Zlib,
	allocator := context.allocator,
	ignore_checksum := false,
) -> Error {
	if d == nil {
		return .Invalid_Options
	}
	b := budget_init(max_output_bytes) or_return
	d^ = {
		src             = src,
		budget          = b,
		format          = format,
		allocator       = allocator,
		ignore_checksum = ignore_checksum,
	}

	z_ctx, cerr := compress.init_context_from_stream(src, allocator = allocator)
	if cerr != nil {
		return .Allocation_Failed
	}
	d.z = z_ctx

	// deflate treats max_output_size == 0 as unlimited, so clamp to >= 1 and enforce exact 0 here.
	deflate_limit := max_output_bytes if max_output_bytes > 0 else 1
	opts := compress.Options{
		max_output_size = deflate_limit,
	}
	dfmt: deflate.Format = .Zlib if format == .Zlib else .Raw
	derr := deflate.reader_init(&d.reader, &d.z, dfmt, expected_output_size = -1, options = opts, allocator = allocator)
	if derr != nil {
		deflate.reader_destroy(&d.reader)
		compress.destroy_context(&d.z)
		return _map_deflate_err(derr)
	}
	d.initialized = true
	return .None
}

flate_destroy :: proc(d: ^Flate_Decoder) {
	if d == nil {
		return
	}
	if d.initialized {
		deflate.reader_destroy(&d.reader)
		compress.destroy_context(&d.z)
	}
	d^ = {}
}

flate_stream :: proc(d: ^Flate_Decoder) -> Codec_Stream {
	return Codec_Stream{
		data         = d,
		read_proc    = _flate_stream_read,
		destroy_proc = _flate_stream_destroy,
	}
}

@(private="file")
_flate_stream_read :: proc(ctx: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	return flate_read((^Flate_Decoder)(ctx), dst)
}

@(private="file")
_flate_stream_destroy :: proc(ctx: rawptr) {
	flate_destroy((^Flate_Decoder)(ctx))
}

@(private="file")
_map_deflate_err :: proc(derr: deflate.Error) -> Error {
	if derr == nil {
		return .None
	}
	switch v in derr {
	case compress.General_Error:
		switch v {
		case .None:
			return .None
		case .Output_Too_Short:
			return .Output_Budget_Exceeded
		case .Stream_Too_Short, .File_Too_Short:
			return .Truncated_Input
		case .Checksum_Failed:
			return .Checksum_Failed
		case .Unknown_Compression_Method, .Size_Mismatch:
			return .Corrupt_Deflate_Stream
		case .Incompatible_Options:
			return .Invalid_Options
		case .Allocation_Failed, .Memory_Limit_Exceeded:
			return .Allocation_Failed
		case .File_Not_Found, .Cannot_Open_File, .Unimplemented, .Canceled:
			return .Corrupt_Deflate_Stream
		}
	case compress.Deflate_Error, compress.ZLIB_Error:
		return .Corrupt_Deflate_Stream
	case compress.GZIP_Error, compress.LZ4_Error, compress.BZip2_Error, compress.PKZIP_Legacy_Error,
	     compress.LZMA_Error, compress.PPMd_Error, compress.BCJ2_Error, compress.XZ_Error, compress.LZIP_Error:
		return .Corrupt_Deflate_Stream
	case io.Error:
		if v == .EOF {
			return .None
		}
		if v == .Unexpected_EOF || v == .Short_Buffer {
			return .Truncated_Input
		}
		return .IO_Error
	case runtime.Allocator_Error:
		return .Allocation_Failed
	}
	return .Corrupt_Deflate_Stream
}

flate_read :: proc(d: ^Flate_Decoder, dst: []u8) -> (written: int, eof: bool, err: Error) {
	if d == nil || !d.initialized {
		return 0, true, .Invalid_Options
	}
	if d.eof {
		return 0, true, .None
	}

	if d.budget.limit == 0 {
		probe: [1]u8
		n, rerr := deflate.reader_read(&d.reader, probe[:])
		if n > 0 {
			return 0, false, .Output_Budget_Exceeded
		}
		if rerr != nil {
			if io_err, is_io := rerr.(io.Error); is_io && io_err == .EOF {
				d.eof = true
				return 0, true, .None
			}
			return 0, false, _map_deflate_err(rerr)
		}
		d.eof = true
		return 0, true, .None
	}

	for written < len(dst) {
		rem := budget_remaining(&d.budget)
		if rem == 0 {
			// Verify cleanly whether the stream ended exactly at budget or tries to emit more.
			probe: [1]u8
			n, rerr := deflate.reader_read(&d.reader, probe[:])
			if n > 0 {
				return written, false, .Output_Budget_Exceeded
			}
			if rerr != nil {
				if io_err, is_io := rerr.(io.Error); is_io && io_err == .EOF {
					d.eof = true
					return written, true, .None
				}
				return written, false, _map_deflate_err(rerr)
			}
			continue
		}

		want := min(len(dst) - written, rem)
		n, rerr := deflate.reader_read(&d.reader, dst[written:written + want])
		if n > 0 {
			if berr := budget_consume(&d.budget, n); berr != .None {
				return written, false, berr
			}
			written += n
		}
		if rerr != nil {
			if io_err, is_io := rerr.(io.Error); is_io && io_err == .EOF {
				d.eof = true
				return written, true, .None
			}
			merr := _map_deflate_err(rerr)
			if merr == .Checksum_Failed && d.ignore_checksum {
				d.eof = true
				return written, true, .None
			}
			return written, false, merr
		}
		if n == 0 && want > 0 {
			// Avoid spinning if reader_read produced 0 bytes without EOF or error.
			break
		}
	}

	return written, d.eof, .None
}

decode_flate :: proc(
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_FLATE_PARAMS,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if max_output_bytes < 0 {
		return nil, .Invalid_Options
	}
	pred_p := _normalized_predictor(params.predictor)
	_validate_predictor_params(pred_p) or_return

	if len(src) >= DEFAULT_PARALLEL_FLATE_MIN_BYTES && os.get_processor_core_count() > 1 {
		pp := DEFAULT_PARALLEL_FLATE_PARAMS
		pp.format = params.format
		pp.predictor = pred_p
		return decode_flate_parallel(src, max_output_bytes, pp, allocator)
	}

	br: bytes.Reader
	reader := bytes.reader_init(&br, src)

	if pred_p.predictor <= 1 {
		d: Flate_Decoder
		flate_init(&d, reader, max_output_bytes, params.format, allocator, params.ignore_checksum) or_return
		cs := flate_stream(&d)
		defer codec_stream_destroy(&cs)
		return decode_stream_to_bytes(&cs, max_output_bytes, min(len(src) * 4, 64 * 1024), allocator)
	}

	raw_limit := _predictor_raw_budget(max_output_bytes, pred_p) or_return
	d: Flate_Decoder
	flate_init(&d, reader, raw_limit, params.format, allocator, params.ignore_checksum) or_return
	flate_cs := flate_stream(&d)
	defer codec_stream_destroy(&flate_cs)

	pd: Predictor_Decoder
	predictor_init(&pd, codec_stream_as_io_reader(&flate_cs), pred_p, max_output_bytes, allocator) or_return
	pred_cs := predictor_stream(&pd)
	defer codec_stream_destroy(&pred_cs)

	out, err = decode_stream_to_bytes(&pred_cs, max_output_bytes, min(len(src) * 4, 64 * 1024), allocator)
	if err != .None && flate_cs.last_err != .None {
		return nil, flate_cs.last_err
	}
	return out, err
}

// ============================================================================
// Streaming Predictors: PNG (10..15) via core:simd & TIFF Predictor 2
// ============================================================================

@(private)
_normalized_predictor :: proc "contextless" (p: Predictor_Params) -> Predictor_Params {
	out := p
	if out.predictor == 0 {
		out.predictor = 1
	}
	if out.colors == 0 {
		out.colors = 1
	}
	if out.bits_per_component == 0 {
		out.bits_per_component = 8
	}
	if out.columns == 0 {
		out.columns = 1
	}
	return out
}

@(private)
_validate_predictor_params :: proc "contextless" (p: Predictor_Params) -> Error {
	switch p.predictor {
	case 1, 2, 10, 11, 12, 13, 14, 15:
	case:
		return .Invalid_Predictor
	}
	if p.colors < 1 || p.columns < 1 {
		return .Invalid_Predictor
	}
	switch p.bits_per_component {
	case 1, 2, 4, 8, 16:
	case:
		return .Invalid_Predictor
	}
	bits_per_pixel, ok1 := checked_mul_int(p.colors, p.bits_per_component)
	if !ok1 {
		return .Invalid_Predictor
	}
	total_bits, ok2 := checked_mul_int(p.columns, bits_per_pixel)
	if !ok2 {
		return .Invalid_Predictor
	}
	row_bits_padded, ok3 := checked_add_int(total_bits, 7)
	if !ok3 {
		return .Invalid_Predictor
	}
	row_bytes := row_bits_padded / 8
	if row_bytes > MAX_PREDICTOR_ROW_BYTES {
		return .Output_Budget_Exceeded
	}
	return .None
}

@(private)
_predictor_row_bytes :: proc "contextless" (p: Predictor_Params) -> (row_bytes: int, bpp_bytes: int, ok: bool) {
	bits_per_pixel := checked_mul_int(p.colors, p.bits_per_component) or_return
	total_bits := checked_mul_int(p.columns, bits_per_pixel) or_return
	padded := checked_add_int(total_bits, 7) or_return
	row_bytes = padded / 8
	bpp_padded := checked_add_int(bits_per_pixel, 7) or_return
	bpp_bytes = max(1, bpp_padded / 8)
	return row_bytes, bpp_bytes, true
}

@(private)
_predictor_raw_budget :: proc "contextless" (max_output_bytes: int, p: Predictor_Params) -> (raw_limit: int, err: Error) {
	row_bytes, _, ok := _predictor_row_bytes(p)
	if !ok {
		return 0, .Invalid_Predictor
	}
	if row_bytes <= 0 {
		return 0, .Invalid_Predictor
	}
	if p.predictor >= 10 {
		// Each emitted row of row_bytes corresponds to (row_bytes + 1) raw bytes before filter stripping.
		max_rows := max_output_bytes / row_bytes
		if max_rows == 0 {
			// If max_output_bytes > 0 but < row_bytes, allow reading up to 1 row header + 1 byte to detect budget exceed cleanly.
			return min(max_output_bytes + 1, max(int)), .None
		}
		raw_per_row, ok1 := checked_add_int(row_bytes, 1)
		if !ok1 {
			return max(int), .None
		}
		raw, ok2 := checked_mul_int(max_rows, raw_per_row)
		if !ok2 {
			return max(int), .None
		}
		// Allow one extra byte if stream has partial/next row so budget exceeded is detected cleanly.
		if raw < max(int) {
			raw += 1
		}
		return raw, .None
	}
	return max_output_bytes, .None
}

Predictor_Decoder :: struct {
	src:         io.Reader,
	params:      Predictor_Params,
	budget:      Output_Budget,
	allocator:   runtime.Allocator,
	row_bytes:   int,
	bpp_bytes:   int,
	is_png:      bool,
	raw_row_len: int,

	prev_row:    []u8,
	raw_buf:     []u8, // For PNG: [0] = filter type, [1..1+row_bytes] = row data. For TIFF2: [0..row_bytes].
	raw_filled:  int,
	emit_pos:    int,
	emit_ready:  bool,
	done:        bool,
	buffers_ok:  bool,
}

predictor_init :: proc(
	d: ^Predictor_Decoder,
	src: io.Reader,
	params: Predictor_Params,
	max_output_bytes: int,
	allocator := context.allocator,
) -> Error {
	if d == nil {
		return .Invalid_Options
	}
	p := _normalized_predictor(params)
	_validate_predictor_params(p) or_return
	b := budget_init(max_output_bytes) or_return
	row_bytes, bpp_bytes, ok := _predictor_row_bytes(p)
	if !ok {
		return .Invalid_Predictor
	}
	is_png := p.predictor >= 10
	raw_row_len := row_bytes + 1 if is_png else row_bytes

	d^ = {
		src         = src,
		params      = p,
		budget      = b,
		allocator   = allocator,
		row_bytes   = row_bytes,
		bpp_bytes   = bpp_bytes,
		is_png      = is_png,
		raw_row_len = raw_row_len,
	}
	return .None
}

predictor_destroy :: proc(d: ^Predictor_Decoder) {
	if d == nil {
		return
	}
	if d.buffers_ok {
		delete(d.prev_row, d.allocator)
		delete(d.raw_buf, d.allocator)
	}
	d^ = {}
}

predictor_stream :: proc(d: ^Predictor_Decoder) -> Codec_Stream {
	return Codec_Stream{
		data         = d,
		read_proc    = _predictor_stream_read,
		destroy_proc = _predictor_stream_destroy,
	}
}

@(private="file")
_predictor_stream_read :: proc(ctx: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	return predictor_read((^Predictor_Decoder)(ctx), dst)
}

@(private="file")
_predictor_stream_destroy :: proc(ctx: rawptr) {
	predictor_destroy((^Predictor_Decoder)(ctx))
}

@(private="file")
_predictor_ensure_buffers :: proc(d: ^Predictor_Decoder) -> Error {
	if d.buffers_ok {
		return .None
	}
	if d.row_bytes > d.budget.limit {
		return .Output_Budget_Exceeded
	}
	prev, err1 := make([]u8, d.row_bytes, d.allocator)
	if err1 != nil {
		return .Allocation_Failed
	}
	raw, err2 := make([]u8, d.raw_row_len, d.allocator)
	if err2 != nil {
		delete(prev, d.allocator)
		return .Allocation_Failed
	}
	d.prev_row = prev
	d.raw_buf = raw
	d.buffers_ok = true
	return .None
}

predictor_read :: proc(d: ^Predictor_Decoder, dst: []u8) -> (written: int, eof: bool, err: Error) {
	if d == nil {
		return 0, true, .Invalid_Options
	}
	if d.params.predictor <= 1 {
		// Pass-through mode with budget check.
		for written < len(dst) {
			if d.done {
				return written, true, .None
			}
			rem := budget_remaining(&d.budget)
			if rem == 0 {
				probe: [1]u8
				rn, rerr := io.read(d.src, probe[:])
				if rn > 0 {
					return written, false, .Output_Budget_Exceeded
				}
				if rerr == .EOF {
					d.done = true
					return written, true, .None
				}
				return written, false, .IO_Error
			}
			want := min(len(dst) - written, rem)
			rn, rerr := io.read(d.src, dst[written:written + want])
			if rn > 0 {
				budget_consume(&d.budget, rn) or_return
				written += rn
			}
			if rerr == .EOF {
				d.done = true
				return written, true, .None
			}
			if rerr != nil {
				return written, false, .IO_Error
			}
			if rn == 0 {
				break
			}
		}
		return written, d.done, .None
	}

	for written < len(dst) {
		if d.emit_ready {
			row_data := d.raw_buf[1:] if d.is_png else d.raw_buf[:]
			take := min(len(dst) - written, d.row_bytes - d.emit_pos)
			copy(dst[written:], row_data[d.emit_pos:d.emit_pos + take])
			written += take
			d.emit_pos += take
			if d.emit_pos >= d.row_bytes {
				copy(d.prev_row, row_data)
				d.emit_ready = false
				d.emit_pos = 0
				d.raw_filled = 0
			}
			continue
		}
		if d.done {
			return written, true, .None
		}

		if !d.buffers_ok {
			// Probe at least 1 byte before allocating row buffers so an empty 0-byte stream with
			// giant Columns and max_output_bytes == 0 or > 0 doesn't unnecessarily fail or allocate.
			first_byte: [1]u8
			rn, rerr := io.read(d.src, first_byte[:])
			if rn == 0 {
				if rerr == .EOF {
					d.done = true
					return written, true, .None
				}
				if rerr != nil {
					return written, false, .IO_Error
				}
				return written, false, .IO_Error
			}
			_predictor_ensure_buffers(d) or_return
			d.raw_buf[0] = first_byte[0]
			d.raw_filled = 1
		}

		for d.raw_filled < d.raw_row_len {
			rn, rerr := io.read(d.src, d.raw_buf[d.raw_filled:])
			if rn > 0 {
				d.raw_filled += rn
			}
			if d.raw_filled == d.raw_row_len {
				break
			}
			if rerr == .EOF {
				if d.raw_filled == 0 {
					d.done = true
					return written, true, .None
				}
				return written, false, .Truncated_Input
			}
			if rerr != nil {
				return written, false, .IO_Error
			}
			if rn == 0 {
				return written, false, .IO_Error
			}
		}

		if berr := budget_consume(&d.budget, d.row_bytes); berr != .None {
			return written, false, berr
		}

		if d.is_png {
			_unfilter_png_row(d.raw_buf[1:], d.prev_row, d.raw_buf[0], d.bpp_bytes) or_return
		} else {
			_unfilter_tiff2_row(d.raw_buf[:], d.params.columns, d.params.colors, d.params.bits_per_component)
		}
		d.emit_ready = true
		d.emit_pos = 0
	}

	if d.done && !d.emit_ready {
		return written, true, .None
	}
	return written, false, .None
}

// Standalone buffer unfilter helper (processes full buffer in-place or to output slice).
unfilter_png_rows :: proc(
	dst: []u8,
	src: []u8,
	columns: int,
	colors := 1,
	bits_per_component := 8,
) -> (written: int, err: Error) {
	p := Predictor_Params{
		predictor          = 15,
		colors             = colors,
		bits_per_component = bits_per_component,
		columns            = columns,
	}
	_validate_predictor_params(p) or_return
	row_bytes, bpp_bytes, ok := _predictor_row_bytes(p)
	if !ok || row_bytes <= 0 {
		return 0, .Invalid_Predictor
	}
	raw_stride := row_bytes + 1
	if len(src) == 0 {
		return 0, .None
	}
	if len(src) % raw_stride != 0 {
		return 0, .Truncated_Input
	}
	rows := len(src) / raw_stride
	need_out, ok_mul := checked_mul_int(rows, row_bytes)
	if !ok_mul || len(dst) < need_out {
		return 0, .Output_Budget_Exceeded
	}
	prev_row, aerr := make([]u8, row_bytes)
	if aerr != nil {
		return 0, .Allocation_Failed
	}
	defer delete(prev_row)

	for r in 0 ..< rows {
		in_row := src[r * raw_stride:]
		out_row := dst[r * row_bytes:][:row_bytes]
		copy(out_row, in_row[1:1 + row_bytes])
		_unfilter_png_row(out_row, prev_row, in_row[0], bpp_bytes) or_return
		copy(prev_row, out_row)
	}
	return need_out, .None
}

// ============================================================================
// SIMD-Accelerated PNG Row Unfilters (None / Sub / Up / Average / Paeth)
// ============================================================================

@(private)
_unfilter_png_row :: proc(curr, prev: []u8, filter_byte: u8, bpp: int) -> Error {
	switch filter_byte {
	case 0: // None
		return .None
	case 1: // Sub
		_png_sub_simd(curr, bpp)
		return .None
	case 2: // Up
		_png_up_simd(curr, prev)
		return .None
	case 3: // Average
		_png_avg_simd(curr, prev, bpp)
		return .None
	case 4: // Paeth
		_png_paeth_simd(curr, prev, bpp)
		return .None
	}
	return .Invalid_Predictor_Filter
}

@(private)
_png_sub_simd :: proc(curr: []u8, bpp: int) {
	n := len(curr)
	i := 0
	switch bpp {
	case 1:
		carry := simd.u8x16(0)
		for ; i + 16 <= n; i += 16 {
			v := simd.from_slice(simd.u8x16, curr[i:i + 16])
			v = simd.add(v, simd.lanes_shift_right(v, 1))
			v = simd.add(v, simd.lanes_shift_right(v, 2))
			v = simd.add(v, simd.lanes_shift_right(v, 4))
			v = simd.add(v, simd.lanes_shift_right(v, 8))
			v = simd.add(v, carry)
			arr := simd.to_array(v)
			copy(curr[i:i + 16], arr[:])
			carry = simd.u8x16(arr[15])
		}
	case 2:
		carry := simd.u8x16(0)
		for ; i + 16 <= n; i += 16 {
			v := simd.from_slice(simd.u8x16, curr[i:i + 16])
			v = simd.add(v, simd.lanes_shift_right(v, 2))
			v = simd.add(v, simd.lanes_shift_right(v, 4))
			v = simd.add(v, simd.lanes_shift_right(v, 8))
			v = simd.add(v, carry)
			arr := simd.to_array(v)
			copy(curr[i:i + 16], arr[:])
			carry = simd.swizzle(v, 14, 15, 14, 15, 14, 15, 14, 15, 14, 15, 14, 15, 14, 15, 14, 15)
		}
	case 3:
		carry := simd.u8x16(0)
		for ; i + 16 <= n; i += 12 {
			v := simd.from_slice(simd.u8x16, curr[i:i + 16])
			v = simd.add(v, simd.lanes_shift_right(v, 3))
			v = simd.add(v, simd.lanes_shift_right(v, 6))
			v = simd.add(v, carry)
			arr := simd.to_array(v)
			copy(curr[i:i + 12], arr[:12])
			carry = simd.swizzle(v, 9, 10, 11, 9, 10, 11, 9, 10, 11, 9, 10, 11, 9, 10, 11, 9)
		}
	case 4:
		carry := simd.u8x16(0)
		for ; i + 16 <= n; i += 16 {
			v := simd.from_slice(simd.u8x16, curr[i:i + 16])
			v = simd.add(v, simd.lanes_shift_right(v, 4))
			v = simd.add(v, simd.lanes_shift_right(v, 8))
			v = simd.add(v, carry)
			arr := simd.to_array(v)
			copy(curr[i:i + 16], arr[:])
			carry = simd.swizzle(v, 12, 13, 14, 15, 12, 13, 14, 15, 12, 13, 14, 15, 12, 13, 14, 15)
		}
	}
	for k := max(i, bpp); k < n; k += 1 {
		curr[k] += curr[k - bpp]
	}
}

@(private)
_png_up_simd :: proc(curr, prev: []u8) {
	n := len(curr)
	i := 0
	for ; i + 16 <= n; i += 16 {
		c := simd.from_slice(simd.u8x16, curr[i:i + 16])
		p := simd.from_slice(simd.u8x16, prev[i:i + 16])
		arr := simd.to_array(simd.add(c, p))
		copy(curr[i:i + 16], arr[:])
	}
	for ; i < n; i += 1 {
		curr[i] += prev[i]
	}
}

@(private)
_png_avg_simd :: proc(curr, prev: []u8, bpp: int) {
	n := len(curr)
	first := min(bpp, n)
	for i in 0 ..< first {
		curr[i] += prev[i] >> 1
	}
	if first >= n {
		return
	}

	i := bpp
	if bpp == 4 {
		a_vec := #simd[4]u16{u16(curr[0]), u16(curr[1]), u16(curr[2]), u16(curr[3])}
		one := (#simd[4]u16)(1)
		mask := (#simd[4]u16)(0xFF)
		for ; i + 4 <= n; i += 4 {
			b_vec := #simd[4]u16{u16(prev[i]), u16(prev[i + 1]), u16(prev[i + 2]), u16(prev[i + 3])}
			raw := #simd[4]u16{u16(curr[i]), u16(curr[i + 1]), u16(curr[i + 2]), u16(curr[i + 3])}
			pred := simd.shr(simd.add(a_vec, b_vec), one)
			a_vec = simd.bit_and(simd.add(raw, pred), mask)
			res := simd.to_array(a_vec)
			curr[i + 0] = u8(res[0])
			curr[i + 1] = u8(res[1])
			curr[i + 2] = u8(res[2])
			curr[i + 3] = u8(res[3])
		}
	} else if bpp == 8 {
		a_vec := simd.u16x8{
			u16(curr[0]), u16(curr[1]), u16(curr[2]), u16(curr[3]),
			u16(curr[4]), u16(curr[5]), u16(curr[6]), u16(curr[7]),
		}
		one := simd.u16x8(1)
		mask := simd.u16x8(0xFF)
		for ; i + 8 <= n; i += 8 {
			b_vec := simd.u16x8{
				u16(prev[i + 0]), u16(prev[i + 1]), u16(prev[i + 2]), u16(prev[i + 3]),
				u16(prev[i + 4]), u16(prev[i + 5]), u16(prev[i + 6]), u16(prev[i + 7]),
			}
			raw := simd.u16x8{
				u16(curr[i + 0]), u16(curr[i + 1]), u16(curr[i + 2]), u16(curr[i + 3]),
				u16(curr[i + 4]), u16(curr[i + 5]), u16(curr[i + 6]), u16(curr[i + 7]),
			}
			pred := simd.shr(simd.add(a_vec, b_vec), one)
			a_vec = simd.bit_and(simd.add(raw, pred), mask)
			res := simd.to_array(a_vec)
			for k in 0 ..< 8 {
				curr[i + k] = u8(res[k])
			}
		}
	} else if bpp == 3 {
		a_vec := #simd[4]u16{u16(curr[0]), u16(curr[1]), u16(curr[2]), 0}
		one := (#simd[4]u16)(1)
		mask := (#simd[4]u16)(0xFF)
		for ; i + 3 <= n; i += 3 {
			b_vec := #simd[4]u16{u16(prev[i]), u16(prev[i + 1]), u16(prev[i + 2]), 0}
			raw := #simd[4]u16{u16(curr[i]), u16(curr[i + 1]), u16(curr[i + 2]), 0}
			pred := simd.shr(simd.add(a_vec, b_vec), one)
			a_vec = simd.bit_and(simd.add(raw, pred), mask)
			res := simd.to_array(a_vec)
			curr[i + 0] = u8(res[0])
			curr[i + 1] = u8(res[1])
			curr[i + 2] = u8(res[2])
		}
	}
	for ; i < n; i += 1 {
		avg := (u16(curr[i - bpp]) + u16(prev[i])) >> 1
		curr[i] += u8(avg)
	}
}

@(private="file")
_paeth_scalar :: #force_inline proc "contextless" (a, b, c: u8) -> u8 {
	aa, bb, cc := i16(a), i16(b), i16(c)
	p := aa + bb - cc
	pa := abs(p - aa)
	pb := abs(p - bb)
	pc := abs(p - cc)
	if pa <= pb && pa <= pc {
		return a
	}
	if pb <= pc {
		return b
	}
	return c
}

@(private)
_png_paeth_simd :: proc(curr, prev: []u8, bpp: int) {
	n := len(curr)
	first := min(bpp, n)
	for i in 0 ..< first {
		curr[i] += prev[i] // a == 0, c == 0 -> Paeth(0, b, 0) == b
	}
	if first >= n {
		return
	}

	i := bpp
	if bpp == 4 {
		a_vec := #simd[4]i16{i16(curr[0]), i16(curr[1]), i16(curr[2]), i16(curr[3])}
		c_vec := #simd[4]i16{i16(prev[0]), i16(prev[1]), i16(prev[2]), i16(prev[3])}
		mask := (#simd[4]i16)(0xFF)
		for ; i + 4 <= n; i += 4 {
			b_vec := #simd[4]i16{i16(prev[i]), i16(prev[i + 1]), i16(prev[i + 2]), i16(prev[i + 3])}
			raw := #simd[4]i16{i16(curr[i]), i16(curr[i + 1]), i16(curr[i + 2]), i16(curr[i + 3])}
			p := simd.sub(simd.add(a_vec, b_vec), c_vec)
			pa := simd.abs(simd.sub(p, a_vec))
			pb := simd.abs(simd.sub(p, b_vec))
			pc := simd.abs(simd.sub(p, c_vec))
			use_a := simd.bit_and(simd.lanes_le(pa, pb), simd.lanes_le(pa, pc))
			use_b := simd.lanes_le(pb, pc)
			pr := simd.select(use_a, a_vec, simd.select(use_b, b_vec, c_vec))
			a_vec = simd.bit_and(simd.add(raw, pr), mask)
			c_vec = b_vec
			res := simd.to_array(a_vec)
			curr[i + 0] = u8(res[0])
			curr[i + 1] = u8(res[1])
			curr[i + 2] = u8(res[2])
			curr[i + 3] = u8(res[3])
		}
	} else if bpp == 8 {
		a_vec := simd.i16x8{
			i16(curr[0]), i16(curr[1]), i16(curr[2]), i16(curr[3]),
			i16(curr[4]), i16(curr[5]), i16(curr[6]), i16(curr[7]),
		}
		c_vec := simd.i16x8{
			i16(prev[0]), i16(prev[1]), i16(prev[2]), i16(prev[3]),
			i16(prev[4]), i16(prev[5]), i16(prev[6]), i16(prev[7]),
		}
		mask := simd.i16x8(0xFF)
		for ; i + 8 <= n; i += 8 {
			b_vec := simd.i16x8{
				i16(prev[i + 0]), i16(prev[i + 1]), i16(prev[i + 2]), i16(prev[i + 3]),
				i16(prev[i + 4]), i16(prev[i + 5]), i16(prev[i + 6]), i16(prev[i + 7]),
			}
			raw := simd.i16x8{
				i16(curr[i + 0]), i16(curr[i + 1]), i16(curr[i + 2]), i16(curr[i + 3]),
				i16(curr[i + 4]), i16(curr[i + 5]), i16(curr[i + 6]), i16(curr[i + 7]),
			}
			p := simd.sub(simd.add(a_vec, b_vec), c_vec)
			pa := simd.abs(simd.sub(p, a_vec))
			pb := simd.abs(simd.sub(p, b_vec))
			pc := simd.abs(simd.sub(p, c_vec))
			use_a := simd.bit_and(simd.lanes_le(pa, pb), simd.lanes_le(pa, pc))
			use_b := simd.lanes_le(pb, pc)
			pr := simd.select(use_a, a_vec, simd.select(use_b, b_vec, c_vec))
			a_vec = simd.bit_and(simd.add(raw, pr), mask)
			c_vec = b_vec
			res := simd.to_array(a_vec)
			for k in 0 ..< 8 {
				curr[i + k] = u8(res[k])
			}
		}
	} else if bpp == 3 {
		a_vec := #simd[4]i16{i16(curr[0]), i16(curr[1]), i16(curr[2]), 0}
		c_vec := #simd[4]i16{i16(prev[0]), i16(prev[1]), i16(prev[2]), 0}
		mask := (#simd[4]i16)(0xFF)
		for ; i + 3 <= n; i += 3 {
			b_vec := #simd[4]i16{i16(prev[i]), i16(prev[i + 1]), i16(prev[i + 2]), 0}
			raw := #simd[4]i16{i16(curr[i]), i16(curr[i + 1]), i16(curr[i + 2]), 0}
			p := simd.sub(simd.add(a_vec, b_vec), c_vec)
			pa := simd.abs(simd.sub(p, a_vec))
			pb := simd.abs(simd.sub(p, b_vec))
			pc := simd.abs(simd.sub(p, c_vec))
			use_a := simd.bit_and(simd.lanes_le(pa, pb), simd.lanes_le(pa, pc))
			use_b := simd.lanes_le(pb, pc)
			pr := simd.select(use_a, a_vec, simd.select(use_b, b_vec, c_vec))
			a_vec = simd.bit_and(simd.add(raw, pr), mask)
			c_vec = b_vec
			res := simd.to_array(a_vec)
			curr[i + 0] = u8(res[0])
			curr[i + 1] = u8(res[1])
			curr[i + 2] = u8(res[2])
		}
	}
	for ; i < n; i += 1 {
		curr[i] += _paeth_scalar(curr[i - bpp], prev[i], prev[i - bpp])
	}
}

// ============================================================================
// TIFF Predictor 2 (Horizontal Differencing)
// ============================================================================

@(private)
_unfilter_tiff2_row :: proc(row: []u8, columns, colors, bpc: int) {
	switch bpc {
	case 8:
		_png_sub_simd(row, colors)
	case 16:
		samples := columns * colors
		for s in colors ..< samples {
			idx := s * 2
			pidx := (s - colors) * 2
			cur := (u16(row[idx]) << 8) | u16(row[idx + 1])
			left := (u16(row[pidx]) << 8) | u16(row[pidx + 1])
			sum := cur + left
			row[idx] = u8(sum >> 8)
			row[idx + 1] = u8(sum)
		}
	case 1, 2, 4:
		samples := columns * colors
		mask := u8((1 << u32(bpc)) - 1)
		samples_per_byte := 8 / bpc
		for s in colors ..< samples {
			prev_s := s - colors
			b_idx := s / samples_per_byte
			b_shift := u32(8 - bpc - (s % samples_per_byte) * bpc)
			p_idx := prev_s / samples_per_byte
			p_shift := u32(8 - bpc - (prev_s % samples_per_byte) * bpc)

			cur_val := (row[b_idx] >> b_shift) & mask
			left_val := (row[p_idx] >> p_shift) & mask
			sum := (cur_val + left_val) & mask
			row[b_idx] = (row[b_idx] &~ (mask << b_shift)) | (sum << b_shift)
		}
	}
}

unfilter_tiff2_rows :: proc(
	dst: []u8,
	src: []u8,
	columns: int,
	colors := 1,
	bits_per_component := 8,
) -> (written: int, err: Error) {
	p := Predictor_Params{
		predictor          = 2,
		colors             = colors,
		bits_per_component = bits_per_component,
		columns            = columns,
	}
	_validate_predictor_params(p) or_return
	row_bytes, _, ok := _predictor_row_bytes(p)
	if !ok || row_bytes <= 0 {
		return 0, .Invalid_Predictor
	}
	if len(src) == 0 {
		return 0, .None
	}
	if len(src) % row_bytes != 0 {
		return 0, .Truncated_Input
	}
	if len(dst) < len(src) {
		return 0, .Output_Budget_Exceeded
	}
	copy(dst, src)
	rows := len(src) / row_bytes
	for r in 0 ..< rows {
		_unfilter_tiff2_row(dst[r * row_bytes:][:row_bytes], columns, colors, bits_per_component)
	}
	return len(src), .None
}

// Keep unused mem import away if not referenced elsewhere:
@(private="file")
_keep_mem :: proc "contextless" (b: []u8) {
	mem.zero_slice(b)
}
