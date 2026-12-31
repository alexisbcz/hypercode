// Ported from pierrecomputer/pierre/packages/path-store-wat/lib/store.ts (Apache-2.0)
package path_store

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"

// The message is allocated: base.error_destroy.
@(private)
error :: proc(format: string, args: ..any) -> Error {return base.error_format(.Error, format, ..args)}

// Owned by the caller: path_store_destroy. nil on error.
path_store_create :: proc(options := Create_Options{}, allocator := context.allocator) -> (^Path_Store, Error) {
	s := store_new(options, allocator)
	err: Error
	if options.prepared_input != nil {
		err = ingest(s, options.prepared_input.paths, false)
	} else if options.presorted {
		err = ingest(s, options.paths, true)
	} else {
		sorted := prepare_paths(options.paths, options, allocator)
		defer delete(sorted, allocator)
		err = ingest(s, sorted, false)
	}
	if err != nil {
		path_store_destroy(s)
		return nil, err
	}
	resolve_expanded_paths(s, options.initial_expanded_paths)
	init_counts(s)
	return s, nil
}

// Everything except the tables.
@(private)
store_new :: proc(options: Create_Options, allocator: runtime.Allocator) -> ^Path_Store {
	assert(options.initial_expansion >= 0, "initial_expansion must be a non-negative depth")
	s := new(Path_Store, allocator)
	s.allocator = allocator
	s.flatten = options.flatten_empty_directories.? or_else true
	s.sort = options.sort
	s.default_expansion = i32(min(options.initial_expansion, int(max(i32))))
	s.root_order = make([]string, len(options.root_order), allocator)
	for name, i in options.root_order do s.root_order[i] = strings.clone(name, allocator)
	base.js_map_init(&s.load_info, allocator)
	s.event_arena.backing_allocator = allocator
	s.pending.allocator = allocator
	s.transactions.allocator = allocator
	s.records.allocator = allocator
	s.frames.allocator = allocator
	s.ids.allocator = allocator
	return s
}

path_store_destroy :: proc(s: ^Path_Store) {
	if s == nil do return
	allocator := s.allocator
	tables_destroy(s)
	load_info_clear(s)
	base.js_map_destroy(&s.load_info)
	for &emitter in s.on_event do base.emitter_destroy(&emitter)
	base.emitter_destroy(&s.on_any_event)
	runtime.arena_destroy(&s.event_arena)
	for name in s.root_order do delete(name, allocator)
	delete(s.root_order, allocator)
	delete(s.pending)
	delete(s.transactions)
	delete(s.records)
	delete(s.frames)
	delete(s.ids)
	free(s, allocator)
}

@(private)
require_directory :: proc(s: ^Path_Store, path: string) -> (Node_Id, Error) {
	id := lookup_path(s, path)
	if id == NO_NODE do return id, error("Path does not exist: \"%s\"", path)
	if !is_dir(s, id) do return id, error("Path is not a directory: \"%s\"", path)
	return id, nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Reads

// Path of the last directory of the row that starts at `path`. Works for hidden directories too. Allocated.
path_store_get_flattened_terminal_path :: proc(s: ^Path_Store, path: string, allocator := context.allocator) -> (string, Error) {
	id, err := require_directory(s, path)
	if err != nil do return "", err
	return node_path(s, flatten_terminal(s, id), allocator), nil
}

// Paths of the direct children in tree order; "" is the root.
path_store_list_children :: proc(s: ^Path_Store, path := "", allocator := context.allocator) -> (Path_List, Error) {
	id, err := require_directory(s, path)
	if err != nil do return {}, err
	children := children_of(s, s.nodes[id].dir)
	w := path_writer_init(len(children), allocator)
	for child in children do path_writer_add(&w, s, child)
	return path_writer_finish(&w), nil
}

// All files and explicit empty directories under `path`, in tree order; empty when the path is unknown.
path_store_list :: proc(s: ^Path_Store, path := "", allocator := context.allocator) -> Path_List {
	id := lookup_path(s, path)
	w := path_writer_init(int(s.nodes[max(id, 0)].subtree) if id != NO_NODE else 0, allocator)
	if id != NO_NODE do write_listing(s, id, &w)
	return path_writer_finish(&w)
}

path_store_get_node_count :: proc(s: ^Path_Store) -> int {return s.active_count}

// Number of paths in path_store_list.
path_store_get_path_count :: proc(s: ^Path_Store) -> int {
	count := s.active_count
	for i in 1 ..< len(s.dirs) {
		flags := s.nodes[s.dirs[i].node].flags
		if .Removed not_in flags && (s.dirs[i].child_count != 0 || .Explicit not_in flags) do count -= 1
	}
	return count
}

// Includes open directories inside closed ones.
path_store_get_expanded_directory_paths :: proc(s: ^Path_Store, allocator := context.allocator) -> Path_List {
	w := path_writer_init(0, allocator)
	for i in 1 ..< len(s.dirs) {
		id := s.dirs[i].node
		if !has_flag(s, id, .Removed) && is_expanded(s, id) do path_writer_add(&w, s, id)
	}
	return path_writer_finish(&w)
}

path_store_get_visible_count :: proc(s: ^Path_Store) -> int {return int(s.nodes[ROOT_ID].visible)}

// The path in the result is canonical (a directory ends in '/') and allocated.
path_store_get_path_info :: proc(s: ^Path_Store, path: string, allocator := context.allocator) -> (info: Path_Info, ok: bool) {
	id := lookup_path(s, path)
	if id == NO_NODE do return
	return {int(s.nodes[id].depth), .Directory if is_dir(s, id) else .File, node_path(s, id, allocator)}, true
}

path_store_is_expanded :: proc(s: ^Path_Store, path: string) -> (bool, Error) {
	id, err := require_directory(s, path)
	if err != nil do return false, err
	return is_expanded(s, id), nil
}

// `include_flattened` also finds a directory that shares its row with the directories inside it.
path_store_get_visible_index :: proc(s: ^Path_Store, path: string, include_flattened := false) -> (index: int, ok: bool) {
	id := lookup_path(s, path)
	if id == NO_NODE || id == ROOT_ID do return
	index = visible_index_of(s, flatten_terminal(s, id) if include_flattened else id)
	return index, index >= 0
}

// Paths of s.records. A row reuses the path of its parent row.
@(private = "file")
row_paths :: proc(s: ^Path_Store, allocator: runtime.Allocator) -> (list: Path_List) {
	rows := s.records[:]
	ends := make([]int, len(rows) + 1, s.allocator)
	defer delete(ends, s.allocator)
	above :: proc(s: ^Path_Store, row: Row_Record) -> Node_Id {
		return ROOT_ID if row.parent_row < 0 else s.nodes[row.head].parent
	}
	for row, i in rows {
		n := path_length(s, row.terminal, above(s, row))
		if row.parent_row >= 0 do n += ends[row.parent_row + 1] - ends[row.parent_row]
		ends[i + 1] = ends[i] + n
	}
	list.text = make([]u8, ends[len(rows)], allocator)
	list.paths = make([]string, len(rows), allocator)
	for row, i in rows {
		buf := list.text[ends[i]:ends[i + 1]]
		list.paths[i] = string(buf)
		if row.parent_row >= 0 {
			parent := list.paths[row.parent_row]
			copy(buf, parent)
			buf = buf[len(parent):]
		}
		write_path(s, row.terminal, buf, above(s, row))
	}
	return
}

@(private = "file")
load_state_of :: proc(s: ^Path_Store, id: Node_Id) -> Directory_Load_State {
	info := base.js_map_get(&s.load_info, id)
	return info.state
}

// A flattened row shows the most important state of its directories: loading, then error, then unloaded.
@(private = "file")
row_load_state :: proc(s: ^Path_Store, row: Row_Record) -> Directory_Load_State {
	if base.js_map_len(&s.load_info) == 0 || !is_dir(s, row.terminal) do return .Loaded
	states: bit_set[Directory_Load_State]
	for id := row.head; id != NO_NODE; id = flattened_child(s, id) do states += {load_state_of(s, id)}
	return .Loading if .Loading in states else .Error if .Error in states else .Unloaded if .Unloaded in states else .Loaded
}

// Turns s.records into rows.
@(private = "file")
materialize_rows :: proc(s: ^Path_Store, allocator: runtime.Allocator) -> (out: Visible_Rows) {
	list := row_paths(s, allocator)
	defer delete(list.paths, allocator)
	out.text = list.text
	segment_count := 0
	for row in s.records do if row.head != row.terminal {
		segment_count += int(s.nodes[row.terminal].depth - s.nodes[row.head].depth) + 1
	}
	out.segments = make([]Flattened_Segment, segment_count, allocator)
	out.rows = make([]Visible_Row, len(s.records), allocator)
	segments := out.segments
	for record, i in s.records {
		id := record.terminal
		path := list.paths[i]
		dir := is_dir(s, id)
		name_end := len(path) - int(dir)
		row := Visible_Row {
			depth        = int(record.depth),
			has_children = dir && child_count_of(s, id) > 0,
			id           = id,
			is_expanded  = is_expanded(s, id),
			is_flattened = record.head != id,
			kind         = .Directory if dir else .File,
			load_state   = row_load_state(s, record),
			name         = path[name_end - len(name_of(s, id)):name_end],
			path         = path,
		}
		row.is_loading = row.load_state == .Loading
		if row.is_flattened {
			at := len(path) - path_length(s, id, s.nodes[record.head].parent)
			n := 0
			for node := record.head; node != NO_NODE; node = flattened_child(s, node) {
				end := at + len(name_of(s, node))
				segments[n] = {node == id, path[at:end], node, path[:end + 1]}
				at = end + 1
				n += 1
			}
			row.flattened_segments = segments[:n]
			segments = segments[n:]
		}
		out.rows[i] = row
	}
	return
}

// The rows start ..= end; both are clamped to the visible rows. Empty when end < start.
path_store_get_visible_slice :: proc(s: ^Path_Store, start, end: int, allocator := context.allocator) -> Visible_Rows {
	total := path_store_get_visible_count(s)
	if total <= 0 || end < start do return {}
	first := clamp(start, 0, total - 1)
	collect_rows(s, first, max(first, min(end, total - 1)) - first + 1)
	return materialize_rows(s, allocator)
}

visible_rows_destroy :: proc(rows: Visible_Rows, allocator := context.allocator) {
	delete(rows.rows, allocator)
	delete(rows.segments, allocator)
	delete(rows.text, allocator)
}

// A visible row with its ancestor rows (for sticky headers and accessibility).
path_store_get_visible_row_context :: proc(s: ^Path_Store, index: int, allocator := context.allocator) -> (out: Visible_Row_Context, ok: bool) {
	total := path_store_get_visible_count(s)
	if index < 0 || index >= total do return
	collect_row_context(s, index)
	out.rows = materialize_rows(s, allocator)
	last := len(s.records) - 1
	out.ancestor_paths = make([]string, last, allocator)
	out.ancestor_rows = make([]Visible_Ancestor_Row, last, allocator)
	for record, i in s.records {
		subtree_end := min(total - 1, int(record.index + max(1, s.nodes[record.terminal].visible)) - 1)
		if i == last {
			out.index = int(record.index)
			out.pos_in_set = int(record.pos)
			out.set_size = int(record.set_size)
			out.row = out.rows.rows[i]
			out.subtree_end_index = subtree_end
			break
		}
		out.ancestor_paths[i] = out.rows.rows[i].path
		out.ancestor_rows[i] = {
			out.ancestor_paths[:i], int(record.index), int(record.pos), out.rows.rows[i], int(record.set_size), subtree_end,
		}
	}
	return out, true
}

visible_row_context_destroy :: proc(c: Visible_Row_Context, allocator := context.allocator) {
	delete(c.ancestor_paths, allocator)
	delete(c.ancestor_rows, allocator)
	visible_rows_destroy(c.rows, allocator)
}

// The first `max_rows` visible rows as parallel arrays.
path_store_get_visible_tree_projection_data :: proc(s: ^Path_Store, max_rows := max(int), allocator := context.allocator) -> (p: Tree_Projection) {
	collect_rows(s, 0, max_rows)
	p.allocator = allocator
	p.list = row_paths(s, allocator)
	p.parent_row_index = make([]i32, len(s.records), allocator)
	p.pos_in_set = make([]i32, len(s.records), allocator)
	p.set_size = make([]i32, len(s.records), allocator)
	for row, i in s.records {
		p.parent_row_index[i] = row.parent_row
		p.pos_in_set[i] = row.pos
		p.set_size[i] = row.set_size
	}
	return
}

// -1 for rows at the top level and for an index out of range.
tree_projection_get_parent_index :: proc(p: ^Tree_Projection, index: int) -> int {
	if index < 0 || index >= len(p.parent_row_index) do return -1
	return int(p.parent_row_index[index])
}

// The first call builds a map of all paths.
tree_projection_index_of :: proc(p: ^Tree_Projection, path: string) -> (index: int, ok: bool) {
	if p.index_by_path == nil {
		p.index_by_path = make(map[string]i32, len(p.list.paths), p.allocator)
		for row_path, i in p.list.paths do p.index_by_path[row_path] = i32(i)
	}
	row := p.index_by_path[path] or_return
	return int(row), true
}

tree_projection_destroy :: proc(p: ^Tree_Projection) {
	delete(p.index_by_path)
	path_list_destroy(p.list, p.allocator)
	delete(p.parent_row_index, p.allocator)
	delete(p.pos_in_set, p.allocator)
	delete(p.set_size, p.allocator)
	p^ = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// Expansion

path_store_expand :: proc(s: ^Path_Store, path: string) -> Error {return set_expansion(s, path, true)}

path_store_collapse :: proc(s: ^Path_Store, path: string) -> Error {return set_expansion(s, path, false)}

@(private = "file")
set_expansion :: proc(s: ^Path_Store, path: string, expanded: bool) -> Error {
	previous := path_store_get_visible_count(s)
	id, err := require_directory(s, path)
	if err != nil do return err
	if is_expanded(s, id) == expanded do return nil
	set_expanded(s, id, expanded)
	recompute_upward(s, id)
	a := events_begin(s)
	defer events_end(s)
	record_event(s, Event {
			operation = .Expand if expanded else .Collapse,
			affected_ancestor_ids = ancestor_ids(s, id, a),
			affected_node_ids = one_id(id, a),
			path = event_text(path, a),
			projection_changed = true,
		}, previous)
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Mutations

// Adds a file, or an explicit directory when the path ends in '/'. Missing parents are created.
path_store_add :: proc(s: ^Path_Store, path: string) -> Error {
	return apply_operation(s, {type = .Add, path = path})
}

path_store_remove :: proc(s: ^Path_Store, path: string, recursive := false) -> Error {
	return apply_operation(s, {type = .Remove, path = path, recursive = recursive})
}

// When `to` is an existing directory the source moves into it under its own name.
path_store_move :: proc(s: ^Path_Store, from, to: string, collision := Collision_Strategy.Error) -> Error {
	return apply_operation(s, {type = .Move, from = from, to = to, collision = collision})
}

// Runs all operations and emits one Batch event. After an error the earlier operations stay applied, without an event.
path_store_batch_operations :: proc(s: ^Path_Store, operations: []Operation) -> Error {
	previous := path_store_get_visible_count(s)
	transaction_begin(s)
	err := for_each_mutation(s, operations, nil)
	transaction_end(s, err == nil, previous)
	return err
}

// The same for all changes that `run` makes.
path_store_batch_call :: proc(s: ^Path_Store, data: rawptr, run: proc(data: rawptr, s: ^Path_Store) -> Error) -> Error {
	previous := path_store_get_visible_count(s)
	transaction_begin(s)
	err := run(data, s)
	transaction_end(s, err == nil, previous)
	return err
}

path_store_batch :: proc {
	path_store_batch_operations,
	path_store_batch_call,
}

// Runs the operations. Events go to `child_events`, or are recorded when that is nil.
//
// During a run of adds, wide directories append in input order and are sorted once at the end: only single-child flattening
// depends on the order meanwhile, and it is not affected. A custom sort needs the live order.
@(private)
for_each_mutation :: proc(s: ^Path_Store, operations: []Operation, child_events: ^[dynamic]Event) -> (err: Error) {
	collect := len(operations) > 1 && s.sort.call == nil
	defer if collect {
		s.collect_pending = false
		flush_child_order(s)
	}
	for op in operations {
		if collect {
			if op.type != .Add do flush_child_order(s)
			s.collect_pending = op.type == .Add
		}
		apply_operation(s, op, child_events) or_return
	}
	return nil
}

@(private = "file")
apply_operation :: proc(s: ^Path_Store, op: Operation, child_events: ^[dynamic]Event = nil) -> Error {
	previous := path_store_get_visible_count(s)
	a := events_begin(s)
	defer events_end(s)
	event: Event
	changed := true
	s.revision += 1
	switch op.type {
	case .Add: event = add_path(s, op.path, a) or_return
	case .Remove: event = remove_path(s, op.path, op.recursive, a) or_return
	case .Move: event, changed = move_path(s, op.from, op.to, op.collision, a) or_return
	}
	if !changed do return nil
	if child_events == nil {
		record_event(s, event, previous)
		return nil
	}
	event.visible_count_delta = path_store_get_visible_count(s) - previous
	append(child_events, event)
	return nil
}

@(private = "file")
add_path :: proc(s: ^Path_Store, path: string, a: runtime.Allocator) -> (event: Event, err: Error) {
	// Keep the slash, so that "/file" has one empty parent and "file" has none.
	split := strings.last_index_byte(path, '/') + 1
	directory, name := path[:split], path[split:]
	is_directory := len(path) > 0 && len(name) == 0
	before := projection_signature(s, deepest_existing_dir(s, directory))
	id, collision := ensure_dir_chain(s, directory)
	if collision != NO_NODE {
		return {}, error("Cannot create a directory that collides with an existing file: \"%s\"", name_of(s, collision))
	}
	added := id
	if is_directory {
		if has_flag(s, id, .Explicit) do return {}, error("Path already exists: \"%s\"", path)
		s.nodes[id].flags += {.Explicit}
		if len(s.ids) == 0 do append(&s.ids, id)
	} else {
		added = create_file(s, id, name)
		if added == NO_NODE do return {}, error("Path already exists: \"%s\"", path)
	}
	event = {
		operation         = .Add,
		affected_node_ids = slice.clone(s.ids[:], a),
		canonical_changed = true,
		path              = event_text(path, a),
	}
	recompute_upward(s, id)
	event.affected_ancestor_ids = ancestor_ids(s, added, a)
	event.projection_changed = did_projection_change(before, projection_signature(s, id))
	return
}

@(private = "file")
remove_path :: proc(s: ^Path_Store, path: string, recursive: bool, a: runtime.Allocator) -> (event: Event, err: Error) {
	id := lookup_path(s, path)
	if id == NO_NODE do return {}, error("Path does not exist: \"%s\"", path)
	if id == ROOT_ID do return {}, error("The root node cannot be removed")
	if is_dir(s, id) && child_count_of(s, id) > 0 && !recursive {
		return {}, error("Cannot remove a non-empty directory without recursive: \"%s\"", path)
	}
	parent := s.nodes[id].parent
	before := projection_signature(s, parent)
	event = {operation = .Remove, canonical_changed = true, path = event_text(path, a), recursive = recursive}
	remove_node(s, id)
	event.affected_node_ids = slice.clone(s.ids[:], a)
	forget_removed_nodes(s)
	event.affected_ancestor_ids = ancestor_ids(s, parent, a)
	event.projection_changed = did_projection_change(before, projection_signature(s, parent))
	return
}

@(private = "file")
forget_removed_nodes :: proc(s: ^Path_Store) {
	if base.js_map_len(&s.load_info) == 0 do return
	for id in s.ids do if info, ok := base.js_map_delete(&s.load_info, id); ok do delete(info.error_message, s.allocator)
}

// `changed` is false when the move has no effect or a collision is skipped.
@(private = "file")
move_path :: proc(s: ^Path_Store, from, to: string, collision: Collision_Strategy, a: runtime.Allocator) -> (event: Event, changed: bool, err: Error) {
	source := lookup_path(s, from)
	if source == NO_NODE do return {}, false, error("Source path does not exist: \"%s\"", from)
	if source == ROOT_ID do return {}, false, error("The root node cannot be moved")

	target_name: string
	target_parent: Node_Id
	collision_id := lookup_path(s, to)
	if collision_id != NO_NODE && is_dir(s, collision_id) {
		target_parent = collision_id
		target_name = name_of(s, source)
		collision_id = NO_NODE
	} else {
		// `to` is an existing file or a new name.
		bare := strings.trim_suffix(to, "/")
		split := strings.last_index_byte(bare, '/') + 1
		target_name = bare[split:]
		target_parent = s.nodes[collision_id].parent if collision_id != NO_NODE else lookup_path(s, bare[:split])
		if target_parent == NO_NODE do return {}, false, error("Destination parent does not exist: \"%s\"", to)
	}
	source_parent := s.nodes[source].parent
	source_before := projection_signature(s, source_parent)
	target_before := projection_signature(s, target_parent)
	target_segment := segment_intern(&s.segments, target_name)
	if target_parent == source_parent && s.nodes[source].name == target_segment do return
	source_is_dir := is_dir(s, source)
	if source_is_dir && is_ancestor(s, source, target_parent) {
		return {}, false, error("Cannot move a directory into one of its descendants")
	}

	if collision_id == NO_NODE do collision_id = find_child(s, target_parent, target_segment)
	if collision_id != NO_NODE && collision_id != source {
		switch collision {
		case .Skip: return
		case .Error:
			path := node_path(s, collision_id)
			defer delete(path)
			return {}, false, error("Destination already exists: \"%s\"", path)
		case .Replace:
			if is_dir(s, collision_id) != source_is_dir {
				return {}, false, error("replace collision requires the same source and destination kinds")
			}
			if source_is_dir && child_count_of(s, collision_id) > 0 {
				return {}, false, error("replace collision does not support non-empty directories")
			}
			remove_node(s, collision_id)
			forget_removed_nodes(s)
		}
	}

	event = {operation = .Move, canonical_changed = true, from = event_text(from, a)}
	event.affected_node_ids = one_id(source, a)
	move_node(s, source, target_parent, target_segment)
	ancestors: base.Js_Set(Node_Id)
	base.js_set_init(&ancestors, a)
	for id in ancestor_ids(s, source_parent, a) do base.js_set_add(&ancestors, id)
	for id in ancestor_ids(s, target_parent, a) do base.js_set_add(&ancestors, id)
	event.affected_ancestor_ids = base.js_set_items(&ancestors, a)
	event.projection_changed =
		did_projection_change(source_before, projection_signature(s, source_parent)) ||
		did_projection_change(target_before, projection_signature(s, target_parent))
	event.to = node_path(s, source, a)
	return event, true, nil
}
