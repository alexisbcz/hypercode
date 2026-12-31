// Ported from vscode/src/vs/editor/contrib/suggest/browser/wordContextKey.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

WORD_CONTEXT_KEY_AT_END := platform.Raw_Context_Key {
	key           = "atEndOfWord",
	default_value = false,
	type          = "boolean",
	description   = "A context key that is true when at the end of a word. Note that this is only defined when tab-completions are enabled",
}

Word_Context_Key :: struct {
	editor:             ^eb.Code_Editor,
	ck_at_end:          platform.Context_Key,
	config_listener:    base.Disposable,
	selection_listener: base.Disposable,
	enabled:            bool,
}

word_context_key_create :: proc(editor: ^eb.Code_Editor) -> ^Word_Context_Key {
	w := new(Word_Context_Key, runtime.heap_allocator())
	w.editor = editor
	w.ck_at_end = platform.raw_context_key_bind_to(WORD_CONTEXT_KEY_AT_END, editor.context_key_service)
	w.config_listener = base.subscribe(&editor.on_did_change_configuration, w, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Tab_Completion] do update(cast(^Word_Context_Key)data)
	})
	update(w)
	return w
}

word_context_key_destroy :: proc(w: ^Word_Context_Key) {
	base.dispose(&w.config_listener)
	base.dispose(&w.selection_listener)
	platform.context_key_reset(w.ck_at_end)
	free(w, runtime.heap_allocator())
}

@(private = "file")
update :: proc(w: ^Word_Context_Key) {
	// only update this when tab completions are enabled
	enabled := eb.code_editor_get_options(w.editor).tab_completion == .On
	if w.enabled == enabled do return
	w.enabled = enabled
	if enabled {
		w.selection_listener = base.subscribe(&w.editor.on_did_change_cursor_selection, w, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {
			check_for_word_end(cast(^Word_Context_Key)data)
		})
		check_for_word_end(w)
	} else {
		platform.context_key_reset(w.ck_at_end)
		base.dispose(&w.selection_listener)
	}
}

@(private = "file")
check_for_word_end :: proc(w: ^Word_Context_Key) {
	at_end := false
	if model := eb.code_editor_get_model(w.editor); model != nil {
		selection := eb.code_editor_get_selection(w.editor).?
		word, ok := ec.text_model_get_word_at_position(model, ec.range_get_start_position(selection.range))
		at_end = ok && word.end_column == selection.start_column && selection.start_line_number == selection.end_line_number
	}
	platform.context_key_set(w.ck_at_end, at_end)
}
