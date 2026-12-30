package test_engine

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import engine "../../../src/engine"
import pdf "../../../src/pdf"
import raster "../../../src/raster"

@(test)
test_regression_cycles_jbig2_smask_mask_annot :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. Self-cyclic /JBIG2Globals stream (jbig2_ciclo)
	jb_id := builder_reserve_obj(&b)
	builder_set_stream(&b, jb_id, fmt.tprintf("/Filter /JBIG2Decode /DecodeParms << /JBIG2Globals %d 0 R >>", jb_id), []u8{0x00, 0x01})

	// 2. Mutual cyclic /SMask & /Mask images: ImgA -> /SMask ImgB -> /Mask ImgA
	img_a := builder_reserve_obj(&b)
	img_b := builder_reserve_obj(&b)
	builder_set_stream(&b, img_a, fmt.tprintf("/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray /SMask %d 0 R", img_b), []u8{128})
	builder_set_stream(&b, img_b, fmt.tprintf("/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray /Mask %d 0 R", img_a), []u8{200})

	// 3. Self-cyclic /AP /N Form annotation
	ap_cyc := builder_reserve_obj(&b)
	builder_set_stream(&b, ap_cyc, fmt.tprintf("/Subtype /Form /BBox [0 0 10 10] /Resources << /XObject << /Self %d 0 R >> >>", ap_cyc), transmute([]u8)string("/Self Do"))
	annot_cyc := builder_add_obj(&b, fmt.tprintf("<< /Type /Annot /Subtype /Square /Rect [0 0 20 20] /F 4 /AP << /N %d 0 R >> >>", ap_cyc))

	cs_id := builder_add_stream(&b, "", transmute([]u8)string("q 50 0 0 50 0 0 cm /ImgA Do Q"))
	data := build_single_page_pdf(
		&b,
		"[0 0 100 100]",
		fmt.tprintf("/XObject << /ImgA %d 0 R /ImgB %d 0 R >>", img_a, img_b),
		fmt.tprintf("%d 0 R", cs_id),
		fmt.tprintf("/Annots [%d 0 R]", annot_cyc),
	)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	// Decoding self-cyclic JBIG2 stream must terminate cleanly without stack overflow or leak
	ro_jb, rerr_jb := pdf.resolve_object(&doc, pdf.Obj_Ref{num = u32(jb_id), gen = 0}, context.temp_allocator)
	testing.expect_value(t, rerr_jb, pdf.Error.None)
	defer pdf.free_object(&ro_jb, context.temp_allocator)
	if stm_jb, is_s := ro_jb.(pdf.Stream_Ref); is_s {
		out_jb, ok_jb := engine.decode_pdf_stream_via_codec(&doc, stm_jb, pdf.Obj_Ref{num = u32(jb_id), gen = 0}, 4096)
		testing.expect(t, !ok_jb && out_jb == nil, "cyclic JBIG2Globals cleanly rejected")
	}

	// Rendering page with cyclic Image SMask/Mask & cyclic /AP annotation must succeed cleanly
	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 32
	opts.height_px = 32
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)
}

@(test)
test_regression_functions_dag_100_range_oob_and_nan :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. Mismatched /Range length on Type 2 and Type 3 -> rejected cleanly (.Invalid_Function)
	f2_bad := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /Range [0 1] /C0 [0 0 0] /C1 [1 1 1] /N 1 >>")
	f2_leaf := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [0 0] /C1 [1 1] /N 1 >>")
	f3_bad := builder_add_obj(&b, fmt.tprintf("<< /FunctionType 3 /Domain [0 1] /Range [0 1] /Functions [%d 0 R] /Bounds [] /Encode [0 1] >>", f2_leaf))

	// 2. Type 0 with normal /Encode [0 1], then inject IEEE Inf-delta encode [-1e308, 1e308] to prove 0 * Inf = NaN sanitization!
	f0_inf := builder_add_stream(&b, "/FunctionType 0 /Domain [0 1] /Range [0 1] /Size [2] /BitsPerSample 8 /Encode [0 1]", []u8{10, 200})

	// 3. 100-level diamond DAG (funciones_cien): f_0 -> [f_1, f_1] -> ... -> f_99 -> leaf Type 2
	prev_id := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >>")
	for _ in 0..<100 {
		prev_id = builder_add_obj(&b, fmt.tprintf("<< /FunctionType 3 /Domain [0 1] /Functions [%d 0 R %d 0 R] /Bounds [0.5] /Encode [0 1 0 1] >>", prev_id, prev_id))
	}

	pages_id := builder_reserve_obj(&b)
	page_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 10 10] >>", pages_id))
	builder_set_obj(&b, pages_id, fmt.tprintf("<< /Type /Pages /Count 1 /Kids [%d 0 R] >>", page_id))
	root_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", pages_id))
	data := builder_finish(&b, root_id)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	_, e2 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f2_bad), gen = 0})
	testing.expect_value(t, e2, engine.Function_Error.Invalid_Function)

	_, e3 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f3_bad), gen = 0})
	testing.expect_value(t, e3, engine.Function_Error.Invalid_Function)

	fn0, e0 := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(f0_inf), gen = 0})
	testing.expect_value(t, e0, engine.Function_Error.None)
	defer if fn0 != nil {
		engine.release_pdf_function_ref(fn0)
	}
	if fn0 != nil {
		x0 := [1]f64{0.0}
		y0 := [1]f64{}
		// Force exact e1 - e0 = +Inf so (0 - 0) * (+Inf) yields NaN before sanitization
		fn0.encode[0] = -1e308
		fn0.encode[1] = 1e308
		testing.expect(t, engine.eval_pdf_function(fn0, x0[:], y0[:]) && !math.is_nan(y0[0]), "0 * Inf sanitized cleanly")
	}

	dag_fn, edag := engine.parse_pdf_function(&doc, pdf.Obj_Ref{num = u32(prev_id), gen = 0})
	testing.expect_value(t, edag, engine.Function_Error.None)
	defer engine.release_pdf_function_ref(dag_fn)
	xd := [1]f64{0.5}
	yd := [1]f64{-1}
	testing.expect(t, engine.eval_pdf_function(dag_fn, xd[:], yd[:]) && !math.is_nan(yd[0]), "100-level DAG evaluated fast cleanly")
}

@(test)
test_regression_ancho_gigante_and_rayas_finas :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. ancho_gigante: Width=2^31-1, Height=2^31-1, tiny 6-byte raw payload -> instant safe reject!
	gig_raw := builder_add_stream(&b, "/Subtype /Image /Width 2147483647 /Height 2147483647 /BitsPerComponent 8 /ColorSpace /DeviceRGB", []u8{1, 2, 3, 4, 5, 6})
	// 2. ancho_gigante_flate: Width=2^31-1, Height=2^31-1, 6-byte Flate payload -> instant safe reject!
	fl_tiny := zlib_store_compress([]u8{1, 2, 3, 4, 5, 6})
	defer delete(fl_tiny)
	gig_fl := builder_add_stream(&b, "/Subtype /Image /Width 2147483647 /Height 2147483647 /BitsPerComponent 8 /ColorSpace /DeviceRGB /Filter /FlateDecode", fl_tiny)

	// 3. rayas_finas: 1001 x 64000 1-bit Flate image (8.064 MiB uncompressed) invoked 33 times!
	// Pixel value 0xFF (white/1 in Gray) everywhere -> rendered cleanly 33x at ~2x projected FB resolution without 67.6GB OOM!
	raw_1bit := make([]u8, 126 * 64000)
	for &byte_v in raw_1bit { byte_v = 0xFF }
	comp_rayas := zlib_store_compress(raw_1bit)
	delete(raw_1bit)
	defer delete(comp_rayas)
	rayas_id := builder_add_stream(&b, "/Subtype /Image /Width 1001 /Height 64000 /BitsPerComponent 1 /ColorSpace /DeviceGray /Filter /FlateDecode", comp_rayas)

	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "0 0 0 rg 0 0 100 100 re f q 50 0 0 50 0 0 cm /GigR Do Q q 50 0 0 50 0 0 cm /GigF Do Q ")
	for _ in 0..<33 {
		strings.write_string(&sb, "q 100 0 0 100 0 0 cm /Rayas Do Q ")
	}
	cs_id := builder_add_stream(&b, "", transmute([]u8)strings.to_string(sb))

	res := fmt.tprintf("/XObject << /GigR %d 0 R /GigF %d 0 R /Rayas %d 0 R >>", gig_raw, gig_fl, rayas_id)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	px := px_rgba(&fb, 32, 32)
	testing.expect(t, px[0] >= 250 && px[1] >= 250 && px[2] >= 250, "rayas_finas 1001x64000 x33 rendered white cleanly without OOM")
}

@(test)
test_regression_en_linea_ei_streaming_and_inline_array_cs :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Build a Flate payload containing 40,000+ `" EI "` byte sequences!
	// Uncompressed RGB 128 x 128 filled with repeating 0x20, 'E', 'I', 0x20 -> wraps via zlib-stored DEFLATE so compressed stream LITERALLY contains ~12,000 `" EI "` patterns!
	raw_rgb := make([]u8, 128 * 128 * 3)
	defer delete(raw_rgb)
	pat := [4]u8{' ', 'E', 'I', ' '}
	for i in 0..<len(raw_rgb) {
		raw_rgb[i] = pat[i & 3]
	}
	comp_ei := zlib_store_compress(raw_rgb)
	defer delete(comp_ei)

	cs := make([dynamic]u8, 0, len(comp_ei) + 256)
	defer delete(cs)
	append(&cs, ..transmute([]u8)string("q 50 0 0 100 0 0 cm BI /W 128 /H 128 /BPC 8 /CS /RGB /F /Fl ID "))
	append(&cs, ..comp_ei)
	// Also immediately draw an uncompressed inline image using Array /ColorSpace [/I /RGB 1 <000000 00FF00>] -> index 1 green!
	append(&cs, ..transmute([]u8)string(" EI Q q 50 0 0 100 50 0 cm BI /W 1 /H 1 /BPC 8 /CS [/I /RGB 1 <00000000FF00>] ID "))
	append(&cs, 1)
	append(&cs, ..transmute([]u8)string(" EI Q"))

	cs_id := builder_add_stream(&b, "", cs[:])
	data := build_single_page_pdf(&b, "[0 0 100 100]", "", fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Right half must be bright green from Array [/Indexed ...] inline image AFTER the 12,000-EI Flate inline image!
	right := px_rgba(&fb, 48, 32)
	testing.expect(t, right[1] >= 250 && right[0] <= 5 && right[2] <= 5, "en_linea_ei streaming + Array /CS inline image succeeded cleanly")
}

@(test)
test_regression_caches_patterns_quadtree_and_alpha0 :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1. 100 Tiling Patterns each invoking a Form XObject (patrones_formularios: would hit depth 64 before fix!)
	inner_form := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 10 10]", transmute([]u8)string("0 0 10 10 re f"))
	pat_res_sb: strings.Builder
	strings.builder_init(&pat_res_sb)
	defer strings.builder_destroy(&pat_res_sb)
	for p_idx in 0..<100 {
		pid := builder_add_stream(
			&b,
			fmt.tprintf("/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 10 10] /XStep 10 /YStep 10 /Resources << /XObject << /F %d 0 R >> >>", inner_form),
			transmute([]u8)string("0 0 1 rg /F Do"),
		)
		strings.write_string(&pat_res_sb, fmt.tprintf("/P%d %d 0 R ", p_idx, pid))
	}

	// 2. 1000-entry XObject dictionary + blank Flate Form invoked 1000x (form_blancos_flate + recursos_repetidos)
	blank_fl := zlib_store_compress(transmute([]u8)string("   \n  % comment\n  "))
	defer delete(blank_fl)
	blank_form := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 10 10] /Filter /FlateDecode", blank_fl)
	xo_sb: strings.Builder
	strings.builder_init(&xo_sb)
	defer strings.builder_destroy(&xo_sb)
	for k in 0..<1000 {
		strings.write_string(&xo_sb, fmt.tprintf("/X%d %d 0 R ", k, blank_form))
	}

	// 3. Quadtree Forms 16 levels deep (forms_cuartos: 4^16 theoretical calls bounded cleanly!)
	q_leaf := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 1 1]", transmute([]u8)string("0 0 1 1 re f"))
	q_prev := q_leaf
	for _ in 0..<15 {
		q_cur := builder_add_stream(
			&b,
			fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /Resources << /XObject << /Q %d 0 R >> >>", q_prev),
			transmute([]u8)string("q /Q Do /Q Do /Q Do /Q Do Q"),
		)
		q_prev = q_cur
	}

	// 4. Indirect ExtGState dash array /D [[5 0 R 6 0 R] 7 0 R] + 0 ca Shading check
	d_on := builder_add_obj(&b, "2")
	d_off := builder_add_obj(&b, "2")
	d_ph := builder_add_obj(&b, "0")
	gs_ind := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /D [[%d 0 R %d 0 R] %d 0 R] /ca 0.0 >>", d_on, d_off, d_ph))
	sh_zero := builder_add_obj(&b, "<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 100 0] /Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [1 0 0] /N 1 >> /Extend [true true] >>")

	// 5. OCMD indirect chain (ocmd_cadena) + 500 OCGs in catalog
	oc_on := builder_add_obj(&b, "<< /Type /OCG /Name (On) >>")
	oc_off := builder_add_obj(&b, "<< /Type /OCG /Name (Off) >>")
	ocmd_inner := builder_add_obj(&b, fmt.tprintf("<< /Type /OCMD /OCGs %d 0 R >>", oc_off))
	ocmd_outer := builder_add_obj(&b, fmt.tprintf("<< /Type /OCMD /P /AllOff /OCGs %d 0 R >>", ocmd_inner)) // AllOff(false) = true!

	// Paint white bg, then draw patterns P0..P99 on left (last P99 paints blue!), run blank_form 500x, run quadtree, draw 0-ca Shading (must NOT paint red!)
	cs_sb: strings.Builder
	strings.builder_init(&cs_sb)
	defer strings.builder_destroy(&cs_sb)
	strings.write_string(&cs_sb, "1 1 1 rg 0 0 100 100 re f ")
	for p_idx in 0..<100 {
		strings.write_string(&cs_sb, fmt.tprintf("/Pattern cs /P%d scn 0 0 50 100 re f ", p_idx))
	}
	for k in 0..<500 {
		strings.write_string(&cs_sb, fmt.tprintf("/X%d Do ", k))
	}
	// Run quadtree bounded + 0 ca Shading over right half [50..100, 0..100] (must remain WHITE!) + OCMD chain green square at [60..90, 20..80]
	strings.write_string(&cs_sb, "q 0.01 0 0 0.01 0 0 cm /QuadRoot Do Q ")
	strings.write_string(&cs_sb, "q /GSInd gs /Sh0 sh Q ")
	strings.write_string(&cs_sb, "/OC /ChainOC BDC 0 1 0 rg 60 20 30 60 re f EMC")

	cs_id := builder_add_stream(&b, "", transmute([]u8)strings.to_string(cs_sb))
	res := fmt.tprintf(
		"/Pattern << %s >> /XObject << /QuadRoot %d 0 R %s >> /ExtGState << /GSInd %d 0 R >> /Shading << /Sh0 %d 0 R >> /Properties << /ChainOC %d 0 R >>",
		strings.to_string(pat_res_sb), q_prev, strings.to_string(xo_sb), gs_ind, sh_zero, ocmd_outer,
	)
	cat_extra := fmt.tprintf("/OCProperties << /OCGs [%d 0 R %d 0 R] /D << /BaseState /ON /OFF [%d 0 R] >> >>", oc_on, oc_off, oc_off)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id), "", cat_extra)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	// Hostile huge UserUnit -> compute_page_dimensions must return ok = false cleanly
	page0, perr := pdf.get_page(&doc, 0)
	testing.expect_value(t, perr, pdf.Error.None)
	defer pdf.free_page_info(&page0)

	b_inf: Test_Pdf_Builder
	builder_init(&b_inf)
	defer builder_destroy(&b_inf)
	inf_data := build_single_page_pdf(&b_inf, "[0 0 100 100]", "", fmt.tprintf("%d 0 R", builder_add_stream(&b_inf, "", []u8{})))
	defer delete(inf_data)
	doc_inf, e_inf := pdf.open_bytes(inf_data)
	testing.expect_value(t, e_inf, pdf.Error.None)
	defer pdf.close(&doc_inf)
	p_inf, pi_err := pdf.get_page(&doc_inf, 0)
	testing.expect_value(t, pi_err, pdf.Error.None)
	defer pdf.free_page_info(&p_inf)
	p_inf.crop_box = {-1e308, -1e308, 1e308, 1e308}
	p_inf.has_explicit_crop_box = true
	_, ok_inf := engine.compute_page_dimensions(&p_inf, engine.DEFAULT_RENDER_OPTIONS)
	testing.expect(t, !ok_inf, "Huge overflowing CropBox (w_pt = +Inf) rejects infinite dimensions")
	p_inf.crop_box = {0, 0, 1e-308, 1e-308}
	_, ok_tiny := engine.compute_page_dimensions(&p_inf, engine.DEFAULT_RENDER_OPTIONS)
	testing.expect(t, !ok_tiny, "Subnormal tiny CropBox (sx = +Inf) rejects infinite scale")

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	_, rerr := engine.render_page(&doc, &page0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Pattern #99 on left half -> solid blue! (Would be white if pattern #3 hit depth limit 64!)
	left := px_rgba(&fb, 16, 32)
	testing.expect(t, left[2] >= 250 && left[0] <= 5 && left[1] <= 5, "All 100 patterns (including #99) rendered blue")

	// Corner of right half (x=95 PDF -> fb x=60, y=5 PDF -> fb y=60): 0-ca Shading did NOT paint red -> stays white!
	corner := px_rgba(&fb, 60, 60)
	testing.expect(t, corner[0] >= 250 && corner[1] >= 250 && corner[2] >= 250, "0-alpha Shading stayed invisible")

	// OCMD chain center (PDF 75,50 -> fb x=48, y=32): AllOff(AllOff=false) -> visible green!
	ocmd_px := px_rgba(&fb, 48, 32)
	testing.expect(t, ocmd_px[1] >= 250 && ocmd_px[0] <= 5 && ocmd_px[2] <= 5, "OCMD indirect chain AllOff rendered green")
}

@(test)
test_regression_imagemask_with_pattern_and_outer_smask :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// ImageMask 1x1 bit0=0 (opaque inside mask), painted using a red Colored Tiling Pattern + outer Luminosity SMask (0.5)!
	im_id := builder_add_stream(&b, "/Subtype /Image /ImageMask true /Width 1 /Height 1 /BitsPerComponent 1", []u8{0x00})
	pat_id := builder_add_stream(&b, "/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 20 20] /XStep 20 /YStep 20", transmute([]u8)string("1 0 0 rg 0 0 20 20 re f"))
	sm_form := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 100 100]", transmute([]u8)string("0.5 g 0 0 100 100 re f"))
	gs_sm := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /Type /Mask /S /Luminosity /G %d 0 R >> >>", sm_form))

	cs := "0 0 0 rg 0 0 100 100 re f q /GS_SM gs /Pattern cs /Pat1 scn 100 0 0 100 0 0 cm /IM Do Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	res := fmt.tprintf("/XObject << /IM %d 0 R >> /Pattern << /Pat1 %d 0 R >> /ExtGState << /GS_SM %d 0 R >>", im_id, pat_id, gs_sm)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 32
	opts.height_px = 32
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	px := px_rgba(&fb, 16, 16)
	testing.expect(t, px[0] >= 110 && px[0] <= 145 && px[1] <= 5 && px[2] <= 5, "ImageMask + Pattern + outer Luminosity SMask 0.5 composited cleanly")
}

@(test)
test_regression_nested_smask_ramas :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Nested SMask PDF (smask_ramas):
	// Inner SMask: Alpha 0.5
	inner_form := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 100 100]", transmute([]u8)string("/GS_Alpha gs 0 0 100 100 re f"))
	gs_alpha := builder_add_obj(&b, "<< /Type /ExtGState /ca 0.5 >>")
	gs_inner := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /Type /Mask /S /Alpha /G %d 0 R >> >>", inner_form))

	// Outer SMask Form uses gs_inner (0.5 alpha) and paints white (1.0 lum) with /ca 0.5 -> outer mask lum = 0.25!
	outer_form := builder_add_stream(
		&b,
		fmt.tprintf("/Subtype /Form /BBox [0 0 100 100] /Resources << /ExtGState << /GS_Inner %d 0 R /GS_Alpha %d 0 R >> >>", gs_inner, gs_alpha),
		transmute([]u8)string("q /GS_Inner gs /GS_Alpha gs 1 1 1 rg 0 0 100 100 re f Q"),
	)
	gs_outer := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /Type /Mask /S /Luminosity /G %d 0 R >> >>", outer_form))

	cs := "0 0 0 rg 0 0 100 100 re f q /GS_Outer gs 1 0 0 rg 0 0 100 100 re f Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)
	res := fmt.tprintf("/ExtGState << /GS_Outer %d 0 R /GS_Alpha %d 0 R >>", gs_outer, gs_alpha)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id))
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 32
	opts.height_px = 32
	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	px := px_rgba(&fb, 16, 16)
	testing.expect(t, px[0] >= 55 && px[0] <= 75 && px[1] <= 5 && px[2] <= 5, "Nested SMask (smask_ramas) modulated red to ~25%")
}
