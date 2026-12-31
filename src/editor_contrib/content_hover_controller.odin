// Ported from vscode/src/vs/editor/contrib/hover/browser/contentHoverController.ts (MIT)
//
// Without upstream's check for the drop down of inline completions.
package editor_contrib

import "base:runtime"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

CONTENT_HOVER_CONTROLLER_ID :: "editor.contrib.contentHover"

@(private)
Hover_Settings :: struct {
	enabled:      ec.Hover_Enabled,
	sticky:       bool,
	hiding_delay: int,
}

Content_Hover_Controller :: struct {
	editor:                                         ^eb.Code_Editor,
	on_hover_contents_changed:                      base.Emitter(struct{}),
	should_keep_open_on_editor_mouse_move_or_leave: bool,

	// The rest is private.
	store:                                          base.Disposable_Store,
	listeners:                                      base.Disposable_Store,
	content_widget:                                 ^Content_Hover_Widget_Wrapper, // nil before the first hover
	mouse_move_event:                               P2_Kept_Mouse_Event,
	react_to_mouse_move:                            base.Run_Once_Scheduler,
	settings:                                       Hover_Settings,
	is_mouse_down:                                  bool,
	ignore_mouse_events:                            bool,
}

content_hover_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Content_Hover_Controller {
	return cast(^Content_Hover_Controller)eb.code_editor_get_contribution(editor, CONTENT_HOVER_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Content_Hover_Controller)
	c.editor = editor
	base.run_once_scheduler_init(&c.react_to_mouse_move, c, proc(data: rawptr) {
		self := cast(^Content_Hover_Controller)data
		if e, ok := p2_kept_mouse_event_get(&self.mouse_move_event, self.editor); ok do react_to_editor_mouse_move(self, &e)
	}, 0)
	if menus := platform.services_get(editor.services, pui.Context_Menu_Service); menus != nil {
		p2_listen(&c.store, &menus.on_did_show_context_menu, c, proc(data: rawptr, _: struct{}) {
			self := cast(^Content_Hover_Controller)data
			content_hover_controller_hide_content_hover(self)
			self.ignore_mouse_events = true
		})
		p2_listen(&c.store, &menus.on_did_hide_context_menu, c, proc(data: rawptr, _: struct{}) {
			(^Content_Hover_Controller)(data).ignore_mouse_events = false
		})
	}
	hook_listeners(c)
	p2_listen(&c.store, &editor.on_did_change_configuration, c, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Hover] do hook_listeners(cast(^Content_Hover_Controller)data)
	})
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Content_Hover_Controller)data
		base.store_destroy(&self.store)
		base.store_destroy(&self.listeners)
		base.run_once_scheduler_destroy(&self.react_to_mouse_move)
		p2_kept_mouse_event_clear(&self.mouse_move_event)
		if self.content_widget != nil do content_hover_widget_wrapper_destroy(self.content_widget)
		self.content_widget = nil
		base.emitter_destroy(&self.on_hover_contents_changed)
		p2_free_later(self)
	}}
}

@(private = "file")
hook_listeners :: proc(c: ^Content_Hover_Controller) {
	base.store_clear(&c.listeners)
	options := eb.code_editor_get_options(c.editor).hover
	c.settings = {options.enabled, options.sticky, options.hiding_delay}
	if options.enabled == .Off do cancel_scheduler_and_hide(c)
	l, e := &c.listeners, c.editor
	p2_listen(l, &e.on_mouse_down, c, on_editor_mouse_down)
	p2_listen(l, &e.on_mouse_up, c, proc(data: rawptr, _: eb.Editor_Mouse_Event) {
		self := cast(^Content_Hover_Controller)data
		if !self.ignore_mouse_events do self.is_mouse_down = false
	})
	p2_listen(l, &e.on_mouse_move, c, on_editor_mouse_move)
	p2_listen(l, &e.on_key_down, c, on_key_down)
	p2_listen(l, &e.on_mouse_leave, c, on_editor_mouse_leave)
	p2_listen(l, &e.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {cancel_scheduler_and_hide(cast(^Content_Hover_Controller)data)})
	p2_listen(l, &e.on_did_change_model_content, c, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {cancel_scheduler(cast(^Content_Hover_Controller)data)})
	p2_listen(l, &e.on_did_scroll_change, c, proc(data: rawptr, event: ec.Scroll_Event) {
		self := cast(^Content_Hover_Controller)data
		if self.ignore_mouse_events do return
		if event.scroll_top_changed || event.scroll_left_changed do content_hover_controller_hide_content_hover(self)
	})
}

@(private = "file")
cancel_scheduler :: proc(c: ^Content_Hover_Controller) {
	p2_kept_mouse_event_clear(&c.mouse_move_event)
	base.run_once_scheduler_cancel(&c.react_to_mouse_move)
}

@(private = "file")
cancel_scheduler_and_hide :: proc(c: ^Content_Hover_Controller) {
	cancel_scheduler(c)
	content_hover_controller_hide_content_hover(c)
}

@(private = "file")
on_editor_mouse_down :: proc(data: rawptr, e: eb.Editor_Mouse_Event) {
	c := cast(^Content_Hover_Controller)data
	if c.ignore_mouse_events do return
	c.is_mouse_down = true
	if !should_keep_hover_widget_visible(c, e.event, e.target) do content_hover_controller_hide_content_hover(c)
}

@(private = "file")
should_keep_hover_widget_visible :: proc(c: ^Content_Hover_Controller, event: ^ui.Standard_Mouse_Event, target: Maybe(eb.Mouse_Target)) -> bool {
	if is_mouse_on_content_hover_widget(c, event) do return true
	if c.content_widget != nil && c.content_widget.widget.is_resizing do return true
	t, ok := target.?
	return ok && is_on_color_decorator(t)
}

@(private = "file")
is_mouse_on_content_hover_widget :: proc(c: ^Content_Hover_Controller, event: ^ui.Standard_Mouse_Event) -> bool {
	if c.content_widget == nil do return false
	node := content_hover_widget_get_dom_node(c.content_widget.widget)
	if !dom.is_connected(node) do return false
	return content_hover_widget_wrapper_contains_node(c.content_widget, event.target) || is_mouse_position_within_element(node, event.posx, event.posy)
}

@(private = "file")
on_editor_mouse_leave :: proc(data: rawptr, e: eb.Partial_Editor_Mouse_Event) {
	c := cast(^Content_Hover_Controller)data
	if c.ignore_mouse_events || c.should_keep_open_on_editor_mouse_move_or_leave do return
	cancel_scheduler(c)
	if c.content_widget != nil && e.event.browser_event != nil && content_hover_widget_wrapper_contains_node(c.content_widget, e.event.browser_event.related_target) do return
	if should_keep_hover_widget_visible(c, e.event, e.target) do return
	content_hover_controller_hide_content_hover(c)
}

@(private = "file")
should_keep_current_hover :: proc(c: ^Content_Hover_Controller, e: ^eb.Editor_Mouse_Event) -> bool {
	w := c.content_widget
	if w == nil do return false
	if c.should_keep_open_on_editor_mouse_move_or_leave || content_hover_widget_is_focused(w.widget) || w.widget.is_resizing do return true
	if c.settings.sticky && w.rendered != nil && w.rendered.source == .Keyboard do return true

	is_mouse_on_widget := is_mouse_on_content_hover_widget(c, e.event)
	if c.settings.sticky && is_mouse_on_widget do return true
	if w.rendered != nil && rendered_content_hover_is_color_picker_visible(w.rendered) {
		// Keep the hover open while the mouse is over the decorator that opened the picker
		if is_mouse_on_widget || c.is_mouse_down do return true
		if range, ok := rendered_content_hover_get_color_picker_range(w.rendered).?; ok && is_on_color_decorator_of(e.target, range) do return true
	}
	// Text of the hover is selected
	doc := p2_doc(c.editor)
	return c.settings.sticky && content_hover_widget_wrapper_contains_node(w, dom.active_element(doc)) && !dom.selection_is_collapsed(doc)
}

@(private = "file")
on_editor_mouse_move :: proc(data: rawptr, event: eb.Editor_Mouse_Event) {
	c := cast(^Content_Hover_Controller)data
	if c.ignore_mouse_events do return
	e := event
	// Dragging to select text, started outside of the hover: do not cover the selection
	if c.is_mouse_down && !should_keep_hover_widget_visible(c, e.event, e.target) {
		cancel_scheduler_and_hide(c)
		return
	}
	p2_kept_mouse_event_set(&c.mouse_move_event, e)
	if should_keep_current_hover(c, &e) {
		base.run_once_scheduler_cancel(&c.react_to_mouse_move)
		return
	}
	// If the mouse is not over the widget, and if sticky is on, give it a grace period before reacting to the mouse event
	is_visible := c.content_widget != nil && content_hover_widget_is_visible(c.content_widget.widget)
	if is_visible && c.settings.sticky && c.settings.hiding_delay > 0 {
		if !base.run_once_scheduler_is_scheduled(&c.react_to_mouse_move) do base.run_once_scheduler_schedule(&c.react_to_mouse_move, f64(c.settings.hiding_delay))
		return
	}
	react_to_editor_mouse_move(c, &e)
}

@(private = "file")
react_to_editor_mouse_move :: proc(c: ^Content_Hover_Controller, e: ^eb.Editor_Mouse_Event) {
	if should_show_hover(c.settings.enabled, eb.code_editor_get_options(c.editor).multi_cursor_modifier, e.event) {
		if content_hover_widget_wrapper_shows_or_will_show(get_or_create_content_widget(c), e) do return
	}
	content_hover_controller_hide_content_hover(c)
}

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
	c := cast(^Content_Hover_Controller)data
	w := c.content_widget
	if c.ignore_mouse_events || w == nil do return
	modifier := eb.code_editor_get_options(c.editor).multi_cursor_modifier
	if c.settings.enabled == .On_Keyboard_Modifier && is_trigger_modifier_pressed(modifier, e.ctrl_key, e.meta_key, e.alt_key) && c.mouse_move_event.is_set {
		if !content_hover_widget_is_visible(w.widget) {
			if event, ok := p2_kept_mouse_event_get(&c.mouse_move_event, c.editor); ok do content_hover_widget_wrapper_shows_or_will_show(w, &event)
		}
		return
	}
	if is_potential_keyboard_shortcut(c, e) || base.is_modifier_key(e.key_code) do return
	if content_hover_widget_is_focused(w.widget) && e.key_code == .Tab do return
	content_hover_controller_hide_content_hover(c)
}

@(private = "file")
is_potential_keyboard_shortcut :: proc(c: ^Content_Hover_Controller, e: ^ui.Standard_Keyboard_Event) -> bool {
	keybindings := c.editor.services.keybindings
	if !eb.code_editor_has_model(c.editor) || keybindings == nil do return false
	resolved := platform.keybinding_service_soft_dispatch(keybindings, p2_platform_keyboard_event(e), eb.code_editor_get_dom_node(c.editor))
	#partial switch resolved.kind {
	case .More_Chords_Needed: return true
	case .Kb_Found:
		switch resolved.command_id {
		case SHOW_OR_FOCUS_HOVER_ACTION_ID, INCREASE_HOVER_VERBOSITY_ACTION_ID, DECREASE_HOVER_VERBOSITY_ACTION_ID:
			return content_hover_widget_is_visible(c.content_widget.widget)
		}
	}
	return false
}

@(private = "file")
get_or_create_content_widget :: proc(c: ^Content_Hover_Controller) -> ^Content_Hover_Widget_Wrapper {
	if c.content_widget == nil {
		c.content_widget = content_hover_widget_wrapper_create(c.editor)
		base.subscribe(&c.content_widget.on_contents_changed, c, proc(data: rawptr, _: struct{}) {
			base.fire(&(^Content_Hover_Controller)(data).on_hover_contents_changed, struct{}{})
		})
	}
	return c.content_widget
}

// ---- for other features ----

content_hover_controller_hide_content_hover :: proc(c: ^Content_Hover_Controller) {
	if c.content_widget != nil do content_hover_widget_wrapper_hide(c.content_widget)
}

// Cancels pending and visible hovers when the editor is hidden.
content_hover_controller_cancel :: proc(c: ^Content_Hover_Controller) {cancel_scheduler_and_hide(c)}

content_hover_controller_show_content_hover :: proc(c: ^Content_Hover_Controller, range: ec.Range, mode: Hover_Start_Mode, source: Hover_Start_Source, focus: bool) {
	content_hover_widget_wrapper_start_showing_at_range(get_or_create_content_widget(c), range, mode, source, focus)
}

// -1 = none
content_hover_controller_focused_hover_part_index :: proc(c: ^Content_Hover_Controller) -> int {
	w := c.content_widget
	return w.rendered.focused_hover_part_index if w != nil && w.rendered != nil else -1
}

content_hover_controller_supports_verbosity_action :: proc(c: ^Content_Hover_Controller, index: int, action: ec.Hover_Verbosity_Action) -> bool {
	w := c.content_widget
	return w != nil && w.rendered != nil && rendered_content_hover_supports_verbosity(w.rendered, index, action)
}

// index -1: all Markdown hovers
content_hover_controller_update_verbosity_level :: proc(c: ^Content_Hover_Controller, action: ec.Hover_Verbosity_Action, index: int, focus := false) {
	w := c.content_widget
	if w != nil && w.rendered != nil do rendered_content_hover_update_verbosity(w.rendered, action, index, focus)
}

content_hover_controller_focus :: proc(c: ^Content_Hover_Controller) {
	if c.content_widget != nil do content_hover_widget_wrapper_focus(c.content_widget)
}

content_hover_controller_focus_hover_part :: proc(c: ^Content_Hover_Controller, index: int) {
	if c.content_widget != nil && c.content_widget.rendered != nil do rendered_content_hover_focus_part(c.content_widget.rendered, index)
}

@(private)
content_hover_controller_scroll :: proc(c: ^Content_Hover_Controller, to: Hover_Scroll) {
	if c.content_widget != nil do content_hover_widget_scroll(c.content_widget.widget, to)
}

// The text of the hover; "" without one.
content_hover_controller_get_widget_content :: proc(c: ^Content_Hover_Controller, allocator := context.allocator) -> string {
	if c.content_widget == nil do return p2_utf8("", allocator)
	return base.utf16_to_string(dom.text_content(content_hover_widget_get_dom_node(c.content_widget.widget), context.temp_allocator), allocator)
}

content_hover_controller_get_accessible_widget_content :: proc(c: ^Content_Hover_Controller, allocator := context.allocator) -> string {
	if c.content_widget == nil || c.content_widget.rendered == nil do return p2_utf8("", allocator)
	return rendered_content_hover_get_accessible_content(c.content_widget.rendered, allocator)
}

content_hover_controller_get_accessible_widget_content_at :: proc(c: ^Content_Hover_Controller, index: int, allocator := context.allocator) -> string {
	if c.content_widget == nil || c.content_widget.rendered == nil do return p2_utf8("", allocator)
	return rendered_content_hover_get_accessible_content_at(c.content_widget.rendered, index, allocator)
}

content_hover_controller_is_color_picker_visible :: proc(c: ^Content_Hover_Controller) -> bool {
	w := c.content_widget
	return w != nil && w.rendered != nil && rendered_content_hover_is_color_picker_visible(w.rendered)
}

content_hover_controller_is_hover_visible :: proc(c: ^Content_Hover_Controller) -> bool {
	return c.content_widget != nil && content_hover_widget_is_visible(c.content_widget.widget)
}

@(private)
register_content_hover_controller :: proc() {
	eb.register_editor_contribution(CONTENT_HOVER_CONTROLLER_ID, create, .Before_First_Interaction)
}
