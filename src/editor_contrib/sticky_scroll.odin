// Ported from vscode/src/vs/editor/contrib/stickyScroll/browser/{stickyScrollController.ts,stickyScrollActions.ts,stickyScrollContribution.ts} (MIT)
package editor_contrib

import "core:math"
import "core:slice"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

STICKY_SCROLL_CONTROLLER_ID :: "store.contrib.stickyScrollController"

Sticky_Scroll_Controller :: struct {
	widget:                       ^Sticky_Scroll_Widget, // its height and on_did_change_height are public
	candidates:                   ^Sticky_Line_Candidate_Provider,
	// The rest is private.
	editor:                       ^eb.Code_Editor,
	start_line_numbers:           [dynamic]int, // of the state shown
	end_line_numbers:             [dynamic]int,
	max_sticky_lines:             int,
	focused_context_key:          platform.Context_Key,
	visible_context_key:          platform.Context_Key,
	focused_element_index:        int,
	is_enabled:                   bool,
	is_focused:                   bool,
	position_revealed:            bool,
	on_mouse_down:                bool,
	show_end_for_line:            Maybe(int), // an index
	min_rebuild_from_line:        Maybe(int),
	mouse_target:                 ^dom.Element, // inside of the widget, retained; may be nil
	cursor_position_listener:     base.Disposable,
	position_line_number:         int,
	pending_update:               ^Pending_Update, // waits for the folding ranges
	range_projected_on_editor:    Maybe(ec.Range),
	candidate_definitions_length: int,
	underlined:                   ^dom.Element, // retained; may be nil
	definitions:                  ^Definition_Request, // may be nil
	gesture:                      ^Click_Link_Gesture,
	focus_tracker:                ui.Focus_Tracker,
	store:                        base.Disposable_Store,
	session_store:                base.Disposable_Store,
}

@(private = "file")
Pending_Update :: struct {
	controller: ^Sticky_Scroll_Controller, // nil: the controller is gone, or the result is not wanted any more
}

@(private = "file")
Definition_Request :: struct {
	controller: ^Sticky_Scroll_Controller, // nil: cancelled
	token:      ^base.Cancellation_Token_Source,
	element:    ^dom.Element, // retained
}

// nil: the editor has none.
sticky_scroll_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Sticky_Scroll_Controller {
	return cast(^Sticky_Scroll_Controller)eb.code_editor_get_contribution(editor, STICKY_SCROLL_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Sticky_Scroll_Controller, editing_heap())
	c.editor = editor
	c.focused_element_index = -1
	c.candidate_definitions_length = -1
	c.max_sticky_lines = max(int)
	c.store.items.allocator, c.session_store.items.allocator = editing_heap(), editing_heap()
	c.start_line_numbers.allocator, c.end_line_numbers.allocator = editing_heap(), editing_heap()
	c.widget = sticky_scroll_widget_create(editor)
	c.candidates = sticky_line_candidate_provider_create(editor)
	node := c.widget.root_dom_node

	base.store_add(&c.store, base.subscribe(&editor.on_did_change_line_height, c, proc(data: rawptr, e: ec.Model_Line_Height_Changed_Event) {
		c := cast(^Sticky_Scroll_Controller)data
		for change in e.changes do if slice.contains(c.start_line_numbers[:], change.line_number) do render(c, change.line_number)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_font, c, proc(data: rawptr, e: ec.Model_Font_Changed_Event) {
		c := cast(^Sticky_Scroll_Controller)data
		for change in e.changes do if slice.contains(c.start_line_numbers[:], change.line_number) do render(c, change.line_number)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_configuration, c, read_configuration_change))
	base.store_add(&c.store, dom.add_listener(node, .Contextmenu, c, on_context_menu))

	c.focused_context_key = platform.raw_context_key_bind_to(ec.EDITOR_CONTEXT_STICKY_SCROLL_FOCUSED, editor.context_key_service)
	c.visible_context_key = platform.raw_context_key_bind_to(ec.EDITOR_CONTEXT_STICKY_SCROLL_VISIBLE, editor.context_key_service)
	ui.focus_tracker_init(&c.focus_tracker, node)
	base.store_add(&c.store, base.subscribe(&c.focus_tracker.on_did_blur, c, proc(data: rawptr, _: struct{}) {
		c := cast(^Sticky_Scroll_Controller)data
		// Suppose that the blurring is caused by scrolling, then keep the focus on the sticky scroll
		// This is determined by the fact that the height of the widget has become zero and there has been no position revealing
		if !c.position_revealed && dom.client_height(c.widget.root_dom_node) == 0 {
			c.focused_element_index = -1
			sticky_scroll_controller_focus(c)
		} else do leave_focus(c)
	}))
	base.store_add(&c.store, base.subscribe(&c.focus_tracker.on_did_focus, c, proc(data: rawptr, _: struct{}) {sticky_scroll_controller_focus(cast(^Sticky_Scroll_Controller)data)}))
	register_mouse_listeners(c)
	// Suppose that mouse down on the sticky scroll, then do not focus on the sticky scroll because this will be followed by the revealing of a position
	base.store_add(&c.store, dom.add_listener(node, .Mouse_Down, c, proc(data: rawptr, _: ^dom.Event) {(cast(^Sticky_Scroll_Controller)data).on_mouse_down = true}))
	on_did_resize(c)
	read_configuration(c)

	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Sticky_Scroll_Controller)data
		drop_pending_update(c)
		clear_definition_link(c)
		if c.is_enabled do eb.code_editor_remove_overlay_widget(c.editor, &c.widget.overlay)
		base.store_destroy(&c.session_store)
		base.store_destroy(&c.store)
		ui.focus_tracker_destroy(&c.focus_tracker)
		click_link_gesture_destroy(c.gesture)
		sticky_line_candidate_provider_destroy(c.candidates)
		sticky_scroll_widget_destroy(c.widget)
		if c.mouse_target != nil do dom.node_release(c.mouse_target)
		delete(c.start_line_numbers)
		delete(c.end_line_numbers)
		free(c, editing_heap())
	}}
}

// ---------------------------------------------------------------------------------------------------------------------
// Focus

@(private = "file")
leave_focus :: proc(c: ^Sticky_Scroll_Controller) {
	platform.context_key_set(c.focused_context_key, false)
	c.is_focused, c.position_revealed, c.on_mouse_down = false, false, false
}

sticky_scroll_controller_is_focused :: proc(c: ^Sticky_Scroll_Controller) -> bool {return c.is_focused}

sticky_scroll_controller_focus :: proc(c: ^Sticky_Scroll_Controller) {
	// If the mouse is down, do not focus on the sticky scroll
	if c.on_mouse_down {
		c.on_mouse_down = false
		eb.code_editor_focus(c.editor)
		return
	}
	if platform.context_key_get_bool(c.focused_context_key) do return
	c.is_focused = true
	platform.context_key_set(c.focused_context_key, true)
	c.focused_element_index = len(c.widget.line_numbers) - 1
	sticky_scroll_widget_focus_line_with_index(c.widget, c.focused_element_index)
}

sticky_scroll_controller_focus_next :: proc(c: ^Sticky_Scroll_Controller) {
	if c.focused_element_index >= len(c.widget.line_numbers) - 1 do return
	c.focused_element_index += 1
	sticky_scroll_widget_focus_line_with_index(c.widget, c.focused_element_index)
}

sticky_scroll_controller_focus_previous :: proc(c: ^Sticky_Scroll_Controller) {
	if c.focused_element_index <= 0 do return
	c.focused_element_index -= 1
	sticky_scroll_widget_focus_line_with_index(c.widget, c.focused_element_index)
}

sticky_scroll_controller_select_editor :: proc(c: ^Sticky_Scroll_Controller) {eb.code_editor_focus(c.editor)}

sticky_scroll_controller_go_to_focused :: proc(c: ^Sticky_Scroll_Controller) {
	index, line_numbers := c.focused_element_index, c.widget.line_numbers[:]
	leave_focus(c)
	if index >= 0 && index < len(line_numbers) do reveal_position(c, {line_numbers[index], 1})
}

@(private = "file")
reveal_position :: proc(c: ^Sticky_Scroll_Controller, position: ec.Position, in_center := false) {
	if c.is_focused do leave_focus(c)
	c.position_revealed = true
	if in_center do eb.code_editor_reveal_line_in_center_if_outside_viewport(c.editor, position.line_number, .Smooth)
	else do eb.code_editor_reveal_position(c.editor, position)
	eb.code_editor_set_selection(c.editor, ec.Range{position.line_number, position.column, position.line_number, position.column})
	eb.code_editor_focus(c.editor)
}

// ---------------------------------------------------------------------------------------------------------------------
// Mouse

@(private = "file")
register_mouse_listeners :: proc(c: ^Sticky_Scroll_Controller) {
	node := c.widget.root_dom_node
	window := node.doc.window
	c.gesture = click_link_gesture_create(c.editor, {data = c, extract_line_number_from_mouse_event = proc(data: rawptr, e: ^Click_Link_Mouse_Event) -> int {
		position, _ := sticky_scroll_widget_get_editor_position_from_node((cast(^Sticky_Scroll_Controller)data).widget, e.target.element)
		return position.line_number
	}})
	base.store_add(&c.store, dom.add_listener(node, .Click, c, on_click))
	base.store_add(&c.store, dom.add_listener(window, .Mouse_Move, c, proc(data: rawptr, e: ^dom.Event) {
		c := cast(^Sticky_Scroll_Controller)data
		// Only remember targets inside the widget to not retain arbitrary, later detached, DOM
		target := e.target if ui.is_html_element(e.target) && dom.contains(c.widget.root_dom_node, e.target) else nil
		if target != c.mouse_target {
			if target != nil do dom.node_retain(target)
			if c.mouse_target != nil do dom.node_release(c.mouse_target)
			c.mouse_target = target
		}
		on_mouse_move_or_key_down(c, e)
	}))
	base.store_add(&c.store, dom.add_listener(window, .Key_Down, c, proc(data: rawptr, e: ^dom.Event) {on_mouse_move_or_key_down(cast(^Sticky_Scroll_Controller)data, e)}))
	base.store_add(&c.store, dom.add_listener(window, .Key_Up, c, proc(data: rawptr, _: ^dom.Event) {
		c := cast(^Sticky_Scroll_Controller)data
		if c.show_end_for_line == nil do return
		c.show_end_for_line = nil
		render(c)
	}))
	base.store_add(&c.store, base.subscribe(&c.gesture.on_mouse_move_or_relevant_key_down, c, on_gesture_move))
	base.store_add(&c.store, base.subscribe(&c.gesture.on_cancel, c, proc(data: rawptr, _: struct{}) {clear_definition_link(cast(^Sticky_Scroll_Controller)data)}))
	base.store_add(&c.store, base.subscribe(&c.gesture.on_execute, c, on_gesture_execute))
}

@(private = "file")
on_click :: proc(data: rawptr, event: ^dom.Event) {
	c := cast(^Sticky_Scroll_Controller)data
	e := ui.standard_mouse_event(event)
	if e.ctrl_key || e.alt_key || e.meta_key do return // modifier pressed
	if !e.left_button do return // not left click
	if e.shift_key { // shift click
		index, ok := sticky_scroll_widget_get_line_index_from_child(c.widget, e.target)
		if ok && index >= 0 && index < len(c.end_line_numbers) do reveal_position(c, {c.end_line_numbers[index], 1}, true)
		return
	}
	if sticky_scroll_widget_is_in_folding_icon(c.widget, e.target) { // clicked on folding icon
		if line_number, ok := sticky_scroll_widget_get_line_number_from_child(c.widget, e.target); ok do toggle_folding_region(c, line_number)
		return
	}
	if !sticky_scroll_widget_is_in_sticky_line(c.widget, e.target) do return
	// normal click
	position, found := sticky_scroll_widget_get_editor_position_from_node(c.widget, e.target)
	if !found {
		line_number, ok := sticky_scroll_widget_get_line_number_from_child(c.widget, e.target)
		if !ok do return // not hovering a sticky scroll line
		position = {line_number, 1}
	}
	reveal_position(c, position)
}

@(private = "file")
on_mouse_move_or_key_down :: proc(c: ^Sticky_Scroll_Controller, e: ^dom.Event) {
	if !e.shift_key || c.mouse_target == nil do return
	index, ok := sticky_scroll_widget_get_line_index_from_child(c.widget, c.mouse_target)
	if !ok || c.show_end_for_line == index do return
	c.show_end_for_line = index
	render(c)
}

@(private = "file")
is_over_widget :: proc(target: eb.Mouse_Target) -> bool {
	id, ok := target.detail.(eb.Mouse_Target_Widget_Id)
	return target.type == .Overlay_Widget && ok && string(id) == STICKY_SCROLL_WIDGET_ID
}

// Cancels the request for definitions and takes back the underline.
@(private = "file")
clear_definition_link :: proc(c: ^Sticky_Scroll_Controller) {
	if r := c.definitions; r != nil {
		c.definitions = nil
		r.controller = nil
		base.cancellation_token_source_cancel(r.token) // it is freed with its answer
	}
	if c.underlined != nil {
		dom.style_set_property(c.underlined, "text-decoration", "none")
		dom.node_release(c.underlined)
		c.underlined = nil
	}
}

@(private = "file")
on_gesture_move :: proc(data: rawptr, event: Click_Link_Move_Event) {
	c := cast(^Sticky_Scroll_Controller)data
	e := event.mouse
	features := platform.services_get(c.editor.services, ec.Language_Features_Service)
	model := eb.code_editor_get_model(c.editor)
	position, found := sticky_scroll_widget_get_editor_position_from_node(c.widget, e.target.element)
	if !is_over_widget(e.target) || !found || !e.has_trigger_modifier || model == nil || features == nil {
		clear_definition_link(c)
		return
	}
	element := e.target.element
	length := len(dom.text_content(element, context.temp_allocator))
	range := ec.Range{position.line_number, position.column, position.line_number, position.column + length}
	if c.range_projected_on_editor != range do c.range_projected_on_editor = range
	else if c.underlined == element do return
	else if c.definitions != nil && c.definitions.element == element do return // the answer is on its way
	clear_definition_link(c)

	r := new(Definition_Request, editing_heap())
	r^ = {c, base.cancellation_token_source_create(nil), dom.node_retain(element)}
	c.definitions = r
	destroy :: proc(r: ^Definition_Request) {
		base.cancellation_token_source_destroy(r.token)
		dom.node_release(r.element)
		free(r, editing_heap())
	}
	promise := get_definitions_at_position(features, model, {range.start_line_number, range.start_column + 1}, false, base.cancellation_token_source_token(r.token))
	defer base.promise_release(promise)
	base.promise_then(promise, r, proc(data: rawptr, links: []ec.Location_Link, err: base.Error) {
		r := cast(^Definition_Request)data
		defer destroy(r)
		base.on_unexpected_error(err)
		c := r.controller
		if c == nil do return
		c.definitions = nil
		if len(links) == 0 do return
		c.candidate_definitions_length = len(links)
		c.underlined = dom.node_retain(r.element)
		dom.style_set_property(c.underlined, "text-decoration", "underline")
	}, proc(data: rawptr) {
		r := cast(^Definition_Request)data
		if r.controller != nil do r.controller.definitions = nil
		destroy(r)
	})
}

@(private = "file")
on_gesture_execute :: proc(data: rawptr, e: ^Click_Link_Mouse_Event) {
	c := cast(^Sticky_Scroll_Controller)data
	if !is_over_widget(e.target) do return
	position, found := sticky_scroll_widget_get_editor_position_from_node(c.widget, e.target.element)
	if !found do return // not hovering a sticky scroll line
	model := eb.code_editor_get_model(c.editor)
	range, has_range := c.range_projected_on_editor.?
	if model == nil || !has_range do return
	if c.candidate_definitions_length > 1 {
		if c.is_focused do leave_focus(c)
		reveal_position(c, {position.line_number, 1})
	}
	inlay_hints_go_to_definition_with_location(c.editor.services, e.has_side_by_side_modifier, c.editor, {model.uri, range})
}

@(private = "file")
Menu_On_Screen :: struct {
	anchor: ui.Standard_Mouse_Event,
	refs:   int,
}

@(private = "file")
on_context_menu :: proc(data: rawptr, event: ^dom.Event) {
	c := cast(^Sticky_Scroll_Controller)data
	menus := platform.services_get(c.editor.services, pui.Context_Menu_Service)
	if menus == nil do return
	dom.prevent_default(event)
	release_later :: proc(m: ^Menu_On_Screen) {
		base.set_timeout(0, m, proc(data: rawptr) {
			m := cast(^Menu_On_Screen)data
			m.refs -= 1
			if m.refs == 0 do free(m, editing_heap())
		})
	}
	m := new(Menu_On_Screen, editing_heap())
	m^ = {ui.standard_mouse_event(event), 1}
	pui.context_menu_service_show(menus, {
		delegate = {
			data = m,
			get_anchor = proc(data: rawptr) -> ui.Context_Menu_Anchor {return (cast(^Menu_On_Screen)data).anchor},
			on_show = proc(data: rawptr) {(cast(^Menu_On_Screen)data).refs += 1},
			on_hide = proc(data: rawptr, _: bool) {release_later(cast(^Menu_On_Screen)data)},
		},
		menu_id = platform.MENU_STICKY_SCROLL_CONTEXT,
		menu_options = {render_short_title = true},
		context_keys = c.editor.context_key_service,
	})
	release_later(m)
}

@(private = "file")
toggle_folding_region :: proc(c: ^Sticky_Scroll_Controller, line_number: int) {
	folding := folding_controller_get(c.editor)
	line := sticky_scroll_widget_get_rendered_line(c.widget, line_number)
	if folding == nil || folding.folding_model == nil || line == nil || line.folding_icon.dom_node == nil do return
	icon, index := line.folding_icon, line.index
	folding_toggle_collapse_state(folding.folding_model, 1, {line_number})
	is_collapsed := !icon.is_collapsed
	scroll_top := eb.code_editor_get_top_for_line_number(c.editor, icon.folding_end_line if is_collapsed else icon.folding_start_line)
	eb.code_editor_set_scroll_top(c.editor, scroll_top - f64(eb.code_editor_get_options(c.editor).line_height) * f64(index) + 1)
	render(c, line_number)
}

// ---------------------------------------------------------------------------------------------------------------------
// State

@(private = "file")
read_configuration :: proc(c: ^Sticky_Scroll_Controller) {
	options := eb.code_editor_get_options(c.editor)
	if !options.sticky_scroll.enabled {
		if c.is_enabled do eb.code_editor_remove_overlay_widget(c.editor, &c.widget.overlay)
		reset_state(c)
		base.store_clear(&c.session_store)
		c.cursor_position_listener = {}
		c.is_enabled = false
		return
	}
	if !c.is_enabled {
		// When sticky scroll was just enabled, add the listeners on the sticky scroll
		eb.code_editor_add_overlay_widget(c.editor, &c.widget.overlay)
		base.store_add(&c.session_store, base.subscribe(&c.editor.on_did_scroll_change, c, proc(data: rawptr, e: ec.Scroll_Event) {
			c := cast(^Sticky_Scroll_Controller)data
			if !e.scroll_top_changed do return
			c.show_end_for_line = nil
			render(c)
		}))
		base.store_add(&c.session_store, base.subscribe(&c.editor.on_did_layout_change, c, proc(data: rawptr, _: ec.Editor_Layout_Info) {on_did_resize(cast(^Sticky_Scroll_Controller)data)}))
		base.store_add(&c.session_store, base.subscribe(&c.editor.on_did_change_model_tokens, c, on_tokens_change))
		base.store_add(&c.session_store, base.subscribe(&c.candidates.on_did_change_sticky_scroll, c, proc(data: rawptr, _: struct{}) {
			c := cast(^Sticky_Scroll_Controller)data
			c.show_end_for_line = nil
			render(c)
		}))
		c.is_enabled = true
	}
	if options.line_numbers.render_type == .Relative {
		if c.cursor_position_listener.dispose == nil {
			c.cursor_position_listener = base.subscribe(&c.editor.on_did_change_cursor_position, c, proc(data: rawptr, e: ec.Cursor_Position_Changed_Event) {
				c := cast(^Sticky_Scroll_Controller)data
				if c.position_line_number == e.position.line_number do return
				c.position_line_number = e.position.line_number
				c.show_end_for_line = nil
				render(c, 0)
			})
			base.store_add(&c.session_store, c.cursor_position_listener)
		}
	} else if c.cursor_position_listener.dispose != nil {
		base.store_delete(&c.session_store, c.cursor_position_listener)
		c.cursor_position_listener = {}
	}
}

@(private = "file")
read_configuration_change :: proc(data: rawptr, e: ec.Configuration_Changed_Event) {
	c := cast(^Sticky_Scroll_Controller)data
	v := e.values
	if v[.Sticky_Scroll] || v[.Minimap] || v[.Line_Height] || v[.Show_Folding_Controls] || v[.Line_Numbers] do read_configuration(c)
	if v[.Line_Numbers] || v[.Folding] || v[.Show_Folding_Controls] || v[.Font_Info] || v[.Effective_Fullwidth_Character_Width] do render(c, 0)
}

@(private = "file")
on_tokens_change :: proc(data: rawptr, e: ec.Model_Tokens_Changed_Event) {
	c := cast(^Sticky_Scroll_Controller)data
	for line_number in c.widget.line_numbers do for range in e.ranges {
		if line_number >= range.from_line_number && line_number <= range.to_line_number {
			render(c, 0)
			return
		}
	}
}

@(private = "file")
on_did_resize :: proc(c: ^Sticky_Scroll_Controller) {
	options := eb.code_editor_get_options(c.editor)
	// Make sure sticky scroll doesn't take up more than 25% of the editor
	theoretical_lines := f64(options.layout_info.height) / f64(options.line_height)
	c.max_sticky_lines = int(math.floor(theoretical_lines * .25 + .5))
	render(c, 0)
}

// `rebuild_from_line`: see sticky_scroll_widget_set_state.
@(private = "file")
render :: proc(c: ^Sticky_Scroll_Controller, rebuild_from_line: Maybe(int) = nil) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil || !eb.code_editor_get_options(c.editor).sticky_scroll.enabled || ec.text_model_is_too_large_for_tokenization(model) {
		reset_state(c)
		return
	}
	if line, ok := rebuild_from_line.?; ok do c.min_rebuild_from_line = min(line, c.min_rebuild_from_line.? or_else max(int))
	if version, ok := sticky_line_candidate_provider_get_version_id(c.candidates).?; ok && version != ec.text_model_get_version_id(model) do return
	if c.pending_update != nil do return

	// The folding ranges may be behind the text
	u := new(Pending_Update, editing_heap())
	u.controller = c
	c.pending_update = u
	done :: proc(data: rawptr, folding_model: ^Folding_Model) {
		u := cast(^Pending_Update)data
		c := u.controller
		free(u, editing_heap())
		if c == nil do return
		c.pending_update = nil
		update(c, folding_model)
	}
	if folding := folding_controller_get(c.editor); folding != nil do folding_controller_when_model(folding, u, done)
	else do done(u, nil)
}

@(private = "file")
drop_pending_update :: proc(c: ^Sticky_Scroll_Controller) {
	if c.pending_update == nil do return
	c.pending_update.controller = nil
	c.pending_update = nil
}

@(private = "file")
update :: proc(c: ^Sticky_Scroll_Controller, folding_model: ^Folding_Model) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return
	// The text changed while this waited: the new scopes render again
	if version, ok := sticky_line_candidate_provider_get_version_id(c.candidates).?; ok && version != ec.text_model_get_version_id(model) do return
	w := c.widget
	if !c.is_focused {
		update_state(c, folding_model)
		return
	}
	// Suppose that previously the sticky scroll widget had height 0, then if there are visible lines, set the last line as focused
	if c.focused_element_index < 0 || c.focused_element_index >= len(w.line_numbers) {
		update_state(c, folding_model)
		c.focused_element_index = len(w.line_numbers) - 1
	} else {
		focused_line_number := w.line_numbers[c.focused_element_index]
		update_state(c, folding_model)
		// Suppose that after setting the state, there are no sticky lines, set the focused index to -1
		if len(w.line_numbers) == 0 do c.focused_element_index = -1
		// If the line number is not there, set the new focused line to be the last line
		else if !slice.contains(w.line_numbers[:], focused_line_number) do c.focused_element_index = len(w.line_numbers) - 1
	}
	if c.focused_element_index != -1 do sticky_scroll_widget_focus_line_with_index(w, c.focused_element_index)
}

@(private = "file")
update_state :: proc(c: ^Sticky_Scroll_Controller, folding_model: ^Folding_Model) {
	rebuild_from_line := c.min_rebuild_from_line
	c.min_rebuild_from_line = nil
	last_line_relative_position := find_state(c)
	platform.context_key_set(c.visible_context_key, len(c.start_line_numbers) > 0)
	sticky_scroll_widget_set_state(c.widget, Sticky_Scroll_Widget_State{c.start_line_numbers[:], c.end_line_numbers[:], last_line_relative_position, c.show_end_for_line}, folding_model, rebuild_from_line)
}

@(private = "file")
reset_state :: proc(c: ^Sticky_Scroll_Controller) {
	drop_pending_update(c)
	c.min_rebuild_from_line = nil
	clear(&c.start_line_numbers)
	clear(&c.end_line_numbers)
	platform.context_key_set(c.visible_context_key, false)
	sticky_scroll_widget_set_state(c.widget, nil, nil)
}

// Writes the lines of the scopes at the top of the viewport to the controller.
@(private = "file")
find_state :: proc(c: ^Sticky_Scroll_Controller) -> (last_line_relative_position: f64) {
	clear(&c.start_line_numbers)
	clear(&c.end_line_numbers)
	max_number_sticky_lines := min(c.max_sticky_lines, eb.code_editor_get_options(c.editor).sticky_scroll.max_line_count)
	scroll_top := eb.code_editor_get_scroll_top(c.editor)
	visible := eb.code_editor_get_visible_ranges(c.editor, context.temp_allocator)
	if len(visible) == 0 || max_number_sticky_lines <= 0 do return
	for candidate in sticky_line_candidate_provider_get_candidates(c.candidates, visible[0].start_line_number, visible[len(visible) - 1].end_line_number) {
		top_of_element, bottom_of_element := candidate.top, candidate.top + candidate.height
		top_of_beginning_line := eb.code_editor_get_top_for_line_number(c.editor, candidate.start_line_number) - scroll_top
		bottom_of_end_line := eb.code_editor_get_bottom_for_line_number(c.editor, candidate.end_line_number) - scroll_top
		if top_of_element > top_of_beginning_line && top_of_element <= bottom_of_end_line {
			append(&c.start_line_numbers, candidate.start_line_number)
			append(&c.end_line_numbers, candidate.end_line_number + 1)
			if bottom_of_element > bottom_of_end_line do last_line_relative_position = bottom_of_end_line - bottom_of_element
		}
		if len(c.start_line_numbers) == max_number_sticky_lines do break
	}
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Actions

@(private = "file")
toggle_metadata := platform.Command_Metadata{description = "Toggle/enable the editor sticky scroll which shows the nested scopes at the top of the viewport"}

register_sticky_scroll :: proc() {
	eb.register_editor_contribution(STICKY_SCROLL_CONTROLLER_ID, create, .After_First_Render)

	_ = eb.register_editor_action2({
		id       = "editor.action.toggleStickyScroll",
		title    = {value = "Toggle Editor Sticky Scroll", mnemonic_title = "&&Toggle Editor Sticky Scroll"},
		metadata = &toggle_metadata,
		category = platform.CATEGORY_VIEW,
		toggled  = {
			condition      = platform.context_key_expr_equals("config.editor.stickyScroll.enabled", true),
			title          = "Sticky Scroll",
			mnemonic_title = "&&Sticky Scroll",
		},
		menu     = {
			{id = platform.MENU_COMMAND_PALETTE},
			{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "4_editor", order = 3},
			{id = platform.MENU_STICKY_SCROLL_CONTEXT},
		},
	}, nil, proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: []any) -> ^base.Promise(base.Js_Value) {
		configuration := platform.services_get(services, platform.Configuration_Service)
		if configuration == nil do return nil
		new_value := base.js_value_is_falsy(platform.configuration_service_get_value(configuration, "editor.stickyScroll.enabled"))
		c := sticky_scroll_controller_get(editor)
		was_focused := c != nil && c.is_focused
		base.promise_release(platform.configuration_service_update_value(configuration, "editor.stickyScroll.enabled", new_value))
		if was_focused do eb.code_editor_focus(editor)
		return nil
	})

	_ = eb.register_editor_action2({
		id           = "editor.action.focusStickyScroll",
		title        = {value = "Focus Editor Sticky Scroll", mnemonic_title = "&&Focus Editor Sticky Scroll"},
		precondition = platform.context_key_expr_and(platform.context_key_expr_has("config.editor.stickyScroll.enabled"), platform.raw_context_key_expr(ec.EDITOR_CONTEXT_STICKY_SCROLL_VISIBLE)),
		menu         = {{id = platform.MENU_COMMAND_PALETTE}},
	}, rawptr(sticky_scroll_controller_focus), run_controller_action)

	register :: proc(id, title: string, key: base.Key_Code, run: proc(c: ^Sticky_Scroll_Controller)) {
		_ = eb.register_editor_action2({
			id           = id,
			title        = platform.command_title(title),
			precondition = platform.raw_context_key_is_equal_to(ec.EDITOR_CONTEXT_STICKY_SCROLL_FOCUSED, true),
			keybinding   = {{primary = editing_key({}, key), weight = EDITING_WEIGHT}},
		}, rawptr(run), run_controller_action)
	}
	register("editor.action.selectPreviousStickyScrollLine", "Select the previous sticky scroll line", .Up_Arrow, sticky_scroll_controller_focus_previous)
	register("editor.action.selectNextStickyScrollLine", "Select the next editor sticky scroll line", .Down_Arrow, sticky_scroll_controller_focus_next)
	register("editor.action.goToFocusedStickyScrollLine", "Go to the focused sticky scroll line", .Enter, sticky_scroll_controller_go_to_focused)
	register("editor.action.selectEditor", "Select Editor", .Escape, sticky_scroll_controller_select_editor)
}

@(private = "file")
run_controller_action :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: []any) -> ^base.Promise(base.Js_Value) {
	if c := sticky_scroll_controller_get(editor); c != nil do (cast(proc(c: ^Sticky_Scroll_Controller))data)(c)
	return nil
}
