package haydee_cli_test

import "core:fmt"
import "core:image/netpbm"
import "core:io"
import "core:os"
import "core:strings"
import "core:testing"
import cli "../../../src/cli"
import pdf "../../../src/pdf"
import sem "../../../src/semantic"

Obj_Def :: struct {
	num:  u32,
	body: string,
}

build_pdf :: proc(objs: []Obj_Def, root_num: u32, allocator := context.allocator) -> []u8 {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "%PDF-1.7\n")

	max_num: u32 = 0
	for o in objs {
		if o.num > max_num { max_num = o.num }
	}
	offsets := make([]i64, max_num + 1, context.temp_allocator)
	present := make([]bool, max_num + 1, context.temp_allocator)

	for o in objs {
		offsets[o.num] = i64(strings.builder_len(sb))
		present[o.num] = true
		fmt.sbprintf(&sb, "%d 0 obj\n%s\nendobj\n", o.num, o.body)
	}

	xref_off := i64(strings.builder_len(sb))
	fmt.sbprintf(&sb, "xref\n0 %d\n0000000000 65535 f \n", max_num + 1)
	for i := u32(1); i <= max_num; i += 1 {
		if present[i] {
			fmt.sbprintf(&sb, "%010d 00000 n \n", offsets[i])
		} else {
			strings.write_string(&sb, "0000000000 00000 f \n")
		}
	}
	fmt.sbprintf(&sb, "trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n",
		max_num + 1, root_num, xref_off)
	return transmute([]u8)strings.to_string(sb)
}

run_captured :: proc(
	args: []string,
	sampler: cli.Untagged_Page_Sampler = nil,
	sampler_ctx: rawptr = nil,
) -> (code: int, out_str: string, err_str: string) {
	out_b, err_b: strings.Builder
	strings.builder_init(&out_b)
	strings.builder_init(&err_b)
	out_w := strings.to_writer(&out_b)
	err_w := strings.to_writer(&err_b)
	_ = io.Writer(out_w)
	code = cli.run_cli(args, out_w, err_w, sampler, sampler_ctx)
	return code, strings.to_string(out_b), strings.to_string(err_b)
}

@(test)
test_cli_parse_args_and_help :: proc(t: ^testing.T) {
	code, out_s, err_s := run_captured({"--help"})
	defer { delete(out_s); delete(err_s) }
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(out_s, "haydee info"))
	testing.expect(t, strings.contains(out_s, "haydee lens"))

	// Invalid arguments produce exit code 2
	code2, out2, err2 := run_captured({"lens", "in.ppm", "out.ppm"})
	defer { delete(out2); delete(err2) }
	testing.expect_value(t, code2, 2)
	testing.expect(t, strings.contains(err2, "Error:"))
}

@(test)
test_cli_info_audit_extract_tagged_and_untagged :: proc(t: ^testing.T) {
	// 1. Tagged PDF with StructTreeRoot, Lang, MarkInfo
	tagged_objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R /Lang (en-US) /MarkInfo << /Marked true >> /StructTreeRoot 10 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"},
		{10, "<< /Type /StructTreeRoot /K 11 0 R >>"},
		{11, "<< /S /Document /Pg 3 0 R /K [12 0 R 13 0 R] >>"},
		{12, "<< /S /H1 /ActualText (Accessible Heading) >>"},
		{13, "<< /S /Figure /Alt (Vector Diagram) >>"},
	}
	tagged_bytes := build_pdf(tagged_objs[:], 1)
	defer delete(tagged_bytes)
	tagged_path := "/tmp/haydee_cli_test_tagged.pdf"
	testing.expect(t, os.write_entire_file(tagged_path, tagged_bytes) == nil)
	defer os.remove(tagged_path)

	// Info
	c_info, o_info, e_info := run_captured({"info", tagged_path, "--json"})
	defer { delete(o_info); delete(e_info) }
	testing.expect_value(t, c_info, 0)
	testing.expect(t, strings.contains(o_info, "\"pages\":1"))
	testing.expect(t, strings.contains(o_info, "\"hasStructTree\":true"))
	testing.expect(t, strings.contains(o_info, "\"lang\":\"en-US\""))

	// Audit JSON
	c_aud, o_aud, e_aud := run_captured({"audit", tagged_path, "--json"})
	defer { delete(o_aud); delete(e_aud) }
	testing.expect_value(t, c_aud, 0)
	testing.expect(t, strings.contains(o_aud, "\"hasStructTree\": true"))
	testing.expect(t, strings.contains(o_aud, "\"missingAltCount\": 0"))

	// Extract html-aria, markdown, json-ld
	out_html_path := "/tmp/haydee_cli_test_out.html"
	defer os.remove(out_html_path)
	c_ext, o_ext, e_ext := run_captured({"extract", tagged_path, "--format", "html-aria", "--out", out_html_path})
	defer { delete(o_ext); delete(e_ext) }
	testing.expect_value(t, c_ext, 0)
	written_bytes, rerr := os.read_entire_file(out_html_path, context.allocator)
	testing.expect(t, rerr == nil)
	defer delete(written_bytes)
	testing.expect(t, strings.contains(string(written_bytes), "<h1>Accessible Heading</h1>"))
	testing.expect(t, strings.contains(string(written_bytes), "<img alt=\"Vector Diagram\""))

	c_md, o_md, e_md := run_captured({"extract", tagged_path, "--format", "markdown"})
	defer { delete(o_md); delete(e_md) }
	testing.expect_value(t, c_md, 0)
	testing.expect(t, strings.contains(o_md, "# Accessible Heading"))

	c_jld, o_jld, e_jld := run_captured({"extract", tagged_path, "--format", "json-ld"})
	defer { delete(o_jld); delete(e_jld) }
	testing.expect_value(t, c_jld, 0)
	testing.expect(t, strings.contains(o_jld, "\"@type\": \"DigitalDocument\""))

	// 2. Untagged PDF lacking /Lang and /ToUnicode + custom Untagged_Page_Sampler hook!
	untagged_objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> >>"},
		{4, "<< /Type /Font /Subtype /Type0 /BaseFont /CustomNoUni >>"},
	}
	untagged_bytes := build_pdf(untagged_objs[:], 1)
	defer delete(untagged_bytes)
	untagged_path := "/tmp/haydee_cli_test_untagged.pdf"
	testing.expect(t, os.write_entire_file(untagged_path, untagged_bytes) == nil)
	defer os.remove(untagged_path)

	sampler :: proc(doc: ^pdf.Document, page_index: i64, ctx: rawptr, allocator := context.allocator) -> (sem.Page_Input, bool) {
		_ = doc; _ = ctx
		spans := make([]sem.Text_Span, 1, allocator)
		spans[0] = sem.Text_Span{
			text = "Extracted from untagged sampler",
			bbox = {40, 100, 300, 114},
			font_size = 12,
		}
		return sem.Page_Input{
			page_index      = page_index,
			width           = 612,
			height          = 792,
			coords_top_down = true,
			spans           = spans,
		}, true
	}

	c_ua, o_ua, e_ua := run_captured({"audit", untagged_path})
	defer { delete(o_ua); delete(e_ua) }
	testing.expect_value(t, c_ua, 0)
	testing.expect(t, strings.contains(o_ua, "MISSING"))

	// Extract untagged with sampler hook
	// Note: sampler allocates spans on context.temp_allocator (passed by collect_sampled_pages),
	// freed cleanly at test cleanup via free_all(context.temp_allocator) or end of test.
	c_ux, o_ux, e_ux := run_captured({"extract", untagged_path, "--format", "markdown"}, sampler)
	defer { delete(o_ux); delete(e_ux) }
	testing.expect_value(t, c_ux, 0)
	testing.expect(t, strings.contains(o_ux, "Extracted from untagged sampler"))

	// 3. Render with default summary (no --out)
	c_ren, o_ren, e_ren := run_captured({"render", tagged_path, "--page", "1", "--side", "256", "--mode", "wcag-aaa"})
	defer { delete(o_ren); delete(e_ren) }
	testing.expect_value(t, c_ren, 0)
	testing.expect(t, strings.contains(o_ren, "Rendered page 1/1"))

	// 4. Hostile truncated PDF fails cleanly with exit code 1
	bad_path := "/tmp/haydee_cli_test_hostile.pdf"
	testing.expect(t, os.write_entire_file(bad_path, transmute([]u8)string("%PDF-1.7\nbroken")) == nil)
	defer os.remove(bad_path)
	c_bad, o_bad, e_bad := run_captured({"audit", bad_path})
	defer { delete(o_bad); delete(e_bad) }
	testing.expect_value(t, c_bad, 1)
	testing.expect(t, strings.contains(e_bad, "Error opening"))
}

@(test)
test_cli_render_real_pdf_modes :: proc(t: ^testing.T) {
	content := strings.concatenate({
		"q\n",
		"0.86 0.14 0.14 rg\n",
		"40 620 120 100 re f\n",          // Red rectangle near upper-left
		"q 80 0 0 80 420 620 cm BI /W 1 /H 1 /CS /RGB /BPC 8 ID \xa0\xaf\xa0 EI Q\n", // Low-contrast greenish-gray photo preserved by preserve_images=true!
		"BT /F1 18 Tf 0.72 0.72 0.72 rg 40 460 Td (Faint Gray Text) Tj ET\n",
		"BT /F1 16 Tf 0 0 0 rg 40 360 Td (Dark Ink Text) Tj ET\n",
		"Q\n",
	})
	defer delete(content)
	stream_obj := fmt.aprintf("<< /Length %d >>\nstream\n%s\nendstream", len(content), content)
	defer delete(stream_obj)

	objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>"},
		{4, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"},
		{5, stream_obj},
	}
	pdf_bytes := build_pdf(objs[:], 1)
	defer delete(pdf_bytes)

	pdf_path := "/tmp/haydee_cli_render_src.pdf"
	out_norm := "/tmp/haydee_cli_render_norm.ppm"
	out_wcag := "/tmp/haydee_cli_render_wcag.ppm"
	out_prot := "/tmp/haydee_cli_render_prot.ppm"
	out_eink := "/tmp/haydee_cli_render_eink.ppm"
	testing.expect(t, os.write_entire_file(pdf_path, pdf_bytes) == nil)
	defer {
		os.remove(pdf_path)
		os.remove(out_norm)
		os.remove(out_wcag)
		os.remove(out_prot)
		os.remove(out_eink)
	}

	// Normal mode -> PPM
	cn, on, en := run_captured({"render", pdf_path, "--page", "1", "--side", "300", "--mode", "normal", "--out", out_norm})
	defer { delete(on); delete(en) }
	testing.expect_value(t, cn, 0)
	testing.expect(t, strings.contains(on, out_norm))

	img_n, err_n := netpbm.load_from_file(out_norm)
	testing.expect(t, err_n == nil)
	defer netpbm.destroy(img_n)
	testing.expect_value(t, img_n.height, 300)
	testing.expect_value(t, img_n.channels, 3)

	// Center of red rectangle: x_pt=100, y_pt_pdf=670 => top-down y_pt=122
	rx := int(100.0 * f64(img_n.width) / 612.0)
	ry := int(122.0 * f64(img_n.height) / 792.0)
	roff := (ry * img_n.width + rx) * 3
	testing.expect(t, img_n.pixels[roff + 0] > 180)
	testing.expect(t, img_n.pixels[roff + 1] < 60)
	testing.expect(t, img_n.pixels[roff + 2] < 60)

	// Find darkest pixel inside low-contrast text band (y_pt_pdf in 455..480 => top-down y_pt 312..337)
	band_y0 := int(312.0 * f64(img_n.height) / 792.0)
	band_y1 := int(337.0 * f64(img_n.height) / 792.0)
	band_x0 := int(35.0 * f64(img_n.width) / 612.0)
	band_x1 := int(220.0 * f64(img_n.width) / 612.0)
	min_norm := u8(255)
	for y in band_y0 ..= min(band_y1, img_n.height - 1) {
		for x in band_x0 ..= min(band_x1, img_n.width - 1) {
			off := (y * img_n.width + x) * 3
			min_norm = min(min_norm, img_n.pixels[off])
		}
	}
	testing.expect(t, min_norm >= 150 && min_norm < 245, "normal render should keep faint gray text light")

	// WCAG AAA mode -> darkens low-contrast gray ink cleanly while preserving white paper
	cw, ow, ew := run_captured({"render", pdf_path, "--page", "1", "--side", "300", "--mode", "wcag-aaa", "--out", out_wcag})
	defer { delete(ow); delete(ew) }
	testing.expect_value(t, cw, 0)
	img_w, err_w := netpbm.load_from_file(out_wcag)
	testing.expect(t, err_w == nil)
	defer netpbm.destroy(img_w)
	testing.expect_value(t, img_w.pixels[0], u8(255))
	testing.expect_value(t, img_w.pixels[1], u8(255))
	testing.expect_value(t, img_w.pixels[2], u8(255))
	min_wcag := u8(255)
	for y in band_y0 ..= min(band_y1, img_w.height - 1) {
		for x in band_x0 ..= min(band_x1, img_w.width - 1) {
			off := (y * img_w.width + x) * 3
			min_wcag = min(min_wcag, img_w.pixels[off])
		}
	}
	testing.expect(t, min_wcag < 110, "wcag-aaa mode must boost faint gray text to >= 7:1 contrast")

	// Protanopia, Deuteranopia, Tritanopia & E-Ink modes
	cp, op, ep := run_captured({"render", pdf_path, "--page", "1", "--side", "300", "--mode", "protanopia", "--out", out_prot})
	defer { delete(op); delete(ep) }
	testing.expect_value(t, cp, 0)
	img_p, err_p := netpbm.load_from_file(out_prot)
	testing.expect(t, err_p == nil)
	defer netpbm.destroy(img_p)
	testing.expect(t, img_p.pixels[roff + 0] != img_n.pixels[roff + 0] || img_p.pixels[roff + 1] != img_n.pixels[roff + 1])

	// Center of inline photo (x=460 pt, y_pdf=660 pt => top-down y=132 pt) must stay preserved (light ~160..175, NOT darkened <110) in WCAG AAA mode!
	px_x := int(460.0 * f64(img_w.width) / 612.0)
	px_y := int(132.0 * f64(img_w.height) / 792.0)
	p_off := (px_y * img_w.width + px_x) * 3
	testing.expect(t, img_w.pixels[p_off + 1] >= 140, "wcag-aaa must preserve raster image regions via Semantic_Sink")

	out_deut := "/tmp/haydee_cli_render_deut.ppm"
	out_trit := "/tmp/haydee_cli_render_trit.ppm"
	defer { os.remove(out_deut); os.remove(out_trit) }
	cd, od, ed := run_captured({"render", pdf_path, "--page", "1", "--side", "200", "--mode", "deuteranopia", "--out", out_deut})
	defer { delete(od); delete(ed) }
	testing.expect_value(t, cd, 0)
	ct, ot, et := run_captured({"render", pdf_path, "--page", "1", "--side", "200", "--mode", "tritanopia", "--out", out_trit})
	defer { delete(ot); delete(et) }
	testing.expect_value(t, ct, 0)

	ce, oe, ee := run_captured({"render", pdf_path, "--page", "1", "--side", "200", "--mode", "eink", "--levels", "2", "--out", out_eink})
	defer { delete(oe); delete(ee) }
	testing.expect_value(t, ce, 0)
	img_e, err_e := netpbm.load_from_file(out_eink)
	testing.expect(t, err_e == nil)
	defer netpbm.destroy(img_e)
	for v in img_e.pixels {
		testing.expect(t, v == 0 || v == 255)
	}

	// Stdout PPM (`--out -`) and out-of-range page guard
	cs, os_out, es := run_captured({"render", pdf_path, "--side", "64", "--mode", "normal", "--out", "-"})
	defer { delete(os_out); delete(es) }
	testing.expect_value(t, cs, 0)
	testing.expect(t, strings.has_prefix(os_out, "P6\n"))

	cbad, obad, ebad := run_captured({"render", pdf_path, "--page", "99"})
	defer { delete(obad); delete(ebad) }
	testing.expect_value(t, cbad, 1)
}

@(test)
test_cli_extract_and_audit_untagged_multicolumn :: proc(t: ^testing.T) {
	// Real untagged two-column PDF: emits title, left column, right column, and faint gray caption without any custom sampler.
	content := strings.concatenate({
		"BT /F2 22 Tf 0 0 0 rg 60 720 Td (Annual Accessibility Report) Tj ET\n",
		"BT /F1 12 Tf 0 0 0 rg 60 660 Td (Left column starts the overview.) Tj 0 -18 Td (Left column continues here.) Tj ET\n",
		"BT /F1 12 Tf 0 0 0 rg 340 660 Td (Right column covers appendix notes.) Tj 0 -18 Td (Right column wraps up cleanly.) Tj ET\n",
		"BT /F1 10 Tf 0.78 0.78 0.78 rg 60 540 Td (Very faint gray caption text.) Tj ET\n",
	})
	defer delete(content)
	stream_obj := fmt.aprintf("<< /Length %d >>\nstream\n%s\nendstream", len(content), content)
	defer delete(stream_obj)

	objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> /Contents 6 0 R >>"},
		{4, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"},
		{5, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>"},
		{6, stream_obj},
	}
	pdf_bytes := build_pdf(objs[:], 1)
	defer delete(pdf_bytes)

	pdf_path := "/tmp/haydee_cli_untagged_cols.pdf"
	testing.expect(t, os.write_entire_file(pdf_path, pdf_bytes) == nil)
	defer os.remove(pdf_path)

	// Extract HTML-ARIA via default Engine Semantic_Sink pipeline (no custom sampler)
	ch, oh, eh := run_captured({"extract", pdf_path, "--format", "html-aria"})
	defer { delete(oh); delete(eh) }
	testing.expect_value(t, ch, 0)
	testing.expect(t, strings.contains(oh, "<main"))
	testing.expect(t, strings.contains(oh, "Annual Accessibility Report"))
	testing.expect(t, strings.contains(oh, "Left column starts the overview."))
	testing.expect(t, strings.contains(oh, "Right column covers appendix notes."))
	idx_title := strings.index(oh, "Annual Accessibility Report")
	idx_left := strings.index(oh, "Left column starts the overview.")
	idx_right := strings.index(oh, "Right column covers appendix notes.")
	testing.expect(t, idx_title >= 0 && idx_left > idx_title && idx_right > idx_left, "reading order must go title -> left column -> right column")

	// Extract Markdown & JSON-LD
	cm, om, em := run_captured({"extract", pdf_path, "--format", "markdown"})
	defer { delete(om); delete(em) }
	testing.expect_value(t, cm, 0)
	testing.expect(t, strings.contains(om, "Left column continues here."))

	cj, oj, ej := run_captured({"extract", pdf_path, "--format", "json-ld"})
	defer { delete(oj); delete(ej) }
	testing.expect_value(t, cj, 0)
	testing.expect(t, strings.contains(oj, "Right column wraps up cleanly."))

	// Audit JSON detects low-contrast faint gray caption on white paper cleanly!
	ca, oa, ea := run_captured({"audit", pdf_path, "--json"})
	defer { delete(oa); delete(ea) }
	testing.expect_value(t, ca, 0)
	testing.expect(t, strings.contains(oa, "\"hasStructTree\": false"))
	testing.expect(t, !strings.contains(oa, "\"lowContrastCount\": 0"), "audit must detect low-contrast faint gray text")

	// Also test MCID-tagged PDF without /ActualText: StructTreeRoot points to /MCID 0 rendered by default engine sampler
	mcid_stream := "BT /P << /MCID 0 >> BDC /F1 18 Tf 0 0 0 rg 72 700 Td (MCID Tagged Heading) Tj EMC ET\n"
	mcid_sobj := fmt.aprintf("<< /Length %d >>\nstream\n%s\nendstream", len(mcid_stream), mcid_stream)
	defer delete(mcid_sobj)
	mcid_objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R /Lang (en) /MarkInfo << /Marked true >> /StructTreeRoot 10 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>"},
		{4, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"},
		{5, mcid_sobj},
		{10, "<< /Type /StructTreeRoot /K 11 0 R >>"},
		{11, "<< /S /Document /Pg 3 0 R /K [12 0 R] >>"},
		{12, "<< /S /H1 /Pg 3 0 R /K 0 >>"},
	}
	mcid_bytes := build_pdf(mcid_objs[:], 1)
	defer delete(mcid_bytes)
	mcid_path := "/tmp/haydee_cli_mcid_tagged.pdf"
	testing.expect(t, os.write_entire_file(mcid_path, mcid_bytes) == nil)
	defer os.remove(mcid_path)

	cmcid, omcid, emcid := run_captured({"extract", mcid_path, "--format", "html-aria"})
	defer { delete(omcid); delete(emcid) }
	testing.expect_value(t, cmcid, 0)
	testing.expect(t, strings.contains(omcid, "<h1>MCID Tagged Heading</h1>"))
}

@(test)
test_cli_lens_ppm_modes :: proc(t: ^testing.T) {
	in_ppm := "/tmp/haydee_cli_lens_in.ppm"
	out_wcag := "/tmp/haydee_cli_lens_wcag.ppm"
	out_eink := "/tmp/haydee_cli_lens_eink.ppm"
	out_prot := "/tmp/haydee_cli_lens_prot.ppm"
	defer {
		os.remove(in_ppm)
		os.remove(out_wcag)
		os.remove(out_eink)
		os.remove(out_prot)
	}

	// Build 4x2 binary P6 PPM with white bg, low-contrast gray, and red/green pixels
	hdr := "P6\n4 2\n255\n"
	pix := [4 * 2 * 3]u8{
		255, 255, 255,  175, 175, 175,  220, 40, 40,   40, 170, 50,
		255, 255, 255,  120, 160, 220,  100, 100, 100, 0, 0, 0,
	}
	file_buf := make([]u8, len(hdr) + len(pix))
	defer delete(file_buf)
	copy(file_buf[:len(hdr)], hdr)
	copy(file_buf[len(hdr):], pix[:])
	testing.expect(t, os.write_entire_file(in_ppm, file_buf) == nil)

	// WCAG AAA mode
	c1, o1, e1 := run_captured({"lens", in_ppm, out_wcag, "--mode", "wcag-aaa"})
	defer { delete(o1); delete(e1) }
	testing.expect_value(t, c1, 0)
	img1, err1 := netpbm.load_from_file(out_wcag)
	testing.expect(t, err1 == nil)
	defer netpbm.destroy(img1)
	testing.expect_value(t, img1.channels, 3)
	// Low-contrast gray pixel (175,175,175) must be darkened well below 100 for WCAG AAA
	testing.expect(t, img1.pixels[3] < 100)

	// E-Ink mode
	c2, o2, e2 := run_captured({"lens", in_ppm, out_eink, "--mode", "eink", "--levels", "2"})
	defer { delete(o2); delete(e2) }
	testing.expect_value(t, c2, 0)
	img2, err2 := netpbm.load_from_file(out_eink)
	testing.expect(t, err2 == nil)
	defer netpbm.destroy(img2)
	for i := 0; i < img2.width * img2.height * 3; i += 1 {
		testing.expect(t, img2.pixels[i] == 0 || img2.pixels[i] == 255)
	}

	// Protanopia mode
	c3, o3, e3 := run_captured({"lens", in_ppm, out_prot, "--mode", "protanopia"})
	defer { delete(o3); delete(e3) }
	testing.expect_value(t, c3, 0)
	testing.expect(t, os.exists(out_prot))
}
