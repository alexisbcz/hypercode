// Ported from vscode/src/vs/editor/common/commands/replaceCommand.ts (MIT)
package editor_common

import "base:runtime"
import "hc:base"

@(private = "file")
Kind :: enum u8 {
	End, // ReplaceCommand
	Overtype, // ReplaceOvertypeCommand
	Selects_Text, // ReplaceCommandThatSelectsText
	Start, // ReplaceCommandWithoutChangingPosition
	Offset, // ReplaceCommandWithOffsetCursorState
	Overtype_On_Composition_End, // ReplaceOvertypeCommandOnCompositionEnd
	Preserves_Selection, // ReplaceCommandThatPreservesSelection
}

@(private = "file")
Replace_Command :: struct {
	kind:                    Kind,
	force_move_markers:      bool,
	range:                   Range,
	text:                    string16, // owned
	line_number_delta:       int,
	column_delta:            int,
	initial_selection:       Selection,
	selection_id:            string, // borrowed from the builder
	allocator:               runtime.Allocator,
}

@(private = "file")
create :: proc(c: Replace_Command, inserts_auto_whitespace: bool) -> I_Command {
	command := new(Replace_Command)
	command^ = c
	command.text = base.text_clone(c.text)
	command.allocator = context.allocator
	return {
		data = command,
		inserts_auto_whitespace = inserts_auto_whitespace,
		get_edit_operations = get_edit_operations,
		compute_cursor_state = compute_cursor_state,
		destroy = proc(data: rawptr) {
			c := (^Replace_Command)(data)
			base.text_delete_utf16(c.text, c.allocator)
			free(c, c.allocator)
		},
	}
}

// Replaces the range and puts the cursor after the text. All these commands copy the text.
replace_command_create :: proc(range: Range, text: string16, inserts_auto_whitespace := false) -> I_Command {
	return create({kind = .End, range = range, text = text}, inserts_auto_whitespace)
}

// Also replaces as many characters after the range as are typed, but never the end of the line.
replace_overtype_command_create :: proc(range: Range, text: string16, inserts_auto_whitespace := false) -> I_Command {
	return create({kind = .Overtype, range = range, text = text}, inserts_auto_whitespace)
}

replace_command_that_selects_text_create :: proc(range: Range, text: string16) -> I_Command {
	return create({kind = .Selects_Text, range = range, text = text}, false)
}

// Puts the cursor before the text.
replace_command_without_changing_position_create :: proc(range: Range, text: string16, inserts_auto_whitespace := false) -> I_Command {
	return create({kind = .Start, range = range, text = text}, inserts_auto_whitespace)
}

// The deltas are relative to the end of the text.
replace_command_with_offset_cursor_state_create :: proc(
	range: Range,
	text: string16,
	line_number_delta_offset, column_delta_offset: int,
	inserts_auto_whitespace := false,
) -> I_Command {
	return create(
		{
			kind = .Offset,
			range = range,
			text = text,
			line_number_delta = line_number_delta_offset,
			column_delta = column_delta_offset,
		},
		inserts_auto_whitespace,
	)
}

// Deletes what the text composed in `range` typed over.
replace_overtype_command_on_composition_end_create :: proc(range: Range) -> I_Command {
	return create({kind = .Overtype_On_Composition_End, range = range}, false)
}

replace_command_that_preserves_selection_create :: proc(
	edit_range: Range,
	text: string16,
	initial_selection: Selection,
	force_move_markers := false,
) -> I_Command {
	return create(
		{
			kind = .Preserves_Selection,
			range = edit_range,
			text = text,
			initial_selection = initial_selection,
			force_move_markers = force_move_markers,
		},
		false,
	)
}

// The edit of replace_overtype_command_create.
add_overtype_edit_operation :: proc(model: ^Text_Model, builder: Edit_Operation_Builder, range: Range, text: string16) {
	start, end := range_get_start_position(range), range_get_end_position(range)
	offset_delta := len(text) + (range_is_empty(range) ? 0 : -1)
	end = overtype_end(model, end, offset_delta)
	builder.add_tracked_edit_operation(builder.data, range_from_positions(start, end), text, false)
}

@(private = "file")
overtype_end :: proc(model: ^Text_Model, end: Position, offset: int) -> Position {
	result := add_positive_offset_to_model_position(model, end, offset)
	if result.line_number > end.line_number do return {end.line_number, text_model_get_line_max_column(model, end.line_number)}
	return result
}

@(private = "file")
get_edit_operations :: proc(data: rawptr, model: ^Text_Model, builder: Edit_Operation_Builder) {
	c := (^Replace_Command)(data)
	switch c.kind {
	case .End, .Selects_Text, .Start, .Offset:
		builder.add_tracked_edit_operation(builder.data, c.range, c.text, false)
	case .Overtype:
		add_overtype_edit_operation(model, builder, c.range, c.text)
	case .Overtype_On_Composition_End:
		length := text_model_get_value_length_in_range(model, c.range)
		end := range_get_end_position(c.range)
		range := range_from_positions(end, overtype_end(model, end, length))
		builder.add_tracked_edit_operation(builder.data, range, "", false)
	case .Preserves_Selection:
		builder.add_tracked_edit_operation(builder.data, c.range, c.text, c.force_move_markers)
		c.selection_id = builder.track_selection(builder.data, c.initial_selection, nil)
	}
}

@(private = "file")
compute_cursor_state :: proc(data: rawptr, model: ^Text_Model, helper: Cursor_State_Computer_Data) -> Selection {
	c := (^Replace_Command)(data)
	if c.kind == .Preserves_Selection do return helper.get_tracked_selection(helper.data, c.selection_id)

	inverse := helper.get_inverse_edit_operations(helper.data)
	// Nothing was replaced by nothing; upstream fails then
	if len(inverse) == 0 do return selection_from_positions(range_get_end_position(c.range))
	range := inverse[0].range
	#partial switch c.kind {
	case .Selects_Text:
		return selection_from_range(range, .LTR)
	case .Start:
		return selection_from_positions(range_get_start_position(range))
	case .Offset:
		end := range_get_end_position(range)
		return selection_from_positions(position_delta(end, c.line_number_delta, c.column_delta))
	}
	return selection_from_positions(range_get_end_position(range))
}

@(private = "file")
add_positive_offset_to_model_position :: proc(model: ^Text_Model, position: Position, offset: int) -> Position {
	assert(offset >= 0, "Unexpected negative delta")
	line_count := text_model_get_line_count(model)
	remaining := offset
	for line_number in position.line_number ..= line_count {
		max_column := text_model_get_line_max_column(model, line_number)
		start := line_number == position.line_number ? position.column : 0
		if remaining + start <= max_column do return {line_number, start + remaining}
		remaining += start - max_column
	}
	return {line_count, text_model_get_line_max_column(model, line_count)}
}
