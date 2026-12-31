// Ported from vscode/src/vs/editor/contrib/caretOperations/browser/{caretOperations,moveCaretCommand,transpose}.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Move_Caret_Command :: struct {
	selection:      ec.Selection,
	is_moving_left: bool,
}

move_caret_command_create :: proc(selection: ec.Selection, is_moving_left: bool) -> ec.I_Command {
	return {
		data                 = new_clone(Move_Caret_Command{selection, is_moving_left}, editing_heap()),
		get_edit_operations  = proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
			c := cast(^Move_Caret_Command)data
			s := c.selection
			if s.start_line_number != s.end_line_number || ec.range_is_empty(s) do return
			line := s.start_line_number
			if c.is_moving_left && s.start_column == 1 do return
			if !c.is_moving_left && s.end_column == ec.text_model_get_line_max_column(model, line) do return
			if c.is_moving_left {
				range_before := ec.Range{line, s.start_column - 1, line, s.start_column}
				char_before := ec.text_model_get_value_in_range(model, range_before, allocator = context.temp_allocator)
				builder.add_edit_operation(builder.data, range_before, "", false)
				builder.add_edit_operation(builder.data, {line, s.end_column, line, s.end_column}, char_before, false)
			} else {
				range_after := ec.Range{line, s.end_column, line, s.end_column + 1}
				char_after := ec.text_model_get_value_in_range(model, range_after, allocator = context.temp_allocator)
				builder.add_edit_operation(builder.data, range_after, "", false)
				builder.add_edit_operation(builder.data, {line, s.start_column, line, s.start_column}, char_after, false)
			}
		},
		compute_cursor_state = proc(data: rawptr, _: ^ec.Text_Model, _: ec.Cursor_State_Computer_Data) -> ec.Selection {
			c := cast(^Move_Caret_Command)data
			delta := -1 if c.is_moving_left else 1
			s := c.selection
			return ec.selection_create(s.start_line_number, s.start_column + delta, s.end_line_number, s.end_column + delta)
		},
		destroy              = proc(data: rawptr) {free(data, editing_heap())},
	}
}

@(private = "file")
Move_Caret_Action :: struct {
	id:   string,
	left: bool,
}
@(private = "file")
move_caret_actions := [2]Move_Caret_Action{
	{"editor.action.moveCarretLeftAction", true},
	{"editor.action.moveCarretRightAction", false},
}

@(private = "file")
run_move_caret :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	action := cast(^Move_Caret_Action)data
	if !eb.code_editor_has_model(editor) do return nil
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	commands := make([]ec.I_Command, len(selections), context.temp_allocator)
	for s, i in selections do commands[i] = move_caret_command_create(s, action.left)
	editing_execute_commands(editor, action.id, commands)
	return nil
}

@(private = "file")
run_transpose_letters :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	simple := ec.text_model_as_cursor_simple_model(model)
	commands := make([dynamic]ec.I_Command, context.temp_allocator)
	for selection in eb.code_editor_get_selections(editor, context.temp_allocator) {
		if !ec.range_is_empty(selection) do continue
		line, column := selection.start_line_number, selection.start_column
		last_column := ec.text_model_get_line_max_column(model, line)
		// at beginning of file, nothing to do
		if line == 1 && (column == 1 || (column == 2 && last_column == 2)) do continue
		// handle special case: when at end of line, transpose left two chars
		// otherwise, transpose left and right chars
		position := ec.selection_get_position(selection)
		end := position if column == last_column else ec.move_operations_right_position(simple, position.line_number, position.column)
		middle := ec.move_operations_left_position(simple, end)
		begin := ec.move_operations_left_position(simple, middle)
		left_char := ec.text_model_get_value_in_range(model, ec.range_from_positions(begin, middle), allocator = context.temp_allocator)
		right_char := ec.text_model_get_value_in_range(model, ec.range_from_positions(middle, end), allocator = context.temp_allocator)
		text := base.text_concat_utf16(context.temp_allocator, right_char, left_char)
		append(&commands, ec.replace_command_create(ec.range_from_positions(begin, end), text))
	}
	if len(commands) > 0 do editing_execute_commands(editor, "editor.action.transposeLetters", commands[:])
	return nil
}

register_caret_operations :: proc() {
	eb.register_editor_action(
		{id = move_caret_actions[0].id, label = "Move Selected Text Left", precondition = ec.editor_context_writable()},
		&move_caret_actions[0],
		run_move_caret,
	)
	eb.register_editor_action(
		{id = move_caret_actions[1].id, label = "Move Selected Text Right", precondition = ec.editor_context_writable()},
		&move_caret_actions[1],
		run_move_caret,
	)
	eb.register_editor_action({
		id           = "editor.action.transposeLetters",
		label        = "Transpose Letters",
		precondition = ec.editor_context_writable(),
		kb_opts      = {{
			kb_expr = editing_text_input_focus(),
			mac     = platform.Platform_Keys{primary = editing_key({.Win_Ctrl}, .Key_T)},
			weight  = EDITING_WEIGHT,
		}},
	}, nil, run_transpose_letters)
}
