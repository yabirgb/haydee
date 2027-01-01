package haydee_engine

import "core:io"
import "core:mem"
import "core:strconv"
import codec "../codec"
import pdf "../pdf"

STREAM_CHUNK_BYTES       :: 512 * 1024
MAX_CONTENT_TOKENS       :: 1_000_000_000
MAX_INLINE_IMAGE_BYTES   :: 32 * 1024 * 1024
STREAM_FLATE_MAX_UNPACK  :: 2 * 1024 * 1024 * 1024
MAX_ARRAY_CHUNK          :: 4096

Content_Token_Kind :: enum u8 {
	EOF,
	Error,
	Int,
	Real,
	Bool,
	Null,
	Name,
	String,
	Array,
	Dict,
	Keyword,
	Inline_Image,
}

Inline_Image_Data :: struct {
	dict:     pdf.Dict,
	raw_data: []u8,
}

Content_Token :: struct {
	kind:              Content_Token_Kind,
	int_val:           i64,
	real_val:          f64,
	bool_val:          bool,
	text:              string,
	str_bytes:         []u8,
	arr:               pdf.Array,
	dict:              pdf.Dict,
	inline_image:      Inline_Image_Data,
	more_array_chunks: bool,
}

Flate_Stage :: struct {
	decoder: codec.Flate_Decoder,
	stream: codec.Codec_Stream,
}

Content_Stream_Reader :: struct {
	flate_prefix: []Flate_Stage,
	doc:           ^pdf.Document,
	refs:          []pdf.Object,
	ref_idx:       int,

	// Current decoded chunk or single-stream slice (reused across streams)
	cur_buf:       []u8,
	owns_cur_buf:  bool,
	cur_pos:       int,
	cur_len:       int,
	need_sep:      bool,
	pending_sep:   bool,
	pushback:      [dynamic]u8,

	// Streaming Flate / raw window for large streams without loading whole decoded buffer
	use_raw_win:   bool,
	raw_off:       i64,
	raw_rem:       i64,
	use_flate_stm: bool,
	inflate: ^Content_Inflate,
	flate_src_io:  Source_Slice_Window_Reader,
	flate_dec:     codec.Flate_Decoder,
	flate_cs:      codec.Codec_Stream,

	token_count:        int,
	eof:                bool,
	in_long_array:      bool,
	resolved_root:      pdf.Object,
	owns_resolved_root: bool,
	kw_scratch:         [128]u8,
	allocator:          mem.Allocator,
}

Source_Slice_Window_Reader :: struct {
	src: ^pdf.Source,
	off: i64,
	rem: i64,
}

@(private)
source_window_io_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	sw := (^Source_Slice_Window_Reader)(stream_data)
	#partial switch mode {
	case .Read:
		if sw == nil || len(p) == 0 {
			return 0, nil
		}
		if sw.rem <= 0 {
			return 0, .EOF
		}
		want := int(min(sw.rem, i64(len(p))))
		got, serr := pdf.source_read_at(sw.src, sw.off, p[:want])
		if got > 0 {
			sw.off += i64(got)
			sw.rem -= i64(got)
			return i64(got), nil
		}
		if serr == .Unexpected_EOF || got == 0 {
			sw.rem = 0
			return 0, .EOF
		}
		return 0, .Unknown
	case .Query:
		return io.query_utility({.Read})
	}
	return 0, .Unsupported
}

source_window_as_io_reader :: proc(sw: ^Source_Slice_Window_Reader) -> io.Stream {
	return io.Stream{
		procedure = source_window_io_proc,
		data      = sw,
	}
}

content_stream_reader_init :: proc(
	r: ^Content_Stream_Reader,
	doc: ^pdf.Document,
	contents: pdf.Object,
	allocator := context.allocator,
) -> bool {
	r^ = Content_Stream_Reader{
		doc          = doc,
		owns_cur_buf = true,
		allocator    = allocator,
	}
	r.pushback = make([dynamic]u8, 0, 16, allocator)
	if contents == nil {
		r.eof = true
		return true
	}

	resolved := contents
	cur_owner := pdf.Obj_Ref{}
	if ref, is_r := contents.(pdf.Obj_Ref); is_r {
		cur_owner = ref
		ro, err := pdf.resolve_object(doc, ref, allocator)
		if err != .None {
			return false
		}
		resolved = ro
		r.resolved_root = ro
		r.owns_resolved_root = true
	}

	if arr, is_arr := resolved.(pdf.Array); is_arr {
		refs_copy := make([]pdf.Object, len(arr.items), allocator)
		copy(refs_copy, arr.items)
		r.refs = refs_copy
	} else {
		refs_copy := make([]pdf.Object, 1, allocator)
		refs_copy[0] = pdf.Object(cur_owner) if cur_owner.num != 0 else resolved
		r.refs = refs_copy
	}
	return true
}

content_stream_reader_init_bytes :: proc(
	r: ^Content_Stream_Reader,
	doc: ^pdf.Document,
	decoded: []u8,
	allocator := context.allocator,
) -> bool {
	r^ = Content_Stream_Reader{
		doc          = doc,
		owns_cur_buf = false,
		allocator    = allocator,
	}
	r.pushback = make([dynamic]u8, 0, 16, allocator)
	if len(decoded) == 0 {
		r.eof = true
		return true
	}
	r.cur_buf = decoded
	r.cur_len = len(decoded)
	return true
}

content_stream_reader_destroy :: proc(r: ^Content_Stream_Reader) {
	if r == nil {
		return
	}
	if r.use_flate_stm {
		inflate_close(r)
		codec.codec_stream_destroy(&r.flate_cs)
		close_flate_prefix(r)
	}
	if r.owns_resolved_root {
		pdf.free_object(&r.resolved_root, r.allocator)
	}
	delete(r.pushback)
	if r.owns_cur_buf {
		delete(r.cur_buf, r.allocator)
	}
	delete(r.refs, r.allocator)
	r^ = {}
}

@(private)
csr_close_current_stream :: proc(r: ^Content_Stream_Reader) {
	if r.use_flate_stm {
		inflate_close(r)
		codec.codec_stream_destroy(&r.flate_cs)
		close_flate_prefix(r)
		r.use_flate_stm = false
	}
	r.use_raw_win = false
	r.cur_pos = 0
	r.cur_len = 0
}

@(private)
close_flate_prefix :: proc(r: ^Content_Stream_Reader) {
	for i := len(r.flate_prefix)-1; i >= 0; i -= 1 {
		codec.codec_stream_destroy(&r.flate_prefix[i].stream)
	}
	delete(r.flate_prefix, r.allocator)
	r.flate_prefix = nil
}

@(private)
csr_open_next_stream :: proc(r: ^Content_Stream_Reader) -> bool {
	csr_close_current_stream(r)

	for r.ref_idx < len(r.refs) {
		item := r.refs[r.ref_idx]
		r.ref_idx += 1

		if item == nil {
			continue
		}

		stm: pdf.Stream_Ref
		owner := pdf.Obj_Ref{}
		got_stm := false
		need_free := false
		resolved_obj: pdf.Object

		if ref, is_r := item.(pdf.Obj_Ref); is_r {
			owner = ref
			ro, err := pdf.resolve_object(r.doc, ref, context.temp_allocator)
			if err != .None {
				continue
			}
			resolved_obj = ro
			need_free = true
			if s, is_s := ro.(pdf.Stream_Ref); is_s {
				stm = s
				got_stm = true
			}
		} else if s, is_s := item.(pdf.Stream_Ref); is_s {
			stm = s
			got_stm = true
		}
		defer if need_free {
			pdf.free_object(&resolved_obj, context.temp_allocator)
		}

		if !got_stm {
			continue
		}

		// Fast streaming path for unencrypted, unfiltered streams
		_, has_filter := pdf.dict_get(stm.dict, "Filter")
		if !has_filter && !r.doc.security.enabled {
			length, lerr := pdf.resolve_stream_length(r.doc, stm, owner)
			if lerr != .None || length <= 0 || stm.data_offset < 0 || stm.data_offset + length > r.doc.src.size {
				continue
			}
			if len(r.cur_buf) < STREAM_CHUNK_BYTES {
				if r.owns_cur_buf {
					delete(r.cur_buf, r.allocator)
				}
				r.cur_buf = make([]u8, STREAM_CHUNK_BYTES, r.allocator)
				r.owns_cur_buf = true
			}
			r.use_raw_win = true
			r.raw_off = stm.data_offset
			r.raw_rem = length
			if r.need_sep {
				r.pending_sep = true
			}
			r.need_sep = true
			return true
		}

		// Compose bounded stream readers instead of materializing intermediate
		// outputs. Limit nesting since a refill calls into the preceding stage.
		specs, ok_specs := build_codec_filters_from_dict(r.doc, stm.dict, context.temp_allocator)
		n := len(specs)
		streamable := ok_specs && n > 0 && n <= 8 && !r.doc.security.enabled
		for sp in specs {
			if sp.kind != .FlateDecode || sp.params.flate.predictor.predictor > 1 { streamable = false; break }
		}
		if streamable {
			cleanup_codec_filter_specs(specs, context.temp_allocator)
			delete(specs, context.temp_allocator)
			length, lerr := pdf.resolve_stream_length(r.doc, stm, owner)
			if lerr == .None && length > 0 && stm.data_offset >= 0 && stm.data_offset + length <= r.doc.src.size {
				if len(r.cur_buf) < STREAM_CHUNK_BYTES {
					if r.owns_cur_buf {
						delete(r.cur_buf, r.allocator)
					}
					r.cur_buf = make([]u8, STREAM_CHUNK_BYTES, r.allocator)
					r.owns_cur_buf = true
				}
				r.flate_src_io = Source_Slice_Window_Reader{
					src = &r.doc.src,
					off = stm.data_offset,
					rem = length,
				}
				flate_cap := max(int(r.doc.opts.max_stream_unpack), STREAM_FLATE_MAX_UNPACK)
				input := source_window_as_io_reader(&r.flate_src_io)
				if n > 1 {
					r.flate_prefix = make([]Flate_Stage, n-1, r.allocator)
					for &stage in r.flate_prefix {
						if codec.flate_init(&stage.decoder, input, flate_cap, .Zlib, r.allocator, ignore_checksum = true) != .None {
							codec.flate_destroy(&stage.decoder)
							streamable = false
							break
						}
						stage.stream = codec.flate_stream(&stage.decoder)
						input = codec.codec_stream_as_io_reader(&stage.stream)
					}
					if !streamable { close_flate_prefix(r); continue }
				}
				ferr := codec.flate_init(
					&r.flate_dec,
					input,
					flate_cap,
					.Zlib,
					r.allocator,
					ignore_checksum = true,
				)
				if ferr == .None {
					r.flate_cs = codec.flate_stream(&r.flate_dec)
					r.use_flate_stm = true
					if n == 1 { inflate_start(r, stm.data_offset, int(length), flate_cap) }
					if r.need_sep {
						r.pending_sep = true
					}
					r.need_sep = true
					return true
				}
				codec.flate_destroy(&r.flate_dec)
				close_flate_prefix(r)
			}
			continue
		}
		if ok_specs {
			cleanup_codec_filter_specs(specs, context.temp_allocator)
			delete(specs, context.temp_allocator)
		}

		// General filtered / encrypted stream decoded with budget
		decoded, ok_dec := decode_pdf_stream_via_codec(r.doc, stm, owner, int(r.doc.opts.max_stream_unpack), r.allocator)
		if !ok_dec || len(decoded) == 0 {
			delete(decoded, r.allocator)
			continue
		}
		if r.owns_cur_buf {
			delete(r.cur_buf, r.allocator)
		}
		r.cur_buf = decoded
		r.owns_cur_buf = true
		r.cur_pos = 0
		r.cur_len = len(decoded)
		if r.need_sep {
			r.pending_sep = true
		}
		r.need_sep = true
		return true
	}

	r.eof = true
	return false
}

@(private)
csr_fill :: proc(r: ^Content_Stream_Reader) -> bool {
	if r.eof {
		return false
	}
	if r.use_raw_win {
		if r.raw_rem <= 0 {
			r.use_raw_win = false
			return csr_open_next_stream(r) && csr_fill(r)
		}
		want := int(min(r.raw_rem, i64(len(r.cur_buf))))
		got, err := pdf.source_read_at(&r.doc.src, r.raw_off, r.cur_buf[:want])
		if got <= 0 || (err != .None && err != .Unexpected_EOF) {
			r.use_raw_win = false
			return csr_open_next_stream(r) && csr_fill(r)
		}
		r.raw_off += i64(got)
		r.raw_rem -= i64(got)
		r.cur_pos = 0
		r.cur_len = got
		return true
	}
	if r.use_flate_stm {
		if r.inflate != nil {
			n, finished := inflate_consume(r)
			if n > 0 {
				r.cur_pos, r.cur_len = 0, n
				return true
			}
			if finished { return csr_open_next_stream(r) && csr_fill(r) }
		}
		for {
			got, eof, ferr := codec.codec_stream_read(&r.flate_cs, r.cur_buf[:STREAM_CHUNK_BYTES])
			if got > 0 {
				r.cur_pos = 0
				r.cur_len = got
				return true
			}
			if eof || ferr != .None {
				csr_close_current_stream(r)
				return csr_open_next_stream(r) && csr_fill(r)
			}
		}
	}
	if r.cur_pos < r.cur_len {
		return true
	}
	if !csr_open_next_stream(r) {
		return false
	}
	if r.use_raw_win || r.use_flate_stm {
		return csr_fill(r)
	}
	return r.cur_pos < r.cur_len
}

@(private)
csr_push_back_slice :: proc(r: ^Content_Stream_Reader, s: []u8) {
	for i := len(s) - 1; i >= 0; i -= 1 {
		append(&r.pushback, s[i])
	}
}

@(private)
csr_peek_byte :: proc(r: ^Content_Stream_Reader) -> (u8, bool) {
	if len(r.pushback) > 0 {
		return r.pushback[len(r.pushback) - 1], true
	}
	if r.pending_sep {
		return ' ', true
	}
	if r.cur_pos >= r.cur_len {
		if !csr_fill(r) {
			return 0, false
		}
		if r.pending_sep {
			return ' ', true
		}
	}
	return r.cur_buf[r.cur_pos], true
}

@(private)
csr_next_byte :: proc(r: ^Content_Stream_Reader) -> (u8, bool) {
	if len(r.pushback) > 0 {
		b := r.pushback[len(r.pushback) - 1]
		pop(&r.pushback)
		return b, true
	}
	if r.pending_sep {
		r.pending_sep = false
		return ' ', true
	}
	if r.cur_pos >= r.cur_len {
		if !csr_fill(r) {
			return 0, false
		}
		if r.pending_sep {
			r.pending_sep = false
			return ' ', true
		}
	}
	b := r.cur_buf[r.cur_pos]
	r.cur_pos += 1
	return b, true
}

@(private, rodata)
PDF_CHAR_CLASS := [256]u8{
	0    = 1, '\t' = 1, '\n' = 1, '\f' = 1, '\r' = 1, ' ' = 1,
	'('  = 2, ')'  = 2, '<'  = 2, '>'  = 2, '['  = 2, ']' = 2,
	'{'  = 2, '}'  = 2, '/'  = 2, '%'  = 2,
}

@(private)
is_pdf_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return PDF_CHAR_CLASS[b] == 1
}

@(private)
is_pdf_delim :: #force_inline proc "contextless" (b: u8) -> bool {
	return PDF_CHAR_CLASS[b] == 2
}

@(private)
csr_skip_ws_and_comments :: proc(r: ^Content_Stream_Reader) {
	for {
		// Fast slice scan when reading directly from cur_buf without pushback/pending_sep
		if len(r.pushback) == 0 && !r.pending_sep && r.cur_pos < r.cur_len {
			buf := r.cur_buf
			pos := r.cur_pos
			lim := r.cur_len
			#no_bounds_check for pos < lim {
				b := buf[pos]
				if PDF_CHAR_CLASS[b] == 1 {
					pos += 1
					continue
				}
				if b == '%' {
					pos += 1
					ended := false
					for pos < lim {
						cb := buf[pos]
						pos += 1
						if cb == '\n' || cb == '\r' {
							ended = true
							break
						}
					}
					if !ended {
						// Comment reached end of current buffer; continue via slow path in case stream continues
						r.cur_pos = pos
						for {
							cb, ok2 := csr_next_byte(r)
							if !ok2 || cb == '\n' || cb == '\r' {
								break
							}
						}
						break
					}
					continue
				}
				r.cur_pos = pos
				return
			}
			if pos >= lim {
				r.cur_pos = pos
			}
		}

		b, ok := csr_peek_byte(r)
		if !ok {
			return
		}
		if is_pdf_ws(b) {
			_, _ = csr_next_byte(r)
			continue
		}
		if b == '%' {
			for {
				cb, ok2 := csr_next_byte(r)
				if !ok2 || cb == '\n' || cb == '\r' {
					break
				}
			}
			continue
		}
		return
	}
}

@(private)
hex_val :: #force_inline proc "contextless" (b: u8) -> (u8, bool) {
	if b >= '0' && b <= '9' { return b - '0', true }
	if b >= 'a' && b <= 'f' { return b - 'a' + 10, true }
	if b >= 'A' && b <= 'F' { return b - 'A' + 10, true }
	return 0, false
}

@(private)
csr_read_name :: proc(r: ^Content_Stream_Reader, alloc: mem.Allocator) -> (string, bool) {
	buf := make([dynamic]u8, 0, 32, alloc)
	for {
		b, ok := csr_peek_byte(r)
		if !ok || is_pdf_ws(b) || is_pdf_delim(b) {
			break
		}
		_, _ = csr_next_byte(r)
		if b == '#' {
			h1, ok1 := csr_next_byte(r)
			h2, ok2 := csr_next_byte(r)
			v1, vh1 := hex_val(h1)
			v2, vh2 := hex_val(h2)
			if !ok1 || !ok2 || !vh1 || !vh2 {
				delete(buf)
				return "", false
			}
			ch := (v1 << 4) | v2
			if ch == 0 {
				delete(buf)
				return "", false
			}
			append(&buf, ch)
		} else {
			append(&buf, b)
		}
		if len(buf) > pdf.MAX_NAME_LEN {
			delete(buf)
			return "", false
		}
	}
	return string(buf[:]), true
}

@(private)
csr_read_literal_string :: proc(r: ^Content_Stream_Reader, alloc: mem.Allocator) -> ([]u8, bool) {
	buf := make([dynamic]u8, 0, 32, alloc)
	depth := 1
	for depth > 0 {
		b, ok := csr_next_byte(r)
		if !ok {
			delete(buf)
			return nil, false
		}
		if len(buf) > pdf.MAX_STRING_LEN {
			delete(buf)
			return nil, false
		}
		switch b {
		case '(':
			depth += 1
			if depth > pdf.MAX_STRING_DEPTH {
				delete(buf)
				return nil, false
			}
			append(&buf, '(')
		case ')':
			depth -= 1
			if depth > 0 {
				append(&buf, ')')
			}
		case '\\':
			esc, ok2 := csr_next_byte(r)
			if !ok2 {
				delete(buf)
				return nil, false
			}
			switch esc {
			case 'n':  append(&buf, '\n')
			case 'r':  append(&buf, '\r')
			case 't':  append(&buf, '\t')
			case 'b':  append(&buf, '\b')
			case 'f':  append(&buf, '\f')
			case '(', ')', '\\': append(&buf, esc)
			case '\r':
				if nb, ok3 := csr_peek_byte(r); ok3 && nb == '\n' {
					_, _ = csr_next_byte(r)
				}
			case '\n':
			case '0'..='7':
				val := u8(esc - '0')
				for _ in 0..<2 {
					if nb, ok3 := csr_peek_byte(r); ok3 && nb >= '0' && nb <= '7' {
						_, _ = csr_next_byte(r)
						val = (val << 3) | (nb - '0')
					} else {
						break
					}
				}
				append(&buf, val)
			case:
				append(&buf, esc)
			}
		case '\r':
			if nb, ok3 := csr_peek_byte(r); ok3 && nb == '\n' {
				_, _ = csr_next_byte(r)
			}
			append(&buf, '\n')
		case:
			append(&buf, b)
		}
	}
	return buf[:], true
}

@(private)
csr_read_hex_string :: proc(r: ^Content_Stream_Reader, alloc: mem.Allocator) -> ([]u8, bool) {
	buf := make([dynamic]u8, 0, 32, alloc)
	has_hi := false
	hi: u8 = 0
	for {
		b, ok := csr_next_byte(r)
		if !ok {
			delete(buf)
			return nil, false
		}
		if b == '>' {
			if has_hi {
				append(&buf, hi << 4)
			}
			return buf[:], true
		}
		if is_pdf_ws(b) {
			continue
		}
		v, is_h := hex_val(b)
		if !is_h {
			delete(buf)
			return nil, false
		}
		if !has_hi {
			hi = v
			has_hi = true
		} else {
			append(&buf, (hi << 4) | v)
			has_hi = false
		}
	}
}

@(private)
csr_read_bare_word_buf :: proc(r: ^Content_Stream_Reader, buf: ^[512]u8) -> (n: int, has_dot: bool) {
	for {
		if len(r.pushback) == 0 && !r.pending_sep && r.cur_pos < r.cur_len {
			src := r.cur_buf
			pos := r.cur_pos
			lim := r.cur_len
			start := pos
			#no_bounds_check for pos < lim && PDF_CHAR_CLASS[src[pos]] == 0 {
				if src[pos] == '.' {
					has_dot = true
				}
				pos += 1
			}
			chunk := pos - start
			if chunk > 0 && n < len(buf) {
				take := min(chunk, len(buf) - n)
				copy(buf[n:n+take], src[start:start+take])
				n += take
			}
			r.cur_pos = pos
			if pos < lim {
				return n, has_dot
			}
		}

		b, ok := csr_peek_byte(r)
		if !ok || PDF_CHAR_CLASS[b] != 0 {
			return n, has_dot
		}
		_, _ = csr_next_byte(r)
		if b == '.' {
			has_dot = true
		}
		if n < len(buf) {
			buf[n] = b
			n += 1
		}
	}
}

@(private="file")
csr_parse_word_number :: #force_inline proc(w: string, has_dot: bool) -> (iv: i64, rv: f64, kind: u8) {
	// kind: 0 = not number, 1 = int, 2 = real
	if len(w) == 0 {
		return 0, 0, 0
	}
	b0 := w[0]
	if !((b0 >= '0' && b0 <= '9') || b0 == '-' || b0 == '+' || b0 == '.') {
		return 0, 0, 0
	}
	if !has_dot {
		// Fast path exact base-10 integer (up to 18 digits cannot overflow i64)
		start := 0
		neg := false
		if b0 == '-' {
			neg = true
			start = 1
		} else if b0 == '+' {
			start = 1
		}
		ndigits := len(w) - start
		if ndigits >= 1 && ndigits <= 18 {
			acc: i64 = 0
			all_dig := true
			#no_bounds_check for i in start..<len(w) {
				ch := w[i]
				if ch < '0' || ch > '9' {
					all_dig = false
					break
				}
				acc = acc * 10 + i64(ch - '0')
			}
			if all_dig {
				return (-acc if neg else acc), 0, 1
			}
		}
		if i_val, ok_i := strconv.parse_i64_of_base(w, 10); ok_i {
			return i_val, 0, 1
		}
	} else {
		// Fast path exact decimal float (up to 15 total digits fits exactly in f64 53-bit significand,
		// and division by exact power-of-10 table <= 1e15 is IEEE-754 correctly rounded).
		@(static, rodata)
		POW10_F64 := [16]f64{
			1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
			1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
		}
		start := 0
		neg := false
		if b0 == '-' {
			neg = true
			start = 1
		} else if b0 == '+' {
			start = 1
		}
		if start < len(w) {
			mant: u64 = 0
			total_dig := 0
			frac_dig := 0
			seen_dot := false
			ok_fast := true
			#no_bounds_check for i in start..<len(w) {
				ch := w[i]
				if ch >= '0' && ch <= '9' {
					if total_dig >= 15 {
						ok_fast = false
						break
					}
					mant = mant * 10 + u64(ch - '0')
					total_dig += 1
					if seen_dot {
						frac_dig += 1
					}
				} else if ch == '.' && !seen_dot {
					seen_dot = true
				} else {
					ok_fast = false
					break
				}
			}
			if ok_fast && total_dig > 0 && frac_dig <= 15 {
				v := f64(mant) / POW10_F64[frac_dig]
				return 0, (-v if neg else v), 2
			}
		}
	}
	if r_val, ok_r := strconv.parse_f64(w); ok_r {
		return 0, r_val, 2
	}
	return 0, 0, 0
}

@(private)
token_to_pdf_object :: proc(r: ^Content_Stream_Reader, alloc: mem.Allocator) -> (obj: pdf.Object, ok: bool) {
	// Iterative nested container reader for inline [arrays] and <<dicts>> inside content streams
	Frame_Kind :: enum u8 { Array, Dict }
	Frame :: struct {
		kind:    Frame_Kind,
		items:   [dynamic]pdf.Object,
		entries: [dynamic]pdf.Dict_Entry,
		has_key: bool,
		cur_key: string,
	}

	stack := make([dynamic]Frame, 0, 8, context.temp_allocator)
	defer {
		for &f in stack {
			delete(f.items)
			delete(f.entries)
		}
		delete(stack)
	}

	push_val :: proc(stack: ^[dynamic]Frame, val: pdf.Object, alloc: mem.Allocator) -> (done_obj: pdf.Object, done: bool, ok: bool) {
		if len(stack) == 0 {
			return val, true, true
		}
		top := &stack[len(stack) - 1]
		if top.kind == .Array {
			append(&top.items, val)
			return nil, false, true
		}
		if !top.has_key {
			nm, is_nm := val.(pdf.Name)
			if !is_nm {
				return nil, false, false
			}
			top.cur_key = string(nm)
			top.has_key = true
		} else {
			append(&top.entries, pdf.Dict_Entry{key = top.cur_key, value = val})
			top.has_key = false
			top.cur_key = ""
		}
		_ = alloc
		return nil, false, true
	}

	word_buf: [512]u8

	for {
		csr_skip_ws_and_comments(r)
		b, ok_b := csr_peek_byte(r)
		if !ok_b {
			return nil, false
		}

		switch b {
		case '[':
			_, _ = csr_next_byte(r)
			if len(stack) >= pdf.MAX_CONTAINER_DEPTH {
				return nil, false
			}
			append(&stack, Frame{kind = .Array, items = make([dynamic]pdf.Object, 0, 8, context.temp_allocator)})

		case ']':
			_, _ = csr_next_byte(r)
			if len(stack) == 0 || stack[len(stack) - 1].kind != .Array {
				return nil, false
			}
			f := pop(&stack)
			arr_slice := make([]pdf.Object, len(f.items), alloc)
			copy(arr_slice, f.items[:])
			delete(f.items)
			arr_obj := pdf.Object(pdf.Array{items = arr_slice})
			if len(stack) == 0 {
				return arr_obj, true
			}
			_, _, ok_p := push_val(&stack, arr_obj, alloc)
			if !ok_p {
				return nil, false
			}

		case '<':
			_, _ = csr_next_byte(r)
			nb, ok_nb := csr_peek_byte(r)
			if ok_nb && nb == '<' {
				_, _ = csr_next_byte(r)
				if len(stack) >= pdf.MAX_CONTAINER_DEPTH {
					return nil, false
				}
				append(&stack, Frame{kind = .Dict, entries = make([dynamic]pdf.Dict_Entry, 0, 8, context.temp_allocator)})
			} else {
				bytes_hex, ok_h := csr_read_hex_string(r, alloc)
				if !ok_h {
					return nil, false
				}
				s_obj := pdf.Object(pdf.Pdf_String{bytes = bytes_hex, is_hex = true})
				done_o, is_done, ok_p := push_val(&stack, s_obj, alloc)
				if !ok_p {
					return nil, false
				}
				if is_done {
					return done_o, true
				}
			}

		case '>':
			_, _ = csr_next_byte(r)
			nb, ok_nb := csr_next_byte(r)
			if !ok_nb || nb != '>' || len(stack) == 0 || stack[len(stack) - 1].kind != .Dict {
				return nil, false
			}
			f := pop(&stack)
			ent_slice := make([]pdf.Dict_Entry, len(f.entries), alloc)
			copy(ent_slice, f.entries[:])
			delete(f.entries)
			dict_obj := pdf.Object(pdf.Dict{entries = ent_slice})
			if len(stack) == 0 {
				return dict_obj, true
			}
			_, _, ok_p := push_val(&stack, dict_obj, alloc)
			if !ok_p {
				return nil, false
			}

		case '/':
			_, _ = csr_next_byte(r)
			nm, ok_nm := csr_read_name(r, alloc)
			if !ok_nm {
				return nil, false
			}
			n_obj := pdf.Object(pdf.Name(nm))
			done_o, is_done, ok_p := push_val(&stack, n_obj, alloc)
			if !ok_p {
				return nil, false
			}
			if is_done {
				return done_o, true
			}

		case '(':
			_, _ = csr_next_byte(r)
			sbytes, ok_s := csr_read_literal_string(r, alloc)
			if !ok_s {
				return nil, false
			}
			s_obj := pdf.Object(pdf.Pdf_String{bytes = sbytes, is_hex = false})
			done_o, is_done, ok_p := push_val(&stack, s_obj, alloc)
			if !ok_p {
				return nil, false
			}
			if is_done {
				return done_o, true
			}

		case:
			wn, has_dot := csr_read_bare_word_buf(r, &word_buf)
			w := string(word_buf[:wn])
			val: pdf.Object
			if w == "true" {
				val = true
			} else if w == "false" {
				val = false
			} else if w == "null" {
				val = nil
			} else {
				iv, rv, nk := csr_parse_word_number(w, has_dot)
				if nk == 1 {
					val = iv
				} else if nk == 2 {
					val = rv
				} else if w == "-" || w == "+" || w == "." {
					// Degenerate zero-digit number token inside array (e.g. bug1953099 `-(e)` in TJ)
					val = f64(0.0)
				} else if len(stack) > 0 && stack[len(stack) - 1].kind == .Array {
					// Tolerate stray operators/keywords inside content-stream arrays (e.g. operator-in-TJ-array)
					continue
				} else {
					return nil, false
				}
			}
			done_o, is_done, ok_p := push_val(&stack, val, alloc)
			if !ok_p {
				return nil, false
			}
			if is_done {
				return done_o, true
			}
		}
	}
}

@(private)
expand_inline_abbrev_key :: proc(k: string) -> string {
	switch k {
	case "BPC": return "BitsPerComponent"
	case "CS":  return "ColorSpace"
	case "D":   return "Decode"
	case "DP":  return "DecodeParms"
	case "F":   return "Filter"
	case "H":   return "Height"
	case "IM":  return "ImageMask"
	case "I":   return "Interpolate"
	case "W":   return "Width"
	}
	return k
}

@(private)
expand_inline_abbrev_val :: proc(v: pdf.Object, alloc: mem.Allocator) -> pdf.Object {
	if nm, is_nm := v.(pdf.Name); is_nm {
		switch string(nm) {
		case "G":    return pdf.Name("DeviceGray")
		case "RGB":  return pdf.Name("DeviceRGB")
		case "CMYK": return pdf.Name("DeviceCMYK")
		case "I":    return pdf.Name("Indexed")
		case "AHx":  return pdf.Name("ASCIIHexDecode")
		case "A85":  return pdf.Name("ASCII85Decode")
		case "LZW":  return pdf.Name("LZWDecode")
		case "Fl":   return pdf.Name("FlateDecode")
		case "RL":   return pdf.Name("RunLengthDecode")
		case "CCF":  return pdf.Name("CCITTFaxDecode")
		case "DCT":  return pdf.Name("DCTDecode")
		}
	} else if arr, is_arr := v.(pdf.Array); is_arr {
		for &item in arr.items {
			item = expand_inline_abbrev_val(item, alloc)
		}
	}
	return v
}

@(private)
inline_cs_num_components :: proc(doc: ^pdf.Document, cs_obj: pdf.Object) -> i64 {
	if nm, is_nm := cs_obj.(pdf.Name); is_nm {
		switch string(nm) {
		case "DeviceRGB":  return 3
		case "DeviceCMYK": return 4
		case "DeviceGray", "Indexed": return 1
		}
		return 1
	}
	if arr, is_arr := cs_obj.(pdf.Array); is_arr && len(arr.items) > 0 {
		if nm, is_nm := arr.items[0].(pdf.Name); is_nm {
			switch string(nm) {
			case "Indexed":    return 1
			case "Separation": return 1
			case "CalGray", "DeviceGray": return 1
			case "CalRGB", "Lab", "DeviceRGB": return 3
			case "DeviceCMYK": return 4
			case "DeviceN":
				if len(arr.items) >= 2 {
					if names_arr, ok_na := arr.items[1].(pdf.Array); ok_na && len(names_arr.items) > 0 {
						return i64(len(names_arr.items))
					}
				}
				return 4
			case "ICCBased":
				if len(arr.items) >= 2 {
					s_obj := arr.items[1]
					if ref, is_r := s_obj.(pdf.Obj_Ref); is_r && doc != nil {
						ro, err := pdf.resolve_object(doc, ref, context.temp_allocator)
						if err == .None {
							defer pdf.free_object(&ro, context.temp_allocator)
							if stm, is_s := ro.(pdf.Stream_Ref); is_s {
								if n_val, has_n := pdf.dict_get_int(stm.dict, "N"); has_n && n_val >= 1 && n_val <= 4 {
									return n_val
								}
							}
						}
					} else if stm, is_s := s_obj.(pdf.Stream_Ref); is_s {
						if n_val, has_n := pdf.dict_get_int(stm.dict, "N"); has_n && n_val >= 1 && n_val <= 4 {
							return n_val
						}
					}
				}
				return 3
			}
		}
	}
	return 1
}

@(private)
inline_expected_uncompressed_bytes :: proc(doc: ^pdf.Document, d: pdf.Dict) -> (int, bool) {
	w, ok_w := pdf.dict_get_int(d, "Width")
	h, ok_h := pdf.dict_get_int(d, "Height")
	if !ok_w || !ok_h || w <= 0 || h <= 0 {
		return 0, false
	}
	bpc := i64(1)
	if is_mask, ok_m := pdf.dict_get_bool(d, "ImageMask"); ok_m && is_mask {
		bpc = 1
	} else if b, ok_b := pdf.dict_get_int(d, "BitsPerComponent"); ok_b {
		bpc = b
	} else {
		bpc = 8
	}
	n_comps := i64(1)
	if cs_obj, has_cs := pdf.dict_get(d, "ColorSpace"); has_cs {
		n_comps = inline_cs_num_components(doc, cs_obj)
	}
	bits_row, ok1 := pdf.checked_mul_i64(w, n_comps * bpc)
	if !ok1 || bits_row <= 0 {
		return 0, false
	}
	row_bytes := (bits_row + 7) / 8
	tot, ok2 := pdf.checked_mul_i64(row_bytes, h)
	if !ok2 || tot > MAX_INLINE_IMAGE_BYTES {
		return 0, false
	}
	return int(tot), true
}

@(private)
CSR_Inline_Flate_Capture :: struct {
	csr:     ^Content_Stream_Reader,
	raw_buf: ^[dynamic]u8,
	max_in:  int,
}

@(private)
csr_inline_flate_io_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	cap := (^CSR_Inline_Flate_Capture)(stream_data)
	#partial switch mode {
	case .Read:
		if cap == nil || len(p) == 0 || len(cap.raw_buf^) >= cap.max_in {
			return 0, .EOF
		}
		b, ok := csr_next_byte(cap.csr)
		if !ok {
			return 0, .EOF
		}
		append(cap.raw_buf, b)
		p[0] = b
		return 1, nil
	case .Query:
		return io.query_utility({.Read})
	}
	return 0, .Unsupported
}

@(private)
probe_inline_decode :: proc(specs: []codec.Filter_Spec, payload: []u8) -> bool {
	dec, derr := codec.decode_pipeline(specs, payload, MAX_INLINE_IMAGE_BYTES, context.temp_allocator)
	delete(dec, context.temp_allocator)
	return derr == .None
}

@(private)
csr_try_consume_ws_and_ei :: proc(r: ^Content_Stream_Reader) -> bool {
	consumed := make([dynamic]u8, 0, 16, context.temp_allocator)
	defer delete(consumed)

	for len(consumed) < 4096 {
		b, ok := csr_next_byte(r)
		if !ok {
			csr_push_back_slice(r, consumed[:])
			return false
		}
		append(&consumed, b)
		if is_pdf_ws(b) {
			continue
		}
		if b == 'E' {
			b1, ok1 := csr_next_byte(r)
			if !ok1 || b1 != 'I' {
				if ok1 {
					append(&consumed, b1)
				}
				csr_push_back_slice(r, consumed[:])
				return false
			}
			append(&consumed, b1)
			if nb, ok_n := csr_peek_byte(r); ok_n && !is_pdf_ws(nb) && !is_pdf_delim(nb) {
				csr_push_back_slice(r, consumed[:])
				return false
			}
			return true
		}
		csr_push_back_slice(r, consumed[:])
		return false
	}
	csr_push_back_slice(r, consumed[:])
	return false
}

@(private)
csr_consume_ws_and_ei :: proc(r: ^Content_Stream_Reader) -> bool {
	csr_skip_ws_and_comments(r)
	b0, ok0 := csr_next_byte(r)
	b1, ok1 := csr_next_byte(r)
	if !ok0 || !ok1 || b0 != 'E' || b1 != 'I' {
		return false
	}
	if nb, ok_n := csr_peek_byte(r); ok_n && !is_pdf_ws(nb) && !is_pdf_delim(nb) {
		return false
	}
	return true
}

@(private)
csr_read_inline_image :: proc(r: ^Content_Stream_Reader, alloc: mem.Allocator) -> (img: Inline_Image_Data, ok: bool) {
	entries := make([dynamic]pdf.Dict_Entry, 0, 8, context.temp_allocator)
	defer delete(entries)

	word_buf: [512]u8

	for {
		csr_skip_ws_and_comments(r)
		b, ok_b := csr_peek_byte(r)
		if !ok_b {
			return {}, false
		}
		if b == '/' {
			_, _ = csr_next_byte(r)
			raw_k, ok_k := csr_read_name(r, alloc)
			if !ok_k {
				return {}, false
			}
			k := expand_inline_abbrev_key(raw_k)
			val, ok_v := token_to_pdf_object(r, alloc)
			if !ok_v {
				return {}, false
			}
			val = expand_inline_abbrev_val(val, alloc)
			append(&entries, pdf.Dict_Entry{key = k, value = val})
			continue
		}
		wn, _ := csr_read_bare_word_buf(r, &word_buf)
		if string(word_buf[:wn]) == "ID" {
			break
		}
		return {}, false
	}

	// Single whitespace byte (or CRLF for filtered streams, e.g. bug1065245) after ID (ISO 32000-1 §8.9.7)
	saw_cr := false
	if ws, ok_ws := csr_peek_byte(r); ok_ws && is_pdf_ws(ws) {
		saw_cr = (ws == '\r')
		_, _ = csr_next_byte(r)
	}

	ent_slice := make([]pdf.Dict_Entry, len(entries), alloc)
	copy(ent_slice, entries[:])
	img.dict = pdf.Dict{entries = ent_slice}

	_, has_filter := pdf.dict_get(img.dict, "Filter")
	if has_filter && saw_cr {
		if nb, ok_nb := csr_peek_byte(r); ok_nb && nb == '\n' {
			_, _ = csr_next_byte(r)
		}
	}
	if !has_filter {
		exp_bytes, ok_exp := inline_expected_uncompressed_bytes(r.doc, img.dict)
		if !ok_exp {
			return {}, false
		}
		raw := make([]u8, exp_bytes, alloc)
		for i in 0..<exp_bytes {
			b, ok_b := csr_next_byte(r)
			if !ok_b {
				delete(raw, alloc)
				return {}, false
			}
			raw[i] = b
		}
		if !csr_consume_ws_and_ei(r) {
			delete(raw, alloc)
			return {}, false
		}
		img.raw_data = raw
		return img, true
	}

	// Filtered inline image: scan up to EOD or verified filter decode boundary before EI
	f_name := ""
	if fn, ok_fn := pdf.dict_get_name(img.dict, "Filter"); ok_fn {
		f_name = fn
	} else if fa, ok_fa := pdf.dict_get_array(img.dict, "Filter"); ok_fa && len(fa.items) > 0 {
		if fn0, ok_f0 := fa.items[0].(pdf.Name); ok_f0 {
			f_name = string(fn0)
		}
	}

	raw_buf := make([dynamic]u8, 0, 1024, alloc)

	if f_name == "RunLengthDecode" {
		for len(raw_buf) < MAX_INLINE_IMAGE_BYTES {
			hdr, ok_h := csr_next_byte(r)
			if !ok_h {
				delete(raw_buf)
				return {}, false
			}
			append(&raw_buf, hdr)
			if hdr == 128 {
				break
			}
			if hdr < 128 {
				cnt := int(hdr) + 1
				for _ in 0..<cnt {
					lb, ok_l := csr_next_byte(r)
					if !ok_l {
						delete(raw_buf)
						return {}, false
					}
					append(&raw_buf, lb)
				}
			} else {
				rb, ok_rb := csr_next_byte(r)
				if !ok_rb {
					delete(raw_buf)
					return {}, false
				}
				append(&raw_buf, rb)
			}
		}
		if !csr_consume_ws_and_ei(r) {
			delete(raw_buf)
			return {}, false
		}
		img.raw_data = raw_buf[:]
		return img, true
	}

	if f_name == "ASCIIHexDecode" {
		for len(raw_buf) < MAX_INLINE_IMAGE_BYTES {
			b, ok_b := csr_next_byte(r)
			if !ok_b {
				delete(raw_buf)
				return {}, false
			}
			append(&raw_buf, b)
			if b == '>' {
				break
			}
		}
		if !csr_consume_ws_and_ei(r) {
			delete(raw_buf)
			return {}, false
		}
		img.raw_data = raw_buf[:]
		return img, true
	}

	if f_name == "ASCII85Decode" {
		prev: u8 = 0
		for len(raw_buf) < MAX_INLINE_IMAGE_BYTES {
			b, ok_b := csr_next_byte(r)
			if !ok_b {
				delete(raw_buf)
				return {}, false
			}
			append(&raw_buf, b)
			if prev == '~' && b == '>' {
				break
			}
			prev = b
		}
		if !csr_consume_ws_and_ei(r) {
			delete(raw_buf)
			return {}, false
		}
		img.raw_data = raw_buf[:]
		return img, true
	}

	// Generic filtered inline stream (Flate / LZW / DCT / CCITT):
	specs, ok_specs := build_codec_filters_from_dict(r.doc, img.dict, context.temp_allocator)
	if !ok_specs || len(specs) == 0 {
		delete(raw_buf)
		return {}, false
	}
	defer {
		cleanup_codec_filter_specs(specs, context.temp_allocator)
		delete(specs, context.temp_allocator)
	}

	// Fast O(N) single-pass streaming Flate boundary detection (handles en_linea_ei cleanly)
	if specs[0].kind == .FlateDecode {
		cap := CSR_Inline_Flate_Capture{
			csr     = r,
			raw_buf = &raw_buf,
			max_in  = MAX_INLINE_IMAGE_BYTES,
		}
		cap_io := io.Stream{
			procedure = csr_inline_flate_io_proc,
			data      = &cap,
		}
		fl_dec: codec.Flate_Decoder
		if codec.flate_init(&fl_dec, cap_io, MAX_INLINE_IMAGE_BYTES, .Zlib, context.temp_allocator) == .None {
			defer codec.flate_destroy(&fl_dec)
			scratch: [16384]u8
			fl_eof := false
			fl_ok := true
			for {
				_, eof_step, ferr := codec.flate_read(&fl_dec, scratch[:])
				if ferr != .None {
					fl_ok = false
					break
				}
				if eof_step {
					fl_eof = true
					break
				}
			}
			if fl_ok && fl_eof {
				// Zero-lookahead case: `EI` starts right at current csr position!
				if csr_try_consume_ws_and_ei(r) {
					if len(specs) == 1 && specs[0].params.flate.predictor.predictor <= 1 {
						img.raw_data = raw_buf[:]
						return img, true
					}
					if probe_inline_decode(specs, raw_buf[:]) {
						img.raw_data = raw_buf[:]
						return img, true
					}
					delete(raw_buf)
					return {}, false
				}
				// Bounded lookahead tail recovery: deflate buffered <= 8 KB past Adler-32
				look_start := max(0, len(raw_buf) - 8192)
				tail_cands := make([dynamic]int, 0, 64, context.temp_allocator)
				defer delete(tail_cands)
				for k := look_start; k + 2 < len(raw_buf); k += 1 {
					if is_pdf_ws(raw_buf[k]) && raw_buf[k + 1] == 'E' && raw_buf[k + 2] == 'I' {
						after_ok := false
						if k + 3 < len(raw_buf) {
							after_ok = is_pdf_ws(raw_buf[k + 3]) || is_pdf_delim(raw_buf[k + 3])
						} else if nb, ok_n := csr_peek_byte(r); !ok_n || is_pdf_ws(nb) || is_pdf_delim(nb) {
							after_ok = true
						}
						if after_ok {
							append(&tail_cands, k)
						}
					}
				}
				// Fallback inside lookahead tail if EI immediately followed Adler-32 with zero space
				ei_stride := 3
				if len(tail_cands) == 0 {
					ei_stride = 2
					for k := look_start; k + 1 < len(raw_buf); k += 1 {
						if raw_buf[k] == 'E' && raw_buf[k + 1] == 'I' {
							after_ok := false
							if k + 2 < len(raw_buf) {
								after_ok = is_pdf_ws(raw_buf[k + 2]) || is_pdf_delim(raw_buf[k + 2])
							} else if nb, ok_n := csr_peek_byte(r); !ok_n || is_pdf_ws(nb) || is_pdf_delim(nb) {
								after_ok = true
							}
							if after_ok {
								append(&tail_cands, k)
							}
						}
					}
				}
				if len(tail_cands) > 0 {
					lo := 0
					hi := len(tail_cands) - 1
					best := -1
					for lo <= hi {
						mid := lo + (hi - lo) / 2
						cand := tail_cands[mid]
						if probe_inline_decode(specs, raw_buf[:cand]) {
							best = cand
							hi = mid - 1
						} else {
							lo = mid + 1
						}
					}
					if best >= 0 {
						if best + ei_stride < len(raw_buf) {
							csr_push_back_slice(r, raw_buf[best + ei_stride:])
						}
						resize(&raw_buf, best)
						img.raw_data = raw_buf[:]
						return img, true
					}
				}
			}
		}
		delete(raw_buf)
		return {}, false
	}

	// Non-Flate fallback (DCTDecode / LZWDecode / CCITTFaxDecode / JPXDecode):
	// Collect candidate `<ws>EI<ws|delim>` offsets and use exponential probe + binary search
	// so adversarial multi-million false `" EI"` streams still finish in O(N + log(N)*decodes).
	cands := make([dynamic]int, 0, 64, context.temp_allocator)
	defer delete(cands)

	is_dct := specs[0].kind == .DCTDecode
	seen_jpeg_eoi := false
	next_probe := 1
	last_fail_idx := -1
	ok_hi_idx := -1

	for len(raw_buf) < MAX_INLINE_IMAGE_BYTES {
		b, ok_b := csr_next_byte(r)
		if !ok_b {
			break
		}
		append(&raw_buf, b)
		n := len(raw_buf)
		if is_dct && n >= 2 && raw_buf[n - 2] == 0xFF && raw_buf[n - 1] == 0xD9 {
			seen_jpeg_eoi = true
		}
		if n >= 3 && is_pdf_ws(raw_buf[n - 3]) && raw_buf[n - 2] == 'E' && raw_buf[n - 1] == 'I' {
			if nb, ok_n := csr_peek_byte(r); !ok_n || is_pdf_ws(nb) || is_pdf_delim(nb) {
				if is_dct && !seen_jpeg_eoi {
					continue
				}
				cand := n - 3
				append(&cands, cand)
				if len(cands) == next_probe {
					if probe_inline_decode(specs, raw_buf[:cand]) {
						ok_hi_idx = len(cands) - 1
						break
					}
					last_fail_idx = len(cands) - 1
					next_probe *= 2
				}
			}
		}
	}

	if ok_hi_idx < 0 && len(cands) > last_fail_idx + 1 {
		last_cand := cands[len(cands) - 1]
		if probe_inline_decode(specs, raw_buf[:last_cand]) {
			ok_hi_idx = len(cands) - 1
		}
	}

	if ok_hi_idx >= 0 {
		lo := last_fail_idx + 1
		hi := ok_hi_idx
		best_cand := cands[ok_hi_idx]
		for lo <= hi {
			mid := lo + (hi - lo) / 2
			cand := cands[mid]
			if probe_inline_decode(specs, raw_buf[:cand]) {
				best_cand = cand
				hi = mid - 1
			} else {
				lo = mid + 1
			}
		}
		if best_cand + 3 < len(raw_buf) {
			csr_push_back_slice(r, raw_buf[best_cand + 3:])
		}
		resize(&raw_buf, best_cand)
		img.raw_data = raw_buf[:]
		return img, true
	}

	delete(raw_buf)
	return {}, false
}

// content_stream_next_token reads the next content-stream token into `alloc`
// (typically a per-page or command arena).
@(private)
csr_read_top_array_chunk :: proc(r: ^Content_Stream_Reader, alloc: mem.Allocator) -> (arr: pdf.Array, more: bool, ok: bool) {
	stack_items: [16]pdf.Object = ---
	n_stack := 0
	items: [dynamic]pdf.Object
	use_dyn := false
	push_item :: #force_inline proc(stack: ^[16]pdf.Object, n: ^int, dyn: ^[dynamic]pdf.Object, use_dyn: ^bool, val: pdf.Object, alloc: mem.Allocator) {
		if !use_dyn^ && n^ < len(stack) {
			stack[n^] = val
			n^ += 1
		} else {
			if !use_dyn^ {
				dyn^ = make([dynamic]pdf.Object, 0, 32, alloc)
				append(dyn, ..stack[:n^])
				use_dyn^ = true
			}
			append(dyn, val)
		}
	}
	word_buf: [512]u8 = ---

	for {
		csr_skip_ws_and_comments(r)
		b, ok_b := csr_peek_byte(r)
		if !ok_b {
			r.in_long_array = false
			return {}, false, false
		}
		cur_len := len(items) if use_dyn else n_stack
		if b == ']' {
			_, _ = csr_next_byte(r)
			r.in_long_array = false
			if use_dyn {
				return pdf.Array{items = items[:]}, false, true
			}
			out := make([]pdf.Object, n_stack, alloc)
			copy(out, stack_items[:n_stack])
			return pdf.Array{items = out}, false, true
		}
		if cur_len >= MAX_ARRAY_CHUNK {
			r.in_long_array = true
			if use_dyn {
				return pdf.Array{items = items[:]}, true, true
			}
			out := make([]pdf.Object, n_stack, alloc)
			copy(out, stack_items[:n_stack])
			return pdf.Array{items = out}, true, true
		}

		switch b {
		case '[', '<':
			sub_obj, ok_sub := token_to_pdf_object(r, alloc)
			if !ok_sub {
				r.in_long_array = false
				return {}, false, false
			}
			push_item(&stack_items, &n_stack, &items, &use_dyn, sub_obj, alloc)
		case '/':
			_, _ = csr_next_byte(r)
			nm, ok_nm := csr_read_name(r, alloc)
			if !ok_nm {
				r.in_long_array = false
				return {}, false, false
			}
			push_item(&stack_items, &n_stack, &items, &use_dyn, pdf.Object(pdf.Name(nm)), alloc)
		case '(':
			_, _ = csr_next_byte(r)
			sbytes, ok_s := csr_read_literal_string(r, alloc)
			if !ok_s {
				r.in_long_array = false
				return {}, false, false
			}
			push_item(&stack_items, &n_stack, &items, &use_dyn, pdf.Object(pdf.Pdf_String{bytes = sbytes, is_hex = false}), alloc)
		case '>', ')', '{', '}':
			r.in_long_array = false
			return {}, false, false
		case:
			wn, has_dot := csr_read_bare_word_buf(r, &word_buf)
			w := string(word_buf[:wn])
			if len(w) == 0 {
				r.in_long_array = false
				return {}, false, false
			}
			val: pdf.Object
			b0 := w[0]
			if (b0 >= '0' && b0 <= '9') || b0 == '-' || b0 == '+' || b0 == '.' {
				iv, rv, nk := csr_parse_word_number(w, has_dot)
				if nk == 1 {
					val = iv
				} else if nk == 2 {
					val = rv
				} else if w == "-" || w == "+" || w == "." {
					// Degenerate zero-digit number token inside array (e.g. bug1953099 `-(e)` in TJ)
					val = f64(0.0)
				} else {
					r.in_long_array = false
					return {}, false, false
				}
			} else if w == "true" {
				val = true
			} else if w == "false" {
				val = false
			} else if w == "null" {
				val = nil
			} else {
				r.in_long_array = false
				return {}, false, false
			}
			push_item(&stack_items, &n_stack, &items, &use_dyn, val, alloc)
		}
	}
}

content_stream_next_token :: proc(
	r: ^Content_Stream_Reader,
	alloc: mem.Allocator,
) -> Content_Token {
	if r.token_count >= MAX_CONTENT_TOKENS {
		return Content_Token{kind = .Error}
	}
	if r.in_long_array {
		r.token_count += 1
		arr, more, ok_arr := csr_read_top_array_chunk(r, alloc)
		if !ok_arr {
			return Content_Token{kind = .Error}
		}
		return Content_Token{kind = .Array, arr = arr, more_array_chunks = more}
	}
	csr_skip_ws_and_comments(r)
	b, ok := csr_peek_byte(r)
	if !ok {
		return Content_Token{kind = .EOF}
	}
	r.token_count += 1

	switch b {
	case '[':
		_, _ = csr_next_byte(r)
		arr, more, ok_arr := csr_read_top_array_chunk(r, alloc)
		if !ok_arr {
			return Content_Token{kind = .Error}
		}
		return Content_Token{kind = .Array, arr = arr, more_array_chunks = more}

	case '<':
		obj, ok_o := token_to_pdf_object(r, alloc)
		if !ok_o {
			return Content_Token{kind = .Error}
		}
		switch v in obj {
		case pdf.Array:
			return Content_Token{kind = .Array, arr = v}
		case pdf.Dict:
			return Content_Token{kind = .Dict, dict = v}
		case pdf.Pdf_String:
			return Content_Token{kind = .String, str_bytes = v.bytes}
		case bool, i64, f64, pdf.Name, pdf.Stream_Ref, pdf.Obj_Ref:
			return Content_Token{kind = .Error}
		}
		return Content_Token{kind = .Error}

	case '/':
		_, _ = csr_next_byte(r)
		nm, ok_nm := csr_read_name(r, alloc)
		if !ok_nm {
			return Content_Token{kind = .Error}
		}
		return Content_Token{kind = .Name, text = nm}

	case '(':
		_, _ = csr_next_byte(r)
		sbytes, ok_s := csr_read_literal_string(r, alloc)
		if !ok_s {
			return Content_Token{kind = .Error}
		}
		return Content_Token{kind = .String, str_bytes = sbytes}

	case ']', '>', ')':
		_, _ = csr_next_byte(r)
		return Content_Token{kind = .Error}

	case '{', '}':
		_, _ = csr_next_byte(r)
		return Content_Token{kind = .Error}

	case:
		w: string
		has_dot := false
		word_buf: [512]u8 = ---
		if len(r.pushback) == 0 && !r.pending_sep && r.cur_pos < r.cur_len {
			src := r.cur_buf
			pos := r.cur_pos
			lim := r.cur_len
			start := pos
			#no_bounds_check for pos < lim && PDF_CHAR_CLASS[src[pos]] == 0 {
				if src[pos] == '.' {
					has_dot = true
				}
				pos += 1
			}
			if pos < lim {
				r.cur_pos = pos
				w = string(src[start:pos])
			} else {
				wn: int
				wn, has_dot = csr_read_bare_word_buf(r, &word_buf)
				w = string(word_buf[:wn])
			}
		} else {
			wn: int
			wn, has_dot = csr_read_bare_word_buf(r, &word_buf)
			w = string(word_buf[:wn])
		}
		if len(w) > 0 {
			b0 := w[0]
			if (b0 >= '0' && b0 <= '9') || b0 == '-' || b0 == '+' || b0 == '.' {
				iv, rv, nk := csr_parse_word_number(w, has_dot)
				if nk == 1 {
					return Content_Token{kind = .Int, int_val = iv}
				}
				if nk == 2 {
					return Content_Token{kind = .Real, real_val = rv}
				}
			} else {
				if len(w) == 2 && w[0] == 'B' && w[1] == 'I' {
					ii, ok_ii := csr_read_inline_image(r, alloc)
					if !ok_ii {
						return Content_Token{kind = .Error}
					}
					return Content_Token{kind = .Inline_Image, inline_image = ii}
				}
				if len(w) == 4 && w == "true" {
					return Content_Token{kind = .Bool, bool_val = true}
				}
				if len(w) == 5 && w == "false" {
					return Content_Token{kind = .Bool, bool_val = false}
				}
				if len(w) == 4 && w == "null" {
					return Content_Token{kind = .Null}
				}
			}
		}
		if len(w) <= len(r.kw_scratch) {
			copy(r.kw_scratch[:len(w)], w)
			return Content_Token{kind = .Keyword, text = string(r.kw_scratch[:len(w)])}
		}
		k_buf := make([]u8, len(w), alloc)
		copy(k_buf, w)
		return Content_Token{kind = .Keyword, text = string(k_buf)}
	}
}
