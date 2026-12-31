// Ported from vscode/src/vs/platform/actionWidget/browser/actionList.ts (MIT)
// ActionListWidget: a list of actions with a filter, sections, toolbars, and a panel beside the rows for hovers and submenus. The panel
// is in action_list_panel.odin.
package platform_ui

import "core:fmt"
import "core:hash"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// The callbacks are optional, except on_hide and on_select. They may close the list.
Action_List_Delegate :: struct {
	data:      rawptr,
	on_hide:   proc(data: rawptr, did_cancel: bool),
	on_select: proc(data: rawptr, item: rawptr, preview: bool),
	// Gives the items for a filter, instead of filtering by the labels. Returns a promise reference; the caller takes over the items.
	on_filter: proc(data: rawptr, filter: string, token: base.Cancellation_Token) -> ^base.Promise(Action_List_Items),
	// Tells whether the item has a preview (nil = unknown). Returns a promise reference, or nil.
	on_hover:  proc(data: rawptr, item: rawptr, token: base.Cancellation_Token) -> ^base.Promise(Maybe(bool)),
	on_focus:  proc(data: rawptr, item: rawptr),
	// The widget is gone: `data` and what the options refer to can be freed.
	dispose:   proc(data: rawptr),
}

Action_List_Reserve_Space :: enum u8 {
	When_Used, // while an item has a chevron
	Always,
	Never,
}

// Strings and slices are copied or used at once. Actions, `data` and close_animation must live until `dispose` of the delegate.
Action_List_Options :: struct {
	data:                             rawptr, // for the callbacks, which are optional
	show_filter:                      bool,
	filter_placeholder:               string,
	initial_filter_value:             string,
	filter_as_combobox:               bool, // the focus stays in the filter
	on_type:                          proc(data: rawptr, text: string), // the user types in a list without a filter
	on_did_change_filter:             proc(data: rawptr, text: string),
	filter_actions:                   []^base.Action, // at the right of the filter
	collapsed_by_default:             []string, // sections
	min_width:                        f64,
	max_width:                        Maybe(f64),
	max_visible_items:                Maybe(int), // actions, before the list scrolls
	link_handler:                     proc(data: rawptr, uri: string, item: ^Action_List_Item), // default: the opener service
	on_did_toggle_section:            proc(data: rawptr, section: string, collapsed: bool),
	inline_description:               bool, // right after the label
	detail_item_height:               Maybe(f64), // 48
	wrap_details:                     bool,
	inline_toggle_item_height:        Maybe(f64), // 70
	show_group_title_on_first_item:   bool,
	focus_filter_on_open:             bool,
	defer_initial_focus:              bool, // the owner lays out the list before action_list_widget_focus
	no_multiple_selection:            bool, // of ranges
	suppress_double_click_activation: bool,
	aria_multiselectable:             Maybe(bool),
	initial_focus_item_id:            string,
	persistent_hover:                 bool, // the panel always shows the focused row, at once
	submenu_pointer_intent:           bool, // the submenu stays while the mouse moves towards it
	submenu_hover_delay:              Maybe(f64), // 500 ms
	reserve_submenu_space:            Action_List_Reserve_Space,
	hide_default_keybinding_tooltip:  bool,
	stop_toolbar_pointer_propagation: bool, // for toolbars that change the list
	tab_through_item_actions:         bool,
	secondary_heading:                string, // at the right of the filter
	footer_text:                      string,
	footer_action:                    ^base.Action, // its label in the text is a link
	header_text:                      string,
	header_icon:                      Maybe(base.Theme_Icon),
	header_link:                      Maybe(Action_List_Link),
	header_action:                    ^base.Action,
	header_dismiss:                   proc(data: rawptr), // adds a close button to the header
	class_name:                       string,

	// Of the popup
	widget_class_name:                string,
	close_animation:                  Maybe(base_ui.Context_View_Close_Animation),
	anchor_position:                  Maybe(base.Anchor_Position),
	preferred_anchor_position:        Maybe(base.Anchor_Position), // if there is space
	use_full_height:                  bool,
	// The height of everything in the popup but the rows. Default: the header, filter and footer, padding and border.
	get_popup_chrome_height:          proc(data: rawptr, list_element: ^dom.Element) -> f64,
}

Action_List_Update_Options :: struct {
	preserve_hover:           bool, // when the open panel belongs to an item that is still there, by id
	preserve_scroll_position: bool,
	focus_filter:             bool, // the focus goes to the filter instead of the updated item
	animate_item_move:        bool,
}

@(private)
Action_List_Set :: struct {
	refs:       int,
	using kept: Action_List_Items,
}

@(private = "file")
Filter_Request :: struct {
	widget: ^Action_List_Widget, // nil when superseded
	source: ^base.Cancellation_Token_Source,
	refs:   int,
}

// The parent puts header_container, filter_container, dom_node and footer_container into the document. Fields are read-only.
Action_List_Widget :: struct {
	services:                ^platform.Services,
	dom_node:                ^dom.Element, // retained, like the others
	header_container:        ^dom.Element, // or nil
	filter_container:        ^dom.Element, // or nil
	footer_container:        ^dom.Element, // or nil
	filter_input:            ^dom.Element, // or nil
	list:                    ^base_ui.List,
	on_did_request_layout:   base.Emitter(struct{}), // the visible items changed
	supports_preview:        bool,
	delegate:                Action_List_Delegate,
	options:                 Action_List_Options,
	custom:                  base_ui.List_Accessibility_Provider,

	set:                     ^Action_List_Set,
	all:                     [dynamic]^Action_List_Item,
	visible:                 [dynamic]^Action_List_Item, // in the list
	initial_focus_item_id:   string, // owned
	collapsed:               map[string]struct{}, // sections; owned keys
	group_titles:            map[int]string, // by index
	measured_heights:        map[^Action_List_Item]f64,
	rows:                    map[^Action_List_Item]^Action_List_Row,
	toggle_labels:           map[^Action_List_Item]^Action_List_Toggle_Label,
	filter_text:             string, // owned
	filter_request:          ^Filter_Request,
	source:                  ^base.Cancellation_Token_Source,
	store:                   base.Disposable_Store,
	hover_wait:              base.Disposable,
	initial_mouse_move:      base.Disposable,
	visible_update:          base.Disposable,
	visible_keys:            map[u64]struct{}, // of the items that were visible
	can_prefetch:            bool,
	disposed:                bool,
	composing:               bool,
	measuring_width:         bool,
	suppress_hover:          bool,
	hover_enabled:           bool,
	ignore_initial_hover:    bool,
	keyboard_navigation:     Maybe(bool),
	has_laid_out:            bool,

	// The panel
	panel_container:         ^dom.Element,
	panel:                   ^Action_List_Panel, // or nil
	current:                 ^Action_List_Item, // whose panel is open
	pending:                 ^Action_List_Item, // whose panel will open
	pending_pointer:         [2]f64,
	hide_timer, show_timer:  base.Timeout_Timer,
	panel_side:              Maybe(base_ui.Hover_Position), // Left or Right
	pointer_origin:          Maybe([2]f64),
	pointer_grace_deadline:  Maybe(f64),
	panel_anchor:            ^dom.Element, // retained
	item_move:               dom.Animation_Handle,
}

@(private = "file")
LINE_HEIGHT :: 24
@(private = "file")
HEADER_HEIGHT :: 24
@(private = "file")
SEPARATOR_HEIGHT :: 8

@(private)
action_list_set_create :: proc(items: Action_List_Items) -> ^Action_List_Set {
	s := make_new(Action_List_Set)
	s.refs, s.kept = 1, items
	s.items = slice.clone(items.items, heap())
	return s
}

@(private)
action_list_set_release :: proc(s: ^Action_List_Set) {
	if s == nil do return
	s.refs -= 1
	if s.refs == 0 do base.set_timeout(0, s, proc(data: rawptr) {
		s := (^Action_List_Set)(data)
		if s.drop != nil do s.drop(s.data, s.items)
		delete(s.items, heap())
		free(s, heap())
	})
}

// Free with action_list_widget_destroy, also in callbacks. `user` names the list in error messages. The procedures of
// `accessibility_provider` get ^Action_List_Item and replace the default ones where they are set.
action_list_widget_create :: proc(
	services: ^platform.Services,
	doc: ^dom.Document,
	user: string,
	supports_preview: bool,
	items: Action_List_Items,
	delegate: Action_List_Delegate,
	options := Action_List_Options{},
	accessibility_provider := base_ui.List_Accessibility_Provider{},
) -> ^Action_List_Widget {
	context.allocator = heap()
	w := make_new(Action_List_Widget)
	w.services, w.supports_preview, w.delegate, w.options, w.custom = services, supports_preview, delegate, options, accessibility_provider
	o := &w.options
	w.initial_focus_item_id = clone(options.initial_focus_item_id)
	w.filter_text = clone(options.initial_filter_value if options.show_filter else "")
	w.hover_enabled, w.ignore_initial_hover = true, true
	w.all.allocator, w.visible.allocator, w.store.items.allocator = heap(), heap(), heap()
	w.collapsed.allocator, w.group_titles.allocator, w.measured_heights.allocator = heap(), heap(), heap()
	w.rows.allocator, w.toggle_labels.allocator, w.visible_keys.allocator = heap(), heap(), heap()
	w.source = base.cancellation_token_source_create()
	w.set = action_list_set_create(items)
	append(&w.all, ..items.items)
	for section in options.collapsed_by_default do if section not_in w.collapsed do w.collapsed[clone(section)] = {}

	w.dom_node = dom.node_retain(base_ui.emmet(doc, "div.actionList"))
	dom.toggle_class(w.dom_node, "inline-description", o.inline_description)
	dom.toggle_class(w.dom_node, "wrap-details", o.wrap_details)
	add_class(w.dom_node, strings.trim_space(o.class_name))
	action_list_create_panel_container(w)
	create_list(w, user)
	create_filter(w)
	create_header_and_footer(w)
	apply_filter(w)
	if len(w.visible) > 0 && !o.defer_initial_focus do focus_checked_or_first(w)

	listen(w, w.dom_node, .Key_Down, on_right_arrow)
	listen(w, w.dom_node, .Key_Down, handle_tab_through_panel, true)
	if w.filter_input != nil || o.on_type != nil do listen(w, w.dom_node, .Key_Down, on_type_key)
	return w
}

action_list_widget_destroy :: proc(w: ^Action_List_Widget) {
	if w.disposed do return
	w.disposed = true
	action_list_hide_panel(w)
	base.cancellation_token_source_cancel(w.source)
	end_filter_request(w)
	base.dispose(&w.hover_wait)
	base.dispose(&w.initial_mouse_move)
	base.dispose(&w.visible_update)
	base.store_destroy(&w.store)
	base.emitter_destroy(&w.on_did_request_layout)
	for el in ([?]^dom.Element{w.dom_node, w.header_container, w.filter_container, w.footer_container}) do if el != nil && el.parent != nil do dom.remove(el)
	// A callback of the list may be running.
	base.set_timeout(0, w, proc(data: rawptr) {
		w := (^Action_List_Widget)(data)
		base_ui.list_destroy(w.list)
		release_node(&w.panel_anchor)
		release_node(&w.panel_container)
		release_node(&w.dom_node)
		release_node(&w.filter_input)
		release_node(&w.header_container)
		release_node(&w.filter_container)
		release_node(&w.footer_container)
		base.cancellation_token_source_destroy(w.source)
		for _, label in w.toggle_labels do action_list_toggle_label_destroy(label)
		for section in w.collapsed do drop(section)
		action_list_set_release(w.set)
		drop(w.initial_focus_item_id)
		drop(w.filter_text)
		delete(w.all)
		delete(w.visible)
		delete(w.collapsed)
		delete(w.group_titles)
		delete(w.measured_heights)
		delete(w.rows)
		delete(w.toggle_labels)
		delete(w.visible_keys)
		// After the items: their `drop` runs in the next turn and may need the same data.
		base.set_timeout(0, w, proc(data: rawptr) {
			w := (^Action_List_Widget)(data)
			if w.delegate.dispose != nil do w.delegate.dispose(w.delegate.data)
			free(w, heap())
		})
	})
}

@(private)
listen :: proc(w: ^Action_List_Widget, node: ^dom.Node, type: dom.Event_Type, call: proc(data: rawptr, e: ^dom.Event), capture := false) {
	base.store_add(&w.store, dom.add_listener(node, type, w, call, {capture = capture}))
}

// #region Creation

@(private = "file")
create_list :: proc(w: ^Action_List_Widget, user: string) {
	item_of :: proc(element: rawptr) -> ^Action_List_Item {return (^Action_List_Item)(element)}
	provider := base_ui.List_Accessibility_Provider {
		view = {
			data = w,
			get_set_size = proc(data, element: rawptr, index, list_length: int) -> int {
				w := (^Action_List_Widget)(data)
				if w.custom.get_set_size != nil do return w.custom.get_set_size(w.custom.data, element, index, list_length)
				count := 0
				for item in w.visible do if item.kind == .Action do count += 1
				return count
			},
			get_pos_in_set = proc(data, element: rawptr, index: int) -> int {
				w := (^Action_List_Widget)(data)
				if w.custom.get_pos_in_set != nil do return w.custom.get_pos_in_set(w.custom.data, element, index)
				count := 0
				for item in w.visible[:min(index + 1, len(w.visible))] do if item.kind == .Action do count += 1
				return max(count, 1)
			},
			get_role = proc(data, element: rawptr) -> string {
				w := (^Action_List_Widget)(data)
				if w.custom.get_role != nil do return w.custom.get_role(w.custom.data, element)
				return "option" if item_of(element).kind == .Action else "separator"
			},
		},
		get_aria_label = proc(data, element: rawptr) -> base_ui.List_Aria_Label {
			w := (^Action_List_Widget)(data)
			if w.custom.get_aria_label != nil do return w.custom.get_aria_label(w.custom.data, element)
			return action_list_aria_label(w, item_of(element))
		},
		get_widget_aria_label = proc(data: rawptr) -> base_ui.List_Aria_Label {
			w := (^Action_List_Widget)(data)
			if w.custom.get_widget_aria_label != nil do return w.custom.get_widget_aria_label(w.custom.data)
			return "Action Widget"
		},
		get_widget_role = proc(data: rawptr) -> string {
			w := (^Action_List_Widget)(data)
			return w.custom.get_widget_role(w.custom.data) if w.custom.get_widget_role != nil else "listbox"
		},
		on_did_change_active_descendant = w.custom.on_did_change_active_descendant,
	}
	if w.custom.is_checked != nil do provider.is_checked = proc(data, element: rawptr) -> base_ui.List_Checked {
		w := (^Action_List_Widget)(data)
		return w.custom.is_checked(w.custom.data, element)
	}
	if w.custom.get_aria_level != nil do provider.get_aria_level = proc(data, element: rawptr) -> Maybe(int) {
		w := (^Action_List_Widget)(data)
		return w.custom.get_aria_level(w.custom.data, element)
	}
	if w.custom.get_active_descendant_id != nil do provider.get_active_descendant_id = proc(data, element: rawptr) -> string {
		w := (^Action_List_Widget)(data)
		return w.custom.get_active_descendant_id(w.custom.data, element)
	}

	renderers := action_list_renderers(w)
	// Not inside the call: functions in a typed literal among the arguments break the code generation of Odin dev-2026-09.
	navigation := base_ui.List_Keyboard_Navigation_Label_Provider {
		get_keyboard_navigation_label = proc(_: rawptr, element: rawptr) -> (string, bool) {
			item := item_of(element)
			return item.label, item.kind == .Action
		},
	}
	w.list = base_ui.list_create(user, w.dom_node, {
		data = w,
		get_height = proc(data, element: rawptr) -> f64 {return item_height((^Action_List_Widget)(data), item_of(element))},
		get_template_id = proc(data, element: rawptr) -> string {return action_list_template_id(item_of(element))},
		has_dynamic_height = proc(data, element: rawptr) -> bool {return (^Action_List_Widget)(data).options.wrap_details && item_of(element).detail != ""},
		set_dynamic_height = proc(data, element: rawptr, height: f64) {(^Action_List_Widget)(data).measured_heights[item_of(element)] = height},
	}, renderers[:], {
		support_dynamic_heights = w.options.wrap_details,
		// The layer of this optimization clips the focus outline of the rows.
		transform_optimization = false,
		keyboard_support = false,
		multiple_selection_support = !w.options.no_multiple_selection,
		type_navigation_enabled = !w.options.show_filter && w.options.on_type == nil,
		keyboard_navigation_label_provider = navigation,
		accessibility_provider = provider,
	})
	base_ui.list_style(w.list, DEFAULT_LIST_STYLES)
	html := base_ui.list_get_html_element(w.list)
	if multi, ok := w.options.aria_multiselectable.?; ok do dom.set_attribute(html, "aria-multiselectable", "true" if multi else "false")

	listen(w, html, .Key_Down, proc(data: rawptr, _: ^dom.Event) {set_keyboard_navigation((^Action_List_Widget)(data), true)})
	listen(w, html, .Mouse_Move, proc(data: rawptr, e: ^dom.Event) {
		if e.movement_x == 0 && e.movement_y == 0 do return
		if row := dom.closest(e.target, ".monaco-list-row.action"); row != nil && !dom.has_class(row, "option-disabled") {
			set_keyboard_navigation((^Action_List_Widget)(data), false)
		}
	})
	view := w.list.view
	base.subscribe(&view.on_mouse_click, w, proc(data: rawptr, e: base_ui.List_Mouse_Event) {
		w := (^Action_List_Widget)(data)
		if !w.disposed && e.element != nil && focus_condition(nil, e.element) do base_ui.list_set_focus(w.list, nil)
	})
	// A menu from the keyboard may appear below a mouse that does not move: that must not move the focus.
	base.subscribe(&view.on_mouse_over, w, proc(data: rawptr, e: base_ui.List_Mouse_Event) {
		if w := (^Action_List_Widget)(data); !w.ignore_initial_hover do action_list_on_hover(w, e)
	})
	w.initial_mouse_move = base.subscribe(&view.on_mouse_move, w, proc(data: rawptr, e: base_ui.List_Mouse_Event) {
		w := (^Action_List_Widget)(data)
		if e.browser_event.movement_x == 0 && e.browser_event.movement_y == 0 do return
		base.dispose(&w.initial_mouse_move)
		w.ignore_initial_hover = false
		action_list_on_hover(w, e)
	})
	base.subscribe(&view.on_mouse_down, w, proc(data: rawptr, e: base_ui.List_Mouse_Event) {
		w := (^Action_List_Widget)(data)
		base.dispose(&w.initial_mouse_move)
		w.ignore_initial_hover = false
		if e.element != nil && item_of(e.element).item != nil && focus_condition(nil, e.element) do set_keyboard_navigation(w, false)
	})
	base.subscribe(&w.list.on_did_change_focus, w, proc(data: rawptr, _: base_ui.List_Event) {
		w := (^Action_List_Widget)(data)
		if w.disposed do return
		action_list_update_toolbar_focusability(w)
		if w.options.filter_as_combobox do update_filter_active_descendant(w)
		on_focus(w)
	})
	base.subscribe(&w.list.on_did_change_selection, w, on_selection)

	base.store_add(&w.store, base_ui.schedule_at_next_animation_frame(w.dom_node.doc, w, proc(data: rawptr) {(^Action_List_Widget)(data).can_prefetch = true}))
	base.subscribe(base_ui.list_view_on_did_scroll(view), w, proc(data: rawptr, e: base.Scroll_Event) {
		w := (^Action_List_Widget)(data)
		if w.disposed || w.measuring_width do return
		action_list_layout_panel(w)
		if w.can_prefetch && e.scroll_top_changed && w.visible_update.dispose == nil {
			w.visible_update = base_ui.schedule_at_next_animation_frame(w.dom_node.doc, w, update_visible_items)
		}
	})
}

@(private = "file")
update_visible_items :: proc(data: rawptr) {
	w := (^Action_List_Widget)(data)
	w.visible_update = {}
	first := max(0, base_ui.list_first_visible_index(w.list))
	last := min(len(w.visible) - 1, base_ui.list_last_visible_index(w.list))
	appeared := make([dynamic]^Action_List_Item, context.temp_allocator)
	previous := w.visible_keys
	w.visible_keys = make(map[u64]struct{}, heap())
	if first <= last do for item in w.visible[first:last + 1] {
		key := hash.fnv64a(transmute([]byte)item.id) if item.id != "" else u64(uintptr(item))
		w.visible_keys[key] = {}
		if key not_in previous && item.on_did_become_visible != nil do append(&appeared, item)
	}
	delete(previous)
	for item in appeared do if !w.disposed do item.on_did_become_visible(item.data)
}

@(private = "file")
create_filter :: proc(w: ^Action_List_Widget) {
	o := &w.options
	if !o.show_filter && o.secondary_heading == "" do return
	w.filter_container = dom.node_retain(base_ui.emmet(w.dom_node.doc, "div.action-list-filter"))
	row := base_ui.append_emmet(w.filter_container, "div.action-list-filter-row")
	if o.show_filter {
		input := dom.node_retain(base_ui.append_emmet(row, "input.action-list-filter-input", {"type", "text"}))
		w.filter_input = input
		placeholder := o.filter_placeholder if o.filter_placeholder != "" else "Search..."
		dom.set_attribute(input, "placeholder", placeholder)
		dom.control_set_value(input, utf16(w.filter_text))
		dom.set_attribute(input, "aria-label", "Filter items")
		listen(w, input, .Key_Down, on_filter_key)
		if o.tab_through_item_actions do listen(w, input, .Key_Down, handle_tab_through_panel, true)

		if o.filter_as_combobox {
			html := base_ui.list_get_html_element(w.list)
			dom.set_id(html, w.list.view.dom_id)
			dom.set_attribute(input, "role", "combobox")
			dom.set_attribute(input, "aria-label", placeholder)
			dom.set_attribute(input, "aria-autocomplete", "list")
			dom.set_attribute(input, "aria-expanded", "true")
			dom.set_attribute(input, "aria-controls", w.list.view.dom_id)
			listen(w, input, .Focus, proc(data: rawptr, _: ^dom.Event) {update_filter_active_descendant((^Action_List_Widget)(data))})
			listen(w, input, .Blur, proc(data: rawptr, _: ^dom.Event) {update_filter_active_descendant((^Action_List_Widget)(data))})
			listen(w, input, .Key_Down, on_combobox_key)
		}
		if len(o.filter_actions) > 0 {
			bar := base_ui.action_bar_create(base_ui.append_emmet(row, "div.action-list-filter-actions"))
			base_ui.action_bar_push(bar, o.filter_actions, {icon = true, label = false})
			base.store_add(&w.store, base.to_disposable(bar, proc(data: rawptr) {base_ui.action_bar_destroy((^base_ui.Action_Bar)(data))}))
		}

		// While an input method composes, the text is not final. Filtering then would disturb its window.
		listen(w, input, .Composition_Start, proc(data: rawptr, _: ^dom.Event) {
			w := (^Action_List_Widget)(data)
			w.composing = true
			if w.filter_request != nil do base.cancellation_token_source_cancel(w.filter_request.source)
		})
		listen(w, input, .Composition_End, proc(data: rawptr, _: ^dom.Event) {
			w := (^Action_List_Widget)(data)
			w.composing = false
			on_filter_value(w)
		})
		listen(w, input, .Input, proc(data: rawptr, _: ^dom.Event) {on_filter_value((^Action_List_Widget)(data))})
	}
	if o.secondary_heading != "" do dom.set_text_utf8(base_ui.append_emmet(row, "div.action-list-filter-label"), o.secondary_heading)
}

@(private = "file")
on_filter_value :: proc(w: ^Action_List_Widget) {
	value := utf8_value(w.filter_input)
	cancelled := w.filter_request != nil && base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(w.filter_request.source))
	if w.composing || value == w.filter_text && !cancelled do return
	assign(&w.filter_text, value)
	apply_or_update_filter(w)
	if !w.disposed && w.options.on_did_change_filter != nil do w.options.on_did_change_filter(w.options.data, value)
}

@(private = "file")
utf8_value :: proc(input: ^dom.Element) -> string {return base.utf16_to_string(dom.control_value(input), context.temp_allocator)}

@(private = "file")
on_filter_key :: proc(data: rawptr, e: ^dom.Event) {
	w := (^Action_List_Widget)(data)
	set_keyboard_navigation(w, true)
	if e.is_composing || dom.closest(w.filter_input, ".action-list-submenu-panel") == nil do return
	k := base_ui.standard_keyboard_event(e)
	is_command := false
	if w.services.keybindings != nil {
		result := platform.keybinding_service_soft_dispatch(w.services.keybindings, to_keyboard_event(&k), w.filter_input)
		is_command = result.kind == .Kb_Found && (result.command_id == ACCEPT_SELECTED_ACTION_COMMAND || result.command_id == PREVIEW_SELECTED_ACTION_COMMAND || result.command_id == "toggleSectionCodeAction")
	}
	// The caret keys edit the text: the left arrow only leaves the submenu when the caret is at the start.
	start, end, _ := dom.control_selection(w.filter_input)
	moves_caret := e.key == "ArrowRight" || e.key == "Home" || e.key == "End" || e.key == "ArrowLeft" && (start != 0 || end != 0)
	if is_command || moves_caret || is_printable(e) do dom.stop_propagation(e)
}

@(private = "file")
is_printable :: proc(e: ^dom.Event) -> bool {return utf8.rune_count_in_string(e.key) == 1 && !e.ctrl_key && !e.meta_key && !e.alt_key}

@(private = "file")
on_combobox_key :: proc(data: rawptr, e: ^dom.Event) {
	w := (^Action_List_Widget)(data)
	if w.composing || e.is_composing || e.key == "ArrowLeft" || e.key == "ArrowRight" || e.key == "Home" || e.key == "End" {
		dom.stop_propagation(e)
		return
	}
	navigates := e.key == "ArrowUp" || e.key == "ArrowDown"
	if !navigates && e.key != "Enter" do return
	if e.ctrl_key || e.meta_key || e.alt_key || e.shift_key {
		if navigates do dom.stop_propagation(e)
		return
	}
	base_ui.event_helper_stop(e, true)
	switch e.key {
	case "ArrowUp": action_list_widget_focus_previous(w)
	case "ArrowDown": action_list_widget_focus_next(w)
	case: action_list_widget_accept_selected(w)
	}
}

@(private = "file")
create_header_and_footer :: proc(w: ^Action_List_Widget) {
	o, doc := &w.options, w.dom_node.doc
	described_by := make([dynamic]string, context.temp_allocator)
	if o.footer_text != "" {
		w.footer_container = dom.node_retain(base_ui.emmet(doc, "div.action-list-footer"))
		id := fmt.tprintf("action-list-footer-%s", base.generate_uuid(context.temp_allocator))
		dom.set_id(w.footer_container, id)
		append(&described_by, id)
		append_text_with_link(w, w.footer_container, o.footer_text, o.footer_action, false)
	}
	if o.header_text != "" {
		w.header_container = dom.node_retain(base_ui.emmet(doc, "div.action-list-header"))
		if icon, ok := o.header_icon.?; ok {
			el := base_ui.append_emmet(w.header_container, "span.action-list-header-icon", {"aria-hidden", "true"})
			dom.add_class(el, base.theme_icon_as_class_name(icon, context.temp_allocator))
		}
		text := base_ui.append_emmet(w.header_container, "span.action-list-header-text")
		if o.header_action != nil {
			// The link announces its action, so the list announces the text.
			id := fmt.tprintf("action-list-header-%s", base.generate_uuid(context.temp_allocator))
			dom.set_id(text, id)
			inject_at(&described_by, 0, id)
		}
		append_text_with_link(w, text, o.header_text, o.header_action, true)

		listen(w, w.header_container, .Mouse_Enter, proc(data: rawptr, _: ^dom.Event) {
			w := (^Action_List_Widget)(data)
			if w.options.persistent_hover {
				action_list_cancel_show(w)
				action_list_reset_pointer(w)
			} else if !action_list_is_panel_pinned(w) {
				action_list_hide_panel(w)
			}
		})
		if link, ok := o.header_link.?; ok {
			append_text(text, " ")
			l := link_create(w.services, text, {label = link.label, href = link.uri})
			base.store_add(&w.store, base.to_disposable(l, proc(data: rawptr) {link_destroy((^Link)(data))}))
		}
		if o.header_dismiss != nil {
			button := base_ui.append_emmet(w.header_container, "span.action-list-header-dismiss", {"role", "button"}, {"tabindex", "0"}, {"aria-label", "Dismiss"})
			append_icon(button, base.CODICON_CLOSE)
			listen(w, button, .Mouse_Up, proc(data: rawptr, _: ^dom.Event) {dismiss_header((^Action_List_Widget)(data))})
			listen(w, button, .Key_Down, proc(data: rawptr, e: ^dom.Event) {
				if e.key != "Enter" && e.key != " " do return
				dom.prevent_default(e)
				dismiss_header((^Action_List_Widget)(data))
			})
		}
	}
	if len(described_by) > 0 do dom.set_attribute(base_ui.list_get_html_element(w.list), "aria-describedby", strings.join(described_by[:], " ", context.temp_allocator))
}

@(private = "file")
dismiss_header :: proc(w: ^Action_List_Widget) {
	w.options.header_dismiss(w.options.data)
	if w.disposed || w.header_container == nil do return
	// Move the focus first: losing it would close the popup.
	action_list_widget_focus(w)
	header := w.header_container
	w.header_container = nil
	dom.remove(header)
	base.set_timeout(0, header, proc(data: rawptr) {dom.node_release((^dom.Element)(data))})
	base.fire(&w.on_did_request_layout, struct{}{})
}

// The last occurrence of the action's label becomes a link. Tab reaches it from the list, Shift+Tab if it is before the list.
@(private = "file")
append_text_with_link :: proc(w: ^Action_List_Widget, container: ^dom.Element, text: string, action: ^base.Action, before: bool) {
	Text_Link :: struct {
		widget: ^Action_List_Widget,
		action: ^base.Action,
		link:   ^Link,
		before: bool,
	}
	at := strings.last_index(text, action.label) if action != nil else -1
	if at < 0 {
		append_text(container, text)
		return
	}
	append_text(container, text[:at])
	t := make_new(Text_Link)
	t.widget, t.action, t.before = w, action, before
	label := base_ui.emmet(container.doc, "span")
	dom.set_text_utf8(label, action.label)
	t.link = link_create(w.services, container, {label = label, href = "#", title = action.tooltip}, {data = t, opener = proc(data: rawptr, _: string) {
		base.promise_release(base.action_run((^Text_Link)(data).action))
	}})
	link_set_enabled(t.link, action.enabled)
	dom.set_attribute(t.link.el, "aria-label", action.tooltip if action.tooltip != "" else action.label)
	dom.set_attribute(t.link.el, "aria-haspopup", "dialog")
	append_text(container, text[at + len(action.label):])

	is_tab :: proc(e: ^dom.Event, shift: bool) -> bool {return e.key == "Tab" && e.shift_key == shift && !e.ctrl_key && !e.alt_key && !e.meta_key}
	base.store_add(&w.store, dom.add_listener(w.dom_node, .Key_Down, t, proc(data: rawptr, e: ^dom.Event) {
		t := (^Text_Link)(data)
		if !is_tab(e, t.before) || !t.action.enabled || !base_ui.list_is_dom_focused(t.widget.list) do return
		base_ui.event_helper_stop(e, true)
		dom.focus(t.link.el)
	}, {capture = true}))
	base.store_add(&w.store, dom.add_listener(t.link.el, .Key_Down, t, proc(data: rawptr, e: ^dom.Event) {
		t := (^Text_Link)(data)
		if e.key == "Escape" {
			base_ui.event_helper_stop(e, true)
			action_list_widget_hide(t.widget, true)
		} else if is_tab(e, !t.before) {
			base_ui.event_helper_stop(e, true)
			base_ui.list_dom_focus(t.widget.list)
		}
	}))
	base.store_add(&w.store, base.to_disposable(t, proc(data: rawptr) {
		link_destroy((^Text_Link)(data).link)
		free_later(data)
	}))
}

// #endregion

// #region Filter and sections

@(private)
action_list_reserves_submenu_space :: proc(w: ^Action_List_Widget) -> bool {
	switch w.options.reserve_submenu_space {
	case .Always: return true
	case .Never: return false
	case .When_Used: // A button shows only in its own row, so other rows keep no room for it.
		for item in w.all do if action_item_has_submenu_indicator(item) && item.submenu_button == nil do return true
	}
	return false
}

@(private)
action_list_toggle_section :: proc(w: ^Action_List_Widget, name: string) {
	section := strings.clone(name, context.temp_allocator)
	expanding := section in w.collapsed
	if expanding {
		key, _ := delete_key(&w.collapsed, section)
		drop(key)
	} else {
		w.collapsed[clone(section)] = {}
		focused := action_list_widget_get_focused(w)
		if focused != nil && focused.section == section && !focused.is_section_toggle {
			for item, i in w.visible do if item.section == section && item.is_section_toggle {
				base_ui.list_set_focus(w.list, {i})
				break
			}
		}
	}
	if w.options.on_did_toggle_section != nil do w.options.on_did_toggle_section(w.options.data, section, !expanding)
	if w.disposed do return
	apply_filter(w)
	// A popup of a fixed height cannot grow, so the new rows might be out of view.
	if expanding do for item, i in w.visible do if item.section == section && !item.is_section_toggle {
		base_ui.list_reveal(w.list, i)
		break
	}
}

@(private = "file")
release_filter_request :: proc(r: ^Filter_Request) {
	r.refs -= 1
	if r.refs > 0 do return
	base.cancellation_token_source_destroy(r.source)
	free(r, heap())
}

@(private = "file")
end_filter_request :: proc(w: ^Action_List_Widget) {
	r := w.filter_request
	if r == nil do return
	w.filter_request = nil
	base.cancellation_token_source_cancel(r.source)
	r.widget = nil
	release_filter_request(r)
}

@(private = "file")
apply_or_update_filter :: proc(w: ^Action_List_Widget) {
	if w.delegate.on_filter == nil {
		apply_filter(w)
		return
	}
	end_filter_request(w)
	r := make_new(Filter_Request)
	r.widget, r.refs, r.source = w, 2, base.cancellation_token_source_create()
	w.filter_request = r
	p := w.delegate.on_filter(w.delegate.data, w.filter_text, base.cancellation_token_source_token(r.source))
	base.promise_then(p, r, proc(data: rawptr, items: Action_List_Items, err: base.Error) {
		r := (^Filter_Request)(data)
		defer release_filter_request(r)
		if err != nil { // best effort
			forget_filter_request(r)
			return
		}
		set := action_list_set_create(items)
		if r.widget == nil || base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(r.source)) {
			action_list_set_release(set)
			return
		}
		w := r.widget
		forget_filter_request(r)
		old := replace_items(w, set)
		apply_filter(w, true)
		retire_items(w, old)
	}, proc(data: rawptr) {release_filter_request((^Filter_Request)(data))})
	base.promise_release(p)
}

// A cancelled request stays, so that a composition that ends with the same text searches again.
@(private = "file")
forget_filter_request :: proc(r: ^Filter_Request) {
	w := r.widget
	if w == nil || w.filter_request != r || base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(r.source)) do return
	w.filter_request = nil
	r.widget = nil
	release_filter_request(r)
}

@(private = "file")
Old_Items :: struct {
	set:    ^Action_List_Set,
	labels: map[^Action_List_Item]^Action_List_Toggle_Label,
}

// The old items stay valid until retire_items, which comes after the splice.
@(private = "file")
replace_items :: proc(w: ^Action_List_Widget, set: ^Action_List_Set) -> Old_Items {
	old := Old_Items{w.set, w.toggle_labels}
	w.set = set
	w.toggle_labels = make(map[^Action_List_Item]^Action_List_Toggle_Label, heap())
	clear(&w.all)
	append(&w.all, ..set.items)
	clear(&w.measured_heights)
	if w.pending != nil && !slice.contains(w.all[:], w.pending) do action_list_cancel_show(w)
	return old
}

@(private = "file")
retire_items :: proc(w: ^Action_List_Widget, old: Old_Items) {
	// The panel of an item that is gone
	if w.current != nil && !slice.contains(w.all[:], w.current) && !slice.contains(w.visible[:], w.current) do action_list_hide_panel(w)
	for _, label in old.labels do action_list_toggle_label_destroy(label)
	delete(old.labels)
	action_list_set_release(old.set)
}

@(private = "file")
matches_filter :: proc(item: ^Action_List_Item, filter: string) -> bool {
	has :: proc(text, filter: string) -> bool {return text != "" && strings.contains(base.text_to_lower_case(text, context.temp_allocator), filter)}
	description := ""
	switch text in item.description {
	case string: description = text
	case base.Markdown_String: description = text.value
	}
	if has(item.label, filter) || has(description, filter) || has(item.filter_text, filter) do return true
	if item.toolbar_labels do for action in item.toolbar_actions do if has(action.label, filter) do return true
	return false
}

@(private = "file")
compute_visible :: proc(w: ^Action_List_Widget, filter: string) {
	visible := &w.visible
	clear(visible)
	if filter != "" {
		separator: ^Action_List_Item
		section := make([dynamic]^Action_List_Item, context.temp_allocator)
		has_match := false
		flush :: proc(visible, section: ^[dynamic]^Action_List_Item, separator: ^^Action_List_Item, has_match: ^bool) {
			if separator^ != nil && has_match^ do append(visible, separator^)
			append(visible, ..section[:])
			clear(section)
			separator^, has_match^ = nil, false
		}
		for item in w.all {
			switch {
			case item.kind == .Header:
			case item.kind == .Separator:
				flush(visible, &section, &separator, &has_match)
				separator = item if item.label != "" else nil
			case item.show_always: append(&section, item)
			case item.is_section_toggle:
			case item.filter_items != nil:
				all := matches_filter(item, filter)
				for child in item.filter_items do if all || matches_filter(child, filter) {
					append(&section, child)
					has_match = true
				}
			case matches_filter(item, filter):
				append(&section, item)
				has_match = true
			}
		}
		flush(visible, &section, &separator, &has_match)
	} else {
		for item in w.all {
			is_toggle := item.kind == .Action && item.is_section_toggle
			if item.kind != .Header && !is_toggle && item.section != "" && item.section in w.collapsed do continue
			append(visible, item)
		}
	}

	// Remove separators without actions below, and dividers without a label at the top.
	has_action_after := false
	for i := len(visible) - 1; i >= 0; i -= 1 {
		item := visible[i]
		if item.kind == .Action do has_action_after = true
		if item.kind != .Separator do continue
		keep := has_action_after
		has_action_after = false
		if keep && item.label == "" {
			keep = false
			for before in visible[:i] do if before.kind == .Action {
				keep = true
				break
			}
		}
		if !keep do ordered_remove(visible, i)
	}
}

@(private)
apply_filter :: proc(w: ^Action_List_Widget, skip_text_filter := false, fire_layout := true, focus_item_id := "") {
	dom.animation_cancel(w.item_move)
	focused := action_list_widget_get_focused(w)
	wanted := focus_item_id if focus_item_id != "" else focused.id if focused != nil else ""
	wanted = strings.clone(wanted, context.temp_allocator)
	previous := base_ui.list_length(w.list)
	compute_visible(w, "" if skip_text_filter else base.text_to_lower_case(w.filter_text, context.temp_allocator))

	clear(&w.group_titles)
	if w.options.show_group_title_on_first_item {
		seen := make(map[string]struct{}, context.temp_allocator)
		for item, i in w.visible do if group, ok := item.group.?; ok && item.kind == .Action && group.title != "" && group.title not_in seen {
			seen[group.title] = {}
			w.group_titles[i] = group.title
		}
	}

	// The splice removes rows, which may take the focus with them.
	filter_has_focus := w.filter_input != nil && base_ui.is_active_element(w.filter_input)
	list_has_focus := base_ui.is_ancestor_of_active_element(base_ui.list_get_html_element(w.list))
	splice_all(w, previous, w.visible[:])
	if fire_layout do base.fire(&w.on_did_request_layout, struct{}{})
	if w.disposed do return

	restore :: proc(w: ^Action_List_Widget, id: string) -> bool {
		if id == "" do return false
		for item, i in w.visible do if item.id == id {
			base_ui.list_set_focus(w.list, {i})
			if !w.disposed do base_ui.list_reveal(w.list, i)
			return true
		}
		return false
	}
	if filter_has_focus {
		dom.focus(w.filter_input)
		// Enter works without the arrow keys.
		if !restore(w, wanted) do focus_checked_or_first(w)
	} else if w.has_laid_out && (focused != nil || focus_item_id != "") {
		restored := restore(w, wanted)
		if list_has_focus {
			if !restored do focus_checked_or_first(w)
			base_ui.list_dom_focus(w.list)
		}
	}
}

@(private = "file")
splice_all :: proc(w: ^Action_List_Widget, delete_count: int, items: []^Action_List_Item) {
	elements := make([]rawptr, len(items), context.temp_allocator)
	for item, i in items do elements[i] = item
	base_ui.list_splice(w.list, 0, delete_count, elements)
}

// #endregion

// #region Focus

@(private)
focus_condition :: proc(_: rawptr, element: rawptr) -> bool {
	item := (^Action_List_Item)(element)
	return item.kind == .Action && (!item.disabled || item.focusable_when_disabled)
}

@(private = "file")
FOCUSABLE :: base_ui.List_Filter{call = focus_condition}

@(private)
set_keyboard_navigation :: proc(w: ^Action_List_Widget, value: Maybe(bool)) {
	if w.keyboard_navigation == value do return
	w.keyboard_navigation = value
	keyboard, known := value.?
	html := base_ui.list_get_html_element(w.list)
	dom.toggle_class(html, "keyboard-navigation", known && keyboard)
	dom.toggle_class(html, "mouse-navigation", known && !keyboard)
}

@(private = "file")
focused_index :: proc(w: ^Action_List_Widget) -> (index: int, ok: bool) {
	focus := base_ui.list_get_focus(w.list)
	if len(focus) == 0 || focus[0] >= base_ui.list_length(w.list) do return -1, false
	return focus[0], true
}

@(private = "file")
update_filter_active_descendant :: proc(w: ^Action_List_Widget) {
	if w.filter_input == nil do return
	if i, ok := focused_index(w); ok && base_ui.is_active_element(w.filter_input) do dom.set_attribute(w.filter_input, "aria-activedescendant", base_ui.list_get_element_id(w.list, i))
	else do dom.remove_attribute(w.filter_input, "aria-activedescendant")
}

action_list_widget_focus :: proc(w: ^Action_List_Widget) {
	set_keyboard_navigation(w, nil)
	if w.filter_input != nil && w.options.focus_filter_on_open do dom.focus(w.filter_input)
	else do base_ui.list_dom_focus(w.list)
	focus_checked_or_first(w)
}

action_list_widget_clear_focus :: proc(w: ^Action_List_Widget) {base_ui.list_set_focus(w.list, nil)}

// nil without a focus.
action_list_widget_get_focused :: proc(w: ^Action_List_Widget) -> ^Action_List_Item {
	i, ok := focused_index(w)
	return (^Action_List_Item)(base_ui.list_element(w.list, i)) if ok else nil
}

// Before the list has its height it would take any item to be out of view, and scroll it to the top.
@(private = "file")
reveal_once_laid_out :: proc(w: ^Action_List_Widget, index: int) {
	if w.has_laid_out do base_ui.list_reveal(w.list, index)
}

@(private = "file")
focus_checked_or_first :: proc(w: ^Action_List_Widget) {
	suppress := w.suppress_hover
	w.suppress_hover = true
	defer {
		w.suppress_hover = suppress
		// The row may be the same while the filter gets the focus again.
		if w.options.filter_as_combobox do update_filter_active_descendant(w)
	}
	set :: proc(w: ^Action_List_Widget, i: int) {
		base_ui.list_set_focus(w.list, {i})
		if !w.disposed do reveal_once_laid_out(w, i)
	}
	initial := strings.clone(w.initial_focus_item_id, context.temp_allocator)
	assign(&w.initial_focus_item_id, "")
	if initial != "" do for item, i in w.visible do if item.id == initial && focus_condition(nil, item) {
		set(w, i)
		return
	}
	if i, ok := focused_index(w); ok && focus_condition(nil, base_ui.list_element(w.list, i)) {
		reveal_once_laid_out(w, i)
		return
	}
	for item, i in w.visible do if item.checked && focus_condition(nil, item) {
		set(w, i)
		return
	}
	base_ui.list_focus_first(w.list, filter = FOCUSABLE)
	if w.disposed do return
	if i, ok := focused_index(w); ok do reveal_once_laid_out(w, i)
}

// Hides the panel while the list is out of sight or moves.
action_list_widget_set_hover_enabled :: proc(w: ^Action_List_Widget, enabled: bool) {
	if w.hover_enabled == enabled do return
	w.hover_enabled = enabled
	if !enabled do action_list_hide_panel(w)
	else if i, ok := focused_index(w); ok && w.options.persistent_hover do action_list_show_hover(w, action_list_widget_get_focused(w), i)
}

// Shows the panel of the checked item; with persistent hovers that of the focused one if none is checked.
action_list_widget_show_hover_for_checked_item :: proc(w: ^Action_List_Widget) {
	item: ^Action_List_Item
	for candidate in w.all do if candidate.kind == .Action && candidate.checked {
		item = candidate
		break
	}
	if item == nil && w.options.persistent_hover do item = action_list_widget_get_focused(w)
	if item == nil do return
	if item.section != "" && item.section in w.collapsed do action_list_toggle_section(w, item.section)
	if i, ok := slice.linear_search(w.visible[:], item); ok {
		base_ui.list_set_focus(w.list, {i})
		if w.disposed do return
		base_ui.list_reveal(w.list, i)
		action_list_show_hover(w, item, i)
	}
}

// Focuses the item now, and again after the current event: the list handles a click after us.
action_list_widget_focus_item_by_id :: proc(w: ^Action_List_Widget, item_id: string, options := Action_List_Update_Options{}) {
	Request :: struct {
		widget:                  ^Action_List_Widget,
		id:                      string, // owned
		focus_filter, no_reveal: bool,
	}
	r := make_new(Request)
	r.widget, r.id, r.no_reveal = w, clone(item_id), options.preserve_scroll_position
	r.focus_filter = w.filter_input != nil && (options.focus_filter || options.preserve_scroll_position && w.options.filter_as_combobox && base_ui.is_active_element(w.filter_input))
	apply :: proc(r: ^Request) {
		w := r.widget
		if w.disposed do return
		for item, i in w.visible do if item.id == r.id {
			base_ui.list_set_focus(w.list, {i})
			if w.disposed do return
			if !r.no_reveal do base_ui.list_reveal(w.list, i)
			if r.focus_filter do dom.focus(w.filter_input)
			else do base_ui.list_dom_focus(w.list)
			return
		}
	}
	apply(r)
	base.queue_microtask(r, proc(data: rawptr) {
		r := (^Request)(data)
		if !r.widget.disposed && dom.is_connected(r.widget.dom_node) do apply(r)
		drop(r.id)
		free(r, heap())
	})
}

// Moves the focus to an action in the toolbar of an item.
action_list_widget_focus_item_action :: proc(w: ^Action_List_Widget, item_id, action_id: string) -> bool {
	for item in w.all {
		if item.id != item_id do continue
		if item.section != "" && item.section in w.collapsed do action_list_toggle_section(w, item.section)
		i, ok := slice.linear_search(w.visible[:], item)
		if !ok do return false
		base_ui.list_set_focus(w.list, {i})
		if w.disposed do return false
		base_ui.list_reveal(w.list, i)
		row := w.rows[item]
		if row == nil || row.action_bar == nil do return false
		for view_item, k in row.action_bar.view_items do if view_item.action.id == action_id {
			base_ui.action_bar_focus_item(row.action_bar, k)
			return base_ui.action_bar_is_focused(row.action_bar)
		}
		return false
	}
	return false
}

@(private)
action_list_update_toolbar_focusability :: proc(w: ^Action_List_Widget) {
	if !w.options.tab_through_item_actions do return
	focused := action_list_widget_get_focused(w)
	for item, row in w.rows do if row.action_bar != nil do base_ui.action_bar_set_focusable(row.action_bar, item == focused)
}

action_list_widget_focus_previous :: proc(w: ^Action_List_Widget) {move_focus(w, false)}
action_list_widget_focus_next :: proc(w: ^Action_List_Widget) {move_focus(w, true)}

@(private = "file")
move_focus :: proc(w: ^Action_List_Widget, forward: bool) {
	step :: proc(w: ^Action_List_Widget, forward, loop: bool) {
		if forward do base_ui.list_focus_next(w.list, 1, loop, filter = FOCUSABLE)
		else do base_ui.list_focus_previous(w.list, 1, loop, filter = FOCUSABLE)
	}
	set_keyboard_navigation(w, true)
	in_filter := w.filter_input != nil && base_ui.is_active_element(w.filter_input)
	before, had := focused_index(w)
	if in_filter && !w.options.filter_as_combobox {
		base_ui.list_dom_focus(w.list)
		// An item already has the highlight: move on from it.
		switch {
		case had: step(w, forward, false)
		case forward: base_ui.list_focus_first(w.list, filter = FOCUSABLE)
		case: base_ui.list_focus_last(w.list, filter = FOCUSABLE)
		}
		if w.disposed do return
		if i, ok := focused_index(w); ok {
			if had && !forward && i >= before do dom.focus(w.filter_input) // it was the first one
			else do base_ui.list_reveal(w.list, i)
		}
		return
	}
	step(w, forward, true)
	if w.disposed do return
	i, ok := focused_index(w)
	if !ok do return
	// At the end of the list the filter comes next.
	if !in_filter && w.filter_input != nil && had && (i < before if forward else i > before) {
		base_ui.list_set_focus(w.list, nil)
		dom.focus(w.filter_input)
		return
	}
	base_ui.list_reveal(w.list, i)
}

@(private = "file")
on_focus :: proc(w: ^Action_List_Widget) {
	i, ok := focused_index(w)
	if !ok do return
	item := (^Action_List_Item)(base_ui.list_element(w.list, i))
	if w.delegate.on_focus != nil do w.delegate.on_focus(w.delegate.data, item.item)
	if w.disposed || w.suppress_hover do return
	if w.options.persistent_hover {
		action_list_cancel_show(w)
		action_list_reset_pointer(w)
		base_ui.list_reveal(w.list, i)
	}
	action_list_show_hover(w, item, i)
}

// #endregion

// #region Updates and sizes

// Shows other items without closing the list. The filter stays, and so does the focus, by id, unless `focus_item_id` is given.
action_list_widget_update_items :: proc(w: ^Action_List_Widget, items: Action_List_Items, focus_item_id := "", options := Action_List_Update_Options{}) {
	find :: proc(items: []^Action_List_Item, id: string) -> ^Action_List_Item {
		if id != "" do for item in items do if item.id == id do return item
		return nil
	}
	if w.pending != nil {
		if next := find(items.items, w.pending.id); next != nil && options.preserve_hover do w.pending = next
		else do action_list_cancel_show(w)
	}
	scroll_top := base_ui.list_get_scroll_top(w.list)
	expanded_id := strings.clone(w.current.id if w.current != nil else "", context.temp_allocator)
	preserved := find(items.items, focus_item_id if focus_item_id != "" else expanded_id) if options.preserve_hover && expanded_id != "" else nil

	// Does the panel already show the content of the new item?
	has_submenu := w.panel != nil && w.panel.sub != nil
	preserve_submenu := has_submenu && preserved != nil && len(preserved.submenu_actions) > 0
	preserve_hover := false
	if preserved != nil do if hover, ok := preserved.hover.?; ok {
		node: ^dom.Element
		factory, is_factory := hover.content.(Action_List_Hover_Factory)
		if is_factory do node = factory.create(factory.data)
		else do node, _ = hover.content.(^dom.Element)
		preserve_hover = !has_submenu && node != nil && dom.contains(w.panel_container, node)
		if !preserve_hover && is_factory && node != nil && factory.dispose != nil do factory.dispose(factory.data, node)
	}
	preserve := preserve_hover || preserve_submenu
	previous_row: Maybe(dom.Box)
	if options.animate_item_move && preserve do if row := action_list_row_element(w, w.current); row != nil do previous_row = dom.get_bounding_client_rect(row)

	if preserve {
		w.current = preserved
		if hover, _ := preserved.hover.?; preserved.label != "" && hover.expandable do dom.set_attribute(w.panel_container, "aria-label", preserved.label)
		if preserved.section != "" && preserved.section in w.collapsed {
			key, _ := delete_key(&w.collapsed, preserved.section)
			drop(key)
		}
	} else if (options.preserve_hover || w.options.persistent_hover) && w.current != nil && !slice.contains(items.items, w.current) {
		action_list_hide_panel(w)
	}
	old := replace_items(w, action_list_set_create(items))
	previous_count := len(w.visible)
	// Restoring the focus must not open a panel that nobody asked for.
	suppress := w.suppress_hover
	w.suppress_hover = suppress || preserve || w.current == nil && !w.options.persistent_hover
	apply_filter(w, false, false, focus_item_id if focus_item_id != "" else expanded_id if preserve else "")
	w.suppress_hover = suppress
	if w.disposed do return
	retire_items(w, old)
	if preserve_submenu && w.panel != nil && w.panel.sub != nil do action_list_widget_update_items(w.panel.sub, action_list_submenu_items(preserved))
	// Only then, because the anchor may have just been drawn again by the same action.
	if len(w.visible) != previous_count do base.fire(&w.on_did_request_layout, struct{}{})
	if w.disposed do return
	if preserve {
		action_list_layout_panel(w)
		if previous, ok := previous_row.?; ok do animate_item_move(w, preserved, previous)
	} else if focus_item_id != "" {
		action_list_widget_focus_item_by_id(w, focus_item_id, options)
	}
	if options.preserve_scroll_position do base_ui.list_set_scroll_top(w.list, scroll_top)
}

@(private = "file")
animate_item_move :: proc(w: ^Action_List_Widget, item: ^Action_List_Item, previous: dom.Box) {
	row := action_list_row_element(w, item)
	if row == nil || is_motion_reduced(w.services) do return
	current, bounds := dom.get_bounding_client_rect(row), dom.get_bounding_client_rect(base_ui.list_get_html_element(w.list))
	bottom := bounds.y + bounds.h
	if previous.y < bounds.y || previous.y + previous.h > bottom || current.y < bounds.y || current.y + current.h > bottom || abs(previous.y - current.y) < 1 do return
	// The moving row stays opaque while it crosses others.
	background := dom.computed_value(row, "background-color")
	frame := fmt.tprintf("z-index: 1; background-color: %s; background-image: linear-gradient(%s, %s); ", platform.as_css_variable("menu.background", context.temp_allocator), background, background)
	w.item_move = dom.animate(row, {
		{css = fmt.tprintf("%stransform: translateY(%vpx)", frame, previous.y - current.y)},
		{css = fmt.tprintf("%stransform: translateY(0)", frame)},
	}, {duration = 160, easing = "cubic-bezier(0.2, 0.8, 0.2, 1)"})
}

// Tells the delegate and closes the panel.
action_list_widget_hide :: proc(w: ^Action_List_Widget, did_cancel := false) {
	if w.disposed do return
	w.delegate.on_hide(w.delegate.data, did_cancel)
	if w.disposed do return
	base.cancellation_token_source_cancel(w.source)
	end_filter_request(w)
	action_list_hide_panel(w)
}

action_list_widget_set_filter :: proc(w: ^Action_List_Widget, value: string, focus_item_id := "") {
	if w.filter_input == nil do return
	dom.control_set_value(w.filter_input, utf16(value))
	assign(&w.filter_text, value)
	apply_or_update_filter(w)
	if focus_item_id != "" do action_list_widget_focus_item_by_id(w, focus_item_id)
	if !w.disposed do dom.focus(w.filter_input)
}

// Tells whether there was a filter.
action_list_widget_clear_filter :: proc(w: ^Action_List_Widget) -> bool {
	if w.filter_input == nil || w.filter_text == "" do return false
	dom.control_set_value(w.filter_input, "")
	assign(&w.filter_text, "")
	apply_or_update_filter(w)
	if !w.disposed && w.options.on_did_change_filter != nil do w.options.on_did_change_filter(w.options.data, "")
	return true
}

// Whether the height can change: by a filter or by sections.
action_list_widget_has_dynamic_height :: proc(w: ^Action_List_Widget) -> bool {
	if w.options.show_filter do return true
	for item in w.all do if item.is_section_toggle do return true
	return false
}

action_list_widget_line_height :: proc(_: ^Action_List_Widget) -> f64 {return LINE_HEIGHT}

@(private = "file")
item_height :: proc(w: ^Action_List_Widget, item: ^Action_List_Item) -> f64 {
	if w.options.wrap_details do if height, ok := w.measured_heights[item]; ok do return height
	return item_height_with(item, &w.options)
}

@(private = "file")
item_height_with :: proc(item: ^Action_List_Item, options: ^Action_List_Options) -> f64 {
	if item.height_in_lines >= 1 && !math.is_inf(item.height_in_lines) do return math.round(item.height_in_lines * LINE_HEIGHT)
	detail_height := options.detail_item_height.? or_else 48
	switch item.kind {
	case .Header: return HEADER_HEIGHT
	case .Separator: return detail_height if item.detail != "" else LINE_HEIGHT if item.label != "" else SEPARATOR_HEIGHT
	case .Action: if item.inline_toggle != nil do return options.inline_toggle_item_height.? or_else 70
	}
	return detail_height if item.detail != "" else LINE_HEIGHT
}

// Of all items, whatever is visible.
action_list_widget_compute_full_height :: proc(w: ^Action_List_Widget) -> f64 {return action_list_widget_compute_height_for_items(w.all[:], nil, &w.options)}

// Leaves out what is in a collapsed section.
action_list_widget_compute_height_for_items :: proc(items: []^Action_List_Item, collapsed_sections: []string, options: ^Action_List_Options) -> (height: f64) {
	for item in items {
		if item.section != "" && !item.is_section_toggle && slice.contains(collapsed_sections, item.section) do continue
		height += item_height_with(item, options)
	}
	return
}

// Of the visible items.
action_list_widget_compute_list_height :: proc(w: ^Action_List_Widget) -> (height: f64) {
	for item in w.visible do height += item_height(w, item)
	return
}

@(private = "file")
max_height_for :: proc(w: ^Action_List_Widget, items: []^Action_List_Item) -> (height: f64) {
	limit, limited := w.options.max_visible_items.?
	if !limited do return math.INF_F64
	count := 0
	for item in items {
		if count >= limit do break
		height += item_height_with(item, &w.options)
		if item.kind == .Action do count += 1
	}
	return
}

// The height of the first max_visible_items actions, or infinity.
action_list_widget_compute_max_visible_items_height :: proc(w: ^Action_List_Widget) -> f64 {return max_height_for(w, w.visible[:])}

action_list_widget_compute_max_full_height :: proc(w: ^Action_List_Widget) -> f64 {
	return min(action_list_widget_compute_full_height(w), max_height_for(w, w.all[:]))
}

action_list_widget_layout :: proc(w: ^Action_List_Widget, height: f64, width: Maybe(f64) = nil) {
	first := !w.has_laid_out
	w.has_laid_out = true
	if w.options.wrap_details {
		if value, ok := width.?; ok do dom.style_set_px(w.dom_node, .Width, value)
		else do dom.style_remove(w.dom_node, .Width)
	}
	base_ui.list_layout(w.list, height, width)
	dom.style_set_px(w.dom_node, .Height, height)
	// What got the focus before the list had a height
	if i, ok := focused_index(w); ok && first do base_ui.list_reveal(w.list, i)

	// The filter is above the list, unless the parent put it somewhere else. Moving it would take its focus away.
	parent, filter := w.dom_node.parent, w.filter_container
	if parent != nil && filter != nil && filter.parent == parent && filter.next != w.dom_node do dom.insert_before(parent, filter, w.dom_node)
	action_list_layout_panel(w)
}

// The width that the content needs.
action_list_widget_compute_max_width :: proc(w: ^Action_List_Widget, min_width: f64) -> f64 {
	lower := max(min_width, w.options.min_width)
	upper := max(w.options.max_width.? or_else math.INF_F64, lower)
	if len(w.all) >= 50 do return clamp(380, lower, upper)
	if len(w.all) <= len(w.visible) do return clamp(measure_width(w, w.visible[:]), lower, upper)

	// Measure all items, so that the width stays when sections expand.
	height, scroll_top := base_ui.list_render_height(w.list), base_ui.list_get_scroll_top(w.list)
	focus := slice.clone(base_ui.list_get_focus(w.list), context.temp_allocator)
	was_measuring, suppress := w.measuring_width, w.suppress_hover
	w.measuring_width, w.suppress_hover = true, true
	splice_all(w, len(w.visible), w.all[:])
	all_height := 0.0
	for item in w.all do all_height += item_height(w, item)
	base_ui.list_layout(w.list, all_height)
	width := measure_width(w, w.all[:])
	splice_all(w, len(w.all), w.visible[:])
	base_ui.list_layout(w.list, height)
	base_ui.list_set_scroll_top(w.list, scroll_top)
	base_ui.list_set_focus(w.list, focus)
	w.measuring_width, w.suppress_hover = was_measuring, suppress
	return clamp(width, lower, upper)
}

@(private = "file")
measure_width :: proc(w: ^Action_List_Widget, items: []^Action_List_Item) -> (width: f64) {
	rows := make([]^dom.Element, len(items), context.temp_allocator)
	for _, i in items {
		rows[i] = row_element_at(w, i)
		if rows[i] != nil do dom.style_set(rows[i], .Width, "auto")
	}
	for item, i in items do if rows[i] != nil {
		width = max(width, dom.get_bounding_client_rect(rows[i]).w + (0 if item.detail != "" else toolbar_width(w, item)))
	}
	for row in rows do if row != nil do dom.style_remove(row, .Width)
	return
}

@(private = "file")
toolbar_width :: proc(w: ^Action_List_Widget, item: ^Action_List_Item) -> f64 {
	count := len(item.toolbar_actions) + (1 if item.on_remove != nil else 0)
	if count == 0 do return 0
	if row := w.rows[item]; item.toolbar_labels && row != nil && row.action_bar != nil do return dom.scroll_width(row.action_bar.dom_node) + 16
	// 22px for each button (a 16px icon and padding), a gap of 6px and a margin of 10px
	return f64(count) * 22 + 6 + 10
}

@(private = "file")
row_element_at :: proc(w: ^Action_List_Widget, index: int) -> ^dom.Element {
	return dom.get_element_by_id(base_ui.list_get_html_element(w.list), base_ui.list_get_element_id(w.list, index)) if index >= 0 else nil
}

// nil if the row is not rendered.
@(private)
action_list_row_element :: proc(w: ^Action_List_Widget, item: ^Action_List_Item) -> ^dom.Element {
	i, ok := slice.linear_search(w.visible[:], item)
	return row_element_at(w, i) if ok else nil
}

// #endregion

// #region Selection

// Whether the section was expanded.
action_list_widget_collapse_focused_section :: proc(w: ^Action_List_Widget) -> bool {return set_focused_section(w, true)}
// Whether the section was collapsed.
action_list_widget_expand_focused_section :: proc(w: ^Action_List_Widget) -> bool {return set_focused_section(w, false)}

@(private = "file")
set_focused_section :: proc(w: ^Action_List_Widget, collapsed: bool) -> bool {
	focused := action_list_widget_get_focused(w)
	if focused == nil || focused.section == "" || (focused.section in w.collapsed) == collapsed do return false
	// Only if a row can expand it again
	for item in w.all do if item.section == focused.section && item.is_section_toggle {
		action_list_toggle_section(w, focused.section)
		return true
	}
	return false
}

// False if the focus is not on the toggle of a section.
action_list_widget_toggle_focused_section :: proc(w: ^Action_List_Widget) -> bool {
	focused := action_list_widget_get_focused(w)
	if focused == nil || !focused.is_section_toggle || focused.section == "" do return false
	action_list_toggle_section(w, focused.section)
	return true
}

@(private = "file")
ACCEPT_EVENT :: "acceptSelectedAction"
@(private = "file")
PREVIEW_EVENT :: "previewSelectedAction"

action_list_widget_accept_selected :: proc(w: ^Action_List_Widget, preview := false) {
	i, ok := focused_index(w)
	if !ok do return
	item := (^Action_List_Item)(base_ui.list_element(w.list, i))
	if item.disabled || item.kind != .Action do return
	event := dom.Event{type = .Custom, custom = dom.atom(PREVIEW_EVENT if preview else ACCEPT_EVENT)}
	base_ui.list_set_selection(w.list, {i}, &event)
}

@(private = "file")
on_selection :: proc(data: rawptr, e: base_ui.List_Event) {
	w := (^Action_List_Widget)(data)
	if w.disposed || len(e.elements) == 0 do return
	item, event := (^Action_List_Item)(e.elements[0]), e.browser_event
	unselect :: proc(w: ^Action_List_Widget) {base_ui.list_set_selection(w.list, nil)}
	accepts := event != nil && event.type == .Custom && event.custom == dom.atom(ACCEPT_EVENT)
	previews := event != nil && event.type == .Custom && event.custom == dom.atom(PREVIEW_EVENT)
	by_pointer := false
	if event != nil do #partial switch event.type {
	case .Click, .Dblclick, .Auxclick, .Mouse_Down, .Mouse_Up, .Pointer_Down, .Pointer_Up: by_pointer = true
	}

	if item.disabled || w.options.suppress_double_click_activation && event != nil && event.type == .Dblclick {
		unselect(w)
		return
	}
	if item.standalone_toggle != nil {
		unselect(w)
		row := w.rows[item]
		if row != nil && row.toggle != nil && !base_ui.switch_is_disabled(row.toggle) {
			checked := !row.toggle.checked
			base_ui.switch_set_checked(row.toggle, checked)
			action_list_toggle_changed(item, checked)
		}
		return
	}
	if item.is_section_toggle && item.section != "" {
		Request :: struct {
			widget:  ^Action_List_Widget,
			section: string, // owned
		}
		unselect(w)
		r := make_new(Request)
		r^ = {w, clone(item.section)}
		base.queue_microtask(r, proc(data: rawptr) {
			r := (^Request)(data)
			if !r.widget.disposed do action_list_toggle_section(r.widget, r.section)
			drop(r.section)
			free(r, heap())
		})
		return
	}
	if by_pointer && event.target != nil {
		for selector in ([?]string{".action-list-item-toolbar", ".action-list-submenu-indicator", ".action-list-item-inline-toggle"}) {
			if dom.closest(event.target, selector) != nil {
				unselect(w)
				return
			}
		}
	}
	if item.open_submenu_on_click && action_item_has_panel(item) && (by_pointer || accepts) {
		unselect(w)
		action_list_show_panel_for_item(w, item)
		if !by_pointer do action_list_focus_panel(w)
		return
	}
	if item.item != nil && item.kind == .Action do w.delegate.on_select(w.delegate.data, item.item, previews && w.supports_preview)
	else do unselect(w)
}

@(private)
action_list_run_remove :: proc(w: ^Action_List_Widget, item: ^Action_List_Item) {
	Request :: struct {
		widget: ^Action_List_Widget,
		item:   ^Action_List_Item, // only compared
	}
	remove :: proc(w: ^Action_List_Widget, item: ^Action_List_Item) {
		if i, ok := slice.linear_search(w.all[:], item); ok {
			ordered_remove(&w.all, i)
			apply_filter(w)
		}
	}
	p := item.on_remove(item.data)
	if w.disposed {
		if p != nil do base.promise_release(p)
		return
	}
	if p == nil {
		remove(w, item)
		return
	}
	r := make_new(Request)
	r^ = {w, item}
	base.store_add(&w.store, base.promise_then(p, r, proc(data: rawptr, _: struct{}, err: base.Error) {
		r := (^Request)(data)^
		free(data, heap())
		if err != nil do notify_error(r.widget.services, err)
		else do remove(r.widget, r.item)
	}, proc(data: rawptr) {free(data, heap())}))
	base.promise_release(p)
}

// #endregion

// #region Keys

@(private = "file")
on_right_arrow :: proc(data: rawptr, e: ^dom.Event) {
	w := (^Action_List_Widget)(data)
	if e.key != "ArrowRight" || e.is_composing || e.alt_key || e.ctrl_key || e.meta_key || e.shift_key do return
	item := action_list_widget_get_focused(w)
	if item == nil || !action_item_has_panel(item) do return
	base_ui.event_helper_stop(e, true)
	row := action_list_row_element(w, item)
	if row == nil do return
	action_list_show_panel(w, item, row)
	hover, _ := item.hover.?
	if !hover.tab_through_panel {
		action_list_focus_panel(w)
		return
	}
	bar, controls := tab_controls(w, item, row)
	if bar != nil && base_ui.action_bar_length(bar) > 0 do base_ui.action_bar_focus_item(bar, 0)
	else if len(controls) > 0 do dom.focus(controls[0])
	else do base_ui.list_dom_focus(w.list)
}

@(private = "file")
on_type_key :: proc(data: rawptr, e: ^dom.Event) {
	w := (^Action_List_Widget)(data)
	o := &w.options
	if (o.on_type != nil || o.filter_as_combobox) && e.target != nil {
		if base_ui.is_editable_element(e.target) || dom.closest(e.target, "button, a, [contenteditable=\"true\"], .action-list-submenu-panel") != nil do return
	}
	if w.filter_input != nil && base_ui.is_active_element(w.filter_input) do return
	if e.is_composing || !is_printable(e) || e.key == " " do return
	dom.prevent_default(e)
	dom.stop_propagation(e)
	if w.filter_input == nil {
		if o.on_type != nil do o.on_type(o.data, e.key)
		return
	}
	dom.focus(w.filter_input)
	dom.control_set_value(w.filter_input, utf16(e.key))
	assign(&w.filter_text, e.key)
	apply_or_update_filter(w)
	if !w.disposed && o.on_did_change_filter != nil do o.on_did_change_filter(o.data, w.filter_text)
}

// What Tab goes through after the row: its toolbar, its link, and the panel.
@(private = "file")
tab_controls :: proc(w: ^Action_List_Widget, item: ^Action_List_Item, row: ^dom.Element) -> (^base_ui.Action_Bar, []^dom.Element) {
	hover, _ := item.hover.?
	if hover.tab_through_panel && w.current != item do action_list_show_panel(w, item, row)
	controls := make([dynamic]^dom.Element, context.temp_allocator)
	state := w.rows[item]
	if state != nil && state.link != nil do append(&controls, state.link.el)
	if hover.get_tabbable_elements != nil do append(&controls, ..hover.get_tabbable_elements(hover.data))
	if w.panel != nil do append(&controls, ..w.panel.action_elements[:])
	return state.action_bar if state != nil else nil, controls[:]
}

@(private = "file")
handle_tab_through_panel :: proc(data: rawptr, e: ^dom.Event) {
	w := (^Action_List_Widget)(data)
	if e.is_composing do return
	item := action_list_widget_get_focused(w)
	if item == nil do return
	state := w.rows[item]
	link := state.link.el if state != nil && state.link != nil else nil
	hover, _ := item.hover.?
	if !hover.tab_through_panel && !w.options.tab_through_item_actions && link == nil do return
	row, active := action_list_row_element(w, item), base_ui.get_active_element(w.dom_node.doc)
	if row == nil || active == nil do return
	in_toolbar := state != nil && state.action_bar != nil && base_ui.action_bar_is_focused(state.action_bar)
	in_panel := dom.contains(w.panel_container, active) || active == link
	html := base_ui.list_get_html_element(w.list)

	if (e.key == "ArrowUp" || e.key == "ArrowDown") && (in_toolbar || in_panel) {
		base_ui.event_helper_stop(e, true)
		base_ui.list_dom_focus(w.list)
		move_focus(w, e.key == "ArrowDown")
		return
	}
	// With other modifiers Tab belongs to the editor and the system.
	if e.key != "Tab" || e.ctrl_key || e.meta_key || e.alt_key do return

	bar, controls := tab_controls(w, item, row)
	bar_length := base_ui.action_bar_length(bar) if bar != nil else 0
	bar_index := -1
	for i in 0 ..< bar_length do if base_ui.action_bar_is_focused(bar, i) do bar_index = i
	in_toolbar = bar != nil && base_ui.action_bar_is_focused(bar)
	control_index, is_control := slice.linear_search(controls, active)
	first_control := controls[0] if len(controls) > 0 else nil
	target: ^dom.Element
	bar_target := -1
	if e.shift_key {
		if in_panel {
			if is_control && control_index > 0 do target = controls[control_index - 1]
			else if bar_length > 0 do bar_target = bar_length - 1
			else do target = html
		} else if in_toolbar {
			if bar_index > 0 do bar_target = bar_index - 1
			else do target = w.filter_input if w.options.filter_as_combobox else html
		}
	} else if active == html || active == w.filter_input {
		if bar_length > 0 do bar_target = 0
		else do target = first_control
	} else if in_toolbar {
		if bar_index + 1 < bar_length do bar_target = bar_index + 1
		else do target = first_control
	} else if is_control {
		target = controls[control_index + 1] if control_index + 1 < len(controls) else html
	}
	if bar_target >= 0 {
		base_ui.event_helper_stop(e, true)
		base_ui.action_bar_focus_item(bar, bar_target)
	} else if target != nil {
		base_ui.event_helper_stop(e, true)
		dom.focus(target)
	}
}

// #endregion
