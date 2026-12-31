// Ported from vscode/src/vs/base/browser/ui/toolbar/{toolbar.ts,toolbar.css} (MIT)
package base_ui

import "core:fmt"
import "core:slice"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_tool_bar_css :: proc "contextless" () {register_widget_css("toolbar", TOOL_BAR_CSS)}

@(private = "file")
ACTION_MIN_WIDTH :: 20.0 // the codicon
@(private = "file")
ACTION_PADDING :: 4.0
@(private = "file")
ACTION_MIN_WIDTH_VAR :: "--vscode-toolbar-action-min-width"

Tool_Bar_Responsive_Kind :: enum u8 {
	Last, // only the last item shrinks
	All, // all items shrink equally
}

// Moves primary actions that do not fit into the overflow menu. The callbacks get `data`; all are optional.
Tool_Bar_Responsive_Behavior :: struct {
	enabled:              bool,
	kind:                 Tool_Bar_Responsive_Kind,
	min_items:            Maybe(int), // the number of items that are always visible
	overflow_from_start:  bool, // with .All: from which end actions go away; they come back in reverse order
	data:                 rawptr,
	// With .All and without positive min_items: whether an action goes away after all others and comes back before them. Then
	// separators show only between visible actions and never next to the overflow menu.
	overflows_last:       proc(data: rawptr, action: ^base.Action) -> bool,
	action_min_width:     Maybe(f64), // 20
	get_action_min_width: proc(data: rawptr, action: ^base.Action) -> Maybe(f64),
	allow_overflow:       proc(data: rawptr) -> bool, // default: yes
	// Another action to show in the overflow menu, or nil. Borrowed while it is in the menu. `get_anchor` gives the element of
	// the menu button, or nil.
	get_overflow_action:  proc(data: rawptr, action: ^base.Action, tool_bar: ^Tool_Bar, get_anchor: proc(t: ^Tool_Bar) -> ^dom.Element) -> ^base.Action,
	observed_element:     ^dom.Element, // whose size matters; default: the tool bar
	get_available_width:  proc(data: rawptr) -> f64,
	// Sets a minimum width on the tool bar and its container so that min_items always fit. When false, the layout around it may
	// make it narrower, and then those items overflow too.
	reserve_min_width:    Maybe(bool), // true
}

// Strings are copied. The callbacks get `data` and are optional.
Tool_Bar_Options :: struct {
	orientation:                     Actions_Orientation,
	action_view_item_provider:       Action_View_Item_Provider,
	aria_label:                      string,
	data:                            rawptr,
	get_key_binding:                 proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding,
	// The index among the primary actions where the menu button goes. Default: after all of them
	get_secondary_actions_position:  proc(data: rawptr, primary_actions: []^base.Action) -> int,
	action_runner:                   ^base.Action_Runner,
	toggle_menu_title:               string, // default: "More Actions..."
	anchor_alignment_provider:       proc(data: rawptr) -> base.Anchor_Alignment,
	dropdown_menu_class_name:        string,
	dropdown_menu_close_animation:   Maybe(Context_View_Close_Animation),
	render_dropdown_as_child_element: bool,
	render_dropdown_as_popover:      Host_As_Popover,
	more_icon:                       Maybe(base.Theme_Icon),
	allow_context_menu:              bool,
	focus_only_enabled_items:        bool,
	hover_delegate:                  ^Hover_Delegate, // default: an instant one
	trailing_separator:              bool,
	highlight_toggled_items:         bool, // toggled primary items get a background color
	icon:                            Maybe(bool), // true
	label:                           bool,
	responsive_behavior:             Tool_Bar_Responsive_Behavior,
}

@(private = "file")
Tracked_Dropdown :: struct {
	tool_bar: ^Tool_Bar,
	item:     ^Dropdown_Menu_Action_View_Item,
	visible:  bool,
	listener: base.Disposable,
}

@(private = "file")
Pending_Update :: struct {
	data:    rawptr,
	run:     proc(data: rawptr),
	dispose: proc(data: rawptr),
}

// An action bar for primary actions with a menu for the secondary ones.
Tool_Bar :: struct {
	options:                          Tool_Bar_Options,
	action_bar:                       ^Action_Bar,
	owned_hover_delegate:             ^Hover_Delegate,
	context_menu_provider:            Context_Menu_Provider,
	container:                        ^dom.Element, // retained
	element:                          ^dom.Element, // retained
	toggle_menu_action:               ^base.Action,
	toggle_menu_item:                 ^Dropdown_Menu_Action_View_Item,
	menu_actions:                     [dynamic]^base.Action, // of toggle_menu_action
	menu_separators:                  [dynamic]^base.Action, // made for menu_actions
	trailing_separator:               ^base.Action,
	on_did_change_dropdown_visibility: base.Emitter(bool),
	original_primary_actions:         []^base.Action, // owned slices, borrowed actions
	original_secondary_actions:       []^base.Action,
	hidden_actions:                   [dynamic]^base.Action,
	min_items_width:                  f64,
	element_min_width:                f64,
	dropdowns:                        [dynamic]rawptr, // ^Tracked_Dropdown
	pending_update:                   Maybe(Pending_Update),
	pending_timer:                    base.Timer,
	resize_observer:                  ^dom.Resize_Observer,
	// The actions that items were made for, where they render another action, such as a picker. Such an item still counts for the
	// positions of the actions after it.
	view_item_source_actions:         map[^Base_Action_View_Item]^base.Action,
}

TOGGLE_MENU_ACTION_ID :: "toolbar.toggle.more"

// Free with tool_bar_destroy.
tool_bar_create :: proc(container: ^dom.Element, context_menu_provider: Context_Menu_Provider, options := Tool_Bar_Options{}) -> ^Tool_Bar {
	context.allocator = ui_heap()
	t := w_new(Tool_Bar)
	t.options = options
	t.options.dropdown_menu_class_name = w_clone(options.dropdown_menu_class_name)
	t.options.aria_label, t.options.toggle_menu_title = "", ""
	t.context_menu_provider = context_menu_provider
	t.container = dom.node_retain(container)
	for list in ([?]^[dynamic]^base.Action{&t.menu_actions, &t.menu_separators, &t.hidden_actions}) do list.allocator = ui_heap()
	t.dropdowns.allocator = ui_heap()
	t.view_item_source_actions.allocator = ui_heap()
	if options.hover_delegate == nil {
		t.owned_hover_delegate = create_instant_hover_delegate()
		t.options.hover_delegate = t.owned_hover_delegate
	}
	t.toggle_menu_action = base.to_action({
		id = TOGGLE_MENU_ACTION_ID,
		label = options.toggle_menu_title if options.toggle_menu_title != "" else "More Actions...",
		data = t,
		callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			if item := (^Tool_Bar)(data).toggle_menu_item; item != nil do dropdown_menu_action_view_item_show(item)
			return nil
		},
	})

	t.element = dom.node_retain(append_emmet(container, ".monaco-toolbar"))
	t.action_bar = action_bar_create(t.element, {
		orientation = options.orientation,
		aria_label = options.aria_label,
		action_runner = options.action_runner,
		allow_context_menu = options.allow_context_menu,
		focus_only_enabled_items = options.focus_only_enabled_items,
		highlight_toggled_items = options.highlight_toggled_items,
		hover_delegate = t.options.hover_delegate,
		action_view_item_provider = {t, create_view_item},
	})

	r := &t.options.responsive_behavior
	if r.enabled {
		dom.add_class(t.element, "responsive", "responsive-all" if r.kind == .All else "responsive-last")
		dom.style_set_property(t.element, ACTION_MIN_WIDTH_VAR, px(configured_min_width(t, nil)))
		t.resize_observer = dom.resize_observer_create(container.doc, t, proc(data: rawptr, _: []dom.Resize_Entry) {
			self := (^Tool_Bar)(data)
			update_actions(self, available_width(self))
		})
		dom.resize_observe(t.resize_observer, r.observed_element if r.observed_element != nil else t.element)
	}
	return t
}

tool_bar_destroy :: proc(t: ^Tool_Bar) {
	context.allocator = ui_heap()
	drop_pending(t)
	if t.resize_observer != nil do dom.resize_observer_destroy(t.resize_observer)
	t.resize_observer = nil
	clear_bar(t)
	drop_pending(t)
	action_bar_destroy(t.action_bar)
	if t.owned_hover_delegate != nil do scoped_hover_delegate_destroy(t.owned_hover_delegate)
	w_destroy_action_later(t.toggle_menu_action)
	base.emitter_destroy(&t.on_did_change_dropdown_visibility)
	delete(t.original_primary_actions)
	delete(t.original_secondary_actions)
	delete(t.menu_actions)
	delete(t.menu_separators)
	delete(t.hidden_actions)
	delete(t.dropdowns)
	delete(t.view_item_source_actions)
	w_delete(t.options.dropdown_menu_class_name)
	ui_release_node(&t.element)
	dom.node_release(t.container)
	w_free_later(t)
}

@(private = "file")
px :: proc(value: f64) -> string {return fmt.tprintf("%vpx", value)}

@(private = "file")
menu_item_options :: proc(t: ^Tool_Bar, class_names: string, is_menu: bool) -> Dropdown_Menu_Action_View_Item_Options {
	o := Dropdown_Menu_Action_View_Item_Options {
		action_view_item_provider = t.options.action_view_item_provider,
		action_runner = t.action_bar.action_runner if t.action_bar != nil else t.options.action_runner,
		data = t.options.data,
		keybinding_provider = t.options.get_key_binding,
		class_names = class_names,
		menu_class_name = t.options.dropdown_menu_class_name,
		close_animation = t.options.dropdown_menu_close_animation,
		anchor_alignment_provider = t.options.anchor_alignment_provider,
		menu_as_child = t.options.render_dropdown_as_child_element,
		menu_as_popover = t.options.render_dropdown_as_popover,
	}
	o.is_menu = is_menu
	o.hover_delegate = t.options.hover_delegate
	return o
}

@(private = "file")
create_view_item :: proc(data: rawptr, action: ^base.Action, options: Action_View_Item_Options) -> ^Base_Action_View_Item {
	t := (^Tool_Bar)(data)
	if action.id == TOGGLE_MENU_ACTION_ID {
		icon := t.options.more_icon.? or_else base.CODICON_TOOL_BAR_MORE
		item := dropdown_menu_action_view_item_create(
			action,
			Action_Provider{t, proc(data: rawptr) -> []^base.Action {return (^Tool_Bar)(data).menu_actions[:]}},
			t.context_menu_provider,
			menu_item_options(t, base.theme_icon_as_class_name(icon, context.temp_allocator), true),
		)
		t.toggle_menu_item = item
		track_dropdown(t, item)
		return item
	}
	if p := t.options.action_view_item_provider; p.create != nil {
		if item := p.create(p.data, action, options); item != nil {
			if item.action != action do t.view_item_source_actions[item] = action
			if item.as_dropdown != nil do track_dropdown(t, item.as_dropdown)
			return item
		}
	}
	if action.kind == .Submenu {
		item := dropdown_menu_action_view_item_create(action, action.actions, t.context_menu_provider, menu_item_options(t, action.class, false))
		track_dropdown(t, item)
		return item
	}
	return nil
}

// Borrowed; nil sets an own one.
tool_bar_set_action_runner :: proc(t: ^Tool_Bar, runner: ^base.Action_Runner) {action_bar_set_action_runner(t.action_bar, runner)}
tool_bar_get_action_runner :: proc(t: ^Tool_Bar) -> ^base.Action_Runner {return t.action_bar.action_runner}
tool_bar_set_context :: proc(t: ^Tool_Bar, ctx: rawptr) {action_bar_set_context(t.action_bar, ctx)}
tool_bar_get_element :: proc(t: ^Tool_Bar) -> ^dom.Element {return t.element}

// Focuses the item at `index`, or the first item.
tool_bar_focus :: proc(t: ^Tool_Bar, index: Maybe(int) = nil) {
	if i, ok := index.?; ok do action_bar_focus_item(t.action_bar, i)
	else do action_bar_focus(t.action_bar)
}

tool_bar_set_focusable :: proc(t: ^Tool_Bar, focusable: bool) {action_bar_set_focusable(t.action_bar, focusable)}

tool_bar_get_items_width :: proc(t: ^Tool_Bar) -> (width: f64) {
	for i in 0 ..< action_bar_length(t.action_bar) do width += action_bar_get_width(t.action_bar, i)
	return
}

tool_bar_get_item_action_at :: proc(t: ^Tool_Bar, index: int) -> ^base.Action {return action_bar_get_action_at(t.action_bar, index)}
tool_bar_get_item_action_of :: proc(t: ^Tool_Bar, element: ^dom.Element) -> ^base.Action {return action_bar_get_action_of(t.action_bar, element)}
tool_bar_get_item_action :: proc {
	tool_bar_get_item_action_at,
	tool_bar_get_item_action_of,
}
tool_bar_get_item_width :: proc(t: ^Tool_Bar, index: int) -> f64 {return action_bar_get_width(t.action_bar, index)}
tool_bar_get_item_element :: proc(t: ^Tool_Bar, index: int) -> ^dom.Element {
	return dom.child_at(t.action_bar.actions_list, index) if index >= 0 else nil
}
tool_bar_get_item_view_item :: proc(t: ^Tool_Bar, index: int) -> ^Base_Action_View_Item {return action_bar_view_item(t.action_bar, index)}
tool_bar_get_items_length :: proc(t: ^Tool_Bar) -> int {return action_bar_length(t.action_bar)}

// Also finds primary actions that are in the overflow menu for now.
tool_bar_has_primary_action :: proc(t: ^Tool_Bar, id: string) -> bool {
	for a in t.original_primary_actions do if a.id == id do return true
	return false
}

// Also finds the actions of primary submenus, which show as dropdowns.
tool_bar_has_primary_or_submenu_action :: proc(t: ^Tool_Bar, id: string) -> bool {
	for a in t.original_primary_actions {
		if a.id == id do return true
		if a.kind == .Submenu do for child in a.actions do if child.id == id do return true
	}
	return false
}

tool_bar_has_overflow :: proc(t: ^Tool_Bar) -> bool {return action_bar_has_action(t.action_bar, t.toggle_menu_action)}
tool_bar_set_aria_label :: proc(t: ^Tool_Bar, label: string) {action_bar_set_aria_label(t.action_bar, label)}
tool_bar_is_empty :: proc(t: ^Tool_Bar) -> bool {return action_bar_is_empty(t.action_bar)}

// Decides again which items are visible. Call it when items changed their size without the tool bar knowing, for example with
// a new label.
tool_bar_relayout :: proc(t: ^Tool_Bar) {
	if !t.options.responsive_behavior.enabled do return
	// What the items need can change too, such as a trailing separator that is hidden or shown.
	reserve_responsive_min_width(t)
	update_actions(t, available_width(t))
}

// ---- dropdowns ----

@(private = "file")
track_dropdown :: proc(t: ^Tool_Bar, item: ^Dropdown_Menu_Action_View_Item) {
	d := w_new(Tracked_Dropdown)
	d.tool_bar, d.item = t, item
	d.listener = base.subscribe(&item.on_did_change_visibility, d, proc(data: rawptr, visible: bool) {
		self := (^Tracked_Dropdown)(data)
		tool_bar := self.tool_bar
		base.fire(&tool_bar.on_did_change_dropdown_visibility, visible)
		// A listener may have replaced the items.
		for other in tool_bar.dropdowns do if other == data do set_dropdown_visible(self, visible)
	})
	append(&t.dropdowns, d)
}

@(private = "file")
untrack_dropdown :: proc(t: ^Tool_Bar, item: ^Base_Action_View_Item) {
	for p, i in t.dropdowns {
		d := (^Tracked_Dropdown)(p)
		if d.item != item.as_dropdown do continue
		ordered_remove(&t.dropdowns, i)
		base.dispose(&d.listener)
		set_dropdown_visible(d, false)
		w_free_later(d)
		return
	}
}

@(private = "file")
any_dropdown_visible :: proc(t: ^Tool_Bar) -> bool {
	for p in t.dropdowns do if (^Tracked_Dropdown)(p).visible do return true
	return false
}

@(private = "file")
set_dropdown_visible :: proc(d: ^Tracked_Dropdown, visible: bool) {
	was := d.visible
	d.visible = visible
	t := d.tool_bar
	if visible || !was || t.pending_update == nil || any_dropdown_visible(t) do return
	// After the menu has finished closing and returned the focus
	base.clear_timeout(t.pending_timer)
	t.pending_timer = base.set_timeout(0, t, proc(data: rawptr) {
		self := (^Tool_Bar)(data)
		self.pending_timer = 0
		if any_dropdown_visible(self) do return
		update, ok := self.pending_update.?
		self.pending_update = nil
		if ok do update.run(update.data)
	})
}

@(private = "file")
drop_pending :: proc(t: ^Tool_Bar) {
	base.clear_timeout(t.pending_timer)
	t.pending_timer = 0
	if update, ok := t.pending_update.?; ok {
		t.pending_update = nil
		if update.dispose != nil do update.dispose(update.data)
	}
}

// Runs `update` now, or once no dropdown of this tool bar is open any more: replacing the items while one is open would destroy
// it and close its menu. Only the latest update is kept; `dispose` frees the data of one that never runs.
tool_bar_update_when_dropdowns_closed :: proc(t: ^Tool_Bar, data: rawptr, update: proc(data: rawptr), dispose: proc(data: rawptr) = nil) {
	drop_pending(t)
	if any_dropdown_visible(t) do t.pending_update = Pending_Update{data, update, dispose}
	else do update(data)
}

@(private = "file")
New_Actions :: struct {
	tool_bar:           ^Tool_Bar,
	primary, secondary: []^base.Action,
}

// The actions are borrowed as long as they are set. The slices are copied.
tool_bar_set_actions :: proc(t: ^Tool_Bar, primary_actions: []^base.Action, secondary_actions: []^base.Action = nil) {
	n := w_new(New_Actions)
	n^ = {t, slice.clone(primary_actions, ui_heap()), slice.clone(secondary_actions, ui_heap())}
	tool_bar_update_when_dropdowns_closed(t, n, proc(data: rawptr) {
		self := (^New_Actions)(data)
		do_set_actions(self.tool_bar, self.primary, self.secondary)
		free(self, ui_heap())
	}, proc(data: rawptr) {
		self := (^New_Actions)(data)
		delete(self.primary, ui_heap())
		delete(self.secondary, ui_heap())
		free(self, ui_heap())
	})
}

// Takes over the slices.
@(private = "file")
do_set_actions :: proc(t: ^Tool_Bar, primary, secondary: []^base.Action) {
	context.allocator = ui_heap()
	clear_bar(t)
	delete(t.original_primary_actions)
	delete(t.original_secondary_actions)
	t.original_primary_actions, t.original_secondary_actions = primary, secondary

	actions := make([dynamic]^base.Action, context.temp_allocator)
	append(&actions, ..primary)
	// The button for the secondary actions
	if len(secondary) > 0 {
		append(&t.menu_actions, ..secondary)
		inject_at(&actions, secondary_actions_position(t, primary), t.toggle_menu_action)
	}
	if len(actions) > 0 && t.options.trailing_separator {
		t.trailing_separator = base.separator_create()
		append(&actions, t.trailing_separator)
	}
	for action in actions do push_action(t, action)

	update_overflow_class_name(t)
	apply_responsive_min_widths(t)
	if t.options.responsive_behavior.enabled {
		clear(&t.hidden_actions)
		reserve_responsive_min_width(t)
		update_actions(t, available_width(t))
	}
}

@(private = "file")
push_action :: proc(t: ^Tool_Bar, action: ^base.Action, index: Maybe(int) = nil) {
	keybinding := ""
	if t.options.get_key_binding != nil {
		if key := t.options.get_key_binding(t.options.data, action); key != nil do keybinding = key.get_label(key.data, context.temp_allocator).? or_else ""
	}
	action_bar_push_one(t.action_bar, action, {icon = t.options.icon.? or_else true, label = t.options.label, keybinding = keybinding}, index)
}

@(private = "file")
pull_action :: proc(t: ^Tool_Bar, index: int) {
	if item := action_bar_view_item(t.action_bar, index); item != nil {
		if item.as_dropdown != nil do untrack_dropdown(t, item)
		if t.toggle_menu_item != nil && item.as_dropdown == t.toggle_menu_item do t.toggle_menu_item = nil
		delete_key(&t.view_item_source_actions, item)
	}
	action_bar_pull(t.action_bar, index)
}

@(private = "file")
clear_bar :: proc(t: ^Tool_Bar) {
	t.toggle_menu_item = nil
	for len(t.dropdowns) > 0 do untrack_dropdown(t, (^Tracked_Dropdown)(t.dropdowns[len(t.dropdowns) - 1]).item)
	action_bar_clear(t.action_bar)
	clear(&t.view_item_source_actions)
	set_menu_actions(t, nil)
	if t.trailing_separator != nil do w_destroy_action_later(t.trailing_separator)
	t.trailing_separator = nil
}

// Old separators go away now: open menus have their own list, but point to them, so they stay until no menu is open.
@(private = "file")
set_menu_actions :: proc(t: ^Tool_Bar, actions: []^base.Action) {
	clear(&t.menu_actions)
	append(&t.menu_actions, ..actions)
	if any_dropdown_visible(t) do return
	kept := 0
	for separator in t.menu_separators {
		if slice.contains(t.menu_actions[:], separator) {
			t.menu_separators[kept] = separator
			kept += 1
		} else do w_destroy_action_later(separator)
	}
	resize(&t.menu_separators, kept)
}

@(private = "file")
update_overflow_class_name :: proc(t: ^Tool_Bar) {
	dom.toggle_class(t.action_bar.dom_node, "has-overflow", tool_bar_has_overflow(t))
}

// ---- positions ----

@(private = "file")
is_primary :: proc(t: ^Tool_Bar, action: ^base.Action) -> bool {return slice.contains(t.original_primary_actions, action)}

@(private = "file")
index_of_item :: proc(t: ^Tool_Bar, action: ^base.Action) -> int {
	for item, i in t.action_bar.view_items do if item.action == action do return i
	return -1
}

@(private = "file")
secondary_actions_position :: proc(t: ^Tool_Bar, primary: []^base.Action) -> int {
	if t.options.get_secondary_actions_position == nil do return len(primary)
	return clamp(t.options.get_secondary_actions_position(t.options.data, primary), 0, len(primary))
}

@(private = "file")
rendered_primary_count_before :: proc(t: ^Tool_Bar, position: int) -> (count: int) {
	for action in t.original_primary_actions[:position] {
		for item in t.action_bar.view_items {
			source := t.view_item_source_actions[item] or_else item.action
			if source == action {
				count += 1
				break
			}
		}
	}
	return
}

@(private = "file")
toggle_menu_insertion_index :: proc(t: ^Tool_Bar) -> int {
	return rendered_primary_count_before(t, secondary_actions_position(t, t.original_primary_actions))
}

@(private = "file")
primary_insertion_index :: proc(t: ^Tool_Bar, action: ^base.Action) -> int {
	position, found := slice.linear_search(t.original_primary_actions, action)
	if !found do return action_bar_length(t.action_bar)
	index := rendered_primary_count_before(t, position)
	if tool_bar_has_overflow(t) && secondary_actions_position(t, t.original_primary_actions) <= position do index += 1
	return index
}

// ---- widths ----

// `action` nil: the default of the bar
@(private = "file")
configured_min_width :: proc(t: ^Tool_Bar, action: ^base.Action) -> f64 {
	if action != nil && action.id == TOGGLE_MENU_ACTION_ID do return ACTION_MIN_WIDTH
	r := &t.options.responsive_behavior
	if r.get_action_min_width != nil {
		if width, ok := r.get_action_min_width(r.data, action if action != nil else t.toggle_menu_action).?; ok do return width
	}
	return r.action_min_width.? or_else ACTION_MIN_WIDTH
}

@(private = "file")
action_min_width :: proc(t: ^Tool_Bar, action: ^base.Action) -> f64 {return configured_min_width(t, action) + ACTION_PADDING}

@(private = "file")
available_width :: proc(t: ^Tool_Bar) -> f64 {
	r := &t.options.responsive_behavior
	return r.get_available_width(r.data) if r.get_available_width != nil else dom.get_bounding_client_rect(t.element).w
}

@(private = "file")
reserve_min_width :: proc(t: ^Tool_Bar, width: f64) {
	if !(t.options.responsive_behavior.reserve_min_width.? or_else true) do return
	t.element_min_width = width
	dom.style_set_px(t.container, .Min_Width, width)
	dom.style_set_px(t.element, .Min_Width, width)
}

@(private = "file")
overflow_from_start :: proc(t: ^Tool_Bar) -> bool {
	r := &t.options.responsive_behavior
	return r.kind == .All && r.overflow_from_start
}

@(private = "file")
reserve_responsive_min_width :: proc(t: ^Tool_Bar) {
	r := &t.options.responsive_behavior
	if !r.enabled do return
	primary := t.original_primary_actions
	count, has_min_items := r.min_items.?
	if !has_min_items {
		t.min_items_width = 0
		reserve_min_width(t, action_min_width(t, primary[0]) if len(primary) > 0 else ACTION_MIN_WIDTH + ACTION_PADDING)
		return
	}
	required := primary[max(0, len(primary) - count):] if overflow_from_start(t) else primary[:clamp(count, 0, len(primary))]
	width := 0.0
	for action in required do width += action_min_width(t, action)
	// The overflow menu
	if len(t.original_secondary_actions) > 0 || count < len(primary) do width += ACTION_MIN_WIDTH + ACTION_PADDING
	// The trailing separator takes nothing while hidden, for example by the styles of its container.
	if t.options.trailing_separator && !tool_bar_is_empty(t) {
		index := action_bar_length(t.action_bar) - 1
		if is_shown(t, index) do width += action_bar_get_width(t.action_bar, index) + ACTION_PADDING
	}
	t.min_items_width = width
	reserve_min_width(t, width)
}

@(private = "file")
is_shown :: proc(t: ^Tool_Bar, index: int) -> bool {
	element := tool_bar_get_item_element(t, index)
	return element == nil || dom.computed_style(element).display != .None
}

@(private = "file")
unshrunk_item_width :: proc(t: ^Tool_Bar, index: int) -> f64 {
	element := tool_bar_get_item_element(t, index)
	if element == nil do return 0
	flex_shrink, min_width := dom.style_get(element, .Flex_Shrink), dom.style_get(element, .Min_Width)
	dom.style_set(element, .Flex_Shrink, "0")
	if min_width == "" do dom.style_set(element, .Min_Width, "0")
	width := action_bar_get_width(t.action_bar, index)
	w_style(element, .Flex_Shrink, flex_shrink)
	w_style(element, .Min_Width, min_width)
	return width
}

@(private = "file")
apply_responsive_min_widths :: proc(t: ^Tool_Bar) {
	r := &t.options.responsive_behavior
	if !r.enabled do return
	count := action_bar_length(t.action_bar)
	if r.kind == .Last {
		shrinkable := -1
		for i := count - 1; i >= 0; i -= 1 {
			action := action_bar_get_action_at(t.action_bar, i)
			if action != nil && action.kind != .Separator && is_primary(t, action) {
				shrinkable = i
				break
			}
		}
		i := 0
		for el := dom.first_element(t.action_bar.actions_list); el != nil; el = dom.next_element(el) {
			dom.toggle_class(el, "toolbar-shrinkable-item", i == shrinkable)
			i += 1
		}
		width := px(configured_min_width(t, action_bar_get_action_at(t.action_bar, shrinkable) if shrinkable >= 0 else nil))
		if dom.style_get_property(t.element, ACTION_MIN_WIDTH_VAR) != width do dom.style_set_property(t.element, ACTION_MIN_WIDTH_VAR, width)
		return
	}
	for i in 0 ..< count {
		el := tool_bar_get_item_element(t, i)
		if el == nil do continue
		action := action_bar_get_action_at(t.action_bar, i)
		is_separator := action != nil && action.kind == .Separator
		if is_separator do dom.style_set(el, .Flex_Shrink, "0")
		width := "0px" if is_separator else px(configured_min_width(t, action))
		if dom.style_get(el, .Min_Width) != width do dom.style_set(el, .Min_Width, width)
	}
}

// ---- overflow with priorities ----

@(private = "file")
prioritizes_overflow :: proc(t: ^Tool_Bar) -> bool {
	r := &t.options.responsive_behavior
	if r.kind != .All || r.overflows_last == nil || (r.min_items.? or_else 0) > 0 do return false
	for action in t.original_primary_actions do if action.kind != .Separator && r.overflows_last(r.data, action) do return true
	return false
}

@(private = "file")
overflows_last :: proc(t: ^Tool_Bar, action: ^base.Action) -> bool {
	r := &t.options.responsive_behavior
	return action != nil && r.overflows_last != nil && r.overflows_last(r.data, action) && prioritizes_overflow(t)
}

// The separators of the primary actions that show when the given actions are hidden: those with a visible action on both sides
// that are not next to the overflow menu, if it shows.
@(private = "file")
shown_separators :: proc(t: ^Tool_Bar, hidden: []^base.Action, toggle_menu_shown: bool) -> []^base.Action {
	shown := make([dynamic]^base.Action, context.temp_allocator)
	toggle_position := secondary_actions_position(t, t.original_primary_actions) if toggle_menu_shown else -1
	pending: ^base.Action
	visible_before := false
	for action, position in t.original_primary_actions {
		if position == toggle_position do pending, visible_before = nil, false
		if action.kind == .Separator {
			if !visible_before do pending = nil
			else if pending == nil do pending = action
			continue
		}
		index := index_of_item(t, action)
		if slice.contains(hidden, action) || index >= 0 && !is_shown(t, index) do continue
		if pending != nil do append(&shown, pending)
		pending, visible_before = nil, true
	}
	return shown[:]
}

@(private = "file")
update_separator_visibility :: proc(t: ^Tool_Bar) {
	shown: []^base.Action
	computed := false
	for i in 0 ..< action_bar_length(t.action_bar) {
		action := action_bar_get_action_at(t.action_bar, i)
		if action == nil || action.kind != .Separator || !is_primary(t, action) do continue
		if !computed do shown = shown_separators(t, t.hidden_actions[:], tool_bar_has_overflow(t)) // reads the style of every action
		computed = true
		if el := tool_bar_get_item_element(t, i); el != nil do w_style(el, .Display, "" if slice.contains(shown, action) else "none")
	}
}

@(private = "file")
separator_width :: proc(t: ^Tool_Bar, index: int) -> f64 {
	el := tool_bar_get_item_element(t, index)
	if el == nil do return 0
	display := dom.style_get(el, .Display)
	dom.style_remove(el, .Display)
	width := action_bar_get_width(t.action_bar, index) + ACTION_PADDING if is_shown(t, index) else 0
	w_style(el, .Display, display)
	return width
}

// ---- fitting ----

@(private = "file")
visible_primary_indexes :: proc(t: ^Tool_Bar) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	for i in 0 ..< action_bar_length(t.action_bar) {
		action := action_bar_get_action_at(t.action_bar, i)
		if action != nil && is_primary(t, action) && is_shown(t, i) do append(&out, i)
	}
	return out[:]
}

@(private = "file")
visible_primary_count :: proc(t: ^Tool_Bar) -> (count: int) {
	for i in visible_primary_indexes(t) do if action_bar_get_action_at(t.action_bar, i).kind != .Separator do count += 1
	return
}

@(private = "file")
actions_to_hide :: proc(t: ^Tool_Bar) -> []^base.Action {
	out := make([dynamic]^base.Action, context.temp_allocator)
	from_start := overflow_from_start(t)
	indexes := visible_primary_indexes(t)
	if !from_start do slice.reverse(indexes)
	by_priority := prioritizes_overflow(t)
	first, chosen := -1, -1
	for i in indexes {
		action := action_bar_get_action_at(t.action_bar, i)
		if action.kind == .Separator do continue
		if first < 0 do first = i
		if !by_priority || !overflows_last(t, action) {
			chosen = i
			break
		}
	}
	if chosen < 0 do chosen = first
	if chosen < 0 do return nil
	if by_priority {
		append(&out, action_bar_get_action_at(t.action_bar, chosen))
		return out[:]
	}
	// The separators next to it go too.
	low, high := chosen, chosen
	step := 1 if from_start else -1
	for i := chosen + step; i >= 0 && i < action_bar_length(t.action_bar); i += step {
		action := action_bar_get_action_at(t.action_bar, i)
		if action.kind != .Separator || !is_primary(t, action) || !is_shown(t, i) do break
		low, high = min(low, i), max(high, i)
	}
	for i in low ..= high do append(&out, action_bar_get_action_at(t.action_bar, i))
	return out[:]
}

@(private = "file")
actions_to_restore :: proc(t: ^Tool_Bar) -> []^base.Action {
	hidden := slice.clone(t.hidden_actions[:], context.temp_allocator)
	count := len(hidden)
	if count == 0 do return nil
	from_start := overflow_from_start(t)
	if prioritizes_overflow(t) {
		for action, i in hidden do if overflows_last(t, action) do return hidden[i:i + 1]
		return hidden[count - 1:] if from_start else hidden[:1]
	}
	if from_start {
		start := count - 1
		for start > 0 && hidden[start].kind == .Separator do start -= 1
		return hidden[start:]
	}
	end := 0
	for end < count - 1 && hidden[end].kind == .Separator do end += 1
	return hidden[:end + 1]
}

@(private = "file")
bar_min_width :: proc(t: ^Tool_Bar) -> (width: f64) {
	if t.options.responsive_behavior.kind == .Last {
		indexes := visible_primary_indexes(t)
		if tool_bar_has_overflow(t) do width += ACTION_MIN_WIDTH + ACTION_PADDING
		for index, position in indexes {
			if position < len(indexes) - 1 do width += action_bar_get_width(t.action_bar, index) + ACTION_PADDING
			else do width += action_min_width(t, action_bar_get_action_at(t.action_bar, index)) // the item that shrinks
		}
		return
	}
	for i in 0 ..< action_bar_length(t.action_bar) do if is_shown(t, i) {
		action := action_bar_get_action_at(t.action_bar, i)
		width += action_bar_get_width(t.action_bar, i) + ACTION_PADDING if action.kind == .Separator else action_min_width(t, action)
	}
	return
}

@(private = "file")
projected_bar_min_width :: proc(t: ^Tool_Bar, to_add: []^base.Action, keep_toggle: bool) -> (width: f64) {
	for action in to_add do width += action_min_width(t, action)
	if keep_toggle do width += ACTION_MIN_WIDTH + ACTION_PADDING
	count := action_bar_length(t.action_bar)
	if prioritizes_overflow(t) {
		hidden := make([dynamic]^base.Action, context.temp_allocator)
		for action in t.hidden_actions do if !slice.contains(to_add, action) do append(&hidden, action)
		shown := shown_separators(t, hidden[:], keep_toggle)
		for i in 0 ..< count {
			action := action_bar_get_action_at(t.action_bar, i)
			if action == nil || action == t.toggle_menu_action do continue
			if !is_primary(t, action) {
				if is_shown(t, i) do width += action_bar_get_width(t.action_bar, i) + ACTION_PADDING
			} else if action.kind == .Separator {
				if slice.contains(shown, action) do width += separator_width(t, i)
			} else if is_shown(t, i) do width += action_min_width(t, action)
		}
	} else if t.options.responsive_behavior.kind == .Last {
		indexes := visible_primary_indexes(t)
		for index, position in indexes {
			width += (unshrunk_item_width(t, index) if position == len(indexes) - 1 else action_bar_get_width(t.action_bar, index)) + ACTION_PADDING
		}
	} else {
		for i in 0 ..< count {
			action := action_bar_get_action_at(t.action_bar, i)
			if action == nil || action == t.toggle_menu_action || !is_shown(t, i) do continue
			width += action_bar_get_width(t.action_bar, i) + ACTION_PADDING if action.kind == .Separator else action_min_width(t, action)
		}
	}
	return
}

@(private = "file")
update_actions :: proc(t: ^Tool_Bar, given_width: f64) {
	if tool_bar_is_empty(t) do return
	context.allocator = ui_heap()
	r := &t.options.responsive_behavior
	if prioritizes_overflow(t) do update_separator_visibility(t)
	apply_responsive_min_widths(t)

	// Not less than the width that was reserved for min_items
	container_width := max(given_width, t.element_min_width)

	// Nothing changes when no action is hidden and all items fit at their minimum width. This does not force a layout.
	if r.kind == .All && len(t.hidden_actions) == 0 {
		width := 0.0
		known := true // separators depend on the layout
		for item in t.action_bar.view_items {
			known &&= item.action.kind != .Separator
			width += action_min_width(t, item.action)
		}
		if known && width <= container_width do return
	}

	// Without a reserved width the tool bar can be narrower than its minimum items need; then they overflow too.
	reserves := r.reserve_min_width.? or_else true
	min_items := r.min_items if reserves || container_width >= t.min_items_width else nil
	limit, limited := min_items.?

	// An action with a label can shrink to its minimum width, so visible actions win over labels.
	min_width := bar_min_width(t)
	if min_width <= container_width && len(t.hidden_actions) == 0 do return

	focused_element := get_active_element(t.element.doc)
	focused_action := action_bar_get_action_of(t.action_bar, focused_element) if focused_element != nil else nil
	previous_hidden := len(t.hidden_actions)

	if min_width > container_width {
		if r.allow_overflow != nil && !r.allow_overflow(r.data) do return
		if limited && visible_primary_count(t) <= limit do return
		for min_width > container_width && action_bar_length(t.action_bar) > 0 {
			if limited && visible_primary_count(t) <= limit do break
			hide := actions_to_hide(t)
			if len(hide) == 0 do break
			for action in hide {
				if index := index_of_item(t, action); index >= 0 do pull_action(t, index)
			}
			// In the order of the primary actions
			clear(&t.hidden_actions)
			for action in t.original_primary_actions do if is_hidden(t, action) do append(&t.hidden_actions, action)

			// Without secondary actions the overflow menu is made now. The next round makes room for it.
			if len(t.original_secondary_actions) == 0 && !tool_bar_has_overflow(t) {
				push_action(t, t.toggle_menu_action, toggle_menu_insertion_index(t))
				update_overflow_class_name(t)
			}
			if prioritizes_overflow(t) do update_separator_visibility(t)
			apply_responsive_min_widths(t)
			min_width = bar_min_width(t)
		}
	} else {
		// Restore in reverse order.
		for len(t.hidden_actions) > 0 {
			restore := actions_to_restore(t)
			keep_toggle := len(t.original_secondary_actions) > 0 || len(t.hidden_actions) > len(restore)
			below_min_items := !reserves && limited && visible_primary_count(t) < limit
			if !below_min_items && projected_bar_min_width(t, restore, keep_toggle) > container_width do break
			for action in restore {
				if index, found := slice.linear_search(t.hidden_actions[:], action); found do ordered_remove(&t.hidden_actions, index)
				push_action(t, action, primary_insertion_index(t, action))
			}
			// The last hidden action takes the place of the overflow menu.
			if len(t.original_secondary_actions) == 0 && len(t.hidden_actions) == 0 {
				set_menu_actions(t, nil)
				pull_action(t, index_of_item(t, t.toggle_menu_action))
				update_overflow_class_name(t)
			}
			if prioritizes_overflow(t) do update_separator_visibility(t)
			apply_responsive_min_widths(t)
		}
	}

	update_overflow_menu(t)
	update_overflow_class_name(t)
	apply_responsive_min_widths(t)
	if len(t.hidden_actions) == previous_hidden do return
	restore_focus(t, focused_element, focused_action)
}

// Whether `action` has no item in the bar.
@(private = "file")
is_hidden :: proc(t: ^Tool_Bar, action: ^base.Action) -> bool {
	for item in t.action_bar.view_items do if (t.view_item_source_actions[item] or_else item.action) == action do return false
	return true
}

@(private = "file")
update_overflow_menu :: proc(t: ^Tool_Bar) {
	r := &t.options.responsive_behavior
	by_priority := prioritizes_overflow(t)
	menu := make([dynamic]^base.Action, context.temp_allocator)
	source := t.original_primary_actions if by_priority else t.hidden_actions[:]
	for action in source {
		if by_priority && action.kind != .Separator && !slice.contains(t.hidden_actions[:], action) do continue
		shown := action
		if r.get_overflow_action != nil && !(by_priority && action.kind == .Separator) {
			other := r.get_overflow_action(r.data, action, t, proc(t: ^Tool_Bar) -> ^dom.Element {
				return t.toggle_menu_item.element if t.toggle_menu_item != nil else nil
			})
			if other != nil do shown = other
		}
		append(&menu, shown)
	}
	if len(t.original_secondary_actions) == 0 && len(menu) == 0 do return
	if len(menu) > 0 && len(t.original_secondary_actions) > 0 {
		separator := base.separator_create()
		append(&t.menu_separators, separator)
		append(&menu, separator)
	}
	append(&menu, ..t.original_secondary_actions)
	base.separator_clean(&menu)
	set_menu_actions(t, menu[:])
}

// The items changed: makes one of them the tab stop again and keeps the focus.
@(private = "file")
restore_focus :: proc(t: ^Tool_Bar, focused_element: ^dom.Element, focused_action: ^base.Action) {
	for item in t.action_bar.view_items do item->set_focusable(false)
	if focused_action == nil {
		action_bar_set_focusable(t.action_bar, true)
		return
	}
	index := index_of_item(t, focused_action)
	if index < 0 {
		tool_bar_focus(t, index_of_item(t, t.toggle_menu_action))
		return
	}
	action_bar_focus_item(t.action_bar, index)
	if is_ancestor(focused_element, tool_bar_get_item_element(t, index)) && get_active_element(t.element.doc) != focused_element {
		// Controls with several parts keep the focus on the same one.
		if item := tool_bar_get_item_view_item(t, index); item != nil do item->set_focusable(false)
		w_set_tab_index(focused_element, 0)
		dom.focus(focused_element, true)
	}
}

TOOL_BAR_CSS :: `
.monaco-toolbar {
	height: 100%;
}

.monaco-toolbar .toolbar-toggle-more {
	display: inline-block;
	padding: 0;
}

.monaco-toolbar.responsive.responsive-all .monaco-action-bar > .actions-container > .action-item {
	flex-shrink: 1;
	min-width: var(--vscode-toolbar-action-min-width, 20px);
}

.monaco-toolbar.responsive.responsive-last .monaco-action-bar > .actions-container > .action-item {
	flex-shrink: 0;
}

.monaco-toolbar.responsive.responsive-last .monaco-action-bar > .actions-container > .action-item.toolbar-shrinkable-item {
	flex-shrink: 1;
	min-width: var(--vscode-toolbar-action-min-width, 20px);
}
`
