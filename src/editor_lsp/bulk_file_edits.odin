// Ported from vscode/src/vs/workbench/contrib/bulkEdit/browser/bulkFileEdits.ts (MIT)
// The file operations of a workspace edit, and how to undo them.
//
// Unlike upstream, an operation that replaces a file can be undone too, and an undo runs in the opposite order.
package editor_lsp

import "base:runtime"
import "core:slice"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// Larger files are not kept in memory for an undo. They can still be found in the trash.
@(private = "file")
MAX_UNDO_FILE_SIZE :: 64 * 1024 * 1024

// Owns its fields.
@(private)
File_Change :: struct {
	kind:                 Disk_Operation_Kind,
	uri, new_uri:         base.Uri, // as in Disk_Operation
	overwrite:            bool,
	ignore_if_exists:     bool,
	ignore_if_not_exists: bool,
	recursive:            bool,
	folder:               bool,
	skip_trash_bin:       bool,
	max_size:             Maybe(int),
	contents:             []byte, // of a created file
	has_contents:         bool,
	undoes_create:        bool, // the file was made empty: nothing to keep
}

@(private = "file")
file_change_destroy :: proc(c: ^File_Change) {
	base.uri_destroy(c.uri, heap())
	base.uri_destroy(c.new_uri, heap())
	delete(c.contents, heap())
	c^ = {}
}

@(private = "file")
file_changes_destroy :: proc(changes: ^[dynamic]File_Change) {
	for &c in changes do file_change_destroy(&c)
	delete(changes^)
	changes^ = nil
}

// ---------------------------------------------------------------------------------------------------------------------

// Performs changes one after the other. `inverse` collects what takes them back, in the order of the changes.
@(private = "file")
File_Run :: struct {
	using queue: Step_Queue,
	life:        ^Service_Life,
	changes:     [dynamic]File_Change, // owned
	inverse:     [dynamic]File_Change,
	next:        int, // the next change
	group_end:   int, // of the running group of one kind
	is_undoing:  bool,
	group_id:    int,
	token:       base.Cancellation_Token,
	data:        rawptr, // for `done`
	done:        proc(run: ^File_Run, data: rawptr),
	// Of the running change:
	size:        int, // changes in `inverse` before it
	arena:       runtime.Arena,
}

@(private = "file")
file_run_of :: proc(q: ^Step_Queue) -> ^File_Run {
	return cast(^File_Run)q
}

// Takes over the changes. `done` may take `inverse`, and looks at `err`.
@(private = "file")
file_run_start :: proc(life: ^Service_Life, changes: [dynamic]File_Change, group_id: int, is_undoing: bool, token: base.Cancellation_Token, data: rawptr, done: proc(run: ^File_Run, data: rawptr)) {
	r := new(File_Run, heap())
	steps_init(r, proc(q: ^Step_Queue) {
		run := file_run_of(q)
		run.done(run, run.data)
		file_changes_destroy(&run.changes)
		file_changes_destroy(&run.inverse)
		runtime.arena_destroy(&run.arena)
		base.cancellation_token_release(run.token)
		life_release(run.life)
		steps_destroy(run)
		free(run, heap())
	})
	r.life = life_retain(life)
	r.arena.backing_allocator = heap()
	r.changes = changes
	r.inverse.allocator = heap()
	r.group_id, r.is_undoing = group_id, is_undoing
	r.token = base.cancellation_token_retain(token)
	r.data, r.done = data, done
	steps_push(r, step_next_group)
	steps_start(r)
}

@(private = "file")
file_run_is_over :: proc(r: ^File_Run) -> bool {
	if r.life.service == nil {
		steps_fail(r, base.cancellation_error())
		return true
	}
	if base.cancellation_token_is_cancellation_requested(r.token) {
		steps_stop(r)
		return true
	}
	return false
}

@(private = "file")
group_event :: proc(r: ^File_Run, start: int) -> Disk_Operations_Event {
	operations := make([]Disk_Operation, r.group_end - start, runtime.arena_allocator(&r.arena))
	for change, i in r.changes[start:r.group_end] do operations[i] = {change.kind, change.uri, change.new_uri, change.folder}
	return {r.changes[start].kind, operations, r.group_id, r.is_undoing, r.token}
}

@(private = "file")
step_next_group :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if r.next == len(r.changes) || file_run_is_over(r) do return nil
	start := r.next
	r.group_end = start + 1
	for r.group_end < len(r.changes) && r.changes[r.group_end].kind == r.changes[start].kind do r.group_end += 1
	runtime.arena_free_all(&r.arena)
	steps_push(q, step_group_done, rawptr(uintptr(start)))
	steps_push(q, step_next_change)
	steps_push(q, step_before_group, rawptr(uintptr(start)))
	// The hooks want to know what is a folder. Errors are for the operation itself.
	for &change in r.changes[start:r.group_end] {
		if change.kind == .Create || change.folder do continue
		steps_push(q, step_source_known, &change, true)
		steps_push(q, step_look_at_source, &change)
	}
	return nil
}

@(private = "file")
step_look_at_source :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	return platform.file_service_stat(r.life.service.services.files, (cast(^File_Change)data).uri)
}

@(private = "file")
step_source_known :: proc(_: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	if waited != nil && waited.status == .Resolved do (cast(^File_Change)data).folder = waited_value(waited, platform.File_Stat).is_directory
	return nil
}

@(private = "file")
step_before_group :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	hooks := r.life.service.hooks.files
	return hooks.will_change(hooks.data, group_event(r, int(uintptr(data)))) if hooks.will_change != nil else nil
}

@(private = "file")
step_group_done :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if r.life.service == nil do return nil
	hooks := r.life.service.hooks.files
	if hooks.did_change != nil do hooks.did_change(hooks.data, group_event(r, int(uintptr(data))))
	steps_push(q, step_next_group)
	return nil
}

@(private = "file")
step_next_change :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if r.next == r.group_end || file_run_is_over(r) do return nil
	c := &r.changes[r.next]
	r.next += 1
	steps_push(q, step_next_change)
	files := r.life.service.services.files
	switch c.kind {
	case .Create:
		if c.uri.scheme == base.SCHEMAS_UNTITLED do return nil // ignore: it has no file
		steps_push(q, step_create, c)
		return platform.file_service_exists(files, c.uri)
	case .Rename, .Copy:
		steps_push(q, step_move_or_copy, c)
		return platform.file_service_exists(files, c.new_uri)
	case .Delete:
		steps_push(q, step_delete, c)
		return platform.file_service_exists(files, c.uri)
	}
	return nil
}

@(private = "file")
add_inverse :: proc(r: ^File_Run, change: File_Change) {
	c := change
	c.uri, c.new_uri = base.uri_clone(change.uri, heap()), base.uri_clone(change.new_uri, heap())
	append(&r.inverse, c)
}

@(private = "file")
fail_file :: proc(r: ^File_Run, format: string, uri: base.Uri) {
	allocator := runtime.arena_allocator(&r.arena)
	steps_fail(r, base.error_format(.Error, format, base.uri_to_string(uri, true, allocator), allocator = allocator))
}

// ---------------------------------------------------------------------------------------------------------------------
// Create

@(private = "file")
step_create :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	c := cast(^File_Change)data
	files := r.life.service.services.files
	if waited_value(waited, bool) {
		if !c.overwrite {
			if !c.ignore_if_exists do fail_file(r, "%s already exists", c.uri)
			return nil
		}
		if c.folder do return nil
		// Keep what gets replaced.
		steps_push(q, step_create_over, c)
		return platform.file_service_read_file(files, c.uri, {size_limit = MAX_UNDO_FILE_SIZE, atomic = true})
	}
	steps_push(q, step_created, c)
	if c.folder do return platform.file_service_create_folder(files, c.uri)
	return platform.file_service_create_file(files, c.uri, c.contents, false)
}

@(private = "file")
step_created :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	c := cast(^File_Change)data
	add_inverse(file_run_of(q), {kind = .Delete, uri = c.uri, recursive = c.recursive, folder = c.folder, skip_trash_bin = c.skip_trash_bin, undoes_create = !c.folder && !c.has_contents})
	return nil
}

// If the old text cannot be read, nothing is replaced.
@(private = "file")
step_create_over :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	c := cast(^File_Change)data
	old := waited_value(waited, platform.File_Content)
	if old.readonly {
		fail_file(r, "%s is read-only", c.uri)
		return nil
	}
	copied := new_clone(slice.clone(old.value, runtime.arena_allocator(&r.arena)), runtime.arena_allocator(&r.arena))
	steps_push(q, step_created_over, new_clone(Replaced{c, copied^}, runtime.arena_allocator(&r.arena)))
	return platform.file_service_write_file(r.life.service.services.files, c.uri, c.contents, {mtime = old.mtime, etag = old.etag})
}

@(private = "file")
Replaced :: struct {
	change:   ^File_Change,
	contents: []byte, // in the arena
}

@(private = "file")
step_created_over :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	replaced := cast(^Replaced)data
	add_inverse(file_run_of(q), {kind = .Create, uri = replaced.change.uri, overwrite = true, contents = slice.clone(replaced.contents, heap()), has_contents = true})
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Rename and copy

@(private = "file")
step_move_or_copy :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	c := cast(^File_Change)data
	files := r.life.service.services.files
	// A rename that only changes the case finds itself.
	same := base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, c.uri, c.new_uri)
	exists := waited_value(waited, bool) && !(same && c.kind == .Rename)
	if exists && !c.overwrite {
		if !c.ignore_if_exists do fail_file(r, "%s already exists", c.new_uri)
		return nil
	}
	steps_push(q, step_do_move_or_copy, c)
	if !exists do return nil
	// The target is about to be replaced. If it is the source under another name, it must not be deleted.
	both := []^base.Promise(Maybe(base.Uri)){platform.file_service_realpath(files, c.uri), platform.file_service_realpath(files, c.new_uri)}
	defer for p in both do base.promise_release(p)
	steps_push(q, step_replace_target, c)
	return base.promise_all(both)
}

@(private = "file")
step_replace_target :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	c := cast(^File_Change)data
	paths := waited_value(waited, []Maybe(base.Uri))
	source, has_source := paths[0].?
	target, has_target := paths[1].?
	if !has_source || !has_target {
		fail_file(r, "%s cannot be replaced", c.new_uri)
		return nil
	}
	if base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, source, target) {
		fail_file(r, "%s is the same file", c.new_uri)
		return nil
	}
	if base.ext_uri_is_equal_or_parent(base.EXT_URI_BIASED_IGNORE_PATH_CASE, source, target) {
		fail_file(r, "%s contains the file that should replace it", c.new_uri)
		return nil
	}
	// As a deletion of its own, which goes to the trash or can be undone.
	removal := new_clone(File_Change{kind = .Delete, uri = c.new_uri, recursive = true, skip_trash_bin = c.skip_trash_bin}, runtime.arena_allocator(&r.arena))
	steps_push(q, step_delete, removal)
	return base.promise_resolved(true)
}

@(private = "file")
step_do_move_or_copy :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	c := cast(^File_Change)data
	files := r.life.service.services.files
	steps_push(q, step_moved_or_copied, c)
	if c.kind == .Rename do return platform.file_service_move(files, c.uri, c.new_uri, false, false, r.token)
	return platform.file_service_copy(files, c.uri, c.new_uri, false, r.token)
}

@(private = "file")
step_moved_or_copied :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	c := cast(^File_Change)data
	stat := waited_value(waited, platform.File_Stat)
	if c.kind == .Rename do add_inverse(file_run_of(q), {kind = .Rename, uri = c.new_uri, new_uri = c.uri, folder = stat.is_directory})
	else do add_inverse(file_run_of(q), {kind = .Delete, uri = c.new_uri, recursive = true, folder = stat.is_directory, skip_trash_bin = c.skip_trash_bin})
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Delete

@(private = "file")
step_delete :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	c := cast(^File_Change)data
	if !waited_value(waited, bool) {
		if !c.ignore_if_not_exists do fail_file(r, "%s does not exist and can not be deleted", c.uri)
		return nil
	}
	steps_push(q, step_delete_known, c)
	return platform.file_service_stat(r.life.service.services.files, c.uri)
}

@(private = "file")
step_delete_known :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	c := cast(^File_Change)data
	stat := waited_value(waited, platform.File_Stat)
	steps_push(q, step_do_delete, c, true)
	limit := min(c.max_size.? or_else MAX_UNDO_FILE_SIZE, MAX_UNDO_FILE_SIZE)
	if c.undoes_create || c.folder || stat.is_directory || int(stat.size) > limit do return nil
	return platform.file_service_read_file(r.life.service.services.files, c.uri, {size_limit = MAX_UNDO_FILE_SIZE})
}

@(private = "file")
step_do_delete :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := file_run_of(q)
	if file_run_is_over(r) do return nil
	c := cast(^File_Change)data
	services := r.life.service.services
	configuration := services.configuration
	use_trash := !c.skip_trash_bin && platform.file_service_has_capability(services.files, c.uri, .Trash)
	use_trash &&= configuration == nil || platform.configuration_service_get_bool(configuration, FILES_ENABLE_TRASH, true)

	allocator := runtime.arena_allocator(&r.arena)
	deleted := new_clone(Replaced{change = c}, allocator)
	if waited != nil {
		if waited.status == .Rejected {
			// Like upstream: a file that cannot be read can still be deleted, but not come back.
			base.on_unexpected_error(waited.error)
		} else {
			deleted.contents = slice.clone(waited_value(waited, platform.File_Content).value, allocator)
		}
	}
	has_contents := waited != nil && waited.status == .Resolved
	steps_push(q, step_deleted_with_contents if has_contents else step_deleted, deleted)
	return platform.file_service_delete(services.files, c.uri, {recursive = c.recursive, use_trash = use_trash})
}

@(private = "file")
step_deleted_with_contents :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	deleted := cast(^Replaced)data
	add_inverse(file_run_of(q), {
		kind = .Create,
		uri = deleted.change.uri,
		contents = slice.clone(deleted.contents, heap()),
		has_contents = true,
		skip_trash_bin = deleted.change.skip_trash_bin,
	})
	return nil
}

// Only an empty file can come back without its contents.
@(private = "file")
step_deleted :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	c := (cast(^Replaced)data).change
	if c.undoes_create do add_inverse(file_run_of(q), {kind = .Create, uri = c.uri, skip_trash_bin = c.skip_trash_bin})
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// BulkFileEdits

@(private = "file")
File_Group :: struct {
	run:     ^Edit_Run,
	entries: []ec.Workspace_Edit_Entry,
	changes: [dynamic]File_Change,
	out:     ^base.Promise(struct{}),
}

@(private)
step_file_edits :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Edit_Run)q
	g := new(File_Group, r.allocator)
	g.run = r
	g.entries = (cast(^[]ec.Workspace_Edit_Entry)data)^
	g.changes.allocator = heap()
	steps_push(q, step_files_prepared, g)
	// The contents of new files may still have to arrive.
	pending := make([dynamic]^base.Promise([]byte), r.allocator)
	for entry in g.entries {
		options := entry.(ec.Workspace_File_Edit).options.? or_else {}
		if options.contents != nil do append(&pending, options.contents)
	}
	return base.promise_all(pending[:]) if len(pending) > 0 else nil
}

@(private = "file")
step_files_prepared :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Edit_Run)q
	g := cast(^File_Group)data
	if r.life.service == nil do return nil
	for entry in g.entries {
		edit := entry.(ec.Workspace_File_Edit)
		options := edit.options.? or_else {}
		old, has_old := edit.old_resource.?
		new_, has_new := edit.new_resource.?
		if !has_old && !has_new do continue
		c := File_Change {
			overwrite            = options.overwrite,
			ignore_if_exists     = options.ignore_if_exists,
			ignore_if_not_exists = options.ignore_if_not_exists,
			recursive            = options.recursive,
			folder               = options.folder,
			skip_trash_bin       = options.skip_trash_bin,
			max_size             = options.max_size,
		}
		if has_old && has_new {
			c.kind = .Copy if options.copy else .Rename
			c.uri, c.new_uri = base.uri_clone(old, heap()), base.uri_clone(new_, heap())
		} else if has_new {
			c.kind = .Create
			c.uri = base.uri_clone(new_, heap())
			if options.contents != nil {
				c.contents = slice.clone(options.contents.value, heap())
				c.has_contents = true
			}
		} else {
			c.kind = .Delete
			c.uri = base.uri_clone(old, heap())
		}
		append(&g.changes, c)
	}
	g.out = base.promise_create(struct{})
	out := base.promise_retain(g.out)
	changes := g.changes
	g.changes = nil
	file_run_start(r.life, changes, r.group.group.id, false, r.options.token, g, file_group_done)
	return out
}

// What was done can be undone, even if a later change failed.
@(private = "file")
file_group_done :: proc(run: ^File_Run, data: rawptr) {
	g := cast(^File_Group)data
	r := g.run
	report_progress(r, len(g.entries))
	if len(run.inverse) > 0 && r.life.service != nil {
		r.applied = true
		file_element_push(r, run)
	}
	out := g.out
	if run.err != nil do base.promise_reject(out, run.err)
	else do base.promise_resolve(out, struct{}{})
	base.promise_release(out) // the edit goes on in a microtask
}

// FileUndoRedoElement. Undo and redo do the same: perform the changes, and keep what takes them back.
@(private = "file")
File_Element :: struct {
	using element: platform.Undo_Redo_Element,
	life:          ^Service_Life,
	changes:       [dynamic]File_Change,
	uris:          []base.Uri, // owned
	group_id:      int,
	running:       ^base.Promise(struct{}),
	destroyed:     bool,
}

@(private = "file")
file_element_push :: proc(r: ^Edit_Run, run: ^File_Run) {
	context.allocator = heap()
	e := new(File_Element, heap())
	e.life = life_retain(r.life)
	e.changes = run.inverse
	run.inverse = nil
	slice.reverse(e.changes[:])
	e.group_id = r.group.group.id
	uris := make([dynamic]base.Uri, heap())
	add :: proc(uris: ^[dynamic]base.Uri, uri: base.Uri) {
		if uri.scheme == "" do return
		for other in uris do if other == uri do return
		append(uris, base.uri_clone(uri, heap()))
	}
	for c in e.changes {
		add(&uris, c.uri)
		add(&uris, c.new_uri)
	}
	e.uris = uris[:]
	e.element = {
		type = .Workspace,
		resources = e.uris,
		label = r.label,
		code = r.code,
		confirm_before_undo = r.options.confirm_before_undo,
		undo = file_element_reverse,
		redo = file_element_reverse_again,
		destroy = file_element_destroy,
	}
	platform.undo_redo_service_push_element(r.life.service.services.undo_redo, e, &r.group.group, r.source)
}

@(private = "file")
file_element_reverse :: proc(raw: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
	return file_element_run(cast(^File_Element)raw, true)
}

@(private = "file")
file_element_reverse_again :: proc(raw: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
	return file_element_run(cast(^File_Element)raw, false)
}

@(private = "file")
file_element_run :: proc(e: ^File_Element, is_undoing: bool) -> (^base.Promise(struct{}), base.Error) {
	if e.life.service == nil do return nil, base.error_create("The files cannot be changed any more")
	if e.running != nil do return nil, base.error_create("The files are already being changed")
	e.running = base.promise_create(struct{})
	out := base.promise_retain(e.running)
	changes := e.changes
	e.changes = nil
	file_run_start(e.life, changes, e.group_id, is_undoing, nil, e, proc(run: ^File_Run, data: rawptr) {
		self := cast(^File_Element)data
		// Whatever was done can be taken back; what was not done any more is lost with the error.
		self.changes = run.inverse
		run.inverse = nil
		slice.reverse(self.changes[:])
		running := self.running
		self.running = nil
		if self.destroyed do file_element_free(self)
		if run.err != nil do base.promise_reject(running, run.err)
		else do base.promise_resolve(running, struct{}{})
		base.promise_release(running)
	})
	return out, nil
}

@(private = "file")
file_element_destroy :: proc(raw: ^platform.Undo_Redo_Element) {
	e := cast(^File_Element)raw
	if e.running != nil do e.destroyed = true
	else do file_element_free(e)
}

@(private = "file")
file_element_free :: proc(e: ^File_Element) {
	file_changes_destroy(&e.changes)
	for uri in e.uris do base.uri_destroy(uri, heap())
	delete(e.uris, heap())
	life_release(e.life)
	free(e, heap())
}
