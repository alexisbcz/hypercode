// Ported from vscode/src/vs/platform/history/browser/{contextScopedHistoryWidget,historyWidgetKeybindingHint}.ts (MIT)
package platform

import "core:slice"
import "hc:base"

suggest_widget_visible := Raw_Context_Key{key = "suggestWidgetVisible", default_value = false, description = "Whether suggestion are visible"}
history_navigation_widget_focus := Raw_Context_Key{key = "historyNavigationWidgetFocus", default_value = false}
history_navigation_forwards_enabled := Raw_Context_Key{key = "historyNavigationForwardsEnabled", default_value = true}
history_navigation_backwards_enabled := Raw_Context_Key{key = "historyNavigationBackwardsEnabled", default_value = true}

// An input that remembers its values. The owner calls history_navigation_context_set_focused from its focus and blur events.
History_Navigation_Widget :: struct {
	data:                rawptr,
	show_previous_value: proc(data: rawptr),
	show_next_value:     proc(data: rawptr),
}

History_Navigation_Context :: struct {
	widget:                History_Navigation_Widget,
	focus:                 Context_Key,
	forwards_enablement:   Context_Key,
	backwards_enablement:  Context_Key,
}

@(private = "file")
last_focused_widget: ^History_Navigation_Context
@(private = "file")
widgets: [dynamic]^History_Navigation_Context

// `scoped` is a context key service for the element of the widget. Owned by the caller; destroy it before `scoped`.
history_navigation_context_create :: proc(scoped: ^Context_Key_Service, widget: History_Navigation_Widget, is_focused := false) -> ^History_Navigation_Context {
	for other in widgets do assert(other.widget.data != widget.data, "Cannot register the same widget multiple times")
	if widgets.allocator.procedure == nil do widgets.allocator = heap()
	c := new(History_Navigation_Context, heap())
	c.widget = widget
	c.focus = raw_context_key_bind_to(history_navigation_widget_focus, scoped)
	c.forwards_enablement = raw_context_key_bind_to(history_navigation_forwards_enabled, scoped)
	c.backwards_enablement = raw_context_key_bind_to(history_navigation_backwards_enabled, scoped)
	append(&widgets, c)
	if is_focused do history_navigation_context_set_focused(c, true)
	return c
}

history_navigation_context_destroy :: proc(c: ^History_Navigation_Context) {
	if i, ok := slice.linear_search(widgets[:], c); ok do ordered_remove(&widgets, i)
	history_navigation_context_set_focused(c, false)
	free(c, heap())
}

history_navigation_context_set_focused :: proc(c: ^History_Navigation_Context, focused: bool) {
	context_key_set(c.focus, focused)
	if focused do last_focused_widget = c
	else if last_focused_widget == c do last_focused_widget = nil
}

@(private)
history_shutdown :: proc() {
	delete(widgets)
	widgets = {}
	last_focused_widget = nil
}

// The commands history.showPrevious and history.showNext, with their keys. Call once at startup.
register_history_navigation :: proc() {
	register_raw_context_keys(&suggest_widget_visible, &history_navigation_widget_focus, &history_navigation_forwards_enabled, &history_navigation_backwards_enabled)
	_ = register_command_and_keybinding_rule({
		rule = {
			id        = "history.showPrevious",
			weight    = int(Keybinding_Weight.Workbench_Contrib),
			when_     = context_key_expr_and(
				raw_context_key_expr(history_navigation_widget_focus),
				raw_context_key_is_equal_to(history_navigation_backwards_enabled, true),
				raw_context_key_is_equal_to(suggest_widget_visible, false),
			),
			primary   = u32(base.Key_Code.Up_Arrow),
			secondary = {base.KEY_MOD_ALT | u32(base.Key_Code.Up_Arrow)},
		},
		handler = proc(_: rawptr, _: ^Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if c := last_focused_widget; c != nil do c.widget.show_previous_value(c.widget.data)
			return nil
		},
	})
	_ = register_command_and_keybinding_rule({
		rule = {
			id        = "history.showNext",
			weight    = int(Keybinding_Weight.Workbench_Contrib),
			when_     = context_key_expr_and(
				raw_context_key_expr(history_navigation_widget_focus),
				raw_context_key_is_equal_to(history_navigation_forwards_enabled, true),
				raw_context_key_is_equal_to(suggest_widget_visible, false),
			),
			primary   = u32(base.Key_Code.Down_Arrow),
			secondary = {base.KEY_MOD_ALT | u32(base.Key_Code.Down_Arrow)},
		},
		handler = proc(_: rawptr, _: ^Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if c := last_focused_widget; c != nil do c.widget.show_next_value(c.widget.data)
			return nil
		},
	})
}

// Whether to tell the user that the arrow keys walk through the history.
show_history_keybinding_hint :: proc(s: ^Keybinding_Service) -> bool {
	is_key :: proc(service: ^Keybinding_Service, command, label: string) -> bool {
		keybinding, ok := keybinding_service_lookup_keybinding(service, command).?
		return ok && (keybinding.get_user_settings_label(keybinding.data, context.temp_allocator).? or_else "") == label
	}
	return is_key(s, "history.showPrevious", "up") && is_key(s, "history.showNext", "down")
}
