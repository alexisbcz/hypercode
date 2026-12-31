// Ported from vscode/src/vs/base/browser/ui/dropdown/dropdownActionViewItem.ts (MIT)
package base_ui

import "core:strings"
import "hc:base"
import "hc:dom"

// Strings are copied. The callbacks get `data` and are optional.
Dropdown_Menu_Action_View_Item_Options :: struct {
	using item:                Action_View_Item_Options,
	action_view_item_provider: Action_View_Item_Provider,
	data:                      rawptr,
	keybinding_provider:       proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding,
	action_runner:             ^base.Action_Runner,
	class_names:               string, // separated by spaces
	menu_class_name:           string,
	close_animation:           Maybe(Context_View_Close_Animation),
	get_anchor:                proc(data: rawptr) -> ^dom.Element,
	anchor_alignment_provider: proc(data: rawptr) -> base.Anchor_Alignment,
	menu_as_child:             bool,
	menu_as_popover:           Host_As_Popover,
}

// An item that opens a menu. A subclass may replace render_label and set_aria_label_attributes before the item is rendered.
Dropdown_Menu_Action_View_Item :: struct {
	using base_item:             Base_Action_View_Item, // first field
	menu_actions:                Actions_Or_Provider, // borrowed
	context_menu_provider:       Context_Menu_Provider,
	dropdown_options:            Dropdown_Menu_Action_View_Item_Options,
	dropdown_menu:               ^Dropdown_Menu, // nil until rendered
	action_item:                 ^dom.Element, // retained
	label_hover:                 Managed_Hover,
	on_did_change_visibility:    base.Emitter(bool),
	render_label:                proc(item: ^Dropdown_Menu_Action_View_Item, element: ^dom.Element) -> base.Disposable,
	set_aria_label_attributes:   proc(item: ^Dropdown_Menu_Action_View_Item, element: ^dom.Element),
}

// Free with item->destroy().
dropdown_menu_action_view_item_create :: proc(
	action: ^base.Action,
	menu_actions: Actions_Or_Provider,
	context_menu_provider: Context_Menu_Provider,
	options := Dropdown_Menu_Action_View_Item_Options{},
) -> ^Dropdown_Menu_Action_View_Item {
	item := w_new(Dropdown_Menu_Action_View_Item)
	dropdown_menu_action_view_item_init(item, action, menu_actions, context_menu_provider, options)
	return item
}

dropdown_menu_action_view_item_init :: proc(
	item: ^Dropdown_Menu_Action_View_Item,
	action: ^base.Action,
	menu_actions: Actions_Or_Provider,
	context_menu_provider: Context_Menu_Provider,
	options := Dropdown_Menu_Action_View_Item_Options{},
) {
	context.allocator = ui_heap()
	base_action_view_item_init(item, nil, action, options.item)
	item.as_dropdown = item
	item.options.keybinding = "" // not used by this item
	item.menu_actions = menu_actions
	item.context_menu_provider = context_menu_provider
	item.dropdown_options = options
	item.dropdown_options.class_names = w_clone(options.class_names)
	item.dropdown_options.menu_class_name = w_clone(options.menu_class_name)
	if options.action_runner != nil do item.action_runner = options.action_runner

	item.render_label = dropdown_item_render_label
	item.set_aria_label_attributes = proc(item: ^Dropdown_Menu_Action_View_Item, element: ^dom.Element) {
		dom.set_attribute(element, "role", "button")
		dom.set_attribute(element, "aria-haspopup", "true")
		dom.set_attribute(element, "aria-expanded", "false")
		dom.set_attribute(element, "aria-label", item.action.label)
	}

	item.class.render = dropdown_item_render
	item.class.get_tooltip = proc(b: ^Base_Action_View_Item) -> string {
		return b.action.tooltip if b.action.tooltip != "" else b.action.label
	}
	item.class.set_action_context = proc(b: ^Base_Action_View_Item, ctx: rawptr) {
		self := (^Dropdown_Menu_Action_View_Item)(b)
		self.ctx = ctx
		if self.dropdown_menu == nil do return
		o := self.dropdown_menu.menu_options.? or_else {}
		o.ctx = ctx
		self.dropdown_menu.menu_options = o
	}
	item.class.update_enabled = proc(b: ^Base_Action_View_Item) {
		self := (^Dropdown_Menu_Action_View_Item)(b)
		disabled := !self.action.enabled
		if self.action_item != nil do dom.toggle_class(self.action_item, "disabled", disabled)
		if self.element != nil {
			dom.toggle_class(self.element, "disabled", disabled)
			dom.set_attribute(self.element, "aria-disabled", "true" if disabled else "false")
		}
	}
	item.class.destroy = proc(b: ^Base_Action_View_Item) {
		dropdown_menu_action_view_item_deinit((^Dropdown_Menu_Action_View_Item)(b))
		w_free_later(b)
	}
}

// For the destroy procedure of a subclass.
dropdown_menu_action_view_item_deinit :: proc(item: ^Dropdown_Menu_Action_View_Item) {
	managed_hover_dispose(&item.label_hover)
	base_action_view_item_deinit(item)
	base.emitter_destroy(&item.on_did_change_visibility)
	if item.dropdown_menu != nil do dropdown_menu_destroy(item.dropdown_menu)
	item.dropdown_menu = nil
	if item.action_item != nil do dom.node_release(item.action_item)
	item.action_item = nil
	w_delete(item.dropdown_options.class_names)
	w_delete(item.dropdown_options.menu_class_name)
	item.dropdown_options.class_names, item.dropdown_options.menu_class_name = "", ""
}

@(private = "file")
dropdown_item_render :: proc(b: ^Base_Action_View_Item, container: ^dom.Element) {
	item := (^Dropdown_Menu_Action_View_Item)(b)
	context.allocator = ui_heap()
	item.action_item = dom.node_retain(container)
	o := &item.dropdown_options

	item.dropdown_menu = dropdown_menu_create(container, {
		data = item,
		label_renderer = proc(data: rawptr, el: ^dom.Element) -> base.Disposable {
			self := (^Dropdown_Menu_Action_View_Item)(data)
			self.element = dom.node_retain(append_emmet(el, "a.action-label"))
			self->set_aria_label_attributes(self.element)
			return self->render_label(self.element)
		},
		is_enabled = proc(data: rawptr) -> bool {return (^Dropdown_Menu_Action_View_Item)(data).action.enabled},
		context_menu_provider = item.context_menu_provider,
		actions = item.menu_actions,
		menu_class_name = o.menu_class_name,
		close_animation = o.close_animation,
		get_anchor = proc(data: rawptr) -> ^dom.Element {
			options := &(^Dropdown_Menu_Action_View_Item)(data).dropdown_options
			return options.get_anchor(options.data) if options.get_anchor != nil else nil
		},
		get_anchor_alignment = proc(data: rawptr) -> base.Anchor_Alignment {
			options := &(^Dropdown_Menu_Action_View_Item)(data).dropdown_options
			return options.anchor_alignment_provider(options.data) if options.anchor_alignment_provider != nil else .Left
		},
		menu_as_child = o.menu_as_child,
		menu_as_popover = o.menu_as_popover,
	})
	base.subscribe(&item.dropdown_menu.on_did_change_visibility, item, proc(data: rawptr, visible: bool) {
		self := (^Dropdown_Menu_Action_View_Item)(data)
		if self.element != nil do dom.set_attribute(self.element, "aria-expanded", "true" if visible else "false")
		base.fire(&self.on_did_change_visibility, visible)
	})
	item.dropdown_menu.menu_options = Menu_Options {
		action_view_item_provider = o.action_view_item_provider,
		action_runner             = base_action_view_item_get_action_runner(item),
		data                      = o.data,
		get_key_binding           = o.keybinding_provider,
		ctx                       = item.ctx,
	}

	item->update_tooltip()
	item->update_enabled()
}

@(private = "file")
dropdown_item_render_label :: proc(item: ^Dropdown_Menu_Action_View_Item, element: ^dom.Element) -> base.Disposable {
	has_icon := false
	for name in strings.fields(item.dropdown_options.class_names, context.temp_allocator) {
		dom.add_class(element, name)
		has_icon ||= name == "icon"
	}
	// todo@aeschli: remove codicon, should come through `this.options.classNames`
	if !has_icon do dom.add_class(element, "codicon")

	if item.action.label != "" {
		delegate := item.options.hover_delegate
		if delegate == nil do delegate = get_default_hover_delegate(.Mouse)
		item.label_hover = w_setup_managed_hover(delegate, element, item.action.label)
	}
	return {}
}

dropdown_menu_action_view_item_show :: proc(item: ^Dropdown_Menu_Action_View_Item) {
	if item.dropdown_menu != nil do dropdown_menu_show(item.dropdown_menu)
}

// ---------------------------------------------------------------------------------------------------------------------

Action_With_Dropdown_Options :: struct {
	using item:             Action_View_Item_Options,
	menu_actions:           Actions_Or_Provider, // borrowed
	menu_action_class_names: string, // separated by spaces; copied
	// Runs the actions of the menu, instead of a runner of the menu's own.
	menu_action_runner:     ^base.Action_Runner,
	data:                   rawptr,
	keybinding_provider:    proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding,
	// Gives a split button with filled labels the geometry of the split buttons of the Extensions editor header.
	filled_split_button:    bool,
}

// An action with a menu of more actions next to it.
Action_With_Dropdown_Action_View_Item :: struct {
	using label_item:      Action_View_Item, // first field
	split_options:         Action_With_Dropdown_Options,
	context_menu_provider: Context_Menu_Provider,
	dropdown:              ^Dropdown_Menu_Action_View_Item, // nil until rendered
	dropdown_action:       ^base.Action,
}

// Free with item->destroy().
action_with_dropdown_action_view_item_create :: proc(
	ctx: rawptr,
	action: ^base.Action,
	options: Action_With_Dropdown_Options,
	context_menu_provider: Context_Menu_Provider,
) -> ^Action_With_Dropdown_Action_View_Item {
	item := w_new(Action_With_Dropdown_Action_View_Item)
	action_with_dropdown_action_view_item_init(item, ctx, action, options, context_menu_provider)
	return item
}

action_with_dropdown_action_view_item_init :: proc(
	item: ^Action_With_Dropdown_Action_View_Item,
	ctx: rawptr,
	action: ^base.Action,
	options: Action_With_Dropdown_Options,
	context_menu_provider: Context_Menu_Provider,
) {
	action_view_item_init(item, ctx, action, options.item)
	item.split_options = options
	item.split_options.menu_action_class_names = w_clone(options.menu_action_class_names)
	item.context_menu_provider = context_menu_provider

	item.class.render = action_with_dropdown_render
	item.class.blur = proc(b: ^Base_Action_View_Item) {
		self := (^Action_With_Dropdown_Action_View_Item)(b)
		if self.label != nil do w_set_tab_index(self.label, -1)
		if self.dropdown != nil do self.dropdown->blur()
	}
	item.class.set_focusable = proc(b: ^Base_Action_View_Item, focusable: bool) {
		self := (^Action_With_Dropdown_Action_View_Item)(b)
		if self.label != nil do w_set_tab_index(self.label, 0 if focusable else -1)
		if self.dropdown != nil do self.dropdown->set_focusable(focusable)
	}
	item.class.update_enabled = proc(b: ^Base_Action_View_Item) {
		self := (^Action_With_Dropdown_Action_View_Item)(b)
		action_view_item_update_enabled(b)
		if self.dropdown_action != nil do base.action_set_enabled(self.dropdown_action, self.action.enabled)
	}
	item.class.destroy = proc(b: ^Base_Action_View_Item) {
		action_with_dropdown_action_view_item_deinit((^Action_With_Dropdown_Action_View_Item)(b))
		w_free_later(b)
	}
}

// For the destroy procedure of a subclass.
action_with_dropdown_action_view_item_deinit :: proc(item: ^Action_With_Dropdown_Action_View_Item) {
	if item.dropdown != nil do item.dropdown->destroy()
	item.dropdown = nil
	if item.dropdown_action != nil do base.action_destroy(item.dropdown_action)
	item.dropdown_action = nil
	action_view_item_deinit(item)
	w_delete(item.split_options.menu_action_class_names)
	item.split_options.menu_action_class_names = ""
}

@(private = "file")
action_with_dropdown_render :: proc(b: ^Base_Action_View_Item, container: ^dom.Element) {
	item := (^Action_With_Dropdown_Action_View_Item)(b)
	context.allocator = ui_heap()
	action_view_item_render(item, container)
	o := &item.split_options
	dom.add_class(item.element, "action-dropdown-item")
	dom.toggle_class(item.element, "filled-split-button", o.filled_split_button)

	separator := append_emmet(item.element, "div.action-dropdown-item-separator")
	append_emmet(separator, "div")
	prominent := false
	for name in strings.fields(o.menu_action_class_names, context.temp_allocator) do prominent ||= name == "prominent"
	dom.toggle_class(separator, "prominent", prominent)

	item.dropdown_action = base.action_create("dropdownAction", "More Actions...", enabled = item.action.enabled)
	icon := base.theme_icon_as_class_name(base.CODICON_DROP_DOWN_BUTTON, context.temp_allocator)
	item.dropdown = dropdown_menu_action_view_item_create(item.dropdown_action, o.menu_actions, item.context_menu_provider, {
		class_names = strings.join({"dropdown", icon, o.menu_action_class_names}, " ", context.temp_allocator),
		hover_delegate = item.options.hover_delegate,
		data = o.data,
		keybinding_provider = o.keybinding_provider,
		action_runner = o.menu_action_runner,
	})
	item.dropdown->render(item.element)

	base.store_add(&item.store, dom.add_listener(item.element, .Key_Down, item, proc(data: rawptr, e: ^dom.Event) {
		self := (^Action_With_Dropdown_Action_View_Item)(data)
		// If we don't have any actions then the dropdown is hidden so don't try to focus it #164050
		if len(resolve_actions(self.split_options.menu_actions)) == 0 do return
		event := standard_keyboard_event(e)
		if self.dropdown->is_focused() && w_key(&event, .Left_Arrow) {
			self.dropdown->blur()
			self->focus(false)
		} else if self->is_focused() && w_key(&event, .Right_Arrow) {
			self->blur()
			self.dropdown->focus(false)
		} else do return
		event_helper_stop(e, true)
	}))
}
