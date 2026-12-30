// Streaming LZWDecode (ISO 32000-1 §7.4.4.2) with EarlyChange 0/1 and fixed 4096 table.
package haydee_codec

import "core:bytes"
import "core:io"

LZW_TABLE_SIZE :: 4096
LZW_CLEAR_CODE :: 256
LZW_EOD_CODE   :: 257
LZW_FIRST_CODE :: 258

LZW_Decoder :: struct {
	src:               io.Reader,
	budget:            Output_Budget,
	early_change:      int,
	allow_missing_eod: bool,

	// Bit buffer (MSB-first packing).
	bit_buf:           u64,
	bit_count:         u32,
	in_buf:            [4096]u8,
	in_pos:            int,
	in_len:            int,
	src_eof:           bool,

	// Fixed 4096-entry dictionary.
	prefix:            [LZW_TABLE_SIZE]u16,
	suffix:            [LZW_TABLE_SIZE]u8,
	first_byte:        [LZW_TABLE_SIZE]u8,
	str_len:           [LZW_TABLE_SIZE]u16,

	next_code:         u16,
	code_bits:         u32,
	prev_code:         u16,
	has_prev:          bool,
	done:              bool,

	// Pending decoded string buffer for streaming reads of arbitrary sizes.
	out_stack:         [LZW_TABLE_SIZE]u8,
	out_pos:           int,
	out_len:           int,
}

lzw_init :: proc(
	d: ^LZW_Decoder,
	src: io.Reader,
	max_output_bytes: int,
	early_change := 1,
	allow_missing_eod := false,
) -> Error {
	if d == nil || (early_change != 0 && early_change != 1) {
		return .Invalid_Options
	}
	b := budget_init(max_output_bytes) or_return
	d^ = {
		src               = src,
		budget            = b,
		early_change      = early_change,
		allow_missing_eod = allow_missing_eod,
	}
	_lzw_reset_table(d)
	return .None
}

lzw_stream :: proc(d: ^LZW_Decoder) -> Codec_Stream {
	return Codec_Stream{
		data      = d,
		read_proc = _lzw_stream_read,
	}
}

@(private="file")
_lzw_stream_read :: proc(ctx: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	return lzw_read((^LZW_Decoder)(ctx), dst)
}

@(private="file")
_lzw_reset_table :: proc(d: ^LZW_Decoder) {
	for i in 0 ..< 256 {
		d.prefix[i] = 0
		d.suffix[i] = u8(i)
		d.first_byte[i] = u8(i)
		d.str_len[i] = 1
	}
	d.next_code = LZW_FIRST_CODE
	d.code_bits = 9
	d.has_prev = false
	d.prev_code = 0
}

@(private="file")
_lzw_next_code :: proc(d: ^LZW_Decoder) -> (code: u16, eof_reached: bool, err: Error) {
	bits := d.code_bits
	for d.bit_count < bits {
		if d.in_pos >= d.in_len {
			if d.src_eof {
				return 0, true, .None
			}
			rn, rerr := io.read(d.src, d.in_buf[:])
			d.in_pos = 0
			d.in_len = rn
			if rerr == .EOF {
				d.src_eof = true
			} else if rerr != nil {
				return 0, false, .IO_Error
			}
			if rn == 0 && d.src_eof {
				return 0, true, .None
			}
			if rn == 0 {
				return 0, false, .IO_Error
			}
			continue
		}
		b := d.in_buf[d.in_pos]
		d.in_pos += 1
		d.bit_buf = (d.bit_buf << 8) | u64(b)
		d.bit_count += 8
	}

	shift := d.bit_count - bits
	mask := (u64(1) << bits) - 1
	code = u16((d.bit_buf >> shift) & mask)
	d.bit_count = shift
	d.bit_buf &= (u64(1) << shift) - 1 if shift > 0 else 0
	return code, false, .None
}

@(private="file")
_lzw_emit_string :: proc(d: ^LZW_Decoder, code: u16) -> Error {
	if int(code) >= LZW_TABLE_SIZE {
		return .Malformed_LZW_Code
	}
	length := int(d.str_len[code])
	if length <= 0 || length > LZW_TABLE_SIZE {
		return .Malformed_LZW_Code
	}
	budget_consume(&d.budget, length) or_return

	cur := code
	for idx := length - 1; idx >= 0; idx -= 1 {
		d.out_stack[idx] = d.suffix[cur]
		cur = d.prefix[cur]
	}
	d.out_pos = 0
	d.out_len = length
	return .None
}

lzw_read :: proc(d: ^LZW_Decoder, dst: []u8) -> (written: int, eof: bool, err: Error) {
	if d == nil {
		return 0, true, .Invalid_Options
	}

	for written < len(dst) {
		if d.out_pos < d.out_len {
			take := min(len(dst) - written, d.out_len - d.out_pos)
			copy(dst[written:], d.out_stack[d.out_pos:d.out_pos + take])
			written += take
			d.out_pos += take
			continue
		}
		if d.done {
			return written, true, .None
		}

		code, hit_eof, cerr := _lzw_next_code(d)
		if cerr != .None {
			return written, false, cerr
		}
		if hit_eof {
			if !d.allow_missing_eod {
				return written, false, .Truncated_Input
			}
			d.done = true
			return written, true, .None
		}

		if code == LZW_CLEAR_CODE {
			_lzw_reset_table(d)
			continue
		}
		if code == LZW_EOD_CODE {
			d.done = true
			return written, true, .None
		}

		if !d.has_prev {
			// First code after start or CLEAR must be a literal byte (< 256).
			if code >= 256 {
				return written, false, .Malformed_LZW_Code
			}
			_lzw_emit_string(d, code) or_return
			d.prev_code = code
			d.has_prev = true
			continue
		}

		// Valid codes are either already in table (< next_code) or KwKwK (== next_code when table not full).
		if code < d.next_code {
			_lzw_emit_string(d, code) or_return
			if d.next_code < LZW_TABLE_SIZE {
				idx := d.next_code
				d.prefix[idx] = d.prev_code
				d.suffix[idx] = d.first_byte[code]
				d.first_byte[idx] = d.first_byte[d.prev_code]
				d.str_len[idx] = d.str_len[d.prev_code] + 1
				d.next_code += 1
			}
		} else if code == d.next_code && d.next_code < LZW_TABLE_SIZE {
			// KwKwK special case: string is string(prev_code) + first_byte(prev_code).
			idx := d.next_code
			d.prefix[idx] = d.prev_code
			d.suffix[idx] = d.first_byte[d.prev_code]
			d.first_byte[idx] = d.first_byte[d.prev_code]
			d.str_len[idx] = d.str_len[d.prev_code] + 1
			d.next_code += 1
			_lzw_emit_string(d, code) or_return
		} else {
			return written, false, .Malformed_LZW_Code
		}

		d.prev_code = code
		threshold := u16(1 << d.code_bits)
		if d.code_bits < 12 && (d.next_code + u16(d.early_change) >= threshold) {
			d.code_bits += 1
		}
	}

	if d.done && d.out_pos >= d.out_len {
		return written, true, .None
	}
	return written, false, .None
}

decode_lzw :: proc(
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_LZW_PARAMS,
	allow_missing_eod := false,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if max_output_bytes < 0 {
		return nil, .Invalid_Options
	}
	pred_p := _normalized_predictor(params.predictor)
	_validate_predictor_params(pred_p) or_return

	br: bytes.Reader
	reader := bytes.reader_init(&br, src)

	if pred_p.predictor <= 1 {
		d: LZW_Decoder
		lzw_init(&d, reader, max_output_bytes, params.early_change, allow_missing_eod) or_return
		cs := lzw_stream(&d)
		defer codec_stream_destroy(&cs)
		return decode_stream_to_bytes(&cs, max_output_bytes, len(src) * 2, allocator)
	}

	raw_limit := _predictor_raw_budget(max_output_bytes, pred_p) or_return
	d: LZW_Decoder
	lzw_init(&d, reader, raw_limit, params.early_change, allow_missing_eod) or_return
	lzw_cs := lzw_stream(&d)
	defer codec_stream_destroy(&lzw_cs)

	pd: Predictor_Decoder
	predictor_init(&pd, codec_stream_as_io_reader(&lzw_cs), pred_p, max_output_bytes, allocator) or_return
	pred_cs := predictor_stream(&pd)
	defer codec_stream_destroy(&pred_cs)

	out, err = decode_stream_to_bytes(&pred_cs, max_output_bytes, len(src) * 2, allocator)
	if err != .None && lzw_cs.last_err != .None {
		return nil, lzw_cs.last_err
	}
	return out, err
}
