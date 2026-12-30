package test_engine

import "core:bytes"
import "core:fmt"
import "core:mem"

Test_Pdf_Builder :: struct {
	objs:      [dynamic]string,
	allocator: mem.Allocator,
}

builder_init :: proc(b: ^Test_Pdf_Builder, allocator := context.allocator) {
	b.objs = make([dynamic]string, 0, 32, allocator)
	b.allocator = allocator
}

builder_destroy :: proc(b: ^Test_Pdf_Builder) {
	for o in b.objs {
		delete(o, b.allocator)
	}
	delete(b.objs)
	b^ = {}
}

// Reserves an object ID (1-based) to allow forward references and cycles.
builder_reserve_obj :: proc(b: ^Test_Pdf_Builder) -> int {
	append(&b.objs, "")
	return len(b.objs)
}

builder_set_obj :: proc(b: ^Test_Pdf_Builder, id: int, body: string) {
	if id >= 1 && id <= len(b.objs) {
		if len(b.objs[id - 1]) > 0 {
			delete(b.objs[id - 1], b.allocator)
		}
		b.objs[id - 1] = fmt.aprintf("%s", body, allocator = b.allocator)
	}
}

builder_add_obj :: proc(b: ^Test_Pdf_Builder, body: string) -> int {
	id := builder_reserve_obj(b)
	builder_set_obj(b, id, body)
	return id
}

builder_add_stream :: proc(b: ^Test_Pdf_Builder, dict_inner: string, data: []u8) -> int {
	id := builder_reserve_obj(b)
	builder_set_stream(b, id, dict_inner, data)
	return id
}

builder_set_stream :: proc(b: ^Test_Pdf_Builder, id: int, dict_inner: string, data: []u8) {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, len(dict_inner) + len(data) + 64, b.allocator)
	defer bytes.buffer_destroy(&buf)

	hdr := fmt.tprintf("<< /Length %d %s >>\nstream\n", len(data), dict_inner)
	bytes.buffer_write_string(&buf, hdr)
	bytes.buffer_write(&buf, data)
	bytes.buffer_write_string(&buf, "\nendstream")

	if len(b.objs[id - 1]) > 0 {
		delete(b.objs[id - 1], b.allocator)
	}
	res_s := make([]u8, bytes.buffer_length(&buf), b.allocator)
	copy(res_s, bytes.buffer_to_bytes(&buf))
	b.objs[id - 1] = string(res_s)
}

builder_finish :: proc(b: ^Test_Pdf_Builder, root_id: int, allocator := context.allocator) -> []u8 {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 1024, allocator)
	defer bytes.buffer_destroy(&buf)

	bytes.buffer_write_string(&buf, "%PDF-1.7\n%\xE2\xE3\xCF\xD3\n")
	offsets := make([]int, len(b.objs), context.temp_allocator)
	defer delete(offsets, context.temp_allocator)

	for obj_body, idx in b.objs {
		offsets[idx] = bytes.buffer_length(&buf)
		id := idx + 1
		bytes.buffer_write_string(&buf, fmt.tprintf("%d 0 obj\n", id))
		bytes.buffer_write_string(&buf, obj_body)
		bytes.buffer_write_string(&buf, "\nendobj\n")
	}

	xref_off := bytes.buffer_length(&buf)
	bytes.buffer_write_string(&buf, fmt.tprintf("xref\n0 %d\n", len(b.objs) + 1))
	bytes.buffer_write_string(&buf, "0000000000 65535 f \n")
	for off in offsets {
		bytes.buffer_write_string(&buf, fmt.tprintf("%010d 00000 n \n", off))
	}
	bytes.buffer_write_string(&buf, fmt.tprintf("trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n", len(b.objs) + 1, root_id, xref_off))

	out := make([]u8, bytes.buffer_length(&buf), allocator)
	copy(out, bytes.buffer_to_bytes(&buf))
	return out
}

// Pure-Odin stored DEFLATE zlib wrapper (handles zero or arbitrarily large buffers cleanly).
zlib_store_compress :: proc(raw: []u8, allocator := context.allocator) -> []u8 {
	// Zlib header (CM=8, CINFO=7, FCHECK -> 0x78 0x01) + stored blocks + Adler32 (4 bytes)
	n_blocks := max((len(raw) + 65534) / 65535, 1)
	out_cap := 2 + len(raw) + n_blocks * 5 + 4
	out := make([dynamic]u8, 0, out_cap, allocator)

	// Zlib header (0x7801 % 31 == 0)
	append(&out, 0x78, 0x01)

	if len(raw) == 0 {
		// Single final empty stored block
		append(&out, 0x01, 0x00, 0x00, 0xFF, 0xFF)
	} else {
		pos := 0
		for pos < len(raw) {
			chunk := min(len(raw) - pos, 65535)
			is_last := (pos + chunk) >= len(raw)
			bfinal := u8(0x01) if is_last else u8(0x00)
			l16 := u16(chunk)
			nl16 := ~l16
			append(&out, bfinal, u8(l16 & 0xFF), u8(l16 >> 8), u8(nl16 & 0xFF), u8(nl16 >> 8))
			append(&out, ..raw[pos : pos + chunk])
			pos += chunk
		}
	}

	// Adler-32 checksum
	s1 := u32(1)
	s2 := u32(0)
	for b in raw {
		s1 = (s1 + u32(b)) % 65521
		s2 = (s2 + s1) % 65521
	}
	adler := (s2 << 16) | s1
	append(&out, u8((adler >> 24) & 0xFF), u8((adler >> 16) & 0xFF), u8((adler >> 8) & 0xFF), u8(adler & 0xFF))
	return out[:]
}

// Encodes constant RGB pixel data with PNG Predictor 15 (Up/None mix) for giant streaming test.
build_predictor_up_constant_rgb :: proc(w, h: int, r, g, b: u8, allocator := context.allocator) -> []u8 {
	row_bytes := w * 3
	// Each row is [filter_type_byte, row_payload...]
	out := make([]u8, h * (row_bytes + 1), allocator)
	// Row 0 uses PNG None (0) with exact RGB pixels
	out[0] = 0
	for x in 0..<w {
		off := 1 + x * 3
		out[off + 0] = r
		out[off + 1] = g
		out[off + 2] = b
	}
	// Rows 1..h-1 use PNG Up (2) with zero delta -> preserves constant (r, g, b) cleanly!
	for y in 1..<h {
		out[y * (row_bytes + 1)] = 2
	}
	return out
}

// Helper for wrapping a single page with resources and content stream.
build_single_page_pdf :: proc(
	b: ^Test_Pdf_Builder,
	media_box: string,
	resources_inner: string,
	contents_ref_str: string,
	extra_page_entries := "",
	extra_catalog_entries := "",
	allocator := context.allocator,
) -> []u8 {
	pages_id := builder_reserve_obj(b)
	res_str := fmt.tprintf("<< %s >>", resources_inner)
	page_body := fmt.tprintf(
		"<< /Type /Page /Parent %d 0 R /MediaBox %s /Resources %s /Contents %s %s >>",
		pages_id, media_box, res_str, contents_ref_str, extra_page_entries,
	)
	page_id := builder_add_obj(b, page_body)
	builder_set_obj(b, pages_id, fmt.tprintf("<< /Type /Pages /Count 1 /Kids [%d 0 R] >>", page_id))
	root_id := builder_add_obj(b, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R %s >>", pages_id, extra_catalog_entries))
	return builder_finish(b, root_id, allocator)
}
