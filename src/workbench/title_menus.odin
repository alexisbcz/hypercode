// The menu bar in the title bar, where the system has none for all programs, and the buttons that minimise, maximise and close the window.
// Behaviour follows vscode/src/vs/base/browser/ui/menu/menubar.ts and the custom menu bar of the title bar (MIT).
package workbench

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"

@(private)
Title_Menus :: struct {
	w:         ^Workbench,
	container: ^dom.Element, // left in the title bar
	buttons:   [dynamic]Title_Menu_Button,
	open:      int,  // index of the button whose menu is open, -1 = none
	switching: bool, // another menu opens as soon as this one is gone
	compact:   bool, // one button for all menus: a narrow window, or the setting
	visible:   bool,
	menu:      ^platform.Menu,
	timer:     base.Timer,
	own, of_buttons: base.Disposable_Store,
	maximize:  ^dom.Element,
}

@(private = "file")
Title_Menu_Button :: struct {
	id:       platform.Menu_Id, // "" = all menus
	mnemonic: rune, // lower case, 0 = none
	element:  ^dom.Element,
}

// An open menu with its actions, which are copies: it outlives a change of the registry.
@(private = "file")
Open_Menu :: struct {
	menus:   ^Title_Menus, // nil when the window has gone
	index:   int,
	window:  int,
	top:     [dynamic]^base.Action,
	all:     [dynamic]^base.Action, // owned
	recents: [dynamic]string, // owned
}

@(private = "file") NARROW :: 860 // with less room the menus are behind one button

@(private)
title_menus_create :: proc(w: ^Workbench, left, right: ^dom.Element) -> ^Title_Menus {
	t := sh_new(Title_Menus)
	t.w, t.open = w, -1
	t.buttons.allocator, t.own.items.allocator, t.of_buttons.items.allocator = sh_heap(), sh_heap(), sh_heap()
	t.container = sh_append(left, "title-menus no-drag")
	dom.set_attribute(t.container, "role", "menubar")
	t.menu = platform.menu_service_create_menu(w.services.menus, platform.MENU_MENUBAR_MAIN_MENU, w.services.context_keys)
	base.store_add(&t.own, platform.menu_subscribe(t.menu, t, proc(data: rawptr, _: platform.Menu_Change_Event) {schedule((^Title_Menus)(data))}))
	base.store_add(&t.own, base.subscribe(&w.services.configuration.on_did_change_configuration, t, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if sh_affects(e, platform.MENU_BAR_VISIBILITY_SETTING) do schedule((^Title_Menus)(data))
	}))
	// An open menu covers the window, so the pointer is followed from the root
	sh_listen(&t.own, w.doc.root, .Mouse_Move, t, proc(data: rawptr, e: ^dom.Event) {
		t := (^Title_Menus)(data)
		if t.open < 0 || t.switching do return
		for b, i in t.buttons do if box := dom.get_bounding_client_rect(b.element); i != t.open && e.client_x >= box.x && e.client_x < box.x + box.w && e.client_y >= box.y && e.client_y < box.y + box.h {
			t.switching = true
			platform_ui.context_view_service_hide(t.w.ui.context_views)
			t.switching = false
			show_menu(t, i)
			return
		}
	}, capture = true)
	sh_listen(&t.own, w.container, .Key_Down, t, proc(data: rawptr, e: ^dom.Event) {
		t := (^Title_Menus)(data)
		if e.default_prevented || !e.alt_key || e.ctrl_key || e.meta_key || e.shift_key || !sh_bool(t.w, "window.enableMenuBarMnemonics", true) do return
		r, size := utf8.decode_rune(e.key)
		if size == 0 || size != len(e.key) do return
		for b, i in t.buttons do if b.mnemonic != 0 && b.mnemonic == unicode.to_lower(r) {
			base_ui.event_helper_stop(e, true)
			show_menu(t, i)
			return
		}
	})
	build(t)

	controls := sh_append(right, "window-controls no-drag")
	button :: proc(t: ^Title_Menus, parent: ^dom.Element, icon: base.Theme_Icon, class, label: string, click: proc(data: rawptr, e: ^dom.Event)) -> ^dom.Element {
		el := sh_append(parent, class)
		dom.set_attribute(el, "role", "button")
		dom.set_attribute(el, "aria-label", label)
		sh_icon(el, icon)
		sh_listen(&t.own, el, .Click, t, click)
		return el
	}
	button(t, controls, base.CODICON_CHROME_MINIMIZE, "window-button", "Minimize", proc(data: rawptr, _: ^dom.Event) {gfx.window_minimize((^Title_Menus)(data).w.window)})
	t.maximize = button(t, controls, base.CODICON_CHROME_MAXIMIZE, "window-button", "Maximize", proc(data: rawptr, _: ^dom.Event) {gfx.window_toggle_maximized((^Title_Menus)(data).w.window)})
	button(t, controls, base.CODICON_CHROME_CLOSE, "window-button window-close", "Close", proc(data: rawptr, _: ^dom.Event) {window_close_by_user((^Title_Menus)(data).w)})

	when ODIN_OS == .Linux do gfx.window_set_title_area(w.window, w, proc(data: rawptr, pos: gfx.Vec2) -> bool {
		w := (^Workbench)(data)
		if w.doc == nil || w.closing || w.title_bar == nil do return false
		zoom := window_zoom_factor(w)
		el := dom.element_from_point(w.doc, f64(pos.x) / zoom, f64(pos.y) / zoom)
		return el != nil && dom.contains(w.title_bar.element, el) && !base_ui.has_parent_with_class(el, "no-drag", stop_at_node = w.title_bar.element)
	})
	return t
}

@(private)
title_menus_destroy :: proc(t: ^Title_Menus) {
	if t == nil do return
	if t.open >= 0 do platform_ui.context_view_service_hide(t.w.ui.context_views)
	when ODIN_OS == .Linux do gfx.window_set_title_area(t.w.window, nil, nil)
	sh_clear_timer(&t.timer)
	platform.menu_destroy(t.menu)
	base.store_destroy(&t.of_buttons)
	base.store_destroy(&t.own)
	delete(t.buttons)
	sh_free_later(t)
}

// The state may change after the size has.
@(private)
title_menus_state :: proc(w: ^Workbench, state: gfx.Window_State) {
	if w.title_bar == nil || w.title_bar.menus == nil do return
	t := w.title_bar.menus
	sh_show(t.maximize.parent, !state.fullscreen)
	icon := t.maximize.first
	dom.toggle_class(icon, "codicon-chrome-maximize", !state.maximized)
	dom.toggle_class(icon, "codicon-chrome-restore", state.maximized)
	dom.set_attribute(t.maximize, "aria-label", "Restore" if state.maximized else "Maximize")
}

@(private)
title_menus_layout :: proc(t: ^Title_Menus, width: f64) {
	title_menus_state(t.w, gfx.window_state(t.w.window))
	when ODIN_OS == .Windows {
		// The system asks where the buttons are, for its snap menu
		box, zoom := dom.get_bounding_client_rect(t.maximize.parent), window_zoom_factor(t.w)
		gfx.window_set_controls_position(t.w.window, gfx.Vec2{f32(box.x * zoom), f32(box.y * zoom)})
	}
	compact := width < NARROW || platform.get_menu_bar_visibility(t.w.services.configuration) == .Compact
	if compact != t.compact {
		t.compact = compact
		schedule(t)
	}
}

@(private = "file")
schedule :: proc(t: ^Title_Menus) {
	if t.timer != 0 do return
	t.timer = base.set_timeout(0, t, proc(data: rawptr) {
		t := (^Title_Menus)(data)
		t.timer = 0
		if t.open >= 0 do return // on_hide builds it
		build(t)
	})
}

@(private = "file")
build :: proc(t: ^Title_Menus) {
	base.store_clear(&t.of_buttons)
	clear(&t.buttons)
	dom.clear_children(t.container)
	visibility := platform.get_menu_bar_visibility(t.w.services.configuration)
	sh_show(t.container, visibility != .Hidden)
	add :: proc(t: ^Title_Menus, id: platform.Menu_Id, label: string) -> ^dom.Element {
		el := sh_append(t.container, "title-menu")
		dom.set_attribute(el, "role", "menuitem")
		dom.set_attribute(el, "aria-haspopup", "true")
		dom.set_attribute(el, "aria-label", without_mnemonic(label))
		append(&t.buttons, Title_Menu_Button{id = id, element = el})
		sh_listen(&t.of_buttons, el, .Mouse_Down, t, proc(data: rawptr, e: ^dom.Event) {
			if e.button != 0 do return
			t := (^Title_Menus)(data)
			base_ui.event_helper_stop(e, true)
			for b, i in t.buttons do if dom.contains(b.element, e.target) do show_menu(t, i)
		})
		return el
	}
	if t.compact {
		sh_icon(add(t, "", "Application Menu"), base.CODICON_MENU)
		return
	}
	groups := platform.menu_service_get_menu_actions(t.w.services.menus, platform.MENU_MENUBAR_MAIN_MENU, t.w.services.context_keys)
	defer platform.menu_action_groups_destroy(groups)
	for g in groups do for action in g.actions {
		sub := platform.submenu_item_action_of(action)
		if sub == nil || len(action.actions) == 0 do continue
		dom.set_text_utf8(add(t, sub.item.submenu, action.label), without_mnemonic(action.label))
		if title := sub.item.title.mnemonic_title; strings.contains(title, "&&") {
			r, _ := utf8.decode_rune(title[strings.index(title, "&&") + 2:])
			t.buttons[len(t.buttons) - 1].mnemonic = unicode.to_lower(r)
		}
	}
}

// Copies the actions of the registry, with the recent files where they belong.
@(private = "file")
add_actions :: proc(m: ^Open_Menu, out: ^[dynamic]^base.Action, actions: []^base.Action, menu: platform.Menu_Id) {
	separate :: proc(m: ^Open_Menu, out: ^[dynamic]^base.Action) {
		if len(out) == 0 || out[len(out) - 1].kind == .Separator do return
		separator := base.separator_create()
		append(&m.all, separator)
		append(out, separator)
	}
	if menu == platform.MENU_MENUBAR_RECENT_MENU do for files in ([2]bool{false, true}) {
		count := 0
		for r in the_application.recents.list do if (r.kind == .File) == files && count < 10 {
			count += 1
			append(&m.recents, sh_clone(r.path))
			action := base.to_action({id = "recent", label = short_path(the_application, r.path), data = m, callback = proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
				m := (^Open_Menu)(data)
				for r in m.recents do if short_path(the_application, r) == action.label {
					application_open_paths({{path = strings.clone(r, context.temp_allocator)}}, {window = m.window})
					break
				}
				return nil
			}})
			append(&m.all, action)
			append(out, action)
		}
		separate(m, out)
	}
	for action in actions {
		if action.kind == .Separator {
			separate(m, out)
			continue
		}
		copied: ^base.Action
		if sub := platform.submenu_item_action_of(action); sub != nil {
			children := make([dynamic]^base.Action, context.temp_allocator)
			add_actions(m, &children, action.actions, sub.item.submenu)
			if len(children) == 0 do continue
			copied = base.submenu_action_create(action.id, without_mnemonic(action.label), children[:])
		} else {
			copied = base.to_action({id = action.id, label = without_mnemonic(action.label), enabled = action.enabled, checked = action.checked, data = m, callback = proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
				if w := application_get_window((^Open_Menu)(data).window); w != nil do run_command_by_id(w, action.id)
				return nil
			}})
		}
		append(&m.all, copied)
		append(out, copied)
	}
	if len(out) > 0 && out[len(out) - 1].kind == .Separator do pop(out)
}

@(private = "file")
open_menu_free :: proc(m: ^Open_Menu) {
	for a in m.all do base.action_destroy(a)
	for r in m.recents do sh_drop(r)
	delete(m.top)
	delete(m.all)
	delete(m.recents)
	free(m, sh_heap())
}

@(private = "file")
show_menu :: proc(t: ^Title_Menus, index: int) {
	w := t.w
	m := sh_new(Open_Menu)
	m.menus, m.index, m.window = t, index, w.id
	m.top.allocator, m.all.allocator, m.recents.allocator = sh_heap(), sh_heap(), sh_heap()
	id := t.buttons[index].id
	groups := platform.menu_service_get_menu_actions(w.services.menus, id if id != "" else platform.MENU_MENUBAR_MAIN_MENU, w.services.context_keys)
	defer platform.menu_action_groups_destroy(groups)
	list := make([dynamic]^base.Action, context.temp_allocator)
	separator := base.Action{kind = .Separator}
	for g in groups {
		if len(g.actions) == 0 do continue
		if len(list) > 0 && id != "" do append(&list, &separator)
		append(&list, ..g.actions)
	}
	add_actions(m, &m.top, list[:], id)
	if len(m.top) == 0 {
		open_menu_free(m)
		return
	}
	t.open = index
	dom.add_class(t.buttons[index].element, "open")
	platform_ui.context_menu_service_show(w.ui.context_menus, {delegate = {
		data = m,
		get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {
			m := (^Open_Menu)(data)
			return m.menus.buttons[m.index].element
		},
		get_actions = proc(data: rawptr) -> []^base.Action {return (^Open_Menu)(data).top[:]},
		on_hide = proc(data: rawptr, _: bool) {
			m := (^Open_Menu)(data)
			t := m.menus
			if t.open == m.index && m.index < len(t.buttons) {
				dom.remove_class(t.buttons[m.index].element, "open")
				t.open = -1
				if !t.switching do schedule(t)
			}
			// The chosen action still runs after the menu has gone
			base.set_timeout(0, m, proc(data: rawptr) {open_menu_free((^Open_Menu)(data))})
		},
	}})
}
