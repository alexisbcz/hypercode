// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestOvertypingCapturer.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"

Overtyped_Info :: struct {
	value:     string16,
	multiline: bool,
}

// Remembers the text that typing replaced, for $TM_SELECTED_TEXT in a snippet that is chosen with that typing.
Overtyping_Capturer :: struct {
	editor:         ^eb.Code_Editor,
	disposables:    base.Disposable_Store,
	last_overtyped: [dynamic]Overtyped_Info, // owned
	locked:         bool,
}

@(private = "file")
MAX_SELECTION_LENGTH :: 51200

@(private = "file")
clear_overtyped :: proc(c: ^Overtyping_Capturer) {
	for info in c.last_overtyped do base.text_delete_utf16(info.value, runtime.heap_allocator())
	clear(&c.last_overtyped)
}

overtyping_capturer_create :: proc(editor: ^eb.Code_Editor, suggest_model: ^Suggest_Model) -> ^Overtyping_Capturer {
	heap := runtime.heap_allocator()
	c := new(Overtyping_Capturer, heap)
	c.editor = editor
	c.disposables.items.allocator = heap
	c.last_overtyped.allocator = heap

	base.store_add(&c.disposables, base.subscribe(&editor.on_will_type, c, proc(data: rawptr, _: string16) {
		c := cast(^Overtyping_Capturer)data
		model := eb.code_editor_get_model(c.editor)
		if c.locked || model == nil do return
		clear_overtyped(c)

		// Check if it will overtype any selections
		selections := eb.code_editor_get_selections(c.editor, context.temp_allocator)
		will_overtype := false
		for selection in selections do if !ec.range_is_empty(selection.range) do will_overtype = true
		if !will_overtype do return

		for selection in selections {
			// Check for overtyping capturer restrictions
			if ec.text_model_get_value_length_in_range(model, selection.range) > MAX_SELECTION_LENGTH do return
			append(&c.last_overtyped, Overtyped_Info {
				value     = ec.text_model_get_value_in_range(model, selection.range, allocator = runtime.heap_allocator()),
				multiline = selection.start_line_number != selection.end_line_number,
			})
		}
	}))
	base.store_add(&c.disposables, base.subscribe(&suggest_model.on_did_trigger, c, proc(data: rawptr, _: Suggest_Trigger_Event) {
		(cast(^Overtyping_Capturer)data).locked = true
	}))
	base.store_add(&c.disposables, base.subscribe(&suggest_model.on_did_cancel, c, proc(data: rawptr, _: Suggest_Cancel_Event) {
		(cast(^Overtyping_Capturer)data).locked = false
	}))
	return c
}

overtyping_capturer_destroy :: proc(c: ^Overtyping_Capturer) {
	base.store_destroy(&c.disposables)
	clear_overtyped(c)
	delete(c.last_overtyped)
	free(c, runtime.heap_allocator())
}

// Borrowed.
overtyping_capturer_get_last_overtyped_info :: proc(c: ^Overtyping_Capturer, idx: int) -> (Overtyped_Info, bool) {
	if idx < 0 || idx >= len(c.last_overtyped) do return {}, false
	return c.last_overtyped[idx], true
}
