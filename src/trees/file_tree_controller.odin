// Ported from pierrecomputer/pierre/packages/trees/src/model/FileTreeController.ts (Apache-2.0)
// The model of a tree. This file: construction, rows, store events, mutations and folder loading. Focus and selection are in
// file_tree_controller_selection.odin, search in file_tree_controller_search.odin, dragging and renaming in
// file_tree_controller_edit.odin, streams in path_stream.odin.
//
// Upstream keeps a copy of the first 512 visible rows. The native store resolves rows by index in constant time per level, so
// rows are always read from the store here; only a filtered search keeps a list of its rows.
package trees

import "base:runtime"
import "core:math"
import "core:strings"
import "hc:base"
import "hc:path_store"

File_Tree_Controller :: struct {
	allocator:              runtime.Allocator,
	options:                Controller_Options, // owned copies of root_order and initial_expanded_paths; other slices are nil
	store:                  ^path_store.Path_Store,
	unsubscribe:            base.Disposable,
	destroyed:              bool,
	on_change:              base.Emitter(bool), // true for a page of a path stream
	on_mutation:            [Mutation_Type]base.Emitter(^Mutation_Event),
	on_any_mutation:        base.Emitter(^Mutation_Event),
	visible_count:          int,
	path_revision:          int, // changes with every change of paths
	publishing_stream_page: bool,
	suppress_notifications: bool,
	// loading
	child_loads:            Child_Loads,
	ready_commits:          ^Ready_Commits,
	expand_loader:          ^Expand_Loader,
	path_stream:            ^Path_Stream,
	staging_compact:        bool,
	finds:                  [dynamic]^File_Find,
	// focus and selection
	focused_index:          int, // -1 = none
	focused_path:           string,
	selected:               Path_Set,
	selection_version:      int,
	anchor_path:            string,
	scroll_request:         Maybe(Scroll_Request),
	scroll_request_id:      int,
	// editing
	drag_session:           Maybe(Drag_Session),
	renaming_path:          string, // "" = not renaming
	renaming_value:         string,
	renaming_is_new:        bool,
	remove_if_canceled:     bool,
	// search
	search:                 Search_State,
	search_open:            bool,
	search_value:           string, // normalized; "" for closed and for open without a query
	// caches, dropped when paths change
	listed:                 path_store.Path_List,
	has_listed:             bool,
	directories:            []string, // sorted, borrowed from `listed`
	has_directories:        bool,
}

// Owned by the caller: file_tree_controller_destroy.
file_tree_controller_create :: proc(options: Controller_Options, allocator := context.allocator) -> (^File_Tree_Controller, Error) {
	c := new(File_Tree_Controller, allocator)
	c.allocator = allocator
	c.focused_index = -1
	c.finds.allocator = allocator
	c.options = options
	c.options.paths, c.options.prepared_input = nil, nil
	c.options.initial_selected_paths, c.options.unloaded_directories = nil, nil
	c.options.initial_search_query = nil
	c.options.root_order = unique_paths(options.root_order)
	c.options.root_order = clone_strings(c.options.root_order, allocator)
	c.options.initial_expanded_paths = clone_strings(options.initial_expanded_paths, allocator)
	child_loads_init(&c.child_loads, allocator)
	search_state_init(&c.search, allocator)
	c.selected = path_set_create(nil, allocator)
	c.ready_commits = ready_commits_create(c, proc(data: rawptr, path: string) -> bool {
		self := cast(^File_Tree_Controller)data
		_, visible := path_store.path_store_get_visible_index(self.store, path, true)
		return visible && controller_is_expanded_for_load(self, path)
	}, allocator)

	store, _, err := create_input_store(c, options.paths, options.prepared_input, "constructor")
	c.store = store
	if err == nil do err = mark_unloaded(c.store, options.unloaded_directories)
	if err != nil {
		file_tree_controller_destroy(c)
		return nil, err
	}

	selected := make([dynamic]string, 0, len(options.initial_selected_paths), context.temp_allocator)
	for path in options.initial_selected_paths {
		if resolved, ok := resolve_path(c, path); ok do append(&selected, resolved)
	}
	focus := ""
	if len(selected) > 0 {
		focus = selected[len(selected) - 1]
		path_set_replace(&c.selected, selected[:], allocator)
		replace_string(&c.anchor_path, focus, allocator)
		c.selection_version = 1
	}
	rebuild_visible_projection(c, focus)
	if query, ok := options.initial_search_query.?; ok do set_search_state(c, query, true, false)
	subscribe_to_store(c)
	return c, nil
}

@(private)
clone_strings :: proc(list: []string, allocator: runtime.Allocator) -> []string {
	out := make([]string, len(list), allocator)
	for s, i in list do out[i] = strings.clone(s, allocator)
	return out
}

@(private)
delete_strings :: proc(list: []string, allocator: runtime.Allocator) {
	for s in list do delete(s, allocator)
	delete(list, allocator)
}

// Allowed inside of the controller's own callbacks: the memory is released by a later task.
file_tree_controller_destroy :: proc(c: ^File_Tree_Controller) {
	if c == nil || c.destroyed do return
	c.destroyed = true
	base.dispose(&c.unsubscribe)
	if c.path_stream != nil do path_stream_cancel(c.path_stream)
	child_loads_clear(&c.child_loads)
	if loader := c.expand_loader; loader != nil {
		c.expand_loader = nil
		expand_loader_disconnect(loader)
	}
	for len(c.finds) > 0 do find_end(c.finds[0], base.error_create("Tree changed during file lookup"))
	base.emitter_destroy(&c.on_change)
	for &emitter in c.on_mutation do base.emitter_destroy(&emitter)
	base.emitter_destroy(&c.on_any_mutation)
	base.main_queue_post(c, proc(data: rawptr) {
		self := cast(^File_Tree_Controller)data
		ready_commits_destroy(self.ready_commits)
		child_loads_destroy(&self.child_loads)
		path_store.path_store_destroy(self.store)
		invalidate_known_paths(self)
		search_state_destroy(&self.search)
		path_set_destroy(&self.selected)
		clear_drag_session(self)
		a := self.allocator
		delete_strings(self.options.root_order, a)
		delete_strings(self.options.initial_expanded_paths, a)
		delete(self.finds)
		delete(self.focused_path, a)
		delete(self.anchor_path, a)
		delete(self.renaming_path, a)
		delete(self.renaming_value, a)
		delete(self.search_value, a)
		free(self, a)
	})
}

// Store creation -------------------------------------------------------------------------------------------------------

@(private = "file")
create_store :: proc(c: ^File_Tree_Controller, paths: []string, presorted: bool, prepared: ^Prepared_Input, expanded: []string) -> (^path_store.Path_Store, Error) {
	return path_store.path_store_create({
		flatten_empty_directories = c.options.flatten_empty_directories,
		sort                      = c.options.sort,
		initial_expansion         = c.options.initial_expansion,
		initial_expanded_paths    = expanded,
		paths                     = paths,
		presorted                 = presorted,
		prepared_input            = prepared,
		root_order                = c.options.root_order,
	}, c.allocator)
}

// Keeps raw paths and prepared input aligned, so that stale prepared data cannot slip in after the source has changed.
@(private = "file")
create_input_store :: proc(c: ^File_Tree_Controller, paths: []string, prepared: ^Prepared_Input, what: string, expanded: Maybe([]string) = nil) -> (store: ^path_store.Path_Store, path_count: int, err: Error) {
	open := expanded.? or_else c.options.initial_expanded_paths
	if prepared == nil {
		store = create_store(c, paths, c.options.presorted, nil, open) or_return
		return store, len(paths), nil
	}
	if paths != nil {
		sorted := path_store.prepare_paths(paths, {sort = c.options.sort}, c.allocator)
		defer delete(sorted, c.allocator)
		same := len(sorted) == len(prepared.paths)
		for i := 0; same && i < len(sorted); i += 1 do same = sorted[i] == prepared.paths[i]
		if !same do return nil, 0, error("FileTree %s received paths and prepared input for different path lists", what)
	}
	store = create_store(c, nil, false, prepared, open) or_return
	return store, len(prepared.paths), nil
}

@(private = "file")
mark_unloaded :: proc(store: ^path_store.Path_Store, paths: []string) -> Error {
	for path in paths do path_store.path_store_mark_directory_unloaded(store, path) or_return
	return nil
}

// Checks a multi-item drop on a throwaway store, so that a later collision cannot leave half of it applied.
@(private)
validate_batch :: proc(c: ^File_Tree_Controller, operations: []Batch_Operation) -> Error {
	listed := path_store.path_store_list(c.store, "", c.allocator)
	defer path_store.path_list_destroy(listed, c.allocator)
	prepared := path_store.prepare_presorted_input(listed.paths, c.allocator)
	defer path_store.prepared_input_destroy(&prepared)
	copy_store := create_store(c, nil, false, &prepared, nil) or_return
	defer path_store.path_store_destroy(copy_store)
	return path_store.path_store_batch(copy_store, operations)
}

// Rebuilds the model around a new list of paths. Focus, selection, search and an ordinary rename survive where their paths do.
file_tree_controller_reset_paths :: proc(c: ^File_Tree_Controller, options: Reset_Options) -> Error {
	if c.destroyed do return base.error_create("FileTree has been destroyed")
	store, count := create_input_store(c, options.paths, options.prepared_input, "reset_paths", options.initial_expanded_paths) or_return
	if err := mark_unloaded(store, options.unloaded_directories); err != nil {
		path_store.path_store_destroy(store)
		return err
	}
	controller_replace_store(c, store, count, options.prepared_input != nil)
	return nil
}

// Takes over `next`.
@(private)
controller_replace_store :: proc(c: ^File_Tree_Controller, next: ^path_store.Path_Store, path_count_after: int, used_prepared_input: bool) {
	previous := c.store
	path_count_before := path_store.path_store_get_path_count(previous)
	visible_before := c.visible_count
	previous_focus := strings.clone(c.focused_path, context.temp_allocator)

	base.dispose(&c.unsubscribe)
	if c.path_stream != nil do path_stream_cancel(c.path_stream)
	child_loads_clear(&c.child_loads)
	if c.expand_loader != nil do expand_loader_clear(c.expand_loader)
	for len(c.finds) > 0 do find_end(c.finds[0], base.error_create("Tree changed during file lookup"))
	c.store = next
	// The old store may be delivering the event that led here.
	base.main_queue_post(previous, proc(data: rawptr) {path_store.path_store_destroy(cast(^path_store.Path_Store)data)})
	invalidate_known_paths(c)

	selected := make([dynamic]string, 0, path_set_len(&c.selected), context.temp_allocator)
	for path in path_set_items(&c.selected) {
		if resolved, ok := resolve_path(c, path); ok do append(&selected, resolved)
	}
	update_selected(c, selected[:])
	anchor, _ := resolve_path(c, c.anchor_path)
	replace_string(&c.anchor_path, anchor, c.allocator)

	// A reset cannot tell whether a temporary row or a drag target is still the same item.
	clear_drag_session(c)
	if c.renaming_path != "" {
		resolved, ok := resolve_path(c, c.renaming_path)
		if c.remove_if_canceled || !ok || resolved != c.renaming_path do clear_renaming(c)
	}
	// Closing an active search restores the expansion of the new store.
	if c.search_value != "" do remember_expansion(c)
	refresh_and_rebuild(c, previous_focus)
	subscribe_to_store(c)
	load_initially_expanded(c)
	emit(c)
	event := Mutation_Event {
		operation           = .Reset,
		canonical_changed   = true,
		projection_changed  = true,
		visible_count_delta = c.visible_count - visible_before,
		path_count_before   = path_count_before,
		path_count_after    = path_count_after,
		used_prepared_input = used_prepared_input,
	}
	emit_mutation(c, &event)
}

// Store events ---------------------------------------------------------------------------------------------------------

@(private)
emit :: proc(c: ^File_Tree_Controller, stream_page := false) {base.fire(&c.on_change, stream_page)}

@(private = "file")
emit_mutation :: proc(c: ^File_Tree_Controller, event: ^Mutation_Event) {
	if c.destroyed do return
	base.fire(&c.on_mutation[event.operation], event)
	base.fire(&c.on_any_mutation, event)
}

// Called at once and after every change. The argument is true for a page of a path stream.
file_tree_controller_subscribe :: proc(c: ^File_Tree_Controller, data: rawptr, call: proc(data: rawptr, stream_page: bool)) -> base.Disposable {
	d := base.subscribe(&c.on_change, data, call)
	call(data, false)
	return d
}

// Without a type: every mutation.
file_tree_controller_on_mutation :: proc(c: ^File_Tree_Controller, type: Maybe(Mutation_Type), data: rawptr, call: proc(data: rawptr, event: ^Mutation_Event)) -> base.Disposable {
	if t, ok := type.?; ok do return base.subscribe(&c.on_mutation[t], data, call)
	return base.subscribe(&c.on_any_mutation, data, call)
}

// Changes only the look of rows.
@(private)
is_load_transition :: proc(event: ^path_store.Event) -> bool {
	#partial switch event.operation {
	case .Begin_Child_Load, .Complete_Child_Load, .Fail_Child_Load, .Mark_Directory_Unloaded: return true
	}
	return false
}

@(private = "file")
subscribe_to_store :: proc(c: ^File_Tree_Controller) {
	c.unsubscribe = path_store.path_store_on_any(c.store, c, on_store_event)
}

@(private = "file")
on_store_event :: proc(data: rawptr, store_event: ^path_store.Event) {
	c := cast(^File_Tree_Controller)data
	if c.suppress_notifications do return
	// Read before callbacks can make edits of their own.
	stream_page := c.publishing_stream_page
	c.publishing_stream_page = false
	event := unwrap_load_batch(store_event)
	// Only removals and moves can invalidate tracked paths or be undone by a late page of a stream.
	remap := has_remove_or_move(&event)
	if c.path_stream != nil && (remap || c.staging_compact && event.operation != .Expand && event.operation != .Collapse) {
		path_stream_cancel(c.path_stream)
	}
	if c.expand_loader != nil do expand_loader_changed(c.expand_loader, store_event)
	if is_load_transition(&event) {
		child_loads_invalidate(&c.child_loads, c.store, &event)
		emit(c)
		return
	}
	if event.canonical_changed do invalidate_known_paths(c)
	if remap && !drag_survives(c, &event) do clear_drag_session(c)
	focus := strings.clone(c.focused_path, context.temp_allocator)
	if remap do focus = apply_mutation_state(c, &event)
	if additions, extended := extend_search(c, &event); extended {
		rebuild_visible_projection(c, refresh_search_after_mutation(c, focus, true), additions, true)
	} else {
		refresh_and_rebuild(c, focus)
	}
	child_loads_invalidate(&c.child_loads, c.store, &event)
	emit(c, stream_page)
	if c.destroyed do return
	if c.search_value == "" && (event.operation == .Expand || event.operation == .Collapse) {
		expanded := event.operation == .Expand
		if c.expand_loader == nil || expand_loader_toggle(c.expand_loader, event.path, expanded) {
			listener := c.options.on_expanded_change
			if listener.call != nil do listener.call(listener.data, event.path, expanded)
		}
	}
	if mutation, ok := to_mutation_event(&event, context.temp_allocator); ok do emit_mutation(c, &mutation)
}

// Upstream ends a drag with every change. Here a closed folder opens and loads its files under the pointer, and other programs
// write files, so only the end or a move of what is dragged, or of its target, counts.
@(private = "file")
drag_survives :: proc(c: ^File_Tree_Controller, event: ^path_store.Event) -> bool {
	session := c.drag_session.? or_return
	for path in session.dragged_paths do if moved, ok := remap_path_through_mutation(path, event); !ok || moved != path do return false
	if !session.has_target || session.target.directory_path == "" do return true
	moved, ok := remap_path_through_mutation(session.target.directory_path, event)
	return ok && moved == session.target.directory_path
}

@(private = "file")
refresh_and_rebuild :: proc(c: ^File_Tree_Controller, focus: string) {
	rebuild_visible_projection(c, refresh_search_after_mutation(c, focus, false))
}

// Moves focus, selection, rename and search state along. Returns the path to focus.
@(private = "file")
apply_mutation_state :: proc(c: ^File_Tree_Controller, event: ^path_store.Event) -> (focus: string) {
	remap_search_directories(c, event)
	if c.renaming_path != "" do for &edit in event_edits(event) {
		// A replacing move reports only the move, so an edit of the replaced item ends before the source is followed.
		moved_over := edit.operation == .Move && edit.to == c.renaming_path
		path, ok := remap_path_through_mutation(c.renaming_path, &edit)
		if moved_over || !ok {
			clear_renaming(c)
			break
		}
		replace_string(&c.renaming_path, path, c.allocator)
	}
	focus, _ = remap_path_through_mutation(c.focused_path, event, true)
	focus = strings.clone(focus, context.temp_allocator)

	selected := make([dynamic]string, 0, path_set_len(&c.selected), context.temp_allocator)
	for path in path_set_items(&c.selected) {
		moved := remap_path_through_mutation(path, event) or_continue
		if resolved, ok := resolve_path(c, moved); ok do append(&selected, resolved)
	}
	update_selected(c, unique_paths(selected[:]))
	anchor := ""
	if moved, ok := remap_path_through_mutation(c.anchor_path, event); ok do anchor, _ = resolve_path(c, moved)
	replace_string(&c.anchor_path, anchor, c.allocator)
	return
}

// Refreshes the number of visible rows and the focus. `focus` = "" focuses the first row.
@(private)
rebuild_visible_projection :: proc(c: ^File_Tree_Controller, focus: string, additions: []string = nil, extended := false) {
	sync_search_visibility(c, additions, extended)
	index := (0 if c.visible_count > 0 else -1) if focus == "" else resolve_focused_index(c, focus)
	path := visible_path_at(c, index) or_else ""
	replace_string(&c.focused_path, path, c.allocator)
	c.focused_index = -1 if path == "" else index
}

// Lookups --------------------------------------------------------------------------------------------------------------

// The canonical path of an existing item. Accepts directories without a slash.
@(private)
resolve_path :: proc(c: ^File_Tree_Controller, path: string, allocator := context.temp_allocator) -> (resolved: string, ok: bool) {
	if path == "" do return
	info := path_store.path_store_get_path_info(c.store, path, allocator) or_return
	return info.path, true
}

@(private)
store_is_expanded :: proc(c: ^File_Tree_Controller, path: string) -> bool {
	expanded, err := path_store.path_store_is_expanded(c.store, path)
	base.error_destroy(err)
	return expanded
}

// Path of a visible row, or ok = false.
@(private)
visible_path_at :: proc(c: ^File_Tree_Controller, index: int, allocator := context.temp_allocator) -> (path: string, ok: bool) {
	if index < 0 || index >= c.visible_count do return
	if c.search.is_filtered do return c.search.visible_paths[index], true
	rows := path_store.path_store_get_visible_slice(c.store, index, index, allocator)
	return rows.rows[0].path, true
}

@(private)
visible_path_range :: proc(c: ^File_Tree_Controller, start, end: int, allocator := context.temp_allocator) -> []string {
	if c.search.is_filtered do return c.search.visible_paths[start:end + 1]
	rows := path_store.path_store_get_visible_slice(c.store, start, end, allocator)
	out := make([]string, len(rows.rows), allocator)
	for row, i in rows.rows do out[i] = row.path
	return out
}

@(private)
invalidate_known_paths :: proc(c: ^File_Tree_Controller) {
	c.path_revision += 1
	if c.has_directories do delete(c.directories, c.allocator)
	if c.has_listed do path_store.path_list_destroy(c.listed, c.allocator)
	c.listed, c.directories = {}, nil
	c.has_listed, c.has_directories = false, false
}

@(private)
listed_paths :: proc(c: ^File_Tree_Controller) -> []string {
	if !c.has_listed {
		c.listed = path_store.path_store_list(c.store, "", c.allocator)
		c.has_listed = true
	}
	return c.listed.paths
}

@(private)
known_directories :: proc(c: ^File_Tree_Controller) -> []string {
	if !c.has_directories {
		set: base.Js_Set(string)
		base.js_set_init(&set, c.allocator)
		defer base.js_set_destroy(&set)
		collect_directories(&set, listed_paths(c))
		c.directories = base.js_set_items(&set, c.allocator)
		sort_paths(c.directories)
		c.has_directories = true
	}
	return c.directories
}

// Adds the directories of the paths as slices of them. A directory that is known has contributed its ancestors already.
@(private)
collect_directories :: proc(directories: ^base.Js_Set(string), paths: []string) {
	last := ""
	for path in paths {
		directory := path[:strings.last_index_byte(path, '/') + 1]
		if directory == last do continue
		last = directory
		for directory != "" {
			if !base.js_set_add(directories, directory) do break
			directory = get_parent_path(directory)
		}
	}
}

// Rows -----------------------------------------------------------------------------------------------------------------

file_tree_controller_get_visible_count :: proc(c: ^File_Tree_Controller) -> int {return c.visible_count}

// The rows start ..= end, clamped. Everything is allocated in `allocator`; use an arena, there is no matching destroy.
file_tree_controller_get_visible_rows :: proc(c: ^File_Tree_Controller, start, end: int, allocator: runtime.Allocator) -> []Visible_Row {
	first, last := max(0, start), min(c.visible_count - 1, end)
	if last < first do return nil
	out := make([]Visible_Row, last - first + 1, allocator)
	for &row, i in out {
		index := first + i
		raw := index
		if c.search.is_filtered do raw = store_index_of(c, c.search.visible_paths[index])
		ctx, ok := path_store.path_store_get_visible_row_context(c.store, raw, allocator)
		assert(ok, "Missing row for a visible index")
		row = create_visible_row(c, ctx.row, ctx.ancestor_paths, index, ctx.pos_in_set, ctx.set_size)
	}
	return out
}

@(private = "file")
create_visible_row :: proc(c: ^File_Tree_Controller, row: path_store.Visible_Row, ancestor_paths: []string, index, pos_in_set, set_size: int) -> Visible_Row {
	return {
		load_state         = row.load_state,
		ancestor_paths     = ancestor_paths,
		depth              = row.depth,
		flattened_segments = row.flattened_segments,
		has_children       = row.has_children || row.load_state != .Loaded,
		index              = index,
		is_focused         = row.path == c.focused_path,
		is_selected        = path_set_has(&c.selected, row.path),
		is_expanded        = row.is_expanded,
		is_flattened       = row.is_flattened,
		kind               = row.kind,
		level              = row.depth,
		name               = row.name,
		path               = row.path,
		pos_in_set         = pos_in_set,
		set_size           = set_size,
	}
}

@(private)
Sticky_Candidate :: struct {
	row:               Visible_Row,
	subtree_end_index: int,
}

// The folders that stay visible above the rows at a scroll position, outermost first.
@(private)
get_sticky_row_candidates :: proc(c: ^File_Tree_Controller, scroll_top, item_height: f64, allocator: runtime.Allocator) -> []Sticky_Candidate {
	if c.visible_count == 0 || scroll_top <= 0 || item_height <= 0 do return nil
	out := make([dynamic]Sticky_Candidate, 0, 8, allocator)
	for slot := 0; slot < c.visible_count; slot += 1 {
		threshold := min(c.visible_count - 1, int(math.floor(scroll_top / item_height + f64(slot))))
		candidate, ok := sticky_candidate_at(c, threshold, slot, allocator)
		if !ok && threshold > 0 do candidate, ok = sticky_candidate_at(c, threshold - 1, slot, allocator)
		if !ok do break
		append(&out, candidate)
	}
	return out[:]
}

@(private = "file")
sticky_candidate_at :: proc(c: ^File_Tree_Controller, index, slot: int, allocator: runtime.Allocator) -> (out: Sticky_Candidate, ok: bool) {
	raw := index
	if c.search.is_filtered do raw = store_index_of(c, c.search.visible_paths[index])
	ctx := path_store.path_store_get_visible_row_context(c.store, raw, allocator) or_return
	if slot < len(ctx.ancestor_rows) {
		a := ctx.ancestor_rows[slot]
		out = {create_visible_row(c, a.row, a.ancestor_paths, a.index, a.pos_in_set, a.set_size), a.subtree_end_index}
	} else {
		if slot != len(ctx.ancestor_rows) || ctx.row.kind != .Directory || !ctx.row.is_expanded do return
		out = {create_visible_row(c, ctx.row, ctx.ancestor_paths, ctx.index, ctx.pos_in_set, ctx.set_size), ctx.subtree_end_index}
	}
	if c.search.is_filtered {
		// Upstream scans all filtered rows here. The bounds of the subtree are found by binary search instead.
		out.row.index = search_index_of(c, out.row.path)
		if out.row.index < 0 do return {}, false
		out.subtree_end_index = search_insertion_index(c, c.search.visible_paths[:], out.subtree_end_index + 1) - 1
	}
	return out, true
}

// Position of a row in the store, which search does not filter; -1 when hidden.
@(private)
store_index_of :: proc(c: ^File_Tree_Controller, path: string) -> int {
	index, ok := path_store.path_store_get_visible_index(c.store, path)
	return index if ok else -1
}

// Items ----------------------------------------------------------------------------------------------------------------

// A value that stands for one existing item. The path belongs to the allocator given to file_tree_controller_get_item.
Item_Handle :: struct {
	controller:   ^File_Tree_Controller,
	path:         string, // canonical
	is_directory: bool,
}

// Accepts `src/` and `src` for a directory.
file_tree_controller_get_item :: proc(c: ^File_Tree_Controller, path: string, allocator := context.allocator) -> (item: Item_Handle, ok: bool) {
	info := path_store.path_store_get_path_info(c.store, path, allocator) or_return
	return {c, info.path, info.kind == .Directory}, true
}

item_select :: proc(item: Item_Handle) {file_tree_controller_select_path(item.controller, item.path)}
item_deselect :: proc(item: Item_Handle) {file_tree_controller_deselect_path(item.controller, item.path)}
item_toggle_select :: proc(item: Item_Handle) {file_tree_controller_toggle_path_selection(item.controller, item.path)}
item_focus :: proc(item: Item_Handle) {file_tree_controller_focus_path(item.controller, item.path)}
item_is_focused :: proc(item: Item_Handle) -> bool {return item.controller.focused_path == item.path}
item_is_selected :: proc(item: Item_Handle) -> bool {return path_set_has(&item.controller.selected, item.path)}
// The rest is for directories only; files are never expanded.
item_is_expanded :: proc(item: Item_Handle) -> bool {return item.is_directory && store_is_expanded(item.controller, item.path)}
item_expand :: proc(item: Item_Handle) {if item.is_directory do expand_directory(item.controller, item.path)}
item_collapse :: proc(item: Item_Handle) {if item.is_directory do collapse_directory(item.controller, item.path)}
item_toggle :: proc(item: Item_Handle) {if item.is_directory do toggle_directory(item.controller, item.path)}

@(private = "file")
collapse_directory :: proc(c: ^File_Tree_Controller, path: string) {base.error_destroy(path_store.path_store_collapse(c.store, path))}

// Opens the ancestors too.
@(private)
expand_directory :: proc(c: ^File_Tree_Controller, path: string) {
	expand_ancestors(c, path)
	if !store_is_expanded(c, path) do base.error_destroy(path_store.path_store_expand(c.store, path))
}

@(private)
expand_ancestors :: proc(c: ^File_Tree_Controller, path: string) {
	for ancestor in get_ancestor_directory_paths(path) {
		if !store_is_expanded(c, ancestor) do base.error_destroy(path_store.path_store_expand(c.store, ancestor))
	}
}

@(private = "file")
toggle_directory :: proc(c: ^File_Tree_Controller, path: string) {
	if store_is_expanded(c, path) do collapse_directory(c, path)
	else do expand_directory(c, path)
}

// For rows on screen: ignores items that have disappeared meanwhile, and remembers what the user closes during a search, so
// that the search keeps it closed. Toggling again returns the directory to the default of the search.
file_tree_controller_toggle_directory :: proc(c: ^File_Tree_Controller, path: string) {
	info, ok := path_store.path_store_get_path_info(c.store, path, context.temp_allocator)
	if !ok || info.kind != .Directory do return
	if c.search_value != "" {
		if path_map_has(&c.search.collapsed_overrides, info.path) do path_map_delete(&c.search.collapsed_overrides, info.path)
		else if store_is_expanded(c, info.path) do path_map_set(&c.search.collapsed_overrides, info.path, struct{}{})
	}
	toggle_directory(c, info.path)
}

// Addition: opens or closes a directory with everything below it in one step (VS Code's list.expandRecursively and
// workbench.files.action.collapseExplorerFolders). "" stands for the whole tree. Ignored during a search.
file_tree_controller_set_expanded_recursively :: proc(c: ^File_Tree_Controller, path: string, expanded: bool) {
	if c.search_value != "" do return
	root := ""
	if path != "" {
		ok: bool
		if root, ok = resolve_path(c, path); !ok do return
	}
	open: base.Js_Set(string)
	base.js_set_init(&open, context.temp_allocator)
	changed := make([dynamic]string, context.temp_allocator)
	for directory in known_directories(c) do if strings.has_prefix(directory, root) {
		append(&changed, directory)
		if expanded do base.js_set_add(&open, directory)
	}
	if !set_expanded_paths(c, &open, changed[:]) do return
	rebuild_visible_projection(c, strings.clone(c.focused_path, context.temp_allocator))
	if expanded do load_initially_expanded(c)
	emit(c)
}

// Expansion ------------------------------------------------------------------------------------------------------------

// Sorted. While filtering: the state that search restores when it closes.
file_tree_controller_get_expanded_paths :: proc(c: ^File_Tree_Controller, allocator := context.allocator) -> []string {
	if c.search_value != "" do return clone_strings(path_set_items(&c.search.previous_expanded), allocator)
	list := path_store.path_store_get_expanded_directory_paths(c.store, context.temp_allocator)
	sort_paths(list.paths)
	return clone_strings(list.paths, allocator)
}

// Restores one complete set, with expanded directories inside of closed ones. While filtering this changes the state that
// search restores.
file_tree_controller_set_expanded_paths :: proc(c: ^File_Tree_Controller, paths: []string) {
	if c.expand_loader != nil do expand_loader_restore(c.expand_loader, paths)
	expanded: base.Js_Set(string)
	base.js_set_init(&expanded, context.temp_allocator)
	for path in paths {
		if path == "" do continue
		info, ok := path_store.path_store_get_path_info(c.store, path, context.temp_allocator)
		if ok && info.kind == .Directory do base.js_set_add(&expanded, info.path)
	}
	if c.search_value != "" {
		items := base.js_set_items(&expanded, context.temp_allocator)
		if path_set_equals(&c.search.previous_expanded, items) do return
		sort_paths(items)
		path_set_replace(&c.search.previous_expanded, items, c.allocator)
	} else {
		// Only open and requested directories can change.
		open := path_store.path_store_get_expanded_directory_paths(c.store, context.temp_allocator)
		directories := make([dynamic]string, 0, len(open.paths) + base.js_set_len(&expanded), context.temp_allocator)
		append(&directories, ..open.paths)
		append(&directories, ..base.js_set_items(&expanded, context.temp_allocator))
		if !set_expanded_paths(c, &expanded, directories[:]) do return
	}
	refresh_and_rebuild(c, strings.clone(c.focused_path, context.temp_allocator))
	emit(c)
}

// Opens the directories of the list that are in the set and closes the others, without telling subscribers.
@(private)
set_expanded_paths :: proc(c: ^File_Tree_Controller, expanded: ^base.Js_Set(string), directories: []string) -> (changed: bool) {
	previous := c.suppress_notifications
	c.suppress_notifications = true
	defer c.suppress_notifications = previous
	for path in directories {
		should_expand := base.js_set_has(expanded, path)
		if should_expand == store_is_expanded(c, path) do continue
		err := path_store.path_store_expand(c.store, path) if should_expand else path_store.path_store_collapse(c.store, path)
		base.error_destroy(err)
		changed = true
	}
	return
}

// Mutations ------------------------------------------------------------------------------------------------------------

file_tree_controller_add :: proc(c: ^File_Tree_Controller, path: string) -> Error {return path_store.path_store_add(c.store, path)}

file_tree_controller_remove :: proc(c: ^File_Tree_Controller, path: string, recursive := false) -> Error {
	return path_store.path_store_remove(c.store, path, recursive)
}

// When `to` is an existing directory the item moves into it under its own name.
file_tree_controller_move :: proc(c: ^File_Tree_Controller, from, to: string, collision := Collision_Strategy.Error) -> Error {
	return path_store.path_store_move(c.store, from, to, collision)
}

file_tree_controller_batch :: proc(c: ^File_Tree_Controller, operations: []Batch_Operation) -> Error {
	return path_store.path_store_batch(c.store, operations)
}

// Loading --------------------------------------------------------------------------------------------------------------

@(private = "file")
require_directory :: proc(c: ^File_Tree_Controller, path: string) -> (string, Error) {
	info, ok := path_store.path_store_get_path_info(c.store, path, context.temp_allocator)
	if path == "" || !ok || info.kind != .Directory do return "", error("Expected a known directory: \"%s\"", path)
	return info.path, nil
}

@(private = "file")
require_alive :: proc(c: ^File_Tree_Controller) -> Error {
	return base.error_create("FileTree has been destroyed") if c.destroyed else nil
}

// Loads unloaded directories when they open. `disconnect` ends it; only one loader at a time.
file_tree_controller_load_on_expand :: proc(c: ^File_Tree_Controller, loader: Child_Loader) -> Error {
	require_alive(c) or_return
	if c.expand_loader != nil do return base.error_create("A child loader is already connected")
	if c.staging_compact do path_stream_cancel(c.path_stream)
	c.expand_loader = expand_loader_create(c, loader, c.allocator)
	load_initially_expanded(c)
	return nil
}

file_tree_controller_disconnect_loader :: proc(c: ^File_Tree_Controller) {
	loader := c.expand_loader
	if loader == nil do return
	c.expand_loader = nil
	expand_loader_disconnect(loader)
}

// Loads a directory again whose load has failed.
file_tree_controller_retry_load :: proc(c: ^File_Tree_Controller, path: string) -> Error {
	if c.expand_loader == nil do return nil
	expand_loader_retry(c.expand_loader, require_directory(c, path) or_return)
	return nil
}

// Search opens rows for a while. Loads follow the expansion that is restored afterwards.
@(private)
controller_is_expanded_for_load :: proc(c: ^File_Tree_Controller, path: string) -> bool {
	return path_set_has(&c.search.previous_expanded, path) if c.search_value != "" else store_is_expanded(c, path)
}

@(private = "file")
load_initially_expanded :: proc(c: ^File_Tree_Controller) {
	if c.expand_loader == nil do return
	open := make([dynamic]string, context.temp_allocator)
	unloaded := path_store.path_store_get_unloaded_directories(c.store, context.temp_allocator)
	for path in unloaded.paths do if controller_is_expanded_for_load(c, path) do append(&open, path)
	expand_loader_restore(c.expand_loader, open[:])
}

// Replaces the direct children of a directory ("" = the root) by a complete listing. Subtrees that stay are not touched.
file_tree_controller_replace_children :: proc(c: ^File_Tree_Controller, path: string, listing: Child_Page) -> Error {
	require_alive(c) or_return
	parent := path
	if path != "" do parent = require_directory(c, path) or_return
	return child_loads_replace(&c.child_loads, c.store, parent, listing)
}

file_tree_controller_mark_directory_unloaded :: proc(c: ^File_Tree_Controller, path: string) -> Error {
	return path_store.path_store_mark_directory_unloaded(c.store, require_directory(c, path) or_return)
}

file_tree_controller_get_directory_load_state :: proc(c: ^File_Tree_Controller, path: string) -> (Directory_Load_State, Error) {
	directory, err := require_directory(c, path)
	if err != nil do return {}, err
	return path_store.path_store_get_directory_load_state(c.store, directory)
}

// For callers that fetch the children themselves. Returns a reference: child_load_release.
file_tree_controller_begin_child_load :: proc(c: ^File_Tree_Controller, path: string) -> (load: ^Child_Load, err: Error) {
	require_alive(c) or_return
	return child_loads_begin(&c.child_loads, c.store, require_directory(c, path) or_return)
}

// The view reports scrolling. A stream pauses while enough rows are ready below the viewport.
file_tree_controller_on_viewport_scroll :: proc(c: ^File_Tree_Controller, top, height, item_height: f64) {
	if c.path_stream == nil || c.path_stream.is_compact do return
	stream_scroll_budget_scroll(&c.path_stream.budget, f64(c.visible_count) * item_height > top + height * 3)
}
