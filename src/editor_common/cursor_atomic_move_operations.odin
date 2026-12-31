// Ported from vscode/src/vs/editor/common/cursor/cursorAtomicMoveOperations.ts (MIT)
package editor_common

import "hc:base"

Atomic_Tab_Move_Direction :: enum u8 {
	Left,
	Right,
	Nearest,
}

// Get the visible column at the position. If we get to a non-whitespace character first or past the end of string then return -1.
// `position` and the results are 0-based.
atomic_tab_move_operations_whitespace_visible_column :: proc(
	line_content: string16,
	position, tab_size: int,
) -> (
	prev_tab_stop_position, prev_tab_stop_visible_column, visible_column: int,
) {
	prev_tab_stop_position, prev_tab_stop_visible_column = -1, -1
	for unit, i in base.text_units(line_content) {
		if i == position do return
		if visible_column % tab_size == 0 {
			prev_tab_stop_position = i
			prev_tab_stop_visible_column = visible_column
		}
		switch unit {
		case ' ': visible_column += 1
		case '\t': visible_column = cursor_columns_next_render_tab_stop(visible_column, tab_size)
		case: return -1, -1, -1
		}
	}
	if position == len(line_content) do return
	return -1, -1, -1
}

// Return the position that should result from a move left, right or to the nearest tab, if atomic tabs are enabled. Left and right
// are used for the arrow key movements, nearest is used for mouse selection. It returns -1 if atomic tabs are not relevant and you
// should fall back to normal behaviour. `position` and the result are 0-based.
atomic_tab_move_operations_atomic_position :: proc(
	line_content: string16,
	position, tab_size: int,
	direction: Atomic_Tab_Move_Direction,
) -> int {
	// Get the 0-based visible column corresponding to the position, or return -1 if it is not in the initial whitespace.
	prev_position, prev_visible_column, visible_column := atomic_tab_move_operations_whitespace_visible_column(
		line_content,
		position,
		tab_size,
	)
	if visible_column == -1 do return -1

	left: bool
	switch direction {
	case .Left: left = true
	case .Right: left = false
	case .Nearest:
		if visible_column % tab_size == 0 do return position
		// Go to the nearest indentation.
		left = 2 * (visible_column % tab_size) <= tab_size
	}

	// The target of the scan to the right, and where it starts.
	from, current, target: int
	if left {
		if prev_position == -1 do return -1
		// If the direction is left, we need to keep scanning right to ensure that target + tab_size is before non-whitespace. This is
		// so that when we press left at the end of a partial indentation it only goes one character. For example '      foo' with
		// tab_size 4 should jump from position 6 to position 5, not 4.
		from, current, target = prev_position, prev_visible_column, prev_visible_column + tab_size
	} else {
		from, current, target = position, visible_column, cursor_columns_next_render_tab_stop(visible_column, tab_size)
	}

	for i in from ..= len(line_content) {
		if current == target do return left ? prev_position : i
		if i == len(line_content) do break
		switch base.text_char_code_at(line_content, i) {
		case ' ': current += 1
		case '\t': current = cursor_columns_next_render_tab_stop(current, tab_size)
		case: return -1
		}
	}
	return -1 // It must have been a partial indentation.
}
