// Ported from vscode/src/vs/platform/actions/common/menuService.ts (MIT)
package platform

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"

// Builds menus from the registry and remembers the items that the user has hidden. Owned by Services.
Menu_Service :: struct {
	services:                ^Services, // commands, keybindings, storage
	hidden:                  ^base.Js_Object, // menu id -> array of the ids whose visibility is not the default
	hidden_by_default:       base.Js_Set(string), // "menu/command"
	on_did_change_hidden:    base.Emitter(struct{}),
	ignore_storage:          bool,
	listener:                base.Disposable,
}

@(private = "file")
HIDDEN_KEY :: "menu.hiddenCommands"

menu_service_create :: proc(services: ^Services) -> ^Menu_Service {
	s := new(Menu_Service, heap())
	s.services = services
	base.js_set_init(&s.hidden_by_default, heap())
	s.hidden = read_hidden(s)
	s.listener = base.subscribe(&services.storage.on_did_change_value.emitter, s, proc(data: rawptr, e: Storage_Value_Change_Event) {
		self := cast(^Menu_Service)data
		if e.scope != .Profile || e.key != HIDDEN_KEY do return
		if !self.ignore_storage {
			base.js_value_destroy(self.hidden, heap())
			self.hidden = read_hidden(self)
		}
		// The storage key covers all menus, including submenus inlined in other toolbars.
		base.fire(&self.on_did_change_hidden, struct{}{})
	})
	return s
}

// Destroy all menus first.
menu_service_destroy :: proc(s: ^Menu_Service) {
	base.dispose(&s.listener)
	base.js_value_destroy(s.hidden, heap())
	base.js_set_destroy(&s.hidden_by_default)
	base.emitter_destroy(&s.on_did_change_hidden)
	free(s, heap())
}

@(private = "file")
read_hidden :: proc(s: ^Menu_Service) -> ^base.Js_Object {
	value := storage_service_get_object(s.services.storage, HIDDEN_KEY, .Profile, heap())
	if o, ok := value.(^base.Js_Object); ok do return o
	base.js_value_destroy(value, heap())
	return base.js_object_create(heap())
}

@(private = "file")
hidden_key :: proc(menu: Menu_Id, id: string) -> string {
	return fmt.tprintf("%s/%s", string(menu), id)
}

@(private = "file")
hidden_index :: proc(s: ^Menu_Service, menu: Menu_Id, id: string) -> (list: ^base.Js_Array, index: int) {
	list, _ = base.js_object_get(s.hidden, string(menu)).(^base.Js_Array)
	if list != nil do for item, i in list.items do if name, ok := item.(string); ok && name == id do return list, i
	return list, -1
}

@(private = "file")
set_default_state :: proc(s: ^Menu_Service, menu: Menu_Id, id: string, hidden: bool) {
	key := hidden_key(menu, id)
	if hidden do base.js_set_add(&s.hidden_by_default, intern(key))
	else do base.js_set_delete(&s.hidden_by_default, key)
}

menu_service_is_hidden :: proc(s: ^Menu_Service, menu: Menu_Id, id: string) -> bool {
	_, index := hidden_index(s, menu, id)
	return (index >= 0) != base.js_set_has(&s.hidden_by_default, hidden_key(menu, id))
}

menu_service_is_modified_from_default :: proc(s: ^Menu_Service, menu: Menu_Id, id: string) -> bool {
	_, index := hidden_index(s, menu, id)
	return index >= 0
}

menu_service_update_hidden :: proc(s: ^Menu_Service, menu: Menu_Id, id: string, hidden: bool) {
	modified := hidden != base.js_set_has(&s.hidden_by_default, hidden_key(menu, id))
	list, index := hidden_index(s, menu, id)
	if !modified {
		if index >= 0 {
			base.js_value_destroy(list.items[index], heap())
			unordered_remove(&list.items, index)
		}
		if list != nil && len(list.items) == 0 do base.js_object_delete(s.hidden, string(menu))
	} else if index < 0 {
		if list == nil {
			list = base.js_array_create(heap())
			base.js_object_set(s.hidden, string(menu), list)
		}
		append(&list.items, base.js_string(id, heap()))
	}
	persist(s)
}

// Forgets what the user has hidden, in some menus or in all.
menu_service_reset_hidden_states :: proc(s: ^Menu_Service, menus: Maybe([]Menu_Id) = nil) {
	if ids, some := menus.?; some {
		for id in ids do base.js_object_delete(s.hidden, string(id))
	} else {
		base.js_value_destroy(s.hidden, heap())
		s.hidden = base.js_object_create(heap())
	}
	persist(s)
}

@(private = "file")
persist :: proc(s: ^Menu_Service) {
	s.ignore_storage = true
	text := base.js_value_stringify(s.hidden, allocator = heap())
	defer delete(text, heap())
	storage_service_store(s.services.storage, HIDDEN_KEY, text, .Profile, .User)
	s.ignore_storage = false
}

// ---------------------------------------------------------------------------------------------------------------------
// Hiding items

menu_item_hide_is_modified_from_default :: proc(h: Menu_Item_Hide) -> bool {
	return h.service != nil && menu_service_is_modified_from_default(h.service, h.menu, h.id)
}

@(private = "file")
Hide_Action :: struct {
	using action: base.Action, // first, so that base.action_destroy frees all of it
	target:       Menu_Item_Hide,
}

@(private = "file")
hide_action_create :: proc(h: Menu_Item_Hide, prefix, label: string, callback: proc(data: rawptr, action: ^base.Action, ctx: rawptr) -> ^base.Promise(struct{})) -> ^Hide_Action {
	a := new(Hide_Action, heap())
	base.action_init(&a.action, fmt.tprintf("%s/%s/%s", prefix, string(h.menu), h.id), label, callback = callback)
	a.tooltip = strings.clone(label, heap())
	a.target = h
	return a
}

// "Hide 'title'". Owned by the caller; free with base.action_destroy.
menu_item_hide_action_create :: proc(h: Menu_Item_Hide) -> ^base.Action {
	return &hide_action_create(h, "hide", fmt.tprintf("Hide '%s'", h.title), proc(_: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		target := container_of(action, Hide_Action, "action").target
		menu_service_update_hidden(target.service, target.menu, target.id, true)
		return nil
	}).action
}

// Checked while the item is visible. Owned by the caller; free with base.action_destroy.
menu_item_toggle_action_create :: proc(h: Menu_Item_Hide) -> ^base.Action {
	a := hide_action_create(h, "toggle", h.title, proc(_: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		target := container_of(action, Hide_Action, "action").target
		menu_service_update_hidden(target.service, target.menu, target.id, !menu_service_is_hidden(target.service, target.menu, target.id))
		return nil
	})
	a.checked = !h.is_hidden
	return &a.action
}

@(private = "file")
Configure_Keybinding_Action :: struct {
	using action: base.Action, // first, so that base.action_destroy frees all of it
	services:     ^Services,
	command_id:   string, // interned
	when_:        ^Context_Key_Expression,
}

// "Configure Keybinding". Owned by the caller; free with base.action_destroy.
create_configure_keybinding_action :: proc(services: ^Services, command_id: string, when_: ^Context_Key_Expression = nil, enabled := true) -> ^base.Action {
	a := new(Configure_Keybinding_Action, heap())
	LABEL :: "Configure Keybinding"
	base.action_init(&a.action, fmt.tprintf("configureKeybinding/%s", command_id), LABEL, "", enabled, nil, proc(_: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		self := container_of(action, Configure_Keybinding_Action, "action")
		// Only set the when clause when there is no keybinding. It is possible that the action and the keybinding have different when
		// clauses.
		_, has_keybinding := keybinding_service_lookup_keybinding(self.services.keybindings, self.command_id).?
		query := fmt.tprintf("@command:%s", self.command_id)
		if !has_keybinding && self.when_ != nil do query = fmt.tprintf("%s +when:%s", query, context_key_expression_serialize(self.when_, context.temp_allocator))
		command_service_run(self.services.commands, "workbench.action.openGlobalKeybindings", query)
		return nil
	})
	a.tooltip = strings.clone(LABEL, heap())
	a.services = services
	a.command_id = intern(command_id)
	a.when_ = when_
	return &a.action
}

// ---------------------------------------------------------------------------------------------------------------------
// Building the actions

Menu_Action_Group :: struct {
	id:      string, // borrowed from the items
	actions: []^base.Action, // see menu_item_action_of and submenu_item_action_of
}

menu_action_groups_destroy :: proc(groups: []Menu_Action_Group) {
	for group in groups {
		for action in group.actions do menu_action_destroy(action)
		delete(group.actions, heap())
	}
	delete(groups, heap())
}

@(private = "file")
locale_collator: base.Intl_Collator

@(private = "file")
compare_locale :: proc(a, b: string) -> int {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if locale_collator.handle == nil do locale_collator = base.intl_collator_create({})
	return base.intl_collator_compare(locale_collator, base.string_to_utf16(a, context.temp_allocator), base.string_to_utf16(b, context.temp_allocator))
}

// Empty groups come last, "navigation" first; then by order and title.
menu_entry_compare :: proc(a, b: Menu_Entry) -> int {
	a_group, b_group := menu_entry_group(a), menu_entry_group(b)
	if a_group != b_group {
		if a_group == "" do return 1
		if b_group == "" do return -1
		if a_group == "navigation" do return -1
		if b_group == "navigation" do return 1
		if order := compare_locale(a_group, b_group); order != 0 do return order
	}
	a_order, b_order := menu_entry_order(a), menu_entry_order(b)
	if a_order != b_order do return -1 if a_order < b_order else 1
	return compare_locale(localized_string_original(menu_entry_title(a)), localized_string_original(menu_entry_title(b)))
}

@(private = "file")
sort_entries :: proc(entries: []Menu_Entry) {
	slice.stable_sort_by_cmp(entries, proc(a, b: Menu_Entry) -> slice.Ordering {return slice.Ordering(clamp(menu_entry_compare(a, b), -1, 1))})
}

// `entries` are sorted.
@(private = "file")
create_action_groups :: proc(s: ^Menu_Service, menu: Menu_Id, entries: []Menu_Entry, ctx: ^Context_Key_Service, options: Menu_Action_Options) -> []Menu_Action_Group {
	result := make([dynamic]Menu_Action_Group, heap())
	for start := 0; start < len(entries); {
		group := menu_entry_group(entries[start])
		end := start + 1
		for end < len(entries) && menu_entry_group(entries[end]) == group do end += 1
		defer start = end

		group_info, _ := menu_registry_get_menu_group(menu, group)
		actions := make([dynamic]^base.Action, heap())
		for entry in entries[start:end] {
			if !context_key_service_context_matches_rules(ctx, menu_entry_when(entry)) do continue
			hide := Menu_Item_Hide{service = s, menu = Menu_Id(intern(string(menu))), title = menu_entry_title(entry).value}
			switch item in entry {
			case ^Menu_Item:
				set_default_state(s, menu, item.command.id, item.is_hidden_by_default)
				hide.id = intern(item.command.id)
				hide.is_hidden = menu_service_is_hidden(s, menu, hide.id)
				append(&actions, &menu_item_action_create(item.command, item.alt, options, hide, item.when_, ctx, s.services.commands, group_info.title).action)
			case ^Submenu_Item:
				hide.id = intern(string(item.submenu))
				hide.is_hidden = menu_service_is_hidden(s, menu, hide.id)
				below := menu_service_get_menu_actions(s, item.submenu, ctx, options)
				joined := make([dynamic]^base.Action, context.temp_allocator)
				for g in below {
					if len(joined) > 0 do append(&joined, base.separator_create())
					append(&joined, ..g.actions)
					delete(g.actions, heap())
				}
				delete(below, heap())
				if len(joined) == 0 do continue
				checked: Maybe(bool)
				if item.toggled != nil do checked = context_key_service_context_matches_rules(ctx, item.toggled)
				append(&actions, &submenu_item_action_create(item^, hide, joined[:], checked, group_info.title).action)
			}
		}
		if len(actions) > 0 do append(&result, Menu_Action_Group{group, actions[:]})
		else do delete(actions)
	}
	return result[:]
}

// The actions of a menu for one context, without listening to changes. Free with menu_action_groups_destroy, before the items are
// unregistered.
menu_service_get_menu_actions :: proc(s: ^Menu_Service, id: Menu_Id, ctx: ^Context_Key_Service, options := Menu_Action_Options{}) -> []Menu_Action_Group {
	entries := menu_registry_get_menu_items(id, context.temp_allocator)
	sort_entries(entries)
	return create_action_groups(s, id, entries, ctx, options)
}

// The enabled items of a menu itself, sorted. The slice is owned by the caller.
get_enabled_menu_items :: proc(id: Menu_Id, ctx: ^Context_Key_Service, allocator := context.allocator) -> []^Menu_Item {
	entries := menu_registry_get_menu_items(id, context.temp_allocator)
	sort_entries(entries)
	out := make([dynamic]^Menu_Item, allocator)
	for entry in entries do if item, ok := entry.(^Menu_Item); ok {
		if context_key_service_context_matches_rules(ctx, item.when_) && context_key_service_context_matches_rules(ctx, item.command.precondition) do append(&out, item)
	}
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Menus that tell about changes

@(private = "file")
Menu_Info :: struct {
	entries:           []Menu_Entry, // sorted
	menu_ids:          [dynamic]Menu_Id,
	structure_keys:    base.Js_Set(string),
	precondition_keys: base.Js_Set(string),
	toggled_keys:      base.Js_Set(string),
}

@(private = "file")
info_destroy :: proc(info: ^Menu_Info) {
	delete(info.entries, heap())
	delete(info.menu_ids)
	base.js_set_destroy(&info.structure_keys)
	base.js_set_destroy(&info.precondition_keys)
	base.js_set_destroy(&info.toggled_keys)
	info^ = {}
}

@(private = "file")
info_refresh :: proc(info: ^Menu_Info, id: Menu_Id, collect_submenus: bool) {
	info_destroy(info)
	info.entries = menu_registry_get_menu_items(id, heap())
	sort_entries(info.entries)
	info.menu_ids.allocator = heap()
	base.js_set_init(&info.structure_keys, heap())
	base.js_set_init(&info.precondition_keys, heap())
	base.js_set_init(&info.toggled_keys, heap())
	append(&info.menu_ids, id)
	for entry in info.entries do info_collect(info, entry, collect_submenus)
}

@(private = "file")
info_collect :: proc(info: ^Menu_Info, entry: Menu_Entry, collect_submenus: bool) {
	add :: proc(set: ^base.Js_Set(string), e: ^Context_Key_Expression) {
		if e == nil do return
		for key in context_key_expression_keys(e, context.temp_allocator) do base.js_set_add(set, key)
	}
	add(&info.structure_keys, menu_entry_when(entry))
	switch item in entry {
	case ^Menu_Item:
		add(&info.precondition_keys, item.command.precondition)
		add(&info.toggled_keys, item.command.toggled.condition)
	case ^Submenu_Item:
		add(&info.toggled_keys, item.toggled)
		// Collect the keys of submenus, so that this menu fires events when they change.
		if collect_submenus && !slice.contains(info.menu_ids[:], item.submenu) {
			append(&info.menu_ids, item.submenu)
			for child in menu_registry_get_menu_items(item.submenu, context.temp_allocator) do info_collect(info, child, collect_submenus)
		}
	}
}

// The context keys that a menu depends on. The slice is owned by the caller, the names live until shutdown.
menu_service_get_menu_contexts :: proc(_: ^Menu_Service, id: Menu_Id, allocator := context.allocator) -> []string {
	info: Menu_Info
	info_refresh(&info, id, false)
	defer info_destroy(&info)
	out := make([dynamic]string, allocator)
	for set in ([3]^base.Js_Set(string){&info.structure_keys, &info.precondition_keys, &info.toggled_keys}) {
		cursor: base.Js_Map_Cursor
		for key in base.js_set_next(set, &cursor) do if !slice.contains(out[:], key) do append(&out, key)
	}
	return out[:]
}

Menu_Create_Options :: struct {
	emit_events_for_submenu_changes: bool,
	event_debounce_delay:            Maybe(f64), // milliseconds; 50 by default
}

Menu_Change_Event :: struct {
	menu:                 ^Menu,
	is_structural_change: bool,
	is_toggle_change:     bool,
	is_enablement_change: bool,
}

Menu :: struct {
	id:                Menu_Id,
	service:           ^Menu_Service,
	context_keys:      ^Context_Key_Service,
	collect_submenus:  bool,
	info:              Menu_Info,
	on_did_change:     base.Debounce_Emitter(Menu_Change_Event), // use menu_subscribe
	rebuild_scheduler: base.Run_Once_Scheduler,
	registry_listener: base.Disposable,
	listeners:         int,
	lazy_listeners:    base.Disposable_Store,
	life:              ^Life,
}

// Owned by the caller. Destroy it before `ctx` and the service.
menu_service_create_menu :: proc(s: ^Menu_Service, id: Menu_Id, ctx: ^Context_Key_Service, options := Menu_Create_Options{}) -> ^Menu {
	m := new(Menu, heap())
	m.id = Menu_Id(intern(string(id)))
	m.service = s
	m.context_keys = ctx
	m.collect_submenus = options.emit_events_for_submenu_changes
	m.life = life_create()
	delay := options.event_debounce_delay.? or_else 50
	base.debounce_emitter_init(&m.on_did_change, m, proc(data: rawptr, events: []Menu_Change_Event) -> Menu_Change_Event {
		merged := Menu_Change_Event{menu = cast(^Menu)data}
		for e in events {
			merged.is_structural_change |= e.is_structural_change
			merged.is_enablement_change |= e.is_enablement_change
			merged.is_toggle_change |= e.is_toggle_change
		}
		return merged
	}, delay)
	info_refresh(&m.info, m.id, m.collect_submenus)

	// Rebuild this menu whenever the menu registry reports an event for this menu. This usually happens while code is loaded and
	// affects the over structure of the menu.
	base.run_once_scheduler_init(&m.rebuild_scheduler, m, proc(data: rawptr) {
		self := cast(^Menu)data
		info_refresh(&self.info, self.id, self.collect_submenus)
		base.debounce_emitter_fire(&self.on_did_change, Menu_Change_Event{self, true, true, true})
	}, delay)
	m.registry_listener = base.subscribe(&get_menu_registry().on_did_change_menu.emitter, m, proc(data: rawptr, ids: []Menu_Id) {
		self := cast(^Menu)data
		for own in self.info.menu_ids do if slice.contains(ids, own) {
			base.run_once_scheduler_schedule(&self.rebuild_scheduler)
			return
		}
	})
	return m
}

menu_destroy :: proc(m: ^Menu) {
	life_end(m.life)
	base.dispose(&m.registry_listener)
	base.run_once_scheduler_destroy(&m.rebuild_scheduler)
	base.store_destroy(&m.lazy_listeners)
	base.debounce_emitter_destroy(&m.on_did_change)
	info_destroy(&m.info)
	free(m, heap())
}

@(private = "file")
Menu_Listener :: struct {
	menu:  ^Menu,
	inner: base.Disposable,
	life:  ^Life,
}

// The menu only watches context keys while someone listens, because those events fire often.
menu_subscribe :: proc(m: ^Menu, data: rawptr, call: proc(data: rawptr, event: Menu_Change_Event)) -> base.Disposable {
	if m.listeners == 0 {
		base.store_add(&m.lazy_listeners, context_key_service_subscribe(m.context_keys, m, proc(menu: rawptr, e: Context_Key_Change_Event) {
			self := cast(^Menu)menu
			structural := context_key_change_event_affects_some(e, &self.info.structure_keys)
			enablement := context_key_change_event_affects_some(e, &self.info.precondition_keys)
			toggle := context_key_change_event_affects_some(e, &self.info.toggled_keys)
			if structural || enablement || toggle do base.debounce_emitter_fire(&self.on_did_change, Menu_Change_Event{self, structural, toggle, enablement})
		}))
		base.store_add(&m.lazy_listeners, base.subscribe(&m.service.on_did_change_hidden, m, proc(menu: rawptr, _: struct{}) {
			self := cast(^Menu)menu
			base.debounce_emitter_fire(&self.on_did_change, Menu_Change_Event{menu = self, is_structural_change = true})
		}))
	}
	m.listeners += 1
	listener := new_clone(Menu_Listener{m, base.subscribe(&m.on_did_change.emitter, data, call), life_retain(m.life)}, heap())
	return base.to_disposable(listener, proc(state: rawptr) {
		self := cast(^Menu_Listener)state
		base.dispose(&self.inner)
		if !self.life.dead {
			self.menu.listeners -= 1
			if self.menu.listeners == 0 do base.store_clear(&self.menu.lazy_listeners)
		}
		life_release(self.life)
		free(self, heap())
	})
}

// Free with menu_action_groups_destroy, before the items are unregistered.
menu_get_actions :: proc(m: ^Menu, options := Menu_Action_Options{}) -> []Menu_Action_Group {
	return create_action_groups(m.service, m.id, m.info.entries, m.context_keys, options)
}
