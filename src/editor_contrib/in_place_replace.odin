// Ported from vscode/src/vs/editor/contrib/inPlaceReplace/browser/inPlaceReplace.ts, inPlaceReplaceCommand.ts (MIT)
//
// The next value is computed at once instead of in a worker, so there is no request to cancel and no state to validate.
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

IN_PLACE_REPLACE_CONTROLLER_ID :: "editor.contrib.inPlaceReplaceController"

@(private = "file")
Controller :: struct {
	editor:            ^eb.Code_Editor,
	decorations:       eb.Editor_Decorations_Collection,
	decoration_remover: base.Timeout_Timer,
}

@(private = "file")
decoration: ^ec.Model_Decoration_Options

@(private = "file")
Replace_Command :: struct {
	edit_range:         ec.Range,
	original_selection: ec.Selection,
	text:               string16, // borrowed: the command only lives for the call
}

@(private = "file")
command_create :: proc(c: ^Replace_Command) -> ec.I_Command {
	return {
		data = c,
		get_edit_operations = proc(data: rawptr, _: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
			c := cast(^Replace_Command)data
			builder.add_tracked_edit_operation(builder.data, c.edit_range, c.text, false)
		},
		compute_cursor_state = proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
			c := cast(^Replace_Command)data
			src := helper.get_inverse_edit_operations(helper.data)[0].range
			if !ec.range_is_empty(c.original_selection.range) {
				// Preserve selection and extends to typed text
				return ec.selection_create(src.end_line_number, src.end_column - len(c.text), src.end_line_number, src.end_column)
			}
			column := min(c.original_selection.position_column, src.end_column)
			return ec.selection_create(src.end_line_number, column, src.end_line_number, column)
		},
	}
}

@(private = "file")
run :: proc(c: ^Controller, source: string, up: bool) {
	model := eb.code_editor_get_model(c.editor)
	selection, has_selection := eb.code_editor_get_selection(c.editor).?
	if model == nil || !has_selection do return
	if selection.start_line_number != selection.end_line_number do return // Can't accept multiline selection
	if !ec.editor_worker_can_compute(model) do return

	configuration := ec.language_configuration_service_get_language_configuration(model.language_configuration, ec.text_model_get_language_id(model))
	result, ok := ec.editor_worker_navigate_value_set(model, selection.range, up, ec.resolved_language_configuration_get_word_definition(configuration))
	if !ok do return
	defer base.text_delete_utf16(result.value)
	if len(result.value) == 0 do return

	// highlight
	highlight_range := result.range
	highlight_range.end_column = highlight_range.start_column + len(result.value)
	if diff := len(result.value) - (selection.end_column - selection.start_column); diff > 1 {
		selection = ec.selection_create(selection.start_line_number, selection.start_column, selection.end_line_number, selection.end_column + diff - 1)
	}

	// Insert new text
	command := Replace_Command{result.range, selection, result.value}
	eb.code_editor_push_undo_stop(c.editor)
	eb.code_editor_execute_command(c.editor, source, command_create(&command))
	eb.code_editor_push_undo_stop(c.editor)

	// add decoration
	eb.editor_decorations_collection_set(&c.decorations, {{highlight_range, decoration}})

	// remove decoration after delay
	base.timeout_timer_cancel_and_set(&c.decoration_remover, c, proc(data: rawptr) {
		eb.editor_decorations_collection_clear(&(cast(^Controller)data).decorations)
	}, 350)
}

register_in_place_replace :: proc() {
	decoration = ec.model_decoration_options_register({description = "in-place-replace", class_name = "valueSetReplacement"})

	eb.register_editor_contribution(IN_PLACE_REPLACE_CONTROLLER_ID, proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
		c := new(Controller, runtime.heap_allocator())
		c.editor = editor
		c.decorations.editor = editor
		return {data = c, dispose = proc(data: rawptr) {
			c := cast(^Controller)data
			base.timeout_timer_destroy(&c.decoration_remover)
			eb.editor_decorations_collection_clear(&c.decorations)
			eb.code_editor_decorations_collection_destroy(&c.decorations)
			free(c, runtime.heap_allocator())
		}}
	}, .Lazy)

	register :: proc(id, label: string, key: base.Key_Code, run_action: eb.Editor_Command_Runner) {
		eb.register_editor_action({
			id           = id,
			label        = label,
			precondition = ec.editor_context_writable(),
			kb_opts      = {{
				primary = base.KEY_MOD_CTRL_CMD | base.KEY_MOD_SHIFT | u32(key),
				kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS),
				weight  = int(platform.Keybinding_Weight.Editor_Contrib),
			}},
		}, nil, run_action)
	}
	register("editor.action.inPlaceReplace.up", "Replace with Previous Value", .Comma, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := cast(^Controller)eb.code_editor_get_contribution(editor, IN_PLACE_REPLACE_CONTROLLER_ID); c != nil do run(c, "editor.action.inPlaceReplace.up", false)
		return nil
	})
	register("editor.action.inPlaceReplace.down", "Replace with Next Value", .Period, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := cast(^Controller)eb.code_editor_get_contribution(editor, IN_PLACE_REPLACE_CONTROLLER_ID); c != nil do run(c, "editor.action.inPlaceReplace.down", true)
		return nil
	})
}
