package haydee_gfx

import "base:intrinsics"
import "core:math"
import "core:mem"

MAX_ICC_TAGS         :: 4096
MAX_ICC_CURVE_POINTS :: 65536
MAX_ICC_CLUT_SAMPLES :: 16_777_216
MAX_ICC_CHANNELS     :: 16

ICC_Color_Space :: enum u8 {
	Unknown,
	Gray,
	RGB,
	CMYK,
	Lab,
	XYZ,
}

ICC_PCS :: enum u8 {
	Unknown,
	XYZ,
	Lab,
}

ICC_Error :: enum u8 {
	None,
	Too_Short,
	Bad_Magic,
	Bad_Tag_Table,
	Truncated_Tag,
	Unsupported_Profile,
	Overflow_Data,
	Alloc_Failed,
}

ICC_Curve_Kind :: enum u8 {
	Identity,
	Gamma,
	Table,
	Parametric,
}

ICC_Curve :: struct {
	kind:       ICC_Curve_Kind,
	gamma:      f64,
	table:      []f64, // normalized [0, 1]
	para_type:  u16,
	para:       [7]f64,
}

ICC_LUT :: struct {
	valid:          bool,
	is_v4_mab:      bool,
	is_16bit_pcs:   bool,
	n_in:           int,
	n_out:          int,
	grid:           [MAX_ICC_CHANNELS]int,
	has_matrix:     bool,
	mat:            [12]f64, // 3x3 + 3 bias (bias=0 for mft1/mft2)
	in_curves:      [MAX_ICC_CHANNELS]ICC_Curve,  // A curves (mAB) or input tables (mft1/2)
	m_curves:       [MAX_ICC_CHANNELS]ICC_Curve,  // M curves (mAB)
	out_curves:     [MAX_ICC_CHANNELS]ICC_Curve,  // B curves (mAB) or output tables (mft1/2)
	clut:           []f64, // flattened normalized [0, 1]
}

ICC_Transform_Kind :: enum u8 {
	None,
	Gray_TRC,
	RGB_Matrix_TRC,
	LUT,
}

ICC_Profile :: struct {
	valid:          bool,
	version_major:  u8,
	version_minor:  u8,
	color_space:    ICC_Color_Space,
	pcs:            ICC_PCS,
	n_components:   int,
	illuminant:     [3]f64,
	transform_kind: ICC_Transform_Kind,

	// Matrix/TRC data
	r_xyz:          [3]f64,
	g_xyz:          [3]f64,
	b_xyz:          [3]f64,
	trc_r:          ICC_Curve,
	trc_g:          ICC_Curve,
	trc_b:          ICC_Curve,
	trc_k:          ICC_Curve,

	// LUT data (mft1/mft2/mAB)
	lut:            ICC_LUT,
	allocator:      mem.Allocator,
}

@(private)
icc_tag_sig :: #force_inline proc "contextless" (a, b, c, d: u8) -> u32 {
	return (u32(a) << 24) | (u32(b) << 16) | (u32(c) << 8) | u32(d)
}

@(private)
icc_read_u16_be :: #force_inline proc "contextless" (data: []u8, off: int) -> u16 {
	return (u16(data[off]) << 8) | u16(data[off + 1])
}

@(private)
icc_read_u32_be :: #force_inline proc "contextless" (data: []u8, off: int) -> u32 {
	return (u32(data[off]) << 24) | (u32(data[off + 1]) << 16) | (u32(data[off + 2]) << 8) | u32(data[off + 3])
}

@(private)
icc_read_i32_be :: #force_inline proc "contextless" (data: []u8, off: int) -> i32 {
	return i32(icc_read_u32_be(data, off))
}

@(private)
icc_read_s15fixed16_be :: #force_inline proc "contextless" (data: []u8, off: int) -> f64 {
	return f64(icc_read_i32_be(data, off)) / 65536.0
}

@(private)
icc_curve_destroy :: proc(c: ^ICC_Curve, alloc: mem.Allocator) {
	if c != nil && len(c.table) > 0 {
		delete(c.table, alloc)
	}
	if c != nil {
		c^ = {}
	}
}

@(private)
icc_lut_destroy :: proc(l: ^ICC_LUT, alloc: mem.Allocator) {
	if l == nil {
		return
	}
	for i in 0..<MAX_ICC_CHANNELS {
		icc_curve_destroy(&l.in_curves[i], alloc)
		icc_curve_destroy(&l.m_curves[i], alloc)
		icc_curve_destroy(&l.out_curves[i], alloc)
	}
	if len(l.clut) > 0 {
		delete(l.clut, alloc)
	}
	l^ = {}
}

icc_profile_destroy :: proc(p: ^ICC_Profile) {
	if p == nil {
		return
	}
	alloc := p.allocator
	icc_curve_destroy(&p.trc_r, alloc)
	icc_curve_destroy(&p.trc_g, alloc)
	icc_curve_destroy(&p.trc_b, alloc)
	icc_curve_destroy(&p.trc_k, alloc)
	icc_lut_destroy(&p.lut, alloc)
	p^ = {}
}

@(private)
icc_eval_curve :: proc(c: ^ICC_Curve, x_in: f64) -> f64 {
	x := clamp01(x_in)
	switch c.kind {
	case .Identity:
		return x
	case .Gamma:
		if c.gamma <= 0.0 || !is_finite_f64(c.gamma) {
			return x
		}
		return math.pow(x, c.gamma) if x > 0.0 else 0.0
	case .Table:
		n := len(c.table)
		if n == 0 {
			return x
		}
		if n == 1 {
			return c.table[0]
		}
		pos := x * f64(n - 1)
		i0 := clamp(int(math.floor(pos)), 0, n - 2)
		frac := pos - f64(i0)
		return clamp01(c.table[i0] + frac * (c.table[i0 + 1] - c.table[i0]))
	case .Parametric:
		g := c.para[0]
		a := c.para[1]
		b := c.para[2]
		cc := c.para[3]
		d := c.para[4]
		e := c.para[5]
		f := c.para[6]
		switch c.para_type {
		case 0:
			return clamp01(math.pow(x, g) if x > 0.0 else 0.0)
		case 1:
			if x >= (-b / a if abs(a) > 1e-12 else 0.0) {
				v := a * x + b
				return clamp01(math.pow(v, g) if v > 0.0 else 0.0)
			}
			return 0.0
		case 2:
			if x >= (-b / a if abs(a) > 1e-12 else 0.0) {
				v := a * x + b
				return clamp01((math.pow(v, g) if v > 0.0 else 0.0) + cc)
			}
			return clamp01(cc)
		case 3:
			if x >= d {
				v := a * x + b
				return clamp01(math.pow(v, g) if v > 0.0 else 0.0)
			}
			return clamp01(cc * x)
		case 4:
			if x >= d {
				v := a * x + b
				return clamp01((math.pow(v, g) if v > 0.0 else 0.0) + e)
			}
			return clamp01(cc * x + f)
		}
	}
	return x
}

@(private)
icc_parse_curve_tag :: proc(data: []u8, alloc: mem.Allocator) -> (c: ICC_Curve, ok: bool) {
	if len(data) < 12 {
		return {}, false
	}
	sig := icc_read_u32_be(data, 0)
	if sig == icc_tag_sig('c', 'u', 'r', 'v') {
		cnt := icc_read_u32_be(data, 8)
		if cnt == 0 {
			return ICC_Curve{kind = .Identity}, true
		}
		if cnt == 1 {
			if len(data) < 14 {
				return {}, false
			}
			gamma_raw := icc_read_u16_be(data, 12)
			return ICC_Curve{kind = .Gamma, gamma = f64(gamma_raw) / 256.0}, true
		}
		if cnt > MAX_ICC_CURVE_POINTS {
			return {}, false
		}
		needed := u64(12) + u64(cnt) * 2
		if needed > u64(len(data)) {
			return {}, false
		}
		tbl, err := make([]f64, int(cnt), alloc)
		if err != nil {
			return {}, false
		}
		for i in 0..<int(cnt) {
			tbl[i] = f64(icc_read_u16_be(data, 12 + i * 2)) / 65535.0
		}
		return ICC_Curve{kind = .Table, table = tbl}, true
	}
	if sig == icc_tag_sig('p', 'a', 'r', 'a') {
		ftype := icc_read_u16_be(data, 8)
		n_params := 0
		switch ftype {
		case 0: n_params = 1
		case 1: n_params = 3
		case 2: n_params = 4
		case 3: n_params = 5
		case 4: n_params = 7
		case: return {}, false
		}
		if len(data) < 12 + n_params * 4 {
			return {}, false
		}
		res := ICC_Curve{kind = .Parametric, para_type = ftype}
		for i in 0..<n_params {
			res.para[i] = icc_read_s15fixed16_be(data, 12 + i * 4)
		}
		return res, true
	}
	return {}, false
}

@(private)
icc_parse_xyz_tag :: proc(data: []u8) -> (xyz: [3]f64, ok: bool) {
	if len(data) < 20 {
		return {}, false
	}
	if icc_read_u32_be(data, 0) != icc_tag_sig('X', 'Y', 'Z', ' ') {
		return {}, false
	}
	return [3]f64{
		icc_read_s15fixed16_be(data, 8),
		icc_read_s15fixed16_be(data, 12),
		icc_read_s15fixed16_be(data, 16),
	}, true
}

@(private)
icc_checked_clut_size :: proc(grid: []int, n_out: int) -> (total: int, ok: bool) {
	acc: u64 = 1
	for g in grid {
		if g < 2 || g > 256 {
			return 0, false
		}
		next, ov := intrinsics.overflow_mul(acc, u64(g))
		if ov || next > MAX_ICC_CLUT_SAMPLES {
			return 0, false
		}
		acc = next
	}
	out, ov2 := intrinsics.overflow_mul(acc, u64(n_out))
	if ov2 || out == 0 || out > MAX_ICC_CLUT_SAMPLES {
		return 0, false
	}
	return int(out), true
}

@(private)
icc_parse_mft :: proc(data: []u8, alloc: mem.Allocator) -> (lut: ICC_LUT, ok: bool) {
	if len(data) < 48 {
		return {}, false
	}
	sig := icc_read_u32_be(data, 0)
	is_16 := sig == icc_tag_sig('m', 'f', 't', '2')
	is_8  := sig == icc_tag_sig('m', 'f', 't', '1')
	if !is_8 && !is_16 {
		return {}, false
	}

	n_in := int(data[8])
	n_out := int(data[9])
	grid_pts := int(data[10])
	if n_in < 1 || n_in > MAX_ICC_CHANNELS || n_out < 1 || n_out > MAX_ICC_CHANNELS || grid_pts < 2 {
		return {}, false
	}

	mat: [12]f64
	for i in 0..<9 {
		mat[i] = icc_read_s15fixed16_be(data, 12 + i * 4)
	}

	in_entries := 256
	out_entries := 256
	hdr_len := 48
	elem_bytes := 1
	if is_16 {
		if len(data) < 52 {
			return {}, false
		}
		in_entries = int(icc_read_u16_be(data, 48))
		out_entries = int(icc_read_u16_be(data, 50))
		hdr_len = 52
		elem_bytes = 2
	}
	if in_entries < 2 || in_entries > MAX_ICC_CURVE_POINTS || out_entries < 2 || out_entries > MAX_ICC_CURVE_POINTS {
		return {}, false
	}

	grid_arr: [MAX_ICC_CHANNELS]int
	for i in 0..<n_in {
		grid_arr[i] = grid_pts
	}
	clut_count, ok_clut := icc_checked_clut_size(grid_arr[:n_in], n_out)
	if !ok_clut {
		return {}, false
	}

	in_total := u64(n_in) * u64(in_entries)
	out_total := u64(n_out) * u64(out_entries)
	total_bytes := u64(hdr_len) + (in_total + u64(clut_count) + out_total) * u64(elem_bytes)
	if total_bytes > u64(len(data)) {
		return {}, false
	}

	lut = ICC_LUT{
		valid        = true,
		is_v4_mab    = false,
		is_16bit_pcs = is_16,
		n_in         = n_in,
		n_out        = n_out,
		grid         = grid_arr,
		has_matrix   = true,
		mat          = mat,
	}

	off := hdr_len
	scale := 65535.0 if is_16 else 255.0

	for c in 0..<n_in {
		tbl, err := make([]f64, in_entries, alloc)
		if err != nil {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
		for i in 0..<in_entries {
			v := f64(icc_read_u16_be(data, off)) if is_16 else f64(data[off])
			tbl[i] = v / scale
			off += elem_bytes
		}
		lut.in_curves[c] = ICC_Curve{kind = .Table, table = tbl}
	}

	clut_buf, err_clut := make([]f64, clut_count, alloc)
	if err_clut != nil {
		icc_lut_destroy(&lut, alloc)
		return {}, false
	}
	for i in 0..<clut_count {
		v := f64(icc_read_u16_be(data, off)) if is_16 else f64(data[off])
		clut_buf[i] = v / scale
		off += elem_bytes
	}
	lut.clut = clut_buf

	for c in 0..<n_out {
		tbl, err := make([]f64, out_entries, alloc)
		if err != nil {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
		for i in 0..<out_entries {
			v := f64(icc_read_u16_be(data, off)) if is_16 else f64(data[off])
			tbl[i] = v / scale
			off += elem_bytes
		}
		lut.out_curves[c] = ICC_Curve{kind = .Table, table = tbl}
	}

	return lut, true
}

@(private)
icc_parse_curve_sequence :: proc(
	data: []u8,
	start_off: int,
	count: int,
	out_curves: []ICC_Curve,
	alloc: mem.Allocator,
) -> bool {
	off := start_off
	for i in 0..<count {
		if off + 12 > len(data) {
			return false
		}
		// Pad each sub-curve offset to 4-byte boundary per ICC spec §10.10
		sig := icc_read_u32_be(data, off)
		sub_len := 0
		if sig == icc_tag_sig('c', 'u', 'r', 'v') {
			cnt := icc_read_u32_be(data, off + 8)
			if cnt > MAX_ICC_CURVE_POINTS {
				return false
			}
			sub_len = 12 + (2 if cnt == 1 else int(cnt) * 2)
		} else if sig == icc_tag_sig('p', 'a', 'r', 'a') {
			ftype := icc_read_u16_be(data, off + 8)
			np := 0
			switch ftype {
			case 0: np = 1
			case 1: np = 3
			case 2: np = 4
			case 3: np = 5
			case 4: np = 7
			case: return false
			}
			sub_len = 12 + np * 4
		} else {
			return false
		}
		if u64(off) + u64(sub_len) > u64(len(data)) {
			return false
		}
		c, ok := icc_parse_curve_tag(data[off : off + sub_len], alloc)
		if !ok {
			return false
		}
		out_curves[i] = c
		padded := (sub_len + 3) & ~int(3)
		off += padded
	}
	return true
}

@(private)
icc_parse_mab :: proc(data: []u8, alloc: mem.Allocator) -> (lut: ICC_LUT, ok: bool) {
	if len(data) < 32 {
		return {}, false
	}
	if icc_read_u32_be(data, 0) != icc_tag_sig('m', 'A', 'B', ' ') {
		return {}, false
	}
	n_in := int(data[8])
	n_out := int(data[9])
	if n_in < 1 || n_in > MAX_ICC_CHANNELS || n_out < 1 || n_out > MAX_ICC_CHANNELS {
		return {}, false
	}

	off_b    := icc_read_u32_be(data, 12)
	off_mat  := icc_read_u32_be(data, 16)
	off_m    := icc_read_u32_be(data, 20)
	off_clut := icc_read_u32_be(data, 24)
	off_a    := icc_read_u32_be(data, 28)

	lut = ICC_LUT{
		valid        = true,
		is_v4_mab    = true,
		is_16bit_pcs = true,
		n_in         = n_in,
		n_out        = n_out,
	}

	if off_a != 0 {
		if u64(off_a) >= u64(len(data)) || !icc_parse_curve_sequence(data, int(off_a), n_in, lut.in_curves[:], alloc) {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
	}

	if off_clut != 0 {
		if u64(off_clut) + 20 > u64(len(data)) {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
		for i in 0..<n_in {
			lut.grid[i] = int(data[int(off_clut) + i])
		}
		prec := int(data[int(off_clut) + 16])
		if prec != 1 && prec != 2 {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
		clut_count, ok_clut := icc_checked_clut_size(lut.grid[:n_in], n_out)
		if !ok_clut {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
		hdr_end := u64(off_clut) + 20
		need := hdr_end + u64(clut_count) * u64(prec)
		if need > u64(len(data)) {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
		clut_buf, err := make([]f64, clut_count, alloc)
		if err != nil {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
		scale := 65535.0 if prec == 2 else 255.0
		p_off := int(hdr_end)
		for i in 0..<clut_count {
			v := f64(icc_read_u16_be(data, p_off)) if prec == 2 else f64(data[p_off])
			clut_buf[i] = v / scale
			p_off += prec
		}
		lut.clut = clut_buf
	}

	if off_m != 0 {
		if u64(off_m) >= u64(len(data)) || !icc_parse_curve_sequence(data, int(off_m), n_out, lut.m_curves[:], alloc) {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
	}

	if off_mat != 0 {
		if u64(off_mat) + 48 > u64(len(data)) {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
		lut.has_matrix = true
		for i in 0..<12 {
			lut.mat[i] = icc_read_s15fixed16_be(data, int(off_mat) + i * 4)
		}
	}

	if off_b != 0 {
		if u64(off_b) >= u64(len(data)) || !icc_parse_curve_sequence(data, int(off_b), n_out, lut.out_curves[:], alloc) {
			icc_lut_destroy(&lut, alloc)
			return {}, false
		}
	}

	return lut, true
}

@(private)
icc_eval_clut :: proc(lut: ^ICC_LUT, coords: []f64, out_vals: []f64) {
	n_in := lut.n_in
	n_out := lut.n_out
	if len(lut.clut) == 0 || n_in > 8 {
		for j in 0..<n_out {
			out_vals[j] = clamp01(coords[j]) if j < len(coords) else 0.0
		}
		return
	}

	// Multilinear interpolation across all 2^n_in hypercube corners
	idx0: [8]int
	frac: [8]f64
	stride: [8]int

	cur_stride := n_out
	for d := n_in - 1; d >= 0; d -= 1 {
		stride[d] = cur_stride
		cur_stride *= lut.grid[d]
		g := lut.grid[d]
		pos := clamp01(coords[d]) * f64(g - 1)
		i0 := clamp(int(math.floor(pos)), 0, g - 2)
		idx0[d] = i0
		frac[d] = pos - f64(i0)
	}

	for j in 0..<n_out {
		out_vals[j] = 0.0
	}

	corners := 1 << uint(n_in)
	for mask in 0..<corners {
		w := 1.0
		flat_idx := 0
		for d in 0..<n_in {
			bit := (mask >> uint(d)) & 1
			w *= frac[d] if bit == 1 else (1.0 - frac[d])
			flat_idx += (idx0[d] + bit) * stride[d]
		}
		if flat_idx + n_out <= len(lut.clut) {
			for j in 0..<n_out {
				out_vals[j] += w * lut.clut[flat_idx + j]
			}
		}
	}
}

icc_profile_parse :: proc(
	data: []u8,
	intent := Rendering_Intent.Relative_Colorimetric,
	allocator := context.allocator,
) -> (prof: ICC_Profile, err: ICC_Error) {
	if len(data) < 132 {
		return {}, .Too_Short
	}
	if icc_read_u32_be(data, 36) != icc_tag_sig('a', 'c', 's', 'p') {
		return {}, .Bad_Magic
	}

	cs_sig := icc_read_u32_be(data, 16)
	cs := ICC_Color_Space.Unknown
	n_comps := 0
	switch cs_sig {
	case icc_tag_sig('G', 'R', 'A', 'Y'): cs = .Gray; n_comps = 1
	case icc_tag_sig('R', 'G', 'B', ' '): cs = .RGB;  n_comps = 3
	case icc_tag_sig('C', 'M', 'Y', 'K'): cs = .CMYK; n_comps = 4
	case icc_tag_sig('L', 'a', 'b', ' '): cs = .Lab;  n_comps = 3
	case icc_tag_sig('X', 'Y', 'Z', ' '): cs = .XYZ;  n_comps = 3
	case:
		return {}, .Unsupported_Profile
	}

	pcs_sig := icc_read_u32_be(data, 20)
	pcs := ICC_PCS.Unknown
	switch pcs_sig {
	case icc_tag_sig('X', 'Y', 'Z', ' '): pcs = .XYZ
	case icc_tag_sig('L', 'a', 'b', ' '): pcs = .Lab
	case:
		return {}, .Unsupported_Profile
	}

	tag_count := icc_read_u32_be(data, 128)
	if tag_count > MAX_ICC_TAGS {
		return {}, .Bad_Tag_Table
	}
	table_end := u64(132) + u64(tag_count) * 12
	if table_end > u64(len(data)) {
		return {}, .Bad_Tag_Table
	}

	Tag_Entry :: struct {
		sig: u32,
		off: u32,
		sz:  u32,
	}
	tags := make([]Tag_Entry, int(tag_count), context.temp_allocator)
	defer delete(tags, context.temp_allocator)

	for i in 0..<int(tag_count) {
		base := 132 + i * 12
		t_sig := icc_read_u32_be(data, base)
		t_off := icc_read_u32_be(data, base + 4)
		t_sz  := icc_read_u32_be(data, base + 8)
		// Guard against 32-bit offset+size wraparound (icc_lejos)
		if u64(t_off) + u64(t_sz) > u64(len(data)) {
			return {}, .Truncated_Tag
		}
		tags[i] = Tag_Entry{t_sig, t_off, t_sz}
	}

	find_tag :: proc(tags: []Tag_Entry, data: []u8, sig: u32) -> (slice: []u8, ok: bool) {
		for t in tags {
			if t.sig == sig {
				return data[u64(t.off) : u64(t.off) + u64(t.sz)], true
			}
		}
		return nil, false
	}

	prof = ICC_Profile{
		valid         = true,
		version_major = data[8],
		version_minor = data[9] >> 4,
		color_space   = cs,
		pcs           = pcs,
		n_components  = n_comps,
		illuminant    = {
			icc_read_s15fixed16_be(data, 68),
			icc_read_s15fixed16_be(data, 72),
			icc_read_s15fixed16_be(data, 76),
		},
		allocator     = allocator,
	}
	if prof.illuminant[0] <= 0.0 || prof.illuminant[1] <= 0.0 || prof.illuminant[2] <= 0.0 {
		prof.illuminant = D50_WHITE
	}

	// Prefer A2B LUT tag matching intent (A2B0 perceptual, A2B1 relative/abs, A2B2 saturation)
	lut_sigs: [3]u32
	switch intent {
	case .Perceptual:
		lut_sigs = {icc_tag_sig('A', '2', 'B', '0'), icc_tag_sig('A', '2', 'B', '1'), icc_tag_sig('A', '2', 'B', '2')}
	case .Relative_Colorimetric, .Absolute_Colorimetric:
		lut_sigs = {icc_tag_sig('A', '2', 'B', '1'), icc_tag_sig('A', '2', 'B', '0'), icc_tag_sig('A', '2', 'B', '2')}
	case .Saturation:
		lut_sigs = {icc_tag_sig('A', '2', 'B', '2'), icc_tag_sig('A', '2', 'B', '0'), icc_tag_sig('A', '2', 'B', '1')}
	}

	for lsig in lut_sigs {
		if t_data, found := find_tag(tags, data, lsig); found && len(t_data) >= 4 {
			tag_type := icc_read_u32_be(t_data, 0)
			if tag_type == icc_tag_sig('m', 'f', 't', '1') || tag_type == icc_tag_sig('m', 'f', 't', '2') {
				if parsed_lut, ok_lut := icc_parse_mft(t_data, allocator); ok_lut {
					if parsed_lut.n_in == n_comps {
						prof.lut = parsed_lut
						prof.transform_kind = .LUT
						return prof, .None
					}
					icc_lut_destroy(&parsed_lut, allocator)
				}
			} else if tag_type == icc_tag_sig('m', 'A', 'B', ' ') {
				if parsed_lut, ok_lut := icc_parse_mab(t_data, allocator); ok_lut {
					if parsed_lut.n_in == n_comps {
						prof.lut = parsed_lut
						prof.transform_kind = .LUT
						return prof, .None
					}
					icc_lut_destroy(&parsed_lut, allocator)
				}
			}
		}
	}

	// Matrix/TRC fallback for Gray and RGB
	if cs == .Gray {
		if k_data, ok_k := find_tag(tags, data, icc_tag_sig('k', 'T', 'R', 'C')); ok_k {
			if k_trc, ok_trc := icc_parse_curve_tag(k_data, allocator); ok_trc {
				prof.trc_k = k_trc
				prof.transform_kind = .Gray_TRC
				return prof, .None
			}
		}
	} else if cs == .RGB {
		rx, ok_rx := find_tag(tags, data, icc_tag_sig('r', 'X', 'Y', 'Z'))
		gx, ok_gx := find_tag(tags, data, icc_tag_sig('g', 'X', 'Y', 'Z'))
		bx, ok_bx := find_tag(tags, data, icc_tag_sig('b', 'X', 'Y', 'Z'))
		rt, ok_rt := find_tag(tags, data, icc_tag_sig('r', 'T', 'R', 'C'))
		gt, ok_gt := find_tag(tags, data, icc_tag_sig('g', 'T', 'R', 'C'))
		bt, ok_bt := find_tag(tags, data, icc_tag_sig('b', 'T', 'R', 'C'))

		if ok_rx && ok_gx && ok_bx && ok_rt && ok_gt && ok_bt {
			r_xyz, ok1 := icc_parse_xyz_tag(rx)
			g_xyz, ok2 := icc_parse_xyz_tag(gx)
			b_xyz, ok3 := icc_parse_xyz_tag(bx)
			r_c, ok4 := icc_parse_curve_tag(rt, allocator)
			g_c, ok5 := icc_parse_curve_tag(gt, allocator)
			b_c, ok6 := icc_parse_curve_tag(bt, allocator)
			if ok1 && ok2 && ok3 && ok4 && ok5 && ok6 {
				prof.r_xyz = r_xyz
				prof.g_xyz = g_xyz
				prof.b_xyz = b_xyz
				prof.trc_r = r_c
				prof.trc_g = g_c
				prof.trc_b = b_c
				prof.transform_kind = .RGB_Matrix_TRC
				return prof, .None
			}
			icc_curve_destroy(&r_c, allocator)
			icc_curve_destroy(&g_c, allocator)
			icc_curve_destroy(&b_c, allocator)
		}
	}

	icc_profile_destroy(&prof)
	return {}, .Unsupported_Profile
}

// icc_profile_eval_srgb transforms input color components through the parsed ICC profile
// into D65 sRGB [0, 1]^3.
icc_profile_eval_srgb :: proc(p: ^ICC_Profile, comps: []f64) -> (srgb: [3]f64, ok: bool) {
	if p == nil || !p.valid || p.transform_kind == .None {
		return {}, false
	}

	switch p.transform_kind {
	case .None:
		return {}, false

	case .Gray_TRC:
		v := clamp01(comps[0]) if len(comps) > 0 else 0.0
		y := icc_eval_curve(&p.trc_k, v)
		xyz := [3]f64{p.illuminant[0] * y, p.illuminant[1] * y, p.illuminant[2] * y}
		xyz_d65 := bradford_adapt_to_d65(xyz, p.illuminant)
		return xyz_d65_to_srgb(xyz_d65), true

	case .RGB_Matrix_TRC:
		r := icc_eval_curve(&p.trc_r, comps[0] if len(comps) > 0 else 0.0)
		g := icc_eval_curve(&p.trc_g, comps[1] if len(comps) > 1 else 0.0)
		b := icc_eval_curve(&p.trc_b, comps[2] if len(comps) > 2 else 0.0)
		xyz := [3]f64{
			p.r_xyz[0] * r + p.g_xyz[0] * g + p.b_xyz[0] * b,
			p.r_xyz[1] * r + p.g_xyz[1] * g + p.b_xyz[1] * b,
			p.r_xyz[2] * r + p.g_xyz[2] * g + p.b_xyz[2] * b,
		}
		xyz_d65 := bradford_adapt_to_d65(xyz, p.illuminant)
		return xyz_d65_to_srgb(xyz_d65), true

	case .LUT:
		lut := &p.lut
		if !lut.valid || lut.n_out < 3 {
			return {}, false
		}
		tmp_in: [MAX_ICC_CHANNELS]f64
		for i in 0..<lut.n_in {
			v := clamp01(comps[i]) if i < len(comps) else 0.0
			tmp_in[i] = icc_eval_curve(&lut.in_curves[i], v)
		}

		// Matrix in mft1/mft2 only applies when input color space is XYZ (rare);
		// in mAB, matrix applies after M-curves before B-curves.
		if !lut.is_v4_mab && lut.has_matrix && p.color_space == .XYZ {
			x0, x1, x2 := tmp_in[0], tmp_in[1], tmp_in[2]
			tmp_in[0] = clamp01(lut.mat[0] * x0 + lut.mat[1] * x1 + lut.mat[2] * x2)
			tmp_in[1] = clamp01(lut.mat[3] * x0 + lut.mat[4] * x1 + lut.mat[5] * x2)
			tmp_in[2] = clamp01(lut.mat[6] * x0 + lut.mat[7] * x1 + lut.mat[8] * x2)
		}

		tmp_out: [MAX_ICC_CHANNELS]f64
		if len(lut.clut) > 0 {
			icc_eval_clut(lut, tmp_in[:lut.n_in], tmp_out[:lut.n_out])
		} else {
			for j in 0..<lut.n_out {
				tmp_out[j] = tmp_in[j] if j < lut.n_in else 0.0
			}
		}

		if lut.is_v4_mab {
			for j in 0..<lut.n_out {
				tmp_out[j] = icc_eval_curve(&lut.m_curves[j], tmp_out[j])
			}
			if lut.has_matrix && lut.n_out >= 3 {
				x0, x1, x2 := tmp_out[0], tmp_out[1], tmp_out[2]
				tmp_out[0] = clamp01(lut.mat[0] * x0 + lut.mat[1] * x1 + lut.mat[2] * x2 + lut.mat[9])
				tmp_out[1] = clamp01(lut.mat[3] * x0 + lut.mat[4] * x1 + lut.mat[5] * x2 + lut.mat[10])
				tmp_out[2] = clamp01(lut.mat[6] * x0 + lut.mat[7] * x1 + lut.mat[8] * x2 + lut.mat[11])
			}
		}

		pcs_vals: [3]f64
		for j in 0..<3 {
			pcs_vals[j] = icc_eval_curve(&lut.out_curves[j], tmp_out[j])
		}

		xyz_d50: [3]f64
		switch p.pcs {
		case .XYZ:
			scale := (65535.0 / 32768.0) if lut.is_16bit_pcs else (255.0 / 128.0)
			xyz_d50 = [3]f64{
				pcs_vals[0] * scale,
				pcs_vals[1] * scale,
				pcs_vals[2] * scale,
			}
		case .Lab:
			l_star, a_star, b_star: f64
			if lut.is_v4_mab {
				l_star = pcs_vals[0] * 100.0
				a_star = pcs_vals[1] * 255.0 - 128.0
				b_star = pcs_vals[2] * 255.0 - 128.0
			} else if lut.is_16bit_pcs {
				l_star = pcs_vals[0] * (65535.0 / 652.80)
				a_star = pcs_vals[1] * (65535.0 / 256.0) - 128.0
				b_star = pcs_vals[2] * (65535.0 / 256.0) - 128.0
			} else {
				l_star = pcs_vals[0] * 100.0
				a_star = pcs_vals[1] * 255.0 - 128.0
				b_star = pcs_vals[2] * 255.0 - 128.0
			}
			xyz_d50 = lab_to_xyz(clamp(l_star, 0.0, 100.0), a_star, b_star, D50_WHITE)
		case .Unknown:
			return {}, false
		}

		xyz_d65 := bradford_adapt_to_d65(xyz_d50, p.illuminant)
		return xyz_d65_to_srgb(xyz_d65), true
	}

	return {}, false
}
