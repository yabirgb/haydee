package test_engine

import "core:fmt"
import "core:strings"
import "core:testing"
import common "../../../src/common"
import engine "../../../src/engine"
import ir "../../../src/ir"
import pdf "../../../src/pdf"
import raster "../../../src/raster"

px_rgba :: proc(fb: ^raster.Framebuffer, x, y: int) -> [4]u8 {
	off := y * fb.stride + x * 4
	return {fb.pixels[off], fb.pixels[off + 1], fb.pixels[off + 2], fb.pixels[off + 3]}
}

@(test)
test_stream_contents_concat_and_1500_streams :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 1) contenidos_pegados: split numbers without trailing whitespace across streams ("1" + "0 0 rg" must NOT become "10 0 rg")
	s1 := builder_add_stream(&b, "", transmute([]u8)string("1"))
	s2 := builder_add_stream(&b, "", transmute([]u8)string("0 0 rg 0 0 100 100 re f"))

	data1 := build_single_page_pdf(&b, "[0 0 100 100]", "", fmt.tprintf("[%d 0 R %d 0 R]", s1, s2))
	defer delete(data1)

	doc1, e1 := pdf.open_bytes(data1)
	testing.expect_value(t, e1, pdf.Error.None)
	defer pdf.close(&doc1)

	fb1: raster.Framebuffer
	opts1 := engine.DEFAULT_RENDER_OPTIONS
	opts1.width_px = 32
	opts1.height_px = 32
	_, re1 := engine.render_page_index(&doc1, 0, &fb1, opts1)
	testing.expect_value(t, re1, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb1)

	c1 := px_rgba(&fb1, 16, 16)
	testing.expect(t, c1[0] >= 250 && c1[1] <= 5 && c1[2] <= 5, "concatenated stream tokens separated cleanly into solid red")

	// 2) 1500 chained content streams
	b2: Test_Pdf_Builder
	builder_init(&b2)
	defer builder_destroy(&b2)

	arr_sb: strings.Builder
	strings.builder_init(&arr_sb)
	defer strings.builder_destroy(&arr_sb)
	strings.write_string(&arr_sb, "[")
	nop_s := builder_add_stream(&b2, "", transmute([]u8)string("q Q\n"))
	for _ in 0..<1499 {
		strings.write_string(&arr_sb, fmt.tprintf("%d 0 R ", nop_s))
	}
	paint_s := builder_add_stream(&b2, "", transmute([]u8)string("0 1 0 rg 0 0 100 100 re f"))
	strings.write_string(&arr_sb, fmt.tprintf("%d 0 R]", paint_s))

	data2 := build_single_page_pdf(&b2, "[0 0 100 100]", "", strings.to_string(arr_sb))
	defer delete(data2)

	doc2, e2 := pdf.open_bytes(data2)
	testing.expect_value(t, e2, pdf.Error.None)
	defer pdf.close(&doc2)

	fb2: raster.Framebuffer
	opts2 := engine.DEFAULT_RENDER_OPTIONS
	opts2.width_px = 32
	opts2.height_px = 32
	_, re2 := engine.render_page_index(&doc2, 0, &fb2, opts2)
	testing.expect_value(t, re2, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb2)

	c2 := px_rgba(&fb2, 16, 16)
	testing.expect(t, c2[1] >= 250 && c2[0] <= 5 && c2[2] <= 5, "1500-stream content array renders green cleanly")
}

@(test)
test_inline_images_ei_inside_pixels_and_flate_detras :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Inline RGB 2x2 uncompressed whose raw bytes embed literal " EI " inside pixel values, PLUS FlateDecode inline image followed by high bytes
	fl_rgb := [12]u8{
		0, 255, 0,   0, 255, 0,
		0, 255, 0,   0, 255, 0,
	}
	fl_comp := zlib_store_compress(fl_rgb[:])
	defer delete(fl_comp)

	// Build content stream containing both inline images:
	// First at bottom-left [0..50, 0..50]: 2x2 RGB raw with byte pattern 0x20,'E','I',0x20 -> R=32,G=69,B=73,R=32
	// Second at top-right [50..100, 50..100]: FlateDecode 2x2 bright green, followed by EI and normal operators!
	cs_bytes := make([dynamic]u8, 0, 256)
	defer delete(cs_bytes)

	part1 := "q 50 0 0 50 0 0 cm BI /W 2 /H 2 /BPC 8 /CS /RGB ID "
	append(&cs_bytes, ..transmute([]u8)part1)
	raw_px := [12]u8{
		0x20, 'E', 'I', 0x20, 'E', 'I',
		255, 0, 0,      255, 0, 0,
	}
	append(&cs_bytes, ..raw_px[:])
	part2 := " EI Q q 50 0 0 50 50 50 cm BI /W 2 /H 2 /BPC 8 /CS /RGB /F /Fl ID "
	append(&cs_bytes, ..transmute([]u8)part2)
	append(&cs_bytes, ..fl_comp)
	part3 := " EI Q BX /FakeOp 1 2 3 EX"
	append(&cs_bytes, ..transmute([]u8)part3)

	cs_id := builder_add_stream(&b, "", cs_bytes[:])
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

	// Top-right [50..100, 50..100] in PDF space -> top-right in FB (y ~ 16, x ~ 48) should be bright green
	tr := px_rgba(&fb, 48, 16)
	testing.expect(t, tr[1] >= 250 && tr[0] <= 5 && tr[2] <= 5, "Flate inline image rendered bright green")

	// Bottom-left [0..50, 0..50] bottom row -> image top-left / bottom-left: y=0 in FB is y=100 in PDF; PDF y=12 (bottom) is FB y=56
	bl_bot := px_rgba(&fb, 16, 56)
	testing.expect(t, bl_bot[0] >= 250 && bl_bot[1] <= 5 && bl_bot[2] <= 5, "Uncompressed inline image survived embedded ' EI ' bytes")
}

@(test)
test_separation_shading_form_and_smask_rules :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Tint transform for Separation /MyRed: t -> [1, 0, 0] scaled by t -> [t, 0, 0]? No, C0=[0,0,0], C1=[1,0,0]
	tint_id := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /Range [0 1 0 1 0 1] /C0 [0 0 0] /C1 [1 0 0] /N 1 >>")

	// Axial Shading Type 2 across [0..100]: green (0,1,0) -> blue (0,0,1)
	sh_fn := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [0 1 0] /C1 [0 0 1] /N 1 >>")
	sh_id := builder_add_obj(&b, fmt.tprintf("<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 100 0] /Function %d 0 R /Extend [true true] >>", sh_fn))

	// Form XObject with isolated Transparency Group + inherited Resource (/S1) + BBox
	form_id := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 50 50] /Group << /S /Transparency /I true >>", transmute([]u8)string("0 0 50 50 re f"))

	// Self-referencing cyclic Form XObject guard test
	cyc_form := builder_reserve_obj(&b)
	builder_set_stream(&b, cyc_form, fmt.tprintf("/Subtype /Form /BBox [0 0 10 10] /Resources << /XObject << /Self %d 0 R >> >>", cyc_form), transmute([]u8)string("/Self Do"))

	// Image with BOTH /Mask [0 255 0 255 0 255] AND /SMask (full opaque 255): smask_manda -> /SMask wins!
	smask_id := builder_add_stream(&b, "/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray", []u8{255})
	img_smask_id := builder_add_stream(&b, fmt.tprintf("/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceRGB /Mask [0 255 0 255 0 255] /SMask %d 0 R", smask_id), []u8{255, 0, 0})

	// Premultiplied white matte RGB image + /SMask (0.5 alpha) + /Matte [1 1 1] -> premultiplied [1, 0.5, 0.5] -> unpremultiplied pure red [1, 0, 0] at 50% alpha over white -> wait over BLACK backdrop (0,0,0), 50% alpha pure red gives ~(128, 0, 0) instead of (255, 128, 128)!
	matte_sm := builder_add_stream(&b, "/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray /Matte [1 1 1]", []u8{128})
	matte_img := builder_add_stream(&b, fmt.tprintf("/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceRGB /SMask %d 0 R", matte_sm), []u8{255, 128, 128})

	// Page content:
	// 1. Clear black background [0..100, 0..100]
	// 2. Left-bottom [0..50, 0..50]: Separation /MyRed via Form XObject
	// 3. Top-right [50..100, 50..100]: /Mask+/SMask test (smask_manda -> pure red)
	// 4. Bottom-right [50..100, 0..50]: Matte un-premultiplied image over black backdrop -> G and B stay ~0, R ~ 128!
	// 5. Left-top [0..50, 50..100]: Clip + /Sh2 Shading gradient + call cyclic Form XObject cleanly without hang
	cs := "0 0 0 rg 0 0 100 100 re f " +
		"/MySep cs 1 scn /F1 Do " +
		"q 50 0 0 50 50 50 cm /ImgSM Do Q " +
		"q 50 0 0 50 50 0 cm /ImgMatte Do Q " +
		"q 0 50 50 50 re W n /Sh2 sh /CycForm Do Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf(
		"/ColorSpace << /MySep [/Separation /RedTint /DeviceRGB %d 0 R] >> /Shading << /Sh2 %d 0 R >> /XObject << /F1 %d 0 R /CycForm %d 0 R /ImgSM %d 0 R /ImgMatte %d 0 R >>",
		tint_id, sh_id, form_id, cyc_form, img_smask_id, matte_img,
	)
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

	// Bottom-left: Form XObject with Separation /MyRed -> solid red
	bl := px_rgba(&fb, 16, 48)
	testing.expect(t, bl[0] >= 250 && bl[1] <= 5 && bl[2] <= 5, "Form XObject + Separation renders red")

	// Top-right: /SMask beats /Mask -> solid red (NOT masked out to black!)
	tr := px_rgba(&fb, 48, 16)
	testing.expect(t, tr[0] >= 250 && tr[1] <= 5 && tr[2] <= 5, "SMask overrides color-key Mask")

	// Bottom-right: Matte [1 1 1] un-premultiplies white halo out -> R ~ 128, G <= 10, B <= 10
	br := px_rgba(&fb, 48, 48)
	testing.expect(t, br[0] >= 110 && br[0] <= 145 && br[1] <= 15 && br[2] <= 15, "Matte un-premultiplication removes white halo")

	// Top-left: Shading green->blue left-to-right at x~16 -> green/teal
	tl := px_rgba(&fb, 16, 16)
	testing.expect(t, tl[1] > 100 && tl[0] <= 5, "Shading Type 2 clipped to top-left")
}

@(test)
test_giant_image_streaming_and_indexed_imagemask :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// 4400 x 1300 RGB image = 17,160,000 bytes > 16 MiB IMAGE_STREAM_THRESHOLD!
	// Uses PNG Predictor 15 (Up/None) + stored zlib so it builds/streams in milliseconds with O(row_bytes) RAM!
	raw_pred := build_predictor_up_constant_rgb(4400, 1300, 0, 0, 255)
	comp_giant := zlib_store_compress(raw_pred)
	delete(raw_pred)
	defer delete(comp_giant)

	giant_id := builder_add_stream(
		&b,
		"/Subtype /Image /Width 4400 /Height 1300 /BitsPerComponent 8 /ColorSpace /DeviceRGB /Filter /FlateDecode /DecodeParms << /Predictor 15 /Colors 3 /BitsPerComponent 8 /Columns 4400 >>",
		comp_giant,
	)

	// Indexed 1x1 8-bit image: palette index 1 -> magenta (255, 0, 255)
	pal_id := builder_add_stream(&b, "", []u8{0, 0, 0, 255, 0, 255})
	idx_img := builder_add_stream(&b, fmt.tprintf("/Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace [/Indexed /DeviceRGB 1 %d 0 R]", pal_id), []u8{1})

	cs := "q 50 0 0 100 0 0 cm /Giant Do Q q 50 0 0 100 50 0 cm /Idx Do Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/XObject << /Giant %d 0 R /Idx %d 0 R >>", giant_id, idx_img)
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

	left := px_rgba(&fb, 16, 32)
	testing.expect(t, left[2] >= 250 && left[0] <= 5 && left[1] <= 5, "Giant >16MiB Predictor 15 image streamed cleanly to blue")

	right := px_rgba(&fb, 48, 32)
	testing.expect(t, right[0] >= 250 && right[1] <= 5 && right[2] >= 250, "Indexed 1x1 image decoded magenta")
}

@(test)
test_ocg_ocmd_ve_annotations_and_ir_ledger :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	ocg_on := builder_add_obj(&b, "<< /Type /OCG /Name (LayerOn) >>")
	ocg_off := builder_add_obj(&b, "<< /Type /OCG /Name (LayerOff) >>")
	// OCMD with /VE [/Not [/And ocg_on ocg_off]] -> And(true, false) = false -> Not = true!
	ocmd_ve := builder_add_obj(&b, fmt.tprintf("<< /Type /OCMD /VE [/Not [/And %d 0 R %d 0 R]] >>", ocg_on, ocg_off))

	// Page clears white backdrop (default), draws red on OFF layer (must stay invisible!), then green on VE layer (visible!)
	cs := "/OC /OffLayer BDC 1 0 0 rg 0 0 100 100 re f EMC " +
		"/OC /VeLayer BDC 0 1 0 rg 0 0 50 100 re f EMC"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	// Annotation on right half [50..100, 0..100]: visible blue /AP /N, plus hidden /F 2 annotation with yellow (skipped!)
	ap_vis := builder_add_stream(&b, "/Subtype /Form /BBox [50 0 100 100]", transmute([]u8)string("0 0 1 rg 50 0 50 100 re f"))
	ap_hid := builder_add_stream(&b, "/Subtype /Form /BBox [50 0 100 100]", transmute([]u8)string("1 1 0 rg 50 0 50 100 re f"))
	ann_vis := builder_add_obj(&b, fmt.tprintf("<< /Type /Annot /Subtype /Square /Rect [50 0 100 100] /F 4 /AP << /N %d 0 R >> >>", ap_vis))
	ann_hid := builder_add_obj(&b, fmt.tprintf("<< /Type /Annot /Subtype /Square /Rect [50 0 100 100] /F 2 /AP << /N %d 0 R >> >>", ap_hid))

	cat_extra := fmt.tprintf("/OCProperties << /OCGs [%d 0 R %d 0 R] /D << /BaseState /ON /OFF [%d 0 R] >> >>", ocg_on, ocg_off, ocg_off)
	page_extra := fmt.tprintf("/Annots [%d 0 R %d 0 R]", ann_vis, ann_hid)
	res := fmt.tprintf("/Properties << /OffLayer %d 0 R /VeLayer %d 0 R >>", ocg_off, ocmd_ve)
	data := build_single_page_pdf(&b, "[0 0 100 100]", res, fmt.tprintf("%d 0 R", cs_id), page_extra, cat_extra)
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	ir_arena: common.Page_IR_Arena
	testing.expect_value(t, common.page_ir_arena_init(&ir_arena), nil)
	defer common.page_ir_arena_destroy(&ir_arena)

	ledger: ir.Display_Ledger
	testing.expect_value(t, ir.ledger_init(&ledger, &ir_arena, common.Rect{0, 0, 64, 64}, 32), ir.IR_Error.None)

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 64
	opts.height_px = 64
	opts.ledger = &ledger

	_, rerr := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// Left half: VE layer visible -> bright green
	left := px_rgba(&fb, 16, 32)
	testing.expect(t, left[1] >= 250 && left[0] <= 5 && left[2] <= 5, "OCMD /VE layer visible -> green")

	// Right half: visible /AP /N blue rendered, /F 2 yellow skipped
	right := px_rgba(&fb, 48, 32)
	testing.expect(t, right[2] >= 250 && right[0] <= 5 && right[1] <= 5, "Visible /AP /N blue rendered and Hidden /F 2 skipped")

	// IR Ledger recorded both the VE path and the annotation /AP path (NOT the hidden OCG or hidden annotation)
	testing.expect(t, ledger.prim_count == 2, "IR Display_Ledger recorded 2 visible primitives")
}

@(test)
test_multistream_comment_at_chunk_boundary :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Stream 1 ends with a comment terminated by '\n' at the exact end of the buffer.
	// Stream 2 starts with the first line that paints the entire page red.
	// Previously, csr_skip_ws_and_comments saw pos >= lim after consuming '\n' and
	// entered the slow path, eating the entire first line of stream 2.
	s1 := "1 0 0 rg %comment_ending_at_eof\n"
	s2 := "0 0 100 100 re f\n"
	s1_id := builder_add_stream(&b, "", transmute([]u8)s1)
	s2_id := builder_add_stream(&b, "", transmute([]u8)s2)

	data := build_single_page_pdf(&b, "[0 0 100 100]", "", fmt.tprintf("[%d 0 R %d 0 R]", s1_id, s2_id))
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
	testing.expect(t, px[0] >= 250 && px[1] <= 5 && px[2] <= 5, "Line after comment at stream boundary must not be skipped")
}

@(test)
test_dot_run_order_and_fallback :: proc(t: ^testing.T) {
	// Leading plus signs force the regular numeric parser on the second pass.
	frames: [2]raster.Framebuffer
	defer for &fb in frames { raster.framebuffer_destroy(&fb) }
	for &fb, i in frames {
		b: Test_Pdf_Builder
		builder_init(&b)
		defer builder_destroy(&b)
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "1 J .7 w 1 0 0 RG\n")
		for k in 0..<14000 {
			if k == 5500 {
				strings.write_string(&sb, "% 0 0 m 0 0 l S\n0 0 1 RG 3 3 m 40 40 l S\n")
			}
			if i != 0 { strings.write_string(&sb, "+") }
			strings.write_string(&sb, "25 25 m 25 25.0 l S\n")
		}
		strings.write_string(&sb, "0 1 0 rg 5 5 10 10 re f")
		id := builder_add_stream(&b, "", transmute([]u8)strings.to_string(sb))
		data := build_single_page_pdf(&b, "[0 0 50 50]", "", fmt.tprintf("%d 0 R", id))
		defer delete(data)
		doc, err := pdf.open_bytes(data)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		opts := engine.DEFAULT_RENDER_OPTIONS
		opts.width_px, opts.height_px = 50, 50
		_, re := engine.render_page_index(&doc, 0, &fb, opts)
		testing.expect_value(t, re, engine.Engine_Error.None)
	}
	testing.expect(t, string(frames[0].pixels) == string(frames[1].pixels))
	testing.expect_value(t, px_rgba(&frames[0], 10, 40), [4]u8{0, 255, 0, 255})
}

@(test)
test_repeated_scoped_fills_preserve_clip_and_color :: proc(t: ^testing.T) {
	reference: [32*32*4]u8
	for pass in 0..<8 {
		variation := pass%4
		b: Test_Pdf_Builder
		builder_init(&b)
		defer builder_destroy(&b)
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		for i in 0..<12 {
			clip := "0 0 16 32" if variation == 1 && i == 11 else "0 0 32 32"
			color := "0 0 1" if (variation == 1 || variation == 2) && i == 11 else "1 0 0"
			// An explicit close on one copy forces the general path without changing the fill.
			close := "h" if variation == 3 && i == 11 else ""
			strings.write_string(&sb, fmt.tprintf("q %s re W n %s rg 0 0 m 0 32 32 32 32 0 c %s f Q\n", clip, color, close))
		}
		id := builder_add_stream(&b, "", transmute([]u8)strings.to_string(sb))
		data := build_single_page_pdf(&b, "[0 0 32 32]", "", fmt.tprintf("%d 0 R", id))
		defer delete(data)
		doc, oe := pdf.open_bytes(data)
		testing.expect_value(t, oe, pdf.Error.None)
		defer pdf.close(&doc)
		fb: raster.Framebuffer
		opts := engine.DEFAULT_RENDER_OPTIONS
		opts.width_px, opts.height_px = 32, 32
		if pass >= 4 { opts.clear_color.a = 0 } // exercise the floating-point surface
		_, err := engine.render_page_index(&doc, 0, &fb, opts)
		testing.expect_value(t, err, engine.Engine_Error.None)
		defer raster.framebuffer_destroy(&fb)
		if variation == 0 { copy(reference[:], fb.pixels) }
		if variation == 3 { testing.expect(t, string(reference[:]) == string(fb.pixels)) }
		red, blue := [4]u8{255, 0, 0, 255}, [4]u8{0, 0, 255, 255}
		testing.expect_value(t, px_rgba(&fb, 8, 24), blue if variation == 1 || variation == 2 else red)
		testing.expect_value(t, px_rgba(&fb, 24, 24), blue if variation == 2 else red)
		testing.expect_value(t, px_rgba(&fb, 16, 2)[3], u8(255) if pass < 4 else u8(0))
	}
}
