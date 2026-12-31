// Ported from vscode/src/vs/editor/common/cursor/cursorColumnSelection.ts (MIT)
package editor_common

Column_Select_Result :: struct {
	view_states:        []Single_Cursor_State, // owned by the caller
	reversed:           bool,
	from_line_number:   int,
	from_visual_column: int,
	to_line_number:     int,
	to_visual_column:   int,
}

column_selection_column_select :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	from_line_number, from_visible_column, to_line_number, to_visible_column: int,
	allocator := context.allocator,
) -> Column_Select_Result {
	line_count := abs(to_line_number - from_line_number) + 1
	reversed := from_line_number > to_line_number
	step := reversed ? -1 : 1

	result := make([dynamic]Single_Cursor_State, 0, line_count, allocator)
	for i in 0 ..< line_count {
		line_number := from_line_number + step * i
		start_column := cursor_configuration_column_from_visible_column(config, model, line_number, from_visible_column)
		end_column := cursor_configuration_column_from_visible_column(config, model, line_number, to_visible_column)
		visible_start := cursor_configuration_visible_column_from_column(config, model, {line_number, start_column})
		visible_end := cursor_configuration_visible_column_from_column(config, model, {line_number, end_column})

		if from_visible_column < to_visible_column { // left to right
			if visible_start > to_visible_column || visible_end < from_visible_column do continue
		} else if from_visible_column > to_visible_column { // right to left
			if visible_end > from_visible_column || visible_start < to_visible_column do continue
		}
		start := range_from_positions({line_number, start_column})
		append(&result, single_cursor_state_create(start, .Simple, 0, {line_number, end_column}, 0))
	}

	if len(result) == 0 {
		// We are after all the lines, so add cursor at the end of each line
		for i in 0 ..< line_count {
			line_number := from_line_number + step * i
			end := Position{line_number, model.get_line_max_column(model.data, line_number)}
			append(&result, single_cursor_state_create(range_from_positions(end), .Simple, 0, end, 0))
		}
	}

	return {
		view_states = result[:],
		reversed = reversed,
		from_line_number = from_line_number,
		from_visual_column = from_visible_column,
		to_line_number = to_line_number,
		to_visual_column = to_visible_column,
	}
}

column_selection_column_select_left :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	prev: Column_Select_Data,
	allocator := context.allocator,
) -> Column_Select_Result {
	to := prev.to_view_visual_column
	if to > 0 do to -= 1
	return column_selection_column_select(
		config,
		model,
		prev.from_view_line_number,
		prev.from_view_visual_column,
		prev.to_view_line_number,
		to,
		allocator,
	)
}

column_selection_column_select_right :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	prev: Column_Select_Data,
	allocator := context.allocator,
) -> Column_Select_Result {
	max_visual_column := 0
	first := min(prev.from_view_line_number, prev.to_view_line_number)
	last := max(prev.from_view_line_number, prev.to_view_line_number)
	for line_number in first ..= last {
		end := Position{line_number, model.get_line_max_column(model.data, line_number)}
		max_visual_column = max(max_visual_column, cursor_configuration_visible_column_from_column(config, model, end))
	}
	to := prev.to_view_visual_column
	if to < max_visual_column do to += 1
	return column_selection_column_select(
		config,
		model,
		prev.from_view_line_number,
		prev.from_view_visual_column,
		prev.to_view_line_number,
		to,
		allocator,
	)
}

column_selection_column_select_up :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	prev: Column_Select_Data,
	is_paged: bool,
	allocator := context.allocator,
) -> Column_Select_Result {
	to_line := max(1, prev.to_view_line_number - (is_paged ? config.page_size : 1))
	return column_selection_column_select(
		config,
		model,
		prev.from_view_line_number,
		prev.from_view_visual_column,
		to_line,
		prev.to_view_visual_column,
		allocator,
	)
}

column_selection_column_select_down :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	prev: Column_Select_Data,
	is_paged: bool,
	allocator := context.allocator,
) -> Column_Select_Result {
	to_line := min(model.get_line_count(model.data), prev.to_view_line_number + (is_paged ? config.page_size : 1))
	return column_selection_column_select(
		config,
		model,
		prev.from_view_line_number,
		prev.from_view_visual_column,
		to_line,
		prev.to_view_visual_column,
		allocator,
	)
}
