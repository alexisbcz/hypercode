// Ported from vscode/src/vs/platform/history/browser/contextScopedHistoryWidget.ts (MIT)
// Inputs whose history follows the commands history.showPrevious and history.showNext. The commands are in `platform`.
package platform_ui

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// Makes the arrow keys walk through the history of a widget. Its owner may disable them with `navigation`.
History_Widget_Scope :: struct {
	context_keys:   ^platform.Context_Key_Service, // scoped to the element
	using navigation: ^platform.History_Navigation_Context,
	store:          base.Disposable_Store,
}

// Destroy the scope before the widget.
history_widget_scope_init :: proc(s: ^History_Widget_Scope, parent: ^platform.Context_Key_Service, widget: base_ui.History_Navigation_Widget) {
	s.store.items.allocator = heap()
	s.context_keys = platform.context_key_service_create_scoped(parent, widget.element)
	s.navigation = platform.history_navigation_context_create(
		s.context_keys,
		{widget.data, widget.show_previous_value, widget.show_next_value},
		base_ui.is_active_element(widget.element),
	)
	base.store_add(&s.store, base.subscribe(widget.on_did_focus, s.navigation, proc(data: rawptr, _: struct{}) {
		platform.history_navigation_context_set_focused((^platform.History_Navigation_Context)(data), true)
	}))
	base.store_add(&s.store, base.subscribe(widget.on_did_blur, s.navigation, proc(data: rawptr, _: struct{}) {
		platform.history_navigation_context_set_focused((^platform.History_Navigation_Context)(data), false)
	}))
}

history_widget_scope_destroy :: proc(s: ^History_Widget_Scope) {
	if s.context_keys == nil do return
	base.store_destroy(&s.store)
	platform.history_navigation_context_destroy(s.navigation)
	platform.context_key_service_destroy(s.context_keys)
	s^ = {}
}

Context_Scoped_History_Input_Box :: struct {
	input: ^base_ui.History_Input_Box,
	scope: History_Widget_Scope,
}

context_scoped_history_input_box_create :: proc(
	context_keys: ^platform.Context_Key_Service,
	container: ^dom.Element,
	provider: Maybe(base_ui.Context_View_Provider),
	options: base_ui.Input_Options,
) -> ^Context_Scoped_History_Input_Box {
	b := make_new(Context_Scoped_History_Input_Box)
	b.input = base_ui.history_input_box_create(container, provider, options)
	history_widget_scope_init(&b.scope, context_keys, base_ui.history_input_box_navigation_widget(b.input))
	return b
}

context_scoped_history_input_box_destroy :: proc(b: ^Context_Scoped_History_Input_Box) {
	if b == nil do return
	history_widget_scope_destroy(&b.scope)
	base_ui.history_input_box_destroy(b.input)
	free_later(b)
}

Context_Scoped_Find_Input :: struct {
	input: ^base_ui.Find_Input,
	scope: History_Widget_Scope,
}

context_scoped_find_input_create :: proc(
	context_keys: ^platform.Context_Key_Service,
	doc: ^dom.Document,
	parent: ^dom.Element,
	provider: Maybe(base_ui.Context_View_Provider),
	options: base_ui.Find_Input_Options,
) -> ^Context_Scoped_Find_Input {
	f := make_new(Context_Scoped_Find_Input)
	f.input = base_ui.find_input_create(doc, parent, provider, options)
	history_widget_scope_init(&f.scope, context_keys, base_ui.history_input_box_navigation_widget(f.input.input_box))
	return f
}

context_scoped_find_input_destroy :: proc(f: ^Context_Scoped_Find_Input) {
	if f == nil do return
	history_widget_scope_destroy(&f.scope)
	base_ui.find_input_destroy(f.input)
	free_later(f)
}

Context_Scoped_Replace_Input :: struct {
	input: ^base_ui.Replace_Input,
	scope: History_Widget_Scope,
}

context_scoped_replace_input_create :: proc(
	context_keys: ^platform.Context_Key_Service,
	doc: ^dom.Document,
	parent: ^dom.Element,
	provider: Maybe(base_ui.Context_View_Provider),
	options: base_ui.Replace_Input_Options,
	show_replace_options := false,
) -> ^Context_Scoped_Replace_Input {
	r := make_new(Context_Scoped_Replace_Input)
	r.input = base_ui.replace_input_create(doc, parent, provider, show_replace_options, options)
	history_widget_scope_init(&r.scope, context_keys, base_ui.history_input_box_navigation_widget(r.input.input_box))
	return r
}

context_scoped_replace_input_destroy :: proc(r: ^Context_Scoped_Replace_Input) {
	if r == nil do return
	history_widget_scope_destroy(&r.scope)
	base_ui.replace_input_destroy(r.input)
	free_later(r)
}
