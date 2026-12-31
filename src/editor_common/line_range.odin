// Ported from vscode/src/vs/editor/common/core/ranges/lineRange.ts (MIT)
package editor_common

import "core:fmt"

// 1-based line numbers. The start is never after the end.
Line_Range :: struct {
	start_line_number:         int,
	end_line_number_exclusive: int,
}

line_range_create :: proc(start_line_number, end_line_number_exclusive: int) -> Line_Range {
	assert(start_line_number <= end_line_number_exclusive, "startLineNumber cannot be after endLineNumberExclusive")
	return {start_line_number, end_line_number_exclusive}
}

line_range_of_length :: proc(start_line_number, length: int) -> Line_Range {
	return line_range_create(start_line_number, start_line_number + length)
}

// Without the last line of the range.
line_range_from_range :: proc(range: Range) -> Line_Range {
	return line_range_create(range.start_line_number, range.end_line_number)
}

line_range_from_range_inclusive :: proc(range: Range) -> Line_Range {
	return line_range_create(range.start_line_number, range.end_line_number + 1)
}

// Up to two ranges.
line_range_subtract :: proc(a: Line_Range, b: Maybe(Line_Range)) -> (result: [2]Line_Range, count: int) {
	o, ok := b.?
	if !ok do return {0 = a}, 1
	if a.start_line_number < o.start_line_number && o.end_line_number_exclusive < a.end_line_number_exclusive {
		return {{a.start_line_number, o.start_line_number}, {o.end_line_number_exclusive, a.end_line_number_exclusive}}, 2
	}
	if o.start_line_number <= a.start_line_number && a.end_line_number_exclusive <= o.end_line_number_exclusive do return {}, 0
	if o.end_line_number_exclusive < a.end_line_number_exclusive {
		return {0 = {max(o.end_line_number_exclusive, a.start_line_number), a.end_line_number_exclusive}}, 1
	}
	return {0 = {a.start_line_number, min(o.start_line_number, a.end_line_number_exclusive)}}, 1
}

// Each list must be sorted. The union as sorted ranges that do not touch, owned by the caller.
line_range_join_many :: proc(line_ranges: [][]Line_Range, allocator := context.allocator) -> []Line_Range {
	current: []Line_Range
	if len(line_ranges) > 0 do current = line_ranges[0]
	for i in 1 ..< max(1, len(line_ranges)) do current = union_of(current, line_ranges[i])
	result := make([]Line_Range, len(current), allocator)
	copy(result, current)
	return result
}

// `LineRangeSet.getUnion`, in temporary memory.
@(private = "file")
union_of :: proc(a, b: []Line_Range) -> []Line_Range {
	if len(a) == 0 do return b
	if len(b) == 0 do return a
	result := make([dynamic]Line_Range, 0, len(a) + len(b), context.temp_allocator)
	i, j := 0, 0
	for i < len(a) || j < len(b) {
		next: Line_Range
		if j >= len(b) || (i < len(a) && a[i].start_line_number < b[j].start_line_number) {
			next = a[i]
			i += 1
		} else {
			next = b[j]
			j += 1
		}
		if len(result) > 0 && result[len(result) - 1].end_line_number_exclusive >= next.start_line_number {
			last := &result[len(result) - 1]
			last.end_line_number_exclusive = max(last.end_line_number_exclusive, next.end_line_number_exclusive)
		} else {
			append(&result, next)
		}
	}
	return result[:]
}

line_range_contains :: proc(r: Line_Range, line_number: int) -> bool {
	return r.start_line_number <= line_number && line_number < r.end_line_number_exclusive
}

line_range_contains_range :: proc(r, other: Line_Range) -> bool {
	return r.start_line_number <= other.start_line_number && other.end_line_number_exclusive <= r.end_line_number_exclusive
}

line_range_is_empty :: proc(r: Line_Range) -> bool {return r.start_line_number == r.end_line_number_exclusive}

line_range_length :: proc(r: Line_Range) -> int {return r.end_line_number_exclusive - r.start_line_number}

line_range_delta :: proc(r: Line_Range, offset: int) -> Line_Range {
	return {r.start_line_number + offset, r.end_line_number_exclusive + offset}
}

line_range_delta_length :: proc(r: Line_Range, offset: int) -> Line_Range {
	return line_range_create(r.start_line_number, r.end_line_number_exclusive + offset)
}

line_range_join :: proc(a, b: Line_Range) -> Line_Range {
	return {min(a.start_line_number, b.start_line_number), max(a.end_line_number_exclusive, b.end_line_number_exclusive)}
}

// Touching ranges have an empty intersection; ok = false if there is a gap.
line_range_intersect :: proc(a, b: Line_Range) -> (range: Line_Range, ok: bool) {
	start := max(a.start_line_number, b.start_line_number)
	end := min(a.end_line_number_exclusive, b.end_line_number_exclusive)
	if start > end do return
	return {start, end}, true
}

line_range_intersects_strict :: proc(a, b: Line_Range) -> bool {
	return a.start_line_number < b.end_line_number_exclusive && b.start_line_number < a.end_line_number_exclusive
}

line_range_intersects_or_touches :: proc(a, b: Line_Range) -> bool {
	return a.start_line_number <= b.end_line_number_exclusive && b.start_line_number <= a.end_line_number_exclusive
}

line_range_equals :: proc(a, b: Line_Range) -> bool {return a == b}

// nil for an empty range. The last column is upstream's MAX_SAFE_INTEGER, which every model clamps.
line_range_to_inclusive_range :: proc(r: Line_Range) -> Maybe(Range) {
	if line_range_is_empty(r) do return nil
	return range_create(r.start_line_number, 1, r.end_line_number_exclusive - 1, 1 << 53 - 1)
}

line_range_to_exclusive_range :: proc(r: Line_Range) -> Range {
	return range_create(r.start_line_number, 1, r.end_line_number_exclusive, 1)
}

// 0-based.
line_range_to_offset_range :: proc(r: Line_Range) -> Offset_Range {
	return {r.start_line_number - 1, r.end_line_number_exclusive - 1}
}

line_range_distance_to_range :: proc(r, other: Line_Range) -> int {
	if r.end_line_number_exclusive <= other.start_line_number do return other.start_line_number - r.end_line_number_exclusive
	if other.end_line_number_exclusive <= r.start_line_number do return r.start_line_number - other.end_line_number_exclusive
	return 0
}

line_range_distance_to_line :: proc(r: Line_Range, line_number: int) -> int {
	if line_range_contains(r, line_number) do return 0
	if line_number < r.start_line_number do return r.start_line_number - line_number
	return line_number - r.end_line_number_exclusive
}

line_range_add_margin :: proc(r: Line_Range, margin_top, margin_bottom: int) -> Line_Range {
	return line_range_create(r.start_line_number - margin_top, r.end_line_number_exclusive + margin_bottom)
}

line_range_to_string :: proc(r: Line_Range, allocator := context.allocator) -> string {
	return fmt.aprintf("[%d,%d)", r.start_line_number, r.end_line_number_exclusive, allocator = allocator)
}
