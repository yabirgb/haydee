package haydee_font

// Predefined PDF CJK CMaps (ISO 32000-1 §9.7.5.2) in pure Odin:
// - Identity-H / Identity-V
// - UniJIS-UCS2-H/V (+ HW, UTF16)
// - UniGB-UCS2-H/V (+ UTF16)
// - UniCNS-UCS2-H/V (+ UTF16)
// - UniKS-UCS2-H/V (+ UTF16)
// - 90ms-RKSJ-H/V (+ 90msp-RKSJ-H/V, 83pv-RKSJ-H)
// - EUC-H/V
// - GBK-EUC-H/V
// - B5pc-H/V (+ ETen-B5-H/V)
// - KSCms-UHC-H/V (+ KSCms-UHC-HW-H/V, KSC-EUC-H/V)

CJK_CMap_Kind :: enum u8 {
	None = 0,
	Identity,
	UniJIS_UCS2,
	UniGB_UCS2,
	UniCNS_UCS2,
	UniKS_UCS2,
	RKSJ_90ms,
	EUC_JP,
	GBK_EUC,
	B5pc,
	KSCms_UHC,
}

CJK_Collection :: enum u8 {
	Identity = 0,
	Japan1,
	GB1,
	CNS1,
	Korea1,
}

CJK_CMap_Info :: struct {
	name:         string,
	kind:         CJK_CMap_Kind,
	collection:   CJK_Collection,
	wmode:        CMap_Writing_Mode,
	is_utf16:     bool,
	is_halfwidth: bool,
}

@(require_results)
cjk_cmap_lookup_info :: proc "contextless" (name: string) -> (info: CJK_CMap_Info, ok: bool) {
	switch name {
	case "Identity-H":
		return CJK_CMap_Info{"Identity-H", .Identity, .Identity, .Horizontal, false, false}, true
	case "Identity-V":
		return CJK_CMap_Info{"Identity-V", .Identity, .Identity, .Vertical, false, false}, true

	case "UniJIS-UCS2-H":
		return CJK_CMap_Info{"UniJIS-UCS2-H", .UniJIS_UCS2, .Japan1, .Horizontal, false, false}, true
	case "UniJIS-UCS2-V":
		return CJK_CMap_Info{"UniJIS-UCS2-V", .UniJIS_UCS2, .Japan1, .Vertical, false, false}, true
	case "UniJIS-UCS2-HW-H":
		return CJK_CMap_Info{"UniJIS-UCS2-HW-H", .UniJIS_UCS2, .Japan1, .Horizontal, false, true}, true
	case "UniJIS-UCS2-HW-V":
		return CJK_CMap_Info{"UniJIS-UCS2-HW-V", .UniJIS_UCS2, .Japan1, .Vertical, false, true}, true
	case "UniJIS-UTF16-H":
		return CJK_CMap_Info{"UniJIS-UTF16-H", .UniJIS_UCS2, .Japan1, .Horizontal, true, false}, true
	case "UniJIS-UTF16-V":
		return CJK_CMap_Info{"UniJIS-UTF16-V", .UniJIS_UCS2, .Japan1, .Vertical, true, false}, true

	case "UniGB-UCS2-H":
		return CJK_CMap_Info{"UniGB-UCS2-H", .UniGB_UCS2, .GB1, .Horizontal, false, false}, true
	case "UniGB-UCS2-V":
		return CJK_CMap_Info{"UniGB-UCS2-V", .UniGB_UCS2, .GB1, .Vertical, false, false}, true
	case "UniGB-UTF16-H":
		return CJK_CMap_Info{"UniGB-UTF16-H", .UniGB_UCS2, .GB1, .Horizontal, true, false}, true
	case "UniGB-UTF16-V":
		return CJK_CMap_Info{"UniGB-UTF16-V", .UniGB_UCS2, .GB1, .Vertical, true, false}, true

	case "UniCNS-UCS2-H":
		return CJK_CMap_Info{"UniCNS-UCS2-H", .UniCNS_UCS2, .CNS1, .Horizontal, false, false}, true
	case "UniCNS-UCS2-V":
		return CJK_CMap_Info{"UniCNS-UCS2-V", .UniCNS_UCS2, .CNS1, .Vertical, false, false}, true
	case "UniCNS-UTF16-H":
		return CJK_CMap_Info{"UniCNS-UTF16-H", .UniCNS_UCS2, .CNS1, .Horizontal, true, false}, true
	case "UniCNS-UTF16-V":
		return CJK_CMap_Info{"UniCNS-UTF16-V", .UniCNS_UCS2, .CNS1, .Vertical, true, false}, true

	case "UniKS-UCS2-H":
		return CJK_CMap_Info{"UniKS-UCS2-H", .UniKS_UCS2, .Korea1, .Horizontal, false, false}, true
	case "UniKS-UCS2-V":
		return CJK_CMap_Info{"UniKS-UCS2-V", .UniKS_UCS2, .Korea1, .Vertical, false, false}, true
	case "UniKS-UTF16-H":
		return CJK_CMap_Info{"UniKS-UTF16-H", .UniKS_UCS2, .Korea1, .Horizontal, true, false}, true
	case "UniKS-UTF16-V":
		return CJK_CMap_Info{"UniKS-UTF16-V", .UniKS_UCS2, .Korea1, .Vertical, true, false}, true

	case "90ms-RKSJ-H":
		return CJK_CMap_Info{"90ms-RKSJ-H", .RKSJ_90ms, .Japan1, .Horizontal, false, false}, true
	case "90msp-RKSJ-H":
		return CJK_CMap_Info{"90msp-RKSJ-H", .RKSJ_90ms, .Japan1, .Horizontal, false, false}, true
	case "83pv-RKSJ-H":
		return CJK_CMap_Info{"83pv-RKSJ-H", .RKSJ_90ms, .Japan1, .Horizontal, false, false}, true
	case "90ms-RKSJ-V":
		return CJK_CMap_Info{"90ms-RKSJ-V", .RKSJ_90ms, .Japan1, .Vertical, false, false}, true
	case "90msp-RKSJ-V":
		return CJK_CMap_Info{"90msp-RKSJ-V", .RKSJ_90ms, .Japan1, .Vertical, false, false}, true

	case "EUC-H":
		return CJK_CMap_Info{"EUC-H", .EUC_JP, .Japan1, .Horizontal, false, false}, true
	case "EUC-V":
		return CJK_CMap_Info{"EUC-V", .EUC_JP, .Japan1, .Vertical, false, false}, true

	case "GBK-EUC-H":
		return CJK_CMap_Info{"GBK-EUC-H", .GBK_EUC, .GB1, .Horizontal, false, false}, true
	case "GBK-EUC-V":
		return CJK_CMap_Info{"GBK-EUC-V", .GBK_EUC, .GB1, .Vertical, false, false}, true

	case "B5pc-H":
		return CJK_CMap_Info{"B5pc-H", .B5pc, .CNS1, .Horizontal, false, false}, true
	case "ETen-B5-H":
		return CJK_CMap_Info{"ETen-B5-H", .B5pc, .CNS1, .Horizontal, false, false}, true
	case "B5pc-V":
		return CJK_CMap_Info{"B5pc-V", .B5pc, .CNS1, .Vertical, false, false}, true
	case "ETen-B5-V":
		return CJK_CMap_Info{"ETen-B5-V", .B5pc, .CNS1, .Vertical, false, false}, true

	case "KSCms-UHC-H":
		return CJK_CMap_Info{"KSCms-UHC-H", .KSCms_UHC, .Korea1, .Horizontal, false, false}, true
	case "KSC-EUC-H":
		return CJK_CMap_Info{"KSC-EUC-H", .KSCms_UHC, .Korea1, .Horizontal, false, false}, true
	case "KSCms-UHC-V":
		return CJK_CMap_Info{"KSCms-UHC-V", .KSCms_UHC, .Korea1, .Vertical, false, false}, true
	case "KSC-EUC-V":
		return CJK_CMap_Info{"KSC-EUC-V", .KSCms_UHC, .Korea1, .Vertical, false, false}, true
	case "KSCms-UHC-HW-H":
		return CJK_CMap_Info{"KSCms-UHC-HW-H", .KSCms_UHC, .Korea1, .Horizontal, false, true}, true
	case "KSCms-UHC-HW-V":
		return CJK_CMap_Info{"KSCms-UHC-HW-V", .KSCms_UHC, .Korea1, .Vertical, false, true}, true
	}
	return {}, false
}

@(require_results)
cjk_cmap_is_predefined :: proc "contextless" (name: string) -> bool {
	_, ok := cjk_cmap_lookup_info(name)
	return ok
}

@(private="package")
_add_cjk_cid_table :: proc(cm: ^CMap_Table, entries: []_CJK_CID_Range) -> Font_Error {
	for e in entries {
		_cmap_add_cid_range(cm, u64(e.lo), u64(e.hi), 2, u32(e.cid)) or_return
	}
	return .None
}

// Populates `cm` with spec-exact codespaces, writing mode, and baseline + full 2-byte CID tables
// for a predefined PDF CJK CMap name.
cjk_cmap_build :: proc(cm: ^CMap_Table, name: string, allocator := context.allocator) -> (info: CJK_CMap_Info, err: Font_Error) {
	return _cjk_cmap_populate(cm, name, init_empty = true, build_indices = true, allocator = allocator)
}

@(private="package")
_cjk_cmap_populate :: proc(
	cm: ^CMap_Table,
	name: string,
	init_empty := true,
	build_indices := true,
	allocator := context.allocator,
) -> (info: CJK_CMap_Info, err: Font_Error) {
	if cm == nil {
		return {}, .Invalid_Argument
	}
	ok: bool
	info, ok = cjk_cmap_lookup_info(name)
	if !ok {
		return {}, .Unsupported_Format
	}

	if info.kind == .Identity {
		if init_empty {
			cmap_init_identity(cm, vertical = info.wmode == .Vertical, allocator = allocator) or_return
			return info, .None
		}
		cm.wmode = info.wmode
		cm.is_identity = true
		_cmap_add_codespace(cm, {0x00, 0x00}, {0xFF, 0xFF}) or_return
		if build_indices {
			_cmap_build_indices(cm)
		}
		return info, .None
	}

	if init_empty {
		_cmap_init_empty(cm, info.name, info.wmode, is_identity = false, arena_cap = 16 * 1024, allocator = allocator) or_return
	} else {
		if len(cm.name) == 0 {
			cm.name = info.name
		}
		cm.wmode = info.wmode
	}
	defer if err != .None && init_empty {
		cmap_destroy(cm)
	}

	switch info.kind {
	case .None, .Identity:
		unreachable()

	case .UniJIS_UCS2, .UniGB_UCS2, .UniCNS_UCS2, .UniKS_UCS2:
		if info.is_utf16 {
			_cmap_add_codespace(cm, {0x00, 0x00}, {0xD7, 0xFF}) or_return
			_cmap_add_codespace(cm, {0xE0, 0x00}, {0xFF, 0xFF}) or_return
			_cmap_add_codespace(cm, {0xD8, 0x00, 0xDC, 0x00}, {0xDB, 0xFF, 0xDF, 0xFF}) or_return
		} else {
			_cmap_add_codespace(cm, {0x00, 0x00}, {0xFF, 0xFF}) or_return
		}
		// BMP UCS-2 identity Unicode table (non-surrogate halves)
		_cmap_add_bf_range_base(cm, 0x0000, 0xD7FF, 2, 0x0000) or_return
		_cmap_add_bf_range_base(cm, 0xE000, 0xFFFF, 2, 0xE000) or_return

		// Adobe CJK Collection ASCII -> CID baseline
		if info.kind == .UniJIS_UCS2 && !info.is_halfwidth {
			// In proportional UniJIS-UCS2-H/V: 0x0020 -> CID 1 (space), 0x0021..0x007E -> CID 232..325
			_cmap_add_cid_range(cm, 0x0020, 0x0020, 2, 1) or_return
			_cmap_add_cid_range(cm, 0x0021, 0x007E, 2, 232) or_return
			_cmap_add_cid_range(cm, 0x3000, 0x3000, 2, 633) or_return
		} else {
			// Half-width / GB1 / CNS1 / Korea1: ASCII 0x20..0x7E -> CID 1..95
			_cmap_add_cid_range(cm, 0x0020, 0x007E, 2, 1) or_return
		}

	case .RKSJ_90ms:
		// Shift-JIS / CP932 codespaces (rectangular byte boxes excluding 0x7F trail)
		_cmap_add_codespace(cm, {0x00}, {0x80}) or_return
		_cmap_add_codespace(cm, {0xA0}, {0xDF}) or_return
		_cmap_add_codespace(cm, {0xFD}, {0xFF}) or_return
		_cmap_add_codespace(cm, {0x81, 0x40}, {0x9F, 0x7E}) or_return
		_cmap_add_codespace(cm, {0x81, 0x80}, {0x9F, 0xFC}) or_return
		_cmap_add_codespace(cm, {0xE0, 0x40}, {0xFC, 0x7E}) or_return
		_cmap_add_codespace(cm, {0xE0, 0x80}, {0xFC, 0xFC}) or_return
		_cmap_add_cid_range(cm, 0x20, 0x7E, 1, 1) or_return
		_cmap_add_cid_range(cm, 0xA1, 0xDF, 1, 326) or_return
		if info.name == "83pv-RKSJ-H" {
			_add_cjk_cid_table(cm, CJK_83PV_RKSJ_H_RANGES[:]) or_return
		} else {
			_add_cjk_cid_table(cm, CJK_90MS_RKSJ_H_RANGES[:]) or_return
			if info.wmode == .Vertical {
				_add_cjk_cid_table(cm, CJK_90MS_RKSJ_V_OVERRIDES[:]) or_return
			}
		}

	case .EUC_JP:
		// EUC-JP: ASCII (1 byte), SS2 halfwidth kana 0x8E (2 bytes), JIS X 0208 (2 bytes), SS3 0x8F (3 bytes)
		_cmap_add_codespace(cm, {0x00}, {0x80}) or_return
		_cmap_add_codespace(cm, {0x8E, 0xA0}, {0x8E, 0xDF}) or_return
		_cmap_add_codespace(cm, {0xA1, 0xA1}, {0xFE, 0xFE}) or_return
		_cmap_add_codespace(cm, {0x8F, 0xA1, 0xA1}, {0x8F, 0xFE, 0xFE}) or_return
		_cmap_add_cid_range(cm, 0x20, 0x7E, 1, 1) or_return
		_add_cjk_cid_table(cm, CJK_EUC_H_RANGES[:]) or_return
		if info.wmode == .Vertical {
			_add_cjk_cid_table(cm, CJK_EUC_V_OVERRIDES[:]) or_return
		}

	case .GBK_EUC:
		// GBK / CP936
		_cmap_add_codespace(cm, {0x00}, {0x80}) or_return
		_cmap_add_codespace(cm, {0x81, 0x40}, {0xFE, 0x7E}) or_return
		_cmap_add_codespace(cm, {0x81, 0x80}, {0xFE, 0xFE}) or_return
		_cmap_add_cid_range(cm, 0x20, 0x7E, 1, 1) or_return
		_add_cjk_cid_table(cm, CJK_GBK_EUC_H_RANGES[:]) or_return
		if info.wmode == .Vertical {
			_add_cjk_cid_table(cm, CJK_GBK_EUC_V_OVERRIDES[:]) or_return
		}

	case .B5pc:
		// Big5 / ETen-B5
		_cmap_add_codespace(cm, {0x00}, {0x80}) or_return
		_cmap_add_codespace(cm, {0xA1, 0x40}, {0xFE, 0x7E}) or_return
		_cmap_add_codespace(cm, {0xA1, 0xA1}, {0xFE, 0xFE}) or_return
		_cmap_add_cid_range(cm, 0x20, 0x7E, 1, 1) or_return
		if info.name == "ETen-B5-H" || info.name == "ETen-B5-V" {
			_add_cjk_cid_table(cm, CJK_ETEN_B5_H_RANGES[:]) or_return
			if info.wmode == .Vertical {
				_add_cjk_cid_table(cm, CJK_ETEN_B5_V_OVERRIDES[:]) or_return
			}
		} else {
			_add_cjk_cid_table(cm, CJK_B5PC_H_RANGES[:]) or_return
			if info.wmode == .Vertical {
				_add_cjk_cid_table(cm, CJK_B5PC_V_OVERRIDES[:]) or_return
			}
		}

	case .KSCms_UHC:
		// CP949 / Unified Hangul Code + KSC-EUC (KS X 1001)
		_cmap_add_codespace(cm, {0x00}, {0x80}) or_return
		_cmap_add_codespace(cm, {0x81, 0x41}, {0xFE, 0x5A}) or_return
		_cmap_add_codespace(cm, {0x81, 0x61}, {0xFE, 0x7A}) or_return
		_cmap_add_codespace(cm, {0x81, 0x81}, {0xFE, 0xFE}) or_return
		_cmap_add_cid_range(cm, 0x20, 0x7E, 1, 1) or_return
		if info.name == "KSC-EUC-H" || info.name == "KSC-EUC-V" {
			_add_cjk_cid_table(cm, CJK_KSC_EUC_H_RANGES[:]) or_return
			if info.wmode == .Vertical {
				_add_cjk_cid_table(cm, CJK_KSC_EUC_V_OVERRIDES[:]) or_return
			}
		} else {
			_add_cjk_cid_table(cm, CJK_KSCMS_UHC_H_RANGES[:]) or_return
			if info.wmode == .Vertical {
				_add_cjk_cid_table(cm, CJK_KSCMS_UHC_V_OVERRIDES[:]) or_return
			}
		}
	}

	if build_indices {
		_cmap_build_indices(cm)
	}
	return info, .None
}

// Decodes a single character code byte sequence from a predefined CJK CMap encoding to a Unicode rune.
// Handles UCS-2/UTF-16BE directly, ASCII, JIS X 0201 halfwidth kana, JIS X 0208 symbols/kana/Greek/ASCII
// (shared across Shift-JIS and EUC-JP), and fullwidth ASCII/ideographic space in GBK/Big5/UHC.
@(require_results)
cjk_code_to_rune :: proc "contextless" (kind: CJK_CMap_Kind, code: []u8, is_utf16 := false) -> (r: rune, ok: bool) {
	if len(code) == 0 {
		return 0, false
	}

	switch kind {
	case .None:
		return 0, false

	case .Identity:
		if len(code) == 2 {
			u := (u32(code[0]) << 8) | u32(code[1])
			if u != 0 && !(u >= 0xD800 && u <= 0xDFFF) {
				return rune(u), true
			}
		}
		return 0, false

	case .UniJIS_UCS2, .UniGB_UCS2, .UniCNS_UCS2, .UniKS_UCS2:
		if len(code) == 2 {
			u := (u32(code[0]) << 8) | u32(code[1])
			if !(u >= 0xD800 && u <= 0xDFFF) {
				return rune(u), true
			}
			return 0, false
		}
		if is_utf16 && len(code) == 4 {
			hi := (u32(code[0]) << 8) | u32(code[1])
			lo := (u32(code[2]) << 8) | u32(code[3])
			if hi >= 0xD800 && hi <= 0xDBFF && lo >= 0xDC00 && lo <= 0xDFFF {
				cp := 0x10000 + (((hi - 0xD800) << 10) | (lo - 0xDC00))
				return rune(cp), true
			}
		}
		return 0, false

	case .RKSJ_90ms:
		if len(code) == 1 {
			b := code[0]
			if b <= 0x7F {
				return rune(b), true
			}
			if b >= 0xA1 && b <= 0xDF {
				return rune(0xFF61 + u32(b - 0xA1)), true
			}
			return 0, false
		}
		if len(code) == 2 {
			b0 := code[0]
			b1 := code[1]
			s1: u32
			if b0 >= 0x81 && b0 <= 0x9F {
				s1 = u32(b0 - 0x81)
			} else if b0 >= 0xE0 && b0 <= 0xEF {
				s1 = u32(b0 - 0xC1)
			} else {
				return 0, false
			}
			row_pair := s1 * 2 + 1
			ku, ten: u32
			if b1 >= 0x9F && b1 <= 0xFC {
				ku = row_pair + 1
				ten = u32(b1 - 0x9E)
			} else if b1 >= 0x40 && b1 <= 0x9E && b1 != 0x7F {
				ku = row_pair
				ten = u32(b1 - (0x3F if b1 < 0x7F else 0x40))
			} else {
				return 0, false
			}
			if jr, jok := _jis_ku_ten_to_rune(ku, ten); jok {
				return jr, true
			}
			return _lookup_cjk_unicode_table(CJK_U_CP932[:], (u16(b0) << 8) | u16(b1))
		}
		return 0, false

	case .EUC_JP:
		if len(code) == 1 {
			if code[0] <= 0x7F {
				return rune(code[0]), true
			}
			return 0, false
		}
		if len(code) == 2 {
			b0 := code[0]
			b1 := code[1]
			if b0 == 0x8E && b1 >= 0xA1 && b1 <= 0xDF {
				return rune(0xFF61 + u32(b1 - 0xA1)), true
			}
			if b0 >= 0xA1 && b0 <= 0xFE && b1 >= 0xA1 && b1 <= 0xFE {
				if jr, jok := _jis_ku_ten_to_rune(u32(b0 - 0xA0), u32(b1 - 0xA0)); jok {
					return jr, true
				}
				return _lookup_cjk_unicode_table(CJK_U_EUCJP[:], (u16(b0) << 8) | u16(b1))
			}
		}
		return 0, false

	case .GBK_EUC:
		if len(code) == 1 {
			if code[0] <= 0x7F {
				return rune(code[0]), true
			}
			if code[0] == 0x80 {
				return '€', true
			}
			return 0, false
		}
		if len(code) == 2 {
			b0 := code[0]
			b1 := code[1]
			if b0 == 0xA1 && b1 == 0xA1 {
				return '\u3000', true
			}
			if b0 == 0xA1 && b1 == 0xA2 {
				return '、', true
			}
			if b0 == 0xA1 && b1 == 0xA3 {
				return '。', true
			}
			if b0 == 0xA3 && b1 >= 0xA1 && b1 <= 0xFE {
				return rune(0xFF01 + u32(b1 - 0xA1)), true
			}
			return _lookup_cjk_unicode_table(CJK_U_GBK[:], (u16(b0) << 8) | u16(b1))
		}
		return 0, false

	case .B5pc:
		if len(code) == 1 {
			if code[0] <= 0x7F {
				return rune(code[0]), true
			}
			return 0, false
		}
		if len(code) == 2 {
			b0 := code[0]
			b1 := code[1]
			if b0 == 0xA1 && b1 == 0x40 {
				return '\u3000', true
			}
			if b0 == 0xA1 && b1 == 0x41 {
				return '，', true
			}
			if b0 == 0xA1 && b1 == 0x42 {
				return '、', true
			}
			if b0 == 0xA1 && b1 == 0x43 {
				return '。', true
			}
			return _lookup_cjk_unicode_table(CJK_U_BIG5[:], (u16(b0) << 8) | u16(b1))
		}
		return 0, false

	case .KSCms_UHC:
		if len(code) == 1 {
			if code[0] <= 0x7F {
				return rune(code[0]), true
			}
			return 0, false
		}
		if len(code) == 2 {
			b0 := code[0]
			b1 := code[1]
			if b0 == 0xA1 && b1 == 0xA1 {
				return '\u3000', true
			}
			if b0 == 0xA3 && b1 >= 0xA1 && b1 <= 0xFE {
				return rune(0xFF01 + u32(b1 - 0xA1)), true
			}
			return _lookup_cjk_unicode_table(CJK_U_CP949[:], (u16(b0) << 8) | u16(b1))
		}
		return 0, false
	}

	return 0, false
}

@(private="file", require_results)
_lookup_cjk_unicode_table :: proc "contextless" (tbl: []_CJK_Unicode_Range, code: u16) -> (r: rune, ok: bool) {
	lo := 0
	hi := len(tbl) - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		e := tbl[mid]
		if code < e.lo {
			hi = mid - 1
		} else if code > e.hi {
			lo = mid + 1
		} else {
			return rune(u32(e.uni) + u32(code - e.lo)), true
		}
	}
	return 0, false
}

@(private="file", require_results)
_jis_ku_ten_to_rune :: proc "contextless" (ku, ten: u32) -> (r: rune, ok: bool) {
	switch ku {
	case 1:
		switch ten {
		case 1:  return '\u3000', true
		case 2:  return '、', true
		case 3:  return '。', true
		case 4:  return '，', true
		case 5:  return '．', true
		case 6:  return '・', true
		case 7:  return '：', true
		case 8:  return '；', true
		case 9:  return '？', true
		case 10: return '！', true
		case 12: return '゜', true
		case 28: return 'ー', true // wait: ku 1 ten 28 is ー (`0x815B`: s1=0, b1=0x5B -> ten = 0x5B - 0x3F = 28!)
		case 29: return '―', true
		case 33: return '～', true
		case 42: return '（', true
		case 43: return '）', true
		case 54: return '「', true
		case 55: return '」', true
		case 56: return '『', true
		case 57: return '』', true
		case 58: return '【', true
		case 59: return '】', true
		}
	case 3:
		// Fullwidth ASCII in JIS X 0208 row 3
		if ten >= 16 && ten <= 25 {
			return rune('０' + (ten - 16)), true
		}
		if ten >= 33 && ten <= 58 {
			return rune('Ａ' + (ten - 33)), true
		}
		if ten >= 65 && ten <= 90 {
			return rune('ａ' + (ten - 65)), true
		}
	case 4:
		// Hiragana (U+3041..U+3093)
		if ten >= 1 && ten <= 83 {
			return rune(0x3041 + (ten - 1)), true
		}
	case 5:
		// Katakana (U+30A1..U+30F6)
		if ten >= 1 && ten <= 86 {
			return rune(0x30A1 + (ten - 1)), true
		}
	case 6:
		// Greek uppercase Α..Ω (skipping unused 0x3A2 slot)
		if ten >= 1 && ten <= 17 {
			return rune(0x0391 + (ten - 1)), true
		}
		if ten >= 18 && ten <= 24 {
			return rune(0x03A3 + (ten - 18)), true
		}
	}
	return 0, false
}
