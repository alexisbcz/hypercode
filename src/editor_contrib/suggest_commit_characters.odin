// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestCommitCharacters.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"

// Accepts the focused suggestion when one of its commit characters is typed.
Suggest_Commit_Character_Controller :: struct {
	editor:            ^eb.Code_Editor,
	widget:            ^Suggest_Widget,
	model:             ^Suggest_Model,
	data:              rawptr,
	accept:            proc(data: rawptr, selected: Selected_Suggestion),
	disposables:       base.Disposable_Store,
	active:            Selected_Suggestion, // item nil: none; the item and the model are retained
	accept_characters: ec.Character_Set,
}

suggest_commit_character_controller_create :: proc(
	editor: ^eb.Code_Editor,
	widget: ^Suggest_Widget,
	model: ^Suggest_Model,
	data: rawptr,
	accept: proc(data: rawptr, selected: Selected_Suggestion),
) -> ^Suggest_Commit_Character_Controller {
	c := new(Suggest_Commit_Character_Controller, runtime.heap_allocator())
	c^ = {editor = editor, widget = widget, model = model, data = data, accept = accept}
	c.disposables.items.allocator = runtime.heap_allocator()
	add :: proc(c: ^Suggest_Commit_Character_Controller, d: base.Disposable) {base.store_add(&c.disposables, d)}

	add(c, base.subscribe(&model.on_did_suggest, c, proc(data: rawptr, e: Suggest_Event) {
		if len(completion_model_items(e.completion_model)) == 0 do reset(cast(^Suggest_Commit_Character_Controller)data)
	}))
	add(c, base.subscribe(&model.on_did_cancel, c, proc(data: rawptr, _: Suggest_Cancel_Event) {
		reset(cast(^Suggest_Commit_Character_Controller)data)
	}))
	add(c, base.subscribe(&widget.on_did_show, c, proc(data: rawptr, _: struct{}) {
		c := cast(^Suggest_Commit_Character_Controller)data
		selected, _ := suggest_widget_get_focused_item(c.widget)
		on_item(c, selected)
	}))
	add(c, base.subscribe(&widget.on_did_focus.emitter, c, proc(data: rawptr, e: Selected_Suggestion) {
		on_item(cast(^Suggest_Commit_Character_Controller)data, e)
	}))
	add(c, base.subscribe(&widget.on_did_hide, c, proc(data: rawptr, _: struct{}) {
		reset(cast(^Suggest_Commit_Character_Controller)data)
	}))
	add(c, base.subscribe(&editor.on_will_type, c, proc(data: rawptr, text: string16) {
		c := cast(^Suggest_Commit_Character_Controller)data
		if c.active.item == nil || suggest_widget_is_frozen(c.widget) || suggest_model_state(c.model) == .Idle || len(text) == 0 do return
		if !ec.character_set_has(&c.accept_characters, int(text[len(text) - 1])) do return
		if !eb.code_editor_get_options(c.editor).accept_suggestion_on_commit_character do return
		// accepting ends the session, which resets this
		active := c.active
		suggest_item_retain(active.item)
		completion_model_retain(active.model)
		c.accept(c.data, active)
		suggest_item_release(active.item)
		completion_model_release(active.model)
	}))
	return c
}

suggest_commit_character_controller_destroy :: proc(c: ^Suggest_Commit_Character_Controller) {
	reset(c)
	base.store_destroy(&c.disposables)
	ec.character_set_destroy(&c.accept_characters)
	free(c, runtime.heap_allocator())
}

@(private = "file")
on_item :: proc(c: ^Suggest_Commit_Character_Controller, selected: Selected_Suggestion) {
	if selected.item == nil || len(selected.item.completion.commit_characters) == 0 {
		// no item or no commit characters
		reset(c)
		return
	}
	if c.active.item == selected.item do return // still the same item

	// keep item and its commit characters
	suggest_item_retain(selected.item)
	completion_model_retain(selected.model)
	reset(c)
	c.active = selected
	for ch in selected.item.completion.commit_characters do if len(ch) > 0 do ec.character_set_add(&c.accept_characters, int(ch[0]))
}

@(private = "file")
reset :: proc(c: ^Suggest_Commit_Character_Controller) {
	active := c.active
	c.active = {}
	ec.character_set_clear(&c.accept_characters)
	if active.item == nil do return
	suggest_item_release(active.item)
	completion_model_release(active.model)
}
