// Ported from pierrecomputer/pierre/packages/trees/src/render/FileTreeView.tsx, render/focusHelpers.ts and render/renameHandoff.ts (Apache-2.0)
// Keeps the DOM focus and the scroll position in step with the focused item of the controller.
//
// The controller's focus is a path. While the tree owns the DOM focus, the row of that path has it, also when the row is parked
// outside of the viewport or stands behind its sticky copy. The search and rename inputs keep the focus for themselves.
package trees

import "core:math"
import "hc:base"
import "hc:dom"

// Returns whether the element has the focus now.
@(private)
focus_element :: proc(el: ^dom.Element) -> bool {
	if el == nil || !dom.is_connected(el) do return false
	dom.focus(el, prevent_scroll = true)
	return dom.active_element_in(dom.root_node(el)) == el
}

// Path of the row that has the DOM focus, or "".
@(private)
get_dom_focus_path :: proc(v: ^File_Tree_View) -> string {
	active := dom.active_element_in(v.shadow)
	r := row_from_node(v, active)
	return row_element_path(r) if r != nil && r.el == active else ""
}

@(private)
set_active_path :: proc(v: ^File_Tree_View, path: string) {
	// Rows are parked depending on this.
	if set_path(v, &v.active_path, path) do v.dirty += {.State, .Layout}
}

@(private)
scroll_target :: proc(v: ^File_Tree_View, index: int, top_inset: f64) -> Scroll_Target {
	return {index, v.item_height, v.layout.physical.viewport_height, v.layout.physical.total_height, top_inset}
}

// Returns `moved` for conditions.
@(private)
scroll_view_to :: proc(v: ^File_Tree_View, top: f64, moved: bool) -> bool {
	if !moved do return false
	scroll_space_set_top(&v.space, top)
	v.dirty += {.Layout}
	return true
}

// What the parents of a row cover when all of them are pinned, at most everything but the row.
@(private = "file")
sticky_inset :: proc(v: ^File_Tree_View, index: int) -> f64 {
	rows := file_tree_controller_get_visible_rows(v.controller, index, index, context.temp_allocator)
	if len(rows) == 0 do return 0
	return clamp(f64(len(rows[0].ancestor_paths)) * v.item_height, 0, max(0, view_viewport_height(v) - v.item_height))
}

// An initially selected item is visible in the first frame.
@(private)
apply_initial_scroll :: proc(v: ^File_Tree_View) {
	if v.initial_scroll_done do return
	v.initial_scroll_done = true
	index := v.controller.focused_index
	if index < 0 do return
	total := f64(v.controller.visible_count) * v.item_height
	viewport := view_viewport_height(v)
	dom.style_set_px(v.list, .Height, min(total, MAX_SPACER_HEIGHT))
	scroll_space_sync(&v.space, total, viewport)
	inset := sticky_inset(v, index) if v.options.sticky_folders else 0
	top, moved := get_scroll_top_into_view({index, v.item_height, viewport, total, inset}, get_scroll_top(v))
	scroll_view_to(v, top, moved)
}

// Renaming -------------------------------------------------------------------------------------------------------------

// The input moves to the row that is renamed.
@(private)
view_rename_input :: proc(v: ^File_Tree_View) -> ^dom.Element {
	if v.rename_input != nil do return v.rename_input
	input := dom.create_element(v.doc, "input")
	v.rename_input = input
	dom.set_attribute(input, "data-item-rename-input", "")
	dom.add_listener(input, .Blur, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^File_Tree_View)data
		if v.is_rendering || !view_enter(v) do return
		defer view_leave(v)
		file_tree_controller_commit_renaming(v.controller)
	})
	dom.add_listener(input, .Input, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^File_Tree_View)data
		if !view_enter(v) do return
		defer view_leave(v)
		file_tree_controller_set_renaming_value(v.controller, base.utf16_to_string(dom.control_value(v.rename_input), context.temp_allocator))
		view_validate_rename(v)
	})
	return input
}

// Marks a name that cannot be used. Returns whether the name can be committed.
@(private)
view_validate_rename :: proc(v: ^File_Tree_View) -> bool {
	// An empty name ends the edit, that is not an error while typing.
	is_empty := base.text_trim(v.controller.renaming_value) == ""
	message := "" if is_empty else file_tree_controller_validate_renaming(v.controller)
	set_or_remove_attribute(v.rename_input, "aria-invalid", "true" if message != "" else "")
	set_or_remove_attribute(v.rename_input, "title", message)
	return message == ""
}

// Gives the focus to the rename input. When only the sticky copy of the row is on screen, the row itself has to appear first.
@(private = "file")
apply_rename :: proc(v: ^File_Tree_View) {
	path := v.controller.renaming_path
	if path == "" {
		set_path(v, &v.previous_renaming_path, "")
		if v.rename_input != nil && v.rename_input.parent != nil do dom.remove(v.rename_input)
		return
	}
	is_new := v.previous_renaming_path != path
	r := v.rename_row
	if v.viewport_height <= 0 do return
	if r != nil && !r.mounted do r = nil
	if r == nil || is_new && r.parked {
		if is_new do reveal_row(v, path, false, false)
		return
	}
	// A move to another element loses the focus.
	if !is_new && (dom.active_element_in(v.shadow) != nil || !v.owns_focus) do return
	set_path(v, &v.pending_sticky_focus, "")
	set_path(v, &v.previous_renaming_path, path)
	if is_new {
		dom.remove_attribute(v.rename_input, "aria-invalid")
		dom.remove_attribute(v.rename_input, "title")
	}
	v.owns_focus = true
	focus_element(v.rename_input)
	if is_new do dom.control_select_all(v.rename_input)
}

// Sticky copies hand over to the row they stand for: focuses it and scrolls it to where its parents end, or below everything that
// is pinned now.
@(private)
reveal_row :: proc(v: ^File_Tree_View, path: string, restore_focus, below_parents: bool) -> bool {
	c := v.controller
	key := clone_temp(path)
	file_tree_controller_focus_path(c, key)
	index := c.focused_index
	if index < 0 do return false
	viewport := view_viewport_height(v)
	total := f64(c.visible_count) * v.item_height
	offset: f64
	if below_parents {
		rows := file_tree_controller_get_visible_rows(c, index, index, context.temp_allocator)
		if len(rows) == 0 do return false
		offset = f64(len(rows[0].ancestor_paths)) * v.item_height
	} else {
		sticky := get_sticky_rows(v, get_scroll_top(v), context.temp_allocator)
		offset = get_sticky_height(sticky, v.item_height)
	}
	v.owns_focus = true
	top, moved := get_scroll_top_for_viewport_offset({index, v.item_height, viewport, total, 0}, get_scroll_top(v), offset)
	scroll_view_to(v, top, moved)
	set_path(v, &v.pending_sticky_focus, key if restore_focus else "")
	v.dirty += {.Layout}
	return true
}

// Focus ----------------------------------------------------------------------------------------------------------------

@(private)
clear_pending_keys :: proc(v: ^File_Tree_View) {
	set_path(v, &v.pending_key_focus, "")
	v.pending_key_offset, v.pending_key_top = nil, nil
}

// The next focused row is on screen as a sticky copy already: the tree must not scroll.
@(private)
keep_scroll_for :: proc(v: ^File_Tree_View, path: string, scroll_top: f64) {
	set_path(v, &v.pending_key_focus, path)
	v.pending_key_offset, v.pending_key_top = nil, scroll_top
}

// The next focused row appears at this distance from the top of the viewport.
@(private)
keep_offset_for :: proc(v: ^File_Tree_View, path: string, offset: f64) {
	set_path(v, &v.pending_key_focus, path)
	v.pending_key_offset, v.pending_key_top = offset, nil
}

@(private)
clone_temp :: proc(path: string) -> string {
	out := make([]u8, len(path), context.temp_allocator)
	copy(out, path)
	return string(out)
}

// The last step of a render pass.
@(private)
view_apply_focus :: proc(v: ^File_Tree_View) {
	c := v.controller
	if v.search_enabled && c.search_open && !v.was_search_open {
		if !v.skip_search_focus do focus_element(v.search_input)
		v.skip_search_focus = false
	}
	v.was_search_open = c.search_open
	apply_rename(v)
	if v.destroyed do return

	request, has_request := file_tree_controller_get_scroll_request(c)
	start, end := v.layout.window.start_index, v.layout.window.end_index
	next := Focus_Dependencies {
		focused_index = c.focused_index, range_start = start, range_end = end, revision = v.revision,
		request = request.id if has_request else 0,
		item_height = v.item_height, viewport_height = v.layout.physical.viewport_height,
		sticky_height = v.layout.sticky_height, total_height = v.layout.physical.total_height,
		is_mounted = c.focused_index >= start && c.focused_index <= end,
		is_renaming = c.renaming_path != "", search_open = c.search_open,
	}
	pending := v.pending_sticky_focus != "" || v.pending_key_focus != "" || v.restore_after_search
	if next == v.focus_dependencies && !pending && v.previous_focused_path == c.focused_path do return
	v.focus_dependencies = next
	// A measured viewport is needed for scrolling; requests wait for it.
	if v.viewport_height <= 0 do return
	sync_focus(v, request, has_request)
}

@(private = "file")
sync_focus :: proc(v: ^File_Tree_View, request: Scroll_Request, has_request: bool) {
	c := v.controller
	focused := clone_temp(c.focused_path)
	index := c.focused_index
	changed := v.previous_focused_path != focused
	defer if !v.destroyed do set_path(v, &v.previous_focused_path, focused)

	active := dom.active_element_in(v.shadow)
	dom_path := clone_temp(get_dom_focus_path(v))
	// A recycled element keeps the DOM focus when its path changes, without an event.
	if focused != "" && dom_path == focused do set_active_path(v, focused)
	input_owns_focus := active != nil && (active == v.rename_input && c.renaming_path != "")
	search_owns_focus := active != nil && active == v.search_input
	restore_after_search := v.restore_after_search && !c.search_open
	owns_focus := v.owns_focus || active != nil
	sticky_height := v.layout.sticky_height
	top := get_scroll_top(v)

	if has_request && request.id != v.processed_request {
		v.processed_request = request.id
		rows := file_tree_controller_get_visible_rows(c, request.visible_index, request.visible_index, context.temp_allocator)
		if len(rows) > 0 {
			inset := sticky_inset(v, request.visible_index) if v.options.sticky_folders else sticky_height
			position, moved := get_scroll_top_for_offset(scroll_target(v, request.visible_index, inset), top, request.offset)
			scroll_view_to(v, position, moved)
		}
		file_tree_controller_clear_scroll_request(c, request.id)
		// The DOM focus follows in the next pass, when the row is mounted at its place.
		if len(rows) > 0 {
			v.focus_dependencies = {}
			v.dirty += {.State}
			return
		}
	}

	scrolled := false
	if restore_after_search {
		scrolled |= scroll_view_to(v, get_scroll_top_for_viewport_offset(scroll_target(v, index, 0), top, v.restore_offset))
	}
	if v.pending_sticky_focus != "" && v.pending_sticky_focus == focused {
		scrolled |= scroll_view_to(v, get_scroll_top_for_viewport_offset(scroll_target(v, index, 0), top, sticky_height))
	}
	is_pending_key := v.pending_key_focus != "" && v.pending_key_focus == focused
	if is_pending_key {
		if offset, ok := v.pending_key_offset.?; ok {
			scrolled |= scroll_view_to(v, get_scroll_top_for_viewport_offset(scroll_target(v, index, 0), top, offset))
		}
		if kept, ok := v.pending_key_top.?; ok && top != kept do scrolled |= scroll_view_to(v, kept, true)
	}
	// A click can focus the clipped edge of a row. Scrolling before the button is released would take the row away.
	is_pressed := dom_path == focused && v.pressed_path == focused
	if !scrolled && owns_focus && changed && !is_pressed && v.pending_sticky_focus != focused && !(is_pending_key && v.pending_key_offset == nil) {
		scroll_view_to(v, get_scroll_top_into_view(scroll_target(v, index, sticky_height), top))
	}

	// The menu has the focus while it is open.
	if !owns_focus || input_owns_focus || c.renaming_path != "" || v.menu.open do return
	if search_owns_focus && !restore_after_search do return
	r := get_flow_row(v, focused)
	if r == nil {
		// The next pass mounts the row, parked if necessary.
		if focused != "" do set_active_path(v, focused)
		v.focus_dependencies = {}
		return
	}
	if changed || restore_after_search || v.pending_sticky_focus == focused || is_pending_key || dom_path != focused {
		focus_element(r.el)
		if v.destroyed do return
		set_path(v, &v.pending_sticky_focus, "")
		if is_pending_key do clear_pending_keys(v)
		v.restore_after_search = false
		v.restore_offset = 0
	}
}

// Distance of the focused row from the top of the viewport, for a key that leaves the sticky rows.
@(private)
get_sticky_exit_offset :: proc(v: ^File_Tree_View, path: string) -> f64 {
	limit := max(0, v.layout.physical.viewport_height - v.item_height)
	r := get_flow_row(v, path)
	if r != nil && !r.parked {
		return clamp(max(f64(r.index) * v.item_height - get_scroll_top(v), v.layout.sticky_height - v.item_height), 0, limit)
	}
	if r != nil do return clamp(v.layout.window.offset_top - v.item_height - get_scroll_top(v), 0, limit)
	return clamp(v.layout.sticky_height - v.item_height, 0, limit)
}

// Gives the DOM focus to the row of a path, or the nearest one that is visible.
@(private)
restore_tree_focus :: proc(v: ^File_Tree_View, path: string) {
	nearest := clone_temp(file_tree_controller_focus_nearest_path(v.controller, clone_temp(path)))
	v.owns_focus = true
	r := get_flow_row(v, nearest)
	if r == nil || !focus_element(r.el) do focus_element(v.root)
	if !v.destroyed do v.dirty += {.State, .Layout}
}

// Focuses the tree: the row of the focused item.
@(private)
view_focus :: proc(v: ^File_Tree_View) {
	c := v.controller
	if c.focused_index < 0 && c.visible_count > 0 do file_tree_controller_focus_first_item(c)
	v.owns_focus = true
	if r := get_flow_row(v, c.focused_path); r != nil do focus_element(r.el)
	else {
		focus_element(v.root)
		if !v.destroyed do set_active_path(v, c.focused_path)
	}
	// Re-run the synchronization even though nothing else changed.
	v.focus_dependencies = {}
	v.dirty += {.State, .Layout}
}

// Listeners ------------------------------------------------------------------------------------------------------------

@(private)
on_focus_in :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if v.focus_out_timer != 0 {
		base.clear_timeout(v.focus_out_timer)
		v.focus_out_timer = 0
	}
	if !view_enter(v) do return
	defer view_leave(v)
	v.owns_focus = true
	path := clone_temp(get_dom_focus_path(v))
	set_active_path(v, path)
	if path != "" && path != v.controller.focused_path do file_tree_controller_focus_path(v.controller, path)
}

@(private)
on_focus_out :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if !view_enter(v) do return
	defer view_leave(v)
	if v.focus_out_timer != 0 {
		base.clear_timeout(v.focus_out_timer)
		v.focus_out_timer = 0
	}
	if e.related_target != nil {
		if dom.contains(v.root, e.related_target) do return // focusin follows
		v.owns_focus = false
		set_active_path(v, "")
		return
	}
	// Nothing takes the focus: the page was clicked, the window became inactive, or an element moved and gets it back.
	v.focus_out_timer = base.set_timeout(0, v, proc(data: rawptr) {
		v := cast(^File_Tree_View)data
		v.focus_out_timer = 0
		if !view_enter(v) do return
		defer view_leave(v)
		if dom.active_element_in(v.shadow) != nil {
			set_active_path(v, get_dom_focus_path(v))
			return
		}
		v.owns_focus = false
		set_active_path(v, "")
	})
}

@(private)
get_page_size :: proc(v: ^File_Tree_View) -> int {
	pane := v.layout.physical.viewport_height - v.layout.sticky_height
	return max(1, int(math.floor(pane / v.item_height)) - 1)
}
