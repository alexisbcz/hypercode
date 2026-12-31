// Ported from vscode/src/vs/editor/contrib/message/browser/messageController.ts (MIT)
//
// A short message in a bubble at a position of the editor. Other features use message_controller_get and
// message_controller_show_message; the message is copied.
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

MESSAGE_CONTROLLER_ID :: "editor.contrib.messageController"

MESSAGE_VISIBLE := platform.Raw_Context_Key {
	key           = "messageVisible",
	default_value = false,
	description   = "Whether the editor is currently showing an inline message",
}

Message_Controller :: struct {
	editor:             ^eb.Code_Editor,
	visible:            platform.Context_Key,
	message_widget:     ^Message_Widget,
	message_listeners:  base.Disposable_Store,
	fade_out:           base.Mutable_Disposable,
	blur_scheduler:     base.Run_Once_Scheduler,
	mouse_over_message: bool,
	position:           ec.Position,
	bounds:             Maybe(ec.Range),
}

@(private = "file")
Message_Widget :: struct {
	editor:     ^eb.Code_Editor,
	position:   ec.Position,
	dom_node:   ^dom.Element, // retained
	rendered:   ^pui.Rendered_Markdown,
	widget:     eb.Content_Widget,
	preference: [2]eb.Content_Widget_Position_Preference,
}

message_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Message_Controller {
	return cast(^Message_Controller)eb.code_editor_get_contribution(editor, MESSAGE_CONTROLLER_ID)
}

message_controller_is_visible :: proc(c: ^Message_Controller) -> bool {
	return platform.context_key_get_bool(c.visible)
}

message_controller_show_message :: proc(c: ^Message_Controller, message: ec.Documentation, position: ec.Position) {
	markdown, is_markdown := message.(base.Markdown_String)
	text := message.(string) or_else markdown.value
	ui.aria_alert(text)

	platform.context_key_set(c.visible, true)
	close_parts(c)
	c.position = position
	c.bounds = nil
	// A new message under the mouse announces itself with an enter event
	c.mouse_over_message = false

	rendered: ^pui.Rendered_Markdown
	if is_markdown {
		rendered = pui.render_markdown(c.editor.services, p2_doc(c.editor), markdown, {link_handler = {c, on_link}})
	}
	w := message_widget_create(c.editor, position, text, rendered)
	c.message_widget = w

	// Close on blur (debounced, to allow to tab into the message), cursor, model change, dispose
	store := &c.message_listeners
	p2_listen(store, eb.code_editor_on_did_blur_editor_text(c.editor), c, proc(data: rawptr, _: struct{}) {
		base.run_once_scheduler_schedule(&(^Message_Controller)(data).blur_scheduler)
	})
	p2_listen(store, &c.editor.on_did_change_cursor_position, c, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		message_controller_close_message(cast(^Message_Controller)data)
	})
	p2_listen(store, &c.editor.on_did_dispose, c, proc(data: rawptr, _: struct{}) {
		message_controller_close_message(cast(^Message_Controller)data)
	})
	p2_listen(store, &c.editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		message_controller_close_message(cast(^Message_Controller)data)
	})
	p2_dom_listen(store, w.dom_node, .Mouse_Enter, c, proc(data: rawptr, _: ^dom.Event) {(^Message_Controller)(data).mouse_over_message = true}, {capture = true})
	p2_dom_listen(store, w.dom_node, .Mouse_Leave, c, proc(data: rawptr, _: ^dom.Event) {(^Message_Controller)(data).mouse_over_message = false}, {capture = true})

	// Close on mouse move
	p2_listen(store, &c.editor.on_mouse_move, c, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		self := cast(^Message_Controller)data
		mouse, in_text := e.target.position.?
		if !in_text do return // outside the text area
		if bounds, ok := self.bounds.?; !ok {
			// Bounding box around the position and the first place of the mouse
			self.bounds = ec.range_create(self.position.line_number - 3, 1, mouse.line_number + 3, 1)
		} else if !ec.range_contains_position(bounds, mouse) {
			message_controller_close_message(self)
		}
	})
}

message_controller_close_message :: proc(c: ^Message_Controller) {
	platform.context_key_reset(c.visible)
	base.store_clear(&c.message_listeners)
	base.run_once_scheduler_cancel(&c.blur_scheduler)
	w := c.message_widget
	c.message_widget = nil
	if w != nil do base.mutable_disposable_set(&c.fade_out, fade_out(w))
}

// Without fading.
@(private = "file")
close_parts :: proc(c: ^Message_Controller) {
	w := c.message_widget
	c.message_widget = nil
	base.run_once_scheduler_cancel(&c.blur_scheduler)
	base.store_clear(&c.message_listeners)
	base.mutable_disposable_clear(&c.fade_out)
	if w != nil do message_widget_dispose(w)
}

@(private = "file")
on_link :: proc(data: rawptr, link: string, event: ^dom.Event) {
	c := cast(^Message_Controller)data
	w := c.message_widget
	if w == nil || w.rendered == nil do return
	// Closing gives up the widget, and the link with it
	target := base.text_clone(link, context.temp_allocator)
	services, is_trusted := c.editor.services, w.rendered.is_trusted
	if t, ok := is_trusted.(base.Markdown_String_Trusted_Options); ok {
		enabled := make([]string, len(t.enabled_commands), context.temp_allocator)
		for command, i in t.enabled_commands do enabled[i] = base.text_clone(command, context.temp_allocator)
		is_trusted = base.Markdown_String_Trusted_Options{enabled}
	}
	message_controller_close_message(c)
	base.promise_release(pui.open_link_from_markdown(services, target, is_trusted))
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Message_Controller)
	c.editor = editor
	c.visible = platform.raw_context_key_bind_to(MESSAGE_VISIBLE, editor.context_key_service)
	base.run_once_scheduler_init(&c.blur_scheduler, c, proc(data: rawptr) {
		self := cast(^Message_Controller)data
		if self.mouse_over_message do return // override when mouse over message
		if self.message_widget != nil && ui.is_ancestor(ui.get_active_element(p2_doc(self.editor)), self.message_widget.dom_node) {
			return // override when focus is inside the message
		}
		message_controller_close_message(self)
	}, 0)
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Message_Controller)data
		close_parts(self)
		base.store_destroy(&self.message_listeners)
		base.mutable_disposable_destroy(&self.fade_out)
		base.run_once_scheduler_destroy(&self.blur_scheduler)
		platform.context_key_reset(self.visible)
		p2_free_later(self)
	}}
}

// ---- the widget ----

@(private = "file")
message_widget_create :: proc(editor: ^eb.Code_Editor, position: ec.Position, text: string, rendered: ^pui.Rendered_Markdown) -> ^Message_Widget {
	eb.code_editor_reveal_lines_in_center_if_outside_viewport(editor, position.line_number, position.line_number, .Smooth)
	w := p2_new(Message_Widget)
	w.editor, w.position, w.rendered = editor, position, rendered
	w.preference = {.Above, .Below}
	doc := p2_doc(editor)
	w.dom_node = dom.node_retain(ui.emmet(doc, ".monaco-editor-overlaymessage"))
	dom.style_set_px(w.dom_node, .Margin_Left, -6)
	ui.append_emmet(w.dom_node, ".anchor.top")
	message := ui.append_emmet(w.dom_node, "div")
	if rendered == nil {
		dom.add_class(message, "message")
		dom.set_text_utf8(message, text)
	} else {
		dom.add_class(rendered.view.element, "message")
		dom.append_child(message, rendered.view.element)
	}
	ui.append_emmet(w.dom_node, ".anchor.below")

	w.widget = {
		data = w,
		allow_editor_overflow = true,
		get_id = proc(data: rawptr) -> string {return "messageoverlay"},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (^Message_Widget)(data).dom_node},
		get_position = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			self := cast(^Message_Widget)data
			return eb.Content_Widget_Position{position = self.position, preference = self.preference[:], position_affinity = .Right}
		},
		after_render = proc(data: rawptr, position: Maybe(eb.Content_Widget_Position_Preference), _: Maybe(eb.Content_Widget_Rendered_Coordinate)) {
			dom.toggle_class((^Message_Widget)(data).dom_node, "below", position == .Below)
		},
	}
	eb.code_editor_add_content_widget(editor, &w.widget)
	dom.add_class(w.dom_node, "fadeIn")
	return w
}

@(private = "file")
message_widget_dispose :: proc(w: ^Message_Widget) {
	eb.code_editor_remove_content_widget(w.editor, &w.widget)
	if w.rendered != nil do pui.rendered_markdown_destroy(w.rendered)
	p2_release_node(&w.dom_node)
	p2_free_later(w)
}

@(private = "file")
Fade_Out :: struct {
	widget:    ^Message_Widget,
	timer:     base.Timer,
	animation: base.Disposable,
}

// The widget goes away when the animation ends, after 110 ms, or with the result. The latter may be disposed afterwards too, so the
// state stays until then.
@(private = "file")
fade_out :: proc(w: ^Message_Widget) -> base.Disposable {
	f := p2_new(Fade_Out)
	f.widget = w
	f.animation = dom.add_listener(w.dom_node, .Animation_End, f, proc(data: rawptr, _: ^dom.Event) {fade_out_finish(cast(^Fade_Out)data)})
	f.timer = base.set_timeout(110, f, proc(data: rawptr) {
		self := cast(^Fade_Out)data
		self.timer = {}
		fade_out_finish(self)
	})
	dom.add_class(w.dom_node, "fadeOut")
	return base.to_disposable(f, proc(data: rawptr) {
		self := cast(^Fade_Out)data
		fade_out_finish(self)
		p2_free_later(self)
	})
}

@(private = "file")
fade_out_finish :: proc(f: ^Fade_Out) {
	w := f.widget
	if w == nil do return
	f.widget = nil
	base.dispose(&f.animation)
	if f.timer != {} do base.clear_timeout(f.timer)
	f.timer = {}
	message_widget_dispose(w)
}

register_message :: proc() {
	platform.register_raw_context_keys(&MESSAGE_VISIBLE)
	eb.register_editor_command({
		id = "leaveEditorMessage",
		precondition = platform.raw_context_key_expr(MESSAGE_VISIBLE),
		kb_opts = {{weight = P2_WEIGHT + 30, primary = u32(base.Key_Code.Escape)}},
	}, nil, proc(data: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := message_controller_get(editor); c != nil do message_controller_close_message(c)
		return nil
	})
	eb.register_editor_contribution(MESSAGE_CONTROLLER_ID, create, .Lazy)
}
