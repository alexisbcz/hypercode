// Ported from vscode/src/vs/editor/common/core/range.ts (MIT)
// `IRange` and `Range` are the same type. Build ranges with range_create when start and end may be in the wrong order.
package editor_common

import "core:fmt"

// (start_line_number,start_column) is <= (end_line_number,end_column).
Range :: struct {
	start_line_number: int,
	start_column:      int,
	end_line_number:   int,
	end_column:        int,
}

// Swaps start and end if they are in the wrong order.
range_create :: proc "contextless" (start_line_number, start_column, end_line_number, end_column: int) -> Range {
	if start_line_number > end_line_number || (start_line_number == end_line_number && start_column > end_column) {
		return {end_line_number, end_column, start_line_number, start_column}
	}
	return {start_line_number, start_column, end_line_number, end_column}
}

range_is_empty :: proc "contextless" (r: Range) -> bool {
	return r.start_line_number == r.end_line_number && r.start_column == r.end_column
}

// True also for a position at the edges.
range_contains_position :: proc "contextless" (r: Range, p: Position) -> bool {
	if p.line_number < r.start_line_number || p.line_number > r.end_line_number do return false
	if p.line_number == r.start_line_number && p.column < r.start_column do return false
	if p.line_number == r.end_line_number && p.column > r.end_column do return false
	return true
}

// False for a position at the edges.
range_strict_contains_position :: proc "contextless" (r: Range, p: Position) -> bool {
	if p.line_number < r.start_line_number || p.line_number > r.end_line_number do return false
	if p.line_number == r.start_line_number && p.column <= r.start_column do return false
	if p.line_number == r.end_line_number && p.column >= r.end_column do return false
	return true
}

// True also if the ranges are equal.
range_contains_range :: proc "contextless" (r, other: Range) -> bool {
	if other.start_line_number < r.start_line_number || other.end_line_number < r.start_line_number do return false
	if other.start_line_number > r.end_line_number || other.end_line_number > r.end_line_number do return false
	if other.start_line_number == r.start_line_number && other.start_column < r.start_column do return false
	if other.end_line_number == r.end_line_number && other.end_column > r.end_column do return false
	return true
}

// `other` must start after and end before `r`; equal ranges give false.
range_strict_contains_range :: proc "contextless" (r, other: Range) -> bool {
	if other.start_line_number < r.start_line_number || other.end_line_number < r.start_line_number do return false
	if other.start_line_number > r.end_line_number || other.end_line_number > r.end_line_number do return false
	if other.start_line_number == r.start_line_number && other.start_column <= r.start_column do return false
	if other.end_line_number == r.end_line_number && other.end_column >= r.end_column do return false
	return true
}

// The smallest range that contains both.
range_plus_range :: proc "contextless" (a, b: Range) -> Range {
	start := a if position_is_before(range_get_start_position(a), range_get_start_position(b)) else b
	end := b if position_is_before(range_get_end_position(a), range_get_end_position(b)) else a
	return range_create(start.start_line_number, start.start_column, end.end_line_number, end.end_column)
}

// ok is false if the ranges do not touch. Touching ranges give an empty range.
range_intersect_ranges :: proc "contextless" (a, b: Range) -> (result: Range, ok: bool) #optional_ok {
	start := range_get_start_position(a)
	if other := range_get_start_position(b); position_is_before(start, other) do start = other
	end := range_get_end_position(a)
	if other := range_get_end_position(b); position_is_before(other, end) do end = other
	if position_is_before(end, start) do return
	return {start.line_number, start.column, end.line_number, end.column}, true
}

@(private = "file")
range_equals_value :: #force_inline proc "contextless" (a, b: Range) -> bool {return a == b}

@(private = "file")
range_equals_maybe :: proc "contextless" (a, b: Maybe(Range)) -> bool {
	x, x_ok := a.?
	y, y_ok := b.?
	return x_ok == y_ok && (!x_ok || x == y)
}

// Two nil values are equal. A Selection is compared as a range.
range_equals_range :: proc {
	range_equals_value,
	range_equals_maybe,
}

range_get_end_position :: #force_inline proc "contextless" (r: Range) -> Position {
	return {r.end_line_number, r.end_column}
}

range_get_start_position :: #force_inline proc "contextless" (r: Range) -> Position {
	return {r.start_line_number, r.start_column}
}

// `[line,column -> line,column]`. Owned by the caller.
range_to_string :: proc(r: Range, allocator := context.allocator) -> string {
	return fmt.aprintf(
		"[%d,%d -> %d,%d]",
		r.start_line_number, r.start_column, r.end_line_number, r.end_column,
		allocator = allocator,
	)
}

range_set_end_position :: proc "contextless" (r: Range, end_line_number, end_column: int) -> Range {
	return range_create(r.start_line_number, r.start_column, end_line_number, end_column)
}

range_set_start_position :: proc "contextless" (r: Range, start_line_number, start_column: int) -> Range {
	return range_create(start_line_number, start_column, r.end_line_number, r.end_column)
}

range_collapse_to_start :: proc "contextless" (r: Range) -> Range {
	return {r.start_line_number, r.start_column, r.start_line_number, r.start_column}
}

range_collapse_to_end :: proc "contextless" (r: Range) -> Range {
	return {r.end_line_number, r.end_column, r.end_line_number, r.end_column}
}

// Moves the range by a number of lines.
range_delta :: proc "contextless" (r: Range, line_count: int) -> Range {
	return {r.start_line_number + line_count, r.start_column, r.end_line_number + line_count, r.end_column}
}

range_is_single_line :: proc "contextless" (r: Range) -> bool {
	return r.start_line_number == r.end_line_number
}

@(private = "file")
range_from_position :: proc "contextless" (p: Position) -> Range {
	return {p.line_number, p.column, p.line_number, p.column}
}

@(private = "file")
range_from_two_positions :: proc "contextless" (start, end: Position) -> Range {
	return range_create(start.line_number, start.column, end.line_number, end.column)
}

range_from_positions :: proc {
	range_from_position,
	range_from_two_positions,
}

// Puts start and end in the right order.
range_lift :: proc "contextless" (r: Range) -> Range {
	return range_create(r.start_line_number, r.start_column, r.end_line_number, r.end_column)
}

range_are_intersecting_or_touching :: proc "contextless" (a, b: Range) -> bool {
	return !position_is_before(range_get_end_position(a), range_get_start_position(b)) &&
	       !position_is_before(range_get_end_position(b), range_get_start_position(a))
}

// False for ranges that only touch.
range_are_intersecting :: proc "contextless" (a, b: Range) -> bool {
	return !position_is_before_or_equal(range_get_end_position(a), range_get_start_position(b)) &&
	       !position_is_before_or_equal(range_get_end_position(b), range_get_start_position(a))
}

@(private = "file")
compare_starts :: proc "contextless" (a, b: Range) -> int {
	if c := position_compare(range_get_start_position(a), range_get_start_position(b)); c != 0 do return c
	return position_compare(range_get_end_position(a), range_get_end_position(b))
}

@(private = "file")
compare_starts_maybe :: proc "contextless" (a, b: Maybe(Range)) -> int {
	x, x_ok := a.?
	y, y_ok := b.?
	if x_ok && y_ok do return compare_starts(x, y)
	return int(x_ok) - int(y_ok)
}

// By start position, then by end position. nil sorts first.
range_compare_ranges_using_starts :: proc {
	compare_starts,
	compare_starts_maybe,
}

// By end position, then by start position.
range_compare_ranges_using_ends :: proc "contextless" (a, b: Range) -> int {
	if c := position_compare(range_get_end_position(a), range_get_end_position(b)); c != 0 do return c
	return position_compare(range_get_start_position(a), range_get_start_position(b))
}

range_spans_multiple_lines :: proc "contextless" (r: Range) -> bool {
	return r.end_line_number > r.start_line_number
}
