// Ported from vscode/src/vs/base/browser/ui/menu/menu.ts (MIT)
package base_ui

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"
import "hc:dom"

Horizontal_Direction :: enum u8 {
	Right,
	Left,
}

Vertical_Direction :: enum u8 {
	Above,
	Below,
}

Menu_Direction :: struct {
	horizontal: Horizontal_Direction,
	vertical:   Vertical_Direction,
}

// Where to show the content of a Menu_Content_Action, and the most it may occupy when it does not fit whole.
Menu_Content_Layout :: struct {
	top, left:             f64,
	max_width, max_height: Maybe(f64),
}

// Places menu content that cannot fit beside its `row` on either side. Unlike a text submenu, which may overlap its parent, the
// content opens below or above the row so the row and its trigger stay visible. When neither fits whole, the content scrolls in
// the larger space, or in the whole window when that space cannot show at least half of it.
layout_menu_content_around :: proc(window, content: base.Layout_Size, row: base.Layout_Rect) -> Menu_Content_Layout {
	max_width: Maybe(f64)
	if content.width > window.width do max_width = window.width
	left := base.layout(window.width, max_width.? or_else content.width, {position = .Before, offset = row.left, size = row.width, mode = .Align}).position
	vertical := base.layout(window.height, content.height, {position = .Before, offset = row.top, size = row.height})
	if vertical.result != .Overlap do return {top = vertical.position, left = left, max_width = max_width}
	below := window.height - row.top - row.height
	above := row.top
	if max(below, above) < content.height / 2 do return {0, left, max_width, window.height}
	return {row.top + row.height, left, max_width, below} if below >= above else {0, left, max_width, above}
}

// Keeps open menu content that changed size at `position`, moving it only as far as it must to fit the window, so the part under
// the pointer stays under it. Content larger than the window scrolls in the whole window.
@(private = "file")
keep_menu_content_in_window :: proc(window, content: base.Layout_Size, position: Menu_Content_Layout) -> (r: Menu_Content_Layout) {
	if content.width > window.width do r.max_width = window.width
	if content.height > window.height do r.max_height = window.height
	r.top = max(0, min(position.top, window.height - (r.max_height.? or_else content.height)))
	r.left = max(0, min(position.left, window.width - (r.max_width.? or_else content.width)))
	return
}

// Whether a pointer that moved from `from` to `to` is heading for `target`: `to` lies in the triangle between `from` and the edge
// of `target` that faces it.
@(private = "file")
is_pointer_moving_toward :: proc(from, to: [2]f64, target: dom.Box) -> bool {
	left, top, right, bottom := target.x, target.y, target.x + target.w, target.y + target.h
	a, b: [2]f64
	switch {
	case left >= from.x: a, b = {left, top}, {left, bottom}
	case right <= from.x: a, b = {right, top}, {right, bottom}
	case top >= from.y: a, b = {left, top}, {right, top}
	case bottom <= from.y: a, b = {left, bottom}, {right, bottom}
	case: return false
	}
	side :: proc(to, p, q: [2]f64) -> f64 {return (q.x - p.x) * (to.y - p.y) - (q.y - p.y) * (to.x - p.x)}
	d1, d2, d3 := side(to, from, a), side(to, a, b), side(to, b, from)
	return !((d1 < 0 || d2 < 0 || d3 < 0) && (d1 > 0 || d2 > 0 || d3 > 0))
}

// Strings and the callbacks' data are borrowed until the menu is destroyed.
Menu_Options :: struct {
	ctx:                       rawptr, // for the actions; nil: they get an ^Action_Event_Context
	action_view_item_provider: Action_View_Item_Provider, // for context menu services; Menu itself makes its own items
	action_runner:             ^base.Action_Runner,
	data:                      rawptr, // for the callbacks
	get_key_binding:           proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding,
	// The title of the group an action belongs to, "" for none. The menu shows the title of a group's first action as a header
	// above the group, unless a separator with a label introduces it.
	get_group_title:           proc(data: rawptr, action: ^base.Action) -> string,
	aria_label:                string,
	enable_mnemonics:          bool,
	anchor_alignment:          base.Anchor_Alignment,
	expand_direction:          Maybe(Menu_Direction), // of submenus; default: right and below
	use_event_as_context:      bool,
	submenu_ids:               []string,
}

// CSS values; "" = none.
Menu_Styles :: struct {
	shadow_color:                       string,
	border_color:                       string,
	foreground_color:                   string,
	background_color:                   string,
	selection_foreground_color:         string,
	selection_background_color:         string,
	selection_border_color:             string,
	separator_color:                    string,
	scrollbar_shadow:                   string,
	scrollbar_slider_background:        string,
	scrollbar_slider_hover_background:  string,
	scrollbar_slider_active_background: string,
}

UNTHEMED_MENU_STYLES :: Menu_Styles{}

// What a Menu_Content_Action shows.
Menu_Content :: struct {
	data:                  rawptr,
	// `select_first`: opened by click or keyboard, so the first control should take focus. Pointer hover passes false, which
	// keeps the pointer flow and only moves focus into the content.
	focus:                 proc(data: rawptr, select_first: bool),
	layout:                proc(data: rawptr), // optional
	// Keeps the menu open while the window loses focus, for example while an operating system picker inserts text into the
	// content. Optional.
	retain_on_window_blur: proc(data: rawptr) -> bool,
	destroy:               proc(data: rawptr),
}

// Valid until the content is destroyed.
Menu_Content_Delegate :: struct {
	data:      rawptr,
	close:     proc(data: rawptr),
	close_all: proc(data: rawptr),
	layout:    proc(data: rawptr), // positions the content again after its size changed
}

// HTML menus host the content as a submenu; native menus use the ordinary label, or `native_label`, and `run`.
Menu_Content_Action :: struct {
	using action: base.Action, // first field; see menu_content_action_of
	content_data: rawptr,
	render:       proc(data: rawptr, container: ^dom.Element, delegate: Menu_Content_Delegate) -> Menu_Content,
	run:          proc(data: rawptr), // optional
	native_label: string, // owned; the label of a native menu, whose item opens the content on its own rather than as a submenu
}

// Free with menu_content_action_destroy.
menu_content_action_create :: proc(
	id, label: string,
	data: rawptr,
	render: proc(data: rawptr, container: ^dom.Element, delegate: Menu_Content_Delegate) -> Menu_Content,
	run: proc(data: rawptr) = nil,
	native_label := "",
) -> ^Menu_Content_Action {
	a := w_new(Menu_Content_Action)
	base.action_init(a, id, label, callback = menu_content_action_run)
	a.content_data, a.render, a.run = data, render, run
	a.native_label = w_clone(native_label)
	return a
}

menu_content_action_destroy :: proc(a: ^Menu_Content_Action) {
	base.action_deinit(a)
	w_delete(a.native_label)
	free(a, ui_heap())
}

@(private = "file")
menu_content_action_run :: proc(_: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
	a := (^Menu_Content_Action)(action)
	if a.run != nil do a.run(a.content_data)
	return nil
}

// `action instanceof MenuContentAction`: nil when it is another one.
menu_content_action_of :: proc(action: ^base.Action) -> ^Menu_Content_Action {
	return (^Menu_Content_Action)(action) if action != nil && action.callback == menu_content_action_run else nil
}

@(private)
Mnemonic_Entry :: struct {
	key:   string, // owned
	items: [dynamic]^Menu_Action_View_Item,
}

// The open submenu or content of a menu.
@(private)
Open_Submenu :: struct {
	owner:   ^Submenu_Action_View_Item, // nil: nothing is open
	menu:    ^Menu,
	content: Menu_Content, // when `menu` is nil
}

@(private)
Pending_Hover :: struct {
	target: ^dom.Node, // retained; nil = none
	x, y:   f64,
}

Menu :: struct {
	using bar:          Action_Bar, // first field
	menu_options:       Menu_Options, // aria_label and submenu_ids are owned
	menu_styles:        Menu_Styles,
	parent_menu:        ^Menu,
	mnemonics:          [dynamic]Mnemonic_Entry,
	scrollable_element: ^Scrollable_Element,
	menu_element:       ^dom.Element, // retained
	style_sheet:        ^dom.Sheet, // owned inside a shadow tree
	store:              base.Disposable_Store,
	submenu:            Open_Submenu,
	owned_actions:      [dynamic]^base.Action, // separators made for group titles
	travel_origin:      Maybe([2]f64),
	pending_hover:      Pending_Hover,
	replaying_hover:    bool,
	hover_intent:       base.Run_Once_Scheduler,
}

@(private = "file")
global_menu_sheet: ^dom.Sheet
@(private = "file")
header_id_pool: int

// Free with menu_destroy; from then on `actions` is no longer used. Listen to on_did_cancel and on_did_blur to know when to
// close it.
menu_create :: proc(container: ^dom.Element, actions: []^base.Action, options: Menu_Options, styles: Menu_Styles, parent_menu: ^Menu = nil) -> ^Menu {
	context.allocator = ui_heap()
	m := w_new(Menu)
	m.menu_options = options
	m.menu_options.aria_label = w_clone(options.aria_label)
	m.menu_options.submenu_ids = slice.clone(options.submenu_ids)
	m.menu_styles, m.parent_menu = styles, parent_menu

	dom.add_class(container, "monaco-menu-container")
	dom.set_attribute(container, "role", "presentation")
	m.menu_element = dom.node_retain(emmet(container.doc, "div.monaco-menu", {"role", "presentation"}))

	trigger_keys := []base.Key_Code{.Enter, .Space} when base.IS_MACINTOSH || base.IS_LINUX else []base.Key_Code{.Enter}
	action_bar_init(m, m.menu_element, {
		orientation = .Vertical,
		action_view_item_provider = {m, create_menu_view_item},
		ctx = options.ctx,
		action_runner = options.action_runner,
		aria_label = options.aria_label,
		aria_role = "menu",
		focus_only_enabled_items = true,
		trigger_keys = {trigger_keys, true},
	})
	m.update_focus = menu_update_focus
	w_set_tab_index(m.actions_list, 0)
	update_menu_style_sheet(m, container)
	gesture_add_target(m.menu_element)

	dom.add_listener(m.menu_element, .Key_Down, m, proc(data: rawptr, e: ^dom.Event) {
		self := (^Menu)(data)
		stop_hover_intent(self)
		if dom.closest(e.target, ".monaco-menu-content") != nil do return
		set_keyboard_navigation(self, true)
		// Stop tab navigation of menus
		event := standard_keyboard_event(e)
		if w_key(&event, .Tab) do dom.prevent_default(e)
	}, {capture = true})
	if options.enable_mnemonics do dom.add_listener(m.menu_element, .Key_Down, m, on_mnemonic_key)
	when base.IS_LINUX {
		dom.add_listener(m.menu_element, .Key_Down, m, proc(data: rawptr, e: ^dom.Event) {
			self := (^Menu)(data)
			event := standard_keyboard_event(e)
			if w_key(&event, .Home) || w_key(&event, .Page_Up) {
				self.focused_item = len(self.view_items) - 1
				action_bar_focus_next(self)
			} else if w_key(&event, .End) || w_key(&event, .Page_Down) {
				self.focused_item = 0
				action_bar_focus_previous(self)
			} else do return
			event_helper_stop(e, true)
		})
	}

	dom.add_listener(m.dom_node, .Mouse_Out, m, proc(data: rawptr, e: ^dom.Event) {
		self := (^Menu)(data)
		if !is_ancestor(e.related_target, self.dom_node) {
			self.travel_origin = nil
			stop_hover_intent(self)
		}
	}, {capture = true})
	dom.add_listener(m.dom_node, .Mouse_Out, m, proc(data: rawptr, e: ^dom.Event) {
		self := (^Menu)(data)
		if is_ancestor(e.related_target, self.dom_node) do return
		dom.stop_propagation(e)
		// A pointer leaving the window, as for an operating system emoji picker, leaves focus in open content
		content := open_content_element(self)
		if e.related_target == nil && content != nil && is_ancestor(dom.active_element(self.dom_node.doc), content) do return
		self.focused_item = -1
		action_bar_update_focus(self)
	})

	// Hover intent: while the pointer travels from a row toward its open content, the rows it crosses on the way do not take the
	// hover, so they neither focus nor close the content. A pause on a row hands it the hover. The triangle's apex stays where the
	// travel began, because single pointer steps are too coarse to aim with.
	base.run_once_scheduler_init(&m.hover_intent, m, replay_hover, 300)
	dom.add_listener(m.actions_list, .Mouse_Move, m, on_hover_intent, {capture = true})
	dom.add_listener(m.actions_list, .Mouse_Move, m, proc(data: rawptr, e: ^dom.Event) {
		self := (^Menu)(data)
		if e.movement_x == 0 && e.movement_y == 0 do return
		target := resolve_action_item(self, e.target)
		if target == nil do return
		set_keyboard_navigation(self, false)
		// Moving within the focused item is the common case; skip the item lookup for it
		if self.focused_item >= 0 && dom.child_at(self.actions_list, self.focused_item) == target do return
		focus_item_by_element(self, target)
	})
	dom.add_listener(m.actions_list, .Mouse_Down, m, proc(data: rawptr, e: ^dom.Event) {
		self := (^Menu)(data)
		if resolve_action_item(self, e.target) != nil do set_keyboard_navigation(self, false)
	}, {capture = true})

	// Support touch on actions list to focus items (needed for submenus)
	gesture_add_target(m.actions_list)
	dom.add_custom_listener(m.actions_list, GESTURE_TAP, m, proc(data: rawptr, e: ^dom.Event) {
		self := (^Menu)(data)
		if e.user == nil do return
		target := resolve_action_item(self, (^Gesture_Event)(e.user).initial_target)
		if target == nil do return
		set_keyboard_navigation(self, false)
		focus_item_by_element(self, target)
	})

	// Scroll logic
	m.scrollable_element = dom_scrollable_element_create(m.menu_element, {
		always_consume_mouse_wheel = true,
		horizontal = .Hidden,
		vertical = .Visible,
		vertical_scrollbar_size = 7,
		handle_mouse_wheel = true,
		use_shadows = true,
	})
	scroll_element := scrollable_element_get_dom_node(m.scrollable_element)
	dom.style_remove(scroll_element, .Position)
	dom.style_set(scroll_element, .Border_Radius, "var(--vscode-cornerRadius-large)")
	w_style(scroll_element, .Color, styles.foreground_color)
	w_style(scroll_element, .Background_Color, styles.background_color)

	// Support scroll on menu drag
	dom.add_custom_listener(m.menu_element, GESTURE_CHANGE, m, proc(data: rawptr, e: ^dom.Event) {
		self := (^Menu)(data)
		event_helper_stop(e, true)
		if e.user == nil do return
		top := scrollable_element_get_scroll_position(self.scrollable_element).scroll_top
		scrollable_element_set_scroll_position(self.scrollable_element, {scroll_top = top - (^Gesture_Event)(e.user).translation_y})
	})
	// Absorb clicks in menu dead space https://github.com/microsoft/vscode/issues/63575. We do this on the scroll element so the
	// scroll bar doesn't dismiss the menu either.
	base.store_add(&m.store, dom.add_listener(scroll_element, .Mouse_Up, m, proc(_: rawptr, e: ^dom.Event) {dom.prevent_default(e)}))

	dom.style_set_px(m.menu_element, .Max_Height, max(10, container.doc.height - dom.get_bounding_client_rect(container).y - 35))

	cleaned := clean_menu_actions(m, actions)
	action_bar_push(m, cleaned, {icon = true, label = true, is_menu = true})

	dom.append_child(container, scroll_element)
	dom_scrollable_element_scan_dom_node(m.scrollable_element)

	count := 0
	for item in m.view_items do if item.action.kind != .Separator do count += 1
	position := 0
	header_id := "" // Describe the items of a group by the group's header
	for item in m.view_items {
		if item.action.kind == .Separator {
			header_id = (^Menu_Separator_Action_View_Item)(item).header_id
			continue
		}
		position += 1
		if el := (^Menu_Action_View_Item)(item).item; el != nil {
			dom.set_attribute(el, "aria-posinset", fmt.tprint(position))
			dom.set_attribute(el, "aria-setsize", fmt.tprint(count))
			if header_id != "" do dom.set_attribute(el, "aria-describedby", header_id)
		}
	}

	base.store_add(&m.store, base.subscribe(&modifier_key_emitter_get_instance().on_change, m, proc(data: rawptr, _: Modifier_Key_Status) {
		self := (^Menu)(data)
		clear_mnemonics(self)
		for item in self.view_items do if item.action.kind != .Separator {
			menu_item := (^Menu_Action_View_Item)(item)
			update_alternative_action(menu_item)
			if self.menu_options.enable_mnemonics do register_mnemonic(self, menu_item)
		}
		dom_scrollable_element_scan_dom_node(self.scrollable_element)
	}))
	return m
}

menu_destroy :: proc(m: ^Menu) {
	base.store_destroy(&m.store)
	stop_hover_intent(m)
	base.run_once_scheduler_destroy(&m.hover_intent)
	clear_mnemonics(m)
	delete(m.mnemonics)
	m.mnemonics = nil
	action_bar_deinit(m)
	scrollable_element_destroy(m.scrollable_element)
	m.scrollable_element = nil
	ui_release_node(&m.menu_element)
	if m.style_sheet != nil do destroy_style_sheet(m.style_sheet)
	m.style_sheet = nil
	for a in m.owned_actions do base.action_destroy(a)
	delete(m.owned_actions)
	m.owned_actions = nil
	w_delete(m.menu_options.aria_label)
	delete(m.menu_options.submenu_ids, ui_heap())
	m.menu_options.aria_label, m.menu_options.submenu_ids = "", nil
	w_free_later(m)
}

@(private = "file")
set_keyboard_navigation :: proc(m: ^Menu, keyboard: bool) {
	dom.toggle_class(m.menu_element, "keyboard-navigation", keyboard)
	dom.toggle_class(m.menu_element, "mouse-navigation", !keyboard)
}

@(private = "file")
update_menu_style_sheet :: proc(m: ^Menu, container: ^dom.Element) {
	if is_in_shadow_dom(container) {
		m.style_sheet = create_style_sheet(container, get_menu_widget_css(m.menu_styles, container, context.temp_allocator))
	} else {
		menu_ensure_global_style_sheet()
		dom.sheet_set_text(global_menu_sheet, get_menu_widget_css(m.menu_styles, nil, context.temp_allocator))
	}
}

// Ensures the shared menu stylesheet exists, for content such as Menu_Content_Action panels shown without a menu. `style` fills
// it only when no menu has styled it yet.
menu_ensure_global_style_sheet :: proc(style: Maybe(Menu_Styles) = nil) {
	if global_menu_sheet != nil do return
	css := ""
	if s, ok := style.?; ok do css = get_menu_widget_css(s, nil, context.temp_allocator)
	global_menu_sheet = create_style_sheet(nil, css)
}

menu_get_container :: proc(m: ^Menu) -> ^dom.Element {return scrollable_element_get_dom_node(m.scrollable_element)}
menu_on_scroll :: proc(m: ^Menu) -> ^base.Emitter(base.Scroll_Event) {return &m.scrollable_element.on_scroll}
menu_scroll_offset :: proc(m: ^Menu) -> f64 {return dom.scroll_top(m.menu_element)}

// Whether an open submenu or content asks to stay open while the window loses focus.
menu_retain_on_window_blur :: proc(m: ^Menu) -> bool {
	s := &m.submenu
	if s.owner == nil do return false
	if s.menu != nil do return menu_retain_on_window_blur(s.menu)
	return s.content.retain_on_window_blur != nil && s.content.retain_on_window_blur(s.content.data)
}

// The element of the open Menu_Content_Action content, if any.
@(private = "file")
open_content_element :: proc(m: ^Menu) -> ^dom.Element {
	return m.submenu.owner.submenu_container if m.submenu.owner != nil && m.submenu.menu == nil else nil
}

// Asks the owner of the root menu to close it: fires its on_did_cancel.
menu_close :: proc(m: ^Menu) {
	if m.parent_menu != nil do menu_close(m.parent_menu)
	else do base.fire(&m.on_did_cancel, struct{}{})
}

menu_trigger :: proc(m: ^Menu, index: int) {
	item := action_bar_view_item(m, index)
	if item == nil || item.action.kind == .Separator do return
	if sub := submenu_item_of(item); sub != nil {
		action_bar_focus_item(m, index)
		submenu_item_open(sub, true)
	} else {
		action_bar_run(m, item.action, item.ctx)
	}
}

// The index of the item that shows the given action, or -1. It can differ from the action's index in the actions the menu was
// created with, since the menu adds group headers and removes redundant separators.
menu_index_of_action :: proc(m: ^Menu, action: ^base.Action) -> int {
	for item, i in m.view_items do if item.action == action do return i
	return -1
}

@(private = "file")
focus_item_by_element :: proc(m: ^Menu, element: ^dom.Element) {
	if dom.parent_element(element) != m.actions_list do return
	index := dom.element_index(element)
	if index == m.focused_item do return
	m.focused_item = index
	action_bar_update_focus(m)
}

@(private = "file")
menu_update_focus :: proc(b: ^Action_Bar, from_right: bool) {
	m := (^Menu)(b)
	action_bar_update_focus_base(b, from_right, true, true)
	if m.focused_item >= 0 && m.scrollable_element != nil {
		scrollable_element_set_scroll_position(m.scrollable_element, {scroll_top = math.floor(dom.scroll_top(m.menu_element) + 0.5)})
	}
}

@(private = "file")
resolve_action_item :: proc(m: ^Menu, event_target: ^dom.Node) -> ^dom.Element {
	target := event_target
	if target == nil || target == m.actions_list || !is_ancestor(target, m.actions_list) || dom.closest(target, ".monaco-menu-content") != nil do return nil
	for target.parent != nil && target.parent != m.actions_list do target = target.parent
	return target if target.kind == .Element && dom.has_class(target, "action-item") else nil
}

@(private = "file")
stop_hover_intent :: proc(m: ^Menu) {
	base.run_once_scheduler_cancel(&m.hover_intent)
	if target := m.pending_hover.target; target != nil {
		m.pending_hover = {}
		dom.node_release(target)
	}
}

@(private = "file")
replay_hover :: proc(data: rawptr) {
	m := (^Menu)(data)
	pending := m.pending_hover
	m.pending_hover = {}
	if pending.target == nil do return
	m.travel_origin = [2]f64{pending.x, pending.y}
	// Replay even when the content closed meanwhile, since the pointer still rests on the row
	m.replaying_hover = true
	e := dom.Event{type = .Mouse_Move, client_x = pending.x, client_y = pending.y, movement_x = 1}
	dom.dispatch(pending.target, &e)
	m.replaying_hover = false
	dom.node_release(pending.target)
}

@(private = "file")
on_hover_intent :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Menu)(data)
	if m.replaying_hover || (e.movement_x == 0 && e.movement_y == 0) do return
	to := [2]f64{e.client_x, e.client_y}
	content := open_content_element(m)
	target := resolve_action_item(m, e.target)
	from, has_from := m.travel_origin.?
	if content != nil && target != nil && has_from && content.parent != target && is_pointer_moving_toward(from, to, dom.get_bounding_client_rect(content)) {
		// The row is crossed on the way to the content; it takes the hover only if the pointer rests on it
		dom.stop_propagation(e)
		stop_hover_intent(m)
		m.pending_hover = {dom.node_retain(e.target), to.x, to.y}
		base.run_once_scheduler_schedule(&m.hover_intent)
	} else {
		m.travel_origin = to
		stop_hover_intent(m)
	}
}

@(private = "file")
clear_mnemonics :: proc(m: ^Menu) {
	for entry in m.mnemonics {
		w_delete(entry.key)
		delete(entry.items)
	}
	clear(&m.mnemonics)
}

@(private = "file")
register_mnemonic :: proc(m: ^Menu, item: ^Menu_Action_View_Item) {
	if item.mnemonic == "" || !item->is_enabled() do return
	for &entry in m.mnemonics do if entry.key == item.mnemonic {
		append(&entry.items, item)
		return
	}
	if m.mnemonics.allocator.procedure == nil do m.mnemonics.allocator = ui_heap()
	entry := Mnemonic_Entry{key = w_clone(item.mnemonic), items = make([dynamic]^Menu_Action_View_Item, ui_heap())}
	append(&entry.items, item)
	append(&m.mnemonics, entry)
}

@(private = "file")
on_mnemonic_key :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Menu)(data)
	key := strings.to_lower(e.key, context.temp_allocator)
	for &entry in m.mnemonics do if entry.key == key {
		event_helper_stop(e, true)
		first := entry.items[0]
		if len(entry.items) == 1 {
			if first.is_submenu && first.container != nil do focus_item_by_element(m, first.container)
			first->on_click(e, false)
		} else {
			ordered_remove(&entry.items, 0)
			append(&entry.items, first)
			if first.container != nil do focus_item_by_element(m, first.container)
		}
		return
	}
}

// Removes submenu cycles and leading, trailing, and consecutive separators, and introduces each group with a separator labeled
// with its title: the label of the separator before the group, or else the group title of its first action. A separator with a
// label is kept at the start, and of consecutive separators where one has a label, the last is kept since it introduces the
// actions that follow.
@(private = "file")
clean_menu_actions :: proc(m: ^Menu, actions: []^base.Action) -> []^base.Action {
	o := &m.menu_options
	result := make([dynamic]^base.Action, context.temp_allocator)
	separator: ^base.Action
	for action in actions {
		if slice.contains(o.submenu_ids, action.id) {
			fmt.eprintfln("Found submenu cycle: %s", action.id)
		} else if action.kind == .Separator {
			if separator == nil || separator.label != "" || action.label != "" do separator = action
		} else {
			is_group_start := separator != nil || len(result) == 0
			title := separator.label if separator != nil else ""
			if title == "" && is_group_start && o.get_group_title != nil do title = o.get_group_title(o.data, action)
			if separator != nil && separator.label != "" {
				append(&result, separator)
			} else if title != "" {
				if m.owned_actions.allocator.procedure == nil do m.owned_actions.allocator = ui_heap()
				header := base.separator_create(title)
				append(&m.owned_actions, header)
				append(&result, header)
			} else if separator != nil && len(result) > 0 {
				append(&result, separator)
			}
			separator = nil
			append(&result, action)
		}
	}
	return result[:]
}

@(private = "file")
create_menu_view_item :: proc(data: rawptr, action: ^base.Action, options: Action_View_Item_Options) -> ^Base_Action_View_Item {
	m := (^Menu)(data)
	if action.kind == .Separator do return separator_item_create(m, action)
	item: ^Menu_Action_View_Item
	if action.kind == .Submenu || menu_content_action_of(action) != nil {
		item = submenu_item_create(m, action)
	} else {
		item = w_new(Menu_Action_View_Item)
		menu_item_init(item, m, action)
	}
	if m.menu_options.enable_mnemonics do register_mnemonic(m, item)
	return item
}

// ---------------------------------------------------------------------------------------------------------------------

// `(&F)`, or `&F` that no `&` precedes. `start` and `end` are the replaced bytes, `keep` the character before `&F`.
@(private = "file")
Mnemonic_Match :: struct {
	start, end:    int,
	keep, key:     string,
	parenthesized: bool,
}

@(private = "file")
find_mnemonic :: proc(label: string) -> (m: Mnemonic_Match, ok: bool) {
	key_at :: proc(s: string, i: int) -> string {
		if i >= len(s) do return ""
		r, n := utf8.decode_rune_in_string(s[i:])
		return "" if r == '&' || unicode.is_space(r) else s[i:i + n]
	}
	for i := 0; i < len(label); {
		if strings.has_prefix(label[i:], "(&") {
			key := key_at(label, i + 2)
			if close := i + 2 + len(key); key != "" && close < len(label) && label[close] == ')' do return {i, close + 1, "", key, true}, true
		}
		if i == 0 && label[0] == '&' {
			if key := key_at(label, 1); key != "" do return {0, 1 + len(key), "", key, false}, true
		}
		_, n := utf8.decode_rune_in_string(label[i:])
		if label[i] != '&' && i + n < len(label) && label[i + n] == '&' {
			if key := key_at(label, i + n + 1); key != "" do return {i, i + n + 1 + len(key), label[i:i + n], key, false}, true
		}
		i += n
	}
	return
}

// The label without its mnemonic: `(&F)` goes away, `&F` becomes `F`.
clean_mnemonic :: proc(label: string, allocator := context.allocator) -> string {
	m, ok := find_mnemonic(label)
	if !ok do return strings.clone(label, allocator)
	joined := strings.concatenate({label[:m.start], m.keep, "" if m.parenthesized else m.key, label[m.end:]}, context.temp_allocator)
	return strings.clone(strings.trim_space(joined), allocator)
}

@(private)
Menu_Action_View_Item :: struct {
	using base_item:  Base_Action_View_Item, // first field
	menu:             ^Menu,
	container:        ^dom.Element, // same as `element`
	item:             ^dom.Element,
	label_element:    ^dom.Element,
	check:            ^dom.Element,
	keybinding:       ^dom.Element,
	mnemonic:         string, // owned, lowercase
	css_class:        string, // owned
	displayed_action: ^base.Action, // the action, or its alternative while Alt is down
	enable_mouse_up:  base.Run_Once_Scheduler,
	click:            dom.Event, // a copy, for the timer
	click_timer:      base.Timer,
	is_submenu:       bool,
}

@(private = "file")
menu_item_init :: proc(item: ^Menu_Action_View_Item, m: ^Menu, action: ^base.Action) {
	context.allocator = ui_heap()
	base_action_view_item_init(item, action, action, {is_menu = true, label = true, use_event_as_context = m.menu_options.use_event_as_context})
	item.menu = m
	keys := modifier_key_emitter_get_instance().key_status
	item.displayed_action = base.get_action_for_alt_mode(action, keys.alt_key, keys.shift_key)
	if m.menu_options.enable_mnemonics {
		if match, ok := find_mnemonic(item.displayed_action.label); ok do item.mnemonic = strings.to_lower(match.key)
	}

	// Add mouse up listener later to avoid accidental clicks
	base.run_once_scheduler_init(&item.enable_mouse_up, item, proc(data: rawptr) {
		self := (^Menu_Action_View_Item)(data)
		if self.element == nil do return
		base.store_add(&self.store, dom.add_listener(self.element, .Mouse_Up, self, proc(data: rawptr, e: ^dom.Event) {
			self := (^Menu_Action_View_Item)(data)
			event_helper_stop(e, true)
			// Set timeout to allow context menu cancellation to trigger otherwise the action will destroy the menu and a second
			// context menu will still trigger for right click.
			self.click = e^
			self.click.path, self.click.transfer = nil, nil
			base.clear_timeout(self.click_timer)
			self.click_timer = base.set_timeout(0, self, proc(data: rawptr) {
				self := (^Menu_Action_View_Item)(data)
				self.click_timer = 0
				self->on_click(&self.click, false)
			})
		}))
		base.store_add(&self.store, dom.add_listener(self.element, .Contextmenu, self, proc(_: rawptr, e: ^dom.Event) {event_helper_stop(e, true)}))
	}, 100)

	item.class.render = menu_item_render
	item.class.is_enabled = proc(b: ^Base_Action_View_Item) -> bool {return (^Menu_Action_View_Item)(b).displayed_action.enabled}
	item.class.blur = proc(b: ^Base_Action_View_Item) {
		base_action_view_item_blur(b)
		apply_menu_item_style((^Menu_Action_View_Item)(b))
	}
	item.class.focus = proc(b: ^Base_Action_View_Item, from_right: bool) {
		self := (^Menu_Action_View_Item)(b)
		base_action_view_item_focus(b, from_right)
		if self.item != nil do dom.focus(self.item)
		apply_menu_item_style(self)
	}
	item.class.update_label = menu_item_update_label
	item.class.update_tooltip = proc(_: ^Base_Action_View_Item) {} // menus should function like native menus and they do not have tooltips
	item.class.update_class = menu_item_update_class
	item.class.update_enabled = menu_item_update_enabled
	item.class.update_checked = menu_item_update_checked
	item.class.destroy = proc(b: ^Base_Action_View_Item) {
		menu_item_deinit((^Menu_Action_View_Item)(b))
		w_free_later(b)
	}
}

@(private = "file")
menu_item_deinit :: proc(item: ^Menu_Action_View_Item) {
	base.run_once_scheduler_destroy(&item.enable_mouse_up)
	base.clear_timeout(item.click_timer)
	item.click_timer = 0
	base_action_view_item_deinit(item)
	item.container, item.item, item.label_element, item.check, item.keybinding = nil, nil, nil, nil, nil
	w_delete(item.mnemonic)
	w_delete(item.css_class)
	item.mnemonic, item.css_class = "", ""
}

@(private = "file")
menu_item_render :: proc(b: ^Base_Action_View_Item, container: ^dom.Element) {
	item := (^Menu_Action_View_Item)(b)
	base_action_view_item_render(item, container)
	item.container = container

	item.item = append_emmet(item.element, "a.action-menu-item", {"role", "menuitem"})
	if item.mnemonic != "" do dom.set_attribute(item.item, "aria-keyshortcuts", item.mnemonic)
	item.check = append_emmet(item.item, "span.menu-item-check")
	dom.add_class(item.check, base.theme_icon_as_class_name(base.CODICON_MENU_SELECTION, context.temp_allocator))
	dom.set_attribute(item.check, "role", "none")
	item.label_element = append_emmet(item.item, "span.action-label")
	if item.menu.menu_options.get_key_binding != nil do item.keybinding = append_emmet(item.item, "span.keybinding")

	// Adds mouse up listener to actually run the action
	base.run_once_scheduler_schedule(&item.enable_mouse_up)

	item->update_class()
	item->update_label()
	item->update_tooltip()
	item->update_enabled()
	item->update_checked()
	apply_menu_item_style(item)
}

@(private = "file")
update_alternative_action :: proc(item: ^Menu_Action_View_Item) {
	keys := modifier_key_emitter_get_instance().key_status
	action := base.get_action_for_alt_mode(item.action, keys.alt_key, keys.shift_key)
	if action == item.displayed_action do return
	item.displayed_action = action
	item->update_label()
	item->update_class()
	item->update_enabled()
	item->update_checked()
}

@(private = "file")
menu_item_update_label :: proc(b: ^Base_Action_View_Item) {
	item := (^Menu_Action_View_Item)(b)
	if item.label_element == nil do return
	context.allocator = context.temp_allocator
	unescape :: proc(s: string) -> string {
		r, _ := strings.replace_all(s, "&&", "&")
		return r
	}

	dom.clear_children(item.label_element)
	w_assign(&item.mnemonic, "")
	dom.remove_attribute(item.item, "aria-keyshortcuts")
	dom.remove_attribute(item.label_element, "aria-label")
	if item.keybinding != nil {
		text := ""
		o := &item.menu.menu_options
		if k := o.get_key_binding(o.data, item.displayed_action); k != nil do text = k.get_label(k.data, context.temp_allocator).? or_else ""
		dom.set_text_utf8(item.keybinding, text)
		w_bool_attr(item.keybinding, "hidden", text == "")
	}

	label := base.strip_icons(item.displayed_action.label)
	if label == "" do return
	clean := clean_mnemonic(label)
	if !item.menu.menu_options.enable_mnemonics do label = clean
	dom.set_attribute(item.label_element, "aria-label", unescape(clean))

	match, ok := find_mnemonic(label)
	if !ok {
		dom.set_text_utf8(item.label_element, strings.trim_space(unescape(label)))
		return
	}
	// The key to underline: the first `&x` outside `&&x`
	at := -1
	key := ""
	for i := 0; i < len(label); {
		if label[i] != '&' {
			i += 1
			continue
		}
		next :: proc(s: string, i: int) -> string {
			if i >= len(s) do return ""
			r, n := utf8.decode_rune_in_string(s[i:])
			return "" if r == '&' || unicode.is_space(r) else s[i:i + n]
		}
		if i + 1 < len(label) && label[i + 1] == '&' {
			if escaped := next(label, i + 2); escaped != "" {
				i += 2 + len(escaped)
				continue
			}
		}
		if key = next(label, i + 1); key != "" {
			at = i
			break
		}
		i += 1
	}
	if at >= 0 {
		w_append_text(item.label_element, strings.trim_left(unescape(label[:at]), " "))
		u := append_emmet(item.label_element, "u", {"aria-hidden", "true"})
		dom.set_text_utf8(u, key)
		w_append_text(item.label_element, strings.trim_right(unescape(label[at + 1 + len(key):]), " "))
	} else {
		dom.set_text_utf8(item.label_element, strings.trim_space(unescape(label)))
	}
	w_assign(&item.mnemonic, strings.to_lower(match.key))
	dom.set_attribute(item.item, "aria-keyshortcuts", item.mnemonic)
}

@(private = "file")
menu_item_update_class :: proc(b: ^Base_Action_View_Item) {
	item := (^Menu_Action_View_Item)(b)
	if item.label_element == nil do return
	if item.css_class != "" do dom.remove_class(item.label_element, item.css_class)
	if item.options.icon {
		w_assign(&item.css_class, item.displayed_action.class)
		dom.add_class(item.label_element, "icon")
		if item.css_class != "" do dom.add_class(item.label_element, item.css_class)
		item->update_enabled()
	} else do dom.remove_class(item.label_element, "icon")
}

@(private = "file")
menu_item_update_enabled :: proc(b: ^Base_Action_View_Item) {
	item := (^Menu_Action_View_Item)(b)
	disabled := !item.displayed_action.enabled
	for el in ([?]^dom.Element{item.element, item.item}) do if el != nil {
		dom.toggle_class(el, "disabled", disabled)
		w_attr(el, "aria-disabled", "true" if disabled else "")
	}
	if !disabled && item.item != nil do w_set_tab_index(item.item, 0)
}

@(private = "file")
menu_item_update_checked :: proc(b: ^Base_Action_View_Item) {
	item := (^Menu_Action_View_Item)(b)
	if item.item == nil do return
	checked, has_state := item.displayed_action.checked.?
	dom.toggle_class(item.item, "checked", checked)
	dom.set_attribute(item.item, "role", "menuitemcheckbox" if has_state else "menuitem")
	dom.set_attribute(item.item, "aria-checked", ("true" if checked else "false") if has_state else "")
}

@(private = "file")
apply_menu_item_style :: proc(item: ^Menu_Action_View_Item) {
	s := &item.menu.menu_styles
	selected := item.element != nil && dom.has_class(item.element, "focused")
	foreground := s.selection_foreground_color if selected && s.selection_foreground_color != "" else s.foreground_color
	if item.item != nil {
		outlined := selected && s.selection_border_color != ""
		w_style(item.item, .Color, foreground)
		w_style(item.item, .Background_Color, s.selection_background_color if selected else "")
		w_style(item.item, .Outline, fmt.tprintf("1px solid %s", s.selection_border_color) if outlined else "")
		w_style(item.item, .Outline_Offset, "-1px" if outlined else "")
	}
	if item.check != nil do w_style(item.check, .Color, foreground)
	if item.is_submenu {
		if indicator := (^Submenu_Action_View_Item)(item).submenu_indicator; indicator != nil do w_style(indicator, .Color, foreground)
	}
}

// ---------------------------------------------------------------------------------------------------------------------

// The row of a submenu, or of content. Its menu's `submenu` tells what is open; `submenu.owner` is the row it belongs to.
@(private)
Submenu_Action_View_Item :: struct {
	using menu_item:        Menu_Action_View_Item, // first field
	content_action:         ^Menu_Content_Action,
	submenu_container:      ^dom.Element, // while open
	content_position:       Maybe(Menu_Content_Layout), // where the open content was placed, so it stays there when its size changes
	submenu_indicator:      ^dom.Element,
	submenu_disposables:    base.Disposable_Store,
	empty_action:           ^base.Action,
	mouse_over:             bool,
	pointer_inside:         bool,
	pointer_outside_window: bool,
	show_scheduler:         base.Run_Once_Scheduler,
	hide_scheduler:         base.Run_Once_Scheduler,
	leave_dismissal:        base.Run_Once_Scheduler,
	expand_direction:       Menu_Direction,
}

@(private = "file")
submenu_item_of :: proc(item: ^Base_Action_View_Item) -> ^Submenu_Action_View_Item {
	if item.action.kind == .Separator || !(^Menu_Action_View_Item)(item).is_submenu do return nil
	return (^Submenu_Action_View_Item)(item)
}

@(private = "file")
is_open :: proc(item: ^Submenu_Action_View_Item) -> bool {return item.menu.submenu.owner == item}

@(private = "file")
submenu_item_create :: proc(m: ^Menu, action: ^base.Action) -> ^Submenu_Action_View_Item {
	item := w_new(Submenu_Action_View_Item)
	menu_item_init(item, m, action)
	item.is_submenu = true
	item.content_action = menu_content_action_of(action)
	item.expand_direction = m.menu_options.expand_direction.? or_else {.Right, .Below}
	base.run_once_scheduler_init(&item.show_scheduler, item, proc(data: rawptr) {
		self := (^Submenu_Action_View_Item)(data)
		if !self.mouse_over do return
		cleanup_existing_submenu(self, false)
		create_submenu(self, false)
	}, 250)
	base.run_once_scheduler_init(&item.hide_scheduler, item, proc(data: rawptr) {
		self := (^Submenu_Action_View_Item)(data)
		if self.element == nil || is_ancestor(dom.active_element(self.element.doc), self.element) || !is_open(self) do return
		action_bar_focus(self.menu, false)
		cleanup_existing_submenu(self, true)
	}, 750)

	item.class.render = submenu_item_render
	// Native menus do not observe enablement on submenus; we mimic that behavior
	item.class.update_enabled = proc(b: ^Base_Action_View_Item) {
		if (^Submenu_Action_View_Item)(b).content_action != nil do menu_item_update_enabled(b)
	}
	item.class.on_click = proc(b: ^Base_Action_View_Item, e: ^dom.Event, _: bool) {
		if e != nil do event_helper_stop(e, true) // stop clicking from trying to run an action
		submenu_item_open((^Submenu_Action_View_Item)(b), true)
	}
	item.class.destroy = proc(b: ^Base_Action_View_Item) {
		self := (^Submenu_Action_View_Item)(b)
		if is_open(self) do cleanup_existing_submenu(self, true)
		base.run_once_scheduler_destroy(&self.show_scheduler)
		base.run_once_scheduler_destroy(&self.hide_scheduler)
		base.run_once_scheduler_destroy(&self.leave_dismissal)
		base.store_destroy(&self.submenu_disposables)
		self.submenu_indicator = nil
		menu_item_deinit(self)
		w_free_later(self)
	}
	return item
}

@(private = "file")
submenu_item_render :: proc(b: ^Base_Action_View_Item, container: ^dom.Element) {
	item := (^Submenu_Action_View_Item)(b)
	context.allocator = ui_heap()
	menu_item_render(item, container)

	dom.add_class(item.item, "monaco-submenu-item")
	w_set_tab_index(item.item, 0)
	dom.set_attribute(item.item, "aria-haspopup", "dialog" if item.content_action != nil else "true")
	dom.set_attribute(item.item, "aria-expanded", "false")
	item.submenu_indicator = append_emmet(item.item, "span.submenu-indicator", {"aria-hidden", "true"})
	dom.add_class(item.submenu_indicator, base.theme_icon_as_class_name(base.CODICON_MENU_SUBMENU, context.temp_allocator))
	apply_menu_item_style(item)

	base.store_add(&item.store, dom.add_listener(item.element, .Key_Up, item, proc(data: rawptr, e: ^dom.Event) {
		self := (^Submenu_Action_View_Item)(data)
		if !is_open_key(self, e) do return
		event_helper_stop(e, true)
		create_submenu(self, true)
	}))
	base.store_add(&item.store, dom.add_listener(item.element, .Key_Down, item, proc(data: rawptr, e: ^dom.Event) {
		self := (^Submenu_Action_View_Item)(data)
		if dom.active_element(self.item.doc) == self.item && is_open_key(self, e) do event_helper_stop(e, true)
	}))
	base.store_add(&item.store, dom.add_listener(item.element, .Mouse_Move, item, proc(data: rawptr, e: ^dom.Event) {
		self := (^Submenu_Action_View_Item)(data)
		if (e.movement_x == 0 && e.movement_y == 0) || self.mouse_over do return
		self.mouse_over = true
		base.run_once_scheduler_schedule(&self.show_scheduler)
	}))
	base.store_add(&item.store, dom.add_listener(item.element, .Mouse_Leave, item, proc(data: rawptr, _: ^dom.Event) {
		(^Submenu_Action_View_Item)(data).mouse_over = false
	}))
	base.store_add(&item.store, dom.add_listener(item.element, .Focusout, item, proc(data: rawptr, _: ^dom.Event) {
		self := (^Submenu_Action_View_Item)(data)
		if self.element != nil && !is_ancestor(dom.active_element(self.element.doc), self.element) do base.run_once_scheduler_schedule(&self.hide_scheduler)
	}))
	base.store_add(&item.store, base.subscribe(menu_on_scroll(item.menu), item, proc(data: rawptr, e: base.Scroll_Event) {
		self := (^Submenu_Action_View_Item)(data)
		if !is_open(self) do return
		if e.scroll_top_changed || e.scroll_left_changed {
			action_bar_focus(self.menu, false)
			cleanup_existing_submenu(self, true)
		} else do layout_submenu(self)
	}))
}

@(private = "file")
is_open_key :: proc(item: ^Submenu_Action_View_Item, e: ^dom.Event) -> bool {
	event := standard_keyboard_event(e)
	return w_key(&event, .Right_Arrow) || w_key(&event, .Enter) || (item.content_action != nil && (base.IS_MACINTOSH || base.IS_LINUX) && w_key(&event, .Space))
}

@(private = "file")
submenu_item_open :: proc(item: ^Submenu_Action_View_Item, select_first: bool) {
	cleanup_existing_submenu(item, false)
	create_submenu(item, select_first)
}

// Closes what is open in the menu of `item` if it belongs to another row, or in any case with `force`.
@(private = "file")
cleanup_existing_submenu :: proc(item: ^Submenu_Action_View_Item, force: bool) {
	s := item.menu.submenu
	owner := s.owner
	if owner == nil || (!force && owner == item) do return
	item.menu.submenu = {}
	container := owner.submenu_container
	owner.submenu_container = nil
	owner.content_position = nil
	base.run_once_scheduler_destroy(&owner.leave_dismissal)
	base.store_clear(&owner.submenu_disposables)
	if s.menu != nil do menu_destroy(s.menu)
	else if s.content.destroy != nil do s.content.destroy(s.content.data)
	if owner.empty_action != nil do base.action_destroy(owner.empty_action)
	owner.empty_action = nil
	if owner.item != nil do dom.set_attribute(owner.item, "aria-expanded", "false")
	if container != nil do ui_release_node(&container)
}

@(private = "file")
calculate_submenu_layout :: proc(window, submenu: base.Layout_Size, entry_box: base.Layout_Rect, direction: Menu_Direction) -> (r: Menu_Content_Layout) {
	entry := entry_box
	// Start with horizontal
	r.left = base.layout(window.width, submenu.width, {position = .Before if direction.horizontal == .Right else .After, offset = entry.left, size = entry.width}).position
	// We don't have enough room to layout the menu fully, so we are overlapping the menu
	if r.left >= entry.left && r.left < entry.left + entry.width {
		if entry.left + 10 + submenu.width <= window.width do r.left = entry.left + 10
		entry.top += 10
		entry.height = 0
	}
	// Now that we have a horizontal position, try layout vertically
	r.top = base.layout(window.height, submenu.height, {position = .Before, offset = entry.top}).position
	// We didn't have enough room below, but we did above, so we shift down to align the menu
	if r.top + submenu.height == entry.top && r.top + entry.height + submenu.height <= window.height do r.top += entry.height
	return
}

@(private = "file")
create_submenu :: proc(item: ^Submenu_Action_View_Item, select_first: bool) {
	if item.element == nil || (item.content_action != nil && !item.displayed_action.enabled) do return
	parent := item.menu
	if parent.submenu.owner != nil {
		if parent.submenu.menu != nil do action_bar_focus(parent.submenu.menu, false)
		else if parent.submenu.content.focus != nil do parent.submenu.content.focus(parent.submenu.content.data, false)
		return
	}
	context.allocator = ui_heap()
	dom.set_attribute(item.item, "aria-expanded", "true")
	container := dom.node_retain(append_emmet(item.element, "div.monaco-submenu.menubar-menu-items-holder.context-view"))
	item.submenu_container = container
	// Set the top value of the menu container before construction. This allows the menu constructor to calculate the proper max
	// height.
	dom.style_set(container, .Position, "fixed")
	dom.style_set(container, .Top, "0")
	dom.style_set(container, .Left, "0")
	// Fix to #263546, for submenu of treeView view/item/context z-index issue - ensure submenu appears above other elements
	dom.style_set(container, .Z_Index, "1")

	if item.content_action != nil {
		create_content_submenu(item, container, select_first)
		return
	}

	actions := item.action.actions
	empty: [1]^base.Action
	if len(actions) == 0 {
		item.empty_action = base.empty_submenu_action_create()
		empty[0] = item.empty_action
		actions = empty[:]
	}
	o := parent.menu_options
	ids := make([]string, len(o.submenu_ids) + 1, context.temp_allocator)
	copy(ids, o.submenu_ids)
	ids[len(ids) - 1] = item.action.id
	o.submenu_ids = ids
	submenu := menu_create(container, actions, o, parent.menu_styles, parent)
	parent.submenu = {owner = item, menu = submenu}
	layout_submenu(item)

	base.store_add(&item.submenu_disposables, dom.add_listener(container, .Key_Up, item, proc(data: rawptr, e: ^dom.Event) {
		event := standard_keyboard_event(e)
		if !w_key(&event, .Left_Arrow) do return
		event_helper_stop(e, true)
		self := (^Submenu_Action_View_Item)(data)
		action_bar_focus(self.menu)
		cleanup_existing_submenu(self, true)
	}))
	base.store_add(&item.submenu_disposables, dom.add_listener(container, .Key_Down, item, proc(_: rawptr, e: ^dom.Event) {
		event := standard_keyboard_event(e)
		if w_key(&event, .Left_Arrow) do event_helper_stop(e, true)
	}))
	base.store_add(&item.submenu_disposables, base.subscribe(&submenu.on_did_cancel, item, proc(data: rawptr, _: struct{}) {
		self := (^Submenu_Action_View_Item)(data)
		action_bar_focus(self.menu)
		cleanup_existing_submenu(self, true)
	}))
	action_bar_focus(submenu, select_first)
}

@(private = "file")
close_content :: proc(data: rawptr) {
	item := (^Submenu_Action_View_Item)(data)
	if !is_open(item) do return
	if index := menu_index_of_action(item.menu, item.action); index >= 0 do action_bar_focus_item(item.menu, index)
	else do action_bar_focus(item.menu)
	cleanup_existing_submenu(item, true)
}

@(private = "file")
create_content_submenu :: proc(item: ^Submenu_Action_View_Item, container: ^dom.Element, select_first: bool) {
	dom.add_class(container, "monaco-menu-content")
	store := &item.submenu_disposables
	a := item.content_action
	content := a.render(a.content_data, container, {
		data = item,
		close = close_content,
		close_all = proc(data: rawptr) {menu_close((^Submenu_Action_View_Item)(data).menu)},
		layout = proc(data: rawptr) {layout_submenu((^Submenu_Action_View_Item)(data))},
	})
	item.menu.submenu = {owner = item, content = content}

	stop :: proc(_: rawptr, e: ^dom.Event) {dom.stop_propagation(e)}
	for type in ([?]dom.Event_Type{.Key_Down, .Key_Up, .Mouse_Down, .Mouse_Up, .Click, .Mouse_Move, .Mouse_Over, .Mouse_Out, .Wheel}) {
		base.store_add(store, dom.add_listener(container, type, nil, stop))
	}
	base.store_add(store, dom.add_custom_listener(container, GESTURE_TAP, nil, stop))
	base.store_add(store, dom.add_listener(container, .Key_Down, item, proc(data: rawptr, e: ^dom.Event) {
		event := standard_keyboard_event(e)
		if !w_key(&event, .Escape) do return
		event_helper_stop(e, true)
		close_content(data)
	}))

	// A pointer that leaves the content closes it after a grace period, unless it comes back or rests on the row's trigger. Content
	// opened from the keyboard stays open until the pointer has moved inside it. A pointer outside the window, as over an
	// operating system emoji picker, keeps the content open until it comes back.
	item.pointer_inside, item.pointer_outside_window = false, false
	base.run_once_scheduler_init(&item.leave_dismissal, item, proc(data: rawptr) {
		self := (^Submenu_Action_View_Item)(data)
		if !is_open(self) || self.pointer_outside_window do return
		if self.mouse_over do base.run_once_scheduler_schedule(&self.leave_dismissal) // check again once the pointer has left the trigger
		else if is_ancestor(dom.active_element(self.submenu_container.doc), self.submenu_container) do close_content(self)
		else do cleanup_existing_submenu(self, true)
	}, 300)
	base.store_add(store, dom.add_listener(container, .Mouse_Move, item, proc(data: rawptr, e: ^dom.Event) {
		if e.movement_x == 0 && e.movement_y == 0 do return
		self := (^Submenu_Action_View_Item)(data)
		self.pointer_inside = true
		base.run_once_scheduler_cancel(&self.leave_dismissal)
	}))
	base.store_add(store, dom.add_listener(container, .Mouse_Enter, item, proc(data: rawptr, _: ^dom.Event) {
		base.run_once_scheduler_cancel(&(^Submenu_Action_View_Item)(data).leave_dismissal)
	}))
	base.store_add(store, dom.add_listener(container, .Mouse_Leave, item, proc(data: rawptr, _: ^dom.Event) {
		self := (^Submenu_Action_View_Item)(data)
		if self.pointer_inside do base.run_once_scheduler_schedule(&self.leave_dismissal)
	}))
	// The window sees the pointer cross its edge before the content stops these events
	base.store_add(store, dom.add_listener(container.doc.window, .Mouse_Out, item, proc(data: rawptr, e: ^dom.Event) {
		if e.related_target == nil do (^Submenu_Action_View_Item)(data).pointer_outside_window = true
	}, {capture = true}))
	base.store_add(store, dom.add_listener(container.doc.window, .Mouse_Over, item, proc(data: rawptr, e: ^dom.Event) {
		self := (^Submenu_Action_View_Item)(data)
		if !self.pointer_outside_window do return
		self.pointer_outside_window = false
		if self.pointer_inside && !is_ancestor(e.target, self.submenu_container) do base.run_once_scheduler_schedule(&self.leave_dismissal)
	}, {capture = true}))

	item.content_position = nil
	layout_submenu(item)
	if content.focus != nil do content.focus(content.data, select_first)
}

@(private = "file")
layout_submenu :: proc(item: ^Submenu_Action_View_Item) {
	container := item.submenu_container
	if item.element == nil || container == nil do return
	content: Menu_Content
	if is_open(item) do content = item.menu.submenu.content
	dom.style_set(container, .Top, "0")
	dom.style_set(container, .Left, "0")
	if item.content_action != nil {
		dom.style_remove(container, .Max_Width)
		dom.style_remove(container, .Max_Height)
		dom.style_remove(container, .Overflow)
		// Content such as an icon grid only takes its size in layout; measuring it before would place it for a size it never has
		if content.layout != nil do content.layout(content.data)
	}
	padding_top := dom.used_padding(item.menu.dom_node)[0]
	entry := dom.get_bounding_client_rect(item.element)
	entry_box := base.Layout_Rect{entry.y, entry.x, entry.w, entry.h}
	entry_updated := base.Layout_Rect{entry.y - padding_top, entry.x, entry.w, entry.h + 2 * padding_top}
	view_box := dom.get_bounding_client_rect(container)
	view := base.Layout_Size{view_box.w, view_box.h}
	window := base.Layout_Size{container.doc.width, container.doc.height}

	result: Menu_Content_Layout
	position, has_position := item.content_position.?
	beside := base.Layout_Anchor{position = .Before if item.expand_direction.horizontal == .Right else .After, offset = entry_updated.left, size = entry_updated.width}
	if item.content_action != nil && has_position {
		result = keep_menu_content_in_window(window, view, position)
	} else if item.content_action != nil && base.layout(window.width, view.width, beside).result == .Overlap {
		// Content has no room beside its row; overlapping like a text submenu would cover the row that opened it
		result = layout_menu_content_around(window, view, entry_box)
	} else {
		result = calculate_submenu_layout(window, view, entry_updated, item.expand_direction)
		if item.content_action != nil && view.height > window.height do result.max_height = window.height
	}
	max_width, has_max_width := result.max_width.?
	max_height, has_max_height := result.max_height.?
	size := base.Layout_Size{min(view.width, max_width) if has_max_width else view.width, min(view.height, max_height) if has_max_height else view.height}
	place, _ := avoid_window_controls_overlay(
		get_visible_wco_titlebar_area_rect(container.doc),
		{width = window.width, height = window.height},
		size,
		{result.top, result.left},
	)
	if has_max_width || has_max_height {
		// The content does not fit whole, so it scrolls within the space it has
		if has_max_width do dom.style_set_px(container, .Max_Width, max_width)
		if has_max_height do dom.style_set_px(container, .Max_Height, max_height)
		dom.style_set(container, .Overflow, "auto")
	}
	dom.style_set_px(container, .Left, place.left - view_box.x)
	dom.style_set_px(container, .Top, place.top - view_box.y)
	if item.content_action != nil && is_open(item) {
		item.content_position = Menu_Content_Layout{top = place.top, left = place.left}
		if content.layout != nil do content.layout(content.data)
	}
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Menu_Separator_Action_View_Item :: struct {
	using label_item: Action_View_Item, // first field
	menu:             ^Menu,
	header_id:        string, // owned; the id of the element that labels the group after a separator with a label
}

@(private = "file")
separator_item_create :: proc(m: ^Menu, action: ^base.Action) -> ^Base_Action_View_Item {
	item := w_new(Menu_Separator_Action_View_Item)
	action_view_item_init(item, m.menu_options.ctx, action, {icon = true})
	item.menu = m
	if action.label != "" {
		item.header_id = fmt.aprintf("monaco-menu-header-%d", header_id_pool, allocator = ui_heap())
		header_id_pool += 1
	}
	item.class.render = proc(b: ^Base_Action_View_Item, container: ^dom.Element) {
		self := (^Menu_Separator_Action_View_Item)(b)
		action_view_item_render(b, container)
		w_style(self.label, .Border_Bottom_Color, self.menu.menu_styles.separator_color)
		if self.header_id != "" {
			// Items of the group reference the header with aria-describedby
			dom.add_class(self.element, "menu-header")
			title := append_emmet(append_emmet(self.element, "div.menu-header-title"), "span")
			dom.set_id(title, self.header_id)
			dom.set_text_utf8(title, self.action.label)
		}
	}
	item.class.update_aria_label = proc(_: ^Base_Action_View_Item) {} // a separator and its header are presentational
	item.class.destroy = proc(b: ^Base_Action_View_Item) {
		self := (^Menu_Separator_Action_View_Item)(b)
		action_view_item_deinit(self)
		w_delete(self.header_id)
		self.header_id = ""
		w_free_later(self)
	}
	return item
}

// ---------------------------------------------------------------------------------------------------------------------

// Styles a menu icon from the variables that the product icon theme defines on the document root. The variables also reach menus
// in a shadow tree, which the theme's own .codicon-* rules do not.
@(private = "file")
append_icon_rule :: proc(b: ^strings.Builder, icon: base.Theme_Icon) {
	fmt.sbprintf(
		b,
		".codicon-%s:before {{ content: var(--vscode-icon-%s-content, '\\%x'); font-family: var(--vscode-icon-%s-font-family, codicon); }}\n",
		icon.id, icon.id, int(base.codicon_font_character(icon.id)), icon.id,
	)
}

// `shadow_container`: the container of a menu inside a shadow tree, else nil. The caller owns the result.
get_menu_widget_css :: proc(style: Menu_Styles, shadow_container: ^dom.Element, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	replace :: proc(s, from, to: string) -> string {
		r, _ := strings.replace_all(s, from, to, context.temp_allocator)
		return r
	}
	shadow := "var(--vscode-shadow-lg)"
	if style.shadow_color != "" do shadow = fmt.tprintf("var(--vscode-shadow-lg, 0 0 12px %s)", style.shadow_color)
	css := replace(MENU_CSS, "{{border}}", style.border_color if style.border_color != "" else "var(--vscode-menu-border)")
	strings.write_string(&b, replace(css, "{{shadow}}", shadow))
	append_icon_rule(&b, base.CODICON_MENU_SELECTION)
	append_icon_rule(&b, base.CODICON_MENU_SUBMENU)

	if shadow_container == nil {
		strings.write_string(&b, MENU_CONTEXT_CSS)
		return strings.to_string(b)
	}
	// `:host-context(.x)` rules: the ones that apply, with the class of the context left out
	context_css := string(MENU_CONTEXT_CSS)
	applies := false
	for class in ([?]string{"hc-black", "hc-light", "linux"}) {
		for host := dom.shadow_host(shadow_container); host != nil; host = dom.shadow_host(host) {
			if dom.closest(host, fmt.tprintf(".%s", class)) == nil do continue
			context_css = replace(context_css, fmt.tprintf(".%s ", class), "")
			applies = true
			break
		}
	}
	if applies do strings.write_string(&b, context_css)

	// Only define scrollbar styles when used inside shadow dom, otherwise leave their styling to the global styling.
	strings.write_string(&b, MENU_SCROLLBAR_CSS)
	if s := style.scrollbar_shadow; s != "" {
		fmt.sbprintf(&b, ".monaco-scrollable-element > .shadow.top {{ box-shadow: %s 0 6px 6px -6px inset; }}\n", s)
		fmt.sbprintf(&b, ".monaco-scrollable-element > .shadow.left {{ box-shadow: %s 6px 0 6px -6px inset; }}\n", s)
		fmt.sbprintf(&b, ".monaco-scrollable-element > .shadow.top.left {{ box-shadow: %s 6px 6px 6px -6px inset; }}\n", s)
	}
	if s := style.scrollbar_slider_background; s != "" do fmt.sbprintf(&b, ".monaco-scrollable-element > .scrollbar > .slider {{ background: %s; }}\n", s)
	if s := style.scrollbar_slider_hover_background; s != "" do fmt.sbprintf(&b, ".monaco-scrollable-element > .scrollbar > .slider:hover {{ background: %s; }}\n", s)
	if s := style.scrollbar_slider_active_background; s != "" do fmt.sbprintf(&b, ".monaco-scrollable-element > .scrollbar > .slider.active {{ background: %s; }}\n", s)
	return strings.to_string(b)
}

// The frosted glass variant of upstream is left out: `dom` has no backdrop-filter.
MENU_CSS :: `
.monaco-menu {
	font-size: 13px;
	border-radius: var(--vscode-cornerRadius-large);
	border: var(--vscode-strokeThickness) solid {{border}};
	min-width: 160px;
}

.monaco-menu .monaco-action-bar {
	text-align: right;
	overflow: hidden;
	white-space: nowrap;
}

.monaco-menu .monaco-action-bar .actions-container {
	display: flex;
	margin: 0 auto;
	padding: 0;
	width: 100%;
	justify-content: flex-end;
}

.monaco-menu .monaco-action-bar.vertical .actions-container {
	display: inline-block;
}

.monaco-menu .monaco-action-bar.reverse .actions-container {
	flex-direction: row-reverse;
}

.monaco-menu .monaco-action-bar .action-item {
	cursor: pointer;
	display: inline-block;
	transition: transform 50ms ease;
	position: relative;
}

.monaco-menu .monaco-action-bar .action-item.disabled {
	cursor: default;
}

.monaco-menu .monaco-action-bar .action-item .icon,
.monaco-menu .monaco-action-bar .action-item .codicon {
	display: inline-block;
}

.monaco-menu .monaco-action-bar .action-item .codicon {
	display: flex;
	align-items: center;
}

.monaco-menu .monaco-action-bar .action-label {
	font-size: 11px;
	margin-right: 4px;
}

.monaco-menu .monaco-action-bar .action-item.disabled .action-label,
.monaco-menu .monaco-action-bar .action-item.disabled .action-label:hover {
	color: var(--vscode-disabledForeground);
}

.monaco-menu .monaco-action-bar.vertical {
	text-align: left;
}

.monaco-menu .monaco-action-bar.vertical .action-item {
	display: block;
}

.monaco-menu .monaco-action-bar.vertical .action-label.separator {
	display: block;
	border-bottom: 1px solid var(--vscode-menu-separatorBackground);
	padding-top: 1px;
	padding: 30px;
}

.monaco-menu .secondary-actions .monaco-action-bar .action-label {
	margin-left: 6px;
}

.monaco-menu .monaco-action-bar .action-item.select-container {
	overflow: hidden; 
	flex: 1;
	max-width: 170px;
	min-width: 60px;
	display: flex;
	align-items: center;
	justify-content: center;
	margin-right: 10px;
}

.monaco-menu .monaco-action-bar.vertical {
	margin-left: 0;
	overflow: visible;
}

.monaco-menu .monaco-action-bar.vertical .actions-container {
	display: block;
}

.monaco-menu .monaco-action-bar.vertical .action-item {
	padding: 0;
	transform: none;
	display: flex;
}

.monaco-menu .monaco-action-bar.vertical .action-item.active {
	transform: none;
}

.monaco-menu .monaco-action-bar.vertical .action-menu-item {
	flex: 1 1 auto;
	display: flex;
	align-items: center;
	position: relative;
	border-radius: var(--vscode-cornerRadius-medium);
}

.monaco-menu .monaco-action-bar.vertical .action-menu-item:hover .keybinding,
.monaco-menu .monaco-action-bar.vertical .action-menu-item:focus .keybinding {
	opacity: unset;
}

.monaco-menu .monaco-action-bar.vertical .action-label {
	flex: 1 1 auto;
	text-decoration: none;
	padding: 0 1em;
	background: none;
	font-size: 12px;
	line-height: 1;
}

.monaco-menu .monaco-action-bar.vertical .keybinding,
.monaco-menu .monaco-action-bar.vertical .submenu-indicator {
	display: inline-block;
	flex: 2 1 auto;
	padding: 0 1em;
	text-align: right;
	font-size: 12px;
	line-height: 1;
	opacity: 0.7;
}

.monaco-menu .monaco-action-bar.vertical .submenu-indicator {
	height: 100%;
}

.monaco-menu .monaco-action-bar.vertical .submenu-indicator.codicon {
	font-size: 16px !important;
	display: flex;
	align-items: center;
}

.monaco-menu .monaco-action-bar.vertical .submenu-indicator.codicon::before {
	margin-left: auto;
	margin-right: -20px;
}

.monaco-menu .monaco-action-bar.vertical .action-item.disabled .keybinding,
.monaco-menu .monaco-action-bar.vertical .action-item.disabled .submenu-indicator {
	opacity: 0.4;
}

.monaco-menu .monaco-action-bar.vertical .action-label:not(.separator) {
	display: inline-block;
	box-sizing: border-box;
	margin: 0;
}

.monaco-menu .monaco-action-bar.vertical .action-item {
	position: static;
	overflow: visible;
}

.monaco-menu .monaco-action-bar.vertical .action-item .monaco-submenu {
	position: absolute;
}

.monaco-menu .monaco-action-bar.vertical .action-label.separator {
	width: 100%;
	height: 0px !important;
	opacity: 1;
}

.monaco-menu .monaco-action-bar.vertical .action-label.separator.text {
	padding: 0.7em 1em 0.1em 1em;
	font-weight: bold;
	opacity: 1;
}

.monaco-menu .monaco-action-bar.vertical .action-label:hover {
	color: inherit;
}

.monaco-menu .monaco-action-bar.vertical .menu-item-check {
	position: absolute;
	visibility: hidden;
	width: 1em;
	height: 100%;
}

.monaco-menu .monaco-action-bar.vertical .action-menu-item.checked .menu-item-check {
	visibility: visible;
	display: flex;
	align-items: center;
	justify-content: center;
}

.monaco-menu-container {
	border-radius: var(--vscode-cornerRadius-large);
}

.context-view.monaco-menu-container {
	--vscode-context-view-menu-motion-shadow: {{shadow}};
	outline: 0;
	border: none;
	box-shadow: var(--vscode-context-view-menu-motion-shadow);
	overflow: hidden;
}

.context-view.monaco-menu-container:not(.monaco-submenu) {
	animation: fadeIn 0.083s linear;
}

.context-view.monaco-menu-container :focus,
.context-view.monaco-menu-container .monaco-action-bar.vertical:focus,
.context-view.monaco-menu-container .monaco-action-bar.vertical :focus {
	outline: 0;
}

.monaco-menu .monaco-action-bar.vertical .action-menu-item:focus:not(:focus-visible) {
	outline: none !important;
	outline-offset: 0 !important;
}

.monaco-menu .monaco-action-bar.vertical {
	padding: 4px 0;
}

.monaco-menu .monaco-action-bar.vertical .action-menu-item {
	height: var(--vscode-spacing-size240, 24px);
	margin: 0 var(--vscode-spacing-size40, 4px);
}

.monaco-menu .monaco-action-bar.vertical .action-label:not(.separator),
.monaco-menu .monaco-action-bar.vertical .keybinding {
	font-size: inherit;
	padding: 0 2em;
	max-height: 100%;
}

.monaco-menu .monaco-action-bar.vertical .menu-item-check {
	font-size: inherit;
	width: 2em;
}

.monaco-menu .monaco-action-bar.vertical .action-label.separator {
	font-size: inherit;
	margin: 5px 0 !important;
	padding: 0;
	border-radius: 0;
}

.monaco-menu .monaco-action-bar.vertical .action-item.menu-header {
	flex-direction: column;
	align-items: stretch;
}

.monaco-menu .monaco-action-bar.vertical .action-item.menu-header:first-child > .action-label.separator {
	display: none;
}

.monaco-menu .monaco-action-bar.vertical .menu-header-title {
	display: flex;
	align-items: center;
	height: 20px;
	margin: 0 4px;
	padding: 0 2em;
	color: var(--vscode-descriptionForeground);
}

.monaco-menu .monaco-action-bar.vertical .menu-header-title > span {
	font-size: var(--vscode-fontSize-label2);
	font-weight: var(--vscode-fontWeight-regular);
}

.monaco-menu .monaco-action-bar.vertical .submenu-indicator {
	font-size: 60%;
	padding: 0 1.8em;
}

.monaco-menu .action-item {
	cursor: default;
}
`

// Rules that depend on a class around the menu.
MENU_CONTEXT_CSS :: `
.hc-black .context-view.monaco-menu-container,
.hc-light .context-view.monaco-menu-container {
	--vscode-context-view-menu-motion-shadow: none;
	box-shadow: none;
}

.hc-black .monaco-menu .monaco-action-bar.vertical .action-item.focused,
.hc-light .monaco-menu .monaco-action-bar.vertical .action-item.focused {
	background: none;
}

.hc-black .monaco-menu.monaco-menu .monaco-action-bar.vertical .action-item.focused > .action-menu-item,
.hc-light .monaco-menu.monaco-menu .monaco-action-bar.vertical .action-item.focused > .action-menu-item {
	outline: var(--vscode-strokeThickness, 1px) solid var(--vscode-menu-selectionBorder) !important;
	outline-offset: calc(-1 * var(--vscode-strokeThickness, 1px)) !important;
}

.hc-black .monaco-menu.monaco-menu.mouse-navigation .monaco-action-bar.vertical .action-item.focused:is(:hover, .hovered) > .action-menu-item,
.hc-light .monaco-menu.monaco-menu.mouse-navigation .monaco-action-bar.vertical .action-item.focused:is(:hover, .hovered) > .action-menu-item {
	outline-style: dashed !important;
	outline-color: var(--vscode-contrastActiveBorder, var(--vscode-menu-selectionBorder)) !important;
}

.hc-black .monaco-menu.monaco-menu.mouse-navigation .monaco-action-bar.vertical .action-item.focused > .action-menu-item:is([aria-expanded='true'], [aria-pressed='true']),
.hc-light .monaco-menu.monaco-menu.mouse-navigation .monaco-action-bar.vertical .action-item.focused > .action-menu-item:is([aria-expanded='true'], [aria-pressed='true']) {
	outline-style: solid !important;
}

.linux .monaco-menu .monaco-action-bar.vertical .action-label.separator {
	margin-left: 0;
	margin-right: 0;
}

.linux .monaco-menu .monaco-action-bar.vertical .submenu-indicator {
	height: 100%;
	mask-size: 10px 10px;
}
`

MENU_SCROLLBAR_CSS :: `
.monaco-scrollable-element > .scrollbar > .scra {
	cursor: pointer;
	font-size: 11px !important;
}

.monaco-scrollable-element > .visible {
	opacity: 1;

	background:rgba(0,0,0,0);

	transition: opacity 100ms linear;
}
.monaco-scrollable-element > .invisible {
	opacity: 0;
	pointer-events: none;
}
.monaco-scrollable-element > .invisible.fade {
	transition: opacity 800ms linear;
}

.monaco-scrollable-element > .shadow {
	position: absolute;
	display: none;
}
.monaco-scrollable-element > .shadow.top {
	display: block;
	top: 0;
	left: 3px;
	height: 3px;
	width: 100%;
}
.monaco-scrollable-element > .shadow.left {
	display: block;
	top: 3px;
	left: 0;
	height: 100%;
	width: 3px;
}
.monaco-scrollable-element > .shadow.top-left-corner {
	display: block;
	top: 0;
	left: 0;
	height: 3px;
	width: 3px;
}
.monaco-menu .action-item .monaco-submenu {
	z-index: 1;
}
`
