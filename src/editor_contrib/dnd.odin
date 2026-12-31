// Ported from vscode/src/vs/editor/contrib/dnd/browser/{dnd.ts,dragAndDropCommand.ts,dnd.css} (MIT)
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"

DRAG_AND_DROP_CONTROLLER_ID :: "editor.contrib.dragAndDrop"

@(private = "file")
CSS :: `
.monaco-editor.vs .dnd-target,
.monaco-editor.hc-light .dnd-target {
	border-right: 2px dotted black;
	color: white; /* opposite of black */
}
.monaco-editor.vs-dark .dnd-target {
	border-right: 2px dotted #AEAFAD;
	color: #51504f; /* opposite of #AEAFAD */
}
.monaco-editor.hc-black .dnd-target {
	border-right: 2px dotted #fff;
	color: #000; /* opposite of #fff */
}
.monaco-editor.mouse-default .view-lines,
.monaco-editor.vs-dark.mac.mouse-default .view-lines,
.monaco-editor.hc-black.mac.mouse-default .view-lines,
.monaco-editor.hc-light.mac.mouse-default .view-lines {
	cursor: default;
}
.monaco-editor.mouse-copy .view-lines,
.monaco-editor.vs-dark.mac.mouse-copy .view-lines,
.monaco-editor.hc-black.mac.mouse-copy .view-lines,
.monaco-editor.hc-light.mac.mouse-copy .view-lines {
	cursor: copy;
}
`
@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-dnd", CSS)}

// ---------------------------------------------------------------------------------------------------------------------
// The command that moves or copies the dragged text

@(private = "file")
Drag_And_Drop_Command :: struct {
	selection:        ec.Selection,
	target_position:  ec.Position,
	target_selection: ec.Selection,
	copy:             bool,
}

drag_and_drop_command_create :: proc(selection: ec.Selection, target_position: ec.Position, copy: bool) -> ec.I_Command {
	c := new(Drag_And_Drop_Command, editing_heap())
	c.selection, c.target_position, c.copy = selection, target_position, copy
	return {
		data                 = c,
		get_edit_operations  = command_edits,
		compute_cursor_state = proc(data: rawptr, _: ^ec.Text_Model, _: ec.Cursor_State_Computer_Data) -> ec.Selection {
			return (cast(^Drag_And_Drop_Command)data).target_selection
		},
		destroy              = proc(data: rawptr) {free(data, editing_heap())},
	}
}

@(private = "file")
is_at_edge :: proc(s: ec.Selection, p: ec.Position) -> bool {
	return ec.range_get_end_position(s.range) == p || ec.range_get_start_position(s.range) == p
}

@(private = "file")
command_edits :: proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
	c := cast(^Drag_And_Drop_Command)data
	s, t := c.selection, c.target_position
	text := ec.text_model_get_value_in_range(model, s.range, allocator = context.temp_allocator)
	if !c.copy do builder.add_edit_operation(builder.data, s.range, "", false)
	builder.add_edit_operation(builder.data, {t.line_number, t.column, t.line_number, t.column}, text, false)

	// we allow users to paste content beside the selection
	if ec.range_contains_position(s.range, t) && !(c.copy && is_at_edge(s, t)) {
		c.target_selection = s
		return
	}
	is_one_line := s.start_line_number == s.end_line_number
	line_delta := s.end_line_number - s.start_line_number
	end_column := t.column + s.end_column - s.start_column if is_one_line else s.end_column
	switch {
	case c.copy, t.line_number < s.end_line_number: // Copy, or drag the selection upwards
		c.target_selection = ec.selection_create(t.line_number, t.column, t.line_number + line_delta, end_column)
	case t.line_number > s.end_line_number: // Drag the selection downwards
		c.target_selection = ec.selection_create(t.line_number - line_delta, t.column, t.line_number, end_column)
	case s.end_column <= t.column:
		// At the line of the selection's end, after it
		c.target_selection = ec.selection_create(t.line_number - line_delta, t.column - s.end_column + s.start_column, t.line_number, t.column if is_one_line else s.end_column)
	case:
		// Before the selection's end. Since the selection doesn't contain the target position, the selection is one-line and target position
		// is before this selection.
		c.target_selection = ec.selection_create(t.line_number - line_delta, t.column, t.line_number, t.column + s.end_column - s.start_column)
	}
}

// ---------------------------------------------------------------------------------------------------------------------

Drag_And_Drop_Controller :: struct {
	editor:           ^eb.Code_Editor,
	drag_selection:   Maybe(ec.Selection),
	decorations:      eb.Editor_Decorations_Collection,
	mouse_down:       bool,
	modifier_pressed: bool,
	store:            base.Disposable_Store,
}

@(private = "file")
decoration_options: ^ec.Model_Decoration_Options

when base.IS_MACINTOSH {
	@(private = "file")
	TRIGGER_KEY :: base.Key_Code.Alt
} else {
	@(private = "file")
	TRIGGER_KEY :: base.Key_Code.Ctrl
}

@(private = "file")
key_has_trigger_modifier :: proc(e: ^ui.Standard_Keyboard_Event) -> bool {return e.alt_key when base.IS_MACINTOSH else e.ctrl_key}

@(private = "file")
mouse_has_trigger_modifier :: proc(e: ^ui.Standard_Mouse_Event) -> bool {return e.alt_key when base.IS_MACINTOSH else e.ctrl_key}

drag_and_drop_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Drag_And_Drop_Controller {
	return cast(^Drag_And_Drop_Controller)eb.code_editor_get_contribution(editor, DRAG_AND_DROP_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Drag_And_Drop_Controller, editing_heap())
	c.editor = editor
	c.decorations.editor = editor
	c.store.items.allocator = editing_heap()
	s := &c.store
	base.store_add(s, base.subscribe(&editor.on_mouse_down, c, proc(data: rawptr, _: eb.Editor_Mouse_Event) {(cast(^Drag_And_Drop_Controller)data).mouse_down = true}))
	base.store_add(s, base.subscribe(&editor.on_mouse_up, c, proc(data: rawptr, _: eb.Editor_Mouse_Event) {
		c := cast(^Drag_And_Drop_Controller)data
		c.mouse_down = false
		// Whenever users release the mouse, the drag and drop operation should finish and the cursor should revert to text.
		set_mouse_style(c, "text")
	}))
	base.store_add(s, base.subscribe(&editor.on_mouse_drag, c, on_mouse_drag))
	base.store_add(s, base.subscribe(&editor.on_mouse_drop, c, on_mouse_drop))
	base.store_add(s, base.subscribe(&editor.on_mouse_drop_canceled, c, proc(data: rawptr, _: struct{}) {finish(cast(^Drag_And_Drop_Controller)data)}))
	base.store_add(s, base.subscribe(&editor.on_key_down, c, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		c := cast(^Drag_And_Drop_Controller)data
		if !is_enabled(c) || !key_has_trigger_modifier(e) do return
		c.modifier_pressed = true
		if c.mouse_down do set_mouse_style(c, "copy")
	}))
	base.store_add(s, base.subscribe(&editor.on_key_up, c, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		c := cast(^Drag_And_Drop_Controller)data
		if !is_enabled(c) do return
		// `hasTriggerModifier` upstream; the key that goes up may not count as a modifier any more
		if key_has_trigger_modifier(e) || e.key_code == TRIGGER_KEY do c.modifier_pressed = false
		if c.mouse_down && e.key_code == TRIGGER_KEY do set_mouse_style(c, "default")
	}))
	base.store_add(s, base.subscribe(eb.code_editor_on_did_blur_editor_widget(editor), c, on_blur))
	base.store_add(s, base.subscribe(eb.code_editor_on_did_blur_editor_text(editor), c, on_blur))
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Drag_And_Drop_Controller)data
		base.store_destroy(&c.store)
		eb.code_editor_decorations_collection_destroy(&c.decorations)
		free(c, editing_heap())
	}}
}

@(private = "file")
is_enabled :: proc(c: ^Drag_And_Drop_Controller) -> bool {
	options := eb.code_editor_get_options(c.editor)
	return options.drag_and_drop && !options.column_selection
}

@(private = "file")
set_mouse_style :: proc(c: ^Drag_And_Drop_Controller, style: string) {
	options: ec.Editor_Options
	options.values[.Mouse_Style] = style
	eb.code_editor_update_options(c.editor, &options)
}

@(private = "file")
on_blur :: proc(data: rawptr, _: struct{}) {
	c := cast(^Drag_And_Drop_Controller)data
	eb.editor_decorations_collection_clear(&c.decorations)
	c.drag_selection = nil
	c.mouse_down, c.modifier_pressed = false, false
}

@(private = "file")
finish :: proc(c: ^Drag_And_Drop_Controller) {
	set_mouse_style(c, "text")
	eb.editor_decorations_collection_clear(&c.decorations)
	c.drag_selection = nil
	c.mouse_down = false
}

@(private = "file")
on_mouse_drag :: proc(data: rawptr, e: eb.Editor_Mouse_Event) {
	c := cast(^Drag_And_Drop_Controller)data
	position, has_position := e.target.position.?
	if c.drag_selection == nil {
		if !has_position do return
		found: Maybe(ec.Selection)
		for selection in eb.code_editor_get_selections(c.editor, context.temp_allocator) {
			if !ec.range_contains_position(selection.range, position) do continue
			if found != nil do return
			found = selection
		}
		if found == nil do return
		c.drag_selection = found
	}
	set_mouse_style(c, "copy" if mouse_has_trigger_modifier(e.event) else "default")
	if !has_position do return
	if ec.range_contains_position(c.drag_selection.?.range, position) do eb.editor_decorations_collection_clear(&c.decorations)
	else do drag_and_drop_controller_show_at(c, position)
}

@(private = "file")
is_content_or_margin :: proc(type: eb.Mouse_Target_Type) -> bool {
	#partial switch type {
	case .Content_Text, .Content_Empty, .Gutter_Glyph_Margin, .Gutter_Line_Numbers, .Gutter_Line_Decorations: return true
	}
	return false
}

@(private = "file")
on_mouse_drop :: proc(data: rawptr, e: eb.Partial_Editor_Mouse_Event) {
	c := cast(^Drag_And_Drop_Controller)data
	defer finish(c)
	target := e.target.? or_else {}
	p, ok := target.position.?
	if !ok || !is_content_or_margin(target.type) do return

	dragged, is_dragging := c.drag_selection.?
	if !is_dragging {
		selections := eb.code_editor_get_selections(c.editor, context.temp_allocator)
		if len(selections) == 0 do return
		if e.event.shift_key {
			primary := selections[0]
			selections[0] = ec.selection_create(primary.selection_start_line_number, primary.selection_start_column, p.line_number, p.column)
			selections = selections[:1]
		} else {
			for &s in selections do if ec.range_contains_position(s.range, p) do s = ec.selection_create(p.line_number, p.column, p.line_number, p.column)
		}
		// Use `mouse` as the source instead of `api` and setting the reason to explicit (to behave like any other mouse operation).
		eb.code_editor_set_selections(c.editor, selections, "mouse", .Explicit)
		return
	}
	copies := mouse_has_trigger_modifier(e.event) || c.modifier_pressed
	// we allow users to paste content beside the selection
	if ec.range_contains_position(dragged.range, p) && !(copies && is_at_edge(dragged, p)) do return
	eb.code_editor_push_undo_stop(c.editor)
	eb.code_editor_execute_command(c.editor, DRAG_AND_DROP_CONTROLLER_ID, drag_and_drop_command_create(dragged, p, copies))
	eb.code_editor_push_undo_stop(c.editor)
}

drag_and_drop_controller_show_at :: proc(c: ^Drag_And_Drop_Controller, position: ec.Position) {
	range := ec.Range{position.line_number, position.column, position.line_number, position.column}
	eb.editor_decorations_collection_set(&c.decorations, {{range, decoration_options}})
	eb.code_editor_reveal_position(c.editor, position, .Immediate)
}

register_dnd :: proc() {
	decoration_options = ec.model_decoration_options_register({description = "dnd-target", class_name = "dnd-target"})
	eb.register_editor_contribution(DRAG_AND_DROP_CONTROLLER_ID, create, .Before_First_Interaction)
}
