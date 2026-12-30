package haydee_font

import "core:math"
import "core:mem"
import common "../common"

// Pure-Odin font engine foundation types and overflow-checked binary readers (ADR-008).

Font_Error :: enum u8 {
	None = 0,
	Invalid_Argument,
	Out_Of_Budget,
	Truncated_Data,
	Corrupt_Header,
	Missing_Required_Table,
	Offset_Overflow,
	Unsupported_Format,
	Stack_Overflow,
	Stack_Underflow,
	Cycle_Detected,
	Step_Limit_Exceeded,
	Division_By_Zero,
	Invalid_Glyph_Id,
	Invalid_Index,
}

Segment_Kind :: enum u8 {
	Move_To = 0,
	Line_To,
	Quad_To,
	Cubic_To,
	Close,
}

Outline_Segment :: struct {
	kind: Segment_Kind,
	p0:   common.Vec2,
	p1:   common.Vec2,
	p2:   common.Vec2,
}

Outline :: struct {
	segments:      [dynamic]Outline_Segment,
	bbox:          common.Rect,
	advance_width: f64,
	lsb:           f64,
	has_bounds:    bool,
}

Font_Metrics :: struct {
	units_per_em:   u16,
	ascent:         i16,
	descent:        i16,
	line_gap:       i16,
	bbox:           common.Rect,
	num_glyphs:     u16,
	is_fixed_pitch: bool,
	italic_angle:   f64,
}

outline_init :: proc(o: ^Outline, allocator := context.allocator) {
	o^ = Outline{
		segments = make([dynamic]Outline_Segment, allocator),
		bbox     = common.RECT_EMPTY,
	}
}

outline_destroy :: proc(o: ^Outline) {
	if o == nil {
		return
	}
	delete(o.segments)
	o^ = {}
}

outline_clear :: proc(o: ^Outline) {
	if o == nil {
		return
	}
	clear(&o.segments)
	o.bbox = common.RECT_EMPTY
	o.advance_width = 0
	o.lsb = 0
	o.has_bounds = false
}

outline_move_to :: proc(o: ^Outline, p: common.Vec2) -> Font_Error {
	if _, err := append(&o.segments, Outline_Segment{kind = .Move_To, p0 = p}); err != nil {
		return .Out_Of_Budget
	}
	_expand_bbox(o, p)
	return .None
}

outline_line_to :: proc(o: ^Outline, p: common.Vec2) -> Font_Error {
	if _, err := append(&o.segments, Outline_Segment{kind = .Line_To, p0 = p}); err != nil {
		return .Out_Of_Budget
	}
	_expand_bbox(o, p)
	return .None
}

outline_quad_to :: proc(o: ^Outline, ctrl, p: common.Vec2) -> Font_Error {
	if _, err := append(&o.segments, Outline_Segment{kind = .Quad_To, p0 = ctrl, p1 = p}); err != nil {
		return .Out_Of_Budget
	}
	_expand_bbox(o, ctrl)
	_expand_bbox(o, p)
	return .None
}

outline_cubic_to :: proc(o: ^Outline, c1, c2, p: common.Vec2) -> Font_Error {
	if _, err := append(&o.segments, Outline_Segment{kind = .Cubic_To, p0 = c1, p1 = c2, p2 = p}); err != nil {
		return .Out_Of_Budget
	}
	_expand_bbox(o, c1)
	_expand_bbox(o, c2)
	_expand_bbox(o, p)
	return .None
}

outline_close :: proc(o: ^Outline) -> Font_Error {
	if _, err := append(&o.segments, Outline_Segment{kind = .Close}); err != nil {
		return .Out_Of_Budget
	}
	return .None
}

// Transforms all segments in-place by `m` and recomputes the bounding box.
outline_transform :: proc(o: ^Outline, m: common.Matrix) {
	if o == nil || !common.mat_is_finite(m) {
		return
	}
	o.bbox = common.RECT_EMPTY
	o.has_bounds = false
	for &seg in o.segments {
		switch seg.kind {
		case .Move_To, .Line_To:
			seg.p0 = common.mat_transform_point(m, seg.p0)
			_expand_bbox(o, seg.p0)
		case .Quad_To:
			seg.p0 = common.mat_transform_point(m, seg.p0)
			seg.p1 = common.mat_transform_point(m, seg.p1)
			_expand_bbox(o, seg.p0)
			_expand_bbox(o, seg.p1)
		case .Cubic_To:
			seg.p0 = common.mat_transform_point(m, seg.p0)
			seg.p1 = common.mat_transform_point(m, seg.p1)
			seg.p2 = common.mat_transform_point(m, seg.p2)
			_expand_bbox(o, seg.p0)
			_expand_bbox(o, seg.p1)
			_expand_bbox(o, seg.p2)
		case .Close:
		}
	}
}

@(private="file")
_expand_bbox :: proc "contextless" (o: ^Outline, p: common.Vec2) {
	if math.is_nan(p.x) || math.is_nan(p.y) || math.is_inf(p.x) || math.is_inf(p.y) {
		return
	}
	if !o.has_bounds {
		o.bbox = common.Rect{p.x, p.y, p.x, p.y}
		o.has_bounds = true
		return
	}
	o.bbox.x0 = min(o.bbox.x0, p.x)
	o.bbox.y0 = min(o.bbox.y0, p.y)
	o.bbox.x1 = max(o.bbox.x1, p.x)
	o.bbox.y1 = max(o.bbox.y1, p.y)
}

// -----------------------------------------------------------------------------
// Overflow-Safe Big-Endian Binary Helpers (u64 indexed)
// -----------------------------------------------------------------------------

@(require_results)
subslice_u64 :: proc "contextless" (data: []byte, offset, length: u64) -> (sub: []byte, err: Font_Error) {
	end, ok := common.checked_add(offset, length)
	if !ok || end > u64(len(data)) {
		return nil, .Offset_Overflow
	}
	return data[uint(offset):uint(end)], .None
}

@(require_results)
read_u8 :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: u8, err: Font_Error) {
	if off >= u64(len(data)) {
		return 0, .Truncated_Data
	}
	return data[uint(off)], .None
}

@(require_results)
read_i8 :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: i8, err: Font_Error) {
	b := read_u8(data, off) or_return
	return i8(b), .None
}

@(require_results)
read_u16be :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: u16, err: Font_Error) {
	end, ok := common.checked_add(off, u64(2))
	if !ok || end > u64(len(data)) {
		return 0, .Truncated_Data
	}
	u := uint(off)
	return (u16(data[u]) << 8) | u16(data[u + 1]), .None
}

@(require_results)
read_i16be :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: i16, err: Font_Error) {
	v := read_u16be(data, off) or_return
	return i16(v), .None
}

@(require_results)
read_u24be :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: u32, err: Font_Error) {
	end, ok := common.checked_add(off, u64(3))
	if !ok || end > u64(len(data)) {
		return 0, .Truncated_Data
	}
	u := uint(off)
	return (u32(data[u]) << 16) | (u32(data[u + 1]) << 8) | u32(data[u + 2]), .None
}

@(require_results)
read_u32be :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: u32, err: Font_Error) {
	end, ok := common.checked_add(off, u64(4))
	if !ok || end > u64(len(data)) {
		return 0, .Truncated_Data
	}
	u := uint(off)
	return (u32(data[u]) << 24) | (u32(data[u + 1]) << 16) | (u32(data[u + 2]) << 8) | u32(data[u + 3]), .None
}

@(require_results)
read_i32be :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: i32, err: Font_Error) {
	v := read_u32be(data, off) or_return
	return i32(v), .None
}

@(require_results)
read_f2dot14 :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: f64, err: Font_Error) {
	raw := read_i16be(data, off) or_return
	return f64(raw) / 16384.0, .None
}

@(require_results)
read_fixed16_16 :: #force_inline proc "contextless" (data: []byte, off: u64) -> (val: f64, err: Font_Error) {
	raw := read_i32be(data, off) or_return
	return f64(raw) / 65536.0, .None
}

@(require_results)
read_offset_n :: #force_inline proc "contextless" (data: []byte, off: u64, off_size: u8) -> (val: u64, err: Font_Error) {
	if off_size < 1 || off_size > 4 {
		return 0, .Invalid_Index
	}
	end, ok := common.checked_add(off, u64(off_size))
	if !ok || end > u64(len(data)) {
		return 0, .Truncated_Data
	}
	u := uint(off)
	acc := u64(0)
	for i in 0..<uint(off_size) {
		acc = (acc << 8) | u64(data[u + i])
	}
	return acc, .None
}

@(require_results)
make_tag :: #force_inline proc "contextless" (a, b, c, d: u8) -> u32 {
	return (u32(a) << 24) | (u32(b) << 16) | (u32(c) << 8) | u32(d)
}

// Applies lightweight subpixel stem darkening to a 1-pt outline at small ppem (< 24 px),
// improving contrast of dense CFF/OpenType-CFF glyphs without altering large sizes.
outline_stem_darken :: proc(o: ^Outline, ppem: f64) {
	if o == nil || len(o.segments) < 3 || math.is_nan(ppem) || math.is_inf(ppem) || ppem <= 0.0 || ppem >= 24.0 {
		return
	}
	darken_px := 0.14 * clamp((24.0 - ppem) / 12.0, 0.0, 1.0)
	if darken_px <= 1e-6 {
		return
	}
	d := darken_px / max(ppem, 4.0)

	// Pass 1: find winding sign of the largest-area closed subpath (outer contour).
	best_abs_area := 0.0
	outer_sign := 1.0
	segs := o.segments[:]
	i := 0
	for i < len(segs) {
		if segs[i].kind != .Move_To {
			i += 1
			continue
		}
		start_idx := i
		start_pt := segs[i].p0
		cur := start_pt
		area2 := 0.0
		i += 1
		for i < len(segs) && segs[i].kind != .Move_To {
			nxt := cur
			switch segs[i].kind {
			case .Move_To:
			case .Line_To:
				nxt = segs[i].p0
			case .Quad_To:
				nxt = segs[i].p1
			case .Cubic_To:
				nxt = segs[i].p2
			case .Close:
				nxt = start_pt
			}
			area2 += cur.x * nxt.y - nxt.x * cur.y
			cur = nxt
			if segs[i].kind == .Close {
				i += 1
				break
			}
			i += 1
		}
		_ = start_idx
		if abs(area2) > best_abs_area {
			best_abs_area = abs(area2)
			outer_sign = 1.0 if area2 >= 0.0 else -1.0
		}
	}
	if best_abs_area <= 1e-12 {
		return
	}

	// Pass 2: offset each subpath along outward normal (CCW outward is +dy, -dx; CW is -dy, +dx).
	o.bbox = common.RECT_EMPTY
	o.has_bounds = false
	i = 0
	for i < len(segs) {
		if segs[i].kind != .Move_To {
			i += 1
			continue
		}
		sub_start := i
		sub_end := i + 1
		for sub_end < len(segs) && segs[sub_end].kind != .Move_To {
			is_close := segs[sub_end].kind == .Close
			sub_end += 1
			if is_close {
				break
			}
		}
		_darken_subpath(segs[sub_start:sub_end], outer_sign, d, o)
		i = sub_end
	}
}

@(private="file")
_darken_subpath :: proc(sub: []Outline_Segment, outer_sign, d: f64, o: ^Outline) {
	if len(sub) < 2 || sub[0].kind != .Move_To {
		return
	}
	// Outward normal for segment a -> b: for CCW (outer_sign > 0), right-hand normal is (dy, -dx).
	out_normal :: #force_inline proc "contextless" (a, b: common.Vec2, sign: f64) -> (common.Vec2, bool) {
		dx := b.x - a.x
		dy := b.y - a.y
		l := math.hypot(dx, dy)
		if l <= 1e-9 {
			return {}, false
		}
		return common.Vec2{sign * dy / l, -sign * dx / l}, true
	}

	first_pt := sub[0].p0
	// Find incoming normal to first_pt (from last non-zero segment back to first_pt)
	last_pt := first_pt
	for k := 1; k < len(sub); k += 1 {
		#partial switch sub[k].kind {
		case .Line_To:  last_pt = sub[k].p0
		case .Quad_To:  last_pt = sub[k].p1
		case .Cubic_To: last_pt = sub[k].p2
		}
	}
	prev_n, has_prev_n := out_normal(last_pt, first_pt, outer_sign)
	if !has_prev_n {
		// Try last segment's direction if last_pt == first_pt
		cur := first_pt
		for k := 1; k < len(sub); k += 1 {
			nxt := cur
			#partial switch sub[k].kind {
			case .Line_To:  nxt = sub[k].p0
			case .Quad_To:  nxt = sub[k].p1
			case .Cubic_To: nxt = sub[k].p2
			case .Close:    nxt = first_pt
			}
			if n, ok := out_normal(cur, nxt, outer_sign); ok {
				prev_n = n
				has_prev_n = true
			}
			cur = nxt
		}
	}
	if !has_prev_n {
		return
	}

	// Offset Move_To using average of incoming and first outgoing normal
	first_out := first_pt
	for k := 1; k < len(sub); k += 1 {
		#partial switch sub[k].kind {
		case .Line_To:  first_out = sub[k].p0
		case .Quad_To:  first_out = sub[k].p0
		case .Cubic_To: first_out = sub[k].p0
		case .Close:    first_out = first_pt
		}
		if math.hypot(first_out.x - first_pt.x, first_out.y - first_pt.y) > 1e-9 {
			break
		}
	}
	first_n, has_first_n := out_normal(first_pt, first_out, outer_sign)
	move_n := prev_n
	if has_first_n {
		ax := prev_n.x + first_n.x
		ay := prev_n.y + first_n.y
		al := math.hypot(ax, ay)
		if al > 0.2 {
			scale := min(2.0, 1.0 / (0.5 * al))
			move_n = common.Vec2{(ax / al) * scale, (ay / al) * scale}
		}
	}

	orig_cur := first_pt
	sub[0].p0.x += move_n.x * d
	sub[0].p0.y += move_n.y * d
	_expand_bbox(o, sub[0].p0)

	for k := 1; k < len(sub); k += 1 {
		switch sub[k].kind {
		case .Move_To, .Close:
		case .Line_To:
			p := sub[k].p0
			if n, ok := out_normal(orig_cur, p, outer_sign); ok {
				sub[k].p0.x += n.x * d
				sub[k].p0.y += n.y * d
			}
			_expand_bbox(o, sub[k].p0)
			orig_cur = p
		case .Quad_To:
			c0 := sub[k].p0
			p  := sub[k].p1
			n0, ok0 := out_normal(orig_cur, c0, outer_sign)
			n1, ok1 := out_normal(c0, p, outer_sign)
			if !ok0 { n0 = n1; ok0 = ok1 }
			if !ok1 { n1 = n0; ok1 = ok0 }
			if ok0 {
				sub[k].p0.x += n0.x * d
				sub[k].p0.y += n0.y * d
				sub[k].p1.x += n1.x * d
				sub[k].p1.y += n1.y * d
			}
			_expand_bbox(o, sub[k].p0)
			_expand_bbox(o, sub[k].p1)
			orig_cur = p
		case .Cubic_To:
			c0 := sub[k].p0
			c1 := sub[k].p1
			p  := sub[k].p2
			n0, ok0 := out_normal(orig_cur, c0, outer_sign)
			n1, ok1 := out_normal(c1, p, outer_sign)
			if !ok0 { n0, ok0 = out_normal(orig_cur, p, outer_sign) }
			if !ok1 { n1, ok1 = out_normal(orig_cur, p, outer_sign) }
			if ok0 {
				sub[k].p0.x += n0.x * d
				sub[k].p0.y += n0.y * d
			}
			if ok1 {
				sub[k].p1.x += n1.x * d
				sub[k].p1.y += n1.y * d
				sub[k].p2.x += n1.x * d
				sub[k].p2.y += n1.y * d
			}
			_expand_bbox(o, sub[k].p0)
			_expand_bbox(o, sub[k].p1)
			_expand_bbox(o, sub[k].p2)
			orig_cur = p
		}
	}
}

_ :: mem.Byte
