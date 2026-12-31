// Ported from pierrecomputer/pierre/packages/trees/src/model/FileTreeController.ts (Apache-2.0)
// Focus, scrolling to rows, and selection.
package trees

import "core:strings"
import "hc:base"
import "hc:path_store"

// Focus ----------------------------------------------------------------------------------------------------------------

file_tree_controller_get_focused_index :: proc(c: ^File_Tree_Controller) -> int {return c.focused_index}

// "" when the tree is empty. Borrowed until the focus changes.
file_tree_controller_get_focused_path :: proc(c: ^File_Tree_Controller) -> string {return c.focused_path}

file_tree_controller_focus_first_item :: proc(c: ^File_Tree_Controller) {set_focused_index(c, 0)}
file_tree_controller_focus_last_item :: proc(c: ^File_Tree_Controller) {set_focused_index(c, c.visible_count - 1)}
file_tree_controller_focus_next_item :: proc(c: ^File_Tree_Controller) {file_tree_controller_move_focus(c, 1)}
file_tree_controller_focus_previous_item :: proc(c: ^File_Tree_Controller) {file_tree_controller_move_focus(c, -1)}

// Moves by any number of rows, clamped to the tree (Page Up and Page Down).
file_tree_controller_move_focus :: proc(c: ^File_Tree_Controller, offset: int) {
	if c.visible_count == 0 do return
	current := max(c.focused_index, 0)
	next := clamp(current + offset, 0, c.visible_count - 1)
	if next != current || c.focused_index < 0 do set_focused_index(c, next)
}

file_tree_controller_focus_parent_item :: proc(c: ^File_Tree_Controller) {
	// Flattened segments share the current row and are skipped.
	rest := c.focused_path
	for ancestor in next_ancestor_path(&rest) {
		if index := visible_index_of(c, ancestor); index >= 0 {
			set_focused_index(c, index)
			return
		}
	}
}

// Focuses the row of the path, or of its closest visible ancestor.
file_tree_controller_focus_path :: proc(c: ^File_Tree_Controller, path: string) {focus_path(c, path, true)}

@(private)
focus_path :: proc(c: ^File_Tree_Controller, path: string, notify: bool) {
	if resolved, ok := resolve_path(c, path); ok do set_focused_index(c, resolve_focused_index(c, resolved), notify)
}

// Returns the focused path, or "" when there is nothing to focus.
file_tree_controller_focus_nearest_path :: proc(c: ^File_Tree_Controller, path: string) -> string {
	next := file_tree_controller_resolve_nearest_visible_path(c, path)
	if next == "" do return ""
	index := resolve_focused_index(c, next)
	if index < 0 do return ""
	set_focused_index(c, index)
	return c.focused_path
}

// The row that takes the place of a path that may be hidden or removed. "" asks for the current row. Temp allocator.
file_tree_controller_resolve_nearest_visible_path :: proc(c: ^File_Tree_Controller, path: string) -> string {
	if c.visible_count == 0 do return ""
	if path != "" {
		resolved := resolve_path(c, path) or_else path
		if index := resolve_focused_index(c, resolved, false); index >= 0 do return visible_path_at(c, index) or_else resolved
		if sibling, ok := find_nearest_visible_sibling(c, resolved); ok do return sibling
	}
	if c.focused_path != "" do return strings.clone(c.focused_path, context.temp_allocator)
	return visible_path_at(c, 0) or_else ""
}

// Visible parents take precedence; only root entries can be visible without one. Each root and its descendants are a
// contiguous run of rows, so a binary search over the rows finds the place of the missing root.
@(private = "file")
find_nearest_visible_sibling :: proc(c: ^File_Tree_Controller, path: string) -> (sibling: string, ok: bool) {
	if path == "" || get_parent_path(path) != "" do return
	rank :: proc(c: ^File_Tree_Controller, name: string) -> int {
		for other, i in c.options.root_order do if other == name do return i
		return len(c.options.root_order)
	}
	target := path_store.compare_entry_create(path, context.temp_allocator)
	low, high := 0, c.visible_count
	previous := ""
	for low < high {
		mid := (low + high) / 2
		row := visible_path_at(c, mid) or_return
		slash := strings.index_byte(row, '/')
		root := row if slash < 0 else row[:slash + 1]
		candidate := path_store.compare_entry_create(root, context.temp_allocator)
		order := rank(c, candidate.basename) - rank(c, target.basename)
		if order == 0 {
			sort := c.options.sort
			order = path_store.compare_paths(root, path) if sort.call == nil else sort.call(sort.data, &candidate, &target)
		}
		if order < 0 {
			previous = root
			low = mid + 1
		} else do high = mid
	}
	if previous == "" do return visible_path_at(c, 0)
	if !is_directory_path(previous) do return previous, true
	terminal, err := path_store.path_store_get_flattened_terminal_path(c.store, previous, context.temp_allocator)
	base.error_destroy(err)
	return terminal, err == nil
}

// Row of the path or of its closest visible ancestor; then the first row, or -1.
@(private)
resolve_focused_index :: proc(c: ^File_Tree_Controller, path: string, fallback_to_first := true) -> int {
	if index := focus_index_of(c, path); index >= 0 do return index
	rest := path
	for ancestor in next_ancestor_path(&rest) do if index := focus_index_of(c, ancestor); index >= 0 do return index
	return 0 if fallback_to_first && c.visible_count > 0 else -1
}

@(private)
visible_index_of :: proc(c: ^File_Tree_Controller, path: string) -> int {
	return search_index_of(c, path) if c.search.is_filtered else store_index_of(c, path)
}

// A flattened segment shares the row of the last folder.
@(private = "file")
focus_index_of :: proc(c: ^File_Tree_Controller, path: string) -> int {
	raw, ok := path_store.path_store_get_visible_index(c.store, path, true)
	if !ok do return -1
	if !c.search.is_filtered do return raw
	if index := search_index_of(c, path); index >= 0 do return index
	if !is_directory_path(path) do return -1
	terminal, err := path_store.path_store_get_flattened_terminal_path(c.store, path, context.temp_allocator)
	base.error_destroy(err)
	return -1 if err != nil else search_index_of(c, terminal)
}

@(private)
set_focused_index :: proc(c: ^File_Tree_Controller, index: int, notify := true) {
	path, ok := visible_path_at(c, index)
	if !ok || c.focused_index == index && c.focused_path == path do return
	c.focused_index = index
	replace_string(&c.focused_path, path, c.allocator)
	if notify do emit(c)
}

// Scrolling ------------------------------------------------------------------------------------------------------------

// Asks the view once to show a visible row. By default it also gets the focus of the model. Closed ancestors stay closed: see
// file_tree_controller_reveal_path.
file_tree_controller_scroll_to_path :: proc(c: ^File_Tree_Controller, path: string, offset := Scroll_Offset.Nearest, focus := true) {
	resolved, ok := resolve_path(c, path)
	if !ok do return
	index := visible_index_of(c, resolved)
	if index < 0 do return
	if focus do set_focused_index(c, index, false)
	c.scroll_request_id += 1
	c.scroll_request = Scroll_Request{c.scroll_request_id, offset, index}
	emit(c)
}

// Addition: opens the ancestors, selects the item and scrolls to it, like the explorer does for the active editor.
file_tree_controller_reveal_path :: proc(c: ^File_Tree_Controller, path: string, offset := Scroll_Offset.Center, select := true, focus := true) {
	resolved, ok := resolve_path(c, path)
	if !ok do return
	expand_ancestors(c, resolved)
	if select do apply_selection(c, {resolved}, resolved, false)
	file_tree_controller_scroll_to_path(c, resolved, offset, focus)
	if visible_index_of(c, resolved) < 0 do emit(c)
}

file_tree_controller_get_scroll_request :: proc(c: ^File_Tree_Controller) -> (request: Scroll_Request, ok: bool) {return c.scroll_request.?}

file_tree_controller_clear_scroll_request :: proc(c: ^File_Tree_Controller, id: int) {
	if request, ok := c.scroll_request.?; ok && request.id == id do c.scroll_request = nil
}

// Selection ------------------------------------------------------------------------------------------------------------

// In selection order. The strings are borrowed until the selection changes, the slice is allocated.
file_tree_controller_get_selected_paths :: proc(c: ^File_Tree_Controller, allocator := context.temp_allocator) -> []string {
	return path_set_items(&c.selected, allocator)
}

file_tree_controller_is_selected :: proc(c: ^File_Tree_Controller, path: string) -> bool {return path_set_has(&c.selected, path)}

// Changes whenever the set of selected paths changes.
file_tree_controller_get_selection_version :: proc(c: ^File_Tree_Controller) -> int {return c.selection_version}

// Row where a range selection starts, or "".
file_tree_controller_get_selection_anchor :: proc(c: ^File_Tree_Controller) -> string {return c.anchor_path}

// `paths` must be unique. Does not emit.
@(private)
update_selected :: proc(c: ^File_Tree_Controller, paths: []string) -> bool {
	if path_set_equals(&c.selected, paths) do return false
	path_set_replace(&c.selected, paths, c.allocator)
	c.selection_version += 1
	return true
}

@(private)
apply_selection :: proc(c: ^File_Tree_Controller, paths: []string, anchor: string, notify := true) {
	changed := update_selected(c, unique_paths(paths))
	if !changed && c.anchor_path == anchor do return
	replace_string(&c.anchor_path, anchor, c.allocator)
	if notify do emit(c)
}

file_tree_controller_select_all_visible_paths :: proc(c: ^File_Tree_Controller) {
	anchor := c.focused_path if c.focused_path != "" else c.anchor_path
	paths: []string
	if c.visible_count > 0 do paths = visible_path_range(c, 0, c.visible_count - 1)
	apply_selection(c, paths, anchor)
}

// Unknown paths are dropped.
file_tree_controller_restore_selection :: proc(c: ^File_Tree_Controller, paths: []string, anchor := "") {
	resolved := make([dynamic]string, 0, len(paths), context.temp_allocator)
	for path in paths do if target, ok := resolve_path(c, path); ok do append(&resolved, target)
	resolved_anchor, _ := resolve_path(c, anchor)
	apply_selection(c, resolved[:], resolved_anchor)
}

file_tree_controller_select_only_path :: proc(c: ^File_Tree_Controller, path: string) {
	if resolved, ok := resolve_path(c, path); ok do apply_selection(c, {resolved}, resolved)
}

@(private = "file")
selection_with :: proc(c: ^File_Tree_Controller, added: []string) -> []string {
	out := make([dynamic]string, 0, path_set_len(&c.selected) + len(added), context.temp_allocator)
	append(&out, ..path_set_items(&c.selected))
	append(&out, ..added)
	return out[:]
}

@(private = "file")
selection_without :: proc(c: ^File_Tree_Controller, removed: string) -> []string {
	out := make([dynamic]string, 0, path_set_len(&c.selected), context.temp_allocator)
	for path in path_set_items(&c.selected) do if path != removed do append(&out, path)
	return out[:]
}

file_tree_controller_select_path :: proc(c: ^File_Tree_Controller, path: string) {
	resolved, ok := resolve_path(c, path)
	if ok && !path_set_has(&c.selected, resolved) do apply_selection(c, selection_with(c, {resolved}), c.anchor_path)
}

file_tree_controller_deselect_path :: proc(c: ^File_Tree_Controller, path: string) {
	resolved, ok := resolve_path(c, path)
	if ok && path_set_has(&c.selected, resolved) do apply_selection(c, selection_without(c, resolved), c.anchor_path)
}

file_tree_controller_toggle_path_selection :: proc(c: ^File_Tree_Controller, path: string) {
	resolved, ok := resolve_path(c, path)
	if !ok do return
	if path_set_has(&c.selected, resolved) do file_tree_controller_deselect_path(c, resolved)
	else do file_tree_controller_select_path(c, resolved)
}

// Like a Cmd click: the item also becomes the anchor of ranges.
file_tree_controller_toggle_path_selection_from_input :: proc(c: ^File_Tree_Controller, path: string) {
	resolved, ok := resolve_path(c, path)
	if !ok do return
	apply_selection(c, selection_without(c, resolved) if path_set_has(&c.selected, resolved) else selection_with(c, {resolved}), resolved)
}

file_tree_controller_toggle_focused_selection :: proc(c: ^File_Tree_Controller) {
	if c.focused_path != "" do file_tree_controller_toggle_path_selection_from_input(c, c.focused_path)
}

// Selects the rows between the anchor and the path, with `union_selection` in addition to the current selection.
file_tree_controller_select_path_range :: proc(c: ^File_Tree_Controller, path: string, union_selection: bool) {
	resolved, ok := resolve_path(c, path)
	if !ok do return
	anchor_index := -1 if c.anchor_path == "" else visible_index_of(c, c.anchor_path)
	target_index := visible_index_of(c, resolved)
	if anchor_index < 0 || target_index < 0 {
		apply_selection(c, selection_with(c, {resolved}) if union_selection else []string{resolved}, resolved)
		return
	}
	range := visible_path_range(c, min(anchor_index, target_index), max(anchor_index, target_index))
	apply_selection(c, selection_with(c, range) if union_selection else range, c.anchor_path)
}

// Shift+Up and Shift+Down.
file_tree_controller_extend_selection_from_focused :: proc(c: ^File_Tree_Controller, offset: int) {
	if c.focused_path == "" || c.focused_index < 0 do return
	next_index := clamp(c.focused_index + offset, 0, c.visible_count - 1)
	if next_index == c.focused_index do return
	next, ok := visible_path_at(c, next_index)
	if !ok do return
	current := c.focused_path
	both := path_set_has(&c.selected, current) && path_set_has(&c.selected, next)
	paths := selection_without(c, current) if both else selection_with(c, {next})
	apply_selection(c, paths, c.anchor_path if c.anchor_path != "" else current, false)
	set_focused_index(c, next_index)
}
