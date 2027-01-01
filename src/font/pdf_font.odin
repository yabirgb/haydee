package haydee_font

import "base:runtime"
import common "../common"
import pdf "../pdf"

// High-level PDF font resolver (`ISO 32000-1 §9.5-§9.10`):
// - Subtypes: /Type1, /MMType1, /TrueType, /Type0 (/CIDFontType0, /CIDFontType2), /Type3
// - Encodings: base encoding + /Differences, predefined CJK CMaps, embedded CMap streams
// - Widths: hostile-capped simple /Widths (`cadena_repetida`), O(log N) /W and /W2 interval maps
//   (`fuente_directa`, `tounicode_rango`, `W2`), Standard-14 width overrides
// - Embedded fonts: /FontFile (Type1 PFA/PFB), /FontFile2 (TrueType), /FontFile3 (/Type1C, /CIDFontType0C, /OpenType)
// - /ToUnicode CMap extraction and open/system/geometric fallback rendering

DEFAULT_FONT_STREAM_MAX_BYTES  :: i64(32 * 1024 * 1024)
DEFAULT_CMAP_STREAM_MAX_BYTES  :: i64(16 * 1024 * 1024)
DEFAULT_CIDMAP_MAX_BYTES       :: i64(16 * 1024 * 1024)
MAX_SIMPLE_WIDTHS_COUNT        :: 256
MAX_DIFFERENCES_ITEMS          :: 4096
MAX_CID_W_ENTRIES              :: 1_000_000
MAX_TYPE3_CHARPROCS            :: 65_536
MAX_PDF_CLONE_DEPTH            :: 32

PDF_Font_Subtype :: enum u8 {
	Unknown = 0,
	Type1,
	MMType1,
	TrueType,
	Type0,
	Type3,
}

CID_Font_Subtype :: enum u8 {
	None = 0,
	CIDFontType0,
	CIDFontType2,
}

Embedded_Font_Kind :: enum u8 {
	None = 0,
	TrueType,
	OpenType_CFF,
	CFF,
	Type1,
}

Font_Code :: struct {
	cid:        u32,
	bytes:      [4]u8,
	byte_len:   u8,
	cid_mapped: bool,
}

Type3_Glyph_Proc :: struct {
	name:      string,
	stream:    pdf.Stream_Ref,
	owner_ref: pdf.Obj_Ref,
}

CID_W_Entry :: struct {
	c_first:   i64,
	c_last:    i64,
	is_array:  bool,
	uniform_w: f64,
	arr_off:   u32,
	arr_len:   u32,
	seq:       u32,
}

CID_W2_Triple :: struct {
	w1: f64,
	vx: f64,
	vy: f64,
}

CID_W2_Entry :: struct {
	c_first:  i64,
	c_last:   i64,
	is_array: bool,
	uniform:  CID_W2_Triple,
	arr_off:  u32,
	arr_len:  u32,
	seq:      u32,
}

CID_Width_Map :: struct {
	default_w:   f64,
	entries:     [dynamic]CID_W_Entry,
	max_hi:      [dynamic]i64,
	max_seq:     [dynamic]u32,
	pool:        [dynamic]f64,
	next_seq:    u32,
	is_disjoint: bool,
}

CID_W2_Map :: struct {
	default_vy:  f64,
	default_w1:  f64,
	entries:     [dynamic]CID_W2_Entry,
	max_hi:      [dynamic]i64,
	max_seq:     [dynamic]u32,
	pool:        [dynamic]CID_W2_Triple,
	next_seq:    u32,
	is_disjoint: bool,
}

Resolved_Font :: struct {
	allocator:            runtime.Allocator,
	meta_arena:           common.Bounded_Arena,

	subtype:              PDF_Font_Subtype,
	cid_subtype:          CID_Font_Subtype,
	base_font:            string,
	std14_id:             Std14_ID,
	fallback_role:        Fallback_Role,

	// Simple font state & encodings
	encoding:             Encoding_Table,
	has_pdf_encoding:     bool,
	is_symbolic:          bool,
	flags:                i64,
	first_char:           int,
	last_char:            int,
	has_widths:           bool,
	widths:               [256]f64,
	missing_width:        f64,
	bbox:                 common.Rect,
	font_matrix:          common.Matrix,
	ascent:               f64,
	descent:              f64,
	cap_height:           f64,
	italic_angle:         f64,

	// Type0 / CIDFont state
	cmap:                 CMap_Table,
	has_cmap:             bool,
	cjk_info:             CJK_CMap_Info,
	cid_collection:       CJK_Collection,
	cid_w:                CID_Width_Map,
	cid_w2:               CID_W2_Map,
	cid_to_gid_identity:  bool,
	cid_to_gid_stream:    []u8,

	// ToUnicode CMap
	to_unicode:           CMap_Table,
	has_to_unicode:       bool,

	// Embedded font data (owned slice) + parsed font program
	embedded_kind:        Embedded_Font_Kind,
	embedded_bytes:       []u8,
	sfnt:                 SFNT_Font,
	cff:                  CFF_Font,
	type1:                Type1_Font,

	// Type3 resources & glyph procedure streams
	type3_procs:          [dynamic]Type3_Glyph_Proc,
	type3_proc_map:       map[string]int,
	type3_resources:      pdf.Dict,
	has_type3_resources:  bool,
}

Font_Cache_Key :: union {
	pdf.Obj_Ref,
	uintptr,
}

Resolved_Font_Cache :: struct {
	allocator:      runtime.Allocator,
	entries:        map[Font_Cache_Key]^Resolved_Font,
	failed_entries: map[Font_Cache_Key]Font_Error,
}

// -----------------------------------------------------------------------------
// Cache Helpers (O(1) reuse across millions of `Tf` ops like `fuentes_alias`)
// -----------------------------------------------------------------------------

font_cache_init :: proc(c: ^Resolved_Font_Cache, allocator := context.allocator) {
	if c == nil {
		return
	}
	c^ = Resolved_Font_Cache{
		allocator      = allocator,
		entries        = make(map[Font_Cache_Key]^Resolved_Font, 0, allocator),
		failed_entries = make(map[Font_Cache_Key]Font_Error, 0, allocator),
	}
}

font_cache_destroy :: proc(c: ^Resolved_Font_Cache) {
	if c == nil {
		return
	}
	for _, rf in c.entries {
		if rf != nil {
			font_destroy(rf)
			free(rf, c.allocator)
		}
	}
	delete(c.entries)
	delete(c.failed_entries)
	c^ = {}
}

font_cache_get_or_resolve :: proc(
	c: ^Resolved_Font_Cache,
	doc: ^pdf.Document,
	font_obj: pdf.Object,
	owner_ref := pdf.Obj_Ref{},
	fallbacks: ^Fallback_Registry = nil,
) -> (rf: ^Resolved_Font, err: Font_Error) {
	if c == nil || doc == nil {
		return nil, .Invalid_Argument
	}
	key, has_key := _font_cache_key(font_obj)
	if has_key {
		if cached, ok := c.entries[key]; ok {
			return cached, .None
		}
		if ferr, failed := c.failed_entries[key]; failed {
			return nil, ferr
		}
	}

	resolved, rerr := font_resolve_pdf_font(doc, font_obj, owner_ref, fallbacks, c.allocator)
	if rerr != .None {
		if has_key {
			c.failed_entries[key] = rerr
		}
		return nil, rerr
	}
	ptr, aerr := new(Resolved_Font, c.allocator)
	if aerr != nil {
		font_destroy(&resolved)
		return nil, .Out_Of_Budget
	}
	ptr^ = resolved
	if has_key {
		c.entries[key] = ptr
	} else {
		// Still store under unique heap pointer so destroy frees it cleanly.
		c.entries[uintptr(ptr)] = ptr
	}
	return ptr, .None
}

@(private="file", require_results)
_font_cache_key :: proc "contextless" (font_obj: pdf.Object) -> (key: Font_Cache_Key, ok: bool) {
	#partial switch v in font_obj {
	case pdf.Obj_Ref:
		if v.num != 0 {
			return v, true
		}
	case pdf.Dict:
		if raw_data(v.entries) != nil {
			return uintptr(raw_data(v.entries)), true
		}
	}
	return {}, false
}

// -----------------------------------------------------------------------------
// Main PDF Font Resolver & Lifecycle
// -----------------------------------------------------------------------------

font_resolve_pdf_font :: proc(
	doc: ^pdf.Document,
	font_obj: pdf.Object,
	owner_ref := pdf.Obj_Ref{},
	fallbacks: ^Fallback_Registry = nil,
	allocator := context.allocator,
) -> (rf: Resolved_Font, err: Font_Error) {
	if doc == nil {
		return {}, .Invalid_Argument
	}

	rf = Resolved_Font{
		allocator           = allocator,
		font_matrix         = common.Matrix{0.001, 0, 0, 0.001, 0, 0},
		bbox                = common.RECT_EMPTY,
		cid_to_gid_identity = true,
		type3_procs         = make([dynamic]Type3_Glyph_Proc, allocator),
		type3_proc_map      = make(map[string]int, 32, allocator),
	}
	if aerr := common.bounded_arena_init(&rf.meta_arena, 8 * 1024 * 1024, single_thread = true); aerr != nil {
		font_destroy(&rf)
		return {}, .Out_Of_Budget
	}
	_cid_w_init(&rf.cid_w, 1000.0, allocator)
	_cid_w2_init(&rf.cid_w2, 880.0, -1000.0, allocator)
	fail_cleanup :: proc(r: ^Resolved_Font, e: Font_Error) -> (Resolved_Font, Font_Error) {
		font_destroy(r)
		return {}, e
	}

	font_dict: pdf.Dict
	owned_font: pdf.Object
	font_owned := false
	eff_owner := owner_ref

	#partial switch v in font_obj {
	case pdf.Dict:
		font_dict = v
	case pdf.Obj_Ref:
		resolved, rerr := pdf.resolve_object(doc, v, allocator)
		if rerr != .None {
			return fail_cleanup(&rf, .Out_Of_Budget if rerr == .Budget_Exceeded else .Truncated_Data)
		}
		owned_font = resolved
		font_owned = true
		eff_owner = v
		d, is_d := resolved.(pdf.Dict)
		if !is_d {
			pdf.free_object(&owned_font, allocator)
			return fail_cleanup(&rf, .Corrupt_Header)
		}
		font_dict = d
	case:
		return fail_cleanup(&rf, .Invalid_Argument)
	}
	defer if font_owned {
		pdf.free_object(&owned_font, allocator)
	}

	sub_name, has_sub := _dict_resolve_name(doc, font_dict, "Subtype", allocator)
	if !has_sub {
		return fail_cleanup(&rf, .Corrupt_Header)
	}
	switch sub_name {
	case "Type1":    rf.subtype = .Type1
	case "MMType1":  rf.subtype = .MMType1
	case "TrueType": rf.subtype = .TrueType
	case "Type0":    rf.subtype = .Type0
	case "Type3":    rf.subtype = .Type3
	case:            return fail_cleanup(&rf, .Unsupported_Format)
	}

	if bf, has_bf := _dict_resolve_name(doc, font_dict, "BaseFont", allocator); has_bf {
		cloned_bf, cerr := common.arena_clone_string(&rf.meta_arena, bf)
		if cerr != nil {
			return fail_cleanup(&rf, .Out_Of_Budget)
		}
		rf.base_font = cloned_bf
	} else if nm, has_nm := _dict_resolve_name(doc, font_dict, "Name", allocator); has_nm {
		cloned_nm, cerr := common.arena_clone_string(&rf.meta_arena, nm)
		if cerr != nil {
			return fail_cleanup(&rf, .Out_Of_Budget)
		}
		rf.base_font = cloned_nm
	}
	rf.std14_id = std14_canonical_id(rf.base_font)

	// Parse optional /ToUnicode stream regardless of font subtype.
	_parse_to_unicode(doc, font_dict, eff_owner, &rf, allocator)

	if rf.subtype == .Type0 {
		if terr := _resolve_type0_font(doc, font_dict, eff_owner, &rf, fallbacks, allocator); terr != .None {
			return fail_cleanup(&rf, terr)
		}
		return rf, .None
	}

	// Simple fonts: Type1, MMType1, TrueType, Type3
	if rf.subtype == .Type3 {
		if terr := _resolve_type3_font(doc, font_dict, eff_owner, &rf, allocator); terr != .None {
			return fail_cleanup(&rf, terr)
		}
		return rf, .None
	}

	if serr := _resolve_simple_font(doc, font_dict, eff_owner, &rf, fallbacks, allocator); serr != .None {
		return fail_cleanup(&rf, serr)
	}
	return rf, .None
}

font_destroy :: proc(rf: ^Resolved_Font) {
	if rf == nil {
		return
	}
	switch rf.embedded_kind {
	case .None:
	case .TrueType:
		sfnt_destroy(&rf.sfnt)
	case .OpenType_CFF:
		cff_destroy(&rf.cff)
		sfnt_destroy(&rf.sfnt)
	case .CFF:
		cff_destroy(&rf.cff)
	case .Type1:
		type1_destroy(&rf.type1)
	}
	if len(rf.embedded_bytes) > 0 {
		delete(rf.embedded_bytes, rf.allocator)
	}
	if len(rf.cid_to_gid_stream) > 0 {
		delete(rf.cid_to_gid_stream, rf.allocator)
	}
	if rf.has_cmap {
		cmap_destroy(&rf.cmap)
	}
	if rf.has_to_unicode {
		cmap_destroy(&rf.to_unicode)
	}
	_cid_w_destroy(&rf.cid_w)
	_cid_w2_destroy(&rf.cid_w2)
	delete(rf.type3_procs)
	delete(rf.type3_proc_map)
	common.bounded_arena_destroy(&rf.meta_arena)
	rf^ = {}
}

// -----------------------------------------------------------------------------
// Runtime Decoding, Metrics, Unicode & Outline Queries
// -----------------------------------------------------------------------------

@(require_results)
font_is_vertical :: proc "contextless" (rf: ^Resolved_Font) -> bool {
	if rf == nil || !rf.has_cmap {
		return false
	}
	return rf.cmap.wmode == .Vertical
}

// Consumes one character code starting at `input[0:]` according to the font's CMap/encoding.
@(require_results)
font_next_code :: proc "contextless" (rf: ^Resolved_Font, input: []u8) -> (code: Font_Code, consumed: int) {
	if rf == nil || len(input) == 0 {
		return {}, 0
	}
	if rf.subtype == .Type0 && rf.has_cmap {
		cid, used, ok := cmap_next_cid(&rf.cmap, input)
		n := clamp(used, 1, min(4, len(input)))
		code.cid = cid
		code.byte_len = u8(n)
		code.cid_mapped = ok
		for i in 0..<n {
			code.bytes[i] = input[i]
		}
		return code, n
	}

	// Simple fonts always consume 1 byte per code.
	code.cid = u32(input[0])
	code.bytes[0] = input[0]
	code.byte_len = 1
	code.cid_mapped = true
	return code, 1
}

// Returns advance vector `(dx, dy)` in **unscaled 1-pt text space** (before applying font_size `T_fs`).
@(require_results)
font_code_advance_text :: proc(
	rf: ^Resolved_Font,
	code: Font_Code,
	fallbacks: ^Fallback_Registry = nil,
) -> common.Vec2 {
	if rf == nil {
		return {}
	}
	if rf.subtype == .Type3 {
		w := font_simple_width_units(rf, code.bytes[0], fallbacks)
		return common.mat_transform_vector(rf.font_matrix, common.Vec2{w, 0})
	}
	if rf.subtype == .Type0 {
		w0 := _cid_width_lookup(&rf.cid_w, rf.cid_w.default_w, code.cid)
		if font_is_vertical(rf) {
			w1, _, _ := _cid_w2_lookup(&rf.cid_w2, code.cid, w0)
			return common.Vec2{0, w1 * 0.001}
		}
		return common.Vec2{w0 * 0.001, 0}
	}

	w0 := font_simple_width_units(rf, code.bytes[0], fallbacks)
	return common.Vec2{w0 * 0.001, 0}
}

// Returns vertical origin displacement `(-vx, -vy)` in **unscaled 1-pt text space** when `WMode == 1`, else `{0, 0}`.
@(require_results)
font_code_vertical_origin_text :: proc "contextless" (rf: ^Resolved_Font, code: Font_Code) -> common.Vec2 {
	if rf == nil || rf.subtype != .Type0 || !font_is_vertical(rf) {
		return {}
	}
	w0 := _cid_width_lookup(&rf.cid_w, rf.cid_w.default_w, code.cid)
	_, vx, vy := _cid_w2_lookup(&rf.cid_w2, code.cid, w0)
	return common.Vec2{-vx * 0.001, -vy * 0.001}
}

// Returns horizontal glyph width for a simple font in PDF glyph-width units (1/1000 em for Type1/TT, glyph space for Type3).
@(require_results)
font_simple_width_units :: proc(
	rf: ^Resolved_Font,
	code: u8,
	fallbacks: ^Fallback_Registry = nil,
) -> f64 {
	if rf == nil {
		return 0
	}
	if rf.has_widths {
		if int(code) >= rf.first_char && int(code) <= rf.last_char {
			return rf.widths[code]
		}
		return rf.missing_width
	}

	if rf.std14_id != .None {
		gname := font_simple_glyph_name(rf, code)
		if w, ok := std14_glyph_width(rf.std14_id, gname); ok {
			return w
		}
		return std14_metrics(rf.std14_id).missing_width
	}

	// Query embedded font program's intrinsic glyph advance if `/Widths` was omitted.
	switch rf.embedded_kind {
	case .None:
	case .TrueType, .OpenType_CFF:
		gid := _simple_sfnt_gid(rf, code)
		if rf.sfnt.units_per_em > 0 {
			adv, _ := sfnt_glyph_advance_units(&rf.sfnt, gid)
			return f64(adv) * 1000.0 / f64(rf.sfnt.units_per_em)
		}
	case .CFF:
		gid := _simple_cff_gid(rf, code)
		tmp: Outline
		outline_init(&tmp, context.temp_allocator)
		defer outline_destroy(&tmp)
		if cff_extract_glyph_outline(&rf.cff, gid, &tmp) == .None {
			return tmp.advance_width * rf.cff.font_matrix.a * 1000.0
		}
	case .Type1:
		gname := font_simple_glyph_name(rf, code)
		tmp: Outline
		outline_init(&tmp, context.temp_allocator)
		defer outline_destroy(&tmp)
		if type1_extract_glyph_outline(&rf.type1, gname, &tmp) == .None {
			return tmp.advance_width * rf.type1.font_matrix.a * 1000.0
		}
	}

	if fallbacks != nil {
		if face := fallback_resolve_role(fallbacks, rf.fallback_role); face != nil {
			gname := font_simple_glyph_name(rf, code)
			cp := rune(0)
			if r, ok := font_first_rune_simple(rf, code); ok {
				cp = r
			}
			if gid, ok := fallback_face_lookup_gid(face, gname, cp); ok && face.sfnt.units_per_em > 0 {
				adv, _ := sfnt_glyph_advance_units(&face.sfnt, gid)
				return f64(adv) * 1000.0 / f64(face.sfnt.units_per_em)
			}
		}
	}

	return rf.missing_width if rf.missing_width > 0 else 500.0
}

@(require_results)
font_simple_glyph_name :: proc "contextless" (rf: ^Resolved_Font, code: u8) -> string {
	if rf == nil {
		return ".notdef"
	}
	if rf.has_pdf_encoding || (rf.embedded_kind != .Type1 && rf.embedded_kind != .CFF) {
		return encoding_glyph_name(&rf.encoding, code)
	}
	if rf.embedded_kind == .Type1 {
		return type1_glyph_name_for_code(&rf.type1, code, nil)
	}
	// CFF built-in encoding if no explicit PDF /Encoding
	gid := rf.cff.encoding_gids[code]
	if int(gid) < len(rf.cff.charset_sids) {
		nm := cff_sid_string(&rf.cff, rf.cff.charset_sids[gid])
		if len(nm) > 0 {
			return nm
		}
	}
	return encoding_glyph_name(&rf.encoding, code)
}

// Extracts Unicode runes for `code` using `/ToUnicode` -> predefined CMap -> glyph-name AGL rules.
@(require_results)
font_code_to_unicode :: proc(rf: ^Resolved_Font, code: Font_Code, out_runes: []rune) -> int {
	if rf == nil || code.byte_len == 0 || len(out_runes) == 0 {
		return 0
	}
	c_copy := code
	cslice := c_copy.bytes[:c_copy.byte_len]

	if rf.has_to_unicode {
		if n, ok := cmap_lookup_unicode(&rf.to_unicode, cslice, out_runes); ok && n > 0 {
			return n
		}
		if code.byte_len == 1 && len(rf.to_unicode.bf_by_len[2].items) > 0 {
			padded := [2]u8{0, code.bytes[0]}
			if n, ok := cmap_lookup_unicode(&rf.to_unicode, padded[:], out_runes); ok && n > 0 {
				return n
			}
		} else if code.byte_len == 2 && code.bytes[0] == 0 && len(rf.to_unicode.bf_by_len[1].items) > 0 {
			single := [1]u8{code.bytes[1]}
			if n, ok := cmap_lookup_unicode(&rf.to_unicode, single[:], out_runes); ok && n > 0 {
				return n
			}
		}
	}

	if rf.subtype == .Type0 {
		if rf.has_cmap {
			if n, ok := cmap_lookup_unicode(&rf.cmap, cslice, out_runes); ok && n > 0 {
				return n
			}
		}
		if r, ok := cjk_code_to_rune(rf.cjk_info.kind, cslice, rf.cjk_info.is_utf16); ok {
			out_runes[0] = r
			return 1
		}
		return 0
	}

	gname := font_simple_glyph_name(rf, code.bytes[0])
	return glyph_name_to_runes(gname, out_runes)
}

@(require_results)
font_first_rune_simple :: proc(rf: ^Resolved_Font, code: u8) -> (r: rune, ok: bool) {
	if rf == nil {
		return 0, false
	}
	fc := Font_Code{cid = u32(code), byte_len = 1, cid_mapped = true}
	fc.bytes[0] = code
	buf: [4]rune
	if font_code_to_unicode(rf, fc, buf[:]) > 0 {
		return buf[0], true
	}
	return 0, false
}

// Extracts glyph vector contour outline in **1-pt text space** into `out` and sets `out.advance_width`
// to the resolved horizontal PDF advance in 1-pt text space.
// For `/Type3`, returns `.Unsupported_Format` — callers execute `font_type3_charproc` instead.
font_extract_code_outline :: proc(
	rf: ^Resolved_Font,
	code: Font_Code,
	out: ^Outline,
	ppem: f64 = 0,
	hint_mode: Hint_Mode = .Auto_Fallback,
	fallbacks: ^Fallback_Registry = nil,
) -> Font_Error {
	if rf == nil || out == nil {
		return .Invalid_Argument
	}
	if rf.subtype == .Type3 {
		return .Unsupported_Format
	}
	outline_clear(out)

	adv_vec := font_code_advance_text(rf, code, fallbacks)
	defer {
		if rf.subtype == .Type0 && !font_is_vertical(rf) {
			out.advance_width = adv_vec.x
		} else if rf.subtype != .Type0 {
			out.advance_width = adv_vec.x
		}
	}

	if rf.subtype == .Type0 {
		return _extract_type0_outline(rf, code, out, ppem, hint_mode, fallbacks)
	}
	return _extract_simple_outline(rf, code.bytes[0], out, ppem, hint_mode, fallbacks)
}

// Returns the Type3 CharProc stream descriptor for a 1-byte character code, if defined.
@(require_results)
font_type3_charproc :: proc(rf: ^Resolved_Font, code: u8) -> (gp: Type3_Glyph_Proc, ok: bool) {
	if rf == nil || rf.subtype != .Type3 {
		return {}, false
	}
	gname := encoding_glyph_name(&rf.encoding, code)
	if gname == ".notdef" {
		if idx, found := rf.type3_proc_map[".notdef"]; found && idx < len(rf.type3_procs) {
			return rf.type3_procs[idx], true
		}
		return {}, false
	}
	if idx, found := rf.type3_proc_map[gname]; found && idx < len(rf.type3_procs) {
		return rf.type3_procs[idx], true
	}
	return {}, false
}

@(require_results)
font_type3_resources :: proc "contextless" (rf: ^Resolved_Font) -> (dict: pdf.Dict, ok: bool) {
	if rf == nil || rf.subtype != .Type3 || !rf.has_type3_resources {
		return {}, false
	}
	return rf.type3_resources, true
}

// -----------------------------------------------------------------------------
// Internal Simple Font, Type0, Type3, and Embedded Font Parsers
// -----------------------------------------------------------------------------

@(private="file")
_resolve_simple_font :: proc(
	doc: ^pdf.Document,
	font_dict: pdf.Dict,
	owner_ref: pdf.Obj_Ref,
	rf: ^Resolved_Font,
	fallbacks: ^Fallback_Registry,
	allocator: runtime.Allocator,
) -> Font_Error {
	_ = fallbacks

	// Resolve FontDescriptor if present
	fd_dict, fd_owned, has_fd := _dict_resolve_dict(doc, font_dict, "FontDescriptor", allocator)
	defer if has_fd {
		_free_if_owned(&fd_owned, allocator)
	}

	if has_fd {
		_parse_font_descriptor(doc, fd_dict, owner_ref, rf, allocator)
	} else if rf.std14_id != .None {
		sm := std14_metrics(rf.std14_id)
		rf.missing_width = sm.missing_width
		rf.ascent        = sm.ascent
		rf.descent       = sm.descent
		rf.cap_height    = sm.cap_height
		rf.italic_angle  = sm.italic_angle
		rf.bbox          = sm.bbox
		rf.is_symbolic   = sm.is_symbolic
	}

	// Default encoding before applying explicit /Encoding entry
	def_enc := Encoding_Kind.Standard
	if rf.std14_id != .None {
		def_enc = std14_metrics(rf.std14_id).default_encoding
	} else if rf.subtype == .TrueType && !rf.is_symbolic {
		def_enc = .WinAnsi
	}
	encoding_init(&rf.encoding, def_enc)
	rf.has_pdf_encoding = _parse_pdf_encoding(doc, font_dict, &rf.encoding, def_enc, &rf.meta_arena, allocator)

	// Parse bounded /Widths array (ISO 32000-1 §9.6.2, capped against `cadena_repetida`)
	_parse_simple_widths(doc, font_dict, rf, allocator)

	// Parse embedded font program (/FontFile, /FontFile2, /FontFile3).
	// If the embedded font stream is corrupt/unparseable, fall back to a substitute font
	// rather than dropping all text on the page.
	if has_fd {
		_ = _load_embedded_font_from_descriptor(doc, fd_dict, owner_ref, rf, allocator)
	}

	if rf.embedded_kind == .None {
		rf.fallback_role = fallback_role_for_pdf_font(rf.base_font, rf.flags, .Identity, false)
	}
	return .None
}

@(private="file")
_CMap_Chain_Entry :: struct {
	stm:   pdf.Stream_Ref,
	owner: pdf.Obj_Ref,
	owned: pdf.Object,
	owns:  bool,
}

@(private="file", require_results)
_load_type0_cmap_with_usecmap :: proc(
	doc: ^pdf.Document,
	rf: ^Resolved_Font,
	enc_stm: pdf.Stream_Ref,
	enc_owner: pdf.Obj_Ref,
	allocator: runtime.Allocator,
) -> (err: Font_Error) {
	MAX_USECMAP_DEPTH :: 16
	chain: [MAX_USECMAP_DEPTH]_CMap_Chain_Entry
	visited: [MAX_USECMAP_DEPTH]pdf.Obj_Ref
	chain_len := 1
	visited_len := 0
	chain[0] = _CMap_Chain_Entry{stm = enc_stm, owner = enc_owner}
	if enc_owner.num != 0 {
		visited[0] = enc_owner
		visited_len = 1
	}
	defer {
		for i in 0..<chain_len {
			if chain[i].owns {
				pdf.free_object(&chain[i].owned, allocator)
			}
		}
	}

	predef_base: string

	cur_stm := enc_stm
	for {
		use_obj, has_use := pdf.dict_get(cur_stm.dict, "UseCMap")
		if !has_use {
			break
		}
		if nm, is_nm := use_obj.(pdf.Name); is_nm {
			if binfo, ok_b := cjk_cmap_lookup_info(string(nm)); ok_b {
				predef_base = binfo.name
			}
			break
		}
		if s_direct, is_s := use_obj.(pdf.Stream_Ref); is_s {
			if chain_len >= MAX_USECMAP_DEPTH {
				return .Stack_Overflow
			}
			chain[chain_len] = _CMap_Chain_Entry{stm = s_direct, owner = enc_owner}
			chain_len += 1
			cur_stm = s_direct
			continue
		}
		ref, is_ref := use_obj.(pdf.Obj_Ref)
		if !is_ref {
			break
		}
		for vi in 0..<visited_len {
			if visited[vi].num == ref.num && visited[vi].gen == ref.gen {
				return .Corrupt_Header
			}
		}
		if chain_len >= MAX_USECMAP_DEPTH || visited_len >= MAX_USECMAP_DEPTH {
			return .Stack_Overflow
		}
		visited[visited_len] = ref
		visited_len += 1

		res, rerr := pdf.resolve_object(doc, ref, allocator)
		if rerr != .None {
			return .Truncated_Data
		}
		#partial switch rv in res {
		case pdf.Stream_Ref:
			chain[chain_len] = _CMap_Chain_Entry{
				stm   = rv,
				owner = ref,
				owned = res,
				owns  = true,
			}
			chain_len += 1
			cur_stm = rv
		case pdf.Name:
			if binfo, ok_b := cjk_cmap_lookup_info(string(rv)); ok_b {
				predef_base = binfo.name
			}
			tmp := res
			pdf.free_object(&tmp, allocator)
		case:
			tmp := res
			pdf.free_object(&tmp, allocator)
			return .Unsupported_Format
		}
		if len(predef_base) > 0 {
			break
		}
	}

	_cmap_init_empty(&rf.cmap, "", .Horizontal, is_identity = false, arena_cap = 4 * 1024 * 1024, allocator = allocator) or_return
	defer if err != .None {
		cmap_destroy(&rf.cmap)
	}

	if len(predef_base) > 0 {
		info := _cjk_cmap_populate(&rf.cmap, predef_base, init_empty = false, build_indices = false, allocator = allocator) or_return
		rf.cjk_info = info
		rf.cid_collection = info.collection
	}

	for i := chain_len - 1; i >= 0; i -= 1 {
		entry := chain[i]
		cmap_bytes, serr := _decode_pdf_stream(doc, entry.stm, entry.owner, DEFAULT_CMAP_STREAM_MAX_BYTES, allocator)
		if serr != .None {
			return serr
		}
		resolve_inner_usecmap := (i == chain_len - 1) && (len(predef_base) == 0)
		perr := _cmap_parse_into(&rf.cmap, cmap_bytes, DEFAULT_CMAP_MAX_TOKENS, resolve_usecmap = resolve_inner_usecmap, build_indices = (i == 0))
		if len(cmap_bytes) > 0 {
			delete(cmap_bytes, allocator)
		}
		if perr != .None {
			return perr
		}
	}
	return .None
}

@(private="file")
_resolve_type0_font :: proc(
	doc: ^pdf.Document,
	font_dict: pdf.Dict,
	owner_ref: pdf.Obj_Ref,
	rf: ^Resolved_Font,
	fallbacks: ^Fallback_Registry,
	allocator: runtime.Allocator,
) -> Font_Error {
	_ = fallbacks

	// 1. Parse /Encoding (predefined name or embedded CMap stream)
	enc_obj, has_enc := pdf.dict_get(font_dict, "Encoding")
	if !has_enc {
		return .Corrupt_Header
	}

	enc_owned: pdf.Object
	enc_is_owned := false
	enc_owner := owner_ref
	if ref, is_ref := enc_obj.(pdf.Obj_Ref); is_ref {
		res, rerr := pdf.resolve_object(doc, ref, allocator)
		if rerr != .None {
			return .Truncated_Data
		}
		enc_owned = res
		enc_is_owned = true
		enc_obj = res
		enc_owner = ref
	}
	defer if enc_is_owned {
		pdf.free_object(&enc_owned, allocator)
	}

	switch ev in enc_obj {
	case pdf.Name:
		info, berr := cjk_cmap_build(&rf.cmap, string(ev), allocator)
		if berr != .None {
			return berr
		}
		rf.cjk_info = info
		rf.cid_collection = info.collection
		rf.has_cmap = true
	case pdf.Stream_Ref:
		_load_type0_cmap_with_usecmap(doc, rf, ev, enc_owner, allocator) or_return
		rf.has_cmap = true
	case bool, i64, f64, pdf.Pdf_String, pdf.Array, pdf.Dict, pdf.Obj_Ref:
		return .Unsupported_Format
	}

	// 2. Resolve /DescendantFonts (1-element array pointing to CIDFont dict)
	desc_arr, desc_owned, has_desc := _dict_resolve_array(doc, font_dict, "DescendantFonts", allocator)
	if !has_desc || len(desc_arr.items) == 0 {
		if has_desc {
			_free_if_owned(&desc_owned, allocator)
		}
		return .Corrupt_Header
	}
	defer _free_if_owned(&desc_owned, allocator)

	cid_dict: pdf.Dict
	cid_owned: pdf.Object
	cid_is_owned := false
	cid_owner := owner_ref

	first_desc := desc_arr.items[0]
	#partial switch d in first_desc {
	case pdf.Dict:
		cid_dict = d
	case pdf.Obj_Ref:
		res, rerr := pdf.resolve_object(doc, d, allocator)
		if rerr != .None {
			return .Truncated_Data
		}
		cid_owned = res
		cid_is_owned = true
		cid_owner = d
		dd, is_d := res.(pdf.Dict)
		if !is_d {
			pdf.free_object(&cid_owned, allocator)
			return .Corrupt_Header
		}
		cid_dict = dd
	case:
		return .Corrupt_Header
	}
	defer if cid_is_owned {
		pdf.free_object(&cid_owned, allocator)
	}

	if sub_n, has_sn := _dict_resolve_name(doc, cid_dict, "Subtype", allocator); has_sn {
		switch sub_n {
		case "CIDFontType0": rf.cid_subtype = .CIDFontType0
		case "CIDFontType2": rf.cid_subtype = .CIDFontType2
		case: return .Unsupported_Format
		}
	} else {
		return .Corrupt_Header
	}

	// 3. Parse /CIDSystemInfo Ordering for fallback CJK selection
	if csi, csi_owned, has_csi := _dict_resolve_dict(doc, cid_dict, "CIDSystemInfo", allocator); has_csi {
		if ord, has_ord := _dict_resolve_string(doc, csi, "Ordering", allocator); has_ord {
			switch ord {
			case "Japan1":   rf.cid_collection = .Japan1
			case "GB1":      rf.cid_collection = .GB1
			case "CNS1":     rf.cid_collection = .CNS1
			case "Korea1":   rf.cid_collection = .Korea1
			case "Identity": if rf.cid_collection == .Identity { rf.cid_collection = .Identity }
			}
			if len(ord) > 0 {
				delete(ord, allocator)
			}
		}
		_free_if_owned(&csi_owned, allocator)
	}

	// 4. Parse /DW, /W, /DW2, /W2
	if dw, ok := _dict_resolve_number(doc, cid_dict, "DW", allocator); ok {
		rf.cid_w.default_w = dw
	}
	if w_arr, w_owned, has_w := _dict_resolve_array(doc, cid_dict, "W", allocator); has_w {
		_parse_cid_w_array(doc, w_arr, &rf.cid_w, allocator)
		_free_if_owned(&w_owned, allocator)
	}

	if dw2_arr, dw2_owned, has_dw2 := _dict_resolve_array(doc, cid_dict, "DW2", allocator); has_dw2 {
		if len(dw2_arr.items) >= 2 {
			if vy, ok0 := _obj_resolve_number(doc, dw2_arr.items[0], allocator); ok0 {
				rf.cid_w2.default_vy = vy
			}
			if w1, ok1 := _obj_resolve_number(doc, dw2_arr.items[1], allocator); ok1 {
				rf.cid_w2.default_w1 = w1
			}
		}
		_free_if_owned(&dw2_owned, allocator)
	}
	if w2_arr, w2_owned, has_w2 := _dict_resolve_array(doc, cid_dict, "W2", allocator); has_w2 {
		_parse_cid_w2_array(doc, w2_arr, &rf.cid_w2, allocator)
		_free_if_owned(&w2_owned, allocator)
	}

	// 5. Parse /CIDToGIDMap (Name /Identity or decoded binary BE16 stream)
	if map_obj, has_map := pdf.dict_get(cid_dict, "CIDToGIDMap"); has_map {
		map_owned: pdf.Object
		map_is_owned := false
		map_owner := cid_owner
		if mref, is_ref := map_obj.(pdf.Obj_Ref); is_ref {
			res, rerr := pdf.resolve_object(doc, mref, allocator)
			if rerr == .None {
				map_owned = res
				map_is_owned = true
				map_obj = res
				map_owner = mref
			}
		}
		defer if map_is_owned {
			pdf.free_object(&map_owned, allocator)
		}
		#partial switch mv in map_obj {
		case pdf.Name:
			rf.cid_to_gid_identity = string(mv) == "Identity"
		case pdf.Stream_Ref:
			data, serr := _decode_pdf_stream(doc, mv, map_owner, DEFAULT_CIDMAP_MAX_BYTES, allocator)
			if serr != .None {
				return serr
			}
			rf.cid_to_gid_stream = data
			rf.cid_to_gid_identity = false
		}
	}

	// 6. FontDescriptor + embedded FontFile*
	if fd_dict, fd_owned, has_fd := _dict_resolve_dict(doc, cid_dict, "FontDescriptor", allocator); has_fd {
		_parse_font_descriptor(doc, fd_dict, cid_owner, rf, allocator)
		_load_embedded_font_from_descriptor(doc, fd_dict, cid_owner, rf, allocator) or_return
		_free_if_owned(&fd_owned, allocator)
	}

	if rf.embedded_kind == .None {
		rf.fallback_role = fallback_role_for_pdf_font(rf.base_font, rf.flags, rf.cid_collection, true)
	}
	return .None
}

@(private="file")
_resolve_type3_font :: proc(
	doc: ^pdf.Document,
	font_dict: pdf.Dict,
	owner_ref: pdf.Obj_Ref,
	rf: ^Resolved_Font,
	allocator: runtime.Allocator,
) -> Font_Error {
	if fm_arr, fm_owned, has_fm := _dict_resolve_array(doc, font_dict, "FontMatrix", allocator); has_fm {
		if len(fm_arr.items) >= 6 {
			m: [6]f64
			ok_all := true
			for i in 0..<6 {
				v, ok := _obj_resolve_number(doc, fm_arr.items[i], allocator)
				if !ok {
					ok_all = false
					break
				}
				m[i] = v
			}
			if ok_all {
				rf.font_matrix = common.Matrix{m[0], m[1], m[2], m[3], m[4], m[5]}
			}
		}
		_free_if_owned(&fm_owned, allocator)
	}

	if bb_arr, bb_owned, has_bb := _dict_resolve_array(doc, font_dict, "FontBBox", allocator); has_bb {
		if len(bb_arr.items) >= 4 {
			x0, ok0 := _obj_resolve_number(doc, bb_arr.items[0], allocator)
			y0, ok1 := _obj_resolve_number(doc, bb_arr.items[1], allocator)
			x1, ok2 := _obj_resolve_number(doc, bb_arr.items[2], allocator)
			y1, ok3 := _obj_resolve_number(doc, bb_arr.items[3], allocator)
			if ok0 && ok1 && ok2 && ok3 {
				rf.bbox = common.rect_normalize(common.Rect{x0, y0, x1, y1})
			}
		}
		_free_if_owned(&bb_owned, allocator)
	}

	encoding_init(&rf.encoding, .Standard)
	rf.has_pdf_encoding = _parse_pdf_encoding(doc, font_dict, &rf.encoding, .Standard, &rf.meta_arena, allocator)
	_parse_simple_widths(doc, font_dict, rf, allocator)

	// Clone optional /Resources dictionary into `rf.meta_arena`
	if res_dict, res_owned, has_res := _dict_resolve_dict(doc, font_dict, "Resources", allocator); has_res {
		if cloned_res, cok := _clone_dict_to_arena(&rf.meta_arena, res_dict, 0); cok {
			rf.type3_resources = cloned_res
			rf.has_type3_resources = true
		}
		_free_if_owned(&res_owned, allocator)
	}

	// Collect /CharProcs glyph name -> cloned Stream_Ref + owner_ref
	if cp_dict, cp_owned, has_cp := _dict_resolve_dict(doc, font_dict, "CharProcs", allocator); has_cp {
		defer _free_if_owned(&cp_owned, allocator)
		limit := min(len(cp_dict.entries), MAX_TYPE3_CHARPROCS)
		for i in 0..<limit {
			entry := cp_dict.entries[i]
			cloned_name, cerr := common.arena_clone_string(&rf.meta_arena, entry.key)
			if cerr != nil {
				continue
			}
			stm_ref: pdf.Stream_Ref
			stm_owner := owner_ref
			got_stm := false

			#partial switch sv in entry.value {
			case pdf.Stream_Ref:
				stm_ref = sv
				got_stm = true
			case pdf.Obj_Ref:
				res, rerr := pdf.resolve_object(doc, sv, allocator)
				if rerr == .None {
					if st, is_st := res.(pdf.Stream_Ref); is_st {
						if cloned_stm, cok := _clone_stream_ref_to_arena(&rf.meta_arena, st, 0); cok {
							stm_ref = cloned_stm
							stm_owner = sv
							got_stm = true
						}
					}
					tmp := res
					pdf.free_object(&tmp, allocator)
				}
			}

			if got_stm {
				// Direct Stream_Ref was still backed by caller dict; clone it into meta_arena.
				if _, is_direct := entry.value.(pdf.Stream_Ref); is_direct {
					if cloned_stm, cok := _clone_stream_ref_to_arena(&rf.meta_arena, stm_ref, 0); cok {
						stm_ref = cloned_stm
					} else {
						got_stm = false
					}
				}
			}
			if got_stm {
				idx := len(rf.type3_procs)
				_, _ = append(&rf.type3_procs, Type3_Glyph_Proc{
					name      = cloned_name,
					stream    = stm_ref,
					owner_ref = stm_owner,
				})
				rf.type3_proc_map[cloned_name] = idx
			}
		}
	}

	return .None
}

// -----------------------------------------------------------------------------
// Embedded Font Loading, ToUnicode, Encoding, and Simple Widths
// -----------------------------------------------------------------------------

@(private="file")
_parse_font_descriptor :: proc(
	doc: ^pdf.Document,
	fd: pdf.Dict,
	owner_ref: pdf.Obj_Ref,
	rf: ^Resolved_Font,
	allocator: runtime.Allocator,
) {
	_ = owner_ref
	if fl, ok := _dict_resolve_int(doc, fd, "Flags", allocator); ok {
		rf.flags = fl
		rf.is_symbolic = (fl & 0x04) != 0
	}
	if mw, ok := _dict_resolve_number(doc, fd, "MissingWidth", allocator); ok {
		rf.missing_width = mw
	}
	if asc, ok := _dict_resolve_number(doc, fd, "Ascent", allocator); ok {
		rf.ascent = asc
	}
	if dsc, ok := _dict_resolve_number(doc, fd, "Descent", allocator); ok {
		rf.descent = dsc
	}
	if ch, ok := _dict_resolve_number(doc, fd, "CapHeight", allocator); ok {
		rf.cap_height = ch
	}
	if ia, ok := _dict_resolve_number(doc, fd, "ItalicAngle", allocator); ok {
		rf.italic_angle = ia
	}
	if bb, bb_owned, has_bb := _dict_resolve_array(doc, fd, "FontBBox", allocator); has_bb {
		if len(bb.items) >= 4 {
			x0, ok0 := _obj_resolve_number(doc, bb.items[0], allocator)
			y0, ok1 := _obj_resolve_number(doc, bb.items[1], allocator)
			x1, ok2 := _obj_resolve_number(doc, bb.items[2], allocator)
			y1, ok3 := _obj_resolve_number(doc, bb.items[3], allocator)
			if ok0 && ok1 && ok2 && ok3 {
				rf.bbox = common.rect_normalize(common.Rect{x0, y0, x1, y1})
			}
		}
		_free_if_owned(&bb_owned, allocator)
	}
}

@(private="file")
_load_embedded_font_from_descriptor :: proc(
	doc: ^pdf.Document,
	fd: pdf.Dict,
	owner_ref: pdf.Obj_Ref,
	rf: ^Resolved_Font,
	allocator: runtime.Allocator,
) -> Font_Error {
	// /FontFile2 (TrueType)
	if stm, stm_owned, stm_owner, has_ff2 := _dict_resolve_stream(doc, fd, "FontFile2", owner_ref, allocator); has_ff2 {
		defer _free_if_owned(&stm_owned, allocator)
		bytes, serr := _decode_pdf_stream(doc, stm, stm_owner, DEFAULT_FONT_STREAM_MAX_BYTES, allocator)
		if serr != .None {
			return serr
		}
		sfnt, perr := sfnt_parse(bytes, init_vm = true, allocator = allocator)
		if perr != .None {
			delete(bytes, allocator)
			return perr
		}
		rf.embedded_bytes = bytes
		rf.sfnt = sfnt
		if sfnt.is_cff_opentype && len(sfnt.cff_data) > 0 {
			cff, cerr := cff_parse(sfnt.cff_data, allocator)
			if cerr != .None {
				sfnt_destroy(&rf.sfnt)
				delete(rf.embedded_bytes, allocator)
				rf.embedded_bytes = nil
				return cerr
			}
			rf.cff = cff
			rf.embedded_kind = .OpenType_CFF
		} else {
			rf.embedded_kind = .TrueType
		}
		return .None
	}

	// /FontFile3 (/Type1C, /CIDFontType0C, /OpenType)
	if stm, stm_owned, stm_owner, has_ff3 := _dict_resolve_stream(doc, fd, "FontFile3", owner_ref, allocator); has_ff3 {
		defer _free_if_owned(&stm_owned, allocator)
		sub_str := ""
		if sn, has_sn := pdf.dict_get_name(stm.dict, "Subtype"); has_sn {
			sub_str = sn
		}
		bytes, serr := _decode_pdf_stream(doc, stm, stm_owner, DEFAULT_FONT_STREAM_MAX_BYTES, allocator)
		if serr != .None {
			return serr
		}

		is_ot := sub_str == "OpenType" ||
			(len(bytes) >= 4 && (
				(bytes[0] == 'O' && bytes[1] == 'T' && bytes[2] == 'T' && bytes[3] == 'O') ||
				(bytes[0] == 0x00 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00)))
		if is_ot && (sub_str == "OpenType" || len(sub_str) == 0) {
			sfnt, perr := sfnt_parse(bytes, init_vm = true, allocator = allocator)
			if perr != .None {
				delete(bytes, allocator)
				return perr
			}
			rf.embedded_bytes = bytes
			rf.sfnt = sfnt
			if sfnt.is_cff_opentype && len(sfnt.cff_data) > 0 {
				cff, cerr := cff_parse(sfnt.cff_data, allocator)
				if cerr != .None {
					sfnt_destroy(&rf.sfnt)
					delete(rf.embedded_bytes, allocator)
					rf.embedded_bytes = nil
					return cerr
				}
				rf.cff = cff
				rf.embedded_kind = .OpenType_CFF
			} else {
				rf.embedded_kind = .TrueType
			}
			return .None
		}

		if sub_str == "Type1C" || sub_str == "CIDFontType0C" || len(sub_str) == 0 {
			cff, cerr := cff_parse(bytes, allocator)
			if cerr != .None {
				delete(bytes, allocator)
				return cerr
			}
			rf.embedded_bytes = bytes
			rf.cff = cff
			rf.embedded_kind = .CFF
			return .None
		}

		delete(bytes, allocator)
		return .Unsupported_Format
	}

	// /FontFile (Type 1 PFA / PFB)
	if stm, stm_owned, stm_owner, has_ff1 := _dict_resolve_stream(doc, fd, "FontFile", owner_ref, allocator); has_ff1 {
		defer _free_if_owned(&stm_owned, allocator)
		bytes, serr := _decode_pdf_stream(doc, stm, stm_owner, DEFAULT_FONT_STREAM_MAX_BYTES, allocator)
		if serr != .None {
			return serr
		}
		t1, terr := type1_parse(bytes, allocator)
		if terr != .None {
			delete(bytes, allocator)
			return terr
		}
		rf.embedded_bytes = bytes
		rf.type1 = t1
		rf.embedded_kind = .Type1
		return .None
	}

	return .None
}

@(private="file")
_parse_to_unicode :: proc(
	doc: ^pdf.Document,
	font_dict: pdf.Dict,
	owner_ref: pdf.Obj_Ref,
	rf: ^Resolved_Font,
	allocator: runtime.Allocator,
) {
	stm, stm_owned, stm_owner, has_tu := _dict_resolve_stream(doc, font_dict, "ToUnicode", owner_ref, allocator)
	if !has_tu {
		return
	}
	defer _free_if_owned(&stm_owned, allocator)

	tu_bytes, serr := _decode_pdf_stream(doc, stm, stm_owner, DEFAULT_CMAP_STREAM_MAX_BYTES, allocator)
	if serr != .None || len(tu_bytes) == 0 {
		if len(tu_bytes) > 0 {
			delete(tu_bytes, allocator)
		}
		return
	}
	defer delete(tu_bytes, allocator)

	if cmap_parse(&rf.to_unicode, tu_bytes, DEFAULT_CMAP_MAX_TOKENS, allocator) == .None {
		rf.has_to_unicode = true
	}
}

@(private="file")
_parse_pdf_encoding :: proc(
	doc: ^pdf.Document,
	font_dict: pdf.Dict,
	enc: ^Encoding_Table,
	default_kind: Encoding_Kind,
	meta_arena: ^common.Bounded_Arena,
	allocator: runtime.Allocator,
) -> (has_explicit: bool) {
	enc_obj, has_enc := pdf.dict_get(font_dict, "Encoding")
	if !has_enc {
		return false
	}

	enc_owned: pdf.Object
	enc_is_owned := false
	if ref, is_ref := enc_obj.(pdf.Obj_Ref); is_ref {
		res, rerr := pdf.resolve_object(doc, ref, allocator)
		if rerr != .None {
			return false
		}
		enc_owned = res
		enc_is_owned = true
		enc_obj = res
	}
	defer if enc_is_owned {
		pdf.free_object(&enc_owned, allocator)
	}

	#partial switch ev in enc_obj {
	case pdf.Name:
		if k, ok := _encoding_kind_from_name(string(ev)); ok {
			encoding_init(enc, k)
			return true
		}
		return false
	case pdf.Dict:
		base_kind := default_kind
		if bn, has_bn := _dict_resolve_name(doc, ev, "BaseEncoding", allocator); has_bn {
			if k, ok := _encoding_kind_from_name(bn); ok {
				base_kind = k
			}
		}
		encoding_init(enc, base_kind)

		if diffs, d_owned, has_d := _dict_resolve_array(doc, ev, "Differences", allocator); has_d {
			defer _free_if_owned(&d_owned, allocator)
			cur_code := -1
			limit := min(len(diffs.items), MAX_DIFFERENCES_ITEMS)
			for i in 0..<limit {
				item := diffs.items[i]
				#partial switch it in item {
				case i64:
					if it >= 0 && it <= 255 {
						cur_code = int(it)
					} else {
						cur_code = -1
					}
				case pdf.Name:
					if cur_code >= 0 && cur_code <= 255 {
						if cloned, cerr := common.arena_clone_string(meta_arena, string(it)); cerr == nil {
							encoding_set_difference(enc, u8(cur_code), cloned)
						}
						cur_code += 1
					}
				case pdf.Obj_Ref:
					res, rerr := pdf.resolve_object(doc, it, allocator)
					if rerr == .None {
						#partial switch rv in res {
						case i64:
							cur_code = int(rv) if (rv >= 0 && rv <= 255) else -1
						case pdf.Name:
							if cur_code >= 0 && cur_code <= 255 {
								if cloned, cerr := common.arena_clone_string(meta_arena, string(rv)); cerr == nil {
									encoding_set_difference(enc, u8(cur_code), cloned)
								}
								cur_code += 1
							}
						}
						tmp := res
						pdf.free_object(&tmp, allocator)
					}
				}
			}
		}
		return true
	}
	return false
}

@(private="file", require_results)
_encoding_kind_from_name :: proc "contextless" (name: string) -> (kind: Encoding_Kind, ok: bool) {
	switch name {
	case "WinAnsiEncoding":  return .WinAnsi, true
	case "MacRomanEncoding": return .MacRoman, true
	case "StandardEncoding": return .Standard, true
	case "PDFDocEncoding":   return .PDFDoc, true
	}
	return .Standard, false
}

@(private="file")
_parse_simple_widths :: proc(
	doc: ^pdf.Document,
	font_dict: pdf.Dict,
	rf: ^Resolved_Font,
	allocator: runtime.Allocator,
) {
	w_arr, w_owned, has_w := _dict_resolve_array(doc, font_dict, "Widths", allocator)
	if !has_w {
		return
	}
	defer _free_if_owned(&w_owned, allocator)

	fc_raw, has_fc := _dict_resolve_int(doc, font_dict, "FirstChar", allocator)
	lc_raw, has_lc := _dict_resolve_int(doc, font_dict, "LastChar", allocator)
	fc := int(fc_raw) if has_fc else 0
	lc := int(lc_raw) if has_lc else min(255, fc + len(w_arr.items) - 1)
	if fc < 0 || fc > 255 || lc < fc {
		return
	}
	lc = min(lc, 255)
	rf.first_char = fc
	rf.last_char  = lc
	rf.has_widths = true

	// Cache any non-numeric indirect refs seen (stops `cadena_repetida` 50k ref-to-1MB-string bomb).
	bad_refs := make(map[pdf.Obj_Ref]struct{}, 16, context.temp_allocator)
	defer delete(bad_refs)

	count := min(len(w_arr.items), min(MAX_SIMPLE_WIDTHS_COUNT, lc - fc + 1))
	for i in 0..<count {
		item := w_arr.items[i]
		val := rf.missing_width
		#partial switch iv in item {
		case i64: val = f64(iv)
		case f64: val = iv
		case pdf.Obj_Ref:
			if iv not_in bad_refs {
				res, rerr := pdf.resolve_object(doc, iv, allocator)
				if rerr == .None {
					#partial switch rv in res {
					case i64: val = f64(rv)
					case f64: val = rv
					case:
						if len(bad_refs) < 256 {
							bad_refs[iv] = {}
						}
					}
					tmp := res
					pdf.free_object(&tmp, allocator)
				} else if len(bad_refs) < 256 {
					bad_refs[iv] = {}
				}
			}
		}
		rf.widths[fc + i] = val
	}
}

// -----------------------------------------------------------------------------
// Outline Extraction Dispatch
// -----------------------------------------------------------------------------

@(private="file")
_simple_sfnt_gid :: proc(rf: ^Resolved_Font, code: u8) -> u16 {
	enc_ptr := &rf.encoding if rf.has_pdf_encoding || !rf.is_symbolic else nil
	return sfnt_resolve_pdf_code(&rf.sfnt, code, rf.is_symbolic, enc_ptr)
}

@(private="file")
_simple_cff_gid :: proc(rf: ^Resolved_Font, code: u8) -> u16 {
	enc_ptr := &rf.encoding if rf.has_pdf_encoding else nil
	return cff_resolve_pdf_code(&rf.cff, code, enc_ptr)
}

@(private="file")
_extract_simple_outline :: proc(
	rf: ^Resolved_Font,
	code: u8,
	out: ^Outline,
	ppem: f64,
	hint_mode: Hint_Mode,
	fallbacks: ^Fallback_Registry,
) -> Font_Error {
	switch rf.embedded_kind {
	case .TrueType:
		gid := _simple_sfnt_gid(rf, code)
		sfnt_extract_glyph_outline(&rf.sfnt, gid, out, ppem, hint_mode) or_return
		scale := 1.0 / f64(rf.sfnt.units_per_em)
		outline_transform(out, common.mat_scale(scale, scale))
		return .None

	case .OpenType_CFF:
		gid := _simple_sfnt_gid(rf, code)
		if gid >= cff_glyph_count(&rf.cff) {
			gid = _simple_cff_gid(rf, code)
		}
		cff_extract_glyph_outline(&rf.cff, gid, out) or_return
		outline_transform(out, cff_glyph_font_matrix(&rf.cff, gid))
		return .None

	case .CFF:
		gid := _simple_cff_gid(rf, code)
		cff_extract_glyph_outline(&rf.cff, gid, out) or_return
		outline_transform(out, cff_glyph_font_matrix(&rf.cff, gid))
		return .None

	case .Type1:
		gname := font_simple_glyph_name(rf, code)
		if gname not_in rf.type1.charstrings {
			if ".notdef" in rf.type1.charstrings {
				gname = ".notdef"
			} else {
				return fallback_notdef_outline(out, font_simple_width_units(rf, code, fallbacks))
			}
		}
		type1_extract_glyph_outline(&rf.type1, gname, out) or_return
		outline_transform(out, rf.type1.font_matrix)
		return .None

	case .None:
		gname := font_simple_glyph_name(rf, code)
		if gname == "space" || gname == "nonbreakingspace" {
			return .None
		}
		if fallbacks != nil {
			cp := rune(0)
			if r, ok := font_first_rune_simple(rf, code); ok {
				cp = r
			}
			if face := fallback_resolve_role(fallbacks, rf.fallback_role); face != nil {
				if gid, ok := fallback_face_lookup_gid(face, gname, cp); ok {
					return _extract_fallback_face_outline(face, gid, out, ppem)
				}
			}
			if cp > 0 {
				if srole := fallback_role_for_rune(cp); srole != .None && srole != rf.fallback_role {
					if sface := fallback_resolve_role(fallbacks, srole); sface != nil {
						if gid, ok := fallback_face_lookup_gid(sface, gname, cp); ok {
							return _extract_fallback_face_outline(sface, gid, out, ppem)
						}
					}
				}
			}
		}
		// Geometric `.notdef` fallback box scaled to 1-pt text space
		w := font_simple_width_units(rf, code, fallbacks)
		asc := rf.ascent if rf.ascent > 0 else 750.0
		dsc := max(0.0, rf.descent)
		fallback_notdef_outline(out, w, asc, dsc) or_return
		outline_transform(out, common.mat_scale(0.001, 0.001))
		return .None
	}
	return .None
}

@(private="file")
_extract_type0_outline :: proc(
	rf: ^Resolved_Font,
	code: Font_Code,
	out: ^Outline,
	ppem: f64,
	hint_mode: Hint_Mode,
	fallbacks: ^Fallback_Registry,
) -> Font_Error {
	cid := code.cid
	switch rf.embedded_kind {
	case .TrueType:
		gid := _type0_cid_to_gid(rf, cid, code)
		sfnt_extract_glyph_outline(&rf.sfnt, gid, out, ppem, hint_mode) or_return
		scale := 1.0 / f64(rf.sfnt.units_per_em)
		outline_transform(out, common.mat_scale(scale, scale))
		return .None

	case .OpenType_CFF:
		gid := _type0_cid_to_gid(rf, cid, code)
		if rf.cff.is_cid && code.cid_mapped && cid <= u32(max(u16)) {
			if cg, ok := cff_find_gid_by_cid(&rf.cff, u16(cid)); ok {
				gid = cg
			}
		}
		cff_extract_glyph_outline(&rf.cff, gid, out) or_return
		outline_transform(out, cff_glyph_font_matrix(&rf.cff, gid))
		return .None

	case .CFF:
		gid := u16(0)
		if rf.cff.is_cid && code.cid_mapped && cid <= u32(max(u16)) {
			if cg, ok := cff_find_gid_by_cid(&rf.cff, u16(cid)); ok {
				gid = cg
			}
		} else if code.cid_mapped && cid < u32(cff_glyph_count(&rf.cff)) {
			gid = u16(cid)
		}
		cff_extract_glyph_outline(&rf.cff, gid, out) or_return
		outline_transform(out, cff_glyph_font_matrix(&rf.cff, gid))
		return .None

	case .Type1:
		return .Unsupported_Format

	case .None:
		runes: [4]rune
		rcnt := font_code_to_unicode(rf, code, runes[:])
		if rcnt > 0 && (runes[0] == ' ' || runes[0] == '\u3000') {
			return .None
		}
		if fallbacks != nil && rcnt > 0 {
			if face := fallback_resolve_role(fallbacks, rf.fallback_role); face != nil {
				if gid, ok := fallback_face_lookup_gid(face, "", runes[0]); ok {
					return _extract_fallback_face_outline(face, gid, out, ppem)
				}
			}
			// Try script-specific fallback for the Unicode rune (Arabic, Devanagari, Khmer, CJK, etc.)
			if srole := fallback_role_for_rune(runes[0]); srole != .None && srole != rf.fallback_role {
				if sface := fallback_resolve_role(fallbacks, srole); sface != nil {
					if gid, ok := fallback_face_lookup_gid(sface, "", runes[0]); ok {
						return _extract_fallback_face_outline(sface, gid, out, ppem)
					}
				}
			}
			// Try universal Unicode fallback font if primary and script-specific roles lacked glyph
			if rf.fallback_role != .Unicode_Fallback {
				if uface := fallback_resolve_role(fallbacks, .Unicode_Fallback); uface != nil {
					if gid, ok := fallback_face_lookup_gid(uface, "", runes[0]); ok {
						return _extract_fallback_face_outline(uface, gid, out, ppem)
					}
				}
			}
		}
		w := _cid_width_lookup(&rf.cid_w, rf.cid_w.default_w, cid)
		fallback_notdef_outline(out, w, 800.0, 0.0) or_return
		outline_transform(out, common.mat_scale(0.001, 0.001))
		return .None
	}
	return .None
}

@(private="file")
_extract_fallback_face_outline :: proc(face: ^Fallback_Face, gid: u16, out: ^Outline, ppem: f64) -> Font_Error {
	if face.has_cff {
		cff_extract_glyph_outline(&face.cff, gid, out) or_return
		outline_transform(out, cff_glyph_font_matrix(&face.cff, gid))
		return .None
	}
	sfnt_extract_glyph_outline(&face.sfnt, gid, out, ppem, .None) or_return
	scale := 1.0 / f64(face.sfnt.units_per_em)
	outline_transform(out, common.mat_scale(scale, scale))
	return .None
}

// Resolves `(rf, code)` to the backing SFNT face and glyph ID for color table inspection.
@(private="file")
_resolve_color_sfnt_gid :: proc(
	rf: ^Resolved_Font,
	code: Font_Code,
	fallbacks: ^Fallback_Registry,
) -> (sfnt_face: ^SFNT_Font, cff_face: ^CFF_Font, has_cff: bool, gid: u16, ok: bool) {
	if rf == nil {
		return nil, nil, false, 0, false
	}
	if rf.subtype == .Type0 {
		switch rf.embedded_kind {
		case .TrueType:
			return &rf.sfnt, nil, false, _type0_cid_to_gid(rf, code.cid, code), true
		case .OpenType_CFF:
			g := _type0_cid_to_gid(rf, code.cid, code)
			if rf.cff.is_cid && code.cid_mapped && code.cid <= u32(max(u16)) {
				if cg, found := cff_find_gid_by_cid(&rf.cff, u16(code.cid)); found {
					g = cg
				}
			}
			return &rf.sfnt, &rf.cff, true, g, true
		case .CFF, .Type1:
			return nil, nil, false, 0, false
		case .None:
			runes: [4]rune
			rcnt := font_code_to_unicode(rf, code, runes[:])
			if rcnt > 0 && (runes[0] == ' ' || runes[0] == '\u3000') {
				return nil, nil, false, 0, false
			}
			if fallbacks != nil && rcnt > 0 {
				if face := fallback_resolve_role(fallbacks, rf.fallback_role); face != nil {
					if g, found := fallback_face_lookup_gid(face, "", runes[0]); found {
						return &face.sfnt, &face.cff, face.has_cff, g, true
					}
				}
				if srole := fallback_role_for_rune(runes[0]); srole != .None && srole != rf.fallback_role {
					if sface := fallback_resolve_role(fallbacks, srole); sface != nil {
						if g, found := fallback_face_lookup_gid(sface, "", runes[0]); found {
							return &sface.sfnt, &sface.cff, sface.has_cff, g, true
						}
					}
				}
				if rf.fallback_role != .Unicode_Fallback {
					if uface := fallback_resolve_role(fallbacks, .Unicode_Fallback); uface != nil {
						if g, found := fallback_face_lookup_gid(uface, "", runes[0]); found {
							return &uface.sfnt, &uface.cff, uface.has_cff, g, true
						}
					}
				}
			}
			return nil, nil, false, 0, false
		}
	} else if rf.subtype != .Type3 {
		switch rf.embedded_kind {
		case .TrueType:
			return &rf.sfnt, nil, false, _simple_sfnt_gid(rf, code.bytes[0]), true
		case .OpenType_CFF:
			return &rf.sfnt, &rf.cff, true, _simple_sfnt_gid(rf, code.bytes[0]), true
		case .CFF, .Type1:
			return nil, nil, false, 0, false
		case .None:
			gname := font_simple_glyph_name(rf, code.bytes[0])
			if gname == "space" || gname == "nonbreakingspace" {
				return nil, nil, false, 0, false
			}
			if fallbacks != nil {
				cp := rune(0)
				if r, rok := font_first_rune_simple(rf, code.bytes[0]); rok {
					cp = r
				}
				if face := fallback_resolve_role(fallbacks, rf.fallback_role); face != nil {
					if g, found := fallback_face_lookup_gid(face, gname, cp); found {
						return &face.sfnt, &face.cff, face.has_cff, g, true
					}
				}
				if cp > 0 {
					if srole := fallback_role_for_rune(cp); srole != .None && srole != rf.fallback_role {
						if sface := fallback_resolve_role(fallbacks, srole); sface != nil {
							if g, found := fallback_face_lookup_gid(sface, gname, cp); found {
								return &sface.sfnt, &sface.cff, sface.has_cff, g, true
							}
						}
					}
				}
			}
			return nil, nil, false, 0, false
		}
	}
	return nil, nil, false, 0, false
}

// Fast predicate to avoid per-glyph color-font probes on standard embedded fonts
// that have no sbix/CBDT/COLR tables.
font_can_have_color_glyph :: #force_inline proc "contextless" (rf: ^Resolved_Font) -> bool {
	if rf == nil || rf.subtype == .Type3 {
		return false
	}
	switch rf.embedded_kind {
	case .CFF, .Type1:
		return false
	case .TrueType, .OpenType_CFF:
		return rf.sfnt.sbix_data != nil ||
			(rf.sfnt.cbdt_data != nil && rf.sfnt.cblc_data != nil) ||
			(rf.sfnt.colr_data != nil && rf.sfnt.cpal_data != nil)
	case .None:
		return true
	}
	return false
}

// Resolves a color bitmap strike (`sbix` or `CBDT`/`CBLC`) for `(rf, code)` at `ppem`.
font_resolve_color_bitmap :: proc(
	rf: ^Resolved_Font,
	code: Font_Code,
	ppem: f64,
	fallbacks: ^Fallback_Registry,
) -> (bm: Color_Bitmap_Glyph, ok: bool) {
	if rf == nil {
		return {}, false
	}
	if rf.embedded_kind != .None {
		if rf.embedded_kind != .TrueType && rf.embedded_kind != .OpenType_CFF {
			return {}, false
		}
		if rf.sfnt.sbix_data == nil && (rf.sfnt.cbdt_data == nil || rf.sfnt.cblc_data == nil) {
			return {}, false
		}
	}
	sf, _, _, gid, found := _resolve_color_sfnt_gid(rf, code, fallbacks)
	if !found || sf == nil {
		return {}, false
	}
	if sf.sbix_data != nil {
		if b, bok := sfnt_sbix_bitmap(sf, gid, ppem); bok {
			return b, true
		}
	}
	if sf.cbdt_data != nil && sf.cblc_data != nil {
		if b, bok := sfnt_cbdt_bitmap(sf, gid, ppem); bok {
			return b, true
		}
	}
	return {}, false
}

// Resolves `COLR` v0 + `CPAL` layers for `(rf, code)`.
font_resolve_colr_layers :: proc(
	rf: ^Resolved_Font,
	code: Font_Code,
	fallbacks: ^Fallback_Registry,
	out_layers: ^[dynamic]COLR_Layer,
) -> (sfnt_face: ^SFNT_Font, cff_face: ^CFF_Font, has_cff: bool, ok: bool) {
	if rf == nil {
		return nil, nil, false, false
	}
	if rf.embedded_kind != .None {
		if rf.embedded_kind != .TrueType && rf.embedded_kind != .OpenType_CFF {
			return nil, nil, false, false
		}
		if rf.sfnt.colr_data == nil || rf.sfnt.cpal_data == nil {
			return nil, nil, false, false
		}
	}
	sf, cf, is_cff, gid, found := _resolve_color_sfnt_gid(rf, code, fallbacks)
	if !found || sf == nil || sf.colr_data == nil || sf.cpal_data == nil {
		return nil, nil, false, false
	}
	if !sfnt_colr_layers(sf, gid, out_layers) {
		return nil, nil, false, false
	}
	return sf, cf, is_cff, true
}

// Extracts an outline for a specific `gid` from an SFNT/CFF face, scaled to 1-pt text space.
font_extract_sfnt_gid_outline :: proc(
	sfnt_face: ^SFNT_Font,
	cff_face: ^CFF_Font,
	has_cff: bool,
	gid: u16,
	out: ^Outline,
	ppem: f64,
	hint_mode: Hint_Mode = .Auto_Fallback,
) -> Font_Error {
	if has_cff && cff_face != nil {
		cff_extract_glyph_outline(cff_face, gid, out) or_return
		outline_transform(out, cff_glyph_font_matrix(cff_face, gid))
		return .None
	}
	if sfnt_face == nil || sfnt_face.units_per_em == 0 {
		return .Missing_Required_Table
	}
	sfnt_extract_glyph_outline(sfnt_face, gid, out, ppem, hint_mode) or_return
	scale := 1.0 / f64(sfnt_face.units_per_em)
	outline_transform(out, common.mat_scale(scale, scale))
	return .None
}

@(private="file", require_results)
_type0_cid_to_gid :: proc(rf: ^Resolved_Font, cid: u32, code: Font_Code) -> u16 {
	if len(rf.cid_to_gid_stream) > 0 {
		off, ok := common.checked_mul(u64(cid), u64(2))
		if ok && off + 2 <= u64(len(rf.cid_to_gid_stream)) {
			if g, err := read_u16be(rf.cid_to_gid_stream, off); err == .None {
				return g
			}
		}
		return 0
	}
	if rf.cid_to_gid_identity {
		if code.cid_mapped && cid <= u32(max(u16)) {
			if int(cid) < int(rf.sfnt.num_glyphs) {
				return u16(cid)
			}
		}
		// Predefined UCS-2 / CJK CMaps used against Unicode TTF without CIDToGIDMap
		if rf.cjk_info.kind != .None && rf.cjk_info.kind != .Identity {
			c_copy := code
			if r, ok := cjk_code_to_rune(rf.cjk_info.kind, c_copy.bytes[:c_copy.byte_len], rf.cjk_info.is_utf16); ok {
				if g, found := sfnt_cmap_lookup_unicode(&rf.sfnt, u32(r)); found {
					return g
				}
			}
		}
	}
	return 0
}

