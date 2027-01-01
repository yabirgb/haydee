package haydee_semantic

import "core:mem"
import "core:strings"
import "core:unicode/utf16"
import "core:unicode/utf8"
import pdf "../../src/pdf"

// ISO 32000-1 Annex D.2 PDFDocEncoding mapping for bytes 0x80..0xA0.
@(rodata)
PDF_DOC_ENC_80_A0 := [33]rune{
	0x2022, // 0x80 BULLET
	0x2020, // 0x81 DAGGER
	0x2021, // 0x82 DOUBLE DAGGER
	0x2026, // 0x83 HORIZONTAL ELLIPSIS
	0x2014, // 0x84 EM DASH
	0x2013, // 0x85 EN DASH
	0x0192, // 0x86 LATIN SMALL LETTER F WITH HOOK
	0x2044, // 0x87 FRACTION SLASH
	0x2039, // 0x88 SINGLE LEFT-POINTING ANGLE QUOTATION MARK
	0x203A, // 0x89 SINGLE RIGHT-POINTING ANGLE QUOTATION MARK
	0x2212, // 0x8A MINUS SIGN
	0x2030, // 0x8B PER MILLE SIGN
	0x201E, // 0x8C DOUBLE LOW-9 QUOTATION MARK
	0x201C, // 0x8D LEFT DOUBLE QUOTATION MARK
	0x201D, // 0x8E RIGHT DOUBLE QUOTATION MARK
	0x2018, // 0x8F LEFT SINGLE QUOTATION MARK
	0x2019, // 0x90 RIGHT SINGLE QUOTATION MARK
	0x201A, // 0x91 SINGLE LOW-9 QUOTATION MARK
	0x2122, // 0x92 TRADE MARK SIGN
	0xFB01, // 0x93 LATIN SMALL LIGATURE FI
	0xFB02, // 0x94 LATIN SMALL LIGATURE FL
	0x0141, // 0x95 LATIN CAPITAL LETTER L WITH STROKE
	0x0152, // 0x96 LATIN CAPITAL LIGATURE OE
	0x0160, // 0x97 LATIN CAPITAL LETTER S WITH CARON
	0x0178, // 0x98 LATIN CAPITAL LETTER Y WITH DIAERESIS
	0x017D, // 0x99 LATIN CAPITAL LETTER Z WITH CARON
	0x0131, // 0x9A LATIN SMALL LETTER DOTLESS I
	0x0142, // 0x9B LATIN SMALL LETTER L WITH STROKE
	0x0153, // 0x9C LATIN SMALL LIGATURE OE
	0x0161, // 0x9D LATIN SMALL LETTER S WITH CARON
	0x017E, // 0x9E LATIN SMALL LETTER Z WITH CARON
	0xFFFD, // 0x9F undefined
	0x20AC, // 0xA0 EURO SIGN
}

// decode_pdf_text_string converts PDFDocEncoding, UTF-8 BOM, or UTF-16BE BOM bytes to UTF-8.
decode_pdf_text_string :: proc(raw: []u8, allocator := context.allocator) -> string {
	if len(raw) == 0 {
		return ""
	}
	// UTF-16BE BOM (0xFE, 0xFF)
	if len(raw) >= 2 && raw[0] == 0xFE && raw[1] == 0xFF {
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		body := raw[2:]
		units := make([]u16, len(body)/2, context.temp_allocator)
		defer delete(units, context.temp_allocator)
		for i := 0; i < len(units); i += 1 {
			units[i] = (u16(body[i*2]) << 8) | u16(body[i*2+1])
		}
		runes := make([]rune, len(units) + 1, context.temp_allocator)
		defer delete(runes, context.temp_allocator)
		n := utf16.decode(runes, units)
		for r in runes[:n] {
			strings.write_rune(&sb, r)
		}
		res := strings.to_string(sb)
		if len(res) == 0 {
			strings.builder_destroy(&sb)
			return ""
		}
		return res
	}
	// UTF-8 BOM (0xEF, 0xBB, 0xBF)
	if len(raw) >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF {
		payload := raw[3:]
		if len(payload) == 0 {
			return ""
		}
		out := make([]u8, len(payload), allocator)
		mem.copy(raw_data(out), raw_data(payload), len(payload))
		return string(out)
	}
	// PDFDocEncoding
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for b in raw {
		if b < 0x80 {
			strings.write_byte(&sb, b)
		} else if b <= 0xA0 {
			strings.write_rune(&sb, PDF_DOC_ENC_80_A0[b - 0x80])
		} else {
			// 0xA1..0xFF match Latin-1 Unicode U+00A1..U+00FF (except 0xAD soft hyphen)
			buf, w := utf8.encode_rune(rune(b))
			strings.write_bytes(&sb, buf[:w])
		}
	}
	res := strings.to_string(sb)
	if len(res) == 0 {
		strings.builder_destroy(&sb)
		return ""
	}
	return res
}

clone_str :: proc(s: string, allocator := context.allocator) -> string {
	if len(s) == 0 {
		return ""
	}
	b := make([]u8, len(s), allocator)
	mem.copy(raw_data(b), raw_data(s), len(s))
	return string(b)
}

@(private)
Struct_Work_Item :: struct {
	obj_ref:         pdf.Obj_Ref,
	parent_elem_idx: int, // -1 if root /K
	inherited_pg:    u32,
	has_pg:          bool,
	inherited_lang:  string,
	depth:           int,
}

// read_struct_tree iteratively reads ISO 32000-1 §14.7 StructTreeRoot with cycle & budget guards.
read_struct_tree :: proc(
	doc: ^pdf.Document,
	opts := DEFAULT_STRUCT_READ_OPTIONS,
	allocator := context.allocator,
) -> (tree: Struct_Tree, err: Error) {
	if doc == nil {
		return {}, .Invalid_Argument
	}
	max_depth := opts.max_depth if opts.max_depth > 0 else 256
	max_nodes := opts.max_nodes if opts.max_nodes > 0 else 100_000

	cat_obj, cat_err := pdf.resolve_object(doc, doc.root_ref, context.temp_allocator)
	if cat_err != .None {
		return {}, .PDF_Error
	}
	defer pdf.free_object(&cat_obj, context.temp_allocator)

	cat_dict, is_cd := cat_obj.(pdf.Dict)
	if !is_cd {
		return {}, .PDF_Error
	}

	if lang_str, has_lang := pdf.dict_get_string(cat_dict, "Lang"); has_lang {
		tree.lang = decode_pdf_text_string(lang_str.bytes, allocator)
	}

	if mi_obj, has_mi := pdf.dict_get(cat_dict, "MarkInfo"); has_mi {
		mi_dict: pdf.Dict
		mi_owned := false
		var_mi: pdf.Object
		if mi_ref, is_ref := mi_obj.(pdf.Obj_Ref); is_ref {
			if r_mi, r_err := pdf.resolve_object(doc, mi_ref, context.temp_allocator); r_err == .None {
				var_mi = r_mi
				mi_owned = true
				if d, ok_d := r_mi.(pdf.Dict); ok_d {
					mi_dict = d
				}
			}
		} else if d, ok_d := mi_obj.(pdf.Dict); ok_d {
			mi_dict = d
		}
		if marked, ok_m := pdf.dict_get_bool(mi_dict, "Marked"); ok_m {
			tree.marked = marked
		}
		if mi_owned {
			pdf.free_object(&var_mi, context.temp_allocator)
		}
	}

	st_ref, has_st := pdf.dict_get_ref(cat_dict, "StructTreeRoot")
	if !has_st {
		return tree, .None
	}

	st_obj, st_err := pdf.resolve_object(doc, st_ref, context.temp_allocator)
	if st_err != .None {
		free_struct_tree(&tree, allocator)
		return {}, .PDF_Error
	}
	defer pdf.free_object(&st_obj, context.temp_allocator)

	st_dict, is_st := st_obj.(pdf.Dict)
	if !is_st {
		return tree, .None
	}
	tree.present = true

	// Parse optional /RoleMap
	role_entries := make([dynamic]Role_Map_Entry, 0, 8, allocator)
	if rm_obj, has_rm := pdf.dict_get(st_dict, "RoleMap"); has_rm {
		rm_dict: pdf.Dict
		rm_owned := false
		var_rm: pdf.Object
		if rm_ref, is_ref := rm_obj.(pdf.Obj_Ref); is_ref {
			if r_rm, r_err := pdf.resolve_object(doc, rm_ref, context.temp_allocator); r_err == .None {
				var_rm = r_rm
				rm_owned = true
				if d, ok_d := r_rm.(pdf.Dict); ok_d {
					rm_dict = d
				}
			}
		} else if d, ok_d := rm_obj.(pdf.Dict); ok_d {
			rm_dict = d
		}
		for e in rm_dict.entries {
			if to_nm, ok_nm := e.value.(pdf.Name); ok_nm {
				append(&role_entries, Role_Map_Entry{
					from = clone_str(e.key, allocator),
					to   = clone_str(string(to_nm), allocator),
				})
			}
		}
		if rm_owned {
			pdf.free_object(&var_rm, context.temp_allocator)
		}
	}
	if len(role_entries) > 0 {
		tree.role_map = role_entries[:]
	} else {
		delete(role_entries)
	}

	elements := make([dynamic]Struct_Element, 0, 32, allocator)
	elem_children := make([dynamic][dynamic]Struct_Child_Ref, 0, 32, context.temp_allocator)
	root_kids := make([dynamic]Struct_Child_Ref, 0, 8, allocator)
	defer {
		for &ec in elem_children {
			delete(ec)
		}
		delete(elem_children)
	}

	visited := make(map[u32]struct{}, 64, context.temp_allocator)
	defer delete(visited)
	visited[st_ref.num] = {}

	work := make([dynamic]Struct_Work_Item, 0, 32, context.temp_allocator)
	defer delete(work)

	// Helper to enqueue /K from a dict into worklist/child list (preserving child order via reverse push or direct children attachment)
	// Since we want `elements` and `children` in clean order, we process each item in `work` (LIFO or FIFO) and push children directly into `elem_children[parent_elem_idx]`.
	enqueue_k :: proc(
		doc: ^pdf.Document,
		k_obj: pdf.Object,
		parent_idx: int,
		cur_pg: u32,
		has_pg: bool,
		cur_lang: string,
		depth: int,
		max_depth: int,
		root_kids: ^[dynamic]Struct_Child_Ref,
		elem_children: ^[dynamic][dynamic]Struct_Child_Ref,
		work: ^[dynamic]Struct_Work_Item,
		tree: ^Struct_Tree,
		visited: ^map[u32]struct{},
		opts: Struct_Read_Options,
	) -> Error {
		if depth > max_depth {
			tree.truncated = true
			return .Struct_Limit_Exceeded if opts.fail_on_cycle else .None
		}

		attach_child :: proc(
			parent_idx: int,
			ref: Struct_Child_Ref,
			root_kids: ^[dynamic]Struct_Child_Ref,
			elem_children: ^[dynamic][dynamic]Struct_Child_Ref,
		) {
			if parent_idx < 0 {
				append(root_kids, ref)
			} else {
				append(&elem_children[parent_idx], ref)
			}
		}

		process_single :: proc(
			doc: ^pdf.Document,
			item: pdf.Object,
			parent_idx: int,
			cur_pg: u32,
			has_pg: bool,
			cur_lang: string,
			depth: int,
			root_kids: ^[dynamic]Struct_Child_Ref,
			elem_children: ^[dynamic][dynamic]Struct_Child_Ref,
			pending_elems: ^[dynamic]Struct_Work_Item,
			tree: ^Struct_Tree,
			visited: ^map[u32]struct{},
			opts: Struct_Read_Options,
		) -> Error {
			switch v in item {
			case i64:
				if has_pg {
					attach_child(parent_idx, Struct_Child_Ref{
						kind     = .MCID,
						page_num = cur_pg,
						mcid     = v,
					}, root_kids, elem_children)
				}
			case pdf.Obj_Ref:
				if v.num in visited^ {
					tree.had_cycle = true
					if opts.fail_on_cycle {
						return .Struct_Cycle
					}
					return .None
				}
				append(pending_elems, Struct_Work_Item{
					obj_ref         = v,
					parent_elem_idx = parent_idx,
					inherited_pg    = cur_pg,
					has_pg          = has_pg,
					inherited_lang  = cur_lang,
					depth           = depth,
				})
			case pdf.Dict:
				if tp, ok_tp := pdf.dict_get_name(v, "Type"); ok_tp {
					if tp == "MCR" {
						mcid_v, ok_m := pdf.dict_get_int(v, "MCID")
						pg_n := cur_pg
						pg_ok := has_pg
						if pg_r, ok_p := pdf.dict_get_ref(v, "Pg"); ok_p {
							pg_n = pg_r.num
							pg_ok = true
						}
						if ok_m && pg_ok {
							attach_child(parent_idx, Struct_Child_Ref{
								kind     = .MCID,
								page_num = pg_n,
								mcid     = mcid_v,
							}, root_kids, elem_children)
						}
					} else if tp == "OBJR" {
						if obj_r, ok_o := pdf.dict_get_ref(v, "Obj"); ok_o {
							pg_n := cur_pg
							if pg_r, ok_p := pdf.dict_get_ref(v, "Pg"); ok_p {
								pg_n = pg_r.num
							}
							attach_child(parent_idx, Struct_Child_Ref{
								kind     = .Object_Ref,
								page_num = pg_n,
								obj_num  = obj_r.num,
							}, root_kids, elem_children)
						}
					}
				}
			case bool, f64, pdf.Name, pdf.Pdf_String, pdf.Array, pdf.Stream_Ref:
			}
			_ = doc
			return .None
		}

		pending := make([dynamic]Struct_Work_Item, 0, 8, context.temp_allocator)
		defer delete(pending)

		if arr, is_arr := k_obj.(pdf.Array); is_arr {
			for item in arr.items {
				process_single(doc, item, parent_idx, cur_pg, has_pg, cur_lang, depth, root_kids, elem_children, &pending, tree, visited, opts) or_return
			}
		} else {
			process_single(doc, k_obj, parent_idx, cur_pg, has_pg, cur_lang, depth, root_kids, elem_children, &pending, tree, visited, opts) or_return
		}

		// Push in reverse onto LIFO stack so DFS visits left-to-right!
		for i := len(pending) - 1; i >= 0; i -= 1 {
			append(work, pending[i])
		}
		return .None
	}

	if k_root, has_kr := pdf.dict_get(st_dict, "K"); has_kr {
		k_err := enqueue_k(doc, k_root, -1, 0, false, tree.lang, 1, max_depth, &root_kids, &elem_children, &work, &tree, &visited, opts)
		if k_err != .None {
			if len(root_kids) > 0 {
				tree.root_kids = root_kids[:]
			} else {
				delete(root_kids)
			}
			free_struct_tree(&tree, allocator)
			return {}, k_err
		}
	}

	for len(work) > 0 {
		item := pop(&work)
		if item.obj_ref.num in visited {
			tree.had_cycle = true
			if opts.fail_on_cycle {
				free_struct_tree(&tree, allocator)
				return {}, .Struct_Cycle
			}
			continue
		}
		if len(elements) >= max_nodes {
			tree.truncated = true
			if opts.fail_on_cycle {
				free_struct_tree(&tree, allocator)
				return {}, .Struct_Limit_Exceeded
			}
			break
		}
		visited[item.obj_ref.num] = {}

		e_obj, e_err := pdf.resolve_object(doc, item.obj_ref, context.temp_allocator)
		if e_err != .None {
			if e_err == .Circular_Reference {
				tree.had_cycle = true
				if opts.fail_on_cycle {
					free_struct_tree(&tree, allocator)
					return {}, .Struct_Cycle
				}
				continue
			}
			continue
		}

		ed, is_ed := e_obj.(pdf.Dict)
		if !is_ed {
			pdf.free_object(&e_obj, context.temp_allocator)
			continue
		}

		// Check if indirect object was an OBJR or MCR
		if tp, ok_tp := pdf.dict_get_name(ed, "Type"); ok_tp {
			if tp == "OBJR" {
				if obj_r, ok_o := pdf.dict_get_ref(ed, "Obj"); ok_o {
					pg_n := item.inherited_pg
					if pg_r, ok_p := pdf.dict_get_ref(ed, "Pg"); ok_p {
						pg_n = pg_r.num
					}
					cref := Struct_Child_Ref{kind = .Object_Ref, page_num = pg_n, obj_num = obj_r.num}
					if item.parent_elem_idx < 0 {
						append(&root_kids, cref)
					} else {
						append(&elem_children[item.parent_elem_idx], cref)
					}
				}
				pdf.free_object(&e_obj, context.temp_allocator)
				continue
			} else if tp == "MCR" {
				mcid_v, ok_m := pdf.dict_get_int(ed, "MCID")
				pg_n := item.inherited_pg
				pg_ok := item.has_pg
				if pg_r, ok_p := pdf.dict_get_ref(ed, "Pg"); ok_p {
					pg_n = pg_r.num
					pg_ok = true
				}
				if ok_m && pg_ok {
					cref := Struct_Child_Ref{kind = .MCID, page_num = pg_n, mcid = mcid_v}
					if item.parent_elem_idx < 0 {
						append(&root_kids, cref)
					} else {
						append(&elem_children[item.parent_elem_idx], cref)
					}
				}
				pdf.free_object(&e_obj, context.temp_allocator)
				continue
			}
		}

		raw_role := ""
		if s_nm, ok_s := pdf.dict_get_name(ed, "S"); ok_s {
			raw_role = clone_str(s_nm, allocator)
		}
		mapped_role := map_role_with_cycle_guard(raw_role, tree.role_map)

		cur_pg := item.inherited_pg
		has_pg := item.has_pg
		if pg_r, ok_pg := pdf.dict_get_ref(ed, "Pg"); ok_pg {
			cur_pg = pg_r.num
			has_pg = true
		}

		cur_lang := ""
		if ls, ok_l := pdf.dict_get_string(ed, "Lang"); ok_l {
			cur_lang = decode_pdf_text_string(ls.bytes, allocator)
		} else if len(item.inherited_lang) > 0 {
			cur_lang = clone_str(item.inherited_lang, allocator)
		}

		title := ""
		if ts, ok_t := pdf.dict_get_string(ed, "T"); ok_t {
			title = decode_pdf_text_string(ts.bytes, allocator)
		}
		alt_text := ""
		if as, ok_a := pdf.dict_get_string(ed, "Alt"); ok_a {
			alt_text = decode_pdf_text_string(as.bytes, allocator)
		}
		actual_text := ""
		if ats, ok_at := pdf.dict_get_string(ed, "ActualText"); ok_at {
			actual_text = decode_pdf_text_string(ats.bytes, allocator)
		}

		elem_idx := len(elements)
		append(&elements, Struct_Element{
			obj_num     = item.obj_ref.num,
			raw_role    = raw_role,
			role        = clone_str(mapped_role, allocator),
			title       = title,
			alt_text    = alt_text,
			actual_text = actual_text,
			lang        = cur_lang,
			page_num    = cur_pg,
			has_page    = has_pg,
		})
		append(&elem_children, make([dynamic]Struct_Child_Ref, 0, 4, context.temp_allocator))

		cref := Struct_Child_Ref{kind = .Element, elem_idx = elem_idx}
		if item.parent_elem_idx < 0 {
			append(&root_kids, cref)
		} else {
			append(&elem_children[item.parent_elem_idx], cref)
		}

		if k_child, has_kc := pdf.dict_get(ed, "K"); has_kc {
			k_err := enqueue_k(doc, k_child, elem_idx, cur_pg, has_pg, cur_lang, item.depth + 1, max_depth, &root_kids, &elem_children, &work, &tree, &visited, opts)
			if k_err != .None {
				pdf.free_object(&e_obj, context.temp_allocator)
				// Copy partial children before freeing tree cleanly
				for i := 0; i < len(elements); i += 1 {
					if len(elem_children[i]) > 0 {
						cslice := make([]Struct_Child_Ref, len(elem_children[i]), allocator)
						copy(cslice, elem_children[i][:])
						elements[i].children = cslice
					}
				}
				tree.elements = elements[:]
				tree.root_kids = root_kids[:]
				free_struct_tree(&tree, allocator)
				return {}, k_err
			}
		}
		pdf.free_object(&e_obj, context.temp_allocator)
	}

	// Materialize children slices into allocator
	for i := 0; i < len(elements); i += 1 {
		if len(elem_children[i]) > 0 {
			cslice := make([]Struct_Child_Ref, len(elem_children[i]), allocator)
			copy(cslice, elem_children[i][:])
			elements[i].children = cslice
		}
	}
	if len(elements) > 0 {
		tree.elements = elements[:]
	} else {
		delete(elements)
	}
	if len(root_kids) > 0 {
		tree.root_kids = root_kids[:]
	} else {
		delete(root_kids)
	}

	return tree, .None
}

@(private)
map_role_with_cycle_guard :: proc(role: string, role_map: []Role_Map_Entry) -> string {
	cur := role
	for step := 0; step < 16; step += 1 {
		found := false
		for rm in role_map {
			if rm.from == cur {
				cur = rm.to
				found = true
				break
			}
		}
		if !found {
			break
		}
	}
	return cur
}

free_struct_tree :: proc(tree: ^Struct_Tree, allocator := context.allocator) {
	if tree == nil {
		return
	}
	if len(tree.lang) > 0 { delete(tree.lang, allocator) }
	for rm in tree.role_map {
		if len(rm.from) > 0 { delete(rm.from, allocator) }
		if len(rm.to) > 0 { delete(rm.to, allocator) }
	}
	if len(tree.role_map) > 0 { delete(tree.role_map, allocator) }
	for &e in tree.elements {
		if len(e.raw_role) > 0 { delete(e.raw_role, allocator) }
		if len(e.role) > 0 { delete(e.role, allocator) }
		if len(e.title) > 0 { delete(e.title, allocator) }
		if len(e.alt_text) > 0 { delete(e.alt_text, allocator) }
		if len(e.actual_text) > 0 { delete(e.actual_text, allocator) }
		if len(e.lang) > 0 { delete(e.lang, allocator) }
		if len(e.children) > 0 { delete(e.children, allocator) }
	}
	if len(tree.elements) > 0 { delete(tree.elements, allocator) }
	if len(tree.root_kids) > 0 { delete(tree.root_kids, allocator) }
	tree^ = {}
}
