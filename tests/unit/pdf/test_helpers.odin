package haydee_pdf_test

import "core:compress/deflate"
import "core:crypto/aes"
import "core:crypto/legacy/md5"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:strings"
import pdf "../../../src/pdf"

Pdf_Obj_Entry :: struct {
	num:  u32,
	gen:  u16,
	body: string,
}

build_classic_pdf :: proc(
	objects: []Pdf_Obj_Entry,
	root_num: u32,
	extra_trailer := "",
	allocator := context.allocator,
) -> []u8 {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	strings.write_string(&sb, "%PDF-1.7\n%\xE2\xE3\xCF\xD3\n")

	max_num: u32 = 0
	for o in objects {
		if o.num > max_num {
			max_num = o.num
		}
	}

	offsets := make([]i64, max_num + 1, context.temp_allocator)
	gens := make([]u16, max_num + 1, context.temp_allocator)
	in_use := make([]bool, max_num + 1, context.temp_allocator)

	for o in objects {
		offsets[o.num] = i64(strings.builder_len(sb))
		gens[o.num] = o.gen
		in_use[o.num] = true
		fmt.sbprintf(&sb, "%d %d obj\n%s\nendobj\n", o.num, o.gen, o.body)
	}

	xref_off := i64(strings.builder_len(sb))
	fmt.sbprintf(&sb, "xref\n0 %d\n", max_num + 1)
	strings.write_string(&sb, "0000000000 65535 f \n")
	for i := u32(1); i <= max_num; i += 1 {
		if in_use[i] {
			fmt.sbprintf(&sb, "%010d %05d n \n", offsets[i], gens[i])
		} else {
			strings.write_string(&sb, "0000000000 00000 f \n")
		}
	}

	fmt.sbprintf(&sb, "trailer\n<< /Size %d /Root %d 0 R %s >>\nstartxref\n%d\n%%%%EOF\n",
		max_num + 1, root_num, extra_trailer, xref_off)

	return transmute([]u8)strings.to_string(sb)
}

build_classic_pdf_bytes :: proc(
	objects: []struct{num: u32, gen: u16, body: []u8},
	root_num: u32,
	extra_trailer := "",
	allocator := context.allocator,
) -> []u8 {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	strings.write_string(&sb, "%PDF-1.7\n%\xE2\xE3\xCF\xD3\n")

	max_num: u32 = 0
	for o in objects {
		if o.num > max_num {
			max_num = o.num
		}
	}

	offsets := make([]i64, max_num + 1, context.temp_allocator)
	gens := make([]u16, max_num + 1, context.temp_allocator)
	in_use := make([]bool, max_num + 1, context.temp_allocator)

	for o in objects {
		offsets[o.num] = i64(strings.builder_len(sb))
		gens[o.num] = o.gen
		in_use[o.num] = true
		fmt.sbprintf(&sb, "%d %d obj\n", o.num, o.gen)
		strings.write_bytes(&sb, o.body)
		strings.write_string(&sb, "\nendobj\n")
	}

	xref_off := i64(strings.builder_len(sb))
	fmt.sbprintf(&sb, "xref\n0 %d\n", max_num + 1)
	strings.write_string(&sb, "0000000000 65535 f \n")
	for i := u32(1); i <= max_num; i += 1 {
		if in_use[i] {
			fmt.sbprintf(&sb, "%010d %05d n \n", offsets[i], gens[i])
		} else {
			strings.write_string(&sb, "0000000000 00000 f \n")
		}
	}

	fmt.sbprintf(&sb, "trailer\n<< /Size %d /Root %d 0 R %s >>\nstartxref\n%d\n%%%%EOF\n",
		max_num + 1, root_num, extra_trailer, xref_off)

	return transmute([]u8)strings.to_string(sb)
}

zlib_compress :: proc(input: []u8, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(input) + 32, allocator)
	err := deflate.compress_zlib(&out, input, allocator = allocator)
	assert(err == nil)
	return out[:]
}

make_pdf_hex_literal :: proc(data: []u8, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_byte(&sb, '<')
	for b in data {
		fmt.sbprintf(&sb, "%02X", b)
	}
	strings.write_byte(&sb, '>')
	return strings.to_string(sb)
}

make_stream_obj_bytes :: proc(dict_inner: string, payload: []u8, allocator := context.allocator) -> []u8 {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "<< %s /Length %d >>\nstream\n", dict_inner, len(payload))
	strings.write_bytes(&sb, payload)
	strings.write_string(&sb, "\nendstream")
	return transmute([]u8)strings.to_string(sb)
}

// Encryption test helpers (mirroring ISO 32000-1 / ISO 32000-2 generation side for KAT & roundtrips).

encrypt_compute_o_v1_4 :: proc(r: i32, key_len: int, owner_pw, user_pw: []u8) -> [32]u8 {
	pad_pw :: proc(pw: []u8) -> [32]u8 {
		res: [32]u8
		n := min(len(pw), 32)
		if n > 0 { mem.copy(&res[0], raw_data(pw), n) }
		if n < 32 {
			p := pdf.PDF_PASSWORD_PADDING
			mem.copy(&res[n], &p[0], 32 - n)
		}
		return res
	}
	op := pad_pw(owner_pw if len(owner_pw) > 0 else user_pw)
	up := pad_pw(user_pw)

	ctx: md5.Context
	md5.init(&ctx)
	md5.update(&ctx, op[:])
	key: [16]u8
	md5.final(&ctx, key[:])
	if r >= 3 {
		for round := 0; round < 50; round += 1 {
			md5.init(&ctx)
			md5.update(&ctx, key[:key_len])
			md5.final(&ctx, key[:])
		}
	}

	out := up
	pdf.rc4_crypt(key[:key_len], out[:], out[:])
	if r >= 3 {
		iter_key: [16]u8
		for i := 1; i <= 19; i += 1 {
			for j := 0; j < key_len; j += 1 {
				iter_key[j] = key[j] ~ u8(i)
			}
			pdf.rc4_crypt(iter_key[:key_len], out[:], out[:])
		}
	}
	return out
}

encrypt_compute_u_v1_4 :: proc(sh: ^pdf.Security_Handler, user_pw: []u8) -> ([32]u8, [16]u8) {
	up: [32]u8
	n := min(len(user_pw), 32)
	if n > 0 { mem.copy(&up[0], raw_data(user_pw), n) }
	if n < 32 {
		p := pdf.PDF_PASSWORD_PADDING
		mem.copy(&up[n], &p[0], 32 - n)
	}
	fkey: [16]u8
	pdf.compute_file_key_v1_4(sh, up, fkey[:sh.key_len_bytes])

	u_out: [32]u8
	if sh.r == 2 {
		p := pdf.PDF_PASSWORD_PADDING
		pdf.rc4_crypt(fkey[:sh.key_len_bytes], u_out[:], p[:])
		return u_out, fkey
	}

	ctx: md5.Context
	md5.init(&ctx)
	p := pdf.PDF_PASSWORD_PADDING
	md5.update(&ctx, p[:])
	if len(sh.id0) > 0 {
		md5.update(&ctx, sh.id0)
	}
	digest: [16]u8
	md5.final(&ctx, digest[:])
	pdf.rc4_crypt(fkey[:sh.key_len_bytes], digest[:], digest[:])
	iter_key: [16]u8
	for i := 1; i <= 19; i += 1 {
		for j := 0; j < sh.key_len_bytes; j += 1 {
			iter_key[j] = fkey[j] ~ u8(i)
		}
		pdf.rc4_crypt(iter_key[:sh.key_len_bytes], digest[:], digest[:])
	}
	mem.copy(&u_out[0], &digest[0], 16)
	for i := 16; i < 32; i += 1 {
		u_out[i] = u8(i)
	}
	return u_out, fkey
}

encrypt_r5_build :: proc(
	user_pw, owner_pw: []u8,
	file_key: [32]u8,
) -> (u, o: [48]u8, ue, oe: [32]u8) {
	u_val_salt := [8]u8{1, 2, 3, 4, 5, 6, 7, 8}
	u_key_salt := [8]u8{9, 10, 11, 12, 13, 14, 15, 16}
	o_val_salt := [8]u8{21, 22, 23, 24, 25, 26, 27, 28}
	o_key_salt := [8]u8{29, 30, 31, 32, 33, 34, 35, 36}

	upw := user_pw[:min(len(user_pw), 127)]
	opw := owner_pw[:min(len(owner_pw), 127)]
	zero_iv: [16]u8
	fk := file_key

	s256: sha2.Context_256
	sha2.init_256(&s256)
	sha2.update(&s256, upw)
	sha2.update(&s256, u_val_salt[:])
	sha2.final(&s256, u[:32])
	mem.copy(&u[32], &u_val_salt[0], 8)
	mem.copy(&u[40], &u_key_salt[0], 8)

	inter_u: [32]u8
	sha2.init_256(&s256)
	sha2.update(&s256, upw)
	sha2.update(&s256, u_key_salt[:])
	sha2.final(&s256, inter_u[:])
	_ = pdf.aes_cbc_encrypt_nopad(inter_u[:], zero_iv[:], fk[:], ue[:])

	sha2.init_256(&s256)
	sha2.update(&s256, opw)
	sha2.update(&s256, o_val_salt[:])
	sha2.update(&s256, u[:48])
	sha2.final(&s256, o[:32])
	mem.copy(&o[32], &o_val_salt[0], 8)
	mem.copy(&o[40], &o_key_salt[0], 8)

	inter_o: [32]u8
	sha2.init_256(&s256)
	sha2.update(&s256, opw)
	sha2.update(&s256, o_key_salt[:])
	sha2.update(&s256, u[:48])
	sha2.final(&s256, inter_o[:])
	_ = pdf.aes_cbc_encrypt_nopad(inter_o[:], zero_iv[:], fk[:], oe[:])
	return
}

encrypt_r6_build :: proc(
	user_pw, owner_pw: []u8,
	file_key: [32]u8,
	p_perm: i32,
	encrypt_metadata: bool,
) -> (u, o: [48]u8, ue, oe: [32]u8, perms: [16]u8) {
	u_val_salt := [8]u8{0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8}
	u_key_salt := [8]u8{0xB1, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8}
	o_val_salt := [8]u8{0xC1, 0xC2, 0xC3, 0xC4, 0xC5, 0xC6, 0xC7, 0xC8}
	o_key_salt := [8]u8{0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8}

	zero_iv: [16]u8
	fk := file_key

	uh := pdf.compute_hash_r6(user_pw, u_val_salt[:], nil)
	mem.copy(&u[0], &uh[0], 32)
	mem.copy(&u[32], &u_val_salt[0], 8)
	mem.copy(&u[40], &u_key_salt[0], 8)

	inter_u := pdf.compute_hash_r6(user_pw, u_key_salt[:], nil)
	_ = pdf.aes_cbc_encrypt_nopad(inter_u[:], zero_iv[:], fk[:], ue[:])

	oh := pdf.compute_hash_r6(owner_pw, o_val_salt[:], u[:48])
	mem.copy(&o[0], &oh[0], 32)
	mem.copy(&o[32], &o_val_salt[0], 8)
	mem.copy(&o[40], &o_key_salt[0], 8)

	inter_o := pdf.compute_hash_r6(owner_pw, o_key_salt[:], u[:48])
	_ = pdf.aes_cbc_encrypt_nopad(inter_o[:], zero_iv[:], fk[:], oe[:])

	p_u32 := u32(p_perm)
	plain_perms := [16]u8{
		u8(p_u32 & 0xFF),
		u8((p_u32 >> 8) & 0xFF),
		u8((p_u32 >> 16) & 0xFF),
		u8((p_u32 >> 24) & 0xFF),
		0xFF, 0xFF, 0xFF, 0xFF,
		'T' if encrypt_metadata else 'F',
		'a', 'd', 'b',
		0x01, 0x02, 0x03, 0x04,
	}
	ectx: aes.Context_ECB
	aes.init_ecb(&ectx, fk[:])
	defer aes.reset_ecb(&ectx)
	aes.encrypt_ecb(&ectx, perms[:], plain_perms[:])
	return
}
