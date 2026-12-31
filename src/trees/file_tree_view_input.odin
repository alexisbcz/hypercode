// Ported from pierrecomputer/pierre/packages/trees/src/render/FileTreeView.tsx (Apache-2.0)
// Keyboard, mouse and scroll input. All listeners are on the containers; rows are found from the event target.
package trees

import "core:strings"
import "core:time"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"
import "hc:dom"

@(private = "file")
SCROLL_SETTLE_MS :: 50

@(private)
view_listen :: proc(v: ^File_Tree_View) {
	root := v.root
	dom.add_listener(root, .Key_Down, v, on_key_down)
	dom.add_listener(root, .Key_Up, v, on_key_up)
	dom.add_listener(root, .Focusin, v, on_focus_in)
	dom.add_listener(root, .Focusout, v, on_focus_out)
	dom.add_listener(root, .Pointer_Down, v, on_pointer_down, {capture = true})
	dom.add_listener(root, .Mouse_Down, v, on_mouse_down)
	dom.add_listener(root, .Click, v, on_click)
	dom.add_listener(root, .Dblclick, v, on_double_click)
	dom.add_listener(root, .Auxclick, v, on_aux_click)
	dom.add_listener(root, .Contextmenu, v, on_context_menu)
	dom.add_listener(root, .Pointer_Move, v, on_pointer_hover)
	dom.add_listener(root, .Pointer_Over, v, on_pointer_hover)
	dom.add_listener(root, .Pointer_Leave, v, on_pointer_leave)
	dom.add_listener(v.scroll, .Scroll, v, on_scroll)
	dom.add_listener(v.scroll, .Wheel, v, proc(data: rawptr, e: ^dom.Event) {mark_scrolling(cast(^File_Tree_View)data)}, {passive = true})
	view_listen_drag(v)
	view_listen_menu(v)

	if v.search_input == nil do return
	dom.add_listener(v.search_input, .Focus, v, on_search_used)
	dom.add_listener(v.search_input, .Pointer_Down, v, on_search_used)
	dom.add_listener(v.search_input, .Input, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^File_Tree_View)data
		if !view_enter(v) do return
		defer view_leave(v)
		on_search_used(v, e)
		// The search input must not take the focus again when this opens the search.
		v.was_search_open = true
		file_tree_controller_set_search(v.controller, base.utf16_to_string(dom.control_value(v.search_input), context.temp_allocator))
	})
	dom.add_listener(v.search_input, .Blur, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^File_Tree_View)data
		// Retain protects the initial query from focus changes while the page is built; later it behaves like Close.
		if v.search_blur == .Keep || v.search_blur == .Retain && !v.search_touched || !v.controller.search_open do return
		if !view_enter(v) do return
		defer view_leave(v)
		file_tree_controller_close_search(v.controller)
	})
}

@(private = "file")
on_search_used :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	v.search_touched = true
	if !v.fake_search_focus do return
	v.fake_search_focus = false
	dom.remove_attribute(v.search_input, "data-file-tree-search-input-fake-focus")
}

// Scrolling ------------------------------------------------------------------------------------------------------------

// While the user scrolls, the floating button is hidden and context menus stay closed.
@(private = "file")
mark_scrolling :: proc(v: ^File_Tree_View) {
	v.last_scroll = time.tick_now()
	if v.is_scrolling do return
	v.is_scrolling = true
	dom.set_attribute(v.anchor, "data-is-scrolling", "")
	v.scroll_timer = base.set_timeout(SCROLL_SETTLE_MS, v, on_scroll_settled)
}

@(private = "file")
on_scroll_settled :: proc(data: rawptr) {
	v := cast(^File_Tree_View)data
	v.scroll_timer = 0
	elapsed := time.duration_milliseconds(time.tick_since(v.last_scroll))
	if elapsed < SCROLL_SETTLE_MS {
		v.scroll_timer = base.set_timeout(SCROLL_SETTLE_MS - elapsed, v, on_scroll_settled)
		return
	}
	if !view_enter(v) do return
	defer view_leave(v)
	v.is_scrolling = false
	dom.remove_attribute(v.anchor, "data-is-scrolling")
	// Another row may be under the pointer now.
	if v.has_pointer && v.has_menu_button && v.last_interaction == .Pointer {
		el := dom.element_from_point(v.doc, v.pointer_x, v.pointer_y)
		if r := row_from_node(v, el); r != nil do set_hover_path(v, row_element_path(r))
	}
	v.dirty += {.State}
}

@(private = "file")
on_scroll :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if !view_enter(v) do return
	defer view_leave(v)
	view_scrolled(v)
	file_tree_controller_on_viewport_scroll(v.controller, get_scroll_top(v), view_viewport_height(v), v.item_height)
	// Only a scroll by the user dismisses the menu, not one that brings a focused item into view.
	if v.menu.open && v.is_scrolling do view_close_menu(v)
	set_hover_path(v, "")
	mark_scrolling(v)
}

// Pointer --------------------------------------------------------------------------------------------------------------

@(private = "file")
set_hover_path :: proc(v: ^File_Tree_View, path: string) {
	if set_path(v, &v.hover_path, path) do v.dirty += {.State}
}

@(private = "file")
on_pointer_hover :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if !v.menu_enabled do return
	// An event without movement means that a row moved under the pointer. That does not take over from the keyboard.
	moved := !v.has_pointer || v.pointer_x != e.client_x || v.pointer_y != e.client_y
	v.has_pointer, v.pointer_x, v.pointer_y = true, e.client_x, e.client_y
	if v.is_scrolling || is_in_menu(v, e) do return
	r := row_from_node(v, e.target)
	path := row_element_path(r) if r != nil else ""
	takes_over := path != "" && moved && v.last_interaction != .Pointer
	if path == v.hover_path && !takes_over do return
	if !view_enter(v) do return
	defer view_leave(v)
	if takes_over {
		v.last_interaction = .Pointer
		v.dirty += {.State}
	}
	set_hover_path(v, path)
}

@(private = "file")
on_pointer_leave :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	v.has_pointer = false
	if v.hover_path == "" || !view_enter(v) do return
	defer view_leave(v)
	set_hover_path(v, "")
}

// Whether the event came from a control inside of a row that handles it alone.
@(private = "file")
is_in_input :: proc(v: ^File_Tree_View, e: ^dom.Event) -> bool {
	return e.target != nil && (e.target == v.rename_input || e.target == v.search_input)
}

@(private = "file")
find_action :: proc(v: ^File_Tree_View, target: ^dom.Node) -> (r: ^Row_Element, action: ^Row_Action_Element) {
	r = row_from_node(v, target)
	if r == nil || r.actions_root == nil || !dom.contains(r.actions_root, target) do return
	for a in r.actions do if dom.contains(a.button, target) do return r, a
	return
}

@(private = "file")
on_pointer_down :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	r := row_from_node(v, e.target)
	set_path(v, &v.pressed_path, row_element_path(r) if r != nil else "")
}

@(private = "file")
on_mouse_down :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if is_in_input(v, e) do return
	r, action := find_action(v, e.target)
	if r == nil do return
	// Sticky copies do not take the focus, and an open search keeps it. Buttons neither focus nor drag.
	if action != nil || r.mode == .Sticky || v.controller.search_open do dom.prevent_default(e)
}

// Scrolling can give an element to another row between press and release.
@(private = "file")
is_same_press :: proc(v: ^File_Tree_View, r: ^Row_Element, e: ^dom.Event) -> bool {
	return e.detail == 0 || row_element_path(r) == v.pressed_path
}

@(private = "file")
on_click :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if is_in_input(v, e) || e.default_prevented do return
	r, action := find_action(v, e.target)
	if r == nil || !is_same_press(v, r, e) || !view_enter(v) do return
	defer view_leave(v)
	path := clone_temp(row_element_path(r))
	if action != nil {
		hooks := &v.options.rows
		if row, ok := fetch_row(v, path); ok && !action.disabled && hooks.on_action != nil {
			hooks.on_action(hooks.data, row, clone_temp(string(action.id[:])), action.button)
		}
		return
	}
	on_chevron := r.kind == .Directory && dom.contains(r.icon_section, e.target)
	activate_row(v, r, e, on_chevron, .Click)
}

// A click, Space or Enter on a row.
@(private = "file")
activate_row :: proc(v: ^File_Tree_View, r: ^Row_Element, e: ^dom.Event, on_chevron: bool, kind: Activation) {
	c := v.controller
	path := clone_temp(row_element_path(r))
	is_sticky := r.mode == .Sticky
	plan := compute_row_click_plan(
		{
			shift = e.shift_key, additive = e.ctrl_key || e.meta_key, is_sticky = is_sticky, is_directory = r.kind == .Directory,
			on_chevron = on_chevron, chevron_only = v.options.expand_on_chevron_only, single_selection = v.options.single_selection,
		},
	)
	is_visible := r.index >= v.layout.visible.start_index && r.index <= v.layout.visible.end_index && !is_sticky && !r.parked
	if plan.toggle_directory && !has_item(v, path) do return
	switch plan.selection {
	case .Single: file_tree_controller_select_only_path(c, path)
	case .Toggle: file_tree_controller_toggle_path_selection_from_input(c, path)
	case .Range: file_tree_controller_select_path_range(c, path, false)
	case .Add_Range: file_tree_controller_select_path_range(c, path, true)
	}
	if v.destroyed do return
	file_tree_controller_focus_path(c, path)
	if is_visible {
		v.owns_focus = !c.search_open
		if !c.search_open do set_active_path(v, path)
		v.last_interaction = .Focus
	}
	if plan.toggle_directory do file_tree_controller_toggle_directory(c, path)
	if v.destroyed do return
	if plan.reveal_canonical do reveal_row(v, path, true, true)
	if !(e.shift_key || e.ctrl_key || e.meta_key) || kind == .Enter do send_activation(v, path, kind, e)
}

@(private = "file")
send_activation :: proc(v: ^File_Tree_View, path: string, kind: Activation, e: ^dom.Event) {
	hooks := &v.options.rows
	if hooks.on_activate == nil do return
	if row, ok := fetch_row(v, path); ok {
		hooks.on_activate(hooks.data, row, {kind, e.ctrl_key, e.shift_key, e.alt_key, e.meta_key})
	}
}

@(private = "file")
on_double_click :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if is_in_input(v, e) do return
	r, action := find_action(v, e.target)
	if r == nil || action != nil || r.kind == .Directory && dom.contains(r.icon_section, e.target) || !is_same_press(v, r, e) do return
	if !view_enter(v) do return
	defer view_leave(v)
	send_activation(v, clone_temp(row_element_path(r)), .Double_Click, e)
}

@(private = "file")
on_aux_click :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if e.button != 1 || is_in_input(v, e) do return
	r, action := find_action(v, e.target)
	if r == nil || action != nil || !is_same_press(v, r, e) || !view_enter(v) do return
	defer view_leave(v)
	send_activation(v, clone_temp(row_element_path(r)), .Middle_Click, e)
}

// Keyboard -------------------------------------------------------------------------------------------------------------

@(private = "file")
is_space :: proc(e: ^dom.Event) -> bool {return e.code == "Space" || e.key == " "}

@(private = "file")
is_menu_key :: proc(e: ^dom.Event) -> bool {return e.shift_key && e.key == "F10" || e.key == "ContextMenu"}

// One letter or digit, which starts a search.
@(private = "file")
is_seed_key :: proc(e: ^dom.Event) -> bool {
	if e.ctrl_key || e.meta_key || e.alt_key || e.key == "" do return false
	character, size := utf8.decode_rune_in_string(e.key)
	return size == len(e.key) && (unicode.is_letter(character) || unicode.is_number(character))
}

@(private = "file")
is_navigation_key :: proc(key: string) -> bool {
	switch key {
	case "ArrowDown", "ArrowLeft", "ArrowRight", "ArrowUp", "End", "Home", "PageDown", "PageUp": return true
	}
	return false
}

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	// The header belongs to the application. Keys in an open menu must not move the tree.
	if !v.menu.open && e.target != nil && !dom.contains(v.root, e.target) do return
	if e.default_prevented || !view_enter(v) do return
	defer view_leave(v)
	set_path(v, &v.pressed_path, "")
	if handle_key(v, e) {
		if e.default_prevented do return
		dom.prevent_default(e)
		dom.stop_propagation(e)
		return
	}
	// What a focused button would do.
	r := row_from_node(v, e.target)
	if r == nil || r.el != e.target || e.repeat || v.menu.open || v.controller.renaming_path != "" do return
	if e.key == "Enter" {
		dom.prevent_default(e)
		activate_row(v, r, e, true, .Enter)
	} else if is_space(e) {
		// Space acts when it is released.
		dom.prevent_default(e)
		set_path(v, &v.space_path, row_element_path(r))
	}
}

@(private = "file")
on_key_up :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if !is_space(e) || v.space_path == "" || !view_enter(v) do return
	defer view_leave(v)
	r := row_from_node(v, e.target)
	if r != nil && r.el == e.target && row_element_path(r) == v.space_path do activate_row(v, r, e, false, .Click)
	if !v.destroyed do set_path(v, &v.space_path, "")
}

// Returns whether the key has been used.
@(private = "file")
handle_key :: proc(v: ^File_Tree_View, e: ^dom.Event) -> bool {
	c := v.controller
	if v.menu.open {
		if e.key == "Escape" {
			view_close_menu(v)
			return true
		}
		return is_navigation_key(e.key)
	}
	if c.renaming_path != "" {
		// An input method uses Enter and Escape for its candidates.
		if e.is_composing do return false
		switch e.key {
		case "Escape": file_tree_controller_cancel_renaming(c)
		// A name with an error stays open for correction.
		case "Enter": if v.rename_input == nil || view_validate_rename(v) do file_tree_controller_commit_renaming(c)
		case: return false
		}
		v.last_interaction = .Focus
		return true
	}
	if e.key == "F2" && file_tree_controller_is_renaming_enabled(c) {
		file_tree_view_start_renaming(v, c.focused_path)
		return true
	}
	if c.search_open {
		if e.is_composing do return false
		switch e.key {
		case "Escape":
			v.restore_after_search = false
			v.restore_offset = 0
			file_tree_controller_close_search(c)
		case "Enter":
			// The search stays open, so that more matches can be selected.
			if c.focused_path != "" {
				path := clone_temp(c.focused_path)
				file_tree_controller_select_only_path(c, path)
				if !v.destroyed do send_activation(v, path, .Enter, e)
			}
		case "ArrowDown": file_tree_controller_focus_next_search_match(c)
		case "ArrowUp": file_tree_controller_focus_previous_search_match(c)
		case: return false
		}
		v.last_interaction = .Focus
		return true
	}
	if v.search_enabled && e.target != v.search_input && is_seed_key(e) {
		file_tree_controller_open_search(c, e.key)
		return true
	}
	if e.target == v.search_input do return false
	return handle_navigation_key(v, e)
}

@(private = "file")
handle_navigation_key :: proc(v: ^File_Tree_View, e: ^dom.Event) -> bool {
	c := v.controller
	if c.focused_path == "" do return false
	focused := clone_temp(c.focused_path)
	is_directory := is_directory_path(focused)
	is_expanded := is_directory && item_is_expanded({c, focused, true})
	from_sticky := is_sticky_path(v, focused)
	scroll_top := get_scroll_top(v)
	exit_offset := get_sticky_exit_offset(v, focused) if from_sticky else 0
	additive := e.ctrl_key || e.meta_key
	single := v.options.single_selection

	extend :: proc(v: ^File_Tree_View, e: ^dom.Event, offset: int) {
		if e.shift_key && !v.options.single_selection do file_tree_controller_extend_selection_from_focused(v.controller, offset)
		else do file_tree_controller_move_focus(v.controller, offset)
	}
	switch {
	case v.menu_enabled && is_menu_key(e):
		if get_anchor_row(v, focused) == nil do return false
		view_open_menu(v, focused, .Keyboard)
		return true
	case additive && is_space(e):
		if single do file_tree_controller_select_only_path(c, focused)
		else do file_tree_controller_toggle_focused_selection(c)
	case additive && strings.equal_fold(e.key, "a"):
		if single do return false
		file_tree_controller_select_all_visible_paths(c)
	case e.key == "ArrowDown": extend(v, e, 1)
	case e.key == "ArrowUp": extend(v, e, -1)
	case e.key == "PageDown": extend(v, e, get_page_size(v))
	case e.key == "PageUp": extend(v, e, -get_page_size(v))
	case e.key == "ArrowRight":
		if !is_directory || is_expanded do file_tree_controller_focus_next_item(c)
		else do item_expand({c, focused, true})
	case e.key == "ArrowLeft":
		if is_expanded do item_collapse({c, focused, true})
		else do file_tree_controller_focus_parent_item(c)
	case e.key == "Home": file_tree_controller_focus_first_item(c)
	case e.key == "End": file_tree_controller_focus_last_item(c)
	case: return false
	}
	if v.destroyed do return true

	v.last_interaction = .Focus
	next := clone_temp(c.focused_path)
	moved := next != focused
	moves_locally := e.key == "ArrowDown" || e.key == "ArrowUp" || e.key == "ArrowRight" && is_expanded
	leaves_upwards := e.key == "ArrowUp" && moved
	collapsed := e.key == "ArrowLeft" && is_expanded && !moved
	if from_sticky && next != "" && moves_locally && moved && is_sticky_path(v, next) {
		// From one pinned folder to another: nothing scrolls.
		keep_scroll_for(v, next, scroll_top)
	} else if from_sticky && next != "" && (leaves_upwards || collapsed) {
		// The row appears where its copy was.
		keep_offset_for(v, next, exit_offset)
	} else {
		clear_pending_keys(v)
		return true
	}
	v.owns_focus = true
	set_active_path(v, next)
	return true
}

// Starts renaming a row, "" = the focused one, and shows it. Returns false when renaming is disabled or refused.
file_tree_view_start_renaming :: proc(v: ^File_Tree_View, path := "") -> bool {
	c := v.controller
	if !file_tree_controller_is_renaming_enabled(c) || !view_enter(v) do return false
	defer view_leave(v)
	if c.search_open {
		// The row keeps its place on screen when the search ends.
		if c.focused_index >= 0 {
			limit := max(0, view_viewport_height(v) - v.item_height)
			v.restore_offset = clamp(f64(c.focused_index) * v.item_height - get_scroll_top(v), 0, limit)
		} else do v.restore_offset = 0
		v.restore_after_search = true
	}
	if !file_tree_controller_start_renaming(c, clone_temp(path)) {
		v.restore_after_search = false
		return false
	}
	v.last_interaction = .Focus
	return true
}
