// Ported from pierrecomputer/pierre/packages/trees/src/model/FileTreeController.ts and searchHelpers.ts (Apache-2.0)
// Search: which items match, which rows they open, and the filtered list of rows.
//
// Upstream keeps sets of all matching paths. Whether a path matches can be computed from the path, so only the matching lists
// and the directories on the way to them are stored.
package trees

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:path_store"

@(private)
Search_State :: struct {
	arena:                      runtime.Arena, // all strings and sets below, until the next full refresh
	listed_matches:             [dynamic]string, // files and explicit empty directories, in tree order
	listed_directory_matches:   base.Js_Set(string), // the directories among them
	implicit_matches:           base.Js_Set(string), // directories that are not listed themselves, sorted when requested
	has_visible_set:            bool, // only matches and the directories below are shown
	visible_directories:        base.Js_Set(string),
	has_expansion:              bool,
	expansion:                  base.Js_Set(string), // directories opened by the search
	is_filtered:                bool,
	visible_paths:              [dynamic]string, // rows of the filtered tree
	// These outlive a refresh.
	collapsed_overrides:        Path_Map(struct{}), // matched directories that the user closed
	previous_expanded:          Path_Set, // restored when the search closes
}

@(private)
search_state_init :: proc(s: ^Search_State, allocator: runtime.Allocator) {
	s.arena.backing_allocator = allocator
	path_map_init(&s.collapsed_overrides, allocator)
	s.previous_expanded = path_set_create(nil, allocator)
}

@(private)
search_state_destroy :: proc(s: ^Search_State) {
	runtime.arena_destroy(&s.arena)
	path_map_destroy(&s.collapsed_overrides)
	path_set_destroy(&s.previous_expanded)
}

// Forgets the matches, not the state that outlives a refresh.
@(private = "file")
search_reset :: proc(s: ^Search_State) {
	runtime.arena_destroy(&s.arena)
	a := runtime.arena_allocator(&s.arena)
	s.listed_matches = make([dynamic]string, a)
	s.visible_paths = make([dynamic]string, a)
	s.listed_directory_matches, s.implicit_matches, s.visible_directories, s.expansion = {}, {}, {}, {}
	base.js_set_init(&s.listed_directory_matches, a)
	base.js_set_init(&s.implicit_matches, a)
	base.js_set_init(&s.visible_directories, a)
	base.js_set_init(&s.expansion, a)
	s.has_visible_set, s.has_expansion, s.is_filtered = false, false, false
}

@(private = "file")
search_keep :: proc(s: ^Search_State, path: string) -> string {return strings.clone(path, runtime.arena_allocator(&s.arena))}

@(private = "file")
matches :: proc(c: ^File_Tree_Controller, path: string) -> bool {
	provider := c.options.search_text
	return contains_ignore_case(path if provider.call == nil else provider.call(provider.data, path), c.search_value)
}

@(private = "file")
match_count :: proc(s: ^Search_State) -> int {return len(s.listed_matches) + base.js_set_len(&s.implicit_matches)}

// Public ---------------------------------------------------------------------------------------------------------------

// Opens the search with a query; an empty one shows all rows.
file_tree_controller_set_search :: proc(c: ^File_Tree_Controller, value: string) {set_search_state(c, value, true, true)}
file_tree_controller_open_search :: proc(c: ^File_Tree_Controller, initial_value := "") {set_search_state(c, initial_value, true, true)}
file_tree_controller_close_search :: proc(c: ^File_Tree_Controller) {set_search_state(c, "", false, true)}
file_tree_controller_is_search_open :: proc(c: ^File_Tree_Controller) -> bool {return c.search_open}
// Normalized: trimmed, in lower case, with '/' separators.
file_tree_controller_get_search_value :: proc(c: ^File_Tree_Controller) -> string {return c.search_value}

// Takes effect with the next change of the query.
file_tree_controller_set_search_mode :: proc(c: ^File_Tree_Controller, mode: Search_Mode) {
	if c.options.search_mode == mode do return
	c.options.search_mode = mode
	if c.search_value == "" do return
	focus := refresh_active_search(c)
	rebuild_visible_projection(c, focus)
	emit(c)
}

// The listed items in tree order, then the other matching directories in path order. The slice is allocated, the strings are
// borrowed until the tree or the query changes.
file_tree_controller_get_search_matching_paths :: proc(c: ^File_Tree_Controller, allocator := context.temp_allocator) -> []string {
	if c.search_value == "" do return nil
	s := &c.search
	out := make([dynamic]string, 0, match_count(s), allocator)
	append(&out, ..s.listed_matches[:])
	implicit := base.js_set_items(&s.implicit_matches, context.temp_allocator)
	sort_paths(implicit)
	append(&out, ..implicit)
	return out[:]
}

file_tree_controller_focus_next_search_match :: proc(c: ^File_Tree_Controller) {focus_relative_match(c, 1)}
file_tree_controller_focus_previous_search_match :: proc(c: ^File_Tree_Controller) {focus_relative_match(c, -1)}

@(private = "file")
focus_relative_match :: proc(c: ^File_Tree_Controller, direction: int) {
	paths := file_tree_controller_get_search_matching_paths(c)
	if len(paths) == 0 do return
	current := -1
	if c.focused_path != "" do current, _ = slice.linear_search(paths, c.focused_path)
	next := clamp(current + direction, 0, len(paths) - 1)
	if current < 0 do next = 0 if direction > 0 else len(paths) - 1
	file_tree_controller_focus_path(c, paths[next])
}

// State changes --------------------------------------------------------------------------------------------------------

@(private)
remember_expansion :: proc(c: ^File_Tree_Controller) {
	list := path_store.path_store_get_expanded_directory_paths(c.store, context.temp_allocator)
	sort_paths(list.paths)
	path_set_replace(&c.search.previous_expanded, list.paths, c.allocator)
}

@(private)
set_search_state :: proc(c: ^File_Tree_Controller, value: string, open: bool, notify: bool) {
	next := normalize_search_query(value, context.temp_allocator) if open else ""
	if c.search_open == open && c.search_value == next do return
	previous := strings.clone(c.search_value, context.temp_allocator)
	// An open but empty search still allows ordinary folder toggles.
	if previous == "" && next != "" do remember_expansion(c)
	c.search_open = open
	replace_string(&c.search_value, next, c.allocator)

	if next == "" {
		path_map_clear(&c.search.collapsed_overrides)
		restore_expansion(c, !open)
		path_set_replace(&c.search.previous_expanded, nil, c.allocator)
		search_reset(&c.search)
		rebuild_visible_projection(c, strings.clone(c.focused_path, context.temp_allocator))
	} else if previous != "" && strings.contains(next, previous) && all_match(c) {
		// A narrower query that removes nothing keeps the rows.
		if len(c.search.listed_matches) > 0 do focus_path(c, c.search.listed_matches[0], false)
	} else {
		rebuild_visible_projection(c, refresh_active_search(c))
	}

	if next == "" && c.expand_loader != nil do expand_loader_wake(c.expand_loader)
	if notify {
		notify_search_change(c)
		emit(c)
	}
}

@(private)
notify_search_change :: proc(c: ^File_Tree_Controller) {
	listener := c.options.on_search_change
	if listener.call != nil do listener.call(listener.data, c.search_value, c.search_open)
}

@(private = "file")
all_match :: proc(c: ^File_Tree_Controller) -> bool {
	for path in c.search.listed_matches do if !matches(c, path) do return false
	cursor: base.Js_Map_Cursor
	for path in base.js_set_next(&c.search.implicit_matches, &cursor) do if !matches(c, path) do return false
	return true
}

@(private = "file")
restore_expansion :: proc(c: ^File_Tree_Controller, keep_selected_open: bool) {
	expanded: base.Js_Set(string)
	base.js_set_init(&expanded, context.temp_allocator)
	for path in path_set_items(&c.search.previous_expanded) do base.js_set_add(&expanded, path)
	if keep_selected_open do for path in path_set_items(&c.selected) {
		rest := path
		for ancestor in next_ancestor_path(&rest) do base.js_set_add(&expanded, ancestor)
	}
	// Only folders that search opened or that are needed afterwards can change.
	directories := make([dynamic]string, context.temp_allocator)
	if c.search.has_expansion do append(&directories, ..base.js_set_items(&c.search.expansion, context.temp_allocator))
	append(&directories, ..base.js_set_items(&expanded, context.temp_allocator))
	set_expanded_paths(c, &expanded, directories[:])
}

// Finds all matches again, opens the way to them, and returns the path to focus.
@(private)
refresh_active_search :: proc(c: ^File_Tree_Controller) -> (focus: string) {
	s := &c.search
	search_reset(s)
	prune_collapsed_overrides(c)
	for path in listed_paths(c) do if matches(c, path) {
		kept := search_keep(s, path)
		append(&s.listed_matches, kept)
		if is_directory_path(kept) do base.js_set_add(&s.listed_directory_matches, kept)
	}
	for path in known_directories(c) {
		if matches(c, path) && !base.js_set_has(&s.listed_directory_matches, path) do base.js_set_add(&s.implicit_matches, search_keep(s, path))
	}
	s.has_visible_set = c.options.search_mode == .Hide_Non_Matches && match_count(s) > 0

	collect_directories(&s.expansion, s.listed_matches[:])
	collect_directories_above(&s.expansion, &s.implicit_matches)
	s.has_expansion = true
	cursor: base.Js_Map_Cursor
	if s.has_visible_set do for path in base.js_set_next(&s.expansion, &cursor) do base.js_set_add(&s.visible_directories, path)
	if c.options.search_mode == .Expand_Matches {
		for path in path_set_items(&s.previous_expanded) do base.js_set_add(&s.expansion, search_keep(s, path))
	}
	// What the user closed stays closed, but visible, so that it can be opened again.
	for path in path_map_keys(&s.collapsed_overrides) {
		base.js_set_delete(&s.expansion, path)
		if !s.has_visible_set do continue
		kept := search_keep(s, path)
		base.js_set_add(&s.visible_directories, kept)
		rest := kept
		for ancestor in next_ancestor_path(&rest) do base.js_set_add(&s.visible_directories, ancestor)
	}
	set_expanded_paths(c, &s.expansion, known_directories(c))

	if len(s.listed_matches) > 0 do return s.listed_matches[0]
	cursor = {}
	if path, ok := base.js_set_next(&s.implicit_matches, &cursor); ok do return path
	return strings.clone(c.focused_path, context.temp_allocator)
}

// A directory is one of its own directories here, like upstream: a matching directory opens.
@(private = "file")
collect_directories_above :: proc(directories: ^base.Js_Set(string), paths: ^base.Js_Set(string)) {
	collect_directories(directories, base.js_set_items(paths, context.temp_allocator))
}

// Overrides of directories that no longer exist must not affect a later search.
@(private = "file")
prune_collapsed_overrides :: proc(c: ^File_Tree_Controller) {
	for path in path_map_keys(&c.search.collapsed_overrides) {
		info, ok := path_store.path_store_get_path_info(c.store, path, context.temp_allocator)
		if !ok || info.kind != .Directory || info.path != path do path_map_delete(&c.search.collapsed_overrides, path)
	}
}

// Keeps the overrides and the expansion to restore attached to directories through renames and removals.
@(private)
remap_search_directories :: proc(c: ^File_Tree_Controller, event: ^path_store.Event) {
	if c.search_value == "" do return
	remap :: proc(c: ^File_Tree_Controller, paths: []string, event: ^path_store.Event) -> []string {
		out := make([dynamic]string, 0, len(paths), context.temp_allocator)
		for path in paths {
			moved := remap_path_through_mutation(path, event) or_continue
			info, ok := path_store.path_store_get_path_info(c.store, moved, context.temp_allocator)
			if ok && info.kind == .Directory do append(&out, info.path)
		}
		return unique_paths(out[:])
	}
	overrides := remap(c, path_map_keys(&c.search.collapsed_overrides), event)
	path_map_clear(&c.search.collapsed_overrides)
	for path in overrides do path_map_set(&c.search.collapsed_overrides, path, struct{}{})
	previous := remap(c, path_set_items(&c.search.previous_expanded), event)
	sort_paths(previous)
	path_set_replace(&c.search.previous_expanded, previous, c.allocator)
}

// Finds the matches again after the paths have changed. The focus stays on a match, or on a row that search has made visible.
@(private)
refresh_search_after_mutation :: proc(c: ^File_Tree_Controller, fallback: string, reuse_matches: bool) -> string {
	if c.search_value == "" do return fallback
	best: string
	if !reuse_matches do best = refresh_active_search(c)
	else if len(c.search.listed_matches) > 0 do best = c.search.listed_matches[0]
	else do best = strings.clone(c.focused_path, context.temp_allocator)
	focused := c.focused_path
	if focused != "" {
		_, exists := resolve_path(c, focused)
		if exists && matches(c, focused) || c.search.has_visible_set && base.js_set_has(&c.search.visible_directories, focused) {
			return strings.clone(focused, context.temp_allocator)
		}
	}
	return best
}

// Additions keep the order of earlier matches, so they can be merged in. Returns the new rows of the filtered tree, and
// extended = false when everything has to be searched again.
@(private)
extend_search :: proc(c: ^File_Tree_Controller, event: ^path_store.Event) -> (rows: []string, extended: bool) {
	s := &c.search
	if c.search_value == "" || !s.has_expansion || path_map_len(&s.collapsed_overrides) > 0 do return

	added := make([dynamic]string, context.temp_allocator)
	directories: base.Js_Set(string)
	base.js_set_init(&directories, context.temp_allocator)
	for &edit in event_edits(event) {
		if edit.operation != .Add {
			if is_load_transition(&edit) do continue
			return
		}
		path := search_keep(s, edit.path)
		if is_directory_path(path) {
			if matches(c, path) do return
			base.js_set_add(&directories, path)
		} else if matches(c, path) do append(&added, path)
		for parent in get_ancestor_directory_paths(path) do base.js_set_add(&directories, parent)
	}
	new_matches := make([dynamic]string, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for path in base.js_set_next(&directories, &cursor) {
		if base.js_set_has(&s.implicit_matches, path) do continue
		// A matching empty folder that gets its first child changes from one group to the other.
		if base.js_set_has(&s.listed_directory_matches, path) do return
		if matches(c, path) do append(&new_matches, path)
	}
	for path in new_matches do base.js_set_add(&s.implicit_matches, path)

	if c.options.search_mode == .Hide_Non_Matches && len(added) > 0 do s.has_visible_set = true
	for path in added {
		rest := path
		for parent in next_ancestor_path(&rest) {
			base.js_set_add(&s.expansion, parent)
			if s.has_visible_set do base.js_set_add(&s.visible_directories, parent)
		}
	}
	// New directories may be open by default.
	set_expanded_paths(c, &s.expansion, base.js_set_items(&directories, context.temp_allocator))
	merge_search_paths(c, &s.listed_matches, added[:])
	if !s.has_visible_set do return nil, true
	// Even an addition that does not match can split a flattened row and reveal another ancestor.
	cursor = {}
	for path in base.js_set_next(&directories, &cursor) {
		visible := base.js_set_has(&s.visible_directories, path) || base.js_set_has(&s.implicit_matches, path)
		if visible && store_index_of(c, path) >= 0 && search_index_of(c, path) < 0 do append(&added, path)
	}
	return added[:], true
}

// Recomputes the filtered rows and the number of visible rows.
@(private)
sync_search_visibility :: proc(c: ^File_Tree_Controller, additions: []string, extended: bool) {
	s := &c.search
	store_count := path_store.path_store_get_visible_count(c.store)
	if c.search_value == "" || !s.has_visible_set {
		if c.search_value == "" do s.has_expansion = false
		s.is_filtered = false
		c.visible_count = store_count
		return
	}
	// Additions shift the rows of the store, but the rows of the filtered tree keep their order.
	if extended && s.is_filtered {
		merge_search_paths(c, &s.visible_paths, additions)
		c.visible_count = len(s.visible_paths)
		return
	}
	clear(&s.visible_paths)
	projection := path_store.path_store_get_visible_tree_projection_data(c.store, allocator = c.allocator)
	defer path_store.tree_projection_destroy(&projection)
	for path in projection.list.paths {
		if matches(c, path) || base.js_set_has(&s.visible_directories, path) do append(&s.visible_paths, search_keep(s, path))
	}
	s.is_filtered = true
	c.visible_count = len(s.visible_paths)
}

// Rows of the filtered tree --------------------------------------------------------------------------------------------

// Number of paths whose rows in the store come before `raw_index`. The list is in tree order; its indexes in the store shift
// with every addition, so they are looked up.
@(private)
search_insertion_index :: proc(c: ^File_Tree_Controller, paths: []string, raw_index: int, start := 0) -> int {
	low, high := start, len(paths)
	for low < high {
		mid := (low + high) / 2
		if store_index_of(c, paths[mid]) < raw_index do low = mid + 1
		else do high = mid
	}
	return low
}

@(private)
search_index_of :: proc(c: ^File_Tree_Controller, path: string) -> int {
	raw := store_index_of(c, path)
	if raw < 0 do return -1
	paths := c.search.visible_paths[:]
	index := search_insertion_index(c, paths, raw)
	return index if index < len(paths) && paths[index] == path else -1
}

// Merges new rows, in any order, into a list in tree order. Both kinds of strings live in the search arena.
@(private = "file")
merge_search_paths :: proc(c: ^File_Tree_Controller, list: ^[dynamic]string, added: []string) {
	Entry :: struct {
		path:  string,
		index: int,
	}
	if len(added) == 0 do return
	entries := make([]Entry, len(added), context.temp_allocator)
	for path, i in added do entries[i] = {path, store_index_of(c, path)}
	slice.sort_by(entries, proc(a, b: Entry) -> bool {return a.index < b.index})

	// Filled from the end, so nothing is overwritten before it has moved.
	old := len(list)
	resize(list, old + len(entries))
	out := len(list)
	#reverse for entry in entries {
		start := search_insertion_index(c, list[:old], entry.index)
		tail := old - start
		copy(list[out - tail:out], list[start:old])
		out -= tail + 1
		list[out] = entry.path
		old = start
	}
}
