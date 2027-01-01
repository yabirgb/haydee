package haydee_common

import "core:mem"
import "core:mem/virtual"
import "core:sync"

// Default hard memory budgets per ADR-002.
DEFAULT_DOCUMENT_INDEX_BUDGET  :: 16 * mem.Megabyte
DEFAULT_SESSION_CACHE_BUDGET   :: 64 * mem.Megabyte
DEFAULT_PAGE_IR_BUDGET         :: 256 * mem.Megabyte
DEFAULT_WORKER_BAND_BUDGET     :: 4 * mem.Megabyte
DEFAULT_STREAM_CHUNK_THRESHOLD :: 4 * mem.Megabyte

// Bounded_Arena wraps core:mem/virtual.Arena with an explicit hard byte budget
// enforced down to the exact byte (including alignment padding).
Bounded_Arena :: struct {
	arena:         virtual.Arena,
	budget_bytes:  uint,
	peak_used:     uint,
	alloc_count:   u64,
	oom_count:     u64,
	single_thread: bool,
	mutex:         sync.Mutex,
}

Arena_Temp :: struct {
	owner: ^Bounded_Arena,
	temp:  virtual.Arena_Temp,
}

// Initializes a bounded static virtual-memory arena.
// Virtual address space is reserved up front while physical pages are committed incrementally.
// A zero budget succeeds and rejects any non-zero allocation with .Out_Of_Memory.
@(require_results)
bounded_arena_init :: proc(
	a: ^Bounded_Arena,
	budget_bytes: uint,
	commit_size: uint = 0,
	single_thread := false,
) -> mem.Allocator_Error {
	a^ = {}
	a.budget_bytes  = budget_bytes
	a.single_thread = single_thread

	if budget_bytes == 0 {
		return nil
	}

	page_size := uint(mem.PAGE_SIZE)
	reserve_size := max(budget_bytes, page_size)
	commit := commit_size if commit_size > 0 else min(reserve_size, uint(64 * mem.Kilobyte))
	commit = min(commit, reserve_size)

	if err := virtual.arena_init_static(&a.arena, reserved = reserve_size, commit_size = commit); err != nil {
		a.budget_bytes = 0
		return err
	}
	if single_thread {
		a.arena.flags += {.Single_Thread}
	}
	return nil
}

bounded_arena_destroy :: proc(a: ^Bounded_Arena) {
	if a == nil {
		return
	}
	if a.arena.curr_block != nil {
		virtual.arena_destroy(&a.arena)
	}
	a^ = {}
}

// Resets all allocations in O(1) while retaining the virtual reservation and telemetry.
bounded_arena_reset :: proc(a: ^Bounded_Arena) {
	if a == nil {
		return
	}
	if !a.single_thread {
		sync.mutex_lock(&a.mutex)
	}
	defer if !a.single_thread {
		sync.mutex_unlock(&a.mutex)
	}
	if a.arena.curr_block != nil {
		virtual.arena_free_all(&a.arena)
	}
}

// Releases unused committed physical pages above `keep` bytes back to the OS.
bounded_arena_trim :: proc(a: ^Bounded_Arena, keep: uint = 0) -> uint {
	if a == nil || a.arena.curr_block == nil {
		return 0
	}
	if !a.single_thread {
		sync.mutex_lock(&a.mutex)
	}
	defer if !a.single_thread {
		sync.mutex_unlock(&a.mutex)
	}
	return virtual.arena_trim(&a.arena, keep)
}

@(require_results)
bounded_arena_used :: proc(a: ^Bounded_Arena) -> uint {
	if a == nil || a.arena.curr_block == nil {
		return 0
	}
	return virtual.arena_total_used(&a.arena)
}

@(require_results)
bounded_arena_remaining :: proc(a: ^Bounded_Arena) -> uint {
	if a == nil {
		return 0
	}
	used := bounded_arena_used(a)
	if used >= a.budget_bytes {
		return 0
	}
	return a.budget_bytes - used
}

@(require_results)
bounded_arena_alloc_bytes :: proc(
	a: ^Bounded_Arena,
	size: uint,
	alignment: uint = align_of(rawptr),
	loc := #caller_location,
) -> (data: []byte, err: mem.Allocator_Error) {
	if a == nil {
		return nil, .Invalid_Pointer
	}
	if size == 0 {
		return nil, nil
	}
	eff_align := max(alignment, uint(1))
	if (eff_align & (eff_align - 1)) != 0 {
		return nil, .Invalid_Argument
	}

	if !a.single_thread {
		sync.mutex_lock(&a.mutex)
	}
	defer if !a.single_thread {
		sync.mutex_unlock(&a.mutex)
	}

	if a.budget_bytes == 0 || a.arena.curr_block == nil {
		a.oom_count += 1
		return nil, .Out_Of_Memory
	}

	used := virtual.arena_total_used(&a.arena)
	min_next, add_ok := checked_add(used, size)
	if !add_ok || min_next > a.budget_bytes {
		a.oom_count += 1
		return nil, .Out_Of_Memory
	}

	worst_next, worst_ok := checked_add(min_next, eff_align - 1)
	if worst_ok && worst_next <= a.budget_bytes {
		data, err = virtual.arena_alloc(&a.arena, size, eff_align, loc)
		if err != nil {
			a.oom_count += 1
			return nil, err
		}
	} else {
		// Near the exact budget boundary: guard against alignment padding pushing past budget_bytes.
		temp := virtual.arena_temp_begin(&a.arena, loc)
		data, err = virtual.arena_alloc(&a.arena, size, eff_align, loc)
		if err != nil {
			virtual.arena_temp_end(temp, loc)
			a.oom_count += 1
			return nil, err
		}
		after := virtual.arena_total_used(&a.arena)
		if after > a.budget_bytes {
			virtual.arena_temp_end(temp, loc)
			a.oom_count += 1
			return nil, .Out_Of_Memory
		}
		virtual.arena_temp_ignore(temp, loc)
	}

	a.alloc_count += 1
	after_used := virtual.arena_total_used(&a.arena)
	if after_used > a.peak_used {
		a.peak_used = after_used
	}
	return data, nil
}

@(require_results)
bounded_arena_resize_bytes :: proc(
	a: ^Bounded_Arena,
	old_memory: rawptr,
	old_size, new_size, alignment: uint,
	loc := #caller_location,
) -> (data: []byte, err: mem.Allocator_Error) {
	if a == nil {
		return nil, .Invalid_Pointer
	}
	if old_memory == nil {
		return bounded_arena_alloc_bytes(a, new_size, alignment, loc)
	}
	if new_size == 0 {
		return nil, .Mode_Not_Implemented
	}
	eff_align := max(alignment, uint(1))
	if (eff_align & (eff_align - 1)) != 0 {
		return nil, .Invalid_Argument
	}

	if !a.single_thread {
		sync.mutex_lock(&a.mutex)
	}
	defer if !a.single_thread {
		sync.mutex_unlock(&a.mutex)
	}

	if a.budget_bytes == 0 || a.arena.curr_block == nil {
		a.oom_count += 1
		return nil, .Out_Of_Memory
	}

	valloc := virtual.arena_allocator(&a.arena)

	if new_size <= old_size && (uintptr(old_memory) & uintptr(eff_align - 1)) == 0 {
		return valloc.procedure(valloc.data, .Resize, int(new_size), int(eff_align), old_memory, int(old_size), loc)
	}

	used := virtual.arena_total_used(&a.arena)
	if new_size > old_size {
		delta := new_size - old_size
		min_next, ok_delta := checked_add(used, delta)
		if !ok_delta || min_next > a.budget_bytes {
			a.oom_count += 1
			return nil, .Out_Of_Memory
		}
	}

	// Non-tail resize can allocate a fresh `new_size` block; guard with a watermark when close to budget.
	worst_next, worst_ok := checked_add(used, new_size)
	if worst_ok {
		worst_next, worst_ok = checked_add(worst_next, eff_align - 1)
	}
	if worst_ok && worst_next <= a.budget_bytes {
		data, err = valloc.procedure(valloc.data, .Resize, int(new_size), int(eff_align), old_memory, int(old_size), loc)
		if err != nil {
			a.oom_count += 1
			return nil, err
		}
	} else {
		temp := virtual.arena_temp_begin(&a.arena, loc)
		data, err = valloc.procedure(valloc.data, .Resize, int(new_size), int(eff_align), old_memory, int(old_size), loc)
		if err != nil {
			virtual.arena_temp_end(temp, loc)
			a.oom_count += 1
			return nil, err
		}
		after := virtual.arena_total_used(&a.arena)
		if after > a.budget_bytes {
			virtual.arena_temp_end(temp, loc)
			a.oom_count += 1
			return nil, .Out_Of_Memory
		}
		virtual.arena_temp_ignore(temp, loc)
	}

	a.alloc_count += 1
	after_used := virtual.arena_total_used(&a.arena)
	if after_used > a.peak_used {
		a.peak_used = after_used
	}
	return data, nil
}

@(require_results)
bounded_arena_allocator :: proc(a: ^Bounded_Arena) -> mem.Allocator {
	return mem.Allocator{
		procedure = bounded_arena_allocator_proc,
		data      = a,
	}
}

bounded_arena_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> (data: []byte, err: mem.Allocator_Error) {
	a := (^Bounded_Arena)(allocator_data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size < 0 || alignment < 0 {
			return nil, .Invalid_Argument
		}
		return bounded_arena_alloc_bytes(a, uint(size), uint(alignment), location)
	case .Free:
		return nil, .Mode_Not_Implemented
	case .Free_All:
		bounded_arena_reset(a)
		return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		if size < 0 || old_size < 0 || alignment < 0 {
			return nil, .Invalid_Argument
		}
		return bounded_arena_resize_bytes(a, old_memory, uint(old_size), uint(size), uint(alignment), location)
	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free_All, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, .Mode_Not_Implemented
}

@(require_results)
arena_temp_begin :: proc(a: ^Bounded_Arena, loc := #caller_location) -> Arena_Temp {
	return Arena_Temp{
		owner = a,
		temp  = virtual.arena_temp_begin(&a.arena, loc),
	}
}

arena_temp_end :: proc(t: Arena_Temp, loc := #caller_location) {
	if t.owner == nil {
		return
	}
	virtual.arena_temp_end(t.temp, loc)
}

@(require_results)
arena_new :: proc(a: ^Bounded_Arena, $T: typeid, loc := #caller_location) -> (ptr: ^T, err: mem.Allocator_Error) {
	data := bounded_arena_alloc_bytes(a, size_of(T), align_of(T), loc) or_return
	return (^T)(raw_data(data)), nil
}

@(require_results)
arena_make_slice :: proc(a: ^Bounded_Arena, $T: typeid/[]$E, count: int, loc := #caller_location) -> (res: T, err: mem.Allocator_Error) {
	if count < 0 {
		return nil, .Invalid_Argument
	}
	if count == 0 {
		return nil, nil
	}
	total_bytes, ok := checked_mul(uint(size_of(E)), uint(count))
	if !ok {
		return nil, .Out_Of_Memory
	}
	data := bounded_arena_alloc_bytes(a, total_bytes, align_of(E), loc) or_return
	return ([^]E)(raw_data(data))[:count], nil
}

@(require_results)
arena_clone_bytes :: proc(a: ^Bounded_Arena, src: []byte, loc := #caller_location) -> (res: []byte, err: mem.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	dst := bounded_arena_alloc_bytes(a, uint(len(src)), 1, loc) or_return
	copy(dst, src)
	return dst, nil
}

@(require_results)
arena_clone_string :: proc(a: ^Bounded_Arena, s: string, loc := #caller_location) -> (res: string, err: mem.Allocator_Error) {
	if len(s) == 0 {
		return "", nil
	}
	dst := arena_clone_bytes(a, transmute([]byte)s, loc) or_return
	return string(dst), nil
}

// -----------------------------------------------------------------------------
// Role-specific Bounded Arenas (ADR-002)
// -----------------------------------------------------------------------------

// Arena 1: Document_Index_Arena — sparse XRef tables, document metadata, and
// fixed-budget ancestor path caches for O(1) opening of up to 1M+ page PDFs.
Document_Index_Arena :: struct {
	base: Bounded_Arena,
}

@(require_results)
doc_index_arena_init :: proc(a: ^Document_Index_Arena, budget_bytes: uint = DEFAULT_DOCUMENT_INDEX_BUDGET) -> mem.Allocator_Error {
	return bounded_arena_init(&a.base, budget_bytes, single_thread = false)
}

doc_index_arena_destroy :: proc(a: ^Document_Index_Arena) {
	bounded_arena_destroy(&a.base)
}

doc_index_arena_reset :: proc(a: ^Document_Index_Arena) {
	bounded_arena_reset(&a.base)
}

@(require_results)
doc_index_arena_allocator :: proc(a: ^Document_Index_Arena) -> mem.Allocator {
	return bounded_arena_allocator(&a.base)
}

@(require_results)
doc_index_arena_used :: proc(a: ^Document_Index_Arena) -> uint {
	return bounded_arena_used(&a.base)
}

@(require_results)
doc_index_arena_remaining :: proc(a: ^Document_Index_Arena) -> uint {
	return bounded_arena_remaining(&a.base)
}

// Arena 3: Page_IR_Arena — compact spatial Display Ledger for the active page.
// Streams larger than `chunk_threshold_bytes` trigger chunked execution.
Page_IR_Arena :: struct {
	base:                  Bounded_Arena,
	chunk_threshold_bytes: uint,
}

@(require_results)
page_ir_arena_init :: proc(
	a: ^Page_IR_Arena,
	budget_bytes: uint = DEFAULT_PAGE_IR_BUDGET,
	chunk_threshold_bytes: uint = DEFAULT_STREAM_CHUNK_THRESHOLD,
) -> mem.Allocator_Error {
	commit := min(budget_bytes, uint(64 * mem.Kilobyte)) if budget_bytes > 0 else 0
	if err := bounded_arena_init(&a.base, budget_bytes, commit_size = commit, single_thread = false); err != nil {
		return err
	}
	a.chunk_threshold_bytes = chunk_threshold_bytes
	return nil
}

page_ir_arena_destroy :: proc(a: ^Page_IR_Arena) {
	bounded_arena_destroy(&a.base)
	a.chunk_threshold_bytes = 0
}

page_ir_arena_reset :: proc(a: ^Page_IR_Arena) {
	bounded_arena_reset(&a.base)
}

page_ir_arena_trim :: proc(a: ^Page_IR_Arena, keep: uint = 0) -> uint {
	return bounded_arena_trim(&a.base, keep)
}

@(require_results)
page_ir_arena_allocator :: proc(a: ^Page_IR_Arena) -> mem.Allocator {
	return bounded_arena_allocator(&a.base)
}

@(require_results)
page_ir_arena_used :: proc(a: ^Page_IR_Arena) -> uint {
	return bounded_arena_used(&a.base)
}

@(require_results)
page_ir_arena_remaining :: proc(a: ^Page_IR_Arena) -> uint {
	return bounded_arena_remaining(&a.base)
}

// Arena 4: Worker_Band_Arena — thread-local L2/L3-sized scratch arena reset in O(1)
// between horizontal raster bands.
Worker_Band_Arena :: struct {
	base: Bounded_Arena,
}

@(require_results)
worker_band_arena_init :: proc(a: ^Worker_Band_Arena, budget_bytes: uint = DEFAULT_WORKER_BAND_BUDGET) -> mem.Allocator_Error {
	commit := min(budget_bytes, uint(256 * mem.Kilobyte)) if budget_bytes > 0 else 0
	return bounded_arena_init(&a.base, budget_bytes, commit_size = commit, single_thread = true)
}

worker_band_arena_destroy :: proc(a: ^Worker_Band_Arena) {
	bounded_arena_destroy(&a.base)
}

worker_band_arena_reset :: proc(a: ^Worker_Band_Arena) {
	bounded_arena_reset(&a.base)
}

@(require_results)
worker_band_arena_allocator :: proc(a: ^Worker_Band_Arena) -> mem.Allocator {
	return bounded_arena_allocator(&a.base)
}

@(require_results)
worker_band_arena_used :: proc(a: ^Worker_Band_Arena) -> uint {
	return bounded_arena_used(&a.base)
}

@(require_results)
worker_band_arena_remaining :: proc(a: ^Worker_Band_Arena) -> uint {
	return bounded_arena_remaining(&a.base)
}
