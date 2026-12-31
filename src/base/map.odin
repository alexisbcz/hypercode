// Ported from vscode/src/vs/base/common/map.ts (MIT)
// The insertion-ordered map and set are Js_Map and Js_Set in js_map.odin.
package base

import "base:runtime"
import "core:math"
import "core:strings"

// Returns the stored value, storing `value` first if the key is missing.
get_or_set :: proc(m: ^Js_Map($K, $V), key: K, value: V) -> V {
	if existing, ok := js_map_get(m, key); ok do return existing
	js_map_set(m, key, value)
	return value
}

// Turns a uri into its identity, e.g. ext_uri_get_comparison_key. The result is allocated with `allocator`.
Resource_Map_Key_Fn :: struct {
	data: rawptr,
	call: proc(data: rawptr, resource: Uri, allocator: runtime.Allocator) -> string,
}

@(private = "file")
Resource_Map_Entry :: struct($T: typeid) {
	key:   string, // the string that the map uses as key
	uri:   Uri,
	value: T,
}

// Owns copies of the uris; values are stored bitwise and never destroyed. The zero value is ready to use.
Resource_Map :: struct($T: typeid) {
	entries:   Js_Map(string, Resource_Map_Entry(T)),
	to_key:    Resource_Map_Key_Fn,
	allocator: runtime.Allocator,
}

resource_map_init :: proc(m: ^Resource_Map($T), to_key := Resource_Map_Key_Fn{}, allocator := context.allocator) {
	m^ = {to_key = to_key, allocator = allocator}
	js_map_init(&m.entries, allocator)
}

resource_map_destroy :: proc(m: ^Resource_Map($T)) {
	resource_map_clear(m)
	js_map_destroy(&m.entries)
}

@(private = "file")
resource_key :: proc(m: ^Resource_Map($T), resource: Uri) -> string {
	if m.to_key.call != nil do return m.to_key.call(m.to_key.data, resource, context.temp_allocator)
	return uri_to_string(resource, false, context.temp_allocator)
}

resource_map_set :: proc(m: ^Resource_Map($T), resource: Uri, value: T) {
	if m.allocator.procedure == nil do resource_map_init(m, m.to_key)
	key := resource_key(m, resource)
	uri := uri_clone(resource, m.allocator)
	if p := js_map_get_ptr(&m.entries, key); p != nil {
		uri_destroy(p.uri, m.allocator)
		p.uri, p.value = uri, value
		return
	}
	owned := strings.clone(key, m.allocator)
	js_map_set(&m.entries, owned, Resource_Map_Entry(T){owned, uri, value})
}

resource_map_get :: proc(m: ^Resource_Map($T), resource: Uri) -> (value: T, ok: bool) #optional_ok {
	entry := js_map_get(&m.entries, resource_key(m, resource)) or_return
	return entry.value, true
}

// Borrowed until the next insertion or removal; nil when missing.
resource_map_get_ptr :: proc(m: ^Resource_Map($T), resource: Uri) -> ^T {
	entry := js_map_get_ptr(&m.entries, resource_key(m, resource))
	return nil if entry == nil else &entry.value
}

resource_map_has :: proc(m: ^Resource_Map($T), resource: Uri) -> bool {
	return js_map_has(&m.entries, resource_key(m, resource))
}

resource_map_len :: proc(m: ^Resource_Map($T)) -> int {
	return js_map_len(&m.entries)
}

resource_map_delete :: proc(m: ^Resource_Map($T), resource: Uri) -> (value: T, ok: bool) #optional_ok {
	entry := js_map_delete(&m.entries, resource_key(m, resource)) or_return
	uri_destroy(entry.uri, m.allocator)
	delete(entry.key, m.allocator)
	return entry.value, true
}

resource_map_clear :: proc(m: ^Resource_Map($T)) {
	for &e in m.entries.entries do if e.live {
		uri_destroy(e.value.uri, m.allocator)
		delete(e.key, m.allocator)
	}
	js_map_clear(&m.entries)
}

// for uri, value in resource_map_next(m, &cursor) { ... }  The uri is borrowed until its entry is replaced or removed.
resource_map_next :: proc(m: ^Resource_Map($T), cursor: ^Js_Map_Cursor) -> (resource: Uri, value: T, ok: bool) {
	_, entry, found := js_map_next(&m.entries, cursor)
	return entry.uri, entry.value, found
}

// The zero value is ready to use.
Resource_Set :: struct {
	m: Resource_Map(struct{}),
}

resource_set_init :: proc(s: ^Resource_Set, to_key := Resource_Map_Key_Fn{}, allocator := context.allocator) {
	resource_map_init(&s.m, to_key, allocator)
}
resource_set_destroy :: proc(s: ^Resource_Set) {resource_map_destroy(&s.m)}
resource_set_add :: proc(s: ^Resource_Set, resource: Uri) {resource_map_set(&s.m, resource, struct{}{})}
resource_set_has :: proc(s: ^Resource_Set, resource: Uri) -> bool {return resource_map_has(&s.m, resource)}
resource_set_len :: proc(s: ^Resource_Set) -> int {return resource_map_len(&s.m)}
resource_set_clear :: proc(s: ^Resource_Set) {resource_map_clear(&s.m)}
resource_set_delete :: proc(s: ^Resource_Set, resource: Uri) -> bool {
	_, ok := resource_map_delete(&s.m, resource)
	return ok
}
resource_set_next :: proc(s: ^Resource_Set, cursor: ^Js_Map_Cursor) -> (resource: Uri, ok: bool) {
	uri, _, found := resource_map_next(&s.m, cursor)
	return uri, found
}

@(private = "file")
Lru_Entry :: struct($K, $V: typeid) {
	key:   K,
	value: V,
}

// `on_drop` runs for every key and value that leaves the cache, except when lru_cache_remove hands them out. Use it to
// free them.
Lru_Cache :: struct($K, $V: typeid) {
	items:   Js_Map(K, Lru_Entry(K, V)), // least recently used first
	limit:   int,
	ratio:   f64,
	data:    rawptr,
	on_drop: proc(data: rawptr, key: K, value: V),
}

// When the cache outgrows `limit`, it is trimmed to `limit * ratio` entries.
lru_cache_init :: proc(c: ^Lru_Cache($K, $V), limit: int, ratio: f64 = 1, allocator := context.allocator) {
	c^ = {limit = limit, ratio = clamp(ratio, 0, 1)}
	js_map_init(&c.items, allocator)
}

lru_cache_destroy :: proc(c: ^Lru_Cache($K, $V)) {
	lru_cache_clear(c)
	js_map_destroy(&c.items)
}

@(private = "file")
drop_oldest :: proc(c: ^Lru_Cache($K, $V), new_size: int) {
	cursor: Js_Map_Cursor
	for js_map_len(&c.items) > max(new_size, 0) {
		key, entry, _ := js_map_next(&c.items, &cursor)
		js_map_delete(&c.items, key)
		if c.on_drop != nil do c.on_drop(c.data, entry.key, entry.value)
	}
}

@(private = "file")
check_trim :: proc(c: ^Lru_Cache($K, $V)) {
	if js_map_len(&c.items) > c.limit do drop_oldest(c, int(math.floor(f64(c.limit) * c.ratio + 0.5)))
}

lru_cache_clear :: proc(c: ^Lru_Cache($K, $V)) {drop_oldest(c, 0)}

lru_cache_len :: proc(c: ^Lru_Cache($K, $V)) -> int {return js_map_len(&c.items)}

lru_cache_set_limit :: proc(c: ^Lru_Cache($K, $V), limit: int) {
	c.limit = limit
	check_trim(c)
}

lru_cache_set_ratio :: proc(c: ^Lru_Cache($K, $V), ratio: f64) {
	c.ratio = clamp(ratio, 0, 1)
	check_trim(c)
}

lru_cache_has :: proc(c: ^Lru_Cache($K, $V), key: K) -> bool {return js_map_has(&c.items, key)}

// Marks the entry as most recently used.
lru_cache_get :: proc(c: ^Lru_Cache($K, $V), key: K) -> (value: V, ok: bool) #optional_ok {
	entry := js_map_delete(&c.items, key) or_return
	js_map_set(&c.items, entry.key, entry)
	return entry.value, true
}

// Does not change the order.
lru_cache_peek :: proc(c: ^Lru_Cache($K, $V), key: K) -> (value: V, ok: bool) #optional_ok {
	entry := js_map_get(&c.items, key) or_return
	return entry.value, true
}

// Replacing a value drops the old key as well.
lru_cache_set :: proc(c: ^Lru_Cache($K, $V), key: K, value: V) {
	old, replaced := js_map_delete(&c.items, key)
	js_map_set(&c.items, key, Lru_Entry(K, V){key, value})
	if replaced && c.on_drop != nil do c.on_drop(c.data, old.key, old.value)
	check_trim(c)
}

// Hands out the stored key and value.
lru_cache_remove :: proc(c: ^Lru_Cache($K, $V), key: K) -> (stored_key: K, value: V, ok: bool) {
	entry := js_map_delete(&c.items, key) or_return
	return entry.key, entry.value, true
}

// for key, value in lru_cache_next(c, &cursor) { ... }  Least recently used first; do not call lru_cache_get meanwhile.
lru_cache_next :: proc(c: ^Lru_Cache($K, $V), cursor: ^Js_Map_Cursor) -> (key: K, value: V, ok: bool) {
	_, entry, found := js_map_next(&c.items, cursor)
	return entry.key, entry.value, found
}

// A map that allows access both by keys and values. Values need to be unique. The zero value is ready to use.
Bidirectional_Map :: struct($K, $V: typeid) {
	by_key:   Js_Map(K, V), // iterate with js_map_next
	by_value: Js_Map(V, K),
}

bidirectional_map_init :: proc(m: ^Bidirectional_Map($K, $V), allocator := context.allocator) {
	js_map_init(&m.by_key, allocator)
	js_map_init(&m.by_value, allocator)
}

bidirectional_map_destroy :: proc(m: ^Bidirectional_Map($K, $V)) {
	js_map_destroy(&m.by_key)
	js_map_destroy(&m.by_value)
}

bidirectional_map_clear :: proc(m: ^Bidirectional_Map($K, $V)) {
	js_map_clear(&m.by_key)
	js_map_clear(&m.by_value)
}

bidirectional_map_set :: proc(m: ^Bidirectional_Map($K, $V), key: K, value: V) {
	if previous, ok := js_map_get(&m.by_key, key); ok do js_map_delete(&m.by_value, previous)
	js_map_set(&m.by_key, key, value)
	js_map_set(&m.by_value, value, key)
}

bidirectional_map_get :: proc(m: ^Bidirectional_Map($K, $V), key: K) -> (value: V, ok: bool) #optional_ok {
	return js_map_get(&m.by_key, key)
}

bidirectional_map_get_key :: proc(m: ^Bidirectional_Map($K, $V), value: V) -> (key: K, ok: bool) #optional_ok {
	return js_map_get(&m.by_value, value)
}

bidirectional_map_delete :: proc(m: ^Bidirectional_Map($K, $V), key: K) -> bool {
	value := js_map_delete(&m.by_key, key) or_return
	js_map_delete(&m.by_value, value)
	return true
}
