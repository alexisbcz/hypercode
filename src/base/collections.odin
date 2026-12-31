// Ported from vscode/src/vs/base/common/collections.ts (MIT)
package base

// Both slices are owned by the caller.
diff_sets :: proc(before, after: ^Js_Set($T), allocator := context.allocator) -> (removed, added: []T) {
	missing :: proc(from, other: ^Js_Set(T), allocator := context.allocator) -> []T {
		out := make([dynamic]T, allocator)
		cursor: Js_Map_Cursor
		for element in js_set_next(from, &cursor) do if !js_set_has(other, element) do append(&out, element)
		return out[:]
	}
	return missing(before, after, allocator), missing(after, before, allocator)
}

// The elements of `b` that are also in `a`, in the order of `b`. Free the set with js_set_destroy.
intersection :: proc(a: ^Js_Set($T), b: []T, allocator := context.allocator) -> (result: Js_Set(T)) {
	js_set_init(&result, allocator)
	for element in b do if js_set_has(a, element) do js_set_add(&result, element)
	return
}

// A set whose elements are equal if their keys are. A later element replaces an equal one but keeps its position. Elements
// and keys are stored bitwise and never destroyed.
Set_With_Key :: struct($T, $K: typeid) {
	items:  Js_Map(K, T), // iterate with js_map_next
	data:   rawptr,
	to_key: proc(data: rawptr, value: T) -> K,
}

set_with_key_init :: proc(
	s: ^Set_With_Key($T, $K),
	data: rawptr,
	to_key: proc(data: rawptr, value: T) -> K,
	values: []T = nil,
	allocator := context.allocator,
) {
	s^ = {data = data, to_key = to_key}
	js_map_init(&s.items, allocator)
	for value in values do set_with_key_add(s, value)
}

set_with_key_destroy :: proc(s: ^Set_With_Key($T, $K)) {js_map_destroy(&s.items)}

set_with_key_len :: proc(s: ^Set_With_Key($T, $K)) -> int {return js_map_len(&s.items)}

set_with_key_add :: proc(s: ^Set_With_Key($T, $K), value: T) {js_map_set(&s.items, s.to_key(s.data, value), value)}

set_with_key_delete :: proc(s: ^Set_With_Key($T, $K), value: T) -> bool {
	_, ok := js_map_delete(&s.items, s.to_key(s.data, value))
	return ok
}

set_with_key_has :: proc(s: ^Set_With_Key($T, $K), value: T) -> bool {
	return js_map_has(&s.items, s.to_key(s.data, value))
}

set_with_key_clear :: proc(s: ^Set_With_Key($T, $K)) {js_map_clear(&s.items)}

// Owned by the caller.
set_with_key_values :: proc(s: ^Set_With_Key($T, $K), allocator := context.allocator) -> []T {
	return js_map_values(&s.items, allocator)
}
