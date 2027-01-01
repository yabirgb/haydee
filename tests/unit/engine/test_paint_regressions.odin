package test_engine

import "core:fmt"
import "core:strings"
import "core:testing"
import engine "../../../src/engine"
import pdf "../../../src/pdf"
import raster "../../../src/raster"

@(private)
paint_fixture :: proc(t: ^testing.T, b: ^Test_Pdf_Builder, resources, ops: string) -> raster.Framebuffer {
	id := builder_add_stream(b, "", transmute([]u8)ops)
	data := build_single_page_pdf(b, "[0 0 32 32]", resources, fmt.tprintf("%d 0 R", id))
	defer delete(data)
	doc, err := pdf.open_bytes(data)
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)
	fb: raster.Framebuffer
	opts := engine.DEFAULT_RENDER_OPTIONS
	opts.width_px, opts.height_px = 32, 32
	_, re := engine.render_page_index(&doc, 0, &fb, opts)
	testing.expect_value(t, re, engine.Engine_Error.None)
	return fb
}

@(test)
test_indirect_state_in_double_flate_form :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)
	width := builder_add_obj(&b, "8")
	alpha := builder_add_obj(&b, "0.5")
	ops := "/S gs 1 0 0 RG 0 16 m 32 16 l S"
	raw := make([]u8, engine.STREAM_CHUNK_BYTES+len(ops))
	defer delete(raw)
	for &c in raw { c = ' ' }
	copy(raw[len(raw)-len(ops):], transmute([]u8)ops)
	first := zlib_store_compress(raw)
	defer delete(first)
	second := zlib_store_compress(first)
	defer delete(second)
	form := builder_add_stream(&b, fmt.tprintf(
		"/Subtype /Form /BBox [0 0 32 32] /Filter [/FlateDecode /FlateDecode] /Resources << /ExtGState << /S << /LW %d 0 R /CA %d 0 R >> >> >>", width, alpha,
	), second)
	fb := paint_fixture(t, &b, fmt.tprintf("/XObject << /F %d 0 R >>", form), "/F Do")
	defer raster.framebuffer_destroy(&fb)
	c := px_rgba(&fb, 10, 13)
	testing.expect(t, c[0] == 255 && abs(int(c[1])-128) <= 1 && c[1] == c[2])
	testing.expect_value(t, px_rgba(&fb, 10, 9), [4]u8{255,255,255,255})
}

@(test)
test_nested_pattern_backdrop_and_resource_scope :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)
	header :: "/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 8 8] /XStep 8 /YStep 8 "
	cell := "1 0 0 rg 0 0 4 8 re f /M gs 1 1 0 rg 4 0 4 8 re f"
	id := builder_add_stream(&b, header + "/Resources << /ExtGState << /M << /BM /Multiply >> >> >>", transmute([]u8)cell)
	for _ in 0..<160 {
		id = builder_add_stream(&b, fmt.tprintf(header + "/Resources << /Pattern << /P %d 0 R >> >>", id),
			transmute([]u8)string("/Pattern cs /P scn 0 0 8 8 re f"))
	}
	fb := paint_fixture(t, &b, fmt.tprintf("/Pattern << /P %d 0 R >>", id),
		"0 1 1 rg 0 0 32 32 re f /Pattern cs /P scn 0 0 32 32 re f")
	defer raster.framebuffer_destroy(&fb)
	testing.expect_value(t, px_rgba(&fb, 1, 16), [4]u8{255,0,0,255})
	testing.expect_value(t, px_rgba(&fb, 14, 16), [4]u8{0,255,0,255})
}

@(test)
test_subtractive_screen_before_color_conversion :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)
	form := builder_add_stream(&b,
		"/Subtype /Form /BBox [0 0 32 32] /Group << /S /Transparency /I true /CS /DeviceCMYK >> /Resources << /ExtGState << /S << /BM /Screen >> >> >>",
		transmute([]u8)string("0 0 0 1 k 0 0 32 32 re f /S gs 0 1 0 0 k 0 0 16 32 re f"))
	fb := paint_fixture(t, &b, fmt.tprintf("/XObject << /F %d 0 R >>", form), "/F Do")
	defer raster.framebuffer_destroy(&fb)
	testing.expect_value(t, px_rgba(&fb, 8, 16), [4]u8{255,255,255,255})
	testing.expect(t, px_rgba(&fb, 24, 16)[0] < 100)
}

@(test)
test_large_clip_retains_last_rectangle :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	for _ in 0..<50_001 { strings.write_string(&sb, "0 0 1 1 re ") }
	strings.write_string(&sb, "16 0 16 32 re W n 0 0 32 32 re f")
	fb := paint_fixture(t, &b, "", strings.to_string(sb))
	defer raster.framebuffer_destroy(&fb)
	testing.expect_value(t, px_rgba(&fb, 24, 16)[0], u8(0))
	testing.expect_value(t, px_rgba(&fb, 8, 16)[0], u8(255))
}

@(test)
test_dash_phase_restarts_for_short_subpaths :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "6 w [.1 .1] 0 d ")
	for i in 0..<320 {
		x := f64(i)/10
		strings.write_string(&sb, fmt.tprintf("%.2f 16 m %.2f 16 l ", x, x+0.1))
	}
	strings.write_string(&sb, "S")
	fb := paint_fixture(t, &b, "", strings.to_string(sb))
	defer raster.framebuffer_destroy(&fb)
	testing.expect(t, px_rgba(&fb, 16, 16)[0] < 5)
}

@(test)
test_streamed_image_mask_and_row_integration :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)
	// A repeated 8-row signal should integrate to 1/4 white. Every pair
	// of bytes in the RunLength stream expands to 128 equal samples.
	width, height := 4224, 4096
	compressed := make([dynamic]u8, 0, width*height/64+1)
	defer delete(compressed)
	for y in 0..<height {
		for _ in 0..<width/128 {
			append(&compressed, 129, u8(255) if y%8 < 2 else u8(0))
		}
	}
	append(&compressed, 128)
	header := fmt.tprintf("/Subtype /Image /ColorSpace /DeviceGray /BitsPerComponent 8 /Width %d /Height %d /Filter /RunLengthDecode", width, height)
	plain := builder_add_stream(&b, header, compressed[:])
	keyed := builder_add_stream(&b, fmt.tprintf("%s /Mask [0 255]", header), compressed[:])
	fb := paint_fixture(t, &b, fmt.tprintf("/XObject << /A %d 0 R /B %d 0 R >>", plain, keyed),
		"1 0 0 rg 0 0 32 32 re f q 16 0 0 32 0 0 cm /A Do Q q 16 0 0 32 16 0 cm /B Do Q")
	defer raster.framebuffer_destroy(&fb)
	testing.expect_value(t, px_rgba(&fb, 8, 16), [4]u8{64,64,64,255})
	testing.expect_value(t, px_rgba(&fb, 24, 16), [4]u8{255,0,0,255})
}

@(test)
test_restore_mask_and_multiply_after_flush :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)
	mask := builder_add_stream(&b, "/Subtype /Form /BBox [0 0 32 32] /Group << /S /Transparency /CS /DeviceGray >>",
		transmute([]u8)string("0 g 0 0 32 32 re f"))
	res := fmt.tprintf("/ExtGState << /M << /SMask << /S /Luminosity /G %d 0 R >> >> /N << /SMask /None >> /B << /BM /Multiply >> >>", mask)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "0 1 1 rg 0 0 32 32 re f /M gs 1 0 0 rg 0 0 2 2 re f q /N gs ")
	for _ in 0..<105_000 { strings.write_string(&sb, "0 0 2 2 re f ") }
	strings.write_string(&sb, "Q 1 0 0 rg 0 0 16 32 re f /N gs /B gs 1 1 0 rg 16 0 16 32 re f")
	fb := paint_fixture(t, &b, res, strings.to_string(sb))
	defer raster.framebuffer_destroy(&fb)
	testing.expect_value(t, px_rgba(&fb, 8, 16), [4]u8{0,255,255,255})
	testing.expect_value(t, px_rgba(&fb, 24, 16), [4]u8{0,255,0,255})
}

@(test)
test_page_paper_is_not_a_blend_backdrop :: proc(t: ^testing.T) {
	b: Test_Pdf_Builder
	builder_init(&b)
	defer builder_destroy(&b)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "0 1 1 rg 0 0 16 32 re f ")
	for _ in 0..<105_000 { strings.write_string(&sb, "0 0 2 2 re f ") }
	strings.write_string(&sb, "/D gs 1 0 0 rg 0 0 32 32 re f")
	fb := paint_fixture(t, &b, "/ExtGState << /D << /BM /Difference >> >>", strings.to_string(sb))
	defer raster.framebuffer_destroy(&fb)
	// Red over cyan via Difference is white. Over a transparent area it stays red.
	testing.expect_value(t, px_rgba(&fb, 8, 16), [4]u8{255,255,255,255})
	testing.expect_value(t, px_rgba(&fb, 24, 16), [4]u8{255,0,0,255})
}
