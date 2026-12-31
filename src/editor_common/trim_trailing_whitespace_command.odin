// Ported from vscode/src/vs/editor/common/commands/trimTrailingWhitespaceCommand.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"
import "hc:base"

@(private = "file")
Trim_Command :: struct {
	selection:                    Selection,
	selection_id:                 string,
	cursors:                      []Position,
	trim_in_regexes_and_strings:  bool,
	allocator:                    runtime.Allocator,
}

// Copies the cursors.
trim_trailing_whitespace_command_create :: proc(selection: Selection, cursors: []Position, trim_in_regexes_and_strings: bool) -> I_Command {
	command := new(Trim_Command)
	command^ = {selection, "", slice.clone(cursors), trim_in_regexes_and_strings, context.allocator}
	return {
		data = command,
		get_edit_operations = proc(data: rawptr, model: ^Text_Model, builder: Edit_Operation_Builder) {
			c := (^Trim_Command)(data)
			operations := trim_trailing_whitespace(model, c.cursors, c.trim_in_regexes_and_strings, context.temp_allocator)
			for op in operations do builder.add_edit_operation(builder.data, op.range, op.text, false)
			c.selection_id = builder.track_selection(builder.data, c.selection, nil)
		},
		compute_cursor_state = proc(data: rawptr, model: ^Text_Model, helper: Cursor_State_Computer_Data) -> Selection {
			return helper.get_tracked_selection(helper.data, (^Trim_Command)(data).selection_id)
		},
		destroy = proc(data: rawptr) {
			c := (^Trim_Command)(data)
			delete(c.cursors, c.allocator)
			free(c, c.allocator)
		},
	}
}

// The edits that trim trailing whitespace on a model and ignore lines on which cursors are sitting. Owned by the caller.
trim_trailing_whitespace :: proc(
	model: ^Text_Model,
	cursors: []Position,
	trim_in_regexes_and_strings: bool,
	allocator := context.allocator,
) -> []Single_Edit_Operation {
	sorted := slice.clone(cursors, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: Position) -> bool {return position_compare(a, b) < 0})

	result := make([dynamic]Single_Edit_Operation, allocator)
	cursor_index := 0
	for line_number in 1 ..= text_model_get_line_count(model) {
		max_line_column := text_model_get_line_max_column(model, line_number)
		min_edit_column := 0
		// Only the last cursor on a line counts
		for cursor_index < len(sorted) && sorted[cursor_index].line_number <= line_number {
			if sorted[cursor_index].line_number == line_number do min_edit_column = sorted[cursor_index].column
			cursor_index += 1
		}
		// The cursor is at the end of the line => no edits for sure on this line
		if min_edit_column == max_line_column || max_line_column == 1 do continue

		// 0 means that the entire line is whitespace
		last_column := text_model_get_line_last_non_whitespace_column(model, line_number)
		from_column := last_column == 0 ? 1 : last_column
		if from_column == max_line_column do continue // There is no trailing whitespace

		if !trim_in_regexes_and_strings {
			// We don't want to force line tokenization, as that can be expensive, but we also don't want to trim trailing whitespace
			// in lines that are not tokenized yet, as that can be wrong and trim whitespace from lines that the user requested we
			// don't. So we bail out if the tokens are not accurate for this line.
			if !tokenization_text_model_part_has_accurate_tokens_for_line(model.tokenization, line_number) do continue
			tokens := tokenization_text_model_part_get_line_tokens(model.tokenization, line_number)
			index := line_tokens_find_token_index_at_offset(tokens, from_column)
			type := line_tokens_get_standard_token_type(tokens, index)
			if type == .String || type == .Reg_Ex do continue
		}

		append(&result, edit_operation_delete({line_number, max(min_edit_column, from_column), line_number, max_line_column}))
	}
	return result[:]
}
