package haydee_font

import "base:runtime"
import "core:slice"
import pdf "../pdf"

// -----------------------------------------------------------------------------
// O(log N) Hostile-Safe CID /W & /W2 Interval Tables
// -----------------------------------------------------------------------------

@(private)
_cid_w_init :: proc(m: ^CID_Width_Map, default_w: f64, allocator := context.allocator) {
	m^ = CID_Width_Map{
		default_w = default_w,
		entries   = make([dynamic]CID_W_Entry, allocator),
		max_hi    = make([dynamic]i64, allocator),
		max_seq   = make([dynamic]u32, allocator),
		pool      = make([dynamic]f64, allocator),
	}
}

@(private)
_cid_w_destroy :: proc(m: ^CID_Width_Map) {
	delete(m.entries)
	delete(m.max_hi)
	delete(m.max_seq)
	delete(m.pool)
	m^ = {}
}

@(private)
_cid_w2_init :: proc(m: ^CID_W2_Map, default_vy, default_w1: f64, allocator := context.allocator) {
	m^ = CID_W2_Map{
		default_vy = default_vy,
		default_w1 = default_w1,
		entries    = make([dynamic]CID_W2_Entry, allocator),
		max_hi     = make([dynamic]i64, allocator),
		max_seq    = make([dynamic]u32, allocator),
		pool       = make([dynamic]CID_W2_Triple, allocator),
	}
}

@(private)
_cid_w2_destroy :: proc(m: ^CID_W2_Map) {
	delete(m.entries)
	delete(m.max_hi)
	delete(m.max_seq)
	delete(m.pool)
	m^ = {}
}

@(private)
_parse_cid_w_array :: proc(doc: ^pdf.Document, arr: pdf.Array, m: ^CID_Width_Map, allocator: runtime.Allocator) {
	items := arr.items
	reserve(&m.entries, min(len(items) / 2, 262_144))
	reserve(&m.pool, min(len(items) / 2, 262_144))
	i := 0
	for i < len(items) && len(m.entries) < MAX_CID_W_ENTRIES {
		c_first, ok1 := _obj_resolve_int(doc, items[i], allocator)
		if !ok1 {
			i += 1
			continue
		}
		if i + 1 >= len(items) {
			break
		}

		// Form 1: `c [w0 w1 ...]`
		second := items[i + 1]
		if sub_arr, sub_owned, is_arr := _obj_resolve_array(doc, second, allocator); is_arr {
			n := len(sub_arr.items)
			if n > 0 && c_first <= max(i64) - i64(n) + 1 {
				off := u32(len(m.pool))
				actual_cnt := u32(0)
				for wi in 0..<n {
					wval, wok := _obj_resolve_number(doc, sub_arr.items[wi], allocator)
					if !wok {
						wval = m.default_w
					}
					if _, aerr := append(&m.pool, wval); aerr != nil {
						break
					}
					actual_cnt += 1
				}
				if actual_cnt > 0 {
					seq := m.next_seq
					m.next_seq += 1
					_, _ = append(&m.entries, CID_W_Entry{
						c_first  = c_first,
						c_last   = c_first + i64(actual_cnt) - 1,
						is_array = true,
						arr_off  = off,
						arr_len  = actual_cnt,
						seq      = seq,
					})
				}
			}
			_free_if_owned(&sub_owned, allocator)
			i += 2
			continue
		}

		// Form 2: `c_first c_last w`
		if i + 2 >= len(items) {
			break
		}
		c_last, ok2 := _obj_resolve_int(doc, second, allocator)
		w_val, ok3  := _obj_resolve_number(doc, items[i + 2], allocator)
		if ok2 && ok3 && c_first <= c_last {
			seq := m.next_seq
			m.next_seq += 1
			_, _ = append(&m.entries, CID_W_Entry{
				c_first   = c_first,
				c_last    = c_last,
				uniform_w = w_val,
				seq       = seq,
			})
			i += 3
			continue
		}
		i += 1
	}

	_cid_w_build_index(m)
}

@(private)
_parse_cid_w2_array :: proc(doc: ^pdf.Document, arr: pdf.Array, m: ^CID_W2_Map, allocator: runtime.Allocator) {
	items := arr.items
	reserve(&m.entries, min(len(items) / 2, 65_536))
	reserve(&m.pool, min(len(items) / 2, 65_536))
	i := 0
	for i < len(items) && len(m.entries) < MAX_CID_W_ENTRIES {
		c_first, ok1 := _obj_resolve_int(doc, items[i], allocator)
		if !ok1 {
			i += 1
			continue
		}
		if i + 1 >= len(items) {
			break
		}

		// Form 1: `c [w1_0 vx_0 vy_0  w1_1 vx_1 vy_1 ...]`
		second := items[i + 1]
		if sub_arr, sub_owned, is_arr := _obj_resolve_array(doc, second, allocator); is_arr {
			n_triples := len(sub_arr.items) / 3
			if n_triples > 0 && c_first <= max(i64) - i64(n_triples) + 1 {
				off := u32(len(m.pool))
				actual_cnt := u32(0)
				for k in 0..<n_triples {
					w1, _ := _obj_resolve_number(doc, sub_arr.items[k * 3 + 0], allocator)
					vx, _ := _obj_resolve_number(doc, sub_arr.items[k * 3 + 1], allocator)
					vy, _ := _obj_resolve_number(doc, sub_arr.items[k * 3 + 2], allocator)
					if _, aerr := append(&m.pool, CID_W2_Triple{w1 = w1, vx = vx, vy = vy}); aerr != nil {
						break
					}
					actual_cnt += 1
				}
				if actual_cnt > 0 {
					seq := m.next_seq
					m.next_seq += 1
					_, _ = append(&m.entries, CID_W2_Entry{
						c_first  = c_first,
						c_last   = c_first + i64(actual_cnt) - 1,
						is_array = true,
						arr_off  = off,
						arr_len  = actual_cnt,
						seq      = seq,
					})
				}
			}
			_free_if_owned(&sub_owned, allocator)
			i += 2
			continue
		}

		// Form 2: `c_first c_last w1 vx vy`
		if i + 4 >= len(items) {
			break
		}
		c_last, ok2 := _obj_resolve_int(doc, second, allocator)
		w1, ok3     := _obj_resolve_number(doc, items[i + 2], allocator)
		vx, ok4     := _obj_resolve_number(doc, items[i + 3], allocator)
		vy, ok5     := _obj_resolve_number(doc, items[i + 4], allocator)
		if ok2 && ok3 && ok4 && ok5 && c_first <= c_last {
			seq := m.next_seq
			m.next_seq += 1
			_, _ = append(&m.entries, CID_W2_Entry{
				c_first = c_first,
				c_last  = c_last,
				uniform = CID_W2_Triple{w1 = w1, vx = vx, vy = vy},
				seq     = seq,
			})
			i += 5
			continue
		}
		i += 1
	}

	_cid_w2_build_index(m)
}

@(private)
_cid_w_build_index :: proc(m: ^CID_Width_Map) {
	if len(m.entries) == 0 {
		m.is_disjoint = true
		return
	}
	slice.sort_by(m.entries[:], proc(a, b: CID_W_Entry) -> bool {
		return a.c_first < b.c_first || (a.c_first == b.c_first && a.seq < b.seq)
	})
	disjoint := true
	for k in 0..<len(m.entries) - 1 {
		if m.entries[k].c_last >= m.entries[k + 1].c_first {
			disjoint = false
			break
		}
	}
	m.is_disjoint = disjoint
	if disjoint {
		return
	}

	resize(&m.max_hi, len(m.entries))
	resize(&m.max_seq, len(m.entries))
	stack: [128]struct{ l, r: int, visited: bool }
	sp := 0
	stack[sp] = {0, len(m.entries) - 1, false}
	sp += 1
	for sp > 0 {
		sp -= 1
		cur := stack[sp]
		if cur.l > cur.r { continue }
		mid := cur.l + (cur.r - cur.l) / 2
		if !cur.visited {
			stack[sp] = {cur.l, cur.r, true}; sp += 1
			if mid + 1 <= cur.r { stack[sp] = {mid + 1, cur.r, false}; sp += 1 }
			if cur.l <= mid - 1 { stack[sp] = {cur.l, mid - 1, false}; sp += 1 }
		} else {
			mh := m.entries[mid].c_last
			ms := m.entries[mid].seq
			if cur.l <= mid - 1 {
				lm := cur.l + (mid - 1 - cur.l) / 2
				mh = max(mh, m.max_hi[lm])
				ms = max(ms, m.max_seq[lm])
			}
			if mid + 1 <= cur.r {
				rm := mid + 1 + (cur.r - (mid + 1)) / 2
				mh = max(mh, m.max_hi[rm])
				ms = max(ms, m.max_seq[rm])
			}
			m.max_hi[mid] = mh
			m.max_seq[mid] = ms
		}
	}
}

@(private)
_cid_w2_build_index :: proc(m: ^CID_W2_Map) {
	if len(m.entries) == 0 {
		m.is_disjoint = true
		return
	}
	slice.sort_by(m.entries[:], proc(a, b: CID_W2_Entry) -> bool {
		return a.c_first < b.c_first || (a.c_first == b.c_first && a.seq < b.seq)
	})
	disjoint := true
	for k in 0..<len(m.entries) - 1 {
		if m.entries[k].c_last >= m.entries[k + 1].c_first {
			disjoint = false
			break
		}
	}
	m.is_disjoint = disjoint
	if disjoint {
		return
	}

	resize(&m.max_hi, len(m.entries))
	resize(&m.max_seq, len(m.entries))
	stack: [128]struct{ l, r: int, visited: bool }
	sp := 0
	stack[sp] = {0, len(m.entries) - 1, false}
	sp += 1
	for sp > 0 {
		sp -= 1
		cur := stack[sp]
		if cur.l > cur.r { continue }
		mid := cur.l + (cur.r - cur.l) / 2
		if !cur.visited {
			stack[sp] = {cur.l, cur.r, true}; sp += 1
			if mid + 1 <= cur.r { stack[sp] = {mid + 1, cur.r, false}; sp += 1 }
			if cur.l <= mid - 1 { stack[sp] = {cur.l, mid - 1, false}; sp += 1 }
		} else {
			mh := m.entries[mid].c_last
			ms := m.entries[mid].seq
			if cur.l <= mid - 1 {
				lm := cur.l + (mid - 1 - cur.l) / 2
				mh = max(mh, m.max_hi[lm])
				ms = max(ms, m.max_seq[lm])
			}
			if mid + 1 <= cur.r {
				rm := mid + 1 + (cur.r - (mid + 1)) / 2
				mh = max(mh, m.max_hi[rm])
				ms = max(ms, m.max_seq[rm])
			}
			m.max_hi[mid] = mh
			m.max_seq[mid] = ms
		}
	}
}

@(private, require_results)
_cid_width_lookup :: proc "contextless" (m: ^CID_Width_Map, fallback_w: f64, cid: u32) -> f64 {
	if m == nil || len(m.entries) == 0 {
		return fallback_w
	}
	target := i64(cid)
	if m.is_disjoint {
		lo := 0
		hi := len(m.entries) - 1
		for lo <= hi {
			mid := lo + (hi - lo) / 2
			e := m.entries[mid]
			if target < e.c_first {
				hi = mid - 1
			} else if target > e.c_last {
				lo = mid + 1
			} else {
				if e.is_array {
					idx := target - e.c_first
					if idx >= 0 && idx < i64(e.arr_len) && int(e.arr_off + u32(idx)) < len(m.pool) {
						return m.pool[e.arr_off + u32(idx)]
					}
					return fallback_w
				}
				return e.uniform_w
			}
		}
		return fallback_w
	}

	stack: [64][2]int
	sp := 0
	stack[sp] = {0, len(m.entries) - 1}
	sp += 1
	found := false
	best_seq := u32(0)
	best_w := fallback_w

	for sp > 0 {
		sp -= 1
		l, r := stack[sp][0], stack[sp][1]
		if l > r { continue }
		mid := l + (r - l) / 2
		if target > m.max_hi[mid] { continue }
		if found && m.max_seq[mid] <= best_seq { continue }

		e := m.entries[mid]
		if e.c_first <= target && target <= e.c_last {
			if !found || e.seq > best_seq {
				if e.is_array {
					idx := target - e.c_first
					if idx >= 0 && idx < i64(e.arr_len) && int(e.arr_off + u32(idx)) < len(m.pool) {
						best_w = m.pool[e.arr_off + u32(idx)]
						best_seq = e.seq
						found = true
					}
				} else {
					best_w = e.uniform_w
					best_seq = e.seq
					found = true
				}
			}
		}
		if l <= mid - 1 {
			lm := l + (mid - 1 - l) / 2
			if m.max_hi[lm] >= target && (!found || m.max_seq[lm] > best_seq) && sp < len(stack) {
				stack[sp] = {l, mid - 1}
				sp += 1
			}
		}
		if e.c_first <= target && mid + 1 <= r {
			rm := mid + 1 + (r - (mid + 1)) / 2
			if m.max_hi[rm] >= target && (!found || m.max_seq[rm] > best_seq) && sp < len(stack) {
				stack[sp] = {mid + 1, r}
				sp += 1
			}
		}
	}
	return best_w
}

@(private, require_results)
_cid_w2_lookup :: proc "contextless" (m: ^CID_W2_Map, cid: u32, w0: f64) -> (w1, vx, vy: f64) {
	def_vx := w0 * 0.5
	if m == nil || len(m.entries) == 0 {
		return -1000.0 if m == nil else m.default_w1, def_vx, 880.0 if m == nil else m.default_vy
	}
	target := i64(cid)
	if m.is_disjoint {
		lo := 0
		hi := len(m.entries) - 1
		for lo <= hi {
			mid := lo + (hi - lo) / 2
			e := m.entries[mid]
			if target < e.c_first {
				hi = mid - 1
			} else if target > e.c_last {
				lo = mid + 1
			} else {
				if e.is_array {
					idx := target - e.c_first
					if idx >= 0 && idx < i64(e.arr_len) && int(e.arr_off + u32(idx)) < len(m.pool) {
						t := m.pool[e.arr_off + u32(idx)]
						return t.w1, t.vx, t.vy
					}
					return m.default_w1, def_vx, m.default_vy
				}
				return e.uniform.w1, e.uniform.vx, e.uniform.vy
			}
		}
		return m.default_w1, def_vx, m.default_vy
	}

	stack: [64][2]int
	sp := 0
	stack[sp] = {0, len(m.entries) - 1}
	sp += 1
	found := false
	best_seq := u32(0)
	best := CID_W2_Triple{w1 = m.default_w1, vx = def_vx, vy = m.default_vy}

	for sp > 0 {
		sp -= 1
		l, r := stack[sp][0], stack[sp][1]
		if l > r { continue }
		mid := l + (r - l) / 2
		if target > m.max_hi[mid] { continue }
		if found && m.max_seq[mid] <= best_seq { continue }

		e := m.entries[mid]
		if e.c_first <= target && target <= e.c_last {
			if !found || e.seq > best_seq {
				if e.is_array {
					idx := target - e.c_first
					if idx >= 0 && idx < i64(e.arr_len) && int(e.arr_off + u32(idx)) < len(m.pool) {
						best = m.pool[e.arr_off + u32(idx)]
						best_seq = e.seq
						found = true
					}
				} else {
					best = e.uniform
					best_seq = e.seq
					found = true
				}
			}
		}
		if l <= mid - 1 {
			lm := l + (mid - 1 - l) / 2
			if m.max_hi[lm] >= target && (!found || m.max_seq[lm] > best_seq) && sp < len(stack) {
				stack[sp] = {l, mid - 1}
				sp += 1
			}
		}
		if e.c_first <= target && mid + 1 <= r {
			rm := mid + 1 + (r - (mid + 1)) / 2
			if m.max_hi[rm] >= target && (!found || m.max_seq[rm] > best_seq) && sp < len(stack) {
				stack[sp] = {mid + 1, r}
				sp += 1
			}
		}
	}
	return best.w1, best.vx, best.vy
}

