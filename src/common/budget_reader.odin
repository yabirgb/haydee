package haydee_common

import "core:io"

// Guarded stream/slice reader with hard caps on compressed input bytes,
// expanded output bytes, expansion ratio, and lexer tokens (ADR-003).

Budget_Error :: enum u8 {
	None = 0,
	EOF,
	Input_Budget_Exceeded,
	Output_Budget_Exceeded,
	Expansion_Ratio_Exceeded,
	Token_Budget_Exceeded,
	IO_Error,
	Invalid_Argument,
}

Budget_Reader :: struct {
	src_slice:            []byte,
	src_pos:              int,
	src_stream:           io.Reader,
	use_stream:           bool,

	max_input_bytes:      u64, // 0 = unlimited
	max_output_bytes:     u64, // hard byte expansion cap (0 = reject any > 0 emission)
	max_expansion_ratio:  u64, // 0 = disabled
	expansion_slack:      u64,
	max_tokens:           u64, // 0 = unlimited

	input_bytes_read:     u64,
	output_bytes_written: u64,
	tokens_consumed:      u64,
	eof_reached:          bool,
	tripped:              Budget_Error,
}

budget_reader_init_slice :: proc(
	br: ^Budget_Reader,
	data: []byte,
	max_output_bytes: u64,
	max_input_bytes: u64 = 0,
	max_tokens: u64 = 0,
	max_expansion_ratio: u64 = 0,
	expansion_slack: u64 = 4096,
) {
	br^ = Budget_Reader{
		src_slice           = data,
		max_input_bytes     = max_input_bytes,
		max_output_bytes    = max_output_bytes,
		max_expansion_ratio = max_expansion_ratio,
		expansion_slack     = expansion_slack,
		max_tokens          = max_tokens,
	}
}

budget_reader_init_stream :: proc(
	br: ^Budget_Reader,
	reader: io.Reader,
	max_output_bytes: u64,
	max_input_bytes: u64 = 0,
	max_tokens: u64 = 0,
	max_expansion_ratio: u64 = 0,
	expansion_slack: u64 = 4096,
) {
	br^ = Budget_Reader{
		src_stream          = reader,
		use_stream          = true,
		max_input_bytes     = max_input_bytes,
		max_output_bytes    = max_output_bytes,
		max_expansion_ratio = max_expansion_ratio,
		expansion_slack     = expansion_slack,
		max_tokens          = max_tokens,
	}
}

@(require_results)
budget_reader_remaining_input :: proc "contextless" (br: ^Budget_Reader) -> u64 {
	if br == nil || br.tripped != .None || br.eof_reached {
		return 0
	}
	slice_rem := u64(len(br.src_slice) - br.src_pos) if !br.use_stream && br.src_pos <= len(br.src_slice) else max(u64)
	if br.max_input_bytes == 0 {
		return slice_rem
	}
	if br.input_bytes_read >= br.max_input_bytes {
		return 0
	}
	cap_rem := br.max_input_bytes - br.input_bytes_read
	return min(slice_rem, cap_rem)
}

@(require_results)
budget_reader_remaining_output :: proc "contextless" (br: ^Budget_Reader) -> u64 {
	if br == nil || br.tripped != .None || br.output_bytes_written >= br.max_output_bytes {
		return 0
	}
	return br.max_output_bytes - br.output_bytes_written
}

@(require_results)
budget_reader_remaining_tokens :: proc "contextless" (br: ^Budget_Reader) -> u64 {
	if br == nil || br.tripped != .None {
		return 0
	}
	if br.max_tokens == 0 {
		return max(u64)
	}
	if br.tokens_consumed >= br.max_tokens {
		return 0
	}
	return br.max_tokens - br.tokens_consumed
}

// Reads raw/compressed input bytes into `dst`, enforcing `max_input_bytes`.
@(require_results)
budget_reader_read :: proc(br: ^Budget_Reader, dst: []byte) -> (n: int, err: Budget_Error) {
	if br == nil {
		return 0, .Invalid_Argument
	}
	if br.tripped != .None {
		return 0, br.tripped
	}
	if len(dst) == 0 {
		return 0, .None
	}

	max_chunk := len(dst)
	if br.max_input_bytes > 0 {
		if br.input_bytes_read >= br.max_input_bytes {
			if br.eof_reached {
				return 0, .EOF
			}
			probe: [1]u8
			pn, perr := _raw_read(br, probe[:])
			if pn > 0 {
				br.tripped = .Input_Budget_Exceeded
				return 0, .Input_Budget_Exceeded
			}
			if perr == .EOF || perr == .None {
				br.eof_reached = true
				return 0, .EOF
			}
			return 0, perr
		}
		rem := br.max_input_bytes - br.input_bytes_read
		if u64(max_chunk) > rem {
			max_chunk = int(rem)
		}
	}

	if br.eof_reached {
		return 0, .EOF
	}

	read_n, raw_err := _raw_read(br, dst[:max_chunk])
	if read_n > 0 {
		next_in, ok := checked_add(br.input_bytes_read, u64(read_n))
		if !ok {
			br.tripped = .Input_Budget_Exceeded
			return 0, .Input_Budget_Exceeded
		}
		br.input_bytes_read = next_in
	}

	if raw_err == .EOF {
		br.eof_reached = true
		if read_n > 0 {
			return read_n, .None
		}
	}
	return read_n, raw_err
}

@(require_results)
budget_reader_read_byte :: proc(br: ^Budget_Reader) -> (b: u8, err: Budget_Error) {
	buf: [1]u8
	n, rerr := budget_reader_read(br, buf[:])
	if n == 1 {
		return buf[0], .None
	}
	return 0, rerr if rerr != .None else .EOF
}

// Peeks the next unread byte without advancing input_bytes_read (slice mode only).
@(require_results)
budget_reader_peek_byte :: proc(br: ^Budget_Reader) -> (b: u8, err: Budget_Error) {
	if br == nil || br.use_stream {
		return 0, .Invalid_Argument
	}
	if br.tripped != .None {
		return 0, br.tripped
	}
	if br.src_pos >= len(br.src_slice) {
		return 0, .EOF
	}
	if br.max_input_bytes > 0 && br.input_bytes_read >= br.max_input_bytes {
		return 0, .Input_Budget_Exceeded
	}
	return br.src_slice[br.src_pos], .None
}

// Accounts `count` expanded output bytes produced by a decoder, enforcing `max_output_bytes`
// and optional `max_expansion_ratio`.
@(require_results)
budget_reader_consume_output :: proc "contextless" (br: ^Budget_Reader, count: u64) -> Budget_Error {
	if br == nil {
		return .Invalid_Argument
	}
	if br.tripped != .None {
		return br.tripped
	}
	if count == 0 {
		return .None
	}

	next_out, add_ok := checked_add(br.output_bytes_written, count)
	if !add_ok || next_out > br.max_output_bytes {
		br.tripped = .Output_Budget_Exceeded
		return .Output_Budget_Exceeded
	}

	if br.max_expansion_ratio > 0 {
		scaled, mul_ok := checked_mul(br.input_bytes_read, br.max_expansion_ratio)
		if mul_ok {
			allowed, slack_ok := checked_add(scaled, br.expansion_slack)
			if slack_ok && next_out > allowed {
				br.tripped = .Expansion_Ratio_Exceeded
				return .Expansion_Ratio_Exceeded
			}
		}
	}

	br.output_bytes_written = next_out
	return .None
}

// Reads bytes directly from an already-expanded source into `dst`, enforcing `max_output_bytes`
// and returning .EOF cleanly if the stream finishes exactly at `max_output_bytes`.
@(require_results)
budget_reader_read_output :: proc(br: ^Budget_Reader, dst: []byte) -> (n: int, err: Budget_Error) {
	if br == nil {
		return 0, .Invalid_Argument
	}
	if br.tripped != .None {
		return 0, br.tripped
	}
	if len(dst) == 0 {
		return 0, .None
	}

	rem := budget_reader_remaining_output(br)
	if rem == 0 {
		if br.eof_reached {
			return 0, .EOF
		}
		probe: [1]u8
		pn, perr := _raw_read(br, probe[:])
		if pn > 0 {
			br.tripped = .Output_Budget_Exceeded
			return 0, .Output_Budget_Exceeded
		}
		if perr == .EOF || perr == .None {
			br.eof_reached = true
			return 0, .EOF
		}
		return 0, perr
	}

	if br.eof_reached {
		return 0, .EOF
	}

	max_chunk := len(dst)
	if u64(max_chunk) > rem {
		max_chunk = int(rem)
	}

	read_n, raw_err := _raw_read(br, dst[:max_chunk])
	if read_n > 0 {
		if cerr := budget_reader_consume_output(br, u64(read_n)); cerr != .None {
			return 0, cerr
		}
	}
	if raw_err == .EOF {
		br.eof_reached = true
		if read_n > 0 {
			return read_n, .None
		}
	}
	return read_n, raw_err
}

// Accounts lexer/parser tokens against `max_tokens` to prevent infinite lexing/nesting loops.
@(require_results)
budget_reader_consume_tokens :: proc "contextless" (br: ^Budget_Reader, count: u64 = 1) -> Budget_Error {
	if br == nil {
		return .Invalid_Argument
	}
	if br.tripped != .None {
		return br.tripped
	}
	if count == 0 || br.max_tokens == 0 {
		return .None
	}
	next_tok, ok := checked_add(br.tokens_consumed, count)
	if !ok || next_tok > br.max_tokens {
		br.tripped = .Token_Budget_Exceeded
		return .Token_Budget_Exceeded
	}
	br.tokens_consumed = next_tok
	return .None
}

// Exposes input reads as a standard core:io.Reader for core:compress/deflate and other streaming consumers.
@(require_results)
budget_reader_to_io_reader :: proc(br: ^Budget_Reader) -> io.Reader {
	return io.Reader{
		procedure = _budget_io_stream_proc,
		data      = br,
	}
}

@(private="file")
_budget_io_stream_proc :: proc(
	stream_data: rawptr,
	mode: io.Stream_Mode,
	p: []byte,
	offset: i64,
	whence: io.Seek_From,
) -> (n: i64, err: io.Error) {
	br := (^Budget_Reader)(stream_data)
	#partial switch mode {
	case .Read:
		rn, rerr := budget_reader_read(br, p)
		switch rerr {
		case .None:
			return i64(rn), nil
		case .EOF:
			return i64(rn), .EOF
		case .Input_Budget_Exceeded, .Output_Budget_Exceeded, .Expansion_Ratio_Exceeded, .Token_Budget_Exceeded:
			return 0, .Short_Buffer
		case .Invalid_Argument, .IO_Error:
			return 0, .Unexpected_EOF
		}
	case .Query:
		return io.query_utility({.Read, .Query})
	}
	return 0, .Unsupported
}

@(private="file")
_raw_read :: proc(br: ^Budget_Reader, dst: []byte) -> (n: int, err: Budget_Error) {
	if !br.use_stream {
		if br.src_pos >= len(br.src_slice) {
			return 0, .EOF
		}
		avail := len(br.src_slice) - br.src_pos
		take := min(len(dst), avail)
		copy(dst[:take], br.src_slice[br.src_pos:br.src_pos+take])
		br.src_pos += take
		if take < len(dst) && br.src_pos >= len(br.src_slice) {
			return take, .EOF
		}
		return take, .None
	}

	rn, io_err := io.read(br.src_stream, dst)
	if io_err == nil {
		return rn, .None
	}
	if io_err == .EOF {
		return rn, .EOF
	}
	return rn, .IO_Error
}
