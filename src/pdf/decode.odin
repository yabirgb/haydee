package haydee_pdf

import "core:compress"
import "core:compress/deflate"
import "core:mem"

// decode_stream_filters applies the stream's /Filter pipeline with strict max_output_bytes budget.
decode_stream_filters :: proc(
	raw: []u8,
	dict: Dict,
	max_output_bytes: i64,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	return decode_stream_filters_hint(raw, dict, max_output_bytes, -1, false, allocator)
}

@(private)
decode_stream_filters_hint :: proc(
	raw: []u8,
	dict: Dict,
	max_output_bytes: i64,
	size_hint: i64,
	exact_size: bool = false,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if max_output_bytes < 0 {
		return nil, .Budget_Exceeded
	}
	filter_obj, has_filter := dict_get(dict, "Filter")
	if !has_filter {
		// Copy raw bytes under budget.
		if i64(len(raw)) > max_output_bytes {
			return nil, .Budget_Exceeded
		}
		if len(raw) == 0 {
			return nil, .None
		}
		buf, aerr := make([]u8, len(raw), allocator)
		if aerr != nil {
			return nil, .Out_Of_Memory
		}
		mem.copy(raw_data(buf), raw_data(raw), len(raw))
		return buf, .None
	}

	// Collect filter names and optional DecodeParms dicts on stack for common case (<= 8 filters).
	stack_filters: [8]string
	stack_parms:   [8]Dict
	stack_has_p:   [8]bool
	dyn_filters:   [dynamic]string
	dyn_parms:     [dynamic]Dict
	dyn_has_p:     [dynamic]bool
	defer {
		if dyn_filters != nil { delete(dyn_filters) }
		if dyn_parms != nil { delete(dyn_parms) }
		if dyn_has_p != nil { delete(dyn_has_p) }
	}

	filters: []string
	parms:   []Dict
	has_parms_flag: []bool

	switch f in filter_obj {
	case Name:
		stack_filters[0] = string(f)
		if p_obj, ok_p := dict_get(dict, "DecodeParms"); ok_p {
			if pd, is_d := p_obj.(Dict); is_d {
				stack_parms[0] = pd
				stack_has_p[0] = true
			}
		}
		filters = stack_filters[:1]
		parms = stack_parms[:1]
		has_parms_flag = stack_has_p[:1]
	case Array:
		n_f := len(f.items)
		if n_f == 0 {
			if i64(len(raw)) > max_output_bytes {
				return nil, .Budget_Exceeded
			}
			if len(raw) == 0 {
				return nil, .None
			}
			buf, aerr := make([]u8, len(raw), allocator)
			if aerr != nil {
				return nil, .Out_Of_Memory
			}
			mem.copy(raw_data(buf), raw_data(raw), len(raw))
			return buf, .None
		}
		p_arr, has_parr := dict_get_array(dict, "DecodeParms")
		if n_f <= len(stack_filters) {
			for item, idx in f.items {
				nm, is_nm := item.(Name)
				if !is_nm {
					return nil, .Unsupported_Filter
				}
				stack_filters[idx] = string(nm)
				if has_parr && idx < len(p_arr.items) {
					if pd, is_d := p_arr.items[idx].(Dict); is_d {
						stack_parms[idx] = pd
						stack_has_p[idx] = true
					}
				}
			}
			filters = stack_filters[:n_f]
			parms = stack_parms[:n_f]
			has_parms_flag = stack_has_p[:n_f]
		} else {
			dyn_filters = make([dynamic]string, n_f, context.allocator)
			dyn_parms = make([dynamic]Dict, n_f, context.allocator)
			dyn_has_p = make([dynamic]bool, n_f, context.allocator)
			for item, idx in f.items {
				nm, is_nm := item.(Name)
				if !is_nm {
					return nil, .Unsupported_Filter
				}
				dyn_filters[idx] = string(nm)
				if has_parr && idx < len(p_arr.items) {
					if pd, is_d := p_arr.items[idx].(Dict); is_d {
						dyn_parms[idx] = pd
						dyn_has_p[idx] = true
					}
				}
			}
			filters = dyn_filters[:]
			parms = dyn_parms[:]
			has_parms_flag = dyn_has_p[:]
		}
	case bool, i64, f64, Pdf_String, Dict, Stream_Ref, Obj_Ref:
		return nil, .Unsupported_Filter
	}

	cur := raw
	cur_owned := false
	defer if cur_owned && len(cur) > 0 {
		delete(cur, allocator)
	}

	for fname, idx in filters {
		next: []u8
		next_err: Error
		switch fname {
		case "FlateDecode", "Fl":
			flate_hint := size_hint
			use_exact := exact_size && idx == 0 && len(filters) == 1 && !has_parms_flag[idx]
			if flate_hint <= 0 && idx == 0 && len(filters) == 1 && !has_parms_flag[idx] {
				if dl, ok_dl := dict_get_int(dict, "DL"); ok_dl && dl > 0 {
					flate_hint = dl
				}
			}
			next, next_err = decode_flate_hint(cur, max_output_bytes, flate_hint, use_exact, allocator)
			if next_err == .None && has_parms_flag[idx] {
				unpred, uerr := unapply_predictor(next, parms[idx], max_output_bytes, allocator)
				if len(next) > 0 {
					delete(next, allocator)
				}
				if uerr != .None {
					return nil, uerr
				}
				next = unpred
			}
		case "ASCIIHexDecode", "AHx":
			next, next_err = decode_ascii_hex(cur, max_output_bytes, allocator)
		case "ASCII85Decode", "A85":
			next, next_err = decode_ascii85(cur, max_output_bytes, allocator)
		case "Crypt":
			// Handled at decryption layer; pass through remaining bytes under budget.
			if i64(len(cur)) > max_output_bytes {
				next_err = .Budget_Exceeded
			} else if len(cur) > 0 {
				buf, aerr := make([]u8, len(cur), allocator)
				if aerr != nil {
					next_err = .Out_Of_Memory
				} else {
					mem.copy(raw_data(buf), raw_data(cur), len(cur))
					next = buf
				}
			}
		case:
			return nil, .Unsupported_Filter
		}

		if next_err != .None {
			return nil, next_err
		}
		if cur_owned && len(cur) > 0 {
			delete(cur, allocator)
		}
		cur = next
		cur_owned = true
	}

	res := cur
	cur_owned = false
	return res, .None
}

decode_flate :: proc(input: []u8, max_output_bytes: i64, allocator := context.allocator) -> ([]u8, Error) {
	return decode_flate_hint(input, max_output_bytes, -1, false, allocator)
}

@(private)
decode_flate_hint :: proc(input: []u8, max_output_bytes: i64, size_hint: i64, exact_size: bool = false, allocator := context.allocator) -> ([]u8, Error) {
	if max_output_bytes < 0 {
		return nil, .Budget_Exceeded
	}
	if len(input) == 0 {
		return nil, .Decompress_Error
	}
	cap_int := int(min(max_output_bytes, i64(max(int))))
	if cap_int == 0 {
		// Allow only 0-byte output
		dyn := make([dynamic]u8, 0, 0, allocator)
		err := deflate.decompress_zlib(&dyn, input, -1, compress.Options{max_output_size = 1}, allocator)
		if err != nil {
			delete(dyn)
			return nil, .Decompress_Error
		}
		if len(dyn) > 0 {
			delete(dyn)
			return nil, .Budget_Exceeded
		}
		delete(dyn)
		return nil, .None
	}

	prealloc := 0
	expected_param := -1
	if size_hint > 0 {
		if exact_size {
			if size_hint > max_output_bytes || size_hint > i64(cap_int) {
				return nil, .Budget_Exceeded
			}
			expected_param = int(size_hint)
			prealloc = expected_param
		} else {
			prealloc = int(min(size_hint, min(i64(cap_int), MAX_DECODED_BYTES)))
		}
	}
	dyn := make([dynamic]u8, 0, prealloc, allocator)
	opts := compress.Options{
		max_output_size = cap_int,
	}
	err := deflate.decompress_zlib(&dyn, input, expected_param, opts, allocator)
	if err != nil {
		if err == compress.General_Error.Checksum_Failed && len(dyn) > 0 {
			// Real-world PDFs frequently have corrupt Adler-32 trailers on valid DEFLATE streams.
		} else if len(input) > 2 && (input[0] & 0x0F) == 8 && ((u16(input[0]) << 8) | u16(input[1])) % 31 == 0 {
			// Fallback to raw DEFLATE (skips 2-byte zlib header and ignores corrupt Adler-32 / non-32K window).
			clear(&dyn)
			rerr := deflate.decompress_raw(&dyn, input[2:], expected_param, opts, allocator)
			if rerr != nil {
				delete(dyn)
				if rerr == compress.General_Error.Output_Too_Short {
					return nil, .Budget_Exceeded
				}
				return nil, .Decompress_Error
			}
		} else {
			delete(dyn)
			if err == compress.General_Error.Output_Too_Short {
				return nil, .Budget_Exceeded
			}
			return nil, .Decompress_Error
		}
	}
	if i64(len(dyn)) > max_output_bytes {
		delete(dyn)
		return nil, .Budget_Exceeded
	}
	if len(dyn) == 0 {
		delete(dyn)
		return nil, .None
	}
	return dyn[:], .None
}

// unapply_predictor reverses TIFF Predictor 2 and PNG Predictors 10..15 per ISO 32000-1 §7.4.4.4.
unapply_predictor :: proc(
	src: []u8,
	parms: Dict,
	max_output_bytes: i64,
	allocator := context.allocator,
) -> ([]u8, Error) {
	pred := i64(1)
	if p, ok := dict_get_int(parms, "Predictor"); ok {
		pred = p
	}
	if pred == 1 {
		if i64(len(src)) > max_output_bytes {
			return nil, .Budget_Exceeded
		}
		if len(src) == 0 {
			return nil, .None
		}
		dst, aerr := make([]u8, len(src), allocator)
		if aerr != nil {
			return nil, .Out_Of_Memory
		}
		mem.copy(raw_data(dst), raw_data(src), len(src))
		return dst, .None
	}

	colors := i64(1)
	if c, ok := dict_get_int(parms, "Colors"); ok {
		colors = c
	}
	bpc := i64(8)
	if b, ok := dict_get_int(parms, "BitsPerComponent"); ok {
		bpc = b
	}
	columns := i64(1)
	if col, ok := dict_get_int(parms, "Columns"); ok {
		columns = col
	}

	if colors < 1 || colors > 256 || columns < 1 {
		return nil, .Decompress_Error
	}
	if bpc != 1 && bpc != 2 && bpc != 4 && bpc != 8 && bpc != 16 {
		return nil, .Decompress_Error
	}

	bits_per_pixel, ok_bpp := checked_mul_i64(colors, bpc)
	if !ok_bpp {
		return nil, .Decompress_Error
	}
	total_bits, ok_tb := checked_mul_i64(bits_per_pixel, columns)
	if !ok_tb {
		return nil, .Decompress_Error
	}
	row_bytes_i64 := (total_bits + 7) / 8
	if row_bytes_i64 <= 0 || row_bytes_i64 > max_output_bytes {
		return nil, .Budget_Exceeded if row_bytes_i64 > max_output_bytes else .Decompress_Error
	}
	row_bytes := int(row_bytes_i64)
	bpp_bytes := int(max(i64(1), (bits_per_pixel + 7) / 8))

	if pred == 2 {
		// TIFF Predictor 2
		if len(src) == 0 {
			return nil, .None
		}
		if len(src) % row_bytes != 0 {
			return nil, .Decompress_Error
		}
		if i64(len(src)) > max_output_bytes {
			return nil, .Budget_Exceeded
		}
		dst, aerr := make([]u8, len(src), allocator)
		if aerr != nil {
			return nil, .Out_Of_Memory
		}
		mem.copy(raw_data(dst), raw_data(src), len(src))
		rows := len(src) / row_bytes
		col_bytes := int(colors)
		for r := 0; r < rows; r += 1 {
			row := dst[r*row_bytes : (r+1)*row_bytes]
			if bpc == 8 {
				for i := col_bytes; i < row_bytes; i += 1 {
					row[i] = row[i] + row[i - col_bytes]
				}
			} else if bpc == 16 {
				stride := col_bytes * 2
				for i := stride; i + 1 < row_bytes; i += 2 {
					cur_v := (u16(row[i]) << 8) | u16(row[i+1])
					prev_v := (u16(row[i-stride]) << 8) | u16(row[i-stride+1])
					sum_v := cur_v + prev_v
					row[i] = u8(sum_v >> 8)
					row[i+1] = u8(sum_v & 0xFF)
				}
			} else {
				// 1, 2, or 4 bpc sub-byte packing (big-endian bit order within byte)
				mask := u8((1 << u8(bpc)) - 1)
				ppb := 8 / int(bpc)
				total_samples := int(columns) * col_bytes
				prev := make([]u8, col_bytes, allocator)
				defer delete(prev, allocator)
				for s := 0; s < total_samples; s += 1 {
					byte_idx := s / ppb
					shift := u8(8 - int(bpc) * ((s % ppb) + 1))
					val := (row[byte_idx] >> shift) & mask
					c_idx := s % col_bytes
					out_v := (val + prev[c_idx]) & mask
					prev[c_idx] = out_v
					row[byte_idx] = (row[byte_idx] & ~(mask << shift)) | (out_v << shift)
				}
			}
		}
		return dst, .None
	}

	if pred >= 10 && pred <= 15 {
		if len(src) == 0 {
			return nil, .None
		}
		stride_in, ok_sin := checked_add_int(row_bytes, 1)
		if !ok_sin || len(src) % stride_in != 0 {
			return nil, .Decompress_Error
		}
		rows := len(src) / stride_in
		out_len_i64, ok_out := checked_mul_i64(i64(rows), row_bytes_i64)
		if !ok_out || out_len_i64 > max_output_bytes {
			return nil, .Budget_Exceeded
		}
		dst, aerr := make([]u8, int(out_len_i64), allocator)
		if aerr != nil {
			return nil, .Out_Of_Memory
		}

		for r := 0; r < rows; r += 1 {
			in_row := src[r*stride_in : (r+1)*stride_in]
			tag := in_row[0]
			payload := in_row[1:]
			out_row := dst[r*row_bytes : (r+1)*row_bytes]
			prev_row: []u8
			if r > 0 {
				prev_row = dst[(r-1)*row_bytes : r*row_bytes]
			}

			switch tag {
			case 0: // None
				mem.copy(raw_data(out_row), raw_data(payload), row_bytes)
			case 1: // Sub
				for x := 0; x < row_bytes; x += 1 {
					left := out_row[x - bpp_bytes] if x >= bpp_bytes else u8(0)
					out_row[x] = payload[x] + left
				}
			case 2: // Up
				for x := 0; x < row_bytes; x += 1 {
					up := prev_row[x] if r > 0 else u8(0)
					out_row[x] = payload[x] + up
				}
			case 3: // Average
				for x := 0; x < row_bytes; x += 1 {
					left := u16(out_row[x - bpp_bytes]) if x >= bpp_bytes else u16(0)
					up := u16(prev_row[x]) if r > 0 else u16(0)
					out_row[x] = payload[x] + u8((left + up) >> 1)
				}
			case 4: // Paeth
				for x := 0; x < row_bytes; x += 1 {
					a := int(out_row[x - bpp_bytes]) if x >= bpp_bytes else 0
					b := int(prev_row[x]) if r > 0 else 0
					c := int(prev_row[x - bpp_bytes]) if (r > 0 && x >= bpp_bytes) else 0
					p := a + b - c
					pa := abs(p - a)
					pb := abs(p - b)
					pc := abs(p - c)
					pr: int
					if pa <= pb && pa <= pc {
						pr = a
					} else if pb <= pc {
						pr = b
					} else {
						pr = c
					}
					out_row[x] = payload[x] + u8(pr)
				}
			case:
				delete(dst, allocator)
				return nil, .Decompress_Error
			}
		}
		return dst, .None
	}

	return nil, .Decompress_Error
}

decode_ascii_hex :: proc(src: []u8, max_output_bytes: i64, allocator := context.allocator) -> ([]u8, Error) {
	out := make([dynamic]u8, 0, min(len(src)/2 + 1, 1024), allocator)
	have_hi := false
	hi: u8 = 0
	for b in src {
		if b == '>' {
			if have_hi {
				if i64(len(out)) >= max_output_bytes {
					delete(out)
					return nil, .Budget_Exceeded
				}
				append(&out, hi << 4)
			}
			res := out[:]
			if len(res) == 0 {
				delete(out)
				res = nil
			}
			return res, .None
		}
		if is_pdf_whitespace(b) {
			continue
		}
		v, ok := hex_val(b)
		if !ok {
			delete(out)
			return nil, .Decompress_Error
		}
		if !have_hi {
			hi = v
			have_hi = true
		} else {
			if i64(len(out)) >= max_output_bytes {
				delete(out)
				return nil, .Budget_Exceeded
			}
			append(&out, (hi << 4) | v)
			have_hi = false
		}
	}
	// Tolerate missing '>' only if clean? ISO requires '>', return Decompress_Error if truncated or finish
	if have_hi {
		if i64(len(out)) >= max_output_bytes {
			delete(out)
			return nil, .Budget_Exceeded
		}
		append(&out, hi << 4)
	}
	res := out[:]
	if len(res) == 0 {
		delete(out)
		res = nil
	}
	return res, .None
}

decode_ascii85 :: proc(src: []u8, max_output_bytes: i64, allocator := context.allocator) -> ([]u8, Error) {
	out := make([dynamic]u8, 0, min(len(src), 1024), allocator)
	group: [5]u32
	g_len := 0

	i := 0
	for i < len(src) {
		b := src[i]
		i += 1
		if is_pdf_whitespace(b) {
			continue
		}
		if b == '~' {
			// Expect '>'
			if i < len(src) && src[i] == '>' {
				break
			}
			delete(out)
			return nil, .Decompress_Error
		}
		if b == 'z' {
			if g_len != 0 {
				delete(out)
				return nil, .Decompress_Error
			}
			if i64(len(out)) + 4 > max_output_bytes {
				delete(out)
				return nil, .Budget_Exceeded
			}
			append(&out, 0, 0, 0, 0)
			continue
		}
		if b < '!' || b > 'u' {
			delete(out)
			return nil, .Decompress_Error
		}
		group[g_len] = u32(b - '!')
		g_len += 1
		if g_len == 5 {
			val: u64 = 0
			for k := 0; k < 5; k += 1 {
				val = val * 85 + u64(group[k])
			}
			if val > 0xFFFFFFFF {
				delete(out)
				return nil, .Decompress_Error
			}
			if i64(len(out)) + 4 > max_output_bytes {
				delete(out)
				return nil, .Budget_Exceeded
			}
			v := u32(val)
			append(&out, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
			g_len = 0
		}
	}

	if g_len == 1 {
		delete(out)
		return nil, .Decompress_Error
	}
	if g_len > 1 {
		for k := g_len; k < 5; k += 1 {
			group[k] = 84
		}
		val: u64 = 0
		for k := 0; k < 5; k += 1 {
			val = val * 85 + u64(group[k])
		}
		if val > 0xFFFFFFFF {
			delete(out)
			return nil, .Decompress_Error
		}
		emit := g_len - 1
		if i64(len(out)) + i64(emit) > max_output_bytes {
			delete(out)
			return nil, .Budget_Exceeded
		}
		v := u32(val)
		for k := 0; k < emit; k += 1 {
			shift := u32(24 - k * 8)
			append(&out, u8((v >> shift) & 0xFF))
		}
	}

	res := out[:]
	if len(res) == 0 {
		delete(out)
		res = nil
	}
	return res, .None
}
