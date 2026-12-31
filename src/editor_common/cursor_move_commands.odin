// Ported from vscode/src/vs/editor/common/cursor/cursorMoveCommands.ts (MIT)
package editor_common

import "hc:base"

// All procedures return one state per given cursor unless noted. The slices are owned by the caller.

// The cursors, each followed by one a line further down.
cursor_move_commands_add_cursor_down :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	use_logical_line: bool,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	return add_cursors(view_model, cursors, use_logical_line, move_operations_translate_down, allocator)
}

// The cursors, each followed by one a line further up.
cursor_move_commands_add_cursor_up :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	use_logical_line: bool,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	return add_cursors(view_model, cursors, use_logical_line, move_operations_translate_up, allocator)
}

@(private = "file")
add_cursors :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	use_logical_line: bool,
	translate: proc(config: ^Cursor_Configuration, model: Cursor_Simple_Model, cursor: Single_Cursor_State) -> Single_Cursor_State,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	config, model, view := parts(view_model)
	result := make([]Partial_Cursor_State, 2 * len(cursors), allocator)
	for cursor, i in cursors {
		result[2 * i] = cursor_state_to_partial(cursor)
		if use_logical_line do result[2 * i + 1] = cursor_state_from_model_state(translate(config, model, cursor.model_state))
		else do result[2 * i + 1] = cursor_state_from_view_state(translate(config, view, cursor.view_state))
	}
	return result
}

// What the move operations work on.
@(private = "file")
parts :: proc(view_model: ^View_Model) -> (config: ^Cursor_Configuration, model, view: Cursor_Simple_Model) {
	config = view_model_get_cursor_config(view_model)
	model = text_model_as_cursor_simple_model(view_model.model)
	view = view_model_as_cursor_simple_model(view_model)
	return
}

cursor_move_commands_move_to_beginning_of_line :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	in_selection_mode: bool,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	config, model, view := parts(view_model)
	result := make([]Partial_Cursor_State, len(cursors), allocator)
	for cursor, i in cursors {
		view_position := cursor.view_state.position
		is_first_line_of_wrapped_line := view_position.column == cursor.model_state.position.column
		first_non_blank_column := view.get_line_first_non_whitespace_column(view.data, view_position.line_number)
		if !is_first_line_of_wrapped_line && view_position.column != first_non_blank_column {
			state := move_operations_move_to_beginning_of_line(config, view, cursor.view_state, in_selection_mode)
			result[i] = cursor_state_from_view_state(state)
		} else {
			state := move_operations_move_to_beginning_of_line(config, model, cursor.model_state, in_selection_mode)
			result[i] = cursor_state_from_model_state(state)
		}
	}
	return result
}

cursor_move_commands_move_to_end_of_line :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	in_selection_mode, sticky: bool,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	config, model, view := parts(view_model)
	result := make([]Partial_Cursor_State, len(cursors), allocator)
	for cursor, i in cursors {
		view_position, model_position := cursor.view_state.position, cursor.model_state.position
		view_rest := view.get_line_max_column(view.data, view_position.line_number) - view_position.column
		model_rest := model.get_line_max_column(model.data, model_position.line_number) - model_position.column
		if view_rest == 0 || view_rest == model_rest {
			state := move_operations_move_to_end_of_line(config, model, cursor.model_state, in_selection_mode, sticky)
			result[i] = cursor_state_from_model_state(state)
		} else {
			state := move_operations_move_to_end_of_line(config, view, cursor.view_state, in_selection_mode, sticky)
			result[i] = cursor_state_from_view_state(state)
		}
	}
	return result
}

cursor_move_commands_expand_line_selection :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	line_count := text_model_get_line_count(view_model.model)
	result := make([]Partial_Cursor_State, len(cursors), allocator)
	for cursor, i in cursors {
		selection := cursor.model_state.selection
		end := Position{selection.end_line_number + 1, 1}
		if selection.end_line_number == line_count do end = {line_count, text_model_get_line_max_column(view_model.model, line_count)}
		start := range_from_positions({selection.start_line_number, 1})
		result[i] = cursor_state_from_model_state(single_cursor_state_create(start, .Simple, 0, end, 0))
	}
	return result
}

cursor_move_commands_move_to_beginning_of_buffer :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	in_selection_mode: bool,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	return move_all(view_model, cursors, in_selection_mode, false, move_operations_move_to_beginning_of_buffer, allocator)
}

cursor_move_commands_move_to_end_of_buffer :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	in_selection_mode: bool,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	return move_all(view_model, cursors, in_selection_mode, false, move_operations_move_to_end_of_buffer, allocator)
}

// Moves the cursors in the view or in the model.
@(private = "file")
move_all :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	in_selection_mode, in_view: bool,
	move: proc(^Cursor_Configuration, Cursor_Simple_Model, Single_Cursor_State, bool) -> Single_Cursor_State,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	config, model, view := parts(view_model)
	result := make([]Partial_Cursor_State, len(cursors), allocator)
	for cursor, i in cursors {
		if in_view do result[i] = cursor_state_from_view_state(move(config, view, cursor.view_state, in_selection_mode))
		else do result[i] = cursor_state_from_model_state(move(config, model, cursor.model_state, in_selection_mode))
	}
	return result
}

// Like move_all, by a number of lines.
@(private = "file")
move_all_by :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	in_selection_mode, in_view: bool,
	count: int,
	move: proc(^Cursor_Configuration, Cursor_Simple_Model, Single_Cursor_State, bool, int) -> Single_Cursor_State,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	config, model, view := parts(view_model)
	result := make([]Partial_Cursor_State, len(cursors), allocator)
	for cursor, i in cursors {
		if in_view do result[i] = cursor_state_from_view_state(move(config, view, cursor.view_state, in_selection_mode, count))
		else do result[i] = cursor_state_from_model_state(move(config, model, cursor.model_state, in_selection_mode, count))
	}
	return result
}

cursor_move_commands_select_all :: proc(view_model: ^View_Model, cursor: Cursor_State) -> Partial_Cursor_State {
	line_count := text_model_get_line_count(view_model.model)
	end := Position{line_count, text_model_get_line_max_column(view_model.model, line_count)}
	return cursor_state_from_model_state(single_cursor_state_create({1, 1, 1, 1}, .Simple, 0, end, 0))
}

@(private = "file")
to_view_position :: proc(view_model: ^View_Model, position: Position, view_position: Maybe(Position)) -> Position {
	converter := view_model.coordinates_converter
	if p, ok := view_position.?; ok do return converter.validate_view_position(converter.data, p, position)
	return converter.convert_model_position_to_view_position(converter.data, position, .None, false, false)
}

// Selects whole lines up to the position.
cursor_move_commands_line :: proc(
	view_model: ^View_Model,
	cursor: Cursor_State,
	in_selection_mode: bool,
	model_position: Position,
	model_view_position: Maybe(Position),
) -> Partial_Cursor_State {
	position := text_model_validate_position(view_model.model, model_position)
	view_position := to_view_position(view_model, position, model_view_position)

	if !in_selection_mode {
		// Entering line selection for the first time
		line_count := text_model_get_line_count(view_model.model)
		to := Position{position.line_number + 1, 1}
		if to.line_number > line_count do to = {line_count, text_model_get_line_max_column(view_model.model, line_count)}
		start := range_from_positions({position.line_number, 1}, to)
		return cursor_state_from_model_state(single_cursor_state_create(start, .Line, 0, to, 0))
	}

	// Continuing line selection
	entering_line_number := cursor.model_state.selection_start.start_line_number
	if position.line_number < entering_line_number {
		return cursor_state_from_view_state(single_cursor_state_move(cursor.view_state, true, view_position.line_number, 1, 0))
	}
	if position.line_number > entering_line_number {
		line_count := view_model_get_line_count(view_model)
		to := Position{view_position.line_number + 1, 1}
		if to.line_number > line_count do to = {line_count, view_model_get_line_max_column(view_model, line_count)}
		return cursor_state_from_view_state(single_cursor_state_move(cursor.view_state, true, to.line_number, to.column, 0))
	}
	end := range_get_end_position(cursor.model_state.selection_start)
	return cursor_state_from_model_state(single_cursor_state_move(cursor.model_state, true, end.line_number, end.column, 0))
}

cursor_move_commands_word :: proc(
	view_model: ^View_Model,
	cursor: Cursor_State,
	in_selection_mode: bool,
	model_position: Position,
) -> Partial_Cursor_State {
	config, model, _ := parts(view_model)
	position := text_model_validate_position(view_model.model, model_position)
	return cursor_state_from_model_state(word_operations_word(config, model, cursor.model_state, in_selection_mode, position))
}

cursor_move_commands_cancel_selection :: proc(view_model: ^View_Model, cursor: Cursor_State) -> Partial_Cursor_State {
	if !single_cursor_state_has_selection(cursor.model_state) do return cursor_state_to_partial(cursor)
	position := cursor.view_state.position
	return cursor_state_from_view_state(single_cursor_state_create(range_from_positions(position), .Simple, 0, position, 0))
}

cursor_move_commands_move_to :: proc(
	view_model: ^View_Model,
	cursor: Cursor_State,
	in_selection_mode: bool,
	model_position: Position,
	model_view_position: Maybe(Position),
) -> Partial_Cursor_State {
	if in_selection_mode {
		#partial switch cursor.model_state.selection_start_kind {
		case .Word: return cursor_move_commands_word(view_model, cursor, in_selection_mode, model_position)
		case .Line: return cursor_move_commands_line(view_model, cursor, in_selection_mode, model_position, model_view_position)
		}
	}
	position := text_model_validate_position(view_model.model, model_position)
	to := to_view_position(view_model, position, model_view_position)
	return cursor_state_from_view_state(single_cursor_state_move(cursor.view_state, in_selection_mode, to.line_number, to.column, 0))
}

// ok is false if the direction is not one of a simple move.
cursor_move_commands_simple_move :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	direction: Cursor_Move_Direction,
	in_selection_mode: bool,
	value: int,
	unit: Cursor_Move_Unit,
	allocator := context.allocator,
) -> (
	result: []Partial_Cursor_State,
	ok: bool,
) {
	ok = true
	by_wrapped_line := unit == .Wrapped_Line
	switch direction {
	case .Left, .Right:
		result = move_horizontally(view_model, cursors, direction == .Left, in_selection_mode, value, unit == .Half_Line, allocator)
	case .Up:
		if unit == .Folded_Line do result = move_by_folded_lines(view_model, cursors, true, in_selection_mode, value, allocator)
		else do result = move_all_by(view_model, cursors, in_selection_mode, by_wrapped_line, value, move_operations_move_up, allocator)
	case .Down:
		if unit == .Folded_Line do result = move_by_folded_lines(view_model, cursors, false, in_selection_mode, value, allocator)
		else do result = move_all_by(view_model, cursors, in_selection_mode, by_wrapped_line, value, move_operations_move_down, allocator)
	case .Prev_Blank_Line:
		result = move_all(view_model, cursors, in_selection_mode, by_wrapped_line, move_operations_move_to_prev_blank_line, allocator)
	case .Next_Blank_Line:
		result = move_all(view_model, cursors, in_selection_mode, by_wrapped_line, move_operations_move_to_next_blank_line, allocator)
	case .Wrapped_Line_Start,
	     .Wrapped_Line_First_Non_Whitespace_Character,
	     .Wrapped_Line_Column_Center,
	     .Wrapped_Line_End,
	     .Wrapped_Line_Last_Non_Whitespace_Character:
		_, _, view := parts(view_model)
		result = make([]Partial_Cursor_State, len(cursors), allocator)
		for cursor, i in cursors {
			line_number := cursor.view_state.position.line_number
			column: int
			#partial switch direction {
			case .Wrapped_Line_Start: column = view.get_line_min_column(view.data, line_number)
			case .Wrapped_Line_First_Non_Whitespace_Character:
				column = view.get_line_first_non_whitespace_column(view.data, line_number)
			case .Wrapped_Line_Column_Center:
				min_column := view.get_line_min_column(view.data, line_number)
				column = (view.get_line_max_column(view.data, line_number) + min_column + 1) / 2
			case .Wrapped_Line_End: column = view.get_line_max_column(view.data, line_number)
			case .Wrapped_Line_Last_Non_Whitespace_Character:
				column = view.get_line_last_non_whitespace_column(view.data, line_number)
			}
			state := single_cursor_state_move(cursor.view_state, in_selection_mode, line_number, column, 0)
			result[i] = cursor_state_from_view_state(state)
		}
	case .View_Port_Top, .View_Port_Center, .View_Port_Bottom, .View_Port_If_Outside:
		return nil, false
	}
	return
}

// Moves the first cursor only, except for .View_Port_If_Outside. ok is false if the direction is not one of a viewport move.
cursor_move_commands_viewport_move :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	direction: Cursor_Move_Direction,
	in_selection_mode: bool,
	value: int,
	allocator := context.allocator,
) -> (
	result: []Partial_Cursor_State,
	ok: bool,
) {
	visible_view_range := view_model_get_completely_visible_view_range(view_model)
	converter := view_model.coordinates_converter
	visible_model_range := converter.convert_view_range_to_model_range(converter.data, visible_view_range)

	// Move on to the second line if the first line start is not included in the range
	first_line := visible_model_range.start_line_number
	if visible_model_range.start_column != text_model_get_line_min_column(view_model.model, first_line) do first_line += 1

	model_line_number: int
	#partial switch direction {
	case .View_Port_Top: // Move to the nth line start in the viewport (from the top)
		model_line_number = min(visible_model_range.end_line_number, first_line + value - 1)
	case .View_Port_Bottom: // Move to the nth line start in the viewport (from the bottom)
		model_line_number = max(first_line, visible_model_range.end_line_number - value + 1)
	case .View_Port_Center: // Move to the line start in the viewport center
		model_line_number = (visible_model_range.start_line_number + visible_model_range.end_line_number + 1) / 2
	case .View_Port_If_Outside: // Move to a position inside the viewport
		result = make([]Partial_Cursor_State, len(cursors), allocator)
		for cursor, i in cursors {
			result[i] = cursor_move_commands_find_position_in_viewport_if_outside(view_model, cursor, visible_view_range, in_selection_mode)
		}
		return result, true
	case:
		return nil, false
	}
	model_column := text_model_get_line_first_non_whitespace_column(view_model.model, model_line_number)
	result = make([]Partial_Cursor_State, 1, allocator)
	state := single_cursor_state_move(cursors[0].model_state, in_selection_mode, model_line_number, model_column, 0)
	result[0] = cursor_state_from_model_state(state)
	return result, true
}

cursor_move_commands_find_position_in_viewport_if_outside :: proc(
	view_model: ^View_Model,
	cursor: Cursor_State,
	visible_view_range: Range,
	in_selection_mode: bool,
) -> Partial_Cursor_State {
	view_line_number := cursor.view_state.position.line_number
	first, last := visible_view_range.start_line_number, visible_view_range.end_line_number - 1
	// Nothing to do, cursor is in viewport
	if first <= view_line_number && view_line_number <= last do return cursor_state_to_partial(cursor)

	new_view_line_number := view_line_number > last ? last : first
	config, _, view := parts(view_model)
	position := move_operations_vertical(
		config,
		view,
		view_line_number,
		cursor.view_state.position.column,
		cursor.view_state.leftover_visible_columns,
		new_view_line_number,
		false,
	)
	return cursor_state_from_view_state(
		single_cursor_state_move(
			cursor.view_state,
			in_selection_mode,
			position.line_number,
			position.column,
			position.leftover_visible_columns,
		),
	)
}

@(private = "file")
move_horizontally :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	left, in_selection_mode: bool,
	no_of_columns: int,
	half_line: bool,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	config, _, view := parts(view_model)
	result := make([]Partial_Cursor_State, len(cursors), allocator)
	for cursor, i in cursors {
		line_number := cursor.view_state.position.line_number
		to_left, count := left, no_of_columns
		if half_line {
			// Move by half the current line length. Like upstream, this does not look at the text direction.
			count = (view_model_get_line_length(view_model, line_number) + 1) / 2
		} else if view_model_get_text_direction(view_model, line_number) == .RTL {
			to_left = !to_left
		}
		move := to_left ? move_operations_move_left : move_operations_move_right
		result[i] = cursor_state_from_view_state(move(config, view, cursor.view_state, in_selection_mode, count))
	}
	return result
}

// Moves by model lines, skipping over folded regions.
@(private = "file")
move_by_folded_lines :: proc(
	view_model: ^View_Model,
	cursors: []Cursor_State,
	up, in_selection_mode: bool,
	count: int,
	allocator := context.allocator,
) -> []Partial_Cursor_State {
	config, model, _ := parts(view_model)
	line_count := text_model_get_line_count(view_model.model)
	hidden_areas := view_model_get_hidden_areas(view_model, context.temp_allocator)
	result := make([]Partial_Cursor_State, len(cursors), allocator)
	for cursor, i in cursors {
		state := cursor.model_state
		start_line := state.position.line_number
		if single_cursor_state_has_selection(state) && !in_selection_mode {
			start_line = up ? state.selection.start_line_number : state.selection.end_line_number
		}
		if up {
			delta := start_line - target_folded_up(start_line, count, hidden_areas)
			if delta != 0 do state = move_operations_move_up(config, model, state, in_selection_mode, delta)
		} else {
			delta := target_folded_down(start_line, count, hidden_areas, line_count) - start_line
			if delta != 0 do state = move_operations_move_down(config, model, state, in_selection_mode, delta)
		}
		result[i] = cursor_state_from_model_state(state)
	}
	return result
}

// Compute the target line after moving `count` steps downward from `start_line`, treating each folded region as a single step.
@(private = "file")
target_folded_down :: proc(start_line, count: int, hidden_areas: []Range, line_count: int) -> int {
	line := start_line
	i := 0
	for _ in 0 ..< count {
		if line >= line_count do return line_count
		candidate := line + 1
		for i < len(hidden_areas) && hidden_areas[i].end_line_number < candidate do i += 1
		if i < len(hidden_areas) && hidden_areas[i].start_line_number <= candidate do candidate = hidden_areas[i].end_line_number + 1
		// The next visible line does not exist (e.g. a fold reaches EOF).
		if candidate > line_count do return line
		line = candidate
	}
	return line
}

// Compute the target line after moving `count` steps upward from `start_line`, treating each folded region as a single step.
@(private = "file")
target_folded_up :: proc(start_line, count: int, hidden_areas: []Range) -> int {
	line := start_line
	i := len(hidden_areas) - 1
	for _ in 0 ..< count {
		if line <= 1 do return 1
		candidate := line - 1
		for i >= 0 && hidden_areas[i].start_line_number > candidate do i -= 1
		if i >= 0 && hidden_areas[i].end_line_number >= candidate do candidate = hidden_areas[i].start_line_number - 1
		// The previous visible line does not exist (e.g. a fold reaches BOF).
		if candidate < 1 do return line
		line = candidate
	}
	return line
}

// ---------------------------------------------------------------------------------------------------------------------
// The arguments of the command `cursorMove`

// Positions in the view for cursor move command.
Cursor_Move_Direction :: enum u8 {
	Left,
	Right,
	Up,
	Down,
	Prev_Blank_Line,
	Next_Blank_Line,
	Wrapped_Line_Start,
	Wrapped_Line_First_Non_Whitespace_Character,
	Wrapped_Line_Column_Center,
	Wrapped_Line_End,
	Wrapped_Line_Last_Non_Whitespace_Character,
	View_Port_Top,
	View_Port_Center,
	View_Port_Bottom,
	View_Port_If_Outside,
}

Cursor_Move_Unit :: enum u8 {
	None,
	Line,
	Wrapped_Line,
	Character,
	Half_Line,
	Folded_Line,
}

// The values of the argument `to`.
CURSOR_MOVE_RAW_DIRECTIONS := [Cursor_Move_Direction]string {
	.Left                                        = "left",
	.Right                                       = "right",
	.Up                                          = "up",
	.Down                                        = "down",
	.Prev_Blank_Line                             = "prevBlankLine",
	.Next_Blank_Line                             = "nextBlankLine",
	.Wrapped_Line_Start                          = "wrappedLineStart",
	.Wrapped_Line_First_Non_Whitespace_Character = "wrappedLineFirstNonWhitespaceCharacter",
	.Wrapped_Line_Column_Center                  = "wrappedLineColumnCenter",
	.Wrapped_Line_End                            = "wrappedLineEnd",
	.Wrapped_Line_Last_Non_Whitespace_Character  = "wrappedLineLastNonWhitespaceCharacter",
	.View_Port_Top                               = "viewPortTop",
	.View_Port_Center                            = "viewPortCenter",
	.View_Port_Bottom                            = "viewPortBottom",
	.View_Port_If_Outside                        = "viewPortIfOutside",
}

// The values of the argument `by`.
CURSOR_MOVE_RAW_UNITS := [Cursor_Move_Unit]string {
	.None         = "",
	.Line         = "line",
	.Wrapped_Line = "wrappedLine",
	.Character    = "character",
	.Half_Line    = "halfLine",
	.Folded_Line  = "foldedLine",
}

CURSOR_MOVE_DESCRIPTION :: "Move cursor to a logical position in the view"

// Describes the one argument of the command.
CURSOR_MOVE_ARGUMENT_NAME :: "Cursor move argument object"
CURSOR_MOVE_ARGUMENT_DESCRIPTION :: `Property-value pairs that can be passed through this argument:
	* 'to': A mandatory logical position value providing where to move the cursor.
		'left', 'right', 'up', 'down', 'prevBlankLine', 'nextBlankLine',
		'wrappedLineStart', 'wrappedLineEnd', 'wrappedLineColumnCenter'
		'wrappedLineFirstNonWhitespaceCharacter', 'wrappedLineLastNonWhitespaceCharacter'
		'viewPortTop', 'viewPortCenter', 'viewPortBottom', 'viewPortIfOutside'
	* 'by': Unit to move. Default is computed based on 'to' value.
		'line', 'wrappedLine', 'character', 'halfLine', 'foldedLine'
		Use 'foldedLine' with 'up'/'down' to move by logical lines while treating each folded region as a single step.
	* 'value': Number of units to move. Default is '1'.
	* 'select': If 'true' makes the selection. Default is 'false'.
	* 'noHistory': If 'true' does not add the movement to navigation history. Default is 'false'.`

// The JSON schema of the argument.
CURSOR_MOVE_ARGUMENT_SCHEMA :: `{"type":"object","required":["to"],"properties":{"to":{"type":"string","enum":["left","right","up","down","prevBlankLine","nextBlankLine","wrappedLineStart","wrappedLineEnd","wrappedLineColumnCenter","wrappedLineFirstNonWhitespaceCharacter","wrappedLineLastNonWhitespaceCharacter","viewPortTop","viewPortCenter","viewPortBottom","viewPortIfOutside"]},"by":{"type":"string","enum":["line","wrappedLine","character","halfLine","foldedLine"]},"value":{"type":"number","default":1},"select":{"type":"boolean","default":false},"noHistory":{"type":"boolean","default":false}}}`

Cursor_Move_Raw_Arguments :: struct {
	to:         string,
	by:         string, // "" = by default
	value:      int, // 0 = 1
	select:     bool,
	no_history: bool,
}

Cursor_Move_Parsed_Arguments :: struct {
	direction:  Cursor_Move_Direction,
	unit:       Cursor_Move_Unit,
	select:     bool,
	value:      int,
	no_history: bool,
}

// Reads the argument from a keybinding. ok is false if it does not have the right form (`metadata.args[0].constraint`). The
// strings are borrowed.
cursor_move_raw_arguments_from_js_value :: proc(value: base.Js_Value) -> (args: Cursor_Move_Raw_Arguments, ok: bool) {
	object := value.(^base.Js_Object) or_return
	args.to = base.js_object_get(object, "to").(string) or_return
	if v := base.js_object_get(object, "select"); v != nil do args.select = v.(bool) or_return
	if v := base.js_object_get(object, "by"); v != nil do args.by = v.(string) or_return
	if v := base.js_object_get(object, "value"); v != nil do args.value = int(v.(f64) or_return)
	if v := base.js_object_get(object, "noHistory"); v != nil do args.no_history = v.(bool) or_return
	return args, true
}

// ok is false for an unknown direction.
cursor_move_parse :: proc(args: Cursor_Move_Raw_Arguments) -> (result: Cursor_Move_Parsed_Arguments, ok: bool) {
	for name, direction in CURSOR_MOVE_RAW_DIRECTIONS {
		if name == args.to {
			result.direction = direction
			ok = true
		}
	}
	if !ok do return
	for name, unit in CURSOR_MOVE_RAW_UNITS do if name == args.by do result.unit = unit
	result.select = args.select
	result.value = args.value == 0 ? 1 : args.value
	result.no_history = args.no_history
	return
}
