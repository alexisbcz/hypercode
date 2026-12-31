// Ported from vscode/src/vs/platform/actionWidget/browser/actionList.ts and actionWidgetMotion.ts (MIT)
// What an action list shows, and its rows. The widget is in action_list_widget.odin.
package platform_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

ACCEPT_SELECTED_ACTION_COMMAND :: "acceptSelectedCodeAction"
PREVIEW_SELECTED_ACTION_COMMAND :: "previewSelectedCodeAction"

ACTION_WIDGET_ANIMATED_CLASS :: "action-widget-animated"
ACTION_WIDGET_DROPDOWN_MOTION_CLASS :: "action-widget-dropdown"
ACTION_WIDGET_DROPDOWN_MOTION_CLOSING_CLASS :: "action-widget-dropdown-closing"

// Completes the scale entrance before measuring or positioning dependent UI.
finish_action_widget_opening_animation :: proc(widget: ^dom.Element) {
	for animation in dom.get_animations(widget) {
		if dom.animation_name_of(animation) == dom.atom("action-widget-scale-open") do dom.animation_finish(animation)
	}
}

// #region Items

Action_List_Item_Kind :: enum u8 {
	Action,
	Header,
	Separator,
}

Action_List_Link :: struct {
	label: string, // e.g. "Learn more"
	uri:   string,
}

// Makes the content when the panel opens. The node stays with its maker, who holds it with dom.node_retain.
Action_List_Hover_Factory :: struct {
	data:    rawptr,
	create:  proc(data: rawptr) -> ^dom.Element,
	dispose: proc(data: rawptr, content: ^dom.Element), // optional; when a node was made only to compare it
}

Action_List_Hover_Content :: union {
	string, // Markdown
	base.Markdown_String,
	^dom.Element, // the owner holds it with dom.node_retain
	Action_List_Hover_Factory,
}

// Shown next to an item with the focus or below the mouse.
Action_List_Item_Hover :: struct {
	content:                    Action_List_Hover_Content,
	actions:                    []base_ui.Hover_Action_Options, // below the content
	disposable:                 base.Disposable, // passes to the widget when the hover shows, and ends with the widget
	expandable:                 bool, // the keyboard can enter the panel, and the row has a chevron
	hide_indicator:             bool, // no chevron
	tab_through_panel:          bool, // Tab goes through the toolbar of the row and the panel, the arrow keys stay with the list
	data:                       rawptr,
	get_tabbable_elements:      proc(data: rawptr) -> []^dom.Element, // in the content, in the order of Tab; optional
	content_owns_padding:       bool,
	panel_class_name:           string, // one class
	align_to_parent:            bool, // touch the action widget instead of the list in it
	align_to_parent_bottom:     bool,
	preserve_vertical_position: bool, // the top stays when the content or the rows change
	align_to_anchor_top:        bool, // the top of the row
	align_to_parent_top:        bool, // the top of the popup
}

// A switch in an item. It does not select the item.
Action_List_Item_Toggle :: struct {
	label:          string,
	checked:        bool,
	checked_events: ^base.Value_With_Change_Event(bool), // for the accessible name of a standalone toggle that changes in place; optional
	data:           rawptr,
	on_change:      proc(data: rawptr, checked: bool),
	title:          string, // default: the label
	show_info_icon: bool,
	disabled:       bool,
}

Action_List_Badge :: struct {
	label:      string,
	class_name: string, // one class
	tooltip:    string,
}

Action_List_Group :: struct {
	icon:  Maybe(base.Theme_Icon),
	title: string,
}

// What an action of a submenu shows besides its own fields
Action_List_Action_Details :: struct {
	icon:          Maybe(base.Theme_Icon), // default: a check mark for checked actions
	hover_content: string, // Markdown
	data:          rawptr,
	on_remove:     proc(data: rawptr) -> ^base.Promise(struct{}),
}

// Identified by its pointer. Everything lives until `drop` of its Action_List_Items.
Action_List_Item :: struct {
	item:                    rawptr, // for the delegate; nil for what cannot be selected
	id:                      string, // finds the item again after an update
	checked:                 bool, // gets the focus when the list opens
	kind:                    Action_List_Item_Kind,
	group:                   Maybe(Action_List_Group),
	disabled:                bool,
	focusable_when_disabled: bool,
	label:                   string,
	label_icon:              Maybe(base.Theme_Icon), // beside the label
	detail:                  string, // a second line
	detail_link:             Maybe(Action_List_Link), // at the end of the detail; Tab reaches it
	inline_toggle:           Maybe(Action_List_Item_Toggle), // in a row of its own
	standalone_toggle:       Maybe(Action_List_Item_Toggle), // in the row of the label
	description:             base_ui.Label_Text,
	filter_text:             string, // more text for the filter
	aria_description:        string, // instead of the description
	opens_dialog:            bool,
	hover:                   Maybe(Action_List_Item_Hover),
	submenu_actions:         []^base.Action,
	submenu_data:            rawptr,
	get_action_details:      proc(data: rawptr, action: ^base.Action) -> Action_List_Action_Details, // of the submenu; optional
	open_submenu_on_click:   bool, // or the expandable hover, instead of selecting the item
	submenu_options:         ^Action_List_Options,
	submenu_button:          Maybe(Action_List_Submenu_Button), // instead of the chevron; the submenu stays open until dismissed
	filter_items:            []^Action_List_Item, // replace the item while there is a filter
	keybinding:              Maybe(base.Resolved_Keybinding),
	can_preview:             Maybe(bool),
	hide_icon:               bool,
	icon_classes:            []string, // instead of the icon of the group
	tooltip:                 string,
	data:                    rawptr, // for the callbacks
	on_did_become_visible:   proc(data: rawptr), // by scrolling; optional
	on_remove:               proc(data: rawptr) -> ^base.Promise(struct{}), // adds a remove button; may return nil
	toolbar_actions:         []^base.Action,
	toolbar_labels:          bool, // labels instead of icons
	toolbar_dialog_action_ids: []string, // actions that open a dialog
	section:                 string, // items with the same section collapse together
	is_section_toggle:       bool,
	class_name:              string,
	height_in_lines:         f64, // from 1
	badge:                   string,
	badge_before_label:      bool,
	additional_badges:       []Action_List_Badge,
	show_always:             bool, // whatever the filter is
}

Action_List_Submenu_Button :: struct {
	icon:  base.Theme_Icon,
	label: string,
}

// The slice is copied. `drop` runs in a later turn, when nothing uses the items any more.
Action_List_Items :: struct {
	items: []^Action_List_Item,
	data:  rawptr,
	drop:  proc(data: rawptr, items: []^Action_List_Item),
}

@(private)
action_item_has_panel :: proc(item: ^Action_List_Item) -> bool { // hasExpandablePanel
	hover, has_hover := item.hover.?
	return len(item.submenu_actions) > 0 || has_hover && hover.expandable
}

@(private)
action_item_has_submenu_indicator :: proc(item: ^Action_List_Item) -> bool {
	hover, _ := item.hover.?
	return action_item_has_panel(item) && !hover.hide_indicator
}

// #endregion

// #region Rows

@(private)
Action_List_Row :: struct {
	widget:            ^Action_List_Widget,
	item:              ^Action_List_Item, // while rendered
	container:         ^dom.Element,
	icon:              ^dom.Element,
	label_icon:        ^dom.Element,
	text:              ^dom.Element,
	badge:             ^dom.Element,
	additional_badges: ^dom.Element,
	description:       ^dom.Element,
	group_title:       ^dom.Element,
	detail:            ^dom.Element,
	keybinding:        ^base_ui.Keybinding_Label,
	toolbar:           ^dom.Element,
	indicator:         ^dom.Element,
	toggle_container:  ^dom.Element,
	class_names:       string, // of the item; owned
	// Of the item
	store:             base.Disposable_Store,
	action_bar:        ^base_ui.Action_Bar,
	toggle:            ^base_ui.Switch,
	link:              ^Link,
	markdown:          ^Rendered_Markdown,
	remove_action:     ^base.Action,
}

@(private)
action_list_renderers :: proc(w: ^Action_List_Widget) -> [3]base_ui.List_Renderer {
	return {
		{data = w, template_id = "action", render_template = render_action_template, render_element = render_action, dispose_element = dispose_action, dispose_template = dispose_action_template},
		{data = w, template_id = "header", render_template = proc(data: rawptr, container: ^dom.Element) -> rawptr {
			dom.add_class(container, "group-header")
			return base_ui.append_emmet(container, "span")
		}, render_element = proc(data, element: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {
			item := (^Action_List_Item)(element)
			group, has_group := item.group.?
			dom.set_text_utf8((^dom.Element)(template_data), group.title if has_group else item.label)
		}, dispose_template = proc(data, template_data: rawptr) {}},
		{data = w, template_id = "separator", render_template = render_separator_template, render_element = render_separator, dispose_element = dispose_separator, dispose_template = proc(data, template_data: rawptr) {
			dispose_separator(data, nil, -1, template_data, {})
			free(template_data, heap())
		}},
	}
}

@(private)
action_list_template_id :: proc(item: ^Action_List_Item) -> string {
	switch item.kind {
	case .Action: return "action"
	case .Header: return "header"
	case .Separator: return "separator"
	}
	return ""
}

@(private = "file")
Separator_Row :: struct {
	container, text, badges, detail: ^dom.Element,
	store:                           base.Disposable_Store,
}

@(private = "file")
render_separator_template :: proc(data: rawptr, container: ^dom.Element) -> rawptr {
	r := make_new(Separator_Row)
	dom.add_class(container, "separator")
	r.container = container
	r.text = base_ui.append_emmet(container, "span")
	r.badges = base_ui.append_emmet(container, "span.action-item-additional-badges", {"aria-hidden", "true"})
	r.detail = base_ui.append_emmet(container, "span.detail")
	r.store.items.allocator = heap()
	return r
}

@(private = "file")
render_separator :: proc(data, element: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {
	w, r, item := (^Action_List_Widget)(data), (^Separator_Row)(template_data), (^Action_List_Item)(element)
	base.store_clear(&r.store)
	dom.toggle_class(r.container, "has-label", item.label != "")
	dom.set_text_utf8(r.text, item.label)
	dom.toggle_class(r.container, "has-detail", item.detail != "")
	dom.set_text_utf8(r.detail, item.detail)
	show(r.detail, item.detail != "")
	render_additional_badges(w, item.additional_badges, r.badges, &r.store)
}

@(private = "file")
dispose_separator :: proc(data, element: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {
	base.store_clear(&(^Separator_Row)(template_data).store)
}

@(private = "file")
show :: proc(el: ^dom.Element, visible: bool) {set_style(el, .Display, "" if visible else "none")}

@(private = "file")
render_additional_badges :: proc(w: ^Action_List_Widget, badges: []Action_List_Badge, container: ^dom.Element, store: ^base.Disposable_Store) {
	dom.clear_children(container)
	for badge in badges {
		label := base_ui.append_emmet(container, "span.action-item-badge")
		dom.set_text_utf8(label, badge.label)
		add_class(label, badge.class_name)
		if hovers := platform.services_get(w.services, Hover_Service); badge.tooltip != "" && hovers != nil {
			dom.set_attribute(label, "title", "")
			base.store_add(store, hover_service_setup_delayed_hover(hovers, label, {options = {content = badge.tooltip}}))
		}
	}
	show(container, len(badges) > 0)
}

@(private = "file")
render_action_template :: proc(data: rawptr, container: ^dom.Element) -> rawptr {
	r := make_new(Action_List_Row)
	r.widget, r.container = (^Action_List_Widget)(data), container
	r.store.items.allocator = heap()
	dom.add_class(container, "action")
	r.icon = base_ui.append_emmet(container, "div.icon", {"aria-hidden", "true"})
	r.label_icon = base_ui.append_emmet(container, "span.action-list-label-icon", {"aria-hidden", "true"})
	r.text = base_ui.append_emmet(container, "span.title")
	r.badge = base_ui.append_emmet(container, "span.action-item-badge", {"aria-hidden", "true"})
	r.additional_badges = base_ui.append_emmet(container, "span.action-item-additional-badges", {"aria-hidden", "true"})
	r.description = base_ui.append_emmet(container, "span.description")
	r.group_title = base_ui.append_emmet(container, "span.group-title")
	r.detail = base_ui.append_emmet(container, "span.detail")
	r.keybinding = base_ui.keybinding_label_create(container, base.OS)
	r.toolbar = base_ui.append_emmet(container, "div.action-list-item-toolbar")
	r.indicator = base_ui.append_emmet(container, "div.action-list-submenu-indicator", {"aria-hidden", "true"})
	r.toggle_container = base_ui.append_emmet(container, "div.action-list-item-inline-toggle")

	// Keep clicks on the toggle row from selecting the item.
	dom.add_listener(r.toggle_container, .Click, r, proc(data: rawptr, e: ^dom.Event) {
		if (^Action_List_Row)(data).toggle != nil do dom.stop_propagation(e)
	})
	dom.add_listener(r.toolbar, .Mouse_Down, r, proc(data: rawptr, e: ^dom.Event) {
		dom.prevent_default(e)
		if (^Action_List_Row)(data).widget.options.stop_toolbar_pointer_propagation do dom.stop_propagation(e)
	})
	dom.add_listener(r.toolbar, .Click, r, proc(data: rawptr, e: ^dom.Event) {
		if (^Action_List_Row)(data).widget.options.stop_toolbar_pointer_propagation do dom.stop_propagation(e)
	})
	dom.add_listener(r.indicator, .Click, r, proc(data: rawptr, e: ^dom.Event) {
		r := (^Action_List_Row)(data)
		if r.item == nil || !action_item_has_submenu_indicator(r.item) do return
		dom.stop_propagation(e)
		action_list_on_click_submenu_indicator(r.widget, r.item)
	})
	return r
}

@(private = "file")
dispose_action_template :: proc(data, template_data: rawptr) {
	r := (^Action_List_Row)(template_data)
	unbind(r)
	base_ui.keybinding_label_destroy(r.keybinding)
	base.store_destroy(&r.store)
	drop(r.class_names)
	free_later(r)
}

@(private = "file")
dispose_action :: proc(data, element: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {unbind((^Action_List_Row)(template_data))}

@(private = "file")
unbind :: proc(r: ^Action_List_Row) {
	if r.item != nil && r.widget.rows[r.item] == r do delete_key(&r.widget.rows, r.item)
	r.item = nil
	base.store_clear(&r.store)
	if r.action_bar != nil do base_ui.action_bar_destroy(r.action_bar)
	if r.toggle != nil do base_ui.switch_destroy(r.toggle)
	if r.link != nil do link_destroy(r.link)
	if r.markdown != nil do rendered_markdown_destroy(r.markdown)
	if r.remove_action != nil do base.set_timeout(0, r.remove_action, proc(data: rawptr) {base.action_destroy((^base.Action)(data))})
	r.action_bar, r.toggle, r.link, r.markdown, r.remove_action = nil, nil, nil, nil, nil
}

@(private)
strip_newlines :: proc(s: string) -> string { // temp
	out, _ := strings.replace_all(s, "\r\n", " ", context.temp_allocator)
	out, _ = strings.replace_all(out, "\r", " ", context.temp_allocator)
	out, _ = strings.replace_all(out, "\n", " ", context.temp_allocator)
	return out
}

@(private)
action_list_open_link :: proc(w: ^Action_List_Widget, uri: string, item: ^Action_List_Item) {
	if w.options.link_handler != nil {
		w.options.link_handler(w.options.data, uri, item)
	} else if opener := w.services.opener; opener != nil {
		base.promise_release(platform.opener_service_open(opener, uri, {allow_commands = true}))
	}
}

@(private = "file")
render_action :: proc(data, element: rawptr, index: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {
	w, r, item := (^Action_List_Widget)(data), (^Action_List_Row)(template_data), (^Action_List_Item)(element)
	unbind(r)
	r.item = item
	w.rows[item] = r
	group, _ := item.group.?
	expanded := item.section not_in w.collapsed
	if item.is_section_toggle && item.section != "" do group.icon = base.CODICON_CHEVRON_DOWN if expanded else base.CODICON_CHEVRON_RIGHT

	if len(item.icon_classes) > 0 {
		dom.set_class_name(r.icon, strings.concatenate({"icon ", strings.join(item.icon_classes, " ", context.temp_allocator)}, context.temp_allocator))
		dom.style_remove(r.icon, .Color)
	} else if icon, ok := group.icon.?; ok {
		dom.set_class_name(r.icon, base.theme_icon_as_class_name(icon, context.temp_allocator))
		color, has_color := icon.color.?
		set_style(r.icon, .Color, platform.as_css_variable(color.id, context.temp_allocator) if has_color else "")
	} else {
		dom.set_class_name(r.icon, base.theme_icon_as_class_name(base.CODICON_LIGHT_BULB, context.temp_allocator))
		dom.style_set(r.icon, .Color, "var(--vscode-editorLightBulb-foreground)")
	}

	standalone, has_standalone := item.standalone_toggle.?
	inline_toggle, has_inline := item.inline_toggle.?
	if item.item == nil && !has_standalone || item.label == "" do return

	show(r.icon, !item.hide_icon)
	label_icon, has_label_icon := item.label_icon.?
	dom.set_class_name(r.label_icon, "action-list-label-icon")
	if has_label_icon do dom.add_class(r.label_icon, base.theme_icon_as_class_name(label_icon, context.temp_allocator))
	show(r.label_icon, has_label_icon)

	if item.is_section_toggle do dom.set_attribute(r.container, "aria-expanded", "true" if expanded else "false")
	else do dom.remove_attribute(r.container, "aria-expanded")

	// Rows are reused.
	if r.class_names != "" do dom.remove_class(r.container, r.class_names)
	assign(&r.class_names, strings.trim_space(item.class_name))
	dom.toggle_class(r.container, "action-list-custom", r.class_names != "")
	add_class(r.container, r.class_names)

	dom.set_text_utf8(r.text, strip_newlines(item.label))
	dom.insert_before(r.container, r.badge, r.text if item.badge_before_label else r.text.next if r.text.next != r.badge else r.badge.next)
	dom.set_text_utf8(r.badge, item.badge)
	show(r.badge, item.badge != "")
	render_additional_badges(w, item.additional_badges, r.additional_badges, &r.store)

	dom.clear_children(r.description)
	if keys := resolved_keybinding_label(item.keybinding); item.keybinding != nil {
		dom.set_text_utf8(r.description, keys)
		dom.style_set(r.description, .Letter_Spacing, "0.5px")
	} else {
		switch text in item.description {
		case string: dom.set_text_utf8(r.description, strip_newlines(text))
		case base.Markdown_String:
			r.markdown = render_markdown(w.services, r.container.doc, text, {link_handler = {r, open_row_link}})
			dom.append_child(r.description, r.markdown.view.element)
		}
	}
	plain, is_plain := item.description.(string)
	dom.style_set(r.description, .Display, "inline" if item.keybinding != nil || item.description != nil && !(is_plain && plain == "") else "none")

	// At the right, apart from the description
	title := w.group_titles[index]
	dom.set_text_utf8(r.group_title, title)
	show(r.group_title, title != "")

	link, has_link := item.detail_link.?
	has_link &&= item.detail != ""
	dom.set_text_utf8(r.detail, strip_newlines(item.detail))
	show(r.detail, item.detail != "")
	if has_link {
		r.link = link_create(w.services, r.detail, {label = link.label, href = link.uri, tab_index = -1}, {data = r, opener = proc(data: rawptr, href: string) {
			r := (^Action_List_Row)(data)
			if r.item != nil do action_list_open_link(r.widget, href, r.item)
		}})
		// Before the text, so that it floats to the end of the last visible line.
		dom.prepend_child(r.detail, r.link.el)
	}
	dom.toggle_class(r.container, "has-detail", item.detail != "")
	dom.toggle_class(r.detail, "has-link", has_link)

	dom.clear_children(r.toggle_container)
	dom.toggle_class(r.container, "has-inline-toggle", has_inline)
	dom.toggle_class(r.container, "has-standalone-toggle", has_standalone)
	show(r.toggle_container, has_inline || has_standalone)
	hover, has_hover := item.hover.?
	if has_inline || has_standalone {
		toggle := standalone if has_standalone else inline_toggle
		label: ^dom.Element
		if !has_standalone {
			label = base_ui.append_emmet(r.toggle_container, "span.action-list-item-inline-toggle-label")
			dom.set_text_utf8(label, strip_newlines(toggle.label))
		}
		if toggle.show_info_icon {
			target := r.text if has_standalone else label
			text := utf8(dom.text_content(target, context.temp_allocator))
			dom.clear_children(target)
			dom.set_text_utf8(base_ui.append_emmet(target, "span.action-list-item-toggle-label-text"), text)
			info := base_ui.append_emmet(target, "span.action-list-item-toggle-info", {"aria-hidden", "true"})
			dom.add_class(info, base.theme_icon_as_class_name(base.CODICON_INFO, context.temp_allocator))
		}
		r.toggle = base_ui.switch_create(r.container.doc, {
			// The title may say why a switch is unavailable, so it names the switch for a screen reader too.
			aria_label = toggle.title if toggle.title != "" else toggle.label,
			// The hover of the row already explains a standalone switch.
			no_hover = has_standalone && has_hover && hover.content != nil,
			checked = toggle.checked,
			disabled = toggle.disabled,
		})
		dom.append_child(r.toggle_container, r.toggle.dom_node)
		base.subscribe(&r.toggle.on_change, r, proc(data: rawptr, checked: bool) {
			r := (^Action_List_Row)(data)
			if r.item != nil do action_list_toggle_changed(r.item, checked)
		})
	}

	dom.toggle_class(r.container, "option-disabled", item.disabled)
	dom.toggle_class(r.container, "option-focusable-disabled", item.disabled && item.focusable_when_disabled)
	set_attr(r.container, "aria-disabled", "true" if item.disabled || has_standalone && standalone.disabled else "")
	accept, preview := resolved_keybinding_label_of(w, ACCEPT_SELECTED_ACTION_COMMAND), resolved_keybinding_label_of(w, PREVIEW_SELECTED_ACTION_COMMAND)
	tooltip := ""
	switch {
	case has_hover: // the panel shows instead
	case item.tooltip != "": tooltip = item.tooltip
	case item.disabled: tooltip = item.label
	case has_standalone || w.options.hide_default_keybinding_tooltip:
	case accept != "" && preview != "":
		if w.supports_preview && (item.can_preview.? or_else false) do tooltip = fmt.tprintf("%s to Apply, %s to Preview", accept, preview)
		else do tooltip = fmt.tprintf("%s to Apply", accept)
	}
	dom.set_attribute(r.container, "title", tooltip)

	render_toolbar(r)
	render_indicator(r)

	// Keyboard and screen reader access remain when there is no chevron.
	switch {
	case action_item_has_panel(item):
		dom.set_attribute(r.container, "aria-haspopup", "dialog" if hover.expandable else "menu")
		dom.set_attribute(r.container, "aria-expanded", "false")
	case item.opens_dialog: dom.set_attribute(r.container, "aria-haspopup", "dialog")
	case: dom.remove_attribute(r.container, "aria-haspopup")
	}
}

@(private = "file")
open_row_link :: proc(data: rawptr, link: string, _: ^dom.Event) {
	r := (^Action_List_Row)(data)
	if r.item != nil do action_list_open_link(r.widget, link, r.item)
}

@(private = "file")
resolved_keybinding_label_of :: proc(w: ^Action_List_Widget, command_id: string) -> string { // temp
	k := lookup_keybinding(w.services, command_id)
	return resolved_keybinding_label(k^) if k != nil else ""
}

@(private)
action_list_toggle_changed :: proc(item: ^Action_List_Item, checked: bool) {
	toggle, standalone := item.standalone_toggle.?
	if !standalone do toggle, _ = item.inline_toggle.?
	if toggle.on_change != nil do toggle.on_change(toggle.data, checked)
}

@(private = "file")
render_toolbar :: proc(r: ^Action_List_Row) {
	w, item := r.widget, r.item
	dom.clear_children(r.toolbar)
	actions := make([dynamic]^base.Action, context.temp_allocator)
	append(&actions, ..item.toolbar_actions)
	if item.on_remove != nil {
		r.remove_action = base.to_action({
			id = "actionList.remove",
			label = "Remove",
			class = base.theme_icon_as_class_name(base.CODICON_CLOSE_SMALL, context.temp_allocator),
			data = r,
			callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
				r := (^Action_List_Row)(data)
				if r.item != nil do action_list_run_remove(r.widget, r.item)
				return nil
			},
		})
		append(&actions, r.remove_action)
	}
	dom.toggle_class(r.container, "has-toolbar", len(actions) > 0)
	if len(actions) == 0 do return
	options := base_ui.Action_Bar_Options{}
	if len(item.toolbar_dialog_action_ids) > 0 do options.action_view_item_provider = {r, proc(data: rawptr, action: ^base.Action, options: base_ui.Action_View_Item_Options) -> ^base_ui.Base_Action_View_Item {
		r := (^Action_List_Row)(data)
		if r.item == nil do return nil
		for id in r.item.toolbar_dialog_action_ids do if id == action.id {
			view_item := base_ui.action_view_item_create(nil, action, options)
			view_item.render = proc(item: ^base_ui.Base_Action_View_Item, container: ^dom.Element) {
				base_ui.action_view_item_render(item, container)
				dom.set_attribute(container_of(item, base_ui.Action_View_Item, "base_item").label, "aria-haspopup", "dialog")
			}
			return &view_item.base_item
		}
		return nil
	}}
	r.action_bar = base_ui.action_bar_create(r.toolbar, options)
	base_ui.action_bar_push(r.action_bar, actions[:], {icon = !item.toolbar_labels, label = item.toolbar_labels})
	action_list_update_toolbar_focusability(w)
}

@(private = "file")
render_indicator :: proc(r: ^Action_List_Row) {
	w, item := r.widget, r.item
	dom.remove_attribute(r.indicator, "title")
	dom.set_class_name(r.indicator, "action-list-submenu-indicator")
	dom.style_remove(r.indicator, .Visibility)
	if action_item_has_submenu_indicator(item) {
		button, is_button := item.submenu_button.?
		dom.add_class(r.indicator, "has-submenu")
		dom.add_class(r.indicator, base.theme_icon_as_class_name(button.icon if is_button else base.CODICON_CHEVRON_RIGHT, context.temp_allocator))
		show(r.indicator, true)
		if is_button {
			dom.add_class(r.indicator, "submenu-button")
			// An empty title keeps the tooltip of the row away.
			dom.set_attribute(r.indicator, "title", "")
			if hovers := platform.services_get(w.services, Hover_Service); hovers != nil {
				base.store_add(&r.store, hover_service_setup_delayed_hover(hovers, r.indicator, {options = {content = button.label, style = .Pointer}}))
			}
		}
	} else if action_list_reserves_submenu_space(w) {
		show(r.indicator, true)
		dom.style_set(r.indicator, .Visibility, "hidden")
	} else {
		show(r.indicator, false)
	}
}

// #endregion

// #region Accessible names

@(private)
Action_List_Toggle_Label :: struct {
	using label: base.Value_With_Change_Event(string), // owned
	widget:      ^Action_List_Widget,
	item:        ^Action_List_Item,
	changes:     base.Disposable,
}

@(private)
action_list_toggle_label_destroy :: proc(l: ^Action_List_Toggle_Label) {
	base.dispose(&l.changes)
	drop(l.value)
	base.emitter_destroy(&l.on_did_change)
	free(l, heap())
}

@(private)
action_list_aria_label :: proc(w: ^Action_List_Widget, item: ^Action_List_Item) -> base_ui.List_Aria_Label { // temp
	if item.kind != .Action do return nil
	if toggle, ok := item.standalone_toggle.?; ok {
		if toggle.checked_events == nil do return standalone_label(item, toggle.checked)
		l := w.toggle_labels[item]
		if l == nil {
			l = make_new(Action_List_Toggle_Label)
			l.widget, l.item = w, item
			l.value = clone(standalone_label(item, toggle.checked_events.value))
			l.changes = base.subscribe(&toggle.checked_events.on_did_change, l, proc(data: rawptr, _: struct{}) {
				l := (^Action_List_Toggle_Label)(data)
				assign(&l.value, standalone_label(l.item, l.item.standalone_toggle.?.checked_events.value))
				base.fire(&l.on_did_change, struct{}{})
			})
			w.toggle_labels[item] = l
		}
		return &l.label
	}

	parts := make([dynamic]string, context.temp_allocator)
	label, badge := strip_newlines(item.label), strip_newlines(item.badge)
	if item.badge != "" && item.badge_before_label do append(&parts, badge, label)
	else if item.badge != "" do append(&parts, label, badge)
	else do append(&parts, label)
	for b in item.additional_badges do append(&parts, strip_newlines(b.label))
	if item.detail != "" do append(&parts, strip_newlines(item.detail))
	description := ""
	switch text in item.description {
	case string: description = text
	case base.Markdown_String: description = text.value
	}
	if item.aria_description != "" {
		append(&parts, strip_newlines(item.aria_description))
	} else if description != "" {
		append(&parts, strip_newlines(description))
	} else if hover, ok := item.hover.?; ok {
		text := ""
		switch content in hover.content {
		case string: text = content
		case base.Markdown_String: text = content.value
		case ^dom.Element: text = utf8(dom.text_content(content, context.temp_allocator))
		case Action_List_Hover_Factory:
		}
		if text = strip_newlines(text); text != "" && text != strip_newlines(item.detail) do append(&parts, text)
	}
	if group, ok := item.group.?; ok && group.title != "" do append(&parts, group.title)
	if toggle, ok := item.inline_toggle.?; ok do append(&parts, fmt.tprintf("%s, %s", toggle.label, "on" if toggle.checked else "off"))
	return with_submenu_hint(item, strings.join(parts[:], ", ", context.temp_allocator))
}

@(private = "file")
with_submenu_hint :: proc(item: ^Action_List_Item, label: string) -> string {
	return fmt.tprintf("%s, use right arrow to access options", label) if len(item.submenu_actions) > 0 else label
}

@(private = "file")
standalone_label :: proc(item: ^Action_List_Item, checked: bool) -> string { // temp
	toggle := item.standalone_toggle.? or_else {}
	name := strip_newlines(toggle.label)
	if item.badge != "" {
		badge := strip_newlines(item.badge)
		name = fmt.tprintf("%s, %s", badge, name) if item.badge_before_label else fmt.tprintf("%s, %s", name, badge)
	}
	label := fmt.tprintf("%s, %s", name, "on" if checked else "off")
	if toggle.disabled && toggle.title != "" do label = fmt.tprintf("%s, %s", label, strip_newlines(toggle.title))
	if item.aria_description != "" do label = fmt.tprintf("%s, %s", label, strip_newlines(item.aria_description))
	return with_submenu_hint(item, label)
}

// #endregion
