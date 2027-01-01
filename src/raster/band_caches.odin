package haydee_raster

import gfx "../gfx"

@(private)
Lattice_Index_Key :: struct {
	shading_ptr: rawptr,
	sh_to_dev:   gfx.Matrix_2D,
}

@(private)
Lattice_Band_Cache :: struct {
	indices: map[Lattice_Index_Key]int,
	items:   [dynamic]Lattice_Row_Index,
}

@(private)
destroy_lattice_cache :: proc(cache: ^Lattice_Band_Cache) {
	if cache == nil {
		return
	}
	for &item in cache.items {
		destroy_lattice_row_index(&item)
	}
	delete(cache.items)
	delete(cache.indices)
	cache^ = {}
}

@(private)
build_lattice_cache_for_soa :: proc(hot: ^Hot_Cmd_SoA, cold: ^Cold_Cmd_Payloads) -> Lattice_Band_Cache {
	cache := Lattice_Band_Cache{}
	if hot == nil || cold == nil || hot.count <= 0 {
		return cache
	}
	kinds := hot.kinds
	flags := hot.flags
	pids  := hot.payload_ids
	cids  := hot.ctm_ids
	for i in 0..<hot.count {
		if kinds[i] != .Fill_Shading {
			continue
		}
		draw := &cold.draws[pids[i]]
		if draw.shading == nil || draw.shading.shading_type != .Lattice_Gouraud {
			continue
		}
		sh_ctm: gfx.Matrix_2D
		if hot_flag_has(flags[i], .Has_Shading_Shape) {
			sh_ctm = draw.pattern_base_ctm if hot_flag_has(flags[i], .Has_Pattern_Base_Ctm) else gfx.MATRIX_IDENTITY
		} else {
			sh_ctm = cold.ctms[cids[i]]
		}
		key := Lattice_Index_Key{shading_ptr = rawptr(draw.shading), sh_to_dev = sh_ctm}
		if key in cache.indices {
			continue
		}
		idx, err := build_lattice_row_index(draw.shading, sh_ctm, context.allocator)
		if err == .None {
			slot := len(cache.items)
			append(&cache.items, idx)
			cache.indices[key] = slot
		}
	}
	return cache
}

@(private)
lookup_lattice_index :: proc(cache: ^Lattice_Band_Cache, sh: ^Shading_Desc, sh_ctm: gfx.Matrix_2D) -> ^Lattice_Row_Index {
	if cache == nil || len(cache.indices) == 0 || sh == nil {
		return nil
	}
	if slot, ok := cache.indices[Lattice_Index_Key{shading_ptr = rawptr(sh), sh_to_dev = sh_ctm}]; ok {
		return &cache.items[slot]
	}
	return nil
}

// Giant_Path_Edge_Cache pre-flattens giant straight-segment Fill_Path commands (>= 100K verbs)
// into a single shared read-only []Compact_Page_Edge (16 B/edge) so band workers avoid
// duplicating 40 B/edge Band_Edge + 33 B/edge Row_Active_Edge buffers per thread.
@(private)
Giant_Path_Entry :: struct {
	cmd_idx: int,
	edges:   [dynamic]Compact_Page_Edge,
}

@(private)
Giant_Path_Edge_Cache :: struct {
	entries: [dynamic]Giant_Path_Entry,
}

@(private)
destroy_giant_path_cache :: proc(cache: ^Giant_Path_Edge_Cache) {
	if cache == nil {
		return
	}
	for &ent in cache.entries {
		delete(ent.edges)
	}
	delete(cache.entries)
	cache^ = {}
}

@(private)
build_giant_path_cache_for_soa :: proc(hot: ^Hot_Cmd_SoA, cold: ^Cold_Cmd_Payloads, page_w, page_h: int) -> Giant_Path_Edge_Cache {
	cache := Giant_Path_Edge_Cache{}
	if page_w > 16384 || page_h > 16384 {
		return cache
	}
	for i in 0..<hot.count {
		if hot.kinds[i] != .Fill_Path {
			continue
		}
		draw := &cold.draws[hot.payload_ids[i]]
		if draw.color.a <= 0.0 || len(draw.path.verbs) < 100_000 {
			continue
		}
		ctm := cold.ctms[hot.ctm_ids[i]]
		flatness := draw.flatness if draw.flatness > 0.0 else 1.0
		edges: [dynamic]Compact_Page_Edge
		if flatten_path_to_compact_page_edges(&edges, draw.path, ctm, f64(page_w), f64(page_h), flatness) {
			append(&cache.entries, Giant_Path_Entry{
				cmd_idx = i,
				edges   = edges,
			})
		} else {
			delete(edges)
		}
	}
	return cache
}

@(private)
lookup_giant_path_edges :: #force_inline proc "contextless" (cache: ^Giant_Path_Edge_Cache, cmd_idx: int) -> ([]Compact_Page_Edge, bool) {
	if cache == nil {
		return nil, false
	}
	for &ent in cache.entries {
		if ent.cmd_idx == cmd_idx {
			return ent.edges[:], true
		}
	}
	return nil, false
}
