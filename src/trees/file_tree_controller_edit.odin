// Ported from pierrecomputer/pierre/packages/trees/src/model/FileTreeController.ts (Apache-2.0)
// Drag and drop inside of the tree, and renaming in place.
package trees

import "core:strings"
import "hc:base"
import "hc:path_store"

// Drag and drop --------------------------------------------------------------------------------------------------------

file_tree_controller_is_drag_and_drop_enabled :: proc(c: ^File_Tree_Controller) -> bool {return c.options.drag_and_drop != nil}

// The strings are borrowed until the session changes.
file_tree_controller_get_drag_session :: proc(c: ^File_Tree_Controller) -> (session: Drag_Session, ok: bool) {return c.drag_session.?}

@(private = "file")
clone_target :: proc(c: ^File_Tree_Controller, target: Drop_Target) -> Drop_Target {
	return {
		target.kind,
		strings.clone(target.directory_path, c.allocator),
		strings.clone(target.flattened_segment_path, c.allocator),
		strings.clone(target.hovered_path, c.allocator),
	}
}

@(private = "file")
delete_target :: proc(c: ^File_Tree_Controller, target: Drop_Target) {
	delete(target.directory_path, c.allocator)
	delete(target.flattened_segment_path, c.allocator)
	delete(target.hovered_path, c.allocator)
}

@(private = "file")
delete_session :: proc(c: ^File_Tree_Controller, session: Drag_Session) {
	delete_strings(session.dragged_paths, c.allocator)
	delete(session.primary_path, c.allocator)
	delete_target(c, session.target)
}

@(private)
clear_drag_session :: proc(c: ^File_Tree_Controller) {
	if session, ok := c.drag_session.?; ok {
		c.drag_session = nil
		delete_session(c, session)
	}
}

// Drags the selection when the item is part of it, else the item alone. Refused while a query filters the tree.
file_tree_controller_start_drag :: proc(c: ^File_Tree_Controller, path: string) -> bool {
	config := c.options.drag_and_drop.? or_return
	resolved := resolve_path(c, path) or_return
	if c.search_value != "" do return false
	is_selected := path_set_has(&c.selected, resolved)
	paths := normalize_dragged_paths(path_set_items(&c.selected)) if is_selected else []string{resolved}
	if config.can_drag != nil && !config.can_drag(config.data, paths) do return false

	clear_drag_session(c)
	c.drag_session = Drag_Session{dragged_paths = clone_strings(paths, c.allocator), primary_path = strings.clone(resolved, c.allocator)}
	if !is_selected do apply_selection(c, {resolved}, resolved, false)
	focus_path(c, resolved, false)
	emit(c)
	return true
}

@(private = "file")
is_drop_allowed :: proc(c: ^File_Tree_Controller, paths: []string, target: Drop_Target) -> bool {
	if is_self_or_descendant_drop(paths, target) do return false
	config, ok := c.options.drag_and_drop.?
	return !ok || config.can_drop == nil || config.can_drop(config.data, {paths, target})
}

// nil = the pointer is over no target.
file_tree_controller_set_drag_target :: proc(c: ^File_Tree_Controller, target: Maybe(Drop_Target)) {
	session, active := c.drag_session.?
	if !active do return
	next, has_next := target.?
	if has_next && !is_drop_allowed(c, session.dragged_paths, next) do next, has_next = {}, false
	if drop_targets_equal(session.target, session.has_target, next, has_next) do return
	updated := session
	updated.target = clone_target(c, next)
	updated.has_target = has_next
	delete_target(c, session.target)
	c.drag_session = updated
	emit(c)
}

file_tree_controller_cancel_drag :: proc(c: ^File_Tree_Controller) {
	if c.drag_session == nil do return
	clear_drag_session(c)
	emit(c)
}

// Moves the dragged items to the current target. The session ends before the store changes, so that listeners see it closed.
file_tree_controller_complete_drag :: proc(c: ^File_Tree_Controller) -> bool {
	session, active := c.drag_session.?
	if !active do return false
	c.drag_session = nil
	defer delete_session(c, session)
	config := c.options.drag_and_drop.? or_else {}
	if !session.has_target || !is_drop_allowed(c, session.dragged_paths, session.target) {
		emit(c)
		return false
	}
	operations, result, ok := build_drop_operations(session.dragged_paths, session.target)
	if !ok {
		emit(c)
		return false
	}
	err: Error
	if len(operations) == 1 {
		err = path_store.path_store_move(c.store, operations[0].from, operations[0].to, operations[0].collision)
	} else {
		err = validate_batch(c, operations)
		if err == nil do err = path_store.path_store_batch(c.store, operations)
	}
	if err != nil {
		emit(c)
		if config.on_drop_error != nil do config.on_drop_error(config.data, base.get_error_message(err), result.ctx)
		base.error_destroy(err)
		return false
	}
	if config.on_drop_complete != nil do config.on_drop_complete(config.data, result)
	return true
}

// Renaming -------------------------------------------------------------------------------------------------------------

// The canonical path of the row being renamed, or "".
file_tree_controller_get_renaming_path :: proc(c: ^File_Tree_Controller) -> string {return c.renaming_path}
file_tree_controller_get_renaming_value :: proc(c: ^File_Tree_Controller) -> string {return c.renaming_value}
file_tree_controller_is_renaming_enabled :: proc(c: ^File_Tree_Controller) -> bool {return c.options.renaming != nil}

// "" renames the focused item. `remove_if_canceled` is for placeholders that were added for this edit. Returns false when
// renaming is disabled or refused.
file_tree_controller_start_renaming :: proc(c: ^File_Tree_Controller, path := "", remove_if_canceled := false) -> bool {
	config := c.options.renaming.? or_return
	canonical := resolve_path(c, path if path != "" else c.focused_path) or_return
	is_folder := is_directory_path(canonical)
	public := strings.trim_suffix(canonical, "/")
	if config.can_rename != nil && !config.can_rename(config.data, {is_folder, public, false}) do return false
	return begin_edit(c, canonical, get_base_name(canonical), remove_if_canceled, false)
}

// Addition: adds an empty row at the top of a directory ("" = the root) and asks for its name. Renaming_Config.on_rename is
// called with is_new = true before the item gets its name; without a name the row is removed.
file_tree_controller_start_creating :: proc(c: ^File_Tree_Controller, directory: string, is_folder: bool) -> bool {
	if c.options.renaming == nil do return false
	parent := ""
	if directory != "" {
		parent = resolve_path(c, directory) or_return
		if !is_directory_path(parent) do parent = strings.clone(get_parent_path(parent), context.temp_allocator)
	}
	if c.renaming_path != "" do file_tree_controller_cancel_renaming(c)
	// A control character sorts before every ordinary name of the same kind.
	placeholder := strings.concatenate({parent, "\x01", "/" if is_folder else ""}, context.temp_allocator)
	if err := path_store.path_store_add(c.store, placeholder); err != nil {
		base.error_destroy(err)
		return false
	}
	return begin_edit(c, placeholder, "", true, true)
}

@(private = "file")
begin_edit :: proc(c: ^File_Tree_Controller, path, value: string, remove_if_canceled, is_new: bool) -> bool {
	// The row must be able to appear, or the view would wait for it forever.
	expand_ancestors(c, path)
	apply_selection(c, {path}, path, false)
	if c.search_open {
		set_search_state(c, "", false, false)
		notify_search_change(c)
	}
	focus_path(c, path, false)
	replace_string(&c.renaming_path, path, c.allocator)
	replace_string(&c.renaming_value, value, c.allocator)
	c.remove_if_canceled = remove_if_canceled
	c.renaming_is_new = is_new
	emit(c)
	return true
}

// Ends the edit without applying it or removing a placeholder.
@(private)
clear_renaming :: proc(c: ^File_Tree_Controller) {
	replace_string(&c.renaming_path, "", c.allocator)
	replace_string(&c.renaming_value, "", c.allocator)
	c.remove_if_canceled = false
	c.renaming_is_new = false
}

file_tree_controller_set_renaming_value :: proc(c: ^File_Tree_Controller, value: string) {
	if c.renaming_path == "" || c.renaming_value == value do return
	replace_string(&c.renaming_value, value, c.allocator)
	emit(c)
}

file_tree_controller_cancel_renaming :: proc(c: ^File_Tree_Controller) {
	if c.renaming_path == "" do return
	path := strings.clone(c.renaming_path, context.temp_allocator)
	remove := c.remove_if_canceled
	clear_renaming(c)
	if remove {
		base.error_destroy(path_store.path_store_remove(c.store, path, is_directory_path(path)))
		return
	}
	focus_path(c, path, false)
	emit(c)
}

// Why the current name cannot be used, or "". Temp allocator.
file_tree_controller_validate_renaming :: proc(c: ^File_Tree_Controller) -> string {
	if c.renaming_path == "" do return ""
	source := strings.trim_suffix(c.renaming_path, "/")
	name := base.text_trim(c.renaming_value)
	switch {
	case name == "": return "Name cannot be empty."
	case strings.index_byte(name, '/') >= 0: return "Name cannot include \"/\"."
	}
	destination := strings.concatenate({get_parent_path(source), name}, context.temp_allocator)
	if destination != source {
		if _, exists := resolve_path(c, destination); exists {
			return strings.concatenate({"\"", destination, "\" already exists."}, context.temp_allocator)
		}
	}
	if config, ok := c.options.renaming.?; ok && config.validate != nil {
		return config.validate(config.data, {is_directory_path(c.renaming_path), source, c.renaming_is_new}, name)
	}
	return ""
}

// Applies the name. A name that cannot be used ends the edit with an error, and removes a new item.
file_tree_controller_commit_renaming :: proc(c: ^File_Tree_Controller) {
	if c.renaming_path == "" do return
	name := strings.clone(base.text_trim(c.renaming_value), context.temp_allocator)
	if c.remove_if_canceled && name == "" {
		file_tree_controller_cancel_renaming(c)
		return
	}
	config := c.options.renaming.? or_else {}
	path := strings.clone(c.renaming_path, context.temp_allocator)
	is_folder := is_directory_path(path)
	source := strings.trim_suffix(path, "/")
	destination := strings.concatenate({get_parent_path(source), name}, context.temp_allocator)
	is_new := c.renaming_is_new
	message := strings.clone(file_tree_controller_validate_renaming(c), context.temp_allocator)

	if message != "" && is_new {
		file_tree_controller_cancel_renaming(c)
		if config.on_error != nil do config.on_error(config.data, message)
		return
	}
	clear_renaming(c)
	if message != "" || destination == source {
		focus_path(c, path, false)
		if message != "" && config.on_error != nil do config.on_error(config.data, message)
		emit(c)
		return
	}
	if config.on_rename != nil do config.on_rename(config.data, {destination, is_folder, source, is_new})
	if c.destroyed do return
	to := strings.concatenate({destination, "/"}, context.temp_allocator) if is_folder else destination
	if err := path_store.path_store_move(c.store, path, to); err != nil {
		if config.on_error != nil do config.on_error(config.data, base.get_error_message(err))
		base.error_destroy(err)
		emit(c)
	}
}
