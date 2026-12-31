// Ported from vscode/src/vs/editor/contrib/format/browser/formattingEdit.ts (MIT)
package editor_contrib

import eb "hc:editor_browser"
import ec "hc:editor_common"

// An edit without a range only changes the line endings.
@(private)
formatting_edit_has_range :: proc(edit: ec.Languages_Text_Edit) -> bool {return edit.range.start_line_number > 0}

@(private = "file")
is_full_model_replace_edit :: proc(editor: ^eb.Code_Editor, edit: ec.Languages_Text_Edit) -> bool {
	model := eb.code_editor_get_model(editor)
	return model != nil && ec.text_model_get_full_model_range(model) == ec.text_model_validate_range(model, edit.range)
}

// Applies edits so that the cursor stays where it is on the screen.
formatting_edit_execute :: proc(editor: ^eb.Code_Editor, all_edits: []ec.Languages_Text_Edit, add_undo_stops: bool) {
	if add_undo_stops do eb.code_editor_push_undo_stop(editor)
	scroll_state := eb.stable_editor_scroll_state_capture(editor)

	new_eol: Maybe(ec.End_Of_Line_Sequence)
	edits := make([dynamic]ec.Languages_Text_Edit, 0, len(all_edits), context.temp_allocator)
	for edit in all_edits {
		if edit.eol != nil do new_eol = edit.eol
		if formatting_edit_has_range(edit) do append(&edits, edit)
	}
	if eol, ok := new_eol.?; ok {
		if model := eb.code_editor_get_model(editor); model != nil do ec.text_model_push_eol(model, eol)
	}

	// For the whole text we use replace semantics and hope that markers stay put...
	replace := len(edits) == 1 && is_full_model_replace_edit(editor, edits[0])
	operations := make([]ec.Identified_Single_Edit_Operation, len(edits), context.temp_allocator)
	for edit, i in edits {
		range := ec.range_lift(edit.range)
		operations[i].operation = ec.edit_operation_replace(range, edit.text) if replace else ec.edit_operation_replace_move(range, edit.text)
	}
	eb.code_editor_execute_edits(editor, "formatEditsCommand", operations)
	if add_undo_stops do eb.code_editor_push_undo_stop(editor)
	eb.stable_editor_scroll_state_restore_relative_vertical_position_of_cursor(scroll_state, editor)
}
