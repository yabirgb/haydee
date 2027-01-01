package haydee_engine

import "core:math"
import "core:mem"
import common "../common"
import font "../font"
import gfx "../gfx"
import ir "../ir"
import pdf "../pdf"
import raster "../raster"

Page_Render_Options :: struct {
	target_side_px: int, // Target longest edge (if width_px/height_px are 0)
	width_px:       int,
	height_px:      int,
	band_height:    int,
	thread_count:   int,
	clear_color:    gfx.RGBA_F64,
	render_annots:  bool,
	ledger:         ^ir.Display_Ledger,
	semantic_sink:  ^Semantic_Sink, // Optional single-pass text/rule/image extractor (nil by default)
	skip_raster:    bool,           // When true, execute streams into semantic_sink only without allocating/rasterizing fb
}

Render_Session :: struct {
	allocator:   mem.Allocator,
	last_doc:    ^pdf.Document,
	font_cache:  font.Resolved_Font_Cache,
	fallbacks:   font.Fallback_Registry,
	image_cache: Session_Image_Cache,
	initialized: bool,
}

session_init :: proc(s: ^Render_Session, allocator := context.allocator) {
	if s == nil {
		return
	}
	s^ = Render_Session{
		allocator   = allocator,
		initialized = true,
	}
	font.font_cache_init(&s.font_cache, allocator)
	font.fallback_registry_init(&s.fallbacks, allocator)
	session_image_cache_init(&s.image_cache, allocator)
}

session_destroy :: proc(s: ^Render_Session) {
	if s == nil || !s.initialized {
		return
	}
	font.font_cache_destroy(&s.font_cache)
	font.fallback_registry_destroy(&s.fallbacks)
	session_image_cache_destroy(&s.image_cache)
	s^ = {}
}

session_render_page :: proc(
	s: ^Render_Session,
	doc: ^pdf.Document,
	page: ^pdf.Page_Info,
	fb: ^raster.Framebuffer,
	opts := DEFAULT_RENDER_OPTIONS,
) -> (dims: Page_Dimensions, err: Engine_Error) {
	if s == nil || !s.initialized {
		return render_page(doc, page, fb, opts)
	}
	if s.last_doc != doc {
		font.font_cache_destroy(&s.font_cache)
		font.font_cache_init(&s.font_cache, s.allocator)
		session_image_cache_clear(&s.image_cache)
		s.last_doc = doc
	}
	s.image_cache.page_epoch += 1
	return _render_page_impl(doc, page, fb, opts, &s.font_cache, &s.fallbacks, &s.image_cache, s.allocator)
}

session_render_page_index :: proc(
	s: ^Render_Session,
	doc: ^pdf.Document,
	page_index: i64,
	fb: ^raster.Framebuffer,
	opts := DEFAULT_RENDER_OPTIONS,
) -> (dims: Page_Dimensions, err: Engine_Error) {
	if doc == nil {
		return {}, .Invalid_Document
	}
	alloc := s.allocator if (s != nil && s.initialized) else context.allocator
	page, perr := pdf.get_page(doc, page_index, alloc)
	if perr != .None {
		return {}, .Invalid_Page
	}
	defer pdf.free_page_info(&page, alloc)
	if doc.objstm_bytes > 32 * 1024 * 1024 {
		pdf.trim_objstm_cache(doc, 32 * 1024 * 1024)
	}
	return session_render_page(s, doc, &page, fb, opts)
}

DEFAULT_RENDER_OPTIONS :: Page_Render_Options{
	target_side_px = 512,
	band_height    = raster.DEFAULT_BAND_HEIGHT,
	clear_color    = {1.0, 1.0, 1.0, 1.0},
	render_annots  = true,
}

Page_Dimensions :: struct {
	width_pt:  f64,
	height_pt: f64,
	width_px:  int,
	height_px: int,
	crop_box:  gfx.Rect_F64,
	rotate:    i32,
	page_ctm:  gfx.Matrix_2D,
}

compute_page_dimensions :: proc(page: ^pdf.Page_Info, opts: Page_Render_Options) -> (dims: Page_Dimensions, ok: bool) {
	raw_box := page.crop_box if page.has_explicit_crop_box || page.has_media_box else [4]f64{0, 0, 612, 792}
	box := gfx.rect_normalize(gfx.Rect_F64{raw_box[0], raw_box[1], raw_box[2], raw_box[3]})
	if gfx.rect_is_empty(box) {
		if page.has_media_box {
			mb := gfx.rect_normalize(gfx.Rect_F64{page.media_box[0], page.media_box[1], page.media_box[2], page.media_box[3]})
			if !gfx.rect_is_empty(mb) {
				box = mb
			}
		}
		if gfx.rect_is_empty(box) {
			box = gfx.Rect_F64{0, 0, 612, 792}
		}
	}

	user_unit := 1.0
	if uu, has_uu := pdf.dict_get_number(page.page_dict, "UserUnit"); has_uu && uu > 0.0 && gfx.is_finite_f64(uu) {
		user_unit = uu
	}

	bw := (box.x1 - box.x0) * user_unit
	bh := (box.y1 - box.y0) * user_unit
	rot := ((page.rotate % 360) + 360) % 360
	if rot != 0 && rot != 90 && rot != 180 && rot != 270 {
		rot = 0
	}

	w_pt := bh if (rot == 90 || rot == 270) else bw
	h_pt := bw if (rot == 90 || rot == 270) else bh
	if w_pt <= 0.0 || h_pt <= 0.0 || !gfx.is_finite_f64(w_pt) || !gfx.is_finite_f64(h_pt) {
		return {}, false
	}

	w_px := opts.width_px
	h_px := opts.height_px
	if w_px <= 0 || h_px <= 0 {
		side := opts.target_side_px if opts.target_side_px > 0 else 512
		if w_pt >= h_pt {
			w_px = side
			h_px = max(int(math.round(f64(side) * (h_pt / w_pt))), 1)
		} else {
			h_px = side
			w_px = max(int(math.round(f64(side) * (w_pt / h_pt))), 1)
		}
	}

	sx := f64(w_px) / (box.y1 - box.y0) if (rot == 90 || rot == 270) else f64(w_px) / (box.x1 - box.x0)
	sy := f64(h_px) / (box.x1 - box.x0) if (rot == 90 || rot == 270) else f64(h_px) / (box.y1 - box.y0)
	if !gfx.is_finite_f64(sx) || !gfx.is_finite_f64(sy) || sx <= 0.0 || sy <= 0.0 {
		return {}, false
	}

	ctm: gfx.Matrix_2D
	switch rot {
	case 0:
		ctm = gfx.Matrix_2D{sx, 0, 0, -sy, -box.x0 * sx, box.y1 * sy}
	case 90:
		ctm = gfx.Matrix_2D{0, sy, sx, 0, -box.y0 * sx, -box.x0 * sy}
	case 180:
		ctm = gfx.Matrix_2D{-sx, 0, 0, sy, box.x1 * sx, -box.y0 * sy}
	case 270:
		ctm = gfx.Matrix_2D{0, -sy, -sx, 0, box.y1 * sx, box.x1 * sy}
	}
	if !gfx.is_finite_f64(ctm.a) || !gfx.is_finite_f64(ctm.b) || !gfx.is_finite_f64(ctm.c) ||
	   !gfx.is_finite_f64(ctm.d) || !gfx.is_finite_f64(ctm.e) || !gfx.is_finite_f64(ctm.f) {
		return {}, false
	}

	return Page_Dimensions{
		width_pt  = w_pt,
		height_pt = h_pt,
		width_px  = w_px,
		height_px = h_px,
		crop_box  = box,
		rotate    = rot,
		page_ctm  = ctm,
	}, true
}

@(private)
exec_page_annotations :: proc(eng: ^Engine_Context, page: ^pdf.Page_Info) {
	annots_obj, has_ann := pdf.dict_get(page.page_dict, "Annots")
	if !has_ann {
		return
	}
	r_arr, _, ok_r := resolve_to_arena(eng, annots_obj)
	if !ok_r {
		return
	}
	arr, is_arr := r_arr.(pdf.Array)
	if !is_arr {
		return
	}

	for item in arr.items {
		a_obj, _, ok_a := resolve_to_arena(eng, item)
		if !ok_a {
			continue
		}
		a_dict, is_ad := a_obj.(pdf.Dict)
		if !is_ad {
			continue
		}
		if flags, has_f := pdf.dict_get_int(a_dict, "F"); has_f {
			// Skip Hidden (bit 1 -> 2) and NoView (bit 5 -> 32)
			if (flags & 2) != 0 || (flags & 32) != 0 {
				continue
			}
		}
		if oc_obj, has_oc := pdf.dict_get(a_dict, "OC"); has_oc {
			if !eval_oc_dict_visible(eng, oc_obj) {
				continue
			}
		}
		rect, has_rect := read_rect_f64(eng, a_dict, "Rect")
		if !has_rect || gfx.rect_is_empty(rect) {
			continue
		}
		ap_obj, has_ap := pdf.dict_get(a_dict, "AP")
		if !has_ap {
			continue
		}
		ap_res, _, ok_ap := resolve_to_arena(eng, ap_obj)
		if !ok_ap {
			continue
		}
		ap_dict, is_apd := ap_res.(pdf.Dict)
		if !is_apd {
			continue
		}
		n_obj, has_n := pdf.dict_get(ap_dict, "N")
		if !has_n {
			continue
		}
		n_res, n_owner, ok_n := resolve_to_arena(eng, n_obj)
		if !ok_n {
			continue
		}

		form_stm: pdf.Stream_Ref
		form_owner: pdf.Obj_Ref
		got_form := false
		if stm, is_s := n_res.(pdf.Stream_Ref); is_s {
			form_stm = stm
			form_owner = n_owner
			got_form = true
		} else if st_dict, is_sd := n_res.(pdf.Dict); is_sd {
			// Appearance sub-dictionary keyed by /AS state
			if as_nm, has_as := pdf.dict_get_name(a_dict, "AS"); has_as {
				if sub_obj, has_sub := pdf.dict_get(st_dict, as_nm); has_sub {
					if sub_res, sub_own, ok_sub := resolve_to_arena(eng, sub_obj); ok_sub {
						if stm2, is_s2 := sub_res.(pdf.Stream_Ref); is_s2 {
							form_stm = stm2
							form_owner = sub_own
							got_form = true
						}
					}
				}
			}
			if !got_form && len(st_dict.entries) > 0 {
				if sub_res, sub_own, ok_sub := resolve_to_arena(eng, st_dict.entries[0].value); ok_sub {
					if stm3, is_s3 := sub_res.(pdf.Stream_Ref); is_s3 {
						form_stm = stm3
						form_owner = sub_own
						got_form = true
					}
				}
			}
		}

		if !got_form {
			continue
		}
		if form_oc, has_foc := pdf.dict_get(form_stm.dict, "OC"); has_foc {
			if !eval_oc_dict_visible(eng, form_oc) {
				continue
			}
		}

		push_graphics_state(eng)
		gs := gfx.gstate_current(&eng.gstate_stack)

		// Fit Form /BBox (transformed by Form /Matrix) into annotation /Rect
		if bbox, has_bb := read_rect_f64(eng, form_stm.dict, "BBox"); has_bb && !gfx.rect_is_empty(bbox) {
			fmat := read_matrix_2d(eng, form_stm.dict, "Matrix", gfx.MATRIX_IDENTITY)
			tb := gfx.matrix_transform_rect(fmat, bbox)
			tw := tb.x1 - tb.x0
			th := tb.y1 - tb.y0
			if tw > 1e-12 && th > 1e-12 {
				sx := (rect.x1 - rect.x0) / tw
				sy := (rect.y1 - rect.y0) / th
				fit := gfx.Matrix_2D{
					sx, 0, 0, sy,
					rect.x0 - tb.x0 * sx,
					rect.y0 - tb.y0 * sy,
				}
				_ = gfx.gstate_concat_ctm(gs, fit)
			}
		} else {
			_ = gfx.gstate_concat_ctm(gs, gfx.Matrix_2D{1, 0, 0, 1, rect.x0, rect.y0})
		}

		if form_owner.num != 0 {
			is_cyc := false
			for a in eng.active_xobjects {
				if a.num == form_owner.num && a.gen == form_owner.gen {
					is_cyc = true
					break
				}
			}
			if is_cyc || len(eng.active_xobjects) >= MAX_XOBJECT_DEPTH {
				pop_graphics_state(eng)
				continue
			}
			append(&eng.active_xobjects, form_owner)
		}
		exec_form_xobject(eng, form_stm, form_owner)
		if form_owner.num != 0 {
			pop(&eng.active_xobjects)
		}
		pop_graphics_state(eng)
	}
}

// render_page interprets a resolved Page_Info (contents, resources, OCG/OCMD, /AP)
// and rasterizes it into `fb` via haydee_raster's parallel band runner.
render_page :: proc(
	doc: ^pdf.Document,
	page: ^pdf.Page_Info,
	fb: ^raster.Framebuffer,
	opts := DEFAULT_RENDER_OPTIONS,
	allocator := context.allocator,
) -> (dims: Page_Dimensions, err: Engine_Error) {
	return _render_page_impl(doc, page, fb, opts, nil, nil, nil, allocator)
}

@(private="file")
_render_page_impl :: proc(
	doc: ^pdf.Document,
	page: ^pdf.Page_Info,
	fb: ^raster.Framebuffer,
	opts: Page_Render_Options,
	shared_font_cache: ^font.Resolved_Font_Cache,
	shared_fallbacks: ^font.Fallback_Registry,
	shared_image_cache: ^Session_Image_Cache,
	allocator: mem.Allocator,
) -> (dims: Page_Dimensions, err: Engine_Error) {
	if doc == nil || page == nil || fb == nil {
		return {}, .Invalid_Document
	}

	ok_dims: bool
	dims, ok_dims = compute_page_dimensions(page, opts)
	if !ok_dims {
		return {}, .Invalid_Page
	}

	if !opts.skip_raster {
		if raster.framebuffer_alloc(fb, dims.width_px, dims.height_px, .Straight_RGBA8, allocator, zero_init = false) != .None {
			return {}, .Out_Of_Memory
		}
	}

	if opts.semantic_sink != nil {
		opts.semantic_sink.width_pt  = dims.width_pt
		opts.semantic_sink.height_pt = dims.height_pt
		opts.semantic_sink.scale_x   = dims.width_pt / f64(dims.width_px)
		opts.semantic_sink.scale_y   = dims.height_pt / f64(dims.height_px)
	}

	cfg := raster.Band_Config{
		band_height  = opts.band_height if opts.band_height > 0 else raster.DEFAULT_BAND_HEIGHT,
		thread_count = opts.thread_count,
		clear_color  = opts.clear_color,
	}

	active_ledger := opts.ledger
	tile_ledger: ^ir.Display_Ledger = nil
	local_ir_arena: common.Page_IR_Arena
	local_ledger: ir.Display_Ledger
	owns_local_ir := false
	if !opts.skip_raster && (active_ledger == nil || active_ledger.bucket_on_emit) {
		if active_ledger != nil && active_ledger.bucket_on_emit {
			tile_ledger = active_ledger
		}
		if common.page_ir_arena_init(&local_ir_arena) != nil {
			raster.framebuffer_destroy(fb, allocator)
			return {}, .Out_Of_Memory
		}
		owns_local_ir = true
		if ir.ledger_init(&local_ledger, &local_ir_arena, common.Rect{0, 0, f64(dims.width_px), f64(dims.height_px)}, f64(cfg.band_height), skip_tile_bucketing = true) != .None {
			common.page_ir_arena_destroy(&local_ir_arena)
			raster.framebuffer_destroy(fb, allocator)
			return {}, .Out_Of_Memory
		}
		active_ledger = &local_ledger
	}
	defer if owns_local_ir {
		common.page_ir_arena_destroy(&local_ir_arena)
	}

	eng: Engine_Context
	dev_bbox := gfx.Rect_F64{0, 0, f64(dims.width_px), f64(dims.height_px)}
	init_err := engine_context_init(
		&eng,
		doc,
		dev_bbox,
		dims.page_ctm,
		active_ledger,
		allocator,
		shared_font_cache,
		shared_fallbacks,
		opts.semantic_sink,
	)
	if init_err != .None {
		if !opts.skip_raster {
			raster.framebuffer_destroy(fb, allocator)
		}
		return {}, init_err
	}
	eng.tile_ledger = tile_ledger
	eng.session_image_cache = shared_image_cache
	defer engine_context_destroy(&eng)

	Streaming_Flush_Ctx :: struct {
		eng:         ^Engine_Context,
		fb:          ^raster.Framebuffer,
		cfg:         raster.Band_Config,
		ir_arena:    ^common.Page_IR_Arena,
		ledger:      ^ir.Display_Ledger,
		page_bounds: common.Rect,
		band_h:      f64,
		flushed_any: bool,
	}

	streaming_flush_proc :: proc(raw: rawptr) -> bool {
		fc := (^Streaming_Flush_Ctx)(raw)
		if fc == nil || fc.eng == nil || fc.ledger == nil {
			return false
		}
		if fc.eng.direct_dot_active {
			direct_dot_flush(fc.eng)
		}
		// Keep the page group transparent until the final pass. Paper
		// must not participate in blends against an unpainted region.
		chunk_cfg := fc.cfg
		chunk_cfg.clear_color = {}
		chunk_cfg.preserve_fb = fc.flushed_any
		_, rerr := raster.render_ledger_parallel(fc.fb, fc.ledger, chunk_cfg)
		if rerr != .None {
			return false
		}
		fc.flushed_any = true
		fc.eng.ledger_has_draws = false

		ir_used_before_reset := common.page_ir_arena_used(fc.ir_arena)
		common.page_ir_arena_reset(fc.ir_arena)
		if ir_used_before_reset > 64 * mem.Megabyte {
			common.page_ir_arena_trim(fc.ir_arena, 16 * mem.Megabyte)
		}
		if ir.ledger_init(fc.ledger, fc.ir_arena, fc.page_bounds, fc.band_h, skip_tile_bucketing = true) != .None {
			return false
		}
		fc.eng.last_ir_ctm_valid = false
		// The rebuilt ledger contains no soft masks, including saved q frames.
		for &frame in fc.eng.eng_frames { frame.raster_smask_id = 0 }
		for _, &gp in fc.eng.glyph_path_cache {
			gp.has_ir_path = false
		}

		// Re-emit active Save_State / Clip_Path stack into the fresh ledger so subsequent Q/draws match.
		stack_len := len(fc.eng.ir_clip_stack)
		for i in 0..<stack_len {
			fc.eng.ir_clip_stack[i] = ir.CLIP_NONE
		}
		sc_idx := 0
		cur_clip := ir.CLIP_NONE
		for d in 0..<stack_len {
			if d > 0 {
				_, _, _ = ir.ledger_emit_save_state(fc.ledger)
			}
			for sc_idx < len(fc.eng.saved_clips) && fc.eng.saved_clips[sc_idx].depth == d {
				sc := fc.eng.saved_clips[sc_idx]
				sc_idx += 1
				if pid, prect, ok_p := ir_add_path(fc.eng, sc.path); ok_p {
					cid := ir_emit_ctm(fc.eng, sc.ctm)
					dbb := common.rect_transform(ir_to_common_mat(sc.ctm), prect)
					if next_c, cerr := ir.ledger_push_clip(fc.ledger, cur_clip, pid, sc.rule, dbb, cid, sc.flatness); cerr == .None {
						cur_clip = next_c
						_, _, _ = ir.ledger_emit_clip_path(fc.ledger, cur_clip, dbb, cid)
					}
				}
			}
			fc.eng.ir_clip_stack[d] = cur_clip
		}
		return true
	}

	streaming_build_clip_mask_proc :: proc(raw: rawptr) -> bool {
		fc := (^Streaming_Flush_Ctx)(raw)
		if fc == nil || fc.eng == nil || fc.fb == nil {
			return false
		}
		w := fc.fb.width
		h := fc.fb.height
		if w <= 0 || h <= 0 || w * h > 16 * 1024 * 1024 {
			return false
		}
		if fc.eng.direct_dot_clip_mask == nil {
			mbuf, merr := make([]u8, w * h, fc.eng.allocator)
			if merr != nil {
				return false
			}
			fc.eng.direct_dot_clip_mask = mbuf
		}

		// Render the exact active clip stack onto a temporary mask framebuffer.
		mask_fb: raster.Framebuffer
		if raster.framebuffer_alloc(&mask_fb, w, h, .Straight_RGBA8, fc.eng.allocator, zero_init = false) != .None {
			return false
		}
		defer raster.framebuffer_destroy(&mask_fb, fc.eng.allocator)

		tmp_arena: common.Page_IR_Arena
		if common.page_ir_arena_init(&tmp_arena) != nil {
			return false
		}
		defer common.page_ir_arena_destroy(&tmp_arena)

		tmp_ledger: ir.Display_Ledger
		if ir.ledger_init(&tmp_ledger, &tmp_arena, fc.page_bounds, fc.band_h, skip_tile_bucketing = true) != .None {
			return false
		}
		cur_clip := ir.CLIP_NONE
		for sc in fc.eng.saved_clips {
			ir_verbs := transmute([]ir.Path_Verb)sc.path.verbs
			ir_pts := transmute([]common.Vec2)sc.path.points
			pbb := raster.path_compute_bbox(sc.path)
			prect := common.Rect{pbb.x0, pbb.y0, pbb.x1, pbb.y1}
			pid, perr := ir.ledger_add_path(&tmp_ledger, ir_verbs, ir_pts, prect)
			if perr != .None {
				return false
			}
			m_ir := ir_to_common_mat(sc.ctm)
			cid, cerr0 := ir.ledger_add_ctm(&tmp_ledger, m_ir)
			if cerr0 != .None {
				return false
			}
			dbb := common.rect_transform(m_ir, prect)
			next_c, cerr := ir.ledger_push_clip(&tmp_ledger, cur_clip, pid, sc.rule, dbb, cid, sc.flatness)
			if cerr != .None {
				return false
			}
			cur_clip = next_c
			_, _, _ = ir.ledger_emit_clip_path(&tmp_ledger, cur_clip, dbb, cid)
		}
		full_rect := make_arena_rect_path(common.page_ir_arena_allocator(&tmp_arena), 0.0, 0.0, f64(w), f64(h))
		r_pid, rerr0 := ir.ledger_add_path(&tmp_ledger, transmute([]ir.Path_Verb)full_rect.verbs, transmute([]common.Vec2)full_rect.points, fc.page_bounds)
		if rerr0 != .None {
			return false
		}
		r_sid, rerr1 := ir.ledger_add_style(&tmp_ledger, ir.Style_Input{
			fill_color = {1.0, 1.0, 1.0, 1.0},
			fill_rule  = .Non_Zero,
			blend_mode = .Normal,
		})
		if rerr1 != .None {
			return false
		}
		_, _, _ = ir.ledger_add_primitive(&tmp_ledger, .Path_Fill, fc.page_bounds, r_pid, cur_clip, r_sid, ir.SEMANTIC_NONE, {.Non_Zero_Fill}, ir.CTM_IDENTITY)

		mask_cfg := fc.cfg
		mask_cfg.preserve_fb = false
		mask_cfg.clear_color = {0.0, 0.0, 0.0, 0.0}
		if _, rerr := raster.render_ledger_parallel(&mask_fb, &tmp_ledger, mask_cfg); rerr != .None {
			return false
		}
		dst := fc.eng.direct_dot_clip_mask
		#no_bounds_check for y in 0..<h {
			row_px := mask_fb.pixels[y * mask_fb.stride:]
			row_m := dst[y * w:]
			for x in 0..<w {
				row_m[x] = row_px[x * 4 + 3]
			}
		}
		return true
	}

	flush_ctx := Streaming_Flush_Ctx{
		eng         = &eng,
		fb          = fb,
		cfg         = cfg,
		ir_arena    = &local_ir_arena,
		ledger      = &local_ledger,
		page_bounds = common.Rect{0, 0, f64(dims.width_px), f64(dims.height_px)},
		band_h      = f64(cfg.band_height),
		flushed_any = false,
	}
	if owns_local_ir && !opts.skip_raster && opts.ledger == nil {
		eng.flush_fn  = streaming_flush_proc
		eng.flush_ctx = &flush_ctx
		if opts.semantic_sink == nil {
			eng.direct_dot_fb      = fb
			eng.direct_dot_flushed = &flush_ctx.flushed_any
			eng.direct_dot_clear   = {}
			eng.build_clip_mask_fn = streaming_build_clip_mask_proc
		}
	}

	if page.has_resources {
		if rd, is_rd := page.resources.(pdf.Dict); is_rd {
			push_resources(&eng, rd)
		}
	}

	// Execute page content streams inside an isolated graphics state so annotations
	// never inherit leftover clips, CTM, or SMask from the page content stream (ISO 32000-1 §12.5.5).
	push_graphics_state(&eng)
	exec_content_stream(&eng, page.contents)
	for len(eng.gstate_stack.items) > 1 {
		pop_graphics_state(&eng)
	}

	// Execute visible /AP /N annotation appearances
	if opts.render_annots {
		exec_page_annotations(&eng, page)
	}

	if eng.direct_dot_active {
		direct_dot_flush(&eng)
	}

	if !opts.skip_raster {
		final_cfg := cfg
		final_cfg.preserve_fb = flush_ctx.flushed_any
		// Even a final chunk with no draws must composite the accumulated
		// page over the requested paper color.
		_, rerr := raster.render_ledger_parallel(fb, active_ledger, final_cfg)
		if rerr != .None {
			raster.framebuffer_destroy(fb, allocator)
			return {}, .Render_Failed
		}
	}

	return dims, .None
}

// render_page_index opens page `page_index` (0-based) from `doc` and renders it.
render_page_index :: proc(
	doc: ^pdf.Document,
	page_index: i64,
	fb: ^raster.Framebuffer,
	opts := DEFAULT_RENDER_OPTIONS,
	allocator := context.allocator,
) -> (dims: Page_Dimensions, err: Engine_Error) {
	if doc == nil {
		return {}, .Invalid_Document
	}
	page, perr := pdf.get_page(doc, page_index, allocator)
	if perr != .None {
		return {}, .Invalid_Page
	}
	defer pdf.free_page_info(&page, allocator)
	return render_page(doc, &page, fb, opts, allocator)
}
