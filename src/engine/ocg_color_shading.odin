package haydee_engine

import "core:mem"
import pdf "../pdf"
import gfx "../gfx"
import raster "../raster"

// ---------- OCG / OCMD Visibility (ISO 32000-1 §8.11) ----------

@(private)
resolved_name :: proc(eng: ^Engine_Context, d: pdf.Dict, key: string) -> (string, bool) {
	obj, found := pdf.dict_get(d, key)
	if !found { return "", false }
	value, _, ok := resolve_to_arena(eng, obj)
	name, valid := value.(pdf.Name)
	return string(name), ok && valid
}

@(private)
init_oc_properties :: proc(eng: ^Engine_Context) {
	doc := eng.doc
	if doc == nil || doc.root_ref.num == 0 {
		return
	}
	cat_obj, cerr := pdf.resolve_object(doc, doc.root_ref, context.temp_allocator)
	if cerr != .None {
		return
	}
	defer pdf.free_object(&cat_obj, context.temp_allocator)

	cat_dict, is_cd := cat_obj.(pdf.Dict)
	if !is_cd {
		return
	}
	ocp_obj, has_ocp := pdf.dict_get(cat_dict, "OCProperties")
	if !has_ocp {
		return
	}
	if r, is_r := ocp_obj.(pdf.Obj_Ref); is_r {
		ro, rerr := pdf.resolve_object(doc, r, context.temp_allocator)
		if rerr != .None {
			return
		}
		defer pdf.free_object(&ro, context.temp_allocator)
		ocp_obj = ro
		if ocp_d, ok_d := ocp_obj.(pdf.Dict); ok_d {
			parse_oc_properties_dict(eng, ocp_d)
		}
		return
	}
	if ocp_d, ok_d := ocp_obj.(pdf.Dict); ok_d {
		parse_oc_properties_dict(eng, ocp_d)
	}
}

@(private)
parse_oc_properties_dict :: proc(eng: ^Engine_Context, ocp_d: pdf.Dict) {
	doc := eng.doc
	eng.ocg_default_on = true

	// Register all listed OCGs with default true
	if ocgs_obj, has_ocgs := pdf.dict_get(ocp_d, "OCGs"); has_ocgs {
		arr_obj := ocgs_obj
		need_free := false
		if r, is_r := ocgs_obj.(pdf.Obj_Ref); is_r {
			if ro, rerr := pdf.resolve_object(doc, r, context.temp_allocator); rerr == .None {
				arr_obj = ro
				need_free = true
			}
		}
		if arr, is_arr := arr_obj.(pdf.Array); is_arr {
			cnt := min(len(arr.items), MAX_OC_PROPERTIES)
			for i in 0..<cnt {
				if ref, is_ref := arr.items[i].(pdf.Obj_Ref); is_ref {
					eng.ocg_map[ref.num] = true
				}
			}
		}
		if need_free {
			pdf.free_object(&arr_obj, context.temp_allocator)
		}
	}

	d_obj, has_d := pdf.dict_get(ocp_d, "D")
	if !has_d {
		return
	}
	d_resolved := d_obj
	need_free_d := false
	if r, is_r := d_obj.(pdf.Obj_Ref); is_r {
		if ro, rerr := pdf.resolve_object(doc, r, context.temp_allocator); rerr == .None {
			d_resolved = ro
			need_free_d = true
		}
	}
	defer if need_free_d {
		pdf.free_object(&d_resolved, context.temp_allocator)
	}

	d_dict, is_dd := d_resolved.(pdf.Dict)
	if !is_dd {
		return
	}

	if base_state, has_bs := pdf.dict_get_name(d_dict, "BaseState"); has_bs {
		if base_state == "OFF" {
			eng.ocg_default_on = false
			for k in eng.ocg_map {
				eng.ocg_map[k] = false
			}
		} else if base_state == "ON" {
			eng.ocg_default_on = true
			for k in eng.ocg_map {
				eng.ocg_map[k] = true
			}
		}
	}

	apply_oc_list :: proc(eng: ^Engine_Context, d: pdf.Dict, key: string, val: bool) {
		arr_obj, has := pdf.dict_get(d, key)
		if !has {
			return
		}
		resolved := arr_obj
		need_free := false
		if r, is_r := arr_obj.(pdf.Obj_Ref); is_r {
			if ro, rerr := pdf.resolve_object(eng.doc, r, context.temp_allocator); rerr == .None {
				resolved = ro
				need_free = true
			}
		}
		defer if need_free {
			pdf.free_object(&resolved, context.temp_allocator)
		}
		if arr, is_arr := resolved.(pdf.Array); is_arr {
			cnt := min(len(arr.items), MAX_OC_PROPERTIES)
			for i in 0..<cnt {
				if ref, is_ref := arr.items[i].(pdf.Obj_Ref); is_ref {
					eng.ocg_map[ref.num] = val
				}
			}
		}
	}

	apply_oc_list(eng, d_dict, "ON", true)
	apply_oc_list(eng, d_dict, "OFF", false)
}

@(private)
ocg_is_visible :: proc(eng: ^Engine_Context, ref: pdf.Obj_Ref) -> bool {
	if v, ok := eng.ocg_map[ref.num]; ok {
		return v
	}
	return eng.ocg_default_on
}

// Iterative evaluation of ISO 32000-1 §8.11.2.2.2 /VE (/Not, /And, /Or) with DAG memoization & cycle guard.
eval_visibility_expression_iterative :: proc(eng: ^Engine_Context, root_expr: pdf.Object) -> bool {
	Op_Kind :: enum u8 { Not, And, Or }
	Frame :: struct {
		op:       Op_Kind,
		items:    []pdf.Object,
		idx:      int,
		acc:      bool,
		shorted:  bool,
		has_ref:  bool,
		ref_key:  u64,
	}

	stack := make([dynamic]Frame, 0, 16, context.temp_allocator)
	defer delete(stack)

	push_expr :: proc(eng: ^Engine_Context, stack: ^[dynamic]Frame, expr: pdf.Object) -> (immediate: bool, has_imm: bool) {
		cur := expr
		has_ref := false
		ref_key := u64(0)
		if r, is_r := cur.(pdf.Obj_Ref); is_r {
			// O(1) fast path: registered OCGs never need re-parsing PDF objects (ocmd_miles)
			if _, in_ocg := eng.ocg_map[r.num]; in_ocg {
				return ocg_is_visible(eng, r), true
			}
			ref_key = (u64(r.num) << 16) | u64(r.gen)
			has_ref = true
			if cached_v, hit := eng.ve_memo[ref_key]; hit {
				return cached_v, true
			}
			for fr in stack {
				if fr.has_ref && fr.ref_key == ref_key {
					// Break cyclic /VE reference cleanly without exponential blowup (capas_ciclo).
					return true, true
				}
			}
			ro, _, ok_r := resolve_to_arena(eng, r)
			if !ok_r {
				return eng.ocg_default_on, true
			}
			if _, is_arr := ro.(pdf.Array); is_arr {
				cur = ro
			} else if d, is_d := ro.(pdf.Dict); is_d {
				v := ocg_is_visible(eng, r)
				if tp, has_tp := resolved_name(eng, d, "Type"); has_tp && tp == "OCMD" {
					v = eval_oc_dict_visible(eng, r)
				}
				eng.ve_memo[ref_key] = v
				return v, true
			} else {
				v := ocg_is_visible(eng, r)
				eng.ve_memo[ref_key] = v
				return v, true
			}
		}

		arr, is_arr := cur.(pdf.Array)
		if !is_arr || len(arr.items) == 0 {
			return true, true
		}
		op_name, is_nm := arr.items[0].(pdf.Name)
		if !is_nm {
			return true, true
		}

		op_k := Op_Kind.And
		init_acc := true
		switch string(op_name) {
		case "Not":
			op_k = .Not
			init_acc = true
		case "And":
			op_k = .And
			init_acc = true
		case "Or":
			op_k = .Or
			init_acc = false
		case:
			return true, true
		}

		if len(stack) >= MAX_VE_DEPTH {
			return true, true
		}
		append(stack, Frame{
			op      = op_k,
			items   = arr.items[1:],
			idx     = 0,
			acc     = init_acc,
			has_ref = has_ref,
			ref_key = ref_key,
		})
		return false, false
	}

	imm, is_imm := push_expr(eng, &stack, root_expr)
	if is_imm {
		return imm
	}

	last_val := true
	has_child_val := false

	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		if has_child_val {
			has_child_val = false
			switch top.op {
			case .Not:
				top.acc = !last_val
				top.shorted = true
			case .And:
				top.acc = top.acc && last_val
				if !top.acc {
					top.shorted = true
				}
			case .Or:
				top.acc = top.acc || last_val
				if top.acc {
					top.shorted = true
				}
			}
		}

		if top.shorted || top.idx >= len(top.items) {
			res := top.acc
			if top.has_ref {
				eng.ve_memo[top.ref_key] = res
			}
			pop(&stack)
			last_val = res
			has_child_val = true
			continue
		}

		child := top.items[top.idx]
		top.idx += 1
		c_imm, c_is_imm := push_expr(eng, &stack, child)
		if c_is_imm {
			last_val = c_imm
			has_child_val = true
		}
	}

	return last_val
}

@(private)
eval_oc_dict_visible :: proc(eng: ^Engine_Context, prop_obj: pdf.Object, depth := 0) -> bool {
	if prop_obj == nil || depth >= MAX_OC_DEPTH {
		return true
	}
	cur := prop_obj
	var_ref := pdf.Obj_Ref{}
	has_ref := false
	if r, is_r := cur.(pdf.Obj_Ref); is_r {
		var_ref = r
		has_ref = true
		ref_key := (u64(r.num) << 16) | u64(r.gen)
		if cached_v, hit := eng.oc_vis_cache[ref_key]; hit {
			return cached_v
		}
		if _, in_ocg := eng.ocg_map[r.num]; in_ocg {
			v := ocg_is_visible(eng, r)
			eng.oc_vis_cache[ref_key] = v
			return v
		}
		ro, _, ok_r := resolve_to_arena(eng, r)
		if !ok_r {
			return true
		}
		cur = ro
	}

	d, is_d := cur.(pdf.Dict)
	if !is_d {
		return true
	}

	res := true
	tp, _ := resolved_name(eng, d, "Type")
	if tp == "OCMD" {
		if ve_obj, has_ve := pdf.dict_get(d, "VE"); has_ve {
			res = eval_visibility_expression_iterative(eng, ve_obj)
		} else {
			policy := "AnyOn"
			if p_nm, has_p := resolved_name(eng, d, "P"); has_p {
				policy = p_nm
			}

			ocgs_obj, has_ocgs := pdf.dict_get(d, "OCGs")
			if has_ocgs {
				if single_ref, is_sr := ocgs_obj.(pdf.Obj_Ref); is_sr {
					ro, _, ok_sr := resolve_to_arena(eng, single_ref)
					if ok_sr {
						if arr, is_arr := ro.(pdf.Array); is_arr {
							res = eval_ocmd_array(eng, arr, policy, depth + 1)
						} else if sd, is_sd := ro.(pdf.Dict); is_sd {
							sub_tp, _ := resolved_name(eng, sd, "Type")
							vis := eval_oc_dict_visible(eng, single_ref, depth + 1) if sub_tp == "OCMD" else ocg_is_visible(eng, single_ref)
							switch policy {
							case "AnyOn", "AllOn":   res = vis
							case "AnyOff", "AllOff": res = !vis
							case:                    res = vis
							}
						} else {
							vis := ocg_is_visible(eng, single_ref)
							switch policy {
							case "AnyOn", "AllOn":   res = vis
							case "AnyOff", "AllOff": res = !vis
							case:                    res = vis
							}
						}
					} else {
						vis := ocg_is_visible(eng, single_ref)
						switch policy {
						case "AnyOn", "AllOn":   res = vis
						case "AnyOff", "AllOff": res = !vis
						case:                    res = vis
						}
					}
				} else if arr, is_arr := ocgs_obj.(pdf.Array); is_arr {
					res = eval_ocmd_array(eng, arr, policy, depth + 1)
				}
			}
		}
	} else if has_ref {
		res = ocg_is_visible(eng, var_ref)
	}

	if has_ref {
		ref_key := (u64(var_ref.num) << 16) | u64(var_ref.gen)
		eng.oc_vis_cache[ref_key] = res
	}
	return res
}

@(private)
eval_ocmd_array :: proc(eng: ^Engine_Context, arr: pdf.Array, policy: string, depth: int) -> bool {
	if len(arr.items) == 0 {
		return true
	}
	any_on := false
	all_on := true
	any_off := false
	all_off := true
	for item in arr.items {
		if ref, is_r := item.(pdf.Obj_Ref); is_r {
			v := true
			if _, in_ocg := eng.ocg_map[ref.num]; in_ocg {
				v = ocg_is_visible(eng, ref)
			} else {
				v = eval_oc_dict_visible(eng, ref, depth + 1)
			}
			if v {
				any_on = true
				all_off = false
			} else {
				any_off = true
				all_on = false
			}
		}
	}
	switch policy {
	case "AllOn":  return all_on
	case "AnyOff": return any_off
	case "AllOff": return all_off
	case:          return any_on
	}
}

// ---------- Resource Lookup Helpers ----------

@(private)
lookup_resource :: proc(eng: ^Engine_Context, category: string, name: string) -> (val: pdf.Object, owner: pdf.Obj_Ref, ok: bool) {
	for i := len(eng.res_stack) - 1; i >= 0; i -= 1 {
		res_dict := eng.res_stack[i]
		cat_obj, has_cat := pdf.dict_get(res_dict, category)
		if !has_cat {
			continue
		}
		cat_dict: pdf.Dict
		if r, is_r := cat_obj.(pdf.Obj_Ref); is_r {
			ro, _, ok_r := resolve_to_arena(eng, r)
			if !ok_r {
				continue
			}
			d, is_d := ro.(pdf.Dict)
			if !is_d {
				continue
			}
			cat_dict = d
		} else if d, is_d := cat_obj.(pdf.Dict); is_d {
			cat_dict = d
		} else {
			continue
		}

		entry: pdf.Object
		has_ent := false
		if len(cat_dict.entries) > 8 {
			key := Cat_Dict_Key{ptr = rawptr(raw_data(cat_dict.entries)), count = len(cat_dict.entries)}
			idx_map, has_map := eng.cat_index_cache[key]
			if !has_map {
				idx_map = make(map[string]pdf.Object, len(cat_dict.entries), eng.allocator)
				for ent in cat_dict.entries {
					idx_map[ent.key] = ent.value
				}
				eng.cat_index_cache[key] = idx_map
			}
			entry, has_ent = idx_map[name]
		} else {
			entry, has_ent = pdf.dict_get(cat_dict, name)
		}
		if !has_ent {
			continue
		}
		if r, is_r := entry.(pdf.Obj_Ref); is_r {
			return entry, r, true
		}
		return entry, pdf.Obj_Ref{}, true
	}
	return nil, pdf.Obj_Ref{}, false
}

@(private)
resolve_to_arena :: proc(eng: ^Engine_Context, obj: pdf.Object) -> (res: pdf.Object, owner: pdf.Obj_Ref, ok: bool) {
	if r, is_r := obj.(pdf.Obj_Ref); is_r {
		ref_key := (u64(r.num) << 16) | u64(r.gen)
		if cached, hit := eng.resolved_objs[ref_key]; hit {
			return cached, r, true
		}
		ro, rerr := pdf.resolve_object(eng.doc, r, eng.arena_alloc)
		if rerr != .None {
			return nil, {}, false
		}
		eng.resolved_objs[ref_key] = ro
		return ro, r, true
	}
	return obj, {}, true
}

// ---------- Color Space Resolution ----------

// Computes a cache key distinguishing active /DefaultGray, /DefaultRGB, /DefaultCMYK
// resource entries so cross-page image caching never reuses an image decoded under
// different default color spaces (ISO 32000-1 §8.6.5.6, defecto_imagen_dos_paginas).
@(private)
current_default_cs_key :: proc(eng: ^Engine_Context) -> u64 {
	hash_entry :: proc(eng: ^Engine_Context, name: string, salt: u64) -> u64 {
		obj, owner, found := lookup_resource(eng, "ColorSpace", name)
		if !found {
			return 0
		}
		if owner.num != 0 {
			return (u64(owner.num) << 16) | u64(owner.gen) | (salt << 48)
		}
		if r, is_r := obj.(pdf.Obj_Ref); is_r && r.num != 0 {
			return (u64(r.num) << 16) | u64(r.gen) | (salt << 48)
		}
		// Inline direct array/dict: distinguish by page epoch (or non-zero sentinel)
		ep := eng.session_image_cache.page_epoch if eng.session_image_cache != nil else u64(1)
		return (ep ~ salt) | (salt << 48) | 1
	}
	h0 := hash_entry(eng, "DefaultGray", 1)
	h1 := hash_entry(eng, "DefaultRGB",  2)
	h2 := hash_entry(eng, "DefaultCMYK", 3)
	if h0 == 0 && h1 == 0 && h2 == 0 {
		return 0
	}
	return h0 ~ (h1 * 0x9E3779B97F4A7C15) ~ (h2 * 0xBF58476D1CE4E5B9)
}

// Resolves DeviceGray/DeviceRGB/DeviceCMYK honoring /DefaultGray, /DefaultRGB, /DefaultCMYK
// when allow_default is true (ISO 32000-1 §8.6.5.6).
@(private)
resolve_device_cs :: proc(
	eng: ^Engine_Context,
	default_name: string,
	fallback: ^gfx.Color_Space,
	allow_default: bool,
	depth: int,
) -> (cs: ^gfx.Color_Space, is_pattern: bool, pat_base_cs: ^gfx.Color_Space) {
	if allow_default && depth + 1 < MAX_CS_RESOLVE_DEPTH {
		if def_obj, _, found := lookup_resource(eng, "ColorSpace", default_name); found {
			dcs, is_p, pat_base := resolve_color_space(eng, def_obj, depth + 1, allow_default = false, is_inline = false)
			if !is_p && dcs != nil {
				return dcs, false, pat_base
			}
		}
	}
	return fallback, false, nil
}

@(private)
resolve_color_space :: proc(
	eng: ^Engine_Context,
	obj: pdf.Object,
	depth := 0,
	allow_default := true,
	is_inline := false,
) -> (cs: ^gfx.Color_Space, is_pattern: bool, pat_base_cs: ^gfx.Color_Space) {
	if depth >= MAX_CS_RESOLVE_DEPTH || obj == nil {
		return &gfx.DEVICE_GRAY_CS, false, nil
	}

	cur_obj := obj
	if r, is_r := obj.(pdf.Obj_Ref); is_r {
		ro, rerr := pdf.resolve_object(eng.doc, r, eng.arena_alloc)
		if rerr != .None {
			return &gfx.DEVICE_GRAY_CS, false, nil
		}
		cur_obj = ro
	}

	switch v in cur_obj {
	case pdf.Name:
		nm := string(v)
		switch nm {
		case "DeviceGray":  return resolve_device_cs(eng, "DefaultGray", &gfx.DEVICE_GRAY_CS, allow_default, depth)
		case "DeviceRGB":   return resolve_device_cs(eng, "DefaultRGB", &gfx.DEVICE_RGB_CS, allow_default, depth)
		case "DeviceCMYK":  return resolve_device_cs(eng, "DefaultCMYK", &gfx.DEVICE_CMYK_CS, allow_default, depth)
		case "Pattern":     return nil, true, nil
		case "G":
			if is_inline {
				return resolve_device_cs(eng, "DefaultGray", &gfx.DEVICE_GRAY_CS, allow_default, depth)
			}
		case "RGB":
			if is_inline {
				return resolve_device_cs(eng, "DefaultRGB", &gfx.DEVICE_RGB_CS, allow_default, depth)
			}
		case "CMYK":
			if is_inline {
				return resolve_device_cs(eng, "DefaultCMYK", &gfx.DEVICE_CMYK_CS, allow_default, depth)
			}
		}
		if r_obj, _, found := lookup_resource(eng, "ColorSpace", nm); found {
			return resolve_color_space(eng, r_obj, depth + 1, allow_default, false)
		}
		return &gfx.DEVICE_GRAY_CS, false, nil

	case pdf.Array:
		if len(v.items) == 0 {
			return &gfx.DEVICE_GRAY_CS, false, nil
		}
		cs_name_str, is_nm := v.items[0].(pdf.Name)
		if !is_nm {
			return &gfx.DEVICE_GRAY_CS, false, nil
		}
		cs_name := string(cs_name_str)

		switch cs_name {
		case "DeviceGray", "G":   return resolve_device_cs(eng, "DefaultGray", &gfx.DEVICE_GRAY_CS, allow_default, depth)
		case "DeviceRGB", "RGB":  return resolve_device_cs(eng, "DefaultRGB", &gfx.DEVICE_RGB_CS, allow_default, depth)
		case "DeviceCMYK", "CMYK": return resolve_device_cs(eng, "DefaultCMYK", &gfx.DEVICE_CMYK_CS, allow_default, depth)
		case "Pattern":
			if len(v.items) >= 2 {
				base_cs, _, _ := resolve_color_space(eng, v.items[1], depth + 1, allow_default = false, is_inline = is_inline)
				return nil, true, base_cs
			}
			return nil, true, nil

		case "CalGray":
			if len(v.items) < 2 {
				return &gfx.DEVICE_GRAY_CS, false, nil
			}
			d_obj, _, ok_d := resolve_to_arena(eng, v.items[1])
			d, is_d := d_obj.(pdf.Dict)
			if !ok_d || !is_d {
				return &gfx.DEVICE_GRAY_CS, false, nil
			}
			cs_ptr, _ := new(gfx.Color_Space, eng.arena_alloc)
			cs_ptr^ = gfx.Color_Space{
				kind = .Cal_Gray,
				cal_gray = gfx.Cal_Gray_Params{
					white_point = read_vec3(eng, d, "WhitePoint", gfx.D65_WHITE),
					black_point = read_vec3(eng, d, "BlackPoint", {0, 0, 0}),
					gamma       = 1.0,
				},
			}
			if g, has_g := pdf.dict_get_number(d, "Gamma"); has_g && g > 0 {
				cs_ptr.cal_gray.gamma = g
			}
			return cs_ptr, false, nil

		case "CalRGB":
			if len(v.items) < 2 {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			d_obj, _, ok_d := resolve_to_arena(eng, v.items[1])
			d, is_d := d_obj.(pdf.Dict)
			if !ok_d || !is_d {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			cs_ptr, _ := new(gfx.Color_Space, eng.arena_alloc)
			cs_ptr^ = gfx.Color_Space{
				kind = .Cal_RGB,
				cal_rgb = gfx.Cal_RGB_Params{
					white_point = read_vec3(eng, d, "WhitePoint", gfx.D65_WHITE),
					black_point = read_vec3(eng, d, "BlackPoint", {0, 0, 0}),
					gamma       = read_vec3(eng, d, "Gamma", {1, 1, 1}),
					xyz_matrix  = read_mat3(eng, d, "Matrix", {1, 0, 0, 0, 1, 0, 0, 0, 1}),
				},
			}
			return cs_ptr, false, nil

		case "Lab":
			if len(v.items) < 2 {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			d_obj, _, ok_d := resolve_to_arena(eng, v.items[1])
			d, is_d := d_obj.(pdf.Dict)
			if !ok_d || !is_d {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			cs_ptr, _ := new(gfx.Color_Space, eng.arena_alloc)
			cs_ptr^ = gfx.Color_Space{
				kind = .Lab,
				lab = gfx.Lab_Params{
					white_point = read_vec3(eng, d, "WhitePoint", gfx.D50_WHITE),
					black_point = read_vec3(eng, d, "BlackPoint", {0, 0, 0}),
					range       = read_vec4(eng, d, "Range", {-100, 100, -100, 100}),
				},
			}
			return cs_ptr, false, nil

		case "ICCBased":
			if len(v.items) < 2 {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			s_obj, s_ref, ok_s := resolve_to_arena(eng, v.items[1])
			stm, is_stm := s_obj.(pdf.Stream_Ref)
			if !ok_s || !is_stm {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			icc_ref_key := (u64(s_ref.num) << 16) | u64(s_ref.gen)
			if s_ref.num != 0 {
				if cached_cs, hit := eng.icc_cs_cache[icc_ref_key]; hit {
					return cached_cs, false, nil
				}
			}
			n_comps := int(3)
			if n_val, has_n := pdf.dict_get_int(stm.dict, "N"); has_n && (n_val == 1 || n_val == 3 || n_val == 4) {
				n_comps = int(n_val)
			}
			alt_cs: ^gfx.Color_Space = nil
			if alt_obj, has_alt := pdf.dict_get(stm.dict, "Alternate"); has_alt {
				alt_cs, _, _ = resolve_color_space(eng, alt_obj, depth + 1, allow_default = false, is_inline = is_inline)
			}
			prof_ptr: ^gfx.ICC_Profile = nil
			icc_bytes, ok_icc := decode_pdf_stream_via_codec(eng.doc, stm, s_ref, 32 * 1024 * 1024, context.temp_allocator)
			if ok_icc {
				defer delete(icc_bytes, context.temp_allocator)
				parsed, perr := gfx.icc_profile_parse(icc_bytes, .Relative_Colorimetric, eng.allocator)
				if perr == .None {
					p_alloc, aerr := new(gfx.ICC_Profile, eng.allocator)
					if aerr == nil {
						p_alloc^ = parsed
						append(&eng.owned_iccs, p_alloc)
						prof_ptr = p_alloc
					} else {
						gfx.icc_profile_destroy(&parsed)
					}
				}
			}
			cs_ptr, _ := new(gfx.Color_Space, eng.arena_alloc)
			cs_ptr^ = gfx.Color_Space{
				kind = .ICC_Based,
				icc_based = gfx.ICC_Based_Params{
					n_components = n_comps,
					profile      = prof_ptr,
					alternate    = alt_cs,
				},
			}
			if s_ref.num != 0 {
				eng.icc_cs_cache[icc_ref_key] = cs_ptr
			}
			return cs_ptr, false, nil

		case "Indexed", "I":
			if len(v.items) < 4 {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			base_cs, is_p, _ := resolve_color_space(eng, v.items[1], depth + 1, allow_default = allow_default, is_inline = is_inline)
			if is_p || base_cs == nil || base_cs.kind == .Indexed {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			hv_obj, _, _ := resolve_to_arena(eng, v.items[2])
			hv, ok_hv := pdf.obj_as_int(hv_obj)
			if !ok_hv {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			hival := clamp(int(hv), 0, 255)
			n_base := gfx.color_space_num_components(base_cs)
			need_len := n_base * (hival + 1)

			lk_obj, lk_ref, ok_lk := resolve_to_arena(eng, v.items[3])
			if !ok_lk {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			lookup_bytes: []u8
			if ps, is_str := lk_obj.(pdf.Pdf_String); is_str {
				cloned := make([]u8, len(ps.bytes), eng.arena_alloc)
				copy(cloned, ps.bytes)
				lookup_bytes = cloned
			} else if stm, is_stm := lk_obj.(pdf.Stream_Ref); is_stm {
				dec, ok_dec := decode_pdf_stream_via_codec(eng.doc, stm, lk_ref, max(need_len, 4096), eng.arena_alloc)
				if ok_dec {
					lookup_bytes = dec
				}
			}
			if len(lookup_bytes) < need_len {
				return &gfx.DEVICE_RGB_CS, false, nil
			}
			cs_ptr, _ := new(gfx.Color_Space, eng.arena_alloc)
			cs_ptr^ = gfx.Color_Space{
				kind = .Indexed,
				indexed = gfx.Indexed_Params{
					base   = base_cs,
					hival  = hival,
					lookup = lookup_bytes[:need_len],
				},
			}
			return cs_ptr, false, nil

		case "Separation":
			if len(v.items) < 4 {
				return &gfx.DEVICE_GRAY_CS, false, nil
			}
			nm_obj, _, _ := resolve_to_arena(eng, v.items[1])
			sep_name_raw, _ := pdf.obj_as_name(nm_obj)
			sep_buf := make([]u8, len(sep_name_raw), eng.arena_alloc)
			copy(sep_buf, sep_name_raw)
			sep_name := string(sep_buf)
			alt_cs, _, _ := resolve_color_space(eng, v.items[2], depth + 1, allow_default = allow_default, is_inline = is_inline)
			fn, ferr := parse_pdf_function(eng.doc, v.items[3], nil, 0, eng.allocator)
			if ferr == .None && fn != nil {
				append(&eng.owned_funcs, fn)
			} else {
				fn = nil
			}
			t_proc, t_ctx := gfx.Tint_Transform_Proc(nil), rawptr(nil)
			if fn != nil {
				t_proc, t_ctx = pdf_function_as_tint_proc(fn)
			}
			cs_ptr, _ := new(gfx.Color_Space, eng.arena_alloc)
			cs_ptr^ = gfx.Color_Space{
				kind = .Separation,
				separation = gfx.Separation_Params{
					name           = sep_name,
					alternate      = alt_cs,
					tint_proc      = t_proc,
					tint_user_data = t_ctx,
				},
			}
			return cs_ptr, false, nil

		case "DeviceN":
			if len(v.items) < 4 {
				return &gfx.DEVICE_CMYK_CS, false, nil
			}
			names_obj, _, _ := resolve_to_arena(eng, v.items[1])
			names_arr, is_na := names_obj.(pdf.Array)
			if !is_na || len(names_arr.items) == 0 || len(names_arr.items) > gfx.MAX_COLOR_COMPONENTS {
				return &gfx.DEVICE_CMYK_CS, false, nil
			}
			names := make([]string, len(names_arr.items), eng.arena_alloc)
			for item, i in names_arr.items {
				if nm, ok_nm := pdf.obj_as_name(item); ok_nm {
					nb := make([]u8, len(nm), eng.arena_alloc)
					copy(nb, nm)
					names[i] = string(nb)
				}
			}
			alt_cs, _, _ := resolve_color_space(eng, v.items[2], depth + 1, allow_default = allow_default, is_inline = is_inline)
			fn, ferr := parse_pdf_function(eng.doc, v.items[3], nil, 0, eng.allocator)
			if ferr == .None && fn != nil {
				append(&eng.owned_funcs, fn)
			} else {
				fn = nil
			}
			t_proc, t_ctx := gfx.Tint_Transform_Proc(nil), rawptr(nil)
			if fn != nil {
				t_proc, t_ctx = pdf_function_as_tint_proc(fn)
			}
			cs_ptr, _ := new(gfx.Color_Space, eng.arena_alloc)
			cs_ptr^ = gfx.Color_Space{
				kind = .DeviceN,
				devicen = gfx.DeviceN_Params{
					names          = names,
					alternate      = alt_cs,
					tint_proc      = t_proc,
					tint_user_data = t_ctx,
				},
			}
			return cs_ptr, false, nil
		}
	case bool, i64, f64, pdf.Pdf_String, pdf.Dict, pdf.Stream_Ref, pdf.Obj_Ref:
	}

	return &gfx.DEVICE_GRAY_CS, false, nil
}

@(private)
read_vec3 :: proc(eng: ^Engine_Context, d: pdf.Dict, key: string, def: [3]f64) -> [3]f64 {
	obj, has := pdf.dict_get(d, key)
	if !has {
		return def
	}
	r_obj, _, ok := resolve_to_arena(eng, obj)
	if !ok {
		return def
	}
	arr, is_arr := r_obj.(pdf.Array)
	if !is_arr || len(arr.items) < 3 {
		return def
	}
	out := def
	for i in 0..<3 {
		if v, ok_v := pdf.obj_as_f64(arr.items[i]); ok_v && gfx.is_finite_f64(v) {
			out[i] = v
		}
	}
	return out
}

@(private)
read_vec4 :: proc(eng: ^Engine_Context, d: pdf.Dict, key: string, def: [4]f64) -> [4]f64 {
	obj, has := pdf.dict_get(d, key)
	if !has {
		return def
	}
	r_obj, _, ok := resolve_to_arena(eng, obj)
	if !ok {
		return def
	}
	arr, is_arr := r_obj.(pdf.Array)
	if !is_arr || len(arr.items) < 4 {
		return def
	}
	out := def
	for i in 0..<4 {
		if v, ok_v := pdf.obj_as_f64(arr.items[i]); ok_v && gfx.is_finite_f64(v) {
			out[i] = v
		}
	}
	return out
}

@(private)
read_mat3 :: proc(eng: ^Engine_Context, d: pdf.Dict, key: string, def: [9]f64) -> [9]f64 {
	obj, has := pdf.dict_get(d, key)
	if !has {
		return def
	}
	r_obj, _, ok := resolve_to_arena(eng, obj)
	if !ok {
		return def
	}
	arr, is_arr := r_obj.(pdf.Array)
	if !is_arr || len(arr.items) < 9 {
		return def
	}
	out := def
	for i in 0..<9 {
		if v, ok_v := pdf.obj_as_f64(arr.items[i]); ok_v && gfx.is_finite_f64(v) {
			out[i] = v
		}
	}
	return out
}

@(private)
read_matrix_2d :: proc(eng: ^Engine_Context, d: pdf.Dict, key: string, def := gfx.MATRIX_IDENTITY) -> gfx.Matrix_2D {
	obj, has := pdf.dict_get(d, key)
	if !has {
		return def
	}
	r_obj, _, ok := resolve_to_arena(eng, obj)
	if !ok {
		return def
	}
	arr, is_arr := r_obj.(pdf.Array)
	if !is_arr || len(arr.items) < 6 {
		return def
	}
	vals: [6]f64
	for i in 0..<6 {
		v, ok_v := pdf.obj_as_f64(arr.items[i])
		if !ok_v || !gfx.is_finite_f64(v) {
			return def
		}
		vals[i] = v
	}
	return gfx.Matrix_2D{vals[0], vals[1], vals[2], vals[3], vals[4], vals[5]}
}

@(private)
read_rect_f64 :: proc(eng: ^Engine_Context, d: pdf.Dict, key: string) -> (r: gfx.Rect_F64, ok: bool) {
	obj, has := pdf.dict_get(d, key)
	if !has {
		return {}, false
	}
	r_obj, _, ok_r := resolve_to_arena(eng, obj)
	if !ok_r {
		return {}, false
	}
	arr, is_arr := r_obj.(pdf.Array)
	if !is_arr || len(arr.items) < 4 {
		return {}, false
	}
	v0, ok0 := pdf.obj_as_f64(arr.items[0])
	v1, ok1 := pdf.obj_as_f64(arr.items[1])
	v2, ok2 := pdf.obj_as_f64(arr.items[2])
	v3, ok3 := pdf.obj_as_f64(arr.items[3])
	if !ok0 || !ok1 || !ok2 || !ok3 {
		return {}, false
	}
	return gfx.rect_normalize(gfx.Rect_F64{v0, v1, v2, v3}), true
}

// ---------- Shading Parsing ----------

@(private)
parse_shading_desc :: proc(eng: ^Engine_Context, sh_obj: pdf.Object) -> (^raster.Shading_Desc, bool) {
	r_obj, owner, ok_r := resolve_to_arena(eng, sh_obj)
	if !ok_r {
		return nil, false
	}
	if owner.num != 0 {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		if cached, hit := eng.shading_cache[ref_key]; hit {
			return cached, true
		}
	}
	dict: pdf.Dict
	stm: pdf.Stream_Ref
	is_stm := false
	switch v in r_obj {
	case pdf.Dict:
		dict = v
	case pdf.Stream_Ref:
		dict = v.dict
		stm = v
		is_stm = true
	case bool, i64, f64, pdf.Name, pdf.Pdf_String, pdf.Array, pdf.Obj_Ref:
		return nil, false
	}

	st_i64, has_st := pdf.dict_get_int(dict, "ShadingType")
	if !has_st || st_i64 < 1 || st_i64 > 7 {
		return nil, false
	}

	cs_obj, has_cs := pdf.dict_get(dict, "ColorSpace")
	if !has_cs {
		return nil, false
	}
	cs, is_pat, _ := resolve_color_space(eng, cs_obj)
	if is_pat || cs == nil {
		return nil, false
	}

	desc, _ := new(raster.Shading_Desc, eng.arena_alloc)
	desc^ = raster.Shading_Desc{
		shading_type = raster.Shading_Type(st_i64),
		color_space  = cs,
		sh_matrix    = gfx.MATRIX_IDENTITY,
		domain_2d    = {0, 1, 0, 1},
		domain_1d    = {0, 1},
		extend       = {false, false},
	}

	if bbox, has_bb := read_rect_f64(eng, dict, "BBox"); has_bb {
		desc.has_bbox = true
		desc.bbox = bbox
	}
	if bg_obj, has_bg := pdf.dict_get(dict, "Background"); has_bg {
		bg_vals, ok_bg := parse_f64_array(eng.doc, bg_obj, gfx.MAX_COLOR_COMPONENTS, context.temp_allocator)
		if ok_bg {
			desc.has_background = true
			desc.background = gfx.color_value_slice(bg_vals)
			delete(bg_vals, context.temp_allocator)
		}
	}
	if aa, has_aa := pdf.dict_get_bool(dict, "AntiAlias"); has_aa {
		desc.anti_alias = aa
	}

	// Optional /Function (required for Types 1-3, optional for 4-7; note array of 1-out functions supported via stitching/wrapper!)
	if fn_obj, has_fn := pdf.dict_get(dict, "Function"); has_fn {
		if f_resolved, _, ok_fr := resolve_to_arena(eng, fn_obj); ok_fr {
			if f_arr, is_arr := f_resolved.(pdf.Array); is_arr && len(f_arr.items) > 0 {
				if len(f_arr.items) > gfx.MAX_COLOR_COMPONENTS {
					return nil, false
				}
				// Array of functions -> combine outputs sequentially!
				n_cs := gfx.color_space_num_components(cs)
				Multi_Fn_Ctx :: struct {
					subs:   []^Pdf_Function,
					n_out:  int,
				}
				mctx, _ := new(Multi_Fn_Ctx, eng.arena_alloc)
				subs := make([]^Pdf_Function, len(f_arr.items), eng.arena_alloc)
				out_sum := 0
				for item, i in f_arr.items {
					pf, ferr := parse_pdf_function(eng.doc, item, nil, 0, eng.allocator)
					if ferr != .None {
						return nil, false
					}
					append(&eng.owned_funcs, pf)
					out_sum += pf.num_outputs
					if out_sum > gfx.MAX_COLOR_COMPONENTS {
						return nil, false
					}
					subs[i] = pf
				}
				if out_sum < n_cs {
					return nil, false
				}
				mctx.subs = subs
				mctx.n_out = n_cs
				multi_shading_eval :: proc(in_vals: []f64, out_vals: []f64, raw: rawptr) -> bool {
					mc := (^Multi_Fn_Ctx)(raw)
					pos := 0
					for sub in mc.subs {
						if pos >= len(out_vals) || pos + sub.num_outputs > len(out_vals) {
							return false
						}
						if !eval_pdf_function(sub, in_vals, out_vals[pos : pos + sub.num_outputs]) {
							return false
						}
						pos += sub.num_outputs
					}
					return true
				}
				multi_shading_batch_eval :: proc(
					in_vals: []f64,
					out_vals: []f64,
					n_samples: int,
					raw: rawptr,
					worker_scratch: ^rawptr,
					scratch_alloc: mem.Allocator,
				) -> bool {
					mc := (^Multi_Fn_Ctx)(raw)
					if mc == nil || n_samples <= 0 || len(mc.subs) == 0 {
						return false
					}
					if len(mc.subs) == 1 && mc.subs[0].num_outputs == mc.n_out {
						return eval_pdf_function_batch(mc.subs[0], in_vals, out_vals, n_samples, worker_scratch, scratch_alloc)
					}
					max_sub_out := 1
					for sub in mc.subs {
						if sub.num_outputs > max_sub_out {
							max_sub_out = sub.num_outputs
						}
					}
					sub_out := make([]f64, n_samples * max_sub_out, scratch_alloc)
					defer delete(sub_out, scratch_alloc)
					pos := 0
					for sub in mc.subs {
						if pos + sub.num_outputs > mc.n_out {
							return false
						}
						if !eval_pdf_function_batch(sub, in_vals, sub_out[:n_samples * sub.num_outputs], n_samples, worker_scratch, scratch_alloc) {
							return false
						}
						so := sub.num_outputs
						for s in 0..<n_samples {
							copy(out_vals[s * mc.n_out + pos : s * mc.n_out + pos + so], sub_out[s * so : (s + 1) * so])
						}
						pos += so
					}
					return true
				}
				desc.fn = multi_shading_eval
				desc.fn_ctx = mctx
				desc.batch_fn = multi_shading_batch_eval
			} else {
				pf, ferr := parse_pdf_function(eng.doc, fn_obj, nil, 0, eng.allocator)
				if ferr != .None {
					return nil, false
				}
				append(&eng.owned_funcs, pf)
				desc.fn, desc.fn_ctx = pdf_function_as_shading_fn(pf)
				desc.batch_fn, _ = pdf_function_as_batch_shading_fn(pf)
				if desc.shading_type == .Function {
					if gfn, _, gok := pdf_function_as_raa_grid_fn(pf); gok {
						desc.grid_fn = gfn
					}
				}
			}
		}
	}

	switch desc.shading_type {
	case .Function:
		desc.sh_matrix = read_matrix_2d(eng, dict, "Matrix", gfx.MATRIX_IDENTITY)
		desc.domain_2d = read_vec4(eng, dict, "Domain", {0, 1, 0, 1})

	case .Axial, .Radial:
		if coords_obj, has_c := pdf.dict_get(dict, "Coords"); has_c {
			c_arr, ok_c := parse_f64_array(eng.doc, coords_obj, 6, context.temp_allocator)
			if !ok_c {
				return nil, false
			}
			defer delete(c_arr, context.temp_allocator)
			need := 4 if desc.shading_type == .Axial else 6
			if len(c_arr) < need {
				return nil, false
			}
			for i in 0..<need {
				desc.coords[i] = c_arr[i]
			}
		} else {
			return nil, false
		}
		if dom_obj, has_d := pdf.dict_get(dict, "Domain"); has_d {
			d_arr, ok_d := parse_f64_array(eng.doc, dom_obj, 2, context.temp_allocator)
			if ok_d && len(d_arr) >= 2 {
				desc.domain_1d = {d_arr[0], d_arr[1]}
			}
			delete(d_arr, context.temp_allocator)
		}
		if ext_obj, has_e := pdf.dict_get(dict, "Extend"); has_e {
			if e_res, _, ok_er := resolve_to_arena(eng, ext_obj); ok_er {
				if e_arr, is_arr := e_res.(pdf.Array); is_arr {
					if len(e_arr.items) >= 1 {
						if b0, ok0 := e_arr.items[0].(bool); ok0 { desc.extend[0] = b0 }
					}
					if len(e_arr.items) >= 2 {
						if b1, ok1 := e_arr.items[1].(bool); ok1 { desc.extend[1] = b1 }
					}
				}
			}
		}

	case .Free_Form_Gouraud, .Lattice_Gouraud, .Coons_Patch, .Tensor_Patch:
		if !is_stm {
			return nil, false
		}
		if bpc, ok_c := pdf.dict_get_int(dict, "BitsPerCoordinate"); ok_c {
			desc.bits_per_coord = u8(clamp(bpc, 0, 255))
		}
		if bpcomp, ok_m := pdf.dict_get_int(dict, "BitsPerComponent"); ok_m {
			desc.bits_per_comp = u8(clamp(bpcomp, 0, 255))
		}
		if desc.shading_type == .Lattice_Gouraud {
			if vpr, ok_v := pdf.dict_get_int(dict, "VerticesPerRow"); ok_v && vpr >= 0 {
				desc.vertices_per_row = u64(vpr)
			}
		} else {
			if bpf, ok_f := pdf.dict_get_int(dict, "BitsPerFlag"); ok_f {
				desc.bits_per_flag = u8(clamp(bpf, 0, 255))
			}
		}
		if dec_obj, has_dec := pdf.dict_get(dict, "Decode"); has_dec {
			dec_arr, ok_dec := parse_f64_array(eng.doc, dec_obj, 2 * (2 + gfx.MAX_COLOR_COMPONENTS), eng.arena_alloc)
			if ok_dec {
				desc.decode = dec_arr
			}
		}
		// Stream-decimate giant Type 5 lattices directly through FlateDecode to avoid
		// materializing 100+ MB compressed + uncompressed buffers in RSS.
		if desc.shading_type == .Lattice_Gouraud {
			if dec_bytes, ok_dec_s := decode_giant_lattice_streaming(eng, stm, owner, desc); ok_dec_s {
				append(&eng.owned_byte_bufs, dec_bytes)
				desc.stream_data = dec_bytes
			}
		}
		if len(desc.stream_data) == 0 {
			// Decode mesh streams on eng.allocator (heap) instead of eng.arena_alloc (virtual.Arena)
			// so Flate/Predictor buffer growth does not leak 2x-4x high-water marks in the arena!
			stm_bytes, ok_stm := decode_pdf_stream_via_codec(eng.doc, stm, owner, int(eng.doc.opts.max_stream_unpack), eng.allocator)
			if ok_stm {
				append(&eng.owned_byte_bufs, stm_bytes)
				desc.stream_data = stm_bytes
			}
		}
	}

	if owner.num != 0 {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		eng.shading_cache[ref_key] = desc
	}
	return desc, true
}

