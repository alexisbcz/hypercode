// Ported from pierrecomputer/pierre/packages/trees/src/render/FileTreeView.tsx (Apache-2.0)
// The context menu: which row it belongs to, the floating button that opens it, and when it closes. Its content comes from the
// application, see Context_Menu_Composition.
package trees

import "hc:base"
import "hc:dom"

@(private)
view_listen_menu :: proc(v: ^File_Tree_View) {
	dom.add_listener(v.trigger, .Mouse_Down, v, proc(data: rawptr, e: ^dom.Event) {dom.prevent_default(e)})
	dom.add_listener(v.trigger, .Click, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^File_Tree_View)data
		dom.prevent_default(e)
		dom.stop_propagation(e)
		if !view_enter(v) do return
		defer view_leave(v)
		if v.menu.open {
			view_close_menu(v)
			return
		}
		path := get_trigger_path(v)
		if v.is_scrolling || !v.has_menu_button || get_anchor_row(v, path) == nil do return
		view_open_menu(v, path, .Button)
	})
	dom.add_listener(v.wash, .Mouse_Down, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^File_Tree_View)data
		dom.prevent_default(e)
		if !view_enter(v) do return
		defer view_leave(v)
		view_close_menu(v)
	}, {capture = true})
	dom.add_listener(v.wash, .Wheel, v, proc(data: rawptr, e: ^dom.Event) {
		dom.prevent_default(e)
		dom.stop_propagation(e)
	}, {capture = true})
}

@(private)
is_in_menu :: proc(v: ^File_Tree_View, e: ^dom.Event) -> bool {
	for n in e.path {
		if n.kind != .Element do continue
		if n == v.anchor || n == v.slots.content[.Context_Menu] do return true
		if dom.get_attribute(n, "data-file-tree-context-menu-root") == "true" do return true
	}
	return false
}

@(private)
on_context_menu :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	r := row_from_node(v, e.target)
	if r == nil || e.target == v.rename_input || !v.menu_enabled || e.default_prevented do return
	dom.prevent_default(e)
	if v.is_scrolling || !v.menu_right_click || !view_enter(v) do return
	defer view_leave(v)
	path := clone_temp(row_element_path(r))
	view_open_menu(v, path, .Right_Click, dom.Box{e.client_x, e.client_y, 0, 0})
}

@(private)
view_open_menu :: proc(v: ^File_Tree_View, path: string, source: Menu_Source, point: Maybe(dom.Box) = nil) {
	row, found := fetch_row(v, path)
	if !found || !has_item(v, path) do return
	m := &v.menu
	// Opening the menu that is open already keeps it.
	is_same := m.open && m.path == path && m.source == source
	if m.open && !is_same do view_menu_dismiss(v)
	if is_sticky_path(v, path) {
		// The focus moves to the row behind the copy without scrolling to it.
		keep_scroll_for(v, path, get_scroll_top(v))
		v.owns_focus = true
		set_active_path(v, path)
	}
	set_path(v, &m.name, get_row_name(v, row))
	set_path(v, &m.path, path)
	m.kind, m.source, m.point = row.kind, source, point
	m.restore_focus = true
	if !is_same {
		v.next_menu_token += 1
		m.token = v.next_menu_token
		m.shown = false
	}
	m.open = true
	v.dirty += {.State}
	file_tree_controller_focus_path(v.controller, m.path)
	if v.outside_mouse == {} do v.outside_mouse = dom.add_listener(v.doc.root, .Mouse_Down, v, on_outside_mouse_down, {capture = true})
	if v.outside_key == {} do v.outside_key = dom.add_listener(v.doc.root, .Key_Down, v, on_outside_key_down, {capture = true})
}

@(private = "file")
on_outside_mouse_down :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	// Inside of the tree the wash handles it.
	if is_in_menu(v, e) || e.target != nil && dom.contains_composed(v.slots.host, e.target) do return
	if !view_enter(v) do return
	defer view_leave(v)
	view_close_menu(v)
}

@(private = "file")
on_outside_key_down :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if e.key != "Escape" do return
	dom.prevent_default(e)
	dom.stop_propagation(e)
	if !view_enter(v) do return
	defer view_leave(v)
	view_close_menu(v)
}

// Takes the menu away without callbacks except on_close, and without moving the focus.
@(private)
view_menu_dismiss :: proc(v: ^File_Tree_View) {
	m := &v.menu
	if !m.open do return
	was_shown := m.shown
	m.open, m.shown = false, false
	base.dispose(&v.outside_mouse)
	base.dispose(&v.outside_key)
	slot_host_set_content(v.slots, .Context_Menu, nil)
	v.dirty += {.State}
	menu := &v.composition.context_menu
	if was_shown && menu.on_close != nil do menu.on_close(menu.data)
}

@(private)
view_close_menu :: proc(v: ^File_Tree_View, restore_focus := true) {
	if !v.menu.open do return
	restore := v.menu.restore_focus && restore_focus
	path := clone_temp(v.menu.path)
	view_menu_dismiss(v)
	if restore && !v.destroyed do restore_tree_focus(v, path)
}

// Closes the context menu. `token` is the one of the Context_Menu_Open_Context; a menu that has been replaced cannot close its
// successor. 0 closes any menu.
file_tree_view_close_context_menu :: proc(v: ^File_Tree_View, restore_focus := true, token := 0) {
	if !v.menu.open || token != 0 && token != v.menu.token || !view_enter(v) do return
	defer view_leave(v)
	view_close_menu(v, restore_focus)
}

// Gives the focus back to the row of the menu while the menu stays open.
file_tree_view_restore_focus :: proc(v: ^File_Tree_View) {
	if !v.menu.restore_focus || !view_enter(v) do return
	defer view_leave(v)
	restore_tree_focus(v, v.menu.path)
}

// The row that the floating button belongs to.
@(private = "file")
get_trigger_path :: proc(v: ^File_Tree_View) -> string {
	if v.menu.open do return v.menu.path
	if v.last_interaction == .Pointer && v.hover_path != "" do return v.hover_path
	if v.has_menu_button && v.owns_focus && get_anchor_row(v, v.controller.focused_path) != nil do return v.controller.focused_path
	return v.hover_path
}

// Places the button and the menu, and asks the application for the menu's content after it was opened.
@(private)
view_menu_update :: proc(v: ^File_Tree_View) {
	m := &v.menu
	r: ^Row_Element
	if v.has_menu_button || m.open do r = get_anchor_row(v, get_trigger_path(v))
	by_pointer := m.open && m.source == .Right_Click
	button_visible := v.has_menu_button && !by_pointer && v.controller.renaming_path == "" && r != nil
	set_or_remove_attribute(v.anchor, "data-visible", "true" if v.menu_enabled && (button_visible || m.open) else "")
	dom.set_aria_bool(v.trigger, "aria-expanded", m.open)
	dom.set_aria_bool(v.trigger, "data-visible", button_visible)
	dom.toggle_attribute(v.menu_slot, "hidden", !m.open)
	dom.toggle_attribute(v.wash, "hidden", !m.open)
	if m.open do dom.style_set_number(v.trigger, .Opacity, 1 if button_visible else 0)
	else do dom.style_remove(v.trigger, .Opacity)

	if point, ok := m.point.?; ok && m.open {
		dom.style_set(v.anchor, .Position, "fixed")
		dom.style_set(v.anchor, .Right, "auto")
		dom.style_set_px(v.anchor, .Left, point.x)
		dom.style_set_px(v.anchor, .Top, point.y)
	} else {
		dom.style_remove(v.anchor, .Position)
		dom.style_remove(v.anchor, .Right)
		dom.style_remove(v.anchor, .Left)
		// While scrolling the button is hidden: no need to measure.
		if (button_visible || m.open) && r != nil && (m.open || !v.is_scrolling) {
			dom.style_set_px(v.anchor, .Top, dom.get_bounding_client_rect(r.el).y - dom.get_bounding_client_rect(v.root).y)
		}
	}

	if !m.open || m.shown do return
	m.shown = true
	menu := &v.composition.context_menu
	item := Context_Menu_Item{m.kind, clone_temp(m.name), clone_temp(m.path)}
	ctx := Context_Menu_Open_Context{v, v.trigger, m.point.? or_else dom.get_bounding_client_rect(v.trigger), m.token}
	content: ^dom.Element
	if menu.render != nil do content = menu.render(menu.data, item, ctx)
	if v.destroyed || !m.open || m.token != ctx.token {
		if content != nil do dom.destroy(content)
		return
	}
	slot_host_set_content(v.slots, .Context_Menu, content)
	if menu.on_open != nil do menu.on_open(menu.data, item, ctx)
	if v.destroyed || !m.open || m.token != ctx.token || content == nil do return
	focusable := dom.tabbable_elements(content)
	focus_element(focusable[0] if len(focusable) > 0 else content)
}
