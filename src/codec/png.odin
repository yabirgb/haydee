// Pure-Odin minimal PNG decoder for OpenType color bitmap glyphs (`sbix`, `CBDT`).
package haydee_codec

import "core:mem"

PNG_Image :: struct {
	width:  int,
	height: int,
	rgba:   []u8, // row-major top-down, 4 bytes per pixel (R, G, B, A)
}

@(private="file")
_PNG_SIG := [8]u8{137, 80, 78, 71, 13, 10, 26, 10}

@(private="file")
_png_u32be :: proc "contextless" (b: []u8, off: int) -> u32 {
	return (u32(b[off]) << 24) | (u32(b[off+1]) << 16) | (u32(b[off+2]) << 8) | u32(b[off+3])
}

@(private="file")
_png_u16be :: proc "contextless" (b: []u8, off: int) -> u16 {
	return (u16(b[off]) << 8) | u16(b[off+1])
}

@(private="file")
_png_samples_per_pixel :: proc "contextless" (color_type: u8) -> int {
	switch color_type {
	case 0: return 1 // Gray
	case 2: return 3 // RGB
	case 3: return 1 // Palette
	case 4: return 2 // Gray+Alpha
	case 6: return 4 // RGBA
	}
	return 0
}

// Decodes a PNG byte buffer into top-down RGBA8 pixels.
decode_png :: proc(
	data: []u8,
	max_pixels := 4096 * 4096,
	allocator := context.allocator,
) -> (img: PNG_Image, err: Error) {
	if max_pixels <= 0 {
		return {}, .Invalid_Options
	}
	if len(data) < 8 + 12 + 13 {
		return {}, .Truncated_Input
	}
	for i in 0..<8 {
		if data[i] != _PNG_SIG[i] {
			return {}, .Invalid_Data
		}
	}

	width, height: int
	bit_depth, color_type, compression, filter_method, interlace: u8
	has_ihdr := false
	has_iend := false

	plte: []u8
	trns: []u8
	idat := make([dynamic]u8, 0, min(len(data), 4096), allocator)
	defer delete(idat)

	pos := 8
	for pos + 12 <= len(data) {
		clen := int(_png_u32be(data, pos))
		ctype := string(data[pos + 4 : pos + 8])
		cstart := pos + 8
		if clen < 0 || cstart + clen + 4 > len(data) {
			return {}, .Truncated_Input
		}
		cdata := data[cstart : cstart + clen]
		pos = cstart + clen + 4

		switch ctype {
		case "IHDR":
			if has_ihdr || clen != 13 {
				return {}, .Invalid_Data
			}
			width         = int(_png_u32be(cdata, 0))
			height        = int(_png_u32be(cdata, 4))
			bit_depth     = cdata[8]
			color_type    = cdata[9]
			compression   = cdata[10]
			filter_method = cdata[11]
			interlace     = cdata[12]
			has_ihdr      = true
		case "PLTE":
			if clen == 0 || clen % 3 != 0 || clen > 256 * 3 {
				return {}, .Invalid_Data
			}
			plte = cdata
		case "tRNS":
			trns = cdata
		case "IDAT":
			if !has_ihdr {
				return {}, .Invalid_Data
			}
			if _, aerr := append(&idat, ..cdata); aerr != nil {
				return {}, .Allocation_Failed
			}
		case "IEND":
			has_iend = true
		}
		if has_iend {
			break
		}
	}

	if !has_ihdr || width <= 0 || height <= 0 || compression != 0 || filter_method != 0 {
		return {}, .Invalid_Data
	}
	if width > max_pixels / height {
		return {}, .Output_Budget_Exceeded
	}
	if interlace != 0 {
		// Adam7 interlaced PNGs are rare in sbix/CBDT; only non-interlaced is supported here.
		return {}, .Invalid_Options
	}
	spp := _png_samples_per_pixel(color_type)
	if spp == 0 {
		return {}, .Invalid_Data
	}
	switch color_type {
	case 0:
		if bit_depth != 1 && bit_depth != 2 && bit_depth != 4 && bit_depth != 8 && bit_depth != 16 {
			return {}, .Invalid_Data
		}
	case 3:
		if bit_depth != 1 && bit_depth != 2 && bit_depth != 4 && bit_depth != 8 || len(plte) == 0 {
			return {}, .Invalid_Data
		}
	case 2, 4, 6:
		if bit_depth != 8 && bit_depth != 16 {
			return {}, .Invalid_Data
		}
	}

	bits_per_pixel, ok_bpp := checked_mul_int(spp, int(bit_depth))
	bits_per_row, ok_bpr := checked_mul_int(width, bits_per_pixel)
	if !ok_bpp || !ok_bpr {
		return {}, .Output_Budget_Exceeded
	}
	padded_bits, ok_pad := checked_add_int(bits_per_row, 7)
	if !ok_pad {
		return {}, .Output_Budget_Exceeded
	}
	row_bytes := padded_bits / 8
	expected_raw, ok_exp := checked_mul_int(row_bytes, height)
	px_total, ok_px := checked_mul_int(width, height)
	out_bytes_len, ok_out := checked_mul_int(px_total, 4)
	if !ok_exp || !ok_px || !ok_out {
		return {}, .Output_Budget_Exceeded
	}

	flate_params := Flate_Params{
		format = .Zlib,
		predictor = Predictor_Params{
			predictor          = int(Predictor_Kind.PNG_Optimum),
			colors             = spp,
			bits_per_component = int(bit_depth),
			columns            = width,
		},
	}
	raw, ferr := decode_flate(idat[:], expected_raw, flate_params, allocator)
	if ferr != .None {
		return {}, ferr
	}
	defer delete(raw, allocator)
	if len(raw) < expected_raw {
		return {}, .Truncated_Input
	}

	out_bytes, aerr := mem.make_aligned([]u8, out_bytes_len, 16, allocator)
	if aerr != nil {
		return {}, .Allocation_Failed
	}

	_png_expand_to_rgba(raw, out_bytes, width, height, row_bytes, color_type, bit_depth, plte, trns)
	return PNG_Image{
		width  = width,
		height = height,
		rgba   = out_bytes,
	}, .None
}

@(private="file")
_png_expand_to_rgba :: proc "contextless" (
	raw: []u8,
	dst: []u8,
	width, height, row_bytes: int,
	color_type, bit_depth: u8,
	plte, trns: []u8,
) {
	num_pal := len(plte) / 3
	for y in 0..<height {
		srow := raw[y * row_bytes : (y + 1) * row_bytes]
		drow := dst[y * width * 4 : (y + 1) * width * 4]
		switch color_type {
		case 6: // RGBA
			if bit_depth == 8 {
				copy(drow, srow[:width * 4])
			} else { // 16-bit
				for x in 0..<width {
					drow[x*4 + 0] = srow[x*8 + 0]
					drow[x*4 + 1] = srow[x*8 + 2]
					drow[x*4 + 2] = srow[x*8 + 4]
					drow[x*4 + 3] = srow[x*8 + 6]
				}
			}
		case 2: // RGB
			has_key := len(trns) >= 6
			kr := _png_u16be(trns, 0) if has_key else 0
			kg := _png_u16be(trns, 2) if has_key else 0
			kb := _png_u16be(trns, 4) if has_key else 0
			if bit_depth == 8 {
				for x in 0..<width {
					r, g, b := srow[x*3 + 0], srow[x*3 + 1], srow[x*3 + 2]
					a := u8(255)
					if has_key && u16(r) == kr && u16(g) == kg && u16(b) == kb {
						a = 0
					}
					drow[x*4 + 0] = r
					drow[x*4 + 1] = g
					drow[x*4 + 2] = b
					drow[x*4 + 3] = a
				}
			} else {
				for x in 0..<width {
					r16 := _png_u16be(srow, x*6 + 0)
					g16 := _png_u16be(srow, x*6 + 2)
					b16 := _png_u16be(srow, x*6 + 4)
					a := u8(255)
					if has_key && r16 == kr && g16 == kg && b16 == kb {
						a = 0
					}
					drow[x*4 + 0] = u8(r16 >> 8)
					drow[x*4 + 1] = u8(g16 >> 8)
					drow[x*4 + 2] = u8(b16 >> 8)
					drow[x*4 + 3] = a
				}
			}
		case 4: // Gray + Alpha
			if bit_depth == 8 {
				for x in 0..<width {
					g, a := srow[x*2 + 0], srow[x*2 + 1]
					drow[x*4 + 0] = g
					drow[x*4 + 1] = g
					drow[x*4 + 2] = g
					drow[x*4 + 3] = a
				}
			} else {
				for x in 0..<width {
					g, a := srow[x*4 + 0], srow[x*4 + 2]
					drow[x*4 + 0] = g
					drow[x*4 + 1] = g
					drow[x*4 + 2] = g
					drow[x*4 + 3] = a
				}
			}
		case 0: // Gray
			has_key := len(trns) >= 2
			kgray := _png_u16be(trns, 0) if has_key else 0
			if bit_depth == 16 {
				for x in 0..<width {
					g16 := _png_u16be(srow, x*2)
					g := u8(g16 >> 8)
					a := u8(0) if (has_key && g16 == kgray) else u8(255)
					drow[x*4 + 0] = g
					drow[x*4 + 1] = g
					drow[x*4 + 2] = g
					drow[x*4 + 3] = a
				}
			} else {
				bd := int(bit_depth)
				mask := u8((1 << uint(bd)) - 1)
				max_v := u16(mask)
				for x in 0..<width {
					bit_idx := x * bd
					byte_val := srow[bit_idx >> 3]
					shift := uint(8 - bd - (bit_idx & 7))
					v := (byte_val >> shift) & mask
					g := u8((u16(v) * 255) / max_v)
					a := u8(0) if (has_key && u16(v) == kgray) else u8(255)
					drow[x*4 + 0] = g
					drow[x*4 + 1] = g
					drow[x*4 + 2] = g
					drow[x*4 + 3] = a
				}
			}
		case 3: // Indexed
			bd := int(bit_depth)
			mask := u8((1 << uint(bd)) - 1)
			for x in 0..<width {
				bit_idx := x * bd
				byte_val := srow[bit_idx >> 3]
				shift := uint(8 - bd - (bit_idx & 7))
				idx := int((byte_val >> shift) & mask)
				if idx < num_pal {
					drow[x*4 + 0] = plte[idx*3 + 0]
					drow[x*4 + 1] = plte[idx*3 + 1]
					drow[x*4 + 2] = plte[idx*3 + 2]
					drow[x*4 + 3] = trns[idx] if idx < len(trns) else 255
				} else {
					drow[x*4 + 0] = 0
					drow[x*4 + 1] = 0
					drow[x*4 + 2] = 0
					drow[x*4 + 3] = 0
				}
			}
		}
	}
}
