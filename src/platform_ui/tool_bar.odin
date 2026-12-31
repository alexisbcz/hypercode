// Ported from vscode/src/vs/platform/actions/browser/toolbar.ts (MIT)
package platform_ui

import "core:slice"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

Hidden_Item_Strategy :: enum u8 {
	Ignore, // hidden items aren't shown anywhere
	Render_In_Secondary_Group, // hidden items move into the secondary group
	No_Hide, // this toolbar doesn't support hiding
}

// The maximum number of primary items, and the ids of items that should never overflow.
Tool_Bar_Overflow_Behavior :: struct {
	max_items: int,
	exempted:  []string,
}

// Slices are copied. Of `tool_bar`, `allow_context_menu` is always on.
Workbench_Tool_Bar_Options :: struct {
	using tool_bar:       base_ui.Tool_Bar_Options,
	hidden_item_strategy: Hidden_Item_Strategy, // for items of the primary group that the user has hidden
	// Items of the primary group that cannot be hidden, by command id or, for submenus, by submenu id. They always show, are not
	// listed among the items that can be shown or hidden, and do not count as the last item that cannot be hidden.
	always_shown_items:   []string,
	reset_menu:           platform.Menu_Id, // for a "Reset Menu" command: the menu that defines the contents; "" = none
	context_menu:         platform.Menu_Id, // whose items go into the context menu of the toolbar
	menu_options:         Maybe(platform.Menu_Action_Options), // how menu actions are created and invoked
	overflow_behavior:    Maybe(Tool_Bar_Overflow_Behavior),
	context_keys:         ^platform.Context_Key_Service, // default: the root
}

// A toolbar that supports hiding of menu items and shows keybindings. See Menu_Workbench_Tool_Bar for one that shows a menu.
Workbench_Tool_Bar :: struct {
	tool_bar:                  ^base_ui.Tool_Bar,
	services:                  ^platform.Services,
	options:                   Workbench_Tool_Bar_Options,
	menu_owner:                ^Menu_Workbench_Tool_Bar, // for the items of a menu
	// The last actions, for the context menu
	listener:                  base.Disposable,
	hideable:                  [dynamic]platform.Menu_Item_Hide,
	visible_hideable_count:    int,
	some_are_modified:         bool,
	some_are_always_shown:     bool,
	menu_ids:                  []platform.Menu_Id, // to reset; owned
	separators:                [dynamic]^base.Action, // made for the overflow
}

// Free with workbench_tool_bar_destroy.
workbench_tool_bar_create :: proc(container: ^dom.Element, services: ^platform.Services, options := Workbench_Tool_Bar_Options{}) -> ^Workbench_Tool_Bar {
	return create_tool_bar(container, services, options, nil)
}

@(private = "file")
create_tool_bar :: proc(container: ^dom.Element, services: ^platform.Services, options: Workbench_Tool_Bar_Options, menu_owner: ^Menu_Workbench_Tool_Bar) -> ^Workbench_Tool_Bar {
	t := make_new(Workbench_Tool_Bar)
	t.services = services
	t.menu_owner = menu_owner
	t.hideable.allocator = heap()
	t.separators.allocator = heap()
	t.options = options
	t.options.always_shown_items = clone_strings(options.always_shown_items)
	if o, ok := options.overflow_behavior.?; ok do t.options.overflow_behavior = Tool_Bar_Overflow_Behavior{o.max_items, clone_strings(o.exempted)}

	o := options.tool_bar
	o.allow_context_menu = true
	o.data = t
	o.get_key_binding = proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding {
		t := (^Workbench_Tool_Bar)(data)
		if t.options.get_key_binding != nil do return t.options.get_key_binding(t.options.data, action)
		return lookup_keybinding(t.services, action.id)
	}
	if o.get_secondary_actions_position != nil do o.get_secondary_actions_position = proc(data: rawptr, primary_actions: []^base.Action) -> int {
		o := &(^Workbench_Tool_Bar)(data).options
		return o.get_secondary_actions_position(o.data, primary_actions)
	}
	if o.anchor_alignment_provider != nil do o.anchor_alignment_provider = proc(data: rawptr) -> base.Anchor_Alignment {
		o := &(^Workbench_Tool_Bar)(data).options
		return o.anchor_alignment_provider(o.data)
	}
	if menu_owner != nil do o.action_view_item_provider = {menu_owner, menu_tool_bar_create_item}
	t.tool_bar = base_ui.tool_bar_create(container, context_menu_provider(services), o)
	return t
}

workbench_tool_bar_destroy :: proc(t: ^Workbench_Tool_Bar) {
	base.dispose(&t.listener)
	base_ui.tool_bar_destroy(t.tool_bar)
	for s in t.separators do destroy_action_later(s)
	delete(t.separators)
	delete(t.hideable)
	delete(t.menu_ids, heap())
	drop_strings(t.options.always_shown_items)
	if o, ok := t.options.overflow_behavior.?; ok do drop_strings(o.exempted)
	free_later(t)
}

@(private = "file")
is_always_shown :: proc(t: ^Workbench_Tool_Bar, action: ^base.Action) -> bool {
	id := action.id
	if submenu := platform.submenu_item_action_of(action); submenu != nil {
		if submenu.item.is_always_shown do return true
		id = string(submenu.item.submenu)
	}
	return slice.contains(t.options.always_shown_items, id)
}

// nil for actions that are not from a menu, and for items that support no hiding.
@(private = "file")
hide_of :: proc(action: ^base.Action) -> ^platform.Menu_Item_Hide {
	if m := platform.menu_item_action_of(action); m != nil && m.hide.service != nil do return &m.hide
	if m := platform.submenu_item_action_of(action); m != nil && m.hide.service != nil do return &m.hide
	return nil
}

// The actions are borrowed as long as they are set, the slices are copied. While a dropdown of the toolbar is open, the change waits.
// `menu_ids` are the menus of "Reset Menu", by default that of the options.
workbench_tool_bar_set_actions :: proc(t: ^Workbench_Tool_Bar, primary: []^base.Action, secondary: []^base.Action = nil, menu_ids: []platform.Menu_Id = nil) {
	Update :: struct {
		t:                  ^Workbench_Tool_Bar,
		primary, secondary: []^base.Action,
		menu_ids:           []platform.Menu_Id,
	}
	u := make_new(Update)
	u^ = {t, slice.clone(primary, heap()), slice.clone(secondary, heap()), slice.clone(menu_ids, heap())}
	free_update :: proc(data: rawptr) {
		u := (^Update)(data)
		delete(u.primary, heap())
		delete(u.secondary, heap())
		delete(u.menu_ids, heap())
		free(u, heap())
	}
	// The context menu must match the rendered items, so it waits for open dropdowns too
	base_ui.tool_bar_update_when_dropdowns_closed(t.tool_bar, u, proc(data: rawptr) {
		u := (^Update)(data)
		do_set_actions(u.t, u.primary, u.secondary, u.menu_ids)
	}, free_update)
}

@(private = "file")
do_set_actions :: proc(t: ^Workbench_Tool_Bar, all_primary, secondary: []^base.Action, menu_ids: []platform.Menu_Id) {
	context.allocator = context.temp_allocator
	base.dispose(&t.listener)
	clear(&t.hideable)
	t.visible_hideable_count, t.some_are_modified, t.some_are_always_shown = 0, false, false
	delete(t.menu_ids, heap())
	t.menu_ids = nil
	if len(menu_ids) > 0 do t.menu_ids = slice.clone(menu_ids, heap())
	else if t.options.reset_menu != "" do t.menu_ids = slice.clone([]platform.Menu_Id{t.options.reset_menu}, heap())

	primary := slice.clone(all_primary) // for hiding and overflow some items become nil
	extra_secondary := make([]^base.Action, len(primary))

	// unless disabled, move all hidden items to secondary group or ignore them
	if t.options.hidden_item_strategy != .No_Hide do for action, i in primary {
		if action.kind == .Separator {
			// Track group boundaries so hidden items keep their original groups in the overflow menu
			extra_secondary[i] = action
			continue
		}
		if is_always_shown(t, action) {
			t.some_are_always_shown = true
			continue
		}
		hide := hide_of(action)
		if hide == nil do continue
		append(&t.hideable, hide^)
		if !hide.is_hidden do t.visible_hideable_count += 1
		if platform.menu_item_hide_is_modified_from_default(hide^) do t.some_are_modified = true
		// hidden items move into overflow or ignore
		if hide.is_hidden {
			primary[i] = nil
			if t.options.hidden_item_strategy != .Ignore do extra_secondary[i] = action
		}
	}

	// count for max
	if overflow, ok := t.options.overflow_behavior.?; ok {
		exempted := make([dynamic]string)
		for id in overflow.exempted {
			if slice.contains(exempted[:], id) do continue
			for a in primary do if a != nil && a.id == id {
				append(&exempted, id)
				break
			}
		}
		max_items := overflow.max_items - len(exempted)
		count := 0
		for action, i in primary {
			if action == nil do continue
			count += 1
			if slice.contains(exempted[:], action.id) do continue
			if count >= max_items {
				primary[i] = nil
				extra_secondary[i] = action
			}
		}
	}

	coalesce :: proc(list: []^base.Action) -> [dynamic]^base.Action {
		out := make([dynamic]^base.Action, 0, len(list))
		for a in list do if a != nil do append(&out, a)
		base.separator_clean(&out)
		return out
	}
	shown, extra := coalesce(primary), coalesce(extra_secondary)

	all_secondary := make([dynamic]^base.Action)
	append(&all_secondary, ..extra[:])
	old_separators := slice.clone(t.separators[:])
	clear(&t.separators)
	if len(extra) > 0 && len(secondary) > 0 {
		separator := base.separator_create()
		append(&t.separators, separator)
		append(&all_secondary, separator)
	}
	append(&all_secondary, ..secondary)
	base_ui.tool_bar_set_actions(t.tool_bar, shown[:], all_secondary[:])
	for s in old_separators do destroy_action_later(s)

	// add context menu for toggle and configure keybinding actions
	if len(t.hideable) > 0 || len(shown) > 0 {
		t.listener = dom.add_listener(base_ui.tool_bar_get_element(t.tool_bar), .Contextmenu, t, on_context_menu)
	}
}

@(private = "file")
Tool_Bar_Menu :: struct {
	event:   base_ui.Standard_Mouse_Event,
	actions: [dynamic]^base.Action, // owned
}

@(private = "file")
on_context_menu :: proc(data: rawptr, e: ^dom.Event) {
	t := (^Workbench_Tool_Bar)(data)
	context.allocator = heap()
	action := base_ui.tool_bar_get_item_action(t.tool_bar, e.target)
	menus := platform.services_get(t.services, Context_Menu_Service)
	if action == nil || menus == nil do return
	dom.prevent_default(e)
	dom.stop_propagation(e)

	m := make_new(Tool_Bar_Menu)
	m.event = base_ui.standard_mouse_event(e)
	m.event.browser_event = nil
	m.actions = make([dynamic]^base.Action)

	item := platform.menu_item_action_of(action)
	is_submenu := platform.submenu_item_action_of(action) != nil
	// -- Configure Keybinding Action --
	if item != nil {
		append(&m.actions, platform.create_configure_keybinding_action(t.services, action.id, item.when_))
	} else if !is_submenu && action.id != base_ui.TOGGLE_MENU_ACTION_ID {
		// only enable the configure keybinding action for actions that support keybindings
		append(&m.actions, platform.create_configure_keybinding_action(t.services, action.id, nil, lookup_keybinding(t.services, action.id) != nil))
	}

	// -- Hide Actions --
	no_hide := false
	if len(t.hideable) > 0 {
		// last item cannot be hidden when using ignore strategy, unless items that cannot be hidden show
		no_hide = t.visible_hideable_count == 1 && t.options.hidden_item_strategy == .Ignore && !t.some_are_always_shown
		// add "hide foo" actions; items that cannot be hidden list only the items that can be
		if !is_always_shown(t, action) {
			if hide := hide_of(action); !no_hide && (item != nil || is_submenu) {
				if hide == nil {
					// no context menu for instances that support no hiding: those are fake actions and need to be cleaned up
					menu_free(m)
					return
				}
				append(&m.actions, platform.menu_item_hide_action_create(hide^))
			} else {
				append(&m.actions, base.to_action({id = "label", label = "Hide", enabled = false}))
			}
		}
		if len(m.actions) > 0 do append(&m.actions, base.separator_create())
		for hide in t.hideable {
			if no_hide && !hide.is_hidden do append(&m.actions, base.to_action({id = action.id, label = action.label, checked = true, enabled = false}))
			else do append(&m.actions, platform.menu_item_toggle_action_create(hide))
		}
	}

	// add "Reset Menu" action
	if t.some_are_modified && len(t.menu_ids) > 0 {
		append(&m.actions, base.separator_create())
		append(&m.actions, base.to_action({id = "resetThisMenu", label = "Reset Menu", data = t, callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			t := (^Workbench_Tool_Bar)(data)
			platform.menu_service_reset_hidden_states(t.services.menus, t.menu_ids)
			return nil
		}}))
	}
	if len(m.actions) == 0 {
		menu_free(m)
		return
	}

	options := t.options.menu_options.? or_else {render_short_title = true}
	context_menu_service_show(menus, {
		delegate = {
			data = m,
			get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (^Tool_Bar_Menu)(data).event},
			get_actions = proc(data: rawptr) -> []^base.Action {return (^Tool_Bar_Menu)(data).actions[:]},
			on_hide = proc(data: rawptr, _: bool) {menu_free((^Tool_Bar_Menu)(data))},
		},
		// add context menu actions (iff applicable)
		menu_id = t.options.context_menu,
		menu_options = options,
		context_keys = t.options.context_keys,
	})
}

// The menu may still use the actions: session_free runs after this.
@(private = "file")
menu_free :: proc(m: ^Tool_Bar_Menu) {
	base.set_timeout(0, m, proc(data: rawptr) {
		base.set_timeout(0, data, proc(data: rawptr) {
			m := (^Tool_Bar_Menu)(data)
			for a in m.actions do base.action_destroy(a)
			delete(m.actions)
			free(m, heap())
		})
	})
}

// #region Menu_Workbench_Tool_Bar

Menu_Workbench_Tool_Bar_Options :: struct {
	using workbench:                  Workbench_Tool_Bar_Options, // `reset_menu` defaults to the menu
	no_reset_menu:                    bool,
	// Which groups are shown as buttons, by default "navigation". The rest goes into the popup menu.
	primary_group:                    Primary_Group,
	should_inline_submenu:            Inline_Submenu,
	use_separators_in_primary_actions: bool,
	// Classes for a separator, by the visible action immediately after it; "" = none.
	separator_data:                   rawptr,
	get_separator_class_name:         proc(data: rawptr, next_action: ^base.Action) -> string,
	event_debounce_delay:             Maybe(f64), // for menu updates
}

// A toolbar that is purely driven from a menu.
Menu_Workbench_Tool_Bar :: struct {
	using workbench_tool_bar: ^Workbench_Tool_Bar, // workbench_tool_bar.tool_bar for focus and widths; do not set actions
	menu_options:             Menu_Workbench_Tool_Bar_Options,
	menu_id:                  platform.Menu_Id,
	menu:                     ^platform.Menu,
	container:                ^dom.Element, // retained
	store:                    base.Disposable_Store,
	groups:                   []platform.Menu_Action_Group, // on the screen
	lists:                    Primary_And_Secondary_Actions,
	inlined_menus:            [dynamic]platform.Menu_Id,
	menu_items_changed:       bool,
	on_did_change_menu_items: base.Emitter(^Menu_Workbench_Tool_Bar), // after the new items are rendered
}

// Free with menu_workbench_tool_bar_destroy.
menu_workbench_tool_bar_create :: proc(container: ^dom.Element, menu_id: platform.Menu_Id, services: ^platform.Services, options := Menu_Workbench_Tool_Bar_Options{}) -> ^Menu_Workbench_Tool_Bar {
	t := make_new(Menu_Workbench_Tool_Bar)
	t.menu_options, t.menu_id = options, menu_id
	t.container = dom.node_retain(container)
	t.store.items.allocator = heap()
	t.inlined_menus.allocator = heap()
	o := options.workbench
	if options.no_reset_menu do o.reset_menu = ""
	else if o.reset_menu == "" do o.reset_menu = menu_id
	context_keys := o.context_keys if o.context_keys != nil else services.context_keys
	t.workbench_tool_bar = create_tool_bar(container, services, o, t)

	// update logic
	t.menu = platform.menu_service_create_menu(services.menus, menu_id, context_keys, {emit_events_for_submenu_changes = true, event_debounce_delay = options.event_debounce_delay})
	base.store_add(&t.store, platform.menu_subscribe(t.menu, t, proc(data: rawptr, _: platform.Menu_Change_Event) {
		t := (^Menu_Workbench_Tool_Bar)(data)
		t.menu_items_changed = true
		menu_workbench_tool_bar_refresh(t)
	}))
	if s := platform.services_get(services, Action_View_Item_Service); s != nil {
		base.store_add(&t.store, base.subscribe(&s.on_did_change, t, proc(data: rawptr, menu: platform.Menu_Id) {
			t := (^Menu_Workbench_Tool_Bar)(data)
			if menu == t.menu_id do menu_workbench_tool_bar_refresh(t)
		}))
	}
	menu_workbench_tool_bar_refresh(t)
	return t
}

menu_workbench_tool_bar_destroy :: proc(t: ^Menu_Workbench_Tool_Bar) {
	base.store_destroy(&t.store)
	workbench_tool_bar_destroy(t.workbench_tool_bar)
	platform.menu_destroy(t.menu)
	free_groups_later(t.groups, t.lists)
	delete(t.inlined_menus)
	base.emitter_destroy(&t.on_did_change_menu_items)
	dom.node_release(t.container)
	free_later(t)
}

// An action must outlive its run, which can be what caused the change.
@(private = "file")
free_groups_later :: proc(groups: []platform.Menu_Action_Group, lists: Primary_And_Secondary_Actions) {
	Old :: struct {
		groups: []platform.Menu_Action_Group,
		lists:  Primary_And_Secondary_Actions,
	}
	old := make_new(Old)
	old^ = {groups, lists}
	base.set_timeout(0, old, proc(data: rawptr) {
		old := (^Old)(data)
		primary_and_secondary_actions_destroy(&old.lists)
		platform.menu_action_groups_destroy(old.groups)
		free(old, heap())
	})
}

@(private = "file")
menu_tool_bar_create_item :: proc(data: rawptr, action: ^base.Action, options: base_ui.Action_View_Item_Options) -> ^base_ui.Base_Action_View_Item {
	t := (^Menu_Workbench_Tool_Bar)(data)
	services, doc := t.services, t.container.doc
	id := action.id
	if submenu := platform.submenu_item_action_of(action); submenu != nil do id = string(submenu.item.submenu)
	if s := platform.services_get(services, Action_View_Item_Service); s != nil {
		if factory, ok := action_view_item_service_look_up(s, t.menu_id, id); ok {
			if item := factory.create(factory.data, action, options, services, doc); item != nil do return item
			return create_action_view_item(action, doc, services, {dropdown = {item = options}, context_keys = t.options.context_keys})
		}
	}
	if p := t.menu_options.action_view_item_provider; p.create != nil {
		if item := p.create(p.data, action, options); item != nil do return item
	}
	return create_action_view_item(action, doc, services, {dropdown = {item = options}, context_keys = t.options.context_keys})
}

// Makes the toolbar re-evaluate its menu now. Use this after changing context keys to avoid layout shifts caused by the debounced
// menu event.
menu_workbench_tool_bar_refresh :: proc(t: ^Menu_Workbench_Tool_Bar) {
	// The separator class names need the new items, so wait for open dropdowns as a whole
	base_ui.tool_bar_update_when_dropdowns_closed(t.tool_bar, t, proc(data: rawptr) {
		t := (^Menu_Workbench_Tool_Bar)(data)
		update_from_menu(t)
		// Notify once the new items are rendered, also when a later update replaced the deferred one
		if t.menu_items_changed {
			t.menu_items_changed = false
			base.fire(&t.on_did_change_menu_items, t)
		}
	})
}

@(private = "file")
update_from_menu :: proc(t: ^Menu_Workbench_Tool_Bar) {
	o := &t.menu_options
	clear(&t.inlined_menus)
	groups := platform.menu_get_actions(t.menu, o.menu_options.? or_else {})
	inline: Inline_Submenu
	if o.should_inline_submenu.should_inline != nil do inline = {t, proc(data: rawptr, action: ^base.Action, group: string, group_size: int) -> bool {
		t := (^Menu_Workbench_Tool_Bar)(data)
		f := t.menu_options.should_inline_submenu
		inline := f.should_inline(f.data, action, group, group_size)
		if m := platform.submenu_item_action_of(action); inline && m != nil do append(&t.inlined_menus, m.item.submenu)
		return inline
	}}
	lists := get_action_bar_actions(groups, o.primary_group, inline, o.use_separators_in_primary_actions)
	dom.toggle_class(t.container, "has-no-actions", len(lists.primary) == 0 && len(lists.secondary) == 0)

	// Inlined items store their hidden state under their submenu, so Reset Menu resets those submenus too
	menu_ids := make([dynamic]platform.Menu_Id, context.temp_allocator)
	if reset := t.options.reset_menu; reset != "" && len(t.inlined_menus) > 0 {
		append(&menu_ids, reset)
		append(&menu_ids, ..t.inlined_menus[:])
	}
	workbench_tool_bar_set_actions(t.workbench_tool_bar, lists.primary[:], lists.secondary[:], menu_ids[:])
	free_groups_later(t.groups, t.lists)
	t.groups, t.lists = groups, lists

	if o.get_separator_class_name == nil do return
	for i in 0 ..< base_ui.tool_bar_get_items_length(t.tool_bar) - 1 {
		action := base_ui.tool_bar_get_item_action(t.tool_bar, i)
		if action == nil || action.id != base.SEPARATOR_ID do continue
		next := base_ui.tool_bar_get_item_action(t.tool_bar, i + 1)
		if next == nil do continue
		name := o.get_separator_class_name(o.separator_data, next)
		if el := base_ui.tool_bar_get_item_element(t.tool_bar, i); el != nil do add_class(el, name)
	}
}

// #endregion
