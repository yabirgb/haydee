package haydee_pdf

import "core:mem"
import "core:mem/virtual"
import "core:os"

source_from_bytes :: proc(data: []u8) -> Source {
	return Source{
		kind = .Slice,
		data = data,
		size = i64(len(data)),
	}
}

source_from_reader_at :: proc(size: i64, proc_fn: Reader_At_Proc, ctx: rawptr, allocator := context.allocator) -> (Source, Error) {
	if size < 0 || proc_fn == nil {
		return {}, .IO_Error
	}
	slots, alloc_err := new([READER_CACHE_SLOTS]Reader_Slot, allocator)
	if alloc_err != nil {
		return {}, .Out_Of_Memory
	}
	return Source{
		kind        = .Reader_At,
		size        = size,
		reader_ctx  = ctx,
		reader_proc = proc_fn,
		slots       = slots,
	}, .None
}

@(private)
os_file_reader_at_proc :: proc(ctx: rawptr, offset: i64, dst: []u8) -> (n: int, err: Error) {
	f := (^os.File)(ctx)
	if f == nil || offset < 0 {
		return 0, .IO_Error
	}
	read_n, os_err := os.read_at(f, dst, offset)
	if os_err != nil && read_n == 0 {
		return 0, .IO_Error
	}
	return read_n, .None
}

SMALL_READ_FILE_BYTES :: 64 * 1024       // Read small files in 1 syscall instead of open+fstat+mmap+munmap
MAX_MMAP_FILE_BYTES   :: 64 * 1024 * 1024 // Avoid faulting >64 MiB files into process RSS via mmap

source_from_file :: proc(path: string, use_mmap := true, allocator := context.allocator) -> (Source, Error) {
	f, open_err := os.open(path, {.Read})
	if open_err != nil {
		return {}, .IO_Error
	}
	fsize, size_err := os.file_size(f)
	if size_err != nil || fsize < 0 {
		os.close(f)
		return {}, .IO_Error
	}

	if fsize > 0 && fsize <= SMALL_READ_FILE_BYTES {
		buf, alloc_err := mem.alloc_bytes_non_zeroed(int(fsize), 1, allocator)
		if alloc_err == nil {
			total := 0
			read_ok := true
			for total < int(fsize) {
				n, rerr := os.read_at(f, buf[total:], i64(total))
				if rerr != nil && n == 0 {
					read_ok = false
					break
				}
				if n <= 0 {
					read_ok = false
					break
				}
				total += n
			}
			if read_ok && total == int(fsize) {
				os.close(f)
				return Source{
					kind = .Slice,
					data = buf,
					size = fsize,
				}, .None
			}
		}
	}

	if use_mmap && fsize > 0 && fsize <= MAX_MMAP_FILE_BYTES {
		os.close(f)
		data, map_err := virtual.map_file(path, {.Read})
		if map_err == nil {
			return Source{
				kind      = .Slice,
				data      = data,
				size      = i64(len(data)),
				owns_mmap = true,
			}, .None
		}
		// Fallback to windowed os.read_at if mmap fails (e.g., special file)
		f, open_err = os.open(path, {.Read})
		if open_err != nil {
			return {}, .IO_Error
		}
	}

	src, err := source_from_reader_at(fsize, os_file_reader_at_proc, f, allocator)
	if err != nil {
		os.close(f)
		return {}, err
	}
	src.owns_file = f
	return src, .None
}

source_destroy :: proc(src: ^Source) {
	if src.owns_mmap && raw_data(src.data) != nil {
		virtual.unmap_file(src.data)
		src.data = nil
	}
	if src.owns_file != nil {
		os.close(src.owns_file)
		src.owns_file = nil
	}
	src.slots = nil
}

@(private)
source_fill_slot :: proc(src: ^Source, page_base: i64) -> (^Reader_Slot, Error) {
	// Pick an invalid slot or the least-recently-used slot.
	chosen := &src.slots[0]
	for i := 0; i < READER_CACHE_SLOTS; i += 1 {
		slot := &src.slots[i]
		if !slot.valid {
			chosen = slot
			break
		}
		if slot.last_used < chosen.last_used {
			chosen = slot
		}
	}

	to_read := int(min(i64(READER_SLOT_SIZE), src.size - page_base))
	if to_read <= 0 {
		return nil, .Unexpected_EOF
	}

	total := 0
	for total < to_read {
		n, err := src.reader_proc(src.reader_ctx, page_base + i64(total), chosen.data[total:to_read])
		if err != nil {
			chosen.valid = false
			return nil, err
		}
		if n <= 0 {
			break
		}
		total += n
	}
	if total == 0 {
		chosen.valid = false
		return nil, .Unexpected_EOF
	}

	src.cache_clock += 1
	chosen.valid = true
	chosen.page_base = page_base
	chosen.len = total
	chosen.last_used = src.cache_clock
	return chosen, .None
}

source_read_byte :: #force_inline proc(src: ^Source, offset: i64) -> (u8, bool) {
	if offset < 0 || offset >= src.size {
		return 0, false
	}
	if src.kind == .Slice {
		return src.data[offset], true
	}
	return source_read_byte_windowed(src, offset)
}

@(private)
source_read_byte_windowed :: proc(src: ^Source, offset: i64) -> (u8, bool) {
	if src.slots == nil || offset < 0 || offset >= src.size {
		return 0, false
	}
	page_base := offset & ~i64(READER_SLOT_SIZE - 1)
	in_slot := int(offset - page_base)

	for i := 0; i < READER_CACHE_SLOTS; i += 1 {
		slot := &src.slots[i]
		if slot.valid && slot.page_base == page_base {
			if in_slot >= slot.len {
				return 0, false
			}
			src.cache_clock += 1
			slot.last_used = src.cache_clock
			return slot.data[in_slot], true
		}
	}

	slot, err := source_fill_slot(src, page_base)
	if err != .None || in_slot >= slot.len {
		return 0, false
	}
	return slot.data[in_slot], true
}

source_read_at :: proc(src: ^Source, offset: i64, dst: []u8) -> (int, Error) {
	if offset < 0 {
		return 0, .IO_Error
	}
	if len(dst) == 0 {
		return 0, .None
	}
	if offset >= src.size {
		return 0, .Unexpected_EOF
	}
	avail := src.size - offset
	want := min(len(dst), int(avail))
	if want <= 0 {
		return 0, .Unexpected_EOF
	}

	if src.kind == .Slice {
		mem.copy(raw_data(dst), raw_data(src.data[offset:]), want)
		if want < len(dst) {
			return want, .Unexpected_EOF
		}
		return want, .None
	}

	// For small reads that fit within cached slots, use the cache; for large spans read directly.
	if want <= READER_SLOT_SIZE {
		done := 0
		for done < want {
			cur := offset + i64(done)
			page_base := cur & ~i64(READER_SLOT_SIZE - 1)
			in_slot := int(cur - page_base)
			var_slot: ^Reader_Slot = nil
			for i := 0; i < READER_CACHE_SLOTS; i += 1 {
				s := &src.slots[i]
				if s.valid && s.page_base == page_base {
					var_slot = s
					src.cache_clock += 1
					s.last_used = src.cache_clock
					break
				}
			}
			if var_slot == nil {
				var_slot_res, err := source_fill_slot(src, page_base)
				if err != .None {
					return done, err
				}
				var_slot = var_slot_res
			}
			if in_slot >= var_slot.len {
				return done, .Unexpected_EOF
			}
			chunk := min(want - done, var_slot.len - in_slot)
			mem.copy(raw_data(dst[done:]), raw_data(var_slot.data[in_slot:]), chunk)
			done += chunk
		}
		if done < len(dst) {
			return done, .Unexpected_EOF
		}
		return done, .None
	}

	done := 0
	for done < want {
		n, err := src.reader_proc(src.reader_ctx, offset + i64(done), dst[done:want])
		if err != nil {
			return done, err
		}
		if n <= 0 {
			return done, .Unexpected_EOF
		}
		done += n
	}
	if done < len(dst) {
		return done, .Unexpected_EOF
	}
	return done, .None
}

// source_read_exact reads exact len(dst) bytes or returns Unexpected_EOF/IO_Error.
source_read_exact :: proc(src: ^Source, offset: i64, dst: []u8) -> Error {
	if offset < 0 {
		return .IO_Error
	}
	end, ok := checked_add_i64(offset, i64(len(dst)))
	if !ok || end > src.size {
		return .Unexpected_EOF
	}
	n, err := source_read_at(src, offset, dst)
	if err != .None {
		return err
	}
	if n != len(dst) {
		return .Unexpected_EOF
	}
	return .None
}

// source_slice_or_alloc returns a zero-copy slice when backed by memory/mmap, or allocates & reads when Reader_At.
source_slice_or_alloc :: proc(src: ^Source, offset: i64, length: int, allocator := context.allocator) -> (out: []u8, allocated: bool, err: Error) {
	if offset < 0 || length < 0 {
		return nil, false, .Stream_Out_Of_Bounds
	}
	end, ok := checked_add_i64(offset, i64(length))
	if !ok || end > src.size {
		return nil, false, .Stream_Out_Of_Bounds
	}
	if length == 0 {
		return nil, false, .None
	}
	if src.kind == .Slice {
		return src.data[offset:end], false, .None
	}
	buf, alloc_err := make([]u8, length, allocator)
	if alloc_err != nil {
		return nil, false, .Out_Of_Memory
	}
	read_err := source_read_exact(src, offset, buf)
	if read_err != .None {
		delete(buf, allocator)
		return nil, false, read_err
	}
	return buf, true, .None
}

// source_rfind_last finds the last occurrence of needle in [search_start, search_end) using O(1) stack memory.
source_rfind_last :: proc(src: ^Source, search_start, search_end: i64, needle: []u8) -> (i64, bool) {
	if len(needle) == 0 || search_start < 0 || search_end > src.size || search_end - search_start < i64(len(needle)) {
		return 0, false
	}
	if src.kind == .Slice {
		i := search_end - i64(len(needle))
		for i >= search_start {
			if slice_equal(src.data[i:i+i64(len(needle))], needle) {
				return i, true
			}
			i -= 1
		}
		return 0, false
	}

	window_len := int(search_end - search_start)
	// Bound tail search to 8 KiB stack buffer so we never allocate.
	buf: [8192]u8
	if window_len <= len(buf) {
		n, err := source_read_at(src, search_start, buf[:window_len])
		if err != .None && n < len(needle) {
			return 0, false
		}
		i := n - len(needle)
		for i >= 0 {
			if slice_equal(buf[i:i+len(needle)], needle) {
				return search_start + i64(i), true
			}
			i -= 1
		}
		return 0, false
	}

	// Sliding backward search for larger ranges.
	overlap := len(needle) - 1
	step := len(buf) - overlap
	cur_end := search_end
	for cur_end > search_start {
		cur_start := max(search_start, cur_end - i64(len(buf)))
		chunk_len := int(cur_end - cur_start)
		if source_read_exact(src, cur_start, buf[:chunk_len]) != .None {
			return 0, false
		}
		i := chunk_len - len(needle)
		for i >= 0 {
			if slice_equal(buf[i:i+len(needle)], needle) {
				return cur_start + i64(i), true
			}
			i -= 1
		}
		if cur_start == search_start {
			break
		}
		cur_end -= i64(step)
	}
	return 0, false
}

@(private)
slice_equal :: #force_inline proc "contextless" (a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i := 0; i < len(a); i += 1 {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
