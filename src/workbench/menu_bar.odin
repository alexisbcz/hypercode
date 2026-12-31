// The native menu bar, built from the menu registry and the state of the active window.
// Behaviour follows vscode/src/vs/platform/menubar/electron-main/menubar.ts (MIT).
package workbench

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:gfx"
import "hc:platform"

Menu_Bar :: struct {
	app:       ^Application,
	entries:   [dynamic]Menu_Bar_Entry, // the id of a native item is its index + 1
	signature: string, // owned: what the bar shows, to leave it alone when nothing has changed
	menu:      ^platform.Menu, // of the active window, to hear about changes
	window:    ^Workbench,
	timer:     base.Timer,
	own:       base.Disposable_Store,
	of_window: base.Disposable_Store,
}

@(private = "file")
Menu_Bar_Entry :: struct {
	command: string, // owned
	path:    string, // owned: opens a recent file or folder instead
}

@(private)
menu_bar_create :: proc(app: ^Application) -> ^Menu_Bar {
	m := sh_new(Menu_Bar)
	m.app = app
	m.entries.allocator, m.own.items.allocator, m.of_window.items.allocator = sh_heap(), sh_heap(), sh_heap()
	base.store_add(&m.own, base.subscribe(&app.on_did_change_active_window, m, proc(data: rawptr, w: ^Workbench) {follow((^Menu_Bar)(data), w)}))
	base.store_add(&m.own, base.subscribe(&app.recents.on_did_change, m, proc(data: rawptr, _: struct{}) {schedule((^Menu_Bar)(data))}))
	schedule(m, 0)
	return m
}

@(private)
menu_bar_destroy :: proc(m: ^Menu_Bar) {
	if m == nil do return
	sh_clear_timer(&m.timer)
	follow(m, nil)
	sh_clear_timer(&m.timer)
	base.store_destroy(&m.own)
	base.store_destroy(&m.of_window)
	gfx.menu_set_bar({}, nil, nil)
	clear_entries(m)
	delete(m.entries)
	sh_drop(m.signature)
	free(m, sh_heap())
}

@(private = "file")
clear_entries :: proc(m: ^Menu_Bar) {
	for e in m.entries {
		sh_drop(e.command)
		sh_drop(e.path)
	}
	clear(&m.entries)
}

@(private = "file")
follow :: proc(m: ^Menu_Bar, w: ^Workbench) {
	base.store_clear(&m.of_window)
	if m.menu != nil do platform.menu_destroy(m.menu)
	m.menu, m.window = nil, w
	if w != nil {
		m.menu = platform.menu_service_create_menu(w.services.menus, platform.MENU_MENUBAR_MAIN_MENU, w.services.context_keys, {emit_events_for_submenu_changes = true, event_debounce_delay = 200})
		base.store_add(&m.of_window, platform.menu_subscribe(m.menu, m, proc(data: rawptr, _: platform.Menu_Change_Event) {schedule((^Menu_Bar)(data))}))
		base.store_add(&m.of_window, base.subscribe(&w.services.keybindings.on_did_update_keybindings, m, proc(data: rawptr, _: struct{}) {schedule((^Menu_Bar)(data))}))
	}
	schedule(m, 0)
}

@(private = "file")
schedule :: proc(m: ^Menu_Bar, delay: f64 = 100) {
	if m.timer != 0 do return
	m.timer = base.set_timeout(delay, m, proc(data: rawptr) {
		m := (^Menu_Bar)(data)
		m.timer = 0
		build(m)
	})
}

@(private = "file")
build :: proc(m: ^Menu_Bar) {
	clear_entries(m)
	services := m.window.services if m.window != nil else m.app.services
	top := make([dynamic]gfx.Menu_Item, context.temp_allocator)

	preferences := items_of(m, services, platform.MENU_MENUBAR_PREFERENCES_MENU)
	about := make([dynamic]gfx.Menu_Item, context.temp_allocator)
	append(&about, command_item(m, services, "workbench.action.showAboutDialog", "About " + APPLICATION_NAME), gfx.Menu_Item{role = .Separator})
	if len(preferences) > 0 do append(&about, gfx.Menu_Item{title = "Settings", submenu = preferences}, gfx.Menu_Item{role = .Separator})
	append(&about,
		gfx.Menu_Item{role = .Services, title = "Services"}, gfx.Menu_Item{role = .Separator},
		gfx.Menu_Item{role = .Hide, title = "Hide " + APPLICATION_NAME, key = "h", mods = {.Meta}},
		gfx.Menu_Item{role = .Hide_Others, title = "Hide Others", key = "h", mods = {.Meta, .Alt}},
		gfx.Menu_Item{role = .Show_All, title = "Show All"}, gfx.Menu_Item{role = .Separator},
		gfx.Menu_Item{role = .Quit, title = "Quit " + APPLICATION_NAME, key = "q", mods = {.Meta}},
	)
	append(&top, gfx.Menu_Item{title = APPLICATION_NAME, submenu = about[:]})

	groups := platform.menu_service_get_menu_actions(services.menus, platform.MENU_MENUBAR_MAIN_MENU, services.context_keys)
	defer platform.menu_action_groups_destroy(groups)
	window_done := false
	for g in groups do for action in g.actions {
		sub := platform.submenu_item_action_of(action)
		if sub == nil || sub.item.submenu == platform.MENU_MENUBAR_PREFERENCES_MENU do continue
		role: gfx.Menu_Role
		if sub.item.submenu == platform.MENU_MENUBAR_HELP_MENU {
			append(&top, window_menu())
			window_done = true
			role = .Help_Menu
		}
		items := convert(m, services, action.actions, sub.item.submenu)
		if len(items) > 0 do append(&top, gfx.Menu_Item{role = role, title = without_mnemonic(action.label), submenu = items})
	}
	if !window_done do append(&top, window_menu())

	b := strings.builder_make(context.temp_allocator)
	sign(&b, top[:])
	for e in m.entries do fmt.sbprintf(&b, "%s|%s;", e.command, e.path)
	if strings.to_string(b) == m.signature do return
	sh_assign(&m.signature, strings.to_string(b))
	gfx.menu_set_bar(top[:], m, on_select)
}

@(private = "file")
sign :: proc(b: ^strings.Builder, items: []gfx.Menu_Item) {
	for item in items {
		fmt.sbprintf(b, "%v|%d|%s|%s|%v|%t|%t{{", item.role, item.id, item.title, item.key, item.mods, item.disabled, item.checked)
		sign(b, item.submenu)
		strings.write_string(b, "}\n")
	}
}

@(private = "file")
window_menu :: proc() -> gfx.Menu_Item {
	list := make([]gfx.Menu_Item, 4, context.temp_allocator)
	list[0] = {role = .Minimize, title = "Minimize", key = "m", mods = {.Meta}}
	list[1] = {role = .Zoom, title = "Zoom"}
	list[2] = {role = .Separator}
	list[3] = {role = .Bring_All_To_Front, title = "Bring All to Front"}
	return {role = .Window_Menu, title = "Window", submenu = list}
}

@(private = "file")
items_of :: proc(m: ^Menu_Bar, services: ^platform.Services, id: platform.Menu_Id) -> []gfx.Menu_Item {
	groups := platform.menu_service_get_menu_actions(services.menus, id, services.context_keys)
	defer platform.menu_action_groups_destroy(groups)
	list := make([dynamic]^base.Action, context.temp_allocator)
	separator := base.Action{kind = .Separator}
	for g in groups {
		if len(g.actions) == 0 do continue
		if len(list) > 0 do append(&list, &separator)
		append(&list, ..g.actions)
	}
	return convert(m, services, list[:], id)
}

@(private = "file")
convert :: proc(m: ^Menu_Bar, services: ^platform.Services, actions: []^base.Action, menu: platform.Menu_Id) -> []gfx.Menu_Item {
	out := make([dynamic]gfx.Menu_Item, context.temp_allocator)
	if menu == platform.MENU_MENUBAR_RECENT_MENU do add_recents(m, &out)
	for action in actions {
		if action.kind == .Separator {
			if len(out) > 0 && out[len(out) - 1].role != .Separator do append(&out, gfx.Menu_Item{role = .Separator})
			continue
		}
		if sub := platform.submenu_item_action_of(action); sub != nil {
			items := convert(m, services, action.actions, sub.item.submenu)
			if len(items) > 0 do append(&out, gfx.Menu_Item{title = without_mnemonic(action.label), submenu = items})
			continue
		}
		item := command_item(m, services, action.id, without_mnemonic(action.label))
		item.disabled = !action.enabled
		item.checked = action.checked.? or_else false
		// Text fields of the system, for example in file dialogs, answer to these
		switch action.id {
		case "undo": item.role = .Undo
		case "redo": item.role = .Redo
		case "editor.action.clipboardCutAction": item.role = .Cut
		case "editor.action.clipboardCopyAction": item.role = .Copy
		case "editor.action.clipboardPasteAction": item.role = .Paste
		case "editor.action.selectAll": item.role = .Select_All
		}
		append(&out, item)
	}
	if len(out) > 0 && out[len(out) - 1].role == .Separator do pop(&out)
	return out[:]
}

@(private = "file")
command_item :: proc(m: ^Menu_Bar, services: ^platform.Services, id, title: string) -> gfx.Menu_Item {
	append(&m.entries, Menu_Bar_Entry{command = sh_clone(id)})
	item := gfx.Menu_Item{id = len(m.entries), title = title}
	keybinding, found := platform.keybinding_service_lookup_keybinding(services.keybindings, id).?
	if !found do return item
	if key, mods, ok := native_key(keybinding); ok do item.key, item.mods = key, mods
	else if label, has_label := keybinding.get_label(keybinding.data, context.temp_allocator).?; has_label {
		// Two chords, or a key that the system has no name for
		item.title = joined(title, " [", label, "]")
	}
	return item
}

@(private = "file")
add_recents :: proc(m: ^Menu_Bar, out: ^[dynamic]gfx.Menu_Item) {
	limits := [Recent_Kind]int{.Folder = 10, .Workspace = 10, .File = 10}
	add :: proc(m: ^Menu_Bar, out: ^[dynamic]gfx.Menu_Item, r: Recent) {
		append(&m.entries, Menu_Bar_Entry{path = sh_clone(r.path)})
		append(out, gfx.Menu_Item{id = len(m.entries), title = short_path(m.app, r.path)})
	}
	for r in m.app.recents.list do if r.kind != .File && limits[r.kind] > 0 {
		limits[r.kind] -= 1
		add(m, out, r)
	}
	before := len(out)
	if before > 0 do append(out, gfx.Menu_Item{role = .Separator})
	for r in m.app.recents.list do if r.kind == .File && limits[.File] > 0 {
		limits[.File] -= 1
		add(m, out, r)
	}
	if len(out) > 0 && out[len(out) - 1].role != .Separator do append(out, gfx.Menu_Item{role = .Separator})
}

// With ~ for the home folder; in the temp allocator.
@(private)
short_path :: proc(app: ^Application, path: string) -> string {
	home := app.paths.home
	if home != "" && strings.has_prefix(path, home) && len(path) > len(home) && path[len(home)] == '/' do return joined("~", path[len(home):])
	return strings.clone(path, context.temp_allocator)
}

// "&&Open File" without the mark; "&&&&" is an ampersand.
@(private)
without_mnemonic :: proc(label: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(label); i += 1 {
		if strings.has_prefix(label[i:], "&&&&") {
			strings.write_byte(&b, '&')
			i += 3
		} else if strings.has_prefix(label[i:], "&&") do i += 1
		else do strings.write_byte(&b, label[i])
	}
	return strings.to_string(b)
}

// The key as the DOM names it, from "shift+meta+LeftArrow". Only for a single chord.
@(private = "file")
native_key :: proc(keybinding: base.Resolved_Keybinding) -> (key: string, mods: gfx.Modifiers, ok: bool) {
	chords := keybinding.get_dispatch_chords(keybinding.data, context.temp_allocator)
	if len(chords) != 1 do return
	rest := chords[0].? or_return
	for {
		switch {
		case strings.has_prefix(rest, "ctrl+"): mods += {.Ctrl}; rest = rest[5:]
		case strings.has_prefix(rest, "shift+"): mods += {.Shift}; rest = rest[6:]
		case strings.has_prefix(rest, "alt+"): mods += {.Alt}; rest = rest[4:]
		case strings.has_prefix(rest, "meta+"): mods += {.Meta}; rest = rest[5:]
		case:
			switch rest {
			case "": return
			case "LeftArrow": key = "ArrowLeft"
			case "RightArrow": key = "ArrowRight"
			case "UpArrow": key = "ArrowUp"
			case "DownArrow": key = "ArrowDown"
			case "Enter", "Tab", "Escape", "Backspace", "Delete", "Home", "End", "PageUp", "PageDown", "Space": key = rest
			case:
				if len(rest) == 1 do key = strings.to_lower(rest, context.temp_allocator)
				else if rest[0] == 'F' && len(rest) <= 3 do key = rest
				else do return
			}
			return key, mods, true
		}
	}
}

@(private = "file")
on_select :: proc(data: rawptr, id: int) {
	m := (^Menu_Bar)(data)
	if id < 1 || id > len(m.entries) do return
	// The bar may be built again while the command runs
	entry := Menu_Bar_Entry{strings.clone(m.entries[id - 1].command, context.temp_allocator), strings.clone(m.entries[id - 1].path, context.temp_allocator)}
	w := m.app.active
	if entry.path != "" {
		application_open_paths({{path = entry.path}}, {window = w.id if w != nil else 0})
		return
	}
	if w != nil && !w.closing && w.phase >= .Ready {
		run_command_by_id(w, entry.command)
		return
	}
	if !m.app.started do return
	// Without a window most commands have nothing to act on; those that open something get one
	switch entry.command {
	case "workbench.action.newWindow": _ = application_open_window({})
	case:
		w = application_open_window({})
		if w != nil do w.close_state.command = sh_clone(entry.command)
	}
}
