// ITU-T T.4 (Group 3 1D/2D) and ITU-T T.6 (Group 4) CCITTFaxDecode (ISO 32000-1 §7.4.6)
// using compact 2-row 1-bit/pixel buffers and guards against giant widths and zero-run bombs.
package haydee_codec

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math/bits"
import "core:mem"

@(private="file")
CCITT_Code_Entry :: struct {
	bits: u16,
	len:  u8,
	run:  u16,
}

// Lookup table entry packed as: (run << 5) | bit_len | flags
@(private="file")
CCITT_SYM_INVALID  :: u32(0)
@(private="file")
CCITT_SYM_EOL      :: u32(1) << 30
@(private="file")
CCITT_SYM_TERM     :: u32(1) << 29
@(private="file")
CCITT_SYM_MAKEUP   :: u32(1) << 28

@(private="file")
CCITT_WHITE_BITS :: 12
@(private="file")
CCITT_BLACK_BITS :: 13

@(private="file")
_ccitt_white_table: [1 << CCITT_WHITE_BITS]u32
@(private="file")
_ccitt_black_table: [1 << CCITT_BLACK_BITS]u32
@(private="file")
_ccitt_tables_ready: bool

@(private="file", rodata)
_ccitt_white_codes := [?]CCITT_Code_Entry{
	// Terminating codes 0..63
	{0b00110101, 8, 0},
	{0b000111,   6, 1},
	{0b0111,     4, 2},
	{0b1000,     4, 3},
	{0b1011,     4, 4},
	{0b1100,     4, 5},
	{0b1110,     4, 6},
	{0b1111,     4, 7},
	{0b10011,    5, 8},
	{0b10100,    5, 9},
	{0b00111,    5, 10},
	{0b01000,    5, 11},
	{0b001000,   6, 12},
	{0b000011,   6, 13},
	{0b110100,   6, 14},
	{0b110101,   6, 15},
	{0b101010,   6, 16},
	{0b101011,   6, 17},
	{0b0100111,  7, 18},
	{0b0001100,  7, 19},
	{0b0001000,  7, 20},
	{0b0010111,  7, 21},
	{0b0000011,  7, 22},
	{0b0000100,  7, 23},
	{0b0101000,  7, 24},
	{0b0101011,  7, 25},
	{0b0010011,  7, 26},
	{0b0100100,  7, 27},
	{0b0011000,  7, 28},
	{0b00000010, 8, 29},
	{0b00000011, 8, 30},
	{0b00011010, 8, 31},
	{0b00011011, 8, 32},
	{0b00010010, 8, 33},
	{0b00010011, 8, 34},
	{0b00010100, 8, 35},
	{0b00010101, 8, 36},
	{0b00010110, 8, 37},
	{0b00010111, 8, 38},
	{0b00101000, 8, 39},
	{0b00101001, 8, 40},
	{0b00101010, 8, 41},
	{0b00101011, 8, 42},
	{0b00101100, 8, 43},
	{0b00101101, 8, 44},
	{0b00000100, 8, 45},
	{0b00000101, 8, 46},
	{0b00001010, 8, 47},
	{0b00001011, 8, 48},
	{0b01010010, 8, 49},
	{0b01010011, 8, 50},
	{0b01010100, 8, 51},
	{0b01010101, 8, 52},
	{0b00100100, 8, 53},
	{0b00100101, 8, 54},
	{0b01011000, 8, 55},
	{0b01011001, 8, 56},
	{0b01011010, 8, 57},
	{0b01011011, 8, 58},
	{0b01001010, 8, 59},
	{0b01001011, 8, 60},
	{0b00110010, 8, 61},
	{0b00110011, 8, 62},
	{0b00110100, 8, 63},
}

@(private="file", rodata)
_ccitt_white_makeup := [?]CCITT_Code_Entry{
	{0b11011,     5, 64},
	{0b10010,     5, 128},
	{0b010111,    6, 192},
	{0b0110111,   7, 256},
	{0b00110110,  8, 320},
	{0b00110111,  8, 384},
	{0b01100100,  8, 448},
	{0b01100101,  8, 512},
	{0b01101000,  8, 576},
	{0b01100111,  8, 640},
	{0b011001100, 9, 704},
	{0b011001101, 9, 768},
	{0b011010010, 9, 832},
	{0b011010011, 9, 896},
	{0b011010100, 9, 960},
	{0b011010101, 9, 1024},
	{0b011010110, 9, 1088},
	{0b011010111, 9, 1152},
	{0b011011000, 9, 1216},
	{0b011011001, 9, 1280},
	{0b011011010, 9, 1344},
	{0b011011011, 9, 1408},
	{0b010011000, 9, 1472},
	{0b010011001, 9, 1536},
	{0b010011010, 9, 1600},
	{0b011000,    6, 1664},
	{0b010011011, 9, 1728},
}

@(private="file", rodata)
_ccitt_black_codes := [?]CCITT_Code_Entry{
	{0b0000110111,   10, 0},
	{0b010,          3,  1},
	{0b11,           2,  2},
	{0b10,           2,  3},
	{0b011,          3,  4},
	{0b0011,         4,  5},
	{0b0010,         4,  6},
	{0b00011,        5,  7},
	{0b000101,       6,  8},
	{0b000100,       6,  9},
	{0b0000100,      7,  10},
	{0b0000101,      7,  11},
	{0b0000111,      7,  12},
	{0b00000100,     8,  13},
	{0b00000111,     8,  14},
	{0b000011000,    9,  15},
	{0b0000010111,   10, 16},
	{0b0000011000,   10, 17},
	{0b0000001000,   10, 18},
	{0b00001100111,  11, 19},
	{0b00001101000,  11, 20},
	{0b00001101100,  11, 21},
	{0b00000110111,  11, 22},
	{0b00000101000,  11, 23},
	{0b00000010111,  11, 24},
	{0b00000011000,  11, 25},
	{0b000011001010, 12, 26},
	{0b000011001011, 12, 27},
	{0b000011001100, 12, 28},
	{0b000011001101, 12, 29},
	{0b000001101000, 12, 30},
	{0b000001101001, 12, 31},
	{0b000001101010, 12, 32},
	{0b000001101011, 12, 33},
	{0b000011010010, 12, 34},
	{0b000011010011, 12, 35},
	{0b000011010100, 12, 36},
	{0b000011010101, 12, 37},
	{0b000011010110, 12, 38},
	{0b000011010111, 12, 39},
	{0b000001101100, 12, 40},
	{0b000001101101, 12, 41},
	{0b000011011010, 12, 42},
	{0b000011011011, 12, 43},
	{0b000001010100, 12, 44},
	{0b000001010101, 12, 45},
	{0b000001010110, 12, 46},
	{0b000001010111, 12, 47},
	{0b000001100100, 12, 48},
	{0b000001100101, 12, 49},
	{0b000001010010, 12, 50},
	{0b000001010011, 12, 51},
	{0b000000100100, 12, 52},
	{0b000000110111, 12, 53},
	{0b000000111000, 12, 54},
	{0b000000100111, 12, 55},
	{0b000000101000, 12, 56},
	{0b000001011000, 12, 57},
	{0b000001011001, 12, 58},
	{0b000000101011, 12, 59},
	{0b000000101100, 12, 60},
	{0b000001011010, 12, 61},
	{0b000001100110, 12, 62},
	{0b000001100111, 12, 63},
}

@(private="file", rodata)
_ccitt_black_makeup := [?]CCITT_Code_Entry{
	{0b0000001111,    10, 64},
	{0b000011001000,  12, 128},
	{0b000011001001,  12, 192},
	{0b000001011011,  12, 256},
	{0b000000110011,  12, 320},
	{0b000000110100,  12, 384},
	{0b000000110101,  12, 448},
	{0b0000001101100, 13, 512},
	{0b0000001101101, 13, 576},
	{0b0000001001010, 13, 640},
	{0b0000001001011, 13, 704},
	{0b0000001001100, 13, 768},
	{0b0000001001101, 13, 832},
	{0b0000001110010, 13, 896},
	{0b0000001110011, 13, 960},
	{0b0000001110100, 13, 1024},
	{0b0000001110101, 13, 1088},
	{0b0000001110110, 13, 1152},
	{0b0000001110111, 13, 1216},
	{0b0000001010010, 13, 1280},
	{0b0000001010011, 13, 1344},
	{0b0000001010100, 13, 1408},
	{0b0000001010101, 13, 1472},
	{0b0000001011010, 13, 1536},
	{0b0000001011011, 13, 1600},
	{0b0000001100100, 13, 1664},
	{0b0000001100101, 13, 1728},
}

@(private="file", rodata)
_ccitt_ext_makeup := [?]CCITT_Code_Entry{
	{0b00000001000,  11, 1792},
	{0b00000001100,  11, 1856},
	{0b00000001101,  11, 1920},
	{0b000000010010, 12, 1984},
	{0b000000010011, 12, 2048},
	{0b000000010100, 12, 2112},
	{0b000000010101, 12, 2176},
	{0b000000010110, 12, 2240},
	{0b000000010111, 12, 2304},
	{0b000000011100, 12, 2368},
	{0b000000011101, 12, 2432},
	{0b000000011110, 12, 2496},
	{0b000000011111, 12, 2560},
}

@(private="file")
_fill_ccitt_table :: proc "contextless" (table: []u32, $TABLE_BITS: u32, entries: []CCITT_Code_Entry, flag: u32) {
	for e in entries {
		shift := TABLE_BITS - u32(e.len)
		base := u32(e.bits) << shift
		count := u32(1) << shift
		val := flag | (u32(e.run) << 5) | u32(e.len)
		for k in u32(0) ..< count {
			table[base + k] = val
		}
	}
}

@(init, private)
_init_ccitt_tables :: proc "contextless" () {
	if _ccitt_tables_ready {
		return
	}
	_fill_ccitt_table(_ccitt_white_table[:], CCITT_WHITE_BITS, _ccitt_white_codes[:], CCITT_SYM_TERM)
	_fill_ccitt_table(_ccitt_white_table[:], CCITT_WHITE_BITS, _ccitt_white_makeup[:], CCITT_SYM_MAKEUP)
	_fill_ccitt_table(_ccitt_white_table[:], CCITT_WHITE_BITS, _ccitt_ext_makeup[:], CCITT_SYM_MAKEUP)
	// Mark 11 leading zero prefix (0b00000000000x) as EOL prefix in 12-bit white table.
	for k in u32(0) ..< 2 {
		_ccitt_white_table[k] = CCITT_SYM_EOL | 11
	}

	_fill_ccitt_table(_ccitt_black_table[:], CCITT_BLACK_BITS, _ccitt_black_codes[:], CCITT_SYM_TERM)
	_fill_ccitt_table(_ccitt_black_table[:], CCITT_BLACK_BITS, _ccitt_black_makeup[:], CCITT_SYM_MAKEUP)
	_fill_ccitt_table(_ccitt_black_table[:], CCITT_BLACK_BITS, _ccitt_ext_makeup[:], CCITT_SYM_MAKEUP)
	// Mark 11 leading zero prefix (0b00000000000xx) as EOL prefix in 13-bit black table.
	for k in u32(0) ..< 4 {
		_ccitt_black_table[k] = CCITT_SYM_EOL | 11
	}
	_ccitt_tables_ready = true
}

@(private="file")
CCITT_Mode :: enum u8 {
	Invalid = 0,
	Pass,
	Horiz,
	V0,
	VR1,
	VR2,
	VR3,
	VL1,
	VL2,
	VL3,
	EOL,
}

CCITT_Decoder :: struct {
	src:           io.Reader,
	params:        CCITT_Params,
	budget:        Output_Budget,
	allocator:     runtime.Allocator,
	row_bytes:     int,

	// 2-row 1-bit/pixel buffers (0 = white, 1 = black internally, MSB-first).
	ref_row:       []u8,
	cur_row:       []u8,
	out_row:       []u8,
	buffers_ok:    bool,

	// Bit reader state (MSB-first).
	bit_buf:       u64,
	bit_count:     u32,
	in_buf:        [4096]u8,
	in_pos:        int,
	in_len:        int,
	src_eof:       bool,

	rows_decoded:         int,
	emit_pos:             int,
	emit_ready:           bool,
	started:              bool,
	done:                 bool,
	eol_already_consumed: bool,
	damaged_streak:       int,
}

ccitt_init :: proc(
	d: ^CCITT_Decoder,
	src: io.Reader,
	max_output_bytes: int,
	params := DEFAULT_CCITT_PARAMS,
	allocator := context.allocator,
) -> Error {
	if d == nil {
		return .Invalid_Options
	}
	_init_ccitt_tables()
	if params.columns <= 0 || params.rows < 0 || params.damaged_rows_before_error < 0 {
		return .Invalid_Options
	}
	if params.columns > MAX_CCITT_COLUMNS {
		return .Output_Budget_Exceeded
	}
	b := budget_init(max_output_bytes) or_return

	padded_cols, ok_add := checked_add_int(params.columns, 7)
	if !ok_add {
		return .Output_Budget_Exceeded
	}
	row_bytes := padded_cols / 8

	// Guard against giant width bombs up front when rows > 0 or row_bytes itself exceeds budget.
	if params.rows > 0 && row_bytes > max_output_bytes {
		return .Output_Budget_Exceeded
	}

	d^ = {
		src       = src,
		params    = params,
		budget    = b,
		allocator = allocator,
		row_bytes = row_bytes,
	}
	return .None
}

ccitt_destroy :: proc(d: ^CCITT_Decoder) {
	if d == nil {
		return
	}
	if d.buffers_ok {
		delete(d.ref_row, d.allocator)
		delete(d.cur_row, d.allocator)
		delete(d.out_row, d.allocator)
	}
	d^ = {}
}

ccitt_stream :: proc(d: ^CCITT_Decoder) -> Codec_Stream {
	return Codec_Stream{
		data         = d,
		read_proc    = _ccitt_stream_read,
		destroy_proc = _ccitt_stream_destroy,
	}
}

@(private="file")
_ccitt_stream_read :: proc(ctx: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error) {
	return ccitt_read((^CCITT_Decoder)(ctx), dst)
}

@(private="file")
_ccitt_stream_destroy :: proc(ctx: rawptr) {
	ccitt_destroy((^CCITT_Decoder)(ctx))
}

@(private="file")
_ccitt_ensure_buffers :: proc(d: ^CCITT_Decoder) -> Error {
	if d.buffers_ok {
		return .None
	}
	if d.row_bytes > d.budget.limit {
		return .Output_Budget_Exceeded
	}
	r1, e1 := make([]u8, d.row_bytes, d.allocator)
	if e1 != nil {
		return .Allocation_Failed
	}
	r2, e2 := make([]u8, d.row_bytes, d.allocator)
	if e2 != nil {
		delete(r1, d.allocator)
		return .Allocation_Failed
	}
	r3, e3 := make([]u8, d.row_bytes, d.allocator)
	if e3 != nil {
		delete(r1, d.allocator)
		delete(r2, d.allocator)
		return .Allocation_Failed
	}
	d.ref_row = r1
	d.cur_row = r2
	d.out_row = r3
	d.buffers_ok = true
	return .None
}

// ============================================================================
// MSB-first Bit Reader + Zero-Run Bomb Guards
// ============================================================================

@(private="file")
_ccitt_fill_bits :: proc(d: ^CCITT_Decoder, min_bits: u32) -> Error {
	for d.bit_count < min_bits {
		if d.in_pos >= d.in_len {
			if d.src_eof {
				return .None
			}
			rn, rerr := io.read(d.src, d.in_buf[:])
			d.in_pos = 0
			d.in_len = rn
			if rerr == .EOF {
				d.src_eof = true
			} else if rerr != nil {
				return .IO_Error
			}
			if rn == 0 && d.src_eof {
				return .None
			}
			if rn == 0 {
				return .IO_Error
			}
			continue
		}
		b := d.in_buf[d.in_pos]
		d.in_pos += 1
		d.bit_buf = (d.bit_buf << 8) | u64(b)
		d.bit_count += 8
	}
	return .None
}

@(private="file")
_ccitt_peek_bits :: #force_inline proc(d: ^CCITT_Decoder, n: u32) -> (val: u32, avail: u32) {
	avail = min(d.bit_count, n)
	if avail == 0 {
		return 0, 0
	}
	// Left-align `avail` bits into `n`-bit field (trailing zeros for short tail at EOF).
	top := u32(d.bit_buf >> (d.bit_count - avail))
	return top << (n - avail), avail
}

@(private="file")
_ccitt_consume_bits :: #force_inline proc(d: ^CCITT_Decoder, n: u32) {
	d.bit_count -= n
	d.bit_buf &= (u64(1) << d.bit_count) - 1 if d.bit_count > 0 else 0
}

@(private="file")
_ccitt_read_bit :: proc(d: ^CCITT_Decoder) -> (bit: u32, ok: bool, err: Error) {
	_ccitt_fill_bits(d, 1) or_return
	if d.bit_count == 0 {
		return 0, false, .None
	}
	bit = u32((d.bit_buf >> (d.bit_count - 1)) & 1)
	_ccitt_consume_bits(d, 1)
	return bit, true, .None
}

@(private="file")
_ccitt_byte_align :: #force_inline proc(d: ^CCITT_Decoder) {
	rem := d.bit_count & 7
	if rem != 0 {
		_ccitt_consume_bits(d, rem)
	}
}

// Consumes optional leading zero fill bits followed by `>= 11` zero bits + `1` (EOL).
// If `require` is false, restores bits if fewer than 11 leading zero bits exist.
@(private="file")
_ccitt_try_consume_eol :: proc(d: ^CCITT_Decoder, require: bool) -> (found: bool, err: Error) {
	_ccitt_fill_bits(d, 24) or_return
	if d.bit_count < 12 {
		if require {
			return false, .Truncated_Input if d.bit_count == 0 else .CCITT_Missing_EOL
		}
		return false, .None
	}

	// Count leading zero bits currently buffered.
	// Since bit_buf holds `bit_count` bits right-aligned, leading zeros in [0..bit_count) are:
	shifted := d.bit_buf << (64 - d.bit_count)
	lz := u32(bits.count_leading_zeros(shifted)) if shifted != 0 else d.bit_count
	if lz < 11 {
		if require {
			return false, .CCITT_Missing_EOL
		}
		return false, .None
	}

	// Consume up to MAX_CCITT_ZERO_RUN zero bits until the terminating '1' bit of EOL.
	zeros := 0
	for {
		_ccitt_fill_bits(d, 16) or_return
		if d.bit_count == 0 {
			return false, .Truncated_Input
		}
		b := u32((d.bit_buf >> (d.bit_count - 1)) & 1)
		_ccitt_consume_bits(d, 1)
		if b == 1 {
			if zeros < 11 {
				return false, .CCITT_Missing_EOL
			}
			return true, .None
		}
		zeros += 1
		if zeros > MAX_CCITT_ZERO_RUN {
			return false, .CCITT_Zero_Run_Bomb
		}
	}
}

// After seeing >= 11 zero bits inside a Huffman lookup, consume remaining zeros + '1' to finish EOL.
@(private="file")
_ccitt_finish_eol_after_zeros :: proc(d: ^CCITT_Decoder) -> Error {
	zeros := 11
	for {
		bit, ok, err := _ccitt_read_bit(d)
		if err != .None {
			return err
		}
		if !ok {
			return .Truncated_Input
		}
		if bit == 1 {
			return .None
		}
		zeros += 1
		if zeros > MAX_CCITT_ZERO_RUN {
			return .CCITT_Zero_Run_Bomb
		}
	}
}

// ============================================================================
// 1-bit/pixel Packed Row Operations (MSB-first, 0 = White, 1 = Black)
// ============================================================================

@(private="file")
_row_get_bit :: #force_inline proc "contextless" (row: []u8, x: int) -> u8 {
	return (row[x >> 3] >> u32(7 - (x & 7))) & 1
}

// Finds first pixel index >= start and < limit whose bit equals target (0 or 1). Returns limit if none.
@(private="file")
_row_find_bit :: proc "contextless" (row: []u8, start, limit: int, target: u8) -> int {
	if start >= limit {
		return limit
	}
	pos := start
	want_byte := u8(0x00) if target == 1 else u8(0xFF) // Skip bytes filled with opposite bit.

	// Handle partial leading byte.
	bit_in_byte := pos & 7
	if bit_in_byte != 0 {
		byte_idx := pos >> 3
		end_in_byte := min(limit, (byte_idx + 1) << 3)
		b := row[byte_idx]
		for pos < end_in_byte {
			if ((b >> u32(7 - (pos & 7))) & 1) == target {
				return pos
			}
			pos += 1
		}
		if pos >= limit {
			return limit
		}
	}

	// Fast byte scan across whole packed bytes.
	byte_idx := pos >> 3
	full_end_byte := limit >> 3
	for byte_idx < full_end_byte && row[byte_idx] == want_byte {
		byte_idx += 1
	}
	pos = byte_idx << 3
	if pos >= limit {
		return limit
	}

	// Locate exact bit in the mismatched or trailing byte.
	for pos < limit {
		b := row[pos >> 3]
		if ((b >> u32(7 - (pos & 7))) & 1) == target {
			return pos
		}
		pos += 1
	}
	return limit
}

// Sets pixels [start ..< end) to BLACK (1) in `cur_row` (which starts zeroed/WHITE).
@(private="file")
_row_paint_black :: proc "contextless" (row: []u8, start, end: int) {
	if start >= end {
		return
	}
	s := start
	e := end
	s_byte := s >> 3
	e_byte := (e - 1) >> 3
	s_bit := u32(s & 7)
	e_bit := u32((e - 1) & 7)

	if s_byte == e_byte {
		mask := (u8(0xFF) >> s_bit) & (u8(0xFF) << (7 - e_bit))
		row[s_byte] |= mask
		return
	}
	row[s_byte] |= u8(0xFF) >> s_bit
	for idx in s_byte + 1 ..< e_byte {
		row[idx] = 0xFF
	}
	row[e_byte] |= u8(0xFF) << (7 - e_bit)
}

@(private="file")
_row_find_b1_b2 :: proc "contextless" (ref_row: []u8, a0, columns: int, cur_color: u8) -> (b1, b2: int) {
	opp := cur_color ~ 1
	pos := max(0, a0 + 1)
	if pos >= columns {
		return columns, columns
	}
	prev_bit: u8 = 0 if a0 < 0 else _row_get_bit(ref_row, a0)
	if prev_bit == opp {
		// Skip current run of opposite color to find a true changing element.
		pos = _row_find_bit(ref_row, pos, columns, cur_color)
	}
	b1 = _row_find_bit(ref_row, pos, columns, opp)
	if b1 >= columns {
		return columns, columns
	}
	b2 = _row_find_bit(ref_row, b1, columns, cur_color)
	return b1, b2
}

// ============================================================================
// 1D & 2D Line Decoders
// ============================================================================

@(private="file")
_ccitt_decode_run :: proc(d: ^CCITT_Decoder, color: u8) -> (run: int, hit_eol: bool, err: Error) {
	table := _ccitt_white_table[:] if color == 0 else _ccitt_black_table[:]
	BITS :: CCITT_WHITE_BITS
	bits_needed := u32(CCITT_WHITE_BITS) if color == 0 else u32(CCITT_BLACK_BITS)
	_ = BITS

	total := 0
	for {
		_ccitt_fill_bits(d, bits_needed) or_return
		if d.bit_count == 0 {
			return 0, false, .Truncated_Input
		}
		idx, avail := _ccitt_peek_bits(d, bits_needed)
		entry := table[idx]
		if entry == CCITT_SYM_INVALID {
			return 0, false, .CCITT_Invalid_Code
		}
		if entry & CCITT_SYM_EOL != 0 {
			if avail < 11 {
				return 0, false, .Truncated_Input
			}
			_ccitt_consume_bits(d, 11)
			_ccitt_finish_eol_after_zeros(d) or_return
			return total, true, .None
		}
		code_len := entry & 0x1F
		if avail < code_len {
			return 0, false, .Truncated_Input
		}
		_ccitt_consume_bits(d, code_len)
		part := int((entry >> 5) & 0xFFFF)
		total_next, ok_add := checked_add_int(total, part)
		if !ok_add || total_next > d.params.columns {
			return 0, false, .CCITT_Row_Overflow
		}
		total = total_next
		if entry & CCITT_SYM_TERM != 0 {
			return total, false, .None
		}
	}
}

@(private="file")
_ccitt_decode_mode :: proc(d: ^CCITT_Decoder) -> (mode: CCITT_Mode, err: Error) {
	_ccitt_fill_bits(d, 12) or_return
	if d.bit_count == 0 {
		return .Invalid, .Truncated_Input
	}
	b0, ok0, err0 := _ccitt_read_bit(d)
	if err0 != .None {
		return .Invalid, err0
	}
	if !ok0 {
		return .Invalid, .Truncated_Input
	}
	if b0 == 1 {
		return .V0, .None
	}

	b1, ok1, err1 := _ccitt_read_bit(d)
	if err1 != .None || !ok1 {
		return .Invalid, err1 if err1 != .None else .Truncated_Input
	}
	if b1 == 1 {
		b2, ok2, err2 := _ccitt_read_bit(d)
		if err2 != .None || !ok2 {
			return .Invalid, err2 if err2 != .None else .Truncated_Input
		}
		return .VR1 if b2 == 1 else .VL1, .None
	}

	b2, ok2, err2 := _ccitt_read_bit(d)
	if err2 != .None || !ok2 {
		return .Invalid, err2 if err2 != .None else .Truncated_Input
	}
	if b2 == 1 {
		return .Horiz, .None
	}

	b3, ok3, err3 := _ccitt_read_bit(d)
	if err3 != .None || !ok3 {
		return .Invalid, err3 if err3 != .None else .Truncated_Input
	}
	if b3 == 1 {
		return .Pass, .None
	}

	b4, ok4, err4 := _ccitt_read_bit(d)
	if err4 != .None || !ok4 {
		return .Invalid, err4 if err4 != .None else .Truncated_Input
	}
	if b4 == 1 {
		b5, ok5, err5 := _ccitt_read_bit(d)
		if err5 != .None || !ok5 {
			return .Invalid, err5 if err5 != .None else .Truncated_Input
		}
		return .VR2 if b5 == 1 else .VL2, .None
	}

	b5, ok5, err5 := _ccitt_read_bit(d)
	if err5 != .None || !ok5 {
		return .Invalid, err5 if err5 != .None else .Truncated_Input
	}
	if b5 == 1 {
		b6, ok6, err6 := _ccitt_read_bit(d)
		if err6 != .None || !ok6 {
			return .Invalid, err6 if err6 != .None else .Truncated_Input
		}
		return .VR3 if b6 == 1 else .VL3, .None
	}

	// 7 leading zeros -> check for EOL (>= 11 zeros + 1) vs invalid/bomb.
	zeros := 7
	for {
		b, ok, rerr := _ccitt_read_bit(d)
		if rerr != .None || !ok {
			return .Invalid, rerr if rerr != .None else .Truncated_Input
		}
		if b == 1 {
			if zeros >= 11 {
				return .EOL, .None
			}
			return .Invalid, .CCITT_Invalid_Code
		}
		zeros += 1
		if zeros > MAX_CCITT_ZERO_RUN {
			return .Invalid, .CCITT_Zero_Run_Bomb
		}
	}
}

@(private="file")
_ccitt_decode_row_1d :: proc(d: ^CCITT_Decoder) -> (is_eol_only: bool, err: Error) {
	cols := d.params.columns
	mem.zero_slice(d.cur_row)
	pos := 0
	color: u8 = 0
	zero_streak := 0

	for pos < cols {
		run, hit_eol, rerr := _ccitt_decode_run(d, color)
		if rerr != .None {
			return false, rerr
		}
		if hit_eol {
			if pos == 0 && run == 0 {
				return true, .None
			}
			return false, .CCITT_Row_Overflow
		}
		if run == 0 {
			zero_streak += 1
			if zero_streak > 4 {
				return false, .CCITT_Zero_Run_Bomb
			}
		} else {
			zero_streak = 0
		}
		if pos + run > cols {
			return false, .CCITT_Row_Overflow
		}
		if color == 1 {
			_row_paint_black(d.cur_row, pos, pos + run)
		}
		pos += run
		color ~= 1
	}
	return false, .None
}

@(private="file")
_ccitt_decode_row_2d :: proc(d: ^CCITT_Decoder) -> (is_eol_only: bool, err: Error) {
	cols := d.params.columns
	mem.zero_slice(d.cur_row)
	a0 := -1
	pos := 0
	color: u8 = 0
	zero_streak := 0

	for pos < cols {
		mode := _ccitt_decode_mode(d) or_return
		if mode == .EOL {
			if pos == 0 {
				return true, .None
			}
			return false, .CCITT_Row_Overflow
		}
		if mode == .Horiz {
			r1, eol1, err1 := _ccitt_decode_run(d, color)
			if err1 != .None {
				return false, err1
			}
			if eol1 || pos + r1 > cols {
				return false, .CCITT_Row_Overflow
			}
			if color == 1 {
				_row_paint_black(d.cur_row, pos, pos + r1)
			}
			pos += r1

			r2, eol2, err2 := _ccitt_decode_run(d, color ~ 1)
			if err2 != .None {
				return false, err2
			}
			if eol2 || pos + r2 > cols {
				return false, .CCITT_Row_Overflow
			}
			if color == 0 {
				_row_paint_black(d.cur_row, pos, pos + r2)
			}
			pos += r2

			if r1 == 0 && r2 == 0 {
				zero_streak += 1
				if zero_streak > 4 {
					return false, .CCITT_Zero_Run_Bomb
				}
			} else {
				zero_streak = 0
			}
			a0 = pos
			continue
		}

		b1, b2 := _row_find_b1_b2(d.ref_row, a0, cols, color)
		a1: int

		switch mode {
		case .Pass:
			if b2 <= a0 {
				return false, .CCITT_Invalid_Code
			}
			if color == 1 {
				_row_paint_black(d.cur_row, pos, b2)
			}
			a0 = b2
			pos = b2
			zero_streak = 0
			continue
		case .V0:
			a1 = b1
		case .VR1:
			a1 = b1 + 1
		case .VR2:
			a1 = b1 + 2
		case .VR3:
			a1 = b1 + 3
		case .VL1:
			a1 = b1 - 1
		case .VL2:
			a1 = b1 - 2
		case .VL3:
			a1 = b1 - 3
		case .Invalid, .Horiz, .EOL:
			return false, .CCITT_Invalid_Code
		}

		if a1 < 0 || a1 > cols || a1 < pos || (a0 >= 0 && a1 <= a0) {
			return false, .CCITT_Invalid_Code
		}
		if color == 1 {
			_row_paint_black(d.cur_row, pos, a1)
		}
		a0 = a1
		pos = a1
		color ~= 1
		zero_streak = 0
	}
	return false, .None
}

// Resyncs to the next EOL after a damaged G3 row when DamagedRowsBeforeError > 0.
@(private="file")
_ccitt_resync_to_eol :: proc(d: ^CCITT_Decoder) -> (found: bool, err: Error) {
	zeros := 0
	total_bits := 0
	max_scan := MAX_CCITT_COLUMNS * 14
	for total_bits < max_scan {
		b, ok, rerr := _ccitt_read_bit(d)
		if rerr != .None {
			return false, rerr
		}
		if !ok {
			return false, .None
		}
		total_bits += 1
		if b == 0 {
			zeros += 1
			if zeros > MAX_CCITT_ZERO_RUN {
				return false, .CCITT_Zero_Run_Bomb
			}
		} else {
			if zeros >= 11 {
				return true, .None
			}
			zeros = 0
		}
	}
	return false, .CCITT_Zero_Run_Bomb
}

@(private="file")
_ccitt_prepare_out_row :: proc(d: ^CCITT_Decoder) {
	if d.params.black_is_1 {
		copy(d.out_row, d.cur_row)
	} else {
		for b, i in d.cur_row {
			d.out_row[i] = ~b
		}
		rem := d.params.columns & 7
		if rem != 0 {
			last_mask := u8(0xFF) << u32(8 - rem)
			d.out_row[d.row_bytes - 1] &= last_mask
		}
	}
}

@(private="file")
_ccitt_decode_next_row :: proc(d: ^CCITT_Decoder) -> Error {
	p := d.params
	if p.rows > 0 && d.rows_decoded >= p.rows && !p.end_of_block {
		d.done = true
		return .None
	}

	if !d.started {
		d.started = true
		// Reference line starts all white (0) for first row in G4 and G3 2D.
		mem.zero_slice(d.ref_row)

		if p.k >= 0 {
			if p.encoded_byte_align && !p.end_of_line {
				_ccitt_byte_align(d)
			}
			// Check for optional leading EOL (required if EndOfLine == true).
			if p.end_of_line {
				found_eol := _ccitt_try_consume_eol(d, false) or_return
				if !found_eol {
					if p.encoded_byte_align {
						_ccitt_byte_align(d)
					}
					_ = _ccitt_try_consume_eol(d, true) or_return
				}
			} else {
				_ = _ccitt_try_consume_eol(d, false) or_return
			}
		} else if p.encoded_byte_align {
			_ccitt_byte_align(d)
		}
	} else if p.encoded_byte_align && !p.end_of_line {
		_ccitt_byte_align(d)
	}

	if p.k < 0 {
		// Group 4 (T.6): pure 2D, check EOFB (two consecutive EOLs) or EOF.
		if p.rows > 0 && d.rows_decoded >= p.rows {
			if p.end_of_block {
				// Consume optional trailing EOFB if present, then finish.
				_, _ = _ccitt_try_consume_eol(d, false)
			}
			d.done = true
			return .None
		}

		// Peek for EOF / EOFB at line boundary.
		_ccitt_fill_bits(d, 24) or_return
		if d.bit_count == 0 {
			if p.rows == 0 && !p.end_of_block {
				d.done = true
				return .None
			}
			return .Truncated_Input
		}

		if found_eol, eol_err := _ccitt_try_consume_eol(d, false); eol_err != .None {
			return eol_err
		} else if found_eol {
			// Second EOL completes EOFB.
			_ccitt_try_consume_eol(d, p.end_of_block) or_return
			d.done = true
			return .None
		}

		is_eol_only := _ccitt_decode_row_2d(d) or_return
		if is_eol_only {
			_ccitt_try_consume_eol(d, p.end_of_block) or_return
			d.done = true
			return .None
		}
	} else {
		// Group 3 (T.4): K == 0 (1D) or K > 0 (2D).
		for {
			if p.rows > 0 && d.rows_decoded >= p.rows {
				d.done = true
				return .None
			}

			_ccitt_fill_bits(d, 24) or_return
			if d.bit_count == 0 {
				if p.rows == 0 && !p.end_of_block {
					d.done = true
					return .None
				}
				return .Truncated_Input
			}

			// In G3, EOLs may appear before every line (or RTC = consecutive EOLs).
			if d.rows_decoded > 0 {
				found_eol: bool
				eol_err: Error
				if d.eol_already_consumed {
					d.eol_already_consumed = false
					found_eol = true
				} else if p.end_of_line {
					found_eol, eol_err = _ccitt_try_consume_eol(d, false)
					if eol_err == .None && !found_eol {
						if p.encoded_byte_align {
							_ccitt_byte_align(d)
						}
						found_eol, eol_err = _ccitt_try_consume_eol(d, true)
					}
				} else {
					found_eol, eol_err = _ccitt_try_consume_eol(d, false)
				}
				if eol_err != .None {
					return eol_err
				}
				if found_eol {
					// Check if another EOL immediately follows (RTC in G3).
					_ccitt_fill_bits(d, 16) or_return
					if d.bit_count == 0 {
						d.done = true
						return .None
					}
					if p.k > 0 {
						// In G3 2D, check if next bits form another EOL (RTC) before consuming tag bit.
						next_eol, next_err := _ccitt_try_consume_eol(d, false)
						if next_err != .None {
							return next_err
						}
						if next_eol {
							d.done = true
							return .None
						}
					} else {
						next_eol, next_err := _ccitt_try_consume_eol(d, false)
						if next_err != .None {
							return next_err
						}
						if next_eol {
							d.done = true
							return .None
						}
					}
				}
			}

			use_1d := true
			if p.k > 0 {
				if p.end_of_line || d.rows_decoded == 0 {
					tag, ok, terr := _ccitt_read_bit(d)
					if terr != .None {
						return terr
					}
					if !ok {
						return .Truncated_Input
					}
					use_1d = tag == 1
				} else {
					use_1d = (d.rows_decoded % p.k) == 0
				}
			}

			is_eol_only: bool
			row_err: Error
			if use_1d {
				is_eol_only, row_err = _ccitt_decode_row_1d(d)
			} else {
				is_eol_only, row_err = _ccitt_decode_row_2d(d)
			}

			if row_err == .None {
				if is_eol_only {
					d.done = true
					return .None
				}
				d.damaged_streak = 0
				break
			}

			if p.end_of_line && p.damaged_rows_before_error > 0 {
				d.damaged_streak += 1
				if d.damaged_streak > p.damaged_rows_before_error {
					return .CCITT_Damaged_Limit_Exceeded
				}
				copy(d.cur_row, d.ref_row)
				resynced := _ccitt_resync_to_eol(d) or_return
				if !resynced {
					return row_err
				}
				d.eol_already_consumed = true
				break
			}
			return row_err
		}
	}

	budget_consume(&d.budget, d.row_bytes) or_return
	_ccitt_prepare_out_row(d)
	copy(d.ref_row, d.cur_row)
	d.rows_decoded += 1
	d.emit_pos = 0
	d.emit_ready = true
	return .None
}

ccitt_consume_eofb :: proc(d: ^CCITT_Decoder) {
	if d == nil {
		return
	}
	if found, err := _ccitt_try_consume_eol(d, false); err == .None && found {
		_, _ = _ccitt_try_consume_eol(d, false)
	}
	_ccitt_byte_align(d)
}

ccitt_mmr_next_plane :: proc(d: ^CCITT_Decoder, max_output_bytes: int) -> Error {
	if d == nil {
		return .Invalid_Options
	}
	d.budget = budget_init(max_output_bytes) or_return
	if d.buffers_ok {
		mem.zero(raw_data(d.ref_row), len(d.ref_row))
		mem.zero(raw_data(d.cur_row), len(d.cur_row))
		mem.zero(raw_data(d.out_row), len(d.out_row))
	}
	d.rows_decoded = 0
	d.emit_pos = 0
	d.emit_ready = false
	d.started = false
	d.done = false
	d.eol_already_consumed = false
	d.damaged_streak = 0
	return .None
}

ccitt_read :: proc(d: ^CCITT_Decoder, dst: []u8) -> (written: int, eof: bool, err: Error) {
	if d == nil {
		return 0, true, .Invalid_Options
	}

	for written < len(dst) {
		if d.emit_ready {
			take := min(len(dst) - written, d.row_bytes - d.emit_pos)
			copy(dst[written:], d.out_row[d.emit_pos:d.emit_pos + take])
			written += take
			d.emit_pos += take
			if d.emit_pos >= d.row_bytes {
				d.emit_ready = false
				d.emit_pos = 0
			}
			continue
		}
		if d.done {
			return written, true, .None
		}

		if !d.buffers_ok {
			_ccitt_ensure_buffers(d) or_return
		}
		_ccitt_decode_next_row(d) or_return
	}

	if d.done && !d.emit_ready {
		return written, true, .None
	}
	return written, false, .None
}

@(private)
decode_ccitt_mmr_wide :: proc(
	src: []u8,
	columns, rows, max_output_bytes: int,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if columns <= 0 || rows < 0 || columns > 16_777_216 {
		return nil, .Output_Budget_Exceeded
	}
	_init_ccitt_tables()
	b := budget_init(max_output_bytes) or_return
	padded_cols, ok_add := checked_add_int(columns, 7)
	if !ok_add {
		return nil, .Output_Budget_Exceeded
	}
	row_bytes := padded_cols / 8
	if rows > 0 && row_bytes > max_output_bytes {
		return nil, .Output_Budget_Exceeded
	}
	need, ok_mul := checked_mul_int(row_bytes, max(rows, 1))
	if !ok_mul || need > max_output_bytes {
		return nil, .Output_Budget_Exceeded
	}

	br: bytes.Reader
	d := CCITT_Decoder{
		src = bytes.reader_init(&br, src),
		params = CCITT_Params{
			k            = -1,
			columns      = columns,
			rows         = rows,
			end_of_block = false,
			black_is_1   = true,
		},
		budget    = b,
		allocator = allocator,
		row_bytes = row_bytes,
	}
	cs := ccitt_stream(&d)
	defer codec_stream_destroy(&cs)
	return decode_stream_to_bytes(&cs, max_output_bytes, max(need, 256), allocator)
}

decode_ccitt :: proc(
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_CCITT_PARAMS,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	br: bytes.Reader
	d: CCITT_Decoder
	ccitt_init(&d, bytes.reader_init(&br, src), max_output_bytes, params, allocator) or_return
	cs := ccitt_stream(&d)
	defer codec_stream_destroy(&cs)

	hint := params.columns * max(params.rows, 1) / 8
	return decode_stream_to_bytes(&cs, max_output_bytes, max(hint, 256), allocator)
}
