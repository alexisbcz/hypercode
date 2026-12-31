// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/bulkEdit/browser/bulkFileEdits.ts and applyBulkEdit of
// vscode/src/vs/workbench/contrib/files/browser/explorerService.ts (MIT)
// Creates, moves, copies and deletes files, and can take all of it back. The rules:
//  - nothing is replaced unless a step says so, and what is replaced goes to the Trash first;
//  - a deletion never leaves the folder through a link: links go, not what they point to;
//  - the first error ends the operation. What was done until then can be undone, and the error reaches the caller.
package wb_files

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

// Larger files are not kept in memory for an undo. In the Trash they can still be found.
@(private = "file")
MAX_UNDO_FILE_SIZE :: 64 * 1024 * 1024

File_Step_Kind :: enum u8 {
	Create_File,
	Create_Folder,
	Move, // also a new name
	Copy,
	Delete,
	Restore, // from the Trash or the memory. Only made for an undo
}

// A step is borrowed until file_operations_run returns.
File_Step :: struct {
	kind:           File_Step_Kind,
	uri:            base.Uri,
	target:         base.Uri, // Move, Copy; Restore: where it is in the Trash, or empty
	contents:       []u8, // Create_File, Restore
	has_contents:   bool, // Restore
	overwrite:      bool, // Move, Copy: the user agreed that the target is replaced
	use_trash:      bool, // Delete, and for what is replaced
	ignore_missing: bool, // Delete
	ignore_exists:  bool, // Create_Folder: a parent that may be there
}

File_Operation_Options :: struct {
	label:      string, // for undo: "Delete a.txt"
	code:       string, // "undoredo.delete"
	undoable:   bool, // see file_operations_undoable
	confirm:    bool, // ask before it is undone
}

File_Operation_Outcome :: struct {
	resources: []base.Uri, // what each finished Create, Move, Copy and Restore made
}

File_Operations :: struct {
	w:                     ^wb.Workbench,
	source:                platform.Undo_Redo_Source, // of all operations of the explorer
	running:               ^File_Run, // the others wait
	waiting:               [dynamic]^File_Run,
	on_did_change_running: base.Emitter(bool),
}

@(private)
File_Run :: struct {
	window:    int,
	steps:     [dynamic]File_Step, // owned
	next:      int,
	inverse:   [dynamic]File_Step, // owned; in the order of the steps
	created:   [dynamic]base.Uri, // owned
	label:     string,
	code:      string,
	undoable:  bool,
	confirm:   bool,
	element:   ^Undo_Element, // instead of `undoable`: gets `inverse`
	out:       ^base.Promise(File_Operation_Outcome),
	// Of the running step
	read:      ^base.Promise(platform.File_Content),
}

@(private = "file")
Undo_Element :: struct {
	using element: platform.Undo_Redo_Element, // first field
	window:        int,
	steps:         [dynamic]File_Step, // owned; what undo, or after it redo, does
	run:           ^File_Run, // that does it now
}

@(private)
file_operations_create :: proc(w: ^wb.Workbench) -> ^File_Operations {
	o := new(File_Operations, heap())
	o.w, o.source = w, platform.undo_redo_source_create()
	o.waiting.allocator = heap()
	return o
}

@(private)
file_operations_destroy :: proc(o: ^File_Operations) {
	// The running one notices that the window has gone
	for r in o.waiting do run_end(r, base.cancellation_error())
	delete(o.waiting)
	base.emitter_destroy(&o.on_did_change_running)
	free(o, heap())
}

@(private = "file")
step_clone :: proc(s: File_Step) -> File_Step {
	c := s
	c.uri, c.target = base.uri_clone(s.uri, heap()), base.uri_clone(s.target, heap())
	c.contents = slice.clone(s.contents, heap())
	return c
}

@(private = "file")
step_destroy :: proc(s: File_Step) {
	base.uri_destroy(s.uri, heap())
	base.uri_destroy(s.target, heap())
	delete(s.contents, heap())
}

@(private = "file")
steps_destroy :: proc(steps: ^[dynamic]File_Step) {
	for s in steps do step_destroy(s)
	delete(steps^)
	steps^ = nil
}

@(private = "file")
run_create :: proc(o: ^File_Operations) -> ^File_Run {
	r := new(File_Run, heap())
	r.window = o.w.id
	r.steps.allocator, r.inverse.allocator, r.created.allocator = heap(), heap(), heap()
	r.out = base.promise_create(File_Operation_Outcome, proc(outcome: File_Operation_Outcome) {
		for uri in outcome.resources do base.uri_destroy(uri, heap())
		delete(outcome.resources, heap())
	})
	return r
}

// Performs the steps one after the other, after those of earlier calls. The outcome belongs to the promise.
file_operations_run :: proc(o: ^File_Operations, steps: []File_Step, options: File_Operation_Options) -> ^base.Promise(File_Operation_Outcome) {
	r := run_create(o)
	for s in steps do append(&r.steps, step_clone(s))
	r.label, r.code = strings.clone(options.label, heap()), strings.clone(options.code, heap())
	r.undoable, r.confirm = options.undoable, options.confirm
	return run_queue(o, r)
}

// What the settings say about undo. `asks`: whether the operation should ask by default.
file_operations_undoable :: proc(w: ^wb.Workbench, asks: bool) -> (undoable, confirm: bool) {
	switch wb.sh_string(w, "explorer.confirmUndo", "default") {
	case "verbose": confirm = true
	case "light": confirm = false
	case: confirm = asks
	}
	return wb.sh_bool(w, "explorer.enableUndo", true), confirm
}

@(private = "file")
run_queue :: proc(o: ^File_Operations, r: ^File_Run) -> ^base.Promise(File_Operation_Outcome) {
	out := base.promise_retain(r.out)
	if o.running != nil {
		append(&o.waiting, r)
	} else {
		o.running = r
		base.fire(&o.on_did_change_running, true)
		run_next(r)
	}
	return out
}

@(private = "file")
operations_in :: proc(r: ^File_Run) -> ^File_Operations {
	f := files_of_window(r.window)
	return f.operations if f != nil else nil
}

@(private = "file")
run_end :: proc(r: ^File_Run, err: base.Error) {
	o := operations_in(r)
	if r.element != nil {
		steps_destroy(&r.element.steps)
		r.element.steps, r.inverse = r.inverse, nil
		r.element.run = nil
	} else if r.undoable && len(r.inverse) > 0 && o != nil {
		e := new(Undo_Element, heap())
		e.type, e.window = .Workspace, r.window
		e.label, e.code, e.confirm_before_undo = r.label, r.code, r.confirm
		r.label, r.code = "", ""
		e.steps, r.inverse = r.inverse, nil
		touched := make([]base.Uri, len(e.steps), heap())
		for s, i in e.steps do touched[i] = base.uri_clone(s.uri, heap())
		e.resources = touched
		e.undo, e.redo = undo_element_run, undo_element_run
		e.destroy = proc(e: ^platform.Undo_Redo_Element) {
			e := (^Undo_Element)(e)
			if e.run != nil do e.run.element = nil
			for uri in e.resources do base.uri_destroy(uri, heap())
			delete(e.resources, heap())
			delete(e.label, heap())
			delete(e.code, heap())
			steps_destroy(&e.steps)
			free(e, heap())
		}
		platform.undo_redo_service_push_element(o.w.services.undo_redo, e, nil, &o.source)
	}
	if err != nil {
		base.promise_reject(r.out, err)
		for uri in r.created do base.uri_destroy(uri, heap())
		delete(r.created)
	} else {
		base.promise_resolve(r.out, File_Operation_Outcome{r.created[:]})
	}
	base.promise_release(r.out)
	base.promise_release(r.read)
	steps_destroy(&r.steps)
	steps_destroy(&r.inverse)
	delete(r.label, heap())
	delete(r.code, heap())
	if o != nil && o.running == r {
		o.running = nil
		if len(o.waiting) > 0 {
			o.running = o.waiting[0]
			ordered_remove(&o.waiting, 0)
			run_next(o.running)
		} else {
			base.fire(&o.on_did_change_running, false)
		}
	}
	free(r, heap())
}

// The steps in the opposite order; what takes them back becomes the next steps of the element. After an error only what was done counts.
@(private = "file")
undo_element_run :: proc(element: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
	e := (^Undo_Element)(element)
	f := files_of_window(e.window)
	if f == nil do return nil, base.error_create("The window of this change is closed")
	r := run_create(f.operations)
	r.element, e.run = e, r
	#reverse for s in e.steps do append(&r.steps, step_clone(s))
	p := run_queue(f.operations, r)
	defer base.promise_release(p)
	return base.promise_map(p, nil, proc(_: rawptr, _: File_Operation_Outcome) -> (struct{}, base.Error) {return {}, nil}), nil
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
fail :: proc(r: ^File_Run, format: string, args: ..any) {
	run_end(r, base.error_format(.Error, format, ..args, allocator = temp()))
}

// Goes on with `call` when the promise is done. An error or the end of the window ends the run. Takes over the promise.
@(private = "file")
then :: proc(r: ^File_Run, p: ^base.Promise($T), call: proc(r: ^File_Run, value: T)) {
	Wait :: struct {
		r:    ^File_Run,
		call: proc(r: ^File_Run, value: T),
	}
	defer base.promise_release(p)
	_ = base.promise_then(p, new_clone(Wait{r, call}, heap()), proc(data: rawptr, value: T, err: base.Error) {
		wait := (^Wait)(data)^
		free(data, heap())
		if err != nil do run_end(wait.r, err)
		else if operations_in(wait.r) == nil do run_end(wait.r, base.cancellation_error())
		else do wait.call(wait.r, value)
	}, proc(data: rawptr) {
		wait := (^Wait)(data)^
		free(data, heap())
		run_end(wait.r, base.cancellation_error())
	})
}

@(private = "file")
files_in :: proc(r: ^File_Run) -> ^platform.File_Service {return operations_in(r).w.services.files}

@(private = "file")
current :: proc(r: ^File_Run) -> ^File_Step {return &r.steps[r.next]}

@(private = "file")
run_next :: proc(r: ^File_Run) {
	if operations_in(r) == nil {
		run_end(r, base.cancellation_error())
		return
	}
	if r.next == len(r.steps) {
		run_end(r, nil)
		return
	}
	s := current(r)
	files := files_in(r)
	switch s.kind {
	case .Create_File:
		then(r, platform.file_service_create_file(files, s.uri, s.contents, false), created)
	case .Create_Folder:
		then(r, platform.file_service_exists(files, s.uri), proc(r: ^File_Run, exists: bool) {
			s := current(r)
			if !exists {
				then(r, platform.file_service_create_folder(files_in(r), s.uri), created)
				return
			}
			if s.ignore_exists do step_done(r)
			else do fail(r, "A file or folder %s already exists at this location.", uri_name(s.uri))
		})
	case .Move, .Copy:
		then(r, platform.file_service_exists(files, s.target), check_target)
	case .Delete:
		then(r, platform.file_service_exists(files, s.uri), start_delete)
	case .Restore:
		if s.target.path == "" {
			restore_contents(r)
			return
		}
		p := platform.file_service_move(files, s.target, s.uri, false)
		defer base.promise_release(p)
		_ = base.promise_then(p, r, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
			r := (^File_Run)(data)
			switch {
			case operations_in(r) == nil: run_end(r, base.cancellation_error())
			case err == nil:
				append(&r.inverse, File_Step{kind = .Delete, uri = base.uri_clone(current(r).uri, heap()), use_trash = true})
				append(&r.created, base.uri_clone(current(r).uri, heap()))
				step_done(r)
			case current(r).has_contents && platform.to_file_operation_result(err) != .File_Move_Conflict: restore_contents(r)
			case: fail(r, "Unable to put '%s' back from the Trash. You can still find it there. (%s)", uri_name(current(r).uri), (err.? or_else {}).message)
			}
		}, proc(data: rawptr) {run_end((^File_Run)(data), base.cancellation_error())})
	}
}

@(private = "file")
step_done :: proc(r: ^File_Run) {
	base.promise_release(r.read)
	r.read = nil
	r.next += 1
	run_next(r)
}

@(private = "file")
created :: proc(r: ^File_Run, _: platform.File_Stat) {
	uri := current(r).uri
	append(&r.inverse, File_Step{kind = .Delete, uri = base.uri_clone(uri, heap()), use_trash = has_trash(files_in(r), uri)})
	append(&r.created, base.uri_clone(uri, heap()))
	step_done(r)
}

@(private = "file")
restore_contents :: proc(r: ^File_Run) {
	s := current(r)
	then(r, platform.file_service_create_file(files_in(r), s.uri, s.contents, false), created)
}

@(private)
has_trash :: proc(files: ^platform.File_Service, uri: base.Uri) -> bool {
	return platform.file_service_has_capability(files, uri, .Trash)
}

// --- Move and copy

@(private = "file")
check_target :: proc(r: ^File_Run, exists: bool) {
	s := current(r)
	// A new name that only differs in the case finds the file itself
	if !exists || s.kind == .Move && same_uri(s.uri, s.target) {
		move_or_copy(r)
		return
	}
	if !s.overwrite {
		fail(r, "A file or folder with the name '%s' already exists in the destination folder.", uri_name(s.target))
		return
	}
	files := files_in(r)
	both := [2]^base.Promise(Maybe(base.Uri)){platform.file_service_realpath(files, s.uri), platform.file_service_realpath(files, s.target)}
	all := base.promise_all(both[:])
	for p in both do base.promise_release(p)
	then(r, all, proc(r: ^File_Run, paths: []Maybe(base.Uri)) {
		s := current(r)
		source, has_source := paths[0].?
		target, has_target := paths[1].?
		switch {
		case !has_source || !has_target: fail(r, "'%s' cannot be replaced.", uri_name(s.target))
		case same_uri(source, target): fail(r, "'%s' is the same file.", uri_name(s.target))
		case uri_is_inside(source, target): fail(r, "'%s' contains the file that should replace it.", uri_name(s.target))
		case:
			// The deletion is a step of its own, which can be undone too
			removal := File_Step{kind = .Delete, uri = base.uri_clone(s.target, heap()), use_trash = has_trash(files_in(r), s.target)}
			s.overwrite = false
			inject_at(&r.steps, r.next, removal)
			run_next(r)
		}
	})
}

@(private = "file")
move_or_copy :: proc(r: ^File_Run) {
	s := current(r)
	files := files_in(r)
	p := platform.file_service_move(files, s.uri, s.target, false) if s.kind == .Move else platform.file_service_copy(files, s.uri, s.target, false)
	then(r, p, proc(r: ^File_Run, _: platform.File_Stat) {
		s := current(r)
		inverse := File_Step{kind = .Move, uri = base.uri_clone(s.target, heap()), target = base.uri_clone(s.uri, heap())}
		if s.kind == .Copy {
			base.uri_destroy(inverse.target, heap())
			inverse.kind, inverse.target, inverse.use_trash = .Delete, {}, has_trash(files_in(r), s.target)
		}
		append(&r.inverse, inverse)
		append(&r.created, base.uri_clone(s.target, heap()))
		step_done(r)
	})
}

// --- Delete

@(private = "file")
start_delete :: proc(r: ^File_Run, exists: bool) {
	s := current(r)
	if !exists {
		// A link to nothing does not exist for the file service
		if s.uri.scheme != base.SCHEMAS_FILE || disk_kind_of(base.uri_fs_path(s.uri, temp()), false) == .Unknown {
			if s.ignore_missing do step_done(r)
			else do fail(r, "'%s' does not exist any more.", uri_name(s.uri))
			return
		}
		delete_now(r)
		return
	}
	then(r, platform.file_service_stat(files_in(r), s.uri), proc(r: ^File_Run, stat: platform.File_Stat) {
		s := current(r)
		// Small files are kept for an undo. The contents behind a link are not those of the link
		if stat.is_directory || stat.is_symbolic_link || !stat.is_file || stat.size > MAX_UNDO_FILE_SIZE {
			delete_now(r)
			return
		}
		r.read = platform.file_service_read_file(files_in(r), s.uri, {size_limit = i64(MAX_UNDO_FILE_SIZE), atomic = true})
		_ = base.promise_finally(r.read, r, proc(data: rawptr) {
			// A file that cannot be read can still be deleted, just not undone
			r := (^File_Run)(data)
			if operations_in(r) == nil do run_end(r, base.cancellation_error())
			else do delete_now(r)
		}, proc(data: rawptr) {run_end((^File_Run)(data), base.cancellation_error())})
	})
}

@(private = "file")
kept_contents :: proc(r: ^File_Run) -> (contents: []u8, ok: bool) {
	if r.read == nil || r.read.status != .Resolved do return
	return slice.clone(r.read.value.value, heap()), true
}

@(private = "file")
Trashed :: struct {
	path, message: string, // owned
	ok:            bool,
}

@(private = "file")
delete_now :: proc(r: ^File_Run) {
	s := current(r)
	files := files_in(r)
	if !s.use_trash || s.uri.scheme != base.SCHEMAS_FILE {
		then(r, platform.file_service_delete(files, s.uri, {recursive = true, use_trash = s.use_trash}), proc(r: ^File_Run, _: struct{}) {
			uri := current(r).uri
			// A deleted folder does not come back, and the Trash of other systems does not say where the item is
			if contents, ok := kept_contents(r); ok do append(&r.inverse, File_Step{kind = .Restore, uri = base.uri_clone(uri, heap()), contents = contents, has_contents = true})
			step_done(r)
		})
		return
	}
	path := strings.clone(base.uri_fs_path(s.uri, temp()), heap())
	p := base.promise_from_job(rawptr(new_clone(path, heap())), proc(data: rawptr, _: ^base.Job) -> (result: Trashed, err: base.Error) {
		result.path, result.message, result.ok = trash_item((^string)(data)^, heap())
		return
	}, proc(data: rawptr) {
		delete((^string)(data)^, heap())
		free(data, heap())
	}, nil, proc(t: Trashed) {
		delete(t.path, heap())
		delete(t.message, heap())
	})
	then(r, p, proc(r: ^File_Run, t: Trashed) {
		uri := current(r).uri
		if !t.ok {
			fail(r, "Unable to move '%s' to the Trash: %s", uri_name(uri), t.message)
			return
		}
		inverse := File_Step{kind = .Restore, uri = base.uri_clone(uri, heap())}
		if t.path != "" do inverse.target = base.uri_file(t.path, heap())
		inverse.contents, inverse.has_contents = kept_contents(r)
		if t.path != "" || inverse.has_contents do append(&r.inverse, inverse)
		else do step_destroy(inverse)
		// The file service did not do this, but its listeners want to know
		base.fire(&files_in(r).on_did_run_operation, platform.File_Operation_Event{resource = uri, operation = .Delete})
		step_done(r)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Names

// "a.txt" -> "a copy.txt" -> "a copy 2.txt" for "simple", "a.1.txt" -> "a.2.txt" for "smart". In the temp allocator.
increment_file_name :: proc(name: string, is_folder: bool, smart: bool) -> string {
	is_digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}
	number_at_end :: proc(s: string) -> int {
		i := len(s)
		for i > 0 && is_digit(s[i - 1]) do i -= 1
		return i
	}
	MAX :: 1 << 30
	next_number :: proc(digits: string) -> (text: string, ok: bool) {
		if len(digits) == 0 || len(digits) > 10 do return
		n := 0
		for c in digits do n = n * 10 + int(c - '0')
		if n >= MAX do return
		return fmt.tprintf("%0*d", len(digits), n + 1), true
	}
	dot := strings.last_index_byte(name, '.')
	if !smart {
		prefix, extension := name, ""
		if !is_folder && dot > 0 do prefix, extension = name[:dot], name[dot:]
		if strings.has_suffix(prefix, " copy") && len(prefix) > len(" copy") do return fmt.tprintf("%s 2%s", prefix, extension)
		start := number_at_end(prefix)
		if start < len(prefix) && strings.has_suffix(prefix[:start], " copy ") && start > len(" copy ") {
			n := 0
			for c in prefix[start:] do n = min(n * 10 + int(c - '0'), MAX)
			if n == 0 do return fmt.tprintf("%s%s", prefix[:start - 1], extension)
			if n < MAX do return fmt.tprintf("%s%d%s", prefix[:start], n + 1, extension)
		}
		return fmt.tprintf("%s copy%s", prefix, extension)
	}

	is_separator :: proc(c: u8) -> bool {return c == '.' || c == '-' || c == '_'}
	if is_folder {
		if start := number_at_end(name); start < len(name) { // folder.1 -> folder.2
			if next, ok := next_number(name[start:]); ok do return fmt.tprintf("%s%s", name[:start], next)
			return fmt.tprintf("%s.1", name)
		}
		end := 0
		for end < len(name) && is_digit(name[end]) do end += 1
		if next, ok := next_number(name[:end]); ok do return fmt.tprintf("%s%s", next, name[end:]) // 1.folder -> 2.folder
		return fmt.tprintf("%s.1", name)
	}
	// file.1.txt -> file.2.txt: the last number between a separator and a dot
	#reverse for c, i in transmute([]u8)name {
		if c != '.' || i == 0 || !is_digit(name[i - 1]) do continue
		start := number_at_end(name[:i])
		if start == 0 || !is_separator(name[start - 1]) do continue
		if next, ok := next_number(name[start:i]); ok do return fmt.tprintf("%s%s%s", name[:start], next, name[i:])
		return fmt.tprintf("%s.1%s", name[:i], name[i:])
	}
	if dot >= 0 {
		// 1.file.txt -> 2.file.txt, 1.txt -> 2.txt
		for i := 0; i < dot; i += 1 {
			if !is_digit(name[i]) do continue
			end := i
			for end < len(name) && is_digit(name[end]) do end += 1
			if end <= dot && (end == dot || is_separator(name[end])) {
				if next, ok := next_number(name[i:end]); ok do return fmt.tprintf("%s%s%s", name[:i], next, name[end:])
				break
			}
			i = end - 1
		}
		return fmt.tprintf("%s.1%s", name[:dot], name[dot:]) // file.txt -> file.1.txt
	}
	if start := number_at_end(name); start < len(name) { // 123 -> 124
		if next, ok := next_number(name[start:]); ok do return fmt.tprintf("%s%s", name[:start], next)
		return fmt.tprintf("%s.1", name)
	}
	return fmt.tprintf("%s1", name)
}

// Why a name is not allowed, or "". `name` may be a path when folders are to be made as well.
file_name_problem :: proc(name: string) -> string {
	if strings.trim_space(name) == "" do return "A file or folder name must be provided."
	if name[0] == '/' do return "A file or folder name cannot start with a slash."
	rest := strings.trim_right(name, "/")
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." || len(part) > 255 || strings.index_byte(part, 0) >= 0 {
			return fmt.tprintf("The name %s is not valid as a file or folder name. Please choose a different name.", name)
		}
	}
	return ""
}
