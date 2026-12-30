package haydee_pdf_test

import "core:fmt"
import "core:os"
import "core:testing"
import pdf "../../../src/pdf"

build_rc4_encrypted_pdf :: proc(
	v: i32,
	r: i32,
	key_bits: int,
	user_pw: string,
	owner_pw: string,
	plain_stream: string,
	plain_title: string,
	allocator := context.allocator,
) -> []u8 {
	id0_bytes := [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	p_perm := i32(-4)

	sh := pdf.Security_Handler{
		enabled          = true,
		v                = v,
		r                = r,
		key_len_bytes    = key_bits / 8,
		p                = p_perm,
		encrypt_metadata = true,
		id0              = id0_bytes[:],
		stm_method       = .RC4,
		str_method       = .RC4,
	}
	o_val := encrypt_compute_o_v1_4(r, sh.key_len_bytes, transmute([]u8)owner_pw, transmute([]u8)user_pw)
	sh.o_len = 32
	copy(sh.o[:32], o_val[:])
	u_val, fkey := encrypt_compute_u_v1_4(&sh, transmute([]u8)user_pw)
	copy(sh.u[:32], u_val[:])
	copy(sh.file_key[:], fkey[:])

	// Encrypt stream (obj 4, gen 0) and Info title string (obj 5, gen 0)
	key_buf: [16]u8
	k4 := pdf.crypt_compute_object_key(&sh, 4, 0, false, &key_buf)
	enc_stm := make([]u8, len(plain_stream), context.temp_allocator)
	pdf.rc4_crypt(k4, enc_stm, transmute([]u8)plain_stream)

	k5 := pdf.crypt_compute_object_key(&sh, 5, 0, false, &key_buf)
	enc_str := make([]u8, len(plain_title), context.temp_allocator)
	pdf.rc4_crypt(k5, enc_str, transmute([]u8)plain_title)

	o_hex := make_pdf_hex_literal(sh.o[:32], context.temp_allocator)
	u_hex := make_pdf_hex_literal(sh.u[:32], context.temp_allocator)
	id_hex := make_pdf_hex_literal(id0_bytes[:], context.temp_allocator)
	title_hex := make_pdf_hex_literal(enc_str, context.temp_allocator)

	cf_part := ""
	if v == 4 {
		cf_part = "/CF << /StdCF << /AuthEvent /DocOpen /CFM /V2 /Length 16 >> >> /StmF /StdCF /StrF /StdCF "
	}
	enc_dict := fmt.tprintf("<< /Filter /Standard /V %d /R %d /Length %d /P %d /O %s /U %s %s>>",
		v, r, key_bits, p_perm, o_hex, u_hex, cf_part)

	stm_body := make_stream_obj_bytes("", enc_stm, context.temp_allocator)
	info_body := fmt.tprintf("<< /Title %s >>", title_hex)

	objs := [?]struct{num: u32, gen: u16, body: []u8}{
		{1, 0, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
		{2, 0, transmute([]u8)string("<< /Type /Pages /Count 1 /Kids [3 0 R] >>")},
		{3, 0, transmute([]u8)string("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>")},
		{4, 0, stm_body},
		{5, 0, transmute([]u8)info_body},
		{6, 0, transmute([]u8)enc_dict},
	}

	extra := fmt.tprintf("/Encrypt 6 0 R /Info 5 0 R /ID [%s %s]", id_hex, id_hex)
	return build_classic_pdf_bytes(objs[:], 1, extra, allocator)
}

@(test)
test_crypt_rc4_40_and_128 :: proc(t: ^testing.T) {
	// Test V=1 R=2 (RC4 40-bit) and V=2 R=3 (RC4 128-bit) and V=4 R=4 (RC4 128-bit)
	cases := [?]struct{v: i32, r: i32, bits: int}{
		{1, 2, 40},
		{2, 3, 128},
		{4, 4, 128},
	}

	for tc in cases {
		data := build_rc4_encrypted_pdf(tc.v, tc.r, tc.bits, "user123", "owner456", "BT /F1 12 Tf (Secret) Tj ET", "Top Secret Title")
		defer delete(data)

		// Wrong password fails
		_, werr := pdf.open_bytes(data, pdf.Open_Options{password = "wrong"})
		testing.expect_value(t, werr, pdf.Error.Auth_Failed)

		// Empty password fails when user password is set
		_, eerr := pdf.open_bytes(data)
		testing.expect_value(t, eerr, pdf.Error.Auth_Failed)

		// User password succeeds
		{
			doc, err := pdf.open_bytes(data, pdf.Open_Options{password = "user123"})
			testing.expect_value(t, err, pdf.Error.None)
			defer pdf.close(&doc)

			o4, e4 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 4, gen = 0})
			testing.expect_value(t, e4, pdf.Error.None)
			defer pdf.free_object(&o4)
			raw, rerr := pdf.read_stream_raw(&doc, o4.(pdf.Stream_Ref), pdf.Obj_Ref{num = 4, gen = 0})
			testing.expect_value(t, rerr, pdf.Error.None)
			defer delete(raw)
			testing.expect_value(t, string(raw), "BT /F1 12 Tf (Secret) Tj ET")

			o5, e5 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 5, gen = 0})
			testing.expect_value(t, e5, pdf.Error.None)
			defer pdf.free_object(&o5)
			title, tok := pdf.dict_get_string(o5.(pdf.Dict), "Title")
			testing.expect(t, tok)
			testing.expect_value(t, string(title.bytes), "Top Secret Title")
		}

		// Owner password also succeeds
		{
			doc, err := pdf.open_bytes(data, pdf.Open_Options{password = "owner456"})
			testing.expect_value(t, err, pdf.Error.None)
			defer pdf.close(&doc)
			o4, _ := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 4, gen = 0})
			defer pdf.free_object(&o4)
			raw, rerr := pdf.read_stream_raw(&doc, o4.(pdf.Stream_Ref), pdf.Obj_Ref{num = 4, gen = 0})
			testing.expect_value(t, rerr, pdf.Error.None)
			defer delete(raw)
			testing.expect_value(t, string(raw), "BT /F1 12 Tf (Secret) Tj ET")
		}
	}

	// Owner-only password (empty user password): opening with default empty password succeeds!
	owner_only := build_rc4_encrypted_pdf(2, 3, 128, "", "only_owner", "Stream OK", "Title OK")
	defer delete(owner_only)
	doc_oo, oo_err := pdf.open_bytes(owner_only)
	testing.expect_value(t, oo_err, pdf.Error.None)
	defer pdf.close(&doc_oo)
	o4, _ := pdf.resolve_object(&doc_oo, pdf.Obj_Ref{num = 4, gen = 0})
	defer pdf.free_object(&o4)
	raw_oo, roo_err := pdf.read_stream_raw(&doc_oo, o4.(pdf.Stream_Ref), pdf.Obj_Ref{num = 4, gen = 0})
	testing.expect_value(t, roo_err, pdf.Error.None)
	defer delete(raw_oo)
	testing.expect_value(t, string(raw_oo), "Stream OK")
}

@(test)
test_crypt_aes_128_and_encrypt_metadata_false :: proc(t: ^testing.T) {
	id0_bytes := [16]u8{0xAA, 0xBB, 0xCC, 0xDD, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0, 1, 2}
	p_perm := i32(-3904)
	user_pw := "aes128pw"
	owner_pw := "aes128owner"

	sh := pdf.Security_Handler{
		enabled          = true,
		v                = 4,
		r                = 4,
		key_len_bytes    = 16,
		p                = p_perm,
		encrypt_metadata = false,
		id0              = id0_bytes[:],
		stm_method       = .AES_128,
		str_method       = .AES_128,
	}
	o_val := encrypt_compute_o_v1_4(4, 16, transmute([]u8)owner_pw, transmute([]u8)user_pw)
	sh.o_len = 32
	copy(sh.o[:32], o_val[:])
	u_val, fkey := encrypt_compute_u_v1_4(&sh, transmute([]u8)user_pw)
	copy(sh.u[:32], u_val[:])
	copy(sh.file_key[:], fkey[:])

	// Encrypt stream 4 (Flate + AES-128-CBC), leave Metadata stream 7 plaintext (/EncryptMetadata false),
	// and corrupt AES stream 8 (bad padding) to test rejection!
	key_buf: [16]u8
	k4 := pdf.crypt_compute_object_key(&sh, 4, 0, true, &key_buf)
	iv4 := [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	plain4 := "Hello AES-128 Stream with FlateDecode!"
	flate4 := zlib_compress(transmute([]u8)plain4, context.temp_allocator)
	enc4, _ := pdf.aes_cbc_encrypt_pkcs7(k4, iv4[:], flate4, context.temp_allocator)

	k5 := pdf.crypt_compute_object_key(&sh, 5, 0, true, &key_buf)
	enc5, _ := pdf.aes_cbc_encrypt_pkcs7(k5, iv4[:], transmute([]u8)string("AES-128 String"), context.temp_allocator)

	meta_plain := "<x:xmpmeta>Unencrypted Metadata</x:xmpmeta>"
	bad_aes := [32]u8{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99}

	o_hex := make_pdf_hex_literal(sh.o[:32], context.temp_allocator)
	u_hex := make_pdf_hex_literal(sh.u[:32], context.temp_allocator)
	id_hex := make_pdf_hex_literal(id0_bytes[:], context.temp_allocator)
	s5_hex := make_pdf_hex_literal(enc5, context.temp_allocator)

	enc_dict := fmt.tprintf("<< /Filter /Standard /V 4 /R 4 /Length 128 /P %d /EncryptMetadata false /O %s /U %s /CF << /StdCF << /AuthEvent /DocOpen /CFM /AESV2 /Length 16 >> >> /StmF /StdCF /StrF /StdCF >>",
		p_perm, o_hex, u_hex)

	objs := [?]struct{num: u32, gen: u16, body: []u8}{
		{1, 0, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R /Metadata 7 0 R >>")},
		{2, 0, transmute([]u8)string("<< /Type /Pages /Count 1 /Kids [3 0 R] >>")},
		{3, 0, transmute([]u8)string("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>")},
		{4, 0, make_stream_obj_bytes("/Filter /FlateDecode", enc4, context.temp_allocator)},
		{5, 0, transmute([]u8)fmt.tprintf("<< /Title %s >>", s5_hex)},
		{6, 0, transmute([]u8)enc_dict},
		{7, 0, make_stream_obj_bytes("/Type /Metadata", transmute([]u8)meta_plain, context.temp_allocator)},
		{8, 0, make_stream_obj_bytes("", bad_aes[:], context.temp_allocator)},
	}
	data := build_classic_pdf_bytes(objs[:], 1, fmt.tprintf("/Encrypt 6 0 R /Info 5 0 R /ID [%s %s]", id_hex, id_hex))
	defer delete(data)

	doc, err := pdf.open_bytes(data, pdf.Open_Options{password = user_pw})
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	// Decrypted + Flate-decompressed stream 4
	o4, _ := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 4, gen = 0})
	defer pdf.free_object(&o4)
	dec4, derr4 := pdf.read_stream_decoded(&doc, o4.(pdf.Stream_Ref), pdf.Obj_Ref{num = 4, gen = 0})
	testing.expect_value(t, derr4, pdf.Error.None)
	defer delete(dec4)
	testing.expect_value(t, string(dec4), plain4)

	// Decrypted string 5
	o5, _ := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 5, gen = 0})
	defer pdf.free_object(&o5)
	title, ok_t := pdf.dict_get_string(o5.(pdf.Dict), "Title")
	testing.expect(t, ok_t)
	testing.expect_value(t, string(title.bytes), "AES-128 String")

	// Metadata stream 7 stays unencrypted because /EncryptMetadata false
	o7, _ := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 7, gen = 0})
	defer pdf.free_object(&o7)
	meta_raw, merr7 := pdf.read_stream_raw(&doc, o7.(pdf.Stream_Ref), pdf.Obj_Ref{num = 7, gen = 0})
	testing.expect_value(t, merr7, pdf.Error.None)
	defer delete(meta_raw)
	testing.expect_value(t, string(meta_raw), meta_plain)

	// Corrupted AES padding fails cleanly
	o8, _ := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 8, gen = 0})
	defer pdf.free_object(&o8)
	_, berr := pdf.read_stream_raw(&doc, o8.(pdf.Stream_Ref), pdf.Obj_Ref{num = 8, gen = 0})
	testing.expect_value(t, berr, pdf.Error.Decryption_Error)
}

@(test)
test_crypt_aes_256_r5_and_r6 :: proc(t: ^testing.T) {
	file_key := [32]u8{
		0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87,
		0x98, 0xA9, 0xBA, 0xCB, 0xDC, 0xED, 0xFE, 0x0F,
		0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
		0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x00,
	}
	iv := [16]u8{0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F}
	user_pw := "u_pass_256_utf8_!"
	owner_pw := "o_pass_256_master"
	p_perm := i32(-4)

	plain_stm := "AES-256 decrypted stream payload!"
	plain_str := "AES-256 decrypted string"
	enc_stm, _ := pdf.aes_cbc_encrypt_pkcs7(file_key[:], iv[:], transmute([]u8)plain_stm, context.temp_allocator)
	enc_str, _ := pdf.aes_cbc_encrypt_pkcs7(file_key[:], iv[:], transmute([]u8)plain_str, context.temp_allocator)

	// R=5 and R=6
	for r_ver in ([2]i32{5, 6}) {
		u_val, o_val: [48]u8
		ue_val, oe_val: [32]u8
		perms_val: [16]u8
		perms_entry := ""
		if r_ver == 5 {
			u_val, o_val, ue_val, oe_val = encrypt_r5_build(transmute([]u8)user_pw, transmute([]u8)owner_pw, file_key)
		} else {
			u_val, o_val, ue_val, oe_val, perms_val = encrypt_r6_build(transmute([]u8)user_pw, transmute([]u8)owner_pw, file_key, p_perm, true)
			perms_entry = fmt.tprintf("/Perms %s", make_pdf_hex_literal(perms_val[:], context.temp_allocator))
		}

		enc_dict := fmt.tprintf(
			"<< /Filter /Standard /V 5 /R %d /Length 256 /P %d /O %s /U %s /OE %s /UE %s %s /CF << /StdCF << /AuthEvent /DocOpen /CFM /AESV3 /Length 32 >> >> /StmF /StdCF /StrF /StdCF >>",
			r_ver, p_perm,
			make_pdf_hex_literal(o_val[:], context.temp_allocator),
			make_pdf_hex_literal(u_val[:], context.temp_allocator),
			make_pdf_hex_literal(oe_val[:], context.temp_allocator),
			make_pdf_hex_literal(ue_val[:], context.temp_allocator),
			perms_entry,
		)

		objs := [?]struct{num: u32, gen: u16, body: []u8}{
			{1, 0, transmute([]u8)string("<< /Type /Catalog /Pages 2 0 R >>")},
			{2, 0, transmute([]u8)string("<< /Type /Pages /Count 1 /Kids [3 0 R] >>")},
			{3, 0, transmute([]u8)string("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>")},
			{4, 0, make_stream_obj_bytes("", enc_stm, context.temp_allocator)},
			{5, 0, transmute([]u8)fmt.tprintf("<< /Subject %s >>", make_pdf_hex_literal(enc_str, context.temp_allocator))},
			{6, 0, transmute([]u8)enc_dict},
		}
		data := build_classic_pdf_bytes(objs[:], 1, "/Encrypt 6 0 R /Info 5 0 R")
		defer delete(data)

		// Wrong password rejected
		_, werr := pdf.open_bytes(data, pdf.Open_Options{password = "bad"})
		testing.expect_value(t, werr, pdf.Error.Auth_Failed)

		// User password & Owner password both work
		for pw in ([2]string{user_pw, owner_pw}) {
			doc, err := pdf.open_bytes(data, pdf.Open_Options{password = pw})
			testing.expect_value(t, err, pdf.Error.None)

			o4, e4 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 4, gen = 0})
			testing.expect_value(t, e4, pdf.Error.None)
			raw4, rerr4 := pdf.read_stream_raw(&doc, o4.(pdf.Stream_Ref), pdf.Obj_Ref{num = 4, gen = 0})
			testing.expect_value(t, rerr4, pdf.Error.None)
			testing.expect_value(t, string(raw4), plain_stm)
			delete(raw4)
			pdf.free_object(&o4)

			o5, e5 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 5, gen = 0})
			testing.expect_value(t, e5, pdf.Error.None)
			subj, sok := pdf.dict_get_string(o5.(pdf.Dict), "Subject")
			testing.expect(t, sok)
			testing.expect_value(t, string(subj.bytes), plain_str)
			pdf.free_object(&o5)

			pdf.close(&doc)
		}
	}

	// Test open_file with both use_mmap=true and use_mmap=false (windowed os.read_at)!
	objs_file := [?]Pdf_Obj_Entry{
		{1, 0, "<< /Type /Catalog /Pages 2 0 R >>"},
		{2, 0, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, 0, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>"},
		{4, 0, "<< /Length 5 >>\nstream\nhello\nendstream"},
	}
	file_bytes := build_classic_pdf(objs_file[:], 1)
	defer delete(file_bytes)

	tmp_path := "/tmp/haydee_pdf_unit_test.pdf"
	w_err := os.write_entire_file(tmp_path, file_bytes)
	testing.expect(t, w_err == nil)
	defer os.remove(tmp_path)

	for use_mmap in ([2]bool{true, false}) {
		opts := pdf.DEFAULT_OPEN_OPTIONS
		opts.use_mmap = use_mmap
		fdoc, ferr := pdf.open_file(tmp_path, opts)
		testing.expect_value(t, ferr, pdf.Error.None)
		testing.expect_value(t, pdf.page_count(&fdoc), i64(1))
		p, perr := pdf.get_page(&fdoc, 0)
		testing.expect_value(t, perr, pdf.Error.None)
		testing.expect_value(t, p.media_box, [4]f64{0, 0, 612, 792})
		pdf.free_page_info(&p)
		pdf.close(&fdoc)
	}
}

@(test)
test_crypt_r6_encrypted_objstm_and_tampered_perms :: proc(t: ^testing.T) {
	// Verify AES-256 R=6 decrypting an ObjStm (where inner strings are NOT double-decrypted)
	// and rejecting tampered /Perms.
	file_key := [32]u8{
		0x01, 0x12, 0x23, 0x34, 0x45, 0x56, 0x67, 0x78,
		0x89, 0x9A, 0xAB, 0xBC, 0xCD, 0xDE, 0xEF, 0xF0,
		0x0F, 0x1E, 0x2D, 0x3C, 0x4B, 0x5A, 0x69, 0x78,
		0x87, 0x96, 0xA5, 0xB4, 0xC3, 0xD2, 0xE1, 0xF0,
	}
	iv := [16]u8{1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8}
	user_pw := "r6_objstm_user"
	owner_pw := "r6_objstm_owner"
	p_perm := i32(-4)

	u_val, o_val, ue_val, oe_val, perms_val := encrypt_r6_build(
		transmute([]u8)user_pw, transmute([]u8)owner_pw, file_key, p_perm, true)

	// Build ObjStm (obj 4) holding obj 2 (Pages) and obj 3 (Page with string inside Info-like dict or Title)
	obj2_text := "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"
	obj3_text := "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 320 240] /Note (Inside Encrypted ObjStm) >>"
	hdr := fmt.tprintf("2 0 3 %d ", len(obj2_text) + 1)
	plain_objstm := fmt.tprintf("%s%s %s", hdr, obj2_text, obj3_text)
	comp_objstm := zlib_compress(transmute([]u8)plain_objstm, context.temp_allocator)
	enc_objstm, _ := pdf.aes_cbc_encrypt_pkcs7(file_key[:], iv[:], comp_objstm, context.temp_allocator)

	build_r6_doc :: proc(
		u_in, o_in: [48]u8,
		ue_in, oe_in: [32]u8,
		perms_in: [16]u8,
		p_perm: i32,
		enc_objstm: []u8,
		first_val: int,
	) -> []u8 {
		u_val, o_val := u_in, o_in
		ue_val, oe_val := ue_in, oe_in
		perms_val := perms_in
		enc_dict := fmt.tprintf(
			"<< /Filter /Standard /V 5 /R 6 /Length 256 /P %d /O %s /U %s /OE %s /UE %s /Perms %s /CF << /StdCF << /AuthEvent /DocOpen /CFM /AESV3 /Length 32 >> >> /StmF /StdCF /StrF /StdCF >>",
			p_perm,
			make_pdf_hex_literal(o_val[:], context.temp_allocator),
			make_pdf_hex_literal(u_val[:], context.temp_allocator),
			make_pdf_hex_literal(oe_val[:], context.temp_allocator),
			make_pdf_hex_literal(ue_val[:], context.temp_allocator),
			make_pdf_hex_literal(perms_val[:], context.temp_allocator),
		)

		off_sb: [6]i64
		out_buf: [dynamic]u8
		_ = out_buf
		// Build XRefStm file cleanly
		b: [dynamic]u8
		append(&b, ..transmute([]u8)string("%PDF-1.7\n"))
		off_sb[1] = i64(len(b))
		append(&b, ..transmute([]u8)string("1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"))
		off_sb[4] = i64(len(b))
		s4_hdr := fmt.tprintf("4 0 obj\n<< /Type /ObjStm /N 2 /First %d /Filter /FlateDecode /Length %d >>\nstream\n", first_val, len(enc_objstm))
		append(&b, ..transmute([]u8)s4_hdr)
		append(&b, ..enc_objstm)
		append(&b, ..transmute([]u8)string("\nendstream\nendobj\n"))
		off_sb[5] = i64(len(b))
		s5 := fmt.tprintf("5 0 obj\n%s\nendobj\n", enc_dict)
		append(&b, ..transmute([]u8)s5)

		xref_off := i64(len(b))
		// Entries 0..6, W=[1 2 1]
		xbin := [7 * 4]u8{
			0, 0, 0, 255,
			1, u8(off_sb[1] >> 8), u8(off_sb[1] & 0xFF), 0,
			2, 0, 4, 0, // obj 2 -> ObjStm 4 index 0
			2, 0, 4, 1, // obj 3 -> ObjStm 4 index 1
			1, u8(off_sb[4] >> 8), u8(off_sb[4] & 0xFF), 0,
			1, u8(off_sb[5] >> 8), u8(off_sb[5] & 0xFF), 0,
			1, u8(xref_off >> 8), u8(xref_off & 0xFF), 0,
		}
		xhdr := fmt.tprintf("6 0 obj\n<< /Type /XRef /Size 7 /Index [0 7] /W [1 2 1] /Root 1 0 R /Encrypt 5 0 R /Length %d >>\nstream\n", len(xbin))
		append(&b, ..transmute([]u8)xhdr)
		append(&b, ..xbin[:])
		append(&b, ..transmute([]u8)fmt.tprintf("\nendstream\nendobj\nstartxref\n%d\n%%%%EOF\n", xref_off))
		return b[:]
	}

	pdf_bytes := build_r6_doc(u_val, o_val, ue_val, oe_val, perms_val, p_perm, enc_objstm, len(hdr))
	defer delete(pdf_bytes)

	doc, err := pdf.open_bytes(pdf_bytes, pdf.Open_Options{password = user_pw})
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(1))
	page, perr := pdf.get_page(&doc, 0)
	testing.expect_value(t, perr, pdf.Error.None)
	defer pdf.free_page_info(&page)
	testing.expect_value(t, page.media_box, [4]f64{0, 0, 320, 240})

	// String inside ObjStm was NOT double-decrypted
	note_str, nok := pdf.dict_get_string(page.page_dict, "Note")
	testing.expect(t, nok)
	testing.expect_value(t, string(note_str.bytes), "Inside Encrypted ObjStm")

	// Tampered /Perms must fail with Decryption_Error!
	bad_perms := perms_val
	bad_perms[0] ~= 0xFF
	bad_pdf := build_r6_doc(u_val, o_val, ue_val, oe_val, bad_perms, p_perm, enc_objstm, len(hdr))
	defer delete(bad_pdf)
	_, berr := pdf.open_bytes(bad_pdf, pdf.Open_Options{password = user_pw})
	testing.expect_value(t, berr, pdf.Error.Decryption_Error)
}
