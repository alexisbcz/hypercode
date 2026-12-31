// Ported from vscode/src/vs/editor/contrib/editorState/browser/editorState.ts, keybindingCancellation.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

Code_Editor_State_Flag :: enum u8 {
	Value,
	Selection,
	Position,
	Scroll,
}
Code_Editor_State_Flags :: bit_set[Code_Editor_State_Flag;u8]

// A plain value: nothing to free.
Editor_State :: struct {
	flags:        Code_Editor_State_Flags,
	position:     Maybe(ec.Position),
	selection:    Maybe(ec.Range),
	has_model:    bool,
	model_uri:    u64, // a hash
	version_id:   int,
	scroll_left:  f64,
	scroll_top:   f64,
}

editor_state_create :: proc(editor: ^eb.Code_Editor, flags: Code_Editor_State_Flags) -> Editor_State {
	s := Editor_State{flags = flags, scroll_left = -1, scroll_top = -1}
	if .Value in flags do if model := eb.code_editor_get_model(editor); model != nil {
		s.has_model = true
		s.version_id = ec.text_model_get_version_id(model)
		h := u64(0xcbf29ce484222325)
		for c in transmute([]u8)base.uri_to_string(model.uri, allocator = context.temp_allocator) do h = (h ~ u64(c)) * 0x100000001b3
		s.model_uri = h
	}
	if .Position in flags do s.position = eb.code_editor_get_position(editor)
	if .Selection in flags do if selection, ok := eb.code_editor_get_selection(editor).?; ok do s.selection = selection.range
	if .Scroll in flags {
		s.scroll_left = eb.code_editor_get_scroll_left(editor)
		s.scroll_top = eb.code_editor_get_scroll_top(editor)
	}
	return s
}

// Whether the editor still is in this state.
editor_state_validate :: proc(s: Editor_State, editor: ^eb.Code_Editor) -> bool {
	return s == editor_state_create(editor, s.flags)
}

// ---------------------------------------------------------------------------------------------------------------------
// Cancellation with Escape

@(private = "file")
CANCELLABLE_OPERATION := platform.Raw_Context_Key{key = "cancellableOperation", default_value = false, description = "Whether the editor runs a cancellable operation, e.g. like 'Peek References'"}

@(private = "file")
Editor_Tokens :: struct {
	editor:     ^eb.Code_Editor,
	key:        platform.Context_Key,
	tokens:     [dynamic]^base.Cancellation_Token_Source,
	on_dispose: base.Disposable,
}

@(private = "file")
editors: map[^eb.Code_Editor]^Editor_Tokens

@(private = "file")
tokens_add :: proc(editor: ^eb.Code_Editor, cts: ^base.Cancellation_Token_Source) {
	data := editors[editor]
	if data == nil {
		data = new(Editor_Tokens, heap())
		data.editor = editor
		data.key = platform.raw_context_key_bind_to(CANCELLABLE_OPERATION, editor.context_key_service)
		data.tokens.allocator = heap()
		data.on_dispose = base.subscribe(&editor.on_did_dispose, data, proc(data: rawptr, _: struct{}) {
			self := cast(^Editor_Tokens)data
			delete_key(&editors, self.editor)
			base.dispose(&self.on_dispose)
			delete(self.tokens)
			free(self, heap())
		})
		if editors.allocator.procedure == nil do editors.allocator = heap()
		editors[editor] = data
	}
	platform.context_key_set(data.key, true)
	append(&data.tokens, cts)
}

// remove w/o cancellation
@(private = "file")
tokens_remove :: proc(editor: ^eb.Code_Editor, cts: ^base.Cancellation_Token_Source) {
	data := editors[editor]
	if data == nil do return
	for token, i in data.tokens do if token == cts {
		ordered_remove(&data.tokens, i)
		break
	}
	platform.context_key_set(data.key, len(data.tokens) > 0)
}

@(private = "file")
tokens_cancel :: proc(editor: ^eb.Code_Editor) {
	data := editors[editor]
	if data == nil || len(data.tokens) == 0 do return
	// remove with cancellation
	cts := pop(&data.tokens)
	base.cancellation_token_source_cancel(cts)
	if data = editors[editor]; data != nil do platform.context_key_set(data.key, len(data.tokens) > 0)
}

// Cancels when the user presses Escape.
Editor_Keybinding_Cancellation_Token_Source :: struct {
	editor: ^eb.Code_Editor,
	cts:    ^base.Cancellation_Token_Source,
}

editor_keybinding_cancellation_token_source_create :: proc(editor: ^eb.Code_Editor, parent: base.Cancellation_Token = nil) -> ^Editor_Keybinding_Cancellation_Token_Source {
	s := new(Editor_Keybinding_Cancellation_Token_Source, heap())
	s.editor = editor
	s.cts = base.cancellation_token_source_create(parent)
	tokens_add(editor, s.cts)
	return s
}

editor_keybinding_cancellation_token_source_token :: proc(s: ^Editor_Keybinding_Cancellation_Token_Source) -> base.Cancellation_Token {
	return base.cancellation_token_source_token(s.cts)
}

editor_keybinding_cancellation_token_source_cancel :: proc(s: ^Editor_Keybinding_Cancellation_Token_Source) {
	base.cancellation_token_source_cancel(s.cts)
}

editor_keybinding_cancellation_token_source_destroy :: proc(s: ^Editor_Keybinding_Cancellation_Token_Source) {
	tokens_remove(s.editor, s.cts)
	base.cancellation_token_source_destroy(s.cts)
	free(s, heap())
}

// ---------------------------------------------------------------------------------------------------------------------

// A cancellation token source that cancels when the editor changes as expressed by the flags, or when the user presses Escape.
Editor_State_Cancellation_Token_Source :: struct {
	using keybinding: ^Editor_Keybinding_Cancellation_Token_Source,
	range:            Maybe(ec.Range),
	listener:         base.Disposable_Store,
}

// If `range` is given, changes in position and selection within this range will not trigger cancellation.
editor_state_cancellation_token_source_create :: proc(
	editor: ^eb.Code_Editor,
	flags: Code_Editor_State_Flags,
	range: Maybe(ec.Range) = nil,
	parent: base.Cancellation_Token = nil,
) -> ^Editor_State_Cancellation_Token_Source {
	s := new(Editor_State_Cancellation_Token_Source, heap())
	s.keybinding = editor_keybinding_cancellation_token_source_create(editor, parent)
	s.range = range
	s.listener.items.allocator = heap()
	if .Position in flags {
		base.store_add(&s.listener, base.subscribe(&editor.on_did_change_cursor_position, s, proc(data: rawptr, e: ec.Cursor_Position_Changed_Event) {
			self := cast(^Editor_State_Cancellation_Token_Source)data
			if r, ok := self.range.?; !ok || !ec.range_contains_position(r, e.position) do base.cancellation_token_source_cancel(self.cts)
		}))
	}
	if .Selection in flags {
		base.store_add(&s.listener, base.subscribe(&editor.on_did_change_cursor_selection, s, proc(data: rawptr, e: ec.Cursor_Selection_Changed_Event) {
			self := cast(^Editor_State_Cancellation_Token_Source)data
			if r, ok := self.range.?; !ok || !ec.range_contains_range(r, e.selection.range) do base.cancellation_token_source_cancel(self.cts)
		}))
	}
	if .Scroll in flags {
		base.store_add(&s.listener, base.subscribe(&editor.on_did_scroll_change, s, proc(data: rawptr, _: ec.Scroll_Event) {
			base.cancellation_token_source_cancel((cast(^Editor_State_Cancellation_Token_Source)data).cts)
		}))
	}
	if .Value in flags {
		base.store_add(&s.listener, base.subscribe(&editor.on_did_change_model, s, proc(data: rawptr, _: ec.Model_Changed_Event) {
			base.cancellation_token_source_cancel((cast(^Editor_State_Cancellation_Token_Source)data).cts)
		}))
		base.store_add(&s.listener, base.subscribe(&editor.on_did_change_model_content, s, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
			base.cancellation_token_source_cancel((cast(^Editor_State_Cancellation_Token_Source)data).cts)
		}))
	}
	return s
}

editor_state_cancellation_token_source_token :: proc(s: ^Editor_State_Cancellation_Token_Source) -> base.Cancellation_Token {
	return base.cancellation_token_source_token(s.cts)
}

editor_state_cancellation_token_source_cancel :: proc(s: ^Editor_State_Cancellation_Token_Source) {
	base.cancellation_token_source_cancel(s.cts)
}

editor_state_cancellation_token_source_destroy :: proc(s: ^Editor_State_Cancellation_Token_Source) {
	base.store_destroy(&s.listener)
	editor_keybinding_cancellation_token_source_destroy(s.keybinding)
	free(s, heap())
}

// A cancellation token source that cancels when the model changes.
Text_Model_Cancellation_Token_Source :: struct {
	cts:      ^base.Cancellation_Token_Source,
	listener: base.Disposable,
}

text_model_cancellation_token_source_create :: proc(model: ^ec.Text_Model, parent: base.Cancellation_Token = nil) -> ^Text_Model_Cancellation_Token_Source {
	s := new(Text_Model_Cancellation_Token_Source, heap())
	s.cts = base.cancellation_token_source_create(parent)
	s.listener = base.subscribe(&model.on_did_change_content, s, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		base.cancellation_token_source_cancel((cast(^Text_Model_Cancellation_Token_Source)data).cts)
	})
	return s
}

text_model_cancellation_token_source_token :: proc(s: ^Text_Model_Cancellation_Token_Source) -> base.Cancellation_Token {
	return base.cancellation_token_source_token(s.cts)
}

text_model_cancellation_token_source_cancel :: proc(s: ^Text_Model_Cancellation_Token_Source) {
	base.cancellation_token_source_cancel(s.cts)
}

text_model_cancellation_token_source_destroy :: proc(s: ^Text_Model_Cancellation_Token_Source) {
	base.dispose(&s.listener)
	base.cancellation_token_source_destroy(s.cts)
	free(s, heap())
}

register_editor_state :: proc() {
	platform.register_raw_context_keys(&CANCELLABLE_OPERATION)
	eb.register_editor_command({
		id           = "editor.cancelOperation",
		precondition = platform.raw_context_key_expr(CANCELLABLE_OPERATION),
		kb_opts      = {{primary = u32(base.Key_Code.Escape), weight = int(platform.Keybinding_Weight.Editor_Contrib)}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		tokens_cancel(editor)
		return nil
	})
}
