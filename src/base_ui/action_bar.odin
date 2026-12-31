// Ported from vscode/src/vs/base/browser/ui/actionbar/actionbar.ts (MIT)
package base_ui

import "core:slice"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_action_bar_css :: proc "contextless" () {register_widget_css("actionbar", ACTION_BAR_CSS)}

// Makes the item for an action; nil selects the default Action_View_Item.
Action_View_Item_Provider :: struct {
	data:   rawptr,
	create: proc(data: rawptr, action: ^base.Action, options: Action_View_Item_Options) -> ^Base_Action_View_Item,
}

Actions_Orientation :: enum u8 {
	Horizontal,
	Vertical,
}

Action_Trigger :: struct {
	keys:     []base.Key_Code, // default: Enter and Space
	key_down: bool, // run on key down instead of key up
}

Action_Bar_Options :: struct {
	orientation:               Actions_Orientation,
	ctx:                       rawptr, // for the actions; nil: they get an ^Action_Event_Context
	action_view_item_provider: Action_View_Item_Provider,
	action_runner:             ^base.Action_Runner, // borrowed; default: an own one
	aria_label:                string,
	aria_role:                 string,
	trigger_keys:              Action_Trigger,
	allow_context_menu:        bool,
	prevent_loop_navigation:   bool,
	focus_only_enabled_items:  bool,
	hover_delegate:            ^Hover_Delegate, // borrowed; default: an instant one
	highlight_toggled_items:   bool, // toggled primary items get a background color
}

Action_Bar :: struct {
	options:                 Action_Bar_Options, // aria_role and trigger keys are owned copies
	hover_delegate:          ^Hover_Delegate,
	owns_hover_delegate:     bool,
	action_runner:           ^base.Action_Runner,
	own_action_runner:       ^base.Action_Runner,
	action_runner_store:     base.Disposable_Store,
	ctx:                     rawptr,
	view_items:              [dynamic]^Base_Action_View_Item, // owned; read only
	previously_focused_item: int, // -1 = none
	focused_item:            int, // -1 = none
	focus_tracker:           Focus_Tracker,
	trigger_key_down:        bool,
	focusable:               bool,
	dom_node:                ^dom.Element, // retained
	actions_list:            ^dom.Element,
	on_did_blur:             base.Emitter(struct{}),
	on_did_cancel:           base.Emitter(struct{}),
	on_did_run:              base.Emitter(base.Run_Event),
	on_will_run:             base.Emitter(base.Run_Event),
	update_focus:            proc(b: ^Action_Bar, from_right: bool), // for a menu: replaces action_bar_update_focus_base
}

// Free with action_bar_destroy.
action_bar_create :: proc(container: ^dom.Element, options := Action_Bar_Options{}) -> ^Action_Bar {
	b := w_new(Action_Bar)
	action_bar_init(b, container, options)
	return b
}

// `b` must not move afterwards. End it with action_bar_deinit.
action_bar_init :: proc(b: ^Action_Bar, container: ^dom.Element, options := Action_Bar_Options{}) {
	context.allocator = ui_heap()
	b.options = options
	b.options.aria_role = w_clone(options.aria_role)
	b.options.aria_label = ""
	b.options.trigger_keys.keys = slice.clone(options.trigger_keys.keys if options.trigger_keys.keys != nil else []base.Key_Code{.Enter, .Space})
	b.ctx = options.ctx
	b.focusable = true
	b.focused_item, b.previously_focused_item = -1, -1

	b.hover_delegate = options.hover_delegate
	if b.hover_delegate == nil {
		b.hover_delegate = create_instant_hover_delegate()
		b.owns_hover_delegate = true
	}
	if options.action_runner != nil {
		b.action_runner = options.action_runner
	} else {
		b.own_action_runner = w_new(base.Action_Runner)
		b.action_runner = b.own_action_runner
	}
	forward_run_events(b)

	b.dom_node = dom.node_retain(emmet(container.doc, ".monaco-action-bar"))
	if options.orientation == .Vertical do dom.add_class(b.dom_node, "vertical")
	dom.add_listener(b.dom_node, .Key_Down, b, on_key_down)
	dom.add_listener(b.dom_node, .Key_Up, b, on_key_up)

	focus_tracker_init(&b.focus_tracker, b.dom_node)
	base.subscribe(&b.focus_tracker.on_did_blur, b, proc(data: rawptr, _: struct{}) {
		self := (^Action_Bar)(data)
		active := dom.active_element(self.dom_node.doc)
		if active == self.dom_node || !is_ancestor(active, self.dom_node) {
			self.previously_focused_item = self.focused_item
			self.focused_item = -1
			self.trigger_key_down = false
			base.fire(&self.on_did_blur, struct{}{}) // last: a listener may destroy the bar
		}
	})
	base.subscribe(&b.focus_tracker.on_did_focus, b, proc(data: rawptr, _: struct{}) {update_focused_item((^Action_Bar)(data))})

	b.actions_list = append_emmet(b.dom_node, "ul.actions-container")
	if options.highlight_toggled_items do dom.add_class(b.actions_list, "highlight-toggled")
	dom.set_attribute(b.actions_list, "role", options.aria_role if options.aria_role != "" else "toolbar")
	if options.aria_label != "" do dom.set_attribute(b.actions_list, "aria-label", options.aria_label)
	dom.append_child(container, b.dom_node)
}

action_bar_destroy :: proc(b: ^Action_Bar) {
	action_bar_deinit(b)
	w_free_later(b)
}

// The memory of `b` must stay valid until the running callbacks have returned.
action_bar_deinit :: proc(b: ^Action_Bar) {
	b.ctx = nil
	destroy_items(b)
	delete(b.view_items)
	b.view_items = nil
	focus_tracker_destroy(&b.focus_tracker)
	base.store_destroy(&b.action_runner_store)
	if b.own_action_runner != nil {
		base.action_runner_destroy(b.own_action_runner)
		w_free_later(b.own_action_runner)
	}
	b.action_runner, b.own_action_runner = nil, nil
	if b.owns_hover_delegate do scoped_hover_delegate_destroy(b.hover_delegate)
	b.hover_delegate = nil
	base.emitter_destroy(&b.on_did_blur)
	base.emitter_destroy(&b.on_did_cancel)
	base.emitter_destroy(&b.on_did_run)
	base.emitter_destroy(&b.on_will_run)
	ui_release_node(&b.dom_node)
	b.actions_list = nil
	w_delete(b.options.aria_role)
	b.options.aria_role = ""
	delete(b.options.trigger_keys.keys, ui_heap())
	b.options.trigger_keys.keys = nil
}

@(private = "file")
forward_run_events :: proc(b: ^Action_Bar) {
	context.allocator = ui_heap()
	base.store_add(&b.action_runner_store, base.subscribe(&b.action_runner.on_did_run, b, proc(data: rawptr, e: base.Run_Event) {
		base.fire(&(^Action_Bar)(data).on_did_run, e)
	}))
	base.store_add(&b.action_runner_store, base.subscribe(&b.action_runner.on_will_run, b, proc(data: rawptr, e: base.Run_Event) {
		base.fire(&(^Action_Bar)(data).on_will_run, e)
	}))
}

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	b := (^Action_Bar)(data)
	event := standard_keyboard_event(e)
	key :: proc(event: ^Standard_Keyboard_Event, code: base.Key_Code) -> bool {return standard_keyboard_event_equals(event, u32(code))}
	previous_key, next_key := base.Key_Code.Left_Arrow, base.Key_Code.Right_Arrow
	if b.options.orientation == .Vertical do previous_key, next_key = .Up_Arrow, .Down_Arrow
	focused := action_bar_view_item(b, b.focused_item)

	handled := true
	switch {
	case key(&event, previous_key): handled = action_bar_focus_previous(b)
	case key(&event, next_key): handled = action_bar_focus_next(b)
	case key(&event, .Escape) && base.emitter_has_listeners(&b.on_did_cancel): base.fire(&b.on_did_cancel, struct{}{})
	case key(&event, .Home):
		b.focused_item = len(b.view_items) - 1
		handled = action_bar_focus_next(b, true)
	case key(&event, .End):
		b.focused_item = 0
		handled = action_bar_focus_previous(b, true)
	case key(&event, .Tab) && focused != nil && focused->traps_arrow_navigation():
		handled = action_bar_focus_next(b, false, true) // Tab, so forcibly focus next #219199
	case is_trigger_key_event(b, &event):
		// Handled even if not triggered
		if b.options.trigger_keys.key_down do do_trigger(b, &event)
		else do b.trigger_key_down = true
	case: handled = false
	}
	if handled do event_helper_stop(e, true)
}

@(private = "file")
on_key_up :: proc(data: rawptr, e: ^dom.Event) {
	b := (^Action_Bar)(data)
	event := standard_keyboard_event(e)
	// Run action on Enter/Space
	if is_trigger_key_event(b, &event) {
		if !b.options.trigger_keys.key_down && b.trigger_key_down {
			b.trigger_key_down = false
			do_trigger(b, &event)
		}
		event_helper_stop(e, true)
		return
	}
	// Recompute focused item
	for keybinding in ([?]u32 {
		u32(base.Key_Code.Tab), base.KEY_MOD_SHIFT | u32(base.Key_Code.Tab), u32(base.Key_Code.Up_Arrow),
		u32(base.Key_Code.Down_Arrow), u32(base.Key_Code.Left_Arrow), u32(base.Key_Code.Right_Arrow),
	}) {
		if standard_keyboard_event_equals(&event, keybinding) {
			update_focused_item(b)
			return
		}
	}
}

@(private)
action_bar_view_item :: proc(b: ^Action_Bar, index: int) -> ^Base_Action_View_Item {
	return b.view_items[index] if index >= 0 && index < len(b.view_items) else nil
}

@(private = "file")
refresh_role :: proc(b: ^Action_Bar) {
	role := "presentation"
	if len(b.view_items) >= 1 do role = b.options.aria_role if b.options.aria_role != "" else "toolbar"
	dom.set_attribute(b.actions_list, "role", role)
}

action_bar_set_aria_label :: proc(b: ^Action_Bar, label: string) {
	w_attr(b.actions_list, "aria-label", label)
}

// Some action bars should not be focusable at times. When an action bar is not focusable make sure to make all the elements
// inside it not focusable. When an action bar is focusable again, make sure the first item can be focused.
action_bar_set_focusable :: proc(b: ^Action_Bar, focusable: bool) {
	b.focusable = focusable
	if focusable {
		for item, i in b.view_items do if item->is_enabled() && !is_item_inert(b, i) {
			item->set_focusable(true)
			return
		}
	} else {
		for item in b.view_items do item->set_focusable(false)
	}
}

// Whether the item is marked inert, such as while something covers it. It can't take focus, so keyboard navigation and the
// tab stop skip it.
@(private = "file")
is_item_inert :: proc(b: ^Action_Bar, index: int) -> bool {
	element := dom.child_at(b.actions_list, index)
	return element != nil && dom.has_attribute(element, "inert")
}

@(private = "file")
is_trigger_key_event :: proc(b: ^Action_Bar, event: ^Standard_Keyboard_Event) -> bool {
	item := action_bar_view_item(b, b.focused_item)
	has_alternative := item != nil && item->get_action_to_run(event.alt_key, event.shift_key) != item.action
	mods: u32
	if event.alt_key do mods |= base.KEY_MOD_ALT
	if event.shift_key do mods |= base.KEY_MOD_SHIFT
	for key in b.options.trigger_keys.keys {
		if standard_keyboard_event_equals(event, u32(key)) do return true
		if has_alternative && standard_keyboard_event_equals(event, u32(key) | mods) do return true
	}
	return false
}

@(private = "file")
update_focused_item :: proc(b: ^Action_Bar) {
	active := dom.active_element(b.dom_node.doc)
	index := 0
	for element := dom.first_element(b.actions_list); element != nil; element = dom.next_element(element) {
		if is_ancestor(active, element) {
			b.focused_item = index
			if item := action_bar_view_item(b, index); item != nil && item.show_hover != nil do item->show_hover()
			return
		}
		index += 1
	}
}

action_bar_set_context :: proc(b: ^Action_Bar, ctx: rawptr) {
	b.ctx = ctx
	for item in b.view_items do item->set_action_context(ctx)
}

// `runner` is borrowed.
action_bar_set_action_runner :: proc(b: ^Action_Bar, runner: ^base.Action_Runner) {
	b.action_runner = runner
	base.store_clear(&b.action_runner_store)
	if b.own_action_runner != nil && b.own_action_runner != runner {
		base.action_runner_destroy(b.own_action_runner)
		w_free_later(b.own_action_runner)
		b.own_action_runner = nil
	}
	forward_run_events(b)
	for item in b.view_items do item->set_action_runner(runner)
}

action_bar_get_container :: proc(b: ^Action_Bar) -> ^dom.Element {return b.dom_node}

// Compares ids.
action_bar_has_action :: proc(b: ^Action_Bar, action: ^base.Action) -> bool {
	for item in b.view_items do if item.action.id == action.id do return true
	return false
}

action_bar_get_action_at :: proc(b: ^Action_Bar, index: int) -> ^base.Action {
	item := action_bar_view_item(b, index)
	return item.action if item != nil else nil
}

// The action whose item contains `element`, or nil.
action_bar_get_action_of :: proc(b: ^Action_Bar, element: ^dom.Element) -> ^base.Action {
	node := element
	for node != nil && dom.parent_element(node) != b.actions_list do node = dom.parent_element(node)
	return action_bar_get_action_at(b, dom.element_index(node)) if node != nil else nil
}

action_bar_get_action :: proc {
	action_bar_get_action_at,
	action_bar_get_action_of,
}

// Adds one item per action, at the end or at `index`. The actions are borrowed and must outlive their items.
action_bar_push :: proc(b: ^Action_Bar, actions: []^base.Action, options := Action_View_Item_Options{}, index: Maybe(int) = nil) {
	context.allocator = ui_heap()
	at := index.? or_else -1
	item_options := options
	if item_options.hover_delegate == nil do item_options.hover_delegate = b.hover_delegate
	item_options.is_tab_list = b.options.aria_role == "tablist"

	for action in actions {
		element := emmet(b.dom_node.doc, "li.action-item", {"role", "presentation"})
		item: ^Base_Action_View_Item
		if p := b.options.action_view_item_provider; p.create != nil do item = p.create(p.data, action, item_options)
		if item == nil do item = action_view_item_create(b.ctx, action, item_options)

		// Prevent native context menu on actions
		if !b.options.allow_context_menu {
			dom.add_listener(element, .Contextmenu, nil, proc(data: rawptr, e: ^dom.Event) {event_helper_stop(e, true)})
		}

		item->set_action_runner(b.action_runner)
		item->set_action_context(b.ctx)
		item->render(element)

		if before := dom.child_at(b.actions_list, at) if at >= 0 else nil; before != nil {
			dom.insert_before(b.actions_list, element, before)
			inject_at(&b.view_items, min(at, len(b.view_items)), item)
			at += 1
		} else {
			dom.append_child(b.actions_list, element)
			append(&b.view_items, item)
		}
	}

	// We need to allow for the first enabled item to be focused on using tab navigation #106441
	if b.focusable {
		did_focus := false
		for item, i in b.view_items {
			// never a separator, a disabled item (if so configured) or an item that can't take focus
			focus := !did_focus && item.action.id != base.SEPARATOR_ID &&
				(item->is_enabled() || !b.options.focus_only_enabled_items) && !is_item_inert(b, i)
			item->set_focusable(focus)
			did_focus ||= focus
		}
	}

	// After a clear actions might be re-added to simply toggle some actions. We should preserve focus #97128
	if b.focused_item >= 0 do action_bar_focus_item(b, b.focused_item)
	refresh_role(b)
}

action_bar_push_one :: proc(b: ^Action_Bar, action: ^base.Action, options := Action_View_Item_Options{}, index: Maybe(int) = nil) {
	actions := [1]^base.Action{action}
	action_bar_push(b, actions[:], options, index)
}

action_bar_get_width :: proc(b: ^Action_Bar, index: int) -> f64 {
	element := dom.child_at(b.actions_list, index)
	return dom.client_width(element) if element != nil else 0
}

action_bar_get_height :: proc(b: ^Action_Bar, index: int) -> f64 {
	element := dom.child_at(b.actions_list, index)
	return dom.client_height(element) if element != nil else 0
}

// Removes and destroys the item at `index`.
action_bar_pull :: proc(b: ^Action_Bar, index: int) {
	if index < 0 || index >= len(b.view_items) do return
	element := dom.child_at(b.actions_list, index)
	if element != nil {
		dom.node_retain(element)
		dom.remove(element)
	}
	item := b.view_items[index]
	ordered_remove(&b.view_items, index)
	item->destroy()
	ui_release_node(&element)
	refresh_role(b)
}

@(private = "file")
destroy_items :: proc(b: ^Action_Bar) {
	items := b.view_items
	b.view_items = make([dynamic]^Base_Action_View_Item, ui_heap())
	for item in items do item->destroy()
	delete(items)
	dom.clear_children(b.actions_list)
}

action_bar_clear :: proc(b: ^Action_Bar) {
	if len(b.view_items) == 0 do return
	if !action_bar_is_focused(b) do b.focused_item = -1
	destroy_items(b)
	refresh_role(b)
}

action_bar_length :: proc(b: ^Action_Bar) -> int {return len(b.view_items)}
action_bar_is_empty :: proc(b: ^Action_Bar) -> bool {return len(b.view_items) == 0}

// Of the whole bar, or of one item.
action_bar_is_focused :: proc(b: ^Action_Bar, index: Maybe(int) = nil) -> bool {
	element := b.dom_node
	if i, ok := index.?; ok do element = dom.child_at(b.actions_list, i)
	return is_ancestor(dom.active_element(b.dom_node.doc), element)
}

// Focuses the item that had the focus; without one, the first enabled item if `select_first`, else the list.
action_bar_focus :: proc(b: ^Action_Bar, select_first := true) {
	if select_first && b.focused_item < 0 {
		for item, i in b.view_items do if item->is_enabled() && !is_item_inert(b, i) {
			b.focused_item = i
			break
		}
	}
	action_bar_update_focus(b, false, false, true)
}

action_bar_focus_item :: proc(b: ^Action_Bar, index: int) {
	b.focused_item = index
	action_bar_update_focus(b, false, false, true)
}

// Skips separators, items that can't take focus and, if so configured, disabled items.
@(private = "file")
skips :: proc(b: ^Action_Bar, index: int) -> bool {
	item := b.view_items[index]
	return b.options.focus_only_enabled_items && !item->is_enabled() || item.action.id == base.SEPARATOR_ID || is_item_inert(b, index)
}

action_bar_focus_next :: proc(b: ^Action_Bar, force_loop := false, force_focus := false) -> bool {
	count := len(b.view_items)
	if b.focused_item < 0 {
		if count == 0 do return false
		b.focused_item = count - 1
	} else if count <= 1 {
		return false
	}
	start := b.focused_item
	for {
		if !force_loop && b.options.prevent_loop_navigation && b.focused_item + 1 >= count {
			b.focused_item = start
			return false
		}
		b.focused_item = (b.focused_item + 1) % count
		if b.focused_item == start || !skips(b, b.focused_item) do break
	}
	action_bar_update_focus(b, false, false, force_focus)
	return true
}

action_bar_focus_previous :: proc(b: ^Action_Bar, force_loop := false) -> bool {
	count := len(b.view_items)
	if b.focused_item < 0 {
		if count == 0 do return false
		b.focused_item = 0
	} else if count <= 1 {
		return false
	}
	start := b.focused_item
	for {
		b.focused_item -= 1
		if b.focused_item < 0 {
			if !force_loop && b.options.prevent_loop_navigation {
				b.focused_item = start
				return false
			}
			b.focused_item = count - 1
		}
		if b.focused_item == start || !skips(b, b.focused_item) do break
	}
	action_bar_update_focus(b, true)
	return true
}

// Moves the DOM focus to the focused item.
action_bar_update_focus :: proc(b: ^Action_Bar, from_right := false, prevent_scroll := false, force_focus := false) {
	if b.update_focus != nil do b.update_focus(b, from_right)
	else do action_bar_update_focus_base(b, from_right, prevent_scroll, force_focus)
}

// What update_focus overrides.
action_bar_update_focus_base :: proc(b: ^Action_Bar, from_right := false, prevent_scroll := false, force_focus := false) {
	if b.focused_item < 0 do dom.focus(b.actions_list, prevent_scroll)
	if b.previously_focused_item >= 0 && b.previously_focused_item != b.focused_item {
		if previous := action_bar_view_item(b, b.previously_focused_item); previous != nil do previous->blur()
	}
	item := action_bar_view_item(b, b.focused_item)
	if item == nil do return
	can_focus := item.action.id != base.SEPARATOR_ID && (!b.options.focus_only_enabled_items || item->is_enabled())
	if !can_focus {
		dom.focus(b.actions_list, prevent_scroll)
		b.previously_focused_item = -1
		return
	}
	if force_focus || b.previously_focused_item != b.focused_item {
		b.previously_focused_item = b.focused_item
		item->focus(from_right)
	}
	if item.show_hover != nil do item->show_hover()
}

@(private = "file")
do_trigger :: proc(b: ^Action_Bar, event: ^Standard_Keyboard_Event) {
	item := action_bar_view_item(b, b.focused_item)
	if item == nil do return // nothing to focus
	event_context := Action_Event_Context{event = event.browser_event}
	action_bar_run(b, item->get_action_to_run(event.alt_key, event.shift_key), item.ctx if item.ctx != nil else rawptr(&event_context))
}

action_bar_run :: proc(b: ^Action_Bar, action: ^base.Action, ctx: rawptr = nil) {
	base.action_runner_run(b.action_runner, action, ctx)
}

// Without leading, trailing and duplicate separators. The result is allocated, the actions are not copied.
prepare_actions :: proc(actions: []^base.Action, allocator := context.allocator) -> [dynamic]^base.Action {
	out := make([dynamic]^base.Action, allocator)
	first := 0
	for first < len(actions) && actions[first].id == base.SEPARATOR_ID do first += 1
	append(&out, ..actions[first:])
	for len(out) > 0 && out[len(out) - 1].id == base.SEPARATOR_ID do pop(&out)
	found_action := false
	for k := len(out) - 1; k >= 0; k -= 1 {
		is_separator := out[k].id == base.SEPARATOR_ID
		switch {
		case is_separator && !found_action: ordered_remove(&out, k)
		case !is_separator: found_action = true
		case: found_action = false
		}
	}
	return out
}

ACTION_BAR_CSS :: `
.monaco-action-bar {
	white-space: nowrap;
	height: 100%;
}

.monaco-action-bar .actions-container {
	display: flex;
	margin: 0 auto;
	padding: 0;
	height: 100%;
	width: 100%;
	align-items: center;
}

.monaco-action-bar.vertical .actions-container {
	display: inline-block;
}

.monaco-action-bar .action-item {
	display: block;
	align-items: center;
	justify-content: center;
	cursor: pointer;
	position: relative;
}

.monaco-action-bar .action-item.disabled {
	cursor: default;
}

.monaco-action-bar .action-item .icon,
.monaco-action-bar .action-item .codicon {
	display: block;
}

.monaco-action-bar .action-item .codicon {
	display: flex;
	align-items: center;
	width: 16px;
	height: 16px;
}

.monaco-action-bar .action-label,
.monaco-action-bar .action-item .keybinding  {
	display: flex;
	font-size: 11px;
	padding: 3px;
	border-radius: var(--vscode-cornerRadius-medium);
}

.monaco-action-bar .action-item.disabled .action-label:not(.icon) ,
.monaco-action-bar .action-item.disabled .action-label:not(.icon)::before,
.monaco-action-bar .action-item.disabled .action-label:not(.icon):hover {
	color: var(--vscode-disabledForeground);
}

.monaco-action-bar .action-item.disabled .action-label.icon ,
.monaco-action-bar .action-item.disabled .action-label.icon::before,
.monaco-action-bar .action-item.disabled .action-label.icon:hover {
	opacity: 0.6;
}

.monaco-action-bar.vertical {
	text-align: left;
}

.monaco-action-bar.vertical .action-item {
	display: block;
}

.monaco-action-bar.vertical .action-item .action-label.separator {
	display: block;
	border-bottom: 1px solid var(--vscode-menu-separatorBackground, var(--vscode-disabledForeground));
	padding-top: 1px;
	margin: 4px .8em;
	width: 100%;
	height: 0;
	background-color: transparent;
}

.monaco-action-bar .action-item .action-label.separator {
	width: 1px;
	height: 16px;
	margin: 5px 4px !important;
	cursor: default;
	min-width: 1px;
	padding: 0;
	background-color: var(--vscode-disabledForeground);
}

.secondary-actions .monaco-action-bar .action-label {
	margin-left: 6px;
}

.monaco-action-bar .action-item.select-container {
	overflow: hidden;
	flex: 1;
	max-width: 170px;
	min-width: 60px;
	display: flex;
	align-items: center;
	justify-content: center;
	margin-right: 10px;
}

.monaco-action-bar .action-item.action-dropdown-item {
	display: flex;
}

.monaco-action-bar .action-item.action-dropdown-item > .action-dropdown-item-separator {
	display: flex;
	align-items: center;
	cursor: default;
}

.monaco-action-bar .action-item.action-dropdown-item > .action-dropdown-item-separator > div {
	width: 1px;
}

.monaco-action-bar .actions-container .action-item.action-dropdown-item.filled-split-button > .action-label.filled-label {
	height: auto;
	margin: 2px 0 2px 2px;
	max-width: 300px;
	padding: 0 5px;
	line-height: 22px;
	outline-offset: 1px;
	border-radius: 4px 0 0 4px;
	overflow: hidden;
	white-space: nowrap;
	text-overflow: ellipsis;
}

.monaco-action-bar .actions-container .action-item.action-dropdown-item.filled-split-button > .action-dropdown-item-separator {
	align-self: auto;
	height: 22px;
}

.monaco-action-bar .actions-container .action-item.action-dropdown-item.filled-split-button > .action-dropdown-item-separator > div {
	height: 16px;
}

.monaco-action-bar .actions-container .action-item.action-dropdown-item.filled-split-button > .monaco-dropdown .action-label.filled-label {
	width: auto;
	height: auto;
	margin: 2px 2px 2px 0;
	padding: 0 2px;
	line-height: 22px;
	outline-offset: 1px;
	border-radius: 0 4px 4px 0;
}

.monaco-action-bar .actions-container .action-item.action-dropdown-item.filled-split-button.empty > .action-label.filled-label {
	margin-right: 2px;
	border-radius: 4px;
}

.monaco-action-bar .actions-container .action-item .action-label.filled-label,
.monaco-action-bar .action-item.action-dropdown-item > :where(.action-label.filled-label) ~ .action-dropdown-item-separator {
	background-color: var(--vscode-extensionButton-background);
	border: 1px solid var(--vscode-extensionButton-border, transparent);
}

.monaco-action-bar .actions-container .action-item.action-dropdown-item > .action-label.filled-label {
	border-right-width: 0;
}

.monaco-action-bar .actions-container .action-item.action-dropdown-item > .monaco-dropdown .action-label.filled-label {
	border-left-width: 0;
	padding: 0 var(--vscode-spacing-size20);
	overflow: hidden;
}

.monaco-action-bar .action-item.action-dropdown-item > :where(.action-label.filled-label) ~ .action-dropdown-item-separator {
	align-self: stretch;
	border-left-width: 0;
	border-right-width: 0;
}

.monaco-action-bar .action-item.action-dropdown-item > :where(.action-label.filled-label) ~ .action-dropdown-item-separator > div {
	height: var(--vscode-spacing-size160);
	background-color: var(--vscode-extensionButton-separator, var(--vscode-extensionButton-border));
}

.vscode-high-contrast .monaco-action-bar .action-item.action-dropdown-item > :where(.action-label.filled-label) ~ .action-dropdown-item-separator > div {
	background-color: var(--vscode-button-border);
}

.monaco-action-bar .actions-container .action-item.action-dropdown-item.empty > .action-label.filled-label {
	border-right-width: 1px;
}

.monaco-action-bar .action-item.action-dropdown-item.empty > :where(.action-label.filled-label) ~ .action-dropdown-item-separator {
	display: none;
}

.monaco-action-bar .actions-container .action-item .action-label.filled-label {
	color: var(--vscode-extensionButton-foreground);
}

.monaco-action-bar .actions-container .action-item:not(.disabled) .action-label.filled-label:hover {
	background-color: var(--vscode-extensionButton-hoverBackground);
}

.monaco-action-bar .actions-container .action-item .action-label.filled-label.prominent,
.monaco-action-bar .action-item.action-dropdown-item > :where(.action-label.filled-label) ~ .action-dropdown-item-separator.prominent {
	background-color: var(--vscode-extensionButton-prominentBackground);
}

.monaco-action-bar .actions-container .action-item .action-label.filled-label.prominent {
	color: var(--vscode-extensionButton-prominentForeground) !important;
}

.monaco-action-bar .actions-container .action-item.action-item:not(.disabled) .action-label.filled-label.prominent:hover {
	background-color: var(--vscode-extensionButton-prominentHoverBackground);
}
`
