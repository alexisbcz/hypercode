// Ported from vscode/src/vs/editor/common/commands/columnSelectionPasteCommand.ts (MIT)
package editor_common

import "base:runtime"
import "hc:base"

@(private = "file")
Column_Paste_Command :: struct {
	selection: Selection,
	text:      []string16, // owned
	tab_size:  int,
	overtype:  bool,
	allocator: runtime.Allocator,
}

// Pastes the lines of `text` as a block. Copies the text.
column_selection_paste_command_create :: proc(selection: Selection, text: []string16, tab_size: int, overtype: bool) -> I_Command {
	command := new(Column_Paste_Command)
	command^ = {selection, make([]string16, len(text)), tab_size, overtype, context.allocator}
	for line, i in text do command.text[i] = base.text_clone(line)
	return {
		data = command,
		get_edit_operations = get_edit_operations,
		compute_cursor_state = proc(data: rawptr, model: ^Text_Model, helper: Cursor_State_Computer_Data) -> Selection {
			c := (^Column_Paste_Command)(data)
			operations := helper.get_inverse_edit_operations(helper.data)
			if len(operations) == 0 do return c.selection
			return selection_from_positions(range_get_end_position(operations[len(operations) - 1].range))
		},
		destroy = proc(data: rawptr) {
			c := (^Column_Paste_Command)(data)
			for line in c.text do base.text_delete_utf16(line, c.allocator)
			delete(c.text, c.allocator)
			free(c, c.allocator)
		},
	}
}

@(private = "file")
spaces :: proc(count: int) -> string16 {
	units := make([]u16, max(0, count), context.temp_allocator)
	for &unit in units do unit = ' '
	return string16(units)
}

@(private = "file")
get_edit_operations :: proc(data: rawptr, model: ^Text_Model, builder: Edit_Operation_Builder) {
	c := (^Column_Paste_Command)(data)
	line := text_model_get_line_content(model, c.selection.start_line_number)
	visible_column := cursor_columns_visible_column_from_column(line, c.selection.start_column, c.tab_size)
	text := pad_text_to_block_width(c, visible_column)
	line_count := text_model_get_line_count(model)

	for block_line, i in text {
		line_number := c.selection.end_line_number + i
		if line_number > line_count {
			end := Position{line_count, text_model_get_line_max_column(model, line_count)}
			separator := concat("\n", spaces(visible_column))
			rest := base.text_join_utf16(text[i:], separator, context.temp_allocator)
			appended := concat(separator, rest)
			builder.add_tracked_edit_operation(builder.data, range_from_positions(end), appended, false)
			break
		}

		range := c.selection.range
		line_text := block_line
		if i > 0 {
			line_content := text_model_get_line_content(model, line_number)
			column := cursor_columns_column_from_visible_column(line_content, visible_column, c.tab_size)
			range = {line_number, column, line_number, column}
			if column == len(line_content) + 1 {
				end_visible_column := cursor_columns_visible_column_from_column(line_content, column, c.tab_size)
				padding := spaces(visible_column - end_visible_column)
				line_text = concat(padding, line_text)
			}
		}
		if c.overtype do add_overtype_edit_operation(model, builder, range, line_text)
		else do builder.add_tracked_edit_operation(builder.data, range, line_text, false)
	}
}

// Scratch memory.
@(private = "file")
pad_text_to_block_width :: proc(c: ^Column_Paste_Command, visible_column: int) -> []string16 {
	prefix := spaces(visible_column)
	end_visible_columns := make([]int, len(c.text), context.temp_allocator)
	block_end := visible_column
	for text, i in c.text {
		prefixed := concat(prefix, text)
		end_visible_columns[i] = cursor_columns_visible_column_from_column(prefixed, len(prefixed) + 1, c.tab_size)
		block_end = max(block_end, end_visible_columns[i])
	}
	result := make([]string16, len(c.text), context.temp_allocator)
	for text, i in c.text {
		result[i] = concat(text, spaces(block_end - end_visible_columns[i]))
	}
	return result
}

@(private = "file")
concat :: proc(parts: ..string16) -> string16 {
	return base.text_join(parts, "", context.temp_allocator)
}
