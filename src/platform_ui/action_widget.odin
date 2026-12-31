// Ported from vscode/src/vs/platform/actionWidget/browser/actionWidget.ts and actionList.ts (MIT)
// Shows a list of actions, such as the quick fixes, in a popup beside an anchor.
package platform_ui

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// #region The list in a popup

// ActionList: gives the list a height that fits beside the anchor. Everything else goes through `widget`.
Action_List :: struct {
	widget:               ^Action_List_Widget,
	services:             ^platform.Services,
	anchor:               base_ui.View_Anchor,
	last_min_width:       f64,
	has_laid_out:         bool,
	show_above:           Maybe(bool), // decided by the first layout
	fixed_content_height: Maybe(f64),
	widget_class_name:    string, // owned
}

// See action_list_widget_create. Free with action_list_destroy, also in callbacks. Whoever changes the size of the popup calls
// context_view_service_layout; the list does it when its items change.
action_list_create :: proc(
	services: ^platform.Services,
	doc: ^dom.Document,
	user: string,
	supports_preview: bool,
	items: Action_List_Items,
	delegate: Action_List_Delegate,
	options: Action_List_Options,
	anchor: base_ui.View_Anchor,
	accessibility_provider := base_ui.List_Accessibility_Provider{},
) -> ^Action_List {
	a := make_new(Action_List)
	a.services, a.anchor = services, anchor
	a.widget_class_name = clone(strings.trim_space(options.widget_class_name))
	a.widget = action_list_widget_create(services, doc, user, supports_preview, items, delegate, options, accessibility_provider)
	base.subscribe(&a.widget.on_did_request_layout, a, proc(data: rawptr, _: struct{}) {
		a := (^Action_List)(data)
		if !a.has_laid_out do return
		action_list_layout(a, a.last_min_width)
		if s := platform.services_get(a.services, Context_View_Service); s != nil do context_view_service_layout(s)
	})
	return a
}

action_list_destroy :: proc(a: ^Action_List) {
	action_list_widget_destroy(a.widget)
	drop(a.widget_class_name)
	a.widget_class_name = ""
	free_later(a)
}

// nil before the first layout, unless the options fix it.
action_list_anchor_position :: proc(a: ^Action_List) -> Maybe(base.Anchor_Position) {
	if position, ok := a.widget.options.anchor_position.?; ok do return position
	above, known := a.show_above.?
	if !known do return nil
	return .Above if above else .Below
}

action_list_viewport_max_height :: proc(a: ^Action_List) -> f64 {
	height := a.widget.dom_node.doc.height
	return height if a.widget.options.use_full_height else math.floor(height * 0.6)
}

@(private = "file")
widget_of :: proc(a: ^Action_List) -> ^dom.Element {
	parent := a.widget.dom_node.parent
	return dom.closest(parent, ".action-widget") if parent != nil else nil
}

@(private = "file")
vertical_chrome_height :: proc(a: ^Action_List) -> (height: f64) {
	widget := widget_of(a)
	if widget == nil do return 0
	for name in ([?]string{"padding-top", "padding-bottom", "border-top-width", "border-bottom-width"}) {
		value, _ := strconv.parse_f64(strings.trim_suffix(dom.computed_value(widget, name), "px"))
		height += value
	}
	return
}

@(private = "file")
compute_height :: proc(a: ^Action_List) -> f64 {
	w := a.widget
	o, doc := &w.options, w.dom_node.doc
	list_height := a.fixed_content_height.? or_else min(action_list_widget_compute_list_height(w), action_list_widget_compute_max_visible_items_height(w))

	part_height :: proc(part: ^dom.Element, default: f64) -> f64 {
		if part == nil || dom.has_attribute(part, "hidden") do return 0
		height := dom.offset_height(part)
		return height if height != 0 else default
	}
	chrome := part_height(w.footer_container, 32) + part_height(w.header_container, 36)
	if w.filter_container != nil && w.filter_container.parent == w.dom_node.parent do chrome += 36
	// What the popup adds counts for the space beside the anchor, but not for the limit of the viewport.
	outer_chrome := max(0, o.get_popup_chrome_height(o.data, w.dom_node) - chrome) if o.get_popup_chrome_height != nil else vertical_chrome_height(a)
	viewport_max := action_list_viewport_max_height(a)
	_, has_position := o.anchor_position.?
	preferred, has_preferred := o.preferred_anchor_position.?

	available: f64
	if has_position || has_preferred || action_list_widget_has_dynamic_height(w) {
		BOTTOM_GAP :: 30
		anchor := base_ui.get_anchor_rect(a.anchor)
		space_above := anchor.top
		space_below := doc.height - anchor.top - anchor.height - BOTTOM_GAP
		// The direction stays when the filter changes the number of items.
		if a.show_above == nil {
			full := a.fixed_content_height.? or_else action_list_widget_compute_max_full_height(w)
			if has_position {
				a.show_above = o.anchor_position.? == .Above
			} else if has_preferred {
				above := preferred == .Above
				// Mirror the space for `above`, so that both directions flip in the same way.
				placement := base.layout(doc.height - BOTTOM_GAP, min(chrome + full, viewport_max) + outer_chrome, {
					offset = doc.height - BOTTOM_GAP - anchor.top - anchor.height if above else anchor.top,
					size = anchor.height,
					position = .Before,
				})
				switch placement.result {
				case .Overlap: a.show_above = space_above > space_below
				case .Ok: a.show_above = above
				case .Flipped: a.show_above = !above
				}
			} else {
				a.show_above = chrome + full > space_below && space_above > space_below
			}
		}
		available = max(0, (space_above if a.show_above.? else space_below) - outer_chrome)
	} else {
		window_height := dom.client_height(get_layout_container(a.services, doc))
		top := dom.get_bounding_client_rect(w.dom_node).y
		available = window_height - top - 10 if top > 0 else window_height * 0.7
	}

	if has_position || has_preferred {
		// The context view measures whole pixels: a rounded up height would not fit.
		return max(0, min(list_height + chrome, max(0, math.floor(min(available, viewport_max)))) - chrome)
	}
	limit := min(max(available, action_list_widget_line_height(w) * 3 + chrome), viewport_max)
	return min(list_height + chrome, limit) - chrome
}

// Returns the width. `fixed_content_height`: the height for the items, whatever they need; it stays for later layouts.
action_list_layout :: proc(a: ^Action_List, min_width: f64, fixed_content_height: Maybe(f64) = nil) -> f64 {
	a.has_laid_out, a.last_min_width = true, min_width
	if fixed_content_height != nil do a.fixed_content_height = fixed_content_height
	height := compute_height(a)
	action_list_widget_layout(a.widget, height)
	width := action_list_widget_compute_max_width(a.widget, min_width)
	action_list_widget_layout(a.widget, height, width)
	if a.widget.options.wrap_details do action_list_widget_layout(a.widget, compute_height(a), width)
	return width
}

// #endregion

// #region Service

ACTION_WIDGET_VISIBLE_CONTEXT := platform.Raw_Context_Key{key = "codeActionMenuVisible", default_value = false, description = "Whether the action widget list is visible"}
ACTION_WIDGET_FILTER_FOCUSED_CONTEXT := platform.Raw_Context_Key{key = "codeActionMenuFilterFocused", default_value = false, description = "Whether the action widget filter input is focused"}

// One popup, while it is on the screen
@(private = "file")
Showing :: struct {
	service:             ^Action_Widget_Service,
	list:                ^Action_List,
	user:                string, // owned
	action_bar_actions:  []^base.Action, // the slice is owned
	element:             ^dom.Element, // the container
	widget:              ^dom.Element, // retained
	action_bar:          ^base_ui.Action_Bar,
	filter_focused:      platform.Context_Key,
	focus_tracker:       base_ui.Focus_Tracker,
	blur_timer:          base.Timeout_Timer,
	suppress_blur_until: f64,
	close_timer:         base.Timeout_Timer,
	closing:             bool,
	closed:              bool,
	store:               base.Disposable_Store,
}

// Found with platform.services_get(services, Action_Widget_Service).
Action_Widget_Service :: struct {
	services: ^platform.Services,
	visible:  platform.Context_Key,
	showing:  ^Showing, // or nil
}

// Registers itself with the services. Free with action_widget_service_destroy, before the context view service.
action_widget_service_create :: proc(services: ^platform.Services) -> ^Action_Widget_Service {
	s := make_new(Action_Widget_Service)
	s.services = services
	s.visible = platform.raw_context_key_bind_to(ACTION_WIDGET_VISIBLE_CONTEXT, services.context_keys)
	platform.services_set(services, s)
	return s
}

action_widget_service_destroy :: proc(s: ^Action_Widget_Service) {
	if s.showing != nil do platform_hide_view(s)
	if platform.services_get(s.services, Action_Widget_Service) == s do platform.services_set(s.services, (^Action_Widget_Service)(nil))
	free_later(s)
}

@(private = "file")
platform_hide_view :: proc(s: ^Action_Widget_Service) {
	if views := platform.services_get(s.services, Context_View_Service); views != nil do context_view_service_hide(views)
}

action_widget_service_is_visible :: proc(s: ^Action_Widget_Service) -> bool {return s.showing != nil}

// Shows a list. on_hide of the delegate comes once, also when something else closes it. `user` names the owner, see
// action_widget_service_has_focus. `container` nil: that of the active window. The actions of the bar below the list are borrowed until
// `dispose` of the delegate.
action_widget_service_show :: proc(
	s: ^Action_Widget_Service,
	user: string,
	supports_preview: bool,
	items: Action_List_Items,
	delegate: Action_List_Delegate,
	anchor: base_ui.View_Anchor,
	container: ^dom.Element = nil,
	action_bar_actions: []^base.Action = nil,
	accessibility_provider := base_ui.List_Accessibility_Provider{},
	options := Action_List_Options{},
	context_view_layer := 0,
) {
	views := platform.services_get(s.services, Context_View_Service)
	host := container if container != nil else get_active_layout_container(s.services)
	assert(views != nil && host != nil, "The action widget needs a context view service and a window")
	v := make_new(Showing)
	v.service, v.user = s, clone(user)
	v.store.items.allocator = heap()
	v.action_bar_actions = make([]^base.Action, len(action_bar_actions), heap())
	copy(v.action_bar_actions, action_bar_actions)
	v.list = action_list_create(s.services, host.doc, user, supports_preview, items, delegate, options, anchor, accessibility_provider)
	context_view_service_show(views, {
		data = v,
		get_anchor = proc(data: rawptr) -> base_ui.View_Anchor {return (^Showing)(data).list.anchor},
		render = render,
		focus = proc(data: rawptr) {
			v := (^Showing)(data)
			// The list knows its side only now.
			if views := platform.services_get(v.service.services, Context_View_Service); views != nil do context_view_service_layout(views)
			if !v.closed do action_list_widget_focus(v.list.widget)
		},
		layout = proc(data: rawptr) {
			v := (^Showing)(data)
			views := platform.services_get(v.service.services, Context_View_Service)
			if position, ok := action_list_anchor_position(v.list).?; ok && views != nil do views.view.delegate.anchor_position = position
		},
		on_hide = proc(data: rawptr, _: rawptr) {
			v := (^Showing)(data)
			if !v.closing {
				v.closing = true
				action_list_widget_hide(v.list.widget)
			}
			close(v)
		},
		layer = context_view_layer,
	}, container)
}

@(private = "file")
render :: proc(data: rawptr, element: ^dom.Element, _: base_ui.Context_View_Render_Context) -> base.Disposable {
	v := (^Showing)(data)
	s, list := v.service, v.list.widget
	s.showing = v
	platform.context_key_set(s.visible, true)
	v.element = element
	widget := dom.node_retain(base_ui.append_emmet(element, "div.action-widget"))
	v.widget = widget
	for name in strings.fields(v.list.widget_class_name, context.temp_allocator) do if name != ACTION_WIDGET_DROPDOWN_MOTION_CLASS do dom.add_class(widget, name)
	for part in ([?]^dom.Element{list.header_container, list.filter_container, list.dom_node, list.footer_container}) do if part != nil do dom.append_child(widget, part)

	on :: proc(v: ^Showing, node: ^dom.Node, type: dom.Event_Type, call: proc(data: rawptr, e: ^dom.Event)) {
		base.store_add(&v.store, dom.add_listener(node, type, v, call))
	}
	if list.options.filter_as_combobox do on(v, widget, .Key_Down, proc(data: rawptr, e: ^dom.Event) {
		if e.key != "Escape" || e.is_composing do return
		base_ui.event_helper_stop(e, true)
		action_widget_service_hide((^Showing)(data).service, true)
	})
	// A click on the header must not move the focus out of the list, which would close the popup.
	if list.header_container != nil do on(v, list.header_container, .Mouse_Down, proc(_: rawptr, e: ^dom.Event) {dom.prevent_default(e)})
	on(v, widget, .Mouse_Down, proc(data: rawptr, _: ^dom.Event) {(^Showing)(data).suppress_blur_until = date_now() + 1000})

	// Keeps the mouse away from the rest of the window
	block := base_ui.append_emmet(element, "div.context-view-block")
	on(v, block, .Mouse_Down, proc(_: rawptr, e: ^dom.Event) {dom.stop_propagation(e)})

	bar_width := 0.0
	if len(v.action_bar_actions) > 0 {
		v.action_bar = base_ui.action_bar_create(base_ui.append_emmet(widget, "div.action-widget-action-bar"))
		base_ui.action_bar_push(v.action_bar, v.action_bar_actions, {icon = false, label = true})
		bar_width = dom.offset_width(base_ui.action_bar_get_container(v.action_bar))
	}
	dom.style_set(widget, .Width, fmt.tprintf("%vpx", action_list_layout(v.list, bar_width)))

	v.filter_focused = platform.raw_context_key_bind_to(ACTION_WIDGET_FILTER_FOCUSED_CONTEXT, s.services.context_keys)
	if list.filter_input != nil {
		on(v, list.filter_input, .Focus, proc(data: rawptr, _: ^dom.Event) {platform.context_key_set((^Showing)(data).filter_focused, true)})
		on(v, list.filter_input, .Blur, proc(data: rawptr, _: ^dom.Event) {platform.context_key_set((^Showing)(data).filter_focused, false)})
	}
	base_ui.focus_tracker_init(&v.focus_tracker, element)
	base.subscribe(&v.focus_tracker.on_did_focus, v, proc(data: rawptr, _: struct{}) {base.timeout_timer_cancel(&(^Showing)(data).blur_timer)})
	base.subscribe(&v.focus_tracker.on_did_blur, v, proc(data: rawptr, _: struct{}) {
		v := (^Showing)(data)
		if !v.closed do base.timeout_timer_cancel_and_set(&v.blur_timer, v, on_blur, 75)
	})

	// The popup was measured before its entrance scales it.
	add_class(widget, v.list.widget_class_name)
	dom.add_class(widget, ACTION_WIDGET_ANIMATED_CLASS)
	return base.to_disposable(v, end)
}

@(private = "file")
on_blur :: proc(data: rawptr) {
	v := (^Showing)(data)
	if v.closed do return
	if rest := v.suppress_blur_until - date_now(); rest > 0 {
		base.timeout_timer_cancel_and_set(&v.blur_timer, v, on_blur, rest)
		return
	}
	// The focus may have moved to a hover or a submenu of the widget.
	active := base_ui.get_active_element(v.element.doc)
	if active != nil && (dom.contains(v.element, active) || dom.closest(active, ".action-widget-hover") != nil || dom.closest(active, ".action-list-submenu-panel") != nil) do return
	action_widget_service_hide(v.service, true)
}

@(private = "file")
close :: proc(v: ^Showing) {
	if v.closed do return
	v.closed = true
	s := v.service
	if s.showing == v {
		s.showing = nil
		platform.context_key_reset(s.visible)
	}
	base.timeout_timer_cancel(&v.blur_timer)
	base.timeout_timer_cancel(&v.close_timer)
	action_list_destroy(v.list)
	if v.widget == nil do end(v) // never rendered
}

// The context view calls this when the view was hidden, after `close`.
@(private = "file")
end :: proc(data: rawptr) {
	v := (^Showing)(data)
	close_first := !v.closed
	if close_first do close(v)
	if v.widget != nil {
		platform.context_key_reset(v.filter_focused)
		base_ui.focus_tracker_destroy(&v.focus_tracker)
	}
	base.store_destroy(&v.store)
	if v.action_bar != nil do base_ui.action_bar_destroy(v.action_bar)
	delete(v.action_bar_actions, heap())
	release_node(&v.widget)
	drop(v.user)
	free_later(v)
}

@(private = "file")
current :: proc(s: ^Action_Widget_Service) -> ^Action_List_Widget {return s.showing.list.widget if s.showing != nil else nil}

// Closes the list, with its animation if it has one.
action_widget_service_hide :: proc(s: ^Action_Widget_Service, did_cancel := false) {
	v := s.showing
	if v == nil || v.closing do return
	v.closing = true
	animation, animated := v.list.widget.options.close_animation.?
	animated &&= animation.duration > 0 && base_ui.has_required_ancestor_classes(v.widget, animation.required_ancestor_classes)
	if !animated {
		action_list_widget_hide(v.list.widget, did_cancel)
		if !v.closed do platform_hide_view(s)
		return
	}
	dom.style_set_property(v.widget, "--action-widget-close-start-opacity", dom.computed_value(v.widget, "opacity"))
	dom.style_set_property(v.widget, "--action-widget-close-start-transform", dom.computed_value(v.widget, "transform"))
	dom.remove_class(v.widget, ACTION_WIDGET_ANIMATED_CLASS)
	dom.add_class(v.widget, animation.class_name)
	base.timeout_timer_cancel_and_set(&v.close_timer, v, proc(data: rawptr) {
		if v := (^Showing)(data); !v.closed do platform_hide_view(v.service)
	}, animation.duration)
	action_list_widget_hide(v.list.widget, did_cancel)
}

// Whether the list that `user` showed has the keyboard focus.
action_widget_service_has_focus :: proc(s: ^Action_Widget_Service, user: string) -> bool {
	return s.showing != nil && s.showing.user == user && base_ui.is_ancestor_of_active_element(s.showing.widget)
}

// See action_list_widget_update_items. Without a list the items are dropped.
action_widget_service_update_items :: proc(s: ^Action_Widget_Service, items: Action_List_Items, focus_item_id := "", options := Action_List_Update_Options{}) {
	if s.showing == nil {
		action_list_set_release(action_list_set_create(items))
		return
	}
	finish_action_widget_opening_animation(s.showing.widget)
	action_list_widget_update_items(s.showing.list.widget, items, focus_item_id, options)
}

action_widget_service_get_focused :: proc(s: ^Action_Widget_Service) -> ^Action_List_Item {
	w := current(s)
	return action_list_widget_get_focused(w) if w != nil else nil
}

action_widget_service_focus_item_by_id :: proc(s: ^Action_Widget_Service, item_id: string) {
	if w := current(s); w != nil do action_list_widget_focus_item_by_id(w, item_id)
}

action_widget_service_collapse_section :: proc(s: ^Action_Widget_Service) {
	if w := current(s); w != nil do action_list_widget_collapse_focused_section(w)
}

action_widget_service_expand_section :: proc(s: ^Action_Widget_Service) {
	if w := current(s); w != nil do action_list_widget_expand_focused_section(w)
}

action_widget_service_set_filter :: proc(s: ^Action_Widget_Service, value: string, focus_item_id := "") {
	if w := current(s); w != nil do action_list_widget_set_filter(w, value, focus_item_id)
}

// #endregion

// #region Commands

@(private = "file")
Widget_Command :: enum u8 {
	Hide,
	Clear_Filter,
	Previous,
	Next,
	Collapse,
	Expand,
	Toggle,
	Accept,
	Preview,
}

@(private = "file")
run_command :: proc(data: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
	s := platform.services_get(services, Action_Widget_Service)
	if s == nil do return nil
	w := current(s)
	if w == nil do return nil
	switch Widget_Command(uintptr(data)) {
	case .Hide: action_widget_service_hide(s, true)
	case .Clear_Filter: if !action_list_widget_clear_filter(w) do action_widget_service_hide(s, true)
	case .Previous: action_list_widget_focus_previous(w)
	case .Next: action_list_widget_focus_next(w)
	case .Collapse: action_list_widget_collapse_focused_section(w)
	case .Expand: action_list_widget_expand_focused_section(w)
	case .Toggle: if !action_list_widget_toggle_focused_section(w) do action_list_widget_accept_selected(w)
	case .Accept: action_list_widget_accept_selected(w)
	case .Preview: action_list_widget_accept_selected(w, true)
	}
	return nil
}

// Upstream registers these when the module loads. Call once at startup.
register_action_widget :: proc() {
	platform.register_color("actionBar.toggledBackground", platform.INPUT_ACTIVE_OPTION_BACKGROUND, "Background color for toggled action items in action bar.")

	WEIGHT :: int(platform.Keybinding_Weight.Editor_Contrib) + 1000
	CMD :: base.KEY_MOD_CTRL_CMD
	visible := platform.context_key_expr_has(ACTION_WIDGET_VISIBLE_CONTEXT.key)
	in_filter := platform.context_key_expr_and(visible, platform.context_key_expr_has(ACTION_WIDGET_FILTER_FOCUSED_CONTEXT.key))
	in_list := platform.context_key_expr_and(visible, platform.context_key_expr_not(ACTION_WIDGET_FILTER_FOCUSED_CONTEXT.key))
	add :: proc(command: Widget_Command, id, title: string, precondition: ^platform.Context_Key_Expression, primary: u32, secondary: []u32 = nil, weight := WEIGHT) {
		platform.register_action2({
			command = {id = id, title = platform.command_title(title), precondition = precondition},
			keybinding = {{weight = weight, keys = {primary = primary, secondary = secondary}}},
			data = rawptr(uintptr(command)),
			run = run_command,
		})
	}
	key :: proc(code: base.Key_Code) -> u32 {return u32(code)}
	up, down := []u32{CMD | key(.Up_Arrow)}, []u32{CMD | key(.Down_Arrow)}
	when base.IS_MACINTOSH {
		up = {CMD | key(.Up_Arrow), base.KEY_MOD_WIN_CTRL | key(.Key_P)}
		down = {CMD | key(.Down_Arrow), base.KEY_MOD_WIN_CTRL | key(.Key_N)}
	}
	add(.Hide, "hideCodeActionWidget", "Hide action widget", visible, key(.Escape), {base.KEY_MOD_SHIFT | key(.Escape)})
	add(.Clear_Filter, "clearFilterCodeActionWidget", "Clear action widget filter", in_filter, key(.Escape), weight = WEIGHT + 1)
	add(.Previous, "selectPrevCodeAction", "Select previous action", visible, key(.Up_Arrow), up)
	add(.Next, "selectNextCodeAction", "Select next action", visible, key(.Down_Arrow), down)
	add(.Collapse, "collapseSectionCodeAction", "Collapse section", in_list, key(.Left_Arrow))
	add(.Expand, "expandSectionCodeAction", "Expand section", in_list, key(.Right_Arrow))
	add(.Toggle, "toggleSectionCodeAction", "Toggle section", in_list, key(.Space))
	add(.Accept, ACCEPT_SELECTED_ACTION_COMMAND, "Accept selected action", visible, key(.Enter), {CMD | key(.Period)})
	add(.Preview, PREVIEW_SELECTED_ACTION_COMMAND, "Preview selected action", visible, CMD | key(.Enter))
}

// #endregion
