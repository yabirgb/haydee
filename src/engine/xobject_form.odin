package haydee_engine

import "base:runtime"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import common "../common"
import pdf "../pdf"
import gfx "../gfx"
import ir "../ir"
import raster "../raster"

// ---------- Form XObjects & Tiling Patterns ----------

@(private)
Stream_Exec_Frame :: struct {
	csr:              Content_Stream_Reader,
	operands:         [dynamic]Content_Token,
	tok_mark:         virtual.Arena_Temp,
	tok_arena_dirty:  bool,
	bx_depth:         int,
	is_form:          bool,
	track_active:     bool,
	owner:            pdf.Obj_Ref,
	ref_key:          u64,
	pushed_res:            bool,
	has_group:             bool,
	pre_form_gstate_depth: int,
	min_gstate_depth:      int,
	cmds_before_body:      int,
	has_replay:       bool,
	replay_tokens:    []Content_Token,
	replay_idx:       int,
	recording:        bool,
	record_tokens:    [dynamic]Content_Token,
	record_aborted:   bool,
	hit_eof:          bool,
}

@(private)
finish_stream_exec_frame :: proc(eng: ^Engine_Context, f: ^Stream_Exec_Frame) {
	if f == nil {
		return
	}
	virtual.arena_temp_end(f.tok_mark)
	delete(f.operands)
	if !f.has_replay {
		if f.recording && !f.record_aborted && f.hit_eof && f.owner.num != 0 && f.ref_key != 0 {
			if _, already := eng.form_token_cache[f.ref_key]; !already {
				toks_slice := make([]Content_Token, len(f.record_tokens), eng.arena_alloc)
				copy(toks_slice, f.record_tokens[:])
				eng.form_token_cache[f.ref_key] = toks_slice
				eng.total_cached_form_tokens += len(toks_slice)
			}
		}
		delete(f.record_tokens)
		content_stream_reader_destroy(&f.csr)
	}
	if f.is_form {
		if eng.ledger != nil && f.owner.num != 0 && !f.has_group && eng.oc_hidden_depth == 0 && int(eng.ledger.prim_count) == f.cmds_before_body {
			eng.empty_forms[f.ref_key] = true
		}
		if f.has_group {
			// Restore inner group clips (and any unbalanced q inside the group) before End_Group
			// so the group composites through the outer + /BBox clip, not the innermost body clip (cebolla_v1).
			for len(eng.gstate_stack.items) > f.pre_form_gstate_depth + 1 {
				pop_graphics_state(eng)
			}
			if eng.group_depth > 0 {
				eng.group_depth -= 1
			}
			emit_ir_group_end(eng)
		}
		if f.pushed_res {
			pop_resources(eng)
		}
		pop(&eng.base_ctm_stack)
		for len(eng.gstate_stack.items) > f.pre_form_gstate_depth {
			pop_graphics_state(eng)
		}
		if f.track_active && f.owner.num != 0 && len(eng.active_xobjects) > 0 {
			pop(&eng.active_xobjects)
		}
	}
	free(f, eng.allocator)
}

@(private)
render_form_offscreen_rgba :: proc(
	eng: ^Engine_Context,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	bbox: gfx.Rect_F64,
	tex_w, tex_h: int,
	has_group, isolated, knockout: bool,
	skip_group_wrap := false,
) -> (pixels_u8: []u8, saw_non_normal_bm: bool, is_empty: bool, ok: bool) {
	if tex_w <= 0 || tex_h <= 0 || !engine_arena_within_budget(eng) {
		return nil, false, false, false
	}
	bw := bbox.x1 - bbox.x0
	bh := bbox.y1 - bbox.y0
	if bw <= 1e-12 || bh <= 1e-12 {
		return nil, false, true, true
	}

	if gfx.gstate_push(&eng.gstate_stack) != .None {
		return nil, false, false, false
	}
	top_ef := eng.eng_frames[len(eng.eng_frames) - 1]
	top_ef.has_smask = false
	top_ef.smask_id = 0
	top_ef.raster_smask_id = 0
	top_ef.smask_dict = {}
	append(&eng.eng_frames, top_ef)

	off_ir_arena: common.Page_IR_Arena
	if common.page_ir_arena_init(&off_ir_arena) != nil {
		if len(eng.eng_frames) > 1 { pop(&eng.eng_frames) }
		_ = gfx.gstate_pop(&eng.gstate_stack)
		return nil, false, false, false
	}
	off_ledger: ir.Display_Ledger
	if ir.ledger_init(&off_ledger, &off_ir_arena, common.Rect{0, 0, f64(tex_w), f64(tex_h)}, f64(tex_h), skip_tile_bucketing = true) != .None {
		common.page_ir_arena_destroy(&off_ir_arena)
		if len(eng.eng_frames) > 1 { pop(&eng.eng_frames) }
		_ = gfx.gstate_pop(&eng.gstate_stack)
		return nil, false, false, false
	}

	saved_ledger := eng.ledger
	eng.ledger = &off_ledger
	saved_tile_ledger := eng.tile_ledger
	eng.tile_ledger = nil
	saved_clip_stack := eng.ir_clip_stack
	eng.ir_clip_stack = make([dynamic]u32, 0, 16, runtime.heap_allocator())
	append(&eng.ir_clip_stack, ir.CLIP_NONE)
	saved_ctm_valid := eng.last_ir_ctm_valid
	saved_ctm, saved_id := eng.last_ir_ctm, eng.last_ir_ctm_id
	eng.last_ir_ctm_valid = false
	saved_sink := eng.sink
	eng.sink = nil
	saved_pb := eng.path_builder
	raster.path_builder_init(&eng.path_builder, runtime.heap_allocator())
	saved_ts := push_isolated_text_state(eng)
	defer pop_isolated_text_state(eng, saved_ts)
	saved_cur_pt := eng.cur_pt
	saved_sub := eng.subpath_start
	saved_has_pt := eng.has_cur_pt
	saved_clip := eng.pending_clip
	saved_oc_hidden := eng.oc_hidden_depth
	eng.cur_pt = {}
	eng.subpath_start = {}
	eng.has_cur_pt = false
	eng.pending_clip = .None
	eng.oc_hidden_depth = 0

	pushed_conv := false
	if owner.num != 0 {
		append(&eng.converging_forms, owner)
		pushed_conv = true
	}
	pushed_act := false
	if owner.num != 0 {
		append(&eng.active_xobjects, owner)
		pushed_act = true
	}

	sx := f64(tex_w) / bw
	sy := f64(tex_h) / bh
	off_ctm := gfx.Matrix_2D{sx, 0, 0, -sy, -bbox.x0 * sx, bbox.y1 * sy}
	gs := gfx.gstate_current(&eng.gstate_stack)
	gs.ctm = off_ctm
	gs.clip_bbox = gfx.Rect_F64{0, 0, f64(tex_w), f64(tex_h)}
	gs.alpha_fill = 1.0
	gs.alpha_stroke = 1.0
	gs.blend_mode = .Normal
	append(&eng.base_ctm_stack, off_ctm)

	pushed_res := false
	if res_obj, has_res := pdf.dict_get(stm.dict, "Resources"); has_res {
		if r_res, _, ok_r := resolve_to_arena(eng, res_obj); ok_r {
			if r_dict, is_d := r_res.(pdf.Dict); is_d {
				push_resources(eng, r_dict)
				pushed_res = true
			}
		}
	}

	defer {
		if pushed_res {
			pop_resources(eng)
		}
		pop(&eng.base_ctm_stack)
		if pushed_act && len(eng.active_xobjects) > 0 {
			pop(&eng.active_xobjects)
		}
		if pushed_conv && len(eng.converging_forms) > 0 {
			pop(&eng.converging_forms)
		}
		eng.oc_hidden_depth = saved_oc_hidden
		eng.pending_clip = saved_clip
		eng.has_cur_pt = saved_has_pt
		eng.subpath_start = saved_sub
		eng.cur_pt = saved_cur_pt
		raster.path_builder_destroy(&eng.path_builder)
		eng.path_builder = saved_pb
		eng.sink = saved_sink
		delete(eng.ir_clip_stack)
		eng.ir_clip_stack = saved_clip_stack
		eng.last_ir_ctm_valid = saved_ctm_valid
		eng.last_ir_ctm, eng.last_ir_ctm_id = saved_ctm, saved_id
		eng.tile_ledger = saved_tile_ledger
		eng.ledger = saved_ledger
		common.page_ir_arena_destroy(&off_ir_arena)
		if len(eng.eng_frames) > 1 {
			pop(&eng.eng_frames)
		}
		_ = gfx.gstate_pop(&eng.gstate_stack)
	}

	use_grp := has_group && !skip_group_wrap
	if use_grp {
		emit_ir_group_begin(eng, isolated, knockout, 1.0, .Normal, common.Rect{0, 0, f64(tex_w), f64(tex_h)})
	}
	clip_path := make_arena_rect_path(eng.arena_alloc, bbox.x0, bbox.y0, bw, bh)
	emit_ir_clip_cmd(eng, clip_path, .Non_Zero, 1.0, off_ctm)
	draw_base := int(off_ledger.prim_count)

	form_target := pdf.Object(owner) if owner.num != 0 else pdf.Object(stm)
	exec_content_stream(eng, form_target)

	if use_grp {
		emit_ir_group_end(eng)
	}

	has_draw := false
	cur := ir.ledger_iter_prims(&off_ledger)
	for {
		v, ok_v := ir.ledger_prim_cursor_next(&cur)
		if !ok_v {
			break
		}
		if int(v.z_order) < draw_base {
			continue
		}
		#partial switch v.kind {
		case .Begin_Group:
			if gd, ok_g := ir.ledger_get_group(&off_ledger, v.payload_id); ok_g {
				if !gd.isolated || gd.blend_mode != .Normal {
					saw_non_normal_bm = true
				}
			}
		case .Path_Fill, .Path_Stroke, .Shading, .Fill_Pattern, .Glyph_Run, .Image:
			has_draw = true
			if v.style_id != ir.STYLE_NONE {
				if st, ok_s := ir.ledger_get_style(&off_ledger, v.style_id); ok_s && st.blend_mode != .Normal {
					saw_non_normal_bm = true
				}
			}
		}
	}
	if !has_draw {
		return nil, saw_non_normal_bm, true, true
	}

	heap := runtime.heap_allocator()
	fb: raster.Framebuffer
	if raster.framebuffer_alloc(&fb, tex_w, tex_h, .Straight_RGBA8, heap) != .None {
		return nil, saw_non_normal_bm, false, false
	}
	defer raster.framebuffer_destroy(&fb, heap)

	cfg := raster.Band_Config{
		band_height  = tex_h,
		thread_count = 1,
		clear_color  = {0, 0, 0, 0},
	}
	if _, rerr := raster.render_ledger_parallel(&fb, &off_ledger, cfg); rerr != .None {
		return nil, saw_non_normal_bm, false, false
	}

	out_len := tex_w * tex_h * 4
	out_px, perr := make([]u8, out_len, heap)
	if perr != .None {
		return nil, saw_non_normal_bm, false, false
	}
	copy(out_px, fb.pixels[:out_len])
	return out_px, saw_non_normal_bm, false, true
}

@(private)
bucket_form_raster_dim :: #force_inline proc "contextless" (px: f64) -> int {
	t := int(math.ceil(px * 2.0))
	if t <= 16 { return 16 }
	if t <= 32 { return 32 }
	if t <= 64 { return 64 }
	return 128
}

@(private)
push_form_xobject_frame :: proc(
	eng: ^Engine_Context,
	frames: ^[dynamic]^Stream_Exec_Frame,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	force_no_group := false,
	track_active := false,
) -> bool {
	cur_prims := int(eng.ledger.prim_count) if eng.ledger != nil else 0
	if len(eng.active_xobjects) >= MAX_XOBJECT_DEPTH || cur_prims >= MAX_RENDER_CMDS || !engine_arena_within_budget(eng) {
		return false
	}
	ref_key := (u64(owner.num) << 16) | u64(owner.gen)
	if track_active && owner.num != 0 {
		if ref_in_obj_list(eng.active_xobjects[:], owner) {
			return false
		}
	}
	if owner.num != 0 && eng.oc_hidden_depth == 0 {
		if is_empty, ok_emp := eng.empty_forms[ref_key]; ok_emp && is_empty {
			return false
		}
	}
	if eng.executed_form_calls >= MAX_EXECUTED_FORM_CALLS {
		return false
	}
	if eng.group_depth > 0 && eng.group_prim_count >= MAX_GROUP_PRIMS {
		return false
	}

	mat := read_matrix_2d(eng, stm.dict, "Matrix", gfx.MATRIX_IDENTITY)
	gs_cur := gfx.gstate_current(&eng.gstate_stack)
	next_ctm := gfx.matrix_multiply(mat, gs_cur.ctm)
	bbox, has_bb := read_rect_f64(eng, stm.dict, "BBox")
	dev_bb: gfx.Rect_F64
	if has_bb {
		dev_bb = gfx.matrix_transform_rect(next_ctm, bbox)
		if !gfx.is_finite_f64(dev_bb.x0) || !gfx.is_finite_f64(dev_bb.y0) ||
		   !gfx.is_finite_f64(dev_bb.x1) || !gfx.is_finite_f64(dev_bb.y1) ||
		   gfx.rect_is_empty(dev_bb) {
			return false
		}
		if len(eng.active_patterns) == 0 && gfx.rect_is_empty(gfx.rect_intersect(dev_bb, gs_cur.clip_bbox)) {
			return false
		}
	}

	has_group := false
	cmyk_group := false
	isolated := false
	knockout := false
	if !force_no_group {
		if grp_obj, has_grp := pdf.dict_get(stm.dict, "Group"); has_grp {
			if g_res, _, ok_gr := resolve_to_arena(eng, grp_obj); ok_gr {
				if g_dict, is_gd := g_res.(pdf.Dict); is_gd {
					isolated, _ = pdf.dict_get_bool(g_dict, "I")
					knockout, _ = pdf.dict_get_bool(g_dict, "K")
					has_group = true
					cs, _ := resolved_name(eng, g_dict, "CS")
					cmyk_group = isolated && !knockout && cs == "DeviceCMYK"
				}
			}
		}
	}

	if owner.num != 0 {
		eng.form_call_counts[ref_key] = eng.form_call_counts[ref_key] + 1
	}

	can_cache_form := has_bb && owner.num != 0 && !force_no_group &&
		len(eng.active_patterns) == 0 && eng.oc_hidden_depth == 0 &&
		!ref_in_obj_list(eng.converging_forms[:], owner)
	if can_cache_form {
		bw := bbox.x1 - bbox.x0
		bh := bbox.y1 - bbox.y0
		if bw <= 1e-12 || bh <= 1e-12 {
			return false
		}
		px_w := math.hypot(next_ctm.a * bw, next_ctm.b * bw)
		px_h := math.hypot(next_ctm.c * bh, next_ctm.d * bh)
		max_local_dim := max(px_w, px_h)
		max_dev_dim := max(dev_bb.x1 - dev_bb.x0, dev_bb.y1 - dev_bb.y0)
		col_key := pack_outer_gstate_color_key(gs_cur)

		// 1. Subpixel Form Convergence Cache (<= 0.5 px): render once onto 32x32, emit 1 rect (or cull if empty).
		if max_local_dim <= SUBPIXEL_FORM_THRESHOLD && max_dev_dim <= SUBPIXEL_FORM_THRESHOLD {
			skey := Subpixel_Form_Key{ref_key = ref_key, color_key = col_key, line_width = gs_cur.line_width, default_cs = current_default_cs_key(eng)}
			conv, hit_sub := eng.form_subpixel_cache[skey]
			if !hit_sub {
				px_u8, saw_non_norm, is_empty, ok_sub := render_form_offscreen_rgba(
					eng, stm, owner, bbox, SUBPIXEL_FORM_SAMPLE_RES, SUBPIXEL_FORM_SAMPLE_RES,
					has_group, isolated, knockout,
				)
				if ok_sub {
					defer if px_u8 != nil { delete(px_u8, runtime.heap_allocator()) }
					if is_empty {
						conv = Converged_Form_Color{non_empty = false}
						eng.form_subpixel_cache[skey] = conv
						hit_sub = true
					} else if !saw_non_norm || (has_group && isolated) {
						n_px := SUBPIXEL_FORM_SAMPLE_RES * SUBPIXEL_FORM_SAMPLE_RES
						sum_pr, sum_pg, sum_pb, sum_pa := 0.0, 0.0, 0.0, 0.0
						for pi in 0..<n_px {
							off := pi * 4
							a := f64(px_u8[off + 3]) / 255.0
							sum_pa += a
							sum_pr += (f64(px_u8[off + 0]) / 255.0) * a
							sum_pg += (f64(px_u8[off + 1]) / 255.0) * a
							sum_pb += (f64(px_u8[off + 2]) / 255.0) * a
						}
						mean_a := sum_pa / f64(n_px)
						if mean_a > 1e-6 {
							conv = Converged_Form_Color{
								rgba = gfx.RGBA_F64{
									gfx.clamp01(sum_pr / sum_pa),
									gfx.clamp01(sum_pg / sum_pa),
									gfx.clamp01(sum_pb / sum_pa),
									gfx.clamp01(mean_a),
								},
								non_empty = true,
							}
						} else {
							conv = Converged_Form_Color{non_empty = false}
						}
						eng.form_subpixel_cache[skey] = conv
						hit_sub = true
					}
				}
			}
			if hit_sub {
				gs_cur = gfx.gstate_current(&eng.gstate_stack)
				if !conv.non_empty || gs_cur.alpha_fill <= 0.0 {
					return false
				}
				ensure_smask_synced(eng)
				gs_cur = gfx.gstate_current(&eng.gstate_stack)
				emit_c := conv.rgba
				emit_c.a = gfx.clamp01(emit_c.a * gs_cur.alpha_fill)
				rpath := make_arena_rect_path(eng.arena_alloc, bbox.x0, bbox.y0, bw, bh)
				emit_ir_path_draw(eng, rpath, .Path_Fill, .Non_Zero, gs_cur, next_ctm, &emit_c)
				return false
			}
		}

		// 2. Cross-Page Shared Form Raster Cache (e.g. pergamino /Al3 cenefa, headers, slide masters).
		// Only activates when a Form XObject was already seen on a PREVIOUS page (page_epoch differs),
		// so single-page documents (including hostile do_millon / grupos_diminutos) never hit this path.
		if eng.session_image_cache != nil && len(eng.active_xobjects) == 0 &&
		   abs(next_ctm.b) < 1e-6 && abs(next_ctm.c) < 1e-6 &&
		   px_w >= 8.0 && px_h >= 8.0 {
			tex_w := int(math.round(px_w))
			tex_h := int(math.round(px_h))
			if tex_w > 0 && tex_h > 0 && tex_w * tex_h <= 2_000_000 {
				sc := eng.session_image_cache
				last_ep := sc.form_last_epoch[ref_key]
				cross_page := last_ep != 0 && last_ep != sc.page_epoch
				if last_ep == 0 {
					sc.form_last_epoch[ref_key] = sc.page_epoch
				}
				skey := Form_Raster_Key{ref_key = ref_key, tex_w = tex_w, tex_h = tex_h, color_key = col_key, line_width = gs_cur.line_width, default_cs = current_default_cs_key(eng)}
				cached_sess, hit_sess := sc.form_entries[skey]
				if !hit_sess && cross_page && len(sc.owned_form_samps) < SESSION_FORM_CACHE_MAX_ENTRIES {
					need_bytes := tex_w * tex_h * 4
					if sc.form_total_bytes + need_bytes <= SESSION_FORM_CACHE_MAX_BYTES {
						px_u8, saw_non_norm, is_empty, ok_sc := render_form_offscreen_rgba(
							eng, stm, owner, bbox, tex_w, tex_h,
							has_group, isolated, knockout,
						)
						if ok_sc {
							defer if px_u8 != nil { delete(px_u8, runtime.heap_allocator()) }
							if is_empty {
								sc.form_entries[skey] = nil
								cached_sess = nil
								hit_sess = true
							} else if !saw_non_norm || (has_group && isolated) {
								u8_buf, aerr := make([]u8, need_bytes, sc.allocator)
								if aerr == .None {
									copy(u8_buf, px_u8[:need_bytes])
									has_any_alpha := false
									for pi in 0..<(tex_w * tex_h) {
										if u8_buf[pi * 4 + 3] < 255 {
											has_any_alpha = true
											break
										}
									}
									samp, serr := new(Image_Sampler_Ctx, sc.allocator)
									if serr == .None {
										samp^ = Image_Sampler_Ctx{
											width       = tex_w,
											height      = tex_h,
											rgba_u8     = u8_buf,
											has_alpha   = has_any_alpha,
											interpolate = false,
										}
										append(&sc.owned_form_samps, samp)
										sc.form_entries[skey] = samp
										sc.form_total_bytes += need_bytes
										cached_sess = samp
										hit_sess = true
									} else {
										delete(u8_buf, sc.allocator)
									}
								}
							}
						}
					}
				}
				if hit_sess {
					gs_cur = gfx.gstate_current(&eng.gstate_stack)
					if cached_sess == nil || gs_cur.alpha_fill <= 0.0 {
						return false
					}
					saved_ctm := gs_cur.ctm
					gs_cur.ctm = gfx.matrix_multiply(gfx.Matrix_2D{bw, 0, 0, bh, bbox.x0, bbox.y0}, next_ctm)
					emit_image_commands(eng, cached_sess, false)
					gs_cur = gfx.gstate_current(&eng.gstate_stack)
					gs_cur.ctm = saved_ctm
					return false
				}
			}
		}

		// 3. Small / Self-Similar Form Raster Cache (collapses deep/repeated Form subtrees like 5-ary fractal).
		// Only activate for nested Form subtrees (depth >= 2) and never for hairline strokes (line_width == 0),
		// so direct page-level subpixel Forms (forms_motas) and hairline groups (grupos_linea_cero) render analytically.
		calls := eng.form_call_counts[ref_key]
		depth := len(eng.active_xobjects)
		should_cache_raster := depth >= 2 && gs_cur.line_width > 0.0 && (
			(max_local_dim <= SMALL_FORM_CACHE_MAX_DIM && (calls >= 2 || depth >= 3)) ||
			(max_local_dim <= 128.0 && calls >= 4))
		if should_cache_raster {
			tex_w := bucket_form_raster_dim(px_w)
			tex_h := bucket_form_raster_dim(px_h)
			rkey := Form_Raster_Key{ref_key = ref_key, tex_w = tex_w, tex_h = tex_h, color_key = col_key, line_width = gs_cur.line_width, default_cs = current_default_cs_key(eng)}
			cached_samp, hit_rc := eng.form_raster_cache[rkey]
			if !hit_rc {
				need_bytes := tex_w * tex_h * size_of(gfx.RGBA_F64)
				if eng.total_form_raster_bytes + need_bytes <= MAX_FORM_RASTER_BYTES {
					px_u8, saw_non_norm, is_empty, ok_rc := render_form_offscreen_rgba(
						eng, stm, owner, bbox, tex_w, tex_h,
						has_group, isolated, knockout,
					)
					if ok_rc {
						defer if px_u8 != nil { delete(px_u8, runtime.heap_allocator()) }
						if is_empty {
							eng.form_raster_cache[rkey] = nil
							cached_samp = nil
							hit_rc = true
						} else if !saw_non_norm || (has_group && isolated) {
							rgba_buf, aerr := make([]gfx.RGBA_F64, tex_w * tex_h, eng.allocator)
							if aerr == .None {
								has_any_alpha := false
								for pi in 0..<(tex_w * tex_h) {
									off := pi * 4
									a8 := px_u8[off + 3]
									if a8 < 255 {
										has_any_alpha = true
									}
									rgba_buf[pi] = gfx.RGBA_F64{
										f64(px_u8[off + 0]) / 255.0,
										f64(px_u8[off + 1]) / 255.0,
										f64(px_u8[off + 2]) / 255.0,
										f64(a8) / 255.0,
									}
								}
								append(&eng.owned_img_bufs, rgba_buf)
								eng.total_form_raster_bytes += need_bytes
								samp, _ := new(Image_Sampler_Ctx, eng.arena_alloc)
								samp^ = Image_Sampler_Ctx{
									width       = tex_w,
									height      = tex_h,
									rgba_pixels = rgba_buf,
									has_alpha   = has_any_alpha,
									interpolate = true,
								}
								eng.form_raster_cache[rkey] = samp
								cached_samp = samp
								hit_rc = true
							}
						}
					}
				}
			}
			if hit_rc {
				gs_cur = gfx.gstate_current(&eng.gstate_stack)
				if cached_samp == nil || gs_cur.alpha_fill <= 0.0 {
					return false
				}
				saved_ctm := gs_cur.ctm
				gs_cur.ctm = gfx.matrix_multiply(gfx.Matrix_2D{bw, 0, 0, bh, bbox.x0, bbox.y0}, next_ctm)
				emit_image_commands(eng, cached_samp, false)
				gs_cur = gfx.gstate_current(&eng.gstate_stack)
				gs_cur.ctm = saved_ctm
				return false
			}
		}
	}

	eng.executed_form_calls += 1
	if has_group {
		ensure_smask_synced(eng)
	}

	f, ferr := new(Stream_Exec_Frame, eng.allocator)
	if ferr != .None {
		return false
	}

	csr_ok := false
	has_replay := false
	replay_toks: []Content_Token = nil
	if owner.num != 0 {
		if cached_toks, hit := eng.form_token_cache[ref_key]; hit {
			has_replay = true
			replay_toks = cached_toks
			csr_ok = true
		} else {
			csr_ok = content_stream_reader_init(&f.csr, eng.doc, pdf.Object(owner), eng.allocator)
		}
	} else {
		csr_ok = content_stream_reader_init(&f.csr, eng.doc, pdf.Object(stm), eng.allocator)
	}
	if !csr_ok {
		free(f, eng.allocator)
		return false
	}

	pre_gstate_depth := len(eng.gstate_stack.items)
	if track_active && owner.num != 0 {
		append(&eng.active_xobjects, owner)
	}
	push_graphics_state(eng)
	gs := gfx.gstate_current(&eng.gstate_stack)
	_ = gfx.gstate_concat_ctm(gs, mat)

	// Push Form's base CTM for any Pattern inside this Form (ISO 32000-1 §8.7.2)
	append(&eng.base_ctm_stack, gs.ctm)

	// Inherit parent /Resources if Form omits /Resources
	pushed_res := false
	if res_obj, has_res := pdf.dict_get(stm.dict, "Resources"); has_res {
		if r_res, _, ok_r := resolve_to_arena(eng, res_obj); ok_r {
			if r_dict, is_d := r_res.(pdf.Dict); is_d {
				push_resources(eng, r_dict)
				pushed_res = true
			}
		}
	}

	if has_group {
		if eng.group_count >= MAX_GROUPS_PER_PAGE {
			if pushed_res { pop_resources(eng) }
			pop(&eng.base_ctm_stack)
			pop_graphics_state(eng)
			if track_active && owner.num != 0 && len(eng.active_xobjects) > 0 { pop(&eng.active_xobjects) }
			if !has_replay { delete(f.record_tokens); content_stream_reader_destroy(&f.csr) }
			free(f, eng.allocator)
			return false
		}
		eng.group_count += 1
		eng.group_depth += 1
		frame := &eng.eng_frames[len(eng.eng_frames)-1]
		frame.cmyk_group, frame.cmyk_opaque = cmyk_group, false
		ir_bb := common.Rect{dev_bb.x0, dev_bb.y0, dev_bb.x1, dev_bb.y1} if has_bb else (eng.ledger.bounds if eng.ledger != nil else common.RECT_EMPTY)
		emit_ir_group_begin(eng, isolated, knockout, gs.alpha_fill, gs.blend_mode, ir_bb)
		// Inside a transparency group, outer ca/BM belong to the group composite itself
		gs.alpha_fill = 1.0
		gs.alpha_stroke = 1.0
		gs.blend_mode = .Normal
	}

	if has_bb {
		if len(eng.active_patterns) == 0 {
			gs.clip_bbox = gfx.rect_intersect(gs.clip_bbox, dev_bb)
		}
		clip_path := make_arena_rect_path(eng.arena_alloc, bbox.x0, bbox.y0, bbox.x1 - bbox.x0, bbox.y1 - bbox.y0)
		emit_ir_clip_cmd(eng, clip_path, .Non_Zero, gs.flatness, gs.ctm)
	}
	if has_group {
		// Isolate inner Form body clips from the group's End_Group composite clip.
		push_graphics_state(eng)
	}

	cmds_before_body := int(eng.ledger.prim_count) if eng.ledger != nil else 0

	f.operands = make([dynamic]Content_Token, 0, 32, eng.allocator)
	f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
	f.is_form = true
	f.track_active = track_active
	f.owner = owner
	f.ref_key = ref_key
	f.pushed_res = pushed_res
	f.has_group = has_group
	f.pre_form_gstate_depth = pre_gstate_depth
	f.min_gstate_depth = len(eng.gstate_stack.items)
	f.cmds_before_body = cmds_before_body
	f.has_replay = has_replay
	f.replay_tokens = replay_toks
	if !has_replay && owner.num != 0 && eng.total_cached_form_tokens < MAX_TOTAL_CACHED_FORM_TOKS {
		f.recording = true
		f.record_tokens = make([dynamic]Content_Token, 0, 32, eng.allocator)
	}
	append(frames, f)
	return true
}

@(private)
exec_form_xobject :: proc(eng: ^Engine_Context, stm: pdf.Stream_Ref, owner: pdf.Obj_Ref, force_no_group := false) {
	frames := make([dynamic]^Stream_Exec_Frame, 0, 16, eng.allocator)
	if push_form_xobject_frame(eng, &frames, stm, owner, force_no_group = force_no_group, track_active = false) {
		exec_stream_frames_loop(eng, &frames)
	} else {
		delete(frames)
	}
}

@(private)
ledger_to_render_cmds_arena :: proc(l: ^ir.Display_Ledger, alloc: mem.Allocator) -> []raster.Render_Cmd {
	if l == nil || l.prim_count == 0 {
		return nil
	}
	ir_to_gfx_bm :: proc "contextless" (bm: ir.Blend_Mode) -> gfx.Blend_Mode {
		switch bm {
		case .Normal:      return .Normal
		case .Multiply:    return .Multiply
		case .Screen:      return .Screen
		case .Overlay:     return .Overlay
		case .Darken:      return .Darken
		case .Lighten:     return .Lighten
		case .Color_Dodge: return .Color_Dodge
		case .Color_Burn:  return .Color_Burn
		case .Hard_Light:  return .Hard_Light
		case .Soft_Light:  return .Soft_Light
		case .Difference:  return .Difference
		case .Exclusion:   return .Exclusion
		case .Hue:         return .Hue
		case .Saturation:  return .Saturation
		case .Color:       return .Color
		case .Luminosity:  return .Luminosity
		}
		return .Normal
	}
	mat_path :: proc(l: ^ir.Display_Ledger, pid: u32, alloc: mem.Allocator) -> raster.Path {
		pd, ok := ir.ledger_get_path(l, pid)
		if !ok || pd.verb_count == 0 {
			return {}
		}
		verbs := make([]raster.Path_Verb, pd.verb_count, alloc)
		pts := make([]gfx.Vec2, pd.point_count, alloc)
		for vi in 0..<pd.verb_count {
			if vb, ok_v := ir.ledger_get_path_verb(l, pd.verb_offset + vi); ok_v {
				verbs[vi] = raster.Path_Verb(vb)
			}
		}
		for pi in 0..<pd.point_count {
			if pt, ok_p := ir.ledger_get_path_point(l, pd.point_offset + pi); ok_p {
				pts[pi] = gfx.Vec2{pt.x, pt.y}
			}
		}
		return raster.Path{verbs = verbs, points = pts}
	}
	mat_ctm :: proc "contextless" (l: ^ir.Display_Ledger, cid: u32) -> gfx.Matrix_2D {
		if cid == ir.CTM_IDENTITY {
			return gfx.MATRIX_IDENTITY
		}
		if m, ok := ir.ledger_get_ctm(l, cid); ok {
			return gfx.Matrix_2D{m.a, m.b, m.c, m.d, m.e, m.f}
		}
		return gfx.MATRIX_IDENTITY
	}

	out := make([dynamic]raster.Render_Cmd, 0, int(l.prim_count), alloc)
	cur := ir.ledger_iter_prims(l)
	for {
		v, ok := ir.ledger_prim_cursor_next(&cur)
		if !ok {
			break
		}
		#partial switch v.kind {
		case .Save_State:
			append(&out, raster.Render_Cmd{kind = .Save_State})
		case .Restore_State:
			append(&out, raster.Render_Cmd{kind = .Restore_State})
		case .End_Group:
			append(&out, raster.Render_Cmd{kind = .End_Group})
		case .End_SMask:
			append(&out, raster.Render_Cmd{kind = .End_SMask})
		case .Clear_SMask:
			append(&out, raster.Render_Cmd{kind = .Clear_SMask})
		case .Begin_Group:
			if gd, ok_g := ir.ledger_get_group(l, v.payload_id); ok_g {
				append(&out, raster.Render_Cmd{
					kind        = .Begin_Group,
					isolated    = gd.isolated,
					knockout    = gd.knockout,
					group_alpha = f64(gd.alpha),
					blend_mode  = ir_to_gfx_bm(gd.blend_mode),
				})
			}
		case .Begin_SMask:
			if sm, ok_sm := ir.ledger_get_smask(l, v.payload_id); ok_sm {
				append(&out, raster.Render_Cmd{
					kind = .Begin_SMask,
					smask = gfx.Soft_Mask{
						kind         = .Alpha if sm.kind == .Alpha else .Luminosity,
						has_bc       = sm.has_bc,
						bc           = sm.bc,
						tr_proc      = gfx.Transfer_Proc(sm.tr_proc),
						tr_user_data = sm.tr_user_data,
					},
				})
			}
		case .Clip_Path:
			if cn, ok_c := ir.ledger_get_clip(l, v.payload_id); ok_c {
				append(&out, raster.Render_Cmd{
					kind     = .Clip_Path,
					path     = mat_path(l, cn.path_id, alloc),
					rule     = raster.Fill_Rule(cn.rule),
					ctm      = mat_ctm(l, cn.ctm_id),
					flatness = cn.flatness,
				})
			}
		case .Path_Fill, .Path_Stroke:
			st, _ := ir.ledger_get_style(l, v.style_id)
			p := mat_path(l, v.payload_id, alloc)
			ctm := mat_ctm(l, v.ctm_id)
			if v.kind == .Path_Fill {
				rule := raster.Fill_Rule.Non_Zero if .Non_Zero_Fill in v.flags else raster.Fill_Rule.Even_Odd
				append(&out, raster.Render_Cmd{
					kind           = .Fill_Path,
					path           = p,
					rule           = rule,
					ctm            = ctm,
					flatness       = st.flatness,
					color          = gfx.RGBA_F64{f64(st.fill_color[0]), f64(st.fill_color[1]), f64(st.fill_color[2]), f64(st.fill_color[3])},
					blend_mode     = ir_to_gfx_bm(st.blend_mode),
					alpha_is_shape = .Alpha_Is_Shape in v.flags || st.alpha_is_shape,
				})
			} else {
				dash_copy: []f64 = nil
				if st.dash_count > 0 {
					dash_copy = make([]f64, st.dash_count, alloc)
					for di in 0..<st.dash_count {
						if dv, ok_d := ir.ledger_get_dash(l, st.dash_start + di); ok_d {
							dash_copy[di] = dv
						}
					}
				}
				append(&out, raster.Render_Cmd{
					kind = .Stroke_Path,
					path = p,
					stroke_style = raster.Stroke_Style{
						line_width   = st.line_width,
						line_cap     = gfx.Line_Cap(st.line_cap),
						line_join    = gfx.Line_Join(st.line_join),
						miter_limit  = st.miter_limit,
						dash_pattern = dash_copy,
						dash_phase   = st.dash_offset,
					},
					ctm            = ctm,
					flatness       = st.flatness,
					color          = gfx.RGBA_F64{f64(st.stroke_color[0]), f64(st.stroke_color[1]), f64(st.stroke_color[2]), f64(st.stroke_color[3])},
					blend_mode     = ir_to_gfx_bm(st.blend_mode),
					alpha_is_shape = .Alpha_Is_Shape in v.flags || st.alpha_is_shape,
				})
			}
		case .Shading:
			if sd, ok_sd := ir.ledger_get_shading_draw(l, v.payload_id); ok_sd && sd.shading_ptr != nil {
				st, _ := ir.ledger_get_style(l, v.style_id)
				p := mat_path(l, sd.path_id, alloc) if sd.has_shape else raster.Path{}
				append(&out, raster.Render_Cmd{
					kind                 = .Fill_Shading,
					path                 = p,
					rule                 = raster.Fill_Rule(sd.rule),
					ctm                  = mat_ctm(l, v.ctm_id),
					flatness             = st.flatness,
					color                = gfx.RGBA_F64{0, 0, 0, f64(st.fill_color[3])},
					blend_mode           = ir_to_gfx_bm(st.blend_mode),
					alpha_is_shape       = .Alpha_Is_Shape in v.flags || st.alpha_is_shape,
					shading              = (^raster.Shading_Desc)(sd.shading_ptr),
					has_shading_shape    = sd.has_shape,
					has_pattern_base_ctm = sd.has_pattern_base_ctm,
					pattern_base_ctm     = gfx.Matrix_2D{sd.pattern_base_ctm.a, sd.pattern_base_ctm.b, sd.pattern_base_ctm.c, sd.pattern_base_ctm.d, sd.pattern_base_ctm.e, sd.pattern_base_ctm.f},
				})
			}
		case .Fill_Pattern:
			if pd, ok_pd := ir.ledger_get_pattern_draw(l, v.payload_id); ok_pd && pd.pattern_ptr != nil {
				st, _ := ir.ledger_get_style(l, v.style_id)
				append(&out, raster.Render_Cmd{
					kind                 = .Fill_Pattern,
					path                 = mat_path(l, pd.path_id, alloc),
					rule                 = raster.Fill_Rule(pd.rule),
					ctm                  = mat_ctm(l, v.ctm_id),
					flatness             = st.flatness,
					color                = gfx.RGBA_F64{f64(st.fill_color[0]), f64(st.fill_color[1]), f64(st.fill_color[2]), f64(st.fill_color[3])},
					blend_mode           = ir_to_gfx_bm(st.blend_mode),
					alpha_is_shape       = .Alpha_Is_Shape in v.flags || st.alpha_is_shape,
					pattern              = (^raster.Tiling_Pattern_Desc)(pd.pattern_ptr),
					has_pattern_base_ctm = pd.has_base_ctm,
					pattern_base_ctm     = gfx.Matrix_2D{pd.base_ctm.a, pd.base_ctm.b, pd.base_ctm.c, pd.base_ctm.d, pd.base_ctm.e, pd.base_ctm.f},
				})
			}
		case .Glyph_Run, .Image:
		}
	}
	return out[:]
}

@(private)
Pattern_Job :: struct {
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	target: ^raster.Tiling_Pattern_Desc,
	resources: [dynamic]pdf.Dict,
	parents: [dynamic]pdf.Obj_Ref,
}

// Materialized commands reference descriptors by pointer. Allocate a
// descriptor when selected and fill it before raster dispatch. This avoids
// keeping an interpreter, text state and ledger on the stack per level.
@(private)
compile_tiling_pattern :: proc(
	eng: ^Engine_Context,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
) -> (^raster.Tiling_Pattern_Desc, bool) {
	MAX_PATTERN_ANCESTORS :: 256
	if len(eng.active_patterns) >= MAX_PATTERN_ANCESTORS || ref_in_obj_list(eng.active_patterns[:], owner) { return nil, false }
	key := (u64(owner.num)<<16) | u64(owner.gen)
	if owner.num != 0 {
		if cached, hit := eng.pattern_cache[key]; hit { return cached, true }
	}
	jobs: [dynamic]Pattern_Job
	root := eng.pattern_jobs == nil
	if root {
		jobs = make([dynamic]Pattern_Job, 0, 8, eng.allocator)
		eng.pattern_jobs = &jobs
	}
	defer if root {
		eng.pattern_jobs = nil
		delete(jobs)
	}
	if len(eng.pattern_jobs^) >= raster.MAX_PATTERN_CALLS_PER_BAND { return nil, false }
	target := new(raster.Tiling_Pattern_Desc, eng.arena_alloc)
	res := make([dynamic]pdf.Dict, 0, len(eng.res_stack)+1, eng.allocator)
	append(&res, ..eng.res_stack[:])
	parents := make([dynamic]pdf.Obj_Ref, 0, len(eng.active_patterns)+1, eng.allocator)
	append(&parents, ..eng.active_patterns[:])
	append(eng.pattern_jobs, Pattern_Job{stm, owner, target, res, parents})
	_, own_resources := pdf.dict_get(stm.dict, "Resources")
	if owner.num != 0 && (own_resources || len(eng.res_stack)<=1) { eng.pattern_cache[key] = target }
	if !root { return target, true }
	saved_res, saved_parents := eng.res_stack, eng.active_patterns
	for i := 0; i < len(jobs); i += 1 {
		job := jobs[i]
		eng.res_stack, eng.active_patterns = job.resources, job.parents
		eng.res_epoch += 1
		compile_pattern_cell(eng, job.stm, job.owner, job.target)
		delete(eng.res_stack)
		delete(eng.active_patterns)
	}
	eng.res_stack, eng.active_patterns = saved_res, saved_parents
	eng.res_epoch += 1
	for i := len(jobs)-1; i >= 0; i -= 1 { raster.flatten_identity_pattern(jobs[i].target) }
	return target, len(target.cmds)>0
}

@(private)
compile_pattern_cell :: proc(eng: ^Engine_Context, stm: pdf.Stream_Ref, owner: pdf.Obj_Ref, pat: ^raster.Tiling_Pattern_Desc) {
	paint_type_i, _ := pdf.dict_get_int(stm.dict, "PaintType")
	tiling_type_i, _ := pdf.dict_get_int(stm.dict, "TilingType")
	x_step, ok_xs := pdf.dict_get_number(stm.dict, "XStep")
	y_step, ok_ys := pdf.dict_get_number(stm.dict, "YStep")
	bbox, ok_bb := read_rect_f64(eng, stm.dict, "BBox")
	if !ok_xs || !ok_ys || !ok_bb || abs(x_step) <= 1e-300 || abs(y_step) <= 1e-300 {
		return
	}

	pat_matrix := read_matrix_2d(eng, stm.dict, "Matrix", gfx.MATRIX_IDENTITY)

	// Compile pattern stream commands into an isolated Display_Ledger, then materialize Tiling_Pattern_Desc.cmds.
	pat_ir_arena: common.Page_IR_Arena
	if common.page_ir_arena_init(&pat_ir_arena) != nil {
		return
	}
	pat_ledger: ir.Display_Ledger
	if ir.ledger_init(&pat_ledger, &pat_ir_arena, common.Rect{-1e6, -1e6, 1e6, 1e6}, 1e6, skip_tile_bucketing = true) != .None {
		common.page_ir_arena_destroy(&pat_ir_arena)
		return
	}
	saved_ledger := eng.ledger
	eng.ledger = &pat_ledger
	saved_tile_ledger := eng.tile_ledger
	eng.tile_ledger = nil
	saved_clip_stack := eng.ir_clip_stack
	eng.ir_clip_stack = make([dynamic]u32, 0, 16, runtime.heap_allocator())
	append(&eng.ir_clip_stack, ir.CLIP_NONE)
	saved_sink := eng.sink
	eng.sink = nil
	saved_ctm_valid := eng.last_ir_ctm_valid
	saved_ctm, saved_id := eng.last_ir_ctm, eng.last_ir_ctm_id
	eng.last_ir_ctm_valid = false
	saved_active_xo := eng.active_xobjects
	eng.active_xobjects = make([dynamic]pdf.Obj_Ref, 0, 16, eng.allocator)
	saved_pb := eng.path_builder
	saved_cur_pt := eng.cur_pt
	saved_sub := eng.subpath_start
	saved_has_pt := eng.has_cur_pt
	saved_clip := eng.pending_clip
	saved_oc_hidden := eng.oc_hidden_depth
	defer {
		delete(eng.active_xobjects)
		eng.active_xobjects = saved_active_xo
		delete(eng.ir_clip_stack)
		eng.ir_clip_stack = saved_clip_stack
		eng.sink = saved_sink
		eng.last_ir_ctm_valid = saved_ctm_valid
		eng.last_ir_ctm, eng.last_ir_ctm_id = saved_ctm, saved_id
		eng.tile_ledger = saved_tile_ledger
		eng.ledger = saved_ledger
		common.page_ir_arena_destroy(&pat_ir_arena)
		raster.path_builder_destroy(&eng.path_builder)
		eng.path_builder = saved_pb
		eng.cur_pt = saved_cur_pt
		eng.subpath_start = saved_sub
		eng.has_cur_pt = saved_has_pt
		eng.pending_clip = saved_clip
		eng.oc_hidden_depth = saved_oc_hidden
	}

	raster.path_builder_init(&eng.path_builder, eng.allocator)
	eng.cur_pt = {}
	eng.subpath_start = {}
	eng.has_cur_pt = false
	eng.pending_clip = .None
	eng.oc_hidden_depth = 0

	saved_ts := push_isolated_text_state(eng)
	defer pop_isolated_text_state(eng, saved_ts)

	if owner.num != 0 {
		append(&eng.active_patterns, owner)
	}
	pre_pat_gstate_depth := len(eng.gstate_stack.items)
	push_graphics_state(eng)
	gs := gfx.gstate_current(&eng.gstate_stack)
	// ISO 32000-1 §8.7.3.1: pattern content streams run in pattern space with clean initial gstate.
	gs^ = gfx.graphics_state_default(gfx.RECT_INFINITE)
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	ef^ = Engine_State_Frame{}
	append(&eng.base_ctm_stack, gfx.MATRIX_IDENTITY)

	pushed_res := false
	res_obj, has_res := pdf.dict_get(stm.dict, "Resources")
	if has_res {
		if r_res, _, ok_r := resolve_to_arena(eng, res_obj); ok_r {
			if r_dict, is_d := r_res.(pdf.Dict); is_d {
				push_resources(eng, r_dict)
				pushed_res = true
			}
		}
	}

	pat_target := pdf.Object(owner) if owner.num != 0 else pdf.Object(stm)
	exec_content_stream(eng, pat_target)

	if pushed_res {
		pop_resources(eng)
	}
	pop(&eng.base_ctm_stack)
	for len(eng.gstate_stack.items) > pre_pat_gstate_depth {
		pop_graphics_state(eng)
	}
	if owner.num != 0 {
		pop(&eng.active_patterns)
	}

	pat_cmds := ledger_to_render_cmds_arena(&pat_ledger, eng.arena_alloc)

	pat^ = raster.Tiling_Pattern_Desc{
		id          = u64(owner.num) << 16 | u64(owner.gen),
		paint_type  = .Uncolored if paint_type_i == 2 else .Colored,
		tiling_type = u8(clamp(tiling_type_i, 1, 3)),
		bbox        = bbox,
		x_step      = x_step,
		y_step      = y_step,
		pat_matrix  = pat_matrix,
		cmds        = pat_cmds,
	}
}
