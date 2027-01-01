package haydee_ir

import "core:math"
import "core:mem"
import common "../common"

// Compact SOA Tile-Bucketed Display Ledger (ADR-004).
// All memory is strictly bounded inside `common.Page_IR_Arena`.

PRIMS_PER_CHUNK       :: 256
PATHS_PER_CHUNK       :: 256
CLIPS_PER_CHUNK       :: 256
STYLES_PER_CHUNK      :: 128
CTMS_PER_CHUNK        :: 256
GLYPH_RUNS_PER_CHUNK  :: 256
SEMANTICS_PER_CHUNK   :: 256
IMAGES_PER_CHUNK      :: 128
SHADINGS_PER_CHUNK    :: 128
PATTERNS_PER_CHUNK    :: 128
SMASKS_PER_CHUNK      :: 128
GROUPS_PER_CHUNK      :: 128

VERBS_PER_CHUNK       :: 2048
POINTS_PER_CHUNK      :: 2048
DASHES_PER_CHUNK      :: 512
GLYPHS_PER_CHUNK      :: 2048

BUCKET_BLOCK_CAP      :: 60
DEFAULT_MAX_TILES     :: 262_144

CLIP_NONE     :: u32(0)
STYLE_NONE    :: u32(0)
SEMANTIC_NONE :: u32(0)
CTM_IDENTITY  :: u32(0)
SMASK_NONE    :: u32(0)

IR_Error :: enum u8 {
	None = 0,
	Out_Of_Budget,
	Invalid_Argument,
	Grid_Overflow,
	Index_Overflow,
}

Primitive_Kind :: enum u8 {
	Path_Fill = 0,
	Path_Stroke,
	Path_Fill_Stroke,
	Glyph_Run,
	Image,
	Shading,
	Begin_Group,
	End_Group,
	Fill_Pattern,
	Clip_Path,
	Save_State,
	Restore_State,
	Begin_SMask,
	End_SMask,
	Clear_SMask,
}

Primitive_Flag :: enum u8 {
	Non_Zero_Fill = 0, // if unset for fill, uses Even-Odd
	Clip_Dirty,
	Force_Emit,
	Alpha_Is_Shape,
	Has_Shading_Shape,
	Has_Pattern_Base_CTM,
}
Primitive_Flags :: distinct bit_set[Primitive_Flag; u8]

Fill_Rule :: enum u8 {
	Non_Zero = 0,
	Even_Odd,
}

Line_Cap :: enum u8 {
	Butt   = 0,
	Round  = 1,
	Square = 2,
}

Line_Join :: enum u8 {
	Miter = 0,
	Round = 1,
	Bevel = 2,
}

// All 16 ISO 32000-1 §11.3.5 PDF blend modes.
Blend_Mode :: enum u8 {
	Normal = 0,
	Multiply,
	Screen,
	Overlay,
	Darken,
	Lighten,
	Color_Dodge,
	Color_Burn,
	Hard_Light,
	Soft_Light,
	Difference,
	Exclusion,
	Hue,
	Saturation,
	Color,
	Luminosity,
}

Path_Verb :: enum u8 {
	Move_To = 0,
	Line_To,
	Quad_To,
	Cubic_To,
	Close,
}

// -----------------------------------------------------------------------------
// SOA Chunk Structures
// -----------------------------------------------------------------------------

Primitive_Chunk :: struct {
	kinds:        [PRIMS_PER_CHUNK]Primitive_Kind,
	flags:        [PRIMS_PER_CHUNK]Primitive_Flags,
	bboxes:       [PRIMS_PER_CHUNK]common.Rect,
	clip_ids:     [PRIMS_PER_CHUNK]u32,
	style_ids:    [PRIMS_PER_CHUNK]u32,
	ctm_ids:      [PRIMS_PER_CHUNK]u32,
	payload_ids:  [PRIMS_PER_CHUNK]u32,
	semantic_ids: [PRIMS_PER_CHUNK]u32,
	z_orders:     [PRIMS_PER_CHUNK]u32,
}

Primitive_View :: struct {
	id:          u32,
	kind:        Primitive_Kind,
	flags:       Primitive_Flags,
	bbox:        common.Rect,
	clip_id:     u32,
	style_id:    u32,
	ctm_id:      u32,
	payload_id:  u32,
	semantic_id: u32,
	z_order:     u32,
}

CTM_Chunk :: struct {
	matrices: [CTMS_PER_CHUNK]common.Matrix,
}

SMask_Kind :: enum u8 {
	Alpha      = 0,
	Luminosity = 1,
}

SMask_Desc :: struct {
	kind:         SMask_Kind,
	has_bc:       bool,
	bc:           [3]f64,
	tr_proc:      rawptr,
	tr_user_data: rawptr,
}

SMask_Chunk :: struct {
	kinds:         [SMASKS_PER_CHUNK]SMask_Kind,
	has_bcs:       [SMASKS_PER_CHUNK]bool,
	bcs:           [SMASKS_PER_CHUNK][3]f64,
	tr_procs:      [SMASKS_PER_CHUNK]rawptr,
	tr_user_datas: [SMASKS_PER_CHUNK]rawptr,
}

Pattern_Draw_Desc :: struct {
	pattern_ptr:  rawptr,
	path_id:      u32,
	rule:         Fill_Rule,
	has_base_ctm: bool,
	base_ctm:     common.Matrix,
}

Pattern_Draw_Chunk :: struct {
	pattern_ptrs:  [PATTERNS_PER_CHUNK]rawptr,
	path_ids:      [PATTERNS_PER_CHUNK]u32,
	rules:         [PATTERNS_PER_CHUNK]Fill_Rule,
	has_base_ctms: [PATTERNS_PER_CHUNK]bool,
	base_ctms:     [PATTERNS_PER_CHUNK]common.Matrix,
}

Path_Chunk :: struct {
	verb_offsets:  [PATHS_PER_CHUNK]u32,
	verb_counts:   [PATHS_PER_CHUNK]u32,
	point_offsets: [PATHS_PER_CHUNK]u32,
	point_counts:  [PATHS_PER_CHUNK]u32,
	bboxes:        [PATHS_PER_CHUNK]common.Rect,
}

Path_Desc :: struct {
	verb_offset:  u32,
	verb_count:   u32,
	point_offset: u32,
	point_count:  u32,
	bbox:         common.Rect,
}

Clip_Chunk :: struct {
	parents:    [CLIPS_PER_CHUNK]u32,
	path_ids:   [CLIPS_PER_CHUNK]u32,
	rules:      [CLIPS_PER_CHUNK]Fill_Rule,
	bboxes:     [CLIPS_PER_CHUNK]common.Rect,
	ctm_ids:    [CLIPS_PER_CHUNK]u32,
	flatnesses: [CLIPS_PER_CHUNK]f64,
}

Clip_Node :: struct {
	parent:   u32,
	path_id:  u32,
	rule:     Fill_Rule,
	bbox:     common.Rect,
	ctm_id:   u32,
	flatness: f64,
}

Style_Input :: struct {
	fill_color:     [4]f32,
	stroke_color:   [4]f32,
	line_width:     f64,
	miter_limit:    f64,
	dash_offset:    f64,
	dashes:         []f64,
	line_cap:       Line_Cap,
	line_join:      Line_Join,
	fill_rule:      Fill_Rule,
	blend_mode:     Blend_Mode,
	flatness:       f64,
	alpha_is_shape: bool,
}

Style_Chunk :: struct {
	fill_colors:     [STYLES_PER_CHUNK][4]f32,
	stroke_colors:   [STYLES_PER_CHUNK][4]f32,
	line_widths:     [STYLES_PER_CHUNK]f64,
	miter_limits:    [STYLES_PER_CHUNK]f64,
	dash_offsets:    [STYLES_PER_CHUNK]f64,
	dash_starts:     [STYLES_PER_CHUNK]u32,
	dash_counts:     [STYLES_PER_CHUNK]u32,
	line_caps:       [STYLES_PER_CHUNK]Line_Cap,
	line_joins:      [STYLES_PER_CHUNK]Line_Join,
	fill_rules:      [STYLES_PER_CHUNK]Fill_Rule,
	blend_modes:     [STYLES_PER_CHUNK]Blend_Mode,
	flatnesses:      [STYLES_PER_CHUNK]f64,
	alpha_is_shapes: [STYLES_PER_CHUNK]bool,
}

Style_Desc :: struct {
	fill_color:     [4]f32,
	stroke_color:   [4]f32,
	line_width:     f64,
	miter_limit:    f64,
	dash_offset:    f64,
	dash_start:     u32,
	dash_count:     u32,
	line_cap:       Line_Cap,
	line_join:      Line_Join,
	fill_rule:      Fill_Rule,
	blend_mode:     Blend_Mode,
	flatness:       f64,
	alpha_is_shape: bool,
}

Glyph_Instance :: struct {
	glyph_id:  u32,
	x:         f64,
	y:         f64,
	advance_x: f64,
	advance_y: f64,
}

Glyph_Run_Chunk :: struct {
	font_ids:      [GLYPH_RUNS_PER_CHUNK]u32,
	font_sizes:    [GLYPH_RUNS_PER_CHUNK]f64,
	matrices:      [GLYPH_RUNS_PER_CHUNK]common.Matrix,
	glyph_offsets: [GLYPH_RUNS_PER_CHUNK]u32,
	glyph_counts:  [GLYPH_RUNS_PER_CHUNK]u32,
}

Glyph_Run_Desc :: struct {
	font_id:      u32,
	font_size:    f64,
	transform:    common.Matrix,
	glyph_offset: u32,
	glyph_count:  u32,
}

Semantic_Flag :: enum u16 {
	Bold = 0,
	Italic,
	Monospace,
	Invisible,
	Heading,
	Vector_Rule,
}
Semantic_Flags :: distinct bit_set[Semantic_Flag; u16]

Semantic_Chunk :: struct {
	glyph_run_ids: [SEMANTICS_PER_CHUNK]u32,
	font_ids:      [SEMANTICS_PER_CHUNK]u32,
	mcids:         [SEMANTICS_PER_CHUNK]i32,
	text_offsets:  [SEMANTICS_PER_CHUNK]u32,
	text_lens:     [SEMANTICS_PER_CHUNK]u32,
	flags:         [SEMANTICS_PER_CHUNK]Semantic_Flags,
}

Semantic_Ref :: struct {
	glyph_run_id: u32,
	font_id:      u32,
	mcid:         i32,
	text_offset:  u32,
	text_len:     u32,
	flags:        Semantic_Flags,
}

Image_Draw_Chunk :: struct {
	image_ids:    [IMAGES_PER_CHUNK]u32,
	matrices:     [IMAGES_PER_CHUNK]common.Matrix,
	src_rects:    [IMAGES_PER_CHUNK]common.Rect,
	interpolates: [IMAGES_PER_CHUNK]bool,
}

Image_Draw_Desc :: struct {
	image_id:    u32,
	transform:   common.Matrix,
	src_rect:    common.Rect,
	interpolate: bool,
}

Shading_Draw_Chunk :: struct {
	shading_ids:           [SHADINGS_PER_CHUNK]u32,
	shading_ptrs:          [SHADINGS_PER_CHUNK]rawptr,
	matrices:              [SHADINGS_PER_CHUNK]common.Matrix,
	has_backgrounds:       [SHADINGS_PER_CHUNK]bool,
	backgrounds:           [SHADINGS_PER_CHUNK][4]f32,
	path_ids:              [SHADINGS_PER_CHUNK]u32,
	rules:                 [SHADINGS_PER_CHUNK]Fill_Rule,
	has_shapes:            [SHADINGS_PER_CHUNK]bool,
	has_pattern_base_ctms: [SHADINGS_PER_CHUNK]bool,
	pattern_base_ctms:     [SHADINGS_PER_CHUNK]common.Matrix,
}

Shading_Draw_Desc :: struct {
	shading_id:           u32,
	shading_ptr:          rawptr,
	transform:            common.Matrix,
	has_background:       bool,
	background:           [4]f32,
	path_id:              u32,
	rule:                 Fill_Rule,
	has_shape:            bool,
	has_pattern_base_ctm: bool,
	pattern_base_ctm:     common.Matrix,
}

Group_Chunk :: struct {
	isolateds:   [GROUPS_PER_CHUNK]bool,
	knockouts:   [GROUPS_PER_CHUNK]bool,
	alphas:      [GROUPS_PER_CHUNK]f32,
	blend_modes: [GROUPS_PER_CHUNK]Blend_Mode,
	has_smasks:  [GROUPS_PER_CHUNK]bool,
	smask_ids:   [GROUPS_PER_CHUNK]u32,
	bboxes:      [GROUPS_PER_CHUNK]common.Rect,
}

Group_Desc :: struct {
	isolated:   bool,
	knockout:   bool,
	alpha:      f32,
	blend_mode: Blend_Mode,
	has_smask:  bool,
	smask_id:   u32,
	bbox:       common.Rect,
}

// -----------------------------------------------------------------------------
// Paged Flat Array Helper (allocated inside Page_IR_Arena)
// -----------------------------------------------------------------------------

Paged_Block :: struct($T: typeid, $CAP: int) {
	items: [CAP]T,
}

Paged_Array :: struct($T: typeid, $CAP: int) {
	blocks: [dynamic]^Paged_Block(T, CAP),
	count:  u32,
}

// -----------------------------------------------------------------------------
// Spatial Tile/Band Bucket Structures
// -----------------------------------------------------------------------------

Bucket_Block :: struct {
	next: ^Bucket_Block,
	len:  u16,
	ids:  [BUCKET_BLOCK_CAP]u32,
}

Bucket_Head :: struct {
	first: ^Bucket_Block,
	last:  ^Bucket_Block,
	count: u32,
}

Bucket_Iterator :: struct {
	block: ^Bucket_Block,
	index: u16,
}

// -----------------------------------------------------------------------------
// Display_Ledger
// -----------------------------------------------------------------------------

Display_Ledger :: struct {
	arena:        ^common.Page_IR_Arena,
	alloc:        mem.Allocator,

	bounds:         common.Rect,
	cull_rect:      common.Rect,
	tile_width:     f64,
	tile_height:    f64,
	cols:           u32,
	rows:           u32,
	buckets:        []Bucket_Head,
	bucket_on_emit: bool,

	// Primary primitive SOA chunks
	prim_chunks:  [dynamic]^Primitive_Chunk,
	prim_count:   u32,
	culled_count: u64,

	// SOA secondary payload tables
	path_chunks:  [dynamic]^Path_Chunk,
	path_count:   u32,
	verbs:        Paged_Array(Path_Verb, VERBS_PER_CHUNK),
	points:       Paged_Array(common.Vec2, POINTS_PER_CHUNK),

	clip_chunks:  [dynamic]^Clip_Chunk,
	clip_count:   u32,

	style_chunks: [dynamic]^Style_Chunk,
	style_count:  u32,
	dashes:       Paged_Array(f64, DASHES_PER_CHUNK),

	ctm_chunks:   [dynamic]^CTM_Chunk,
	ctm_count:    u32,

	smask_chunks: [dynamic]^SMask_Chunk,
	smask_count:  u32,

	pattern_chunks: [dynamic]^Pattern_Draw_Chunk,
	pattern_count:  u32,

	glyph_run_chunks: [dynamic]^Glyph_Run_Chunk,
	glyph_run_count:  u32,
	glyphs:           Paged_Array(Glyph_Instance, GLYPHS_PER_CHUNK),

	semantic_chunks:  [dynamic]^Semantic_Chunk,
	semantic_count:   u32,

	image_chunks:     [dynamic]^Image_Draw_Chunk,
	image_count:      u32,

	shading_chunks:   [dynamic]^Shading_Draw_Chunk,
	shading_count:    u32,

	group_chunks:     [dynamic]^Group_Chunk,
	group_count:      u32,
}

// Initializes a Display_Ledger inside `arena`.
// If `tile_width <= 0`, a single column (`cols = 1`) is created for 1D horizontal band bucketing.
@(require_results)
ledger_init :: proc(
	l: ^Display_Ledger,
	arena: ^common.Page_IR_Arena,
	bounds: common.Rect,
	tile_height: f64,
	tile_width: f64 = 0,
	cull_rect := common.RECT_EMPTY,
	max_tiles: u32 = DEFAULT_MAX_TILES,
	skip_tile_bucketing := false,
) -> IR_Error {
	if l == nil || arena == nil {
		return .Invalid_Argument
	}
	if common.rect_is_empty(bounds) || !common.rect_is_finite(bounds) {
		return .Invalid_Argument
	}
	if math.is_nan(tile_height) || math.is_inf(tile_height) || tile_height <= 0 {
		return .Invalid_Argument
	}
	if math.is_nan(tile_width) || math.is_inf(tile_width) {
		return .Invalid_Argument
	}
	if max_tiles == 0 {
		return .Invalid_Argument
	}

	page_w := common.rect_width(bounds)
	page_h := common.rect_height(bounds)
	eff_tw := page_w if tile_width <= 0 else tile_width
	eff_th := tile_height

	cols_f := math.ceil(page_w / eff_tw)
	rows_f := math.ceil(page_h / eff_th)
	if math.is_nan(cols_f) || math.is_inf(cols_f) || cols_f < 1 || cols_f > f64(max_tiles) {
		return .Grid_Overflow
	}
	if math.is_nan(rows_f) || math.is_inf(rows_f) || rows_f < 1 || rows_f > f64(max_tiles) {
		return .Grid_Overflow
	}

	cols := u32(cols_f)
	rows := u32(rows_f)
	total_tiles, mul_ok := common.checked_mul(cols, rows)
	if !mul_ok || total_tiles == 0 || total_tiles > max_tiles {
		return .Grid_Overflow
	}

	alloc := common.page_ir_arena_allocator(arena)

	buckets: []Bucket_Head
	if !skip_tile_bucketing {
		b_err: mem.Allocator_Error
		buckets, b_err = make([]Bucket_Head, int(total_tiles), alloc)
		if b_err != nil {
			return .Out_Of_Budget
		}
	}

	eff_cull := bounds
	if !common.rect_is_empty(cull_rect) && common.rect_is_finite(cull_rect) {
		eff_cull = common.rect_intersect(bounds, cull_rect)
	}

	l^ = Display_Ledger{
		arena          = arena,
		alloc          = alloc,
		bounds         = bounds,
		cull_rect      = eff_cull,
		tile_width     = eff_tw,
		tile_height    = eff_th,
		cols           = cols,
		rows           = rows,
		buckets        = buckets,
		bucket_on_emit = !skip_tile_bucketing,
	}

	l.prim_chunks      = make([dynamic]^Primitive_Chunk, alloc)
	l.path_chunks      = make([dynamic]^Path_Chunk, alloc)
	l.clip_chunks      = make([dynamic]^Clip_Chunk, alloc)
	l.style_chunks     = make([dynamic]^Style_Chunk, alloc)
	l.ctm_chunks       = make([dynamic]^CTM_Chunk, alloc)
	l.smask_chunks     = make([dynamic]^SMask_Chunk, alloc)
	l.pattern_chunks   = make([dynamic]^Pattern_Draw_Chunk, alloc)
	l.glyph_run_chunks = make([dynamic]^Glyph_Run_Chunk, alloc)
	l.semantic_chunks  = make([dynamic]^Semantic_Chunk, alloc)
	l.image_chunks     = make([dynamic]^Image_Draw_Chunk, alloc)
	l.shading_chunks   = make([dynamic]^Shading_Draw_Chunk, alloc)
	l.group_chunks     = make([dynamic]^Group_Chunk, alloc)

	l.verbs.blocks  = make([dynamic]^Paged_Block(Path_Verb, VERBS_PER_CHUNK), alloc)
	l.points.blocks = make([dynamic]^Paged_Block(common.Vec2, POINTS_PER_CHUNK), alloc)
	l.dashes.blocks = make([dynamic]^Paged_Block(f64, DASHES_PER_CHUNK), alloc)
	l.glyphs.blocks = make([dynamic]^Paged_Block(Glyph_Instance, GLYPHS_PER_CHUNK), alloc)

	// Reserve slot 0 as sentinel CTM_IDENTITY / SMASK_NONE / CLIP_NONE / STYLE_NONE / SEMANTIC_NONE.
	_, ctm_err := ledger_add_ctm(l, common.mat_identity())
	if ctm_err != .None {
		return ctm_err
	}
	_, smask_err := ledger_add_smask(l, SMask_Desc{})
	if smask_err != .None {
		return smask_err
	}
	_, clip_err := ledger_push_clip(l, CLIP_NONE, 0, .Non_Zero, bounds)
	if clip_err != .None {
		return clip_err
	}
	_, style_err := ledger_add_style(l, Style_Input{
		fill_color   = {0, 0, 0, 1},
		stroke_color = {0, 0, 0, 1},
		line_width   = 1.0,
		miter_limit  = 10.0,
		flatness     = 1.0,
	})
	if style_err != .None {
		return style_err
	}
	_, sem_err := ledger_add_semantic(l, Semantic_Ref{mcid = -1})
	if sem_err != .None {
		return sem_err
	}

	return .None
}

// -----------------------------------------------------------------------------
// Path Table
// -----------------------------------------------------------------------------

@(require_results)
ledger_add_path :: proc(
	l: ^Display_Ledger,
	verbs: []Path_Verb,
	points: []common.Vec2,
	bbox: common.Rect,
) -> (path_id: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	if len(verbs) > int(max(u32)) || len(points) > int(max(u32)) {
		return 0, .Index_Overflow
	}

	verb_off := l.verbs.count
	if _, ok := common.checked_add(verb_off, u32(len(verbs))); !ok {
		return 0, .Index_Overflow
	}
	pt_off := l.points.count
	if _, ok := common.checked_add(pt_off, u32(len(points))); !ok {
		return 0, .Index_Overflow
	}

	_paged_append_slice(&l.verbs, verbs, l.alloc) or_return
	_paged_append_slice(&l.points, points, l.alloc) or_return

	id := l.path_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.path_chunks, id, PATHS_PER_CHUNK, l.alloc) or_return
	chunk.verb_offsets[slot]  = verb_off
	chunk.verb_counts[slot]   = u32(len(verbs))
	chunk.point_offsets[slot] = pt_off
	chunk.point_counts[slot]  = u32(len(points))
	chunk.bboxes[slot]        = bbox
	l.path_count = next_id
	return id, .None
}

@(require_results)
ledger_get_path :: proc "contextless" (l: ^Display_Ledger, path_id: u32) -> (desc: Path_Desc, ok: bool) {
	if l == nil || path_id >= l.path_count {
		return {}, false
	}
	chunk := l.path_chunks[path_id / PATHS_PER_CHUNK]
	slot  := path_id % PATHS_PER_CHUNK
	return Path_Desc{
		verb_offset  = chunk.verb_offsets[slot],
		verb_count   = chunk.verb_counts[slot],
		point_offset = chunk.point_offsets[slot],
		point_count  = chunk.point_counts[slot],
		bbox         = chunk.bboxes[slot],
	}, true
}

@(require_results)
ledger_get_path_verb :: proc "contextless" (l: ^Display_Ledger, index: u32) -> (v: Path_Verb, ok: bool) {
	return _paged_get(&l.verbs, index)
}

@(require_results)
ledger_get_path_point :: proc "contextless" (l: ^Display_Ledger, index: u32) -> (pt: common.Vec2, ok: bool) {
	return _paged_get(&l.points, index)
}

ledger_copy_path_verbs :: proc "contextless" (l: ^Display_Ledger, offset: u32, dst: []Path_Verb) -> int {
	if l == nil {
		return 0
	}
	return _paged_copy_out(&l.verbs, offset, dst)
}

ledger_copy_path_points :: proc "contextless" (l: ^Display_Ledger, offset: u32, dst: []common.Vec2) -> int {
	if l == nil {
		return 0
	}
	return _paged_copy_out(&l.points, offset, dst)
}

ledger_get_path_verbs_slice :: proc "contextless" (l: ^Display_Ledger, offset, count: u32) -> (s: []Path_Verb, ok: bool) {
	if l == nil || count == 0 {
		return nil, count == 0
	}
	return _paged_contiguous_slice(&l.verbs, offset, count)
}

ledger_get_path_points_slice :: proc "contextless" (l: ^Display_Ledger, offset, count: u32) -> (s: []common.Vec2, ok: bool) {
	if l == nil || count == 0 {
		return nil, count == 0
	}
	return _paged_contiguous_slice(&l.points, offset, count)
}

// -----------------------------------------------------------------------------
// Clip Table (O(1) BBox intersection + iterative parent chains)
// -----------------------------------------------------------------------------

@(require_results)
ledger_push_clip :: proc(
	l: ^Display_Ledger,
	parent_clip_id: u32,
	path_id: u32,
	rule: Fill_Rule,
	path_bbox: common.Rect,
	ctm_id: u32 = CTM_IDENTITY,
	flatness: f64 = 1.0,
) -> (clip_id: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	if l.clip_count > 0 && parent_clip_id >= l.clip_count {
		return 0, .Invalid_Argument
	}
	if l.ctm_count > 0 && ctm_id >= l.ctm_count {
		return 0, .Invalid_Argument
	}

	eff_bbox := path_bbox
	if l.clip_count > 0 {
		parent_bbox, ok_parent := ledger_get_clip_bbox(l, parent_clip_id)
		if !ok_parent {
			return 0, .Invalid_Argument
		}
		eff_bbox = common.rect_intersect(parent_bbox, path_bbox)
	} else {
		eff_bbox = common.rect_normalize(path_bbox)
	}

	id := l.clip_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.clip_chunks, id, CLIPS_PER_CHUNK, l.alloc) or_return
	chunk.parents[slot]    = parent_clip_id
	chunk.path_ids[slot]   = path_id
	chunk.rules[slot]      = rule
	chunk.bboxes[slot]     = eff_bbox
	chunk.ctm_ids[slot]    = ctm_id
	chunk.flatnesses[slot] = flatness if flatness > 0 else 1.0
	l.clip_count = next_id
	return id, .None
}

@(require_results)
ledger_get_clip :: proc "contextless" (l: ^Display_Ledger, clip_id: u32) -> (node: Clip_Node, ok: bool) {
	if l == nil || clip_id >= l.clip_count {
		return {}, false
	}
	chunk := l.clip_chunks[clip_id / CLIPS_PER_CHUNK]
	slot  := clip_id % CLIPS_PER_CHUNK
	return Clip_Node{
		parent   = chunk.parents[slot],
		path_id  = chunk.path_ids[slot],
		rule     = chunk.rules[slot],
		bbox     = chunk.bboxes[slot],
		ctm_id   = chunk.ctm_ids[slot],
		flatness = chunk.flatnesses[slot],
	}, true
}

@(require_results)
ledger_get_clip_bbox :: proc "contextless" (l: ^Display_Ledger, clip_id: u32) -> (bbox: common.Rect, ok: bool) {
	if l == nil || clip_id >= l.clip_count {
		return common.RECT_EMPTY, false
	}
	chunk := l.clip_chunks[clip_id / CLIPS_PER_CHUNK]
	slot  := clip_id % CLIPS_PER_CHUNK
	return chunk.bboxes[slot], true
}

// -----------------------------------------------------------------------------
// Style Table
// -----------------------------------------------------------------------------

@(require_results)
ledger_add_style :: proc(l: ^Display_Ledger, input: Style_Input) -> (style_id: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	if len(input.dashes) > int(max(u32)) {
		return 0, .Index_Overflow
	}

	dash_start := l.dashes.count
	if _, ok := common.checked_add(dash_start, u32(len(input.dashes))); !ok {
		return 0, .Index_Overflow
	}
	for d in input.dashes {
		_paged_append(&l.dashes, d, l.alloc) or_return
	}

	id := l.style_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.style_chunks, id, STYLES_PER_CHUNK, l.alloc) or_return
	chunk.fill_colors[slot]   = input.fill_color
	chunk.stroke_colors[slot] = input.stroke_color
	chunk.line_widths[slot]   = input.line_width
	chunk.miter_limits[slot]  = input.miter_limit
	chunk.dash_offsets[slot]  = input.dash_offset
	chunk.dash_starts[slot]   = dash_start
	chunk.dash_counts[slot]   = u32(len(input.dashes))
	chunk.line_caps[slot]       = input.line_cap
	chunk.line_joins[slot]      = input.line_join
	chunk.fill_rules[slot]      = input.fill_rule
	chunk.blend_modes[slot]     = input.blend_mode
	chunk.flatnesses[slot]      = input.flatness if input.flatness > 0 else 1.0
	chunk.alpha_is_shapes[slot] = input.alpha_is_shape
	l.style_count = next_id
	return id, .None
}

@(require_results)
ledger_get_style :: proc "contextless" (l: ^Display_Ledger, style_id: u32) -> (desc: Style_Desc, ok: bool) {
	if l == nil || style_id >= l.style_count {
		return {}, false
	}
	chunk := l.style_chunks[style_id / STYLES_PER_CHUNK]
	slot  := style_id % STYLES_PER_CHUNK
	return Style_Desc{
		fill_color     = chunk.fill_colors[slot],
		stroke_color   = chunk.stroke_colors[slot],
		line_width     = chunk.line_widths[slot],
		miter_limit    = chunk.miter_limits[slot],
		dash_offset    = chunk.dash_offsets[slot],
		dash_start     = chunk.dash_starts[slot],
		dash_count     = chunk.dash_counts[slot],
		line_cap       = chunk.line_caps[slot],
		line_join      = chunk.line_joins[slot],
		fill_rule      = chunk.fill_rules[slot],
		blend_mode     = chunk.blend_modes[slot],
		flatness       = chunk.flatnesses[slot],
		alpha_is_shape = chunk.alpha_is_shapes[slot],
	}, true
}

// -----------------------------------------------------------------------------
// CTMs, SMasks & Pattern Payloads
// -----------------------------------------------------------------------------

@(require_results)
ledger_add_ctm :: proc(l: ^Display_Ledger, mat: common.Matrix) -> (ctm_id: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	id := l.ctm_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.ctm_chunks, id, CTMS_PER_CHUNK, l.alloc) or_return
	chunk.matrices[slot] = mat
	l.ctm_count = next_id
	return id, .None
}

@(require_results)
ledger_get_ctm :: proc "contextless" (l: ^Display_Ledger, ctm_id: u32) -> (mat: common.Matrix, ok: bool) {
	if l == nil || ctm_id >= l.ctm_count {
		return common.mat_identity(), false
	}
	chunk := l.ctm_chunks[ctm_id / CTMS_PER_CHUNK]
	slot  := ctm_id % CTMS_PER_CHUNK
	return chunk.matrices[slot], true
}

@(require_results)
ledger_add_smask :: proc(l: ^Display_Ledger, desc: SMask_Desc) -> (smask_id: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	id := l.smask_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.smask_chunks, id, SMASKS_PER_CHUNK, l.alloc) or_return
	chunk.kinds[slot]         = desc.kind
	chunk.has_bcs[slot]       = desc.has_bc
	chunk.bcs[slot]           = desc.bc
	chunk.tr_procs[slot]      = desc.tr_proc
	chunk.tr_user_datas[slot] = desc.tr_user_data
	l.smask_count = next_id
	return id, .None
}

@(require_results)
ledger_get_smask :: proc "contextless" (l: ^Display_Ledger, smask_id: u32) -> (desc: SMask_Desc, ok: bool) {
	if l == nil || smask_id >= l.smask_count {
		return {}, false
	}
	chunk := l.smask_chunks[smask_id / SMASKS_PER_CHUNK]
	slot  := smask_id % SMASKS_PER_CHUNK
	return SMask_Desc{
		kind         = chunk.kinds[slot],
		has_bc       = chunk.has_bcs[slot],
		bc           = chunk.bcs[slot],
		tr_proc      = chunk.tr_procs[slot],
		tr_user_data = chunk.tr_user_datas[slot],
	}, true
}

@(require_results)
ledger_add_pattern_draw :: proc(l: ^Display_Ledger, desc: Pattern_Draw_Desc) -> (idx: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	id := l.pattern_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.pattern_chunks, id, PATTERNS_PER_CHUNK, l.alloc) or_return
	chunk.pattern_ptrs[slot]  = desc.pattern_ptr
	chunk.path_ids[slot]      = desc.path_id
	chunk.rules[slot]         = desc.rule
	chunk.has_base_ctms[slot] = desc.has_base_ctm
	chunk.base_ctms[slot]     = desc.base_ctm
	l.pattern_count = next_id
	return id, .None
}

@(require_results)
ledger_get_pattern_draw :: proc "contextless" (l: ^Display_Ledger, idx: u32) -> (desc: Pattern_Draw_Desc, ok: bool) {
	if l == nil || idx >= l.pattern_count {
		return {}, false
	}
	chunk := l.pattern_chunks[idx / PATTERNS_PER_CHUNK]
	slot  := idx % PATTERNS_PER_CHUNK
	return Pattern_Draw_Desc{
		pattern_ptr  = chunk.pattern_ptrs[slot],
		path_id      = chunk.path_ids[slot],
		rule         = chunk.rules[slot],
		has_base_ctm = chunk.has_base_ctms[slot],
		base_ctm     = chunk.base_ctms[slot],
	}, true
}

@(require_results)
ledger_get_dash :: proc "contextless" (l: ^Display_Ledger, index: u32) -> (val: f64, ok: bool) {
	return _paged_get(&l.dashes, index)
}

// -----------------------------------------------------------------------------
// Glyph Runs, Semantic Links, Images, Shadings, Groups
// -----------------------------------------------------------------------------

@(require_results)
ledger_add_glyph_run :: proc(
	l: ^Display_Ledger,
	font_id: u32,
	font_size: f64,
	transform: common.Matrix,
	glyphs: []Glyph_Instance,
) -> (run_id: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	if len(glyphs) > int(max(u32)) {
		return 0, .Index_Overflow
	}
	glyph_off := l.glyphs.count
	if _, ok := common.checked_add(glyph_off, u32(len(glyphs))); !ok {
		return 0, .Index_Overflow
	}
	for g in glyphs {
		_paged_append(&l.glyphs, g, l.alloc) or_return
	}

	id := l.glyph_run_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.glyph_run_chunks, id, GLYPH_RUNS_PER_CHUNK, l.alloc) or_return
	chunk.font_ids[slot]      = font_id
	chunk.font_sizes[slot]    = font_size
	chunk.matrices[slot]      = transform
	chunk.glyph_offsets[slot] = glyph_off
	chunk.glyph_counts[slot]  = u32(len(glyphs))
	l.glyph_run_count = next_id
	return id, .None
}

@(require_results)
ledger_get_glyph_run :: proc "contextless" (l: ^Display_Ledger, run_id: u32) -> (desc: Glyph_Run_Desc, ok: bool) {
	if l == nil || run_id >= l.glyph_run_count {
		return {}, false
	}
	chunk := l.glyph_run_chunks[run_id / GLYPH_RUNS_PER_CHUNK]
	slot  := run_id % GLYPH_RUNS_PER_CHUNK
	return Glyph_Run_Desc{
		font_id      = chunk.font_ids[slot],
		font_size    = chunk.font_sizes[slot],
		transform    = chunk.matrices[slot],
		glyph_offset = chunk.glyph_offsets[slot],
		glyph_count  = chunk.glyph_counts[slot],
	}, true
}

@(require_results)
ledger_get_glyph :: proc "contextless" (l: ^Display_Ledger, index: u32) -> (g: Glyph_Instance, ok: bool) {
	return _paged_get(&l.glyphs, index)
}

@(require_results)
ledger_add_semantic :: proc(l: ^Display_Ledger, ref: Semantic_Ref) -> (semantic_id: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	id := l.semantic_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.semantic_chunks, id, SEMANTICS_PER_CHUNK, l.alloc) or_return
	chunk.glyph_run_ids[slot] = ref.glyph_run_id
	chunk.font_ids[slot]      = ref.font_id
	chunk.mcids[slot]         = ref.mcid
	chunk.text_offsets[slot]  = ref.text_offset
	chunk.text_lens[slot]     = ref.text_len
	chunk.flags[slot]         = ref.flags
	l.semantic_count = next_id
	return id, .None
}

@(require_results)
ledger_get_semantic :: proc "contextless" (l: ^Display_Ledger, semantic_id: u32) -> (ref: Semantic_Ref, ok: bool) {
	if l == nil || semantic_id >= l.semantic_count {
		return {}, false
	}
	chunk := l.semantic_chunks[semantic_id / SEMANTICS_PER_CHUNK]
	slot  := semantic_id % SEMANTICS_PER_CHUNK
	return Semantic_Ref{
		glyph_run_id = chunk.glyph_run_ids[slot],
		font_id      = chunk.font_ids[slot],
		mcid         = chunk.mcids[slot],
		text_offset  = chunk.text_offsets[slot],
		text_len     = chunk.text_lens[slot],
		flags        = chunk.flags[slot],
	}, true
}

@(require_results)
ledger_add_image_draw :: proc(l: ^Display_Ledger, desc: Image_Draw_Desc) -> (idx: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	id := l.image_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.image_chunks, id, IMAGES_PER_CHUNK, l.alloc) or_return
	chunk.image_ids[slot]    = desc.image_id
	chunk.matrices[slot]     = desc.transform
	chunk.src_rects[slot]    = desc.src_rect
	chunk.interpolates[slot] = desc.interpolate
	l.image_count = next_id
	return id, .None
}

@(require_results)
ledger_get_image_draw :: proc "contextless" (l: ^Display_Ledger, idx: u32) -> (desc: Image_Draw_Desc, ok: bool) {
	if l == nil || idx >= l.image_count {
		return {}, false
	}
	chunk := l.image_chunks[idx / IMAGES_PER_CHUNK]
	slot  := idx % IMAGES_PER_CHUNK
	return Image_Draw_Desc{
		image_id    = chunk.image_ids[slot],
		transform   = chunk.matrices[slot],
		src_rect    = chunk.src_rects[slot],
		interpolate = chunk.interpolates[slot],
	}, true
}

@(require_results)
ledger_add_shading_draw :: proc(l: ^Display_Ledger, desc: Shading_Draw_Desc) -> (idx: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	id := l.shading_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.shading_chunks, id, SHADINGS_PER_CHUNK, l.alloc) or_return
	chunk.shading_ids[slot]           = desc.shading_id
	chunk.shading_ptrs[slot]          = desc.shading_ptr
	chunk.matrices[slot]              = desc.transform
	chunk.has_backgrounds[slot]       = desc.has_background
	chunk.backgrounds[slot]           = desc.background
	chunk.path_ids[slot]              = desc.path_id
	chunk.rules[slot]                 = desc.rule
	chunk.has_shapes[slot]            = desc.has_shape
	chunk.has_pattern_base_ctms[slot] = desc.has_pattern_base_ctm
	chunk.pattern_base_ctms[slot]     = desc.pattern_base_ctm
	l.shading_count = next_id
	return id, .None
}

@(require_results)
ledger_get_shading_draw :: proc "contextless" (l: ^Display_Ledger, idx: u32) -> (desc: Shading_Draw_Desc, ok: bool) {
	if l == nil || idx >= l.shading_count {
		return {}, false
	}
	chunk := l.shading_chunks[idx / SHADINGS_PER_CHUNK]
	slot  := idx % SHADINGS_PER_CHUNK
	return Shading_Draw_Desc{
		shading_id           = chunk.shading_ids[slot],
		shading_ptr          = chunk.shading_ptrs[slot],
		transform            = chunk.matrices[slot],
		has_background       = chunk.has_backgrounds[slot],
		background           = chunk.backgrounds[slot],
		path_id              = chunk.path_ids[slot],
		rule                 = chunk.rules[slot],
		has_shape            = chunk.has_shapes[slot],
		has_pattern_base_ctm = chunk.has_pattern_base_ctms[slot],
		pattern_base_ctm     = chunk.pattern_base_ctms[slot],
	}, true
}

@(require_results)
ledger_add_group :: proc(l: ^Display_Ledger, desc: Group_Desc) -> (group_id: u32, err: IR_Error) {
	if l == nil {
		return 0, .Invalid_Argument
	}
	id := l.group_count
	next_id, ok := common.checked_add(id, u32(1))
	if !ok {
		return 0, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.group_chunks, id, GROUPS_PER_CHUNK, l.alloc) or_return
	chunk.isolateds[slot]   = desc.isolated
	chunk.knockouts[slot]   = desc.knockout
	chunk.alphas[slot]      = desc.alpha
	chunk.blend_modes[slot] = desc.blend_mode
	chunk.has_smasks[slot]  = desc.has_smask
	chunk.smask_ids[slot]   = desc.smask_id
	chunk.bboxes[slot]      = desc.bbox
	l.group_count = next_id
	return id, .None
}

@(require_results)
ledger_get_group :: proc "contextless" (l: ^Display_Ledger, group_id: u32) -> (desc: Group_Desc, ok: bool) {
	if l == nil || group_id >= l.group_count {
		return {}, false
	}
	chunk := l.group_chunks[group_id / GROUPS_PER_CHUNK]
	slot  := group_id % GROUPS_PER_CHUNK
	return Group_Desc{
		isolated   = chunk.isolateds[slot],
		knockout   = chunk.knockouts[slot],
		alpha      = chunk.alphas[slot],
		blend_mode = chunk.blend_modes[slot],
		has_smask  = chunk.has_smasks[slot],
		smask_id   = chunk.smask_ids[slot],
		bbox       = chunk.bboxes[slot],
	}, true
}

// -----------------------------------------------------------------------------
// Primitive Insertion & Spatial Tile/Band Bucketing
// -----------------------------------------------------------------------------

// Inserts a primitive into the SOA ledger and appends its ID in painter's order
// to every spatial bucket overlapping (bbox ∩ clip_bbox ∩ cull_rect).
// Returns emitted=false with err=.None when culled in O(1).
@(require_results)
ledger_add_primitive :: proc(
	l: ^Display_Ledger,
	kind: Primitive_Kind,
	bbox: common.Rect,
	payload_id: u32,
	clip_id: u32 = CLIP_NONE,
	style_id: u32 = STYLE_NONE,
	semantic_id: u32 = SEMANTIC_NONE,
	flags: Primitive_Flags = {},
	ctm_id: u32 = CTM_IDENTITY,
) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	if l == nil {
		return 0, false, .Invalid_Argument
	}
	if clip_id >= l.clip_count || style_id >= l.style_count || semantic_id >= l.semantic_count || ctm_id >= l.ctm_count {
		return 0, false, .Invalid_Argument
	}

	eff_bbox := common.rect_normalize(bbox)
	if !(.Force_Emit in flags) {
		clip_bbox, ok_clip := ledger_get_clip_bbox(l, clip_id)
		if !ok_clip {
			return 0, false, .Invalid_Argument
		}
		eff_bbox = common.rect_intersect(eff_bbox, clip_bbox)
		eff_bbox = common.rect_intersect(eff_bbox, l.cull_rect)
		if common.rect_is_empty(eff_bbox) || !common.rect_is_finite(eff_bbox) {
			l.culled_count += 1
			return 0, false, .None
		}
	} else {
		if common.rect_is_empty(eff_bbox) || !common.rect_is_finite(eff_bbox) {
			eff_bbox = l.bounds
		} else {
			eff_bbox = common.rect_intersect(eff_bbox, l.bounds)
			if common.rect_is_empty(eff_bbox) {
				l.culled_count += 1
				return 0, false, .None
			}
		}
	}

	tx0, tx1, ty0, ty1: u32
	if l.bucket_on_emit {
		range_ok: bool
		tx0, tx1, ty0, ty1, range_ok = ledger_tile_range_for_rect(l, eff_bbox)
		if !range_ok {
			l.culled_count += 1
			return 0, false, .None
		}
	}

	id := l.prim_count
	next_id, add_ok := common.checked_add(id, u32(1))
	if !add_ok {
		return 0, false, .Index_Overflow
	}
	chunk, slot := _ensure_chunk(&l.prim_chunks, id, PRIMS_PER_CHUNK, l.alloc) or_return
	chunk.kinds[slot]        = kind
	chunk.flags[slot]        = flags
	chunk.bboxes[slot]       = eff_bbox
	chunk.clip_ids[slot]     = clip_id
	chunk.style_ids[slot]    = style_id
	chunk.ctm_ids[slot]      = ctm_id
	chunk.payload_ids[slot]  = payload_id
	chunk.semantic_ids[slot] = semantic_id
	chunk.z_orders[slot]     = id

	if l.bucket_on_emit {
		for ty := ty0; ty <= ty1; ty += 1 {
			row_base := uint(ty) * uint(l.cols)
			for tx := tx0; tx <= tx1; tx += 1 {
				bucket := &l.buckets[row_base + uint(tx)]
				_bucket_append(bucket, id, l.alloc) or_return
			}
		}
	}

	l.prim_count = next_id
	return id, true, .None
}

@(require_results)
ledger_emit_clip_path :: proc(
	l: ^Display_Ledger,
	clip_id: u32,
	bbox: common.Rect,
	ctm_id: u32 = CTM_IDENTITY,
) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	return ledger_add_primitive(l, .Clip_Path, bbox, clip_id, CLIP_NONE, STYLE_NONE, SEMANTIC_NONE, {.Force_Emit}, ctm_id)
}

@(require_results)
ledger_emit_save_state :: proc(l: ^Display_Ledger) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	if l == nil {
		return 0, false, .Invalid_Argument
	}
	return ledger_add_primitive(l, .Save_State, l.bounds, 0, CLIP_NONE, STYLE_NONE, SEMANTIC_NONE, {.Force_Emit})
}

@(require_results)
ledger_emit_restore_state :: proc(l: ^Display_Ledger) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	if l == nil {
		return 0, false, .Invalid_Argument
	}
	return ledger_add_primitive(l, .Restore_State, l.bounds, 0, CLIP_NONE, STYLE_NONE, SEMANTIC_NONE, {.Force_Emit})
}

@(require_results)
ledger_emit_smask_begin :: proc(l: ^Display_Ledger, smask_id: u32) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	if l == nil {
		return 0, false, .Invalid_Argument
	}
	return ledger_add_primitive(l, .Begin_SMask, l.bounds, smask_id, CLIP_NONE, STYLE_NONE, SEMANTIC_NONE, {.Force_Emit})
}

@(require_results)
ledger_emit_smask_end :: proc(l: ^Display_Ledger) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	if l == nil {
		return 0, false, .Invalid_Argument
	}
	return ledger_add_primitive(l, .End_SMask, l.bounds, 0, CLIP_NONE, STYLE_NONE, SEMANTIC_NONE, {.Force_Emit})
}

@(require_results)
ledger_emit_smask_clear :: proc(l: ^Display_Ledger) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	if l == nil {
		return 0, false, .Invalid_Argument
	}
	return ledger_add_primitive(l, .Clear_SMask, l.bounds, 0, CLIP_NONE, STYLE_NONE, SEMANTIC_NONE, {.Force_Emit})
}

// Emits a matched Begin_Group / End_Group pair using the exact same effective bounding box
// so every intersecting tile bucket sees balanced group markers in painter's order.
@(require_results)
ledger_emit_group_begin :: proc(
	l: ^Display_Ledger,
	group_id: u32,
	clip_id: u32 = CLIP_NONE,
	style_id: u32 = STYLE_NONE,
) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	desc, ok := ledger_get_group(l, group_id)
	if !ok {
		return 0, false, .Invalid_Argument
	}
	return ledger_add_primitive(l, .Begin_Group, desc.bbox, group_id, clip_id, style_id, SEMANTIC_NONE, {.Force_Emit})
}

// Inserts a Begin_Group primitive at `at_id` (shifting [at_id ..< prim_count) right by 1).
// Used for lazy ISO 32000-1 §9.3.8 Text Knockout groups when a BT..ET starts opaque and later turns translucent.
@(require_results)
ledger_insert_group_begin_at :: proc(
	l: ^Display_Ledger,
	at_id: u32,
	group_id: u32,
	clip_id: u32 = CLIP_NONE,
	style_id: u32 = STYLE_NONE,
) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	if l == nil || l.bucket_on_emit || at_id >= l.prim_count {
		return ledger_emit_group_begin(l, group_id, clip_id, style_id)
	}
	last_id, ok_em, e := ledger_emit_group_begin(l, group_id, clip_id, style_id)
	if e != .None || !ok_em {
		return last_id, ok_em, e
	}
	// Save newly appended Begin_Group fields
	lc := l.prim_chunks[last_id / PRIMS_PER_CHUNK]
	ls := last_id % PRIMS_PER_CHUNK
	bg_kind    := lc.kinds[ls]
	bg_flags   := lc.flags[ls]
	bg_bbox    := lc.bboxes[ls]
	bg_clip    := lc.clip_ids[ls]
	bg_style   := lc.style_ids[ls]
	bg_ctm     := lc.ctm_ids[ls]
	bg_payload := lc.payload_ids[ls]
	bg_sem     := lc.semantic_ids[ls]

	// Shift [at_id ..< last_id) -> [at_id + 1 ..= last_id]
	for idx := last_id; idx > at_id; idx -= 1 {
		dst_c := l.prim_chunks[idx / PRIMS_PER_CHUNK]
		dst_s := idx % PRIMS_PER_CHUNK
		src_c := l.prim_chunks[(idx - 1) / PRIMS_PER_CHUNK]
		src_s := (idx - 1) % PRIMS_PER_CHUNK
		dst_c.kinds[dst_s]        = src_c.kinds[src_s]
		dst_c.flags[dst_s]        = src_c.flags[src_s]
		dst_c.bboxes[dst_s]       = src_c.bboxes[src_s]
		dst_c.clip_ids[dst_s]     = src_c.clip_ids[src_s]
		dst_c.style_ids[dst_s]    = src_c.style_ids[src_s]
		dst_c.ctm_ids[dst_s]      = src_c.ctm_ids[src_s]
		dst_c.payload_ids[dst_s]  = src_c.payload_ids[src_s]
		dst_c.semantic_ids[dst_s] = src_c.semantic_ids[src_s]
		dst_c.z_orders[dst_s]     = idx
	}

	ac := l.prim_chunks[at_id / PRIMS_PER_CHUNK]
	as := at_id % PRIMS_PER_CHUNK
	ac.kinds[as]        = bg_kind
	ac.flags[as]        = bg_flags
	ac.bboxes[as]       = bg_bbox
	ac.clip_ids[as]     = bg_clip
	ac.style_ids[as]    = bg_style
	ac.ctm_ids[as]      = bg_ctm
	ac.payload_ids[as]  = bg_payload
	ac.semantic_ids[as] = bg_sem
	ac.z_orders[as]     = at_id
	return at_id, true, .None
}

@(require_results)
ledger_emit_group_end :: proc(
	l: ^Display_Ledger,
	group_id: u32,
	clip_id: u32 = CLIP_NONE,
	style_id: u32 = STYLE_NONE,
) -> (prim_id: u32, emitted: bool, err: IR_Error) {
	desc, ok := ledger_get_group(l, group_id)
	if !ok {
		return 0, false, .Invalid_Argument
	}
	return ledger_add_primitive(l, .End_Group, desc.bbox, group_id, clip_id, style_id, SEMANTIC_NONE, {.Force_Emit})
}

@(require_results)
ledger_get_primitive :: proc "contextless" (l: ^Display_Ledger, prim_id: u32) -> (view: Primitive_View, ok: bool) {
	if l == nil || prim_id >= l.prim_count {
		return {}, false
	}
	chunk := l.prim_chunks[prim_id / PRIMS_PER_CHUNK]
	slot  := prim_id % PRIMS_PER_CHUNK
	return Primitive_View{
		id          = prim_id,
		kind        = chunk.kinds[slot],
		flags       = chunk.flags[slot],
		bbox        = chunk.bboxes[slot],
		clip_id     = chunk.clip_ids[slot],
		style_id    = chunk.style_ids[slot],
		ctm_id      = chunk.ctm_ids[slot],
		payload_id  = chunk.payload_ids[slot],
		semantic_id = chunk.semantic_ids[slot],
		z_order     = chunk.z_orders[slot],
	}, true
}

// Zero-overhead chunked primitive accessors & linear painter's-order cursor.
ledger_prim_chunk_count :: proc "contextless" (l: ^Display_Ledger) -> int {
	if l == nil {
		return 0
	}
	return len(l.prim_chunks)
}

@(require_results)
ledger_prim_chunk_at :: proc "contextless" (l: ^Display_Ledger, chunk_idx: int) -> (chunk: ^Primitive_Chunk, valid_count: int) {
	if l == nil || chunk_idx < 0 || chunk_idx >= len(l.prim_chunks) {
		return nil, 0
	}
	start := u32(chunk_idx) * PRIMS_PER_CHUNK
	if start >= l.prim_count {
		return nil, 0
	}
	rem := int(l.prim_count - start)
	return l.prim_chunks[chunk_idx], min(rem, int(PRIMS_PER_CHUNK))
}

Ledger_Prim_Cursor :: struct {
	ledger:    ^Display_Ledger,
	chunk_idx: int,
	slot:      int,
	valid_len: int,
	cur_id:    u32,
}

@(require_results)
ledger_iter_prims :: proc "contextless" (l: ^Display_Ledger) -> Ledger_Prim_Cursor {
	if l == nil || l.prim_count == 0 {
		return {}
	}
	_, vlen := ledger_prim_chunk_at(l, 0)
	return Ledger_Prim_Cursor{
		ledger    = l,
		chunk_idx = 0,
		slot      = 0,
		valid_len = vlen,
		cur_id    = 0,
	}
}

@(require_results)
ledger_prim_cursor_next :: proc "contextless" (c: ^Ledger_Prim_Cursor) -> (view: Primitive_View, ok: bool) {
	if c == nil || c.ledger == nil {
		return {}, false
	}
	for c.chunk_idx < len(c.ledger.prim_chunks) {
		if c.slot < c.valid_len {
			chunk := c.ledger.prim_chunks[c.chunk_idx]
			s := c.slot
			view = Primitive_View{
				id          = c.cur_id,
				kind        = chunk.kinds[s],
				flags       = chunk.flags[s],
				bbox        = chunk.bboxes[s],
				clip_id     = chunk.clip_ids[s],
				style_id    = chunk.style_ids[s],
				ctm_id      = chunk.ctm_ids[s],
				payload_id  = chunk.payload_ids[s],
				semantic_id = chunk.semantic_ids[s],
				z_order     = chunk.z_orders[s],
			}
			c.slot += 1
			c.cur_id += 1
			return view, true
		}
		c.chunk_idx += 1
		c.slot = 0
		_, c.valid_len = ledger_prim_chunk_at(c.ledger, c.chunk_idx)
	}
	return {}, false
}

// Computes the inclusive tile range [tx0..=tx1], [ty0..=ty1] overlapping `r`.
@(require_results)
ledger_tile_range_for_rect :: proc "contextless" (l: ^Display_Ledger, r: common.Rect) -> (tx0, tx1, ty0, ty1: u32, ok: bool) {
	if l == nil || l.cols == 0 || l.rows == 0 {
		return 0, 0, 0, 0, false
	}
	clipped := common.rect_intersect(r, l.bounds)
	if common.rect_is_empty(clipped) || !common.rect_is_finite(clipped) {
		return 0, 0, 0, 0, false
	}

	rel_x0 := (clipped.x0 - l.bounds.x0) / l.tile_width
	rel_x1 := (clipped.x1 - l.bounds.x0) / l.tile_width
	rel_y0 := (clipped.y0 - l.bounds.y0) / l.tile_height
	rel_y1 := (clipped.y1 - l.bounds.y0) / l.tile_height

	ix0 := i64(math.floor(rel_x0))
	ix1 := i64(math.ceil(rel_x1)) - 1
	iy0 := i64(math.floor(rel_y0))
	iy1 := i64(math.ceil(rel_y1)) - 1

	// Handle sub-epsilon boundary where ceil(rel) == floor(rel).
	if ix1 < ix0 {
		ix1 = ix0
	}
	if iy1 < iy0 {
		iy1 = iy0
	}

	max_col := i64(l.cols) - 1
	max_row := i64(l.rows) - 1

	ix0 = clamp(ix0, 0, max_col)
	ix1 = clamp(ix1, 0, max_col)
	iy0 = clamp(iy0, 0, max_row)
	iy1 = clamp(iy1, 0, max_row)

	if ix1 < ix0 || iy1 < iy0 {
		return 0, 0, 0, 0, false
	}
	return u32(ix0), u32(ix1), u32(iy0), u32(iy1), true
}

// Returns the world-space rectangle covered by tile (tx, ty).
@(require_results)
ledger_tile_bounds :: proc "contextless" (l: ^Display_Ledger, tx, ty: u32) -> (rect: common.Rect, ok: bool) {
	if l == nil || tx >= l.cols || ty >= l.rows {
		return common.RECT_EMPTY, false
	}
	x0 := l.bounds.x0 + f64(tx) * l.tile_width
	y0 := l.bounds.y0 + f64(ty) * l.tile_height
	x1 := min(l.bounds.x1, x0 + l.tile_width)
	y1 := min(l.bounds.y1, y0 + l.tile_height)
	return common.Rect{x0, y0, x1, y1}, true
}

@(require_results)
ledger_bucket_count :: proc "contextless" (l: ^Display_Ledger, tx, ty: u32) -> u32 {
	if l == nil || tx >= l.cols || ty >= l.rows {
		return 0
	}
	return l.buckets[uint(ty) * uint(l.cols) + uint(tx)].count
}

@(require_results)
ledger_iter_bucket :: proc "contextless" (l: ^Display_Ledger, tx, ty: u32) -> Bucket_Iterator {
	if l == nil || tx >= l.cols || ty >= l.rows {
		return {}
	}
	head := l.buckets[uint(ty) * uint(l.cols) + uint(tx)]
	return Bucket_Iterator{
		block = head.first,
		index = 0,
	}
}

@(require_results)
bucket_iter_next :: proc "contextless" (it: ^Bucket_Iterator) -> (prim_id: u32, ok: bool) {
	for it.block != nil {
		if it.index < it.block.len {
			prim_id = it.block.ids[it.index]
			it.index += 1
			return prim_id, true
		}
		it.block = it.block.next
		it.index = 0
	}
	return 0, false
}

// -----------------------------------------------------------------------------
// Internal Chunk Helpers
// -----------------------------------------------------------------------------

@(private="file", require_results)
_ensure_chunk :: proc(chunks: ^[dynamic]^$C, index: u32, $PER_CHUNK: u32, alloc: mem.Allocator) -> (chunk: ^C, slot: u32, err: IR_Error) {
	chunk_idx := int(index / PER_CHUNK)
	slot = index % PER_CHUNK
	for len(chunks) <= chunk_idx {
		new_chunk, alloc_err := new(C, alloc)
		if alloc_err != nil {
			return nil, 0, .Out_Of_Budget
		}
		if _, app_err := append(chunks, new_chunk); app_err != nil {
			return nil, 0, .Out_Of_Budget
		}
	}
	return chunks[chunk_idx], slot, .None
}

@(private="file", require_results)
_paged_append :: proc(arr: ^Paged_Array($T, $CAP), val: T, alloc: mem.Allocator) -> (err: IR_Error) {
	idx := arr.count
	next_idx, ok := common.checked_add(idx, u32(1))
	if !ok {
		return .Index_Overflow
	}
	block_idx := int(idx / u32(CAP))
	slot := idx % u32(CAP)
	for len(arr.blocks) <= block_idx {
		blk, alloc_err := new(Paged_Block(T, CAP), alloc)
		if alloc_err != nil {
			return .Out_Of_Budget
		}
		if _, app_err := append(&arr.blocks, blk); app_err != nil {
			return .Out_Of_Budget
		}
	}
	arr.blocks[block_idx].items[slot] = val
	arr.count = next_idx
	return .None
}

@(private="file", require_results)
_paged_append_slice :: proc(arr: ^Paged_Array($T, $CAP), vals: []T, alloc: mem.Allocator) -> (err: IR_Error) {
	if len(vals) == 0 {
		return .None
	}
	if len(vals) > int(max(u32)) {
		return .Index_Overflow
	}
	next_idx, ok := common.checked_add(arr.count, u32(len(vals)))
	if !ok {
		return .Index_Overflow
	}
	last_block := int((next_idx - 1) / u32(CAP))
	for len(arr.blocks) <= last_block {
		blk, alloc_err := new(Paged_Block(T, CAP), alloc)
		if alloc_err != nil {
			return .Out_Of_Budget
		}
		if _, app_err := append(&arr.blocks, blk); app_err != nil {
			return .Out_Of_Budget
		}
	}
	src_pos := 0
	dst_idx := arr.count
	for src_pos < len(vals) {
		block_idx := int(dst_idx / u32(CAP))
		slot := int(dst_idx % u32(CAP))
		take := min(len(vals) - src_pos, CAP - slot)
		copy(arr.blocks[block_idx].items[slot : slot + take], vals[src_pos : src_pos + take])
		src_pos += take
		dst_idx += u32(take)
	}
	arr.count = next_idx
	return .None
}

@(private="file")
_paged_contiguous_slice :: proc "contextless" (arr: ^Paged_Array($T, $CAP), offset, count: u32) -> (s: []T, ok: bool) {
	if count == 0 {
		return nil, true
	}
	if offset >= arr.count || u64(offset) + u64(count) > u64(arr.count) {
		return nil, false
	}
	block_idx := int(offset / u32(CAP))
	slot := int(offset % u32(CAP))
	if slot + int(count) > CAP {
		return nil, false
	}
	return arr.blocks[block_idx].items[slot : slot + int(count)], true
}

@(private="file")
_paged_copy_out :: proc "contextless" (arr: ^Paged_Array($T, $CAP), offset: u32, dst: []T) -> int {
	if len(dst) == 0 || offset >= arr.count {
		return 0
	}
	avail := int(arr.count - offset)
	total := min(len(dst), avail)
	copied := 0
	src_idx := offset
	for copied < total {
		block_idx := int(src_idx / u32(CAP))
		slot := int(src_idx % u32(CAP))
		take := min(total - copied, CAP - slot)
		copy(dst[copied : copied + take], arr.blocks[block_idx].items[slot : slot + take])
		copied += take
		src_idx += u32(take)
	}
	return copied
}

@(private="file", require_results)
_paged_get :: proc "contextless" (arr: ^Paged_Array($T, $CAP), index: u32) -> (val: T, ok: bool) {
	if index >= arr.count {
		return {}, false
	}
	return arr.blocks[index / u32(CAP)].items[index % u32(CAP)], true
}

@(private="file", require_results)
_bucket_append :: proc(b: ^Bucket_Head, prim_id: u32, alloc: mem.Allocator) -> IR_Error {
	if b.last == nil || int(b.last.len) >= BUCKET_BLOCK_CAP {
		blk, err := new(Bucket_Block, alloc)
		if err != nil {
			return .Out_Of_Budget
		}
		if b.first == nil {
			b.first = blk
		} else {
			b.last.next = blk
		}
		b.last = blk
	}
	b.last.ids[b.last.len] = prim_id
	b.last.len += 1
	b.count += 1
	return .None
}
