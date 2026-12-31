// Ported from vscode/src/vs/workbench/services/contextmenu/electron-browser/contextmenuService.ts (NativeContextMenuService) (MIT)
// Context menus drawn by the system, for menus that need no rendering of their own.
package base_ui

import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:gfx"

Native_Context_Menu_Options :: struct {
	// Shows the menus that the system cannot: see context_menu_is_native_capable and `prefer_custom`. Without it every menu is native.
	fallback:        Maybe(Context_Menu_Provider),
	data:            rawptr, // for the callbacks; all of them are optional
	prefer_custom:   proc(data: rawptr, delegate: ^Context_Menu_Delegate) -> bool,
	get_key_binding: proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding, // for delegates that do not tell
	get_group_title: proc(data: rawptr, action: ^base.Action) -> string, // see Menu_Options
}

Native_Context_Menu :: struct {
	doc:                      ^dom.Document,
	options:                  Native_Context_Menu_Options,
	open:                     ^Native_Menu_Session,
	on_did_show_context_menu: base.Emitter(struct{}), // native menus only
	on_did_hide_context_menu: base.Emitter(struct{}),
}

// An open menu. It outlives a service that goes away first.
@(private)
Native_Menu_Session :: struct {
	service:  ^Native_Context_Menu,
	delegate: Context_Menu_Delegate,
	actions:  [dynamic]^base.Action, // borrowed; the index is the id of the menu item
}

// The service of a window. Free with native_context_menu_destroy.
native_context_menu_create :: proc(doc: ^dom.Document, options := Native_Context_Menu_Options{}) -> ^Native_Context_Menu {
	m := w_new(Native_Context_Menu)
	m.doc = doc
	m.options = options
	return m
}

native_context_menu_destroy :: proc(m: ^Native_Context_Menu) {
	if m.open != nil {
		m.open.service = nil
		gfx.menu_popup_close()
	}
	base.emitter_destroy(&m.on_did_show_context_menu)
	base.emitter_destroy(&m.on_did_hide_context_menu)
	w_free_later(m)
}

// For everything that opens context menus: dropdowns, tool bars, buttons with a dropdown.
native_context_menu_provider :: proc(m: ^Native_Context_Menu) -> Context_Menu_Provider {
	return {m, proc(data: rawptr, delegate: Context_Menu_Delegate) {native_context_menu_show((^Native_Context_Menu)(data), delegate)}}
}

// False when an entry shows content that only a drawn menu can host. An action that can `run` opens its content on its own instead.
context_menu_is_native_capable :: proc(actions: []^base.Action) -> bool {
	for a in actions {
		if content := menu_content_action_of(a); content != nil && content.run == nil do return false
		if a.kind == .Submenu && !submenu_is_native_capable(a, nil) do return false
	}
	return true
}

@(private = "file")
Submenu_Path :: struct {
	id:     string,
	parent: ^Submenu_Path,
}

@(private = "file")
is_cycle :: proc(id: string, path: ^Submenu_Path) -> bool {
	for p := path; p != nil; p = p.parent do if p.id == id do return true
	return false
}

@(private = "file")
submenu_is_native_capable :: proc(menu: ^base.Action, parent: ^Submenu_Path) -> bool {
	if is_cycle(menu.id, parent) do return true
	path := Submenu_Path{menu.id, parent}
	for a in menu.actions {
		if content := menu_content_action_of(a); content != nil && content.run == nil do return false
		if a.kind == .Submenu && !submenu_is_native_capable(a, &path) do return false
	}
	return true
}

native_context_menu_show :: proc(m: ^Native_Context_Menu, delegate: Context_Menu_Delegate) {
	d := delegate
	actions := d.get_actions(d.data)
	if len(actions) == 0 do return
	if fallback, ok := m.options.fallback.?; ok {
		custom := m.options.prefer_custom != nil && m.options.prefer_custom(m.options.data, &d)
		if custom || !context_menu_is_native_capable(actions) {
			fallback.show_context_menu(fallback.data, d)
			return
		}
	}

	anchor := d.get_anchor(d.data)
	doc := m.doc
	pos: gfx.Vec2
	switch a in anchor {
	case ^dom.Element:
		doc = a.doc
		pos = element_position(a, &d)
	case Standard_Mouse_Event:
		if a.target != nil do doc = a.target.doc
		pos = {f32(a.posx), f32(a.posy)}
	case base.Anchor: pos = {f32(a.x), f32(a.y)}
	}
	window := (^gfx.Window)(doc.host.data)
	if window == nil do return

	if m.open != nil do gfx.menu_popup_close() // its session ends by itself
	session := w_new(Native_Menu_Session)
	session.service = m
	session.delegate = d
	session.actions.allocator = ui_heap()
	items := create_menu(session, actions, nil)
	m.open = session
	gfx.menu_popup(window, items, pos, session, on_done)
	if d.on_show != nil do d.on_show(d.data)
	base.fire(&m.on_did_show_context_menu, struct{}{})
}

@(private = "file")
element_position :: proc(el: ^dom.Element, d: ^Context_Menu_Delegate) -> gfx.Vec2 {
	r := dom.get_bounding_client_rect(el)
	x, y := r.x, r.y
	width, height := el.doc.width, el.doc.height
	if r.x < 0 || r.y < 0 || r.x + r.w > width || r.y + r.h > height {
		// Partly out of view: the visible corner at the bottom right
		x, y = clamp(r.x + r.w, 0, width), clamp(r.y + r.h, 0, height)
	} else {
		if d.anchor_alignment == .Right do x += r.w
		if d.anchor_axis_alignment != .Horizontal do y += r.h
	}
	when base.IS_MACINTOSH do y += 4 // the padding at the top of a native menu
	return {f32(x), f32(y)}
}

// ---- items, in temp memory ----

@(private = "file")
native_title :: proc(label: string) -> string {
	return strings.trim_space(clean_mnemonic(base.strip_icons(label, context.temp_allocator), context.temp_allocator))
}

@(private = "file")
create_menu :: proc(s: ^Native_Menu_Session, entries: []^base.Action, path: ^Submenu_Path) -> []gfx.Menu_Item {
	items := make([dynamic]gfx.Menu_Item, context.temp_allocator)
	o := &s.service.options
	// The title of a group becomes a disabled item at its start. It is the label of the separator before the group, or else the group
	// title of its first action.
	separator_label := ""
	is_group_start := true
	for entry in entries {
		if entry.kind == .Separator {
			is_group_start = true
			separator_label = entry.label
			if entry.label != "" && len(items) == 0 do continue // a header at the start needs no separator
			append(&items, gfx.Menu_Item{role = .Separator})
			continue
		}
		if is_group_start {
			is_group_start = false
			title := separator_label
			if title == "" && o.get_group_title != nil do title = o.get_group_title(o.data, entry)
			if title != "" do append(&items, gfx.Menu_Item{id = -1, title = native_title(title), disabled = true})
		}
		if entry.kind == .Submenu {
			if is_cycle(entry.id, path) do continue
			child := Submenu_Path{entry.id, path}
			append(&items, gfx.Menu_Item{id = -1, title = native_title(entry.label), submenu = create_menu(s, entry.actions, &child)})
			continue
		}
		append(&items, create_item(s, entry))
	}
	return items[:]
}

@(private = "file")
create_item :: proc(s: ^Native_Menu_Session, entry: ^base.Action) -> gfx.Menu_Item {
	keys := modifier_key_emitter_get_instance().key_status
	action := base.get_action_for_alt_mode(entry, keys.alt_key, keys.shift_key)
	label := action.label
	if content := menu_content_action_of(action); content != nil && content.native_label != "" do label = content.native_label
	item := gfx.Menu_Item {
		id       = len(s.actions),
		title    = native_title(label),
		disabled = !action.enabled,
		checked  = action.checked.? or_else false,
	}
	append(&s.actions, action)

	d, o := &s.delegate, &s.service.options
	keybinding: ^base.Resolved_Keybinding
	if d.get_key_binding != nil do keybinding = d.get_key_binding(d.data, action)
	else if o.get_key_binding != nil do keybinding = o.get_key_binding(o.data, action)
	if keybinding == nil do return item
	if key, mods, ok := menu_accelerator(keybinding); ok {
		item.key, item.mods = key, mods
	} else if text, has_label := keybinding.get_label(keybinding.data, context.temp_allocator).?; has_label && text != "" {
		item.title = strings.concatenate({item.title, " [", text, "]"}, context.temp_allocator)
	}
	return item
}

// getElectronMenuAccelerator: only a single chord of a key that a menu can show. The key is a DOM key name in temp or static memory.
// Menus match characters, so a key that depends on the keyboard layout counts as what it types there: Cmd+X is "[KeyX]" to the dispatcher.
menu_accelerator :: proc(keybinding: ^base.Resolved_Keybinding) -> (key: string, mods: gfx.Modifiers, ok: bool) {
	chords := keybinding.get_chords(keybinding.data, context.temp_allocator)
	dispatch := keybinding.get_dispatch_chords(keybinding.data, context.temp_allocator)
	if len(chords) != 1 || len(dispatch) != 1 do return
	chord := chords[0]
	rest := dispatch[0].? or_return
	if chord.ctrl_key do mods += {.Ctrl}
	if chord.shift_key do mods += {.Shift}
	if chord.alt_key do mods += {.Alt}
	if chord.meta_key do mods += {.Meta}
	for prefix in ([4]string{"ctrl+", "shift+", "alt+", "meta+"}) do rest = strings.trim_prefix(rest, prefix)
	switch rest {
	case "UpArrow": return "ArrowUp", mods, true
	case "DownArrow": return "ArrowDown", mods, true
	case "LeftArrow": return "ArrowLeft", mods, true
	case "RightArrow": return "ArrowRight", mods, true
	case "Enter", "Escape", "Tab", "Backspace", "Delete", "Home", "End", "PageUp", "PageDown", "Space": return rest, mods, true
	}
	is_scan_code := len(rest) > 1
	if is_scan_code {
		if rest[0] == '[' do rest = chord.key_label.? or_else ""
	}
	if (len(rest) == 2 || len(rest) == 3) && rest[0] == 'F' && rest[1] >= '1' && rest[1] <= '9' do return rest, mods, true
	if len(rest) != 1 || rest[0] <= ' ' || rest[0] > '~' do return "", {}, false
	letter := rest[0] >= 'a' && rest[0] <= 'z' || rest[0] >= 'A' && rest[0] <= 'Z'
	// AppKit can take Shift with punctuation for the character without Shift
	if is_scan_code && chord.shift_key && !letter do return "", {}, false
	return strings.to_lower(rest, context.temp_allocator), mods, true
}

@(private = "file")
on_done :: proc(data: rawptr, id: int, selected: bool) {
	s := (^Native_Menu_Session)(data)
	d := s.delegate
	service := s.service
	action: ^base.Action
	if selected && id >= 0 && id < len(s.actions) do action = s.actions[id]
	delete(s.actions)
	if service != nil && service.open == s do service.open = nil
	free(s, ui_heap())

	m := modifier_key_emitter_get_instance()
	event := Context_Menu_Event {
		shift_key = m.key_status.shift_key,
		ctrl_key  = m.key_status.ctrl_key,
		alt_key   = m.key_status.alt_key,
		meta_key  = m.key_status.meta_key,
	}
	// The menu is gone before its action runs.
	if d.on_hide != nil do d.on_hide(d.data, false)
	modifier_key_emitter_reset_key_status(m)
	if service != nil do base.fire(&service.on_did_hide_context_menu, struct{}{})

	if action == nil || !action.enabled do return
	ctx := d.get_actions_context(d.data, event) if d.get_actions_context != nil else nil
	if d.action_runner != nil do base.action_runner_run(d.action_runner, action, ctx)
	else do base.promise_release(base.action_run(action, ctx))
}
