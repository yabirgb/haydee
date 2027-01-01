package haydee_pdf

import "core:mem"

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

		// When targeting the second half of a /Pages node, walk backwards from the last kid
		// so jumps near the end (e.g. last page of a 1M-page tree) touch O(1) ObjStms.
		if rem_idx >= node.count / 2 {
			rem_from_end := node.count - 1 - rem_idx
			cum_end: i64 = 0
			for i := kids_len - 1; i >= 0; i -= 1 {
				kid := var_kids[i]
				c_cnt: i64
				if i == 0 {
					first_node, fnerr := load_pages_node(doc, kid)
					if fnerr != .None {
						return {}, 0, false, {}, fnerr
					}
					c_cnt = first_node.count
				} else {
					_, c_cnt_p, herr := peek_pages_node_header(doc, kid)
					if herr != .None {
						return {}, 0, false, {}, herr
					}
					c_cnt = c_cnt_p
				}
				next_cum, ok_add := checked_add_i64(cum_end, c_cnt)
				if !ok_add {
					return {}, 0, false, {}, .Integer_Overflow
				}
				if rem_from_end < next_cum {
					return kid, c_cnt - 1 - (rem_from_end - cum_end), false, attrs, .None
				}
				cum_end = next_cum
			}
			return {}, 0, false, {}, .Invalid_Page_Tree
		}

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

	// Fast exact backward scan for wide /Kids arrays when targeting the second half
	// and no close forward checkpoint exists (no comments allowed; transparent fallback to forward lexer).
	if rem_idx >= node.count / 2 && (start_byte_off < 0 || (node.count - 1 - rem_idx) < (rem_idx - cum)) {
		if kid_ref, kid_rem, ok_bw := try_step_wide_kids_backward(doc, var_src, wide_off, wide_end, node.count - 1 - rem_idx); ok_bw {
			return kid_ref, kid_rem, false, attrs, .None
		}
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

@(private)
is_pdf_ws_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == '\f' || b == 0
}

// try_step_wide_kids_backward scans a comment-free /Kids [ num gen R ... ] array
// from its closing ']' right-to-left so jumps to pages in the second half avoid
// reading and decompressing preceding ObjStms. Returns ok=false on any comment or
// unexpected token so the caller falls back transparently to the forward lexer.
@(private)
try_step_wide_kids_backward :: proc(
	doc: ^Document,
	src: ^Source,
	wide_off, wide_end: i64,
	rem_from_end: i64,
) -> (kid_ref: Obj_Ref, kid_rem: i64, ok: bool) {
	span := wide_end - wide_off
	if span <= 2 || span > 64 * 1024 * 1024 {
		return {}, 0, false
	}

	// Locate '[' and matching ']' in a single linear byte scan, aborting on '%' comments.
	buf_size :: 65536
	chunk: [buf_size]u8 = ---
	pos := wide_off
	open_pos: i64 = -1
	close_pos: i64 = -1
	for pos < wide_end {
		want := int(min(i64(buf_size), wide_end - pos))
		got, serr := source_read_at(src, pos, chunk[:want])
		if serr != .None || got <= 0 {
			return {}, 0, false
		}
		for i := 0; i < got; i += 1 {
			b := chunk[i]
			if b == '%' {
				return {}, 0, false
			}
			if open_pos < 0 {
				if is_pdf_ws_byte(b) {
					continue
				}
				if b != '[' {
					return {}, 0, false
				}
				open_pos = pos + i64(i)
			} else if b == ']' {
				close_pos = pos + i64(i)
				break
			}
		}
		if close_pos >= 0 {
			break
		}
		pos += i64(got)
	}
	if open_pos < 0 || close_pos <= open_pos {
		return {}, 0, false
	}

	// Walk right-to-left over "num gen R" triples inside (open_pos, close_pos).
	cur := close_pos
	win_start: i64 = 0
	win_end: i64 = 0
	win_buf: [buf_size]u8 = ---

	read_byte_rev :: proc(src: ^Source, min_pos: i64, cur: ^i64, win_start, win_end: ^i64, win_buf: ^[buf_size]u8) -> (u8, bool) {
		if cur^ <= min_pos {
			return 0, false
		}
		p := cur^ - 1
		if p < win_start^ || p >= win_end^ {
			s := max(min_pos, p + 1 - i64(buf_size))
			want := int(p + 1 - s)
			got, serr := source_read_at(src, s, win_buf[:want])
			if serr != .None || got != want {
				return 0, false
			}
			win_start^ = s
			win_end^ = p + 1
		}
		cur^ = p
		return win_buf[p - win_start^], true
	}

	skip_ws_rev :: proc(src: ^Source, min_pos: i64, cur: ^i64, win_start, win_end: ^i64, win_buf: ^[buf_size]u8) -> (u8, bool) {
		for {
			b, bok := read_byte_rev(src, min_pos, cur, win_start, win_end, win_buf)
			if !bok {
				return 0, false
			}
			if !is_pdf_ws_byte(b) {
				return b, true
			}
		}
	}

	read_uint_rev :: proc(src: ^Source, min_pos: i64, cur: ^i64, win_start, win_end: ^i64, win_buf: ^[buf_size]u8, first_b: u8, max_val: i64) -> (i64, bool) {
		if first_b < '0' || first_b > '9' {
			return 0, false
		}
		val := i64(first_b - '0')
		mul: i64 = 10
		digits := 1
		for {
			b, bok := read_byte_rev(src, min_pos, cur, win_start, win_end, win_buf)
			if !bok {
				break
			}
			if b >= '0' && b <= '9' {
				if digits >= 18 {
					return 0, false
				}
				val += i64(b - '0') * mul
				if val > max_val {
					return 0, false
				}
				mul *= 10
				digits += 1
			} else if is_pdf_ws_byte(b) {
				break
			} else {
				return 0, false
			}
		}
		return val, true
	}

	min_pos := open_pos + 1
	cum_end: i64 = 0
	for {
		b, bok := skip_ws_rev(src, min_pos, &cur, &win_start, &win_end, &win_buf)
		if !bok {
			break
		}
		if b != 'R' {
			return {}, 0, false
		}
		b_ws, ok_ws := read_byte_rev(src, min_pos, &cur, &win_start, &win_end, &win_buf)
		if !ok_ws || !is_pdf_ws_byte(b_ws) {
			return {}, 0, false
		}
		b_gen, ok_g := skip_ws_rev(src, min_pos, &cur, &win_start, &win_end, &win_buf)
		if !ok_g {
			return {}, 0, false
		}
		gen_val, ok_gv := read_uint_rev(src, min_pos, &cur, &win_start, &win_end, &win_buf, b_gen, 65535)
		if !ok_gv {
			return {}, 0, false
		}
		b_num, ok_n := skip_ws_rev(src, min_pos, &cur, &win_start, &win_end, &win_buf)
		if !ok_n {
			return {}, 0, false
		}
		num_val, ok_nv := read_uint_rev(src, min_pos, &cur, &win_start, &win_end, &win_buf, b_num, i64(max(u32)))
		if !ok_nv {
			return {}, 0, false
		}

		ref := Obj_Ref{num = u32(num_val), gen = u16(gen_val)}
		_, c_cnt, herr := peek_pages_node_header(doc, ref)
		if herr != .None {
			return {}, 0, false
		}
		next_cum, ok_add := checked_add_i64(cum_end, c_cnt)
		if !ok_add {
			return {}, 0, false
		}
		if rem_from_end < next_cum {
			return ref, c_cnt - 1 - (rem_from_end - cum_end), true
		}
		cum_end = next_cum
	}
	return {}, 0, false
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
		// Defer indexing until traversal proves the tree really is deep.
		// Ordinary balanced trees and first-page opens pay no scanning cost.
		if power == 64 && steps == 0 && !doc.index_attempted && doc.page_count >= 512 {
			build_page_links(doc)
		}
		if doc.page_index != nil {
			leaf_ref, inherited = indexed_page(doc, page_index) or_return
			break
		}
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
