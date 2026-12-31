package haydee_pdf

import "core:crypto"
import "core:crypto/aes"
import "core:crypto/legacy/md5"
import "core:crypto/sha2"
import "core:mem"

// ISO 32000-1 §7.6.3.3 Password padding string (32 bytes).
@(rodata)
PDF_PASSWORD_PADDING := [32]u8{
	0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41,
	0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
	0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80,
	0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
}

// rc4_crypt applies RC4 keystream XOR to src -> dst (dst and src may alias).
rc4_crypt :: proc(key: []u8, dst, src: []u8) {
	if len(key) == 0 || len(src) == 0 {
		return
	}
	assert(len(dst) >= len(src))
	s: [256]u8
	for i := 0; i < 256; i += 1 {
		s[i] = u8(i)
	}
	j: u8 = 0
	klen := len(key)
	for i := 0; i < 256; i += 1 {
		j = j + s[i] + key[i % klen]
		s[i], s[j] = s[j], s[i]
	}

	i_idx: u8 = 0
	j_idx: u8 = 0
	for k := 0; k < len(src); k += 1 {
		i_idx += 1
		j_idx += s[i_idx]
		s[i_idx], s[j_idx] = s[j_idx], s[i_idx]
		ks := s[s[i_idx] + s[j_idx]]
		dst[k] = src[k] ~ ks
	}
}

aes_cbc_encrypt_nopad :: proc(key, iv, src, dst: []u8) -> Error {
	if len(src) % aes.BLOCK_SIZE != 0 || len(dst) < len(src) || len(iv) != aes.BLOCK_SIZE {
		return .Decryption_Error
	}
	if len(key) != aes.KEY_SIZE_128 && len(key) != aes.KEY_SIZE_192 && len(key) != aes.KEY_SIZE_256 {
		return .Decryption_Error
	}
	ctx: aes.Context_ECB
	aes.init_ecb(&ctx, key)
	defer aes.reset_ecb(&ctx)

	prev: [aes.BLOCK_SIZE]u8
	mem.copy(&prev[0], raw_data(iv), aes.BLOCK_SIZE)

	blk: [aes.BLOCK_SIZE]u8
	for off := 0; off < len(src); off += aes.BLOCK_SIZE {
		for i := 0; i < aes.BLOCK_SIZE; i += 1 {
			blk[i] = src[off + i] ~ prev[i]
		}
		aes.encrypt_ecb(&ctx, dst[off:off+aes.BLOCK_SIZE], blk[:])
		mem.copy(&prev[0], raw_data(dst[off:]), aes.BLOCK_SIZE)
	}
	return .None
}

aes_cbc_decrypt_nopad :: proc(key, iv, src, dst: []u8) -> Error {
	if len(src) % aes.BLOCK_SIZE != 0 || len(dst) < len(src) || len(iv) != aes.BLOCK_SIZE {
		return .Decryption_Error
	}
	if len(key) != aes.KEY_SIZE_128 && len(key) != aes.KEY_SIZE_192 && len(key) != aes.KEY_SIZE_256 {
		return .Decryption_Error
	}
	ctx: aes.Context_ECB
	aes.init_ecb(&ctx, key)
	defer aes.reset_ecb(&ctx)

	prev: [aes.BLOCK_SIZE]u8
	mem.copy(&prev[0], raw_data(iv), aes.BLOCK_SIZE)

	tmp_c: [aes.BLOCK_SIZE]u8
	plain: [aes.BLOCK_SIZE]u8
	for off := 0; off < len(src); off += aes.BLOCK_SIZE {
		// Copy ciphertext block first in case src and dst alias
		mem.copy(&tmp_c[0], raw_data(src[off:]), aes.BLOCK_SIZE)
		aes.decrypt_ecb(&ctx, plain[:], tmp_c[:])
		for i := 0; i < aes.BLOCK_SIZE; i += 1 {
			dst[off + i] = plain[i] ~ prev[i]
		}
		prev = tmp_c
	}
	return .None
}

aes_cbc_decrypt_pkcs7 :: proc(key, ciphertext: []u8, allocator := context.allocator) -> ([]u8, Error) {
	if len(ciphertext) == 0 {
		return nil, .None
	}
	if len(ciphertext) < aes.BLOCK_SIZE * 2 || len(ciphertext) % aes.BLOCK_SIZE != 0 {
		return nil, .Decryption_Error
	}
	iv := ciphertext[:aes.BLOCK_SIZE]
	payload := ciphertext[aes.BLOCK_SIZE:]
	out, aerr := make([]u8, len(payload), allocator)
	if aerr != nil {
		return nil, .Out_Of_Memory
	}
	if err := aes_cbc_decrypt_nopad(key, iv, payload, out); err != .None {
		delete(out, allocator)
		return nil, err
	}

	pad := int(out[len(out) - 1])
	if pad < 1 || pad > aes.BLOCK_SIZE || pad > len(out) {
		delete(out, allocator)
		return nil, .Decryption_Error
	}
	for i := len(out) - pad; i < len(out); i += 1 {
		if int(out[i]) != pad {
			delete(out, allocator)
			return nil, .Decryption_Error
		}
	}

	trimmed_len := len(out) - pad
	if trimmed_len == 0 {
		delete(out, allocator)
		return nil, .None
	}
	trimmed, aerr2 := make([]u8, trimmed_len, allocator)
	if aerr2 != nil {
		delete(out, allocator)
		return nil, .Out_Of_Memory
	}
	mem.copy(raw_data(trimmed), raw_data(out), trimmed_len)
	delete(out, allocator)
	return trimmed, .None
}

// aes_cbc_encrypt_pkcs7 encrypts plaintext with a caller-supplied 16-byte IV.
aes_cbc_encrypt_pkcs7 :: proc(key, iv, plaintext: []u8, allocator := context.allocator) -> ([]u8, Error) {
	if len(iv) != aes.BLOCK_SIZE {
		return nil, .Decryption_Error
	}
	pad := aes.BLOCK_SIZE - (len(plaintext) % aes.BLOCK_SIZE)
	total_payload := len(plaintext) + pad
	out, aerr := make([]u8, aes.BLOCK_SIZE + total_payload, allocator)
	if aerr != nil {
		return nil, .Out_Of_Memory
	}
	mem.copy(raw_data(out), raw_data(iv), aes.BLOCK_SIZE)
	if len(plaintext) > 0 {
		mem.copy(raw_data(out[aes.BLOCK_SIZE:]), raw_data(plaintext), len(plaintext))
	}
	for i := len(plaintext); i < total_payload; i += 1 {
		out[aes.BLOCK_SIZE + i] = u8(pad)
	}
	if err := aes_cbc_encrypt_nopad(key, iv, out[aes.BLOCK_SIZE:], out[aes.BLOCK_SIZE:]); err != .None {
		delete(out, allocator)
		return nil, err
	}
	return out, .None
}

// crypt_init_from_dict parses the trailer /Encrypt dictionary into a Security_Handler.
crypt_init_from_dict :: proc(
	encrypt_dict: Dict,
	id0: []u8,
	has_ref: bool,
	encrypt_ref: Obj_Ref,
	arena_allocator := context.allocator,
	doc: ^Document = nil,
) -> (sh: Security_Handler, err: Error) {
	filter_name, ok_filter := dict_get_name(encrypt_dict, "Filter")
	if !ok_filter || filter_name != "Standard" {
		return {}, .Unsupported_Encryption
	}

	v_val, ok_v := dict_get_int(encrypt_dict, "V")
	if !ok_v {
		return {}, .Invalid_Encryption_Dict
	}
	r_val, ok_r := dict_get_int(encrypt_dict, "R")
	if !ok_r {
		return {}, .Invalid_Encryption_Dict
	}
	p_val, ok_p := dict_get_int(encrypt_dict, "P")
	if !ok_p || p_val < i64(min(i32)) || p_val > i64(max(u32)) {
		return {}, .Invalid_Encryption_Dict
	}

	sh.enabled = true
	sh.v = i32(v_val)
	sh.r = i32(r_val)
	sh.p = i32(u32(p_val)) if p_val > i64(max(i32)) else i32(p_val)
	sh.encrypt_metadata = true
	if em, ok_em := dict_get_bool(encrypt_dict, "EncryptMetadata"); ok_em {
		sh.encrypt_metadata = em
	}
	sh.has_encrypt_ref = has_ref
	sh.encrypt_obj_ref = encrypt_ref

	if len(id0) > 0 {
		id_copy, aerr := make([]u8, len(id0), arena_allocator)
		if aerr != nil {
			return {}, .Out_Of_Memory
		}
		mem.copy(raw_data(id_copy), raw_data(id0), len(id0))
		sh.id0 = id_copy
	}

	o_str, ok_o := dict_get_string(encrypt_dict, "O")
	u_str, ok_u := dict_get_string(encrypt_dict, "U")
	if !ok_o || !ok_u {
		return {}, .Invalid_Encryption_Dict
	}

	switch sh.v {
	case 1:
		if sh.r != 2 || len(o_str.bytes) != 32 || len(u_str.bytes) != 32 {
			return {}, .Invalid_Encryption_Dict
		}
		sh.key_len_bytes = 5
		sh.stm_method = .RC4
		sh.str_method = .RC4
	case 2:
		if sh.r != 3 || len(o_str.bytes) != 32 || len(u_str.bytes) != 32 {
			return {}, .Invalid_Encryption_Dict
		}
		kbits := i64(40)
		if kl, ok_kl := dict_get_int(encrypt_dict, "Length"); ok_kl {
			kbits = kl
		}
		if kbits < 40 || kbits > 128 || kbits % 8 != 0 {
			return {}, .Invalid_Encryption_Dict
		}
		sh.key_len_bytes = int(kbits / 8)
		sh.stm_method = .RC4
		sh.str_method = .RC4
	case 4:
		if sh.r != 4 || len(o_str.bytes) != 32 || len(u_str.bytes) != 32 {
			return {}, .Invalid_Encryption_Dict
		}
		kbits := i64(128)
		if kl, ok_kl := dict_get_int(encrypt_dict, "Length"); ok_kl {
			kbits = kl
		}
		if kbits < 40 || kbits > 128 || kbits % 8 != 0 {
			return {}, .Invalid_Encryption_Dict
		}
		sh.key_len_bytes = int(kbits / 8)
		sh.stm_method = resolve_crypt_filter_method(encrypt_dict, "StmF", .RC4, doc) or_return
		sh.str_method = resolve_crypt_filter_method(encrypt_dict, "StrF", .RC4, doc) or_return
	case 5:
		if (sh.r != 5 && sh.r != 6) || len(o_str.bytes) < 48 || len(u_str.bytes) < 48 {
			return {}, .Invalid_Encryption_Dict
		}
		oe_str, ok_oe := dict_get_string(encrypt_dict, "OE")
		ue_str, ok_ue := dict_get_string(encrypt_dict, "UE")
		if !ok_oe || !ok_ue || len(oe_str.bytes) != 32 || len(ue_str.bytes) != 32 {
			return {}, .Invalid_Encryption_Dict
		}
		mem.copy(&sh.oe[0], raw_data(oe_str.bytes), 32)
		mem.copy(&sh.ue[0], raw_data(ue_str.bytes), 32)
		sh.has_oe = true
		sh.has_ue = true
		if perms_str, ok_perms := dict_get_string(encrypt_dict, "Perms"); ok_perms {
			if len(perms_str.bytes) != 16 {
				return {}, .Invalid_Encryption_Dict
			}
			mem.copy(&sh.perms[0], raw_data(perms_str.bytes), 16)
			sh.has_perms = true
		}
		sh.key_len_bytes = 32
		sh.stm_method = resolve_crypt_filter_method(encrypt_dict, "StmF", .AES_256, doc) or_return
		sh.str_method = resolve_crypt_filter_method(encrypt_dict, "StrF", .AES_256, doc) or_return
	case:
		return {}, .Unsupported_Encryption
	}

	sh.o_len = min(len(o_str.bytes), 48)
	sh.u_len = min(len(u_str.bytes), 48)
	mem.copy(&sh.o[0], raw_data(o_str.bytes), sh.o_len)
	mem.copy(&sh.u[0], raw_data(u_str.bytes), sh.u_len)

	return sh, .None
}

@(private)
resolve_raw_dict_obj :: proc(doc: ^Document, obj: Object) -> (d: Dict, owned: Object, ok: bool) {
	if dd, is_d := obj.(Dict); is_d {
		return dd, nil, true
	}
	if doc == nil {
		return {}, nil, false
	}
	if ref, is_r := obj.(Obj_Ref); is_r {
		entry, found, lerr := xref_lookup(doc, ref.num)
		if lerr != .None || !found || entry.kind != .In_Use || entry.gen != ref.gen {
			return {}, nil, false
		}
		raw_obj, perr := parse_indirect_object_at(&doc.src, entry.offset, ref.num, ref.gen, doc.opts.max_container_depth, doc.opts.max_tokens_per_obj, context.temp_allocator)
		if perr != .None {
			return {}, nil, false
		}
		if dd, is_d := raw_obj.(Dict); is_d {
			return dd, raw_obj, true
		}
		free_object(&raw_obj, context.temp_allocator)
	}
	return {}, nil, false
}

@(private)
resolve_crypt_filter_method :: proc(encrypt_dict: Dict, key: string, default_method: Crypt_Method, doc: ^Document = nil) -> (Crypt_Method, Error) {
	cf_name, has_cf_name := dict_get_name(encrypt_dict, key)
	if !has_cf_name {
		// Default is Identity (no encryption) per ISO 32000-1 §7.6.1 Table 20 when StmF/StrF is omitted.
		return .None, .None
	}
	if cf_name == "Identity" {
		return .None, .None
	}
	cf_raw, has_cf_raw := dict_get(encrypt_dict, "CF")
	if !has_cf_raw {
		return default_method, .None
	}
	cf_dict, cf_owned, has_cf_dict := resolve_raw_dict_obj(doc, cf_raw)
	if !has_cf_dict {
		return default_method, .None
	}
	defer if cf_owned != nil {
		free_object(&cf_owned, context.temp_allocator)
	}
	sub_raw, has_sub_raw := dict_get(cf_dict, cf_name)
	if !has_sub_raw {
		return .None, .Invalid_Encryption_Dict
	}
	sub, sub_owned, has_sub := resolve_raw_dict_obj(doc, sub_raw)
	if !has_sub {
		return .None, .Invalid_Encryption_Dict
	}
	defer if sub_owned != nil {
		free_object(&sub_owned, context.temp_allocator)
	}
	cfm, has_cfm := dict_get_name(sub, "CFM")
	if !has_cfm || cfm == "None" {
		return .None, .None
	}
	switch cfm {
	case "V2":
		return .RC4, .None
	case "AESV2":
		return .AES_128, .None
	case "AESV3":
		return .AES_256, .None
	case:
		return .None, .Unsupported_Encryption
	}
}

@(private)
pad_password_v1_4 :: proc(pw: []u8, out: ^[32]u8) {
	n := min(len(pw), 32)
	if n > 0 {
		mem.copy(&out[0], raw_data(pw), n)
	}
	if n < 32 {
		mem.copy(&out[n], &PDF_PASSWORD_PADDING[0], 32 - n)
	}
}

// ISO 32000-1 Algorithm 2: Compute encryption key (V=1..4, R=2..4).
compute_file_key_v1_4 :: proc(sh: ^Security_Handler, padded_pw: [32]u8, out_key: []u8) {
	ctx: md5.Context
	md5.init(&ctx)
	padded := padded_pw
	md5.update(&ctx, padded[:])
	md5.update(&ctx, sh.o[:32])
	p_u32 := u32(sh.p)
	p_le := [4]u8{
		u8(p_u32 & 0xFF),
		u8((p_u32 >> 8) & 0xFF),
		u8((p_u32 >> 16) & 0xFF),
		u8((p_u32 >> 24) & 0xFF),
	}
	md5.update(&ctx, p_le[:])
	if len(sh.id0) > 0 {
		md5.update(&ctx, sh.id0)
	}
	if sh.r >= 4 && !sh.encrypt_metadata {
		ff := [4]u8{0xFF, 0xFF, 0xFF, 0xFF}
		md5.update(&ctx, ff[:])
	}
	digest: [md5.DIGEST_SIZE]u8
	md5.final(&ctx, digest[:])

	klen := sh.key_len_bytes
	if sh.r >= 3 {
		for round := 0; round < 50; round += 1 {
			md5.init(&ctx)
			md5.update(&ctx, digest[:klen])
			md5.final(&ctx, digest[:])
		}
	}
	mem.copy(raw_data(out_key), &digest[0], klen)
}

@(private)
verify_user_padded_v1_4 :: proc(sh: ^Security_Handler, padded_pw: [32]u8, out_key: []u8) -> bool {
	key_buf: [16]u8
	compute_file_key_v1_4(sh, padded_pw, key_buf[:sh.key_len_bytes])

	if sh.r == 2 {
		u_calc: [32]u8
		pad := PDF_PASSWORD_PADDING
		rc4_crypt(key_buf[:sh.key_len_bytes], u_calc[:], pad[:])
		if crypto.compare_constant_time(u_calc[:], sh.u[:32]) == 1 {
			mem.copy(raw_data(out_key), &key_buf[0], sh.key_len_bytes)
			return true
		}
		return false
	}

	// R == 3 or R == 4 (Algorithm 5)
	ctx: md5.Context
	md5.init(&ctx)
	pad := PDF_PASSWORD_PADDING
	md5.update(&ctx, pad[:])
	if len(sh.id0) > 0 {
		md5.update(&ctx, sh.id0)
	}
	buf: [16]u8
	md5.final(&ctx, buf[:])

	rc4_crypt(key_buf[:sh.key_len_bytes], buf[:], buf[:])
	iter_key: [16]u8
	for i := 1; i <= 19; i += 1 {
		for j := 0; j < sh.key_len_bytes; j += 1 {
			iter_key[j] = key_buf[j] ~ u8(i)
		}
		rc4_crypt(iter_key[:sh.key_len_bytes], buf[:], buf[:])
	}
	if crypto.compare_constant_time(buf[:16], sh.u[:16]) == 1 {
		mem.copy(raw_data(out_key), &key_buf[0], sh.key_len_bytes)
		return true
	}
	return false
}

// ISO 32000-2 §7.6.4.3.3 Algorithm 2.B (Revision 6 key derivation).
compute_hash_r6 :: proc(password: []u8, salt: []u8, u_data: []u8) -> [32]u8 {
	pw := password[:min(len(password), 127)]

	// Step 1: initial K = SHA256(pw || salt || u_data)
	k: [64]u8
	k_len := 32
	{
		s256: sha2.Context_256
		sha2.init_256(&s256)
		sha2.update(&s256, pw)
		sha2.update(&s256, salt)
		if len(u_data) > 0 {
			sha2.update(&s256, u_data)
		}
		sha2.final(&s256, k[:32])
	}

	// Maximum unit length: 127 + 64 + 48 = 239; 64 * 239 = 15296 bytes.
	k1_buf: [64 * 239]u8
	e_buf:  [64 * 239]u8

	for round := 1; ; round += 1 {
		unit_len := len(pw) + k_len + len(u_data)
		total_len := unit_len * 64
		for rep := 0; rep < 64; rep += 1 {
			off := rep * unit_len
			if len(pw) > 0 {
				mem.copy(&k1_buf[off], raw_data(pw), len(pw))
				off += len(pw)
			}
			mem.copy(&k1_buf[off], &k[0], k_len)
			off += k_len
			if len(u_data) > 0 {
				mem.copy(&k1_buf[off], raw_data(u_data), len(u_data))
			}
		}

		// Encrypt K1 with AES-128-CBC using key=K[0:16], iv=K[16:32].
		_ = aes_cbc_encrypt_nopad(k[0:16], k[16:32], k1_buf[:total_len], e_buf[:total_len])

		// Sum first 16 bytes mod 3 (since 256 % 3 == 1, big-endian mod 3 == digit sum mod 3).
		sum: u32 = 0
		for i := 0; i < 16; i += 1 {
			sum += u32(e_buf[i])
		}
		switch sum % 3 {
		case 0:
			s256: sha2.Context_256
			sha2.init_256(&s256)
			sha2.update(&s256, e_buf[:total_len])
			sha2.final(&s256, k[:32])
			k_len = 32
		case 1:
			s384: sha2.Context_512
			sha2.init_384(&s384)
			sha2.update(&s384, e_buf[:total_len])
			sha2.final(&s384, k[:48])
			k_len = 48
		case 2:
			s512: sha2.Context_512
			sha2.init_512(&s512)
			sha2.update(&s512, e_buf[:total_len])
			sha2.final(&s512, k[:64])
			k_len = 64
		}

		last_byte := int(e_buf[total_len - 1])
		if round >= 64 && last_byte <= round - 32 {
			break
		}
	}

	out: [32]u8
	mem.copy(&out[0], &k[0], 32)
	crypto.zero_explicit(&k1_buf[0], len(k1_buf))
	crypto.zero_explicit(&e_buf[0], len(e_buf))
	crypto.zero_explicit(&k[0], len(k))
	return out
}

// crypt_authenticate validates user or owner password and populates sh.file_key.
crypt_authenticate :: proc(sh: ^Security_Handler, password: string) -> (ok: bool, err: Error) {
	if !sh.enabled {
		sh.authenticated = true
		return true, .None
	}
	pw_bytes := transmute([]u8)password

	if sh.v <= 4 {
		// Try user password first
		padded_user: [32]u8
		pad_password_v1_4(pw_bytes, &padded_user)
		if verify_user_padded_v1_4(sh, padded_user, sh.file_key[:]) {
			sh.authenticated = true
			return true, .None
		}

		// Try owner password (Algorithm 3 reversed)
		ctx: md5.Context
		md5.init(&ctx)
		md5.update(&ctx, padded_user[:])
		okey: [16]u8
		md5.final(&ctx, okey[:])
		if sh.r >= 3 {
			for round := 0; round < 50; round += 1 {
				md5.init(&ctx)
				md5.update(&ctx, okey[:sh.key_len_bytes])
				md5.final(&ctx, okey[:])
			}
		}

		recovered: [32]u8
		mem.copy(&recovered[0], &sh.o[0], 32)
		if sh.r == 2 {
			rc4_crypt(okey[:sh.key_len_bytes], recovered[:], recovered[:])
		} else {
			iter_key: [16]u8
			for i := 19; i >= 0; i -= 1 {
				for j := 0; j < sh.key_len_bytes; j += 1 {
					iter_key[j] = okey[j] ~ u8(i)
				}
				rc4_crypt(iter_key[:sh.key_len_bytes], recovered[:], recovered[:])
			}
		}

		if verify_user_padded_v1_4(sh, recovered, sh.file_key[:]) {
			sh.authenticated = true
			return true, .None
		}
		return false, .None
	}

	// V == 5 (R == 5 or R == 6)
	pw := pw_bytes[:min(len(pw_bytes), 127)]
	if sh.r == 5 {
		// User password check
		{
			s256: sha2.Context_256
			sha2.init_256(&s256)
			sha2.update(&s256, pw)
			sha2.update(&s256, sh.u[32:40])
			uhash: [32]u8
			sha2.final(&s256, uhash[:])
			if crypto.compare_constant_time(uhash[:], sh.u[:32]) == 1 {
				sha2.init_256(&s256)
				sha2.update(&s256, pw)
				sha2.update(&s256, sh.u[40:48])
				inter: [32]u8
				sha2.final(&s256, inter[:])
				zero_iv: [16]u8
				aes_cbc_decrypt_nopad(inter[:], zero_iv[:], sh.ue[:], sh.file_key[:]) or_return
				sh.authenticated = true
				return true, .None
			}
		}
		// Owner password check
		{
			s256: sha2.Context_256
			sha2.init_256(&s256)
			sha2.update(&s256, pw)
			sha2.update(&s256, sh.o[32:40])
			sha2.update(&s256, sh.u[:48])
			ohash: [32]u8
			sha2.final(&s256, ohash[:])
			if crypto.compare_constant_time(ohash[:], sh.o[:32]) == 1 {
				sha2.init_256(&s256)
				sha2.update(&s256, pw)
				sha2.update(&s256, sh.o[40:48])
				sha2.update(&s256, sh.u[:48])
				inter: [32]u8
				sha2.final(&s256, inter[:])
				zero_iv: [16]u8
				aes_cbc_decrypt_nopad(inter[:], zero_iv[:], sh.oe[:], sh.file_key[:]) or_return
				sh.authenticated = true
				return true, .None
			}
		}
		return false, .None
	}

	// R == 6 (Algorithm 2.A / 2.B)
	uhash := compute_hash_r6(pw, sh.u[32:40], nil)
	if crypto.compare_constant_time(uhash[:], sh.u[:32]) == 1 {
		inter := compute_hash_r6(pw, sh.u[40:48], nil)
		zero_iv: [16]u8
		aes_cbc_decrypt_nopad(inter[:], zero_iv[:], sh.ue[:], sh.file_key[:]) or_return
		if sh.has_perms && !verify_perms_r6(sh) {
			crypto.zero_explicit(&sh.file_key[0], 32)
			return false, .Decryption_Error
		}
		sh.authenticated = true
		return true, .None
	}

	ohash := compute_hash_r6(pw, sh.o[32:40], sh.u[:48])
	if crypto.compare_constant_time(ohash[:], sh.o[:32]) == 1 {
		inter := compute_hash_r6(pw, sh.o[40:48], sh.u[:48])
		zero_iv: [16]u8
		aes_cbc_decrypt_nopad(inter[:], zero_iv[:], sh.oe[:], sh.file_key[:]) or_return
		if sh.has_perms && !verify_perms_r6(sh) {
			crypto.zero_explicit(&sh.file_key[0], 32)
			return false, .Decryption_Error
		}
		sh.authenticated = true
		return true, .None
	}

	return false, .None
}

@(private)
verify_perms_r6 :: proc(sh: ^Security_Handler) -> bool {
	ctx: aes.Context_ECB
	aes.init_ecb(&ctx, sh.file_key[:32])
	defer aes.reset_ecb(&ctx)

	plain: [16]u8
	aes.decrypt_ecb(&ctx, plain[:], sh.perms[:])
	// Perms[9:12] == "adb", Perms[8] == 'T' or 'F', Perms[0:4] == le32(P)
	if plain[9] != 'a' || plain[10] != 'd' || plain[11] != 'b' {
		return false
	}
	meta_byte := u8('T') if sh.encrypt_metadata else u8('F')
	if plain[8] != meta_byte {
		return false
	}
	p_u32 := u32(sh.p)
	if plain[0] != u8(p_u32 & 0xFF) ||
	   plain[1] != u8((p_u32 >> 8) & 0xFF) ||
	   plain[2] != u8((p_u32 >> 16) & 0xFF) ||
	   plain[3] != u8((p_u32 >> 24) & 0xFF) {
		return false
	}
	return true
}

// ISO 32000-1 Algorithm 1: Compute per-object encryption key for V=1..4.
crypt_compute_object_key :: proc(
	sh: ^Security_Handler,
	obj_num: u32,
	gen_num: u16,
	is_aes: bool,
	out_key: ^[16]u8,
) -> []u8 {
	ctx: md5.Context
	md5.init(&ctx)
	md5.update(&ctx, sh.file_key[:sh.key_len_bytes])
	obj_le := [5]u8{
		u8(obj_num & 0xFF),
		u8((obj_num >> 8) & 0xFF),
		u8((obj_num >> 16) & 0xFF),
		u8(gen_num & 0xFF),
		u8((gen_num >> 8) & 0xFF),
	}
	md5.update(&ctx, obj_le[:])
	if is_aes {
		salt := [4]u8{0x73, 0x41, 0x6C, 0x54} // "sAlT"
		md5.update(&ctx, salt[:])
	}
	md5.final(&ctx, out_key[:])
	klen := min(sh.key_len_bytes + 5, 16)
	return out_key[:klen]
}

crypt_decrypt_bytes :: proc(
	sh: ^Security_Handler,
	obj_num: u32,
	gen_num: u16,
	method: Crypt_Method,
	data: []u8,
	allocator := context.allocator,
) -> ([]u8, Error) {
	if !sh.enabled || method == .None {
		if len(data) == 0 {
			return nil, .None
		}
		out, aerr := make([]u8, len(data), allocator)
		if aerr != nil {
			return nil, .Out_Of_Memory
		}
		mem.copy(raw_data(out), raw_data(data), len(data))
		return out, .None
	}
	if !sh.authenticated {
		return nil, .Auth_Failed
	}

	switch method {
	case .None:
		return nil, .None
	case .RC4:
		if len(data) == 0 {
			return nil, .None
		}
		key_buf: [16]u8
		obj_key := crypt_compute_object_key(sh, obj_num, gen_num, false, &key_buf)
		out, aerr := make([]u8, len(data), allocator)
		if aerr != nil {
			return nil, .Out_Of_Memory
		}
		rc4_crypt(obj_key, out, data)
		return out, .None
	case .AES_128:
		key_buf: [16]u8
		obj_key := crypt_compute_object_key(sh, obj_num, gen_num, true, &key_buf)
		return aes_cbc_decrypt_pkcs7(obj_key, data, allocator)
	case .AES_256:
		return aes_cbc_decrypt_pkcs7(sh.file_key[:32], data, allocator)
	}
	return nil, .Unsupported_Encryption
}

// crypt_decrypt_object_strings iteratively decrypts all Pdf_String values inside an object.
crypt_decrypt_object_strings :: proc(
	sh: ^Security_Handler,
	obj_num: u32,
	gen_num: u16,
	obj: ^Object,
	allocator := context.allocator,
) -> Error {
	if !sh.enabled || sh.str_method == .None {
		return .None
	}
	if !sh.authenticated {
		return .Auth_Failed
	}

	stack := make([dynamic]^Object, 0, 16, allocator)
	defer delete(stack)
	append(&stack, obj)

	for len(stack) > 0 {
		cur := pop(&stack)
		switch &v in cur^ {
		case Pdf_String:
			if len(v.bytes) > 0 {
				plain, err := crypt_decrypt_bytes(sh, obj_num, gen_num, sh.str_method, v.bytes, allocator)
				if err != .None {
					return err
				}
				delete(v.bytes, allocator)
				v.bytes = plain
			}
		case Array:
			for i := 0; i < len(v.items); i += 1 {
				append(&stack, &v.items[i])
			}
		case Dict:
			for i := 0; i < len(v.entries); i += 1 {
				append(&stack, &v.entries[i].value)
			}
		case Stream_Ref:
			for i := 0; i < len(v.dict.entries); i += 1 {
				append(&stack, &v.dict.entries[i].value)
			}
		case bool, i64, f64, Name, Obj_Ref:
		}
	}
	return .None
}
