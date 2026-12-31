// Insertion-ordered map and set with the iteration rules of JavaScript's Map and Set (written for Hypercode, no upstream file).
// Entries removed during an iteration are skipped, entries added during it are visited, and a cursor survives compaction.
package base

Js_Map_Entry :: struct($K, $V: typeid) {
	seq:   u64, // increases with every insertion
	live:  bool,
	key:   K,
	value: V,
}

// The zero value is ready to use. Keys and values are stored bitwise and are never destroyed by the map.
Js_Map :: struct($K, $V: typeid) {
	entries:  [dynamic]Js_Map_Entry(K, V),
	index:    map[K]int, // only used above JS_MAP_LINEAR entries
	next_seq: u64,
	count:    int,
}

Js_Set :: struct($K: typeid) {
	m: Js_Map(K, struct{}),
}

Js_Map_Cursor :: struct {
	last_seq: u64,
	pos:      int,
}

@(private = "file")
JS_MAP_LINEAR :: 8

@(private = "file")
find :: proc(m: ^Js_Map($K, $V), key: K) -> int {
	if len(m.index) > 0 {
		i, ok := m.index[key]
		return i if ok else -1
	}
	for &e, i in m.entries do if e.live && e.key == key do return i
	return -1
}

@(private = "file")
reindex :: proc(m: ^Js_Map($K, $V)) {
	clear(&m.index)
	if len(m.entries) <= JS_MAP_LINEAR do return
	for &e, i in m.entries do if e.live do m.index[e.key] = i
}

@(private = "file")
compact :: proc(m: ^Js_Map($K, $V)) {
	kept := 0
	for i in 0 ..< len(m.entries) {
		if !m.entries[i].live do continue
		if kept != i do m.entries[kept] = m.entries[i]
		kept += 1
	}
	resize(&m.entries, kept)
	reindex(m)
}

js_map_init :: proc(m: ^Js_Map($K, $V), allocator := context.allocator) {
	m.entries.allocator = allocator
	m.index.allocator = allocator
}

js_map_destroy :: proc(m: ^Js_Map($K, $V)) {
	delete(m.entries)
	delete(m.index)
	m^ = {}
}

js_map_len :: proc(m: ^Js_Map($K, $V)) -> int {
	return m.count
}

js_map_has :: proc(m: ^Js_Map($K, $V), key: K) -> bool {
	return find(m, key) >= 0
}

js_map_get :: proc(m: ^Js_Map($K, $V), key: K) -> (value: V, ok: bool) #optional_ok {
	i := find(m, key)
	if i < 0 do return
	return m.entries[i].value, true
}

// Borrowed until the next insertion or removal; nil when the key is missing.
js_map_get_ptr :: proc(m: ^Js_Map($K, $V), key: K) -> ^V {
	i := find(m, key)
	return nil if i < 0 else &m.entries[i].value
}

// An existing key keeps its position. Returns true when the key is new.
js_map_set :: proc(m: ^Js_Map($K, $V), key: K, value: V) -> bool {
	if i := find(m, key); i >= 0 {
		m.entries[i].value = value
		return false
	}
	m.next_seq += 1
	append(&m.entries, Js_Map_Entry(K, V){m.next_seq, true, key, value})
	m.count += 1
	if len(m.index) > 0 do m.index[key] = len(m.entries) - 1
	else do reindex(m)
	return true
}

js_map_delete :: proc(m: ^Js_Map($K, $V), key: K) -> (value: V, ok: bool) #optional_ok {
	i := find(m, key)
	if i < 0 do return
	value = m.entries[i].value
	if len(m.index) > 0 do delete_key(&m.index, key)
	m.entries[i].live = false
	m.entries[i].key = {}
	m.entries[i].value = {}
	m.count -= 1
	if m.count == 0 {
		clear(&m.entries)
		clear(&m.index)
	} else if len(m.entries) > 2 * m.count + JS_MAP_LINEAR {
		compact(m)
	} else if len(m.index) == 0 {
		reindex(m)
	}
	return value, true
}

js_map_clear :: proc(m: ^Js_Map($K, $V)) {
	clear(&m.entries)
	clear(&m.index)
	m.count = 0
}

// for key, value in js_map_next(m, &cursor) { ... }
js_map_next :: proc(m: ^Js_Map($K, $V), cursor: ^Js_Map_Cursor) -> (key: K, value: V, ok: bool) {
	pos := min(cursor.pos, len(m.entries))
	for pos > 0 && m.entries[pos - 1].seq > cursor.last_seq do pos -= 1
	for pos < len(m.entries) {
		e := &m.entries[pos]
		pos += 1
		if !e.live || e.seq <= cursor.last_seq do continue
		cursor.last_seq = e.seq
		cursor.pos = pos
		return e.key, e.value, true
	}
	cursor.pos = pos
	return
}

// Owned by the caller.
js_map_keys :: proc(m: ^Js_Map($K, $V), allocator := context.allocator) -> []K {
	out := make([]K, m.count, allocator)
	n := 0
	for &e in m.entries do if e.live {
		out[n] = e.key
		n += 1
	}
	return out
}

// Owned by the caller.
js_map_values :: proc(m: ^Js_Map($K, $V), allocator := context.allocator) -> []V {
	out := make([]V, m.count, allocator)
	n := 0
	for &e in m.entries do if e.live {
		out[n] = e.value
		n += 1
	}
	return out
}

js_set_init :: proc(s: ^Js_Set($K), allocator := context.allocator) {
	js_map_init(&s.m, allocator)
}

js_set_destroy :: proc(s: ^Js_Set($K)) {
	js_map_destroy(&s.m)
}

js_set_len :: proc(s: ^Js_Set($K)) -> int {
	return s.m.count
}

js_set_has :: proc(s: ^Js_Set($K), key: K) -> bool {
	return js_map_has(&s.m, key)
}

// Returns true when the key is new.
js_set_add :: proc(s: ^Js_Set($K), key: K) -> bool {
	if js_map_has(&s.m, key) do return false
	return js_map_set(&s.m, key, struct{}{})
}

js_set_delete :: proc(s: ^Js_Set($K), key: K) -> bool {
	_, ok := js_map_delete(&s.m, key)
	return ok
}

js_set_clear :: proc(s: ^Js_Set($K)) {
	js_map_clear(&s.m)
}

js_set_next :: proc(s: ^Js_Set($K), cursor: ^Js_Map_Cursor) -> (key: K, ok: bool) {
	k, _, found := js_map_next(&s.m, cursor)
	return k, found
}

// Owned by the caller.
js_set_items :: proc(s: ^Js_Set($K), allocator := context.allocator) -> []K {
	return js_map_keys(&s.m, allocator)
}
