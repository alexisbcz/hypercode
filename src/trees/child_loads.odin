// Ported from pierrecomputer/pierre/packages/trees/src/model/childLoads.ts (Apache-2.0)
// Loading the children of single directories, page by page.
package trees

import "base:runtime"
import "core:strings"
import "hc:base"
import "hc:path_store"

// A request for the children of one directory. Reference counted: whoever gets one from file_tree_controller_begin_child_load
// ends it with child_load_release. It becomes inert when it completes, fails, or is superseded.
Child_Load :: struct {
	loads:     ^Child_Loads,
	store:     ^path_store.Path_Store,
	path:      string,
	source:    ^base.Cancellation_Token_Source,
	attempt:   path_store.Load_Attempt,
	is_active: bool,
	refs:      int,
	allocator: runtime.Allocator,
}

// Handles belong to one live store and one attempt. A reset can reuse node and attempt ids, so the checks of the store alone
// cannot reject every late reply.
@(private)
Child_Loads :: struct {
	active:    Path_Map(^Child_Load),
	allocator: runtime.Allocator,
}

@(private)
error :: proc(format: string, args: ..any) -> Error {return base.error_format(.Error, format, ..args)}

@(private)
child_loads_init :: proc(l: ^Child_Loads, allocator: runtime.Allocator) {
	l.allocator = allocator
	path_map_init(&l.active, allocator)
}

@(private)
child_loads_destroy :: proc(l: ^Child_Loads) {
	child_loads_clear(l)
	path_map_destroy(&l.active)
}

@(private)
child_load_retain :: proc(load: ^Child_Load) -> ^Child_Load {
	load.refs += 1
	return load
}

child_load_release :: proc(load: ^Child_Load) {
	if load == nil do return
	load.refs -= 1
	if load.refs > 0 do return
	base.cancellation_token_source_destroy(load.source)
	delete(load.path, load.allocator)
	free(load, load.allocator)
}

// Cancelled when the result is no longer wanted. Borrowed from the load.
child_load_token :: proc(load: ^Child_Load) -> base.Cancellation_Token {
	return base.cancellation_token_source_token(load.source)
}

// Takes the load out of the active set; the reference of the set passes to the caller.
@(private = "file")
retire :: proc(load: ^Child_Load) {
	load.is_active = false
	path_map_delete(&load.loads.active, load.path)
}

@(private = "file")
cancel_retired :: proc(load: ^Child_Load) {
	base.cancellation_token_source_cancel(load.source)
	child_load_release(load)
}

// Adds a page of direct children. False when the load is no longer current; an error leaves the tree unchanged.
child_load_append :: proc(load: ^Child_Load, page: Child_Page) -> (applied: bool, err: Error) {
	if !load.is_active do return false, nil
	return append_page(load, page)
}

child_load_complete :: proc(load: ^Child_Load) -> bool {
	if !load.is_active do return false
	retire(load)
	defer child_load_release(load)
	return path_store.path_store_complete_child_load(load.store, load.attempt)
}

child_load_fail :: proc(load: ^Child_Load, message: Maybe(string) = nil) -> (failed: bool) {
	if !load.is_active do return false
	retire(load)
	failed = path_store.path_store_fail_child_load(load.store, load.attempt, message)
	cancel_retired(load)
	return
}

@(private = "file")
child_name :: proc(parent, path: string) -> (name: string, err: Error) {
	if strings.has_prefix(path, parent) do name = strings.trim_suffix(path[len(parent):], "/")
	if name == "" || strings.index_byte(name, '/') >= 0 do return "", error("Expected a direct child of \"%s\": \"%s\"", parent, path)
	return name, nil
}

// A single remaining branch can flatten into a closed parent's row. The last directory of the chain then controls whether
// descendants are visible.
@(private = "file")
preserve_collapse :: proc(store: ^path_store.Path_Store, parent, child: string) -> Error {
	if !is_directory_path(child) do return nil
	if path_store.path_store_is_expanded(store, parent) or_return do return nil
	terminal := path_store.path_store_get_flattened_terminal_path(store, parent, context.temp_allocator) or_return
	if terminal != parent && (path_store.path_store_is_expanded(store, terminal) or_return) {
		return path_store.path_store_collapse(store, terminal)
	}
	return nil
}

// Checks the page before writing. The store checks names and conflicts of the entire patch.
@(private = "file")
append_page :: proc(load: ^Child_Load, page: Child_Page) -> (applied: bool, err: Error) {
	Append :: struct {
		load:       ^Child_Load,
		page:       Child_Page,
		operations: []Batch_Operation,
		applied:    bool,
	}
	unloaded: base.Js_Set(string)
	base.js_set_init(&unloaded, context.temp_allocator)
	for path in page.unloaded_directories do base.js_set_add(&unloaded, path)
	operations := make([]Batch_Operation, len(page.paths), context.temp_allocator)
	for path, i in page.paths {
		child_name(load.path, path) or_return
		if is_directory_path(path) {
			if _, exists := path_store.path_store_get_path_info(load.store, path, context.temp_allocator); exists {
				return false, error("Child directory already exists: \"%s\"", path)
			}
			base.js_set_delete(&unloaded, path)
		}
		operations[i] = {type = .Add, path = path}
	}
	if base.js_set_len(&unloaded) > 0 do return false, base.error_create("Unloaded directories must be directory entries in this page")
	if len(operations) == 0 do return true, nil

	run := Append{load, page, operations, false}
	child_load_retain(load) // subscribers may retire it
	defer child_load_release(load)
	path_store.path_store_batch(load.store, &run, proc(data: rawptr, store: ^path_store.Path_Store) -> Error {
		r := cast(^Append)data
		r.applied = path_store.path_store_apply_child_patch(store, r.load.attempt, {operations = r.operations}) or_return
		if !r.applied do return nil
		for path in r.page.unloaded_directories do path_store.path_store_mark_directory_unloaded(store, path) or_return
		if len(r.page.paths) == 1 do preserve_collapse(store, r.load.path, r.page.paths[0]) or_return
		return nil
	}) or_return
	return run.applied, nil
}

// Unwraps the private batches that register a load or publish a page. Subscribers see only the ordered edits of that page.
@(private)
unwrap_load_batch :: proc(event: ^path_store.Event) -> path_store.Event {
	if event.operation == .Batch && len(event.events) > 0 {
		#partial switch event.events[0].operation {
		case .Begin_Child_Load: return event.events[0]
		case .Apply_Child_Patch:
			out := event^
			out.events = event.events[0].events
			return out
		}
	}
	return event^
}

// A complete listing replaces only direct siblings. It is checked before anything is removed; matching subtrees and their
// requests stay. `parent` is a canonical directory or "" for the root.
@(private)
child_loads_replace :: proc(l: ^Child_Loads, store: ^path_store.Path_Store, parent: string, listing: Child_Page) -> Error {
	Replace :: struct {
		loads:           ^Child_Loads,
		parent:          string,
		listing:         Child_Page,
		edits:           []Batch_Operation,
		new_unloaded:    []string,
		finish:          bool,
		retired:         ^Child_Load,
	}
	next: base.Js_Map(string, string) // path by name
	base.js_map_init(&next, context.temp_allocator)
	for path in listing.paths {
		name := child_name(parent, path) or_return
		if !base.js_map_set(&next, name, path) do return error("Duplicate child: \"%s\"", path)
	}
	for path in listing.unloaded_directories {
		name := child_name(parent, path) or_return
		if !is_directory_path(path) || base.js_map_get(&next, name) != path {
			return base.error_create("Unloaded directories must be directory entries in this listing")
		}
	}
	edits := make([dynamic]Batch_Operation, context.temp_allocator)
	current := path_store.path_store_list_children(store, parent, context.temp_allocator) or_return
	for path in current.paths {
		name := child_name(parent, path) or_return
		if base.js_map_get(&next, name) == path do base.js_map_delete(&next, name)
		else do append(&edits, Batch_Operation{type = .Remove, path = path, recursive = true})
	}
	unloaded := make([dynamic]string, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for _, path in base.js_map_next(&next, &cursor) {
		append(&edits, Batch_Operation{type = .Add, path = path})
		for hint in listing.unloaded_directories do if hint == path {
			append(&unloaded, path)
			break
		}
	}
	finish := parent != "" && (path_store.path_store_get_directory_load_state(store, parent) or_return) != .Loaded
	if !finish && len(edits) == 0 do return nil

	// The old attempt of the parent ends before subscribers are told, its token is cancelled afterwards, so that transport
	// callbacks see the completed listing.
	run := Replace{l, parent, listing, edits[:], unloaded[:], finish, nil}
	err := path_store.path_store_batch(store, &run, proc(data: rawptr, s: ^path_store.Path_Store) -> Error {
		r := cast(^Replace)data
		if len(r.edits) > 0 {
			path_store.path_store_batch(s, r.edits) or_return
			if r.parent != "" && len(r.listing.paths) == 1 do preserve_collapse(s, r.parent, r.listing.paths[0]) or_return
		}
		for path in r.new_unloaded do path_store.path_store_mark_directory_unloaded(s, path) or_return
		if r.finish {
			attempt := path_store.path_store_begin_child_load(s, r.parent) or_return
			path_store.path_store_complete_child_load(s, attempt)
			if load, ok := path_map_get(&r.loads.active, r.parent); ok {
				retire(load)
				r.retired = load
			}
		}
		return nil
	})
	if run.retired != nil do cancel_retired(run.retired)
	return err
}

// Returns a reference. A directory that is already loading returns its current load.
@(private)
child_loads_begin :: proc(l: ^Child_Loads, store: ^path_store.Path_Store, path: string) -> (load: ^Child_Load, err: Error) {
	if current, ok := path_map_get(&l.active, path); ok do return child_load_retain(current), nil
	load = new(Child_Load, l.allocator)
	load^ = {
		loads     = l,
		store     = store,
		path      = strings.clone(path, l.allocator),
		source    = base.cancellation_token_source_create(),
		refs      = 2, // the caller and, once active, the set
		allocator = l.allocator,
	}
	err = path_store.path_store_batch(store, load, proc(data: rawptr, s: ^path_store.Path_Store) -> Error {
		self := cast(^Child_Load)data
		self.attempt = path_store.path_store_begin_child_load(s, self.path) or_return
		self.is_active = true
		path_map_set(&self.loads.active, self.path, self)
		return nil
	})
	if err != nil {
		child_load_release(load)
		child_load_release(load)
		return nil, err
	}
	return
}

// Cancels every load, e.g. because the store is replaced.
@(private)
child_loads_clear :: proc(l: ^Child_Loads) {
	pending := make([dynamic]^Child_Load, 0, path_map_len(&l.active), context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for _, entry in base.js_map_next(&l.active.m, &cursor) {
		entry.value.is_active = false
		append(&pending, entry.value)
	}
	path_map_clear(&l.active)
	for load in pending do cancel_retired(load)
}

// A moved directory keeps its identity in the store. The request for its old address ends and leaves the children that have
// arrived, so that it can be tried again.
@(private)
child_loads_invalidate :: proc(l: ^Child_Loads, store: ^path_store.Path_Store, event: ^path_store.Event) {
	if path_map_len(&l.active) == 0 do return
	if event.operation == .Mark_Directory_Unloaded {
		if load, ok := path_map_get(&l.active, event.path); ok {
			retire(load)
			cancel_retired(load)
		}
		return
	}
	if !has_remove_or_move(event) do return

	for path in path_map_keys(&l.active) {
		load, ok := path_map_get(&l.active, path)
		if !ok do continue
		next, survives := remap_path_through_mutation(path, event)
		if survives && next == path {
			info, known := path_store.path_store_get_path_info(store, path, context.temp_allocator)
			if known && info.kind == .Directory {
				state, err := path_store.path_store_get_directory_load_state(store, path)
				if err == nil && state == .Loading do continue
				base.error_destroy(err)
			}
		}
		retire(load)
		if survives && next != path do path_store.path_store_fail_child_load(store, load.attempt)
		cancel_retired(load)
	}
}
