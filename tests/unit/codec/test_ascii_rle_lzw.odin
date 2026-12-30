package test_haydee_codec

import "core:bytes"
import "core:compress/deflate"
import "core:testing"
import codec "../../../src/codec"

// ============================================================================
// Test Helpers: LZW Encoder (EarlyChange 0 and 1) & Streamed Reader
// ============================================================================

@(private="package")
Bit_Writer_MSB :: struct {
	buf:       [dynamic]u8,
	bit_buf:   u64,
	bit_count: u32,
}

@(private="package")
bw_write_bits :: proc(bw: ^Bit_Writer_MSB, val: u32, bits: u32) {
	bw.bit_buf = (bw.bit_buf << bits) | u64(val & ((u32(1) << bits) - 1))
	bw.bit_count += bits
	for bw.bit_count >= 8 {
		bw.bit_count -= 8
		append(&bw.buf, u8((bw.bit_buf >> bw.bit_count) & 0xFF))
		bw.bit_buf &= (u64(1) << bw.bit_count) - 1 if bw.bit_count > 0 else 0
	}
}

@(private="package")
bw_flush :: proc(bw: ^Bit_Writer_MSB) {
	if bw.bit_count > 0 {
		append(&bw.buf, u8((bw.bit_buf << (8 - bw.bit_count)) & 0xFF))
		bw.bit_count = 0
		bw.bit_buf = 0
	}
}

@(private="file")
encode_lzw_test :: proc(src: []u8, early_change: int, emit_initial_clear := true) -> []u8 {
	bw: Bit_Writer_MSB
	defer delete(bw.buf)

	dict := make(map[string]u16)
	defer {
		for k in dict {
			delete(k)
		}
		delete(dict)
	}

	next_code: u16 = 258
	code_bits: u32 = 9

	reset_dict := proc(dict: ^map[string]u16, next_code: ^u16, code_bits: ^u32) {
		for k in dict {
			delete(k)
		}
		clear(dict)
		next_code^ = 258
		code_bits^ = 9
	}

	if emit_initial_clear {
		bw_write_bits(&bw, 256, code_bits)
	}
	if len(src) == 0 {
		bw_write_bits(&bw, 257, code_bits)
		bw_flush(&bw)
		res := make([]u8, len(bw.buf))
		copy(res, bw.buf[:])
		return res
	}

	cur_bytes: [dynamic]u8
	defer delete(cur_bytes)
	append(&cur_bytes, src[0])
	cur_code := u16(src[0])

	for i in 1 ..< len(src) {
		b := src[i]
		append(&cur_bytes, b)
		if existing, ok := dict[string(cur_bytes[:])]; ok {
			cur_code = existing
			continue
		}

		// Emit cur_code before inserting cur_bytes.
		bw_write_bits(&bw, u32(cur_code), code_bits)
		if next_code < 4096 {
			dict[string(bytes.clone(cur_bytes[:]))] = next_code
			next_code += 1
			// In encoder, EarlyChange=1 bumps width right after inserting 511 (next_code=512);
			// EarlyChange=0 bumps width right after inserting 512 (next_code=513).
			threshold := u16(1 << code_bits) + u16(1 - early_change)
			if code_bits < 12 && next_code >= threshold {
				code_bits += 1
			}
		} else {
			bw_write_bits(&bw, 256, code_bits)
			reset_dict(&dict, &next_code, &code_bits)
		}

		clear(&cur_bytes)
		append(&cur_bytes, b)
		cur_code = u16(b)
	}

	bw_write_bits(&bw, u32(cur_code), code_bits)
	bw_write_bits(&bw, 257, code_bits)
	bw_flush(&bw)

	res := make([]u8, len(bw.buf))
	copy(res, bw.buf[:])
	return res
}

@(private="package")
drain_chunked :: proc(cs: ^codec.Codec_Stream, chunk_size: int) -> (out: []u8, err: codec.Error) {
	buf: [dynamic]u8
	chunk := make([]u8, chunk_size)
	defer delete(chunk)
	for {
		n, eof, rerr := codec.codec_stream_read(cs, chunk)
		if n > 0 {
			append(&buf, ..chunk[:n])
		}
		if rerr != .None {
			delete(buf)
			return nil, rerr
		}
		if eof {
			break
		}
	}
	return buf[:], .None
}

// ============================================================================
// ASCIIHexDecode Tests
// ============================================================================

@(test)
test_ascii_hex_valid_and_odd_digit :: proc(t: ^testing.T) {
	src := transmute([]u8)string("48 65\t6C\n6c\r\n6F 21>")
	out, err := codec.decode_ascii_hex(src, 64)
	defer delete(out)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect_value(t, string(out), "Hello!")

	// Odd trailing digit padded with 0 per ISO 32000-1 §7.4.2; trailing junk after '>' ignored.
	odd := transmute([]u8)string("414>GARBAGE")
	out2, err2 := codec.decode_ascii_hex(odd, 16)
	defer delete(out2)
	testing.expect_value(t, err2, codec.Error.None)
	testing.expect_value(t, len(out2), 2)
	testing.expect_value(t, out2[0], u8(0x41))
	testing.expect_value(t, out2[1], u8(0x40))

	// Empty stream with EOD only.
	empty := transmute([]u8)string(" \t\n>")
	out3, err3 := codec.decode_ascii_hex(empty, 0)
	defer delete(out3)
	testing.expect_value(t, err3, codec.Error.None)
	testing.expect_value(t, len(out3), 0)
}

@(test)
test_ascii_hex_streaming_errors_and_budgets :: proc(t: ^testing.T) {
	src := transmute([]u8)string("00 11 22 33 44 55>")
	br: bytes.Reader
	d: codec.ASCII_Hex_Decoder
	testing.expect_value(t, codec.ascii_hex_init(&d, bytes.reader_init(&br, src), 6), codec.Error.None)
	cs := codec.ascii_hex_stream(&d)
	out, err := drain_chunked(&cs, 1)
	defer delete(out)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect(t, bytes.equal(out, {0x00, 0x11, 0x22, 0x33, 0x44, 0x55}), "1-byte streaming mismatch")

	// Budget exact-1 short fails cleanly.
	bad_out, berr := codec.decode_ascii_hex(src, 5)
	defer delete(bad_out)
	testing.expect_value(t, berr, codec.Error.Output_Budget_Exceeded)

	// Budget 0 on non-empty fails cleanly.
	z_out, zerr := codec.decode_ascii_hex(transmute([]u8)string("00>"), 0)
	defer delete(z_out)
	testing.expect_value(t, zerr, codec.Error.Output_Budget_Exceeded)

	// Corrupt character & truncated input.
	inv_out, ierr := codec.decode_ascii_hex(transmute([]u8)string("414G>"), 16)
	defer delete(inv_out)
	testing.expect_value(t, ierr, codec.Error.Invalid_Data)

	trunc1, terr1 := codec.decode_ascii_hex(transmute([]u8)string("414"), 16)
	defer delete(trunc1)
	testing.expect_value(t, terr1, codec.Error.Truncated_Input)

	trunc2, terr2 := codec.decode_ascii_hex(transmute([]u8)string("4142"), 16)
	defer delete(trunc2)
	testing.expect_value(t, terr2, codec.Error.Truncated_Input)
}

// ============================================================================
// ASCII85Decode Tests
// ============================================================================

@(test)
test_ascii_85_valid_z_partial_and_streaming :: proc(t: ^testing.T) {
	// Classic RFC/PDF test vector: "Man " -> "9jqo^", plus 'z' (4 zero bytes), plus partial tuples.
	// "9jqo^zBlbD~>" -> "Man \x00\x00\x00\x00" + "BlbD" (4 chars -> 3 bytes "seg"? No, "BlbD~" -> pad 'u' -> 3 bytes).
	vec := transmute([]u8)string("9jqo^ z 87cUR D]j7B Ebo80 ~>")
	// Wait: "87cURD]j7BEbo80" = "Hello world!" (12 bytes)! Let's test both!
	out, err := codec.decode_ascii_85(vec, 64)
	defer delete(out)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect_value(t, string(out), "Man \x00\x00\x00\x00Hello world!")

	// Partial tuples of length 2 ("rr~>" -> 0xFF), 3 ("s8N~>" -> 0xFF 0xFF), 4 ("s8W,~>" -> 0xFF 0xFF 0xFF).
	p2, e2 := codec.decode_ascii_85(transmute([]u8)string("rr~>"), 16)
	defer delete(p2)
	testing.expect_value(t, e2, codec.Error.None)
	testing.expect(t, bytes.equal(p2, {0xFF}), "2-char ASCII85 tuple mismatch")

	p3, e3 := codec.decode_ascii_85(transmute([]u8)string("s8N~>"), 16)
	defer delete(p3)
	testing.expect_value(t, e3, codec.Error.None)
	testing.expect(t, bytes.equal(p3, {0xFF, 0xFF}), "3-char ASCII85 tuple mismatch")

	p4, e4 := codec.decode_ascii_85(transmute([]u8)string("s8W,~>"), 16)
	defer delete(p4)
	testing.expect_value(t, e4, codec.Error.None)
	testing.expect(t, bytes.equal(p4, {0xFF, 0xFF, 0xFF}), "4-char ASCII85 tuple mismatch")

	// Streaming in 3-byte chunks.
	br: bytes.Reader
	d: codec.ASCII_85_Decoder
	testing.expect_value(t, codec.ascii_85_init(&d, bytes.reader_init(&br, vec), 32), codec.Error.None)
	cs := codec.ascii_85_stream(&d)
	sout, serr := drain_chunked(&cs, 3)
	defer delete(sout)
	testing.expect_value(t, serr, codec.Error.None)
	testing.expect(t, bytes.equal(sout, out), "ASCII85 chunked mismatch")
}

@(test)
test_ascii_85_errors_and_budgets :: proc(t: ^testing.T) {
	// 'z' inside partial group.
	o1, e1 := codec.decode_ascii_85(transmute([]u8)string("az~>"), 16)
	defer delete(o1)
	testing.expect_value(t, e1, codec.Error.Invalid_Data)

	// 1-char final tuple.
	o2, e2 := codec.decode_ascii_85(transmute([]u8)string("a~>"), 16)
	defer delete(o2)
	testing.expect_value(t, e2, codec.Error.Invalid_Data)

	// 32-bit overflow tuple ("uuuuu~>").
	o3, e3 := codec.decode_ascii_85(transmute([]u8)string("uuuuu~>"), 16)
	defer delete(o3)
	testing.expect_value(t, e3, codec.Error.Invalid_Data)

	// Invalid digit 'v' or '<~'.
	o4, e4 := codec.decode_ascii_85(transmute([]u8)string("<~9jqo^~>"), 16)
	defer delete(o4)
	testing.expect_value(t, e4, codec.Error.Invalid_Data)

	// Tilde not followed by '>'.
	o5, e5 := codec.decode_ascii_85(transmute([]u8)string("9jqo^~a"), 16)
	defer delete(o5)
	testing.expect_value(t, e5, codec.Error.Invalid_Data)

	// Truncated tilde at EOF.
	o6, e6 := codec.decode_ascii_85(transmute([]u8)string("9jqo^~"), 16)
	defer delete(o6)
	testing.expect_value(t, e6, codec.Error.Truncated_Input)

	// Budget bomb on 'z' repetition: 100 'z's = 400 bytes, cap at 399.
	bomb := make([]u8, 102)
	defer delete(bomb)
	for i in 0 ..< 100 {
		bomb[i] = 'z'
	}
	bomb[100] = '~'
	bomb[101] = '>'
	bo, be := codec.decode_ascii_85(bomb, 399)
	defer delete(bo)
	testing.expect_value(t, be, codec.Error.Output_Budget_Exceeded)
	bo_ok, be_ok := codec.decode_ascii_85(bomb, 400)
	defer delete(bo_ok)
	testing.expect_value(t, be_ok, codec.Error.None)
	testing.expect_value(t, len(bo_ok), 400)
}

// ============================================================================
// RunLengthDecode Tests
// ============================================================================

@(test)
test_run_length_valid_streaming_and_bombs :: proc(t: ^testing.T) {
	// Literal 3 bytes ("ABC": len=2), Repeat 5 bytes ('X': 257-5=252), EOD (128).
	src := []u8{2, 'A', 'B', 'C', 252, 'X', 128}
	out, err := codec.decode_run_length(src, 16)
	defer delete(out)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect_value(t, string(out), "ABCXXXXX")

	// 2-byte chunked streaming across runs.
	br: bytes.Reader
	d: codec.Run_Length_Decoder
	testing.expect_value(t, codec.run_length_init(&d, bytes.reader_init(&br, src), 8), codec.Error.None)
	cs := codec.run_length_stream(&d)
	sout, serr := drain_chunked(&cs, 2)
	defer delete(sout)
	testing.expect_value(t, serr, codec.Error.None)
	testing.expect_value(t, string(sout), "ABCXXXXX")

	// Budget 1 byte short fails cleanly.
	o_short, e_short := codec.decode_run_length(src, 7)
	defer delete(o_short)
	testing.expect_value(t, e_short, codec.Error.Output_Budget_Exceeded)

	// RLE bomb: 2000 * 128 = 256,000 bytes blocked at 1000 bytes.
	bomb := make([]u8, 4001)
	defer delete(bomb)
	for i := 0; i < 4000; i += 2 {
		bomb[i] = 129 // 257 - 129 = 128 repeats
		bomb[i + 1] = 0xAA
	}
	bomb[4000] = 128
	bo, be := codec.decode_run_length(bomb, 1000)
	defer delete(bo)
	testing.expect_value(t, be, codec.Error.Output_Budget_Exceeded)

	// Truncated literal & repeat runs.
	t1, te1 := codec.decode_run_length([]u8{4, 'A', 'B'}, 16)
	defer delete(t1)
	testing.expect_value(t, te1, codec.Error.Truncated_Input)

	t2, te2 := codec.decode_run_length([]u8{250}, 16)
	defer delete(t2)
	testing.expect_value(t, te2, codec.Error.Truncated_Input)
}

// ============================================================================
// LZWDecode Tests (EarlyChange 0 & 1, 4096 table, KwKwK, Predictors, Bombs)
// ============================================================================

@(test)
test_lzw_early_change_0_and_1_deep_table :: proc(t: ^testing.T) {
	// Generate ~20 KB of structured varied data so dictionary crosses 511/512, 1023/1024, 2047/2048,
	// hits 4096 table capacity, triggers CLEAR resets, and exercises KwKwK sequences.
	payload := make([]u8, 20_000)
	defer delete(payload)
	for i in 0 ..< len(payload) {
		payload[i] = u8((i * 17 + (i >> 5) * 31 + (i % 13)) & 0xFF)
	}

	for early in ([2]int{0, 1}) {
		encoded := encode_lzw_test(payload, early, true)
		defer delete(encoded)

		params := codec.default_lzw_params()
		params.early_change = early
		decoded, err := codec.decode_lzw(encoded, len(payload), params)
		defer delete(decoded)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect(t, bytes.equal(decoded, payload), "LZW round-trip failed")

		// Also verify streaming in 13-byte chunks.
		br: bytes.Reader
		d: codec.LZW_Decoder
		testing.expect_value(t, codec.lzw_init(&d, bytes.reader_init(&br, encoded), len(payload), early), codec.Error.None)
		cs := codec.lzw_stream(&d)
		s_out, s_err := drain_chunked(&cs, 13)
		defer delete(s_out)
		testing.expect_value(t, s_err, codec.Error.None)
		testing.expect(t, bytes.equal(s_out, payload), "LZW chunked streaming mismatch")

		// Exact budget - 1 must fail cleanly.
		b_out, b_err := codec.decode_lzw(encoded, len(payload) - 1, params)
		defer delete(b_out)
		testing.expect_value(t, b_err, codec.Error.Output_Budget_Exceeded)
	}
}

@(test)
test_lzw_kwkwk_no_initial_clear_and_predictor :: proc(t: ^testing.T) {
	// Classic KwKwK generator: "ABABABABABAB..."
	kw := transmute([]u8)string("ABABABABABABABABABABABABABABABABABABABAB")
	for early in ([2]int{0, 1}) {
		enc := encode_lzw_test(kw, early, false)
		defer delete(enc)
		params := codec.default_lzw_params()
		params.early_change = early
		dec, err := codec.decode_lzw(enc, len(kw), params)
		defer delete(dec)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect(t, bytes.equal(dec, kw), "LZW KwKwK without initial clear failed")
	}

	// LZW + PNG Sub Predictor (11) over 4-column RGB (12 bytes/row, 2 rows = 24 bytes).
	// Row 0 raw RGB: [10,20,30, 15,25,35, 20,30,40, 25,35,45]
	// PNG Sub encoded: filter=1, [10,20,30, 5,5,5, 5,5,5, 5,5,5]
	raw_pred := []u8{
		1, 10, 20, 30, 5, 5, 5, 5, 5, 5, 5, 5, 5,
		1, 100, 110, 120, 1, 2, 3, 1, 2, 3, 1, 2, 3,
	}
	expected := []u8{
		10, 20, 30, 15, 25, 35, 20, 30, 40, 25, 35, 45,
		100, 110, 120, 101, 112, 123, 102, 114, 126, 103, 116, 129,
	}
	enc_pred := encode_lzw_test(raw_pred, 1, true)
	defer delete(enc_pred)

	p := codec.default_lzw_params()
	p.predictor = codec.Predictor_Params{
		predictor          = 11,
		colors             = 3,
		bits_per_component = 8,
		columns            = 4,
	}
	dec_pred, err_pred := codec.decode_lzw(enc_pred, len(expected), p)
	defer delete(dec_pred)
	testing.expect_value(t, err_pred, codec.Error.None)
	testing.expect(t, bytes.equal(dec_pred, expected), "LZW + PNG Sub predictor mismatch")
}

@(test)
test_lzw_malformed_codes_truncated_and_bombs :: proc(t: ^testing.T) {
	// First code after CLEAR is 258 (unassigned!) -> Malformed_LZW_Code.
	bw: Bit_Writer_MSB
	defer delete(bw.buf)
	bw_write_bits(&bw, 256, 9)
	bw_write_bits(&bw, 258, 9)
	bw_write_bits(&bw, 257, 9)
	bw_flush(&bw)

	o1, e1 := codec.decode_lzw(bw.buf[:], 64)
	defer delete(o1)
	testing.expect_value(t, e1, codec.Error.Malformed_LZW_Code)

	// Code > next_code mid-stream (256, 65, 259, 257).
	clear(&bw.buf)
	bw_write_bits(&bw, 256, 9)
	bw_write_bits(&bw, 'A', 9)
	bw_write_bits(&bw, 259, 9)
	bw_write_bits(&bw, 257, 9)
	bw_flush(&bw)

	o2, e2 := codec.decode_lzw(bw.buf[:], 64)
	defer delete(o2)
	testing.expect_value(t, e2, codec.Error.Malformed_LZW_Code)

	// Truncated without EOD.
	clear(&bw.buf)
	bw_write_bits(&bw, 256, 9)
	bw_write_bits(&bw, 'A', 9)
	bw_flush(&bw)
	o3, e3 := codec.decode_lzw(bw.buf[:], 64)
	defer delete(o3)
	testing.expect_value(t, e3, codec.Error.Truncated_Input)

	// Decompression bomb: 64 KB of 'A' compressed small, budget 1024.
	bomb_raw := make([]u8, 65_536)
	defer delete(bomb_raw)
	for &b in bomb_raw {
		b = 'A'
	}
	bomb_enc := encode_lzw_test(bomb_raw, 1, true)
	defer delete(bomb_enc)
	testing.expect(t, len(bomb_enc) < 2000, "LZW should compress highly repetitive input")

	bo, be := codec.decode_lzw(bomb_enc, 1024)
	defer delete(bo)
	testing.expect_value(t, be, codec.Error.Output_Budget_Exceeded)

	// Keep deflate import active across file if needed; check round-trip Flate tiny sanity too.
	comp: [dynamic]u8
	defer delete(comp)
	testing.expect(t, deflate.compress_zlib(&comp, kw_bytes()) == nil, "zlib sanity")
}

@(private="file")
kw_bytes :: proc "contextless" () -> []u8 {
	return transmute([]u8)string("ABABABAB")
}
