// Ported from vscode/src/vs/platform/actions/common/{actions,menuResetAction}.ts (MIT)
package platform

import "core:slice"
import "core:strings"
import "hc:base"

// All strings are borrowed: they must stay valid while the item is registered.
Menu_Item :: struct {
	command:              Command_Action,
	alt:                  Maybe(Command_Action), // shown while Alt is held
	when_:                ^Context_Key_Expression,
	group:                string, // "navigation" comes first, "" last
	order:                f64,
	is_hidden_by_default: bool,
}

Split_Button :: struct {
	enabled:                              bool,
	toggle_primary_action:                bool,
	primary_action_ids:                   []string,
	exclude_primary_action_from_dropdown: bool,
}

Submenu_Item :: struct {
	title:           Command_Action_Title,
	submenu:         Menu_Id,
	icon:            Icon,
	when_:           ^Context_Key_Expression,
	toggled:         ^Context_Key_Expression,
	group:           string,
	order:           f64,
	is_selection:    bool,
	is_always_shown: bool,
	is_split_button: Split_Button,
}

// Borrowed from the registry until the item is removed.
Menu_Entry :: union {
	^Menu_Item,
	^Submenu_Item,
}

menu_entry_when :: proc(e: Menu_Entry) -> ^Context_Key_Expression {
	switch item in e {
	case ^Menu_Item: return item.when_
	case ^Submenu_Item: return item.when_
	}
	return nil
}

menu_entry_group :: proc(e: Menu_Entry) -> string {
	switch item in e {
	case ^Menu_Item: return item.group
	case ^Submenu_Item: return item.group
	}
	return ""
}

menu_entry_order :: proc(e: Menu_Entry) -> f64 {
	switch item in e {
	case ^Menu_Item: return item.order
	case ^Submenu_Item: return item.order
	}
	return 0
}

menu_entry_title :: proc(e: Menu_Entry) -> Command_Action_Title {
	switch item in e {
	case ^Menu_Item: return item.command.title
	case ^Submenu_Item: return item.title
	}
	return {}
}

// A title above a group of items.
Menu_Group :: struct {
	group: string,
	title: string,
}

// ---------------------------------------------------------------------------------------------------------------------
// Registry

@(private = "file")
Menu_List :: struct {
	id:     Menu_Id,
	items:  [dynamic]Menu_Entry,
	groups: [dynamic]^Menu_Group, // the latest last; it applies
}

// One global instance, see get_menu_registry. Main thread only.
Menu_Registry :: struct {
	commands:           base.Js_Map(string, ^Menu_Item), // items that only have a command
	menus:              base.Js_Map(Menu_Id, ^Menu_List),
	// The menus that changed, merged once per task. Borrowed for the call.
	on_did_change_menu: base.Microtask_Emitter([]Menu_Id),
}

@(private = "file")
menu_registry: Menu_Registry

get_menu_registry :: proc() -> ^Menu_Registry {
	r := &menu_registry
	if r.commands.entries.allocator.procedure == nil {
		base.js_map_init(&r.commands, heap())
		base.js_map_init(&r.menus, heap())
		r.on_did_change_menu.merge = proc(_: rawptr, events: [][]Menu_Id) -> []Menu_Id {
			ids := make([dynamic]Menu_Id, context.temp_allocator)
			for event in events do for id in event do if !slice.contains(ids[:], id) do append(&ids, id)
			return ids[:]
		}
	}
	return r
}

@(private = "file")
list_of :: proc(id: Menu_Id) -> ^Menu_List {
	r := get_menu_registry()
	list := base.js_map_get(&r.menus, id) or_else nil
	if list == nil {
		list = new(Menu_List, heap())
		list.id = Menu_Id(intern(string(id)))
		list.items.allocator = heap()
		list.groups.allocator = heap()
		base.js_map_set(&r.menus, list.id, list)
	}
	return list
}

@(private = "file")
fire_changed :: proc(id: Menu_Id) {
	base.microtask_emitter_fire(&get_menu_registry().on_did_change_menu, slice.from_ptr(&list_of(id).id, 1))
}

@(private = "file")
entry_free :: proc(e: Menu_Entry) {
	switch item in e {
	case ^Menu_Item: free(item, heap())
	case ^Submenu_Item: free(item, heap())
	}
}

// Dispose all registrations before; those that remain are freed here.
@(private)
menu_registry_shutdown :: proc() {
	r := get_menu_registry()
	cursor: base.Js_Map_Cursor
	for _, command in base.js_map_next(&r.commands, &cursor) do free(command, heap())
	cursor = {}
	for _, list in base.js_map_next(&r.menus, &cursor) {
		for item in list.items do entry_free(item)
		for group in list.groups do free(group, heap())
		delete(list.items)
		delete(list.groups)
		free(list, heap())
	}
	base.js_map_destroy(&r.commands)
	base.js_map_destroy(&r.menus)
	base.microtask_emitter_destroy(&r.on_did_change_menu)
	r^ = {}
}

// Offers a command in the command palette, and gives its title to everything that shows command names.
menu_registry_add_command :: proc(command: Command_Action) -> base.Disposable {
	r := get_menu_registry()
	item := new_clone(Menu_Item{command = command}, heap())
	item.command.id = intern(command.id)
	if old := base.js_map_get(&r.commands, item.command.id) or_else nil; old != nil do free(old, heap())
	base.js_map_set(&r.commands, item.command.id, item)
	fire_changed(MENU_COMMAND_PALETTE)
	id := context_key_intern(command.id)
	return base.to_disposable(id, proc(data: rawptr) {
		reg := get_menu_registry()
		name := (cast(^string)data)^
		registered := base.js_map_get(&reg.commands, name) or_else nil
		if registered == nil do return
		base.js_map_delete(&reg.commands, name)
		free(registered, heap())
		fire_changed(MENU_COMMAND_PALETTE)
	})
}

menu_registry_get_command :: proc(id: string) -> (command: Command_Action, ok: bool) #optional_ok {
	item := base.js_map_get(&get_menu_registry().commands, id) or_return
	return item.command, true
}

// In the order of registration. The slice is owned by the caller.
menu_registry_get_command_ids :: proc(allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	cursor: base.Js_Map_Cursor
	for id in base.js_map_next(&get_menu_registry().commands, &cursor) do append(&out, id)
	return out[:]
}

@(private = "file")
Item_Registration :: struct {
	list:  ^Menu_List,
	entry: Menu_Entry,
}

@(private = "file")
append_entry :: proc(id: Menu_Id, entry: Menu_Entry) -> base.Disposable {
	list := list_of(id)
	append(&list.items, entry)
	fire_changed(id)
	return base.to_disposable(new_clone(Item_Registration{list, entry}, heap()), proc(data: rawptr) {
		self := cast(^Item_Registration)data
		for item, i in self.list.items do if item == self.entry {
			ordered_remove(&self.list.items, i)
			break
		}
		entry_free(self.entry)
		fire_changed(self.list.id)
		free(self, heap())
	})
}

menu_registry_append_menu_item :: proc {
	menu_registry_append_menu_command_item,
	menu_registry_append_submenu_item,
}

menu_registry_append_menu_command_item :: proc(id: Menu_Id, item: Menu_Item) -> base.Disposable {
	return append_entry(id, new_clone(item, heap()))
}

menu_registry_append_submenu_item :: proc(id: Menu_Id, item: Submenu_Item) -> base.Disposable {
	return append_entry(id, new_clone(item, heap()))
}

// The slice is owned by the caller, the items are borrowed until they are removed.
menu_registry_get_menu_items :: proc(id: Menu_Id, allocator := context.allocator) -> []Menu_Entry {
	r := get_menu_registry()
	out := make([dynamic]Menu_Entry, allocator)
	if list := base.js_map_get(&r.menus, id) or_else nil; list != nil do append(&out, ..list.items[:])
	if id != MENU_COMMAND_PALETTE do return out[:]
	// The command palette is special because it shows all commands by default.
	explicit: base.Js_Set(string)
	base.js_set_init(&explicit, context.temp_allocator)
	for entry in out do if item, ok := entry.(^Menu_Item); ok {
		base.js_set_add(&explicit, item.command.id)
		if alt, has_alt := item.alt.?; has_alt do base.js_set_add(&explicit, alt.id)
	}
	cursor: base.Js_Map_Cursor
	for command_id, command in base.js_map_next(&r.commands, &cursor) do if !base.js_set_has(&explicit, command_id) do append(&out, command)
	return out[:]
}

@(private = "file")
Group_Registration :: struct {
	list:  ^Menu_List,
	group: ^Menu_Group,
}

// The strings are borrowed.
menu_registry_append_menu_group :: proc(id: Menu_Id, group: Menu_Group) -> base.Disposable {
	list := list_of(id)
	copy := new_clone(group, heap())
	append(&list.groups, copy)
	fire_changed(id)
	return base.to_disposable(new_clone(Group_Registration{list, copy}, heap()), proc(data: rawptr) {
		self := cast(^Group_Registration)data
		if i, ok := slice.linear_search(self.list.groups[:], self.group); ok do ordered_remove(&self.list.groups, i)
		free(self.group, heap())
		fire_changed(self.list.id)
		free(self, heap())
	})
}

menu_registry_get_menu_group :: proc(id: Menu_Id, group: string) -> (out: Menu_Group, ok: bool) {
	list := base.js_map_get(&get_menu_registry().menus, id) or_return
	#reverse for candidate in list.groups do if candidate.group == group do return candidate^, true
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Actions of menus

Menu_Action_Options :: struct {
	args:                []any, // for the commands; borrowed as long as the actions
	should_forward_args: bool, // also pass on the argument of base.action_run, as a rawptr
	render_short_title:  bool,
}

// Lets a menu offer to hide one of its items. A snapshot from when the menu was built, which can be compared across rebuilds.
Menu_Item_Hide :: struct {
	service:   ^Menu_Service, // nil: the item cannot be hidden
	menu:      Menu_Id, // interned
	id:        string, // of the command or the submenu; interned
	title:     string, // borrowed from the item
	is_hidden: bool,
}

// An action of a menu; find it from its base with menu_item_action_of. Its item is a copy, whose strings are borrowed from the
// registration.
Menu_Item_Action :: struct {
	using action: base.Action,
	item:         Command_Action,
	when_:        ^Context_Key_Expression, // of the menu item
	group_title:  string,
	options:      Menu_Action_Options,
	hide:         Menu_Item_Hide,
	icon:         Icon, // to render; that of the toggled state when the action is checked
	commands:     ^Command_Service,
}

Submenu_Item_Action :: struct {
	using action: base.Action,
	item:         Submenu_Item,
	group_title:  string,
	hide:         Menu_Item_Hide,
	children:     base.Disposable_Store, // owns the actions of the submenu and their separators
}

@(private = "file")
run_menu_item_action :: proc(_: rawptr, action: ^base.Action, ctx: rawptr) -> ^base.Promise(struct{}) {
	self := container_of(action, Menu_Item_Action, "action")
	args := make([dynamic]any, context.temp_allocator)
	append(&args, ..self.options.args)
	argument := ctx
	if self.options.should_forward_args && ctx != nil do append(&args, any(argument))
	run := command_service_execute_command(self.commands, self.item.id, ..args[:])
	defer base.promise_release(run)
	out := base.promise_create(struct{})
	_ = base.promise_then(run, base.promise_retain(out), proc(data: rawptr, _: base.Js_Value, err: base.Error) {
		p := cast(^base.Promise(struct{}))data
		if err != nil do base.promise_reject(p, err)
		else do base.promise_resolve(p, struct{}{})
		base.promise_release(p)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(struct{}))data)})
	return out
}

// Only marks the type; submenus do not run.
@(private = "file")
run_submenu_item_action :: proc(_: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
	return nil
}

// nil for another kind of action.
menu_item_action_of :: proc(action: ^base.Action) -> ^Menu_Item_Action {
	return container_of(action, Menu_Item_Action, "action") if action.callback == run_menu_item_action else nil
}

submenu_item_action_of :: proc(action: ^base.Action) -> ^Submenu_Item_Action {
	return container_of(action, Submenu_Item_Action, "action") if action.callback == run_submenu_item_action else nil
}

get_menu_action_group_title :: proc(action: ^base.Action) -> string {
	if item := menu_item_action_of(action); item != nil do return item.group_title
	if submenu := submenu_item_action_of(action); submenu != nil do return submenu.group_title
	return ""
}

menu_item_action_label :: proc(command: Command_Action, options := Menu_Action_Options{}) -> string {
	if short, ok := command.short_title.?; ok && options.render_short_title do return short.value
	return command.title.value
}

@(private = "file")
theme_icon_class :: proc(icon: Icon) -> string {
	theme_icon, ok := icon.(base.Theme_Icon)
	return base.theme_icon_as_class_name(theme_icon, context.temp_allocator) if ok else ""
}

// Evaluates the conditions of the command now. Owned by the caller, see menu_action_destroy.
menu_item_action_create :: proc(
	item: Command_Action, alt: Maybe(Command_Action), options: Menu_Action_Options, hide: Menu_Item_Hide, when_: ^Context_Key_Expression,
	context_keys: ^Context_Key_Service, commands: ^Command_Service, group_title := "",
) -> ^Menu_Item_Action {
	a := new(Menu_Item_Action, heap())
	label, tooltip := menu_item_action_label(item, options), item.tooltip
	a.icon = item.icon
	checked: Maybe(bool)
	if condition := item.toggled.condition; condition != nil {
		is_checked := context_key_service_context_matches_rules(context_keys, condition)
		checked = is_checked
		if is_checked {
			if item.toggled.tooltip != "" do tooltip = item.toggled.tooltip
			if _, ok := item.toggled.icon.(base.Theme_Icon); ok do a.icon = item.toggled.icon
			if item.toggled.title != "" do label = item.toggled.title
		}
	}
	enabled := item.precondition == nil || context_key_service_context_matches_rules(context_keys, item.precondition)
	base.action_init(&a.action, item.id, label, theme_icon_class(a.icon), enabled, nil, run_menu_item_action)
	a.tooltip = strings.clone(tooltip, heap())
	a.checked = checked
	a.item = item
	a.when_ = when_
	a.group_title = group_title
	a.options = options
	a.hide = hide
	a.commands = commands
	if other, ok := alt.?; ok do a.alt = &menu_item_action_create(other, nil, options, hide, nil, context_keys, commands, group_title).action
	return a
}

// Takes over the actions, which may include separators.
submenu_item_action_create :: proc(item: Submenu_Item, hide: Menu_Item_Hide, actions: []^base.Action, checked: Maybe(bool) = nil, group_title := "") -> ^Submenu_Item_Action {
	a := new(Submenu_Item_Action, heap())
	id := strings.concatenate({"submenuitem.", string(item.submenu)}, context.temp_allocator)
	base.action_init(&a.action, id, item.title.value, "submenu", true, nil, run_submenu_item_action)
	a.kind = .Submenu
	a.actions = slice.clone(actions, heap())
	a.checked = checked
	a.item = item
	a.hide = hide
	a.group_title = group_title
	return a
}

// Destroys an action of a menu, or a separator between them, with everything below it.
menu_action_destroy :: proc(action: ^base.Action) {
	if item := menu_item_action_of(action); item != nil {
		if item.alt != nil do menu_action_destroy(item.alt)
		base.action_deinit(&item.action)
		free(item, heap())
	} else if submenu := submenu_item_action_of(action); submenu != nil {
		for child in submenu.actions do menu_action_destroy(child)
		base.action_deinit(&submenu.action)
		free(submenu, heap())
	} else {
		base.action_destroy(action)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Action2

Action2_Menu :: struct {
	id:                   Menu_Id,
	alt:                  Maybe(Command_Action),
	when_:                ^Context_Key_Expression,
	group:                string,
	order:                f64,
	is_hidden_by_default: bool,
	no_precondition:      bool, // the item stays enabled when the precondition of the command is false
}

// The strings must stay valid until the action is unregistered.
Action2 :: struct {
	using command: Command_Action,
	f1:            bool, // offer it in the command palette
	menu:          []Action2_Menu,
	keybinding:    []Keybinding_Rule, // without `id`
	data:          rawptr,
	run:           Command_Handler,
}

@(private = "file")
Action2_Registration :: struct {
	metadata:    Command_Metadata,
	disposables: [dynamic]base.Disposable,
}

// Registers a command with its menu items and keybindings.
register_action2 :: proc(desc: Action2) -> base.Disposable {
	command := desc.command
	_, exists := commands_registry_get_command(command.id)
	assert(!exists, "Cannot register two commands with the same id")
	r := new(Action2_Registration, heap())
	r.disposables.allocator = heap()
	r.metadata = {description = command.title.value}

	append(&r.disposables, commands_registry_register_command({
		id       = command.id,
		data     = desc.data,
		handler  = desc.run,
		metadata = command.metadata if command.metadata != nil else &r.metadata,
	}))
	for m in desc.menu {
		item := Menu_Item{command, m.alt, m.when_, m.group, m.order, m.is_hidden_by_default}
		if m.no_precondition do item.command.precondition = nil
		append(&r.disposables, menu_registry_append_menu_item(m.id, item))
	}
	if desc.f1 {
		append(&r.disposables, menu_registry_append_menu_item(MENU_COMMAND_PALETTE, Menu_Item{command = command, when_ = command.precondition}))
		append(&r.disposables, menu_registry_add_command(command))
	}
	for k in desc.keybinding {
		rule := k
		rule.id = command.id
		if command.precondition != nil do rule.when_ = context_key_expr_and(command.precondition, k.when_) if k.when_ != nil else command.precondition
		append(&r.disposables, register_keybinding_rule(rule))
	}
	return base.to_disposable(r, proc(data: rawptr) {
		self := cast(^Action2_Registration)data
		for &d in self.disposables do base.dispose(&d)
		delete(self.disposables)
		free(self, heap())
	})
}

// "Reset All Menus". Call once at startup.
register_menu_actions :: proc() {
	_ = register_action2({
		command = {id = "menu.resetHiddenStates", title = command_title("Reset All Menus"), category = CATEGORY_VIEW},
		f1      = true,
		run     = proc(_: rawptr, services: ^Services, _: []any) -> ^base.Promise(base.Js_Value) {
			menu_service_reset_hidden_states(services.menus)
			return nil
		},
	})
}
