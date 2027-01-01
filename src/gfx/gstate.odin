package haydee_gfx

import "core:math"
import "core:mem"

DEFAULT_MAX_GSTATE_DEPTH :: 4096
MAX_DASH_ARRAY_LEN       :: 64

Gfx_Error :: enum u8 {
	None,
	Stack_Overflow,
	Stack_Underflow,
	Singular_Matrix,
	Invalid_Number,
	Dash_Too_Long,
	Alloc_Failed,
}

Line_Cap :: enum u8 {
	Butt   = 0,
	Round  = 1,
	Square = 2,
}

Line_Join :: enum u8 {
	Miter = 0,
	Round = 1,
	Bevel = 2,
}

Text_Render_Mode :: enum u8 {
	Fill             = 0,
	Stroke           = 1,
	Fill_Stroke      = 2,
	Invisible        = 3,
	Fill_Clip        = 4,
	Stroke_Clip      = 5,
	Fill_Stroke_Clip = 6,
	Clip             = 7,
}

Soft_Mask_Kind :: enum u8 {
	None,
	Alpha,
	Luminosity,
}

Transfer_Proc :: #type proc(v: f64, user_data: rawptr) -> f64

// Soft_Mask describes an ISO 32000-1 §11.6.5 soft mask in the graphics state.
Soft_Mask :: struct {
	kind:         Soft_Mask_Kind,
	has_bc:       bool,
	bc:           [3]f64, // Backdrop color for Luminosity soft masks
	group_id:     u32,    // Optional transparency group identifier
	tr_proc:      Transfer_Proc,
	tr_user_data: rawptr,
}

Text_State :: struct {
	char_spacing:       f64,
	word_spacing:       f64,
	horizontal_scaling: f64, // percentage, default 100.0
	leading:            f64,
	font_id:            u32,
	font_size:          f64,
	render_mode:        Text_Render_Mode,
	rise:               f64,
}

Graphics_State :: struct {
	ctm:              Matrix_2D,
	clip_bbox:        Rect_F64,
	clip_id:          u64,

	fill_cs:          ^Color_Space,
	stroke_cs:        ^Color_Space,
	fill_color:       Color_Value,
	stroke_color:     Color_Value,

	line_width:       f64,
	line_cap:         Line_Cap,
	line_join:        Line_Join,
	miter_limit:      f64,
	dash_array:       [MAX_DASH_ARRAY_LEN]f64,
	dash_overflow:    []f64,
	dash_count:       u32,
	dash_phase:       f64,

	flatness:         f64,
	smoothness:       f64,
	stroke_adjust:    bool,
	overprint_fill:   bool,
	overprint_stroke: bool,
	overprint_mode:   int,
	rendering_intent: Rendering_Intent,

	blend_mode:       Blend_Mode,
	alpha_fill:       f64, // ca
	alpha_stroke:     f64, // CA
	alpha_is_shape:   bool, // AIS
	text_knockout:    bool, // TK
	soft_mask:        ^Soft_Mask,

	text:             Text_State,
}

Graphics_State_Stack :: struct {
	items:     [dynamic]Graphics_State,
	max_depth: int,
	allocator: mem.Allocator,
}

graphics_state_default :: proc(page_bbox := RECT_INFINITE) -> Graphics_State {
	gs := Graphics_State{
		ctm              = MATRIX_IDENTITY,
		clip_bbox        = page_bbox,
		clip_id          = 0,
		fill_cs          = &DEVICE_GRAY_CS,
		stroke_cs        = &DEVICE_GRAY_CS,
		fill_color       = color_value_gray(0.0),
		stroke_color     = color_value_gray(0.0),
		line_width       = 1.0,
		line_cap         = .Butt,
		line_join        = .Miter,
		miter_limit      = 10.0,
		dash_count       = 0,
		dash_phase       = 0.0,
		flatness         = 1.0,
		smoothness       = 0.0,
		stroke_adjust    = false,
		overprint_fill   = false,
		overprint_stroke = false,
		overprint_mode   = 0,
		rendering_intent = .Relative_Colorimetric,
		blend_mode       = .Normal,
		alpha_fill       = 1.0,
		alpha_stroke     = 1.0,
		alpha_is_shape   = false,
		text_knockout    = true,
		soft_mask        = nil,
		text = Text_State{
			horizontal_scaling = 100.0,
			render_mode        = .Fill,
		},
	}
	return gs
}

gstate_stack_init :: proc(
	s: ^Graphics_State_Stack,
	page_bbox := RECT_INFINITE,
	max_depth := DEFAULT_MAX_GSTATE_DEPTH,
	allocator := context.allocator,
) -> Gfx_Error {
	if s == nil {
		return .Alloc_Failed
	}
	s.allocator = allocator
	s.max_depth = max(max_depth, 1)
	s.items = make([dynamic]Graphics_State, 0, min(64, s.max_depth), allocator)
	_, err := append(&s.items, graphics_state_default(page_bbox))
	if err != nil {
		return .Alloc_Failed
	}
	return .None
}

gstate_stack_destroy :: proc(s: ^Graphics_State_Stack) {
	if s == nil {
		return
	}
	delete(s.items)
	s.items = nil
}

gstate_stack_depth :: proc "contextless" (s: ^Graphics_State_Stack) -> int {
	if s == nil {
		return 0
	}
	return len(s.items)
}

gstate_current :: proc "contextless" (s: ^Graphics_State_Stack) -> ^Graphics_State {
	if s == nil || len(s.items) == 0 {
		return nil
	}
	return &s.items[len(s.items) - 1]
}

// gstate_push implements PDF `q` (save graphics state) with bounded stack depth.
gstate_push :: proc(s: ^Graphics_State_Stack) -> Gfx_Error {
	if s == nil || len(s.items) == 0 {
		return .Stack_Underflow
	}
	if len(s.items) >= s.max_depth {
		return .Stack_Overflow
	}
	top := s.items[len(s.items) - 1]
	_, err := append(&s.items, top)
	if err != nil {
		return .Alloc_Failed
	}
	return .None
}

// gstate_pop implements PDF `Q` (restore graphics state).
gstate_pop :: proc(s: ^Graphics_State_Stack) -> Gfx_Error {
	if s == nil || len(s.items) <= 1 {
		return .Stack_Underflow
	}
	pop(&s.items)
	return .None
}

gstate_concat_ctm :: proc "contextless" (gs: ^Graphics_State, m: Matrix_2D) -> Gfx_Error {
	if gs == nil || !matrix_is_finite(m) {
		return .Invalid_Number
	}
	if !matrix_concat(&gs.ctm, m) {
		return .Invalid_Number
	}
	return .None
}

gstate_set_line_width :: proc "contextless" (gs: ^Graphics_State, w: f64) -> Gfx_Error {
	if gs == nil || !is_finite_f64(w) || w < 0.0 {
		return .Invalid_Number
	}
	gs.line_width = w
	return .None
}

gstate_set_miter_limit :: proc "contextless" (gs: ^Graphics_State, limit: f64) -> Gfx_Error {
	if gs == nil || !is_finite_f64(limit) || limit < 1.0 {
		return .Invalid_Number
	}
	gs.miter_limit = limit
	return .None
}

gstate_set_flatness :: proc "contextless" (gs: ^Graphics_State, flatness: f64) -> Gfx_Error {
	if gs == nil || !is_finite_f64(flatness) {
		return .Invalid_Number
	}
	gs.flatness = clamp(flatness, 0.2, 100.0)
	return .None
}

gstate_set_dash :: proc "contextless" (gs: ^Graphics_State, pattern: []f64, phase: f64) -> Gfx_Error {
	if gs == nil || !is_finite_f64(phase) {
		return .Invalid_Number
	}
	if len(pattern) > MAX_DASH_ARRAY_LEN {
		return .Dash_Too_Long
	}
	for v in pattern {
		if !is_finite_f64(v) || v < 0.0 {
			return .Invalid_Number
		}
	}
	for v, i in pattern {
		gs.dash_array[i] = v
	}
	gs.dash_overflow = nil
	gs.dash_count = u32(len(pattern))
	gs.dash_phase = phase
	return .None
}

// Sets an arena-backed dash array of arbitrary length (> MAX_DASH_ARRAY_LEN, e.g. guion_mil).
gstate_set_dash_overflow :: proc "contextless" (gs: ^Graphics_State, pattern: []f64, phase: f64) -> Gfx_Error {
	if gs == nil || !is_finite_f64(phase) {
		return .Invalid_Number
	}
	for v in pattern {
		if !is_finite_f64(v) || v < 0.0 {
			return .Invalid_Number
		}
	}
	gs.dash_overflow = pattern
	gs.dash_count = u32(len(pattern))
	gs.dash_phase = phase
	return .None
}

gstate_dash_slice :: #force_inline proc "contextless" (gs: ^Graphics_State) -> []f64 {
	if gs == nil || gs.dash_count == 0 {
		return nil
	}
	if len(gs.dash_overflow) >= int(gs.dash_count) {
		return gs.dash_overflow[:gs.dash_count]
	}
	return gs.dash_array[:gs.dash_count]
}

gstate_set_alpha_fill :: proc "contextless" (gs: ^Graphics_State, ca: f64) -> Gfx_Error {
	if gs == nil || !is_finite_f64(ca) {
		return .Invalid_Number
	}
	gs.alpha_fill = clamp01(ca)
	return .None
}

gstate_set_alpha_stroke :: proc "contextless" (gs: ^Graphics_State, ca: f64) -> Gfx_Error {
	if gs == nil || !is_finite_f64(ca) {
		return .Invalid_Number
	}
	gs.alpha_stroke = clamp01(ca)
	return .None
}

@(private="file")
_default_color_for_cs :: proc "contextless" (cs: ^Color_Space) -> Color_Value {
	n := color_space_num_components(cs)
	cv := Color_Value{count = u8(n)}
	switch cs.kind {
	case .Device_CMYK:
		cv.components[3] = 1.0
	case .Separation, .DeviceN:
		for i in 0..<n {
			cv.components[i] = 1.0
		}
	case .Lab:
		for i in 0..<n {
			lo, hi := color_space_component_range(cs, i)
			cv.components[i] = clamp(0.0, lo, hi)
		}
	case .Device_Gray, .Device_RGB, .Cal_Gray, .Cal_RGB, .ICC_Based, .Indexed:
	}
	return cv
}

gstate_set_fill_cs :: proc "contextless" (gs: ^Graphics_State, cs: ^Color_Space) {
	if gs == nil {
		return
	}
	gs.fill_cs = cs if cs != nil else &DEVICE_GRAY_CS
	gs.fill_color = _default_color_for_cs(gs.fill_cs)
}

gstate_set_stroke_cs :: proc "contextless" (gs: ^Graphics_State, cs: ^Color_Space) {
	if gs == nil {
		return
	}
	gs.stroke_cs = cs if cs != nil else &DEVICE_GRAY_CS
	gs.stroke_color = _default_color_for_cs(gs.stroke_cs)
}

gstate_set_fill_color :: proc "contextless" (gs: ^Graphics_State, vals: []f64) {
	if gs == nil {
		return
	}
	gs.fill_color = color_value_slice(vals)
}

gstate_set_stroke_color :: proc "contextless" (gs: ^Graphics_State, vals: []f64) {
	if gs == nil {
		return
	}
	gs.stroke_color = color_value_slice(vals)
}

gstate_resolve_fill_rgba :: proc(gs: ^Graphics_State) -> RGBA_F64 {
	if gs == nil {
		return RGBA_F64{0, 0, 0, 1}
	}
	return color_to_srgb_rgba(gs.fill_cs, gs.fill_color, gs.alpha_fill)
}

gstate_resolve_stroke_rgba :: proc(gs: ^Graphics_State) -> RGBA_F64 {
	if gs == nil {
		return RGBA_F64{0, 0, 0, 1}
	}
	return color_to_srgb_rgba(gs.stroke_cs, gs.stroke_color, gs.alpha_stroke)
}

// smask_eval_luminosity evaluates an SMask Luminosity value with Backdrop Color BC
// and optional transfer function TR per ISO 32000-1 §11.6.5.3.
smask_eval_luminosity :: proc(
	sm: ^Soft_Mask,
	group_premul: RGBA_F64,
) -> f64 {
	if sm == nil {
		return 1.0
	}
	m := 0.0
	switch sm.kind {
	case .None:
		return 1.0
	case .Alpha:
		m = clamp01(group_premul.a)
	case .Luminosity:
		bc := sm.bc if sm.has_bc else [3]f64{0.0, 0.0, 0.0}
		a := clamp01(group_premul.a)
		one_minus_a := 1.0 - a
		comp := [3]f64{
			clamp01(one_minus_a * bc[0] + group_premul.r),
			clamp01(one_minus_a * bc[1] + group_premul.g),
			clamp01(one_minus_a * bc[2] + group_premul.b),
		}
		m = clamp01(luminosity_rgb(comp))
	}
	if sm.tr_proc != nil {
		t := sm.tr_proc(m, sm.tr_user_data)
		m = clamp01(math.is_nan(t) ? m : t)
	}
	return m
}
