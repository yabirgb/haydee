// Pure-Odin ISO/IEC 15444-1 (JPXDecode / JPEG 2000 Part 1) tile-based decoder
// supporting JP2 boxes + raw J2K codestreams, EBCOT Tier-1/Tier-2, DWT 5-3 & 9-7,
// RCT/ICT, resolution-level downscaling (discard_levels), and strict hostile/budget guards.
package haydee_codec

import "base:runtime"
import "core:math"
import "core:slice"

MAX_JP2_BOX_DEPTH     :: 16
MAX_JP2_BOXES         :: 4096
MAX_J2K_COMPONENTS    :: 16_384
MAX_J2K_TILES         :: 1_048_576
MAX_J2K_DECOMP_LEVELS :: 32
MAX_J2K_CB_AREA       :: 4096

JPX_Color_Space :: enum {
	Unknown = 0,
	Gray,
	RGB,
	CMYK,
	YCC,
	sRGB,
	Gray_Linear,
	sYCC,
	ICC_Restricted,
	ICC_Any,
}

JPX_Image_Result :: struct {
	width:       int,
	height:      int,
	channels:    int,
	precision:   int, // Component bit depth (1..16)
	depth:       int, // Stored bits per sample (8 or 16)
	is_signed:   bool,
	color_space: JPX_Color_Space,
	icc_profile: []u8,
	pixels:      []u8,
	allocator:   runtime.Allocator,
}

jpx_result_destroy :: proc(res: ^JPX_Image_Result) {
	if res == nil {
		return
	}
	alloc := res.allocator if res.allocator.procedure != nil else context.allocator
	delete(res.pixels, alloc)
	delete(res.icc_profile, alloc)
	res^ = {}
}

// ============================================================================
// Integer & Byte Helpers
// ============================================================================

@(private="file")
_jpx_u16be :: #force_inline proc "contextless" (b: []u8) -> u16 {
	return (u16(b[0]) << 8) | u16(b[1])
}

@(private="file")
_jpx_u32be :: #force_inline proc "contextless" (b: []u8) -> u32 {
	return (u32(b[0]) << 24) | (u32(b[1]) << 16) | (u32(b[2]) << 8) | u32(b[3])
}

@(private="file")
_jpx_u64be :: #force_inline proc "contextless" (b: []u8) -> u64 {
	return (u64(_jpx_u32be(b[0:4])) << 32) | u64(_jpx_u32be(b[4:8]))
}

@(private="file")
_jpx_ceil_div :: #force_inline proc "contextless" (a, b: int) -> int {
	if b <= 0 {
		return 0
	}
	if a >= 0 {
		return (a + b - 1) / b
	}
	return a / b
}

@(private="file")
_jpx_floor_div :: #force_inline proc "contextless" (a, b: int) -> int {
	if b <= 0 {
		return 0
	}
	q := a / b
	r := a % b
	if r != 0 && ((r < 0) != (b < 0)) {
		q -= 1
	}
	return q
}

@(private="file")
_jpx_floor_log2 :: #force_inline proc "contextless" (v: int) -> int {
	n := v
	r := 0
	for n > 1 {
		n >>= 1
		r += 1
	}
	return r
}

// ============================================================================
// JP2 File Format Box Parser (Iterative, Depth & Count Guarded)
// ============================================================================

@(private="file")
_JP2_Scope :: struct {
	pos:       int,
	end:       int,
	in_jp2h:   bool,
}

@(private="file")
_JP2_Palette :: struct {
	present:     bool,
	num_entries: int,
	num_cols:    int,
	col_bits:    []u8,
	col_signed:  []bool,
	entries:     []i32, // [num_entries * num_cols]
}

@(private="file")
_JP2_CMap_Entry :: struct {
	comp:     u16,
	mtyp:     u8,
	pcol:     u8,
}

@(private="file")
_JP2_CDef_Entry :: struct {
	cn:   u16,
	typ:  u16,
	asoc: u16,
}

@(private="file")
_JP2_Container_Info :: struct {
	codestream:  []u8,
	color_space: JPX_Color_Space,
	icc_profile: []u8,
	palette:     _JP2_Palette,
	cmap:        []_JP2_CMap_Entry,
	cdef:        []_JP2_CDef_Entry,
	ihdr_w:      int,
	ihdr_h:      int,
	ihdr_nc:     int,
	has_ihdr:    bool,
}

@(private="file")
_jp2_info_destroy :: proc(info: ^_JP2_Container_Info, alloc: runtime.Allocator) {
	delete(info.icc_profile, alloc)
	delete(info.palette.col_bits, alloc)
	delete(info.palette.col_signed, alloc)
	delete(info.palette.entries, alloc)
	delete(info.cmap, alloc)
	delete(info.cdef, alloc)
	info^ = {}
}

@(private="file")
_jp2_tag :: proc "contextless" (s: string) -> u32 {
	return (u32(s[0]) << 24) | (u32(s[1]) << 16) | (u32(s[2]) << 8) | u32(s[3])
}

@(private="file")
_jp2_parse_boxes :: proc(src: []u8, alloc: runtime.Allocator) -> (info: _JP2_Container_Info, err: Error) {
	defer if err != .None {
		_jp2_info_destroy(&info, alloc)
	}

	stack: [MAX_JP2_BOX_DEPTH]_JP2_Scope
	sp := 1
	stack[0] = {pos = 0, end = len(src)}

	box_count := 0
	saw_sig := false
	saw_ftyp := false
	_ = saw_ftyp

	TAG_JP2SIG :: 0x6A502020 // "jP  "
	TAG_FTYP   :: 0x66747970 // "ftyp"
	TAG_JP2H   :: 0x6A703268 // "jp2h"
	TAG_IHDR   :: 0x69686472 // "ihdr"
	TAG_COLR   :: 0x636F6C72 // "colr"
	TAG_PCLR   :: 0x70636C72 // "pclr"
	TAG_CMAP   :: 0x636D6170 // "cmap"
	TAG_CDEF   :: 0x63646566 // "cdef"
	TAG_JP2C   :: 0x6A703263 // "jp2c"
	TAG_RES    :: 0x72657320 // "res "
	TAG_UINF   :: 0x75696E66 // "uinf"
	TAG_ASOC   :: 0x61736F63 // "asoc"

	for sp > 0 {
		sc := &stack[sp - 1]
		if sc.pos >= sc.end {
			sp -= 1
			continue
		}
		if sc.end - sc.pos < 8 {
			return {}, .JPX_Invalid_Box
		}

		box_count += 1
		if box_count > MAX_JP2_BOXES {
			return {}, .JPX_Invalid_Box
		}

		box_start := sc.pos
		lbox := _jpx_u32be(src[box_start:box_start + 4])
		tbox := _jpx_u32be(src[box_start + 4:box_start + 8])

		hdr_len := 8
		box_end := sc.end
		if lbox == 1 {
			if sc.end - box_start < 16 {
				return {}, .JPX_Invalid_Box
			}
			xlbox := _jpx_u64be(src[box_start + 8:box_start + 16])
			if xlbox < 16 {
				return {}, .JPX_Invalid_Box
			}
			rem := u64(sc.end - box_start)
			if xlbox > rem {
				return {}, .JPX_Invalid_Box
			}
			hdr_len = 16
			box_end = box_start + int(xlbox)
		} else if lbox == 0 {
			box_end = sc.end
		} else if lbox < 8 {
			return {}, .JPX_Invalid_Box
		} else {
			if int(lbox) > sc.end - box_start {
				return {}, .JPX_Invalid_Box
			}
			box_end = box_start + int(lbox)
		}

		payload := src[box_start + hdr_len:box_end]
		sc.pos = box_end

		switch tbox {
		case TAG_JP2SIG:
			if len(payload) != 4 || payload[0] != 0x0D || payload[1] != 0x0A || payload[2] != 0x87 || payload[3] != 0x0A {
				return {}, .JPX_Invalid_Box
			}
			saw_sig = true
		case TAG_FTYP:
			if len(payload) < 8 {
				return {}, .JPX_Invalid_Box
			}
			saw_ftyp = true
		case TAG_JP2H, TAG_RES, TAG_UINF, TAG_ASOC:
			if tbox == TAG_JP2H && sc.in_jp2h {
				// Hostile nested jp2h box bomb check (`jpx_cajas`)
				return {}, .JPX_Invalid_Box
			}
			if sp >= MAX_JP2_BOX_DEPTH {
				return {}, .JPX_Invalid_Box
			}
			stack[sp] = {
				pos     = box_start + hdr_len,
				end     = box_end,
				in_jp2h = sc.in_jp2h || (tbox == TAG_JP2H),
			}
			sp += 1
		case TAG_IHDR:
			if len(payload) != 14 {
				return {}, .JPX_Invalid_Box
			}
			info.ihdr_h = int(_jpx_u32be(payload[0:4]))
			info.ihdr_w = int(_jpx_u32be(payload[4:8]))
			info.ihdr_nc = int(_jpx_u16be(payload[8:10]))
			info.has_ihdr = true
		case TAG_COLR:
			if len(payload) < 3 {
				return {}, .JPX_Invalid_Box
			}
			meth := payload[0]
			if meth == 1 {
				if len(payload) < 7 {
					return {}, .JPX_Invalid_Box
				}
				ecs := _jpx_u32be(payload[3:7])
				switch ecs {
				case 12: info.color_space = .CMYK
				case 16: info.color_space = .sRGB
				case 17: info.color_space = .Gray_Linear
				case 18: info.color_space = .sYCC
				case:    info.color_space = .Unknown
				}
			} else if meth == 2 || meth == 3 {
				if len(payload) > 3 && info.icc_profile == nil {
					icc, aerr := slice.clone(payload[3:], alloc)
					if aerr != nil {
						return {}, .Allocation_Failed
					}
					info.icc_profile = icc
					info.color_space = .ICC_Restricted if meth == 2 else .ICC_Any
				}
			}
		case TAG_PCLR:
			if len(payload) < 3 {
				return {}, .JPX_Invalid_Box
			}
			ne := int(_jpx_u16be(payload[0:2]))
			npc := int(payload[2])
			if ne <= 0 || npc <= 0 || npc > 16 || 3 + npc > len(payload) {
				return {}, .JPX_Invalid_Box
			}
			bits_arr, b_err := make([]u8, npc, alloc)
			if b_err != nil {
				return {}, .Allocation_Failed
			}
			sgn_arr, s_err := make([]bool, npc, alloc)
			if s_err != nil {
				delete(bits_arr, alloc)
				return {}, .Allocation_Failed
			}
			p := 3
			total_b := 0
			for j in 0 ..< npc {
				b := payload[p + j]
				sgn_arr[j] = (b & 0x80) != 0
				bits_arr[j] = (b & 0x7F) + 1
				if bits_arr[j] > 32 {
					delete(bits_arr, alloc)
					delete(sgn_arr, alloc)
					return {}, .JPX_Invalid_Box
				}
				total_b += (int(bits_arr[j]) + 7) / 8
			}
			p += npc
			need_bytes, ok_m := checked_mul_int(ne, total_b)
			if !ok_m || p + need_bytes > len(payload) {
				delete(bits_arr, alloc)
				delete(sgn_arr, alloc)
				return {}, .JPX_Invalid_Box
			}
			total_ent, ok_e := checked_mul_int(ne, npc)
			if !ok_e {
				delete(bits_arr, alloc)
				delete(sgn_arr, alloc)
				return {}, .JPX_Invalid_Box
			}
			entries, e_err := make([]i32, total_ent, alloc)
			if e_err != nil {
				delete(bits_arr, alloc)
				delete(sgn_arr, alloc)
				return {}, .Allocation_Failed
			}
			for i in 0 ..< ne {
				for j in 0 ..< npc {
					nbytes := (int(bits_arr[j]) + 7) / 8
					val: u32 = 0
					for _ in 0 ..< nbytes {
						val = (val << 8) | u32(payload[p])
						p += 1
					}
					if sgn_arr[j] && bits_arr[j] < 32 {
						sign_bit := u32(1) << u32(bits_arr[j] - 1)
						if (val & sign_bit) != 0 {
							val |= ~(sign_bit - 1)
						}
					}
					entries[i * npc + j] = i32(val)
				}
			}
			delete(info.palette.col_bits, alloc)
			delete(info.palette.col_signed, alloc)
			delete(info.palette.entries, alloc)
			info.palette = {
				present     = true,
				num_entries = ne,
				num_cols    = npc,
				col_bits    = bits_arr,
				col_signed  = sgn_arr,
				entries     = entries,
			}
		case TAG_CMAP:
			if len(payload) % 4 != 0 {
				return {}, .JPX_Invalid_Box
			}
			cnt := len(payload) / 4
			cm, cerr := make([]_JP2_CMap_Entry, cnt, alloc)
			if cerr != nil {
				return {}, .Allocation_Failed
			}
			for i in 0 ..< cnt {
				cm[i] = {
					comp = _jpx_u16be(payload[i * 4:i * 4 + 2]),
					mtyp = payload[i * 4 + 2],
					pcol = payload[i * 4 + 3],
				}
			}
			delete(info.cmap, alloc)
			info.cmap = cm
		case TAG_CDEF:
			if len(payload) < 2 {
				return {}, .JPX_Invalid_Box
			}
			n := int(_jpx_u16be(payload[0:2]))
			if 2 + n * 6 > len(payload) {
				return {}, .JPX_Invalid_Box
			}
			cd, cerr := make([]_JP2_CDef_Entry, n, alloc)
			if cerr != nil {
				return {}, .Allocation_Failed
			}
			for i in 0 ..< n {
				base := 2 + i * 6
				cd[i] = {
					cn   = _jpx_u16be(payload[base:base + 2]),
					typ  = _jpx_u16be(payload[base + 2:base + 4]),
					asoc = _jpx_u16be(payload[base + 4:base + 6]),
				}
			}
			delete(info.cdef, alloc)
			info.cdef = cd
		case TAG_JP2C:
			if info.codestream == nil {
				info.codestream = payload
			}
		}
	}

	if !saw_sig || len(info.codestream) < 4 {
		return {}, .JPX_Invalid_Box
	}
	return info, .None
}

// ============================================================================
// J2K Codestream Header Structures (SOC, SIZ, COD, COC, QCD, QCC, RGN, POC)
// ============================================================================

@(private="file")
_J2K_Prog_Order :: enum u8 {
	LRCP = 0,
	RLCP = 1,
	RPCL = 2,
	PCRL = 3,
	CPRL = 4,
}

@(private="file")
_J2K_Comp_Info :: struct {
	precision: int,
	is_signed: bool,
	xrsiz:     int,
	yrsiz:     int,
}

@(private="file")
_J2K_Step_Size :: struct {
	exp: int,
	man: int,
}

@(private="file")
_J2K_Comp_Coding :: struct {
	decomp_levels: int,
	xcb:           int,
	ycb:           int,
	cblk_style:    u8,
	transform:     u8, // 0 = 9-7 irreversible, 1 = 5-3 reversible
	ppx:           [MAX_J2K_DECOMP_LEVELS + 1]u8,
	ppy:           [MAX_J2K_DECOMP_LEVELS + 1]u8,
	qstyle:        u8, // 0 = no quant (5-3), 1 = scalar derived, 2 = scalar expounded
	guard_bits:    int,
	steps:         [3 * MAX_J2K_DECOMP_LEVELS + 1]_J2K_Step_Size,
	num_steps:     int,
	roi_shift:     int,
}

@(private="file")
_J2K_POC_Entry :: struct {
	rs:   int,
	cs:   int,
	lye:  int,
	re:   int,
	ce:   int,
	prog: _J2K_Prog_Order,
}

@(private="file")
_J2K_Tile_Coding :: struct {
	prog:          _J2K_Prog_Order,
	num_layers:    int,
	mct:           u8,
	use_sop:       bool,
	use_eph:       bool,
	comps:         []_J2K_Comp_Coding,
	pocs:          []_J2K_POC_Entry,
}

@(private="file")
_J2K_Tile_Part :: struct {
	payload: []u8,
}

@(private="file")
_J2K_Main_Header :: struct {
	xsiz:        int,
	ysiz:        int,
	xosiz:       int,
	yosiz:       int,
	xtsiz:       int,
	ytsiz:       int,
	xtosiz:      int,
	ytosiz:      int,
	csiz:        int,
	num_tiles_x: int,
	num_tiles_y: int,
	num_tiles:   int,
	comps:       []_J2K_Comp_Info,
	def_coding:  _J2K_Tile_Coding,
}

@(private="file")
_j2k_coding_clone :: proc(src: ^_J2K_Tile_Coding, alloc: runtime.Allocator) -> (dst: _J2K_Tile_Coding, err: Error) {
	dst = src^
	dst.comps = nil
	dst.pocs = nil
	if len(src.comps) > 0 {
		c, e := slice.clone(src.comps, alloc)
		if e != nil {
			return {}, .Allocation_Failed
		}
		dst.comps = c
	}
	if len(src.pocs) > 0 {
		p, e := slice.clone(src.pocs, alloc)
		if e != nil {
			delete(dst.comps, alloc)
			return {}, .Allocation_Failed
		}
		dst.pocs = p
	}
	return dst, .None
}

@(private="file")
_j2k_coding_destroy :: proc(tc: ^_J2K_Tile_Coding, alloc: runtime.Allocator) {
	delete(tc.comps, alloc)
	delete(tc.pocs, alloc)
	tc^ = {}
}

@(private="file")
_j2k_parse_cod :: proc(body: []u8, def_c: ^_J2K_Comp_Coding, tc: ^_J2K_Tile_Coding) -> Error {
	if len(body) < 10 {
		return .JPX_Invalid_Codestream
	}
	scod := body[0]
	prog_raw := body[1]
	if prog_raw > 4 {
		return .JPX_Invalid_Codestream
	}
	nl := int(_jpx_u16be(body[2:4]))
	if nl <= 0 {
		return .JPX_Invalid_Codestream
	}
	mct := body[4]
	decomp := int(body[5])
	if decomp > MAX_J2K_DECOMP_LEVELS {
		return .JPX_Invalid_Codestream
	}
	xcb := int(body[6] & 0x0F) + 2
	ycb := int(body[7] & 0x0F) + 2
	if xcb > 10 || ycb > 10 || xcb + ycb > 12 {
		return .JPX_Invalid_Codestream
	}
	cstyle := body[8]
	xform := body[9]
	if xform > 1 {
		return .JPX_Invalid_Codestream
	}

	pos := 10
	has_prec := (scod & 0x01) != 0
	if has_prec && pos + decomp + 1 > len(body) {
		return .Truncated_Input
	}

	tc.prog = _J2K_Prog_Order(prog_raw)
	tc.num_layers = nl
	tc.mct = mct
	tc.use_sop = (scod & 0x02) != 0
	tc.use_eph = (scod & 0x04) != 0

	for &c in tc.comps {
		c.decomp_levels = decomp
		c.xcb = xcb
		c.ycb = ycb
		c.cblk_style = cstyle
		c.transform = xform
		for r in 0 ..= decomp {
			if has_prec {
				b := body[pos + r]
				c.ppx[r] = b & 0x0F
				c.ppy[r] = (b >> 4) & 0x0F
			} else {
				c.ppx[r] = 15
				c.ppy[r] = 15
			}
		}
	}
	_ = def_c
	return .None
}

@(private="file")
_j2k_parse_coc :: proc(body: []u8, csiz: int, tc: ^_J2K_Tile_Coding) -> Error {
	cw := 1 if csiz < 257 else 2
	if len(body) < cw + 6 {
		return .JPX_Invalid_Codestream
	}
	comp := int(body[0]) if cw == 1 else int(_jpx_u16be(body[0:2]))
	if comp < 0 || comp >= csiz {
		return .JPX_Invalid_Codestream
	}
	scoc := body[cw]
	decomp := int(body[cw + 1])
	if decomp > MAX_J2K_DECOMP_LEVELS {
		return .JPX_Invalid_Codestream
	}
	xcb := int(body[cw + 2] & 0x0F) + 2
	ycb := int(body[cw + 3] & 0x0F) + 2
	if xcb > 10 || ycb > 10 || xcb + ycb > 12 {
		return .JPX_Invalid_Codestream
	}
	cstyle := body[cw + 4]
	xform := body[cw + 5]
	if xform > 1 {
		return .JPX_Invalid_Codestream
	}
	pos := cw + 6
	has_prec := (scoc & 0x01) != 0
	if has_prec && pos + decomp + 1 > len(body) {
		return .Truncated_Input
	}

	c := &tc.comps[comp]
	c.decomp_levels = decomp
	c.xcb = xcb
	c.ycb = ycb
	c.cblk_style = cstyle
	c.transform = xform
	for r in 0 ..= decomp {
		if has_prec {
			b := body[pos + r]
			c.ppx[r] = b & 0x0F
			c.ppy[r] = (b >> 4) & 0x0F
		} else {
			c.ppx[r] = 15
			c.ppy[r] = 15
		}
	}
	return .None
}

@(private="file")
_j2k_parse_quant :: proc(body: []u8, comp_idx: int, tc: ^_J2K_Tile_Coding) -> Error {
	if len(body) < 1 {
		return .JPX_Invalid_Codestream
	}
	sqcd := body[0]
	qstyle := sqcd & 0x1F
	gbits := int((sqcd >> 5) & 7)
	if qstyle > 2 {
		return .JPX_Invalid_Codestream
	}

	steps: [3 * MAX_J2K_DECOMP_LEVELS + 1]_J2K_Step_Size
	nsteps := 0
	p := body[1:]
	if qstyle == 0 {
		nsteps = len(p)
		if nsteps > len(steps) {
			nsteps = len(steps)
		}
		for i in 0 ..< nsteps {
			steps[i] = {exp = int(p[i] >> 3), man = 0}
		}
	} else {
		nsteps = len(p) / 2
		if nsteps > len(steps) {
			nsteps = len(steps)
		}
		for i in 0 ..< nsteps {
			v := _jpx_u16be(p[i * 2:i * 2 + 2])
			steps[i] = {exp = int(v >> 11), man = int(v & 0x07FF)}
		}
	}

	apply := proc(c: ^_J2K_Comp_Coding, qs: u8, gb: int, st: [3 * MAX_J2K_DECOMP_LEVELS + 1]_J2K_Step_Size, ns: int) {
		c.qstyle = qs
		c.guard_bits = gb
		c.steps = st
		c.num_steps = ns
	}

	if comp_idx < 0 {
		for &c in tc.comps {
			apply(&c, qstyle, gbits, steps, nsteps)
		}
	} else if comp_idx < len(tc.comps) {
		apply(&tc.comps[comp_idx], qstyle, gbits, steps, nsteps)
	}
	return .None
}

@(private="file")
_j2k_parse_rgn :: proc(body: []u8, csiz: int, tc: ^_J2K_Tile_Coding) -> Error {
	cw := 1 if csiz < 257 else 2
	if len(body) < cw + 2 {
		return .JPX_Invalid_Codestream
	}
	comp := int(body[0]) if cw == 1 else int(_jpx_u16be(body[0:2]))
	if comp < 0 || comp >= csiz {
		return .JPX_Invalid_Codestream
	}
	srgn := body[cw]
	if srgn != 0 {
		return .JPX_Unsupported
	}
	shift := int(body[cw + 1])
	if shift < 0 || shift > 38 {
		return .JPX_Invalid_Codestream
	}
	tc.comps[comp].roi_shift = shift
	return .None
}

@(private="file")
_j2k_parse_poc :: proc(body: []u8, csiz: int, tc: ^_J2K_Tile_Coding, alloc: runtime.Allocator) -> Error {
	ew := 7 if csiz < 257 else 9
	if ew == 0 || len(body) % ew != 0 {
		return .JPX_Invalid_Codestream
	}
	cnt := len(body) / ew
	pocs, err := make([]_J2K_POC_Entry, cnt, alloc)
	if err != nil {
		return .Allocation_Failed
	}
	for i in 0 ..< cnt {
		b := body[i * ew:]
		rs := int(b[0])
		if csiz < 257 {
			cs := int(b[1])
			lye := int(_jpx_u16be(b[2:4]))
			re := int(b[4])
			ce := int(b[5])
			pr := b[6]
			if pr > 4 {
				delete(pocs, alloc)
				return .JPX_Invalid_Codestream
			}
			pocs[i] = {rs = rs, cs = cs, lye = lye, re = re, ce = ce, prog = _J2K_Prog_Order(pr)}
		} else {
			cs := int(_jpx_u16be(b[1:3]))
			lye := int(_jpx_u16be(b[3:5]))
			re := int(b[5])
			ce := int(_jpx_u16be(b[6:8]))
			pr := b[8]
			if pr > 4 {
				delete(pocs, alloc)
				return .JPX_Invalid_Codestream
			}
			pocs[i] = {rs = rs, cs = cs, lye = lye, re = re, ce = ce, prog = _J2K_Prog_Order(pr)}
		}
	}
	delete(tc.pocs, alloc)
	tc.pocs = pocs
	return .None
}

// ============================================================================
// Tier-2 Geometry, Tag Trees, and B.10.1 Packet Bit Reader
// ============================================================================

@(private="file")
_J2K_Tag_Node :: struct {
	parent: int, // -1 for root
	val:    i32,
	low:    i32,
	known:  bool,
}

@(private="file")
_J2K_Tag_Tree :: struct {
	w, h:  int,
	nodes: []_J2K_Tag_Node,
	// Level offsets in `nodes`: level 0 is leaves (`w x h`), root is last element.
	lvl_offsets: [16]int,
	num_levels:  int,
}

@(private="file")
_tag_tree_init :: proc(w, h: int, alloc: runtime.Allocator) -> (tt: _J2K_Tag_Tree, err: Error) {
	if w <= 0 || h <= 0 {
		return {}, .None
	}
	lw := w
	lh := h
	total := 0
	offsets: [16]int
	n_lvl := 0
	for {
		if n_lvl >= len(offsets) {
			return {}, .JPX_Invalid_Codestream
		}
		offsets[n_lvl] = total
		n_lvl += 1
		total += lw * lh
		if lw == 1 && lh == 1 {
			break
		}
		lw = (lw + 1) >> 1
		lh = (lh + 1) >> 1
	}

	nodes, nerr := make([]_J2K_Tag_Node, total, alloc)
	if nerr != nil {
		return {}, .Allocation_Failed
	}

	// Wire parent pointers
	cw := w
	ch := h
	for lvl in 0 ..< n_lvl - 1 {
		pw := (cw + 1) >> 1
		child_base := offsets[lvl]
		parent_base := offsets[lvl + 1]
		for y in 0 ..< ch {
			for x in 0 ..< cw {
				ci := child_base + y * cw + x
				pi := parent_base + (y >> 1) * pw + (x >> 1)
				nodes[ci].parent = pi
			}
		}
		cw = pw
		ch = (ch + 1) >> 1
	}
	nodes[total - 1].parent = -1

	tt = {
		w           = w,
		h           = h,
		nodes       = nodes,
		lvl_offsets = offsets,
		num_levels  = n_lvl,
	}
	return tt, .None
}

@(private="file")
_tag_tree_destroy :: proc(tt: ^_J2K_Tag_Tree, alloc: runtime.Allocator) {
	delete(tt.nodes, alloc)
	tt^ = {}
}

@(private="file")
_Pkt_Bit_Reader :: struct {
	data:      []u8,
	pos:       int,
	cur_byte:  u8,
	bits_left: u32,
	prev_ff:   bool,
}

@(private="file")
_pkt_read_bit :: #force_inline proc "contextless" (br: ^_Pkt_Bit_Reader) -> (bit: u32, ok: bool) {
	if br.bits_left == 0 {
		if br.pos >= len(br.data) {
			return 0, false
		}
		b := br.data[br.pos]
		br.pos += 1
		br.cur_byte = b
		br.bits_left = 7 if br.prev_ff else 8
		br.prev_ff = (b == 0xFF)
	}
	bit = u32((br.cur_byte >> (br.bits_left - 1)) & 1)
	br.bits_left -= 1
	return bit, true
}

@(private="file")
_pkt_read_bits :: proc "contextless" (br: ^_Pkt_Bit_Reader, n: int) -> (val: u32, ok: bool) {
	v: u32 = 0
	for _ in 0 ..< n {
		b := _pkt_read_bit(br) or_return
		v = (v << 1) | b
	}
	return v, true
}

@(private="file")
_pkt_byte_align :: #force_inline proc "contextless" (br: ^_Pkt_Bit_Reader) {
	br.bits_left = 0
	if br.prev_ff && br.pos < len(br.data) && (br.data[br.pos] & 0x80) == 0 {
		// Consume single trailing zero-stuffed byte after 0xFF at end of header (B.10.1).
		br.pos += 1
	}
	br.prev_ff = false
}

@(private="file")
_tag_tree_decode :: proc(tt: ^_J2K_Tag_Tree, br: ^_Pkt_Bit_Reader, x, y: int, threshold: i32) -> (val: i32, ok: bool) {
	if x < 0 || y < 0 || x >= tt.w || y >= tt.h {
		return 0, false
	}
	path: [16]int
	plen := 0
	cur := y * tt.w + x
	for cur >= 0 {
		path[plen] = cur
		plen += 1
		cur = tt.nodes[cur].parent
	}

	low: i32 = 0
	for i := plen - 1; i >= 0; i -= 1 {
		ni := path[i]
		nd := &tt.nodes[ni]
		if low > nd.low {
			nd.low = low
		} else {
			low = nd.low
		}
		for !nd.known && nd.low < threshold {
			bit := _pkt_read_bit(br) or_return
			if bit != 0 {
				nd.val = nd.low
				nd.known = true
			} else {
				nd.low += 1
			}
		}
		low = nd.val if nd.known else nd.low
	}
	return low, true
}

@(private="file")
_J2K_Segment :: struct {
	data:       []u8,
	num_passes: int,
}

@(private="file")
_J2K_Codeblock :: struct {
	x0, y0, x1, y1: int,
	included:       bool,
	imsbs:          int,
	lblock:         int,
	num_passes:     int,
	segments:       [dynamic]_J2K_Segment,
}

@(private="file")
_J2K_Precinct :: struct {
	incl_tree:  _J2K_Tag_Tree,
	imsbs_tree: _J2K_Tag_Tree,
	cblks:      []_J2K_Codeblock,
	cb_nx:      int,
	cb_ny:      int,
}

@(private="file")
_J2K_Subband :: struct {
	orient:         u8, // 0=LL, 1=HL, 2=LH, 3=HH
	x0, y0, x1, y1: int,
	precincts:      map[int]_J2K_Precinct,
	has_data:       bool,
	coeffs_i64:     []i64,
	coeffs_f64:     []f64,
}

@(private="file")
_J2K_Resolution :: struct {
	x0, y0, x1, y1:     int,
	npx, npy:           int,
	pr_x0_idx:          int,
	pr_y0_idx:          int,
	sb_px_step:         int,
	sb_py_step:         int,
	cbw, cbh:           int,
	empty_cbs:          bool,
	subbands:           [4]_J2K_Subband,
	num_subbands:       int,
}

@(private="file")
_J2K_Tile_Comp :: struct {
	x0, y0, x1, y1: int,
	res:            []_J2K_Resolution,
}

@(private="file")
_decode_num_passes :: proc "contextless" (br: ^_Pkt_Bit_Reader) -> (n: int, ok: bool) {
	b0 := _pkt_read_bit(br) or_return
	if b0 == 0 {
		return 1, true
	}
	b1 := _pkt_read_bit(br) or_return
	if b1 == 0 {
		return 2, true
	}
	v2 := _pkt_read_bits(br, 2) or_return
	if v2 < 3 {
		return 3 + int(v2), true
	}
	v5 := _pkt_read_bits(br, 5) or_return
	if v5 < 31 {
		return 6 + int(v5), true
	}
	v7 := _pkt_read_bits(br, 7) or_return
	return 37 + int(v7), true
}

@(private="file")
_j2k_tile_comp_init :: proc(
	tc: ^_J2K_Tile_Comp,
	tx0, ty0, tx1, ty1: int,
	ci: _J2K_Comp_Info,
	cc: _J2K_Comp_Coding,
	alloc: runtime.Allocator,
) -> Error {
	tcx0 := _jpx_ceil_div(tx0, ci.xrsiz)
	tcy0 := _jpx_ceil_div(ty0, ci.yrsiz)
	tcx1 := _jpx_ceil_div(tx1, ci.xrsiz)
	tcy1 := _jpx_ceil_div(ty1, ci.yrsiz)
	tc.x0 = tcx0
	tc.y0 = tcy0
	tc.x1 = tcx1
	tc.y1 = tcy1

	nl := cc.decomp_levels
	res_arr, rerr := make([]_J2K_Resolution, nl + 1, alloc)
	if rerr != nil {
		return .Allocation_Failed
	}
	tc.res = res_arr

	for r in 0 ..= nl {
		rs := &tc.res[r]
		shift := u32(nl - r)
		rs.x0 = _jpx_ceil_div(tcx0, 1 << shift)
		rs.y0 = _jpx_ceil_div(tcy0, 1 << shift)
		rs.x1 = _jpx_ceil_div(tcx1, 1 << shift)
		rs.y1 = _jpx_ceil_div(tcy1, 1 << shift)

		ppx := int(cc.ppx[r])
		ppy := int(cc.ppy[r])
		if rs.x1 > rs.x0 && rs.y1 > rs.y0 {
			rs.npx = _jpx_ceil_div(rs.x1, 1 << u32(ppx)) - _jpx_floor_div(rs.x0, 1 << u32(ppx))
			rs.npy = _jpx_ceil_div(rs.y1, 1 << u32(ppy)) - _jpx_floor_div(rs.y0, 1 << u32(ppy))
		}

		if r == 0 {
			rs.num_subbands = 1
			sb := &rs.subbands[0]
			sb.orient = 0
			sb.x0, sb.y0, sb.x1, sb.y1 = rs.x0, rs.y0, rs.x1, rs.y1
		} else {
			rs.num_subbands = 3
			lev := u32(nl - r + 1)
			half := 1 << (lev - 1)
			full := 1 << lev
			for b_idx in 0 ..< 3 {
				orient := u8(b_idx + 1)
				xob := 1 if (orient == 1 || orient == 3) else 0
				yob := 1 if (orient == 2 || orient == 3) else 0
				sb := &rs.subbands[b_idx]
				sb.orient = orient
				sb.x0 = _jpx_ceil_div(tcx0 - half * xob, full)
				sb.y0 = _jpx_ceil_div(tcy0 - half * yob, full)
				sb.x1 = _jpx_ceil_div(tcx1 - half * xob, full)
				sb.y1 = _jpx_ceil_div(tcy1 - half * yob, full)
			}
		}

		sb_ppx := ppx if r == 0 else max(ppx - 1, 0)
		sb_ppy := ppy if r == 0 else max(ppy - 1, 0)
		cb_exp_x := min(cc.xcb, sb_ppx)
		cb_exp_y := min(cc.ycb, sb_ppy)
		rs.cbw = 1 << u32(cb_exp_x)
		rs.cbh = 1 << u32(cb_exp_y)
		rs.sb_px_step = 1 << u32(sb_ppx)
		rs.sb_py_step = 1 << u32(sb_ppy)
		rs.pr_x0_idx = _jpx_floor_div(rs.x0, 1 << u32(ppx))
		rs.pr_y0_idx = _jpx_floor_div(rs.y0, 1 << u32(ppy))
		rs.empty_cbs = (r > 0 && (ppx == 0 || ppy == 0))
	}
	return .None
}

@(private="file")
_j2k_calc_precinct_bounds :: #force_inline proc "contextless" (
	rs: ^_J2K_Resolution,
	sb: ^_J2K_Subband,
	prec_idx: int,
) -> (px0, py0, px1, py1, cx0, cy0, nx, ny: int) {
	if rs.empty_cbs || sb.x1 <= sb.x0 || sb.y1 <= sb.y0 || rs.npx <= 0 || rs.npy <= 0 {
		return
	}
	py := prec_idx / rs.npx
	px := prec_idx % rs.npx
	px0 = max(sb.x0, (rs.pr_x0_idx + px) * rs.sb_px_step)
	py0 = max(sb.y0, (rs.pr_y0_idx + py) * rs.sb_py_step)
	px1 = min(sb.x1, (rs.pr_x0_idx + px + 1) * rs.sb_px_step)
	py1 = min(sb.y1, (rs.pr_y0_idx + py + 1) * rs.sb_py_step)
	if px1 <= px0 || py1 <= py0 {
		return
	}
	cx0 = _jpx_floor_div(px0, rs.cbw)
	cy0 = _jpx_floor_div(py0, rs.cbh)
	cx1 := _jpx_ceil_div(px1, rs.cbw)
	cy1 := _jpx_ceil_div(py1, rs.cbh)
	nx = max(cx1 - cx0, 0)
	ny = max(cy1 - cy0, 0)
	return
}

@(private="file")
_j2k_ensure_precinct :: proc(
	rs: ^_J2K_Resolution,
	sb: ^_J2K_Subband,
	prec_idx: int,
	alloc: runtime.Allocator,
) -> (pr: ^_J2K_Precinct, err: Error) {
	if prec_idx in sb.precincts {
		return &sb.precincts[prec_idx], .None
	}
	px0, py0, px1, py1, cx0, cy0, nx, ny := _j2k_calc_precinct_bounds(rs, sb, prec_idx)
	if nx <= 0 || ny <= 0 {
		return nil, .None
	}
	total_cb, ok_mul := checked_mul_int(nx, ny)
	if !ok_mul {
		return nil, .Output_Budget_Exceeded
	}
	if sb.precincts.allocator.procedure == nil {
		sb.precincts = make(map[int]_J2K_Precinct, 4, alloc)
	}
	incl := _tag_tree_init(nx, ny, alloc) or_return
	imsbs, ierr := _tag_tree_init(nx, ny, alloc)
	if ierr != .None {
		_tag_tree_destroy(&incl, alloc)
		return nil, ierr
	}
	cbs, cerr := make([]_J2K_Codeblock, total_cb, alloc)
	if cerr != nil {
		_tag_tree_destroy(&incl, alloc)
		_tag_tree_destroy(&imsbs, alloc)
		return nil, .Allocation_Failed
	}
	for cy in 0 ..< ny {
		for cx in 0 ..< nx {
			cblk := &cbs[cy * nx + cx]
			cblk.x0 = max(px0, (cx0 + cx) * rs.cbw)
			cblk.y0 = max(py0, (cy0 + cy) * rs.cbh)
			cblk.x1 = min(px1, (cx0 + cx + 1) * rs.cbw)
			cblk.y1 = min(py1, (cy0 + cy + 1) * rs.cbh)
			cblk.lblock = 3
		}
	}
	sb.precincts[prec_idx] = _J2K_Precinct{
		incl_tree  = incl,
		imsbs_tree = imsbs,
		cblks      = cbs,
		cb_nx      = nx,
		cb_ny      = ny,
	}
	return &sb.precincts[prec_idx], .None
}

@(private="file")
_j2k_tile_comp_destroy :: proc(tc: ^_J2K_Tile_Comp, alloc: runtime.Allocator) {
	for &rs in tc.res {
		for i in 0 ..< rs.num_subbands {
			sb := &rs.subbands[i]
			for _, &pr in sb.precincts {
				_tag_tree_destroy(&pr.incl_tree, alloc)
				_tag_tree_destroy(&pr.imsbs_tree, alloc)
				for &cb in pr.cblks {
					delete(cb.segments)
				}
				delete(pr.cblks, alloc)
			}
			delete(sb.precincts)
			delete(sb.coeffs_i64, alloc)
			delete(sb.coeffs_f64, alloc)
		}
	}
	delete(tc.res, alloc)
	tc^ = {}
}

@(private="file")
_j2k_parse_packet :: proc(
	tcomps: []_J2K_Tile_Comp,
	tcode: ^_J2K_Tile_Coding,
	data: []u8,
	pos: ^int,
	layer: int,
	res_idx: int,
	comp_idx: int,
	prec_idx: int,
	max_res_keep: int,
	alloc: runtime.Allocator,
) -> Error {
	if pos^ >= len(data) {
		return .None
	}
	// Optional SOP marker (FF 91 00 04 Lsop(2))
	if tcode.use_sop && pos^ + 6 <= len(data) && data[pos^] == 0xFF && data[pos^ + 1] == 0x91 {
		pos^ += 6
	}
	if pos^ >= len(data) {
		return .None
	}
	if res_idx >= len(tcomps[comp_idx].res) {
		return .None
	}
	rs := &tcomps[comp_idx].res[res_idx]
	if prec_idx < 0 || prec_idx >= rs.npx * rs.npy {
		return .None
	}

	br := _Pkt_Bit_Reader{data = data, pos = pos^}
	non_zero, ok_nz := _pkt_read_bit(&br)
	if !ok_nz {
		return .Truncated_Input
	}
	if non_zero == 0 {
		_pkt_byte_align(&br)
		if tcode.use_eph && br.pos + 2 <= len(data) && data[br.pos] == 0xFF && data[br.pos + 1] == 0x92 {
			br.pos += 2
		}
		pos^ = br.pos
		return .None
	}

	// Hostile `jpx_bloques` guard: every codeblock in a non-zero packet reads >= 1 bit in this header.
	// Reject before allocating huge precinct codeblock tables / tag trees when bits cannot exist in stream.
	total_cbs_in_pkt := 0
	rem_bytes := len(data) - br.pos
	rem_bits := rem_bytes * 8 + int(br.bits_left)
	for s_i in 0 ..< rs.num_subbands {
		sb := &rs.subbands[s_i]
		_, _, _, _, _, _, nx, ny := _j2k_calc_precinct_bounds(rs, sb, prec_idx)
		cb_cnt, ok_cb := checked_mul_int(nx, ny)
		if !ok_cb || cb_cnt > rem_bits - total_cbs_in_pkt {
			return .Truncated_Input
		}
		total_cbs_in_pkt += cb_cnt
	}

	cstyle := tcode.comps[comp_idx].cblk_style
	term_per_pass := (cstyle & 0x04) != 0 // RESTART
	bypass := (cstyle & 0x01) != 0

	Pending_Seg :: struct {
		subband:    ^_J2K_Subband,
		cblk:       ^_J2K_Codeblock,
		num_passes: int,
		length:     int,
	}
	pending := make([dynamic]Pending_Seg, 0, 16, alloc)
	defer delete(pending)

	for s_i in 0 ..< rs.num_subbands {
		sb := &rs.subbands[s_i]
		pr := _j2k_ensure_precinct(rs, sb, prec_idx, alloc) or_return
		if pr == nil {
			continue
		}
		for cy in 0 ..< pr.cb_ny {
			for cx in 0 ..< pr.cb_nx {
				cb := &pr.cblks[cy * pr.cb_nx + cx]
				incl := false
				if !cb.included {
					val, ok := _tag_tree_decode(&pr.incl_tree, &br, cx, cy, i32(layer + 1))
					if !ok {
						return .Truncated_Input
					}
					incl = val <= i32(layer)
				} else {
					bit, ok := _pkt_read_bit(&br)
					if !ok {
						return .Truncated_Input
					}
					incl = bit != 0
				}
				if !incl {
					continue
				}

				if !cb.included {
					// Decode zero bit-planes (IMSBS)
					zbp: i32 = 0
					for {
						v, ok := _tag_tree_decode(&pr.imsbs_tree, &br, cx, cy, zbp + 1)
						if !ok {
							return .Truncated_Input
						}
						if v <= zbp {
							cb.imsbs = int(v)
							break
						}
						zbp += 1
						if zbp > 64 {
							return .JPX_Invalid_Codestream
						}
					}
					cb.included = true
				}

				npasses, ok_np := _decode_num_passes(&br)
				if !ok_np {
					return .Truncated_Input
				}
				for {
					inc_b, ok_lb := _pkt_read_bit(&br)
					if !ok_lb {
						return .Truncated_Input
					}
					if inc_b == 0 {
						break
					}
					cb.lblock += 1
					if cb.lblock > 30 {
						return .JPX_Invalid_Codestream
					}
				}

				// Split into segments if RESTART or BYPASS transitions occur
				start_pass := cb.num_passes
				rem_passes := npasses
				cur_p := start_pass
				for rem_passes > 0 {
					seg_passes := rem_passes
					if term_per_pass {
						seg_passes = 1
					} else if bypass {
						// Under BYPASS, passes >= 10 toggle between raw (SPP/MRP) and MQ (Cleanup).
						if cur_p < 10 {
							seg_passes = min(rem_passes, 10 - cur_p)
						} else {
							m := (cur_p - 10) % 3
							if m < 2 {
								seg_passes = min(rem_passes, 2 - m)
							} else {
								seg_passes = 1
							}
						}
					}
					bits_len := cb.lblock + _jpx_floor_log2(seg_passes)
					seg_len, ok_len := _pkt_read_bits(&br, bits_len)
					if !ok_len {
						return .Truncated_Input
					}
					append(&pending, Pending_Seg{
						subband    = sb,
						cblk       = cb,
						num_passes = seg_passes,
						length     = int(seg_len),
					})
					cur_p += seg_passes
					rem_passes -= seg_passes
				}
				cb.num_passes += npasses
			}
		}
	}

	_pkt_byte_align(&br)
	if tcode.use_eph && br.pos + 2 <= len(data) && data[br.pos] == 0xFF && data[br.pos + 1] == 0x92 {
		br.pos += 2
	}

	body_pos := br.pos
	for seg in pending {
		if body_pos + seg.length > len(data) {
			return .Truncated_Input
		}
		if res_idx <= max_res_keep && seg.length > 0 {
			if seg.cblk.segments.allocator.procedure == nil {
				seg.cblk.segments = make([dynamic]_J2K_Segment, 0, 2, alloc)
			}
			append(&seg.cblk.segments, _J2K_Segment{
				data       = data[body_pos:body_pos + seg.length],
				num_passes = seg.num_passes,
			})
			seg.subband.has_data = true
		}
		body_pos += seg.length
	}
	pos^ = body_pos
	return .None
}

@(private="file")
_j2k_run_tier2 :: proc(
	tcomps: []_J2K_Tile_Comp,
	tcode: ^_J2K_Tile_Coding,
	tile_data: []u8,
	max_res_keep: int,
	alloc: runtime.Allocator,
) -> Error {
	if len(tile_data) == 0 {
		return .None
	}
	csiz := len(tcomps)
	max_nl := 0
	for c in 0 ..< csiz {
		if tcode.comps[c].decomp_levels > max_nl {
			max_nl = tcode.comps[c].decomp_levels
		}
	}

	// Build progression list: either POC entries or single default progression
	single_poc := [1]_J2K_POC_Entry{{
		rs   = 0,
		cs   = 0,
		lye  = tcode.num_layers,
		re   = max_nl + 1,
		ce   = csiz,
		prog = tcode.prog,
	}}
	pocs := tcode.pocs if len(tcode.pocs) > 0 else single_poc[:]

	pos := 0
	for poc in pocs {
		if pos >= len(tile_data) {
			break
		}
		rs0 := clamp(poc.rs, 0, max_nl + 1)
		re0 := clamp(poc.re, 0, max_nl + 1)
		cs0 := clamp(poc.cs, 0, csiz)
		ce0 := clamp(poc.ce, 0, csiz)
		lye := max(poc.lye, 0)
		// Guard against hostile layer counts (`jpx_tramos` with 65535 layers on short streams)
		max_layers := min(lye, tcode.num_layers)
		if max_layers <= 0 || rs0 >= re0 || cs0 >= ce0 {
			continue
		}

		switch poc.prog {
		case .LRCP:
			for l in 0 ..< max_layers {
				if pos >= len(tile_data) { break }
				for r in rs0 ..< re0 {
					if pos >= len(tile_data) { break }
					for c in cs0 ..< ce0 {
						if pos >= len(tile_data) { break }
						if r >= len(tcomps[c].res) { continue }
						np := tcomps[c].res[r].npx * tcomps[c].res[r].npy
						for p in 0 ..< np {
							if pos >= len(tile_data) { break }
							_j2k_parse_packet(tcomps, tcode, tile_data, &pos, l, r, c, p, max_res_keep, alloc) or_return
						}
					}
				}
			}
		case .RLCP:
			for r in rs0 ..< re0 {
				if pos >= len(tile_data) { break }
				for l in 0 ..< max_layers {
					if pos >= len(tile_data) { break }
					for c in cs0 ..< ce0 {
						if pos >= len(tile_data) { break }
						if r >= len(tcomps[c].res) { continue }
						np := tcomps[c].res[r].npx * tcomps[c].res[r].npy
						for p in 0 ..< np {
							if pos >= len(tile_data) { break }
							_j2k_parse_packet(tcomps, tcode, tile_data, &pos, l, r, c, p, max_res_keep, alloc) or_return
						}
					}
				}
			}
		case .RPCL, .PCRL, .CPRL:
			// Scan by resolution / component / precinct coordinates cleanly
			if poc.prog == .RPCL {
				for r in rs0 ..< re0 {
					if pos >= len(tile_data) { break }
					for c in cs0 ..< ce0 {
						if pos >= len(tile_data) { break }
						if r >= len(tcomps[c].res) { continue }
						np := tcomps[c].res[r].npx * tcomps[c].res[r].npy
						for p in 0 ..< np {
							for l in 0 ..< max_layers {
								if pos >= len(tile_data) { break }
								_j2k_parse_packet(tcomps, tcode, tile_data, &pos, l, r, c, p, max_res_keep, alloc) or_return
							}
						}
					}
				}
			} else if poc.prog == .PCRL {
				max_p := 0
				for c in cs0 ..< ce0 {
					for r in rs0 ..< min(re0, len(tcomps[c].res)) {
						max_p = max(max_p, tcomps[c].res[r].npx * tcomps[c].res[r].npy)
					}
				}
				for p in 0 ..< max_p {
					if pos >= len(tile_data) { break }
					for c in cs0 ..< ce0 {
						if pos >= len(tile_data) { break }
						for r in rs0 ..< min(re0, len(tcomps[c].res)) {
							if p >= tcomps[c].res[r].npx * tcomps[c].res[r].npy { continue }
							for l in 0 ..< max_layers {
								if pos >= len(tile_data) { break }
								_j2k_parse_packet(tcomps, tcode, tile_data, &pos, l, r, c, p, max_res_keep, alloc) or_return
							}
						}
					}
				}
			} else { // CPRL
				for c in cs0 ..< ce0 {
					if pos >= len(tile_data) { break }
					max_p := 0
					for r in rs0 ..< min(re0, len(tcomps[c].res)) {
						max_p = max(max_p, tcomps[c].res[r].npx * tcomps[c].res[r].npy)
					}
					for p in 0 ..< max_p {
						if pos >= len(tile_data) { break }
						for r in rs0 ..< min(re0, len(tcomps[c].res)) {
							if p >= tcomps[c].res[r].npx * tcomps[c].res[r].npy { continue }
							for l in 0 ..< max_layers {
								if pos >= len(tile_data) { break }
								_j2k_parse_packet(tcomps, tcode, tile_data, &pos, l, r, c, p, max_res_keep, alloc) or_return
							}
						}
					}
				}
			}
		}
	}
	return .None
}

// ============================================================================
// Tier-1 EBCOT MQ Bit-Plane Decoder (ISO 15444-1 Annex D)
// ============================================================================

// Neighbor flags (packed in u16 flags per coefficient inside padded (w+2)*(h+2) array)
@(private="file") T1_SIG_N   :: u16(1 << 0)
@(private="file") T1_SIG_NE  :: u16(1 << 1)
@(private="file") T1_SIG_E   :: u16(1 << 2)
@(private="file") T1_SIG_SE  :: u16(1 << 3)
@(private="file") T1_SIG_S   :: u16(1 << 4)
@(private="file") T1_SIG_SW  :: u16(1 << 5)
@(private="file") T1_SIG_W   :: u16(1 << 6)
@(private="file") T1_SIG_NW  :: u16(1 << 7)
@(private="file") T1_SIG     :: u16(1 << 8)
@(private="file") T1_VISIT   :: u16(1 << 9)
@(private="file") T1_REFINE  :: u16(1 << 10)
@(private="file") T1_SIGN    :: u16(1 << 11) // 1 = negative

@(private="file") T1_CTX_ZC_START  :: 0  // 0..8
@(private="file") T1_CTX_SC_START  :: 9  // 9..13
@(private="file") T1_CTX_MAG_START :: 14 // 14..16
@(private="file") T1_CTX_RLC       :: 17
@(private="file") T1_CTX_UNI       :: 18

@(private="file")
_t1_reset_contexts :: #force_inline proc "contextless" (cx: ^[19]MQ_Context) {
	cx^ = {}
	cx[0] = {state = 4, mps = 0}
	cx[T1_CTX_RLC] = {state = 3, mps = 0}
	cx[T1_CTX_UNI] = {state = 46, mps = 0}
}

@(private="file")
_t1_update_sig :: #force_inline proc "contextless" (flags: []u16, stride, x, y: int, neg: u32) {
	idx := (y + 1) * stride + (x + 1)
	flags[idx] |= T1_SIG | (T1_SIGN if neg != 0 else 0)
	flags[idx - stride - 1] |= T1_SIG_SE
	flags[idx - stride]     |= T1_SIG_S
	flags[idx - stride + 1] |= T1_SIG_SW
	flags[idx - 1]          |= T1_SIG_E
	flags[idx + 1]          |= T1_SIG_W
	flags[idx + stride - 1] |= T1_SIG_NE
	flags[idx + stride]     |= T1_SIG_N
	flags[idx + stride + 1] |= T1_SIG_NW
}

// Lookup ZC context (0..8) from neighbor flags and subband orientation (`0=LL/LH`, `1=HL`, `2=HH`? Wait: orient 0=LL,1=HL,2=LH,3=HH).
@(private="file")
_t1_zc_ctx :: #force_inline proc "contextless" (f: u16, orient: u8) -> u32 {
	n  := 1 if (f & T1_SIG_N)  != 0 else 0
	s  := 1 if (f & T1_SIG_S)  != 0 else 0
	w  := 1 if (f & T1_SIG_W)  != 0 else 0
	e  := 1 if (f & T1_SIG_E)  != 0 else 0
	nw := 1 if (f & T1_SIG_NW) != 0 else 0
	ne := 1 if (f & T1_SIG_NE) != 0 else 0
	sw := 1 if (f & T1_SIG_SW) != 0 else 0
	se := 1 if (f & T1_SIG_SE) != 0 else 0

	if orient == 3 { // HH
		hv := n + s + w + e
		diag := nw + ne + sw + se
		if diag == 0 {
			if hv == 0 { return 0 }
			if hv == 1 { return 1 }
			return 2
		} else if diag == 1 {
			if hv == 0 { return 3 }
			if hv == 1 { return 4 }
			return 5
		} else if diag == 2 {
			if hv == 0 { return 6 }
			return 7
		}
		return 8
	}

	h := (n + s) if orient == 1 else (w + e) // Primary for HL is vertical (N+S), for LL/LH is horizontal (W+E)!
	v := (w + e) if orient == 1 else (n + s)
	diag := nw + ne + sw + se

	if h == 0 {
		if v == 0 {
			if diag == 0 { return 0 }
			if diag == 1 { return 1 }
			return 2
		}
		if v == 1 { return 3 }
		return 4
	}
	if h == 1 {
		if v == 0 {
			if diag == 0 { return 5 }
			return 6
		}
		return 7
	}
	return 8
}

// Sign coding context & XOR prediction bit (ISO 15444-1 Table D.2 / D.3)
@(private="file")
_t1_sc_ctx :: #force_inline proc "contextless" (flags: []u16, stride, x, y: int) -> (ctx_id: u32, xorbit: u32) {
	idx := (y + 1) * stride + (x + 1)
	fn := flags[idx - stride]
	fs := flags[idx + stride]
	fw := flags[idx - 1]
	fe := flags[idx + 1]

	hc := 0
	if (fw & T1_SIG) != 0 { hc += -1 if (fw & T1_SIGN) != 0 else 1 }
	if (fe & T1_SIG) != 0 { hc += -1 if (fe & T1_SIGN) != 0 else 1 }
	vc := 0
	if (fn & T1_SIG) != 0 { vc += -1 if (fn & T1_SIGN) != 0 else 1 }
	if (fs & T1_SIG) != 0 { vc += -1 if (fs & T1_SIGN) != 0 else 1 }

	hc = clamp(hc, -1, 1)
	vc = clamp(vc, -1, 1)

	if hc == 0 {
		switch vc {
		case -1: return T1_CTX_SC_START + 1, 1
		case 0:  return T1_CTX_SC_START + 0, 0
		case 1:  return T1_CTX_SC_START + 1, 0
		}
	}
	if hc > 0 {
		switch vc {
		case -1: return T1_CTX_SC_START + 2, 0
		case 0:  return T1_CTX_SC_START + 3, 0
		case 1:  return T1_CTX_SC_START + 4, 0
		}
	}
	// hc < 0
	switch vc {
	case -1: return T1_CTX_SC_START + 4, 1
	case 0:  return T1_CTX_SC_START + 3, 1
	case 1:  return T1_CTX_SC_START + 2, 1
	}
	return T1_CTX_SC_START, 0
}

@(private="file")
_Raw_Pass_Reader :: struct {
	data:      []u8,
	pos:       int,
	cur_byte:  u8,
	bits_left: u32,
	prev_ff:   bool,
}

@(private="file")
_raw_read_bit :: #force_inline proc "contextless" (r: ^_Raw_Pass_Reader) -> u32 {
	if r.bits_left == 0 {
		if r.pos < len(r.data) {
			b := r.data[r.pos]
			r.pos += 1
			r.cur_byte = b
			r.bits_left = 7 if r.prev_ff else 8
			r.prev_ff = (b == 0xFF)
		} else {
			return 0
		}
	}
	bit := u32((r.cur_byte >> (r.bits_left - 1)) & 1)
	r.bits_left -= 1
	return bit
}

@(private="file")
_j2k_decode_codeblock :: proc(
	cb: ^_J2K_Codeblock,
	orient: u8,
	cstyle: u8,
	total_bps: int,
	roi_shift: int,
	is_reversible: bool,
	step_scale: f64,
	out_i64: []i64,
	out_f64: []f64,
	sb_x0, sb_y0, sb_w: int,
	alloc: runtime.Allocator,
) -> Error {
	w := cb.x1 - cb.x0
	h := cb.y1 - cb.y0
	if w <= 0 || h <= 0 || len(cb.segments) == 0 || cb.num_passes == 0 {
		return .None
	}
	if w * h > MAX_J2K_CB_AREA {
		return .Output_Budget_Exceeded
	}

	stride := w + 2
	flags_len := stride * (h + 2)
	flags, ferr := make([]u16, flags_len, alloc)
	if ferr != nil {
		return .Allocation_Failed
	}
	defer delete(flags, alloc)

	mags, merr := make([]u32, w * h, alloc)
	if merr != nil {
		return .Allocation_Failed
	}
	defer delete(mags, alloc)

	bypass := (cstyle & 0x01) != 0
	reset := (cstyle & 0x02) != 0
	causal := (cstyle & 0x08) != 0
	segmark := (cstyle & 0x20) != 0

	// Determine total concatenated bytes when not per-pass terminated so single MQ sees all data.
	all_bytes: []u8
	all_owned := false
	defer if all_owned {
		delete(all_bytes, alloc)
	}
	if !bypass && (cstyle & 0x04) == 0 {
		if len(cb.segments) == 1 {
			all_bytes = cb.segments[0].data
		} else {
			tot := 0
			for s in cb.segments {
				tot += len(s.data)
			}
			buf, berr := make([]u8, tot, alloc)
			if berr != nil {
				return .Allocation_Failed
			}
			all_owned = true
			p := 0
			for s in cb.segments {
				copy(buf[p:], s.data)
				p += len(s.data)
			}
			all_bytes = buf
		}
	}

	cx: [19]MQ_Context
	_t1_reset_contexts(&cx)

	mq: MQ_Decoder
	raw: _Raw_Pass_Reader
	using_single_mq := (!bypass && (cstyle & 0x04) == 0)
	if using_single_mq {
		mq_init(&mq, all_bytes)
	}

	seg_idx := 0
	seg_pass_rem := 0
	pass_idx := 0
	pass_type := 2 // Pass 0 starts with Cleanup pass
	bp := total_bps - 1 - cb.imsbs
	if bp < 0 {
		return .None
	}
	last_bp := bp

	mask_causal := proc "contextless" (f: u16, local_y: int, causal: bool) -> u16 {
		if causal && local_y == 3 {
			return f & ~(T1_SIG_S | T1_SIG_SW | T1_SIG_SE)
		}
		return f
	}

	for pass_idx < cb.num_passes && bp >= 0 {
		last_bp = bp
		is_raw_pass := bypass && pass_idx >= 10 && pass_type != 2

		if !using_single_mq {
			for seg_pass_rem == 0 {
				if seg_idx >= len(cb.segments) {
					break
				}
				s := cb.segments[seg_idx]
				seg_idx += 1
				if s.num_passes <= 0 {
					continue
				}
				seg_pass_rem = s.num_passes
				if is_raw_pass {
					raw = {data = s.data}
				} else {
					mq_init(&mq, s.data)
				}
			}
			if seg_pass_rem == 0 {
				break
			}
			seg_pass_rem -= 1
		}

		one := u32(1) << u32(bp)

		switch pass_type {
		case 0: // Significance Propagation Pass (SPP)
			for y0 := 0; y0 < h; y0 += 4 {
				ymax := min(y0 + 4, h)
				for x in 0 ..< w {
					for y := y0; y < ymax; y += 1 {
						idx := (y + 1) * stride + (x + 1)
						f := mask_causal(flags[idx], y - y0, causal)
						if (f & T1_SIG) == 0 && (f & (T1_SIG_N | T1_SIG_NE | T1_SIG_E | T1_SIG_SE | T1_SIG_S | T1_SIG_SW | T1_SIG_W | T1_SIG_NW)) != 0 {
							flags[idx] |= T1_VISIT
							bit: u32
							if is_raw_pass {
								bit = _raw_read_bit(&raw)
							} else {
								zc := _t1_zc_ctx(f, orient)
								bit = u32(mq_decode(&mq, &cx[zc]))
							}
							if bit != 0 {
								mags[y * w + x] |= one
								neg: u32
								if is_raw_pass {
									neg = _raw_read_bit(&raw)
								} else {
									sc_ctx, xbit := _t1_sc_ctx(flags, stride, x, y)
									neg = u32(mq_decode(&mq, &cx[sc_ctx])) ~ xbit
								}
								_t1_update_sig(flags, stride, x, y, neg)
							}
						}
					}
				}
			}
		case 1: // Magnitude Refinement Pass (MRP)
			for y0 := 0; y0 < h; y0 += 4 {
				ymax := min(y0 + 4, h)
				for x in 0 ..< w {
					for y := y0; y < ymax; y += 1 {
						idx := (y + 1) * stride + (x + 1)
						f := flags[idx]
						if (f & T1_SIG) != 0 && (f & T1_VISIT) == 0 {
							bit: u32
							if is_raw_pass {
								bit = _raw_read_bit(&raw)
							} else {
								fc := mask_causal(f, y - y0, causal)
								mctx: u32
								if (f & T1_REFINE) != 0 {
									mctx = T1_CTX_MAG_START + 2
								} else if (fc & (T1_SIG_N | T1_SIG_NE | T1_SIG_E | T1_SIG_SE | T1_SIG_S | T1_SIG_SW | T1_SIG_W | T1_SIG_NW)) != 0 {
									mctx = T1_CTX_MAG_START + 1
								} else {
									mctx = T1_CTX_MAG_START
								}
								bit = u32(mq_decode(&mq, &cx[mctx]))
							}
							flags[idx] |= T1_REFINE
							if bit != 0 {
								mags[y * w + x] |= one
							}
						}
					}
				}
			}
		case 2: // Cleanup Pass
			for y0 := 0; y0 < h; y0 += 4 {
				ymax := min(y0 + 4, h)
				for x in 0 ..< w {
					start_y := y0
					if ymax - y0 == 4 {
						// Check if all 4 vertical pixels have zero neighbors and weren't visited/significant
						can_rlc := true
						for yy := 0; yy < 4; yy += 1 {
							f := mask_causal(flags[(y0 + yy + 1) * stride + (x + 1)], yy, causal)
							if (f & (T1_SIG | T1_VISIT | T1_SIG_N | T1_SIG_NE | T1_SIG_E | T1_SIG_SE | T1_SIG_S | T1_SIG_SW | T1_SIG_W | T1_SIG_NW)) != 0 {
								can_rlc = false
								break
							}
						}
						if can_rlc {
							has_one := mq_decode(&mq, &cx[T1_CTX_RLC])
							if has_one == 0 {
								continue
							}
							r_hi := u32(mq_decode(&mq, &cx[T1_CTX_UNI]))
							r_lo := u32(mq_decode(&mq, &cx[T1_CTX_UNI]))
							first := int((r_hi << 1) | r_lo)
							y := y0 + first
							mags[y * w + x] |= one
							sc_ctx, xbit := _t1_sc_ctx(flags, stride, x, y)
							neg := u32(mq_decode(&mq, &cx[sc_ctx])) ~ xbit
							_t1_update_sig(flags, stride, x, y, neg)
							start_y = y + 1
						}
					}

					for y := start_y; y < ymax; y += 1 {
						idx := (y + 1) * stride + (x + 1)
						f := flags[idx]
						if (f & (T1_SIG | T1_VISIT)) == 0 {
							fc := mask_causal(f, y - y0, causal)
							zc := _t1_zc_ctx(fc, orient)
							if mq_decode(&mq, &cx[zc]) != 0 {
								mags[y * w + x] |= one
								sc_ctx, xbit := _t1_sc_ctx(flags, stride, x, y)
								neg := u32(mq_decode(&mq, &cx[sc_ctx])) ~ xbit
								_t1_update_sig(flags, stride, x, y, neg)
							}
						}
						flags[idx] &= ~T1_VISIT
					}
				}
			}
			// Clear any remaining T1_VISIT bits on partial stripes or RLC fast-path
			for y in 0 ..< h {
				for x in 0 ..< w {
					flags[(y + 1) * stride + (x + 1)] &= ~T1_VISIT
				}
			}
			if segmark {
				for _ in 0 ..< 4 {
					_ = mq_decode(&mq, &cx[T1_CTX_UNI])
				}
			}
		}

		if reset {
			_t1_reset_contexts(&cx)
		}
		pass_idx += 1
		if pass_type == 2 {
			bp -= 1
			pass_type = 0
		} else {
			pass_type += 1
		}
	}

	// Store reconstructed coefficients into parent subband buffer
	roi_thresh := u32(1) << u32(roi_shift) if roi_shift > 0 && roi_shift < 31 else u32(0)
	for y in 0 ..< h {
		gy := (cb.y0 + y) - sb_y0
		for x in 0 ..< w {
			gx := (cb.x0 + x) - sb_x0
			m := mags[y * w + x]
			if roi_shift > 0 && roi_thresh != 0 && m >= roi_thresh {
				m >>= u32(roi_shift)
			}
			neg := (flags[(y + 1) * stride + (x + 1)] & T1_SIGN) != 0
			if is_reversible {
				v := i64(m)
				if neg {
					v = -v
				}
				out_i64[gy * sb_w + gx] = v
			} else {
				fv: f64 = 0
				if m != 0 {
					mid := f64(u64(1) << u32(last_bp)) * 0.5
					fv = (f64(m) + mid) * step_scale
					if neg {
						fv = -fv
					}
				}
				out_f64[gy * sb_w + gx] = fv
			}
		}
	}
	return .None
}

// ============================================================================
// Inverse DWT (5-3 Reversible & 9-7 Irreversible, ISO 15444-1 Annex F)
// ============================================================================

@(private="file")
_j2k_mirrored_idx :: #force_inline proc "contextless" (i, n: int) -> int {
	if n <= 1 {
		return 0
	}
	idx := i
	period := 2 * (n - 1)
	if idx < 0 {
		idx = -idx
	}
	if idx >= period {
		idx %= period
	}
	if idx >= n {
		idx = period - idx
	}
	return idx
}

@(private="file")
_idwt_53_1d :: proc(out: []i64, l_in, h_in: []i64, i0, i1: int, scratch: []i64) {
	n := i1 - i0
	if n <= 0 {
		return
	}
	if n == 1 {
		if (i0 & 1) == 0 {
			out[0] = l_in[0] if len(l_in) > 0 else 0
		} else {
			out[0] = (h_in[0] >> 1) if len(h_in) > 0 else 0
		}
		return
	}

	// Interleave L (even global pos) and H (odd global pos) into signal-domain scratch[0..n).
	l_start := _jpx_ceil_div(i0, 2)
	h_start := _jpx_floor_div(i0, 2)
	for pos in i0 ..< i1 {
		if (pos & 1) == 0 {
			li := (pos >> 1) - l_start
			scratch[pos - i0] = l_in[li] if li >= 0 && li < len(l_in) else 0
		} else {
			hi := (pos >> 1) - h_start
			scratch[pos - i0] = h_in[hi] if hi >= 0 && hi < len(h_in) else 0
		}
	}

	ext := #force_inline proc "contextless" (s: []i64, idx, n: int) -> i64 {
		return s[_j2k_mirrored_idx(idx, n)]
	}

	even_parity := (i0 & 1) == 0
	// Step 1: update even global positions from mirrored odd neighbors
	for j := 0 if even_parity else 1; j < n; j += 2 {
		scratch[j] -= (ext(scratch, j - 1, n) + ext(scratch, j + 1, n) + 2) >> 2
	}
	// Step 2: update odd global positions from mirrored even neighbors
	for j := 1 if even_parity else 0; j < n; j += 2 {
		scratch[j] += (ext(scratch, j - 1, n) + ext(scratch, j + 1, n)) >> 1
	}

	copy(out[:n], scratch[:n])
}

@(private="file")
_idwt_97_1d :: proc(out: []f64, l_in, h_in: []f64, i0, i1: int, scratch: []f64) {
	n := i1 - i0
	if n <= 0 {
		return
	}
	if n == 1 {
		if (i0 & 1) == 0 {
			out[0] = l_in[0] if len(l_in) > 0 else 0
		} else {
			out[0] = (h_in[0] * 0.5) if len(h_in) > 0 else 0
		}
		return
	}

	ALPHA :: -1.586134342059924
	BETA  :: -0.052980118572961
	GAMMA ::  0.882911075530934
	DELTA ::  0.443506852043971
	K     ::  1.230174104914001
	INV_K ::  1.0 / K

	// Interleave scaled L and H samples into scratch[0..n)
	for pos in i0 ..< i1 {
		if (pos & 1) == 0 {
			li := (pos >> 1) - _jpx_ceil_div(i0, 2)
			scratch[pos - i0] = (l_in[li] * K) if li >= 0 && li < len(l_in) else 0
		} else {
			hi := (pos >> 1) - _jpx_floor_div(i0, 2)
			scratch[pos - i0] = (h_in[hi] * INV_K) if hi >= 0 && hi < len(h_in) else 0
		}
	}

	even_parity := (i0 & 1) == 0

	// Symmetric lifting helper with half-sample/whole-sample extension over scratch[0..n)
	ext := #force_inline proc "contextless" (s: []f64, idx, n: int) -> f64 {
		return s[_j2k_mirrored_idx(idx, n)]
	}

	// Reverse Step 4: subtract DELTA on even positions
	for j := 0 if even_parity else 1; j < n; j += 2 {
		scratch[j] -= DELTA * (ext(scratch, j - 1, n) + ext(scratch, j + 1, n))
	}
	// Reverse Step 3: subtract GAMMA on odd positions
	for j := 1 if even_parity else 0; j < n; j += 2 {
		scratch[j] -= GAMMA * (ext(scratch, j - 1, n) + ext(scratch, j + 1, n))
	}
	// Reverse Step 2: subtract BETA on even positions
	for j := 0 if even_parity else 1; j < n; j += 2 {
		scratch[j] -= BETA * (ext(scratch, j - 1, n) + ext(scratch, j + 1, n))
	}
	// Reverse Step 1: subtract ALPHA on odd positions
	for j := 1 if even_parity else 0; j < n; j += 2 {
		scratch[j] -= ALPHA * (ext(scratch, j - 1, n) + ext(scratch, j + 1, n))
	}

	copy(out[:n], scratch[:n])
}

// ============================================================================
// Tile & Component Reconstruction + Color Conversion
// ============================================================================

@(private="file")
_j2k_decode_tile_comp :: proc(
	tc: ^_J2K_Tile_Comp,
	cc: _J2K_Comp_Coding,
	prec: int,
	max_res_keep: int,
	alloc: runtime.Allocator,
) -> (out_i64: []i64, out_f64: []f64, out_w, out_h: int, err: Error) {
	is_rev := cc.transform == 1
	target_r := clamp(max_res_keep, 0, cc.decomp_levels)
	rs0 := &tc.res[0]
	out_w = tc.res[target_r].x1 - tc.res[target_r].x0
	out_h = tc.res[target_r].y1 - tc.res[target_r].y0
	if out_w <= 0 || out_h <= 0 {
		return nil, nil, 0, 0, .None
	}

	// Decode only subbands up to `target_r` that actually received packet data.
	for r in 0 ..= target_r {
		rs := &tc.res[r]
		for s_i in 0 ..< rs.num_subbands {
			sb := &rs.subbands[s_i]
			sb_w := sb.x1 - sb.x0
			sb_h := sb.y1 - sb.y0
			if sb_w <= 0 || sb_h <= 0 || !sb.has_data {
				continue
			}

			// Determine step index in QCD/QCC table
			step_idx := 0 if r == 0 else 1 + (r - 1) * 3 + s_i
			if cc.qstyle == 1 && cc.num_steps > 0 {
				step_idx = 0
			}
			eps := 8
			man := 0
			if step_idx < cc.num_steps {
				eps = cc.steps[step_idx].exp
				man = cc.steps[step_idx].man
				if cc.qstyle == 1 && r > 0 {
					eps = max(cc.steps[0].exp - (r - 1), 0)
				}
			}

			lev := (cc.decomp_levels - r) if r == 0 else (cc.decomp_levels - r + 1)
			log_gain := 0 if sb.orient == 0 else (1 if (sb.orient == 1 || sb.orient == 2) else 2)
			r_b := prec + log_gain
			total_bps := cc.guard_bits + eps - 1

			step_scale: f64 = 1.0
			if !is_rev {
				step_scale = math.ldexp(1.0 + f64(man) / 2048.0, r_b - eps)
			}

			if is_rev {
				buf, aerr := make([]i64, sb_w * sb_h, alloc)
				if aerr != nil {
					return nil, nil, 0, 0, .Allocation_Failed
				}
				sb.coeffs_i64 = buf
			} else {
				buf, aerr := make([]f64, sb_w * sb_h, alloc)
				if aerr != nil {
					return nil, nil, 0, 0, .Allocation_Failed
				}
				sb.coeffs_f64 = buf
			}

			for _, &pr in sb.precincts {
				for &cb in pr.cblks {
					_j2k_decode_codeblock(
						&cb,
						sb.orient,
						cc.cblk_style,
						total_bps,
						cc.roi_shift,
						is_rev,
						step_scale,
						sb.coeffs_i64,
						sb.coeffs_f64,
						sb.x0,
						sb.y0,
						sb_w,
						alloc,
					) or_return
				}
			}
			_ = lev
		}
	}

	// Build LL_0 only if non-empty, then apply 2D IDWT skipping completely empty resolution levels.
	ll_w := rs0.x1 - rs0.x0
	ll_h := rs0.y1 - rs0.y0
	if is_rev {
		cur: []i64
		cur_has_data := rs0.subbands[0].has_data
		if cur_has_data && ll_w > 0 && ll_h > 0 && len(rs0.subbands[0].coeffs_i64) == ll_w * ll_h {
			cur = make([]i64, ll_w * ll_h, alloc)
			copy(cur, rs0.subbands[0].coeffs_i64)
		} else {
			cur_has_data = false
		}
		defer if err != .None {
			delete(cur, alloc)
		}

		for r in 1 ..= target_r {
			rs := &tc.res[r]
			nw := rs.x1 - rs.x0
			nh := rs.y1 - rs.y0
			hl := &rs.subbands[0]
			lh := &rs.subbands[1]
			hh := &rs.subbands[2]
			if nw <= 0 || nh <= 0 || (!cur_has_data && !hl.has_data && !lh.has_data && !hh.has_data) {
				delete(cur, alloc)
				cur = nil
				cur_has_data = false
				ll_w, ll_h = nw, nh
				continue
			}
			if cur == nil && ll_w > 0 && ll_h > 0 {
				cur = make([]i64, ll_w * ll_h, alloc)
			}
			next := _j2k_idwt_53_level(cur, ll_w, ll_h, rs, nw, nh, hl, lh, hh, alloc) or_return
			delete(cur, alloc)
			cur = next
			cur_has_data = true
			ll_w, ll_h = nw, nh
		}
		return cur, nil, ll_w, ll_h, .None
	} else {
		cur: []f64
		cur_has_data := rs0.subbands[0].has_data
		if cur_has_data && ll_w > 0 && ll_h > 0 && len(rs0.subbands[0].coeffs_f64) == ll_w * ll_h {
			cur = make([]f64, ll_w * ll_h, alloc)
			copy(cur, rs0.subbands[0].coeffs_f64)
		} else {
			cur_has_data = false
		}
		defer if err != .None {
			delete(cur, alloc)
		}

		for r in 1 ..= target_r {
			rs := &tc.res[r]
			nw := rs.x1 - rs.x0
			nh := rs.y1 - rs.y0
			hl := &rs.subbands[0]
			lh := &rs.subbands[1]
			hh := &rs.subbands[2]
			if nw <= 0 || nh <= 0 || (!cur_has_data && !hl.has_data && !lh.has_data && !hh.has_data) {
				delete(cur, alloc)
				cur = nil
				cur_has_data = false
				ll_w, ll_h = nw, nh
				continue
			}
			if cur == nil && ll_w > 0 && ll_h > 0 {
				cur = make([]f64, ll_w * ll_h, alloc)
			}
			next := _j2k_idwt_97_level(cur, ll_w, ll_h, rs, nw, nh, hl, lh, hh, alloc) or_return
			delete(cur, alloc)
			cur = next
			cur_has_data = true
			ll_w, ll_h = nw, nh
		}
		return nil, cur, ll_w, ll_h, .None
	}
}

@(private="file")
_j2k_idwt_53_level :: proc(
	cur: []i64,
	ll_w, ll_h: int,
	rs: ^_J2K_Resolution,
	nw, nh: int,
	hl, lh, hh: ^_J2K_Subband,
	alloc: runtime.Allocator,
) -> (next: []i64, err: Error) {
	hl_w := hl.x1 - hl.x0
	hl_h := hl.y1 - hl.y0
	lh_w := lh.x1 - lh.x0
	lh_h := lh.y1 - lh.y0
	hh_w := hh.x1 - hh.x0
	hh_h := hh.y1 - hh.y0

	ll_vert := make([]i64, ll_w * nh, alloc)
	hl_vert := make([]i64, hl_w * nh, alloc)
	defer {
		delete(ll_vert, alloc)
		delete(hl_vert, alloc)
	}

	col_l := make([]i64, max(ll_h, hl_h), alloc)
	col_h := make([]i64, max(lh_h, hh_h), alloc)
	col_out := make([]i64, nh, alloc)
	col_scr := make([]i64, max(nh, nw), alloc)
	defer {
		delete(col_l, alloc)
		delete(col_h, alloc)
		delete(col_out, alloc)
		delete(col_scr, alloc)
	}

	for x in 0 ..< ll_w {
		for y in 0 ..< ll_h { col_l[y] = cur[y * ll_w + x] }
		for y in 0 ..< lh_h {
			col_h[y] = lh.coeffs_i64[y * lh_w + x] if x < lh_w && len(lh.coeffs_i64) > 0 else 0
		}
		_idwt_53_1d(col_out, col_l[:ll_h], col_h[:lh_h], rs.y0, rs.y1, col_scr)
		for y in 0 ..< nh { ll_vert[y * ll_w + x] = col_out[y] }
	}
	for x in 0 ..< hl_w {
		for y in 0 ..< hl_h {
			col_l[y] = hl.coeffs_i64[y * hl_w + x] if len(hl.coeffs_i64) > 0 else 0
		}
		for y in 0 ..< hh_h {
			col_h[y] = hh.coeffs_i64[y * hh_w + x] if x < hh_w && len(hh.coeffs_i64) > 0 else 0
		}
		_idwt_53_1d(col_out, col_l[:hl_h], col_h[:hh_h], rs.y0, rs.y1, col_scr)
		for y in 0 ..< nh { hl_vert[y * hl_w + x] = col_out[y] }
	}

	out, oerr := make([]i64, nw * nh, alloc)
	if oerr != nil {
		return nil, .Allocation_Failed
	}
	for y in 0 ..< nh {
		l_row := ll_vert[y * ll_w:y * ll_w + ll_w] if ll_w > 0 else nil
		h_row := hl_vert[y * hl_w:y * hl_w + hl_w] if hl_w > 0 else nil
		_idwt_53_1d(out[y * nw:y * nw + nw], l_row, h_row, rs.x0, rs.x1, col_scr)
	}
	return out, .None
}

@(private="file")
_j2k_idwt_97_level :: proc(
	cur: []f64,
	ll_w, ll_h: int,
	rs: ^_J2K_Resolution,
	nw, nh: int,
	hl, lh, hh: ^_J2K_Subband,
	alloc: runtime.Allocator,
) -> (next: []f64, err: Error) {
	hl_w := hl.x1 - hl.x0
	hl_h := hl.y1 - hl.y0
	lh_w := lh.x1 - lh.x0
	lh_h := lh.y1 - lh.y0
	hh_w := hh.x1 - hh.x0
	hh_h := hh.y1 - hh.y0

	ll_vert := make([]f64, ll_w * nh, alloc)
	hl_vert := make([]f64, hl_w * nh, alloc)
	defer {
		delete(ll_vert, alloc)
		delete(hl_vert, alloc)
	}
	col_l := make([]f64, max(ll_h, hl_h), alloc)
	col_h := make([]f64, max(lh_h, hh_h), alloc)
	col_out := make([]f64, nh, alloc)
	col_scr := make([]f64, max(nh, nw), alloc)
	defer {
		delete(col_l, alloc)
		delete(col_h, alloc)
		delete(col_out, alloc)
		delete(col_scr, alloc)
	}

	for x in 0 ..< ll_w {
		for y in 0 ..< ll_h { col_l[y] = cur[y * ll_w + x] }
		for y in 0 ..< lh_h {
			col_h[y] = lh.coeffs_f64[y * lh_w + x] if x < lh_w && len(lh.coeffs_f64) > 0 else 0
		}
		_idwt_97_1d(col_out, col_l[:ll_h], col_h[:lh_h], rs.y0, rs.y1, col_scr)
		for y in 0 ..< nh { ll_vert[y * ll_w + x] = col_out[y] }
	}
	for x in 0 ..< hl_w {
		for y in 0 ..< hl_h {
			col_l[y] = hl.coeffs_f64[y * hl_w + x] if len(hl.coeffs_f64) > 0 else 0
		}
		for y in 0 ..< hh_h {
			col_h[y] = hh.coeffs_f64[y * hh_w + x] if x < hh_w && len(hh.coeffs_f64) > 0 else 0
		}
		_idwt_97_1d(col_out, col_l[:hl_h], col_h[:hh_h], rs.y0, rs.y1, col_scr)
		for y in 0 ..< nh { hl_vert[y * hl_w + x] = col_out[y] }
	}

	out, oerr := make([]f64, nw * nh, alloc)
	if oerr != nil {
		return nil, .Allocation_Failed
	}
	for y in 0 ..< nh {
		l_row := ll_vert[y * ll_w:y * ll_w + ll_w] if ll_w > 0 else nil
		h_row := hl_vert[y * hl_w:y * hl_w + hl_w] if hl_w > 0 else nil
		_idwt_97_1d(out[y * nw:y * nw + nw], l_row, h_row, rs.x0, rs.x1, col_scr)
	}
	return out, .None
}

// ============================================================================
// Main J2K Codestream & JPXDecode Entry Points
// ============================================================================

@(private="file")
_j2k_decode_codestream :: proc(
	cs: []u8,
	max_output_bytes: int,
	discard_levels: int,
	jp2: ^_JP2_Container_Info,
	alloc: runtime.Allocator,
) -> (res: JPX_Image_Result, err: Error) {
	if len(cs) < 4 || cs[0] != 0xFF || cs[1] != 0x4F || cs[2] != 0xFF || cs[3] != 0x51 {
		return {}, .JPX_Invalid_Codestream
	}

	pos := 2
	// Read SIZ marker (must immediately follow SOC)
	if pos + 4 > len(cs) || cs[pos] != 0xFF || cs[pos + 1] != 0x51 {
		return {}, .JPX_Invalid_Codestream
	}
	lsiz := int(_jpx_u16be(cs[pos + 2:pos + 4]))
	if lsiz < 41 || pos + 2 + lsiz > len(cs) {
		return {}, .JPX_Invalid_Codestream
	}
	sb := cs[pos + 4:pos + 2 + lsiz]
	pos += 2 + lsiz

	xsiz   := int(_jpx_u32be(sb[2:6]))
	ysiz   := int(_jpx_u32be(sb[6:10]))
	xosiz  := int(_jpx_u32be(sb[10:14]))
	yosiz  := int(_jpx_u32be(sb[14:18]))
	xtsiz  := int(_jpx_u32be(sb[18:22]))
	ytsiz  := int(_jpx_u32be(sb[22:26]))
	xtosiz := int(_jpx_u32be(sb[26:30]))
	ytosiz := int(_jpx_u32be(sb[30:34]))
	csiz   := int(_jpx_u16be(sb[34:36]))

	if csiz <= 0 || csiz > MAX_J2K_COMPONENTS || 36 + csiz * 3 != len(sb) {
		return {}, .JPX_Invalid_Codestream
	}
	if xtsiz <= 0 || ytsiz <= 0 || xsiz <= xosiz || ysiz <= yosiz || xtosiz > xosiz || ytosiz > yosiz || xtsiz + xtosiz <= xosiz || ytsiz + ytosiz <= yosiz {
		return {}, .JPX_Invalid_Codestream
	}

	comps, cerr := make([]_J2K_Comp_Info, csiz, alloc)
	if cerr != nil {
		return {}, .Allocation_Failed
	}
	defer delete(comps, alloc)

	max_prec := 0
	any_signed := false
	for c in 0 ..< csiz {
		ssiz := sb[36 + c * 3]
		xr := int(sb[36 + c * 3 + 1])
		yr := int(sb[36 + c * 3 + 2])
		if xr <= 0 || yr <= 0 {
			return {}, .JPX_Invalid_Codestream
		}
		prec := int(ssiz & 0x7F) + 1
		if prec <= 0 || prec > 16 {
			return {}, .JPX_Unsupported
		}
		sgn := (ssiz & 0x80) != 0
		comps[c] = {precision = prec, is_signed = sgn, xrsiz = xr, yrsiz = yr}
		if prec > max_prec {
			max_prec = prec
		}
		if sgn {
			any_signed = true
		}
	}

	// Guard against empty components (`jpx_componente_vacio`) before subband allocation
	for c in 0 ..< csiz {
		cw := _jpx_ceil_div(xsiz, comps[c].xrsiz) - _jpx_ceil_div(xosiz, comps[c].xrsiz)
		ch := _jpx_ceil_div(ysiz, comps[c].yrsiz) - _jpx_ceil_div(yosiz, comps[c].yrsiz)
		if cw <= 0 || ch <= 0 {
			return {}, .JPX_Invalid_Codestream
		}
	}

	ntx := _jpx_ceil_div(xsiz - xtosiz, xtsiz)
	nty := _jpx_ceil_div(ysiz - ytosiz, ytsiz)
	num_tiles, ok_nt := checked_mul_int(ntx, nty)
	if ntx <= 0 || nty <= 0 || !ok_nt || num_tiles > MAX_J2K_TILES {
		return {}, .Output_Budget_Exceeded
	}

	def_c := _J2K_Comp_Coding{decomp_levels = 5, xcb = 4, ycb = 4}
	def_comps, dc_err := make([]_J2K_Comp_Coding, csiz, alloc)
	if dc_err != nil {
		return {}, .Allocation_Failed
	}
	for &dc in def_comps {
		dc = def_c
	}
	main_tc := _J2K_Tile_Coding{comps = def_comps, num_layers = 1}
	defer _j2k_coding_destroy(&main_tc, alloc)

	// Parse main header markers up to first SOT or EOC
	saw_cod := false
	saw_qcd := false
	for pos + 2 <= len(cs) {
		m := _jpx_u16be(cs[pos:pos + 2])
		if m == 0xFF90 || m == 0xFFD9 {
			break
		}
		pos += 2
		if (m & 0xFF00) != 0xFF00 {
			return {}, .JPX_Invalid_Codestream
		}
		if pos + 2 > len(cs) {
			return {}, .Truncated_Input
		}
		mlen := int(_jpx_u16be(cs[pos:pos + 2]))
		if mlen < 2 || pos + mlen > len(cs) {
			return {}, .JPX_Invalid_Codestream
		}
		body := cs[pos + 2:pos + mlen]
		pos += mlen

		switch m {
		case 0xFF52: // COD
			_j2k_parse_cod(body, &def_c, &main_tc) or_return
			saw_cod = true
		case 0xFF53: // COC
			_j2k_parse_coc(body, csiz, &main_tc) or_return
		case 0xFF5C: // QCD
			_j2k_parse_quant(body, -1, &main_tc) or_return
			saw_qcd = true
		case 0xFF5D: // QCC
			cw := 1 if csiz < 257 else 2
			if len(body) < cw + 1 {
				return {}, .JPX_Invalid_Codestream
			}
			comp := int(body[0]) if cw == 1 else int(_jpx_u16be(body[0:2]))
			_j2k_parse_quant(body[cw:], comp, &main_tc) or_return
		case 0xFF5E: // RGN
			_j2k_parse_rgn(body, csiz, &main_tc) or_return
		case 0xFF5F: // POC
			_j2k_parse_poc(body, csiz, &main_tc, alloc) or_return
		}
	}

	if !saw_cod || !saw_qcd {
		return {}, .JPX_Invalid_Codestream
	}

	// Determine effective output dimensions & verify strict max_output_bytes BEFORE allocating tile maps or pixels!
	eff_discard := clamp(discard_levels, 0, main_tc.comps[0].decomp_levels)
	out_w := _jpx_ceil_div(xsiz, 1 << u32(eff_discard)) - _jpx_ceil_div(xosiz, 1 << u32(eff_discard))
	out_h := _jpx_ceil_div(ysiz, 1 << u32(eff_discard)) - _jpx_ceil_div(yosiz, 1 << u32(eff_discard))
	if out_w <= 0 || out_h <= 0 {
		return {}, .JPX_Invalid_Codestream
	}

	out_channels := csiz
	out_prec := max_prec
	if jp2 != nil && jp2.palette.present && csiz == 1 {
		out_channels = jp2.palette.num_cols
		for b in jp2.palette.col_bits {
			if int(b) > out_prec {
				out_prec = int(b)
			}
		}
	}
	if out_prec <= 0 || out_prec > 16 {
		return {}, .JPX_Unsupported
	}
	stored_depth := 16 if out_prec > 8 else 8
	bytes_per_sample := 2 if stored_depth == 16 else 1

	px_cnt, ok_wh := checked_mul_int(out_w, out_h)
	ch_cnt, ok_ch := checked_mul_int(px_cnt, out_channels)
	out_bytes, ok_ob := checked_mul_int(ch_cnt, bytes_per_sample)
	if !ok_wh || !ok_ch || !ok_ob || out_bytes > max_output_bytes {
		return {}, .Output_Budget_Exceeded
	}

	tile_codings := make(map[int]_J2K_Tile_Coding, 16, alloc)
	tile_parts := make(map[int][dynamic]_J2K_Tile_Part, 16, alloc)
	defer {
		for _, &tc_v in tile_codings {
			_j2k_coding_destroy(&tc_v, alloc)
		}
		delete(tile_codings)
		for _, &tp_v in tile_parts {
			delete(tp_v)
		}
		delete(tile_parts)
	}

	// Scan SOT/SOD tile-parts across the codestream
	for pos + 2 <= len(cs) {
		m := _jpx_u16be(cs[pos:pos + 2])
		if m == 0xFFD9 {
			pos += 2
			break
		}
		if m != 0xFF90 {
			return {}, .JPX_Invalid_Codestream
		}
		if pos + 12 > len(cs) {
			return {}, .Truncated_Input
		}
		lsot := int(_jpx_u16be(cs[pos + 2:pos + 4]))
		if lsot != 10 {
			return {}, .JPX_Invalid_Codestream
		}
		isot := int(_jpx_u16be(cs[pos + 4:pos + 6]))
		psot := int(_jpx_u32be(cs[pos + 6:pos + 10]))
		if isot < 0 || isot >= num_tiles {
			return {}, .JPX_Invalid_Codestream
		}
		tile_part_start := pos
		tile_part_end := len(cs)
		if psot > 0 {
			if psot < 14 || tile_part_start + psot > len(cs) {
				return {}, .JPX_Invalid_Codestream
			}
			tile_part_end = tile_part_start + psot
		}

		pos += 12 // End of SOT header

		// Share main_tc by default (`jpx_teselas` guard); clone into tile_codings[isot] ONLY on override.
		ensure_tile_coding := proc(tile_codings: ^map[int]_J2K_Tile_Coding, main_tc: ^_J2K_Tile_Coding, isot: int, alloc: runtime.Allocator) -> (res: ^_J2K_Tile_Coding, err: Error) {
			if isot in tile_codings^ {
				return &tile_codings^[isot], .None
			}
			cloned := _j2k_coding_clone(main_tc, alloc) or_return
			tile_codings^[isot] = cloned
			return &tile_codings^[isot], .None
		}

		// Parse optional tile-part header markers until SOD (FF 93)
		found_sod := false
		for pos + 2 <= tile_part_end {
			tm := _jpx_u16be(cs[pos:pos + 2])
			pos += 2
			if tm == 0xFF93 {
				found_sod = true
				break
			}
			if (tm & 0xFF00) != 0xFF00 || pos + 2 > tile_part_end {
				return {}, .JPX_Invalid_Codestream
			}
			tmlen := int(_jpx_u16be(cs[pos:pos + 2]))
			if tmlen < 2 || pos + tmlen > tile_part_end {
				return {}, .JPX_Invalid_Codestream
			}
			tbody := cs[pos + 2:pos + tmlen]
			pos += tmlen
			switch tm {
			case 0xFF52:
				tc := ensure_tile_coding(&tile_codings, &main_tc, isot, alloc) or_return
				_j2k_parse_cod(tbody, &def_c, tc) or_return
			case 0xFF53:
				tc := ensure_tile_coding(&tile_codings, &main_tc, isot, alloc) or_return
				_j2k_parse_coc(tbody, csiz, tc) or_return
			case 0xFF5C:
				tc := ensure_tile_coding(&tile_codings, &main_tc, isot, alloc) or_return
				_j2k_parse_quant(tbody, -1, tc) or_return
			case 0xFF5D:
				cw := 1 if csiz < 257 else 2
				if len(tbody) < cw + 1 { return {}, .JPX_Invalid_Codestream }
				tc := ensure_tile_coding(&tile_codings, &main_tc, isot, alloc) or_return
				_j2k_parse_quant(tbody[cw:], int(tbody[0]) if cw == 1 else int(_jpx_u16be(tbody[0:2])), tc) or_return
			case 0xFF5E:
				tc := ensure_tile_coding(&tile_codings, &main_tc, isot, alloc) or_return
				_j2k_parse_rgn(tbody, csiz, tc) or_return
			case 0xFF5F:
				tc := ensure_tile_coding(&tile_codings, &main_tc, isot, alloc) or_return
				_j2k_parse_poc(tbody, csiz, tc, alloc) or_return
			}
		}
		if !found_sod {
			return {}, .JPX_Invalid_Codestream
		}
		data_end := tile_part_end
		if psot == 0 && data_end >= pos + 2 && cs[data_end - 2] == 0xFF && cs[data_end - 1] == 0xD9 {
			data_end -= 2
		}
		if !(isot in tile_parts) {
			tile_parts[isot] = make([dynamic]_J2K_Tile_Part, 0, 2, alloc)
		}
		tp_list := &tile_parts[isot]
		append(tp_list, _J2K_Tile_Part{payload = cs[pos:data_end]})
		pos = tile_part_end
	}

	pixels, px_err := make([]u8, out_bytes, alloc)
	if px_err != nil {
		return {}, .Allocation_Failed
	}
	defer if err != .None {
		delete(pixels, alloc)
	}

	// Reusable per-tile component buffers so empty tiles in high-tile-count images (`jpx_teselas`) allocate nothing.
	comp_i64 := make([][]i64, csiz, alloc)
	comp_f64 := make([][]f64, csiz, alloc)
	comp_w := make([]int, csiz, alloc)
	comp_h := make([]int, csiz, alloc)
	vals := make([]f64, csiz, alloc)
	defer {
		for c in 0 ..< csiz {
			delete(comp_i64[c], alloc)
			delete(comp_f64[c], alloc)
		}
		delete(comp_i64, alloc)
		delete(comp_f64, alloc)
		delete(comp_w, alloc)
		delete(comp_h, alloc)
		delete(vals, alloc)
	}
	px16 := slice.reinterpret([]u16, pixels) if stored_depth == 16 else nil

	// Decode one tile at a time (`tile-based` memory bounding; scoped in helper so per-tile buffers free immediately)
	for ty in 0 ..< nty {
		for tx in 0 ..< ntx {
			tidx := ty * ntx + tx
			tx0 := max(xosiz, xtosiz + tx * xtsiz)
			ty0 := max(yosiz, ytosiz + ty * ytsiz)
			tx1 := min(xsiz, xtosiz + (tx + 1) * xtsiz)
			ty1 := min(ysiz, ytosiz + (ty + 1) * ytsiz)
			if tx1 <= tx0 || ty1 <= ty0 {
				continue
			}
			tcode := &tile_codings[tidx] if (tidx in tile_codings) else &main_tc
			parts, _ := tile_parts[tidx]
			_j2k_decode_and_write_tile(
				tx0, ty0, tx1, ty1, xosiz, yosiz, eff_discard,
				out_w, out_h, out_channels, out_prec, stored_depth,
				comps, tcode, parts[:], jp2,
				comp_i64, comp_f64, comp_w, comp_h, vals,
				pixels, px16, alloc,
			) or_return
		}
	}

	cspace := JPX_Color_Space.Unknown
	icc_out: []u8
	if jp2 != nil {
		cspace = jp2.color_space
		icc_out = jp2.icc_profile
		jp2.icc_profile = nil
	} else {
		switch out_channels {
		case 1: cspace = .Gray
		case 3: cspace = .RGB
		case 4: cspace = .CMYK
		}
	}

	return JPX_Image_Result{
		width       = out_w,
		height      = out_h,
		channels    = out_channels,
		precision   = out_prec,
		depth       = stored_depth,
		is_signed   = any_signed,
		color_space = cspace,
		icc_profile = icc_out,
		pixels      = pixels,
		allocator   = alloc,
	}, .None
}

decode_jpx :: proc(
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_JPX_PARAMS,
	allocator := context.allocator,
) -> (res: JPX_Image_Result, err: Error) {
	if max_output_bytes < 0 || params.discard_levels < 0 {
		return {}, .Invalid_Options
	}
	if len(src) < 4 {
		return {}, .Truncated_Input
	}

	// Raw J2K codestream starts with SOC (FF 4F) + SIZ (FF 51)
	if src[0] == 0xFF && src[1] == 0x4F {
		return _j2k_decode_codestream(src, max_output_bytes, params.discard_levels, nil, allocator)
	}

	// Otherwise parse JP2 box structure (`jP  ` signature + `jp2h` + `jp2c`)
	info := _jp2_parse_boxes(src, allocator) or_return
	defer _jp2_info_destroy(&info, allocator)

	return _j2k_decode_codestream(info.codestream, max_output_bytes, params.discard_levels, &info, allocator)
}

@(private="file")
_j2k_decode_and_write_tile :: proc(
	tx0, ty0, tx1, ty1, xosiz, yosiz, eff_discard: int,
	out_w, out_h, out_channels, out_prec, stored_depth: int,
	comps: []_J2K_Comp_Info,
	tcode: ^_J2K_Tile_Coding,
	parts: []_J2K_Tile_Part,
	jp2: ^_JP2_Container_Info,
	comp_i64: [][]i64,
	comp_f64: [][]f64,
	comp_w, comp_h: []int,
	vals: []f64,
	pixels: []u8,
	px16: []u16,
	alloc: runtime.Allocator,
) -> Error {
	csiz := len(comps)
	tile_stream: []u8
	owned_ts: []u8
	defer if owned_ts != nil { delete(owned_ts, alloc) }
	if len(parts) == 1 {
		tile_stream = parts[0].payload
	} else if len(parts) > 1 {
		tot := 0
		for p in parts {
			next_tot, ok_t := checked_add_int(tot, len(p.payload))
			if !ok_t {
				return .Output_Budget_Exceeded
			}
			tot = next_tot
		}
		buf, berr := make([]u8, tot, alloc)
		if berr != nil {
			return .Allocation_Failed
		}
		owned_ts = buf
		off := 0
		for p in parts {
			copy(buf[off:], p.payload)
			off += len(p.payload)
		}
		tile_stream = buf
	}

	defer if len(tile_stream) > 0 {
		for c in 0 ..< csiz {
			delete(comp_i64[c], alloc)
			delete(comp_f64[c], alloc)
			comp_i64[c] = nil
			comp_f64[c] = nil
			comp_w[c] = 0
			comp_h[c] = 0
		}
	}

	if len(tile_stream) > 0 {
		tcomps, tc_err := make([]_J2K_Tile_Comp, csiz, alloc)
		if tc_err != nil {
			return .Allocation_Failed
		}
		defer {
			for &tc in tcomps {
				_j2k_tile_comp_destroy(&tc, alloc)
			}
			delete(tcomps, alloc)
		}
		for c in 0 ..< csiz {
			_j2k_tile_comp_init(&tcomps[c], tx0, ty0, tx1, ty1, comps[c], tcode.comps[c], alloc) or_return
		}
		max_res_keep := 0
		for c in 0 ..< csiz {
			max_res_keep = max(max_res_keep, clamp(tcode.comps[c].decomp_levels - eff_discard, 0, tcode.comps[c].decomp_levels))
		}
		_j2k_run_tier2(tcomps, tcode, tile_stream, max_res_keep, alloc) or_return
		for c in 0 ..< csiz {
			target_r := clamp(tcode.comps[c].decomp_levels - eff_discard, 0, tcode.comps[c].decomp_levels)
			comp_i64[c], comp_f64[c], comp_w[c], comp_h[c] = _j2k_decode_tile_comp(
				&tcomps[c],
				tcode.comps[c],
				comps[c].precision,
				target_r,
				alloc,
			) or_return
		}
	}

	tr_x0 := _jpx_ceil_div(tx0, 1 << u32(eff_discard)) - _jpx_ceil_div(xosiz, 1 << u32(eff_discard))
	tr_y0 := _jpx_ceil_div(ty0, 1 << u32(eff_discard)) - _jpx_ceil_div(yosiz, 1 << u32(eff_discard))
	tr_x1 := _jpx_ceil_div(tx1, 1 << u32(eff_discard)) - _jpx_ceil_div(xosiz, 1 << u32(eff_discard))
	tr_y1 := _jpx_ceil_div(ty1, 1 << u32(eff_discard)) - _jpx_ceil_div(yosiz, 1 << u32(eff_discard))
	tw := tr_x1 - tr_x0
	th := tr_y1 - tr_y0
	if tw <= 0 || th <= 0 {
		return .None
	}

	use_mct := (tcode.mct != 0 && csiz >= 3)
	is_sycc := (!use_mct && jp2 != nil && jp2.color_space == .sYCC && csiz >= 3)
	use_pal := (jp2 != nil && jp2.palette.present && csiz == 1)

	for ly in 0 ..< th {
		gy := tr_y0 + ly
		if gy < 0 || gy >= out_h { continue }
		for lx in 0 ..< tw {
			gx := tr_x0 + lx
			if gx < 0 || gx >= out_w { continue }

			for c in 0 ..< csiz {
				sx := min((lx * comp_w[c]) / max(tw, 1), max(comp_w[c] - 1, 0))
				sy := min((ly * comp_h[c]) / max(th, 1), max(comp_h[c] - 1, 0))
				idx := sy * comp_w[c] + sx
				if tcode.comps[c].transform == 1 {
					vals[c] = f64(comp_i64[c][idx]) if idx < len(comp_i64[c]) else 0
				} else {
					vals[c] = comp_f64[c][idx] if idx < len(comp_f64[c]) else 0
				}
			}

			if use_mct {
				if tcode.comps[0].transform == 1 {
					y0 := i64(math.round(vals[0]))
					u0 := i64(math.round(vals[1]))
					v0 := i64(math.round(vals[2]))
					g := y0 - ((u0 + v0) >> 2)
					vals[0] = f64(v0 + g)
					vals[1] = f64(g)
					vals[2] = f64(u0 + g)
				} else {
					y0, cb, cr := vals[0], vals[1], vals[2]
					vals[0] = y0 + 1.402 * cr
					vals[1] = y0 - 0.34413 * cb - 0.71414 * cr
					vals[2] = y0 + 1.772 * cb
				}
			}

			for c in 0 ..< csiz {
				if !comps[c].is_signed {
					vals[c] += f64(int(1) << u32(comps[c].precision - 1))
				}
				maxv := f64((int(1) << u32(comps[c].precision)) - 1)
				vals[c] = clamp(vals[c], 0.0, maxv)
			}

			if is_sycc {
				y0 := vals[0]
				cb := vals[1] - 128.0
				cr := vals[2] - 128.0
				vals[0] = clamp(y0 + 1.402 * cr, 0.0, 255.0)
				vals[1] = clamp(y0 - 0.344136 * cb - 0.714136 * cr, 0.0, 255.0)
				vals[2] = clamp(y0 + 1.772 * cb, 0.0, 255.0)
			}

			out_base := (gy * out_w + gx) * out_channels
			if use_pal {
				pidx := clamp(int(math.round(vals[0])), 0, jp2.palette.num_entries - 1)
				for ch in 0 ..< out_channels {
					pv := clamp(int(jp2.palette.entries[pidx * jp2.palette.num_cols + ch]), 0, (1 << u32(out_prec)) - 1)
					if stored_depth == 8 {
						pixels[out_base + ch] = u8(pv)
					} else {
						px16[out_base + ch] = u16(pv)
					}
				}
			} else {
				for ch in 0 ..< out_channels {
					iv := clamp(int(math.round(vals[ch])), 0, (int(1) << u32(comps[ch].precision)) - 1)
					if stored_depth == 8 {
						pixels[out_base + ch] = u8(iv)
					} else {
						px16[out_base + ch] = u16(iv)
					}
				}
			}
		}
	}
	return .None
}
