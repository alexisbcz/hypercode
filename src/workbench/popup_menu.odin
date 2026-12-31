// Context menus of the shell: from the menu registry, or built from a few entries on the spot.
package workbench

import "hc:base"
import "hc:base_ui"
import "hc:platform"
import "hc:platform_ui"

@(private = "file")
Popup :: struct {
	menu: Popup_Menu,
}

// Shows a menu of the registry.
popup_menu_show :: proc(w: ^Workbench, menu: Popup_Menu) {
	p := sh_new(Popup)
	p.menu = menu
	platform_ui.context_menu_service_show(w.ui.context_menus, {
		delegate = {
			data = p,
			get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (^Popup)(data).menu.anchor},
			on_hide = proc(data: rawptr, _: bool) {
				p := (^Popup)(data)
				if p.menu.on_hide != nil do p.menu.on_hide(p.menu.data)
				sh_free_later(p)
			},
		},
		menu_id = menu.menu,
		menu_options = {args = menu.args, should_forward_args = len(menu.args) > 0},
		context_keys = menu.context_keys,
	})
}

@(private)
Simple_Menu :: struct {
	w:       ^Workbench,
	anchor:  base_ui.Context_Menu_Anchor,
	actions: [dynamic]^base.Action, // owned
	entries: [dynamic]^Simple_Menu_Entry,
}

@(private)
Simple_Menu_Entry :: struct {
	menu: ^Simple_Menu,
	run:  proc(m: ^Simple_Menu, id: string),
}

@(private)
simple_menu_create :: proc(w: ^Workbench) -> ^Simple_Menu {
	m := sh_new(Simple_Menu)
	m.w, m.actions.allocator, m.entries.allocator = w, sh_heap(), sh_heap()
	return m
}

@(private)
simple_menu_add :: proc(m: ^Simple_Menu, id, label: string, run: proc(m: ^Simple_Menu, id: string), checked: Maybe(bool) = nil, enabled := true) {
	entry := sh_new(Simple_Menu_Entry)
	entry.menu, entry.run = m, run
	append(&m.entries, entry)
	append(&m.actions, base.to_action({id = id, label = label, checked = checked, enabled = enabled, data = entry, callback = proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		entry := (^Simple_Menu_Entry)(data)
		entry.run(entry.menu, action.id)
		return nil
	}}))
}

@(private)
simple_menu_separator :: proc(m: ^Simple_Menu) {append(&m.actions, base.separator_create())}

// Shows the menu, which frees itself afterwards.
@(private)
simple_menu_show :: proc(m: ^Simple_Menu, anchor: base_ui.Context_Menu_Anchor) {
	m.anchor = anchor
	platform_ui.context_menu_service_show(m.w.ui.context_menus, {delegate = {
		data = m,
		get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (^Simple_Menu)(data).anchor},
		get_actions = proc(data: rawptr) -> []^base.Action {return (^Simple_Menu)(data).actions[:]},
		on_hide = proc(data: rawptr, _: bool) {
			// The chosen action still runs after the menu has gone
			base.set_timeout(0, data, proc(data: rawptr) {
				m := (^Simple_Menu)(data)
				for a in m.actions do base.action_destroy(a)
				for e in m.entries do free(e, sh_heap())
				delete(m.actions)
				delete(m.entries)
				free(m, sh_heap())
			})
		},
	}})
}
