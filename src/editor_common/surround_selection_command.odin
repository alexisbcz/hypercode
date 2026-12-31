// Ported from vscode/src/vs/editor/common/commands/surroundSelectionCommand.ts (MIT)
package editor_common

import "base:runtime"
import "hc:base"

@(private = "file")
Surround_Command :: struct {
	range:                 Selection,
	char_before_selection: string16, // owned, like the next
	char_after_selection:  string16,
	end_id:                string, // tracks the end of the selection if there is no text to insert there
	allocator:             runtime.Allocator,
}

@(private = "file")
destroy :: proc(data: rawptr) {
	c := (^Surround_Command)(data)
	base.text_delete_utf16(c.char_before_selection, c.allocator)
	base.text_delete_utf16(c.char_after_selection, c.allocator)
	free(c, c.allocator)
}

@(private = "file")
create :: proc(range: Selection, before, after: string16) -> ^Surround_Command {
	c := new(Surround_Command)
	c^ = {range, base.text_clone(before), base.text_clone(after), "", context.allocator}
	return c
}

// Copies the texts.
surround_selection_command_create :: proc(range: Selection, char_before_selection, char_after_selection: string16) -> I_Command {
	return {
		data = create(range, char_before_selection, char_after_selection),
		get_edit_operations = proc(data: rawptr, model: ^Text_Model, builder: Edit_Operation_Builder) {
			c := (^Surround_Command)(data)
			start := range_from_positions(range_get_start_position(c.range))
			end := range_from_positions(range_get_end_position(c.range))
			builder.add_tracked_edit_operation(builder.data, start, c.char_before_selection, false)
			if len(c.char_after_selection) > 0 {
				builder.add_tracked_edit_operation(builder.data, end, c.char_after_selection, false)
			} else {
				// The builder ignores empty edits
				c.end_id = builder.track_selection(builder.data, selection_from_range(end, .LTR), false)
			}
		},
		compute_cursor_state = proc(data: rawptr, model: ^Text_Model, helper: Cursor_State_Computer_Data) -> Selection {
			c := (^Surround_Command)(data)
			inverse := helper.get_inverse_edit_operations(helper.data)
			start := range_get_end_position(inverse[0].range)
			end: Position
			if len(c.char_after_selection) > 0 {
				end = range_get_end_position(inverse[1].range)
				end.column -= len(c.char_after_selection)
			} else {
				end = range_get_end_position(helper.get_tracked_selection(helper.data, c.end_id))
			}
			return selection_from_positions(start, end)
		},
		destroy = destroy,
	}
}

// A surround selection command that runs after composition finished. Copies the texts.
composition_surround_selection_command_create :: proc(position: Position, text, char_after: string16) -> I_Command {
	return {
		data = create(selection_from_positions(position), text, char_after),
		get_edit_operations = proc(data: rawptr, model: ^Text_Model, builder: Edit_Operation_Builder) {
			c := (^Surround_Command)(data)
			text := concat(c.char_before_selection, c.char_after_selection)
			builder.add_tracked_edit_operation(builder.data, c.range, text, false)
		},
		compute_cursor_state = proc(data: rawptr, model: ^Text_Model, helper: Cursor_State_Computer_Data) -> Selection {
			c := (^Surround_Command)(data)
			range := helper.get_inverse_edit_operations(helper.data)[0].range
			return selection_create(
				range.end_line_number,
				range.start_column,
				range.end_line_number,
				range.end_column - len(c.char_after_selection),
			)
		},
		destroy = destroy,
	}
}

@(private = "file")
concat :: proc(parts: ..string16) -> string16 {
	return base.text_join(parts, "", context.temp_allocator)
}
