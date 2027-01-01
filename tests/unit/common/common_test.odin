package test_haydee_common

import "core:bytes"
import "core:io"
import "core:math"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"

import common "../../../src/common"

// -----------------------------------------------------------------------------
// Checked Integer Math Tests
// -----------------------------------------------------------------------------

@(test)
test_checked_add_sub_mul_div :: proc(t: ^testing.T) {
	// Unsigned add/sub/mul
	v_u64, ok1 := common.checked_add(max(u64) - 5, u64(5))
	testing.expect(t, ok1 && v_u64 == max(u64))

	_, ok2 := common.checked_add(max(u64), u64(1))
	testing.expect(t, !ok2)

	v_sub, ok3 := common.checked_sub(u64(10), u64(10))
	testing.expect(t, ok3 && v_sub == 0)

	_, ok4 := common.checked_sub(u64(5), u64(6))
	testing.expect(t, !ok4)

	v_mul, ok5 := common.checked_mul(u32(65535), u32(65535))
	testing.expect(t, ok5 && v_mul == 4_294_836_225)

	_, ok6 := common.checked_mul(u32(65536), u32(65536))
	testing.expect(t, !ok6)

	// Signed add/sub/mul/div
	_, ok7 := common.checked_add(max(i64), i64(1))
	testing.expect(t, !ok7)

	_, ok8 := common.checked_sub(min(i64), i64(1))
	testing.expect(t, !ok8)

	_, ok9 := common.checked_mul(min(i64), i64(-1))
	testing.expect(t, !ok9)

	_, ok10 := common.checked_div(i64(42), i64(0))
	testing.expect(t, !ok10)

	_, ok11 := common.checked_div(min(i64), i64(-1))
	testing.expect(t, !ok11)

	q, ok12 := common.checked_div(i64(-42), i64(6))
	testing.expect(t, ok12 && q == -7)
}

@(test)
test_checked_cast_align_and_image_size :: proc(t: ^testing.T) {
	c1, ok1 := common.checked_cast(u32, i64(4_000_000_000))
	testing.expect(t, ok1 && c1 == 4_000_000_000)

	_, ok2 := common.checked_cast(u32, i64(-1))
	testing.expect(t, !ok2)

	_, ok3 := common.checked_cast(i32, u64(max(i32)) + 1)
	testing.expect(t, !ok3)

	c4, ok4 := common.checked_cast(i16, i64(-32768))
	testing.expect(t, ok4 && c4 == -32768)

	_, ok5 := common.checked_cast(i16, i64(-32769))
	testing.expect(t, !ok5)

	aligned, ok6 := common.checked_align_up(u64(13), u64(16))
	testing.expect(t, ok6 && aligned == 16)

	_, ok7 := common.checked_align_up(u64(13), u64(12)) // non power of two
	testing.expect(t, !ok7)

	_, ok8 := common.checked_align_up(max(u64), u64(16))
	testing.expect(t, !ok8)

	// 1-bit packed image row rounding
	img1, ok9 := common.checked_image_byte_size(9, 4, 1, 1)
	testing.expect(t, ok9 && img1 == 8)

	// Giant image > 2^31 pixels fits cleanly in u64
	img_huge, ok10 := common.checked_image_byte_size(100_000, 100_000, 3, 8)
	testing.expect(t, ok10 && img_huge == 30_000_000_000)

	// Overflowing dimensions
	_, ok11 := common.checked_image_byte_size(max(u64) / 2, 100, 4, 8)
	testing.expect(t, !ok11)

	_, ok12 := common.checked_image_byte_size(0, 100, 3, 8)
	testing.expect(t, !ok12)
}

// -----------------------------------------------------------------------------
// Geometry Tests (f64 Matrix & Rect)
// -----------------------------------------------------------------------------

@(test)
test_geom_matrix_and_rect :: proc(t: ^testing.T) {
	// Verify PDF row-vector concatenation: mat_mul(local, parent) applies local first, then parent.
	tr := common.mat_translate(10, 0)
	sc := common.mat_scale(2, 3)
	m  := common.mat_mul(tr, sc)
	p  := common.mat_transform_point(m, common.Vec2{1, 4})
	testing.expect(t, abs(p.x - 22.0) < 1e-12 && abs(p.y - 12.0) < 1e-12)

	// Rotation 90 deg + inverse roundtrip
	rot := common.mat_mul(common.mat_rotate(math.PI / 2.0), common.mat_translate(5, -7))
	inv, inv_ok := common.mat_invert(rot)
	testing.expect(t, inv_ok)
	orig := common.Vec2{3.25, -9.5}
	rt := common.mat_transform_point(inv, common.mat_transform_point(rot, orig))
	testing.expect(t, abs(rt.x - orig.x) < 1e-11 && abs(rt.y - orig.y) < 1e-11)

	// Band-relative origin shifting preserves precision for large translations (ADR-005).
	huge := common.mat_translate(1e12 + 12.5, 1e12 + 4.25)
	rel := common.mat_relative_to_origin(huge, 1e12, 1e12)
	rp := common.mat_transform_point(rel, common.Vec2{1.0, 2.0})
	testing.expect(t, abs(rp.x - 13.5) < 1e-12 && abs(rp.y - 6.25) < 1e-12)

	// Singular & NaN matrices must fail inversion cleanly
	_, sing_ok := common.mat_invert(common.Matrix{1, 2, 2, 4, 0, 0})
	testing.expect(t, !sing_ok)

	_, nan_ok := common.mat_invert(common.Matrix{math.nan_f64(), 0, 0, 1, 0, 0})
	testing.expect(t, !nan_ok)

	// Rect operations & culling
	r1 := common.rect_from_xywh(10, 20, -5, 15) // negative width normalized to [5..10]
	testing.expect(t, abs(r1.x0 - 5) < 1e-12 && abs(r1.x1 - 10) < 1e-12)
	r2 := common.Rect{8, 25, 20, 40}
	inter := common.rect_intersect(r1, r2)
	testing.expect(t, common.rect_intersects(r1, r2))
	testing.expect(t, abs(inter.x0 - 8) < 1e-12 && abs(inter.x1 - 10) < 1e-12)
	testing.expect(t, abs(inter.y0 - 25) < 1e-12 && abs(inter.y1 - 35) < 1e-12)

	disjoint := common.rect_intersect(r1, common.Rect{100, 100, 110, 110})
	testing.expect(t, common.rect_is_empty(disjoint))

	nan_rect := common.rect_normalize(common.Rect{0, 0, math.nan_f64(), 10})
	testing.expect(t, common.rect_is_empty(nan_rect))
	testing.expect(t, !common.rect_intersects(nan_rect, r1))

	// Transform rect through 45-degree rotation expands AABB symmetrically
	unit := common.Rect{-1, -1, 1, 1}
	tr_box := common.rect_transform(common.mat_rotate(math.PI / 4.0), unit)
	s2 := math.SQRT_TWO
	testing.expect(t, abs(tr_box.x0 + s2) < 1e-12 && abs(tr_box.x1 - s2) < 1e-12)
}

// -----------------------------------------------------------------------------
// Bounded Arenas Tests (4 Arenas per ADR-002)
// -----------------------------------------------------------------------------

@(test)
test_bounded_arenas_budget_and_reset :: proc(t: ^testing.T) {
	// Zero-budget arena rejects non-zero allocations cleanly
	zero_a: common.Bounded_Arena
	testing.expect(t, common.bounded_arena_init(&zero_a, 0) == nil)
	defer common.bounded_arena_destroy(&zero_a)
	_, zerr := common.bounded_arena_alloc_bytes(&zero_a, 1, 1)
	testing.expect(t, zerr == .Out_Of_Memory)
	testing.expect(t, zero_a.oom_count == 1)

	// Sub-page exact byte budget (e.g. 256 bytes) enforced strictly despite OS page granularity
	small: common.Bounded_Arena
	testing.expect(t, common.bounded_arena_init(&small, 256, single_thread = true) == nil)
	defer common.bounded_arena_destroy(&small)

	b1, err1 := common.bounded_arena_alloc_bytes(&small, 128, 8)
	testing.expect(t, err1 == nil && len(b1) == 128)
	b2, err2 := common.bounded_arena_alloc_bytes(&small, 128, 8)
	testing.expect(t, err2 == nil && len(b2) == 128)
	testing.expect(t, common.bounded_arena_used(&small) == 256)
	testing.expect(t, common.bounded_arena_remaining(&small) == 0)

	// Next byte must fail cleanly with .Out_Of_Memory
	_, err3 := common.bounded_arena_alloc_bytes(&small, 1, 1)
	testing.expect(t, err3 == .Out_Of_Memory)

	// Alignment padding near budget edge must not overrun budget_bytes
	common.bounded_arena_reset(&small)
	testing.expect(t, common.bounded_arena_used(&small) == 0)
	_, err_align_base := common.bounded_arena_alloc_bytes(&small, 64, 32)
	testing.expect(t, err_align_base == nil)
	_, err_misalign := common.bounded_arena_alloc_bytes(&small, 1, 1)
	testing.expect(t, err_misalign == nil)
	used_before_edge := common.bounded_arena_used(&small)
	rem_before_edge := common.bounded_arena_remaining(&small)
	// Next 32-aligned alloc pays 31 bytes of padding, so requesting rem - 10 must reject and roll back cleanly.
	_, err4 := common.bounded_arena_alloc_bytes(&small, rem_before_edge - 10, 32)
	testing.expect(t, err4 == .Out_Of_Memory)
	testing.expect(t, common.bounded_arena_used(&small) == used_before_edge)

	// Resize via mem.Allocator interface must respect budget_bytes too
	alloc := common.bounded_arena_allocator(&small)
	common.bounded_arena_reset(&small)
	arr := make([dynamic]u8, 0, 64, alloc)
	for i in 0..<256 {
		_, aerr := append(&arr, u8(i))
		if aerr != nil {
			testing.expect(t, common.bounded_arena_used(&small) <= 256)
			break
		}
	}
	testing.expect(t, common.bounded_arena_used(&small) <= 256)

	// Role arenas: Document_Index_Arena, Page_IR_Arena, Worker_Band_Arena
	doc_a: common.Document_Index_Arena
	testing.expect(t, common.doc_index_arena_init(&doc_a, 4096) == nil)
	defer common.doc_index_arena_destroy(&doc_a)

	page_a: common.Page_IR_Arena
	testing.expect(t, common.page_ir_arena_init(&page_a, 8192, 1024) == nil)
	defer common.page_ir_arena_destroy(&page_a)

	band_a: common.Worker_Band_Arena
	testing.expect(t, common.worker_band_arena_init(&band_a, 4096) == nil)
	defer common.worker_band_arena_destroy(&band_a)

	s_doc, derr := common.arena_make_slice(&doc_a.base, []u64, 100)
	testing.expect(t, derr == nil && len(s_doc) == 100)

	tmp := common.arena_temp_begin(&page_a.base)
	s_tmp, terr := common.arena_make_slice(&page_a.base, []u64, 512)
	testing.expect(t, terr == nil && len(s_tmp) == 512)
	used_during := common.page_ir_arena_used(&page_a)
	common.arena_temp_end(tmp)
	testing.expect(t, common.page_ir_arena_used(&page_a) < used_during)

	// Band arena O(1) reset across 100 bands
	first_band_used := uint(0)
	for iter in 0..<100 {
		common.worker_band_arena_reset(&band_a)
		slice, berr := common.bounded_arena_alloc_bytes(&band_a.base, 2048, 16)
		testing.expect(t, berr == nil && len(slice) == 2048)
		u := common.worker_band_arena_used(&band_a)
		if iter == 0 {
			first_band_used = u
		} else {
			testing.expect(t, u == first_band_used)
		}
	}
	testing.expect(t, first_band_used >= 2048 && first_band_used <= 2048 + 15)
}

// -----------------------------------------------------------------------------
// Session_Resource_Cache (Byte-Cost LRU) Tests
// -----------------------------------------------------------------------------

Evict_Log :: struct {
	count:      int,
	freed_bytes: uint,
	last_id:    u64,
}

@(test)
test_session_resource_cache_lru_and_leaks :: proc(t: ^testing.T) {
	cache: common.Session_Resource_Cache
	testing.expect(t, common.session_cache_init(&cache, max_bytes = 100, max_entries = 16) == nil)
	defer common.session_cache_destroy(&cache)

	k1 := common.Resource_Key{kind = .Font, doc_id = 1, object_id = 1}
	k2 := common.Resource_Key{kind = .Font, doc_id = 1, object_id = 2}
	k3 := common.Resource_Key{kind = .CMap, doc_id = 1, object_id = 3}

	evict_log := Evict_Log{}
	on_evict :: proc(key: common.Resource_Key, payload: rawptr, cost: uint, ctx: rawptr) {
		_ = payload
		log := (^Evict_Log)(ctx)
		log.count += 1
		log.freed_bytes += cost
		log.last_id = key.object_id
	}

	testing.expect(t, common.session_cache_put(&cache, k1, rawptr(uintptr(1)), 60, on_evict, &evict_log))
	testing.expect(t, common.session_cache_put(&cache, k2, rawptr(uintptr(2)), 40, on_evict, &evict_log))
	testing.expect(t, common.session_cache_stats(&cache).used_bytes == 100)

	// Touch k1 so k2 becomes LRU
	p1, c1, hit1 := common.session_cache_get(&cache, k1)
	testing.expect(t, hit1 && p1 == rawptr(uintptr(1)) && c1 == 60)

	// Inserting k3 (30 bytes) must evict k2 (LRU), keeping k1!
	testing.expect(t, common.session_cache_put(&cache, k3, rawptr(uintptr(3)), 30, on_evict, &evict_log))
	testing.expect(t, evict_log.count == 1 && evict_log.last_id == 2 && evict_log.freed_bytes == 40)
	testing.expect(t, common.session_cache_stats(&cache).used_bytes == 90)

	_, _, hit2 := common.session_cache_get(&cache, k2)
	testing.expect(t, !hit2)

	// Reject oversized item without evicting existing valid entries
	k_huge := common.Resource_Key{kind = .Image, doc_id = 1, object_id = 99}
	testing.expect(t, !common.session_cache_put(&cache, k_huge, nil, 101))
	testing.expect(t, common.session_cache_stats(&cache).used_bytes == 90)
	_, _, still_here := common.session_cache_get(&cache, k1)
	testing.expect(t, still_here)

	// Byte-owned put_bytes + overwrite + copy_bytes
	k4 := common.Resource_Key{kind = .ICC_Profile, doc_id = 2, object_id = 10}
	_, ok_pb1 := common.session_cache_put_bytes(&cache, k4, []u8{1, 2, 3, 4, 5})
	testing.expect(t, ok_pb1)
	_, ok_pb2 := common.session_cache_put_bytes(&cache, k4, []u8{9, 8, 7})
	testing.expect(t, ok_pb2)

	copied, ok_cb := common.session_cache_copy_bytes(&cache, k4)
	testing.expect(t, ok_cb && bytes.equal(copied, []u8{9, 8, 7}))
	delete(copied)

	// 0-byte entry spam bounded by max_entries without unbounded memory growth
	for i in u64(0)..<100 {
		kz := common.Resource_Key{kind = .Generic, doc_id = 9, object_id = i}
		testing.expect(t, common.session_cache_put(&cache, kz, nil, 0))
	}
	testing.expect(t, common.session_cache_stats(&cache).entry_count <= 16)
}

Cache_Worker_Data :: struct {
	cache: ^common.Session_Resource_Cache,
	tid:   u64,
}

@(test)
test_session_cache_concurrent :: proc(t: ^testing.T) {
	cache: common.Session_Resource_Cache
	testing.expect(t, common.session_cache_init(&cache, max_bytes = 2048, max_entries = 64) == nil)
	defer common.session_cache_destroy(&cache)

	worker :: proc(th: ^thread.Thread) {
		wd := (^Cache_Worker_Data)(th.data)
		buf := [64]u8{}
		for i in u64(0)..<200 {
			buf[0] = u8(i)
			key := common.Resource_Key{kind = .Glyph_Outline, doc_id = wd.tid, object_id = i % 30}
			_, _ = common.session_cache_put_bytes(wd.cache, key, buf[:])
			if out, ok := common.session_cache_copy_bytes(wd.cache, key); ok {
				delete(out)
			}
		}
	}

	THREADS :: 4
	data: [THREADS]Cache_Worker_Data
	threads: [THREADS]^thread.Thread
	for i in 0..<THREADS {
		data[i] = Cache_Worker_Data{cache = &cache, tid = u64(i + 1)}
		threads[i] = thread.create(worker)
		threads[i].data = &data[i]
		thread.start(threads[i])
	}
	for i in 0..<THREADS {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	stats := common.session_cache_stats(&cache)
	testing.expect(t, stats.used_bytes <= 2048)
	testing.expect(t, stats.entry_count <= 64)
}

// -----------------------------------------------------------------------------
// Budget_Reader Tests (Expansion Bombs, Ratios, Token Caps)
// -----------------------------------------------------------------------------

@(test)
test_budget_reader_slice_stream_and_bombs :: proc(t: ^testing.T) {
	payload := [?]u8{'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H'}

	// Exact output budget passes cleanly with .EOF
	br_exact: common.Budget_Reader
	common.budget_reader_init_slice(&br_exact, payload[:], max_output_bytes = 8)
	out_buf: [16]u8
	n1, err1 := common.budget_reader_read_output(&br_exact, out_buf[:4])
	testing.expect(t, err1 == .None && n1 == 4)
	n2, err2 := common.budget_reader_read_output(&br_exact, out_buf[4:8])
	testing.expect(t, err2 == .None && n2 == 4)
	n3, err3 := common.budget_reader_read_output(&br_exact, out_buf[:])
	testing.expect(t, err3 == .EOF && n3 == 0)

	// 1 byte over budget trips .Output_Budget_Exceeded and latches
	br_over: common.Budget_Reader
	common.budget_reader_init_slice(&br_over, payload[:], max_output_bytes = 7)
	n4, err4 := common.budget_reader_read_output(&br_over, out_buf[:])
	testing.expect(t, err4 == .None && n4 == 7)
	_, err5 := common.budget_reader_read_output(&br_over, out_buf[:])
	testing.expect(t, err5 == .Output_Budget_Exceeded)
	_, err6 := common.budget_reader_read_output(&br_over, out_buf[:])
	testing.expect(t, err6 == .Output_Budget_Exceeded)

	// Codec expansion ratio + input cap + io.Reader adapter
	compressed := [?]u8{1, 2, 3, 4}
	br_codec: common.Budget_Reader
	common.budget_reader_init_slice(
		&br_codec,
		compressed[:],
		max_output_bytes = 1_000_000,
		max_input_bytes = 4,
		max_tokens = 3,
		max_expansion_ratio = 10,
		expansion_slack = 0,
	)

	r := common.budget_reader_to_io_reader(&br_codec)
	in_buf: [2]u8
	rn, r_err := io.read(r, in_buf[:])
	testing.expect(t, r_err == nil && rn == 2)

	// Input = 2, ratio = 10 -> allowed = 20 bytes
	testing.expect(t, common.budget_reader_consume_output(&br_codec, 20) == .None)
	testing.expect(t, common.budget_reader_consume_output(&br_codec, 1) == .Expansion_Ratio_Exceeded)

	// Token budget enforcement
	br_tok: common.Budget_Reader
	common.budget_reader_init_slice(&br_tok, compressed[:], max_output_bytes = 1024, max_tokens = 2)
	testing.expect(t, common.budget_reader_consume_tokens(&br_tok) == .None)
	testing.expect(t, common.budget_reader_consume_tokens(&br_tok) == .None)
	testing.expect(t, common.budget_reader_consume_tokens(&br_tok) == .Token_Budget_Exceeded)

	// Stream-backed Budget_Reader test (exceeding max_input_bytes)
	sr: bytes.Reader
	bytes.reader_init(&sr, payload[:])
	br_stream: common.Budget_Reader
	common.budget_reader_init_stream(&br_stream, bytes.reader_to_stream(&sr), max_output_bytes = 8, max_input_bytes = 5)
	sbuf: [5]u8
	sn1, serr1 := common.budget_reader_read(&br_stream, sbuf[:])
	testing.expect(t, serr1 == .None && sn1 == 5)
	_, serr2 := common.budget_reader_read(&br_stream, sbuf[:1])
	testing.expect(t, serr2 == .Input_Budget_Exceeded)

	// Stream of exact length == max_input_bytes must finish cleanly with .EOF (direct and via io.Reader)
	sr_exact: bytes.Reader
	bytes.reader_init(&sr_exact, payload[:5])
	br_stream_exact: common.Budget_Reader
	common.budget_reader_init_stream(&br_stream_exact, bytes.reader_to_stream(&sr_exact), max_output_bytes = 8, max_input_bytes = 5)
	sn_ex1, serr_ex1 := common.budget_reader_read(&br_stream_exact, sbuf[:])
	testing.expect(t, serr_ex1 == .None && sn_ex1 == 5)
	sn_ex2, serr_ex2 := common.budget_reader_read(&br_stream_exact, sbuf[:1])
	testing.expect(t, serr_ex2 == .EOF && sn_ex2 == 0)
	testing.expect(t, br_stream_exact.tripped == .None)

	sr_io: bytes.Reader
	bytes.reader_init(&sr_io, payload[:])
	br_io: common.Budget_Reader
	common.budget_reader_init_stream(&br_io, bytes.reader_to_stream(&sr_io), max_output_bytes = 8, max_input_bytes = 8)
	io_r := common.budget_reader_to_io_reader(&br_io)
	all_buf: [16]u8
	total := 0
	for {
		rn_io, rerr_io := io.read(io_r, all_buf[total:total+3])
		total += rn_io
		if rerr_io == .EOF {
			break
		}
		testing.expect(t, rerr_io == nil)
	}
	testing.expect(t, total == 8 && bytes.equal(all_buf[:8], payload[:]))

	// Verify sync import is exercised cleanly for -vet
	_ = mem.Kilobyte
	_ = sync.Mutex{}
}

@(test)
test_rect_normalize_preserves_empty :: proc(t: ^testing.T) {
	norm_empty := common.rect_normalize(common.RECT_EMPTY)
	testing.expect(t, common.rect_is_empty(norm_empty))
	testing.expect(t, !common.rect_intersects(norm_empty, common.Rect{0, 0, 100, 100}))

	swapped := common.rect_normalize(common.Rect{50, 70, 10, 20})
	testing.expect_value(t, swapped, common.Rect{10, 20, 50, 70})
}
