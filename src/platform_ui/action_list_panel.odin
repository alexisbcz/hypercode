// Ported from vscode/src/vs/platform/actionWidget/browser/actionList.ts (MIT)
// The panel beside the rows of an action list, with the hover and the submenu of one item.
package platform_ui

import "core:math"
import "core:mem"
import "core:slice"
import "hc:base"
import "hc:base_ui"
import "hc:dom"

@(private)
Action_List_Panel :: struct {
	widget:            ^Action_List_Widget,
	store:             base.Disposable_Store,
	content:           ^dom.Element,
	viewport:          ^dom.Element, // or nil
	scrollbar:         ^base_ui.Dom_Scrollable_Element, // or nil
	sub:               ^Action_List_Widget, // or nil
	action_elements:   [dynamic]^dom.Element, // of the hover
	markdown:          ^Rendered_Markdown,
	class_name:        string, // owned
	caller_content:    ^dom.Element, // of the item; not ours
	observer:          ^dom.Resize_Observer,
	scheduled_layout:  base.Disposable,
	preserve_vertical: bool,
	has_submenu:       bool,
	max_width:         f64,
	total_height:      f64, // of the submenu
	opening_height:    Maybe(f64),
	opening_top:       Maybe(f64),
	holder:            ^dom.Element, // takes the nodes after closing
}

@(private = "file")
is_open :: proc(p: ^Action_List_Panel) -> bool {return p.widget.panel == p && !p.widget.disposed}

@(private)
action_list_create_panel_container :: proc(w: ^Action_List_Widget) {
	// It can take the focus, so that a click does not move the focus out of the popup, which would close it.
	el := dom.node_retain(base_ui.append_emmet(w.dom_node, "div.action-list-submenu-panel.action-widget", {"tabindex", "-1"}))
	w.panel_container = el
	dom.style_set(el, .Display, "none")
	if w.options.persistent_hover do dom.style_set(el, .Box_Sizing, "border-box")

	// The way back to the row. A submenu handles these keys first.
	listen(w, el, .Key_Down, proc(data: rawptr, e: ^dom.Event) {
		w := (^Action_List_Widget)(data)
		if w.current != nil && (e.key == "Enter" || e.key == " ") {
			hover, _ := w.current.hover.?
			if hover.tab_through_panel && hover.get_tabbable_elements != nil && slice.contains(hover.get_tabbable_elements(hover.data), e.target) {
				dom.stop_propagation(e)
				return
			}
		}
		if e.key != "ArrowLeft" && e.key != "Escape" do return
		base_ui.event_helper_stop(e, true)
		dismiss := e.key == "Escape" && w.panel != nil && w.panel.sub != nil
		action_list_hide_panel(w)
		if dismiss {
			action_list_widget_hide(w)
			return
		}
		set_keyboard_navigation(w, true)
		base_ui.list_dom_focus(w.list)
	})
	listen(w, el, .Mouse_Enter, proc(data: rawptr, _: ^dom.Event) {
		w := (^Action_List_Widget)(data)
		cancel_hide(w)
		if uses_pointer_intent(w) {
			action_list_cancel_show(w)
			action_list_reset_pointer(w)
		}
	})
	listen(w, el, .Mouse_Leave, proc(data: rawptr, _: ^dom.Event) {schedule_hide((^Action_List_Widget)(data))})
	// A panel must not open after the mouse has left the list.
	listen(w, w.dom_node, .Mouse_Leave, proc(data: rawptr, _: ^dom.Event) {
		w := (^Action_List_Widget)(data)
		action_list_cancel_show(w)
		action_list_reset_pointer(w)
	})
	if uses_pointer_intent(w) do listen(w, w.dom_node, .Mouse_Move, proc(data: rawptr, e: ^dom.Event) {
		w := (^Action_List_Widget)(data)
		if w.panel_anchor != nil && e.target != nil && dom.contains(w.panel_anchor, e.target) do update_pointer(w, {e.client_x, e.client_y})
	})
}

// #region Timing

@(private = "file")
uses_pointer_intent :: proc(w: ^Action_List_Widget) -> bool {return w.options.persistent_hover || w.options.submenu_pointer_intent}

// The panel of a submenu button stays open wherever the mouse goes.
@(private)
action_list_is_panel_pinned :: proc(w: ^Action_List_Widget) -> bool {return w.current != nil && w.current.submenu_button != nil}

@(private = "file")
cancel_hide :: proc(w: ^Action_List_Widget) {base.timeout_timer_cancel(&w.hide_timer)}

@(private)
action_list_cancel_show :: proc(w: ^Action_List_Widget) {
	w.pending = nil
	base.timeout_timer_cancel(&w.show_timer)
}

@(private)
action_list_reset_pointer :: proc(w: ^Action_List_Widget) {w.pointer_origin, w.pointer_grace_deadline = nil, nil}

@(private = "file")
update_pointer :: proc(w: ^Action_List_Widget, at: [2]f64) {w.pointer_origin, w.pointer_grace_deadline = at, nil}

@(private = "file")
schedule_hide :: proc(w: ^Action_List_Widget) {
	cancel_hide(w)
	if w.options.persistent_hover || action_list_is_panel_pinned(w) do return
	base.timeout_timer_cancel_and_set(&w.hide_timer, w, proc(data: rawptr) {action_list_hide_panel((^Action_List_Widget)(data))}, 300)
}

@(private = "file")
schedule_show :: proc(w: ^Action_List_Widget, item: ^Action_List_Item, pointer: [2]f64) {
	action_list_cancel_show(w)
	w.pending, w.pending_pointer = item, pointer
	delay := w.options.submenu_hover_delay.? or_else 500
	if uses_pointer_intent(w) {
		delay = 0
		if origin, ok := w.pointer_origin.?; ok && pointer.x != origin.x && w.current != nil {
			triangle := base_ui.safe_triangle_create(origin.x, origin.y, w.panel_container)
			if base_ui.safe_triangle_contains(&triangle, pointer.x, pointer.y) {
				// The way into the open panel may cross other rows for a moment.
				now := date_now()
				if w.pointer_grace_deadline == nil do w.pointer_grace_deadline = now + 200
				delay = max(0, w.pointer_grace_deadline.? - now)
			}
		}
	}
	show :: proc(data: rawptr) {
		w := (^Action_List_Widget)(data)
		item := w.pending
		w.pending = nil
		if item == nil do return
		row := action_list_row_element(w, item)
		if row == nil do return
		action_list_show_panel(w, item, row)
		if uses_pointer_intent(w) do update_pointer(w, w.pending_pointer)
	}
	if delay == 0 do show(w)
	else do base.timeout_timer_cancel_and_set(&w.show_timer, w, show, delay)
}

@(private = "file")
Preview_Request :: struct {
	widget: ^Action_List_Widget,
	item:   ^Action_List_Item, // only compared, until it is found
	index:  int,
}

@(private)
action_list_on_hover :: proc(w: ^Action_List_Widget, e: base_ui.List_Mouse_Event) {
	item := (^Action_List_Item)(e.element)
	if item == nil || w.disposed do return
	hover, has_hover := item.hover.?
	has_hover &&= hover.content != nil
	pointer := [2]f64{e.browser_event.client_x, e.browser_event.client_y}
	is_current := w.current == item

	if item.item == nil || !focus_condition(nil, item) {
		if !has_hover do return
		restore_focus_before_hiding_toolbar(w, e.index)
		base_ui.list_set_focus(w.list, nil)
		if is_current {
			cancel_hide(w)
			action_list_cancel_show(w)
		} else if !action_list_is_panel_pinned(w) && item.submenu_button == nil {
			if !w.options.persistent_hover do action_list_hide_panel(w)
			schedule_show(w, item, pointer)
		}
		return
	}

	set_keyboard_navigation(w, false)
	restore_focus_before_hiding_toolbar(w, e.index)
	if dom.closest(e.browser_event.target, ".action-list-item-toolbar") != nil {
		if len(item.submenu_actions) == 0 do action_list_cancel_show(w)
		if w.options.tab_through_item_actions do base_ui.list_set_focus(w.list, {e.index})
		else do base_ui.list_set_focus(w.list, nil)
		return
	}

	keeps_panel := !is_current && action_list_is_panel_pinned(w)
	// A submenu button, not the mouse, opens its submenu.
	has_panel := (len(item.submenu_actions) > 0 || has_hover) && (is_current || item.submenu_button == nil)
	suppress := w.suppress_hover
	if has_panel || keeps_panel || uses_pointer_intent(w) do w.suppress_hover = true
	base_ui.list_set_focus(w.list, {e.index})
	w.suppress_hover = suppress
	if keeps_panel || w.disposed do return

	if has_panel {
		if is_current {
			cancel_hide(w)
			action_list_cancel_show(w)
			if uses_pointer_intent(w) do update_pointer(w, pointer)
		} else {
			if !uses_pointer_intent(w) do action_list_hide_panel(w)
			schedule_show(w, item, pointer)
		}
		return
	}
	if w.current == item {
		cancel_hide(w)
	} else {
		action_list_cancel_show(w)
		if w.options.submenu_pointer_intent do schedule_hide(w)
		else if !w.options.persistent_hover do action_list_hide_panel(w)
	}

	if w.delegate.on_hover == nil || item.disabled || w.current == item do return
	p := w.delegate.on_hover(w.delegate.data, item.item, base.cancellation_token_source_token(w.source))
	if p == nil do return
	r := make_new(Preview_Request)
	r^ = {w, item, e.index}
	base.dispose(&w.hover_wait)
	w.hover_wait = base.promise_then(p, r, proc(data: rawptr, can_preview: Maybe(bool), err: base.Error) {
		r := (^Preview_Request)(data)^
		free(data, heap())
		w := r.widget
		if err != nil {
			if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
			return
		}
		focus := base_ui.list_get_focus(w.list)
		if w.disposed || base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(w.source)) do return
		if r.index >= len(w.visible) || w.visible[r.index] != r.item || len(focus) == 0 || focus[0] != r.index do return
		if can_preview == r.item.can_preview do return
		r.item.can_preview = can_preview
		base_ui.list_splice(w.list, r.index, 1, {r.item})
		base_ui.list_set_focus(w.list, {r.index})
	}, proc(data: rawptr) {free(data, heap())})
	base.promise_release(p)
}

@(private = "file")
restore_focus_before_hiding_toolbar :: proc(w: ^Action_List_Widget, next: int) {
	if !w.options.tab_through_item_actions do return
	focus := base_ui.list_get_focus(w.list)
	if len(focus) > 0 && focus[0] == next do return
	active := base_ui.get_active_element(w.dom_node.doc)
	if active != nil && dom.contains(w.dom_node, active) && dom.closest(active, ".action-list-item-toolbar") != nil do base_ui.list_dom_focus(w.list)
}

// Shows the panel of an item with the focus.
@(private)
action_list_show_hover :: proc(w: ^Action_List_Widget, item: ^Action_List_Item, index: int) {
	if w.current == item {
		cancel_hide(w)
		return
	}
	hover, _ := item.hover.?
	if (hover.content != nil || len(item.submenu_actions) > 0) && item.submenu_button == nil {
		if row := action_list_row_element(w, item); row != nil do action_list_show_panel(w, item, row)
		return
	}
	if !w.options.persistent_hover do action_list_hide_panel(w)
}

// #endregion

@(private)
action_list_on_click_submenu_indicator :: proc(w: ^Action_List_Widget, item: ^Action_List_Item) {
	if item.submenu_button == nil {
		action_list_show_panel_for_item(w, item)
	} else if w.current == item {
		action_list_hide_panel(w)
	} else {
		action_list_show_panel_for_item(w, item)
		if w.current == item do action_list_focus_panel(w)
	}
}

@(private)
action_list_focus_panel :: proc(w: ^Action_List_Widget) {
	if w.panel == nil do return
	if w.panel.sub != nil do action_list_widget_focus(w.panel.sub)
	else do dom.focus(w.panel_container)
}

@(private)
action_list_show_panel_for_item :: proc(w: ^Action_List_Widget, item: ^Action_List_Item) {
	if row := action_list_row_element(w, item); row != nil do action_list_show_panel(w, item, row)
}

@(private = "file")
set_anchor :: proc(w: ^Action_List_Widget, row: ^dom.Element, item: ^Action_List_Item = nil) {
	if w.panel_anchor != row {
		if old := w.panel_anchor; old != nil {
			dom.remove_class(old, "panel-anchor")
			if expanded, _ := dom.get_attribute(old, "aria-expanded"); expanded == "true" && dom.has_attribute(old, "aria-haspopup") do dom.set_attribute(old, "aria-expanded", "false")
			dom.node_release(old)
		}
		w.panel_anchor = dom.node_retain(row) if row != nil else nil
	}
	if row == nil do return
	dom.add_class(row, "panel-anchor")
	if item != nil && action_item_has_panel(item) do dom.set_attribute(row, "aria-expanded", "true")
}

@(private)
action_list_hide_panel :: proc(w: ^Action_List_Widget) {
	w.current, w.panel_side = nil, nil
	clear_panel(w)
	dom.style_set(w.panel_container, .Display, "none")
}

@(private = "file")
clear_panel :: proc(w: ^Action_List_Widget) {
	cancel_hide(w)
	action_list_cancel_show(w)
	action_list_reset_pointer(w)
	el := w.panel_container
	dom.remove_class(el, ACTION_WIDGET_ANIMATED_CLASS)
	p := w.panel
	w.panel = nil
	// Losing the focus to the body would close the popup.
	if active := base_ui.get_active_element(el.doc); active != nil && dom.contains(el, active) && !w.disposed do base_ui.list_dom_focus(w.list)
	dom.remove_attribute(el, "role")
	dom.remove_attribute(el, "aria-label")
	set_anchor(w, nil)
	dom.style_remove(el, .Width)
	set_style(el, .Box_Sizing, "border-box" if w.options.persistent_hover else "")
	if p == nil do return

	if p.class_name != "" do dom.remove_class(el, p.class_name)
	if p.caller_content != nil && p.caller_content.parent != nil do dom.remove(p.caller_content)
	if p.sub != nil do action_list_widget_destroy(p.sub)
	base.dispose(&p.scheduled_layout)
	// A callback of the content may be running: keep the nodes until it has returned.
	p.holder = dom.create_element(el.doc, "div")
	for child := el.first; child != nil; child = el.first do dom.append_child(p.holder, child)
	base.set_timeout(0, p, proc(data: rawptr) {
		p := (^Action_List_Panel)(data)
		if p.observer != nil do dom.resize_observer_destroy(p.observer)
		base.store_destroy(&p.store)
		if p.markdown != nil do rendered_markdown_destroy(p.markdown)
		if p.scrollbar != nil do base_ui.dom_scrollable_element_destroy(p.scrollbar)
		dom.destroy(p.holder)
		delete(p.action_elements)
		drop(p.class_name)
		free(p, heap())
	})
}

@(private)
action_list_show_panel :: proc(w: ^Action_List_Widget, item: ^Action_List_Item, row: ^dom.Element) {
	if !w.hover_enabled || w.disposed do return
	cancel_hide(w)
	if w.current == item do return
	if parent := dom.closest(w.dom_node, ".action-widget"); parent != nil do finish_action_widget_opening_animation(parent)
	clear_panel(w)
	w.current = item
	set_anchor(w, row, item)

	doc, el := w.dom_node.doc, w.panel_container
	hover, _ := item.hover.?
	p := make_new(Action_List_Panel)
	p.widget = w
	p.store.items.allocator, p.action_elements.allocator = heap(), heap()
	p.class_name = clone(hover.panel_class_name)
	add_class(el, p.class_name)
	p.preserve_vertical = hover.preserve_vertical_position
	p.has_submenu = len(item.submenu_actions) > 0
	w.panel = p

	p.content = el
	if p.preserve_vertical || hover.align_to_parent_bottom || !p.has_submenu && !w.options.persistent_hover && !hover.align_to_parent {
		p.viewport = base_ui.emmet(doc, "div.action-list-submenu-viewport")
		p.content = base_ui.append_emmet(p.viewport, "div.action-list-submenu-content")
		if p.has_submenu {
			dom.append_child(el, p.viewport)
		} else {
			p.scrollbar = base_ui.dom_scrollable_element_create(p.viewport, {horizontal = .Hidden, vertical = .Auto, consume_mouse_wheel_if_scrollbar_is_needed = true, use_shadows = false})
			dom.append_child(el, base_ui.dom_scrollable_element_get_dom_node(p.scrollbar))
			base.store_add(&p.store, dom.add_listener(p.viewport, .Scroll, p, proc(data: rawptr, _: ^dom.Event) {
				if p := (^Action_List_Panel)(data); is_open(p) do base_ui.dom_scrollable_element_scan_dom_node(p.scrollbar)
			}))
			base.store_add(&p.store, dom.add_listener(el, .Key_Down, p, proc(data: rawptr, e: ^dom.Event) {
				p := (^Action_List_Panel)(data)
				if !is_open(p) || e.key != "PageDown" && e.key != "PageUp" || e.shift_key || e.ctrl_key || e.alt_key || e.meta_key do return
				base_ui.event_helper_stop(e, true)
				top := base_ui.scrollable_element_get_scroll_position(p.scrollbar).scroll_top
				base_ui.scrollable_element_set_scroll_position(p.scrollbar, {scroll_top = top + (1 if e.key == "PageDown" else -1) * dom.client_height(p.viewport)})
			}))
		}
	}
	header := render_hover_content(p, item, hover)
	render_hover_actions(p, hover)

	// Visible before the submenu, which measures its rows
	dom.style_remove(el, .Display)
	dom.style_set(el, .Position, "absolute")
	// A panel that the user can enter has a name. A submenu speaks for itself.
	if hover.expandable {
		dom.set_attribute(el, "role", "dialog")
		if item.label != "" do dom.set_attribute(el, "aria-label", item.label)
	} else {
		dom.remove_attribute(el, "role")
	}
	if header != nil do p.max_width = math.ceil(dom.get_bounding_client_rect(header).w)
	if p.has_submenu do create_submenu(p, item)

	layout(p)
	if !is_open(p) do return
	dom.toggle_class(el, ACTION_WIDGET_ANIMATED_CLASS, p.has_submenu)
	// The content can grow, for example when the focus shows more of it.
	if p.sub == nil && (w.options.persistent_hover || hover.align_to_parent || hover.tab_through_panel || p.preserve_vertical || hover.align_to_parent_bottom) {
		p.observer = dom.resize_observer_create(doc, p, proc(data: rawptr, _: []dom.Resize_Entry) {
			p := (^Action_List_Panel)(data)
			if !is_open(p) || p.scheduled_layout.dispose != nil do return
			// The layout can resize the panel, so it does not run here.
			p.scheduled_layout = base_ui.schedule_at_next_animation_frame(p.widget.dom_node.doc, p, proc(data: rawptr) {
				p := (^Action_List_Panel)(data)
				p.scheduled_layout = {}
				layout(p)
			})
		})
		dom.resize_observe(p.observer, p.content if p.viewport != nil else el, true)
	}
	base.store_add(&p.store, dom.add_listener(doc.window, .Resize, p, proc(data: rawptr, _: ^dom.Event) {
		p := (^Action_List_Panel)(data)
		if !is_open(p) do return
		action_list_cancel_show(p.widget)
		action_list_reset_pointer(p.widget)
		layout(p)
	}))
}

@(private = "file")
render_hover_content :: proc(p: ^Action_List_Panel, item: ^Action_List_Item, hover: Action_List_Item_Hover) -> (header: ^dom.Element) {
	w := p.widget
	markdown: Maybe(base.Markdown_String)
	switch content in hover.content {
	case string: if content != "" do markdown = base.Markdown_String{value = content}
	case base.Markdown_String: markdown = content
	case ^dom.Element: header = content
	case Action_List_Hover_Factory: header = content.create(content.data)
	}
	if text, ok := markdown.?; ok {
		p.markdown = render_markdown(w.services, w.dom_node.doc, text, {link_handler = {p, proc(data: rawptr, link: string, _: ^dom.Event) {
			p := (^Action_List_Panel)(data)
			if is_open(p) && p.widget.current != nil do action_list_open_link(p.widget, link, p.widget.current)
		}}})
		header = p.markdown.view.element
	} else if header != nil {
		p.caller_content = header
		// The owner shows the same node again and again, so what it needs lives as long as the list.
		if shown := &item.hover.?; shown.disposable.dispose != nil {
			base.store_add(&w.store, shown.disposable)
			shown.disposable = {}
		}
	}
	if header == nil do return
	dom.add_class(header, "action-list-submenu-hover-header")
	dom.toggle_class(header, "content-owns-padding", hover.content_owns_padding)
	if p.has_submenu do dom.add_class(header, "has-submenu")
	dom.append_child(p.content, header)
	return
}

@(private = "file")
render_hover_actions :: proc(p: ^Action_List_Panel, hover: Action_List_Item_Hover) {
	if len(hover.actions) == 0 do return
	bar := base_ui.append_emmet(p.widget.panel_container, "div.hover-row.status-bar")
	actions := base_ui.append_emmet(bar, "div.actions")
	for action in hover.actions {
		k := lookup_keybinding(p.widget.services, action.command_id)
		h := base_ui.hover_action_render(actions, action, resolved_keybinding_label(k^) if k != nil else "")
		append(&p.action_elements, h.action_container)
		base.store_add(&p.store, base.to_disposable(h, proc(data: rawptr) {base_ui.hover_action_destroy((^base_ui.Hover_Action)(data))}))
	}
}

// #region Submenu

@(private = "file")
create_submenu :: proc(p: ^Action_List_Panel, item: ^Action_List_Item) {
	w := p.widget
	p.sub = action_list_widget_create(w.services, w.dom_node.doc, "submenu", false, action_list_submenu_items(item), {
		data = p,
		on_hide = proc(_: rawptr, _: bool) {},
		on_select = proc(data: rawptr, action: rawptr, _: bool) {
			p := (^Action_List_Panel)(data)
			w := p.widget
			if !is_open(p) do return
			parent := w.current.item if w.current != nil else nil
			base.promise_release(base.action_run((^base.Action)(action)))
			if w.disposed do return
			action_list_hide_panel(w)
			if parent != nil do w.delegate.on_select(w.delegate.data, parent, false)
			action_list_widget_hide(w)
		},
	}, item.submenu_options^ if item.submenu_options != nil else {})
	sub := p.sub
	for el in ([?]^dom.Element{sub.header_container, sub.filter_container, sub.dom_node, sub.footer_container}) do if el != nil do dom.append_child(p.content, el)
	// No item looks selected until the user goes into the submenu.
	action_list_widget_clear_focus(sub)

	p.total_height = submenu_height(sub)
	action_list_widget_layout(sub, p.total_height)
	p.max_width = max(p.max_width, action_list_widget_compute_max_width(sub, 0), dom.offset_width(sub.footer_container) if sub.footer_container != nil else 0)
	action_list_widget_layout(sub, p.total_height, p.max_width)
	dom.style_set_px(sub.dom_node, .Width, p.max_width)
	if item.submenu_options != nil {
		dom.style_set(w.panel_container, .Box_Sizing, "border-box")
		dom.style_set_px(w.panel_container, .Width, p.max_width + 10)
	}
	base.subscribe(&sub.on_did_request_layout, p, proc(data: rawptr, _: struct{}) {
		p := (^Action_List_Panel)(data)
		if !is_open(p) do return
		p.total_height = submenu_height(p.sub)
		action_list_widget_layout(p.sub, p.total_height, p.max_width)
		layout(p)
	})
	base.store_add(&p.store, dom.add_listener(p.content, .Key_Down, p, proc(data: rawptr, e: ^dom.Event) {
		p := (^Action_List_Panel)(data)
		if !is_open(p) do return
		w := p.widget
		switch e.key {
		case "Escape":
			base_ui.event_helper_stop(e, true)
			action_list_hide_panel(w)
			action_list_widget_hide(w)
		case "ArrowLeft":
			base_ui.event_helper_stop(e, true)
			action_list_hide_panel(w)
			set_keyboard_navigation(w, true)
			base_ui.list_dom_focus(w.list)
		case "Enter", " ":
			base_ui.event_helper_stop(e, true)
			action_list_widget_accept_selected(p.sub)
		case "ArrowDown":
			base_ui.event_helper_stop(e, true)
			action_list_widget_focus_next(p.sub)
		case "ArrowUp":
			base_ui.event_helper_stop(e, true)
			action_list_widget_focus_previous(p.sub)
		}
	}))
}

@(private = "file")
submenu_height :: proc(sub: ^Action_List_Widget) -> f64 {
	return min(action_list_widget_compute_list_height(sub), action_list_widget_compute_max_visible_items_height(sub))
}

@(private = "file")
Submenu_Items :: struct {
	arena:  mem.Dynamic_Arena,
	groups: [dynamic]^base.Action, // made here
}

// The actions of a submenu: groups with a title first, then the rest.
@(private)
action_list_submenu_items :: proc(parent: ^Action_List_Item) -> Action_List_Items {
	s := make_new(Submenu_Items)
	mem.dynamic_arena_init(&s.arena, heap(), heap())
	s.groups.allocator = heap()
	context.allocator = mem.dynamic_arena_allocator(&s.arena)
	items := make([dynamic]^Action_List_Item)
	add :: proc(items: ^[dynamic]^Action_List_Item, parent: ^Action_List_Item, action: ^base.Action) -> ^Action_List_Item {
		details := parent.get_action_details(parent.submenu_data, action) if parent.get_action_details != nil else Action_List_Action_Details{}
		item := new(Action_List_Item)
		item.item, item.id, item.label = action, action.id, action.label
		item.checked = action.checked.? or_else false
		if action.tooltip != action.label do item.description = action.tooltip
		icon := details.icon.? or_else (base.CODICON_CHECK if item.checked else base.CODICON_BLANK)
		item.group = Action_List_Group{icon = icon}
		item.disabled = !action.enabled
		if details.hover_content != "" {
			text: base.Markdown_String
			base.markdown_string_init(&text)
			base.markdown_string_append_text(&text, action.label)
			base.markdown_string_append_markdown(&text, "\n\n")
			base.markdown_string_append_markdown(&text, details.hover_content)
			item.hover = Action_List_Item_Hover{content = text}
		}
		item.tooltip = action.tooltip if action.tooltip != "" else action.label
		item.data, item.on_remove = details.data, details.on_remove
		item.submenu_data, item.get_action_details = parent.submenu_data, parent.get_action_details
		append(items, item)
		return item
	}
	last := -1
	for group, i in parent.submenu_actions do if group.kind == .Submenu && len(group.actions) > 0 do last = i
	for group, i in parent.submenu_actions {
		if group.kind != .Submenu || len(group.actions) == 0 do continue
		if group.label != "" {
			header := new(Action_List_Item)
			header.kind, header.label, header.group = .Header, group.label, Action_List_Group{title = group.label}
			append(&items, header)
		}
		for child in group.actions {
			item := add(&items, parent, child)
			if child.kind == .Submenu {
				// Without a title, because the row already shows it
				nested := base.submenu_action_create(child.id, "", child.actions)
				append(&s.groups, nested)
				item.submenu_actions = slice.clone([]^base.Action{nested})
			}
		}
		if i != last {
			separator := new(Action_List_Item)
			separator.kind = .Separator
			append(&items, separator)
		}
	}
	for action in parent.submenu_actions do if action.kind != .Submenu do add(&items, parent, action)
	return {items = items[:], data = s, drop = proc(data: rawptr, _: []^Action_List_Item) {
		s := (^Submenu_Items)(data)
		for group in s.groups do base.action_destroy(group)
		delete(s.groups)
		mem.dynamic_arena_destroy(&s.arena)
		free(s, heap())
	}}
}

// #endregion

// #region Layout

@(private)
action_list_layout_panel :: proc(w: ^Action_List_Widget) {
	if w.panel != nil && !w.disposed do layout(w.panel)
}

// Puts the panel at the side of the list with more room, beside its row, and inside of the window.
@(private = "file")
layout :: proc(p: ^Action_List_Panel) {
	w := p.widget
	item := w.current
	if item == nil || !is_open(p) do return
	el, doc := w.panel_container, w.dom_node.doc
	finish_action_widget_opening_animation(el)
	// The row may be another one after scrolling.
	row := action_list_row_element(w, item)
	persistent := w.options.persistent_hover
	if row == nil && (!persistent || !slice.contains(w.all[:], item)) {
		action_list_hide_panel(w)
		return
	}
	set_anchor(w, row, item)
	hover, _ := item.hover.?
	parent := dom.get_bounding_client_rect(w.dom_node)
	outer_element := dom.closest(w.dom_node.parent, ".action-widget") if w.dom_node.parent != nil else nil
	outer := dom.get_bounding_client_rect(outer_element) if outer_element != nil else parent
	align_to_parent := persistent || hover.align_to_parent || hover.align_to_parent_bottom
	edge := outer if align_to_parent else parent
	anchor := dom.get_bounding_client_rect(row) if row != nil else edge
	if persistent do dom.style_set_px(el, .Width, edge.w)

	MARGIN :: 4
	gap: f64 = 0 if align_to_parent else 4
	window_width, window_height := doc.width, doc.height
	width := dom.get_bounding_client_rect(el).w if align_to_parent else p.max_width + 10
	space_right := window_width - MARGIN - (edge.x + edge.w) - gap
	space_left := edge.x - MARGIN - gap
	if !align_to_parent {
		// Beside the list if a readable width remains
		if side := max(space_right, space_left); !p.has_submenu && side >= min(width, 240) do width = min(width, side)
		width = max(min(width, window_width - 2 * MARGIN), 0)
		dom.style_set(el, .Box_Sizing, "border-box")
		dom.style_set_px(el, .Width, width)
	}
	right := space_right >= width || space_right >= space_left
	if side, ok := w.panel_side.?; ok && persistent && (space_right if side == .Right else space_left) >= width do right = side == .Right
	if persistent do w.panel_side = base_ui.Hover_Position.Right if right else base_ui.Hover_Position.Left
	left := edge.x + edge.w - parent.x + gap if right else edge.x - parent.x - width - gap
	if page_left := parent.x + left; page_left < MARGIN do left += MARGIN - page_left
	else if page_left + width > window_width - MARGIN do left -= page_left + width - (window_width - MARGIN)

	panel := dom.get_bounding_client_rect(el)
	scroller := base_ui.dom_scrollable_element_get_dom_node(p.scrollbar) if p.scrollbar != nil else nil
	height := panel.h
	// The viewport still has the height for the old content.
	if scroller != nil && !p.preserve_vertical do height = dom.get_bounding_client_rect(p.content).h + panel.h - dom.get_bounding_client_rect(scroller).h
	dom.style_set_px(el, .Left, left)
	dom.style_set(el, .Transform_Origin, "top left" if right else "top right")
	if p.preserve_vertical && p.opening_height == nil do p.opening_height = height
	anchor_height := p.opening_height.? or_else height
	bottom := min(edge.y + edge.h, window_height) if hover.align_to_parent_bottom else window_height
	top: f64
	opening_top, has_opened := p.opening_top.?
	switch {
	case hover.align_to_parent_bottom: top = bottom - parent.y - anchor_height
	case has_opened: top = opening_top
	case row != nil && hover.align_to_parent_top: top = outer.y - parent.y
	case row != nil && hover.align_to_anchor_top: top = anchor.y - parent.y
	case row != nil: top = anchor.y - parent.y + (anchor.h - anchor_height) / 2
	case: top = panel.y - parent.y
	}
	submenu_chrome := 0.0
	if p.sub != nil do for part in ([?]^dom.Element{p.sub.header_container, p.sub.filter_container, p.sub.footer_container}) do if part != nil do submenu_chrome += dom.offset_height(part)
	keeps_top := p.preserve_vertical && hover.align_to_anchor_top
	if keeps_top && p.viewport != nil && p.sub != nil {
		desired := panel.h - dom.get_bounding_client_rect(p.viewport).h + submenu_chrome + p.total_height
		top = min(top, window_height - parent.y - desired - 8)
	}
	if panel_bottom := parent.y + top + anchor_height; panel_bottom > bottom && !keeps_top do top -= panel_bottom - bottom + 8
	if parent.y + top < 0 do top = -parent.y
	if p.preserve_vertical && p.opening_top == nil do p.opening_top = top

	available := bottom - 8 if hover.align_to_parent_bottom else window_height - parent.y - top - 8
	if scroller != nil {
		chrome := panel.h - dom.get_bounding_client_rect(scroller).h
		dom.style_set_px(p.viewport, .Height, min(dom.get_bounding_client_rect(p.content).h, max(0, available - chrome)))
		base_ui.dom_scrollable_element_scan_dom_node(p.scrollbar)
	} else if p.viewport != nil && p.sub != nil {
		chrome := panel.h - dom.get_bounding_client_rect(p.viewport).h
		submenu := 0.0
		if p.total_height != 0 do submenu = max(action_list_widget_line_height(p.sub), min(p.total_height, max(0, available - chrome) - submenu_chrome))
		action_list_widget_layout(p.sub, submenu, p.max_width)
		dom.style_set_px(p.viewport, .Height, submenu_chrome + submenu)
	}
	if hover.align_to_parent_bottom do top = max(0, bottom - dom.get_bounding_client_rect(el).h) - parent.y
	dom.style_set_px(el, .Top, top)
}

// #endregion
