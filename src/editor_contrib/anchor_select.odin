// Ported from vscode/src/vs/editor/contrib/anchorSelect/browser/{anchorSelect.ts,anchorSelect.css} (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
CSS :: `
.monaco-editor .selection-anchor {
	background-color: #007ACC;
	width: 2px !important;
}
`
@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-anchor-select", CSS)}

SELECTION_ANCHOR_SET := platform.Raw_Context_Key{key = "selectionAnchorSet", default_value = false}
SELECTION_ANCHOR_CONTROLLER_ID :: "editor.contrib.selectionAnchorController"

Selection_Anchor_Controller :: struct {
	editor:                ^eb.Code_Editor,
	decoration_id:         string, // borrowed from the model; "" = none
	context_key:           platform.Context_Key,
	model_change_listener: base.Disposable,
}

@(private = "file")
hover_message := [1]base.Markdown_String{{value = "Selection Anchor"}}
@(private = "file")
decoration_options: ^ec.Model_Decoration_Options

selection_anchor_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Selection_Anchor_Controller {
	return cast(^Selection_Anchor_Controller)eb.code_editor_get_contribution(editor, SELECTION_ANCHOR_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Selection_Anchor_Controller, editing_heap())
	c.editor = editor
	c.context_key = platform.raw_context_key_bind_to(SELECTION_ANCHOR_SET, editor.context_key_service)
	c.model_change_listener = base.subscribe(&editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		c := cast(^Selection_Anchor_Controller)data
		c.decoration_id = "" // the id belonged to the old model
		platform.context_key_reset(c.context_key)
	})
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Selection_Anchor_Controller)data
		selection_anchor_controller_cancel_selection_anchor(c)
		base.dispose(&c.model_change_listener)
		free(c, editing_heap())
	}}
}

selection_anchor_controller_set_selection_anchor :: proc(c: ^Selection_Anchor_Controller) {
	position, ok := eb.code_editor_get_position(c.editor).?
	if !ok do return
	eb.code_editor_change_decorations(c.editor, c, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		c := cast(^Selection_Anchor_Controller)data
		at, _ := eb.code_editor_get_position(c.editor).?
		if c.decoration_id != "" do accessor.remove_decoration(accessor.data, c.decoration_id)
		c.decoration_id = accessor.add_decoration(accessor.data, ec.range_from_positions(at), decoration_options)
	})
	platform.context_key_set(c.context_key, c.decoration_id != "")
	ui.aria_alert(fmt.tprintf("Anchor set at %d:%d", position.line_number, position.column))
}

@(private = "file")
anchor_position :: proc(c: ^Selection_Anchor_Controller) -> (position: ec.Position, ok: bool) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil || c.decoration_id == "" do return
	range := ec.text_model_get_decoration_range(model, c.decoration_id) or_return
	return ec.range_get_start_position(range), true
}

selection_anchor_controller_go_to_selection_anchor :: proc(c: ^Selection_Anchor_Controller) {
	position, ok := anchor_position(c)
	if !ok do return
	eb.code_editor_set_position(c.editor, position)
	eb.code_editor_reveal_position_in_center_if_outside_viewport(c.editor, position, .Smooth)
}

selection_anchor_controller_select_from_anchor_to_cursor :: proc(c: ^Selection_Anchor_Controller) {
	start, ok := anchor_position(c)
	if !ok do return
	end, _ := eb.code_editor_get_position(c.editor).?
	eb.code_editor_set_selection(c.editor, ec.selection_from_positions(start, end))
	selection_anchor_controller_cancel_selection_anchor(c)
}

selection_anchor_controller_cancel_selection_anchor :: proc(c: ^Selection_Anchor_Controller) {
	if c.decoration_id == "" do return
	eb.code_editor_change_decorations(c.editor, c, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		c := cast(^Selection_Anchor_Controller)data
		accessor.remove_decoration(accessor.data, c.decoration_id)
	})
	c.decoration_id = ""
	platform.context_key_set(c.context_key, false)
}

@(private = "file")
run :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	call := cast(proc(c: ^Selection_Anchor_Controller))data
	if c := selection_anchor_controller_get(editor); c != nil do call(c)
	return nil
}

register_anchor_select :: proc() {
	platform.register_raw_context_keys(&SELECTION_ANCHOR_SET)
	decoration_options = ec.model_decoration_options_register({
		description   = "selection-anchor",
		stickiness    = .Never_Grows_When_Typing_At_Edges,
		hover_message = hover_message[:],
		class_name    = "selection-anchor",
	})
	eb.register_editor_contribution(SELECTION_ANCHOR_CONTROLLER_ID, create, .Lazy)

	is_set := platform.raw_context_key_expr(SELECTION_ANCHOR_SET)
	focus := editing_editor_text_focus()
	eb.register_editor_action({
		id      = "editor.action.setSelectionAnchor",
		label   = "Set Selection Anchor",
		kb_opts = {{kb_expr = focus, primary = editing_chord_k(editing_key({.Ctrl_Cmd}, .Key_B)), weight = EDITING_WEIGHT}},
	}, rawptr(selection_anchor_controller_set_selection_anchor), run)
	eb.register_editor_action({
		id           = "editor.action.goToSelectionAnchor",
		label        = "Go to Selection Anchor",
		precondition = is_set,
	}, rawptr(selection_anchor_controller_go_to_selection_anchor), run)
	eb.register_editor_action({
		id           = "editor.action.selectFromAnchorToCursor",
		label        = "Select from Anchor to Cursor",
		precondition = is_set,
		kb_opts      = {{kb_expr = focus, primary = editing_chord_k(editing_key({.Ctrl_Cmd}, .Key_K)), weight = EDITING_WEIGHT}},
	}, rawptr(selection_anchor_controller_select_from_anchor_to_cursor), run)
	eb.register_editor_action({
		id           = "editor.action.cancelSelectionAnchor",
		label        = "Cancel Selection Anchor",
		precondition = is_set,
		kb_opts      = {{kb_expr = focus, primary = editing_key({}, .Escape), weight = EDITING_WEIGHT}},
	}, rawptr(selection_anchor_controller_cancel_selection_anchor), run)
}
