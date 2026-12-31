// Ported from vscode/src/vs/base/browser/ui/list/rangeMap.ts (MIT)
package base_ui

import "core:math"

// A range of indexes; empty when end <= start.
@(private)
List_Span :: struct {
	start, end: int,
}

// {0, 0} when they do not overlap.
@(private)
list_span_intersect :: proc(a, b: List_Span) -> List_Span {
	r := List_Span{max(a.start, b.start), min(a.end, b.end)}
	return {} if r.end <= r.start else r
}

// The parts of `a` outside of `b`, in order; both may be empty.
@(private)
list_span_complement :: proc(a, b: List_Span) -> [2]List_Span {
	return {{a.start, min(b.start, a.end)}, {max(b.end, a.start), a.end}}
}

@(private)
list_span_shift :: proc(a: List_Span, much: int) -> List_Span {return {a.start + much, a.end + much}}

@(private = "file")
Ranged_Group :: struct {
	count: int,
	size:  f64, // of one item
}

// Maps indexes to positions. Neighbours of the same size share a group, so a list of equal rows costs O(1).
List_Range_Map :: struct {
	groups:      [dynamic]Ranged_Group,
	scratch:     [dynamic]Ranged_Group, // swapped with `groups`, so splicing does not allocate once warm
	count:       int,
	size:        f64, // sum of the sizes, and the top padding
	padding_top: f64, // set it with list_range_map_set_padding_top
}

list_range_map_init :: proc(m: ^List_Range_Map, padding_top: f64 = 0) {
	m^ = {padding_top = padding_top, size = padding_top}
	m.groups.allocator, m.scratch.allocator = ui_heap(), ui_heap()
}

list_range_map_destroy :: proc(m: ^List_Range_Map) {
	delete(m.groups)
	delete(m.scratch)
}

list_range_map_clear :: proc(m: ^List_Range_Map) {
	clear(&m.groups)
	m.count, m.size = 0, m.padding_top
}

list_range_map_set_padding_top :: proc(m: ^List_Range_Map, padding_top: f64) {
	m.size += padding_top - m.padding_top
	m.padding_top = padding_top
}

@(private = "file")
push :: proc(m: ^List_Range_Map, count: int, size: f64) {
	if count <= 0 do return
	m.count += count
	m.size += f64(count) * size
	if n := len(m.scratch); n > 0 && m.scratch[n - 1].size == size do m.scratch[n - 1].count += count
	else do append(&m.scratch, Ranged_Group{count, size})
}

// `size_of_item` gives the sizes of the `insert_count` new items.
list_range_map_splice :: proc(m: ^List_Range_Map, index, delete_count, insert_count: int, data: rawptr, size_of_item: proc(data: rawptr, i: int) -> f64) {
	clear(&m.scratch)
	m.count, m.size = 0, m.padding_top
	inserted := false
	insert :: proc(m: ^List_Range_Map, count: int, data: rawptr, size_of_item: proc(data: rawptr, i: int) -> f64) {
		for i in 0 ..< count do push(m, 1, size_of_item(data, i))
	}
	start := 0
	for g in m.groups {
		end := start + g.count
		push(m, min(end, index) - start, g.size)
		if !inserted && end >= index {
			insert(m, insert_count, data, size_of_item)
			inserted = true
		}
		push(m, end - max(start, index + delete_count), g.size)
		start = end
	}
	if !inserted do insert(m, insert_count, data, size_of_item)
	m.groups, m.scratch = m.scratch, m.groups
}

list_range_map_set_size :: proc(m: ^List_Range_Map, index: int, size: f64) {
	value := size
	list_range_map_splice(m, index, 1, 1, &value, proc(data: rawptr, _: int) -> f64 {return (cast(^f64)data)^})
}

// The index of the item at the position; -1 before the start, the count after the end.
list_range_map_index_at :: proc(m: ^List_Range_Map, position: f64) -> int {
	if position < 0 do return -1
	if position < m.padding_top do return 0
	index, size := 0, m.padding_top
	for g in m.groups {
		new_size := size + f64(g.count) * g.size
		if position < new_size do return index + int(math.floor((position - size) / g.size))
		index += g.count
		size = new_size
	}
	return index
}

// The index of the item right after the item at the position.
list_range_map_index_after :: proc(m: ^List_Range_Map, position: f64) -> int {
	return min(list_range_map_index_at(m, position) + 1, m.count)
}

// The start of the item; -1 for an index that does not exist.
list_range_map_position_at :: proc(m: ^List_Range_Map, index: int) -> f64 {
	if index < 0 do return -1
	position, count := 0.0, 0
	for g in m.groups {
		if index < count + g.count do return m.padding_top + position + f64(index - count) * g.size
		position += f64(g.count) * g.size
		count += g.count
	}
	return -1
}
