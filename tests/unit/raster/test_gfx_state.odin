package test_raster

import "core:math"
import "core:testing"
import gfx "../../../src/gfx"

@(test)
test_gstate_push_pop_and_bounds :: proc(t: ^testing.T) {
	stack: gfx.Graphics_State_Stack
	err := gfx.gstate_stack_init(&stack, gfx.Rect_F64{0, 0, 612, 792}, max_depth = 8)
	testing.expect_value(t, err, gfx.Gfx_Error.None)
	defer gfx.gstate_stack_destroy(&stack)

	testing.expect_value(t, gfx.gstate_stack_depth(&stack), 1)
	testing.expect_value(t, gfx.gstate_pop(&stack), gfx.Gfx_Error.Stack_Underflow)

	gs := gfx.gstate_current(&stack)
	testing.expect(t, gs != nil)
	testing.expect_value(t, gs.line_width, 1.0)
	testing.expect_value(t, gs.miter_limit, 10.0)
	testing.expect_value(t, gs.blend_mode, gfx.Blend_Mode.Normal)
	testing.expect_value(t, gs.alpha_fill, 1.0)
	testing.expect_value(t, gs.alpha_stroke, 1.0)

	// Modify state, push q, modify inside q, pop Q, verify original restored
	testing.expect_value(t, gfx.gstate_set_line_width(gs, 3.5), gfx.Gfx_Error.None)
	gs.line_cap = .Round
	gs.line_join = .Bevel
	testing.expect_value(t, gfx.gstate_set_miter_limit(gs, 4.0), gfx.Gfx_Error.None)
	testing.expect_value(t, gfx.gstate_set_dash(gs, []f64{2.0, 1.0}, 0.5), gfx.Gfx_Error.None)
	gs.blend_mode = .Multiply
	testing.expect_value(t, gfx.gstate_set_alpha_fill(gs, 0.4), gfx.Gfx_Error.None)
	testing.expect_value(t, gfx.gstate_set_alpha_stroke(gs, 0.7), gfx.Gfx_Error.None)
	gfx.gstate_set_fill_cs(gs, &gfx.DEVICE_RGB_CS)
	gfx.gstate_set_fill_color(gs, []f64{0.2, 0.6, 0.8})

	sm := gfx.Soft_Mask{kind = .Luminosity, has_bc = true, bc = {0.1, 0.2, 0.3}}
	gs.soft_mask = &sm

	testing.expect_value(t, gfx.gstate_push(&stack), gfx.Gfx_Error.None)
	gs2 := gfx.gstate_current(&stack)
	testing.expect_value(t, gs2.line_width, 3.5)
	testing.expect_value(t, gs2.soft_mask, &sm)

	testing.expect_value(t, gfx.gstate_concat_ctm(gs2, gfx.Matrix_2D{2, 0, 0, 3, 10, 20}), gfx.Gfx_Error.None)
	testing.expect_value(t, gfx.gstate_set_line_width(gs2, 9.0), gfx.Gfx_Error.None)
	gs2.blend_mode = .Screen
	gs2.soft_mask = nil
	gfx.gstate_set_fill_color(gs2, []f64{1.0, 0.0, 0.0})

	testing.expect_value(t, gfx.gstate_pop(&stack), gfx.Gfx_Error.None)
	gs_restored := gfx.gstate_current(&stack)
	testing.expect_value(t, gs_restored.line_width, 3.5)
	testing.expect_value(t, gs_restored.line_cap, gfx.Line_Cap.Round)
	testing.expect_value(t, gs_restored.line_join, gfx.Line_Join.Bevel)
	testing.expect_value(t, gs_restored.miter_limit, 4.0)
	testing.expect_value(t, gs_restored.blend_mode, gfx.Blend_Mode.Multiply)
	testing.expect_value(t, gs_restored.alpha_fill, 0.4)
	testing.expect_value(t, gs_restored.alpha_stroke, 0.7)
	testing.expect_value(t, gs_restored.soft_mask, &sm)
	testing.expect_value(t, gs_restored.ctm, gfx.MATRIX_IDENTITY)
	testing.expect_value(t, len(gfx.gstate_dash_slice(gs_restored)), 2)

	rgba := gfx.gstate_resolve_fill_rgba(gs_restored)
	testing.expect(t, abs(rgba.r - 0.2) < 1e-12)
	testing.expect(t, abs(rgba.g - 0.6) < 1e-12)
	testing.expect(t, abs(rgba.b - 0.8) < 1e-12)
	testing.expect(t, abs(rgba.a - 0.4) < 1e-12)

	// Depth guard: max_depth = 8 (1 already present -> 7 pushes succeed, 8th fails)
	for _ in 0..<7 {
		testing.expect_value(t, gfx.gstate_push(&stack), gfx.Gfx_Error.None)
	}
	testing.expect_value(t, gfx.gstate_push(&stack), gfx.Gfx_Error.Stack_Overflow)
}

@(test)
test_matrix_f64_precision_and_singular_guard :: proc(t: ^testing.T) {
	m1 := gfx.Matrix_2D{2, 0, 0, 2, 100, 200}
	m2 := gfx.Matrix_2D{0, 1, -1, 0, 10, 20}
	ctm := m1
	testing.expect(t, gfx.matrix_concat(&ctm, m2))

	p := gfx.Vec2{3, 4}
	// First m2, then m1
	p_expected := gfx.matrix_transform_point(m1, gfx.matrix_transform_point(m2, p))
	p_actual := gfx.matrix_transform_point(ctm, p)
	testing.expect(t, abs(p_actual.x - p_expected.x) < 1e-12)
	testing.expect(t, abs(p_actual.y - p_expected.y) < 1e-12)

	inv, ok := gfx.matrix_invert(ctm)
	testing.expect(t, ok)
	back := gfx.matrix_transform_point(inv, p_actual)
	testing.expect(t, abs(back.x - p.x) < 1e-11)
	testing.expect(t, abs(back.y - p.y) < 1e-11)

	// Singular matrix rejected cleanly
	_, ok_sing := gfx.matrix_invert(gfx.Matrix_2D{1, 2, 2, 4, 0, 0})
	testing.expect(t, !ok_sing)

	// Ill-conditioned near-singular matrix rejected cleanly
	_, ok_ill := gfx.matrix_invert(gfx.Matrix_2D{1e8, 1e8, 1e8, 1e8 + 1e-8, 0, 0})
	testing.expect(t, !ok_ill)

	// Extreme zoom f64 matrices (1e-20 scale -> det = 1e-40; 1e20 scale -> det = 1e40; anisotropic)
	m_tiny := gfx.Matrix_2D{1e-20, 0, 0, 1e-20, 12.5, -7.25}
	inv_tiny, ok_tiny := gfx.matrix_invert(m_tiny)
	testing.expect(t, ok_tiny)
	prod_tiny := gfx.matrix_multiply(m_tiny, inv_tiny)
	testing.expect(t, abs(prod_tiny.a - 1.0) < 1e-12 && abs(prod_tiny.d - 1.0) < 1e-12)
	testing.expect(t, abs(prod_tiny.e) < 1e-9 && abs(prod_tiny.f) < 1e-9)

	m_huge := gfx.Matrix_2D{1e20, 0, 0, 1e20, 3.0, 4.0}
	inv_huge, ok_huge := gfx.matrix_invert(m_huge)
	testing.expect(t, ok_huge)
	prod_huge := gfx.matrix_multiply(m_huge, inv_huge)
	testing.expect(t, abs(prod_huge.a - 1.0) < 1e-12 && abs(prod_huge.d - 1.0) < 1e-12)

	m_aniso := gfx.Matrix_2D{1e10, 0, 0, 1e-10, 0, 0}
	inv_aniso, ok_aniso := gfx.matrix_invert(m_aniso)
	testing.expect(t, ok_aniso)
	testing.expect(t, abs(inv_aniso.a - 1e-10) < 1e-22 && abs(inv_aniso.d - 1e10) < 1e-2)

	// NaN/Inf rejected cleanly
	bad := ctm
	testing.expect(t, !gfx.matrix_concat(&bad, gfx.Matrix_2D{math.nan_f64(), 0, 0, 1, 0, 0}))
	testing.expect_value(t, bad, ctm)
}

@(test)
test_gstate_hostile_inputs :: proc(t: ^testing.T) {
	gs := gfx.graphics_state_default()
	testing.expect_value(t, gfx.gstate_set_line_width(&gs, -1.0), gfx.Gfx_Error.Invalid_Number)
	testing.expect_value(t, gfx.gstate_set_miter_limit(&gs, 0.5), gfx.Gfx_Error.Invalid_Number)
	testing.expect_value(t, gfx.gstate_set_dash(&gs, []f64{1.0, -2.0}, 0.0), gfx.Gfx_Error.Invalid_Number)

	too_many: [gfx.MAX_DASH_ARRAY_LEN + 1]f64
	for &v in too_many {
		v = 1.0
	}
	testing.expect_value(t, gfx.gstate_set_dash(&gs, too_many[:], 0.0), gfx.Gfx_Error.Dash_Too_Long)

	// Lab through Graphics_State fill color
	lab_cs := gfx.Color_Space{
		kind = .Lab,
		lab = gfx.Lab_Params{
			white_point = gfx.D50_WHITE,
			range       = {-100, 100, -100, 100},
		},
	}
	gfx.gstate_set_fill_cs(&gs, &lab_cs)
	gfx.gstate_set_fill_color(&gs, []f64{100.0, 0.0, 0.0})
	rgba_w := gfx.gstate_resolve_fill_rgba(&gs)
	testing.expect(t, abs(rgba_w.r - 1.0) < 1e-4 && abs(rgba_w.g - 1.0) < 1e-4 && abs(rgba_w.b - 1.0) < 1e-4)
}
