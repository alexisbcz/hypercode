// There are no native menus: the app draws its menu bar and context menus (platform.has_native_menu says so). These keep the promises of
// host.odin for a caller that does not ask first.
package gfx


// The app draws the menu bar in its title bar.
menu_set_bar :: proc(items: []Menu_Item, data: rawptr, on_select: Menu_Select) {}

@(private = "file")
Popup :: struct { window: ^Window_Impl, data: rawptr, done: Menu_Done }

// Reports a dismissed menu on the next turn of the loop.
menu_popup :: proc(w: ^Window, items: []Menu_Item, pos: Vec2, data: rawptr, done: Menu_Done) {
	context.allocator = app.ctx.allocator
	p := new(Popup)
	p^ = {impl(w), data, done}
	app_post(p, proc(data: rawptr) {
		p := (^Popup)(data)
		defer free(p)
		if window_alive(p.window) && p.done != nil do p.done(p.data, 0, false)
	})
}

menu_popup_close :: proc() {}
