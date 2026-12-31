// Ported from pierrecomputer/pierre/packages/path-store-wat/src/segments.wat (Apache-2.0)
package path_store

import "base:intrinsics"
import "base:runtime"
import "hc:base"

// Interned path components. Id 0 is the empty name, which is also the name of the root.
@(private)
Segment :: struct {
	text:  string, // in Segments.arena
	hash:  u32,
	ascii: bool,
}

@(private)
Segments :: struct {
	items: #soa[dynamic]Segment,
	table: []i32, // open addressing: id + 1, 0 = empty
	lower: map[i32]string, // lower-cased non-ASCII names, filled while comparing
	arena: runtime.Arena,
}

@(private)
segments_init :: proc(s: ^Segments, expected: int, allocator: runtime.Allocator) {
	s^ = {}
	s.items = make(#soa[dynamic]Segment, 0, expected + 64, allocator)
	s.lower.allocator = allocator
	s.arena.backing_allocator = allocator
	s.arena.minimum_block_size = 64 << 10
	size := 256
	for size < (expected + 64) * 2 do size *= 2
	s.table = make([]i32, size, allocator)
	segment_intern(s, "")
}

@(private)
segments_destroy :: proc(s: ^Segments, allocator: runtime.Allocator) {
	delete(s.items)
	delete(s.table, allocator)
	delete(s.lower)
	runtime.arena_destroy(&s.arena)
	s^ = {}
}

// Reads 8 bytes at a time; `ascii` comes out of the same pass.
@(private = "file")
hash_bytes :: proc(text: string) -> (hash: u32, ascii: bool) #no_bounds_check {
	MUL :: 0x9e3779b97f4a7c15
	h := 0x243f6a8885a308d3 ~ u64(len(text))
	bits: u64
	p := raw_data(text)
	n := len(text)
	i := 0
	for ; i + 8 <= n; i += 8 {
		w := intrinsics.unaligned_load(cast(^u64)&p[i])
		bits |= w
		h = (h ~ w) * MUL
		h ~= h >> 29
	}
	if i < n {
		w: u64
		if n >= 8 do w = intrinsics.unaligned_load(cast(^u64)&p[n - 8])
		else do for j in i ..< n do w = w << 8 | u64(p[j])
		bits |= w
		h = (h ~ w) * MUL
		h ~= h >> 29
	}
	return u32(h ~ (h >> 32)), bits & 0x8080808080808080 == 0
}

@(private = "file")
segment_probe :: proc(s: ^Segments, text: string, hash: u32) -> (slot: u32, id: i32) #no_bounds_check {
	mask := u32(len(s.table) - 1)
	slot = hash & mask
	for {
		id = s.table[slot] - 1
		if id < 0 || s.items[id].hash == hash && s.items[id].text == text do return
		slot = (slot + 1) & mask
	}
}

// -1 when the name is unknown.
@(private)
segment_find :: proc(s: ^Segments, text: string) -> i32 {
	hash, _ := hash_bytes(text)
	_, id := segment_probe(s, text, hash)
	return id
}

@(private)
segment_intern :: proc(s: ^Segments, text: string) -> i32 {
	hash, ascii := hash_bytes(text)
	slot, id := segment_probe(s, text, hash)
	if id >= 0 do return id
	bytes := make([]u8, len(text), runtime.arena_allocator(&s.arena))
	copy(bytes, text)
	append(&s.items, Segment{string(bytes), hash, ascii})
	id = i32(len(s.items))
	s.table[slot] = id
	if len(s.items) * 2 >= len(s.table) {
		allocator := s.lower.allocator
		size := len(s.table) * 2
		delete(s.table, allocator)
		s.table = make([]i32, size, allocator)
		mask := u32(size - 1)
		for i in 0 ..< len(s.items) {
			at := s.items[i].hash & mask
			for s.table[at] != 0 do at = (at + 1) & mask
			s.table[at] = i32(i + 1)
		}
	}
	return id - 1
}

// The lower-cased name; ASCII names are returned as they are because compare_natural lowers ASCII itself.
@(private)
segment_lower :: proc(s: ^Segments, id: i32) -> string {
	if s.items[id].ascii do return s.items[id].text
	if text, ok := s.lower[id]; ok do return text
	text := base.text_to_lower_case(s.items[id].text, runtime.arena_allocator(&s.arena))
	s.lower[id] = text
	return text
}
