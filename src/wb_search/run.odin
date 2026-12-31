// Written for Hypercode: upstream starts ripgrep.
// A running search. The walk of wb_files lists the files; a few lanes search them. A lane is a chain of short jobs, so that saving a
// file or reading a folder never waits for a search to end. Results arrive after each job.
//
//	run := run_start(query, {data, on_results, on_done})
//	run_cancel(run) // any time before on_done; no callbacks after it
package wb_search

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "hc:base"
import ec "hc:editor_common"
import "hc:wb_files"

Search_Outcome :: struct {
	limit_hit:     bool, // there are more matches than the setting allows
	too_expensive: int, // files in which the regular expression was given up
	gave_up:       bool, // so many of them that the search ended
	too_large:     int, // files over the size limit
	unreadable:    int, // files and folders
	files:         int, // that were searched
	milliseconds:  f64,
}

@(private)
Run_Listener :: struct {
	data:       rawptr,
	on_results: proc(data: rawptr, files: []^File_Matches), // takes over the files, not the slice
	on_done:    proc(data: rawptr, outcome: Search_Outcome), // the run is gone after it
}

@(private = "file")
Run_Item :: struct {
	root: int, // -1: `path` is absolute, -2: the key of a document
	path: string, // in the batch, or in the query
}

// Several items share the memory of a batch.
@(private = "file")
Run_Batch :: struct {
	batch: ^wb_files.File_Batch, // nil for a list
	list:  []Run_Item, // owned
	next:  int,
}

@(private)
Search_Run :: struct {
	query:     ^Search_Query, // owned
	listener:  Run_Listener,
	started:   time.Tick,
	walk:      ^wb_files.File_Walk, // main thread
	root:      int, // of the walk
	lanes:     [MAX_LANES]Lane,
	is_silent: bool, // cancelled by the user, main thread
	outcome:   Search_Outcome, // main thread

	stop:      bool, // atomic
	remaining: i64, // atomic: matches
	limit_hit: bool, // atomic
	expensive: i64, // atomic: files

	mutex:     sync.Mutex, // for the next ones
	batches:   [dynamic]Run_Batch, // the last one is worked on
	visited:   map[string]bool, // documents that were found on disk; keys of the query
	has_kick:  bool,
}

@(private = "file")
MAX_LANES :: 8
@(private = "file")
SLICE :: 25 * time.Millisecond
@(private = "file")
MAX_EXPENSIVE :: 40
@(private = "file")
KEPT_BUFFER :: 4 << 20

@(private = "file")
Lane :: struct {
	run:       ^Search_Run,
	is_active: bool, // main thread
	is_ready:  bool,
	scanner:   Scanner,
	bytes:     [dynamic]u8,
	results:   [dynamic]^File_Matches, // of one job
	files, too_large, unreadable, too_expensive: int, // of one job
}

@(private)
run_start :: proc(query: ^Search_Query, listener: Run_Listener) -> ^Search_Run {
	h := heap()
	r := new(Search_Run, h)
	r.query, r.listener, r.started = query, listener, time.tick_now()
	r.remaining = query.max_results
	r.batches.allocator, r.visited.allocator = h, h
	for &lane in r.lanes do lane.run = r

	items := make([dynamic]Run_Item, h)
	for path in query.files do append(&items, Run_Item{-1, path})
	for key, d in query.documents do if d.is_alone do append(&items, Run_Item{-2, key})
	if len(items) > 0 do append(&r.batches, Run_Batch{list = items[:]})
	else do delete(items)
	// Never inside of this call: the caller does not have the run yet
	r.has_kick = true
	r.root = -1
	next_walk(r)
	base.main_queue_post(r, on_kick)
	return r
}

// Main thread. The memory goes when the threads have noticed.
@(private)
run_cancel :: proc(r: ^Search_Run) {
	if r == nil do return
	r.is_silent = true
	stop(r)
}

@(private = "file")
stop :: proc(r: ^Search_Run) {
	intrinsics.atomic_store(&r.stop, true)
	if r.walk != nil do wb_files.file_walk_cancel(r.walk)
}

// One root after the other: each has its own settings.
@(private = "file")
next_walk :: proc(r: ^Search_Run) {
	r.root += 1
	if r.root >= len(r.query.roots) || intrinsics.atomic_load(&r.stop) do return
	root := &r.query.roots[r.root]
	starts := root.starts[:] if len(root.starts) > 0 else nil
	roots := [1]wb_files.File_Walk_Root{{path = root.path, excludes = root.excludes, starts = starts}}
	r.walk = wb_files.file_walk_start({
		roots = roots[:],
		use_ignore_files = root.use_ignore_files,
		use_parent_ignore_files = root.use_parent_ignore_files,
		global_ignore_file = wb_files.file_walk_default_global_ignore_file(context.temp_allocator) if root.use_global_ignore_files else "",
		ignore_case = root.ignore_case,
		follow_symlinks = root.follow_symlinks,
		batch_size = 512,
		threads = clamp(os.get_processor_core_count() / 4, 1, 3),
	}, {
		data = r,
		on_worker_batch = on_batch,
		done = proc(data: rawptr, result: wb_files.File_Walk_Result) {
			r := cast(^Search_Run)data
			r.walk = nil
			r.outcome.unreadable += result.unreadable
			next_walk(r)
			start_lanes(r)
		},
	})
}

@(private = "file")
on_batch :: proc(data: rawptr, batch: ^wb_files.File_Batch, _: ^base.Job) {
	r := cast(^Search_Run)data
	batch.root = r.root // the walk knows only one; `root` changes when it is over
	sync.mutex_lock(&r.mutex)
	append(&r.batches, Run_Batch{batch = batch})
	kick := !r.has_kick
	r.has_kick = true
	sync.mutex_unlock(&r.mutex)
	// The walk ends after this on the main thread, so the run is still there
	if kick do base.main_queue_post(r, on_kick)
}

@(private = "file")
on_kick :: proc(data: rawptr) {
	r := cast(^Search_Run)data
	sync.mutex_lock(&r.mutex)
	r.has_kick = false
	sync.mutex_unlock(&r.mutex)
	start_lanes(r)
}

// Main thread: gives work to idle lanes, or ends the run.
@(private = "file")
start_lanes :: proc(r: ^Search_Run) {
	sync.mutex_lock(&r.mutex)
	waiting := 0
	for b in r.batches do waiting += (len(b.batch.files) if b.batch != nil else len(b.list)) - b.next
	has_kick := r.has_kick
	sync.mutex_unlock(&r.mutex)
	if intrinsics.atomic_load(&r.stop) do waiting = 0

	// Leaves threads for the walk and for others
	count := clamp(os.get_processor_core_count() - 4, 1, MAX_LANES)
	active := 0
	for &lane in r.lanes[:count] {
		// A lane takes a while to start: not for a handful of files
		if !lane.is_active && waiting > active * 16 {
			lane.is_active = true
			base.job_run(&lane, lane_work, lane_done)
		}
		if lane.is_active do active += 1
	}
	if active > 0 || has_kick || r.walk != nil || r.root < len(r.query.roots) && !intrinsics.atomic_load(&r.stop) do return
	finish(r)
}

@(private = "file")
lane_done :: proc(data: rawptr, _: bool) {
	lane := cast(^Lane)data
	r := lane.run
	lane.is_active = false
	r.outcome.files += lane.files
	r.outcome.too_large += lane.too_large
	r.outcome.unreadable += lane.unreadable
	r.outcome.too_expensive += lane.too_expensive
	lane.files, lane.too_large, lane.unreadable, lane.too_expensive = 0, 0, 0, 0
	if r.is_silent {
		for f in lane.results do file_matches_destroy(f)
		clear(&lane.results)
	} else if len(lane.results) > 0 {
		files := make([]^File_Matches, len(lane.results), context.temp_allocator)
		copy(files, lane.results[:])
		clear(&lane.results)
		r.listener.on_results(r.listener.data, files) // may cancel
	}
	if intrinsics.atomic_load(&r.stop) && r.walk != nil do wb_files.file_walk_cancel(r.walk)
	start_lanes(r)
}

@(private = "file")
finish :: proc(r: ^Search_Run) {
	r.outcome.limit_hit = r.limit_hit
	r.outcome.gave_up = r.expensive >= MAX_EXPENSIVE
	r.outcome.milliseconds = time.duration_milliseconds(time.tick_since(r.started))
	if !r.is_silent do r.listener.on_done(r.listener.data, r.outcome)
	for &lane in r.lanes {
		if lane.is_ready do scanner_destroy(&lane.scanner)
		delete(lane.bytes)
		delete(lane.results)
	}
	for b in r.batches {
		wb_files.file_batch_destroy(b.batch)
		delete(b.list, heap())
	}
	delete(r.batches)
	delete(r.visited)
	query_destroy(r.query)
	free(r, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// On the threads

// A few files at once. `memory` holds their paths.
@(private = "file")
Taken :: struct {
	items: [32]Run_Item,
	count: int,
	memory: strings.Builder,
}

@(private = "file")
take :: proc(r: ^Search_Run, t: ^Taken) {
	t.count = 0
	t.memory = strings.builder_make(0, 4096, context.temp_allocator)
	starts: [len(t.items)]int
	sync.mutex_lock(&r.mutex)
	for t.count < len(t.items) && len(r.batches) > 0 {
		b := &r.batches[len(r.batches) - 1]
		size := len(b.batch.files) if b.batch != nil else len(b.list)
		if b.next >= size {
			wb_files.file_batch_destroy(b.batch)
			delete(b.list, heap())
			pop(&r.batches)
			continue
		}
		if b.batch != nil {
			// The batch may be gone before the file is searched
			starts[t.count] = len(t.memory.buf)
			strings.write_string(&t.memory, wb_files.file_batch_path(b.batch, b.next))
			t.items[t.count] = {b.batch.root, ""}
		} else {
			t.items[t.count] = b.list[b.next]
		}
		b.next += 1
		t.count += 1
	}
	sync.mutex_unlock(&r.mutex)
	end := len(t.memory.buf)
	text := strings.to_string(t.memory)
	#reverse for &item, i in t.items[:t.count] do if item.root >= 0 {
		item.path = text[starts[i]:end]
		end = starts[i]
	}
}

@(private = "file")
lane_work :: proc(data: rawptr, _: ^base.Job) {
	lane := cast(^Lane)data
	r := lane.run
	if !lane.is_ready {
		lane.is_ready = true
		scanner_init(&lane.scanner, r.query.pattern, &r.stop)
		lane.bytes.allocator, lane.results.allocator = heap(), heap()
	}
	started := time.tick_now()
	for {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		taken: Taken
		take(r, &taken)
		if taken.count == 0 do break
		for item in taken.items[:taken.count] {
			if intrinsics.atomic_load(&r.stop) do return
			search_item(lane, item)
		}
		if time.tick_since(started) > SLICE do break
	}
	// One huge file must not hold its memory for the rest of the search
	if cap(lane.bytes) > KEPT_BUFFER do shrink_buffer(&lane.bytes)
	if cap(lane.scanner.clean) > KEPT_BUFFER do shrink_buffer(&lane.scanner.clean)
	if cap(lane.scanner.units) > KEPT_BUFFER do shrink_buffer(&lane.scanner.units)
}

@(private = "file")
shrink_buffer :: proc(buffer: ^[dynamic]$T) {
	clear(buffer)
	shrink(buffer, 0)
}

@(private = "file")
search_item :: proc(lane: ^Lane, item: Run_Item) {
	r := lane.run
	q := r.query
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	path := item.path
	if item.root >= 0 {
		root := &q.roots[item.root]
		if !query_accepts_file(q, root, item.path) do return
		path = strings.concatenate({root.path, "" if root.path == "/" else "/", item.path}, context.temp_allocator)
	}

	// The text of an editor wins over the disk
	if len(q.documents) > 0 {
		key := item.path if item.root == -2 else document_key(path)
		if d, ok := q.documents[key]; ok {
			sync.mutex_lock(&r.mutex)
			is_known := r.visited[key]
			for own_key in q.documents do if own_key == key do r.visited[own_key] = true
			sync.mutex_unlock(&r.mutex)
			if !is_known do search_bytes(lane, d.path, transmute([]u8)d.text, 0)
			return
		}
	}

	status, modified := read_file(path, &lane.bytes, q.max_file_size)
	switch status {
	case .Skipped: return
	case .Failed:
		lane.unreadable += 1
		return
	case .Too_Large:
		lane.too_large += 1
		return
	case .Ok:
	}
	text, is_text := decode_file(lane.bytes[:])
	if !is_text do return
	search_bytes(lane, path, scanner_normalize(&lane.scanner, text), modified)
}

// UTF-8 without a byte order mark. The result may be in the temp allocator. false: a binary file.
@(private)
decode_file :: proc(bytes: []u8) -> (text: []u8, ok: bool) {
	encoding, found, is_binary := ec.detect_text_file_encoding(bytes[:min(len(bytes), 512)])
	if is_binary do return nil, false
	if !found do encoding = .Utf8
	switch encoding {
	case .Utf8, .Utf8_With_Bom:
		text = bytes[3:] if encoding == .Utf8_With_Bom else bytes
		return text, byte_find(text[:min(len(text), 64 * 1024)], 0) < 0
	case .Utf16_Le, .Utf16_Be:
		units := make([]u16, len(bytes) / 2, context.temp_allocator)
		high, low := 1, 0
		if encoding == .Utf16_Be do high, low = 0, 1
		for &u, i in units do u = u16(bytes[2 * i + high]) << 8 | u16(bytes[2 * i + low])
		if len(units) > 0 && units[0] == 0xfeff do units = units[1:]
		return transmute([]u8)base.utf16_to_string(string16(units), context.temp_allocator), true
	}
	return nil, false
}

@(private = "file")
search_bytes :: proc(lane: ^Lane, path: string, text: []u8, modified: i64) {
	r := lane.run
	lane.files += 1
	// Most files have no match and get by without any memory
	n := &r.query.pattern.needle
	if len(n.bytes) > 0 && needle_find(text, n) < 0 do return
	f := file_matches_create(path)
	f.modified = modified
	status := scan_text(&lane.scanner, text, {context_lines = r.query.context_lines, remaining = &r.remaining}, f)
	switch status {
	case .Done, .Cancelled:
	case .Limit_Hit:
		intrinsics.atomic_store(&r.limit_hit, true)
		intrinsics.atomic_store(&r.stop, true) // the walk is told on the main thread
	case .Too_Expensive:
		lane.too_expensive += 1
		if intrinsics.atomic_add(&r.expensive, 1) + 1 >= MAX_EXPENSIVE do intrinsics.atomic_store(&r.stop, true)
	}
	if len(f.matches) == 0 && !f.too_expensive {
		file_matches_destroy(f)
		return
	}
	append(&lane.results, f)
}
