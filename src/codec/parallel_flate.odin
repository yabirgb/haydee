// Pure-Odin rapidgzip-style parallel DEFLATE/Zlib decoder with speculative block sync,
// symbolic 32 KiB back-reference resolution, bounded worker memory, and streaming row sinks.
package haydee_codec

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:os"
import "core:simd"
import "core:sync"
import "core:thread"

DEFAULT_PARALLEL_FLATE_MIN_BYTES :: 2 * 1024 * 1024 // Dispatch parallel inflate at >= 2 MiB compressed
DEFAULT_PARALLEL_TASK_RAW_BYTES  :: 2 * 1024 * 1024 // ~2 MiB compressed per task slice
MAX_SPECULATIVE_TASK_OUT_BYTES   :: 2 * 1024 * 1024 // Bound speculative per-worker output RAM (~150 MB RSS on gigapixel)
_STREAM_SLAB_EMIT_BYTES          :: 1 * 1024 * 1024 // Stream in 1 MiB concrete slabs when emitting/resuming
_FLATE_WIN_SIZE                  :: 32 * 1024
_FLATE_SYM_FLAG                  :: u16(0x8000)

Parallel_Flate_Params :: struct {
	format:             Flate_Format,
	predictor:          Predictor_Params,
	num_threads:        int, // 0 = auto (`os.get_processor_core_count()`)
	parallel_min_bytes: int, // 0 = DEFAULT_PARALLEL_FLATE_MIN_BYTES
	task_raw_bytes:     int, // 0 = DEFAULT_PARALLEL_TASK_RAW_BYTES
	max_inflight_out:   int, // 0 = MAX_SPECULATIVE_TASK_OUT_BYTES
}

DEFAULT_PARALLEL_FLATE_PARAMS :: Parallel_Flate_Params{
	format             = .Zlib,
	predictor          = DEFAULT_PREDICTOR_PARAMS,
	num_threads        = 0,
	parallel_min_bytes = DEFAULT_PARALLEL_FLATE_MIN_BYTES,
	task_raw_bytes     = DEFAULT_PARALLEL_TASK_RAW_BYTES,
	max_inflight_out   = MAX_SPECULATIVE_TASK_OUT_BYTES,
}

Flate_Chunk_Sink_Proc :: #type proc(ctx: rawptr, chunk: []u8) -> Error
Flate_Row_Sink_Proc   :: #type proc(ctx: rawptr, row_index: int, row: []u8) -> Error
Flate_Read_At_Proc    :: #type proc(ctx: rawptr, offset: i64, dst: []u8) -> (n: int, ok: bool)

// ============================================================================
// RFC 1950 Adler32 + RFC 1951 Bit Reader & Canonical 2-Level Huffman LUT
// ============================================================================

@(private="file")
_adler32_update :: proc "contextless" (adler: u32, data: []u8) -> u32 #no_bounds_check {
	BASE :: u32(65521)
	s1 := adler & 0xFFFF
	s2 := (adler >> 16) & 0xFFFF
	pos := 0
	n := len(data)
	w_lo := simd.u16x8{16, 15, 14, 13, 12, 11, 10, 9}
	w_hi := simd.u16x8{8, 7, 6, 5, 4, 3, 2, 1}

	for pos < n {
		// Process up to 5552 bytes (347 * 16 = 5552) per mod reduction (zero u32 overflow).
		blk := min(n - pos, 5552)
		end := pos + blk

		for pos + 16 <= end {
			v := intrinsics.unaligned_load((^simd.u8x16)(&data[pos]))
			v16 := (simd.u16x16)(v)
			lo := simd.swizzle(v16, 0, 1, 2, 3, 4, 5, 6, 7)
			hi := simd.swizzle(v16, 8, 9, 10, 11, 12, 13, 14, 15)
			bsum := u32(simd.reduce_add_ordered(simd.add(lo, hi)))
			wsum := u32(simd.reduce_add_ordered(simd.add(simd.mul(lo, w_lo), simd.mul(hi, w_hi))))
			s2 += 16 * s1 + wsum
			s1 += bsum
			pos += 16
		}

		for pos < end {
			s1 += u32(data[pos])
			s2 += s1
			pos += 1
		}
		s1 %= BASE
		s2 %= BASE
	}
	return (s2 << 16) | s1
}

@(private="file")
_adler32_combine :: proc "contextless" (adler1, adler2: u32, len2: int) -> u32 {
	if len2 <= 0 {
		return adler1
	}
	BASE :: u64(65521)
	rem := u64(len2) % BASE
	sum1 := u64(adler1 & 0xFFFF)
	sum2 := (rem * sum1) % BASE
	sum1 += u64(adler2 & 0xFFFF) + BASE - 1
	sum2 += u64(adler1 >> 16) + u64(adler2 >> 16) + BASE - rem
	sum1 %= BASE
	sum2 %= BASE
	return u32((sum2 << 16) | sum1)
}

@(private="file")
_Inf_BR :: struct {
	data:     []u8,
	byte_pos: int,
	bit_buf:  u64,
	bit_cnt:  u8,
}

@(private="file")
_br_init_at_bit :: proc "contextless" (data: []u8, bit_off: int) -> _Inf_BR {
	if bit_off < 0 {
		return _Inf_BR{data = data, byte_pos = len(data)}
	}
	bp := bit_off >> 3
	if bp >= len(data) {
		return _Inf_BR{data = data, byte_pos = len(data)}
	}
	skip := u8(bit_off & 7)
	br := _Inf_BR{
		data     = data,
		byte_pos = bp + 1,
		bit_buf  = u64(data[bp]) >> skip,
		bit_cnt  = 8 - skip,
	}
	_br_fill(&br)
	return br
}

@(private="file")
_br_fill :: #force_inline proc "contextless" (br: ^_Inf_BR) {
	for br.bit_cnt <= 56 && br.byte_pos < len(br.data) {
		br.bit_buf |= u64(br.data[br.byte_pos]) << br.bit_cnt
		br.bit_cnt += 8
		br.byte_pos += 1
	}
}

@(private="file")
_br_bit_pos :: #force_inline proc "contextless" (br: ^_Inf_BR) -> int {
	return br.byte_pos * 8 - int(br.bit_cnt)
}

@(private="file")
_br_read_bits :: #force_inline proc "contextless" (br: ^_Inf_BR, n: u8) -> (val: u32, ok: bool) {
	if n == 0 {
		return 0, true
	}
	if br.bit_cnt < n {
		_br_fill(br)
		if br.bit_cnt < n {
			return 0, false
		}
	}
	mask := (u64(1) << n) - 1
	val = u32(br.bit_buf & mask)
	br.bit_buf >>= n
	br.bit_cnt -= n
	return val, true
}

@(private="file")
_br_align_to_byte :: #force_inline proc "contextless" (br: ^_Inf_BR) {
	drop := br.bit_cnt & 7
	br.bit_buf >>= drop
	br.bit_cnt -= drop
}

@(private="file")
_br_reclaim_byte_pos :: #force_inline proc "contextless" (br: ^_Inf_BR) -> int {
	_br_align_to_byte(br)
	bp := br.byte_pos - int(br.bit_cnt >> 3)
	br.byte_pos = bp
	br.bit_buf = 0
	br.bit_cnt = 0
	return bp
}

_HUFF_PRIM_BITS :: 10
_HUFF_PRIM_SIZE :: 1 << _HUFF_PRIM_BITS
_HUFF_PRIM_MASK :: u64(_HUFF_PRIM_SIZE - 1)
_HUFF_MAX_BITS  :: 15
_HUFF_SUB_FLAG  :: u32(1) << 15

@(private="file")
_Huff_LUT :: struct {
	primary: [_HUFF_PRIM_SIZE]u32,
	sub:     [dynamic]u32,
}

@(private="file")
_huff_destroy :: proc(t: ^_Huff_LUT) {
	delete(t.sub)
	t^ = {}
}

@(private="file")
_bit_rev :: #force_inline proc "contextless" (code: u32, bits: u8) -> u32 {
	v := code
	r: u32 = 0
	for _ in 0 ..< bits {
		r = (r << 1) | (v & 1)
		v >>= 1
	}
	return r
}

@(private="file")
_huff_build :: proc(t: ^_Huff_LUT, lens: []u8, alloc: runtime.Allocator) -> (ok: bool) {
	bl_count: [_HUFF_MAX_BITS + 1]u16
	nonzero := 0
	max_len := 0
	for cl in lens {
		if cl > _HUFF_MAX_BITS {
			return false
		}
		if cl > 0 {
			bl_count[cl] += 1
			nonzero += 1
			if int(cl) > max_len {
				max_len = int(cl)
			}
		}
	}

	if nonzero == 0 {
		if t.sub.allocator.procedure != nil {
			clear(&t.sub)
		}
		mem.zero_slice(t.primary[:])
		return true
	}

	// RFC 1951 §3.2.2 Kraft inequality invariant (allow degenerate 1-code trees of length 1).
	kraft: u32 = 0
	for b in 1 ..= _HUFF_MAX_BITS {
		kraft += u32(bl_count[b]) << u32(_HUFF_MAX_BITS - b)
	}
	if kraft > (1 << _HUFF_MAX_BITS) {
		return false
	}
	if nonzero >= 2 && kraft != (1 << _HUFF_MAX_BITS) {
		return false
	}
	if nonzero == 1 && bl_count[1] != 1 {
		return false
	}

	if t.sub.allocator.procedure == nil {
		t.sub = make([dynamic]u32, 0, 256, alloc)
	} else {
		clear(&t.sub)
	}
	mem.zero_slice(t.primary[:])

	next_code: [_HUFF_MAX_BITS + 1]u32
	code: u32 = 0
	for bits in 1 ..= _HUFF_MAX_BITS {
		code = (code + u32(bl_count[bits - 1])) << 1
		next_code[bits] = code
	}

	// Track max sub-code length per 10-bit prefix for >10-bit codes.
	sub_bits_per_p10: [_HUFF_PRIM_SIZE]u8
	sym_codes: [288]u32
	for cl, sym in lens {
		if cl == 0 {
			continue
		}
		c := next_code[cl]
		next_code[cl] += 1
		rev := _bit_rev(c, cl)
		sym_codes[sym] = rev
		if cl <= _HUFF_PRIM_BITS {
			entry := u32(sym) | (u32(cl) << 9)
			step := u32(1) << cl
			for idx := rev; idx < _HUFF_PRIM_SIZE; idx += step {
				t.primary[idx] = entry
			}
		} else {
			p10 := rev & u32(_HUFF_PRIM_MASK)
			extra := cl - _HUFF_PRIM_BITS
			if extra > sub_bits_per_p10[p10] {
				sub_bits_per_p10[p10] = extra
			}
		}
	}

	// Reserve subtable ranges cleanly when long codes exist.
	for p10 in 0 ..< _HUFF_PRIM_SIZE {
		sb := sub_bits_per_p10[p10]
		if sb == 0 {
			continue
		}
		sub_off := len(t.sub)
		sz := 1 << sb
		rerr := resize(&t.sub, sub_off + sz)
		if rerr != nil {
			return false
		}
		mem.zero_slice(t.sub[sub_off:sub_off + sz])
		t.primary[p10] = (u32(sub_off) << 16) | (u32(sb) << 9) | _HUFF_SUB_FLAG
	}

	for cl, sym in lens {
		if cl <= _HUFF_PRIM_BITS {
			continue
		}
		rev := sym_codes[sym]
		p10 := rev & u32(_HUFF_PRIM_MASK)
		pe := t.primary[p10]
		sub_off := pe >> 16
		sb := u8((pe >> 9) & 15)
		sub_sz := u32(1) << sb
		step := u32(1) << (cl - _HUFF_PRIM_BITS)
		entry := u32(sym) | (u32(cl) << 9)
		for idx := rev >> _HUFF_PRIM_BITS; idx < sub_sz; idx += step {
			t.sub[sub_off + idx] = entry
		}
	}
	return true
}

@(private="file")
_huff_decode :: #force_inline proc "contextless" (br: ^_Inf_BR, t: ^_Huff_LUT) -> (sym: u16, ok: bool, truncated: bool) {
	if br.bit_cnt < _HUFF_MAX_BITS {
		_br_fill(br)
	}
	if br.bit_cnt == 0 {
		return 0, false, true
	}
	e := t.primary[br.bit_buf & _HUFF_PRIM_MASK]
	if (e & _HUFF_SUB_FLAG) == 0 {
		clen := u8((e >> 9) & 15)
		if clen == 0 {
			return 0, false, false
		}
		if clen > br.bit_cnt {
			return 0, false, true
		}
		sym = u16(e & 0x1FF)
		br.bit_buf >>= clen
		br.bit_cnt -= clen
		return sym, true, false
	}

	sub_off := int(e >> 16)
	sb := u8((e >> 9) & 15)
	sub_mask := (u64(1) << sb) - 1
	e2 := t.sub[sub_off + int((br.bit_buf >> _HUFF_PRIM_BITS) & sub_mask)]
	clen := u8((e2 >> 9) & 15)
	if clen == 0 {
		return 0, false, false
	}
	if clen > br.bit_cnt {
		return 0, false, true
	}
	sym = u16(e2 & 0x1FF)
	br.bit_buf >>= clen
	br.bit_cnt -= clen
	return sym, true, false
}

@(private="file", rodata)
_CL_ORDER := [19]u8{16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15}

@(private="file", rodata)
_LEN_BASE := [29]u16{
	3, 4, 5, 6, 7, 8, 9, 10,
	11, 13, 15, 17,
	19, 23, 27, 31,
	35, 43, 51, 59,
	67, 83, 99, 115,
	131, 163, 195, 227, 258,
}

@(private="file", rodata)
_LEN_EXTRA := [29]u8{
	0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1,
	2, 2, 2, 2,
	3, 3, 3, 3,
	4, 4, 4, 4,
	5, 5, 5, 5, 0,
}

@(private="file", rodata)
_DIST_BASE := [30]u16{
	1, 2, 3, 4, 5, 7, 9, 13, 17, 25,
	33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
	1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
}

@(private="file", rodata)
_DIST_EXTRA := [30]u8{
	0, 0, 0, 0, 1, 1, 2, 2, 3, 3,
	4, 4, 5, 5, 6, 6, 7, 7, 8, 8,
	9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
}

@(private="file")
_build_fixed_luts :: proc(lit_lut, dist_lut: ^_Huff_LUT, alloc: runtime.Allocator) -> bool {
	lit_lens: [288]u8
	for i in 0 ..< 144 { lit_lens[i] = 8 }
	for i in 144 ..< 256 { lit_lens[i] = 9 }
	for i in 256 ..< 280 { lit_lens[i] = 7 }
	for i in 280 ..< 288 { lit_lens[i] = 8 }
	dist_lens: [32]u8
	for &dl in dist_lens { dl = 5 }
	return _huff_build(lit_lut, lit_lens[:], alloc) && _huff_build(dist_lut, dist_lens[:], alloc)
}

@(private="file")
_parse_dynamic_luts :: proc(
	br: ^_Inf_BR,
	lit_lut, dist_lut, cl_lut: ^_Huff_LUT,
	alloc: runtime.Allocator,
) -> Error {
	hlit_r, ok1 := _br_read_bits(br, 5)
	hdist_r, ok2 := _br_read_bits(br, 5)
	hclen_r, ok3 := _br_read_bits(br, 4)
	if !ok1 || !ok2 || !ok3 {
		return .Truncated_Input
	}
	hlit := int(hlit_r) + 257
	hdist := int(hdist_r) + 1
	hclen := int(hclen_r) + 4
	if hlit > 286 || hdist > 32 || hclen > 19 {
		return .Corrupt_Deflate_Stream
	}

	cl_lens: [19]u8
	for i in 0 ..< hclen {
		v, ok_v := _br_read_bits(br, 3)
		if !ok_v {
			return .Truncated_Input
		}
		cl_lens[_CL_ORDER[i]] = u8(v)
	}
	if !_huff_build(cl_lut, cl_lens[:], alloc) {
		return .Corrupt_Deflate_Stream
	}

	total_codes := hlit + hdist
	code_lens: [286 + 32]u8
	idx := 0
	for idx < total_codes {
		csym, ok_c, trunc_c := _huff_decode(br, cl_lut)
		if !ok_c {
			return .Truncated_Input if trunc_c else .Corrupt_Deflate_Stream
		}
		switch csym {
		case 0 ..= 15:
			code_lens[idx] = u8(csym)
			idx += 1
		case 16:
			if idx == 0 {
				return .Corrupt_Deflate_Stream
			}
			rep_r, ok_r := _br_read_bits(br, 2)
			if !ok_r {
				return .Truncated_Input
			}
			rep := int(rep_r) + 3
			if idx + rep > total_codes {
				return .Corrupt_Deflate_Stream
			}
			prev := code_lens[idx - 1]
			for _ in 0 ..< rep {
				code_lens[idx] = prev
				idx += 1
			}
		case 17:
			rep_r, ok_r := _br_read_bits(br, 3)
			if !ok_r {
				return .Truncated_Input
			}
			rep := int(rep_r) + 3
			if idx + rep > total_codes {
				return .Corrupt_Deflate_Stream
			}
			idx += rep
		case 18:
			rep_r, ok_r := _br_read_bits(br, 7)
			if !ok_r {
				return .Truncated_Input
			}
			rep := int(rep_r) + 11
			if idx + rep > total_codes {
				return .Corrupt_Deflate_Stream
			}
			idx += rep
		case:
			return .Corrupt_Deflate_Stream
		}
	}

	if code_lens[256] == 0 {
		return .Corrupt_Deflate_Stream
	}
	if !_huff_build(lit_lut, code_lens[:hlit], alloc) {
		return .Corrupt_Deflate_Stream
	}
	if !_huff_build(dist_lut, code_lens[hlit:total_codes], alloc) {
		return .Corrupt_Deflate_Stream
	}
	return .None
}

// ============================================================================
// Speculative RapidGZip Block Finder
// ============================================================================

@(private="file")
_Block_Probe_Ctx :: struct {
	lit_lut:  _Huff_LUT,
	dist_lut: _Huff_LUT,
	cl_lut:   _Huff_LUT,
}

@(private="file")
_probe_ctx_destroy :: proc(pc: ^_Block_Probe_Ctx) {
	_huff_destroy(&pc.lit_lut)
	_huff_destroy(&pc.dist_lut)
	_huff_destroy(&pc.cl_lut)
}

// Validates a candidate DEFLATE block chain starting at `bit_off` without allocating output.
@(private="file")
_probe_block_chain :: proc(
	raw: []u8,
	bit_off: int,
	allow_fixed: bool,
	pc: ^_Block_Probe_Ctx,
	alloc: runtime.Allocator,
) -> bool {
	br := _br_init_at_bit(raw, bit_off)
	blocks_verified := 0

	for blocks_verified < 8 {
		bfinal_u, ok_f := _br_read_bits(&br, 1)
		btype_u, ok_t := _br_read_bits(&br, 2)
		if !ok_f || !ok_t {
			return false
		}
		if btype_u == 1 && !allow_fixed {
			return false
		}
		switch btype_u {
		case 3:
			return false
		case 0:
			// Stored block: require non-zero payload, zero padding bits, valid LEN == ~NLEN, and payload within raw.
			rem := br.bit_cnt & 7
			if rem != 0 {
				pad, ok_p := _br_read_bits(&br, rem)
				if !ok_p || pad != 0 {
					return false
				}
			}
			slen, ok_l := _br_read_bits(&br, 16)
			snlen, ok_nl := _br_read_bits(&br, 16)
			if !ok_l || !ok_nl || slen == 0 {
				return false
			}
			if (slen ~ snlen) != 0xFFFF {
				return false
			}
			cur_b := _br_reclaim_byte_pos(&br)
			if cur_b + int(slen) > len(raw) {
				return false
			}
			br = _br_init_at_bit(raw, (cur_b + int(slen)) * 8)
			blocks_verified += 1
			if bfinal_u == 1 {
				end_b := (cur_b + int(slen))
				return end_b == len(raw) || end_b + 4 == len(raw)
			}
			if blocks_verified >= 2 && _br_bit_pos(&br) - bit_off >= 4096 {
				return true
			}
		case 1, 2:
			if btype_u == 1 {
				if !_build_fixed_luts(&pc.lit_lut, &pc.dist_lut, alloc) {
					return false
				}
			} else {
				if _parse_dynamic_luts(&br, &pc.lit_lut, &pc.dist_lut, &pc.cl_lut, alloc) != .None {
					return false
				}
			}

			hit_eob := false
			for sym_steps := 0; sym_steps < 65536; sym_steps += 1 {
				sym, ok_s, _ := _huff_decode(&br, &pc.lit_lut)
				if !ok_s {
					return false
				}
				if sym < 256 {
					continue
				}
				if sym == 256 {
					hit_eob = true
					break
				}
				if sym >= 286 {
					return false
				}
				lidx := int(sym) - 257
				_, ok_lx := _br_read_bits(&br, _LEN_EXTRA[lidx])
				if !ok_lx {
					return false
				}
				dsym, ok_d, _ := _huff_decode(&br, &pc.dist_lut)
				if !ok_d || dsym >= 30 {
					return false
				}
				_, ok_dx := _br_read_bits(&br, _DIST_EXTRA[int(dsym)])
				if !ok_dx {
					return false
				}
				min_prev := 2 if allow_fixed else 1
				if _br_bit_pos(&br) - bit_off >= 4096 && blocks_verified >= min_prev {
					return true
				}
			}
			blocks_verified += 1
			if !hit_eob {
				// Survived 65536 valid Huffman symbols without any invalid symbol/distance!
				return true
			}
			if bfinal_u == 1 {
				end_b := (_br_bit_pos(&br) + 7) / 8
				return end_b <= len(raw) && len(raw) - end_b <= 4
			}
			min_blocks := 3 if allow_fixed else 2
			if _br_bit_pos(&br) - bit_off >= 1024 && blocks_verified >= min_blocks {
				return true
			}
		}
	}
	return _br_bit_pos(&br) - bit_off >= 256
}

@(private="file")
_find_deflate_sync_bit :: proc(
	raw: []u8,
	start_bit, end_bit: int,
	alloc: runtime.Allocator,
) -> (sync_bit: int, ok: bool) {
	if start_bit >= end_bit || len(raw) < 6 {
		return 0, false
	}
	pc: _Block_Probe_Ctx
	defer _probe_ctx_destroy(&pc)

	max_bit := min(end_bit, len(raw) * 8 - 32)
	if start_bit >= max_bit {
		return 0, false
	}

	// Pass 1: fast prefiltered scan for Dynamic (BTYPE == 10) and byte-aligned Stored (BTYPE == 00) blocks.
	for bit := start_bit; bit < max_bit; {
		if (bit & 7) == 0 && bit + 32 <= max_bit {
			idx := bit >> 3
			w := u32(raw[idx]) | (u32(raw[idx + 1]) << 8) | (u32(raw[idx + 2]) << 16) | (u32(raw[idx + 3]) << 24)
			for b in 0 ..< 8 {
				cand := bit + b
				if cand >= max_bit {
					break
				}
				v := w >> u32(b)
				btype := (v >> 1) & 3
				if btype == 2 {
					hlit_r := (v >> 3) & 31
					if hlit_r <= 29 {
						if _probe_block_chain(raw, cand, false, &pc, alloc) {
							return cand, true
						}
					}
				} else if btype == 0 {
					// Check potential byte-aligned stored block right at next byte boundary.
					rem := (8 - ((b + 3) & 7)) & 7
					if rem == 0 || ((v >> 3) & ((u32(1) << u32(rem)) - 1)) == 0 {
						len_byte := (cand + 3 + 7) >> 3
						if len_byte + 4 <= len(raw) {
							slen := u16(raw[len_byte]) | (u16(raw[len_byte + 1]) << 8)
							snlen := u16(raw[len_byte + 2]) | (u16(raw[len_byte + 3]) << 8)
							if (slen ~ snlen) == 0xFFFF && _probe_block_chain(raw, cand, false, &pc, alloc) {
								return cand, true
							}
						}
					}
				}
			}
			bit += 8
			continue
		}

		if _probe_block_chain(raw, bit, false, &pc, alloc) {
			return bit, true
		}
		bit += 1
	}

	// Pass 2: fallback scan for Fixed-Huffman-only streams (BTYPE == 01).
	for bit := start_bit; bit < max_bit; bit += 1 {
		idx := bit >> 3
		shift := u8(bit & 7)
		btype := (raw[idx] >> shift) & 7
		if shift >= 6 && idx + 1 < len(raw) {
			btype = u8(((u16(raw[idx]) | (u16(raw[idx + 1]) << 8)) >> shift) & 7)
		}
		if ((btype >> 1) & 3) == 1 {
			if _probe_block_chain(raw, bit, true, &pc, alloc) {
				return bit, true
			}
		}
	}

	return 0, false
}

// ============================================================================
// Resumable Inflate State & Speculative Symbolic / Concrete Output Task
// ============================================================================

@(private="file")
_Inflate_State :: struct {
	br:         _Inf_BR,
	in_block:   bool,
	bfinal:     bool,
	btype:      u8,
	stored_rem: int,
	lit_lut:    _Huff_LUT,
	dist_lut:   _Huff_LUT,
	cl_lut:     _Huff_LUT,
}

@(private="file")
_inflate_state_destroy :: proc(st: ^_Inflate_State) {
	_huff_destroy(&st.lit_lut)
	_huff_destroy(&st.dist_lut)
	_huff_destroy(&st.cl_lut)
	st^ = {}
}

@(private="file")
_Flate_Task :: struct {
	idx:             int,
	start_bit:       int,
	target_bit:      int,
	done:            bool,
	paused:          bool,
	hit_bfinal:      bool,
	end_bit:         int,
	err:             Error,

	// Symbolic prefix holds u16 entries (`>= 0x8000` => `-((sym & 0x7FFF) + 1)` pre-chunk ref)
	// until >= 32 KiB elapses past `last_marker_pos`; concrete tail holds `u8` directly.
	sym:             [dynamic]u16,
	last_marker_pos: int,
	switched:        bool,
	con:             [dynamic]u8,
	con_adler:       u32,
	has_con_adler:   bool,
	state:           _Inflate_State,
	owned_raw:       []u8,
	owned_raw_alloc: runtime.Allocator,
	raw_byte_off:    int,
}

@(private="file")
_task_destroy :: proc(t: ^_Flate_Task) {
	delete(t.sym)
	t.sym = nil
	delete(t.con)
	t.con = nil
	if len(t.owned_raw) > 0 {
		delete(t.owned_raw, t.owned_raw_alloc)
		t.owned_raw = nil
	}
	_inflate_state_destroy(&t.state)
}

@(private="file")
_spec_emit_byte :: #force_inline proc(t: ^_Flate_Task, b: u8) -> Error {
	if t.switched {
		if _, err := append(&t.con, b); err != nil {
			return .Allocation_Failed
		}
		return .None
	}
	if _, err := append(&t.sym, u16(b)); err != nil {
		return .Allocation_Failed
	}
	if len(t.sym) - 1 - t.last_marker_pos >= _FLATE_WIN_SIZE {
		t.switched = true
	}
	return .None
}

@(private="file")
_spec_emit_match :: proc(t: ^_Flate_Task, length, dist: int, is_chunk0: bool) -> Error {
	if dist <= 0 || dist > _FLATE_WIN_SIZE {
		return .Corrupt_Deflate_Stream
	}
	if t.switched {
		s_len := len(t.sym)
		c_len := len(t.con)
		total := s_len + c_len
		if total < dist {
			return .Corrupt_Deflate_Stream
		}
		// Fast non-overlapping copy inside concrete buffer when source is completely inside `con`.
		if dist >= length && c_len >= dist {
			old_len := c_len
			if rerr := resize(&t.con, old_len + length); rerr != nil {
				return .Allocation_Failed
			}
			copy(t.con[old_len:old_len + length], t.con[old_len - dist:old_len - dist + length])
			return .None
		}
		if rerr := resize(&t.con, c_len + length); rerr != nil {
			return .Allocation_Failed
		}
		cur := total
		for k in 0 ..< length {
			val: u8
			if cur >= s_len + dist {
				val = t.con[cur - s_len - dist]
			} else {
				val = u8(t.sym[cur - dist])
			}
			t.con[c_len + k] = val
			cur += 1
		}
		return .None
	}

	cur := len(t.sym)
	if rerr := resize(&t.sym, cur + length); rerr != nil {
		return .Allocation_Failed
	}
	for _ in 0 ..< length {
		if dist > cur {
			if is_chunk0 {
				return .Corrupt_Deflate_Stream
			}
			back := dist - cur
			if back > _FLATE_WIN_SIZE {
				return .Corrupt_Deflate_Stream
			}
			t.sym[cur] = _FLATE_SYM_FLAG | u16(back - 1)
			t.last_marker_pos = cur
		} else {
			v := t.sym[cur - dist]
			t.sym[cur] = v
			if v >= _FLATE_SYM_FLAG {
				t.last_marker_pos = cur
			}
		}
		cur += 1
	}
	if len(t.sym) - 1 - t.last_marker_pos >= _FLATE_WIN_SIZE {
		t.switched = true
	}
	return .None
}

@(private="file")
_decode_task_speculative :: proc(
	t: ^_Flate_Task,
	raw: []u8,
	max_out_bytes: int,
	alloc: runtime.Allocator,
	abort_flag: ^bool,
) {
	st := &t.state
	st.br = _br_init_at_bit(raw, t.start_bit)
	t.last_marker_pos = -1
	is_chunk0 := (t.idx == 0)
	if is_chunk0 {
		t.switched = true
	} else {
		t.sym = make([dynamic]u16, 0, min(65536, max_out_bytes / 2 + 1), alloc)
	}
	t.con = make([dynamic]u8, 0, min(65536, max_out_bytes + 1), alloc)

	out_mem_used :: #force_inline proc "contextless" (t: ^_Flate_Task) -> int {
		return len(t.sym) * 2 + len(t.con)
	}

	for {
		if abort_flag != nil && sync.atomic_load_explicit(abort_flag, .Relaxed) {
			return
		}
		if !st.in_block {
			if _br_bit_pos(&st.br) >= t.target_bit {
				t.end_bit = _br_bit_pos(&st.br)
				return
			}
			bf, ok_f := _br_read_bits(&st.br, 1)
			bt, ok_t := _br_read_bits(&st.br, 2)
			if !ok_f || !ok_t {
				t.err = .Truncated_Input
				return
			}
			st.bfinal = (bf == 1)
			st.btype = u8(bt)
			switch st.btype {
			case 3:
				t.err = .Corrupt_Deflate_Stream
				return
			case 0:
				_br_align_to_byte(&st.br)
				slen, ok_l := _br_read_bits(&st.br, 16)
				snlen, ok_nl := _br_read_bits(&st.br, 16)
				if !ok_l || !ok_nl {
					t.err = .Truncated_Input
					return
				}
				if (slen ~ snlen) != 0xFFFF {
					t.err = .Corrupt_Deflate_Stream
					return
				}
				cur_b := _br_reclaim_byte_pos(&st.br)
				if cur_b + int(slen) > len(raw) {
					t.err = .Truncated_Input
					return
				}
				st.stored_rem = int(slen)
				st.in_block = true
			case 1:
				if !_build_fixed_luts(&st.lit_lut, &st.dist_lut, alloc) {
					t.err = .Allocation_Failed
					return
				}
				st.in_block = true
			case 2:
				derr := _parse_dynamic_luts(&st.br, &st.lit_lut, &st.dist_lut, &st.cl_lut, alloc)
				if derr != .None {
					t.err = derr
					return
				}
				st.in_block = true
			}
		}

		if st.btype == 0 {
			for st.stored_rem > 0 {
				if max_out_bytes > 0 && out_mem_used(t) >= max_out_bytes {
					t.paused = true
					t.end_bit = _br_bit_pos(&st.br)
					return
				}
				take := st.stored_rem
				if max_out_bytes > 0 {
					rem_cap := max(1, max_out_bytes - out_mem_used(t))
					if !t.switched {
						rem_cap = max(1, rem_cap / 2)
					}
					take = min(take, rem_cap)
				}
				if st.br.byte_pos + take > len(raw) {
					t.err = .Truncated_Input
					return
				}
				chunk := raw[st.br.byte_pos:st.br.byte_pos + take]
				st.br.byte_pos += take
				st.stored_rem -= take
				if t.switched {
					if _, aerr := append(&t.con, ..chunk); aerr != nil {
						t.err = .Allocation_Failed
						return
					}
				} else {
					for b in chunk {
						if eerr := _spec_emit_byte(t, b); eerr != .None {
							t.err = eerr
							return
						}
					}
				}
			}
			st.in_block = false
			st.br = _br_init_at_bit(raw, st.br.byte_pos * 8)
			if st.bfinal {
				t.hit_bfinal = true
				t.end_bit = _br_bit_pos(&st.br)
				return
			}
			continue
		}

		// Huffman block decode (btype == 1 or 2)
		for {
			if max_out_bytes > 0 && out_mem_used(t) >= max_out_bytes {
				t.paused = true
				t.end_bit = _br_bit_pos(&st.br)
				return
			}
			sym, ok_s, trunc_s := _huff_decode(&st.br, &st.lit_lut)
			if !ok_s {
				t.err = .Truncated_Input if trunc_s else .Corrupt_Deflate_Stream
				return
			}
			if sym < 256 {
				if eerr := _spec_emit_byte(t, u8(sym)); eerr != .None {
					t.err = eerr
					return
				}
				continue
			}
			if sym == 256 {
				st.in_block = false
				if st.bfinal {
					t.hit_bfinal = true
					t.end_bit = _br_bit_pos(&st.br)
					return
				}
				break
			}
			if sym >= 286 {
				t.err = .Corrupt_Deflate_Stream
				return
			}
			lidx := int(sym) - 257
			lex, ok_lx := _br_read_bits(&st.br, _LEN_EXTRA[lidx])
			if !ok_lx {
				t.err = .Truncated_Input
				return
			}
			match_len := int(_LEN_BASE[lidx]) + int(lex)

			dsym, ok_d, trunc_d := _huff_decode(&st.br, &st.dist_lut)
			if !ok_d {
				t.err = .Truncated_Input if trunc_d else .Corrupt_Deflate_Stream
				return
			}
			if dsym >= 30 {
				t.err = .Corrupt_Deflate_Stream
				return
			}
			didx := int(dsym)
			dex, ok_dx := _br_read_bits(&st.br, _DIST_EXTRA[didx])
			if !ok_dx {
				t.err = .Truncated_Input
				return
			}
			dist := int(_DIST_BASE[didx]) + int(dex)

			if merr := _spec_emit_match(t, match_len, dist, is_chunk0); merr != .None {
				t.err = merr
				return
			}
		}
	}
}

// ============================================================================
// Streaming Concrete Emitter (32 KiB Sliding History + 1 MiB Slab Output)
// ============================================================================

@(private="file")
_Concrete_Emitter :: struct {
	slab:        [dynamic]u8, // [0 ..< _FLATE_WIN_SIZE]: prev 32 KiB tail; [_FLATE_WIN_SIZE ..< _FLATE_WIN_SIZE+pos]: pending
	win_filled:  int,         // 0 ..= _FLATE_WIN_SIZE
	pos:         int,         // Number of pending bytes starting at `_FLATE_WIN_SIZE`
	slab_limit:  int,         // Effective max chunk size before flush
	budget:      Output_Budget,
	adler:       u32,
	track_adler: bool,
	sink:        Flate_Chunk_Sink_Proc,
	sink_ctx:    rawptr,
	total_out:   int,
}

@(private="file")
_emitter_init :: proc(
	em: ^_Concrete_Emitter,
	max_output_bytes: int,
	track_adler: bool,
	sink: Flate_Chunk_Sink_Proc,
	sink_ctx: rawptr,
	alloc: runtime.Allocator,
) -> Error {
	b := budget_init(max_output_bytes) or_return
	slab_limit := clamp(max_output_bytes, 4096, _STREAM_SLAB_EMIT_BYTES)
	slab, aerr := make([dynamic]u8, _FLATE_WIN_SIZE + slab_limit + 512, alloc)
	if aerr != nil {
		return .Allocation_Failed
	}
	em^ = {
		slab        = slab,
		slab_limit  = slab_limit,
		budget      = b,
		adler       = 1,
		track_adler = track_adler,
		sink        = sink,
		sink_ctx    = sink_ctx,
	}
	return .None
}

@(private="file")
_emitter_destroy :: proc(em: ^_Concrete_Emitter) {
	delete(em.slab)
	em^ = {}
}

@(private="file")
_emitter_flush :: proc(em: ^_Concrete_Emitter) -> Error {
	if em.pos <= 0 {
		return .None
	}
	chunk := em.slab[_FLATE_WIN_SIZE:_FLATE_WIN_SIZE + em.pos]
	budget_consume(&em.budget, len(chunk)) or_return
	if em.track_adler {
		em.adler = _adler32_update(em.adler, chunk)
	}
	if em.sink != nil {
		em.sink(em.sink_ctx, chunk) or_return
	}
	em.total_out += len(chunk)

	// Slide trailing 32 KiB window down cleanly into slab[0..<_FLATE_WIN_SIZE].
	total_avail := em.win_filled + em.pos
	keep := min(_FLATE_WIN_SIZE, total_avail)
	src_end := _FLATE_WIN_SIZE + em.pos
	src_start := src_end - keep
	if keep > 0 && src_start < _FLATE_WIN_SIZE {
		// Copy from tail of previous window + new chunk cleanly.
		// Shift older window portion toward end of [0.._FLATE_WIN_SIZE) before copying new bytes.
		old_keep := keep - em.pos
		if old_keep > 0 {
			copy(em.slab[_FLATE_WIN_SIZE - keep:_FLATE_WIN_SIZE - em.pos], em.slab[_FLATE_WIN_SIZE - old_keep:_FLATE_WIN_SIZE])
		}
		copy(em.slab[_FLATE_WIN_SIZE - em.pos:_FLATE_WIN_SIZE], em.slab[_FLATE_WIN_SIZE:_FLATE_WIN_SIZE + em.pos])
	} else if keep > 0 {
		copy(em.slab[_FLATE_WIN_SIZE - keep:_FLATE_WIN_SIZE], em.slab[src_start:src_end])
	}
	em.win_filled = keep
	em.pos = 0
	return .None
}

@(private="file")
_emitter_push_concrete_with_adler :: proc(em: ^_Concrete_Emitter, data: []u8, chunk_adler: u32, has_adler: bool) -> Error {
	if len(data) == 0 {
		return .None
	}
	if !em.track_adler || !has_adler {
		return _emitter_push_concrete(em, data)
	}
	_emitter_flush(em) or_return
	budget_consume(&em.budget, len(data)) or_return
	em.adler = _adler32_combine(em.adler, chunk_adler, len(data))

	// Stream directly in slab_limit slices without copying into em.slab.
	if em.sink != nil {
		off := 0
		for off < len(data) {
			take := min(len(data) - off, em.slab_limit)
			em.sink(em.sink_ctx, data[off:off + take]) or_return
			off += take
		}
	}
	em.total_out += len(data)

	// Maintain trailing 32 KiB history window in em.slab[0..<_FLATE_WIN_SIZE].
	if len(data) >= _FLATE_WIN_SIZE {
		copy(em.slab[:_FLATE_WIN_SIZE], data[len(data) - _FLATE_WIN_SIZE:])
		em.win_filled = _FLATE_WIN_SIZE
	} else {
		keep := min(_FLATE_WIN_SIZE, em.win_filled + len(data))
		old_keep := keep - len(data)
		if old_keep > 0 {
			copy(em.slab[_FLATE_WIN_SIZE - keep:_FLATE_WIN_SIZE - len(data)], em.slab[_FLATE_WIN_SIZE - old_keep:_FLATE_WIN_SIZE])
		}
		copy(em.slab[_FLATE_WIN_SIZE - len(data):_FLATE_WIN_SIZE], data)
		em.win_filled = keep
	}
	return .None
}

@(private="file")
_emitter_push_concrete :: proc(em: ^_Concrete_Emitter, data: []u8) -> Error {
	if len(data) == 0 {
		return .None
	}
	if len(data) > em.budget.limit - em.budget.written - em.pos {
		return .Output_Budget_Exceeded
	}
	off := 0
	for off < len(data) {
		space := em.slab_limit - em.pos
		if space <= 0 {
			_emitter_flush(em) or_return
			space = em.slab_limit
		}
		take := min(len(data) - off, space)
		copy(em.slab[_FLATE_WIN_SIZE + em.pos:_FLATE_WIN_SIZE + em.pos + take], data[off:off + take])
		em.pos += take
		off += take
	}
	if em.pos >= em.slab_limit {
		_emitter_flush(em) or_return
	}
	return .None
}

@(private="file")
_emitter_push_resolved_sym :: proc(em: ^_Concrete_Emitter, sym: []u16) -> Error {
	if len(sym) == 0 {
		return .None
	}
	if len(sym) > em.budget.limit - em.budget.written - em.pos {
		return .Output_Budget_Exceeded
	}
	// Resolve against exact window state captured right BEFORE this chunk's symbolic bytes start!
	// Snapshot the <= 32 KiB tail before advancing `em.pos`.
	_emitter_flush(em) or_return
	prev_tail := em.slab[_FLATE_WIN_SIZE - em.win_filled:_FLATE_WIN_SIZE]
	tail_len := em.win_filled
	prev_snap: [_FLATE_WIN_SIZE]u8
	if tail_len > 0 {
		copy(prev_snap[:tail_len], prev_tail)
	}

	off := 0
	for off < len(sym) {
		if em.pos >= em.slab_limit {
			_emitter_flush(em) or_return
		}
		take := min(len(sym) - off, em.slab_limit - em.pos)
		dst := em.slab[_FLATE_WIN_SIZE + em.pos:_FLATE_WIN_SIZE + em.pos + take]
		for k in 0 ..< take {
			v := sym[off + k]
			if v < _FLATE_SYM_FLAG {
				dst[k] = u8(v)
			} else {
				back := int(v & 0x7FFF) + 1
				if back > tail_len {
					return .Corrupt_Deflate_Stream
				}
				dst[k] = prev_snap[tail_len - back]
			}
		}
		em.pos += take
		off += take
	}
	return .None
}

// Continues decoding from `st` (paused or stitch tail) straight into concrete `em` until
// `_br_bit_pos >= stop_bit` (at block boundary) or `BFINAL=1` finishes!
@(private="file")
_emitter_resume_inflate :: proc(
	em: ^_Concrete_Emitter,
	st: ^_Inflate_State,
	raw: []u8,
	stop_bit: int,
	alloc: runtime.Allocator,
) -> (end_bit: int, hit_bfinal: bool, err: Error) {
	for {
		if !st.in_block {
			if _br_bit_pos(&st.br) >= stop_bit {
				return _br_bit_pos(&st.br), false, .None
			}
			bf, ok_f := _br_read_bits(&st.br, 1)
			bt, ok_t := _br_read_bits(&st.br, 2)
			if !ok_f || !ok_t {
				return 0, false, .Truncated_Input
			}
			st.bfinal = (bf == 1)
			st.btype = u8(bt)
			switch st.btype {
			case 3:
				return 0, false, .Corrupt_Deflate_Stream
			case 0:
				_br_align_to_byte(&st.br)
				slen, ok_l := _br_read_bits(&st.br, 16)
				snlen, ok_nl := _br_read_bits(&st.br, 16)
				if !ok_l || !ok_nl {
					return 0, false, .Truncated_Input
				}
				if (slen ~ snlen) != 0xFFFF {
					return 0, false, .Corrupt_Deflate_Stream
				}
				cur_b := _br_reclaim_byte_pos(&st.br)
				if cur_b + int(slen) > len(raw) {
					return 0, false, .Truncated_Input
				}
				st.stored_rem = int(slen)
				st.in_block = true
			case 1:
				if !_build_fixed_luts(&st.lit_lut, &st.dist_lut, alloc) {
					return 0, false, .Allocation_Failed
				}
				st.in_block = true
			case 2:
				_parse_dynamic_luts(&st.br, &st.lit_lut, &st.dist_lut, &st.cl_lut, alloc) or_return
				st.in_block = true
			}
		}

		if st.btype == 0 {
			for st.stored_rem > 0 {
				if st.br.byte_pos >= len(raw) {
					return 0, false, .Truncated_Input
				}
				space := em.slab_limit - em.pos
				if space <= 0 {
					_emitter_flush(em) or_return
					space = em.slab_limit
				}
				take := min(st.stored_rem, min(space, len(raw) - st.br.byte_pos))
				if take > em.budget.limit - em.budget.written - em.pos {
					return 0, false, .Output_Budget_Exceeded
				}
				copy(em.slab[_FLATE_WIN_SIZE + em.pos:_FLATE_WIN_SIZE + em.pos + take], raw[st.br.byte_pos:st.br.byte_pos + take])
				em.pos += take
				st.br.byte_pos += take
				st.stored_rem -= take
			}
			st.in_block = false
			st.br = _br_init_at_bit(raw, st.br.byte_pos * 8)
			if st.bfinal {
				return _br_bit_pos(&st.br), true, .None
			}
			continue
		}

		for {
			if em.pos >= em.slab_limit {
				_emitter_flush(em) or_return
			}
			sym, ok_s, trunc_s := _huff_decode(&st.br, &st.lit_lut)
			if !ok_s {
				return 0, false, .Truncated_Input if trunc_s else .Corrupt_Deflate_Stream
			}
			if sym < 256 {
				if 1 > em.budget.limit - em.budget.written - em.pos {
					return 0, false, .Output_Budget_Exceeded
				}
				em.slab[_FLATE_WIN_SIZE + em.pos] = u8(sym)
				em.pos += 1
				continue
			}
			if sym == 256 {
				st.in_block = false
				if st.bfinal {
					return _br_bit_pos(&st.br), true, .None
				}
				break
			}
			if sym >= 286 {
				return 0, false, .Corrupt_Deflate_Stream
			}
			lidx := int(sym) - 257
			lex, ok_lx := _br_read_bits(&st.br, _LEN_EXTRA[lidx])
			if !ok_lx {
				return 0, false, .Truncated_Input
			}
			match_len := int(_LEN_BASE[lidx]) + int(lex)

			dsym, ok_d, trunc_d := _huff_decode(&st.br, &st.dist_lut)
			if !ok_d {
				return 0, false, .Truncated_Input if trunc_d else .Corrupt_Deflate_Stream
			}
			if dsym >= 30 {
				return 0, false, .Corrupt_Deflate_Stream
			}
			didx := int(dsym)
			dex, ok_dx := _br_read_bits(&st.br, _DIST_EXTRA[didx])
			if !ok_dx {
				return 0, false, .Truncated_Input
			}
			dist := int(_DIST_BASE[didx]) + int(dex)
			if dist <= 0 || dist > _FLATE_WIN_SIZE || dist > em.win_filled + em.pos {
				return 0, false, .Corrupt_Deflate_Stream
			}
			if match_len > em.budget.limit - em.budget.written - em.pos {
				return 0, false, .Output_Budget_Exceeded
			}

			cur := _FLATE_WIN_SIZE + em.pos
			if dist >= match_len {
				copy(em.slab[cur:cur + match_len], em.slab[cur - dist:cur - dist + match_len])
			} else {
				for k in 0 ..< match_len {
					em.slab[cur + k] = em.slab[cur + k - dist]
				}
			}
			em.pos += match_len
		}
	}
}

// ============================================================================
// Worker Coordination (Phase 1 Parallel Sync + Phase 2 Sliding Window)
// ============================================================================

@(private="file")
_read_at_exact :: proc(read_at: Flate_Read_At_Proc, read_ctx: rawptr, offset: i64, dst: []u8) -> (n: int, ok: bool) {
	total := 0
	for total < len(dst) {
		got, rok := read_at(read_ctx, offset + i64(total), dst[total:])
		if !rok || got <= 0 {
			return total, total > 0
		}
		total += got
	}
	return total, true
}

@(private="file")
_Sync_Shared :: struct {
	raw:          []u8,
	read_at:      Flate_Read_At_Proc,
	read_ctx:     rawptr,
	raw_base_off: i64,
	raw_len:      int,
	task_bytes:   int,
	num_tasks:    int,
	sync_bits:    []int,
	sync_ok:      []bool,
	mutex:        sync.Mutex,
	next_k:       int,
	alloc:        runtime.Allocator,
}

@(private="file")
_sync_worker_proc :: proc(raw_arg: rawptr) {
	sh := (^_Sync_Shared)(raw_arg)
	max_total_bit := sh.raw_len * 8
	win_buf: []u8
	if sh.read_at != nil {
		win_buf = make([]u8, sh.task_bytes + 64 * 1024, sh.alloc)
	}
	defer if len(win_buf) > 0 {
		delete(win_buf, sh.alloc)
	}
	for {
		sync.mutex_lock(&sh.mutex)
		k := sh.next_k
		sh.next_k += 1
		sync.mutex_unlock(&sh.mutex)
		if k >= sh.num_tasks {
			return
		}
		s_byte := k * sh.task_bytes
		s_bit := s_byte * 8
		e_bit := min((k + 1) * sh.task_bytes * 8, max_total_bit)
		if sh.read_at != nil {
			want := min(len(win_buf), sh.raw_len - s_byte)
			if want < 6 {
				continue
			}
			got, ok_r := _read_at_exact(sh.read_at, sh.read_ctx, sh.raw_base_off + i64(s_byte), win_buf[:want])
			if !ok_r || got < 6 {
				continue
			}
			local_end_bit := min(e_bit - s_bit, got * 8)
			if bit, ok := _find_deflate_sync_bit(win_buf[:got], 0, local_end_bit, sh.alloc); ok {
				sh.sync_bits[k] = s_bit + bit
				sh.sync_ok[k] = true
			}
		} else {
			if bit, ok := _find_deflate_sync_bit(sh.raw, s_bit, e_bit, sh.alloc); ok {
				sh.sync_bits[k] = bit
				sh.sync_ok[k] = true
			}
		}
	}
}

@(private="file")
_Decode_Coord :: struct {
	raw:           []u8,
	read_at:       Flate_Read_At_Proc,
	read_ctx:      rawptr,
	raw_base_off:  i64,
	raw_len:       int,
	tasks:         []_Flate_Task,
	max_task_out:  int,
	compute_adler: bool,
	alloc:         runtime.Allocator,
	mutex:         sync.Mutex,
	cond_worker:   sync.Cond,
	cond_emitter:  sync.Cond,
	next_dispatch: int,
	emit_idx:      int,
	max_inflight:  int,
	abort:         bool,
}

@(private="file")
_decode_worker_proc :: proc(raw_arg: rawptr) {
	c := (^_Decode_Coord)(raw_arg)
	for {
		sync.mutex_lock(&c.mutex)
		for !sync.atomic_load_explicit(&c.abort, .Relaxed) && c.next_dispatch < len(c.tasks) && (c.next_dispatch - c.emit_idx) >= c.max_inflight {
			sync.cond_wait(&c.cond_worker, &c.mutex)
		}
		if sync.atomic_load_explicit(&c.abort, .Relaxed) || c.next_dispatch >= len(c.tasks) {
			sync.mutex_unlock(&c.mutex)
			return
		}
		tidx := c.next_dispatch
		c.next_dispatch += 1
		sync.mutex_unlock(&c.mutex)

		tk := &c.tasks[tidx]
		if c.read_at != nil {
			s_byte := tk.start_bit >> 3
			e_byte := min(((tk.target_bit + 7) >> 3) + 64 * 1024, c.raw_len)
			want := max(e_byte - s_byte, 0)
			if want <= 0 {
				tk.err = .Truncated_Input
			} else {
				buf, berr := make([]u8, want, c.alloc)
				if berr != nil {
					tk.err = .Allocation_Failed
				} else {
					got, ok_r := _read_at_exact(c.read_at, c.read_ctx, c.raw_base_off + i64(s_byte), buf)
					if !ok_r || got <= 0 {
						delete(buf, c.alloc)
						tk.err = .Truncated_Input
					} else {
						tk.owned_raw = buf
						tk.owned_raw_alloc = c.alloc
						tk.raw_byte_off = s_byte
						orig_start := tk.start_bit
						orig_target := tk.target_bit
						tk.start_bit = orig_start - s_byte * 8
						tk.target_bit = min(orig_target - s_byte * 8, got * 8)
						_decode_task_speculative(tk, buf[:got], c.max_task_out, c.alloc, &c.abort)
						tk.start_bit = orig_start
						tk.target_bit = orig_target
						tk.end_bit += s_byte * 8
						if !tk.paused {
							delete(tk.owned_raw, tk.owned_raw_alloc)
							tk.owned_raw = nil
						}
					}
				}
			}
		} else {
			_decode_task_speculative(tk, c.raw, c.max_task_out, c.alloc, &c.abort)
		}
		if c.compute_adler && tk.err == .None && len(tk.con) > 0 {
			tk.con_adler = _adler32_update(1, tk.con[:])
			tk.has_con_adler = true
		}

		sync.mutex_lock(&c.mutex)
		tk.done = true
		sync.cond_signal(&c.cond_emitter)
		sync.mutex_unlock(&c.mutex)
	}
}

@(private="file")
_parse_zlib_header :: proc(src: []u8, format: Flate_Format) -> (raw: []u8, is_zlib: bool, err: Error) {
	if format == .Raw {
		return src, false, .None
	}
	if len(src) < 2 {
		return nil, false, .Truncated_Input
	}
	cmf := src[0]
	flg := src[1]
	if (cmf & 0x0F) != 8 || (cmf >> 4) > 7 {
		return nil, false, .Corrupt_Deflate_Stream
	}
	if ((u16(cmf) << 8) | u16(flg)) % 31 != 0 {
		return nil, false, .Corrupt_Deflate_Stream
	}
	if (flg & 0x20) != 0 {
		// FDICT requires preset dictionary not provided by standard PDF FlateDecode.
		return nil, false, .Corrupt_Deflate_Stream
	}
	if len(src) < 6 {
		return nil, false, .Truncated_Input
	}
	return src[2:], true, .None
}

// Streams decompressed DEFLATE/Zlib bytes in exact output order into `sink`, keeping RAM bounded
// across arbitrarily large inputs (`O(workers * max_inflight_out)`).
decode_flate_parallel_stream :: proc(
	src: []u8,
	max_output_bytes: int,
	sink: Flate_Chunk_Sink_Proc,
	sink_ctx: rawptr,
	params := DEFAULT_PARALLEL_FLATE_PARAMS,
	allocator := context.allocator,
) -> (total_written: int, err: Error) {
	if max_output_bytes < 0 {
		return 0, .Invalid_Options
	}
	raw, is_zlib := _parse_zlib_header(src, params.format) or_return

	em: _Concrete_Emitter
	_emitter_init(&em, max_output_bytes, is_zlib, sink, sink_ctx, allocator) or_return
	defer _emitter_destroy(&em)

	eff_min := params.parallel_min_bytes if params.parallel_min_bytes > 0 else DEFAULT_PARALLEL_FLATE_MIN_BYTES
	eff_task := params.task_raw_bytes if params.task_raw_bytes > 0 else DEFAULT_PARALLEL_TASK_RAW_BYTES
	eff_out_cap := params.max_inflight_out if params.max_inflight_out > 0 else MAX_SPECULATIVE_TASK_OUT_BYTES
	eff_threads := params.num_threads if params.num_threads > 0 else os.get_processor_core_count()
	if eff_threads < 1 {
		eff_threads = 1
	}

	// Sequential fast path for tiny streams, small budgets, or 1-thread mode.
	use_parallel := eff_threads > 1 && len(raw) >= eff_min && max_output_bytes >= 256 * 1024
	if use_parallel {
		if len(raw) / eff_task < eff_threads {
			eff_task = max(32 * 1024, len(raw) / eff_threads)
		}
		if (len(raw) + eff_task - 1) / eff_task < 2 {
			use_parallel = false
		}
	}

	end_byte_pos := 0
	if !use_parallel {
		st: _Inflate_State
		defer _inflate_state_destroy(&st)
		st.br = _br_init_at_bit(raw, 0)
		end_bit, hit_fin, rerr := _emitter_resume_inflate(&em, &st, raw, len(raw) * 8, allocator)
		if rerr != .None {
			return 0, rerr
		}
		if !hit_fin {
			return 0, .Truncated_Input
		}
		_emitter_flush(&em) or_return
		end_byte_pos = (end_bit + 7) >> 3
	} else {
		raw_stream_len := len(raw) - 4 if is_zlib else len(raw)
		if raw_stream_len / eff_task > 8192 {
			eff_task = max(eff_task, (raw_stream_len + 8191) / 8192)
		}
		num_tasks := max(1, (raw_stream_len + eff_task - 1) / eff_task)

		sync_bits := make([]int, num_tasks, allocator)
		sync_ok := make([]bool, num_tasks, allocator)
		defer {
			delete(sync_bits, allocator)
			delete(sync_ok, allocator)
		}
		sync_bits[0] = 0
		sync_ok[0] = true

		if num_tasks > 1 {
			sh := _Sync_Shared{
				raw        = raw[:raw_stream_len],
				raw_len    = raw_stream_len,
				task_bytes = eff_task,
				num_tasks  = num_tasks,
				sync_bits  = sync_bits,
				sync_ok    = sync_ok,
				next_k     = 1,
				alloc      = allocator,
			}
			nw := min(eff_threads, num_tasks - 1)
			sync_threads := make([]^thread.Thread, nw, allocator)
			defer delete(sync_threads, allocator)
			for wi in 0 ..< nw {
				sync_threads[wi] = thread.create_and_start_with_data(&sh, _sync_worker_proc)
			}
			for t in sync_threads {
				if t != nil {
					thread.join(t)
					thread.destroy(t)
				}
			}
		}

		tasks := make([dynamic]_Flate_Task, 0, num_tasks, allocator)
		defer {
			for &tk in tasks {
				_task_destroy(&tk)
			}
			delete(tasks)
		}

		last_bit := -1
		for i in 0 ..< num_tasks {
			if sync_ok[i] && sync_bits[i] > last_bit {
				append(&tasks, _Flate_Task{idx = len(tasks), start_bit = sync_bits[i]})
				last_bit = sync_bits[i]
			}
		}
		for i in 0 ..< len(tasks) {
			tasks[i].target_bit = tasks[i + 1].start_bit if (i + 1 < len(tasks)) else len(raw) * 8
		}

		if len(tasks) <= 1 {
			st: _Inflate_State
			defer _inflate_state_destroy(&st)
			st.br = _br_init_at_bit(raw, 0)
			end_bit, hit_fin, rerr := _emitter_resume_inflate(&em, &st, raw, len(raw) * 8, allocator)
			if rerr != .None {
				return 0, rerr
			}
			if !hit_fin {
				return 0, .Truncated_Input
			}
			_emitter_flush(&em) or_return
			end_byte_pos = (end_bit + 7) >> 3
		} else {
			coord := _Decode_Coord{
				raw           = raw,
				raw_len       = len(raw),
				tasks         = tasks[:],
				max_task_out  = min(eff_out_cap, max_output_bytes),
				compute_adler = is_zlib,
				alloc         = allocator,
				max_inflight  = min(len(tasks), eff_threads),
			}
			nw := min(eff_threads, len(tasks))
			workers := make([]^thread.Thread, nw, allocator)
			defer {
				sync.mutex_lock(&coord.mutex)
				sync.atomic_store_explicit(&coord.abort, true, .Release)
				sync.cond_broadcast(&coord.cond_worker)
				sync.mutex_unlock(&coord.mutex)
				for w in workers {
					if w != nil {
						thread.join(w)
						thread.destroy(w)
					}
				}
				delete(workers, allocator)
			}
			for wi in 0 ..< nw {
				workers[wi] = thread.create_and_start_with_data(&coord, _decode_worker_proc)
			}

			stitch_bit := 0
			stream_done := false
			for tidx := 0; tidx < len(tasks) && !stream_done; tidx += 1 {
				sync.mutex_lock(&coord.mutex)
				for !tasks[tidx].done {
					sync.cond_wait(&coord.cond_emitter, &coord.mutex)
				}
				sync.mutex_unlock(&coord.mutex)

				tk := &tasks[tidx]
				if tk.start_bit < stitch_bit {
					// Earlier chunk overran a rare false-positive sync point; discard cleanly.
					_task_destroy(tk)
					sync.mutex_lock(&coord.mutex)
					coord.emit_idx = tidx + 1
					sync.cond_broadcast(&coord.cond_worker)
					sync.mutex_unlock(&coord.mutex)
					continue
				}
				if tk.start_bit > stitch_bit {
					// Stitch any missed gap sequentially before this chunk starts.
					gap_st: _Inflate_State
					defer _inflate_state_destroy(&gap_st)
					gap_st.br = _br_init_at_bit(raw, stitch_bit)
					eb, hf, gerr := _emitter_resume_inflate(&em, &gap_st, raw, tk.start_bit, allocator)
					if gerr != .None {
						return 0, gerr
					}
					stitch_bit = eb
					if hf {
						stream_done = true
						end_byte_pos = (stitch_bit + 7) >> 3
						break
					}
					if stitch_bit > tk.start_bit {
						_task_destroy(tk)
						sync.mutex_lock(&coord.mutex)
						coord.emit_idx = tidx + 1
						sync.cond_broadcast(&coord.cond_worker)
						sync.mutex_unlock(&coord.mutex)
						continue
					}
				}

				if tk.err != .None {
					return 0, tk.err
				}

				if len(tk.sym) > 0 {
					_emitter_push_resolved_sym(&em, tk.sym[:]) or_return
				}
				if len(tk.con) > 0 {
					_emitter_push_concrete_with_adler(&em, tk.con[:], tk.con_adler, tk.has_con_adler) or_return
				}
				delete(tk.sym)
				tk.sym = nil
				delete(tk.con)
				tk.con = nil

				paused := tk.paused
				hit_bf := tk.hit_bfinal
				end_b := tk.end_bit
				target_b := tk.target_bit

				sync.mutex_lock(&coord.mutex)
				coord.emit_idx = tidx + 1
				sync.cond_broadcast(&coord.cond_worker)
				sync.mutex_unlock(&coord.mutex)

				if paused {
					eb, hf, rerr := _emitter_resume_inflate(&em, &tk.state, raw, target_b, allocator)
					_inflate_state_destroy(&tk.state)
					if rerr != .None {
						return 0, rerr
					}
					stitch_bit = eb
					if hf {
						stream_done = true
						end_byte_pos = (stitch_bit + 7) >> 3
					}
				} else {
					_inflate_state_destroy(&tk.state)
					stitch_bit = end_b
					if hit_bf {
						stream_done = true
						end_byte_pos = (stitch_bit + 7) >> 3
					}
				}
			}
			if !stream_done && stitch_bit < len(raw) * 8 {
				tail_st: _Inflate_State
				defer _inflate_state_destroy(&tail_st)
				tail_st.br = _br_init_at_bit(raw, stitch_bit)
				eb, hf, terr := _emitter_resume_inflate(&em, &tail_st, raw, len(raw) * 8, allocator)
				if terr != .None {
					return 0, terr
				}
				if hf {
					stream_done = true
					end_byte_pos = (eb + 7) >> 3
				}
			}
			_emitter_flush(&em) or_return
			if !stream_done {
				return 0, .Truncated_Input
			}
		}
	}

	if is_zlib {
		if end_byte_pos + 4 > len(raw) {
			return 0, .Truncated_Input
		}
		want_adler := (u32(raw[end_byte_pos + 0]) << 24) |
		              (u32(raw[end_byte_pos + 1]) << 16) |
		              (u32(raw[end_byte_pos + 2]) << 8) |
		              u32(raw[end_byte_pos + 3])
		if em.adler != want_adler {
			return 0, .Checksum_Failed
		}
	}
	return em.total_out, .None
}

// ============================================================================
// Streaming Row Sink (PNG 10..15 & TIFF Predictor 2 with O(row_bytes) memory)
// ============================================================================

@(private="file")
_Row_Sink_State :: struct {
	pred:       Predictor_Params,
	is_png:     bool,
	row_bytes:  int,
	bpp_bytes:  int,
	in_stride:  int,
	prev_row:   []u8,
	curr_row:   []u8,
	in_buf:     []u8,
	in_fill:    int,
	buffers_ok: bool,
	row_idx:    int,
	budget:     Output_Budget,
	row_sink:   Flate_Row_Sink_Proc,
	sink_ctx:   rawptr,
	alloc:      runtime.Allocator,
}

@(private="file")
_row_sink_ensure_buffers :: proc(rs: ^_Row_Sink_State) -> Error {
	if rs.buffers_ok {
		return .None
	}
	p, e1 := make([]u8, rs.row_bytes, rs.alloc)
	if e1 != nil {
		return .Allocation_Failed
	}
	c, e2 := make([]u8, rs.row_bytes, rs.alloc)
	if e2 != nil {
		delete(p, rs.alloc)
		return .Allocation_Failed
	}
	ib, e3 := make([]u8, rs.in_stride, rs.alloc)
	if e3 != nil {
		delete(p, rs.alloc)
		delete(c, rs.alloc)
		return .Allocation_Failed
	}
	rs.prev_row = p
	rs.curr_row = c
	rs.in_buf = ib
	rs.buffers_ok = true
	return .None
}

@(private="file")
_row_sink_destroy :: proc(rs: ^_Row_Sink_State) {
	if rs.buffers_ok {
		delete(rs.prev_row, rs.alloc)
		delete(rs.curr_row, rs.alloc)
		delete(rs.in_buf, rs.alloc)
	}
	rs^ = {}
}

@(private="file")
_pf_unfilter_png_row :: proc(dst, prev, src: []u8, filter_byte: u8, bpp: int) -> Error #no_bounds_check {
	n := len(dst)
	switch filter_byte {
	case 0: // None
		copy(dst, src)
		return .None
	case 1: // Sub
		if bpp == 3 {
			a0, a1, a2: u8 = 0, 0, 0
			i := 0
			for ; i + 3 <= n; i += 3 {
				a0 += src[i + 0]
				a1 += src[i + 1]
				a2 += src[i + 2]
				dst[i + 0] = a0
				dst[i + 1] = a1
				dst[i + 2] = a2
			}
			for ; i < n; i += 1 {
				left := dst[i - 3] if i >= 3 else 0
				dst[i] = src[i] + left
			}
		} else {
			first := min(bpp, n)
			for i in 0 ..< first {
				dst[i] = src[i]
			}
			for i := bpp; i < n; i += 1 {
				dst[i] = src[i] + dst[i - bpp]
			}
		}
		return .None
	case 2: // Up
		i := 0
		for ; i + 32 <= n; i += 32 {
			s := intrinsics.unaligned_load((^simd.u8x32)(&src[i]))
			p := intrinsics.unaligned_load((^simd.u8x32)(&prev[i]))
			intrinsics.unaligned_store((^simd.u8x32)(&dst[i]), simd.add(s, p))
		}
		for ; i + 16 <= n; i += 16 {
			s := intrinsics.unaligned_load((^simd.u8x16)(&src[i]))
			p := intrinsics.unaligned_load((^simd.u8x16)(&prev[i]))
			intrinsics.unaligned_store((^simd.u8x16)(&dst[i]), simd.add(s, p))
		}
		for ; i < n; i += 1 {
			dst[i] = src[i] + prev[i]
		}
		return .None
	case 3: // Average
		if bpp == 3 {
			a0, a1, a2: u16 = 0, 0, 0
			i := 0
			for ; i + 3 <= n; i += 3 {
				a0 = u16(u8(u16(src[i + 0]) + ((a0 + u16(prev[i + 0])) >> 1)))
				a1 = u16(u8(u16(src[i + 1]) + ((a1 + u16(prev[i + 1])) >> 1)))
				a2 = u16(u8(u16(src[i + 2]) + ((a2 + u16(prev[i + 2])) >> 1)))
				dst[i + 0] = u8(a0)
				dst[i + 1] = u8(a1)
				dst[i + 2] = u8(a2)
			}
			for ; i < n; i += 1 {
				left := u16(dst[i - 3]) if i >= 3 else 0
				dst[i] = src[i] + u8((left + u16(prev[i])) >> 1)
			}
		} else {
			first := min(bpp, n)
			for i in 0 ..< first {
				dst[i] = src[i] + (prev[i] >> 1)
			}
			for i := bpp; i < n; i += 1 {
				dst[i] = src[i] + u8((u16(dst[i - bpp]) + u16(prev[i])) >> 1)
			}
		}
		return .None
	case 4: // Paeth
		paeth_step :: #force_inline proc "contextless" (a, b, c: i32) -> u8 {
			p := a + b - c
			pa := abs(p - a)
			pb := abs(p - b)
			pc := abs(p - c)
			if pa <= pb && pa <= pc {
				return u8(a)
			}
			if pb <= pc {
				return u8(b)
			}
			return u8(c)
		}
		if bpp == 3 {
			a0, a1, a2: i32 = 0, 0, 0
			c0, c1, c2: i32 = 0, 0, 0
			i := 0
			for ; i + 3 <= n; i += 3 {
				b0 := i32(prev[i + 0])
				b1 := i32(prev[i + 1])
				b2 := i32(prev[i + 2])
				a0 = i32(src[i + 0] + paeth_step(a0, b0, c0))
				a1 = i32(src[i + 1] + paeth_step(a1, b1, c1))
				a2 = i32(src[i + 2] + paeth_step(a2, b2, c2))
				c0 = b0
				c1 = b1
				c2 = b2
				dst[i + 0] = u8(a0)
				dst[i + 1] = u8(a1)
				dst[i + 2] = u8(a2)
			}
			for ; i < n; i += 1 {
				a := i32(dst[i - 3]) if i >= 3 else 0
				c := i32(prev[i - 3]) if i >= 3 else 0
				dst[i] = src[i] + paeth_step(a, i32(prev[i]), c)
			}
		} else {
			first := min(bpp, n)
			for i in 0 ..< first {
				dst[i] = src[i] + prev[i]
			}
			for i := bpp; i < n; i += 1 {
				dst[i] = src[i] + paeth_step(i32(dst[i - bpp]), i32(prev[i]), i32(prev[i - bpp]))
			}
		}
		return .None
	}
	return .Invalid_Predictor_Filter
}

@(private="file")
_row_sink_emit_row :: proc(rs: ^_Row_Sink_State, raw_row: []u8) -> Error {
	budget_consume(&rs.budget, rs.row_bytes) or_return
	if rs.is_png {
		_pf_unfilter_png_row(rs.curr_row, rs.prev_row, raw_row[1:1 + rs.row_bytes], raw_row[0], rs.bpp_bytes) or_return
		if rs.row_sink != nil {
			rs.row_sink(rs.sink_ctx, rs.row_idx, rs.curr_row) or_return
		}
		rs.curr_row, rs.prev_row = rs.prev_row, rs.curr_row
	} else if rs.pred.predictor == 2 {
		copy(rs.curr_row, raw_row[:rs.row_bytes])
		_unfilter_tiff2_row(rs.curr_row, rs.pred.columns, rs.pred.colors, rs.pred.bits_per_component)
		if rs.row_sink != nil {
			rs.row_sink(rs.sink_ctx, rs.row_idx, rs.curr_row) or_return
		}
	} else {
		if rs.row_sink != nil {
			rs.row_sink(rs.sink_ctx, rs.row_idx, raw_row[:rs.row_bytes]) or_return
		}
	}
	rs.row_idx += 1
	return .None
}

@(private="file")
_row_chunk_callback :: proc(raw_ctx: rawptr, chunk: []u8) -> Error {
	if len(chunk) == 0 {
		return .None
	}
	rs := (^_Row_Sink_State)(raw_ctx)
	_row_sink_ensure_buffers(rs) or_return

	pos := 0
	if rs.in_fill > 0 {
		need := min(len(chunk), rs.in_stride - rs.in_fill)
		copy(rs.in_buf[rs.in_fill:rs.in_fill + need], chunk[:need])
		rs.in_fill += need
		pos += need
		if rs.in_fill == rs.in_stride {
			rs.in_fill = 0
			_row_sink_emit_row(rs, rs.in_buf) or_return
		}
	}

	for pos + rs.in_stride <= len(chunk) {
		_row_sink_emit_row(rs, chunk[pos:pos + rs.in_stride]) or_return
		pos += rs.in_stride
	}

	rem := len(chunk) - pos
	if rem > 0 {
		copy(rs.in_buf[:rem], chunk[pos:])
		rs.in_fill = rem
	}
	return .None
}

// Decompresses DEFLATE/Zlib in parallel chunks and applies PNG/TIFF predictors row-by-row
// without materializing the full uncompressed stream in memory.
decode_flate_parallel_rows :: proc(
	src: []u8,
	max_output_bytes: int,
	row_sink: Flate_Row_Sink_Proc,
	sink_ctx: rawptr,
	params := DEFAULT_PARALLEL_FLATE_PARAMS,
	allocator := context.allocator,
) -> (total_written: int, err: Error) {
	if max_output_bytes < 0 {
		return 0, .Invalid_Options
	}
	pred_p := _normalized_predictor(params.predictor)
	_validate_predictor_params(pred_p) or_return
	row_bytes, bpp_bytes, ok := _predictor_row_bytes(pred_p)
	if !ok {
		return 0, .Invalid_Predictor
	}
	is_png := pred_p.predictor >= 10
	in_stride := row_bytes + 1 if is_png else row_bytes
	raw_limit := _predictor_raw_budget(max_output_bytes, pred_p) or_return
	b := budget_init(max_output_bytes) or_return

	rs := _Row_Sink_State{
		pred      = pred_p,
		is_png    = is_png,
		row_bytes = row_bytes,
		bpp_bytes = bpp_bytes,
		in_stride = in_stride,
		budget    = b,
		row_sink  = row_sink,
		sink_ctx  = sink_ctx,
		alloc     = allocator,
	}
	defer _row_sink_destroy(&rs)

	_, err = decode_flate_parallel_stream(src, raw_limit, _row_chunk_callback, &rs, params, allocator)
	if err != .None {
		return 0, err
	}
	if rs.in_fill != 0 {
		return 0, .Truncated_Input
	}
	return rs.budget.written, .None
}

// Streams decompressed DEFLATE/Zlib bytes from a random-access reader (e.g. pread / os.read_at)
// in parallel chunks without mmap'ing multi-GB files into process RSS.
decode_flate_parallel_stream_reader :: proc(
	read_at: Flate_Read_At_Proc,
	read_ctx: rawptr,
	base_off: i64,
	src_len: int,
	max_output_bytes: int,
	sink: Flate_Chunk_Sink_Proc,
	sink_ctx: rawptr,
	params := DEFAULT_PARALLEL_FLATE_PARAMS,
	allocator := context.allocator,
) -> (total_written: int, err: Error) {
	if read_at == nil || src_len <= 0 || max_output_bytes < 0 {
		return 0, .Invalid_Options
	}
	hdr_buf: [6]u8
	hdr_n := min(src_len, 6)
	got_h, ok_h := _read_at_exact(read_at, read_ctx, base_off, hdr_buf[:hdr_n])
	if !ok_h || got_h < min(src_len, 2) {
		return 0, .Truncated_Input
	}
	is_zlib := false
	raw_base := base_off
	raw_len := src_len
	if params.format != .Raw {
		if src_len < 6 {
			return 0, .Truncated_Input
		}
		cmf := hdr_buf[0]
		flg := hdr_buf[1]
		if (cmf & 0x0F) != 8 || (cmf >> 4) > 7 {
			return 0, .Corrupt_Deflate_Stream
		}
		if ((u16(cmf) << 8) | u16(flg)) % 31 != 0 {
			return 0, .Corrupt_Deflate_Stream
		}
		if (flg & 0x20) != 0 {
			return 0, .Corrupt_Deflate_Stream
		}
		is_zlib = true
		raw_base = base_off + 2
		raw_len = src_len - 2
	}

	em: _Concrete_Emitter
	_emitter_init(&em, max_output_bytes, is_zlib, sink, sink_ctx, allocator) or_return
	defer _emitter_destroy(&em)

	eff_task := params.task_raw_bytes if params.task_raw_bytes > 0 else DEFAULT_PARALLEL_TASK_RAW_BYTES
	eff_out_cap := params.max_inflight_out if params.max_inflight_out > 0 else MAX_SPECULATIVE_TASK_OUT_BYTES
	eff_threads := params.num_threads if params.num_threads > 0 else os.get_processor_core_count()
	if eff_threads < 1 {
		eff_threads = 1
	}

	raw_stream_len := raw_len - 4 if is_zlib else raw_len
	if raw_stream_len <= 0 {
		return 0, .Truncated_Input
	}
	if raw_stream_len / eff_task > 8192 {
		eff_task = max(eff_task, (raw_stream_len + 8191) / 8192)
	}
	num_tasks := max(1, (raw_stream_len + eff_task - 1) / eff_task)

	sync_bits := make([]int, num_tasks, allocator)
	sync_ok := make([]bool, num_tasks, allocator)
	defer {
		delete(sync_bits, allocator)
		delete(sync_ok, allocator)
	}
	sync_bits[0] = 0
	sync_ok[0] = true

	if num_tasks > 1 {
		sh := _Sync_Shared{
			read_at      = read_at,
			read_ctx     = read_ctx,
			raw_base_off = raw_base,
			raw_len      = raw_stream_len,
			task_bytes   = eff_task,
			num_tasks    = num_tasks,
			sync_bits    = sync_bits,
			sync_ok      = sync_ok,
			next_k       = 1,
			alloc        = allocator,
		}
		nw := min(eff_threads, num_tasks - 1)
		sync_threads := make([]^thread.Thread, nw, allocator)
		defer delete(sync_threads, allocator)
		for wi in 0 ..< nw {
			sync_threads[wi] = thread.create_and_start_with_data(&sh, _sync_worker_proc)
		}
		for t in sync_threads {
			if t != nil {
				thread.join(t)
				thread.destroy(t)
			}
		}
	}

	tasks := make([dynamic]_Flate_Task, 0, num_tasks, allocator)
	defer {
		for &tk in tasks {
			_task_destroy(&tk)
		}
		delete(tasks)
	}
	last_bit := -1
	for i in 0 ..< num_tasks {
		if sync_ok[i] && sync_bits[i] > last_bit {
			append(&tasks, _Flate_Task{idx = len(tasks), start_bit = sync_bits[i]})
			last_bit = sync_bits[i]
		}
	}
	for i in 0 ..< len(tasks) {
		tasks[i].target_bit = tasks[i + 1].start_bit if (i + 1 < len(tasks)) else raw_len * 8
	}

	if len(tasks) <= 1 {
		// Fall back to small-file slice if only 1 task
		if src_len > 64 * 1024 * 1024 {
			return 0, .Corrupt_Deflate_Stream
		}
		full, ferr := make([]u8, src_len, allocator)
		if ferr != nil {
			return 0, .Allocation_Failed
		}
		defer delete(full, allocator)
		got_f, ok_f := _read_at_exact(read_at, read_ctx, base_off, full)
		if !ok_f || got_f < src_len {
			return 0, .Truncated_Input
		}
		return decode_flate_parallel_stream(full, max_output_bytes, sink, sink_ctx, params, allocator)
	}

	coord := _Decode_Coord{
		read_at       = read_at,
		read_ctx      = read_ctx,
		raw_base_off  = raw_base,
		raw_len       = raw_len,
		tasks         = tasks[:],
		max_task_out  = min(eff_out_cap, max_output_bytes),
		compute_adler = is_zlib,
		alloc         = allocator,
		max_inflight  = min(len(tasks), eff_threads),
	}
	nw := min(eff_threads, len(tasks))
	workers := make([]^thread.Thread, nw, allocator)
	defer {
		sync.mutex_lock(&coord.mutex)
		sync.atomic_store_explicit(&coord.abort, true, .Release)
		sync.cond_broadcast(&coord.cond_worker)
		sync.mutex_unlock(&coord.mutex)
		for w in workers {
			if w != nil {
				thread.join(w)
				thread.destroy(w)
			}
		}
		delete(workers, allocator)
	}
	for wi in 0 ..< nw {
		workers[wi] = thread.create_and_start_with_data(&coord, _decode_worker_proc)
	}

	resume_from_reader :: proc(
		em: ^_Concrete_Emitter,
		st: ^_Inflate_State,
		read_at: Flate_Read_At_Proc,
		read_ctx: rawptr,
		raw_base: i64,
		raw_len: int,
		start_bit, target_bit: int,
		has_existing_state: bool,
		owned_raw: []u8,
		owned_off: int,
		alloc: runtime.Allocator,
	) -> (end_bit: int, hit_fin: bool, err: Error) {
		if has_existing_state && len(owned_raw) > 0 {
			local_target := min(target_bit - owned_off * 8, len(owned_raw) * 8)
			eb, hf, rerr := _emitter_resume_inflate(em, st, owned_raw, local_target, alloc)
			return eb + owned_off * 8, hf, rerr
		}
		s_byte := start_bit >> 3
		e_byte := min(((target_bit + 7) >> 3) + 64 * 1024, raw_len)
		want := max(e_byte - s_byte, 0)
		if want <= 0 {
			return start_bit, false, .Truncated_Input
		}
		buf, berr := make([]u8, want, alloc)
		if berr != nil {
			return start_bit, false, .Allocation_Failed
		}
		defer delete(buf, alloc)
		got, ok_r := _read_at_exact(read_at, read_ctx, raw_base + i64(s_byte), buf)
		if !ok_r || got <= 0 {
			return start_bit, false, .Truncated_Input
		}
		st.br = _br_init_at_bit(buf[:got], start_bit - s_byte * 8)
		local_target := min(target_bit - s_byte * 8, got * 8)
		eb, hf, rerr := _emitter_resume_inflate(em, st, buf[:got], local_target, alloc)
		return eb + s_byte * 8, hf, rerr
	}

	stitch_bit := 0
	stream_done := false
	end_byte_pos := 0
	for tidx := 0; tidx < len(tasks) && !stream_done; tidx += 1 {
		sync.mutex_lock(&coord.mutex)
		for !tasks[tidx].done {
			sync.cond_wait(&coord.cond_emitter, &coord.mutex)
		}
		sync.mutex_unlock(&coord.mutex)

		tk := &tasks[tidx]
		if tk.start_bit < stitch_bit {
			_task_destroy(tk)
			sync.mutex_lock(&coord.mutex)
			coord.emit_idx = tidx + 1
			sync.cond_broadcast(&coord.cond_worker)
			sync.mutex_unlock(&coord.mutex)
			continue
		}
		if tk.start_bit > stitch_bit {
			gap_st: _Inflate_State
			defer _inflate_state_destroy(&gap_st)
			eb, hf, gerr := resume_from_reader(&em, &gap_st, read_at, read_ctx, raw_base, raw_len, stitch_bit, tk.start_bit, false, nil, 0, allocator)
			if gerr != .None {
				return 0, gerr
			}
			stitch_bit = eb
			if hf {
				stream_done = true
				end_byte_pos = (stitch_bit + 7) >> 3
				break
			}
			if stitch_bit > tk.start_bit {
				_task_destroy(tk)
				sync.mutex_lock(&coord.mutex)
				coord.emit_idx = tidx + 1
				sync.cond_broadcast(&coord.cond_worker)
				sync.mutex_unlock(&coord.mutex)
				continue
			}
		}

		if tk.err != .None {
			return 0, tk.err
		}

		if len(tk.sym) > 0 {
			_emitter_push_resolved_sym(&em, tk.sym[:]) or_return
		}
		if len(tk.con) > 0 {
			_emitter_push_concrete_with_adler(&em, tk.con[:], tk.con_adler, tk.has_con_adler) or_return
		}
		delete(tk.sym)
		tk.sym = nil
		delete(tk.con)
		tk.con = nil

		paused := tk.paused
		hit_bf := tk.hit_bfinal
		end_b := tk.end_bit
		target_b := tk.target_bit

		if paused {
			eb, hf, rerr := resume_from_reader(&em, &tk.state, read_at, read_ctx, raw_base, raw_len, end_b, target_b, true, tk.owned_raw, tk.raw_byte_off, allocator)
			_task_destroy(tk)
			sync.mutex_lock(&coord.mutex)
			coord.emit_idx = tidx + 1
			sync.cond_broadcast(&coord.cond_worker)
			sync.mutex_unlock(&coord.mutex)
			if rerr != .None {
				return 0, rerr
			}
			stitch_bit = eb
			if hf {
				stream_done = true
				end_byte_pos = (stitch_bit + 7) >> 3
			}
		} else {
			_task_destroy(tk)
			sync.mutex_lock(&coord.mutex)
			coord.emit_idx = tidx + 1
			sync.cond_broadcast(&coord.cond_worker)
			sync.mutex_unlock(&coord.mutex)
			stitch_bit = end_b
			if hit_bf {
				stream_done = true
				end_byte_pos = (stitch_bit + 7) >> 3
			}
		}
	}
	if !stream_done && stitch_bit < raw_len * 8 {
		tail_st: _Inflate_State
		defer _inflate_state_destroy(&tail_st)
		eb, hf, terr := resume_from_reader(&em, &tail_st, read_at, read_ctx, raw_base, raw_len, stitch_bit, raw_len * 8, false, nil, 0, allocator)
		if terr != .None {
			return 0, terr
		}
		if hf {
			stream_done = true
			end_byte_pos = (eb + 7) >> 3
		}
	}
	_emitter_flush(&em) or_return
	if !stream_done {
		return 0, .Truncated_Input
	}

	if is_zlib {
		if end_byte_pos + 4 > raw_len {
			return 0, .Truncated_Input
		}
		trl: [4]u8
		got_t, ok_t := _read_at_exact(read_at, read_ctx, raw_base + i64(end_byte_pos), trl[:])
		if !ok_t || got_t < 4 {
			return 0, .Truncated_Input
		}
		want_adler := (u32(trl[0]) << 24) | (u32(trl[1]) << 16) | (u32(trl[2]) << 8) | u32(trl[3])
		if em.adler != want_adler {
			return 0, .Checksum_Failed
		}
	}
	return em.total_out, .None
}

decode_flate_parallel_rows_reader :: proc(
	read_at: Flate_Read_At_Proc,
	read_ctx: rawptr,
	base_off: i64,
	src_len: int,
	max_output_bytes: int,
	row_sink: Flate_Row_Sink_Proc,
	sink_ctx: rawptr,
	params := DEFAULT_PARALLEL_FLATE_PARAMS,
	allocator := context.allocator,
) -> (total_written: int, err: Error) {
	if max_output_bytes < 0 {
		return 0, .Invalid_Options
	}
	pred_p := _normalized_predictor(params.predictor)
	_validate_predictor_params(pred_p) or_return
	row_bytes, bpp_bytes, ok := _predictor_row_bytes(pred_p)
	if !ok {
		return 0, .Invalid_Predictor
	}
	is_png := pred_p.predictor >= 10
	in_stride := row_bytes + 1 if is_png else row_bytes
	raw_limit := _predictor_raw_budget(max_output_bytes, pred_p) or_return
	b := budget_init(max_output_bytes) or_return

	rs := _Row_Sink_State{
		pred      = pred_p,
		is_png    = is_png,
		row_bytes = row_bytes,
		bpp_bytes = bpp_bytes,
		in_stride = in_stride,
		budget    = b,
		row_sink  = row_sink,
		sink_ctx  = sink_ctx,
		alloc     = allocator,
	}
	defer _row_sink_destroy(&rs)

	_, err = decode_flate_parallel_stream_reader(read_at, read_ctx, base_off, src_len, raw_limit, _row_chunk_callback, &rs, params, allocator)
	if err != .None {
		return 0, err
	}
	if rs.in_fill != 0 {
		return 0, .Truncated_Input
	}
	return rs.budget.written, .None
}

// Convenience buffer-returning parallel DEFLATE decoder (with optional PNG/TIFF predictor).
decode_flate_parallel :: proc(
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_PARALLEL_FLATE_PARAMS,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if max_output_bytes < 0 {
		return nil, .Invalid_Options
	}
	pred_p := _normalized_predictor(params.predictor)
	_validate_predictor_params(pred_p) or_return

	Accum_Ctx :: struct {
		buf:   [dynamic]u8,
		limit: int,
		alloc: runtime.Allocator,
	}
	acc := Accum_Ctx{
		limit = max_output_bytes,
		alloc = allocator,
	}
	defer if err != .None {
		delete(acc.buf)
	}

	on_chunk :: proc(raw_ctx: rawptr, data: []u8) -> Error {
		ctx := (^Accum_Ctx)(raw_ctx)
		if len(data) == 0 {
			return .None
		}
		if len(ctx.buf) + len(data) > ctx.limit {
			return .Output_Budget_Exceeded
		}
		if ctx.buf.allocator.procedure == nil {
			init_cap := max(len(data), min(ctx.limit, 64 * 1024))
			ctx.buf = make([dynamic]u8, 0, init_cap, ctx.alloc)
		}
		if _, aerr := append(&ctx.buf, ..data); aerr != nil {
			return .Allocation_Failed
		}
		return .None
	}

	on_row :: proc(raw_ctx: rawptr, _: int, row: []u8) -> Error {
		return on_chunk(raw_ctx, row)
	}

	if pred_p.predictor <= 1 {
		_, err = decode_flate_parallel_stream(src, max_output_bytes, on_chunk, &acc, params, allocator)
	} else {
		_, err = decode_flate_parallel_rows(src, max_output_bytes, on_row, &acc, params, allocator)
	}
	if err != .None {
		return nil, err
	}
	if len(acc.buf) == 0 {
		delete(acc.buf)
		return nil, .None
	}
	return acc.buf[:], .None
}
