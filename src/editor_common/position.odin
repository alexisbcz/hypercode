// Ported from vscode/src/vs/editor/common/core/position.ts (MIT)
// `IPosition` and `Position` are the same type.
package editor_common

import "core:fmt"

// Lines and columns start at 1. The column is between the UTF-16 units column-2 and column-1 of the line.
Position :: struct {
	line_number: int,
	column:      int,
}

position_create :: #force_inline proc "contextless" (line_number, column: int) -> Position {
	return {line_number, column}
}

position_delta :: proc "contextless" (p: Position, delta_line_number := 0, delta_column := 0) -> Position {
	return {max(1, p.line_number + delta_line_number), max(1, p.column + delta_column)}
}

@(private = "file")
position_equals_value :: #force_inline proc "contextless" (a, b: Position) -> bool {return a == b}

@(private = "file")
position_equals_maybe :: proc "contextless" (a, b: Maybe(Position)) -> bool {
	x, x_ok := a.?
	y, y_ok := b.?
	return x_ok == y_ok && (!x_ok || x == y)
}

// Two nil values are equal.
position_equals :: proc {
	position_equals_value,
	position_equals_maybe,
}

position_is_before :: proc "contextless" (a, b: Position) -> bool {
	if a.line_number != b.line_number do return a.line_number < b.line_number
	return a.column < b.column
}

position_is_before_or_equal :: proc "contextless" (a, b: Position) -> bool {
	if a.line_number != b.line_number do return a.line_number < b.line_number
	return a.column <= b.column
}

position_compare :: proc "contextless" (a, b: Position) -> int {
	if a.line_number != b.line_number do return a.line_number - b.line_number
	return a.column - b.column
}

// `(line,column)`. Owned by the caller.
position_to_string :: proc(p: Position, allocator := context.allocator) -> string {
	return fmt.aprintf("(%d,%d)", p.line_number, p.column, allocator = allocator)
}
