package haydee_common

import "core:mem"
import "core:sync"

// Arena 2 (ADR-002): Session_Resource_Cache — thread-safe LRU cache bounded by total byte cost.
// Caches parsed fonts, CMaps, ICC profiles, frequent glyph outlines, and compiled Form XObjects
// across pages of the same document session.

Resource_Kind :: enum u8 {
	Generic = 0,
	Font,
	CMap,
	ICC_Profile,
	Glyph_Outline,
	Form_XObject,
	Image,
	Shading,
	Pattern,
}

Resource_Key :: struct {
	kind:      Resource_Kind,
	doc_id:    u64,
	object_id: u64,
	sub_id:    u64,
}

Cache_Evict_Proc :: #type proc(key: Resource_Key, payload: rawptr, byte_cost: uint, user_ctx: rawptr)

Cache_Entry :: struct {
	key:        Resource_Key,
	payload:    rawptr,
	byte_cost:  uint,
	evict_fn:   Cache_Evict_Proc,
	user_ctx:   rawptr,
	owns_bytes: bool,
	prev:       ^Cache_Entry,
	next:       ^Cache_Entry,
	free_next:  ^Cache_Entry,
}

Cache_Stats :: struct {
	used_bytes:  uint,
	max_bytes:   uint,
	entry_count: uint,
	max_entries: uint,
	hits:        u64,
	misses:      u64,
	evictions:   u64,
}

Session_Resource_Cache :: struct {
	node_arena:        Bounded_Arena,
	free_head:         ^Cache_Entry,
	entries:           map[Resource_Key]^Cache_Entry,
	head:              ^Cache_Entry, // MRU
	tail:              ^Cache_Entry, // LRU
	used_bytes:        uint,
	max_bytes:         uint,
	entry_count:       uint,
	max_entries:       uint,
	hits:              u64,
	misses:            u64,
	evictions:         u64,
	backing_allocator: mem.Allocator,
	mutex:             sync.Mutex,
}

@(require_results)
session_cache_init :: proc(
	c: ^Session_Resource_Cache,
	max_bytes: uint = DEFAULT_SESSION_CACHE_BUDGET,
	max_entries: uint = 0,
	backing_allocator := context.allocator,
) -> mem.Allocator_Error {
	c^ = {}
	c.max_bytes = max_bytes
	c.backing_allocator = backing_allocator

	if max_bytes == 0 {
		c.max_entries = 0
		return nil
	}

	eff_max_entries := max_entries if max_entries > 0 else max(uint(4096), max_bytes / 64)
	c.max_entries = eff_max_entries

	// Bound the virtual arena holding Cache_Entry metadata nodes and recycle evicted nodes via free_head.
	node_bytes, mul_ok := checked_mul(eff_max_entries, uint(size_of(Cache_Entry)))
	if !mul_ok {
		node_bytes = 64 * mem.Megabyte
		c.max_entries = node_bytes / uint(size_of(Cache_Entry))
	}
	node_budget, pad_ok := checked_add(node_bytes, uint(4096))
	if !pad_ok {
		node_budget = node_bytes
	}

	if err := bounded_arena_init(&c.node_arena, max(node_budget, uint(mem.PAGE_SIZE)), single_thread = true); err != nil {
		c^ = {}
		return err
	}

	entries_map, map_err := make(map[Resource_Key]^Cache_Entry, 64, backing_allocator)
	if map_err != nil {
		bounded_arena_destroy(&c.node_arena)
		c^ = {}
		return map_err
	}
	c.entries = entries_map
	return nil
}

session_cache_destroy :: proc(c: ^Session_Resource_Cache) {
	if c == nil {
		return
	}
	session_cache_clear(c)
	sync.mutex_lock(&c.mutex)
	delete(c.entries)
	bounded_arena_destroy(&c.node_arena)
	c.head = nil
	c.tail = nil
	c.free_head = nil
	c.used_bytes = 0
	c.entry_count = 0
	sync.mutex_unlock(&c.mutex)
	c^ = {}
}

session_cache_clear :: proc(c: ^Session_Resource_Cache) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)

	curr := c.tail
	for curr != nil {
		prev := curr.prev
		_release_entry_payload(c, curr)
		_recycle_entry_node(c, curr)
		curr = prev
	}
	clear(&c.entries)
	c.head = nil
	c.tail = nil
	c.used_bytes = 0
	c.entry_count = 0
}

// Stores an externally owned payload pointer with an explicit byte cost and optional eviction callback.
// Rejects items whose byte_cost exceeds max_bytes without disturbing existing entries.
@(require_results)
session_cache_put :: proc(
	c: ^Session_Resource_Cache,
	key: Resource_Key,
	payload: rawptr,
	byte_cost: uint,
	evict_fn: Cache_Evict_Proc = nil,
	user_ctx: rawptr = nil,
) -> bool {
	if c == nil || c.max_bytes == 0 || c.max_entries == 0 || byte_cost > c.max_bytes {
		return false
	}

	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)

	if existing, found := c.entries[key]; found {
		old_payload := existing.payload
		old_cost := existing.byte_cost
		old_owns := existing.owns_bytes
		old_evict := existing.evict_fn
		old_ctx := existing.user_ctx

		c.used_bytes -= old_cost
		existing.payload = nil
		existing.byte_cost = 0
		existing.owns_bytes = false
		existing.evict_fn = nil
		existing.user_ctx = nil

		if old_owns && old_payload != nil {
			slice := ([^]u8)(old_payload)[:old_cost]
			delete(slice, c.backing_allocator)
		} else if old_evict != nil && old_payload != payload {
			old_evict(key, old_payload, old_cost, old_ctx)
		}

		if !_evict_to_fit_locked(c, byte_cost, skip_entry = existing) {
			_unlink_entry_locked(c, existing)
			delete_key(&c.entries, key)
			c.entry_count -= 1
			_recycle_entry_node(c, existing)
			return false
		}

		existing.payload = payload
		existing.byte_cost = byte_cost
		existing.evict_fn = evict_fn
		existing.user_ctx = user_ctx
		existing.owns_bytes = false
		c.used_bytes += byte_cost
		_move_to_front_locked(c, existing)
		return true
	}

	if !_evict_to_fit_locked(c, byte_cost, skip_entry = nil) {
		return false
	}
	for c.entry_count >= c.max_entries {
		if !_evict_lru_locked(c, nil) {
			return false
		}
	}

	node, alloc_ok := _alloc_entry_node(c)
	if !alloc_ok {
		return false
	}

	node^ = Cache_Entry{
		key       = key,
		payload   = payload,
		byte_cost = byte_cost,
		evict_fn  = evict_fn,
		user_ctx  = user_ctx,
	}

	c.entries[key] = node
	c.used_bytes += byte_cost
	c.entry_count += 1
	_insert_front_locked(c, node)
	return true
}

// Clones `data` into cache-owned storage and tracks `len(data)` as its byte cost.
@(require_results)
session_cache_put_bytes :: proc(c: ^Session_Resource_Cache, key: Resource_Key, data: []byte) -> (stored: []byte, ok: bool) {
	if c == nil || c.max_bytes == 0 || c.max_entries == 0 || uint(len(data)) > c.max_bytes {
		return nil, false
	}

	buf, alloc_err := make([]u8, len(data), c.backing_allocator)
	if alloc_err != nil {
		return nil, false
	}
	if len(data) > 0 {
		copy(buf, data)
	}

	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)

	cost := uint(len(data))
	if existing, found := c.entries[key]; found {
		c.used_bytes -= existing.byte_cost
		_release_entry_payload(c, existing)
		if !_evict_to_fit_locked(c, cost, skip_entry = existing) {
			_unlink_entry_locked(c, existing)
			delete_key(&c.entries, key)
			c.entry_count -= 1
			_recycle_entry_node(c, existing)
			delete(buf, c.backing_allocator)
			return nil, false
		}
		existing.payload = raw_data(buf)
		existing.byte_cost = cost
		existing.owns_bytes = true
		existing.evict_fn = nil
		existing.user_ctx = nil
		c.used_bytes += cost
		_move_to_front_locked(c, existing)
		return buf, true
	}

	if !_evict_to_fit_locked(c, cost, skip_entry = nil) {
		delete(buf, c.backing_allocator)
		return nil, false
	}
	for c.entry_count >= c.max_entries {
		if !_evict_lru_locked(c, nil) {
			delete(buf, c.backing_allocator)
			return nil, false
		}
	}

	node, alloc_ok := _alloc_entry_node(c)
	if !alloc_ok {
		delete(buf, c.backing_allocator)
		return nil, false
	}

	node^ = Cache_Entry{
		key        = key,
		payload    = raw_data(buf),
		byte_cost  = cost,
		owns_bytes = true,
	}

	c.entries[key] = node
	c.used_bytes += cost
	c.entry_count += 1
	_insert_front_locked(c, node)
	return buf, true
}

@(require_results)
session_cache_get :: proc(c: ^Session_Resource_Cache, key: Resource_Key) -> (payload: rawptr, byte_cost: uint, ok: bool) {
	if c == nil || c.max_bytes == 0 {
		return nil, 0, false
	}
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)

	entry, found := c.entries[key]
	if !found {
		c.misses += 1
		return nil, 0, false
	}
	c.hits += 1
	_move_to_front_locked(c, entry)
	return entry.payload, entry.byte_cost, true
}

// Copies cached byte payload into `allocator` safely under the cache mutex.
@(require_results)
session_cache_copy_bytes :: proc(
	c: ^Session_Resource_Cache,
	key: Resource_Key,
	allocator := context.allocator,
) -> (data: []byte, ok: bool) {
	if c == nil || c.max_bytes == 0 {
		return nil, false
	}
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)

	entry, found := c.entries[key]
	if !found || !entry.owns_bytes {
		c.misses += 1
		return nil, false
	}
	c.hits += 1
	_move_to_front_locked(c, entry)

	if entry.byte_cost == 0 {
		return nil, true
	}
	out, alloc_err := make([]u8, entry.byte_cost, allocator)
	if alloc_err != nil {
		return nil, false
	}
	src := ([^]u8)(entry.payload)[:entry.byte_cost]
	copy(out, src)
	return out, true
}

session_cache_remove :: proc(c: ^Session_Resource_Cache, key: Resource_Key) -> bool {
	if c == nil || c.max_bytes == 0 {
		return false
	}
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)

	entry, found := c.entries[key]
	if !found {
		return false
	}
	_unlink_entry_locked(c, entry)
	delete_key(&c.entries, key)
	c.used_bytes -= entry.byte_cost
	c.entry_count -= 1
	_release_entry_payload(c, entry)
	_recycle_entry_node(c, entry)
	return true
}

// Evicts LRU entries until used_bytes <= target_bytes. Returns bytes freed.
session_cache_evict_to :: proc(c: ^Session_Resource_Cache, target_bytes: uint) -> uint {
	if c == nil || c.max_bytes == 0 {
		return 0
	}
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)

	before := c.used_bytes
	for c.used_bytes > target_bytes {
		if !_evict_lru_locked(c, nil) {
			break
		}
	}
	return before - c.used_bytes
}

@(require_results)
session_cache_stats :: proc(c: ^Session_Resource_Cache) -> Cache_Stats {
	if c == nil {
		return {}
	}
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	return Cache_Stats{
		used_bytes  = c.used_bytes,
		max_bytes   = c.max_bytes,
		entry_count = c.entry_count,
		max_entries = c.max_entries,
		hits        = c.hits,
		misses      = c.misses,
		evictions   = c.evictions,
	}
}

@(private="file")
_evict_to_fit_locked :: proc(c: ^Session_Resource_Cache, needed: uint, skip_entry: ^Cache_Entry) -> bool {
	for {
		next_used, ok := checked_add(c.used_bytes, needed)
		if ok && next_used <= c.max_bytes {
			return true
		}
		if !_evict_lru_locked(c, skip_entry) {
			return false
		}
	}
}

@(private="file")
_evict_lru_locked :: proc(c: ^Session_Resource_Cache, skip_entry: ^Cache_Entry) -> bool {
	victim := c.tail
	if victim == skip_entry {
		victim = victim.prev if victim != nil else nil
	}
	if victim == nil {
		return false
	}
	_unlink_entry_locked(c, victim)
	delete_key(&c.entries, victim.key)
	c.used_bytes -= victim.byte_cost
	c.entry_count -= 1
	c.evictions += 1
	_release_entry_payload(c, victim)
	_recycle_entry_node(c, victim)
	return true
}

@(private="file")
_release_entry_payload :: proc(c: ^Session_Resource_Cache, e: ^Cache_Entry) {
	if e.owns_bytes {
		if e.payload != nil {
			slice := ([^]u8)(e.payload)[:e.byte_cost]
			delete(slice, c.backing_allocator)
		}
	} else if e.evict_fn != nil {
		e.evict_fn(e.key, e.payload, e.byte_cost, e.user_ctx)
	}
	e.payload = nil
	e.byte_cost = 0
	e.owns_bytes = false
	e.evict_fn = nil
	e.user_ctx = nil
}

@(private="file")
_alloc_entry_node :: proc(c: ^Session_Resource_Cache) -> (node: ^Cache_Entry, ok: bool) {
	if c.free_head != nil {
		node = c.free_head
		c.free_head = node.free_next
		node^ = {}
		return node, true
	}
	ptr, err := arena_new(&c.node_arena, Cache_Entry)
	if err != nil {
		return nil, false
	}
	return ptr, true
}

@(private="file")
_recycle_entry_node :: proc(c: ^Session_Resource_Cache, e: ^Cache_Entry) {
	e^ = {}
	e.free_next = c.free_head
	c.free_head = e
}

@(private="file")
_insert_front_locked :: proc(c: ^Session_Resource_Cache, e: ^Cache_Entry) {
	e.prev = nil
	e.next = c.head
	if c.head != nil {
		c.head.prev = e
	} else {
		c.tail = e
	}
	c.head = e
}

@(private="file")
_unlink_entry_locked :: proc(c: ^Session_Resource_Cache, e: ^Cache_Entry) {
	if e.prev != nil {
		e.prev.next = e.next
	} else {
		c.head = e.next
	}
	if e.next != nil {
		e.next.prev = e.prev
	} else {
		c.tail = e.prev
	}
	e.prev = nil
	e.next = nil
}

@(private="file")
_move_to_front_locked :: proc(c: ^Session_Resource_Cache, e: ^Cache_Entry) {
	if c.head == e {
		return
	}
	_unlink_entry_locked(c, e)
	_insert_front_locked(c, e)
}
