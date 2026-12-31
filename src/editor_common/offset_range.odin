// Ported from vscode/src/vs/editor/common/core/ranges/offsetRange.ts (MIT)
package editor_common

import "core:fmt"
import "hc:base"

// 0-based offsets. `start` is never after `end_exclusive`.
Offset_Range :: struct {
	start:         int,
	end_exclusive: int,
}

offset_range_create :: proc(start, end_exclusive: int) -> Offset_Range {
	assert(start <= end_exclusive, "Invalid range")
	return {start, end_exclusive}
}

offset_range_try_create :: proc(start, end_exclusive: int) -> (range: Offset_Range, ok: bool) {
	if start > end_exclusive do return
	return {start, end_exclusive}, true
}

offset_range_of_length :: proc(length: int) -> Offset_Range {return offset_range_create(0, length)}

offset_range_of_start_and_length :: proc(start, length: int) -> Offset_Range {return offset_range_create(start, start + length)}

offset_range_empty_at :: proc(offset: int) -> Offset_Range {return {offset, offset}}

// Adds a range to a sorted list and joins it with those that it touches.
offset_range_add_range :: proc(range: Offset_Range, sorted_ranges: ^[dynamic]Offset_Range) {
	i := 0
	for i < len(sorted_ranges) && sorted_ranges[i].end_exclusive < range.start do i += 1
	j := i
	for j < len(sorted_ranges) && sorted_ranges[j].start <= range.end_exclusive do j += 1
	joined := range
	if i != j {
		joined.start = min(range.start, sorted_ranges[i].start)
		joined.end_exclusive = max(range.end_exclusive, sorted_ranges[j - 1].end_exclusive)
	}
	base.arrays_splice(sorted_ranges, i, j - i, []Offset_Range{joined})
}

offset_range_is_empty :: proc(r: Offset_Range) -> bool {return r.start == r.end_exclusive}

offset_range_length :: proc(r: Offset_Range) -> int {return r.end_exclusive - r.start}

offset_range_delta :: proc(r: Offset_Range, offset: int) -> Offset_Range {return {r.start + offset, r.end_exclusive + offset}}

offset_range_delta_start :: proc(r: Offset_Range, offset: int) -> Offset_Range {return offset_range_create(r.start + offset, r.end_exclusive)}

offset_range_delta_end :: proc(r: Offset_Range, offset: int) -> Offset_Range {return offset_range_create(r.start, r.end_exclusive + offset)}

offset_range_equals :: proc(a, b: Offset_Range) -> bool {return a == b}

offset_range_contains :: proc(r: Offset_Range, offset: int) -> bool {return r.start <= offset && offset < r.end_exclusive}

offset_range_contains_range :: proc(r, other: Offset_Range) -> bool {return r.start <= other.start && other.end_exclusive <= r.end_exclusive}

// The smallest range that contains both.
offset_range_join :: proc(a, b: Offset_Range) -> Offset_Range {
	return {min(a.start, b.start), max(a.end_exclusive, b.end_exclusive)}
}

// Touching ranges have an empty intersection; ok = false if there is a gap.
offset_range_intersect :: proc(a, b: Offset_Range) -> (range: Offset_Range, ok: bool) {
	return offset_range_try_create(max(a.start, b.start), min(a.end_exclusive, b.end_exclusive))
}

offset_range_intersection_length :: proc(a, b: Offset_Range) -> int {
	return max(0, min(a.end_exclusive, b.end_exclusive) - max(a.start, b.start))
}

offset_range_intersects :: proc(a, b: Offset_Range) -> bool {
	return max(a.start, b.start) < min(a.end_exclusive, b.end_exclusive)
}

offset_range_intersects_or_touches :: proc(a, b: Offset_Range) -> bool {
	return max(a.start, b.start) <= min(a.end_exclusive, b.end_exclusive)
}

offset_range_is_before :: proc(a, b: Offset_Range) -> bool {return a.end_exclusive <= b.start}

offset_range_is_after :: proc(a, b: Offset_Range) -> bool {return a.start >= b.end_exclusive}

// The part of the array inside the range, borrowed.
offset_range_slice :: proc(r: Offset_Range, array: []$T) -> []T {
	start := clamp(r.start, 0, len(array))
	return array[start:max(start, min(r.end_exclusive, len(array)))]
}

// Borrowed.
offset_range_substring :: proc(r: Offset_Range, str: string16) -> string16 {
	start := clamp(r.start, 0, len(str))
	return str[start:max(start, min(r.end_exclusive, len(str)))]
}

// The range must not be empty.
offset_range_clip :: proc(r: Offset_Range, value: int) -> int {
	assert(!offset_range_is_empty(r), "Invalid clipping range")
	return max(r.start, min(r.end_exclusive - 1, value))
}

// `other` must start where `r` ends.
offset_range_join_right_touching :: proc(r, other: Offset_Range) -> Offset_Range {
	assert(r.end_exclusive == other.start, "Invalid join")
	return {r.start, other.end_exclusive}
}

offset_range_with_margin :: proc(r: Offset_Range, margin_start, margin_end: int) -> Offset_Range {
	return offset_range_create(r.start - margin_start, r.end_exclusive + margin_end)
}

offset_range_to_string :: proc(r: Offset_Range, allocator := context.allocator) -> string {
	return fmt.aprintf("[%d, %d)", r.start, r.end_exclusive, allocator = allocator)
}
