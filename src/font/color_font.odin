package haydee_font

// OpenType Color Font support:
// - `COLR` v0 + `CPAL` layered vector glyphs
// - `sbix` PNG bitmap strikes (Apple Color Emoji)
// - `CBDT` / `CBLC` PNG bitmap strikes (Google Noto Color Emoji)

COLR_Layer :: struct {
	gid:            u16,
	use_foreground: bool,
	r, g, b, a:     f64,
}

Color_Bitmap_Glyph :: struct {
	png_data:  []u8,
	x_em:      f64,
	y_em:      f64,
	w_em:      f64,
	h_em:      f64,
	width_px:  int,
	height_px: int,
	ppem:      u16,
}

// Extracts COLR v0 layers + CPAL palette colors for `gid`. Returns true if `gid` has COLR layers.
sfnt_colr_layers :: proc(font: ^SFNT_Font, gid: u16, out_layers: ^[dynamic]COLR_Layer) -> bool {
	if font == nil || out_layers == nil {
		return false
	}
	colr := font.colr_data
	cpal := font.cpal_data
	if len(colr) < 14 || len(cpal) < 14 {
		return false
	}

	num_base, e1 := read_u16be(colr, 2)
	base_off_32, e2 := read_u32be(colr, 4)
	layer_off_32, e3 := read_u32be(colr, 8)
	num_layers_total, e4 := read_u16be(colr, 12)
	if e1 != .None || e2 != .None || e3 != .None || e4 != .None || num_base == 0 {
		return false
	}

	base_off := u64(base_off_32)
	layer_off := u64(layer_off_32)
	if base_off + u64(num_base) * 6 > u64(len(colr)) || layer_off + u64(num_layers_total) * 4 > u64(len(colr)) {
		return false
	}

	// Binary search BaseGlyphRecord (sorted by glyphID)
	lo, hi := 0, int(num_base) - 1
	found_first := u16(0)
	found_count := u16(0)
	found := false
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		rec_off := base_off + u64(mid) * 6
		rec_gid, _ := read_u16be(colr, rec_off)
		if rec_gid == gid {
			found_first, _ = read_u16be(colr, rec_off + 2)
			found_count, _ = read_u16be(colr, rec_off + 4)
			found = true
			break
		} else if rec_gid < gid {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	if !found || found_count == 0 {
		return false
	}
	if u64(found_first) + u64(found_count) > u64(num_layers_total) {
		return false
	}

	// Parse CPAL palette 0
	num_pal_entries, pe1 := read_u16be(cpal, 2)
	num_palettes, pe2 := read_u16be(cpal, 4)
	num_color_recs, pe3 := read_u16be(cpal, 6)
	color_recs_off_32, pe4 := read_u32be(cpal, 8)
	pal0_idx, pe5 := read_u16be(cpal, 12)
	if pe1 != .None || pe2 != .None || pe3 != .None || pe4 != .None || pe5 != .None || num_palettes == 0 {
		return false
	}
	color_recs_off := u64(color_recs_off_32)
	if color_recs_off + u64(num_color_recs) * 4 > u64(len(cpal)) {
		return false
	}

	clear(out_layers)
	for i in 0..<u64(found_count) {
		l_off := layer_off + (u64(found_first) + i) * 4
		lgid, _ := read_u16be(colr, l_off)
		pal_entry, _ := read_u16be(colr, l_off + 2)
		if pal_entry == 0xFFFF {
			append(out_layers, COLR_Layer{gid = lgid, use_foreground = true})
		} else if pal_entry < num_pal_entries {
			cidx := u64(pal0_idx) + u64(pal_entry)
			if cidx < u64(num_color_recs) {
				coff := uint(color_recs_off + cidx * 4)
				b := f64(cpal[coff + 0]) / 255.0
				g := f64(cpal[coff + 1]) / 255.0
				r := f64(cpal[coff + 2]) / 255.0
				a := f64(cpal[coff + 3]) / 255.0
				append(out_layers, COLR_Layer{gid = lgid, r = r, g = g, b = b, a = a})
			}
		}
	}
	return len(out_layers) > 0
}

// Extracts a PNG bitmap glyph from an Apple `sbix` table at the best strike for `target_ppem`.
sfnt_sbix_bitmap :: proc(font: ^SFNT_Font, gid: u16, target_ppem: f64) -> (bm: Color_Bitmap_Glyph, ok: bool) {
	if font == nil || len(font.sbix_data) < 8 || gid >= font.num_glyphs {
		return {}, false
	}
	sbix := font.sbix_data
	num_strikes, e1 := read_u32be(sbix, 4)
	if e1 != .None || num_strikes == 0 || 8 + u64(num_strikes) * 4 > u64(len(sbix)) {
		return {}, false
	}

	want := target_ppem if target_ppem > 0 else 32.0

	// Find best strike that has data for `gid`: smallest ppem >= want, else largest ppem.
	best_strike_off := u64(0)
	best_ppem := u16(0)
	best_start := u64(0)
	best_end := u64(0)
	found_ge := false

	for s in 0..<u64(num_strikes) {
		soff_32, e2 := read_u32be(sbix, 8 + s * 4)
		if e2 != .None {
			continue
		}
		soff := u64(soff_32)
		if soff + 4 + u64(font.num_glyphs + 1) * 4 > u64(len(sbix)) {
			continue
		}
		ppem, _ := read_u16be(sbix, soff)
		if ppem == 0 {
			continue
		}

		// Follow up to 4 'dupe' redirects to check if glyph has PNG data in this strike
		cur_gid := gid
		g_start, g_end := u64(0), u64(0)
		valid := false
		for _ in 0..<4 {
			o0, _ := read_u32be(sbix, soff + 4 + u64(cur_gid) * 4)
			o1, _ := read_u32be(sbix, soff + 4 + u64(cur_gid + 1) * 4)
			if u64(o1) <= u64(o0) + 8 {
				break
			}
			abs0 := soff + u64(o0)
			abs1 := soff + u64(o1)
			if abs1 > u64(len(sbix)) {
				break
			}
			tag := string(sbix[uint(abs0 + 4) : uint(abs0 + 8)])
			if tag == "dupe" && abs1 >= abs0 + 10 {
				dup_gid, _ := read_u16be(sbix, abs0 + 8)
				if dup_gid < font.num_glyphs && dup_gid != cur_gid {
					cur_gid = dup_gid
					continue
				}
				break
			}
			if tag == "png " {
				g_start = abs0
				g_end = abs1
				valid = true
			}
			break
		}
		if !valid {
			continue
		}

		is_ge := f64(ppem) >= want
		if !found_ge {
			if is_ge || ppem > best_ppem {
				best_strike_off = soff
				best_ppem = ppem
				best_start = g_start
				best_end = g_end
				found_ge = is_ge
			}
		} else if is_ge && ppem < best_ppem {
			best_strike_off = soff
			best_ppem = ppem
			best_start = g_start
			best_end = g_end
		}
	}

	if best_strike_off == 0 || best_end <= best_start + 8 {
		return {}, false
	}

	ox_u, _ := read_u16be(sbix, best_start)
	oy_u, _ := read_u16be(sbix, best_start + 2)
	ox := i16(ox_u)
	oy := i16(oy_u)
	png_data := sbix[uint(best_start + 8) : uint(best_end)]
	w_px, h_px, ok_dim := _png_ihdr_dims(png_data)
	if !ok_dim || w_px <= 0 || h_px <= 0 {
		return {}, false
	}

	inv_ppem := 1.0 / f64(best_ppem)
	return Color_Bitmap_Glyph{
		png_data  = png_data,
		x_em      = f64(ox) * inv_ppem,
		y_em      = f64(oy) * inv_ppem,
		w_em      = f64(w_px) * inv_ppem,
		h_em      = f64(h_px) * inv_ppem,
		width_px  = w_px,
		height_px = h_px,
		ppem      = best_ppem,
	}, true
}

// Extracts a PNG bitmap glyph from `CBLC` + `CBDT` tables at the best strike for `target_ppem`.
sfnt_cbdt_bitmap :: proc(font: ^SFNT_Font, gid: u16, target_ppem: f64) -> (bm: Color_Bitmap_Glyph, ok: bool) {
	if font == nil || len(font.cblc_data) < 8 || len(font.cbdt_data) < 4 {
		return {}, false
	}
	cblc := font.cblc_data
	cbdt := font.cbdt_data

	num_sizes, e1 := read_u32be(cblc, 4)
	if e1 != .None || num_sizes == 0 || 8 + u64(num_sizes) * 48 > u64(len(cblc)) {
		return {}, false
	}

	want := target_ppem if target_ppem > 0 else 32.0

	// Pick best BitmapSizeTable containing `gid`
	best_idx := -1
	best_ppem := u16(0)
	found_ge := false
	for i in 0..<int(num_sizes) {
		boff := u64(8 + i * 48)
		start_g, _ := read_u16be(cblc, boff + 40)
		end_g, _ := read_u16be(cblc, boff + 42)
		if gid < start_g || gid > end_g {
			continue
		}
		ppem_y := u16(cblc[uint(boff + 45)])
		if ppem_y == 0 {
			continue
		}
		is_ge := f64(ppem_y) >= want
		if best_idx < 0 {
			best_idx = i
			best_ppem = ppem_y
			found_ge = is_ge
		} else if !found_ge {
			if is_ge || ppem_y > best_ppem {
				best_idx = i
				best_ppem = ppem_y
				found_ge = is_ge
			}
		} else if is_ge && ppem_y < best_ppem {
			best_idx = i
			best_ppem = ppem_y
		}
	}
	if best_idx < 0 {
		return {}, false
	}

	boff := u64(8 + best_idx * 48)
	arr_off_32, _ := read_u32be(cblc, boff)
	num_subtables, _ := read_u32be(cblc, boff + 8)
	ppem_x := u16(cblc[uint(boff + 44)])
	ppem_y := u16(cblc[uint(boff + 45)])
	if ppem_x == 0 { ppem_x = ppem_y }

	arr_off := u64(arr_off_32)
	if arr_off + u64(num_subtables) * 8 > u64(len(cblc)) {
		return {}, false
	}

	// Find IndexSubTable covering `gid`
	sub_off := u64(0)
	first_g := u16(0)
	found_sub := false
	for j in 0..<u64(num_subtables) {
		eoff := arr_off + j * 8
		fg, _ := read_u16be(cblc, eoff)
		lg, _ := read_u16be(cblc, eoff + 2)
		if gid >= fg && gid <= lg {
			add_off, _ := read_u32be(cblc, eoff + 4)
			sub_off = arr_off + u64(add_off)
			first_g = fg
			found_sub = true
			break
		}
	}
	if !found_sub || sub_off + 8 > u64(len(cblc)) {
		return {}, false
	}

	idx_fmt, _ := read_u16be(cblc, sub_off)
	img_fmt, _ := read_u16be(cblc, sub_off + 2)
	img_data_off_32, _ := read_u32be(cblc, sub_off + 4)
	img_data_off := u64(img_data_off_32)

	// Only PNG image formats (17, 18, 19) are supported
	if img_fmt != 17 && img_fmt != 18 && img_fmt != 19 {
		return {}, false
	}

	rel_off := u64(0)
	rel_end := u64(0)
	has_sub_metrics := false
	sub_w, sub_h: int
	sub_bx, sub_by: int

	switch idx_fmt {
	case 1:
		pos := sub_off + 8 + u64(gid - first_g) * 4
		if pos + 8 > u64(len(cblc)) { return {}, false }
		o0, _ := read_u32be(cblc, pos)
		o1, _ := read_u32be(cblc, pos + 4)
		if o1 <= o0 { return {}, false }
		rel_off = u64(o0)
		rel_end = u64(o1)
	case 2:
		if sub_off + 20 > u64(len(cblc)) { return {}, false }
		img_sz, _ := read_u32be(cblc, sub_off + 8)
		if img_sz == 0 { return {}, false }
		sub_h = int(cblc[uint(sub_off + 12)])
		sub_w = int(cblc[uint(sub_off + 13)])
		sub_bx = int(i8(cblc[uint(sub_off + 14)]))
		sub_by = int(i8(cblc[uint(sub_off + 15)]))
		has_sub_metrics = true
		rel_off = u64(gid - first_g) * u64(img_sz)
		rel_end = rel_off + u64(img_sz)
	case 3:
		pos := sub_off + 8 + u64(gid - first_g) * 2
		if pos + 4 > u64(len(cblc)) { return {}, false }
		o0, _ := read_u16be(cblc, pos)
		o1, _ := read_u16be(cblc, pos + 2)
		if o1 <= o0 { return {}, false }
		rel_off = u64(o0)
		rel_end = u64(o1)
	case 4:
		if sub_off + 12 > u64(len(cblc)) { return {}, false }
		ng, _ := read_u32be(cblc, sub_off + 8)
		if sub_off + 12 + u64(ng + 1) * 4 > u64(len(cblc)) { return {}, false }
		for k in 0..<u64(ng) {
			p := sub_off + 12 + k * 4
			cg, _ := read_u16be(cblc, p)
			if cg == gid {
				o0, _ := read_u16be(cblc, p + 2)
				o1, _ := read_u16be(cblc, p + 6)
				if o1 <= o0 { return {}, false }
				rel_off = u64(o0)
				rel_end = u64(o1)
				break
			}
		}
		if rel_end <= rel_off { return {}, false }
	case 5:
		if sub_off + 24 > u64(len(cblc)) { return {}, false }
		img_sz, _ := read_u32be(cblc, sub_off + 8)
		sub_h = int(cblc[uint(sub_off + 12)])
		sub_w = int(cblc[uint(sub_off + 13)])
		sub_bx = int(i8(cblc[uint(sub_off + 14)]))
		sub_by = int(i8(cblc[uint(sub_off + 15)]))
		has_sub_metrics = true
		ng, _ := read_u32be(cblc, sub_off + 20)
		if img_sz == 0 || sub_off + 24 + u64(ng) * 2 > u64(len(cblc)) { return {}, false }
		// Binary search glyphIdArray
		lo, hi := 0, int(ng) - 1
		found_k := -1
		for lo <= hi {
			mid := lo + (hi - lo) / 2
			cg, _ := read_u16be(cblc, sub_off + 24 + u64(mid) * 2)
			if cg == gid {
				found_k = mid
				break
			} else if cg < gid {
				lo = mid + 1
			} else {
				hi = mid - 1
			}
		}
		if found_k < 0 { return {}, false }
		rel_off = u64(found_k) * u64(img_sz)
		rel_end = rel_off + u64(img_sz)
	case:
		return {}, false
	}

	abs_off := img_data_off + rel_off
	abs_end := img_data_off + rel_end
	if abs_end > u64(len(cbdt)) || abs_end <= abs_off + 4 {
		return {}, false
	}

	h_px, w_px, bx, by: int
	png_start: u64
	data_len: u32

	switch img_fmt {
	case 17: // SmallGlyphMetrics (5B) + dataLen (4B) + PNG
		if abs_off + 9 > abs_end { return {}, false }
		h_px = int(cbdt[uint(abs_off + 0)])
		w_px = int(cbdt[uint(abs_off + 1)])
		bx   = int(i8(cbdt[uint(abs_off + 2)]))
		by   = int(i8(cbdt[uint(abs_off + 3)]))
		data_len, _ = read_u32be(cbdt, abs_off + 5)
		png_start = abs_off + 9
	case 18: // BigGlyphMetrics (8B) + dataLen (4B) + PNG
		if abs_off + 12 > abs_end { return {}, false }
		h_px = int(cbdt[uint(abs_off + 0)])
		w_px = int(cbdt[uint(abs_off + 1)])
		bx   = int(i8(cbdt[uint(abs_off + 2)]))
		by   = int(i8(cbdt[uint(abs_off + 3)]))
		data_len, _ = read_u32be(cbdt, abs_off + 8)
		png_start = abs_off + 12
	case 19: // Metrics in CBLC + dataLen (4B) + PNG
		if !has_sub_metrics || abs_off + 4 > abs_end { return {}, false }
		h_px = sub_h
		w_px = sub_w
		bx   = sub_bx
		by   = sub_by
		data_len, _ = read_u32be(cbdt, abs_off)
		png_start = abs_off + 4
	}

	if png_start + u64(data_len) > abs_end || data_len < 24 || w_px <= 0 || h_px <= 0 {
		return {}, false
	}

	png_data := cbdt[uint(png_start) : uint(png_start + u64(data_len))]
	inv_x := 1.0 / f64(ppem_x)
	inv_y := 1.0 / f64(ppem_y)
	return Color_Bitmap_Glyph{
		png_data  = png_data,
		x_em      = f64(bx) * inv_x,
		y_em      = f64(by - h_px) * inv_y,
		w_em      = f64(w_px) * inv_x,
		h_em      = f64(h_px) * inv_y,
		width_px  = w_px,
		height_px = h_px,
		ppem      = ppem_y,
	}, true
}

@(private="file")
_png_ihdr_dims :: proc "contextless" (png_data: []u8) -> (w, h: int, ok: bool) {
	if len(png_data) < 24 {
		return 0, 0, false
	}
	if png_data[0] != 137 || png_data[1] != 80 || png_data[2] != 78 || png_data[3] != 71 {
		return 0, 0, false
	}
	w32, e1 := read_u32be(png_data, 16)
	h32, e2 := read_u32be(png_data, 20)
	if e1 != .None || e2 != .None {
		return 0, 0, false
	}
	return int(w32), int(h32), true
}
