package test_engine

import "core:fmt"
import "core:math"
import "core:testing"
import engine "../../../src/engine"
import pdf "../../../src/pdf"
import raster "../../../src/raster"

@(test)
test_even_odd_clip_cmyk_devicen_and_rotate_cropbox :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// DeviceN [/Red /Blue] -> DeviceRGB via PostScript Type 4 tint transform { pop 1 exch sub 0 3 2 roll }
	// Wait simpler: 2 inputs (r, b) -> 3 outputs (r, 0, b): stack [r b] -> 0 exch (gives [r 0 b])
	dn_fn := builder_add_stream(&b, "/FunctionType 4 /Domain [0 1 0 1] /Range [0 1 0 1 0 1]", transmute([]u8)string("{ 0 exch }"))

	// ICCBased with invalid profile stream so engine cleanly falls back to /Alternate /DeviceRGB!
	icc_alt := builder_add_stream(&b, "/N 3 /Alternate /DeviceRGB", []u8{0, 1, 2})

	// Content in unrotated CropBox [10 10 110 60] (100pt wide x 50pt tall -> rotated 90 deg becomes 50pt x 100pt):
	// 1. Fill full cropbox white: 1 1 1 rg 10 10 100 50 re f
	// 2. Left rect [10..60, 10..60]: Even-Odd W* concentric cutout: outer [10..60, 10..60] + inner [25..45, 25..45], filled with DeviceCMYK red (0 1 1 0 k)!
	//    Center [35, 35] MUST stay white (punched hole); border [15, 35] MUST be CMYK red!
	// 3. Right rect [60..110, 10..60]: DeviceN /DN cs 0 1 scn -> (0, 0, 1) pure blue!
	// 4. Small top-right corner [90..110, 40..60]: ICCBased alternate fallback /ICC cs 0 1 0 scn -> pure green!
	cs := "0 0 0 0 k 10 10 100 50 re f " +
		"q 10 10 50 50 re 25 25 20 20 re W* n 0 1 1 0 k 10 10 50 50 re f Q " +
		"/DN cs 0 1 scn 60 10 50 50 re f " +
		"/ICC cs 0 1 0 scn 90 40 20 20 re f"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/ColorSpace << /DN [/DeviceN [/MyRed /MyBlue] /DeviceRGB %d 0 R] /ICC [/ICCBased %d 0 R] >>", dn_fn, icc_alt)
	data := build_single_page_pdf(&b, "[0 0 200 200]", res, fmt.tprintf("%d 0 R", cs_id), "/CropBox [10 10 110 60] /Rotate 90")
	defer delete(data)

	doc, derr := pdf.open_bytes(data)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	page_info, perr := pdf.get_page(&doc, 0)
	testing.expect_value(t, perr, pdf.Error.None)
	defer pdf.free_page_info(&page_info)

	dims, ok_d := engine.compute_page_dimensions(&page_info, engine.DEFAULT_RENDER_OPTIONS)
	testing.expect(t, ok_d, "rotated CropBox dimensions computed")
	testing.expect(t, math.abs(dims.width_pt - 50.0) < 1e-6 && math.abs(dims.height_pt - 100.0) < 1e-6, "Rotate 90 swapped 100x50 CropBox to 50x100")

	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px = 50
	opts.height_px = 100
	_, rerr := engine.render_page(&doc, &page_info, &fb, opts)
	testing.expect_value(t, rerr, engine.Engine_Error.None)
	defer raster.framebuffer_destroy(&fb)

	// PDF (35, 35) mapped by Rotate 90 over CropBox [10 10 110 60] to 50x100 FB:
	// From render.odin Rotate 90: dev_x = (pdf_y - 10) * 1 = 25, dev_y = (pdf_x - 10) * 1 = 25 -> punched hole is white!
	hole_px := px_rgba(&fb, 25, 25)
	testing.expect(t, hole_px[0] >= 250 && hole_px[1] >= 250 && hole_px[2] >= 250, "W* Even-Odd hole stayed white")

	// Border at PDF (15, 35) -> dev_x = 25, dev_y = 5 -> CMYK red (0, 1, 1, 0)
	ring_px := px_rgba(&fb, 25, 5)
	testing.expect(t, ring_px[0] >= 210 && ring_px[1] <= 40 && ring_px[2] <= 40, "CMYK border filled red")

	// DeviceN at PDF (75, 25) -> dev_x = 15, dev_y = 65 -> pure blue
	dn_px := px_rgba(&fb, 15, 65)
	testing.expect(t, dn_px[2] >= 250 && dn_px[0] <= 5 && dn_px[1] <= 5, "DeviceN rendered blue")

	// ICCBased fallback at PDF (100, 50) -> dev_x = 40, dev_y = 90 -> pure green
	icc_px := px_rgba(&fb, 40, 90)
	testing.expect(t, icc_px[1] >= 250 && icc_px[0] <= 5 && icc_px[2] <= 5, "ICCBased Alternate fallback rendered green")
}

@(test)
test_patterns_extgstate_smask_and_blend_mode :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// Colored Tiling Pattern (PaintType 1): solid red tile 20x20
	p1_id := builder_add_stream(&b, "/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 20 20] /XStep 20 /YStep 20", transmute([]u8)string("1 0 0 rg 0 0 20 20 re f"))
	// Uncolored Tiling Pattern (PaintType 2): paints tile square with caller color
	p2_id := builder_add_stream(&b, "/Type /Pattern /PatternType 1 /PaintType 2 /TilingType 1 /BBox [0 0 20 20] /XStep 20 /YStep 20", transmute([]u8)string("0 0 20 20 re f"))

	// Shading Pattern (PatternType 2): vertical green gradient [0,1,0]
	sh_fn := builder_add_obj(&b, "<< /FunctionType 2 /Domain [0 1] /C0 [0 1 0] /C1 [0 1 0] /N 1 >>")
	p3_id := builder_add_obj(&b, fmt.tprintf("<< /Type /Pattern /PatternType 2 /Shading << /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 0 100] /Function %d 0 R /Extend [true true] >> >>", sh_fn))

	// ExtGState /GS_Mul: Multiply + ca 1.0, and /GS_SM: Luminosity SMask (0.5 gray Form)
	sm_form := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 100 100]", transmute([]u8)string("0.5 g 0 0 100 100 re f"))
	gs_mul := builder_add_obj(&b, "<< /Type /ExtGState /BM /Multiply /ca 1.0 >>")
	gs_sm := builder_add_obj(&b, fmt.tprintf("<< /Type /ExtGState /SMask << /Type /Mask /S /Luminosity /G %d 0 R >> >>", sm_form))

	// Quadrants (100x100):
	// Top-left [0..50, 50..100]: Colored Pattern /P1 -> red
	// Bottom-left [0..50, 0..50]: Uncolored Pattern /P2 with blue [0 0 1] -> blue
	// Top-right [50..100, 50..100]: Shading Pattern /P3 -> green, then Multiply cyan [0 1 1] -> Multiply(green, cyan) = green!
	// Bottom-right [50..100, 0..50]: black backdrop, then Luminosity SMask 0.5 + pure red -> R ~ 128!
	cs := "/Pattern cs /P1 scn 0 50 50 50 re f " +
		"[/Pattern /DeviceRGB] cs 0 0 1 /P2 scn 0 0 50 50 re f " +
		"/Pattern cs /P3 scn 50 50 50 50 re f " +
		"q /GS_Mul gs /DeviceRGB cs 0 1 1 sc 50 50 50 50 re f Q " +
		"0 0 0 rg 50 0 50 50 re f " +
		"q /GS_SM gs 1 0 0 rg 50 0 50 50 re f Q"
	cs_id := builder_add_stream(&b, "", transmute([]u8)cs)

	res := fmt.tprintf("/Pattern << /P1 %d 0 R /P2 %d 0 R /P3 %d 0 R >> /ExtGState << /GS_Mul %d 0 R /GS_SM %d 0 R >>", p1_id, p2_id, p3_id, gs_mul, gs_sm)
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

	tl := px_rgba(&fb, 16, 16)
	testing.expect(t, tl[0] >= 250 && tl[1] <= 5 && tl[2] <= 5, "Colored Tiling Pattern painted red")

	bl := px_rgba(&fb, 16, 48)
	testing.expect(t, bl[2] >= 250 && bl[0] <= 5 && bl[1] <= 5, "Uncolored Tiling Pattern tinted blue")

	tr := px_rgba(&fb, 48, 16)
	testing.expect(t, tr[1] >= 250 && tr[0] <= 5 && tr[2] <= 5, "Shading Pattern green * Multiply cyan = green")

	br := px_rgba(&fb, 48, 48)
	testing.expect(t, br[0] >= 110 && br[0] <= 145 && br[1] <= 5 && br[2] <= 5, "ExtGState Luminosity SMask modulated red to ~50%")
}

@(test)
test_imagemask_stencil_inline_rl_ahx_and_stroke_ops :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)

	// ImageMask 2x1: bit0=0 (paint with fill color!), bit1=1 (masked out) -> 0b01000000 = 0x40
	im_id := builder_add_stream(&b, "/Subtype /Image /ImageMask true /Width 2 /Height 1 /BitsPerComponent 1", []u8{0x40})

	// Build content:
	// 1. Blue background across full [0..100, 0..100]
	// 2. Left half [0..50, 0..100]: red fill /ImageMask stencil -> [0..25] red, [25..50] blue background!
	// 3. Top-right [50..100, 50..100]: Inline image /F /RL with embedded ' EI ' (literal run length 5 -> byte 5, then ' ', 'E', 'I', ' ', 0, 255? Better: solid green 1x1 via RLE!)
	//    RLE 1x1 RGB green = literal run 3 bytes (len byte = 2, payload = 0,255,0) + EOD 0x80! Plus let's embed ' EI ' inside 2x1 RGB literal run (len byte = 5: ' ', 'E', 'I', 0, 255, 0) + 0x80!
	// 4. Bottom-right [50..100, 0..50]: Inline image /F /AHx 1x1 yellow (<FFFF00>) followed by B dashed stroke box!
	cs_buf := make([dynamic]u8, 0, 512)
	defer delete(cs_buf)

	append(&cs_buf, ..transmute([]u8)string("0 0 1 rg 0 0 100 100 re f "))
	append(&cs_buf, ..transmute([]u8)string("q 1 0 0 rg 50 0 0 100 0 0 cm /IM Do Q "))
	append(&cs_buf, ..transmute([]u8)string("q 50 0 0 50 50 50 cm BI /W 2 /H 1 /BPC 8 /CS /RGB /F /RL ID "))
	rl_data := [8]u8{5, ' ', 'E', 'I', 0, 255, 0, 0x80}
	append(&cs_buf, ..rl_data[:])
	append(&cs_buf, ..transmute([]u8)string(" EI Q "))
	append(&cs_buf, ..transmute([]u8)string("q 50 0 0 50 50 0 cm BI /W 1 /H 1 /BPC 8 /CS /RGB /F /AHx ID FFFF00> EI Q "))
	append(&cs_buf, ..transmute([]u8)string("q 1 w 1 J 1 j [4 2] 0 d 0 0 0 RG 55 5 40 40 re S Q"))

	cs_id := builder_add_stream(&b, "", cs_buf[:])
	data := build_single_page_pdf(&b, "[0 0 100 100]", fmt.tprintf("/XObject << /IM %d 0 R >>", im_id), fmt.tprintf("%d 0 R", cs_id))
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

	// ImageMask left quarter [0..25] -> painted red; second quarter [25..50] -> unmasked blue!
	q1 := px_rgba(&fb, 8, 32)
	q2 := px_rgba(&fb, 24, 32)
	testing.expect(t, q1[0] >= 250 && q1[2] <= 5, "ImageMask 0-bit painted fill red")
	testing.expect(t, q2[2] >= 250 && q2[0] <= 5, "ImageMask 1-bit transparent left blue backdrop")

	// Inline /F /RL right half of [50..100, 50..100] (x=56, y=16 in 64x64 FB) -> pixel 1 = (0, 255, 0) green!
	tr_r := px_rgba(&fb, 56, 16)
	testing.expect(t, tr_r[1] >= 250 && tr_r[0] <= 5 && tr_r[2] <= 5, "Inline RLE survived embedded ' EI ' and rendered green")

	// Inline /F /AHx bottom-right [50..100, 0..50] (x=48, y=48) -> yellow (255, 255, 0)!
	br := px_rgba(&fb, 48, 48)
	testing.expect(t, br[0] >= 250 && br[1] >= 250 && br[2] <= 5, "Inline AHx rendered yellow")
}
