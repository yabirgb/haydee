package haydee_font

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import common "../common"

// ISO 32000-1 Standard 14 PostScript font metric widths, alias resolution,
// read-only host open/system font discovery (`core:mem/virtual.map_file`),
// and geometric `.notdef` fallback boxes (zero external dependencies).

Std14_ID :: enum u8 {
	None = 0,
	Times_Roman,
	Times_Bold,
	Times_Italic,
	Times_BoldItalic,
	Helvetica,
	Helvetica_Bold,
	Helvetica_Oblique,
	Helvetica_BoldOblique,
	Courier,
	Courier_Bold,
	Courier_Oblique,
	Courier_BoldOblique,
	Symbol,
	ZapfDingbats,
}

Std14_Metrics :: struct {
	ascent:           f64,
	descent:          f64,
	cap_height:       f64,
	x_height:         f64,
	stem_v:           f64,
	missing_width:    f64,
	italic_angle:     f64,
	bbox:             common.Rect,
	is_fixed_pitch:   bool,
	is_symbolic:      bool,
	default_encoding: Encoding_Kind,
}

Std14_Width :: struct {
	name:  string,
	width: u16,
}

Fallback_Role :: enum u8 {
	None = 0,
	Times_Roman,
	Times_Bold,
	Times_Italic,
	Times_BoldItalic,
	Helvetica,
	Helvetica_Bold,
	Helvetica_Oblique,
	Helvetica_BoldOblique,
	Courier,
	Courier_Bold,
	Courier_Oblique,
	Courier_BoldOblique,
	Symbol,
	ZapfDingbats,
	Generic_Sans,
	Generic_Sans_Bold,
	Generic_Sans_Oblique,
	Generic_Sans_BoldOblique,
	Generic_Serif,
	Generic_Serif_Bold,
	Generic_Serif_Italic,
	Generic_Serif_BoldItalic,
	Generic_Mono,
	CJK_Japan,
	CJK_Japan_Serif,
	CJK_GB,
	CJK_GB_Serif,
	CJK_CNS,
	CJK_CNS_Serif,
	CJK_Korea,
	CJK_Korea_Serif,
	Script_Arabic,
	Script_Hebrew,
	Script_Devanagari,
	Script_Thai,
	Script_Tamil,
	Script_Khmer,
	Script_Ethiopic,
	Script_Georgian,
	Script_Armenian,
	Script_Symbols,
	Script_Historic,
	Emoji,
	Unicode_Fallback,
}

Fallback_Face :: struct {
	role:       Fallback_Role,
	path:       string,
	face_index: u32,
	sfnt:       SFNT_Font,
	cff:        CFF_Font,
	has_cff:    bool,
	valid:      bool,
}

Fallback_Registry :: struct {
	allocator:       runtime.Allocator,
	mapped_files:    map[string][]u8,
	slots:           [len(Fallback_Role)]Fallback_Face,
	tried:           [len(Fallback_Role)]bool,
	host_scanned:    bool,
	host_font_paths: [dynamic]string,
}

@(private="file")
_Fallback_Candidate :: struct {
	path:       string,
	face_index: u32,
}

// Initializes a registry that lazily mmaps read-only host fonts and caches parsed SFNT/CFF faces.
fallback_registry_init :: proc(reg: ^Fallback_Registry, allocator := context.allocator) {
	if reg == nil {
		return
	}
	reg^ = Fallback_Registry{
		allocator       = allocator,
		mapped_files    = make(map[string][]u8, 0, allocator),
		host_font_paths = make([dynamic]string, 0, 0, allocator),
	}
}

fallback_registry_destroy :: proc(reg: ^Fallback_Registry) {
	if reg == nil {
		return
	}
	for i in 0..<len(reg.slots) {
		slot := &reg.slots[i]
		if slot.valid {
			if slot.has_cff {
				cff_destroy(&slot.cff)
			}
			sfnt_destroy(&slot.sfnt)
		}
	}
	for _, data in reg.mapped_files {
		if raw_data(data) != nil {
			virtual.unmap_file(data)
		}
	}
	for p in reg.host_font_paths {
		delete(p, reg.allocator)
	}
	delete(reg.host_font_paths)
	delete(reg.mapped_files)
	reg^ = {}
}

// Resolves a Standard-14 canonical ID from a PDF `/BaseFont` name (including common aliases and `XXXXXX+` prefixes).
@(require_results)
std14_canonical_id :: proc(raw_name: string) -> Std14_ID {
	name := _strip_subset_prefix(raw_name)
	switch name {
	case "Times-Roman", "Times", "TimesNewRoman", "TimesNewRomanPS", "TimesNewRomanPSMT", "Times-RomanMT":
		return .Times_Roman
	case "Times-Bold", "Times,Bold", "TimesNewRoman-Bold", "TimesNewRoman,Bold", "TimesNewRomanPS-Bold", "TimesNewRomanPS-BoldMT", "TimesNewRomanPSMT,Bold":
		return .Times_Bold
	case "Times-Italic", "Times,Italic", "TimesNewRoman-Italic", "TimesNewRoman,Italic", "TimesNewRomanPS-Italic", "TimesNewRomanPS-ItalicMT", "TimesNewRomanPSMT,Italic":
		return .Times_Italic
	case "Times-BoldItalic", "Times,BoldItalic", "TimesNewRoman-BoldItalic", "TimesNewRoman,BoldItalic", "TimesNewRomanPS-BoldItalic", "TimesNewRomanPS-BoldItalicMT", "TimesNewRomanPSMT,BoldItalic":
		return .Times_BoldItalic

	case "Helvetica", "Arial", "ArialMT":
		return .Helvetica
	case "Helvetica-Bold", "Helvetica,Bold", "Arial-Bold", "Arial,Bold", "Arial-BoldMT", "ArialMT,Bold":
		return .Helvetica_Bold
	case "Helvetica-Oblique", "Helvetica-Italic", "Helvetica,Italic", "Arial-Oblique", "Arial-Italic", "Arial,Italic", "Arial-ItalicMT", "ArialMT,Italic":
		return .Helvetica_Oblique
	case "Helvetica-BoldOblique", "Helvetica-BoldItalic", "Helvetica,BoldItalic", "Arial-BoldOblique", "Arial-BoldItalic", "Arial,BoldItalic", "Arial-BoldItalicMT", "ArialMT,BoldItalic":
		return .Helvetica_BoldOblique

	case "Courier", "CourierNew", "CourierNewPSMT":
		return .Courier
	case "Courier-Bold", "Courier,Bold", "CourierNew-Bold", "CourierNew,Bold", "CourierNewPS-BoldMT":
		return .Courier_Bold
	case "Courier-Oblique", "Courier-Italic", "Courier,Italic", "CourierNew-Oblique", "CourierNew-Italic", "CourierNew,Italic", "CourierNewPS-ItalicMT":
		return .Courier_Oblique
	case "Courier-BoldOblique", "Courier-BoldItalic", "Courier,BoldItalic", "CourierNew-BoldOblique", "CourierNew-BoldItalic", "CourierNew,BoldItalic", "CourierNewPS-BoldItalicMT":
		return .Courier_BoldOblique

	case "Symbol", "SymbolMT":
		return .Symbol
	case "ZapfDingbats", "ZapfDingbatsITC":
		return .ZapfDingbats
	}
	return .None
}

@(require_results)
std14_metrics :: proc "contextless" (id: Std14_ID) -> Std14_Metrics {
	switch id {
	case .None:
		return {}
	case .Times_Roman:
		return Std14_Metrics{
			ascent = 683, descent = -217, cap_height = 662, x_height = 450, stem_v = 84, missing_width = 250,
			bbox = common.Rect{-168, -218, 1000, 898}, default_encoding = .Standard,
		}
	case .Times_Bold:
		return Std14_Metrics{
			ascent = 683, descent = -217, cap_height = 676, x_height = 461, stem_v = 136, missing_width = 250,
			bbox = common.Rect{-168, -218, 1000, 935}, default_encoding = .Standard,
		}
	case .Times_Italic:
		return Std14_Metrics{
			ascent = 683, descent = -217, cap_height = 653, x_height = 441, stem_v = 76, missing_width = 250,
			italic_angle = -15.5, bbox = common.Rect{-169, -217, 1010, 883}, default_encoding = .Standard,
		}
	case .Times_BoldItalic:
		return Std14_Metrics{
			ascent = 683, descent = -217, cap_height = 669, x_height = 462, stem_v = 124, missing_width = 250,
			italic_angle = -15.0, bbox = common.Rect{-200, -218, 996, 921}, default_encoding = .Standard,
		}
	case .Helvetica:
		return Std14_Metrics{
			ascent = 718, descent = -207, cap_height = 718, x_height = 523, stem_v = 88, missing_width = 278,
			bbox = common.Rect{-166, -225, 1000, 931}, default_encoding = .Standard,
		}
	case .Helvetica_Bold:
		return Std14_Metrics{
			ascent = 718, descent = -207, cap_height = 718, x_height = 532, stem_v = 140, missing_width = 278,
			bbox = common.Rect{-170, -228, 1003, 962}, default_encoding = .Standard,
		}
	case .Helvetica_Oblique:
		return Std14_Metrics{
			ascent = 718, descent = -207, cap_height = 718, x_height = 523, stem_v = 88, missing_width = 278,
			italic_angle = -12.0, bbox = common.Rect{-170, -225, 1116, 931}, default_encoding = .Standard,
		}
	case .Helvetica_BoldOblique:
		return Std14_Metrics{
			ascent = 718, descent = -207, cap_height = 718, x_height = 532, stem_v = 140, missing_width = 278,
			italic_angle = -12.0, bbox = common.Rect{-174, -228, 1114, 962}, default_encoding = .Standard,
		}
	case .Courier, .Courier_Bold, .Courier_Oblique, .Courier_BoldOblique:
		ang := -12.0 if (id == .Courier_Oblique || id == .Courier_BoldOblique) else 0.0
		sv  := 100.0 if (id == .Courier_Bold || id == .Courier_BoldOblique) else 51.0
		return Std14_Metrics{
			ascent = 629, descent = -157, cap_height = 562, x_height = 426, stem_v = sv, missing_width = 600,
			italic_angle = ang, bbox = common.Rect{-23, -250, 715, 805},
			is_fixed_pitch = true, default_encoding = .Standard,
		}
	case .Symbol:
		return Std14_Metrics{
			ascent = 1010, descent = -293, cap_height = 673, stem_v = 85, missing_width = 600,
			bbox = common.Rect{-180, -293, 1090, 1010},
			is_symbolic = true, default_encoding = .Symbol,
		}
	case .ZapfDingbats:
		return Std14_Metrics{
			ascent = 820, descent = -143, cap_height = 720, stem_v = 90, missing_width = 500,
			bbox = common.Rect{-1, -143, 981, 820},
			is_symbolic = true, default_encoding = .ZapfDingbats,
		}
	}
	return {}
}

// Looks up exact Adobe Core-14 glyph advance width (in 1/1000 em) by Adobe glyph name.
@(require_results)
std14_glyph_width :: proc(id: Std14_ID, glyph_name: string) -> (width: f64, found: bool) {
	if id == .None || len(glyph_name) == 0 || glyph_name == ".notdef" {
		return 0, false
	}

	switch id {
	case .None:
		return 0, false
	case .Courier, .Courier_Bold, .Courier_Oblique, .Courier_BoldOblique:
		return 600, true
	case .Helvetica, .Helvetica_Oblique:
		return _lookup_std14_width(_STD14_HELVETICA[:], glyph_name)
	case .Helvetica_Bold:
		return _lookup_std14_width(_STD14_HELVETICA_BOLD[:], glyph_name)
	case .Helvetica_BoldOblique:
		if glyph_name == "partialdiff" {
			return 494, true
		}
		return _lookup_std14_width(_STD14_HELVETICA_BOLD[:], glyph_name)
	case .Times_Roman:
		return _lookup_std14_width(_STD14_TIMES_ROMAN[:], glyph_name)
	case .Times_Bold:
		return _lookup_std14_width(_STD14_TIMES_BOLD[:], glyph_name)
	case .Times_Italic:
		return _lookup_std14_width(_STD14_TIMES_ITALIC[:], glyph_name)
	case .Times_BoldItalic:
		return _lookup_std14_width(_STD14_TIMES_BOLDITALIC[:], glyph_name)
	case .Symbol:
		return _lookup_std14_width(_STD14_SYMBOL[:], glyph_name)
	case .ZapfDingbats:
		return _lookup_std14_width(_STD14_ZAPF[:], glyph_name)
	}
	return 0, false
}

// Chooses a deterministic Fallback_Role from `/BaseFont`, `/Flags`, and CID collection metadata.
@(require_results)
fallback_role_for_pdf_font :: proc(
	base_font: string,
	flags: i64,
	cjk_coll: CJK_Collection,
	is_cid: bool,
) -> Fallback_Role {
	if std_id := std14_canonical_id(base_font); std_id != .None {
		switch std_id {
		case .None:                  return .Generic_Sans
		case .Times_Roman:           return .Times_Roman
		case .Times_Bold:            return .Times_Bold
		case .Times_Italic:          return .Times_Italic
		case .Times_BoldItalic:      return .Times_BoldItalic
		case .Helvetica:             return .Helvetica
		case .Helvetica_Bold:        return .Helvetica_Bold
		case .Helvetica_Oblique:     return .Helvetica_Oblique
		case .Helvetica_BoldOblique: return .Helvetica_BoldOblique
		case .Courier:               return .Courier
		case .Courier_Bold:          return .Courier_Bold
		case .Courier_Oblique:       return .Courier_Oblique
		case .Courier_BoldOblique:   return .Courier_BoldOblique
		case .Symbol:                return .Symbol
		case .ZapfDingbats:          return .ZapfDingbats
		}
	}

	if is_cid {
		clean := _strip_subset_prefix(base_font)
		is_cjk_serif := (flags & 0x02) != 0 ||
			strings.contains(clean, "Ming") || strings.contains(clean, "Song") ||
			strings.contains(clean, "SimSun") || strings.contains(clean, "Mincho") ||
			strings.contains(clean, "Batang") || strings.contains(clean, "Myungjo") ||
			strings.contains(clean, "Serif") || strings.contains(clean, "Kai") ||
			strings.contains(clean, "FangSong")
		switch cjk_coll {
		case .Japan1:   return .CJK_Japan_Serif if is_cjk_serif else .CJK_Japan
		case .GB1:      return .CJK_GB_Serif    if is_cjk_serif else .CJK_GB
		case .CNS1:     return .CJK_CNS_Serif   if is_cjk_serif else .CJK_CNS
		case .Korea1:   return .CJK_Korea_Serif if is_cjk_serif else .CJK_Korea
		case .Identity:
			if strings.contains(clean, "Gothic") || strings.contains(clean, "Mincho") || strings.contains(clean, "Hiragino") || strings.contains(clean, "Meiryo") {
				return .CJK_Japan_Serif if is_cjk_serif else .CJK_Japan
			}
			if strings.contains(clean, "Song") || strings.contains(clean, "SimSun") || strings.contains(clean, "Heiti") || strings.contains(clean, "PingFang") {
				return .CJK_GB_Serif if is_cjk_serif else .CJK_GB
			}
			if strings.contains(clean, "Ming") || strings.contains(clean, "MSung") {
				return .CJK_CNS_Serif if is_cjk_serif else .CJK_CNS
			}
			if strings.contains(clean, "Batang") || strings.contains(clean, "Myungjo") || strings.contains(clean, "Gulim") || strings.contains(clean, "Malgun") || strings.contains(clean, "AppleGothic") {
				return .CJK_Korea_Serif if is_cjk_serif else .CJK_Korea
			}
			return .Unicode_Fallback
		}
	}

	clean := _strip_subset_prefix(base_font)
	is_bold   := (flags & (1 << 18)) != 0 || strings.contains(clean, "Bold") || strings.contains(clean, "Black") || strings.contains(clean, "Heavy")
	is_italic := (flags & (1 << 6)) != 0 || strings.contains(clean, "Italic") || strings.contains(clean, "Oblique")
	is_fixed  := (flags & 0x01) != 0 || strings.contains(clean, "Mono") || strings.contains(clean, "Courier") || strings.contains(clean, "Consolas") || strings.contains(clean, "Menlo")
	is_serif  := (flags & 0x02) != 0 || strings.contains(clean, "Serif") || strings.contains(clean, "Times") || strings.contains(clean, "Roman") || strings.contains(clean, "Georgia") || strings.contains(clean, "Palatino") || strings.contains(clean, "Garamond") || strings.contains(clean, "Cambria")

	if is_fixed {
		return .Generic_Mono
	}
	if is_serif {
		if is_bold && is_italic { return .Generic_Serif_BoldItalic }
		if is_bold { return .Generic_Serif_Bold }
		if is_italic { return .Generic_Serif_Italic }
		return .Generic_Serif
	}
	if is_bold && is_italic { return .Generic_Sans_BoldOblique }
	if is_bold { return .Generic_Sans_Bold }
	if is_italic { return .Generic_Sans_Oblique }
	return .Generic_Sans
}

// Maps a Unicode codepoint to a script-specific Fallback_Role when primary/Unicode fallbacks lack a glyph.
@(require_results)
fallback_role_for_rune :: proc "contextless" (cp: rune) -> Fallback_Role {
	u := u32(cp)
	switch {
	case (u >= 0x0590 && u <= 0x05FF) || (u >= 0xFB1D && u <= 0xFB4F):
		return .Script_Hebrew
	case (u >= 0x0600 && u <= 0x06FF) || (u >= 0x0750 && u <= 0x077F) ||
	     (u >= 0x08A0 && u <= 0x08FF) || (u >= 0xFB50 && u <= 0xFDFF) ||
	     (u >= 0xFE70 && u <= 0xFEFF):
		return .Script_Arabic
	case (u >= 0x0900 && u <= 0x097F) || (u >= 0xA8E0 && u <= 0xA8FF):
		return .Script_Devanagari
	case u >= 0x0B80 && u <= 0x0BFF:
		return .Script_Tamil
	case u >= 0x0E00 && u <= 0x0E7F:
		return .Script_Thai
	case (u >= 0x10A0 && u <= 0x10FF) || (u >= 0x2D00 && u <= 0x2D2F):
		return .Script_Georgian
	case (u >= 0x1200 && u <= 0x139F) || (u >= 0x2D80 && u <= 0x2DDF):
		return .Script_Ethiopic
	case (u >= 0x1780 && u <= 0x17FF) || (u >= 0x19E0 && u <= 0x19FF):
		return .Script_Khmer
	case (u >= 0x0530 && u <= 0x058F) || (u >= 0xFB13 && u <= 0xFB17):
		return .Script_Armenian
	case (u >= 0x1100 && u <= 0x11FF) || (u >= 0x3130 && u <= 0x318F) || (u >= 0xAC00 && u <= 0xD7AF):
		return .CJK_Korea
	case (u >= 0x3040 && u <= 0x30FF) || (u >= 0x31F0 && u <= 0x31FF):
		return .CJK_Japan
	case (u >= 0x4E00 && u <= 0x9FFF) || (u >= 0x3400 && u <= 0x4DBF) || (u >= 0x20000 && u <= 0x2A6DF):
		return .CJK_GB
	case (u >= 0x1F300 && u <= 0x1F6FF) || (u >= 0x1F900 && u <= 0x1FAFF) || (u >= 0x1F1E6 && u <= 0x1F1FF):
		return .Emoji
	case (u >= 0x2100 && u <= 0x27FF) || (u >= 0x2900 && u <= 0x2BFF) ||
	     (u >= 0x1D000 && u <= 0x1D7FF) || (u >= 0x1F000 && u <= 0x1F1E5) || (u >= 0x1F700 && u <= 0x1F7FF):
		return .Script_Symbols
	case (u >= 0x1680 && u <= 0x16FF) || (u >= 0x10000 && u <= 0x10FFF) ||
	     (u >= 0x12000 && u <= 0x1254F) || (u >= 0x13000 && u <= 0x1345F):
		return .Script_Historic
	}
	return .None
}

// Resolves and caches a read-only open/system SFNT/CFF face for `role`, or nil if none exists on the host.
fallback_resolve_role :: proc(reg: ^Fallback_Registry, role: Fallback_Role) -> ^Fallback_Face {
	if reg == nil || role == .None || int(role) >= len(reg.slots) {
		return nil
	}
	idx := int(role)
	if reg.tried[idx] {
		return &reg.slots[idx] if reg.slots[idx].valid else nil
	}
	reg.tried[idx] = true

	cands := _candidates_for_role(role)
	for cand in cands {
		if _try_load_fallback_face(reg, role, idx, cand.path, cand.face_index) {
			return &reg.slots[idx]
		}
	}

	// Lazy directory scan fallback for Linux/custom font layouts (only runs on static miss).
	if dyn_path, dyn_idx, ok := _scan_host_font_for_role(reg, role); ok {
		if _try_load_fallback_face(reg, role, idx, dyn_path, dyn_idx) {
			return &reg.slots[idx]
		}
	}

	return nil
}

@(private="file")
_try_load_fallback_face :: proc(reg: ^Fallback_Registry, role: Fallback_Role, idx: int, path: string, face_index: u32) -> bool {
	data := _get_or_map_file(reg, path)
	if len(data) == 0 {
		return false
	}
	sfnt, serr := sfnt_parse_face(data, face_index, init_vm = false, allocator = reg.allocator)
	if serr != .None {
		return false
	}
	face := Fallback_Face{
		role       = role,
		path       = path,
		face_index = face_index,
		sfnt       = sfnt,
		valid      = true,
	}
	if sfnt.is_cff_opentype && len(sfnt.cff_data) > 0 {
		if cff, cerr := cff_parse(sfnt.cff_data, reg.allocator); cerr == .None {
			face.cff = cff
			face.has_cff = true
		} else {
			sfnt_destroy(&face.sfnt)
			return false
		}
	}
	reg.slots[idx] = face
	return true
}

// Looks up a glyph GID on a Fallback_Face by Unicode rune or PostScript glyph name.
@(require_results)
fallback_face_lookup_gid :: proc(face: ^Fallback_Face, glyph_name: string, cp: rune) -> (gid: u16, ok: bool) {
	if face == nil || !face.valid {
		return 0, false
	}
	if cp > 0 {
		if g, found := sfnt_cmap_lookup_unicode(&face.sfnt, u32(cp)); found && g != 0 {
			return g, true
		}
	}
	if len(glyph_name) > 0 && glyph_name != ".notdef" {
		if g, found := sfnt_find_glyph_by_post_name(&face.sfnt, glyph_name); found && g != 0 {
			return g, true
		}
		runes: [4]rune
		rcnt := glyph_name_to_runes(glyph_name, runes[:])
		if rcnt > 0 {
			if g, found := sfnt_cmap_lookup_unicode(&face.sfnt, u32(runes[0])); found && g != 0 {
				return g, true
			}
		}
	}
	return 0, false
}

// Emits a crisp geometric `.notdef` hollow box outline in 1/1000 em design space.
// Used when a host lacks system fallback fonts or a glyph is completely unmapped.
fallback_notdef_outline :: proc(out: ^Outline, width_1000: f64 = 500.0, ascent_1000: f64 = 750.0, descent_1000: f64 = 0.0) -> Font_Error {
	if out == nil {
		return .Invalid_Argument
	}
	outline_clear(out)
	w := width_1000 if width_1000 > 80 else 500.0
	out.advance_width = w
	out.lsb = 40.0

	x0 := 40.0
	x1 := w - 40.0
	y0 := descent_1000
	y1 := ascent_1000
	if y1 - y0 < 120.0 {
		y0 = 0.0
		y1 = 700.0
	}
	stroke := min(40.0, min((x1 - x0) * 0.2, (y1 - y0) * 0.2))

	// Outer rectangle (CCW)
	outline_move_to(out, common.Vec2{x0, y0}) or_return
	outline_line_to(out, common.Vec2{x1, y0}) or_return
	outline_line_to(out, common.Vec2{x1, y1}) or_return
	outline_line_to(out, common.Vec2{x0, y1}) or_return
	outline_close(out) or_return

	// Inner hole (CW)
	ix0 := x0 + stroke
	ix1 := x1 - stroke
	iy0 := y0 + stroke
	iy1 := y1 - stroke
	if ix1 > ix0 && iy1 > iy0 {
		outline_move_to(out, common.Vec2{ix0, iy0}) or_return
		outline_line_to(out, common.Vec2{ix0, iy1}) or_return
		outline_line_to(out, common.Vec2{ix1, iy1}) or_return
		outline_line_to(out, common.Vec2{ix1, iy0}) or_return
		outline_close(out) or_return
	}

	return .None
}

// -----------------------------------------------------------------------------
// Internal Helpers & Host Font Discovery Tables
// -----------------------------------------------------------------------------

@(private="file", require_results)
_strip_subset_prefix :: proc "contextless" (name: string) -> string {
	// PDF subset tag format: 6 uppercase ASCII letters followed by `+`
	if len(name) > 7 && name[6] == '+' {
		for i in 0..<6 {
			c := name[i]
			if c < 'A' || c > 'Z' {
				return name
			}
		}
		return name[7:]
	}
	return name
}

@(private="file")
_get_or_map_file :: proc(reg: ^Fallback_Registry, path: string) -> []u8 {
	if existing, ok := reg.mapped_files[path]; ok {
		return existing
	}
	data, merr := virtual.map_file(path, {.Read})
	if merr != nil || len(data) == 0 {
		if raw_data(data) != nil {
			virtual.unmap_file(data)
		}
		return nil
	}
	reg.mapped_files[path] = data
	return data
}

@(private="file", require_results)
_lookup_std14_width :: proc "contextless" (tbl: []Std14_Width, glyph_name: string) -> (width: f64, found: bool) {
	lo := 0
	hi := len(tbl) - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		entry := tbl[mid]
		if entry.name == glyph_name {
			return f64(entry.width), true
		}
		if entry.name < glyph_name {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return 0, false
}

@(private="file")
_CAND_TIMES_ROMAN := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Times.ttc", 0},
	{"/System/Library/Fonts/Supplemental/Times New Roman.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf", 0},
	{"/usr/share/fonts/liberation-serif/LiberationSerif-Regular.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusRoman-Regular.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyretermes-regular.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
}

@(private="file")
_CAND_TIMES_BOLD := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Times.ttc", 1},
	{"/System/Library/Fonts/Supplemental/Times New Roman Bold.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSerif-Bold.ttf", 0},
	{"/usr/share/fonts/liberation-serif/LiberationSerif-Bold.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusRoman-Bold.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyretermes-bold.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf", 0},
	{"/System/Library/Fonts/Times.ttc", 0},
}

@(private="file")
_CAND_TIMES_ITALIC := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Times.ttc", 2},
	{"/System/Library/Fonts/Supplemental/Times New Roman Italic.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSerif-Italic.ttf", 0},
	{"/usr/share/fonts/liberation-serif/LiberationSerif-Italic.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusRoman-Italic.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyretermes-italic.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSerif-Italic.ttf", 0},
	{"/System/Library/Fonts/Times.ttc", 0},
}

@(private="file")
_CAND_TIMES_BOLDITALIC := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Times.ttc", 3},
	{"/System/Library/Fonts/Supplemental/Times New Roman Bold Italic.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSerif-BoldItalic.ttf", 0},
	{"/usr/share/fonts/liberation-serif/LiberationSerif-BoldItalic.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusRoman-BoldItalic.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyretermes-bolditalic.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSerif-BoldItalic.ttf", 0},
	{"/System/Library/Fonts/Times.ttc", 0},
}

@(private="file")
_CAND_HELVETICA := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Helvetica.ttc", 0},
	{"/System/Library/Fonts/Supplemental/Arial.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf", 0},
	{"/usr/share/fonts/liberation-sans/LiberationSans-Regular.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusSans-Regular.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyreheros-regular.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
}

@(private="file")
_CAND_HELVETICA_BOLD := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Helvetica.ttc", 1},
	{"/System/Library/Fonts/Supplemental/Arial Bold.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf", 0},
	{"/usr/share/fonts/liberation-sans/LiberationSans-Bold.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusSans-Bold.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyreheros-bold.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 0},
	{"/System/Library/Fonts/Helvetica.ttc", 0},
}

@(private="file")
_CAND_HELVETICA_OBLIQUE := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Helvetica.ttc", 2},
	{"/System/Library/Fonts/Supplemental/Arial Italic.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSans-Italic.ttf", 0},
	{"/usr/share/fonts/liberation-sans/LiberationSans-Italic.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusSans-Italic.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyreheros-italic.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans-Oblique.ttf", 0},
	{"/System/Library/Fonts/Helvetica.ttc", 0},
}

@(private="file")
_CAND_HELVETICA_BOLDOBLIQUE := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Helvetica.ttc", 3},
	{"/System/Library/Fonts/Supplemental/Arial Bold Italic.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSans-BoldItalic.ttf", 0},
	{"/usr/share/fonts/liberation-sans/LiberationSans-BoldItalic.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusSans-BoldItalic.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyreheros-bolditalic.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans-BoldOblique.ttf", 0},
	{"/System/Library/Fonts/Helvetica.ttc", 0},
}

@(private="file")
_CAND_COURIER := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Courier.ttc", 0},
	{"/System/Library/Fonts/Supplemental/Courier New.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf", 0},
	{"/usr/share/fonts/liberation-mono/LiberationMono-Regular.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusMonoPS-Regular.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyrecursor-regular.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", 0},
}

@(private="file")
_CAND_COURIER_BOLD := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Courier.ttc", 1},
	{"/System/Library/Fonts/Supplemental/Courier New Bold.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf", 0},
	{"/usr/share/fonts/liberation-mono/LiberationMono-Bold.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusMonoPS-Bold.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyrecursor-bold.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf", 0},
	{"/System/Library/Fonts/Courier.ttc", 0},
}

@(private="file")
_CAND_COURIER_OBLIQUE := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Courier.ttc", 2},
	{"/System/Library/Fonts/Supplemental/Courier New Italic.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationMono-Italic.ttf", 0},
	{"/usr/share/fonts/liberation-mono/LiberationMono-Italic.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusMonoPS-Italic.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyrecursor-italic.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Oblique.ttf", 0},
	{"/System/Library/Fonts/Courier.ttc", 0},
}

@(private="file")
_CAND_COURIER_BOLDOBLIQUE := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Courier.ttc", 3},
	{"/System/Library/Fonts/Supplemental/Courier New Bold Italic.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationMono-BoldItalic.ttf", 0},
	{"/usr/share/fonts/liberation-mono/LiberationMono-BoldItalic.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/NimbusMonoPS-BoldItalic.otf", 0},
	{"/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyrecursor-bolditalic.otf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSansMono-BoldOblique.ttf", 0},
	{"/System/Library/Fonts/Courier.ttc", 0},
}

@(private="file")
_CAND_SYMBOL := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Symbol.ttf", 0},
	{"/System/Library/Fonts/Apple Symbols.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/StandardSymbolsPS.otf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansSymbols-Regular.ttf", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
}

@(private="file")
_CAND_ZAPF := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/ZapfDingbats.ttf", 0},
	{"/usr/share/fonts/opentype/urw-base35/D05000L.otf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansSymbols2-Regular.ttf", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
}

@(private="file")
_CAND_CJK_JAPAN := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc", 0},
	{"/System/Library/Fonts/Hiragino Sans GB.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/System/Library/Fonts/Supplemental/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansJP-Regular.otf", 0},
}

@(private="file")
_CAND_CJK_JAPAN_SERIF := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/ヒラギノ明朝 ProN.ttc", 0},
	{"/System/Library/Fonts/Supplemental/Songti.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSerifCJK-Regular.ttc", 0},
	{"/usr/share/fonts/noto-cjk/NotoSerifCJK-Regular.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSerifJP-Regular.otf", 0},
	{"/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 0},
}

@(private="file")
_CAND_CJK_GB := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/STHeiti Light.ttc", 0},
	{"/System/Library/Fonts/Hiragino Sans GB.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/System/Library/Fonts/Supplemental/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 2},
	{"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc", 2},
	{"/usr/share/fonts/opentype/noto/NotoSansSC-Regular.otf", 0},
	{"/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc", 0},
}

@(private="file")
_CAND_CJK_GB_SERIF := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/Songti.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSerifCJK-Regular.ttc", 2},
	{"/usr/share/fonts/noto-cjk/NotoSerifCJK-Regular.ttc", 2},
	{"/usr/share/fonts/opentype/noto/NotoSerifSC-Regular.otf", 0},
	{"/usr/share/fonts/truetype/arphic/uming.ttc", 0},
	{"/System/Library/Fonts/STHeiti Light.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 2},
}

@(private="file")
_CAND_CJK_CNS := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/STHeiti Light.ttc", 0},
	{"/System/Library/Fonts/Supplemental/Songti.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/System/Library/Fonts/Supplemental/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 3},
	{"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc", 3},
	{"/usr/share/fonts/opentype/noto/NotoSansTC-Regular.otf", 0},
	{"/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc", 0},
}

@(private="file")
_CAND_CJK_CNS_SERIF := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/Songti.ttc", 1},
	{"/System/Library/Fonts/Supplemental/Songti.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSerifCJK-Regular.ttc", 3},
	{"/usr/share/fonts/noto-cjk/NotoSerifCJK-Regular.ttc", 3},
	{"/usr/share/fonts/opentype/noto/NotoSerifTC-Regular.otf", 0},
	{"/usr/share/fonts/truetype/arphic/uming.ttc", 0},
	{"/System/Library/Fonts/STHeiti Light.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 3},
}

@(private="file")
_CAND_CJK_KOREA := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/AppleSDGothicNeo.ttc", 0},
	{"/System/Library/Fonts/Supplemental/AppleGothic.ttf", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/System/Library/Fonts/Supplemental/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 1},
	{"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc", 1},
	{"/usr/share/fonts/opentype/noto/NotoSansKR-Regular.otf", 0},
}

@(private="file")
_CAND_CJK_KOREA_SERIF := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/AppleMyungjo.ttf", 0},
	{"/usr/share/fonts/opentype/noto/NotoSerifCJK-Regular.ttc", 1},
	{"/usr/share/fonts/noto-cjk/NotoSerifCJK-Regular.ttc", 1},
	{"/usr/share/fonts/opentype/noto/NotoSerifKR-Regular.otf", 0},
	{"/System/Library/Fonts/AppleSDGothicNeo.ttc", 0},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 1},
}

@(private="file")
_CAND_SCRIPT_ARABIC := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/Al Nile.ttc", 0},
	{"/System/Library/Fonts/Supplemental/Baghdad.ttc", 0},
	{"/System/Library/Fonts/GeezaPro.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoNaskhArabic-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_HEBREW := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/ArialHB.ttc", 0},
	{"/System/Library/Fonts/Supplemental/NewPeninimMT.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansHebrew-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_DEVANAGARI := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Kohinoor.ttc", 0},
	{"/System/Library/Fonts/Supplemental/Devanagari Sangam MN.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansDevanagari-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/lohit-devanagari/Lohit-Devanagari.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_THAI := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Thonburi.ttc", 0},
	{"/System/Library/Fonts/Supplemental/Ayuthaya.ttf", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansThai-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/tlwg/Garuda.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_TAMIL := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/Tamil Sangam MN.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansTamil-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/lohit-tamil/Lohit-Tamil.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_KHMER := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/Khmer Sangam MN.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansKhmer-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/khmeros/KhmerOS.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_ETHIOPIC := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/Kefa.ttc", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansEthiopic-Regular.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_GEORGIAN := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Menlo.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansGeorgian-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_ARMENIAN := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Supplemental/Mshtakan.ttc", 0},
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansArmenian-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_SYMBOLS := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Apple Symbols.ttf", 0},
	{"/System/Library/Fonts/Supplemental/STIXTwoMath-Regular.otf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansSymbols-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansSymbols2-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0},
}

@(private="file")
_CAND_SCRIPT_HISTORIC := [?]_Fallback_Candidate{
	{"/usr/share/fonts/truetype/noto/NotoSansSymbols2-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansEgyptianHieroglyphs-Regular.ttf", 0},
	{"/usr/share/fonts/truetype/noto/NotoSansCuneiform-Regular.ttf", 0},
	{"/System/Library/Fonts/Apple Symbols.ttf", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0},
}

@(private="file")
_CAND_EMOJI := [?]_Fallback_Candidate{
	{"/System/Library/Fonts/Apple Color Emoji.ttc", 0},
	{"/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf", 0},
	{"/usr/share/fonts/opentype/noto/NotoColorEmoji.ttf", 0},
	{"/usr/share/fonts/truetype/twemoji/TwemojiMozilla.ttf", 0},
}

@(private="file")
_CAND_UNICODE := [?]_Fallback_Candidate{
	{"/Library/Fonts/Arial Unicode.ttf", 0},
	{"/System/Library/Fonts/Supplemental/Arial Unicode.ttf", 0},
	{"/System/Library/Fonts/Helvetica.ttc", 0},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 0},
	{"/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf", 0},
}

@(private="file")
_candidates_for_role :: proc "contextless" (role: Fallback_Role) -> []_Fallback_Candidate {
	switch role {
	case .None:
		return nil
	case .Times_Roman, .Generic_Serif:
		return _CAND_TIMES_ROMAN[:]
	case .Times_Bold, .Generic_Serif_Bold:
		return _CAND_TIMES_BOLD[:]
	case .Times_Italic, .Generic_Serif_Italic:
		return _CAND_TIMES_ITALIC[:]
	case .Times_BoldItalic, .Generic_Serif_BoldItalic:
		return _CAND_TIMES_BOLDITALIC[:]
	case .Helvetica, .Generic_Sans:
		return _CAND_HELVETICA[:]
	case .Helvetica_Bold, .Generic_Sans_Bold:
		return _CAND_HELVETICA_BOLD[:]
	case .Helvetica_Oblique, .Generic_Sans_Oblique:
		return _CAND_HELVETICA_OBLIQUE[:]
	case .Helvetica_BoldOblique, .Generic_Sans_BoldOblique:
		return _CAND_HELVETICA_BOLDOBLIQUE[:]
	case .Courier, .Generic_Mono:
		return _CAND_COURIER[:]
	case .Courier_Bold:
		return _CAND_COURIER_BOLD[:]
	case .Courier_Oblique:
		return _CAND_COURIER_OBLIQUE[:]
	case .Courier_BoldOblique:
		return _CAND_COURIER_BOLDOBLIQUE[:]
	case .Symbol:
		return _CAND_SYMBOL[:]
	case .ZapfDingbats:
		return _CAND_ZAPF[:]
	case .CJK_Japan:
		return _CAND_CJK_JAPAN[:]
	case .CJK_Japan_Serif:
		return _CAND_CJK_JAPAN_SERIF[:]
	case .CJK_GB:
		return _CAND_CJK_GB[:]
	case .CJK_GB_Serif:
		return _CAND_CJK_GB_SERIF[:]
	case .CJK_CNS:
		return _CAND_CJK_CNS[:]
	case .CJK_CNS_Serif:
		return _CAND_CJK_CNS_SERIF[:]
	case .CJK_Korea:
		return _CAND_CJK_KOREA[:]
	case .CJK_Korea_Serif:
		return _CAND_CJK_KOREA_SERIF[:]
	case .Script_Arabic:
		return _CAND_SCRIPT_ARABIC[:]
	case .Script_Hebrew:
		return _CAND_SCRIPT_HEBREW[:]
	case .Script_Devanagari:
		return _CAND_SCRIPT_DEVANAGARI[:]
	case .Script_Thai:
		return _CAND_SCRIPT_THAI[:]
	case .Script_Tamil:
		return _CAND_SCRIPT_TAMIL[:]
	case .Script_Khmer:
		return _CAND_SCRIPT_KHMER[:]
	case .Script_Ethiopic:
		return _CAND_SCRIPT_ETHIOPIC[:]
	case .Script_Georgian:
		return _CAND_SCRIPT_GEORGIAN[:]
	case .Script_Armenian:
		return _CAND_SCRIPT_ARMENIAN[:]
	case .Script_Symbols:
		return _CAND_SCRIPT_SYMBOLS[:]
	case .Script_Historic:
		return _CAND_SCRIPT_HISTORIC[:]
	case .Emoji:
		return _CAND_EMOJI[:]
	case .Unicode_Fallback:
		return _CAND_UNICODE[:]
	}
	return nil
}

@(private="file")
_ensure_host_fonts_scanned :: proc(reg: ^Fallback_Registry) {
	if reg.host_scanned {
		return
	}
	reg.host_scanned = true
	roots := [?]string{
		"/usr/share/fonts",
		"/usr/local/share/fonts",
		"/System/Library/Fonts",
		"/Library/Fonts",
	}
	MAX_SCAN_FILES :: 4096
	for root in roots {
		_scan_font_dir(reg, root, 0, MAX_SCAN_FILES)
		if len(reg.host_font_paths) >= MAX_SCAN_FILES {
			break
		}
	}
}

@(private="file")
_scan_font_dir :: proc(reg: ^Fallback_Registry, dir: string, depth: int, max_files: int) {
	if depth > 4 || len(reg.host_font_paths) >= max_files {
		return
	}
	entries, rerr := os.read_all_directory_by_path(dir, context.temp_allocator)
	if rerr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.temp_allocator)

	for fi in entries {
		if len(reg.host_font_paths) >= max_files {
			break
		}
		if fi.type == .Directory {
			_scan_font_dir(reg, fi.fullpath, depth + 1, max_files)
			continue
		}
		if fi.type != .Regular {
			continue
		}
		name := fi.name
		if strings.has_suffix(name, ".ttf") || strings.has_suffix(name, ".otf") || strings.has_suffix(name, ".ttc") ||
		   strings.has_suffix(name, ".TTF") || strings.has_suffix(name, ".OTF") || strings.has_suffix(name, ".TTC") {
			if cloned, cerr := strings.clone(fi.fullpath, reg.allocator); cerr == nil {
				append(&reg.host_font_paths, cloned)
			}
		}
	}
}

@(private="file")
_scan_host_font_for_role :: proc(reg: ^Fallback_Registry, role: Fallback_Role) -> (path: string, face_index: u32, ok: bool) {
	_ensure_host_fonts_scanned(reg)
	if len(reg.host_font_paths) == 0 {
		return "", 0, false
	}
	patterns: []string
	idx := u32(0)
	switch role {
	case .CJK_Japan:        patterns = {"NotoSansCJK", "NotoSansJP", "Hiragino", "DroidSansFallback"}
	case .CJK_Japan_Serif:  patterns = {"NotoSerifCJK", "NotoSerifJP", "Mincho", "Songti"}
	case .CJK_GB:           patterns = {"NotoSansCJK", "NotoSansSC", "wqy-zenhei", "DroidSansFallback"}; idx = 2
	case .CJK_GB_Serif:     patterns = {"NotoSerifCJK", "NotoSerifSC", "uming", "Songti"}; idx = 2
	case .CJK_CNS:          patterns = {"NotoSansCJK", "NotoSansTC", "wqy-zenhei", "DroidSansFallback"}; idx = 3
	case .CJK_CNS_Serif:    patterns = {"NotoSerifCJK", "NotoSerifTC", "uming", "Songti"}; idx = 3
	case .CJK_Korea:        patterns = {"NotoSansCJK", "NotoSansKR", "UnDotum", "NanumGothic"}; idx = 1
	case .CJK_Korea_Serif:  patterns = {"NotoSerifCJK", "NotoSerifKR", "NanumMyeongjo", "AppleMyungjo"}; idx = 1
	case .Script_Arabic:    patterns = {"NotoSansArabic", "NotoNaskhArabic", "Amiri", "DejaVuSans"}
	case .Script_Hebrew:    patterns = {"NotoSansHebrew", "NotoSerifHebrew", "DejaVuSans"}
	case .Script_Devanagari:patterns = {"NotoSansDevanagari", "Lohit-Devanagari", "Kohinoor"}
	case .Script_Thai:      patterns = {"NotoSansThai", "Garuda", "Loma", "Thonburi"}
	case .Script_Tamil:     patterns = {"NotoSansTamil", "Lohit-Tamil"}
	case .Script_Khmer:     patterns = {"NotoSansKhmer", "KhmerOS"}
	case .Script_Ethiopic:  patterns = {"NotoSansEthiopic", "AbyssinicaSIL"}
	case .Script_Georgian:  patterns = {"NotoSansGeorgian", "DejaVuSans"}
	case .Script_Armenian:  patterns = {"NotoSansArmenian", "DejaVuSans"}
	case .Script_Symbols:   patterns = {"Apple Symbols", "NotoSansSymbols2", "NotoSansSymbols", "STIX", "Symbola", "DejaVuSans"}
	case .Script_Historic:  patterns = {"NotoSansEgyptianHieroglyphs", "NotoSansCuneiform", "NotoSansSymbols2", "Apple Symbols", "DejaVuSans"}
	case .Emoji:            patterns = {"Apple Color Emoji", "NotoColorEmoji", "Twemoji", "NotoEmoji", "Segoe UI Emoji"}
	case .Unicode_Fallback: patterns = {"Arial Unicode", "NotoSans-Regular", "DejaVuSans", "LiberationSans-Regular"}
	case .None, .Times_Roman, .Times_Bold, .Times_Italic, .Times_BoldItalic,
	     .Helvetica, .Helvetica_Bold, .Helvetica_Oblique, .Helvetica_BoldOblique,
	     .Courier, .Courier_Bold, .Courier_Oblique, .Courier_BoldOblique,
	     .Symbol, .ZapfDingbats, .Generic_Sans, .Generic_Sans_Bold,
	     .Generic_Sans_Oblique, .Generic_Sans_BoldOblique, .Generic_Serif,
	     .Generic_Serif_Bold, .Generic_Serif_Italic, .Generic_Serif_BoldItalic,
	     .Generic_Mono:
		return "", 0, false
	}

	for pat in patterns {
		for p in reg.host_font_paths {
			if strings.contains(p, pat) {
				face_idx := idx if strings.contains(p, "CJK-Regular.ttc") else u32(0)
				return p, face_idx, true
			}
		}
	}
	return "", 0, false
}

// -----------------------------------------------------------------------------
// Standard-14 Adobe AFM Advance Widths (in 1/1000 em, binary-search sorted)
// -----------------------------------------------------------------------------

@(private="file")
_STD14_HELVETICA := [?]Std14_Width{
	{"A", 667}, {"AE", 1000}, {"Aacute", 667}, {"Acircumflex", 667},
	{"Adieresis", 667}, {"Agrave", 667}, {"Aring", 667}, {"Atilde", 667},
	{"B", 667}, {"C", 722}, {"Ccedilla", 722}, {"D", 722},
	{"Delta", 612}, {"E", 667}, {"Eacute", 667}, {"Ecircumflex", 667},
	{"Edieresis", 667}, {"Egrave", 667}, {"Eth", 722}, {"Euro", 556},
	{"F", 611}, {"G", 778}, {"H", 722}, {"I", 278},
	{"Iacute", 278}, {"Icircumflex", 278}, {"Idieresis", 278}, {"Igrave", 278},
	{"J", 500}, {"K", 667}, {"L", 556}, {"Lslash", 556},
	{"M", 833}, {"N", 722}, {"Ntilde", 722}, {"O", 778},
	{"OE", 1000}, {"Oacute", 778}, {"Ocircumflex", 778}, {"Odieresis", 778},
	{"Ograve", 778}, {"Omega", 768}, {"Oslash", 778}, {"Otilde", 778},
	{"P", 667}, {"Q", 778}, {"R", 722}, {"S", 667},
	{"Scaron", 667}, {"T", 611}, {"Thorn", 667}, {"U", 722},
	{"Uacute", 722}, {"Ucircumflex", 722}, {"Udieresis", 722}, {"Ugrave", 722},
	{"V", 667}, {"W", 944}, {"X", 667}, {"Y", 667},
	{"Yacute", 667}, {"Ydieresis", 667}, {"Z", 611}, {"Zcaron", 611},
	{"a", 556}, {"aacute", 556}, {"acircumflex", 556}, {"acute", 333},
	{"adieresis", 556}, {"ae", 889}, {"agrave", 556}, {"ampersand", 667},
	{"apple", 790}, {"approxequal", 549}, {"aring", 556}, {"asciicircum", 469},
	{"asciitilde", 584}, {"asterisk", 389}, {"at", 1015}, {"atilde", 556},
	{"b", 556}, {"backslash", 278}, {"bar", 260}, {"braceleft", 334},
	{"braceright", 334}, {"bracketleft", 278}, {"bracketright", 278}, {"breve", 333},
	{"brokenbar", 260}, {"bullet", 350}, {"c", 500}, {"caron", 333},
	{"ccedilla", 500}, {"cedilla", 333}, {"cent", 556}, {"circumflex", 333},
	{"colon", 278}, {"comma", 278}, {"copyright", 737}, {"currency", 556},
	{"d", 556}, {"dagger", 556}, {"daggerdbl", 556}, {"degree", 400},
	{"dieresis", 333}, {"divide", 549}, {"dollar", 556}, {"dotaccent", 333},
	{"dotlessi", 278}, {"e", 556}, {"eacute", 556}, {"ecircumflex", 556},
	{"edieresis", 556}, {"egrave", 556}, {"eight", 556}, {"ellipsis", 1000},
	{"emdash", 1000}, {"endash", 556}, {"equal", 584}, {"eth", 556},
	{"exclam", 278}, {"exclamdown", 333}, {"f", 278}, {"fi", 500},
	{"five", 556}, {"fl", 500}, {"florin", 556}, {"four", 556},
	{"fraction", 167}, {"g", 556}, {"germandbls", 611}, {"grave", 333},
	{"greater", 584}, {"greaterequal", 549}, {"guillemotleft", 556}, {"guillemotright", 556},
	{"guilsinglleft", 333}, {"guilsinglright", 333}, {"h", 556}, {"hungarumlaut", 333},
	{"hyphen", 333}, {"i", 222}, {"iacute", 278}, {"icircumflex", 278},
	{"idieresis", 278}, {"igrave", 278}, {"infinity", 713}, {"integral", 274},
	{"j", 222}, {"k", 500}, {"l", 222}, {"less", 584},
	{"lessequal", 549}, {"logicalnot", 584}, {"lozenge", 494}, {"lslash", 222},
	{"m", 833}, {"macron", 333}, {"minus", 584}, {"mu", 576},
	{"multiply", 584}, {"n", 556}, {"nine", 556}, {"notequal", 549},
	{"ntilde", 556}, {"numbersign", 556}, {"o", 556}, {"oacute", 556},
	{"ocircumflex", 556}, {"odieresis", 556}, {"oe", 944}, {"ogonek", 333},
	{"ograve", 556}, {"one", 556}, {"onehalf", 834}, {"onequarter", 834},
	{"onesuperior", 333}, {"ordfeminine", 370}, {"ordmasculine", 365}, {"oslash", 611},
	{"otilde", 556}, {"p", 556}, {"paragraph", 537}, {"parenleft", 333},
	{"parenright", 333}, {"partialdiff", 494}, {"percent", 889}, {"period", 278},
	{"periodcentered", 278}, {"perthousand", 1000}, {"pi", 549}, {"plus", 584},
	{"plusminus", 549}, {"product", 823}, {"q", 556}, {"question", 556},
	{"questiondown", 611}, {"quotedbl", 355}, {"quotedblbase", 333}, {"quotedblleft", 333},
	{"quotedblright", 333}, {"quoteleft", 222}, {"quoteright", 222}, {"quotesinglbase", 222},
	{"quotesingle", 191}, {"r", 333}, {"radical", 549}, {"registered", 737},
	{"ring", 333}, {"s", 500}, {"scaron", 500}, {"section", 556},
	{"semicolon", 278}, {"seven", 556}, {"six", 556}, {"slash", 278},
	{"space", 278}, {"sterling", 556}, {"summation", 713}, {"t", 278},
	{"thorn", 556}, {"three", 556}, {"threequarters", 834}, {"threesuperior", 333},
	{"tilde", 333}, {"trademark", 1000}, {"two", 556}, {"twosuperior", 333},
	{"u", 556}, {"uacute", 556}, {"ucircumflex", 556}, {"udieresis", 556},
	{"ugrave", 556}, {"underscore", 556}, {"v", 500}, {"w", 722},
	{"x", 500}, {"y", 500}, {"yacute", 500}, {"ydieresis", 500},
	{"yen", 556}, {"z", 500}, {"zcaron", 500}, {"zero", 556},
}

@(private="file")
_STD14_HELVETICA_BOLD := [?]Std14_Width{
	{"A", 722}, {"AE", 1000}, {"Aacute", 722}, {"Acircumflex", 722},
	{"Adieresis", 722}, {"Agrave", 722}, {"Aring", 722}, {"Atilde", 722},
	{"B", 722}, {"C", 722}, {"Ccedilla", 722}, {"D", 722},
	{"Delta", 612}, {"E", 667}, {"Eacute", 667}, {"Ecircumflex", 667},
	{"Edieresis", 667}, {"Egrave", 667}, {"Eth", 722}, {"Euro", 556},
	{"F", 611}, {"G", 778}, {"H", 722}, {"I", 278},
	{"Iacute", 278}, {"Icircumflex", 278}, {"Idieresis", 278}, {"Igrave", 278},
	{"J", 556}, {"K", 722}, {"L", 611}, {"Lslash", 611},
	{"M", 833}, {"N", 722}, {"Ntilde", 722}, {"O", 778},
	{"OE", 1000}, {"Oacute", 778}, {"Ocircumflex", 778}, {"Odieresis", 778},
	{"Ograve", 778}, {"Omega", 768}, {"Oslash", 778}, {"Otilde", 778},
	{"P", 667}, {"Q", 778}, {"R", 722}, {"S", 667},
	{"Scaron", 667}, {"T", 611}, {"Thorn", 667}, {"U", 722},
	{"Uacute", 722}, {"Ucircumflex", 722}, {"Udieresis", 722}, {"Ugrave", 722},
	{"V", 667}, {"W", 944}, {"X", 667}, {"Y", 667},
	{"Yacute", 667}, {"Ydieresis", 667}, {"Z", 611}, {"Zcaron", 611},
	{"a", 556}, {"aacute", 556}, {"acircumflex", 556}, {"acute", 333},
	{"adieresis", 556}, {"ae", 889}, {"agrave", 556}, {"ampersand", 722},
	{"apple", 790}, {"approxequal", 549}, {"aring", 556}, {"asciicircum", 584},
	{"asciitilde", 584}, {"asterisk", 389}, {"at", 975}, {"atilde", 556},
	{"b", 611}, {"backslash", 278}, {"bar", 280}, {"braceleft", 389},
	{"braceright", 389}, {"bracketleft", 333}, {"bracketright", 333}, {"breve", 333},
	{"brokenbar", 280}, {"bullet", 350}, {"c", 556}, {"caron", 333},
	{"ccedilla", 556}, {"cedilla", 333}, {"cent", 556}, {"circumflex", 333},
	{"colon", 333}, {"comma", 278}, {"copyright", 737}, {"currency", 556},
	{"d", 611}, {"dagger", 556}, {"daggerdbl", 556}, {"degree", 400},
	{"dieresis", 333}, {"divide", 549}, {"dollar", 556}, {"dotaccent", 333},
	{"dotlessi", 278}, {"e", 556}, {"eacute", 556}, {"ecircumflex", 556},
	{"edieresis", 556}, {"egrave", 556}, {"eight", 556}, {"ellipsis", 1000},
	{"emdash", 1000}, {"endash", 556}, {"equal", 584}, {"eth", 611},
	{"exclam", 333}, {"exclamdown", 333}, {"f", 333}, {"fi", 611},
	{"five", 556}, {"fl", 611}, {"florin", 556}, {"four", 556},
	{"fraction", 167}, {"g", 611}, {"germandbls", 611}, {"grave", 333},
	{"greater", 584}, {"greaterequal", 549}, {"guillemotleft", 556}, {"guillemotright", 556},
	{"guilsinglleft", 333}, {"guilsinglright", 333}, {"h", 611}, {"hungarumlaut", 333},
	{"hyphen", 333}, {"i", 278}, {"iacute", 278}, {"icircumflex", 278},
	{"idieresis", 278}, {"igrave", 278}, {"infinity", 713}, {"integral", 274},
	{"j", 278}, {"k", 556}, {"l", 278}, {"less", 584},
	{"lessequal", 549}, {"logicalnot", 584}, {"lozenge", 494}, {"lslash", 278},
	{"m", 889}, {"macron", 333}, {"minus", 584}, {"mu", 576},
	{"multiply", 584}, {"n", 611}, {"nine", 556}, {"notequal", 549},
	{"ntilde", 611}, {"numbersign", 556}, {"o", 611}, {"oacute", 611},
	{"ocircumflex", 611}, {"odieresis", 611}, {"oe", 944}, {"ogonek", 333},
	{"ograve", 611}, {"one", 556}, {"onehalf", 834}, {"onequarter", 834},
	{"onesuperior", 333}, {"ordfeminine", 370}, {"ordmasculine", 365}, {"oslash", 611},
	{"otilde", 611}, {"p", 611}, {"paragraph", 556}, {"parenleft", 333},
	{"parenright", 333}, {"partialdiff", 554}, {"percent", 889}, {"period", 278},
	{"periodcentered", 278}, {"perthousand", 1000}, {"pi", 549}, {"plus", 584},
	{"plusminus", 549}, {"product", 823}, {"q", 611}, {"question", 611},
	{"questiondown", 611}, {"quotedbl", 474}, {"quotedblbase", 500}, {"quotedblleft", 500},
	{"quotedblright", 500}, {"quoteleft", 278}, {"quoteright", 278}, {"quotesinglbase", 278},
	{"quotesingle", 238}, {"r", 389}, {"radical", 549}, {"registered", 737},
	{"ring", 333}, {"s", 556}, {"scaron", 556}, {"section", 556},
	{"semicolon", 333}, {"seven", 556}, {"six", 556}, {"slash", 278},
	{"space", 278}, {"sterling", 556}, {"summation", 713}, {"t", 333},
	{"thorn", 611}, {"three", 556}, {"threequarters", 834}, {"threesuperior", 333},
	{"tilde", 333}, {"trademark", 1000}, {"two", 556}, {"twosuperior", 333},
	{"u", 611}, {"uacute", 611}, {"ucircumflex", 611}, {"udieresis", 611},
	{"ugrave", 611}, {"underscore", 556}, {"v", 556}, {"w", 778},
	{"x", 556}, {"y", 556}, {"yacute", 556}, {"ydieresis", 556},
	{"yen", 556}, {"z", 500}, {"zcaron", 500}, {"zero", 556},
}

@(private="file")
_STD14_TIMES_ROMAN := [?]Std14_Width{
	{"A", 722}, {"AE", 889}, {"Aacute", 722}, {"Acircumflex", 722},
	{"Adieresis", 722}, {"Agrave", 722}, {"Aring", 722}, {"Atilde", 722},
	{"B", 667}, {"C", 667}, {"Ccedilla", 667}, {"D", 722},
	{"Delta", 612}, {"E", 611}, {"Eacute", 611}, {"Ecircumflex", 611},
	{"Edieresis", 611}, {"Egrave", 611}, {"Eth", 722}, {"Euro", 556},
	{"F", 556}, {"G", 722}, {"H", 722}, {"I", 333},
	{"Iacute", 333}, {"Icircumflex", 333}, {"Idieresis", 333}, {"Igrave", 333},
	{"J", 389}, {"K", 722}, {"L", 611}, {"Lslash", 611},
	{"M", 889}, {"N", 722}, {"Ntilde", 722}, {"O", 722},
	{"OE", 889}, {"Oacute", 722}, {"Ocircumflex", 722}, {"Odieresis", 722},
	{"Ograve", 722}, {"Omega", 768}, {"Oslash", 722}, {"Otilde", 722},
	{"P", 556}, {"Q", 722}, {"R", 667}, {"S", 556},
	{"Scaron", 556}, {"T", 611}, {"Thorn", 556}, {"U", 722},
	{"Uacute", 722}, {"Ucircumflex", 722}, {"Udieresis", 722}, {"Ugrave", 722},
	{"V", 722}, {"W", 944}, {"X", 722}, {"Y", 722},
	{"Yacute", 722}, {"Ydieresis", 722}, {"Z", 611}, {"Zcaron", 611},
	{"a", 444}, {"aacute", 444}, {"acircumflex", 444}, {"acute", 333},
	{"adieresis", 444}, {"ae", 667}, {"agrave", 444}, {"ampersand", 778},
	{"apple", 790}, {"approxequal", 549}, {"aring", 444}, {"asciicircum", 469},
	{"asciitilde", 541}, {"asterisk", 500}, {"at", 921}, {"atilde", 444},
	{"b", 500}, {"backslash", 278}, {"bar", 200}, {"braceleft", 480},
	{"braceright", 480}, {"bracketleft", 333}, {"bracketright", 333}, {"breve", 333},
	{"brokenbar", 200}, {"bullet", 350}, {"c", 444}, {"caron", 333},
	{"ccedilla", 444}, {"cedilla", 333}, {"cent", 500}, {"circumflex", 333},
	{"colon", 278}, {"comma", 250}, {"copyright", 760}, {"currency", 500},
	{"d", 500}, {"dagger", 500}, {"daggerdbl", 500}, {"degree", 400},
	{"dieresis", 333}, {"divide", 549}, {"dollar", 500}, {"dotaccent", 333},
	{"dotlessi", 278}, {"e", 444}, {"eacute", 444}, {"ecircumflex", 444},
	{"edieresis", 444}, {"egrave", 444}, {"eight", 500}, {"ellipsis", 1000},
	{"emdash", 1000}, {"endash", 500}, {"equal", 564}, {"eth", 500},
	{"exclam", 333}, {"exclamdown", 333}, {"f", 333}, {"fi", 556},
	{"five", 500}, {"fl", 556}, {"florin", 500}, {"four", 500},
	{"fraction", 167}, {"g", 500}, {"germandbls", 500}, {"grave", 333},
	{"greater", 564}, {"greaterequal", 549}, {"guillemotleft", 500}, {"guillemotright", 500},
	{"guilsinglleft", 333}, {"guilsinglright", 333}, {"h", 500}, {"hungarumlaut", 333},
	{"hyphen", 333}, {"i", 278}, {"iacute", 278}, {"icircumflex", 278},
	{"idieresis", 278}, {"igrave", 278}, {"infinity", 713}, {"integral", 274},
	{"j", 278}, {"k", 500}, {"l", 278}, {"less", 564},
	{"lessequal", 549}, {"logicalnot", 564}, {"lozenge", 494}, {"lslash", 278},
	{"m", 778}, {"macron", 333}, {"minus", 564}, {"mu", 576},
	{"multiply", 564}, {"n", 500}, {"nine", 500}, {"notequal", 549},
	{"ntilde", 500}, {"numbersign", 500}, {"o", 500}, {"oacute", 500},
	{"ocircumflex", 500}, {"odieresis", 500}, {"oe", 722}, {"ogonek", 333},
	{"ograve", 500}, {"one", 500}, {"onehalf", 750}, {"onequarter", 750},
	{"onesuperior", 300}, {"ordfeminine", 276}, {"ordmasculine", 310}, {"oslash", 500},
	{"otilde", 500}, {"p", 500}, {"paragraph", 453}, {"parenleft", 333},
	{"parenright", 333}, {"partialdiff", 494}, {"percent", 833}, {"period", 250},
	{"periodcentered", 250}, {"perthousand", 1000}, {"pi", 549}, {"plus", 564},
	{"plusminus", 549}, {"product", 823}, {"q", 500}, {"question", 444},
	{"questiondown", 444}, {"quotedbl", 408}, {"quotedblbase", 444}, {"quotedblleft", 444},
	{"quotedblright", 444}, {"quoteleft", 333}, {"quoteright", 333}, {"quotesinglbase", 333},
	{"quotesingle", 180}, {"r", 333}, {"radical", 549}, {"registered", 760},
	{"ring", 333}, {"s", 389}, {"scaron", 389}, {"section", 500},
	{"semicolon", 278}, {"seven", 500}, {"six", 500}, {"slash", 278},
	{"space", 250}, {"sterling", 500}, {"summation", 713}, {"t", 278},
	{"thorn", 500}, {"three", 500}, {"threequarters", 750}, {"threesuperior", 300},
	{"tilde", 333}, {"trademark", 980}, {"two", 500}, {"twosuperior", 300},
	{"u", 500}, {"uacute", 500}, {"ucircumflex", 500}, {"udieresis", 500},
	{"ugrave", 500}, {"underscore", 500}, {"v", 500}, {"w", 722},
	{"x", 500}, {"y", 500}, {"yacute", 500}, {"ydieresis", 500},
	{"yen", 500}, {"z", 444}, {"zcaron", 444}, {"zero", 500},
}

@(private="file")
_STD14_TIMES_BOLD := [?]Std14_Width{
	{"A", 722}, {"AE", 1000}, {"Aacute", 722}, {"Acircumflex", 722},
	{"Adieresis", 722}, {"Agrave", 722}, {"Aring", 722}, {"Atilde", 722},
	{"B", 667}, {"C", 722}, {"Ccedilla", 722}, {"D", 722},
	{"Delta", 612}, {"E", 667}, {"Eacute", 667}, {"Ecircumflex", 667},
	{"Edieresis", 667}, {"Egrave", 667}, {"Eth", 722}, {"Euro", 556},
	{"F", 611}, {"G", 778}, {"H", 778}, {"I", 389},
	{"Iacute", 389}, {"Icircumflex", 389}, {"Idieresis", 389}, {"Igrave", 389},
	{"J", 500}, {"K", 778}, {"L", 667}, {"Lslash", 667},
	{"M", 944}, {"N", 722}, {"Ntilde", 722}, {"O", 778},
	{"OE", 1000}, {"Oacute", 778}, {"Ocircumflex", 778}, {"Odieresis", 778},
	{"Ograve", 778}, {"Omega", 768}, {"Oslash", 778}, {"Otilde", 778},
	{"P", 611}, {"Q", 778}, {"R", 722}, {"S", 556},
	{"Scaron", 556}, {"T", 667}, {"Thorn", 611}, {"U", 722},
	{"Uacute", 722}, {"Ucircumflex", 722}, {"Udieresis", 722}, {"Ugrave", 722},
	{"V", 722}, {"W", 1000}, {"X", 722}, {"Y", 722},
	{"Yacute", 722}, {"Ydieresis", 722}, {"Z", 667}, {"Zcaron", 667},
	{"a", 500}, {"aacute", 500}, {"acircumflex", 500}, {"acute", 333},
	{"adieresis", 500}, {"ae", 722}, {"agrave", 500}, {"ampersand", 833},
	{"apple", 790}, {"approxequal", 549}, {"aring", 500}, {"asciicircum", 581},
	{"asciitilde", 520}, {"asterisk", 500}, {"at", 930}, {"atilde", 500},
	{"b", 556}, {"backslash", 278}, {"bar", 220}, {"braceleft", 394},
	{"braceright", 394}, {"bracketleft", 333}, {"bracketright", 333}, {"breve", 333},
	{"brokenbar", 220}, {"bullet", 350}, {"c", 444}, {"caron", 333},
	{"ccedilla", 444}, {"cedilla", 333}, {"cent", 500}, {"circumflex", 333},
	{"colon", 333}, {"comma", 250}, {"copyright", 747}, {"currency", 500},
	{"d", 556}, {"dagger", 500}, {"daggerdbl", 500}, {"degree", 400},
	{"dieresis", 333}, {"divide", 549}, {"dollar", 500}, {"dotaccent", 333},
	{"dotlessi", 278}, {"e", 444}, {"eacute", 444}, {"ecircumflex", 444},
	{"edieresis", 444}, {"egrave", 444}, {"eight", 500}, {"ellipsis", 1000},
	{"emdash", 1000}, {"endash", 500}, {"equal", 570}, {"eth", 500},
	{"exclam", 333}, {"exclamdown", 333}, {"f", 333}, {"fi", 556},
	{"five", 500}, {"fl", 556}, {"florin", 500}, {"four", 500},
	{"fraction", 167}, {"g", 500}, {"germandbls", 556}, {"grave", 333},
	{"greater", 570}, {"greaterequal", 549}, {"guillemotleft", 500}, {"guillemotright", 500},
	{"guilsinglleft", 333}, {"guilsinglright", 333}, {"h", 556}, {"hungarumlaut", 333},
	{"hyphen", 333}, {"i", 278}, {"iacute", 278}, {"icircumflex", 278},
	{"idieresis", 278}, {"igrave", 278}, {"infinity", 713}, {"integral", 274},
	{"j", 333}, {"k", 556}, {"l", 278}, {"less", 570},
	{"lessequal", 549}, {"logicalnot", 570}, {"lozenge", 494}, {"lslash", 278},
	{"m", 833}, {"macron", 333}, {"minus", 570}, {"mu", 576},
	{"multiply", 570}, {"n", 556}, {"nine", 500}, {"notequal", 549},
	{"ntilde", 556}, {"numbersign", 500}, {"o", 500}, {"oacute", 500},
	{"ocircumflex", 500}, {"odieresis", 500}, {"oe", 722}, {"ogonek", 333},
	{"ograve", 500}, {"one", 500}, {"onehalf", 750}, {"onequarter", 750},
	{"onesuperior", 300}, {"ordfeminine", 300}, {"ordmasculine", 330}, {"oslash", 500},
	{"otilde", 500}, {"p", 556}, {"paragraph", 540}, {"parenleft", 333},
	{"parenright", 333}, {"partialdiff", 494}, {"percent", 1000}, {"period", 250},
	{"periodcentered", 250}, {"perthousand", 1000}, {"pi", 549}, {"plus", 570},
	{"plusminus", 549}, {"product", 823}, {"q", 556}, {"question", 500},
	{"questiondown", 500}, {"quotedbl", 555}, {"quotedblbase", 500}, {"quotedblleft", 500},
	{"quotedblright", 500}, {"quoteleft", 333}, {"quoteright", 333}, {"quotesinglbase", 333},
	{"quotesingle", 278}, {"r", 444}, {"radical", 549}, {"registered", 747},
	{"ring", 333}, {"s", 389}, {"scaron", 389}, {"section", 500},
	{"semicolon", 333}, {"seven", 500}, {"six", 500}, {"slash", 278},
	{"space", 250}, {"sterling", 500}, {"summation", 713}, {"t", 333},
	{"thorn", 556}, {"three", 500}, {"threequarters", 750}, {"threesuperior", 300},
	{"tilde", 333}, {"trademark", 1000}, {"two", 500}, {"twosuperior", 300},
	{"u", 556}, {"uacute", 556}, {"ucircumflex", 556}, {"udieresis", 556},
	{"ugrave", 556}, {"underscore", 500}, {"v", 500}, {"w", 722},
	{"x", 500}, {"y", 500}, {"yacute", 500}, {"ydieresis", 500},
	{"yen", 500}, {"z", 444}, {"zcaron", 444}, {"zero", 500},
}

@(private="file")
_STD14_TIMES_ITALIC := [?]Std14_Width{
	{"A", 611}, {"AE", 889}, {"Aacute", 611}, {"Acircumflex", 611},
	{"Adieresis", 611}, {"Agrave", 611}, {"Aring", 611}, {"Atilde", 611},
	{"B", 611}, {"C", 667}, {"Ccedilla", 667}, {"D", 722},
	{"Delta", 612}, {"E", 611}, {"Eacute", 611}, {"Ecircumflex", 611},
	{"Edieresis", 611}, {"Egrave", 611}, {"Eth", 722}, {"Euro", 556},
	{"F", 611}, {"G", 722}, {"H", 722}, {"I", 333},
	{"Iacute", 333}, {"Icircumflex", 333}, {"Idieresis", 333}, {"Igrave", 333},
	{"J", 444}, {"K", 667}, {"L", 556}, {"Lslash", 556},
	{"M", 833}, {"N", 667}, {"Ntilde", 667}, {"O", 722},
	{"OE", 944}, {"Oacute", 722}, {"Ocircumflex", 722}, {"Odieresis", 722},
	{"Ograve", 722}, {"Omega", 768}, {"Oslash", 722}, {"Otilde", 722},
	{"P", 611}, {"Q", 722}, {"R", 611}, {"S", 500},
	{"Scaron", 500}, {"T", 556}, {"Thorn", 611}, {"U", 722},
	{"Uacute", 722}, {"Ucircumflex", 722}, {"Udieresis", 722}, {"Ugrave", 722},
	{"V", 611}, {"W", 833}, {"X", 611}, {"Y", 556},
	{"Yacute", 556}, {"Ydieresis", 556}, {"Z", 556}, {"Zcaron", 556},
	{"a", 500}, {"aacute", 500}, {"acircumflex", 500}, {"acute", 333},
	{"adieresis", 500}, {"ae", 667}, {"agrave", 500}, {"ampersand", 778},
	{"apple", 790}, {"approxequal", 549}, {"aring", 500}, {"asciicircum", 422},
	{"asciitilde", 541}, {"asterisk", 500}, {"at", 920}, {"atilde", 500},
	{"b", 500}, {"backslash", 278}, {"bar", 275}, {"braceleft", 400},
	{"braceright", 400}, {"bracketleft", 389}, {"bracketright", 389}, {"breve", 333},
	{"brokenbar", 275}, {"bullet", 350}, {"c", 444}, {"caron", 333},
	{"ccedilla", 444}, {"cedilla", 333}, {"cent", 500}, {"circumflex", 333},
	{"colon", 333}, {"comma", 250}, {"copyright", 760}, {"currency", 500},
	{"d", 500}, {"dagger", 500}, {"daggerdbl", 500}, {"degree", 400},
	{"dieresis", 333}, {"divide", 549}, {"dollar", 500}, {"dotaccent", 333},
	{"dotlessi", 278}, {"e", 444}, {"eacute", 444}, {"ecircumflex", 444},
	{"edieresis", 444}, {"egrave", 444}, {"eight", 500}, {"ellipsis", 889},
	{"emdash", 889}, {"endash", 500}, {"equal", 675}, {"eth", 500},
	{"exclam", 333}, {"exclamdown", 389}, {"f", 278}, {"fi", 500},
	{"five", 500}, {"fl", 500}, {"florin", 500}, {"four", 500},
	{"fraction", 167}, {"g", 500}, {"germandbls", 500}, {"grave", 333},
	{"greater", 675}, {"greaterequal", 549}, {"guillemotleft", 500}, {"guillemotright", 500},
	{"guilsinglleft", 333}, {"guilsinglright", 333}, {"h", 500}, {"hungarumlaut", 333},
	{"hyphen", 333}, {"i", 278}, {"iacute", 278}, {"icircumflex", 278},
	{"idieresis", 278}, {"igrave", 278}, {"infinity", 713}, {"integral", 274},
	{"j", 278}, {"k", 444}, {"l", 278}, {"less", 675},
	{"lessequal", 549}, {"logicalnot", 675}, {"lozenge", 494}, {"lslash", 278},
	{"m", 722}, {"macron", 333}, {"minus", 675}, {"mu", 576},
	{"multiply", 675}, {"n", 500}, {"nine", 500}, {"notequal", 549},
	{"ntilde", 500}, {"numbersign", 500}, {"o", 500}, {"oacute", 500},
	{"ocircumflex", 500}, {"odieresis", 500}, {"oe", 667}, {"ogonek", 333},
	{"ograve", 500}, {"one", 500}, {"onehalf", 750}, {"onequarter", 750},
	{"onesuperior", 300}, {"ordfeminine", 276}, {"ordmasculine", 310}, {"oslash", 500},
	{"otilde", 500}, {"p", 500}, {"paragraph", 523}, {"parenleft", 333},
	{"parenright", 333}, {"partialdiff", 494}, {"percent", 833}, {"period", 250},
	{"periodcentered", 250}, {"perthousand", 1000}, {"pi", 549}, {"plus", 675},
	{"plusminus", 549}, {"product", 823}, {"q", 500}, {"question", 500},
	{"questiondown", 500}, {"quotedbl", 420}, {"quotedblbase", 556}, {"quotedblleft", 556},
	{"quotedblright", 556}, {"quoteleft", 333}, {"quoteright", 333}, {"quotesinglbase", 333},
	{"quotesingle", 214}, {"r", 389}, {"radical", 549}, {"registered", 760},
	{"ring", 333}, {"s", 389}, {"scaron", 389}, {"section", 500},
	{"semicolon", 333}, {"seven", 500}, {"six", 500}, {"slash", 278},
	{"space", 250}, {"sterling", 500}, {"summation", 713}, {"t", 278},
	{"thorn", 500}, {"three", 500}, {"threequarters", 750}, {"threesuperior", 300},
	{"tilde", 333}, {"trademark", 980}, {"two", 500}, {"twosuperior", 300},
	{"u", 500}, {"uacute", 500}, {"ucircumflex", 500}, {"udieresis", 500},
	{"ugrave", 500}, {"underscore", 500}, {"v", 444}, {"w", 667},
	{"x", 444}, {"y", 444}, {"yacute", 444}, {"ydieresis", 444},
	{"yen", 500}, {"z", 389}, {"zcaron", 389}, {"zero", 500},
}

@(private="file")
_STD14_TIMES_BOLDITALIC := [?]Std14_Width{
	{"A", 667}, {"AE", 944}, {"Aacute", 667}, {"Acircumflex", 667},
	{"Adieresis", 667}, {"Agrave", 667}, {"Aring", 667}, {"Atilde", 667},
	{"B", 667}, {"C", 667}, {"Ccedilla", 667}, {"D", 722},
	{"Delta", 612}, {"E", 667}, {"Eacute", 667}, {"Ecircumflex", 667},
	{"Edieresis", 667}, {"Egrave", 667}, {"Eth", 722}, {"Euro", 556},
	{"F", 667}, {"G", 722}, {"H", 778}, {"I", 389},
	{"Iacute", 389}, {"Icircumflex", 389}, {"Idieresis", 389}, {"Igrave", 389},
	{"J", 500}, {"K", 667}, {"L", 611}, {"Lslash", 611},
	{"M", 889}, {"N", 722}, {"Ntilde", 722}, {"O", 722},
	{"OE", 944}, {"Oacute", 722}, {"Ocircumflex", 722}, {"Odieresis", 722},
	{"Ograve", 722}, {"Omega", 768}, {"Oslash", 722}, {"Otilde", 722},
	{"P", 611}, {"Q", 722}, {"R", 667}, {"S", 556},
	{"Scaron", 556}, {"T", 611}, {"Thorn", 611}, {"U", 722},
	{"Uacute", 722}, {"Ucircumflex", 722}, {"Udieresis", 722}, {"Ugrave", 722},
	{"V", 667}, {"W", 889}, {"X", 667}, {"Y", 611},
	{"Yacute", 611}, {"Ydieresis", 611}, {"Z", 611}, {"Zcaron", 611},
	{"a", 500}, {"aacute", 500}, {"acircumflex", 500}, {"acute", 333},
	{"adieresis", 500}, {"ae", 722}, {"agrave", 500}, {"ampersand", 778},
	{"apple", 790}, {"approxequal", 549}, {"aring", 500}, {"asciicircum", 570},
	{"asciitilde", 570}, {"asterisk", 500}, {"at", 832}, {"atilde", 500},
	{"b", 500}, {"backslash", 278}, {"bar", 220}, {"braceleft", 348},
	{"braceright", 348}, {"bracketleft", 333}, {"bracketright", 333}, {"breve", 333},
	{"brokenbar", 220}, {"bullet", 350}, {"c", 444}, {"caron", 333},
	{"ccedilla", 444}, {"cedilla", 333}, {"cent", 500}, {"circumflex", 333},
	{"colon", 333}, {"comma", 250}, {"copyright", 747}, {"currency", 500},
	{"d", 500}, {"dagger", 500}, {"daggerdbl", 500}, {"degree", 400},
	{"dieresis", 333}, {"divide", 549}, {"dollar", 500}, {"dotaccent", 333},
	{"dotlessi", 278}, {"e", 444}, {"eacute", 444}, {"ecircumflex", 444},
	{"edieresis", 485}, {"egrave", 444}, {"eight", 500}, {"ellipsis", 1000},
	{"emdash", 1000}, {"endash", 500}, {"equal", 570}, {"eth", 500},
	{"exclam", 389}, {"exclamdown", 389}, {"f", 333}, {"fi", 556},
	{"five", 500}, {"fl", 556}, {"florin", 500}, {"four", 500},
	{"fraction", 167}, {"g", 500}, {"germandbls", 500}, {"grave", 333},
	{"greater", 570}, {"greaterequal", 549}, {"guillemotleft", 500}, {"guillemotright", 500},
	{"guilsinglleft", 333}, {"guilsinglright", 333}, {"h", 556}, {"hungarumlaut", 333},
	{"hyphen", 333}, {"i", 278}, {"iacute", 278}, {"icircumflex", 278},
	{"idieresis", 395}, {"igrave", 278}, {"infinity", 713}, {"integral", 274},
	{"j", 278}, {"k", 500}, {"l", 278}, {"less", 570},
	{"lessequal", 549}, {"logicalnot", 606}, {"lozenge", 494}, {"lslash", 345},
	{"m", 778}, {"macron", 333}, {"minus", 606}, {"mu", 576},
	{"multiply", 570}, {"n", 556}, {"nine", 500}, {"notequal", 549},
	{"ntilde", 556}, {"numbersign", 500}, {"o", 500}, {"oacute", 500},
	{"ocircumflex", 500}, {"odieresis", 500}, {"oe", 722}, {"ogonek", 333},
	{"ograve", 500}, {"one", 500}, {"onehalf", 750}, {"onequarter", 750},
	{"onesuperior", 300}, {"ordfeminine", 266}, {"ordmasculine", 300}, {"oslash", 500},
	{"otilde", 500}, {"p", 500}, {"paragraph", 500}, {"parenleft", 333},
	{"parenright", 333}, {"partialdiff", 494}, {"percent", 833}, {"period", 250},
	{"periodcentered", 250}, {"perthousand", 1000}, {"pi", 549}, {"plus", 570},
	{"plusminus", 549}, {"product", 823}, {"q", 500}, {"question", 500},
	{"questiondown", 500}, {"quotedbl", 555}, {"quotedblbase", 500}, {"quotedblleft", 500},
	{"quotedblright", 500}, {"quoteleft", 333}, {"quoteright", 333}, {"quotesinglbase", 333},
	{"quotesingle", 278}, {"r", 389}, {"radical", 549}, {"registered", 747},
	{"ring", 333}, {"s", 389}, {"scaron", 389}, {"section", 500},
	{"semicolon", 333}, {"seven", 500}, {"six", 500}, {"slash", 278},
	{"space", 250}, {"sterling", 500}, {"summation", 713}, {"t", 278},
	{"thorn", 500}, {"three", 500}, {"threequarters", 750}, {"threesuperior", 300},
	{"tilde", 333}, {"trademark", 1000}, {"two", 500}, {"twosuperior", 300},
	{"u", 556}, {"uacute", 556}, {"ucircumflex", 556}, {"udieresis", 556},
	{"ugrave", 556}, {"underscore", 500}, {"v", 444}, {"w", 667},
	{"x", 500}, {"y", 444}, {"yacute", 444}, {"ydieresis", 444},
	{"yen", 500}, {"z", 389}, {"zcaron", 389}, {"zero", 500},
}

@(private="file")
_STD14_SYMBOL := [?]Std14_Width{
	{"Alpha", 722}, {"Beta", 667}, {"Chi", 722}, {"Delta", 612},
	{"Epsilon", 611}, {"Eta", 722}, {"Gamma", 603}, {"Iota", 333},
	{"Kappa", 722}, {"Lambda", 686}, {"Mu", 889}, {"Nu", 722},
	{"Omega", 768}, {"Omicron", 722}, {"Phi", 763}, {"Pi", 768},
	{"Psi", 795}, {"Rho", 556}, {"Sigma", 592}, {"Tau", 611},
	{"Theta", 741}, {"Upsilon", 690}, {"Xi", 645}, {"Zeta", 611},
	{"alpha", 631}, {"ampersand", 778}, {"approxequal", 549}, {"asteriskmath", 500},
	{"beta", 549}, {"bullet", 460}, {"chi", 549}, {"colon", 278},
	{"comma", 250}, {"congruent", 549}, {"degree", 400}, {"delta", 494},
	{"divide", 549}, {"eight", 500}, {"ellipsis", 1000}, {"epsilon", 439},
	{"equal", 549}, {"equivalence", 549}, {"eta", 603}, {"exclam", 333},
	{"existential", 549}, {"five", 500}, {"florin", 500}, {"four", 500},
	{"fraction", 167}, {"gamma", 411}, {"greater", 549}, {"greaterequal", 549},
	{"infinity", 713}, {"integral", 274}, {"iota", 329}, {"kappa", 549},
	{"lambda", 549}, {"less", 549}, {"lessequal", 549}, {"minus", 549},
	{"mu", 576}, {"multiply", 549}, {"nine", 500}, {"notequal", 549},
	{"nu", 521}, {"numbersign", 500}, {"omega", 686}, {"omega1", 713},
	{"omicron", 549}, {"one", 500}, {"parenleft", 333}, {"parenright", 333},
	{"partialdiff", 494}, {"percent", 833}, {"period", 250}, {"phi", 521},
	{"phi1", 603}, {"pi", 549}, {"plus", 549}, {"plusminus", 549},
	{"proportional", 713}, {"psi", 686}, {"question", 444}, {"radical", 549},
	{"rho", 549}, {"second", 411}, {"semicolon", 278}, {"seven", 500},
	{"sigma", 603}, {"sigma1", 439}, {"six", 500}, {"slash", 278},
	{"space", 250}, {"suchthat", 439}, {"summation", 713}, {"tau", 439},
	{"theta", 521}, {"theta1", 631}, {"three", 500}, {"two", 500},
	{"universal", 713}, {"upsilon", 576}, {"xi", 493}, {"zero", 500},
	{"zeta", 494},
}

@(private="file")
_STD14_ZAPF := [?]Std14_Width{
	{"a1", 974}, {"a10", 692}, {"a100", 668}, {"a101", 732},
	{"a102", 544}, {"a103", 544}, {"a104", 910}, {"a105", 911},
	{"a106", 667}, {"a107", 760}, {"a108", 760}, {"a109", 626},
	{"a11", 960}, {"a110", 694}, {"a111", 595}, {"a112", 776},
	{"a117", 690}, {"a118", 791}, {"a119", 790}, {"a12", 939},
	{"a120", 788}, {"a121", 788}, {"a122", 788}, {"a123", 788},
	{"a124", 788}, {"a125", 788}, {"a126", 788}, {"a127", 788},
	{"a128", 788}, {"a129", 788}, {"a13", 549}, {"a130", 788},
	{"a131", 788}, {"a132", 788}, {"a133", 788}, {"a134", 788},
	{"a135", 788}, {"a136", 788}, {"a137", 788}, {"a138", 788},
	{"a139", 788}, {"a14", 855}, {"a140", 788}, {"a141", 788},
	{"a142", 788}, {"a143", 788}, {"a144", 788}, {"a145", 788},
	{"a146", 788}, {"a147", 788}, {"a148", 788}, {"a149", 788},
	{"a15", 911}, {"a150", 788}, {"a151", 788}, {"a152", 788},
	{"a153", 788}, {"a154", 788}, {"a155", 788}, {"a156", 788},
	{"a157", 788}, {"a158", 788}, {"a159", 788}, {"a16", 933},
	{"a160", 894}, {"a161", 838}, {"a162", 924}, {"a163", 1016},
	{"a164", 458}, {"a165", 924}, {"a166", 918}, {"a167", 927},
	{"a168", 928}, {"a169", 928}, {"a17", 945}, {"a170", 834},
	{"a171", 873}, {"a172", 828}, {"a173", 924}, {"a174", 917},
	{"a175", 930}, {"a176", 931}, {"a177", 463}, {"a178", 883},
	{"a179", 836}, {"a18", 974}, {"a180", 867}, {"a181", 696},
	{"a182", 874}, {"a183", 760}, {"a184", 946}, {"a185", 865},
	{"a186", 967}, {"a187", 831}, {"a188", 873}, {"a189", 927},
	{"a19", 755}, {"a190", 970}, {"a191", 918}, {"a192", 748},
	{"a193", 836}, {"a194", 771}, {"a195", 888}, {"a196", 748},
	{"a197", 771}, {"a198", 888}, {"a199", 867}, {"a2", 961},
	{"a20", 846}, {"a200", 696}, {"a201", 874}, {"a202", 974},
	{"a203", 762}, {"a204", 759}, {"a21", 762}, {"a22", 761},
	{"a23", 571}, {"a24", 677}, {"a25", 763}, {"a26", 760},
	{"a27", 759}, {"a28", 754}, {"a29", 786}, {"a3", 980},
	{"a30", 788}, {"a31", 788}, {"a32", 790}, {"a33", 793},
	{"a34", 794}, {"a35", 816}, {"a36", 823}, {"a37", 789},
	{"a38", 841}, {"a39", 823}, {"a4", 719}, {"a40", 833},
	{"a41", 816}, {"a42", 831}, {"a43", 923}, {"a44", 744},
	{"a45", 723}, {"a46", 749}, {"a47", 790}, {"a48", 792},
	{"a49", 695}, {"a5", 789}, {"a50", 776}, {"a51", 768},
	{"a52", 792}, {"a53", 759}, {"a54", 707}, {"a55", 708},
	{"a56", 682}, {"a57", 701}, {"a58", 826}, {"a59", 815},
	{"a6", 494}, {"a60", 789}, {"a61", 789}, {"a62", 707},
	{"a63", 687}, {"a64", 696}, {"a65", 689}, {"a66", 786},
	{"a67", 787}, {"a68", 713}, {"a69", 791}, {"a7", 552},
	{"a70", 785}, {"a71", 791}, {"a72", 873}, {"a73", 761},
	{"a74", 762}, {"a75", 759}, {"a76", 892}, {"a77", 892},
	{"a78", 788}, {"a79", 784}, {"a8", 537}, {"a81", 438},
	{"a82", 138}, {"a83", 277}, {"a84", 415}, {"a9", 577},
	{"a97", 392}, {"a98", 392}, {"a99", 668}, {"space", 278},
}
