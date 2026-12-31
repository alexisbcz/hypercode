// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/symbolNavigation.ts (MIT)
//
// After "go to" with several results, F12 goes to the next one until the cursor leaves the results.
package editor_contrib

import "core:fmt"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

CTX_HAS_SYMBOLS := platform.Raw_Context_Key {
	key           = "hasSymbols",
	default_value = false,
	description   = "Whether there are symbol locations that can be navigated via keyboard-only.",
}

@(private = "file")
Watched_Editor :: struct {
	service:   ^Symbol_Navigation_Service,
	editor:    ^eb.Code_Editor,
	listeners: [2]base.Disposable,
}

Symbol_Navigation_Service :: struct {
	services:             ^platform.Services,
	ctx_has_symbols:      platform.Context_Key,
	current_model:        ^References_Model, // retained
	current_idx:          int,
	current_message:      platform.Status_Handle,
	ignore_editor_change: bool,
	watched:              [dynamic]^Watched_Editor, // `EditorState`
	on_editor_add:        base.Disposable,
	on_editor_remove:     base.Disposable,
}

// Created with the first call.
symbol_navigation_service_get :: proc(services: ^platform.Services) -> ^Symbol_Navigation_Service {
	if s := platform.services_get(services, Symbol_Navigation_Service); s != nil do return s
	s := new(Symbol_Navigation_Service, lf_heap())
	s.services = services
	s.current_idx = -1
	s.watched.allocator = lf_heap()
	s.ctx_has_symbols = platform.raw_context_key_bind_to(CTX_HAS_SYMBOLS, services.context_keys)
	platform.services_set(services, s)
	return s
}

symbol_navigation_service_destroy :: proc(services: ^platform.Services) {
	s := platform.services_get(services, Symbol_Navigation_Service)
	if s == nil do return
	symbol_navigation_service_reset(s)
	platform.services_set(services, (^Symbol_Navigation_Service)(nil))
	delete(s.watched)
	free(s, lf_heap())
}

symbol_navigation_service_reset :: proc(s: ^Symbol_Navigation_Service) {
	platform.context_key_reset(s.ctx_has_symbols)
	stop_watching(s)
	platform.status_handle_close(&s.current_message)
	model := s.current_model
	s.current_model = nil
	s.current_idx = -1
	references_model_release(model)
}

symbol_navigation_service_put :: proc(s: ^Symbol_Navigation_Service, anchor: ^One_Reference) {
	model := anchor.parent.parent
	if len(model.references) <= 1 {
		symbol_navigation_service_reset(s)
		return
	}
	references_model_retain(model)
	references_model_release(s.current_model)
	s.current_model = model
	for r, i in model.references do if r == anchor do s.current_idx = i
	platform.context_key_set(s.ctx_has_symbols, true)
	show_message(s)

	stop_watching(s)
	editors := platform.services_get(s.services, eb.Code_Editor_Service)
	if editors == nil do return
	s.on_editor_remove = base.subscribe(&editors.on_code_editor_remove, s, unwatch)
	s.on_editor_add = base.subscribe(&editors.on_code_editor_add, s, watch)
	for editor in eb.code_editor_service_list_code_editors(editors) do watch(s, editor)
}

@(private = "file")
watch :: proc(data: rawptr, editor: ^eb.Code_Editor) {
	s := cast(^Symbol_Navigation_Service)data
	w := new(Watched_Editor, lf_heap())
	w.service, w.editor = s, editor
	w.listeners[0] = base.subscribe(&editor.on_did_change_cursor_position, s, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		editor_changed(cast(^Symbol_Navigation_Service)data)
	})
	w.listeners[1] = base.subscribe(&editor.on_did_change_model_content, s, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		editor_changed(cast(^Symbol_Navigation_Service)data)
	})
	append(&s.watched, w)
}

@(private = "file")
unwatch :: proc(data: rawptr, editor: ^eb.Code_Editor) {
	s := cast(^Symbol_Navigation_Service)data
	for w, i in s.watched do if w.editor == editor {
		watched_destroy(w)
		unordered_remove(&s.watched, i)
		return
	}
}

@(private = "file")
watched_destroy :: proc(w: ^Watched_Editor) {
	for &l in w.listeners do base.dispose(&l)
	free(w, lf_heap())
}

@(private = "file")
stop_watching :: proc(s: ^Symbol_Navigation_Service) {
	base.dispose(&s.on_editor_add)
	base.dispose(&s.on_editor_remove)
	for w in s.watched do watched_destroy(w)
	clear(&s.watched)
}

@(private = "file")
editor_changed :: proc(s: ^Symbol_Navigation_Service) {
	if s.ignore_editor_change || s.current_model == nil do return
	editor := eb.code_editor_service_get_active_code_editor(platform.services_get(s.services, eb.Code_Editor_Service))
	if editor == nil do return
	model := eb.code_editor_get_model(editor)
	position, has_position := eb.code_editor_get_position(editor).?
	if model == nil || !has_position do return

	seen_uri, seen_position := false, false
	for reference in s.current_model.references {
		if base.resources_is_equal(reference.link.uri, model.uri) {
			seen_uri = true
			seen_position = seen_position || ec.range_contains_position(one_reference_get_range(reference), position)
		} else if seen_uri {
			break
		}
	}
	if !seen_uri || !seen_position do symbol_navigation_service_reset(s)
}

// The caller owns the promise.
symbol_navigation_service_reveal_next :: proc(s: ^Symbol_Navigation_Service, source: ^eb.Code_Editor) -> ^base.Promise(struct{}) {
	if s.current_model == nil do return lf_done()

	// get next result and advance
	s.current_idx = (s.current_idx + 1) % len(s.current_model.references)
	reference := s.current_model.references[s.current_idx]

	// status
	show_message(s)

	// open editor, ignore events while that happens
	s.ignore_editor_change = true
	opened := lf_open_code_editor(s.services, reference.link.uri, platform.Text_Editor_Options {
		selection             = lf_editor_selection(ec.range_collapse_to_start(one_reference_get_range(reference))),
		selection_reveal_type = .Near_Top_If_Outside_Viewport,
	}, source)
	done :: proc(data: rawptr) {
		if s := platform.services_get(cast(^platform.Services)data, Symbol_Navigation_Service); s != nil do s.ignore_editor_change = false
	}
	base.promise_finally(opened, s.services, done, done)
	result := base.promise_map(opened, nil, proc(_: rawptr, _: ^eb.Code_Editor) -> (struct{}, base.Error) {return {}, nil})
	base.promise_release(opened)
	return result
}

@(private = "file")
show_message :: proc(s: ^Symbol_Navigation_Service) {
	platform.status_handle_close(&s.current_message)
	if s.services.notification == nil do return
	count := len(s.current_model.references)
	message := fmt.tprintf("Symbol %d of %d", s.current_idx + 1, count)
	if kb, ok := platform.keybinding_service_lookup_keybinding(s.services.keybindings, "editor.gotoNextSymbolFromResult").?; ok {
		message = fmt.tprintf("Symbol %d of %d, %s for next", s.current_idx + 1, count, kb.get_label(kb.data, context.temp_allocator).? or_else "")
	}
	s.current_message = s.services.notification.status(s.services.notification.data, message, {})
}

@(private)
register_symbol_navigation :: proc() {
	platform.register_raw_context_keys(&CTX_HAS_SYMBOLS)
	eb.register_editor_command({
		id           = "editor.gotoNextSymbolFromResult",
		precondition = platform.raw_context_key_expr(CTX_HAS_SYMBOLS),
		kb_opts      = {{weight = int(platform.Keybinding_Weight.Editor_Contrib), primary = u32(base.Key_Code.F12)}},
	}, nil, proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		return symbol_navigation_service_reveal_next(symbol_navigation_service_get(services), editor)
	})
	_ = platform.register_command_and_keybinding_rule({
		id      = "editor.gotoNextSymbolFromResult.cancel",
		weight  = int(platform.Keybinding_Weight.Editor_Contrib),
		when_   = platform.raw_context_key_expr(CTX_HAS_SYMBOLS),
		primary = u32(base.Key_Code.Escape),
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			symbol_navigation_service_reset(symbol_navigation_service_get(services))
			return nil
		},
	})
}
