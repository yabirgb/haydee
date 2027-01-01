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
	line_width: f64,
	default_cs: u64,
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
	line_width: f64,
	default_cs: u64,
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
	// An isolated DeviceCMYK group may have a known uniform opaque
	// backdrop. Keep inks until after the separable blend operation.
	cmyk_group:         bool,
	cmyk_opaque:        bool,
	cmyk_rect:          gfx.Rect_F64,
	cmyk_inks:          [4]f64,
	cmyk_after:         u32,
	fill_is_pattern:     bool,
	stroke_is_pattern:   bool,
	fill_pattern:        ^raster.Tiling_Pattern_Desc,
	stroke_pattern:      ^raster.Tiling_Pattern_Desc,
	fill_shading_pat:    ^raster.Shading_Desc,
	stroke_shading_pat:  ^raster.Shading_Desc,
	fill_pat_matrix:     gfx.Matrix_2D,
	fill_pat_state:      ^Cached_ExtGState,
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
	pattern_jobs:       ^[dynamic]Pattern_Job,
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

	// Direct round-dot accumulator for zero-length round-cap strokes (ISO 32000-1 §8.5.3.2)
	// bypassing Ledger/SoA/BVH when no clips, groups, SMasks, patterns, or dashes are active.
	direct_dot_fb:          ^raster.Framebuffer,
	direct_dot_flushed:     ^bool,
	direct_dot_clear:       gfx.RGBA_F64,
	direct_dot_buf:         []f32,
	direct_dot_active:      bool,
	direct_dot_color:       gfx.RGBA_F64,
	direct_dot_min_x:       int,
	direct_dot_min_y:       int,
	direct_dot_max_x:       int,
	direct_dot_max_y:       int,
	direct_dot_ctm_valid:   bool,
	direct_dot_ctm:         gfx.Matrix_2D,
	direct_dot_lw:          f64,
	direct_dot_dev_r:       f64,
	direct_dot_unit_cov:    f32,
	direct_dot_conformal:   bool,
	direct_dot_s_valid:     bool,
	direct_dot_s_cs:        ^gfx.Color_Space,
	direct_dot_s_raw:       gfx.Color_Value,
	direct_dot_s_alpha:     f64,
	direct_dot_s_rgba:      gfx.RGBA_F64,
	direct_dot_f_valid:     bool,
	direct_dot_f_cs:        ^gfx.Color_Space,
	direct_dot_f_raw:       gfx.Color_Value,
	direct_dot_f_alpha:     f64,
	direct_dot_f_rgba:      gfx.RGBA_F64,
	direct_dot_clip_mask:   []u8,
	direct_dot_has_clip:    bool,
	direct_dot_clip_gen:    u64,
	saved_clips_gen:        u64,
	ledger_has_draws:       bool,
	direct_dot_consecutive: int,
	direct_dot_in_fallback: bool,
	build_clip_mask_fn:     proc(ctx: rawptr) -> bool,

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
	if eng.direct_dot_buf != nil {
		delete(eng.direct_dot_buf, alloc)
		eng.direct_dot_buf = nil
	}
	if eng.direct_dot_clip_mask != nil {
		delete(eng.direct_dot_clip_mask, alloc)
		eng.direct_dot_clip_mask = nil
	}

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
resolved_number :: proc(eng: ^Engine_Context, d: pdf.Dict, key: string) -> (f64, bool) {
	obj, found := pdf.dict_get(d, key)
	if !found { return 0, false }
	value, _, ok := resolve_to_arena(eng, obj)
	if !ok { return 0, false }
	return pdf.obj_as_f64(value)
}

@(private)
parse_cached_extgstate :: proc(eng: ^Engine_Context, d: pdf.Dict) -> Cached_ExtGState {
	c := Cached_ExtGState{}
	if lw, ok := resolved_number(eng, d, "LW"); ok {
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
	if ml, ok := resolved_number(eng, d, "ML"); ok {
		c.has_ml = true
		c.ml = ml
	}
	if fl, ok := resolved_number(eng, d, "FL"); ok {
		c.has_fl = true
		c.fl = fl
	}
	if ca_fill, ok := resolved_number(eng, d, "ca"); ok {
		c.has_ca_fill = true
		c.ca_fill = ca_fill
	}
	if ca_stroke, ok := resolved_number(eng, d, "CA"); ok {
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
			if eng.direct_dot_active {
				direct_dot_flush(eng)
			}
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
			eng.saved_clips_gen += 1
		}
	}
}

@(private)
direct_dot_ensure_fb_cleared :: proc(eng: ^Engine_Context) {
	if eng.direct_dot_fb == nil || eng.direct_dot_flushed == nil || eng.direct_dot_flushed^ {
		return
	}
	fb := eng.direct_dot_fb
	ca := f32(gfx.clamp01(eng.direct_dot_clear.a))
	cr := f32(gfx.clamp01(eng.direct_dot_clear.r))
	cg := f32(gfx.clamp01(eng.direct_dot_clear.g))
	cb := f32(gfx.clamp01(eng.direct_dot_clear.b))
	if fb.alpha_mode == .Premul_RGBA8 {
		cr *= ca; cg *= ca; cb *= ca
	}
	r8 := u8(clamp(math.round(cr * 255.0), 0.0, 255.0))
	g8 := u8(clamp(math.round(cg * 255.0), 0.0, 255.0))
	b8 := u8(clamp(math.round(cb * 255.0), 0.0, 255.0))
	a8 := u8(clamp(math.round(ca * 255.0), 0.0, 255.0))
	px32 := u32(r8) | (u32(g8) << 8) | (u32(b8) << 16) | (u32(a8) << 24)
	for y in 0..<fb.height {
		row := ([^]u32)(raw_data(fb.pixels[y * fb.stride:]))[:fb.width]
		for x in 0..<fb.width {
			row[x] = px32
		}
	}
	eng.direct_dot_flushed^ = true
}

@(private)
direct_dot_flush :: proc(eng: ^Engine_Context) {
	if eng == nil || !eng.direct_dot_active || eng.direct_dot_fb == nil || eng.direct_dot_buf == nil {
		return
	}
	eng.direct_dot_active = false
	fb := eng.direct_dot_fb
	w := fb.width
	h := fb.height
	x0 := max(eng.direct_dot_min_x, 0)
	y0 := max(eng.direct_dot_min_y, 0)
	x1 := min(eng.direct_dot_max_x, w)
	y1 := min(eng.direct_dot_max_y, h)
	if x1 <= x0 || y1 <= y0 {
		return
	}
	direct_dot_ensure_fb_cleared(eng)

	col := eng.direct_dot_color
	sr := f32(gfx.clamp01(col.r))
	sg := f32(gfx.clamp01(col.g))
	sb := f32(gfx.clamp01(col.b))
	obj_a := f32(gfx.clamp01(col.a))
	is_straight := fb.alpha_mode == .Straight_RGBA8
	inv_255 :: f32(1.0 / 255.0)

	buf := eng.direct_dot_buf
	#no_bounds_check for y in y0..<y1 {
		b_row := buf[y * w:]
		p_row := fb.pixels[y * fb.stride:]
		for x in x0..<x1 {
			cov := b_row[x]
			if cov <= 0.0 {
				continue
			}
			b_row[x] = 0.0
			if cov > 1.0 {
				cov = 1.0
			}
			sa := cov * obj_a
			if sa <= 0.0 {
				continue
			}
			p_off := x * 4
			if sa >= 0.999999 {
				p_row[p_off]     = u8(clamp(math.round(sr * 255.0), 0.0, 255.0))
				p_row[p_off + 1] = u8(clamp(math.round(sg * 255.0), 0.0, 255.0))
				p_row[p_off + 2] = u8(clamp(math.round(sb * 255.0), 0.0, 255.0))
				p_row[p_off + 3] = 255
			} else {
				inv := 1.0 - sa
				da := f32(p_row[p_off + 3]) * inv_255
				dr := f32(p_row[p_off]) * inv_255
				dg := f32(p_row[p_off + 1]) * inv_255
				db := f32(p_row[p_off + 2]) * inv_255
				if is_straight {
					dr *= da; dg *= da; db *= da
				}
				oa := sa + da * inv
				or := sr * sa + dr * inv
				og := sg * sa + dg * inv
				ob := sb * sa + db * inv
				if is_straight && oa > 1e-6 {
					inva := 1.0 / oa
					or *= inva; og *= inva; ob *= inva
				}
				p_row[p_off]     = u8(clamp(math.round(or * 255.0), 0.0, 255.0))
				p_row[p_off + 1] = u8(clamp(math.round(og * 255.0), 0.0, 255.0))
				p_row[p_off + 2] = u8(clamp(math.round(ob * 255.0), 0.0, 255.0))
				p_row[p_off + 3] = u8(clamp(math.round(oa * 255.0), 0.0, 255.0))
			}
		}
	}
	eng.direct_dot_min_x = w
	eng.direct_dot_min_y = h
	eng.direct_dot_max_x = 0
	eng.direct_dot_max_y = 0
}

@(private)
direct_dot_sync_clip :: proc(eng: ^Engine_Context) -> bool {
	if len(eng.saved_clips) == 0 {
		eng.direct_dot_has_clip = false
		eng.direct_dot_clip_gen = eng.saved_clips_gen
		return true
	}
	if eng.build_clip_mask_fn == nil {
		return false
	}
	if eng.direct_dot_clip_gen == eng.saved_clips_gen && eng.direct_dot_clip_mask != nil {
		eng.direct_dot_has_clip = true
		return true
	}
	if eng.direct_dot_active {
		direct_dot_flush(eng)
	}
	if !eng.build_clip_mask_fn(eng.flush_ctx) {
		return false
	}
	eng.direct_dot_clip_gen = eng.saved_clips_gen
	eng.direct_dot_has_clip = true
	return true
}

@(private)
direct_dot_stamp_pixel :: #force_inline proc "contextless" (eng: ^Engine_Context, buf: []f32, idx: int, c_in: f32) {
	c := c_in
	if eng.direct_dot_has_clip {
		m := eng.direct_dot_clip_mask[idx]
		if m == 0 {
			return
		}
		if m < 255 {
			c *= f32(m) * f32(1.0 / 255.0)
		}
	}
	v := buf[idx] + c
	buf[idx] = 1.0 if v > 1.0 else v
}

@(private)
direct_dot_prepare_target :: proc(eng: ^Engine_Context, col: gfx.RGBA_F64) -> (buf: []f32, w, h: int, ok: bool) {
	fb := eng.direct_dot_fb
	w = fb.width
	h = fb.height
	if !direct_dot_sync_clip(eng) {
		return nil, 0, 0, false
	}
	// Hysteresis: never ping-pong flush an active ledger for occasional dots/rects.
	// Once 64 consecutive direct-eligible dots/rects arrive, flush once and switch to direct mode.
	if eng.ledger_has_draws {
		eng.direct_dot_consecutive += 1
		if eng.direct_dot_consecutive < 64 {
			eng.direct_dot_in_fallback = true
			return nil, 0, 0, false
		}
		if !eng.flush_fn(eng.flush_ctx) {
			return nil, 0, 0, false
		}
		eng.direct_dot_consecutive = 0
	}
	if eng.direct_dot_buf == nil {
		if w <= 0 || h <= 0 || w * h > 16 * 1024 * 1024 {
			return nil, 0, 0, false
		}
		new_buf, berr := make([]f32, w * h, eng.allocator)
		if berr != nil {
			return nil, 0, 0, false
		}
		eng.direct_dot_buf = new_buf
		eng.direct_dot_min_x = w
		eng.direct_dot_min_y = h
		eng.direct_dot_max_x = 0
		eng.direct_dot_max_y = 0
	}
	if eng.direct_dot_active && eng.direct_dot_color != col {
		direct_dot_flush(eng)
	}
	if !eng.direct_dot_active {
		eng.direct_dot_color = col
		eng.direct_dot_active = true
	}
	return eng.direct_dot_buf, w, h, true
}

@(private)
try_direct_round_dot :: proc(eng: ^Engine_Context, p0: gfx.Vec2) -> bool {
	fb := eng.direct_dot_fb
	if fb == nil || eng.tile_ledger != nil || eng.sink != nil || eng.flush_fn == nil {
		return false
	}
	if eng.group_depth > 0 || eng.smask_depth > 0 || len(eng.active_patterns) > 0 ||
	   eng.pending_clip != .None || eng.oc_hidden_depth > 0 || eng.in_type3_d1 {
		return false
	}
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	if ef.stroke_is_pattern || ef.has_smask {
		return false
	}
	gs := gfx.gstate_current(&eng.gstate_stack)
	if gs.line_cap != .Round || gs.dash_count > 0 || gs.blend_mode != .Normal || gs.alpha_is_shape {
		return false
	}

	if !eng.direct_dot_ctm_valid ||
	   eng.direct_dot_ctm.a != gs.ctm.a || eng.direct_dot_ctm.b != gs.ctm.b ||
	   eng.direct_dot_ctm.c != gs.ctm.c || eng.direct_dot_ctm.d != gs.ctm.d ||
	   eng.direct_dot_ctm.e != gs.ctm.e || eng.direct_dot_ctm.f != gs.ctm.f ||
	   eng.direct_dot_lw != gs.line_width {
		ctm := gs.ctm
		eng.direct_dot_ctm = ctm
		eng.direct_dot_lw = gs.line_width
		eng.direct_dot_ctm_valid = true
		hairline := gs.line_width <= 0.0
		sx := math.hypot(ctm.a, ctm.b)
		sy := math.hypot(ctm.c, ctm.d)
		dot_ab := ctm.a * ctm.c + ctm.b * ctm.d
		conformal := hairline || (sx > 1e-12 && abs(sx - sy) <= 1e-6 * max(sx, sy) && abs(dot_ab) <= 1e-6 * sx * sy)
		eng.direct_dot_conformal = conformal
		if conformal {
			scale := max(gfx.matrix_max_scale(ctm), 1e-12)
			dr := 0.5 if hairline else 0.5 * gs.line_width * scale
			eng.direct_dot_dev_r = dr
			eng.direct_dot_unit_cov = f32(min(1.0, (2.0 * dr) * (2.0 * dr) * (math.PI * 0.25))) if dr <= 0.5 else 1.0
		}
	}
	if !eng.direct_dot_conformal {
		return false
	}
	dr := eng.direct_dot_dev_r
	if dr <= 0.0 {
		return true
	}

	col: gfx.RGBA_F64
	if eng.direct_dot_s_valid && eng.direct_dot_s_cs == gs.stroke_cs &&
	   eng.direct_dot_s_alpha == gs.alpha_stroke &&
	   eng.direct_dot_s_raw.count == gs.stroke_color.count &&
	   eng.direct_dot_s_raw.components[0] == gs.stroke_color.components[0] &&
	   eng.direct_dot_s_raw.components[1] == gs.stroke_color.components[1] &&
	   eng.direct_dot_s_raw.components[2] == gs.stroke_color.components[2] &&
	   eng.direct_dot_s_raw.components[3] == gs.stroke_color.components[3] &&
	   gs.stroke_color.count <= 4 {
		col = eng.direct_dot_s_rgba
	} else {
		col = gfx.gstate_resolve_stroke_rgba(gs)
		if gs.stroke_color.count <= 4 {
			eng.direct_dot_s_valid = true
			eng.direct_dot_s_cs = gs.stroke_cs
			eng.direct_dot_s_raw = gs.stroke_color
			eng.direct_dot_s_alpha = gs.alpha_stroke
			eng.direct_dot_s_rgba = col
		}
	}
	if col.a <= 0.0 {
		return true
	}
	buf, w, h, ok_t := direct_dot_prepare_target(eng, col)
	if !ok_t {
		return false
	}

	ctm := gs.ctm
	cx := ctm.a * p0.x + ctm.c * p0.y + ctm.e
	cy := ctm.b * p0.x + ctm.d * p0.y + ctm.f
	if !gfx.is_finite_f64(cx) || !gfx.is_finite_f64(cy) {
		return true
	}

	// Ultra-fast single-pixel interior dot path (exact match to stamp_round_dot_cov).
	if dr <= 0.5 {
		if cx >= 0.0 && cy >= 0.0 {
			px := int(cx)
			py := int(cy)
			if px < w && py < h && cx - dr >= f64(px) && cx + dr <= f64(px + 1) && cy - dr >= f64(py) && cy + dr <= f64(py + 1) {
				direct_dot_stamp_pixel(eng, buf, py * w + px, eng.direct_dot_unit_cov)
				if px < eng.direct_dot_min_x { eng.direct_dot_min_x = px }
				if py < eng.direct_dot_min_y { eng.direct_dot_min_y = py }
				if px + 1 > eng.direct_dot_max_x { eng.direct_dot_max_x = px + 1 }
				if py + 1 > eng.direct_dot_max_y { eng.direct_dot_max_y = py + 1 }
				return true
			}
		}
		x0 := max(int(math.floor(cx - dr)), 0)
		x1 := min(int(math.ceil(cx + dr)), w)
		y0 := max(int(math.floor(cy - dr)), 0)
		y1 := min(int(math.ceil(cy + dr)), h)
		if x1 <= x0 || y1 <= y0 {
			return true
		}
		if x0 < eng.direct_dot_min_x { eng.direct_dot_min_x = x0 }
		if y0 < eng.direct_dot_min_y { eng.direct_dot_min_y = y0 }
		if x1 > eng.direct_dot_max_x { eng.direct_dot_max_x = x1 }
		if y1 > eng.direct_dot_max_y { eng.direct_dot_max_y = y1 }
		#no_bounds_check for py_i in y0..<y1 {
			fy := max(min(cy + dr, f64(py_i + 1)) - max(cy - dr, f64(py_i)), 0.0)
			if fy <= 0.0 { continue }
			row_off := py_i * w
			for px_i in x0..<x1 {
				fx := max(min(cx + dr, f64(px_i + 1)) - max(cx - dr, f64(px_i)), 0.0)
				if fx <= 0.0 { continue }
				c := f32(min(1.0, fx * fy * (math.PI * 0.25)))
				direct_dot_stamp_pixel(eng, buf, row_off + px_i, c)
			}
		}
		return true
	}

	r_out := dr + 0.5
	r_in := max(dr - 0.5, 0.0)
	r_in_sq := r_in * r_in
	r_out_sq := r_out * r_out
	x0 := max(int(math.floor(cx - r_out)), 0)
	x1 := min(int(math.ceil(cx + r_out)), w)
	y0 := max(int(math.floor(cy - r_out)), 0)
	y1 := min(int(math.ceil(cy + r_out)), h)
	if x1 <= x0 || y1 <= y0 {
		return true
	}
	if x0 < eng.direct_dot_min_x { eng.direct_dot_min_x = x0 }
	if y0 < eng.direct_dot_min_y { eng.direct_dot_min_y = y0 }
	if x1 > eng.direct_dot_max_x { eng.direct_dot_max_x = x1 }
	if y1 > eng.direct_dot_max_y { eng.direct_dot_max_y = y1 }
	#no_bounds_check for py_i in y0..<y1 {
		dy := f64(py_i) + 0.5 - cy
		dy2 := dy * dy
		row_off := py_i * w
		for px_i in x0..<x1 {
			dx := f64(px_i) + 0.5 - cx
			d2 := dx * dx + dy2
			if d2 <= r_in_sq {
				direct_dot_stamp_pixel(eng, buf, row_off + px_i, 1.0)
			} else if d2 < r_out_sq {
				c := f32(clamp(r_out - math.sqrt(d2), 0.0, 1.0))
				direct_dot_stamp_pixel(eng, buf, row_off + px_i, c)
			}
		}
	}
	return true
}

@(private)
try_direct_round_dot_seg :: proc(eng: ^Engine_Context, p0, p1: gfx.Vec2) -> bool {
	if p0.x == p1.x && p0.y == p1.y {
		return try_direct_round_dot(eng, p0)
	}
	fb := eng.direct_dot_fb
	if fb == nil || eng.tile_ledger != nil || eng.sink != nil || eng.flush_fn == nil {
		return false
	}
	gs := gfx.gstate_current(&eng.gstate_stack)
	ctm := gs.ctm
	dx0 := ctm.a * p0.x + ctm.c * p0.y + ctm.e
	dy0 := ctm.b * p0.x + ctm.d * p0.y + ctm.f
	dx1 := ctm.a * p1.x + ctm.c * p1.y + ctm.e
	dy1 := ctm.b * p1.x + ctm.d * p1.y + ctm.f
	seg_dx := dx1 - dx0
	seg_dy := dy1 - dy0
	// Only treat sub-0.05 px segments as dots (max geometric deviation < 0.025 px).
	if seg_dx * seg_dx + seg_dy * seg_dy > 0.0025 {
		return false
	}
	return try_direct_round_dot(eng, gfx.Vec2{0.5 * (p0.x + p1.x), 0.5 * (p0.y + p1.y)})
}

@(private)
try_direct_rect_fill :: proc(eng: ^Engine_Context, p: raster.Path) -> bool {
	fb := eng.direct_dot_fb
	if fb == nil || eng.tile_ledger != nil || eng.sink != nil || eng.flush_fn == nil {
		return false
	}
	if eng.group_depth > 0 || eng.smask_depth > 0 || len(eng.active_patterns) > 0 ||
	   eng.pending_clip != .None || eng.oc_hidden_depth > 0 || eng.in_type3_d1 {
		return false
	}
	ef := &eng.eng_frames[len(eng.eng_frames) - 1]
	if ef.fill_is_pattern || ef.has_smask {
		return false
	}
	gs := gfx.gstate_current(&eng.gstate_stack)
	if gs.blend_mode != .Normal || gs.alpha_is_shape {
		return false
	}
	ctm := gs.ctm
	if abs(ctm.b) > 1e-12 || abs(ctm.c) > 1e-12 {
		return false
	}
	nv := len(p.verbs)
	np := len(p.points)
	if np < 4 || p.verbs[0] != .Move_To || p.verbs[1] != .Line_To || p.verbs[2] != .Line_To || p.verbs[3] != .Line_To {
		return false
	}
	if nv == 4 && np == 4 {
		// Implicit close on f (ISO 32000-1 §8.5.3.3)
	} else if nv == 5 && np == 4 && p.verbs[4] == .Close {
		// Explicit h f or re f
	} else if nv == 5 && np == 5 && p.verbs[4] == .Line_To &&
	          abs(p.points[4].x - p.points[0].x) <= 1e-12 && abs(p.points[4].y - p.points[0].y) <= 1e-12 {
		// Explicit closing l f
	} else if nv == 6 && np == 5 && p.verbs[4] == .Line_To && p.verbs[5] == .Close &&
	          abs(p.points[4].x - p.points[0].x) <= 1e-12 && abs(p.points[4].y - p.points[0].y) <= 1e-12 {
		// Explicit closing l h f
	} else {
		return false
	}
	p0, p1, p2, p3 := p.points[0], p.points[1], p.points[2], p.points[3]
	is_r := (abs(p0.y - p1.y) <= 1e-12 && abs(p1.x - p2.x) <= 1e-12 && abs(p2.y - p3.y) <= 1e-12 && abs(p3.x - p0.x) <= 1e-12) ||
	        (abs(p0.x - p1.x) <= 1e-12 && abs(p1.y - p2.y) <= 1e-12 && abs(p2.x - p3.x) <= 1e-12 && abs(p3.y - p0.y) <= 1e-12)
	if !is_r {
		return false
	}
	dx0 := ctm.a * p0.x + ctm.e
	dx1 := ctm.a * p2.x + ctm.e
	dy0 := ctm.d * p0.y + ctm.f
	dy1 := ctm.d * p2.y + ctm.f
	if dx1 < dx0 { dx0, dx1 = dx1, dx0 }
	if dy1 < dy0 { dy0, dy1 = dy1, dy0 }
	if !gfx.is_finite_f64(dx0) || !gfx.is_finite_f64(dx1) || !gfx.is_finite_f64(dy0) || !gfx.is_finite_f64(dy1) {
		return false
	}
	if (dx1 - dx0) > 4.0 || (dy1 - dy0) > 4.0 {
		return false
	}
	col: gfx.RGBA_F64
	if eng.direct_dot_f_valid && eng.direct_dot_f_cs == gs.fill_cs &&
	   eng.direct_dot_f_alpha == gs.alpha_fill &&
	   eng.direct_dot_f_raw.count == gs.fill_color.count &&
	   eng.direct_dot_f_raw.components[0] == gs.fill_color.components[0] &&
	   eng.direct_dot_f_raw.components[1] == gs.fill_color.components[1] &&
	   eng.direct_dot_f_raw.components[2] == gs.fill_color.components[2] &&
	   eng.direct_dot_f_raw.components[3] == gs.fill_color.components[3] &&
	   gs.fill_color.count <= 4 {
		col = eng.direct_dot_f_rgba
	} else {
		col = gfx.gstate_resolve_fill_rgba(gs)
		if gs.fill_color.count <= 4 {
			eng.direct_dot_f_valid = true
			eng.direct_dot_f_cs = gs.fill_cs
			eng.direct_dot_f_raw = gs.fill_color
			eng.direct_dot_f_alpha = gs.alpha_fill
			eng.direct_dot_f_rgba = col
		}
	}
	if col.a <= 0.0 || dx1 <= dx0 || dy1 <= dy0 {
		return true
	}
	buf, w, h, ok_t := direct_dot_prepare_target(eng, col)
	if !ok_t {
		return false
	}
	// Ultra-fast single-pixel rect fast path (skips math.floor/ceil).
	if dx0 >= 0.0 && dy0 >= 0.0 {
		px := int(dx0)
		py := int(dy0)
		if px < w && py < h && dx1 <= f64(px + 1) && dy1 <= f64(py + 1) {
			direct_dot_stamp_pixel(eng, buf, py * w + px, f32((dx1 - dx0) * (dy1 - dy0)))
			if px < eng.direct_dot_min_x { eng.direct_dot_min_x = px }
			if py < eng.direct_dot_min_y { eng.direct_dot_min_y = py }
			if px + 1 > eng.direct_dot_max_x { eng.direct_dot_max_x = px + 1 }
			if py + 1 > eng.direct_dot_max_y { eng.direct_dot_max_y = py + 1 }
			return true
		}
	}
	x0 := max(int(math.floor(dx0)), 0)
	x1 := min(int(math.ceil(dx1)), w)
	y0 := max(int(math.floor(dy0)), 0)
	y1 := min(int(math.ceil(dy1)), h)
	if x1 <= x0 || y1 <= y0 {
		return true
	}
	if x0 < eng.direct_dot_min_x { eng.direct_dot_min_x = x0 }
	if y0 < eng.direct_dot_min_y { eng.direct_dot_min_y = y0 }
	if x1 > eng.direct_dot_max_x { eng.direct_dot_max_x = x1 }
	if y1 > eng.direct_dot_max_y { eng.direct_dot_max_y = y1 }
	#no_bounds_check for py_i in y0..<y1 {
		fy := max(min(dy1, f64(py_i + 1)) - max(dy0, f64(py_i)), 0.0)
		if fy <= 0.0 { continue }
		row_off := py_i * w
		for px_i in x0..<x1 {
			fx := max(min(dx1, f64(px_i + 1)) - max(dx0, f64(px_i)), 0.0)
			if fx <= 0.0 { continue }
			direct_dot_stamp_pixel(eng, buf, row_off + px_i, f32(fx * fy))
		}
	}
	return true
}

@(private)
engine_maybe_flush_ledger :: proc(eng: ^Engine_Context) {
	if eng.direct_dot_active {
		direct_dot_flush(eng)
	}
	if eng.flush_fn == nil || eng.ledger == nil || eng.ledger.arena == nil {
		return
	}
	if eng.group_depth > 0 || eng.smask_depth > 0 || len(eng.active_patterns) > 0 || eng.text_state.in_tk_group || len(eng.saved_clips) > 32 {
		return
	}
	if len(eng.eng_frames) > 0 && eng.eng_frames[len(eng.eng_frames) - 1].smask_id != 0 {
		return
	}
	if eng.ledger.prim_count < 100_000 && common.page_ir_arena_used(eng.ledger.arena) < 12 * mem.Megabyte {
		return
	}
	_ = eng.flush_fn(eng.flush_ctx)
}

@(private)
emit_ir_group_begin :: proc(eng: ^Engine_Context, isolated, knockout: bool, alpha: f64, bm: gfx.Blend_Mode, bbox: common.Rect) {
	if !ir_is_unified(eng) {
		return
	}
	if eng.direct_dot_active {
		direct_dot_flush(eng)
	}
	if gid, gerr := ir.ledger_add_group(eng.ledger, ir.Group_Desc{
		isolated   = isolated,
		knockout   = knockout,
		alpha      = f32(alpha),
		blend_mode = gfx_to_ir_blend_mode(bm),
		bbox       = bbox,
	}); gerr == .None {
		_, _, _ = ir.ledger_emit_group_begin(eng.ledger, gid, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1])
		eng.ledger_has_draws = true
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
	if eng.direct_dot_active {
		direct_dot_flush(eng)
	}
	_, _, _ = ir.ledger_emit_smask_begin(eng.ledger, sm_id)
	eng.ledger_has_draws = true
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
	if eng.direct_dot_active {
		direct_dot_flush(eng)
	}
	_, _, _ = ir.ledger_add_primitive(eng.ledger, .Shading, dev_bb, sh_id, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1], style_id, ir.SEMANTIC_NONE, flags, ctm_id)
	eng.ledger_has_draws = true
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
	if eng.direct_dot_active {
		direct_dot_flush(eng)
	}
	_, _, _ = ir.ledger_add_primitive(eng.ledger, .Fill_Pattern, dev_bb, pat_id, eng.ir_clip_stack[len(eng.ir_clip_stack) - 1], style_id, ir.SEMANTIC_NONE, flags, ctm_id)
	eng.ledger_has_draws = true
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
				if eng.direct_dot_active {
					direct_dot_flush(eng)
				}
				pop(&eng.saved_clips)
				eng.saved_clips_gen += 1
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
	if eng.direct_dot_active {
		direct_dot_flush(eng)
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
			dev_bb = common.rect_transform_bounds(m_ir, path_rect, allow_degenerate = true)
			have_dev_bb = true
			test_bb := dev_bb
			if kind == .Path_Stroke {
				scale := max(gfx.matrix_max_scale(ctm), 1.0)
				w := max(gs.line_width, 1.0)
				miter := max(gs.miter_limit, 1.5 if gs.line_cap == .Square else 1.0)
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
	mode := gs.blend_mode
	ef := &eng.eng_frames[len(eng.eng_frames)-1]
	if ef.cmyk_group && kind == .Path_Fill && fill_override == nil &&
	   gs.fill_cs == &gfx.DEVICE_CMYK_CS && gs.fill_color.count == 4 &&
	   gs.alpha_fill == 1 && !gs.alpha_is_shape && !ef.has_smask && gfx.blend_mode_is_separable(mode) {
		// ISO 32000-1 §11.3.5.1. On a fully covered rectangle the
		// backdrop is constant, so no per-pixel ink buffer is needed.
		r, rect := raster.is_axis_aligned_rect_path(p, ctm)
		known := ef.cmyk_opaque && ef.cmyk_after == eng.ledger.prim_count &&
		         r.x0 >= ef.cmyk_rect.x0 && r.y0 >= ef.cmyk_rect.y0 &&
		         r.x1 <= ef.cmyk_rect.x1 && r.y1 <= ef.cmyk_rect.y1
		if rect && (mode == .Normal || known) && r.x0 == math.floor(r.x0) && r.y0 == math.floor(r.y0) &&
		   r.x1 == math.floor(r.x1) && r.y1 == math.floor(r.y1) {
			for &ink, i in ef.cmyk_inks {
				src := gfx.clamp01(gs.fill_color.components[i])
				ink = src if mode == .Normal else 1-gfx.blend_channel(mode, 1-ink, 1-src)
			}
			ef.cmyk_opaque, ef.cmyk_rect = true, r
			ef.cmyk_after = eng.ledger.prim_count+1
			fill_c = gfx.color_to_srgb_rgba(gs.fill_cs, gfx.color_value_slice(ef.cmyk_inks[:]), 1)
			mode = .Normal
		}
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
		blend_mode     = gfx_to_ir_blend_mode(mode),
		flatness       = gs.flatness,
		alpha_is_shape = gs.alpha_is_shape,
	})
	if err_s != .None {
		return
	}
	if !have_dev_bb {
		dev_bb = common.rect_transform_bounds(m_ir, path_rect, allow_degenerate = true)
	}
	if kind == .Path_Stroke || kind == .Path_Fill_Stroke {
		scale := gfx.matrix_max_scale(ctm)
		dev_w := max(gs.line_width * scale, 1.0)
		miter := max(gs.miter_limit, 1.5 if gs.line_cap == .Square else 1.0)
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
	eng.ledger_has_draws = true
	if eng.direct_dot_in_fallback {
		eng.direct_dot_in_fallback = false
	} else {
		eng.direct_dot_consecutive = 0
	}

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

// Independent line subpaths in a single stroke form a union. Remove
// repeated segments before splitting into paint operations, otherwise
// fractional edge coverage is applied once per chunk.
@(private)
unique_stroke_lines :: proc(p: raster.Path) -> raster.Path {
	if len(p.points) != len(p.verbs) || len(p.verbs)%2 != 0 { return p }
	for v, i in p.verbs {
		if v != (.Move_To if i%2 == 0 else .Line_To) { return p }
	}
	seen := make(map[[2]gfx.Vec2]bool)
	defer delete(seen)
	n := 0
	for i := 0; i < len(p.points); i += 2 {
		line := [2]gfx.Vec2{p.points[i], p.points[i+1]}
		if line in seen { continue }
		// Keep memory bounded on paths made entirely of distinct segments.
		if len(seen) < 65_536 { seen[line] = true }
		p.points[n], p.points[n+1] = line[0], line[1]
		n += 2
	}
	return {verbs = p.verbs[:n], points = p.points[:n]}
}

@(private)
clip_is_rect_collection :: proc(p: raster.Path) -> bool {
	if len(p.verbs)%5 != 0 || len(p.points) != len(p.verbs)/5*4 { return false }
	for i := 0; i < len(p.verbs); i += 5 {
		j := i/5*4
		if p.verbs[i] != .Move_To || p.verbs[i+1] != .Line_To || p.verbs[i+2] != .Line_To ||
		   p.verbs[i+3] != .Line_To || p.verbs[i+4] != .Close { return false }
		a, b, c, d := p.points[j], p.points[j+1], p.points[j+2], p.points[j+3]
		if a.y != b.y || b.x != c.x || c.y != d.y || d.x != a.x { return false }
	}
	return true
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
					alpha, mode, ais := gs.alpha_fill, gs.blend_mode, gs.alpha_is_shape
					if state := ef.fill_pat_state; state != nil {
						if state.has_bm { mode = state.bm }
						if state.has_ca_fill { alpha = gfx.clamp01(state.ca_fill) }
						if state.has_ais { ais = state.ais }
					}
					emit_ir_shading_draw(eng, ef.fill_shading_pat, gs.ctm, alpha, mode, ais, p, ir.Fill_Rule(rule), true, true, pat_ctm, gs.flatness)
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
					emit_chunked_stroke_path(eng, unique_stroke_lines(p), gs, gs.ctm)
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
		if !do_fill && !do_stroke && len(p.verbs) > MAX_CLIP_VERBS && !clip_is_rect_collection(p) {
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
	dot_storage: []Dot_Hit
	defer if dot_storage != nil { delete(dot_storage, eng.allocator) }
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

	push_int_unchecked :: #force_inline proc "contextless" (ops: ^[dynamic]Content_Token, iv: i64) {
		raw := (^runtime.Raw_Dynamic_Array)(ops)
		if raw.len < MAX_OPERAND_STACK && raw.len < raw.cap {
			dst := &(([^]Content_Token)(raw.data))[raw.len]
			dst.kind = .Int
			dst.int_val = iv
			raw.len += 1
		}
	}

	push_real_unchecked :: #force_inline proc "contextless" (ops: ^[dynamic]Content_Token, rv: f64) {
		raw := (^runtime.Raw_Dynamic_Array)(ops)
		if raw.len < MAX_OPERAND_STACK && raw.len < raw.cap {
			dst := &(([^]Content_Token)(raw.data))[raw.len]
			dst.kind = .Real
			dst.real_val = rv
			raw.len += 1
		}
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
					if !seen_dot {
						iv := -i64(mant) if neg else i64(mant)
						push_int_unchecked(&f.operands, iv)
					} else {
						rv := f64(mant) / FAST_POW10_F64[frac_dig]
						push_real_unchecked(&f.operands, -rv if neg else rv)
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
						// Hot inline execution for path-construction ops (m, l, h) when visible
						if eng.oc_hidden_depth == 0 && !f.tok_arena_dirty && eng.pending_clip == .None {
							ops_raw := (^runtime.Raw_Dynamic_Array)(&f.operands)
							ops_ptr := ([^]Content_Token)(ops_raw.data)
							n_op := ops_raw.len
							if b0 == 'm' && n_op >= 2 {
								x, ok0 := tok_num(ops_ptr[n_op - 2])
								y, ok1 := tok_num(ops_ptr[n_op - 1])
								if ok0 && ok1 {
									if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
										raster.path_move_to(&eng.path_builder, x, y)
									}
									eng.cur_pt = {x, y}
									eng.subpath_start = {x, y}
									eng.has_cur_pt = true
									ops_raw.len = 0
									pos += 1
									f.csr.token_count += 1
									continue
								}
							} else if b0 == 'l' && n_op >= 2 && eng.has_cur_pt {
								x, ok0 := tok_num(ops_ptr[n_op - 2])
								y, ok1 := tok_num(ops_ptr[n_op - 1])
								if ok0 && ok1 {
									if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
										raster.path_line_to(&eng.path_builder, x, y)
									}
									eng.cur_pt = {x, y}
									ops_raw.len = 0
									pos += 1
									f.csr.token_count += 1
									continue
								}
							} else if b0 == 'h' {
								if len(eng.path_builder.verbs) <= MAX_PATH_VERBS {
									raster.path_close(&eng.path_builder)
								}
								eng.cur_pt = eng.subpath_start
								ops_raw.len = 0
								pos += 1
								f.csr.token_count += 1
								continue
							} else if b0 == 'S' && eng.direct_dot_fb != nil {
								pb_v := eng.path_builder.verbs
								pb_p := eng.path_builder.points
								if len(pb_v) == 2 && pb_v[0] == .Move_To && pb_v[1] == .Line_To && len(pb_p) >= 2 {
									if try_direct_round_dot_seg(eng, pb_p[0], pb_p[1]) {
										raster.path_builder_reset(&eng.path_builder)
										eng.has_cur_pt = false
										ops_raw.len = 0
										pos += 1
										f.csr.token_count += 1
										if lim <= STREAM_CHUNK_BYTES {
											pos += consume_dot_run(eng, src[pos:lim], &f.csr.token_count, &dot_storage)
										}
										continue
									}
								}
							} else if b0 == 'f' && eng.direct_dot_fb != nil {
								if try_direct_rect_fill(eng, raster.path_builder_as_path(&eng.path_builder)) {
									raster.path_builder_reset(&eng.path_builder)
									eng.has_cur_pt = false
									ops_raw.len = 0
									pos += 1
									f.csr.token_count += 1
									continue
								}
							}
						}
						f.csr.kw_scratch[0] = b0
						inline_op_len = 1
						pos += 1
						f.csr.token_count += 1
						break
					}
					if pos + 2 < lim && PDF_CHAR_CLASS[src[pos + 1]] == 0 && PDF_CHAR_CLASS[src[pos + 2]] != 0 {
						b1 := src[pos + 1]
						if b0 == 'r' && b1 == 'e' && eng.oc_hidden_depth == 0 && !f.tok_arena_dirty && eng.pending_clip == .None {
							ops_raw := (^runtime.Raw_Dynamic_Array)(&f.operands)
							ops_ptr := ([^]Content_Token)(ops_raw.data)
							n_op := ops_raw.len
							if n_op >= 4 {
								x, ok0 := tok_num(ops_ptr[n_op - 4])
								y, ok1 := tok_num(ops_ptr[n_op - 3])
								w, ok2 := tok_num(ops_ptr[n_op - 2])
								h, ok3 := tok_num(ops_ptr[n_op - 1])
								if ok0 && ok1 && ok2 && ok3 {
									if len(eng.path_builder.verbs) < MAX_PATH_VERBS {
										raster.path_rect(&eng.path_builder, x, y, w, h)
									}
									eng.cur_pt = {x, y}
									eng.subpath_start = {x, y}
									eng.has_cur_pt = true
									ops_raw.len = 0
									pos += 2
									f.csr.token_count += 1
									continue
								}
							}
						}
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
					ef.fill_pat_state = nil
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
			ef.fill_pat_state = nil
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
									if state, has_state := pdf.dict_get(pd, "ExtGState"); has_state {
										obj, _, ok := resolve_to_arena(eng, state)
										if dict, valid := obj.(pdf.Dict); ok && valid {
											ef.fill_pat_state = new(Cached_ExtGState, eng.arena_alloc)
											ef.fill_pat_state^ = parse_cached_extgstate(eng, dict)
										}
									}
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
