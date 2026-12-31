// Menus. The app draws its menu bar itself; context menus can be native ones.
package gfx

import "base:runtime"
import "core:strings"
import win "core:sys/windows"

// There is no menu bar of the system. The app draws one (workbench/menu_bar.odin) and handles its shortcuts, so the items are not kept.
menu_set_bar :: proc(items: []Menu_Item, data: rawptr, on_select: Menu_Select) {
	app.menu_data, app.menu_call = data, on_select
}

@(private)
Popup :: struct {
	window:  ^Window_Impl,
	menu:    win.HMENU, // owned
	ids:     [dynamic]int, // of the entries, whose number is the index + 1
	pos:     Vec2,
	data:    rawptr,
	done:    Menu_Done,
}

@(private = "file")
build_menu :: proc(p: ^Popup, items: []Menu_Item) -> win.HMENU {
	menu := win.CreatePopupMenu()
	if menu == nil do return nil
	MIIM_STATE, MIIM_ID, MIIM_SUBMENU, MIIM_STRING, MIIM_FTYPE :: 0x1, 0x2, 0x4, 0x40, 0x100
	MFT_SEPARATOR, MFS_DISABLED, MFS_CHECKED :: 0x800, 0x3, 0x8
	for item, index in items {
		info := win.MENUITEMINFOW{cbSize = size_of(win.MENUITEMINFOW), fMask = MIIM_FTYPE}
		if item.role == .Separator {
			info.fType = MFT_SEPARATOR
			win.InsertMenuItemW(menu, u32(index), true, &info)
			continue
		}
		title, _ := strings.replace_all(item.title, "&", "&&", context.temp_allocator) // else it underlines a letter
		if label := shortcut_label(item.key, item.mods); label != "" do title = strings.concatenate({title, "\t", label}, context.temp_allocator)
		append(&p.ids, item.id)
		info.fMask |= MIIM_STATE | MIIM_ID | MIIM_STRING
		info.wID = u32(len(p.ids))
		info.fState = (MFS_DISABLED if item.disabled else 0) | (MFS_CHECKED if item.checked else 0)
		info.dwTypeData = win.LPWSTR(rawptr(wide(title)))
		if len(item.submenu) > 0 {
			info.fMask |= MIIM_SUBMENU
			info.hSubMenu = build_menu(p, item.submenu)
		}
		win.InsertMenuItemW(menu, u32(index), true, &info)
	}
	return menu
}

// Shows a context menu with its top-left corner at `pos` (window coordinates) on the next turn of the message loop, so it can be called
// from any event handler. `done` is called exactly once, unless the window was destroyed. Items are copied.
menu_popup :: proc(w: ^Window, items: []Menu_Item, pos: Vec2, data: rawptr, done: Menu_Done) {
	context.allocator = app.ctx.allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	p := new(Popup)
	p^ = {window = impl(w), pos = pos, data = data, done = done}
	p.ids.allocator = context.allocator
	p.menu = build_menu(p, items)
	app_post(p, popup_run)
}

@(private = "file")
popup_run :: proc(data: rawptr) {
	p := (^Popup)(data)
	defer {
		if p.menu != nil do win.DestroyMenu(p.menu) // with its submenus
		delete(p.ids)
		free(p, app.ctx.allocator)
	}
	w := p.window
	if !window_alive(w) do return
	window_enter(w)
	defer window_leave(w)
	previous := app.popup
	app.popup = p
	chosen: i32
	if p.menu != nil {
		at := POINT{i32(p.pos.x * w.scale + 0.5), i32(p.pos.y * w.scale + 0.5)}
		win.ClientToScreen(w.window, &at)
		LEFT_TOP, RIGHT_BUTTON, RETURN_COMMAND, NO_NOTIFY :: 0, 0x2, 0x100, 0x80
		// Runs its own message loop until the menu closes
		w.capture_moves = true
		chosen = TrackPopupMenuEx(p.menu, LEFT_TOP | RIGHT_BUTTON | RETURN_COMMAND | NO_NOTIFY, at.x, at.y, w.window, nil)
		w.capture_moves = false
	}
	app.popup = previous
	if w.destroyed do return
	sync_buttons(w)
	if w.destroyed || p.done == nil do return
	selected := chosen > 0 && int(chosen) <= len(p.ids)
	p.done(p.data, p.ids[chosen - 1] if selected else 0, selected)
}

// Closes an open context menu as if it was dismissed.
menu_popup_close :: proc() {
	if app.popup != nil do EndMenu()
}
