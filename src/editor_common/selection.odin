// Ported from vscode/src/vs/editor/common/core/selection.ts (MIT)
// `ISelection` and `Selection` are the same type.
package editor_common

import "core:fmt"

Selection_Direction :: enum u8 {
	LTR, // starts above where it ends
	RTL, // starts below where it ends
}

// A range with an anchor (selection start) and a cursor position. Always build it with selection_create or one of the other
// procedures, so that `range` agrees with the other fields. A Selection can be passed wherever a Range is expected.
Selection :: struct {
	using range:                 Range,
	selection_start_line_number: int,
	selection_start_column:      int,
	position_line_number:        int,
	position_column:             int,
}

selection_create :: proc "contextless" (selection_start_line_number, selection_start_column, position_line_number, position_column: int) -> Selection {
	return {
		range = range_create(selection_start_line_number, selection_start_column, position_line_number, position_column),
		selection_start_line_number = selection_start_line_number,
		selection_start_column = selection_start_column,
		position_line_number = position_line_number,
		position_column = position_column,
	}
}

// `[start -> position]`. Owned by the caller.
selection_to_string :: proc(s: Selection, allocator := context.allocator) -> string {
	return fmt.aprintf(
		"[%d,%d -> %d,%d]",
		s.selection_start_line_number, s.selection_start_column, s.position_line_number, s.position_column,
		allocator = allocator,
	)
}

selection_equals_selection :: proc "contextless" (a, b: Selection) -> bool {
	return a.selection_start_line_number == b.selection_start_line_number &&
	       a.selection_start_column == b.selection_start_column &&
	       a.position_line_number == b.position_line_number &&
	       a.position_column == b.position_column
}

selection_get_direction :: proc "contextless" (s: Selection) -> Selection_Direction {
	if s.selection_start_line_number == s.start_line_number && s.selection_start_column == s.start_column do return .LTR
	return .RTL
}

// Keeps the direction.
selection_set_end_position :: proc "contextless" (s: Selection, end_line_number, end_column: int) -> Selection {
	if selection_get_direction(s) == .LTR do return selection_create(s.start_line_number, s.start_column, end_line_number, end_column)
	return selection_create(end_line_number, end_column, s.start_line_number, s.start_column)
}

// Keeps the direction.
selection_set_start_position :: proc "contextless" (s: Selection, start_line_number, start_column: int) -> Selection {
	if selection_get_direction(s) == .LTR do return selection_create(start_line_number, start_column, s.end_line_number, s.end_column)
	return selection_create(s.end_line_number, s.end_column, start_line_number, start_column)
}

// The position of the cursor.
selection_get_position :: proc "contextless" (s: Selection) -> Position {
	return {s.position_line_number, s.position_column}
}

selection_get_selection_start :: proc "contextless" (s: Selection) -> Position {
	return {s.selection_start_line_number, s.selection_start_column}
}

@(private = "file")
selection_from_position :: proc "contextless" (p: Position) -> Selection {
	return selection_create(p.line_number, p.column, p.line_number, p.column)
}

@(private = "file")
selection_from_two_positions :: proc "contextless" (start, end: Position) -> Selection {
	return selection_create(start.line_number, start.column, end.line_number, end.column)
}

selection_from_positions :: proc {
	selection_from_position,
	selection_from_two_positions,
}

selection_from_range :: proc "contextless" (r: Range, direction: Selection_Direction) -> Selection {
	return selection_create_with_direction(r.start_line_number, r.start_column, r.end_line_number, r.end_column, direction)
}

// nil and an empty slice are equal.
selection_selections_arr_equal :: proc "contextless" (a, b: []Selection) -> bool {
	if len(a) != len(b) do return false
	for s, i in a do if !selection_equals_selection(s, b[i]) do return false
	return true
}

selection_create_with_direction :: proc "contextless" (start_line_number, start_column, end_line_number, end_column: int, direction: Selection_Direction) -> Selection {
	if direction == .LTR do return selection_create(start_line_number, start_column, end_line_number, end_column)
	return selection_create(end_line_number, end_column, start_line_number, start_column)
}
