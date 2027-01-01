package haydee_engine

import "base:runtime"
import "core:sync"
import "core:thread"
import codec "../codec"
import pdf "../pdf"

// Single producer, single consumer. The parser owns cur_buf throughout a
// refill, including any outstanding zero-copy operands. Never lend it to Flate.
Content_Inflate :: struct {
	src: ^pdf.Source,
	offset: i64,
	length, limit: int,
	worker: ^thread.Thread,
	mu: sync.Mutex,
	changed: sync.Cond,
	data: []u8,
	start, count, consumed: int,
	stop, done, failed: bool,
}

@(private)
inflate_read_at :: proc(ctx: rawptr, offset: i64, dst: []u8) -> (int, bool) {
	src := (^pdf.Source)(ctx)
	if offset < 0 || offset > src.size - i64(len(dst)) { return 0, false }
	if src.kind == .Slice { return copy(dst, src.data[offset:]), true }
	// Bypass the mutable small-read cache. Only built-in file sources
	// are known to support simultaneous positioned reads.
	n, err := src.reader_proc(src.reader_ctx, offset, dst)
	return n, err == .None
}

@(private)
inflate_publish :: proc(ctx: rawptr, chunk: []u8) -> codec.Error {
	q := (^Content_Inflate)(ctx)
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for pos := 0; pos < len(chunk); {
		for q.count == len(q.data) && !q.stop { sync.cond_wait(&q.changed, &q.mu) }
		if q.stop { return .Invalid_Options }
		tail := (q.start + q.count) % len(q.data)
		n := min(len(chunk)-pos, len(q.data)-tail, len(q.data)-q.count)
		copy(q.data[tail:tail+n], chunk[pos:pos+n])
		q.count += n
		pos += n
		sync.cond_signal(&q.changed)
	}
	return .None
}

@(private)
inflate_produce :: proc(ctx: rawptr) {
	q := (^Content_Inflate)(ctx)
	params := codec.DEFAULT_PARALLEL_FLATE_PARAMS
	params.num_threads = 4
	params.task_raw_bytes = 256 * 1024
	_, err := codec.decode_flate_parallel_stream_reader(
		inflate_read_at, q.src, q.offset, q.length, q.limit, inflate_publish, q, params, runtime.heap_allocator(),
	)
	sync.mutex_lock(&q.mu)
	q.failed = err != .None
	q.done = true
	sync.cond_signal(&q.changed)
	sync.mutex_unlock(&q.mu)
}

inflate_start :: proc(r: ^Content_Stream_Reader, offset: i64, length, limit: int) {
	sw := r.flate_src_io
	if length < 32 * 1024 * 1024 || (sw.src.kind != .Slice && sw.src.owns_file == nil) { return }
	heap := runtime.heap_allocator()
	q := new(Content_Inflate, heap)
	q.src, q.offset, q.length, q.limit = sw.src, offset, length, limit
	q.data = make([]u8, 4 * STREAM_CHUNK_BYTES, heap)
	q.worker = thread.create_and_start_with_data(q, inflate_produce)
	r.inflate = q
}

inflate_close :: proc(r: ^Content_Stream_Reader) {
	q := r.inflate
	if q == nil { return }
	sync.mutex_lock(&q.mu)
	q.stop = true
	sync.cond_signal(&q.changed)
	sync.mutex_unlock(&q.mu)
	thread.join(q.worker)
	thread.destroy(q.worker)
	delete(q.data, runtime.heap_allocator())
	free(q, runtime.heap_allocator())
	r.inflate = nil
}

inflate_consume :: proc(r: ^Content_Stream_Reader) -> (got: int, finished: bool) {
	q := r.inflate
	sync.mutex_lock(&q.mu)
	for q.count < STREAM_CHUNK_BYTES && !q.done { sync.cond_wait(&q.changed, &q.mu) }
	got = min(q.count, STREAM_CHUNK_BYTES)
	if got > 0 {
		copy(r.cur_buf[:got], q.data[q.start:q.start+got])
		q.start = (q.start + got) % len(q.data)
		q.count -= got
		q.consumed += got
		sync.cond_signal(&q.changed)
	}
	sync.mutex_unlock(&q.mu)
	if got > 0 { return got, false }
	failed, skip := q.failed, q.consumed
	inflate_close(r)
	if !failed { return 0, true }
	// The scalar decoder is still at byte zero. Resume at the first
	// unpublished byte, including for tolerated broken zlib trailers.
	for skip > 0 {
		n, eof, err := codec.codec_stream_read(&r.flate_cs, r.cur_buf[:min(skip, STREAM_CHUNK_BYTES)])
		skip -= n
		if eof || err != .None || n == 0 { return 0, true }
	}
	return 0, false
}
