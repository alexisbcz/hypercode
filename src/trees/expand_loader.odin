// Ported from pierrecomputer/pierre/packages/trees/src/model/expandLoader.ts (Apache-2.0)
// Loads folders when they open. Fetching stays out of rendering, search and row reads; folders never wait for each other.
package trees

import "base:runtime"
import "core:strings"
import "hc:base"
import "hc:path_store"

@(private)
Expand_Loader :: struct {
	controller:   ^File_Tree_Controller, // nil once disconnected
	loader:       Child_Loader,
	active:       [dynamic]^Expand_Run,
	cursors:      Path_Map(string), // the next page of folders whose load ended early; values are owned
	pending:      Path_Map(struct{}), // folders to load as soon as they are visible
	queued:       bool,
	restoring:    string,
	is_restoring: bool,
	refs:         int,
	allocator:    runtime.Allocator,
}

// One folder being loaded.
@(private)
Expand_Run :: struct {
	owner:     ^Expand_Loader,
	load:      ^Child_Load,
	path:      string,
	on_cancel: base.Disposable,
	request:   ^base.Promise(Child_Page_Result),
	on_reply:  base.Disposable,
	turn:      u64,
	timer:     base.Timer,
	ended:     bool,
	refs:      int,
}

@(private)
expand_loader_create :: proc(c: ^File_Tree_Controller, loader: Child_Loader, allocator: runtime.Allocator) -> ^Expand_Loader {
	l := new(Expand_Loader, allocator)
	l^ = {controller = c, loader = loader, refs = 1, allocator = allocator}
	l.active.allocator = allocator
	path_map_init(&l.cursors, allocator)
	path_map_init(&l.pending, allocator)
	return l
}

@(private)
expand_loader_release :: proc(l: ^Expand_Loader) {
	l.refs -= 1
	if l.refs > 0 do return
	delete(l.active)
	path_map_destroy(&l.cursors)
	path_map_destroy(&l.pending)
	free(l, l.allocator)
}

// Ends all requests and forgets what was to be loaded.
@(private)
expand_loader_clear :: proc(l: ^Expand_Loader) {
	path_map_clear(&l.pending)
	cursor: base.Js_Map_Cursor
	for _, entry in base.js_map_next(&l.cursors.m, &cursor) do delete(entry.value, l.allocator)
	path_map_clear(&l.cursors)
	runs := make([]^Expand_Run, len(l.active), context.temp_allocator)
	copy(runs, l.active[:])
	for run in runs do run.refs += 1
	for run in runs {
		child_load_fail(run.load)
		run_end(run)
		run_release(run)
	}
}

// Clears the loader and gives up the controller's reference.
@(private)
expand_loader_disconnect :: proc(l: ^Expand_Loader) {
	expand_loader_clear(l)
	l.controller = nil
	expand_loader_release(l)
}

@(private = "file")
load_state :: proc(store: ^path_store.Path_Store, path: string) -> (state: Directory_Load_State) {
	err: Error
	state, err = path_store.path_store_get_directory_load_state(store, path)
	base.error_destroy(err)
	return
}

@(private = "file")
is_expanded :: proc(store: ^path_store.Path_Store, path: string) -> bool {
	expanded, err := path_store.path_store_is_expanded(store, path)
	base.error_destroy(err)
	return expanded
}

@(private = "file")
is_nested :: proc(path: string) -> bool {
	slash := strings.index_byte(path, '/')
	return slash >= 0 && slash < len(path) - 1
}

@(private = "file")
delete_cursor :: proc(l: ^Expand_Loader, path: string) {
	if value, ok := path_map_delete(&l.cursors, path); ok do delete(value, l.allocator)
}

@(private)
expand_loader_restore :: proc(l: ^Expand_Loader, paths: []string) {
	path_map_clear(&l.pending)
	store := l.controller.store
	missing := make([dynamic]string, context.temp_allocator)
	for path in paths {
		if path == "" do continue
		info, known := path_store.path_store_get_path_info(store, path, context.temp_allocator)
		if !known {
			append(&missing, path if is_directory_path(path) else strings.concatenate({path, "/"}, context.temp_allocator))
			continue
		}
		if info.kind != .Directory do continue
		state := load_state(store, info.path)
		// A reopened nested path may stand for a failed parent even when its own listing is complete. The row is checked after the
		// expansion has settled.
		reopening_nested := is_nested(info.path) && !is_expanded(store, info.path)
		if state == .Unloaded || state == .Error || reopening_nested do path_map_set(&l.pending, info.path, struct{}{})
	}
	// One addition can create a whole chain. Parents come before children, so that each child is visible when its turn comes.
	sort_paths(missing[:])
	for path in missing do path_map_set(&l.pending, path, struct{}{})
	expand_loader_wake(l)
}

// Returns false for the silent continuation of a restore.
@(private)
expand_loader_toggle :: proc(l: ^Expand_Loader, path: string, expanded: bool) -> bool {
	if l.is_restoring && l.restoring == path do return false
	if expanded {
		path_map_set(&l.pending, path, struct{}{})
		expand_loader_wake(l)
	} else {
		path_map_delete(&l.pending, path)
	}
	return true
}

@(private)
expand_loader_changed :: proc(l: ^Expand_Loader, event: ^path_store.Event) {
	if event.operation == .Mark_Directory_Unloaded {
		delete_cursor(l, event.path)
		if controller_is_expanded_for_load(l.controller, event.path) do expand_loader_toggle(l, event.path, true)
		return
	}
	edits := event_edits(event)
	is_page := len(edits) > 0 && edits[0].operation == .Apply_Child_Patch
	paths_changed(l, edits[0].events if is_page else edits)
	// New folder hints come after removals, since a directory can replace a file of the same name. The expansion is read before
	// search opens rows.
	#reverse for &edit in edits {
		#partial switch edit.operation {
		case .Complete_Child_Load: delete_cursor(l, edit.path)
		case .Mark_Directory_Unloaded:
			if is_expanded(l.controller.store, edit.path) do expand_loader_toggle(l, edit.path, true)
		case .Begin_Child_Load, .Collapse:
		case: return
		}
	}
}

@(private = "file")
paths_changed :: proc(l: ^Expand_Loader, edits: []path_store.Event) {
	if path_map_len(&l.pending) == 0 && path_map_len(&l.cursors) == 0 do return
	for &edit in edits do #partial switch edit.operation {
	case .Add:
		if l.queued || path_map_len(&l.pending) == 0 do continue
		if adds_pending_path(l, edit.path, len(edit.affected_node_ids)) do expand_loader_wake(l)
	case .Move, .Remove:
		for path in path_map_keys(&l.pending) {
			moved, ok := remap_path_through_mutation(path, &edit)
			if ok && moved == path do continue
			path_map_delete(&l.pending, path)
			if ok do path_map_set(&l.pending, moved, struct{}{})
		}
		// A move can expose a hidden request without any expansion event.
		if edit.operation == .Move do expand_loader_wake(l)
		for path in path_map_keys(&l.cursors) {
			moved, ok := remap_path_through_mutation(path, &edit)
			if ok && moved == path do continue
			value := path_map_delete(&l.cursors, path)
			if !ok {
				delete(value, l.allocator)
				continue
			}
			delete_cursor(l, moved)
			path_map_set(&l.cursors, moved, value)
		}
	}
}

// An addition affects the leaf and the directories it creates implicitly. Existing parents need no lookup.
@(private = "file")
adds_pending_path :: proc(l: ^Expand_Loader, added: string, count: int) -> bool {
	if path_map_has(&l.pending, added) do return true
	rest := added
	for _ in 1 ..< count {
		parent := next_ancestor_path(&rest) or_break
		if path_map_has(&l.pending, parent) do return true
	}
	return false
}

// Work starts after the model update that caused it has told its subscribers. Hidden or missing folders wait for an ancestor
// or a page.
@(private)
expand_loader_wake :: proc(l: ^Expand_Loader) {
	if l.queued || path_map_len(&l.pending) == 0 do return
	l.queued = true
	l.refs += 1
	base.queue_microtask(l, proc(data: rawptr) {
		self := cast(^Expand_Loader)data
		self.queued = false
		if self.controller != nil do process_pending(self)
		expand_loader_release(self)
	})
}

@(private = "file")
process_pending :: proc(l: ^Expand_Loader) {
	store := l.controller.store
	// Expansion and retries notify synchronously. A subscriber can disconnect, reset or move the folder during either.
	is_current :: proc(l: ^Expand_Loader, store: ^path_store.Path_Store) -> bool {
		return l.controller != nil && l.controller.store == store
	}
	cursor: base.Js_Map_Cursor
	for key in base.js_map_next(&l.pending.m, &cursor) {
		if l.controller.search_value != "" do break
		index, visible := path_store.path_store_get_visible_index(store, key, true)
		if !visible do continue
		path := strings.clone(key, context.temp_allocator)

		ancestors := make([dynamic]string, context.temp_allocator)
		hidden := false
		expanded := is_expanded(store, path)
		if is_nested(path) {
			rows := path_store.path_store_get_visible_slice(store, index, index, context.temp_allocator)
			if len(rows.rows) > 0 do for segment in rows.rows[0].flattened_segments do if len(segment.path) < len(path) {
				append(&ancestors, segment.path)
				if !is_expanded(store, segment.path) do hidden = true
			}
		}
		// A missing child can arrive on the same row as a parent that was closed during the request. It stays pending until the
		// parent is opened again.
		if !expanded && hidden do continue
		if !expanded {
			l.restoring = path
			l.is_restoring = true
			base.error_destroy(path_store.path_store_expand(store, path))
			l.is_restoring = false
		}
		// A row can show the error of any of its flattened ancestors. Only those are tried again, never a parent with its own row.
		for ancestor in ancestors {
			if !is_current(l, store) || !path_map_has(&l.pending, path) do break
			expand_loader_retry(l, ancestor)
		}
		if !is_current(l, store) do return
		if !path_map_has(&l.pending, path) do continue
		path_map_delete(&l.pending, path)
		state := load_state(store, path)
		if state == .Error || state == .Unloaded do run_start(l, path)
		if !is_current(l, store) do return
	}
}

@(private)
expand_loader_retry :: proc(l: ^Expand_Loader, path: string) {
	if load_state(l.controller.store, path) == .Error do run_start(l, path)
}

// Runs -----------------------------------------------------------------------------------------------------------------

@(private = "file")
run_release :: proc(run: ^Expand_Run) {
	run.refs -= 1
	if run.refs > 0 do return
	allocator := run.owner.allocator
	child_load_release(run.load)
	delete(run.path, allocator)
	expand_loader_release(run.owner)
	free(run, allocator)
}

// Stops waiting for anything and leaves the active list. The page that is being committed still completes.
@(private = "file")
run_end :: proc(run: ^Expand_Run) {
	if run.ended do return
	run.ended = true
	base.dispose(&run.on_cancel)
	drop_request(run)
	base.clear_timeout(run.timer)
	run.timer = 0
	l := run.owner
	if l.controller != nil do ready_commits_cancel(l.controller.ready_commits, &run.turn)
	for other, i in l.active do if other == run {
		ordered_remove(&l.active, i)
		break
	}
	run_release(run)
}

@(private = "file")
drop_request :: proc(run: ^Expand_Run) {
	base.dispose(&run.on_reply)
	if run.request != nil do base.promise_release(run.request)
	run.request = nil
}

@(private = "file")
run_fail :: proc(run: ^Expand_Run, err: Error) {
	if !run.ended do child_load_fail(run.load, base.get_error_message(err))
	run_end(run)
}

@(private = "file")
run_start :: proc(l: ^Expand_Loader, path: string) {
	run := new(Expand_Run, l.allocator)
	l.refs += 1
	run^ = {owner = l, path = strings.clone(path, l.allocator), refs = 2} // the list and this procedure
	defer run_release(run)
	// Registered before "loading" is published: a subscriber may disconnect and must be able to cancel this request.
	err := path_store.path_store_batch(l.controller.store, run, proc(data: rawptr, s: ^path_store.Path_Store) -> Error {
		self := cast(^Expand_Run)data
		load := child_loads_begin(&self.owner.controller.child_loads, s, self.path) or_return
		self.load = load
		append(&self.owner.active, self)
		return nil
	})
	if err != nil {
		base.error_destroy(err)
		if run.load != nil do run_end(run)
		else do run_release(run)
		return
	}
	if run.ended do return
	token := child_load_token(run.load)
	if base.cancellation_token_is_cancellation_requested(token) {
		run_end(run)
		return
	}
	run.on_cancel = base.cancellation_token_on_cancellation_requested(token, run, proc(data: rawptr, _: struct{}) {
		run_end(cast(^Expand_Run)data)
	})
	run_request(run)
}

@(private = "file")
run_request :: proc(run: ^Expand_Run) {
	l := run.owner
	cursor: Maybe(string)
	if value, ok := path_map_get(&l.cursors, run.path); ok do cursor = value
	run.refs += 1 // the loader may cancel synchronously
	defer run_release(run)
	request := l.loader.call(l.loader.data, run.path, cursor, child_load_token(run.load))
	if run.ended {
		base.promise_release(request)
		return
	}
	run.request = request
	run.on_reply = base.promise_then(request, run, proc(data: rawptr, value: Child_Page_Result, err: Error) {
		self := cast(^Expand_Run)data
		self.on_reply = {}
		if err != nil {
			run_fail(self, err)
			return
		}
		if next, more := value.next_cursor.?; more {
			if current, had := path_map_get(&self.owner.cursors, self.path); had && next == current {
				run_fail(self, base.error_create("Child page cursor did not advance"))
				return
			}
		}
		// While a stream runs, pages take turns with it.
		c := self.owner.controller
		if c.path_stream == nil {
			run_commit(self, false)
			return
		}
		self.turn = ready_commits_wait(c.ready_commits, self.path, self, proc(data: rawptr) {
			waiting := cast(^Expand_Run)data
			waiting.turn = 0
			run_commit(waiting, true)
		})
	})
}

// Writes the page and its cursor or completion together: a subscriber can move the folder as soon as the batch is delivered.
@(private = "file")
run_commit :: proc(run: ^Expand_Run, had_turn: bool) {
	Commit :: struct {
		run:  ^Expand_Run,
		page: Child_Page_Result,
		more: bool,
	}
	run.refs += 1
	defer run_release(run)
	request := run.request // keeps the page alive while subscribers may end the run
	run.request = nil
	defer base.promise_release(request)

	commit := Commit{run, request.value, false}
	write :: proc(data: rawptr, _: ^path_store.Path_Store) -> Error {
		r := cast(^Commit)data
		l := r.run.owner
		if !(child_load_append(r.run.load, r.page.page) or_return) do return nil
		delete_cursor(l, r.run.path)
		if next, more := r.page.next_cursor.?; more {
			path_map_set(&l.cursors, r.run.path, strings.clone(next, l.allocator))
			r.more = true
		} else {
			child_load_complete(r.run.load)
		}
		return nil
	}
	store := run.load.store
	err := write(&commit, store) if len(commit.page.paths) == 0 else path_store.path_store_batch(store, &commit, write)
	if err != nil {
		run_fail(run, err)
		base.error_destroy(err)
		return
	}
	if run.ended do return
	if !commit.more || base.cancellation_token_is_cancellation_requested(child_load_token(run.load)) {
		run_end(run)
		return
	}
	if had_turn {
		run_request(run)
		return
	}
	// Yields between pages even when a cache answers at once.
	run.timer = base.set_timeout(0, run, proc(data: rawptr) {
		self := cast(^Expand_Run)data
		self.timer = 0
		run_request(self)
	})
}
