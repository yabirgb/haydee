// Unit and hostile-input tests for pure-Odin ISO/IEC 15444-1 JPXDecode (JPEG 2000 Part 1).
package test_haydee_codec

import "core:bytes"
import "core:math"
import "core:slice"
import "core:testing"
import codec "../../../src/codec"

// ============================================================================
// Pure-Odin J2K Reference Encoder Helper (for round-trip tests)
// ============================================================================

@(private="file")
_MQE_TABLE := [47][4]u16{
	{0x5601,  1,  1, 1}, {0x3401,  2,  6, 0}, {0x1801,  3,  9, 0}, {0x0AC1,  4, 12, 0},
	{0x0521,  5, 29, 0}, {0x0221, 38, 33, 0}, {0x5601,  7,  6, 1}, {0x5401,  8, 14, 0},
	{0x4801,  9, 14, 0}, {0x3801, 10, 14, 0}, {0x3001, 11, 17, 0}, {0x2401, 12, 18, 0},
	{0x1C01, 13, 20, 0}, {0x1601, 29, 21, 0}, {0x5601, 15, 14, 1}, {0x5401, 16, 14, 0},
	{0x5101, 17, 15, 0}, {0x4801, 18, 16, 0}, {0x3801, 19, 17, 0}, {0x3401, 20, 18, 0},
	{0x3001, 21, 19, 0}, {0x2801, 22, 19, 0}, {0x2401, 23, 20, 0}, {0x2201, 24, 21, 0},
	{0x1C01, 25, 22, 0}, {0x1801, 26, 23, 0}, {0x1601, 27, 24, 0}, {0x1401, 28, 25, 0},
	{0x1201, 29, 26, 0}, {0x1101, 30, 27, 0}, {0x0AC1, 31, 28, 0}, {0x09C1, 32, 29, 0},
	{0x08A1, 33, 30, 0}, {0x0521, 34, 31, 0}, {0x0441, 35, 32, 0}, {0x02A1, 36, 33, 0},
	{0x0221, 37, 34, 0}, {0x0141, 38, 35, 0}, {0x0111, 39, 36, 0}, {0x0085, 40, 37, 0},
	{0x0049, 41, 38, 0}, {0x0025, 42, 39, 0}, {0x0015, 43, 40, 0}, {0x0009, 44, 41, 0},
	{0x0005, 45, 42, 0}, {0x0001, 45, 43, 0}, {0x5601, 46, 46, 0},
}

@(private="file")
_MQ_Test_Enc :: struct {
	a:   u32,
	c:   u32,
	ct:  u32,
	buf: [dynamic]u8,
}

@(private="file")
_mqe_init :: proc(e: ^_MQ_Test_Enc) {
	e.a = 0x8000
	e.c = 0
	e.ct = 12
	clear(&e.buf)
	append(&e.buf, 0)
}

@(private="file")
_mqe_byteout :: proc(e: ^_MQ_Test_Enc) {
	if e.buf[len(e.buf) - 1] == 0xFF {
		append(&e.buf, u8(e.c >> 20))
		e.c &= 0xFFFFF
		e.ct = 7
	} else if (e.c & 0x8000000) == 0 {
		append(&e.buf, u8(e.c >> 19))
		e.c &= 0x7FFFF
		e.ct = 8
	} else {
		e.buf[len(e.buf) - 1] += 1
		e.c &= 0x7FFFFFF
		if e.buf[len(e.buf) - 1] == 0xFF {
			append(&e.buf, u8(e.c >> 20))
			e.c &= 0xFFFFF
			e.ct = 7
		} else {
			append(&e.buf, u8(e.c >> 19))
			e.c &= 0x7FFFF
			e.ct = 8
		}
	}
}

@(private="file")
_mqe_renorm :: proc(e: ^_MQ_Test_Enc) {
	for {
		e.a <<= 1
		e.c <<= 1
		e.ct -= 1
		if e.ct == 0 {
			_mqe_byteout(e)
		}
		if (e.a & 0x8000) != 0 {
			break
		}
	}
}

@(private="file")
_mqe_enc :: proc(e: ^_MQ_Test_Enc, cx: ^[2]u8, d: u8) {
	st := _MQE_TABLE[cx[0]]
	qe := u32(st[0])
	nmps := u8(st[1])
	nlps := u8(st[2])
	sw := st[3]
	e.a -= qe
	if d == cx[1] {
		if (e.a & 0x8000) == 0 {
			if e.a < qe {
				e.a = qe
			} else {
				e.c += qe
			}
			cx[0] = nmps
			_mqe_renorm(e)
		} else {
			e.c += qe
		}
	} else {
		if e.a < qe {
			e.c += qe
		} else {
			e.a = qe
		}
		if sw != 0 {
			cx[1] = 1 - cx[1]
		}
		cx[0] = nlps
		_mqe_renorm(e)
	}
}

@(private="file")
_mqe_flush :: proc(e: ^_MQ_Test_Enc) -> []u8 {
	temp := e.c + e.a
	e.c |= 0xFFFF
	if e.c >= temp {
		e.c -= 0x8000
	}
	e.c <<= e.ct
	_mqe_byteout(e)
	e.c <<= e.ct
	_mqe_byteout(e)
	if len(e.buf) > 1 && e.buf[len(e.buf) - 1] == 0xFF {
		_ = pop(&e.buf)
	}
	if len(e.buf) <= 1 {
		return nil
	}
	return slice.clone(e.buf[1:])
}

@(private="file")
_t_mirror :: #force_inline proc(i, n: int) -> int {
	if n <= 1 { return 0 }
	idx := -i if i < 0 else i
	per := 2 * (n - 1)
	if idx >= per { idx %= per }
	if idx >= n { idx = per - idx }
	return idx
}

@(private="file")
_t_fdwt_53_1d :: proc(src: []i64, i0, i1: int) -> (l_out: []i64, h_out: []i64) {
	n := i1 - i0
	if n <= 0 { return nil, nil }
	s := slice.clone(src[:n])
	defer delete(s)

	if n == 1 {
		if (i0 & 1) == 0 {
			l_out = make([]i64, 1); l_out[0] = s[0]
		} else {
			h_out = make([]i64, 1); h_out[0] = s[0] << 1
		}
		return l_out, h_out
	}

	even_parity := (i0 & 1) == 0
	for j := 1 if even_parity else 0; j < n; j += 2 {
		s[j] -= (s[_t_mirror(j - 1, n)] + s[_t_mirror(j + 1, n)]) >> 1
	}
	for j := 0 if even_parity else 1; j < n; j += 2 {
		s[j] += (s[_t_mirror(j - 1, n)] + s[_t_mirror(j + 1, n)] + 2) >> 2
	}

	nl := (i1 + 1) / 2 - (i0 + 1) / 2 if i0 >= 0 else 0
	nl = ((i1 + (1 if i1 >= 0 else 0)) / 2) - ((i0 + (1 if i0 >= 0 else 0)) / 2)
	nh := (i1 / 2) - (i0 / 2)
	l_out = make([]i64, nl)
	h_out = make([]i64, nh)
	li, hi := 0, 0
	for j in 0 ..< n {
		if ((i0 + j) & 1) == 0 {
			l_out[li] = s[j]; li += 1
		} else {
			h_out[hi] = s[j]; hi += 1
		}
	}
	return l_out, h_out
}

@(private="file")
_t_fdwt_97_1d :: proc(src: []f64, i0, i1: int) -> (l_out: []f64, h_out: []f64) {
	n := i1 - i0
	if n <= 0 { return nil, nil }
	s := slice.clone(src[:n])
	defer delete(s)

	if n == 1 {
		if (i0 & 1) == 0 {
			l_out = make([]f64, 1); l_out[0] = s[0]
		} else {
			h_out = make([]f64, 1); h_out[0] = s[0] * 2.0
		}
		return l_out, h_out
	}

	ALPHA :: -1.586134342059924
	BETA  :: -0.052980118572961
	GAMMA ::  0.882911075530934
	DELTA ::  0.443506852043971
	K     ::  1.230174104914001
	INV_K ::  1.0 / K

	even_parity := (i0 & 1) == 0
	for j := 1 if even_parity else 0; j < n; j += 2 {
		s[j] += ALPHA * (s[_t_mirror(j - 1, n)] + s[_t_mirror(j + 1, n)])
	}
	for j := 0 if even_parity else 1; j < n; j += 2 {
		s[j] += BETA * (s[_t_mirror(j - 1, n)] + s[_t_mirror(j + 1, n)])
	}
	for j := 1 if even_parity else 0; j < n; j += 2 {
		s[j] += GAMMA * (s[_t_mirror(j - 1, n)] + s[_t_mirror(j + 1, n)])
	}
	for j := 0 if even_parity else 1; j < n; j += 2 {
		s[j] += DELTA * (s[_t_mirror(j - 1, n)] + s[_t_mirror(j + 1, n)])
	}

	nl := ((i1 + 1) / 2) - ((i0 + 1) / 2)
	nh := (i1 / 2) - (i0 / 2)
	l_out = make([]f64, nl)
	h_out = make([]f64, nh)
	li, hi := 0, 0
	for j in 0 ..< n {
		if ((i0 + j) & 1) == 0 {
			l_out[li] = s[j] * INV_K; li += 1
		} else {
			h_out[hi] = s[j] * K; hi += 1
		}
	}
	return l_out, h_out
}

@(private="file")
_T_SIG_N  :: u16(1 << 0)
@(private="file")
_T_SIG_NE :: u16(1 << 1)
@(private="file")
_T_SIG_E  :: u16(1 << 2)
@(private="file")
_T_SIG_SE :: u16(1 << 3)
@(private="file")
_T_SIG_S  :: u16(1 << 4)
@(private="file")
_T_SIG_SW :: u16(1 << 5)
@(private="file")
_T_SIG_W  :: u16(1 << 6)
@(private="file")
_T_SIG_NW :: u16(1 << 7)
@(private="file")
_T_SIG    :: u16(1 << 8)
@(private="file")
_T_VISIT  :: u16(1 << 9)
@(private="file")
_T_REFINE :: u16(1 << 10)
@(private="file")
_T_SIGN   :: u16(1 << 11)

@(private="file")
_t_zc :: #force_inline proc(f: u16, orient: u8) -> u32 {
	n := 1 if (f & _T_SIG_N) != 0 else 0
	s := 1 if (f & _T_SIG_S) != 0 else 0
	w := 1 if (f & _T_SIG_W) != 0 else 0
	e := 1 if (f & _T_SIG_E) != 0 else 0
	d := (1 if (f & _T_SIG_NW) != 0 else 0) + (1 if (f & _T_SIG_NE) != 0 else 0) +
	     (1 if (f & _T_SIG_SW) != 0 else 0) + (1 if (f & _T_SIG_SE) != 0 else 0)
	if orient == 3 {
		hv := n + s + w + e
		if d == 0 { return 0 if hv == 0 else (1 if hv == 1 else 2) }
		if d == 1 { return 3 if hv == 0 else (4 if hv == 1 else 5) }
		if d == 2 { return 6 if hv == 0 else 7 }
		return 8
	}
	h := (n + s) if orient == 1 else (w + e)
	v := (w + e) if orient == 1 else (n + s)
	if h == 0 {
		if v == 0 { return 0 if d == 0 else (1 if d == 1 else 2) }
		return 3 if v == 1 else 4
	}
	if h == 1 {
		if v == 0 { return 5 if d == 0 else 6 }
		return 7
	}
	return 8
}

@(private="file")
_t_sc :: #force_inline proc(flags: []u16, stride, x, y: int) -> (u32, u8) {
	idx := (y + 1) * stride + (x + 1)
	hc, vc := 0, 0
	if (flags[idx - 1] & _T_SIG) != 0 { hc += -1 if (flags[idx - 1] & _T_SIGN) != 0 else 1 }
	if (flags[idx + 1] & _T_SIG) != 0 { hc += -1 if (flags[idx + 1] & _T_SIGN) != 0 else 1 }
	if (flags[idx - stride] & _T_SIG) != 0 { vc += -1 if (flags[idx - stride] & _T_SIGN) != 0 else 1 }
	if (flags[idx + stride] & _T_SIG) != 0 { vc += -1 if (flags[idx + stride] & _T_SIGN) != 0 else 1 }
	hc = clamp(hc, -1, 1); vc = clamp(vc, -1, 1)
	if hc == 0 {
		switch vc {
		case -1: return 10, 1
		case 0:  return 9, 0
		case 1:  return 10, 0
		}
	}
	if hc > 0 {
		switch vc {
		case -1: return 11, 0
		case 0:  return 12, 0
		case 1:  return 13, 0
		}
	}
	switch vc {
	case -1: return 13, 1
	case 0:  return 12, 1
	case 1:  return 11, 1
	}
	return 9, 0
}

@(private="file")
_t_set_sig :: proc(flags: []u16, stride, x, y: int, neg: u8) {
	idx := (y + 1) * stride + (x + 1)
	flags[idx] |= _T_SIG | (_T_SIGN if neg != 0 else 0)
	flags[idx - stride - 1] |= _T_SIG_SE
	flags[idx - stride]     |= _T_SIG_S
	flags[idx - stride + 1] |= _T_SIG_SW
	flags[idx - 1]          |= _T_SIG_E
	flags[idx + 1]          |= _T_SIG_W
	flags[idx + stride - 1] |= _T_SIG_NE
	flags[idx + stride]     |= _T_SIG_N
	flags[idx + stride + 1] |= _T_SIG_NW
}

// Encodes one codeblock cleanly (all coeffs in [-2^total_bps, 2^total_bps)) using MQ EBCOT.
@(private="file")
_t_encode_cblk :: proc(coeffs: []i64, w, h: int, orient: u8, total_bps: int, cstyle: u8) -> (imsbs: int, npasses: int, segs: [][]u8) {
	if w <= 0 || h <= 0 { return 0, 0, nil }
	max_mag: u64 = 0
	for v in coeffs {
		av := u64(-v if v < 0 else v)
		if av > max_mag { max_mag = av }
	}
	if max_mag == 0 {
		return 0, 0, nil
	}
	top_bp := 0
	tmp := max_mag
	for tmp > 1 {
		tmp >>= 1
		top_bp += 1
	}
	imsbs = max(total_bps - 1 - top_bp, 0)
	bp := total_bps - 1 - imsbs

	stride := w + 2
	flags := make([]u16, stride * (h + 2))
	defer delete(flags)

	cx: [19][2]u8
	reset_cx := proc(c: ^[19][2]u8) {
		c^ = {}
		c[0] = {4, 0}
		c[17] = {3, 0}
		c[18] = {46, 0}
	}
	reset_cx(&cx)

	reset := (cstyle & 0x02) != 0
	restart := (cstyle & 0x04) != 0
	causal := (cstyle & 0x08) != 0
	segmark := (cstyle & 0x20) != 0

	mask_c := proc(f: u16, ly: int, c: bool) -> u16 {
		return (f & ~(_T_SIG_S | _T_SIG_SW | _T_SIG_SE)) if (c && ly == 3) else f
	}

	mq: _MQ_Test_Enc
	defer delete(mq.buf)
	_mqe_init(&mq)

	out_segs: [dynamic][]u8
	pass_type := 2 // Start at Cleanup
	for bp >= 0 {
		if restart && npasses > 0 {
			_mqe_init(&mq)
		}
		bit_mask := u64(1) << u32(bp)
		switch pass_type {
		case 0: // SPP
			for y0 := 0; y0 < h; y0 += 4 {
				ymax := min(y0 + 4, h)
				for x in 0 ..< w {
					for y := y0; y < ymax; y += 1 {
						idx := (y + 1) * stride + (x + 1)
						f := mask_c(flags[idx], y - y0, causal)
						if (f & _T_SIG) == 0 && (f & (_T_SIG_N | _T_SIG_NE | _T_SIG_E | _T_SIG_SE | _T_SIG_S | _T_SIG_SW | _T_SIG_W | _T_SIG_NW)) != 0 {
							flags[idx] |= _T_VISIT
							v := coeffs[y * w + x]
							av := u64(-v if v < 0 else v)
							sig := u8(1) if (av & bit_mask) != 0 else u8(0)
							_mqe_enc(&mq, &cx[_t_zc(f, orient)], sig)
							if sig != 0 {
								neg := u8(1) if v < 0 else u8(0)
								sc_i, xb := _t_sc(flags, stride, x, y)
								_mqe_enc(&mq, &cx[sc_i], neg ~ xb)
								_t_set_sig(flags, stride, x, y, neg)
							}
						}
					}
				}
			}
		case 1: // MRP
			for y0 := 0; y0 < h; y0 += 4 {
				ymax := min(y0 + 4, h)
				for x in 0 ..< w {
					for y := y0; y < ymax; y += 1 {
						idx := (y + 1) * stride + (x + 1)
						f := flags[idx]
						if (f & _T_SIG) != 0 && (f & _T_VISIT) == 0 {
							fc := mask_c(f, y - y0, causal)
							mctx: u32 = 16 if (f & _T_REFINE) != 0 else (15 if (fc & (_T_SIG_N | _T_SIG_NE | _T_SIG_E | _T_SIG_SE | _T_SIG_S | _T_SIG_SW | _T_SIG_W | _T_SIG_NW)) != 0 else 14)
							v := coeffs[y * w + x]
							av := u64(-v if v < 0 else v)
							b := u8(1) if (av & bit_mask) != 0 else u8(0)
							_mqe_enc(&mq, &cx[mctx], b)
							flags[idx] |= _T_REFINE
						}
					}
				}
			}
		case 2: // Cleanup
			for y0 := 0; y0 < h; y0 += 4 {
				ymax := min(y0 + 4, h)
				for x in 0 ..< w {
					start_y := y0
					if ymax - y0 == 4 {
						can_rlc := true
						for yy in 0 ..< 4 {
							f := mask_c(flags[(y0 + yy + 1) * stride + (x + 1)], yy, causal)
							if (f & (_T_SIG | _T_VISIT | _T_SIG_N | _T_SIG_NE | _T_SIG_E | _T_SIG_SE | _T_SIG_S | _T_SIG_SW | _T_SIG_W | _T_SIG_NW)) != 0 {
								can_rlc = false; break
							}
						}
						if can_rlc {
							first := -1
							for yy in 0 ..< 4 {
								v := coeffs[(y0 + yy) * w + x]
								av := u64(-v if v < 0 else v)
								if (av & bit_mask) != 0 { first = yy; break }
							}
							if first < 0 {
								_mqe_enc(&mq, &cx[17], 0)
								continue
							}
							_mqe_enc(&mq, &cx[17], 1)
							_mqe_enc(&mq, &cx[18], u8((first >> 1) & 1))
							_mqe_enc(&mq, &cx[18], u8(first & 1))
							y := y0 + first
							v := coeffs[y * w + x]
							neg := u8(1) if v < 0 else u8(0)
							sc_i, xb := _t_sc(flags, stride, x, y)
							_mqe_enc(&mq, &cx[sc_i], neg ~ xb)
							_t_set_sig(flags, stride, x, y, neg)
							start_y = y + 1
						}
					}
					for y := start_y; y < ymax; y += 1 {
						idx := (y + 1) * stride + (x + 1)
						f := flags[idx]
						if (f & (_T_SIG | _T_VISIT)) == 0 {
							fc := mask_c(f, y - y0, causal)
							v := coeffs[y * w + x]
							av := u64(-v if v < 0 else v)
							sig := u8(1) if (av & bit_mask) != 0 else u8(0)
							_mqe_enc(&mq, &cx[_t_zc(fc, orient)], sig)
							if sig != 0 {
								neg := u8(1) if v < 0 else u8(0)
								sc_i, xb := _t_sc(flags, stride, x, y)
								_mqe_enc(&mq, &cx[sc_i], neg ~ xb)
								_t_set_sig(flags, stride, x, y, neg)
							}
						}
						flags[idx] &= ~_T_VISIT
					}
				}
			}
			for y in 0 ..< h {
				for x in 0 ..< w {
					flags[(y + 1) * stride + (x + 1)] &= ~_T_VISIT
				}
			}
			if segmark {
				_mqe_enc(&mq, &cx[18], 1)
				_mqe_enc(&mq, &cx[18], 0)
				_mqe_enc(&mq, &cx[18], 1)
				_mqe_enc(&mq, &cx[18], 0)
			}
		}
		if reset { reset_cx(&cx) }
		npasses += 1
		if restart {
			append(&out_segs, _mqe_flush(&mq))
		}
		if pass_type == 2 {
			bp -= 1
			pass_type = 0
		} else {
			pass_type += 1
		}
	}
	if !restart {
		append(&out_segs, _mqe_flush(&mq))
	}
	return imsbs, npasses, out_segs[:]
}

@(private="file")
_Pkt_Writer :: struct {
	buf:      [dynamic]u8,
	cur_byte: u8,
	bit_pos:  u32,
	prev_ff:  bool,
}

@(private="file")
_pw_write_bit :: proc(pw: ^_Pkt_Writer, b: u32) {
	max_bits := u32(7) if pw.prev_ff else u32(8)
	shift := max_bits - 1 - pw.bit_pos
	if b != 0 {
		pw.cur_byte |= u8(1) << shift
	}
	pw.bit_pos += 1
	if pw.bit_pos == max_bits {
		append(&pw.buf, pw.cur_byte)
		pw.prev_ff = (pw.cur_byte == 0xFF)
		pw.cur_byte = 0
		pw.bit_pos = 0
	}
}

@(private="file")
_pw_write_bits :: proc(pw: ^_Pkt_Writer, val: u32, n: int) {
	for i := n - 1; i >= 0; i -= 1 {
		_pw_write_bit(pw, (val >> u32(i)) & 1)
	}
}

@(private="file")
_pw_align :: proc(pw: ^_Pkt_Writer) {
	if pw.bit_pos > 0 {
		append(&pw.buf, pw.cur_byte)
		pw.prev_ff = (pw.cur_byte == 0xFF)
		pw.cur_byte = 0
		pw.bit_pos = 0
	}
	if pw.prev_ff {
		append(&pw.buf, 0x00)
		pw.prev_ff = false
	}
}

@(private="file")
_pw_write_num_passes :: proc(pw: ^_Pkt_Writer, n: int) {
	if n == 1 { _pw_write_bit(pw, 0) }
	else if n == 2 { _pw_write_bits(pw, 0b10, 2) }
	else if n <= 5 { _pw_write_bits(pw, 0b1100 | u32(n - 3), 4) }
	else if n <= 36 { _pw_write_bits(pw, (0b1111 << 5) | u32(n - 6), 9) }
	else { _pw_write_bits(pw, (0b111111111 << 7) | u32(n - 37), 16) }
}

@(private="file")
_append_u16be :: proc(b: ^[dynamic]u8, v: u16) {
	append(b, u8(v >> 8), u8(v))
}

@(private="file")
_append_u32be :: proc(b: ^[dynamic]u8, v: u32) {
	append(b, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

@(private="file")
_wrap_jp2_box :: proc(b: ^[dynamic]u8, tag: string, payload: []u8) {
	_append_u32be(b, u32(8 + len(payload)))
	append(b, tag[0], tag[1], tag[2], tag[3])
	append(b, ..payload)
}

// Encodes a single- or multi-tile image cleanly into a valid J2K codestream (<= 64x64 per tile).
@(private="file")
_encode_j2k_test_image :: proc(
	pixels: []u16,
	w, h, chans, prec: int,
	tile_w, tile_h: int,
	nl: int,
	rev: bool,
	mct: bool,
	prog: u8 = 0,
	cstyle: u8 = 0,
	use_sop := false,
	use_eph := false,
	roi_shift := 0,
) -> []u8 {
	out: [dynamic]u8
	// SOC + SIZ
	append(&out, 0xFF, 0x4F, 0xFF, 0x51)
	_append_u16be(&out, u16(38 + 3 * chans))
	_append_u16be(&out, 0)
	_append_u32be(&out, u32(w))
	_append_u32be(&out, u32(h))
	_append_u32be(&out, 0); _append_u32be(&out, 0)
	_append_u32be(&out, u32(tile_w))
	_append_u32be(&out, u32(tile_h))
	_append_u32be(&out, 0); _append_u32be(&out, 0)
	_append_u16be(&out, u16(chans))
	for _ in 0 ..< chans {
		append(&out, u8(prec - 1), 1, 1)
	}

	// COD
	append(&out, 0xFF, 0x52)
	_append_u16be(&out, 12)
	scod := u8((0x02 if use_sop else 0) | (0x04 if use_eph else 0))
	append(&out, scod, prog, 0, 1, 1 if mct else 0, u8(nl), 4, 4, cstyle, 1 if rev else 0)

	// QCD
	append(&out, 0xFF, 0x5C)
	n_sb := 1 + 3 * nl
	guard := 2 + roi_shift
	if rev {
		_append_u16be(&out, u16(3 + n_sb))
		append(&out, u8(guard << 5))
		for s in 0 ..< n_sb {
			gain := 0 if s == 0 else (1 if ((s - 1) % 3) < 2 else 2)
			eps := prec + gain + (1 if mct else 0)
			append(&out, u8(eps << 3))
		}
	} else {
		_append_u16be(&out, u16(3 + 2 * n_sb))
		append(&out, u8((guard << 5) | 2))
		for s in 0 ..< n_sb {
			gain := 0 if s == 0 else (1 if ((s - 1) % 3) < 2 else 2)
			// Delta = 0.25 => eps = prec + gain + 2
			eps := prec + gain + 2
			_append_u16be(&out, u16(eps << 11))
		}
	}

	// Optional RGN
	if roi_shift > 0 {
		for c in 0 ..< chans {
			append(&out, 0xFF, 0x5E)
			_append_u16be(&out, 5 if chans < 257 else 6)
			if chans < 257 { append(&out, u8(c)) } else { _append_u16be(&out, u16(c)) }
			append(&out, 0, u8(roi_shift))
		}
	}

	ntx := (w + tile_w - 1) / tile_w
	nty := (h + tile_h - 1) / tile_h

	Band_Data :: struct {
		orient:    u8,
		total_bps: int,
		w, h:      int,
		coeffs:    []i64,
		imsbs:     int,
		npasses:   int,
		segs:      [][]u8,
	}

	for ty in 0 ..< nty {
		for tx in 0 ..< ntx {
			tidx := ty * ntx + tx
			tx0 := tx * tile_w; ty0 := ty * tile_h
			tx1 := min(w, (tx + 1) * tile_w); ty1 := min(h, (ty + 1) * tile_h)
			tw := tx1 - tx0; th := ty1 - ty0

			// Per-component level-shifted tile values + optional MCT
			comp_i := make([][]i64, chans)
			comp_f := make([][]f64, chans)
			defer {
				for c in 0 ..< chans { delete(comp_i[c]); delete(comp_f[c]) }
				delete(comp_i); delete(comp_f)
			}
			half_dc := i64(1) << u32(prec - 1)
			for c in 0 ..< chans {
				comp_i[c] = make([]i64, tw * th)
				comp_f[c] = make([]f64, tw * th)
				for y in 0 ..< th {
					for x in 0 ..< tw {
						sv := i64(pixels[((ty0 + y) * w + (tx0 + x)) * chans + c]) - half_dc
						comp_i[c][y * tw + x] = sv
						comp_f[c][y * tw + x] = f64(sv)
					}
				}
			}
			if mct && chans >= 3 {
				for i in 0 ..< tw * th {
					if rev {
						r, g, b := comp_i[0][i], comp_i[1][i], comp_i[2][i]
						y0 := (r + 2 * g + b) >> 2
						u0 := b - g
						v0 := r - g
						comp_i[0][i], comp_i[1][i], comp_i[2][i] = y0, u0, v0
					} else {
						r, g, b := comp_f[0][i], comp_f[1][i], comp_f[2][i]
						y0 := 0.299 * r + 0.587 * g + 0.114 * b
						cb := -0.16875 * r - 0.33126 * g + 0.5 * b
						cr := 0.5 * r - 0.41869 * g - 0.08131 * b
						comp_f[0][i], comp_f[1][i], comp_f[2][i] = y0, cb, cr
					}
				}
			}

			// Forward 2D DWT for each component, collecting subbands [r][b]
			bands := make([][][dynamic]Band_Data, chans)
			defer {
				for c in 0 ..< chans {
					for r in 0 ..= nl {
						for &bd in bands[c][r] {
							delete(bd.coeffs)
							for s in bd.segs { delete(s) }
							delete(bd.segs)
						}
						delete(bands[c][r])
					}
					delete(bands[c])
				}
				delete(bands)
			}

			for c in 0 ..< chans {
				bands[c] = make([][dynamic]Band_Data, nl + 1)
				if rev {
					cur := slice.clone(comp_i[c])
					cx0, cy0, cx1, cy1 := tx0, ty0, tx1, ty1
					for r := nl; r >= 1; r -= 1 {
						cw := cx1 - cx0; ch := cy1 - cy0
						nw_l := (cx1 + 1) / 2 - (cx0 + 1) / 2
						nh_l := (cy1 + 1) / 2 - (cy0 + 1) / 2
						nw_h := cx1 / 2 - cx0 / 2
						nh_h := cy1 / 2 - cy0 / 2

						hl_buf := make([]i64, cw * nh_l)
						hh_buf := make([]i64, cw * nh_h)
						ll_x0 := (cx0 + 1) / 2; ll_x1 := (cx1 + 1) / 2
						lh_x0 := cx0 / 2;       lh_x1 := cx1 / 2

						// Column transform first (matching vertical->horizontal symmetry), or row then col:
						ll_tmp := make([]i64, nw_l * ch)
						hl_tmp := make([]i64, nw_h * ch)
						for y in 0 ..< ch {
							lo, ho := _t_fdwt_53_1d(cur[y * cw:(y + 1) * cw], cx0, cx1)
							if len(lo) > 0 { copy(ll_tmp[y * nw_l:], lo) }
							if len(ho) > 0 { copy(hl_tmp[y * nw_h:], ho) }
							delete(lo); delete(ho)
						}
						ll_next := make([]i64, nw_l * nh_l)
						lh_buf  := make([]i64, nw_l * nh_h)
						col_in  := make([]i64, ch)
						for x in 0 ..< nw_l {
							for y in 0 ..< ch { col_in[y] = ll_tmp[y * nw_l + x] }
							lo, ho := _t_fdwt_53_1d(col_in, cy0, cy1)
							for y in 0 ..< nh_l { ll_next[y * nw_l + x] = lo[y] }
							for y in 0 ..< nh_h { lh_buf[y * nw_l + x] = ho[y] }
							delete(lo); delete(ho)
						}
						hl_final := make([]i64, nw_h * nh_l)
						hh_final := make([]i64, nw_h * nh_h)
						for x in 0 ..< nw_h {
							for y in 0 ..< ch { col_in[y] = hl_tmp[y * nw_h + x] }
							lo, ho := _t_fdwt_53_1d(col_in, cy0, cy1)
							for y in 0 ..< nh_l { hl_final[y * nw_h + x] = lo[y] }
							for y in 0 ..< nh_h { hh_final[y * nw_h + x] = ho[y] }
							delete(lo); delete(ho)
						}
						delete(ll_tmp); delete(hl_tmp); delete(col_in); delete(hl_buf); delete(hh_buf)
						_ = ll_x0; _ = ll_x1; _ = lh_x0; _ = lh_x1

						for buf, bi in ([?][]i64{hl_final, lh_buf, hh_final}) {
							bw_b := nw_h if (bi == 0 || bi == 2) else nw_l
							bh_b := nh_l if bi == 0 else nh_h
							orient := u8(bi + 1)
							gain := 1 if (orient == 1 || orient == 2) else 2
							eps := prec + gain + (1 if mct else 0)
							tbps := guard + eps - 1
							if roi_shift > 0 {
								for &v in buf { v <<= u32(roi_shift) }
							}
							im, np, sgs := _t_encode_cblk(buf, bw_b, bh_b, orient, tbps, cstyle)
							append(&bands[c][r], Band_Data{orient = orient, total_bps = tbps, w = bw_b, h = bh_b, coeffs = buf, imsbs = im, npasses = np, segs = sgs})
						}
						delete(cur)
						cur = ll_next
						cx0 = (cx0 + 1) / 2; cy0 = (cy0 + 1) / 2
						cx1 = (cx1 + 1) / 2; cy1 = (cy1 + 1) / 2
					}
					eps0 := prec + (1 if mct else 0)
					tbps0 := guard + eps0 - 1
					if roi_shift > 0 {
						for &v in cur { v <<= u32(roi_shift) }
					}
					im0, np0, sgs0 := _t_encode_cblk(cur, cx1 - cx0, cy1 - cy0, 0, tbps0, cstyle)
					append(&bands[c][0], Band_Data{orient = 0, total_bps = tbps0, w = cx1 - cx0, h = cy1 - cy0, coeffs = cur, imsbs = im0, npasses = np0, segs = sgs0})
				} else {
					cur := slice.clone(comp_f[c])
					cx0, cy0, cx1, cy1 := tx0, ty0, tx1, ty1
					for r := nl; r >= 1; r -= 1 {
						cw := cx1 - cx0; ch := cy1 - cy0
						nw_l := (cx1 + 1) / 2 - (cx0 + 1) / 2
						nh_l := (cy1 + 1) / 2 - (cy0 + 1) / 2
						nw_h := cx1 / 2 - cx0 / 2
						nh_h := cy1 / 2 - cy0 / 2
						ll_tmp := make([]f64, nw_l * ch)
						hl_tmp := make([]f64, nw_h * ch)
						for y in 0 ..< ch {
							lo, ho := _t_fdwt_97_1d(cur[y * cw:(y + 1) * cw], cx0, cx1)
							if len(lo) > 0 { copy(ll_tmp[y * nw_l:], lo) }
							if len(ho) > 0 { copy(hl_tmp[y * nw_h:], ho) }
							delete(lo); delete(ho)
						}
						ll_next := make([]f64, nw_l * nh_l)
						lh_buf  := make([]f64, nw_l * nh_h)
						hl_final := make([]f64, nw_h * nh_l)
						hh_final := make([]f64, nw_h * nh_h)
						col_in  := make([]f64, ch)
						for x in 0 ..< nw_l {
							for y in 0 ..< ch { col_in[y] = ll_tmp[y * nw_l + x] }
							lo, ho := _t_fdwt_97_1d(col_in, cy0, cy1)
							for y in 0 ..< nh_l { ll_next[y * nw_l + x] = lo[y] }
							for y in 0 ..< nh_h { lh_buf[y * nw_l + x] = ho[y] }
							delete(lo); delete(ho)
						}
						for x in 0 ..< nw_h {
							for y in 0 ..< ch { col_in[y] = hl_tmp[y * nw_h + x] }
							lo, ho := _t_fdwt_97_1d(col_in, cy0, cy1)
							for y in 0 ..< nh_l { hl_final[y * nw_h + x] = lo[y] }
							for y in 0 ..< nh_h { hh_final[y * nw_h + x] = ho[y] }
							delete(lo); delete(ho)
						}
						delete(ll_tmp); delete(hl_tmp); delete(col_in)
						for fbuf, bi in ([?][]f64{hl_final, lh_buf, hh_final}) {
							defer delete(fbuf)
							bw_b := nw_h if (bi == 0 || bi == 2) else nw_l
							bh_b := nh_l if bi == 0 else nh_h
							orient := u8(bi + 1)
							gain := 1 if (orient == 1 || orient == 2) else 2
							eps := prec + gain + 2
							tbps := guard + eps - 1
							// Quantize with Delta = 0.25 => q = round(coeff * 4.0)
							q := make([]i64, len(fbuf))
							for k in 0 ..< len(fbuf) {
								q[k] = i64(math.round(fbuf[k] * 4.0))
								if roi_shift > 0 { q[k] <<= u32(roi_shift) }
							}
							im, np, sgs := _t_encode_cblk(q, bw_b, bh_b, orient, tbps, cstyle)
							append(&bands[c][r], Band_Data{orient = orient, total_bps = tbps, w = bw_b, h = bh_b, coeffs = q, imsbs = im, npasses = np, segs = sgs})
						}
						delete(cur)
						cur = ll_next
						cx0 = (cx0 + 1) / 2; cy0 = (cy0 + 1) / 2
						cx1 = (cx1 + 1) / 2; cy1 = (cy1 + 1) / 2
					}
					q0 := make([]i64, len(cur))
					for k in 0 ..< len(cur) {
						q0[k] = i64(math.round(cur[k] * 4.0))
						if roi_shift > 0 { q0[k] <<= u32(roi_shift) }
					}
					delete(cur)
					tbps0 := guard + (prec + 2) - 1
					im0, np0, sgs0 := _t_encode_cblk(q0, cx1 - cx0, cy1 - cy0, 0, tbps0, cstyle)
					append(&bands[c][0], Band_Data{orient = 0, total_bps = tbps0, w = cx1 - cx0, h = cy1 - cy0, coeffs = q0, imsbs = im0, npasses = np0, segs = sgs0})
				}
			}

			// Emit packets in requested progression order (1 layer, 1 precinct per resolution)
			tile_body: [dynamic]u8
			defer delete(tile_body)

			emit_pkt := proc(dst: ^[dynamic]u8, band_list: []Band_Data, sop: bool, eph: bool, seq_idx: u16) {
				if sop {
					append(dst, 0xFF, 0x91, 0x00, 0x04)
					_append_u16be(dst, seq_idx)
				}
				pw: _Pkt_Writer
				defer delete(pw.buf)
				any_nonempty := false
				for b in band_list {
					if b.npasses > 0 { any_nonempty = true; break }
				}
				if !any_nonempty {
					_pw_write_bit(&pw, 0)
					_pw_align(&pw)
					append(dst, ..pw.buf[:])
					if eph { append(dst, 0xFF, 0x92) }
					return
				}
				_pw_write_bit(&pw, 1)
				for b in band_list {
					if b.w <= 0 || b.h <= 0 { continue }
					if b.npasses == 0 {
						_pw_write_bit(&pw, 0) // inclusion > layer 0
						continue
					}
					_pw_write_bit(&pw, 1) // included in layer 0
					for _ in 0 ..< b.imsbs { _pw_write_bit(&pw, 0) }
					_pw_write_bit(&pw, 1) // imsbs tag-tree
					_pw_write_num_passes(&pw, b.npasses)
					// Determine needed Lblock for all segments
					lblock := 3
					for seg in b.segs {
						need_len := len(seg)
						sp := b.npasses if len(b.segs) == 1 else 1
						flog := 0; t := sp; for t > 1 { t >>= 1; flog += 1 }
						for (1 << u32(lblock + flog)) <= need_len {
							_pw_write_bit(&pw, 1)
							lblock += 1
						}
					}
					_pw_write_bit(&pw, 0)
					for seg in b.segs {
						sp := b.npasses if len(b.segs) == 1 else 1
						flog := 0; t := sp; for t > 1 { t >>= 1; flog += 1 }
						_pw_write_bits(&pw, u32(len(seg)), lblock + flog)
					}
				}
				_pw_align(&pw)
				append(dst, ..pw.buf[:])
				if eph { append(dst, 0xFF, 0x92) }
				for b in band_list {
					if b.npasses > 0 {
						for seg in b.segs { append(dst, ..seg) }
					}
				}
			}

			seq_idx: u16 = 0
			if prog == 0 || prog == 1 || prog == 2 { // LRCP / RLCP / RPCL (identical for 1 layer, 1 precinct)
				for r in 0 ..= nl {
					for c in 0 ..< chans {
						emit_pkt(&tile_body, bands[c][r][:], use_sop, use_eph, seq_idx)
						seq_idx += 1
					}
				}
			} else { // PCRL / CPRL
				for c in 0 ..< chans {
					for r in 0 ..= nl {
						emit_pkt(&tile_body, bands[c][r][:], use_sop, use_eph, seq_idx)
						seq_idx += 1
					}
				}
			}

			// Emit SOT + SOD + tile_body
			append(&out, 0xFF, 0x90)
			_append_u16be(&out, 10)
			_append_u16be(&out, u16(tidx))
			_append_u32be(&out, u32(14 + len(tile_body)))
			append(&out, 0, 1)
			append(&out, 0xFF, 0x93)
			append(&out, ..tile_body[:])
		}
	}
	append(&out, 0xFF, 0xD9) // EOC
	return out[:]
}

@(private="file")
_wrap_codestream_in_jp2 :: proc(cs: []u8, w, h, chans, bpc: int, enum_cs: u32, icc: []u8 = nil) -> []u8 {
	out: [dynamic]u8
	_wrap_jp2_box(&out, "jP  ", {0x0D, 0x0A, 0x87, 0x0A})
	_wrap_jp2_box(&out, "ftyp", {'j','p','2',' ', 0,0,0,0, 'j','p','2',' '})

	jp2h: [dynamic]u8
	defer delete(jp2h)
	ihdr: [14]u8
	ihdr[0] = u8(h >> 24); ihdr[1] = u8(h >> 16); ihdr[2] = u8(h >> 8); ihdr[3] = u8(h)
	ihdr[4] = u8(w >> 24); ihdr[5] = u8(w >> 16); ihdr[6] = u8(w >> 8); ihdr[7] = u8(w)
	ihdr[8] = u8(chans >> 8); ihdr[9] = u8(chans)
	ihdr[10] = u8(bpc - 1)
	ihdr[11] = 7
	_wrap_jp2_box(&jp2h, "ihdr", ihdr[:])

	if len(icc) > 0 {
		colr := make([]u8, 3 + len(icc))
		defer delete(colr)
		colr[0] = 2 // ICC restricted
		copy(colr[3:], icc)
		_wrap_jp2_box(&jp2h, "colr", colr)
	} else {
		colr := [7]u8{1, 0, 0, u8(enum_cs >> 24), u8(enum_cs >> 16), u8(enum_cs >> 8), u8(enum_cs)}
		_wrap_jp2_box(&jp2h, "colr", colr[:])
	}
	_wrap_jp2_box(&out, "jp2h", jp2h[:])
	_wrap_jp2_box(&out, "jp2c", cs)
	return out[:]
}

// ============================================================================
// Tests: Reversible 5-3, Multi-Tile, 12-bit, Irreversible 9-7 ICT, Downscale
// ============================================================================

@(test)
test_jpx_reversible_53_multitile_and_12bit :: proc(t: ^testing.T) {
	// 1. Grayscale 8-bit lossless 5-3 with odd dimensions (17x13), NL=2, raw J2K.
	w1, h1 := 17, 13
	g_in := make([]u16, w1 * h1)
	defer delete(g_in)
	for y in 0 ..< h1 {
		for x in 0 ..< w1 {
			g_in[y * w1 + x] = u16((x * 13 + y * 17 + (x ~ y) * 5) & 0xFF)
		}
	}
	cs1 := _encode_j2k_test_image(g_in, w1, h1, 1, 8, w1, h1, 2, true, false)
	defer delete(cs1)

	res1, err1 := codec.decode_jpx(cs1, w1 * h1)
	defer codec.jpx_result_destroy(&res1)
	testing.expect_value(t, err1, codec.Error.None)
	testing.expect_value(t, res1.width, w1)
	testing.expect_value(t, res1.height, h1)
	testing.expect_value(t, res1.channels, 1)
	testing.expect_value(t, res1.depth, 8)
	for i in 0 ..< len(g_in) {
		testing.expect_value(t, res1.pixels[i], u8(g_in[i]))
	}

	// 2. Multi-tile RGB RCT 5-3 lossless wrapped in JP2 box container (`2x2` tiles on 19x15).
	w2, h2 := 19, 15
	rgb_in := make([]u16, w2 * h2 * 3)
	defer delete(rgb_in)
	for y in 0 ..< h2 {
		for x in 0 ..< w2 {
			base := (y * w2 + x) * 3
			rgb_in[base + 0] = u16((x * 17 + y * 7) & 0xFF)
			rgb_in[base + 1] = u16((y * 19 + 40) & 0xFF)
			rgb_in[base + 2] = u16(((x + y) * 11 + 80) & 0xFF)
		}
	}
	cs2 := _encode_j2k_test_image(rgb_in, w2, h2, 3, 8, 10, 8, 2, true, true, 0, 0x2E, true, true) // RESET+RESTART+CAUSAL+SEGMARK+SOP+EPH!
	defer delete(cs2)
	jp2_2 := _wrap_codestream_in_jp2(cs2, w2, h2, 3, 8, 16)
	defer delete(jp2_2)

	res2, err2 := codec.decode_jpx(jp2_2, w2 * h2 * 3)
	defer codec.jpx_result_destroy(&res2)
	testing.expect_value(t, err2, codec.Error.None)
	testing.expect_value(t, res2.color_space, codec.JPX_Color_Space.sRGB)
	for i in 0 ..< len(rgb_in) {
		testing.expect_value(t, res2.pixels[i], u8(rgb_in[i]))
	}

	// 3. 12-bit RGB RCT lossless -> depth=16 output!
	w3, h3 := 12, 10
	rgb12 := make([]u16, w3 * h3 * 3)
	defer delete(rgb12)
	for i in 0 ..< len(rgb12) {
		rgb12[i] = u16((i * 137 + 19) & 0xFFF)
	}
	cs3 := _encode_j2k_test_image(rgb12, w3, h3, 3, 12, w3, h3, 1, true, true, 4) // CPRL
	defer delete(cs3)
	res3, err3 := codec.decode_jpx(cs3, w3 * h3 * 3 * 2)
	defer codec.jpx_result_destroy(&res3)
	testing.expect_value(t, err3, codec.Error.None)
	testing.expect_value(t, res3.precision, 12)
	testing.expect_value(t, res3.depth, 16)
	got16 := slice.reinterpret([]u16, res3.pixels)
	for i in 0 ..< len(rgb12) {
		testing.expect_value(t, got16[i], rgb12[i])
	}
}

@(test)
test_jpx_irreversible_97_ict_downscale_icc_and_pipeline :: proc(t: ^testing.T) {
	w, h := 32, 24
	rgb := make([]u16, w * h * 3)
	defer delete(rgb)
	for y in 0 ..< h {
		for x in 0 ..< w {
			base := (y * w + x) * 3
			rgb[base + 0] = u16(min(20 + x * 7, 255))
			rgb[base + 1] = u16(min(40 + y * 8, 255))
			rgb[base + 2] = u16(clamp(220 - x * 4 - y * 3, 0, 255))
		}
	}

	// 9-7 irreversible + ICT, 3 DWT levels, ROI Maxshift=4, RLCP
	cs := _encode_j2k_test_image(rgb, w, h, 3, 8, w, h, 3, false, true, 1, 0, false, false, 4)
	defer delete(cs)
	fake_icc := []u8{'t', 'e', 's', 't', '-', 'i', 'c', 'c'}
	jp2 := _wrap_codestream_in_jp2(cs, w, h, 3, 8, 16, fake_icc)
	defer delete(jp2)

	res, err := codec.decode_jpx(jp2, w * h * 3)
	defer codec.jpx_result_destroy(&res)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect_value(t, res.width, w)
	testing.expect_value(t, res.height, h)
	testing.expect_value(t, res.color_space, codec.JPX_Color_Space.ICC_Restricted)
	testing.expect(t, bytes.equal(res.icc_profile, fake_icc), "ICC profile mismatch")
	max_diff := 0
	for i in 0 ..< len(rgb) {
		d := abs(int(res.pixels[i]) - int(rgb[i]))
		if d > max_diff { max_diff = d }
	}
	testing.expect(t, max_diff <= 2, "9-7 ICT max error too high")

	// Resolution-level downscaling (`discard_levels = 1` -> 16x12, budget only fits 16x12*3, NOT 32x24*3!)
	dp := codec.JPX_Params{discard_levels = 1}
	res_d1, err_d1 := codec.decode_jpx(jp2, 16 * 12 * 3, dp)
	defer codec.jpx_result_destroy(&res_d1)
	testing.expect_value(t, err_d1, codec.Error.None)
	testing.expect_value(t, res_d1.width, 16)
	testing.expect_value(t, res_d1.height, 12)
	testing.expect_value(t, res_d1.channels, 3)

	// Full-res under same tight budget fails cleanly before allocation!
	bf, berr := codec.decode_jpx(jp2, 16 * 12 * 3)
	defer codec.jpx_result_destroy(&bf)
	testing.expect_value(t, berr, codec.Error.Output_Budget_Exceeded)

	// ASCIIHex -> JPXDecode pipeline frees icc_profile cleanly with zero leaks!
	hex_src := make([]u8, len(jp2) * 2 + 1)
	defer delete(hex_src)
	hex_digits := "0123456789ABCDEF"
	for b, i in jp2 {
		hex_src[i * 2] = hex_digits[b >> 4]
		hex_src[i * 2 + 1] = hex_digits[b & 0xF]
	}
	hex_src[len(jp2) * 2] = '>'
	p_specs := []codec.Filter_Spec{
		{kind = .ASCIIHexDecode, params = codec.DEFAULT_DECODE_PARAMS, max_output_bytes = -1},
		{kind = .JPXDecode, params = codec.DEFAULT_DECODE_PARAMS, max_output_bytes = -1},
	}
	pipe_out, pipe_err := codec.decode_pipeline(p_specs, hex_src, w * h * 3)
	defer delete(pipe_out)
	testing.expect_value(t, pipe_err, codec.Error.None)
	testing.expect(t, bytes.equal(pipe_out, res.pixels), "ASCIIHex->JPX pipeline mismatch")
}

@(test)
test_jpx_palette_and_sycc :: proc(t: ^testing.T) {
	w, h := 8, 8
	idx_pix := make([]u16, w * h)
	defer delete(idx_pix)
	for i in 0 ..< len(idx_pix) { idx_pix[i] = u16(i % 4) }
	cs := _encode_j2k_test_image(idx_pix, w, h, 1, 8, w, h, 1, true, false)
	defer delete(cs)

	// Build JP2 with pclr palette (4 entries -> RGB) + jp2c
	out: [dynamic]u8
	defer delete(out)
	_wrap_jp2_box(&out, "jP  ", {0x0D, 0x0A, 0x87, 0x0A})
	_wrap_jp2_box(&out, "ftyp", {'j','p','2',' ', 0,0,0,0, 'j','p','2',' '})
	jp2h: [dynamic]u8
	defer delete(jp2h)
	ihdr := [14]u8{0,0,0,8, 0,0,0,8, 0,1, 7, 7, 0, 0}
	_wrap_jp2_box(&jp2h, "ihdr", ihdr[:])
	_wrap_jp2_box(&jp2h, "colr", {1,0,0, 0,0,0,16})
	// pclr: NE=4, NPC=3, bits=7,7,7 (8-bit unsigned), entries: R,G,B
	pclr := [?]u8{
		0, 4, 3, 7, 7, 7,
		200, 10, 20,
		10, 210, 30,
		20, 30, 220,
		250, 240, 230,
	}
	_wrap_jp2_box(&jp2h, "pclr", pclr[:])
	_wrap_jp2_box(&out, "jp2h", jp2h[:])
	_wrap_jp2_box(&out, "jp2c", cs)

	res, err := codec.decode_jpx(out[:], w * h * 3)
	defer codec.jpx_result_destroy(&res)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect_value(t, res.channels, 3)
	testing.expect_value(t, res.pixels[0], u8(200))
	testing.expect_value(t, res.pixels[1], u8(10))
	testing.expect_value(t, res.pixels[2], u8(20))
	testing.expect_value(t, res.pixels[3], u8(10))
	testing.expect_value(t, res.pixels[4], u8(210))
	testing.expect_value(t, res.pixels[5], u8(30))
}

@(test)
test_jpx_hostile_vectors_and_budgets :: proc(t: ^testing.T) {
	// 1. jpx_componente_vacio: XOsiz=1, Xsiz=200, XRsiz=255 -> component width == 0!
	bad_empty: [dynamic]u8
	defer delete(bad_empty)
	append(&bad_empty, 0xFF, 0x4F, 0xFF, 0x51)
	_append_u16be(&bad_empty, 41)
	_append_u16be(&bad_empty, 0)
	_append_u32be(&bad_empty, 200); _append_u32be(&bad_empty, 200)
	_append_u32be(&bad_empty, 1);   _append_u32be(&bad_empty, 1)
	_append_u32be(&bad_empty, 200); _append_u32be(&bad_empty, 200)
	_append_u32be(&bad_empty, 0);   _append_u32be(&bad_empty, 0)
	_append_u16be(&bad_empty, 1)
	append(&bad_empty, 7, 255, 1) // comp_w = ceil(200/255) - ceil(1/255) = 1 - 1 = 0!
	append(&bad_empty, 0xFF, 0x52, 0, 12, 0, 0, 0, 1, 0, 0, 2, 2, 0, 1)
	append(&bad_empty, 0xFF, 0x5C, 0, 4, 0x40, 0x40)
	append(&bad_empty, 0xFF, 0xD9)
	re1, ee1 := codec.decode_jpx(bad_empty[:], 1024 * 1024)
	defer codec.jpx_result_destroy(&re1)
	testing.expect_value(t, ee1, codec.Error.JPX_Invalid_Codestream)

	// 2. jpx_caja_corta: LBox=1, XLBox=8 < 16!
	short_box := [?]u8{
		0, 0, 0, 12, 'j', 'P', ' ', ' ', 0x0D, 0x0A, 0x87, 0x0A,
		0, 0, 0, 1, 'j', 'p', '2', 'h', 0, 0, 0, 0, 0, 0, 0, 8,
	}
	rb1, eb1 := codec.decode_jpx(short_box[:], 4096)
	defer codec.jpx_result_destroy(&rb1)
	testing.expect_value(t, eb1, codec.Error.JPX_Invalid_Box)

	// 3. jpx_cajas: 5000+ empty nested/repeated boxes -> instant rejection without stack overflow!
	boxes: [dynamic]u8
	defer delete(boxes)
	_wrap_jp2_box(&boxes, "jP  ", {0x0D, 0x0A, 0x87, 0x0A})
	for _ in 0 ..< 5000 {
		append(&boxes, 0, 0, 0, 8, 'f', 'r', 'e', 'e')
	}
	rc1, ec1 := codec.decode_jpx(boxes[:], 4096)
	defer codec.jpx_result_destroy(&rc1)
	testing.expect_value(t, ec1, codec.Error.JPX_Invalid_Box)

	// Also deeply nested jp2h inside jp2h -> rejected immediately!
	nested: [dynamic]u8
	defer delete(nested)
	_wrap_jp2_box(&nested, "jP  ", {0x0D, 0x0A, 0x87, 0x0A})
	append(&nested, 0,0,0,16, 'j','p','2','h', 0,0,0,8, 'j','p','2','h')
	rn1, en1 := codec.decode_jpx(nested[:], 4096)
	defer codec.jpx_result_destroy(&rn1)
	testing.expect_value(t, en1, codec.Error.JPX_Invalid_Box)

	// 4. jpx_componentes: 64-component image decodes cleanly without fixed-stack caps!
	ncomp := 64
	p64 := make([]u16, 4 * 4 * ncomp)
	defer delete(p64)
	for i in 0 ..< len(p64) { p64[i] = u16(i & 0xFF) }
	cs64 := _encode_j2k_test_image(p64, 4, 4, ncomp, 8, 4, 4, 1, true, false)
	defer delete(cs64)
	res64, err64 := codec.decode_jpx(cs64, 4 * 4 * ncomp)
	defer codec.jpx_result_destroy(&res64)
	testing.expect_value(t, err64, codec.Error.None)
	testing.expect_value(t, res64.channels, ncomp)
	for i in 0 ..< len(p64) { testing.expect_value(t, res64.pixels[i], u8(p64[i])) }

	// 5. jpx_tramos: COD with layers=65535 and POC with 9000 entries -> bounded & fast!
	tramos: [dynamic]u8
	defer delete(tramos)
	append(&tramos, 0xFF, 0x4F, 0xFF, 0x51)
	_append_u16be(&tramos, 41); _append_u16be(&tramos, 0)
	_append_u32be(&tramos, 8); _append_u32be(&tramos, 8)
	_append_u32be(&tramos, 0); _append_u32be(&tramos, 0)
	_append_u32be(&tramos, 8); _append_u32be(&tramos, 8)
	_append_u32be(&tramos, 0); _append_u32be(&tramos, 0)
	_append_u16be(&tramos, 1); append(&tramos, 7, 1, 1)
	// COD with 65535 layers (`FF FF`)
	append(&tramos, 0xFF, 0x52); _append_u16be(&tramos, 12)
	append(&tramos, 0, 0, 0xFF, 0xFF, 0, 1, 4, 4, 0, 1)
	// QCD
	append(&tramos, 0xFF, 0x5C); _append_u16be(&tramos, 7); append(&tramos, 0x40, 0x40, 0x48, 0x48, 0x50)
	// 9000 POC entries in one POC marker (`2 + 9000*7 = 63002 <= 65535`)!
	append(&tramos, 0xFF, 0x5F); _append_u16be(&tramos, u16(2 + 9000 * 7))
	for _ in 0 ..< 9000 {
		append(&tramos, 0, 0)
		_append_u16be(&tramos, 65535)
		append(&tramos, 2, 1, 0)
	}
	append(&tramos, 0xFF, 0x90); _append_u16be(&tramos, 10); _append_u16be(&tramos, 0); _append_u32be(&tramos, 15); append(&tramos, 0, 1, 0xFF, 0x93, 0x00, 0xFF, 0xD9)

	rt, et := codec.decode_jpx(tramos[:], 64)
	defer codec.jpx_result_destroy(&rt)
	testing.expect_value(t, et, codec.Error.None)
	testing.expect_value(t, rt.width, 8)
	testing.expect_value(t, rt.height, 8)

	// 6. Decompression bomb: 65536x65536 RGB rejected before allocation!
	bomb: [dynamic]u8
	defer delete(bomb)
	append(&bomb, 0xFF, 0x4F, 0xFF, 0x51)
	_append_u16be(&bomb, 47); _append_u16be(&bomb, 0)
	_append_u32be(&bomb, 65536); _append_u32be(&bomb, 65536)
	_append_u32be(&bomb, 0); _append_u32be(&bomb, 0)
	_append_u32be(&bomb, 65536); _append_u32be(&bomb, 65536)
	_append_u32be(&bomb, 0); _append_u32be(&bomb, 0)
	_append_u16be(&bomb, 3)
	for _ in 0 ..< 3 { append(&bomb, 7, 1, 1) }
	append(&bomb, 0xFF, 0x52); _append_u16be(&bomb, 12); append(&bomb, 0, 0, 0, 1, 0, 5, 4, 4, 0, 1)
	append(&bomb, 0xFF, 0x5C); _append_u16be(&bomb, 4); append(&bomb, 0x40, 0x40)
	append(&bomb, 0xFF, 0xD9)
	rbomb, ebomb := codec.decode_jpx(bomb[:], 1024 * 1024)
	defer codec.jpx_result_destroy(&rbomb)
	testing.expect_value(t, ebomb, codec.Error.Output_Budget_Exceeded)
}

@(test)
test_jpx_hostile_bloques_and_teselas :: proc(t: ^testing.T) {
	// 1a. jpx_bloques (lazy precincts + empty IDWT skip):
	// 16384x16384 1-comp image with NL=10, 4x4 codeblocks (~16.7M theoretical cbs!),
	// downscaled via discard_levels=8 to 64x64 (4096B <= 64KB). Empty packets `{0x00}` must succeed with tiny memory.
	build_bloques_cs :: proc(sod_payload: []u8) -> [dynamic]u8 {
		cs: [dynamic]u8
		append(&cs, 0xFF, 0x4F, 0xFF, 0x51)
		_append_u16be(&cs, 41); _append_u16be(&cs, 0)
		_append_u32be(&cs, 16384); _append_u32be(&cs, 16384)
		_append_u32be(&cs, 0); _append_u32be(&cs, 0)
		_append_u32be(&cs, 16384); _append_u32be(&cs, 16384)
		_append_u32be(&cs, 0); _append_u32be(&cs, 0)
		_append_u16be(&cs, 1)
		append(&cs, 7, 1, 1)
		// COD: Scod=0 (PPx=PPy=15 default), LRCP, layers=1, MCT=0, NL=10, xcb=0 (+2=>4), ycb=0 (+2=>4), cstyle=0, xform=1 (5-3)
		append(&cs, 0xFF, 0x52); _append_u16be(&cs, 12)
		append(&cs, 0, 0, 0, 1, 0, 10, 0, 0, 0, 1)
		// QCD: reversible 5-3 (`1 + 3*10 = 31` bytes -> Lqcd = 33)
		append(&cs, 0xFF, 0x5C); _append_u16be(&cs, 33)
		append(&cs, 0x40)
		for _ in 0 ..< 30 { append(&cs, 0x40) }
		append(&cs, 0xFF, 0x90); _append_u16be(&cs, 10); _append_u16be(&cs, 0)
		_append_u32be(&cs, u32(14 + len(sod_payload))); append(&cs, 0, 1, 0xFF, 0x93)
		append(&cs, ..sod_payload)
		append(&cs, 0xFF, 0xD9)
		return cs
	}

	empty_sod := [?]u8{0x00}
	cs_bq_ok := build_bloques_cs(empty_sod[:])
	defer delete(cs_bq_ok)
	rb_ok, eb_ok := codec.decode_jpx(cs_bq_ok[:], 65536, codec.JPX_Params{discard_levels = 8})
	defer codec.jpx_result_destroy(&rb_ok)
	testing.expect_value(t, eb_ok, codec.Error.None)
	testing.expect_value(t, rb_ok.width, 64)
	testing.expect_value(t, rb_ok.height, 64)

	// 1b. jpx_bloques (non-zero packet claiming 12.5M codeblocks in res 10 with only 64 bytes remaining):
	// Must reject cleanly with `.Truncated_Input` BEFORE allocating precinct codeblock tables or tag trees!
	nz_sod: [74]u8 // 10 zero packets for res 0..9 + non-zero 0x80 packet at res 10 (`4096x4096` -> `12.5M` cbs!)
	nz_sod[10] = 0x80
	cs_bq_bad := build_bloques_cs(nz_sod[:])
	defer delete(cs_bq_bad)
	rb_bad, eb_bad := codec.decode_jpx(cs_bq_bad[:], 65536, codec.JPX_Params{discard_levels = 8})
	defer codec.jpx_result_destroy(&rb_bad)
	testing.expect_value(t, eb_bad, codec.Error.Truncated_Input)

	// 2. jpx_teselas: 65025 tiles (`255x255` 1x1 tiles) x 96 components (`~6.24 MB` output)
	// with 1024 explicit SOT+SOD tile-parts sharing main_tc without cloning 96-comp Tile_Coding per tile.
	ncomp := 96
	tw := 255
	th := 255
	tes: [dynamic]u8
	defer delete(tes)
	append(&tes, 0xFF, 0x4F, 0xFF, 0x51)
	_append_u16be(&tes, u16(38 + ncomp * 3)); _append_u16be(&tes, 0)
	_append_u32be(&tes, u32(tw)); _append_u32be(&tes, u32(th))
	_append_u32be(&tes, 0); _append_u32be(&tes, 0)
	_append_u32be(&tes, 1); _append_u32be(&tes, 1)
	_append_u32be(&tes, 0); _append_u32be(&tes, 0)
	_append_u16be(&tes, u16(ncomp))
	for _ in 0 ..< ncomp { append(&tes, 7, 1, 1) }
	// COD: 1 decomp level, xcb=ycb=4, reversible 5-3
	append(&tes, 0xFF, 0x52); _append_u16be(&tes, 12)
	append(&tes, 0, 0, 0, 1, 0, 1, 2, 2, 0, 1)
	// QCD
	append(&tes, 0xFF, 0x5C); _append_u16be(&tes, 6)
	append(&tes, 0x40, 0x40, 0x48, 0x48)
	// Emit 1024 SOT+SOD (`0x00`) tile-parts out of 65025 tiles
	for i in 0 ..< 1024 {
		append(&tes, 0xFF, 0x90); _append_u16be(&tes, 10); _append_u16be(&tes, u16(i))
		_append_u32be(&tes, 15); append(&tes, 0, 1, 0xFF, 0x93, 0x00)
	}
	append(&tes, 0xFF, 0xD9)

	rtes, etes := codec.decode_jpx(tes[:], 8 * 1024 * 1024)
	defer codec.jpx_result_destroy(&rtes)
	testing.expect_value(t, etes, codec.Error.None)
	testing.expect_value(t, rtes.width, tw)
	testing.expect_value(t, rtes.height, th)
	testing.expect_value(t, rtes.channels, ncomp)
	testing.expect_value(t, rtes.pixels[0], u8(128))
}

@(test)
test_jpx_icc_filter_no_leak_and_hostile_pclr :: proc(t: ^testing.T) {
	// 1. decode_filter(.JPXDecode, ...) on a JP2 with embedded colr ICC profile must free icc_profile.
	pix := [?]u16{40, 80, 120, 160}
	cs := _encode_j2k_test_image(pix[:], 2, 2, 1, 8, 2, 2, 1, true, false)
	defer delete(cs)

	jp2_icc: [dynamic]u8
	defer delete(jp2_icc)
	_wrap_jp2_box(&jp2_icc, "jP  ", {0x0D, 0x0A, 0x87, 0x0A})
	_wrap_jp2_box(&jp2_icc, "ftyp", {'j','p','2',' ', 0,0,0,0, 'j','p','2',' '})
	jp2h: [dynamic]u8
	defer delete(jp2h)
	ihdr := [14]u8{0,0,0,2, 0,0,0,2, 0,1, 7, 7, 0, 0}
	_wrap_jp2_box(&jp2h, "ihdr", ihdr[:])
	_wrap_jp2_box(&jp2h, "colr", {2,0,0, 'I','C','C','P','D','A','T','A'})
	_wrap_jp2_box(&jp2_icc, "jp2h", jp2h[:])
	_wrap_jp2_box(&jp2_icc, "jp2c", cs)

	raw_out, ferr := codec.decode_filter(.JPXDecode, jp2_icc[:], 64)
	defer delete(raw_out)
	testing.expect_value(t, ferr, codec.Error.None)
	testing.expect_value(t, len(raw_out), 4)

	// 2. Hostile pclr declaring 32-bit palette output precision (>16-bit) must reject cleanly with .JPX_Unsupported.
	jp2_p32: [dynamic]u8
	defer delete(jp2_p32)
	_wrap_jp2_box(&jp2_p32, "jP  ", {0x0D, 0x0A, 0x87, 0x0A})
	_wrap_jp2_box(&jp2_p32, "ftyp", {'j','p','2',' ', 0,0,0,0, 'j','p','2',' '})
	jp2h32: [dynamic]u8
	defer delete(jp2h32)
	_wrap_jp2_box(&jp2h32, "ihdr", ihdr[:])
	_wrap_jp2_box(&jp2h32, "colr", {1,0,0, 0,0,0,16})
	pclr32 := [?]u8{0, 1, 1, 31, 0x12, 0x34, 0x56, 0x78} // 31+1 = 32 bits!
	_wrap_jp2_box(&jp2h32, "pclr", pclr32[:])
	_wrap_jp2_box(&jp2_p32, "jp2h", jp2h32[:])
	_wrap_jp2_box(&jp2_p32, "jp2c", cs)

	res32, err32 := codec.decode_jpx(jp2_p32[:], 64)
	defer codec.jpx_result_destroy(&res32)
	testing.expect_value(t, err32, codec.Error.JPX_Unsupported)
}
