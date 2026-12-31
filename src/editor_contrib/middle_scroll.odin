// Ported from vscode/src/vs/editor/contrib/middleScroll/browser/{middleScroll.contribution.ts,middleScrollController.ts,middleScroll.css} (MIT)
//
// The observables of upstream are an explicit session: it starts with a middle click and scrolls on every animation frame.
package editor_contrib

import "core:time"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"

MIDDLE_SCROLL_CONTROLLER_ID :: "editor.contrib.middleScroll"

@(private = "file")
CSS :: `
.monaco-editor {
	.scroll-editor-on-middle-click-dot {
		cursor: all-scroll;
		position: absolute;
		z-index: 1;
		background-color: var(--vscode-editor-foreground, white);
		border: 1px solid var(--vscode-editor-background, black);
		opacity: 0.5;
		width: 5px;
		height: 5px;
		border-radius: 50%;
		transform: translate(-50%, -50%);

		&.hidden {
			display: none;
		}
	}

	&.scroll-editor-on-middle-click-editor * {
		cursor: all-scroll;
	}
}
`
@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-middle-scroll", CSS)}

@(private = "file")
THRESHOLD :: 5

@(private = "file")
Middle_Scroll_Controller :: struct {
	editor:        ^eb.Code_Editor,
	store:         base.Disposable_Store,
	// While the option is on and there is a model:
	dom_node:      ^dom.Element, // retained
	dot:           ^dom.Element, // owned
	on_mouse_down: base.Disposable,
	// The session:
	is_scrolling:  bool,
	session_store: base.Disposable_Store,
	initial:       [2]f64, // in the window
	mouse:         [2]f64,
	did_scroll:    bool,
	last_time:     time.Tick,
	frame:         base.Disposable,
	direction:     string, // static
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Middle_Scroll_Controller, editing_heap())
	c.editor = editor
	c.store.items.allocator = editing_heap()
	c.session_store.items.allocator = editing_heap()
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_configuration, c, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Scroll_On_Middle_Click] do update(cast(^Middle_Scroll_Controller)data)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_will_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		disable(cast(^Middle_Scroll_Controller)data)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		update(cast(^Middle_Scroll_Controller)data)
	}))
	update(c)
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Middle_Scroll_Controller)data
		disable(c)
		base.store_destroy(&c.store)
		base.store_destroy(&c.session_store)
		free(c, editing_heap())
	}}
}

@(private = "file")
disable :: proc(c: ^Middle_Scroll_Controller) {
	if c.dom_node == nil do return
	end_session(c)
	base.dispose(&c.on_mouse_down)
	dom.destroy(c.dot)
	dom.node_release(c.dom_node)
	c.dot, c.dom_node = nil, nil
}

@(private = "file")
update :: proc(c: ^Middle_Scroll_Controller) {
	disable(c)
	dom_node := eb.code_editor_get_dom_node(c.editor)
	if dom_node == nil || !eb.code_editor_get_options(c.editor).scroll_on_middle_click do return
	c.dom_node = dom.node_retain(dom_node)
	c.dot = dom.create_element(dom_node.doc, "div")
	dom.set_class_name(c.dot, "scroll-editor-on-middle-click-dot hidden")
	dom.append_child(dom_node, c.dot)
	c.on_mouse_down = base.subscribe(&c.editor.on_mouse_down, c, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		c := cast(^Middle_Scroll_Controller)data
		if c.is_scrolling {
			end_session(c)
			return
		}
		if !e.event.middle_button do return
		dom.stop_propagation(e.event.browser_event)
		dom.prevent_default(e.event.browser_event)
		start_session(c, {e.event.posx, e.event.posy})
	})
}

@(private = "file")
start_session :: proc(c: ^Middle_Scroll_Controller, position: [2]f64) {
	c.is_scrolling = true
	c.initial, c.mouse = position, position
	c.did_scroll = false
	c.last_time = time.tick_now()
	base.store_add(&c.session_store, dom.add_listener(c.dom_node.doc.window, .Mouse_Move, c, proc(data: rawptr, e: ^dom.Event) {
		c := cast(^Middle_Scroll_Controller)data
		c.mouse = {e.client_x, e.client_y}
		update_direction(c)
	}))
	base.store_add(&c.session_store, base.subscribe(&c.editor.on_mouse_up, c, proc(data: rawptr, _: eb.Editor_Mouse_Event) {
		c := cast(^Middle_Scroll_Controller)data
		// Only cancel session on release if the user scrolled during it
		if c.did_scroll do end_session(c)
	}))
	base.store_add(&c.session_store, base.subscribe(&c.editor.on_key_down, c, proc(data: rawptr, _: ^ui.Standard_Keyboard_Event) {
		end_session(cast(^Middle_Scroll_Controller)data)
	}))

	rect := dom.get_bounding_client_rect(c.dom_node)
	dom.style_set_px(c.dot, .Left, position.x - rect.x)
	dom.style_set_px(c.dot, .Top, position.y - rect.y)
	dom.remove_class(c.dot, "hidden")
	dom.add_class(c.dom_node, "scroll-editor-on-middle-click-editor")
	update_direction(c)
	on_frame(c, 0)
}

@(private = "file")
end_session :: proc(c: ^Middle_Scroll_Controller) {
	if !c.is_scrolling do return
	c.is_scrolling = false
	base.dispose(&c.frame)
	base.store_clear(&c.session_store)
	dom.add_class(c.dot, "hidden")
	dom.style_set_px(c.dot, .Left, 0)
	dom.style_set_px(c.dot, .Top, 0)
	dom.remove_class(c.dom_node, "scroll-editor-on-middle-click-editor")
}

// How far the mouse is outside of the threshold, per axis (`Point.withThreshold`).
@(private = "file")
mouse_delta :: proc(c: ^Middle_Scroll_Controller) -> [2]f64 {
	delta := c.mouse - c.initial
	for &v in delta {
		if v > THRESHOLD do v -= THRESHOLD
		else if v < -THRESHOLD do v += THRESHOLD
		else do v = 0
	}
	return delta
}

@(private = "file")
update_direction :: proc(c: ^Middle_Scroll_Controller) {
	names := [3][3]string{{"nw", "n", "ne"}, {"w", "", "e"}, {"sw", "s", "se"}}
	sign :: proc(v: f64) -> int {return 0 if v < 0 else (2 if v > 0 else 1)}
	delta := mouse_delta(c)
	dom.set_attribute(c.dom_node, "data-scroll-direction", names[sign(delta.y)][sign(delta.x)])
}

@(private = "file")
on_frame :: proc(data: rawptr, _: f64) {
	c := cast(^Middle_Scroll_Controller)data
	now := time.tick_now()
	frame_duration := time.duration_milliseconds(time.tick_diff(c.last_time, now))
	c.last_time = now
	// scroll by mouse delta every 32ms
	delta := mouse_delta(c) * (frame_duration / 32)
	c.frame = dom.request_animation_frame(c.dom_node.doc, c, on_frame)
	if delta == {} do return
	c.did_scroll = true
	eb.code_editor_set_scroll_position(c.editor, {
		scroll_left = eb.code_editor_get_scroll_left(c.editor) + delta.x,
		scroll_top  = eb.code_editor_get_scroll_top(c.editor) + delta.y,
	})
}

register_middle_scroll :: proc() {
	eb.register_editor_contribution(MIDDLE_SCROLL_CONTROLLER_ID, create, .Before_First_Interaction)
}
