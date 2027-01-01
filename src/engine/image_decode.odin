package haydee_engine

import "base:runtime"
import "core:io"
import "core:math"
import "core:mem"
import common "../common"
import pdf "../pdf"
import codec "../codec"
import gfx "../gfx"
import ir "../ir"
import raster "../raster"

// ---------- Image XObject & Inline Image Decoding (incl. Giant Image Streaming) ----------

@(private)
image_sampler_fn :: proc(in_vals: []f64, out_vals: []f64, raw_ctx: rawptr) -> bool {
	ctx := (^Image_Sampler_Ctx)(raw_ctx)
	if ctx == nil || ctx.width <= 0 || ctx.height <= 0 || len(ctx.rgba_pixels) < ctx.width * ctx.height {
		return false
	}
	u := gfx.clamp01(in_vals[0])
	v := gfx.clamp01(in_vals[1])

	// PDF image space: (0, 1) is top-left (row 0), (1, 0) is bottom-right (row H-1)
	fx := u * f64(ctx.width) - 0.5
	fy := (1.0 - v) * f64(ctx.height) - 0.5

	if !ctx.interpolate || ctx.width == 1 || ctx.height == 1 {
		ix := clamp(int(math.floor(u * f64(ctx.width))), 0, ctx.width - 1)
		iy := clamp(int(math.floor((1.0 - v) * f64(ctx.height))), 0, ctx.height - 1)
		p := ctx.rgba_pixels[iy * ctx.width + ix]
		out_vals[0] = p.r
		out_vals[1] = p.g
		out_vals[2] = p.b
		return true
	}

	x0 := clamp(int(math.floor(fx)), 0, ctx.width - 1)
	y0 := clamp(int(math.floor(fy)), 0, ctx.height - 1)
	x1 := min(x0 + 1, ctx.width - 1)
	y1 := min(y0 + 1, ctx.height - 1)
	tx := clamp(fx - f64(x0), 0.0, 1.0)
	ty := clamp(fy - f64(y0), 0.0, 1.0)

	p00 := ctx.rgba_pixels[y0 * ctx.width + x0]
	p10 := ctx.rgba_pixels[y0 * ctx.width + x1]
	p01 := ctx.rgba_pixels[y1 * ctx.width + x0]
	p11 := ctx.rgba_pixels[y1 * ctx.width + x1]

	bilerp :: #force_inline proc "contextless" (a, b, c, d, tx, ty: f64) -> f64 {
		top := a + tx * (b - a)
		bot := c + tx * (d - c)
		return top + ty * (bot - top)
	}
	if ctx.has_alpha {
		a_i := bilerp(p00.a, p10.a, p01.a, p11.a, tx, ty)
		if a_i <= 1e-6 {
			out_vals[0] = 0
			out_vals[1] = 0
			out_vals[2] = 0
			return true
		}
		pr := bilerp(p00.r * p00.a, p10.r * p10.a, p01.r * p01.a, p11.r * p11.a, tx, ty)
		pg := bilerp(p00.g * p00.a, p10.g * p10.a, p01.g * p01.a, p11.g * p11.a, tx, ty)
		pb := bilerp(p00.b * p00.a, p10.b * p10.a, p01.b * p01.a, p11.b * p11.a, tx, ty)
		inv_a := 1.0 / a_i
		out_vals[0] = gfx.clamp01(pr * inv_a)
		out_vals[1] = gfx.clamp01(pg * inv_a)
		out_vals[2] = gfx.clamp01(pb * inv_a)
		return true
	}
	out_vals[0] = bilerp(p00.r, p10.r, p01.r, p11.r, tx, ty)
	out_vals[1] = bilerp(p00.g, p10.g, p01.g, p11.g, tx, ty)
	out_vals[2] = bilerp(p00.b, p10.b, p01.b, p11.b, tx, ty)
	return true
}

@(private)
image_alpha_sampler_fn :: proc(in_vals: []f64, out_vals: []f64, raw_ctx: rawptr) -> bool {
	ctx := (^Image_Sampler_Ctx)(raw_ctx)
	if ctx == nil || ctx.width <= 0 || ctx.height <= 0 || len(ctx.rgba_pixels) < ctx.width * ctx.height {
		return false
	}
	u := gfx.clamp01(in_vals[0])
	v := gfx.clamp01(in_vals[1])
	if !ctx.interpolate || ctx.width == 1 || ctx.height == 1 {
		ix := clamp(int(math.floor(u * f64(ctx.width))), 0, ctx.width - 1)
		iy := clamp(int(math.floor((1.0 - v) * f64(ctx.height))), 0, ctx.height - 1)
		a := ctx.rgba_pixels[iy * ctx.width + ix].a
		out_vals[0] = a
		out_vals[1] = a
		out_vals[2] = a
		return true
	}
	fx := u * f64(ctx.width) - 0.5
	fy := (1.0 - v) * f64(ctx.height) - 0.5
	x0 := clamp(int(math.floor(fx)), 0, ctx.width - 1)
	y0 := clamp(int(math.floor(fy)), 0, ctx.height - 1)
	x1 := min(x0 + 1, ctx.width - 1)
	y1 := min(y0 + 1, ctx.height - 1)
	tx := clamp(fx - f64(x0), 0.0, 1.0)
	ty := clamp(fy - f64(y0), 0.0, 1.0)
	a00 := ctx.rgba_pixels[y0 * ctx.width + x0].a
	a10 := ctx.rgba_pixels[y0 * ctx.width + x1].a
	a01 := ctx.rgba_pixels[y1 * ctx.width + x0].a
	a11 := ctx.rgba_pixels[y1 * ctx.width + x1].a
	top := a00 + tx * (a10 - a00)
	bot := a01 + tx * (a11 - a01)
	a := gfx.clamp01(top + ty * (bot - top))
	out_vals[0] = a
	out_vals[1] = a
	out_vals[2] = a
	return true
}

@(private)
unpack_sampled_pixel :: proc(row_bytes: []u8, n_comps, bpc, sx: int, out_norm: []f64, out_raw: []u32) {
	if bpc == 8 {
		base := sx * n_comps
		for j in 0..<n_comps {
			if base + j < len(row_bytes) {
				v := u32(row_bytes[base + j])
				out_raw[j] = v
				out_norm[j] = f64(v) / 255.0
			} else {
				out_raw[j] = 0
				out_norm[j] = 0.0
			}
		}
		return
	}
	if bpc == 16 {
		base := sx * n_comps * 2
		for j in 0..<n_comps {
			if base + j * 2 + 1 < len(row_bytes) {
				v := (u32(row_bytes[base + j * 2]) << 8) | u32(row_bytes[base + j * 2 + 1])
				out_raw[j] = v
				out_norm[j] = f64(v) / 65535.0
			} else {
				out_raw[j] = 0
				out_norm[j] = 0.0
			}
		}
		return
	}
	max_v := f64((u32(1) << uint(bpc)) - 1)
	bit_off := i64(sx) * i64(n_comps * bpc)
	for j in 0..<n_comps {
		b_pos := bit_off + i64(j * bpc)
		byte_idx := int(b_pos / 8)
		bit_idx := u8(b_pos % 8)
		br := Sample_Bit_Reader{data = row_bytes, byte_pos = byte_idx, bit_pos = bit_idx}
		v, ok := sample_read_bits(&br, bpc)
		if ok {
			out_raw[j] = v
			out_norm[j] = f64(v) / max_v
		} else {
			out_raw[j] = 0
			out_norm[j] = 0.0
		}
	}
}

@(private)
normalize_decoded_cs_and_decode :: proc(
	orig_cs: ^gfx.Color_Space,
	orig_dec: []f64,
	orig_comps: int,
	dec_comps: int,
	allocator: mem.Allocator,
) -> (cs: ^gfx.Color_Space, dec: []f64, owns_dec: bool) {
	if dec_comps == orig_comps && len(orig_dec) >= 2 * dec_comps {
		return orig_cs, orig_dec, false
	}
	out_dec := make([]f64, 2 * dec_comps, allocator)
	for j in 0..<dec_comps {
		out_dec[2 * j] = 0.0
		out_dec[2 * j + 1] = 1.0
	}
	eff_cs: ^gfx.Color_Space = &gfx.DEVICE_RGB_CS
	switch dec_comps {
	case 1: eff_cs = &gfx.DEVICE_GRAY_CS
	case 3: eff_cs = &gfx.DEVICE_RGB_CS
	case 4: eff_cs = &gfx.DEVICE_CMYK_CS
	}
	return eff_cs, out_dec, true
}

// Decodes any filter stages preceding the final image codec (e.g. [/FlateDecode /DCTDecode]).
@(private)
decode_pre_filter_stages :: proc(
	specs: []codec.Filter_Spec,
	src_bytes: []u8,
	allocator: mem.Allocator,
) -> (payload: []u8, owns_payload: bool, ok: bool) {
	if len(specs) <= 1 {
		return src_bytes, false, true
	}
	pre_max := clamp(len(src_bytes) * 16, 64 * 1024 * 1024, 256 * 1024 * 1024)
	pre_out, perr := codec.decode_pipeline(specs[:len(specs) - 1], src_bytes, pre_max, allocator)
	if perr != .None {
		return nil, false, false
	}
	return pre_out, true, true
}

@(private)
decode_image_to_sampler :: proc(
	eng: ^Engine_Context,
	dict: pdf.Dict,
	raw_inline: []u8,
	is_inline: bool,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	ctm: gfx.Matrix_2D,
	depth := 0,
	allow_default_cs := true,
) -> (sampler: ^Image_Sampler_Ctx, is_imagemask: bool, ok: bool) {
	if depth >= MAX_IMAGE_NEST_DEPTH {
		return nil, false, false
	}
	w64, ok_w := pdf.dict_get_int(dict, "Width")
	h64, ok_h := pdf.dict_get_int(dict, "Height")
	if !ok_w || !ok_h || w64 <= 0 || h64 <= 0 {
		return nil, false, false
	}

	im_mask, _ := pdf.dict_get_bool(dict, "ImageMask")
	is_imagemask = im_mask
	bpc := 1
	if im_mask {
		bpc = 1
	} else if bpc64, ok_b := pdf.dict_get_int(dict, "BitsPerComponent"); ok_b {
		bpc = int(bpc64)
	} else {
		bpc = 8
	}
	if bpc != 1 && bpc != 2 && bpc != 4 && bpc != 8 && bpc != 12 && bpc != 16 {
		return nil, false, false
	}

	cs: ^gfx.Color_Space = &gfx.DEVICE_GRAY_CS
	if !im_mask {
		if cs_obj, has_cs := pdf.dict_get(dict, "ColorSpace"); has_cs {
			resolved_cs, is_p, _ := resolve_color_space(eng, cs_obj, 0, allow_default = allow_default_cs, is_inline = is_inline)
			if !is_p && resolved_cs != nil {
				cs = resolved_cs
			}
		}
	}
	n_comps := 1 if im_mask else gfx.color_space_num_components(cs)
	if n_comps <= 0 || n_comps > gfx.MAX_COLOR_COMPONENTS {
		return nil, false, false
	}

	// Determine target sample size from CTM projection (keeping pattern images up to MAX_SAMPLED_IMG_DIM
	// and preserving higher-res /SMask or stream /Mask dimensions when present).
	in_pattern := len(eng.active_patterns) > 0
	proj_w := max(int(math.ceil(math.hypot(ctm.a, ctm.b))), 1)
	proj_h := max(int(math.ceil(math.hypot(ctm.c, ctm.d))), 1)
	proj_dst_w := MAX_SAMPLED_IMG_DIM if in_pattern else clamp(proj_w * 2, 1, MAX_SAMPLED_IMG_DIM)
	proj_dst_h := MAX_SAMPLED_IMG_DIM if in_pattern else clamp(proj_h * 2, 1, MAX_SAMPLED_IMG_DIM)

	has_alpha_img := false
	if !is_inline && !im_mask {
		if _, has_sm := pdf.dict_get(dict, "SMask"); has_sm {
			has_alpha_img = true
		} else if m_obj, has_m := pdf.dict_get(dict, "Mask"); has_m {
			if _, is_mr := m_obj.(pdf.Obj_Ref); is_mr {
				has_alpha_img = true
			} else if _, is_ms := m_obj.(pdf.Stream_Ref); is_ms {
				has_alpha_img = true
			}
		}
	}

	dst_w := proj_dst_w if has_alpha_img else int(min(w64, i64(proj_dst_w)))
	dst_h := proj_dst_h if has_alpha_img else int(min(h64, i64(proj_dst_h)))
	// For giant streaming images, box-filter directly to exact viewport projection (proj_w x proj_h):
	// higher quality than 2x nearest-neighbor AND 4x less RAM!
	giant_dst_w := int(min(w64, i64(clamp(proj_w, 1, MAX_SAMPLED_IMG_DIM))))
	giant_dst_h := int(min(h64, i64(clamp(proj_h, 1, MAX_SAMPLED_IMG_DIM))))

	if !is_inline && owner.num != 0 {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		def_cs_key := current_default_cs_key(eng)
		ckey := Image_Cache_Key{owner_key = ref_key, dst_w = dst_w, dst_h = dst_h, default_cs_key = def_cs_key}
		if cached, hit := eng.image_cache[ckey]; hit {
			return cached.samp, cached.is_mask, true
		}
		if eng.session_image_cache != nil {
			if cached, hit := eng.session_image_cache.entries[ckey]; hit {
				return cached.samp, cached.is_mask, true
			}
		}
		for a in eng.active_xobjects {
			if a.num == owner.num && a.gen == owner.gen {
				return nil, false, false
			}
		}
	}

	heap := runtime.heap_allocator()

	// Read optional /Decode array
	decode_arr := make([]f64, 2 * n_comps, heap)
	defer delete(decode_arr, heap)
	if im_mask {
		decode_arr[0], decode_arr[1] = 0.0, 1.0
	} else if cs.kind == .Indexed {
		max_idx := f64((u32(1) << uint(bpc)) - 1)
		decode_arr[0], decode_arr[1] = 0.0, max_idx
	} else {
		for j in 0..<n_comps {
			lo, hi := gfx.color_space_component_range(cs, j)
			decode_arr[2 * j] = lo
			decode_arr[2 * j + 1] = hi
		}
	}

	// Compute exact raw uncompressed size using u64 to safely handle > 2^31 gigapixel images
	bits_per_row, ov1 := pdf.checked_mul_u64(u64(w64), u64(n_comps * bpc))
	if !ov1 {
		return nil, false, false
	}
	row_bytes_u64 := (bits_per_row + 7) / 8
	total_raw_u64, ov2 := pdf.checked_mul_u64(row_bytes_u64, u64(h64))
	if !ov2 || row_bytes_u64 == 0 {
		return nil, false, false
	}

	specs, ok_specs := build_codec_filters_from_dict(eng.doc, dict, heap, owner_ref = owner)
	if !ok_specs {
		return nil, false, false
	}
	defer {
		cleanup_codec_filter_specs(specs, heap)
		delete(specs, heap)
	}

	// ISO 32000-1 Table 89: JPX ignores Decode except on stencil masks.
	jpx := len(specs) > 0 && specs[len(specs)-1].kind == .JPXDecode
	if dec_obj, has_dec := pdf.dict_get(dict, "Decode"); has_dec && (!jpx || im_mask) {
		if d_vals, ok_dv := parse_f64_array(eng.doc, dec_obj, 2 * n_comps, heap); ok_dv {
			if len(d_vals) >= 2 * n_comps {
				copy(decode_arr, d_vals[:2 * n_comps])
			}
			delete(d_vals, heap)
		}
	}

	_, soft_mask := pdf.dict_get(dict, "SMask")
	_, hard_mask := pdf.dict_get(dict, "Mask")
	// Giant image streaming downsampler (gigapixel.pdf): stream row-by-row or pre-decode to DCT downscale when > 16 MiB
	if !is_inline && total_raw_u64 > IMAGE_STREAM_THRESHOLD {
		// DCT giant image (including multi-filter e.g. [/FlateDecode /DCTDecode]): decode pre-filters then IDCT downscale
		if len(specs) >= 1 && specs[len(specs) - 1].kind == .DCTDecode {
			raw, rerr := pdf.read_stream_raw(eng.doc, stm, owner, heap)
			if rerr == .None {
				defer delete(raw, heap)
				dct_src, owns_dct_src, ok_pre := decode_pre_filter_stages(specs, raw, heap)
				defer if owns_dct_src { delete(dct_src, heap) }
				if ok_pre {
					denom := 8
					if w64 / 2 <= i64(giant_dst_w) && h64 / 2 <= i64(giant_dst_h) { denom = 2 }
					else if w64 / 4 <= i64(giant_dst_w) && h64 / 4 <= i64(giant_dst_h) { denom = 4 }
					dres, derr := codec.decode_dct_downscaled(dct_src, denom, 128 * 1024 * 1024, specs[len(specs) - 1].params.dct, heap)
					if derr == .None && dres.width > 0 && dres.height > 0 && dres.channels >= 1 && dres.channels <= gfx.MAX_COLOR_COMPONENTS {
						defer codec.dct_result_destroy(&dres)
						eff_cs, eff_dec, owns_eff := normalize_decoded_cs_and_decode(cs, decode_arr, n_comps, dres.channels, heap)
						defer if owns_eff { delete(eff_dec, heap) }
						return pack_decoded_bytes_to_sampler(eng, dres.width, dres.height, dres.channels, 8, dst_w, dst_h, dres.pixels, eff_cs, eff_dec, im_mask, dict, owner, ctm, depth)
					}
				}
			}
			return nil, false, false
		}

		// Streamable filter pipeline (Flate, double-Flate, RunLength, ASCII85, ASCIIHex, LZW, CCITT, or Unfiltered)
		all_streamable := true
		for sp in specs {
			if sp.kind == .DCTDecode || sp.kind == .JBIG2Decode || sp.kind == .JPXDecode {
				all_streamable = false
				break
			}
		}
		if all_streamable && !eng.doc.security.enabled {
			if row_bytes_u64 <= MAX_GIANT_ROW_BYTES && w64 <= i64(max(i32)) && h64 <= i64(max(i32)) {
				if samp, ok_s := stream_giant_image_rows(eng, stm, owner, int(w64), int(h64), giant_dst_w, giant_dst_h, n_comps, bpc, int(row_bytes_u64), specs, cs, decode_arr, im_mask, soft_mask || hard_mask, ctm, depth); ok_s {
					if owner.num != 0 {
						ref_key := (u64(owner.num) << 16) | u64(owner.gen)
						eng.image_cache[Image_Cache_Key{owner_key = ref_key, dst_w = dst_w, dst_h = dst_h, default_cs_key = current_default_cs_key(eng)}] = Cached_Image_Entry{samp = samp, is_mask = im_mask}
					}
					return samp, im_mask, true
				}
			}
			return nil, false, false
		}
	}

	// Normal image path (<= 16 MiB or compressed DCT/JBIG2/CCITT/JPX)
	if total_raw_u64 > 128 * 1024 * 1024 {
		return nil, false, false
	}
	max_buf := max(int(total_raw_u64), 64)

	decoded: []u8
	dec_w := int(w64)
	dec_h := int(h64)
	dec_bpc := bpc
	dec_comps := n_comps

	src_bytes := raw_inline
	owns_src := false
	if !is_inline {
		raw, rerr := pdf.read_stream_raw(eng.doc, stm, owner, heap)
		if rerr != .None {
			return nil, false, false
		}
		src_bytes = raw
		owns_src = true
	}
	defer if owns_src && len(src_bytes) > 0 {
		delete(src_bytes, heap)
	}

	// Handle terminal DCTDecode / JBIG2Decode / JPXDecode cleanly (including pre-filter stages like FlateDecode)
	if len(specs) >= 1 && (specs[len(specs) - 1].kind == .DCTDecode || specs[len(specs) - 1].kind == .JBIG2Decode || specs[len(specs) - 1].kind == .JPXDecode) {
		term_spec := specs[len(specs) - 1]
		term_src, owns_term_src, ok_pre := decode_pre_filter_stages(specs, src_bytes, heap)
		if !ok_pre {
			return nil, false, false
		}
		defer if owns_term_src { delete(term_src, heap) }

		#partial switch term_spec.kind {
		case .DCTDecode:
			dres, derr := codec.decode_dct(term_src, max_buf * 2, term_spec.params.dct, heap)
			if derr != .None || dres.width <= 0 || dres.height <= 0 || dres.channels < 1 || dres.channels > gfx.MAX_COLOR_COMPONENTS {
				return nil, false, false
			}
			defer codec.dct_result_destroy(&dres)
			eff_cs, eff_dec, owns_eff := normalize_decoded_cs_and_decode(cs, decode_arr, n_comps, dres.channels, heap)
			defer if owns_eff { delete(eff_dec, heap) }
			bpc_d := 16 if dres.depth > 8 else 8
			return pack_decoded_bytes_to_sampler(eng, dres.width, dres.height, dres.channels, bpc_d, dst_w, dst_h, dres.pixels, eff_cs, eff_dec, im_mask, dict, owner, ctm, depth)
		case .JBIG2Decode:
			jbmp, jerr := codec.decode_jbig2_bitmap(term_src, max_buf, term_spec.params.jbig2, heap)
			if jerr != .None || jbmp.width <= 0 || jbmp.height <= 0 {
				return nil, false, false
			}
			defer delete(jbmp.data, heap)
			return pack_decoded_bytes_to_sampler(eng, jbmp.width, jbmp.height, 1, 1, dst_w, dst_h, jbmp.data, cs, decode_arr, im_mask, dict, owner, ctm, depth)
		case .JPXDecode:
			// JP2 `pclr` palettes can expand 1-comp 4-bit indexed images into 3/4-comp 8-bit RGB/RGBA.
			jpx_budget := min(max(max_buf * 8, dec_w * dec_h * 4), 128 * 1024 * 1024)
			jres, jerr := codec.decode_jpx(term_src, jpx_budget, term_spec.params.jpx, heap)
			if jerr != .None || jres.width <= 0 || jres.height <= 0 || jres.channels < 1 || jres.channels > gfx.MAX_COLOR_COMPONENTS {
				return nil, false, false
			}
			defer delete(jres.pixels, heap)
			eff_cs, eff_dec, owns_eff := normalize_decoded_cs_and_decode(cs, decode_arr, n_comps, jres.channels, heap)
			defer if owns_eff { delete(eff_dec, heap) }
			return pack_decoded_bytes_to_sampler(eng, jres.width, jres.height, jres.channels, jres.depth, dst_w, dst_h, jres.pixels, eff_cs, eff_dec, im_mask, dict, owner, ctm, depth)
		}
	}

	dec_out, cerr := codec.decode_pipeline(specs, src_bytes, max_buf, heap)
	if cerr != .None {
		return nil, false, false
	}
	decoded = dec_out
	defer delete(decoded, heap)

	return pack_decoded_bytes_to_sampler(eng, dec_w, dec_h, dec_comps, dec_bpc, dst_w, dst_h, decoded, cs, decode_arr, im_mask, dict, owner, ctm, depth)
}

Giant_Row_Ctx :: struct {
	src_w, src_h:   int,
	dst_w, dst_h:   int,
	n_comps, bpc:   int,
	cs:             ^gfx.Color_Space,
	decode_arr:     []f64,
	im_mask:        bool,
	rgba_buf:       []gfx.RGBA_F64,
	next_dst_y:     int,
	px_norm:        [gfx.MAX_COLOR_COMPONENTS]f64,
	px_raw:         [gfx.MAX_COLOR_COMPONENTS]u32,
	// Streaming box-filter accumulators (O(dst_w) memory) for 8-bit DeviceRGB/DeviceGray downsampling
	use_box_rgb8:   bool,
	box_cur_dy:     int,
	box_rows_acc:   int,
	box_acc_r:      []u64,
	box_acc_g:      []u64,
	box_acc_b:      []u64,
	box_acc_cnt:    []u64,
}

@(private)
flush_giant_box_row :: proc(ctx: ^Giant_Row_Ctx) {
	if ctx.box_cur_dy < 0 || ctx.box_cur_dy >= ctx.dst_h || ctx.box_rows_acc <= 0 {
		return
	}
	base := ctx.box_cur_dy * ctx.dst_w
	inv255 := 1.0 / 255.0
	for dx in 0..<ctx.dst_w {
		cnt := ctx.box_acc_cnt[dx]
		if cnt > 0 {
			inv := inv255 / f64(cnt)
			ctx.rgba_buf[base + dx] = gfx.RGBA_F64{
				r = f64(ctx.box_acc_r[dx]) * inv,
				g = f64(ctx.box_acc_g[dx]) * inv,
				b = f64(ctx.box_acc_b[dx]) * inv,
				a = 1.0,
			}
		}
		ctx.box_acc_r[dx] = 0
		ctx.box_acc_g[dx] = 0
		ctx.box_acc_b[dx] = 0
		ctx.box_acc_cnt[dx] = 0
	}
	ctx.box_rows_acc = 0
}

@(private)
sample_giant_row_into_rgba :: proc(ctx: ^Giant_Row_Ctx, sy: int, row: []u8) {
	target_y := int((i64(sy) * i64(ctx.dst_h)) / i64(ctx.src_h))
	if ctx.use_box_rgb8 {
		if target_y < 0 || target_y >= ctx.dst_h {
			return
		}
		if ctx.box_cur_dy != target_y {
			flush_giant_box_row(ctx)
			ctx.box_cur_dy = target_y
		}
		rlen := len(row)
		if ctx.n_comps == 3 {
			for dx in 0..<ctx.dst_w {
				sx0 := int((i64(dx) * i64(ctx.src_w)) / i64(ctx.dst_w))
				sx1 := max(int((i64(dx + 1) * i64(ctx.src_w)) / i64(ctx.dst_w)), sx0 + 1)
				sr, sg, sb: u64 = 0, 0, 0
				cnt: u32 = 0
				bi := sx0 * 3
				end_bi := min(sx1 * 3, rlen - 2)
				for bi < end_bi {
					sr += u64(row[bi])
					sg += u64(row[bi + 1])
					sb += u64(row[bi + 2])
					bi += 3
					cnt += 1
				}
				ctx.box_acc_r[dx] += sr
				ctx.box_acc_g[dx] += sg
				ctx.box_acc_b[dx] += sb
				ctx.box_acc_cnt[dx] += u64(cnt)
			}
		} else {
			for dx in 0..<ctx.dst_w {
				sx0 := int((i64(dx) * i64(ctx.src_w)) / i64(ctx.dst_w))
				sx1 := max(int((i64(dx + 1) * i64(ctx.src_w)) / i64(ctx.dst_w)), sx0 + 1)
				sg: u64 = 0
				cnt: u32 = 0
				end_x := min(sx1, rlen)
				for sx in sx0..<end_x {
					sg += u64(row[sx])
					cnt += 1
				}
				ctx.box_acc_r[dx] += sg
				ctx.box_acc_g[dx] += sg
				ctx.box_acc_b[dx] += sg
				ctx.box_acc_cnt[dx] += u64(cnt)
			}
		}
		ctx.box_rows_acc += 1
		return
	}

	if target_y < ctx.next_dst_y {
		return
	}
	for target_y >= ctx.next_dst_y && ctx.next_dst_y < ctx.dst_h {
		for dx in 0..<ctx.dst_w {
			sx := int((i64(dx) * i64(ctx.src_w)) / i64(ctx.dst_w))
			unpack_sampled_pixel(row, ctx.n_comps, ctx.bpc, sx, ctx.px_norm[:ctx.n_comps], ctx.px_raw[:ctx.n_comps])
			col := convert_sample_to_rgba(ctx.cs, ctx.decode_arr, ctx.px_norm[:ctx.n_comps], ctx.n_comps, ctx.im_mask)
			ctx.rgba_buf[ctx.next_dst_y * ctx.dst_w + dx] = col
		}
		ctx.next_dst_y += 1
	}
}

@(private)
stream_giant_image_rows :: proc(
	eng: ^Engine_Context,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	src_w, src_h, dst_w, dst_h, n_comps, bpc, row_bytes: int,
	specs: []codec.Filter_Spec,
	cs: ^gfx.Color_Space,
	decode_arr: []f64,
	im_mask, masked: bool,
	ctm: gfx.Matrix_2D,
	depth: int,
) -> (^Image_Sampler_Ctx, bool) {
	if row_bytes <= 0 || row_bytes > MAX_GIANT_ROW_BYTES || src_w <= 0 || src_h <= 0 || dst_w <= 0 || dst_h <= 0 {
		return nil, false
	}
	length, lerr := pdf.resolve_stream_length(eng.doc, stm, owner)
	if lerr != .None || length <= 0 || stm.data_offset < 0 || stm.data_offset + length > eng.doc.src.size {
		return nil, false
	}

	has_flate := len(specs) == 1 && specs[0].kind == .FlateDecode
	has_pred := has_flate && specs[0].params.flate.predictor.predictor > 1
	if len(specs) == 0 && u64(length) < u64(row_bytes) {
		return nil, false
	}

	MAX_GIANT_DECODED_BYTES :: u64(16) * 1024 * 1024 * 1024
	tot_u64, ok_tot := pdf.checked_mul_u64(u64(row_bytes), u64(src_h))
	pred_extra := u64(src_h) if has_pred else 0
	if !ok_tot || tot_u64 > MAX_GIANT_DECODED_BYTES {
		tot_u64 = MAX_GIANT_DECODED_BYTES
	}
	cap_ceiling := min(MAX_GIANT_DECODED_BYTES, u64(max(int)))
	flate_cap := int(min(tot_u64 + pred_extra + 1024, cap_ceiling))
	pred_cap := int(min(tot_u64 + 1024, cap_ceiling))

	use_box := !masked && bpc == 8 && !im_mask && cs != nil &&
		((n_comps == 3 && cs.kind == .Device_RGB && decode_arr[0] == 0.0 && decode_arr[1] == 1.0 && decode_arr[2] == 0.0 && decode_arr[3] == 1.0 && decode_arr[4] == 0.0 && decode_arr[5] == 1.0) ||
		 (n_comps == 1 && cs.kind == .Device_Gray && decode_arr[0] == 0.0 && decode_arr[1] == 1.0))
	boxes: []u64
	if use_box { boxes = make([]u64, 4*dst_w, eng.allocator) }
	defer delete(boxes, eng.allocator)
	row_ctx := Giant_Row_Ctx{
		src_w = src_w, src_h = src_h, dst_w = dst_w, dst_h = dst_h,
		n_comps = n_comps, bpc = bpc, cs = cs, decode_arr = decode_arr,
		im_mask = im_mask, use_box_rgb8 = use_box, box_cur_dy = -1,
	}
	if use_box {
		row_ctx.box_acc_r, row_ctx.box_acc_g = boxes[:dst_w], boxes[dst_w:2*dst_w]
		row_ctx.box_acc_b, row_ctx.box_acc_cnt = boxes[2*dst_w:3*dst_w], boxes[3*dst_w:]
	}
	can_par_slice := eng.doc.src.kind == .Slice && stm.data_offset >= 0 && stm.data_offset + length <= i64(len(eng.doc.src.data))
	can_par_reader := eng.doc.src.kind == .Reader_At && eng.doc.src.reader_proc != nil && stm.data_offset >= 0 && stm.data_offset + length <= eng.doc.src.size
	if !masked && has_flate && length >= codec.DEFAULT_PARALLEL_FLATE_MIN_BYTES && (can_par_slice || can_par_reader) {
		pred := specs[0].params.flate.predictor
		if pred.predictor <= 1 {
			pred = codec.Predictor_Params{
				predictor          = 1,
				columns            = src_w,
				colors             = n_comps,
				bits_per_component = bpc,
			}
		}
		pred_row_bits, ok_prb := pdf.checked_mul_u64(u64(max(pred.columns, 0)), u64(max(pred.colors, 0) * max(pred.bits_per_component, 0)))
		pred_ok := ok_prb && pred.columns > 0 && pred.colors > 0 && pred.bits_per_component > 0 &&
			(pred.predictor == 1 || pred.predictor == 2 || (pred.predictor >= 10 && pred.predictor <= 15)) &&
			int((pred_row_bits + 7) / 8) == row_bytes
		if pred_ok {
			if rgba_buf, aerr := make([]gfx.RGBA_F64, dst_w * dst_h, eng.allocator); aerr == .None {
				row_ctx.rgba_buf = rgba_buf
				on_giant_row :: proc(raw_ctx: rawptr, row_index: int, row: []u8) -> codec.Error {
					ctx := (^Giant_Row_Ctx)(raw_ctx)
					if row_index < 0 || row_index >= ctx.src_h {
						return .None
					}
					sample_giant_row_into_rgba(ctx, row_index, row)
					return .None
				}
				par_params := codec.Parallel_Flate_Params{
					format    = .Zlib,
					predictor = pred,
				}
				pf_err: codec.Error
				if can_par_slice {
					compressed := eng.doc.src.data[stm.data_offset : stm.data_offset + length]
					_, pf_err = codec.decode_flate_parallel_rows(compressed, pred_cap, on_giant_row, &row_ctx, par_params, eng.allocator)
				} else {
					pdf_read_at_cb :: proc(raw_ctx: rawptr, offset: i64, dst: []u8) -> (int, bool) {
						s := (^pdf.Source)(raw_ctx)
						n, rerr := s.reader_proc(s.reader_ctx, offset, dst)
						return n, rerr == .None
					}
					_, pf_err = codec.decode_flate_parallel_rows_reader(pdf_read_at_cb, &eng.doc.src, stm.data_offset, int(length), pred_cap, on_giant_row, &row_ctx, par_params, eng.allocator)
				}
				if pf_err == .None {
					if use_box {
						flush_giant_box_row(&row_ctx)
					}
					append(&eng.owned_img_bufs, rgba_buf)
					samp, _ := new(Image_Sampler_Ctx, eng.arena_alloc)
					samp^ = Image_Sampler_Ctx{
						width       = dst_w,
						height      = dst_h,
						rgba_pixels = rgba_buf,
						has_alpha   = im_mask,
					}
					return samp, true
				}
				delete(rgba_buf, eng.allocator)
				row_ctx.next_dst_y, row_ctx.box_rows_acc, row_ctx.box_cur_dy = 0, 0, -1
				mem.zero_slice(boxes)
			}
		}
	}

	sw := Source_Slice_Window_Reader{src = &eng.doc.src, off = stm.data_offset, rem = length}
	raw_io := source_window_as_io_reader(&sw)

	Giant_Stage :: struct {
		cs:       codec.Codec_Stream,
		pred_cs:  codec.Codec_Stream,
		has_pred: bool,
		ahex:     codec.ASCII_Hex_Decoder,
		a85:      codec.ASCII_85_Decoder,
		rle:      codec.Run_Length_Decoder,
		lzw:      codec.LZW_Decoder,
		flate:    codec.Flate_Decoder,
		ccitt:    codec.CCITT_Decoder,
		pred:     codec.Predictor_Decoder,
	}

	heap := runtime.heap_allocator()
	stages := make([]Giant_Stage, len(specs), heap)
	n_init := 0
	defer {
		for idx := n_init - 1; idx >= 0; idx -= 1 {
			if stages[idx].has_pred {
				codec.codec_stream_destroy(&stages[idx].pred_cs)
			}
			codec.codec_stream_destroy(&stages[idx].cs)
		}
		delete(stages, heap)
	}

	active_io := raw_io
	for sp, si in specs {
		st := &stages[si]
		stage_cap := flate_cap
		pred_p := codec.Predictor_Params{}
		switch sp.kind {
		case .ASCIIHexDecode:
			if codec.ascii_hex_init(&st.ahex, active_io, stage_cap, sp.params.allow_missing_eod) != .None {
				return nil, false
			}
			st.cs = codec.ascii_hex_stream(&st.ahex)
		case .ASCII85Decode:
			if codec.ascii_85_init(&st.a85, active_io, stage_cap, sp.params.allow_missing_eod) != .None {
				return nil, false
			}
			st.cs = codec.ascii_85_stream(&st.a85)
		case .RunLengthDecode:
			if codec.run_length_init(&st.rle, active_io, stage_cap, sp.params.allow_missing_eod) != .None {
				return nil, false
			}
			st.cs = codec.run_length_stream(&st.rle)
		case .LZWDecode:
			if codec.lzw_init(&st.lzw, active_io, stage_cap, sp.params.lzw.early_change, sp.params.allow_missing_eod) != .None {
				return nil, false
			}
			st.cs = codec.lzw_stream(&st.lzw)
			pred_p = sp.params.lzw.predictor
		case .FlateDecode:
			if codec.flate_init(&st.flate, active_io, stage_cap, .Zlib, heap) != .None {
				return nil, false
			}
			st.cs = codec.flate_stream(&st.flate)
			pred_p = sp.params.flate.predictor
		case .CCITTFaxDecode:
			if codec.ccitt_init(&st.ccitt, active_io, stage_cap, sp.params.ccitt, heap) != .None {
				return nil, false
			}
			st.cs = codec.ccitt_stream(&st.ccitt)
		case .DCTDecode, .JBIG2Decode, .JPXDecode:
			return nil, false
		}
		n_init = si + 1
		active_io = codec.codec_stream_as_io_reader(&st.cs)
		if pred_p.predictor > 1 {
			if codec.predictor_init(&st.pred, active_io, pred_p, pred_cap, heap) != .None {
				return nil, false
			}
			st.pred_cs = codec.predictor_stream(&st.pred)
			st.has_pred = true
			active_io = codec.codec_stream_as_io_reader(&st.pred_cs)
		}
	}

	// Masks and Matte operate on original samples. Feed the regular
	// sampler one row at a time, retaining neither a full image nor a
	// second copy of the mask.
	if masked {
		samp, _, ok := pack_decoded_bytes_to_sampler(eng, src_w, src_h, n_comps, bpc,
			dst_w, dst_h, nil, cs, decode_arr, im_mask, stm.dict, owner, ctm, depth, &active_io)
		return samp, ok
	}

	row_buf := make([]u8, row_bytes, heap)
	defer delete(row_buf, heap)

	rgba_buf, aerr := make([]gfx.RGBA_F64, dst_w * dst_h, eng.allocator)
	if aerr != nil {
		return nil, false
	}

	row_ctx.rgba_buf = rgba_buf
	for sy in 0..<src_h {
		// Read one source row
		filled := 0
		for filled < row_bytes {
			rn, rerr := active_io.procedure(active_io.data, .Read, row_buf[filled:], 0, .Start)
			if rn > 0 {
				filled += int(rn)
			}
			if rerr != nil {
				break
			}
		}
		if filled < row_bytes {
			break
		}
		sample_giant_row_into_rgba(&row_ctx, sy, row_buf)
	}

	if use_box { flush_giant_box_row(&row_ctx) }
	append(&eng.owned_img_bufs, rgba_buf)
	samp, _ := new(Image_Sampler_Ctx, eng.arena_alloc)
	samp^ = Image_Sampler_Ctx{
		width       = dst_w,
		height      = dst_h,
		rgba_pixels = rgba_buf,
		has_alpha   = im_mask,
	}
	return samp, true
}

@(private)
convert_sample_to_rgba :: proc(
	cs: ^gfx.Color_Space,
	decode_arr: []f64,
	norm_comps: []f64,
	n_comps: int,
	im_mask: bool,
) -> gfx.RGBA_F64 {
	cv := gfx.Color_Value{count = u8(n_comps)}
	for j in 0..<n_comps {
		d0 := decode_arr[2 * j]
		d1 := decode_arr[2 * j + 1]
		cv.components[j] = d0 + norm_comps[j] * (d1 - d0)
	}
	if im_mask {
		// In PDF ImageMask: 0 paints (alpha=1), 1 does not paint (alpha=0) unless Decode=[1 0] flips it!
		paint_cov := 1.0 - gfx.clamp01(cv.components[0])
		return gfx.RGBA_F64{1, 1, 1, paint_cov}
	}
	if cs.kind == .Device_Gray {
		g := gfx.clamp01(cv.components[0])
		return gfx.RGBA_F64{g, g, g, 1.0}
	}
	if cs.kind == .Device_RGB && n_comps >= 3 {
		return gfx.RGBA_F64{gfx.clamp01(cv.components[0]), gfx.clamp01(cv.components[1]), gfx.clamp01(cv.components[2]), 1.0}
	}
	return gfx.color_to_srgb_rgba(cs, cv, 1.0)
}

@(private)
pack_decoded_bytes_to_sampler :: proc(
	eng: ^Engine_Context,
	w, h, n_comps, bpc, dst_w, dst_h: int,
	decoded: []u8,
	cs: ^gfx.Color_Space,
	decode_arr: []f64,
	im_mask: bool,
	dict: pdf.Dict,
	owner: pdf.Obj_Ref,
	ctm: gfx.Matrix_2D,
	depth: int,
	rows: ^io.Stream = nil,
) -> (sampler: ^Image_Sampler_Ctx, is_imagemask: bool, ok: bool) {
	if w <= 0 || h <= 0 || n_comps <= 0 || n_comps > gfx.MAX_COLOR_COMPONENTS || len(decode_arr) < 2 * n_comps {
		return nil, false, false
	}
	bits_row, ok1 := pdf.checked_mul_i64(i64(w), i64(n_comps * bpc))
	if !ok1 || bits_row <= 0 {
		return nil, false, false
	}
	row_bytes := int((bits_row + 7) / 8)

	pushed_owner := false
	if owner.num != 0 {
		append(&eng.active_xobjects, owner)
		pushed_owner = true
	}
	defer if pushed_owner {
		pop(&eng.active_xobjects)
	}

	heap := runtime.heap_allocator()

	// Optional color-key /Mask array (ONLY active when /SMask is absent per ISO §11.6.5.3 / smask_manda)
	_, has_smask := pdf.dict_get(dict, "SMask")
	mask_key: []int
	defer delete(mask_key, heap)
	mask_img_sampler: ^Image_Sampler_Ctx = nil
	has_color_key_mask := false

	if !has_smask && !im_mask {
		if m_obj, has_m := pdf.dict_get(dict, "Mask"); has_m {
			if m_arr, ok_ma := parse_int_array(eng.doc, m_obj, 2 * n_comps, heap); ok_ma {
				if len(m_arr) >= 2 * n_comps {
					mask_key = m_arr
					has_color_key_mask = true
				} else {
					delete(m_arr, heap)
				}
			} else if m_ref, is_mr := m_obj.(pdf.Obj_Ref); is_mr {
				if m_res, m_own, ok_mr := resolve_to_arena(eng, m_ref); ok_mr {
					if m_stm, is_ms := m_res.(pdf.Stream_Ref); is_ms {
						ms, _, ok_ms := decode_image_to_sampler(eng, m_stm.dict, nil, false, m_stm, m_own, ctm, depth + 1, allow_default_cs = false)
						if ok_ms {
							mask_img_sampler = ms
						}
					}
				}
			}
		}
	}

	// Optional /SMask soft mask + /Matte un-premultiplication (imagen_matte)
	smask_sampler: ^Image_Sampler_Ctx = nil
	matte_vals: []f64
	defer delete(matte_vals, heap)
	has_matte := false

	if has_smask && !im_mask {
		if sm_obj, ok_sm := pdf.dict_get(dict, "SMask"); ok_sm {
			if sm_res, sm_own, ok_sr := resolve_to_arena(eng, sm_obj); ok_sr {
				if sm_stm, is_sms := sm_res.(pdf.Stream_Ref); is_sms {
					if mt_obj, has_mt := pdf.dict_get(sm_stm.dict, "Matte"); has_mt {
						if mt_arr, ok_mt := parse_f64_array(eng.doc, mt_obj, n_comps, heap); ok_mt {
							if len(mt_arr) >= n_comps {
								matte_vals = mt_arr
								has_matte = true
							} else {
								delete(mt_arr, heap)
							}
						}
					}
					sm_samp, _, ok_ss := decode_image_to_sampler(eng, sm_stm.dict, nil, false, sm_stm, sm_own, ctm, depth + 1, allow_default_cs = false)
					if ok_ss {
						smask_sampler = sm_samp
					}
				}
			}
		}
	}

	eff_src_w := w
	eff_src_h := h
	if smask_sampler != nil {
		eff_src_w = max(eff_src_w, smask_sampler.width)
		eff_src_h = max(eff_src_h, smask_sampler.height)
	}
	if mask_img_sampler != nil {
		eff_src_w = max(eff_src_w, mask_img_sampler.width)
		eff_src_h = max(eff_src_h, mask_img_sampler.height)
	}
	out_w := clamp(dst_w, 1, eff_src_w)
	out_h := clamp(dst_h, 1, eff_src_h)

	rgba_buf, aerr := make([]gfx.RGBA_F64, out_w * out_h, eng.allocator)
	if aerr != nil {
		return nil, false, false
	}

	has_any_alpha := im_mask || has_color_key_mask || mask_img_sampler != nil || smask_sampler != nil
	px_norm: [gfx.MAX_COLOR_COMPONENTS]f64
	px_raw: [gfx.MAX_COLOR_COMPONENTS]u32

	// Fast path 1: 1-component 8-bit images (DeviceGray, Indexed, Separation, CalGray, ICCBased(1))
	// Precompute a 256-entry LUT so color/function evaluation runs 256 times instead of out_w*out_h times.
	use_lut1 := bpc == 8 && n_comps == 1 && !im_mask && !has_matte && !has_color_key_mask
	lut1: [256]gfx.RGBA_F64
	if use_lut1 {
		for v in 0..<256 {
			norm_v := [1]f64{f64(v) / 255.0}
			lut1[v] = convert_sample_to_rgba(cs, decode_arr, norm_v[:], 1, false)
		}
	}

	// Fast path 2: direct 8-bit DeviceRGB with default [0, 1] decode
	use_fast_rgb8 := bpc == 8 && n_comps == 3 && !im_mask && !has_matte && !has_color_key_mask &&
		cs != nil && cs.kind == .Device_RGB &&
		decode_arr[0] == 0.0 && decode_arr[1] == 1.0 &&
		decode_arr[2] == 0.0 && decode_arr[3] == 1.0 &&
		decode_arr[4] == 0.0 && decode_arr[5] == 1.0

	// Run-length cache for multi-component 8-bit images (CMYK, DeviceN/NChannel, ICCBased, CalRGB, Lab)
	has_prev_px := false
	prev_raw: [gfx.MAX_COLOR_COMPONENTS]u32
	prev_col: gfx.RGBA_F64

	row_buffer: []u8
	if rows != nil { row_buffer = make([]u8, row_bytes, heap) }
	defer delete(row_buffer, heap)
	current := -1
	for dy in 0..<out_h {
		sy := int((i64(dy) * i64(h)) / i64(out_h))
		row_slice: []u8
		if rows != nil {
			for current < sy {
				n, _ := io.read_full(rows^, row_buffer)
				if n != row_bytes {
					delete(rgba_buf, eng.allocator)
					return nil, false, false
				}
				current += 1
			}
			row_slice = row_buffer
		} else {
			row_off := sy * row_bytes
			if row_off >= len(decoded) { break }
			row_slice = decoded[row_off:min(row_off + row_bytes, len(decoded))]
		}
		dst_row_off := dy * out_w

		if use_lut1 && smask_sampler == nil && mask_img_sampler == nil {
			rlen := len(row_slice)
			for dx in 0..<out_w {
				sx := int((i64(dx) * i64(w)) / i64(out_w))
				col := lut1[row_slice[sx]] if sx < rlen else lut1[0]
				col.a = 1.0
				rgba_buf[dst_row_off + dx] = col
			}
			continue
		}

		if use_fast_rgb8 && smask_sampler == nil && mask_img_sampler == nil {
			rlen := len(row_slice)
			inv255 := 1.0 / 255.0
			for dx in 0..<out_w {
				sx := int((i64(dx) * i64(w)) / i64(out_w))
				bi := sx * 3
				if bi + 2 < rlen {
					rgba_buf[dst_row_off + dx] = gfx.RGBA_F64{
						r = f64(row_slice[bi]) * inv255,
						g = f64(row_slice[bi + 1]) * inv255,
						b = f64(row_slice[bi + 2]) * inv255,
						a = 1.0,
					}
				} else {
					rgba_buf[dst_row_off + dx] = gfx.RGBA_F64{0, 0, 0, 1}
				}
			}
			continue
		}

		for dx in 0..<out_w {
			sx := int((i64(dx) * i64(w)) / i64(out_w))
			if use_lut1 {
				rv := row_slice[sx] if sx < len(row_slice) else 0
				col := lut1[rv]
				if smask_sampler != nil {
					sm_x := clamp((dx * smask_sampler.width) / out_w, 0, smask_sampler.width - 1)
					sm_y := clamp((dy * smask_sampler.height) / out_h, 0, smask_sampler.height - 1)
					col.a = gfx.clamp01(smask_sampler.rgba_pixels[sm_y * smask_sampler.width + sm_x].r)
				} else if mask_img_sampler != nil {
					mx := clamp((dx * mask_img_sampler.width) / out_w, 0, mask_img_sampler.width - 1)
					my := clamp((dy * mask_img_sampler.height) / out_h, 0, mask_img_sampler.height - 1)
					col.a = mask_img_sampler.rgba_pixels[my * mask_img_sampler.width + mx].a
				} else {
					col.a = 1.0
				}
				rgba_buf[dst_row_off + dx] = col
				continue
			}

			unpack_sampled_pixel(row_slice, n_comps, bpc, sx, px_norm[:n_comps], px_raw[:n_comps])

			// Apply /Matte un-premultiplication before color conversion if present
			alpha := 1.0
			if smask_sampler != nil {
				sm_x := clamp((dx * smask_sampler.width) / out_w, 0, smask_sampler.width - 1)
				sm_y := clamp((dy * smask_sampler.height) / out_h, 0, smask_sampler.height - 1)
				sp := smask_sampler.rgba_pixels[sm_y * smask_sampler.width + sm_x]
				// SMask is DeviceGray: gray value IS alpha
				alpha = gfx.clamp01(sp.r)
				if has_matte && alpha > 1e-6 {
					unpremul: [gfx.MAX_COLOR_COMPONENTS]f64
					inv_a := 1.0 / alpha
					for j in 0..<n_comps {
						d0 := decode_arr[2 * j]
						d1 := decode_arr[2 * j + 1]
						c_pre := d0 + px_norm[j] * (d1 - d0)
						m_j := matte_vals[j]
						c_un := m_j + (c_pre - m_j) * inv_a
						unpremul[j] = clamp((c_un - d0) / (d1 - d0) if abs(d1 - d0) > 1e-12 else c_un, 0.0, 1.0)
					}
					col := convert_sample_to_rgba(cs, decode_arr, unpremul[:n_comps], n_comps, false)
					col.a = alpha
					rgba_buf[dst_row_off + dx] = col
					continue
				}
			} else if mask_img_sampler != nil {
				mx := clamp((dx * mask_img_sampler.width) / out_w, 0, mask_img_sampler.width - 1)
				my := clamp((dy * mask_img_sampler.height) / out_h, 0, mask_img_sampler.height - 1)
				alpha = mask_img_sampler.rgba_pixels[my * mask_img_sampler.width + mx].a
			} else if has_color_key_mask {
				all_in_key := true
				for j in 0..<n_comps {
					rv := int(px_raw[j])
					if rv < mask_key[2 * j] || rv > mask_key[2 * j + 1] {
						all_in_key = false
						break
					}
				}
				if all_in_key {
					alpha = 0.0
				}
			}

			same_as_prev := has_prev_px
			if same_as_prev {
				for j in 0..<n_comps {
					if px_raw[j] != prev_raw[j] {
						same_as_prev = false
						break
					}
				}
			}
			col: gfx.RGBA_F64
			if same_as_prev {
				col = prev_col
			} else {
				col = convert_sample_to_rgba(cs, decode_arr, px_norm[:n_comps], n_comps, im_mask)
				for j in 0..<n_comps {
					prev_raw[j] = px_raw[j]
				}
				prev_col = col
				has_prev_px = true
			}
			if !im_mask {
				col.a = alpha
			}
			rgba_buf[dst_row_off + dx] = col
		}
	}

	_, has_dict_smask := pdf.dict_get(dict, "SMask")
	_, has_dict_mask  := pdf.dict_get(dict, "Mask")
	has_own_mask := !im_mask && (has_dict_smask || has_dict_mask)
	interp, _ := pdf.dict_get_bool(dict, "Interpolate")
	def_cs_key := current_default_cs_key(eng)
	if owner.num != 0 && !im_mask && eng.session_image_cache != nil {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		ckey := Image_Cache_Key{owner_key = ref_key, dst_w = dst_w, dst_h = dst_h, default_cs_key = def_cs_key}
		if cached_samp, ok_sc := session_image_cache_put(eng.session_image_cache, ckey, out_w, out_h, rgba_buf, has_any_alpha, interp); ok_sc {
			cached_samp.has_own_mask = has_own_mask
			// Ownership of rgba_buf transferred to session_image_cache
			eng.image_cache[ckey] = Cached_Image_Entry{samp = cached_samp, is_mask = false}
			return cached_samp, false, true
		}
	}
	append(&eng.owned_img_bufs, rgba_buf)
	samp, _ := new(Image_Sampler_Ctx, eng.arena_alloc)
	samp^ = Image_Sampler_Ctx{
		width        = out_w,
		height       = out_h,
		rgba_pixels  = rgba_buf,
		has_alpha    = has_any_alpha,
		has_own_mask = has_own_mask,
		interpolate  = interp,
	}
	if owner.num != 0 {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		eng.image_cache[Image_Cache_Key{owner_key = ref_key, dst_w = dst_w, dst_h = dst_h, default_cs_key = def_cs_key}] = Cached_Image_Entry{samp = samp, is_mask = im_mask}
	}
	return samp, im_mask, true
}

@(private)
emit_image_commands :: proc(eng: ^Engine_Context, samp: ^Image_Sampler_Ctx, is_imagemask: bool) {
	if samp == nil {
		return
	}
	gs := gfx.gstate_current(&eng.gstate_stack)
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	unit_rect := eng.unit_rect_path
	m_ir := ir_to_common_mat(gs.ctm)
	box_ir := common.rect_transform(m_ir, common.Rect{0, 0, 1, 1})

	// Preserve tiled semantic IR image primitive when caller passed a tiled Display_Ledger
	if eng.tile_ledger != nil {
		if idx_img, err_i := ir.ledger_add_image_draw(eng.tile_ledger, ir.Image_Draw_Desc{
			image_id    = u32(eng.tile_ledger.image_count + 1),
			transform   = m_ir,
			src_rect    = common.Rect{0, 0, f64(samp.width), f64(samp.height)},
			interpolate = samp.interpolate,
		}); err_i == .None {
			_, _, _ = ir.ledger_add_primitive(eng.tile_ledger, .Image, box_ir, idx_img, ir.CLIP_NONE)
		}
	}

	if gs.alpha_fill <= 0.0 {
		return
	}
	// ISO 32000-1 §11.6.5.3: an image's own /SMask or /Mask overrides the graphics state /SMask.
	if !is_imagemask && samp.has_own_mask {
		if ef.raster_smask_id != 0 {
			emit_ir_smask_cmd(eng, .Clear_SMask)
			ef.raster_smask_id = 0
		}
	} else {
		ensure_smask_synced(eng)
	}
	gs = gfx.gstate_current(&eng.gstate_stack)
	ef = &eng.eng_frames[len(eng.eng_frames) - 1]
	semantic_sink_record_image(eng, gs)

	if is_imagemask {
		// Stencil mask inside isolated group preserves outer /SMask and supports Pattern fill!
		mask_sh, _ := new(raster.Shading_Desc, eng.arena_alloc)
		mask_sh^ = raster.Shading_Desc{
			shading_type = .Function,
			color_space  = &gfx.DEVICE_RGB_CS,
			fn           = image_alpha_sampler_fn,
			fn_ctx       = samp,
			domain_2d    = {0, 1, 0, 1},
			sh_matrix    = gfx.MATRIX_IDENTITY,
		}
		emit_ir_group_begin(eng, true, false, gs.alpha_fill, gs.blend_mode, box_ir)

		sm_lum := gfx.Soft_Mask{kind = .Luminosity, has_bc = true, bc = {0, 0, 0}}
		emit_ir_smask_cmd(eng, .Begin_SMask, sm_lum)
		emit_ir_shading_draw(eng, mask_sh, gs.ctm, 1.0, .Normal, false, unit_rect, .Non_Zero, true, true, gs.ctm, gs.flatness)
		emit_ir_smask_cmd(eng, .End_SMask)

		if ef.fill_is_pattern && ef.fill_shading_pat != nil {
			pat_ctm := gfx.matrix_multiply(ef.fill_pat_matrix, ef.fill_pat_base_ctm)
			emit_ir_shading_draw(eng, ef.fill_shading_pat, gs.ctm, 1.0, .Normal, gs.alpha_is_shape, unit_rect, .Non_Zero, true, true, pat_ctm, gs.flatness)
		} else if ef.fill_is_pattern && ef.fill_pattern != nil {
			c_pat := ef.fill_uncol_rgba
			c_pat.a = 1.0
			emit_ir_pattern_draw(eng, unit_rect, .Non_Zero, gs.ctm, gs.flatness, c_pat, .Normal, gs.alpha_is_shape, ef.fill_pattern, true, ef.fill_pat_base_ctm)
		} else {
			fill_c := gfx.gstate_resolve_fill_rgba(gs)
			fill_c.a = 1.0
			emit_ir_path_draw(eng, unit_rect, .Path_Fill, .Non_Zero, gs, gs.ctm, &fill_c)
		}
		emit_ir_group_end(eng)
		return
	}

	rgb_sh, _ := new(raster.Shading_Desc, eng.arena_alloc)
	rgb_sh^ = raster.Shading_Desc{
		shading_type    = .Function,
		color_space     = &gfx.DEVICE_RGB_CS,
		fn              = image_sampler_fn,
		fn_ctx          = samp,
		domain_2d       = {0, 1, 0, 1},
		sh_matrix       = gfx.MATRIX_IDENTITY,
		img_w           = samp.width,
		img_h           = samp.height,
		img_rgba_f64    = samp.rgba_pixels,
		img_rgba_u8     = samp.rgba_u8,
		img_has_alpha   = samp.has_alpha,
		img_interpolate = samp.interpolate,
	}

	emit_ir_shading_draw(eng, rgb_sh, gs.ctm, gs.alpha_fill, gs.blend_mode, false, unit_rect, .Non_Zero, true, true, gs.ctm, gs.flatness)
}

