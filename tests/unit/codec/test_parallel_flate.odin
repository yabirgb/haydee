// Tests and multi-core benchmarks for rapidgzip-style parallel DEFLATE (`src/codec/parallel_flate.odin`).
package test_haydee_codec

import "core:bytes"
import "core:compress/deflate"
import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import codec "../../../src/codec"

// ============================================================================
// Deterministic Input Generators & Fixed-Huffman Multi-Block Helper
// ============================================================================

@(private="file")
_pf_fill_mixed_pattern :: proc(buf: []u8, seed: u32 = 0x1357_2468) {
	// Mix 48 KiB semi-random segments with 16 KiB repeated motifs so DEFLATE emits
	// dense Dynamic blocks with cross-block 32 KiB back-references.
	s := seed
	n := len(buf)
	for i := 0; i < n; i += 1 {
		blk := i >> 14
		if (blk & 3) == 3 && i >= 32768 {
			buf[i] = buf[i - 30000]
		} else {
			s = s * 1664525 + 1013904223
			buf[i] = u8((s >> 16) ~ u32(i * 17))
		}
	}
}

@(private="file")
_pf_bitrev :: proc "contextless" (v: u32, bits: u8) -> u32 {
	r: u32 = 0
	x := v
	for _ in 0 ..< bits {
		r = (r << 1) | (x & 1)
		x >>= 1
	}
	return r
}

@(private="file")
_PF_Bit_Writer_LSB :: struct {
	buf:     [dynamic]u8,
	bit_buf: u64,
	bit_cnt: u8,
}

@(private="file")
_pf_bw_write :: proc(w: ^_PF_Bit_Writer_LSB, val: u32, n: u8) {
	w.bit_buf |= u64(val) << w.bit_cnt
	w.bit_cnt += n
	for w.bit_cnt >= 8 {
		append(&w.buf, u8(w.bit_buf & 0xFF))
		w.bit_buf >>= 8
		w.bit_cnt -= 8
	}
}

@(private="file")
_pf_bw_align :: proc(w: ^_PF_Bit_Writer_LSB) {
	if w.bit_cnt > 0 {
		append(&w.buf, u8(w.bit_buf & 0xFF))
		w.bit_buf = 0
		w.bit_cnt = 0
	}
}

@(private="file")
_pf_fixed_emit_lit :: proc(w: ^_PF_Bit_Writer_LSB, sym: u32) {
	if sym <= 143 {
		_pf_bw_write(w, _pf_bitrev(0b0011_0000 + sym, 8), 8)
	} else if sym <= 255 {
		_pf_bw_write(w, _pf_bitrev(0b11001_0000 + (sym - 144), 9), 9)
	} else if sym <= 279 {
		_pf_bw_write(w, _pf_bitrev(sym - 256, 7), 7)
	} else {
		_pf_bw_write(w, _pf_bitrev(0b1100_0000 + (sym - 280), 8), 8)
	}
}

@(private="file")
_pf_build_fixed_multiblock_raw :: proc(num_blocks, lit_per_block, repeat_per_block: int) -> (compressed: []u8, expected: []u8) {
	w: _PF_Bit_Writer_LSB
	exp := make([dynamic]u8, 0, num_blocks * (lit_per_block + repeat_per_block))

	for b in 0 ..< num_blocks {
		bfinal: u32 = 1 if b + 1 == num_blocks else 0
		_pf_bw_write(&w, bfinal, 1)
		_pf_bw_write(&w, 1, 2) // BTYPE == 01 (Fixed Huffman)

		for j in 0 ..< lit_per_block {
			ch := u8(((b * 37 + j * 13) ~ (j >> 3)) & 0xFF)
			_pf_fixed_emit_lit(&w, u32(ch))
			append(&exp, ch)
		}

		// From block 1 onward, emit a cross-boundary back-reference (dist = 20000 > bytes_in_block!)
		// plus overlapping dist = 1 RLE to exercise symbolic 32 KiB markers across blocks.
		if len(exp) >= 25000 && repeat_per_block >= 16 {
			// Match len=16 -> sym 267 (base 15, extra 1 bit '1'), dist=16385 -> dsym 28 (extra 13 bits = 3615 => dist 20000)
			_pf_fixed_emit_lit(&w, 267)
			_pf_bw_write(&w, 1, 1)
			_pf_bw_write(&w, _pf_bitrev(28, 5), 5)
			_pf_bw_write(&w, 20000 - 16385, 13)
			src_off := len(exp) - 20000
			for k in 0 ..< 16 {
				append(&exp, exp[src_off + k])
			}
			// Overlapping dist=1 copy of last resolved/symbolic byte, length=8 -> sym 262 (0 extra), dist=1 -> dsym 0 (0 extra)
			_pf_fixed_emit_lit(&w, 262)
			_pf_bw_write(&w, _pf_bitrev(0, 5), 5)
			last_b := exp[len(exp) - 1]
			for _ in 0 ..< 8 {
				append(&exp, last_b)
			}
		}

		_pf_fixed_emit_lit(&w, 256) // EOB
	}
	_pf_bw_align(&w)
	return w.buf[:], exp[:]
}

// ============================================================================
// Tests
// ============================================================================

@(test)
test_parallel_flate_parity_stored_fixed_dynamic_and_mixed :: proc(t: ^testing.T) {
	// 1. Multi-block Stored (.Stored) stream in both .Zlib and .Raw
	in_stored := make([]u8, 420 * 1024)
	defer delete(in_stored)
	for i in 0 ..< len(in_stored) {
		in_stored[i] = u8((i * 193) ~ (i >> 9) ~ 0x5A)
	}
	z_stored: [dynamic]u8
	defer delete(z_stored)
	testing.expect(t, deflate.compress_zlib(&z_stored, in_stored, .Stored) == nil)

	pp_stored := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_stored.format = .Zlib
	pp_stored.num_threads = 4
	pp_stored.parallel_min_bytes = 64 * 1024
	pp_stored.task_raw_bytes = 64 * 1024

	out_stored, err_stored := codec.decode_flate_parallel(z_stored[:], len(in_stored), pp_stored)
	defer delete(out_stored)
	testing.expect_value(t, err_stored, codec.Error.None)
	testing.expect(t, bytes.equal(out_stored, in_stored), "parallel stored zlib mismatch")

	r_stored: [dynamic]u8
	defer delete(r_stored)
	testing.expect(t, deflate.compress_raw(&r_stored, in_stored, .Stored) == nil)
	pp_raw := pp_stored
	pp_raw.format = .Raw
	out_raw_stored, err_raw_stored := codec.decode_flate_parallel(r_stored[:], len(in_stored), pp_raw)
	defer delete(out_raw_stored)
	testing.expect_value(t, err_raw_stored, codec.Error.None)
	testing.expect(t, bytes.equal(out_raw_stored, in_stored), "parallel stored raw mismatch")

	// 2. Fixed Huffman multi-block raw stream with cross-chunk 20000-byte back-refs & RLE
	fixed_raw, fixed_exp := _pf_build_fixed_multiblock_raw(64, 1500, 24)
	defer delete(fixed_raw)
	defer delete(fixed_exp)

	pp_fixed := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_fixed.format = .Raw
	pp_fixed.num_threads = 4
	pp_fixed.parallel_min_bytes = 16 * 1024
	pp_fixed.task_raw_bytes = 24 * 1024

	out_fixed, err_fixed := codec.decode_flate_parallel(fixed_raw, len(fixed_exp) + 1024, pp_fixed)
	defer delete(out_fixed)
	testing.expect_value(t, err_fixed, codec.Error.None)
	testing.expect(t, bytes.equal(out_fixed, fixed_exp), "parallel fixed-huffman cross-chunk mismatch")

	// 3. Large Dynamic Huffman (> 2 MiB compressed -> triggers decode_flate automatic parallel dispatch!)
	dyn_src := make([]u8, 3_600_000)
	defer delete(dyn_src)
	_pf_fill_mixed_pattern(dyn_src)

	z_dyn: [dynamic]u8
	defer delete(z_dyn)
	testing.expect(t, deflate.compress_zlib(&z_dyn, dyn_src, .Default) == nil)
	testing.expect(t, len(z_dyn) >= codec.DEFAULT_PARALLEL_FLATE_MIN_BYTES, "expected >= 2 MiB compressed stream")

	// Sequential reference via core:compress/deflate
	seq_ref: [dynamic]u8
	defer delete(seq_ref)
	testing.expect(t, deflate.decompress_zlib(&seq_ref, z_dyn[:], len(dyn_src)) == nil)
	testing.expect(t, bytes.equal(seq_ref[:], dyn_src))

	// Automatic parallel dispatch through public decode_flate!
	par_auto, err_auto := codec.decode_flate(z_dyn[:], len(dyn_src), codec.DEFAULT_FLATE_PARAMS)
	defer delete(par_auto)
	testing.expect_value(t, err_auto, codec.Error.None)
	testing.expect(t, bytes.equal(par_auto, seq_ref[:]), "auto parallel decode_flate mismatch vs core:compress/deflate")

	// Explicit small-task multi-chunk split (`task_raw_bytes = 256 KiB` -> ~10 parallel tasks)
	pp_dyn := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_dyn.num_threads = 4
	pp_dyn.parallel_min_bytes = 256 * 1024
	pp_dyn.task_raw_bytes = 256 * 1024
	par_dyn, err_dyn := codec.decode_flate_parallel(z_dyn[:], len(dyn_src), pp_dyn)
	defer delete(par_dyn)
	testing.expect_value(t, err_dyn, codec.Error.None)
	testing.expect(t, bytes.equal(par_dyn, seq_ref[:]), "multi-chunk dynamic parity mismatch")
}

@(test)
test_parallel_flate_streaming_gigapixel_and_predictors :: proc(t: ^testing.T) {
	// 1. Gigapixel-style sparse + dense mixed stream (`32 MiB uniform + 4 MiB dense + 32 MiB uniform = 68 MiB`)
	// Decoded via `decode_flate_parallel_stream` with `max_inflight_out = 512 KiB` so workers pause
	// cleanly without ever materializing 68 MiB per worker or full output buffer!
	total_raw := 68 * 1024 * 1024
	src_giga := make([]u8, total_raw)
	defer delete(src_giga)
	// First 32 MiB: repeating 64-byte striped pattern; middle 4 MiB: noisy detail; last 32 MiB: zero run.
	for i in 0 ..< 32 * 1024 * 1024 {
		src_giga[i] = u8((i & 63) * 3)
	}
	_pf_fill_mixed_pattern(src_giga[32 * 1024 * 1024:36 * 1024 * 1024], 0xCAFE_BABE)

	z_giga: [dynamic]u8
	defer delete(z_giga)
	testing.expect(t, deflate.compress_zlib(&z_giga, src_giga, .Fastest) == nil)

	Stream_Verify :: struct {
		expected: []u8,
		offset:   int,
		max_chunk: int,
		mismatch: bool,
	}
	sv := Stream_Verify{expected = src_giga}
	verify_chunk :: proc(raw_ctx: rawptr, chunk: []u8) -> codec.Error {
		v := (^Stream_Verify)(raw_ctx)
		if len(chunk) > v.max_chunk {
			v.max_chunk = len(chunk)
		}
		if v.offset + len(chunk) > len(v.expected) {
			v.mismatch = true
			return .Output_Budget_Exceeded
		}
		if !bytes.equal(chunk, v.expected[v.offset:v.offset + len(chunk)]) {
			v.mismatch = true
			return .Invalid_Data
		}
		v.offset += len(chunk)
		return .None
	}

	pp_giga := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_giga.num_threads = 4
	pp_giga.parallel_min_bytes = 256 * 1024
	pp_giga.task_raw_bytes = 512 * 1024
	pp_giga.max_inflight_out = 512 * 1024 // Force paused-task resume path!

	total_out, g_err := codec.decode_flate_parallel_stream(z_giga[:], total_raw, verify_chunk, &sv, pp_giga)
	testing.expect_value(t, g_err, codec.Error.None)
	testing.expect_value(t, total_out, total_raw)
	testing.expect_value(t, sv.offset, total_raw)
	testing.expect(t, !sv.mismatch, "gigapixel streaming chunk mismatch")
	testing.expect(t, sv.max_chunk <= 1024 * 1024 + 512, "streaming slab size exceeded bound")

	// 2. Streaming PNG Predictor 15 (mixed None/Sub/Up/Average/Paeth) & TIFF Predictor 2 row sinks
	rows := 2048
	cols := 256
	colors := 4
	row_bytes := cols * colors // 1024 B/row -> 2 MiB image
	raw_px := make([]u8, rows * row_bytes)
	defer delete(raw_px)
	_pf_fill_mixed_pattern(raw_px, 0x9988_7766)

	// Encode PNG predicted stream locally
	paeth_fn :: proc "contextless" (a, b, c: u8) -> u8 {
		aa, bb, cc := i16(a), i16(b), i16(c)
		p := aa + bb - cc
		pa, pb, pc := abs(p - aa), abs(p - bb), abs(p - cc)
		if pa <= pb && pa <= pc { return a }
		if pb <= pc { return b }
		return c
	}
	png_raw := make([]u8, rows * (row_bytes + 1))
	defer delete(png_raw)
	prev := make([]u8, row_bytes)
	defer delete(prev)
	for r in 0 ..< rows {
		cur := raw_px[r * row_bytes:][:row_bytes]
		dst := png_raw[r * (row_bytes + 1):][:row_bytes + 1]
		ft := u8(r % 5)
		dst[0] = ft
		for i in 0 ..< row_bytes {
			a := cur[i - 4] if i >= 4 else 0
			b := prev[i]
			c := prev[i - 4] if i >= 4 else 0
			pred: u8
			switch ft {
			case 0: pred = 0
			case 1: pred = a
			case 2: pred = b
			case 3: pred = u8((u16(a) + u16(b)) >> 1)
			case 4: pred = paeth_fn(a, b, c)
			}
			dst[1 + i] = cur[i] - pred
		}
		copy(prev, cur)
	}

	z_png: [dynamic]u8
	defer delete(z_png)
	testing.expect(t, deflate.compress_zlib(&z_png, png_raw, .Default) == nil)

	Row_Verify :: struct {
		expected: []u8,
		row_len:  int,
		seen:     int,
		mismatch: bool,
	}
	rv := Row_Verify{expected = raw_px, row_len = row_bytes}
	check_row :: proc(raw_ctx: rawptr, row_idx: int, row: []u8) -> codec.Error {
		ctx := (^Row_Verify)(raw_ctx)
		if row_idx != ctx.seen || len(row) != ctx.row_len {
			ctx.mismatch = true
			return .Invalid_Data
		}
		if !bytes.equal(row, ctx.expected[row_idx * ctx.row_len:][:ctx.row_len]) {
			ctx.mismatch = true
			return .Invalid_Data
		}
		ctx.seen += 1
		return .None
	}

	pp_png := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_png.predictor = codec.Predictor_Params{predictor = 15, colors = 4, bits_per_component = 8, columns = cols}
	pp_png.num_threads = 4
	pp_png.parallel_min_bytes = 64 * 1024
	pp_png.task_raw_bytes = 96 * 1024

	png_written, png_err := codec.decode_flate_parallel_rows(z_png[:], len(raw_px), check_row, &rv, pp_png)
	testing.expect_value(t, png_err, codec.Error.None)
	testing.expect_value(t, png_written, len(raw_px))
	testing.expect_value(t, rv.seen, rows)
	testing.expect(t, !rv.mismatch, "PNG parallel rows mismatch")

	// Also verify TIFF Predictor 2 (colors=3, bpc=8) parallel row decode
	t_cols := 256
	t_rows := 1024
	t_rb := t_cols * 3
	t_raw := make([]u8, t_rows * t_rb)
	defer delete(t_raw)
	_pf_fill_mixed_pattern(t_raw, 0x5544_3322)
	t_enc := make([]u8, len(t_raw))
	defer delete(t_enc)
	copy(t_enc, t_raw)
	for r in 0 ..< t_rows {
		row := t_enc[r * t_rb:][:t_rb]
		for i := t_rb - 1; i >= 3; i -= 1 {
			row[i] -= row[i - 3]
		}
	}
	z_tiff: [dynamic]u8
	defer delete(z_tiff)
	testing.expect(t, deflate.compress_zlib(&z_tiff, t_enc, .Default) == nil)

	rv2 := Row_Verify{expected = t_raw, row_len = t_rb}
	pp_tiff := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_tiff.predictor = codec.Predictor_Params{predictor = 2, colors = 3, bits_per_component = 8, columns = t_cols}
	pp_tiff.num_threads = 4
	pp_tiff.parallel_min_bytes = 64 * 1024
	pp_tiff.task_raw_bytes = 96 * 1024
	t_written, t_err := codec.decode_flate_parallel_rows(z_tiff[:], len(t_raw), check_row, &rv2, pp_tiff)
	testing.expect_value(t, t_err, codec.Error.None)
	testing.expect_value(t, t_written, len(t_raw))
	testing.expect_value(t, rv2.seen, t_rows)
	testing.expect(t, !rv2.mismatch, "TIFF2 parallel rows mismatch")
}

@(test)
test_parallel_flate_errors_bombs_and_tracking_leaks :: proc(t: ^testing.T) {
	// Build a >= 300 KiB multi-block stream for error & bomb tests under parallel config.
	raw_data := make([]u8, 640 * 1024)
	defer delete(raw_data)
	_pf_fill_mixed_pattern(raw_data, 0x0F1E_2D3C)
	z_ok: [dynamic]u8
	defer delete(z_ok)
	testing.expect(t, deflate.compress_zlib(&z_ok, raw_data, .Default) == nil)

	pp := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp.num_threads = 4
	pp.parallel_min_bytes = 64 * 1024
	pp.task_raw_bytes = 64 * 1024
	pp.max_inflight_out = 128 * 1024

	// 1. Decompression bomb budgets (0, 1024, and 1 byte short of full output)
	for cap_b in ([?]int{0, 1024, len(raw_data) - 1}) {
		b_out, b_err := codec.decode_flate_parallel(z_ok[:], cap_b, pp)
		delete(b_out)
		testing.expect_value(t, b_err, codec.Error.Output_Budget_Exceeded)

		s_written, s_err := codec.decode_flate_parallel_stream(z_ok[:], cap_b, nil, nil, pp)
		testing.expect_value(t, s_err, codec.Error.Output_Budget_Exceeded)
		testing.expect_value(t, s_written, 0)
	}

	// 2. Corrupt Adler32 checksum
	z_bad_ck := make([]u8, len(z_ok))
	defer delete(z_bad_ck)
	copy(z_bad_ck, z_ok[:])
	z_bad_ck[len(z_bad_ck) - 1] ~= 0x01
	c_out, c_err := codec.decode_flate_parallel(z_bad_ck, len(raw_data), pp)
	delete(c_out)
	testing.expect_value(t, c_err, codec.Error.Checksum_Failed)

	// 3. Corrupt Zlib header & FDICT bit
	z_bad_hdr := make([]u8, len(z_ok))
	defer delete(z_bad_hdr)
	copy(z_bad_hdr, z_ok[:])
	z_bad_hdr[0] = 0x79 // CM != 8
	h_out, h_err := codec.decode_flate_parallel(z_bad_hdr, len(raw_data), pp)
	delete(h_out)
	testing.expect_value(t, h_err, codec.Error.Corrupt_Deflate_Stream)

	// 4. Truncated stream (both 1 byte short of Adler32 and mid-stream)
	for cut in ([?]int{len(z_ok) - 1, len(z_ok) / 2, 1}) {
		t_out, t_err := codec.decode_flate_parallel(z_ok[:cut], len(raw_data), pp)
		delete(t_out)
		testing.expect_value(t, t_err, codec.Error.Truncated_Input)
	}

	// 5. Strict Tracking_Allocator zero-leak check across normal + paused + error paths
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tr_alloc := mem.tracking_allocator(&track)

	ok_out, ok_err := codec.decode_flate_parallel(z_ok[:], len(raw_data), pp, tr_alloc)
	testing.expect_value(t, ok_err, codec.Error.None)
	testing.expect(t, bytes.equal(ok_out, raw_data))
	delete(ok_out, tr_alloc)

	fail_out, fail_err := codec.decode_flate_parallel(z_ok[:], len(raw_data) / 2, pp, tr_alloc)
	testing.expect_value(t, fail_err, codec.Error.Output_Budget_Exceeded)
	delete(fail_out, tr_alloc)

	ck_out, ck_err := codec.decode_flate_parallel(z_bad_ck, len(raw_data), pp, tr_alloc)
	testing.expect_value(t, ck_err, codec.Error.Checksum_Failed)
	delete(ck_out, tr_alloc)

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_parallel_flate_speed_benchmark :: proc(t: ^testing.T) {
	// Measure 1-core vs multi-core throughput and peak memory on a multi-MiB mixed deflate stream.
	size := 48 * 1024 * 1024 when ODIN_OPTIMIZATION_MODE == .Speed else 4 * 1024 * 1024
	raw_data := make([]u8, size)
	defer delete(raw_data)
	_pf_fill_mixed_pattern(raw_data, 0xFACE_B00C)

	z_buf: [dynamic]u8
	defer delete(z_buf)
	testing.expect(t, deflate.compress_zlib(&z_buf, raw_data, .Fastest) == nil)

	sink_noop :: proc(_: rawptr, _: []u8) -> codec.Error {
		return .None
	}

	pp1 := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp1.num_threads = 1
	pp1.parallel_min_bytes = 64 * 1024

	t0 := time.tick_now()
	w1, e1 := codec.decode_flate_parallel_stream(z_buf[:], size, sink_noop, nil, pp1)
	ms1 := time.duration_milliseconds(time.tick_since(t0))
	testing.expect_value(t, e1, codec.Error.None)
	testing.expect_value(t, w1, size)

	cores := max(1, os.get_processor_core_count())
	pp_n := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_n.num_threads = cores
	pp_n.parallel_min_bytes = 64 * 1024
	pp_n.task_raw_bytes = 1024 * 1024

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tr_alloc := mem.tracking_allocator(&track)

	t1 := time.tick_now()
	wn, en := codec.decode_flate_parallel_stream(z_buf[:], size, sink_noop, nil, pp_n, tr_alloc)
	msn := time.duration_milliseconds(time.tick_since(t1))
	testing.expect_value(t, en, codec.Error.None)
	testing.expect_value(t, wn, size)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)

	mb := f64(size) / (1024.0 * 1024.0)
	mbps1 := mb / max(ms1 / 1000.0, 1e-6)
	mbpsn := mb / max(msn / 1000.0, 1e-6)
	peak_mb := f64(track.peak_memory_allocated) / (1024.0 * 1024.0)
	fmt.eprintfln("parallel_flate bench (%d MiB out, %d bytes in, %d threads): 1T=%.2fms (%.1f MB/s) | %dT=%.2fms (%.1f MB/s, %.2fx) | peak_alloc=%.2f MiB",
		size / (1024 * 1024), len(z_buf), cores, ms1, mbps1, cores, msn, mbpsn, mbpsn / max(mbps1, 1e-6), peak_mb)
}

@(private="file")
_pf_maxrss_bytes :: proc() -> i64 {
	ru: posix.rusage
	if posix.getrusage(.SELF, &ru) != .OK {
		return 0
	}
	when ODIN_OS == .Darwin {
		return i64(ru.ru_maxrss)
	} else {
		return i64(ru.ru_maxrss) * 1024
	}
}

@(private="file")
_pf_skip_ws :: proc "contextless" (s: []u8, pos: int) -> int {
	p := pos
	for p < len(s) && (s[p] == ' ' || s[p] == '\t' || s[p] == '\r' || s[p] == '\n') {
		p += 1
	}
	return p
}

@(private="file")
_pf_read_int :: proc(s: []u8, pos: int) -> (val: int, next_pos: int, ok: bool) {
	p := _pf_skip_ws(s, pos)
	start := p
	for p < len(s) && s[p] >= '0' && s[p] <= '9' {
		p += 1
	}
	if p == start {
		return 0, pos, false
	}
	v, ok_p := strconv.parse_int(string(s[start:p]))
	return v, p, ok_p
}

@(private="file")
_pf_xref_obj_offset :: proc(pdf: []u8, target_obj: int) -> (off: int, ok: bool) {
	if target_obj < 0 || len(pdf) < 32 {
		return 0, false
	}
	tail_start := max(0, len(pdf) - 64 * 1024)
	tail := string(pdf[tail_start:])
	sxref_rel := strings.last_index(tail, "startxref")
	if sxref_rel < 0 {
		return 0, false
	}
	xref_off, _, ok_x := _pf_read_int(pdf, tail_start + sxref_rel + len("startxref"))
	if !ok_x || xref_off < 0 || xref_off + 4 >= len(pdf) {
		return 0, false
	}
	if string(pdf[xref_off:xref_off + 4]) != "xref" {
		return 0, false
	}
	p := _pf_skip_ws(pdf, xref_off + 4)
	for p < len(pdf) {
		if p + 7 <= len(pdf) && string(pdf[p:p + 7]) == "trailer" {
			break
		}
		first_obj, p1, ok1 := _pf_read_int(pdf, p)
		count, p2, ok2 := _pf_read_int(pdf, p1)
		if !ok1 || !ok2 || count < 0 {
			break
		}
		p = _pf_skip_ws(pdf, p2)
		if target_obj >= first_obj && target_obj < first_obj + count {
			entry_off := p + (target_obj - first_obj) * 20
			if entry_off + 18 <= len(pdf) && pdf[entry_off + 17] == 'n' {
				v, ok_v := strconv.parse_int(string(pdf[entry_off:entry_off + 10]))
				return v, ok_v
			}
			return 0, false
		}
		p += count * 20
	}
	return 0, false
}

@(private="file")
_pf_extract_pdf_stream_by_obj :: proc(pdf: []u8, obj_num: int) -> (stm: []u8, ok: bool) {
	off, ok_off := _pf_xref_obj_offset(pdf, obj_num)
	if !ok_off || off < 0 || off >= len(pdf) {
		return nil, false
	}
	hdr_end := min(len(pdf), off + 4096)
	hdr := string(pdf[off:hdr_end])
	stm_rel := strings.index(hdr, "stream")
	if stm_rel < 0 {
		return nil, false
	}
	data_start := off + stm_rel + len("stream")
	if data_start + 1 < len(pdf) && pdf[data_start] == '\r' && pdf[data_start + 1] == '\n' {
		data_start += 2
	} else if data_start < len(pdf) && (pdf[data_start] == '\r' || pdf[data_start] == '\n') {
		data_start += 1
	}

	// Parse /Length <val> or /Length <ref> 0 R directly inside object dictionary header.
	dict_txt := hdr[:stm_rel]
	len_rel := strings.last_index(dict_txt, "/Length")
	if len_rel < 0 {
		return nil, false
	}
	p := off + len_rel + len("/Length")
	n1, p1, ok1 := _pf_read_int(pdf, p)
	if !ok1 || n1 < 0 {
		return nil, false
	}
	stm_len := n1
	n2, p2, ok2 := _pf_read_int(pdf, p1)
	if ok2 && n2 == 0 {
		pr := _pf_skip_ws(pdf, p2)
		if pr < len(pdf) && pdf[pr] == 'R' {
			// Indirect /Length N 0 R
			len_off, ok_lo := _pf_xref_obj_offset(pdf, n1)
			if !ok_lo || len_off < 0 || len_off >= len(pdf) {
				return nil, false
			}
			l_hdr := string(pdf[len_off:min(len(pdf), len_off + 256)])
			obj_kw := strings.index(l_hdr, "obj")
			if obj_kw < 0 {
				return nil, false
			}
			val, _, ok_iv := _pf_read_int(pdf, len_off + obj_kw + len("obj"))
			if !ok_iv || val < 0 {
				return nil, false
			}
			stm_len = val
		}
	}

	if data_start + stm_len > len(pdf) {
		return nil, false
	}
	return pdf[data_start : data_start + stm_len], true
}

@(test)
test_parallel_flate_real_corpus_malla_and_gigapixel :: proc(t: ^testing.T) {
	MALLA_PATH :: "/tmp/pdf-arena/out/singularidad_malla.pdf"
	GIGA_PATH  :: "/tmp/pdf-arena/out/singularidad_gigapixel.pdf"
	if !os.exists(MALLA_PATH) || !os.exists(GIGA_PATH) {
		return
	}

	malla_map, merr := vmem.map_file_from_path(MALLA_PATH, {.Read})
	testing.expect_value(t, merr, vmem.Map_File_Error.None)
	defer vmem.unmap_file(malla_map)

	giga_map, gerr := vmem.map_file_from_path(GIGA_PATH, {.Read})
	testing.expect_value(t, gerr, vmem.Map_File_Error.None)
	defer vmem.unmap_file(giga_map)

	malla_s4, ok_m4 := _pf_extract_pdf_stream_by_obj(malla_map, 4)
	malla_s5, ok_m5 := _pf_extract_pdf_stream_by_obj(malla_map, 5)
	giga_s4, ok_g4 := _pf_extract_pdf_stream_by_obj(giga_map, 4)
	testing.expect(t, ok_m4 && len(malla_s4) > 50_000_000, "malla obj 4 stream extraction failed")
	testing.expect(t, ok_m5 && len(malla_s5) > 50_000_000, "malla obj 5 stream extraction failed")
	testing.expect(t, ok_g4 && len(giga_s4) > 2_000_000_000, "gigapixel obj 4 stream extraction failed")

	// 1. Decompress both 59 MB -> 63 MB Type 5 mesh Flate streams from `singularidad_malla.pdf`.
	Malla_Sink :: struct {
		bytes: u64,
		fnv:   u64,
	}
	malla_sink_proc :: proc(raw_ctx: rawptr, chunk: []u8) -> codec.Error {
		ms := (^Malla_Sink)(raw_ctx)
		ms.bytes += u64(len(chunk))
		if len(chunk) > 0 {
			ms.fnv ~= u64(chunk[0])
			ms.fnv *= 1099511628211
		}
		return .None
	}

	cores := max(1, os.get_processor_core_count())
	pp_malla := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_malla.num_threads = cores

	for stm, idx in ([2][]u8{malla_s4, malla_s5}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		tr_alloc := mem.tracking_allocator(&track)

		ms: Malla_Sink
		ms.fnv = 14695981039346656037
		t0 := time.tick_now()
		written, err := codec.decode_flate_parallel_stream(stm, 64 * 1024 * 1024, malla_sink_proc, &ms, pp_malla, tr_alloc)
		elapsed_ms := time.duration_milliseconds(time.tick_since(t0))

		testing.expect_value(t, err, codec.Error.None)
		testing.expect_value(t, written, 63_000_000)
		testing.expect_value(t, ms.bytes, u64(63_000_000))
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)

		peak_mb := f64(track.peak_memory_allocated) / (1024.0 * 1024.0)
		mem.tracking_allocator_destroy(&track)
		mibps := (f64(written) / (1024.0 * 1024.0)) / max(elapsed_ms / 1000.0, 1e-6)
		fmt.eprintfln("malla obj%d (%d MiB in -> %d MiB out, %dT): %.2f ms (%.1f MiB/s) | peak_heap=%.2f MiB",
			idx + 4, len(stm) / (1024 * 1024), written / (1024 * 1024), cores, elapsed_ms, mibps, peak_mb)
	}

	// 2. Decompress `singularidad_gigapixel.pdf` (2.79 GB Flate -> 6.44 GB 46341x46341 RGB + PNG Predictor 15)
	//    via `decode_flate_parallel_rows`, downsampling rows into a tiny 512x512 RGB buffer.
	GIGA_COLS :: 46341
	GIGA_ROWS :: 46341
	GIGA_BYTES :: GIGA_COLS * GIGA_ROWS * 3
	THUMB_DIM :: 512

	pp_giga := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	pp_giga.num_threads = cores
	pp_giga.predictor = codec.Predictor_Params{
		predictor          = 15,
		colors             = 3,
		bits_per_component = 8,
		columns            = GIGA_COLS,
	}

	when ODIN_OPTIMIZATION_MODE == .Speed && ODIN_SANITIZER_FLAGS == {} {
		Thumb_Ctx :: struct {
			rows_seen: int,
			bytes:     i64,
			thumb:     [THUMB_DIM * THUMB_DIM * 3]u8,
		}
		tctx := new(Thumb_Ctx)
		defer free(tctx)

		on_giga_row :: proc(raw_ctx: rawptr, row_idx: int, row: []u8) -> codec.Error {
			tc := (^Thumb_Ctx)(raw_ctx)
			tc.rows_seen += 1
			tc.bytes += i64(len(row))
			ty := (row_idx * THUMB_DIM) / GIGA_ROWS
			if ty >= 0 && ty < THUMB_DIM && (row_idx == 0 || ((row_idx * THUMB_DIM) / GIGA_ROWS) != (((row_idx - 1) * THUMB_DIM) / GIGA_ROWS)) {
				for tx in 0 ..< THUMB_DIM {
					sx := (tx * GIGA_COLS) / THUMB_DIM
					src_off := sx * 3
					dst_off := (ty * THUMB_DIM + tx) * 3
					tc.thumb[dst_off + 0] = row[src_off + 0]
					tc.thumb[dst_off + 1] = row[src_off + 1]
					tc.thumb[dst_off + 2] = row[src_off + 2]
				}
			}
			return .None
		}

		tg0 := time.tick_now()
		g_written, g_err := codec.decode_flate_parallel_rows(giga_s4, GIGA_BYTES, on_giga_row, tctx, pp_giga)
		g_ms := time.duration_milliseconds(time.tick_since(tg0))
		rss_mb := f64(_pf_maxrss_bytes()) / (1024.0 * 1024.0)

		testing.expect_value(t, g_err, codec.Error.None)
		testing.expect_value(t, g_written, GIGA_BYTES)
		testing.expect_value(t, tctx.rows_seen, GIGA_ROWS)
		testing.expect_value(t, tctx.bytes, i64(GIGA_BYTES))

		in_gib := f64(len(giga_s4)) / (1024.0 * 1024.0 * 1024.0)
		out_mib := f64(g_written) / (1024.0 * 1024.0)
		out_mibps := out_mib / max(g_ms / 1000.0, 1e-6)
		fmt.eprintfln("gigapixel (%dT, %.2f GiB mmap in -> %.2f GiB predicted RGB out): %.2f ms (%.1f MiB/s) | ru_maxrss=%.1f MiB",
			cores, in_gib, out_mib / 1024.0, g_ms, out_mibps, rss_mb)
	} else {
		// Under ASan / non-Speed builds, verify the first 32 rows of `gigapixel` cleanly through
		// streaming Flate + PNG Predictor 15 with strict Tracking_Allocator leak checking (<100ms).
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		tr_alloc := mem.tracking_allocator(&track)

		{
			br: bytes.Reader
			src_io := bytes.reader_init(&br, giga_s4)
			fl_dec: codec.Flate_Decoder
			testing.expect_value(t, codec.flate_init(&fl_dec, src_io, 8 * 1024 * 1024, .Zlib, tr_alloc), codec.Error.None)
			defer codec.flate_destroy(&fl_dec)

			fl_cs := codec.flate_stream(&fl_dec)
			fl_io := codec.codec_stream_as_io_reader(&fl_cs)
			pred_dec: codec.Predictor_Decoder
			testing.expect_value(t, codec.predictor_init(&pred_dec, fl_io, pp_giga.predictor, 8 * 1024 * 1024, tr_alloc), codec.Error.None)
			defer codec.predictor_destroy(&pred_dec)

			row_buf := make([]u8, GIGA_COLS * 3, tr_alloc)
			defer delete(row_buf, tr_alloc)
			for _ in 0 ..< 32 {
				got := 0
				for got < len(row_buf) {
					n, _, rerr := codec.predictor_read(&pred_dec, row_buf[got:])
					testing.expect_value(t, rerr, codec.Error.None)
					testing.expect(t, n > 0, "expected bytes from gigapixel row prefix")
					got += n
				}
			}
		}

		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}
