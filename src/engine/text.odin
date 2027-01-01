package haydee_engine

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import codec "../codec"
import common "../common"
import font "../font"
import gfx "../gfx"
import ir "../ir"
import pdf "../pdf"
import raster "../raster"
import sem "../semantic"

// Full ISO 32000-1 §9 text execution wired to `package haydee_font`:
// - Text state machine (BT, ET, Tf, Tm, Td, TD, T*, Tc, Tw, Tz, TL, Tr 0..7, Ts, Tj, TJ, ', ")
// - Horizontal and vertical (`WMode == 1`, `Identity-V`) text matrix & origin transforms
// - Text rendering modes 0..7 (fill, stroke in user space, fill+stroke, invisible, clip union at ET)
// - Type 3 `/CharProcs` execution with `/FontMatrix`, `/Resources`, and recursion/cycle guards
// - Optional zero-overhead `Semantic_Sink` capturing `Text_Span`, `Vector_Rule`, and `Image_Region`

MAX_TYPE3_DEPTH       :: 16
MAX_TYPE3_CALLS       :: 65_536
MAX_TEXT_CLIP_POINTS  :: 1_000_000

Glyph_Cache_Key :: struct {
	rf:          ^font.Resolved_Font,
	cid:         u32,
	byte_len:    u8,
	ppem_bucket: u8,
	b0, b1, b2, b3: u8,
}

Cached_Glyph_Path :: struct {
	path:         raster.Path,
	bbox_1pt:     gfx.Rect_F64,
	ink_area_1pt: f64,
	has_outline:  bool,
	has_ir_path:  bool,
	ir_path_id:   u32,
	ir_path_rect: common.Rect,
}

Font_Res_Cache_Key :: struct {
	epoch: u64,
	name:  string,
}

Font_Res_Cache_Val :: struct {
	rf:         ^font.Resolved_Font,
	failed:     bool,
	owned_name: string,
}

Type3_Active_Key :: struct {
	rf:   ^font.Resolved_Font,
	code: u8,
}

// Semantic_Sink captures page-space semantic primitives in a single render pass when requested.
Semantic_Sink :: struct {
	allocator:       mem.Allocator,
	spans:           [dynamic]sem.Text_Span,
	rules:           [dynamic]sem.Vector_Rule,
	images:          [dynamic]sem.Image_Region,
	outlined_glyphs: int,
	strings:         [dynamic]string,
	width_pt:        f64,
	height_pt:       f64,
	scale_x:         f64,
	scale_y:         f64,
}

semantic_sink_init :: proc(s: ^Semantic_Sink, allocator := context.allocator) {
	if s == nil {
		return
	}
	s^ = Semantic_Sink{
		allocator = allocator,
		spans     = make([dynamic]sem.Text_Span, 0, 64, allocator),
		rules     = make([dynamic]sem.Vector_Rule, 0, 32, allocator),
		images    = make([dynamic]sem.Image_Region, 0, 16, allocator),
		strings   = make([dynamic]string, 0, 64, allocator),
		scale_x   = 1.0,
		scale_y   = 1.0,
	}
}

semantic_sink_destroy :: proc(s: ^Semantic_Sink) {
	if s == nil {
		return
	}
	for str in s.strings {
		delete(str, s.allocator)
	}
	delete(s.strings)
	delete(s.spans)
	delete(s.rules)
	delete(s.images)
	s^ = {}
}

@(require_results)
semantic_sink_as_page_input :: proc "contextless" (
	s: ^Semantic_Sink,
	page_index: i64,
	page_obj_num: u32 = 0,
) -> sem.Page_Input {
	if s == nil {
		return {}
	}
	return sem.Page_Input{
		page_index      = page_index,
		page_obj_num    = page_obj_num,
		width           = s.width_pt,
		height          = s.height_pt,
		coords_top_down = true,
		spans           = s.spans[:],
		rules           = s.rules[:],
		images          = s.images[:],
		outlined_glyphs = s.outlined_glyphs,
	}
}

@(private)
semantic_sink_clone_str :: proc(s: ^Semantic_Sink, val: string) -> string {
	if s == nil || len(val) == 0 {
		return ""
	}
	c := strings.clone(val, s.allocator)
	append(&s.strings, c)
	return c
}

@(private)
semantic_sink_dev_to_page_pt :: #force_inline proc "contextless" (s: ^Semantic_Sink, p: gfx.Vec2) -> gfx.Vec2 {
	if s == nil {
		return p
	}
	return gfx.Vec2{p.x * s.scale_x, p.y * s.scale_y}
}

@(private)
semantic_sink_dev_rect_to_page :: #force_inline proc "contextless" (s: ^Semantic_Sink, r: gfx.Rect_F64) -> sem.Rect_F64 {
	p0 := semantic_sink_dev_to_page_pt(s, gfx.Vec2{r.x0, r.y0})
	p1 := semantic_sink_dev_to_page_pt(s, gfx.Vec2{r.x1, r.y1})
	return sem.rect_normalize(sem.Rect_F64{p0.x, p0.y, p1.x, p1.y})
}

@(private)
semantic_sink_record_rule_from_path :: proc(
	eng: ^Engine_Context,
	p: raster.Path,
	gs: ^gfx.Graphics_State,
	do_fill: bool,
	do_stroke: bool,
) {
	s := eng.sink
	if s == nil || eng.oc_hidden_depth > 0 || len(p.verbs) < 2 {
		return
	}
	if do_stroke && gs.alpha_stroke > 0.0 {
		pt_idx := 0
		has_cur := false
		cur := gfx.Vec2{}
		sub_start := gfx.Vec2{}
		thick := gs.line_width * gfx.matrix_rms_scale(gs.ctm) * min(s.scale_x, s.scale_y)
		if thick <= 0.0 {
			thick = 0.5
		}
		for v in p.verbs {
			switch v {
			case .Move_To:
				if pt_idx < len(p.points) {
					cur = semantic_sink_dev_to_page_pt(s, gfx.matrix_transform_point(gs.ctm, p.points[pt_idx]))
					sub_start = cur
					has_cur = true
					pt_idx += 1
				}
			case .Line_To:
				if pt_idx < len(p.points) {
					nxt := semantic_sink_dev_to_page_pt(s, gfx.matrix_transform_point(gs.ctm, p.points[pt_idx]))
					if has_cur {
						dx := abs(nxt.x - cur.x)
						dy := abs(nxt.y - cur.y)
						if (dy <= 0.5 && dx >= 6.0) || (dx <= 0.5 && dy >= 6.0) {
							append(&s.rules, sem.Vector_Rule{
								x0        = min(cur.x, nxt.x),
								y0        = min(cur.y, nxt.y),
								x1        = max(cur.x, nxt.x),
								y1        = max(cur.y, nxt.y),
								thickness = thick,
							})
						}
					}
					cur = nxt
					pt_idx += 1
				}
			case .Quad_To:
				pt_idx += 2
			case .Cubic_To:
				pt_idx += 3
			case .Close:
				if has_cur {
					dx := abs(sub_start.x - cur.x)
					dy := abs(sub_start.y - cur.y)
					if (dy <= 0.5 && dx >= 6.0) || (dx <= 0.5 && dy >= 6.0) {
						append(&s.rules, sem.Vector_Rule{
							x0        = min(cur.x, sub_start.x),
							y0        = min(cur.y, sub_start.y),
							x1        = max(cur.x, sub_start.x),
							y1        = max(cur.y, sub_start.y),
							thickness = thick,
						})
					}
					cur = sub_start
				}
			}
		}
	} else if do_fill && gs.alpha_fill > 0.0 {
		if r_dev, is_rect := _rect_from_path_ctm(p, gs.ctm); is_rect {
			pr := semantic_sink_dev_rect_to_page(s, r_dev)
			rw := pr.x1 - pr.x0
			rh := pr.y1 - pr.y0
			if rh > 0.0 && rh <= 4.0 && rw >= 6.0 {
				yc := 0.5 * (pr.y0 + pr.y1)
				append(&s.rules, sem.Vector_Rule{x0 = pr.x0, y0 = yc, x1 = pr.x1, y1 = yc, thickness = rh})
			} else if rw > 0.0 && rw <= 4.0 && rh >= 6.0 {
				xc := 0.5 * (pr.x0 + pr.x1)
				append(&s.rules, sem.Vector_Rule{x0 = xc, y0 = pr.y0, x1 = xc, y1 = pr.y1, thickness = rw})
			}
		}
	}
}

@(private="file")
_rect_from_path_ctm :: proc "contextless" (path: raster.Path, ctm: gfx.Matrix_2D) -> (gfx.Rect_F64, bool) {
	if len(path.verbs) != 5 || len(path.points) != 4 ||
	   path.verbs[0] != .Move_To || path.verbs[1] != .Line_To ||
	   path.verbs[2] != .Line_To || path.verbs[3] != .Line_To ||
	   path.verbs[4] != .Close {
		return {}, false
	}
	p0 := gfx.matrix_transform_point(ctm, path.points[0])
	p1 := gfx.matrix_transform_point(ctm, path.points[1])
	p2 := gfx.matrix_transform_point(ctm, path.points[2])
	p3 := gfx.matrix_transform_point(ctm, path.points[3])
	horiz_first := abs(p0.y - p1.y) <= 1e-12 && abs(p1.x - p2.x) <= 1e-12 &&
	               abs(p2.y - p3.y) <= 1e-12 && abs(p3.x - p0.x) <= 1e-12
	vert_first  := abs(p0.x - p1.x) <= 1e-12 && abs(p1.y - p2.y) <= 1e-12 &&
	               abs(p2.x - p3.x) <= 1e-12 && abs(p3.y - p0.y) <= 1e-12
	if !horiz_first && !vert_first {
		return {}, false
	}
	return gfx.rect_normalize(gfx.Rect_F64{p0.x, p0.y, p2.x, p2.y}), true
}

@(private)
semantic_sink_record_image :: proc(eng: ^Engine_Context, gs: ^gfx.Graphics_State) {
	s := eng.sink
	if s == nil || eng.oc_hidden_depth > 0 {
		return
	}
	dev_rect := gfx.matrix_transform_rect(gs.ctm, gfx.Rect_F64{0, 0, 1, 1})
	append(&s.images, sem.Image_Region{
		bbox = semantic_sink_dev_rect_to_page(s, dev_rect),
		mcid = eng.cur_mcid,
	})
}

// Text_Engine_State tracks ISO 32000-1 §9.3–9.4 text object matrices and text clipping accumulation.
Subpixel_Ascii_Glyph :: struct {
	valid:    bool,
	adv_x:    f64,
	ink_area: f64,
	y0:       f64,
	y1:       f64,
}

Text_Engine_State :: struct {
	in_text_obj:         bool,
	in_tk_group:         bool,
	tk_bt_prim_idx:      u32,
	tk_bt_ledger:        ^ir.Display_Ledger,
	tm:                  gfx.Matrix_2D,
	tlm:                 gfx.Matrix_2D,
	clip_pb:             raster.Path_Builder,
	has_clip_pb:         bool,
	scratch_outline:     font.Outline,
	has_scratch:         bool,
	colr_layers_scratch: [dynamic]font.COLR_Layer,
	subpx_cache_rf:      ^font.Resolved_Font,
	subpx_cache_entries: [256]Subpixel_Ascii_Glyph,
}

text_state_init :: proc(ts: ^Text_Engine_State, arena_alloc, std_alloc: mem.Allocator) {
	ts^ = Text_Engine_State{
		in_text_obj         = false,
		tm                  = gfx.MATRIX_IDENTITY,
		tlm                 = gfx.MATRIX_IDENTITY,
		colr_layers_scratch = make([dynamic]font.COLR_Layer, 0, 8, std_alloc),
	}
	raster.path_builder_init(&ts.clip_pb, arena_alloc)
	font.outline_init(&ts.scratch_outline, std_alloc)
	ts.has_scratch = true
}

text_state_reset :: proc "contextless" (ts: ^Text_Engine_State) {
	ts.in_text_obj = false
	ts.in_tk_group = false
	ts.tk_bt_prim_idx = 0
	ts.tk_bt_ledger = nil
	ts.tm = gfx.MATRIX_IDENTITY
	ts.tlm = gfx.MATRIX_IDENTITY
	ts.has_clip_pb = false
}

@(private)
push_isolated_text_state :: proc(eng: ^Engine_Context) -> Text_Engine_State {
	saved_ts := eng.text_state
	text_state_reset(&eng.text_state)
	raster.path_builder_init(&eng.text_state.clip_pb, eng.arena_alloc)
	eng.text_state.scratch_outline     = saved_ts.scratch_outline
	eng.text_state.has_scratch         = saved_ts.has_scratch
	eng.text_state.colr_layers_scratch = saved_ts.colr_layers_scratch
	return saved_ts
}

@(private)
pop_isolated_text_state :: proc(eng: ^Engine_Context, saved: Text_Engine_State) {
	s := saved
	s.scratch_outline     = eng.text_state.scratch_outline
	s.colr_layers_scratch = eng.text_state.colr_layers_scratch
	eng.text_state = s
}

text_state_destroy :: proc(ts: ^Text_Engine_State) {
	if ts == nil {
		return
	}
	if ts.has_scratch {
		font.outline_destroy(&ts.scratch_outline)
		ts.has_scratch = false
	}
	delete(ts.colr_layers_scratch)
	ts.colr_layers_scratch = nil
	ts.in_text_obj = false
	ts.has_clip_pb = false
}

@(private)
text_flush_clip :: proc(eng: ^Engine_Context) {
	ts := &eng.text_state
	if !ts.has_clip_pb || len(ts.clip_pb.verbs) == 0 {
		raster.path_builder_reset(&ts.clip_pb)
		ts.has_clip_pb = false
		return
	}

	src := raster.path_builder_as_path(&ts.clip_pb)
	verbs := make([]raster.Path_Verb, len(src.verbs), eng.arena_alloc)
	pts := make([]gfx.Vec2, len(src.points), eng.arena_alloc)
	copy(verbs, src.verbs)
	copy(pts, src.points)
	clip_path := raster.Path{verbs = verbs, points = pts}
	flatness := gfx.gstate_current(&eng.gstate_stack).flatness
	emit_ir_clip_cmd(eng, clip_path, .Non_Zero, flatness, gfx.MATRIX_IDENTITY)
	raster.path_builder_reset(&ts.clip_pb)
	ts.has_clip_pb = false
}

// text_exec_operator handles BT/ET/Tf/Tm/Td/TD/T*/Tc/Tw/Tz/TL/Tr/Ts/Tj/TJ/'/"
// updating graphics text state cleanly and executing glyph rendering when `eng != nil`.
text_exec_operator :: proc(
	ts: ^Text_Engine_State,
	gs: ^gfx.Graphics_State,
	op: string,
	operands: []Content_Token,
	eng: ^Engine_Context = nil,
) -> bool {
	op_num :: proc "contextless" (tok: Content_Token) -> (f64, bool) {
		#partial switch tok.kind {
		case .Int:  return f64(tok.int_val), true
		case .Real: return tok.real_val, gfx.is_finite_f64(tok.real_val)
		}
		return 0, false
	}

	// Fast 2-byte dispatch for the hottest text operators (avoids runtime::string_eq chain)
	if len(op) == 2 {
		op2 := u16(op[0]) | (u16(op[1]) << 8)
		switch op2 {
		case u16('B') | (u16('T') << 8):
			if eng != nil {
				if ts.in_tk_group {
					emit_ir_group_end(eng)
					ts.in_tk_group = false
				}
				if ts.has_clip_pb {
					text_flush_clip(eng)
				}
				ts.tk_bt_ledger = eng.ledger
				ts.tk_bt_prim_idx = eng.ledger.prim_count if eng.ledger != nil else 0
			}
			ts.in_text_obj = true
			ts.tm = gfx.MATRIX_IDENTITY
			ts.tlm = gfx.MATRIX_IDENTITY
			return true
		case u16('E') | (u16('T') << 8):
			if eng != nil {
				if ts.in_tk_group {
					emit_ir_group_end(eng)
					ts.in_tk_group = false
				}
				text_flush_clip(eng)
			}
			ts.in_text_obj = false
			return true
		case u16('T') | (u16('j') << 8):
			if eng != nil && len(operands) >= 1 && operands[len(operands) - 1].kind == .String {
				_text_show_bytes(eng, operands[len(operands) - 1].str_bytes)
			}
			return true
		case u16('T') | (u16('J') << 8):
			if eng != nil && len(operands) >= 1 && operands[len(operands) - 1].kind == .Array {
				_text_show_array(eng, operands[len(operands) - 1].arr)
			}
			return true
		case u16('T') | (u16('f') << 8):
			if len(operands) >= 2 {
				if sz, ok := op_num(operands[len(operands) - 1]); ok {
					gs.text.font_size = sz
				}
				if operands[len(operands) - 2].kind == .Name {
					if eng != nil {
						_text_select_font(eng, operands[len(operands) - 2].text)
					}
				}
			}
			return true
		case u16('T') | (u16('d') << 8):
			if len(operands) >= 2 {
				tx, ok0 := op_num(operands[len(operands) - 2])
				ty, ok1 := op_num(operands[len(operands) - 1])
				if ok0 && ok1 {
					m := gfx.Matrix_2D{1, 0, 0, 1, tx, ty}
					next := gfx.matrix_multiply(m, ts.tlm)
					if gfx.matrix_is_finite(next) {
						ts.tlm = next
						ts.tm = ts.tlm
					}
				}
			}
			return true
		case u16('T') | (u16('m') << 8):
			if len(operands) >= 6 {
				a, ok0 := op_num(operands[len(operands) - 6])
				b, ok1 := op_num(operands[len(operands) - 5])
				c, ok2 := op_num(operands[len(operands) - 4])
				d, ok3 := op_num(operands[len(operands) - 3])
				e, ok4 := op_num(operands[len(operands) - 2])
				f, ok5 := op_num(operands[len(operands) - 1])
				if ok0 && ok1 && ok2 && ok3 && ok4 && ok5 {
					m := gfx.Matrix_2D{a, b, c, d, e, f}
					ts.tlm = m
					ts.tm = m
				}
			}
			return true
		}
	}

	switch op {
	case "BT":
		if eng != nil {
			if ts.in_tk_group {
				emit_ir_group_end(eng)
				ts.in_tk_group = false
			}
			if ts.has_clip_pb {
				text_flush_clip(eng)
			}
			ts.tk_bt_ledger = eng.ledger
			ts.tk_bt_prim_idx = eng.ledger.prim_count if eng.ledger != nil else 0
		}
		ts.in_text_obj = true
		ts.tm = gfx.MATRIX_IDENTITY
		ts.tlm = gfx.MATRIX_IDENTITY
		return true

	case "ET":
		if eng != nil {
			if ts.in_tk_group {
				emit_ir_group_end(eng)
				ts.in_tk_group = false
			}
			text_flush_clip(eng)
		}
		ts.in_text_obj = false
		return true

	case "Tc":
		if len(operands) >= 1 {
			if v, ok := op_num(operands[len(operands) - 1]); ok {
				gs.text.char_spacing = v
			}
		}
		return true

	case "Tw":
		if len(operands) >= 1 {
			if v, ok := op_num(operands[len(operands) - 1]); ok {
				gs.text.word_spacing = v
			}
		}
		return true

	case "Tz":
		if len(operands) >= 1 {
			if v, ok := op_num(operands[len(operands) - 1]); ok {
				gs.text.horizontal_scaling = v
			}
		}
		return true

	case "TL":
		if len(operands) >= 1 {
			if v, ok := op_num(operands[len(operands) - 1]); ok {
				gs.text.leading = v
			}
		}
		return true

	case "Tf":
		if len(operands) >= 2 {
			if sz, ok := op_num(operands[len(operands) - 1]); ok {
				gs.text.font_size = sz
			}
			if eng != nil && operands[len(operands) - 2].kind == .Name {
				_text_select_font(eng, operands[len(operands) - 2].text)
			}
		}
		return true

	case "Tr":
		if len(operands) >= 1 && operands[len(operands) - 1].kind == .Int {
			m := operands[len(operands) - 1].int_val
			if m >= 0 && m <= 7 {
				gs.text.render_mode = gfx.Text_Render_Mode(m)
			}
		}
		return true

	case "Ts":
		if len(operands) >= 1 {
			if v, ok := op_num(operands[len(operands) - 1]); ok {
				gs.text.rise = v
			}
		}
		return true

	case "Tm":
		if len(operands) >= 6 {
			base := len(operands) - 6
			a, ok0 := op_num(operands[base + 0])
			b, ok1 := op_num(operands[base + 1])
			c, ok2 := op_num(operands[base + 2])
			d, ok3 := op_num(operands[base + 3])
			e, ok4 := op_num(operands[base + 4])
			f, ok5 := op_num(operands[base + 5])
			if ok0 && ok1 && ok2 && ok3 && ok4 && ok5 {
				m := gfx.Matrix_2D{a, b, c, d, e, f}
				if gfx.matrix_is_finite(m) {
					ts.tm = m
					ts.tlm = m
				}
			}
		}
		return true

	case "Td", "TD":
		if len(operands) >= 2 {
			tx, ok0 := op_num(operands[len(operands) - 2])
			ty, ok1 := op_num(operands[len(operands) - 1])
			if ok0 && ok1 {
				if op == "TD" {
					gs.text.leading = -ty
				}
				m := gfx.Matrix_2D{1, 0, 0, 1, tx, ty}
				next := gfx.matrix_multiply(m, ts.tlm)
				if gfx.matrix_is_finite(next) {
					ts.tlm = next
					ts.tm = ts.tlm
				}
			}
		}
		return true

	case "T*":
		m := gfx.Matrix_2D{1, 0, 0, 1, 0, -gs.text.leading}
		next := gfx.matrix_multiply(m, ts.tlm)
		if gfx.matrix_is_finite(next) {
			ts.tlm = next
			ts.tm = ts.tlm
		}
		return true

	case "'":
		m := gfx.Matrix_2D{1, 0, 0, 1, 0, -gs.text.leading}
		next := gfx.matrix_multiply(m, ts.tlm)
		if gfx.matrix_is_finite(next) {
			ts.tlm = next
			ts.tm = ts.tlm
		}
		if eng != nil && len(operands) >= 1 && operands[len(operands) - 1].kind == .String {
			_text_show_bytes(eng, operands[len(operands) - 1].str_bytes)
		}
		return true

	case "\"":
		if len(operands) >= 3 {
			if aw, ok0 := op_num(operands[len(operands) - 3]); ok0 {
				gs.text.word_spacing = aw
			}
			if ac, ok1 := op_num(operands[len(operands) - 2]); ok1 {
				gs.text.char_spacing = ac
			}
		}
		m := gfx.Matrix_2D{1, 0, 0, 1, 0, -gs.text.leading}
		next := gfx.matrix_multiply(m, ts.tlm)
		if gfx.matrix_is_finite(next) {
			ts.tlm = next
			ts.tm = ts.tlm
		}
		if eng != nil && len(operands) >= 1 && operands[len(operands) - 1].kind == .String {
			_text_show_bytes(eng, operands[len(operands) - 1].str_bytes)
		}
		return true

	case "Tj":
		if eng != nil && len(operands) >= 1 && operands[len(operands) - 1].kind == .String {
			_text_show_bytes(eng, operands[len(operands) - 1].str_bytes)
		}
		return true

	case "TJ":
		if eng != nil && len(operands) >= 1 && operands[len(operands) - 1].kind == .Array {
			_text_show_array(eng, operands[len(operands) - 1].arr)
		}
		return true
	}
	return false
}

// -----------------------------------------------------------------------------
// Font Selection, Glyph Rendering, Clip Accumulation & Type 3 Recursion
// -----------------------------------------------------------------------------

@(private="file")
_text_select_font :: proc(eng: ^Engine_Context, name: string) {
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	if (eng.last_tf_font != nil || eng.last_tf_failed) && eng.last_tf_epoch == eng.res_epoch && eng.last_tf_name == name {
		ef.cur_font = eng.last_tf_font
		return
	}

	rkey := Font_Res_Cache_Key{epoch = eng.res_epoch, name = name}
	if cached, ok := eng.font_res_cache[rkey]; ok {
		ef.cur_font = cached.rf
		eng.last_tf_name = cached.owned_name
		eng.last_tf_epoch = eng.res_epoch
		eng.last_tf_font = cached.rf
		eng.last_tf_failed = cached.failed
		return
	}

	name_clone := strings.clone(name, eng.arena_alloc)
	font_obj, owner, found := lookup_resource(eng, "Font", name)
	if !found || eng.font_cache == nil {
		eng.font_res_cache[Font_Res_Cache_Key{epoch = eng.res_epoch, name = name_clone}] = Font_Res_Cache_Val{
			failed     = true,
			owned_name = name_clone,
		}
		ef.cur_font = nil
		eng.last_tf_name = name_clone
		eng.last_tf_epoch = eng.res_epoch
		eng.last_tf_font = nil
		eng.last_tf_failed = true
		return
	}

	rf, ferr := font.font_cache_get_or_resolve(eng.font_cache, eng.doc, font_obj, owner, eng.fallbacks)
	if ferr != .None {
		eng.font_res_cache[Font_Res_Cache_Key{epoch = eng.res_epoch, name = name_clone}] = Font_Res_Cache_Val{
			failed     = true,
			owned_name = name_clone,
		}
		ef.cur_font = nil
		eng.last_tf_name = name_clone
		eng.last_tf_epoch = eng.res_epoch
		eng.last_tf_font = nil
		eng.last_tf_failed = true
		return
	}

	eng.font_res_cache[Font_Res_Cache_Key{epoch = eng.res_epoch, name = name_clone}] = Font_Res_Cache_Val{
		rf         = rf,
		owned_name = name_clone,
	}
	ef.cur_font = rf
	eng.last_tf_name = name_clone
	eng.last_tf_epoch = eng.res_epoch
	eng.last_tf_font = rf
	eng.last_tf_failed = false
}

// Applies an ExtGState /Font [font_obj size] entry directly to the active state.
@(private)
text_select_font_object :: proc(eng: ^Engine_Context, font_obj: pdf.Object, font_size: f64) {
	if eng == nil || eng.font_cache == nil {
		return
	}
	gs := gfx.gstate_current(&eng.gstate_stack)
	gs.text.font_size = font_size
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	owner := pdf.Obj_Ref{}
	if r, is_r := font_obj.(pdf.Obj_Ref); is_r {
		owner = r
	}
	rf, ferr := font.font_cache_get_or_resolve(eng.font_cache, eng.doc, font_obj, owner, eng.fallbacks)
	if ferr != .None {
		ef.cur_font = nil
		return
	}
	ef.cur_font = rf
}

@(private)
text_show_array_chunk :: proc(eng: ^Engine_Context, arr: pdf.Array) {
	_text_show_array(eng, arr)
}

@(private="file")
_text_show_array :: proc(eng: ^Engine_Context, arr: pdf.Array) {
	gs := gfx.gstate_current(&eng.gstate_stack)
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	rf := ef.cur_font
	vertical := rf != nil && font.font_is_vertical(rf)
	t_fs := gs.text.font_size
	t_h  := gs.text.horizontal_scaling / 100.0

	for item in arr.items {
		#partial switch v in item {
		case pdf.Pdf_String:
			_text_show_bytes(eng, v.bytes)
		case i64:
			_text_apply_tj_adjust(&eng.text_state, f64(v), t_fs, t_h, vertical)
		case f64:
			if gfx.is_finite_f64(v) {
				_text_apply_tj_adjust(&eng.text_state, v, t_fs, t_h, vertical)
			}
		}
	}
}

@(private="file")
_text_apply_tj_adjust :: proc "contextless" (ts: ^Text_Engine_State, adj, t_fs, t_h: f64, vertical: bool) {
	delta := (-adj / 1000.0) * t_fs
	tx, ty := 0.0, 0.0
	if vertical {
		ty = delta
	} else {
		tx = delta * t_h
	}
	next := gfx.matrix_multiply(gfx.Matrix_2D{1, 0, 0, 1, tx, ty}, ts.tm)
	if gfx.matrix_is_finite(next) {
		ts.tm = next
	}
}

@(private="file")
_text_show_bytes :: proc(eng: ^Engine_Context, raw: []u8) {
	if len(raw) == 0 {
		return
	}
	gs := gfx.gstate_current(&eng.gstate_stack)
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	rf := ef.cur_font
	if rf == nil {
		return
	}
	ts := &eng.text_state

	t_fs := gs.text.font_size
	if !gfx.is_finite_f64(t_fs) {
		return
	}
	t_h := gs.text.horizontal_scaling / 100.0
	if !gfx.is_finite_f64(t_h) {
		t_h = 1.0
	}
	t_rise := gs.text.rise if gfx.is_finite_f64(gs.text.rise) else 0.0
	t_text := gfx.Matrix_2D{t_fs * t_h, 0, 0, t_fs, 0, t_rise}

	mode := gs.text.render_mode
	has_fill   := mode == .Fill || mode == .Fill_Stroke || mode == .Fill_Clip || mode == .Fill_Stroke_Clip
	has_stroke := mode == .Stroke || mode == .Fill_Stroke || mode == .Stroke_Clip || mode == .Fill_Stroke_Clip
	has_clip   := mode == .Fill_Clip || mode == .Stroke_Clip || mode == .Fill_Stroke_Clip || mode == .Clip
	vertical   := font.font_is_vertical(rf)

	// Optional semantic span accumulation
	capture_sem := eng.sink != nil && eng.oc_hidden_depth == 0
	sem_buf: [dynamic]u8
	sem_bbox := gfx.RECT_EMPTY
	sem_start_pt: gfx.Vec2
	sem_missing_tu := false
	if capture_sem {
		sem_start_pt = gfx.matrix_transform_point(gfx.matrix_multiply(t_text, gfx.matrix_multiply(ts.tm, gs.ctm)), gfx.Vec2{0, 0})
		sem_buf = make([dynamic]u8, 0, len(raw) * 2, context.temp_allocator)
	}
	defer if capture_sem {
		delete(sem_buf)
	}

	// Hoist loop-invariant scale computations (glyph advancement only translates ts.tm; t_v is pure translation).
	ctm_max_scale := gfx.matrix_max_scale(gs.ctm)
	ppem := abs(t_fs) * ctm_max_scale
	base_t_rm := gfx.matrix_multiply(gfx.matrix_multiply(t_text, ts.tm), gs.ctm)
	base_scale := gfx.matrix_max_scale(base_t_rm)
	subpixel_elide := rf.subtype != .Type3 && !has_clip && base_scale < 0.02
	can_have_color := font.font_can_have_color_glyph(rf)

	// Exact analytical ink-density consolidation for micro-subpixel text (0.02 <= scale < 0.40 px):
	// Replaces N complex Bezier glyph outlines with a single area-equivalent rectangle preserving
	// exact total ink coverage per pixel while reducing primitives 10x+ and edges 150x+.
	if !capture_sem && !subpixel_elide && rf.subtype != .Type3 && !vertical &&
	   !has_clip && !has_stroke && has_fill && mode != .Invisible && !can_have_color &&
	   !ef.fill_is_pattern && eng.oc_hidden_depth == 0 && eng.ledger != nil &&
	   base_scale < 0.40 && gs.alpha_fill > 0.0 && int(eng.ledger.prim_count) < MAX_RENDER_CMDS {
		start_tm := ts.tm
		total_adv_1pt := 0.0
		total_ink_1pt := 0.0
		y_min_1pt := max(f64)
		y_max_1pt := -max(f64)
		is_simple_1byte := rf.subtype != .Type0
		if is_simple_1byte {
			if ts.subpx_cache_rf != rf {
				ts.subpx_cache_rf = rf
				ts.subpx_cache_entries = {}
			}
			inv_tfs_th := (1.0 / (t_fs * t_h)) if (abs(t_fs) > 1e-12 && abs(t_h) > 1e-12) else 0.0
			has_extra_sp := gs.text.char_spacing != 0.0 || gs.text.word_spacing != 0.0
			for b in raw {
				ent := &ts.subpx_cache_entries[b]
				if !ent.valid {
					code := font.Font_Code{cid = u32(b), byte_len = 1, bytes = {b, 0, 0, 0}}
					adv_text := font.font_code_advance_text(rf, code, eng.fallbacks)
					ent.adv_x = adv_text.x
					if gp, ok_gp := _get_or_extract_glyph_path(eng, rf, code, ppem); ok_gp && gp.has_outline {
						ent.ink_area = gp.ink_area_1pt
						ent.y0 = gp.bbox_1pt.y0
						ent.y1 = gp.bbox_1pt.y1
					}
					ent.valid = true
				}
				total_ink_1pt += ent.ink_area
				if ent.y0 < ent.y1 {
					if ent.y0 < y_min_1pt { y_min_1pt = ent.y0 }
					if ent.y1 > y_max_1pt { y_max_1pt = ent.y1 }
				}
				if !has_extra_sp {
					total_adv_1pt += ent.adv_x
				} else {
					word_sp := gs.text.word_spacing if b == 0x20 else 0.0
					tx_user := (ent.adv_x * t_fs + gs.text.char_spacing + word_sp) * t_h
					total_adv_1pt += tx_user * inv_tfs_th
				}
			}
			tx_total := total_adv_1pt * t_fs * t_h
			next_tm := gfx.matrix_multiply(gfx.Matrix_2D{1, 0, 0, 1, tx_total, 0.0}, ts.tm)
			if gfx.matrix_is_finite(next_tm) {
				ts.tm = next_tm
			}
		} else {
			pos_s := 0
			for pos_s < len(raw) {
				code, used := font.font_next_code(rf, raw[pos_s:])
				if used <= 0 {
					pos_s += 1
					continue
				}
				pos_s += used
				adv_text := font.font_code_advance_text(rf, code, eng.fallbacks)
				if gp, ok_gp := _get_or_extract_glyph_path(eng, rf, code, ppem); ok_gp && gp.has_outline {
					total_ink_1pt += gp.ink_area_1pt
					if gp.bbox_1pt.y0 < gp.bbox_1pt.y1 {
						if gp.bbox_1pt.y0 < y_min_1pt { y_min_1pt = gp.bbox_1pt.y0 }
						if gp.bbox_1pt.y1 > y_max_1pt { y_max_1pt = gp.bbox_1pt.y1 }
					}
				}
				word_sp := gs.text.word_spacing if (code.byte_len == 1 && code.bytes[0] == 0x20) else 0.0
				tx_user := (adv_text.x * t_fs + gs.text.char_spacing + word_sp) * t_h
				if abs(t_fs) > 1e-12 && abs(t_h) > 1e-12 {
					total_adv_1pt += tx_user / (t_fs * t_h)
				}
				next_tm := gfx.matrix_multiply(gfx.Matrix_2D{1, 0, 0, 1, tx_user, adv_text.y * t_fs}, ts.tm)
				if gfx.matrix_is_finite(next_tm) {
					ts.tm = next_tm
				}
			}
		}
		if total_ink_1pt > 0.0 && total_adv_1pt > 1e-9 {
			h_eq := total_ink_1pt / total_adv_1pt
			y_mid := 0.5 * (y_min_1pt + y_max_1pt) if y_max_1pt > y_min_1pt else 0.35
			y0_eq := y_mid - 0.5 * h_eq
			y1_eq := y_mid + 0.5 * h_eq
			// Single 4-vertex closed rectangle in 1pt glyph space mapped by base_t_rm (start_tm)
			verbs_r := [5]raster.Path_Verb{.Move_To, .Line_To, .Line_To, .Line_To, .Close}
			pts_r := [4]gfx.Vec2{
				{0.0, y0_eq},
				{total_adv_1pt, y0_eq},
				{total_adv_1pt, y1_eq},
				{0.0, y1_eq},
			}
			rect_p := raster.Path{verbs = verbs_r[:], points = pts_r[:]}
			start_t_rm := gfx.matrix_multiply(gfx.matrix_multiply(t_text, start_tm), gs.ctm)
			_emit_glyph_fill(eng, rect_p, start_t_rm, gs, ef)
		}
		return
	}

	// ISO 32000-1 §9.3.8: Text Knockout (/TK true) wraps translucent/blended glyphs in a
	// non-isolated knockout transparency group for the duration of the BT..ET text object.
	if ts.in_text_obj && !ts.in_tk_group && gs.text_knockout &&
	   eng.oc_hidden_depth == 0 && eng.ledger != nil && (has_fill || has_stroke) &&
	   (gs.alpha_fill < 1.0 || gs.alpha_stroke < 1.0 || gs.blend_mode != .Normal) {
		if ts.tk_bt_ledger == eng.ledger && ts.tk_bt_prim_idx < eng.ledger.prim_count && !eng.ledger.bucket_on_emit {
			emit_ir_group_begin_at(eng, ts.tk_bt_prim_idx, false, true, 1.0, .Normal, common.RECT_EMPTY)
		} else {
			emit_ir_group_begin(eng, false, true, 1.0, .Normal, common.RECT_EMPTY)
		}
		ts.in_tk_group = true
	}

	pos := 0
	for pos < len(raw) {
		code, used := font.font_next_code(rf, raw[pos:])
		if used <= 0 {
			pos += 1
			continue
		}
		pos += used

		adv_text := font.font_code_advance_text(rf, code, eng.fallbacks)
		t_glyph_to_user := gfx.matrix_multiply(t_text, ts.tm)
		if vertical {
			v_orig := font.font_code_vertical_origin_text(rf, code)
			t_glyph_to_user = gfx.matrix_multiply(gfx.Matrix_2D{1, 0, 0, 1, v_orig.x, v_orig.y}, t_glyph_to_user)
		}
		t_rm := gfx.matrix_multiply(t_glyph_to_user, gs.ctm)

		// Capture Unicode + bbox for Semantic_Sink if active
		if capture_sem {
			runes: [8]rune
			rcnt := font.font_code_to_unicode(rf, code, runes[:])
			if rcnt > 0 {
				for r in runes[:rcnt] {
					enc, n := utf8.encode_rune(r)
					append(&sem_buf, ..enc[:n])
				}
			} else {
				sem_missing_tu = true
			}
			asc_1pt := (rf.ascent * 0.001) if rf.ascent > 0 else 0.75
			dsc_1pt := (rf.descent * 0.001) if rf.descent < 0 else -0.22
			gw := abs(adv_text.x) if !vertical else 1.0
			if gw <= 1e-6 {
				gw = 0.5
			}
			gbox_1pt := gfx.Rect_F64{0, dsc_1pt, gw, asc_1pt}
			gbox_dev := gfx.matrix_transform_rect(t_rm, gbox_1pt)
			sem_bbox = gfx.rect_union(sem_bbox, gbox_dev)
		}

		// Render glyph (ISO 32000-1 §9.3.6: only Tr=3 (Invisible) affects Type 3 fonts; elide subpixel < 0.02px outline draws).
		if rf.subtype == .Type3 {
			if eng.oc_hidden_depth == 0 && mode != .Invisible {
				t3_wx, t3_wy, has_t3_adv := _exec_type3_glyph(eng, rf, code.bytes[0], t_glyph_to_user)
				if has_t3_adv && abs(adv_text.x) < 1e-12 && abs(adv_text.y) < 1e-12 {
					adv_text.x = rf.font_matrix.a * t3_wx + rf.font_matrix.c * t3_wy
					adv_text.y = rf.font_matrix.b * t3_wx + rf.font_matrix.d * t3_wy
				}
			}
		} else if !subpixel_elide && (mode != .Invisible || has_clip) && eng.ledger != nil && int(eng.ledger.prim_count) < MAX_RENDER_CMDS {
			emitted_color := false
			if can_have_color && eng.oc_hidden_depth == 0 && has_fill && !has_clip {
				emitted_color = _try_emit_color_glyph(eng, rf, code, ppem, t_rm, gs, ef)
			}
			if !emitted_color {
				glyph_path, ok_gp := _get_or_extract_glyph_path(eng, rf, code, ppem)
				if ok_gp && glyph_path.has_outline {
					if eng.oc_hidden_depth == 0 {
						if has_fill && !has_stroke {
							_emit_glyph_fill(eng, glyph_path.path, t_rm, gs, ef, glyph_path)
						} else if has_stroke {
							user_path := _transform_path_to_arena(eng.arena_alloc, glyph_path.path, t_glyph_to_user)
							if has_fill {
								_emit_glyph_fill(eng, user_path, gs.ctm, gs, ef)
							}
							_emit_glyph_stroke(eng, user_path, gs.ctm, gs)
						}
					}
					if has_clip {
						_append_path_transformed(&ts.clip_pb, glyph_path.path, t_rm)
						ts.has_clip_pb = true
					}
				}
			}
		}

		// Advance text matrix T_m per ISO 32000-1 §9.4.4
		word_sp := gs.text.word_spacing if (code.byte_len == 1 && code.bytes[0] == 0x20) else 0.0
		tx, ty := 0.0, 0.0
		if vertical {
			ty = adv_text.y * t_fs + gs.text.char_spacing + word_sp
		} else {
			tx = (adv_text.x * t_fs + gs.text.char_spacing + word_sp) * t_h
			ty = adv_text.y * t_fs
		}
		next_tm := gfx.matrix_multiply(gfx.Matrix_2D{1, 0, 0, 1, tx, ty}, ts.tm)
		if gfx.matrix_is_finite(next_tm) {
			ts.tm = next_tm
		}
	}

	if capture_sem && len(sem_buf) > 0 {
		s := eng.sink
		page_bb := semantic_sink_dev_rect_to_page(s, sem_bbox)
		base_pg := semantic_sink_dev_to_page_pt(s, sem_start_pt)
		fill_c := gfx.gstate_resolve_stroke_rgba(gs) if (has_stroke && !has_fill) else gfx.gstate_resolve_fill_rgba(gs)
		eff_size := abs(t_fs) * gfx.matrix_rms_scale(gs.ctm) * s.scale_y
		if eff_size <= 0.0 {
			eff_size = abs(t_fs)
		}

		is_bold, is_italic, is_mono := _classify_font_style(rf)
		append(&s.spans, sem.Text_Span{
			text               = semantic_sink_clone_str(s, string(sem_buf[:])),
			bbox               = page_bb,
			font_size          = eff_size,
			baseline_y         = base_pg.y,
			is_bold            = is_bold,
			is_italic          = is_italic,
			is_monospaced      = is_mono,
			fg_rgb             = {fill_c.r, fill_c.g, fill_c.b},
			mcid               = eng.cur_mcid,
			font_name          = semantic_sink_clone_str(s, rf.base_font),
			missing_to_unicode = sem_missing_tu,
		})
	}
}

@(private="file", require_results)
_classify_font_style :: proc(rf: ^font.Resolved_Font) -> (bold, italic, mono: bool) {
	if rf == nil {
		return false, false, false
	}
	bf := rf.base_font
	switch rf.std14_id {
	case .Times_Bold, .Helvetica_Bold, .Courier_Bold:
		bold = true
	case .Times_Italic, .Helvetica_Oblique, .Courier_Oblique:
		italic = true
	case .Times_BoldItalic, .Helvetica_BoldOblique, .Courier_BoldOblique:
		bold = true
		italic = true
	case .Courier:
		mono = true
	case .None, .Times_Roman, .Helvetica, .Symbol, .ZapfDingbats:
	}
	if rf.std14_id == .Courier_Bold || rf.std14_id == .Courier_Oblique || rf.std14_id == .Courier_BoldOblique {
		mono = true
	}
	if !bold {
		bold = (rf.flags & (1 << 18)) != 0 || strings.contains(bf, "Bold") || strings.contains(bf, "Black") || strings.contains(bf, "Heavy") || strings.contains(bf, "Demi")
	}
	if !italic {
		italic = (rf.flags & (1 << 6)) != 0 || rf.italic_angle != 0.0 || strings.contains(bf, "Italic") || strings.contains(bf, "Oblique")
	}
	if !mono {
		mono = (rf.flags & 0x01) != 0 || strings.contains(bf, "Mono") || strings.contains(bf, "Courier")
	}
	return bold, italic, mono
}

@(private="file")
_compute_glyph_ink_area :: proc "contextless" (segs: []font.Outline_Segment) -> f64 {
	// Exact signed shoelace area of glyph contours in 1-em^2 units (4-step curve subdivision).
	area2 := 0.0
	cur := gfx.Vec2{}
	start := gfx.Vec2{}
	has_cur := false
	for seg in segs {
		switch seg.kind {
		case .Move_To:
			if has_cur {
				area2 += cur.x * start.y - start.x * cur.y
			}
			cur = {seg.p0.x, seg.p0.y}
			start = cur
			has_cur = true
		case .Line_To:
			p := gfx.Vec2{seg.p0.x, seg.p0.y}
			if has_cur {
				area2 += cur.x * p.y - p.x * cur.y
			} else {
				start = p
				has_cur = true
			}
			cur = p
		case .Quad_To:
			c := gfx.Vec2{seg.p0.x, seg.p0.y}
			p := gfx.Vec2{seg.p1.x, seg.p1.y}
			if has_cur {
				prev := cur
				for step in 1..=4 {
					t := f64(step) * 0.25
					u := 1.0 - t
					q := gfx.Vec2{
						u * u * cur.x + 2.0 * u * t * c.x + t * t * p.x,
						u * u * cur.y + 2.0 * u * t * c.y + t * t * p.y,
					}
					area2 += prev.x * q.y - q.x * prev.y
					prev = q
				}
			} else {
				start = p
				has_cur = true
			}
			cur = p
		case .Cubic_To:
			c1 := gfx.Vec2{seg.p0.x, seg.p0.y}
			c2 := gfx.Vec2{seg.p1.x, seg.p1.y}
			p  := gfx.Vec2{seg.p2.x, seg.p2.y}
			if has_cur {
				prev := cur
				for step in 1..=4 {
					t := f64(step) * 0.25
					u := 1.0 - t
					q := gfx.Vec2{
						u*u*u*cur.x + 3.0*u*u*t*c1.x + 3.0*u*t*t*c2.x + t*t*t*p.x,
						u*u*u*cur.y + 3.0*u*u*t*c1.y + 3.0*u*t*t*c2.y + t*t*t*p.y,
					}
					area2 += prev.x * q.y - q.x * prev.y
					prev = q
				}
			} else {
				start = p
				has_cur = true
			}
			cur = p
		case .Close:
			if has_cur {
				area2 += cur.x * start.y - start.x * cur.y
				cur = start
			}
		}
	}
	if has_cur {
		area2 += cur.x * start.y - start.x * cur.y
	}
	return abs(area2) * 0.5
}

@(private="file")
_get_or_extract_glyph_path :: proc(
	eng: ^Engine_Context,
	rf: ^font.Resolved_Font,
	code: font.Font_Code,
	ppem: f64,
) -> (entry: Cached_Glyph_Path, ok: bool) {
	ppem_bucket := u8(0)
	if (rf.embedded_kind == .CFF || rf.embedded_kind == .OpenType_CFF || rf.embedded_kind == .None) && ppem > 0.0 && ppem < 24.0 {
		ppem_bucket = u8(clamp(int(ppem + 0.5), 1, 23))
	}
	key := Glyph_Cache_Key{
		rf          = rf,
		cid         = code.cid,
		byte_len    = code.byte_len,
		ppem_bucket = ppem_bucket,
		b0          = code.bytes[0],
		b1          = code.bytes[1],
		b2          = code.bytes[2],
		b3          = code.bytes[3],
	}
	if hit, found := eng.glyph_path_cache[key]; found {
		return hit, true
	}

	out := &eng.text_state.scratch_outline
	ferr := font.font_extract_code_outline(rf, code, out, ppem, .None, eng.fallbacks)
	if ferr != .None {
		eng.glyph_path_cache[key] = Cached_Glyph_Path{has_outline = false}
		return {}, false
	}

	if len(out.segments) == 0 {
		res := Cached_Glyph_Path{has_outline = false}
		eng.glyph_path_cache[key] = res
		return res, true
	}

	pb: raster.Path_Builder
	raster.path_builder_init(&pb, eng.arena_alloc)
	for seg in out.segments {
		switch seg.kind {
		case .Move_To:  raster.path_move_to(&pb, seg.p0.x, seg.p0.y)
		case .Line_To:  raster.path_line_to(&pb, seg.p0.x, seg.p0.y)
		case .Quad_To:  raster.path_quad_to(&pb, seg.p0.x, seg.p0.y, seg.p1.x, seg.p1.y)
		case .Cubic_To: raster.path_cubic_to(&pb, seg.p0.x, seg.p0.y, seg.p1.x, seg.p1.y, seg.p2.x, seg.p2.y)
		case .Close:    raster.path_close(&pb)
		}
	}

	path := raster.path_builder_as_path(&pb)
	bb := gfx.Rect_F64{out.bbox.x0, out.bbox.y0, out.bbox.x1, out.bbox.y1} if out.has_bounds else gfx.RECT_EMPTY
	res := Cached_Glyph_Path{
		path         = path,
		bbox_1pt     = bb,
		ink_area_1pt = _compute_glyph_ink_area(out.segments[:]),
		has_outline  = len(path.verbs) > 0,
	}
	if res.has_outline && eng.ledger != nil && eng.ledger == eng.root_ledger {
		if pid, prect, ok_pid := ir_add_path(eng, path); ok_pid {
			res.has_ir_path = true
			res.ir_path_id = pid
			res.ir_path_rect = prect
		}
	}
	eng.glyph_path_cache[key] = res
	return res, true
}

@(private="file")
_try_emit_color_glyph :: proc(
	eng: ^Engine_Context,
	rf: ^font.Resolved_Font,
	code: font.Font_Code,
	ppem: f64,
	t_rm: gfx.Matrix_2D,
	gs: ^gfx.Graphics_State,
	ef: ^Engine_State_Frame,
) -> bool {
	// 1. Color bitmap strikes (`sbix` / `CBDT`)
	if bm, ok_bm := font.font_resolve_color_bitmap(rf, code, ppem, eng.fallbacks); ok_bm {
		png_img, perr := codec.decode_png(bm.png_data, 4096 * 4096, context.temp_allocator)
		if perr == .None && png_img.width > 0 && png_img.height > 0 {
			defer delete(png_img.rgba, context.temp_allocator)
			px_count := png_img.width * png_img.height
			pixels, aerr := make([]gfx.RGBA_F64, px_count, eng.arena_alloc)
			if aerr == nil {
				has_alpha := false
				for i in 0..<px_count {
					a := f64(png_img.rgba[i*4 + 3]) / 255.0
					if a < 1.0 {
						has_alpha = true
					}
					pixels[i] = gfx.RGBA_F64{
						r = f64(png_img.rgba[i*4 + 0]) / 255.0,
						g = f64(png_img.rgba[i*4 + 1]) / 255.0,
						b = f64(png_img.rgba[i*4 + 2]) / 255.0,
						a = a,
					}
				}
				samp, serr := new(Image_Sampler_Ctx, eng.arena_alloc)
				if serr == nil {
					samp^ = Image_Sampler_Ctx{
						width       = png_img.width,
						height      = png_img.height,
						rgba_pixels = pixels,
						has_alpha   = has_alpha,
						interpolate = true,
					}
					m_em := gfx.Matrix_2D{bm.w_em, 0, 0, bm.h_em, bm.x_em, bm.y_em}
					img_ctm := gfx.matrix_multiply(m_em, t_rm)
					if gfx.matrix_is_finite(img_ctm) {
						push_graphics_state(eng)
						defer pop_graphics_state(eng)
						gs_img := gfx.gstate_current(&eng.gstate_stack)
						gs_img.ctm = img_ctm
						saved_sink := eng.sink
						eng.sink = nil
						defer eng.sink = saved_sink
						emit_image_commands(eng, samp, false)
						return true
					}
				}
			}
		}
	}

	// 2. COLR v0 + CPAL layered vector glyphs
	layers := &eng.text_state.colr_layers_scratch
	clear(layers)
	if sfnt_face, cff_face, has_cff, ok_colr := font.font_resolve_colr_layers(rf, code, eng.fallbacks, layers); ok_colr {
		out := &eng.text_state.scratch_outline
		emitted_any := false
		for layer in layers^ {
			if font.font_extract_sfnt_gid_outline(sfnt_face, cff_face, has_cff, layer.gid, out, ppem, .None) != .None {
				continue
			}
			if len(out.segments) == 0 {
				continue
			}
			pb: raster.Path_Builder
			raster.path_builder_init(&pb, eng.arena_alloc)
			for seg in out.segments {
				switch seg.kind {
				case .Move_To:  raster.path_move_to(&pb, seg.p0.x, seg.p0.y)
				case .Line_To:  raster.path_line_to(&pb, seg.p0.x, seg.p0.y)
				case .Quad_To:  raster.path_quad_to(&pb, seg.p0.x, seg.p0.y, seg.p1.x, seg.p1.y)
				case .Cubic_To: raster.path_cubic_to(&pb, seg.p0.x, seg.p0.y, seg.p1.x, seg.p1.y, seg.p2.x, seg.p2.y)
				case .Close:    raster.path_close(&pb)
				}
			}
			lpath := raster.path_builder_as_path(&pb)
			if len(lpath.verbs) == 0 {
				continue
			}
			if layer.use_foreground {
				_emit_glyph_fill(eng, lpath, t_rm, gs, ef)
			} else {
				ensure_smask_synced(eng)
				cur_gs := gfx.gstate_current(&eng.gstate_stack)
				c := gfx.RGBA_F64{layer.r, layer.g, layer.b, layer.a * cur_gs.alpha_fill}
				if c.a > 0.0 {
					emit_ir_path_draw(eng, lpath, .Path_Fill, .Non_Zero, cur_gs, t_rm, &c)
				}
			}
			emitted_any = true
		}
		if emitted_any {
			return true
		}
	}

	return false
}

@(private="file")
_emit_glyph_fill :: proc(
	eng: ^Engine_Context,
	p: raster.Path,
	ctm: gfx.Matrix_2D,
	gs: ^gfx.Graphics_State,
	ef: ^Engine_State_Frame,
	cached: Cached_Glyph_Path = {},
) {
	if gs.alpha_fill <= 0.0 || len(p.verbs) == 0 || eng.ledger == nil || int(eng.ledger.prim_count) >= MAX_RENDER_CMDS {
		return
	}
	ensure_smask_synced(eng)
	cur_gs := gfx.gstate_current(&eng.gstate_stack)
	cur_ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	if cur_ef.fill_is_pattern && cur_ef.fill_shading_pat != nil {
		pat_ctm := gfx.matrix_multiply(cur_ef.fill_pat_matrix, cur_ef.fill_pat_base_ctm)
		emit_ir_shading_draw(eng, cur_ef.fill_shading_pat, ctm, cur_gs.alpha_fill, cur_gs.blend_mode, cur_gs.alpha_is_shape, p, .Non_Zero, true, true, pat_ctm, cur_gs.flatness)
	} else if cur_ef.fill_is_pattern && cur_ef.fill_pattern != nil {
		c_pat := cur_ef.fill_uncol_rgba
		c_pat.a = cur_gs.alpha_fill
		emit_ir_pattern_draw(eng, p, .Non_Zero, ctm, cur_gs.flatness, c_pat, cur_gs.blend_mode, cur_gs.alpha_is_shape, cur_ef.fill_pattern, true, cur_ef.fill_pat_base_ctm)
	} else {
		use_cached := cached.has_ir_path && eng.ledger == eng.root_ledger
		emit_ir_path_draw(eng, p, .Path_Fill, .Non_Zero, cur_gs, ctm, nil, cached.ir_path_id, cached.ir_path_rect, use_cached)
	}
}

@(private="file")
_emit_glyph_stroke :: proc(
	eng: ^Engine_Context,
	p: raster.Path,
	ctm: gfx.Matrix_2D,
	gs: ^gfx.Graphics_State,
) {
	if gs.alpha_stroke <= 0.0 || len(p.verbs) == 0 || eng.ledger == nil || int(eng.ledger.prim_count) >= MAX_RENDER_CMDS {
		return
	}
	ensure_smask_synced(eng)
	cur_gs := gfx.gstate_current(&eng.gstate_stack)
	cur_ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	if cur_ef.stroke_is_pattern && (cur_ef.stroke_shading_pat != nil || cur_ef.stroke_pattern != nil) {
		emit_ir_patterned_stroke(eng, p, cur_gs, cur_ef, ctm)
	} else {
		emit_ir_path_draw(eng, p, .Path_Stroke, .Non_Zero, cur_gs, ctm)
	}
}

@(private="file")
_transform_path_to_arena :: proc(alloc: mem.Allocator, src: raster.Path, m: gfx.Matrix_2D) -> raster.Path {
	if len(src.verbs) == 0 {
		return {}
	}
	verbs := make([]raster.Path_Verb, len(src.verbs), alloc)
	pts   := make([]gfx.Vec2, len(src.points), alloc)
	copy(verbs, src.verbs)
	for p, i in src.points {
		pts[i] = gfx.matrix_transform_point(m, p)
	}
	return raster.Path{verbs = verbs, points = pts}
}

@(private="file")
_append_path_transformed :: proc(dst: ^raster.Path_Builder, src: raster.Path, m: gfx.Matrix_2D) {
	if len(src.verbs) == 0 || len(dst.points) + len(src.points) > MAX_TEXT_CLIP_POINTS {
		return
	}
	pt_i := 0
	for v in src.verbs {
		switch v {
		case .Move_To:
			if pt_i < len(src.points) {
				tp := gfx.matrix_transform_point(m, src.points[pt_i])
				raster.path_move_to(dst, tp.x, tp.y)
				pt_i += 1
			}
		case .Line_To:
			if pt_i < len(src.points) {
				tp := gfx.matrix_transform_point(m, src.points[pt_i])
				raster.path_line_to(dst, tp.x, tp.y)
				pt_i += 1
			}
		case .Quad_To:
			if pt_i + 1 < len(src.points) {
				p1 := gfx.matrix_transform_point(m, src.points[pt_i])
				p2 := gfx.matrix_transform_point(m, src.points[pt_i + 1])
				raster.path_quad_to(dst, p1.x, p1.y, p2.x, p2.y)
				pt_i += 2
			}
		case .Cubic_To:
			if pt_i + 2 < len(src.points) {
				p1 := gfx.matrix_transform_point(m, src.points[pt_i])
				p2 := gfx.matrix_transform_point(m, src.points[pt_i + 1])
				p3 := gfx.matrix_transform_point(m, src.points[pt_i + 2])
				raster.path_cubic_to(dst, p1.x, p1.y, p2.x, p2.y, p3.x, p3.y)
				pt_i += 3
			}
		case .Close:
			raster.path_close(dst)
		}
	}
}

@(private="file")
_exec_type3_glyph :: proc(
	eng: ^Engine_Context,
	rf: ^font.Resolved_Font,
	code: u8,
	t_glyph_to_user: gfx.Matrix_2D,
) -> (d_wx, d_wy: f64, has_d_adv: bool) {
	if eng.type3_depth >= MAX_TYPE3_DEPTH || eng.total_type3_calls >= MAX_TYPE3_CALLS || eng.ledger == nil || int(eng.ledger.prim_count) >= MAX_RENDER_CMDS {
		return 0, 0, false
	}
	for act in eng.active_type3 {
		if act.rf == rf && act.code == code {
			return 0, 0, false // Cyclic Type 3 glyph recursion (`type3_anidado`)
		}
	}
	gp, has_gp := font.font_type3_charproc(rf, code)
	if !has_gp {
		return 0, 0, false
	}

	eng.total_type3_calls += 1
	eng.type3_depth += 1
	saved_d1 := eng.in_type3_d1
	saved_d_valid := eng.type3_d_valid
	saved_d_wx := eng.type3_d_wx
	saved_d_wy := eng.type3_d_wy
	eng.in_type3_d1 = false
	eng.type3_d_valid = false
	eng.type3_d_wx = 0.0
	eng.type3_d_wy = 0.0
	append(&eng.active_type3, Type3_Active_Key{rf = rf, code = code})
	defer {
		pop(&eng.active_type3)
		eng.in_type3_d1 = saved_d1
		eng.type3_d_valid = saved_d_valid
		eng.type3_d_wx = saved_d_wx
		eng.type3_d_wy = saved_d_wy
		eng.type3_depth -= 1
	}

	push_graphics_state(eng)
	defer pop_graphics_state(eng)

	gs := gfx.gstate_current(&eng.gstate_stack)
	fm := gfx.Matrix_2D{
		rf.font_matrix.a, rf.font_matrix.b,
		rf.font_matrix.c, rf.font_matrix.d,
		rf.font_matrix.e, rf.font_matrix.f,
	}
	// CTM_char = FontMatrix * T_glyph_to_user * CTM_outer
	next_ctm := gfx.matrix_multiply(fm, gfx.matrix_multiply(t_glyph_to_user, gs.ctm))
	if !gfx.matrix_is_finite(next_ctm) {
		return 0, 0, false
	}
	gs.ctm = next_ctm

	append(&eng.base_ctm_stack, gs.ctm)
	defer pop(&eng.base_ctm_stack)

	pushed_res := false
	if t3_res, has_res := font.font_type3_resources(rf); has_res {
		push_resources(eng, t3_res)
		pushed_res = true
	}
	defer if pushed_res {
		pop_resources(eng)
	}

	// Isolate inner text object and path builder cleanly around CharProc execution
	saved_ts := push_isolated_text_state(eng)
	defer pop_isolated_text_state(eng, saved_ts)

	raster.path_builder_reset(&eng.path_builder)
	eng.has_cur_pt = false
	eng.pending_clip = .None
	defer {
		raster.path_builder_reset(&eng.path_builder)
		eng.has_cur_pt = false
		eng.pending_clip = .None
	}

	if gp.owner_ref.num != 0 {
		ref_key := (u64(gp.owner_ref.num) << 16) | u64(gp.owner_ref.gen)
		if cached_bytes, hit := eng.form_stream_cache[ref_key]; hit {
			exec_content_stream_bytes(eng, cached_bytes)
		} else {
			if dec_bytes, ok_dec := decode_pdf_stream_via_codec(eng.doc, gp.stream, gp.owner_ref, MAX_FORM_CACHE_BYTES, eng.arena_alloc); ok_dec {
				eng.form_stream_cache[ref_key] = dec_bytes
				exec_content_stream_bytes(eng, dec_bytes)
			} else {
				exec_content_stream(eng, pdf.Object(gp.stream))
			}
		}
	} else {
		exec_content_stream(eng, pdf.Object(gp.stream))
	}
	return eng.type3_d_wx, eng.type3_d_wy, eng.type3_d_valid
}
