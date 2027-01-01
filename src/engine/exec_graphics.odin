package haydee_engine

import "base:runtime"
import "core:io"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import codec "../codec"
import common "../common"
import font "../font"
import gfx "../gfx"
import ir "../ir"
import pdf "../pdf"
import raster "../raster"

MAX_OPERAND_STACK       :: 4096
MAX_XOBJECT_DEPTH       :: 1024
MAX_CS_RESOLVE_DEPTH    :: 16
MAX_VE_DEPTH            :: 128
MAX_OC_PROPERTIES       :: 65536
MAX_OC_DEPTH            :: 32
MAX_IMAGE_NEST_DEPTH    :: 8
IMAGE_STREAM_THRESHOLD  :: 16 * 1024 * 1024
MAX_SAMPLED_IMG_DIM     :: 4096
MAX_GIANT_ROW_BYTES     :: 32 * 1024 * 1024
MAX_FORM_CACHE_BYTES    :: 8 * 1024 * 1024
MAX_XOBJECT_INVOCATIONS    :: 2_000_000
MAX_EXECUTED_FORM_CALLS    :: 1_000_000
MAX_GROUPS_PER_PAGE        :: 16_384
MAX_GROUP_PRIMS            :: 1_000_000
MAX_NESTED_SMASK_CALLS     :: 64
MAX_RENDER_CMDS            :: 8_000_000
MAX_CACHED_FORM_TOKENS     :: 131_072
MAX_TOTAL_CACHED_FORM_TOKS :: 2_000_000
DECIMATE_PATH_THRESHOLD    :: 2_000_000
MAX_PATH_VERBS             :: 4_000_000
MAX_CLIP_VERBS             :: 250_000
MAX_ENGINE_ARENA_BYTES     :: 1024 * 1024 * 1024
SUBPIXEL_FORM_THRESHOLD    :: 0.5
SMALL_FORM_CACHE_MAX_DIM   :: 64.0
SUBPIXEL_FORM_SAMPLE_RES   :: 32
MAX_FORM_RASTER_BYTES      :: 32 * 1024 * 1024

Engine_Error :: enum u8 {
	None = 0,
	Invalid_Document,
	Invalid_Page,
	Invalid_Stream,
	Resource_Cycle,
	Render_Failed,
	Out_Of_Memory,
}

Clip_Pending :: enum u8 {
	None,
	Non_Zero,
	Even_Odd,
}

Cat_Dict_Key :: struct {
	ptr:   rawptr,
	count: int,
}

Image_Cache_Key :: struct {
	owner_key:      u64,
	dst_w:          int,
	dst_h:          int,
	default_cs_key: u64,
}

Cached_Image_Entry :: struct {
	samp:    ^Image_Sampler_Ctx,
	is_mask: bool,
}

SESSION_IMAGE_CACHE_MAX_BYTES   :: 64 * mem.Megabyte
SESSION_IMAGE_CACHE_MAX_ENTRIES :: 128
SESSION_FORM_CACHE_MAX_BYTES    :: 32 * mem.Megabyte
SESSION_FORM_CACHE_MAX_ENTRIES  :: 32

Session_Image_Cache :: struct {
	allocator:        mem.Allocator,
	entries:          map[Image_Cache_Key]Cached_Image_Entry,
	owned_samps:      [dynamic]^Image_Sampler_Ctx,
	total_bytes:      int,
	page_epoch:       u64,
	form_last_epoch:  map[u64]u64,
	form_entries:     map[Form_Raster_Key]^Image_Sampler_Ctx,
	owned_form_samps: [dynamic]^Image_Sampler_Ctx,
	form_total_bytes: int,
}

@(private)
session_image_cache_init :: proc(c: ^Session_Image_Cache, allocator := context.allocator) {
	if c == nil {
		return
	}
	c^ = Session_Image_Cache{
		allocator        = allocator,
		entries          = make(map[Image_Cache_Key]Cached_Image_Entry, 0, allocator),
		owned_samps      = make([dynamic]^Image_Sampler_Ctx, 0, 0, allocator),
		page_epoch       = 1,
		form_last_epoch  = make(map[u64]u64, 0, allocator),
		form_entries     = make(map[Form_Raster_Key]^Image_Sampler_Ctx, 0, allocator),
		owned_form_samps = make([dynamic]^Image_Sampler_Ctx, 0, 0, allocator),
	}
}

@(private)
session_image_cache_clear :: proc(c: ^Session_Image_Cache) {
	if c == nil {
		return
	}
	for s in c.owned_samps {
		if s != nil {
			delete(s.rgba_pixels, c.allocator)
			delete(s.rgba_u8, c.allocator)
			free(s, c.allocator)
		}
	}
	clear(&c.owned_samps)
	clear(&c.entries)
	c.total_bytes = 0

	for s in c.owned_form_samps {
		if s != nil {
			delete(s.rgba_pixels, c.allocator)
			delete(s.rgba_u8, c.allocator)
			free(s, c.allocator)
		}
	}
	clear(&c.owned_form_samps)
	clear(&c.form_entries)
	clear(&c.form_last_epoch)
	c.page_epoch = 1
	c.form_total_bytes = 0
}

@(private)
session_image_cache_destroy :: proc(c: ^Session_Image_Cache) {
	if c == nil {
		return
	}
	session_image_cache_clear(c)
	delete(c.owned_samps)
	delete(c.entries)
	delete(c.owned_form_samps)
	delete(c.form_entries)
	delete(c.form_last_epoch)
	c^ = {}
}

@(private)
session_image_cache_put :: proc(
	c: ^Session_Image_Cache,
	key: Image_Cache_Key,
	w, h: int,
	rgba_buf: []gfx.RGBA_F64,
	has_alpha, interpolate: bool,
) -> (^Image_Sampler_Ctx, bool) {
	if c == nil || len(c.owned_samps) >= SESSION_IMAGE_CACHE_MAX_ENTRIES {
		return nil, false
	}
	entry_bytes := len(rgba_buf) * size_of(gfx.RGBA_F64)
	if c.total_bytes + entry_bytes > SESSION_IMAGE_CACHE_MAX_BYTES {
		return nil, false
	}
	if existing, hit := c.entries[key]; hit {
		return existing.samp, false
	}
	samp, err := new(Image_Sampler_Ctx, c.allocator)
	if err != nil {
		return nil, false
	}
	samp^ = Image_Sampler_Ctx{
		width       = w,
		height      = h,
		rgba_pixels = rgba_buf,
		has_alpha   = has_alpha,
		interpolate = interpolate,
	}
	append(&c.owned_samps, samp)
	c.entries[key] = Cached_Image_Entry{samp = samp, is_mask = false}
	c.total_bytes += entry_bytes
	return samp, true
}

Subpixel_Form_Key :: struct {
	ref_key:   u64,
	color_key: u64,
}

Converged_Form_Color :: struct {
	rgba:      gfx.RGBA_F64,
	non_empty: bool,
}

Form_Raster_Key :: struct {
	ref_key:   u64,
	tex_w:     int,
	tex_h:     int,
	color_key: u64,
}

Cached_ExtGState :: struct {
	has_lw:         bool,
	lw:             f64,
	has_lc:         bool,
	lc:             gfx.Line_Cap,
	has_lj:         bool,
	lj:             gfx.Line_Join,
	has_ml:         bool,
	ml:             f64,
	has_fl:         bool,
	fl:             f64,
	has_ca_fill:    bool,
	ca_fill:        f64,
	has_ca_stroke:  bool,
	ca_stroke:      f64,
	has_ais:        bool,
	ais:            bool,
	has_tk:         bool,
	tk:             bool,
	has_bm:         bool,
	bm:             gfx.Blend_Mode,
	has_dash:       bool,
	dash:           [gfx.MAX_DASH_ARRAY_LEN]f64,
	dash_len:       int,
	dash_phase:     f64,
	has_smask:      bool,
	smask_none:     bool,
	smask_obj:      pdf.Object,
	has_font:       bool,
	font_obj:       pdf.Object,
	font_size:      f64,
}

Image_Sampler_Ctx :: struct {
	width:        int,
	height:       int,
	rgba_pixels:  []gfx.RGBA_F64, // row-major top-down [0, 1] sRGB + alpha
	rgba_u8:      []u8,           // optional compact straight RGBA8 (4 bytes/pixel)
	has_alpha:    bool,
	has_own_mask: bool,           // image has its own /SMask or /Mask (overrides gstate /SMask per §11.6.5.3)
	interpolate:  bool,
}

Engine_State_Frame :: struct {
	fill_is_pattern:     bool,
	stroke_is_pattern:   bool,
	fill_pattern:        ^raster.Tiling_Pattern_Desc,
	stroke_pattern:      ^raster.Tiling_Pattern_Desc,
	fill_shading_pat:    ^raster.Shading_Desc,
	stroke_shading_pat:  ^raster.Shading_Desc,
	fill_pat_matrix:     gfx.Matrix_2D,
	stroke_pat_matrix:   gfx.Matrix_2D,
	fill_pat_base_ctm:   gfx.Matrix_2D,
	stroke_pat_base_ctm: gfx.Matrix_2D,
	fill_uncol_rgba:     gfx.RGBA_F64,
	stroke_uncol_rgba:   gfx.RGBA_F64,
	has_smask:          bool,
	smask_id:           u64,
	raster_smask_id:    u64,
	smask_dict:         pdf.Dict,
	smask_ctm:          gfx.Matrix_2D,
	tr_fn:              ^Pdf_Function,
	cur_font:           ^font.Resolved_Font,
}

Saved_Clip_Entry :: struct {
	depth:    int,
	path:     raster.Path,
	rule:     ir.Fill_Rule,
	flatness: f64,
	ctm:      gfx.Matrix_2D,
}

Engine_Context :: struct {
	doc:                ^pdf.Document,
	arena:              virtual.Arena,
	arena_alloc:        mem.Allocator,
	tok_arena:          virtual.Arena,
	tok_alloc:          mem.Allocator,

	gstate_stack:       gfx.Graphics_State_Stack,
	eng_frames:         [dynamic]Engine_State_Frame,
	text_state:         Text_Engine_State,

	res_stack:          [dynamic]pdf.Dict,
	res_epoch:          u64,
	base_ctm_stack:     [dynamic]gfx.Matrix_2D,
	active_xobjects:    [dynamic]pdf.Obj_Ref,
	active_smask_refs:  [dynamic]pdf.Obj_Ref,
	active_patterns:    [dynamic]pdf.Obj_Ref,
	active_type3:       [dynamic]Type3_Active_Key,
	type3_depth:        int,
	in_type3_d1:        bool,
	type3_d_valid:      bool,
	type3_d_wx:         f64,
	type3_d_wy:         f64,
	total_type3_calls:  int,

	path_builder:       raster.Path_Builder,
	cur_pt:             gfx.Vec2,
	subpath_start:      gfx.Vec2,
	has_cur_pt:         bool,
	pending_clip:       Clip_Pending,

	ledger:             ^ir.Display_Ledger,
	root_ledger:        ^ir.Display_Ledger,
	tile_ledger:        ^ir.Display_Ledger,
	ir_clip_stack:      [dynamic]u32,
	saved_clips:        [dynamic]Saved_Clip_Entry,
	flush_fn:           proc(ctx: rawptr) -> bool,
	flush_ctx:          rawptr,
	unit_rect_path:     raster.Path,
	last_ir_ctm_valid:  bool,
	last_ir_ctm:        gfx.Matrix_2D,
	last_ir_ctm_id:     u32,

	// Font caches & fallback registry
	font_cache:         ^font.Resolved_Font_Cache,
	owns_font_cache:    bool,
	fallbacks:          ^font.Fallback_Registry,
	owns_fallbacks:     bool,
	font_res_cache:     map[Font_Res_Cache_Key]Font_Res_Cache_Val,
	glyph_path_cache:   map[Glyph_Cache_Key]Cached_Glyph_Path,
	last_tf_name:       string,
	last_tf_epoch:      u64,
	last_tf_font:       ^font.Resolved_Font,
	last_tf_failed:     bool,

	// Semantic single-pass capture hook (nil when rendering pixels only)
	sink:               ^Semantic_Sink,
	mcid_stack:         [dynamic]i64,
	cur_mcid:           i64,

	// OCG / OCMD visibility state
	ocg_default_on:     bool,
	ocg_map:            map[u32]bool,
	oc_vis_cache:       map[u64]bool,
	ve_memo:            map[u64]bool,
	oc_hidden_depth:    int,
	oc_stack:           [dynamic]bool, // whether each BDC/BMC pushed a hidden toggle

	// Per-page object & execution caches (all destroyed in engine_context_destroy)
	resolved_objs:             map[u64]pdf.Object,
	cat_index_cache:           map[Cat_Dict_Key]map[string]pdf.Object,
	extgstate_cache:           map[u64]Cached_ExtGState,
	icc_cs_cache:              map[u64]^gfx.Color_Space,
	pattern_cache:             map[u64]^raster.Tiling_Pattern_Desc,
	shading_cache:             map[u64]^raster.Shading_Desc,
	form_stream_cache:         map[u64][]u8,
	form_token_cache:          map[u64][]Content_Token,
	total_cached_form_tokens:  int,
	empty_forms:               map[u64]bool,
	form_call_counts:          map[u64]int,
	form_subpixel_cache:       map[Subpixel_Form_Key]Converged_Form_Color,
	form_raster_cache:         map[Form_Raster_Key]^Image_Sampler_Ctx,
	total_form_raster_bytes:   int,
	converging_forms:          [dynamic]pdf.Obj_Ref,
	tr_fn_cache:               map[u64]^Pdf_Function,
	image_cache:               map[Image_Cache_Key]Cached_Image_Entry,
	session_image_cache:       ^Session_Image_Cache,
	total_xobject_invocations: int,
	executed_form_calls:       int,
	group_count:               int,
	group_depth:               int,
	group_prim_count:          int,
	smask_depth:               int,
	nested_smask_calls:        int,
	next_smask_id:             u64,

	// Owned heap allocations cleaned up in engine_context_destroy
	owned_iccs:         [dynamic]^gfx.ICC_Profile,
	owned_funcs:        [dynamic]^Pdf_Function,
	owned_img_bufs:     [dynamic][]gfx.RGBA_F64,
	owned_byte_bufs:    [dynamic][]u8,

	allocator:          mem.Allocator,
}

engine_context_init :: proc(
	eng: ^Engine_Context,
	doc: ^pdf.Document,
	page_bbox: gfx.Rect_F64,
	base_ctm: gfx.Matrix_2D,
	ledger: ^ir.Display_Ledger = nil,
	allocator := context.allocator,
	shared_font_cache: ^font.Resolved_Font_Cache = nil,
	shared_fallbacks: ^font.Fallback_Registry = nil,
	sink: ^Semantic_Sink = nil,
) -> Engine_Error {
	eng^ = Engine_Context{
		doc            = doc,
		ledger         = ledger,
		root_ledger    = ledger,
		sink           = sink,
		cur_mcid       = -1,
		ocg_default_on = true,
		allocator      = allocator,
	}
	if verr := virtual.arena_init_growing(&eng.arena, 256 * mem.Kilobyte); verr != nil {
		return .Out_Of_Memory
	}
	eng.arena.flags += {.Single_Thread}
	if verr2 := virtual.arena_init_growing(&eng.tok_arena, 128 * mem.Kilobyte); verr2 != nil {
		virtual.arena_destroy(&eng.arena)
		return .Out_Of_Memory
	}
	eng.tok_arena.flags += {.Single_Thread}
	eng.arena_alloc = virtual.arena_allocator(&eng.arena)
	eng.tok_alloc = virtual.arena_allocator(&eng.tok_arena)

	if gfx.gstate_stack_init(&eng.gstate_stack, page_bbox, gfx.DEFAULT_MAX_GSTATE_DEPTH, allocator) != .None {
		engine_context_destroy(eng)
		return .Out_Of_Memory
	}
	gs := gfx.gstate_current(&eng.gstate_stack)
	gs.ctm = base_ctm

	eng.eng_frames = make([dynamic]Engine_State_Frame, 0, 8, allocator)
	append(&eng.eng_frames, Engine_State_Frame{})
	text_state_init(&eng.text_state, eng.arena_alloc, allocator)

	eng.res_stack = make([dynamic]pdf.Dict, 0, 4, allocator)
	eng.base_ctm_stack = make([dynamic]gfx.Matrix_2D, 0, 4, allocator)
	append(&eng.base_ctm_stack, base_ctm)
	eng.active_xobjects = make([dynamic]pdf.Obj_Ref, 0, 0, allocator)
	eng.active_smask_refs = make([dynamic]pdf.Obj_Ref, 0, 0, allocator)
	eng.active_patterns = make([dynamic]pdf.Obj_Ref, 0, 0, allocator)
	eng.active_type3 = make([dynamic]Type3_Active_Key, 0, 0, allocator)

	if shared_font_cache != nil {
		eng.font_cache = shared_font_cache
	} else {
		fc_ptr, fc_err := new(font.Resolved_Font_Cache, allocator)
		if fc_err != nil {
			engine_context_destroy(eng)
			return .Out_Of_Memory
		}
		font.font_cache_init(fc_ptr, allocator)
		eng.font_cache = fc_ptr
		eng.owns_font_cache = true
	}

	if shared_fallbacks != nil {
		eng.fallbacks = shared_fallbacks
	} else {
		fb_ptr, fb_err := new(font.Fallback_Registry, allocator)
		if fb_err != nil {
			engine_context_destroy(eng)
			return .Out_Of_Memory
		}
		font.fallback_registry_init(fb_ptr, allocator)
		eng.fallbacks = fb_ptr
		eng.owns_fallbacks = true
	}

	eng.font_res_cache = make(map[Font_Res_Cache_Key]Font_Res_Cache_Val, 0, allocator)
	eng.glyph_path_cache = make(map[Glyph_Cache_Key]Cached_Glyph_Path, 0, allocator)
	eng.mcid_stack = make([dynamic]i64, 0, 0, allocator)

	raster.path_builder_init(&eng.path_builder, allocator)
	eng.ir_clip_stack = make([dynamic]u32, 0, 8, allocator)
	append(&eng.ir_clip_stack, ir.CLIP_NONE)
	eng.saved_clips = make([dynamic]Saved_Clip_Entry, 0, 0, allocator)
	eng.unit_rect_path = make_arena_rect_path(eng.arena_alloc, 0.0, 0.0, 1.0, 1.0)

	eng.ocg_map = make(map[u32]bool, 0, allocator)
	eng.oc_vis_cache = make(map[u64]bool, 0, allocator)
	eng.ve_memo = make(map[u64]bool, 0, allocator)
	eng.oc_stack = make([dynamic]bool, 0, 0, allocator)

	eng.resolved_objs = make(map[u64]pdf.Object, 0, allocator)
	eng.cat_index_cache = make(map[Cat_Dict_Key]map[string]pdf.Object, 0, allocator)
	eng.extgstate_cache = make(map[u64]Cached_ExtGState, 0, allocator)
	eng.icc_cs_cache = make(map[u64]^gfx.Color_Space, 0, allocator)
	eng.pattern_cache = make(map[u64]^raster.Tiling_Pattern_Desc, 0, allocator)
	eng.shading_cache = make(map[u64]^raster.Shading_Desc, 0, allocator)
	eng.form_stream_cache = make(map[u64][]u8, 0, allocator)
	eng.form_token_cache = make(map[u64][]Content_Token, 0, allocator)
	eng.empty_forms = make(map[u64]bool, 0, allocator)
	eng.form_call_counts = make(map[u64]int, 0, allocator)
	eng.form_subpixel_cache = make(map[Subpixel_Form_Key]Converged_Form_Color, 0, allocator)
	eng.form_raster_cache = make(map[Form_Raster_Key]^Image_Sampler_Ctx, 0, allocator)
	eng.converging_forms = make([dynamic]pdf.Obj_Ref, 0, 0, allocator)
	eng.tr_fn_cache = make(map[u64]^Pdf_Function, 0, allocator)
	eng.image_cache = make(map[Image_Cache_Key]Cached_Image_Entry, 0, allocator)
	eng.next_smask_id = 1

	eng.owned_iccs = make([dynamic]^gfx.ICC_Profile, 0, 16, allocator)
	eng.owned_funcs = make([dynamic]^Pdf_Function, 0, 32, allocator)
	eng.owned_img_bufs = make([dynamic][]gfx.RGBA_F64, 0, 32, allocator)
	eng.owned_byte_bufs = make([dynamic][]u8, 0, 16, allocator)

	init_oc_properties(eng)
	return .None
}

engine_context_destroy :: proc(eng: ^Engine_Context) {
	if eng == nil {
		return
	}
	alloc := eng.allocator
	text_state_destroy(&eng.text_state)
	delete(eng.font_res_cache)
	delete(eng.glyph_path_cache)
	delete(eng.mcid_stack)
	delete(eng.active_type3)

	if eng.owns_font_cache && eng.font_cache != nil {
		font.font_cache_destroy(eng.font_cache)
		free(eng.font_cache, alloc)
	}
	if eng.owns_fallbacks && eng.fallbacks != nil {
		font.fallback_registry_destroy(eng.fallbacks)
		free(eng.fallbacks, alloc)
	}

	for icc in eng.owned_iccs {
		if icc != nil {
			gfx.icc_profile_destroy(icc)
			free(icc, alloc)
		}
	}
	delete(eng.owned_iccs)

	for fn in eng.owned_funcs {
		if fn != nil {
			pdf_function_destroy(fn)
			free(fn, alloc)
		}
	}
	delete(eng.owned_funcs)

	for buf in eng.owned_img_bufs {
		delete(buf, alloc)
	}
	delete(eng.owned_img_bufs)
	for buf in eng.owned_byte_bufs {
		delete(buf, alloc)
	}
	delete(eng.owned_byte_bufs)

	for _, idx_map in eng.cat_index_cache {
		delete(idx_map)
	}
	delete(eng.cat_index_cache)
	delete(eng.resolved_objs)
	delete(eng.extgstate_cache)
	delete(eng.icc_cs_cache)
	delete(eng.pattern_cache)
	delete(eng.shading_cache)
	delete(eng.form_stream_cache)
	delete(eng.form_token_cache)
	delete(eng.empty_forms)
	delete(eng.form_call_counts)
	delete(eng.form_subpixel_cache)
	delete(eng.form_raster_cache)
	delete(eng.converging_forms)
	delete(eng.tr_fn_cache)
	delete(eng.image_cache)
	delete(eng.ve_memo)
	delete(eng.oc_vis_cache)
	delete(eng.ocg_map)
	delete(eng.oc_stack)
	delete(eng.ir_clip_stack)
	delete(eng.saved_clips)
	raster.path_builder_destroy(&eng.path_builder)
	delete(eng.active_patterns)
	delete(eng.active_smask_refs)
	delete(eng.active_xobjects)
	delete(eng.base_ctm_stack)
	delete(eng.res_stack)
	delete(eng.eng_frames)
	gfx.gstate_stack_destroy(&eng.gstate_stack)
	virtual.arena_destroy(&eng.tok_arena)
	virtual.arena_destroy(&eng.arena)
	eng^ = {}
}

@(private)
push_resources :: proc(eng: ^Engine_Context, res: pdf.Dict) {
	append(&eng.res_stack, res)
	eng.res_epoch += 1
}

@(private)
pop_resources :: proc(eng: ^Engine_Context) {
	if len(eng.res_stack) > 0 {
		pop(&eng.res_stack)
		eng.res_epoch += 1
	}
}

// ---------- OCG / OCMD Visibility (ISO 32000-1 §8.11) ----------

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
				if tp, has_tp := pdf.dict_get_name(d, "Type"); has_tp && tp == "OCMD" {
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
	tp, _ := pdf.dict_get_name(d, "Type")
	if tp == "OCMD" {
		if ve_obj, has_ve := pdf.dict_get(d, "VE"); has_ve {
			res = eval_visibility_expression_iterative(eng, ve_obj)
		} else {
			policy := "AnyOn"
			if p_nm, has_p := pdf.dict_get_name(d, "P"); has_p {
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
							sub_tp, _ := pdf.dict_get_name(sd, "Type")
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

// ---------- ExtGState / SMask / Blend Mode ----------

// decode_giant_lattice_streaming streams a large Type 5 (Lattice Gouraud) shading directly
// from the PDF file through FlateDecode one row at a time, decimating subpixel grids on the fly
// so multi-100MB lattices never materialize full compressed + uncompressed buffers in RSS.
@(private)
decode_giant_lattice_streaming :: proc(
	eng: ^Engine_Context,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	desc: ^raster.Shading_Desc,
) -> ([]u8, bool) {
	if eng == nil || eng.doc == nil || eng.doc.security.enabled || desc == nil || desc.shading_type != .Lattice_Gouraud {
		return nil, false
	}
	if desc.vertices_per_row < 512 || stm.data_offset < 0 {
		return nil, false
	}
	length, lerr := pdf.resolve_stream_length(eng.doc, stm, owner)
	if lerr != .None || length < 4 * 1024 * 1024 || stm.data_offset + length > eng.doc.src.size {
		return nil, false
	}
	n_stream_comps := 1 if (desc.fn != nil || desc.batch_fn != nil || desc.grid_fn != nil) else gfx.color_space_num_components(desc.color_space)
	if n_stream_comps <= 0 || n_stream_comps > gfx.MAX_COLOR_COMPONENTS {
		return nil, false
	}
	bits_per_vert := u64(desc.bits_per_coord) * 2 + u64(desc.bits_per_comp) * u64(n_stream_comps)
	if bits_per_vert == 0 || (bits_per_vert % 8) != 0 {
		return nil, false
	}
	bytes_per_vert := int(bits_per_vert / 8)
	cols := int(desc.vertices_per_row)
	row_bytes := cols * bytes_per_vert
	if row_bytes <= 0 || row_bytes > 4 * 1024 * 1024 {
		return nil, false
	}

	specs, ok_specs := build_codec_filters_from_dict(eng.doc, stm.dict, context.temp_allocator, false, owner)
	if !ok_specs {
		return nil, false
	}
	defer {
		cleanup_codec_filter_specs(specs, context.temp_allocator)
		delete(specs, context.temp_allocator)
	}
	has_flate := false
	if len(specs) == 1 {
		if specs[0].kind != .FlateDecode || specs[0].params.flate.predictor.predictor > 1 {
			return nil, false
		}
		has_flate = true
	} else if len(specs) != 0 {
		return nil, false
	}

	// Keep >= 1.5 vertices per pixel along the page's longest side
	gs_cur := gfx.gstate_current(&eng.gstate_stack)
	max_px := max(int(math.ceil(max(gs_cur.clip_bbox.x1 - gs_cur.clip_bbox.x0, gs_cur.clip_bbox.y1 - gs_cur.clip_bbox.y0))), 512)
	stride := clamp(cols / ((max_px * 3) / 2), 1, 4)
	if stride < 2 {
		return nil, false
	}

	out_cols := (cols - 1) / stride + 1
	need_last_col := ((out_cols - 1) * stride) != (cols - 1)
	if need_last_col {
		out_cols += 1
	}

	sw := Source_Slice_Window_Reader{src = &eng.doc.src, off = stm.data_offset, rem = length}
	raw_io := source_window_as_io_reader(&sw)

	flate_dec: codec.Flate_Decoder
	flate_cs: codec.Codec_Stream
	active_io := raw_io
	if has_flate {
		max_unp := int(eng.doc.opts.max_stream_unpack)
		if codec.flate_init(&flate_dec, raw_io, max_unp, .Zlib, context.allocator) != .None {
			return nil, false
		}
		flate_cs = codec.flate_stream(&flate_dec)
		active_io = codec.codec_stream_as_io_reader(&flate_cs)
	}
	defer if has_flate {
		codec.codec_stream_destroy(&flate_cs)
	}

	row_buf := make([]u8, row_bytes, context.allocator)
	last_row_buf := make([]u8, row_bytes, context.allocator)
	defer delete(row_buf, context.allocator)
	defer delete(last_row_buf, context.allocator)

	out_row_bytes := out_cols * bytes_per_vert
	out_buf := make([dynamic]u8, 0, min(out_row_bytes * out_cols, 32 * 1024 * 1024), eng.allocator)

	emit_decimated_row :: #force_inline proc(dst: ^[dynamic]u8, src_row: []u8, cols, stride, bpv: int, need_last_col: bool) {
		old_len := len(dst^)
		out_cols := (cols - 1) / stride + 1 + (1 if need_last_col else 0)
		resize(dst, old_len + out_cols * bpv)
		d := dst^[old_len:]
		di := 0
		#no_bounds_check for c := 0; c < cols; c += stride {
			so := c * bpv
			for b in 0..<bpv {
				d[di + b] = src_row[so + b]
			}
			di += bpv
		}
		if need_last_col {
			so := (cols - 1) * bpv
			#no_bounds_check for b in 0..<bpv {
				d[di + b] = src_row[so + b]
			}
		}
	}

	row_idx := 0
	last_kept_row := -1
	have_last := false
	for {
		got := 0
		for got < row_bytes {
			n, rerr := io.read(active_io, row_buf[got:])
			if n > 0 {
				got += n
			}
			if rerr != nil {
				break
			}
			if n == 0 {
				break
			}
		}
		if got < row_bytes {
			break
		}
		if (row_idx % stride) == 0 {
			emit_decimated_row(&out_buf, row_buf, cols, stride, bytes_per_vert, need_last_col)
			last_kept_row = row_idx
		} else {
			copy(last_row_buf, row_buf)
			have_last = true
		}
		row_idx += 1
	}

	if row_idx < 2 {
		delete(out_buf)
		return nil, false
	}
	if have_last && last_kept_row != row_idx - 1 {
		emit_decimated_row(&out_buf, last_row_buf, cols, stride, bytes_per_vert, need_last_col)
	}

	desc.vertices_per_row = u64(out_cols)
	return out_buf[:], true
}

@(private)
parse_blend_mode_name :: proc(name: string) -> (gfx.Blend_Mode, bool) {
	switch name {
	case "Normal":     return .Normal, true
	case "Compatible": return .Compatible, true
	case "Multiply":   return .Multiply, true
	case "Screen":     return .Screen, true
	case "Overlay":    return .Overlay, true
	case "Darken":     return .Darken, true
	case "Lighten":    return .Lighten, true
	case "ColorDodge": return .Color_Dodge, true
	case "ColorBurn":  return .Color_Burn, true
	case "HardLight":  return .Hard_Light, true
	case "SoftLight":  return .Soft_Light, true
	case "Difference": return .Difference, true
	case "Exclusion":  return .Exclusion, true
	case "Hue":        return .Hue, true
	case "Saturation": return .Saturation, true
	case "Color":      return .Color, true
	case "Luminosity": return .Luminosity, true
	}
	return .Normal, false
}

@(private)
parse_cached_extgstate :: proc(eng: ^Engine_Context, d: pdf.Dict) -> Cached_ExtGState {
	c := Cached_ExtGState{}
	if lw, ok := pdf.dict_get_number(d, "LW"); ok {
		c.has_lw = true
		c.lw = lw
	}
	if lc, ok := pdf.dict_get_int(d, "LC"); ok && lc >= 0 && lc <= 2 {
		c.has_lc = true
		c.lc = gfx.Line_Cap(lc)
	}
	if lj, ok := pdf.dict_get_int(d, "LJ"); ok && lj >= 0 && lj <= 2 {
		c.has_lj = true
		c.lj = gfx.Line_Join(lj)
	}
	if ml, ok := pdf.dict_get_number(d, "ML"); ok {
		c.has_ml = true
		c.ml = ml
	}
	if fl, ok := pdf.dict_get_number(d, "FL"); ok {
		c.has_fl = true
		c.fl = fl
	}
	if ca_fill, ok := pdf.dict_get_number(d, "ca"); ok {
		c.has_ca_fill = true
		c.ca_fill = ca_fill
	}
	if ca_stroke, ok := pdf.dict_get_number(d, "CA"); ok {
		c.has_ca_stroke = true
		c.ca_stroke = ca_stroke
	}
	if ais, ok := pdf.dict_get_bool(d, "AIS"); ok {
		c.has_ais = true
		c.ais = ais
	}
	if tk, ok := pdf.dict_get_bool(d, "TK"); ok {
		c.has_tk = true
		c.tk = tk
	}
	if bm_obj, has_bm := pdf.dict_get(d, "BM"); has_bm {
		bm_res, _, ok_bm := resolve_to_arena(eng, bm_obj)
		if ok_bm {
			if nm, is_nm := bm_res.(pdf.Name); is_nm {
				if mode, ok_m := parse_blend_mode_name(string(nm)); ok_m {
					c.has_bm = true
					c.bm = mode
				}
			} else if arr, is_arr := bm_res.(pdf.Array); is_arr {
				for item in arr.items {
					if nm2, is_nm2 := item.(pdf.Name); is_nm2 {
						if mode, ok_m := parse_blend_mode_name(string(nm2)); ok_m {
							c.has_bm = true
							c.bm = mode
							break
						}
					}
				}
			}
		}
	}
	if d_obj, has_d := pdf.dict_get(d, "D"); has_d {
		if d_res, _, ok_dr := resolve_to_arena(eng, d_obj); ok_dr {
			if d_arr, is_arr := d_res.(pdf.Array); is_arr && len(d_arr.items) >= 2 {
				pat_obj, _, ok_p0 := resolve_to_arena(eng, d_arr.items[0])
				ph_obj, _, ok_p1 := resolve_to_arena(eng, d_arr.items[1])
				if ok_p0 && ok_p1 {
					if pat_arr, ok_pa := pat_obj.(pdf.Array); ok_pa {
						if phase, ok_ph := pdf.obj_as_f64(ph_obj); ok_ph {
							n := min(len(pat_arr.items), gfx.MAX_DASH_ARRAY_LEN)
							for i in 0..<n {
								el_res, _, ok_el := resolve_to_arena(eng, pat_arr.items[i])
								if ok_el {
									if v, ok_v := pdf.obj_as_f64(el_res); ok_v {
										c.dash[i] = v
									}
								}
							}
							c.has_dash = true
							c.dash_len = n
							c.dash_phase = phase
						}
					}
				}
			}
		}
	}
	if sm_obj, has_sm := pdf.dict_get(d, "SMask"); has_sm {
		c.has_smask = true
		if sm_nm, is_nm := sm_obj.(pdf.Name); is_nm && string(sm_nm) == "None" {
			c.smask_none = true
		} else {
			c.smask_obj = sm_obj
		}
	}
	if f_obj, has_f := pdf.dict_get(d, "Font"); has_f {
		if f_res, _, ok_fr := resolve_to_arena(eng, f_obj); ok_fr {
			if f_arr, is_fa := f_res.(pdf.Array); is_fa && len(f_arr.items) >= 2 {
				if sz_res, _, ok_sz := resolve_to_arena(eng, f_arr.items[1]); ok_sz {
					if sz, ok_num := pdf.obj_as_f64(sz_res); ok_num && gfx.is_finite_f64(sz) {
						c.has_font = true
						c.font_obj = f_arr.items[0]
						c.font_size = sz
					}
				}
			}
		}
	}
	return c
}

@(private)
apply_extgstate :: proc(eng: ^Engine_Context, gs_name: string) {
	obj, owner, found := lookup_resource(eng, "ExtGState", gs_name)
	if !found {
		return
	}
	c: Cached_ExtGState
	has_cached := false
	if owner.num != 0 {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		if cached, hit := eng.extgstate_cache[ref_key]; hit {
			c = cached
			has_cached = true
		}
	}
	if !has_cached {
		r_obj, _, ok_r := resolve_to_arena(eng, obj)
		if !ok_r {
			return
		}
		d, is_d := r_obj.(pdf.Dict)
		if !is_d {
			return
		}
		c = parse_cached_extgstate(eng, d)
		if owner.num != 0 {
			ref_key := (u64(owner.num) << 16) | u64(owner.gen)
			eng.extgstate_cache[ref_key] = c
		}
	}

	gs := gfx.gstate_current(&eng.gstate_stack)
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]

	if c.has_lw { _ = gfx.gstate_set_line_width(gs, c.lw) }
	if c.has_lc { gs.line_cap = c.lc }
	if c.has_lj { gs.line_join = c.lj }
	if c.has_ml { _ = gfx.gstate_set_miter_limit(gs, c.ml) }
	if c.has_fl { _ = gfx.gstate_set_flatness(gs, c.fl) }
	if c.has_ca_fill { _ = gfx.gstate_set_alpha_fill(gs, c.ca_fill) }
	if c.has_ca_stroke { _ = gfx.gstate_set_alpha_stroke(gs, c.ca_stroke) }
	if c.has_ais { gs.alpha_is_shape = c.ais }
	if c.has_tk { gs.text_knockout = c.tk }
	if c.has_bm { gs.blend_mode = c.bm }
	if c.has_dash { _ = gfx.gstate_set_dash(gs, c.dash[:c.dash_len], c.dash_phase) }
	if c.has_font { text_select_font_object(eng, c.font_obj, c.font_size) }

	if c.has_smask {
		if c.smask_none {
			ef.has_smask = false
			ef.smask_id = 0
			ef.smask_dict = {}
			ef.smask_ctm = gfx.MATRIX_IDENTITY
			gs.soft_mask = nil
		} else if sm_res, _, ok_sm := resolve_to_arena(eng, c.smask_obj); ok_sm {
			if sm_dict, is_smd := sm_res.(pdf.Dict); is_smd {
				s_name, has_s := pdf.dict_get_name(sm_dict, "S")
				_, has_g := pdf.dict_get(sm_dict, "G")
				if has_s && (s_name == "Alpha" || s_name == "Luminosity") && has_g {
					ef.has_smask = true
					ef.smask_id = eng.next_smask_id
					eng.next_smask_id += 1
					ef.smask_dict = sm_dict
					ef.smask_ctm = gs.ctm
				}
			}
		}
	}
}

@(private)
engine_arena_within_budget :: #force_inline proc "contextless" (eng: ^Engine_Context) -> bool {
	return eng != nil && eng.arena.total_used < MAX_ENGINE_ARENA_BYTES
}

@(private)
make_arena_rect_path :: proc(alloc: mem.Allocator, x, y, w, h: f64) -> raster.Path {
	verbs := make([]raster.Path_Verb, 5, alloc)
	pts := make([]gfx.Vec2, 4, alloc)
	verbs[0] = .Move_To
	verbs[1] = .Line_To
	verbs[2] = .Line_To
	verbs[3] = .Line_To
	verbs[4] = .Close
	pts[0] = {x, y}
	pts[1] = {x + w, y}
	pts[2] = {x + w, y + h}
	pts[3] = {x, y + h}
	return raster.Path{verbs = verbs, points = pts}
}

@(private)
ref_in_obj_list :: proc "contextless" (list: []pdf.Obj_Ref, ref: pdf.Obj_Ref) -> bool {
	if ref.num == 0 {
		return false
	}
	for a in list {
		if a.num == ref.num && a.gen == ref.gen {
			return true
		}
	}
	return false
}

@(private)
pack_outer_gstate_color_key :: proc(gs: ^gfx.Graphics_State) -> u64 {
	f := gfx.gstate_resolve_fill_rgba(gs)
	s := gfx.gstate_resolve_stroke_rgba(gs)
	q :: #force_inline proc "contextless" (v: f64) -> u64 {
		return u64(clamp(int(math.round(v * 255.0)), 0, 255))
	}
	ais := u64(1) if gs.alpha_is_shape else u64(0)
	return q(f.r) | (q(f.g) << 8) | (q(f.b) << 16) | (q(s.r) << 24) | (q(s.g) << 32) | (q(s.b) << 40) | (ais << 48)
}

@(private)
ir_is_unified :: #force_inline proc "contextless" (eng: ^Engine_Context) -> bool {
	return eng != nil && eng.ledger != nil && !eng.ledger.bucket_on_emit
}

@(private)
gfx_to_ir_blend_mode :: proc "contextless" (bm: gfx.Blend_Mode) -> ir.Blend_Mode {
	switch bm {
	case .Normal, .Compatible: return .Normal
	case .Multiply:            return .Multiply
	case .Screen:              return .Screen
	case .Overlay:             return .Overlay
	case .Darken:              return .Darken
	case .Lighten:             return .Lighten
	case .Color_Dodge:         return .Color_Dodge
	case .Color_Burn:          return .Color_Burn
	case .Hard_Light:          return .Hard_Light
	case .Soft_Light:          return .Soft_Light
	case .Difference:          return .Difference
	case .Exclusion:           return .Exclusion
	case .Hue:                 return .Hue
	case .Saturation:          return .Saturation
	case .Color:               return .Color
	case .Luminosity:          return .Luminosity
	}
	return .Normal
}

@(private)
ir_to_common_mat :: #force_inline proc "contextless" (m: gfx.Matrix_2D) -> common.Matrix {
	return common.Matrix{m.a, m.b, m.c, m.d, m.e, m.f}
}

@(private)
ir_emit_ctm :: proc(eng: ^Engine_Context, m: gfx.Matrix_2D) -> u32 {
	if eng.ledger == nil {
		return ir.CTM_IDENTITY
	}
	if m == gfx.MATRIX_IDENTITY {
		return ir.CTM_IDENTITY
	}
	if eng.last_ir_ctm_valid && eng.last_ir_ctm == m {
		return eng.last_ir_ctm_id
	}
	id, err := ir.ledger_add_ctm(eng.ledger, ir_to_common_mat(m))
	if err != .None {
		return ir.CTM_IDENTITY
	}
	eng.last_ir_ctm_valid = true
	eng.last_ir_ctm = m
	eng.last_ir_ctm_id = id
	return id
}

@(private)
ir_add_path_with_rect :: proc(eng: ^Engine_Context, p: raster.Path, path_rect: common.Rect) -> (path_id: u32, ok: bool) {
	if eng.ledger == nil || len(p.verbs) == 0 {
		return 0, false
	}
	#assert(size_of(raster.Path_Verb) == size_of(ir.Path_Verb))
	#assert(u8(raster.Path_Verb.Move_To) == u8(ir.Path_Verb.Move_To))
	#assert(u8(raster.Path_Verb.Line_To) == u8(ir.Path_Verb.Line_To))
	#assert(u8(raster.Path_Verb.Quad_To) == u8(ir.Path_Verb.Quad_To))
	#assert(u8(raster.Path_Verb.Cubic_To) == u8(ir.Path_Verb.Cubic_To))
	#assert(u8(raster.Path_Verb.Close) == u8(ir.Path_Verb.Close))
	#assert(size_of(gfx.Vec2) == size_of(common.Vec2))
	#assert(offset_of(gfx.Vec2, x) == 0 && offset_of(gfx.Vec2, y) == size_of(f64))
	ir_verbs := transmute([]ir.Path_Verb)p.verbs
	ir_pts := transmute([]common.Vec2)p.points
	pid, perr := ir.ledger_add_path(eng.ledger, ir_verbs, ir_pts, path_rect)
	if perr != .None {
		return 0, false
	}
	return pid, true
}

@(private)
ir_add_path :: proc(eng: ^Engine_Context, p: raster.Path) -> (path_id: u32, path_rect: common.Rect, ok: bool) {
	if eng.ledger == nil || len(p.verbs) == 0 {
		return 0, {}, false
	}
	pbbox := raster.path_compute_bbox(p)
	path_rect = common.Rect{pbbox.x0, pbbox.y0, pbbox.x1, pbbox.y1}
	pid, ok_p := ir_add_path_with_rect(eng, p, path_rect)
	return pid, path_rect, ok_p
}

@(private)
emit_ir_state_cmd :: proc(eng: ^Engine_Context, is_save: bool) {
	if !ir_is_unified(eng) {
		return
	}
	if is_save {
		_, _, _ = ir.ledger_emit_save_state(eng.ledger)
	} else {
		_, _, _ = ir.ledger_emit_restore_state(eng.ledger)
	}
}

@(private)
emit_ir_clip_cmd :: proc(eng: ^Engine_Context, p: raster.Path, rule: ir.Fill_Rule, flatness: f64, ctm: gfx.Matrix_2D) {
	if !ir_is_unified(eng) || len(p.verbs) == 0 {
		return
	}
	path_id, path_rect, ok_p := ir_add_path(eng, p)
	if !ok_p {
		return
	}
	ctm_id := ir_emit_ctm(eng, ctm)
	dev_bb := common.rect_transform(ir_to_common_mat(ctm), path_rect)
	cur_clip := eng.ir_clip_stack[len(eng.ir_clip_stack) - 1]
	if next_clip, cerr := ir.ledger_push_clip(eng.ledger, cur_clip, path_id, rule, dev_bb, ctm_id, flatness); cerr == .None {
		eng.ir_clip_stack[len(eng.ir_clip_stack) - 1] = next_clip
		_, _, _ = ir.ledger_emit_clip_path(eng.ledger, next_clip, dev_bb, ctm_id)
		if eng.flush_fn != nil && len(eng.active_patterns) == 0 && eng.smask_depth == 0 && len(eng.saved_clips) < 64 {
			c_verbs := make([]raster.Path_Verb, len(p.verbs), eng.arena_alloc)
			c_pts   := make([]gfx.Vec2, len(p.points), eng.arena_alloc)
			copy(c_verbs, p.verbs)
			copy(c_pts, p.points)
			append(&eng.saved_clips, Saved_Clip_Entry{
				depth    = len(eng.ir_clip_stack) - 1,
				path     = raster.Path{verbs = c_verbs, points = c_pts},
				rule     = rule,
				flatness = flatness,
				ctm      = ctm,
			})
		}
	}
}

@(private)
engine_maybe_flush_ledger :: proc(eng: ^Engine_Context) {
	if eng.flush_fn == nil || eng.ledger == nil || eng.ledger.arena == nil {
		return
	}
	if eng.group_depth > 0 || eng.smask_depth > 0 || len(eng.active_patterns) > 0 || eng.text_state.in_tk_group || len(eng.saved_clips) > 32 {
		return
	}
	if len(eng.eng_frames) > 0 && eng.eng_frames[len(eng.eng_frames) - 1].smask_id != 0 {
		return
	}
	if eng.ledger.prim_count < 200_000 && common.page_ir_arena_used(eng.ledger.arena) < 24 * mem.Megabyte {
		return
	}
	_ = eng.flush_fn(eng.flush_ctx)
}

@(private)
emit_ir_group_begin :: proc(eng: ^Engine_Context, isolated, knockout: bool, alpha: f64, bm: gfx.Blend_Mode, bbox: common.Rect) {
	if !ir_is_unified(eng) {
		return
	}
	if gid, gerr := ir.ledger_add_group(eng.ledger, ir.Group_Desc{
		isolated   = isolated,
		knockout   = knockout,
		alpha      = f32(alpha),
		blend_mode = gfx_to_ir_blend_mode(bm),
		bbox       = bbox,
	}); gerr == .None {
		_, _, _ = ir.ledger_emit_group_begin(eng.ledger, gid, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1])
	}
}

@(private)
emit_ir_group_begin_at :: proc(eng: ^Engine_Context, at_id: u32, isolated, knockout: bool, alpha: f64, bm: gfx.Blend_Mode, bbox: common.Rect) {
	if !ir_is_unified(eng) {
		return
	}
	if gid, gerr := ir.ledger_add_group(eng.ledger, ir.Group_Desc{
		isolated   = isolated,
		knockout   = knockout,
		alpha      = f32(alpha),
		blend_mode = gfx_to_ir_blend_mode(bm),
		bbox       = bbox,
	}); gerr == .None {
		_, _, _ = ir.ledger_insert_group_begin_at(eng.ledger, at_id, gid, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1])
	}
}

// Strokes `p` with a tiling or shading pattern by rasterizing the stroke into an isolated
// group's Alpha SMask and filling the stroke coverage with the pattern (ISO 32000-1 §8.7).
@(private)
emit_ir_patterned_stroke :: proc(
	eng: ^Engine_Context,
	p: raster.Path,
	gs: ^gfx.Graphics_State,
	ef: ^Engine_State_Frame,
	ctm: gfx.Matrix_2D,
) {
	if eng.ledger == nil || len(p.verbs) == 0 || gs.alpha_stroke <= 0.0 {
		return
	}
	ir_bb := eng.ledger.bounds
	emit_ir_group_begin(eng, true, false, gs.alpha_stroke, gs.blend_mode, ir_bb)
	emit_ir_smask_cmd(eng, .Begin_SMask, gfx.Soft_Mask{kind = .Alpha})
	gs_mask := gs^
	gs_mask.alpha_stroke = 1.0
	gs_mask.blend_mode = .Normal
	white := gfx.RGBA_F64{1, 1, 1, 1}
	emit_ir_path_draw(eng, p, .Path_Stroke, .Non_Zero, &gs_mask, ctm, &white)
	emit_ir_smask_cmd(eng, .End_SMask)

	page_rect := make_arena_rect_path(eng.arena_alloc, ir_bb.x0, ir_bb.y0, ir_bb.x1 - ir_bb.x0, ir_bb.y1 - ir_bb.y0)
	if ef.stroke_shading_pat != nil {
		pat_ctm := gfx.matrix_multiply(ef.stroke_pat_matrix, ef.stroke_pat_base_ctm)
		emit_ir_shading_draw(eng, ef.stroke_shading_pat, gfx.MATRIX_IDENTITY, 1.0, .Normal, gs.alpha_is_shape, page_rect, .Non_Zero, true, true, pat_ctm, gs.flatness)
	} else if ef.stroke_pattern != nil {
		c_pat := ef.stroke_uncol_rgba
		c_pat.a = 1.0
		emit_ir_pattern_draw(eng, page_rect, .Non_Zero, gfx.MATRIX_IDENTITY, gs.flatness, c_pat, .Normal, gs.alpha_is_shape, ef.stroke_pattern, true, ef.stroke_pat_base_ctm)
	}
	emit_ir_group_end(eng)
}

@(private)
emit_ir_group_end :: proc(eng: ^Engine_Context) {
	if !ir_is_unified(eng) {
		return
	}
	_, _, _ = ir.ledger_emit_group_end(eng.ledger, 0, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1])
}

@(private)
emit_ir_smask_cmd :: proc(eng: ^Engine_Context, kind: ir.Primitive_Kind, sm: gfx.Soft_Mask = {}) {
	if !ir_is_unified(eng) {
		return
	}
	#partial switch kind {
	case .Clear_SMask:
		_, _, _ = ir.ledger_emit_smask_clear(eng.ledger)
	case .End_SMask:
		_, _, _ = ir.ledger_emit_smask_end(eng.ledger)
		if eng.smask_depth > 0 {
			eng.smask_depth -= 1
		}
	case .Begin_SMask:
		eng.smask_depth += 1
		if sm_id, serr := ir.ledger_add_smask(eng.ledger, ir.SMask_Desc{
			kind         = .Alpha if sm.kind == .Alpha else .Luminosity,
			has_bc       = sm.has_bc,
			bc           = sm.bc,
			tr_proc      = rawptr(sm.tr_proc),
			tr_user_data = sm.tr_user_data,
		}); serr == .None {
			_, _, _ = ir.ledger_emit_smask_begin(eng.ledger, sm_id)
		}
	}
}

@(private)
emit_ir_shading_draw :: proc(
	eng: ^Engine_Context,
	sh_desc: ^raster.Shading_Desc,
	ctm: gfx.Matrix_2D,
	alpha: f64,
	bm: gfx.Blend_Mode,
	alpha_is_shape: bool,
	p: raster.Path = {},
	rule: ir.Fill_Rule = .Non_Zero,
	has_shape: bool = false,
	has_pattern_base_ctm: bool = false,
	pattern_base_ctm: gfx.Matrix_2D = gfx.MATRIX_IDENTITY,
	flatness: f64 = 1.0,
) {
	if eng.ledger == nil || sh_desc == nil {
		return
	}
	path_id := u32(0)
	dev_bb := eng.ledger.bounds
	if has_shape && len(p.verbs) > 0 {
		pid, prect, ok_p := ir_add_path(eng, p)
		if !ok_p {
			return
		}
		path_id = pid
		dev_bb = common.rect_transform(ir_to_common_mat(ctm), prect)
	} else {
		gs_cur := gfx.gstate_current(&eng.gstate_stack)
		dev_bb = common.Rect{gs_cur.clip_bbox.x0, gs_cur.clip_bbox.y0, gs_cur.clip_bbox.x1, gs_cur.clip_bbox.y1}
	}
	style_id, serr := ir.ledger_add_style(eng.ledger, ir.Style_Input{
		fill_color     = {0, 0, 0, f32(alpha)},
		blend_mode     = gfx_to_ir_blend_mode(bm),
		flatness       = flatness,
		alpha_is_shape = alpha_is_shape,
		fill_rule      = rule,
	})
	if serr != .None {
		return
	}
	use_bg := sh_desc.has_background && has_shape
	bg_col := gfx.RGBA_F64{}
	if use_bg && sh_desc.color_space != nil {
		bg_col = gfx.color_to_srgb_rgba(sh_desc.color_space, sh_desc.background, alpha)
	}
	sh_id, sh_err := ir.ledger_add_shading_draw(eng.ledger, ir.Shading_Draw_Desc{
		shading_ptr          = rawptr(sh_desc),
		transform            = ir_to_common_mat(ctm),
		has_background       = use_bg,
		background           = {f32(bg_col.r), f32(bg_col.g), f32(bg_col.b), f32(bg_col.a)},
		path_id              = path_id,
		rule                 = rule,
		has_shape            = has_shape,
		has_pattern_base_ctm = has_pattern_base_ctm,
		pattern_base_ctm     = ir_to_common_mat(pattern_base_ctm),
	})
	if sh_err != .None {
		return
	}
	ctm_id := ir_emit_ctm(eng, ctm)
	flags: ir.Primitive_Flags
	if rule == .Non_Zero { flags += {.Non_Zero_Fill} }
	if alpha_is_shape { flags += {.Alpha_Is_Shape} }
	if has_shape { flags += {.Has_Shading_Shape} }
	if has_pattern_base_ctm { flags += {.Has_Pattern_Base_CTM} }
	_, _, _ = ir.ledger_add_primitive(eng.ledger, .Shading, dev_bb, sh_id, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1], style_id, ir.SEMANTIC_NONE, flags, ctm_id)
}

@(private)
emit_ir_pattern_draw :: proc(
	eng: ^Engine_Context,
	p: raster.Path,
	rule: ir.Fill_Rule,
	ctm: gfx.Matrix_2D,
	flatness: f64,
	color: gfx.RGBA_F64,
	bm: gfx.Blend_Mode,
	alpha_is_shape: bool,
	pat: ^raster.Tiling_Pattern_Desc,
	has_base_ctm: bool,
	base_ctm: gfx.Matrix_2D,
) {
	if eng.ledger == nil || pat == nil || len(p.verbs) == 0 {
		return
	}
	path_id, path_rect, ok_p := ir_add_path(eng, p)
	if !ok_p {
		return
	}
	style_id, serr := ir.ledger_add_style(eng.ledger, ir.Style_Input{
		fill_color     = {f32(color.r), f32(color.g), f32(color.b), f32(color.a)},
		blend_mode     = gfx_to_ir_blend_mode(bm),
		flatness       = flatness,
		alpha_is_shape = alpha_is_shape,
		fill_rule      = rule,
	})
	if serr != .None {
		return
	}
	pat_id, perr := ir.ledger_add_pattern_draw(eng.ledger, ir.Pattern_Draw_Desc{
		pattern_ptr  = rawptr(pat),
		path_id      = path_id,
		rule         = rule,
		has_base_ctm = has_base_ctm,
		base_ctm     = ir_to_common_mat(base_ctm),
	})
	if perr != .None {
		return
	}
	ctm_id := ir_emit_ctm(eng, ctm)
	dev_bb := common.rect_transform(ir_to_common_mat(ctm), path_rect)
	flags: ir.Primitive_Flags
	if rule == .Non_Zero { flags += {.Non_Zero_Fill} }
	if alpha_is_shape { flags += {.Alpha_Is_Shape} }
	if has_base_ctm { flags += {.Has_Pattern_Base_CTM} }
	_, _, _ = ir.ledger_add_primitive(eng.ledger, .Fill_Pattern, dev_bb, pat_id, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1], style_id, ir.SEMANTIC_NONE, flags, ctm_id)
}

@(private)
ensure_smask_synced :: proc(eng: ^Engine_Context) {
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	if ef.smask_id == ef.raster_smask_id {
		return
	}
	if !ef.has_smask {
		emit_ir_smask_cmd(eng, .Clear_SMask)
		ef.raster_smask_id = 0
		return
	}
	ef.raster_smask_id = ef.smask_id
	apply_extgstate_smask(eng, ef.smask_dict, ef.smask_ctm)
}

@(private)
apply_extgstate_smask :: proc(eng: ^Engine_Context, sm_dict: pdf.Dict, smask_ctm: gfx.Matrix_2D) {
	s_name, has_s := pdf.dict_get_name(sm_dict, "S")
	if !has_s || (s_name != "Alpha" && s_name != "Luminosity") {
		return
	}
	g_obj, has_g := pdf.dict_get(sm_dict, "G")
	if !has_g {
		return
	}
	g_ref, is_gref := g_obj.(pdf.Obj_Ref)
	if is_gref {
		for active in eng.active_smask_refs {
			if active.num == g_ref.num && active.gen == g_ref.gen {
				// Cycle guard (smask_propia)
				return
			}
		}
	}
	if len(eng.active_smask_refs) >= 16 {
		return
	}
	if len(eng.active_smask_refs) > 0 {
		if eng.nested_smask_calls >= MAX_NESTED_SMASK_CALLS {
			return
		}
		eng.nested_smask_calls += 1
	}

	sm := gfx.Soft_Mask{
		kind = .Alpha if s_name == "Alpha" else .Luminosity,
	}
	if bc_obj, has_bc := pdf.dict_get(sm_dict, "BC"); has_bc {
		bc_vals, ok_bc := parse_f64_array(eng.doc, bc_obj, 4, context.temp_allocator)
		if ok_bc {
			defer delete(bc_vals, context.temp_allocator)
			sm.has_bc = true
			if len(bc_vals) >= 4 {
				cv := gfx.color_value_slice(bc_vals[:4])
				rgb_bc := gfx.color_to_srgb_rgba(&gfx.DEVICE_CMYK_CS, cv, 1.0)
				sm.bc = {rgb_bc.r, rgb_bc.g, rgb_bc.b}
			} else if len(bc_vals) >= 3 {
				sm.bc = {bc_vals[0], bc_vals[1], bc_vals[2]}
			} else if len(bc_vals) == 1 {
				sm.bc = {bc_vals[0], bc_vals[0], bc_vals[0]}
			}
		}
	}
	if tr_obj, has_tr := pdf.dict_get(sm_dict, "TR"); has_tr {
		cached_tr := false
		if tr_ref, is_tr_ref := tr_obj.(pdf.Obj_Ref); is_tr_ref && tr_ref.num != 0 {
			tr_key := (u64(tr_ref.num) << 16) | u64(tr_ref.gen)
			if fn_hit, ok_hit := eng.tr_fn_cache[tr_key]; ok_hit {
				sm.tr_proc, sm.tr_user_data = pdf_function_as_transfer_proc(fn_hit)
				cached_tr = true
			} else if fn, ferr := parse_pdf_function(eng.doc, tr_obj, nil, 0, eng.allocator); ferr == .None && fn != nil {
				append(&eng.owned_funcs, fn)
				eng.tr_fn_cache[tr_key] = fn
				sm.tr_proc, sm.tr_user_data = pdf_function_as_transfer_proc(fn)
				cached_tr = true
			}
		}
		if !cached_tr {
			if fn, ferr := parse_pdf_function(eng.doc, tr_obj, nil, 0, eng.allocator); ferr == .None && fn != nil {
				append(&eng.owned_funcs, fn)
				sm.tr_proc, sm.tr_user_data = pdf_function_as_transfer_proc(fn)
			}
		}
	}

	emit_ir_smask_cmd(eng, .Begin_SMask, sm)
	if is_gref {
		append(&eng.active_smask_refs, g_ref)
	}
	// Isolate Form XObject cycle stack and path builder while evaluating SMask /G (mascara_misma / mascara_cmyk)
	saved_active_xo := eng.active_xobjects
	eng.active_xobjects = make([dynamic]pdf.Obj_Ref, 0, 16, eng.allocator)
	saved_pb := eng.path_builder
	raster.path_builder_init(&eng.path_builder, eng.allocator)
	saved_cur_pt := eng.cur_pt
	saved_sub := eng.subpath_start
	saved_has_pt := eng.has_cur_pt
	saved_clip := eng.pending_clip
	eng.cur_pt = {}
	eng.subpath_start = {}
	eng.has_cur_pt = false
	eng.pending_clip = .None
	// ISO 32000-1 §11.6.5.2: evaluate /G in the coordinate system active when `gs` set /SMask,
	// with all other graphics state parameters initialized to defaults (no outer clip/alpha/blend/smask).
	saved_gs := gfx.gstate_current(&eng.gstate_stack)^
	saved_ef := eng.eng_frames[len(eng.eng_frames) - 1]
	sm_bbox := gfx.Rect_F64{eng.ledger.bounds.x0, eng.ledger.bounds.y0, eng.ledger.bounds.x1, eng.ledger.bounds.y1} if eng.ledger != nil else gfx.RECT_INFINITE
	sm_gs := gfx.graphics_state_default(sm_bbox)
	sm_gs.ctm = smask_ctm
	gfx.gstate_current(&eng.gstate_stack)^ = sm_gs
	eng.eng_frames[len(eng.eng_frames) - 1] = Engine_State_Frame{}
	saved_ts := push_isolated_text_state(eng)
	g_resolved, g_owner, ok_gr := resolve_to_arena(eng, g_obj)
	if ok_gr {
		if g_stm, is_stm := g_resolved.(pdf.Stream_Ref); is_stm {
			exec_form_xobject(eng, g_stm, g_owner, force_no_group = true)
		}
	}
	pop_isolated_text_state(eng, saved_ts)
	gfx.gstate_current(&eng.gstate_stack)^ = saved_gs
	eng.eng_frames[len(eng.eng_frames) - 1] = saved_ef
	raster.path_builder_destroy(&eng.path_builder)
	eng.path_builder = saved_pb
	eng.cur_pt = saved_cur_pt
	eng.subpath_start = saved_sub
	eng.has_cur_pt = saved_has_pt
	eng.pending_clip = saved_clip
	delete(eng.active_xobjects)
	eng.active_xobjects = saved_active_xo
	if is_gref {
		pop(&eng.active_smask_refs)
	}
	emit_ir_smask_cmd(eng, .End_SMask)
}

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
	isolated := false
	knockout := false
	if !force_no_group {
		if grp_obj, has_grp := pdf.dict_get(stm.dict, "Group"); has_grp {
			if g_res, _, ok_gr := resolve_to_arena(eng, grp_obj); ok_gr {
				if g_dict, is_gd := g_res.(pdf.Dict); is_gd {
					isolated, _ = pdf.dict_get_bool(g_dict, "I")
					knockout, _ = pdf.dict_get_bool(g_dict, "K")
					has_group = true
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
			skey := Subpixel_Form_Key{ref_key = ref_key, color_key = col_key}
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
				skey := Form_Raster_Key{ref_key = ref_key, tex_w = tex_w, tex_h = tex_h, color_key = col_key}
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
			rkey := Form_Raster_Key{ref_key = ref_key, tex_w = tex_w, tex_h = tex_h, color_key = col_key}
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
compile_tiling_pattern :: proc(
	eng: ^Engine_Context,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
) -> (^raster.Tiling_Pattern_Desc, bool) {
	if owner.num != 0 {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		if cached_pat, hit := eng.pattern_cache[ref_key]; hit {
			return cached_pat, true
		}
		for a in eng.active_patterns {
			if a.num == owner.num && a.gen == owner.gen {
				return nil, false
			}
		}
	}
	if len(eng.active_patterns) >= raster.MAX_PATTERN_DEPTH {
		return nil, false
	}

	paint_type_i, _ := pdf.dict_get_int(stm.dict, "PaintType")
	tiling_type_i, _ := pdf.dict_get_int(stm.dict, "TilingType")
	x_step, ok_xs := pdf.dict_get_number(stm.dict, "XStep")
	y_step, ok_ys := pdf.dict_get_number(stm.dict, "YStep")
	bbox, ok_bb := read_rect_f64(eng, stm.dict, "BBox")
	if !ok_xs || !ok_ys || !ok_bb || abs(x_step) <= 1e-300 || abs(y_step) <= 1e-300 {
		return nil, false
	}

	pat_matrix := read_matrix_2d(eng, stm.dict, "Matrix", gfx.MATRIX_IDENTITY)

	// Compile pattern stream commands into an isolated Display_Ledger, then materialize Tiling_Pattern_Desc.cmds.
	pat_ir_arena: common.Page_IR_Arena
	if common.page_ir_arena_init(&pat_ir_arena) != nil {
		return nil, false
	}
	pat_ledger: ir.Display_Ledger
	if ir.ledger_init(&pat_ledger, &pat_ir_arena, common.Rect{-1e6, -1e6, 1e6, 1e6}, 1e6, skip_tile_bucketing = true) != .None {
		common.page_ir_arena_destroy(&pat_ir_arena)
		return nil, false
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

	pat, _ := new(raster.Tiling_Pattern_Desc, eng.arena_alloc)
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
	if owner.num != 0 && (has_res || len(eng.res_stack) <= 1) {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		eng.pattern_cache[ref_key] = pat
	}
	return pat, true
}

// ---------- Image XObject & Inline Image Decoding (incl. Giant Image Streaming) ----------

@(private)
image_sampler_fn :: proc(in_vals: []f64, out_vals: []f64, raw_ctx: rawptr) -> bool {
	ctx := (^Image_Sampler_Ctx)(raw_ctx)
	if ctx == nil || ctx.width <= 0 || ctx.height <= 0 || len(ctx.rgba_pixels) < ctx.width * ctx.height {
		return false
	}
	u := gfx.clamp01(in_vals[0])
	v := gfx.clamp01(in_vals[1])

	// PDF image space: (0, 1) is top-left (row 0), (1, 0) is bottom-right (row H-1)
	fx := u * f64(ctx.width) - 0.5
	fy := (1.0 - v) * f64(ctx.height) - 0.5

	if !ctx.interpolate || ctx.width == 1 || ctx.height == 1 {
		ix := clamp(int(math.floor(u * f64(ctx.width))), 0, ctx.width - 1)
		iy := clamp(int(math.floor((1.0 - v) * f64(ctx.height))), 0, ctx.height - 1)
		p := ctx.rgba_pixels[iy * ctx.width + ix]
		out_vals[0] = p.r
		out_vals[1] = p.g
		out_vals[2] = p.b
		return true
	}

	x0 := clamp(int(math.floor(fx)), 0, ctx.width - 1)
	y0 := clamp(int(math.floor(fy)), 0, ctx.height - 1)
	x1 := min(x0 + 1, ctx.width - 1)
	y1 := min(y0 + 1, ctx.height - 1)
	tx := clamp(fx - f64(x0), 0.0, 1.0)
	ty := clamp(fy - f64(y0), 0.0, 1.0)

	p00 := ctx.rgba_pixels[y0 * ctx.width + x0]
	p10 := ctx.rgba_pixels[y0 * ctx.width + x1]
	p01 := ctx.rgba_pixels[y1 * ctx.width + x0]
	p11 := ctx.rgba_pixels[y1 * ctx.width + x1]

	bilerp :: #force_inline proc "contextless" (a, b, c, d, tx, ty: f64) -> f64 {
		top := a + tx * (b - a)
		bot := c + tx * (d - c)
		return top + ty * (bot - top)
	}
	if ctx.has_alpha {
		a_i := bilerp(p00.a, p10.a, p01.a, p11.a, tx, ty)
		if a_i <= 1e-6 {
			out_vals[0] = 0
			out_vals[1] = 0
			out_vals[2] = 0
			return true
		}
		pr := bilerp(p00.r * p00.a, p10.r * p10.a, p01.r * p01.a, p11.r * p11.a, tx, ty)
		pg := bilerp(p00.g * p00.a, p10.g * p10.a, p01.g * p01.a, p11.g * p11.a, tx, ty)
		pb := bilerp(p00.b * p00.a, p10.b * p10.a, p01.b * p01.a, p11.b * p11.a, tx, ty)
		inv_a := 1.0 / a_i
		out_vals[0] = gfx.clamp01(pr * inv_a)
		out_vals[1] = gfx.clamp01(pg * inv_a)
		out_vals[2] = gfx.clamp01(pb * inv_a)
		return true
	}
	out_vals[0] = bilerp(p00.r, p10.r, p01.r, p11.r, tx, ty)
	out_vals[1] = bilerp(p00.g, p10.g, p01.g, p11.g, tx, ty)
	out_vals[2] = bilerp(p00.b, p10.b, p01.b, p11.b, tx, ty)
	return true
}

@(private)
image_alpha_sampler_fn :: proc(in_vals: []f64, out_vals: []f64, raw_ctx: rawptr) -> bool {
	ctx := (^Image_Sampler_Ctx)(raw_ctx)
	if ctx == nil || ctx.width <= 0 || ctx.height <= 0 || len(ctx.rgba_pixels) < ctx.width * ctx.height {
		return false
	}
	u := gfx.clamp01(in_vals[0])
	v := gfx.clamp01(in_vals[1])
	if !ctx.interpolate || ctx.width == 1 || ctx.height == 1 {
		ix := clamp(int(math.floor(u * f64(ctx.width))), 0, ctx.width - 1)
		iy := clamp(int(math.floor((1.0 - v) * f64(ctx.height))), 0, ctx.height - 1)
		a := ctx.rgba_pixels[iy * ctx.width + ix].a
		out_vals[0] = a
		out_vals[1] = a
		out_vals[2] = a
		return true
	}
	fx := u * f64(ctx.width) - 0.5
	fy := (1.0 - v) * f64(ctx.height) - 0.5
	x0 := clamp(int(math.floor(fx)), 0, ctx.width - 1)
	y0 := clamp(int(math.floor(fy)), 0, ctx.height - 1)
	x1 := min(x0 + 1, ctx.width - 1)
	y1 := min(y0 + 1, ctx.height - 1)
	tx := clamp(fx - f64(x0), 0.0, 1.0)
	ty := clamp(fy - f64(y0), 0.0, 1.0)
	a00 := ctx.rgba_pixels[y0 * ctx.width + x0].a
	a10 := ctx.rgba_pixels[y0 * ctx.width + x1].a
	a01 := ctx.rgba_pixels[y1 * ctx.width + x0].a
	a11 := ctx.rgba_pixels[y1 * ctx.width + x1].a
	top := a00 + tx * (a10 - a00)
	bot := a01 + tx * (a11 - a01)
	a := gfx.clamp01(top + ty * (bot - top))
	out_vals[0] = a
	out_vals[1] = a
	out_vals[2] = a
	return true
}

@(private)
unpack_sampled_pixel :: proc(row_bytes: []u8, n_comps, bpc, sx: int, out_norm: []f64, out_raw: []u32) {
	if bpc == 8 {
		base := sx * n_comps
		for j in 0..<n_comps {
			if base + j < len(row_bytes) {
				v := u32(row_bytes[base + j])
				out_raw[j] = v
				out_norm[j] = f64(v) / 255.0
			} else {
				out_raw[j] = 0
				out_norm[j] = 0.0
			}
		}
		return
	}
	if bpc == 16 {
		base := sx * n_comps * 2
		for j in 0..<n_comps {
			if base + j * 2 + 1 < len(row_bytes) {
				v := (u32(row_bytes[base + j * 2]) << 8) | u32(row_bytes[base + j * 2 + 1])
				out_raw[j] = v
				out_norm[j] = f64(v) / 65535.0
			} else {
				out_raw[j] = 0
				out_norm[j] = 0.0
			}
		}
		return
	}
	max_v := f64((u32(1) << uint(bpc)) - 1)
	bit_off := i64(sx) * i64(n_comps * bpc)
	for j in 0..<n_comps {
		b_pos := bit_off + i64(j * bpc)
		byte_idx := int(b_pos / 8)
		bit_idx := u8(b_pos % 8)
		br := Sample_Bit_Reader{data = row_bytes, byte_pos = byte_idx, bit_pos = bit_idx}
		v, ok := sample_read_bits(&br, bpc)
		if ok {
			out_raw[j] = v
			out_norm[j] = f64(v) / max_v
		} else {
			out_raw[j] = 0
			out_norm[j] = 0.0
		}
	}
}

@(private)
normalize_decoded_cs_and_decode :: proc(
	orig_cs: ^gfx.Color_Space,
	orig_dec: []f64,
	orig_comps: int,
	dec_comps: int,
	allocator: mem.Allocator,
) -> (cs: ^gfx.Color_Space, dec: []f64, owns_dec: bool) {
	if dec_comps == orig_comps && len(orig_dec) >= 2 * dec_comps {
		return orig_cs, orig_dec, false
	}
	out_dec := make([]f64, 2 * dec_comps, allocator)
	for j in 0..<dec_comps {
		out_dec[2 * j] = 0.0
		out_dec[2 * j + 1] = 1.0
	}
	eff_cs: ^gfx.Color_Space = &gfx.DEVICE_RGB_CS
	switch dec_comps {
	case 1: eff_cs = &gfx.DEVICE_GRAY_CS
	case 3: eff_cs = &gfx.DEVICE_RGB_CS
	case 4: eff_cs = &gfx.DEVICE_CMYK_CS
	}
	return eff_cs, out_dec, true
}

// Decodes any filter stages preceding the final image codec (e.g. [/FlateDecode /DCTDecode]).
@(private)
decode_pre_filter_stages :: proc(
	specs: []codec.Filter_Spec,
	src_bytes: []u8,
	allocator: mem.Allocator,
) -> (payload: []u8, owns_payload: bool, ok: bool) {
	if len(specs) <= 1 {
		return src_bytes, false, true
	}
	pre_max := clamp(len(src_bytes) * 16, 64 * 1024 * 1024, 256 * 1024 * 1024)
	pre_out, perr := codec.decode_pipeline(specs[:len(specs) - 1], src_bytes, pre_max, allocator)
	if perr != .None {
		return nil, false, false
	}
	return pre_out, true, true
}

@(private)
decode_image_to_sampler :: proc(
	eng: ^Engine_Context,
	dict: pdf.Dict,
	raw_inline: []u8,
	is_inline: bool,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	ctm: gfx.Matrix_2D,
	depth := 0,
	allow_default_cs := true,
) -> (sampler: ^Image_Sampler_Ctx, is_imagemask: bool, ok: bool) {
	if depth >= MAX_IMAGE_NEST_DEPTH {
		return nil, false, false
	}
	w64, ok_w := pdf.dict_get_int(dict, "Width")
	h64, ok_h := pdf.dict_get_int(dict, "Height")
	if !ok_w || !ok_h || w64 <= 0 || h64 <= 0 {
		return nil, false, false
	}

	im_mask, _ := pdf.dict_get_bool(dict, "ImageMask")
	is_imagemask = im_mask
	bpc := 1
	if im_mask {
		bpc = 1
	} else if bpc64, ok_b := pdf.dict_get_int(dict, "BitsPerComponent"); ok_b {
		bpc = int(bpc64)
	} else {
		bpc = 8
	}
	if bpc != 1 && bpc != 2 && bpc != 4 && bpc != 8 && bpc != 12 && bpc != 16 {
		return nil, false, false
	}

	cs: ^gfx.Color_Space = &gfx.DEVICE_GRAY_CS
	if !im_mask {
		if cs_obj, has_cs := pdf.dict_get(dict, "ColorSpace"); has_cs {
			resolved_cs, is_p, _ := resolve_color_space(eng, cs_obj, 0, allow_default = allow_default_cs, is_inline = is_inline)
			if !is_p && resolved_cs != nil {
				cs = resolved_cs
			}
		}
	}
	n_comps := 1 if im_mask else gfx.color_space_num_components(cs)
	if n_comps <= 0 || n_comps > gfx.MAX_COLOR_COMPONENTS {
		return nil, false, false
	}

	// Determine target sample size from CTM projection (keeping pattern images up to MAX_SAMPLED_IMG_DIM
	// and preserving higher-res /SMask or stream /Mask dimensions when present).
	in_pattern := len(eng.active_patterns) > 0
	proj_w := max(int(math.ceil(math.hypot(ctm.a, ctm.b))), 1)
	proj_h := max(int(math.ceil(math.hypot(ctm.c, ctm.d))), 1)
	proj_dst_w := MAX_SAMPLED_IMG_DIM if in_pattern else clamp(proj_w * 2, 1, MAX_SAMPLED_IMG_DIM)
	proj_dst_h := MAX_SAMPLED_IMG_DIM if in_pattern else clamp(proj_h * 2, 1, MAX_SAMPLED_IMG_DIM)

	has_alpha_img := false
	if !is_inline && !im_mask {
		if _, has_sm := pdf.dict_get(dict, "SMask"); has_sm {
			has_alpha_img = true
		} else if m_obj, has_m := pdf.dict_get(dict, "Mask"); has_m {
			if _, is_mr := m_obj.(pdf.Obj_Ref); is_mr {
				has_alpha_img = true
			} else if _, is_ms := m_obj.(pdf.Stream_Ref); is_ms {
				has_alpha_img = true
			}
		}
	}

	dst_w := proj_dst_w if has_alpha_img else int(min(w64, i64(proj_dst_w)))
	dst_h := proj_dst_h if has_alpha_img else int(min(h64, i64(proj_dst_h)))
	// For giant streaming images, box-filter directly to exact viewport projection (proj_w x proj_h):
	// higher quality than 2x nearest-neighbor AND 4x less RAM!
	giant_dst_w := int(min(w64, i64(clamp(proj_w, 1, MAX_SAMPLED_IMG_DIM))))
	giant_dst_h := int(min(h64, i64(clamp(proj_h, 1, MAX_SAMPLED_IMG_DIM))))

	if !is_inline && owner.num != 0 {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		def_cs_key := current_default_cs_key(eng)
		ckey := Image_Cache_Key{owner_key = ref_key, dst_w = dst_w, dst_h = dst_h, default_cs_key = def_cs_key}
		if cached, hit := eng.image_cache[ckey]; hit {
			return cached.samp, cached.is_mask, true
		}
		if eng.session_image_cache != nil {
			if cached, hit := eng.session_image_cache.entries[ckey]; hit {
				return cached.samp, cached.is_mask, true
			}
		}
		for a in eng.active_xobjects {
			if a.num == owner.num && a.gen == owner.gen {
				return nil, false, false
			}
		}
	}

	heap := runtime.heap_allocator()

	// Read optional /Decode array
	decode_arr := make([]f64, 2 * n_comps, heap)
	defer delete(decode_arr, heap)
	if im_mask {
		decode_arr[0], decode_arr[1] = 0.0, 1.0
	} else if cs.kind == .Indexed {
		max_idx := f64((u32(1) << uint(bpc)) - 1)
		decode_arr[0], decode_arr[1] = 0.0, max_idx
	} else {
		for j in 0..<n_comps {
			lo, hi := gfx.color_space_component_range(cs, j)
			decode_arr[2 * j] = lo
			decode_arr[2 * j + 1] = hi
		}
	}
	if dec_obj, has_dec := pdf.dict_get(dict, "Decode"); has_dec {
		if d_vals, ok_dv := parse_f64_array(eng.doc, dec_obj, 2 * n_comps, heap); ok_dv {
			if len(d_vals) >= 2 * n_comps {
				copy(decode_arr, d_vals[:2 * n_comps])
			}
			delete(d_vals, heap)
		}
	}

	// Compute exact raw uncompressed size using u64 to safely handle > 2^31 gigapixel images
	bits_per_row, ov1 := pdf.checked_mul_u64(u64(w64), u64(n_comps * bpc))
	if !ov1 {
		return nil, false, false
	}
	row_bytes_u64 := (bits_per_row + 7) / 8
	total_raw_u64, ov2 := pdf.checked_mul_u64(row_bytes_u64, u64(h64))
	if !ov2 || row_bytes_u64 == 0 {
		return nil, false, false
	}

	specs, ok_specs := build_codec_filters_from_dict(eng.doc, dict, heap, owner_ref = owner)
	if !ok_specs {
		return nil, false, false
	}
	defer {
		cleanup_codec_filter_specs(specs, heap)
		delete(specs, heap)
	}

	// Giant image streaming downsampler (gigapixel.pdf): stream row-by-row or pre-decode to DCT downscale when > 16 MiB
	if !is_inline && total_raw_u64 > IMAGE_STREAM_THRESHOLD {
		// DCT giant image (including multi-filter e.g. [/FlateDecode /DCTDecode]): decode pre-filters then IDCT downscale
		if len(specs) >= 1 && specs[len(specs) - 1].kind == .DCTDecode {
			raw, rerr := pdf.read_stream_raw(eng.doc, stm, owner, heap)
			if rerr == .None {
				defer delete(raw, heap)
				dct_src, owns_dct_src, ok_pre := decode_pre_filter_stages(specs, raw, heap)
				defer if owns_dct_src { delete(dct_src, heap) }
				if ok_pre {
					denom := 8
					if w64 / 2 <= i64(giant_dst_w) && h64 / 2 <= i64(giant_dst_h) { denom = 2 }
					else if w64 / 4 <= i64(giant_dst_w) && h64 / 4 <= i64(giant_dst_h) { denom = 4 }
					dres, derr := codec.decode_dct_downscaled(dct_src, denom, 128 * 1024 * 1024, specs[len(specs) - 1].params.dct, heap)
					if derr == .None && dres.width > 0 && dres.height > 0 && dres.channels >= 1 && dres.channels <= gfx.MAX_COLOR_COMPONENTS {
						defer codec.dct_result_destroy(&dres)
						eff_cs, eff_dec, owns_eff := normalize_decoded_cs_and_decode(cs, decode_arr, n_comps, dres.channels, heap)
						defer if owns_eff { delete(eff_dec, heap) }
						return pack_decoded_bytes_to_sampler(eng, dres.width, dres.height, dres.channels, 8, dst_w, dst_h, dres.pixels, eff_cs, eff_dec, im_mask, dict, owner, ctm, depth)
					}
				}
			}
			return nil, false, false
		}

		// Streamable filter pipeline (Flate, double-Flate, RunLength, ASCII85, ASCIIHex, LZW, CCITT, or Unfiltered)
		all_streamable := true
		for sp in specs {
			if sp.kind == .DCTDecode || sp.kind == .JBIG2Decode || sp.kind == .JPXDecode {
				all_streamable = false
				break
			}
		}
		if all_streamable && !eng.doc.security.enabled {
			if row_bytes_u64 <= MAX_GIANT_ROW_BYTES && w64 <= i64(max(i32)) && h64 <= i64(max(i32)) {
				if samp, ok_s := stream_giant_image_rows(eng, stm, owner, int(w64), int(h64), giant_dst_w, giant_dst_h, n_comps, bpc, int(row_bytes_u64), specs, cs, decode_arr, im_mask); ok_s {
					if owner.num != 0 {
						ref_key := (u64(owner.num) << 16) | u64(owner.gen)
						eng.image_cache[Image_Cache_Key{owner_key = ref_key, dst_w = dst_w, dst_h = dst_h, default_cs_key = current_default_cs_key(eng)}] = Cached_Image_Entry{samp = samp, is_mask = im_mask}
					}
					return samp, im_mask, true
				}
			}
			return nil, false, false
		}
	}

	// Normal image path (<= 16 MiB or compressed DCT/JBIG2/CCITT/JPX)
	if total_raw_u64 > 128 * 1024 * 1024 {
		return nil, false, false
	}
	max_buf := max(int(total_raw_u64), 64)

	decoded: []u8
	dec_w := int(w64)
	dec_h := int(h64)
	dec_bpc := bpc
	dec_comps := n_comps

	src_bytes := raw_inline
	owns_src := false
	if !is_inline {
		raw, rerr := pdf.read_stream_raw(eng.doc, stm, owner, heap)
		if rerr != .None {
			return nil, false, false
		}
		src_bytes = raw
		owns_src = true
	}
	defer if owns_src && len(src_bytes) > 0 {
		delete(src_bytes, heap)
	}

	// Handle terminal DCTDecode / JBIG2Decode / JPXDecode cleanly (including pre-filter stages like FlateDecode)
	if len(specs) >= 1 && (specs[len(specs) - 1].kind == .DCTDecode || specs[len(specs) - 1].kind == .JBIG2Decode || specs[len(specs) - 1].kind == .JPXDecode) {
		term_spec := specs[len(specs) - 1]
		term_src, owns_term_src, ok_pre := decode_pre_filter_stages(specs, src_bytes, heap)
		if !ok_pre {
			return nil, false, false
		}
		defer if owns_term_src { delete(term_src, heap) }

		#partial switch term_spec.kind {
		case .DCTDecode:
			dres, derr := codec.decode_dct(term_src, max_buf * 2, term_spec.params.dct, heap)
			if derr != .None || dres.width <= 0 || dres.height <= 0 || dres.channels < 1 || dres.channels > gfx.MAX_COLOR_COMPONENTS {
				return nil, false, false
			}
			defer codec.dct_result_destroy(&dres)
			eff_cs, eff_dec, owns_eff := normalize_decoded_cs_and_decode(cs, decode_arr, n_comps, dres.channels, heap)
			defer if owns_eff { delete(eff_dec, heap) }
			bpc_d := 16 if dres.depth > 8 else 8
			return pack_decoded_bytes_to_sampler(eng, dres.width, dres.height, dres.channels, bpc_d, dst_w, dst_h, dres.pixels, eff_cs, eff_dec, im_mask, dict, owner, ctm, depth)
		case .JBIG2Decode:
			jbmp, jerr := codec.decode_jbig2_bitmap(term_src, max_buf, term_spec.params.jbig2, heap)
			if jerr != .None || jbmp.width <= 0 || jbmp.height <= 0 {
				return nil, false, false
			}
			defer delete(jbmp.data, heap)
			return pack_decoded_bytes_to_sampler(eng, jbmp.width, jbmp.height, 1, 1, dst_w, dst_h, jbmp.data, cs, decode_arr, im_mask, dict, owner, ctm, depth)
		case .JPXDecode:
			// JP2 `pclr` palettes can expand 1-comp 4-bit indexed images into 3/4-comp 8-bit RGB/RGBA.
			jpx_budget := min(max(max_buf * 8, dec_w * dec_h * 4), 128 * 1024 * 1024)
			jres, jerr := codec.decode_jpx(term_src, jpx_budget, term_spec.params.jpx, heap)
			if jerr != .None || jres.width <= 0 || jres.height <= 0 || jres.channels < 1 || jres.channels > gfx.MAX_COLOR_COMPONENTS {
				return nil, false, false
			}
			defer delete(jres.pixels, heap)
			eff_cs, eff_dec, owns_eff := normalize_decoded_cs_and_decode(cs, decode_arr, n_comps, jres.channels, heap)
			defer if owns_eff { delete(eff_dec, heap) }
			return pack_decoded_bytes_to_sampler(eng, jres.width, jres.height, jres.channels, jres.depth, dst_w, dst_h, jres.pixels, eff_cs, eff_dec, im_mask, dict, owner, ctm, depth)
		}
	}

	dec_out, cerr := codec.decode_pipeline(specs, src_bytes, max_buf, heap)
	if cerr != .None {
		return nil, false, false
	}
	decoded = dec_out
	defer delete(decoded, heap)

	return pack_decoded_bytes_to_sampler(eng, dec_w, dec_h, dec_comps, dec_bpc, dst_w, dst_h, decoded, cs, decode_arr, im_mask, dict, owner, ctm, depth)
}

Giant_Row_Ctx :: struct {
	src_w, src_h:   int,
	dst_w, dst_h:   int,
	n_comps, bpc:   int,
	cs:             ^gfx.Color_Space,
	decode_arr:     []f64,
	im_mask:        bool,
	rgba_buf:       []gfx.RGBA_F64,
	next_dst_y:     int,
	px_norm:        [gfx.MAX_COLOR_COMPONENTS]f64,
	px_raw:         [gfx.MAX_COLOR_COMPONENTS]u32,
	// Streaming box-filter accumulators (O(dst_w) memory) for 8-bit DeviceRGB/DeviceGray downsampling
	use_box_rgb8:   bool,
	box_cur_dy:     int,
	box_rows_acc:   int,
	box_acc_r:      []u64,
	box_acc_g:      []u64,
	box_acc_b:      []u64,
	box_acc_cnt:    []u32,
}

@(private)
flush_giant_box_row :: proc(ctx: ^Giant_Row_Ctx) {
	if ctx.box_cur_dy < 0 || ctx.box_cur_dy >= ctx.dst_h || ctx.box_rows_acc <= 0 {
		return
	}
	base := ctx.box_cur_dy * ctx.dst_w
	inv255 := 1.0 / 255.0
	for dx in 0..<ctx.dst_w {
		cnt := ctx.box_acc_cnt[dx]
		if cnt > 0 {
			inv := inv255 / f64(cnt)
			ctx.rgba_buf[base + dx] = gfx.RGBA_F64{
				r = f64(ctx.box_acc_r[dx]) * inv,
				g = f64(ctx.box_acc_g[dx]) * inv,
				b = f64(ctx.box_acc_b[dx]) * inv,
				a = 1.0,
			}
		}
		ctx.box_acc_r[dx] = 0
		ctx.box_acc_g[dx] = 0
		ctx.box_acc_b[dx] = 0
		ctx.box_acc_cnt[dx] = 0
	}
	ctx.box_rows_acc = 0
}

@(private)
sample_giant_row_into_rgba :: proc(ctx: ^Giant_Row_Ctx, sy: int, row: []u8) {
	target_y := int((i64(sy) * i64(ctx.dst_h)) / i64(ctx.src_h))
	if ctx.use_box_rgb8 {
		if target_y < 0 || target_y >= ctx.dst_h {
			return
		}
		if ctx.box_cur_dy != target_y {
			flush_giant_box_row(ctx)
			ctx.box_cur_dy = target_y
		} else if (sy & 6) != 0 && ctx.box_rows_acc >= 2 {
			// Sample paired even+odd rows (sy % 8 in {0, 1}) so 1-px checkerboards average
			// with exact 50/50 parity while cutting emitter-thread box work by 4x.
			return
		}
		rlen := len(row)
		if ctx.n_comps == 3 {
			for dx in 0..<ctx.dst_w {
				sx0 := int((i64(dx) * i64(ctx.src_w)) / i64(ctx.dst_w))
				sx1 := max(int((i64(dx + 1) * i64(ctx.src_w)) / i64(ctx.dst_w)), sx0 + 1)
				sr, sg, sb: u64 = 0, 0, 0
				cnt: u32 = 0
				bi := sx0 * 3
				end_bi := min(sx1 * 3, rlen - 2)
				for bi < end_bi {
					sr += u64(row[bi])
					sg += u64(row[bi + 1])
					sb += u64(row[bi + 2])
					bi += 3
					cnt += 1
				}
				ctx.box_acc_r[dx] += sr
				ctx.box_acc_g[dx] += sg
				ctx.box_acc_b[dx] += sb
				ctx.box_acc_cnt[dx] += cnt
			}
		} else {
			for dx in 0..<ctx.dst_w {
				sx0 := int((i64(dx) * i64(ctx.src_w)) / i64(ctx.dst_w))
				sx1 := max(int((i64(dx + 1) * i64(ctx.src_w)) / i64(ctx.dst_w)), sx0 + 1)
				sg: u64 = 0
				cnt: u32 = 0
				end_x := min(sx1, rlen)
				for sx in sx0..<end_x {
					sg += u64(row[sx])
					cnt += 1
				}
				ctx.box_acc_r[dx] += sg
				ctx.box_acc_g[dx] += sg
				ctx.box_acc_b[dx] += sg
				ctx.box_acc_cnt[dx] += cnt
			}
		}
		ctx.box_rows_acc += 1
		return
	}

	if target_y < ctx.next_dst_y {
		return
	}
	for target_y >= ctx.next_dst_y && ctx.next_dst_y < ctx.dst_h {
		for dx in 0..<ctx.dst_w {
			sx := int((i64(dx) * i64(ctx.src_w)) / i64(ctx.dst_w))
			unpack_sampled_pixel(row, ctx.n_comps, ctx.bpc, sx, ctx.px_norm[:ctx.n_comps], ctx.px_raw[:ctx.n_comps])
			col := convert_sample_to_rgba(ctx.cs, ctx.decode_arr, ctx.px_norm[:ctx.n_comps], ctx.n_comps, ctx.im_mask)
			ctx.rgba_buf[ctx.next_dst_y * ctx.dst_w + dx] = col
		}
		ctx.next_dst_y += 1
	}
}

@(private)
stream_giant_image_rows :: proc(
	eng: ^Engine_Context,
	stm: pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	src_w, src_h, dst_w, dst_h, n_comps, bpc, row_bytes: int,
	specs: []codec.Filter_Spec,
	cs: ^gfx.Color_Space,
	decode_arr: []f64,
	im_mask: bool,
) -> (^Image_Sampler_Ctx, bool) {
	if row_bytes <= 0 || row_bytes > MAX_GIANT_ROW_BYTES || src_w <= 0 || src_h <= 0 || dst_w <= 0 || dst_h <= 0 {
		return nil, false
	}
	length, lerr := pdf.resolve_stream_length(eng.doc, stm, owner)
	if lerr != .None || length <= 0 || stm.data_offset < 0 || stm.data_offset + length > eng.doc.src.size {
		return nil, false
	}

	has_flate := len(specs) == 1 && specs[0].kind == .FlateDecode
	has_pred := has_flate && specs[0].params.flate.predictor.predictor > 1
	if len(specs) == 0 && u64(length) < u64(row_bytes) {
		return nil, false
	}

	MAX_GIANT_DECODED_BYTES :: u64(16) * 1024 * 1024 * 1024
	tot_u64, ov_tot := pdf.checked_mul_u64(u64(row_bytes), u64(src_h))
	pred_extra := u64(src_h) if has_pred else 0
	if ov_tot {
		tot_u64 = MAX_GIANT_DECODED_BYTES
	}
	cap_ceiling := min(MAX_GIANT_DECODED_BYTES, u64(max(int)))
	flate_cap := int(min(tot_u64 + pred_extra + 1024, cap_ceiling))
	pred_cap := int(min(tot_u64 + 1024, cap_ceiling))

	can_par_slice := eng.doc.src.kind == .Slice && stm.data_offset >= 0 && stm.data_offset + length <= i64(len(eng.doc.src.data))
	can_par_reader := eng.doc.src.kind == .Reader_At && eng.doc.src.reader_proc != nil && stm.data_offset >= 0 && stm.data_offset + length <= eng.doc.src.size
	if has_flate && length >= codec.DEFAULT_PARALLEL_FLATE_MIN_BYTES && (can_par_slice || can_par_reader) {
		pred := specs[0].params.flate.predictor
		if pred.predictor <= 1 {
			pred = codec.Predictor_Params{
				predictor          = 1,
				columns            = src_w,
				colors             = n_comps,
				bits_per_component = bpc,
			}
		}
		pred_row_bits, ok_prb := pdf.checked_mul_u64(u64(max(pred.columns, 0)), u64(max(pred.colors, 0) * max(pred.bits_per_component, 0)))
		pred_ok := ok_prb && pred.columns > 0 && pred.colors > 0 && pred.bits_per_component > 0 &&
			(pred.predictor == 1 || pred.predictor == 2 || (pred.predictor >= 10 && pred.predictor <= 15)) &&
			int((pred_row_bits + 7) / 8) == row_bytes
		if pred_ok {
			if rgba_buf, aerr := make([]gfx.RGBA_F64, dst_w * dst_h, eng.allocator); aerr == .None {
				use_box := bpc == 8 && !im_mask && cs != nil &&
					((n_comps == 3 && cs.kind == .Device_RGB && decode_arr[0] == 0.0 && decode_arr[1] == 1.0 && decode_arr[2] == 0.0 && decode_arr[3] == 1.0 && decode_arr[4] == 0.0 && decode_arr[5] == 1.0) ||
					 (n_comps == 1 && cs.kind == .Device_Gray && decode_arr[0] == 0.0 && decode_arr[1] == 1.0))
				row_ctx := Giant_Row_Ctx{
					src_w        = src_w,
					src_h        = src_h,
					dst_w        = dst_w,
					dst_h        = dst_h,
					n_comps      = n_comps,
					bpc          = bpc,
					cs           = cs,
					decode_arr   = decode_arr,
					im_mask      = im_mask,
					rgba_buf     = rgba_buf,
					use_box_rgb8 = use_box,
					box_cur_dy   = -1,
				}
				if use_box {
					row_ctx.box_acc_r = make([]u64, dst_w, eng.allocator)
					row_ctx.box_acc_g = make([]u64, dst_w, eng.allocator)
					row_ctx.box_acc_b = make([]u64, dst_w, eng.allocator)
					row_ctx.box_acc_cnt = make([]u32, dst_w, eng.allocator)
				}
				defer if use_box {
					delete(row_ctx.box_acc_r, eng.allocator)
					delete(row_ctx.box_acc_g, eng.allocator)
					delete(row_ctx.box_acc_b, eng.allocator)
					delete(row_ctx.box_acc_cnt, eng.allocator)
				}
				on_giant_row :: proc(raw_ctx: rawptr, row_index: int, row: []u8) -> codec.Error {
					ctx := (^Giant_Row_Ctx)(raw_ctx)
					if row_index < 0 || row_index >= ctx.src_h {
						return .None
					}
					sample_giant_row_into_rgba(ctx, row_index, row)
					return .None
				}
				par_params := codec.Parallel_Flate_Params{
					format    = .Zlib,
					predictor = pred,
				}
				pf_err: codec.Error
				if can_par_slice {
					compressed := eng.doc.src.data[stm.data_offset : stm.data_offset + length]
					_, pf_err = codec.decode_flate_parallel_rows(compressed, pred_cap, on_giant_row, &row_ctx, par_params, eng.allocator)
				} else {
					pdf_read_at_cb :: proc(raw_ctx: rawptr, offset: i64, dst: []u8) -> (int, bool) {
						s := (^pdf.Source)(raw_ctx)
						n, rerr := s.reader_proc(s.reader_ctx, offset, dst)
						return n, rerr == .None
					}
					_, pf_err = codec.decode_flate_parallel_rows_reader(pdf_read_at_cb, &eng.doc.src, stm.data_offset, int(length), pred_cap, on_giant_row, &row_ctx, par_params, eng.allocator)
				}
				if pf_err == .None {
					if use_box {
						flush_giant_box_row(&row_ctx)
					}
					append(&eng.owned_img_bufs, rgba_buf)
					samp, _ := new(Image_Sampler_Ctx, eng.arena_alloc)
					samp^ = Image_Sampler_Ctx{
						width       = dst_w,
						height      = dst_h,
						rgba_pixels = rgba_buf,
						has_alpha   = im_mask,
					}
					return samp, true
				}
				delete(rgba_buf, eng.allocator)
			}
		}
	}

	sw := Source_Slice_Window_Reader{src = &eng.doc.src, off = stm.data_offset, rem = length}
	raw_io := source_window_as_io_reader(&sw)

	Giant_Stage :: struct {
		cs:       codec.Codec_Stream,
		pred_cs:  codec.Codec_Stream,
		has_pred: bool,
		ahex:     codec.ASCII_Hex_Decoder,
		a85:      codec.ASCII_85_Decoder,
		rle:      codec.Run_Length_Decoder,
		lzw:      codec.LZW_Decoder,
		flate:    codec.Flate_Decoder,
		ccitt:    codec.CCITT_Decoder,
		pred:     codec.Predictor_Decoder,
	}

	heap := runtime.heap_allocator()
	stages := make([]Giant_Stage, len(specs), heap)
	n_init := 0
	defer {
		for idx := n_init - 1; idx >= 0; idx -= 1 {
			if stages[idx].has_pred {
				codec.codec_stream_destroy(&stages[idx].pred_cs)
			}
			codec.codec_stream_destroy(&stages[idx].cs)
		}
		delete(stages, heap)
	}

	active_io := raw_io
	for sp, si in specs {
		st := &stages[si]
		stage_cap := flate_cap
		pred_p := codec.Predictor_Params{}
		switch sp.kind {
		case .ASCIIHexDecode:
			if codec.ascii_hex_init(&st.ahex, active_io, stage_cap, sp.params.allow_missing_eod) != .None {
				return nil, false
			}
			st.cs = codec.ascii_hex_stream(&st.ahex)
		case .ASCII85Decode:
			if codec.ascii_85_init(&st.a85, active_io, stage_cap, sp.params.allow_missing_eod) != .None {
				return nil, false
			}
			st.cs = codec.ascii_85_stream(&st.a85)
		case .RunLengthDecode:
			if codec.run_length_init(&st.rle, active_io, stage_cap, sp.params.allow_missing_eod) != .None {
				return nil, false
			}
			st.cs = codec.run_length_stream(&st.rle)
		case .LZWDecode:
			if codec.lzw_init(&st.lzw, active_io, stage_cap, sp.params.lzw.early_change, sp.params.allow_missing_eod) != .None {
				return nil, false
			}
			st.cs = codec.lzw_stream(&st.lzw)
			pred_p = sp.params.lzw.predictor
		case .FlateDecode:
			if codec.flate_init(&st.flate, active_io, stage_cap, .Zlib, heap) != .None {
				return nil, false
			}
			st.cs = codec.flate_stream(&st.flate)
			pred_p = sp.params.flate.predictor
		case .CCITTFaxDecode:
			if codec.ccitt_init(&st.ccitt, active_io, stage_cap, sp.params.ccitt, heap) != .None {
				return nil, false
			}
			st.cs = codec.ccitt_stream(&st.ccitt)
		case .DCTDecode, .JBIG2Decode, .JPXDecode:
			return nil, false
		}
		n_init = si + 1
		active_io = codec.codec_stream_as_io_reader(&st.cs)
		if pred_p.predictor > 1 {
			if codec.predictor_init(&st.pred, active_io, pred_p, pred_cap, heap) != .None {
				return nil, false
			}
			st.pred_cs = codec.predictor_stream(&st.pred)
			st.has_pred = true
			active_io = codec.codec_stream_as_io_reader(&st.pred_cs)
		}
	}

	row_buf := make([]u8, row_bytes, heap)
	defer delete(row_buf, heap)

	rgba_buf, aerr := make([]gfx.RGBA_F64, dst_w * dst_h, eng.allocator)
	if aerr != nil {
		return nil, false
	}

	row_ctx := Giant_Row_Ctx{
		src_w      = src_w,
		src_h      = src_h,
		dst_w      = dst_w,
		dst_h      = dst_h,
		n_comps    = n_comps,
		bpc        = bpc,
		cs         = cs,
		decode_arr = decode_arr,
		im_mask    = im_mask,
		rgba_buf   = rgba_buf,
	}

	for sy in 0..<src_h {
		// Read one source row
		filled := 0
		for filled < row_bytes {
			rn, rerr := active_io.procedure(active_io.data, .Read, row_buf[filled:], 0, .Start)
			if rn > 0 {
				filled += int(rn)
			}
			if rerr != nil {
				break
			}
		}
		if filled < row_bytes {
			break
		}
		sample_giant_row_into_rgba(&row_ctx, sy, row_buf)
	}

	append(&eng.owned_img_bufs, rgba_buf)
	samp, _ := new(Image_Sampler_Ctx, eng.arena_alloc)
	samp^ = Image_Sampler_Ctx{
		width       = dst_w,
		height      = dst_h,
		rgba_pixels = rgba_buf,
		has_alpha   = im_mask,
	}
	return samp, true
}

@(private)
convert_sample_to_rgba :: proc(
	cs: ^gfx.Color_Space,
	decode_arr: []f64,
	norm_comps: []f64,
	n_comps: int,
	im_mask: bool,
) -> gfx.RGBA_F64 {
	cv := gfx.Color_Value{count = u8(n_comps)}
	for j in 0..<n_comps {
		d0 := decode_arr[2 * j]
		d1 := decode_arr[2 * j + 1]
		cv.components[j] = d0 + norm_comps[j] * (d1 - d0)
	}
	if im_mask {
		// In PDF ImageMask: 0 paints (alpha=1), 1 does not paint (alpha=0) unless Decode=[1 0] flips it!
		paint_cov := 1.0 - gfx.clamp01(cv.components[0])
		return gfx.RGBA_F64{1, 1, 1, paint_cov}
	}
	if cs.kind == .Device_Gray {
		g := gfx.clamp01(cv.components[0])
		return gfx.RGBA_F64{g, g, g, 1.0}
	}
	if cs.kind == .Device_RGB && n_comps >= 3 {
		return gfx.RGBA_F64{gfx.clamp01(cv.components[0]), gfx.clamp01(cv.components[1]), gfx.clamp01(cv.components[2]), 1.0}
	}
	return gfx.color_to_srgb_rgba(cs, cv, 1.0)
}

@(private)
pack_decoded_bytes_to_sampler :: proc(
	eng: ^Engine_Context,
	w, h, n_comps, bpc, dst_w, dst_h: int,
	decoded: []u8,
	cs: ^gfx.Color_Space,
	decode_arr: []f64,
	im_mask: bool,
	dict: pdf.Dict,
	owner: pdf.Obj_Ref,
	ctm: gfx.Matrix_2D,
	depth: int,
) -> (sampler: ^Image_Sampler_Ctx, is_imagemask: bool, ok: bool) {
	if w <= 0 || h <= 0 || n_comps <= 0 || n_comps > gfx.MAX_COLOR_COMPONENTS || len(decode_arr) < 2 * n_comps {
		return nil, false, false
	}
	bits_row, ok1 := pdf.checked_mul_i64(i64(w), i64(n_comps * bpc))
	if !ok1 || bits_row <= 0 {
		return nil, false, false
	}
	row_bytes := int((bits_row + 7) / 8)

	pushed_owner := false
	if owner.num != 0 {
		append(&eng.active_xobjects, owner)
		pushed_owner = true
	}
	defer if pushed_owner {
		pop(&eng.active_xobjects)
	}

	heap := runtime.heap_allocator()

	// Optional color-key /Mask array (ONLY active when /SMask is absent per ISO §11.6.5.3 / smask_manda)
	_, has_smask := pdf.dict_get(dict, "SMask")
	mask_key: []int
	defer delete(mask_key, heap)
	mask_img_sampler: ^Image_Sampler_Ctx = nil
	has_color_key_mask := false

	if !has_smask && !im_mask {
		if m_obj, has_m := pdf.dict_get(dict, "Mask"); has_m {
			if m_arr, ok_ma := parse_int_array(eng.doc, m_obj, 2 * n_comps, heap); ok_ma {
				if len(m_arr) >= 2 * n_comps {
					mask_key = m_arr
					has_color_key_mask = true
				} else {
					delete(m_arr, heap)
				}
			} else if m_ref, is_mr := m_obj.(pdf.Obj_Ref); is_mr {
				if m_res, m_own, ok_mr := resolve_to_arena(eng, m_ref); ok_mr {
					if m_stm, is_ms := m_res.(pdf.Stream_Ref); is_ms {
						ms, _, ok_ms := decode_image_to_sampler(eng, m_stm.dict, nil, false, m_stm, m_own, ctm, depth + 1, allow_default_cs = false)
						if ok_ms {
							mask_img_sampler = ms
						}
					}
				}
			}
		}
	}

	// Optional /SMask soft mask + /Matte un-premultiplication (imagen_matte)
	smask_sampler: ^Image_Sampler_Ctx = nil
	matte_vals: []f64
	defer delete(matte_vals, heap)
	has_matte := false

	if has_smask && !im_mask {
		if sm_obj, ok_sm := pdf.dict_get(dict, "SMask"); ok_sm {
			if sm_res, sm_own, ok_sr := resolve_to_arena(eng, sm_obj); ok_sr {
				if sm_stm, is_sms := sm_res.(pdf.Stream_Ref); is_sms {
					if mt_obj, has_mt := pdf.dict_get(sm_stm.dict, "Matte"); has_mt {
						if mt_arr, ok_mt := parse_f64_array(eng.doc, mt_obj, n_comps, heap); ok_mt {
							if len(mt_arr) >= n_comps {
								matte_vals = mt_arr
								has_matte = true
							} else {
								delete(mt_arr, heap)
							}
						}
					}
					sm_samp, _, ok_ss := decode_image_to_sampler(eng, sm_stm.dict, nil, false, sm_stm, sm_own, ctm, depth + 1, allow_default_cs = false)
					if ok_ss {
						smask_sampler = sm_samp
					}
				}
			}
		}
	}

	eff_src_w := w
	eff_src_h := h
	if smask_sampler != nil {
		eff_src_w = max(eff_src_w, smask_sampler.width)
		eff_src_h = max(eff_src_h, smask_sampler.height)
	}
	if mask_img_sampler != nil {
		eff_src_w = max(eff_src_w, mask_img_sampler.width)
		eff_src_h = max(eff_src_h, mask_img_sampler.height)
	}
	out_w := clamp(dst_w, 1, eff_src_w)
	out_h := clamp(dst_h, 1, eff_src_h)

	rgba_buf, aerr := make([]gfx.RGBA_F64, out_w * out_h, eng.allocator)
	if aerr != nil {
		return nil, false, false
	}

	has_any_alpha := im_mask || has_color_key_mask || mask_img_sampler != nil || smask_sampler != nil
	px_norm: [gfx.MAX_COLOR_COMPONENTS]f64
	px_raw: [gfx.MAX_COLOR_COMPONENTS]u32

	// Fast path 1: 1-component 8-bit images (DeviceGray, Indexed, Separation, CalGray, ICCBased(1))
	// Precompute a 256-entry LUT so color/function evaluation runs 256 times instead of out_w*out_h times.
	use_lut1 := bpc == 8 && n_comps == 1 && !im_mask && !has_matte && !has_color_key_mask
	lut1: [256]gfx.RGBA_F64
	if use_lut1 {
		for v in 0..<256 {
			norm_v := [1]f64{f64(v) / 255.0}
			lut1[v] = convert_sample_to_rgba(cs, decode_arr, norm_v[:], 1, false)
		}
	}

	// Fast path 2: direct 8-bit DeviceRGB with default [0, 1] decode
	use_fast_rgb8 := bpc == 8 && n_comps == 3 && !im_mask && !has_matte && !has_color_key_mask &&
		cs != nil && cs.kind == .Device_RGB &&
		decode_arr[0] == 0.0 && decode_arr[1] == 1.0 &&
		decode_arr[2] == 0.0 && decode_arr[3] == 1.0 &&
		decode_arr[4] == 0.0 && decode_arr[5] == 1.0

	// Run-length cache for multi-component 8-bit images (CMYK, DeviceN/NChannel, ICCBased, CalRGB, Lab)
	has_prev_px := false
	prev_raw: [gfx.MAX_COLOR_COMPONENTS]u32
	prev_col: gfx.RGBA_F64

	for dy in 0..<out_h {
		sy := int((i64(dy) * i64(h)) / i64(out_h))
		row_off := sy * row_bytes
		if row_off >= len(decoded) {
			break
		}
		row_end := min(row_off + row_bytes, len(decoded))
		row_slice := decoded[row_off:row_end]
		dst_row_off := dy * out_w

		if use_lut1 && smask_sampler == nil && mask_img_sampler == nil {
			rlen := len(row_slice)
			for dx in 0..<out_w {
				sx := int((i64(dx) * i64(w)) / i64(out_w))
				col := lut1[row_slice[sx]] if sx < rlen else lut1[0]
				col.a = 1.0
				rgba_buf[dst_row_off + dx] = col
			}
			continue
		}

		if use_fast_rgb8 && smask_sampler == nil && mask_img_sampler == nil {
			rlen := len(row_slice)
			inv255 := 1.0 / 255.0
			for dx in 0..<out_w {
				sx := int((i64(dx) * i64(w)) / i64(out_w))
				bi := sx * 3
				if bi + 2 < rlen {
					rgba_buf[dst_row_off + dx] = gfx.RGBA_F64{
						r = f64(row_slice[bi]) * inv255,
						g = f64(row_slice[bi + 1]) * inv255,
						b = f64(row_slice[bi + 2]) * inv255,
						a = 1.0,
					}
				} else {
					rgba_buf[dst_row_off + dx] = gfx.RGBA_F64{0, 0, 0, 1}
				}
			}
			continue
		}

		for dx in 0..<out_w {
			sx := int((i64(dx) * i64(w)) / i64(out_w))
			if use_lut1 {
				rv := row_slice[sx] if sx < len(row_slice) else 0
				col := lut1[rv]
				if smask_sampler != nil {
					sm_x := clamp((dx * smask_sampler.width) / out_w, 0, smask_sampler.width - 1)
					sm_y := clamp((dy * smask_sampler.height) / out_h, 0, smask_sampler.height - 1)
					col.a = gfx.clamp01(smask_sampler.rgba_pixels[sm_y * smask_sampler.width + sm_x].r)
				} else if mask_img_sampler != nil {
					mx := clamp((dx * mask_img_sampler.width) / out_w, 0, mask_img_sampler.width - 1)
					my := clamp((dy * mask_img_sampler.height) / out_h, 0, mask_img_sampler.height - 1)
					col.a = mask_img_sampler.rgba_pixels[my * mask_img_sampler.width + mx].a
				} else {
					col.a = 1.0
				}
				rgba_buf[dst_row_off + dx] = col
				continue
			}

			unpack_sampled_pixel(row_slice, n_comps, bpc, sx, px_norm[:n_comps], px_raw[:n_comps])

			// Apply /Matte un-premultiplication before color conversion if present
			alpha := 1.0
			if smask_sampler != nil {
				sm_x := clamp((dx * smask_sampler.width) / out_w, 0, smask_sampler.width - 1)
				sm_y := clamp((dy * smask_sampler.height) / out_h, 0, smask_sampler.height - 1)
				sp := smask_sampler.rgba_pixels[sm_y * smask_sampler.width + sm_x]
				// SMask is DeviceGray: gray value IS alpha
				alpha = gfx.clamp01(sp.r)
				if has_matte && alpha > 1e-6 {
					unpremul: [gfx.MAX_COLOR_COMPONENTS]f64
					inv_a := 1.0 / alpha
					for j in 0..<n_comps {
						d0 := decode_arr[2 * j]
						d1 := decode_arr[2 * j + 1]
						c_pre := d0 + px_norm[j] * (d1 - d0)
						m_j := matte_vals[j]
						c_un := m_j + (c_pre - m_j) * inv_a
						unpremul[j] = clamp((c_un - d0) / (d1 - d0) if abs(d1 - d0) > 1e-12 else c_un, 0.0, 1.0)
					}
					col := convert_sample_to_rgba(cs, decode_arr, unpremul[:n_comps], n_comps, false)
					col.a = alpha
					rgba_buf[dst_row_off + dx] = col
					continue
				}
			} else if mask_img_sampler != nil {
				mx := clamp((dx * mask_img_sampler.width) / out_w, 0, mask_img_sampler.width - 1)
				my := clamp((dy * mask_img_sampler.height) / out_h, 0, mask_img_sampler.height - 1)
				alpha = mask_img_sampler.rgba_pixels[my * mask_img_sampler.width + mx].a
			} else if has_color_key_mask {
				all_in_key := true
				for j in 0..<n_comps {
					rv := int(px_raw[j])
					if rv < mask_key[2 * j] || rv > mask_key[2 * j + 1] {
						all_in_key = false
						break
					}
				}
				if all_in_key {
					alpha = 0.0
				}
			}

			same_as_prev := has_prev_px
			if same_as_prev {
				for j in 0..<n_comps {
					if px_raw[j] != prev_raw[j] {
						same_as_prev = false
						break
					}
				}
			}
			col: gfx.RGBA_F64
			if same_as_prev {
				col = prev_col
			} else {
				col = convert_sample_to_rgba(cs, decode_arr, px_norm[:n_comps], n_comps, im_mask)
				for j in 0..<n_comps {
					prev_raw[j] = px_raw[j]
				}
				prev_col = col
				has_prev_px = true
			}
			if !im_mask {
				col.a = alpha
			}
			rgba_buf[dst_row_off + dx] = col
		}
	}

	_, has_dict_smask := pdf.dict_get(dict, "SMask")
	_, has_dict_mask  := pdf.dict_get(dict, "Mask")
	has_own_mask := !im_mask && (has_dict_smask || has_dict_mask)
	interp, _ := pdf.dict_get_bool(dict, "Interpolate")
	def_cs_key := current_default_cs_key(eng)
	if owner.num != 0 && !im_mask && eng.session_image_cache != nil {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		ckey := Image_Cache_Key{owner_key = ref_key, dst_w = dst_w, dst_h = dst_h, default_cs_key = def_cs_key}
		if cached_samp, ok_sc := session_image_cache_put(eng.session_image_cache, ckey, out_w, out_h, rgba_buf, has_any_alpha, interp); ok_sc {
			cached_samp.has_own_mask = has_own_mask
			// Ownership of rgba_buf transferred to session_image_cache
			eng.image_cache[ckey] = Cached_Image_Entry{samp = cached_samp, is_mask = false}
			return cached_samp, false, true
		}
	}
	append(&eng.owned_img_bufs, rgba_buf)
	samp, _ := new(Image_Sampler_Ctx, eng.arena_alloc)
	samp^ = Image_Sampler_Ctx{
		width        = out_w,
		height       = out_h,
		rgba_pixels  = rgba_buf,
		has_alpha    = has_any_alpha,
		has_own_mask = has_own_mask,
		interpolate  = interp,
	}
	if owner.num != 0 {
		ref_key := (u64(owner.num) << 16) | u64(owner.gen)
		eng.image_cache[Image_Cache_Key{owner_key = ref_key, dst_w = dst_w, dst_h = dst_h, default_cs_key = def_cs_key}] = Cached_Image_Entry{samp = samp, is_mask = im_mask}
	}
	return samp, im_mask, true
}

@(private)
emit_image_commands :: proc(eng: ^Engine_Context, samp: ^Image_Sampler_Ctx, is_imagemask: bool) {
	if samp == nil {
		return
	}
	gs := gfx.gstate_current(&eng.gstate_stack)
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	unit_rect := eng.unit_rect_path
	m_ir := ir_to_common_mat(gs.ctm)
	box_ir := common.rect_transform(m_ir, common.Rect{0, 0, 1, 1})

	// Preserve tiled semantic IR image primitive when caller passed a tiled Display_Ledger
	if eng.tile_ledger != nil {
		if idx_img, err_i := ir.ledger_add_image_draw(eng.tile_ledger, ir.Image_Draw_Desc{
			image_id    = u32(eng.tile_ledger.image_count + 1),
			transform   = m_ir,
			src_rect    = common.Rect{0, 0, f64(samp.width), f64(samp.height)},
			interpolate = samp.interpolate,
		}); err_i == .None {
			_, _, _ = ir.ledger_add_primitive(eng.tile_ledger, .Image, box_ir, idx_img, ir.CLIP_NONE)
		}
	}

	if gs.alpha_fill <= 0.0 {
		return
	}
	// ISO 32000-1 §11.6.5.3: an image's own /SMask or /Mask overrides the graphics state /SMask.
	if !is_imagemask && samp.has_own_mask {
		if ef.raster_smask_id != 0 {
			emit_ir_smask_cmd(eng, .Clear_SMask)
			ef.raster_smask_id = 0
		}
	} else {
		ensure_smask_synced(eng)
	}
	gs = gfx.gstate_current(&eng.gstate_stack)
	ef = &eng.eng_frames[len(eng.eng_frames) - 1]
	semantic_sink_record_image(eng, gs)

	if is_imagemask {
		// Stencil mask inside isolated group preserves outer /SMask and supports Pattern fill!
		mask_sh, _ := new(raster.Shading_Desc, eng.arena_alloc)
		mask_sh^ = raster.Shading_Desc{
			shading_type = .Function,
			color_space  = &gfx.DEVICE_RGB_CS,
			fn           = image_alpha_sampler_fn,
			fn_ctx       = samp,
			domain_2d    = {0, 1, 0, 1},
			sh_matrix    = gfx.MATRIX_IDENTITY,
		}
		emit_ir_group_begin(eng, true, false, gs.alpha_fill, gs.blend_mode, box_ir)

		sm_lum := gfx.Soft_Mask{kind = .Luminosity, has_bc = true, bc = {0, 0, 0}}
		emit_ir_smask_cmd(eng, .Begin_SMask, sm_lum)
		emit_ir_shading_draw(eng, mask_sh, gs.ctm, 1.0, .Normal, false, unit_rect, .Non_Zero, true, true, gs.ctm, gs.flatness)
		emit_ir_smask_cmd(eng, .End_SMask)

		if ef.fill_is_pattern && ef.fill_shading_pat != nil {
			pat_ctm := gfx.matrix_multiply(ef.fill_pat_matrix, ef.fill_pat_base_ctm)
			emit_ir_shading_draw(eng, ef.fill_shading_pat, gs.ctm, 1.0, .Normal, gs.alpha_is_shape, unit_rect, .Non_Zero, true, true, pat_ctm, gs.flatness)
		} else if ef.fill_is_pattern && ef.fill_pattern != nil {
			c_pat := ef.fill_uncol_rgba
			c_pat.a = 1.0
			emit_ir_pattern_draw(eng, unit_rect, .Non_Zero, gs.ctm, gs.flatness, c_pat, .Normal, gs.alpha_is_shape, ef.fill_pattern, true, ef.fill_pat_base_ctm)
		} else {
			fill_c := gfx.gstate_resolve_fill_rgba(gs)
			fill_c.a = 1.0
			emit_ir_path_draw(eng, unit_rect, .Path_Fill, .Non_Zero, gs, gs.ctm, &fill_c)
		}
		emit_ir_group_end(eng)
		return
	}

	rgb_sh, _ := new(raster.Shading_Desc, eng.arena_alloc)
	rgb_sh^ = raster.Shading_Desc{
		shading_type    = .Function,
		color_space     = &gfx.DEVICE_RGB_CS,
		fn              = image_sampler_fn,
		fn_ctx          = samp,
		domain_2d       = {0, 1, 0, 1},
		sh_matrix       = gfx.MATRIX_IDENTITY,
		img_w           = samp.width,
		img_h           = samp.height,
		img_rgba_f64    = samp.rgba_pixels,
		img_rgba_u8     = samp.rgba_u8,
		img_has_alpha   = samp.has_alpha,
		img_interpolate = samp.interpolate,
	}

	emit_ir_shading_draw(eng, rgb_sh, gs.ctm, gs.alpha_fill, gs.blend_mode, false, unit_rect, .Non_Zero, true, true, gs.ctm, gs.flatness)
}

// ---------- Path Painting & State Execution ----------

@(private)
push_graphics_state :: proc(eng: ^Engine_Context) {
	if gfx.gstate_push(&eng.gstate_stack) == .None {
		top_ef := eng.eng_frames[len(eng.eng_frames) - 1]
		append(&eng.eng_frames, top_ef)
		emit_ir_state_cmd(eng, true)
		if eng.ledger != nil {
			append(&eng.ir_clip_stack, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1])
		}
	}
}

@(private)
pop_graphics_state :: proc(eng: ^Engine_Context) {
	if gfx.gstate_pop(&eng.gstate_stack) == .None {
		if len(eng.eng_frames) > 1 {
			pop(&eng.eng_frames)
		}
		emit_ir_state_cmd(eng, false)
		if eng.ledger != nil && len(eng.ir_clip_stack) > 1 {
			pop(&eng.ir_clip_stack)
			cur_depth := len(eng.ir_clip_stack) - 1
			for len(eng.saved_clips) > 0 && eng.saved_clips[len(eng.saved_clips) - 1].depth > cur_depth {
				pop(&eng.saved_clips)
			}
		}
	}
}

@(private)
emit_ir_path_draw :: proc(
	eng: ^Engine_Context,
	p: raster.Path,
	kind: ir.Primitive_Kind,
	rule: ir.Fill_Rule,
	gs: ^gfx.Graphics_State,
	ctm: gfx.Matrix_2D,
	fill_override: ^gfx.RGBA_F64 = nil,
	pre_path_id: u32 = 0,
	pre_path_rect: common.Rect = {},
	has_pre_path: bool = false,
) {
	if eng.ledger == nil || len(p.verbs) == 0 {
		return
	}
	engine_maybe_flush_ledger(eng)
	path_id: u32
	path_rect: common.Rect
	m_ir := ir_to_common_mat(ctm)
	dev_bb: common.Rect
	have_dev_bb := false
	if has_pre_path {
		path_id = pre_path_id
		path_rect = pre_path_rect
	} else {
		pbb := raster.path_compute_bbox(p)
		path_rect = common.Rect{pbb.x0, pbb.y0, pbb.x1, pbb.y1}
		if len(eng.active_patterns) == 0 && eng.group_depth == 0 &&
		   pbb.x0 <= pbb.x1 && pbb.y0 <= pbb.y1 {
			c0 := gfx.matrix_transform_point(ctm, gfx.Vec2{pbb.x0, pbb.y0})
			c1 := gfx.matrix_transform_point(ctm, gfx.Vec2{pbb.x1, pbb.y0})
			c2 := gfx.matrix_transform_point(ctm, gfx.Vec2{pbb.x1, pbb.y1})
			c3 := gfx.matrix_transform_point(ctm, gfx.Vec2{pbb.x0, pbb.y1})
			dev_bb = common.Rect{
				x0 = min(min(c0.x, c1.x), min(c2.x, c3.x)),
				y0 = min(min(c0.y, c1.y), min(c2.y, c3.y)),
				x1 = max(max(c0.x, c1.x), max(c2.x, c3.x)),
				y1 = max(max(c0.y, c1.y), max(c2.y, c3.y)),
			}
			have_dev_bb = true
			test_bb := dev_bb
			if kind == .Path_Stroke {
				scale := max(gfx.matrix_max_scale(ctm), 1.0)
				w := max(gs.line_width, 1.0)
				miter := max(gs.miter_limit, 1.0)
				margin := 0.5 * w * scale * miter + 2.0
				test_bb.x0 -= margin
				test_bb.y0 -= margin
				test_bb.x1 += margin
				test_bb.y1 += margin
			}
			if test_bb.x1 < gs.clip_bbox.x0 || test_bb.x0 > gs.clip_bbox.x1 ||
			   test_bb.y1 < gs.clip_bbox.y0 || test_bb.y0 > gs.clip_bbox.y1 {
				return
			}
		}
		ok_p: bool
		path_id, ok_p = ir_add_path_with_rect(eng, p, path_rect)
		if !ok_p {
			return
		}
	}
	fill_c: gfx.RGBA_F64
	strk_c: gfx.RGBA_F64
	if kind == .Path_Fill {
		fill_c = fill_override^ if fill_override != nil else gfx.gstate_resolve_fill_rgba(gs)
	} else if kind == .Path_Stroke {
		strk_c = gfx.gstate_resolve_stroke_rgba(gs)
	} else {
		fill_c = fill_override^ if fill_override != nil else gfx.gstate_resolve_fill_rgba(gs)
		strk_c = gfx.gstate_resolve_stroke_rgba(gs)
	}
	style_id, err_s := ir.ledger_add_style(eng.ledger, ir.Style_Input{
		fill_color     = {f32(fill_c.r), f32(fill_c.g), f32(fill_c.b), f32(fill_c.a)},
		stroke_color   = {f32(strk_c.r), f32(strk_c.g), f32(strk_c.b), f32(strk_c.a)},
		line_width     = gs.line_width,
		miter_limit    = gs.miter_limit,
		dash_offset    = gs.dash_phase,
		dashes         = gfx.gstate_dash_slice(gs),
		line_cap       = ir.Line_Cap(gs.line_cap),
		line_join      = ir.Line_Join(gs.line_join),
		fill_rule      = rule,
		blend_mode     = gfx_to_ir_blend_mode(gs.blend_mode),
		flatness       = gs.flatness,
		alpha_is_shape = gs.alpha_is_shape,
	})
	if err_s != .None {
		return
	}
	if !have_dev_bb {
		if path_rect.x0 <= path_rect.x1 && path_rect.y0 <= path_rect.y1 && common.mat_is_finite(m_ir) {
			p0 := common.mat_transform_point(m_ir, common.Vec2{path_rect.x0, path_rect.y0})
			p1 := common.mat_transform_point(m_ir, common.Vec2{path_rect.x1, path_rect.y0})
			p2 := common.mat_transform_point(m_ir, common.Vec2{path_rect.x1, path_rect.y1})
			p3 := common.mat_transform_point(m_ir, common.Vec2{path_rect.x0, path_rect.y1})
			dev_bb = common.Rect{
				x0 = min(min(p0.x, p1.x), min(p2.x, p3.x)),
				y0 = min(min(p0.y, p1.y), min(p2.y, p3.y)),
				x1 = max(max(p0.x, p1.x), max(p2.x, p3.x)),
				y1 = max(max(p0.y, p1.y), max(p2.y, p3.y)),
			}
			if math.is_nan(dev_bb.x0) || math.is_nan(dev_bb.y0) || math.is_nan(dev_bb.x1) || math.is_nan(dev_bb.y1) {
				dev_bb = common.RECT_EMPTY
			}
		} else {
			dev_bb = common.RECT_EMPTY
		}
	}
	if kind == .Path_Stroke || kind == .Path_Fill_Stroke {
		scale := gfx.matrix_max_scale(ctm)
		dev_w := max(gs.line_width * scale, 1.0)
		miter := max(gs.miter_limit, 1.0)
		margin := 0.5 * dev_w * miter + 2.0
		dev_bb.x0 -= margin
		dev_bb.y0 -= margin
		dev_bb.x1 += margin
		dev_bb.y1 += margin
	}
	ctm_id := ir_emit_ctm(eng, ctm)
	flags: ir.Primitive_Flags
	if rule == .Non_Zero {
		flags += {.Non_Zero_Fill}
	}
	if gs.alpha_is_shape {
		flags += {.Alpha_Is_Shape}
	}
	_, _, _ = ir.ledger_add_primitive(eng.ledger, kind, dev_bb, path_id, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1], style_id, ir.SEMANTIC_NONE, flags, ctm_id)

	// Optional tiled semantic IR mirror when caller supplied a bucketed Display_Ledger
	if eng.tile_ledger != nil && fill_override == nil {
		ir_verbs := transmute([]ir.Path_Verb)p.verbs
		ir_pts := transmute([]common.Vec2)p.points
		if tpid, tperr := ir.ledger_add_path(eng.tile_ledger, ir_verbs, ir_pts, path_rect); tperr == .None {
			if tsid, tserr := ir.ledger_add_style(eng.tile_ledger, ir.Style_Input{
				fill_color     = {f32(fill_c.r), f32(fill_c.g), f32(fill_c.b), f32(fill_c.a)},
				stroke_color   = {f32(strk_c.r), f32(strk_c.g), f32(strk_c.b), f32(strk_c.a)},
				line_width     = gs.line_width,
				miter_limit    = gs.miter_limit,
				dash_offset    = gs.dash_phase,
				dashes         = gfx.gstate_dash_slice(gs),
				line_cap       = ir.Line_Cap(gs.line_cap),
				line_join      = ir.Line_Join(gs.line_join),
				fill_rule      = rule,
				blend_mode     = gfx_to_ir_blend_mode(gs.blend_mode),
				flatness       = gs.flatness,
				alpha_is_shape = gs.alpha_is_shape,
			}); tserr == .None {
				_, _, _ = ir.ledger_add_primitive(eng.tile_ledger, kind, dev_bb, tpid, ir.CLIP_NONE, tsid, ir.SEMANTIC_NONE, flags)
			}
		}
	}
}

@(private)
paint_current_path :: proc(eng: ^Engine_Context, do_fill: bool, rule: raster.Fill_Rule, do_stroke: bool) {
	gs := gfx.gstate_current(&eng.gstate_stack)
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	p := raster.path_builder_as_path(&eng.path_builder)

	if len(p.verbs) > 0 && eng.oc_hidden_depth == 0 && !(eng.group_depth > 0 && eng.group_prim_count >= MAX_GROUP_PRIMS) {
		eff_stroke := do_stroke
		// ISO 32000-1 §8.5.3.2: zero-length subpath stroked with butt (0 J) or square (2 J) cap paints nothing.
		if eff_stroke && !do_fill && gs.line_cap != .Round &&
		   len(p.verbs) == 2 && p.verbs[0] == .Move_To && p.verbs[1] == .Line_To &&
		   len(p.points) >= 2 && p.points[0].x == p.points[1].x && p.points[0].y == p.points[1].y {
			eff_stroke = false
		}
		if do_fill || eff_stroke {
			if eng.group_depth > 0 {
				eng.group_prim_count += 1
			}
			semantic_sink_record_rule_from_path(eng, p, gs, do_fill, eff_stroke)
			ensure_smask_synced(eng)
			gs = gfx.gstate_current(&eng.gstate_stack)
			ef = &eng.eng_frames[len(eng.eng_frames) - 1]
			need_knockout_group := do_fill && eff_stroke && (
				gs.alpha_fill < 1.0 ||
				gs.alpha_stroke < 1.0 ||
				gs.blend_mode != .Normal ||
				gs.alpha_is_shape ||
				ef.has_smask ||
				ef.fill_is_pattern ||
				ef.stroke_is_pattern
			)
			if need_knockout_group {
				pbbox := raster.path_compute_bbox(p)
				dev_bb := gfx.matrix_transform_rect(gs.ctm, pbbox)
				emit_ir_group_begin(eng, false, true, 1.0, .Normal, common.Rect{dev_bb.x0, dev_bb.y0, dev_bb.x1, dev_bb.y1})
			}
			if do_fill {
				if ef.fill_is_pattern && ef.fill_shading_pat != nil {
					pat_ctm := gfx.matrix_multiply(ef.fill_pat_matrix, ef.fill_pat_base_ctm)
					emit_ir_shading_draw(eng, ef.fill_shading_pat, gs.ctm, gs.alpha_fill, gs.blend_mode, gs.alpha_is_shape, p, ir.Fill_Rule(rule), true, true, pat_ctm, gs.flatness)
				} else if ef.fill_is_pattern && ef.fill_pattern != nil {
					c_pat := ef.fill_uncol_rgba
					c_pat.a = gs.alpha_fill
					emit_ir_pattern_draw(eng, p, ir.Fill_Rule(rule), gs.ctm, gs.flatness, c_pat, gs.blend_mode, gs.alpha_is_shape, ef.fill_pattern, true, ef.fill_pat_base_ctm)
				} else {
					emit_ir_path_draw(eng, p, .Path_Fill, ir.Fill_Rule(rule), gs, gs.ctm)
				}
			}

			if eff_stroke {
				if ef.stroke_is_pattern && (ef.stroke_shading_pat != nil || ef.stroke_pattern != nil) {
					emit_ir_patterned_stroke(eng, p, gs, ef, gs.ctm)
				} else if !do_fill && eng.pending_clip == .None && eng.group_depth == 0 &&
				   len(p.verbs) > 32_768 && gs.alpha_stroke >= 1.0 - 1e-6 &&
				   gs.blend_mode == .Normal && !gs.alpha_is_shape && !ef.has_smask &&
				   len(gfx.gstate_dash_slice(gs)) == 0 {
					emit_chunked_stroke_path(eng, p, gs, gs.ctm)
				} else {
					emit_ir_path_draw(eng, p, .Path_Stroke, .Non_Zero, gs, gs.ctm)
				}
			}
			if need_knockout_group {
				emit_ir_group_end(eng)
			}
		}
	}

	if eng.pending_clip != .None && len(p.verbs) > 0 {
		if !do_fill && !do_stroke && len(p.verbs) > MAX_CLIP_VERBS {
			// Bound pathological multi-million-point clip paths (e.g. recorte_millones) in-place before reset
			eng.path_builder.verbs[MAX_CLIP_VERBS - 1] = .Close
			pt_cap := min(len(p.points), MAX_CLIP_VERBS)
			p.verbs = eng.path_builder.verbs[:MAX_CLIP_VERBS]
			p.points = p.points[:pt_cap]
		}
		clip_rule := raster.Fill_Rule.Non_Zero if eng.pending_clip == .Non_Zero else raster.Fill_Rule.Even_Odd
		if len(eng.active_patterns) == 0 {
			clip_bb := gfx.matrix_transform_rect(gs.ctm, raster.path_compute_bbox(p))
			if gfx.is_finite_f64(clip_bb.x0) && gfx.is_finite_f64(clip_bb.y0) &&
			   gfx.is_finite_f64(clip_bb.x1) && gfx.is_finite_f64(clip_bb.y1) {
				if !gfx.rect_is_empty(clip_bb) {
					clip_bb.x0 -= 0.5
					clip_bb.y0 -= 0.5
					clip_bb.x1 += 0.5
					clip_bb.y1 += 0.5
				}
				gs.clip_bbox = gfx.rect_intersect(gs.clip_bbox, clip_bb)
			}
		}
		emit_ir_clip_cmd(eng, p, ir.Fill_Rule(clip_rule), gs.flatness, gs.ctm)
	}

	if cap(eng.path_builder.points) > 65_536 {
		raster.path_builder_destroy(&eng.path_builder)
		raster.path_builder_init(&eng.path_builder, eng.allocator)
	} else {
		raster.path_builder_reset(&eng.path_builder)
	}
	eng.has_cur_pt = false
	eng.pending_clip = .None
}

@(private)
emit_chunked_stroke_path :: proc(eng: ^Engine_Context, p: raster.Path, gs: ^gfx.Graphics_State, ctm: gfx.Matrix_2D) {
	CHUNK_VERBS :: 8192
	n_verbs := len(p.verbs)
	v_start := 0
	pt_start := 0
	v_idx := 0
	pt_idx := 0

	for v_idx < n_verbs {
		v := p.verbs[v_idx]
		if v == .Move_To && v_idx > v_start && (v_idx - v_start) >= CHUNK_VERBS {
			sub_p := raster.Path{
				verbs  = p.verbs[v_start:v_idx],
				points = p.points[pt_start:pt_idx],
			}
			emit_ir_path_draw(eng, sub_p, .Path_Stroke, .Non_Zero, gs, ctm)
			v_start = v_idx
			pt_start = pt_idx
		}
		switch v {
		case .Move_To, .Line_To: pt_idx += 1
		case .Quad_To:           pt_idx += 2
		case .Cubic_To:          pt_idx += 3
		case .Close:
		}
		if pt_idx > len(p.points) {
			pt_idx = len(p.points)
			break
		}
		v_idx += 1
	}

	if v_idx > v_start {
		sub_p := raster.Path{
			verbs  = p.verbs[v_start:v_idx],
			points = p.points[pt_start:pt_idx],
		}
		emit_ir_path_draw(eng, sub_p, .Path_Stroke, .Non_Zero, gs, ctm)
	}
}

// ---------- Main Content Stream Execution Loop ----------

exec_content_stream :: proc(eng: ^Engine_Context, contents: pdf.Object) {
	f, ferr := new(Stream_Exec_Frame, eng.allocator)
	if ferr != .None {
		return
	}
	if !content_stream_reader_init(&f.csr, eng.doc, contents, eng.allocator) {
		free(f, eng.allocator)
		return
	}
	f.operands = make([dynamic]Content_Token, 0, 32, eng.allocator)
	f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
	f.min_gstate_depth = len(eng.gstate_stack.items)
	frames := make([dynamic]^Stream_Exec_Frame, 0, 16, eng.allocator)
	append(&frames, f)
	exec_stream_frames_loop(eng, &frames)
}

exec_content_stream_bytes :: proc(eng: ^Engine_Context, decoded: []u8) {
	f, ferr := new(Stream_Exec_Frame, eng.allocator)
	if ferr != .None {
		return
	}
	if !content_stream_reader_init_bytes(&f.csr, eng.doc, decoded, eng.allocator) {
		free(f, eng.allocator)
		return
	}
	f.operands = make([dynamic]Content_Token, 0, 32, eng.allocator)
	f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
	f.min_gstate_depth = len(eng.gstate_stack.items)
	frames := make([dynamic]^Stream_Exec_Frame, 0, 16, eng.allocator)
	append(&frames, f)
	exec_stream_frames_loop(eng, &frames)
}

@(private)
append_path_line_decimated :: proc(eng: ^Engine_Context, gs: ^gfx.Graphics_State, x, y: f64) {
	n_verbs := len(eng.path_builder.verbs)
	n_pts := len(eng.path_builder.points)
	if n_verbs >= DECIMATE_PATH_THRESHOLD && n_pts >= 1 && eng.path_builder.verbs[n_verbs - 1] == .Line_To {
		// Compare against the last retained vertex so micro-steps don't drift cumulatively.
		p_prev := gfx.matrix_transform_point(gs.ctm, eng.path_builder.points[n_pts - 1])
		p_next := gfx.matrix_transform_point(gs.ctm, gfx.Vec2{x, y})
		dx := p_next.x - p_prev.x
		dy := p_next.y - p_prev.y
		if math.hypot(dx, dy) < 0.05 {
			eng.cur_pt = {x, y}
			eng.has_cur_pt = true
			return
		}
		if n_verbs >= 2 && n_pts >= 2 && eng.path_builder.verbs[n_verbs - 1] == .Line_To {
			p0 := gfx.matrix_transform_point(gs.ctm, eng.path_builder.points[n_pts - 2])
			vx := p_next.x - p0.x
			vy := p_next.y - p0.y
			vlen := math.hypot(vx, vy)
			if vlen > 1e-12 {
				cross := abs((p_prev.x - p0.x) * vy - (p_prev.y - p0.y) * vx)
				if cross <= 0.05 * vlen {
					eng.path_builder.points[n_pts - 1] = {x, y}
					eng.cur_pt = {x, y}
					eng.has_cur_pt = true
					return
				}
			}
		}
	}
	if n_verbs < MAX_PATH_VERBS {
		raster.path_line_to(&eng.path_builder, x, y)
	}
	eng.cur_pt = {x, y}
	eng.has_cur_pt = true
}

@(private)
exec_stream_frames_loop :: proc(eng: ^Engine_Context, frames: ^[dynamic]^Stream_Exec_Frame) {
	defer {
		for len(frames^) > 0 {
			finish_stream_exec_frame(eng, pop(frames))
		}
		delete(frames^)
	}

	tok_num :: #force_inline proc "contextless" (tok: Content_Token) -> (f64, bool) {
		#partial switch tok.kind {
		case .Int:  return f64(tok.int_val), true
		case .Real: return tok.real_val, gfx.is_finite_f64(tok.real_val)
		}
		return 0, false
	}

	@(static, rodata)
	FAST_POW10_F64 := [16]f64{
		1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
		1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
	}

	for len(frames^) > 0 {
		f := frames[len(frames^) - 1]

		// Hot inline fast path: parses numbers, simple /Names, simple unescaped (Strings),
		// and 1-/2-byte operators directly from f.csr.cur_buf without calling
		// content_stream_next_token or allocating in eng.tok_arena.
		inline_op_len := 0
		if !f.has_replay && !f.recording && !f.csr.in_long_array &&
		   len(f.csr.pushback) == 0 && !f.csr.pending_sep && f.csr.cur_pos < f.csr.cur_len {
			src := f.csr.cur_buf
			pos := f.csr.cur_pos
			lim := f.csr.cur_len
			if cap(f.operands) < MAX_OPERAND_STACK {
				reserve(&f.operands, MAX_OPERAND_STACK)
			}
			#no_bounds_check for pos < lim {
				// Skip ASCII whitespace
				for pos < lim {
					c := src[pos]
					if c == ' ' || c == '\n' || c == '\r' || c == '\t' {
						pos += 1
					} else {
						break
					}
				}
				if pos >= lim {
					break
				}
				b0 := src[pos]
				if (b0 >= '0' && b0 <= '9') || b0 == '-' || b0 == '+' || b0 == '.' {
					// Scan number token inside current buffer; bail out to slow path if it hits buffer end
					start := pos
					neg := false
					if b0 == '-' {
						neg = true
						pos += 1
					} else if b0 == '+' {
						pos += 1
					}
					mant: u64 = 0
					total_dig := 0
					frac_dig := 0
					seen_dot := false
					ok_num := true
					for pos < lim {
						ch := src[pos]
						if ch >= '0' && ch <= '9' {
							if total_dig >= 15 {
								ok_num = false
								break
							}
							mant = mant * 10 + u64(ch - '0')
							total_dig += 1
							if seen_dot {
								frac_dig += 1
							}
							pos += 1
						} else if ch == '.' && !seen_dot {
							seen_dot = true
							pos += 1
						} else if PDF_CHAR_CLASS[ch] != 0 {
							break
						} else {
							ok_num = false
							break
						}
					}
					if !ok_num || total_dig == 0 || pos >= lim || frac_dig > 15 || f.csr.token_count >= MAX_CONTENT_TOKENS {
						pos = start
						break
					}
					f.csr.token_count += 1
					if len(f.operands) < MAX_OPERAND_STACK {
						if !seen_dot {
							iv := -i64(mant) if neg else i64(mant)
							append(&f.operands, Content_Token{kind = .Int, int_val = iv})
						} else {
							rv := f64(mant) / FAST_POW10_F64[frac_dig]
							append(&f.operands, Content_Token{kind = .Real, real_val = (-rv if neg else rv)})
						}
					}
					continue
				}
				if b0 == '/' {
					// Zero-copy simple /Name (no '#' hex escapes, terminates before lim)
					nstart := pos + 1
					npos := nstart
					has_hash := false
					for npos < lim && PDF_CHAR_CLASS[src[npos]] == 0 {
						if src[npos] == '#' {
							has_hash = true
							break
						}
						npos += 1
					}
					if has_hash || npos >= lim || f.csr.token_count >= MAX_CONTENT_TOKENS {
						break
					}
					pos = npos
					f.csr.token_count += 1
					if len(f.operands) < MAX_OPERAND_STACK {
						append(&f.operands, Content_Token{kind = .Name, text = string(src[nstart:npos])})
					}
					continue
				}
				if b0 == '(' {
					// Zero-copy simple unescaped literal string (no '\', '(', '\r', terminates before lim)
					sstart := pos + 1
					spos := sstart
					simple_str := true
					for spos < lim {
						ch := src[spos]
						if ch == ')' {
							break
						}
						if ch == '\\' || ch == '(' || ch == '\r' {
							simple_str = false
							break
						}
						spos += 1
					}
					if !simple_str || spos >= lim || f.csr.token_count >= MAX_CONTENT_TOKENS {
						break
					}
					pos = spos + 1
					f.csr.token_count += 1
					if len(f.operands) < MAX_OPERAND_STACK {
						append(&f.operands, Content_Token{kind = .String, str_bytes = src[sstart:spos]})
					}
					continue
				}
				// Check for 1-byte or 2-byte operator word (must terminate before lim)
				if PDF_CHAR_CLASS[b0] == 0 && f.csr.token_count < MAX_CONTENT_TOKENS {
					if pos + 1 < lim && PDF_CHAR_CLASS[src[pos + 1]] != 0 {
						f.csr.kw_scratch[0] = b0
						inline_op_len = 1
						pos += 1
						f.csr.token_count += 1
						break
					}
					if pos + 2 < lim && PDF_CHAR_CLASS[src[pos + 1]] == 0 && PDF_CHAR_CLASS[src[pos + 2]] != 0 {
						b1 := src[pos + 1]
						if !(b0 == 'B' && b1 == 'I') {
							f.csr.kw_scratch[0] = b0
							f.csr.kw_scratch[1] = b1
							inline_op_len = 2
							pos += 2
							f.csr.token_count += 1
							break
						}
					}
				}
				break
			}
			f.csr.cur_pos = pos
		}

		tok: Content_Token
		if inline_op_len > 0 {
			tok = Content_Token{kind = .Keyword, text = string(f.csr.kw_scratch[:inline_op_len])}
		} else if f.has_replay {
			if f.replay_idx >= len(f.replay_tokens) {
				tok = Content_Token{kind = .EOF}
			} else {
				tok = f.replay_tokens[f.replay_idx]
				f.replay_idx += 1
			}
		} else {
			// Materialize any zero-copy Name/String operands before content_stream_next_token
			// may refill or free f.csr.cur_buf across chunk/stream boundaries (e.g. oraculo_v3, trozos).
			if len(f.operands) > 0 {
				for &op_tok in f.operands {
					if op_tok.kind == .Name && len(op_tok.text) > 0 {
						nbuf := make([]u8, len(op_tok.text), eng.tok_alloc)
						copy(nbuf, op_tok.text)
						op_tok.text = string(nbuf)
						f.tok_arena_dirty = true
					} else if op_tok.kind == .String && len(op_tok.str_bytes) > 0 {
						sbuf := make([]u8, len(op_tok.str_bytes), eng.tok_alloc)
						copy(sbuf, op_tok.str_bytes)
						op_tok.str_bytes = sbuf
						f.tok_arena_dirty = true
					}
				}
			}
			rec_active := f.recording && !f.record_aborted && !f.csr.in_long_array &&
				len(f.record_tokens) < MAX_CACHED_FORM_TOKENS &&
				eng.total_cached_form_tokens < MAX_TOTAL_CACHED_FORM_TOKS
			tok_alloc := eng.arena_alloc if rec_active else eng.tok_alloc
			tok = content_stream_next_token(&f.csr, tok_alloc)
			if tok.kind == .EOF {
				f.hit_eof = true
			} else if tok.kind == .Error {
				f.record_aborted = true
			} else if tok.more_array_chunks {
				f.record_aborted = true
			} else if rec_active {
				rec_tok := tok
				if rec_tok.kind == .Keyword && len(rec_tok.text) > 0 {
					buf := make([]u8, len(rec_tok.text), eng.arena_alloc)
					copy(buf, rec_tok.text)
					rec_tok.text = string(buf)
				}
				append(&f.record_tokens, rec_tok)
			} else if f.recording {
				f.record_aborted = true
			}
		}

		if tok.kind == .EOF || tok.kind == .Error {
			_ = pop(frames)
			finish_stream_exec_frame(eng, f)
			continue
		}

		if tok.kind == .Array && tok.more_array_chunks {
			text_show_array_chunk(eng, tok.arr)
			clear(&f.operands)
			virtual.arena_temp_end(f.tok_mark)
			f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
			continue
		}

		if tok.kind == .Inline_Image {
			if eng.oc_hidden_depth == 0 {
				gs := gfx.gstate_current(&eng.gstate_stack)
				samp, is_im, ok_img := decode_image_to_sampler(
					eng,
					tok.inline_image.dict,
					tok.inline_image.raw_data,
					true,
					pdf.Stream_Ref{},
					pdf.Obj_Ref{},
					gs.ctm,
				)
				if ok_img {
					emit_image_commands(eng, samp, is_im)
				}
			}
			clear(&f.operands)
			virtual.arena_temp_end(f.tok_mark)
			f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
			continue
		}

		if tok.kind != .Keyword {
			if tok.kind == .String || tok.kind == .Name || tok.kind == .Array || tok.kind == .Dict {
				f.tok_arena_dirty = true
			}
			if len(f.operands) < MAX_OPERAND_STACK {
				append(&f.operands, tok)
			}
			continue
		}
		if len(tok.text) > len(f.csr.kw_scratch) {
			f.tok_arena_dirty = true
		}

		op := tok.text
		gs := gfx.gstate_current(&eng.gstate_stack)
		ef := &eng.eng_frames[len(eng.eng_frames) - 1]
		operands := f.operands[:]
		n_ops := len(operands)
		pending_form := false
		pending_form_stm: pdf.Stream_Ref
		pending_form_owner: pdf.Obj_Ref

		// Fast path for the most frequent 1-byte path/state operators (avoids 75-way string switch).
		if len(op) == 1 && !eng.in_type3_d1 {
			handled_fast := true
			switch op[0] {
			case 'l':
				if n_ops >= 2 {
					x, ok0 := tok_num(operands[n_ops - 2])
					y, ok1 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 {
						append_path_line_decimated(eng, gs, x, y)
					}
				}
			case 'm':
				if n_ops >= 2 {
					x, ok0 := tok_num(operands[n_ops - 2])
					y, ok1 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 {
						if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
							raster.path_move_to(&eng.path_builder, x, y)
						}
						eng.cur_pt = {x, y}
						eng.subpath_start = {x, y}
						eng.has_cur_pt = true
					}
				}
			case 'h':
				if len(eng.path_builder.verbs) <= MAX_PATH_VERBS {
					raster.path_close(&eng.path_builder)
				}
				eng.cur_pt = eng.subpath_start
			case 'c':
				if n_ops >= 6 {
					x1, ok0 := tok_num(operands[n_ops - 6])
					y1, ok1 := tok_num(operands[n_ops - 5])
					x2, ok2 := tok_num(operands[n_ops - 4])
					y2, ok3 := tok_num(operands[n_ops - 3])
					x3, ok4 := tok_num(operands[n_ops - 2])
					y3, ok5 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 && ok2 && ok3 && ok4 && ok5 {
						if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
							raster.path_cubic_to(&eng.path_builder, x1, y1, x2, y2, x3, y3)
						}
						eng.cur_pt = {x3, y3}
						eng.has_cur_pt = true
					}
				}
			case 'v':
				if n_ops >= 4 && eng.has_cur_pt {
					x2, ok0 := tok_num(operands[n_ops - 4])
					y2, ok1 := tok_num(operands[n_ops - 3])
					x3, ok2 := tok_num(operands[n_ops - 2])
					y3, ok3 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 && ok2 && ok3 {
						if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
							raster.path_cubic_to(&eng.path_builder, eng.cur_pt.x, eng.cur_pt.y, x2, y2, x3, y3)
						}
						eng.cur_pt = {x3, y3}
					}
				}
			case 'y':
				if n_ops >= 4 {
					x1, ok0 := tok_num(operands[n_ops - 4])
					y1, ok1 := tok_num(operands[n_ops - 3])
					x3, ok2 := tok_num(operands[n_ops - 2])
					y3, ok3 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 && ok2 && ok3 {
						if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
							raster.path_cubic_to(&eng.path_builder, x1, y1, x3, y3, x3, y3)
						}
						eng.cur_pt = {x3, y3}
						eng.has_cur_pt = true
					}
				}
			case 'f':
				paint_current_path(eng, true, .Non_Zero, false)
			case 'S':
				paint_current_path(eng, false, .Non_Zero, true)
			case 'q':
				push_graphics_state(eng)
			case 'Q':
				if len(eng.gstate_stack.items) > f.min_gstate_depth {
					pop_graphics_state(eng)
				}
			case:
				handled_fast = false
			}
			if handled_fast {
				clear(&f.operands)
				if f.tok_arena_dirty {
					virtual.arena_temp_end(f.tok_mark)
					f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
					f.tok_arena_dirty = false
				}
				continue
			}
		} else if len(op) == 2 && !eng.in_type3_d1 {
			op2 := u16(op[0]) | (u16(op[1]) << 8)
			handled_fast2 := true
			switch op2 {
			case u16('r') | (u16('e') << 8): // re
				if n_ops >= 4 {
					x, ok0 := tok_num(operands[n_ops - 4])
					y, ok1 := tok_num(operands[n_ops - 3])
					w, ok2 := tok_num(operands[n_ops - 2])
					h, ok3 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 && ok2 && ok3 {
						if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
							raster.path_rect(&eng.path_builder, x, y, w, h)
						}
						eng.cur_pt = {x, y}
						eng.subpath_start = {x, y}
						eng.has_cur_pt = true
					}
				}
			case u16('r') | (u16('g') << 8): // rg
				if n_ops >= 3 {
					r, ok0 := tok_num(operands[n_ops - 3])
					g, ok1 := tok_num(operands[n_ops - 2])
					b, ok2 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 && ok2 {
						ef.fill_is_pattern = false
						cs, _, _ := resolve_device_cs(eng, "DefaultRGB", &gfx.DEVICE_RGB_CS, true, 0)
						gfx.gstate_set_fill_cs(gs, cs)
						gfx.gstate_set_fill_color(gs, []f64{r, g, b})
					}
				}
			case u16('R') | (u16('G') << 8): // RG
				if n_ops >= 3 {
					r, ok0 := tok_num(operands[n_ops - 3])
					g, ok1 := tok_num(operands[n_ops - 2])
					b, ok2 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 && ok2 {
						ef.stroke_is_pattern = false
						cs, _, _ := resolve_device_cs(eng, "DefaultRGB", &gfx.DEVICE_RGB_CS, true, 0)
						gfx.gstate_set_stroke_cs(gs, cs)
						gfx.gstate_set_stroke_color(gs, []f64{r, g, b})
					}
				}
			case u16('f') | (u16('*') << 8): // f*
				paint_current_path(eng, true, .Even_Odd, false)
			case u16('c') | (u16('m') << 8): // cm
				if n_ops >= 6 {
					a, ok0 := tok_num(operands[n_ops - 6])
					b, ok1 := tok_num(operands[n_ops - 5])
					c, ok2 := tok_num(operands[n_ops - 4])
					d, ok3 := tok_num(operands[n_ops - 3])
					e, ok4 := tok_num(operands[n_ops - 2])
					fv, ok5 := tok_num(operands[n_ops - 1])
					if ok0 && ok1 && ok2 && ok3 && ok4 && ok5 {
						_ = gfx.gstate_concat_ctm(gs, gfx.Matrix_2D{a, b, c, d, e, fv})
					}
				}
			case u16('B') | (u16('T') << 8),
			     u16('E') | (u16('T') << 8),
			     u16('T') | (u16('f') << 8),
			     u16('T') | (u16('d') << 8),
			     u16('T') | (u16('m') << 8),
			     u16('T') | (u16('j') << 8),
			     u16('T') | (u16('J') << 8):
				_ = text_exec_operator(&eng.text_state, gs, op, operands, eng)
			case:
				handled_fast2 = false
			}
			if handled_fast2 {
				clear(&f.operands)
				if f.tok_arena_dirty {
					virtual.arena_temp_end(f.tok_mark)
					f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
					f.tok_arena_dirty = false
				}
				continue
			}
		}

		// ISO 32000-1 §9.6.5: inside a Type 3 glyph after `d1`, colour operators shall be ignored.
		if eng.in_type3_d1 {
			switch op {
			case "g", "G", "rg", "RG", "k", "K", "cs", "CS", "sc", "SC", "scn", "SCN":
				clear(&f.operands)
				virtual.arena_temp_end(f.tok_mark)
				f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
				continue
			}
		}

		switch op {
		case "BX":
			f.bx_depth += 1
		case "EX":
			if f.bx_depth > 0 {
				f.bx_depth -= 1
			}

		// Graphics state stack
		case "q":
			push_graphics_state(eng)
		case "Q":
			// Guard against unbalanced Q popping caller's state across Form XObject or page boundaries (form_unbalanced_restore).
			if len(eng.gstate_stack.items) > f.min_gstate_depth {
				pop_graphics_state(eng)
			}
		case "cm":
			if n_ops >= 6 {
				a, ok0 := tok_num(operands[n_ops - 6])
				b, ok1 := tok_num(operands[n_ops - 5])
				c, ok2 := tok_num(operands[n_ops - 4])
				d, ok3 := tok_num(operands[n_ops - 3])
				e, ok4 := tok_num(operands[n_ops - 2])
				f, ok5 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 && ok3 && ok4 && ok5 {
					_ = gfx.gstate_concat_ctm(gs, gfx.Matrix_2D{a, b, c, d, e, f})
				}
			}
		case "w":
			if n_ops >= 1 {
				if v, ok := tok_num(operands[n_ops - 1]); ok {
					_ = gfx.gstate_set_line_width(gs, v)
				}
			}
		case "J":
			if n_ops >= 1 && operands[n_ops - 1].kind == .Int {
				v := operands[n_ops - 1].int_val
				if v >= 0 && v <= 2 { gs.line_cap = gfx.Line_Cap(v) }
			}
		case "j":
			if n_ops >= 1 && operands[n_ops - 1].kind == .Int {
				v := operands[n_ops - 1].int_val
				if v >= 0 && v <= 2 { gs.line_join = gfx.Line_Join(v) }
			}
		case "M":
			if n_ops >= 1 {
				if v, ok := tok_num(operands[n_ops - 1]); ok {
					_ = gfx.gstate_set_miter_limit(gs, v)
				}
			}
		case "i":
			if n_ops >= 1 {
				if v, ok := tok_num(operands[n_ops - 1]); ok {
					_ = gfx.gstate_set_flatness(gs, v)
				}
			}
		case "ri":
			if n_ops >= 1 && operands[n_ops - 1].kind == .Name {
				switch operands[n_ops - 1].text {
				case "RelativeColorimetric": gs.rendering_intent = .Relative_Colorimetric
				case "AbsoluteColorimetric": gs.rendering_intent = .Absolute_Colorimetric
				case "Saturation":           gs.rendering_intent = .Saturation
				case "Perceptual":           gs.rendering_intent = .Perceptual
				}
			}
		case "d":
			if n_ops >= 2 && operands[n_ops - 2].kind == .Array {
				if ph, ok_ph := tok_num(operands[n_ops - 1]); ok_ph {
					arr := operands[n_ops - 2].arr
					cnt := len(arr.items)
					if cnt <= gfx.MAX_DASH_ARRAY_LEN {
						buf: [gfx.MAX_DASH_ARRAY_LEN]f64
						for idx in 0..<cnt {
							if dv, ok_dv := pdf.obj_as_f64(arr.items[idx]); ok_dv {
								buf[idx] = dv
							}
						}
						_ = gfx.gstate_set_dash(gs, buf[:cnt], ph)
					} else if cnt <= 1_000_000 {
						dyn_buf := make([]f64, cnt, eng.arena_alloc)
						for idx in 0..<cnt {
							if dv, ok_dv := pdf.obj_as_f64(arr.items[idx]); ok_dv {
								dyn_buf[idx] = dv
							}
						}
						_ = gfx.gstate_set_dash_overflow(gs, dyn_buf, ph)
					}
				}
			}
		case "gs":
			if n_ops >= 1 && operands[n_ops - 1].kind == .Name {
				apply_extgstate(eng, operands[n_ops - 1].text)
			}

		// Path construction
		case "m":
			if n_ops >= 2 {
				x, ok0 := tok_num(operands[n_ops - 2])
				y, ok1 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 {
					if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
						raster.path_move_to(&eng.path_builder, x, y)
					}
					eng.cur_pt = {x, y}
					eng.subpath_start = {x, y}
					eng.has_cur_pt = true
				}
			}
		case "l":
			if n_ops >= 2 {
				x, ok0 := tok_num(operands[n_ops - 2])
				y, ok1 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 {
					append_path_line_decimated(eng, gs, x, y)
				}
			}
		case "c":
			if n_ops >= 6 {
				x1, ok0 := tok_num(operands[n_ops - 6])
				y1, ok1 := tok_num(operands[n_ops - 5])
				x2, ok2 := tok_num(operands[n_ops - 4])
				y2, ok3 := tok_num(operands[n_ops - 3])
				x3, ok4 := tok_num(operands[n_ops - 2])
				y3, ok5 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 && ok3 && ok4 && ok5 {
					if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
						raster.path_cubic_to(&eng.path_builder, x1, y1, x2, y2, x3, y3)
					}
					eng.cur_pt = {x3, y3}
					eng.has_cur_pt = true
				}
			}
		case "v":
			if n_ops >= 4 && eng.has_cur_pt {
				x2, ok0 := tok_num(operands[n_ops - 4])
				y2, ok1 := tok_num(operands[n_ops - 3])
				x3, ok2 := tok_num(operands[n_ops - 2])
				y3, ok3 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 && ok3 {
					if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
						raster.path_cubic_to(&eng.path_builder, eng.cur_pt.x, eng.cur_pt.y, x2, y2, x3, y3)
					}
					eng.cur_pt = {x3, y3}
				}
			}
		case "y":
			if n_ops >= 4 {
				x1, ok0 := tok_num(operands[n_ops - 4])
				y1, ok1 := tok_num(operands[n_ops - 3])
				x3, ok2 := tok_num(operands[n_ops - 2])
				y3, ok3 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 && ok3 {
					if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
						raster.path_cubic_to(&eng.path_builder, x1, y1, x3, y3, x3, y3)
					}
					eng.cur_pt = {x3, y3}
					eng.has_cur_pt = true
				}
			}
		case "h":
			if len(eng.path_builder.verbs) <= MAX_PATH_VERBS {
				raster.path_close(&eng.path_builder)
			}
			eng.cur_pt = eng.subpath_start
		case "re":
			if n_ops >= 4 {
				x, ok0 := tok_num(operands[n_ops - 4])
				y, ok1 := tok_num(operands[n_ops - 3])
				w, ok2 := tok_num(operands[n_ops - 2])
				h, ok3 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 && ok3 {
					if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
						raster.path_rect(&eng.path_builder, x, y, w, h)
					}
					eng.cur_pt = {x, y}
					eng.subpath_start = {x, y}
					eng.has_cur_pt = true
				}
			}

		// Clipping
		case "W":
			eng.pending_clip = .Non_Zero
		case "W*":
			eng.pending_clip = .Even_Odd

		// Path painting
		case "S":
			paint_current_path(eng, false, .Non_Zero, true)
		case "s":
			raster.path_close(&eng.path_builder)
			paint_current_path(eng, false, .Non_Zero, true)
		case "f", "F":
			paint_current_path(eng, true, .Non_Zero, false)
		case "f*":
			paint_current_path(eng, true, .Even_Odd, false)
		case "B":
			paint_current_path(eng, true, .Non_Zero, true)
		case "B*":
			paint_current_path(eng, true, .Even_Odd, true)
		case "b":
			raster.path_close(&eng.path_builder)
			paint_current_path(eng, true, .Non_Zero, true)
		case "b*":
			raster.path_close(&eng.path_builder)
			paint_current_path(eng, true, .Even_Odd, true)
		case "n":
			paint_current_path(eng, false, .Non_Zero, false)

		// Color operators
		case "g":
			if n_ops >= 1 {
				if g_val, ok := tok_num(operands[n_ops - 1]); ok {
					ef.fill_is_pattern = false
					cs, _, _ := resolve_device_cs(eng, "DefaultGray", &gfx.DEVICE_GRAY_CS, true, 0)
					gfx.gstate_set_fill_cs(gs, cs)
					gfx.gstate_set_fill_color(gs, []f64{g_val})
				}
			}
		case "G":
			if n_ops >= 1 {
				if g_val, ok := tok_num(operands[n_ops - 1]); ok {
					ef.stroke_is_pattern = false
					cs, _, _ := resolve_device_cs(eng, "DefaultGray", &gfx.DEVICE_GRAY_CS, true, 0)
					gfx.gstate_set_stroke_cs(gs, cs)
					gfx.gstate_set_stroke_color(gs, []f64{g_val})
				}
			}
		case "rg":
			if n_ops >= 3 {
				r, ok0 := tok_num(operands[n_ops - 3])
				g, ok1 := tok_num(operands[n_ops - 2])
				b, ok2 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 {
					ef.fill_is_pattern = false
					cs, _, _ := resolve_device_cs(eng, "DefaultRGB", &gfx.DEVICE_RGB_CS, true, 0)
					gfx.gstate_set_fill_cs(gs, cs)
					gfx.gstate_set_fill_color(gs, []f64{r, g, b})
				}
			}
		case "RG":
			if n_ops >= 3 {
				r, ok0 := tok_num(operands[n_ops - 3])
				g, ok1 := tok_num(operands[n_ops - 2])
				b, ok2 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 {
					ef.stroke_is_pattern = false
					cs, _, _ := resolve_device_cs(eng, "DefaultRGB", &gfx.DEVICE_RGB_CS, true, 0)
					gfx.gstate_set_stroke_cs(gs, cs)
					gfx.gstate_set_stroke_color(gs, []f64{r, g, b})
				}
			}
		case "k":
			if n_ops >= 4 {
				c, ok0 := tok_num(operands[n_ops - 4])
				m, ok1 := tok_num(operands[n_ops - 3])
				y, ok2 := tok_num(operands[n_ops - 2])
				k_v, ok3 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 && ok3 {
					ef.fill_is_pattern = false
					cs, _, _ := resolve_device_cs(eng, "DefaultCMYK", &gfx.DEVICE_CMYK_CS, true, 0)
					gfx.gstate_set_fill_cs(gs, cs)
					gfx.gstate_set_fill_color(gs, []f64{c, m, y, k_v})
				}
			}
		case "K":
			if n_ops >= 4 {
				c, ok0 := tok_num(operands[n_ops - 4])
				m, ok1 := tok_num(operands[n_ops - 3])
				y, ok2 := tok_num(operands[n_ops - 2])
				k_v, ok3 := tok_num(operands[n_ops - 1])
				if ok0 && ok1 && ok2 && ok3 {
					ef.stroke_is_pattern = false
					cs, _, _ := resolve_device_cs(eng, "DefaultCMYK", &gfx.DEVICE_CMYK_CS, true, 0)
					gfx.gstate_set_stroke_cs(gs, cs)
					gfx.gstate_set_stroke_color(gs, []f64{c, m, y, k_v})
				}
			}
		case "cs":
			if n_ops >= 1 && (operands[n_ops - 1].kind == .Name || operands[n_ops - 1].kind == .Array) {
				cs_arg := pdf.Object(pdf.Name(operands[n_ops - 1].text)) if operands[n_ops - 1].kind == .Name else pdf.Object(operands[n_ops - 1].arr)
				cs, is_p, base_cs := resolve_color_space(eng, cs_arg)
				if is_p {
					ef.fill_is_pattern = true
					ef.fill_pattern = nil
					ef.fill_shading_pat = nil
					if base_cs != nil {
						gfx.gstate_set_fill_cs(gs, base_cs)
					}
				} else {
					ef.fill_is_pattern = false
					gfx.gstate_set_fill_cs(gs, cs)
				}
			}
		case "CS":
			if n_ops >= 1 && (operands[n_ops - 1].kind == .Name || operands[n_ops - 1].kind == .Array) {
				cs_arg := pdf.Object(pdf.Name(operands[n_ops - 1].text)) if operands[n_ops - 1].kind == .Name else pdf.Object(operands[n_ops - 1].arr)
				cs, is_p, base_cs := resolve_color_space(eng, cs_arg)
				if is_p {
					ef.stroke_is_pattern = true
					ef.stroke_pattern = nil
					ef.stroke_shading_pat = nil
					if base_cs != nil {
						gfx.gstate_set_stroke_cs(gs, base_cs)
					}
				} else {
					ef.stroke_is_pattern = false
					gfx.gstate_set_stroke_cs(gs, cs)
				}
			}
		case "sc", "scn":
			apply_sc_scn(eng, true, op == "scn", operands[:])
		case "SC", "SCN":
			apply_sc_scn(eng, false, op == "SCN", operands[:])

		// Shading operator
		case "sh":
			if eng.oc_hidden_depth == 0 && gs.alpha_fill > 0.0 && n_ops >= 1 && operands[n_ops - 1].kind == .Name {
				if sh_obj, _, found := lookup_resource(eng, "Shading", operands[n_ops - 1].text); found {
					if sh_desc, ok_sh := parse_shading_desc(eng, sh_obj); ok_sh {
						// ISO 32000-1 Table 78: /Background applies only to shading patterns, never to the `sh` operator.
						if sh_desc.has_background {
							sh_copy, _ := new(raster.Shading_Desc, eng.arena_alloc)
							sh_copy^ = sh_desc^
							sh_copy.has_background = false
							sh_desc = sh_copy
						}
						ensure_smask_synced(eng)
						gs = gfx.gstate_current(&eng.gstate_stack)
						emit_ir_shading_draw(eng, sh_desc, gs.ctm, gs.alpha_fill, gs.blend_mode, gs.alpha_is_shape, {}, .Non_Zero, false, false, gfx.MATRIX_IDENTITY, gs.flatness)
					}
				}
			}

		// XObject invocation (Form / Image)
		case "Do":
			if eng.oc_hidden_depth == 0 && n_ops >= 1 && operands[n_ops - 1].kind == .Name {
				pending_form_stm, pending_form_owner, pending_form = resolve_do_xobject(eng, operands[n_ops - 1].text)
			}

		// Optional Content / Marked Content
		case "BMC":
			append(&eng.oc_stack, false)
			if eng.sink != nil {
				append(&eng.mcid_stack, eng.cur_mcid)
			}
		case "BDC":
			hid := false
			if eng.sink != nil {
				append(&eng.mcid_stack, eng.cur_mcid)
			}
			if n_ops >= 2 {
				prop_tok := operands[n_ops - 1]
				if operands[n_ops - 2].kind == .Name && operands[n_ops - 2].text == "OC" {
					vis := true
					if prop_tok.kind == .Name {
						if p_obj, _, found := lookup_resource(eng, "Properties", prop_tok.text); found {
							vis = eval_oc_dict_visible(eng, p_obj)
						}
					} else if prop_tok.kind == .Dict {
						vis = eval_oc_dict_visible(eng, prop_tok.dict)
					}
					if !vis {
						hid = true
						eng.oc_hidden_depth += 1
					}
				} else if eng.sink != nil && prop_tok.kind == .Dict {
					if mcid_val, has_mcid := pdf.dict_get_int(prop_tok.dict, "MCID"); has_mcid {
						eng.cur_mcid = mcid_val
					}
				}
			}
			append(&eng.oc_stack, hid)
		case "EMC":
			if len(eng.oc_stack) > 0 {
				was_hid := pop(&eng.oc_stack)
				if was_hid && eng.oc_hidden_depth > 0 {
					eng.oc_hidden_depth -= 1
				}
			}
			if eng.sink != nil && len(eng.mcid_stack) > 0 {
				eng.cur_mcid = pop(&eng.mcid_stack)
			}

		// Type 3 glyph metrics declarations
		case "d0":
			// Colored Type 3 glyph: inherits outer colors and allows color operators.
			if eng.type3_depth > 0 && n_ops >= 2 {
				if wx, ok0 := tok_num(operands[n_ops - 2]); ok0 {
					if wy, ok1 := tok_num(operands[n_ops - 1]); ok1 {
						eng.type3_d_wx = wx
						eng.type3_d_wy = wy
						eng.type3_d_valid = true
					}
				}
			}
		case "d1":
			// Uncolored Type 3 glyph (ISO 32000-1 §9.6.5): ignore subsequent color operators.
			if eng.type3_depth > 0 {
				eng.in_type3_d1 = true
				if n_ops >= 6 {
					if wx, ok0 := tok_num(operands[n_ops - 6]); ok0 {
						if wy, ok1 := tok_num(operands[n_ops - 5]); ok1 {
							eng.type3_d_wx = wx
							eng.type3_d_wy = wy
							eng.type3_d_valid = true
						}
					}
				}
			}

		// Text operators
		case:
			_ = text_exec_operator(&eng.text_state, gs, op, operands[:], eng)
		}

		clear(&f.operands)
		if f.tok_arena_dirty {
			virtual.arena_temp_end(f.tok_mark)
			f.tok_mark = virtual.arena_temp_begin(&eng.tok_arena)
			f.tok_arena_dirty = false
		}
		if pending_form {
			_ = push_form_xobject_frame(eng, frames, pending_form_stm, pending_form_owner, force_no_group = false, track_active = true)
		}
	}
}

@(private)
apply_sc_scn :: proc(eng: ^Engine_Context, is_fill: bool, is_scn: bool, operands: []Content_Token) {
	gs := gfx.gstate_current(&eng.gstate_stack)
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]

	has_pat_name := is_scn && len(operands) >= 1 && operands[len(operands) - 1].kind == .Name
	num_count := len(operands) - (1 if has_pat_name else 0)

	vals_buf: [gfx.MAX_COLOR_COMPONENTS]f64
	n_vals := 0
	for i in 0..<min(num_count, gfx.MAX_COLOR_COMPONENTS) {
		tok := operands[i]
		if tok.kind == .Int {
			vals_buf[n_vals] = f64(tok.int_val)
			n_vals += 1
		} else if tok.kind == .Real && gfx.is_finite_f64(tok.real_val) {
			vals_buf[n_vals] = tok.real_val
			n_vals += 1
		}
	}

	if has_pat_name {
		pat_name := operands[len(operands) - 1].text
		if is_fill {
			ef.fill_is_pattern = true
			ef.fill_pattern = nil
			ef.fill_shading_pat = nil
		} else {
			ef.stroke_is_pattern = true
			ef.stroke_pattern = nil
			ef.stroke_shading_pat = nil
		}

		if n_vals > 0 {
			if is_fill {
				gfx.gstate_set_fill_color(gs, vals_buf[:n_vals])
				ef.fill_uncol_rgba = gfx.gstate_resolve_fill_rgba(gs)
			} else {
				gfx.gstate_set_stroke_color(gs, vals_buf[:n_vals])
				ef.stroke_uncol_rgba = gfx.gstate_resolve_stroke_rgba(gs)
			}
		}

		if p_obj, _, found := lookup_resource(eng, "Pattern", pat_name); found {
			r_obj, owner, ok_r := resolve_to_arena(eng, p_obj)
			if ok_r {
				if stm, is_stm := r_obj.(pdf.Stream_Ref); is_stm {
					if pat, ok_p := compile_tiling_pattern(eng, stm, owner); ok_p {
						ef = &eng.eng_frames[len(eng.eng_frames) - 1]
						cur_base := eng.base_ctm_stack[len(eng.base_ctm_stack) - 1]
						if is_fill {
							ef.fill_pattern = pat
							ef.fill_pat_base_ctm = cur_base
						} else {
							ef.stroke_pattern = pat
							ef.stroke_pat_base_ctm = cur_base
						}
					}
				} else if pd, is_pd := r_obj.(pdf.Dict); is_pd {
					if pt, ok_pt := pdf.dict_get_int(pd, "PatternType"); ok_pt && pt == 2 {
						if sh_obj, has_sh := pdf.dict_get(pd, "Shading"); has_sh {
							if sh_desc, ok_sh := parse_shading_desc(eng, sh_obj); ok_sh {
								pmat := read_matrix_2d(eng, pd, "Matrix", gfx.MATRIX_IDENTITY)
								cur_base := eng.base_ctm_stack[len(eng.base_ctm_stack) - 1]
								if is_fill {
									ef.fill_shading_pat = sh_desc
									ef.fill_pat_matrix = pmat
									ef.fill_pat_base_ctm = cur_base
								} else {
									ef.stroke_shading_pat = sh_desc
									ef.stroke_pat_matrix = pmat
									ef.stroke_pat_base_ctm = cur_base
								}
							}
						}
					}
				}
			}
		}
		return
	}

	if is_fill {
		gfx.gstate_set_fill_color(gs, vals_buf[:n_vals])
	} else {
		gfx.gstate_set_stroke_color(gs, vals_buf[:n_vals])
	}
}

@(private)
resolve_do_xobject :: proc(eng: ^Engine_Context, name: string) -> (form_stm: pdf.Stream_Ref, form_owner: pdf.Obj_Ref, push_form: bool) {
	if eng.total_xobject_invocations >= MAX_XOBJECT_INVOCATIONS {
		return {}, {}, false
	}
	eng.total_xobject_invocations += 1

	xo_obj, _, found := lookup_resource(eng, "XObject", name)
	if !found {
		return {}, {}, false
	}
	r_obj, owner, ok_r := resolve_to_arena(eng, xo_obj)
	if !ok_r {
		return {}, {}, false
	}
	stm, is_stm := r_obj.(pdf.Stream_Ref)
	if !is_stm {
		return {}, {}, false
	}
	if oc_obj, has_oc := pdf.dict_get(stm.dict, "OC"); has_oc {
		if !eval_oc_dict_visible(eng, oc_obj) {
			return {}, {}, false
		}
	}
	sub, _ := pdf.dict_get_name(stm.dict, "Subtype")
	if sub == "Form" {
		return stm, owner, true
	} else if sub == "Image" {
		gs := gfx.gstate_current(&eng.gstate_stack)
		samp, is_im, ok_img := decode_image_to_sampler(eng, stm.dict, nil, false, stm, owner, gs.ctm)
		if ok_img {
			emit_image_commands(eng, samp, is_im)
		}
	}
	return {}, {}, false
}
