// Ported from vscode/src/vs/editor/contrib/hover/browser/glyphHoverController.ts (MIT)
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"

GLYPH_HOVER_CONTROLLER_ID :: "editor.contrib.marginHover"

Glyph_Hover_Controller :: struct {
	editor:                                         ^eb.Code_Editor,
	should_keep_open_on_editor_mouse_move_or_leave: bool,

	// The rest is private.
	store:                                          base.Disposable_Store,
	listeners:                                      base.Disposable_Store,
	glyph_widget:                                   ^Glyph_Hover_Widget, // nil before the first hover
	mouse_move_event:                               P2_Kept_Mouse_Event,
	settings:                                       Hover_Settings,
}

glyph_hover_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Glyph_Hover_Controller {
	return cast(^Glyph_Hover_Controller)eb.code_editor_get_contribution(editor, GLYPH_HOVER_CONTROLLER_ID)
}

glyph_hover_controller_hide_glyph_hover :: proc(c: ^Glyph_Hover_Controller) {
	if c.glyph_widget != nil do glyph_hover_widget_hide(c.glyph_widget)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Glyph_Hover_Controller)
	c.editor = editor
	hook_listeners(c)
	p2_listen(&c.store, &editor.on_did_change_configuration, c, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Hover] do hook_listeners(cast(^Glyph_Hover_Controller)data)
	})
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Glyph_Hover_Controller)data
		base.store_destroy(&self.store)
		base.store_destroy(&self.listeners)
		p2_kept_mouse_event_clear(&self.mouse_move_event)
		if self.glyph_widget != nil do glyph_hover_widget_destroy(self.glyph_widget)
		self.glyph_widget = nil
		p2_free_later(self)
	}}
}

@(private = "file")
hook_listeners :: proc(c: ^Glyph_Hover_Controller) {
	base.store_clear(&c.listeners)
	options := eb.code_editor_get_options(c.editor).hover
	c.settings = {options.enabled, options.sticky, options.hiding_delay}
	l, e := &c.listeners, c.editor
	if options.enabled != .Off {
		p2_listen(l, &e.on_mouse_down, c, proc(data: rawptr, event: eb.Editor_Mouse_Event) {
			self := cast(^Glyph_Hover_Controller)data
			if !is_mouse_on_widget(self, event.event) do glyph_hover_controller_hide_glyph_hover(self)
		})
	}
	p2_listen(l, &e.on_mouse_move, c, proc(data: rawptr, event: eb.Editor_Mouse_Event) {
		self := cast(^Glyph_Hover_Controller)data
		if self.should_keep_open_on_editor_mouse_move_or_leave do return
		p2_kept_mouse_event_set(&self.mouse_move_event, event)
		if self.settings.sticky && is_mouse_on_widget(self, event.event) do return
		// Show it, or hide it
		moved := event
		if should_show_hover(self.settings.enabled, eb.code_editor_get_options(self.editor).multi_cursor_modifier, moved.event) && try_show(self, &moved) do return
		glyph_hover_controller_hide_glyph_hover(self)
	})
	p2_listen(l, &e.on_key_down, c, proc(data: rawptr, event: ^ui.Standard_Keyboard_Event) {
		self := cast(^Glyph_Hover_Controller)data
		if !eb.code_editor_has_model(self.editor) do return
		modifier := eb.code_editor_get_options(self.editor).multi_cursor_modifier
		if self.settings.enabled == .On_Keyboard_Modifier && is_trigger_modifier_pressed(modifier, event.ctrl_key, event.meta_key, event.alt_key) && self.mouse_move_event.is_set {
			if mouse, ok := p2_kept_mouse_event_get(&self.mouse_move_event, self.editor); ok do try_show(self, &mouse)
			return
		}
		// Do not hide the hover when a modifier key is pressed
		if !base.is_modifier_key(event.key_code) do glyph_hover_controller_hide_glyph_hover(self)
	})
	p2_listen(l, &e.on_mouse_leave, c, proc(data: rawptr, event: eb.Partial_Editor_Mouse_Event) {
		self := cast(^Glyph_Hover_Controller)data
		if self.should_keep_open_on_editor_mouse_move_or_leave do return
		p2_kept_mouse_event_clear(&self.mouse_move_event)
		if !is_mouse_on_widget(self, event.event) do glyph_hover_controller_hide_glyph_hover(self)
	})
	p2_listen(l, &e.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		self := cast(^Glyph_Hover_Controller)data
		p2_kept_mouse_event_clear(&self.mouse_move_event)
		glyph_hover_controller_hide_glyph_hover(self)
	})
	p2_listen(l, &e.on_did_change_model_content, c, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		p2_kept_mouse_event_clear(&(^Glyph_Hover_Controller)(data).mouse_move_event)
	})
	p2_listen(l, &e.on_did_scroll_change, c, proc(data: rawptr, event: ec.Scroll_Event) {
		if event.scroll_top_changed || event.scroll_left_changed do glyph_hover_controller_hide_glyph_hover(cast(^Glyph_Hover_Controller)data)
	})
}

@(private = "file")
is_mouse_on_widget :: proc(c: ^Glyph_Hover_Controller, event: ^ui.Standard_Mouse_Event) -> bool {
	return c.glyph_widget != nil && is_mouse_position_within_element(c.glyph_widget.hover.container_dom_node, event.posx, event.posy)
}

@(private = "file")
try_show :: proc(c: ^Glyph_Hover_Controller, e: ^eb.Editor_Mouse_Event) -> bool {
	if c.glyph_widget == nil do c.glyph_widget = glyph_hover_widget_create(c.editor)
	return glyph_hover_widget_shows_or_will_show(c.glyph_widget, e)
}

@(private)
register_glyph_hover_controller :: proc() {
	eb.register_editor_contribution(GLYPH_HOVER_CONTROLLER_ID, create, .Before_First_Interaction)
}
