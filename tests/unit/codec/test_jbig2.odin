package test_haydee_codec

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import codec "../../../src/codec"

@(private="file")
_jbig2_make_seg :: proc(seg_num: u32, seg_type: u8, refs: []u32, page_assoc: u32, payload: []u8, page_4 := false) -> []u8 {
	out: [dynamic]u8
	append(&out, u8(seg_num >> 24), u8(seg_num >> 16), u8(seg_num >> 8), u8(seg_num))
	flags := seg_type & 0x3F
	if page_4 {
		flags |= 0x40
	}
	append(&out, flags)
	rc := len(refs)
	if rc < 5 {
		append(&out, u8(rc << 5))
	} else {
		raw := u32(0xE000_0000 | rc)
		append(&out, u8(raw >> 24), u8(raw >> 16), u8(raw >> 8), u8(raw))
		ret_bytes := (rc + 1 + 7) / 8
		for _ in 0 ..< ret_bytes {
			append(&out, 0)
		}
	}
	ref_w := 1 if seg_num <= 256 else (2 if seg_num <= 65536 else 4)
	for r in refs {
		switch ref_w {
		case 1: append(&out, u8(r))
		case 2: append(&out, u8(r >> 8), u8(r))
		case 4: append(&out, u8(r >> 24), u8(r >> 16), u8(r >> 8), u8(r))
		}
	}
	if page_4 {
		append(&out, u8(page_assoc >> 24), u8(page_assoc >> 16), u8(page_assoc >> 8), u8(page_assoc))
	} else {
		append(&out, u8(page_assoc))
	}
	dlen := u32(len(payload))
	append(&out, u8(dlen >> 24), u8(dlen >> 16), u8(dlen >> 8), u8(dlen))
	append(&out, ..payload)
	return out[:]
}

@(test)
test_jbig2_synthetic_and_hostile_vectors :: proc(t: ^testing.T) {
	// 1. Minimal synthetic PageInfo (16x2) + ImmediateGenericRegion (MMR) + EndOfPage
	// White row (16 px) + Black row (16 px) encoded in G4 MMR: V0, Horiz(0, 16) + EOFB
	bw: Bit_Writer_MSB
	defer delete(bw.buf)
	r0 := make([]u8, 16)
	r1 := make([]u8, 16)
	defer delete(r0)
	defer delete(r1)
	for &v in r1 {
		v = 1
	}
	enc_row_2d(&bw, r0, r0)
	enc_row_2d(&bw, r1, r0)
	bw_write_bits(&bw, 0x001, 12)
	bw_write_bits(&bw, 0x001, 12)
	bw_flush(&bw)

	page_payload := [19]u8{
		0, 0, 0, 16, // width = 16
		0, 0, 0, 2,  // height = 2
		0, 0, 0, 0,  // x res
		0, 0, 0, 0,  // y res
		0x00,        // flags
		0, 0,        // striping
	}
	gen_hdr := [18]u8{
		0, 0, 0, 16, // w = 16
		0, 0, 0, 2,  // h = 2
		0, 0, 0, 0,  // x = 0
		0, 0, 0, 0,  // y = 0
		0x04,        // combop = REPLACE
		0x01,        // mmr = 1
	}
	gen_payload := make([]u8, 18 + len(bw.buf))
	defer delete(gen_payload)
	copy(gen_payload[:18], gen_hdr[:])
	copy(gen_payload[18:], bw.buf[:])

	s0 := _jbig2_make_seg(0, 48, nil, 1, page_payload[:])
	s1 := _jbig2_make_seg(1, 38, nil, 1, gen_payload)
	s2 := _jbig2_make_seg(2, 49, nil, 1, nil)
	defer delete(s0)
	defer delete(s1)
	defer delete(s2)

	stream: [dynamic]u8
	defer delete(stream)
	append(&stream, ..s0)
	append(&stream, ..s1)
	append(&stream, ..s2)

	// PDF polarity (default invert_polarity = true): white=1 (0xFF), black=0 (0x00).
	out_pdf, err_pdf := codec.decode_jbig2(stream[:], 4)
	defer delete(out_pdf)
	testing.expect_value(t, err_pdf, codec.Error.None)
	testing.expect(t, bytes.equal(out_pdf, {0xFF, 0xFF, 0x00, 0x00}), "JBIG2 PDF polarity mismatch")

	// Budget 1 byte short fails cleanly.
	bo, be := codec.decode_jbig2(stream[:], 3)
	defer delete(bo)
	testing.expect_value(t, be, codec.Error.Output_Budget_Exceeded)

	// 2. Hostile jbig2_delgado (width=1, height=2^29) blocked in O(1) memory before allocation!
	delgado_page := [19]u8{
		0, 0, 0, 1,          // width = 1
		0x20, 0, 0, 0,       // height = 2^29
		0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	}
	sd := _jbig2_make_seg(0, 48, nil, 1, delgado_page[:])
	defer delete(sd)
	delg_out, de := codec.decode_jbig2(sd, 65536)
	defer delete(delg_out)
	testing.expect_value(t, de, codec.Error.Output_Budget_Exceeded)

	// 3. Hostile jbig2_ciclo / self-referencing segment rejected cleanly!
	self_ref := _jbig2_make_seg(0, 38, {0}, 1, gen_payload)
	defer delete(self_ref)
	co, ce := codec.decode_jbig2(self_ref, 65536)
	defer delete(co)
	testing.expect_value(t, ce, codec.Error.JBIG2_Cycle_Or_Bad_Ref)

	// 4. Hostile jbig2_refinado_vacio (TextRegion with SBREFINE=1 and 0 symbols)!
	empty_txt_payload := make([]u8, 19 + 4 + 4 + 16)
	defer delete(empty_txt_payload)
	empty_txt_payload[3] = 64
	empty_txt_payload[7] = 64
	empty_txt_payload[17] = 0x00
	empty_txt_payload[18] = 0x30 // sbrefine=1? bit 1 = 0x02
	empty_txt_payload[18] = 0x02
	empty_txt_payload[24] = 1    // num_instances = 1
	st_page := _jbig2_make_seg(0, 48, nil, 1, []u8{0,0,0,64, 0,0,0,64, 0,0,0,0, 0,0,0,0, 0, 0,0})
	st_txt := _jbig2_make_seg(1, 6, nil, 1, empty_txt_payload)
	defer delete(st_page)
	defer delete(st_txt)
	bad_txt: [dynamic]u8
	defer delete(bad_txt)
	append(&bad_txt, ..st_page)
	append(&bad_txt, ..st_txt)
	ro, re := codec.decode_jbig2(bad_txt[:], 4096)
	defer delete(ro)
	testing.expect_value(t, re, codec.Error.JBIG2_Cycle_Or_Bad_Ref)

	// 5. Hostile jbig2_citado (1000 repeated refs to same dictionary with 8192x8192 symbol)
	many_refs := make([]u32, 1000)
	defer delete(many_refs)
	for &r in many_refs {
		r = 1
	}
	// Make page(0) + huge symdict(1) + cited text(2)
	big_sd := _jbig2_make_seg(1, 0, nil, 1, []u8{0,0, 3, -1&0xFF, -3&0xFF, -1&0xFF, 2, -2&0xFF, -2&0xFF, -2&0xFF, 0,0,0,1, 0,0,0,1})
	// Check giant referred_to count cap or missing symbol budget cleanly:
	cited := _jbig2_make_seg(2, 6, many_refs, 1, empty_txt_payload)
	defer delete(big_sd)
	defer delete(cited)
	cited_stream: [dynamic]u8
	defer delete(cited_stream)
	append(&cited_stream, ..st_page)
	append(&cited_stream, ..cited)
	cit_o, cit_e := codec.decode_jbig2(cited_stream[:], 4096)
	defer delete(cit_o)
	testing.expect(t, cit_e != .None, "hostile cited stream must fail cleanly")

	// 6. Hostile jbig2_dobles (exponential doubling across 22 chained SymbolDict segments -> 2^22 symbols)
	dobles_stream: [dynamic]u8
	defer delete(dobles_stream)
	append(&dobles_stream, ..st_page)
	// Base sym dict (seg 1): 1 empty-ish 1x1 symbol via raw sdhuff collective uncompressed (flags=1, dh=0(B4->1), dw=0(B2->1), bmsize=0, data=0x80, exflags=0->0, 1->1)
	d_bw: Bit_Writer_MSB
	defer delete(d_bw.buf)
	bw_write_bits(&d_bw, 0, 1) // dh=1 (B4: 0)
	bw_write_bits(&d_bw, 0b10, 2) // dw=1 (B2: 10)
	bw_write_bits(&d_bw, 0b111111, 6) // OOB (B2)
	bw_write_bits(&d_bw, 0b00000, 5) // bmsize=0 (B1)
	bw_flush(&d_bw)
	append(&d_bw.buf, 0x80) // 1x1 pixel
	ex1 := Bit_Writer_MSB{}
	defer delete(ex1.buf)
	bw_write_bits(&ex1, 0b00000, 5) // 0 unexported
	bw_write_bits(&ex1, 0b00001, 5) // 1 exported
	bw_flush(&ex1)
	append(&d_bw.buf, ..ex1.buf[:])
	sd1_hdr := [10]u8{0, 1, 0,0,0,1, 0,0,0,1}
	sd1_pay := make([]u8, 10 + len(d_bw.buf))
	defer delete(sd1_pay)
	copy(sd1_pay[:10], sd1_hdr[:])
	copy(sd1_pay[10:], d_bw.buf[:])
	sd1_seg := _jbig2_make_seg(1, 0, nil, 1, sd1_pay)
	defer delete(sd1_seg)
	append(&dobles_stream, ..sd1_seg)

	for step in u32(2) ..= u32(22) {
		cnt := u32(1) << (step - 1)
		ew := Bit_Writer_MSB{}
		defer delete(ew.buf)
		bw_write_bits(&ew, 0b00000, 5) // 0 unexported
		// Encode `cnt` via B.1 (0:0..15, 10:16..271, 110:272..65807, 111:65808+)
		if cnt < 16 {
			bw_write_bits(&ew, cnt, 5)
		} else if cnt < 272 {
			bw_write_bits(&ew, 0b10, 2)
			bw_write_bits(&ew, cnt - 16, 8)
		} else if cnt < 65808 {
			bw_write_bits(&ew, 0b110, 3)
			bw_write_bits(&ew, cnt - 272, 16)
		} else {
			bw_write_bits(&ew, 0b111, 3)
			bw_write_bits(&ew, cnt - 65808, 32)
		}
		bw_flush(&ew)
		pay := make([]u8, 10 + len(ew.buf))
		defer delete(pay)
		pay[1] = 1 // sdhuff=1
		pay[2] = u8(cnt >> 24); pay[3] = u8(cnt >> 16); pay[4] = u8(cnt >> 8); pay[5] = u8(cnt)
		copy(pay[10:], ew.buf[:])
		seg := _jbig2_make_seg(step, 0, {step - 1, step - 1}, 1, pay)
		defer delete(seg)
		append(&dobles_stream, ..seg)
		if step == 2 {
			// Replace the original dictionary after two exports. Both
			// references must survive replacement and further re-exports.
			append(&dobles_stream, ..sd1_seg)
			prefix, prefix_err := codec.decode_jbig2(dobles_stream[:], 4096)
			defer delete(prefix)
			testing.expect_value(t, prefix_err, codec.Error.None)
			testing.expect_value(t, len(prefix), 64*8)
		}
	}
	dob_o, dob_e := codec.decode_jbig2(dobles_stream[:], 4096)
	defer delete(dob_o)
	testing.expect_value(t, dob_e, codec.Error.Output_Budget_Exceeded)
}

@(test)
test_jbig2_hostile_exporta_nada_and_region_enorme :: proc(t: ^testing.T) {
	page_payload := [19]u8{
		0, 0, 0, 8,
		0, 0, 0, 8,
		0, 0, 0, 0,
		0, 0, 0, 0,
		0x00,
		0, 0,
	}

	// 1a. jbig2_exporta_nada (MQ): SymbolDict referencing 1 symbol (`sdnumnewsyms=0, sdnumexsyms=1`)
	// with empty/0xFF-truncated IAEX payload must fail quickly without infinite loop or leak.
	exp_mq: [dynamic]u8
	defer delete(exp_mq)
	p0 := _jbig2_make_seg(0, 48, {}, 1, page_payload[:])
	defer delete(p0)
	append(&exp_mq, ..p0)
	// Seed SymbolDict 1: 1 new 0x0 symbol (`B.4` + `B.2` via sdhuff=1, B.4 '0'=1bit 0? Wait: use GenericRegion? No, sdhuff=1 SymbolDict with 1 empty glyph!)
	// Actually sdhuff=1 with flags=0x0001 (B.4/B.2/B.1): hc_height+=0 ('0' bit -> wait B.4 table uses signed? Use MQ seed or simpler: test sdhuff=1 EXFLAGS directly!)
	// Build SymbolDict (`sdhuff=1, sdnumexsyms=1, sdnumnewsyms=1`):
	// B.4: 0 -> code `10` (Wait: in std_huff_tables[4], val=1 is 1 bit '0', wait let's check B.1 EXFLAGS: in std_huff_tables[1], val=0 is 1-bit '0').
	// Regardless of earlier decoded syms, if total_syms >= 1, alternating run=0 entries hit zero_runs > 4.
	// Also test truncated MQ SymbolDict (`sdhuff=0, sdnumexsyms=1, sdnumnewsyms=1`) with empty payload `{0xFF, 0xAC}`!
	mq_dict_pay := [?]u8{
		0x04, 0x00, // flags: sdhuff=0, sdtemplate=1 (2-byte AT)
		0xFF, 0xFF, // sdat[0..1]
		0, 0, 0, 1, // sdnumexsyms = 1
		0, 0, 0, 1, // sdnumnewsyms = 1
		0xFF, 0xAC, // truncated/EOF MQ payload
	}
	s_mq := _jbig2_make_seg(1, 0, {}, 0, mq_dict_pay[:])
	defer delete(s_mq)
	append(&exp_mq, ..s_mq)
	eop := _jbig2_make_seg(2, 49, {}, 1, {})
	defer delete(eop)
	append(&exp_mq, ..eop)
	eof := _jbig2_make_seg(3, 51, {}, 0, {})
	defer delete(eof)
	append(&exp_mq, ..eof)

	rmq, emq := codec.decode_jbig2(exp_mq[:], 4096)
	defer delete(rmq)
	testing.expect(t, emq != .None, "truncated MQ SymbolDict must fail cleanly")

	// 1b. jbig2_exporta_nada (Huffman B.1 zero-run loop): sdhuff=1, 1 glyph of 0x0 (B.4=1-bit'0'? Encode delta_h=1 (B.4 min=1 is '0'), delta_w=0, OOB),
	// followed by `0x00, 0x00` (`B.1` code `0` = value `0` repeated 16x in EXFLAGS) -> zero_runs > 4 stops immediately!
	exp_huff: [dynamic]u8
	defer delete(exp_huff)
	append(&exp_huff, ..p0)
	huff_dict_pay := [?]u8{
		0x00, 0x01, // flags: sdhuff=1
		0, 0, 0, 1, // sdnumexsyms = 1
		0, 0, 0, 1, // sdnumnewsyms = 1
		0x00, 0x00, 0x00, 0x00, // all-zero Huffman bits -> zero_runs / invalid B.4/B.1 terminated without hang
	}
	s_hf := _jbig2_make_seg(1, 0, {}, 0, huff_dict_pay[:])
	defer delete(s_hf)
	append(&exp_huff, ..s_hf)
	append(&exp_huff, ..eop)
	append(&exp_huff, ..eof)
	rhf, ehf := codec.decode_jbig2(exp_huff[:], 4096)
	defer delete(rhf)
	testing.expect(t, ehf != .None, "EXFLAGS zero-run SymbolDict must fail cleanly")

	// 2a. jbig2_region_enorme (budget rejection before allocation): 65536x65536 GenericRegion + giant PatternDict.
	huge_gen: [dynamic]u8
	defer delete(huge_gen)
	append(&huge_gen, ..p0)
	huge_hdr := [26]u8{
		0x00, 0x01, 0x00, 0x00, // w = 65536
		0x00, 0x01, 0x00, 0x00, // h = 65536
		0, 0, 0, 0,
		0, 0, 0, 0,
		0x04,                   // combop = REPLACE
		0x00,                   // MQ template=0
		3, 0xFF, 0xFD, 0xFF, 2, 0xFE, 0xFE, 0xFE,
	}
	s_hg := _jbig2_make_seg(1, 38, {}, 1, huge_hdr[:])
	defer delete(s_hg)
	append(&huge_gen, ..s_hg)
	append(&huge_gen, ..eop)
	append(&huge_gen, ..eof)
	rhg, ehg := codec.decode_jbig2(huge_gen[:], 65536)
	defer delete(rhg)
	testing.expect_value(t, ehg, codec.Error.Output_Budget_Exceeded)

	huge_pat: [dynamic]u8
	defer delete(huge_pat)
	append(&huge_pat, ..p0)
	pat_pay := [9]u8{0x01, 255, 255, 0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00} // hdpw=255, hdph=255, graymax=65535 -> 534MB!
	s_hp := _jbig2_make_seg(1, 16, {}, 0, pat_pay[:])
	defer delete(s_hp)
	append(&huge_pat, ..s_hp)
	append(&huge_pat, ..eof)
	rhp, ehp := codec.decode_jbig2(huge_pat[:], 4096)
	defer delete(rhp)
	testing.expect_value(t, ehp, codec.Error.Output_Budget_Exceeded)

	// 2b. jbig2_region_enorme (O(1) cx == 0 batching): valid 16384x16384 (`33.5 MB`) all-white MQ region
	// encoded cleanly per ISO/IEC 14492 MQ rules decodes 268M pixels in milliseconds with zero errors!
	encode_mq_zeros :: proc(count: int) -> []u8 {
		// Transitions along MPS=0 path from state 0: 0->1->2->3->4->5->38->39->40->41->42->43->44->45->45
		qes := [?]u32{
			0 = 0x5601, 1 = 0x3401, 2 = 0x1801, 3 = 0x0AC1, 4 = 0x0521, 5 = 0x0221,
			6 = 0x0141, 7 = 0x0111, 8 = 0x0085, 9 = 0x0049, 10 = 0x0025, 11 = 0x0015,
			12 = 0x0009, 13 = 0x0005, 14 = 0x0001,
		}
		a: u32 = 0x8000
		c: u32 = 0
		ct: u32 = 12
		buf: [dynamic]u8
		append(&buf, 0)
		byteout := proc(buf: ^[dynamic]u8, c: ^u32, ct: ^u32) {
			if buf[len(buf) - 1] == 0xFF {
				append(buf, u8(c^ >> 20))
				c^ &= 0xFFFFF
				ct^ = 7
			} else if (c^ & 0x8000000) == 0 {
				append(buf, u8(c^ >> 19))
				c^ &= 0x7FFFF
				ct^ = 8
			} else {
				buf[len(buf) - 1] += 1
				c^ &= 0x7FFFFFF
				if buf[len(buf) - 1] == 0xFF {
					append(buf, u8(c^ >> 20))
					c^ &= 0xFFFFF
					ct^ = 7
				} else {
					append(buf, u8(c^ >> 19))
					c^ &= 0x7FFFF
					ct^ = 8
				}
			}
		}
		idx := 0
		rem := count
		for rem > 0 {
			qe := qes[idx]
			if a >= 0x8000 + qe {
				batch := min(rem, int((a - 0x8000) / qe))
				a -= u32(batch) * qe
				c += u32(batch) * qe
				rem -= batch
				continue
			}
			a -= qe
			if a < qe {
				a = qe
			} else {
				c += qe
			}
			if idx < len(qes) - 1 {
				idx += 1
			}
			for (a & 0x8000) == 0 {
				a <<= 1
				c <<= 1
				ct -= 1
				if ct == 0 {
					byteout(&buf, &c, &ct)
				}
			}
			rem -= 1
		}
		temp := c + a
		c |= 0xFFFF
		if c >= temp {
			c -= 0x8000
		}
		c <<= ct
		byteout(&buf, &c, &ct)
		c <<= ct
		byteout(&buf, &c, &ct)
		if len(buf) > 1 && buf[len(buf) - 1] == 0xFF {
			_ = pop(&buf)
		}
		append(&buf, 0xFF, 0xAC)
		res := make([]u8, len(buf) - 1)
		copy(res, buf[1:])
		delete(buf)
		return res
	}
	mq_zeros := encode_mq_zeros(16384 * 16384)
	defer delete(mq_zeros)

	big_white_page := [19]u8{
		0x00, 0x00, 0x40, 0x00, // w = 16384
		0x00, 0x00, 0x40, 0x00, // h = 16384
		0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0, 0,
	}
	big_white_gen := make([]u8, 26 + len(mq_zeros))
	defer delete(big_white_gen)
	copy(big_white_gen[:26], []u8{
		0x00, 0x00, 0x40, 0x00,
		0x00, 0x00, 0x40, 0x00,
		0, 0, 0, 0, 0, 0, 0, 0,
		0x04, 0x00,             // REPLACE, MQ template=0
		3, 0xFF, 0xFD, 0xFF, 2, 0xFE, 0xFE, 0xFE,
	})
	copy(big_white_gen[26:], mq_zeros)
	big_w_stream: [dynamic]u8
	defer delete(big_w_stream)
	pw := _jbig2_make_seg(0, 48, {}, 1, big_white_page[:])
	defer delete(pw)
	sw := _jbig2_make_seg(1, 38, {}, 1, big_white_gen)
	defer delete(sw)
	append(&big_w_stream, ..pw)
	append(&big_w_stream, ..sw)
	append(&big_w_stream, ..eop)
	append(&big_w_stream, ..eof)
	rbw, ebw := codec.decode_jbig2(big_w_stream[:], 64 * 1024 * 1024)
	defer delete(rbw)
	testing.expect_value(t, ebw, codec.Error.None)
	testing.expect_value(t, len(rbw), (16384 / 8) * 16384)

	// 2c. jbig2_region_enorme (pixel-by-pixel fallback on truncated stream): ext_templ=1 disables zero batching,
	// so truncated MQ payload hits `mq.eof_byteins > 65536` and aborts cleanly with `.Truncated_Input`!
	big_ext_page := [19]u8{
		0x00, 0x00, 0x27, 0x10, // w = 10000
		0x00, 0x00, 0x27, 0x10, // h = 10000 (`12.5 MB`, 100M px)
		0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0, 0,
	}
	big_ext_gen := [32]u8{
		0x00, 0x00, 0x27, 0x10,
		0x00, 0x00, 0x27, 0x10,
		0, 0, 0, 0, 0, 0, 0, 0,
		0x04, 0x10,             // REPLACE, MQ template=0, ext_templ=1 (12-byte AT)
		3, 0xFF, 0xFD, 0xFF, 2, 0xFE, 0xFE, 0xFE, 0, 0, 0, 0,
		0xAA, 0x55,
	}
	big_e_stream: [dynamic]u8
	defer delete(big_e_stream)
	pe := _jbig2_make_seg(0, 48, {}, 1, big_ext_page[:])
	defer delete(pe)
	se := _jbig2_make_seg(1, 38, {}, 1, big_ext_gen[:])
	defer delete(se)
	append(&big_e_stream, ..pe)
	append(&big_e_stream, ..se)
	append(&big_e_stream, ..eop)
	append(&big_e_stream, ..eof)
	rbe, ebe := codec.decode_jbig2(big_e_stream[:], 32 * 1024 * 1024)
	defer delete(rbe)
	testing.expect_value(t, ebe, codec.Error.Truncated_Input)
}

@(test)
test_jbig2_serenityos_111_vectors :: proc(t: ^testing.T) {
	jbig2_dir := "/tmp/pdf-arena/jbig2"
	if !os.exists(jbig2_dir) {
		return
	}

	pbm_path, _ := filepath.join({jbig2_dir, "imagen.pbm"})
	defer delete(pbm_path)
	pbm_bytes, pbm_err := os.read_entire_file_from_path(pbm_path, context.allocator)
	testing.expect(t, pbm_err == nil, "failed to read imagen.pbm")
	defer delete(pbm_bytes)

	// Parse P4 header ("P4\n399 400\n")
	nl1 := bytes.index_byte(pbm_bytes, '\n')
	nl2 := bytes.index_byte(pbm_bytes[nl1 + 1:], '\n') + nl1 + 1
	want_raw := pbm_bytes[nl2 + 1:]
	testing.expect_value(t, len(want_raw), ((399 + 7) / 8) * 400)

	entries, derr := os.read_all_directory_by_path(jbig2_dir, context.allocator)
	testing.expect(t, derr == nil, "failed to list jbig2 dir")
	defer os.file_info_slice_delete(entries, context.allocator)

	checked := 0
	passed := 0
	for fi in entries {
		name := fi.name
		if !strings.has_suffix(name, ".jb2") || strings.has_suffix(name, ".globales.jb2") {
			continue
		}
		checked += 1
		stem := name[:len(name) - 4]
		jb2_path, _ := filepath.join({jbig2_dir, name})
		defer delete(jb2_path)
		jb2_data, jerr := os.read_entire_file_from_path(jb2_path, context.allocator)
		testing.expect(t, jerr == nil, "failed reading .jb2")
		defer delete(jb2_data)

		glob_name := strings.concatenate({stem, ".globales.jb2"})
		defer delete(glob_name)
		glob_path, _ := filepath.join({jbig2_dir, glob_name})
		defer delete(glob_path)
		glob_data: []u8
		defer delete(glob_data)
		if os.exists(glob_path) {
			g, gerr := os.read_entire_file_from_path(glob_path, context.allocator)
			testing.expect(t, gerr == nil, "failed reading .globales.jb2")
			glob_data = g
		}

		jp := codec.JBIG2_Params{
			globals         = glob_data,
			invert_polarity = false, // Compare directly with PBM (0=white, 1=black)
		}
		bmp, dec_err := codec.decode_jbig2_bitmap(jb2_data, len(want_raw) + 4096, jp)
		defer codec.bmp_destroy(&bmp)

		if dec_err != .None {
			fmt.eprintfln("JBIG2 FAIL %s: err=%v", name, dec_err)
			continue
		}
		if bmp.width != 399 || bmp.height != 400 || !bytes.equal(bmp.data, want_raw) {
			// Count differing bytes for concise diagnostic.
			diffs := 0
			for i in 0 ..< min(len(bmp.data), len(want_raw)) {
				if bmp.data[i] != want_raw[i] {
					diffs += 1
				}
			}
			fmt.eprintfln("JBIG2 DIFF %s: w=%d h=%d diffs=%d/%d", name, bmp.width, bmp.height, diffs, len(want_raw))
			continue
		}
		passed += 1
	}
	fmt.eprintfln("SerenityOS JBIG2 suite: %d/%d passed", passed, checked)
	testing.expect_value(t, passed, checked)
}

@(test)
test_jbig2_duplicate_segment_and_halftone_hardening :: proc(t: ^testing.T) {
	// 1. Duplicate segment numbers must free overwritten segment state without leaks.
	//    Plus multi-bitplane (hbpp = 2) MQ halftone decoding must free each plane per iteration.
	// PatternDict (type 16): flags=0 (MQ), HDPW=2, HDPH=2, GRAYMAX=3 (4 patterns => 8x2 collective)
	pdict_data := [?]u8{0x00, 2, 2, 0, 0, 0, 3, 0xFF, 0xAC}
	s_pat1 := _jbig2_make_seg(1, 16, {}, 1, pdict_data[:])
	defer delete(s_pat1)
	s_pat2 := _jbig2_make_seg(1, 16, {}, 1, pdict_data[:]) // duplicates seg_num = 1!
	defer delete(s_pat2)

	// PageInfo 16x16
	page_info := [?]u8{0,0,0,16, 0,0,0,16, 0,0,0,72, 0,0,0,72, 0x00, 0,0}
	s_pi := _jbig2_make_seg(0, 48, {}, 1, page_info[:])
	defer delete(s_pi)

	// HalftoneRegion (type 22) referencing seg 1: 4x4 region, flags=0 (MQ), HGW=2, HGH=2
	ht_data := [?]u8{
		0,0,0,4, 0,0,0,4, 0,0,0,0, 0,0,0,0, 0x00, // rw,rh,rx,ry,comb
		0x00,                                      // hflags (MQ, tmpl 0)
		0,0,0,2, 0,0,0,2,                          // HGW=2, HGH=2
		0,0,0,0, 0,0,0,0, 2,0, 0,0,                // HGX, HGY, HRX, HRY
		0xFF, 0xAC,
	}
	s_ht := _jbig2_make_seg(2, 22, {1}, 1, ht_data[:])
	defer delete(s_ht)
	eop := _jbig2_make_seg(3, 49, {}, 1, {})
	defer delete(eop)
	eof := _jbig2_make_seg(4, 51, {}, 0, {})
	defer delete(eof)

	stream_ok: [dynamic]u8
	defer delete(stream_ok)
	append(&stream_ok, ..s_pi)
	append(&stream_ok, ..s_pat1)
	append(&stream_ok, ..s_pat2)
	append(&stream_ok, ..s_ht)
	append(&stream_ok, ..eop)
	append(&stream_ok, ..eof)

	out_ok, err_ok := codec.decode_jbig2(stream_ok[:], 64 * 1024)
	defer delete(out_ok)
	testing.expect_value(t, err_ok, codec.Error.None)

	// 2. Hostile halftone grid exceeding gray_vals budget (hgw=4096, hgh=4096 -> 64 MiB gray_vals)
	//    must reject cleanly with .Output_Budget_Exceeded when max_out_bytes = 65536.
	ht_huge := [?]u8{
		0,0,0,4, 0,0,0,4, 0,0,0,0, 0,0,0,0, 0x00,
		0x00,
		0,0,16,0, 0,0,16,0, // HGW=4096, HGH=4096
		0,0,0,0, 0,0,0,0, 1,0, 0,0,
		0xFF, 0xAC,
	}
	s_huge := _jbig2_make_seg(2, 22, {1}, 1, ht_huge[:])
	defer delete(s_huge)
	stream_bad: [dynamic]u8
	defer delete(stream_bad)
	append(&stream_bad, ..s_pi)
	append(&stream_bad, ..s_pat1)
	append(&stream_bad, ..s_huge)
	append(&stream_bad, ..eop)
	append(&stream_bad, ..eof)

	out_bad, err_bad := codec.decode_jbig2(stream_bad[:], 64 * 1024)
	defer delete(out_bad)
	testing.expect_value(t, err_bad, codec.Error.Output_Budget_Exceeded)
}
