package haydee_semantic

import "core:fmt"
import "core:strings"

@(private)
write_html_escaped :: proc(sb: ^strings.Builder, s: string) {
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '&':
			strings.write_string(sb, "&amp;")
		case '<':
			strings.write_string(sb, "&lt;")
		case '>':
			strings.write_string(sb, "&gt;")
		case '"':
			strings.write_string(sb, "&quot;")
		case '\'':
			strings.write_string(sb, "&#39;")
		case:
			strings.write_byte(sb, s[i])
		}
	}
}

@(private)
write_json_escaped :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		switch b {
		case '"':
			strings.write_string(sb, "\\\"")
		case '\\':
			strings.write_string(sb, "\\\\")
		case '\n':
			strings.write_string(sb, "\\n")
		case '\r':
			strings.write_string(sb, "\\r")
		case '\t':
			strings.write_string(sb, "\\t")
		case:
			if b < 0x20 {
				fmt.sbprintf(sb, "\\u%04x", b)
			} else {
				strings.write_byte(sb, b)
			}
		}
	}
	strings.write_byte(sb, '"')
}

@(private)
write_runs_html :: proc(sb: ^strings.Builder, runs: []Inline_Run, fallback: string) {
	if len(runs) == 0 {
		write_html_escaped(sb, fallback)
		return
	}
	for r in runs {
		switch r.style {
		case .Sup:
			strings.write_string(sb, "<sup>")
			write_html_escaped(sb, r.text)
			strings.write_string(sb, "</sup>")
		case .Sub:
			strings.write_string(sb, "<sub>")
			write_html_escaped(sb, r.text)
			strings.write_string(sb, "</sub>")
		case .Normal:
			if r.bold { strings.write_string(sb, "<strong>") }
			if r.italic { strings.write_string(sb, "<em>") }
			write_html_escaped(sb, r.text)
			if r.italic { strings.write_string(sb, "</em>") }
			if r.bold { strings.write_string(sb, "</strong>") }
		}
	}
}

@(private)
write_runs_markdown :: proc(sb: ^strings.Builder, runs: []Inline_Run, fallback: string) {
	if len(runs) == 0 {
		strings.write_string(sb, fallback)
		return
	}
	for r in runs {
		switch r.style {
		case .Sup:
			strings.write_string(sb, "^")
			strings.write_string(sb, r.text)
			strings.write_string(sb, "^")
		case .Sub:
			strings.write_string(sb, "~")
			strings.write_string(sb, r.text)
			strings.write_string(sb, "~")
		case .Normal:
			strings.write_string(sb, r.text)
		}
	}
}

// export_html_aria serializes Semantic_Document to accessible HTML5 + ARIA landmarks.
export_html_aria :: proc(doc: ^Semantic_Document, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	lang := doc.lang if len(doc.lang) > 0 else "und"
	strings.write_string(&sb, "<!DOCTYPE html>\n<html lang=\"")
	write_html_escaped(&sb, lang)
	strings.write_string(&sb, "\">\n<head>\n<meta charset=\"utf-8\">\n<title>")
	write_html_escaped(&sb, doc.title if len(doc.title) > 0 else "Haydee Document")
	strings.write_string(&sb, "</title>\n</head>\n<body>\n<main role=\"main\">\n")

	for b in doc.blocks {
		lang_attr := ""
		if len(b.lang) > 0 && b.lang != lang {
			lang_attr = b.lang
		}
		switch b.kind {
		case .Heading:
			lvl := clamp(b.heading_level, 1, 6)
			fmt.sbprintf(&sb, "<h%d", lvl)
			if len(lang_attr) > 0 {
				strings.write_string(&sb, " lang=\"")
				write_html_escaped(&sb, lang_attr)
				strings.write_byte(&sb, '"')
			}
			strings.write_byte(&sb, '>')
			write_runs_html(&sb, b.runs, b.text)
			fmt.sbprintf(&sb, "</h%d>\n", lvl)
		case .Paragraph:
			strings.write_string(&sb, "<p")
			if len(lang_attr) > 0 {
				strings.write_string(&sb, " lang=\"")
				write_html_escaped(&sb, lang_attr)
				strings.write_byte(&sb, '"')
			}
			strings.write_byte(&sb, '>')
			write_runs_html(&sb, b.runs, b.text)
			strings.write_string(&sb, "</p>\n")
		case .List:
			tag := "ol" if b.ordered_list else "ul"
			fmt.sbprintf(&sb, "<%s>\n", tag)
			for li in b.list_items {
				strings.write_string(&sb, "  <li>")
				write_runs_html(&sb, li.runs, li.text)
				strings.write_string(&sb, "</li>\n")
			}
			fmt.sbprintf(&sb, "</%s>\n", tag)
		case .Table:
			strings.write_string(&sb, "<table role=\"table\">\n")
			has_head := len(b.table_rows) > 0 && len(b.table_rows[0].cells) > 0 && b.table_rows[0].cells[0].is_header
			start_body := 0
			if has_head {
				strings.write_string(&sb, "  <thead>\n    <tr>")
				for c in b.table_rows[0].cells {
					strings.write_string(&sb, "<th scope=\"col\">")
					write_html_escaped(&sb, c.text)
					strings.write_string(&sb, "</th>")
				}
				strings.write_string(&sb, "</tr>\n  </thead>\n")
				start_body = 1
			}
			strings.write_string(&sb, "  <tbody>\n")
			for r := start_body; r < len(b.table_rows); r += 1 {
				strings.write_string(&sb, "    <tr>")
				for c in b.table_rows[r].cells {
					t := "th" if c.is_header else "td"
					fmt.sbprintf(&sb, "<%s>", t)
					write_html_escaped(&sb, c.text)
					fmt.sbprintf(&sb, "</%s>", t)
				}
				strings.write_string(&sb, "</tr>\n")
			}
			strings.write_string(&sb, "  </tbody>\n</table>\n")
		case .Figure:
			strings.write_string(&sb, "<figure role=\"figure\"")
			if len(b.alt_text) > 0 {
				strings.write_string(&sb, " aria-label=\"")
				write_html_escaped(&sb, b.alt_text)
				strings.write_byte(&sb, '"')
			}
			strings.write_byte(&sb, '>')
			if len(b.alt_text) > 0 {
				strings.write_string(&sb, "<img alt=\"")
				write_html_escaped(&sb, b.alt_text)
				strings.write_string(&sb, "\" src=\"\">")
				strings.write_string(&sb, "<figcaption>")
				write_html_escaped(&sb, b.alt_text)
				strings.write_string(&sb, "</figcaption>")
			} else {
				strings.write_string(&sb, "<img alt=\"\" aria-hidden=\"true\" src=\"\">")
			}
			strings.write_string(&sb, "</figure>\n")
		case .Formula:
			strings.write_string(&sb, "<div role=\"math\"")
			if len(b.alt_text) > 0 {
				strings.write_string(&sb, " aria-label=\"")
				write_html_escaped(&sb, b.alt_text)
				strings.write_byte(&sb, '"')
			}
			strings.write_byte(&sb, '>')
			write_html_escaped(&sb, b.alt_text if len(b.alt_text) > 0 else b.text)
			strings.write_string(&sb, "</div>\n")
		case .BlockQuote:
			strings.write_string(&sb, "<blockquote>")
			write_html_escaped(&sb, b.text)
			strings.write_string(&sb, "</blockquote>\n")
		case .Code:
			strings.write_string(&sb, "<pre><code>")
			write_html_escaped(&sb, b.text)
			strings.write_string(&sb, "</code></pre>\n")
		}
	}

	strings.write_string(&sb, "</main>\n</body>\n</html>\n")
	return strings.to_string(sb)
}

// export_markdown serializes Semantic_Document to accessible Markdown.
export_markdown :: proc(doc: ^Semantic_Document, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	for b, bi in doc.blocks {
		if bi > 0 {
			strings.write_byte(&sb, '\n')
		}
		switch b.kind {
		case .Heading:
			lvl := clamp(b.heading_level, 1, 6)
			for i := 0; i < lvl; i += 1 {
				strings.write_byte(&sb, '#')
			}
			strings.write_byte(&sb, ' ')
			write_runs_markdown(&sb, b.runs, b.text)
			strings.write_byte(&sb, '\n')
		case .Paragraph:
			write_runs_markdown(&sb, b.runs, b.text)
			strings.write_byte(&sb, '\n')
		case .List:
			for li, idx in b.list_items {
				if b.ordered_list {
					fmt.sbprintf(&sb, "%d. %s\n", idx + 1, li.text)
				} else {
					fmt.sbprintf(&sb, "- %s\n", li.text)
				}
			}
		case .Table:
			if len(b.table_rows) > 0 {
				ncols := len(b.table_rows[0].cells)
				for r, ri in b.table_rows {
					strings.write_byte(&sb, '|')
					for c in r.cells {
						strings.write_byte(&sb, ' ')
						strings.write_string(&sb, c.text)
						strings.write_string(&sb, " |")
					}
					strings.write_byte(&sb, '\n')
					if ri == 0 && ncols > 0 {
						strings.write_byte(&sb, '|')
						for _ in 0..<ncols {
							strings.write_string(&sb, " --- |")
						}
						strings.write_byte(&sb, '\n')
					}
				}
			}
		case .Figure:
			if len(b.alt_text) > 0 {
				fmt.sbprintf(&sb, "![%s](figure)\n", b.alt_text)
			} else {
				strings.write_string(&sb, "![Figure without alt text](figure)\n")
			}
		case .Formula:
			fmt.sbprintf(&sb, "$$%s$$\n", b.alt_text if len(b.alt_text) > 0 else b.text)
		case .BlockQuote:
			fmt.sbprintf(&sb, "> %s\n", b.text)
		case .Code:
			fmt.sbprintf(&sb, "```\n%s\n```\n", b.text)
		}
	}

	return strings.to_string(sb)
}

// export_json_ld serializes Semantic_Document to TTS/Braille-ready JSON-LD.
export_json_ld :: proc(doc: ^Semantic_Document, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	strings.write_string(&sb, "{\n")
	strings.write_string(&sb, "  \"@context\": \"https://schema.org\",\n")
	strings.write_string(&sb, "  \"@type\": \"DigitalDocument\",\n")
	strings.write_string(&sb, "  \"name\": ")
	write_json_escaped(&sb, doc.title if len(doc.title) > 0 else "Untitled")
	strings.write_string(&sb, ",\n")
	strings.write_string(&sb, "  \"inLanguage\": ")
	write_json_escaped(&sb, doc.lang if len(doc.lang) > 0 else "und")
	strings.write_string(&sb, ",\n")
	fmt.sbprintf(&sb, "  \"fromStructTree\": %s,\n", "true" if doc.from_struct else "false")
	fmt.sbprintf(&sb, "  \"suppressedHeaderFooterCount\": %d,\n", doc.suppressed_hf_count)
	strings.write_string(&sb, "  \"readingOrder\": [\n")

	for b, bi in doc.blocks {
		strings.write_string(&sb, "    {\n")
		kind_str := "paragraph"
		switch b.kind {
		case .Heading:    kind_str = "heading"
		case .Paragraph:  kind_str = "paragraph"
		case .List:       kind_str = "list"
		case .Table:      kind_str = "table"
		case .Figure:     kind_str = "figure"
		case .Formula:    kind_str = "formula"
		case .BlockQuote: kind_str = "blockquote"
		case .Code:       kind_str = "code"
		}
		fmt.sbprintf(&sb, "      \"type\": \"%s\",\n", kind_str)
		fmt.sbprintf(&sb, "      \"page\": %d,\n", b.page_index + 1)
		if b.kind == .Heading {
			fmt.sbprintf(&sb, "      \"level\": %d,\n", b.heading_level)
		}
		fmt.sbprintf(&sb, "      \"bbox\": [%.3f, %.3f, %.3f, %.3f]", b.bbox.x0, b.bbox.y0, b.bbox.x1, b.bbox.y1)
		if len(b.text) > 0 {
			strings.write_string(&sb, ",\n      \"text\": ")
			write_json_escaped(&sb, b.text)
		}
		if len(b.alt_text) > 0 {
			strings.write_string(&sb, ",\n      \"altText\": ")
			write_json_escaped(&sb, b.alt_text)
		}
		if len(b.list_items) > 0 {
			fmt.sbprintf(&sb, ",\n      \"ordered\": %s", "true" if b.ordered_list else "false")
			strings.write_string(&sb, ",\n      \"items\": [")
			for li, lidx in b.list_items {
				if lidx > 0 { strings.write_string(&sb, ", ") }
				write_json_escaped(&sb, li.text)
			}
			strings.write_byte(&sb, ']')
		}
		if len(b.table_rows) > 0 {
			strings.write_string(&sb, ",\n      \"rows\": [\n")
			for r, ridx in b.table_rows {
				strings.write_string(&sb, "        [")
				for c, cidx in r.cells {
					if cidx > 0 { strings.write_string(&sb, ", ") }
					write_json_escaped(&sb, c.text)
				}
				strings.write_byte(&sb, ']')
				if ridx + 1 < len(b.table_rows) { strings.write_byte(&sb, ',') }
				strings.write_byte(&sb, '\n')
			}
			strings.write_string(&sb, "      ]")
		}
		strings.write_string(&sb, "\n    }")
		if bi + 1 < len(doc.blocks) {
			strings.write_byte(&sb, ',')
		}
		strings.write_byte(&sb, '\n')
	}

	strings.write_string(&sb, "  ]\n}\n")
	return strings.to_string(sb)
}
