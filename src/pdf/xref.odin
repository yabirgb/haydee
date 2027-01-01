package haydee_pdf

import "core:mem"
import "core:slice"

// parse_pdf_header checks for %PDF-M.m within the first 1024 bytes.
parse_pdf_header :: proc(src: ^Source) -> (major: int, minor: int, err: Error) {
	if src.size < 8 {
		return 0, 0, .Invalid_Header
	}
	scan_len := int(min(src.size, i64(1024)))
	buf: [1024]u8
	if read_err := source_read_exact(src, 0, buf[:scan_len]); read_err != .None {
		return 0, 0, .Invalid_Header
	}
	for i := 0; i + 7 < scan_len; i += 1 {
		if buf[i] == '%' && buf[i+1] == 'P' && buf[i+2] == 'D' && buf[i+3] == 'F' && buf[i+4] == '-' {
			maj := buf[i+5]
			dot := buf[i+6]
			min_b := buf[i+7]
			if maj >= '0' && maj <= '9' && dot == '.' && min_b >= '0' && min_b <= '9' {
				return int(maj - '0'), int(min_b - '0'), .None
			}
		}
	}
	return 0, 0, .Invalid_Header
}

// find_startxref locates the last `startxref` in the tail of the file and validates its byte offset.
find_startxref :: proc(src: ^Source) -> (offset: i64, err: Error) {
	tail_window := min(src.size, i64(4096))
	search_start := src.size - tail_window
	needle := [9]u8{'s', 't', 'a', 'r', 't', 'x', 'r', 'e', 'f'}

	pos := src.size
	for pos > search_start {
		found_off, ok := source_rfind_last(src, search_start, pos, needle[:])
		if !ok {
			break
		}
		// Ensure word boundary before `startxref`
		if found_off > 0 {
			prev_b, prev_ok := source_read_byte(src, found_off - 1)
			if prev_ok && !is_pdf_whitespace(prev_b) {
				pos = found_off + i64(len(needle)) - 1
				continue
			}
		}
		// Ensure whitespace/EOL immediately after `startxref`
		after_b, after_ok := source_read_byte(src, found_off + 9)
		if !after_ok || !is_pdf_whitespace(after_b) {
			pos = found_off + i64(len(needle)) - 1
			continue
		}

		l := lexer_init(src, found_off + 9, src.size, 16)
		scratch: [128]u8 = ---
		tok, tok_err := lexer_next_token_stack(&l, scratch[:])
		if tok_err != .None || tok.kind != .Int {
			return 0, .Invalid_StartXRef
		}
		if tok.int_val < 0 || tok.int_val >= src.size {
			return 0, .Invalid_StartXRef
		}
		return tok.int_val, .None
	}

	return 0, .Invalid_StartXRef
}

@(private)
check_visit_xref :: proc(visited: ^[dynamic]i64, offset, file_size: i64, max_sections: int) -> Error {
	if offset < 0 || offset >= file_size {
		return .Invalid_XRef
	}
	for v in visited^ {
		if v == offset {
			return .XRef_Loop
		}
	}
	if len(visited^) >= max_sections {
		return .XRef_Too_Deep
	}
	append(visited, offset)
	return .None
}

// load_xref_chain parses the XRef/trailer chain starting at start_offset,
// guarding against /Prev and /XRefStm loops, negative offsets, and overlapping /Index.
load_xref_chain :: proc(doc: ^Document, start_offset: i64) -> Error {
	arena_alloc := doc_arena_allocator(doc)
	visited := make([dynamic]i64, 0, 16, context.temp_allocator)
	defer delete(visited)

	// Queue of pending XRef offsets; cur_offset follows /Prev, companion XRefStm parsed in-place.
	cur_offset := start_offset
	has_next := true
	first_section := true

	for has_next {
		has_next = false
		check_visit_xref(&visited, cur_offset, doc.src.size, doc.opts.max_xref_sections) or_return

		// Skip leading whitespace/comments at cur_offset to distinguish Classic `xref` vs XRefStm.
		l := lexer_init(&doc.src, cur_offset, doc.src.size, doc.opts.max_tokens_per_obj)
		lexer_skip_ws_and_comments(&l)
		if l.pos >= doc.src.size {
			return .Invalid_XRef
		}

		is_classic := false
		if l.pos + 4 <= doc.src.size {
			hdr: [4]u8
			if source_read_exact(&doc.src, l.pos, hdr[:]) == .None && string(hdr[:]) == "xref" {
				b4, ok4 := source_read_byte(&doc.src, l.pos + 4)
				if !ok4 || is_pdf_whitespace(b4) {
					is_classic = true
				}
			}
		}

		if is_classic {
			sec_idx := len(doc.xref_sections)
			trailer_dict, prev_off, has_prev, stm_off, has_stm, err := parse_classic_xref_section(doc, l.pos, first_section)
			if err != .None {
				if !first_section {
					tmp := Object(trailer_dict)
					free_object(&tmp, context.temp_allocator)
				}
				return err
			}
			if first_section {
				doc.trailer = trailer_dict
				first_section = false
			} else {
				tmp := Object(trailer_dict)
				free_object(&tmp, context.temp_allocator)
			}

			if has_stm {
				check_visit_xref(&visited, stm_off, doc.src.size, doc.opts.max_xref_sections) or_return
				stm_idx := len(doc.xref_sections)
				stm_dict, stm_prev, stm_has_prev, stm_err := parse_xref_stream_section(doc, stm_off, true, false)
				if stm_err != .None {
					tmp := Object(stm_dict)
					free_object(&tmp, context.temp_allocator)
					return stm_err
				}
				if stm_has_prev {
					// If an /XRefStm specifies a /Prev pointing back into visited, check_visit catches loop.
					check_visit_xref(&visited, stm_prev, doc.src.size, doc.opts.max_xref_sections) or_return
					// Remove from visited so normal chain can follow if needed, or follow only if !has_prev
					pop(&visited)
					if !has_prev {
						cur_offset = stm_prev
						has_next = true
					}
				}
				tmp := Object(stm_dict)
				free_object(&tmp, context.temp_allocator)
				doc.xref_sections[sec_idx].xref_stm_idx = stm_idx
			}

			if has_prev {
				cur_offset = prev_off
				has_next = true
			}
		} else {
			stm_dict, prev_off, has_prev, err := parse_xref_stream_section(doc, l.pos, false, first_section)
			if err != .None {
				if !first_section {
					tmp := Object(stm_dict)
					free_object(&tmp, context.temp_allocator)
				}
				return err
			}
			if first_section {
				doc.trailer = stm_dict
				first_section = false
			} else {
				tmp := Object(stm_dict)
				free_object(&tmp, context.temp_allocator)
			}
			if has_prev {
				cur_offset = prev_off
				has_next = true
			}
		}
	}

	_ = arena_alloc
	return .None
}

@(private)
parse_classic_xref_section :: proc(
	doc: ^Document,
	xref_offset: i64,
	keep_trailer_in_arena: bool,
) -> (
	trailer: Dict,
	prev_off: i64,
	has_prev: bool,
	xref_stm_off: i64,
	has_xref_stm: bool,
	err: Error,
) {
	arena_alloc := doc_arena_allocator(doc)
	l := lexer_init(&doc.src, xref_offset + 4, doc.src.size, doc.opts.max_tokens_per_obj)
	subs := make([dynamic]Classic_Subsection, 0, 8, context.temp_allocator)
	defer delete(subs)

	for {
		lexer_skip_ws_and_comments(&l)
		if l.pos >= doc.src.size {
			return {}, 0, false, 0, false, .Invalid_XRef
		}

		scratch: [128]u8 = ---
		t1, e1 := lexer_next_token_stack(&l, scratch[:])
		if e1 != .None {
			return {}, 0, false, 0, false, .Invalid_XRef
		}
		if t1.kind == .Keyword && t1.text == "trailer" {
			break
		}
		if t1.kind != .Int || t1.int_val < 0 || t1.int_val > i64(max(u32)) {
			return {}, 0, false, 0, false, .Invalid_XRef
		}
		first_obj := u32(t1.int_val)

		t2, e2 := lexer_next_token_stack(&l, scratch[:])
		if e2 != .None || t2.kind != .Int || t2.int_val < 0 || t2.int_val > i64(max(u32)) {
			return {}, 0, false, 0, false, .Invalid_XRef
		}
		count := u32(t2.int_val)

		end_obj, ok_end := checked_add_u64(u64(first_obj), u64(count))
		if !ok_end || end_obj > u64(max(u32)) + 1 {
			return {}, 0, false, 0, false, .Integer_Overflow
		}

		// Guard against overlapping subsections within the same XRef section.
		for prev_sub in subs {
			prev_end := u64(prev_sub.first_obj) + u64(prev_sub.count)
			if u64(first_obj) < prev_end && u64(prev_sub.first_obj) < end_obj {
				return {}, 0, false, 0, false, .Overlapping_Index
			}
		}

		// Advance past single EOL after subsection header `first count` to reach entry records.
		// Skip spaces/tabs first, then consume CRLF, LF, or CR.
		for l.pos < doc.src.size {
			b, ok := source_read_byte(&doc.src, l.pos)
			if !ok {
				return {}, 0, false, 0, false, .Invalid_XRef
			}
			if b == ' ' || b == '\t' {
				l.pos += 1
				continue
			}
			if b == '\r' {
				l.pos += 1
				if b2, ok2 := source_read_byte(&doc.src, l.pos); ok2 && b2 == '\n' {
					l.pos += 1
				}
				break
			}
			if b == '\n' {
				l.pos += 1
				break
			}
			break
		}

		data_offset := l.pos
		if count > 0 {
			byte_len, ok_mul := checked_mul_i64(i64(count), 20)
			if !ok_mul {
				return {}, 0, false, 0, false, .Integer_Overflow
			}
			end_off, ok_add := checked_add_i64(data_offset, byte_len)
			if !ok_add || end_off > doc.src.size {
				return {}, 0, false, 0, false, .Invalid_XRef
			}
			// Real-world off-by-one bug (e.g. pdf.js issue7229):
			// subsection header says `1 N`, but entry 0 is `0000000000 65535 f` (object 0).
			if first_obj == 1 && count > 1 && len(subs) == 0 {
				if e0, e0_err := parse_classic_xref_entry(&doc.src, data_offset); e0_err == .None && e0.kind == .Free && e0.offset == 0 && e0.gen == 65535 {
					first_obj = 0
				}
			}
			// Eagerly validate small subsections (<= 8192 entries) and at least entry 0 for larger ones.
			validate_limit := count if count <= 8192 else u32(1)
			for idx := u32(0); idx < validate_limit; idx += 1 {
				if _, v_err := parse_classic_xref_entry(&doc.src, data_offset + i64(idx) * 20); v_err != .None {
					return {}, 0, false, 0, false, v_err
				}
			}
			l.pos = end_off
		}

		append(&subs, Classic_Subsection{
			first_obj   = first_obj,
			count       = count,
			data_offset = data_offset,
		})
	}

	// Parse trailer dictionary.
	dict_alloc := arena_alloc if keep_trailer_in_arena else context.temp_allocator
	tr_obj, tr_err := parse_object(&l, doc.opts.max_container_depth, false, dict_alloc)
	if tr_err != .None {
		return {}, 0, false, 0, false, tr_err
	}
	tr_dict, is_dict := tr_obj.(Dict)
	if !is_dict {
		tmp := tr_obj
		free_object(&tmp, dict_alloc)
		return {}, 0, false, 0, false, .Invalid_XRef
	}

	if prev_val, ok_prev := dict_get(tr_dict, "Prev"); ok_prev {
		p_int, p_ok := prev_val.(i64)
		if !p_ok || p_int < 0 || p_int >= doc.src.size {
			if !keep_trailer_in_arena {
				tmp := Object(tr_dict)
				free_object(&tmp, dict_alloc)
			}
			return {}, 0, false, 0, false, .Invalid_XRef
		}
		prev_off = p_int
		has_prev = true
	}

	if stm_val, ok_stm := dict_get(tr_dict, "XRefStm"); ok_stm {
		s_int, s_ok := stm_val.(i64)
		if !s_ok || s_int < 0 || s_int >= doc.src.size {
			if !keep_trailer_in_arena {
				tmp := Object(tr_dict)
				free_object(&tmp, dict_alloc)
			}
			return {}, 0, false, 0, false, .Invalid_XRef
		}
		xref_stm_off = s_int
		has_xref_stm = true
	}

	// Persist subsections in doc.index_arena.
	persisted_subs: []Classic_Subsection
	if len(subs) > 0 {
		s_buf, aerr := make([]Classic_Subsection, len(subs), arena_alloc)
		if aerr != nil {
			if !keep_trailer_in_arena {
				tmp := Object(tr_dict)
				free_object(&tmp, dict_alloc)
			}
			return {}, 0, false, 0, false, .Out_Of_Memory
		}
		copy(s_buf, subs[:])
		persisted_subs = s_buf
	}

	append(&doc.xref_sections, XRef_Section{
		kind         = .Classic,
		offset       = xref_offset,
		subsections  = persisted_subs,
		xref_stm_idx = -1,
	})

	return tr_dict, prev_off, has_prev, xref_stm_off, has_xref_stm, .None
}

// parse_classic_xref_entry parses and strictly bounds-checks a 20-byte classic xref entry.
parse_classic_xref_entry :: proc(src: ^Source, offset: i64) -> (XRef_Entry, Error) {
	if offset < 0 {
		return {}, .Invalid_XRef
	}
	end, ok := checked_add_i64(offset, 20)
	if !ok || end > src.size {
		return {}, .Invalid_XRef
	}
	rec: [20]u8
	if source_read_exact(src, offset, rec[:]) != .None {
		return {}, .Invalid_XRef
	}

	// Format: oooooooooo ggggg n <2-byte EOL>
	if rec[10] != ' ' || rec[16] != ' ' {
		return {}, .Invalid_XRef
	}
	if rec[17] != 'n' && rec[17] != 'f' {
		return {}, .Invalid_XRef
	}
	// Validate 2-byte EOL per ISO 32000-1 §7.5.4 (SP LF, SP CR, CR LF)
	eol_ok := (rec[18] == ' ' && (rec[19] == '\n' || rec[19] == '\r')) ||
	          (rec[18] == '\r' && rec[19] == '\n') ||
	          (rec[18] == '\n' && rec[19] == '\r')
	if !eol_ok {
		return {}, .Invalid_XRef
	}

	obj_off: i64 = 0
	for i := 0; i < 10; i += 1 {
		c := rec[i]
		if c < '0' || c > '9' {
			return {}, .Invalid_XRef
		}
		obj_off = obj_off * 10 + i64(c - '0')
	}

	gen_val: u32 = 0
	for i := 11; i < 16; i += 1 {
		c := rec[i]
		if c < '0' || c > '9' {
			return {}, .Invalid_XRef
		}
		gen_val = gen_val * 10 + u32(c - '0')
	}
	if gen_val > 65535 {
		return {}, .Invalid_XRef
	}

	if rec[17] == 'f' {
		return XRef_Entry{
			kind   = .Free,
			offset = obj_off,
			gen    = u16(gen_val),
		}, .None
	}

	if obj_off < 0 || obj_off >= src.size {
		return {}, .Invalid_XRef
	}
	return XRef_Entry{
		kind   = .In_Use,
		offset = obj_off,
		gen    = u16(gen_val),
	}, .None
}

@(private)
parse_xref_stream_section :: proc(
	doc: ^Document,
	offset: i64,
	is_companion: bool,
	keep_dict_in_arena: bool,
) -> (
	stm_dict: Dict,
	prev_off: i64,
	has_prev: bool,
	err: Error,
) {
	arena_alloc := doc_arena_allocator(doc)
	dict_alloc := arena_alloc if keep_dict_in_arena else context.temp_allocator

	l := lexer_init(&doc.src, offset, doc.src.size, doc.opts.max_tokens_per_obj)
	scratch: [128]u8 = ---
	t_num, e1 := lexer_next_token_stack(&l, scratch[:])
	if e1 != .None || t_num.kind != .Int || t_num.int_val < 0 || t_num.int_val > i64(max(u32)) {
		return {}, 0, false, .Invalid_XRef
	}
	t_gen, e2 := lexer_next_token_stack(&l, scratch[:])
	if e2 != .None || t_gen.kind != .Int || t_gen.int_val < 0 || t_gen.int_val > 65535 {
		return {}, 0, false, .Invalid_XRef
	}
	t_obj, e3 := lexer_next_token_stack(&l, scratch[:])
	is_obj_kw := e3 == .None && t_obj.kind == .Keyword && t_obj.text == "obj"
	if !is_obj_kw {
		return {}, 0, false, .Invalid_XRef
	}

	obj, obj_err := parse_object(&l, doc.opts.max_container_depth, true, dict_alloc)
	if obj_err != .None {
		return {}, 0, false, obj_err
	}
	stm, is_stm := obj.(Stream_Ref)
	if !is_stm {
		tmp := obj
		free_object(&tmp, dict_alloc)
		return {}, 0, false, .Invalid_XRef
	}
	cleanup_on_err := true
	defer if cleanup_on_err && !keep_dict_in_arena {
		tmp := Object(stm)
		free_object(&tmp, dict_alloc)
	}

	tp, ok_tp := dict_get_name(stm.dict, "Type")
	if !ok_tp || tp != "XRef" {
		return {}, 0, false, .Invalid_XRef
	}

	// Reject indirect/circular /Length on XRef stream (ISO 32000-1 §7.5.8.2 requires direct /Length).
	if !stm.has_length {
		return {}, 0, false, .Invalid_XRef
	}
	if stm.length_is_ref {
		if stm.length_ref.num == u32(t_num.int_val) && stm.length_ref.gen == u16(t_gen.int_val) {
			return {}, 0, false, .Circular_Reference
		}
		return {}, 0, false, .Invalid_XRef
	}
	if stm.length_val < 0 || stm.length_val > doc.opts.max_stream_unpack {
		return {}, 0, false, .Budget_Exceeded if stm.length_val > doc.opts.max_stream_unpack else .Invalid_XRef
	}
	stm_end, ok_send := checked_add_i64(stm.data_offset, stm.length_val)
	if !ok_send || stm_end > doc.src.size {
		return {}, 0, false, .Stream_Out_Of_Bounds
	}

	size_val, ok_size := dict_get_int(stm.dict, "Size")
	if !ok_size || size_val < 0 || size_val > i64(max(u32)) + 1 {
		return {}, 0, false, .Invalid_XRef
	}

	w_arr, ok_w := dict_get_array(stm.dict, "W")
	if !ok_w || len(w_arr.items) != 3 {
		return {}, 0, false, .Invalid_XRef
	}
	w: [3]u8
	stride := 0
	for i := 0; i < 3; i += 1 {
		wi, ok_wi := obj_as_int(w_arr.items[i])
		if !ok_wi || wi < 0 || wi > 8 {
			return {}, 0, false, .Invalid_XRef
		}
		w[i] = u8(wi)
		stride += int(wi)
	}
	if stride <= 0 {
		return {}, 0, false, .Invalid_XRef
	}

	// Build and validate /Index ranges.
	ranges := make([dynamic]XRef_Stream_Range, 0, 8, context.temp_allocator)
	defer delete(ranges)

	total_entries: i64 = 0
	if idx_obj, has_idx := dict_get(stm.dict, "Index"); has_idx {
		idx_arr, is_arr := idx_obj.(Array)
		if !is_arr || len(idx_arr.items) == 0 || len(idx_arr.items) % 2 != 0 {
			return {}, 0, false, .Invalid_Index
		}
		for i := 0; i < len(idx_arr.items); i += 2 {
			f_i, ok_f := obj_as_int(idx_arr.items[i])
			c_i, ok_c := obj_as_int(idx_arr.items[i+1])
			if !ok_f || !ok_c || f_i < 0 || c_i < 0 || f_i > i64(max(u32)) || c_i > i64(max(u32)) {
				return {}, 0, false, .Invalid_Index
			}
			end_obj, ok_eo := checked_add_u64(u64(f_i), u64(c_i))
			if !ok_eo || end_obj > u64(max(u32)) + 1 {
				return {}, 0, false, .Integer_Overflow
			}
			next_total, ok_tot := checked_add_i64(total_entries, c_i)
			if !ok_tot || next_total > i64(max(int)) {
				return {}, 0, false, .Integer_Overflow
			}
			append(&ranges, XRef_Stream_Range{
				first_obj       = u32(f_i),
				count           = u32(c_i),
				entry_start_idx = int(total_entries),
			})
			total_entries = next_total
		}
	} else {
		if size_val > i64(max(u32)) {
			return {}, 0, false, .Integer_Overflow
		}
		total_entries = size_val
		append(&ranges, XRef_Stream_Range{
			first_obj       = 0,
			count           = u32(size_val),
			entry_start_idx = 0,
		})
	}

	// Check overlapping /Index ranges via sorted copy in temp allocator.
	if len(ranges) > 1 {
		sorted := make([]XRef_Stream_Range, len(ranges), context.temp_allocator)
		defer delete(sorted, context.temp_allocator)
		copy(sorted, ranges[:])
		slice.sort_by(sorted, proc(a, b: XRef_Stream_Range) -> bool {
			if a.first_obj != b.first_obj {
				return a.first_obj < b.first_obj
			}
			return a.count < b.count
		})
		for i := 0; i + 1 < len(sorted); i += 1 {
			a := sorted[i]
			b := sorted[i+1]
			a_end := u64(a.first_obj) + u64(a.count)
			if a.count > 0 && b.count > 0 && a_end > u64(b.first_obj) {
				return {}, 0, false, .Overlapping_Index
			}
		}
	}

	expected_bytes, ok_exp := checked_mul_i64(total_entries, i64(stride))
	if !ok_exp {
		return {}, 0, false, .Integer_Overflow
	}
	if expected_bytes > doc.opts.max_stream_unpack {
		return {}, 0, false, .Budget_Exceeded
	}

	// Read and decode XRef stream payload (XRef streams are never encrypted per ISO 32000-1 §7.6.1).
	// Use context.allocator (not temp_allocator) for Reader_At temporary buffers so large
	// compressed XRef streams (e.g. 17 MiB in infinito) are freed immediately instead of pinned in temp_allocator.
	raw_slice, raw_alloc, raw_err := source_slice_or_alloc(&doc.src, stm.data_offset, int(stm.length_val), context.allocator)
	if raw_err != .None {
		return {}, 0, false, raw_err
	}
	defer if raw_alloc && len(raw_slice) > 0 {
		delete(raw_slice, context.allocator)
	}

	// Single-pass decompression directly into doc.index_arena when single FlateDecode without DecodeParms (no redundant copy).
	direct_to_arena := false
	flate_hint := expected_bytes
	if f_obj, has_f := dict_get(stm.dict, "Filter"); has_f {
		if fnm, is_nm := f_obj.(Name); is_nm && (string(fnm) == "FlateDecode" || string(fnm) == "Fl") {
			if dp_obj, has_dp := dict_get(stm.dict, "DecodeParms"); !has_dp {
				direct_to_arena = true
			} else if dp, is_dp := dp_obj.(Dict); is_dp {
				pred := i64(1)
				if p, ok_p := dict_get_int(dp, "Predictor"); ok_p {
					pred = p
				}
				if pred >= 10 && pred <= 15 {
					if hint_png, ok_h := checked_add_i64(expected_bytes, total_entries); ok_h {
						flate_hint = hint_png
					} else {
						flate_hint = -1
					}
				} else if pred == 1 || pred == 2 {
					flate_hint = expected_bytes
				} else {
					flate_hint = -1
				}
			} else {
				flate_hint = -1
			}
		} else {
			flate_hint = -1
		}
	}

	persisted_data: []u8
	if direct_to_arena {
		decoded, dec_err := decode_stream_filters_hint(raw_slice, stm.dict, doc.opts.max_stream_unpack, flate_hint, true, arena_alloc)
		if dec_err != .None {
			return {}, 0, false, dec_err
		}
		if i64(len(decoded)) != expected_bytes {
			return {}, 0, false, .Invalid_XRef
		}
		persisted_data = decoded
	} else {
		decoded, dec_err := decode_stream_filters_hint(raw_slice, stm.dict, doc.opts.max_stream_unpack, flate_hint, false, context.allocator)
		if dec_err != .None {
			return {}, 0, false, dec_err
		}
		defer if len(decoded) > 0 {
			delete(decoded, context.allocator)
		}
		if i64(len(decoded)) != expected_bytes {
			return {}, 0, false, .Invalid_XRef
		}
		if len(decoded) > 0 {
			pbuf, aerr := make([]u8, len(decoded), arena_alloc)
			if aerr != nil {
				return {}, 0, false, .Out_Of_Memory
			}
			mem.copy(raw_data(pbuf), raw_data(decoded), len(decoded))
			persisted_data = pbuf
		}
	}
	persisted_ranges: []XRef_Stream_Range
	if len(ranges) > 0 {
		rbuf, aerr := make([]XRef_Stream_Range, len(ranges), arena_alloc)
		if aerr != nil {
			return {}, 0, false, .Out_Of_Memory
		}
		copy(rbuf, ranges[:])
		persisted_ranges = rbuf
	}

	sec := XRef_Section{
		kind         = .Stream,
		offset       = offset,
		stm_ranges   = persisted_ranges,
		stm_data     = persisted_data,
		w            = w,
		stride       = stride,
		xref_stm_idx = -1,
	}

	// Validate small XRef stream entries eagerly (<= 8192 entries).
	if total_entries <= 8192 {
		for idx := 0; idx < int(total_entries); idx += 1 {
			if _, v_err := decode_xref_stream_entry(&sec, idx, doc.src.size); v_err != .None {
				return {}, 0, false, v_err
			}
		}
	}

	if prev_val, ok_prev := dict_get(stm.dict, "Prev"); ok_prev {
		p_int, p_ok := prev_val.(i64)
		if !p_ok || p_int < 0 || p_int >= doc.src.size {
			return {}, 0, false, .Invalid_XRef
		}
		prev_off = p_int
		has_prev = true
	}

	_ = is_companion
	append(&doc.xref_sections, sec)
	cleanup_on_err = false
	return stm.dict, prev_off, has_prev, .None
}

@(private)
read_be_u64 :: #force_inline proc "contextless" (b: []u8) -> u64 {
	val: u64 = 0
	for byte_v in b {
		val = (val << 8) | u64(byte_v)
	}
	return val
}

@(private)
decode_xref_stream_entry :: #force_inline proc(sec: ^XRef_Section, entry_idx: int, file_size: i64) -> (XRef_Entry, Error) {
	off := entry_idx * sec.stride
	if off < 0 || off + sec.stride > len(sec.stm_data) {
		return {}, .Invalid_XRef
	}
	rec := sec.stm_data[off : off + sec.stride]
	w0 := int(sec.w[0])
	w1 := int(sec.w[1])
	w2 := int(sec.w[2])

	entry_type: u64 = 1
	f1: u64 = 0
	f2: u64 = 0
	if w0 == 1 && w2 == 2 && w1 == 4 {
		entry_type = u64(rec[0])
		f1 = (u64(rec[1]) << 24) | (u64(rec[2]) << 16) | (u64(rec[3]) << 8) | u64(rec[4])
		f2 = (u64(rec[5]) << 8) | u64(rec[6])
	} else if w0 == 1 && w2 == 2 && w1 == 6 {
		entry_type = u64(rec[0])
		f1 = (u64(rec[1]) << 40) | (u64(rec[2]) << 32) | (u64(rec[3]) << 24) | (u64(rec[4]) << 16) | (u64(rec[5]) << 8) | u64(rec[6])
		f2 = (u64(rec[7]) << 8) | u64(rec[8])
	} else {
		if w0 > 0 {
			entry_type = read_be_u64(rec[0:w0])
		}
		if w1 > 0 {
			f1 = read_be_u64(rec[w0 : w0+w1])
		}
		if w2 > 0 {
			f2 = read_be_u64(rec[w0+w1 : w0+w1+w2])
		}
	}

	switch entry_type {
	case 0:
		if f2 > 65535 {
			return {}, .Invalid_XRef
		}
		return XRef_Entry{
			kind   = .Free,
			offset = i64(f1),
			gen    = u16(f2),
		}, .None
	case 1:
		if f1 > u64(max(i64)) || i64(f1) >= file_size || f2 > 65535 {
			return {}, .Invalid_XRef
		}
		return XRef_Entry{
			kind   = .In_Use,
			offset = i64(f1),
			gen    = u16(f2),
		}, .None
	case 2:
		if f1 > u64(max(u32)) || f2 > u64(max(u32)) {
			return {}, .Invalid_XRef
		}
		return XRef_Entry{
			kind      = .Compressed,
			offset    = i64(f1),
			gen       = 0,
			stm_index = u32(f2),
		}, .None
	case:
		// ISO 32000-1 §7.5.8.3: unknown types treated as null/free? Wait: reject hostile invalid type > 2?
		// Actually §7.5.8.3 says any other type shall be treated as reference to null object.
		return XRef_Entry{kind = .Free}, .None
	}
}

@(private)
lookup_in_section :: proc(src: ^Source, sec: ^XRef_Section, obj_num: u32) -> (XRef_Entry, bool, Error) {
	if sec.kind == .Recovered {
		lo := 0
		hi := len(sec.recovered)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			k := sec.recovered[mid].obj_num
			if k == obj_num {
				return sec.recovered[mid].entry, true, .None
			} else if k < obj_num {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		return {}, false, .None
	}
	if sec.kind == .Classic {
		for sub in sec.subsections {
			end := u64(sub.first_obj) + u64(sub.count)
			if u64(obj_num) >= u64(sub.first_obj) && u64(obj_num) < end {
				idx := i64(obj_num - sub.first_obj)
				entry, err := parse_classic_xref_entry(src, sub.data_offset + idx * 20)
				if err != .None {
					return {}, false, err
				}
				return entry, true, .None
			}
		}
		return {}, false, .None
	}

	// Stream section
	if len(sec.stm_ranges) == 1 {
		r := sec.stm_ranges[0]
		if obj_num >= r.first_obj && u64(obj_num) < u64(r.first_obj) + u64(r.count) {
			idx := r.entry_start_idx + int(obj_num - r.first_obj)
			entry, err := decode_xref_stream_entry(sec, idx, src.size)
			if err != .None {
				return {}, false, err
			}
			return entry, true, .None
		}
		return {}, false, .None
	}
	for r in sec.stm_ranges {
		end := u64(r.first_obj) + u64(r.count)
		if u64(obj_num) >= u64(r.first_obj) && u64(obj_num) < end {
			idx := r.entry_start_idx + int(obj_num - r.first_obj)
			entry, err := decode_xref_stream_entry(sec, idx, src.size)
			if err != .None {
				return {}, false, err
			}
			return entry, true, .None
		}
	}
	return {}, false, .None
}

// xref_lookup resolves obj_num across the XRef section chain (newest to oldest).
xref_lookup :: proc(doc: ^Document, obj_num: u32) -> (entry: XRef_Entry, found: bool, err: Error) {
	// Track companion XRefStm indices so we don't scan them twice out of order.
	i := 0
	for i < len(doc.xref_sections) {
		sec := &doc.xref_sections[i]
		e, ok, lerr := lookup_in_section(&doc.src, sec, obj_num)
		if lerr != .None {
			return {}, false, lerr
		}
		if sec.kind == .Classic && sec.xref_stm_idx >= 0 {
			if ok && e.kind == .In_Use {
				return e, true, .None
			}
			// Check companion XRefStm if absent or Free in classic table (hybrid-reference).
			stm_sec := &doc.xref_sections[sec.xref_stm_idx]
			se, sok, serr := lookup_in_section(&doc.src, stm_sec, obj_num)
			if serr != .None {
				return {}, false, serr
			}
			if sok && se.kind != .Free {
				return se, true, .None
			}
			if ok && e.kind == .Free {
				return e, true, .None
			}
			// Skip companion section in outer loop since it immediately follows Classic section.
			if sec.xref_stm_idx == i + 1 {
				i += 2
				continue
			}
		} else if ok {
			return e, true, .None
		}
		i += 1
	}
	return {}, false, .None
}

// recover_xref_from_scan performs a fallback full-file scan for indirect objects (`N G obj`),
// compressed objects inside `/Type /ObjStm`, and `trailer` / `/Type /Catalog` dictionaries
// when the normal XRef table/stream or `startxref` is corrupt or missing.
recover_xref_from_scan :: proc(doc: ^Document) -> bool {
	MAX_RECOVERY_FILE_BYTES :: i64(64 * 1024 * 1024)
	if doc == nil || doc.src.size <= 0 || doc.src.size > MAX_RECOVERY_FILE_BYTES {
		return false
	}

	file_bytes: []u8
	owns_bytes := false
	if doc.src.kind == .Slice && len(doc.src.data) == int(doc.src.size) {
		file_bytes = doc.src.data
	} else {
		buf, aerr := make([]u8, int(doc.src.size), context.temp_allocator)
		if aerr != nil {
			return false
		}
		if rerr := source_read_exact(&doc.src, 0, buf); rerr != .None {
			delete(buf, context.temp_allocator)
			return false
		}
		file_bytes = buf
		owns_bytes = true
	}
	defer if owns_bytes {
		delete(file_bytes, context.temp_allocator)
	}

	n := len(file_bytes)
	entries_map := make(map[u32]XRef_Entry, 256, context.temp_allocator)
	defer delete(entries_map)

	objstm_refs := make([dynamic]Obj_Ref, 0, 16, context.temp_allocator)
	defer delete(objstm_refs)

	best_trailer: Dict
	has_best_trailer := false
	catalog_ref: Obj_Ref
	has_catalog := false

	is_digit :: #force_inline proc "contextless" (b: u8) -> bool {
		return b >= '0' && b <= '9'
	}

	i := 0
	for i < n {
		b := file_bytes[i]

		// Check for `trailer` keyword at boundary
		if b == 't' && i + 7 <= n &&
		   file_bytes[i+1] == 'r' && file_bytes[i+2] == 'a' && file_bytes[i+3] == 'i' &&
		   file_bytes[i+4] == 'l' && file_bytes[i+5] == 'e' && file_bytes[i+6] == 'r' &&
		   (i == 0 || is_pdf_whitespace(file_bytes[i-1]) || is_pdf_delimiter(file_bytes[i-1])) &&
		   (i + 7 == n || is_pdf_whitespace(file_bytes[i+7]) || file_bytes[i+7] == '<') {
			l := lexer_init(&doc.src, i64(i + 7), doc.src.size, 4096)
			if obj, perr := parse_object(&l, doc.opts.max_container_depth, false, context.temp_allocator); perr == .None {
				if td, is_td := obj.(Dict); is_td {
					if _, has_r := dict_get_ref(td, "Root"); has_r {
						if has_best_trailer {
							tmp := Object(best_trailer)
							free_object(&tmp, context.temp_allocator)
						}
						best_trailer = td
						has_best_trailer = true
					} else {
						free_object(&obj, context.temp_allocator)
					}
				} else {
					free_object(&obj, context.temp_allocator)
				}
			}
			i += 7
			continue
		}

		// Check for `<num> <gen> obj` at line/whitespace boundary
		if is_digit(b) && (i == 0 || file_bytes[i-1] == '\n' || file_bytes[i-1] == '\r' || file_bytes[i-1] == ' ' || file_bytes[i-1] == '\t') {
			obj_start := i
			p := i
			num_val: u64 = 0
			num_digits := 0
			for p < n && is_digit(file_bytes[p]) && num_digits < 10 {
				num_val = num_val * 10 + u64(file_bytes[p] - '0')
				p += 1
				num_digits += 1
			}
			if num_digits > 0 && num_val > 0 && num_val <= u64(max(u32)) && p < n && is_pdf_whitespace(file_bytes[p]) {
				for p < n && (file_bytes[p] == ' ' || file_bytes[p] == '\t') {
					p += 1
				}
				gen_val: u64 = 0
				gen_digits := 0
				for p < n && is_digit(file_bytes[p]) && gen_digits < 6 {
					gen_val = gen_val * 10 + u64(file_bytes[p] - '0')
					p += 1
					gen_digits += 1
				}
				if gen_digits > 0 && gen_val <= 65535 && p < n && is_pdf_whitespace(file_bytes[p]) {
					for p < n && (file_bytes[p] == ' ' || file_bytes[p] == '\t') {
						p += 1
					}
					if p + 3 <= n && file_bytes[p] == 'o' && file_bytes[p+1] == 'b' && file_bytes[p+2] == 'j' &&
					   (p + 3 == n || is_pdf_whitespace(file_bytes[p+3]) || is_pdf_delimiter(file_bytes[p+3])) {
						// Valid indirect object header!
						obj_num := u32(num_val)
						obj_gen := u16(gen_val)
						entries_map[obj_num] = XRef_Entry{
							kind   = .In_Use,
							offset = i64(obj_start),
							gen    = obj_gen,
						}
						// Peek next non-whitespace byte: if `<<`, check for /Type /Catalog or /Type /ObjStm
						q := p + 3
						for q < n && is_pdf_whitespace(file_bytes[q]) {
							q += 1
						}
						if q + 1 < n && file_bytes[q] == '<' && file_bytes[q+1] == '<' {
							l := lexer_init(&doc.src, i64(q), doc.src.size, 4096)
							if hdr_obj, herr := parse_object(&l, 16, false, context.temp_allocator); herr == .None {
								if hd, is_hd := hdr_obj.(Dict); is_hd {
									if tname, has_t := dict_get_name(hd, "Type"); has_t {
										if tname == "Catalog" {
											if _, has_pg := dict_get_ref(hd, "Pages"); has_pg {
												catalog_ref = Obj_Ref{num = obj_num, gen = obj_gen}
												has_catalog = true
											}
										} else if tname == "ObjStm" {
											append(&objstm_refs, Obj_Ref{num = obj_num, gen = obj_gen})
										} else if tname == "XRef" {
											// XRef stream dict also acts as a trailer dictionary!
											if !has_best_trailer {
												if _, has_r := dict_get_ref(hd, "Root"); has_r {
													best_trailer = hd
													has_best_trailer = true
													hdr_obj = nil // ownership transferred to best_trailer
												}
											}
										}
									}
								}
								if hdr_obj != nil {
									free_object(&hdr_obj, context.temp_allocator)
								}
							}
						}
						i = p + 3
						continue
					}
				}
			}
		}

		i += 1
	}

	defer if has_best_trailer {
		tmp := Object(best_trailer)
		free_object(&tmp, context.temp_allocator)
	}

	if len(entries_map) == 0 {
		return false
	}

	// Build initial recovered section so we can inspect any /ObjStm streams if needed.
	build_recovered_section :: proc(doc: ^Document, m: ^map[u32]XRef_Entry) -> bool {
		arena_alloc := doc_arena_allocator(doc)
		arr, aerr := make([]Recovered_XRef_Entry, len(m), arena_alloc)
		if aerr != nil {
			return false
		}
		idx := 0
		for k, v in m {
			arr[idx] = Recovered_XRef_Entry{obj_num = k, entry = v}
			idx += 1
		}
		slice.sort_by(arr, proc(a, b: Recovered_XRef_Entry) -> bool {
			return a.obj_num < b.obj_num
		})
		clear(&doc.xref_sections)
		append(&doc.xref_sections, XRef_Section{
			kind         = .Recovered,
			recovered    = arr,
			xref_stm_idx = -1,
		})
		return true
	}

	if !build_recovered_section(doc, &entries_map) {
		return false
	}

	// Index compressed objects inside any recovered /Type /ObjStm streams.
	if len(objstm_refs) > 0 {
		added_any := false
		for os_ref in objstm_refs {
			entry, found, _ := xref_lookup(doc, os_ref.num)
			if !found || entry.kind != .In_Use {
				continue
			}
			raw_obj, perr := parse_indirect_object_at(&doc.src, entry.offset, os_ref.num, os_ref.gen, doc.opts.max_container_depth, doc.opts.max_tokens_per_obj, context.temp_allocator)
			if perr != .None {
				continue
			}
			if stm, is_stm := raw_obj.(Stream_Ref); is_stm {
				n_cnt, ok_n := dict_get_int(stm.dict, "N")
				first_off, ok_f := dict_get_int(stm.dict, "First")
				if ok_n && ok_f && n_cnt > 0 && n_cnt <= 100_000 && first_off >= 0 {
					dec, derr := read_stream_decoded(doc, stm, os_ref, doc.opts.max_stream_unpack, context.temp_allocator)
					if derr == .None && i64(len(dec)) >= first_off {
						os_src := source_from_bytes(dec)
						l := lexer_init(&os_src, 0, first_off, int(n_cnt) * 4 + 16)
						scratch: [128]u8 = ---
						for sidx := 0; sidx < int(n_cnt); sidx += 1 {
							t_num, e1 := lexer_next_token_stack(&l, scratch[:])
							t_off, e2 := lexer_next_token_stack(&l, scratch[:])
							if e1 != .None || e2 != .None || t_num.kind != .Int || t_off.kind != .Int {
								break
							}
							if t_num.int_val > 0 && t_num.int_val <= i64(max(u32)) {
								cnum := u32(t_num.int_val)
								if _, exists := entries_map[cnum]; !exists {
									entries_map[cnum] = XRef_Entry{
										kind      = .Compressed,
										offset    = i64(os_ref.num),
										gen       = 0,
										stm_index = u32(sidx),
									}
									added_any = true
								}
								// Check if this compressed object is /Type /Catalog
								if !has_catalog && first_off + t_off.int_val < i64(len(dec)) {
									cl := lexer_init(&os_src, first_off + t_off.int_val, i64(len(dec)), 512)
									if co, cerr := parse_object(&cl, 16, false, context.temp_allocator); cerr == .None {
										if cd, is_cd := co.(Dict); is_cd {
											if tn, ht := dict_get_name(cd, "Type"); ht && tn == "Catalog" {
												if _, hp := dict_get_ref(cd, "Pages"); hp {
													catalog_ref = Obj_Ref{num = cnum, gen = 0}
													has_catalog = true
												}
											}
										}
										free_object(&co, context.temp_allocator)
									}
								}
							}
						}
					}
					if len(dec) > 0 {
						delete(dec, context.temp_allocator)
					}
				}
			}
			free_object(&raw_obj, context.temp_allocator)
		}
		if added_any {
			if !build_recovered_section(doc, &entries_map) {
				return false
			}
		}
	}

	// Install recovered trailer dictionary in doc's arena.
	arena_alloc := doc_arena_allocator(doc)
	if has_best_trailer {
		cloned := clone_object(Object(best_trailer), arena_alloc)
		if cd, is_cd := cloned.(Dict); is_cd {
			doc.trailer = cd
			return true
		}
	}
	if has_catalog {
		entries, aerr := make([]Dict_Entry, 1, arena_alloc)
		if aerr != nil {
			return false
		}
		entries[0] = Dict_Entry{
			key   = "Root",
			value = Object(catalog_ref),
		}
		doc.trailer = Dict{entries = entries}
		return true
	}

	return false
}
