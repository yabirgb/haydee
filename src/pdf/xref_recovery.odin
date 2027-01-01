package haydee_pdf

import "core:slice"

// recover_xref_from_scan performs a fallback full-file scan for indirect objects (`N G obj`),
// compressed objects inside `/Type /ObjStm`, and `trailer` / `/Type /Catalog` dictionaries
// when the normal XRef table/stream or `startxref` is corrupt or missing.
recover_xref_from_scan :: proc(doc: ^Document) -> bool {
	MAX_RECOVERY_FILE_BYTES :: i64(64 * 1024 * 1024)
	if doc == nil || doc.src.size <= 0 || doc.src.size > MAX_RECOVERY_FILE_BYTES {
		return false
	}

	scratch_alloc := doc.cache_allocator if doc.cache_allocator.procedure != nil else context.allocator

	file_bytes: []u8
	owns_bytes := false
	if doc.src.kind == .Slice && len(doc.src.data) == int(doc.src.size) {
		file_bytes = doc.src.data
	} else {
		buf, aerr := make([]u8, int(doc.src.size), scratch_alloc)
		if aerr != nil {
			return false
		}
		if rerr := source_read_exact(&doc.src, 0, buf); rerr != .None {
			delete(buf, scratch_alloc)
			return false
		}
		file_bytes = buf
		owns_bytes = true
	}
	defer if owns_bytes {
		delete(file_bytes, scratch_alloc)
	}

	n := len(file_bytes)
	entries_map := make(map[u32]XRef_Entry, 256, scratch_alloc)
	defer delete(entries_map)

	objstm_refs := make([dynamic]Obj_Ref, 0, 16, scratch_alloc)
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
			if obj, perr := parse_object(&l, doc.opts.max_container_depth, false, scratch_alloc); perr == .None {
				if td, is_td := obj.(Dict); is_td {
					if _, has_r := dict_get_ref(td, "Root"); has_r {
						if has_best_trailer {
							tmp := Object(best_trailer)
							free_object(&tmp, scratch_alloc)
						}
						best_trailer = td
						has_best_trailer = true
					} else {
						free_object(&obj, scratch_alloc)
					}
				} else {
					free_object(&obj, scratch_alloc)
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
							if hdr_obj, herr := parse_object(&l, 16, false, scratch_alloc); herr == .None {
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
									free_object(&hdr_obj, scratch_alloc)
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
		free_object(&tmp, scratch_alloc)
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
			raw_obj, perr := parse_indirect_object_at(&doc.src, entry.offset, os_ref.num, os_ref.gen, doc.opts.max_container_depth, doc.opts.max_tokens_per_obj, scratch_alloc)
			if perr != .None {
				continue
			}
			if stm, is_stm := raw_obj.(Stream_Ref); is_stm {
				n_cnt, ok_n := dict_get_int(stm.dict, "N")
				first_off, ok_f := dict_get_int(stm.dict, "First")
				if ok_n && ok_f && n_cnt > 0 && n_cnt <= 100_000 && first_off >= 0 {
					dec, derr := read_stream_decoded(doc, stm, os_ref, doc.opts.max_stream_unpack, scratch_alloc)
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
									if co, cerr := parse_object(&cl, 16, false, scratch_alloc); cerr == .None {
										if cd, is_cd := co.(Dict); is_cd {
											if tn, ht := dict_get_name(cd, "Type"); ht && tn == "Catalog" {
												if _, hp := dict_get_ref(cd, "Pages"); hp {
													catalog_ref = Obj_Ref{num = cnum, gen = 0}
													has_catalog = true
												}
											}
										}
										free_object(&co, scratch_alloc)
									}
								}
							}
						}
					}
					if len(dec) > 0 {
						delete(dec, scratch_alloc)
					}
				}
			}
			free_object(&raw_obj, scratch_alloc)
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
