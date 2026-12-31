// Ported from vscode/src/vs/base/browser/ui/actionbar/actionViewItems.ts (MIT)
// Subclasses of upstream become structs that embed Base_Action_View_Item (or a struct that embeds it) as FIRST field with
// `using`, call the _init of their parent and then replace procedures in `item.class`. Procedures get the base pointer;
// casting it gives the outer struct.
package base_ui

import "core:fmt"
import "hc:base"
import "hc:dom"

// The overridable methods. base_action_view_item_init fills all of them; call them with item->render(container).
Action_View_Item_Class :: struct {
	render:                 proc(item: ^Base_Action_View_Item, container: ^dom.Element),
	set_action_context:     proc(item: ^Base_Action_View_Item, ctx: rawptr),
	set_action_runner:      proc(item: ^Base_Action_View_Item, runner: ^base.Action_Runner),
	is_enabled:             proc(item: ^Base_Action_View_Item) -> bool,
	focus:                  proc(item: ^Base_Action_View_Item, from_right: bool),
	blur:                   proc(item: ^Base_Action_View_Item),
	is_focused:             proc(item: ^Base_Action_View_Item) -> bool,
	set_focusable:          proc(item: ^Base_Action_View_Item, focusable: bool),
	show_hover:             proc(item: ^Base_Action_View_Item), // nil: no such method
	traps_arrow_navigation: proc(item: ^Base_Action_View_Item) -> bool,
	on_click:               proc(item: ^Base_Action_View_Item, e: ^dom.Event, preserve_focus: bool),
	get_action_to_run:      proc(item: ^Base_Action_View_Item, alt_key, shift_key: bool) -> ^base.Action,
	update_enabled:         proc(item: ^Base_Action_View_Item),
	update_label:           proc(item: ^Base_Action_View_Item),
	update_class:           proc(item: ^Base_Action_View_Item),
	update_checked:         proc(item: ^Base_Action_View_Item),
	update_tooltip:         proc(item: ^Base_Action_View_Item),
	update_aria_label:      proc(item: ^Base_Action_View_Item),
	get_class:              proc(item: ^Base_Action_View_Item) -> string, // borrowed
	get_tooltip:            proc(item: ^Base_Action_View_Item) -> string, // borrowed or in temp memory; "" = none
	get_hover_contents:     proc(item: ^Base_Action_View_Item) -> Managed_Hover_Content, // nil = none
	get_hover_options:      proc(item: ^Base_Action_View_Item) -> Managed_Hover_Options,
	destroy:                proc(item: ^Base_Action_View_Item), // ends the item and frees the outer struct
}

// IBaseActionViewItemOptions and IActionViewItemOptions.
Action_View_Item_Options :: struct {
	draggable:                          bool,
	is_menu:                            bool,
	is_tab_list:                        bool,
	use_event_as_context:               bool,
	hover_delegate:                     ^Hover_Delegate, // default: get_default_hover_delegate(.Element)
	icon:                               bool,
	label:                              Maybe(bool), // default: true
	keybinding:                         string, // copied by Action_View_Item
	keybinding_not_rendered_with_label: bool,
	toggle_styles:                      Maybe(Toggle_Styles),
}

// Passed to the action when the item has no context (nil). Valid during the call only.
Action_Event_Context :: struct {
	preserve_focus: bool,
	event:          ^dom.Event, // set with use_event_as_context
}

// BaseActionViewItem; also plays the part of the interface IActionViewItem.
Base_Action_View_Item :: struct {
	using class:       Action_View_Item_Class,
	element:           ^dom.Element, // the container it was rendered into; retained
	ctx:               rawptr,
	action:            ^base.Action, // borrowed, must outlive the item
	options:           Action_View_Item_Options,
	action_runner:     ^base.Action_Runner, // borrowed; nil until set or used
	own_action_runner: ^base.Action_Runner,
	custom_hover:      Managed_Hover,
	store:             base.Disposable_Store,
	as_dropdown:       ^Dropdown_Menu_Action_View_Item, // the item itself if it is one
}

// `ctx` nil means the item itself, until set_action_context.
base_action_view_item_init :: proc(item: ^Base_Action_View_Item, ctx: rawptr, action: ^base.Action, options := Action_View_Item_Options{}) {
	context.allocator = ui_heap()
	item.class = {
		render                 = base_action_view_item_render,
		set_action_context     = proc(item: ^Base_Action_View_Item, ctx: rawptr) {item.ctx = ctx},
		set_action_runner      = proc(item: ^Base_Action_View_Item, runner: ^base.Action_Runner) {item.action_runner = runner},
		is_enabled             = proc(item: ^Base_Action_View_Item) -> bool {return item.action.enabled},
		focus                  = base_action_view_item_focus,
		blur                   = base_action_view_item_blur,
		is_focused             = proc(item: ^Base_Action_View_Item) -> bool {return item.element != nil && dom.has_class(item.element, "focused")},
		set_focusable          = proc(item: ^Base_Action_View_Item, focusable: bool) {
			if item.element != nil do w_set_tab_index(item.element, 0 if focusable else -1)
		},
		traps_arrow_navigation = proc(item: ^Base_Action_View_Item) -> bool {return false},
		on_click               = base_action_view_item_on_click,
		get_action_to_run      = proc(item: ^Base_Action_View_Item, alt_key, shift_key: bool) -> ^base.Action {
			return base.get_action_for_alt_mode(item.action, alt_key, shift_key) if item.options.is_menu else item.action
		},
		update_enabled         = proc(item: ^Base_Action_View_Item) {},
		update_label           = proc(item: ^Base_Action_View_Item) {},
		update_class           = proc(item: ^Base_Action_View_Item) {},
		update_checked         = proc(item: ^Base_Action_View_Item) {},
		update_tooltip         = base_action_view_item_update_tooltip,
		update_aria_label      = proc(item: ^Base_Action_View_Item) {
			if item.element != nil do dom.set_attribute(item.element, "aria-label", item->get_tooltip())
		},
		get_class              = proc(item: ^Base_Action_View_Item) -> string {return item.action.class},
		get_tooltip            = proc(item: ^Base_Action_View_Item) -> string {return item.action.tooltip},
		get_hover_contents     = proc(item: ^Base_Action_View_Item) -> Managed_Hover_Content {
			tooltip := item->get_tooltip()
			return tooltip if tooltip != "" else nil
		},
		get_hover_options      = proc(item: ^Base_Action_View_Item) -> Managed_Hover_Options {return {}},
		destroy                = proc(item: ^Base_Action_View_Item) {
			base_action_view_item_deinit(item)
			w_free_later(item)
		},
	}
	item.ctx = ctx if ctx != nil else item
	item.action = action
	item.options = options
	base.store_add(&item.store, base.subscribe(&action.on_did_change, item, proc(data: rawptr, event: base.Action_Change_Event) {
		self := (^Base_Action_View_Item)(data)
		if self.element == nil do return // not rendered yet
		if event.enabled != nil do self->update_enabled()
		if event.checked_changed do self->update_checked()
		if event.class != nil do self->update_class()
		if event.label != nil {
			self->update_label()
			self->update_tooltip()
		}
		if event.tooltip != nil do self->update_tooltip()
	}))
}

// For the destroy procedure of a subclass: ends everything but does not free the struct (use w_free_later or free).
base_action_view_item_deinit :: proc(item: ^Base_Action_View_Item) {
	managed_hover_dispose(&item.custom_hover)
	base.store_destroy(&item.store)
	ui_release_node(&item.element)
	item.ctx = nil
	if runner := item.own_action_runner; runner != nil {
		item.own_action_runner = nil
		if item.action_runner == runner do item.action_runner = nil
		base.action_runner_destroy(runner)
		w_free_later(runner)
	}
}

base_action_view_item_get_action_runner :: proc(item: ^Base_Action_View_Item) -> ^base.Action_Runner {
	if item.action_runner == nil {
		if item.own_action_runner == nil do item.own_action_runner = w_new(base.Action_Runner)
		item.action_runner = item.own_action_runner
	}
	return item.action_runner
}

base_action_view_item_render :: proc(item: ^Base_Action_View_Item, container: ^dom.Element) {
	context.allocator = ui_heap()
	if item.element != container {
		ui_release_node(&item.element)
		item.element = dom.node_retain(container)
	}
	base.store_add(&item.store, gesture_add_target(container))
	if item.options.draggable do dom.set_attribute(container, "draggable", "true")

	base.store_add(&item.store, dom.add_custom_listener(container, GESTURE_TAP, item, proc(data: rawptr, e: ^dom.Event) {
		self := (^Base_Action_View_Item)(data)
		self->on_click(e, true) // Preserve focus on tap #125470
	}))
	base.store_add(&item.store, dom.add_listener(container, .Mouse_Down, item, proc(data: rawptr, e: ^dom.Event) {
		self := (^Base_Action_View_Item)(data)
		if !self.options.draggable do event_helper_stop(e, true) // would disable dragging
		if self.action.enabled && e.button == 0 do dom.add_class(self.element, "active")
	}))
	when base.IS_MACINTOSH {
		// macOS: allow to trigger the button when holding Ctrl+key and pressing the main mouse button. This is for scenarios
		// where some interaction forces the Ctrl+key to be pressed and hold but the user still wants to interact with the
		// actions (for example quick access in quick navigation mode).
		base.store_add(&item.store, dom.add_listener(container, .Contextmenu, item, proc(data: rawptr, e: ^dom.Event) {
			self := (^Base_Action_View_Item)(data)
			if e.button == 0 && e.ctrl_key do self->on_click(e, false)
		}))
	}
	base.store_add(&item.store, dom.add_listener(container, .Click, item, proc(data: rawptr, e: ^dom.Event) {
		self := (^Base_Action_View_Item)(data)
		event_helper_stop(e, true)
		// menus do not use the click event
		if !self.options.is_menu do self->on_click(e, false)
	}))
	base.store_add(&item.store, dom.add_listener(container, .Dblclick, item, proc(data: rawptr, e: ^dom.Event) {
		event_helper_stop(e, true)
	}))
	for type in ([?]dom.Event_Type{.Mouse_Up, .Mouse_Out}) {
		base.store_add(&item.store, dom.add_listener(container, type, item, proc(data: rawptr, e: ^dom.Event) {
			self := (^Base_Action_View_Item)(data)
			event_helper_stop(e)
			if self.element != nil do dom.remove_class(self.element, "active")
		}))
	}
}

// `e` may be nil.
base_action_view_item_on_click :: proc(item: ^Base_Action_View_Item, e: ^dom.Event, preserve_focus: bool) {
	alt, shift: bool
	if e != nil {
		event_helper_stop(e, true)
		alt, shift = e.alt_key, e.shift_key
	}
	event_context := Action_Event_Context{preserve_focus, e if item.options.use_event_as_context else nil}
	ctx := item.ctx if item.ctx != nil else rawptr(&event_context)
	base.action_runner_run(base_action_view_item_get_action_runner(item), item->get_action_to_run(alt, shift), ctx)
}

// Only set the tabindex on the element once it is about to get focused. That way this element won't be a tab stop when it is
// not needed #106441
base_action_view_item_focus :: proc(item: ^Base_Action_View_Item, from_right: bool) {
	if item.element == nil do return
	w_set_tab_index(item.element, 0)
	dom.focus(item.element)
	dom.add_class(item.element, "focused")
}

base_action_view_item_blur :: proc(item: ^Base_Action_View_Item) {
	if item.element == nil do return
	dom.blur(item.element)
	w_set_tab_index(item.element, -1)
	dom.remove_class(item.element, "focused")
}

base_action_view_item_update_tooltip :: proc(item: ^Base_Action_View_Item) {
	if item.element == nil do return
	content := item->get_hover_contents()
	text, is_text := content.(string)
	empty := content == nil || is_text && text == ""
	item->update_aria_label()

	if item.custom_hover.data == nil && item.custom_hover.update == nil {
		if empty do return
		delegate := item.options.hover_delegate
		if delegate == nil do delegate = get_default_hover_delegate(.Element)
		item.custom_hover = w_setup_managed_hover(delegate, item.element, content, item->get_hover_options())
	} else {
		managed_hover_update(item.custom_hover, "" if empty else content, item->get_hover_options())
	}
}

// Hides the item's hover if it shows, and cancels one that is about to show.
base_action_view_item_hide_hover :: proc(item: ^Base_Action_View_Item) {
	managed_hover_hide(item.custom_hover)
}

// ---------------------------------------------------------------------------------------------------------------------

// The usual item: an <a> with an icon and/or a label.
Action_View_Item :: struct {
	using base_item: Base_Action_View_Item,
	label:           ^dom.Element, // child of `element`
	css_class:       string, // owned
	keybinding:      string, // owned
}

// Free with item->destroy().
action_view_item_create :: proc(ctx: rawptr, action: ^base.Action, options := Action_View_Item_Options{}) -> ^Action_View_Item {
	item := w_new(Action_View_Item)
	action_view_item_init(item, ctx, action, options)
	return item
}

action_view_item_init :: proc(item: ^Action_View_Item, ctx: rawptr, action: ^base.Action, options := Action_View_Item_Options{}) {
	base_action_view_item_init(item, ctx, action, options)
	item.keybinding = w_clone(options.keybinding)
	item.options.keybinding = item.keybinding
	item.class.render = action_view_item_render
	// Only set the tabindex on the element once it is about to get focused #106441
	item.class.focus = proc(item: ^Base_Action_View_Item, from_right: bool) {
		label := (^Action_View_Item)(item).label
		if label == nil do return
		w_set_tab_index(label, 0)
		dom.focus(label)
	}
	item.class.is_focused = proc(item: ^Base_Action_View_Item) -> bool {
		label := (^Action_View_Item)(item).label
		return label != nil && dom.tab_index(label) == 0
	}
	item.class.blur = proc(item: ^Base_Action_View_Item) {
		if label := (^Action_View_Item)(item).label; label != nil do w_set_tab_index(label, -1)
	}
	item.class.set_focusable = proc(item: ^Base_Action_View_Item, focusable: bool) {
		if label := (^Action_View_Item)(item).label; label != nil do w_set_tab_index(label, 0 if focusable else -1)
	}
	item.class.update_label = action_view_item_update_label
	item.class.get_tooltip = action_view_item_get_tooltip
	item.class.update_class = action_view_item_update_class
	item.class.update_enabled = action_view_item_update_enabled
	item.class.update_aria_label = proc(item: ^Base_Action_View_Item) {
		if label := (^Action_View_Item)(item).label; label != nil do dom.set_attribute(label, "aria-label", item->get_tooltip())
	}
	item.class.update_checked = action_view_item_update_checked
	item.class.destroy = proc(item: ^Base_Action_View_Item) {
		action_view_item_deinit((^Action_View_Item)(item))
		w_free_later(item)
	}
}

// For the destroy procedure of a subclass.
action_view_item_deinit :: proc(item: ^Action_View_Item) {
	base_action_view_item_deinit(item)
	item.label = nil
	w_delete(item.css_class)
	w_delete(item.keybinding)
	item.css_class, item.keybinding, item.options.keybinding = "", "", ""
}

action_view_item_render :: proc(base_item: ^Base_Action_View_Item, container: ^dom.Element) {
	item := (^Action_View_Item)(base_item)
	base_action_view_item_render(item, container)

	item.label = append_emmet(item.element, "a.action-label")
	dom.set_attribute(item.label, "role", action_view_item_get_default_aria_role(item))
	if action_view_item_shows_label(item) && item.options.keybinding != "" && !item.options.keybinding_not_rendered_with_label {
		dom.set_text_utf8(append_emmet(item.element, "span.keybinding"), item.options.keybinding)
	}

	item->update_class()
	item->update_label()
	item->update_tooltip()
	item->update_enabled()
	item->update_checked()
}

@(private)
action_view_item_shows_label :: proc(item: ^Action_View_Item) -> bool {return item.options.label.? or_else true}

action_view_item_get_default_aria_role :: proc(item: ^Action_View_Item) -> string {
	switch {
	case item.action.id == base.SEPARATOR_ID: return "presentation" // A separator is a presentation item
	case item.options.is_menu: return "menuitem"
	case item.options.is_tab_list: return "tab"
	}
	return "button"
}

action_view_item_update_label :: proc(base_item: ^Base_Action_View_Item) {
	item := (^Action_View_Item)(base_item)
	// A separator's label is a menu header, which action bars do not render
	if action_view_item_shows_label(item) && item.label != nil && item.action.id != base.SEPARATOR_ID {
		dom.set_text_utf8(item.label, item.action.label)
	}
}

action_view_item_get_tooltip :: proc(item: ^Base_Action_View_Item) -> string {
	if item.action.id == base.SEPARATOR_ID do return ""
	if item.action.tooltip != "" do return item.action.tooltip
	if item.action.label != "" && item.options.keybinding != "" do return fmt.tprintf("%s (%s)", item.action.label, item.options.keybinding)
	return item.action.label
}

action_view_item_update_class :: proc(base_item: ^Base_Action_View_Item) {
	item := (^Action_View_Item)(base_item)
	if item.css_class != "" && item.label != nil do dom.remove_class(item.label, item.css_class)
	if item.action.id == base.SEPARATOR_ID && item.action.class != "" {
		if item.label != nil do dom.add_class(item.label, item.action.class)
	} else if item.options.icon {
		w_assign(&item.css_class, item->get_class())
		if item.label != nil {
			dom.add_class(item.label, "codicon")
			if item.css_class != "" do dom.add_class(item.label, item.css_class)
		}
		item->update_enabled()
	} else if item.label != nil {
		dom.remove_class(item.label, "codicon")
	}
}

action_view_item_update_enabled :: proc(base_item: ^Base_Action_View_Item) {
	item := (^Action_View_Item)(base_item)
	disabled := !item.action.enabled
	if item.label != nil {
		w_attr(item.label, "aria-disabled", "true" if disabled else "")
		dom.toggle_class(item.label, "disabled", disabled)
	}
	if item.element != nil do dom.toggle_class(item.element, "disabled", disabled)
}

action_view_item_update_checked :: proc(base_item: ^Base_Action_View_Item) {
	item := (^Action_View_Item)(base_item)
	if item.label == nil do return
	attribute := "aria-selected" if item.options.is_tab_list else "aria-pressed"
	if checked, ok := item.action.checked.?; ok {
		dom.toggle_class(item.label, "checked", checked)
		dom.set_attribute(item.label, attribute, "true" if checked else "false")
		if !item.options.is_tab_list do dom.set_attribute(item.label, "role", "button")
	} else {
		dom.remove_class(item.label, "checked")
		dom.remove_attribute(item.label, attribute)
		dom.set_attribute(item.label, "role", action_view_item_get_default_aria_role(item))
	}
}

// ---------------------------------------------------------------------------------------------------------------------

// A select box in an action bar. The action runs with the context of get_action_context.
Select_Action_View_Item :: struct {
	using base_item:    Base_Action_View_Item,
	select_box:         ^Select_Box,
	run_action:         proc(item: ^Select_Action_View_Item, option: string, index: int),
	// Default: the pointer to an Action_Select_Context, valid during the call only.
	get_action_context: proc(item: ^Select_Action_View_Item, option: ^Action_Select_Context) -> rawptr,
}

Action_Select_Context :: struct {
	option: string,
	index:  int,
}

// Free with item->destroy(). The options are copied.
select_action_view_item_create :: proc(
	doc: ^dom.Document,
	ctx: rawptr,
	action: ^base.Action,
	options: []Select_Option_Item,
	selected: int,
	context_view_provider: Context_View_Provider,
	styles: Select_Box_Styles,
	select_box_options := Select_Box_Options{},
) -> ^Select_Action_View_Item {
	item := w_new(Select_Action_View_Item)
	select_action_view_item_init(item, doc, ctx, action, options, selected, context_view_provider, styles, select_box_options)
	return item
}

select_action_view_item_init :: proc(
	item: ^Select_Action_View_Item,
	doc: ^dom.Document,
	ctx: rawptr,
	action: ^base.Action,
	options: []Select_Option_Item,
	selected: int,
	context_view_provider: Context_View_Provider,
	styles: Select_Box_Styles,
	select_box_options := Select_Box_Options{},
) {
	base_action_view_item_init(item, ctx, action)
	item.class.set_focusable = proc(item: ^Base_Action_View_Item, focusable: bool) {
		select_box_set_focusable((^Select_Action_View_Item)(item).select_box, focusable)
	}
	item.class.focus = proc(item: ^Base_Action_View_Item, from_right: bool) {
		if box := (^Select_Action_View_Item)(item).select_box; box != nil do select_box_focus(box)
	}
	item.class.blur = proc(item: ^Base_Action_View_Item) {
		if box := (^Select_Action_View_Item)(item).select_box; box != nil do select_box_blur(box)
	}
	item.class.render = proc(item: ^Base_Action_View_Item, container: ^dom.Element) {
		select_box_render((^Select_Action_View_Item)(item).select_box, container)
	}
	item.class.destroy = proc(item: ^Base_Action_View_Item) {
		select_action_view_item_deinit((^Select_Action_View_Item)(item))
		w_free_later(item)
	}
	item.run_action = select_action_view_item_run_action
	item.get_action_context = proc(item: ^Select_Action_View_Item, option: ^Action_Select_Context) -> rawptr {return option}

	item.select_box = select_box_create(doc, options, selected, context_view_provider, styles, select_box_options)
	select_box_set_focusable(item.select_box, false)
	base.store_add(&item.store, select_box_on_did_select(item.select_box, item, proc(data: rawptr, e: Select_Data) {
		self := (^Select_Action_View_Item)(data)
		self->run_action(e.selected, e.index)
	}))
}

select_action_view_item_deinit :: proc(item: ^Select_Action_View_Item) {
	base_action_view_item_deinit(item)
	if item.select_box != nil do select_box_destroy(item.select_box)
	item.select_box = nil
}

select_action_view_item_run_action :: proc(item: ^Select_Action_View_Item, option: string, index: int) {
	data := Action_Select_Context{option, index}
	base.action_runner_run(base_action_view_item_get_action_runner(item), item.action, item->get_action_context(&data))
}

select_action_view_item_set_options :: proc(item: ^Select_Action_View_Item, options: []Select_Option_Item, selected: Maybe(int) = nil) {
	select_box_set_options(item.select_box, options, selected)
}

select_action_view_item_select :: proc(item: ^Select_Action_View_Item, index: int) {
	select_box_select(item.select_box, index)
}
