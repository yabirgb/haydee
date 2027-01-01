package haydee_engine

import "core:math"
import gfx "../gfx"
import raster "../raster"

@(private)
Dot_Hit :: struct {
	index: u32,
	coverage: f32,
}

@(private)
Dot_Job :: struct {
	src: []u8,
	hits: []Dot_Hit,
	ctm: gfx.Matrix_2D,
	radius: f64,
	unit: f32,
	width, height: int,
	x0, y0, x1, y1: int,
	end, count, used: int,
	last: gfx.Vec2,
}

@(private)
dot_space :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\n' || c == '\r' || c == '\t'
}

// Recognize a strict subset of the inline number grammar. Integral
// coordinates with trailing decimal zeros convert identically to f64.
@(private)
dot_integer :: #force_inline proc "contextless" (s: []u8, cursor: ^int) -> (int, bool) {
	i := cursor^
	for i < len(s) && dot_space(s[i]) { i += 1 }
	first := i
	v := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		if i-first == 9 { return 0, false }
		v = 10*v + int(s[i]-'0')
		i += 1
	}
	if i == first { return 0, false }
	if i < len(s) && s[i] == '.' {
		i += 1
		for i < len(s) && s[i] == '0' { i += 1 }
		if i-first > 16 { return 0, false }
	}
	if i >= len(s) || !dot_space(s[i]) { return 0, false }
	cursor^ = i+1
	return v, true
}

@(private)
dot_op :: #force_inline proc "contextless" (s: []u8, cursor: ^int, op: u8) -> bool {
	i := cursor^
	for i < len(s) && dot_space(s[i]) { i += 1 }
	if i+1 >= len(s) || s[i] != op || !dot_space(s[i+1]) { return false }
	cursor^ = i+1
	return true
}

@(private)
dot_record :: proc "contextless" (s: []u8, cursor: ^int) -> (gfx.Vec2, bool) {
	x, ok := dot_integer(s, cursor)
	if !ok { return {}, false }
	y, yok := dot_integer(s, cursor)
	if !yok || !dot_op(s, cursor, 'm') { return {}, false }
	x2, xok := dot_integer(s, cursor)
	if !xok || x != x2 { return {}, false }
	y2, ok2 := dot_integer(s, cursor)
	if !ok2 || y != y2 || !dot_op(s, cursor, 'l') || !dot_op(s, cursor, 'S') { return {}, false }
	return {f64(x), f64(y)}, true
}

@(private)
prepare_dots :: proc(ctx: rawptr, index: int) {
	j := &([^]Dot_Job)(ctx)[index]
	i := 0
	r := j.radius
	for j.used+4 <= len(j.hits) {
		pt, ok := dot_record(j.src, &i)
		if !ok { break }
		p := gfx.matrix_transform_point(j.ctm, pt)
		if !gfx.is_finite_f64(p.x) || !gfx.is_finite_f64(p.y) ||
		   abs(p.x) > 1e9 || abs(p.y) > 1e9 { break }
		j.end, j.last = i, pt
		j.count += 1
		x0 := max(int(math.floor(p.x-r)), 0)
		y0 := max(int(math.floor(p.y-r)), 0)
		x1 := min(int(math.ceil(p.x+r)), j.width)
		y1 := min(int(math.ceil(p.y+r)), j.height)
		if x0 >= x1 || y0 >= y1 { continue }
		j.x0, j.y0 = min(j.x0, x0), min(j.y0, y0)
		j.x1, j.y1 = max(j.x1, x1), max(j.y1, y1)
		for y in y0..<y1 {
			for x in x0..<x1 {
				c := j.unit
				if p.x-r < f64(x) || p.x+r > f64(x+1) || p.y-r < f64(y) || p.y+r > f64(y+1) {
					fx := min(p.x+r, f64(x+1)) - max(p.x-r, f64(x))
					fy := min(p.y+r, f64(y+1)) - max(p.y-r, f64(y))
					c = f32(fx*fy*(math.PI*0.25))
				}
				j.hits[j.used] = {u32(y*j.width+x), c}
				j.used += 1
			}
		}
	}
}

// Called immediately after a successful direct stroke. A speculative split
// inside arbitrary PDF syntax is harmless: a job only commits if every byte
// before its start has already been accepted by the strict grammar.
@(private)
consume_dot_run :: proc(eng: ^Engine_Context, s: []u8, tokens: ^int, storage: ^[]Dot_Hit) -> int {
	if len(s) < 8192 || !eng.direct_dot_active || eng.direct_dot_dev_r <= 0 ||
	   eng.direct_dot_dev_r > 0.5 || eng.direct_dot_color.a != 1 ||
	   eng.ledger_has_draws || tokens^ > MAX_CONTENT_TOKENS-len(s) { return 0 }
	gs := gfx.gstate_current(&eng.gstate_stack)
	if gs.alpha_stroke != 1 || gs.stroke_color.count > 4 || eng.direct_dot_s_rgba != eng.direct_dot_color { return 0 }
	probe := 0
	for _ in 0..<4 {
		if _, ok := dot_record(s, &probe); !ok { return 0 }
	}
	if storage^ == nil { storage^ = make([]Dot_Hit, STREAM_CHUNK_BYTES/3, eng.allocator) }
	jobs: [6]Dot_Job
	n, start := 0, 0
	w, h := eng.direct_dot_fb.width, eng.direct_dot_fb.height
	for start < len(s) {
		end := min(start + 96*1024, len(s))
		if n == len(jobs)-1 { end = len(s) }
		for end < len(s) && (s[end-1] != 'S' || !dot_space(s[end])) { end += 1 }
		jobs[n] = {
			src = s[start:min(end+1,len(s))], hits = storage^[start/3:end/3],
			ctm = gs.ctm, radius = eng.direct_dot_dev_r, unit = eng.direct_dot_unit_cov,
			width = w, height = h, x0 = w, y0 = h,
		}
		n += 1
		start = end
	}
	raster.prepare_parallel(prepare_dots, &jobs[0], n)
	accepted := 0
	for &j in jobs[:n] {
		if j.count == 0 { break }
		for hit in j.hits[:j.used] {
			direct_dot_stamp_pixel(eng, eng.direct_dot_buf, int(hit.index), hit.coverage)
		}
		eng.direct_dot_min_x = min(eng.direct_dot_min_x, j.x0)
		eng.direct_dot_min_y = min(eng.direct_dot_min_y, j.y0)
		eng.direct_dot_max_x = max(eng.direct_dot_max_x, j.x1)
		eng.direct_dot_max_y = max(eng.direct_dot_max_y, j.y1)
		eng.cur_pt, eng.subpath_start = j.last, j.last
		tokens^ += 7*j.count
		accepted += j.end
		if j.end+1 != len(j.src) { break }
	}
	return accepted
}
