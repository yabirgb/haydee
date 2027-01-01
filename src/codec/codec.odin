// Pure-Odin streaming PDF codec package with strict output byte budgets.
package haydee_codec

import "core:bytes"
import "core:io"

DEFAULT_CHUNK_SIZE       :: 32 * 1024
DEFAULT_MAX_OUTPUT_BYTES :: 64 * 1024 * 1024
MAX_CCITT_COLUMNS        :: 1_000_000
MAX_CCITT_ZERO_RUN       :: 256
MAX_PREDICTOR_ROW_BYTES  :: 64 * 1024 * 1024

Error :: enum {
	None = 0,
	Invalid_Options,
	Invalid_Filter,
	Output_Budget_Exceeded,
	Truncated_Input,
	Invalid_Data,
	Malformed_LZW_Code,
	Corrupt_Deflate_Stream,
	Checksum_Failed,
	Invalid_Predictor,
	Invalid_Predictor_Filter,
	CCITT_Invalid_Code,
	CCITT_Row_Overflow,
	CCITT_Zero_Run_Bomb,
	CCITT_Missing_EOL,
	CCITT_Damaged_Limit_Exceeded,
	JPEG_Error,
	Invalid_ROI,
	JBIG2_Invalid_Header,
	JBIG2_Invalid_Segment,
	JBIG2_Cycle_Or_Bad_Ref,
	JBIG2_Invalid_Data,
	JPX_Invalid_Box,
	JPX_Invalid_Codestream,
	JPX_Unsupported,
	Allocation_Failed,
	IO_Error,
}

Filter_Kind :: enum {
	ASCIIHexDecode,
	ASCII85Decode,
	RunLengthDecode,
	LZWDecode,
	FlateDecode,
	CCITTFaxDecode,
	DCTDecode,
	JBIG2Decode,
	JPXDecode,
}

Flate_Format :: enum {
	Zlib,
	Raw,
}

Predictor_Kind :: enum int {
	None        = 1,
	TIFF2       = 2,
	PNG_None    = 10,
	PNG_Sub     = 11,
	PNG_Up      = 12,
	PNG_Average = 13,
	PNG_Paeth   = 14,
	PNG_Optimum = 15,
}

Predictor_Params :: struct {
	predictor:          int,
	colors:             int,
	bits_per_component: int,
	columns:            int,
}

LZW_Params :: struct {
	early_change: int,
	predictor:    Predictor_Params,
}

Flate_Params :: struct {
	format:          Flate_Format,
	predictor:       Predictor_Params,
	ignore_checksum: bool,
}

CCITT_Params :: struct {
	k:                         int,
	end_of_line:               bool,
	encoded_byte_align:        bool,
	columns:                   int,
	rows:                      int,
	end_of_block:              bool,
	black_is_1:                bool,
	damaged_rows_before_error: int,
}

DCT_Params :: struct {
	color_transform:         Maybe(int),
	expand_grayscale_to_rgb: bool,
	expand_12bit_to_16:      bool,
	strict_eoi:              bool,
}

JBIG2_Params :: struct {
	globals:         []u8,
	invert_polarity: bool, // PDF default: 0=black, 1=white (inverts raw JBIG2 0=white, 1=black)
}

JPX_Params :: struct {
	discard_levels: int, // 0 = full res, k = downscale by 2^k via omitting high-res DWT levels
}

Decode_Params :: struct {
	allow_missing_eod: bool,
	lzw:               LZW_Params,
	flate:             Flate_Params,
	ccitt:             CCITT_Params,
	dct:               DCT_Params,
	jbig2:             JBIG2_Params,
	jpx:               JPX_Params,
}

Filter_Spec :: struct {
	kind:             Filter_Kind,
	params:           Decode_Params,
	max_output_bytes: int, // Optional per-stage cap; negative uses pipeline default.
}

Stream_Read_Proc    :: #type proc(ctx: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error)
Stream_Destroy_Proc :: #type proc(ctx: rawptr)

Codec_Stream :: struct {
	data:         rawptr,
	read_proc:    Stream_Read_Proc,
	destroy_proc: Stream_Destroy_Proc,
	last_err:     Error,
}

Output_Budget :: struct {
	written: int,
	limit:   int,
}

DEFAULT_PREDICTOR_PARAMS :: Predictor_Params{
	predictor          = 1,
	colors             = 1,
	bits_per_component = 8,
	columns            = 1,
}

DEFAULT_LZW_PARAMS :: LZW_Params{
	early_change = 1,
	predictor    = DEFAULT_PREDICTOR_PARAMS,
}

DEFAULT_FLATE_PARAMS :: Flate_Params{
	format    = .Zlib,
	predictor = DEFAULT_PREDICTOR_PARAMS,
}

DEFAULT_CCITT_PARAMS :: CCITT_Params{
	k            = 0,
	columns      = 1728,
	rows         = 0,
	end_of_block = true,
}

DEFAULT_DCT_PARAMS :: DCT_Params{}

DEFAULT_JBIG2_PARAMS :: JBIG2_Params{
	invert_polarity = true,
}

DEFAULT_JPX_PARAMS :: JPX_Params{}

DEFAULT_DECODE_PARAMS :: Decode_Params{
	lzw   = DEFAULT_LZW_PARAMS,
	flate = DEFAULT_FLATE_PARAMS,
	ccitt = DEFAULT_CCITT_PARAMS,
	dct   = DEFAULT_DCT_PARAMS,
	jbig2 = DEFAULT_JBIG2_PARAMS,
	jpx   = DEFAULT_JPX_PARAMS,
}

default_predictor_params :: proc "contextless" () -> Predictor_Params {
	return DEFAULT_PREDICTOR_PARAMS
}

default_lzw_params :: proc "contextless" () -> LZW_Params {
	return DEFAULT_LZW_PARAMS
}

default_flate_params :: proc "contextless" () -> Flate_Params {
	return DEFAULT_FLATE_PARAMS
}

default_ccitt_params :: proc "contextless" () -> CCITT_Params {
	return DEFAULT_CCITT_PARAMS
}

default_dct_params :: proc "contextless" () -> DCT_Params {
	return DEFAULT_DCT_PARAMS
}

default_jbig2_params :: proc "contextless" () -> JBIG2_Params {
	return DEFAULT_JBIG2_PARAMS
}

default_jpx_params :: proc "contextless" () -> JPX_Params {
	return DEFAULT_JPX_PARAMS
}

default_decode_params :: proc "contextless" () -> Decode_Params {
	return DEFAULT_DECODE_PARAMS
}

// Checked non-negative integer helpers to prevent integer overflow on hostile sizes.
checked_add_int :: #force_inline proc "contextless" (a, b: int) -> (res: int, ok: bool) {
	if a < 0 || b < 0 || a > max(int) - b {
		return 0, false
	}
	return a + b, true
}

checked_mul_int :: #force_inline proc "contextless" (a, b: int) -> (res: int, ok: bool) {
	if a < 0 || b < 0 {
		return 0, false
	}
	if a == 0 || b == 0 {
		return 0, true
	}
	if a > max(int) / b {
		return 0, false
	}
	return a * b, true
}

budget_init :: proc "contextless" (max_output_bytes: int) -> (b: Output_Budget, err: Error) {
	if max_output_bytes < 0 {
		return {}, .Invalid_Options
	}
	return Output_Budget{limit = max_output_bytes}, nil
}

budget_remaining :: #force_inline proc "contextless" (b: ^Output_Budget) -> int {
	if b.written >= b.limit {
		return 0
	}
	return b.limit - b.written
}

budget_consume :: #force_inline proc "contextless" (b: ^Output_Budget, count: int) -> Error {
	if count < 0 || count > b.limit - b.written {
		return .Output_Budget_Exceeded
	}
	b.written += count
	return nil
}

codec_stream_read :: proc(cs: ^Codec_Stream, dst: []u8) -> (n: int, eof: bool, err: Error) {
	if cs == nil || cs.read_proc == nil {
		return 0, true, .Invalid_Options
	}
	if cs.last_err != .None {
		return 0, false, cs.last_err
	}
	n, eof, err = cs.read_proc(cs.data, dst)
	if err != .None {
		cs.last_err = err
	}
	return
}

codec_stream_destroy :: proc(cs: ^Codec_Stream) {
	if cs == nil {
		return
	}
	if cs.destroy_proc != nil && cs.data != nil {
		cs.destroy_proc(cs.data)
	}
	cs^ = {}
}

// Adapts a Codec_Stream as an io.Reader so downstream filters (e.g., Flate) can pull from upstream filters.
codec_stream_as_io_reader :: proc(cs: ^Codec_Stream) -> io.Stream {
	return io.Stream{
		procedure = _codec_io_proc,
		data      = cs,
	}
}

@(private="file")
_codec_io_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	cs := (^Codec_Stream)(stream_data)
	#partial switch mode {
	case .Read:
		if cs == nil {
			return 0, .Unsupported
		}
		if len(p) == 0 {
			return 0, nil
		}
		got, eof, cerr := codec_stream_read(cs, p)
		if cerr != .None {
			return i64(got), .Unknown
		}
		if eof && got == 0 {
			return 0, .EOF
		}
		return i64(got), nil
	case .Query:
		return io.query_utility({.Read})
	}
	return 0, .Unsupported
}

// Drains any Codec_Stream into a bounded newly allocated byte slice.
decode_stream_to_bytes :: proc(
	cs: ^Codec_Stream,
	max_output_bytes: int,
	initial_hint := 256,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if max_output_bytes < 0 {
		return nil, .Invalid_Options
	}
	reserve_len := min(max_output_bytes, min(max(initial_hint, 64), 64 * 1024))
	buf, alloc_err := make([dynamic]u8, 0, reserve_len, allocator)
	if alloc_err != nil {
		return nil, .Allocation_Failed
	}
	defer if err != .None {
		delete(buf)
	}

	scratch: [DEFAULT_CHUNK_SIZE]u8
	for {
		n, eof, rerr := codec_stream_read(cs, scratch[:])
		if n > 0 {
			if n > max_output_bytes - len(buf) {
				return nil, .Output_Budget_Exceeded
			}
			if _, append_err := append(&buf, ..scratch[:n]); append_err != nil {
				return nil, .Allocation_Failed
			}
		}
		if rerr != .None {
			return nil, rerr
		}
		if eof {
			break
		}
	}
	return buf[:], .None
}

// Streams any Codec_Stream directly into an io.Writer with O(chunk_size) memory.
decode_stream_to_writer :: proc(
	cs: ^Codec_Stream,
	w: io.Writer,
	max_output_bytes: int,
) -> (written: int, err: Error) {
	if max_output_bytes < 0 {
		return 0, .Invalid_Options
	}
	scratch: [DEFAULT_CHUNK_SIZE]u8
	for {
		n, eof, rerr := codec_stream_read(cs, scratch[:])
		if n > 0 {
			if n > max_output_bytes - written {
				return written, .Output_Budget_Exceeded
			}
			if _, werr := io.write_full(w, scratch[:n]); werr != nil {
				return written, .IO_Error
			}
			written += n
		}
		if rerr != .None {
			return written, rerr
		}
		if eof {
			break
		}
	}
	return written, .None
}

// Decodes a single PDF filter from a byte slice with explicit max_output_bytes budget.
decode_filter :: proc(
	kind: Filter_Kind,
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_DECODE_PARAMS,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if max_output_bytes < 0 {
		return nil, .Invalid_Options
	}
	if kind == .DCTDecode {
		res, derr := decode_dct(src, max_output_bytes, params.dct, allocator)
		if derr != .None {
			return nil, derr
		}
		return res.pixels, .None
	}
	if kind == .JBIG2Decode {
		return decode_jbig2(src, max_output_bytes, params.jbig2, allocator)
	}
	if kind == .JPXDecode {
		res, jerr := decode_jpx(src, max_output_bytes, params.jpx, allocator)
		if jerr != .None {
			return nil, jerr
		}
		delete(res.icc_profile, allocator)
		return res.pixels, .None
	}

	br: bytes.Reader
	reader := bytes.reader_init(&br, src)

	switch kind {
	case .ASCIIHexDecode:
		d: ASCII_Hex_Decoder
		ascii_hex_init(&d, reader, max_output_bytes, params.allow_missing_eod) or_return
		cs := ascii_hex_stream(&d)
		defer codec_stream_destroy(&cs)
		return decode_stream_to_bytes(&cs, max_output_bytes, len(src) / 2, allocator)
	case .ASCII85Decode:
		d: ASCII_85_Decoder
		ascii_85_init(&d, reader, max_output_bytes, params.allow_missing_eod) or_return
		cs := ascii_85_stream(&d)
		defer codec_stream_destroy(&cs)
		return decode_stream_to_bytes(&cs, max_output_bytes, len(src), allocator)
	case .RunLengthDecode:
		d: Run_Length_Decoder
		run_length_init(&d, reader, max_output_bytes, params.allow_missing_eod) or_return
		cs := run_length_stream(&d)
		defer codec_stream_destroy(&cs)
		return decode_stream_to_bytes(&cs, max_output_bytes, len(src), allocator)
	case .LZWDecode:
		return decode_lzw(src, max_output_bytes, params.lzw, params.allow_missing_eod, allocator)
	case .FlateDecode:
		return decode_flate(src, max_output_bytes, params.flate, allocator)
	case .CCITTFaxDecode:
		return decode_ccitt(src, max_output_bytes, params.ccitt, allocator)
	case .DCTDecode, .JBIG2Decode, .JPXDecode:
		unreachable()
	}
	return nil, .Invalid_Filter
}

// Decodes an ordered PDF filter pipeline end-to-end with bounded memory and explicit budget.
decode_pipeline :: proc(
	filters: []Filter_Spec,
	src: []u8,
	max_output_bytes: int,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if max_output_bytes < 0 {
		return nil, .Invalid_Options
	}
	if len(filters) == 0 {
		if len(src) > max_output_bytes {
			return nil, .Output_Budget_Exceeded
		}
		dup, aerr := make([]u8, len(src), allocator)
		if aerr != nil {
			return nil, .Allocation_Failed
		}
		copy(dup, src)
		return dup, .None
	}
	if len(filters) == 1 {
		limit := filters[0].max_output_bytes if filters[0].max_output_bytes >= 0 else max_output_bytes
		limit = min(limit, max_output_bytes)
		return decode_filter(filters[0].kind, src, limit, filters[0].params, allocator)
	}

	// Stream through chained stages without materializing intermediate buffers unless terminal image codec.
	for i in 0 ..< len(filters) - 1 {
		if filters[i].kind == .DCTDecode || filters[i].kind == .JBIG2Decode || filters[i].kind == .JPXDecode {
			return nil, .Invalid_Filter
		}
	}

	Stage :: struct {
		kind:      Filter_Kind,
		cs:        Codec_Stream,
		pred_cs:   Codec_Stream,
		has_pred:  bool,
		ahex:      ASCII_Hex_Decoder,
		a85:       ASCII_85_Decoder,
		rle:       Run_Length_Decoder,
		lzw:       LZW_Decoder,
		flate:     Flate_Decoder,
		ccitt:     CCITT_Decoder,
		pred:      Predictor_Decoder,
	}

	stages, serr := make([]Stage, len(filters), allocator)
	if serr != nil {
		return nil, .Allocation_Failed
	}
	defer {
		for idx := len(stages) - 1; idx >= 0; idx -= 1 {
			if stages[idx].has_pred {
				codec_stream_destroy(&stages[idx].pred_cs)
			}
			codec_stream_destroy(&stages[idx].cs)
		}
		delete(stages, allocator)
	}

	br: bytes.Reader
	cur_reader := bytes.reader_init(&br, src)

	last_kind := filters[len(filters) - 1].kind
	terminal_image := last_kind == .DCTDecode || last_kind == .JBIG2Decode || last_kind == .JPXDecode
	stream_count := len(filters) - 1 if terminal_image else len(filters)

	for i in 0 ..< stream_count {
		spec := filters[i]
		stage_limit: int
		if spec.max_output_bytes >= 0 {
			stage_limit = spec.max_output_bytes
			if i == stream_count - 1 && !terminal_image {
				stage_limit = min(stage_limit, max_output_bytes)
			}
		} else if i == stream_count - 1 && !terminal_image {
			stage_limit = max_output_bytes
		} else if terminal_image {
			stage_limit = max(max_output_bytes, 1024 * 1024)
		} else {
			// Allow framing/incompressible expansion overhead on intermediate stages while capping bombs.
			half := max_output_bytes / 2
			extra, ok_add := checked_add_int(max_output_bytes, half + 64 * 1024)
			stage_limit = extra if ok_add else max(int)
		}
		st := &stages[i]
		st.kind = spec.kind

		switch spec.kind {
		case .ASCIIHexDecode:
			ascii_hex_init(&st.ahex, cur_reader, stage_limit, spec.params.allow_missing_eod) or_return
			st.cs = ascii_hex_stream(&st.ahex)
		case .ASCII85Decode:
			ascii_85_init(&st.a85, cur_reader, stage_limit, spec.params.allow_missing_eod) or_return
			st.cs = ascii_85_stream(&st.a85)
		case .RunLengthDecode:
			run_length_init(&st.rle, cur_reader, stage_limit, spec.params.allow_missing_eod) or_return
			st.cs = run_length_stream(&st.rle)
		case .LZWDecode:
			pred_p := _normalized_predictor(spec.params.lzw.predictor)
			raw_limit := stage_limit
			if pred_p.predictor > 1 {
				raw_limit = _predictor_raw_budget(stage_limit, pred_p) or_return
			}
			lzw_init(&st.lzw, cur_reader, raw_limit, spec.params.lzw.early_change, spec.params.allow_missing_eod) or_return
			st.cs = lzw_stream(&st.lzw)
			if pred_p.predictor > 1 {
				predictor_init(&st.pred, codec_stream_as_io_reader(&st.cs), pred_p, stage_limit, allocator) or_return
				st.pred_cs = predictor_stream(&st.pred)
				st.has_pred = true
			}
		case .FlateDecode:
			pred_p := _normalized_predictor(spec.params.flate.predictor)
			raw_limit := stage_limit
			if pred_p.predictor > 1 {
				raw_limit = _predictor_raw_budget(stage_limit, pred_p) or_return
			}
			if ferr := flate_init(&st.flate, cur_reader, raw_limit, spec.params.flate.format, allocator, spec.params.flate.ignore_checksum); ferr != .None {
				for j in 0 ..< i {
					if stages[j].cs.last_err != .None {
						return nil, stages[j].cs.last_err
					}
					if stages[j].has_pred && stages[j].pred_cs.last_err != .None {
						return nil, stages[j].pred_cs.last_err
					}
				}
				return nil, ferr
			}
			st.cs = flate_stream(&st.flate)
			if pred_p.predictor > 1 {
				predictor_init(&st.pred, codec_stream_as_io_reader(&st.cs), pred_p, stage_limit, allocator) or_return
				st.pred_cs = predictor_stream(&st.pred)
				st.has_pred = true
			}
		case .CCITTFaxDecode:
			ccitt_init(&st.ccitt, cur_reader, stage_limit, spec.params.ccitt, allocator) or_return
			st.cs = ccitt_stream(&st.ccitt)
		case .DCTDecode, .JBIG2Decode, .JPXDecode:
			return nil, .Invalid_Filter
		}

		active_cs := &st.pred_cs if st.has_pred else &st.cs
		cur_reader = codec_stream_as_io_reader(active_cs)
	}

	if terminal_image {
		last_pre := &stages[stream_count - 1]
		active_cs := &last_pre.pred_cs if last_pre.has_pred else &last_pre.cs
		pre_limit := filters[stream_count - 1].max_output_bytes
		if pre_limit < 0 {
			pre_limit = max(max_output_bytes, 1024 * 1024)
		}
		img_bytes := decode_stream_to_bytes(active_cs, pre_limit, 4096, allocator) or_return
		defer delete(img_bytes, allocator)

		// Propagate root error from earlier stages if any occurred before EOF.
		for i in 0 ..< stream_count {
			if stages[i].cs.last_err != .None {
				return nil, stages[i].cs.last_err
			}
			if stages[i].has_pred && stages[i].pred_cs.last_err != .None {
				return nil, stages[i].pred_cs.last_err
			}
		}

		term_spec := filters[len(filters) - 1]
		term_limit := term_spec.max_output_bytes if term_spec.max_output_bytes >= 0 else max_output_bytes
		term_limit = min(term_limit, max_output_bytes)
		#partial switch last_kind {
		case .DCTDecode:
			res, derr := decode_dct(img_bytes, term_limit, term_spec.params.dct, allocator)
			if derr != .None {
				return nil, derr
			}
			return res.pixels, .None
		case .JBIG2Decode:
			return decode_jbig2(img_bytes, term_limit, term_spec.params.jbig2, allocator)
		case .JPXDecode:
			res, jerr := decode_jpx(img_bytes, term_limit, term_spec.params.jpx, allocator)
			if jerr != .None {
				return nil, jerr
			}
			delete(res.icc_profile, allocator)
			return res.pixels, .None
		}
		return nil, .Invalid_Filter
	}

	last_st := &stages[stream_count - 1]
	active_cs := &last_st.pred_cs if last_st.has_pred else &last_st.cs
	out, err = decode_stream_to_bytes(active_cs, max_output_bytes, len(src), allocator)
	if err != .None {
		// Prefer earliest root stage error when wrapped through io.Reader as .IO_Error.
		for i in 0 ..< stream_count {
			if stages[i].cs.last_err != .None {
				return nil, stages[i].cs.last_err
			}
			if stages[i].has_pred && stages[i].pred_cs.last_err != .None {
				return nil, stages[i].pred_cs.last_err
			}
		}
		return nil, err
	}
	return out, .None
}
