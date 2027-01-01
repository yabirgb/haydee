package haydee_pdf

import "core:mem"

page_cache_init :: proc(cache: ^Page_Cache, max_nodes: int, alloc_wide := true, allocator := context.allocator) -> Error {
	// Round to power of two in [16, 4096] for O(1) 2-way associative indexing.
	req := clamp(max_nodes, 16, 4096)
	cap := 16
	for cap < req {
		cap <<= 1
	}
	nodes, aerr := make([]Page_Cache_Node, cap, allocator)
	if aerr != nil {
		return .Out_Of_Memory
	}
	wt: []Wide_Kids_Table
	if alloc_wide {
		werr: mem.Allocator_Error
		wt, werr = make([]Wide_Kids_Table, PAGE_WIDE_TABLE_CAP, allocator)
		if werr != nil {
			return .Out_Of_Memory
		}
	}
	cache.nodes = nodes
	cache.wide_tables = wt
	cache.max_nodes = cap
	cache.clock = 0
	return .None
}

@(private)
page_cache_find :: proc(cache: ^Page_Cache, obj_num: u32) -> ^Page_Cache_Node {
	n := len(cache.nodes)
	if n == 0 {
		return nil
	}
	mask := uint(n - 1)
	h := uint(obj_num) * 2654435761
	i0 := int(h & mask)
	i1 := int((h + 1) & mask)
	if cache.nodes[i0].valid && cache.nodes[i0].obj_num == obj_num {
		cache.clock += 1
		cache.nodes[i0].last_used = cache.clock
		return &cache.nodes[i0]
	}
	if cache.nodes[i1].valid && cache.nodes[i1].obj_num == obj_num {
		cache.clock += 1
		cache.nodes[i1].last_used = cache.clock
		return &cache.nodes[i1]
	}
	return nil
}

@(private)
page_cache_alloc_slot :: proc(cache: ^Page_Cache, obj_num: u32) -> ^Page_Cache_Node {
	n := len(cache.nodes)
	if n == 0 {
		return nil
	}
	mask := uint(n - 1)
	h := uint(obj_num) * 2654435761
	i0 := int(h & mask)
	i1 := int((h + 1) & mask)
	chosen := &cache.nodes[i0]
	if !cache.nodes[i0].valid {
		chosen = &cache.nodes[i0]
	} else if cache.nodes[i0].obj_num == obj_num {
		chosen = &cache.nodes[i0]
	} else if !cache.nodes[i1].valid {
		chosen = &cache.nodes[i1]
	} else if cache.nodes[i1].obj_num == obj_num {
		chosen = &cache.nodes[i1]
	} else if cache.nodes[i1].last_used < cache.nodes[i0].last_used {
		chosen = &cache.nodes[i1]
	}
	chosen^ = {}
	cache.clock += 1
	chosen.last_used = cache.clock
	return chosen
}

@(private)
page_cache_store_peek :: proc(cache: ^Page_Cache, obj_num: u32, is_page: bool, count: i64) {
	if len(cache.nodes) == 0 {
		return
	}
	if existing := page_cache_find(cache, obj_num); existing != nil {
		return
	}
	slot := page_cache_alloc_slot(cache, obj_num)
	if slot == nil {
		return
	}
	slot.valid = true
	slot.obj_num = obj_num
	slot.is_page = is_page
	slot.count = count
	slot.wide_src_end = -1 // Sentinel: header-only peeked (attrs & kids not yet parsed)
}

@(private)
page_cache_find_wide :: proc(cache: ^Page_Cache, obj_num: u32) -> ^Wide_Kids_Table {
	for i := 0; i < len(cache.wide_tables); i += 1 {
		if cache.wide_tables[i].valid && cache.wide_tables[i].obj_num == obj_num {
			cache.clock += 1
			cache.wide_tables[i].last_used = cache.clock
			return &cache.wide_tables[i]
		}
	}
	return nil
}

@(private)
page_cache_get_or_alloc_wide :: proc(doc: ^Document, obj_num: u32) -> ^Wide_Kids_Table {
	cache := &doc.page_cache
	if existing := page_cache_find_wide(cache, obj_num); existing != nil {
		return existing
	}
	if len(cache.wide_tables) == 0 {
		wt, werr := make([]Wide_Kids_Table, PAGE_WIDE_TABLE_CAP, doc_arena_allocator(doc))
		if werr != nil {
			return nil
		}
		cache.wide_tables = wt
	}
	chosen := &cache.wide_tables[0]
	for i := 0; i < len(cache.wide_tables); i += 1 {
		wt := &cache.wide_tables[i]
		if !wt.valid {
			chosen = wt
			break
		}
		if wt.last_used < chosen.last_used {
			chosen = wt
		}
	}
	chosen^ = {}
	cache.clock += 1
	chosen.valid = true
	chosen.obj_num = obj_num
	chosen.last_used = cache.clock
	return chosen
}

// peek_pages_node_header inspects /Type and /Count of a /Pages or /Page node in O(1) memory,
// skipping /Kids lazily without allocating an array even if /Kids has 1,000,000 entries.
peek_pages_node_header :: proc(
	doc: ^Document,
	ref: Obj_Ref,
	active: []Obj_Ref = nil,
) -> (is_page: bool, count: i64, err: Error) {
	if cached := page_cache_find(&doc.page_cache, ref.num); cached != nil {
		return cached.is_page, cached.count, .None
	}

	entry, found, lerr := xref_lookup(doc, ref.num)
	if lerr != .None {
		return false, 0, lerr
	}
	if !found || entry.kind == .Free || entry.gen != ref.gen {
		return false, 0, .Invalid_Page_Tree
	}

	if entry.kind == .In_Use {
		is_page, count, err = peek_pages_node_from_source(doc, ref, entry.offset, active)
		if err == .None {
			page_cache_store_peek(&doc.page_cache, ref.num, is_page, count)
		}
		return is_page, count, err
	}

	// Compressed in ObjStm: inspect lazily inside ObjStm byte slice when direct dict!
	stm_entry, serr := get_or_load_objstm(doc, u32(entry.offset), active)
	if serr != .None {
		return false, 0, serr
	}
	if int(entry.stm_index) >= len(stm_entry.slots) {
		return false, 0, .Invalid_ObjStm
	}
	slot := stm_entry.slots[entry.stm_index]
	if slot.obj_num != ref.num || int(slot.offset) > len(stm_entry.data) {
		return false, 0, .Invalid_ObjStm
	}
	stm_entry.pin_count += 1
	defer objstm_unpin(doc, u32(entry.offset))
	sub_src := source_from_bytes(stm_entry.data)
	ls := lexer_init(&sub_src, i64(slot.offset), i64(len(stm_entry.data)), 0)
	lexer_skip_ws_and_comments(&ls)
	b0, ok0 := lexer_peek_byte(&ls)
	b1, ok1 := lexer_peek_byte_at(&ls, ls.pos + 1)
	if ok0 && ok1 && b0 == '<' && b1 == '<' {
		next_active: [MAX_INDIRECT_DEPTH]Obj_Ref = ---
		n_act := len(active)
		if n_act >= MAX_INDIRECT_DEPTH {
			return false, 0, .Circular_Reference
		}
		if n_act > 0 {
			mem.copy(&next_active[0], raw_data(active), n_act * size_of(Obj_Ref))
		}
		next_active[n_act] = ref
		is_page, count, err = peek_pages_node_from_dict(doc, &sub_src, ls.pos, i64(len(stm_entry.data)), ref, next_active[:n_act+1])
		if err == .None {
			page_cache_store_peek(&doc.page_cache, ref.num, is_page, count)
		}
		return is_page, count, err
	}

	// Fallback for indirect object alias inside ObjStm
	obj, oerr := resolve_object_internal(doc, ref, active, context.temp_allocator)
	if oerr != .None {
		return false, 0, oerr
	}
	defer free_object(&obj, context.temp_allocator)

	d, is_d := obj.(Dict)
	if !is_d {
		return false, 0, .Invalid_Page_Tree
	}
	if tp, has_tp := dict_get_name(d, "Type"); has_tp {
		if tp == "Page" {
			page_cache_store_peek(&doc.page_cache, ref.num, true, 1)
			return true, 1, .None
		}
		if tp != "Pages" {
			return false, 0, .Invalid_Page_Tree
		}
	}
	cnt_obj, has_cnt := dict_get(d, "Count")
	if !has_cnt {
		if _, has_kids := dict_get(d, "Kids"); !has_kids {
			page_cache_store_peek(&doc.page_cache, ref.num, true, 1)
			return true, 1, .None
		}
		return false, 0, .Invalid_Page_Tree
	}
	cnt_ref, is_ref := cnt_obj.(Obj_Ref)
	if is_ref {
		resolved_cnt, rerr := resolve_object_internal(doc, cnt_ref, active, context.temp_allocator)
		if rerr != .None {
			return false, 0, rerr
		}
		defer free_object(&resolved_cnt, context.temp_allocator)
		cnt_val, ok_i := resolved_cnt.(i64)
		if !ok_i || cnt_val < 0 {
			return false, 0, .Invalid_Page_Tree
		}
		page_cache_store_peek(&doc.page_cache, ref.num, false, cnt_val)
		return false, cnt_val, .None
	}
	cnt_val, ok_i := cnt_obj.(i64)
	if !ok_i || cnt_val < 0 {
		return false, 0, .Invalid_Page_Tree
	}
	page_cache_store_peek(&doc.page_cache, ref.num, false, cnt_val)
	return false, cnt_val, .None
}

@(private)
peek_pages_node_from_source :: proc(
	doc: ^Document,
	ref: Obj_Ref,
	offset: i64,
	active: []Obj_Ref,
) -> (is_page: bool, count: i64, err: Error) {
	l := lexer_init(&doc.src, offset, doc.src.size, doc.opts.max_tokens_per_obj)
	scratch: [128]u8 = ---
	t_num, e1 := lexer_next_token_stack(&l, scratch[:])
	if e1 != .None || t_num.kind != .Int || t_num.int_val != i64(ref.num) {
		return false, 0, .Invalid_Page_Tree
	}
	t_gen, e2 := lexer_next_token_stack(&l, scratch[:])
	if e2 != .None || t_gen.kind != .Int || t_gen.int_val != i64(ref.gen) {
		return false, 0, .Invalid_Page_Tree
	}
	t_obj, e3 := lexer_next_token_stack(&l, scratch[:])
	is_obj := e3 == .None && t_obj.kind == .Keyword && t_obj.text == "obj"
	if !is_obj {
		return false, 0, .Invalid_Page_Tree
	}
	lexer_skip_ws_and_comments(&l)
	next_active: [MAX_INDIRECT_DEPTH]Obj_Ref = ---
	n_act := len(active)
	if n_act >= MAX_INDIRECT_DEPTH {
		return false, 0, .Circular_Reference
	}
	if n_act > 0 {
		mem.copy(&next_active[0], raw_data(active), n_act * size_of(Obj_Ref))
	}
	next_active[n_act] = ref
	return peek_pages_node_from_dict(doc, &doc.src, l.pos, doc.src.size, ref, next_active[:n_act+1])
}

@(private)
peek_pages_node_from_dict :: proc(
	doc: ^Document,
	src: ^Source,
	dict_start: i64,
	limit: i64,
	ref: Obj_Ref,
	active: []Obj_Ref,
) -> (is_page: bool, count: i64, err: Error) {
	scratch: [128]u8 = ---
	ls := lexer_init(src, dict_start, limit, 0)
	b0, ok0 := lexer_peek_byte(&ls)
	b1, ok1 := lexer_peek_byte_at(&ls, ls.pos + 1)
	if !ok0 || !ok1 || b0 != '<' || b1 != '<' {
		return false, 0, .Invalid_Page_Tree
	}
	ls.pos += 2

	has_type := false
	is_page_flag := false
	has_count := false
	count_val := i64(0)
	has_kids := false
	key_buf: [MAX_NAME_LEN]u8 = ---

	for {
		lexer_skip_ws_and_comments(&ls)
		if ls.pos >= ls.limit {
			return false, 0, .Unexpected_EOF
		}
		kb0, kok0 := lexer_peek_byte(&ls)
		if !kok0 {
			return false, 0, .Unexpected_EOF
		}
		if kb0 == '>' {
			kb1, kok1 := lexer_peek_byte_at(&ls, ls.pos + 1)
			if kok1 && kb1 == '>' {
				ls.pos += 2
				break
			}
			return false, 0, .Malformed_Object
		}
		if kb0 != '/' {
			return false, 0, .Malformed_Object
		}
		key_str, kerr := lex_name_into_stack(&ls, key_buf[:])
		if kerr != .None {
			return false, 0, kerr
		}
		lexer_skip_ws_and_comments(&ls)

		switch key_str {
		case "Type":
			if !has_type {
				tp_tok, tok_err := lexer_next_token_stack(&ls, scratch[:])
				if tok_err != .None || tp_tok.kind != .Name {
					return false, 0, .Invalid_Page_Tree
				}
				if tp_tok.text == "Page" {
					return true, 1, .None
				}
				if tp_tok.text != "Pages" {
					return false, 0, .Invalid_Page_Tree
				}
				is_page_flag = false
				has_type = true
			} else {
				lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
			}
		case "Count":
			if !has_count {
				t_c1, ce1 := lexer_next_token_stack(&ls, scratch[:])
				if ce1 != .None || t_c1.kind != .Int || t_c1.int_val < 0 {
					return false, 0, .Invalid_Page_Tree
				}
				saved_c := ls.pos
				saved_cnt := ls.token_count
				t_c2, ce2 := lexer_next_token_stack(&ls, scratch[:])
				if ce2 == .None && t_c2.kind == .Int && t_c2.int_val >= 0 && t_c2.int_val <= 65535 {
					t_c3, ce3 := lexer_next_token_stack(&ls, scratch[:])
					if ce3 == .None && t_c3.kind == .Keyword && t_c3.text == "R" && t_c1.int_val <= i64(max(u32)) {
						cref := Obj_Ref{num = u32(t_c1.int_val), gen = u16(t_c2.int_val)}
						rcnt, rerr := resolve_object_internal(doc, cref, active, context.temp_allocator)
						if rerr != .None {
							return false, 0, rerr
						}
						defer free_object(&rcnt, context.temp_allocator)
						iv, ok_i := rcnt.(i64)
						if !ok_i || iv < 0 {
							return false, 0, .Invalid_Page_Tree
						}
						count_val = iv
						has_count = true
						break
					}
				}
				ls.pos = saved_c
				ls.token_count = saved_cnt
				count_val = t_c1.int_val
				has_count = true
			} else {
				lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
			}
		case "Kids":
			has_kids = true
			// If we already found /Count, we don't even need to skip /Kids (which may hold 1M entries)!
			if has_type && has_count {
				return is_page_flag, count_val, .None
			}
			lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
		case:
			lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
		}
		if has_type && has_count {
			return is_page_flag, count_val, .None
		}
	}

	if has_count {
		return is_page_flag, count_val, .None
	}
	if !has_type && !has_kids {
		return true, 1, .None
	}
	return false, 0, .Invalid_Page_Tree
}

// parse_rect_obj parses a 4-number PDF rectangle and normalizes [llx, lly, urx, ury].
@(private)
parse_rect_from_lexer :: proc(doc: ^Document, l: ^Lexer) -> (rect: [4]f64, err: Error) {
	scratch: [128]u8
	t0, e0 := lexer_next_token_stack(l, scratch[:])
	if e0 != .None {
		return {}, e0
	}
	if t0.kind == .Int {
		// Indirect reference `N G R`
		t_g, eg := lexer_next_token_stack(l, scratch[:])
		t_r, er := lexer_next_token_stack(l, scratch[:])
		if eg != .None || er != .None || t_g.kind != .Int || t_r.kind != .Keyword || t_r.text != "R" ||
		   t0.int_val < 0 || t0.int_val > i64(max(u32)) || t_g.int_val < 0 || t_g.int_val > 65535 {
			return {}, .Invalid_Page_Attribute
		}
		return parse_rect_obj(doc, Obj_Ref{num = u32(t0.int_val), gen = u16(t_g.int_val)})
	}
	if t0.kind != .Array_Start {
		return {}, .Invalid_Page_Attribute
	}
	for i := 0; i < 4; i += 1 {
		tn, en := lexer_next_token_stack(l, scratch[:])
		if en != .None {
			return {}, .Invalid_Page_Attribute
		}
		v: f64
		if tn.kind == .Int {
			// Check if this element is an indirect reference `N G R` (e.g. issue7872).
			saved := l.pos
			saved_cnt := l.token_count
			resolved_ref := false
			t_g, eg := lexer_next_token_stack(l, scratch[:])
			if eg == .None && t_g.kind == .Int && t_g.int_val >= 0 && t_g.int_val <= 65535 {
				t_r, er := lexer_next_token_stack(l, scratch[:])
				if er == .None && t_r.kind == .Keyword && t_r.text == "R" && tn.int_val >= 0 && tn.int_val <= i64(max(u32)) {
					ro, rerr := resolve_object(doc, Obj_Ref{num = u32(tn.int_val), gen = u16(t_g.int_val)}, context.temp_allocator)
					if rerr != .None {
						return {}, rerr
					}
					defer free_object(&ro, context.temp_allocator)
					rv, ok_rv := obj_as_f64(ro)
					if !ok_rv {
						return {}, .Invalid_Page_Attribute
					}
					v = rv
					resolved_ref = true
				}
			}
			if !resolved_ref {
				l.pos = saved
				l.token_count = saved_cnt
				v = f64(tn.int_val)
			}
		} else if tn.kind == .Real {
			v = tn.real_val
		} else {
			return {}, .Invalid_Page_Attribute
		}
		if is_nan_or_inf(v) {
			return {}, .Invalid_Page_Attribute
		}
		rect[i] = v
	}
	tend, eend := lexer_next_token_stack(l, scratch[:])
	if eend != .None || tend.kind != .Array_End {
		return {}, .Invalid_Page_Attribute
	}
	if rect[0] > rect[2] { rect[0], rect[2] = rect[2], rect[0] }
	if rect[1] > rect[3] { rect[1], rect[3] = rect[3], rect[1] }
	return rect, .None
}

@(private)
parse_rotate_from_lexer :: proc(doc: ^Document, l: ^Lexer) -> (rot: i32, err: Error) {
	scratch: [128]u8
	t0, e0 := lexer_next_token_stack(l, scratch[:])
	if e0 != .None || t0.kind != .Int {
		return 0, .Invalid_Page_Attribute
	}
	saved := l.pos
	saved_cnt := l.token_count
	t_g, eg := lexer_next_token_stack(l, scratch[:])
	if eg == .None && t_g.kind == .Int && t_g.int_val >= 0 && t_g.int_val <= 65535 {
		t_r, er := lexer_next_token_stack(l, scratch[:])
		if er == .None && t_r.kind == .Keyword && t_r.text == "R" && t0.int_val >= 0 && t0.int_val <= i64(max(u32)) {
			return parse_rotate_obj(doc, Obj_Ref{num = u32(t0.int_val), gen = u16(t_g.int_val)})
		}
	}
	l.pos = saved
	l.token_count = saved_cnt
	if t0.int_val % 90 != 0 {
		return 0, .Invalid_Page_Attribute
	}
	norm := ((t0.int_val % 360) + 360) % 360
	return i32(norm), .None
}

@(private)
parse_rect_obj :: proc(doc: ^Document, obj: Object) -> (rect: [4]f64, err: Error) {
	resolved := obj
	owned := false
	defer if owned {
		free_object(&resolved, context.temp_allocator)
	}

	if ref, is_ref := obj.(Obj_Ref); is_ref {
		r, rerr := resolve_object(doc, ref, context.temp_allocator)
		if rerr != .None {
			return {}, rerr
		}
		resolved = r
		owned = true
	}

	arr, is_arr := resolved.(Array)
	if !is_arr || len(arr.items) != 4 {
		return {}, .Invalid_Page_Attribute
	}
	for i := 0; i < 4; i += 1 {
		item := arr.items[i]
		if iref, is_iref := item.(Obj_Ref); is_iref {
			ro, rerr := resolve_object(doc, iref, context.temp_allocator)
			if rerr != .None {
				return {}, rerr
			}
			defer free_object(&ro, context.temp_allocator)
			v, ok := obj_as_f64(ro)
			if !ok || is_nan_or_inf(v) {
				return {}, .Invalid_Page_Attribute
			}
			rect[i] = v
			continue
		}
		v, ok := obj_as_f64(item)
		if !ok || is_nan_or_inf(v) {
			return {}, .Invalid_Page_Attribute
		}
		rect[i] = v
	}
	if rect[0] > rect[2] {
		rect[0], rect[2] = rect[2], rect[0]
	}
	if rect[1] > rect[3] {
		rect[1], rect[3] = rect[3], rect[1]
	}
	return rect, .None
}

@(private)
parse_rotate_obj :: proc(doc: ^Document, obj: Object) -> (rot: i32, err: Error) {
	resolved := obj
	owned := false
	defer if owned {
		free_object(&resolved, context.temp_allocator)
	}

	if ref, is_ref := obj.(Obj_Ref); is_ref {
		r, rerr := resolve_object(doc, ref, context.temp_allocator)
		if rerr != .None {
			return 0, rerr
		}
		resolved = r
		owned = true
	}

	iv, is_int := resolved.(i64)
	if !is_int {
		return 0, .Invalid_Page_Attribute
	}
	if iv % 90 != 0 {
		return 0, .Invalid_Page_Attribute
	}
	norm := ((iv % 360) + 360) % 360
	return i32(norm), .None
}

@(private)
extract_node_attrs_from_dict :: proc(doc: ^Document, owner_ref: Obj_Ref, d: Dict) -> (attrs: Inherited_Attrs, err: Error) {
	if mb, ok_mb := dict_get(d, "MediaBox"); ok_mb {
		attrs.media_box = parse_rect_obj(doc, mb) or_return
		attrs.has_media_box = true
	}
	if cb, ok_cb := dict_get(d, "CropBox"); ok_cb {
		attrs.crop_box = parse_rect_obj(doc, cb) or_return
		attrs.has_crop_box = true
	}
	if rot_obj, ok_rot := dict_get(d, "Rotate"); ok_rot {
		attrs.rotate = parse_rotate_obj(doc, rot_obj) or_return
		attrs.has_rotate = true
	}
	if res_obj, ok_res := dict_get(d, "Resources"); ok_res {
		attrs.has_resources = true
		attrs.resources_owner = owner_ref
		if rref, is_ref := res_obj.(Obj_Ref); is_ref {
			attrs.resources_is_ref = true
			attrs.resources_ref = rref
		}
	}
	return attrs, .None
}

@(private)
merge_inherited_attrs :: proc(dst: ^Inherited_Attrs, src: Inherited_Attrs) {
	if src.has_media_box {
		dst.has_media_box = true
		dst.media_box = src.media_box
	}
	if src.has_crop_box {
		dst.has_crop_box = true
		dst.crop_box = src.crop_box
	}
	if src.has_rotate {
		dst.has_rotate = true
		dst.rotate = src.rotate
	}
	if src.has_resources {
		dst.has_resources = true
		dst.resources_owner = src.resources_owner
		dst.resources_ref = src.resources_ref
		dst.resources_is_ref = src.resources_is_ref
	}
}

// load_pages_node_lazy extracts a /Pages (or /Page) node's inheritable attrs and /Kids bounds
// without materializing huge /Kids arrays in memory.
@(private)
load_pages_node :: proc(doc: ^Document, ref: Obj_Ref) -> (node_out: ^Page_Cache_Node, err: Error) {
	if cached := page_cache_find(&doc.page_cache, ref.num); cached != nil && cached.wide_src_end >= 0 {
		return cached, .None
	}

	entry, found, lerr := xref_lookup(doc, ref.num)
	if lerr != .None {
		return nil, lerr
	}
	if !found || entry.kind == .Free || entry.gen != ref.gen {
		return nil, .Invalid_Page_Tree
	}

	if entry.kind == .In_Use {
		return load_pages_node_from_source(doc, ref, entry.offset)
	}

	// Compressed in ObjStm: scan lazily directly inside cached ObjStm bytes!
	stm_entry, serr := get_or_load_objstm(doc, u32(entry.offset), nil)
	if serr != .None {
		return nil, serr
	}
	if int(entry.stm_index) >= len(stm_entry.slots) {
		return nil, .Invalid_ObjStm
	}
	slot := stm_entry.slots[entry.stm_index]
	if slot.obj_num != ref.num || int(slot.offset) > len(stm_entry.data) {
		return nil, .Invalid_ObjStm
	}
	// Pin ObjStm across both direct dict scan and fallback path so nested resolve_object
	// cannot evict stm_entry.data while sub_src/ls still reference it.
	stm_entry.pin_count += 1
	defer objstm_unpin(doc, u32(entry.offset))

	sub_src := source_from_bytes(stm_entry.data)
	ls := lexer_init(&sub_src, i64(slot.offset), i64(len(stm_entry.data)), 0)
	lexer_skip_ws_and_comments(&ls)
	b0, ok0 := lexer_peek_byte(&ls)
	b1, ok1 := lexer_peek_byte_at(&ls, ls.pos + 1)
	if ok0 && ok1 && b0 == '<' && b1 == '<' {
		return load_pages_node_from_dict(doc, &sub_src, ls.pos, i64(len(stm_entry.data)), ref, true, u32(entry.offset))
	}

	// Fallback if ObjStm entry is an indirect reference alias
	obj, oerr := resolve_object(doc, ref, context.temp_allocator)
	if oerr != .None {
		return nil, oerr
	}
	defer free_object(&obj, context.temp_allocator)

	d, is_d := obj.(Dict)
	if !is_d {
		return nil, .Invalid_Page_Tree
	}
	tp, has_tp := dict_get_name(d, "Type")
	is_page := false
	if has_tp {
		if tp == "Page" {
			is_page = true
		} else if tp != "Pages" {
			return nil, .Invalid_Page_Tree
		}
	}

	cnt := i64(1)
	if !is_page {
		c_obj, has_c := dict_get(d, "Count")
		if !has_c {
			return nil, .Invalid_Page_Tree
		}
		if cref, is_ref := c_obj.(Obj_Ref); is_ref {
			rc, rcerr := resolve_object(doc, cref, context.temp_allocator)
			if rcerr != .None { return nil, rcerr }
			defer free_object(&rc, context.temp_allocator)
			ci, ok_ci := rc.(i64)
			if !ok_ci || ci < 0 { return nil, .Invalid_Page_Tree }
			cnt = ci
		} else if ci, ok_ci := c_obj.(i64); ok_ci && ci >= 0 {
			cnt = ci
		} else {
			return nil, .Invalid_Page_Tree
		}
	}

	attrs := extract_node_attrs_from_dict(doc, ref, d) or_return

	node := page_cache_alloc_slot(&doc.page_cache, ref.num)
	node.valid = true
	node.obj_num = ref.num
	node.is_page = is_page
	node.count = cnt
	node.attrs = attrs
	node.wide_src_end = 0

	if !is_page {
		kids_arr, has_kids := dict_get_array(d, "Kids")
		if !has_kids {
			node.valid = false
			return nil, .Invalid_Page_Tree
		}
		if len(kids_arr.items) <= PAGE_SMALL_KIDS_CAP {
			for kitem, idx in kids_arr.items {
				kref, is_ref := kitem.(Obj_Ref)
				if !is_ref {
					node.valid = false
					return nil, .Invalid_Page_Tree
				}
				node.small_kids[idx] = kref
			}
			node.small_kids_len = len(kids_arr.items)
			node.small_kids_valid = true
		} else {
			k_found, k_off, k_err := lexer_dict_find_value_offset(&ls, "Kids", doc.opts.max_container_depth)
			if k_err != .None || !k_found {
				node.valid = false
				return nil, .Invalid_Page_Tree
			}
			node.wide_in_objstm = true
			node.wide_objstm_num = u32(entry.offset)
			node.wide_src_off = k_off
			node.wide_src_end = i64(len(stm_entry.data))
		}
	}
	return node, .None
}

@(private)
load_pages_node_from_source :: proc(doc: ^Document, ref: Obj_Ref, offset: i64) -> (node_out: ^Page_Cache_Node, err: Error) {
	l := lexer_init(&doc.src, offset, doc.src.size, doc.opts.max_tokens_per_obj)
	scratch: [128]u8 = ---
	t_num, e1 := lexer_next_token_stack(&l, scratch[:])
	if e1 != .None || t_num.kind != .Int || t_num.int_val != i64(ref.num) {
		return nil, .Invalid_Page_Tree
	}
	t_gen, e2 := lexer_next_token_stack(&l, scratch[:])
	if e2 != .None || t_gen.kind != .Int || t_gen.int_val != i64(ref.gen) {
		return nil, .Invalid_Page_Tree
	}
	t_obj, e3 := lexer_next_token_stack(&l, scratch[:])
	is_obj := e3 == .None && t_obj.kind == .Keyword && t_obj.text == "obj"
	if !is_obj {
		return nil, .Invalid_Page_Tree
	}
	lexer_skip_ws_and_comments(&l)
	return load_pages_node_from_dict(doc, &doc.src, l.pos, doc.src.size, ref, false, 0)
}

@(private)
load_pages_node_from_dict :: proc(
	doc: ^Document,
	src: ^Source,
	dict_start: i64,
	limit: i64,
	ref: Obj_Ref,
	in_objstm: bool,
	stm_num: u32,
) -> (node_out: ^Page_Cache_Node, err: Error) {
	scratch: [128]u8 = ---
	ls := lexer_init(src, dict_start, limit, 0)
	b0, ok0 := lexer_peek_byte(&ls)
	b1, ok1 := lexer_peek_byte_at(&ls, ls.pos + 1)
	if !ok0 || !ok1 || b0 != '<' || b1 != '<' {
		return nil, .Invalid_Page_Tree
	}
	ls.pos += 2

	has_type := false
	is_page := false
	has_count := false
	count := i64(1)
	has_kids := false
	kids_off := i64(0)
	attrs: Inherited_Attrs
	key_buf: [MAX_NAME_LEN]u8 = ---

	for {
		lexer_skip_ws_and_comments(&ls)
		if ls.pos >= ls.limit {
			return nil, .Unexpected_EOF
		}
		kb0, kok0 := lexer_peek_byte(&ls)
		if !kok0 {
			return nil, .Unexpected_EOF
		}
		if kb0 == '>' {
			kb1, kok1 := lexer_peek_byte_at(&ls, ls.pos + 1)
			if kok1 && kb1 == '>' {
				ls.pos += 2
				break
			}
			return nil, .Malformed_Object
		}
		if kb0 != '/' {
			return nil, .Malformed_Object
		}

		key_str, kerr := lex_name_into_stack(&ls, key_buf[:])
		if kerr != .None {
			return nil, kerr
		}
		lexer_skip_ws_and_comments(&ls)

		switch key_str {
		case "Type":
			if !has_type {
				tp_tok, verr := lexer_next_token_stack(&ls, scratch[:])
				if verr != .None || tp_tok.kind != .Name {
					return nil, .Invalid_Page_Tree
				}
				if tp_tok.text == "Page" {
					is_page = true
				} else if tp_tok.text != "Pages" {
					return nil, .Invalid_Page_Tree
				}
				has_type = true
			} else {
				lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
			}
		case "Count":
			if !has_count {
				t_c1, ce1 := lexer_next_token_stack(&ls, scratch[:])
				if ce1 != .None || t_c1.kind != .Int || t_c1.int_val < 0 {
					return nil, .Invalid_Page_Tree
				}
				saved_c := ls.pos
				saved_cnt := ls.token_count
				t_c2, ce2 := lexer_next_token_stack(&ls, scratch[:])
				if ce2 == .None && t_c2.kind == .Int && t_c2.int_val >= 0 && t_c2.int_val <= 65535 {
					t_c3, ce3 := lexer_next_token_stack(&ls, scratch[:])
					if ce3 == .None && t_c3.kind == .Keyword && t_c3.text == "R" && t_c1.int_val <= i64(max(u32)) {
						cref := Obj_Ref{num = u32(t_c1.int_val), gen = u16(t_c2.int_val)}
						rc, rcerr := resolve_object(doc, cref, context.temp_allocator)
						if rcerr != .None { return nil, rcerr }
						defer free_object(&rc, context.temp_allocator)
						ci, ok_ci := rc.(i64)
						if !ok_ci || ci < 0 { return nil, .Invalid_Page_Tree }
						count = ci
						has_count = true
						break
					}
				}
				ls.pos = saved_c
				ls.token_count = saved_cnt
				count = t_c1.int_val
				has_count = true
			} else {
				lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
			}
		case "MediaBox":
			if !attrs.has_media_box {
				attrs.media_box = parse_rect_from_lexer(doc, &ls) or_return
				attrs.has_media_box = true
			} else {
				lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
			}
		case "CropBox":
			if !attrs.has_crop_box {
				attrs.crop_box = parse_rect_from_lexer(doc, &ls) or_return
				attrs.has_crop_box = true
			} else {
				lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
			}
		case "Rotate":
			if !attrs.has_rotate {
				attrs.rotate = parse_rotate_from_lexer(doc, &ls) or_return
				attrs.has_rotate = true
			} else {
				lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
			}
		case "Resources":
			if !attrs.has_resources {
				rb, rok := lexer_peek_byte(&ls)
				if rok && rb == '<' {
					// Inline /Resources dict: skip lazily in O(1) memory; resolve only if inherited by leaf!
					attrs.has_resources = true
					attrs.resources_owner = ref
					attrs.resources_is_ref = false
					lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
				} else if rok && rb == 'n' {
					saved_r := ls.pos
					rt, rterr := lexer_next_token_stack(&ls, scratch[:])
					if rterr != .None { return nil, rterr }
					if rt.kind != .Null {
						ls.pos = saved_r
						return nil, .Invalid_Page_Attribute
					}
				} else {
					rref, rerr := lex_next_obj_ref(&ls)
					if rerr != .None {
						return nil, .Invalid_Page_Attribute
					}
					attrs.has_resources = true
					attrs.resources_owner = ref
					attrs.resources_is_ref = true
					attrs.resources_ref = rref
				}
			} else {
				lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
			}
		case "Kids":
			if !has_kids {
				has_kids = true
				kids_off = ls.pos
			}
			lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
		case:
			lexer_skip_value(&ls, doc.opts.max_container_depth) or_return
		}
	}

	if !is_page && (!has_count || !has_kids) {
		return nil, .Invalid_Page_Tree
	}

	node := page_cache_alloc_slot(&doc.page_cache, ref.num)
	node.valid = true
	node.obj_num = ref.num
	node.is_page = is_page
	node.count = count
	node.attrs = attrs
	node.wide_src_end = 0

	if !is_page {
		kl := lexer_init(src, kids_off, limit, doc.opts.max_tokens_per_obj)
		lexer_skip_ws_and_comments(&kl)
		kb, kok := lexer_peek_byte(&kl)
		if !kok {
			node.valid = false
			return nil, .Invalid_Page_Tree
		}
		if kb == '[' {
			scan_kids_array_into_node(doc, node, src, kids_off, limit, in_objstm, stm_num) or_return
		} else {
			k_obj, k_err := parse_object(&kl, 8, false, context.temp_allocator)
			if k_err != .None {
				node.valid = false
				return nil, k_err
			}
			defer free_object(&k_obj, context.temp_allocator)
			kref, is_ref := k_obj.(Obj_Ref)
			if !is_ref {
				node.valid = false
				return nil, .Invalid_Page_Tree
			}
			// Follow indirect /Kids array (including wide > PAGE_SMALL_KIDS_CAP and ObjStm arrays) in O(1) memory.
			cur_ref := kref
			resolved_indirect := false
			for hop in 0..<8 {
				kentry, kfound, klerr := xref_lookup(doc, cur_ref.num)
				if klerr != .None {
					node.valid = false
					return nil, klerr
				}
				if !kfound || kentry.kind == .Free || kentry.gen != cur_ref.gen {
					node.valid = false
					return nil, .Invalid_Page_Tree
				}
				if kentry.kind == .In_Use {
					kl2 := lexer_init(&doc.src, kentry.offset, doc.src.size, doc.opts.max_tokens_per_obj)
					scratch2: [128]u8 = ---
					t1, e1 := lexer_next_token_stack(&kl2, scratch2[:])
					t2, e2 := lexer_next_token_stack(&kl2, scratch2[:])
					t3, e3 := lexer_next_token_stack(&kl2, scratch2[:])
					if e1 != .None || e2 != .None || e3 != .None ||
					   t1.kind != .Int || t1.int_val != i64(cur_ref.num) ||
					   t2.kind != .Int || t2.int_val != i64(cur_ref.gen) ||
					   t3.kind != .Keyword || t3.text != "obj" {
						node.valid = false
						return nil, .Invalid_Page_Tree
					}
					lexer_skip_ws_and_comments(&kl2)
					kb2, ok_kb2 := lexer_peek_byte(&kl2)
					if ok_kb2 && kb2 == '[' {
						scan_kids_array_into_node(doc, node, &doc.src, kl2.pos, doc.src.size, false, 0) or_return
						resolved_indirect = true
						break
					}
					nxt_obj, nerr := parse_object(&kl2, 8, false, context.temp_allocator)
					if nerr != .None {
						node.valid = false
						return nil, nerr
					}
					nref, is_nr := nxt_obj.(Obj_Ref)
					free_object(&nxt_obj, context.temp_allocator)
					if is_nr && hop < 7 {
						cur_ref = nref
						continue
					}
					node.valid = false
					return nil, .Invalid_Page_Tree
				}
				kstm, kserr := get_or_load_objstm(doc, u32(kentry.offset), nil)
				if kserr != .None {
					node.valid = false
					return nil, kserr
				}
				if int(kentry.stm_index) >= len(kstm.slots) {
					node.valid = false
					return nil, .Invalid_ObjStm
				}
				kslot := kstm.slots[kentry.stm_index]
				if kslot.obj_num != cur_ref.num || int(kslot.offset) > len(kstm.data) {
					node.valid = false
					return nil, .Invalid_ObjStm
				}
				kstm.pin_count += 1
				ksub := source_from_bytes(kstm.data)
				kl2 := lexer_init(&ksub, i64(kslot.offset), i64(len(kstm.data)), doc.opts.max_tokens_per_obj)
				lexer_skip_ws_and_comments(&kl2)
				kb2, ok_kb2 := lexer_peek_byte(&kl2)
				if ok_kb2 && kb2 == '[' {
					serr2 := scan_kids_array_into_node(doc, node, &ksub, kl2.pos, i64(len(kstm.data)), true, u32(kentry.offset))
					objstm_unpin(doc, u32(kentry.offset))
					if serr2 != .None {
						return nil, serr2
					}
					resolved_indirect = true
					break
				}
				nxt_obj, nerr := parse_object(&kl2, 8, false, context.temp_allocator)
				objstm_unpin(doc, u32(kentry.offset))
				if nerr != .None {
					node.valid = false
					return nil, nerr
				}
				nref, is_nr := nxt_obj.(Obj_Ref)
				free_object(&nxt_obj, context.temp_allocator)
				if is_nr && hop < 7 {
					cur_ref = nref
					continue
				}
				node.valid = false
				return nil, .Invalid_Page_Tree
			}
			if !resolved_indirect {
				node.valid = false
				return nil, .Invalid_Page_Tree
			}
		}
	}

	return node, .None
}

@(private)
scan_kids_array_into_node :: proc(
	doc: ^Document,
	node: ^Page_Cache_Node,
	ksrc: ^Source,
	arr_off, arr_limit: i64,
	k_in_objstm: bool,
	k_stm_num: u32,
) -> Error {
	kl := lexer_init(ksrc, arr_off, arr_limit, doc.opts.max_tokens_per_obj)
	lexer_skip_ws_and_comments(&kl)
	kb, kok := lexer_peek_byte(&kl)
	if !kok || kb != '[' {
		node.valid = false
		return .Invalid_Page_Tree
	}
	kl.pos += 1
	small_count := 0
	is_wide := false
	for {
		lexer_skip_ws_and_comments(&kl)
		if kl.pos >= kl.limit {
			node.valid = false
			return .Unexpected_EOF
		}
		cb, cok := lexer_peek_byte(&kl)
		if !cok {
			node.valid = false
			return .Unexpected_EOF
		}
		if cb == ']' {
			break
		}
		if small_count >= PAGE_SMALL_KIDS_CAP {
			is_wide = true
			break
		}
		kid_ref, rerr := lex_next_obj_ref(&kl)
		if rerr != .None {
			node.valid = false
			return .Invalid_Page_Tree
		}
		node.small_kids[small_count] = kid_ref
		small_count += 1
	}
	if !is_wide {
		node.small_kids_len = small_count
		node.small_kids_valid = true
	} else {
		node.small_kids_valid = false
		node.wide_in_objstm = k_in_objstm
		node.wide_objstm_num = k_stm_num
		node.wide_src_off = arr_off
		node.wide_src_end = arr_limit
	}
	return .None
}

@(private)
lex_next_obj_ref :: proc(l: ^Lexer) -> (Obj_Ref, Error) {
	scratch: [64]u8
	t1, e1 := lexer_next_token_stack(l, scratch[:])
	if e1 != .None || t1.kind != .Int || t1.int_val < 0 || t1.int_val > i64(max(u32)) {
		return {}, .Invalid_Page_Tree
	}
	t2, e2 := lexer_next_token_stack(l, scratch[:])
	if e2 != .None || t2.kind != .Int || t2.int_val < 0 || t2.int_val > 65535 {
		return {}, .Invalid_Page_Tree
	}
	t3, e3 := lexer_next_token_stack(l, scratch[:])
	is_r := e3 == .None && t3.kind == .Keyword && t3.text == "R"
	if !is_r {
		return {}, .Invalid_Page_Tree
	}
	return Obj_Ref{num = u32(t1.int_val), gen = u16(t2.int_val)}, .None
}

@(private)
step_page_tree :: proc(
	doc: ^Document,
	node_ref: Obj_Ref,
	rem_idx: i64,
) -> (next_ref: Obj_Ref, next_rem: i64, is_leaf: bool, own_attrs: Inherited_Attrs, err: Error) {
	node := load_pages_node(doc, node_ref) or_return
	if node.is_page {
		if rem_idx != 0 {
			return {}, 0, true, {}, .Invalid_Page_Tree
		}
		return node_ref, 0, true, node.attrs, .None
	}
	if rem_idx < 0 || rem_idx >= node.count {
		return {}, 0, false, {}, .Invalid_Page_Tree
	}

	// Capture local copy of attrs and kids info before node slot might be evicted while inspecting children!
	attrs := node.attrs
	if node.small_kids_valid {
		kids_len := node.small_kids_len
		if kids_len == 0 {
			return {}, 0, false, {}, .Invalid_Page_Tree
		}
		if kids_len == 1 {
			return node.small_kids[0], rem_idx, false, attrs, .None
		}
		var_kids: [PAGE_SMALL_KIDS_CAP]Obj_Ref = node.small_kids

		cum: i64 = 0
		for i := 0; i < kids_len; i += 1 {
			kid := var_kids[i]
			c_cnt: i64
			if i == kids_len - 1 {
				last_node, lnerr := load_pages_node(doc, kid)
				if lnerr != .None {
					return {}, 0, false, {}, lnerr
				}
				c_cnt = last_node.count
			} else {
				_, c_cnt_p, herr := peek_pages_node_header(doc, kid)
				if herr != .None {
					return {}, 0, false, {}, herr
				}
				c_cnt = c_cnt_p
			}
			next_cum, ok_add := checked_add_i64(cum, c_cnt)
			if !ok_add {
				return {}, 0, false, {}, .Integer_Overflow
			}
			if rem_idx < next_cum {
				return kid, rem_idx - cum, false, attrs, .None
			}
			cum = next_cum
		}
		return {}, 0, false, {}, .Invalid_Page_Tree
	}

	// Wide /Kids streaming scan using bounded checkpoints in Page_Cache_Node (O(1) memory!).
	wide_off := node.wide_src_off
	wide_end := node.wide_src_end
	wide_in_stm := node.wide_in_objstm
	wide_stm_num := node.wide_objstm_num

	// Find best checkpoint <= rem_idx from bounded wide_tables via binary search.
	start_kid_idx := 0
	start_byte_off: i64 = -1
	cum: i64 = 0
	if wt := page_cache_find_wide(&doc.page_cache, node_ref.num); wt != nil && wt.cp_len > 0 {
		lo := 0
		hi := wt.cp_len
		for lo < hi {
			mid := int(uint(lo + hi) >> 1)
			if wt.checkpoints[mid].cum_count <= rem_idx {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo > 0 {
			cp := wt.checkpoints[lo - 1]
			start_kid_idx = cp.kid_index
			start_byte_off = cp.byte_off
			cum = cp.cum_count
		}
	}

	var_src: ^Source = &doc.src
	stm_src: Source
	if wide_in_stm {
		stm_entry, serr := get_or_load_objstm(doc, wide_stm_num, nil)
		if serr != .None {
			return {}, 0, false, {}, serr
		}
		stm_entry.pin_count += 1
		stm_src = source_from_bytes(stm_entry.data)
		var_src = &stm_src
	}
	defer if wide_in_stm {
		objstm_unpin(doc, wide_stm_num)
	}

	kl: Lexer
	if start_byte_off >= 0 {
		kl = lexer_init(var_src, start_byte_off, wide_end, 0)
	} else {
		kl = lexer_init(var_src, wide_off, wide_end, 0)
		lexer_skip_ws_and_comments(&kl)
		b, ok := lexer_peek_byte(&kl)
		if !ok || b != '[' {
			return {}, 0, false, {}, .Invalid_Page_Tree
		}
		kl.pos += 1
	}

	kid_idx := start_kid_idx
	for {
		lexer_skip_ws_and_comments(&kl)
		if kl.pos >= kl.limit {
			return {}, 0, false, {}, .Unexpected_EOF
		}
		cb, cok := lexer_peek_byte(&kl)
		if !cok {
			return {}, 0, false, {}, .Unexpected_EOF
		}
		if cb == ']' {
			break
		}

		// Record adaptive sparse checkpoints inside bounded wide_tables (stride doubles on saturation: 1 -> 2 -> ... -> 16384).
		if wt := page_cache_get_or_alloc_wide(doc, node_ref.num); wt != nil {
			cp_stride := 1
			if wt.cp_len >= 2 {
				cp_stride = max(1, wt.checkpoints[1].kid_index - wt.checkpoints[0].kid_index)
			}
			if (kid_idx % cp_stride) == 0 && (wt.cp_len == 0 || kid_idx > wt.checkpoints[wt.cp_len - 1].kid_index) {
				if wt.cp_len == PAGE_WIDE_CHECKPOINT_CAP {
					new_len := 0
					for ci := 0; ci < wt.cp_len; ci += 2 {
						wt.checkpoints[new_len] = wt.checkpoints[ci]
						new_len += 1
					}
					wt.cp_len = new_len
					cp_stride *= 2
				}
				if (kid_idx % cp_stride) == 0 && wt.cp_len < PAGE_WIDE_CHECKPOINT_CAP {
					wt.checkpoints[wt.cp_len] = Page_Kid_Checkpoint{
						kid_index = kid_idx,
						byte_off  = kl.pos,
						cum_count = cum,
					}
					wt.cp_len += 1
				}
			}
		}

		kid_ref, rerr := lex_next_obj_ref(&kl)
		if rerr != .None {
			return {}, 0, false, {}, .Invalid_Page_Tree
		}

		_, c_cnt, herr := peek_pages_node_header(doc, kid_ref)
		if herr != .None {
			return {}, 0, false, {}, herr
		}
		next_cum, ok_add := checked_add_i64(cum, c_cnt)
		if !ok_add {
			return {}, 0, false, {}, .Integer_Overflow
		}
		if rem_idx < next_cum {
			return kid_ref, rem_idx - cum, false, attrs, .None
		}
		cum = next_cum
		kid_idx += 1
	}

	return {}, 0, false, {}, .Invalid_Page_Tree
}

// get_page resolves page `page_index` (0-based) iteratively using Brent's cycle detection
// and a bounded ancestor cache, inheriting /MediaBox, /CropBox, /Rotate, and /Resources.
get_page :: proc(doc: ^Document, page_index: i64, allocator := context.allocator) -> (info: Page_Info, err: Error) {
	if page_index < 0 || page_index >= doc.page_count {
		return {}, .Page_Out_Of_Bounds
	}

	cur_ref := doc.pages_root
	cur_rem := page_index
	tortoise_ref := doc.pages_root
	power := 1
	steps := 0
	inherited: Inherited_Attrs

	leaf_ref: Obj_Ref
	for {
		next_ref, next_rem, is_leaf, own_attrs, serr := step_page_tree(doc, cur_ref, cur_rem)
		if serr != .None {
			return {}, serr
		}
		merge_inherited_attrs(&inherited, own_attrs)
		if is_leaf {
			leaf_ref = next_ref
			break
		}
		cur_ref, cur_rem = next_ref, next_rem
		steps += 1
		if cur_ref.num == tortoise_ref.num {
			return {}, .Page_Tree_Cycle
		}
		if steps == power {
			tortoise_ref = cur_ref
			if power < (1 << 60) {
				power <<= 1
			}
			steps = 0
		}
	}

	// Load full page dictionary for the resolved leaf page into caller's allocator.
	page_obj, pobj_err := resolve_object(doc, leaf_ref, allocator)
	if pobj_err != .None {
		return {}, pobj_err
	}
	page_dict, is_dict := page_obj.(Dict)
	if !is_dict {
		free_object(&page_obj, allocator)
		return {}, .Invalid_Page_Tree
	}

	info.ref = leaf_ref
	info.index = page_index
	info.page_dict = page_dict
	info.has_media_box = inherited.has_media_box
	info.media_box = inherited.media_box
	info.has_explicit_crop_box = inherited.has_crop_box
	if inherited.has_crop_box {
		info.crop_box = inherited.crop_box
	} else if inherited.has_media_box {
		info.crop_box = inherited.media_box
	}
	info.rotate = inherited.rotate if inherited.has_rotate else 0
	if contents_obj, has_c := dict_get(page_dict, "Contents"); has_c {
		info.contents = contents_obj
	}

	if inherited.has_resources {
		info.has_resources = true
		if inherited.resources_is_ref {
			res_obj, rerr := resolve_object(doc, inherited.resources_ref, allocator)
			if rerr != .None {
				free_page_info(&info, allocator)
				return {}, rerr
			}
			info.resources = res_obj
		} else if inherited.resources_owner.num == leaf_ref.num && inherited.resources_owner.gen == leaf_ref.gen {
			if rv, has_rv := dict_get(page_dict, "Resources"); has_rv {
				info.resources = clone_object(rv, allocator)
			}
		} else {
			// Inherited inline /Resources from ancestor /Pages node: extract ONLY /Resources without parsing ancestor /Kids!
			res_obj, rerr := extract_dict_key_lazy(doc, inherited.resources_owner, "Resources", allocator)
			if rerr != .None {
				free_page_info(&info, allocator)
				return {}, rerr
			}
			info.resources = res_obj
		}
	}

	return info, .None
}

@(private)
extract_dict_key_lazy :: proc(doc: ^Document, ref: Obj_Ref, key: string, allocator := context.allocator) -> (Object, Error) {
	entry, found, lerr := xref_lookup(doc, ref.num)
	if lerr != .None {
		return nil, lerr
	}
	if !found || entry.kind == .Free || entry.gen != ref.gen {
		return nil, .Object_Not_Found
	}

	if entry.kind == .In_Use {
		l := lexer_init(&doc.src, entry.offset, doc.src.size, 0)
		scratch: [128]u8
		t_num, e1 := lexer_next_token_stack(&l, scratch[:])
		t_gen, e2 := lexer_next_token_stack(&l, scratch[:])
		t_obj, e3 := lexer_next_token_stack(&l, scratch[:])
		if e1 == .None && t_num.kind == .Int && t_num.int_val == i64(ref.num) &&
		   e2 == .None && t_gen.kind == .Int && t_gen.int_val == i64(ref.gen) &&
		   e3 == .None && t_obj.kind == .Keyword && t_obj.text == "obj" {
			lexer_skip_ws_and_comments(&l)
			if ok_f, val_off, ferr := lexer_dict_find_value_offset(&l, key, doc.opts.max_container_depth); ferr == .None && ok_f {
				lv := lexer_init(&doc.src, val_off, doc.src.size, doc.opts.max_tokens_per_obj)
				val, verr := parse_object(&lv, doc.opts.max_container_depth, false, allocator)
				if verr != .None {
					return nil, verr
				}
				if rref, is_ref := val.(Obj_Ref); is_ref {
					return resolve_object(doc, rref, allocator)
				}
				if doc.security.enabled && doc.security.str_method != .None {
					if derr := crypt_decrypt_object_strings(&doc.security, ref.num, ref.gen, &val, allocator); derr != .None {
						free_object(&val, allocator)
						return nil, derr
					}
				}
				return val, .None
			}
		}
	} else {
		stm_entry, serr := get_or_load_objstm(doc, u32(entry.offset), nil)
		if serr == .None && int(entry.stm_index) < len(stm_entry.slots) {
			slot := stm_entry.slots[entry.stm_index]
			if slot.obj_num == ref.num && int(slot.offset) <= len(stm_entry.data) {
				stm_entry.pin_count += 1
				sub_src := source_from_bytes(stm_entry.data)
				ls := lexer_init(&sub_src, i64(slot.offset), i64(len(stm_entry.data)), 0)
				if ok_f, val_off, ferr := lexer_dict_find_value_offset(&ls, key, doc.opts.max_container_depth); ferr == .None && ok_f {
					lv := lexer_init(&sub_src, val_off, i64(len(stm_entry.data)), doc.opts.max_tokens_per_obj)
					val, verr := parse_object(&lv, doc.opts.max_container_depth, false, allocator)
					objstm_unpin(doc, u32(entry.offset))
					if verr != .None {
						return nil, verr
					}
					if rref, is_ref := val.(Obj_Ref); is_ref {
						return resolve_object(doc, rref, allocator)
					}
					return val, .None
				}
				objstm_unpin(doc, u32(entry.offset))
			}
		}
	}

	// Fallback to full resolve
	anc_obj, aerr := resolve_object(doc, ref, allocator)
	if aerr != .None {
		return nil, aerr
	}
	if anc_dict, ok_ad := anc_obj.(Dict); ok_ad {
		res := clone_object_shallow_or_steal(&anc_dict, key, allocator)
		tmp := Object(anc_dict)
		free_object(&tmp, allocator)
		return res, .None
	}
	free_object(&anc_obj, allocator)
	return nil, .None
}

@(private)
clone_object_shallow_or_steal :: proc(d: ^Dict, key: string, allocator := context.allocator) -> Object {
	for i := 0; i < len(d.entries); i += 1 {
		if d.entries[i].key == key {
			res := d.entries[i].value
			d.entries[i].value = nil
			return res
		}
	}
	_ = allocator
	return nil
}

// clone_object deeply duplicates an Object into `allocator` iteratively.
clone_object :: proc(obj: Object, allocator := context.allocator) -> Object {
	switch v in obj {
	case bool, i64, f64, Obj_Ref:
		return obj
	case Name:
		if len(string(v)) == 0 {
			return Name("")
		}
		buf := make([]u8, len(string(v)), allocator)
		mem.copy(raw_data(buf), raw_data(string(v)), len(string(v)))
		return Name(string(buf))
	case Pdf_String:
		if len(v.bytes) == 0 {
			return Pdf_String{is_hex = v.is_hex}
		}
		buf := make([]u8, len(v.bytes), allocator)
		mem.copy(raw_data(buf), raw_data(v.bytes), len(v.bytes))
		return Pdf_String{bytes = buf, is_hex = v.is_hex}
	case Array:
		if len(v.items) == 0 {
			return Array{}
		}
		items := make([]Object, len(v.items), allocator)
		for it, idx in v.items {
			items[idx] = clone_object(it, allocator)
		}
		return Array{items = items}
	case Dict:
		if len(v.entries) == 0 {
			return Dict{}
		}
		entries := make([]Dict_Entry, len(v.entries), allocator)
		for e, idx in v.entries {
			k_copy := ""
			if len(e.key) > 0 {
				kb := make([]u8, len(e.key), allocator)
				mem.copy(raw_data(kb), raw_data(e.key), len(e.key))
				k_copy = string(kb)
			}
			entries[idx] = Dict_Entry{key = k_copy, value = clone_object(e.value, allocator)}
		}
		return Dict{entries = entries}
	case Stream_Ref:
		d_clone := clone_object(v.dict, allocator).(Dict)
		return Stream_Ref{
			dict          = d_clone,
			data_offset   = v.data_offset,
			has_length    = v.has_length,
			length_is_ref = v.length_is_ref,
			length_val    = v.length_val,
			length_ref    = v.length_ref,
		}
	}
	return nil
}

free_page_info :: proc(info: ^Page_Info, allocator := context.allocator) {
	if info == nil {
		return
	}
	p_obj := Object(info.page_dict)
	free_object(&p_obj, allocator)
	free_object(&info.resources, allocator)
	info^ = {}
}
