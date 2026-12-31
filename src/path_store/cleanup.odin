// Ported from pierrecomputer/pierre/packages/path-store-wat/lib/store.ts and src/mutate.wat (Apache-2.0)
package path_store

import "base:runtime"
import "hc:base"

// Frees what removed nodes left behind and emits a Cleanup event. Not allowed inside a batch or while a load is active.
path_store_cleanup :: proc(s: ^Path_Store, mode := Cleanup_Mode.Stable) -> (result: Cleanup_Result, err: Error) {
	if len(s.transactions) > 0 do return {}, error("Cleanup cannot run during an open batch or transaction.")
	cursor: base.Js_Map_Cursor
	for _, info in base.js_map_next(&s.load_info, &cursor) do if info.state == .Loading && info.active_attempt_id != 0 {
		return {}, error("Cleanup cannot run while directory loads are active.")
	}
	previous := path_store_get_visible_count(s)
	result.mode = mode
	result.ids_preserved = mode == .Stable
	result.active_node_count_before = s.active_count
	result.load_info_entry_count_before = base.js_map_len(&s.load_info)
	result.segment_count_before = len(s.segments.items) - 1
	result.total_node_slot_count_before = len(s.nodes) - 1
	s.revision += 1
	if mode == .Stable do stable_cleanup(s)
	else do aggressive_cleanup(s)
	result.active_node_count_after = s.active_count
	result.load_info_entry_count_after = base.js_map_len(&s.load_info)
	result.segment_count_after = len(s.segments.items) - 1
	result.total_node_slot_count_after = len(s.nodes) - 1
	result.reclaimed_load_info_entry_count = result.load_info_entry_count_before - result.load_info_entry_count_after
	result.reclaimed_node_slot_count = result.total_node_slot_count_before - result.total_node_slot_count_after
	result.reclaimed_segment_count = result.segment_count_before - result.segment_count_after
	events_begin(s)
	defer events_end(s)
	record_event(s, {operation = .Cleanup, projection_changed = mode != .Stable, cleanup = result}, previous)
	return result, nil
}

@(private = "file")
Retained_Load :: struct {
	id:   Node_Id,
	info: Load_Info,
}

// Load states worth keeping, taken out of the store. A loaded directory needs no entry.
@(private = "file")
take_load_infos :: proc(s: ^Path_Store) -> [dynamic]Retained_Load {
	retained := make([dynamic]Retained_Load, s.allocator)
	cursor: base.Js_Map_Cursor
	for id, info in base.js_map_next(&s.load_info, &cursor) {
		if info.state == .Loaded do delete(info.error_message, s.allocator)
		else do append(&retained, Retained_Load{id, info})
	}
	base.js_map_clear(&s.load_info)
	return retained
}

// Keeps the first n elements in a block of that size.
@(private = "file")
truncate :: proc(array: ^#soa[dynamic]$T, n: int) {
	smaller := make(#soa[dynamic]T, n, array.allocator)
	for i in 0 ..< n do smaller[i] = array[i]
	delete(array^)
	array^ = smaller
}

// Keeps node ids: drops dead names, the unused parts of the child pool and removed nodes at the end of the table.
@(private = "file")
stable_cleanup :: proc(s: ^Path_Store) {
	loads := take_load_infos(s)
	defer delete(loads)

	// Names. The pinned names keep their ids because they are interned first.
	old := s.segments
	segments_init(&s.segments, s.active_count, s.allocator)
	for id in 1 ..< s.unlisted_rank do segment_intern(&s.segments, old.items[id].text)
	for id in 1 ..< len(s.nodes) do if .Removed not_in s.nodes[id].flags {
		s.nodes[id].flags -= {.Shadowed} // the new lookup table finds the remaining duplicates again
		s.nodes[id].name = segment_intern(&s.segments, old.items[s.nodes[id].name].text)
	}
	segments_destroy(&old, s.allocator)
	delete(s.child_table, s.allocator)
	s.child_table = nil
	s.lookup_budget = -1

	// Removed nodes at the end.
	n := len(s.nodes)
	for n > 1 && (.Removed in s.nodes[n - 1].flags) do n -= 1
	dirs := len(s.dirs)
	for dirs > 1 && int(s.dirs[dirs - 1].node) >= n do dirs -= 1
	truncate(&s.nodes, n)
	truncate(&s.dirs, dirs)

	pool := make([dynamic]i32, 0, n + 64, s.allocator)
	for dir in 0 ..< dirs {
		children := children_of(s, i32(dir))
		if .Removed in s.nodes[s.dirs[dir].node].flags do children = {}
		s.dirs[dir].child_base = i32(len(pool))
		s.dirs[dir].child_count = i32(len(children))
		s.dirs[dir].child_cap = i32(len(children))
		s.dirs[dir].chunk = -1
		append(&pool, ..children)
	}
	delete(s.pool)
	s.pool = pool
	walk_postorder(s, ROOT_ID, proc(s: ^Path_Store, id: Node_Id) {}, proc(s: ^Path_Store, id: Node_Id) {
		if is_dir(s, id) do rebuild_aggregates(s, s.nodes[id].dir)
		recompute_node_counts(s, id)
	})
	for load in loads do base.js_map_set(&s.load_info, load.id, load.info)
}

// Rebuilds the tables from the listing, then restores expansion and load states by path.
@(private = "file")
aggressive_cleanup :: proc(s: ^Path_Store) {
	loads := take_load_infos(s)
	defer delete(loads)
	arena: runtime.Arena
	arena.backing_allocator = s.allocator
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	load_paths := make([]string, len(loads), scratch)
	for load, i in loads do load_paths[i] = node_path(s, load.id, scratch)
	Override :: struct {
		path:     string,
		expanded: bool,
	}
	overrides := make([dynamic]Override, scratch)
	for id in 1 ..< len(s.nodes) do if s.nodes[id].flags & {.Removed, .Dir, .Override} == {.Dir, .Override} {
		append(&overrides, Override{node_path(s, Node_Id(id), scratch), has_flag(s, Node_Id(id), .Expanded)})
	}
	listing := path_store_list(s, "", s.allocator)
	defer path_list_destroy(listing, s.allocator)

	tables_destroy(s)
	err := ingest(s, listing.paths, false)
	assert(err == nil, "a store cannot list a path twice")
	for override in overrides {
		if id := lookup_path(s, override.path); id != NO_NODE do set_expanded(s, id, override.expanded)
	}
	init_counts(s)
	for load, i in loads {
		id := lookup_path(s, load_paths[i])
		if id != NO_NODE && is_dir(s, id) do base.js_map_set(&s.load_info, id, load.info)
		else do delete(load.info.error_message, s.allocator)
	}
}
