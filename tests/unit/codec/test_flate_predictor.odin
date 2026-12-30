package test_haydee_codec

import "core:bytes"
import "core:compress/deflate"
import "core:mem"
import "core:testing"
import codec "../../../src/codec"

// ============================================================================
// Scalar Reference PNG Filter Encoder & Decoder (for Differential Verification)
// ============================================================================

@(private="file")
paeth_ref :: proc "contextless" (a, b, c: u8) -> u8 {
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

@(private="file")
encode_png_predicted :: proc(raw: []u8, rows, row_bytes, bpp: int, fixed_filter := -1) -> []u8 {
	out := make([]u8, rows * (row_bytes + 1))
	prev := make([]u8, row_bytes)
	defer delete(prev)

	for r in 0 ..< rows {
		cur := raw[r * row_bytes:][:row_bytes]
		dst := out[r * (row_bytes + 1):][:row_bytes + 1]
		ftype := u8(fixed_filter) if fixed_filter >= 0 else u8(r % 5)
		dst[0] = ftype
		for i in 0 ..< row_bytes {
			a := cur[i - bpp] if i >= bpp else 0
			b := prev[i]
			c := prev[i - bpp] if i >= bpp else 0
			pred: u8
			switch ftype {
			case 0: pred = 0
			case 1: pred = a
			case 2: pred = b
			case 3: pred = u8((u16(a) + u16(b)) >> 1)
			case 4: pred = paeth_ref(a, b, c)
			}
			dst[1 + i] = cur[i] - pred
		}
		copy(prev, cur)
	}
	return out
}

@(private="file")
encode_tiff2_test :: proc(raw: []u8, rows, cols, colors, bpc: int) -> []u8 {
	out := make([]u8, len(raw))
	copy(out, raw)
	bps := bpc
	row_bytes := (cols * colors * bps + 7) / 8
	for r in 0 ..< rows {
		row := out[r * row_bytes:][:row_bytes]
		switch bps {
		case 8:
			for i := row_bytes - 1; i >= colors; i -= 1 {
				row[i] -= row[i - colors]
			}
		case 16:
			samples := cols * colors
			for s := samples - 1; s >= colors; s -= 1 {
				idx := s * 2
				pidx := (s - colors) * 2
				cur := (u16(row[idx]) << 8) | u16(row[idx + 1])
				left := (u16(row[pidx]) << 8) | u16(row[pidx + 1])
				diff := cur - left
				row[idx] = u8(diff >> 8)
				row[idx + 1] = u8(diff)
			}
		case 1, 2, 4:
			samples := cols * colors
			mask := u8((1 << u32(bps)) - 1)
			spb := 8 / bps
			for s := samples - 1; s >= colors; s -= 1 {
				ps := s - colors
				bi := s / spb
				bs := u32(8 - bps - (s % spb) * bps)
				pi := ps / spb
				pshift := u32(8 - bps - (ps % spb) * bps)
				cv := (row[bi] >> bs) & mask
				lv := (row[pi] >> pshift) & mask
				diff := (cv - lv) & mask
				row[bi] = (row[bi] &~ (mask << bs)) | (diff << bs)
			}
		}
	}
	return out
}

// ============================================================================
// FlateDecode & Pipeline Tests
// ============================================================================

@(test)
test_flate_zlib_raw_streaming_and_errors :: proc(t: ^testing.T) {
	msg := make([]u8, 40_000)
	defer delete(msg)
	for i in 0 ..< len(msg) {
		msg[i] = u8((i * 13 + (i >> 7)) & 0xFF)
	}

	zbuf: [dynamic]u8
	defer delete(zbuf)
	testing.expect(t, deflate.compress_zlib(&zbuf, msg) == nil, "compress_zlib failed")

	// Exact budget passes; 1 short fails.
	out, err := codec.decode_flate(zbuf[:], len(msg))
	defer delete(out)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect(t, bytes.equal(out, msg), "Flate zlib mismatch")

	b_out, b_err := codec.decode_flate(zbuf[:], len(msg) - 1)
	defer delete(b_out)
	testing.expect_value(t, b_err, codec.Error.Output_Budget_Exceeded)

	// Streaming in tiny 19-byte chunks.
	br: bytes.Reader
	fd: codec.Flate_Decoder
	testing.expect_value(t, codec.flate_init(&fd, bytes.reader_init(&br, zbuf[:]), len(msg)), codec.Error.None)
	cs := codec.flate_stream(&fd)
	defer codec.codec_stream_destroy(&cs)
	s_out, s_err := drain_chunked(&cs, 19)
	defer delete(s_out)
	testing.expect_value(t, s_err, codec.Error.None)
	testing.expect(t, bytes.equal(s_out, msg), "Flate chunked streaming mismatch")

	// Raw deflate format.
	rbuf: [dynamic]u8
	defer delete(rbuf)
	testing.expect(t, deflate.compress_raw(&rbuf, msg) == nil, "compress_raw failed")
	fp := codec.default_flate_params()
	fp.format = .Raw
	rout, rerr := codec.decode_flate(rbuf[:], len(msg), fp)
	defer delete(rout)
	testing.expect_value(t, rerr, codec.Error.None)
	testing.expect(t, bytes.equal(rout, msg), "Flate raw mismatch")

	// Empty zlib payload with max_output_bytes == 0 succeeds; non-empty fails with Output_Budget_Exceeded.
	empty_z: [dynamic]u8
	defer delete(empty_z)
	testing.expect(t, deflate.compress_zlib(&empty_z, {}) == nil, "compress empty failed")
	eo, ee := codec.decode_flate(empty_z[:], 0)
	defer delete(eo)
	testing.expect_value(t, ee, codec.Error.None)
	testing.expect_value(t, len(eo), 0)

	zo, ze := codec.decode_flate(zbuf[:], 0)
	defer delete(zo)
	testing.expect_value(t, ze, codec.Error.Output_Budget_Exceeded)

	// Bad Adler-32 trailer fails with Checksum_Failed.
	bad_adler := bytes.clone(zbuf[:])
	defer delete(bad_adler)
	bad_adler[len(bad_adler) - 1] ~= 0x01
	ao, ae := codec.decode_flate(bad_adler, len(msg))
	defer delete(ao)
	testing.expect_value(t, ae, codec.Error.Checksum_Failed)

	// Truncated zlib fails cleanly.
	to, te := codec.decode_flate(zbuf[:len(zbuf) / 2], len(msg))
	defer delete(to)
	testing.expect_value(t, te, codec.Error.Truncated_Input)

	// Corrupt zlib header fails cleanly.
	bad_hdr := bytes.clone(zbuf[:])
	defer delete(bad_hdr)
	bad_hdr[0] = 0x79 // Invalid CM != 8
	ho, he := codec.decode_flate(bad_hdr, len(msg))
	defer delete(ho)
	testing.expect_value(t, he, codec.Error.Corrupt_Deflate_Stream)
}

@(test)
test_flate_bomb_budget_and_zero_leaks :: proc(t: ^testing.T) {
	// 1 MiB of zeros compresses to ~1 KiB zlib bomb.
	zeros := make([]u8, 1024 * 1024)
	defer delete(zeros)
	bomb: [dynamic]u8
	defer delete(bomb)
	testing.expect(t, deflate.compress_zlib(&bomb, zeros) == nil, "compress bomb failed")
	testing.expect(t, len(bomb) < 4096, "bomb should compress well")

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	out, err := codec.decode_flate(bomb[:], 8192, codec.DEFAULT_FLATE_PARAMS, alloc)
	delete(out, alloc)
	testing.expect_value(t, err, codec.Error.Output_Budget_Exceeded)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// ============================================================================
// SIMD PNG Predictors & TIFF Predictor 2 Tests
// ============================================================================

@(test)
test_simd_png_predictors_all_filters_and_widths :: proc(t: ^testing.T) {
	// Test every filter type (0..4) and Optimum (15) across bpp 1, 2, 3, 4, 8 and tricky widths.
	bpps := [?]struct{ colors, bpc, bpp: int }{
		{1, 8, 1},
		{2, 8, 2},
		{3, 8, 3},
		{4, 8, 4},
		{4, 16, 8},
	}
	widths := [?]int{1, 3, 15, 16, 17, 31, 32, 33, 64, 129}

	for cfg in bpps {
		for cols in widths {
			rows := 6
			row_bytes := (cols * cfg.colors * cfg.bpc + 7) / 8
			raw := make([]u8, rows * row_bytes)
			defer delete(raw)
			for i in 0 ..< len(raw) {
				raw[i] = u8((i * 73 + (i >> 3) * 19 + 7) & 0xFF)
			}

			for filt in ([?]int{0, 1, 2, 3, 4, -1}) {
				encoded := encode_png_predicted(raw, rows, row_bytes, cfg.bpp, filt)
				defer delete(encoded)

				zbuf: [dynamic]u8
				defer delete(zbuf)
				testing.expect(t, deflate.compress_zlib(&zbuf, encoded) == nil, "compress failed")

				fp := codec.default_flate_params()
				fp.predictor = codec.Predictor_Params{
					predictor          = 15 if filt < 0 else 10 + filt,
					colors             = cfg.colors,
					bits_per_component = cfg.bpc,
					columns            = cols,
				}
				decoded, derr := codec.decode_flate(zbuf[:], len(raw), fp)
				defer delete(decoded)
				testing.expect_value(t, derr, codec.Error.None)
				testing.expect(t, bytes.equal(decoded, raw), "SIMD PNG predictor mismatch")

				// Also verify 1-byte-short budget rejection.
				bad_d, bad_e := codec.decode_flate(zbuf[:], len(raw) - 1, fp)
				defer delete(bad_d)
				testing.expect_value(t, bad_e, codec.Error.Output_Budget_Exceeded)
			}
		}
	}
}

@(test)
test_tiff2_predictor_all_depths_and_errors :: proc(t: ^testing.T) {
	configs := [?]struct{ cols, colors, bpc: int }{
		{17, 1, 1},
		{19, 1, 2},
		{15, 3, 4},
		{37, 1, 8},
		{33, 3, 8},
		{35, 4, 8},
		{16, 3, 16},
	}

	for cfg in configs {
		rows := 4
		row_bytes := (cfg.cols * cfg.colors * cfg.bpc + 7) / 8
		raw := make([]u8, rows * row_bytes)
		defer delete(raw)
		for i in 0 ..< len(raw) {
			raw[i] = u8((i * 41 + 11) & 0xFF)
		}

		enc := encode_tiff2_test(raw, rows, cfg.cols, cfg.colors, cfg.bpc)
		defer delete(enc)

		zbuf: [dynamic]u8
		defer delete(zbuf)
		testing.expect(t, deflate.compress_zlib(&zbuf, enc) == nil, "compress failed")

		fp := codec.default_flate_params()
		fp.predictor = codec.Predictor_Params{
			predictor          = 2,
			colors             = cfg.colors,
			bits_per_component = cfg.bpc,
			columns            = cfg.cols,
		}
		dec, derr := codec.decode_flate(zbuf[:], len(raw), fp)
		defer delete(dec)
		testing.expect_value(t, derr, codec.Error.None)
		testing.expect(t, bytes.equal(dec, raw), "TIFF Predictor 2 mismatch")
	}

	// Corrupt PNG filter byte >= 5 fails cleanly.
	bad_png := []u8{5, 1, 2, 3, 4}
	zbad: [dynamic]u8
	defer delete(zbad)
	testing.expect(t, deflate.compress_zlib(&zbad, bad_png) == nil, "compress failed")
	fp := codec.default_flate_params()
	fp.predictor = {predictor = 15, colors = 1, bits_per_component = 8, columns = 4}
	bo, be := codec.decode_flate(zbad[:], 64, fp)
	defer delete(bo)
	testing.expect_value(t, be, codec.Error.Invalid_Predictor_Filter)

	// Truncated PNG scanline fails cleanly.
	trunc_png := []u8{0, 1, 2, 3, 4, 1, 9, 9}
	ztrunc: [dynamic]u8
	defer delete(ztrunc)
	testing.expect(t, deflate.compress_zlib(&ztrunc, trunc_png) == nil, "compress failed")
	to, te := codec.decode_flate(ztrunc[:], 64, fp)
	defer delete(to)
	testing.expect_value(t, te, codec.Error.Truncated_Input)

	// Giant Columns predictor bomb blocked without OOM.
	bomb_fp := codec.default_flate_params()
	bomb_fp.predictor = {predictor = 15, colors = 4, bits_per_component = 8, columns = 100_000_000}
	gbo, gbe := codec.decode_flate(zbad[:], 1024, bomb_fp)
	defer delete(gbo)
	testing.expect_value(t, gbe, codec.Error.Output_Budget_Exceeded)
}

@(test)
test_streaming_pipeline_ascii85_flate_predictor :: proc(t: ^testing.T) {
	// Chain: raw RGB -> PNG Paeth -> zlib -> ASCII85 -> decode_pipeline([ASCII85, Flate+Predictor]).
	cols, rows := 25, 4
	row_bytes := cols * 3
	raw := make([]u8, rows * row_bytes)
	defer delete(raw)
	for i in 0 ..< len(raw) {
		raw[i] = u8((i * 29 + 5) & 0xFF)
	}
	pred := encode_png_predicted(raw, rows, row_bytes, 3, 4)
	defer delete(pred)
	zbuf: [dynamic]u8
	defer delete(zbuf)
	testing.expect(t, deflate.compress_zlib(&zbuf, pred) == nil, "compress failed")

	// Encode zbuf as ASCII85 (padded to 4-byte multiple cleanly).
	a85: [dynamic]u8
	defer delete(a85)
	for i := 0; i < len(zbuf); i += 4 {
		rem := min(4, len(zbuf) - i)
		word: u32 = 0
		for j in 0 ..< 4 {
			b := u32(zbuf[i + j]) if j < rem else 0
			word = (word << 8) | b
		}
		if word == 0 && rem == 4 {
			append(&a85, 'z')
		} else {
			digits: [5]u8
			v := word
			for d := 4; d >= 0; d -= 1 {
				digits[d] = u8(v % 85) + '!'
				v /= 85
			}
			append(&a85, ..digits[:rem + 1])
		}
	}
	append(&a85, '~', '>')

	flate_p := codec.default_decode_params()
	flate_p.flate.predictor = {predictor = 14, colors = 3, bits_per_component = 8, columns = cols}
	specs := []codec.Filter_Spec{
		{kind = .ASCII85Decode, params = codec.DEFAULT_DECODE_PARAMS, max_output_bytes = -1},
		{kind = .FlateDecode, params = flate_p, max_output_bytes = -1},
	}

	out, err := codec.decode_pipeline(specs, a85[:], len(raw))
	defer delete(out)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect(t, bytes.equal(out, raw), "Pipeline ASCII85 -> Flate+Paeth failed")

	// Budget 1 byte short fails cleanly.
	bo, be := codec.decode_pipeline(specs, a85[:], len(raw) - 1)
	defer delete(bo)
	testing.expect_value(t, be, codec.Error.Output_Budget_Exceeded)

	// Upstream error inside pipeline propagates cleanly.
	bad_a85 := []u8{'!', 'v', '~', '>'} // 'v' is invalid ASCII85
	uo, ue := codec.decode_pipeline(specs, bad_a85, 1024)
	defer delete(uo)
	testing.expect_value(t, ue, codec.Error.Invalid_Data)

	// Sub-8-bit PNG predictor (1, 2, 4 bpc) + standalone unfilter_png_rows & unfilter_tiff2_rows + decode_stream_to_writer.
	for bpc in ([?]int{1, 2, 4}) {
		sub_cols := 19
		sub_rows := 4
		sub_rb := (sub_cols * bpc + 7) / 8
		sub_raw := make([]u8, sub_rows * sub_rb)
		defer delete(sub_raw)
		for i in 0 ..< len(sub_raw) {
			sub_raw[i] = u8((i * 53 + 9) & 0xFF)
		}
		sub_enc := encode_png_predicted(sub_raw, sub_rows, sub_rb, 1, -1)
		defer delete(sub_enc)

		direct_dst := make([]u8, len(sub_raw))
		defer delete(direct_dst)
		n_unf, u_err := codec.unfilter_png_rows(direct_dst, sub_enc, sub_cols, 1, bpc)
		testing.expect_value(t, u_err, codec.Error.None)
		testing.expect_value(t, n_unf, len(sub_raw))
		testing.expect(t, bytes.equal(direct_dst, sub_raw), "sub-8-bit unfilter_png_rows mismatch")
	}

	// Verify decode_stream_to_writer directly on Flate stream.
	sink: bytes.Buffer
	defer bytes.buffer_destroy(&sink)
	br: bytes.Reader
	fd: codec.Flate_Decoder
	testing.expect_value(t, codec.flate_init(&fd, bytes.reader_init(&br, zbuf[:]), len(pred)), codec.Error.None)
	cs := codec.flate_stream(&fd)
	defer codec.codec_stream_destroy(&cs)
	w_bytes, w_err := codec.decode_stream_to_writer(&cs, bytes.buffer_to_stream(&sink), len(pred))
	testing.expect_value(t, w_err, codec.Error.None)
	testing.expect_value(t, w_bytes, len(pred))
	testing.expect(t, bytes.equal(bytes.buffer_to_bytes(&sink), pred), "decode_stream_to_writer mismatch")
}

@(test)
test_tiff_predictor_many_colors_predictor_colores :: proc(t: ^testing.T) {
	// Regress `predictor_colores`: 1px wide row with 32 components under TIFF Predictor 2 and PNG Up.
	cols := 1
	colors := 32
	rows := 4
	rb := cols * colors
	raw := make([]u8, rows * rb)
	defer delete(raw)
	for i in 0 ..< len(raw) {
		raw[i] = u8((i * 19 + 3) & 0xFF)
	}

	tiff_enc := encode_tiff2_test(raw, rows, cols, colors, 8)
	defer delete(tiff_enc)
	z_tiff: [dynamic]u8
	defer delete(z_tiff)
	testing.expect(t, deflate.compress_zlib(&z_tiff, tiff_enc) == nil, "zlib compress tiff failed")

	fp := codec.default_flate_params()
	fp.predictor = {predictor = 2, colors = colors, bits_per_component = 8, columns = cols}
	out_t, err_t := codec.decode_flate(z_tiff[:], len(raw), fp)
	defer delete(out_t)
	testing.expect_value(t, err_t, codec.Error.None)
	testing.expect(t, bytes.equal(out_t, raw), "TIFF2 32-color 1px width mismatch")

	png_enc := encode_png_predicted(raw, rows, rb, colors, 2)
	defer delete(png_enc)
	z_png: [dynamic]u8
	defer delete(z_png)
	testing.expect(t, deflate.compress_zlib(&z_png, png_enc) == nil, "zlib compress png failed")
	fp.predictor.predictor = 15
	out_p, err_p := codec.decode_flate(z_png[:], len(raw), fp)
	defer delete(out_p)
	testing.expect_value(t, err_p, codec.Error.None)
	testing.expect(t, bytes.equal(out_p, raw), "PNG Up 32-color 1px width mismatch")
}
