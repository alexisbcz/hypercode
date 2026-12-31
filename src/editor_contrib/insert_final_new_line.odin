// Ported from vscode/src/vs/editor/contrib/insertFinalNewLine/browser/{insertFinalNewLine,insertFinalNewLineCommand}.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

INSERT_FINAL_NEW_LINE_ACTION_ID :: "editor.action.insertFinalNewLine"

@(private = "file")
Insert_Final_New_Line_Command :: struct {
	selection:    ec.Selection,
	selection_id: string,
}

insert_final_new_line_command_create :: proc(selection: ec.Selection) -> ec.I_Command {
	return {
		data                 = new_clone(Insert_Final_New_Line_Command{selection = selection}, editing_heap()),
		get_edit_operations  = proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
			c := cast(^Insert_Final_New_Line_Command)data
			op := insert_final_new_line(model)
			builder.add_edit_operation(builder.data, op.range, op.text, false)
			c.selection_id = builder.track_selection(builder.data, c.selection, nil)
		},
		compute_cursor_state = proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
			return helper.get_tracked_selection(helper.data, (cast(^Insert_Final_New_Line_Command)data).selection_id)
		},
		destroy              = proc(data: rawptr) {free(data, editing_heap())},
	}
}

// The edit that adds a line break to the end of the document. As upstream, also when the last line is empty. The text is static.
insert_final_new_line :: proc(model: ^ec.Text_Model) -> ec.Single_Edit_Operation {
	line_count := ec.text_model_get_line_count(model)
	return ec.edit_operation_insert({line_count, ec.text_model_get_line_max_column(model, line_count)}, ec.text_model_get_eol(model))
}

register_insert_final_new_line :: proc() {
	eb.register_editor_action({
		id           = INSERT_FINAL_NEW_LINE_ACTION_ID,
		label        = "Insert Final New Line",
		precondition = ec.editor_context_writable(),
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		selection, ok := eb.code_editor_get_selection(editor).?
		if !ok do return nil
		editing_execute_commands(editor, INSERT_FINAL_NEW_LINE_ACTION_ID, {insert_final_new_line_command_create(selection)})
		return nil
	})
}
