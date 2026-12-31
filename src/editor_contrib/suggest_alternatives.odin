// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestAlternatives.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

SUGGEST_HAS_OTHER_SUGGESTIONS := platform.Raw_Context_Key{key = "hasOtherSuggestions", default_value = false}

// After a suggestion was inserted by Tab: the ones that could take its place.
Suggest_Alternatives :: struct {
	editor:               ^eb.Code_Editor,
	ck_other_suggestions: platform.Context_Key,
	index:                int,
	model:                ^Completion_Model, // retained
	accept:               Suggest_Accept_Next,
	listener:             base.Disposable,
	ignore:               bool,
}

Suggest_Accept_Next :: struct {
	data: rawptr,
	call: proc(data: rawptr, selected: Selected_Suggestion),
	drop: proc(data: rawptr), // it will not be called again
}

suggest_alternatives_create :: proc(editor: ^eb.Code_Editor) -> ^Suggest_Alternatives {
	a := new(Suggest_Alternatives, runtime.heap_allocator())
	a.editor = editor
	a.ck_other_suggestions = platform.raw_context_key_bind_to(SUGGEST_HAS_OTHER_SUGGESTIONS, editor.context_key_service)
	return a
}

suggest_alternatives_destroy :: proc(a: ^Suggest_Alternatives) {
	suggest_alternatives_reset(a)
	free(a, runtime.heap_allocator())
}

suggest_alternatives_reset :: proc(a: ^Suggest_Alternatives) {
	platform.context_key_reset(a.ck_other_suggestions)
	base.dispose(&a.listener)
	completion_model_release(a.model)
	a.model = nil
	accept := a.accept
	a.accept = {}
	if accept.drop != nil do accept.drop(accept.data)
	a.ignore = false
}

// Always takes ownership of `accept`.
suggest_alternatives_set :: proc(a: ^Suggest_Alternatives, selected: Selected_Suggestion, accept: Suggest_Accept_Next) {
	model := completion_model_retain(selected.model)
	suggest_alternatives_reset(a)

	// no suggestions, or no alternative suggestions -> nothing to do
	if len(completion_model_items(model)) == 0 || move_index(true, model, selected.index) == selected.index {
		completion_model_release(model)
		accept.drop(accept.data)
		return
	}

	a.accept = accept
	a.model = model
	a.index = selected.index
	a.listener = base.subscribe(&a.editor.on_did_change_cursor_position, a, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		a := cast(^Suggest_Alternatives)data
		if !a.ignore do suggest_alternatives_reset(a)
	})
	platform.context_key_set(a.ck_other_suggestions, true)
}

@(private = "file")
move_index :: proc(fwd: bool, model: ^Completion_Model, index: int) -> int {
	items := completion_model_items(model)
	new_index := index
	for _ in items {
		new_index = (new_index + len(items) + (1 if fwd else -1)) %% len(items)
		if new_index == index do break
		if items[new_index].completion.additional_text_edits == nil do break
	}
	return new_index
}

suggest_alternatives_next :: proc(a: ^Suggest_Alternatives) {move(a, true)}
suggest_alternatives_prev :: proc(a: ^Suggest_Alternatives) {move(a, false)}

@(private = "file")
move :: proc(a: ^Suggest_Alternatives, fwd: bool) {
	if a.model == nil do return // nothing to reason about
	a.ignore = true
	a.index = move_index(fwd, a.model, a.index)
	a.accept.call(a.accept.data, {item = completion_model_items(a.model)[a.index], index = a.index, model = a.model})
	a.ignore = false
}
