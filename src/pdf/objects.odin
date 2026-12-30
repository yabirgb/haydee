package haydee_pdf

@(private)
Container_Kind :: enum u8 {
	Array,
	Dict,
}

@(private)
Parse_Frame :: struct {
	kind:     Container_Kind,
	items:    [dynamic]Object,
	entries:  [dynamic]Dict_Entry,
	has_key:  bool,
	cur_key:  string,
	// Holds up to 2 pending values in a Dict or handles N G R resolution cleanly.
	vals:     [dynamic]Object,
}

// free_object releases heap memory owned by a parsed Object (no-op for primitives).
free_object :: proc(obj: ^Object, allocator := context.allocator) {
	if obj == nil {
		return
	}
	// Iterative explicit worklist to avoid deep recursion on nested structures.
	stack := make([dynamic]Object, 0, 16, allocator)
	defer delete(stack)

	append(&stack, obj^)
	obj^ = nil

	for len(stack) > 0 {
		cur := pop(&stack)
		switch v in cur {
		case bool, i64, f64, Obj_Ref:
		case Name:
			if len(string(v)) > 0 {
				delete(string(v), allocator)
			}
		case Pdf_String:
			if len(v.bytes) > 0 {
				delete(v.bytes, allocator)
			}
		case Array:
			for item in v.items {
				append(&stack, item)
			}
			if len(v.items) > 0 {
				delete(v.items, allocator)
			}
		case Dict:
			for entry in v.entries {
				if len(entry.key) > 0 {
					delete(entry.key, allocator)
				}
				append(&stack, entry.value)
			}
			if len(v.entries) > 0 {
				delete(v.entries, allocator)
			}
		case Stream_Ref:
			for entry in v.dict.entries {
				if len(entry.key) > 0 {
					delete(entry.key, allocator)
				}
				append(&stack, entry.value)
			}
			if len(v.dict.entries) > 0 {
				delete(v.dict.entries, allocator)
			}
		}
	}
}

@(private)
free_token :: proc(tok: ^Token, allocator := context.allocator) {
	switch tok.kind {
	case .Name:
		if len(tok.text) > 0 {
			delete(tok.text, allocator)
		}
	case .Keyword:
		if len(tok.text) > 0 {
			delete(tok.text, allocator)
		}
	case .String:
		if len(tok.bytes) > 0 {
			delete(tok.bytes, allocator)
		}
	case .EOF, .Int, .Real, .Bool, .Null, .Array_Start, .Array_End, .Dict_Start, .Dict_End:
	}
	tok^ = {}
}

@(private)
cleanup_frames :: proc(frames: ^[dynamic]Parse_Frame, allocator := context.allocator) {
	for i := 0; i < len(frames^); i += 1 {
		f := &frames[i]
		for j := 0; j < len(f.items); j += 1 {
			free_object(&f.items[j], allocator)
		}
		delete(f.items)
		for j := 0; j < len(f.entries); j += 1 {
			if len(f.entries[j].key) > 0 {
				delete(f.entries[j].key, allocator)
			}
			free_object(&f.entries[j].value, allocator)
		}
		delete(f.entries)
		if f.has_key && len(f.cur_key) > 0 {
			delete(f.cur_key, allocator)
		}
		for j := 0; j < len(f.vals); j += 1 {
			free_object(&f.vals[j], allocator)
		}
		delete(f.vals)
	}
	delete(frames^)
}

@(private)
flush_dict_value :: proc(f: ^Parse_Frame, allocator := context.allocator) -> Error {
	if !f.has_key {
		return .None
	}
	if len(f.vals) != 1 {
		return .Malformed_Object
	}
	append(&f.entries, Dict_Entry{key = f.cur_key, value = f.vals[0]})
	clear(&f.vals)
	f.has_key = false
	f.cur_key = ""
	return .None
}

@(private)
push_value_to_top :: proc(
	frames: ^[dynamic]Parse_Frame,
	root_vals: ^[dynamic]Object,
	val: Object,
	allocator := context.allocator,
) -> Error {
	if len(frames^) == 0 {
		append(root_vals, val)
		return .None
	}
	top := &frames[len(frames^) - 1]
	if top.kind == .Array {
		append(&top.items, val)
		return .None
	}
	// Dict frame
	if !top.has_key {
		nm, is_name := val.(Name)
		if !is_name {
			tmp := val
			free_object(&tmp, allocator)
			return .Malformed_Object
		}
		top.has_key = true
		top.cur_key = string(nm)
		return .None
	}
	append(&top.vals, val)
	if len(top.vals) > 2 {
		return .Malformed_Object
	}
	return .None
}

// parse_object iteratively parses one PDF object from `l` without recursion.
// If `allow_stream` is true and the parsed object is a Dict followed by `stream`,
// returns a `Stream_Ref` lazily without loading stream bytes.
parse_object :: proc(
	l: ^Lexer,
	max_depth: int = MAX_CONTAINER_DEPTH,
	allow_stream: bool = false,
	allocator := context.allocator,
) -> (result: Object, err: Error) {
	frames := make([dynamic]Parse_Frame, 0, 8, allocator)
	root_vals := make([dynamic]Object, 0, 3, allocator)
	defer {
		cleanup_frames(&frames, allocator)
		for i := 0; i < len(root_vals); i += 1 {
			free_object(&root_vals[i], allocator)
		}
		delete(root_vals)
	}

	for {
		// Check if top-level scalar (or container) is complete:
		// If len(frames) == 0 and len(root_vals) >= 1:
		//   If root_vals[0] is NOT a non-negative integer (cannot start `N G R`), we are done immediately!
		//   If root_vals[0] IS an integer, peek whether the next tokens could form `G R`!
		if len(frames) == 0 && len(root_vals) > 0 {
			if len(root_vals) == 1 {
				if iv, is_int := root_vals[0].(i64); !is_int || iv < 0 || iv > i64(max(u32)) {
					result = root_vals[0]
					root_vals[0] = nil
					clear(&root_vals)
					break
				}
				// Peek ahead to see if next token could be generation integer + R
				saved := l.pos
				saved_count := l.token_count
				lexer_skip_ws_and_comments(l)
				next_b, next_ok := lexer_peek_byte(l)
				if !next_ok || next_b < '0' || next_b > '9' {
					l.pos = saved
					l.token_count = saved_count
					result = root_vals[0]
					root_vals[0] = nil
					clear(&root_vals)
					break
				}
				l.pos = saved
				l.token_count = saved_count
			}
		}

		// Before consuming a token when len(frames) == 0 && len(root_vals) == 1 (a single non-neg int):
		// Only consume `G R` if it actually IS `G R`; otherwise return the single int without advancing past the next token!
		if len(frames) == 0 && len(root_vals) == 1 {
			saved := l.pos
			saved_count := l.token_count
			t2, e2 := lexer_next_token(l, allocator)
			if e2 != .None {
				free_token(&t2, allocator)
				l.pos = saved
				l.token_count = saved_count
				result = root_vals[0]
				root_vals[0] = nil
				clear(&root_vals)
				break
			}
			is_gen := t2.kind == .Int && t2.int_val >= 0 && t2.int_val <= 65535
			if is_gen {
				t3, e3 := lexer_next_token(l, allocator)
				if e3 == .None && t3.kind == .Keyword && t3.text == "R" {
					free_token(&t3, allocator)
					ref := Obj_Ref{
						num = u32(root_vals[0].(i64)),
						gen = u16(t2.int_val),
					}
					clear(&root_vals)
					result = ref
					break
				}
				free_token(&t3, allocator)
			}
			free_token(&t2, allocator)
			l.pos = saved
			l.token_count = saved_count
			result = root_vals[0]
			root_vals[0] = nil
			clear(&root_vals)
			break
		}

		tok, tok_err := lexer_next_token(l, allocator)
		if tok_err != .None {
			free_token(&tok, allocator)
			return nil, tok_err
		}

		switch tok.kind {
		case .EOF:
			return nil, .Unexpected_EOF
		case .Null:
			if len(frames) > 0 && frames[len(frames)-1].kind == .Dict && frames[len(frames)-1].has_key && len(frames[len(frames)-1].vals) >= 1 {
				return nil, .Malformed_Object
			}
			push_value_to_top(&frames, &root_vals, nil, allocator) or_return
		case .Bool:
			push_value_to_top(&frames, &root_vals, tok.bool_val, allocator) or_return
		case .Int:
			push_value_to_top(&frames, &root_vals, tok.int_val, allocator) or_return
		case .Real:
			push_value_to_top(&frames, &root_vals, tok.real_val, allocator) or_return
		case .Name:
			// Inside a Dict with a pending key and 1 pending value, seeing a new Name key flushes the previous pair!
			if len(frames) > 0 {
				top := &frames[len(frames) - 1]
				if top.kind == .Dict && top.has_key && len(top.vals) > 0 {
					flush_err := flush_dict_value(top, allocator)
					if flush_err != .None {
						free_token(&tok, allocator)
						return nil, flush_err
					}
				}
			}
			push_err := push_value_to_top(&frames, &root_vals, Name(tok.text), allocator)
			if push_err != .None {
				return nil, push_err
			}
		case .String:
			s := Pdf_String{bytes = tok.bytes, is_hex = tok.is_hex}
			push_err := push_value_to_top(&frames, &root_vals, s, allocator)
			if push_err != .None {
				return nil, push_err
			}
		case .Array_Start:
			if len(frames) >= max_depth {
				return nil, .Container_Too_Deep
			}
			if len(frames) > 0 {
				top := &frames[len(frames) - 1]
				if top.kind == .Dict && (!top.has_key || len(top.vals) > 0) {
					return nil, .Malformed_Object
				}
			}
			append(&frames, Parse_Frame{
				kind  = .Array,
				items = make([dynamic]Object, 0, 8, allocator),
			})
		case .Array_End:
			if len(frames) == 0 || frames[len(frames) - 1].kind != .Array {
				return nil, .Malformed_Object
			}
			f := pop(&frames)
			arr_slice := f.items[:]
			if len(arr_slice) == 0 {
				delete(f.items)
				arr_slice = nil
			}
			arr := Array{items = arr_slice}
			if len(frames) == 0 {
				result = arr
				break
			}
			push_value_to_top(&frames, &root_vals, arr, allocator) or_return
		case .Dict_Start:
			if len(frames) >= max_depth {
				return nil, .Container_Too_Deep
			}
			if len(frames) > 0 {
				top := &frames[len(frames) - 1]
				if top.kind == .Dict && (!top.has_key || len(top.vals) > 0) {
					return nil, .Malformed_Object
				}
			}
			append(&frames, Parse_Frame{
				kind    = .Dict,
				entries = make([dynamic]Dict_Entry, 0, 8, allocator),
				vals    = make([dynamic]Object, 0, 2, allocator),
			})
		case .Dict_End:
			if len(frames) == 0 || frames[len(frames) - 1].kind != .Dict {
				return nil, .Malformed_Object
			}
			f := pop(&frames)
			flush_err := flush_dict_value(&f, allocator)
			if flush_err != .None {
				// Restore frame temporarily so defer cleanup_frames frees it
				append(&frames, f)
				return nil, flush_err
			}
			delete(f.vals)
			dict_slice := f.entries[:]
			if len(dict_slice) == 0 {
				delete(f.entries)
				dict_slice = nil
			}
			d := Dict{entries = dict_slice}
			if len(frames) == 0 {
				if allow_stream {
					// Check if `stream` keyword follows without loading stream payload!
					stm, has_stm, stm_err := try_parse_stream_header(l, d)
					if stm_err != .None {
						tmp := Object(d)
						free_object(&tmp, allocator)
						return nil, stm_err
					}
					if has_stm {
						result = stm
						break
					}
				}
				result = d
				break
			}
			push_value_to_top(&frames, &root_vals, d, allocator) or_return
		case .Keyword:
			if tok.text == "R" {
				free_token(&tok, allocator)
				if len(frames) == 0 {
					return nil, .Malformed_Object
				}
				top := &frames[len(frames) - 1]
				if top.kind == .Array {
					if len(top.items) < 2 {
						return nil, .Malformed_Object
					}
					gen_obj := top.items[len(top.items) - 1]
					num_obj := top.items[len(top.items) - 2]
					gen_i, g_ok := gen_obj.(i64)
					num_i, n_ok := num_obj.(i64)
					if !g_ok || !n_ok || num_i < 0 || num_i > i64(max(u32)) || gen_i < 0 || gen_i > 65535 {
						return nil, .Malformed_Object
					}
					resize(&top.items, len(top.items) - 2)
					append(&top.items, Obj_Ref{num = u32(num_i), gen = u16(gen_i)})
					continue
				} else {
					// Dict value `N G R`
					if !top.has_key || len(top.vals) != 2 {
						return nil, .Malformed_Object
					}
					num_i, n_ok := top.vals[0].(i64)
					gen_i, g_ok := top.vals[1].(i64)
					if !n_ok || !g_ok || num_i < 0 || num_i > i64(max(u32)) || gen_i < 0 || gen_i > 65535 {
						return nil, .Malformed_Object
					}
					clear(&top.vals)
					append(&top.vals, Obj_Ref{num = u32(num_i), gen = u16(gen_i)})
					continue
				}
			}
			free_token(&tok, allocator)
			return nil, .Malformed_Object
		}

		// Exit loop when we assigned `result` on Array_End or Dict_End at depth 0
		if len(frames) == 0 && len(root_vals) == 0 && result != nil {
			break
		}
		if _, is_dict := result.(Dict); len(frames) == 0 && is_dict {
			break
		}
		if _, is_arr := result.(Array); len(frames) == 0 && is_arr {
			break
		}
		if _, is_stm := result.(Stream_Ref); len(frames) == 0 && is_stm {
			break
		}
	}

	return result, .None
}

// try_parse_stream_header checks whether the next token after a top-level dict is `stream`.
// Per ISO 32000-1 §7.3.8.1, `stream` MUST be followed by CRLF (\r\n) or LF (\n), NOT bare CR (\r).
@(private)
try_parse_stream_header :: proc(l: ^Lexer, d: Dict) -> (stm: Stream_Ref, is_stream: bool, err: Error) {
	saved := l.pos
	lexer_skip_ws_and_comments(l)
	if l.pos + 6 > l.limit {
		l.pos = saved
		return {}, false, .None
	}

	keyword: [6]u8
	for i := 0; i < 6; i += 1 {
		b, ok := lexer_peek_byte_at(l, l.pos + i64(i))
		if !ok {
			l.pos = saved
			return {}, false, .None
		}
		keyword[i] = b
	}
	if string(keyword[:]) != "stream" {
		l.pos = saved
		return {}, false, .None
	}

	// Ensure `stream` is followed by CRLF or LF (ISO 32000-1 §7.3.8.1).
	after := l.pos + 6
	b_eol, ok_eol := lexer_peek_byte_at(l, after)
	if !ok_eol {
		return {}, true, .Invalid_Stream
	}
	data_off: i64
	if b_eol == '\n' {
		data_off = after + 1
	} else if b_eol == '\r' {
		b_lf, ok_lf := lexer_peek_byte_at(l, after + 1)
		if !ok_lf || b_lf != '\n' {
			return {}, true, .Invalid_Stream
		}
		data_off = after + 2
	} else {
		// Not the `stream` keyword (e.g. `streamfoo`) or invalid EOL
		if is_pdf_regular(b_eol) {
			l.pos = saved
			return {}, false, .None
		}
		return {}, true, .Invalid_Stream
	}

	l.pos = data_off
	stm = Stream_Ref{
		dict        = d,
		data_offset = data_off,
	}
	if len_val, has_len := dict_get(d, "Length"); has_len {
		switch lv in len_val {
		case i64:
			stm.has_length = true
			stm.length_val = lv
		case Obj_Ref:
			stm.has_length = true
			stm.length_is_ref = true
			stm.length_ref = lv
		case bool, f64, Name, Pdf_String, Array, Dict, Stream_Ref:
			return {}, true, .Invalid_Stream
		}
	}
	return stm, true, .None
}

// parse_indirect_object_at parses `num gen obj <object>` at `offset` lazily without loading streams.
parse_indirect_object_at :: proc(
	src: ^Source,
	offset: i64,
	expected_num: u32,
	expected_gen: u16,
	max_depth: int = MAX_CONTAINER_DEPTH,
	max_tokens: int = 1_000_000,
	allocator := context.allocator,
) -> (obj: Object, err: Error) {
	if offset < 0 || offset >= src.size {
		return nil, .Invalid_XRef
	}
	l := lexer_init(src, offset, src.size, max_tokens)

	t_num, e1 := lexer_next_token(&l, allocator)
	if e1 != .None {
		free_token(&t_num, allocator)
		return nil, e1
	}
	if t_num.kind != .Int || t_num.int_val != i64(expected_num) {
		free_token(&t_num, allocator)
		return nil, .Malformed_Object
	}

	t_gen, e2 := lexer_next_token(&l, allocator)
	if e2 != .None {
		free_token(&t_gen, allocator)
		return nil, e2
	}
	if t_gen.kind != .Int || t_gen.int_val != i64(expected_gen) {
		free_token(&t_gen, allocator)
		return nil, .Malformed_Object
	}

	t_obj, e3 := lexer_next_token(&l, allocator)
	if e3 != .None {
		free_token(&t_obj, allocator)
		return nil, e3
	}
	is_obj_kw := t_obj.kind == .Keyword && t_obj.text == "obj"
	free_token(&t_obj, allocator)
	if !is_obj_kw {
		return nil, .Malformed_Object
	}

	return parse_object(&l, max_depth, true, allocator)
}
