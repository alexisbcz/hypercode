// Ported from vscode/src/vs/editor/common/cursor/cursorDeleteOperations.ts (MIT)
package editor_common

import "core:slice"
import "hc:base"

// All commands and slices of commands belong to the caller; a zero command does nothing.

delete_operations_delete_right :: proc(
	prev_edit_operation_type: Edit_Operation_Type,
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	selections: []Selection,
) -> (
	should_push_stack_element_before: bool,
	commands: []I_Command,
) {
	should_push_stack_element_before = prev_edit_operation_type != .Deleting_Right
	commands = make([]I_Command, len(selections))
	for selection, i in selections {
		range := get_delete_right_range(selection, model, config)
		if range_is_empty(range) do continue // Probably at end of file => ignore
		if range.start_line_number != range.end_line_number do should_push_stack_element_before = true
		commands[i] = replace_command_create(range, "")
	}
	return
}

@(private = "file")
get_delete_right_range :: proc(selection: Selection, model: Cursor_Simple_Model, config: ^Cursor_Configuration) -> Range {
	if !range_is_empty(selection) do return selection
	position := selection_get_position(selection)
	right := move_operations_right(config, model, position)
	if config.trim_whitespace_on_delete && right.line_number != position.line_number {
		// Smart line join (deleting leading whitespace) is on (and) Delete is happening at the end of a line
		current_line_has_content := model.get_line_first_non_whitespace_column(model.data, position.line_number) > 0
		first_column := model.get_line_first_non_whitespace_column(model.data, right.line_number)
		// The next line has content
		if current_line_has_content && first_column > 0 do right.column = first_column
	}
	return range_create(right.line_number, right.column, position.line_number, position.column)
}

@(private = "file")
char_at :: proc(s: string16, index: int) -> string16 {
	return index >= 0 && index < len(s) ? s[index:index + 1] : ""
}

// `auto_closing_pairs_open` can be Auto_Closing_Pairs.auto_closing_pairs_open_by_start or _by_end.
delete_operations_is_auto_closing_pair_delete :: proc(
	auto_closing_delete: Editor_Auto_Closing_Edit_Strategy,
	auto_closing_brackets, auto_closing_quotes: Editor_Auto_Closing_Strategy,
	auto_closing_pairs_open: map[string16][dynamic]^Standard_Auto_Closing_Pair_Conditional,
	model: Cursor_Simple_Model,
	selections: []Selection,
	auto_closed_characters: []Range,
) -> bool {
	if auto_closing_brackets == .Never && auto_closing_quotes == .Never do return false
	if auto_closing_delete == .Never do return false

	for selection in selections {
		if !range_is_empty(selection) do return false
		position := selection_get_position(selection)
		line_text := model.get_line_content(model.data, position.line_number, context.temp_allocator)
		if position.column < 2 || position.column >= len(line_text) + 1 do return false

		character := char_at(line_text, position.column - 2)
		candidates := auto_closing_pairs_open[character] or_return
		if (is_quote(character) ? auto_closing_quotes : auto_closing_brackets) == .Never do return false

		after_character := char_at(line_text, position.column - 1)
		found_pair := false
		for candidate in candidates {
			if candidate.open == character && candidate.close == after_character do found_pair = true
		}
		if !found_pair do return false

		// Must delete the pair only if it was automatically inserted by the editor
		if auto_closing_delete == .Auto {
			found := false
			for closed in auto_closed_characters {
				if position == range_get_start_position(closed) {
					found = true
					break
				}
			}
			if !found do return false
		}
	}
	return true
}

delete_operations_delete_left :: proc(
	prev_edit_operation_type: Edit_Operation_Type,
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	selections: []Selection,
	auto_closed_characters: []Range,
) -> (
	should_push_stack_element_before: bool,
	commands: []I_Command,
) {
	commands = make([]I_Command, len(selections))
	if delete_operations_is_auto_closing_pair_delete(
		config.auto_closing_delete,
		config.auto_closing_brackets,
		config.auto_closing_quotes,
		config.auto_closing_pairs.auto_closing_pairs_open_by_end,
		model,
		selections,
		auto_closed_characters,
	) {
		for selection, i in selections {
			p := selection_get_position(selection)
			commands[i] = replace_command_create({p.line_number, p.column - 1, p.line_number, p.column + 1}, "")
		}
		return true, commands
	}

	should_push_stack_element_before = prev_edit_operation_type != .Deleting_Left
	for selection, i in selections {
		range := get_delete_left_range(selection, model, config)
		// Ignore empty delete ranges, as they have no effect. They happen if the cursor is at the beginning of the file.
		if range_is_empty(range) do continue
		if range.start_line_number != range.end_line_number do should_push_stack_element_before = true
		commands[i] = replace_command_create(range, "")
	}
	return
}

@(private = "file")
get_delete_left_range :: proc(selection: Selection, model: Cursor_Simple_Model, config: ^Cursor_Configuration) -> Range {
	if !range_is_empty(selection) do return selection
	position := selection_get_position(selection)

	if position.column == 1 {
		if position.line_number == 1 do return range_from_positions(position)
		line := position.line_number - 1
		return range_from_positions({line, model.get_line_max_column(model.data, line)}, position)
	}

	line_content := model.get_line_content(model.data, position.line_number, context.temp_allocator)
	// Unindent when using tab stops and cursor is within indentation
	if config.use_tab_stops {
		first_index := base.first_non_whitespace_index(line_content)
		last_indentation_column := (first_index == -1 ? len(line_content) : first_index) + 1
		if position.column <= last_indentation_column {
			from := cursor_configuration_visible_column_from_column(config, model, position)
			to := cursor_columns_prev_indent_tab_stop(from, config.indent_size)
			to_column := cursor_configuration_column_from_visible_column(config, model, position.line_number, to)
			return range_create(position.line_number, to_column, position.line_number, position.column)
		}
	}
	offset := base.get_left_delete_offset(position.column - 1, line_content)
	return range_from_positions({position.line_number, offset + 1}, position)
}

delete_operations_cut :: proc(config: ^Cursor_Configuration, model: Cursor_Simple_Model, selections: []Selection) -> Edit_Operation_Result {
	commands := make([]I_Command, len(selections))
	sorted := slice.clone(selections, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: Selection) -> bool {
		return position_compare(range_get_start_position(a), range_get_start_position(b)) < 0
	})
	last_cut_end_line_number := 0
	for selection, i in sorted {
		if !range_is_empty(selection) {
			commands[i] = replace_command_create(selection, "")
			continue
		}
		if !config.empty_selection_clipboard do continue // Cannot cut empty selection

		// This is a full line cut
		line_number := selection.position_line_number
		range: Range
		if line_number < model.get_line_count(model.data) {
			// Cutting a line in the middle of the model
			range = {line_number, 1, line_number + 1, 1}
		} else {
			// Cutting the single line that the model contains
			range = {line_number, 1, line_number, model.get_line_max_column(model.data, line_number)}
			if line_number > 1 && last_cut_end_line_number != line_number {
				// Cutting the last line & there are more than 1 lines in the model & a previous cut operation does not touch the
				// current cut operation
				range.start_line_number = line_number - 1
				range.start_column = model.get_line_max_column(model.data, line_number - 1)
			}
		}
		last_cut_end_line_number = range.end_line_number
		if !range_is_empty(range) do commands[i] = replace_command_create(range, "")
	}
	return {
		type = .Other,
		commands = commands,
		should_push_stack_element_before = true,
		should_push_stack_element_after = true,
	}
}
