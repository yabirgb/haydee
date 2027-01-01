package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import engine "engine"
import pdf "pdf"
import raster "raster"

HAYDEE_NAME    :: "Haydee"
HAYDEE_VERSION :: "0.4.3"

MAX_LADO_PX       :: 65535
PPM_CHUNK_BYTES   :: 256 * 1024

main :: proc() {
	os.exit(run())
}

run :: proc() -> int {
	defer free_all(context.temp_allocator)

	if len(os.args) < 5 {
		fmt.eprintfln("uso: %s FICHERO LADO_PX PREFIJO PAGINA [PAGINA...]", os.args[0] if len(os.args) > 0 else "haydee-arena")
		return 2
	}

	file_path := os.args[1]
	lado_px, lado_ok := strconv.parse_int(os.args[2], 10)
	if !lado_ok || lado_px <= 0 || lado_px > MAX_LADO_PX {
		fmt.eprintfln("error: LADO_PX inválido (%s); debe estar entre 1 y %d", os.args[2], MAX_LADO_PX)
		return 2
	}
	prefix := os.args[3]
	page_args := os.args[4:]

	emit_motor(HAYDEE_NAME, HAYDEE_VERSION)

	// Timed open step (ADR-010 / comun.h).
	t_open := time.tick_now()
	doc, open_err := pdf.open_file(file_path)
	if open_err != .None {
		emit_error("abrir", 0, pdf_error_msg(open_err))
		return 1
	}
	defer pdf.close(&doc)

	page_count := pdf.page_count(&doc)
	open_seconds := time.duration_seconds(time.tick_since(t_open))
	emit_abrir(open_seconds, page_count)
	free_all(context.temp_allocator)

	sess: engine.Render_Session
	engine.session_init(&sess)
	defer engine.session_destroy(&sess)

	rgb_scratch: [dynamic]u8
	defer delete(rgb_scratch)

	failures := 0
	for page_arg in page_args {
		defer free_all(context.temp_allocator)

		page_num, page_ok := strconv.parse_i64(page_arg)
		if !page_ok || page_num < 1 || page_num > page_count {
			emit_error("pagina", page_num if page_ok && page_num > 0 else 0, "la página no existe")
			failures += 1
			continue
		}

		t_page := time.tick_now()
		opts := engine.DEFAULT_RENDER_OPTIONS
		opts.target_side_px = lado_px

		fb: raster.Framebuffer
		dims, rerr := engine.session_render_page_index(&sess, &doc, page_num - 1, &fb, opts)
		defer if len(fb.pixels) > 0 {
			raster.framebuffer_destroy(&fb)
		}
		if rerr != .None {
			emit_error("pagina", page_num, engine_error_msg(rerr))
			failures += 1
			continue
		}

		page_seconds := time.duration_seconds(time.tick_since(t_page))
		emit_pagina(page_num, page_seconds, dims.width_pt, dims.height_pt, dims.width_px, dims.height_px)

		// Writing the PPM file is intentionally outside the measured `s` duration (comun.h / ADR-010).
		ppm_path := fmt.tprintf("%s_p%d.ppm", prefix, page_num)
		if !write_ppm_p6(ppm_path, &fb, &rgb_scratch) {
			emit_error("pagina", page_num, "no se pudo escribir el PPM")
			failures += 1
		}
	}

	return 1 if failures > 0 else 0
}

write_all :: proc(f: ^os.File, data: []u8) -> bool {
	rem := data
	for len(rem) > 0 {
		n, err := os.write(f, rem)
		if err != nil || n <= 0 {
			return false
		}
		rem = rem[n:]
	}
	return true
}

write_ppm_p6 :: proc(ppm_path: string, fb: ^raster.Framebuffer, scratch: ^[dynamic]u8) -> bool {
	if fb == nil || fb.width <= 0 || fb.height <= 0 || len(fb.pixels) == 0 {
		return false
	}

	f, open_err := os.open(ppm_path, {.Write, .Create, .Trunc})
	if open_err != nil {
		return false
	}
	defer os.close(f)

	hdr := fmt.tprintf("P6\n%d %d\n255\n", fb.width, fb.height)
	if !write_all(f, transmute([]u8)hdr) {
		return false
	}

	row_rgb_bytes := fb.width * 3
	cap_bytes := max(PPM_CHUNK_BYTES, row_rgb_bytes)
	if len(scratch^) < cap_bytes {
		resize(scratch, cap_bytes)
	}
	buf := scratch^[:]

	pos := 0
	for y in 0..<fb.height {
		if pos + row_rgb_bytes > len(buf) {
			if !write_all(f, buf[:pos]) {
				return false
			}
			pos = 0
		}
		row_off := y * fb.stride
		if row_off < 0 || row_off + fb.width * 4 > len(fb.pixels) {
			return false
		}
		src := fb.pixels[row_off : row_off + fb.width * 4]
		dst := buf[pos : pos + row_rgb_bytes]
		si := 0
		di := 0
		for _ in 0..<fb.width {
			dst[di]     = src[si]
			dst[di + 1] = src[si + 1]
			dst[di + 2] = src[si + 2]
			si += 4
			di += 3
		}
		pos += row_rgb_bytes
	}
	if pos > 0 {
		if !write_all(f, buf[:pos]) {
			return false
		}
	}
	return true
}

pdf_error_msg :: proc(err: pdf.Error) -> string {
	#partial switch err {
	case .None:
		return ""
	case .IO_Error:
		return "no se pudo leer el fichero"
	case .Unexpected_EOF:
		return "fin de fichero inesperado"
	case .Invalid_Header:
		return "cabecera %PDF- no encontrada"
	case .Out_Of_Memory:
		return "presupuesto de memoria agotado al abrir"
	case:
		return fmt.tprintf("error al abrir PDF (%v)", err)
	}
}

engine_error_msg :: proc(err: engine.Engine_Error) -> string {
	#partial switch err {
	case .None:
		return ""
	case .Invalid_Document:
		return "documento inválido"
	case .Invalid_Page:
		return "página inválida"
	case .Invalid_Stream:
		return "flujo de contenido inválido"
	case .Resource_Cycle:
		return "ciclo en recursos"
	case .Render_Failed:
		return "fallo al rasterizar la página"
	case .Out_Of_Memory:
		return "presupuesto de memoria agotado"
	}
	return "error al renderizar"
}

write_json_str :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for b in transmute([]u8)s {
		switch b {
		case '"':
			strings.write_string(sb, `\"`)
		case '\\':
			strings.write_string(sb, `\\`)
		case 0x00..=0x1f:
			fmt.sbprintf(sb, "\\u%04x", b)
		case:
			strings.write_byte(sb, b)
		}
	}
	strings.write_byte(sb, '"')
}

write_stdout_line :: proc(line: string) {
	data := transmute([]u8)line
	for len(data) > 0 {
		n, err := os.write(os.stdout, data)
		if err != nil || n <= 0 {
			break
		}
		data = data[n:]
	}
}

emit_motor :: proc(nombre, version: string) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"paso":"motor","nombre":`)
	write_json_str(&sb, nombre)
	strings.write_string(&sb, `,"version":`)
	write_json_str(&sb, version)
	strings.write_string(&sb, "}\n")
	write_stdout_line(strings.to_string(sb))
}

emit_error :: proc(paso: string, n: i64, msg: string) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"paso":`)
	write_json_str(&sb, paso)
	if n > 0 {
		fmt.sbprintf(&sb, `,"n":%d`, n)
	}
	strings.write_string(&sb, `,"error":`)
	write_json_str(&sb, msg)
	strings.write_string(&sb, "}\n")
	write_stdout_line(strings.to_string(sb))
}

emit_abrir :: proc(seconds: f64, paginas: i64) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"paso":"abrir","s":`)
	fmt.sbprintf(&sb, "%.6f", seconds)
	strings.write_string(&sb, `,"paginas":`)
	fmt.sbprintf(&sb, "%d", paginas)
	strings.write_string(&sb, "}\n")
	write_stdout_line(strings.to_string(sb))
}

emit_pagina :: proc(n: i64, seconds: f64, w_pt, h_pt: f64, w_px, h_px: int) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"paso":"pagina","n":`)
	fmt.sbprintf(&sb, "%d", n)
	strings.write_string(&sb, `,"s":`)
	fmt.sbprintf(&sb, "%.6f", seconds)
	strings.write_string(&sb, `,"pt":[`)
	fmt.sbprintf(&sb, "%.3f,%.3f", w_pt, h_pt)
	strings.write_string(&sb, `],"px":[`)
	fmt.sbprintf(&sb, "%d,%d", w_px, h_px)
	strings.write_string(&sb, "]}\n")
	write_stdout_line(strings.to_string(sb))
}
