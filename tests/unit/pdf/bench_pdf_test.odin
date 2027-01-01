package haydee_pdf_test

import "core:compress/deflate"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import pdf "../../../src/pdf"

@(private)
XRef_Spec_Kind :: enum u8 {
	Free       = 0,
	In_Use     = 1,
	Compressed = 2,
}

@(private)
XRef_Spec :: struct {
	kind: XRef_Spec_Kind,
	f1:   u64,
	f2:   u32,
}

@(private)
Bench_Pdf_Builder :: struct {
	sb:             strings.Builder,
	xref:           [dynamic]XRef_Spec,
	buckets_nums:   [][dynamic]u32,
	buckets_bodies: [][dynamic]string,
	body_arenas:    []strings.Builder,
	hdr_sb:         strings.Builder,
	raw_buf:        [dynamic]u8,
	comp_buf:       [dynamic]u8,
	objstm_cap:     int,
	rng_state:      u64,
}

@(private)
builder_init :: proc(b: ^Bench_Pdf_Builder, est_objs: int, objstm_cap: int, nbuckets := 1) {
	strings.builder_init(&b.sb, context.allocator)
	strings.builder_init(&b.hdr_sb, context.allocator)
	b.xref = make([dynamic]XRef_Spec, 1, est_objs + 16, context.allocator)
	b.xref[0] = XRef_Spec{kind = .Free, f1 = 0, f2 = 65535}
	nb := max(1, nbuckets)
	b.buckets_nums = make([][dynamic]u32, nb, context.allocator)
	b.buckets_bodies = make([][dynamic]string, nb, context.allocator)
	b.body_arenas = make([]strings.Builder, nb, context.allocator)
	for i := 0; i < nb; i += 1 {
		b.buckets_nums[i] = make([dynamic]u32, 0, max(1, objstm_cap), context.allocator)
		b.buckets_bodies[i] = make([dynamic]string, 0, max(1, objstm_cap), context.allocator)
		strings.builder_init(&b.body_arenas[i], context.allocator)
	}
	b.raw_buf = make([dynamic]u8, 0, 128 * 1024, context.allocator)
	b.comp_buf = make([dynamic]u8, 0, 64 * 1024, context.allocator)
	b.objstm_cap = objstm_cap
	b.rng_state = 0x9E3779B97F4A7C15
	strings.write_string(&b.sb, "%PDF-1.7\n%\xE2\xE3\xCF\xD3\n")
}

@(private)
builder_destroy :: proc(b: ^Bench_Pdf_Builder) {
	strings.builder_destroy(&b.sb)
	strings.builder_destroy(&b.hdr_sb)
	delete(b.xref)
	for i := 0; i < len(b.buckets_nums); i += 1 {
		delete(b.buckets_nums[i])
		delete(b.buckets_bodies[i])
		strings.builder_destroy(&b.body_arenas[i])
	}
	delete(b.buckets_nums)
	delete(b.buckets_bodies)
	delete(b.body_arenas)
	delete(b.raw_buf)
	delete(b.comp_buf)
}

@(private)
builder_next_rand :: #force_inline proc(b: ^Bench_Pdf_Builder) -> u64 {
	x := b.rng_state
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	b.rng_state = x
	return x
}

@(private)
builder_alloc :: proc(b: ^Bench_Pdf_Builder, count: u32 = 1) -> u32 {
	first := u32(len(b.xref))
	resize(&b.xref, len(b.xref) + int(count))
	return first
}

@(private)
builder_write_raw_obj :: proc(b: ^Bench_Pdf_Builder, num: u32, body: []u8) {
	off := u64(strings.builder_len(b.sb))
	b.xref[num] = XRef_Spec{kind = .In_Use, f1 = off, f2 = 0}
	fmt.sbprintf(&b.sb, "%d 0 obj\n", num)
	strings.write_bytes(&b.sb, body)
	strings.write_string(&b.sb, "\nendobj\n")
}

@(private)
builder_write_raw_str :: proc(b: ^Bench_Pdf_Builder, num: u32, body: string) {
	builder_write_raw_obj(b, num, transmute([]u8)body)
}

@(private)
builder_flush_bucket :: proc(b: ^Bench_Pdf_Builder, bi: int) {
	nums := &b.buckets_nums[bi]
	bodies := &b.buckets_bodies[bi]
	n := len(nums^)
	if n == 0 {
		return
	}
	stm_num := builder_alloc(b, 1)

	strings.builder_reset(&b.hdr_sb)
	data_off := 0
	for i := 0; i < n; i += 1 {
		if i > 0 {
			strings.write_byte(&b.hdr_sb, ' ')
		}
		fmt.sbprintf(&b.hdr_sb, "%d %d", nums[i], data_off)
		b.xref[nums[i]] = XRef_Spec{
			kind = .Compressed,
			f1   = u64(stm_num),
			f2   = u32(i),
		}
		data_off += len(bodies[i]) + 1
	}
	strings.write_byte(&b.hdr_sb, '\n')
	first := strings.builder_len(b.hdr_sb)

	clear(&b.raw_buf)
	reserve(&b.raw_buf, first + data_off)
	append(&b.raw_buf, ..b.hdr_sb.buf[:])
	for i := 0; i < n; i += 1 {
		append(&b.raw_buf, ..transmute([]u8)bodies[i])
		append(&b.raw_buf, '\n')
	}

	clear(&b.comp_buf)
	derr := deflate.compress_zlib(&b.comp_buf, b.raw_buf[:], allocator = context.allocator)
	assert(derr == nil)

	off := u64(strings.builder_len(b.sb))
	b.xref[stm_num] = XRef_Spec{kind = .In_Use, f1 = off, f2 = 0}
	fmt.sbprintf(
		&b.sb,
		"%d 0 obj\n<< /Type /ObjStm /N %d /First %d /Filter /FlateDecode /Length %d >>\nstream\n",
		stm_num, n, first, len(b.comp_buf),
	)
	strings.write_bytes(&b.sb, b.comp_buf[:])
	strings.write_string(&b.sb, "\nendstream\nendobj\n")

	clear(nums)
	clear(bodies)
	strings.builder_reset(&b.body_arenas[bi])
}

@(private)
builder_add_compressed :: proc(b: ^Bench_Pdf_Builder, num: u32, body: string) {
	if b.objstm_cap <= 0 {
		builder_write_raw_str(b, num, body)
		return
	}
	bi := 0
	if len(b.buckets_nums) > 1 {
		bi = int(builder_next_rand(b) % u64(len(b.buckets_nums)))
	}
	arena := &b.body_arenas[bi]
	start := strings.builder_len(arena^)
	strings.write_string(arena, body)
	saved := string(arena.buf[start:])
	append(&b.buckets_nums[bi], num)
	append(&b.buckets_bodies[bi], saved)
	if len(b.buckets_nums[bi]) >= b.objstm_cap {
		builder_flush_bucket(b, bi)
	}
}

@(private)
builder_finish_xrefstm :: proc(b: ^Bench_Pdf_Builder, root_num: u32) -> []u8 {
	for bi := 0; bi < len(b.buckets_nums); bi += 1 {
		builder_flush_bucket(b, bi)
	}
	xref_num := builder_alloc(b, 1)
	xref_off := u64(strings.builder_len(b.sb))
	b.xref[xref_num] = XRef_Spec{kind = .In_Use, f1 = xref_off, f2 = 0}

	n := len(b.xref)
	// W [1 4 2] = 7 bytes/entry
	clear(&b.raw_buf)
	resize(&b.raw_buf, n * 7)
	raw := b.raw_buf[:]
	for i := 0; i < n; i += 1 {
		e := b.xref[i]
		base := i * 7
		raw[base] = u8(e.kind)
		v1 := u32(e.f1)
		raw[base + 1] = u8(v1 >> 24)
		raw[base + 2] = u8((v1 >> 16) & 0xFF)
		raw[base + 3] = u8((v1 >> 8) & 0xFF)
		raw[base + 4] = u8(v1 & 0xFF)
		v2 := u16(e.f2)
		raw[base + 5] = u8(v2 >> 8)
		raw[base + 6] = u8(v2 & 0xFF)
	}

	clear(&b.comp_buf)
	derr := deflate.compress_zlib(&b.comp_buf, raw, allocator = context.allocator)
	assert(derr == nil)

	fmt.sbprintf(
		&b.sb,
		"%d 0 obj\n<< /Type /XRef /Size %d /W [1 4 2] /Root %d 0 R /Filter /FlateDecode /Length %d >>\nstream\n",
		xref_num, n, root_num, len(b.comp_buf),
	)
	strings.write_bytes(&b.sb, b.comp_buf[:])
	fmt.sbprintf(&b.sb, "\nendstream\nendobj\nstartxref\n%d\n%%%%EOF\n", xref_off)

	out := make([]u8, strings.builder_len(b.sb), context.allocator)
	mem.copy(raw_data(out), raw_data(b.sb.buf[:]), len(out))
	return out
}

@(private)
builder_finish_classic :: proc(b: ^Bench_Pdf_Builder, root_num: u32) -> []u8 {
	xref_off := u64(strings.builder_len(b.sb))
	n := len(b.xref)
	fmt.sbprintf(&b.sb, "xref\n0 %d\n0000000000 65535 f \n", n)
	for i := 1; i < n; i += 1 {
		e := b.xref[i]
		if e.kind == .In_Use {
			fmt.sbprintf(&b.sb, "%010d %05d n \n", e.f1, e.f2)
		} else {
			strings.write_string(&b.sb, "0000000000 00000 f \n")
		}
	}
	fmt.sbprintf(&b.sb, "trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n", n, root_num, xref_off)
	out := make([]u8, strings.builder_len(b.sb), context.allocator)
	mem.copy(raw_data(out), raw_data(b.sb.buf[:]), len(out))
	return out
}

@(private)
Bench_Reader :: struct {
	data:       []u8,
	read_calls: i64,
	bytes_read: i64,
}

@(private)
bench_read_at :: proc(ctx: rawptr, offset: i64, dst: []u8) -> (int, pdf.Error) {
	s := (^Bench_Reader)(ctx)
	if offset < 0 || offset >= i64(len(s.data)) {
		return 0, .Unexpected_EOF
	}
	n := min(len(dst), int(i64(len(s.data)) - offset))
	mem.copy(raw_data(dst), raw_data(s.data[offset:]), n)
	s.read_calls += 1
	s.bytes_read += i64(n)
	return n, .None
}

// Build a balanced K=32 N-page PDF with ObjStm + XRefStm + inherited /Resources + N outlines.
@(private)
build_balanced_million_pdf :: proc(n_pages: int, objstm_cap: int) -> ([]u8, int) {
	K :: 32
	est := n_pages * 2 + n_pages / 16 + 4096
	b: Bench_Pdf_Builder
	builder_init(&b, est, objstm_cap, nbuckets = 1)
	defer builder_destroy(&b)

	catalog := builder_alloc(&b)
	font := builder_alloc(&b)
	form := builder_alloc(&b)
	res := builder_alloc(&b)
	shared_content := builder_alloc(&b)

	builder_add_compressed(&b, font, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
	form_ops := "0.2 0.4 0.7 rg 10 10 80 80 re f"
	builder_write_raw_str(&b, form, fmt.tprintf("<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Length %d >>\nstream\n%s\nendstream", len(form_ops), form_ops))
	builder_add_compressed(&b, res, fmt.tprintf("<< /Font << /F1 %d 0 R >> /XObject << /Fr %d 0 R >> >>", font, form))
	page_ops := "q 1 0 0 1 0 0 cm /Fr Do Q BT /F1 12 Tf 20 20 Td (OK) Tj ET"
	builder_write_raw_str(&b, shared_content, fmt.tprintf("<< /Length %d >>\nstream\n%s\nendstream", len(page_ops), page_ops))

	// Pre-compute bottom-up levels (leaves -> ... -> root).
	Level_Info :: struct {
		start: u32,
		count: int,
	}
	levels := make([dynamic]Level_Info, 0, 8, context.allocator)
	defer delete(levels)

	// Level 0 = leaves
	leaf_start := builder_alloc(&b, u32(n_pages))
	append(&levels, Level_Info{start = leaf_start, count = n_pages})

	cur_count := n_pages
	for cur_count > 1 {
		next_count := (cur_count + K - 1) / K
		lvl_start := builder_alloc(&b, u32(next_count))
		append(&levels, Level_Info{start = lvl_start, count = next_count})
		cur_count = next_count
	}
	root_pages := levels[len(levels) - 1].start

	// Emit leaves (with known level-1 parents).
	lvl1 := levels[1]
	tmp: [256]u8
	for i := 0; i < n_pages; i += 1 {
		parent_id := lvl1.start + u32(i / K)
		s := fmt.bprintf(tmp[:], "<< /Type /Page /Parent %d 0 R /Contents %d 0 R >>", parent_id, shared_content)
		builder_add_compressed(&b, leaf_start + u32(i), s)
	}

	// Emit internal /Pages nodes bottom-up.
	sub_counts := make([]i64, n_pages, context.allocator)
	defer delete(sub_counts)
	for i := 0; i < n_pages; i += 1 {
		sub_counts[i] = 1
	}

	ksb: strings.Builder
	strings.builder_init(&ksb, context.allocator)
	defer strings.builder_destroy(&ksb)

	next_sub := make([]i64, (n_pages + K - 1) / K, context.allocator)
	defer delete(next_sub)

	for li := 1; li < len(levels); li += 1 {
		child_lvl := levels[li - 1]
		cur_lvl := levels[li]
		is_root := li == len(levels) - 1
		for g := 0; g < cur_lvl.count; g += 1 {
			a := g * K
			end := min(child_lvl.count, a + K)
			tot: i64 = 0
			strings.builder_reset(&ksb)
			strings.write_string(&ksb, "<< /Type /Pages ")
			if !is_root {
				parent_id := levels[li + 1].start + u32(g / K)
				fmt.sbprintf(&ksb, "/Parent %d 0 R ", parent_id)
			} else {
				fmt.sbprintf(&ksb, "/MediaBox [0 0 612 792] /Rotate 90 /Resources %d 0 R ", res)
			}
			strings.write_string(&ksb, "/Kids [")
			for c := a; c < end; c += 1 {
				if c > a {
					strings.write_byte(&ksb, ' ')
				}
				fmt.sbprintf(&ksb, "%d 0 R", child_lvl.start + u32(c))
				tot += sub_counts[c]
			}
			fmt.sbprintf(&ksb, "] /Count %d >>", tot)
			builder_add_compressed(&b, cur_lvl.start + u32(g), strings.to_string(ksb))
			next_sub[g] = tot
		}
		for g := 0; g < cur_lvl.count; g += 1 {
			sub_counts[g] = next_sub[g]
		}
	}

	// Emit N outline items grouped into chapters of 1000.
	PER :: 1000
	n_chapters := (n_pages + PER - 1) / PER
	out_root := builder_alloc(&b)
	ch_start := builder_alloc(&b, u32(n_chapters))
	it_start := builder_alloc(&b, u32(n_pages))

	for c := 0; c < n_chapters; c += 1 {
		a := c * PER
		end := min(n_pages, a + PER)
		strings.builder_reset(&ksb)
		fmt.sbprintf(&ksb, "<< /Title (Ch %d) /Parent %d 0 R", c + 1, out_root)
		if c > 0 { fmt.sbprintf(&ksb, " /Prev %d 0 R", ch_start + u32(c - 1)) }
		if c + 1 < n_chapters { fmt.sbprintf(&ksb, " /Next %d 0 R", ch_start + u32(c + 1)) }
		fmt.sbprintf(&ksb, " /First %d 0 R /Last %d 0 R /Count %d /Dest [%d 0 R /Fit] >>",
			it_start + u32(a), it_start + u32(end - 1), -(end - a), leaf_start + u32(a))
		builder_add_compressed(&b, ch_start + u32(c), strings.to_string(ksb))

		for i := a; i < end; i += 1 {
			strings.builder_reset(&ksb)
			fmt.sbprintf(&ksb, "<< /Title (P %d) /Parent %d 0 R", i + 1, ch_start + u32(c))
			if i > a { fmt.sbprintf(&ksb, " /Prev %d 0 R", it_start + u32(i - 1)) }
			if i + 1 < end { fmt.sbprintf(&ksb, " /Next %d 0 R", it_start + u32(i + 1)) }
			fmt.sbprintf(&ksb, " /Dest [%d 0 R /Fit] >>", leaf_start + u32(i))
			builder_add_compressed(&b, it_start + u32(i), strings.to_string(ksb))
		}
	}
	builder_add_compressed(
		&b,
		out_root,
		fmt.tprintf("<< /Type /Outlines /First %d 0 R /Last %d 0 R /Count %d >>", ch_start, ch_start + u32(n_chapters - 1), n_chapters),
	)
	builder_add_compressed(
		&b,
		catalog,
		fmt.tprintf("<< /Type /Catalog /Pages %d 0 R /Outlines %d 0 R /PageMode /UseOutlines >>", root_pages, out_root),
	)

	bytes := builder_finish_xrefstm(&b, catalog)
	return bytes, len(b.xref)
}

// Build an infinito-style degenerate deep /Pages chain packed across randomized ObjStms + XRefStm.
@(private)
build_infinito_deep_pdf :: proc(n_pages: int, objstm_cap: int, wrong_count := false) -> ([]u8, int) {
	est := n_pages * 3 + 128
	nbuckets := max(1, (n_pages * 2) / max(1, objstm_cap))
	b: Bench_Pdf_Builder
	builder_init(&b, est, objstm_cap, nbuckets = nbuckets)
	defer builder_destroy(&b)

	catalog := builder_alloc(&b)
	font := builder_alloc(&b)
	form := builder_alloc(&b)
	res := builder_alloc(&b)
	shared_content := builder_alloc(&b)

	builder_add_compressed(&b, font, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
	form_ops := "0.1 0.5 0.2 rg 0 0 100 100 re f"
	builder_write_raw_str(&b, form, fmt.tprintf("<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Length %d >>\nstream\n%s\nendstream", len(form_ops), form_ops))
	builder_add_compressed(&b, res, fmt.tprintf("<< /Font << /F1 %d 0 R >> /XObject << /Fr %d 0 R >> >>", font, form))
	page_ops := "q 1 0 0 1 0 0 cm /Fr Do Q"
	builder_write_raw_str(&b, shared_content, fmt.tprintf("<< /Length %d >>\nstream\n%s\nendstream", len(page_ops), page_ops))

	nodes_start := builder_alloc(&b, u32(n_pages))
	pages_start := builder_alloc(&b, u32(n_pages))

	tmp: [256]u8
	for k := 0; k < n_pages; k += 1 {
		node_id := nodes_start + u32(k)
		page_id := pages_start + u32(k)
		s: string
		if k == 0 {
			if n_pages == 1 {
				s = fmt.bprintf(tmp[:], "<< /Type /Pages /Count %d /MediaBox [0 0 612 792] /Rotate 0 /Resources %d 0 R /Kids [%d 0 R] >>", n_pages - k, res, page_id)
			} else {
				s = fmt.bprintf(tmp[:], "<< /Type /Pages /Count %d /MediaBox [0 0 612 792] /Rotate 0 /Resources %d 0 R /Kids [%d 0 R %d 0 R] >>", n_pages - k, res, page_id, node_id + 1)
			}
		} else if k < n_pages - 1 {
			count := n_pages - k + (1 if wrong_count && k == n_pages-2 else 0)
			s = fmt.bprintf(tmp[:], "<< /Type /Pages /Count %d /Parent %d 0 R /Kids [%d 0 R %d 0 R] >>", count, node_id - 1, page_id, node_id + 1)
		} else {
			s = fmt.bprintf(tmp[:], "<< /Type /Pages /Count 1 /Parent %d 0 R /Kids [%d 0 R] >>", node_id - 1, page_id)
		}
		builder_add_compressed(&b, node_id, s)

		ps := fmt.bprintf(tmp[:], "<< /Type /Page /Parent %d 0 R /Contents %d 0 R >>", node_id, shared_content)
		builder_add_compressed(&b, page_id, ps)
	}

	builder_add_compressed(&b, catalog, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", nodes_start))
	bytes := builder_finish_xrefstm(&b, catalog)
	return bytes, len(b.xref)
}

// Build a pergamino-style 1,000-page PDF (K=31, 33 intermediate nodes, shared Form XObject + Font + Resources).
@(private)
build_pergamino_1000_pdf :: proc(use_objstm: bool) -> []u8 {
	N :: 1000
	K :: 31
	M :: (N + K - 1) / K // 33 intermediate /Pages nodes!
	objstm_cap := 256 if use_objstm else 0

	b: Bench_Pdf_Builder
	builder_init(&b, N * 2 + M + 64, objstm_cap, nbuckets = 1)
	defer builder_destroy(&b)

	catalog := builder_alloc(&b)
	root := builder_alloc(&b)
	font := builder_alloc(&b)
	form := builder_alloc(&b)
	res := builder_alloc(&b)

	builder_add_compressed(&b, font, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
	// Shared cenefa Form XObject (~2 KiB FlateDecode payload)
	cenefa_sb: strings.Builder
	strings.builder_init(&cenefa_sb, context.temp_allocator)
	for i := 0; i < 48; i += 1 {
		fmt.sbprintf(&cenefa_sb, "0.4 0.3 0.6 rg %.1f %.1f 20 20 re f ", f64(i * 15), f64((i % 7) * 100))
	}
	comp_form := zlib_compress(cenefa_sb.buf[:], context.temp_allocator)
	builder_write_raw_obj(
		&b,
		form,
		make_stream_obj_bytes("/Type /XObject /Subtype /Form /BBox [0 0 1000 1000] /Filter /FlateDecode", comp_form, context.temp_allocator),
	)
	builder_add_compressed(&b, res, fmt.tprintf("<< /XObject << /Fr %d 0 R >> /Font << /F1 %d 0 R >> >>", form, font))

	inter_start := builder_alloc(&b, u32(M))
	pages_start := builder_alloc(&b, u32(N))
	conts_start := builder_alloc(&b, u32(N))

	// Write compressed /Contents streams
	page_body_sb: strings.Builder
	strings.builder_init(&page_body_sb, context.temp_allocator)
	for i := 0; i < N; i += 1 {
		strings.builder_reset(&page_body_sb)
		fmt.sbprintf(&page_body_sb, "0.97 0.96 0.93 rg 0 0 842 1191 re f q 0.842 0 0 1.191 0 0 cm /Fr Do Q BT /F1 24 Tf 34 30 Td (Pagina %d de %d) Tj ET", i + 1, N)
		comp_p := zlib_compress(page_body_sb.buf[:], context.temp_allocator)
		builder_write_raw_obj(
			&b,
			conts_start + u32(i),
			make_stream_obj_bytes("/Filter /FlateDecode", comp_p, context.temp_allocator),
		)
	}

	// Write intermediate /Pages nodes (33 nodes x 31 kids)
	ksb: strings.Builder
	strings.builder_init(&ksb, context.temp_allocator)
	for j := 0; j < M; j += 1 {
		a := j * K
		end := min(N, a + K)
		strings.builder_reset(&ksb)
		fmt.sbprintf(&ksb, "<< /Type /Pages /Parent %d 0 R /Kids [", root)
		for i := a; i < end; i += 1 {
			if i > a { strings.write_byte(&ksb, ' ') }
			fmt.sbprintf(&ksb, "%d 0 R", pages_start + u32(i))
		}
		fmt.sbprintf(&ksb, "] /Count %d >>", end - a)
		builder_add_compressed(&b, inter_start + u32(j), strings.to_string(ksb))
	}

	// Write /Page objects
	for i := 0; i < N; i += 1 {
		parent := inter_start + u32(i / K)
		builder_add_compressed(
			&b,
			pages_start + u32(i),
			fmt.tprintf("<< /Type /Page /Parent %d 0 R /Contents %d 0 R >>", parent, conts_start + u32(i)),
		)
	}

	// Write root /Pages (33 kids) + Catalog
	strings.builder_reset(&ksb)
	strings.write_string(&ksb, "<< /Type /Pages /Kids [")
	for j := 0; j < M; j += 1 {
		if j > 0 { strings.write_byte(&ksb, ' ') }
		fmt.sbprintf(&ksb, "%d 0 R", inter_start + u32(j))
	}
	fmt.sbprintf(&ksb, "] /Count %d /MediaBox [0 0 842 1191] /Resources %d 0 R >>", N, res)
	builder_add_compressed(&b, root, strings.to_string(ksb))
	builder_add_compressed(&b, catalog, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", root))

	if use_objstm {
		return builder_finish_xrefstm(&b, catalog)
	}
	return builder_finish_classic(&b, catalog)
}

@(test)
test_bench_million_balanced_objstm_xrefstm_outlines :: proc(t: ^testing.T) {
	when ODIN_OPTIMIZATION_MODE >= .Speed {
		N_PAGES :: 1_000_000
	} else {
		N_PAGES :: 10_000
	}
	t_build := time.tick_now()
	pdf_bytes, total_objs := build_balanced_million_pdf(N_PAGES, 2000)
	defer delete(pdf_bytes)
	build_ms := time.duration_milliseconds(time.tick_since(t_build))

	tmp_path := "/tmp/haydee_bench_balanced.pdf"
	w_err := os.write_entire_file(tmp_path, pdf_bytes)
	testing.expect(t, w_err == nil)
	defer os.remove(tmp_path)

	// 1. Cold open_bytes + jump page 0 and page N-1
	// Also measure raw XRefStm inflate floor vs full open_bytes to see overhead.
	t0 := time.tick_now()
	doc, oerr := pdf.open_bytes(pdf_bytes)
	open_bytes_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expect_value(t, oerr, pdf.Error.None)
	defer pdf.close(&doc)

	// Time raw decompress_zlib on the document's XRefStm payload alone
	xref_inflate_ms := 0.0
	if len(doc.xref_sections) > 0 && len(doc.xref_sections[0].stm_data) > 0 {
		comp_tmp := make([dynamic]u8, 0, len(doc.xref_sections[0].stm_data) / 2, context.temp_allocator)
		_ = deflate.compress_zlib(&comp_tmp, doc.xref_sections[0].stm_data, allocator = context.temp_allocator)
		dec_tmp := make([dynamic]u8, 0, len(doc.xref_sections[0].stm_data), context.temp_allocator)
		ti := time.tick_now()
		_ = deflate.decompress_zlib(&dec_tmp, comp_tmp[:], len(doc.xref_sections[0].stm_data), allocator = context.temp_allocator)
		xref_inflate_ms = time.duration_milliseconds(time.tick_since(ti))
	}

	testing.expect_value(t, pdf.page_count(&doc), i64(N_PAGES))

	tp0 := time.tick_now()
	p0, e0 := pdf.get_page(&doc, 0)
	p0_ms := time.duration_milliseconds(time.tick_since(tp0))
	p0_objstm := len(doc.objstm_cache)
	testing.expect_value(t, e0, pdf.Error.None)
	testing.expect_value(t, p0.media_box, [4]f64{0, 0, 612, 792})
	testing.expect_value(t, p0.rotate, i32(90))
	testing.expect(t, p0.has_resources)
	pdf.free_page_info(&p0)

	tpl := time.tick_now()
	pl, el := pdf.get_page(&doc, i64(N_PAGES - 1))
	plast_cold_ms := time.duration_milliseconds(time.tick_since(tpl))
	pl_objstm := len(doc.objstm_cache) - p0_objstm
	testing.expect_value(t, el, pdf.Error.None)
	testing.expect_value(t, pl.media_box, [4]f64{0, 0, 612, 792})
	testing.expect_value(t, pl.rotate, i32(90))
	testing.expect(t, pl.has_resources)
	pdf.free_page_info(&pl)

	tplw := time.tick_now()
	plw, elw := pdf.get_page(&doc, i64(N_PAGES - 1))
	plast_warm_ms := time.duration_milliseconds(time.tick_since(tplw))
	testing.expect_value(t, elw, pdf.Error.None)
	pdf.free_page_info(&plw)

	// 2. Cold open_file (mmap) + jump page N-1
	tf := time.tick_now()
	fdoc, ferr := pdf.open_file(tmp_path)
	open_file_ms := time.duration_milliseconds(time.tick_since(tf))
	testing.expect_value(t, ferr, pdf.Error.None)
	defer pdf.close(&fdoc)
	tfl := time.tick_now()
	fpl, fel := pdf.get_page(&fdoc, i64(N_PAGES - 1))
	flast_ms := time.duration_milliseconds(time.tick_since(tfl))
	testing.expect_value(t, fel, pdf.Error.None)
	pdf.free_page_info(&fpl)

	log.infof(
		"[BENCH] balanced N=%d objs=%d size=%.2fMiB (build=%.1fms): open_bytes=%.3fms (raw_zlib=%.3fms) open_file=%.3fms page0=%.3fms (objstm=%d) pageLast_cold=%.3fms (objstm=%d) pageLast_warm=%.3fms file_pageLast=%.3fms arena=%dB",
		N_PAGES, total_objs, f64(len(pdf_bytes)) / (1024 * 1024), build_ms,
		open_bytes_ms, xref_inflate_ms, open_file_ms, p0_ms, p0_objstm, plast_cold_ms, pl_objstm, plast_warm_ms, flast_ms,
		doc.index_arena.total_used,
	)
}

@(test)
test_bench_infinito_deep_objstm :: proc(t: ^testing.T) {
	when ODIN_OPTIMIZATION_MODE >= .Speed {
		N_DEEP :: 10_000
	} else {
		N_DEEP :: 1_000
	}
	pdf_bytes, total_objs := build_infinito_deep_pdf(N_DEEP, 200)
	defer delete(pdf_bytes)

	t0 := time.tick_now()
	doc, oerr := pdf.open_bytes(pdf_bytes)
	open_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expect_value(t, oerr, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(N_DEEP))

	tp0 := time.tick_now()
	p0, e0 := pdf.get_page(&doc, 0)
	p0_ms := time.duration_milliseconds(time.tick_since(tp0))
	testing.expect_value(t, e0, pdf.Error.None)
	testing.expect(t, p0.has_resources)
	testing.expect(t, !doc.index_attempted)
	pdf.free_page_info(&p0)

	tpl := time.tick_now()
	pl, el := pdf.get_page(&doc, i64(N_DEEP - 1))
	plast_ms := time.duration_milliseconds(time.tick_since(tpl))
	testing.expect_value(t, el, pdf.Error.None)
	testing.expect_value(t, pl.media_box, [4]f64{0, 0, 612, 792})
	testing.expect(t, pl.has_resources)
	testing.expect(t, len(doc.page_index) > 0)
	testing.expect(t, doc.objstm_bytes <= doc.opts.objstm_cache_bytes)
	pdf.free_page_info(&pl)

	log.infof(
		"[BENCH] infinito_deep N=%d objs=%d size=%.2fMiB: open=%.3fms page0=%.3fms pageLast=%.3fms objstm_clock=%d cached_objstms=%d",
		N_DEEP, total_objs, f64(len(pdf_bytes)) / (1024 * 1024),
		open_ms, p0_ms, plast_ms, doc.objstm_clock, len(doc.objstm_cache),
	)
}

@(test)
test_bench_pergamino_1000p_shared_resources_seq_pages :: proc(t: ^testing.T) {
	for use_objstm in ([2]bool{false, true}) {
		pdf_bytes := build_pergamino_1000_pdf(use_objstm)
		defer delete(pdf_bytes)

		t0 := time.tick_now()
		doc, oerr := pdf.open_bytes(pdf_bytes)
		open_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expect_value(t, oerr, pdf.Error.None)
		defer pdf.close(&doc)

		testing.expect_value(t, pdf.page_count(&doc), i64(1000))

		// Resolve pages 0..11 (1..12) sequentially and measure timings + ObjStm cache hits.
		page_times: [12]f64
		for p_idx := 0; p_idx < 12; p_idx += 1 {
			tp := time.tick_now()
			page, perr := pdf.get_page(&doc, i64(p_idx))
			testing.expect_value(t, perr, pdf.Error.None)
			testing.expect(t, page.has_resources)

			// Resolve & decode page /Contents stream
			if cref, ok := page.contents.(pdf.Obj_Ref); ok {
				cobj, cerr := pdf.resolve_object(&doc, cref)
				testing.expect_value(t, cerr, pdf.Error.None)
				if stm, is_stm := cobj.(pdf.Stream_Ref); is_stm {
					dec, derr := pdf.read_stream_decoded(&doc, stm, cref)
					testing.expect_value(t, derr, pdf.Error.None)
					delete(dec)
				}
				pdf.free_object(&cobj)
			}
			pdf.free_page_info(&page)
			page_times[p_idx] = time.duration_milliseconds(time.tick_since(tp))
		}

		// Compute median of pages 1..11 (scroll)
		rest := page_times[1:]
		slice.sort(rest)
		scroll_med := rest[len(rest) / 2]

		// Also verify instrumented Reader_At byte traffic for pages 0..11
		br := Bench_Reader{data = pdf_bytes}
		rdoc, rerr := pdf.open_reader_at(i64(len(pdf_bytes)), bench_read_at, &br)
		testing.expect_value(t, rerr, pdf.Error.None)
		open_read_bytes := br.bytes_read
		for p_idx := 0; p_idx < 12; p_idx += 1 {
			page, perr := pdf.get_page(&rdoc, i64(p_idx))
			testing.expect_value(t, perr, pdf.Error.None)
			pdf.free_page_info(&page)
		}
		pages_read_bytes := br.bytes_read - open_read_bytes
		total_objstm_lookups := rdoc.objstm_clock
		cached_objstm_count := len(rdoc.objstm_cache)
		pdf.close(&rdoc)

	// Verify tail jump (page 999) + sequential scroll across pages 960..971 as well!
		t_j999 := time.tick_now()
		p999, e999 := pdf.get_page(&doc, 999)
		j999_ms := time.duration_milliseconds(time.tick_since(t_j999))
		testing.expect_value(t, e999, pdf.Error.None)
		pdf.free_page_info(&p999)

		log.infof(
			"[BENCH] pergamino_1000p objstm=%v size=%.2fKiB: open=%.3fms salto_p0=%.3fms scroll_p1..11_med=%.3fms jump_p999=%.3fms reader_open=%dB reader_12pages=%dB objstm_lookups=%d objstm_cached=%d",
			use_objstm, f64(len(pdf_bytes)) / 1024.0,
			open_ms, page_times[0], scroll_med, j999_ms,
			open_read_bytes, pages_read_bytes, total_objstm_lookups, cached_objstm_count,
		)
	}
}

@(test)
test_bench_arena_singularities_if_present :: proc(t: ^testing.T) {
	perg_path := "/tmp/pdf-arena/out/singularidad_pergamino.pdf"
	if os.exists(perg_path) {
		t0 := time.tick_now()
		pdoc, perr := pdf.open_file(perg_path)
		open_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expect_value(t, perr, pdf.Error.None)
		defer pdf.close(&pdoc)

		testing.expect(t, pdf.page_count(&pdoc) >= 100)
		times: [12]f64
		for i := 0; i < 12; i += 1 {
			tp := time.tick_now()
			pg, gerr := pdf.get_page(&pdoc, i64(i))
			testing.expect_value(t, gerr, pdf.Error.None)
			testing.expect(t, pg.has_resources)
			pdf.free_page_info(&pg)
			times[i] = time.duration_milliseconds(time.tick_since(tp))
		}
		rest := times[1:]
		slice.sort(rest)
		log.infof(
			"[BENCH] real_singularidad_pergamino pages=%d: open=%.3fms salto_p0=%.3fms scroll_p1..11_med=%.3fms",
			pdf.page_count(&pdoc), open_ms, times[0], rest[len(rest) / 2],
		)
	}

	inf_path := "/tmp/pdf-arena/out/singularidad_infinito.pdf"
	if os.exists(inf_path) {
		t0 := time.tick_now()
		idoc, ierr := pdf.open_file(inf_path)
		open_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expect_value(t, ierr, pdf.Error.None)
		defer pdf.close(&idoc)

		pcnt := pdf.page_count(&idoc)
		testing.expect_value(t, pcnt, i64(1_000_000))

		tp0 := time.tick_now()
		p0, e0 := pdf.get_page(&idoc, 0)
		p0_ms := time.duration_milliseconds(time.tick_since(tp0))
		testing.expect_value(t, e0, pdf.Error.None)
		testing.expect(t, p0.has_resources)
		pdf.free_page_info(&p0)

		when ODIN_OPTIMIZATION_MODE >= .Speed {
			tpl := time.tick_now()
			pl, el := pdf.get_page(&idoc, pcnt - 1)
			pl_ms := time.duration_milliseconds(time.tick_since(tpl))
			testing.expect_value(t, el, pdf.Error.None)
			testing.expect(t, pl.has_resources)
			pdf.free_page_info(&pl)
			log.infof(
				"[BENCH] real_singularidad_infinito pages=%d: open=%.3fms page0=%.3fms page999999=%.3fms objstm_cached=%d objstm_bytes=%.2fMiB",
				pcnt, open_ms, p0_ms, pl_ms, len(idoc.objstm_cache), f64(idoc.objstm_bytes) / (1024 * 1024),
			)
		} else {
			log.infof(
				"[BENCH] real_singularidad_infinito pages=%d (ASan open+p0): open=%.3fms page0=%.3fms arena=%dB",
				pcnt, open_ms, p0_ms, idoc.index_arena.total_used,
			)
		}
	}
}

@(test)
test_bench_inline_ancestor_resources_lazy_o1 :: proc(t: ^testing.T) {
	// Verify O(1) inline /Resources extraction from an ancestor /Pages node (> 32 kids)
	// in both Classic (In_Use) and ObjStm (Compressed) encodings without parsing all /Kids.
	N :: 64
	for use_objstm in ([2]bool{false, true}) {
		b: Bench_Pdf_Builder
		builder_init(&b, N + 16, 128 if use_objstm else 0, nbuckets = 1)
		defer builder_destroy(&b)

		catalog := builder_alloc(&b)
		root := builder_alloc(&b)
		font := builder_alloc(&b)
		pages_start := builder_alloc(&b, N)

		builder_add_compressed(&b, font, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
		for i := 0; i < N; i += 1 {
			builder_add_compressed(&b, pages_start + u32(i), fmt.tprintf("<< /Type /Page /Parent %d 0 R >>", root))
		}

		ksb: strings.Builder
		strings.builder_init(&ksb, context.temp_allocator)
		strings.write_string(&ksb, "<< /Type /Pages /Kids [")
		for i := 0; i < N; i += 1 {
			if i > 0 { strings.write_byte(&ksb, ' ') }
			fmt.sbprintf(&ksb, "%d 0 R", pages_start + u32(i))
		}
		fmt.sbprintf(&ksb, "] /Count %d /MediaBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> >> >>", N, font)
		builder_add_compressed(&b, root, strings.to_string(ksb))
		builder_add_compressed(&b, catalog, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", root))

		pdf_bytes := builder_finish_xrefstm(&b, catalog) if use_objstm else builder_finish_classic(&b, catalog)
		defer delete(pdf_bytes)

		doc, oerr := pdf.open_bytes(pdf_bytes)
		testing.expect_value(t, oerr, pdf.Error.None)
		defer pdf.close(&doc)

		for idx in ([2]i64{0, N - 1}) {
			p, perr := pdf.get_page(&doc, idx)
			testing.expect_value(t, perr, pdf.Error.None)
			testing.expect(t, p.has_resources)
			rd, ok_rd := p.resources.(pdf.Dict)
			testing.expect(t, ok_rd)
			fdict, ok_fd := pdf.dict_get_dict(rd, "Font")
			testing.expect(t, ok_fd)
			fref, ok_fr := pdf.dict_get_ref(fdict, "F1")
			testing.expect(t, ok_fr && fref.num == font)
			pdf.free_page_info(&p)
		}
	}
}

@(test)
test_objstm_pinning_under_tiny_eviction_budget :: proc(t: ^testing.T) {
	// Regression test for ObjStm eviction while scanning wide /Pages /Kids and indirect attrs in ObjStms:
	// Every object lives in its own ObjStm (> 512B padded or > cache budget) and Open_Options{objstm_cache_bytes = 512}
	// forces continuous LRU eviction on every child/indirect lookup under ASan.
	KIDS :: 48
	b: Bench_Pdf_Builder
	builder_init(&b, KIDS + 16, objstm_cap = 1, nbuckets = 1)
	defer builder_destroy(&b)

	catalog := builder_alloc(&b)
	root := builder_alloc(&b)
	cnt_obj := builder_alloc(&b)
	mb_obj := builder_alloc(&b)
	cb_obj := builder_alloc(&b)
	rot_obj := builder_alloc(&b)
	res_obj := builder_alloc(&b)
	pages_start := builder_alloc(&b, KIDS)

	// Pad each compressed object so EVERY single ObjStm exceeds objstm_cache_bytes = 512,
	// forcing continuous eviction on every child/attr lookup while pinned entries stay alive.
	pad := strings.repeat("0123456789ABCDEF", 36, context.temp_allocator)
	builder_add_compressed(&b, cnt_obj, fmt.tprintf("%d %% %s\n", KIDS, pad))
	builder_add_compressed(&b, mb_obj, fmt.tprintf("[0 0 612 792] %% %s\n", pad))
	builder_add_compressed(&b, cb_obj, fmt.tprintf("[10 20 600 780] %% %s\n", pad))
	builder_add_compressed(&b, rot_obj, fmt.tprintf("90 %% %s\n", pad))
	builder_add_compressed(&b, res_obj, fmt.tprintf("<< /ProcSet [/PDF] >> %% %s\n", pad))

	for i := 0; i < KIDS; i += 1 {
		builder_add_compressed(&b, pages_start + u32(i), fmt.tprintf("<< /Type /Page /Parent %d 0 R >> %% %s\n", root, pad))
	}

	ksb: strings.Builder
	strings.builder_init(&ksb, context.temp_allocator)
	strings.write_string(&ksb, "<< /Type /Pages /Kids [")
	for i := 0; i < KIDS; i += 1 {
		if i > 0 { strings.write_byte(&ksb, ' ') }
		fmt.sbprintf(&ksb, "%d 0 R", pages_start + u32(i))
	}
	fmt.sbprintf(
		&ksb,
		"] /Count %d 0 R /MediaBox %d 0 R /CropBox %d 0 R /Rotate %d 0 R /Resources %d 0 R >> %% %s\n",
		cnt_obj, mb_obj, cb_obj, rot_obj, res_obj, pad,
	)
	builder_add_compressed(&b, root, strings.to_string(ksb))
	builder_add_compressed(&b, catalog, fmt.tprintf("<< /Type /Catalog /Pages %d 0 R >>", root))

	pdf_bytes := builder_finish_xrefstm(&b, catalog)
	defer delete(pdf_bytes)

	opts := pdf.DEFAULT_OPEN_OPTIONS
	opts.objstm_cache_bytes = 512
	doc, oerr := pdf.open_bytes(pdf_bytes, opts)
	testing.expect_value(t, oerr, pdf.Error.None)
	defer pdf.close(&doc)

	testing.expect_value(t, pdf.page_count(&doc), i64(KIDS))
	for idx in ([3]i64{0, 23, KIDS - 1}) {
		p, perr := pdf.get_page(&doc, idx)
		testing.expect_value(t, perr, pdf.Error.None)
		testing.expect_value(t, p.ref.num, pages_start + u32(idx))
		testing.expect_value(t, p.media_box, [4]f64{0, 0, 612, 792})
		testing.expect(t, p.has_explicit_crop_box)
		testing.expect_value(t, p.crop_box, [4]f64{10, 20, 600, 780})
		testing.expect_value(t, p.rotate, i32(90))
		testing.expect(t, p.has_resources)
		pdf.free_page_info(&p)
	}
	// Prove continuous LRU eviction ran while root remained pinned (at most 1-2 cached entries remain unpinned).
	// Note: jumping to KIDS-1 now uses backward /Kids scanning, so it touches O(1) ObjStms instead of all KIDS.
	testing.expect(t, len(doc.objstm_cache) <= 2)
	testing.expect(t, doc.objstm_clock >= 24)
	for entry in doc.objstm_cache {
		testing.expect_value(t, entry.pin_count, 0)
	}
}

@(test)
test_deep_index_rejects_bad_sibling_count :: proc(t: ^testing.T) {
	data, _ := build_infinito_deep_pdf(600, 100, wrong_count = true)
	defer delete(data)
	doc, err := pdf.open_bytes(data)
	testing.expect_value(t, err, pdf.Error.None)
	defer pdf.close(&doc)
	// The requested leaf precedes the malformed subtree. A failed
	// validation must leave normal forward lookup available.
	pg, pe := pdf.get_page(&doc, 90)
	testing.expect_value(t, pe, pdf.Error.None)
	defer pdf.free_page_info(&pg)
	testing.expect(t, doc.index_attempted && doc.page_index == nil)
	testing.expect(t, pg.has_resources)
}
