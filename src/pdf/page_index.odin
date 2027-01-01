package haydee_pdf

import "core:mem/virtual"
import "core:os"
import "core:thread"

// Direct, generation-zero references only. The high bit marks a node
// whose inheritable attributes must be read by the full dictionary parser.
@(private)
PAGE_ATTRS :: u32(1 << 31)

Page_Link :: struct {
	parent, left, right, count: u32,
}

@(private)
page_link :: proc(data: []u8, opts: Open_Options) -> Page_Link {
	src := source_from_bytes(data)
	l := lexer_init(&src, 0, src.size, opts.max_tokens_per_obj)
	buf: [128]u8 = ---
	open, oe := lexer_next_token_stack(&l, buf[:])
	if oe != .None || open.kind != .Dict_Start { return {} }
	link: Page_Link
	typed, leaf := false, false
	for {
		key, ke := lexer_next_token_stack(&l, buf[:])
		if ke != .None { return {} }
		if key.kind == .Dict_End { break }
		if key.kind != .Name { return {} }
		switch key.text {
		case "Type":
			t, te := lexer_next_token_stack(&l, buf[:])
			if typed || te != .None || t.kind != .Name || (t.text != "Page" && t.text != "Pages") { return {} }
			typed, leaf = true, t.text == "Page"
		case "Parent":
			p, pe := lex_next_obj_ref(&l)
			if pe != .None || p.gen != 0 || p.num == 0 || p.num >= PAGE_ATTRS || link.parent & ~PAGE_ATTRS != 0 { return {} }
			link.parent |= p.num
		case "Count":
			c, ce := lexer_next_token_stack(&l, buf[:])
			if ce != .None || c.kind != .Int || c.int_val <= 0 || c.int_val > i64(max(u32)) || link.count != 0 { return {} }
			link.count = u32(c.int_val)
		case "Kids":
			a, ae := lexer_next_token_stack(&l, buf[:])
			if ae != .None || a.kind != .Array_Start || link.left != 0 { return {} }
			first, fe := lex_next_obj_ref(&l)
			if fe != .None || first.gen != 0 || first.num == 0 { return {} }
			link.left = first.num
			lexer_skip_ws_and_comments(&l)
			if b, ok := lexer_peek_byte(&l); ok && b != ']' {
				second, se := lex_next_obj_ref(&l)
				if se != .None || second.gen != 0 || second.num == 0 || second.num == first.num { return {} }
				link.right = second.num
			}
			end, ee := lexer_next_token_stack(&l, buf[:])
			if ee != .None || end.kind != .Array_End { return {} }
		case:
			if key.text == "Resources" || key.text == "Rotate" || key.text == "MediaBox" || key.text == "CropBox" {
				link.parent |= PAGE_ATTRS
			}
			if lexer_skip_value(&l, opts.max_container_depth) != .None { return {} }
		}
	}
	lexer_skip_ws_and_comments(&l)
	if !typed || l.pos != l.limit { return {} }
	if leaf {
		if link.left != 0 || link.count != 0 { return {} }
		link.count = 1
	} else if link.left == 0 || link.count == 0 { return {} }
	return link
}

@(private)
Index_Work :: struct {
	doc: ^Document,
	streams: []u32,
	links: []Page_Link,
	start, stride: int,
}

@(private)
index_streams :: proc(arg: rawptr) {
	w := (^Index_Work)(arg)
	// Xref bytes are immutable. Reader slots and decompression caches
	// are private, including during indirect /Length resolution.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena, 1024*1024) != nil { return }
	defer virtual.arena_destroy(&arena)
	arena.flags += {.Single_Thread}
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	d := Document{src = w.doc.src, opts = w.doc.opts, xref_sections = w.doc.xref_sections, cache_allocator = context.allocator}
	d.opts.max_stream_unpack = min(d.opts.max_stream_unpack, 2*1024*1024)
	d.opts.objstm_cache_bytes = 1024*1024
	slots: [READER_CACHE_SLOTS]Reader_Slot
	d.src.slots = &slots
	for i := w.start; i < len(w.streams); i += w.stride {
		virtual.arena_free_all(&arena)
		d.objstm_cache = {}
		d.objstm_cache.allocator = d.cache_allocator
		d.objstm_bytes = 0
		stm := w.streams[i]
		entry, err := get_or_load_objstm(&d, stm, nil)
		if err != .None { continue }
		for slot, j in entry.slots {
			id := slot.obj_num
			if id == 0 || int(id) >= len(w.links) { continue }
			// Only the authoritative xref slot may publish a link, so two
			// workers cannot write the same index even on duplicate IDs.
			e, ok, xe := xref_lookup(&d, id)
			if xe != .None || !ok || e.kind != .Compressed || e.offset != i64(stm) || int(e.stm_index) != j { continue }
			end := len(entry.data)
			if j+1 < len(entry.slots) { end = int(entry.slots[j+1].offset) }
			if int(slot.offset) >= end || end > len(entry.data) { continue }
			w.links[id] = page_link(entry.data[slot.offset:end], d.opts)
		}
	}
}

// A page only needs its reference and the nearest ancestor defining
// inheritable attributes. Ancestors are shared by all descendant leaves.
Page_Index_Entry :: struct {
	num, ancestor: u32,
}

// Validate all reachable counts and backlinks while producing leaf order.
// A unique parent and distinct children exclude shared descendants.
// Publish nothing until the entire tree has passed verification.
@(private)
compact_page_links :: proc(doc: ^Document, links: []Page_Link) {
	root := doc.pages_root.num
	if root == 0 || int(root) >= len(links) || links[root].parent & ~PAGE_ATTRS != 0 ||
	   doc.page_count > i64(len(links)) || i64(links[root].count) != doc.page_count || links[root].left == 0 { return }
	pages := make([]Page_Index_Entry, int(doc.page_count), doc.cache_allocator)
	ancestors := make([dynamic]Page_Index_Entry, 0, 64, doc.cache_allocator)
	defer if doc.page_index == nil {
		delete(pages, doc.cache_allocator)
		delete(ancestors)
	}
	stack := make([dynamic]Page_Index_Entry, 0, 64)
	defer delete(stack)
	append(&stack, Page_Index_Entry{root, 0})
	visited, written := 0, 0
	for len(stack) > 0 {
		item := pop(&stack)
		id := item.num
		visited += 1
		if visited > len(links) { return }
		node := links[id]
		if node.left == 0 {
			if node.count != 1 || written >= len(pages) { return }
			pages[written] = item
			written += 1
			continue
		}
		if node.parent & PAGE_ATTRS != 0 {
			append(&ancestors, item)
			item.ancestor = u32(len(ancestors))
		}
		sum: i64
		children := [2]u32{node.right, node.left}
		for child in children {
			if child == 0 { continue }
			if int(child) >= len(links) || links[child].parent & ~PAGE_ATTRS != id { return }
			sum += i64(links[child].count)
			append(&stack, Page_Index_Entry{child, item.ancestor})
		}
		if sum != i64(node.count) { return }
	}
	if written != len(pages) { return }
	doc.page_index, doc.page_ancestors = pages, ancestors
}

@(private)
indexed_page :: proc(doc: ^Document, page: i64) -> (ref: Obj_Ref, attrs: Inherited_Attrs, err: Error) {
	item := doc.page_index[page]
	ref = Obj_Ref{num = item.num}
	// Walk from leaf to root. Descendant values override each parent.
	for {
		node := load_pages_node(doc, Obj_Ref{num = item.num}) or_return
		combined := node.attrs
		merge_inherited_attrs(&combined, attrs)
		attrs = combined
		if item.ancestor == 0 { break }
		item = doc.page_ancestors[item.ancestor-1]
	}
	return ref, attrs, .None
}

@(private)
build_page_links :: proc(doc: ^Document) {
	doc.index_attempted = true
	if doc.security.enabled || doc.pages_root.gen != 0 || len(doc.xref_sections) != 1 ||
	   (doc.src.kind != .Slice && doc.src.owns_file == nil) { return }
	sec := &doc.xref_sections[0]
	if sec.kind != .Stream || len(sec.stm_ranges) != 1 || sec.stm_ranges[0].first_obj != 0 { return }
	n := int(sec.stm_ranges[0].count)
	if n == 0 || n > 4*1024*1024 { return }
	// Release the entire temporary graph before allocating render surfaces.
	// Large heap frees can otherwise remain resident in allocator caches.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch, 64*1024) != nil { return }
	defer virtual.arena_destroy(&scratch)
	context.allocator = virtual.arena_allocator(&scratch)
	seen := make([]bool, n)
	defer delete(seen)
	streams := make([dynamic]u32, 0, 128)
	defer delete(streams)
	for i in 0..<n {
		e, err := decode_xref_stream_entry(sec, i, doc.src.size)
		if err != .None { return }
		if e.kind == .Compressed && e.offset > 0 && e.offset < i64(n) && !seen[e.offset] {
			seen[e.offset] = true
			append(&streams, u32(e.offset))
			if len(streams) > 8192 { return }
		}
	}
	if len(streams) < 2 { return }
	links, alloc_err := make([]Page_Link, n)
	if alloc_err != nil { return }
	jobs: [6]Index_Work
	workers: [6]^thread.Thread
	nw := min(len(jobs), len(streams), max(1, os.get_processor_core_count()))
	for i in 0..<nw {
		jobs[i] = {doc, streams[:], links, i, nw}
		workers[i] = thread.create_and_start_with_data(&jobs[i], index_streams)
	}
	for worker in workers[:nw] {
		thread.join(worker)
		thread.destroy(worker)
	}
	compact_page_links(doc, links)
}
