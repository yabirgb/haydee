// Streaming bounds-checked ASCIIHexDecode, ASCII85Decode, and RunLengthDecode codecs.
package haydee_codec

import "core:bytes"
import "core:io"

@(private="file")
_is_pdf_whitespace :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == 0x00 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D || b == 0x20
}

@(private="file")
_hex_nibble :: #force_inline proc "contextless" (b: u8) -> (val: u8, ok: bool) {
	switch b {
	case '0'..='9': return b - '0', true
	case 'a'..='f': return b - 'a' + 10, true
	case 'A'..='F': return b - 'A' + 10, true
	}
	return 0, false
}

// ============================================================================
// ASCIIHexDecode (ISO 32000-1 §7.4.2)
// ============================================================================

ASCII_Hex_Decoder :: struct {
	src:               io.Reader,
	budget:            Output_Budget,
	allow_missing_eod: bool,
	has_high_nibble:   bool,
	high_nibble:       u8,
	done:              bool,
	in_buf:            [4096]u8,
	in_pos:            int,
	in_len:            int,
	src_eof:           bool,
}

ascii_hex_init :: proc(
	d: ^ASCII_Hex_Decoder,
	src: io.Reader,
	max_output_bytes: int,
	allow_missing_eod := false,
) -> Error {
	if d == nil {
		return .Invalid_Options
	}
	b := budget_init(max_output_bytes) or_return
	d^ = {
		src               = src,
		budget            = b,
		allow_missing_eod = allow_missing_eod,
	}
	return .None
}

ascii_hex_stream :: proc(d: ^ASCII_Hex_Decoder) -> Codec_Stream {
	return Codec_Stream{
		data      = d,
		read_proc = _ascii_hex_stream_read,
	}
}

@(private="file")
_ascii_hex_stream_read :: proc(ctx: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	return ascii_hex_read((^ASCII_Hex_Decoder)(ctx), dst)
}

ascii_hex_read :: proc(d: ^ASCII_Hex_Decoder, dst: []u8) -> (written: int, eof: bool, err: Error) {
	if d == nil {
		return 0, true, .Invalid_Options
	}
	if d.done {
		return 0, true, .None
	}

	for written < len(dst) {
		if d.in_pos >= d.in_len {
			if d.src_eof {
				if d.has_high_nibble {
					return written, false, .Truncated_Input
				}
				if !d.allow_missing_eod {
					return written, false, .Truncated_Input
				}
				d.done = true
				return written, true, .None
			}
			rn, rerr := io.read(d.src, d.in_buf[:])
			d.in_pos = 0
			d.in_len = rn
			if rerr == .EOF {
				d.src_eof = true
			} else if rerr != nil {
				return written, false, .IO_Error
			}
			if rn == 0 && !d.src_eof {
				return written, false, .IO_Error
			}
			continue
		}

		b := d.in_buf[d.in_pos]
		d.in_pos += 1

		if _is_pdf_whitespace(b) {
			continue
		}
		if b == '>' {
			if d.has_high_nibble {
				if berr := budget_consume(&d.budget, 1); berr != .None {
					return written, false, berr
				}
				dst[written] = d.high_nibble << 4
				written += 1
				d.has_high_nibble = false
			}
			d.done = true
			return written, true, .None
		}
		nib, ok := _hex_nibble(b)
		if !ok {
			return written, false, .Invalid_Data
		}
		if !d.has_high_nibble {
			d.high_nibble = nib
			d.has_high_nibble = true
		} else {
			if berr := budget_consume(&d.budget, 1); berr != .None {
				return written, false, berr
			}
			dst[written] = (d.high_nibble << 4) | nib
			written += 1
			d.has_high_nibble = false
		}
	}
	return written, false, .None
}

decode_ascii_hex :: proc(
	src: []u8,
	max_output_bytes: int,
	allow_missing_eod := false,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	br: bytes.Reader
	d: ASCII_Hex_Decoder
	ascii_hex_init(&d, bytes.reader_init(&br, src), max_output_bytes, allow_missing_eod) or_return
	cs := ascii_hex_stream(&d)
	return decode_stream_to_bytes(&cs, max_output_bytes, len(src) / 2, allocator)
}

// ============================================================================
// ASCII85Decode (ISO 32000-1 §7.4.3)
// ============================================================================

ASCII_85_Decoder :: struct {
	src:               io.Reader,
	budget:            Output_Budget,
	allow_missing_eod: bool,
	group:             [5]u8,
	group_len:         int,
	saw_tilde:         bool,
	pending:           [4]u8,
	pending_pos:       int,
	pending_len:       int,
	done:              bool,
	in_buf:            [4096]u8,
	in_pos:            int,
	in_len:            int,
	src_eof:           bool,
}

ascii_85_init :: proc(
	d: ^ASCII_85_Decoder,
	src: io.Reader,
	max_output_bytes: int,
	allow_missing_eod := false,
) -> Error {
	if d == nil {
		return .Invalid_Options
	}
	b := budget_init(max_output_bytes) or_return
	d^ = {
		src               = src,
		budget            = b,
		allow_missing_eod = allow_missing_eod,
	}
	return .None
}

ascii_85_stream :: proc(d: ^ASCII_85_Decoder) -> Codec_Stream {
	return Codec_Stream{
		data      = d,
		read_proc = _ascii_85_stream_read,
	}
}

@(private="file")
_ascii_85_stream_read :: proc(ctx: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	return ascii_85_read((^ASCII_85_Decoder)(ctx), dst)
}

@(private="file")
_ascii_85_flush_partial :: proc(d: ^ASCII_85_Decoder) -> Error {
	if d.group_len == 0 {
		return .None
	}
	if d.group_len == 1 {
		return .Invalid_Data
	}
	n_out := d.group_len - 1
	val: u64 = 0
	for i in 0 ..< 5 {
		digit := u64(d.group[i]) if i < d.group_len else 84
		val = val * 85 + digit
	}
	if val > 0xFFFF_FFFF {
		return .Invalid_Data
	}
	budget_consume(&d.budget, n_out) or_return
	word := u32(val)
	d.pending[0] = u8(word >> 24)
	d.pending[1] = u8(word >> 16)
	d.pending[2] = u8(word >> 8)
	d.pending[3] = u8(word)
	d.pending_pos = 0
	d.pending_len = n_out
	d.group_len = 0
	return .None
}

ascii_85_read :: proc(d: ^ASCII_85_Decoder, dst: []u8) -> (written: int, eof: bool, err: Error) {
	if d == nil {
		return 0, true, .Invalid_Options
	}

	for written < len(dst) {
		if d.pending_pos < d.pending_len {
			take := min(len(dst) - written, d.pending_len - d.pending_pos)
			copy(dst[written:], d.pending[d.pending_pos:d.pending_pos + take])
			written += take
			d.pending_pos += take
			continue
		}
		if d.done {
			return written, true, .None
		}

		if d.in_pos >= d.in_len {
			if d.src_eof {
				if d.saw_tilde || !d.allow_missing_eod {
					return written, false, .Truncated_Input
				}
				_ascii_85_flush_partial(d) or_return
				d.done = true
				if d.pending_pos < d.pending_len {
					continue
				}
				return written, true, .None
			}
			rn, rerr := io.read(d.src, d.in_buf[:])
			d.in_pos = 0
			d.in_len = rn
			if rerr == .EOF {
				d.src_eof = true
			} else if rerr != nil {
				return written, false, .IO_Error
			}
			if rn == 0 && !d.src_eof {
				return written, false, .IO_Error
			}
			continue
		}

		b := d.in_buf[d.in_pos]
		d.in_pos += 1

		if d.saw_tilde {
			if b != '>' {
				return written, false, .Invalid_Data
			}
			d.saw_tilde = false
			_ascii_85_flush_partial(d) or_return
			d.done = true
			if d.pending_pos < d.pending_len {
				continue
			}
			return written, true, .None
		}

		if _is_pdf_whitespace(b) {
			continue
		}
		if b == '~' {
			d.saw_tilde = true
			continue
		}
		if b == 'z' {
			if d.group_len != 0 {
				return written, false, .Invalid_Data
			}
			if berr := budget_consume(&d.budget, 4); berr != .None {
				return written, false, berr
			}
			d.pending = {0, 0, 0, 0}
			d.pending_pos = 0
			d.pending_len = 4
			continue
		}
		if b < '!' || b > 'u' {
			return written, false, .Invalid_Data
		}
		d.group[d.group_len] = b - '!'
		d.group_len += 1
		if d.group_len == 5 {
			val: u64 = 0
			for i in 0 ..< 5 {
				val = val * 85 + u64(d.group[i])
			}
			if val > 0xFFFF_FFFF {
				return written, false, .Invalid_Data
			}
			if berr := budget_consume(&d.budget, 4); berr != .None {
				return written, false, berr
			}
			word := u32(val)
			d.pending[0] = u8(word >> 24)
			d.pending[1] = u8(word >> 16)
			d.pending[2] = u8(word >> 8)
			d.pending[3] = u8(word)
			d.pending_pos = 0
			d.pending_len = 4
			d.group_len = 0
		}
	}

	if d.done && d.pending_pos >= d.pending_len {
		return written, true, .None
	}
	return written, false, .None
}

decode_ascii_85 :: proc(
	src: []u8,
	max_output_bytes: int,
	allow_missing_eod := false,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	br: bytes.Reader
	d: ASCII_85_Decoder
	ascii_85_init(&d, bytes.reader_init(&br, src), max_output_bytes, allow_missing_eod) or_return
	cs := ascii_85_stream(&d)
	return decode_stream_to_bytes(&cs, max_output_bytes, len(src), allocator)
}

// ============================================================================
// RunLengthDecode (ISO 32000-1 §7.4.5)
// ============================================================================

@(private="file")
RLE_State :: enum u8 {
	Read_Control,
	Literal_Run,
	Repeat_Need_Byte,
	Repeat_Run,
	Done,
}

Run_Length_Decoder :: struct {
	src:               io.Reader,
	budget:            Output_Budget,
	allow_missing_eod: bool,
	state:             RLE_State,
	run_rem:           int,
	repeat_byte:       u8,
	in_buf:            [4096]u8,
	in_pos:            int,
	in_len:            int,
	src_eof:           bool,
}

run_length_init :: proc(
	d: ^Run_Length_Decoder,
	src: io.Reader,
	max_output_bytes: int,
	allow_missing_eod := false,
) -> Error {
	if d == nil {
		return .Invalid_Options
	}
	b := budget_init(max_output_bytes) or_return
	d^ = {
		src               = src,
		budget            = b,
		allow_missing_eod = allow_missing_eod,
		state             = .Read_Control,
	}
	return .None
}

run_length_stream :: proc(d: ^Run_Length_Decoder) -> Codec_Stream {
	return Codec_Stream{
		data      = d,
		read_proc = _run_length_stream_read,
	}
}

@(private="file")
_run_length_stream_read :: proc(ctx: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	return run_length_read((^Run_Length_Decoder)(ctx), dst)
}

@(private="file")
_rle_fill_input :: proc(d: ^Run_Length_Decoder) -> Error {
	if d.in_pos < d.in_len {
		return .None
	}
	if d.src_eof {
		return .Truncated_Input
	}
	rn, rerr := io.read(d.src, d.in_buf[:])
	d.in_pos = 0
	d.in_len = rn
	if rerr == .EOF {
		d.src_eof = true
	} else if rerr != nil {
		return .IO_Error
	}
	if rn == 0 && !d.src_eof {
		return .IO_Error
	}
	return .None
}

run_length_read :: proc(d: ^Run_Length_Decoder, dst: []u8) -> (written: int, eof: bool, err: Error) {
	if d == nil {
		return 0, true, .Invalid_Options
	}

	for written < len(dst) {
		switch d.state {
		case .Done:
			return written, true, .None
		case .Read_Control:
			if d.in_pos >= d.in_len {
				if d.src_eof {
					if !d.allow_missing_eod {
						return written, false, .Truncated_Input
					}
					d.state = .Done
					return written, true, .None
				}
				_rle_fill_input(d) or_return
				continue
			}
			ctrl := d.in_buf[d.in_pos]
			d.in_pos += 1
			if ctrl == 128 {
				d.state = .Done
				return written, true, .None
			} else if ctrl < 128 {
				run_len := int(ctrl) + 1
				if berr := budget_consume(&d.budget, run_len); berr != .None {
					return written, false, berr
				}
				d.run_rem = run_len
				d.state = .Literal_Run
			} else {
				run_len := 257 - int(ctrl)
				if berr := budget_consume(&d.budget, run_len); berr != .None {
					return written, false, berr
				}
				d.run_rem = run_len
				d.state = .Repeat_Need_Byte
			}
		case .Literal_Run:
			if d.in_pos >= d.in_len {
				_rle_fill_input(d) or_return
				if d.in_pos >= d.in_len {
					return written, false, .Truncated_Input
				}
			}
			avail := min(len(dst) - written, d.run_rem, d.in_len - d.in_pos)
			copy(dst[written:], d.in_buf[d.in_pos:d.in_pos + avail])
			written += avail
			d.in_pos += avail
			d.run_rem -= avail
			if d.run_rem == 0 {
				d.state = .Read_Control
			}
		case .Repeat_Need_Byte:
			if d.in_pos >= d.in_len {
				_rle_fill_input(d) or_return
				if d.in_pos >= d.in_len {
					return written, false, .Truncated_Input
				}
			}
			d.repeat_byte = d.in_buf[d.in_pos]
			d.in_pos += 1
			d.state = .Repeat_Run
		case .Repeat_Run:
			take := min(len(dst) - written, d.run_rem)
			for i in 0 ..< take {
				dst[written + i] = d.repeat_byte
			}
			written += take
			d.run_rem -= take
			if d.run_rem == 0 {
				d.state = .Read_Control
			}
		}
	}
	return written, d.state == .Done, .None
}

decode_run_length :: proc(
	src: []u8,
	max_output_bytes: int,
	allow_missing_eod := false,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	br: bytes.Reader
	d: Run_Length_Decoder
	run_length_init(&d, bytes.reader_init(&br, src), max_output_bytes, allow_missing_eod) or_return
	cs := run_length_stream(&d)
	return decode_stream_to_bytes(&cs, max_output_bytes, len(src), allocator)
}
