package test_haydee_codec

import "core:bytes"
import "core:image"
import "core:image/jpeg"
import "core:mem"
import "core:slice"
import "core:testing"
import codec "../../../src/codec"

// ============================================================================
// CCITT Test Encoders (G3 1D, G3 2D, and G4) for Differential Verification
// ============================================================================

@(private="file")
CCITT_Enc_Entry :: struct {
	bits: u16,
	len:  u8,
}

@(private="file", rodata)
_enc_white_term := [64]CCITT_Enc_Entry{
	{0b00110101, 8}, {0b000111, 6}, {0b0111, 4}, {0b1000, 4},
	{0b1011, 4}, {0b1100, 4}, {0b1110, 4}, {0b1111, 4},
	{0b10011, 5}, {0b10100, 5}, {0b00111, 5}, {0b01000, 5},
	{0b001000, 6}, {0b000011, 6}, {0b110100, 6}, {0b110101, 6},
	{0b101010, 6}, {0b101011, 6}, {0b0100111, 7}, {0b0001100, 7},
	{0b0001000, 7}, {0b0010111, 7}, {0b0000011, 7}, {0b0000100, 7},
	{0b0101000, 7}, {0b0101011, 7}, {0b0010011, 7}, {0b0100100, 7},
	{0b0011000, 7}, {0b00000010, 8}, {0b00000011, 8}, {0b00011010, 8},
	{0b00011011, 8}, {0b00010010, 8}, {0b00010011, 8}, {0b00010100, 8},
	{0b00010101, 8}, {0b00010110, 8}, {0b00010111, 8}, {0b00101000, 8},
	{0b00101001, 8}, {0b00101010, 8}, {0b00101011, 8}, {0b00101100, 8},
	{0b00101101, 8}, {0b00000100, 8}, {0b00000101, 8}, {0b00001010, 8},
	{0b00001011, 8}, {0b01010010, 8}, {0b01010011, 8}, {0b01010100, 8},
	{0b01010101, 8}, {0b00100100, 8}, {0b00100101, 8}, {0b01011000, 8},
	{0b01011001, 8}, {0b01011010, 8}, {0b01011011, 8}, {0b01001010, 8},
	{0b01001011, 8}, {0b00110010, 8}, {0b00110011, 8}, {0b00110100, 8},
}

@(private="file", rodata)
_enc_white_makeup := [40]CCITT_Enc_Entry{
	{0b11011, 5}, {0b10010, 5}, {0b010111, 6}, {0b0110111, 7},
	{0b00110110, 8}, {0b00110111, 8}, {0b01100100, 8}, {0b01100101, 8},
	{0b01101000, 8}, {0b01100111, 8}, {0b011001100, 9}, {0b011001101, 9},
	{0b011010010, 9}, {0b011010011, 9}, {0b011010100, 9}, {0b011010101, 9},
	{0b011010110, 9}, {0b011010111, 9}, {0b011011000, 9}, {0b011011001, 9},
	{0b011011010, 9}, {0b011011011, 9}, {0b010011000, 9}, {0b010011001, 9},
	{0b010011010, 9}, {0b011000, 6}, {0b010011011, 9},
	// Extended 1792..2560
	{0b00000001000, 11}, {0b00000001100, 11}, {0b00000001101, 11}, {0b000000010010, 12},
	{0b000000010011, 12}, {0b000000010100, 12}, {0b000000010101, 12}, {0b000000010110, 12},
	{0b000000010111, 12}, {0b000000011100, 12}, {0b000000011101, 12}, {0b000000011110, 12},
	{0b000000011111, 12},
}

@(private="file", rodata)
_enc_black_term := [64]CCITT_Enc_Entry{
	{0b0000110111, 10}, {0b010, 3}, {0b11, 2}, {0b10, 2},
	{0b011, 3}, {0b0011, 4}, {0b0010, 4}, {0b00011, 5},
	{0b000101, 6}, {0b000100, 6}, {0b0000100, 7}, {0b0000101, 7},
	{0b0000111, 7}, {0b00000100, 8}, {0b00000111, 8}, {0b000011000, 9},
	{0b0000010111, 10}, {0b0000011000, 10}, {0b0000001000, 10}, {0b00001100111, 11},
	{0b00001101000, 11}, {0b00001101100, 11}, {0b00000110111, 11}, {0b00000101000, 11},
	{0b00000010111, 11}, {0b00000011000, 11}, {0b000011001010, 12}, {0b000011001011, 12},
	{0b000011001100, 12}, {0b000011001101, 12}, {0b000001101000, 12}, {0b000001101001, 12},
	{0b000001101010, 12}, {0b000001101011, 12}, {0b000011010010, 12}, {0b000011010011, 12},
	{0b000011010100, 12}, {0b000011010101, 12}, {0b000011010110, 12}, {0b000011010111, 12},
	{0b000001101100, 12}, {0b000001101101, 12}, {0b000011011010, 12}, {0b000011011011, 12},
	{0b000001010100, 12}, {0b000001010101, 12}, {0b000001010110, 12}, {0b000001010111, 12},
	{0b000001100100, 12}, {0b000001100101, 12}, {0b000001010010, 12}, {0b000001010011, 12},
	{0b000000100100, 12}, {0b000000110111, 12}, {0b000000111000, 12}, {0b000000100111, 12},
	{0b000000101000, 12}, {0b000001011000, 12}, {0b000001011001, 12}, {0b000000101011, 12},
	{0b000000101100, 12}, {0b000001011010, 12}, {0b000001100110, 12}, {0b000001100111, 12},
}

@(private="file", rodata)
_enc_black_makeup := [40]CCITT_Enc_Entry{
	{0b0000001111, 10}, {0b000011001000, 12}, {0b000011001001, 12}, {0b000001011011, 12},
	{0b000000110011, 12}, {0b000000110100, 12}, {0b000000110101, 12}, {0b0000001101100, 13},
	{0b0000001101101, 13}, {0b0000001001010, 13}, {0b0000001001011, 13}, {0b0000001001100, 13},
	{0b0000001001101, 13}, {0b0000001110010, 13}, {0b0000001110011, 13}, {0b0000001110100, 13},
	{0b0000001110101, 13}, {0b0000001110110, 13}, {0b0000001110111, 13}, {0b0000001010010, 13},
	{0b0000001010011, 13}, {0b0000001010100, 13}, {0b0000001010101, 13}, {0b0000001011010, 13},
	{0b0000001011011, 13}, {0b0000001100100, 13}, {0b0000001100101, 13},
	// Extended 1792..2560
	{0b00000001000, 11}, {0b00000001100, 11}, {0b00000001101, 11}, {0b000000010010, 12},
	{0b000000010011, 12}, {0b000000010100, 12}, {0b000000010101, 12}, {0b000000010110, 12},
	{0b000000010111, 12}, {0b000000011100, 12}, {0b000000011101, 12}, {0b000000011110, 12},
	{0b000000011111, 12},
}

@(private="file")
enc_write_run :: proc(bw: ^Bit_Writer_MSB, run: int, color: u8) {
	rem := run
	makeups := _enc_white_makeup[:] if color == 0 else _enc_black_makeup[:]
	terms := _enc_white_term[:] if color == 0 else _enc_black_term[:]
	for rem >= 64 {
		idx := min((rem / 64) - 1, len(makeups) - 1)
		e := makeups[idx]
		bw_write_bits(bw, u32(e.bits), u32(e.len))
		rem -= (idx + 1) * 64
	}
	t := terms[rem]
	bw_write_bits(bw, u32(t.bits), u32(t.len))
}

@(private="file")
enc_row_1d :: proc(bw: ^Bit_Writer_MSB, row: []u8) {
	pos := 0
	color: u8 = 0
	for pos < len(row) {
		start := pos
		for pos < len(row) && row[pos] == color {
			pos += 1
		}
		enc_write_run(bw, pos - start, color)
		color ~= 1
	}
}

@(private="file")
find_changing :: proc(row: []u8, start: int, target_color: u8) -> int {
	cols := len(row)
	if start >= cols {
		return cols
	}
	pos := max(0, start)
	prev: u8 = 0 if pos == 0 else row[pos - 1]
	if prev == target_color {
		for pos < cols && row[pos] == target_color {
			pos += 1
		}
	}
	for pos < cols && row[pos] != target_color {
		pos += 1
	}
	return pos
}

@(private="package")
enc_row_2d :: proc(bw: ^Bit_Writer_MSB, cur, ref: []u8) {
	cols := len(cur)
	a0 := -1
	color: u8 = 0
	for {
		start_a1 := 0 if a0 < 0 else a0 + 1
		if a0 >= 0 && a0 < cols && cur[a0] == color {
			start_a1 = a0
		}
		a1 := start_a1
		for a1 < cols && cur[a1] == color {
			a1 += 1
		}
		if a0 < 0 && a1 == 0 {
			// Initial zero-length white run if pixel 0 is black: a1 is 0 (changing to black at 0).
		}
		b1 := find_changing(ref, max(0, a0 + 1), color ~ 1)
		b2 := find_changing(ref, b1, color) if b1 < cols else cols

		if a0 >= cols || (a0 >= 0 && a0 == cols) {
			break
		}
		if b2 < a1 {
			// Pass mode: 0001
			bw_write_bits(bw, 0b0001, 4)
			a0 = b2
			if a0 >= cols {
				break
			}
			continue
		}
		diff := a1 - b1
		if diff >= -3 && diff <= 3 {
			switch diff {
			case 0:  bw_write_bits(bw, 0b1, 1)
			case 1:  bw_write_bits(bw, 0b011, 3)
			case 2:  bw_write_bits(bw, 0b000011, 6)
			case 3:  bw_write_bits(bw, 0b0000011, 7)
			case -1: bw_write_bits(bw, 0b010, 3)
			case -2: bw_write_bits(bw, 0b000010, 6)
			case -3: bw_write_bits(bw, 0b0000010, 7)
			}
			a0 = a1
			color ~= 1
			if a0 >= cols {
				break
			}
		} else {
			// Horizontal mode: 001 + M(a0a1) + M(a1a2)
			a2 := a1
			for a2 < cols && cur[a2] == (color ~ 1) {
				a2 += 1
			}
			r1 := a1 - (0 if a0 < 0 else a0)
			r2 := a2 - a1
			bw_write_bits(bw, 0b001, 3)
			enc_write_run(bw, r1, color)
			enc_write_run(bw, r2, color ~ 1)
			a0 = a2
			if a0 >= cols {
				break
			}
		}
	}
}

@(private="file")
pack_bits_ref :: proc(pixels: []u8, cols, rows: int, black_is_1: bool) -> []u8 {
	rb := (cols + 7) / 8
	out := make([]u8, rows * rb)
	for r in 0 ..< rows {
		for x in 0 ..< cols {
			bit := pixels[r * cols + x] & 1
			if !black_is_1 {
				bit ~= 1
			}
			if bit == 1 {
				out[r * rb + (x >> 3)] |= u8(1) << u32(7 - (x & 7))
			}
		}
	}
	return out
}

// ============================================================================
// CCITT Tests (G3 1D, G3 2D, G4, Options, Streaming, Bomb & Corrupt Guards)
// ============================================================================

@(test)
test_ccitt_g3_1d_g3_2d_and_g4_roundtrips :: proc(t: ^testing.T) {
	widths := [?]int{1, 7, 9, 17, 64, 1728, 2700}

	for cols in widths {
		rows := 6
		pixels := make([]u8, rows * cols)
		defer delete(pixels)
		for r in 0 ..< rows {
			for x in 0 ..< cols {
				switch r {
				case 0: pixels[r * cols + x] = 0 // all white
				case 1: pixels[r * cols + x] = 1 // all black
				case 2: pixels[r * cols + x] = u8((x + r) & 1) // checkerboard
				case 3: pixels[r * cols + x] = 1 if (x % 9 < 4) else 0
				case 4: pixels[r * cols + x] = 1 if (x > cols / 3 && x < (2 * cols) / 3) else 0
				case 5: pixels[r * cols + x] = 1 if x == cols - 1 else 0
				}
			}
		}

		expected_b0 := pack_bits_ref(pixels, cols, rows, false)
		defer delete(expected_b0)
		expected_b1 := pack_bits_ref(pixels, cols, rows, true)
		defer delete(expected_b1)

		// 1. G3 1D (K=0) with EndOfLine=true and EncodedByteAlign=false/true
		for byte_align in ([2]bool{false, true}) {
			bw: Bit_Writer_MSB
			defer delete(bw.buf)
			for r in 0 ..< rows {
				if byte_align {
					bw_flush(&bw)
				}
				bw_write_bits(&bw, 0x001, 12) // EOL
				enc_row_1d(&bw, pixels[r * cols:][:cols])
			}
			for _ in 0 ..< 6 {
				bw_write_bits(&bw, 0x001, 12) // RTC
			}
			bw_flush(&bw)

			p := codec.default_ccitt_params()
			p.k = 0
			p.columns = cols
			p.end_of_line = true
			p.encoded_byte_align = byte_align
			p.black_is_1 = false

			dec, err := codec.decode_ccitt(bw.buf[:], len(expected_b0), p)
			defer delete(dec)
			testing.expect_value(t, err, codec.Error.None)
			testing.expect(t, bytes.equal(dec, expected_b0), "CCITT G3 1D mismatch")
		}

		// 2. G3 2D (K=3) with EndOfLine=true & BlackIs1=true
		{
			bw: Bit_Writer_MSB
			defer delete(bw.buf)
			for r in 0 ..< rows {
				bw_write_bits(&bw, 0x001, 12)
				if r % 3 == 0 {
					bw_write_bits(&bw, 1, 1) // 1D tag
					enc_row_1d(&bw, pixels[r * cols:][:cols])
				} else {
					bw_write_bits(&bw, 0, 1) // 2D tag
					enc_row_2d(&bw, pixels[r * cols:][:cols], pixels[(r - 1) * cols:][:cols])
				}
			}
			for _ in 0 ..< 6 {
				bw_write_bits(&bw, 0x001, 12)
				bw_write_bits(&bw, 1, 1)
			}
			bw_flush(&bw)

			p := codec.default_ccitt_params()
			p.k = 3
			p.columns = cols
			p.end_of_line = true
			p.black_is_1 = true

			dec, err := codec.decode_ccitt(bw.buf[:], len(expected_b1), p)
			defer delete(dec)
			testing.expect_value(t, err, codec.Error.None)
			testing.expect(t, bytes.equal(dec, expected_b1), "CCITT G3 2D mismatch")
		}

		// 3. G4 (K=-1) with EOFB and chunked streaming (5 bytes at a time)
		{
			bw: Bit_Writer_MSB
			defer delete(bw.buf)
			zero_ref := make([]u8, cols)
			defer delete(zero_ref)
			for r in 0 ..< rows {
				ref := zero_ref if r == 0 else pixels[(r - 1) * cols:][:cols]
				enc_row_2d(&bw, pixels[r * cols:][:cols], ref)
			}
			bw_write_bits(&bw, 0x001, 12) // EOFB EOL 1
			bw_write_bits(&bw, 0x001, 12) // EOFB EOL 2
			bw_flush(&bw)

			p := codec.default_ccitt_params()
			p.k = -1
			p.columns = cols
			p.black_is_1 = true

			br: bytes.Reader
			cd: codec.CCITT_Decoder
			testing.expect_value(t, codec.ccitt_init(&cd, bytes.reader_init(&br, bw.buf[:]), len(expected_b1), p), codec.Error.None)
			cs := codec.ccitt_stream(&cd)
			defer codec.codec_stream_destroy(&cs)
			dec, err := drain_chunked(&cs, 5)
			defer delete(dec)
			testing.expect_value(t, err, codec.Error.None)
			testing.expect(t, bytes.equal(dec, expected_b1), "CCITT G4 chunked mismatch")

			// Budget 1 byte short fails cleanly.
			bo, be := codec.decode_ccitt(bw.buf[:], len(expected_b1) - 1, p)
			defer delete(bo)
			testing.expect_value(t, be, codec.Error.Output_Budget_Exceeded)
		}
	}
}

@(test)
test_ccitt_hostile_bombs_and_corrupt_streams :: proc(t: ^testing.T) {
	// 1. Giant width bomb rejected without OOM.
	p_giant := codec.default_ccitt_params()
	p_giant.k = -1
	p_giant.columns = 500_000
	p_giant.rows = 1
	o1, e1 := codec.decode_ccitt([]u8{0xFF, 0xFF}, 4096, p_giant)
	defer delete(o1)
	testing.expect_value(t, e1, codec.Error.Output_Budget_Exceeded)

	p_mega := codec.default_ccitt_params()
	p_mega.columns = 5_000_000
	o1b, e1b := codec.decode_ccitt([]u8{0xFF, 0xFF}, 4096, p_mega)
	defer delete(o1b)
	testing.expect_value(t, e1b, codec.Error.Output_Budget_Exceeded)

	// 2. Zero-run bomb (1000 bytes of 0x00).
	zeros := make([]u8, 1000)
	defer delete(zeros)
	pz := codec.default_ccitt_params()
	pz.k = -1
	pz.columns = 16
	o2, e2 := codec.decode_ccitt(zeros, 1024, pz)
	defer delete(o2)
	testing.expect_value(t, e2, codec.Error.CCITT_Zero_Run_Bomb)

	// 3. Repeated zero-length runs on a single 1D line (White(0) Black(0) x 6).
	bw: Bit_Writer_MSB
	defer delete(bw.buf)
	for _ in 0 ..< 6 {
		enc_write_run(&bw, 0, 0)
		enc_write_run(&bw, 0, 1)
	}
	bw_flush(&bw)
	p1d := codec.default_ccitt_params()
	p1d.k = 0
	p1d.columns = 16
	o3, e3 := codec.decode_ccitt(bw.buf[:], 1024, p1d)
	defer delete(o3)
	testing.expect_value(t, e3, codec.Error.CCITT_Zero_Run_Bomb)

	// 4. Truncated G4 stream (valid row without EOFB when EndOfBlock=true).
	clear(&bw.buf)
	row := make([]u8, 16)
	defer delete(row)
	enc_row_2d(&bw, row, row)
	bw_flush(&bw)
	o4, e4 := codec.decode_ccitt(bw.buf[:], 1024, pz)
	defer delete(o4)
	testing.expect_value(t, e4, codec.Error.Truncated_Input)

	// 5. Missing required EndOfLine in G3 1D.
	p_eol := codec.default_ccitt_params()
	p_eol.k = 0
	p_eol.columns = 8
	p_eol.end_of_line = true
	o5, e5 := codec.decode_ccitt([]u8{0xFF, 0xFF}, 64, p_eol)
	defer delete(o5)
	testing.expect_value(t, e5, codec.Error.CCITT_Missing_EOL)
}

// ============================================================================
// DCTDecode Tests (Baseline, Progressive, CMYK/YCCK, 12-bit, SOF3, Downscale, ROI)
// ============================================================================

@(private="file")
make_test_image :: proc(w, h, channels, depth: int) -> image.Image {
	bps := 2 if depth > 8 else 1
	img := image.Image{
		width    = w,
		height   = h,
		channels = channels,
		depth    = depth,
		pixels   = make([dynamic]u8, w * h * channels * bps),
	}
	if depth == 8 {
		for y in 0 ..< h {
			for x in 0 ..< w {
				for c in 0 ..< channels {
					val := u8((x * 7 + y * 11 + c * 53) & 0xFF)
					img.pixels[(y * w + x) * channels + c] = val
				}
			}
		}
	} else {
		p16 := slice.reinterpret([]u16, img.pixels[:])
		for y in 0 ..< h {
			for x in 0 ..< w {
				for c in 0 ..< channels {
					val := u16(((x * 137 + y * 211 + c * 911) * 16) & 0xFFFF)
					p16[(y * w + x) * channels + c] = val
				}
			}
		}
	}
	return img
}

@(test)
test_dct_modes_cmyk_ycck_12bit_lossless_and_budgets :: proc(t: ^testing.T) {
	// 1. Baseline YCbCr (S420) & Progressive RGB & Grayscale (1-channel preserved!)
	rgb_img := make_test_image(48, 36, 3, 8)
	defer delete(rgb_img.pixels)

	gray_img := make_test_image(32, 24, 1, 8)
	defer delete(gray_img.pixels)

	{
		jbuf: [dynamic]u8
		defer delete(jbuf)
		testing.expect(t, jpeg.save_to_buffer(&jbuf, &rgb_img, {}, 90, .S420, .Baseline) == nil, "save baseline failed")
		res, err := codec.decode_dct(jbuf[:], 48 * 36 * 3)
		defer codec.dct_result_destroy(&res)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect_value(t, res.width, 48)
		testing.expect_value(t, res.height, 36)
		testing.expect_value(t, res.channels, 3)
		testing.expect_value(t, res.frame_type, image.JPEG_Marker.SOF0)

		// Budget 1 byte short must fail BEFORE allocating/returning full image.
		b_res, b_err := codec.decode_dct(jbuf[:], 48 * 36 * 3 - 1)
		defer codec.dct_result_destroy(&b_res)
		testing.expect_value(t, b_err, codec.Error.Output_Budget_Exceeded)
	}

	{
		jbuf: [dynamic]u8
		defer delete(jbuf)
		testing.expect(t, jpeg.save_to_buffer(&jbuf, &rgb_img, {}, 90, .S444, .Progressive) == nil, "save progressive failed")
		res, err := codec.decode_dct(jbuf[:], 48 * 36 * 3)
		defer codec.dct_result_destroy(&res)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect_value(t, res.frame_type, image.JPEG_Marker.SOF2)
		testing.expect_value(t, len(res.pixels), 48 * 36 * 3)
	}

	{
		jbuf: [dynamic]u8
		defer delete(jbuf)
		testing.expect(t, jpeg.save_to_buffer(&jbuf, &gray_img, {}, 95, .S444, .Baseline) == nil, "save gray failed")
		res, err := codec.decode_dct(jbuf[:], 32 * 24)
		defer codec.dct_result_destroy(&res)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect_value(t, res.channels, 1) // Must stay 1-channel Gray by default!
		testing.expect_value(t, res.color_space, image.JPEG_Color_Space.Gray)
	}

	// 2. CMYK and YCCK (with ColorTransform auto and explicit override)
	cmyk_img := make_test_image(24, 24, 4, 8)
	defer delete(cmyk_img.pixels)
	for cs in ([2]image.JPEG_Color_Space{.CMYK, .YCCK}) {
		jbuf: [dynamic]u8
		defer delete(jbuf)
		so := image.JPEG_Save_Options{color_space = cs}
		testing.expect(t, jpeg.save_to_buffer(&jbuf, &cmyk_img, {}, 95, .S444, .Baseline, so) == nil, "save CMYK/YCCK failed")

		res, err := codec.decode_dct(jbuf[:], 24 * 24 * 4)
		defer codec.dct_result_destroy(&res)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect_value(t, res.channels, 4)
		testing.expect_value(t, res.color_space, cs)

		// Verify ColorTransform = 0 override forces raw CMYK interpretation even on YCCK.
		if cs == .YCCK {
			dp := codec.default_dct_params()
			dp.color_transform = 0
			ov_res, ov_err := codec.decode_dct(jbuf[:], 24 * 24 * 4, dp)
			defer codec.dct_result_destroy(&ov_res)
			testing.expect_value(t, ov_err, codec.Error.None)
			testing.expect_value(t, ov_res.color_space, image.JPEG_Color_Space.CMYK)
		}
	}

	// 3. 12-bit Extended Sequential JPEG (both 0..4095 and expanded 16-bit)
	img16 := make_test_image(24, 16, 3, 16)
	defer delete(img16.pixels)
	{
		jbuf: [dynamic]u8
		defer delete(jbuf)
		testing.expect(t, jpeg.save_to_buffer(&jbuf, &img16, {}, 92, .S444, .Extended) == nil, "save 12-bit failed")

		res, err := codec.decode_dct(jbuf[:], 24 * 16 * 3 * 2)
		defer codec.dct_result_destroy(&res)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect_value(t, res.precision, 12)
		testing.expect_value(t, res.depth, 16)
		samples := slice.reinterpret([]u16, res.pixels)
		for v in samples {
			testing.expect(t, v <= 4095, "12-bit unexpanded sample exceeded 4095")
		}

		dp_exp := codec.default_dct_params()
		dp_exp.expand_12bit_to_16 = true
		res_exp, err_exp := codec.decode_dct(jbuf[:], 24 * 16 * 3 * 2, dp_exp)
		defer codec.dct_result_destroy(&res_exp)
		testing.expect_value(t, err_exp, codec.Error.None)
		testing.expect_value(t, res_exp.precision, 12)
	}

	// 4. Lossless SOF3 exact bit-for-bit round-trip
	{
		jbuf: [dynamic]u8
		defer delete(jbuf)
		so := image.JPEG_Save_Options{color_space = .RGB, lossless_predictor = .Best}
		testing.expect(t, jpeg.save_to_buffer(&jbuf, &rgb_img, {}, 100, .S444, .Lossless, so) == nil, "save SOF3 failed")
		res, err := codec.decode_dct(jbuf[:], 48 * 36 * 3)
		defer codec.dct_result_destroy(&res)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect_value(t, res.frame_type, image.JPEG_Marker.SOF3)
		testing.expect(t, bytes.equal(res.pixels, rgb_img.pixels[:]), "Lossless SOF3 must be bit-exact")
	}
}

@(test)
test_dct_downscaled_roi_and_corrupt_inputs :: proc(t: ^testing.T) {
	// Smooth gradient image so DCT-domain downscaling matches box-filtered full decode tightly.
	w, h := 64, 48
	img := image.Image{
		width    = w,
		height   = h,
		channels = 3,
		depth    = 8,
		pixels   = make([dynamic]u8, w * h * 3),
	}
	defer delete(img.pixels)
	for y in 0 ..< h {
		for x in 0 ..< w {
			img.pixels[(y * w + x) * 3 + 0] = u8(x * 3)
			img.pixels[(y * w + x) * 3 + 1] = u8(y * 5)
			img.pixels[(y * w + x) * 3 + 2] = u8((x + y) * 2)
		}
	}

	jbuf: [dynamic]u8
	defer delete(jbuf)
	testing.expect(t, jpeg.save_to_buffer(&jbuf, &img, {}, 95, .S420, .Baseline) == nil, "save failed")

	full, ferr := codec.decode_dct(jbuf[:], w * h * 3)
	defer codec.dct_result_destroy(&full)
	testing.expect_value(t, ferr, codec.Error.None)

	// Test downscale factors 2, 4, 8 with tight output budgets (smaller than full image!).
	for scale in ([?]int{2, 4, 8}) {
		dw := (w + scale - 1) / scale
		dh := (h + scale - 1) / scale
		budget := dw * dh * 3
		ds, derr := codec.decode_dct_downscaled(jbuf[:], scale, budget)
		defer codec.dct_result_destroy(&ds)
		testing.expect_value(t, derr, codec.Error.None)
		testing.expect_value(t, ds.width, dw)
		testing.expect_value(t, ds.height, dh)

		// Compare against spatial box-average of full decode (allow small rounding tolerance <= 3).
		for y in 0 ..< dh {
			for x in 0 ..< dw {
				for c in 0 ..< 3 {
					sum := 0
					cnt := 0
					for sy in y * scale ..< min(h, (y + 1) * scale) {
						for sx in x * scale ..< min(w, (x + 1) * scale) {
							sum += int(full.pixels[(sy * w + sx) * 3 + c])
							cnt += 1
						}
					}
					avg := sum / cnt
					got := int(ds.pixels[(y * dw + x) * 3 + c])
					testing.expect(t, abs(got - avg) <= 4, "DCT downscale accuracy out of tolerance")
				}
			}
		}

		// Budget 1 byte short fails cleanly.
		bds, berr := codec.decode_dct_downscaled(jbuf[:], scale, budget - 1)
		defer codec.dct_result_destroy(&bds)
		testing.expect_value(t, berr, codec.Error.Output_Budget_Exceeded)
	}

	// Test ROI helper with non-MCU-aligned bounds {x=5, y=7, w=23, h=19} and tight ROI budget.
	roi := codec.DCT_ROI{x = 5, y = 7, w = 23, h = 19}
	roi_budget := roi.w * roi.h * 3
	rres, rerr := codec.decode_dct_roi(jbuf[:], roi, roi_budget)
	defer codec.dct_result_destroy(&rres)
	testing.expect_value(t, rerr, codec.Error.None)
	testing.expect_value(t, rres.width, roi.w)
	testing.expect_value(t, rres.height, roi.h)
	for dy in 0 ..< roi.h {
		for dx in 0 ..< roi.w {
			for c in 0 ..< 3 {
				want := int(full.pixels[((roi.y + dy) * w + (roi.x + dx)) * 3 + c])
				got := int(rres.pixels[(dy * roi.w + dx) * 3 + c])
				testing.expect(t, abs(got - want) <= 2, "DCT ROI pixel mismatch vs full decode")
			}
		}
	}

	// Out-of-bounds ROI fails cleanly.
	bad_roi, brerr := codec.decode_dct_roi(jbuf[:], codec.DCT_ROI{x = w - 2, y = 0, w = 5, h = 5}, 1024)
	defer codec.dct_result_destroy(&bad_roi)
	testing.expect_value(t, brerr, codec.Error.Invalid_ROI)

	// Truncated JPEG (no SOS) & garbage header fail cleanly.
	trunc_res, terr := codec.decode_dct(jbuf[:12], 1024)
	defer codec.dct_result_destroy(&trunc_res)
	testing.expect(t, terr != .None, "truncated JPEG must fail")

	garb_res, gerr := codec.decode_dct([]u8{0x00, 0x01, 0x02, 0x03}, 1024)
	defer codec.dct_result_destroy(&garb_res)
	testing.expect_value(t, gerr, codec.Error.JPEG_Error)

	// Zero-leak tracking check for DCTDecode (normal + error).
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	t_res, t_err := codec.decode_dct_roi(jbuf[:], roi, roi_budget, codec.DEFAULT_DCT_PARAMS, alloc)
	testing.expect_value(t, t_err, codec.Error.None)
	codec.dct_result_destroy(&t_res)

	t_fail, t_ferr := codec.decode_dct(jbuf[:], 16, codec.DEFAULT_DCT_PARAMS, alloc)
	codec.dct_result_destroy(&t_fail)
	testing.expect_value(t, t_ferr, codec.Error.Output_Budget_Exceeded)

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_dct_s422_progressive_lossless_downscale_roi_and_pipeline :: proc(t: ^testing.T) {
	// 1. S422 subsampling (rectangular chroma 2:1) downscale & ROI + odd dimensions (37x29)
	w, h := 37, 29
	img := make_test_image(w, h, 3, 8)
	defer delete(img.pixels)
	j422: [dynamic]u8
	defer delete(j422)
	testing.expect(t, jpeg.save_to_buffer(&j422, &img, {}, 95, .S422, .Baseline) == nil, "save S422 failed")

	full, ferr := codec.decode_dct(j422[:], w * h * 3)
	defer codec.dct_result_destroy(&full)
	testing.expect_value(t, ferr, codec.Error.None)

	for scale in ([?]int{2, 4, 8}) {
		dw := (w + scale - 1) / scale
		dh := (h + scale - 1) / scale
		ds, derr := codec.decode_dct_downscaled(j422[:], scale, dw * dh * 3)
		defer codec.dct_result_destroy(&ds)
		testing.expect_value(t, derr, codec.Error.None)
		testing.expect_value(t, ds.width, dw)
		testing.expect_value(t, ds.height, dh)
	}

	roi := codec.DCT_ROI{x = 3, y = 5, w = 17, h = 13}
	r422, rerr := codec.decode_dct_roi(j422[:], roi, roi.w * roi.h * 3)
	defer codec.dct_result_destroy(&r422)
	testing.expect_value(t, rerr, codec.Error.None)
	for dy in 0 ..< roi.h {
		for dx in 0 ..< roi.w {
			for c in 0 ..< 3 {
				want := int(full.pixels[((roi.y + dy) * w + (roi.x + dx)) * 3 + c])
				got := int(r422.pixels[(dy * roi.w + dx) * 3 + c])
				testing.expect(t, abs(got - want) <= 2, "S422 ROI mismatch")
			}
		}
	}

	// 2. Progressive (SOF2) & Lossless (SOF3) downscale + ROI + strict_eoi
	jprog: [dynamic]u8
	defer delete(jprog)
	testing.expect(t, jpeg.save_to_buffer(&jprog, &img, {}, 90, .S444, .Progressive) == nil, "save prog failed")
	p_ds, p_err := codec.decode_dct_downscaled(jprog[:], 4, ((w + 3) / 4) * ((h + 3) / 4) * 3)
	defer codec.dct_result_destroy(&p_ds)
	testing.expect_value(t, p_err, codec.Error.None)

	jloss: [dynamic]u8
	defer delete(jloss)
	so := image.JPEG_Save_Options{color_space = .RGB, lossless_predictor = .Best}
	testing.expect(t, jpeg.save_to_buffer(&jloss, &img, {}, 100, .S444, .Lossless, so) == nil, "save SOF3 failed")
	l_roi, l_err := codec.decode_dct_roi(jloss[:], roi, roi.w * roi.h * 3)
	defer codec.dct_result_destroy(&l_roi)
	testing.expect_value(t, l_err, codec.Error.None)
	for dy in 0 ..< roi.h {
		for dx in 0 ..< roi.w {
			for c in 0 ..< 3 {
				want := img.pixels[((roi.y + dy) * w + (roi.x + dx)) * 3 + c]
				got := l_roi.pixels[(dy * roi.w + dx) * 3 + c]
				testing.expect_value(t, got, want)
			}
		}
	}

	// strict_eoi rejects missing trailing EOI marker.
	dp_strict := codec.default_dct_params()
	dp_strict.strict_eoi = true
	no_eoi_res, no_eoi_err := codec.decode_dct(j422[:len(j422) - 2], w * h * 3, dp_strict)
	defer codec.dct_result_destroy(&no_eoi_res)
	testing.expect_value(t, no_eoi_err, codec.Error.Truncated_Input)

	// 3. Pipeline ending in DCTDecode: ASCIIHex -> DCTDecode on small RGB JPEG!
	hex_jpeg := make([dynamic]u8, 0, len(jloss) * 2 + 1)
	defer delete(hex_jpeg)
	hex := "0123456789ABCDEF"
	for b in jloss {
		append(&hex_jpeg, hex[b >> 4], hex[b & 0xF])
	}
	append(&hex_jpeg, '>')

	pipe := []codec.Filter_Spec{
		{kind = .ASCIIHexDecode, params = codec.DEFAULT_DECODE_PARAMS, max_output_bytes = -1},
		{kind = .DCTDecode, params = codec.DEFAULT_DECODE_PARAMS, max_output_bytes = -1},
	}
	p_out, pipe_err := codec.decode_pipeline(pipe, hex_jpeg[:], w * h * 3)
	defer delete(p_out)
	testing.expect_value(t, pipe_err, codec.Error.None)
	testing.expect(t, bytes.equal(p_out, img.pixels[:]), "ASCIIHex -> DCTDecode pipeline mismatch")
}

@(test)
test_ccitt_damaged_rows_and_all_filter_dispatch_leaks :: proc(t: ^testing.T) {
	// G3 1D DamagedRowsBeforeError resync test:
	// Row 0 valid (8 white), Row 1 damaged (invalid code 000000001 -> <11 zeros? No, 0000000001x),
	// Row 2 valid (8 black). With damaged_rows_before_error = 1, Row 1 repeats Row 0 and Row 2 decodes cleanly!
	bw: Bit_Writer_MSB
	defer delete(bw.buf)
	row_w := [8]u8{0, 0, 0, 0, 0, 0, 0, 0}
	row_b := [8]u8{1, 1, 1, 1, 1, 1, 1, 1}
	bw_write_bits(&bw, 0x001, 12)
	enc_row_1d(&bw, row_w[:])
	bw_write_bits(&bw, 0x001, 12)
	bw_write_bits(&bw, 0b0000000010, 10) // Invalid 1D white code (8 zeros + 1 + 0 -> invalid)
	bw_write_bits(&bw, 0x001, 12)
	enc_row_1d(&bw, row_b[:])
	for _ in 0 ..< 6 {
		bw_write_bits(&bw, 0x001, 12)
	}
	bw_flush(&bw)

	p := codec.default_ccitt_params()
	p.k = 0
	p.columns = 8
	p.end_of_line = true
	p.black_is_1 = true
	p.damaged_rows_before_error = 1

	dec, derr := codec.decode_ccitt(bw.buf[:], 3, p)
	defer delete(dec)
	testing.expect_value(t, derr, codec.Error.None)
	testing.expect(t, bytes.equal(dec, {0x00, 0x00, 0xFF}), "DamagedRowsBeforeError resync mismatch")

	// If damaged_rows_before_error == 0, the damaged row fails immediately.
	p.damaged_rows_before_error = 0
	dec_fail, err_fail := codec.decode_ccitt(bw.buf[:], 3, p)
	defer delete(dec_fail)
	testing.expect_value(t, err_fail, codec.Error.CCITT_Invalid_Code)

	// Full zero-leak audit via decode_filter across ASCIIHex, ASCII85, RunLength, LZW, CCITT.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	o1, e1 := codec.decode_filter(.ASCIIHexDecode, transmute([]u8)string("4142>"), 8, codec.DEFAULT_DECODE_PARAMS, alloc)
	delete(o1, alloc)
	testing.expect_value(t, e1, codec.Error.None)

	o2, e2 := codec.decode_filter(.ASCII85Decode, transmute([]u8)string("z~>"), 8, codec.DEFAULT_DECODE_PARAMS, alloc)
	delete(o2, alloc)
	testing.expect_value(t, e2, codec.Error.None)

	o3, e3 := codec.decode_filter(.RunLengthDecode, {1, 'A', 'B', 128}, 8, codec.DEFAULT_DECODE_PARAMS, alloc)
	delete(o3, alloc)
	testing.expect_value(t, e3, codec.Error.None)

	dp_ccitt := codec.default_decode_params()
	dp_ccitt.ccitt = p
	dp_ccitt.ccitt.damaged_rows_before_error = 1
	o4, e4 := codec.decode_filter(.CCITTFaxDecode, bw.buf[:], 8, dp_ccitt, alloc)
	delete(o4, alloc)
	testing.expect_value(t, e4, codec.Error.None)

	// Error path leak audit.
	o5, e5 := codec.decode_filter(.CCITTFaxDecode, bw.buf[:], 2, dp_ccitt, alloc)
	delete(o5, alloc)
	testing.expect_value(t, e5, codec.Error.Output_Budget_Exceeded)

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_dct_arena_and_temp_allocator_8_conforme_cases :: proc(t: ^testing.T) {
	// Regression test for #102 (`8 cierre` crashes in `decode_dct`):
	// `exec_graphics.odin` calls `decode_dct` with `context.temp_allocator` (an arena allocator).
	// Previously `img.pixels = nil` wiped `img.pixels.allocator`, making `jpeg.destroy(img)` call
	// `_heap_free` on arena-allocated `Image` and `JPEG_Info` -> ASan SEGV/BUS!
	// Testing against a `mem.Arena` guarantees any allocator mismatch crashes immediately.
	arena_buf := make([]u8, 4 * 1024 * 1024)
	defer delete(arena_buf)
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf)
	arena_alloc := mem.arena_allocator(&arena)

	// Generate all 8 representative JPEG streams matching the 8 crashing conforme vectors:
	// 1. filtro_dct (baseline YCbCr 4:2:0)
	rgb_img := make_test_image(32, 24, 3, 8)
	defer delete(rgb_img.pixels)
	j_filtro_dct: [dynamic]u8
	defer delete(j_filtro_dct)
	testing.expect(t, jpeg.save_to_buffer(&j_filtro_dct, &rgb_img, {}, 90, .S420, .Baseline) == nil)

	// 2. jpeg_cmyk (4-channel CMYK + YCCK)
	cmyk_img := make_test_image(24, 24, 4, 8)
	defer delete(cmyk_img.pixels)
	j_cmyk: [dynamic]u8
	defer delete(j_cmyk)
	testing.expect(t, jpeg.save_to_buffer(&j_cmyk, &cmyk_img, {}, 92, .S444, .Baseline, image.JPEG_Save_Options{color_space = .CMYK}) == nil)

	// 3. jpeg_color (4:4:4 RGB/YCbCr)
	j_color: [dynamic]u8
	defer delete(j_color)
	testing.expect(t, jpeg.save_to_buffer(&j_color, &rgb_img, {}, 95, .S444, .Baseline, image.JPEG_Save_Options{color_space = .RGB}) == nil)

	// 4. jpeg_colortransform (YCCK forced to raw CMYK via ColorTransform=0 override)
	j_ct: [dynamic]u8
	defer delete(j_ct)
	testing.expect(t, jpeg.save_to_buffer(&j_ct, &cmyk_img, {}, 92, .S444, .Baseline, image.JPEG_Save_Options{color_space = .YCCK}) == nil)

	// 5. jpeg_progresivo (SOF2 progressive RGB)
	j_prog: [dynamic]u8
	defer delete(j_prog)
	testing.expect(t, jpeg.save_to_buffer(&j_prog, &rgb_img, {}, 90, .S420, .Progressive) == nil)

	// 6. mascara_jpeg (8-bit Grayscale SMask)
	gray_img := make_test_image(24, 24, 1, 8)
	defer delete(gray_img.pixels)
	j_mask: [dynamic]u8
	defer delete(j_mask)
	testing.expect(t, jpeg.save_to_buffer(&j_mask, &gray_img, {}, 95, .S444, .Baseline) == nil)

	// 7. mascara_jpeg_fina (narrow 1x32 grayscale mask)
	thin_img := make_test_image(1, 32, 1, 8)
	defer delete(thin_img.pixels)
	j_mask_thin: [dynamic]u8
	defer delete(j_mask_thin)
	testing.expect(t, jpeg.save_to_buffer(&j_mask_thin, &thin_img, {}, 95, .S444, .Baseline) == nil)

	// 8. progresivo_repetido (progressive grayscale + RGB repeated across arena & temp_allocator)
	j_prog_rep: [dynamic]u8
	defer delete(j_prog_rep)
	testing.expect(t, jpeg.save_to_buffer(&j_prog_rep, &gray_img, {}, 92, .S444, .Progressive) == nil)

	Case :: struct {
		name:     string,
		data:     []u8,
		params:   codec.DCT_Params,
		want_w:   int,
		want_h:   int,
		want_ch:  int,
		want_cs:  image.JPEG_Color_Space,
		budget:   int,
	}
	dp_ct0 := codec.default_dct_params()
	dp_ct0.color_transform = 0
	dp_gray := codec.default_dct_params()
	dp_gray.expand_grayscale_to_rgb = false

	cases := [?]Case{
		{"filtro_dct",          j_filtro_dct[:], codec.DEFAULT_DCT_PARAMS, 32, 24, 3, .YCbCr, 32 * 24 * 3},
		{"jpeg_cmyk",           j_cmyk[:],       codec.DEFAULT_DCT_PARAMS, 24, 24, 4, .CMYK,  24 * 24 * 4},
		{"jpeg_color",          j_color[:],      codec.DEFAULT_DCT_PARAMS, 32, 24, 3, .RGB,   32 * 24 * 3},
		{"jpeg_colortransform", j_ct[:],         dp_ct0,                   24, 24, 4, .CMYK,  24 * 24 * 4},
		{"jpeg_progresivo",     j_prog[:],       codec.DEFAULT_DCT_PARAMS, 32, 24, 3, .YCbCr, 32 * 24 * 3},
		{"mascara_jpeg",        j_mask[:],       dp_gray,                  24, 24, 1, .Gray,  24 * 24 * 1},
		{"mascara_jpeg_fina",   j_mask_thin[:],  dp_gray,                   1, 32, 1, .Gray,   1 * 32 * 1},
		{"progresivo_repetido", j_prog_rep[:],   dp_gray,                  24, 24, 1, .Gray,  24 * 24 * 1},
	}

	// Run all 8 under (a) mem.Arena, (b) context.temp_allocator, and (c) Tracking_Allocator.
	for tc in cases {
		mem.arena_free_all(&arena)
		res_a, err_a := codec.decode_dct(tc.data, tc.budget, tc.params, arena_alloc)
		testing.expect_value(t, err_a, codec.Error.None)
		testing.expect_value(t, res_a.width, tc.want_w)
		testing.expect_value(t, res_a.height, tc.want_h)
		testing.expect_value(t, res_a.channels, tc.want_ch)
		testing.expect_value(t, res_a.color_space, tc.want_cs)
		testing.expect_value(t, len(res_a.pixels), tc.budget)
		codec.dct_result_destroy(&res_a)

		// Also verify repeated temp_allocator path used by exec_graphics.odin + decode_filter dispatch.
		for _ in 0 ..< 2 {
			res_t, err_t := codec.decode_dct(tc.data, tc.budget, tc.params, context.temp_allocator)
			testing.expect_value(t, err_t, codec.Error.None)
			testing.expect_value(t, len(res_t.pixels), tc.budget)
			codec.dct_result_destroy(&res_t)

			fp := codec.default_decode_params()
			fp.dct = tc.params
			out_f, err_f := codec.decode_filter(.DCTDecode, tc.data, tc.budget, fp, context.temp_allocator)
			testing.expect_value(t, err_f, codec.Error.None)
			testing.expect_value(t, len(out_f), tc.budget)
			delete(out_f, context.temp_allocator)
		}

		// Budget-exceeded error cleanup path under mem.Arena too.
		res_over, err_over := codec.decode_dct(tc.data, tc.budget - 1, tc.params, arena_alloc)
		testing.expect_value(t, err_over, codec.Error.Output_Budget_Exceeded)
		codec.dct_result_destroy(&res_over)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		tr_alloc := mem.tracking_allocator(&track)
		res_tr, err_tr := codec.decode_dct(tc.data, tc.budget, tc.params, tr_alloc)
		testing.expect_value(t, err_tr, codec.Error.None)
		codec.dct_result_destroy(&res_tr)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

@(private="file")
make_minimal_solid_baseline_jpeg :: proc(width, height, n_comp: int, allocator := context.allocator) -> []u8 {
	// Constructs a minimal valid baseline JFIF JPEG with constant DC (+5 * quant[0]=8 -> Y=133)
	// and zero AC coefficients so >64MP JPEGs can be generated and decoded quickly under ASan.
	out := make([dynamic]u8, 0, 256, allocator)
	append(&out, 0xFF, 0xD8) // SOI
	// APP0 JFIF
	append(&out,
		0xFF, 0xE0, 0x00, 0x10,
		'J', 'F', 'I', 'F', 0x00,
		0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
	)
	// DQT (table 0, 8-bit, quant = 8 across all 64 coeffs)
	append(&out, 0xFF, 0xDB, 0x00, 0x43, 0x00)
	for _ in 0 ..< 64 {
		append(&out, 8)
	}
	// SOF0
	sof_len := u16(8 + 3 * n_comp)
	append(&out,
		0xFF, 0xC0,
		u8(sof_len >> 8), u8(sof_len & 0xFF),
		8,
		u8(height >> 8), u8(height & 0xFF),
		u8(width >> 8), u8(width & 0xFF),
		u8(n_comp),
	)
	if n_comp == 1 {
		append(&out, 1, 0x11, 0)
	} else {
		append(&out, 1, 0x22, 0) // S420 Y
		append(&out, 2, 0x11, 0) // S420 Cb
		append(&out, 3, 0x11, 0) // S420 Cr
	}
	// DHT: DC table 0 ({1-bit code 0 -> cat 0, 1-bit code 1 -> cat 3}) & AC table 0 ({0 -> EOB, 1 -> ZRL/unused})
	append(&out,
		0xFF, 0xC4, 0x00, 0x15, 0x00,
		2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
		0x00, 0x03,
	)
	append(&out,
		0xFF, 0xC4, 0x00, 0x15, 0x10,
		2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
		0x00, 0x01,
	)
	// SOS
	sos_len := u16(6 + 2 * n_comp)
	append(&out, 0xFF, 0xDA, u8(sos_len >> 8), u8(sos_len & 0xFF), u8(n_comp))
	for ci in 1 ..= n_comp {
		append(&out, u8(ci), 0x00)
	}
	append(&out, 0x00, 0x3F, 0x00)

	// Entropy stream: block 0 sets Y DC = +5 (bits `1` + `101` + `0` = `11010`), rest are 2 zero bits (`00`).
	total_blocks: int
	if n_comp == 1 {
		bx := (width + 7) / 8
		by := (height + 7) / 8
		total_blocks = bx * by
	} else {
		mcux := (width + 15) / 16
		mcuy := (height + 15) / 16
		total_blocks = mcux * mcuy * 6
	}
	total_bits := 5 + (total_blocks - 1) * 2
	entropy_bytes := (total_bits + 7) / 8
	start := len(out)
	resize(&out, start + entropy_bytes)
	out[start] = 0b11010000 // First 5 bits = 11010, followed by zero bits (never produces 0xFF).
	append(&out, 0xFF, 0xD9) // EOI
	return out[:]
}

@(test)
test_dct_gt64mp_downscaled_and_hostile_sof_guards :: proc(t: ^testing.T) {
	// 1. >64 MP JPEGs matching `escaneo` (8880x8560 = 76 MP) and `jpeg_gigante` (16000x16000 = 256 MP):
	//    - `probe_dct_info` must succeed via direct SOF marker parsing with 0 allocations.
	//    - Full `decode_dct` must fail with .Output_Budget_Exceeded under tight 64 MiB PDF-arena budget.
	//    - `decode_dct_downscaled` must succeed cleanly with exact downscaled dims & pixels and 0 leaks.
	Large_Case :: struct {
		w:      int,
		h:      int,
		n_comp: int,
		scales: []int,
	}
	large_cases := [?]Large_Case{
		{8880, 8560, 3, {8, 4, 2}},
		{16000, 16000, 3, {8}},
	}
	BUDGET_64MIB :: 64 * 1024 * 1024

	for lc in large_cases {
		jpg := make_minimal_solid_baseline_jpeg(lc.w, lc.h, lc.n_comp)
		defer delete(jpg)

		orig_alloc := context.allocator
		probe_track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&probe_track, orig_alloc)
		context.allocator = mem.tracking_allocator(&probe_track)
		info, perr := codec.probe_dct_info(jpg)
		context.allocator = orig_alloc
		testing.expect_value(t, probe_track.total_allocation_count, 0)
		testing.expect_value(t, len(probe_track.allocation_map), 0)
		mem.tracking_allocator_destroy(&probe_track)

		testing.expect_value(t, perr, codec.Error.None)
		testing.expect_value(t, info.width, lc.w)
		testing.expect_value(t, info.height, lc.h)
		testing.expect_value(t, info.channels, lc.n_comp)
		testing.expect_value(t, info.frame_type, image.JPEG_Marker.SOF0)
		testing.expect_value(t, info.progressive, false)
		testing.expect_value(t, info.arithmetic, false)
		testing.expect_value(t, info.has_sos, true)
		testing.expect_value(t, info.has_eoi, true)
		testing.expect_value(t, info.full_output_bytes, lc.w * lc.h * lc.n_comp)

		// Full decode under 64 MiB cap must fail cleanly BEFORE allocating pixels.
		over_res, over_err := codec.decode_dct(jpg, BUDGET_64MIB)
		defer codec.dct_result_destroy(&over_res)
		testing.expect_value(t, over_err, codec.Error.Output_Budget_Exceeded)

		for scale in lc.scales {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			tr_alloc := mem.tracking_allocator(&track)

			ds, derr := codec.decode_dct_downscaled(jpg, scale, BUDGET_64MIB, codec.DEFAULT_DCT_PARAMS, tr_alloc)
			testing.expect_value(t, derr, codec.Error.None)
			want_w := (lc.w + scale - 1) / scale
			want_h := (lc.h + scale - 1) / scale
			testing.expect_value(t, ds.width, want_w)
			testing.expect_value(t, ds.height, want_h)
			testing.expect_value(t, ds.channels, lc.n_comp)
			testing.expect_value(t, len(ds.pixels), want_w * want_h * lc.n_comp)

			// Verify representative corner/center pixels match Y=133, Cb=128, Cr=128 -> RGB(133,133,133).
			if len(ds.pixels) >= 3 {
				testing.expect(t, abs(int(ds.pixels[0]) - 133) <= 2, "top-left pixel R mismatch")
				testing.expect(t, abs(int(ds.pixels[1]) - 133) <= 2, "top-left pixel G mismatch")
				testing.expect(t, abs(int(ds.pixels[2]) - 133) <= 2, "top-left pixel B mismatch")
				mid := ((want_h / 2) * want_w + (want_w / 2)) * lc.n_comp
				testing.expect(t, abs(int(ds.pixels[mid + 0]) - 133) <= 2, "center pixel R mismatch")
				testing.expect(t, abs(int(ds.pixels[mid + 1]) - 133) <= 2, "center pixel G mismatch")
				testing.expect(t, abs(int(ds.pixels[mid + 2]) - 133) <= 2, "center pixel B mismatch")
				last := len(ds.pixels) - lc.n_comp
				testing.expect(t, abs(int(ds.pixels[last + 0]) - 133) <= 2, "bottom-right pixel mismatch")
			}

			codec.dct_result_destroy(&ds)
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			mem.tracking_allocator_destroy(&track)
		}
	}

	// 2. Direct SOF header probing: progressive (SOF2) & arithmetic (SOF9 / SOF10) flags + 0xFF fills.
	{
		prog_arith_cases := [?]struct {
			marker:      u8,
			want_marker: image.JPEG_Marker,
			want_prog:   bool,
			want_arith:  bool,
		}{
			{0xC2, .SOF2, true, false},
			{0xC9, .SOF9, false, true},
			{0xCA, .SOF10, true, true},
		}
		for pc in prog_arith_cases {
			// SOI + excess 0xFF fills (`jpeg_rellenos`-style) + SOF(100x200, 3ch) + SOS + EOI
			hdr := [?]u8{
				0xFF, 0xD8,
				0xFF, 0xFF, 0xFF, pc.marker,
				0x00, 0x11, 8,
				0x00, 0xC8, // height = 200
				0x00, 0x64, // width  = 100
				3,
				1, 0x22, 0,
				2, 0x11, 0,
				3, 0x11, 0,
				0xFF, 0xFF, 0xDA,
				0x00, 0x0C, 3, 1, 0x00, 2, 0x00, 3, 0x00, 0x00, 0x3F, 0x00,
				0x00,
				0xFF, 0xD9,
			}
			info, err := codec.probe_dct_info(hdr[:])
			testing.expect_value(t, err, codec.Error.None)
			testing.expect_value(t, info.width, 100)
			testing.expect_value(t, info.height, 200)
			testing.expect_value(t, info.channels, 3)
			testing.expect_value(t, info.frame_type, pc.want_marker)
			testing.expect_value(t, info.progressive, pc.want_prog)
			testing.expect_value(t, info.arithmetic, pc.want_arith)
			testing.expect_value(t, info.has_sos, true)
			testing.expect_value(t, info.has_eoi, true)
		}
	}

	// 3. `ancho_gigante` (65535x65535 = 4.29 GP) bomb rejection + hostile/truncated SOF & SOS guards:
	{
		giant_sof := [?]u8{
			0xFF, 0xD8,
			0xFF, 0xC0, 0x00, 0x11, 8,
			0xFF, 0xFF, // height = 65535
			0xFF, 0xFF, // width  = 65535
			3,
			1, 0x11, 0,
			2, 0x11, 0,
			3, 0x11, 0,
			0xFF, 0xDA, 0x00, 0x0C, 3, 1, 0x00, 2, 0x00, 3, 0x00, 0x00, 0x3F, 0x00,
			0xFF, 0xD9,
		}
		ginfo, gerr := codec.probe_dct_info(giant_sof[:])
		testing.expect_value(t, gerr, codec.Error.None)
		testing.expect_value(t, ginfo.width, 65535)
		testing.expect_value(t, ginfo.height, 65535)

		d1, e1 := codec.decode_dct(giant_sof[:], BUDGET_64MIB)
		defer codec.dct_result_destroy(&d1)
		testing.expect_value(t, e1, codec.Error.Output_Budget_Exceeded)

		// Even 1/8 downscale of 65535x65535x3 = 8192*8192*3 = 192 MiB > 64 MiB -> rejected upfront!
		d2, e2 := codec.decode_dct_downscaled(giant_sof[:], 8, BUDGET_64MIB)
		defer codec.dct_result_destroy(&d2)
		testing.expect_value(t, e2, codec.Error.Output_Budget_Exceeded)
	}

	// Hostile / malformed SOF & truncated SOS streams (`jpeg_cortado` / `jpeg_dos_marcos` / invalid geometry).
	Bad_Case :: struct {
		name:     string,
		bytes:    []u8,
		want_err: codec.Error,
	}
	bad_decode_cases := [?]Bad_Case{
		// Truncated right after SOI (`0xFF` dangling or incomplete marker)
		{"truncated_soi_marker", {0xFF, 0xD8, 0xFF}, .Truncated_Input},
		// Truncated inside SOF segment length/payload
		{"truncated_inside_sof", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 8, 0x00, 0x10}, .Truncated_Input},
		// Valid SOF but truncated before any SOS (`jpeg_cortado`-style)
		{"sof_without_sos", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 8, 0x00, 0x08, 0x00, 0x08, 1, 1, 0x11, 0}, .Truncated_Input},
		// Width == 0
		{"zero_width", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 8, 0x00, 0x08, 0x00, 0x00, 1, 1, 0x11, 0}, .JPEG_Error},
		// Zero channels / >4 channels
		{"zero_channels", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x08, 8, 0x00, 0x08, 0x00, 0x08, 0}, .JPEG_Error},
		{"five_channels", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x17, 8, 0x00, 0x08, 0x00, 0x08, 5, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0, 4, 0x11, 0, 5, 0x11, 0}, .JPEG_Error},
		// Sampling factor == 0
		{"zero_sampling", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 8, 0x00, 0x08, 0x00, 0x08, 1, 1, 0x01, 0}, .JPEG_Error},
		// Duplicate component IDs
		{"dup_comp_id", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0E, 8, 0x00, 0x08, 0x00, 0x08, 2, 1, 0x11, 0, 1, 0x11, 0}, .JPEG_Error},
		// SOF0 with 12-bit precision (invalid for baseline)
		{"sof0_12bit", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 12, 0x00, 0x08, 0x00, 0x08, 1, 1, 0x11, 0}, .JPEG_Error},
		// Non-hierarchical differential SOF5
		{"non_hier_sof5", {0xFF, 0xD8, 0xFF, 0xC5, 0x00, 0x0B, 8, 0x00, 0x08, 0x00, 0x08, 1, 1, 0x11, 0}, .JPEG_Error},
		// SOS before SOF
		{"sos_before_sof", {0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x08, 1, 1, 0x00, 0x00, 0x3F, 0x00}, .JPEG_Error},
		// Duplicate SOF before SOS (`jpeg_dos_marcos`)
		{"dup_sof", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 8, 0x00, 0x08, 0x00, 0x08, 1, 1, 0x11, 0, 0xFF, 0xC0, 0x00, 0x0B, 8, 0x00, 0x08, 0x00, 0x08, 1, 1, 0x11, 0}, .JPEG_Error},
		// Height == 0 without DNL marker
		{"height_zero_no_dnl", {0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 8, 0x00, 0x00, 0x00, 0x08, 1, 1, 0x11, 0, 0xFF, 0xDA, 0x00, 0x08, 1, 1, 0x00, 0x00, 0x3F, 0x00, 0xFF, 0xD9}, .JPEG_Error},
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tr_alloc := mem.tracking_allocator(&track)

	for bc in bad_decode_cases {
		if bc.name != "sof_without_sos" && bc.name != "height_zero_no_dnl" {
			_, perr := codec.probe_dct_info(bc.bytes)
			testing.expect_value(t, perr, bc.want_err)
		}
		res_d, derr := codec.decode_dct(bc.bytes, 1024, codec.DEFAULT_DCT_PARAMS, tr_alloc)
		codec.dct_result_destroy(&res_d)
		testing.expect_value(t, derr, bc.want_err)

		res_ds, dserr := codec.decode_dct_downscaled(bc.bytes, 2, 1024, codec.DEFAULT_DCT_PARAMS, tr_alloc)
		codec.dct_result_destroy(&res_ds)
		testing.expect_value(t, dserr, bc.want_err)

		res_roi, rerr := codec.decode_dct_roi(bc.bytes, codec.DCT_ROI{0, 0, 4, 4}, 1024, codec.DEFAULT_DCT_PARAMS, tr_alloc)
		codec.dct_result_destroy(&res_roi)
		if rerr != bc.want_err && rerr != .Invalid_ROI {
			testing.expect_value(t, rerr, bc.want_err)
		}
	}

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

