package haydee_engine

import "core:math"
import "core:mem"
import codec "../codec"
import gfx "../gfx"
import pdf "../pdf"
import ps4 "../ps4"
import raster "../raster"

MAX_FUNCTION_DEPTH     :: 256
MAX_FUNCTION_SAMPLES   :: 16_777_216
MAX_FUNCTION_OUTPUTS   :: 256
MAX_STITCH_FUNCTIONS   :: 16_384
MAX_FUNCTION_DAG_NODES :: 16_384

Pdf_Function_Kind :: enum u8 {
	Sampled     = 0,
	Exponential = 2,
	Stitching   = 3,
	PostScript  = 4,
}

Pdf_Function :: struct {
	kind:            Pdf_Function_Kind,
	num_inputs:      int,
	num_outputs:     int,
	domain:          []f64,
	has_range:       bool,
	range:           []f64,

	// Type 0 (Sampled)
	size:            []int,
	bits_per_sample: int,
	order:           int,
	encode:          []f64,
	decode:          []f64,
	samples:         []f64,

	// Type 2 (Exponential)
	c0:              []f64,
	c1:              []f64,
	exponent:        f64,

	// Type 3 (Stitching)
	sub_funcs:       []^Pdf_Function,
	bounds:          []f64,
	stitch_encode:   []f64,

	// Type 4 (PostScript)
	ps_compiled:     ps4.Compiled_Function,
	ps_scratch:      ps4.Eval_Scratch,
	has_ps:          bool,

	ref_count:       int,
	allocator:       mem.Allocator,
}

Function_Error :: enum u8 {
	None = 0,
	Invalid_Function,
	Cycle_Or_Too_Deep,
	Unsupported_Type,
	Budget_Exceeded,
	Compile_Failed,
	Out_Of_Memory,
}

release_pdf_function_ref :: proc(fn: ^Pdf_Function) {
	if fn == nil {
		return
	}
	if fn.ref_count > 1 {
		fn.ref_count -= 1
		return
	}
	alloc := fn.allocator
	pdf_function_destroy(fn)
	free(fn, alloc)
}

pdf_function_destroy :: proc(fn: ^Pdf_Function) {
	if fn == nil {
		return
	}
	alloc := fn.allocator
	delete(fn.domain, alloc)
	delete(fn.range, alloc)
	delete(fn.size, alloc)
	delete(fn.encode, alloc)
	delete(fn.decode, alloc)
	delete(fn.samples, alloc)
	delete(fn.c0, alloc)
	delete(fn.c1, alloc)
	for sub in fn.sub_funcs {
		if sub != nil {
			release_pdf_function_ref(sub)
		}
	}
	delete(fn.sub_funcs, alloc)
	delete(fn.bounds, alloc)
	delete(fn.stitch_encode, alloc)
	if fn.has_ps {
		ps4.eval_scratch_destroy(&fn.ps_scratch, alloc)
		ps4.destroy(&fn.ps_compiled, alloc)
	}
	fn^ = {}
}

@(private)
parse_f64_array :: proc(doc: ^pdf.Document, obj: pdf.Object, max_len: int, alloc: mem.Allocator) -> (out: []f64, ok: bool) {
	resolved := obj
	need_free := false
	if r, is_ref := obj.(pdf.Obj_Ref); is_ref {
		ro, err := pdf.resolve_object(doc, r, context.temp_allocator)
		if err != .None {
			return nil, false
		}
		resolved = ro
		need_free = true
	}
	defer if need_free {
		pdf.free_object(&resolved, context.temp_allocator)
	}

	arr, is_arr := resolved.(pdf.Array)
	if !is_arr || len(arr.items) > max_len {
		return nil, false
	}
	res, aerr := make([]f64, len(arr.items), alloc)
	if aerr != nil {
		return nil, false
	}
	for item, i in arr.items {
		val, is_num := pdf.obj_as_f64(item)
		if !is_num || !gfx.is_finite_f64(val) {
			delete(res, alloc)
			return nil, false
		}
		res[i] = val
	}
	return res, true
}

@(private)
parse_int_array :: proc(doc: ^pdf.Document, obj: pdf.Object, max_len: int, alloc: mem.Allocator) -> (out: []int, ok: bool) {
	resolved := obj
	need_free := false
	if r, is_ref := obj.(pdf.Obj_Ref); is_ref {
		ro, err := pdf.resolve_object(doc, r, context.temp_allocator)
		if err != .None {
			return nil, false
		}
		resolved = ro
		need_free = true
	}
	defer if need_free {
		pdf.free_object(&resolved, context.temp_allocator)
	}

	arr, is_arr := resolved.(pdf.Array)
	if !is_arr || len(arr.items) > max_len {
		return nil, false
	}
	res, aerr := make([]int, len(arr.items), alloc)
	if aerr != nil {
		return nil, false
	}
	for item, i in arr.items {
		val, is_int := pdf.obj_as_int(item)
		if !is_int || val < 0 || val > i64(max(i32)) {
			delete(res, alloc)
			return nil, false
		}
		res[i] = int(val)
	}
	return res, true
}

@(private)
ref_in_list :: proc "contextless" (list: []pdf.Obj_Ref, ref: pdf.Obj_Ref) -> bool {
	for r in list {
		if r.num == ref.num && r.gen == ref.gen {
			return true
		}
	}
	return false
}

cleanup_codec_filter_specs :: proc(specs: []codec.Filter_Spec, alloc: mem.Allocator) {
	for &sp in specs {
		if sp.kind == .JBIG2Decode && len(sp.params.jbig2.globals) > 0 {
			delete(sp.params.jbig2.globals, alloc)
			sp.params.jbig2.globals = nil
		}
	}
}

// decode_pdf_stream_via_codec reads raw stream bytes (decrypted if needed) and runs
// codec.decode_pipeline with an explicit max_output_bytes cap.
decode_pdf_stream_via_codec :: proc(
	doc: ^pdf.Document,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	max_output_bytes: int,
	allocator := context.allocator,
	allow_jbig2_globals := true,
) -> ([]u8, bool) {
	if max_output_bytes < 0 {
		return nil, false
	}
	// Read compressed stream on heap when large (> 256 KB) or always via context.allocator
	// so defer delete actually releases RSS instead of leaking into a bump temp_allocator.
	raw_alloc := context.allocator
	raw, rerr := pdf.read_stream_raw(doc, stm, owner, raw_alloc)
	if rerr != .None {
		return nil, false
	}
	defer if len(raw) > 0 {
		delete(raw, raw_alloc)
	}

	specs, ok_specs := build_codec_filters_from_dict(doc, stm.dict, context.temp_allocator, allow_jbig2_globals, owner)
	if !ok_specs {
		return nil, false
	}
	defer {
		cleanup_codec_filter_specs(specs, context.temp_allocator)
		delete(specs, context.temp_allocator)
	}

	out, cerr := codec.decode_pipeline(specs, raw, max_output_bytes, allocator)
	if cerr != .None {
		return nil, false
	}
	return out, true
}

@(private)
parse_predictor_from_dict :: proc(doc: ^pdf.Document, d: pdf.Dict) -> codec.Predictor_Params {
	p := codec.DEFAULT_PREDICTOR_PARAMS
	if obj, has := pdf.dict_get(d, "Predictor"); has {
		if v, ok := pdf.obj_as_int(obj); ok {
			p.predictor = int(v)
		}
	}
	if obj, has := pdf.dict_get(d, "Colors"); has {
		if v, ok := pdf.obj_as_int(obj); ok && v >= 1 {
			p.colors = int(v)
		}
	}
	if obj, has := pdf.dict_get(d, "BitsPerComponent"); has {
		if v, ok := pdf.obj_as_int(obj); ok && v >= 1 {
			p.bits_per_component = int(v)
		}
	}
	if obj, has := pdf.dict_get(d, "Columns"); has {
		if v, ok := pdf.obj_as_int(obj); ok && v >= 1 {
			p.columns = int(v)
		}
	}
	_ = doc
	return p
}

@(private)
filter_name_to_kind :: proc(name: string) -> (codec.Filter_Kind, bool) {
	switch name {
	case "ASCIIHexDecode", "AHx":  return .ASCIIHexDecode, true
	case "ASCII85Decode", "A85":   return .ASCII85Decode, true
	case "RunLengthDecode", "RL":  return .RunLengthDecode, true
	case "LZWDecode", "LZW":       return .LZWDecode, true
	case "FlateDecode", "Fl":      return .FlateDecode, true
	case "CCITTFaxDecode", "CCF":  return .CCITTFaxDecode, true
	case "DCTDecode", "DCT":       return .DCTDecode, true
	case "JBIG2Decode":            return .JBIG2Decode, true
	case "JPXDecode":              return .JPXDecode, true
	}
	return .FlateDecode, false
}

@(private)
parse_single_filter_spec :: proc(
	doc: ^pdf.Document,
	name: string,
	parms_obj: pdf.Object,
	has_parms: bool,
	allow_jbig2_globals := true,
	owner_ref := pdf.Obj_Ref{},
) -> (spec: codec.Filter_Spec, ok: bool) {
	kind := filter_name_to_kind(name) or_return
	spec = codec.Filter_Spec{
		kind             = kind,
		params           = codec.DEFAULT_DECODE_PARAMS,
		max_output_bytes = -1,
	}
	spec.params.allow_missing_eod = true
	spec.params.flate.ignore_checksum = true

	pdict: pdf.Dict
	got_dict := false
	resolved_parms: pdf.Object
	need_free_parms := false
	if has_parms {
		if d, is_d := parms_obj.(pdf.Dict); is_d {
			pdict = d
			got_dict = true
		} else if ref, is_r := parms_obj.(pdf.Obj_Ref); is_r {
			ro, rerr := pdf.resolve_object(doc, ref, context.temp_allocator)
			if rerr == .None {
				resolved_parms = ro
				need_free_parms = true
				if d2, is_d2 := ro.(pdf.Dict); is_d2 {
					pdict = d2
					got_dict = true
				}
			}
		}
	}
	defer if need_free_parms {
		pdf.free_object(&resolved_parms, context.temp_allocator)
	}

	if !got_dict {
		return spec, true
	}

	switch kind {
	case .FlateDecode:
		spec.params.flate.predictor = parse_predictor_from_dict(doc, pdict)
	case .LZWDecode:
		spec.params.lzw.predictor = parse_predictor_from_dict(doc, pdict)
		if ec, ok_ec := pdf.dict_get_int(pdict, "EarlyChange"); ok_ec {
			spec.params.lzw.early_change = int(ec)
		}
	case .CCITTFaxDecode:
		if k, ok_k := pdf.dict_get_int(pdict, "K"); ok_k {
			spec.params.ccitt.k = int(k)
		}
		if v, ok_v := pdf.dict_get_bool(pdict, "EndOfLine"); ok_v {
			spec.params.ccitt.end_of_line = v
		}
		if v, ok_v := pdf.dict_get_bool(pdict, "EncodedByteAlign"); ok_v {
			spec.params.ccitt.encoded_byte_align = v
		}
		if v, ok_v := pdf.dict_get_int(pdict, "Columns"); ok_v {
			spec.params.ccitt.columns = int(v)
		}
		if v, ok_v := pdf.dict_get_int(pdict, "Rows"); ok_v {
			spec.params.ccitt.rows = int(v)
		}
		if v, ok_v := pdf.dict_get_bool(pdict, "EndOfBlock"); ok_v {
			spec.params.ccitt.end_of_block = v
		}
		if v, ok_v := pdf.dict_get_bool(pdict, "BlackIs1"); ok_v {
			spec.params.ccitt.black_is_1 = v
		}
		if v, ok_v := pdf.dict_get_int(pdict, "DamagedRowsBeforeError"); ok_v {
			spec.params.ccitt.damaged_rows_before_error = int(v)
		}
	case .DCTDecode:
		if ct, ok_ct := pdf.dict_get_int(pdict, "ColorTransform"); ok_ct {
			spec.params.dct.color_transform = int(ct)
		}
	case .JBIG2Decode:
		if allow_jbig2_globals {
			if gobj, has_g := pdf.dict_get(pdict, "JBIG2Globals"); has_g {
				if gref, is_r := gobj.(pdf.Obj_Ref); is_r && !(gref.num == owner_ref.num && gref.gen == owner_ref.gen) {
					go, gerr := pdf.resolve_object(doc, gref, context.temp_allocator)
					if gerr == .None {
						defer pdf.free_object(&go, context.temp_allocator)
						if gstm, is_s := go.(pdf.Stream_Ref); is_s {
							gbytes, ok_g := decode_pdf_stream_via_codec(doc, gstm, gref, 16 * 1024 * 1024, context.temp_allocator, allow_jbig2_globals = false)
							if ok_g {
								spec.params.jbig2.globals = gbytes
							}
						}
					}
				}
			}
		}
	case .ASCIIHexDecode, .ASCII85Decode, .RunLengthDecode, .JPXDecode:
	}

	return spec, true
}

build_codec_filters_from_dict :: proc(
	doc: ^pdf.Document,
	d: pdf.Dict,
	alloc: mem.Allocator,
	allow_jbig2_globals := true,
	owner_ref := pdf.Obj_Ref{},
) -> (specs: []codec.Filter_Spec, ok: bool) {
	f_obj, has_f := pdf.dict_get(d, "Filter")
	if !has_f {
		return nil, true
	}
	need_free_f := false
	if r, is_r := f_obj.(pdf.Obj_Ref); is_r {
		ro, rerr := pdf.resolve_object(doc, r, context.temp_allocator)
		if rerr != .None {
			return nil, false
		}
		f_obj = ro
		need_free_f = true
	}
	defer if need_free_f {
		pdf.free_object(&f_obj, context.temp_allocator)
	}

	dp_obj, has_dp := pdf.dict_get(d, "DecodeParms")
	need_free_dp := false
	if has_dp {
		if r, is_r := dp_obj.(pdf.Obj_Ref); is_r {
			ro, rerr := pdf.resolve_object(doc, r, context.temp_allocator)
			if rerr == .None {
				dp_obj = ro
				need_free_dp = true
			}
		}
	}
	defer if need_free_dp {
		pdf.free_object(&dp_obj, context.temp_allocator)
	}

	list := make([dynamic]codec.Filter_Spec, 0, 4, alloc)
	switch f in f_obj {
	case pdf.Name:
		if string(f) == "Crypt" {
			return list[:], true
		}
		sp, ok_sp := parse_single_filter_spec(doc, string(f), dp_obj, has_dp, allow_jbig2_globals, owner_ref)
		if !ok_sp {
			cleanup_codec_filter_specs(list[:], alloc)
			delete(list)
			return nil, false
		}
		append(&list, sp)
	case pdf.Array:
		dp_arr, dp_is_arr := dp_obj.(pdf.Array)
		for item, idx in f.items {
			nm, is_nm := item.(pdf.Name)
			if !is_nm {
				cleanup_codec_filter_specs(list[:], alloc)
				delete(list)
				return nil, false
			}
			if string(nm) == "Crypt" {
				continue
			}
			p_item: pdf.Object = nil
			has_p_item := false
			if has_dp && dp_is_arr && idx < len(dp_arr.items) {
				p_item = dp_arr.items[idx]
				has_p_item = p_item != nil
			} else if has_dp && !dp_is_arr && idx == 0 {
				p_item = dp_obj
				has_p_item = true
			}
			sp, ok_sp := parse_single_filter_spec(doc, string(nm), p_item, has_p_item, allow_jbig2_globals, owner_ref)
			if !ok_sp {
				cleanup_codec_filter_specs(list[:], alloc)
				delete(list)
				return nil, false
			}
			append(&list, sp)
		}
	case bool, i64, f64, pdf.Pdf_String, pdf.Dict, pdf.Stream_Ref, pdf.Obj_Ref:
		delete(list)
		return nil, false
	}
	return list[:], true
}

@(private)
Sample_Bit_Reader :: struct {
	data:     []u8,
	byte_pos: int,
	bit_pos:  u8,
}

@(private)
sample_read_bits :: proc "contextless" (r: ^Sample_Bit_Reader, bits: int) -> (u32, bool) {
	rem := bits
	acc: u32 = 0
	for rem > 0 {
		if r.byte_pos >= len(r.data) {
			return 0, false
		}
		avail := int(8 - r.bit_pos)
		take := min(rem, avail)
		shift := avail - take
		mask := u8((1 << uint(take)) - 1)
		v := (r.data[r.byte_pos] >> uint(shift)) & mask
		acc = (acc << uint(take)) | u32(v)
		rem -= take
		r.bit_pos += u8(take)
		if r.bit_pos >= 8 {
			r.bit_pos = 0
			r.byte_pos += 1
		}
	}
	return acc, true
}

parse_pdf_function :: proc(
	doc: ^pdf.Document,
	obj: pdf.Object,
	active: []pdf.Obj_Ref = nil,
	depth := 0,
	allocator := context.allocator,
) -> (fn: ^Pdf_Function, err: Function_Error) {
	memo := make(map[u64]^Pdf_Function, 32, context.temp_allocator)
	defer {
		for _, f_ptr in memo {
			release_pdf_function_ref(f_ptr)
		}
		delete(memo)
	}
	node_count := 0
	return parse_pdf_function_impl(doc, obj, active, depth, allocator, &memo, &node_count)
}

@(private)
parse_pdf_function_impl :: proc(
	doc: ^pdf.Document,
	obj: pdf.Object,
	active: []pdf.Obj_Ref,
	depth: int,
	allocator: mem.Allocator,
	memo: ^map[u64]^Pdf_Function,
	node_count: ^int,
) -> (fn: ^Pdf_Function, err: Function_Error) {
	if depth >= MAX_FUNCTION_DEPTH {
		return nil, .Cycle_Or_Too_Deep
	}

	cur_obj := obj
	owner_ref := pdf.Obj_Ref{}
	need_free_cur := false
	local_active: [MAX_FUNCTION_DEPTH]pdf.Obj_Ref
	n_active := min(len(active), MAX_FUNCTION_DEPTH)
	if n_active > 0 {
		copy(local_active[:n_active], active[:n_active])
	}

	if ref, is_ref := obj.(pdf.Obj_Ref); is_ref {
		if ref_in_list(local_active[:n_active], ref) {
			return nil, .Cycle_Or_Too_Deep
		}
		ref_key := (u64(ref.num) << 16) | u64(ref.gen)
		if memo != nil {
			if cached, found := memo[ref_key]; found && cached != nil {
				cached.ref_count += 1
				return cached, .None
			}
		}
		if node_count^ >= MAX_FUNCTION_DAG_NODES {
			return nil, .Budget_Exceeded
		}
		node_count^ += 1
		if n_active >= MAX_FUNCTION_DEPTH {
			return nil, .Cycle_Or_Too_Deep
		}
		local_active[n_active] = ref
		n_active += 1
		owner_ref = ref
		ro, rerr := pdf.resolve_object(doc, ref, context.temp_allocator)
		if rerr != .None {
			return nil, .Invalid_Function
		}
		cur_obj = ro
		need_free_cur = true
	} else {
		if node_count^ >= MAX_FUNCTION_DAG_NODES {
			return nil, .Budget_Exceeded
		}
		node_count^ += 1
	}
	defer if need_free_cur {
		pdf.free_object(&cur_obj, context.temp_allocator)
	}

	dict: pdf.Dict
	stm: pdf.Stream_Ref
	is_stream := false

	switch v in cur_obj {
	case pdf.Dict:
		dict = v
	case pdf.Stream_Ref:
		stm = v
		dict = v.dict
		is_stream = true
	case bool, i64, f64, pdf.Name, pdf.Pdf_String, pdf.Array, pdf.Obj_Ref:
		return nil, .Invalid_Function
	}

	ftype, has_ft := pdf.dict_get_int(dict, "FunctionType")
	if !has_ft {
		return nil, .Invalid_Function
	}

	dom_obj, has_dom := pdf.dict_get(dict, "Domain")
	if !has_dom {
		return nil, .Invalid_Function
	}
	domain, ok_dom := parse_f64_array(doc, dom_obj, 2 * MAX_FUNCTION_OUTPUTS, allocator)
	if !ok_dom || len(domain) < 2 || (len(domain) & 1) != 0 {
		delete(domain, allocator)
		return nil, .Invalid_Function
	}
	num_inputs := len(domain) / 2
	for i in 0..<num_inputs {
		if domain[2 * i] > domain[2 * i + 1] {
			delete(domain, allocator)
			return nil, .Invalid_Function
		}
	}

	range_slice: []f64 = nil
	has_range := false
	if rng_obj, has_r := pdf.dict_get(dict, "Range"); has_r {
		r_arr, ok_r := parse_f64_array(doc, rng_obj, 2 * MAX_FUNCTION_OUTPUTS, allocator)
		if !ok_r || len(r_arr) < 2 || (len(r_arr) & 1) != 0 {
			delete(domain, allocator)
			delete(r_arr, allocator)
			return nil, .Invalid_Function
		}
		for i in 0..<(len(r_arr) / 2) {
			if r_arr[2 * i] > r_arr[2 * i + 1] {
				delete(domain, allocator)
				delete(r_arr, allocator)
				return nil, .Invalid_Function
			}
		}
		range_slice = r_arr
		has_range = true
	}

	res, aerr := new(Pdf_Function, allocator)
	if aerr != nil {
		delete(domain, allocator)
		delete(range_slice, allocator)
		return nil, .Out_Of_Memory
	}
	res^ = Pdf_Function{
		num_inputs = num_inputs,
		domain     = domain,
		has_range  = has_range,
		range      = range_slice,
		ref_count  = 1,
		allocator  = allocator,
	}

	ok_fn := false
	defer if !ok_fn {
		release_pdf_function_ref(res)
	}

	switch ftype {
	case 0: // Sampled
		if !is_stream || !has_range {
			return nil, .Invalid_Function
		}
		res.kind = .Sampled
		res.num_outputs = len(range_slice) / 2
		size_obj, has_sz := pdf.dict_get(dict, "Size")
		if !has_sz {
			return nil, .Invalid_Function
		}
		sz_arr, ok_sz := parse_int_array(doc, size_obj, MAX_FUNCTION_OUTPUTS, allocator)
		if !ok_sz || len(sz_arr) != num_inputs {
			delete(sz_arr, allocator)
			return nil, .Invalid_Function
		}
		res.size = sz_arr

		bps_i64, has_bps := pdf.dict_get_int(dict, "BitsPerSample")
		if !has_bps {
			return nil, .Invalid_Function
		}
		bps := int(bps_i64)
		switch bps {
		case 1, 2, 4, 8, 12, 16, 24, 32:
		case:
			return nil, .Invalid_Function
		}
		res.bits_per_sample = bps

		ord := 1
		if ord_i64, has_ord := pdf.dict_get_int(dict, "Order"); has_ord {
			if ord_i64 == 3 {
				ord = 3
			} else if ord_i64 != 1 {
				return nil, .Invalid_Function
			}
		}
		res.order = ord

		encode, err_e := make([]f64, 2 * num_inputs, allocator)
		if err_e != nil {
			return nil, .Out_Of_Memory
		}
		res.encode = encode
		if enc_obj, has_enc := pdf.dict_get(dict, "Encode"); has_enc {
			e_arr, ok_e := parse_f64_array(doc, enc_obj, 2 * num_inputs, context.temp_allocator)
			if !ok_e || len(e_arr) != 2 * num_inputs {
				delete(e_arr, context.temp_allocator)
				return nil, .Invalid_Function
			}
			copy(encode, e_arr)
			delete(e_arr, context.temp_allocator)
		} else {
			for i in 0..<num_inputs {
				encode[2 * i] = 0.0
				encode[2 * i + 1] = f64(max(sz_arr[i] - 1, 0))
			}
		}

		decode, err_d := make([]f64, 2 * res.num_outputs, allocator)
		if err_d != nil {
			return nil, .Out_Of_Memory
		}
		res.decode = decode
		if dec_obj, has_dec := pdf.dict_get(dict, "Decode"); has_dec {
			d_arr, ok_d := parse_f64_array(doc, dec_obj, 2 * res.num_outputs, context.temp_allocator)
			if !ok_d || len(d_arr) != 2 * res.num_outputs {
				delete(d_arr, context.temp_allocator)
				return nil, .Invalid_Function
			}
			copy(decode, d_arr)
			delete(d_arr, context.temp_allocator)
		} else {
			copy(decode, range_slice)
		}

		total_grid: u64 = 1
		for s in sz_arr {
			if s <= 0 {
				return nil, .Invalid_Function
			}
			if total_grid > MAX_FUNCTION_SAMPLES / u64(s) {
				return nil, .Budget_Exceeded
			}
			total_grid *= u64(s)
		}
		if total_grid > MAX_FUNCTION_SAMPLES / u64(res.num_outputs) {
			return nil, .Budget_Exceeded
		}
		total_vals := int(total_grid) * res.num_outputs
		need_bytes := int((u64(total_vals) * u64(bps) + 7) / 8)
		raw_bytes, ok_stm := decode_pdf_stream_via_codec(doc, stm, owner_ref, max(need_bytes, 64), context.temp_allocator)
		if !ok_stm || len(raw_bytes) < need_bytes {
			delete(raw_bytes, context.temp_allocator)
			return nil, .Invalid_Function
		}
		defer delete(raw_bytes, context.temp_allocator)

		samples, err_s := make([]f64, total_vals, allocator)
		if err_s != nil {
			return nil, .Out_Of_Memory
		}
		res.samples = samples

		max_sample_f := f64((u64(1) << uint(bps)) - 1)
		br := Sample_Bit_Reader{data = raw_bytes}
		for idx in 0..<total_vals {
			raw_v, ok_b := sample_read_bits(&br, bps)
			if !ok_b {
				return nil, .Invalid_Function
			}
			ch := idx % res.num_outputs
			d_lo := decode[2 * ch]
			d_hi := decode[2 * ch + 1]
			samples[idx] = d_lo + (f64(raw_v) / max_sample_f) * (d_hi - d_lo)
		}

	case 2: // Exponential
		if num_inputs != 1 {
			return nil, .Invalid_Function
		}
		res.kind = .Exponential
		n_exp, has_n := pdf.dict_get_number(dict, "N")
		if !has_n || !gfx.is_finite_f64(n_exp) {
			return nil, .Invalid_Function
		}
		res.exponent = n_exp

		c0: []f64
		if c0_obj, has_c0 := pdf.dict_get(dict, "C0"); has_c0 {
			arr0, ok0 := parse_f64_array(doc, c0_obj, MAX_FUNCTION_OUTPUTS, allocator)
			if !ok0 || len(arr0) == 0 {
				delete(arr0, allocator)
				return nil, .Invalid_Function
			}
			c0 = arr0
		} else {
			c0 = make([]f64, 1, allocator)
			c0[0] = 0.0
		}
		res.c0 = c0

		c1: []f64
		if c1_obj, has_c1 := pdf.dict_get(dict, "C1"); has_c1 {
			arr1, ok1 := parse_f64_array(doc, c1_obj, MAX_FUNCTION_OUTPUTS, allocator)
			if !ok1 || len(arr1) != len(c0) {
				delete(arr1, allocator)
				return nil, .Invalid_Function
			}
			c1 = arr1
		} else {
			c1 = make([]f64, len(c0), allocator)
			for &v in c1 {
				v = 1.0
			}
		}
		res.c1 = c1
		res.num_outputs = len(c0)
		if res.has_range && len(res.range) != 2 * res.num_outputs {
			return nil, .Invalid_Function
		}

	case 3: // Stitching
		if num_inputs != 1 {
			return nil, .Invalid_Function
		}
		res.kind = .Stitching
		f_obj, has_f := pdf.dict_get(dict, "Functions")
		if !has_f {
			return nil, .Invalid_Function
		}
		need_free_f := false
		if r, is_r := f_obj.(pdf.Obj_Ref); is_r {
			ro, rerr := pdf.resolve_object(doc, r, context.temp_allocator)
			if rerr != .None {
				return nil, .Invalid_Function
			}
			f_obj = ro
			need_free_f = true
		}
		defer if need_free_f {
			pdf.free_object(&f_obj, context.temp_allocator)
		}
		f_arr, is_arr := f_obj.(pdf.Array)
		if !is_arr || len(f_arr.items) == 0 || len(f_arr.items) > MAX_STITCH_FUNCTIONS {
			return nil, .Invalid_Function
		}

		subs := make([]^Pdf_Function, len(f_arr.items), allocator)
		res.sub_funcs = subs
		expected_out := -1
		for item, i in f_arr.items {
			sf, ferr := parse_pdf_function_impl(doc, item, local_active[:n_active], depth + 1, allocator, memo, node_count)
			if ferr != .None {
				return nil, ferr
			}
			if sf.num_inputs != 1 {
				release_pdf_function_ref(sf)
				return nil, .Invalid_Function
			}
			if expected_out < 0 {
				expected_out = sf.num_outputs
			} else if sf.num_outputs != expected_out {
				release_pdf_function_ref(sf)
				return nil, .Invalid_Function
			}
			subs[i] = sf
		}
		res.num_outputs = expected_out
		if res.has_range && len(res.range) != 2 * res.num_outputs {
			return nil, .Invalid_Function
		}

		if len(subs) > 1 {
			b_obj, has_b := pdf.dict_get(dict, "Bounds")
			if !has_b {
				return nil, .Invalid_Function
			}
			b_arr, ok_b := parse_f64_array(doc, b_obj, len(subs) - 1, allocator)
			if !ok_b || len(b_arr) != len(subs) - 1 {
				delete(b_arr, allocator)
				return nil, .Invalid_Function
			}
			res.bounds = b_arr
		}

		enc_obj, has_enc := pdf.dict_get(dict, "Encode")
		if !has_enc {
			return nil, .Invalid_Function
		}
		enc_arr, ok_enc := parse_f64_array(doc, enc_obj, 2 * len(subs), allocator)
		if !ok_enc || len(enc_arr) != 2 * len(subs) {
			delete(enc_arr, allocator)
			return nil, .Invalid_Function
		}
		res.stitch_encode = enc_arr

	case 4: // PostScript
		if !is_stream || !has_range {
			return nil, .Invalid_Function
		}
		res.kind = .PostScript
		res.num_outputs = len(range_slice) / 2
		src_bytes, ok_src := decode_pdf_stream_via_codec(doc, stm, owner_ref, ps4.DEFAULT_MAX_SOURCE_BYTES, context.temp_allocator)
		if !ok_src {
			return nil, .Budget_Exceeded
		}
		defer delete(src_bytes, context.temp_allocator)

		comp, cerr := ps4.compile(src_bytes, domain, range_slice, ps4.default_compile_options(), allocator)
		if cerr != .None {
			return nil, .Compile_Failed
		}
		res.ps_compiled = comp
		res.has_ps = true

	case:
		return nil, .Unsupported_Type
	}

	ok_fn = true
	if owner_ref.num != 0 && memo != nil {
		ref_key := (u64(owner_ref.num) << 16) | u64(owner_ref.gen)
		res.ref_count += 1
		memo[ref_key] = res
	}
	return res, .None
}

@(private)
eval_sampled_kuhn :: proc(fn: ^Pdf_Function, coords: []f64, outputs: []f64) {
	// Kuhn simplex interpolation in O(m log m) for high-dimensional LUTs (e.g. funcion_trece)
	m := fn.num_inputs
	n := fn.num_outputs

	idx0: [MAX_FUNCTION_OUTPUTS]int
	frac: [MAX_FUNCTION_OUTPUTS]f64
	order: [MAX_FUNCTION_OUTPUTS]int
	stride: [MAX_FUNCTION_OUTPUTS]int

	cur_stride := n
	for d in 0..<m {
		stride[d] = cur_stride
		cur_stride *= fn.size[d]
		s := fn.size[d]
		if s <= 1 {
			idx0[d] = 0
			frac[d] = 0.0
		} else {
			pos := clamp(coords[d], 0.0, f64(s - 1))
			i0 := clamp(int(math.floor(pos)), 0, s - 2)
			idx0[d] = i0
			frac[d] = pos - f64(i0)
		}
		order[d] = d
	}

	// Sort dimensions descending by frac[d]
	for i in 1..<m {
		key := order[i]
		f_key := frac[key]
		j := i - 1
		for j >= 0 && frac[order[j]] < f_key {
			order[j + 1] = order[j]
			j -= 1
		}
		order[j + 1] = key
	}

	for j in 0..<n {
		outputs[j] = 0.0
	}

	base_idx := 0
	for d in 0..<m {
		base_idx += idx0[d] * stride[d]
	}

	// Weight (1 - frac[order[0]]) at base vertex
	w0 := 1.0 - frac[order[0]]
	for j in 0..<n {
		outputs[j] += w0 * fn.samples[base_idx + j]
	}

	cur_idx := base_idx
	for k in 0..<m {
		d := order[k]
		if fn.size[d] > 1 {
			cur_idx += stride[d]
		}
		next_frac := frac[order[k + 1]] if k + 1 < m else 0.0
		wk := frac[d] - next_frac
		if wk != 0.0 {
			for j in 0..<n {
				outputs[j] += wk * fn.samples[cur_idx + j]
			}
		}
	}
}

@(private)
eval_pdf_function_with_scratch :: proc(
	fn: ^Pdf_Function,
	inputs: []f64,
	outputs: []f64,
	sc: ^ps4.Eval_Scratch,
	scratch_alloc := context.temp_allocator,
) -> bool {
	if fn == nil || len(inputs) < fn.num_inputs || len(outputs) < fn.num_outputs {
		return false
	}

	switch fn.kind {
	case .Sampled:
		m := fn.num_inputs
		n := fn.num_outputs
		if m == 1 {
			d0 := fn.domain[0]
			d1 := fn.domain[1]
			x := clamp(gfx.sanitize_f64(inputs[0], d0), d0, d1)
			e0 := fn.encode[0]
			e1 := fn.encode[1]
			c := e0 + ((x - d0) / (d1 - d0)) * (e1 - e0) if d1 > d0 else e0
			s := fn.size[0]
			coord := clamp(gfx.sanitize_f64(c, 0.0), 0.0, f64(max(s - 1, 0)))
			if s <= 1 {
				for j in 0..<n {
					outputs[j] = fn.samples[j]
				}
			} else {
				i0 := clamp(int(math.floor(coord)), 0, s - 2)
				f := clamp(coord - f64(i0), 0.0, 1.0)
				inv_f := 1.0 - f
				off0 := i0 * n
				off1 := off0 + n
				for j in 0..<n {
					outputs[j] = inv_f * fn.samples[off0 + j] + f * fn.samples[off1 + j]
				}
			}
			break
		}
		coords: [MAX_FUNCTION_OUTPUTS]f64 = ---
		for i in 0..<m {
			d0 := fn.domain[2 * i]
			d1 := fn.domain[2 * i + 1]
			x := clamp(gfx.sanitize_f64(inputs[i], d0), d0, d1)
			e0 := fn.encode[2 * i]
			e1 := fn.encode[2 * i + 1]
			c := e0 + ((x - d0) / (d1 - d0)) * (e1 - e0) if d1 > d0 else e0
			coords[i] = clamp(gfx.sanitize_f64(c, 0.0), 0.0, f64(max(fn.size[i] - 1, 0)))
		}

		if m <= 8 {
			idx0: [8]int = ---
			frac: [8]f64 = ---
			stride: [8]int = ---
			cur_stride := n
			for d in 0..<m {
				stride[d] = cur_stride
				cur_stride *= fn.size[d]
				s := fn.size[d]
				if s <= 1 {
					idx0[d] = 0
					frac[d] = 0.0
				} else {
					i0 := clamp(int(math.floor(coords[d])), 0, s - 2)
					idx0[d] = i0
					frac[d] = clamp(coords[d] - f64(i0), 0.0, 1.0)
				}
			}
			for j in 0..<n {
				outputs[j] = 0.0
			}
			corners := 1 << uint(m)
			for mask in 0..<corners {
				w := 1.0
				flat := 0
				for d in 0..<m {
					bit := (mask >> uint(d)) & 1
					w *= frac[d] if bit == 1 else (1.0 - frac[d])
					if fn.size[d] > 1 {
						flat += (idx0[d] + bit) * stride[d]
					}
				}
				for j in 0..<n {
					outputs[j] += w * fn.samples[flat + j]
				}
			}
		} else {
			eval_sampled_kuhn(fn, coords[:m], outputs)
		}

	case .Exponential:
		d0, d1 := fn.domain[0], fn.domain[1]
		x := clamp(gfx.sanitize_f64(inputs[0], d0), d0, d1)
		t := 0.0
		if x > 0.0 {
			t = math.pow(x, fn.exponent)
		} else if x == 0.0 {
			t = 1.0 if fn.exponent == 0.0 else 0.0
		} else {
			// Negative base: only well-defined for integer exponents
			if fn.exponent == math.floor(fn.exponent) {
				t = math.pow(x, fn.exponent)
			}
		}
		for j in 0..<fn.num_outputs {
			outputs[j] = fn.c0[j] + t * (fn.c1[j] - fn.c0[j])
		}

	case .Stitching:
		d0, d1 := fn.domain[0], fn.domain[1]
		x := clamp(gfx.sanitize_f64(inputs[0], d0), d0, d1)
		nb := len(fn.bounds)
		lo := 0
		hi := nb
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if x < fn.bounds[mid] {
				hi = mid
			} else {
				lo = mid + 1
			}
		}
		k := lo
		seg_lo := fn.bounds[k - 1] if k > 0 else d0
		seg_hi := fn.bounds[k] if k < nb else d1
		e0 := fn.stitch_encode[2 * k]
		e1 := fn.stitch_encode[2 * k + 1]
		u := e0 + ((x - seg_lo) / (seg_hi - seg_lo)) * (e1 - e0) if seg_hi > seg_lo else e0
		in_arr := [1]f64{u}
		if !eval_pdf_function_with_scratch(fn.sub_funcs[k], in_arr[:], outputs, sc, scratch_alloc) {
			return false
		}

	case .PostScript:
		if !fn.has_ps {
			return false
		}
		if sc != nil {
			ps4.eval_scratch_init(sc, &fn.ps_compiled, scratch_alloc)
			err := ps4.eval_scalar(&fn.ps_compiled, inputs[:fn.num_inputs], outputs[:fn.num_outputs], sc)
			if err != .None {
				return false
			}
		} else if int(fn.ps_compiled.num_phys_regs) <= 64 && int(fn.ps_compiled.max_dyn_roll_len) <= 64 && fn.ps_compiled.jit.vec_lanes <= 4 {
			stack_regs: [64]ps4.Simd_Slot = ---
			stack_dyn: [64]ps4.Simd_Slot = ---
			stack_jit: [256]u64 = ---
			local_sc := ps4.Eval_Scratch{
				regs          = stack_regs[:],
				dyn_stack_buf = stack_dyn[:],
				jit_regs      = stack_jit[:],
			}
			err := ps4.eval_scalar(&fn.ps_compiled, inputs[:fn.num_inputs], outputs[:fn.num_outputs], &local_sc)
			if err != .None {
				return false
			}
		} else {
			local_sc: ps4.Eval_Scratch
			ps4.eval_scratch_init(&local_sc, &fn.ps_compiled, scratch_alloc)
			defer ps4.eval_scratch_destroy(&local_sc, scratch_alloc)
			err := ps4.eval_scalar(&fn.ps_compiled, inputs[:fn.num_inputs], outputs[:fn.num_outputs], &local_sc)
			if err != .None {
				return false
			}
		}
	}

	if fn.has_range && len(fn.range) >= 2 * fn.num_outputs {
		for j in 0..<fn.num_outputs {
			outputs[j] = clamp(outputs[j], fn.range[2 * j], fn.range[2 * j + 1])
		}
	}
	return true
}

eval_pdf_function :: proc(fn: ^Pdf_Function, inputs: []f64, outputs: []f64) -> bool {
	return eval_pdf_function_with_scratch(fn, inputs, outputs, nil, context.temp_allocator)
}

eval_pdf_function_batch :: proc(
	fn: ^Pdf_Function,
	inputs: []f64,
	outputs: []f64,
	n_samples: int,
	worker_scratch: ^rawptr = nil,
	scratch_alloc := context.temp_allocator,
) -> bool {
	if fn == nil || n_samples <= 0 {
		return false
	}
	m := fn.num_inputs
	k := fn.num_outputs
	if len(inputs) < n_samples * m || len(outputs) < n_samples * k {
		return false
	}

	sc: ^ps4.Eval_Scratch = nil
	if worker_scratch != nil {
		if worker_scratch^ == nil {
			sc_new, aerr := new(ps4.Eval_Scratch, scratch_alloc)
			if aerr == nil {
				worker_scratch^ = sc_new
			}
		}
		sc = (^ps4.Eval_Scratch)(worker_scratch^)
	}

	if fn.kind == .PostScript {
		if !fn.has_ps {
			return false
		}
		err: ps4.Eval_Error
		if sc != nil {
			ps4.eval_scratch_init(sc, &fn.ps_compiled, scratch_alloc)
			err = ps4.eval_batch(&fn.ps_compiled, inputs[:n_samples * m], outputs[:n_samples * k], sc)
		} else {
			local_sc: ps4.Eval_Scratch
			ps4.eval_scratch_init(&local_sc, &fn.ps_compiled, scratch_alloc)
			defer ps4.eval_scratch_destroy(&local_sc, scratch_alloc)
			err = ps4.eval_batch(&fn.ps_compiled, inputs[:n_samples * m], outputs[:n_samples * k], &local_sc)
		}
		if err != .None {
			return false
		}
		if fn.has_range && len(fn.range) >= 2 * k {
			for s in 0..<n_samples {
				base := s * k
				for j in 0..<k {
					outputs[base + j] = clamp(outputs[base + j], fn.range[2 * j], fn.range[2 * j + 1])
				}
			}
		}
		return true
	}

	for s in 0..<n_samples {
		if !eval_pdf_function_with_scratch(
			fn,
			inputs[s * m : (s + 1) * m],
			outputs[s * k : (s + 1) * k],
			sc,
			scratch_alloc,
		) {
			return false
		}
	}
	return true
}

@(private)
fn_shading_adapter :: proc(in_vals: []f64, out_vals: []f64, ctx: rawptr) -> bool {
	return eval_pdf_function((^Pdf_Function)(ctx), in_vals, out_vals)
}

@(private)
fn_batch_shading_adapter :: proc(
	in_vals: []f64,
	out_vals: []f64,
	n_samples: int,
	ctx: rawptr,
	worker_scratch: ^rawptr,
	scratch_alloc: mem.Allocator,
) -> bool {
	return eval_pdf_function_batch((^Pdf_Function)(ctx), in_vals, out_vals, n_samples, worker_scratch, scratch_alloc)
}

@(private)
fn_tint_adapter :: proc(inputs: []f64, outputs: []f64, ctx: rawptr) -> bool {
	return eval_pdf_function((^Pdf_Function)(ctx), inputs, outputs)
}

@(private)
fn_transfer_adapter :: proc(v: f64, ctx: rawptr) -> f64 {
	in_arr := [1]f64{v}
	out_arr := [1]f64{v}
	if eval_pdf_function((^Pdf_Function)(ctx), in_arr[:], out_arr[:]) {
		return gfx.clamp01(out_arr[0])
	}
	return gfx.clamp01(v)
}

pdf_function_as_shading_fn :: proc "contextless" (fn: ^Pdf_Function) -> (raster.Shading_Fn, rawptr) {
	return fn_shading_adapter, fn
}

pdf_function_as_batch_shading_fn :: proc "contextless" (fn: ^Pdf_Function) -> (raster.Batch_Shading_Fn, rawptr) {
	return fn_batch_shading_adapter, fn
}

pdf_function_as_tint_proc :: proc "contextless" (fn: ^Pdf_Function) -> (gfx.Tint_Transform_Proc, rawptr) {
	return fn_tint_adapter, fn
}

pdf_function_as_transfer_proc :: proc "contextless" (fn: ^Pdf_Function) -> (gfx.Transfer_Proc, rawptr) {
	return fn_transfer_adapter, fn
}

// Type-4 PS4 RAA grid evaluator adapter matching `raster.Grid_Shading_Fn` so
// `raster` dispatches `ps4.eval_grid_raa` cleanly without importing `haydee_ps4`.
@(private)
fn_raa_grid_adapter :: proc(
	x0, y0, x1, y1: int,
	band_y0_i: int,
	inv_dev_to_sh: gfx.Matrix_2D,
	domain_2d: [4]f64,
	n_cs: int,
	out_vals: []f64,
	out_hit: []bool,
	ctx: rawptr,
	scratch_alloc: mem.Allocator,
) -> bool {
	fn := (^Pdf_Function)(ctx)
	if fn == nil || fn.kind != .PostScript || !fn.has_ps || fn.ps_compiled.num_inputs != 2 {
		return false
	}
	rw := x1 - x0
	rh := y1 - y0
	if rw <= 0 || rh <= 0 {
		return true
	}
	k := fn.num_outputs
	if k != n_cs || k <= 0 {
		return false
	}
	total := rw * rh
	if len(out_vals) < total * k || len(out_hit) < total {
		return false
	}

	xmin, xmax := domain_2d[0], domain_2d[1]
	ymin, ymax := domain_2d[2], domain_2d[3]
	if len(fn.domain) >= 4 {
		// If function's own domain clamps tighter than Shading /Domain, fall back to batch/scalar clamping.
		if fn.domain[0] > xmin || fn.domain[1] < xmax || fn.domain[2] > ymin || fn.domain[3] < ymax {
			return false
		}
	}

	start := gfx.matrix_transform_point(inv_dev_to_sh, gfx.Vec2{f64(x0) + 0.5, f64(band_y0_i + y0) + 0.5})
	box := ps4.RAA_Affine_Box{
		x0   = start.x,
		y0   = start.y,
		dx_x = inv_dev_to_sh.a,
		dx_y = inv_dev_to_sh.b,
		dy_x = inv_dev_to_sh.c,
		dy_y = inv_dev_to_sh.d,
	}

	lane_errs, lerr := make([]ps4.Eval_Error, total, scratch_alloc)
	if lerr != nil {
		return false
	}
	defer delete(lane_errs, scratch_alloc)

	if ps4.eval_grid_raa(&fn.ps_compiled, box, rw, rh, out_vals[:total * k], nil, lane_errs, nil, 1) != .None {
		return false
	}

	row_x := start.x
	row_y := start.y
	for r in 0..<rh {
		px := row_x
		py := row_y
		r_base := r * rw
		for c in 0..<rw {
			idx := r_base + c
			in_dom := px >= xmin && px <= xmax && py >= ymin && py <= ymax
			if in_dom && lane_errs[idx] != .None {
				return false
			}
			out_hit[idx] = in_dom
			if in_dom && fn.has_range && len(fn.range) >= 2 * k {
				vbase := idx * k
				for j in 0..<k {
					out_vals[vbase + j] = clamp(out_vals[vbase + j], fn.range[2 * j], fn.range[2 * j + 1])
				}
			}
			px += inv_dev_to_sh.a
			py += inv_dev_to_sh.b
		}
		row_x += inv_dev_to_sh.c
		row_y += inv_dev_to_sh.d
	}
	return true
}

pdf_function_as_raa_grid_fn :: proc "contextless" (fn: ^Pdf_Function) -> (fn_ptr: raster.Grid_Shading_Fn, ctx: rawptr, ok: bool) {
	if fn == nil || fn.kind != .PostScript || !fn.has_ps || fn.ps_compiled.num_inputs != 2 {
		return nil, nil, false
	}
	return fn_raa_grid_adapter, fn, true
}
