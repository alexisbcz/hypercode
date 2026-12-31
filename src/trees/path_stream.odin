// Ported from pierrecomputer/pierre/packages/trees/src/model/pathStream.ts and the stream methods of FileTreeController.ts (Apache-2.0)
// Feeding a tree with paths while it is on screen: ordered path streams, and compact listings that replace a preview at once.
package trees

import "base:runtime"
import "core:strings"
import "hc:base"
import "hc:path_store"

@(private = "file")
COMMIT_PATHS :: 128
@(private = "file")
CHUNK_PATHS :: 4096
@(private = "file")
CHUNK_BYTES :: 256 << 10
@(private = "file")
MAX_DEPTH :: 256

// Reference counted: path_stream_release when the caller no longer needs it; the run itself continues.
Path_Stream :: struct {
	controller: ^File_Tree_Controller, // nil once settled
	done:       ^base.Promise(Path_Stream_Result), // borrowed; resolves in every case, earlier commits remain
	token:      ^base.Cancellation_Token_Source,
	refs:       int,
	allocator:  runtime.Allocator,
	last_path:  string,
	committed:  int,
	settled:    bool,
	// waiting for
	on_chunk:   base.Disposable,
	turn:       u64,
	timer:      base.Timer,
	budget:     Stream_Scroll_Budget,
	// ordered paths
	source:     Path_Source,
	after:      string,
	request:    ^base.Promise(Path_Chunk),
	chunk:      [dynamic]string, // copies, so that the producer may reuse its memory
	chunk_text: []u8,
	offset:     int,
	// compact listing
	is_compact: bool,
	compact:    Compact_Source,
	build:      ^Compact_Build,
	pull:       ^base.Promise(Compact_Chunk),
}

// The tree being built. Owned by the stream, or by a job while one runs.
@(private = "file")
Compact_Build :: struct {
	stream:       ^Path_Stream, // retained while a job runs
	listing:      Compact_Listing,
	loader:       ^path_store.Compact_Loader,
	preview:      path_store.Path_List,
	expanded:     []string,
	chunk:        ^base.Promise(Compact_Chunk), // of the running job
	finish:       bool,
	store:        ^path_store.Path_Store,
	last_path:    string,
	err:          Error,
}

// The staged tree is written by worker threads.
@(private = "file")
build_allocator :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
stream_create :: proc(c: ^File_Tree_Controller) -> ^Path_Stream {
	s := new(Path_Stream, c.allocator)
	s.controller = c
	s.allocator = c.allocator
	s.refs = 2 // the caller and the run
	s.token = base.cancellation_token_source_create()
	s.done = base.promise_create(Path_Stream_Result, proc(value: Path_Stream_Result) {
		delete(value.last_path, runtime.heap_allocator())
		delete(value.message, runtime.heap_allocator())
	})
	s.chunk.allocator = c.allocator
	return s
}

path_stream_release :: proc(s: ^Path_Stream) {
	if s == nil do return
	s.refs -= 1
	if s.refs > 0 do return
	base.promise_release(s.done)
	base.cancellation_token_source_destroy(s.token)
	delete(s.last_path, s.allocator)
	delete(s.after, s.allocator)
	delete(s.chunk)
	delete(s.chunk_text, s.allocator)
	free(s, s.allocator)
}

path_stream_cancel :: proc(s: ^Path_Stream) {
	if !s.settled do finish(s, .Cancelled)
}

// Ends the run. The controller forgets the stream before anybody is told.
@(private = "file")
finish :: proc(s: ^Path_Stream, status: Path_Stream_Status, message := "") {
	if s.settled do return
	s.settled = true
	c := s.controller
	stream_scroll_budget_cancel(&s.budget)
	base.clear_timeout(s.timer)
	base.dispose(&s.on_chunk)
	if c != nil {
		ready_commits_cancel(c.ready_commits, &s.turn)
		if c.path_stream == s {
			c.path_stream = nil
			c.staging_compact = false
		}
	}
	s.controller = nil
	if s.request != nil do base.promise_release(s.request)
	if s.pull != nil do base.promise_release(s.pull)
	s.request, s.pull = nil, nil
	if s.build != nil && s.build.stream == nil do build_destroy(s.build) // else the job frees it
	s.build = nil
	heap := runtime.heap_allocator()
	base.promise_resolve(s.done, Path_Stream_Result{status, s.committed, strings.clone(s.last_path, heap), strings.clone(message, heap)})
	if status != .Complete do base.cancellation_token_source_cancel(s.token)
	path_stream_release(s)
}

@(private = "file")
fail :: proc(s: ^Path_Stream, err: Error) {
	finish(s, .Error, base.get_error_message(err))
	base.error_destroy(err)
}

// The source is called from a microtask, when the controller has registered the run.
@(private = "file")
defer_start :: proc(s: ^Path_Stream, $start: proc(s: ^Path_Stream)) {
	s.refs += 1
	base.queue_microtask(s, proc(data: rawptr) {
		self := cast(^Path_Stream)data
		if !self.settled do start(self)
		path_stream_release(self)
	})
}

// Waits for the scroll budget and then for a turn.
@(private = "file")
wait_turn :: proc(s: ^Path_Stream, $call: proc(s: ^Path_Stream)) {
	take_turn :: proc(data: rawptr) {
		self := cast(^Path_Stream)data
		self.turn = ready_commits_wait(self.controller.ready_commits, "", self, proc(data: rawptr) {
			granted := cast(^Path_Stream)data
			granted.turn = 0
			granted.refs += 1
			call(granted)
			path_stream_release(granted)
		})
	}
	if !stream_scroll_budget_wait(&s.budget, s, take_turn) do take_turn(s)
}

// Ordered paths --------------------------------------------------------------------------------------------------------

// Adds the paths of `source` while the tree stays usable. The tree must have the default sort. Returns a reference.
file_tree_controller_stream_paths :: proc(c: ^File_Tree_Controller, source: Path_Source, options := Path_Stream_Options{}) -> (stream: ^Path_Stream, err: Error) {
	check_can_stream(c) or_return
	if c.options.sort.call != nil do return nil, base.error_create("Ordered path streams require the default sort")
	s := stream_create(c)
	s.source = source
	s.after = strings.clone(options.after, c.allocator)
	s.last_path = strings.clone(options.after, c.allocator)
	c.path_stream = s
	defer_start(s, proc(s: ^Path_Stream) {
		if s.after != "" {
			info, known := path_store.path_store_get_path_info(s.controller.store, s.after, context.temp_allocator)
			if !known || info.path != s.after {
				finish(s, .Error, "Resume path is absent from this tree")
				return
			}
		}
		pull_paths(s)
	})
	return s, nil
}

@(private = "file")
check_can_stream :: proc(c: ^File_Tree_Controller) -> Error {
	if c.destroyed do return base.error_create("FileTree is not active")
	if c.path_stream != nil do return base.error_create("A path stream is already active")
	return nil
}

@(private = "file")
pull_paths :: proc(s: ^Path_Stream) {
	if s.request != nil do base.promise_release(s.request)
	s.request = nil
	request := s.source.next(s.source.data, s.after, base.cancellation_token_source_token(s.token))
	if s.settled {
		base.promise_release(request)
		return
	}
	s.request = request
	s.on_chunk = base.promise_then(request, s, proc(data: rawptr, value: Path_Chunk, err: Error) {
		self := cast(^Path_Stream)data
		self.on_chunk = {}
		if err != nil {
			finish(self, .Error, base.get_error_message(err))
			return
		}
		if value.done {
			finish(self, .Complete)
			return
		}
		if read_err := read_chunk(self, value.paths); read_err != nil {
			fail(self, read_err)
			return
		}
		// Empty chunks yield too.
		wait_turn(self, commit_paths)
	})
}

@(private = "file")
read_chunk :: proc(s: ^Path_Stream, paths: []string) -> Error {
	if len(paths) > CHUNK_PATHS do return base.error_create("Expected a chunk of at most 4096 paths")
	size := 0
	for path in paths do size += len(path)
	if size > CHUNK_BYTES do return base.error_create("Invalid or oversized path chunk")
	delete(s.chunk_text, s.allocator)
	s.chunk_text = make([]u8, size, s.allocator)
	clear(&s.chunk)
	s.offset = 0
	at := 0
	for path in paths {
		copy(s.chunk_text[at:], path)
		append(&s.chunk, string(s.chunk_text[at:at + len(path)]))
		at += len(path)
	}
	return nil
}

@(private = "file")
commit_paths :: proc(s: ^Path_Stream) {
	if len(s.chunk) == 0 {
		pull_paths(s)
		return
	}
	c := s.controller
	// Notifications wait until the writes and their checkpoint agree.
	c.publishing_stream_page = true
	err := path_store.path_store_batch(c.store, s, proc(data: rawptr, store: ^path_store.Path_Store) -> Error {
		self := cast(^Path_Stream)data
		page := self.chunk[self.offset:min(self.offset + COMMIT_PATHS, len(self.chunk))]
		publish(store, page, self.last_path) or_return
		self.committed += len(page)
		self.offset += len(page)
		replace_string(&self.last_path, page[len(page) - 1], self.allocator)
		return nil
	})
	c.publishing_stream_page = false
	switch {
	case s.settled: base.error_destroy(err)
	case err != nil: fail(s, err)
	case s.offset < len(s.chunk): wait_turn(s, commit_paths)
	case: pull_paths(s)
	}
}

// Ordinary batches keep earlier writes after an error, so each commit is checked first against the live store and the names it
// creates itself.
@(private = "file")
publish :: proc(store: ^path_store.Path_Store, paths: []string, after: string) -> Error {
	previous := after
	names := make(map[string]Node_Kind, 2 * len(paths), context.temp_allocator)
	operations := make([]Batch_Operation, len(paths), context.temp_allocator)
	for path, i in paths {
		bare := strings.trim_suffix(path, "/")
		if bare == "" || bare[0] == '/' || strings.has_suffix(bare, "/") || strings.contains(bare, "//") || strings.count(bare, "/") >= MAX_DEPTH {
			return error("Invalid stream path: \"%s\"", path)
		}
		if previous != "" && path_store.compare_paths(previous, path) >= 0 do return error("Out-of-order stream path: \"%s\"", path)
		previous = path
		for end := 0; end < len(bare); {
			slash := strings.index_byte(bare[end:], '/')
			end = len(bare) if slash < 0 else end + slash
			prefix := bare[:end]
			leaf := end == len(bare)
			end += 1
			kind, exists := names[prefix]
			if !exists {
				info: path_store.Path_Info
				info, exists = path_store.path_store_get_path_info(store, prefix, context.temp_allocator)
				kind = info.kind
			}
			if exists && (kind == .File || leaf) do return error("Conflicting stream path: \"%s\"", path)
			names[prefix] = .File if leaf && !is_directory_path(path) else .Directory
		}
		operations[i] = {type = .Add, path = path}
	}
	return path_store.path_store_batch(store, operations)
}

// Compact listings -----------------------------------------------------------------------------------------------------

// Builds the full tree on worker threads and swaps it in at once. The current tree, a small preview, stays usable; any edit of
// it cancels the load. Returns a reference.
file_tree_controller_load_compact_paths :: proc(c: ^File_Tree_Controller, source: Compact_Source, listing: Compact_Listing) -> (stream: ^Path_Stream, err: Error) {
	check_can_stream(c) or_return
	if c.expand_loader != nil do return nil, base.error_create("Disconnect the folder loader before a compact load")
	s := stream_create(c)
	s.is_compact = true
	s.compact = source
	s.build = new(Compact_Build, build_allocator())
	s.build.listing = listing
	c.path_stream = s
	c.staging_compact = true
	defer_start(s, proc(s: ^Path_Stream) {
		if err := build_begin(s); err != nil {
			fail(s, err)
			return
		}
		pull_compact(s)
	})
	return s, nil
}

@(private = "file")
build_begin :: proc(s: ^Path_Stream) -> Error {
	b, o := s.build, &s.controller.options
	allocator := build_allocator()
	b.preview = path_store.path_store_compact_preview(s.controller.store, b.listing, allocator) or_return
	b.expanded = make([]string, len(o.initial_expanded_paths), allocator)
	for path, i in o.initial_expanded_paths do b.expanded[i] = strings.clone(path, allocator)
	b.loader = path_store.compact_loader_create(b.listing, {
		flatten_empty_directories = o.flatten_empty_directories,
		initial_expansion = o.initial_expansion,
		initial_expanded_paths = b.expanded,
	}, allocator) or_return
	return nil
}

@(private = "file")
build_destroy :: proc(b: ^Compact_Build) {
	allocator := build_allocator()
	if b.loader != nil do path_store.compact_loader_destroy(b.loader)
	if b.store != nil do path_store.path_store_destroy(b.store)
	if b.chunk != nil do base.promise_release(b.chunk)
	path_store.path_list_destroy(b.preview, allocator)
	for path in b.expanded do delete(path, allocator)
	delete(b.expanded, allocator)
	delete(b.last_path, allocator)
	base.error_destroy(b.err)
	free(b, allocator)
}

@(private = "file")
pull_compact :: proc(s: ^Path_Stream) {
	request := s.compact.next(s.compact.data, base.cancellation_token_source_token(s.token))
	if s.settled {
		base.promise_release(request)
		return
	}
	s.pull = request
	s.on_chunk = base.promise_then(request, s, proc(data: rawptr, value: Compact_Chunk, err: Error) {
		self := cast(^Path_Stream)data
		self.on_chunk = {}
		if err != nil {
			finish(self, .Error, base.get_error_message(err))
			return
		}
		b := self.build
		b.finish = value.done
		b.chunk = self.pull // the job reads its bytes
		self.pull = nil
		b.stream = self
		self.refs += 1
		base.job_run(b, build_work, build_done)
	})
}

// On a worker thread.
@(private = "file")
build_work :: proc(data: rawptr, job: ^base.Job) {
	b := cast(^Compact_Build)data
	context.allocator = build_allocator()
	if !b.finish {
		b.err = path_store.compact_loader_push(b.loader, b.chunk.value.data)
		return
	}
	b.store, b.last_path, b.err = path_store.compact_loader_finish(b.loader, b.preview.paths)
	if b.err == nil do b.loader = nil // freed by finish
}

@(private = "file")
build_done :: proc(data: rawptr, _: bool) {
	b := cast(^Compact_Build)data
	s := b.stream
	defer path_stream_release(s)
	b.stream = nil
	base.promise_release(b.chunk)
	b.chunk = nil
	switch {
	case s.settled: build_destroy(b)
	case b.err != nil:
		err := b.err
		b.err = nil
		fail(s, err)
	case !b.finish: pull_compact(s)
	case: publish_compact(s)
	}
}

@(private = "file")
publish_compact :: proc(s: ^Path_Stream) {
	c, b := s.controller, s.build
	// The expansion is read now, with hidden descendants and the state that an active search would restore. New folders keep
	// their default.
	directories: base.Js_Set(string)
	base.js_set_init(&directories, context.temp_allocator)
	listed := path_store.path_store_list(c.store, "", context.temp_allocator)
	collect_directories(&directories, listed.paths)
	cursor: base.Js_Map_Cursor
	for path in base.js_set_next(&directories, &cursor) {
		err: Error
		expanded := controller_is_expanded_for_load(c, path)
		staged := path_store.path_store_is_expanded(b.store, path) or_else expanded
		if expanded && !staged do err = path_store.path_store_expand(b.store, path)
		if !expanded && staged do err = path_store.path_store_collapse(b.store, path)
		base.error_destroy(err)
	}
	s.committed = b.listing.path_count - path_store.path_store_get_path_count(c.store)
	replace_string(&s.last_path, b.last_path, s.allocator)
	store, path_count := b.store, b.listing.path_count
	b.store = nil
	finish(s, .Complete)
	controller_replace_store(c, store, path_count, false)
}

// File lookup ----------------------------------------------------------------------------------------------------------

Found_File :: struct {
	path:  string,
	found: bool,
}

@(private)
File_Find :: struct {
	controller: ^File_Tree_Controller,
	search:     ^path_store.File_Search,
	revision:   int,
	promise:    ^base.Promise(Found_File),
	on_cancel:  base.Disposable,
	turn:       u64,
}

// The first file in tree order that matches a query with slashes, found in slices between frames. Rejected when `token` is
// cancelled or the tree changes. Returns a reference.
file_tree_controller_find_first_file :: proc(c: ^File_Tree_Controller, query: string, token: base.Cancellation_Token = nil) -> ^base.Promise(Found_File) {
	if base.cancellation_token_is_cancellation_requested(token) do return base.promise_rejected(Found_File, base.cancellation_error())
	if c.destroyed do return base.promise_rejected(Found_File, base.error_create("Tree changed during file lookup"))
	needle := normalize_search_query(query, context.temp_allocator)
	if needle == "" do return base.promise_resolved(Found_File{})
	f := new(File_Find, c.allocator)
	f.controller = c
	f.search = path_store.file_search_create(c.store, needle, c.allocator)
	f.revision = c.path_revision
	f.promise = base.promise_create(Found_File, proc(value: Found_File) {delete(value.path, runtime.heap_allocator())})
	f.on_cancel = base.cancellation_token_on_cancellation_requested(token, f, proc(data: rawptr, _: struct{}) {
		find_end(cast(^File_Find)data, base.cancellation_error())
	})
	append(&c.finds, f)
	promise := base.promise_retain(f.promise)
	find_step(f)
	return promise
}

@(private = "file")
find_step :: proc(data: rawptr) {
	f := cast(^File_Find)data
	f.turn = 0
	c := f.controller
	if f.revision != c.path_revision {
		find_end(f, base.error_create("Tree changed during file lookup"))
		return
	}
	path, found, done := path_store.file_search_step(f.search, allocator = runtime.heap_allocator())
	if !done {
		f.turn = ready_commits_wait(c.ready_commits, "", f, find_step)
		return
	}
	base.promise_resolve(f.promise, Found_File{path, found})
	find_end(f, nil)
}

@(private)
find_end :: proc(f: ^File_Find, err: Error) {
	c := f.controller
	if err != nil do base.promise_reject(f.promise, err)
	base.dispose(&f.on_cancel)
	ready_commits_cancel(c.ready_commits, &f.turn)
	for other, i in c.finds do if other == f {
		ordered_remove(&c.finds, i)
		break
	}
	path_store.file_search_destroy(f.search)
	base.promise_release(f.promise)
	free(f, c.allocator)
}
