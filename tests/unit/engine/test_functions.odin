package test_engine

import "core:fmt"
import "core:math"
import "core:slice"
import "core:testing"
import "core:thread"
import engine "../../../src/engine"
import pdf "../../../src/pdf"
import raster "../../../src/raster"

@(test)
test_func_type0_sampled_1_4_8_16_bit :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1-bit identity on [0, 1] -> [0, 1]: bytes [0b01000000] (sample0=0, sample1=1)
	f1_id := builder_add_stream(&b, "/FunctionType 0 /Domain [0 1] /Range [0 1] /Size [2] /BitsPerSample 1", []u8{0x40})
	// 4-bit 2x2 bilinear LUT on [0, 1]^2: samples (0,0)=0, (1,0)=15, (0,1)=0, (1,1)=15 -> packed [0x0F, 0x0F]
	f4_id := builder_add_stream(&b, "/FunctionType 0 /Domain [0 1 0 1] /Range [0 1] /Size [2 2] /BitsPerSample 4", []u8{0x0F, 0x0F})
	// 16-bit 2-sample LUT: 0x0000, 0xFFFF -> decoded to [10, 20]
	f16_id := builder_add_stream(&b, "/FunctionType 0 /Domain [0 1] /Range [10 20] /Size [2] /BitsPerSample 16 /Decode [10 20]", []u8{0x00, 0x00, 0xFF, 0xFF})

	pages_id := builder_reserve_obj(&b)
	page_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 10 10] >>", pages_id))
	builder_set_obj(&b, pages_id, fmt.tprintf("<< /Type /Pages /Count 1 /Kids [%d 0 R] >>", page_id))
	root_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", pages_id))
	data := builder_finish(&b, root_id)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	// 1-bit test
	fn1, e1 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f1_id), gen = 0})
	testing.expect_value(t, e1, engine.Function_Error.None)
	defer if fn1 != nil {
		engine.pdf_function_destroy(fn1)
		free(fn1)
	}
	in1 := [1]f64{0.25}
	out1 := [1]f64{0}
	testing.expect(t, engine.eval_pdf_function(fn1, in1[:], out1[:]), "eval 1-bit")
	testing.expect(t, math.abs(out1[0] - 0.25) < 1e-6, "1-bit midpoint")

	// 4-bit bilinear test (x=0.5, y=0.7 -> x gradient = 0.5)
	fn4, e4 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f4_id), gen = 0})
	testing.expect_value(t, e4, engine.Function_Error.None)
	defer if fn4 != nil {
		engine.pdf_function_destroy(fn4)
		free(fn4)
	}
	in4 := [2]f64{0.5, 0.7}
	out4 := [1]f64{0}
	testing.expect(t, engine.eval_pdf_function(fn4, in4[:], out4[:]), "eval 4-bit")
	testing.expect(t, math.abs(out4[0] - 0.5) < 1e-6, "4-bit bilinear gradient")

	// 16-bit decode + range test
	fn16, e16 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f16_id), gen = 0})
	testing.expect_value(t, e16, engine.Function_Error.None)
	defer if fn16 != nil {
		engine.pdf_function_destroy(fn16)
		free(fn16)
	}
	in16 := [1]f64{0.5}
	out16 := [1]f64{0}
	testing.expect(t, engine.eval_pdf_function(fn16, in16[:], out16[:]), "eval 16-bit")
	testing.expect(t, math.abs(out16[0] - 15.0) < 1e-6, "16-bit decoded range")
}

@(test)
test_func_type0_13d_kuhn_simplex_and_budget :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 13-input sampled function (2^13 = 8192 samples): f(x) = sum(x_i)/13 (mean of corner coordinates)
	samples := make([]u8, 8192)
	defer delete(samples)
	for idx in 0..<8192 {
		pop := 0
		for bit in 0..<13 {
			if (idx & (1 << uint(bit))) != 0 {
				pop += 1
			}
		}
		// Scale [0..13] -> [0..255] via round(255 * pop / 13)
		samples[idx] = u8(math.round(f64(pop) * 255.0 / 13.0))
	}

	f13_id := builder_add_stream(
		&b,
		"/FunctionType 0 /Domain [0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1] /Range [0 1] /Size [2 2 2 2 2 2 2 2 2 2 2 2 2] /BitsPerSample 8",
		samples,
	)
	fbig_id := builder_add_stream(
		&b,
		"/FunctionType 0 /Domain [0 1 0 1] /Range [0 1] /Size [10000 10000] /BitsPerSample 8",
		[]u8{0},
	)

	pages_id := builder_reserve_obj(&b)
	page_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 10 10] >>", pages_id))
	builder_set_obj(&b, pages_id, fmt.tprintf("<< /Type /Pages /Count 1 /Kids [%d 0 R] >>", page_id))
	root_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", pages_id))
	data := builder_finish(&b, root_id)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fn13, e13 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f13_id), gen = 0})
	testing.expect_value(t, e13, engine.Function_Error.None)
	defer if fn13 != nil {
		engine.pdf_function_destroy(fn13)
		free(fn13)
	}
	in13 := [13]f64{0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5}
	out13 := [1]f64{0}
	testing.expect(t, engine.eval_pdf_function(fn13, in13[:], out13[:]), "eval 13D Kuhn simplex")
	testing.expect(t, math.abs(out13[0] - 0.5) < 0.02, "13D midpoint equals ~0.5")

	// Oversized 10000x10000 LUT must cleanly hit budget limit
	fnbig, ebig := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(fbig_id), gen = 0})
	testing.expect_value(t, ebig, engine.Function_Error.Budget_Exceeded)
	testing.expect(t, fnbig == nil, "oversized LUT returns nil")
}

@(test)
test_func_type2_type3_and_guards :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Type 2: [0,1] -> [1, 0, 0] to [0, 0, 1] with N=2
	f2_a := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /Range [0 1 0 1 0 1] /C0 [1 0 0] /C1 [0 0 1] /N 2 >>")
	// Type 2 constant helper for 1-output mismatch test
	f2_1 := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >>")
	f2_2 := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [0 0] /C1 [1 1] /N 1 >>")

	// Valid Type 3 Stitching: [0, 0.5] -> f2_1, [0.5, 1] -> linear [1 -> 0]
	f2_dec := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [1] /C1 [0] /N 1 >>")
	f3_ok := builder_add_obj(&b, fmt.tprintf("<< /FunctionType 3 /Domain [0 1] /Functions [%d 0 R %d 0 R] /Bounds [0.5] /Encode [0 1 0 1] >>", f2_1, f2_dec))

	// Self-referencing cyclic Stitching function (cosida_propia)
	f3_cyc := builder_reserve_obj(&b)
	builder_set_obj(&b, f3_cyc, fmt.tprintf("<< /FunctionType 3 /Domain [0 1] /Functions [%d 0 R] /Bounds [] /Encode [0 1] >>", f3_cyc))

	// Output count mismatch in Stitching /Functions (funciones_lista)
	f3_mis := builder_add_obj(&b, fmt.tprintf("<< /FunctionType 3 /Domain [0 1] /Functions [%d 0 R %d 0 R] /Bounds [0.5] /Encode [0 1 0 1] >>", f2_1, f2_2))

	pages_id := builder_reserve_obj(&b)
	page_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 10 10] >>", pages_id))
	builder_set_obj(&b, pages_id, fmt.tprintf("<< /Type /Pages /Count 1 /Kids [%d 0 R] >>", page_id))
	root_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", pages_id))
	data := builder_finish(&b, root_id)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	// Type 2 eval
	fn2, e2 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f2_a), gen = 0})
	testing.expect_value(t, e2, engine.Function_Error.None)
	defer if fn2 != nil {
		engine.pdf_function_destroy(fn2)
		free(fn2)
	}
	in2 := [1]f64{0.5}
	out2 := [3]f64{}
	testing.expect(t, engine.eval_pdf_function(fn2, in2[:], out2[:]), "eval Type 2")
	testing.expect(t, math.abs(out2[0] - 0.75) < 1e-6 && math.abs(out2[2] - 0.25) < 1e-6, "Type 2 N=2 interpolation")

	// Type 3 valid eval: tent peaking at 0.5 -> 1.0
	fn3, e3 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f3_ok), gen = 0})
	testing.expect_value(t, e3, engine.Function_Error.None)
	defer if fn3 != nil {
		engine.pdf_function_destroy(fn3)
		free(fn3)
	}
	o3 := [1]f64{}
	t_in := [1]f64{0.25}
	testing.expect(t, engine.eval_pdf_function(fn3, t_in[:], o3[:]), "eval Type 3 left")
	testing.expect(t, math.abs(o3[0] - 0.5) < 1e-6, "Type 3 left ramp")
	t_in[0] = 0.75
	testing.expect(t, engine.eval_pdf_function(fn3, t_in[:], o3[:]), "eval Type 3 right")
	testing.expect(t, math.abs(o3[0] - 0.5) < 1e-6, "Type 3 right ramp")

	// Cyclic Stitching guard
	_, e_cyc := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f3_cyc), gen = 0})
	testing.expect_value(t, e_cyc, engine.Function_Error.Cycle_Or_Too_Deep)

	// Output count mismatch guard
	_, e_mis := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f3_mis), gen = 0})
	testing.expect_value(t, e_mis, engine.Function_Error.Invalid_Function)
}

@(test)
test_func_type4_ps_and_adapters :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Type 4: { dup mul } -> t^2 clamped to [0, 1]
	ps_src := "{ dup mul }"
	f4_id := builder_add_stream(&b, "/FunctionType 4 /Domain [0 1] /Range [0 1]", transmute([]u8)ps_src)

	pages_id := builder_reserve_obj(&b)
	page_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 10 10] >>", pages_id))
	builder_set_obj(&b, pages_id, fmt.tprintf("<< /Type /Pages /Count 1 /Kids [%d 0 R] >>", page_id))
	root_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", pages_id))
	data := builder_finish(&b, root_id)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fn4, e4 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f4_id), gen = 0})
	testing.expect_value(t, e4, engine.Function_Error.None)
	defer if fn4 != nil {
		engine.pdf_function_destroy(fn4)
		free(fn4)
	}

	sh_fn, sh_ctx := engine.pdf_function_as_shading_fn(fn4)
	tint_fn, tint_ctx := engine.pdf_function_as_tint_proc(fn4)
	tr_fn, tr_ctx := engine.pdf_function_as_transfer_proc(fn4)

	in_v := [1]f64{0.5}
	out_v := [1]f64{}
	testing.expect(t, sh_fn(in_v[:], out_v[:], sh_ctx), "shading adapter")
	testing.expect(t, math.abs(out_v[0] - 0.25) < 1e-6, "shading adapter val")

	out_v[0] = 0
	testing.expect(t, tint_fn(in_v[:], out_v[:], tint_ctx), "tint adapter")
	testing.expect(t, math.abs(out_v[0] - 0.25) < 1e-6, "tint adapter val")

	tr_res := tr_fn(0.5, tr_ctx)
	testing.expect(t, math.abs(tr_res - 0.25) < 1e-6, "transfer adapter val")
}

@(test)
test_ps4_parallel_shading_band_race_free_and_deterministic :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1-in -> 3-out PS4 function for Axial shading
	ps_rgb_src := "{ dup 1 exch sub 0.25 }"
	f_rgb_id := builder_add_stream(&b, "/FunctionType 4 /Domain [0 1] /Range [0 1 0 1 0 1]", transmute([]u8)ps_rgb_src)

	// Multi_Fn_Ctx: array of 3 Type 4 PS functions
	ps_r := "{ dup mul }"
	ps_g := "{ 1 exch sub }"
	ps_b := "{ pop 0.75 }"
	fr_id := builder_add_stream(&b, "/FunctionType 4 /Domain [0 1] /Range [0 1]", transmute([]u8)ps_r)
	fg_id := builder_add_stream(&b, "/FunctionType 4 /Domain [0 1] /Range [0 1]", transmute([]u8)ps_g)
	fb_id := builder_add_stream(&b, "/FunctionType 4 /Domain [0 1] /Range [0 1]", transmute([]u8)ps_b)

	// 2-in -> 3-out PS4 FunctionType 1 shading
	ps_t1 := "{ 2 copy mul }"
	f_t1_id := builder_add_stream(&b, "/FunctionType 4 /Domain [0 1 0 1] /Range [0 1 0 1 0 1]", transmute([]u8)ps_t1)

	sh1_id := builder_add_obj(&b, fmt.tprintf("<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 256 0] /Function %d 0 R /Extend [true true] /BBox [0 0 256 128] >>", f_rgb_id))
	sh2_id := builder_add_obj(&b, fmt.tprintf("<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 128 256 256] /Function [%d 0 R %d 0 R %d 0 R] /Extend [true true] /BBox [0 128 256 256] >>", fr_id, fg_id, fb_id))
	sh3_id := builder_add_obj(&b, fmt.tprintf("<< /ShadingType 1 /ColorSpace /DeviceRGB /Domain [0 1 0 1] /Matrix [128 0 0 128 64 64] /Function %d 0 R /BBox [64 64 192 192] >>", f_t1_id))

	cs_str := "/Sh1 sh /Sh2 sh /Sh3 sh"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs_str)

	pages_id := builder_reserve_obj(&b)
	res_dict := fmt.tprintf("<< /Shading << /Sh1 %d 0 R /Sh2 %d 0 R /Sh3 %d 0 R >> >>", sh1_id, sh2_id, sh3_id)
	page_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 256 256] /Resources %s /Contents %d 0 R >>", pages_id, res_dict, cs_id))
	builder_set_obj(&b, pages_id, fmt.tprintf("<< /Type /Pages /Count 1 /Kids [%d 0 R] >>", page_id))
	root_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", pages_id))
	data := builder_finish(&b, root_id)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb1, fb8: raster.Framebuffer
	defer raster.framebuffer_destroy(&fb1)
	defer raster.framebuffer_destroy(&fb8)

	_, e1 := engine.render_page_index(&doc, 0, &fb1, engine.Page_Render_Options{
		width_px     = 256,
		height_px    = 256,
		band_height  = 8,
		thread_count = 1,
		clear_color  = {1, 1, 1, 1},
	})
	_, e8 := engine.render_page_index(&doc, 0, &fb8, engine.Page_Render_Options{
		width_px     = 256,
		height_px    = 256,
		band_height  = 8,
		thread_count = 8,
		clear_color  = {1, 1, 1, 1},
	})
	testing.expect_value(t, e1, engine.Engine_Error.None)
	testing.expect_value(t, e8, engine.Engine_Error.None)
	testing.expect(t, slice.equal(fb1.pixels, fb8.pixels), "1T vs 8T PS4 batch shading must be bit-identical")

	// Also stress concurrent scalar eval_pdf_function calls across 8 threads sharing one Type 4 Pdf_Function
	fn4, f4err := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(fr_id), gen = 0})
	testing.expect_value(t, f4err, engine.Function_Error.None)
	defer if fn4 != nil {
		engine.pdf_function_destroy(fn4)
		free(fn4)
	}

	Concurrent_Arg :: struct {
		fn: ^engine.Pdf_Function,
		ok: bool,
	}
	worker_fn :: proc(task: thread.Task) {
		arg := (^Concurrent_Arg)(task.data)
		ok := true
		for i in 0..<500 {
			x := f64(i % 100) / 100.0
			in_v := [1]f64{x}
			out_v := [1]f64{0}
			if !engine.eval_pdf_function(arg.fn, in_v[:], out_v[:]) || math.abs(out_v[0] - x * x) > 1e-9 {
				ok = false
				break
			}
		}
		arg.ok = ok
	}

	args: [8]Concurrent_Arg
	pool: thread.Pool
	thread.pool_init(&pool, context.allocator, 8)
	defer thread.pool_destroy(&pool)
	for i in 0..<8 {
		args[i].fn = fn4
		thread.pool_add_task(&pool, context.allocator, worker_fn, &args[i], i)
	}
	thread.pool_start(&pool)
	thread.pool_finish(&pool)
	for i in 0..<8 {
		testing.expect(t, args[i].ok, "concurrent eval_pdf_function on shared Type 4 Pdf_Function must be race-free")
	}
}
