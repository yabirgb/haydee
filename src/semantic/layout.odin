package haydee_semantic

import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

@(private)
Norm_Span :: struct {
	orig_idx:      int,
	text:          string,
	x0, y0:        f64, // top-down coordinates: y0 is top, y1 is bottom
	x1, y1:        f64,
	font_size:     f64,
	baseline_y:    f64, // top-down baseline (larger y is lower on page)
	is_bold:       bool,
	is_italic:     bool,
	is_monospaced: bool,
	mcid:          i64,
	consumed:      bool,
	suppressed_hf: bool,
}

@(private)
Norm_Rule :: struct {
	x0, y0, x1, y1: f64,
	is_horiz:       bool,
	is_vert:        bool,
}

@(private)
Visual_Line :: struct {
	spans:     [dynamic]int, // indices into Norm_Span slice
	x0, y0:    f64,
	x1, y1:    f64,
	font_size: f64,
	baseline:  f64,
	is_bold:   bool,
	is_mono:   bool,
	text:      string,
	runs:      []Inline_Run,
}

// reconstruct_document produces a structured Semantic_Document either from `Struct_Tree` (when present)
// or via deterministic spatial reconstruction (XY-Cut, grid/aligned tables, headings, lists, sub/sup, H/F suppression).
reconstruct_document :: proc(
	pages: []Page_Input,
	struct_tree: ^Struct_Tree = nil,
	allocator := context.allocator,
) -> (doc: Semantic_Document, err: Error) {
	if struct_tree != nil && struct_tree.present && len(struct_tree.elements) > 0 {
		return reconstruct_from_struct_tree(pages, struct_tree, allocator)
	}
	return reconstruct_spatial(pages, allocator)
}

@(private)
normalize_page_spans :: proc(p: Page_Input, allocator := context.allocator) -> []Norm_Span {
	res := make([]Norm_Span, len(p.spans), allocator)
	for s, idx in p.spans {
		r := rect_normalize(s.bbox)
		y0, y1, base_y := r.y0, r.y1, s.baseline_y
		if !p.coords_top_down {
			y0 = p.height - r.y1
			y1 = p.height - r.y0
			base_y = p.height - s.baseline_y
		}
		if base_y == 0 && y1 > y0 {
			base_y = y1 - 0.15 * (y1 - y0)
		}
		fsize := s.font_size
		if fsize <= 0 {
			fsize = max(1.0, y1 - y0)
		}
		res[idx] = Norm_Span{
			orig_idx      = idx,
			text          = s.text,
			x0            = r.x0,
			y0            = y0,
			x1            = r.x1,
			y1            = y1,
			font_size     = fsize,
			baseline_y    = base_y,
			is_bold       = s.is_bold,
			is_italic     = s.is_italic,
			is_monospaced = s.is_monospaced,
			mcid          = s.mcid,
		}
	}
	return res
}

@(private)
normalize_page_rules :: proc(p: Page_Input, allocator := context.allocator) -> []Norm_Rule {
	res := make([dynamic]Norm_Rule, 0, len(p.rules), allocator)
	for r in p.rules {
		x0 := min(r.x0, r.x1)
		x1 := max(r.x0, r.x1)
		y0_raw := min(r.y0, r.y1)
		y1_raw := max(r.y0, r.y1)
		y0, y1 := y0_raw, y1_raw
		if !p.coords_top_down {
			y0 = p.height - y1_raw
			y1 = p.height - y0_raw
		}
		dx := x1 - x0
		dy := y1 - y0
		tol := max(2.5, r.thickness * 1.5)
		is_h := dy <= tol && dx >= 12.0
		is_v := dx <= tol && dy >= 10.0
		if is_h || is_v {
			append(&res, Norm_Rule{x0 = x0, y0 = y0, x1 = x1, y1 = y1, is_horiz = is_h, is_vert = is_v})
		}
	}
	out := res[:]
	if len(out) == 0 {
		delete(res)
		return nil
	}
	return out
}

@(private)
normalize_hf_key :: proc(s: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_space(s)
	if len(trimmed) == 0 {
		return ""
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	prev_space := false
	for r in trimmed {
		if r >= '0' && r <= '9' {
			strings.write_byte(&sb, '#')
			prev_space = false
		} else if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			if !prev_space {
				strings.write_byte(&sb, ' ')
				prev_space = true
			}
		} else {
			strings.write_rune(&sb, r)
			prev_space = false
		}
	}
	return strings.to_string(sb)
}

@(private)
suppress_repeating_headers_footers :: proc(pages: []Page_Input, all_norm: [][]Norm_Span) -> int {
	if len(pages) < 2 {
		return 0
	}
	HF_Candidate :: struct {
		page_idx:  int,
		span_idxs: [dynamic]int,
		key:       string,
		y_norm:    f64,
		is_top:    bool,
	}

	cands := make([dynamic]HF_Candidate, 0, 16, context.temp_allocator)
	defer {
		for &c in cands {
			delete(c.span_idxs)
			if len(c.key) > 0 { delete(c.key, context.temp_allocator) }
		}
		delete(cands)
	}

	for p, pi in pages {
		if p.height <= 0 { continue }
		spans := all_norm[pi]
		top_limit := p.height * 0.12
		bot_limit := p.height * 0.88

		// Collect top band and bottom band lines separately
		for is_top in ([2]bool{true, false}) {
			band_idxs := make([dynamic]int, 0, 8, context.temp_allocator)
			defer delete(band_idxs)
			for s, si in spans {
				if is_top && s.y1 <= top_limit {
					append(&band_idxs, si)
				} else if !is_top && s.y0 >= bot_limit {
					append(&band_idxs, si)
				}
			}
			if len(band_idxs) == 0 { continue }
			// Group by similar Y and build normalized key
			slice.sort_by(band_idxs[:], proc(a, b: int) -> bool { return a < b })
			// Sort by x0 within band
			sb: strings.Builder
			strings.builder_init(&sb, context.temp_allocator)
			// Sort band_idxs by y0 then x0
			for i := 0; i < len(band_idxs); i += 1 {
				for j := i + 1; j < len(band_idxs); j += 1 {
					sa := spans[band_idxs[i]]
					sb_s := spans[band_idxs[j]]
					if sb_s.x0 < sa.x0 {
						band_idxs[i], band_idxs[j] = band_idxs[j], band_idxs[i]
					}
				}
			}
			y_sum := 0.0
			for si, k in band_idxs {
				if k > 0 { strings.write_byte(&sb, ' ') }
				strings.write_string(&sb, spans[si].text)
				y_sum += (spans[si].y0 + spans[si].y1) * 0.5
			}
			raw_str := strings.to_string(sb)
			norm_k := normalize_hf_key(raw_str, context.temp_allocator)
			strings.builder_destroy(&sb)
			if len(norm_k) == 0 { continue }

			cand_list := make([dynamic]int, len(band_idxs), context.temp_allocator)
			copy(cand_list[:], band_idxs[:])
			append(&cands, HF_Candidate{
				page_idx  = pi,
				span_idxs = cand_list,
				key       = norm_k,
				y_norm    = (y_sum / f64(len(band_idxs))) / p.height,
				is_top    = is_top,
			})
		}
	}

	min_pages := max(2, (len(pages) + 1) / 2)
	if len(pages) == 2 { min_pages = 2 }

	suppressed := 0
	for i := 0; i < len(cands); i += 1 {
		ci := &cands[i]
		match_pages := 1
		for j := 0; j < len(cands); j += 1 {
			if i == j || cands[j].page_idx == ci.page_idx { continue }
			if cands[j].is_top == ci.is_top && cands[j].key == ci.key && abs(cands[j].y_norm - ci.y_norm) <= 0.05 {
				match_pages += 1
			}
		}
		if match_pages >= min_pages {
			for si in ci.span_idxs {
				if !all_norm[ci.page_idx][si].suppressed_hf {
					all_norm[ci.page_idx][si].suppressed_hf = true
					suppressed += 1
				}
			}
		}
	}
	return suppressed
}

@(private)
compute_body_font_size :: proc(spans: []Norm_Span) -> f64 {
	// Char-weighted histogram mode in 0.5pt buckets
	Bucket :: struct {
		size:   f64,
		weight: int,
	}
	buckets := make([dynamic]Bucket, 0, 16, context.temp_allocator)
	defer delete(buckets)

	for s in spans {
		if s.suppressed_hf || len(strings.trim_space(s.text)) == 0 {
			continue
		}
		q := math.round(s.font_size * 2.0) * 0.5
		w := max(1, len(s.text))
		found := false
		for &b in buckets {
			if abs(b.size - q) < 0.01 {
				b.weight += w
				found = true
				break
			}
		}
		if !found {
			append(&buckets, Bucket{size = q, weight = w})
		}
	}
	best_sz := 12.0
	best_w := -1
	for b in buckets {
		if b.weight > best_w {
			best_w = b.weight
			best_sz = b.size
		}
	}
	return best_sz
}

@(private)
cluster_coords :: proc(vals: []f64, tol: f64, allocator := context.allocator) -> []f64 {
	if len(vals) == 0 {
		return nil
	}
	sorted := make([]f64, len(vals), context.temp_allocator)
	copy(sorted, vals)
	slice.sort(sorted)

	out := make([dynamic]f64, 0, len(sorted), allocator)
	sum := sorted[0]
	cnt := 1
	last := sorted[0]
	for i := 1; i < len(sorted); i += 1 {
		if sorted[i] - last <= tol {
			sum += sorted[i]
			cnt += 1
			last = sorted[i]
		} else {
			append(&out, sum / f64(cnt))
			sum = sorted[i]
			cnt = 1
			last = sorted[i]
		}
	}
	append(&out, sum / f64(cnt))
	res := out[:]
	if len(res) == 0 {
		delete(out)
		res = nil
	}
	return res
}

@(private)
extract_grid_tables :: proc(
	page_idx: i64,
	spans: []Norm_Span,
	rules: []Norm_Rule,
	blocks: ^[dynamic]Semantic_Block,
	allocator := context.allocator,
) {
	if len(rules) < 4 || len(spans) == 0 {
		return
	}
	// Partition rules into connected components (expanded by 6pt tolerance) so header/footer
	// decorative rules never merge with table grids, and multiple tables per page extract independently.
	n := len(rules)
	visited := make([]bool, n, context.temp_allocator)
	defer delete(visited, context.temp_allocator)
	queue := make([dynamic]int, 0, n, context.temp_allocator)
	defer delete(queue)

	rules_touch :: proc(a, b: Norm_Rule, tol: f64) -> bool {
		return !(a.x1 + tol < b.x0 || b.x1 + tol < a.x0 || a.y1 + tol < b.y0 || b.y1 + tol < a.y0)
	}

	for start := 0; start < n; start += 1 {
		if visited[start] { continue }
		clear(&queue)
		append(&queue, start)
		visited[start] = true

		comp := make([dynamic]Norm_Rule, 0, 8, context.temp_allocator)
		defer delete(comp)

		for qi := 0; qi < len(queue); qi += 1 {
			cur_i := queue[qi]
			cur_r := rules[cur_i]
			append(&comp, cur_r)
			for j := 0; j < n; j += 1 {
				if !visited[j] && rules_touch(cur_r, rules[j], 6.0) {
					visited[j] = true
					append(&queue, j)
				}
			}
		}

		extract_grid_component(page_idx, spans, comp[:], blocks, allocator)
	}
}

@(private)
extract_grid_component :: proc(
	page_idx: i64,
	spans: []Norm_Span,
	comp: []Norm_Rule,
	blocks: ^[dynamic]Semantic_Block,
	allocator := context.allocator,
) {
	h_ys := make([dynamic]f64, 0, len(comp), context.temp_allocator)
	v_xs := make([dynamic]f64, 0, len(comp), context.temp_allocator)
	defer {
		delete(h_ys)
		delete(v_xs)
	}
	for r in comp {
		if r.is_horiz {
			append(&h_ys, (r.y0 + r.y1) * 0.5)
		} else if r.is_vert {
			append(&v_xs, (r.x0 + r.x1) * 0.5)
		}
	}

	ys := cluster_coords(h_ys[:], 3.0, context.temp_allocator)
	xs := cluster_coords(v_xs[:], 3.0, context.temp_allocator)
	defer {
		if len(ys) > 0 { delete(ys, context.temp_allocator) }
		if len(xs) > 0 { delete(xs, context.temp_allocator) }
	}

	if len(ys) < 3 || len(xs) < 3 {
		return
	}

	nrows := len(ys) - 1
	ncols := len(xs) - 1
	gx0, gx1 := xs[0] - 2.0, xs[len(xs)-1] + 2.0
	gy0, gy1 := ys[0] - 2.0, ys[len(ys)-1] + 2.0

	inside := make([dynamic]int, 0, len(spans), context.temp_allocator)
	defer delete(inside)
	for s, si in spans {
		if s.consumed || s.suppressed_hf { continue }
		cx := (s.x0 + s.x1) * 0.5
		cy := (s.y0 + s.y1) * 0.5
		if cx >= gx0 && cx <= gx1 && cy >= gy0 && cy <= gy1 {
			append(&inside, si)
		}
	}
	if len(inside) < 2 {
		return
	}

	rows := make([]Table_Row, nrows, allocator)
	for r := 0; r < nrows; r += 1 {
		rows[r].cells = make([]Table_Cell, ncols, allocator)
	}

	for r := 0; r < nrows; r += 1 {
		ry0, ry1 := ys[r] - 2.0, ys[r+1] + 2.0
		for c := 0; c < ncols; c += 1 {
			cx0, cx1 := xs[c] - 2.0, xs[c+1] + 2.0
			cell_spans := make([dynamic]int, 0, 4, context.temp_allocator)
			defer delete(cell_spans)
			all_bold := true
			for si in inside {
				s := spans[si]
				scx := (s.x0 + s.x1) * 0.5
				scy := (s.y0 + s.y1) * 0.5
				if scx >= cx0 && scx < cx1 && scy >= ry0 && scy < ry1 {
					append(&cell_spans, si)
					if !s.is_bold { all_bold = false }
				}
			}
			for i := 0; i < len(cell_spans); i += 1 {
				for j := i + 1; j < len(cell_spans); j += 1 {
					sa := spans[cell_spans[i]]
					sb_s := spans[cell_spans[j]]
					if abs(sa.y0 - sb_s.y0) <= 0.4 * min(sa.font_size, sb_s.font_size) {
						if sb_s.x0 < sa.x0 { cell_spans[i], cell_spans[j] = cell_spans[j], cell_spans[i] }
					} else if sb_s.y0 < sa.y0 {
						cell_spans[i], cell_spans[j] = cell_spans[j], cell_spans[i]
					}
				}
			}
			sb: strings.Builder
			strings.builder_init(&sb, context.temp_allocator)
			for si, k in cell_spans {
				if k > 0 { strings.write_byte(&sb, ' ') }
				strings.write_string(&sb, strings.trim_space(spans[si].text))
				spans[si].consumed = true
			}
			txt := clone_str(strings.trim_space(strings.to_string(sb)), allocator)
			strings.builder_destroy(&sb)
			rows[r].cells[c] = Table_Cell{
				text      = txt,
				is_header = (r == 0) || (r == 0 && all_bold),
				row_span  = 1,
				col_span  = 1,
			}
		}
	}

	append(blocks, Semantic_Block{
		kind       = .Table,
		page_index = page_idx,
		bbox       = Rect_F64{xs[0], ys[0], xs[len(xs)-1], ys[len(ys)-1]},
		table_rows = rows,
	})
}

// Iterative XY-Cut reading order over unconsumed spans.
@(private)
xy_cut_order_indices :: proc(spans: []Norm_Span, body_font: f64, allocator := context.allocator) -> []int {
	active := make([dynamic]int, 0, len(spans), context.temp_allocator)
	defer delete(active)
	for s, si in spans {
		if !s.consumed && !s.suppressed_hf && len(strings.trim_space(s.text)) > 0 {
			append(&active, si)
		}
	}
	if len(active) == 0 {
		return nil
	}

	out := make([dynamic]int, 0, len(active), allocator)

	Region :: struct {
		idxs: []int,
	}
	stack := make([dynamic]Region, 0, 32, context.temp_allocator)
	defer {
		for r in stack {
			delete(r.idxs, context.temp_allocator)
		}
		delete(stack)
	}

	init_slice := make([]int, len(active), context.temp_allocator)
	copy(init_slice, active[:])
	append(&stack, Region{idxs = init_slice})

	min_col_gutter := max(8.0, 0.85 * body_font)

	for len(stack) > 0 {
		reg := pop(&stack)
		idxs := reg.idxs
		if len(idxs) <= 1 {
			for si in idxs { append(&out, si) }
			delete(idxs, context.temp_allocator)
			continue
		}

		// 1. Check if region is a clean rule-less tabular band before splitting columns vertically with X-Cut
		if is_aligned_tabular_region(spans, idxs, body_font) {
			y_tbl := make([]int, len(idxs), context.temp_allocator)
			copy(y_tbl, idxs)
			for i := 0; i < len(y_tbl); i += 1 {
				for j := i + 1; j < len(y_tbl); j += 1 {
					sa := spans[y_tbl[i]]
					sb := spans[y_tbl[j]]
					if abs(sa.y0 - sb.y0) <= 0.45 * min(sa.font_size, sb.font_size) {
						if sb.x0 < sa.x0 { y_tbl[i], y_tbl[j] = y_tbl[j], y_tbl[i] }
					} else if sb.y0 < sa.y0 {
						y_tbl[i], y_tbl[j] = y_tbl[j], y_tbl[i]
					}
				}
			}
			for si in y_tbl { append(&out, si) }
			delete(y_tbl, context.temp_allocator)
			delete(idxs, context.temp_allocator)
			continue
		}

		// 2. Try Y-Cut first ONLY for large section gaps (>= 1.8 * body_font) so full-width bands/tables separate cleanly
		//    before column splitting, while normal columns without section gaps proceed to X-Cut.
		{
			y_pre := make([]int, len(idxs), context.temp_allocator)
			copy(y_pre, idxs)
			for i := 0; i < len(y_pre); i += 1 {
				for j := i + 1; j < len(y_pre); j += 1 {
					if spans[y_pre[j]].y0 < spans[y_pre[i]].y0 {
						y_pre[i], y_pre[j] = y_pre[j], y_pre[i]
					}
				}
			}
			sec_gap := max(16.0, 1.8 * body_font)
			best_sgap := sec_gap
			best_ssplit := -1
			max_sy1 := spans[y_pre[0]].y1
			for i := 1; i < len(y_pre); i += 1 {
				g := spans[y_pre[i]].y0 - max_sy1
				if g >= best_sgap {
					best_sgap = g
					best_ssplit = i
				}
				if spans[y_pre[i]].y1 > max_sy1 { max_sy1 = spans[y_pre[i]].y1 }
			}
			if best_ssplit > 0 {
				top := make([]int, best_ssplit, context.temp_allocator)
				bot := make([]int, len(y_pre) - best_ssplit, context.temp_allocator)
				copy(top, y_pre[:best_ssplit])
				copy(bot, y_pre[best_ssplit:])
				delete(y_pre, context.temp_allocator)
				delete(idxs, context.temp_allocator)
				append(&stack, Region{idxs = bot})
				append(&stack, Region{idxs = top})
				continue
			}
			delete(y_pre, context.temp_allocator)
		}

		// 3. Try full-height X-Cut (vertical column gutter)
		// Sort a copy by x0
		x_sorted := make([]int, len(idxs), context.temp_allocator)
		copy(x_sorted, idxs)
		for i := 0; i < len(x_sorted); i += 1 {
			for j := i + 1; j < len(x_sorted); j += 1 {
				if spans[x_sorted[j]].x0 < spans[x_sorted[i]].x0 {
					x_sorted[i], x_sorted[j] = x_sorted[j], x_sorted[i]
				}
			}
		}
		best_xgap := -1.0
		best_xsplit := -1
		max_x1 := spans[x_sorted[0]].x1
		for i := 1; i < len(x_sorted); i += 1 {
			gap := spans[x_sorted[i]].x0 - max_x1
			if gap >= min_col_gutter && gap > best_xgap {
				best_xgap = gap
				best_xsplit = i
			}
			if spans[x_sorted[i]].x1 > max_x1 {
				max_x1 = spans[x_sorted[i]].x1
			}
		}
		if best_xsplit > 0 {
			left := make([]int, best_xsplit, context.temp_allocator)
			right := make([]int, len(x_sorted) - best_xsplit, context.temp_allocator)
			copy(left, x_sorted[:best_xsplit])
			copy(right, x_sorted[best_xsplit:])
			delete(x_sorted, context.temp_allocator)
			delete(idxs, context.temp_allocator)
			// Push right first so left pops first!
			append(&stack, Region{idxs = right})
			append(&stack, Region{idxs = left})
			continue
		}
		delete(x_sorted, context.temp_allocator)

		// 2. Try Y-Cut (horizontal section/banner separator)
		y_sorted := make([]int, len(idxs), context.temp_allocator)
		copy(y_sorted, idxs)
		for i := 0; i < len(y_sorted); i += 1 {
			for j := i + 1; j < len(y_sorted); j += 1 {
				if spans[y_sorted[j]].y0 < spans[y_sorted[i]].y0 {
					y_sorted[i], y_sorted[j] = y_sorted[j], y_sorted[i]
				}
			}
		}
		best_ygap := 0.5 // Require non-overlapping horizontal gap
		best_ysplit := -1
		max_y1 := spans[y_sorted[0]].y1
		for i := 1; i < len(y_sorted); i += 1 {
			gap := spans[y_sorted[i]].y0 - max_y1
			if gap > best_ygap {
				best_ygap = gap
				best_ysplit = i
			}
			if spans[y_sorted[i]].y1 > max_y1 {
				max_y1 = spans[y_sorted[i]].y1
			}
		}
		if best_ysplit > 0 {
			top := make([]int, best_ysplit, context.temp_allocator)
			bot := make([]int, len(y_sorted) - best_ysplit, context.temp_allocator)
			copy(top, y_sorted[:best_ysplit])
			copy(bot, y_sorted[best_ysplit:])
			delete(y_sorted, context.temp_allocator)
			delete(idxs, context.temp_allocator)
			// Push bottom first so top pops first!
			append(&stack, Region{idxs = bot})
			append(&stack, Region{idxs = top})
			continue
		}

		// 3. Leaf region: emit in top-down, left-to-right line order
		for si in y_sorted {
			append(&out, si)
		}
		delete(y_sorted, context.temp_allocator)
		delete(idxs, context.temp_allocator)
	}

	res := out[:]
	if len(res) == 0 {
		delete(out)
		res = nil
	}
	return res
}

@(private)
is_aligned_tabular_region :: proc(spans: []Norm_Span, idxs: []int, body_font: f64) -> bool {
	if len(idxs) < 6 {
		return false
	}
	y_sorted := make([]int, len(idxs), context.temp_allocator)
	defer delete(y_sorted, context.temp_allocator)
	copy(y_sorted, idxs)
	for i := 0; i < len(y_sorted); i += 1 {
		for j := i + 1; j < len(y_sorted); j += 1 {
			if spans[y_sorted[j]].y0 < spans[y_sorted[i]].y0 {
				y_sorted[i], y_sorted[j] = y_sorted[j], y_sorted[i]
			}
		}
	}

	// Group into rows and verify >= 3 rows each having >= 2 separated cells with short tabular text
	row_counts := 0
	min_gap := max(14.0, 1.5 * body_font)
	i := 0
	expected_cols := 0
	for i < len(y_sorted) {
		cy0 := (spans[y_sorted[i]].y0 + spans[y_sorted[i]].y1) * 0.5
		lh := max(spans[y_sorted[i]].font_size, spans[y_sorted[i]].y1 - spans[y_sorted[i]].y0)
		j := i + 1
		for j < len(y_sorted) {
			cy := (spans[y_sorted[j]].y0 + spans[y_sorted[j]].y1) * 0.5
			if abs(cy - cy0) > 0.45 * lh { break }
			j += 1
		}
		row := y_sorted[i:j]
		if len(row) < 2 { return false }
		// Sort row by x0
		for a := 0; a < len(row); a += 1 {
			for b := a + 1; b < len(row); b += 1 {
				if spans[row[b]].x0 < spans[row[a]].x0 { row[a], row[b] = row[b], row[a] }
			}
		}
		cells := 1
		cur_x1 := spans[row[0]].x1
		cur_chars := len(strings.trim_space(spans[row[0]].text))
		for k := 1; k < len(row); k += 1 {
			s := spans[row[k]]
			if s.x0 - cur_x1 >= min_gap {
				if cur_chars > 42 { return false }
				cells += 1
				cur_x1 = s.x1
				cur_chars = len(strings.trim_space(s.text))
			} else {
				cur_x1 = max(cur_x1, s.x1)
				cur_chars += 1 + len(strings.trim_space(s.text))
			}
		}
		if cur_chars > 42 || cells < 2 { return false }
		if expected_cols == 0 {
			expected_cols = cells
		} else if cells != expected_cols {
			return false
		}
		row_counts += 1
		i = j
	}
	return row_counts >= 3 && expected_cols >= 2
}

@(private)
build_visual_lines :: proc(
	spans: []Norm_Span,
	ordered: []int,
	allocator := context.allocator,
) -> []Visual_Line {
	if len(ordered) == 0 {
		return nil
	}

	// Group consecutive ordered spans into visual lines when vertical centers align
	lines := make([dynamic]Visual_Line, 0, len(ordered), allocator)

	new_line := proc(spans: []Norm_Span, si: int, allocator: type_of(context.allocator)) -> Visual_Line {
		s := spans[si]
		arr := make([dynamic]int, 0, 4, allocator)
		append(&arr, si)
		return Visual_Line{
			spans     = arr,
			x0        = s.x0,
			y0        = s.y0,
			x1        = s.x1,
			y1        = s.y1,
			font_size = s.font_size,
			baseline  = s.baseline_y,
			is_bold   = s.is_bold,
			is_mono   = s.is_monospaced,
		}
	}

	cur := new_line(spans, ordered[0], allocator)
	for i := 1; i < len(ordered); i += 1 {
		si := ordered[i]
		s := spans[si]
		cur_cy := (cur.y0 + cur.y1) * 0.5
		s_cy := (s.y0 + s.y1) * 0.5
		cur_h := max(cur.font_size, cur.y1 - cur.y0)
		s_h := max(s.font_size, s.y1 - s.y0)
		max_h := max(cur_h, s_h)
		min_h := min(cur_h, s_h)
		overlap_y := min(cur.y1, s.y1) - max(cur.y0, s.y0)
		same_row := (overlap_y >= 0.30 * min_h) || (abs(s_cy - cur_cy) <= 0.45 * max_h)
		if same_row {
			append(&cur.spans, si)
			cur.x0 = min(cur.x0, s.x0)
			cur.y0 = min(cur.y0, s.y0)
			cur.x1 = max(cur.x1, s.x1)
			cur.y1 = max(cur.y1, s.y1)
		} else {
			append(&lines, cur)
			cur = new_line(spans, si, allocator)
		}
	}
	append(&lines, cur)

	// Finalize each line: sort left-to-right, detect Sub/Sup, build runs & text
	for &ln in lines {
		for i := 0; i < len(ln.spans); i += 1 {
			for j := i + 1; j < len(ln.spans); j += 1 {
				if spans[ln.spans[j]].x0 < spans[ln.spans[i]].x0 {
					ln.spans[i], ln.spans[j] = ln.spans[j], ln.spans[i]
				}
			}
		}

		// Find dominant font size and baseline (longest char weight)
		main_sz := ln.font_size
		main_base := ln.baseline
		max_w := -1
		total_chars := 0
		bold_chars := 0
		mono_chars := 0
		for si in ln.spans {
			s := spans[si]
			w := len(s.text)
			total_chars += w
			if s.is_bold { bold_chars += w }
			if s.is_monospaced { mono_chars += w }
			if w > max_w || (w == max_w && s.font_size > main_sz) {
				max_w = w
				main_sz = s.font_size
				main_base = s.baseline_y
			}
		}
		ln.font_size = main_sz
		ln.baseline = main_base
		ln.is_bold = total_chars > 0 && bold_chars * 2 >= total_chars
		ln.is_mono = total_chars > 0 && mono_chars * 2 >= total_chars

		runs := make([dynamic]Inline_Run, 0, len(ln.spans), allocator)
		sb: strings.Builder
		strings.builder_init(&sb, allocator)

		prev_x1 := 0.0
		for si, k in ln.spans {
			s := spans[si]
			txt := strings.trim_space(s.text)
			if len(txt) == 0 { continue }

			style := Inline_Style.Normal
			if s.font_size <= 0.80 * main_sz {
				// Top-down coordinates: smaller baseline_y = higher on page (Sup)
				dy := main_base - s.baseline_y
				if dy >= 0.16 * main_sz {
					style = .Sup
				} else if dy <= -0.10 * main_sz {
					style = .Sub
				}
			}

			need_space := false
			if k > 0 && strings.builder_len(sb) > 0 {
				gap := s.x0 - prev_x1
				if gap > 0.12 * main_sz {
					need_space = true
				}
			}
			if need_space {
				strings.write_byte(&sb, ' ')
			}
			strings.write_string(&sb, txt)
			prev_x1 = s.x1

			// Merge consecutive .Normal runs with identical bold/italic inside the same line,
			// or insert an explicit space run only when need_space is true.
			if len(runs) > 0 && style == .Normal {
				last_r := &runs[len(runs) - 1]
				if last_r.style == .Normal && last_r.bold == s.is_bold && last_r.italic == s.is_italic {
					merged_len := len(last_r.text) + len(txt) + (1 if need_space else 0)
					mbuf := make([]u8, merged_len, allocator)
					pos := 0
					if len(last_r.text) > 0 {
						copy(mbuf[pos:], last_r.text)
						pos += len(last_r.text)
						delete(last_r.text, allocator)
					}
					if need_space {
						mbuf[pos] = ' '
						pos += 1
					}
					copy(mbuf[pos:], txt)
					last_r.text = string(mbuf)
					continue
				}
			}

			if need_space && len(runs) > 0 {
				append(&runs, Inline_Run{
					text   = clone_str(" ", allocator),
					style  = .Normal,
				})
			}
			append(&runs, Inline_Run{
				text   = clone_str(txt, allocator),
				style  = style,
				bold   = s.is_bold,
				italic = s.is_italic,
			})
		}

		ln.text = strings.to_string(sb)
		if len(runs) > 0 {
			ln.runs = runs[:]
		} else {
			delete(runs)
		}
	}

	res := lines[:]
	if len(res) == 0 {
		delete(lines)
		res = nil
	}
	return res
}

@(private)
free_visual_lines :: proc(lines: []Visual_Line, allocator := context.allocator) {
	for &ln in lines {
		delete(ln.spans)
		if len(ln.text) > 0 { delete(ln.text, allocator) }
		for r in ln.runs {
			if len(r.text) > 0 { delete(r.text, allocator) }
		}
		if len(ln.runs) > 0 { delete(ln.runs, allocator) }
	}
	if len(lines) > 0 {
		delete(lines, allocator)
	}
}

@(private)
detect_list_prefix :: proc(text: string) -> (is_list: bool, ordered: bool, marker: string, rest: string) {
	t := strings.trim_left_space(text)
	if len(t) == 0 {
		return false, false, "", ""
	}
	// Bullet characters: • (U+2022), ◦ (U+25E6), ▪ (U+25AA), –, —, -, *
	r, rw := utf8.decode_rune_in_string(t)
	if r == '•' || r == '◦' || r == '▪' || r == '–' || r == '—' || r == '-' || r == '*' {
		after := t[rw:]
		if len(after) > 0 && (after[0] == ' ' || after[0] == '\t') {
			return true, false, t[:rw], strings.trim_left_space(after)
		}
	}
	// Ordered list: digits followed by '.' or ')' and space
	i := 0
	for i < len(t) && t[i] >= '0' && t[i] <= '9' {
		i += 1
	}
	if i > 0 && i < len(t) - 1 && (t[i] == '.' || t[i] == ')') && (t[i+1] == ' ' || t[i+1] == '\t') {
		return true, true, t[:i+1], strings.trim_left_space(t[i+2:])
	}
	return false, false, "", ""
}

@(private)
try_extract_ruleless_table :: proc(
	page_idx: i64,
	spans: []Norm_Span,
	lines: []Visual_Line,
	start_line: int,
	body_font: f64,
	blocks: ^[dynamic]Semantic_Block,
	allocator := context.allocator,
) -> (consumed_lines: int, emitted: bool) {
	// Look for >= 3 consecutive lines where each line has >= 2 distinct horizontal span clusters
	// separated by >= 1.5 * body_font and aligning into C >= 2 disjoint X columns.
	if start_line + 2 >= len(lines) {
		return 0, false
	}

	Cell_Range :: struct {
		x0, x1: f64,
		text:   string,
		bold:   bool,
	}

	split_line_cells :: proc(spans: []Norm_Span, ln: Visual_Line, min_gap: f64) -> [dynamic]Cell_Range {
		cells := make([dynamic]Cell_Range, 0, 4, context.temp_allocator)
		if len(ln.spans) == 0 {
			return cells
		}
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		cur_x0 := spans[ln.spans[0]].x0
		cur_x1 := spans[ln.spans[0]].x1
		cur_bold := spans[ln.spans[0]].is_bold
		strings.write_string(&sb, strings.trim_space(spans[ln.spans[0]].text))

		for i := 1; i < len(ln.spans); i += 1 {
			s := spans[ln.spans[i]]
			txt := strings.trim_space(s.text)
			if len(txt) == 0 { continue }
			if s.x0 - cur_x1 >= min_gap {
				append(&cells, Cell_Range{
					x0   = cur_x0,
					x1   = cur_x1,
					text = clone_str(strings.to_string(sb), context.temp_allocator),
					bold = cur_bold,
				})
				strings.builder_reset(&sb)
				cur_x0 = s.x0
				cur_x1 = s.x1
				cur_bold = s.is_bold
				strings.write_string(&sb, txt)
			} else {
				if strings.builder_len(sb) > 0 { strings.write_byte(&sb, ' ') }
				strings.write_string(&sb, txt)
				cur_x1 = max(cur_x1, s.x1)
				cur_bold = cur_bold && s.is_bold
			}
		}
		append(&cells, Cell_Range{
			x0   = cur_x0,
			x1   = cur_x1,
			text = clone_str(strings.to_string(sb), context.temp_allocator),
			bold = cur_bold,
		})
		strings.builder_destroy(&sb)
		return cells
	}

	min_gap := max(14.0, 1.5 * body_font)
	row_cells := make([dynamic][dynamic]Cell_Range, 0, 8, context.temp_allocator)
	defer {
		for &rc in row_cells {
			for c in rc { delete(c.text, context.temp_allocator) }
			delete(rc)
		}
		delete(row_cells)
	}

	first_cells := split_line_cells(spans, lines[start_line], min_gap)
	if len(first_cells) < 2 {
		for c in first_cells { delete(c.text, context.temp_allocator) }
		delete(first_cells)
		return 0, false
	}
	ncols := len(first_cells)
	col_x0 := make([]f64, ncols, context.temp_allocator)
	col_x1 := make([]f64, ncols, context.temp_allocator)
	for c, ci in first_cells {
		col_x0[ci] = c.x0
		col_x1[ci] = c.x1
	}
	append(&row_cells, first_cells)

	li := start_line + 1
	for li < len(lines) {
		// Vertical gap too large ends table
		if lines[li].y0 - lines[li-1].y1 > 2.2 * body_font {
			break
		}
		rc := split_line_cells(spans, lines[li], min_gap)
		if len(rc) != ncols {
			for c in rc { delete(c.text, context.temp_allocator) }
			delete(rc)
			break
		}
		// Check each cell overlaps or stays aligned within its column and columns remain disjoint
		aligned := true
		for c, ci in rc {
			// Check overlap with column ci (allowing slight alignment slack)
			if c.x1 < col_x0[ci] - 8.0 || c.x0 > col_x1[ci] + 8.0 {
				// Also check if center is near column center
				if ci > 0 && c.x0 < col_x1[ci-1] + 2.0 { aligned = false; break }
				if ci + 1 < ncols && c.x1 > col_x0[ci+1] - 2.0 { aligned = false; break }
			}
		}
		if !aligned {
			for c in rc { delete(c.text, context.temp_allocator) }
			delete(rc)
			break
		}
		for c, ci in rc {
			col_x0[ci] = min(col_x0[ci], c.x0)
			col_x1[ci] = max(col_x1[ci], c.x1)
		}
		append(&row_cells, rc)
		li += 1
	}

	if len(row_cells) < 3 {
		return 0, false
	}

	trows := make([]Table_Row, len(row_cells), allocator)
	bbox := Rect_F64{lines[start_line].x0, lines[start_line].y0, lines[start_line].x1, lines[start_line].y1}
	for r := 0; r < len(row_cells); r += 1 {
		bbox = rect_union(bbox, Rect_F64{lines[start_line+r].x0, lines[start_line+r].y0, lines[start_line+r].x1, lines[start_line+r].y1})
		trows[r].cells = make([]Table_Cell, ncols, allocator)
		for c := 0; c < ncols; c += 1 {
			trows[r].cells[c] = Table_Cell{
				text      = clone_str(row_cells[r][c].text, allocator),
				is_header = (r == 0),
				row_span  = 1,
				col_span  = 1,
			}
		}
	}

	append(blocks, Semantic_Block{
		kind       = .Table,
		page_index = page_idx,
		bbox       = bbox,
		table_rows = trows,
	})
	return len(row_cells), true
}

@(private)
reconstruct_spatial :: proc(pages: []Page_Input, allocator := context.allocator) -> (doc: Semantic_Document, err: Error) {
	all_norm := make([][]Norm_Span, len(pages), context.temp_allocator)
	all_rules := make([][]Norm_Rule, len(pages), context.temp_allocator)
	defer {
		for arr in all_norm { delete(arr, context.temp_allocator) }
		delete(all_norm, context.temp_allocator)
		for rarr in all_rules { delete(rarr, context.temp_allocator) }
		delete(all_rules, context.temp_allocator)
	}

	for p, pi in pages {
		all_norm[pi] = normalize_page_spans(p, context.temp_allocator)
		all_rules[pi] = normalize_page_rules(p, context.temp_allocator)
	}

	doc.suppressed_hf_count = suppress_repeating_headers_footers(pages, all_norm)

	blocks := make([dynamic]Semantic_Block, 0, len(pages) * 4, allocator)

	for p, pi in pages {
		grid_blocks := make([dynamic]Semantic_Block, 0, 4, context.temp_allocator)
		page_blocks := make([dynamic]Semantic_Block, 0, 16, context.temp_allocator)
		defer {
			delete(grid_blocks)
			delete(page_blocks)
		}

		spans := all_norm[pi]
		rules := all_rules[pi]

		// 1. Extract vector-rule grid tables first (inserted cleanly in reading order below)
		extract_grid_tables(p.page_index, spans, rules, &grid_blocks, allocator)

		// 2. Compute body font size and XY-Cut reading order for remaining spans
		body_font := compute_body_font_size(spans)
		ordered := xy_cut_order_indices(spans, body_font, context.temp_allocator)
		defer if len(ordered) > 0 { delete(ordered, context.temp_allocator) }

		lines := build_visual_lines(spans, ordered, context.temp_allocator)
		defer free_visual_lines(lines, context.temp_allocator)

		// 3. Classify lines into Tables, Headings, Lists, Code, Paragraphs
		i := 0
		for i < len(lines) {
			ln := lines[i]
			if len(strings.trim_space(ln.text)) == 0 {
				i += 1
				continue
			}

			// Try rule-less aligned-column table
			if tbl_n, ok_tbl := try_extract_ruleless_table(p.page_index, spans, lines, i, body_font, &page_blocks, allocator); ok_tbl {
				i += tbl_n
				continue
			}

			// Check Heading
			ratio := ln.font_size / max(1.0, body_font)
			word_cnt := len(strings.fields(ln.text, context.temp_allocator))
			is_short_bold := ln.is_bold && word_cnt <= 12 && !strings.has_suffix(ln.text, ",") && !strings.has_suffix(ln.text, ";") &&
				(i == 0 || ln.y0 - lines[i-1].y1 > 0.4 * body_font || lines[i-1].font_size != ln.font_size) &&
				(i + 1 == len(lines) || lines[i+1].y0 - ln.y1 > 0.3 * body_font || !lines[i+1].is_bold)
			if ratio >= 1.13 || is_short_bold {
				lvl := 3
				if ratio >= 1.75 { lvl = 1 }
				else if ratio >= 1.40 { lvl = 2 }
				else if ratio >= 1.20 { lvl = 3 }
				else if ratio >= 1.13 { lvl = 4 }
				else { lvl = 3 }

				if doc.title == "" && lvl == 1 {
					doc.title = clone_str(ln.text, allocator)
				}
				runs := clone_runs(ln.runs, allocator)
				append(&page_blocks, Semantic_Block{
					kind          = .Heading,
					page_index    = p.page_index,
					bbox          = Rect_F64{ln.x0, ln.y0, ln.x1, ln.y1},
					heading_level = lvl,
					text          = clone_str(ln.text, allocator),
					runs          = runs,
				})
				i += 1
				continue
			}

			// Check List
			if is_lst, is_ord, marker, rest := detect_list_prefix(ln.text); is_lst {
				list_items := make([dynamic]List_Item, 0, 4, allocator)
				lbbox := Rect_F64{ln.x0, ln.y0, ln.x1, ln.y1}
				for i < len(lines) {
					cur_l := lines[i]
					ok_l, _, m2, r2 := detect_list_prefix(cur_l.text)
					if !ok_l { break }
					lbbox = rect_union(lbbox, Rect_F64{cur_l.x0, cur_l.y0, cur_l.x1, cur_l.y1})
					append(&list_items, List_Item{
						marker = clone_str(m2, allocator),
						text   = clone_str(r2, allocator),
					})
					i += 1
				}
				append(&page_blocks, Semantic_Block{
					kind         = .List,
					page_index   = p.page_index,
					bbox         = lbbox,
					ordered_list = is_ord,
					list_items   = list_items[:],
				})
				_ = marker
				_ = rest
				continue
			}

			// Check Code block
			if ln.is_mono {
				sb: strings.Builder
				strings.builder_init(&sb, allocator)
				cbbox := Rect_F64{ln.x0, ln.y0, ln.x1, ln.y1}
				for i < len(lines) && lines[i].is_mono {
					if strings.builder_len(sb) > 0 { strings.write_byte(&sb, '\n') }
					strings.write_string(&sb, lines[i].text)
					cbbox = rect_union(cbbox, Rect_F64{lines[i].x0, lines[i].y0, lines[i].x1, lines[i].y1})
					i += 1
				}
				append(&page_blocks, Semantic_Block{
					kind       = .Code,
					page_index = p.page_index,
					bbox       = cbbox,
					text       = strings.to_string(sb),
				})
				continue
			}

			// Merge consecutive body lines into a Paragraph
			pb: strings.Builder
			strings.builder_init(&pb, allocator)
			runs := make([dynamic]Inline_Run, 0, 8, allocator)
			pbbox := Rect_F64{ln.x0, ln.y0, ln.x1, ln.y1}
			append_line_runs :: proc(runs: ^[dynamic]Inline_Run, ln_runs: []Inline_Run, add_space: bool, allocator: type_of(context.allocator)) {
				for r, idx in ln_runs {
					if add_space && idx == 0 && len(runs^) > 0 {
						append(runs, Inline_Run{text = clone_str(" ", allocator), style = .Normal})
					}
					append(runs, Inline_Run{
						text   = clone_str(r.text, allocator),
						style  = r.style,
						bold   = r.bold,
						italic = r.italic,
					})
				}
			}

			strings.write_string(&pb, ln.text)
			append_line_runs(&runs, ln.runs, false, allocator)
			prev_ln := ln
			i += 1

			for i < len(lines) {
				next_ln := lines[i]
				if len(strings.trim_space(next_ln.text)) == 0 { break }
				if next_ln.font_size / max(1.0, body_font) >= 1.13 { break }
				if is_lst, _, _, _ := detect_list_prefix(next_ln.text); is_lst { break }
				if next_ln.is_mono { break }
				// Stop if column jump (next_ln is above prev_ln!) or big vertical paragraph gap
				if next_ln.y0 < prev_ln.y0 - 2.0 { break }
				vgap := next_ln.y0 - prev_ln.y1
				if vgap > 1.35 * prev_ln.font_size { break }
				if abs(next_ln.font_size - prev_ln.font_size) > 0.20 * prev_ln.font_size { break }
				// Stop if next line looks like a short bold heading
				nw := len(strings.fields(next_ln.text, context.temp_allocator))
				if next_ln.is_bold && nw <= 10 && !prev_ln.is_bold { break }

				strings.write_byte(&pb, ' ')
				strings.write_string(&pb, next_ln.text)
				append_line_runs(&runs, next_ln.runs, true, allocator)
				pbbox = rect_union(pbbox, Rect_F64{next_ln.x0, next_ln.y0, next_ln.x1, next_ln.y1})
				prev_ln = next_ln
				i += 1
			}

			run_slice := runs[:]
			if len(run_slice) == 0 {
				delete(runs)
				run_slice = nil
			}
			append(&page_blocks, Semantic_Block{
				kind       = .Paragraph,
				page_index = p.page_index,
				bbox       = pbbox,
				text       = strings.to_string(pb),
				runs       = run_slice,
			})
		}

		// 4. Collect Figure blocks and insert both grid Tables and Figures into reading order
		for img in p.images {
			r := rect_normalize(img.bbox)
			if !p.coords_top_down {
				r = Rect_F64{r.x0, p.height - r.y1, r.x1, p.height - r.y0}
			}
			append(&grid_blocks, Semantic_Block{
				kind       = .Figure,
				page_index = p.page_index,
				bbox       = r,
				alt_text   = clone_str(img.alt_text, allocator),
			})
		}

		// Sort grid_blocks top-to-bottom before inserting into page_blocks
		for a := 0; a < len(grid_blocks); a += 1 {
			for b := a + 1; b < len(grid_blocks); b += 1 {
				if grid_blocks[b].bbox.y0 < grid_blocks[a].bbox.y0 {
					grid_blocks[a], grid_blocks[b] = grid_blocks[b], grid_blocks[a]
				}
			}
		}

		for ins in grid_blocks {
			insert_at := len(page_blocks)
			for idx := 0; idx < len(page_blocks); idx += 1 {
				pb_box := page_blocks[idx].bbox
				x_overlap := !(pb_box.x1 < ins.bbox.x0 || ins.bbox.x1 < pb_box.x0)
				if (x_overlap && pb_box.y0 > ins.bbox.y0) || pb_box.y0 > ins.bbox.y1 {
					insert_at = idx
					break
				}
			}
			inject_at(&page_blocks, insert_at, ins)
		}

		for b in page_blocks {
			append(&blocks, b)
		}
	}

	if len(blocks) > 0 {
		doc.blocks = blocks[:]
	} else {
		delete(blocks)
	}
	return doc, .None
}

@(private)
clone_runs :: proc(runs: []Inline_Run, allocator := context.allocator) -> []Inline_Run {
	if len(runs) == 0 {
		return nil
	}
	out := make([]Inline_Run, len(runs), allocator)
	for r, i in runs {
		out[i] = Inline_Run{
			text   = clone_str(r.text, allocator),
			style  = r.style,
			bold   = r.bold,
			italic = r.italic,
		}
	}
	return out
}

@(private)
reconstruct_from_struct_tree :: proc(
	pages: []Page_Input,
	tree: ^Struct_Tree,
	allocator := context.allocator,
) -> (doc: Semantic_Document, err: Error) {
	doc.from_struct = true
	doc.had_cycles = tree.had_cycle
	doc.lang = clone_str(tree.lang, allocator)

	// Index MCIDs -> page_index & spans
	MCID_Key :: struct {
		page_num: u32,
		mcid:     i64,
	}
	span_map := make(map[MCID_Key][dynamic]int, 32, context.temp_allocator)
	page_by_num := make(map[u32]int, len(pages), context.temp_allocator)
	defer {
		for _, &arr in span_map { delete(arr) }
		delete(span_map)
		delete(page_by_num)
	}
	for p, pi in pages {
		page_by_num[p.page_obj_num] = pi
		for s, si in p.spans {
			if s.mcid >= 0 {
				k := MCID_Key{page_num = p.page_obj_num, mcid = s.mcid}
				arr, exists := span_map[k]
				if !exists {
					arr = make([dynamic]int, 0, 4, context.temp_allocator)
				}
				append(&arr, si)
				span_map[k] = arr
			}
		}
	}

	blocks := make([dynamic]Semantic_Block, 0, len(tree.elements), allocator)

	// Iterative traversal over Struct_Tree to collect blocks cleanly
	Frame :: struct {
		elem_idx: int,
	}

	// Recursively/iteratively gather all MCID text under an element subtree
	collect_subtree_text :: proc(
		tree: ^Struct_Tree,
		start_elem: int,
		pages: []Page_Input,
		page_by_num: ^map[u32]int,
		span_map: ^map[MCID_Key][dynamic]int,
		allocator := context.allocator,
	) -> (text: string, page_idx: i64) {
		e := tree.elements[start_elem]
		if len(e.actual_text) > 0 {
			pi := i64(0)
			if e.has_page {
				if idx, ok := page_by_num[e.page_num]; ok {
					pi = pages[idx].page_index
				}
			}
			return clone_str(e.actual_text, allocator), pi
		}

		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		page_idx = 0
		got_page := false

		// Iterative DFS over children
		stack := make([dynamic]Struct_Child_Ref, 0, 16, context.temp_allocator)
		defer delete(stack)
		for i := len(e.children) - 1; i >= 0; i -= 1 {
			append(&stack, e.children[i])
		}

		for len(stack) > 0 {
			ch := pop(&stack)
			switch ch.kind {
			case .MCID:
				pi, ok_p := page_by_num[ch.page_num]
				if !ok_p { continue }
				if !got_page {
					page_idx = pages[pi].page_index
					got_page = true
				}
				k := MCID_Key{page_num = ch.page_num, mcid = ch.mcid}
				if idxs, ok_m := span_map[k]; ok_m {
					for si in idxs {
						txt := strings.trim_space(pages[pi].spans[si].text)
						if len(txt) == 0 { continue }
						if strings.builder_len(sb) > 0 { strings.write_byte(&sb, ' ') }
						strings.write_string(&sb, txt)
					}
				}
			case .Element:
				ce := tree.elements[ch.elem_idx]
				if ce.role == "Artifact" { continue }
				if len(ce.actual_text) > 0 {
					if strings.builder_len(sb) > 0 { strings.write_byte(&sb, ' ') }
					strings.write_string(&sb, ce.actual_text)
					continue
				}
				for i := len(ce.children) - 1; i >= 0; i -= 1 {
					append(&stack, ce.children[i])
				}
			case .Root, .Object_Ref:
			}
		}

		res := strings.to_string(sb)
		if len(res) == 0 {
			strings.builder_destroy(&sb)
			return "", page_idx
		}
		return res, page_idx
	}

	stack := make([dynamic]Struct_Child_Ref, 0, len(tree.root_kids) + 16, context.temp_allocator)
	defer delete(stack)
	for i := len(tree.root_kids) - 1; i >= 0; i -= 1 {
		append(&stack, tree.root_kids[i])
	}

	for len(stack) > 0 {
		node := pop(&stack)
		if node.kind != .Element { continue }
		el := tree.elements[node.elem_idx]
		role := el.role

		switch role {
		case "Artifact":
			continue
		case "H", "H1", "H2", "H3", "H4", "H5", "H6":
			lvl := 1
			if len(role) == 2 && role[1] >= '1' && role[1] <= '6' {
				lvl = int(role[1] - '0')
			}
			txt, pidx := collect_subtree_text(tree, node.elem_idx, pages, &page_by_num, &span_map, allocator)
			if doc.title == "" && lvl == 1 && len(txt) > 0 {
				doc.title = clone_str(txt, allocator)
			}
			append(&blocks, Semantic_Block{
				kind          = .Heading,
				page_index    = pidx,
				heading_level = lvl,
				lang          = clone_str(el.lang, allocator),
				text          = txt,
			})
		case "P":
			txt, pidx := collect_subtree_text(tree, node.elem_idx, pages, &page_by_num, &span_map, allocator)
			if len(txt) > 0 {
				append(&blocks, Semantic_Block{
					kind       = .Paragraph,
					page_index = pidx,
					lang       = clone_str(el.lang, allocator),
					text       = txt,
				})
			}
		case "Figure":
			txt, pidx := collect_subtree_text(tree, node.elem_idx, pages, &page_by_num, &span_map, allocator)
			append(&blocks, Semantic_Block{
				kind       = .Figure,
				page_index = pidx,
				lang       = clone_str(el.lang, allocator),
				alt_text   = clone_str(el.alt_text, allocator),
				text       = txt,
			})
		case "Formula":
			txt, pidx := collect_subtree_text(tree, node.elem_idx, pages, &page_by_num, &span_map, allocator)
			append(&blocks, Semantic_Block{
				kind       = .Formula,
				page_index = pidx,
				lang       = clone_str(el.lang, allocator),
				alt_text   = clone_str(el.alt_text, allocator),
				text       = txt,
			})
		case "BlockQuote":
			txt, pidx := collect_subtree_text(tree, node.elem_idx, pages, &page_by_num, &span_map, allocator)
			append(&blocks, Semantic_Block{
				kind       = .BlockQuote,
				page_index = pidx,
				lang       = clone_str(el.lang, allocator),
				text       = txt,
			})
		case "Code":
			txt, pidx := collect_subtree_text(tree, node.elem_idx, pages, &page_by_num, &span_map, allocator)
			append(&blocks, Semantic_Block{
				kind       = .Code,
				page_index = pidx,
				lang       = clone_str(el.lang, allocator),
				text       = txt,
			})
		case "L":
			items := make([dynamic]List_Item, 0, len(el.children), allocator)
			pidx := i64(0)
			for ch in el.children {
				if ch.kind != .Element { continue }
				cel := tree.elements[ch.elem_idx]
				if cel.role == "LI" {
					lbl := ""
					body := ""
					for sub in cel.children {
						if sub.kind != .Element { continue }
						sel := tree.elements[sub.elem_idx]
						if sel.role == "Lbl" {
							if len(lbl) > 0 { delete(lbl, allocator) }
							lbl, pidx = collect_subtree_text(tree, sub.elem_idx, pages, &page_by_num, &span_map, allocator)
						} else if sel.role == "LBody" {
							if len(body) > 0 { delete(body, allocator) }
							body, pidx = collect_subtree_text(tree, sub.elem_idx, pages, &page_by_num, &span_map, allocator)
						}
					}
					if len(body) == 0 && len(lbl) == 0 {
						body, pidx = collect_subtree_text(tree, ch.elem_idx, pages, &page_by_num, &span_map, allocator)
					}
					append(&items, List_Item{marker = lbl, text = body})
				}
			}
			append(&blocks, Semantic_Block{
				kind       = .List,
				page_index = pidx,
				lang       = clone_str(el.lang, allocator),
				list_items = items[:],
			})
		case "Table":
			trows := make([dynamic]Table_Row, 0, len(el.children), allocator)
			pidx := i64(0)
			for ch in el.children {
				if ch.kind != .Element { continue }
				rel := tree.elements[ch.elem_idx]
				if rel.role == "TR" {
					cells := make([dynamic]Table_Cell, 0, len(rel.children), allocator)
					for cch in rel.children {
						if cch.kind != .Element { continue }
						cel := tree.elements[cch.elem_idx]
						if cel.role == "TH" || cel.role == "TD" {
							ctxt, cpidx := collect_subtree_text(tree, cch.elem_idx, pages, &page_by_num, &span_map, allocator)
							pidx = cpidx
							append(&cells, Table_Cell{
								text      = ctxt,
								is_header = (cel.role == "TH"),
								row_span  = 1,
								col_span  = 1,
							})
						}
					}
					if len(cells) > 0 {
						append(&trows, Table_Row{cells = cells[:]})
					} else {
						delete(cells)
					}
				}
			}
			append(&blocks, Semantic_Block{
				kind       = .Table,
				page_index = pidx,
				lang       = clone_str(el.lang, allocator),
				table_rows = trows[:],
			})
		case:
			// Container roles (Document, Part, Art, Sect, Div, Caption, Span, NonStruct) descend into children
			has_elem_kids := false
			for ch in el.children {
				if ch.kind == .Element {
					has_elem_kids = true
					break
				}
			}
			if has_elem_kids {
				for i := len(el.children) - 1; i >= 0; i -= 1 {
					append(&stack, el.children[i])
				}
			} else {
				txt, pidx := collect_subtree_text(tree, node.elem_idx, pages, &page_by_num, &span_map, allocator)
				if len(txt) > 0 {
					append(&blocks, Semantic_Block{
						kind       = .Paragraph,
						page_index = pidx,
						lang       = clone_str(el.lang, allocator),
						text       = txt,
					})
				}
			}
		}
	}

	if len(blocks) > 0 {
		doc.blocks = blocks[:]
	} else {
		delete(blocks)
	}
	return doc, .None
}

free_semantic_document :: proc(doc: ^Semantic_Document, allocator := context.allocator) {
	if doc == nil {
		return
	}
	if len(doc.title) > 0 { delete(doc.title, allocator) }
	if len(doc.lang) > 0 { delete(doc.lang, allocator) }
	for &b in doc.blocks {
		if len(b.lang) > 0 { delete(b.lang, allocator) }
		if len(b.alt_text) > 0 { delete(b.alt_text, allocator) }
		if len(b.text) > 0 { delete(b.text, allocator) }
		for r in b.runs {
			if len(r.text) > 0 { delete(r.text, allocator) }
		}
		if len(b.runs) > 0 { delete(b.runs, allocator) }
		for li in b.list_items {
			if len(li.marker) > 0 { delete(li.marker, allocator) }
			if len(li.text) > 0 { delete(li.text, allocator) }
			for r in li.runs {
				if len(r.text) > 0 { delete(r.text, allocator) }
			}
			if len(li.runs) > 0 { delete(li.runs, allocator) }
		}
		if len(b.list_items) > 0 { delete(b.list_items, allocator) }
		for row in b.table_rows {
			for cell in row.cells {
				if len(cell.text) > 0 { delete(cell.text, allocator) }
			}
			if len(row.cells) > 0 { delete(row.cells, allocator) }
		}
		if len(b.table_rows) > 0 { delete(b.table_rows, allocator) }
	}
	if len(doc.blocks) > 0 { delete(doc.blocks, allocator) }
	doc^ = {}
}
