// Ported from vscode/src/vs/base/common/{arrays,arraysFind}.ts (MIT)
// Only what core:slice and plain loops do not cover; docs/gaps/base_data.md lists the rest.
package base

import "core:math/rand"

// Negative if a < b, positive if a > b, else 0.
Comparator :: struct($T: typeid) {
	data:    rawptr,
	compare: proc(data: rawptr, a, b: T) -> int,
}

@(private = "file")
cmp :: #force_inline proc(c: Comparator($T), a, b: T) -> int {
	return c.compare(c.data, a, b)
}

// `Array.sort`: a stable merge sort.
arrays_sort :: proc(array: []$T, comparator: Comparator(T)) {
	buffer: []T
	defer delete(buffer)
	RUN :: 8
	for start := 0; start < len(array); start += RUN {
		run := array[start:min(start + RUN, len(array))]
		for i in 1 ..< len(run) {
			item := run[i]
			j := i
			for ; j > 0 && cmp(comparator, run[j - 1], item) > 0; j -= 1 do run[j] = run[j - 1]
			run[j] = item
		}
	}
	if len(array) <= RUN do return
	buffer = make([]T, len(array))
	for width := RUN; width < len(array); width *= 2 {
		for start := 0; start + width < len(array); start += 2 * width {
			middle, end := start + width, min(start + 2 * width, len(array))
			if cmp(comparator, array[middle - 1], array[middle]) <= 0 do continue
			left := buffer[:width]
			copy(left, array[start:middle])
			i, j, k := 0, middle, start
			for ; i < width; k += 1 {
				if j < end && cmp(comparator, left[i], array[j]) > 0 {
					array[k] = array[j]
					j += 1
				} else {
					array[k] = left[i]
					i += 1
				}
			}
		}
	}
}

// Element-wise `equals`; use slice.equal where `==` is enough.
arrays_equals :: proc(one, other: []$T, data: rawptr, item_equals: proc(data: rawptr, a, b: T) -> bool) -> bool {
	if len(one) != len(other) do return false
	for item, i in one do if !item_equals(data, item, other[i]) do return false
	return true
}

// The index of `key` in a sorted array. If it is not found, the result is -(n+1) (or ~n), where n is the index at which
// the key should be inserted.
binary_search :: proc(array: []$T, key: T, comparator: Comparator(T)) -> int {
	low, high := 0, len(array) - 1
	for low <= high {
		mid := (low + high) / 2
		comp := cmp(comparator, array[mid], key)
		if comp < 0 do low = mid + 1
		else if comp > 0 do high = mid - 1
		else do return mid
	}
	return -(low + 1)
}

// binary_search over something that is not an array. `compare_to_key` is negative if the element at `index` precedes the
// key.
binary_search2 :: proc(length: int, data: rawptr, compare_to_key: proc(data: rawptr, index: int) -> int) -> int {
	low, high := 0, length - 1
	for low <= high {
		mid := (low + high) / 2
		comp := compare_to_key(data, mid)
		if comp < 0 do low = mid + 1
		else if comp > 0 do high = mid - 1
		else do return mid
	}
	return -(low + 1)
}

// The nth smallest element (0 = smallest) of an unsorted array, which is not changed. Asserts that `nth` is in bounds.
quick_select :: proc(nth: int, data: []$T, comparator: Comparator(T)) -> T {
	assert(nth >= 0 && nth < len(data), "invalid index")
	nth, rest := nth, make([]T, len(data))
	owned := rest
	defer delete(owned)
	copy(rest, data)
	for {
		pivot := rest[rand.int_max(len(rest))]
		// Partition into lower, pivots, higher.
		lower, i, higher := 0, 0, len(rest)
		for i < higher {
			val := cmp(comparator, rest[i], pivot)
			if val < 0 {
				rest[lower], rest[i] = rest[i], rest[lower]
				lower += 1
				i += 1
			} else if val > 0 {
				higher -= 1
				rest[higher], rest[i] = rest[i], rest[higher]
			} else {
				i += 1
			}
		}
		if nth < lower do rest = rest[:lower]
		else if nth < higher do return pivot
		else do nth, rest = nth - higher, rest[higher:]
	}
}

// Sorts a copy of `data` and splits it into groups of equal elements. The groups are slices of `sorted`. Both results are
// owned by the caller.
arrays_group_by :: proc(data: []$T, comparator: Comparator(T), allocator := context.allocator) -> (groups: [][]T, sorted: []T) {
	sorted = make([]T, len(data), allocator)
	copy(sorted, data)
	arrays_sort(sorted, comparator)
	out := make([dynamic][]T, allocator)
	start := 0
	for i in 1 ..= len(sorted) {
		if i < len(sorted) && cmp(comparator, sorted[start], sorted[i]) == 0 do continue
		append(&out, sorted[start:i])
		start = i
	}
	return out[:], sorted
}

// Iterates over the groups of consecutive items that `should_be_grouped` accepts pairwise:
//	for group in group_adjacent_by(&rest, data, should_be_grouped) { ... }
// `rest` starts as the whole array. The groups are never empty and borrow from it.
group_adjacent_by :: proc(
	rest: ^[]$T,
	data: rawptr,
	should_be_grouped: proc(data: rawptr, item1, item2: T) -> bool,
) -> (group: []T, ok: bool) {
	if len(rest) == 0 do return
	n := 1
	for n < len(rest) && should_be_grouped(data, rest[n - 1], rest[n]) do n += 1
	group = rest[:n]
	rest^ = rest[n:]
	return group, true
}

// Keeps the first element for each key. Owned by the caller.
arrays_distinct :: proc(
	array: []$T,
	data: rawptr,
	key_fn: proc(data: rawptr, value: T) -> $K,
	allocator := context.allocator,
) -> []T {
	seen := make(map[K]struct{})
	defer delete(seen)
	out := make([dynamic]T, allocator)
	for element in array {
		key := key_fn(data, element)
		if key in seen do continue
		seen[key] = {}
		append(&out, element)
	}
	return out[:]
}

// `Array.splice`: removes `delete_count` elements at `start` and inserts `new_items` there. A negative `start` counts from
// the end; both numbers are clamped. Copy the removed elements before the call if you need them.
arrays_splice :: proc(array: ^[dynamic]$T, start, delete_count: int, new_items: []T) {
	n := len(array)
	index := max(start + n, 0) if start < 0 else min(start, n)
	removed := clamp(delete_count, 0, n - index)
	added := len(new_items)
	if added > removed do resize(array, n + added - removed)
	copy(array[index + added:], array[index + removed:n])
	if added < removed do resize(array, n + added - removed)
	copy(array[index:], new_items)
}

// Moves an element to the start of the array, if found.
push_to_start :: proc(array: []$T, value: T) {
	for item, i in array do if item == value {
		copy(array[1:i + 1], array[:i])
		array[0] = value
		return
	}
}

// Moves an element to the end of the array, if found.
push_to_end :: proc(array: []$T, value: T) {
	for item, i in array do if item == value {
		copy(array[i:], array[i + 1:])
		array[len(array) - 1] = value
		return
	}
}

// Consumes a borrowed array from both ends in constant time. The results are slices of it.
Array_Queue :: struct($T: typeid) {
	items: []T, // what is left
}

array_queue_create :: proc(items: []$T) -> Array_Queue(T) {
	return {items}
}

array_queue_length :: proc(q: ^Array_Queue($T)) -> int {return len(q.items)}

// Takes elements from the beginning as long as the predicate returns true; may be empty.
array_queue_take_while :: proc(q: ^Array_Queue($T), data: rawptr, predicate: proc(data: rawptr, value: T) -> bool) -> []T {
	n := 0
	for n < len(q.items) && predicate(data, q.items[n]) do n += 1
	return array_queue_take_count(q, n)
}

// Takes elements from the end as long as the predicate returns true; may be empty. They keep the order of the array.
array_queue_take_from_end_while :: proc(
	q: ^Array_Queue($T),
	data: rawptr,
	predicate: proc(data: rawptr, value: T) -> bool,
) -> []T {
	n := len(q.items)
	for n > 0 && predicate(data, q.items[n - 1]) do n -= 1
	taken := q.items[n:]
	q.items = q.items[:n]
	return taken
}

array_queue_peek :: proc(q: ^Array_Queue($T)) -> (value: T, ok: bool) #optional_ok {
	if len(q.items) == 0 do return
	return q.items[0], true
}

array_queue_peek_last :: proc(q: ^Array_Queue($T)) -> (value: T, ok: bool) #optional_ok {
	if len(q.items) == 0 do return
	return q.items[len(q.items) - 1], true
}

array_queue_dequeue :: proc(q: ^Array_Queue($T)) -> (value: T, ok: bool) #optional_ok {
	value = array_queue_peek(q) or_return
	q.items = q.items[1:]
	return value, true
}

array_queue_remove_last :: proc(q: ^Array_Queue($T)) -> (value: T, ok: bool) #optional_ok {
	value = array_queue_peek_last(q) or_return
	q.items = q.items[:len(q.items) - 1]
	return value, true
}

array_queue_take_count :: proc(q: ^Array_Queue($T), count: int) -> []T {
	n := min(count, len(q.items))
	taken := q.items[:n]
	q.items = q.items[n:]
	return taken
}

// A sequence that is computed while it is visited. `iterate` calls `callback` for every item and stops when it returns
// false. The zero value is empty.
Callback_Iterable :: struct($T: typeid) {
	data:    rawptr,
	iterate: proc(data: rawptr, callback_data: rawptr, callback: proc(data: rawptr, item: T) -> bool),
}

callback_iterable_iterate :: proc(it: Callback_Iterable($T), data: rawptr, callback: proc(data: rawptr, item: T) -> bool) {
	if it.iterate != nil do it.iterate(it.data, data, callback)
}

// Owned by the caller.
callback_iterable_to_array :: proc(it: Callback_Iterable($T), allocator := context.allocator) -> []T {
	out := make([dynamic]T, allocator)
	callback_iterable_iterate(it, &out, proc(data: rawptr, item: T) -> bool {
		append(cast(^[dynamic]T)data, item)
		return true
	})
	return out[:]
}

callback_iterable_find_first :: proc(
	it: Callback_Iterable($T),
	data: rawptr,
	predicate: proc(data: rawptr, item: T) -> bool,
) -> (value: T, ok: bool) #optional_ok {
	return callback_iterable_find(it, data, predicate, true)
}

callback_iterable_find_last :: proc(
	it: Callback_Iterable($T),
	data: rawptr,
	predicate: proc(data: rawptr, item: T) -> bool,
) -> (value: T, ok: bool) #optional_ok {
	return callback_iterable_find(it, data, predicate, false)
}

callback_iterable_some :: proc(it: Callback_Iterable($T), data: rawptr, predicate: proc(data: rawptr, item: T) -> bool) -> bool {
	_, ok := callback_iterable_find(it, data, predicate, true)
	return ok
}

@(private = "file")
callback_iterable_find :: proc(
	it: Callback_Iterable($T),
	data: rawptr,
	predicate: proc(data: rawptr, item: T) -> bool,
	first: bool,
) -> (value: T, ok: bool) {
	State :: struct {
		data:      rawptr,
		predicate: proc(data: rawptr, item: T) -> bool,
		first:     bool,
		value:     T,
		ok:        bool,
	}
	state := State{data = data, predicate = predicate, first = first}
	callback_iterable_iterate(it, &state, proc(data: rawptr, item: T) -> bool {
		s := cast(^State)data
		if !s.predicate(s.data, item) do return true
		s.value, s.ok = item, true
		return !s.first
	})
	return state.value, state.ok
}

// The first of the greatest items.
callback_iterable_find_last_max_by :: proc(
	it: Callback_Iterable($T),
	comparator: Comparator(T),
) -> (value: T, ok: bool) #optional_ok {
	State :: struct {
		comparator: Comparator(T),
		value:      T,
		ok:         bool,
	}
	state := State{comparator = comparator}
	callback_iterable_iterate(it, &state, proc(data: rawptr, item: T) -> bool {
		s := cast(^State)data
		if !s.ok || s.comparator.compare(s.comparator.data, item, s.value) > 0 do s.value, s.ok = item, true
		return true
	})
	return state.value, state.ok
}

// The index of the last item where the predicate is true, or `start_idx - 1`, by binary search. The predicate must be
// monotonous: [true, ..., true, false, ..., false].
find_last_idx_monotonous :: proc(
	array: []$T,
	data: rawptr,
	predicate: proc(data: rawptr, item: T) -> bool,
	start_idx := 0,
	end_idx_ex := max(int),
) -> int {
	i, j := start_idx, min(end_idx_ex, len(array))
	for i < j {
		k := (i + j) / 2
		if predicate(data, array[k]) do i = k + 1
		else do j = k
	}
	return i - 1
}

find_last_monotonous :: proc(
	array: []$T,
	data: rawptr,
	predicate: proc(data: rawptr, item: T) -> bool,
) -> (value: T, ok: bool) #optional_ok {
	i := find_last_idx_monotonous(array, data, predicate)
	if i < 0 do return
	return array[i], true
}

// The index of the first item where the predicate is true, or `end_idx_ex` (default: the length), by binary search. The
// predicate must be monotonous: [false, ..., false, true, ..., true].
find_first_idx_monotonous_or_arr_len :: proc(
	array: []$T,
	data: rawptr,
	predicate: proc(data: rawptr, item: T) -> bool,
	start_idx := 0,
	end_idx_ex := max(int),
) -> int {
	i, j := start_idx, min(end_idx_ex, len(array))
	for i < j {
		k := (i + j) / 2
		if predicate(data, array[k]) do j = k
		else do i = k + 1
	}
	return i
}

// The last item that is equal to or greater than every other item.
find_last_max :: proc(array: []$T, comparator: Comparator(T)) -> (value: T, ok: bool) #optional_ok {
	for item, i in array do if i == 0 || cmp(comparator, item, value) >= 0 do value, ok = item, true
	return
}

// The first item that is equal to or less than every other item.
find_first_min :: proc(array: []$T, comparator: Comparator(T)) -> (value: T, ok: bool) #optional_ok {
	for item, i in array do if i == 0 || cmp(comparator, item, value) < 0 do value, ok = item, true
	return
}

