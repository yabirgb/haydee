package haydee_font

import "base:runtime"
import "core:mem"
import "core:strings"
import common "../common"
import pdf "../pdf"
import codec "../codec"

// -----------------------------------------------------------------------------
// Stream Decoding (`../pdf` + `../codec` Pipeline Fallback)
// -----------------------------------------------------------------------------

@(private, require_results)
_decode_pdf_stream :: proc(
	doc: ^pdf.Document,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	max_output_bytes: i64,
	allocator: runtime.Allocator,
) -> ([]u8, Font_Error) {
	out, perr := pdf.read_stream_decoded(doc, stm, owner, max_output_bytes, allocator)
	if perr == .None {
		return out, .None
	}
	if perr != .Unsupported_Filter {
		return nil, .Out_Of_Budget if perr == .Budget_Exceeded else .Truncated_Data
	}

	// Fallback through `../codec` for LZWDecode / RunLengthDecode / predictor pipelines
	raw, rerr := pdf.read_stream_raw(doc, stm, owner, allocator)
	if rerr != .None {
		return nil, .Truncated_Data
	}
	defer if len(raw) > 0 {
		delete(raw, allocator)
	}

	specs, ok_spec := _build_codec_specs(doc, stm.dict, allocator)
	defer delete(specs)
	if !ok_spec || len(specs) == 0 {
		return nil, .Unsupported_Format
	}

	cap_int := int(min(max_output_bytes, i64(max(int))))
	decoded, cerr := codec.decode_pipeline(specs[:], raw, cap_int, allocator)
	if cerr != .None {
		return nil, .Out_Of_Budget if cerr == .Output_Budget_Exceeded else .Truncated_Data
	}
	return decoded, .None
}

@(private)
_build_codec_specs :: proc(
	doc: ^pdf.Document,
	dict: pdf.Dict,
	allocator: runtime.Allocator,
) -> (specs: [dynamic]codec.Filter_Spec, ok: bool) {
	specs = make([dynamic]codec.Filter_Spec, allocator)
	f_obj, has_f := pdf.dict_get(dict, "Filter")
	if !has_f {
		return specs, false
	}

	f_owned: pdf.Object
	f_is_owned := false
	if ref, is_ref := f_obj.(pdf.Obj_Ref); is_ref {
		res, rerr := pdf.resolve_object(doc, ref, allocator)
		if rerr != .None {
			return specs, false
		}
		f_owned = res
		f_is_owned = true
		f_obj = res
	}
	defer if f_is_owned {
		pdf.free_object(&f_owned, allocator)
	}

	p_obj, has_p := pdf.dict_get(dict, "DecodeParms")
	p_owned: pdf.Object
	p_is_owned := false
	if has_p {
		if pref, is_ref := p_obj.(pdf.Obj_Ref); is_ref {
			if res, rerr := pdf.resolve_object(doc, pref, allocator); rerr == .None {
				p_owned = res
				p_is_owned = true
				p_obj = res
			}
		}
	}
	defer if p_is_owned {
		pdf.free_object(&p_owned, allocator)
	}

	#partial switch fv in f_obj {
	case pdf.Name:
		parms_dict := pdf.Dict{}
		if has_p {
			if pd, is_d := p_obj.(pdf.Dict); is_d {
				parms_dict = pd
			}
		}
		spec, sok := _make_single_codec_spec(doc, string(fv), parms_dict, allocator)
		if !sok { return specs, false }
		_, _ = append(&specs, spec)
		return specs, true
	case pdf.Array:
		p_arr, has_pa := p_obj.(pdf.Array)
		for item, idx in fv.items {
			fname, has_fn := _obj_resolve_name(doc, item, allocator)
			if !has_fn { return specs, false }
			parms_dict := pdf.Dict{}
			pd_owned: pdf.Object
			has_pd_owned := false
			if has_pa && idx < len(p_arr.items) {
				if pd, owned, is_d := _obj_resolve_dict(doc, p_arr.items[idx], allocator); is_d {
					parms_dict = pd
					pd_owned = owned
					has_pd_owned = owned != nil
				}
			}
			spec, sok := _make_single_codec_spec(doc, fname, parms_dict, allocator)
			if has_pd_owned {
				pdf.free_object(&pd_owned, allocator)
			}
			if !sok { return specs, false }
			_, _ = append(&specs, spec)
		}
		return specs, len(specs) > 0
	}
	return specs, false
}

@(private, require_results)
_make_single_codec_spec :: proc(
	doc: ^pdf.Document,
	name: string,
	parms: pdf.Dict,
	allocator: runtime.Allocator,
) -> (spec: codec.Filter_Spec, ok: bool) {
	spec = codec.Filter_Spec{
		params           = codec.DEFAULT_DECODE_PARAMS,
		max_output_bytes = -1,
	}
	pred := codec.DEFAULT_PREDICTOR_PARAMS
	if v, has := _dict_resolve_int(doc, parms, "Predictor", allocator); has { pred.predictor = int(v) }
	if v, has := _dict_resolve_int(doc, parms, "Colors", allocator); has { pred.colors = int(v) }
	if v, has := _dict_resolve_int(doc, parms, "BitsPerComponent", allocator); has { pred.bits_per_component = int(v) }
	if v, has := _dict_resolve_int(doc, parms, "Columns", allocator); has { pred.columns = int(v) }

	switch name {
	case "FlateDecode", "Fl":
		spec.kind = .FlateDecode
		spec.params.flate.predictor = pred
	case "LZWDecode", "LZW":
		spec.kind = .LZWDecode
		if ec, has := _dict_resolve_int(doc, parms, "EarlyChange", allocator); has {
			spec.params.lzw.early_change = int(ec)
		}
		spec.params.lzw.predictor = pred
	case "RunLengthDecode", "RL":
		spec.kind = .RunLengthDecode
	case "ASCIIHexDecode", "AHx":
		spec.kind = .ASCIIHexDecode
	case "ASCII85Decode", "A85":
		spec.kind = .ASCII85Decode
	case:
		return {}, false
	}
	return spec, true
}

// -----------------------------------------------------------------------------
// Bounded PDF Dict / Object Helpers & Arena Cloning for Type3
// -----------------------------------------------------------------------------

@(private)
_free_if_owned :: proc(obj: ^pdf.Object, allocator: runtime.Allocator) {
	if obj != nil {
		pdf.free_object(obj, allocator)
	}
}

@(private, require_results)
_dict_resolve_name :: proc(doc: ^pdf.Document, d: pdf.Dict, key: string, allocator: runtime.Allocator) -> (string, bool) {
	obj, ok := pdf.dict_get(d, key)
	if !ok { return "", false }
	return _obj_resolve_name(doc, obj, allocator)
}

@(private, require_results)
_obj_resolve_name :: proc(doc: ^pdf.Document, obj: pdf.Object, allocator: runtime.Allocator) -> (string, bool) {
	#partial switch v in obj {
	case pdf.Name:
		return string(v), true
	case pdf.Obj_Ref:
		res, rerr := pdf.resolve_object(doc, v, allocator)
		if rerr != .None { return "", false }
		out := ""
		ok := false
		if nm, is_nm := res.(pdf.Name); is_nm {
			if cloned, cerr := strings.clone(string(nm), context.temp_allocator); cerr == nil {
				out = cloned
				ok = true
			}
		}
		tmp := res
		pdf.free_object(&tmp, allocator)
		return out, ok
	}
	return "", false
}

@(private, require_results)
_dict_resolve_int :: proc(doc: ^pdf.Document, d: pdf.Dict, key: string, allocator: runtime.Allocator) -> (i64, bool) {
	obj, ok := pdf.dict_get(d, key)
	if !ok { return 0, false }
	return _obj_resolve_int(doc, obj, allocator)
}

@(private, require_results)
_obj_resolve_int :: proc(doc: ^pdf.Document, obj: pdf.Object, allocator: runtime.Allocator) -> (i64, bool) {
	#partial switch v in obj {
	case i64:
		return v, true
	case pdf.Obj_Ref:
		res, rerr := pdf.resolve_object(doc, v, allocator)
		if rerr != .None { return 0, false }
		defer {
			tmp := res
			pdf.free_object(&tmp, allocator)
		}
		if iv, is_i := res.(i64); is_i {
			return iv, true
		}
	}
	return 0, false
}

@(private, require_results)
_dict_resolve_number :: proc(doc: ^pdf.Document, d: pdf.Dict, key: string, allocator: runtime.Allocator) -> (f64, bool) {
	obj, ok := pdf.dict_get(d, key)
	if !ok { return 0, false }
	return _obj_resolve_number(doc, obj, allocator)
}

@(private, require_results)
_obj_resolve_number :: proc(doc: ^pdf.Document, obj: pdf.Object, allocator: runtime.Allocator) -> (f64, bool) {
	#partial switch v in obj {
	case i64: return f64(v), true
	case f64: return v, true
	case pdf.Obj_Ref:
		res, rerr := pdf.resolve_object(doc, v, allocator)
		if rerr != .None { return 0, false }
		defer {
			tmp := res
			pdf.free_object(&tmp, allocator)
		}
		#partial switch rv in res {
		case i64: return f64(rv), true
		case f64: return rv, true
		}
	}
	return 0, false
}

@(private, require_results)
_dict_resolve_string :: proc(doc: ^pdf.Document, d: pdf.Dict, key: string, allocator: runtime.Allocator) -> (string, bool) {
	obj, ok := pdf.dict_get(d, key)
	if !ok { return "", false }
	#partial switch v in obj {
	case pdf.Pdf_String:
		return strings.clone(string(v.bytes), allocator), true
	case pdf.Obj_Ref:
		res, rerr := pdf.resolve_object(doc, v, allocator)
		if rerr != .None { return "", false }
		defer {
			tmp := res
			pdf.free_object(&tmp, allocator)
		}
		if ps, is_ps := res.(pdf.Pdf_String); is_ps {
			return strings.clone(string(ps.bytes), allocator), true
		}
	}
	return "", false
}

@(private, require_results)
_dict_resolve_dict :: proc(
	doc: ^pdf.Document,
	d: pdf.Dict,
	key: string,
	allocator: runtime.Allocator,
) -> (res_dict: pdf.Dict, owned: pdf.Object, ok: bool) {
	obj, found := pdf.dict_get(d, key)
	if !found { return {}, nil, false }
	return _obj_resolve_dict(doc, obj, allocator)
}

@(private, require_results)
_obj_resolve_dict :: proc(
	doc: ^pdf.Document,
	obj: pdf.Object,
	allocator: runtime.Allocator,
) -> (res_dict: pdf.Dict, owned: pdf.Object, ok: bool) {
	#partial switch v in obj {
	case pdf.Dict:
		return v, nil, true
	case pdf.Obj_Ref:
		res, rerr := pdf.resolve_object(doc, v, allocator)
		if rerr != .None { return {}, nil, false }
		if dd, is_d := res.(pdf.Dict); is_d {
			return dd, res, true
		}
		tmp := res
		pdf.free_object(&tmp, allocator)
	}
	return {}, nil, false
}

@(private, require_results)
_dict_resolve_array :: proc(
	doc: ^pdf.Document,
	d: pdf.Dict,
	key: string,
	allocator: runtime.Allocator,
) -> (res_arr: pdf.Array, owned: pdf.Object, ok: bool) {
	obj, found := pdf.dict_get(d, key)
	if !found { return {}, nil, false }
	return _obj_resolve_array(doc, obj, allocator)
}

@(private, require_results)
_obj_resolve_array :: proc(
	doc: ^pdf.Document,
	obj: pdf.Object,
	allocator: runtime.Allocator,
) -> (res_arr: pdf.Array, owned: pdf.Object, ok: bool) {
	#partial switch v in obj {
	case pdf.Array:
		return v, nil, true
	case pdf.Obj_Ref:
		res, rerr := pdf.resolve_object(doc, v, allocator)
		if rerr != .None { return {}, nil, false }
		if aa, is_a := res.(pdf.Array); is_a {
			return aa, res, true
		}
		tmp := res
		pdf.free_object(&tmp, allocator)
	}
	return {}, nil, false
}

@(private, require_results)
_dict_resolve_stream :: proc(
	doc: ^pdf.Document,
	d: pdf.Dict,
	key: string,
	default_owner: pdf.Obj_Ref,
	allocator: runtime.Allocator,
) -> (stm: pdf.Stream_Ref, owned: pdf.Object, owner: pdf.Obj_Ref, ok: bool) {
	obj, found := pdf.dict_get(d, key)
	if !found { return {}, nil, {}, false }
	#partial switch v in obj {
	case pdf.Stream_Ref:
		return v, nil, default_owner, true
	case pdf.Obj_Ref:
		res, rerr := pdf.resolve_object(doc, v, allocator)
		if rerr != .None { return {}, nil, {}, false }
		if st, is_s := res.(pdf.Stream_Ref); is_s {
			return st, res, v, true
		}
		tmp := res
		pdf.free_object(&tmp, allocator)
	}
	return {}, nil, {}, false
}

@(private, require_results)
_clone_dict_to_arena :: proc(arena: ^common.Bounded_Arena, d: pdf.Dict, depth: int) -> (out: pdf.Dict, ok: bool) {
	if depth >= MAX_PDF_CLONE_DEPTH {
		return {}, false
	}
	if len(d.entries) == 0 {
		return pdf.Dict{}, true
	}
	entries, aerr := common.arena_make_slice(arena, []pdf.Dict_Entry, len(d.entries))
	if aerr != nil {
		return {}, false
	}
	for e, i in d.entries {
		k, kerr := common.arena_clone_string(arena, e.key)
		if kerr != nil { return {}, false }
		v, vok := _clone_obj_to_arena(arena, e.value, depth + 1)
		if !vok { return {}, false }
		entries[i] = pdf.Dict_Entry{key = k, value = v}
	}
	return pdf.Dict{entries = entries}, true
}

@(private, require_results)
_clone_stream_ref_to_arena :: proc(arena: ^common.Bounded_Arena, s: pdf.Stream_Ref, depth: int) -> (out: pdf.Stream_Ref, ok: bool) {
	d, dok := _clone_dict_to_arena(arena, s.dict, depth)
	if !dok {
		return {}, false
	}
	out = s
	out.dict = d
	return out, true
}

@(private, require_results)
_clone_obj_to_arena :: proc(arena: ^common.Bounded_Arena, obj: pdf.Object, depth: int) -> (out: pdf.Object, ok: bool) {
	if depth >= MAX_PDF_CLONE_DEPTH {
		return nil, false
	}
	switch v in obj {
	case bool, i64, f64, pdf.Obj_Ref:
		return v, true
	case pdf.Name:
		s, err := common.arena_clone_string(arena, string(v))
		if err != nil { return nil, false }
		return pdf.Name(s), true
	case pdf.Pdf_String:
		if len(v.bytes) == 0 {
			return pdf.Pdf_String{is_hex = v.is_hex}, true
		}
		buf, aerr := common.arena_make_slice(arena, []u8, len(v.bytes))
		if aerr != nil { return nil, false }
		mem.copy(raw_data(buf), raw_data(v.bytes), len(v.bytes))
		return pdf.Pdf_String{bytes = buf, is_hex = v.is_hex}, true
	case pdf.Array:
		if len(v.items) == 0 {
			return pdf.Array{}, true
		}
		items, aerr := common.arena_make_slice(arena, []pdf.Object, len(v.items))
		if aerr != nil { return nil, false }
		for it, i in v.items {
			cloned_it, cok := _clone_obj_to_arena(arena, it, depth + 1)
			if !cok { return nil, false }
			items[i] = cloned_it
		}
		return pdf.Array{items = items}, true
	case pdf.Dict:
		d, dok := _clone_dict_to_arena(arena, v, depth + 1)
		if !dok { return nil, false }
		return d, true
	case pdf.Stream_Ref:
		st, sok := _clone_stream_ref_to_arena(arena, v, depth + 1)
		if !sok { return nil, false }
		return st, true
	}
	return nil, true
}
