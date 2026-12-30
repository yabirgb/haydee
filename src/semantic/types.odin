package haydee_semantic

Error :: enum {
	None = 0,
	Invalid_Argument,
	PDF_Error,
	Struct_Cycle,
	Struct_Limit_Exceeded,
	Out_Of_Memory,
}

Rect_F64 :: struct {
	x0, y0, x1, y1: f64,
}

rect_width :: #force_inline proc "contextless" (r: Rect_F64) -> f64 {
	return max(0.0, r.x1 - r.x0)
}

rect_height :: #force_inline proc "contextless" (r: Rect_F64) -> f64 {
	return max(0.0, r.y1 - r.y0)
}

rect_normalize :: proc "contextless" (r: Rect_F64) -> Rect_F64 {
	res := r
	if res.x0 > res.x1 { res.x0, res.x1 = res.x1, res.x0 }
	if res.y0 > res.y1 { res.y0, res.y1 = res.y1, res.y0 }
	return res
}

rect_union :: proc "contextless" (a, b: Rect_F64) -> Rect_F64 {
	return Rect_F64{
		x0 = min(a.x0, b.x0),
		y0 = min(a.y0, b.y0),
		x1 = max(a.x1, b.x1),
		y1 = max(a.y1, b.y1),
	}
}

// Structure tree types (ISO 32000-1 §14.7).

Struct_Node_Kind :: enum u8 {
	Root,
	Element,
	MCID,
	Object_Ref,
}

Struct_Child_Ref :: struct {
	kind:     Struct_Node_Kind,
	elem_idx: int,     // Index into Struct_Tree.elements when .Element
	page_num: u32,     // Page object number for .MCID or .Object_Ref
	mcid:     i64,     // Marked-content ID when .MCID
	obj_num:  u32,     // Target object number when .Object_Ref
}

Struct_Element :: struct {
	obj_num:     u32,
	raw_role:    string,
	role:        string, // Mapped through /RoleMap if present
	title:       string,
	alt_text:    string,
	actual_text: string,
	lang:        string,
	page_num:    u32,
	has_page:    bool,
	children:    []Struct_Child_Ref,
}

Role_Map_Entry :: struct {
	from: string,
	to:   string,
}

Struct_Tree :: struct {
	present:     bool,
	marked:      bool,
	lang:        string,
	had_cycle:   bool,
	truncated:   bool,
	role_map:    []Role_Map_Entry,
	elements:    []Struct_Element,
	root_kids:   []Struct_Child_Ref,
}

Struct_Read_Options :: struct {
	max_depth:      int,
	max_nodes:      int,
	fail_on_cycle:  bool,
}

DEFAULT_STRUCT_READ_OPTIONS :: Struct_Read_Options{
	max_depth     = 256,
	max_nodes     = 100_000,
	fail_on_cycle = false,
}

// Spatial layout & dual-sink semantic capture types.

Text_Span :: struct {
	text:               string,
	bbox:               Rect_F64,
	font_size:          f64,
	baseline_y:         f64,
	is_bold:            bool,
	is_italic:          bool,
	is_monospaced:      bool,
	fg_rgb:             [3]f64,
	bg_rgb:             [3]f64,
	has_bg:             bool,
	mcid:               i64, // -1 if unmarked
	font_name:          string,
	missing_to_unicode: bool,
}

Vector_Rule :: struct {
	x0, y0, x1, y1: f64,
	thickness:      f64,
}

Image_Region :: struct {
	bbox:     Rect_F64,
	alt_text: string,
	mcid:     i64, // -1 if unmarked
}

Page_Input :: struct {
	page_index:       i64,
	page_obj_num:     u32,
	width:            f64,
	height:           f64,
	coords_top_down:  bool,
	spans:            []Text_Span,
	rules:            []Vector_Rule,
	images:           []Image_Region,
	outlined_glyphs:  int,
}

Inline_Style :: enum u8 {
	Normal = 0,
	Sup    = 1,
	Sub    = 2,
}

Inline_Run :: struct {
	text:   string,
	style:  Inline_Style,
	bold:   bool,
	italic: bool,
}

Block_Kind :: enum u8 {
	Paragraph,
	Heading,
	List,
	Table,
	Figure,
	Formula,
	BlockQuote,
	Code,
}

Table_Cell :: struct {
	text:      string,
	is_header: bool,
	row_span:  int,
	col_span:  int,
}

Table_Row :: struct {
	cells: []Table_Cell,
}

List_Item :: struct {
	marker: string,
	text:   string,
	runs:   []Inline_Run,
}

Semantic_Block :: struct {
	kind:          Block_Kind,
	page_index:    i64,
	bbox:          Rect_F64,
	heading_level: int, // 1..6 when .Heading
	ordered_list:  bool,
	lang:          string,
	alt_text:      string,
	text:          string,
	runs:          []Inline_Run,
	list_items:    []List_Item,
	table_rows:    []Table_Row,
}

Semantic_Document :: struct {
	title:        string,
	lang:         string,
	from_struct:  bool,
	had_cycles:   bool,
	blocks:       []Semantic_Block,
	suppressed_hf_count: int,
}

// Accessibility & Health Audit types.

Audit_Severity :: enum u8 {
	Info,
	Warning,
	Error,
}

Audit_Category :: enum u8 {
	Missing_Struct_Tree,
	Not_Marked,
	Missing_Lang,
	Missing_ToUnicode,
	Outlined_Text,
	Missing_Alt_Text,
	Low_Contrast,
	Struct_Cycle,
	Encrypted_Restrictions,
	Stream_Or_XRef_Anomaly,
}

Audit_Issue :: struct {
	severity:   Audit_Severity,
	category:   Audit_Category,
	page_index: i64, // -1 for document-level
	detail:     string,
}

Audit_Signals :: struct {
	repaired_anomalies: int,
	anomaly_notes:      []string,
}

Audit_Report :: struct {
	has_struct_tree:      bool,
	is_marked:            bool,
	has_lang:             bool,
	lang:                 string,
	is_encrypted:         bool,
	missing_tounicode_fonts: int,
	outlined_glyph_count:    int,
	missing_alt_count:       int,
	low_contrast_count:      int,
	struct_cycles:           int,
	issues:               []Audit_Issue,
}
