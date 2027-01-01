package haydee_pdf

import "core:mem"
import "core:mem/virtual"

@(private)
doc_arena_allocator :: #force_inline proc(doc: ^Document) -> mem.Allocator {
	return virtual.arena_allocator(&doc.index_arena)
}

open_bytes :: proc(data: []u8, opts := DEFAULT_OPEN_OPTIONS) -> (doc: Document, err: Error) {
	doc.opts = normalize_options(opts)
	doc.cache_allocator = context.allocator
	if verr := virtual.arena_init_growing(&doc.index_arena, 64 * mem.Kilobyte); verr != nil {
		return {}, .Out_Of_Memory
	}
	doc.src = source_from_bytes(data)
	return open_internal(&doc)
}

open_reader_at :: proc(size: i64, proc_fn: Reader_At_Proc, ctx: rawptr, opts := DEFAULT_OPEN_OPTIONS) -> (doc: Document, err: Error) {
	doc.opts = normalize_options(opts)
	doc.cache_allocator = context.allocator
	if verr := virtual.arena_init_growing(&doc.index_arena, 64 * mem.Kilobyte); verr != nil {
		return {}, .Out_Of_Memory
	}
	src, src_err := source_from_reader_at(size, proc_fn, ctx, doc_arena_allocator(&doc))
	if src_err != .None {
		virtual.arena_destroy(&doc.index_arena)
		return {}, src_err
	}
	doc.src = src
	return open_internal(&doc)
}

open_file :: proc(path: string, opts := DEFAULT_OPEN_OPTIONS) -> (doc: Document, err: Error) {
	doc.opts = normalize_options(opts)
	doc.cache_allocator = context.allocator
	if verr := virtual.arena_init_growing(&doc.index_arena, 64 * mem.Kilobyte); verr != nil {
		return {}, .Out_Of_Memory
	}
	src, src_err := source_from_file(path, doc.opts.use_mmap, doc_arena_allocator(&doc))
	if src_err != .None {
		virtual.arena_destroy(&doc.index_arena)
		return {}, src_err
	}
	doc.src = src
	return open_internal(&doc)
}

@(private)
normalize_options :: proc(opts: Open_Options) -> Open_Options {
	res := opts
	if res.max_xref_sections <= 0 { res.max_xref_sections = MAX_XREF_SECTIONS }
	if res.max_stream_unpack <= 0 { res.max_stream_unpack = MAX_STREAM_UNPACK }
	if res.max_container_depth <= 0 { res.max_container_depth = MAX_CONTAINER_DEPTH }
	if res.max_tokens_per_obj <= 0 { res.max_tokens_per_obj = 1_000_000 }
	if res.objstm_cache_bytes <= 0 { res.objstm_cache_bytes = 32 * 1024 * 1024 }
	if res.page_cache_nodes <= 0 { res.page_cache_nodes = 256 }
	return res
}

close :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	delete(doc.page_index, doc.cache_allocator)
	delete(doc.page_ancestors)
	for entry in doc.objstm_cache {
		if len(entry.data) > 0 {
			delete(entry.data, doc.cache_allocator)
		}
		if len(entry.slots) > 0 {
			delete(entry.slots, doc.cache_allocator)
		}
	}
	if doc.objstm_cache != nil {
		delete(doc.objstm_cache)
	}
	source_destroy(&doc.src)
	virtual.arena_destroy(&doc.index_arena)
	doc^ = {}
}

@(private)
open_internal :: proc(doc: ^Document) -> (Document, Error) {
	ok := false
	defer if !ok {
		close(doc)
	}

	arena_alloc := doc_arena_allocator(doc)
	doc.xref_sections = make([dynamic]XRef_Section, 0, 2, arena_alloc)
	doc.objstm_cache.allocator = doc.cache_allocator

	major, minor, hdr_err := parse_pdf_header(&doc.src)
	if hdr_err != .None {
		return {}, hdr_err
	}
	doc.pdf_major = major
	doc.pdf_minor = minor

	startxref_off, sx_err := find_startxref(&doc.src)
	xref_failed_err: Error = .None
	if sx_err != .None {
		xref_failed_err = sx_err
	} else if xref_err := load_xref_chain(doc, startxref_off); xref_err != .None {
		xref_failed_err = xref_err
	}

	used_recovery := false
	if xref_failed_err != .None {
		// Only attempt full-file scan recovery for structural/corrupt XRef errors
		// (not intentional loop/depth/overlap/budget limits).
		can_recover := xref_failed_err == .Invalid_StartXRef ||
		               xref_failed_err == .Invalid_XRef ||
		               xref_failed_err == .Decompress_Error ||
		               xref_failed_err == .Stream_Out_Of_Bounds ||
		               xref_failed_err == .Unexpected_EOF
		if !can_recover || !recover_xref_from_scan(doc) {
			return {}, xref_failed_err
		}
		used_recovery = true
	}

	if init_err := init_security_from_trailer(doc); init_err != .None {
		return {}, init_err
	}

	// Page cache is initialized lazily on first get_page() to keep open_file O(1) and low-RSS.
	// Resolve /Root catalog -> /Pages root ref and /Count in O(1) memory!
	root_ref, has_root := dict_get_ref(doc.trailer, "Root")
	if !has_root {
		return {}, xref_failed_err if used_recovery else .Invalid_Catalog
	}
	doc.root_ref = root_ref

	active: [MAX_INDIRECT_DEPTH]Obj_Ref
	cat_obj, cat_err := resolve_object_internal(doc, root_ref, active[:0], context.temp_allocator)
	if cat_err != .None {
		if !used_recovery && recover_xref_from_scan(doc) {
			used_recovery = true
			if rr, hr := dict_get_ref(doc.trailer, "Root"); hr {
				doc.root_ref = rr
				cat_obj, cat_err = resolve_object_internal(doc, rr, active[:0], context.temp_allocator)
			}
		}
		if cat_err != .None {
			return {}, xref_failed_err if (used_recovery && xref_failed_err != .None) else cat_err
		}
	}
	defer free_object(&cat_obj, context.temp_allocator)

	cat_dict, cat_is_dict := cat_obj.(Dict)
	if !cat_is_dict {
		return {}, xref_failed_err if (used_recovery && xref_failed_err != .None) else .Invalid_Catalog
	}
	pages_ref, has_pages := dict_get_ref(cat_dict, "Pages")
	if !has_pages {
		return {}, xref_failed_err if (used_recovery && xref_failed_err != .None) else .Invalid_Catalog
	}
	doc.pages_root = pages_ref

	// Read only root /Pages /Type and /Count lazily (O(1) memory even for 1M wide or deep trees!).
	is_page, cnt, pc_err2 := peek_pages_node_header(doc, pages_ref, active[:0])
	if pc_err2 != .None {
		return {}, pc_err2
	}
	if is_page {
		doc.page_count = 1
	} else {
		doc.page_count = cnt
	}

	// Initialize bounded page cache in index_arena sized proportionally to page_count (O(1)).
	want_nodes := doc.opts.page_cache_nodes
	if doc.page_count > 0 && doc.page_count * 2 < i64(want_nodes) {
		want_nodes = int(max(i64(16), doc.page_count * 2))
	}
	if pc_err := page_cache_init(&doc.page_cache, want_nodes, doc.page_count > PAGE_SMALL_KIDS_CAP, arena_alloc); pc_err != .None {
		return {}, pc_err
	}

	ok = true
	return doc^, .None
}

@(private)
init_security_from_trailer :: proc(doc: ^Document) -> Error {
	enc_val, has_enc := dict_get(doc.trailer, "Encrypt")
	if !has_enc {
		return .None
	}

	enc_dict: Dict
	enc_ref: Obj_Ref
	has_enc_ref := false
	switch ev in enc_val {
	case Obj_Ref:
		has_enc_ref = true
		enc_ref = ev
		// Resolve raw without decryption!
		entry, found, lerr := xref_lookup(doc, ev.num)
		if lerr != .None {
			return lerr
		}
		if !found || entry.kind != .In_Use || entry.gen != ev.gen {
			return .Invalid_Encryption_Dict
		}
		raw_obj, perr := parse_indirect_object_at(&doc.src, entry.offset, ev.num, ev.gen, doc.opts.max_container_depth, doc.opts.max_tokens_per_obj, context.temp_allocator)
		if perr != .None {
			// Tolerate damaged /Encrypt dict opener (e.g. `E< /CF ... >>` in PDFBOX-4352-0).
			recovered := false
			if perr == .Malformed_Object {
				win_len := int(min(doc.src.size - entry.offset, i64(4096)))
				if win_len > 16 {
					win, werr := make([]u8, win_len, context.temp_allocator)
					if werr == .None {
						defer delete(win, context.temp_allocator)
						if source_read_exact(&doc.src, entry.offset, win) == .None {
							for k := 1; k + 2 < win_len; k += 1 {
								if win[k] == '<' && (win[k + 1] == ' ' || win[k + 1] == '/') && win[k - 1] != '<' {
									win[k - 1] = '<'
									tmp_src := source_from_bytes(win[k - 1:])
									tl := lexer_init(&tmp_src, 0, tmp_src.size, doc.opts.max_tokens_per_obj)
									if ro, ro_err := parse_object(&tl, doc.opts.max_container_depth, false, context.temp_allocator); ro_err == .None {
										if _, is_rd := ro.(Dict); is_rd {
											raw_obj = ro
											recovered = true
											break
										}
										free_object(&ro, context.temp_allocator)
									}
								}
							}
						}
					}
				}
			}
			if !recovered {
				return perr
			}
		}
		d, is_d := raw_obj.(Dict)
		if !is_d {
			free_object(&raw_obj, context.temp_allocator)
			return .Invalid_Encryption_Dict
		}
		enc_dict = d
	case Dict:
		enc_dict = ev
	case bool, i64, f64, Name, Pdf_String, Array, Stream_Ref:
		return .Invalid_Encryption_Dict
	}
	defer if has_enc_ref {
		tmp := Object(enc_dict)
		free_object(&tmp, context.temp_allocator)
	}

	var_id0: []u8
	if id_arr, has_id := dict_get_array(doc.trailer, "ID"); has_id && len(id_arr.items) > 0 {
		if id_str, is_s := id_arr.items[0].(Pdf_String); is_s {
			var_id0 = id_str.bytes
		}
	}

	sh, sh_err := crypt_init_from_dict(enc_dict, var_id0, has_enc_ref, enc_ref, doc_arena_allocator(doc), doc)
	if sh_err != .None {
		return sh_err
	}
	doc.security = sh

	if sh.stm_method == .None && sh.str_method == .None {
		// Document content/strings are unencrypted (e.g. /StmF /Identity, /StrF /Identity, /AuthEvent /EFOpen):
		// ISO 32000-1 §7.6.1 permits opening without authentication.
		doc.security.enabled = false
		return .None
	}

	auth_ok, auth_err := crypt_authenticate(&doc.security, doc.opts.password)
	if auth_err != .None {
		return auth_err
	}
	if !auth_ok && doc.opts.password == "" {
		return .Auth_Failed
	}
	if !auth_ok {
		return .Auth_Failed
	}
	return .None
}

// resolve_object resolves an indirect reference (including ObjStm objects and indirect chains),
// detecting cycles and decrypting strings when applicable.
resolve_object :: proc(doc: ^Document, ref: Obj_Ref, allocator := context.allocator) -> (Object, Error) {
	active: [MAX_INDIRECT_DEPTH]Obj_Ref = ---
	return resolve_object_internal(doc, ref, active[:0], allocator)
}

@(private)
ref_in_active :: proc "contextless" (active: []Obj_Ref, ref: Obj_Ref) -> bool {
	for a in active {
		if a.num == ref.num && a.gen == ref.gen {
			return true
		}
	}
	return false
}

@(private)
resolve_object_internal :: proc(
	doc: ^Document,
	ref: Obj_Ref,
	active: []Obj_Ref,
	allocator := context.allocator,
) -> (Object, Error) {
	// Follow indirect chains iteratively while tracking active_refs for cycle detection.
	cur_ref := ref
	local_active: [MAX_INDIRECT_DEPTH]Obj_Ref = ---
	n_active := len(active)
	if n_active > 0 {
		mem.copy(&local_active[0], raw_data(active), n_active * size_of(Obj_Ref))
	}

	for {
		if ref_in_active(local_active[:n_active], cur_ref) {
			return nil, .Circular_Reference
		}
		if n_active >= MAX_INDIRECT_DEPTH {
			return nil, .Circular_Reference
		}
		local_active[n_active] = cur_ref
		n_active += 1

		entry, found, lerr := xref_lookup(doc, cur_ref.num)
		if lerr != .None {
			return nil, lerr
		}
		if !found || entry.kind == .Free || entry.gen != cur_ref.gen {
			// Per ISO 32000-1 §7.3.10: reference to undefined or free object is null.
			return nil, .None
		}

		obj: Object
		obj_err: Error
		from_objstm := false

		if entry.kind == .In_Use {
			obj, obj_err = parse_indirect_object_at(
				&doc.src,
				entry.offset,
				cur_ref.num,
				cur_ref.gen,
				doc.opts.max_container_depth,
				doc.opts.max_tokens_per_obj,
				allocator,
			)
			if obj_err != .None {
				return nil, obj_err
			}
		} else {
			// Compressed object inside ObjStm (gen must be 0).
			if cur_ref.gen != 0 {
				return nil, .None
			}
			from_objstm = true
			obj, obj_err = load_object_from_objstm(doc, u32(entry.offset), entry.stm_index, cur_ref.num, local_active[:n_active], allocator)
			if obj_err != .None {
				return nil, obj_err
			}
		}

		// If body itself is another indirect ref, follow iteratively!
		if next_ref, is_ref := obj.(Obj_Ref); is_ref {
			cur_ref = next_ref
			continue
		}

		// Decrypt strings if object is top-level (not inside ObjStm and not /Encrypt dict).
		if !from_objstm && doc.security.enabled && doc.security.str_method != .None {
			is_encrypt_obj := doc.security.has_encrypt_ref &&
				cur_ref.num == doc.security.encrypt_obj_ref.num &&
				cur_ref.gen == doc.security.encrypt_obj_ref.gen
			if !is_encrypt_obj {
				if derr := crypt_decrypt_object_strings(&doc.security, cur_ref.num, cur_ref.gen, &obj, allocator); derr != .None {
					free_object(&obj, allocator)
					return nil, derr
				}
			}
		}

		return obj, .None
	}
}

@(private)
load_object_from_objstm :: proc(
	doc: ^Document,
	stm_num: u32,
	index_in_stm: u32,
	expected_obj_num: u32,
	active: []Obj_Ref,
	allocator := context.allocator,
) -> (obj: Object, err: Error) {
	// Ensure ObjStm isn't referencing itself or nested inside another ObjStm.
	stm_ref := Obj_Ref{num = stm_num, gen = 0}
	if ref_in_active(active, stm_ref) {
		return nil, .Circular_Reference
	}

	entry := get_or_load_objstm(doc, stm_num, active) or_return
	if int(index_in_stm) >= len(entry.slots) {
		return nil, .Invalid_ObjStm
	}
	slot := entry.slots[index_in_stm]
	if slot.obj_num != expected_obj_num {
		return nil, .Invalid_ObjStm
	}
	if int(slot.offset) > len(entry.data) {
		return nil, .Invalid_ObjStm
	}

	sub_src := source_from_bytes(entry.data)
	l := lexer_init(&sub_src, i64(slot.offset), i64(len(entry.data)), doc.opts.max_tokens_per_obj)
	obj_out, p_err := parse_object(&l, doc.opts.max_container_depth, true, allocator)
	if p_err != .None {
		return nil, p_err
	}
	if _, is_stm := obj_out.(Stream_Ref); is_stm {
		free_object(&obj_out, allocator)
		return nil, .Stream_In_ObjStm
	}
	return obj_out, .None
}

@(private)
find_objstm_slot :: #force_inline proc "contextless" (cache: []ObjStm_Entry, obj_num: u32) -> (idx: int, found: bool) {
	lo := 0
	hi := len(cache)
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		v := cache[mid].obj_num
		if v == obj_num {
			return mid, true
		}
		if v < obj_num {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo, false
}

@(private)
fast_parse_objstm_header :: proc(hdr: []u8, body_len: int, slots: []ObjStm_Slot) -> Error {
	pos := 0
	n_hdr := len(hdr)

	next_u32_pair_int :: #force_inline proc(data: []u8, n: int, p: ^int) -> (u64, Error) {
		for p^ < n {
			b := data[p^]
			if is_pdf_whitespace(b) {
				p^ += 1
				continue
			}
			if b == '%' {
				p^ += 1
				for p^ < n && data[p^] != '\r' && data[p^] != '\n' {
					p^ += 1
				}
				continue
			}
			break
		}
		if p^ >= n {
			return 0, .Invalid_ObjStm
		}
		if data[p^] == '+' {
			p^ += 1
			if p^ >= n {
				return 0, .Invalid_ObjStm
			}
		}
		if data[p^] < '0' || data[p^] > '9' {
			return 0, .Invalid_ObjStm
		}
		val: u64 = 0
		for p^ < n {
			b := data[p^]
			if b >= '0' && b <= '9' {
				d := u64(b - '0')
				if val > (u64(max(u32)) - d) / 10 {
					return 0, .Invalid_ObjStm
				}
				val = val * 10 + d
				p^ += 1
				continue
			}
			if !is_pdf_regular(b) {
				break
			}
			return 0, .Invalid_ObjStm
		}
		return val, .None
	}

	for i := 0; i < len(slots); i += 1 {
		id_val, e_id := next_u32_pair_int(hdr, n_hdr, &pos)
		if e_id != .None {
			return e_id
		}
		off_val, e_off := next_u32_pair_int(hdr, n_hdr, &pos)
		if e_off != .None {
			return e_off
		}
		if off_val > u64(body_len) || off_val > u64(max(u32)) {
			return .Invalid_ObjStm
		}
		slots[i] = ObjStm_Slot{
			obj_num = u32(id_val),
			offset  = u32(off_val),
		}
	}
	return .None
}

@(private)
objstm_unpin :: proc(doc: ^Document, stm_num: u32) {
	if doc.objstm_last_idx >= 0 && doc.objstm_last_idx < len(doc.objstm_cache) &&
	   doc.objstm_cache[doc.objstm_last_idx].obj_num == stm_num {
		if doc.objstm_cache[doc.objstm_last_idx].pin_count > 0 {
			doc.objstm_cache[doc.objstm_last_idx].pin_count -= 1
		}
		return
	}
	if idx, found := find_objstm_slot(doc.objstm_cache[:], stm_num); found {
		doc.objstm_last_idx = idx
		if doc.objstm_cache[idx].pin_count > 0 {
			doc.objstm_cache[idx].pin_count -= 1
		}
	}
}

@(private)
get_or_load_objstm :: proc(doc: ^Document, stm_num: u32, active: []Obj_Ref) -> (^ObjStm_Entry, Error) {
	if doc.objstm_last_idx >= 0 && doc.objstm_last_idx < len(doc.objstm_cache) &&
	   doc.objstm_cache[doc.objstm_last_idx].obj_num == stm_num {
		doc.objstm_clock += 1
		doc.objstm_cache[doc.objstm_last_idx].last_used = doc.objstm_clock
		return &doc.objstm_cache[doc.objstm_last_idx], .None
	}
	if hit_idx, found_cached := find_objstm_slot(doc.objstm_cache[:], stm_num); found_cached {
		doc.objstm_last_idx = hit_idx
		doc.objstm_clock += 1
		doc.objstm_cache[hit_idx].last_used = doc.objstm_clock
		return &doc.objstm_cache[hit_idx], .None
	}

	// Lookup ObjStm in XRef; ISO 32000-1 §7.5.7 forbids nested ObjStm.
	xref_e, found, lerr := xref_lookup(doc, stm_num)
	if lerr != .None {
		return nil, lerr
	}
	if !found || xref_e.kind == .Free {
		return nil, .Invalid_ObjStm
	}
	if xref_e.kind == .Compressed {
		return nil, .Nested_ObjStm
	}

	if len(active) >= MAX_INDIRECT_DEPTH {
		return nil, .Circular_Reference
	}
	next_active: [MAX_INDIRECT_DEPTH]Obj_Ref = ---
	if len(active) > 0 {
		mem.copy(&next_active[0], raw_data(active), len(active) * size_of(Obj_Ref))
	}
	next_active[len(active)] = Obj_Ref{num = stm_num, gen = xref_e.gen}
	cur_active := next_active[:len(active)+1]

	stm_obj, perr := parse_indirect_object_at(
		&doc.src,
		xref_e.offset,
		stm_num,
		xref_e.gen,
		doc.opts.max_container_depth,
		doc.opts.max_tokens_per_obj,
		context.allocator,
	)
	if perr != .None {
		return nil, perr
	}
	defer free_object(&stm_obj, context.allocator)

	stm, is_stm := stm_obj.(Stream_Ref)
	if !is_stm {
		return nil, .Invalid_ObjStm
	}
	tp, ok_tp := dict_get_name(stm.dict, "Type")
	if !ok_tp || tp != "ObjStm" {
		return nil, .Invalid_ObjStm
	}
	n_val, ok_n := dict_get_int(stm.dict, "N")
	first_val, ok_first := dict_get_int(stm.dict, "First")
	if !ok_n || !ok_first || n_val < 0 || n_val > MAX_OBJSTM_OBJECTS || first_val < 0 {
		return nil, .Invalid_ObjStm
	}

	// Estimate ObjStm decoded buffer capacity safely to avoid dynamic growth reallocations.
	size_hint := i64(-1)
	if dl, ok_dl := dict_get_int(stm.dict, "DL"); ok_dl && dl > 0 {
		size_hint = min(dl, doc.opts.max_stream_unpack)
	} else {
		est := min(first_val + n_val * 96, i64(4 * 1024 * 1024))
		if est > 0 {
			size_hint = min(est, doc.opts.max_stream_unpack)
		}
	}

	// Read and decode ObjStm stream into a temporary buffer, then strip the ASCII header
	// and store an exact-sized body slice in doc.cache_allocator (eliminates dynamic cap slack
	// and ~15% dead header bytes per cached ObjStm).
	unpacked, uerr := read_stream_decoded_hint(doc, stm, Obj_Ref{num = stm_num, gen = xref_e.gen}, doc.opts.max_stream_unpack, size_hint, cur_active, context.allocator)
	if uerr != .None {
		return nil, uerr
	}
	defer if len(unpacked) > 0 {
		delete(unpacked, context.allocator)
	}

	if first_val > i64(len(unpacked)) {
		return nil, .Invalid_ObjStm
	}
	first_int := int(first_val)
	body_len := len(unpacked) - first_int
	n_int := int(n_val)

	ok := false
	slots, serr := make([]ObjStm_Slot, n_int, doc.cache_allocator)
	if serr != nil {
		return nil, .Out_Of_Memory
	}
	defer if !ok && len(slots) > 0 {
		delete(slots, doc.cache_allocator)
	}

	if herr := fast_parse_objstm_header(unpacked[:first_int], body_len, slots); herr != .None {
		return nil, herr
	}

	// Re-check if recursive /Length resolution already inserted this ObjStm.
	if dup_idx, already := find_objstm_slot(doc.objstm_cache[:], stm_num); already {
		doc.objstm_clock += 1
		doc.objstm_cache[dup_idx].last_used = doc.objstm_clock
		return &doc.objstm_cache[dup_idx], .None
	}

	body: []u8
	if body_len > 0 {
		berr: mem.Allocator_Error
		body, berr = make([]u8, body_len, doc.cache_allocator)
		if berr != nil {
			return nil, .Out_Of_Memory
		}
		mem.copy(raw_data(body), raw_data(unpacked[first_int:]), body_len)
	}
	defer if !ok && len(body) > 0 {
		delete(body, doc.cache_allocator)
	}

	// Evict unpinned LRU entries if adding this ObjStm exceeds objstm_cache_bytes.
	entry_bytes := len(body) + len(slots) * size_of(ObjStm_Slot)
	for len(doc.objstm_cache) > 0 && doc.objstm_bytes + entry_bytes > doc.opts.objstm_cache_bytes {
		oldest := -1
		for i := 0; i < len(doc.objstm_cache); i += 1 {
			if doc.objstm_cache[i].pin_count > 0 {
				continue
			}
			if oldest < 0 || doc.objstm_cache[i].last_used < doc.objstm_cache[oldest].last_used {
				oldest = i
			}
		}
		if oldest < 0 {
			break
		}
		ev := doc.objstm_cache[oldest]
		doc.objstm_bytes -= len(ev.data) + len(ev.slots) * size_of(ObjStm_Slot)
		if len(ev.data) > 0 { delete(ev.data, doc.cache_allocator) }
		if len(ev.slots) > 0 { delete(ev.slots, doc.cache_allocator) }
		ordered_remove(&doc.objstm_cache, oldest)
	}

	ins_idx, _ := find_objstm_slot(doc.objstm_cache[:], stm_num)
	doc.objstm_clock += 1
	inject_at(&doc.objstm_cache, ins_idx, ObjStm_Entry{
		obj_num   = stm_num,
		data      = body,
		slots     = slots,
		last_used = doc.objstm_clock,
	})
	doc.objstm_bytes += entry_bytes
	ok = true
	return &doc.objstm_cache[ins_idx], .None
}

// resolve_stream_length resolves direct or indirect /Length with circular reference detection.
resolve_stream_length :: proc(doc: ^Document, stm: Stream_Ref, owner: Obj_Ref, active: []Obj_Ref = nil) -> (i64, Error) {
	if !stm.has_length {
		return 0, .Invalid_Stream
	}
	if !stm.length_is_ref {
		if stm.length_val < 0 {
			return 0, .Invalid_Stream
		}
		return stm.length_val, .None
	}

	local_active: [MAX_INDIRECT_DEPTH]Obj_Ref = ---
	n_active := len(active)
	if n_active > 0 {
		mem.copy(&local_active[0], raw_data(active), n_active * size_of(Obj_Ref))
	}
	if !ref_in_active(local_active[:n_active], owner) {
		if n_active >= MAX_INDIRECT_DEPTH {
			return 0, .Circular_Reference
		}
		local_active[n_active] = owner
		n_active += 1
	}

	len_obj, err := resolve_object_internal(doc, stm.length_ref, local_active[:n_active], context.temp_allocator)
	if err != .None {
		return 0, err
	}
	defer free_object(&len_obj, context.temp_allocator)

	len_val, is_int := len_obj.(i64)
	if !is_int || len_val < 0 {
		return 0, .Invalid_Stream
	}
	return len_val, .None
}

@(private)
stream_crypt_method :: proc(doc: ^Document, stm: Stream_Ref) -> Crypt_Method {
	if !doc.security.enabled || doc.security.stm_method == .None {
		return .None
	}
	// Check /EncryptMetadata false for /Type /Metadata streams
	if !doc.security.encrypt_metadata {
		if tp, ok := dict_get_name(stm.dict, "Type"); ok && tp == "Metadata" {
			return .None
		}
	}
	// Check /Filter /Crypt with /DecodeParms << /Name /Identity >>
	if filter_obj, has_f := dict_get(stm.dict, "Filter"); has_f {
		if fn, is_nm := filter_obj.(Name); is_nm && string(fn) == "Crypt" {
			if p, has_p := dict_get_dict(stm.dict, "DecodeParms"); has_p {
				if cn, has_cn := dict_get_name(p, "Name"); has_cn && cn == "Identity" {
					return .None
				}
			} else {
				// Default Crypt filter name is Identity per ISO 32000-1 §7.4.10
				return .None
			}
		} else if fa, is_arr := filter_obj.(Array); is_arr && len(fa.items) > 0 {
			if fn0, ok0 := fa.items[0].(Name); ok0 && string(fn0) == "Crypt" {
				if pa, has_pa := dict_get_array(stm.dict, "DecodeParms"); has_pa && len(pa.items) > 0 {
					if pd0, is_d := pa.items[0].(Dict); is_d {
						if cn, has_cn := dict_get_name(pd0, "Name"); has_cn && cn == "Identity" {
							return .None
						}
					} else {
						return .None
					}
				} else {
					return .None
				}
			}
		}
	}
	return doc.security.stm_method
}

// read_stream_raw reads and (if encrypted) decrypts a stream's raw payload without loading the whole file.
read_stream_raw :: proc(doc: ^Document, stm: Stream_Ref, owner: Obj_Ref, allocator := context.allocator) -> ([]u8, Error) {
	return read_stream_raw_internal(doc, stm, owner, nil, allocator)
}

@(private)
read_stream_raw_internal :: proc(
	doc: ^Document,
	stm: Stream_Ref,
	owner: Obj_Ref,
	active: []Obj_Ref,
	allocator := context.allocator,
) -> ([]u8, Error) {
	length, lerr := resolve_stream_length(doc, stm, owner, active)
	if lerr != .None {
		return nil, lerr
	}
	if length < 0 || length > doc.opts.max_stream_unpack {
		return nil, .Budget_Exceeded if length > doc.opts.max_stream_unpack else .Invalid_Stream
	}
	end_off, ok_end := checked_add_i64(stm.data_offset, length)
	if !ok_end || stm.data_offset < 0 || end_off > doc.src.size {
		return nil, .Stream_Out_Of_Bounds
	}
	if length == 0 {
		return nil, .None
	}

	raw, raw_alloc, serr := source_slice_or_alloc(&doc.src, stm.data_offset, int(length), context.allocator)
	if serr != .None {
		return nil, serr
	}
	defer if raw_alloc && len(raw) > 0 {
		delete(raw, context.allocator)
	}

	method := stream_crypt_method(doc, stm)
	if method != .None {
		return crypt_decrypt_bytes(&doc.security, owner.num, owner.gen, method, raw, allocator)
	}

	out, aerr := make([]u8, len(raw), allocator)
	if aerr != nil {
		return nil, .Out_Of_Memory
	}
	mem.copy(raw_data(out), raw_data(raw), len(raw))
	return out, .None
}

// trim_objstm_cache evicts unpinned LRU ObjStm entries until doc.objstm_bytes <= max_bytes.
trim_objstm_cache :: proc(doc: ^Document, max_bytes: int) {
	if doc == nil {
		return
	}
	limit := max(0, max_bytes)
	for len(doc.objstm_cache) > 0 && doc.objstm_bytes > limit {
		oldest := -1
		for i := 0; i < len(doc.objstm_cache); i += 1 {
			if doc.objstm_cache[i].pin_count > 0 {
				continue
			}
			if oldest < 0 || doc.objstm_cache[i].last_used < doc.objstm_cache[oldest].last_used {
				oldest = i
			}
		}
		if oldest < 0 {
			break
		}
		ev := doc.objstm_cache[oldest]
		doc.objstm_bytes -= len(ev.data) + len(ev.slots) * size_of(ObjStm_Slot)
		if len(ev.data) > 0 { delete(ev.data, doc.cache_allocator) }
		if len(ev.slots) > 0 { delete(ev.slots, doc.cache_allocator) }
		ordered_remove(&doc.objstm_cache, oldest)
	}
}

// read_stream_decoded reads, decrypts, and decompresses/decodes a stream under max_output_bytes budget.
read_stream_decoded :: proc(
	doc: ^Document,
	stm: Stream_Ref,
	owner: Obj_Ref,
	max_output_bytes: i64 = MAX_DECODED_BYTES,
	allocator := context.allocator,
) -> ([]u8, Error) {
	return read_stream_decoded_hint(doc, stm, owner, max_output_bytes, -1, nil, allocator)
}

@(private)
read_stream_decoded_hint :: proc(
	doc: ^Document,
	stm: Stream_Ref,
	owner: Obj_Ref,
	max_output_bytes: i64,
	size_hint: i64,
	active: []Obj_Ref,
	allocator := context.allocator,
) -> ([]u8, Error) {
	length, lerr := resolve_stream_length(doc, stm, owner, active)
	if lerr != .None {
		return nil, lerr
	}
	if length < 0 || length > doc.opts.max_stream_unpack {
		return nil, .Budget_Exceeded if length > doc.opts.max_stream_unpack else .Invalid_Stream
	}
	end_off, ok_end := checked_add_i64(stm.data_offset, length)
	if !ok_end || stm.data_offset < 0 || end_off > doc.src.size {
		return nil, .Stream_Out_Of_Bounds
	}
	if length == 0 {
		return decode_stream_filters_hint(nil, stm.dict, max_output_bytes, size_hint, false, allocator)
	}

	raw, raw_alloc, serr := source_slice_or_alloc(&doc.src, stm.data_offset, int(length), context.allocator)
	if serr != .None {
		return nil, serr
	}
	defer if raw_alloc && len(raw) > 0 {
		delete(raw, context.allocator)
	}

	method := stream_crypt_method(doc, stm)
	if method == .None {
		return decode_stream_filters_hint(raw, stm.dict, max_output_bytes, size_hint, false, allocator)
	}

	dec, derr := crypt_decrypt_bytes(&doc.security, owner.num, owner.gen, method, raw, context.allocator)
	if derr != .None {
		return nil, derr
	}
	defer if len(dec) > 0 {
		delete(dec, context.allocator)
	}
	return decode_stream_filters_hint(dec, stm.dict, max_output_bytes, size_hint, false, allocator)
}

page_count :: proc(doc: ^Document) -> i64 {
	return doc.page_count
}
