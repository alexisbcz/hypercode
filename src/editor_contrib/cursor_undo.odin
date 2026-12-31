// Ported from vscode/src/vs/editor/contrib/cursorUndo/browser/cursorUndo.ts (MIT)
package editor_contrib

import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

CURSOR_UNDO_REDO_CONTROLLER_ID :: "editor.contrib.cursorUndoRedoController"

@(private = "file")
MAX_UNDO_STACK :: 50

@(private = "file")
Stack_Element :: struct {
	selections:  []ec.Selection, // owned
	scroll_top:  f64,
	scroll_left: f64,
}

Cursor_Undo_Redo_Controller :: struct {
	editor:              ^eb.Code_Editor,
	is_cursor_undo_redo: bool,
	undo_stack:          [dynamic]Stack_Element,
	redo_stack:          [dynamic]Stack_Element,
	store:               base.Disposable_Store,
}

@(private = "file")
stack_clear :: proc(stack: ^[dynamic]Stack_Element) {
	for e in stack do delete(e.selections, editing_heap())
	clear(stack)
}

@(private = "file")
stack_push :: proc(c: ^Cursor_Undo_Redo_Controller, stack: ^[dynamic]Stack_Element, selections: []ec.Selection) {
	append(stack, Stack_Element{slice.clone(selections, editing_heap()), eb.code_editor_get_scroll_top(c.editor), eb.code_editor_get_scroll_left(c.editor)})
}

cursor_undo_redo_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Cursor_Undo_Redo_Controller {
	return cast(^Cursor_Undo_Redo_Controller)eb.code_editor_get_contribution(editor, CURSOR_UNDO_REDO_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Cursor_Undo_Redo_Controller, editing_heap())
	c.editor = editor
	c.undo_stack.allocator = editing_heap()
	c.redo_stack.allocator = editing_heap()
	c.store.items.allocator = editing_heap()
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		c := cast(^Cursor_Undo_Redo_Controller)data
		stack_clear(&c.undo_stack)
		stack_clear(&c.redo_stack)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_model_content, c, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		c := cast(^Cursor_Undo_Redo_Controller)data
		stack_clear(&c.undo_stack)
		stack_clear(&c.redo_stack)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_cursor_selection, c, proc(data: rawptr, e: ec.Cursor_Selection_Changed_Event) {
		c := cast(^Cursor_Undo_Redo_Controller)data
		if c.is_cursor_undo_redo || e.old_selections == nil || e.old_model_version_id != e.model_version_id do return
		count := len(c.undo_stack)
		if count > 0 && ec.selection_selections_arr_equal(c.undo_stack[count - 1].selections, e.old_selections) do return
		stack_push(c, &c.undo_stack, e.old_selections)
		stack_clear(&c.redo_stack)
		if len(c.undo_stack) > MAX_UNDO_STACK {
			// keep the cursor undo stack bounded
			delete(c.undo_stack[0].selections, editing_heap())
			ordered_remove(&c.undo_stack, 0)
		}
	}))
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Cursor_Undo_Redo_Controller)data
		base.store_destroy(&c.store)
		stack_clear(&c.undo_stack)
		stack_clear(&c.redo_stack)
		delete(c.undo_stack)
		delete(c.redo_stack)
		free(c, editing_heap())
	}}
}

@(private = "file")
move_state :: proc(c: ^Cursor_Undo_Redo_Controller, from, to: ^[dynamic]Stack_Element) {
	if !eb.code_editor_has_model(c.editor) || len(from) == 0 do return
	stack_push(c, to, eb.code_editor_get_selections(c.editor, context.temp_allocator))
	element := pop(from)
	defer delete(element.selections, editing_heap())
	c.is_cursor_undo_redo = true
	eb.code_editor_set_selections(c.editor, element.selections)
	eb.code_editor_set_scroll_position(c.editor, {scroll_top = element.scroll_top, scroll_left = element.scroll_left})
	c.is_cursor_undo_redo = false
}

cursor_undo_redo_controller_cursor_undo :: proc(c: ^Cursor_Undo_Redo_Controller) {move_state(c, &c.undo_stack, &c.redo_stack)}
cursor_undo_redo_controller_cursor_redo :: proc(c: ^Cursor_Undo_Redo_Controller) {move_state(c, &c.redo_stack, &c.undo_stack)}

register_cursor_undo :: proc() {
	// eager because it needs to listen to record cursor state ASAP
	eb.register_editor_contribution(CURSOR_UNDO_REDO_CONTROLLER_ID, create, .Eager)
	eb.register_editor_action({
		id      = "cursorUndo",
		label   = "Cursor Undo",
		kb_opts = {{kb_expr = editing_text_input_focus(), primary = editing_key({.Ctrl_Cmd}, .Key_U), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := cursor_undo_redo_controller_get(editor); c != nil do cursor_undo_redo_controller_cursor_undo(c)
		return nil
	})
	eb.register_editor_action({id = "cursorRedo", label = "Cursor Redo"}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := cursor_undo_redo_controller_get(editor); c != nil do cursor_undo_redo_controller_cursor_redo(c)
		return nil
	})
}
