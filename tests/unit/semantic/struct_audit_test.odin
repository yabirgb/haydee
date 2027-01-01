package haydee_semantic_test

import "core:fmt"
import "core:strings"
import "core:testing"
import pdf "../../../src/pdf"
import sem "../../../src/semantic"

Obj_Def :: struct {
	num:  u32,
	body: string,
}

build_test_pdf :: proc(objs: []Obj_Def, root_num: u32, extra_trailer := "", allocator := context.allocator) -> []u8 {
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
	fmt.sbprintf(&sb, "trailer\n<< /Size %d /Root %d 0 R %s >>\nstartxref\n%d\n%%%%EOF\n",
		max_num + 1, root_num, extra_trailer, xref_off)
	return transmute([]u8)strings.to_string(sb)
}

@(test)
test_struct_tree_rolemap_alt_actualtext_and_mcid :: proc(t: ^testing.T) {
	// PDF with StructTreeRoot, RoleMap (/Title1 -> /H1), UTF-16BE /Alt, /ActualText, /Lang, /Artifact
	// UTF-16BE BOM for "Diagram": FEFF 0044 0069 0061 0067 0072 0061 006D
	objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R /Lang (es-ES) /MarkInfo << /Marked true >> /StructTreeRoot 10 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"},
		{10, "<< /Type /StructTreeRoot /RoleMap << /Title1 /H1 >> /K 11 0 R >>"},
		{11, "<< /S /Document /Pg 3 0 R /K [12 0 R 13 0 R 14 0 R 15 0 R] >>"},
		{12, "<< /S /Title1 /K 0 >>"},
		{13, "<< /S /P /K << /Type /MCR /Pg 3 0 R /MCID 1 >> >>"},
		{14, "<< /S /Figure /Alt <FEFF004400690061006700720061006D> >>"},
		{15, "<< /S /Artifact /K 2 >>"},
	}

	pdf_bytes := build_test_pdf(objs[:], 1)
	defer delete(pdf_bytes)

	doc, oerr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, oerr, pdf.Error.None)
	defer pdf.close(&doc)

	tree, terr := sem.read_struct_tree(&doc)
	testing.expect_value(t, terr, sem.Error.None)
	defer sem.free_struct_tree(&tree)

	testing.expect(t, tree.present)
	testing.expect(t, tree.marked)
	testing.expect_value(t, tree.lang, "es-ES")
	testing.expect(t, !tree.had_cycle)
	testing.expect_value(t, len(tree.elements), 5)

	// Reconstruct semantic document combining Struct_Tree with page MCID spans
	page_spans := [?]sem.Text_Span{
		{text = "Informe Anual", mcid = 0},
		{text = "Contenido accesible.", mcid = 1},
		{text = "Page 1 Decor", mcid = 2}, // Artifact -> must be skipped!
	}
	pages := [?]sem.Page_Input{
		{
			page_index   = 0,
			page_obj_num = 3,
			width        = 612,
			height       = 792,
			spans        = page_spans[:],
		},
	}

	sdoc, rerr := sem.reconstruct_document(pages[:], &tree)
	testing.expect_value(t, rerr, sem.Error.None)
	defer sem.free_semantic_document(&sdoc)

	testing.expect(t, sdoc.from_struct)
	testing.expect_value(t, sdoc.lang, "es-ES")
	testing.expect_value(t, len(sdoc.blocks), 3) // H1, P, Figure (Artifact excluded!)
	testing.expect_value(t, sdoc.blocks[0].kind, sem.Block_Kind.Heading)
	testing.expect_value(t, sdoc.blocks[0].heading_level, 1)
	testing.expect_value(t, sdoc.blocks[0].text, "Informe Anual")
	testing.expect_value(t, sdoc.blocks[1].kind, sem.Block_Kind.Paragraph)
	testing.expect_value(t, sdoc.blocks[1].text, "Contenido accesible.")
	testing.expect_value(t, sdoc.blocks[2].kind, sem.Block_Kind.Figure)
	testing.expect_value(t, sdoc.blocks[2].alt_text, "Diagram")

	html := sem.export_html_aria(&sdoc)
	defer delete(html)
	testing.expect(t, strings.contains(html, "<html lang=\"es-ES\">"))
	testing.expect(t, strings.contains(html, "<h1>Informe Anual</h1>"))
	testing.expect(t, strings.contains(html, "<img alt=\"Diagram\""))
	testing.expect(t, !strings.contains(html, "Page 1 Decor"))
}

@(test)
test_struct_tree_table_list_actualtext_and_formula :: proc(t: ^testing.T) {
	objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R /Lang (en-US) /MarkInfo << /Marked true >> /StructTreeRoot 10 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"},
		{10, "<< /Type /StructTreeRoot /K 11 0 R >>"},
		{11, "<< /S /Document /Pg 3 0 R /K [12 0 R 13 0 R 14 0 R] >>"},
		// Table with TR / TH / TD
		{12, "<< /S /Table /K [20 0 R 21 0 R] >>"},
		{20, "<< /S /TR /K [22 0 R 23 0 R] >>"},
		{21, "<< /S /TR /K [24 0 R 25 0 R] >>"},
		{22, "<< /S /TH /K 0 >>"},
		{23, "<< /S /TH /K 1 >>"},
		{24, "<< /S /TD /K 2 >>"},
		{25, "<< /S /TD /K 3 >>"},
		// List with L / LI / Lbl / LBody
		{13, "<< /S /L /K [30 0 R] >>"},
		{30, "<< /S /LI /K [31 0 R 32 0 R] >>"},
		{31, "<< /S /Lbl /K 4 >>"},
		{32, "<< /S /LBody /K 5 >>"},
		// Outlined Formula with ActualText + Alt
		{14, "<< /S /Formula /ActualText (a^2 + b^2 = c^2) /Alt (Pythagorean theorem) >>"},
	}

	pdf_bytes := build_test_pdf(objs[:], 1)
	defer delete(pdf_bytes)
	doc, oerr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, oerr, pdf.Error.None)
	defer pdf.close(&doc)

	tree, terr := sem.read_struct_tree(&doc)
	testing.expect_value(t, terr, sem.Error.None)
	defer sem.free_struct_tree(&tree)

	spans := [?]sem.Text_Span{
		{text = "ColA", mcid = 0},
		{text = "ColB", mcid = 1},
		{text = "Val1", mcid = 2},
		{text = "Val2", mcid = 3},
		{text = "*",    mcid = 4},
		{text = "Tagged list entry", mcid = 5},
	}
	pages := [?]sem.Page_Input{
		{page_index = 0, page_obj_num = 3, width = 612, height = 792, spans = spans[:]},
	}

	sdoc, rerr := sem.reconstruct_document(pages[:], &tree)
	testing.expect_value(t, rerr, sem.Error.None)
	defer sem.free_semantic_document(&sdoc)

	testing.expect_value(t, len(sdoc.blocks), 3)
	testing.expect_value(t, sdoc.blocks[0].kind, sem.Block_Kind.Table)
	testing.expect_value(t, len(sdoc.blocks[0].table_rows), 2)
	testing.expect(t, sdoc.blocks[0].table_rows[0].cells[0].is_header)
	testing.expect_value(t, sdoc.blocks[0].table_rows[1].cells[1].text, "Val2")
	testing.expect_value(t, sdoc.blocks[1].kind, sem.Block_Kind.List)
	testing.expect_value(t, sdoc.blocks[1].list_items[0].marker, "*")
	testing.expect_value(t, sdoc.blocks[1].list_items[0].text, "Tagged list entry")
	testing.expect_value(t, sdoc.blocks[2].kind, sem.Block_Kind.Formula)
	testing.expect_value(t, sdoc.blocks[2].text, "a^2 + b^2 = c^2")
	testing.expect_value(t, sdoc.blocks[2].alt_text, "Pythagorean theorem")
}

@(test)
test_struct_tree_cycle_safety :: proc(t: ^testing.T) {
	// Cyclic StructTreeRoot: 11 -> 12 -> 11
	objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R /StructTreeRoot 10 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"},
		{10, "<< /Type /StructTreeRoot /K 11 0 R >>"},
		{11, "<< /S /Sect /K [12 0 R] >>"},
		{12, "<< /S /P /Pg 3 0 R /K [0 11 0 R] >>"},
	}

	pdf_bytes := build_test_pdf(objs[:], 1)
	defer delete(pdf_bytes)

	doc, oerr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, oerr, pdf.Error.None)
	defer pdf.close(&doc)

	// Safe non-crashing mode sets had_cycle = true
	tree, terr := sem.read_struct_tree(&doc)
	testing.expect_value(t, terr, sem.Error.None)
	testing.expect(t, tree.had_cycle)
	sem.free_struct_tree(&tree)

	// Strict mode returns Struct_Cycle with zero leaks
	strict_opts := sem.DEFAULT_STRUCT_READ_OPTIONS
	strict_opts.fail_on_cycle = true
	_, serr := sem.read_struct_tree(&doc, strict_opts)
	testing.expect_value(t, serr, sem.Error.Struct_Cycle)
}

@(test)
test_audit_document_health_and_accessibility :: proc(t: ^testing.T) {
	// Untagged PDF without /Lang, with Font lacking /ToUnicode, cyclic StructTree,
	// plus page signals for outlined glyphs, missing /Alt image, and low contrast text.
	objs := [?]Obj_Def{
		{1, "<< /Type /Catalog /Pages 2 0 R >>"},
		{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"},
		{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> >>"},
		{4, "<< /Type /Font /Subtype /Type0 /BaseFont /CustomCID >>"},
	}
	pdf_bytes := build_test_pdf(objs[:], 1)
	defer delete(pdf_bytes)

	doc, oerr := pdf.open_bytes(pdf_bytes)
	testing.expect_value(t, oerr, pdf.Error.None)
	defer pdf.close(&doc)

	spans0 := [?]sem.Text_Span{
		{
			text   = "Low contrast hint",
			bbox   = {50, 700, 200, 712},
			font_size = 11,
			fg_rgb = {0.75, 0.75, 0.75},
			bg_rgb = {1.0, 1.0, 1.0},
			has_bg = true,
			font_name = "CustomCID",
			missing_to_unicode = true,
		},
	}
	imgs0 := [?]sem.Image_Region{
		{bbox = {50, 400, 250, 550}, alt_text = ""},
	}
	pages := [?]sem.Page_Input{
		{page_index = 0, page_obj_num = 3, width = 612, height = 792, spans = spans0[:], images = imgs0[:]},
		{page_index = 1, page_obj_num = 99, width = 612, height = 792, outlined_glyphs = 150},
	}

	notes := [?]string{"Repaired truncated stream length"}
	signals := sem.Audit_Signals{repaired_anomalies = 1, anomaly_notes = notes[:]}

	rep, aerr := sem.audit_document(&doc, pages[:], signals)
	testing.expect_value(t, aerr, sem.Error.None)
	defer sem.free_audit_report(&rep)

	testing.expect(t, !rep.has_struct_tree)
	testing.expect(t, !rep.has_lang)
	testing.expect(t, rep.missing_tounicode_fonts >= 2)
	testing.expect_value(t, rep.outlined_glyph_count, 150)
	testing.expect_value(t, rep.missing_alt_count, 1)
	testing.expect_value(t, rep.low_contrast_count, 1)
	testing.expect(t, len(rep.issues) >= 6)

	json := sem.audit_report_to_json(&rep)
	defer delete(json)
	testing.expect(t, strings.contains(json, "\"hasStructTree\": false"))
	testing.expect(t, strings.contains(json, "\"outlinedGlyphCount\": 150"))
	testing.expect(t, strings.contains(json, "Repaired truncated stream length"))

	// Exercise loop-cleanup paths cleanly across a deep multi-node structure tree.
	s_objs := make([dynamic]Obj_Def, 0, 24)
	defer delete(s_objs)
	append(&s_objs, Obj_Def{1, "<< /Type /Catalog /Pages 2 0 R /StructTreeRoot 10 0 R >>"})
	append(&s_objs, Obj_Def{2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>"})
	append(&s_objs, Obj_Def{3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>"})
	append(&s_objs, Obj_Def{10, "<< /Type /StructTreeRoot /K [11 0 R 12 0 R 13 0 R] >>"})
	append(&s_objs, Obj_Def{11, "<< /Type /StructElem /S /P /K << /Type /MCR /Pg 3 0 R /MCID 0 >> >>"})
	append(&s_objs, Obj_Def{12, "<< /Type /OBJR /Obj 3 0 R /Pg 3 0 R >>"})
	append(&s_objs, Obj_Def{13, "<< /Type /StructElem /S /Span /Alt (hi) >>"})
	spdf := build_test_pdf(s_objs[:], 1)
	defer delete(spdf)

	sdoc, serr2 := pdf.open_bytes(spdf)
	testing.expect_value(t, serr2, pdf.Error.None)
	defer pdf.close(&sdoc)
	tree2, terr2 := sem.read_struct_tree(&sdoc)
	testing.expect_value(t, terr2, sem.Error.None)
	defer sem.free_struct_tree(&tree2)
	testing.expect(t, len(tree2.elements) == 2)
}
