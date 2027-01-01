package haydee_pdf

import "base:intrinsics"
import "core:mem"
import "core:mem/virtual"
import "core:os"

// Error enumerates all failure conditions produced by the core PDF parser.
Error :: enum {
	None = 0,
	IO_Error,
	Unexpected_EOF,
	Invalid_Header,
	Invalid_StartXRef,
	Invalid_XRef,
	XRef_Loop,
	XRef_Too_Deep,
	Overlapping_Index,
	Invalid_Index,
	Integer_Overflow,
	Invalid_Number,
	Malformed_Name,
	Malformed_String,
	Malformed_Object,
	Container_Too_Deep,
	Token_Limit_Exceeded,
	Object_Not_Found,
	Object_Free,
	Circular_Reference,
	Invalid_Stream,
	Stream_Out_Of_Bounds,
	Invalid_ObjStm,
	Nested_ObjStm,
	Stream_In_ObjStm,
	Decompress_Error,
	Unsupported_Filter,
	Budget_Exceeded,
	Invalid_Catalog,
	Invalid_Page_Tree,
	Page_Tree_Cycle,
	Page_Out_Of_Bounds,
	Invalid_Page_Attribute,
	Unsupported_Encryption,
	Invalid_Encryption_Dict,
	Auth_Failed,
	Decryption_Error,
	Out_Of_Memory,
}

// Hard structural limits against hostile inputs.
MAX_NAME_LEN         :: 4096
MAX_STRING_LEN       :: 16 * 1024 * 1024
MAX_STRING_DEPTH     :: 1024
MAX_NUMBER_LEN       :: 128
MAX_CONTAINER_DEPTH  :: 128
MAX_INDIRECT_DEPTH   :: 64
MAX_XREF_SECTIONS    :: 4096
MAX_OBJSTM_OBJECTS   :: 1_000_000
MAX_STREAM_UNPACK    :: i64(64 * 1024 * 1024)
MAX_DECODED_BYTES    :: i64(64 * 1024 * 1024)

// Checked integer arithmetic helpers avoiding signed overflow.

checked_add_i64 :: #force_inline proc "contextless" (a, b: i64) -> (i64, bool) {
	res, ov := intrinsics.overflow_add(a, b)
	return res, !ov
}

checked_sub_i64 :: #force_inline proc "contextless" (a, b: i64) -> (i64, bool) {
	res, ov := intrinsics.overflow_sub(a, b)
	return res, !ov
}

checked_mul_i64 :: #force_inline proc "contextless" (a, b: i64) -> (i64, bool) {
	res, ov := intrinsics.overflow_mul(a, b)
	return res, !ov
}

checked_add_int :: #force_inline proc "contextless" (a, b: int) -> (int, bool) {
	res, ov := intrinsics.overflow_add(a, b)
	return res, !ov
}

checked_mul_int :: #force_inline proc "contextless" (a, b: int) -> (int, bool) {
	res, ov := intrinsics.overflow_mul(a, b)
	return res, !ov
}

checked_add_u64 :: #force_inline proc "contextless" (a, b: u64) -> (u64, bool) {
	res, ov := intrinsics.overflow_add(a, b)
	return res, !ov
}

checked_mul_u64 :: #force_inline proc "contextless" (a, b: u64) -> (u64, bool) {
	res, ov := intrinsics.overflow_mul(a, b)
	return res, !ov
}

checked_add_u32 :: #force_inline proc "contextless" (a, b: u32) -> (u32, bool) {
	res, ov := intrinsics.overflow_add(a, b)
	return res, !ov
}

// PDF Object model.

Obj_Ref :: struct {
	num: u32,
	gen: u16,
}

Name :: distinct string

Pdf_String :: struct {
	bytes:  []u8,
	is_hex: bool,
}

Dict_Entry :: struct {
	key:   string,
	value: Object,
}

Dict :: struct {
	entries: []Dict_Entry,
}

Array :: struct {
	items: []Object,
}

Stream_Ref :: struct {
	dict:          Dict,
	data_offset:   i64,
	has_length:    bool,
	length_is_ref: bool,
	length_val:    i64,
	length_ref:    Obj_Ref,
}

// nil represents the PDF null object.
Object :: union {
	bool,
	i64,
	f64,
	Name,
	Pdf_String,
	Array,
	Dict,
	Stream_Ref,
	Obj_Ref,
}

// Dict and Object accessor helpers.

dict_get :: proc(d: Dict, key: string) -> (Object, bool) {
	for entry in d.entries {
		if entry.key == key {
			if entry.value == nil {
				return nil, false
			}
			return entry.value, true
		}
	}
	return nil, false
}

dict_get_int :: proc(d: Dict, key: string) -> (i64, bool) {
	v, ok := dict_get(d, key)
	if !ok {
		return 0, false
	}
	val, is_int := v.(i64)
	return val, is_int
}

dict_get_number :: proc(d: Dict, key: string) -> (f64, bool) {
	v, ok := dict_get(d, key)
	if !ok {
		return 0, false
	}
	switch n in v {
	case i64:
		return f64(n), true
	case f64:
		return n, true
	case bool, Name, Pdf_String, Array, Dict, Stream_Ref, Obj_Ref:
		return 0, false
	}
	return 0, false
}

dict_get_name :: proc(d: Dict, key: string) -> (string, bool) {
	v, ok := dict_get(d, key)
	if !ok {
		return "", false
	}
	nm, is_name := v.(Name)
	return string(nm), is_name
}

dict_get_bool :: proc(d: Dict, key: string) -> (bool, bool) {
	v, ok := dict_get(d, key)
	if !ok {
		return false, false
	}
	b, is_bool := v.(bool)
	return b, is_bool
}

dict_get_array :: proc(d: Dict, key: string) -> (Array, bool) {
	v, ok := dict_get(d, key)
	if !ok {
		return {}, false
	}
	arr, is_arr := v.(Array)
	return arr, is_arr
}

dict_get_dict :: proc(d: Dict, key: string) -> (Dict, bool) {
	v, ok := dict_get(d, key)
	if !ok {
		return {}, false
	}
	sub, is_dict := v.(Dict)
	return sub, is_dict
}

dict_get_ref :: proc(d: Dict, key: string) -> (Obj_Ref, bool) {
	v, ok := dict_get(d, key)
	if !ok {
		return {}, false
	}
	ref, is_ref := v.(Obj_Ref)
	return ref, is_ref
}

dict_get_string :: proc(d: Dict, key: string) -> (Pdf_String, bool) {
	v, ok := dict_get(d, key)
	if !ok {
		return {}, false
	}
	s, is_str := v.(Pdf_String)
	return s, is_str
}

obj_as_int :: proc(v: Object) -> (i64, bool) {
	val, ok := v.(i64)
	return val, ok
}

obj_as_f64 :: proc(v: Object) -> (f64, bool) {
	switch n in v {
	case i64:
		return f64(n), true
	case f64:
		return n, true
	case bool, Name, Pdf_String, Array, Dict, Stream_Ref, Obj_Ref:
		return 0, false
	}
	return 0, false
}

obj_as_name :: proc(v: Object) -> (string, bool) {
	nm, ok := v.(Name)
	return string(nm), ok
}

obj_as_ref :: proc(v: Object) -> (Obj_Ref, bool) {
	ref, ok := v.(Obj_Ref)
	return ref, ok
}

obj_as_dict :: proc(v: Object) -> (Dict, bool) {
	d, ok := v.(Dict)
	return d, ok
}

obj_as_array :: proc(v: Object) -> (Array, bool) {
	a, ok := v.(Array)
	return a, ok
}

// Open_Options configures bounds and behavior when opening a PDF document.
Open_Options :: struct {
	password:            string,
	use_mmap:            bool,
	max_xref_sections:   int,
	max_stream_unpack:   i64,
	max_container_depth: int,
	max_tokens_per_obj:  int,
	objstm_cache_bytes:  int,
	page_cache_nodes:    int,
}

DEFAULT_OPEN_OPTIONS :: Open_Options{
	password            = "",
	use_mmap            = true,
	max_xref_sections   = MAX_XREF_SECTIONS,
	max_stream_unpack   = MAX_STREAM_UNPACK,
	max_container_depth = MAX_CONTAINER_DEPTH,
	max_tokens_per_obj  = 1_000_000,
	objstm_cache_bytes  = 32 * 1024 * 1024,
	page_cache_nodes    = 256,
}

// Inherited page attributes per ISO 32000-1 §7.7.3.4.
Inherited_Attrs :: struct {
	has_media_box:   bool,
	media_box:       [4]f64,
	has_crop_box:    bool,
	crop_box:        [4]f64,
	has_rotate:      bool,
	rotate:          i32,
	has_resources:   bool,
	resources_owner: Obj_Ref, // Node whose /Resources holds the dict (either inline or ref)
	resources_ref:   Obj_Ref, // Non-zero if /Resources was an indirect reference
	resources_is_ref: bool,
}

// Page_Info contains the resolved page dictionary and inherited attributes for a single page.
Page_Info :: struct {
	ref:                    Obj_Ref,
	index:                  i64,
	media_box:              [4]f64,
	has_media_box:          bool,
	crop_box:               [4]f64,
	has_explicit_crop_box:  bool,
	rotate:                 i32,
	has_resources:          bool,
	resources:              Object,
	contents:               Object,
	page_dict:              Dict,
}

// Source abstracts lazy byte-slice, mmap, and reader-at file access.
Source_Kind :: enum {
	Slice,
	Reader_At,
}

Reader_At_Proc :: #type proc(ctx: rawptr, offset: i64, dst: []u8) -> (n: int, err: Error)

READER_CACHE_SLOTS :: 4
READER_SLOT_SIZE   :: 16 * 1024

Reader_Slot :: struct {
	valid:     bool,
	page_base: i64,
	len:       int,
	last_used: u64,
	data:      [READER_SLOT_SIZE]u8,
}

Source :: struct {
	kind:        Source_Kind,
	data:        []u8,
	size:        i64,
	reader_ctx:  rawptr,
	reader_proc: Reader_At_Proc,
	owns_mmap:   bool,
	owns_file:   ^os.File,
	slots:       ^[READER_CACHE_SLOTS]Reader_Slot,
	cache_clock: u64,
}

// XRef types.

XRef_Entry_Kind :: enum u8 {
	Free       = 0,
	In_Use     = 1,
	Compressed = 2,
}

XRef_Entry :: struct {
	kind:      XRef_Entry_Kind,
	offset:    i64, // file offset for In_Use, or ObjStm number for Compressed
	gen:       u16, // generation for Free/In_Use, or index inside ObjStm for Compressed
	stm_index: u32, // full 32-bit index inside ObjStm when Compressed
}

Classic_Subsection :: struct {
	first_obj:   u32,
	count:       u32,
	data_offset: i64,
}

XRef_Stream_Range :: struct {
	first_obj:       u32,
	count:           u32,
	entry_start_idx: int,
}

XRef_Section_Kind :: enum u8 {
	Classic,
	Stream,
	Recovered,
}

Recovered_XRef_Entry :: struct {
	obj_num: u32,
	entry:   XRef_Entry,
}

XRef_Section :: struct {
	kind:        XRef_Section_Kind,
	offset:      i64,
	subsections: []Classic_Subsection,
	// For XRef Stream
	stm_ranges:  []XRef_Stream_Range,
	stm_data:    []u8,
	w:           [3]u8,
	stride:      int,
	// For Recovered full-file scan (sorted by obj_num)
	recovered:   []Recovered_XRef_Entry,
	// Companion /XRefStm index into doc.xref_sections (-1 if none)
	xref_stm_idx: int,
}

// ObjStm cache types.

ObjStm_Slot :: struct {
	obj_num: u32,
	offset:  u32, // relative offset inside ObjStm body (unpacked[First:])
}

ObjStm_Entry :: struct {
	obj_num:   u32,
	data:      []u8,
	slots:     []ObjStm_Slot,
	last_used: u64,
	pin_count: int,
}

// Crypt types.

Crypt_Method :: enum u8 {
	None    = 0,
	RC4     = 1,
	AES_128 = 2,
	AES_256 = 3,
}

Security_Handler :: struct {
	enabled:          bool,
	authenticated:    bool,
	v:                i32,
	r:                i32,
	key_len_bytes:    int,
	p:                i32,
	encrypt_metadata: bool,
	o:                [48]u8,
	o_len:            int,
	u:                [48]u8,
	u_len:            int,
	oe:               [32]u8,
	has_oe:           bool,
	ue:               [32]u8,
	has_ue:           bool,
	perms:            [16]u8,
	has_perms:        bool,
	id0:              []u8, // slice stored in doc.index_arena
	stm_method:       Crypt_Method,
	str_method:       Crypt_Method,
	file_key:         [32]u8,
	encrypt_obj_ref:  Obj_Ref,
	has_encrypt_ref:  bool,
}

// Bounded Page Tree Cache types.

Page_Kid_Checkpoint :: struct {
	kid_index: int,
	byte_off:  i64,
	cum_count: i64,
}

PAGE_SMALL_KIDS_CAP      :: 32
PAGE_WIDE_CHECKPOINT_CAP :: 64
PAGE_WIDE_TABLE_CAP      :: 8

Wide_Kids_Table :: struct {
	valid:       bool,
	obj_num:     u32,
	cp_len:      int,
	last_used:   u64,
	checkpoints: [PAGE_WIDE_CHECKPOINT_CAP]Page_Kid_Checkpoint,
}

Page_Cache_Node :: struct {
	valid:            bool,
	obj_num:          u32,
	is_page:          bool,
	count:            i64,
	attrs:            Inherited_Attrs,
	// Small /Kids cached directly when kid_count <= PAGE_SMALL_KIDS_CAP
	small_kids_valid: bool,
	small_kids_len:   int,
	small_kids:       [PAGE_SMALL_KIDS_CAP]Obj_Ref,
	// Wide /Kids range (checkpoints live in Page_Cache.wide_tables)
	wide_in_objstm:   bool,
	wide_objstm_num:  u32,
	wide_src_off:     i64,
	wide_src_end:     i64,
	last_used:        u64,
}

Page_Cache :: struct {
	nodes:       []Page_Cache_Node,
	wide_tables: []Wide_Kids_Table,
	max_nodes:   int,
	clock:       u64,
}

// Document keeps a bounded page cache and an optional index for deep compressed trees.
Document :: struct {
	index_arena:     virtual.Arena,
	cache_allocator: mem.Allocator,
	src:             Source,
	opts:            Open_Options,
	pdf_major:       int,
	pdf_minor:       int,
	trailer:         Dict,
	xref_sections:   [dynamic]XRef_Section,
	root_ref:        Obj_Ref,
	pages_root:      Obj_Ref,
	page_count:      i64,
	security:        Security_Handler,
	objstm_cache:    [dynamic]ObjStm_Entry,
	objstm_bytes:    int,
	objstm_clock:    u64,
	objstm_last_idx: int,
	page_cache:      Page_Cache,
	index_attempted: bool,
	page_index:      []Page_Index_Entry,
	page_ancestors:  [dynamic]Page_Index_Entry,
}
