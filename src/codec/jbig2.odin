// Pure-Odin ISO/IEC 14492 / ITU-T T.88 (JBIG2Decode) decoder in 1-bit/pixel buffers
// with strict output byte budgets, cycle/self-ref guards, and bomb protection.
package haydee_codec

import "base:runtime"
import "core:bytes"
import "core:mem"

MAX_JBIG2_WIDTH         :: 1_000_000
MAX_JBIG2_COLLECTIVE_W  :: 16_777_216
MAX_JBIG2_GRAY_BYTES    :: 128 * 1024 * 1024
MAX_JBIG2_SEGMENTS      :: 65_536
MAX_JBIG2_REFERRED      :: 4096
MAX_JBIG2_SYMBOLS       :: 300_000
MAX_JBIG2_PAGE_SYMBOLS  :: 524_288
MAX_JBIG2_CUSTOM_TABLES :: 256

// ============================================================================
// 1-bit/pixel Packed Bitmap (MSB-first, internal polarity: 0 = white, 1 = black)
// ============================================================================

JBIG2_Bitmap :: struct {
	// Only immutable symbols re-exported by other dictionaries share data.
	// References never cross decoder states or threads.
	owners:    ^int,
	width:     int,
	height:    int,
	row_bytes: int,
	data:      []u8,
	allocator: runtime.Allocator,
}

JBIG2_Combine_Op :: enum u8 {
	Or      = 0,
	And     = 1,
	Xor     = 2,
	Xnor    = 3,
	Replace = 4,
}

@(private="file")
_jbig2_bmp_create :: proc(w, h: int, fill_one: bool, allocator: runtime.Allocator, max_w := MAX_JBIG2_WIDTH) -> (bmp: JBIG2_Bitmap, err: Error) {
	if w < 0 || h < 0 || w > max_w {
		return {}, .Output_Budget_Exceeded
	}
	rb := (w + 7) / 8
	total, ok := checked_mul_int(rb, h)
	if !ok {
		return {}, .Output_Budget_Exceeded
	}
	data, aerr := make([]u8, total, allocator)
	if aerr != nil {
		return {}, .Allocation_Failed
	}
	if fill_one && total > 0 {
		mem.set(raw_data(data), 0xFF, total)
		rem := w & 7
		if rem != 0 {
			mask := u8(0xFF) << u32(8 - rem)
			for y in 0 ..< h {
				data[y * rb + rb - 1] &= mask
			}
		}
	}
	return JBIG2_Bitmap{
		width     = w,
		height    = h,
		row_bytes = rb,
		data      = data,
		allocator = allocator,
	}, .None
}

bmp_destroy :: proc(bmp: ^JBIG2_Bitmap) {
	_jbig2_bmp_destroy(bmp)
}

@(private="file")
_jbig2_bmp_destroy :: proc(bmp: ^JBIG2_Bitmap) {
	if bmp == nil {
		return
	}
	if bmp.owners != nil {
		bmp.owners^ -= 1
		if bmp.owners^ > 0 {
			bmp^ = {}
			return
		}
		free(bmp.owners, bmp.allocator)
	}
	if bmp.data != nil {
		alloc := bmp.allocator if bmp.allocator.procedure != nil else context.allocator
		delete(bmp.data, alloc)
	}
	bmp^ = {}
}

@(private="file")
_jbig2_bmp_get :: #force_inline proc "contextless" (b: ^JBIG2_Bitmap, x, y: int) -> u8 {
	if x < 0 || y < 0 || x >= b.width || y >= b.height {
		return 0
	}
	return (b.data[y * b.row_bytes + (x >> 3)] >> u32(7 - (x & 7))) & 1
}

@(private="file")
_jbig2_bmp_set :: #force_inline proc "contextless" (b: ^JBIG2_Bitmap, x, y: int, val: u8) {
	if x < 0 || y < 0 || x >= b.width || y >= b.height {
		return
	}
	idx := y * b.row_bytes + (x >> 3)
	bit := u8(1) << u32(7 - (x & 7))
	if val != 0 {
		b.data[idx] |= bit
	} else {
		b.data[idx] &= ~bit
	}
}

@(private="file")
_jbig2_bmp_blit :: proc(dst, src: ^JBIG2_Bitmap, dst_x, dst_y: int, op: JBIG2_Combine_Op) {
	if src == nil || dst == nil || src.width <= 0 || src.height <= 0 {
		return
	}
	x0 := max(0, dst_x)
	y0 := max(0, dst_y)
	x1 := min(dst.width, dst_x + src.width)
	y1 := min(dst.height, dst_y + src.height)
	if x0 >= x1 || y0 >= y1 {
		return
	}

	if op == .Or && (dst_x & 7) == 0 && x0 == dst_x && x1 - x0 == src.width && src.row_bytes > 0 {
		byte_off := x0 >> 3
		full_bytes := src.width >> 3
		rem := src.width & 7
		for y in y0 ..< y1 {
			sy := y - dst_y
			drow := dst.data[y * dst.row_bytes + byte_off:]
			srow := src.data[sy * src.row_bytes:]
			for i in 0 ..< full_bytes {
				drow[i] |= srow[i]
			}
			if rem != 0 {
				mask := u8(0xFF) << u32(8 - rem)
				drow[full_bytes] |= srow[full_bytes] & mask
			}
		}
		return
	}

	for y in y0 ..< y1 {
		sy := y - dst_y
		for x in x0 ..< x1 {
			sx := x - dst_x
			sv := _jbig2_bmp_get(src, sx, sy)
			dv := _jbig2_bmp_get(dst, x, y)
			res: u8
			switch op {
			case .Or:      res = dv | sv
			case .And:     res = dv & sv
			case .Xor:     res = dv ~ sv
			case .Xnor:    res = (dv ~ sv) ~ 1
			case .Replace: res = sv
			}
			_jbig2_bmp_set(dst, x, y, res)
		}
	}
}

// ============================================================================
// Standard & Custom Huffman Tables (ITU-T T.88 Annex B)
// ============================================================================

@(private="file")
JBIG2_Huff_Line :: struct {
	prefix_len: u8,
	range_len:  u8,
	is_lower:   bool,
	is_oob:     bool,
	range_low:  i32,
	code:       u32,
}

@(private="file")
JBIG2_Huff_Table :: struct {
	has_oob:  bool,
	lines:    []JBIG2_Huff_Line,
	sorted:   []int,
	min_code: [33]i64,
	max_code: [33]i64,
	val_ptr:  [33]int,
	owned:    bool,
}

// Helper macro-like constructors for static Annex B tables.
@(private="file")
_HL :: proc "contextless" (plen, rlen: u8, low: i32) -> JBIG2_Huff_Line {
	return {prefix_len = plen, range_len = rlen, range_low = low}
}
@(private="file")
_HLO :: proc "contextless" (plen, rlen: u8, low: i32) -> JBIG2_Huff_Line {
	return {prefix_len = plen, range_len = rlen, is_lower = true, range_low = low}
}
@(private="file")
_HOOB :: proc "contextless" (plen: u8) -> JBIG2_Huff_Line {
	return {prefix_len = plen, is_oob = true}
}

@(private="file", rodata)
_B1_LINES := [?]JBIG2_Huff_Line{
	{1, 4, false, false, 0, 0b0},
	{2, 8, false, false, 16, 0b10},
	{3, 16, false, false, 272, 0b110},
	{3, 32, false, false, 65808, 0b111},
}

@(private="file", rodata)
_B2_LINES := [?]JBIG2_Huff_Line{
	{1, 0, false, false, 0, 0b0},
	{2, 0, false, false, 1, 0b10},
	{3, 0, false, false, 2, 0b110},
	{4, 3, false, false, 3, 0b1110},
	{5, 6, false, false, 11, 0b11110},
	{6, 0, false, true,  0,  0b111110},
	{6, 32, false, false, 75, 0b111111},
}

@(private="file", rodata)
_B3_LINES := [?]JBIG2_Huff_Line{
	{8, 8, true,  false, -256, 0b11111110},
	{1, 0, false, false, 0,    0b0},
	{2, 0, false, false, 1,    0b10},
	{3, 0, false, false, 2,    0b110},
	{4, 3, false, false, 3,    0b1110},
	{5, 6, false, false, 11,   0b11110},
	{8, 32, true, false, -257, 0b11111100},
	{7, 0, false, true,  0,    0b111110}, // Wait: verify codes dynamically via canonical builder!
	{8, 32, false, false, 75,  0b11111101},
}

// Rather than hardcoding binary codes manually for B.1..B.15, ITU-T T.88 assigns
// canonical Huffman codes strictly from prefix_len! Let's build canonical codes at @init!

@(private="file")
_build_canonical_huff_tbl :: proc "contextless" (tbl: ^JBIG2_Huff_Table, sorted_buf: []int) {
	MAX_PREFLEN :: 32
	bl_count: [MAX_PREFLEN + 1]u32
	for l in tbl.lines {
		if l.prefix_len > 0 && int(l.prefix_len) <= MAX_PREFLEN {
			bl_count[l.prefix_len] += 1
		}
	}
	next_code: [MAX_PREFLEN + 1]u32
	code: u32 = 0
	cur_ptr := 0
	for bits in 1 ..= MAX_PREFLEN {
		code = (code + bl_count[bits - 1]) << 1
		next_code[bits] = code
		tbl.val_ptr[bits] = cur_ptr
		if bl_count[bits] > 0 {
			tbl.min_code[bits] = i64(code)
			tbl.max_code[bits] = i64(code) + i64(bl_count[bits]) - 1
			cur_ptr += int(bl_count[bits])
		} else {
			tbl.min_code[bits] = 0
			tbl.max_code[bits] = -1
		}
	}
	fill_pos := tbl.val_ptr
	for &l, i in tbl.lines {
		plen := int(l.prefix_len)
		if plen > 0 && plen <= MAX_PREFLEN {
			l.code = next_code[plen]
			next_code[plen] += 1
			if fill_pos[plen] < len(sorted_buf) {
				sorted_buf[fill_pos[plen]] = i
				fill_pos[plen] += 1
			}
		}
	}
	tbl.sorted = sorted_buf
}

@(private="file") _b1_tbl := [4]JBIG2_Huff_Line{
	{prefix_len=1, range_len=4, range_low=0},
	{prefix_len=2, range_len=8, range_low=16},
	{prefix_len=3, range_len=16, range_low=272},
	{prefix_len=3, range_len=32, range_low=65808},
}
@(private="file") _b2_tbl := [7]JBIG2_Huff_Line{
	{prefix_len=1, range_len=0, range_low=0},
	{prefix_len=2, range_len=0, range_low=1},
	{prefix_len=3, range_len=0, range_low=2},
	{prefix_len=4, range_len=3, range_low=3},
	{prefix_len=5, range_len=6, range_low=11},
	{prefix_len=6, range_len=32, range_low=75},
	{prefix_len=6, is_oob=true},
}
@(private="file") _b3_tbl := [9]JBIG2_Huff_Line{
	{prefix_len=8, range_len=8, is_lower=true, range_low=-256},
	{prefix_len=1, range_len=0, range_low=0},
	{prefix_len=2, range_len=0, range_low=1},
	{prefix_len=3, range_len=0, range_low=2},
	{prefix_len=4, range_len=3, range_low=3},
	{prefix_len=5, range_len=6, range_low=11},
	{prefix_len=8, range_len=32, is_lower=true, range_low=-257},
	{prefix_len=7, range_len=32, range_low=75},
	{prefix_len=6, is_oob=true},
}
@(private="file") _b4_tbl := [6]JBIG2_Huff_Line{
	{prefix_len=1, range_len=0, range_low=1},
	{prefix_len=2, range_len=0, range_low=2},
	{prefix_len=3, range_len=0, range_low=3},
	{prefix_len=4, range_len=3, range_low=4},
	{prefix_len=5, range_len=6, range_low=12},
	{prefix_len=5, range_len=32, range_low=76},
}
@(private="file") _b5_tbl := [8]JBIG2_Huff_Line{
	{prefix_len=7, range_len=8, is_lower=true, range_low=-255},
	{prefix_len=1, range_len=0, range_low=1},
	{prefix_len=2, range_len=0, range_low=2},
	{prefix_len=3, range_len=0, range_low=3},
	{prefix_len=4, range_len=3, range_low=4},
	{prefix_len=5, range_len=6, range_low=12},
	{prefix_len=7, range_len=32, is_lower=true, range_low=-256},
	{prefix_len=6, range_len=32, range_low=76},
}
@(private="file") _b6_tbl := [15]JBIG2_Huff_Line{
	{prefix_len=5, range_len=10, range_low=-2048},
	{prefix_len=4, range_len=9, range_low=-1024},
	{prefix_len=4, range_len=8, range_low=-512},
	{prefix_len=4, range_len=7, range_low=-256},
	{prefix_len=5, range_len=6, range_low=-128},
	{prefix_len=5, range_len=5, range_low=-64},
	{prefix_len=4, range_len=5, range_low=-32},
	{prefix_len=2, range_len=7, range_low=0},
	{prefix_len=3, range_len=7, range_low=128},
	{prefix_len=3, range_len=8, range_low=256},
	{prefix_len=4, range_len=9, range_low=512},
	{prefix_len=4, range_len=10, range_low=1024},
	{prefix_len=6, range_len=32, is_lower=true, range_low=-2049},
	{prefix_len=6, range_len=32, range_low=2048},
	{prefix_len=0, range_len=0}, // unused
}
@(private="file") _b7_tbl := [15]JBIG2_Huff_Line{
	{prefix_len=4, range_len=9, range_low=-1024},
	{prefix_len=3, range_len=8, range_low=-512},
	{prefix_len=4, range_len=7, range_low=-256},
	{prefix_len=5, range_len=6, range_low=-128},
	{prefix_len=5, range_len=5, range_low=-64},
	{prefix_len=4, range_len=5, range_low=-32},
	{prefix_len=4, range_len=5, range_low=0},
	{prefix_len=5, range_len=5, range_low=32},
	{prefix_len=5, range_len=6, range_low=64},
	{prefix_len=4, range_len=7, range_low=128},
	{prefix_len=3, range_len=8, range_low=256},
	{prefix_len=3, range_len=9, range_low=512},
	{prefix_len=3, range_len=10, range_low=1024},
	{prefix_len=5, range_len=32, is_lower=true, range_low=-1025},
	{prefix_len=5, range_len=32, range_low=2048},
}
@(private="file") _b8_tbl := [22]JBIG2_Huff_Line{
	{prefix_len=8, range_len=3, range_low=-15},
	{prefix_len=9, range_len=1, range_low=-7},
	{prefix_len=8, range_len=1, range_low=-5},
	{prefix_len=9, range_len=0, range_low=-3},
	{prefix_len=7, range_len=0, range_low=-2},
	{prefix_len=4, range_len=0, range_low=-1},
	{prefix_len=2, range_len=1, range_low=0},
	{prefix_len=5, range_len=0, range_low=2},
	{prefix_len=6, range_len=0, range_low=3},
	{prefix_len=3, range_len=4, range_low=4},
	{prefix_len=6, range_len=1, range_low=20},
	{prefix_len=4, range_len=4, range_low=22},
	{prefix_len=4, range_len=5, range_low=38},
	{prefix_len=5, range_len=6, range_low=70},
	{prefix_len=5, range_len=7, range_low=134},
	{prefix_len=6, range_len=7, range_low=262},
	{prefix_len=7, range_len=8, range_low=390},
	{prefix_len=6, range_len=10, range_low=646},
	{prefix_len=9, range_len=32, is_lower=true, range_low=-16},
	{prefix_len=9, range_len=32, range_low=1670},
	{prefix_len=2, is_oob=true},
	{prefix_len=0, range_len=0},
}
@(private="file") _b9_tbl := [21]JBIG2_Huff_Line{
	{prefix_len=8, range_len=4, range_low=-31},
	{prefix_len=9, range_len=2, range_low=-15},
	{prefix_len=8, range_len=2, range_low=-11},
	{prefix_len=9, range_len=1, range_low=-7},
	{prefix_len=7, range_len=1, range_low=-5},
	{prefix_len=4, range_len=1, range_low=-3},
	{prefix_len=3, range_len=1, range_low=-1},
	{prefix_len=3, range_len=1, range_low=1},
	{prefix_len=5, range_len=1, range_low=3},
	{prefix_len=6, range_len=1, range_low=5},
	{prefix_len=3, range_len=5, range_low=7},
	{prefix_len=6, range_len=2, range_low=39},
	{prefix_len=4, range_len=5, range_low=43},
	{prefix_len=4, range_len=6, range_low=75},
	{prefix_len=5, range_len=7, range_low=139},
	{prefix_len=5, range_len=8, range_low=267},
	{prefix_len=6, range_len=8, range_low=523},
	{prefix_len=7, range_len=9, range_low=779},
	{prefix_len=6, range_len=11, range_low=1291},
	{prefix_len=9, range_len=32, is_lower=true, range_low=-32},
	{prefix_len=9, range_len=32, range_low=3339},
	// Note: B.9 has OOB? Check B.9 in T.88: B.9 has 22 lines with OOB len=2! Let's add OOB in init!
}
@(private="file") _b9_full_tbl := [22]JBIG2_Huff_Line{
	{prefix_len=8, range_len=4, range_low=-31},
	{prefix_len=9, range_len=2, range_low=-15},
	{prefix_len=8, range_len=2, range_low=-11},
	{prefix_len=9, range_len=1, range_low=-7},
	{prefix_len=7, range_len=1, range_low=-5},
	{prefix_len=4, range_len=1, range_low=-3},
	{prefix_len=3, range_len=1, range_low=-1},
	{prefix_len=3, range_len=1, range_low=1},
	{prefix_len=5, range_len=1, range_low=3},
	{prefix_len=6, range_len=1, range_low=5},
	{prefix_len=3, range_len=5, range_low=7},
	{prefix_len=6, range_len=2, range_low=39},
	{prefix_len=4, range_len=5, range_low=43},
	{prefix_len=4, range_len=6, range_low=75},
	{prefix_len=5, range_len=7, range_low=139},
	{prefix_len=5, range_len=8, range_low=267},
	{prefix_len=6, range_len=8, range_low=523},
	{prefix_len=7, range_len=9, range_low=779},
	{prefix_len=6, range_len=11, range_low=1291},
	{prefix_len=9, range_len=32, is_lower=true, range_low=-32},
	{prefix_len=9, range_len=32, range_low=3339},
	{prefix_len=2, is_oob=true},
}
@(private="file") _b10_tbl := [22]JBIG2_Huff_Line{
	{prefix_len=7, range_len=4, range_low=-21},
	{prefix_len=8, range_len=0, range_low=-5},
	{prefix_len=7, range_len=0, range_low=-4},
	{prefix_len=5, range_len=0, range_low=-3},
	{prefix_len=2, range_len=2, range_low=-2},
	{prefix_len=5, range_len=0, range_low=2},
	{prefix_len=6, range_len=0, range_low=3},
	{prefix_len=7, range_len=0, range_low=4},
	{prefix_len=8, range_len=0, range_low=5},
	{prefix_len=2, range_len=6, range_low=6},
	{prefix_len=5, range_len=5, range_low=70},
	{prefix_len=6, range_len=5, range_low=102},
	{prefix_len=6, range_len=6, range_low=134},
	{prefix_len=6, range_len=7, range_low=198},
	{prefix_len=6, range_len=8, range_low=326},
	{prefix_len=6, range_len=9, range_low=582},
	{prefix_len=6, range_len=10, range_low=1094},
	{prefix_len=7, range_len=11, range_low=2118},
	{prefix_len=8, range_len=32, is_lower=true, range_low=-22},
	{prefix_len=8, range_len=32, range_low=4166},
	{prefix_len=2, is_oob=true},
	{prefix_len=0, range_len=0},
}
@(private="file") _b11_tbl := [13]JBIG2_Huff_Line{
	{prefix_len=1, range_len=0, range_low=1},
	{prefix_len=2, range_len=1, range_low=2},
	{prefix_len=4, range_len=0, range_low=4},
	{prefix_len=4, range_len=1, range_low=5},
	{prefix_len=5, range_len=1, range_low=7},
	{prefix_len=5, range_len=2, range_low=9},
	{prefix_len=6, range_len=2, range_low=13},
	{prefix_len=7, range_len=2, range_low=17},
	{prefix_len=7, range_len=3, range_low=21},
	{prefix_len=7, range_len=4, range_low=29},
	{prefix_len=7, range_len=5, range_low=45},
	{prefix_len=7, range_len=6, range_low=77},
	{prefix_len=7, range_len=32, range_low=141},
}
@(private="file") _b12_tbl := [14]JBIG2_Huff_Line{
	{prefix_len=1, range_len=0, range_low=1},
	{prefix_len=2, range_len=0, range_low=2},
	{prefix_len=3, range_len=1, range_low=3},
	{prefix_len=5, range_len=0, range_low=5},
	{prefix_len=5, range_len=1, range_low=6},
	{prefix_len=6, range_len=1, range_low=8},
	{prefix_len=7, range_len=0, range_low=10},
	{prefix_len=7, range_len=1, range_low=11},
	{prefix_len=7, range_len=2, range_low=13},
	{prefix_len=7, range_len=3, range_low=17},
	{prefix_len=7, range_len=4, range_low=25},
	{prefix_len=8, range_len=5, range_low=41},
	{prefix_len=8, range_len=32, range_low=73},
	{prefix_len=0, range_len=0},
}
@(private="file") _b13_tbl := [13]JBIG2_Huff_Line{
	{prefix_len=1, range_len=0, range_low=1},
	{prefix_len=3, range_len=0, range_low=2},
	{prefix_len=4, range_len=0, range_low=3},
	{prefix_len=5, range_len=0, range_low=4},
	{prefix_len=4, range_len=1, range_low=5},
	{prefix_len=3, range_len=3, range_low=7},
	{prefix_len=6, range_len=1, range_low=15},
	{prefix_len=6, range_len=2, range_low=17},
	{prefix_len=6, range_len=3, range_low=21},
	{prefix_len=6, range_len=4, range_low=29},
	{prefix_len=6, range_len=5, range_low=45},
	{prefix_len=7, range_len=6, range_low=77},
	{prefix_len=7, range_len=32, range_low=141},
}
@(private="file") _b14_tbl := [5]JBIG2_Huff_Line{
	{prefix_len=3, range_len=0, range_low=-2},
	{prefix_len=3, range_len=0, range_low=-1},
	{prefix_len=1, range_len=0, range_low=0},
	{prefix_len=3, range_len=0, range_low=1},
	{prefix_len=3, range_len=0, range_low=2},
}
@(private="file") _b15_tbl := [11]JBIG2_Huff_Line{
	{prefix_len=7, range_len=4, range_low=-24},
	{prefix_len=6, range_len=2, range_low=-8},
	{prefix_len=5, range_len=1, range_low=-4},
	{prefix_len=4, range_len=0, range_low=-2},
	{prefix_len=3, range_len=0, range_low=-1},
	{prefix_len=1, range_len=0, range_low=0},
	{prefix_len=3, range_len=0, range_low=1},
	{prefix_len=4, range_len=0, range_low=2},
	{prefix_len=5, range_len=1, range_low=3},
	{prefix_len=6, range_len=2, range_low=5},
	{prefix_len=7, range_len=32, is_lower=true, range_low=-25},
	// Plus upper tail in init!
}
@(private="file") _b15_full_tbl := [12]JBIG2_Huff_Line{
	{prefix_len=7, range_len=4, range_low=-24},
	{prefix_len=6, range_len=2, range_low=-8},
	{prefix_len=5, range_len=1, range_low=-4},
	{prefix_len=4, range_len=0, range_low=-2},
	{prefix_len=3, range_len=0, range_low=-1},
	{prefix_len=1, range_len=0, range_low=0},
	{prefix_len=3, range_len=0, range_low=1},
	{prefix_len=4, range_len=0, range_low=2},
	{prefix_len=5, range_len=1, range_low=3},
	{prefix_len=6, range_len=2, range_low=5},
	{prefix_len=7, range_len=32, is_lower=true, range_low=-25},
	{prefix_len=7, range_len=32, range_low=9},
}

@(private="file") _std_huff_tables: [16]JBIG2_Huff_Table
@(private="file") _std_huff_sorted: [16][32]int
@(private="file") _std_huff_ready: bool

@(init, private)
_init_jbig2_huff_tables :: proc "contextless" () {
	if _std_huff_ready {
		return
	}
	_ = _B1_LINES
	_ = _B2_LINES
	_ = _B3_LINES
	_ = _HL
	_ = _HLO
	_ = _HOOB
	_ = _b9_tbl
	_ = _b15_tbl

	_std_huff_tables[1]  = {has_oob = false, lines = _b1_tbl[:]}
	_std_huff_tables[2]  = {has_oob = true,  lines = _b2_tbl[:]}
	_std_huff_tables[3]  = {has_oob = true,  lines = _b3_tbl[:]}
	_std_huff_tables[4]  = {has_oob = false, lines = _b4_tbl[:]}
	_std_huff_tables[5]  = {has_oob = false, lines = _b5_tbl[:]}
	_std_huff_tables[6]  = {has_oob = false, lines = _b6_tbl[:14]}
	_std_huff_tables[7]  = {has_oob = false, lines = _b7_tbl[:]}
	_std_huff_tables[8]  = {has_oob = true,  lines = _b8_tbl[:21]}
	_std_huff_tables[9]  = {has_oob = true,  lines = _b9_full_tbl[:]}
	_std_huff_tables[10] = {has_oob = true,  lines = _b10_tbl[:21]}
	_std_huff_tables[11] = {has_oob = false, lines = _b11_tbl[:]}
	_std_huff_tables[12] = {has_oob = false, lines = _b12_tbl[:13]}
	_std_huff_tables[13] = {has_oob = false, lines = _b13_tbl[:]}
	_std_huff_tables[14] = {has_oob = false, lines = _b14_tbl[:]}
	_std_huff_tables[15] = {has_oob = false, lines = _b15_full_tbl[:]}
	for id in 1 ..= 15 {
		_build_canonical_huff_tbl(&_std_huff_tables[id], _std_huff_sorted[id][:])
	}
	_std_huff_ready = true
}

@(private="file")
JBIG2_Bit_Reader :: struct {
	data:     []u8,
	byte_pos: int,
	bit_pos:  u32, // 0..7 bits consumed in current byte
}

@(private="file")
_jbig2_br_read_bit :: #force_inline proc "contextless" (br: ^JBIG2_Bit_Reader) -> (bit: u32, ok: bool) {
	if br.byte_pos >= len(br.data) {
		return 0, false
	}
	bit = u32((br.data[br.byte_pos] >> (7 - br.bit_pos)) & 1)
	br.bit_pos += 1
	if br.bit_pos == 8 {
		br.bit_pos = 0
		br.byte_pos += 1
	}
	return bit, true
}

@(private="file")
_jbig2_br_read_bits :: proc "contextless" (br: ^JBIG2_Bit_Reader, n: u32) -> (val: u32, ok: bool) {
	if n == 0 {
		return 0, true
	}
	v: u32 = 0
	for _ in 0 ..< n {
		b := _jbig2_br_read_bit(br) or_return
		v = (v << 1) | b
	}
	return v, true
}

@(private="file")
_jbig2_br_align :: #force_inline proc "contextless" (br: ^JBIG2_Bit_Reader) {
	if br.bit_pos != 0 {
		br.bit_pos = 0
		br.byte_pos += 1
	}
}

@(private="file")
_jbig2_huff_decode :: proc "contextless" (br: ^JBIG2_Bit_Reader, tbl: ^JBIG2_Huff_Table) -> (val: i64, is_oob: bool, ok: bool) {
	if len(tbl.lines) == 1 && tbl.lines[0].prefix_len == 0 {
		l := tbl.lines[0]
		if l.is_oob {
			return 0, true, true
		}
		extra: u32 = 0
		if l.range_len > 0 {
			extra = _jbig2_br_read_bits(br, u32(l.range_len)) or_return
		}
		return i64(l.range_low) - i64(extra) if l.is_lower else i64(l.range_low) + i64(extra), false, true
	}
	acc: i64 = 0
	for cur_len in 1 ..= 32 {
		b := _jbig2_br_read_bit(br) or_return
		acc = (acc << 1) | i64(b)
		if acc >= tbl.min_code[cur_len] && acc <= tbl.max_code[cur_len] {
			sidx := tbl.val_ptr[cur_len] + int(acc - tbl.min_code[cur_len])
			if sidx < 0 || sidx >= len(tbl.sorted) {
				return 0, false, false
			}
			l := tbl.lines[tbl.sorted[sidx]]
			if l.is_oob {
				return 0, true, true
			}
			extra: u32 = 0
			if l.range_len > 0 {
				extra = _jbig2_br_read_bits(br, u32(l.range_len)) or_return
			}
			if l.is_lower {
				return i64(l.range_low) - i64(extra), false, true
			}
			return i64(l.range_low) + i64(extra), false, true
		}
	}
	return 0, false, false
}

// Decodes a custom Huffman Code Table (Segment Type 53, ITU-T T.88 §7.4.11).
@(private="file")
_jbig2_parse_custom_table :: proc(data: []u8, allocator: runtime.Allocator) -> (tbl: JBIG2_Huff_Table, err: Error) {
	if len(data) < 9 {
		return {}, .JBIG2_Invalid_Segment
	}
	flags := data[0]
	ht_oob := (flags & 1) != 0
	ht_ps := int((flags >> 1) & 7) + 1
	ht_rs := int((flags >> 4) & 7) + 1
	ht_low := i32(u32be((^u32be)(raw_data(data[1:5]))^))
	ht_high := i32(u32be((^u32be)(raw_data(data[5:9]))^))
	if ht_low > ht_high {
		return {}, .JBIG2_Invalid_Segment
	}

	br := JBIG2_Bit_Reader{data = data[9:]}
	lines := make([dynamic]JBIG2_Huff_Line, 0, 16, allocator)
	defer if err != .None {
		delete(lines)
	}

	cur_val := i64(ht_low)
	for cur_val < i64(ht_high) {
		if len(lines) > 4096 {
			return {}, .JBIG2_Invalid_Segment
		}
		pref_u, ok1 := _jbig2_br_read_bits(&br, u32(ht_ps))
		range_u, ok2 := _jbig2_br_read_bits(&br, u32(ht_rs))
		if !ok1 || !ok2 {
			return {}, .JBIG2_Invalid_Segment
		}
		if _, aerr := append(&lines, JBIG2_Huff_Line{
			prefix_len = u8(pref_u),
			range_len  = u8(range_u),
			range_low  = i32(cur_val),
		}); aerr != nil {
			return {}, .Allocation_Failed
		}
		cur_val += i64(1) << u32(range_u)
	}

	// Lower range line
	l_pref, ok_l := _jbig2_br_read_bits(&br, u32(ht_ps))
	if !ok_l {
		return {}, .JBIG2_Invalid_Segment
	}
	append(&lines, JBIG2_Huff_Line{
		prefix_len = u8(l_pref),
		range_len  = 32,
		is_lower   = true,
		range_low  = ht_low - 1,
	})

	// Upper range line
	u_pref, ok_u := _jbig2_br_read_bits(&br, u32(ht_ps))
	if !ok_u {
		return {}, .JBIG2_Invalid_Segment
	}
	append(&lines, JBIG2_Huff_Line{
		prefix_len = u8(u_pref),
		range_len  = 32,
		range_low  = i32(cur_val),
	})

	if ht_oob {
		o_pref, ok_o := _jbig2_br_read_bits(&br, u32(ht_ps))
		if !ok_o {
			return {}, .JBIG2_Invalid_Segment
		}
		append(&lines, JBIG2_Huff_Line{
			prefix_len = u8(o_pref),
			is_oob     = true,
		})
	}

	sorted, serr := make([]int, len(lines), allocator)
	if serr != nil {
		return {}, .Allocation_Failed
	}
	tbl = JBIG2_Huff_Table{
		has_oob = ht_oob,
		lines   = lines[:],
		owned   = true,
	}
	_build_canonical_huff_tbl(&tbl, sorted)
	return tbl, .None
}

// ============================================================================
// Integer Arithmetic Decoder (ITU-T T.88 Annex A)
// ============================================================================

@(private="file")
JBIG2_Int_Ctx :: struct {
	cx: [512]MQ_Context,
}

@(private="file")
_jbig2_ia_decode :: proc(mq: ^MQ_Decoder, icx: ^JBIG2_Int_Ctx) -> (val: i64, is_oob: bool) {
	prev: u32 = 1
	step_ctx :: #force_inline proc "contextless" (mq: ^MQ_Decoder, icx: ^JBIG2_Int_Ctx, prev: ^u32) -> u32 {
		b := u32(mq_decode(mq, &icx.cx[prev^]))
		next := (prev^ << 1) | b
		if next >= 512 {
			next = (next & 511) | 256
		}
		prev^ = next
		return b
	}

	s := step_ctx(mq, icx, &prev)

	decode_bits := #force_inline proc "contextless" (mq: ^MQ_Decoder, icx: ^JBIG2_Int_Ctx, prev: ^u32, count: int) -> u64 {
		v: u64 = 0
		for _ in 0 ..< count {
			b := u64(step_ctx(mq, icx, prev))
			v = (v << 1) | b
		}
		return v
	}

	v: u64
	if step_ctx(mq, icx, &prev) == 0 {
		v = decode_bits(mq, icx, &prev, 2)
	} else if step_ctx(mq, icx, &prev) == 0 {
		v = decode_bits(mq, icx, &prev, 4) + 4
	} else if step_ctx(mq, icx, &prev) == 0 {
		v = decode_bits(mq, icx, &prev, 6) + 20
	} else if step_ctx(mq, icx, &prev) == 0 {
		v = decode_bits(mq, icx, &prev, 8) + 84
	} else if step_ctx(mq, icx, &prev) == 0 {
		v = decode_bits(mq, icx, &prev, 12) + 340
	} else {
		v = decode_bits(mq, icx, &prev, 32) + 4436
	}

	if s != 0 && v == 0 {
		return 0, true
	}
	if s != 0 {
		return -i64(v), false
	}
	return i64(v), false
}

@(private="file")
_jbig2_iaid_decode :: proc(mq: ^MQ_Decoder, cx: []MQ_Context, code_len: u32) -> u32 {
	if code_len == 0 {
		return 0
	}
	prev: u32 = 1
	for _ in 0 ..< code_len {
		d := mq_decode(mq, &cx[prev])
		prev = (prev << 1) | u32(d)
	}
	return prev - (u32(1) << code_len)
}

// ============================================================================
// Generic Region (MMR + MQ Templates 0..3 + TPGDON) & Refinement Region
// ============================================================================

@(private="file")
JBIG2_Generic_Params :: struct {
	width:       int,
	height:      int,
	mmr:         bool,
	template:    u8,
	tpgdon:      bool,
	ext_templ:   bool,
	at:          [8]i8,
	skip_mask:   ^JBIG2_Bitmap, // Optional halftone grid skip mask (HENABLESKIP)
}

@(private="file")
_jbig2_decode_generic_mmr :: proc(data: []u8, width, height: int, allocator: runtime.Allocator, max_w := MAX_JBIG2_WIDTH) -> (bmp: JBIG2_Bitmap, consumed: int, err: Error) {
	if width <= 0 || height < 0 || width > max_w {
		return {}, 0, .Output_Budget_Exceeded
	}
	out := _jbig2_bmp_create(width, height, false, allocator, max_w) or_return
	defer if err != .None {
		_jbig2_bmp_destroy(&out)
	}
	if height == 0 || width == 0 {
		return out, 0, .None
	}

	out_bytes, cerr := decode_ccitt_mmr_wide(data, width, height, len(out.data), allocator)
	if cerr != .None {
		return {}, 0, cerr
	}
	defer delete(out_bytes, allocator)
	if len(out_bytes) != len(out.data) {
		return {}, 0, .JBIG2_Invalid_Data
	}
	copy(out.data, out_bytes)
	return out, len(data), .None
}

@(private="file")
_jbig2_decode_generic_mq :: proc(
	mq: ^MQ_Decoder,
	gp: JBIG2_Generic_Params,
	ctx_buf: []MQ_Context,
	allocator: runtime.Allocator,
) -> (bmp: JBIG2_Bitmap, err: Error) {
	w := gp.width
	h := gp.height
	if w < 0 || h < 0 || w > MAX_JBIG2_WIDTH {
		return {}, .Output_Budget_Exceeded
	}
	out := _jbig2_bmp_create(w, h, false, allocator) or_return
	defer if err != .None {
		_jbig2_bmp_destroy(&out)
	}
	if w == 0 || h == 0 {
		return out, .None
	}

	ltp: u8 = 0
	sltp_ctx: u32
	switch gp.template {
	case 0: sltp_ctx = 0x9B25
	case 1: sltp_ctx = 0x0795
	case 2: sltp_ctx = 0x00E5
	case 3: sltp_ctx = 0x0195
	case: return {}, .JBIG2_Invalid_Segment
	}

	get := #force_inline proc "contextless" (b: ^JBIG2_Bitmap, x, y: int) -> u32 {
		return u32(_jbig2_bmp_get(b, x, y))
	}

	at0x, at0y := int(gp.at[0]), int(gp.at[1])
	at1x, at1y := int(gp.at[2]), int(gp.at[3])
	at2x, at2y := int(gp.at[4]), int(gp.at[5])
	at3x, at3y := int(gp.at[6]), int(gp.at[7])

	// Precompute conditions for O(1) exact all-zero batching on cx == 0 (`jbig2_region_enorme` guard).
	lookback := 4
	fast_zero_ok := gp.skip_mask == nil && !gp.ext_templ
	needed_zero_rows := 2 if gp.template <= 2 else 1
	if gp.template == 0 {
		ats := [4][2]int{{at0x, at0y}, {at1x, at1y}, {at2x, at2y}, {at3x, at3y}}
		for pair in ats {
			if pair[1] > 0 || (pair[1] == 0 && pair[0] >= 0) {
				fast_zero_ok = false
				break
			}
			if pair[1] == 0 && -pair[0] > lookback {
				lookback = -pair[0]
			}
			if -pair[1] > needed_zero_rows {
				needed_zero_rows = -pair[1]
			}
		}
	} else {
		if at0y > 0 || (at0y == 0 && at0x >= 0) {
			fast_zero_ok = false
		}
		if at0y == 0 && -at0x > lookback {
			lookback = -at0x
		}
		if -at0y > needed_zero_rows {
			needed_zero_rows = -at0y
		}
	}

	zero_streak_rows := needed_zero_rows
	for y in 0 ..< h {
		if mq.eof_byteins > 65536 {
			return {}, .Truncated_Input
		}
		if gp.tpgdon {
			sltp := mq_decode(mq, &ctx_buf[sltp_ctx])
			ltp ~= sltp
			if ltp != 0 {
				if y > 0 {
					copy(out.data[y * out.row_bytes:][:out.row_bytes], out.data[(y - 1) * out.row_bytes:][:out.row_bytes])
					if zero_streak_rows > 0 {
						zero_streak_rows += 1
					}
				} else {
					zero_streak_rows += 1
				}
				continue
			}
		}

		row_all_zero_above := fast_zero_ok && zero_streak_rows >= needed_zero_rows
		last_one_x := -(lookback + 1)
		row_has_one := false

		x := 0
		for x < w {
			if (x & 4095) == 0 && mq.eof_byteins > 65536 {
				return {}, .Truncated_Input
			}
			if row_all_zero_above && x - last_one_x > lookback && ctx_buf[0].mps == 0 {
				qe0 := u32(_MQ_TABLE[ctx_buf[0].state].qe)
				if mq.a >= 0x8000 + qe0 {
					chigh := mq.c >> 16
					if chigh >= qe0 {
						n1 := int((mq.a - 0x8000) / qe0)
						n2 := int(chigh / qe0)
						batch := min(w - x, min(n1, n2))
						if batch > 1 {
							mq.a -= u32(batch) * qe0
							mq.c -= (u32(batch) * qe0) << 16
							x += batch
							continue
						}
					}
				}
			}

			if gp.skip_mask != nil && _jbig2_bmp_get(gp.skip_mask, x, y) != 0 {
				x += 1
				continue
			}
			cx: u32 = 0
			switch gp.template {
			case 0:
				cx = (get(&out, x + at3x, y + at3y) << 15) |
				     (get(&out, x - 1, y - 2) << 14) |
				     (get(&out, x,     y - 2) << 13) |
				     (get(&out, x + 1, y - 2) << 12) |
				     (get(&out, x + at2x, y + at2y) << 11) |
				     (get(&out, x + at1x, y + at1y) << 10) |
				     (get(&out, x - 2, y - 1) << 9) |
				     (get(&out, x - 1, y - 1) << 8) |
				     (get(&out, x,     y - 1) << 7) |
				     (get(&out, x + 1, y - 1) << 6) |
				     (get(&out, x + 2, y - 1) << 5) |
				     (get(&out, x + at0x, y + at0y) << 4) |
				     (get(&out, x - 4, y) << 3) |
				     (get(&out, x - 3, y) << 2) |
				     (get(&out, x - 2, y) << 1) |
				     get(&out, x - 1, y)
			case 1:
				cx = (get(&out, x - 1, y - 2) << 12) |
				     (get(&out, x,     y - 2) << 11) |
				     (get(&out, x + 1, y - 2) << 10) |
				     (get(&out, x + 2, y - 2) << 9) |
				     (get(&out, x - 2, y - 1) << 8) |
				     (get(&out, x - 1, y - 1) << 7) |
				     (get(&out, x,     y - 1) << 6) |
				     (get(&out, x + 1, y - 1) << 5) |
				     (get(&out, x + 2, y - 1) << 4) |
				     (get(&out, x + at0x, y + at0y) << 3) |
				     (get(&out, x - 3, y) << 2) |
				     (get(&out, x - 2, y) << 1) |
				     get(&out, x - 1, y)
			case 2:
				cx = (get(&out, x - 1, y - 2) << 9) |
				     (get(&out, x,     y - 2) << 8) |
				     (get(&out, x + 1, y - 2) << 7) |
				     (get(&out, x - 2, y - 1) << 6) |
				     (get(&out, x - 1, y - 1) << 5) |
				     (get(&out, x,     y - 1) << 4) |
				     (get(&out, x + 1, y - 1) << 3) |
				     (get(&out, x + at0x, y + at0y) << 2) |
				     (get(&out, x - 2, y) << 1) |
				     get(&out, x - 1, y)
			case 3:
				cx = (get(&out, x - 3, y - 1) << 9) |
				     (get(&out, x - 2, y - 1) << 8) |
				     (get(&out, x - 1, y - 1) << 7) |
				     (get(&out, x,     y - 1) << 6) |
				     (get(&out, x + 1, y - 1) << 5) |
				     (get(&out, x + at0x, y + at0y) << 4) |
				     (get(&out, x - 4, y) << 3) |
				     (get(&out, x - 3, y) << 2) |
				     (get(&out, x - 2, y) << 1) |
				     get(&out, x - 1, y)
			}
			pix := mq_decode(mq, &ctx_buf[cx])
			if pix != 0 {
				_jbig2_bmp_set(&out, x, y, 1)
				last_one_x = x
				row_has_one = true
			}
			x += 1
		}
		if row_has_one {
			zero_streak_rows = 0
		} else {
			zero_streak_rows += 1
		}
	}
	return out, .None
}

@(private="file")
JBIG2_Refinement_Params :: struct {
	width:      int,
	height:     int,
	ref:        ^JBIG2_Bitmap,
	dx:         int,
	dy:         int,
	template:   u8,
	tpgron:     bool,
	at:         [4]i8,
}

@(private="file")
_jbig2_decode_refinement_mq :: proc(
	mq: ^MQ_Decoder,
	rp: JBIG2_Refinement_Params,
	ctx_buf: []MQ_Context,
	allocator: runtime.Allocator,
) -> (bmp: JBIG2_Bitmap, err: Error) {
	w := rp.width
	h := rp.height
	if w < 0 || h < 0 || w > MAX_JBIG2_WIDTH {
		return {}, .Output_Budget_Exceeded
	}
	bmp = _jbig2_bmp_create(w, h, false, allocator) or_return
	defer if err != .None {
		_jbig2_bmp_destroy(&bmp)
	}
	if w == 0 || h == 0 {
		return bmp, .None
	}

	get := #force_inline proc "contextless" (b: ^JBIG2_Bitmap, x, y: int) -> u32 {
		if b == nil {
			return 0
		}
		return u32(_jbig2_bmp_get(b, x, y))
	}

	at0x, at0y := int(rp.at[0]), int(rp.at[1])
	at1x, at1y := int(rp.at[2]), int(rp.at[3])
	ltp: u8 = 0
	sltp_ctx: u32 = 0x0010 if rp.template == 0 else 0x0008

	for y in 0 ..< h {
		if mq.eof_byteins > 65536 {
			_jbig2_bmp_destroy(&bmp)
			return {}, .Truncated_Input
		}
		if rp.tpgron {
			sltp := mq_decode(mq, &ctx_buf[sltp_ctx])
			ltp ~= sltp
		}
		ry := y - rp.dy

		for x in 0 ..< w {
			if (x & 4095) == 0 && mq.eof_byteins > 65536 {
				_jbig2_bmp_destroy(&bmp)
				return {}, .Truncated_Input
			}
			rx := x - rp.dx
			if rp.tpgron && ltp != 0 {
				// ITU-T T.88 §6.3.5.6: check if 3x3 reference neighborhood is uniform.
				c := get(rp.ref, rx, ry)
				uniform := true
				for oy in -1 ..= 1 {
					for ox in -1 ..= 1 {
						if get(rp.ref, rx + ox, ry + oy) != c {
							uniform = false
							break
						}
					}
					if !uniform {
						break
					}
				}
				if uniform {
					if c != 0 {
						_jbig2_bmp_set(&bmp, x, y, 1)
					}
					continue
				}
			}

			cx: u32
			if rp.template == 0 {
				cx = (get(&bmp, x + at0x, y + at0y) << 12) |
				     (get(&bmp, x,        y - 1) << 11) |
				     (get(&bmp, x + 1,    y - 1) << 10) |
				     (get(&bmp, x - 1,    y) << 9) |
				     (get(rp.ref, rx + at1x, ry + at1y) << 8) |
				     (get(rp.ref, rx,        ry - 1) << 7) |
				     (get(rp.ref, rx + 1,    ry - 1) << 6) |
				     (get(rp.ref, rx - 1,    ry) << 5) |
				     (get(rp.ref, rx,        ry) << 4) |
				     (get(rp.ref, rx + 1,    ry) << 3) |
				     (get(rp.ref, rx - 1,    ry + 1) << 2) |
				     (get(rp.ref, rx,        ry + 1) << 1) |
				     get(rp.ref, rx + 1,    ry + 1)
			} else {
				cx = (get(&bmp, x - 1, y - 1) << 9) |
				     (get(&bmp, x,     y - 1) << 8) |
				     (get(&bmp, x + 1, y - 1) << 7) |
				     (get(&bmp, x - 1, y) << 6) |
				     (get(rp.ref, rx,     ry - 1) << 5) |
				     (get(rp.ref, rx - 1, ry) << 4) |
				     (get(rp.ref, rx,     ry) << 3) |
				     (get(rp.ref, rx + 1, ry) << 2) |
				     (get(rp.ref, rx,     ry + 1) << 1) |
				     get(rp.ref, rx + 1, ry + 1)
			}
			pix := mq_decode(mq, &ctx_buf[cx])
			if pix != 0 {
				_jbig2_bmp_set(&bmp, x, y, 1)
			}
		}
	}
	return bmp, .None
}

// ============================================================================
// Segment Storage, Symbol Dictionaries, Text/Pattern/Halftone Regions
// ============================================================================

@(private="file")
JBIG2_Segment_Header :: struct {
	seg_num:       u32,
	type:          u8,
	page_assoc_4:  bool,
	deferred:      bool,
	referred_to:   []u32,
	page_assoc:    u32,
	data_len:      u32,
	unknown_len:   bool,
}

@(private="file")
JBIG2_Segment_Result :: struct {
	seg_num:    u32,
	type:       u8,
	symbols:    []JBIG2_Bitmap, // For SymbolDictionary (owned by segment)
	patterns:   []JBIG2_Bitmap, // For PatternDictionary (owned by segment)
	bitmap:     JBIG2_Bitmap,   // For Intermediate regions (owned by segment)
	has_bitmap: bool,
	table:      JBIG2_Huff_Table,
	has_table:  bool,
	// Retained MQ coding contexts for symbol-context-reuse*
	gb_ctx:     []MQ_Context,
	gr_ctx:     []MQ_Context,
}

@(private="file")
JBIG2_Page :: struct {
	active:          bool,
	width:           int,
	height:          int,
	unknown_height:  bool,
	striped:         bool,
	max_stripe_size: int,
	default_pixel:   bool,
	comb_op:         JBIG2_Combine_Op,
	bitmap:          JBIG2_Bitmap,
	has_bitmap:      bool,
	max_output_bytes: int,
	ended:           bool,
}

@(private="file")
JBIG2_State :: struct {
	segments:        map[u32]JBIG2_Segment_Result,
	page:            JBIG2_Page,
	allocator:       runtime.Allocator,
	max_out_bytes:   int,
	total_dict_syms: int,
}

@(private="file")
_jbig2_destroy_segment_result :: proc(sr: ^JBIG2_Segment_Result, alloc: runtime.Allocator) {
	if sr == nil {
		return
	}
	for &sym in sr.symbols {
		_jbig2_bmp_destroy(&sym)
	}
	delete(sr.symbols, alloc)
	for &pat in sr.patterns {
		_jbig2_bmp_destroy(&pat)
	}
	delete(sr.patterns, alloc)
	if sr.has_bitmap {
		_jbig2_bmp_destroy(&sr.bitmap)
	}
	if sr.has_table && sr.table.owned {
		delete(sr.table.lines, alloc)
		delete(sr.table.sorted, alloc)
	}
	delete(sr.gb_ctx, alloc)
	delete(sr.gr_ctx, alloc)
	sr^ = {}
}

@(private="file")
_jbig2_store_segment :: proc(st: ^JBIG2_State, res: JBIG2_Segment_Result) {
	if prev, exists := &st.segments[res.seg_num]; exists {
		_jbig2_destroy_segment_result(prev, st.allocator)
	}
	st.segments[res.seg_num] = res
}

@(private="file")
_jbig2_state_destroy :: proc(st: ^JBIG2_State) {
	if st == nil {
		return
	}
	for _, &sr in st.segments {
		_jbig2_destroy_segment_result(&sr, st.allocator)
	}
	delete(st.segments)
	if st.page.has_bitmap {
		_jbig2_bmp_destroy(&st.page.bitmap)
	}
}

@(private="file")
_read_u32be :: #force_inline proc "contextless" (b: []u8) -> u32 {
	return (u32(b[0]) << 24) | (u32(b[1]) << 16) | (u32(b[2]) << 8) | u32(b[3])
}

@(private="file")
_read_i32be :: #force_inline proc "contextless" (b: []u8) -> i32 {
	return i32(_read_u32be(b))
}

@(private="file")
_read_u16be :: #force_inline proc "contextless" (b: []u8) -> u16 {
	return (u16(b[0]) << 8) | u16(b[1])
}

@(private="file")
_jbig2_parse_seg_header :: proc(data: []u8, pos: ^int, allocator: runtime.Allocator) -> (hdr: JBIG2_Segment_Header, err: Error) {
	p := pos^
	if p + 6 > len(data) {
		return {}, .Truncated_Input
	}
	seg_num := _read_u32be(data[p:p + 4])
	p += 4
	flags := data[p]
	p += 1
	seg_type := flags & 0x3F
	page_assoc_4 := (flags & 0x40) != 0
	deferred := (flags & 0x80) != 0

	ref_byte := data[p]
	p += 1
	ref_count := int(ref_byte >> 5)
	if ref_count == 7 {
		if p + 3 > len(data) {
			return {}, .Truncated_Input
		}
		// 4-byte referred-to count starting at ref_byte (32-bit field in T.88 §7.2.4).
		p -= 1
		if p + 4 > len(data) {
			return {}, .Truncated_Input
		}
		raw_ref := _read_u32be(data[p:p + 4])
		p += 4
		ref_count = int(raw_ref & 0x1FFF_FFFF)
		if ref_count > MAX_JBIG2_REFERRED {
			return {}, .Output_Budget_Exceeded
		}
		ret_bytes := (ref_count + 1 + 7) / 8
		if p + ret_bytes > len(data) {
			return {}, .Truncated_Input
		}
		p += ret_bytes
	}

	ref_width := 1 if seg_num <= 256 else (2 if seg_num <= 65536 else 4)
	need_refs := ref_count * ref_width
	if p + need_refs > len(data) {
		return {}, .Truncated_Input
	}

	refs: []u32
	if ref_count > 0 {
		rerr: runtime.Allocator_Error
		refs, rerr = make([]u32, ref_count, allocator)
		if rerr != nil {
			return {}, .Allocation_Failed
		}
		for i in 0 ..< ref_count {
			switch ref_width {
			case 1:
				refs[i] = u32(data[p])
				p += 1
			case 2:
				refs[i] = u32(_read_u16be(data[p:p + 2]))
				p += 2
			case 4:
				refs[i] = _read_u32be(data[p:p + 4])
				p += 4
			}
			// Guard against self-reference or forward cycle.
			if refs[i] == seg_num {
				delete(refs, allocator)
				return {}, .JBIG2_Cycle_Or_Bad_Ref
			}
		}
	}

	pa_len := 4 if page_assoc_4 else 1
	if p + pa_len + 4 > len(data) {
		delete(refs, allocator)
		return {}, .Truncated_Input
	}
	pa := _read_u32be(data[p:p + 4]) if page_assoc_4 else u32(data[p])
	p += pa_len

	dlen := _read_u32be(data[p:p + 4])
	p += 4

	pos^ = p
	return JBIG2_Segment_Header{
		seg_num      = seg_num,
		type         = seg_type,
		page_assoc_4 = page_assoc_4,
		deferred     = deferred,
		referred_to  = refs,
		page_assoc   = pa,
		data_len     = dlen,
		unknown_len  = dlen == 0xFFFF_FFFF,
	}, .None
}

// Finds end of unknown-length GenericRegion (data_len == 0xFFFFFFFF) per ITU-T T.88 §7.2.7.
@(private="file")
_jbig2_resolve_unknown_generic_len :: proc(seg_data: []u8, mmr: bool) -> (payload_len: int, actual_rows: int, total_consumed: int, err: Error) {
	if len(seg_data) < 18 {
		return 0, 0, 0, .Truncated_Input
	}
	// Header inside GenericRegion segment is 18 bytes when template == 0..3 or mmr == 1.
	if mmr {
		// Search for 0x00 0x00 (or end of MMR) followed by 4-byte row count.
		for i := 18; i + 6 <= len(seg_data); i += 1 {
			if seg_data[i] == 0x00 && seg_data[i + 1] == 0x00 {
				rows := int(_read_u32be(seg_data[i + 2:i + 6]))
				return i + 2, rows, i + 6, .None
			}
		}
		return 0, 0, 0, .Truncated_Input
	}
	// MQ stream ends with 0xFF 0xAC followed by 4-byte row count.
	for i := 18; i + 6 <= len(seg_data); i += 1 {
		if seg_data[i] == 0xFF && seg_data[i + 1] == 0xAC {
			rows := int(_read_u32be(seg_data[i + 2:i + 6]))
			return i + 2, rows, i + 6, .None
		}
	}
	return 0, 0, 0, .Truncated_Input
}

// Ensures page bitmap covers at least `min_h` rows (used when page height was initially unknown).
@(private="file")
_jbig2_ensure_page_height :: proc(page: ^JBIG2_Page, min_h: int, allocator: runtime.Allocator) -> Error {
	if !page.active {
		return .JBIG2_Invalid_Segment
	}
	if !page.has_bitmap {
		init_h := page.height if !page.unknown_height else max(min_h, 1)
		rb := (page.width + 7) / 8
		need, ok := checked_mul_int(rb, init_h)
		if !ok || need > page.max_output_bytes {
			return .Output_Budget_Exceeded
		}
		page.bitmap = _jbig2_bmp_create(page.width, init_h, page.default_pixel, allocator) or_return
		page.has_bitmap = true
		return .None
	}
	if page.unknown_height && min_h > page.bitmap.height {
		rb := page.bitmap.row_bytes
		need, ok := checked_mul_int(rb, min_h)
		if !ok || need > page.max_output_bytes {
			return .Output_Budget_Exceeded
		}
		new_bmp := _jbig2_bmp_create(page.width, min_h, page.default_pixel, allocator) or_return
		copy(new_bmp.data, page.bitmap.data)
		_jbig2_bmp_destroy(&page.bitmap)
		page.bitmap = new_bmp
		page.height = min_h
	}
	return .None
}

// ============================================================================
// Text Region Decoder (Types 4, 6, 7, ITU-T T.88 §6.4 / §7.4.3)
// ============================================================================

@(private="file")
JBIG2_Text_Region_Ctxs :: struct {
	iadt:         ^JBIG2_Int_Ctx,
	iafs:         ^JBIG2_Int_Ctx,
	iads:         ^JBIG2_Int_Ctx,
	iait:         ^JBIG2_Int_Ctx,
	iari:         ^JBIG2_Int_Ctx,
	iardw:        ^JBIG2_Int_Ctx,
	iardh:        ^JBIG2_Int_Ctx,
	iardx:        ^JBIG2_Int_Ctx,
	iardy:        ^JBIG2_Int_Ctx,
	iaid_cx:      []MQ_Context,
	sym_code_len: u32,
	gr_cx:        []MQ_Context,
}

@(private="file")
JBIG2_Text_Region_Run :: struct {
	width:          int,
	height:         int,
	num_instances:  int,
	symbols:        []^JBIG2_Bitmap,
	sbhuff:         bool,
	sbrefine:       bool,
	log_sbstrips:   u32,
	ref_corner:     int,
	transposed:     bool,
	sbcombop:       JBIG2_Combine_Op,
	sbdefpixel:     bool,
	sbdsoffset:     int,
	sbrtemplate:    u8,
	sbrat:          [4]i8,
	fixed_sym_bits: u32,
	sym_huff_tbl:   ^JBIG2_Huff_Table,
	var_fs:         ^JBIG2_Huff_Table,
	var_ds:         ^JBIG2_Huff_Table,
	var_dt:         ^JBIG2_Huff_Table,
	var_dw:         ^JBIG2_Huff_Table,
	var_dh:         ^JBIG2_Huff_Table,
	var_dx:         ^JBIG2_Huff_Table,
	var_dy:         ^JBIG2_Huff_Table,
	var_rsize:      ^JBIG2_Huff_Table,
	max_out_bytes:  int,
}

@(private="file")
_jbig2_decode_text_region_body :: proc(
	tr: JBIG2_Text_Region_Run,
	br: ^JBIG2_Bit_Reader,
	mq: ^MQ_Decoder,
	ctxs: JBIG2_Text_Region_Ctxs,
	allocator: runtime.Allocator,
) -> (bmp: JBIG2_Bitmap, err: Error) {
	out := _jbig2_bmp_create(tr.width, tr.height, tr.sbdefpixel, allocator) or_return
	defer if err != .None {
		_jbig2_bmp_destroy(&out)
	}
	if tr.num_instances == 0 || tr.width == 0 || tr.height == 0 {
		return out, .None
	}

	sbstrips := 1 << tr.log_sbstrips
	stript: i64
	if tr.sbhuff {
		v, _, ok := _jbig2_huff_decode(br, tr.var_dt)
		if !ok {
			return {}, .JBIG2_Invalid_Data
		}
		stript = v * i64(sbstrips)
	} else {
		v, _ := _jbig2_ia_decode(mq, ctxs.iadt)
		stript = v * i64(sbstrips)
	}
	stript = -stript
	first_s: i64 = 0
	n_inst := 0

	for n_inst < tr.num_instances {
		if !tr.sbhuff && mq.eof_byteins > 64 {
			return {}, .Truncated_Input
		}
		dt: i64
		if tr.sbhuff {
			v, _, ok := _jbig2_huff_decode(br, tr.var_dt)
			if !ok {
				return {}, .JBIG2_Invalid_Data
			}
			dt = v
		} else {
			v, _ := _jbig2_ia_decode(mq, ctxs.iadt)
			dt = v
		}
		stript += dt * i64(sbstrips)

		first_in_strip := true
		cur_s: i64 = 0
		for {
			if !tr.sbhuff && mq.eof_byteins > 64 {
				return {}, .Truncated_Input
			}
			if first_in_strip {
				dfs: i64
				if tr.sbhuff {
					v, _, ok := _jbig2_huff_decode(br, tr.var_fs)
					if !ok {
						return {}, .JBIG2_Invalid_Data
					}
					dfs = v
				} else {
					v, _ := _jbig2_ia_decode(mq, ctxs.iafs)
					dfs = v
				}
				first_s += dfs
				cur_s = first_s
				first_in_strip = false
			} else {
				ids: i64
				oob := false
				if tr.sbhuff {
					v, is_o, ok := _jbig2_huff_decode(br, tr.var_ds)
					if !ok {
						return {}, .JBIG2_Invalid_Data
					}
					ids, oob = v, is_o
				} else {
					v, is_o := _jbig2_ia_decode(mq, ctxs.iads)
					ids, oob = v, is_o
				}
				if oob {
					break
				}
				if n_inst >= tr.num_instances {
					return {}, .JBIG2_Invalid_Data
				}
				cur_s += ids + i64(tr.sbdsoffset)
			}

			cur_t: i64 = 0
			if sbstrips > 1 {
				if tr.sbhuff {
					v, ok := _jbig2_br_read_bits(br, tr.log_sbstrips)
					if !ok {
						return {}, .Truncated_Input
					}
					cur_t = i64(v)
				} else {
					v, _ := _jbig2_ia_decode(mq, ctxs.iait)
					cur_t = v
				}
			}
			ti := stript + cur_t

			sym_id: int
			if tr.sbhuff {
				if tr.sym_huff_tbl != nil {
					v, _, ok := _jbig2_huff_decode(br, tr.sym_huff_tbl)
					if !ok {
						return {}, .JBIG2_Invalid_Data
					}
					sym_id = int(v)
				} else {
					v, ok := _jbig2_br_read_bits(br, max(tr.fixed_sym_bits, 1))
					if !ok {
						return {}, .Truncated_Input
					}
					sym_id = int(v)
				}
			} else {
				sym_id = int(_jbig2_iaid_decode(mq, ctxs.iaid_cx, ctxs.sym_code_len))
			}
			if sym_id < 0 || sym_id >= len(tr.symbols) {
				return {}, .JBIG2_Invalid_Data
			}
			ib_ref := tr.symbols[sym_id]

			ri := 0
			if tr.sbrefine {
				if tr.sbhuff {
					v, ok := _jbig2_br_read_bit(br)
					if !ok {
						return {}, .Truncated_Input
					}
					ri = int(v)
				} else {
					v, _ := _jbig2_ia_decode(mq, ctxs.iari)
					ri = int(v)
				}
			}

			ib_owned := false
			ib := ib_ref
			refined_bmp: JBIG2_Bitmap
			defer if ib_owned {
				_jbig2_bmp_destroy(&refined_bmp)
			}

			if ri != 0 {
				rdw, rdh, rdx, rdy: i64
				if tr.sbhuff {
					v1, _, ok1 := _jbig2_huff_decode(br, tr.var_dw)
					v2, _, ok2 := _jbig2_huff_decode(br, tr.var_dh)
					v3, _, ok3 := _jbig2_huff_decode(br, tr.var_dx)
					v4, _, ok4 := _jbig2_huff_decode(br, tr.var_dy)
					rsize, _, ok5 := _jbig2_huff_decode(br, tr.var_rsize)
					if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || rsize < 0 {
						return {}, .JBIG2_Invalid_Data
					}
					rdw, rdh, rdx, rdy = v1, v2, v3, v4
					_jbig2_br_align(br)
					if rsize > i64(len(br.data) - br.byte_pos) {
						return {}, .Truncated_Input
					}
					ref_w := ib_ref.width + int(rdw)
					ref_h := ib_ref.height + int(rdh)
					if ref_w < 0 || ref_h < 0 || ref_w > MAX_JBIG2_WIDTH {
						return {}, .JBIG2_Invalid_Data
					}
					if tr.max_out_bytes > 0 {
						ref_rb := (ref_w + 7) / 8
						ref_bytes, ok_rf := checked_mul_int(ref_rb, ref_h)
						if !ok_rf || ref_bytes > tr.max_out_bytes {
							return {}, .Output_Budget_Exceeded
						}
					}
					ref_mq: MQ_Decoder
					mq_init(&ref_mq, br.data[br.byte_pos:br.byte_pos + int(rsize)])
					br.byte_pos += int(rsize)
					dx_off := (int(rdw) >> 1) + int(rdx)
					dy_off := (int(rdh) >> 1) + int(rdy)
					refined_bmp = _jbig2_decode_refinement_mq(&ref_mq, JBIG2_Refinement_Params{
						width    = ref_w,
						height   = ref_h,
						ref      = ib_ref,
						dx       = dx_off,
						dy       = dy_off,
						template = tr.sbrtemplate,
						at       = tr.sbrat,
					}, ctxs.gr_cx, allocator) or_return
				} else {
					v1, _ := _jbig2_ia_decode(mq, ctxs.iardw)
					v2, _ := _jbig2_ia_decode(mq, ctxs.iardh)
					v3, _ := _jbig2_ia_decode(mq, ctxs.iardx)
					v4, _ := _jbig2_ia_decode(mq, ctxs.iardy)
					rdw, rdh, rdx, rdy = v1, v2, v3, v4
					ref_w := ib_ref.width + int(rdw)
					ref_h := ib_ref.height + int(rdh)
					if ref_w < 0 || ref_h < 0 || ref_w > MAX_JBIG2_WIDTH {
						return {}, .JBIG2_Invalid_Data
					}
					if tr.max_out_bytes > 0 {
						ref_rb := (ref_w + 7) / 8
						ref_bytes, ok_rf := checked_mul_int(ref_rb, ref_h)
						if !ok_rf || ref_bytes > tr.max_out_bytes {
							return {}, .Output_Budget_Exceeded
						}
					}
					dx_off := (int(rdw) >> 1) + int(rdx)
					dy_off := (int(rdh) >> 1) + int(rdy)
					refined_bmp = _jbig2_decode_refinement_mq(mq, JBIG2_Refinement_Params{
						width    = ref_w,
						height   = ref_h,
						ref      = ib_ref,
						dx       = dx_off,
						dy       = dy_off,
						template = tr.sbrtemplate,
						at       = tr.sbrat,
					}, ctxs.gr_cx, allocator) or_return
				}
				ib = &refined_bmp
				ib_owned = true
			}

			// Exact placement per ITU-T T.88 §6.4.11:
			// ref_corner: 0=BOTTOMLEFT, 1=TOPLEFT, 2=BOTTOMRIGHT, 3=TOPRIGHT
			wi := ib.width
			hi := ib.height
			px, py: int
			if tr.transposed {
				if tr.ref_corner == 0 || tr.ref_corner == 2 {
					cur_s += i64(hi) - 1
				}
				switch tr.ref_corner {
				case 0: // BOTTOMLEFT
					px = int(ti)
					py = int(cur_s) - hi + 1
				case 1: // TOPLEFT
					px = int(ti)
					py = int(cur_s)
					cur_s += i64(hi) - 1
				case 2: // BOTTOMRIGHT
					px = int(ti) - wi + 1
					py = int(cur_s) - hi + 1
				case 3: // TOPRIGHT
					px = int(ti) - wi + 1
					py = int(cur_s)
					cur_s += i64(hi) - 1
				}
			} else {
				if tr.ref_corner == 2 || tr.ref_corner == 3 {
					cur_s += i64(wi) - 1
				}
				switch tr.ref_corner {
				case 0: // BOTTOMLEFT
					px = int(cur_s)
					py = int(ti) - hi + 1
					cur_s += i64(wi) - 1
				case 1: // TOPLEFT
					px = int(cur_s)
					py = int(ti)
					cur_s += i64(wi) - 1
				case 2: // BOTTOMRIGHT
					px = int(cur_s) - wi + 1
					py = int(ti) - hi + 1
				case 3: // TOPRIGHT
					px = int(cur_s) - wi + 1
					py = int(ti)
				}
			}
			_jbig2_bmp_blit(&out, ib, px, py, tr.sbcombop)
			if ib_owned {
				_jbig2_bmp_destroy(&refined_bmp)
				ib_owned = false
			}
			n_inst += 1
		}
	}
	return out, .None
}

@(private="file")
_jbig2_decode_text_region :: proc(
	st: ^JBIG2_State,
	hdr: JBIG2_Segment_Header,
	data: []u8,
	symbols: []^JBIG2_Bitmap,
	custom_tables: []^JBIG2_Huff_Table,
	allocator: runtime.Allocator,
) -> (bmp: JBIG2_Bitmap, err: Error) {
	if len(data) < 19 {
		return {}, .Truncated_Input
	}
	rw := int(_read_u32be(data[0:4]))
	rh := int(_read_u32be(data[4:8]))
	if rw < 0 || rh < 0 || rw > MAX_JBIG2_WIDTH {
		return {}, .Output_Budget_Exceeded
	}
	rb := (rw + 7) / 8
	need, ok_need := checked_mul_int(rb, rh)
	if !ok_need || need > st.max_out_bytes {
		return {}, .Output_Budget_Exceeded
	}

	flags := _read_u16be(data[17:19])
	sbhuff := (flags & 1) != 0
	sbrefine := (flags & 2) != 0
	log_sbstrips := u32((flags >> 2) & 3)
	ref_corner := int((flags >> 4) & 3)
	transposed := (flags & (1 << 6)) != 0
	sbcombop := JBIG2_Combine_Op((flags >> 7) & 3)
	sbdefpixel := (flags & (1 << 9)) != 0
	sbdsoffset_raw := int((flags >> 10) & 0x1F)
	sbdsoffset := sbdsoffset_raw - 32 if sbdsoffset_raw >= 16 else sbdsoffset_raw
	sbrtemplate := u8((flags >> 15) & 1)

	pos := 19
	var_fs, var_ds, var_dt, var_dw, var_dh, var_dx, var_dy, var_rsize: ^JBIG2_Huff_Table
	if sbhuff {
		if pos + 2 > len(data) {
			return {}, .Truncated_Input
		}
		hflags := _read_u16be(data[pos:pos + 2])
		pos += 2

		cust_idx := 0
		pick_table := proc(sel: u16, map_ids: [4]int, custom_tables: []^JBIG2_Huff_Table, cust_idx: ^int) -> (^JBIG2_Huff_Table, Error) {
			if int(sel) >= len(map_ids) {
				return nil, .JBIG2_Invalid_Segment
			}
			id := map_ids[sel]
			if id == 0 {
				if cust_idx^ >= len(custom_tables) {
					return nil, .JBIG2_Invalid_Segment
				}
				t := custom_tables[cust_idx^]
				cust_idx^ += 1
				return t, .None
			}
			if id < 0 {
				return nil, .JBIG2_Invalid_Segment
			}
			return &_std_huff_tables[id], .None
		}

		var_fs = pick_table(hflags & 3, {6, 7, -1, 0}, custom_tables, &cust_idx) or_return
		var_ds = pick_table((hflags >> 2) & 3, {8, 9, 10, 0}, custom_tables, &cust_idx) or_return
		var_dt = pick_table((hflags >> 4) & 3, {11, 12, 13, 0}, custom_tables, &cust_idx) or_return
		var_dw = pick_table((hflags >> 6) & 3, {14, 15, -1, 0}, custom_tables, &cust_idx) or_return
		var_dh = pick_table((hflags >> 8) & 3, {14, 15, -1, 0}, custom_tables, &cust_idx) or_return
		var_dx = pick_table((hflags >> 10) & 3, {14, 15, -1, 0}, custom_tables, &cust_idx) or_return
		var_dy = pick_table((hflags >> 12) & 3, {14, 15, -1, 0}, custom_tables, &cust_idx) or_return
		var_rsize = pick_table((hflags >> 14) & 1, {1, 0, -1, -1}, custom_tables, &cust_idx) or_return
	}

	sbrat: [4]i8
	if sbrefine && sbrtemplate == 0 {
		if pos + 4 > len(data) {
			return {}, .Truncated_Input
		}
		for i in 0 ..< 4 {
			sbrat[i] = i8(data[pos + i])
		}
		pos += 4
	}

	if pos + 4 > len(data) {
		return {}, .Truncated_Input
	}
	num_instances := int(_read_u32be(data[pos:pos + 4]))
	pos += 4

	if len(symbols) == 0 && num_instances > 0 {
		return {}, .JBIG2_Cycle_Or_Bad_Ref
	}
	if sbrefine && len(symbols) == 0 {
		return {}, .JBIG2_Cycle_Or_Bad_Ref
	}
	if num_instances == 0 || rw == 0 || rh == 0 {
		return _jbig2_bmp_create(rw, rh, sbdefpixel, allocator)
	}

	sym_huff_codes: []JBIG2_Huff_Line
	sym_huff_sorted: []int
	sym_huff_tbl: JBIG2_Huff_Table
	defer {
		delete(sym_huff_codes, allocator)
		delete(sym_huff_sorted, allocator)
	}

	br := JBIG2_Bit_Reader{data = data[pos:]}
	if sbhuff {
		run_lens, rerr := make([]u8, 35, allocator)
		if rerr != nil {
			return {}, .Allocation_Failed
		}
		defer delete(run_lens, allocator)
		for i in 0 ..< 35 {
			v, ok := _jbig2_br_read_bits(&br, 4)
			if !ok {
				return {}, .Truncated_Input
			}
			run_lens[i] = u8(v)
		}
		run_lines, rl_err := make([]JBIG2_Huff_Line, 35, allocator)
		if rl_err != nil {
			return {}, .Allocation_Failed
		}
		defer delete(run_lines, allocator)
		for i in 0 ..< 35 {
			run_lines[i] = {prefix_len = run_lens[i], range_low = i32(i)}
		}
		run_sorted: [35]int
		run_tbl := JBIG2_Huff_Table{lines = run_lines}
		_build_canonical_huff_tbl(&run_tbl, run_sorted[:])

		sym_lens, sl_err := make([]u8, len(symbols), allocator)
		if sl_err != nil {
			return {}, .Allocation_Failed
		}
		defer delete(sym_lens, allocator)

		idx := 0
		for idx < len(symbols) {
			code, _, ok := _jbig2_huff_decode(&br, &run_tbl)
			if !ok {
				return {}, .JBIG2_Invalid_Data
			}
			c := int(code)
			if c < 32 {
				sym_lens[idx] = u8(c)
				idx += 1
			} else if c == 32 {
				if idx == 0 {
					return {}, .JBIG2_Invalid_Data
				}
				rep, okr := _jbig2_br_read_bits(&br, 2)
				if !okr {
					return {}, .Truncated_Input
				}
				prev_len := sym_lens[idx - 1]
				for _ in 0 ..< int(rep) + 3 {
					if idx >= len(symbols) {
						return {}, .JBIG2_Invalid_Data
					}
					sym_lens[idx] = prev_len
					idx += 1
				}
			} else if c == 33 {
				rep, okr := _jbig2_br_read_bits(&br, 3)
				if !okr {
					return {}, .Truncated_Input
				}
				for _ in 0 ..< int(rep) + 3 {
					if idx >= len(symbols) {
						return {}, .JBIG2_Invalid_Data
					}
					sym_lens[idx] = 0
					idx += 1
				}
			} else if c == 34 {
				rep, okr := _jbig2_br_read_bits(&br, 7)
				if !okr {
					return {}, .Truncated_Input
				}
				for _ in 0 ..< int(rep) + 11 {
					if idx >= len(symbols) {
						return {}, .JBIG2_Invalid_Data
					}
					sym_lens[idx] = 0
					idx += 1
				}
			}
		}
		_jbig2_br_align(&br)

		sc_err: runtime.Allocator_Error
		sym_huff_codes, sc_err = make([]JBIG2_Huff_Line, len(symbols), allocator)
		if sc_err != nil {
			return {}, .Allocation_Failed
		}
		sym_huff_sorted, sc_err = make([]int, len(symbols), allocator)
		if sc_err != nil {
			return {}, .Allocation_Failed
		}
		for i in 0 ..< len(symbols) {
			sym_huff_codes[i] = {prefix_len = sym_lens[i], range_low = i32(i)}
		}
		sym_huff_tbl = {lines = sym_huff_codes}
		_build_canonical_huff_tbl(&sym_huff_tbl, sym_huff_sorted)
	}

	mq: MQ_Decoder
	if !sbhuff {
		mq_init(&mq, data[pos:])
	}
	iadt, iafs, iads, iait, iari, iardw, iardh, iardx, iardy: JBIG2_Int_Ctx
	sym_code_len: u32 = 0
	for (1 << sym_code_len) < len(symbols) {
		sym_code_len += 1
	}
	iaid_cx, iaid_err := make([]MQ_Context, 1 << (sym_code_len + 1), allocator)
	if iaid_err != nil {
		return {}, .Allocation_Failed
	}
	defer delete(iaid_cx, allocator)

	gr_cx_size := (1 << 13) if sbrtemplate == 0 else (1 << 10)
	gr_cx, gr_err := make([]MQ_Context, gr_cx_size, allocator)
	if gr_err != nil {
		return {}, .Allocation_Failed
	}
	defer delete(gr_cx, allocator)

	return _jbig2_decode_text_region_body(
		JBIG2_Text_Region_Run{
			width        = rw,
			height       = rh,
			num_instances = num_instances,
			symbols      = symbols,
			sbhuff       = sbhuff,
			sbrefine     = sbrefine,
			log_sbstrips = log_sbstrips,
			ref_corner   = ref_corner,
			transposed   = transposed,
			sbcombop     = sbcombop,
			sbdefpixel   = sbdefpixel,
			sbdsoffset   = sbdsoffset,
			sbrtemplate  = sbrtemplate,
			sbrat        = sbrat,
			sym_huff_tbl = &sym_huff_tbl if sbhuff else nil,
			var_fs       = var_fs,
			var_ds       = var_ds,
			var_dt       = var_dt,
			var_dw       = var_dw,
			var_dh       = var_dh,
			var_dx       = var_dx,
			var_dy       = var_dy,
			var_rsize    = var_rsize,
			max_out_bytes = st.max_out_bytes,
		},
		&br,
		&mq,
		JBIG2_Text_Region_Ctxs{
			iadt         = &iadt,
			iafs         = &iafs,
			iads         = &iads,
			iait         = &iait,
			iari         = &iari,
			iardw        = &iardw,
			iardh        = &iardh,
			iardx        = &iardx,
			iardy        = &iardy,
			iaid_cx      = iaid_cx,
			sym_code_len = sym_code_len,
			gr_cx        = gr_cx,
		},
		allocator,
	)
}

// ============================================================================
// Symbol Dictionary Decoder (Segment Type 0, ITU-T T.88 §6.5 / §7.4.2)
// ============================================================================

@(private="file")
_jbig2_decode_symbol_dict :: proc(
	st: ^JBIG2_State,
	hdr: JBIG2_Segment_Header,
	data: []u8,
	allocator: runtime.Allocator,
) -> (res: JBIG2_Segment_Result, err: Error) {
	if len(data) < 10 {
		return {}, .Truncated_Input
	}
	flags := _read_u16be(data[0:2])
	sdhuff := (flags & 1) != 0
	sdrefagg := (flags & 2) != 0
	sdhuff_dh := (flags >> 2) & 3
	sdhuff_dw := (flags >> 4) & 3
	sdhuff_bmsize := (flags >> 6) & 1
	sdhuff_agginst := (flags >> 7) & 1
	ctx_used := (flags & (1 << 8)) != 0
	ctx_retained := (flags & (1 << 9)) != 0
	sdtemplate := u8((flags >> 10) & 3)
	sdrtemplate := u8((flags >> 12) & 1)

	pos := 2
	sdat: [8]i8
	if !sdhuff {
		at_len := 8 if sdtemplate == 0 else 2
		if pos + at_len > len(data) {
			return {}, .Truncated_Input
		}
		for i in 0 ..< at_len {
			sdat[i] = i8(data[pos + i])
		}
		pos += at_len
	}
	sdrat: [4]i8
	if sdrefagg && sdrtemplate == 0 {
		if pos + 4 > len(data) {
			return {}, .Truncated_Input
		}
		for i in 0 ..< 4 {
			sdrat[i] = i8(data[pos + i])
		}
		pos += 4
	}
	if pos + 8 > len(data) {
		return {}, .Truncated_Input
	}
	sdnumexsyms := int(_read_u32be(data[pos:pos + 4]))
	sdnumnewsyms := int(_read_u32be(data[pos + 4:pos + 8]))
	pos += 8

	if sdnumexsyms < 0 || sdnumnewsyms < 0 || sdnumexsyms > MAX_JBIG2_SYMBOLS || sdnumnewsyms > MAX_JBIG2_SYMBOLS {
		return {}, .Output_Budget_Exceeded
	}

	// Collect imported symbols and custom Huffman tables from referred-to segments.
	in_syms := make([dynamic]^JBIG2_Bitmap, 0, 64, allocator)
	defer delete(in_syms)
	custom_tables := make([dynamic]^JBIG2_Huff_Table, 0, 8, allocator)
	defer delete(custom_tables)

	var_ctx_seg: ^JBIG2_Segment_Result = nil
	for r_id in hdr.referred_to {
		sr, ok := &st.segments[r_id]
		if !ok {
			return {}, .JBIG2_Cycle_Or_Bad_Ref
		}
		if sr.type == 0 {
			if len(in_syms) + len(sr.symbols) > MAX_JBIG2_SYMBOLS {
				return {}, .Output_Budget_Exceeded
			}
			for &sym in sr.symbols {
				append(&in_syms, &sym)
			}
			var_ctx_seg = sr
		} else if sr.type == 53 && sr.has_table {
			append(&custom_tables, &sr.table)
		}
	}
	sdnuminsyms := len(in_syms)
	total_syms := sdnuminsyms + sdnumnewsyms
	if total_syms > MAX_JBIG2_SYMBOLS || st.total_dict_syms + sdnumexsyms > MAX_JBIG2_PAGE_SYMBOLS {
		return {}, .Output_Budget_Exceeded
	}

	// Select Huffman tables if sdhuff == true
	var_dh, var_dw, var_bmsize, var_agginst: ^JBIG2_Huff_Table
	if sdhuff {
		cust_idx := 0
		pick := proc(sel: u16, ids: [4]int, ct: []^JBIG2_Huff_Table, ci: ^int) -> (^JBIG2_Huff_Table, Error) {
			id := ids[sel]
			if id == 0 {
				if ci^ >= len(ct) {
					return nil, .JBIG2_Invalid_Segment
				}
				t := ct[ci^]
				ci^ += 1
				return t, .None
			}
			if id < 0 {
				return nil, .JBIG2_Invalid_Segment
			}
			return &_std_huff_tables[id], .None
		}
		var_dh = pick(sdhuff_dh, {4, 5, -1, 0}, custom_tables[:], &cust_idx) or_return
		var_dw = pick(sdhuff_dw, {2, 3, -1, 0}, custom_tables[:], &cust_idx) or_return
		var_bmsize = pick(sdhuff_bmsize, {1, 0, -1, -1}, custom_tables[:], &cust_idx) or_return
		var_agginst = pick(sdhuff_agginst, {1, 0, -1, -1}, custom_tables[:], &cust_idx) or_return
	}

	// Allocate MQ contexts (reusing from referred dictionary if ctx_used)
	gb_len := 1 << (16 if sdtemplate == 0 else (13 if sdtemplate == 1 else 10))
	gr_len := 1 << (13 if sdrtemplate == 0 else 10)
	gb_ctx, e1 := make([]MQ_Context, gb_len, allocator)
	if e1 != nil {
		return {}, .Allocation_Failed
	}
	gr_ctx, e2 := make([]MQ_Context, gr_len, allocator)
	if e2 != nil {
		delete(gb_ctx, allocator)
		return {}, .Allocation_Failed
	}
	defer if err != .None || !ctx_retained {
		delete(gb_ctx, allocator)
		delete(gr_ctx, allocator)
	}
	if ctx_used && var_ctx_seg != nil {
		if len(var_ctx_seg.gb_ctx) == len(gb_ctx) {
			copy(gb_ctx, var_ctx_seg.gb_ctx)
		}
		if len(var_ctx_seg.gr_ctx) == len(gr_ctx) {
			copy(gr_ctx, var_ctx_seg.gr_ctx)
		}
	}

	new_syms := make([]JBIG2_Bitmap, sdnumnewsyms, allocator)
	defer if err != .None {
		for &s in new_syms {
			_jbig2_bmp_destroy(&s)
		}
		delete(new_syms, allocator)
	}

	all_ptrs := make([dynamic]^JBIG2_Bitmap, sdnuminsyms, total_syms, allocator)
	defer delete(all_ptrs)
	for i in 0 ..< sdnuminsyms {
		all_ptrs[i] = in_syms[i]
	}

	br := JBIG2_Bit_Reader{data = data[pos:]}
	mq: MQ_Decoder
	if !sdhuff || sdrefagg {
		mq_init(&mq, data[pos:])
	}

	iadh, iadw, iaex, iaai, iadt, iafs, iads, iait, iari, iardw, iardh, iardx, iardy: JBIG2_Int_Ctx
	sym_code_len: u32 = 0
	for (1 << sym_code_len) < max(total_syms, 1) {
		sym_code_len += 1
	}
	iaid_cx, iaid_err := make([]MQ_Context, 1 << (sym_code_len + 1), allocator)
	if iaid_err != nil {
		return {}, .Allocation_Failed
	}
	defer delete(iaid_cx, allocator)

	nsyms_decoded := 0
	hc_height := 0

	for nsyms_decoded < sdnumnewsyms {
		if (!sdhuff || sdrefagg) && mq.eof_byteins > 64 {
			return {}, .Truncated_Input
		}
		delta_h: i64
		if sdhuff {
			v, _, ok := _jbig2_huff_decode(&br, var_dh)
			if !ok {
				return {}, .JBIG2_Invalid_Data
			}
			delta_h = v
		} else {
			v, _ := _jbig2_ia_decode(&mq, &iadh)
			delta_h = v
		}
		if delta_h < -i64(hc_height) || delta_h > i64(MAX_JBIG2_WIDTH - hc_height) {
			return {}, .Output_Budget_Exceeded
		}
		hc_height += int(delta_h)
		if hc_height < 0 || hc_height > MAX_JBIG2_WIDTH {
			return {}, .Output_Budget_Exceeded
		}

		sym_width := 0
		hc_first := nsyms_decoded
		total_hc_width := 0

		for {
			if (!sdhuff || sdrefagg) && mq.eof_byteins > 64 {
				return {}, .Truncated_Input
			}
			delta_w: i64
			oob := false
			if sdhuff {
				v, is_o, ok := _jbig2_huff_decode(&br, var_dw)
				if !ok {
					return {}, .JBIG2_Invalid_Data
				}
				delta_w, oob = v, is_o
			} else {
				v, is_o := _jbig2_ia_decode(&mq, &iadw)
				delta_w, oob = v, is_o
			}
			if oob {
				break
			}
			if nsyms_decoded >= sdnumnewsyms {
				return {}, .JBIG2_Invalid_Data
			}
			if delta_w < -i64(sym_width) || delta_w > i64(MAX_JBIG2_WIDTH - sym_width) {
				return {}, .Output_Budget_Exceeded
			}
			sym_width += int(delta_w)
			next_tot_w, ok_tw := checked_add_int(total_hc_width, sym_width)
			if !ok_tw || next_tot_w > MAX_JBIG2_COLLECTIVE_W {
				return {}, .Output_Budget_Exceeded
			}
			total_hc_width = next_tot_w

			if !(sdhuff && !sdrefagg) {
				sym_rb := (sym_width + 7) / 8
				sym_bytes, ok_sb := checked_mul_int(sym_rb, hc_height)
				if !ok_sb || sym_bytes > st.max_out_bytes {
					return {}, .Output_Budget_Exceeded
				}
			}

			if !sdhuff && !sdrefagg {
				// Direct generic MQ bitmap for single symbol.
				sbmp := _jbig2_decode_generic_mq(&mq, JBIG2_Generic_Params{
					width    = sym_width,
					height   = hc_height,
					template = sdtemplate,
					at       = sdat,
				}, gb_ctx, allocator) or_return
				new_syms[nsyms_decoded] = sbmp
				append(&all_ptrs, &new_syms[nsyms_decoded])
			} else if sdrefagg {
				ref_inst: i64
				if sdhuff {
					v, _, ok := _jbig2_huff_decode(&br, var_agginst)
					if !ok {
						return {}, .JBIG2_Invalid_Data
					}
					ref_inst = v
				} else {
					v, _ := _jbig2_ia_decode(&mq, &iaai)
					ref_inst = v
				}
				if ref_inst <= 0 || ref_inst > MAX_JBIG2_SYMBOLS {
					return {}, .JBIG2_Invalid_Data
				}
				if ref_inst == 1 {
					// Single refinement symbol (1-to-1)
					if len(all_ptrs) == 0 {
						return {}, .JBIG2_Cycle_Or_Bad_Ref
					}
					sid: int
					rdx, rdy: int
					if sdhuff {
						v_id, ok_id := _jbig2_br_read_bits(&br, max(sym_code_len, 1))
						v_dx, _, ok_x := _jbig2_huff_decode(&br, &_std_huff_tables[15])
						v_dy, _, ok_y := _jbig2_huff_decode(&br, &_std_huff_tables[15])
						bmsz, _, ok_sz := _jbig2_huff_decode(&br, &_std_huff_tables[1])
						if !ok_id || !ok_x || !ok_y || !ok_sz || bmsz < 0 {
							return {}, .JBIG2_Invalid_Data
						}
						sid = int(v_id)
						rdx, rdy = int(v_dx), int(v_dy)
						_jbig2_br_align(&br)
						if bmsz > i64(len(br.data) - br.byte_pos) {
							return {}, .Truncated_Input
						}
						if sid < 0 || sid >= len(all_ptrs) {
							return {}, .JBIG2_Invalid_Data
						}
						ref_mq: MQ_Decoder
						mq_init(&ref_mq, br.data[br.byte_pos:br.byte_pos + int(bmsz)])
						br.byte_pos += int(bmsz)
						sbmp := _jbig2_decode_refinement_mq(&ref_mq, JBIG2_Refinement_Params{
							width    = sym_width,
							height   = hc_height,
							ref      = all_ptrs[sid],
							dx       = rdx,
							dy       = rdy,
							template = sdrtemplate,
							at       = sdrat,
						}, gr_ctx, allocator) or_return
						new_syms[nsyms_decoded] = sbmp
						append(&all_ptrs, &new_syms[nsyms_decoded])
					} else {
						sid = int(_jbig2_iaid_decode(&mq, iaid_cx, sym_code_len))
						if sid < 0 || sid >= len(all_ptrs) {
							return {}, .JBIG2_Invalid_Data
						}
						vx, _ := _jbig2_ia_decode(&mq, &iardx)
						vy, _ := _jbig2_ia_decode(&mq, &iardy)
						sbmp := _jbig2_decode_refinement_mq(&mq, JBIG2_Refinement_Params{
							width    = sym_width,
							height   = hc_height,
							ref      = all_ptrs[sid],
							dx       = int(vx),
							dy       = int(vy),
							template = sdrtemplate,
							at       = sdrat,
						}, gr_ctx, allocator) or_return
						new_syms[nsyms_decoded] = sbmp
						append(&all_ptrs, &new_syms[nsyms_decoded])
					}
				} else {
					// Aggregate text region inside symbol dictionary (ITU-T T.88 §6.5.8.2.3).
					if len(all_ptrs) == 0 {
						return {}, .JBIG2_Cycle_Or_Bad_Ref
					}
					sbmp := _jbig2_decode_text_region_body(
						JBIG2_Text_Region_Run{
							width          = sym_width,
							height         = hc_height,
							num_instances  = int(ref_inst),
							symbols        = all_ptrs[:],
							sbhuff         = sdhuff,
							sbrefine       = true,
							log_sbstrips   = 0,
							ref_corner     = 1, // TOPLEFT per T.88 §6.5.8.2.3
							transposed     = false,
							sbcombop       = .Or,
							sbdefpixel     = false,
							sbdsoffset     = 0,
							sbrtemplate    = sdrtemplate,
							sbrat          = sdrat,
							fixed_sym_bits = max(sym_code_len, 1),
							var_fs         = &_std_huff_tables[6],
							var_ds         = &_std_huff_tables[8],
							var_dt         = &_std_huff_tables[11],
							var_dw         = &_std_huff_tables[15],
							var_dh         = &_std_huff_tables[15],
							var_dx         = &_std_huff_tables[15],
							var_dy         = &_std_huff_tables[15],
							var_rsize      = &_std_huff_tables[1],
							max_out_bytes  = st.max_out_bytes,
						},
						&br,
						&mq,
						JBIG2_Text_Region_Ctxs{
							iadt         = &iadt,
							iafs         = &iafs,
							iads         = &iads,
							iait         = &iait,
							iari         = &iari,
							iardw        = &iardw,
							iardh        = &iardh,
							iardx        = &iardx,
							iardy        = &iardy,
							iaid_cx      = iaid_cx,
							sym_code_len = sym_code_len,
							gr_cx        = gr_ctx,
						},
						allocator,
					) or_return
					new_syms[nsyms_decoded] = sbmp
					append(&all_ptrs, &new_syms[nsyms_decoded])
				}
			} else {
				// sdhuff && !sdrefagg: widths collected first, collective bitmap decoded after OOB!
				new_syms[nsyms_decoded].width = sym_width
				new_syms[nsyms_decoded].height = hc_height
			}
			nsyms_decoded += 1
		}

		if sdhuff && !sdrefagg && nsyms_decoded > hc_first {
			bmsize, _, ok_bm := _jbig2_huff_decode(&br, var_bmsize)
			if !ok_bm || bmsize < 0 {
				return {}, .JBIG2_Invalid_Data
			}
			_jbig2_br_align(&br)
			if bmsize > i64(len(br.data) - br.byte_pos) {
				return {}, .Truncated_Input
			}
			coll: JBIG2_Bitmap
			dict_coll_budget, ok_cb := checked_mul_int(st.max_out_bytes, 64)
			if !ok_cb {
				dict_coll_budget = st.max_out_bytes
			}
			coll_rb := (total_hc_width + 7) / 8
			coll_bytes, ok_cbytes := checked_mul_int(coll_rb, hc_height)
			if !ok_cbytes || total_hc_width > MAX_JBIG2_COLLECTIVE_W || coll_bytes > dict_coll_budget {
				return {}, .Output_Budget_Exceeded
			}
			if bmsize == 0 {
				// Uncompressed collective bitmap!
				if br.byte_pos + coll_bytes > len(br.data) {
					return {}, .Truncated_Input
				}
				coll = _jbig2_bmp_create(total_hc_width, hc_height, false, allocator, MAX_JBIG2_COLLECTIVE_W) or_return
				copy(coll.data, br.data[br.byte_pos:br.byte_pos + coll_bytes])
				br.byte_pos += coll_bytes
			} else {
				c, _, cerr := _jbig2_decode_generic_mmr(br.data[br.byte_pos:br.byte_pos + int(bmsize)], total_hc_width, hc_height, allocator, MAX_JBIG2_COLLECTIVE_W)
				if cerr != .None {
					return {}, cerr
				}
				coll = c
				br.byte_pos += int(bmsize)
			}

			x_off := 0
			for k in hc_first ..< nsyms_decoded {
				sw := new_syms[k].width
				sb, sberr := _jbig2_bmp_create(sw, hc_height, false, allocator)
				if sberr != .None {
					_jbig2_bmp_destroy(&coll)
					return {}, sberr
				}
				_jbig2_bmp_blit(&sb, &coll, -x_off, 0, .Replace)
				new_syms[k] = sb
				append(&all_ptrs, &new_syms[k])
				x_off += sw
			}
			_jbig2_bmp_destroy(&coll)
		}
	}

	// Decode export flags (EXFLAGS)
	ex_flags := make([]bool, total_syms, allocator)
	defer delete(ex_flags, allocator)
	cur_ex := false
	ex_idx := 0
	ex_count := 0
	zero_runs := 0
	for ex_idx < total_syms {
		run: i64
		if sdhuff {
			v, is_o, ok := _jbig2_huff_decode(&br, &_std_huff_tables[1])
			if !ok || is_o {
				return {}, .JBIG2_Invalid_Data
			}
			run = v
		} else {
			if mq.eof_byteins > 32 {
				return {}, .Truncated_Input
			}
			v, is_o := _jbig2_ia_decode(&mq, &iaex)
			if is_o {
				return {}, .JBIG2_Invalid_Data
			}
			run = v
		}
		if run < 0 || ex_idx + int(run) > total_syms {
			return {}, .JBIG2_Invalid_Data
		}
		if run == 0 {
			zero_runs += 1
			if zero_runs > 4 {
				return {}, .JBIG2_Invalid_Data
			}
		} else {
			zero_runs = 0
		}
		for _ in 0 ..< int(run) {
			ex_flags[ex_idx] = cur_ex
			if cur_ex {
				ex_count += 1
			}
			ex_idx += 1
		}
		cur_ex = !cur_ex
	}
	if ex_count != sdnumexsyms {
		return {}, .JBIG2_Invalid_Data
	}

	exported := make([]JBIG2_Bitmap, sdnumexsyms, allocator)
	defer if err != .None {
		for &eb in exported {
			_jbig2_bmp_destroy(&eb)
		}
		delete(exported, allocator)
	}
	out_idx := 0
	for i in 0 ..< total_syms {
		if ex_flags[i] {
			if i < sdnuminsyms {
				// A dictionary can refer to the same segment multiple times.
				// Retain the pixels even if a later segment replaces the original.
				src := all_ptrs[i]
				if src.data != nil {
					if src.owners == nil {
						owners, alloc_err := new(int, src.allocator)
						if alloc_err != nil { return {}, .Allocation_Failed }
						owners^ = 1
						src.owners = owners
					}
					src.owners^ += 1
				}
				exported[out_idx] = src^
			} else {
				// Move newly created symbol directly!
				exported[out_idx] = new_syms[i - sdnuminsyms]
				new_syms[i - sdnuminsyms] = {}
			}
			out_idx += 1
		}
	}
	for &s in new_syms {
		_jbig2_bmp_destroy(&s)
	}
	delete(new_syms, allocator)

	res.seg_num = hdr.seg_num
	res.type = hdr.type
	res.symbols = exported
	st.total_dict_syms += len(exported)
	if ctx_retained {
		res.gb_ctx = gb_ctx
		res.gr_ctx = gr_ctx
	}
	return res, .None
}

// ============================================================================
// Pattern Dictionary (16) & Halftone Region (20, 22, 23)
// ============================================================================

@(private="file")
_jbig2_decode_pattern_dict :: proc(
	st: ^JBIG2_State,
	hdr: JBIG2_Segment_Header,
	data: []u8,
	allocator: runtime.Allocator,
) -> (res: JBIG2_Segment_Result, err: Error) {
	if len(data) < 7 {
		return {}, .Truncated_Input
	}
	flags := data[0]
	hdmmr := (flags & 1) != 0
	hdtemplate := (flags >> 1) & 3
	hdpw := int(data[1])
	hdph := int(data[2])
	graymax := int(_read_u32be(data[3:7]))
	if hdpw <= 0 || hdph <= 0 || graymax < 0 || graymax >= 65536 {
		return {}, .Output_Budget_Exceeded
	}
	num_pats := graymax + 1
	coll_w, ok_w := checked_mul_int(num_pats, hdpw)
	if !ok_w || coll_w > MAX_JBIG2_WIDTH {
		return {}, .Output_Budget_Exceeded
	}
	coll_rb := (coll_w + 7) / 8
	coll_bytes, ok_cb := checked_mul_int(coll_rb, hdph)
	if !ok_cb || coll_bytes > st.max_out_bytes {
		return {}, .Output_Budget_Exceeded
	}

	coll: JBIG2_Bitmap
	if hdmmr {
		coll, _, err = _jbig2_decode_generic_mmr(data[7:], coll_w, hdph, allocator)
		if err != .None {
			return {}, err
		}
	} else {
		cx_len := 1 << (16 if hdtemplate == 0 else (13 if hdtemplate == 1 else 10))
		cx, cerr := make([]MQ_Context, cx_len, allocator)
		if cerr != nil {
			return {}, .Allocation_Failed
		}
		defer delete(cx, allocator)
		mq: MQ_Decoder
		mq_init(&mq, data[7:])
		at := [8]i8{-i8(hdpw), 0, -3, -1, 2, -2, -2, -2}
		if hdtemplate != 0 {
			at = {-i8(hdpw), 0, 0, 0, 0, 0, 0, 0}
		}
		coll = _jbig2_decode_generic_mq(&mq, JBIG2_Generic_Params{
			width    = coll_w,
			height   = hdph,
			template = hdtemplate,
			at       = at,
		}, cx, allocator) or_return
	}
	defer _jbig2_bmp_destroy(&coll)

	pats := make([]JBIG2_Bitmap, num_pats, allocator)
	defer if err != .None {
		for &p in pats {
			_jbig2_bmp_destroy(&p)
		}
		delete(pats, allocator)
	}
	for i in 0 ..< num_pats {
		pats[i] = _jbig2_bmp_create(hdpw, hdph, false, allocator) or_return
		_jbig2_bmp_blit(&pats[i], &coll, -i * hdpw, 0, .Replace)
	}

	res.seg_num = hdr.seg_num
	res.type = hdr.type
	res.patterns = pats
	return res, .None
}

@(private="file")
_jbig2_decode_halftone_region :: proc(
	st: ^JBIG2_State,
	hdr: JBIG2_Segment_Header,
	data: []u8,
	pats: []JBIG2_Bitmap,
	allocator: runtime.Allocator,
) -> (bmp: JBIG2_Bitmap, err: Error) {
	if len(data) < 39 {
		return {}, .Truncated_Input
	}
	rw := int(_read_u32be(data[0:4]))
	rh := int(_read_u32be(data[4:8]))
	if rw < 0 || rh < 0 || rw > MAX_JBIG2_WIDTH {
		return {}, .Output_Budget_Exceeded
	}
	rb := (rw + 7) / 8
	need, ok_n := checked_mul_int(rb, rh)
	if !ok_n || need > st.max_out_bytes {
		return {}, .Output_Budget_Exceeded
	}
	if len(pats) == 0 {
		return {}, .JBIG2_Cycle_Or_Bad_Ref
	}

	flags := data[17]
	hmmr := (flags & 1) != 0
	htemplate := (flags >> 1) & 3
	henableskip := (flags & (1 << 3)) != 0
	hcombop := JBIG2_Combine_Op((flags >> 4) & 7)
	hdefpixel := (flags & (1 << 7)) != 0

	hgw := int(_read_u32be(data[18:22]))
	hgh := int(_read_u32be(data[22:26]))
	hgx := _read_i32be(data[26:30])
	hgy := _read_i32be(data[30:34])
	hrx := i16(_read_u16be(data[34:36]))
	hry := i16(_read_u16be(data[36:38]))

	if hgw <= 0 || hgh <= 0 || hgw > MAX_JBIG2_WIDTH {
		return {}, .Output_Budget_Exceeded
	}
	grid_px, ok_g := checked_mul_int(hgw, hgh)
	gray_bytes, ok_gb := checked_mul_int(grid_px, size_of(u32))
	max_gray_budget, ok_mg := checked_mul_int(st.max_out_bytes, 32)
	if !ok_mg {
		max_gray_budget = MAX_JBIG2_GRAY_BYTES
	}
	if !ok_g || !ok_gb || gray_bytes > min(max_gray_budget, MAX_JBIG2_GRAY_BYTES) {
		return {}, .Output_Budget_Exceeded
	}

	hbpp := 1
	for (1 << u32(hbpp)) < len(pats) {
		hbpp += 1
	}

	out_bmp := _jbig2_bmp_create(rw, rh, hdefpixel, allocator) or_return
	defer if err != .None {
		_jbig2_bmp_destroy(&out_bmp)
	}

	hpw := pats[0].width
	hph := pats[0].height

	// Compute skip mask if HENABLESKIP (ITU-T T.88 §6.6.5.1)
	skip_bmp: JBIG2_Bitmap
	has_skip := false
	defer if has_skip {
		_jbig2_bmp_destroy(&skip_bmp)
	}
	if henableskip {
		skip_bmp = _jbig2_bmp_create(hgw, hgh, false, allocator) or_return
		has_skip = true
		for mg in 0 ..< hgh {
			for ng in 0 ..< hgw {
				xx := (i64(hgx) + i64(mg) * i64(hry) + i64(ng) * i64(hrx)) >> 8
				yy := (i64(hgy) + i64(mg) * i64(hrx) - i64(ng) * i64(hry)) >> 8
				if xx + i64(hpw) <= 0 || xx >= i64(rw) || yy + i64(hph) <= 0 || yy >= i64(rh) {
					_jbig2_bmp_set(&skip_bmp, ng, mg, 1)
				}
			}
		}
	}

	gray_vals, gerr := make([]u32, hgw * hgh, allocator)
	if gerr != nil {
		return {}, .Allocation_Failed
	}
	defer delete(gray_vals, allocator)

	payload := data[38:]
	if hmmr {
		grb := (hgw + 7) / 8
		plane_bytes, ok_pb := checked_mul_int(grb, hgh)
		if !ok_pb || plane_bytes > st.max_out_bytes {
			return {}, .Output_Budget_Exceeded
		}
		plane_buf, pberr := make([]u8, plane_bytes, allocator)
		if pberr != nil {
			return {}, .Allocation_Failed
		}
		defer delete(plane_buf, allocator)

		breader: bytes.Reader
		ccitt_dec: CCITT_Decoder
		ccitt_init(&ccitt_dec, bytes.reader_init(&breader, payload), plane_bytes, CCITT_Params{
			k            = -1,
			columns      = hgw,
			rows         = hgh,
			end_of_block = true,
			black_is_1   = true,
		}, allocator) or_return
		defer ccitt_destroy(&ccitt_dec)

		for j := hbpp - 1; j >= 0; j -= 1 {
			if j < hbpp - 1 {
				ccitt_mmr_next_plane(&ccitt_dec, plane_bytes) or_return
			}
			got := 0
			for got < plane_bytes {
				n, eof, rerr := ccitt_read(&ccitt_dec, plane_buf[got:])
				if rerr != .None {
					return {}, rerr
				}
				got += n
				if eof {
					break
				}
			}
			if got != plane_bytes {
				return {}, .Truncated_Input
			}
			ccitt_consume_eofb(&ccitt_dec)
			for mg in 0 ..< hgh {
				for ng in 0 ..< hgw {
					bit := u32((plane_buf[mg * grb + (ng >> 3)] >> u32(7 - (ng & 7))) & 1)
					gray_vals[mg * hgw + ng] |= bit << u32(j)
				}
			}
		}
	} else {
		cx_len := 1 << (16 if htemplate == 0 else (13 if htemplate == 1 else 10))
		cx, cerr := make([]MQ_Context, cx_len, allocator)
		if cerr != nil {
			return {}, .Allocation_Failed
		}
		defer delete(cx, allocator)
		mq: MQ_Decoder
		mq_init(&mq, payload)
		at := [8]i8{3, -1, -3, -1, 2, -2, -2, -2}
		if htemplate > 0 {
			at = {2 if htemplate >= 2 else 3, -1, 0, 0, 0, 0, 0, 0}
		}
		for j := hbpp - 1; j >= 0; j -= 1 {
			plane := _jbig2_decode_generic_mq(&mq, JBIG2_Generic_Params{
				width     = hgw,
				height    = hgh,
				template  = htemplate,
				at        = at,
				skip_mask = &skip_bmp if has_skip else nil,
			}, cx, allocator) or_return
			for mg in 0 ..< hgh {
				for ng in 0 ..< hgw {
					bit := u32(_jbig2_bmp_get(&plane, ng, mg))
					gray_vals[mg * hgw + ng] |= bit << u32(j)
				}
			}
			_jbig2_bmp_destroy(&plane)
		}
	}

	// Gray code -> binary index & blit patterns onto grid (ITU-T T.88 §6.6.5.2)
	for mg in 0 ..< hgh {
		for ng in 0 ..< hgw {
			g := gray_vals[mg * hgw + ng]
			// Convert Gray code bit-by-bit (MSB to LSB)
			bin: u32 = 0
			mask := u32(1) << u32(hbpp - 1)
			prev_b: u32 = 0
			for mask > 0 {
				cur_b := (1 if (g & mask) != 0 else 0) ~ prev_b
				if cur_b != 0 {
					bin |= mask
				}
				prev_b = cur_b
				mask >>= 1
			}
			pat_idx := min(int(bin), len(pats) - 1)
			xx := int((i64(hgx) + i64(mg) * i64(hry) + i64(ng) * i64(hrx)) >> 8)
			yy := int((i64(hgy) + i64(mg) * i64(hrx) - i64(ng) * i64(hry)) >> 8)
			_jbig2_bmp_blit(&out_bmp, &pats[pat_idx], xx, yy, hcombop)
		}
	}
	return out_bmp, .None
}

// ============================================================================
// Segment Execution Dispatcher & Main Entry Points
// ============================================================================

@(private="file")
_jbig2_exec_segment :: proc(st: ^JBIG2_State, hdr: JBIG2_Segment_Header, seg_data: []u8) -> Error {
	alloc := st.allocator
	switch hdr.type {
	case 0: // SymbolDictionary
		sr := _jbig2_decode_symbol_dict(st, hdr, seg_data, alloc) or_return
		_jbig2_store_segment(st, sr)
	case 4, 6, 7: // TextRegion (Intermediate / Immediate / ImmediateLossless)
		syms := make([dynamic]^JBIG2_Bitmap, 0, 64, alloc)
		defer delete(syms)
		ctables := make([dynamic]^JBIG2_Huff_Table, 0, 8, alloc)
		defer delete(ctables)
		for rid in hdr.referred_to {
			sr, ok := &st.segments[rid]
			if !ok {
				return .JBIG2_Cycle_Or_Bad_Ref
			}
			if sr.type == 0 {
				if len(syms) + len(sr.symbols) > MAX_JBIG2_SYMBOLS {
					return .Output_Budget_Exceeded
				}
				for &s in sr.symbols {
					append(&syms, &s)
				}
			} else if sr.type == 53 && sr.has_table {
				append(&ctables, &sr.table)
			}
		}
		bmp := _jbig2_decode_text_region(st, hdr, seg_data, syms[:], ctables[:], alloc) or_return
		if hdr.type == 4 {
			_jbig2_store_segment(st, JBIG2_Segment_Result{
				seg_num    = hdr.seg_num,
				type       = hdr.type,
				bitmap     = bmp,
				has_bitmap = true,
			})
		} else {
			defer _jbig2_bmp_destroy(&bmp)
			rx := int(_read_i32be(seg_data[8:12]))
			ry := int(_read_i32be(seg_data[12:16]))
			comb := JBIG2_Combine_Op(seg_data[16] & 7)
			_jbig2_ensure_page_height(&st.page, ry + bmp.height, alloc) or_return
			_jbig2_bmp_blit(&st.page.bitmap, &bmp, rx, ry, comb)
		}
	case 16: // PatternDictionary
		sr := _jbig2_decode_pattern_dict(st, hdr, seg_data, alloc) or_return
		_jbig2_store_segment(st, sr)
	case 20, 22, 23: // HalftoneRegion
		pats: []JBIG2_Bitmap
		for rid in hdr.referred_to {
			sr, ok := &st.segments[rid]
			if !ok {
				return .JBIG2_Cycle_Or_Bad_Ref
			}
			if sr.type == 16 {
				pats = sr.patterns
				break
			}
		}
		bmp := _jbig2_decode_halftone_region(st, hdr, seg_data, pats, alloc) or_return
		if hdr.type == 20 {
			_jbig2_store_segment(st, JBIG2_Segment_Result{
				seg_num    = hdr.seg_num,
				type       = hdr.type,
				bitmap     = bmp,
				has_bitmap = true,
			})
		} else {
			defer _jbig2_bmp_destroy(&bmp)
			rx := int(_read_i32be(seg_data[8:12]))
			ry := int(_read_i32be(seg_data[12:16]))
			comb := JBIG2_Combine_Op(seg_data[16] & 7)
			_jbig2_ensure_page_height(&st.page, ry + bmp.height, alloc) or_return
			_jbig2_bmp_blit(&st.page.bitmap, &bmp, rx, ry, comb)
		}
	case 36, 38, 39: // GenericRegion
		if len(seg_data) < 18 {
			return .Truncated_Input
		}
		rw := int(_read_u32be(seg_data[0:4]))
		rh := int(_read_u32be(seg_data[4:8]))
		rx := int(_read_i32be(seg_data[8:12]))
		ry := int(_read_i32be(seg_data[12:16]))
		comb := JBIG2_Combine_Op(seg_data[16] & 7)
		gflags := seg_data[17]
		mmr := (gflags & 1) != 0
		templ := (gflags >> 1) & 3
		tpgdon := (gflags & (1 << 3)) != 0
		ext_templ := (gflags & (1 << 4)) != 0

		if rw < 0 || rh < 0 || rw > MAX_JBIG2_WIDTH {
			return .Output_Budget_Exceeded
		}
		rb := (rw + 7) / 8
		need, ok_m := checked_mul_int(rb, rh)
		if !ok_m || need > st.max_out_bytes {
			return .Output_Budget_Exceeded
		}

		pos := 18
		at: [8]i8
		if !mmr {
			at_len := (8 if !ext_templ else 12) if templ == 0 else 2
			if pos + at_len > len(seg_data) {
				return .Truncated_Input
			}
			for i in 0 ..< min(at_len, 8) {
				at[i] = i8(seg_data[pos + i])
			}
			pos += at_len
		}

		bmp: JBIG2_Bitmap
		if mmr {
			mmr_err: Error
			bmp, _, mmr_err = _jbig2_decode_generic_mmr(seg_data[pos:], rw, rh, alloc)
			if mmr_err != .None {
				return mmr_err
			}
		} else {
			cx_len := 1 << (16 if templ == 0 else (13 if templ == 1 else 10))
			cx, cerr := make([]MQ_Context, cx_len, alloc)
			if cerr != nil {
				return .Allocation_Failed
			}
			defer delete(cx, alloc)
			mq: MQ_Decoder
			mq_init(&mq, seg_data[pos:])
			bmp = _jbig2_decode_generic_mq(&mq, JBIG2_Generic_Params{
				width     = rw,
				height    = rh,
				template  = templ,
				tpgdon    = tpgdon,
				ext_templ = ext_templ,
				at        = at,
			}, cx, alloc) or_return
		}
		if hdr.type == 36 {
			_jbig2_store_segment(st, JBIG2_Segment_Result{
				seg_num    = hdr.seg_num,
				type       = hdr.type,
				bitmap     = bmp,
				has_bitmap = true,
			})
		} else {
			defer _jbig2_bmp_destroy(&bmp)
			_jbig2_ensure_page_height(&st.page, ry + bmp.height, alloc) or_return
			_jbig2_bmp_blit(&st.page.bitmap, &bmp, rx, ry, comb)
		}
	case 40, 42, 43: // GenericRefinementRegion
		if len(seg_data) < 18 {
			return .Truncated_Input
		}
		rw := int(_read_u32be(seg_data[0:4]))
		rh := int(_read_u32be(seg_data[4:8]))
		rx := int(_read_i32be(seg_data[8:12]))
		ry := int(_read_i32be(seg_data[12:16]))
		comb := JBIG2_Combine_Op(seg_data[16] & 7)
		rflags := seg_data[17]
		templ := rflags & 1
		tpgron := (rflags & 2) != 0

		if rw < 0 || rh < 0 || rw > MAX_JBIG2_WIDTH {
			return .Output_Budget_Exceeded
		}
		rb := (rw + 7) / 8
		need, ok_m := checked_mul_int(rb, rh)
		if !ok_m || need > st.max_out_bytes {
			return .Output_Budget_Exceeded
		}

		pos := 18
		rat: [4]i8
		if templ == 0 {
			if pos + 4 > len(seg_data) {
				return .Truncated_Input
			}
			for i in 0 ..< 4 {
				rat[i] = i8(seg_data[pos + i])
			}
			pos += 4
		}

		var_ref: ^JBIG2_Bitmap = nil
		if len(hdr.referred_to) > 0 {
			sr, ok := &st.segments[hdr.referred_to[0]]
			if !ok || !sr.has_bitmap {
				return .JBIG2_Cycle_Or_Bad_Ref
			}
			var_ref = &sr.bitmap
		} else {
			if !st.page.has_bitmap {
				return .JBIG2_Invalid_Segment
			}
			var_ref = &st.page.bitmap
		}

		cx_len := (1 << 13) if templ == 0 else (1 << 10)
		cx, cerr := make([]MQ_Context, cx_len, alloc)
		if cerr != nil {
			return .Allocation_Failed
		}
		defer delete(cx, alloc)
		mq: MQ_Decoder
		mq_init(&mq, seg_data[pos:])
		dx := -rx if var_ref == &st.page.bitmap else 0
		dy := -ry if var_ref == &st.page.bitmap else 0
		bmp := _jbig2_decode_refinement_mq(&mq, JBIG2_Refinement_Params{
			width    = rw,
			height   = rh,
			ref      = var_ref,
			dx       = dx,
			dy       = dy,
			template = templ,
			tpgron   = tpgron,
			at       = rat,
		}, cx, alloc) or_return

		if hdr.type == 40 {
			_jbig2_store_segment(st, JBIG2_Segment_Result{
				seg_num    = hdr.seg_num,
				type       = hdr.type,
				bitmap     = bmp,
				has_bitmap = true,
			})
		} else {
			defer _jbig2_bmp_destroy(&bmp)
			_jbig2_ensure_page_height(&st.page, ry + bmp.height, alloc) or_return
			_jbig2_bmp_blit(&st.page.bitmap, &bmp, rx, ry, comb)
		}
	case 48: // PageInformation
		if len(seg_data) < 19 {
			return .Truncated_Input
		}
		pw := int(_read_u32be(seg_data[0:4]))
		ph_raw := _read_u32be(seg_data[4:8])
		pflags := seg_data[16]
		striping := _read_u16be(seg_data[17:19])
		if pw <= 0 || pw > MAX_JBIG2_WIDTH {
			return .Output_Budget_Exceeded
		}
		unknown_h := ph_raw == 0xFFFF_FFFF
		ph := 0 if unknown_h else int(ph_raw)
		if !unknown_h {
			rb := (pw + 7) / 8
			need, ok_m := checked_mul_int(rb, ph)
			if !ok_m || need > st.max_out_bytes {
				return .Output_Budget_Exceeded
			}
		}
		if st.page.has_bitmap {
			_jbig2_bmp_destroy(&st.page.bitmap)
		}
		st.page = JBIG2_Page{
			active           = true,
			width            = pw,
			height           = ph,
			unknown_height   = unknown_h,
			striped          = (striping & 0x8000) != 0,
			max_stripe_size  = int(striping & 0x7FFF),
			default_pixel    = (pflags & (1 << 2)) != 0,
			comb_op          = JBIG2_Combine_Op((pflags >> 3) & 3),
			max_output_bytes = st.max_out_bytes,
		}
		if !unknown_h {
			_jbig2_ensure_page_height(&st.page, ph, alloc) or_return
		}
	case 49: // EndOfPage
		st.page.ended = true
	case 50: // EndOfStripe
		if len(seg_data) >= 4 && st.page.active && st.page.unknown_height {
			end_y := int(_read_u32be(seg_data[0:4])) + 1
			if end_y > st.page.height {
				_jbig2_ensure_page_height(&st.page, end_y, alloc) or_return
			}
		}
	case 51: // EndOfFile
		return .None
	case 52: // Profile (ignore)
		return .None
	case 53: // CodeTables
		tbl := _jbig2_parse_custom_table(seg_data, alloc) or_return
		_jbig2_store_segment(st, JBIG2_Segment_Result{
			seg_num   = hdr.seg_num,
			type      = hdr.type,
			table     = tbl,
			has_table = true,
		})
	case 62: // Extension (ignore cleanly)
		return .None
	case:
		return .JBIG2_Invalid_Segment
	}
	return .None
}

@(private="file")
_jbig2_run_stream :: proc(st: ^JBIG2_State, stream_data: []u8, is_globals: bool) -> Error {
	if len(stream_data) == 0 {
		return .None if is_globals else .Truncated_Input
	}
	pos := 0
	random_access := false
	// Optional 8-byte JBIG2 file signature (97 4A 42 32 0D 0A 1A 0A)
	if len(stream_data) >= 9 &&
	   stream_data[0] == 0x97 && stream_data[1] == 0x4A && stream_data[2] == 0x42 && stream_data[3] == 0x32 &&
	   stream_data[4] == 0x0D && stream_data[5] == 0x0A && stream_data[6] == 0x1A && stream_data[7] == 0x0A {
		flags := stream_data[8]
		random_access = (flags & 1) == 0
		has_pages := (flags & 2) == 0
		pos = 9
		if has_pages {
			if pos + 4 > len(stream_data) {
				return .Truncated_Input
			}
			pos += 4
		}
	}

	if random_access {
		headers := make([dynamic]JBIG2_Segment_Header, 0, 16, st.allocator)
		defer {
			for h in headers {
				delete(h.referred_to, st.allocator)
			}
			delete(headers)
		}
		for pos < len(stream_data) {
			if len(headers) >= MAX_JBIG2_SEGMENTS {
				return .Output_Budget_Exceeded
			}
			hdr := _jbig2_parse_seg_header(stream_data, &pos, st.allocator) or_return
			append(&headers, hdr)
			if hdr.type == 51 {
				break
			}
		}
		for hdr in headers {
			if hdr.unknown_len {
				return .JBIG2_Invalid_Segment
			}
			dlen := int(hdr.data_len)
			if pos + dlen > len(stream_data) {
				return .Truncated_Input
			}
			seg_data := stream_data[pos:pos + dlen]
			pos += dlen
			_jbig2_exec_segment(st, hdr, seg_data) or_return
			if hdr.type == 51 || (!is_globals && st.page.ended) {
				break
			}
		}
		return .None
	}

	// Sequential segment stream
	seg_count := 0
	for pos < len(stream_data) {
		seg_count += 1
		if seg_count > MAX_JBIG2_SEGMENTS {
			return .Output_Budget_Exceeded
		}
		hdr := _jbig2_parse_seg_header(stream_data, &pos, st.allocator) or_return
		defer delete(hdr.referred_to, st.allocator)

		if hdr.type == 51 {
			break
		}
		seg_data: []u8
		if hdr.unknown_len {
			if hdr.type != 38 && hdr.type != 39 {
				return .JBIG2_Invalid_Segment
			}
			mmr := len(stream_data) - pos >= 18 && (stream_data[pos + 17] & 1) != 0
			plen, actual_rows, consumed, uerr := _jbig2_resolve_unknown_generic_len(stream_data[pos:], mmr)
			if uerr != .None {
				return uerr
			}
			// Patch resolved height into temporary header copy so GenericRegion knows exact rows.
			patched := make([]u8, plen, st.allocator)
			defer delete(patched, st.allocator)
			copy(patched, stream_data[pos:pos + plen])
			patched[4] = u8(actual_rows >> 24)
			patched[5] = u8(actual_rows >> 16)
			patched[6] = u8(actual_rows >> 8)
			patched[7] = u8(actual_rows)
			pos += consumed
			_jbig2_exec_segment(st, hdr, patched) or_return
		} else {
			dlen := int(hdr.data_len)
			if dlen < 0 || pos + dlen > len(stream_data) {
				return .Truncated_Input
			}
			seg_data = stream_data[pos:pos + dlen]
			pos += dlen
			_jbig2_exec_segment(st, hdr, seg_data) or_return
		}
		if !is_globals && st.page.ended {
			break
		}
	}
	return .None
}

// Decodes a JBIG2 stream (plus optional JBIG2Globals) into a 1-bit/pixel bitmap with metadata.
decode_jbig2_bitmap :: proc(
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_JBIG2_PARAMS,
	allocator := context.allocator,
) -> (bmp: JBIG2_Bitmap, err: Error) {
	if max_output_bytes < 0 {
		return {}, .Invalid_Options
	}
	_init_jbig2_huff_tables()

	st := JBIG2_State{
		segments      = make(map[u32]JBIG2_Segment_Result, 16, allocator),
		allocator     = allocator,
		max_out_bytes = max_output_bytes,
	}
	defer _jbig2_state_destroy(&st)

	if len(params.globals) > 0 {
		_jbig2_run_stream(&st, params.globals, true) or_return
	}
	_jbig2_run_stream(&st, src, false) or_return

	if !st.page.active || !st.page.has_bitmap {
		return {}, .JBIG2_Invalid_Header
	}
	out_bmp := st.page.bitmap
	st.page.bitmap = {}
	st.page.has_bitmap = false

	if params.invert_polarity {
		for &b in out_bmp.data {
			b = ~b
		}
		rem := out_bmp.width & 7
		if rem != 0 && out_bmp.height > 0 {
			mask := u8(0xFF) << u32(8 - rem)
			for y in 0 ..< out_bmp.height {
				out_bmp.data[y * out_bmp.row_bytes + out_bmp.row_bytes - 1] &= mask
			}
		}
	}
	return out_bmp, .None
}

decode_jbig2 :: proc(
	src: []u8,
	max_output_bytes: int,
	params := DEFAULT_JBIG2_PARAMS,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	bmp := decode_jbig2_bitmap(src, max_output_bytes, params, allocator) or_return
	return bmp.data, .None
}
