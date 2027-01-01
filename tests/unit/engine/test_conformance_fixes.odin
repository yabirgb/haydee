package test_engine

import "core:crypto/aes"
import "core:crypto/legacy/md5"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import common "../../../src/common"
import engine "../../../src/engine"
import gfx "../../../src/gfx"
import ir "../../../src/ir"
import pdf "../../../src/pdf"
import raster "../../../src/raster"

_PDF_PWD_PAD :: [32]u8{
	0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41,
	0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
	0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80,
	0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
}

_test_rc4 :: proc(key: []u8, data: []u8, allocator := context.temp_allocator) -> []u8 {
	s: [256]u8
	for i in 0..<256 {
		s[i] = u8(i)
	}
	j := 0
	for i in 0..<256 {
		j = (j + int(s[i]) + int(key[i % len(key)])) & 0xFF
		s[i], s[j] = s[j], s[i]
	}
	out := make([]u8, len(data), allocator)
	i, k := 0, 0
	for idx in 0..<len(data) {
		i = (i + 1) & 0xFF
		k = (k + int(s[i])) & 0xFF
		s[i], s[k] = s[k], s[i]
		t := (int(s[i]) + int(s[k])) & 0xFF
		out[idx] = data[idx] ~ s[t]
	}
	return out
}

_test_md5_concat :: proc(parts: ..[]u8) -> [16]u8 {
	ctx: md5.Context
	md5.init(&ctx)
	for p in parts {
		md5.update(&ctx, p)
	}
	d: [16]u8
	md5.final(&ctx, d[:])
	return d
}

_to_hex_upper :: proc(data: []u8, allocator := context.temp_allocator) -> string {
	hex := "0123456789ABCDEF"
	buf := make([]u8, len(data) * 2, allocator)
	for b, i in data {
		buf[2 * i + 0] = hex[b >> 4]
		buf[2 * i + 1] = hex[b & 0x0F]
	}
	return string(buf)
}

_derive_pdf_file_key :: proc(rev: int, key_len_bytes: int, id_bytes: []u8) -> (o_val: [32]u8, u_val: [32]u8, fkey: []u8) {
	pad := _PDF_PWD_PAD
	o_hash := _test_md5_concat(pad[:])
	if rev >= 3 {
		for _ in 0..<50 {
			o_hash = _test_md5_concat(o_hash[:key_len_bytes])
		}
	}
	o_cur := _test_rc4(o_hash[:key_len_bytes], pad[:])
	if rev >= 3 {
		for iter in 1..<20 {
			var_k: [16]u8
			for idx in 0..<key_len_bytes {
				var_k[idx] = o_hash[idx] ~ u8(iter)
			}
			o_cur = _test_rc4(var_k[:key_len_bytes], o_cur)
		}
	}
	copy(o_val[:], o_cur[:32])

	p_le := [4]u8{0xFC, 0xFF, 0xFF, 0xFF} // P = -4
	k_hash := _test_md5_concat(pad[:], o_val[:], p_le[:], id_bytes)
	if rev >= 3 {
		for _ in 0..<50 {
			k_hash = _test_md5_concat(k_hash[:key_len_bytes])
		}
	}
	fkey = make([]u8, key_len_bytes, context.temp_allocator)
	copy(fkey, k_hash[:key_len_bytes])

	if rev == 2 {
		u_dec := _test_rc4(fkey, pad[:])
		copy(u_val[:], u_dec[:32])
	} else {
		u_hash := _test_md5_concat(pad[:], id_bytes)
		u_dec := _test_rc4(fkey, u_hash[:])
		for iter in 1..<20 {
			var_k: [16]u8
			for idx in 0..<key_len_bytes {
				var_k[idx] = fkey[idx] ~ u8(iter)
			}
			u_dec = _test_rc4(var_k[:key_len_bytes], u_dec)
		}
		copy(u_val[:16], u_dec[:16])
	}
	return o_val, u_val, fkey
}

_derive_obj_key :: proc(fkey: []u8, obj_num: int, is_aes: bool) -> []u8 {
	suffix := [5]u8{u8(obj_num & 0xFF), u8((obj_num >> 8) & 0xFF), u8((obj_num >> 16) & 0xFF), 0, 0}
	salt := [4]u8{'s', 'A', 'l', 'T'}
	h := _test_md5_concat(fkey, suffix[:], salt[:]) if is_aes else _test_md5_concat(fkey, suffix[:])
	klen := min(len(fkey) + 5, 16)
	out := make([]u8, klen, context.temp_allocator)
	copy(out, h[:klen])
	return out
}

_aes_cbc_encrypt_with_iv :: proc(key: []u8, iv_in: [16]u8, plain: []u8, allocator := context.temp_allocator) -> []u8 {
	pad_len := 16 - (len(plain) % 16)
	padded := make([]u8, len(plain) + pad_len, context.temp_allocator)
	copy(padded, plain)
	for i in len(plain)..<len(padded) {
		padded[i] = u8(pad_len)
	}

	iv := iv_in
	out := make([]u8, 16 + len(padded), allocator)
	copy(out[:16], iv[:])

	ecb: aes.Context_ECB
	aes.init_ecb(&ecb, key)
	defer aes.reset_ecb(&ecb)

	prev := iv
	for off := 0; off < len(padded); off += 16 {
		blk: [16]u8
		for j in 0..<16 {
			blk[j] = padded[off + j] ~ prev[j]
		}
		dst := out[16 + off : 16 + off + 16]
		aes.encrypt_ecb(&ecb, dst, blk[:])
		copy(prev[:], dst)
	}
	return out
}

// Writes a minimal baseline 4:4:4 SOF0 solid color JPEG for testing multi-filter DCT downscale paths.
_make_solid_dct_jpeg :: proc(w, h: int, dc_delta_cb_neg_1016 := true, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, 4096, allocator)

	// SOI
	append(&out, 0xFF, 0xD8)
	// DQT (quant=1)
	append(&out, 0xFF, 0xDB, 0x00, 0x43, 0x00)
	for _ in 0..<64 {
		append(&out, 1)
	}
	// SOF0
	append(&out, 0xFF, 0xC0, 0x00, 0x11, 0x08,
		u8((h >> 8) & 0xFF), u8(h & 0xFF),
		u8((w >> 8) & 0xFF), u8(w & 0xFF),
		0x03,
		0x01, 0x11, 0x00,
		0x02, 0x11, 0x00,
		0x03, 0x11, 0x00,
	)
	// DHT DC 0: 1-bit '0'->0 (cat 0), 2-bit '10'->10 (cat 10: +/-512..1023)
	append(&out, 0xFF, 0xC4, 0x00, 0x15, 0x00)
	append(&out, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
	append(&out, 0, 10)
	// DHT AC 0: 1-bit '0'->0x00 (EOB)
	append(&out, 0xFF, 0xC4, 0x00, 0x14, 0x10)
	append(&out, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
	append(&out, 0x00)
	// SOS
	append(&out, 0xFF, 0xDA, 0x00, 0x0C, 0x03, 0x01, 0x00, 0x02, 0x00, 0x03, 0x00, 0x00, 0x3F, 0x00)

	bit_acc := u32(0)
	bit_cnt := 0
	emit_byte :: #force_inline proc(dst: ^[dynamic]u8, v: u8) {
		append(dst, v)
		if v == 0xFF {
			append(dst, 0x00)
		}
	}
	push_bits :: proc(dst: ^[dynamic]u8, acc: ^u32, cnt: ^int, val: u32, n: int) {
		for idx := n - 1; idx >= 0; idx -= 1 {
			acc^ = (acc^ << 1) | ((val >> uint(idx)) & 1)
			cnt^ += 1
			if cnt^ == 8 {
				emit_byte(dst, u8(acc^ & 0xFF))
				acc^ = 0
				cnt^ = 0
			}
		}
	}

	mcu_x := (w + 7) / 8
	mcu_y := (h + 7) / 8
	total_mcus := mcu_x * mcu_y

	// MCU 0: Y=0 (128), Cb=-1016 (or 0), Cr=+1016 -> bright orange-red (R~255, G~80, B~0)
	push_bits(&out, &bit_acc, &bit_cnt, 0, 2) // Y DC cat0 ('0') + AC EOB ('0')
	if dc_delta_cb_neg_1016 {
		// Cb DC cat10 ('10') + ~1016 (10-bit 7) + AC EOB ('0')
		push_bits(&out, &bit_acc, &bit_cnt, 0b10_0000000111_0, 13)
		// Cr DC cat10 ('10') + 1016 (10-bit 1016) + AC EOB ('0')
		push_bits(&out, &bit_acc, &bit_cnt, 0b10_1111111000_0, 13)
	} else {
		push_bits(&out, &bit_acc, &bit_cnt, 0, 4)
	}

	// Remaining MCUs: all 0 diffs and EOBs (6 zero bits per MCU)
	rem := total_mcus - 1
	rem_bits := rem * 6
	for rem_bits > 0 && bit_cnt != 0 {
		step := min(rem_bits, 8 - bit_cnt)
		push_bits(&out, &bit_acc, &bit_cnt, 0, step)
		rem_bits -= step
	}
	zero_bytes := rem_bits / 8
	if zero_bytes > 0 {
		old_len := len(out)
		resize(&out, old_len + zero_bytes)
		rem_bits -= zero_bytes * 8
	}
	if rem_bits > 0 {
		push_bits(&out, &bit_acc, &bit_cnt, 0, rem_bits)
	}
	if bit_cnt > 0 {
		pad := 8 - bit_cnt
		push_bits(&out, &bit_acc, &bit_cnt, (u32(1) << uint(pad)) - 1, pad)
	}
	// EOI
	append(&out, 0xFF, 0xD9)
	return out[:]
}

@(test)
test_default_cmyk_initial_black :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// ISO §8.4.1 / §8.6.4: setting /DeviceCMYK without sc/k must initialize color to [0 0 0 1] (FOGRA39 black).
	// Paint white page first, left third filled with default /DeviceCMYK, middle third stroked with default /DeviceCMYK CS,
	// and right third explicitly filled with 0 0 0 1 k as reference.
	cs := "1 1 1 rg 0 0 100 100 re f " +
		"/DeviceCMYK cs 0 0 33 100 re f " +
		"/DeviceCMYK CS 20 w 50 0 m 50 100 l S " +
		"0 0 0 1 k 67 0 33 100 re f"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	data := build_single_page_pdf(&b, "[0 0 100 100]", "", fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	fill_px := px_rgba(&fb, 10, 32)
	stroke_px := px_rgba(&fb, 32, 32)
	ref_px := px_rgba(&fb, 54, 32)
	testing.expect(t, fill_px[0] <= 45 && fill_px == ref_px, "Default DeviceCMYK fill matches [0 0 0 1]")
	testing.expect(t, stroke_px[0] <= 45 && stroke_px == ref_px, "Default DeviceCMYK stroke matches [0 0 0 1]")
}

@(test)
test_cs_resource_overrides_abbrev_and_default_cs :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// /DefaultRGB -> 3-comp DeviceN alternating into /DeviceRGB that swaps (x, y, z) -> (z, x, 0).
	// /RGB -> /DeviceGray resource: '/RGB cs 0.5 sc' must resolve the resource (gray 128), NOT DeviceRGB.
	// Inline image with [/I /RGB ...] must still honor inline abbreviations.
	def_fn := builder_add_stream(&b, "/FunctionType 4 /Domain [0 1 0 1 0 1] /Range [0 1 0 1 0 1]", transmute([]u8)string("{ 3 1 roll pop 0 }"))
	cs := "1 1 1 rg 0 0 100 100 re f " +
		"/RGB cs 0.5 sc 0 50 50 50 re f " +
		"1 0 0 rg 50 50 50 50 re f " +
		"q 50 0 0 50 0 0 cm BI /W 1 /H 1 /BPC 8 /CS [/I /RGB 0 <0000FF>] ID \x00 EI Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/ColorSpace << /RGB /DeviceGray /DefaultRGB [/DeviceN [/A /B /C] /DeviceRGB %d 0 R] >>", def_fn)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	tl := px_rgba(&fb, 16, 16)
	testing.expect(t, abs(int(tl[0]) - int(tl[1])) <= 2 && abs(int(tl[0]) - 128) <= 8, "/RGB resource overrode inline RGB name")

	tr := px_rgba(&fb, 48, 16)
	// /DefaultRGB mapped rg (1, 0, 0) via { 3 1 roll pop 0 } -> (0, 1, 0) pure green!
	testing.expect(t, tr[0] <= 5 && tr[1] >= 245 && tr[2] <= 5, "/DefaultRGB redirected rg cleanly without infinite recursion")

	bl := px_rgba(&fb, 16, 48)
	// Inline image [/I /RGB 0 <0000FF>] expands /RGB -> /DefaultRGB per ISO 32000-1 §8.6.5.6,
	// mapping (0, 0, 1) via { 3 1 roll pop 0 } -> (1, 0, 0) pure red!
	testing.expect(t, bl[0] >= 245 && bl[1] <= 5 && bl[2] <= 5, "Inline image [/I /RGB ...] retained inline abbreviations and honored /DefaultRGB")
}

@(test)
test_deep_nested_350_forms_and_oc_visibility :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Leaf form draws green quad over [0..50, 0..100]; wrap in 350 nested Form XObjects (> old 64 limit).
	leaf_id := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 100 100]", transmute([]u8)string("0 1 0 rg 0 0 50 100 re f"))
	cur_id := leaf_id
	for _ in 0..<350 {
		body := fmt.tprintf("/F Do")
		res := fmt.tprintf("/XObject << /F %d 0 R >>", cur_id)
		cur_id = builder_add_stream(&b, fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /Resources << %s >>", res), transmute([]u8)body)
	}

	oc_off := builder_add_obj(&b, "<< /Type /OCG /Name (HiddenLayer) >>")
	oc_on := builder_add_obj(&b, "<< /Type /OCG /Name (VisibleLayer) >>")

	// Hidden Form XObject & hidden Image XObject & hidden Annotation vs visible /OC Annotation
	hid_form := builder_add_stream(&b, fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /OC %d 0 R", oc_off), transmute([]u8)string("1 0 0 rg 50 0 50 100 re f"))
	hid_img := builder_add_stream(&b, fmt.tprintf("/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceRGB /OC %d 0 R", oc_off), []u8{255, 0, 0})

	ap_hid := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 20 20]", transmute([]u8)string("1 0 0 rg 0 0 20 20 re f"))
	ap_vis := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 20 20]", transmute([]u8)string("0 0 1 rg 0 0 20 20 re f"))
	annot_hid := builder_add_obj(&b, fmt.tprintf("<< /Type /Annot /Subtype /Widget /Rect [60 10 90 40] /OC %d 0 R /AP << /N %d 0 R >> >>", oc_off, ap_hid))
	annot_vis := builder_add_obj(&b, fmt.tprintf("<< /Type /Annot /Subtype /Widget /Rect [60 60 90 90] /OC %d 0 R /AP << /N %d 0 R >> >>", oc_on, ap_vis))

	cs := "1 1 1 rg 0 0 100 100 re f /Deep Do /HidF Do q 50 0 0 50 50 0 cm /HidI Do Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/XObject << /Deep %d 0 R /HidF %d 0 R /HidI %d 0 R >>", cur_id, hid_form, hid_img)
	extra_page := fmt.tprintf("/Annots [%d 0 R %d 0 R]", annot_hid, annot_vis)
	extra_cat := fmt.tprintf("/OCProperties << /OCGs [%d 0 R %d 0 R] /D << /BaseState /ON /OFF [%d 0 R] >> >>", oc_off, oc_on, oc_off)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id), extra_page, extra_cat)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	left := px_rgba(&fb, 16, 32)
	testing.expectf(t, left[1] >= 250 && left[0] <= 5 && left[2] <= 5, "350-deep nested Form XObject rendered green, got %v", left)

	// Right bottom [60..90, 10..40] (top-down y ~ 48) had hidden Form, hidden Image, hidden Annot -> stays white!
	bot_r := px_rgba(&fb, 48, 48)
	testing.expect(t, bot_r[0] >= 250 && bot_r[1] >= 250 && bot_r[2] >= 250, "Hidden /OC Form, Image, and Annotation suppressed")

	// Right top [60..90, 60..90] (top-down y ~ 16) has visible /OC Annot -> blue!
	top_r := px_rgba(&fb, 48, 16)
	testing.expect(t, top_r[2] >= 250 && top_r[0] <= 5 && top_r[1] <= 5, "Visible /OC Annotation rendered blue")
}

@(test)
test_compound_fill_stroke_knockout_and_type3_tr3 :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Knockout group B operator: blue backdrop (0, 0, 255), fill red (255, 0, 0) @ ca=0.9, stroke green (0, 255, 0) @ CA=0.4!
	// Inside overlap stroke area: green @ 0.4 knocks out red fill and composites directly onto blue backdrop:
	//   G = 255 * 0.4 = 102, B = 255 * 0.6 = 153, R = 0!
	// (Without knockout, red would bleed through giving R = 255 * 0.9 * 0.6 ~ 138!)
	gs_ko := builder_add_obj(&b, "<< /Type /ExtGState /ca 0.9 /CA 0.4 >>")

	// Type 3 glyph 'A' painted red rectangle; drawn with '3 Tr' (Invisible mode, which MUST be ignored for Type 3 per ISO §9.3.6).
	char_a := builder_add_stream(&b, "", transmute([]u8)string("500 0 d0 1 0 0 rg 50 50 700 700 re f"))
	t3_font := builder_add_obj(&b, fmt.tprintf(
		"<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] /FontMatrix [0.001 0 0 0.001 0 0] /FirstChar 65 /LastChar 65 /Widths [500] /CharProcs << /A %d 0 R >> /Encoding << /Type /Encoding /Differences [65 /A] >> >>",
		char_a,
	))

	cs := "0 0 1 rg 0 0 100 100 re f " +
		"q /GS_KO gs 1 0 0 rg 0 1 0 RG 20 w 0 50 100 50 re B Q " +
		"BT /T3 40 Tf 3 Tr 10 10 Td (A) Tj ET"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/ExtGState << /GS_KO %d 0 R >> /Font << /T3 %d 0 R >>", gs_ko, t3_font)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 100
	opts.height_px = 100
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Center of top stroke (x=50, PDF y=100-50=50 -> wait rect is y=[50..100], bottom edge at PDF y=50, dev y=50; completely inside stroke center y=50!)
	ko_px := px_rgba(&fb, 50, 50)
	testing.expect(t, ko_px[0] <= 5, "Knockout stroke knocked out red fill completely")
	testing.expect(t, abs(int(ko_px[1]) - 102) <= 5 && abs(int(ko_px[2]) - 153) <= 5, "Knockout stroke blended cleanly against initial blue backdrop")

	// Type 3 'A' at PDF [10..38, 10..38] -> dev x=24, y=76
	// ISO 32000-1 §9.3.6: Tr=3 (Invisible) IS honored for Type 3 fonts, so blue backdrop remains visible.
	t3_px := px_rgba(&fb, 24, 76)
	testing.expect(t, t3_px[0] <= 5 && t3_px[1] <= 5 && t3_px[2] >= 250, "Type 3 glyph hidden in 3 Tr invisible text mode")
}

@(test)
test_extgstate_font_and_stitching_1500_segments :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. ExtGState /Font [font_ref 40] selects Type3 glyph without Tf operator!
	char_a := builder_add_stream(&b, "", transmute([]u8)string("1000 0 d0 0 0 1 rg 0 0 1000 1000 re f"))
	t3_font := builder_add_obj(&b, fmt.tprintf(
		"<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] /FontMatrix [0.001 0 0 0.001 0 0] /FirstChar 65 /LastChar 65 /Widths [1000] /CharProcs << /A %d 0 R >> /Encoding << /Type /Encoding /Differences [65 /A] >> >>",
		char_a,
	))
	gs_font := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /Font [%d 0 R 40] >>", t3_font))

	// 2. Type 3 Stitching Function with 1,500 segments (> old 256 limit!) used inside Type 2 Axial Shading!
	// Left half x=[0..0.5]: red-ish/green ramp; right half x in last segment -> green!
	seg_fn := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [0 1 0] /C1 [0 1 0] /N 1.0 >>")
	sb_f: strings.Builder
	strings.builder_init(&sb_f)
	defer strings.builder_destroy(&sb_f)
	sb_b: strings.Builder
	strings.builder_init(&sb_b)
	defer strings.builder_destroy(&sb_b)
	sb_e: strings.Builder
	strings.builder_init(&sb_e)
	defer strings.builder_destroy(&sb_e)

	n_segs :: 1500
	for i in 0..<n_segs {
		if i > 0 { strings.write_byte(&sb_f, ' ') }
		fmt.sbprintf(&sb_f, "%d 0 R", seg_fn)
		if i < n_segs - 1 {
			if i > 0 { strings.write_byte(&sb_b, ' ') }
			fmt.sbprintf(&sb_b, "%.6f", f64(i + 1) / f64(n_segs))
		}
		if i > 0 { strings.write_byte(&sb_e, ' ') }
		strings.write_string(&sb_e, "0 1")
	}
	stitch_fn := builder_add_obj(&b, fmt.tprintf(
		"<< /FunctionType 3 /Domain [0 1] /Functions [%s] /Bounds [%s] /Encode [%s] >>",
		strings.to_string(sb_f), strings.to_string(sb_b), strings.to_string(sb_e),
	))
	shading_id := builder_add_obj(&b, fmt.tprintf(
		"<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [50 0 100 0] /Function %d 0 R /Extend [false false] >>",
		stitch_fn,
	))

	cs := "1 1 1 rg 0 0 100 100 re f " +
		"/GS_F gs BT 5 5 Td (A) Tj ET " +
		"q 50 0 50 100 re W n /SH2 sh Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/ExtGState << /GS_F %d 0 R >> /Shading << /SH2 %d 0 R >>", gs_font, shading_id)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Blue square from ExtGState /Font [t3_font 40] at bottom-left PDF [5..45, 5..45] -> dev x=16, y=48
	f_px := px_rgba(&fb, 16, 48)
	testing.expect(t, f_px[2] >= 250 && f_px[0] <= 5 && f_px[1] <= 5, "ExtGState /Font selected Type3 font and size")

	// Green shading from 1500-segment Type 3 Stitching function at right half x=48, y=32
	s_px := px_rgba(&fb, 48, 32)
	testing.expect(t, s_px[1] >= 250 && s_px[0] <= 5 && s_px[2] <= 5, "1500-segment Type 3 Stitching function evaluated cleanly")
}

@(test)
test_pattern_clean_gstate_no_double_alpha_and_nested_base_ctm :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. Alpha isolation (baldosa): outer stream sets 0.5 ca BEFORE /PatA scn; PatA must compile with ca=1.0 -> total alpha 0.5 (~128 red over white -> 255*0.5+255*0.5=255 R, 128 GB)!
	// Wait simpler over BLACK backdrop [0..50, 0..100]: 0.5 alpha red = (128, 0, 0), whereas buggy 0.25 double-alpha = (64, 0, 0)!
	pat_a := builder_add_stream(&b, "/PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 10 10] /XStep 10 /YStep 10", transmute([]u8)string("1 0 0 rg 0 0 10 10 re f"))

	// 2. Nested patterns (mosaico_y_trazo / mosaicos_encadenados):
	// Inner pattern: XStep 20, YStep 20, fills left [0..10, 0..20] green, leaves right [10..20] transparent!
	// Outer pattern: XStep 20, YStep 20, paints Inner pattern across full [0..20, 0..20] tile!
	// Page scales coordinates via Matrix [0.5 0 0 0.5 ...] OR renders on 200x200 FB (page_ctm = 2.0)!
	// If nested base_ctm wrongly inherited page_ctm (scale 2x), inner tile would double-scale to [0..20] covering the right half!
	pat_inner := builder_add_stream(&b, "/PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 20 20] /XStep 20 /YStep 20", transmute([]u8)string("0 1 0 rg 0 0 10 20 re f"))
	pat_outer := builder_add_stream(&b, fmt.tprintf("/PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 20 20] /XStep 20 /YStep 20 /Resources << /Pattern << /PIn %d 0 R >> >>", pat_inner), transmute([]u8)string("/Pattern cs /PIn scn 0 0 20 20 re f"))

	gs_half := builder_add_obj(&b, "<< /Type /ExtGState /ca 0.5 >>")
	cs := "0 0 0 rg 0 0 100 100 re f " +
		"q /GS_H gs /Pattern cs /PatA scn 0 0 50 100 re f Q " +
		"q /Pattern cs /PatOut scn 50 0 50 100 re f Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/ExtGState << /GS_H %d 0 R >> /Pattern << /PatA %d 0 R /PatOut %d 0 R >>", gs_half, pat_a, pat_outer)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	// Render at 200x200 so page_ctm = 2.0 (catches page_ctm double-multiplication cleanly!)
	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 200
	opts.height_px = 200
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Left half [0..50pt -> 0..100px]: single 0.5 alpha red over black -> R ~ 128!
	a_px := px_rgba(&fb, 50, 100)
	testing.expect(t, a_px[0] >= 118 && a_px[0] <= 138 && a_px[1] <= 5, "Pattern stream started with clean alpha=1.0 without outer ca double-multiplication")

	// Nested pattern starts at x=50pt -> 100px; outer tile period is 20pt=40px -> first inner green stripe is [60..70pt -> 120..140px] (PDF x mod 20 in [0..10]), gap is [50..60pt -> 100..120px] (PDF x=55 -> 55 mod 20 = 15 >= 10 -> black gap!)
	// Wait: phase alignment in PDF pattern space is relative to PDF origin x=0:
	// [60..70pt] = 60 mod 20 = 0..10 -> GREEN; [70..80pt] = 70 mod 20 = 10..20 -> BLACK!
	in_green := px_rgba(&fb, 130, 100) // x=65pt -> 65 mod 20 = 5 -> GREEN!
	in_gap   := px_rgba(&fb, 150, 100) // x=75pt -> 75 mod 20 = 15 -> BLACK!
	testing.expect(t, in_green[1] >= 250 && in_green[0] <= 5, "Nested inner pattern painted green stripe at single page CTM scale")
	testing.expect(t, in_gap[0] <= 5 && in_gap[1] <= 5 && in_gap[2] <= 5, "Nested inner pattern gap stayed aligned without double-CTM scaling")
}

@(test)
test_high_res_smask_on_1x1_base_image_and_prefiltered_dct :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. 1x1 solid red image with 64x64 split SMask (left 32 cols = 255 opaque, right 32 cols = 0 transparent).
	smask_raw := make([]u8, 64 * 64, context.temp_allocator)
	for y in 0..<64 {
		for x in 0..<32 {
			smask_raw[y * 64 + x] = 255
		}
	}
	sm_id := builder_add_stream(&b, "/Subtype /Image /Width 64 /Height 64 /BitsPerComponent 8 /ColorSpace /DeviceGray", smask_raw)
	base_im_id := builder_add_stream(&b, fmt.tprintf("/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceRGB /SMask %d 0 R", sm_id), []u8{255, 0, 0})

	// 2. Multi-filter [/FlateDecode /DCTDecode] small 8x8 solid image AND >16 MiB 2400x2400 giant image (2400*2400*3 = 17.28 MB > 16 MB)!
	jpg_small := _make_solid_dct_jpeg(8, 8)
	defer delete(jpg_small)
	fl_jpg_small := zlib_store_compress(jpg_small)
	defer delete(fl_jpg_small)
	dct_sm_id := builder_add_stream(&b, "/Subtype /Image /Width 8 /Height 8 /BitsPerComponent 8 /ColorSpace /DeviceRGB /Filter [/FlateDecode /DCTDecode]", fl_jpg_small)

	jpg_big := _make_solid_dct_jpeg(2400, 2400)
	defer delete(jpg_big)
	fl_jpg_big := zlib_store_compress(jpg_big)
	defer delete(fl_jpg_big)
	dct_big_id := builder_add_stream(&b, "/Subtype /Image /Width 2400 /Height 2400 /BitsPerComponent 8 /ColorSpace /DeviceRGB /Filter [/FlateDecode /DCTDecode]", fl_jpg_big)

	cs := "0 0 1 rg 0 0 100 100 re f " +
		"q 50 0 0 100 0 0 cm /BaseIm Do Q " +
		"q 50 0 0 50 50 50 cm /DctSm Do Q " +
		"q 50 0 0 50 50 0 cm /DctBig Do Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/XObject << /BaseIm %d 0 R /DctSm %d 0 R /DctBig %d 0 R >>", base_im_id, dct_sm_id, dct_big_id)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// [0..25pt -> 0..16px]: SMask left half opaque -> red! [25..50pt -> 16..32px]: SMask right half transparent -> blue backdrop!
	sm_left  := px_rgba(&fb, 8, 32)
	sm_right := px_rgba(&fb, 24, 32)
	testing.expect(t, sm_left[0] >= 250 && sm_left[2] <= 5, "64x64 SMask preserved left opaque stripe on 1x1 base image")
	testing.expect(t, sm_right[2] >= 250 && sm_right[0] <= 5, "64x64 SMask preserved right transparent stripe on 1x1 base image")

	// Pre-filtered DCT images should be bright orange-red (R > 200, G ~ 50..110, B < 25)
	d_sm := px_rgba(&fb, 48, 16)
	d_bg := px_rgba(&fb, 48, 48)
	testing.expect(t, d_sm[0] >= 200 && d_sm[2] <= 25, "[/FlateDecode /DCTDecode] small JPEG decoded")
	testing.expect(t, d_bg[0] >= 200 && d_bg[2] <= 25, "[/FlateDecode /DCTDecode] >16MiB 2400x2400 JPEG downscaled & decoded")
}

@(test)
test_encrypted_single_contents_ref_rc4_and_aes128 :: proc(t: ^testing.T) {
	id_bytes := [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	id_hex := _to_hex_upper(id_bytes[:])
	plain_cs := "0 1 0 rg 0 0 100 100 re f"

	// Helper to build encrypted single-/Contents-ref PDF with custom trailer /Encrypt + /ID
	build_encrypted := proc(id_hex: string, enc_dict_body: string, enc_stream: []u8) -> []u8 {
		objs := [6]string{
			fmt.tprintf("<< /Type /Catalog /Pages 2 0 R >>"),
			fmt.tprintf("<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
			fmt.tprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>"),
			"",
			enc_dict_body,
			"",
		}
		buf := make([dynamic]u8, 0, 1024)
		append(&buf, ..transmute([]u8)string("%PDF-1.7\n%\xE2\xE3\xCF\xD3\n"))
		offs: [5]int
		for idx in 0..<5 {
			offs[idx] = len(buf)
			append(&buf, ..transmute([]u8)fmt.tprintf("%d 0 obj\n", idx + 1))
			if idx == 3 {
				append(&buf, ..transmute([]u8)fmt.tprintf("<< /Length %d >>\nstream\n", len(enc_stream)))
				append(&buf, ..enc_stream)
				append(&buf, ..transmute([]u8)string("\nendstream"))
			} else {
				append(&buf, ..transmute([]u8)objs[idx])
			}
			append(&buf, ..transmute([]u8)string("\nendobj\n"))
		}
		xref_off := len(buf)
		append(&buf, ..transmute([]u8)string("xref\n0 6\n0000000000 65535 f \n"))
		for o in offs {
			append(&buf, ..transmute([]u8)fmt.tprintf("%010d 00000 n \n", o))
		}
		append(&buf, ..transmute([]u8)fmt.tprintf("trailer\n<< /Size 6 /Root 1 0 R /Encrypt 5 0 R /ID [<%s> <%s>] >>\nstartxref\n%d\n%%%%EOF\n", id_hex, id_hex, xref_off))
		return buf[:]
	}

	// 1. RC4-40 (V=1, R=2) with single /Contents 4 0 R
	{
		o_val, u_val, fkey := _derive_pdf_file_key(2, 5, id_bytes[:])
		okey := _derive_obj_key(fkey, 4, false)
		enc_cs := _test_rc4(okey, transmute([]u8)plain_cs)
		enc_dict := fmt.tprintf("<< /Filter /Standard /V 1 /R 2 /Length 40 /P -4 /O <%s> /U <%s> >>", _to_hex_upper(o_val[:]), _to_hex_upper(u_val[:]))
		pdf_data := build_encrypted(id_hex, enc_dict, enc_cs)
		defer delete(pdf_data)

		doc, derr := pdf.open_bytes(pdf_data)
		testing.expect_value(t, derr, pdf.Error.None)
		defer pdf.close(&doc)

		fb: raster.Framebuffer
		opts := engine.DEFAULT_RENDER_OPTIONS
		opts.width_px = 32
		opts.height_px = 32
		_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
		testing.expect_value(t, rerr, engine.Engine_Error.None)
		defer raster.framebuffer_destroy(&fb)

		px := px_rgba(&fb, 16, 16)
		testing.expect(t, px[1] >= 250 && px[0] <= 5 && px[2] <= 5, "Encrypted RC4 single /Contents Obj_Ref decrypted and painted green")
	}

	// 2. AES-128 (V=4, R=4, /AESV2) with single /Contents 4 0 R
	{
		o_val, u_val, fkey := _derive_pdf_file_key(4, 16, id_bytes[:])
		okey := _derive_obj_key(fkey, 4, true)
		iv := [16]u8{0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F}
		enc_cs := _aes_cbc_encrypt_with_iv(okey, iv, transmute([]u8)plain_cs)
		enc_dict := fmt.tprintf("<< /Filter /Standard /V 4 /R 4 /Length 128 /P -4 /O <%s> /U <%s> /CF << /StdCF << /CFM /AESV2 /AuthEvent /DocOpen /Length 16 >> >> /StmF /StdCF /StrF /StdCF >>", _to_hex_upper(o_val[:]), _to_hex_upper(u_val[:]))
		pdf_data := build_encrypted(id_hex, enc_dict, enc_cs)
		defer delete(pdf_data)

		doc, derr := pdf.open_bytes(pdf_data)
		testing.expect_value(t, derr, pdf.Error.None)
		defer pdf.close(&doc)

		fb: raster.Framebuffer
		opts := engine.DEFAULT_RENDER_OPTIONS
		opts.width_px = 32
		opts.height_px = 32
		_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
		testing.expect_value(t, rerr, engine.Engine_Error.None)
		defer raster.framebuffer_destroy(&fb)

		px := px_rgba(&fb, 16, 16)
		testing.expect(t, px[1] >= 250 && px[0] <= 5 && px[2] <= 5, "Encrypted AES-128 single /Contents Obj_Ref decrypted and painted green")
	}
}

_append_u32_be :: proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8((v >> 24) & 0xFF), u8((v >> 16) & 0xFF), u8((v >> 8) & 0xFF), u8(v & 0xFF))
}

_append_u16_be :: proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8((v >> 8) & 0xFF), u8(v & 0xFF))
}

_build_minimal_icc_profile :: proc(extra_pad_bytes := 256 * 1024, allocator := context.temp_allocator) -> []u8 {
	Tag :: struct {
		sig:  string,
		data: []u8,
	}
	make_xyz_tag := proc(x, y, z: f64, alloc := context.temp_allocator) -> []u8 {
		b := make([dynamic]u8, 0, 20, alloc)
		append(&b, 'X', 'Y', 'Z', ' ', 0, 0, 0, 0)
		_append_u32_be(&b, u32(i32(x * 65536.0 + 0.5)))
		_append_u32_be(&b, u32(i32(y * 65536.0 + 0.5)))
		_append_u32_be(&b, u32(i32(z * 65536.0 + 0.5)))
		return b[:]
	}
	make_curv_tag := proc(gamma_u88: u16, alloc := context.temp_allocator) -> []u8 {
		b := make([dynamic]u8, 0, 16, alloc)
		append(&b, 'c', 'u', 'r', 'v', 0, 0, 0, 0)
		_append_u32_be(&b, 1)
		_append_u16_be(&b, gamma_u88)
		append(&b, 0, 0)
		return b[:]
	}

	pad_data := make([]u8, 8 + extra_pad_bytes, allocator)
	copy(pad_data[:4], "text")
	tags := []Tag{
		{"rXYZ", make_xyz_tag(0.4361, 0.2225, 0.0139, allocator)},
		{"gXYZ", make_xyz_tag(0.3851, 0.7169, 0.0971, allocator)},
		{"bXYZ", make_xyz_tag(0.1431, 0.0606, 0.7141, allocator)},
		{"wtpt", make_xyz_tag(0.9642, 1.0000, 0.8249, allocator)},
		{"rTRC", make_curv_tag(563, allocator)},
		{"gTRC", make_curv_tag(563, allocator)},
		{"bTRC", make_curv_tag(563, allocator)},
		{"zzzz", pad_data},
	}

	data_off := u32(132 + 12 * len(tags))
	total_size := data_off
	for tg in tags {
		total_size += u32(len(tg.data))
	}

	out := make([dynamic]u8, 0, int(total_size), allocator)
	_append_u32_be(&out, total_size)
	append(&out, 0, 0, 0, 0) // CMM
	append(&out, 0x02, 0x10, 0, 0) // version 2.1
	append(&out, ..transmute([]u8)string("mntrRGB XYZ "))
	for _ in 0..<12 { append(&out, 0) }
	append(&out, ..transmute([]u8)string("acsp"))
	for _ in 0..<28 { append(&out, 0) }
	// D50 illuminant
	_append_u32_be(&out, 0x0000F6D6)
	_append_u32_be(&out, 0x00010000)
	_append_u32_be(&out, 0x0000D32D)
	for len(out) < 128 { append(&out, 0) }

	_append_u32_be(&out, u32(len(tags)))
	cur_off := data_off
	for tg in tags {
		append(&out, ..transmute([]u8)tg.sig)
		_append_u32_be(&out, cur_off)
		_append_u32_be(&out, u32(len(tg.data)))
		cur_off += u32(len(tg.data))
	}
	for tg in tags {
		append(&out, ..tg.data)
	}
	return out[:]
}

@(test)
test_hostile_ve_cycle_and_ocmd_dag_memo :: proc(t: ^testing.T) {
	// 1. Self-referential /VE cycle (`capas_ciclo`: 7 0 R = [/And 7 0 R * 8])
	{
		b: Test_Pdf_Builder
		builder_init(&b)
		defer builder_destroy(&b)

		ocg := builder_add_obj(&b, "<< /Type /OCG /Name (L) >>")
		ve_cyc := builder_reserve_obj(&b)
		ocmd := builder_add_obj(&b, fmt.tprintf("<< /Type /OCMD /OCGs [%d 0 R] /VE %d 0 R >>", ocg, ve_cyc))
		builder_set_obj(&b, ve_cyc, fmt.tprintf("[/And %d 0 R %d 0 R %d 0 R %d 0 R %d 0 R %d 0 R %d 0 R %d 0 R]",
			ve_cyc, ve_cyc, ve_cyc, ve_cyc, ve_cyc, ve_cyc, ve_cyc, ve_cyc))
		cs_id := builder_add_stream(&b, "", transmute([]u8)string("/OC /X BDC 0 1 0 rg 0 0 100 100 re f EMC"))

		data := build_single_page_pdf(
			&b, "[0 0 100 100]", fmt.tprintf("/Properties << /X %d 0 R >>", ocmd), fmt.tprintf("%d 0 R", cs_id),
			extra_catalog_entries = fmt.tprintf("/OCProperties << /OCGs [%d 0 R] /D << /BaseState /ON >> >>", ocg),
		)
		defer delete(data)

		doc, derr := pdf.open_bytes(data)
		testing.expect_value(t, derr, pdf.Error.None)
		defer pdf.close(&doc)

		fb: raster.Framebuffer
		opts := engine.DEFAULT_RENDER_OPTIONS
		opts.width_px = 32
		opts.height_px = 32
		_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
		testing.expect_value(t, rerr, engine.Engine_Error.None)
		defer raster.framebuffer_destroy(&fb)
	}

	// 2. 40-level binary /VE DAG (`ocmd_ramas`: 2^40 paths) must evaluate in O(nodes)
	{
		b: Test_Pdf_Builder
		builder_init(&b)
		defer builder_destroy(&b)

		ocg := builder_add_obj(&b, "<< /Type /OCG /Name (A) >>")
		leaf := builder_add_obj(&b, fmt.tprintf("[/And %d 0 R]", ocg))
		cur := leaf
		for _ in 0..<40 {
			cur = builder_add_obj(&b, fmt.tprintf("[/And %d 0 R %d 0 R]", cur, cur))
		}
		ocmd := builder_add_obj(&b, fmt.tprintf("<< /Type /OCMD /VE %d 0 R >>", cur))
		cs_id := builder_add_stream(&b, "", transmute([]u8)string("/OC /C BDC 1 0 0 rg 0 0 100 100 re f EMC"))

		data := build_single_page_pdf(
			&b, "[0 0 100 100]", fmt.tprintf("/Properties << /C %d 0 R >>", ocmd), fmt.tprintf("%d 0 R", cs_id),
			extra_catalog_entries = fmt.tprintf("/OCProperties << /OCGs [%d 0 R] /D << /BaseState /ON >> >>", ocg),
		)
		defer delete(data)

		doc, derr := pdf.open_bytes(data)
		testing.expect_value(t, derr, pdf.Error.None)
		defer pdf.close(&doc)

		fb: raster.Framebuffer
		opts := engine.DEFAULT_RENDER_OPTIONS
		opts.width_px = 32
		opts.height_px = 32
		start := time.now()
		_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
		testing.expect_value(t, rerr, engine.Engine_Error.None)
		defer raster.framebuffer_destroy(&fb)
		testing.expect(t, time.duration_milliseconds(time.diff(start, time.now())) < 1000.0, "40-level VE DAG memoized")
		px := px_rgba(&fb, 16, 16)
		testing.expect(t, px[0] >= 250 && px[1] <= 5, "40-level VE DAG visible layer painted red")
	}
}

@(test)
test_hostile_icc_repeated_and_differences_enorme :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. 256 KB ICCBased profile selected 5,000 times (`icc_repetido`) -> cached by stream Obj_Ref
	icc_bytes := _build_minimal_icc_profile(256 * 1024)
	icc_stm := builder_add_stream(&b, "/N 3 /Alternate /DeviceRGB", icc_bytes)

	// 2. Hostile >1M token /Differences font `/F` interleaved 1,000x with valid `/G` Courier (`differences_enorme`)
	sb_f: strings.Builder
	strings.builder_init(&sb_f)
	defer strings.builder_destroy(&sb_f)
	strings.write_string(&sb_f, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /Type /Encoding /Differences [")
	for _ in 0..<520_000 {
		strings.write_string(&sb_f, "65 /A ")
	}
	strings.write_string(&sb_f, "] >> >>")
	bad_font := builder_add_obj(&b, strings.to_string(sb_f))

	sb_cs: strings.Builder
	strings.builder_init(&sb_cs)
	defer strings.builder_destroy(&sb_cs)
	for _ in 0..<5000 {
		strings.write_string(&sb_cs, "/C cs 0 1 0 sc ")
	}
	strings.write_string(&sb_cs, "0 0 100 100 re f BT 10 40 Td ")
	for _ in 0..<1000 {
		strings.write_string(&sb_cs, "/F 24 Tf /G 24 Tf ")
	}
	strings.write_string(&sb_cs, "0 0 1 rg (HI) Tj ET")

	cs_id := builder_add_stream(&b, "", transmute([]u8)strings.to_string(sb_cs))
	res := fmt.tprintf(
		"/ColorSpace << /C [/ICCBased %d 0 R] >> /Font << /F %d 0 R /G << /Type /Font /Subtype /Type1 /BaseFont /Courier >> >>",
		icc_stm, bad_font,
	)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	start := time.now()
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	testing.expect(t, time.duration_milliseconds(time.diff(start, time.now())) < 5000.0, "ICC + negative font cache handled thousands of repeats quickly")
	bg := px_rgba(&fb, 5, 5)
	testing.expect(t, bg[1] >= 240 && bg[0] <= 20, "ICCBased cache preserved green background")
}

@(test)
test_hostile_lazy_smask_and_large_whitespace_form :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. `mascara_cambiada`: outer SMask /A (0.5 gray), 4,000 empty `q /B gs Q` blocks, then full red rect
	g_a := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /CS /DeviceGray >>", transmute([]u8)string("0.5 g 0 0 100 100 re f"))
	g_b := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /CS /DeviceGray >>", transmute([]u8)string("1 g 0 0 100 100 re f"))
	gs_a := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /S /Luminosity /G %d 0 R >> >>", g_a))
	gs_b := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /S /Luminosity /G %d 0 R >> >>", g_b))

	// 2. `form_blancos_flate`: 9 MiB whitespace-prefixed Form (> old 8 MiB MAX_FORM_CACHE_BYTES!) invoked 500 times
	big_ws_size :: 9 * 1024 * 1024
	ws_raw := make([]u8, big_ws_size + 32, context.temp_allocator)
	for i in 0..<big_ws_size {
		ws_raw[i] = ' '
	}
	draw_cmd := "0 1 0 rg 50 0 50 100 re f"
	copy(ws_raw[big_ws_size:], draw_cmd)
	ws_flate := zlib_store_compress(ws_raw[:big_ws_size + len(draw_cmd)])
	defer delete(ws_flate)
	form_ws := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 100 100] /Filter /FlateDecode", ws_flate)

	sb_cs: strings.Builder
	strings.builder_init(&sb_cs)
	defer strings.builder_destroy(&sb_cs)
	strings.write_string(&sb_cs, "0 0 0 rg 0 0 100 100 re f q /A gs ")
	for _ in 0..<4000 {
		strings.write_string(&sb_cs, "q /B gs Q ")
	}
	strings.write_string(&sb_cs, "1 0 0 rg 0 0 50 100 re f Q ")
	for _ in 0..<500 {
		strings.write_string(&sb_cs, "/WS Do ")
	}
	cs_id := builder_add_stream(&b, "", transmute([]u8)strings.to_string(sb_cs))

	res := fmt.tprintf("/ExtGState << /A %d 0 R /B %d 0 R >> /XObject << /WS %d 0 R >>", gs_a, gs_b, form_ws)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	start := time.now()
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	testing.expect(t, time.duration_milliseconds(time.diff(start, time.now())) < 3000.0, "4,000 empty SMask switches + 500x 9MB Flate Form rendered quickly")
	left := px_rgba(&fb, 16, 32)
	right := px_rgba(&fb, 48, 32)
	testing.expect(t, left[0] >= 110 && left[0] <= 145 && left[1] <= 5, "Outer 0.5 SMask stayed intact across 4,000 un-painted /B switches")
	testing.expect(t, right[1] >= 250 && right[0] <= 5, "9MB Flate whitespace Form cached tokens across 500 invocations")
}

@(test)
test_hostile_tj_chunked_subpixel_and_giant_clip_decimation :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. Long >4096-item TJ array at normal 12pt size AND 20,000-item TJ array at 0.0001pt subpixel size (`tj_diminuto`)
	// 2. 150,000-vertex path (`> 100k` decimation threshold) containing micro-steps + collinear segments before `h W n`
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "1 1 1 rg 0 0 100 100 re f ")

	// Subpixel 20,000-element TJ (> MAX_ARRAY_CHUNK 4096 -> exercises chunking + subpixel elision)
	strings.write_string(&sb, "BT /F1 0.0001 Tf 10 10 Td [")
	for _ in 0..<20_000 {
		strings.write_string(&sb, "(abcd) ")
	}
	strings.write_string(&sb, "] TJ ET ")

	// 150,000-vertex polygon clip covering [0..100, 0..100] with micro-segments & collinear steps on edge
	strings.write_string(&sb, "q 0 0 m ")
	for i in 0..<75_000 {
		// Walk along bottom edge [0..100] in collinear / sub-0.05px steps
		x := f64(i) * (100.0 / 75_000.0)
		fmt.sbprintf(&sb, "%.4f 0 l ", x)
	}
	for i in 0..<75_000 {
		y := f64(i) * (100.0 / 75_000.0)
		fmt.sbprintf(&sb, "100 %.4f l ", y)
	}
	strings.write_string(&sb, "0 100 l h W n 0 1 0 rg 0 0 100 100 re f Q ")

	// Normal visible 5,000-item chunked TJ (> 4096 items): place (III) in chunk 2 AFTER 4096 zeros so both chunks execute!
	strings.write_string(&sb, "BT /F1 18 Tf 5 50 Td 0 0 1 rg [")
	for i in 0..<5000 {
		if i == 4500 {
			strings.write_string(&sb, "(III) ")
		} else {
			strings.write_string(&sb, "0 ")
		}
	}
	strings.write_string(&sb, "] TJ ET ")

	// 3. 300,000 non-collinear zig-zag vertices (> MAX_PATH_VERBS 250k, `recorte_millones` pattern) must stay bounded
	strings.write_string(&sb, "q 0 0 m ")
	for i in 0..<300_000 {
		zx := (i * 37) % 100
		zy := 100 * (i & 1)
		fmt.sbprintf(&sb, "%d %d l ", zx, zy)
	}
	strings.write_string(&sb, "h W n 0 1 0 rg 0 0 5 5 re f Q")

	cs_flate := zlib_store_compress(transmute([]u8)strings.to_string(sb))
	defer delete(cs_flate)
	cs_id := builder_add_stream(&b, "/Filter /FlateDecode", cs_flate)
	res := "/Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >>"
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	green_bg := px_rgba(&fb, 32, 16)
	testing.expect(t, green_bg[1] >= 250 && green_bg[0] <= 5, "150k-vertex decimated polygon clip filled interior green cleanly")

	saw_blue_glyph := false
	for y in 16..<40 {
		for x in 0..<32 {
			p := px_rgba(&fb, x, y)
			if p[2] >= 200 && p[0] <= 50 {
				saw_blue_glyph = true
				break
			}
		}
		if saw_blue_glyph {
			break
		}
	}
	testing.expect(t, saw_blue_glyph, "Chunked >4096-item TJ array rendered glyph in second chunk")
}

@(test)
test_dod_fractal_11_level_5ary_form_convergence :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Leaf Form (level 11): isolated transparency group filling vivid green interior
	cur_id := builder_add_stream(
		&b,
		"/Subtype /Form /BBox [0 0 100 100] /Group << /Type /Group /S /Transparency /I true >>",
		transmute([]u8)string("0 0.8 0 rg 5 5 90 90 re f"),
	)

	// 10 branching levels, each invoking child 5 times (5^11 = 48,828,125 logical Form calls!)
	branch_body ::
		"q 0.42 0 0 0.42 2 2 cm /C Do Q " +
		"q 0.42 0 0 0.42 56 2 cm /C Do Q " +
		"q 0.42 0 0 0.42 2 56 cm /C Do Q " +
		"q 0.42 0 0 0.42 56 56 cm /C Do Q " +
		"q 0.42 0 0 0.42 29 29 cm /C Do Q"

	for _ in 0..<10 {
		res := fmt.tprintf("/XObject << /C %d 0 R >>", cur_id)
		hdr := fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /Group << /Type /Group /S /Transparency /I true >> /Resources << %s >>", res)
		cur_id = builder_add_stream(&b, hdr, transmute([]u8)string(branch_body))
	}

	// Page draws white paper, visible 11-level fractal root, PLUS an off-page subtree culled by BBox x CTM
	cs := "1 1 1 rg 0 0 100 100 re f q /Root Do Q q 1 0 0 1 500 500 cm /Root Do Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	res := fmt.tprintf("/XObject << /Root %d 0 R >>", cur_id)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	t0 := time.now()
	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 512
	opts.height_px = 512
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	elapsed := time.since(t0)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)
	testing.expectf(t, elapsed < 5 * time.Second, "11-level 5-ary fractal (48.8M logical nodes) converged fast, took %v", elapsed)

	// Center pocket & outer corners must contain fractal green ink (not stayed blank white)
	green_hits := 0
	for y in 0..<512 {
		for x in 0..<512 {
			p := px_rgba(&fb, x, y)
			if p[1] > p[0] + 20 && p[1] > p[2] + 20 {
				green_hits += 1
			}
		}
	}
	testing.expectf(t, green_hits > 1000, "Expected extensive fractal green coverage at 512x512, got %d pixels", green_hits)

	// Second pass capturing unified Display_Ledger must also stay dramatically bounded
	ir_arena: common.Page_IR_Arena
	testing.expect_value(t, common.page_ir_arena_init(&ir_arena), nil)
	defer common.page_ir_arena_destroy(&ir_arena)

	ledger: ir.Display_Ledger
	testing.expect_value(t, ir.ledger_init(&ledger, &ir_arena, common.Rect{0, 0, 256, 256}, 64, skip_tile_bucketing = true), ir.IR_Error.None)

	fb2: raster.Framebuffer
	opts2 := engine.DEFAULT_RENDER_OPTIONS
	opts2.width_px = 256
	opts2.height_px = 256
	opts2.ledger = &ledger
	_, rerr2 := engine.render_page_index(&doc, 0, &fb2, opts2)
	testing.expect_value(t, rerr2, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb2)
	testing.expectf(t, ledger.prim_count > 1 && ledger.prim_count < 10_000, "Unified Display_Ledger stayed compact on fractal: %d prims", ledger.prim_count)
}

@(test)
test_dod_giant_flate_parallel_rows_and_raa_grid_hook :: proc(t: ^testing.T) {
	// 1. Giant FlateDecode + PNG Predictor 15 image (> 16 MiB raw, >= 2 MiB compressed -> decode_flate_parallel_rows on Slice)
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	w := 2048
	h := 2900 // 2048 * 2900 * 3 = 17,817,600 B > 16 MiB IMAGE_STREAM_THRESHOLD
	raw_pred := build_predictor_up_constant_rgb(w, h, 12, 200, 88)
	defer delete(raw_pred)
	comp_giant := zlib_store_compress(raw_pred) // >= 17.8 MiB >= DEFAULT_PARALLEL_FLATE_MIN_BYTES (2 MiB)
	defer delete(comp_giant)

	giant_hdr := fmt.tprintf(
		"/Subtype /Image /Width %d /Height %d /BitsPerComponent 8 /ColorSpace /DeviceRGB /Filter /FlateDecode /DecodeParms << /Predictor 15 /Colors 3 /BitsPerComponent 8 /Columns %d >>",
		w, h, w,
	)
	giant_id := builder_add_stream(&b, giant_hdr, comp_giant)
	cs := "100 0 0 100 0 0 cm /Giant Do"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	res := fmt.tprintf("/XObject << /Giant %d 0 R >>", giant_id)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	p := px_rgba(&fb, 32, 32)
	testing.expectf(t, abs(int(p[0]) - 12) <= 2 && abs(int(p[1]) - 200) <= 2 && abs(int(p[2]) - 88) <= 2,
		"Parallel Flate giant row streamer decoded RGB (12, 200, 88), got %v", p)

	// 2. pdf_function_as_raa_grid_fn for Type 4 vs Type 2 PDF Function
	fb2: Test_Pdf_Builder
	builder_init(&fb2)
	defer builder_destroy(&fb2)

	ps4_body := "{ 2 copy add 0.5 mul 3 1 roll }"
	fn4_id := builder_add_stream(&fb2, "/FunctionType 4 /Domain [0 1 0 1] /Range [0 1 0 1 0 1]", transmute([]u8)ps4_body)
	fn2_id := builder_add_obj(&fb2, "<< /FunctionType 2 /Domain [0 1] /Range [0 1] /C0 [0] /C1 [1] /N 1 >>")
	pdf2 := build_single_page_pdf(&fb2, "[0 0 10 10]", "", fmt.tprintf("%d 0 R", fn2_id))
	defer delete(pdf2)

	doc2, derr2 := pdf.open_bytes(pdf2)
	testing.expect_value(t, derr2, pdf.Error.None)
	defer pdf.close(&doc2)

	fn2, e2 := engine.parse_pdf_function(&doc2, pdf.Obj_Ref{num = u32(fn2_id), gen = 0})
	testing.expect_value(t, e2, engine.Function_Error.None)
	defer if fn2 != nil {
		engine.pdf_function_destroy(fn2)
		free(fn2)
	}
	_, _, ok2 := engine.pdf_function_as_raa_grid_fn(fn2)
	testing.expect(t, !ok2, "Type 2 function must return ok=false for Type 4 RAA grid fn")

	fn4, e4 := engine.parse_pdf_function(&doc2, pdf.Obj_Ref{num = u32(fn4_id), gen = 0})
	testing.expect_value(t, e4, engine.Function_Error.None)
	defer if fn4 != nil {
		engine.pdf_function_destroy(fn4)
		free(fn4)
	}

	gfn, gctx, gok := engine.pdf_function_as_raa_grid_fn(fn4)
	testing.expect(t, gok && gfn != nil, "Type 4 2-input function returns valid raster.Grid_Shading_Fn")

	sfn, sctx := engine.pdf_function_as_shading_fn(fn4)
	inv_m := gfx.Matrix_2D{0.125, 0, 0, 0.125, -0.25, -1.25} // Maps px=2..9 -> [0..1), row 10 -> y=0..1
	out_vals := make([]f64, 8 * 8 * 3)
	out_hit := make([]bool, 8 * 8)
	defer delete(out_vals)
	defer delete(out_hit)

	ok_eval := gfn(0, 0, 8, 8, 10, inv_m, {0, 1, 0, 1}, 3, out_vals, out_hit, gctx, context.temp_allocator)
	testing.expect(t, ok_eval, "pdf_function_as_raa_grid_fn grid eval succeeded")

	for row in 0..<8 {
		for px in 0..<8 {
			idx := row * 8 + px
			dom_pt := gfx.matrix_transform_point(inv_m, gfx.Vec2{f64(px) + 0.5, f64(10 + row) + 0.5})
			exp_hit := dom_pt.x >= 0 && dom_pt.x <= 1 && dom_pt.y >= 0 && dom_pt.y <= 1
			testing.expect_value(t, out_hit[idx], exp_hit)
			if exp_hit {
				in_arr := [2]f64{dom_pt.x, dom_pt.y}
				exp_out: [3]f64
				testing.expect(t, sfn(in_arr[:], exp_out[:], sctx))
				for c in 0..<3 {
					testing.expectf(t, abs(out_vals[idx * 3 + c] - exp_out[c]) <= 1e-6, "RAA vs scalar parity mismatch at (%d,%d) ch=%d", px, row, c)
				}
			}
		}
	}
}

@(test)
test_dod_unified_display_ledger_pipeline :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Isolated Form Group + SMask Alpha + Tiling Pattern + Type 2 Shading + Clip + Save/Restore + Path Fill/Stroke
	sm_g := builder_add_stream(
		&b,
		"/Subtype /Form /BBox [0 0 100 100] /Group << /Type /Group /S /Transparency /I true >>",
		transmute([]u8)string("0 0 0 1 k 0 0 100 100 re f"),
	)
	gs_sm := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /S /Alpha /G %d 0 R >> >>", sm_g))
	gs_none := builder_add_obj(&b, "<< /Type /ExtGState /SMask /None >>")

	pat := builder_add_stream(
		&b,
		"/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 10 10] /XStep 10 /YStep 10",
		transmute([]u8)string("1 0 0 rg 0 0 5 5 re f"),
	)
	fn_lin := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [0 0 1] /C1 [0 1 0] /N 1 >>")
	sh_id := builder_add_obj(&b, fmt.tprintf("<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 100 0] /Function %d 0 R /Extend [true true] >>", fn_lin))
	grp_form := builder_add_stream(
		&b,
		"/Subtype /Form /BBox [0 0 100 100] /Group << /Type /Group /S /Transparency /I true >>",
		transmute([]u8)string("0.2 0.4 0.8 rg 10 10 30 30 re B"),
	)

	cs := "q 5 5 90 90 re W n /Sh0 sh /P1 scn 0 0 50 50 re f /GS1 gs 1 0 0 rg 20 20 40 40 re f /GS0 gs 0 1 0 rg 60 60 20 20 re f /GF Do Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	res := fmt.tprintf(
		"/ExtGState << /GS1 %d 0 R /GS0 %d 0 R >> /Pattern << /P1 %d 0 R >> /Shading << /Sh0 %d 0 R >> /XObject << /GF %d 0 R >>",
		gs_sm, gs_none, pat, sh_id, grp_form,
	)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	ir_arena: common.Page_IR_Arena
	testing.expect_value(t, common.page_ir_arena_init(&ir_arena), nil)
	defer common.page_ir_arena_destroy(&ir_arena)

	ledger: ir.Display_Ledger
	testing.expect_value(t, ir.ledger_init(&ledger, &ir_arena, common.Rect{0, 0, 64, 64}, 32, skip_tile_bucketing = true), ir.IR_Error.None)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	opts.ledger = &ledger
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	seen: [ir.Primitive_Kind]int
	cur := ir.ledger_iter_prims(&ledger)
	for {
		v, ok := ir.ledger_prim_cursor_next(&cur)
		if !ok {
			break
		}
		seen[v.kind] += 1
	}

	testing.expect(t, seen[.Save_State] >= 2, "Unified ledger recorded Save_State")
	testing.expect(t, seen[.Restore_State] >= 2, "Unified ledger recorded Restore_State")
	testing.expect(t, seen[.Clip_Path] >= 2, "Unified ledger recorded Clip_Path")
	testing.expect(t, seen[.Shading] >= 1, "Unified ledger recorded Shading")
	testing.expect(t, seen[.Fill_Pattern] >= 1, "Unified ledger recorded Fill_Pattern")
	testing.expect(t, seen[.Begin_SMask] >= 1 && seen[.End_SMask] >= 1 && seen[.Clear_SMask] >= 1, "Unified ledger recorded Begin/End/Clear SMask")
	testing.expect(t, seen[.Begin_Group] >= 1 && seen[.End_Group] >= 1, "Unified ledger recorded Begin/End Group")
	testing.expect(t, seen[.Path_Fill] >= 3 && seen[.Path_Stroke] >= 1, "Unified ledger recorded Path_Fill and Path_Stroke")
	testing.expect(t, ledger.ctm_count >= 1, "Unified ledger populated CTM table")
	testing.expect(t, ir.ledger_prim_chunk_count(&ledger) >= 1, "Unified ledger chunk accessor non-empty")
}

@(test)
test_cajitas_trazadas_300k_verbs_and_mascara_misma_cmyk_bc :: proc(t: ^testing.T) {
	// 1. 60,000 rectangles = 300,000 path verbs (> old 250k MAX_PATH_VERBS cap) must not truncate final boxes
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "1 1 1 rg 0 0 100 100 re f 0 0.8 0 rg ")
	for i in 0..<59_999 {
		x := f64(i % 40)
		y := f64((i / 40) % 40)
		fmt.sbprintf(&sb, "%.1f %.1f 0.4 0.4 re ", x, y)
	}
	// Final rectangle past 250,000 verbs in right-top quadrant [60..90, 60..90]
	strings.write_string(&sb, "60 60 30 30 re f")

	cs_flate := zlib_store_compress(transmute([]u8)strings.to_string(sb))
	defer delete(cs_flate)
	cs_id := builder_add_stream(&b, "/Filter /FlateDecode", cs_flate)
	data := build_single_page_pdf(&b, "[0 0 100 100]", "", fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Right-top [60..90, 60..90] -> device y ~ 16, x ~ 48 must be green (not truncated!)
	rt := px_rgba(&fb, 48, 16)
	testing.expectf(t, rt[1] >= 180 && rt[0] <= 10, "Final rect past 250k verbs rendered green, got %v", rt)

	// 2. mascara_misma: Form F calls /GS_SM gs (SMask G), and SMask G itself invokes /F Do!
	b2: Test_Pdf_Builder
	builder_init(&b2)
	defer builder_destroy(&b2)

	leaf_form := builder_add_stream(&b2, "/Subtype /Form /BBox [0 0 100 100]", transmute([]u8)string("0 0 100 100 re f"))
	sm_g := builder_add_stream(&b2, fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /Resources << /XObject << /L %d 0 R >> >>", leaf_form), transmute([]u8)string("1 1 1 rg /L Do"))
	gs_sm := builder_add_obj(&b2, fmt.tprintf("<< /Type /ExtGState /SMask << /S /Luminosity /G %d 0 R >> >>", sm_g))
	// Outer form invokes GS_SM AND /L Do (if leaf_form wasn't isolated, SMask calling /L Do would false-cycle!)
	outer_form := builder_add_stream(
		&b2,
		fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /Resources << /ExtGState << /GS1 %d 0 R >> /XObject << /L %d 0 R >> >>", gs_sm, leaf_form),
		transmute([]u8)string("/GS1 gs 0 0 1 rg /L Do"),
	)
	cs2 := "1 0 0 rg 0 0 100 100 re f /Outer Do"
	cs2_id := builder_add_stream(&b2, "", transmute([]u8)cs2)
	data2 := build_single_page_pdf(&b2, "[0 0 100 100]", fmt.tprintf("/XObject << /Outer %d 0 R >>", outer_form), fmt.tprintf("%d 0 R", cs2_id))
	defer delete(data2)

	doc2, derr2 := pdf.open_bytes(data2)
	testing.expect_value(t, derr2, pdf.Error.None)
	defer pdf.close(&doc2)

	fb2: raster.Framebuffer
	_, rerr2 := engine.render_page_index(&doc2, 0, &fb2, opts)
	testing.expect_value(t, rerr2, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb2)

	// SMask G (white=1.0) allowed outer blue /L Do to composite over red backdrop -> blue!
	p2 := px_rgba(&fb2, 32, 32)
	testing.expectf(t, p2[2] >= 250 && p2[0] <= 5, "mascara_misma SMask calling outer Form rendered blue, got %v", p2)

	// 3. mascara_cmyk: 4-component CMYK /BC [0 1 1 0] (pure red in CMYK -> RGB (1,0,0) -> Y=0.30, NOT RGB (0,1,1) -> Y=0.70)
	b3: Test_Pdf_Builder
	builder_init(&b3)
	defer builder_destroy(&b3)

	sm_cmyk_g := builder_add_stream(
		&b3,
		"/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /CS /DeviceCMYK >>",
		transmute([]u8)string("0 1 1 0 k 0 0 50 100 re f"),
	)
	gs_cmyk := builder_add_obj(&b3, fmt.tprintf("<< /Type /ExtGState /SMask << /S /Luminosity /BC [0 1 1 0] /G %d 0 R >> >>", sm_cmyk_g))
	cs3 := "0 0 0 rg 0 0 100 100 re f /GS1 gs 1 1 1 rg 0 0 100 100 re f"
	cs3_id := builder_add_stream(&b3, "", transmute([]u8)cs3)
	data3 := build_single_page_pdf(&b3, "[0 0 100 100]", fmt.tprintf("/ExtGState << /GS1 %d 0 R >>", gs_cmyk), fmt.tprintf("%d 0 R", cs3_id))
	defer delete(data3)

	doc3, derr3 := pdf.open_bytes(data3)
	testing.expect_value(t, derr3, pdf.Error.None)
	defer pdf.close(&doc3)

	fb3: raster.Framebuffer
	_, rerr3 := engine.render_page_index(&doc3, 0, &fb3, opts)
	testing.expect_value(t, rerr3, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb3)

	// Left half (drawn CMYK red -> Y ~ 0.30 -> ~76) and right half (BC [0 1 1 0] -> Y ~ 0.30 -> ~76)
	p3_l := px_rgba(&fb3, 16, 32)
	p3_r := px_rgba(&fb3, 48, 32)
	testing.expectf(t, p3_l[0] >= 65 && p3_l[0] <= 90, "CMYK SMask painted region luminosity ~0.30 (~76), got %v", p3_l)
	testing.expectf(t, p3_r[0] >= 65 && p3_r[0] <= 90, "CMYK BC [0 1 1 0] backdrop luminosity ~0.30 (~76), got %v", p3_r)
}

@(test)
test_polish_mascara_cmyk_no_bc :: proc(t: ^testing.T) {
	// 1. Exact conforme `mascara_cmyk` pattern: /SMask << /S /Luminosity /G 5 0 R >> (NO /BC!),
	//    /Group << /S /Transparency /CS /DeviceCMYK >>, `0 0 0 0 k` (CMYK white = Y 1.0) on left, unpainted (black = Y 0.0) on right.
	b1: Test_Pdf_Builder
	builder_init(&b1)
	defer builder_destroy(&b1)

	sm_g := builder_add_stream(
		&b1,
		"/Subtype /Form /BBox [0 0 200 200] /Group << /S /Transparency /CS /DeviceCMYK >>",
		transmute([]u8)string("0 0 0 0 k 0 0 100 200 re f"),
	)
	gs_m := builder_add_obj(&b1, fmt.tprintf("<< /Type /ExtGState /SMask << /S /Luminosity /G %d 0 R >> >>", sm_g))
	cs1 := "1 0 0 rg 0 0 200 200 re f /M gs 0 0 1 rg 0 0 200 200 re f"
	cs1_id := builder_add_stream(&b1, "", transmute([]u8)cs1)
	data1 := build_single_page_pdf(&b1, "[0 0 200 200]", fmt.tprintf("/ExtGState << /M %d 0 R >>", gs_m), fmt.tprintf("%d 0 R", cs1_id))
	defer delete(data1)

	doc1, derr1 := pdf.open_bytes(data1)
	testing.expect_value(t, derr1, pdf.Error.None)
	defer pdf.close(&doc1)

	fb1: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr1 := engine.render_page_index(&doc1, 0, &fb1, opts)
	testing.expect_value(t, rerr1, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb1)

	left1 := px_rgba(&fb1, 16, 32)
	right1 := px_rgba(&fb1, 48, 32)
	testing.expectf(t, left1[2] >= 250 && left1[0] <= 5, "mascara_cmyk left half (0 0 0 0 k) shows blue foreground, got %v", left1)
	testing.expectf(t, right1[0] >= 250 && right1[2] <= 5, "mascara_cmyk right half (unpainted CMYK black) shows red backdrop, got %v", right1)
}

@(test)
test_polish_hostile_smask_ramas_forms_dag :: proc(t: ^testing.T) {
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64

	// 2. Hostile `smask_ramas`: 14-level 2^14 nested SMask DAG must finish in milliseconds!
	b2: Test_Pdf_Builder
	builder_init(&b2)
	defer builder_destroy(&b2)

	niveles :: 14
	gs_ids: [niveles]int
	for k in 0..<niveles {
		gs_ids[k] = builder_reserve_obj(&b2)
		_ = builder_reserve_obj(&b2) // reserve form slot right after gs_id
	}
	for k in 0..<niveles {
		ult := (k == niveles - 1)
		f_id := gs_ids[k] + 1
		body := "1 g 10 10 80 80 re f" if ult else "1 g /A gs 10 10 80 80 re f /A gs 10 10 80 80 re f"
		hdr := "/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /I true >>" if ult else fmt.tprintf(
			"/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /I true >> /Resources << /ExtGState << /A %d 0 R >> >>",
			gs_ids[k + 1],
		)
		builder_set_obj(&b2, gs_ids[k], fmt.tprintf("<< /Type /ExtGState /SMask << /S /Luminosity /G %d 0 R >> >>", f_id))
		builder_set_stream(&b2, f_id, hdr, transmute([]u8)string(body))
	}
	cs2 := "0 0 1 rg 0 0 100 100 re f /A gs 1 0 0 rg 10 10 80 80 re f"
	cs2_id := builder_add_stream(&b2, "", transmute([]u8)cs2)
	data2 := build_single_page_pdf(&b2, "[0 0 100 100]", fmt.tprintf("/ExtGState << /A %d 0 R >>", gs_ids[0]), fmt.tprintf("%d 0 R", cs2_id))
	defer delete(data2)

	doc2, derr2 := pdf.open_bytes(data2)
	testing.expect_value(t, derr2, pdf.Error.None)
	defer pdf.close(&doc2)

	t2 := time.now()
	fb2: raster.Framebuffer
	_, rerr2 := engine.render_page_index(&doc2, 0, &fb2, opts)
	testing.expect_value(t, rerr2, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb2)
	testing.expectf(t, time.since(t2) < 2 * time.Second, "14-level 2^14 smask_ramas DAG completed fast: %v", time.since(t2))

	// 3. Hostile `forms_curva` / `forms_fusion`: 15-level 10^14 full-page curve Form DAG
	b3: Test_Pdf_Builder
	builder_init(&b3)
	defer builder_destroy(&b3)

	cur_f := builder_add_stream(&b3, "/Subtype /Form /BBox [0 0 100 100]", transmute([]u8)string("1 0 0 rg 0 0 m 0 100 100 100 100 0 c f"))
	for _ in 0..<14 {
		res_f := fmt.tprintf("/XObject << /A0 %d 0 R /A1 %d 0 R /A2 %d 0 R /A3 %d 0 R /A4 %d 0 R /A5 %d 0 R /A6 %d 0 R /A7 %d 0 R /A8 %d 0 R /A9 %d 0 R >>",
			cur_f, cur_f, cur_f, cur_f, cur_f, cur_f, cur_f, cur_f, cur_f, cur_f)
		hdr_f := fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency >> /Resources << %s >>", res_f)
		cur_f = builder_add_stream(&b3, hdr_f, transmute([]u8)string("/A0 Do /A1 Do /A2 Do /A3 Do /A4 Do /A5 Do /A6 Do /A7 Do /A8 Do /A9 Do"))
	}
	cs3_id := builder_add_stream(&b3, "", transmute([]u8)string("/F0 Do"))
	data3 := build_single_page_pdf(&b3, "[0 0 100 100]", fmt.tprintf("/XObject << /F0 %d 0 R >>", cur_f), fmt.tprintf("%d 0 R", cs3_id))
	defer delete(data3)

	doc3, derr3 := pdf.open_bytes(data3)
	testing.expect_value(t, derr3, pdf.Error.None)
	defer pdf.close(&doc3)

	t3 := time.now()
	fb3: raster.Framebuffer
	_, rerr3 := engine.render_page_index(&doc3, 0, &fb3, opts)
	testing.expect_value(t, rerr3, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb3)
	testing.expectf(t, time.since(t3) < 12 * time.Second, "15-level 10^14 forms_curva DAG completed fast: %v", time.since(t3))
}

@(test)
test_polish_babel_substep_pattern_e_recambio_and_premul_form_bilerp :: proc(t: ^testing.T) {
	// 1. Sub-1e-12 XStep/YStep pattern compiles cleanly (`babel` 1e-42 nested pattern support)
	b1: Test_Pdf_Builder
	builder_init(&b1)
	defer builder_destroy(&b1)

	pat_tiny := builder_add_stream(
		&b1,
		"/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 1e-20 1e-20] /XStep 1e-20 /YStep 1e-20",
		transmute([]u8)string("0 0 1 rg 0 0 1e-20 1e-20 re f"),
	)
	cs1 := "1 1 1 rg 0 0 100 100 re f /Pattern cs /P scn 0 0 100 100 re f"
	cs1_id := builder_add_stream(&b1, "", transmute([]u8)cs1)
	data1 := build_single_page_pdf(&b1, "[0 0 100 100]", fmt.tprintf("/Pattern << /P %d 0 R >>", pat_tiny), fmt.tprintf("%d 0 R", cs1_id))
	defer delete(data1)

	doc1, derr1 := pdf.open_bytes(data1)
	testing.expect_value(t, derr1, pdf.Error.None)
	defer pdf.close(&doc1)

	fb1: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 32
	opts.height_px = 32
	_, rerr1 := engine.render_page_index(&doc1, 0, &fb1, opts)
	testing.expect_value(t, rerr1, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb1)

	// 2. `e_recambio` (corrientes p353/p377): /M0 gs, W n clip, 50x `q /M1 gs Q`, then `re f` must honor /M0!
	b2: Test_Pdf_Builder
	builder_init(&b2)
	defer builder_destroy(&b2)

	sm0 := builder_add_stream(&b2, "/Subtype /Form /BBox [0 0 100 100]", transmute([]u8)string("1 g 0 0 50 100 re f"))
	sm1 := builder_add_stream(&b2, "/Subtype /Form /BBox [0 0 100 100]", transmute([]u8)string("1 g 50 0 50 100 re f"))
	gs0 := builder_add_obj(&b2, fmt.tprintf("<< /Type /ExtGState /SMask << /S /Luminosity /G %d 0 R >> >>", sm0))
	gs1 := builder_add_obj(&b2, fmt.tprintf("<< /Type /ExtGState /SMask << /S /Luminosity /G %d 0 R >> >>", sm1))

	sb2: strings.Builder
	strings.builder_init(&sb2)
	defer strings.builder_destroy(&sb2)
	strings.write_string(&sb2, "1 0 0 rg 0 0 100 100 re f q /M0 gs 5 5 90 90 re W n ")
	for _ in 0..<50 {
		strings.write_string(&sb2, "q /M1 gs Q ")
	}
	strings.write_string(&sb2, "0 0 1 rg 0 0 100 100 re f Q")
	cs2_id := builder_add_stream(&b2, "", transmute([]u8)strings.to_string(sb2))
	data2 := build_single_page_pdf(&b2, "[0 0 100 100]", fmt.tprintf("/ExtGState << /M0 %d 0 R /M1 %d 0 R >>", gs0, gs1), fmt.tprintf("%d 0 R", cs2_id))
	defer delete(data2)

	doc2, derr2 := pdf.open_bytes(data2)
	testing.expect_value(t, derr2, pdf.Error.None)
	defer pdf.close(&doc2)

	fb2: raster.Framebuffer
	opts2 := engine.DEFAULT_RENDER_OPTIONS
	opts2.width_px = 64
	opts2.height_px = 64
	_, rerr2 := engine.render_page_index(&doc2, 0, &fb2, opts2)
	testing.expect_value(t, rerr2, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb2)

	// Left half inside SM0 [0..50] -> blue; right half outside SM0 [50..100] -> red!
	l2 := px_rgba(&fb2, 16, 32)
	r2 := px_rgba(&fb2, 48, 32)
	testing.expectf(t, l2[2] >= 250 && l2[0] <= 5, "e_recambio left half masked by /M0 shows blue, got %v", l2)
	testing.expectf(t, r2[0] >= 250 && r2[2] <= 5, "e_recambio right half masked out by /M0 stays red, got %v", r2)

	// 3. Premultiplied-alpha bilinear interpolation on cached Form quadtree (`p372` / `p396`):
	//    2-level repeated isolated Form drawing bright green [0, 255, 0] on left half + transparent right half
	//    over white background must NOT darken green edge toward black!
	b3: Test_Pdf_Builder
	builder_init(&b3)
	defer builder_destroy(&b3)

	leaf_f := builder_add_stream(&b3, "/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /I true >>", transmute([]u8)string("0 1 0 rg 0 0 50 100 re f"))
	mid_f := builder_add_stream(&b3, fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /I true >> /Resources << /XObject << /L %d 0 R >> >>", leaf_f), transmute([]u8)string("/L Do"))
	cs3 := "1 1 1 rg 0 0 100 100 re f q 0.4 0 0 0.4 10 10 cm /M Do Q q 0.4 0 0 0.4 50 10 cm /M Do Q"
	cs3_id := builder_add_stream(&b3, "", transmute([]u8)cs3)
	data3 := build_single_page_pdf(&b3, "[0 0 100 100]", fmt.tprintf("/XObject << /M %d 0 R >>", mid_f), fmt.tprintf("%d 0 R", cs3_id))
	defer delete(data3)

	doc3, derr3 := pdf.open_bytes(data3)
	testing.expect_value(t, derr3, pdf.Error.None)
	defer pdf.close(&doc3)

	fb3: raster.Framebuffer
	_, rerr3 := engine.render_page_index(&doc3, 0, &fb3, opts2)
	testing.expect_value(t, rerr3, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb3)

	// Sample green boundary of second cached instance (x=50..70, scale 0.4 -> x~35, y~45): R and B must be equal (white blend) with NO black darkening (G + R >= 250)!
	mid_px := px_rgba(&fb3, 38, 45)
	testing.expectf(t, int(mid_px[1]) >= 245 && abs(int(mid_px[0]) - int(mid_px[2])) <= 5,
		"Premultiplied bilinear Form cache blends cleanly over white without black fringe, got %v", mid_px)
}

@(test)
test_smask_uses_gs_time_ctm :: proc(t: ^testing.T) {
	// ISO 32000-1 §11.6.5.2: /SMask /G must be evaluated using the CTM active when `gs`
	// was executed, NOT a subsequent `cm` applied before painting.
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// SMask /G is defined in page space: white left half [0..50] x [0..100], black right half.
	sm_form := builder_add_stream(
		&b,
		"/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /CS /DeviceGray /I true >>",
		transmute([]u8)string("1 g 0 0 50 100 re f"),
	)
	gs_id := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /Type /Mask /S /Luminosity /G %d 0 R >> >>", sm_form))

	// Red background, then set /M0 gs at identity CTM, THEN translate by (+50, 0) via `cm`,
	// and paint a blue rectangle covering [-50..50] in local space (= [0..100] in page space).
	// If /G erroneously used post-`cm` CTM, the mask would shift to [50..100] instead of [0..50].
	cs := "1 0 0 rg 0 0 100 100 re f q /M0 gs 1 0 0 1 50 0 cm 0 0 1 rg -50 0 100 100 re f Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	data := build_single_page_pdf(&b, "[0 0 100 100]", fmt.tprintf("/ExtGState << /M0 %d 0 R >>", gs_id), fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Left half [0..50] is inside /M0 -> blue; right half [50..100] is outside /M0 -> red.
	left_px := px_rgba(&fb, 16, 32)
	right_px := px_rgba(&fb, 48, 32)
	testing.expectf(t, left_px[2] >= 250 && left_px[0] <= 5, "Left half inside gs-time SMask must be blue, got %v", left_px)
	testing.expectf(t, right_px[0] >= 250 && right_px[2] <= 5, "Right half outside gs-time SMask must stay red, got %v", right_px)
}

@(test)
test_subpixel_height_tiling_pattern_mosaico_bajo :: proc(t: ^testing.T) {
	// Regression test for mosaico_bajo: a wide, very low tiling pattern (BBox [0 0 50 0.2],
	// XStep 50, YStep 0.2, TilingType 1) must cover the left half of each 50pt column with
	// full opacity and no background leakage across subpixel (<1px) and near-1px (>1px) scales.
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	pat_id := builder_add_stream(
		&b,
		"/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 50 0.2] /XStep 50 /YStep 0.2 /Resources << >>",
		transmute([]u8)string("0.8 0.2 0.8 rg 0 0 25 0.2 re f"),
	)
	cs := "0 1 0 rg 0 0 200 200 re f /Pattern cs /P scn 0 0 200 200 re f 0.8 0.2 0.8 rg 25 0 25 200 re 75 0 25 200 re 125 0 25 200 re 175 0 25 200 re f"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	data := build_single_page_pdf(&b, "[0 0 200 200]", fmt.tprintf("/Pattern << /P %d 0 R >>", pat_id), fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	// Test subpixel (400 -> h_px=0.4, 992 -> h_px=0.992 with 32px tail band) and near-1px (1008 -> h_px=1.008)
	for side in ([3]int{400, 992, 1008}) {
		fb: raster.Framebuffer
		opts := engine.DEFAULT_RENDER_OPTIONS
		opts.width_px = side
		opts.height_px = side
		_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
		testing.expect_value(t, rerr, engine.Engine_Error.None)

		// Sample pattern-filled column (x=5% of width) in top, middle, and bottom (tail band) rows
		px_x := side / 20
		for row in ([3]int{side / 8, side / 2, side - 8}) {
			c := px_rgba(&fb, px_x, row)
			testing.expectf(t, c[0] >= 200 && c[0] <= 208 && c[1] >= 48 && c[1] <= 55 && c[2] >= 200 && c[2] <= 208,
				"mosaico_bajo at side=%d (%d,%d) must be solid purple (~204,51,204), got %v", side, px_x, row, c)
		}
		raster.framebuffer_destroy(&fb)
	}
}

@(test)
test_large_smask_does_not_flush_streaming_ledger :: proc(t: ^testing.T) {
	// Regression test for pages 359/383: an SMask /G form with >120K primitives exceeds the
	// 24MB streaming IR arena threshold. engine_maybe_flush_ledger must NOT flush while
	// Begin_SMask is open (smask_depth > 0), otherwise the SMask is dropped and remaining
	// black mask geometry leaks directly onto the page.
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Build a /G stream with 130,000 tiny `0 g` rectangles covering [0..100] x [0..100]
	// (enough to exceed 24MB in the IR arena if streaming flush were erroneously allowed).
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "0 g\n0 0 100 100 re f\n")
	for _ in 0..<130_000 {
		strings.write_string(&sb, "10 10 2 2 re f\n")
	}
	sm_form := builder_add_stream(
		&b,
		"/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency /CS /DeviceGray /I true >>",
		transmute([]u8)strings.to_string(sb),
	)
	gs_id := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /Type /Mask /S /Luminosity /BC [1] /G %d 0 R >> >>", sm_form))

	// Light blue backdrop, then dark red shape masked out to 0 by the luminosity SMask.
	cs := "0.8 0.85 0.95 rg 0 0 100 100 re f q /M0 gs 0.9 0.05 0.05 rg 0 0 100 100 re f Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	data := build_single_page_pdf(&b, "[0 0 100 100]", fmt.tprintf("/ExtGState << /M0 %d 0 R >>", gs_id), fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Center pixel must remain the light-blue backdrop (~204, 217, 242), neither black nor red.
	c := px_rgba(&fb, 32, 32)
	testing.expectf(t, c[0] >= 198 && c[0] <= 210 && c[1] >= 211 && c[1] <= 223 && c[2] >= 236 && c[2] <= 248,
		"Large luminosity SMask must mask out red without leaking black mask geometry, got %v", c)
}

@(test)
test_tiling_pattern_isolates_text_state_and_clip_bbox :: proc(t: ^testing.T) {
	// Outer page clips to [40 40 40 40] (clip_bbox != [0..20]) and shifts pattern Matrix to (40,40).
	// Pattern draws blue rect at pattern-space [0 0 40 40] AND executes BT..ET (must not corrupt outer state/clip_bbox).
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	pat_id := builder_add_stream(
		&b,
		"/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 40 40] /XStep 40 /YStep 40 /Matrix [1 0 0 1 40 40] /Resources << >>",
		transmute([]u8)string("0 0 1 rg 0 0 40 40 re f BT 1 0 0 1 5 5 Tm ET"),
	)
	cs := "1 0 0 rg 0 0 100 100 re f q 40 40 40 40 re W n /Pattern cs /P scn 40 40 40 40 re f Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	data := build_single_page_pdf(&b, "[0 0 100 100]", fmt.tprintf("/Pattern << /P %d 0 R >>", pat_id), fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 100
	opts.height_px = 100
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	in_pat := px_rgba(&fb, 60, 40) // y=60 in PDF -> row 40 in top-down fb
	out_bg := px_rgba(&fb, 15, 85) // outside [40..80] remains red
	testing.expectf(t, in_pat[2] >= 250 && in_pat[0] <= 5, "Shifted pattern under outer clip_bbox must draw blue, got %v", in_pat)
	testing.expectf(t, out_bg[0] >= 250 && out_bg[2] <= 5, "Outside clipped pattern must stay red, got %v", out_bg)
}

@(test)
test_image_decode_keeps_temp_allocator_bounded :: proc(t: ^testing.T) {
	// Decoding a 512x512 RGB image (768 KiB raw) must free decoded/raw buffers on heap, not accumulate on context.temp_allocator.
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	W :: 512
	H :: 512
	raw_rgb := make([]u8, W * H * 3)
	defer delete(raw_rgb)
	for i := 0; i < W * H; i += 1 {
		raw_rgb[i*3 + 0] = 20
		raw_rgb[i*3 + 1] = 200
		raw_rgb[i*3 + 2] = 40
	}
	img_id := builder_add_stream(&b, fmt.tprintf("/Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /DeviceRGB /BitsPerComponent 8", W, H), raw_rgb)
	cs := "q 100 0 0 100 0 0 cm /Im0 Do Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	data := build_single_page_pdf(&b, "[0 0 100 100]", fmt.tprintf("/XObject << /Im0 %d 0 R >>", img_id), fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 100
	opts.height_px = 100
	rerr: engine.Engine_Error
	{
		context.temp_allocator = mem.tracking_allocator(&track)
		_, rerr = engine.render_page_index(&doc, 0, &fb, opts)
	}
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	testing.expectf(t, track.peak_memory_allocated < 64 * 1024, "Image decode must not peak >= 64 KiB on context.temp_allocator, peaked %d bytes", track.peak_memory_allocated)
	c := px_rgba(&fb, 50, 50)
	testing.expectf(t, c[1] >= 195 && c[0] <= 25 && c[2] <= 45, "Rendered image pixel must be green, got %v", c)
}

