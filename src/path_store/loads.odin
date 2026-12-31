// Ported from pierrecomputer/pierre/packages/path-store-wat/lib/store.ts and path-store/src/child-page.ts (Apache-2.0)
//
// Loading directories on demand: mark_directory_unloaded, begin_child_load, apply_child_patch (any number of pages), then
// complete_child_load or fail_child_load. A load attempt that is no longer active has no effect.
package path_store

import "base:runtime"
import "core:strings"
import "hc:base"

@(private)
load_info_clear :: proc(s: ^Path_Store) {
	cursor: base.Js_Map_Cursor
	for _, info in base.js_map_next(&s.load_info, &cursor) do delete(info.error_message, s.allocator)
	base.js_map_clear(&s.load_info)
}

// Borrowed until the next change of load_info.
@(private = "file")
load_info_of :: proc(s: ^Path_Store, id: Node_Id) -> ^Load_Info {
	if !base.js_map_has(&s.load_info, id) do base.js_map_set(&s.load_info, id, Load_Info{next_attempt_id = 1})
	return base.js_map_get_ptr(&s.load_info, id)
}

@(private = "file")
load_info_set :: proc(s: ^Path_Store, info: ^Load_Info, state: Directory_Load_State, attempt: int, message := "") {
	delete(info.error_message, s.allocator)
	info.error_message = strings.clone(message, s.allocator)
	info.active_attempt_id = attempt
	info.state = state
}

@(private = "file")
directory_event :: proc(s: ^Path_Store, type: Event_Type, id: Node_Id, a: runtime.Allocator) -> Event {
	return {
		operation = type,
		affected_ancestor_ids = ancestor_ids(s, id, a),
		affected_node_ids = one_id(id, a),
		projection_changed = is_projection_visible(s, id),
	}
}

@(private = "file")
is_projection_visible :: proc(s: ^Path_Store, id: Node_Id) -> bool {
	for current := id; current != ROOT_ID; {
		parent := s.nodes[current].parent
		if parent != ROOT_ID && !is_expanded(s, parent) && flattened_child(s, parent) != current do return false
		current = parent
	}
	return true
}

// Directories marked as unloaded, in the order in which they first got a load state.
path_store_get_unloaded_directories :: proc(s: ^Path_Store, allocator := context.allocator) -> Path_List {
	w := path_writer_init(0, allocator)
	cursor: base.Js_Map_Cursor
	for id, info in base.js_map_next(&s.load_info, &cursor) do if info.state == .Unloaded do path_writer_add(&w, s, id)
	return path_writer_finish(&w)
}

path_store_get_directory_load_state :: proc(s: ^Path_Store, path: string) -> (Directory_Load_State, Error) {
	id, err := require_directory(s, path)
	if err != nil do return .Loaded, err
	info := base.js_map_get(&s.load_info, id)
	return info.state, nil
}

// Message of the last failed load, "" otherwise. Borrowed until the next change of the directory's load state.
path_store_get_directory_load_error :: proc(s: ^Path_Store, path: string) -> string {
	info := base.js_map_get(&s.load_info, lookup_path(s, path, true))
	return info.error_message
}

path_store_mark_directory_unloaded :: proc(s: ^Path_Store, path: string) -> Error {
	id, err := require_directory(s, path)
	if err != nil do return err
	if child_count_of(s, id) > 0 {
		return error("Cannot mark a directory with known children as unloaded: \"%s\"", path)
	}
	load_info_set(s, load_info_of(s, id), .Unloaded, 0)
	a := events_begin(s)
	defer events_end(s)
	event := directory_event(s, .Mark_Directory_Unloaded, id, a)
	event.path = event_text(path, a)
	record_event(s, event, path_store_get_visible_count(s))
	return nil
}

// A directory that is loading already returns its active attempt with reused = true.
path_store_begin_child_load :: proc(s: ^Path_Store, path: string) -> (attempt: Load_Attempt, err: Error) {
	id := require_directory(s, path) or_return
	info := load_info_of(s, id)
	if info.state == .Loading && info.active_attempt_id != 0 {
		attempt = {info.active_attempt_id, id, true}
	} else {
		attempt = {info.next_attempt_id, id, false}
		info.next_attempt_id += 1
		load_info_set(s, info, .Loading, attempt.attempt_id)
	}
	a := events_begin(s)
	defer events_end(s)
	event := directory_event(s, .Begin_Child_Load, id, a)
	event.path = event_text(path, a)
	event.attempt_id = attempt.attempt_id
	event.reused = attempt.reused
	record_event(s, event, path_store_get_visible_count(s))
	return
}

// Applies one page of children. All operations must stay inside the directory. The patch is checked first, so an error
// leaves the store unchanged. `applied` is false for a stale attempt.
path_store_apply_child_patch :: proc(s: ^Path_Store, attempt: Load_Attempt, patch: Child_Patch) -> (applied: bool, err: Error) {
	id := attempt.node_id
	if !is_live(s, id) || !is_dir(s, id) do return
	info, known := base.js_map_get(&s.load_info, id)
	if !known || info.state != .Loading || info.active_attempt_id != attempt.attempt_id do return

	a := events_begin(s)
	defer events_end(s)
	directory := node_path(s, id, a)
	simple := validate_child_page(s, directory, patch.operations) or_return
	if !simple {
		// Replay on a copy of the subtree.
		listing := path_store_list(s, directory, s.allocator)
		defer path_list_destroy(listing, s.allocator)
		replay := store_new({options = {sort = s.sort}}, s.allocator)
		defer path_store_destroy(replay)
		ingest(replay, listing.paths, false) or_return
		init_counts(replay)
		path_store_batch_operations(replay, patch.operations) or_return
	}

	previous := path_store_get_visible_count(s)
	child_events := make([dynamic]Event, 0, len(patch.operations), a)
	for_each_mutation(s, patch.operations, &child_events) or_return
	event := directory_event(s, .Apply_Child_Patch, id, a)
	event.path = directory
	event.attempt_id = attempt.attempt_id
	event.events = child_events[:]
	for child in child_events {
		event.projection_changed |= child.projection_changed
		event.canonical_changed |= child.canonical_changed
	}
	record_event(s, event, previous)
	return true, nil
}

// Most pages only add direct children, which can only conflict by name. Returns false when the patch needs a replay.
@(private = "file")
validate_child_page :: proc(s: ^Path_Store, directory: string, operations: []Operation) -> (simple: bool, err: Error) {
	is_inside :: proc(directory, path: string) -> bool {
		return len(path) > len(directory) && strings.has_prefix(path, directory)
	}
	// The replay copy would accept foreign paths as new roots, so check the scope of every operation first.
	for op in operations {
		switch op.type {
		case .Add, .Remove:
			if !is_inside(directory, op.path) {
				return false, error("Child patch operation must stay within %s: \"%s\"", directory, op.path)
			}
		case .Move:
			if !is_inside(directory, op.from) || !is_inside(directory, op.to) {
				return false, error("Child patch move must stay within %s: \"%s\" -> \"%s\"", directory, op.from, op.to)
			}
		}
	}
	if s.sort.call != nil do return false, nil

	Child_Kind :: enum {
		None,
		File,
		Directory,
		Implicit_Directory,
	}
	added := make(map[string]Child_Kind, len(operations), s.allocator)
	defer delete(added)
	for op in operations {
		if op.type != .Add do return false, nil
		// Look up the path without its slash, so that the slash cannot hide an existing file.
		bare := strings.trim_suffix(op.path, "/")
		is_directory := len(bare) < len(op.path)
		if len(bare) <= len(directory) || strings.index_byte(bare[len(directory):], '/') >= 0 do return false, nil
		existing := added[bare]
		if existing == .None {
			if id := lookup_path(s, bare); id != NO_NODE {
				existing = .File if !is_dir(s, id) else .Directory if has_flag(s, id, .Explicit) else .Implicit_Directory
			}
		}
		if is_directory && existing == .File {
			return false, error("Cannot create a directory that collides with an existing file: \"%s\"", bare[len(directory):])
		}
		if existing != .None && !(is_directory && existing == .Implicit_Directory) {
			return false, error("Path already exists: \"%s\"", op.path)
		}
		added[bare] = .Directory if is_directory else .File
	}
	return true, nil
}

path_store_complete_child_load :: proc(s: ^Path_Store, attempt: Load_Attempt) -> (applied: bool) {
	return finish_child_load(s, attempt, .Complete_Child_Load, nil)
}

path_store_fail_child_load :: proc(s: ^Path_Store, attempt: Load_Attempt, error_message: Maybe(string) = nil) -> (applied: bool) {
	return finish_child_load(s, attempt, .Fail_Child_Load, error_message)
}

@(private = "file")
finish_child_load :: proc(s: ^Path_Store, attempt: Load_Attempt, type: Event_Type, message: Maybe(string)) -> (applied: bool) {
	id := attempt.node_id
	if !is_live(s, id) || !is_dir(s, id) do return false
	info := base.js_map_get_ptr(&s.load_info, id)
	applied = info != nil && info.active_attempt_id != 0 && info.active_attempt_id == attempt.attempt_id
	if applied do load_info_set(s, info, .Error if type == .Fail_Child_Load else .Loaded, 0, message.? or_else "")
	a := events_begin(s)
	defer events_end(s)
	event := directory_event(s, type, id, a)
	event.path = node_path(s, id, a)
	event.attempt_id = attempt.attempt_id
	event.stale = !applied
	if text, ok := message.?; ok do event.error_message = event_text(text, a)
	record_event(s, event, path_store_get_visible_count(s))
	return
}
