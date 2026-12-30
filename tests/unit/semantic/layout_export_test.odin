package haydee_semantic_test

import "core:strings"
import "core:testing"
import sem "../../../src/semantic"

@(test)
test_layout_xycut_multicolumn_tables_lists_sub_sup_and_hf :: proc(t: ^testing.T) {
	// 3-page synthetic academic paper in top-down coordinates:
	// - Repeating running header "Journal of Accessibility" and footer "Page 1/2/3" across all 3 pages -> suppressed!
	// - Page 0:
	//   - Full-width H1 title at y=70..94
	//   - 2-column prose at y=120..220 (Left col x=40..240, Right col x=320..520)
	//   - Grid table at y=260..340 with Vector_Rules (plus unrelated header rule at y=50 that must NOT corrupt grid!)
	//   - Paragraph with superscript/subscript ("E = mc2 and H2O") at y=370
	//   - Bulleted list at y=410..450
	//   - Figure with alt text at y=470..550

	p0_spans := [?]sem.Text_Span{
		// Header / Footer
		{text = "Journal of Accessibility", bbox = {40, 20, 220, 32}, font_size = 9},
		{text = "Page 1", bbox = {270, 760, 320, 772}, font_size = 9},
		// Title (H1) across two spans ("Universal" + "PDF Accessibility")
		{text = "Universal", bbox = {40, 70, 150, 96}, font_size = 22, is_bold = true},
		{text = "PDF Accessibility", bbox = {158, 70, 420, 96}, font_size = 22, is_bold = true},
		// Left column (read BEFORE right column!)
		{text = "Left column line one.", bbox = {40, 120, 220, 134}, font_size = 11},
		{text = "Left column line two.", bbox = {40, 138, 220, 152}, font_size = 11},
		// Right column
		{text = "Right column line one.", bbox = {320, 120, 500, 134}, font_size = 11},
		{text = "Right column line two.", bbox = {320, 138, 500, 152}, font_size = 11},
		// Grid table cells (2x2: [Metric, Score] / [WCAG, AAA])
		{text = "Metric", bbox = {50, 270, 110, 284}, font_size = 11, is_bold = true},
		{text = "Score", bbox = {210, 270, 260, 284}, font_size = 11, is_bold = true},
		{text = "WCAG", bbox = {50, 310, 110, 324}, font_size = 11},
		{text = "AAA", bbox = {210, 310, 260, 324}, font_size = 11},
		// Sub / Sup inline runs on one line
		{text = "Water is H", bbox = {40, 370, 105, 384}, font_size = 11, baseline_y = 381},
		{text = "2", bbox = {106, 375, 112, 385}, font_size = 7.5, baseline_y = 384}, // Sub
		{text = "O and mc", bbox = {113, 370, 165, 384}, font_size = 11, baseline_y = 381},
		{text = "2", bbox = {166, 367, 172, 376}, font_size = 7.5, baseline_y = 375}, // Sup
		// List
		{text = "- First accessible item", bbox = {40, 410, 220, 424}, font_size = 11},
		{text = "- Second accessible item", bbox = {40, 430, 230, 444}, font_size = 11},
	}

	p0_rules := [?]sem.Vector_Rule{
		// Unrelated header underline at y=40 (disconnected from table!)
		{x0 = 40, y0 = 40, x1 = 550, y1 = 40, thickness = 1},
		// 2x2 table grid at x=[40, 200, 320], y=[260, 300, 340]
		{x0 = 40, y0 = 260, x1 = 320, y1 = 260, thickness = 1},
		{x0 = 40, y0 = 300, x1 = 320, y1 = 300, thickness = 1},
		{x0 = 40, y0 = 340, x1 = 320, y1 = 340, thickness = 1},
		{x0 = 40, y0 = 260, x1 = 40, y1 = 340, thickness = 1},
		{x0 = 200, y0 = 260, x1 = 200, y1 = 340, thickness = 1},
		{x0 = 320, y0 = 260, x1 = 320, y1 = 340, thickness = 1},
	}

	p0_imgs := [?]sem.Image_Region{
		{bbox = {40, 470, 240, 560}, alt_text = "Contrast chart <safe> & \"quoted\""},
	}

	p1_spans := [?]sem.Text_Span{
		{text = "Journal of Accessibility", bbox = {40, 20, 220, 32}, font_size = 9},
		{text = "Page 2", bbox = {270, 760, 320, 772}, font_size = 9},
		{text = "Second page <script>body</script>.", bbox = {40, 100, 300, 114}, font_size = 11},
	}
	p2_spans := [?]sem.Text_Span{
		{text = "Journal of Accessibility", bbox = {40, 20, 220, 32}, font_size = 9},
		{text = "Page 3", bbox = {270, 760, 320, 772}, font_size = 9},
		{text = "Third page body.", bbox = {40, 100, 200, 114}, font_size = 11},
	}

	pages := [?]sem.Page_Input{
		{page_index = 0, width = 612, height = 792, coords_top_down = true, spans = p0_spans[:], rules = p0_rules[:], images = p0_imgs[:]},
		{page_index = 1, width = 612, height = 792, coords_top_down = true, spans = p1_spans[:]},
		{page_index = 2, width = 612, height = 792, coords_top_down = true, spans = p2_spans[:]},
	}

	sdoc, err := sem.reconstruct_document(pages[:])
	testing.expect_value(t, err, sem.Error.None)
	defer sem.free_semantic_document(&sdoc)

	// Header & footer suppressed across all 3 pages (6 spans total)
	testing.expect_value(t, sdoc.suppressed_hf_count, 6)

	// Check page 0 reading order:
	// 0: Heading "Universal PDF Accessibility"
	// 1: Paragraph "Left column line one. Left column line two."
	// 2: Paragraph "Right column line one. Right column line two."
	// 3: Table [Metric, Score] / [WCAG, AAA]
	// 4: Paragraph with <sub>2</sub> and <sup>2</sup>
	// 5: List (2 items)
	// 6: Figure
	// 7: Page 1 Paragraph
	// 8: Page 2 Paragraph
	testing.expect(t, len(sdoc.blocks) >= 9)
	testing.expect_value(t, sdoc.blocks[0].kind, sem.Block_Kind.Heading)
	testing.expect_value(t, sdoc.blocks[0].heading_level, 1)
	testing.expect_value(t, sdoc.blocks[1].kind, sem.Block_Kind.Paragraph)
	testing.expect_value(t, sdoc.blocks[1].text, "Left column line one. Left column line two.")
	testing.expect_value(t, sdoc.blocks[2].kind, sem.Block_Kind.Paragraph)
	testing.expect_value(t, sdoc.blocks[2].text, "Right column line one. Right column line two.")
	testing.expect_value(t, sdoc.blocks[3].kind, sem.Block_Kind.Table)
	testing.expect_value(t, len(sdoc.blocks[3].table_rows), 2)
	testing.expect_value(t, sdoc.blocks[3].table_rows[0].cells[0].text, "Metric")
	testing.expect_value(t, sdoc.blocks[3].table_rows[1].cells[1].text, "AAA")
	testing.expect_value(t, sdoc.blocks[4].kind, sem.Block_Kind.Paragraph)
	testing.expect_value(t, sdoc.blocks[5].kind, sem.Block_Kind.List)
	testing.expect_value(t, len(sdoc.blocks[5].list_items), 2)
	testing.expect_value(t, sdoc.blocks[6].kind, sem.Block_Kind.Figure)

	html := sem.export_html_aria(&sdoc)
	defer delete(html)
	testing.expect(t, strings.contains(html, "<h1><strong>Universal PDF Accessibility</strong></h1>"))
	testing.expect(t, strings.contains(html, "Water is H<sub>2</sub>O and mc<sup>2</sup>"))
	testing.expect(t, strings.contains(html, "<th scope=\"col\">Metric</th>"))
	testing.expect(t, strings.contains(html, "<ul>"))
	// XSS escaping & header/footer suppression verified
	testing.expect(t, strings.contains(html, "&lt;script&gt;body&lt;/script&gt;"))
	testing.expect(t, !strings.contains(html, "<script>"))
	testing.expect(t, !strings.contains(html, "Journal of Accessibility"))

	md := sem.export_markdown(&sdoc)
	defer delete(md)
	testing.expect(t, strings.contains(md, "# Universal PDF Accessibility"))
	testing.expect(t, strings.contains(md, "| Metric | Score |"))
	testing.expect(t, strings.contains(md, "Water is H~2~O and mc^2^"))

	json := sem.export_json_ld(&sdoc)
	defer delete(json)
	testing.expect(t, strings.contains(json, "\"@type\": \"DigitalDocument\""))
	testing.expect(t, strings.contains(json, "\\\"quoted\\\""))
}

@(test)
test_layout_ruleless_aligned_table :: proc(t: ^testing.T) {
	// Rule-less 4x3 table must stay intact as a Table rather than being column-split by X-Cut.
	spans := [?]sem.Text_Span{
		{text = "Item",   bbox = {40,  100, 90,  112}, font_size = 11, is_bold = true},
		{text = "Qty",    bbox = {200, 100, 230, 112}, font_size = 11, is_bold = true},
		{text = "Price",  bbox = {340, 100, 390, 112}, font_size = 11, is_bold = true},

		{text = "Apple",  bbox = {40,  125, 90,  137}, font_size = 11},
		{text = "3",      bbox = {200, 125, 220, 137}, font_size = 11},
		{text = "$1.50",  bbox = {340, 125, 390, 137}, font_size = 11},

		{text = "Orange", bbox = {40,  150, 95,  162}, font_size = 11},
		{text = "5",      bbox = {200, 150, 220, 162}, font_size = 11},
		{text = "$2.00",  bbox = {340, 150, 390, 162}, font_size = 11},

		{text = "Pear",   bbox = {40,  175, 80,  187}, font_size = 11},
		{text = "2",      bbox = {200, 175, 220, 187}, font_size = 11},
		{text = "$1.20",  bbox = {340, 175, 390, 187}, font_size = 11},
	}
	pages := [?]sem.Page_Input{
		{page_index = 0, width = 612, height = 792, coords_top_down = true, spans = spans[:]},
	}

	sdoc, err := sem.reconstruct_document(pages[:])
	testing.expect_value(t, err, sem.Error.None)
	defer sem.free_semantic_document(&sdoc)

	testing.expect_value(t, len(sdoc.blocks), 1)
	testing.expect_value(t, sdoc.blocks[0].kind, sem.Block_Kind.Table)
	testing.expect_value(t, len(sdoc.blocks[0].table_rows), 4)
	testing.expect_value(t, len(sdoc.blocks[0].table_rows[0].cells), 3)
	testing.expect_value(t, sdoc.blocks[0].table_rows[2].cells[0].text, "Orange")
	testing.expect_value(t, sdoc.blocks[0].table_rows[3].cells[2].text, "$1.20")
}

@(test)
test_layout_ordered_list_and_code_block :: proc(t: ^testing.T) {
	spans := [?]sem.Text_Span{
		{text = "1. Prepare input",   bbox = {40, 100, 180, 112}, font_size = 11},
		{text = "2. Verify output",   bbox = {40, 120, 180, 132}, font_size = 11},
		{text = "fn main() {}",       bbox = {40, 170, 160, 182}, font_size = 10, is_monospaced = true},
		{text = "return 0",           bbox = {40, 186, 130, 198}, font_size = 10, is_monospaced = true},
	}
	pages := [?]sem.Page_Input{
		{page_index = 0, width = 612, height = 792, coords_top_down = true, spans = spans[:]},
	}
	sdoc, err := sem.reconstruct_document(pages[:])
	testing.expect_value(t, err, sem.Error.None)
	defer sem.free_semantic_document(&sdoc)

	testing.expect_value(t, len(sdoc.blocks), 2)
	testing.expect_value(t, sdoc.blocks[0].kind, sem.Block_Kind.List)
	testing.expect(t, sdoc.blocks[0].ordered_list)
	testing.expect_value(t, len(sdoc.blocks[0].list_items), 2)
	testing.expect_value(t, sdoc.blocks[1].kind, sem.Block_Kind.Code)

	md := sem.export_markdown(&sdoc)
	defer delete(md)
	testing.expect(t, strings.contains(md, "1. Prepare input"))
	testing.expect(t, strings.contains(md, "2. Verify output"))
	testing.expect(t, strings.contains(md, "```"))
}
