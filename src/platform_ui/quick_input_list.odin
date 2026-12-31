// Ported from vscode/src/vs/platform/quickinput/browser/quickInputList.ts (MIT)
// The items of a quick pick: a flat list, in which separators with buttons are rows and other separators are part of the item below.
package platform_ui

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

@(private = "file")
Focus_Inside :: enum u8 {
	Mouse_Hover, // the mouse is over an item of the section
	Active_Item,
}

@(private = "file")
Quick_Element :: struct {
	list:         ^Quick_Input_List,
	item:         ^Quick_Pick_Item,
	index:        int, // in the items
	child_index:  int, // in the section
	has_checkbox: bool,
	hidden:       bool,
	is_checked:   bool,
	check:        base.Value_With_Change_Event(base_ui.Check_Box_Accessible_State), // follows is_checked
	highlights:   Quick_Pick_Highlights,
	matched:      bool, // the highlights are our own, not those of the item
	inline_separator: ^Quick_Pick_Item, // drawn in the row of the item
	parent:       ^Quick_Element, // the separator row above, or nil
	focus_inside: bit_set[Focus_Inside], // of a separator
	row_index:    int, // -1 = not in the list
	row:          ^Quick_Row, // while rendered
	sort_label:   string, // owned; made for sorting
}

@(private = "file")
Quick_Row :: struct {
	list:          ^Quick_Input_List,
	element:       ^Quick_Element,
	entry:         ^dom.Element,
	outer_label:   ^dom.Element,
	checkbox:      ^base_ui.Checkbox, // or nil
	checkbox_changed: base.Disposable,
	element_checked: base.Disposable,
	icon:          ^dom.Element,
	label:         ^base_ui.Icon_Label,
	keybinding:    ^base_ui.Keybinding_Label,
	detail:        ^base_ui.Icon_Label,
	separator:     ^dom.Element,
	tool_bar:      ^base_ui.Tool_Bar,
	buttons:       Quick_Button_Actions,
}

@(private)
Quick_List_Selection_Event :: struct {
	items:         []^Quick_Pick_Item,
	browser_event: ^dom.Event,
}

@(private)
Quick_Input_List :: struct {
	services:            ^platform.Services,
	parent:              ^dom.Element, // the widget
	container:           ^dom.Element,
	list:                ^Workbench_List,
	styles:              ^Quick_Input_Styles, // borrowed
	hover_delegate:      ^base_ui.Hover_Delegate,
	link_data:           rawptr,
	open_link:           proc(data: rawptr, href: string),
	minimum_item_height: f64,
	context_menus:       base_ui.Context_Menu_Provider,
	toggles:             base_ui.Action_View_Item_Provider,
	store:               base.Disposable_Store,

	set:                 ^Quick_Item_Set, // or nil
	elements:            [dynamic]^Quick_Element, // of the items and of the separators with buttons, in order
	rows:                [dynamic]rawptr, // the elements in the list
	has_checkboxes:      bool,
	query:               string, // owned, as typed

	// Options, read when the list is filtered
	match_on_description: bool,
	match_on_detail:      bool,
	match_on_label:       bool,
	match_mode:           Quick_Pick_Match_Mode,
	sort_by_label:        bool,
	should_loop:          bool,

	last_hover:           Maybe(base_ui.Shown_Hover),
	last_hover_position:  [2]f64, // of the list when the hover was shown
	hover_host:           ^dom.Element,
	hover_focus_return:   ^dom.Element, // retained
	hover_timer:          base.Timeout_Timer,
	hover_element:        ^Quick_Element, // the timer waits for it
	hover_follows_focus:  bool, // after quick_list_toggle_hover

	visible_count:        int,
	all_visible_checked:  bool,
	checked_count:        int,
	checked_items:        [dynamic]^Quick_Pick_Item,
	buffering_checks:     int,
	checks_changed:       bool,

	on_did_change_focus:          base.Emitter([]^Quick_Pick_Item),
	on_did_change_selection:      base.Emitter(Quick_List_Selection_Event),
	on_will_show_item_hover:      base.Emitter(struct{}),
	on_leave:                     base.Emitter(struct{}), // the focus should go back to the input
	on_changed_visible_count:     base.Emitter(int),
	on_changed_all_visible_checked: base.Emitter(bool),
	on_changed_checked_count:     base.Emitter(int),
	on_changed_checked_elements:  base.Emitter([]^Quick_Pick_Item),
	on_button_triggered:          base.Emitter(Quick_Pick_Item_Button_Event),
	on_separator_button_triggered: base.Emitter(Quick_Pick_Item_Button_Event),
}

@(private = "file")
is_separator :: proc(e: ^Quick_Element) -> bool {return e.item.type == .Separator}

// #region Rows

@(private = "file")
ITEM_TEMPLATE :: "quickpickitem"
@(private = "file")
SEPARATOR_TEMPLATE :: "quickpickseparator"

@(private = "file")
render_template :: proc(data: rawptr, container: ^dom.Element) -> rawptr {
	l := (^Quick_Input_List)(data)
	r := make_new(Quick_Row)
	r.list = l
	r.entry = base_ui.append_emmet(container, "div.quick-input-list-entry")
	r.outer_label = base_ui.append_emmet(r.entry, "label.quick-input-list-label")
	dom.add_listener(r.outer_label, .Click, r, proc(data: rawptr, e: ^dom.Event) {
		// A label does not toggle an element with the role checkbox.
		r := (^Quick_Row)(data)
		if r.checkbox == nil || e.default_prevented || !base_ui.base_checkbox_is_enabled(r.checkbox) || r.element == nil do return
		set_checked(r.element, !base_ui.checkbox_is_checked(r.checkbox))
	})

	rows := base_ui.append_emmet(r.outer_label, "div.quick-input-list-rows")
	row1 := base_ui.append_emmet(rows, "div.quick-input-list-row")
	row2 := base_ui.append_emmet(rows, "div.quick-input-list-row")
	r.label = base_ui.icon_label_create(row1, {
		support_highlights = true, support_description_highlights = true, support_icons = true, hover_delegate = l.hover_delegate,
	})
	r.icon = dom.create_element(container.doc, "div")
	dom.set_class_name(r.icon, "quick-input-list-icon")
	dom.prepend_child(r.label.element, r.icon)
	r.keybinding = base_ui.keybinding_label_create(base_ui.append_emmet(row1, "div.quick-input-list-entry-keybinding"), base.OS)
	r.detail = base_ui.icon_label_create(base_ui.append_emmet(row2, "div.quick-input-list-label-meta"), {
		support_highlights = true, support_icons = true, hover_delegate = l.hover_delegate,
	})
	r.separator = base_ui.append_emmet(r.entry, "div.quick-input-list-separator")

	quick_button_actions_init(&r.buttons, r, proc(data: rawptr, button: ^Quick_Input_Button) {
		r := (^Quick_Row)(data)
		if r.element == nil do return
		emitter := &r.list.on_separator_button_triggered if is_separator(r.element) else &r.list.on_button_triggered
		base.fire(emitter, Quick_Pick_Item_Button_Event{button, r.element.item})
	})
	r.tool_bar = base_ui.tool_bar_create(r.entry, l.context_menus, {
		hover_delegate = l.hover_delegate,
		action_view_item_provider = l.toggles,
		icon = true,
		render_dropdown_as_popover = .Yes,
	})
	dom.add_class(base_ui.tool_bar_get_element(r.tool_bar), "quick-input-list-entry-action-bar")
	return r
}

@(private = "file")
dispose_template :: proc(data, template_data: rawptr) {
	r := (^Quick_Row)(template_data)
	unbind(r)
	if r.checkbox != nil do base_ui.checkbox_destroy(r.checkbox)
	base_ui.icon_label_destroy(r.label)
	base_ui.icon_label_destroy(r.detail)
	base_ui.keybinding_label_destroy(r.keybinding)
	base_ui.tool_bar_destroy(r.tool_bar)
	quick_button_actions_destroy(&r.buttons)
	free_later(r)
}

@(private = "file")
unbind :: proc(r: ^Quick_Row) {
	base.dispose(&r.element_checked)
	base.dispose(&r.checkbox_changed)
	if r.element != nil && r.element.row == r do r.element.row = nil
	r.element = nil
}

@(private = "file")
dispose_element :: proc(data, element: rawptr, index: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {
	l, r := (^Quick_Input_List)(data), (^Quick_Row)(template_data)
	// The picker would close if a removed row took the focus with it.
	if base_ui.is_ancestor_of_active_element(r.entry) do base_ui.list_dom_focus(l.list.list)
	if e := (^Quick_Element)(element); is_separator(e) do dom.remove_class(r.entry, "focus-inside")
	unbind(r)
	set_buttons(r, nil, "")
}

@(private = "file")
set_buttons :: proc(r: ^Quick_Row, buttons: []^Quick_Input_Button, id_prefix: string) {
	if len(buttons) == 0 && len(r.buttons.all) == 0 {
		dom.remove_class(r.entry, "has-actions")
		return
	}
	base_ui.tool_bar_set_actions(r.tool_bar, nil)
	quick_button_actions_clear(&r.buttons)
	quick_button_actions_set(&r.buttons, buttons, id_prefix)
	base_ui.tool_bar_set_actions(r.tool_bar, r.buttons.primary[:], r.buttons.secondary[:])
	dom.toggle_class(r.entry, "has-actions", len(buttons) > 0)
}

// The full text as the hover of a text that may be cut off. An item with a tooltip has only that one.
@(private = "file")
text_title :: proc(item: ^Quick_Pick_Item, text: string16) -> base_ui.Managed_Hover_Content {
	if item.tooltip != nil || text == "" do return nil
	plain := utf8(text)
	return base_ui.Managed_Hover_Markdown {
		markdown = base.Markdown_String {
			value = base.escape(plain, context.temp_allocator),
			options = {support_theme_icons = !item.ignore_icons},
		},
		markdown_not_supported_fallback = plain,
	}
}

@(private = "file")
render_item :: proc(data, element: rawptr, index: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {
	l, r, e := (^Quick_Input_List)(data), (^Quick_Row)(template_data), (^Quick_Element)(element)
	unbind(r)
	r.element, e.row = e, r
	item := e.item
	dom.toggle_class(r.entry, "not-pickable", item.not_pickable)
	set_attr(r.entry, "data-quick-input-id", item.id)
	ensure_checkbox(r, e)

	dom.clear_children(r.icon)
	if item.draw_icon != nil {
		dom.style_remove(r.icon, .Background_Image)
		dom.set_class_name(r.icon, "quick-input-list-icon")
		item.draw_icon(item, r.icon)
	} else if path, ok := item.icon_path.?; ok {
		uri := path.dark
		if light, has_light := path.light.?; has_light && !platform.is_dark(platform.theme_service_get_color_theme(l.services.theme).type) do uri = light
		dom.set_class_name(r.icon, "quick-input-list-icon")
		dom.style_set(r.icon, .Background_Image, base_ui.as_css_url(uri, context.temp_allocator))
	} else {
		dom.style_remove(r.icon, .Background_Image)
		dom.set_class_name(r.icon, strings.concatenate({"quick-input-list-icon ", item.icon_class}, context.temp_allocator) if item.icon_class != "" else "")
	}
	set_style(r.icon, .Color, platform.as_css_variable(item.icon_color, context.temp_allocator) if item.icon_color != "" else "")

	dom.remove_class(r.entry, "quick-input-list-separator-as-item")
	base_ui.icon_label_set_label(r.label, item.label, item.description, base_ui.Icon_Label_Value_Options {
		matches = e.highlights.label,
		description_title = text_title(item, item.description),
		description_matches = e.highlights.description,
		label_escape_new_lines = true,
		support_icons = !item.ignore_icons,
		extra_classes = item.icon_classes,
		italic = item.italic,
		strikethrough = item.strikethrough,
	})
	base_ui.keybinding_label_set(r.keybinding, keybinding_pointer(item.keybinding))

	if item.detail != "" {
		dom.style_remove(r.detail.element, .Display)
		base_ui.icon_label_set_label(r.detail, item.detail, "", base_ui.Icon_Label_Value_Options {
			matches = e.highlights.detail,
			title = text_title(item, item.detail),
			label_escape_new_lines = true,
			support_icons = !item.ignore_icons,
		})
	} else {
		dom.style_set(r.detail.element, .Display, "none")
	}

	if e.inline_separator != nil && e.inline_separator.label != "" {
		dom.set_text(r.separator, e.inline_separator.label)
		dom.style_remove(r.separator, .Display)
	} else {
		dom.style_set(r.separator, .Display, "none")
	}
	dom.toggle_class(r.entry, "quick-input-list-separator-border", e.inline_separator != nil && e.child_index != 0)
	set_buttons(r, item.buttons, "quick-input-item")
}

@(private = "file")
render_separator :: proc(data, element: rawptr, index: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {
	r, e := (^Quick_Row)(template_data), (^Quick_Element)(element)
	unbind(r)
	r.element, e.row = e, r
	dom.toggle_class(r.entry, "focus-inside", e.focus_inside != {})
	dom.clear_children(r.icon)
	dom.style_remove(r.icon, .Background_Image)
	dom.set_class_name(r.icon, "")
	dom.add_class(r.entry, "quick-input-list-separator-as-item")
	base_ui.icon_label_set_label(r.label, e.item.label, e.item.description, base_ui.Icon_Label_Value_Options {
		description_title = text_title(e.item, e.item.description),
		label_escape_new_lines = true,
	})
	dom.style_set(r.detail.element, .Display, "none")
	dom.style_set(r.separator, .Display, "none")
	dom.add_class(r.entry, "quick-input-list-separator-border")
	set_buttons(r, e.item.buttons, "quick-input-separator")
}

@(private = "file")
ensure_checkbox :: proc(r: ^Quick_Row, e: ^Quick_Element) {
	if !e.has_checkbox {
		if r.checkbox != nil do base_ui.checkbox_destroy(r.checkbox)
		r.checkbox = nil
		return
	}
	label := utf8(e.item.label)
	if r.checkbox == nil {
		styles := DEFAULT_CHECKBOX_STYLES
		styles.size = 15
		r.checkbox = base_ui.checkbox_create(r.entry.doc, label, e.is_checked, styles)
		dom.prepend_child(r.outer_label, r.checkbox.dom_node)
		// The arrow keys move through the rows. With a tab stop, Space would toggle both the box and the row with the focus.
		set_tab_index(r.checkbox.dom_node, -1)
	} else {
		base_ui.base_checkbox_set_title(r.checkbox, label)
	}
	if e.item.disabled do base_ui.base_checkbox_disable(r.checkbox)
	else do base_ui.base_checkbox_enable(r.checkbox)
	base_ui.checkbox_set_checked(r.checkbox, e.is_checked)
	r.element_checked = base.subscribe(&e.check.on_did_change, r, proc(data: rawptr, _: struct{}) {
		r := (^Quick_Row)(data)
		if r.checkbox != nil && r.element != nil do base_ui.checkbox_set_checked(r.checkbox, r.element.is_checked)
	})
	r.checkbox_changed = base.subscribe(&r.checkbox.on_change, r, proc(data: rawptr, _: bool) {
		r := (^Quick_Row)(data)
		if r.element != nil do set_checked(r.element, base_ui.checkbox_is_checked(r.checkbox))
	})
}

@(private = "file")
set_checked :: proc(e: ^Quick_Element, checked: bool) {
	if e.is_checked == checked do return
	e.is_checked = checked
	base.value_with_change_event_set(&e.check, base_ui.Check_Box_Accessible_State.Checked if checked else .Unchecked)
	if e.list.buffering_checks > 0 do e.list.checks_changed = true
	else do update_checked(e.list)
}

// #endregion

// #region Creation

@(private)
quick_input_list_create :: proc(
	services: ^platform.Services,
	parent: ^dom.Element,
	id: string,
	styles: ^Quick_Input_Styles,
	hover_delegate: ^base_ui.Hover_Delegate,
	link_data: rawptr,
	open_link: proc(data: rawptr, href: string),
	minimum_item_height: f64,
	context_keys: ^platform.Context_Key_Service,
) -> ^Quick_Input_List {
	l := make_new(Quick_Input_List)
	l.services, l.parent, l.styles, l.hover_delegate = services, parent, styles, hover_delegate
	l.link_data, l.open_link, l.minimum_item_height = link_data, open_link, minimum_item_height
	l.store.items.allocator, l.elements.allocator, l.rows.allocator, l.checked_items.allocator = heap(), heap(), heap(), heap()
	l.match_on_label, l.sort_by_label, l.should_loop = true, true, true
	l.context_menus = context_menu_provider(services)
	l.toggles = base_ui.create_toggle_action_view_item_provider(parent.doc, styles.toggle)
	l.container = base_ui.append_emmet(parent, "div.quick-input-list")

	// Not inside the call: functions in a typed literal among the arguments break the code generation of Odin dev-2026-09.
	accessibility := base_ui.List_Accessibility_Provider {
		get_role = proc(_: rawptr, element: rawptr) -> string {return "checkbox" if (^Quick_Element)(element).has_checkbox else "option"},
		is_checked = proc(_: rawptr, element: rawptr) -> base_ui.List_Checked {
			e := (^Quick_Element)(element)
			if !e.has_checkbox do return nil
			return &e.check
		},
		get_aria_label = proc(_: rawptr, element: rawptr) -> base_ui.List_Aria_Label {return aria_label((^Quick_Element)(element))},
		get_widget_aria_label = proc(_: rawptr) -> base_ui.List_Aria_Label {return "Quick Input"},
		get_widget_role = proc(_: rawptr) -> string {return "listbox"},
	}
	l.list = workbench_list_create(
		services,
		"QuickInput",
		l.container,
		{
			data = l,
			get_height = proc(data: rawptr, element: rawptr) -> f64 {
				l, e := (^Quick_Input_List)(data), (^Quick_Element)(element)
				if is_separator(e) do return max(30, l.minimum_item_height)
				return max(44 if e.item.detail != "" else 22, l.minimum_item_height)
			},
			get_template_id = proc(_: rawptr, element: rawptr) -> string {
				return SEPARATOR_TEMPLATE if is_separator((^Quick_Element)(element)) else ITEM_TEMPLATE
			},
		},
		{
			{l, ITEM_TEMPLATE, render_template, render_item, dispose_element, dispose_template},
			{l, SEPARATOR_TEMPLATE, render_template, render_separator, dispose_element, dispose_template},
		},
		{
			list = {
				set_row_line_height = false,
				multiple_selection_support = false,
				horizontal_scrolling = false,
				always_consume_mouse_wheel = true,
				accessibility_provider = accessibility,
			},
			override_styles = styles.list,
			context_keys = context_keys,
		},
	)
	dom.set_id(base_ui.list_get_html_element(l.list.list), id)
	register_listeners(l)
	return l
}

@(private)
quick_input_list_destroy :: proc(l: ^Quick_Input_List) {
	hide_hover(l)
	base.timeout_timer_cancel(&l.hover_timer)
	base.store_destroy(&l.store)
	workbench_list_destroy(l.list)
	base_ui.toggle_action_view_item_provider_destroy(l.toggles)
	destroy_elements(l)
	quick_item_set_release(l.set)
	l.set = nil
	delete(l.elements)
	delete(l.rows)
	delete(l.checked_items)
	drop(l.query)
	l.query = ""
	if l.hover_focus_return != nil do dom.node_release(l.hover_focus_return)
	l.hover_focus_return = nil
	base.emitter_destroy(&l.on_did_change_focus)
	base.emitter_destroy(&l.on_did_change_selection)
	base.emitter_destroy(&l.on_will_show_item_hover)
	base.emitter_destroy(&l.on_leave)
	base.emitter_destroy(&l.on_changed_visible_count)
	base.emitter_destroy(&l.on_changed_all_visible_checked)
	base.emitter_destroy(&l.on_changed_checked_count)
	base.emitter_destroy(&l.on_changed_checked_elements)
	base.emitter_destroy(&l.on_button_triggered)
	base.emitter_destroy(&l.on_separator_button_triggered)
	dom.destroy(l.container)
	free_later(l)
}

@(private = "file")
aria_label :: proc(e: ^Quick_Element) -> string { // temp
	item := e.item
	label := item.aria_label
	if label == "" {
		parts := make([dynamic]string, context.temp_allocator)
		for text in ([?]string16{item.label, item.description, item.detail}) {
			part := utf8(text)
			if !item.ignore_icons do part = base.get_codicon_aria_label(part, context.temp_allocator)
			if part != "" do append(&parts, part)
		}
		label = strings.join(parts[:], ", ", context.temp_allocator)
	}
	if e.inline_separator != nil && e.inline_separator.label != "" {
		return strings.concatenate({label, ", ", utf8(e.inline_separator.label)}, context.temp_allocator)
	}
	return label
}

@(private = "file")
items_of :: proc(elements: []rawptr) -> []^Quick_Pick_Item { // temp, without separators
	out := make([dynamic]^Quick_Pick_Item, 0, len(elements), context.temp_allocator)
	for p in elements do if e := (^Quick_Element)(p); e != nil && !is_separator(e) do append(&out, e.item)
	return out[:]
}

@(private = "file")
section_of :: proc(l: ^Quick_Input_List, element: rawptr) -> ^Quick_Element {
	e := (^Quick_Element)(element)
	if e == nil || e.parent == nil || e.parent.row_index < 0 do return nil
	return e.parent
}

@(private = "file")
set_focus_inside :: proc(separator: ^Quick_Element, reason: Focus_Inside, value: bool) {
	if (reason in separator.focus_inside) == value do return
	if value do separator.focus_inside += {reason}
	else do separator.focus_inside -= {reason}
	if separator.row != nil do dom.toggle_class(separator.row.entry, "focus-inside", separator.focus_inside != {})
}

@(private = "file")
register_listeners :: proc(l: ^Quick_Input_List) {
	list := l.list.list
	// Avoid the click that Space on a check box makes.
	base.store_add(&l.store, dom.add_listener(l.container, .Click, l, proc(data: rawptr, e: ^dom.Event) {
		if e.client_x != 0 || e.client_y != 0 do base.fire(&(^Quick_Input_List)(data).on_leave, struct{}{})
	}))
	base.store_add(&l.store, dom.add_listener(l.container, .Auxclick, l, proc(data: rawptr, e: ^dom.Event) {
		if e.button == 1 do base.fire(&(^Quick_Input_List)(data).on_leave, struct{}{})
	}))
	// There is no context menu: such a click opens the item, which makes Ctrl-click work on macOS.
	base.store_add(&l.store, base.subscribe(&list.on_context_menu, l, proc(data: rawptr, e: base_ui.List_Context_Menu_Event) {
		if e.element == nil do return
		if e.browser_event != nil do dom.prevent_default(e.browser_event)
		base_ui.list_set_selection((^Quick_Input_List)(data).list.list, {e.index})
	}))
	base.store_add(&l.store, base.subscribe(&list.on_did_change_focus, l, proc(data: rawptr, e: base_ui.List_Event) {
		l := (^Quick_Input_List)(data)
		section := section_of(l, e.elements[0]) if len(e.elements) > 0 else nil
		for p in l.rows do if s := (^Quick_Element)(p); is_separator(s) do set_focus_inside(s, .Active_Item, s == section)
		if l.hover_follows_focus && len(e.elements) > 0 {
			if first := (^Quick_Element)(e.elements[0]); !is_separator(first) do show_hover(l, first)
		}
		base.fire(&l.on_did_change_focus, items_of(e.elements))
	}))
	base.store_add(&l.store, base.subscribe(&list.on_did_change_selection, l, on_list_selection))
	base.store_add(&l.store, base.subscribe(&list.view.on_mouse_over, l, proc(data: rawptr, e: base_ui.List_Mouse_Event) {
		l := (^Quick_Input_List)(data)
		if section := section_of(l, e.element); section != nil do set_focus_inside(section, .Mouse_Hover, true)
		wait_for_hover(l, e)
	}))
	base.store_add(&l.store, base.subscribe(&list.view.on_mouse_out, l, proc(data: rawptr, e: base_ui.List_Mouse_Event) {
		l := (^Quick_Input_List)(data)
		if section := section_of(l, e.element); section != nil do set_focus_inside(section, .Mouse_Hover, false)
		// Moving inside a row also gives events.
		if row := row_of(e.element); row != nil && base_ui.is_ancestor(e.browser_event.related_target, row.entry) do return
		base.timeout_timer_cancel(&l.hover_timer)
	}))
}

// Selecting a separator moves it to the top and the focus to the first item after it.
@(private = "file")
on_list_selection :: proc(data: rawptr, e: base_ui.List_Event) {
	l := (^Quick_Input_List)(data)
	list := l.list.list
	items := items_of(e.elements)
	if len(items) != len(e.elements) {
		if len(e.elements) == 1 {
			separator := (^Quick_Element)(e.elements[0])
			if first := separator.row_index + 1; first < len(l.rows) && !is_separator((^Quick_Element)(l.rows[first])) {
				base_ui.list_set_focus(list, {first})
			}
			base_ui.list_reveal(list, separator.row_index, 0)
		}
		remaining := make([dynamic]int, context.temp_allocator)
		for p in e.elements do if s := (^Quick_Element)(p); !is_separator(s) do append(&remaining, s.row_index)
		base_ui.list_set_selection(list, remaining[:])
	}
	base.fire(&l.on_did_change_selection, Quick_List_Selection_Event{items, e.browser_event})
}

// #endregion

// #region Items

@(private = "file")
destroy_elements :: proc(l: ^Quick_Input_List) {
	for e in l.elements {
		clear_highlights(e)
		drop(e.sort_label)
		base.emitter_destroy(&e.check.on_did_change)
		e.row_index = -1
		free_later(e)
	}
	clear(&l.elements)
	clear(&l.rows)
	l.hover_element = nil
}

@(private = "file")
clear_highlights :: proc(e: ^Quick_Element) {
	if e.matched {
		delete(e.highlights.label, heap())
		delete(e.highlights.description, heap())
		delete(e.highlights.detail, heap())
	}
	e.highlights, e.matched = {}, false
}

// Keeps a reference to the set; nil empties the list.
@(private)
quick_list_set_items :: proc(l: ^Quick_Input_List, set: ^Quick_Item_Set) {
	hide_hover(l)
	l.hover_follows_focus = false
	base.timeout_timer_cancel(&l.hover_timer)
	assign(&l.query, "")
	old_set := l.set
	l.set = quick_item_set_retain(set)

	// The rows of the old elements go first.
	clear(&l.rows)
	base_ui.list_splice(l.list.list, 0, base_ui.list_length(l.list.list))
	destroy_elements(l)
	quick_item_set_release(old_set)

	l.has_checkboxes = dom.has_class(l.parent, "show-checkboxes")
	items := set.items if set != nil else nil
	section: ^Quick_Element
	children := 0
	for item, i in items {
		if item.type == .Separator && len(item.buttons) == 0 do continue // part of the next item
		e := make_new(Quick_Element)
		e.list, e.item, e.index, e.child_index, e.row_index = l, item, i, i, -1
		append(&l.elements, e)
		if item.type == .Separator {
			section, children = e, 0
			continue
		}
		e.inline_separator = separator_before(items, i)
		e.has_checkbox = l.has_checkboxes && !item.not_pickable
		e.highlights = item.highlights
		if section != nil {
			e.parent, e.child_index = section, children
			children += 1
		}
	}
	show_elements(l, false)
}

// The separator without buttons right above an item.
@(private = "file")
separator_before :: proc(items: []^Quick_Pick_Item, index: int) -> ^Quick_Pick_Item {
	if index == 0 do return nil
	previous := items[index - 1]
	return previous if previous.type == .Separator && len(previous.buttons) == 0 else nil
}

@(private = "file")
show_elements :: proc(l: ^Quick_Input_List, sorted: bool) {
	for e in l.elements do e.row_index = -1
	clear(&l.rows)
	if sorted {
		// Without separators
		for e in l.elements do if !is_separator(e) && !e.hidden {
			if e.sort_label == "" {
				text := e.item.label
				if !e.item.ignore_icons do text = base.parse_label_with_icons(text, context.temp_allocator).text
				e.sort_label = clone(utf8(base.text_trim(text)))
			}
			append(&l.rows, e)
		}
		context.user_ptr = l
		slice.stable_sort_by_cmp(l.rows[:], proc(a, b: rawptr) -> slice.Ordering {
			return slice.Ordering(clamp(compare_entries((^Quick_Element)(a), (^Quick_Element)(b), (^Quick_Input_List)(context.user_ptr).query), -1, 1))
		})
	} else {
		section: ^Quick_Element // waits for a visible item
		for e in l.elements {
			if is_separator(e) {
				section = e
			} else if !e.hidden {
				if section != nil do append(&l.rows, section)
				section = nil
				append(&l.rows, e)
			}
		}
	}
	for p, i in l.rows do (^Quick_Element)(p).row_index = i
	base_ui.list_splice(l.list.list, 0, base_ui.list_length(l.list.list), l.rows[:])

	visible := 0
	for e in l.elements do if !is_separator(e) && !e.hidden do visible += 1
	if visible != l.visible_count {
		l.visible_count = visible
		base.fire(&l.on_changed_visible_count, visible)
	}
	if l.has_checkboxes do update_checked(l)
}

@(private = "file")
compare_entries :: proc(a, b: ^Quick_Element, query: string) -> int {
	in_a, in_b := len(a.highlights.label) > 0, len(b.highlights.label) > 0
	if in_a && !in_b do return -1
	if !in_a && in_b do return 1
	if !in_a && !in_b do return 0
	return base.compare_anything(a.sort_label, b.sort_label, strings.to_lower(query, context.temp_allocator))
}

// False when there is nothing to filter by.
@(private)
quick_list_filter :: proc(l: ^Quick_Input_List, value: string) -> bool {
	assign(&l.query, value)
	list := l.list.list
	if !(l.sort_by_label || l.match_on_label || l.match_on_description || l.match_on_detail) {
		base_ui.list_layout(list)
		return false
	}
	items := l.set.items if l.set != nil else nil
	with_whitespace := utf16(value)
	query := base.text_trim(with_whitespace)
	if query == "" || !(l.match_on_label || l.match_on_description || l.match_on_detail) {
		for e in l.elements do if !is_separator(e) {
			clear_highlights(e)
			e.hidden = false
			e.inline_separator = separator_before(items, e.index)
		}
	} else {
		current: ^Quick_Pick_Item
		for e in l.elements do if !is_separator(e) {
			clear_highlights(e)
			e.matched = true
			found: [3]bool
			if l.match_on_label {
				if l.match_mode == .Fuzzy do e.highlights.label, found[0] = matches_fuzzy(query, e.item.label, e.item.ignore_icons)
				else do e.highlights.label, found[0] = matches_contiguous(with_whitespace, e.item.label, e.item.ignore_icons)
			}
			if l.match_on_description do e.highlights.description, found[1] = matches_fuzzy(query, e.item.description, e.item.ignore_icons)
			if l.match_on_detail do e.highlights.detail, found[2] = matches_fuzzy(query, e.item.detail, e.item.ignore_icons)
			e.hidden = found == {} && !e.item.always_show
			e.inline_separator = nil
			// The separators show unless the items are sorted by their match.
			if !l.sort_by_label {
				if previous := separator_before(items, e.index); previous != nil do current = previous
				if current != nil && !e.hidden {
					e.inline_separator = current
					current = nil
				}
			}
		}
	}
	show_elements(l, l.sort_by_label && query != "")
	base_ui.list_layout(list)
	return true
}

@(private = "file")
matches_fuzzy :: proc(query, text: string16, ignore_icons: bool) -> ([]base.Match, bool) {
	target := base.Parsed_Label_With_Icons{text = text}
	if !ignore_icons do target = base.parse_label_with_icons(text, context.temp_allocator)
	return base.matches_fuzzy_icon_aware(query, target, allocator = heap())
}

@(private = "file")
matches_contiguous :: proc(query, text: string16, ignore_icons: bool) -> ([]base.Match, bool) {
	target := base.Parsed_Label_With_Icons{text = text}
	if !ignore_icons do target = base.parse_label_with_icons(text, context.temp_allocator)
	// An icon at the start can leave whitespace behind.
	trimmed := target.text
	if len(target.icon_offsets) > 0 do trimmed = base.ltrim(target.text, string16(" "))
	leading := len(target.text) - len(trimmed)
	start := base.text_index_of(base.text_to_lower_case(trimmed, context.temp_allocator), base.text_to_lower_case(query, context.temp_allocator))
	if start < 0 do return nil, false
	shift := 0
	if len(target.icon_offsets) > 0 do shift = target.icon_offsets[min(start + leading, len(target.icon_offsets) - 1)] + leading
	out := make([]base.Match, 1, heap())
	out[0] = {start + shift, start + shift + len(query)}
	return out, true
}

// #endregion

// #region Focus, selection and checks

@(private = "file")
element_of :: proc(l: ^Quick_Input_List, item: ^Quick_Pick_Item) -> ^Quick_Element {
	for e in l.elements do if e.item == item do return e
	return nil
}

@(private = "file")
row_of :: proc(element: rawptr) -> ^Quick_Row {
	e := (^Quick_Element)(element)
	return e.row if e != nil else nil
}

@(private = "file")
row_indexes :: proc(l: ^Quick_Input_List, items: []^Quick_Pick_Item) -> []int { // temp
	out := make([dynamic]int, context.temp_allocator)
	for item in items do if e := element_of(l, item); e != nil && e.row_index >= 0 do append(&out, e.row_index)
	slice.sort(out[:])
	return out[:]
}

@(private)
quick_list_set_focused_items :: proc(l: ^Quick_Input_List, items: []^Quick_Pick_Item) {
	base_ui.list_set_focus(l.list.list, row_indexes(l, items))
	if len(items) == 0 do return
	if focus := base_ui.list_get_focus(l.list.list); len(focus) > 0 do base_ui.list_reveal(l.list.list, focus[0])
}

@(private)
quick_list_set_selected_items :: proc(l: ^Quick_Input_List, items: []^Quick_Pick_Item) {
	base_ui.list_set_selection(l.list.list, row_indexes(l, items))
}

@(private)
quick_list_checked_items :: proc(l: ^Quick_Input_List) -> []^Quick_Pick_Item { // temp
	out := make([dynamic]^Quick_Pick_Item, context.temp_allocator)
	for e in l.elements do if e.is_checked do append(&out, e.item)
	return out[:]
}

@(private = "file")
begin_checks :: proc(l: ^Quick_Input_List) {l.buffering_checks += 1}

@(private = "file")
end_checks :: proc(l: ^Quick_Input_List) {
	l.buffering_checks -= 1
	if l.buffering_checks > 0 || !l.checks_changed do return
	l.checks_changed = false
	update_checked(l)
}

@(private)
quick_list_set_checked_items :: proc(l: ^Quick_Input_List, items: []^Quick_Pick_Item) {
	checked := make(map[^Quick_Pick_Item]struct{}, context.temp_allocator)
	for item in items do checked[item] = {}
	begin_checks(l)
	defer end_checks(l)
	for e in l.elements do if !is_separator(e) do set_checked(e, e.item in checked)
}

@(private)
quick_list_set_all_visible_checked :: proc(l: ^Quick_Input_List, checked: bool) {
	begin_checks(l)
	defer end_checks(l)
	for e in l.elements do if !is_separator(e) && !e.hidden && !e.item.disabled && !e.item.not_pickable do set_checked(e, checked)
}

@(private)
quick_list_toggle_checkbox :: proc(l: ^Quick_Input_List) {
	begin_checks(l)
	defer end_checks(l)
	elements := make([dynamic]^Quick_Element, context.temp_allocator)
	for p in base_ui.list_get_focused_elements(l.list.list) do if e := (^Quick_Element)(p); !is_separator(e) do append(&elements, e)
	all := all_visible_checked(elements[:], true)
	for e in elements do if !e.item.disabled do set_checked(e, !all)
}

@(private = "file")
all_visible_checked :: proc(elements: []^Quick_Element, when_none_visible: bool) -> bool {
	result := when_none_visible
	for e in elements do if !is_separator(e) && !e.hidden && !e.item.not_pickable {
		if !e.is_checked do return false
		result = true
	}
	return result
}

@(private = "file")
update_checked :: proc(l: ^Quick_Input_List) {
	all := all_visible_checked(l.elements[:], false)
	checked := quick_list_checked_items(l)
	all_changed, count_changed := all != l.all_visible_checked, len(checked) != l.checked_count
	items_changed := !slice.equal(checked, l.checked_items[:])
	l.all_visible_checked, l.checked_count = all, len(checked)
	if items_changed {
		clear(&l.checked_items)
		append(&l.checked_items, ..checked)
	}
	if all_changed do base.fire(&l.on_changed_all_visible_checked, all)
	if count_changed do base.fire(&l.on_changed_checked_count, len(checked))
	if items_changed do base.fire(&l.on_changed_checked_elements, checked)
}

@(private)
quick_list_focus :: proc(l: ^Quick_Input_List, focus: Quick_Pick_Focus) {
	items := 0
	for e in l.elements do if !is_separator(e) do items += 1
	if items == 0 do return
	what := focus
	if what == .Second && items < 2 do what = .First

	list := l.list.list
	is_item :: proc(_: rawptr, element: rawptr) -> bool {return !is_separator((^Quick_Element)(element))}
	reveal :: proc(data: rawptr, element: rawptr) -> bool {
		l, e := (^Quick_Input_List)(data), (^Quick_Element)(element)
		if is_separator(e) do return false
		base_ui.list_reveal(l.list.list, e.row_index)
		return true
	}
	reveal_backwards :: proc(data: rawptr, element: rawptr) -> bool {
		l, e := (^Quick_Input_List)(data), (^Quick_Element)(element)
		if is_separator(e) do return false
		if e.row_index > 0 && is_separator((^Quick_Element)(l.rows[e.row_index - 1])) do base_ui.list_reveal(l.list.list, e.row_index - 1)
		// A separator can be visible at the bottom while its item is not.
		base_ui.list_reveal(l.list.list, e.row_index)
		return true
	}
	first_focus :: proc(list: ^base_ui.List) -> int {
		f := base_ui.list_get_focus(list)
		return f[0] if len(f) > 0 else -1
	}

	switch what {
	case .First:
		base_ui.list_set_scroll_top(list, 0)
		base_ui.list_focus_first(list, filter = {nil, is_item})
	case .Second:
		base_ui.list_set_scroll_top(list, 0)
		seen := 0
		for p in l.rows do if e := (^Quick_Element)(p); !is_separator(e) {
			seen += 1
			if seen < 2 do continue
			base_ui.list_set_focus(list, {e.row_index})
			break
		}
	case .Last:
		base_ui.list_set_scroll_top(list, base_ui.list_scroll_height(list))
		base_ui.list_focus_last(list, filter = {nil, is_item})
	case .Next, .Previous:
		before := first_focus(list)
		if what == .Next do base_ui.list_focus_next(list, 1, l.should_loop, nil, {l, reveal})
		else do base_ui.list_focus_previous(list, 1, l.should_loop, nil, {l, reveal_backwards})
		if before >= 0 && before == first_focus(list) do base.fire(&l.on_leave, struct{}{})
	case .Next_Page: base_ui.list_focus_next_page(list, filter = {l, reveal})
	case .Previous_Page: base_ui.list_focus_previous_page(list, filter = {l, reveal_backwards})
	case .Next_Separator, .Previous_Separator: focus_section(l, what == .Next_Separator)
	}
}

@(private = "file")
focus_section :: proc(l: ^Quick_Input_List, next: bool) {
	Section :: struct {
		item, separator: ^Quick_Element,
	}
	list := l.list.list
	focus := base_ui.list_get_focus(list)
	focused := (^Quick_Element)(l.rows[focus[0]]) if len(focus) > 0 else nil

	sections := make([dynamic]Section, context.temp_allocator)
	separator: ^Quick_Element
	starts, current := true, -1
	for p in l.rows {
		e := (^Quick_Element)(p)
		if is_separator(e) {
			separator, starts = e, true
			if e == focused do current = len(sections)
			continue
		}
		if starts || e.inline_separator != nil do append(&sections, Section{e, separator})
		if e == focused do current = len(sections) - 1
		starts, separator = false, nil
	}
	if len(sections) == 0 do return

	at_start := focused != nil && (is_separator(focused) || (current >= 0 && current < len(sections) && focused == sections[current].item))
	delta := 1 if next else (-1 if at_start else 0)
	section := sections[(current + delta + len(sections)) % len(sections)]
	if next && section.item == focused {
		base_ui.list_set_scroll_top(list, base_ui.list_scroll_height(list))
		base_ui.list_focus_last(list, filter = {nil, proc(_: rawptr, element: rawptr) -> bool {return !is_separator((^Quick_Element)(element))}})
		return
	}
	base_ui.list_set_focus(list, {section.item.row_index})
	if section.separator != nil && section.separator.row == nil do base_ui.list_reveal(list, section.separator.row_index, 0)
	else if section.item.inline_separator != nil && section.item.row == nil do base_ui.list_reveal(list, section.item.row_index, 0)
	else do base_ui.list_reveal(list, section.item.row_index)
}

@(private)
quick_list_clear_focus :: proc(l: ^Quick_Input_List) {base_ui.list_set_focus(l.list.list, nil)}

@(private)
quick_list_active_descendant :: proc(l: ^Quick_Input_List) -> string {
	return dom.get_attribute(base_ui.list_get_html_element(l.list.list), "aria-activedescendant")
}

// #endregion

@(private)
quick_list_layout :: proc(l: ^Quick_Input_List, max_height: f64) {
	element := base_ui.list_get_html_element(l.list.list)
	if max_height > 0 {
		// Aligned with the rows, and a little more to show that there is more
		rows := f64(int(max_height / 44)) * 44
		dom.style_set_px(element, .Max_Height, rows + 6)
	} else {
		dom.style_remove(element, .Max_Height)
	}
	base_ui.list_layout(l.list.list)
	hide_hover_if_moved(l)
}

// #region Hover

@(private = "file")
hover_is_shown :: proc(l: ^Quick_Input_List) -> bool {
	hover, ok := l.last_hover.?
	return ok && !hover.is_disposed(hover.data)
}

@(private = "file")
hide_hover :: proc(l: ^Quick_Input_List) {
	if hover, ok := l.last_hover.?; ok && !hover.is_disposed(hover.data) {
		if l.hover_delegate.on_did_hide_hover != nil do l.hover_delegate.on_did_hide_hover(l.hover_delegate.data)
		hover.dispose(hover.data)
	}
	l.last_hover = nil
}

@(private = "file")
wait_for_hover :: proc(l: ^Quick_Input_List, e: base_ui.List_Mouse_Event) {
	is_link :: proc(n: ^dom.Node) -> bool {return n != nil && n.kind == .Element && n.tag == dom.atom("a")}
	// A link may have a tooltip of its own.
	if is_link(e.browser_event.target) {
		base.timeout_timer_cancel(&l.hover_timer)
		return
	}
	row := row_of(e.element)
	if row != nil && !is_link(e.browser_event.related_target) && base_ui.is_ancestor(e.browser_event.related_target, row.entry) do return
	l.hover_element = (^Quick_Element)(e.element)
	base.timeout_timer_cancel_and_set(&l.hover_timer, l, proc(data: rawptr) {
		l := (^Quick_Input_List)(data)
		if e := l.hover_element; e != nil && !is_separator(e) do show_hover(l, e)
	}, l.hover_delegate.delay(l.hover_delegate.data, nil))
}

@(private = "file")
show_hover :: proc(l: ^Quick_Input_List, e: ^Quick_Element) {
	hide_hover(l)
	if e.row == nil || e.item.tooltip == nil do return
	base.fire(&l.on_will_show_item_hover, struct{}{})

	active := base_ui.get_active_element()
	if l.hover_focus_return != nil do dom.node_release(l.hover_focus_return)
	l.hover_focus_return = nil
	if active != nil && !(l.hover_host != nil && base_ui.is_ancestor(active, l.hover_host)) do l.hover_focus_return = dom.node_retain(active)

	content: base_ui.Hover_Content
	switch t in e.item.tooltip {
	case string: content = t
	case base.Markdown_String: content = t
	}
	l.last_hover = l.hover_delegate.show_hover(l.hover_delegate.data, {
		managed = {data = l.link_data, link_handler = l.open_link},
		content = content,
		target = {target_elements = {e.row.entry}},
		show_pointer = true,
		// Inside the list, so that the focus can move into the hover without closing the picker
		container = get_hover_host(l),
		hover_position = .Right,
	}, false)
	box := dom.get_bounding_client_rect(l.container)
	l.last_hover_position = {box.x, box.y}
}

@(private = "file")
get_hover_host :: proc(l: ^Quick_Input_List) -> ^dom.Element {
	if l.hover_host != nil do return l.hover_host
	l.hover_host = base_ui.append_emmet(l.container, "div.quick-input-list-hover-host")
	// Escape closes the hover. The focus goes back first, or the picker would lose it; then the event closes the picker too.
	dom.add_listener(l.hover_host, .Key_Down, l, proc(data: rawptr, e: ^dom.Event) {
		l := (^Quick_Input_List)(data)
		k := base_ui.standard_keyboard_event(e)
		if key_is(&k, .Escape) && base_ui.is_ancestor_of_active_element(l.hover_host) do return_focus_from_hover(l)
	}, {capture = true})
	return l.hover_host
}

@(private = "file")
return_focus_from_hover :: proc(l: ^Quick_Input_List) {
	if l.hover_focus_return != nil && dom.is_connected(l.hover_focus_return) do dom.focus(l.hover_focus_return)
	else do base_ui.list_dom_focus(l.list.list)
}

// The hover does not move with the picker.
@(private = "file")
hide_hover_if_moved :: proc(l: ^Quick_Input_List) {
	if !hover_is_shown(l) do return
	box := dom.get_bounding_client_rect(l.container)
	if l.last_hover_position == {box.x, box.y} do return
	had_focus := l.hover_host != nil && base_ui.is_ancestor_of_active_element(l.hover_host)
	hide_hover(l)
	if had_focus do return_focus_from_hover(l)
}

// Shows the tooltip of the item with the focus, and then of each item that gets it; or hides it.
@(private)
quick_list_toggle_hover :: proc(l: ^Quick_Input_List) {
	focus := base_ui.list_get_focused_elements(l.list.list)
	if len(focus) == 0 do return
	e := (^Quick_Element)(focus[0])
	if e.item.tooltip == nil || is_separator(e) do return
	if hover_is_shown(l) {
		hide_hover(l)
		return
	}
	show_hover(l, e)
	l.hover_follows_focus = true
}

// #endregion
