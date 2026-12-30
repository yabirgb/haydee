package haydee_cli

import "core:fmt"
import "core:image"
import "core:image/netpbm"
import "core:io"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import eng "../engine"
import pdf "../pdf"
import perc "../perceptual"
import raster "../raster"
import sem "../semantic"

HAYDEE_VERSION :: "0.2.0"

// Optional hook allowing src/engine to supply extracted Text_Spans, Vector_Rules, and Image_Regions
// for untagged PDFs (or MCID-tagged spans when StructTreeRoot is present).
Untagged_Page_Sampler :: #type proc(
	doc: ^pdf.Document,
	page_index: i64,
	ctx: rawptr,
	allocator := context.allocator,
) -> (page: sem.Page_Input, ok: bool)

Extract_Format :: enum {
	HTML_ARIA,
	Markdown,
	JSON_LD,
}

Lens_Mode :: enum {
	None,
	Protanopia,
	Deuteranopia,
	Tritanopia,
	WCAG_AAA,
	EInk,
}

Command_Kind :: enum {
	Help,
	Version,
	Info,
	Audit,
	Extract,
	Lens,
	Render,
}

Parsed_Args :: struct {
	cmd:         Command_Kind,
	input_path:  string,
	output_path: string,
	password:    string,
	json_out:    bool,
	format:      Extract_Format,
	lens_mode:   Lens_Mode,
	bg_rgb:      [3]u8,
	eink_levels: int,
	page_num:    i64, // 1-based for render
	size_px:     int,
}

print_usage :: proc(w: io.Writer) {
	fmt.wprintln(w, "Haydee PDF Reader & Universal Accessibility Engine", HAYDEE_VERSION)
	fmt.wprintln(w, "Usage:")
	fmt.wprintln(w, "  haydee info <file.pdf> [--json] [--password <pw>]")
	fmt.wprintln(w, "  haydee audit <file.pdf> [--json] [--password <pw>]")
	fmt.wprintln(w, "  haydee extract <file.pdf> [--format html-aria|markdown|json-ld] [--out <path>] [--password <pw>]")
	fmt.wprintln(w, "  haydee lens <in.ppm> <out.ppm> --mode protanopia|deuteranopia|tritanopia|wcag-aaa|eink [--bg R,G,B] [--levels N]")
	fmt.wprintln(w, "  haydee render <file.pdf> [--page N] [--side PX] [--mode normal|protanopia|deuteranopia|tritanopia|wcag-aaa|eink] [--out <file.ppm>] [--bg R,G,B] [--levels N] [--password <pw>]")
}

parse_lens_mode :: proc(s: string) -> (Lens_Mode, bool) {
	switch s {
	case "none", "normal": return .None, true
	case "protanopia":     return .Protanopia, true
	case "deuteranopia":   return .Deuteranopia, true
	case "tritanopia":     return .Tritanopia, true
	case "wcag-aaa":       return .WCAG_AAA, true
	case "eink":           return .EInk, true
	}
	return .None, false
}

parse_bg_rgb :: proc(s: string) -> ([3]u8, bool) {
	parts := strings.split(s, ",", context.temp_allocator)
	defer delete(parts, context.temp_allocator)
	if len(parts) != 3 {
		return {}, false
	}
	out: [3]u8
	for p, i in parts {
		v, ok := strconv.parse_int(strings.trim_space(p), 10)
		if !ok || v < 0 || v > 255 {
			return {}, false
		}
		out[i] = u8(v)
	}
	return out, true
}

// parse_args parses CLI arguments (excluding argv[0]).
parse_args :: proc(args: []string) -> (res: Parsed_Args, err_msg: string, ok: bool) {
	res.format = .HTML_ARIA
	res.bg_rgb = {255, 255, 255}
	res.eink_levels = 2
	res.page_num = 1
	res.size_px = 1000

	if len(args) == 0 {
		res.cmd = .Help
		return res, "", true
	}

	sub := args[0]
	switch sub {
	case "-h", "--help", "help":
		res.cmd = .Help
		return res, "", true
	case "-v", "--version", "version":
		res.cmd = .Version
		return res, "", true
	case "info":
		res.cmd = .Info
	case "audit":
		res.cmd = .Audit
	case "extract":
		res.cmd = .Extract
	case "lens":
		res.cmd = .Lens
	case "render":
		res.cmd = .Render
	case:
		return {}, fmt.tprintf("Unknown subcommand: %s", sub), false
	}

	pos_count := 0
	has_lens_mode := false
	i := 1
	for i < len(args) {
		a := args[i]
		if a == "-h" || a == "--help" {
			res.cmd = .Help
			return res, "", true
		}
		if a == "--json" {
			res.json_out = true
			i += 1
			continue
		}
		if a == "--password" {
			if i + 1 >= len(args) { return {}, "Missing value for --password", false }
			res.password = args[i + 1]
			i += 2
			continue
		}
		if a == "--format" {
			if i + 1 >= len(args) { return {}, "Missing value for --format", false }
			switch args[i + 1] {
			case "html-aria": res.format = .HTML_ARIA
			case "markdown":  res.format = .Markdown
			case "json-ld":   res.format = .JSON_LD
			case:
				return {}, fmt.tprintf("Unsupported format: %s", args[i + 1]), false
			}
			i += 2
			continue
		}
		if a == "--out" || a == "-o" {
			if i + 1 >= len(args) { return {}, "Missing value for --out", false }
			res.output_path = args[i + 1]
			i += 2
			continue
		}
		if a == "--mode" {
			if i + 1 >= len(args) { return {}, "Missing value for --mode", false }
			m, mok := parse_lens_mode(args[i + 1])
			if !mok {
				return {}, fmt.tprintf("Unsupported --mode: %s", args[i + 1]), false
			}
			res.lens_mode = m
			has_lens_mode = true
			i += 2
			continue
		}
		if a == "--bg" {
			if i + 1 >= len(args) { return {}, "Missing value for --bg", false }
			rgb, rok := parse_bg_rgb(args[i + 1])
			if !rok {
				return {}, "Invalid --bg value (expected R,G,B in 0..255)", false
			}
			res.bg_rgb = rgb
			i += 2
			continue
		}
		if a == "--levels" {
			if i + 1 >= len(args) { return {}, "Missing value for --levels", false }
			lv, lok := strconv.parse_int(args[i + 1], 10)
			if !lok || lv < 2 || lv > 256 {
				return {}, "Invalid --levels value (expected integer in 2..256)", false
			}
			res.eink_levels = lv
			i += 2
			continue
		}
		if a == "--page" {
			if i + 1 >= len(args) { return {}, "Missing value for --page", false }
			pn, pok := strconv.parse_i64(args[i + 1], 10)
			if !pok || pn < 1 {
				return {}, "Invalid --page value (expected >= 1)", false
			}
			res.page_num = pn
			i += 2
			continue
		}
		if a == "--side" || a == "--size" {
			if i + 1 >= len(args) { return {}, fmt.tprintf("Missing value for %s", a), false }
			sz, sok := strconv.parse_int(args[i + 1], 10)
			if !sok || sz < 1 || sz > 65535 {
				return {}, "Invalid --side/--size value (expected 1..65535)", false
			}
			res.size_px = sz
			i += 2
			continue
		}
		if strings.has_prefix(a, "-") {
			return {}, fmt.tprintf("Unknown flag: %s", a), false
		}

		if pos_count == 0 {
			res.input_path = a
		} else if pos_count == 1 && res.cmd == .Lens {
			res.output_path = a
		} else {
			return {}, fmt.tprintf("Unexpected positional argument: %s", a), false
		}
		pos_count += 1
		i += 1
	}

	switch res.cmd {
	case .Info, .Audit, .Extract, .Render:
		if len(res.input_path) == 0 {
			return {}, "Missing <file.pdf> argument", false
		}
	case .Lens:
		if len(res.input_path) == 0 || len(res.output_path) == 0 {
			return {}, "Missing <in.ppm> <out.ppm> arguments", false
		}
		if !has_lens_mode || res.lens_mode == .None {
			return {}, "Missing or invalid --mode for lens command", false
		}
	case .Help, .Version:
	}

	return res, "", true
}

run_cli :: proc(
	args: []string,
	stdout, stderr: io.Writer,
	sampler: Untagged_Page_Sampler = nil,
	sampler_ctx: rawptr = nil,
) -> int {
	parsed, err_msg, ok := parse_args(args)
	if !ok {
		fmt.wprintln(stderr, "Error:", err_msg)
		print_usage(stderr)
		return 2
	}

	switch parsed.cmd {
	case .Help:
		print_usage(stdout)
		return 0
	case .Version:
		fmt.wprintfln(stdout, "haydee %s", HAYDEE_VERSION)
		return 0
	case .Info:
		return cmd_info(parsed, stdout, stderr)
	case .Audit:
		return cmd_audit(parsed, stdout, stderr, sampler, sampler_ctx)
	case .Extract:
		return cmd_extract(parsed, stdout, stderr, sampler, sampler_ctx)
	case .Lens:
		return cmd_lens(parsed, stdout, stderr)
	case .Render:
		return cmd_render(parsed, stdout, stderr)
	}
	return 2
}

@(private)
open_pdf_with_opts :: proc(path, password: string, stderr: io.Writer) -> (pdf.Document, bool) {
	opts := pdf.DEFAULT_OPEN_OPTIONS
	opts.password = password
	doc, err := pdf.open_file(path, opts)
	if err != .None {
		fmt.wprintfln(stderr, "Error opening %s: %v", path, err)
		return {}, false
	}
	return doc, true
}

@(private)
cmd_info :: proc(p: Parsed_Args, stdout, stderr: io.Writer) -> int {
	doc, ok := open_pdf_with_opts(p.input_path, p.password, stderr)
	if !ok {
		return 1
	}
	defer pdf.close(&doc)

	pages := pdf.page_count(&doc)
	has_box := false
	mbox: [4]f64
	cbox: [4]f64
	rot: i32 = 0
	if pages > 0 {
		pg, perr := pdf.get_page(&doc, 0, context.temp_allocator)
		if perr == .None {
			has_box = pg.has_media_box
			mbox = pg.media_box
			cbox = pg.crop_box
			rot = pg.rotate
			pdf.free_page_info(&pg, context.temp_allocator)
		}
	}

	// O(1) accessibility metadata inspection directly from Catalog
	has_struct := false
	is_marked := false
	lang := ""
	cat_obj, cerr := pdf.resolve_object(&doc, doc.root_ref, context.temp_allocator)
	if cerr == .None {
		defer pdf.free_object(&cat_obj, context.temp_allocator)
		if cd, is_cd := cat_obj.(pdf.Dict); is_cd {
			if _, ok_st := pdf.dict_get(cd, "StructTreeRoot"); ok_st {
				has_struct = true
			}
			if ls, ok_l := pdf.dict_get_string(cd, "Lang"); ok_l {
				lang = sem.decode_pdf_text_string(ls.bytes, context.temp_allocator)
			}
			if mi, ok_mi := pdf.dict_get(cd, "MarkInfo"); ok_mi {
				if mid, ok_d := mi.(pdf.Dict); ok_d {
					if m, ok_m := pdf.dict_get_bool(mid, "Marked"); ok_m {
						is_marked = m
					}
				} else if miref, ok_r := mi.(pdf.Obj_Ref); ok_r {
					if mo, merr := pdf.resolve_object(&doc, miref, context.temp_allocator); merr == .None {
						defer pdf.free_object(&mo, context.temp_allocator)
						if mid2, ok_d2 := mo.(pdf.Dict); ok_d2 {
							if m, ok_m := pdf.dict_get_bool(mid2, "Marked"); ok_m {
								is_marked = m
							}
						}
					}
				}
			}
		}
	}
	defer if len(lang) > 0 { delete(lang, context.temp_allocator) }

	if p.json_out {
		fmt.wprintf(stdout, "{{\"pdfVersion\":\"%d.%d\",\"pages\":%d,\"encrypted\":%s,\"v\":%d,\"r\":%d,\"hasStructTree\":%s,\"marked\":%s,\"lang\":\"%s\"",
			doc.pdf_major, doc.pdf_minor, pages,
			"true" if doc.security.enabled else "false", doc.security.v, doc.security.r,
			"true" if has_struct else "false",
			"true" if is_marked else "false",
			lang)
		if has_box {
			fmt.wprintf(stdout, ",\"page1MediaBox\":[%.2f,%.2f,%.2f,%.2f],\"page1CropBox\":[%.2f,%.2f,%.2f,%.2f],\"page1Rotate\":%d",
				mbox[0], mbox[1], mbox[2], mbox[3], cbox[0], cbox[1], cbox[2], cbox[3], rot)
		}
		fmt.wprintln(stdout, "}")
		return 0
	}

	fmt.wprintfln(stdout, "File:           %s", p.input_path)
	fmt.wprintfln(stdout, "PDF Version:    %d.%d", doc.pdf_major, doc.pdf_minor)
	fmt.wprintfln(stdout, "Pages:          %d", pages)
	if has_box {
		fmt.wprintfln(stdout, "Page 1 Box:     MediaBox=[%.2f, %.2f, %.2f, %.2f] CropBox=[%.2f, %.2f, %.2f, %.2f] Rotate=%d",
			mbox[0], mbox[1], mbox[2], mbox[3], cbox[0], cbox[1], cbox[2], cbox[3], rot)
	}
	if doc.security.enabled {
		fmt.wprintfln(stdout, "Encryption:     Standard V=%d R=%d (%d-bit)", doc.security.v, doc.security.r, doc.security.key_len_bytes * 8)
	} else {
		fmt.wprintln(stdout, "Encryption:     None")
	}
	fmt.wprintfln(stdout, "StructTreeRoot: %s (Marked=%s)", "Yes" if has_struct else "No", "Yes" if is_marked else "No")
	fmt.wprintfln(stdout, "Language:       %s", lang if len(lang) > 0 else "(unspecified)")
	return 0
}

@(private)
Engine_Sampler_Ctx :: struct {
	session:    eng.Render_Session,
	sinks:      [dynamic]eng.Semantic_Sink,
	allocator:  mem.Allocator,
	measure_bg: bool,
}

@(private)
engine_sampler_init :: proc(ctx: ^Engine_Sampler_Ctx, measure_bg: bool, allocator := context.allocator) {
	ctx^ = Engine_Sampler_Ctx{
		sinks      = make([dynamic]eng.Semantic_Sink, 0, 16, allocator),
		allocator  = allocator,
		measure_bg = measure_bg,
	}
	eng.session_init(&ctx.session, allocator)
}

@(private)
engine_sampler_destroy :: proc(ctx: ^Engine_Sampler_Ctx) {
	for &sk in ctx.sinks {
		eng.semantic_sink_destroy(&sk)
	}
	delete(ctx.sinks)
	eng.session_destroy(&ctx.session)
	ctx^ = {}
}

@(private)
sample_span_boundary_bg :: proc(fb: ^raster.Framebuffer, sink: ^eng.Semantic_Sink, bb: sem.Rect_F64) -> ([3]f64, bool) {
	if fb == nil || len(fb.pixels) == 0 || sink == nil || sink.scale_x <= 0.0 || sink.scale_y <= 0.0 {
		return {}, false
	}
	x0 := clamp(int(math.floor(bb.x0 / sink.scale_x)) - 1, 0, fb.width - 1)
	y0 := clamp(int(math.floor(bb.y0 / sink.scale_y)) - 1, 0, fb.height - 1)
	x1 := clamp(int(math.ceil(bb.x1 / sink.scale_x)) + 1, 0, fb.width - 1)
	y1 := clamp(int(math.ceil(bb.y1 / sink.scale_y)) + 1, 0, fb.height - 1)
	xm := clamp((x0 + x1) / 2, 0, fb.width - 1)

	coords := [6][2]int{
		{x0, y0}, {xm, y0}, {x1, y0},
		{x0, y1}, {xm, y1}, {x1, y1},
	}
	Sample :: struct {
		lum: f64,
		rgb: [3]f64,
	}
	samples: [6]Sample
	for pt, i in coords {
		off := pt[1] * fb.stride + pt[0] * 4
		if off + 3 >= len(fb.pixels) {
			return {}, false
		}
		r := f64(fb.pixels[off + 0]) / 255.0
		g := f64(fb.pixels[off + 1]) / 255.0
		b := f64(fb.pixels[off + 2]) / 255.0
		samples[i] = Sample{
			lum = 0.2126 * r + 0.7152 * g + 0.0722 * b,
			rgb = {r, g, b},
		}
	}
	// Insertion sort 6 boundary pixels by luminance and return the upper-median to resist touching glyphs.
	for i := 1; i < len(samples); i += 1 {
		key := samples[i]
		j := i - 1
		for j >= 0 && samples[j].lum > key.lum {
			samples[j + 1] = samples[j]
			j -= 1
		}
		samples[j + 1] = key
	}
	return samples[4].rgb, true
}

@(private)
default_engine_page_sampler :: proc(
	doc: ^pdf.Document,
	page_index: i64,
	raw_ctx: rawptr,
	allocator := context.allocator,
) -> (page: sem.Page_Input, ok: bool) {
	_ = allocator
	if doc == nil || raw_ctx == nil {
		return {}, false
	}
	sctx := cast(^Engine_Sampler_Ctx)raw_ctx

	pg, perr := pdf.get_page(doc, page_index, context.temp_allocator)
	if perr != .None {
		return {}, false
	}
	defer pdf.free_page_info(&pg, context.temp_allocator)

	sink: eng.Semantic_Sink
	eng.semantic_sink_init(&sink, sctx.allocator)
	opts := eng.DEFAULT_RENDER_OPTIONS
	opts.target_side_px = 512
	opts.thread_count = 1
	opts.band_height = 256
	opts.semantic_sink = &sink
	opts.skip_raster = !sctx.measure_bg

	fb: raster.Framebuffer
	_, rerr := eng.session_render_page(&sctx.session, doc, &pg, &fb, opts)
	if rerr != .None {
		eng.semantic_sink_destroy(&sink)
		return {}, false
	}
	defer if !opts.skip_raster {
		raster.framebuffer_destroy(&fb, sctx.allocator)
	}

	if sctx.measure_bg {
		for &sp in sink.spans {
			if bg, has := sample_span_boundary_bg(&fb, &sink, sp.bbox); has {
				sp.bg_rgb = bg
				sp.has_bg = true
			}
		}
	}

	append(&sctx.sinks, sink)
	return eng.semantic_sink_as_page_input(&sctx.sinks[len(sctx.sinks) - 1], page_index, pg.ref.num), true
}

@(private)
struct_tree_uses_mcid :: proc(tree: ^sem.Struct_Tree) -> bool {
	if tree == nil || !tree.present {
		return false
	}
	for ch in tree.root_kids {
		if ch.kind == .MCID {
			return true
		}
	}
	for el in tree.elements {
		for ch in el.children {
			if ch.kind == .MCID {
				return true
			}
		}
	}
	return false
}

@(private)
collect_sampled_pages :: proc(
	doc: ^pdf.Document,
	sampler: Untagged_Page_Sampler,
	sampler_ctx: rawptr,
	max_pages := i64(1024),
	allocator := context.allocator,
) -> []sem.Page_Input {
	if sampler == nil {
		return nil
	}
	cnt := min(pdf.page_count(doc), max_pages)
	if cnt <= 0 {
		return nil
	}
	pages := make([dynamic]sem.Page_Input, 0, int(cnt), allocator)
	for i := i64(0); i < cnt; i += 1 {
		if pg, ok := sampler(doc, i, sampler_ctx, allocator); ok {
			append(&pages, pg)
		}
	}
	if len(pages) == 0 {
		delete(pages)
		return nil
	}
	return pages[:]
}

@(private)
cmd_audit :: proc(
	p: Parsed_Args,
	stdout, stderr: io.Writer,
	sampler: Untagged_Page_Sampler,
	sampler_ctx: rawptr,
) -> int {
	doc, ok := open_pdf_with_opts(p.input_path, p.password, stderr)
	if !ok {
		return 1
	}
	defer pdf.close(&doc)

	use_default := (sampler == nil)
	sctx: Engine_Sampler_Ctx
	if use_default {
		engine_sampler_init(&sctx, true, context.allocator)
	}
	defer if use_default {
		engine_sampler_destroy(&sctx)
	}
	eff_sampler: Untagged_Page_Sampler = sampler
	if use_default {
		eff_sampler = default_engine_page_sampler
	}
	eff_ctx := rawptr(&sctx) if use_default else sampler_ctx
	cap_pages := i64(128) if use_default else i64(1024)

	pages := collect_sampled_pages(&doc, eff_sampler, eff_ctx, cap_pages, context.temp_allocator)
	defer if len(pages) > 0 { delete(pages, context.temp_allocator) }

	rep, aerr := sem.audit_document(&doc, pages)
	if aerr != .None {
		fmt.wprintfln(stderr, "Audit failed: %v", aerr)
		return 1
	}
	defer sem.free_audit_report(&rep)

	if p.json_out {
		json := sem.audit_report_to_json(&rep)
		defer delete(json)
		io.write_string(stdout, json)
		return 0
	}

	fmt.wprintfln(stdout, "Haydee PDF Health & Accessibility Audit: %s", p.input_path)
	fmt.wprintfln(stdout, "  StructTreeRoot:        %s", "present" if rep.has_struct_tree else "MISSING")
	fmt.wprintfln(stdout, "  Marked PDF:            %s", "yes" if rep.is_marked else "no")
	fmt.wprintfln(stdout, "  Document /Lang:        %s", rep.lang if rep.has_lang else "MISSING")
	fmt.wprintfln(stdout, "  Encrypted:             %s", "yes" if rep.is_encrypted else "no")
	fmt.wprintfln(stdout, "  Missing ToUnicode:     %d", rep.missing_tounicode_fonts)
	fmt.wprintfln(stdout, "  Outlined Glyphs:       %d", rep.outlined_glyph_count)
	fmt.wprintfln(stdout, "  Images Missing /Alt:   %d", rep.missing_alt_count)
	fmt.wprintfln(stdout, "  Low-Contrast Spans:    %d", rep.low_contrast_count)
	fmt.wprintfln(stdout, "  StructTree Cycles:     %d", rep.struct_cycles)
	fmt.wprintfln(stdout, "Findings (%d):", len(rep.issues))
	for iss in rep.issues {
		sev := "INFO"
		switch iss.severity {
		case .Info:    sev = "INFO"
		case .Warning: sev = "WARN"
		case .Error:   sev = "ERR "
		}
		if iss.page_index >= 0 {
			fmt.wprintfln(stdout, "  [%s] page %d: %s", sev, iss.page_index + 1, iss.detail)
		} else {
			fmt.wprintfln(stdout, "  [%s] doc: %s", sev, iss.detail)
		}
	}
	return 0
}

@(private)
cmd_extract :: proc(
	p: Parsed_Args,
	stdout, stderr: io.Writer,
	sampler: Untagged_Page_Sampler,
	sampler_ctx: rawptr,
) -> int {
	doc, ok := open_pdf_with_opts(p.input_path, p.password, stderr)
	if !ok {
		return 1
	}
	defer pdf.close(&doc)

	tree, terr := sem.read_struct_tree(&doc)
	if terr != .None {
		fmt.wprintfln(stderr, "Error reading StructTreeRoot: %v", terr)
		return 1
	}
	defer sem.free_struct_tree(&tree)

	need_sample := (sampler != nil) || !tree.present || struct_tree_uses_mcid(&tree)
	use_default := (sampler == nil) && need_sample
	sctx: Engine_Sampler_Ctx
	if use_default {
		engine_sampler_init(&sctx, false, context.allocator)
	}
	defer if use_default {
		engine_sampler_destroy(&sctx)
	}
	eff_sampler: Untagged_Page_Sampler
	if use_default {
		eff_sampler = default_engine_page_sampler
	} else if need_sample {
		eff_sampler = sampler
	}
	eff_ctx := rawptr(&sctx) if use_default else sampler_ctx
	cap_pages := i64(256) if use_default else i64(1024)

	pages := collect_sampled_pages(&doc, eff_sampler, eff_ctx, cap_pages, context.temp_allocator)
	defer if len(pages) > 0 { delete(pages, context.temp_allocator) }

	sdoc, rerr := sem.reconstruct_document(pages, &tree if tree.present else nil)
	if rerr != .None {
		fmt.wprintfln(stderr, "Error reconstructing document: %v", rerr)
		return 1
	}
	defer sem.free_semantic_document(&sdoc)

	out_str: string
	switch p.format {
	case .HTML_ARIA: out_str = sem.export_html_aria(&sdoc)
	case .Markdown:  out_str = sem.export_markdown(&sdoc)
	case .JSON_LD:   out_str = sem.export_json_ld(&sdoc)
	}
	defer delete(out_str)

	if len(p.output_path) > 0 {
		if werr := os.write_entire_file(p.output_path, transmute([]u8)out_str); werr != nil {
			fmt.wprintfln(stderr, "Error writing %s: %v", p.output_path, werr)
			return 1
		}
		fmt.wprintfln(stdout, "Wrote %d bytes to %s", len(out_str), p.output_path)
		return 0
	}

	io.write_string(stdout, out_str)
	return 0
}

@(private)
cmd_lens :: proc(p: Parsed_Args, stdout, stderr: io.Writer) -> int {
	img, lerr := netpbm.load_from_file(p.input_path, {.alpha_add_if_missing})
	if lerr != nil {
		fmt.wprintfln(stderr, "Error loading PPM %s: %v", p.input_path, lerr)
		return 1
	}
	defer netpbm.destroy(img)

	if img.depth != 8 || img.channels != 4 {
		fmt.wprintfln(stderr, "Unsupported PPM format (expected 8-bit RGB/RGBA, got depth=%d channels=%d)", img.depth, img.channels)
		return 1
	}

	w := i32(img.width)
	h := i32(img.height)
	switch p.lens_mode {
	case .None:
	case .Protanopia:
		perc.apply_perceptual_lens(img.pixels[:], w, h, perc.Adaptive_Contrast_Params{
			target_ratio    = 1.0,
			preserve_images = false,
			cvd_mode        = .Protanopia,
			cvd_strength    = 1.0,
		})
	case .Deuteranopia:
		perc.apply_perceptual_lens(img.pixels[:], w, h, perc.Adaptive_Contrast_Params{
			target_ratio    = 1.0,
			preserve_images = false,
			cvd_mode        = .Deuteranopia,
			cvd_strength    = 1.0,
		})
	case .Tritanopia:
		perc.apply_perceptual_lens(img.pixels[:], w, h, perc.Adaptive_Contrast_Params{
			target_ratio    = 1.0,
			preserve_images = false,
			cvd_mode        = .Tritanopia,
			cvd_strength    = 1.0,
		})
	case .WCAG_AAA:
		perc.apply_perceptual_lens(img.pixels[:], w, h, perc.Adaptive_Contrast_Params{
			target_ratio    = 7.0,
			paper_bg        = p.bg_rgb,
			preserve_images = false,
		})
	case .EInk:
		perc.eink_dither_rgba(img.pixels[:], w, h, levels = p.eink_levels, use_8x8 = true)
	}

	// Drop alpha back to 3-channel RGB so netpbm saves standard binary P6 PPM.
	if !image.alpha_drop_if_present(img) {
		fmt.wprintln(stderr, "Error converting RGBA buffer back to RGB PPM")
		return 1
	}

	if serr := netpbm.save_to_file(p.output_path, img); serr != nil {
		fmt.wprintfln(stderr, "Error saving PPM %s: %v", p.output_path, serr)
		return 1
	}

	fmt.wprintfln(stdout, "Applied %v lens (%dx%d) -> %s", p.lens_mode, img.width, img.height, p.output_path)
	return 0
}

@(private)
apply_render_lens :: proc(
	rgba: []u8,
	width, height: i32,
	p: Parsed_Args,
	sink: ^eng.Semantic_Sink,
) {
	img_rects: []perc.Rect_I32
	if sink != nil && len(sink.images) > 0 && sink.scale_x > 0.0 && sink.scale_y > 0.0 {
		img_rects = make([]perc.Rect_I32, len(sink.images), context.temp_allocator)
		for img, idx in sink.images {
			img_rects[idx] = perc.Rect_I32{
				x0 = clamp(i32(math.floor(img.bbox.x0 / sink.scale_x)), 0, width),
				y0 = clamp(i32(math.floor(img.bbox.y0 / sink.scale_y)), 0, height),
				x1 = clamp(i32(math.ceil(img.bbox.x1 / sink.scale_x)), 0, width),
				y1 = clamp(i32(math.ceil(img.bbox.y1 / sink.scale_y)), 0, height),
			}
		}
	}
	defer if len(img_rects) > 0 { delete(img_rects, context.temp_allocator) }

	switch p.lens_mode {
	case .None:
	case .Protanopia:
		perc.apply_perceptual_lens(rgba, width, height, perc.Adaptive_Contrast_Params{
			target_ratio    = 1.0,
			preserve_images = false,
			cvd_mode        = .Protanopia,
			cvd_strength    = 1.0,
		}, img_rects)
	case .Deuteranopia:
		perc.apply_perceptual_lens(rgba, width, height, perc.Adaptive_Contrast_Params{
			target_ratio    = 1.0,
			preserve_images = false,
			cvd_mode        = .Deuteranopia,
			cvd_strength    = 1.0,
		}, img_rects)
	case .Tritanopia:
		perc.apply_perceptual_lens(rgba, width, height, perc.Adaptive_Contrast_Params{
			target_ratio    = 1.0,
			preserve_images = false,
			cvd_mode        = .Tritanopia,
			cvd_strength    = 1.0,
		}, img_rects)
	case .WCAG_AAA:
		perc.apply_perceptual_lens(rgba, width, height, perc.Adaptive_Contrast_Params{
			target_ratio    = 7.0,
			paper_bg        = p.bg_rgb,
			preserve_images = len(img_rects) > 0,
		}, img_rects)
	case .EInk:
		perc.eink_dither_rgba(rgba, width, height, levels = p.eink_levels, use_8x8 = true)
	}
}

@(private)
save_framebuffer_ppm :: proc(
	fb: ^raster.Framebuffer,
	output_path: string,
	stdout, stderr: io.Writer,
) -> bool {
	rgb_len := fb.width * fb.height * 3
	rgb_dyn, aerr := make([dynamic]u8, rgb_len, context.allocator)
	if aerr != nil {
		fmt.wprintln(stderr, "Error allocating PPM RGB buffer")
		return false
	}
	defer delete(rgb_dyn)

	for y := 0; y < fb.height; y += 1 {
		src_row := fb.pixels[y * fb.stride : y * fb.stride + fb.width * 4]
		dst_row := rgb_dyn[y * fb.width * 3 : (y + 1) * fb.width * 3]
		for x := 0; x < fb.width; x += 1 {
			dst_row[x * 3 + 0] = src_row[x * 4 + 0]
			dst_row[x * 3 + 1] = src_row[x * 4 + 1]
			dst_row[x * 3 + 2] = src_row[x * 4 + 2]
		}
	}

	img := image.Image{
		width    = fb.width,
		height   = fb.height,
		channels = 3,
		depth    = 8,
		pixels   = rgb_dyn,
	}
	ppm_info := netpbm.Info{
		header = netpbm.Header{
			format   = .P6,
			width    = fb.width,
			height   = fb.height,
			channels = 3,
			depth    = 8,
			maxval   = 255,
		},
	}

	if output_path == "-" {
		buf, berr := netpbm.save_to_buffer(&img, ppm_info, context.allocator)
		if berr != nil {
			fmt.wprintfln(stderr, "Error encoding PPM: %v", berr)
			return false
		}
		defer delete(buf)
		rem := buf
		for len(rem) > 0 {
			n, werr := io.write(stdout, rem)
			if werr != .None || n <= 0 {
				fmt.wprintfln(stderr, "Error writing PPM to stdout: %v", werr)
				return false
			}
			rem = rem[n:]
		}
		return true
	}

	if serr := netpbm.save_to_file(output_path, &img, ppm_info); serr != nil {
		fmt.wprintfln(stderr, "Error saving PPM %s: %v", output_path, serr)
		return false
	}
	return true
}

@(private)
cmd_render :: proc(p: Parsed_Args, stdout, stderr: io.Writer) -> int {
	doc, ok := open_pdf_with_opts(p.input_path, p.password, stderr)
	if !ok {
		return 1
	}
	defer pdf.close(&doc)

	pcnt := pdf.page_count(&doc)
	if pcnt <= 0 || p.page_num < 1 || p.page_num > pcnt {
		fmt.wprintfln(stderr, "Page %d out of range (1..%d)", p.page_num, pcnt)
		return 1
	}

	sink: eng.Semantic_Sink
	use_sink := p.lens_mode != .None && p.lens_mode != .EInk
	if use_sink {
		eng.semantic_sink_init(&sink, context.allocator)
	}
	defer if use_sink {
		eng.semantic_sink_destroy(&sink)
	}

	fb: raster.Framebuffer
	opts := eng.DEFAULT_RENDER_OPTIONS
	opts.target_side_px = p.size_px
	if use_sink {
		opts.semantic_sink = &sink
	}

	dims, rerr := eng.render_page_index(&doc, p.page_num - 1, &fb, opts, context.allocator)
	if rerr != .None {
		fmt.wprintfln(stderr, "Render failed for page %d: %v", p.page_num, rerr)
		return 1
	}
	defer raster.framebuffer_destroy(&fb, context.allocator)

	if p.lens_mode != .None {
		apply_render_lens(fb.pixels, i32(fb.width), i32(fb.height), p, &sink if use_sink else nil)
	}

	if len(p.output_path) > 0 {
		if !save_framebuffer_ppm(&fb, p.output_path, stdout, stderr) {
			return 1
		}
		if p.output_path == "-" {
			return 0
		}
		fmt.wprintfln(stdout, "Rendered page %d/%d (%dx%d px, %.1fx%.1f pt, mode=%v) -> %s",
			p.page_num, pcnt, fb.width, fb.height, dims.width_pt, dims.height_pt, p.lens_mode, p.output_path)
		return 0
	}

	fmt.wprintfln(stdout, "Rendered page %d/%d (%dx%d px, %.1fx%.1f pt, mode=%v)",
		p.page_num, pcnt, fb.width, fb.height, dims.width_pt, dims.height_pt, p.lens_mode)
	return 0
}
