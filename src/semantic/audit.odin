package haydee_semantic

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import pdf "../../src/pdf"

@(private)
srgb_rel_lum_f64 :: proc "contextless" (rgb: [3]f64) -> f64 {
	lin :: proc "contextless" (c: f64) -> f64 {
		v := clamp(c, 0.0, 1.0)
		if v <= 0.04045 {
			return v / 12.92
		}
		return math.pow((v + 0.055) / 1.055, 2.4)
	}
	return 0.2126 * lin(rgb[0]) + 0.7152 * lin(rgb[1]) + 0.0722 * lin(rgb[2])
}

@(private)
wcag_contrast_ratio_f64 :: proc "contextless" (fg, bg: [3]f64) -> f64 {
	l1 := srgb_rel_lum_f64(fg)
	l2 := srgb_rel_lum_f64(bg)
	hi := max(l1, l2)
	lo := min(l1, l2)
	return (hi + 0.05) / (lo + 0.05)
}

@(private="file")
audit_page_fonts :: proc(
	pdf_doc: ^pdf.Document,
	pi: i64,
	checked_fonts: ^map[u32]struct{},
	issues: ^[dynamic]Audit_Issue,
	report: ^Audit_Report,
	allocator: mem.Allocator,
) {
	pinfo, perr := pdf.get_page(pdf_doc, pi, context.temp_allocator)
	if perr != .None {
		return
	}
	defer pdf.free_page_info(&pinfo, context.temp_allocator)
	res_dict, has_res := pinfo.resources.(pdf.Dict)
	if !has_res { return }
	font_val, has_font := pdf.dict_get(res_dict, "Font")
	if !has_font { return }

	var_fobj: pdf.Object
	fdict: pdf.Dict
	f_owned := false
	if fref, is_ref := font_val.(pdf.Obj_Ref); is_ref {
		if ro, rerr := pdf.resolve_object(pdf_doc, fref, context.temp_allocator); rerr == .None {
			var_fobj = ro
			f_owned = true
			if d, ok_d := ro.(pdf.Dict); ok_d { fdict = d }
		}
	} else if d, ok_d := font_val.(pdf.Dict); ok_d {
		fdict = d
	}
	defer if f_owned { pdf.free_object(&var_fobj, context.temp_allocator) }

	for entry in fdict.entries {
		fref, is_ref := entry.value.(pdf.Obj_Ref)
		if is_ref {
			if fref.num in checked_fonts^ { continue }
			checked_fonts^[fref.num] = {}
			fo, ferr := pdf.resolve_object(pdf_doc, fref, context.temp_allocator)
			if ferr != .None { continue }
			if fd, ok_fd := fo.(pdf.Dict); ok_fd {
				if font_needs_tounicode_audit(fd) {
					report.missing_tounicode_fonts += 1
					append(issues, Audit_Issue{
						severity   = .Warning,
						category   = .Missing_ToUnicode,
						page_index = pi,
						detail     = clone_str(fmt.tprintf("Font /%s lacks /ToUnicode CMap", entry.key), allocator),
					})
				}
			}
			pdf.free_object(&fo, context.temp_allocator)
		} else if fd, ok_fd := entry.value.(pdf.Dict); ok_fd {
			if font_needs_tounicode_audit(fd) {
				report.missing_tounicode_fonts += 1
				append(issues, Audit_Issue{
					severity   = .Warning,
					category   = .Missing_ToUnicode,
					page_index = pi,
					detail     = clone_str(fmt.tprintf("Inline font /%s lacks /ToUnicode CMap", entry.key), allocator),
				})
			}
		}
	}
}

// audit_document inspects PDF metadata, StructTreeRoot, fonts (/ToUnicode), captured page signals,
// contrast ratios, and structural anomalies to emit an accessibility & health Audit_Report.
audit_document :: proc(
	pdf_doc: ^pdf.Document,
	pages: []Page_Input = nil,
	extra: Audit_Signals = {},
	allocator := context.allocator,
) -> (report: Audit_Report, err: Error) {
	issues := make([dynamic]Audit_Issue, 0, 16, allocator)

	if pdf_doc != nil {
		report.is_encrypted = pdf_doc.security.enabled
		if pdf_doc.security.enabled && (u32(pdf_doc.security.p) & (1 << 4)) == 0 {
			// Bit 5 (0-indexed bit 4) in PDF /P restricts text/accessibility extraction
			append(&issues, Audit_Issue{
				severity   = .Warning,
				category   = .Encrypted_Restrictions,
				page_index = -1,
				detail     = clone_str("Document permission flags restrict content copying/accessibility bit", allocator),
			})
		}

		tree, serr := read_struct_tree(pdf_doc, DEFAULT_STRUCT_READ_OPTIONS, context.temp_allocator)
		if serr == .None {
			defer free_struct_tree(&tree, context.temp_allocator)
			report.has_struct_tree = tree.present
			report.is_marked = tree.marked
			if len(tree.lang) > 0 {
				report.has_lang = true
				report.lang = clone_str(tree.lang, allocator)
			}
			if tree.had_cycle {
				report.struct_cycles += 1
				append(&issues, Audit_Issue{
					severity   = .Error,
					category   = .Struct_Cycle,
					page_index = -1,
					detail     = clone_str("Cyclic reference detected in StructTreeRoot", allocator),
				})
			}
			for el in tree.elements {
				if el.role == "Figure" && len(strings.trim_space(el.alt_text)) == 0 {
					report.missing_alt_count += 1
					append(&issues, Audit_Issue{
						severity   = .Warning,
						category   = .Missing_Alt_Text,
						page_index = -1,
						detail     = clone_str("Tagged Figure element lacks /Alt description", allocator),
					})
				}
			}
		}

		if !report.has_struct_tree {
			append(&issues, Audit_Issue{
				severity   = .Warning,
				category   = .Missing_Struct_Tree,
				page_index = -1,
				detail     = clone_str("Document lacks StructTreeRoot (untagged PDF)", allocator),
			})
		}
		if !report.is_marked {
			append(&issues, Audit_Issue{
				severity   = .Info,
				category   = .Not_Marked,
				page_index = -1,
				detail     = clone_str("Catalog /MarkInfo /Marked is missing or false", allocator),
			})
		}
		if !report.has_lang {
			append(&issues, Audit_Issue{
				severity   = .Warning,
				category   = .Missing_Lang,
				page_index = -1,
				detail     = clone_str("Catalog lacks /Lang document language tag", allocator),
			})
		}

		// Inspect page font resources for missing /ToUnicode (bounded scan, cycle-safe)
		checked_fonts := make(map[u32]struct{}, 32, context.temp_allocator)
		defer delete(checked_fonts)
		scan_pages := min(pdf.page_count(pdf_doc), i64(128))
		for pi := i64(0); pi < scan_pages; pi += 1 {
			audit_page_fonts(pdf_doc, pi, &checked_fonts, &issues, &report, allocator)
		}
	}

	// Inspect extracted Page_Input signals (missing ToUnicode spans, outlined text, alt text, WCAG contrast)
	for p in pages {
		if p.outlined_glyphs > 0 && len(p.spans) == 0 {
			report.outlined_glyph_count += p.outlined_glyphs
			append(&issues, Audit_Issue{
				severity   = .Warning,
				category   = .Outlined_Text,
				page_index = p.page_index,
				detail     = clone_str(fmt.tprintf("Page %d has %d vector outlines with no extractable text spans", p.page_index + 1, p.outlined_glyphs), allocator),
			})
		}
		for s in p.spans {
			if s.missing_to_unicode {
				report.missing_tounicode_fonts += 1
				append(&issues, Audit_Issue{
					severity   = .Warning,
					category   = .Missing_ToUnicode,
					page_index = p.page_index,
					detail     = clone_str(fmt.tprintf("Text span on page %d uses font '%s' without ToUnicode mapping", p.page_index + 1, s.font_name), allocator),
				})
			}
			if s.has_bg {
				cr := wcag_contrast_ratio_f64(s.fg_rgb, s.bg_rgb)
				thresh := 3.0 if s.font_size >= 18.0 || (s.is_bold && s.font_size >= 14.0) else 4.5
				if cr < thresh {
					report.low_contrast_count += 1
					append(&issues, Audit_Issue{
						severity   = .Warning,
						category   = .Low_Contrast,
						page_index = p.page_index,
						detail     = clone_str(fmt.tprintf("Low contrast ratio %.2f:1 (< %.1f:1) on page %d", cr, thresh, p.page_index + 1), allocator),
					})
				}
			}
		}
		for img in p.images {
			if len(strings.trim_space(img.alt_text)) == 0 {
				report.missing_alt_count += 1
				append(&issues, Audit_Issue{
					severity   = .Warning,
					category   = .Missing_Alt_Text,
					page_index = p.page_index,
					detail     = clone_str(fmt.tprintf("Image on page %d lacks /Alt text", p.page_index + 1), allocator),
				})
			}
		}
	}

	if extra.repaired_anomalies > 0 {
		for note in extra.anomaly_notes {
			append(&issues, Audit_Issue{
				severity   = .Info,
				category   = .Stream_Or_XRef_Anomaly,
				page_index = -1,
				detail     = clone_str(note, allocator),
			})
		}
	}

	if len(issues) > 0 {
		report.issues = issues[:]
	} else {
		delete(issues)
	}
	return report, .None
}

@(private)
font_needs_tounicode_audit :: proc(fd: pdf.Dict) -> bool {
	if _, has_tu := pdf.dict_get(fd, "ToUnicode"); has_tu {
		return false
	}
	subtype, _ := pdf.dict_get_name(fd, "Subtype")
	if subtype == "Type0" || subtype == "Type3" {
		return true
	}
	// If Encoding is omitted or custom dict, or non-standard Type1/TrueType without known encoding, flag it
	enc, has_enc := pdf.dict_get(fd, "Encoding")
	if !has_enc {
		return true
	}
	if nm, is_nm := enc.(pdf.Name); is_nm {
		s := string(nm)
		if s == "WinAnsiEncoding" || s == "MacRomanEncoding" || s == "StandardEncoding" || s == "PDFDocEncoding" {
			return false
		}
	}
	return true
}

audit_report_to_json :: proc(report: ^Audit_Report, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	strings.write_string(&sb, "{\n")
	fmt.sbprintf(&sb, "  \"hasStructTree\": %s,\n", "true" if report.has_struct_tree else "false")
	fmt.sbprintf(&sb, "  \"isMarked\": %s,\n", "true" if report.is_marked else "false")
	fmt.sbprintf(&sb, "  \"hasLang\": %s,\n", "true" if report.has_lang else "false")
	strings.write_string(&sb, "  \"lang\": ")
	write_json_escaped(&sb, report.lang)
	strings.write_string(&sb, ",\n")
	fmt.sbprintf(&sb, "  \"isEncrypted\": %s,\n", "true" if report.is_encrypted else "false")
	fmt.sbprintf(&sb, "  \"missingToUnicodeFonts\": %d,\n", report.missing_tounicode_fonts)
	fmt.sbprintf(&sb, "  \"outlinedGlyphCount\": %d,\n", report.outlined_glyph_count)
	fmt.sbprintf(&sb, "  \"missingAltCount\": %d,\n", report.missing_alt_count)
	fmt.sbprintf(&sb, "  \"lowContrastCount\": %d,\n", report.low_contrast_count)
	fmt.sbprintf(&sb, "  \"structCycles\": %d,\n", report.struct_cycles)
	strings.write_string(&sb, "  \"issues\": [\n")
	for iss, idx in report.issues {
		sev := "info"
		switch iss.severity {
		case .Info:    sev = "info"
		case .Warning: sev = "warning"
		case .Error:   sev = "error"
		}
		strings.write_string(&sb, "    {\"severity\": \"")
		strings.write_string(&sb, sev)
		fmt.sbprintf(&sb, "\", \"page\": %d, \"detail\": ", iss.page_index)
		write_json_escaped(&sb, iss.detail)
		strings.write_string(&sb, "}")
		if idx + 1 < len(report.issues) { strings.write_byte(&sb, ',') }
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "  ]\n}\n")
	return strings.to_string(sb)
}

free_audit_report :: proc(report: ^Audit_Report, allocator := context.allocator) {
	if report == nil {
		return
	}
	if len(report.lang) > 0 { delete(report.lang, allocator) }
	for iss in report.issues {
		if len(iss.detail) > 0 { delete(iss.detail, allocator) }
	}
	if len(report.issues) > 0 { delete(report.issues, allocator) }
	report^ = {}
}
