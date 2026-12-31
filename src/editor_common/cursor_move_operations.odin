// Ported from vscode/src/vs/editor/common/cursor/cursorMoveOperations.ts (MIT)
package editor_common

import "hc:base"

Cursor_Position :: struct {
	using position:           Position,
	leftover_visible_columns: int,
}

@(private = "file")
line_content :: proc(model: Cursor_Simple_Model, line_number: int) -> string16 {
	return model.get_line_content(model.data, line_number, context.temp_allocator)
}

move_operations_left_position :: proc(model: Cursor_Simple_Model, position: Position) -> Position {
	if position.column > model.get_line_min_column(model.data, position.line_number) {
		length := base.prev_char_length(line_content(model, position.line_number), position.column - 1)
		return {position.line_number, position.column - length}
	}
	if position.line_number > 1 {
		return {position.line_number - 1, model.get_line_max_column(model.data, position.line_number - 1)}
	}
	return position
}

@(private = "file")
left_position_atomic_soft_tabs :: proc(model: Cursor_Simple_Model, position: Position, tab_size: int) -> Position {
	if position.column <= model.get_line_indent_column(model.data, position.line_number) {
		min_column := model.get_line_min_column(model.data, position.line_number)
		line := line_content(model, position.line_number)
		new_position := atomic_tab_move_operations_atomic_position(line, position.column - 1, tab_size, .Left)
		if new_position != -1 && new_position + 1 >= min_column do return {position.line_number, new_position + 1}
	}
	return move_operations_left_position(model, position)
}

// `no_of_columns` must be either 1 or half the length of the line (for half lines).
move_operations_move_left :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
	no_of_columns: int,
) -> Single_Cursor_State {
	target: Position
	if single_cursor_state_has_selection(cursor) && !in_selection_mode {
		// If the user has a selection and does not want to extend it, put the cursor at the beginning of the selection.
		target = range_get_start_position(cursor.selection)
	} else {
		// This has no effect if no_of_columns is 1. It is ok to do so in the half-line scenario. We clip the position before
		// normalization, as normalization is not defined for possibly negative columns.
		pos := position_delta(cursor.position, 0, -(no_of_columns - 1))
		normalized := model.normalize_position(model.data, clip_position_column(pos, model), .Left)
		if config.sticky_tab_stops do target = left_position_atomic_soft_tabs(model, normalized, config.tab_size)
		else do target = move_operations_left_position(model, normalized)
	}
	return single_cursor_state_move(cursor, in_selection_mode, target.line_number, target.column, 0)
}

// Adjusts the column so that it is within min/max of the line.
@(private = "file")
clip_position_column :: proc(position: Position, model: Cursor_Simple_Model) -> Position {
	min_column := model.get_line_min_column(model.data, position.line_number)
	max_column := model.get_line_max_column(model.data, position.line_number)
	return {position.line_number, max(min_column, min(position.column, max_column))}
}

move_operations_right_position :: proc(model: Cursor_Simple_Model, line_number, column: int) -> Position {
	position := Position{line_number, column}
	if column < model.get_line_max_column(model.data, line_number) {
		position.column += base.next_char_length(line_content(model, line_number), column - 1)
	} else if line_number < model.get_line_count(model.data) {
		position = {line_number + 1, model.get_line_min_column(model.data, line_number + 1)}
	}
	return model.normalize_position(model.data, position, .Right)
}

move_operations_right_position_atomic_soft_tabs :: proc(model: Cursor_Simple_Model, line_number, column, tab_size: int) -> Position {
	if column < model.get_line_indent_column(model.data, line_number) {
		new_position := atomic_tab_move_operations_atomic_position(line_content(model, line_number), column - 1, tab_size, .Right)
		if new_position != -1 do return {line_number, new_position + 1}
	}
	return move_operations_right_position(model, line_number, column)
}

move_operations_right :: proc(config: ^Cursor_Configuration, model: Cursor_Simple_Model, position: Position) -> Position {
	if config.sticky_tab_stops {
		return move_operations_right_position_atomic_soft_tabs(model, position.line_number, position.column, config.tab_size)
	}
	return move_operations_right_position(model, position.line_number, position.column)
}

move_operations_move_right :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
	no_of_columns: int,
) -> Single_Cursor_State {
	target: Position
	if single_cursor_state_has_selection(cursor) && !in_selection_mode {
		// Move right without selection cancels selection and puts cursor at the end of the selection
		target = range_get_end_position(cursor.selection)
	} else {
		pos := position_delta(cursor.position, 0, no_of_columns - 1)
		normalized := model.normalize_position(model.data, clip_position_column(pos, model), .Right)
		target = move_operations_right(config, model, normalized)
	}
	return single_cursor_state_move(cursor, in_selection_mode, target.line_number, target.column, 0)
}

move_operations_vertical :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	line_number, column, leftover_visible_columns, new_line_number: int,
	allow_move_on_edge_line: bool,
	normalization_affinity: Maybe(Position_Affinity) = nil,
) -> Cursor_Position {
	current_visible_column :=
		cursor_columns_visible_column_from_column(line_content(model, line_number), column, config.tab_size) + leftover_visible_columns
	line_count := model.get_line_count(model.data)
	was_at_edge_position: bool
	if new_line_number < line_number do was_at_edge_position = line_number == 1 && column == 1
	else do was_at_edge_position = line_number == line_count && column == model.get_line_max_column(model.data, line_number)

	target := Position{clamp(new_line_number, 1, line_count), column}
	if new_line_number < 1 {
		if allow_move_on_edge_line do target.column = model.get_line_min_column(model.data, target.line_number)
		else do target.column = min(model.get_line_max_column(model.data, target.line_number), column)
	} else if new_line_number > line_count {
		max_column := model.get_line_max_column(model.data, target.line_number)
		target.column = allow_move_on_edge_line ? max_column : min(max_column, column)
	} else {
		target.column = cursor_configuration_column_from_visible_column(config, model, target.line_number, current_visible_column)
	}

	leftover := 0
	if !was_at_edge_position {
		line := line_content(model, target.line_number)
		leftover = current_visible_column - cursor_columns_visible_column_from_column(line, target.column, config.tab_size)
	}

	if affinity, ok := normalization_affinity.?; ok {
		new_position := model.normalize_position(model.data, target, affinity)
		leftover += target.column - new_position.column
		target = new_position
	}
	return {target, leftover}
}

move_operations_down :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	line_number, column, leftover_visible_columns, count: int,
	allow_move_on_last_line: bool,
) -> Cursor_Position {
	return move_operations_vertical(
		config,
		model,
		line_number,
		column,
		leftover_visible_columns,
		line_number + count,
		allow_move_on_last_line,
		Position_Affinity.Right_Of_Injected_Text,
	)
}

move_operations_move_down :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
	lines_count: int,
) -> Single_Cursor_State {
	from := cursor.position
	// Move down acts relative to the end of selection
	if single_cursor_state_has_selection(cursor) && !in_selection_mode do from = range_get_end_position(cursor.selection)

	r: Cursor_Position
	i := 0
	for {
		r = move_operations_down(
			config,
			model,
			from.line_number + i,
			from.column,
			cursor.leftover_visible_columns,
			lines_count,
			true,
		)
		normalized := model.normalize_position(model.data, r.position, .None)
		if normalized.line_number > from.line_number do break
		i += 1
		if i > 10 || from.line_number + i >= model.get_line_count(model.data) do break
	}
	return single_cursor_state_move(cursor, in_selection_mode, r.line_number, r.column, r.leftover_visible_columns)
}

@(private = "file")
translate :: proc(start, position: Cursor_Position) -> Single_Cursor_State {
	return single_cursor_state_create(
		range_from_positions(start.position),
		.Simple,
		start.leftover_visible_columns,
		position.position,
		position.leftover_visible_columns,
	)
}

// The cursor with its selection one line further down.
move_operations_translate_down :: proc(config: ^Cursor_Configuration, model: Cursor_Simple_Model, cursor: Single_Cursor_State) -> Single_Cursor_State {
	s := cursor.selection
	return translate(
		move_operations_down(
			config,
			model,
			s.selection_start_line_number,
			s.selection_start_column,
			cursor.selection_start_leftover_visible_columns,
			1,
			false,
		),
		move_operations_down(config, model, s.position_line_number, s.position_column, cursor.leftover_visible_columns, 1, false),
	)
}

move_operations_up :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	line_number, column, leftover_visible_columns, count: int,
	allow_move_on_first_line: bool,
) -> Cursor_Position {
	return move_operations_vertical(
		config,
		model,
		line_number,
		column,
		leftover_visible_columns,
		line_number - count,
		allow_move_on_first_line,
		Position_Affinity.Left_Of_Injected_Text,
	)
}

move_operations_move_up :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
	lines_count: int,
) -> Single_Cursor_State {
	from := cursor.position
	// Move up acts relative to the beginning of selection
	if single_cursor_state_has_selection(cursor) && !in_selection_mode do from = range_get_start_position(cursor.selection)
	r := move_operations_up(config, model, from.line_number, from.column, cursor.leftover_visible_columns, lines_count, true)
	return single_cursor_state_move(cursor, in_selection_mode, r.line_number, r.column, r.leftover_visible_columns)
}

// The cursor with its selection one line further up.
move_operations_translate_up :: proc(config: ^Cursor_Configuration, model: Cursor_Simple_Model, cursor: Single_Cursor_State) -> Single_Cursor_State {
	s := cursor.selection
	return translate(
		move_operations_up(
			config,
			model,
			s.selection_start_line_number,
			s.selection_start_column,
			cursor.selection_start_leftover_visible_columns,
			1,
			false,
		),
		move_operations_up(config, model, s.position_line_number, s.position_column, cursor.leftover_visible_columns, 1, false),
	)
}

// empty or contains only whitespace
@(private = "file")
is_blank_line :: proc(model: Cursor_Simple_Model, line_number: int) -> bool {
	return model.get_line_first_non_whitespace_column(model.data, line_number) == 0
}

move_operations_move_to_prev_blank_line :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
) -> Single_Cursor_State {
	line_number := cursor.position.line_number
	// If our current line is blank, move to the previous non-blank line
	for line_number > 1 && is_blank_line(model, line_number) do line_number -= 1
	// Find the previous blank line
	for line_number > 1 && !is_blank_line(model, line_number) do line_number -= 1
	return single_cursor_state_move(cursor, in_selection_mode, line_number, model.get_line_min_column(model.data, line_number), 0)
}

move_operations_move_to_next_blank_line :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
) -> Single_Cursor_State {
	line_count := model.get_line_count(model.data)
	line_number := cursor.position.line_number
	// If our current line is blank, move to the next non-blank line
	for line_number < line_count && is_blank_line(model, line_number) do line_number += 1
	// Find the next blank line
	for line_number < line_count && !is_blank_line(model, line_number) do line_number += 1
	return single_cursor_state_move(cursor, in_selection_mode, line_number, model.get_line_min_column(model.data, line_number), 0)
}

move_operations_move_to_beginning_of_line :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
) -> Single_Cursor_State {
	line_number := cursor.position.line_number
	min_column := model.get_line_min_column(model.data, line_number)
	column := model.get_line_first_non_whitespace_column(model.data, line_number)
	if column == 0 || cursor.position.column == column do column = min_column
	return single_cursor_state_move(cursor, in_selection_mode, line_number, column, 0)
}

// If `sticky`, the cursor stays at the end when it moves to other lines.
move_operations_move_to_end_of_line :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode, sticky: bool,
) -> Single_Cursor_State {
	line_number := cursor.position.line_number
	max_column := model.get_line_max_column(model.data, line_number)
	leftover := sticky ? base.MAX_SAFE_SMALL_INTEGER - max_column : 0
	return single_cursor_state_move(cursor, in_selection_mode, line_number, max_column, leftover)
}

move_operations_move_to_beginning_of_buffer :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
) -> Single_Cursor_State {
	return single_cursor_state_move(cursor, in_selection_mode, 1, 1, 0)
}

move_operations_move_to_end_of_buffer :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
) -> Single_Cursor_State {
	last_line_number := model.get_line_count(model.data)
	last_column := model.get_line_max_column(model.data, last_line_number)
	return single_cursor_state_move(cursor, in_selection_mode, last_line_number, last_column, 0)
}
