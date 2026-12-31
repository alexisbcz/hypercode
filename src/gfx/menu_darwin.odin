// Menu bar and context menus.
package gfx

import "base:runtime"
import "core:strings"
import NS "core:sys/darwin/Foundation"

@(private = "file")
Role_Info :: struct { action: cstring, first_responder: bool } // else the target is NSApp

@(private = "file")
role_info :: proc(role: Menu_Role) -> Role_Info {
	switch role {
	case .About:              return {"orderFrontStandardAboutPanel:", false}
	case .Hide:               return {"hide:", false}
	case .Hide_Others:        return {"hideOtherApplications:", false}
	case .Show_All:           return {"unhideAllApplications:", false}
	case .Quit:               return {"terminate:", false}
	case .Bring_All_To_Front: return {"arrangeInFront:", false}
	case .Emoji_Panel:        return {"orderFrontCharacterPalette:", false}
	case .Undo:               return {"undo:", true}
	case .Redo:               return {"redo:", true}
	case .Cut:                return {"cut:", true}
	case .Copy:               return {"copy:", true}
	case .Paste:              return {"paste:", true}
	case .Select_All:         return {"selectAll:", true}
	case .Minimize:           return {"performMiniaturize:", true}
	case .Zoom:               return {"performZoom:", true}
	case .Toggle_Fullscreen:  return {"toggleFullScreen:", true}
	case .None, .Separator, .Services, .Window_Menu, .Help_Menu:
	}
	return {}
}

@(private = "file")
build_menu :: proc(title: string, items: []Menu_Item, action: cstring) -> id { // autoreleased
	menu := send(id, send(id, send(id, class("NSMenu"), "alloc"), "initWithTitle:", ns_string(title)), "autorelease")
	send(nil, menu, "setAutoenablesItems:", NO)
	for item in items {
		if item.role == .Separator {
			send(nil, menu, "addItem:", send(id, class("NSMenuItem"), "separatorItem"))
			continue
		}
		info := role_info(item.role)
		has_submenu := len(item.submenu) > 0 || item.role == .Services || item.role == .Window_Menu || item.role == .Help_Menu
		sel: SEL
		if info.action != nil do sel = selector(info.action)
		else if !has_submenu do sel = selector(action)
		entry := send(
			id, send(id, class("NSMenuItem"), "alloc"), "initWithTitle:action:keyEquivalent:",
			ns_string(item.title), sel, ns_string(key_equivalent(item.key)),
		)
		mask: uint
		if .Shift in item.mods do mask |= FLAG_SHIFT
		if .Ctrl in item.mods do mask |= FLAG_CTRL
		if .Alt in item.mods do mask |= FLAG_ALT
		if .Meta in item.mods do mask |= FLAG_META
		send(nil, entry, "setKeyEquivalentModifierMask:", mask)
		send(nil, entry, "setTag:", item.id)
		send(nil, entry, "setEnabled:", NS.BOOL(!item.disabled))
		send(nil, entry, "setState:", int(1) if item.checked else int(0))
		if !has_submenu && !info.first_responder {
			send(nil, entry, "setTarget:", app.ns if info.action != nil else app.delegate)
		}
		if has_submenu {
			submenu := build_menu(item.title, item.submenu, action)
			send(nil, entry, "setSubmenu:", submenu)
			#partial switch item.role {
			case .Services:    send(nil, app.ns, "setServicesMenu:", submenu)
			case .Window_Menu: send(nil, app.ns, "setWindowsMenu:", submenu)
			case .Help_Menu:   send(nil, app.ns, "setHelpMenu:", submenu)
			}
		}
		send(nil, menu, "addItem:", entry)
		release(entry)
	}
	return menu
}

// Replaces the menu bar. The first item's submenu becomes the application menu. `on_select` gets the ids of chosen items; the
// key bindings of a window (Key_Event handled = true) win over menu shortcuts. Call again to change titles, check marks or
// enabled states. Everything is copied.
menu_set_bar :: proc(items: []Menu_Item, data: rawptr, on_select: Menu_Select) {
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	app.menu_data, app.menu_call = data, on_select
	send(nil, app.ns, "setMainMenu:", build_menu("", items, "hcMenu:"))
}

@(private)
menu_install_default :: proc() {
	name := string_from_ns(send(id, send(id, class("NSProcessInfo"), "processInfo"), "processName"))
	joined :: proc(a, b: string) -> string { return strings.concatenate({a, b}, context.temp_allocator) }
	menu_set_bar({
		{title = name, submenu = {
			{role = .About, title = joined("About ", name)},
			{role = .Separator},
			{role = .Services, title = "Services"},
			{role = .Separator},
			{role = .Hide, title = joined("Hide ", name), key = "h", mods = {.Meta}},
			{role = .Hide_Others, title = "Hide Others", key = "h", mods = {.Meta, .Alt}},
			{role = .Show_All, title = "Show All"},
			{role = .Separator},
			{role = .Quit, title = joined("Quit ", name), key = "q", mods = {.Meta}},
		}},
		{title = "Edit", submenu = {
			{role = .Undo, title = "Undo", key = "z", mods = {.Meta}},
			{role = .Redo, title = "Redo", key = "z", mods = {.Meta, .Shift}},
			{role = .Separator},
			{role = .Cut, title = "Cut", key = "x", mods = {.Meta}},
			{role = .Copy, title = "Copy", key = "c", mods = {.Meta}},
			{role = .Paste, title = "Paste", key = "v", mods = {.Meta}},
			{role = .Select_All, title = "Select All", key = "a", mods = {.Meta}},
		}},
		{role = .Window_Menu, title = "Window", submenu = {
			{role = .Minimize, title = "Minimize", key = "m", mods = {.Meta}},
			{role = .Zoom, title = "Zoom"},
			{role = .Toggle_Fullscreen, title = "Toggle Full Screen", key = "f", mods = {.Meta, .Ctrl}},
			{role = .Separator},
			{role = .Bring_All_To_Front, title = "Bring All to Front"},
		}},
	}, nil, nil)
}

@(private)
menu_action :: proc "c" (self: id, _: SEL, sender: id) {
	context = app.ctx
	if app.menu_call == nil do return
	// A shortcut pressed in a file panel or alert must not act on the editor behind it.
	if key_window := send(id, app.ns, "keyWindow"); key_window != nil && !is_kind(key_window, "HypercodeWindow") do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	app.menu_call(app.menu_data, send(int, sender, "tag"))
}

// ---- Context menus

@(private)
Popup :: struct {
	window:   ^Window_Impl,
	menu:     id, // owned
	pos:      Vec2,
	data:     rawptr,
	done:     Menu_Done,
	selected: bool,
	id:       int,
}

// Shows a context menu with its top-left corner at `pos` (window coordinates) on the next run-loop turn, so it can be called
// from any event handler. `done` is called exactly once, unless the window was destroyed. Items are copied.
menu_popup :: proc(w: ^Window, items: []Menu_Item, pos: Vec2, data: rawptr, done: Menu_Done) {
	context.allocator = app.ctx.allocator
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	p := new(Popup)
	p^ = {window = impl(w), menu = retain(build_menu("", items, "hcPopup:")), pos = pos, data = data, done = done}
	app_post(p, popup_run)
}

@(private = "file")
popup_run :: proc(data: rawptr) {
	p := (^Popup)(data)
	defer {
		release(p.menu)
		free(p)
	}
	w := p.window
	if !window_alive(w) do return
	window_enter(w)
	defer window_leave(w)
	previous := app.popup
	app.popup = p
	// Runs its own event loop until the menu closes; the action is sent before it returns.
	send(bool, p.menu, "popUpMenuPositioningItem:atLocation:inView:", id(nil), NSPoint{f64(p.pos.x), f64(p.pos.y)}, w.view)
	app.popup = previous
	if w.destroyed do return
	sync_buttons(w)
	if p.done != nil do p.done(p.data, p.id, p.selected)
}

// Closes an open context menu as if it was dismissed.
menu_popup_close :: proc() {
	if app.popup != nil do send(nil, app.popup.menu, "cancelTracking")
}

@(private)
popup_action :: proc "c" (self: id, _: SEL, sender: id) {
	if app.popup == nil do return
	app.popup.selected = true
	app.popup.id = send(int, sender, "tag")
}
