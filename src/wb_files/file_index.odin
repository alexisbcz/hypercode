// Written for Hypercode; behaviour follows vscode/src/vs/workbench/services/search/node/rawSearchService.ts and fileSearch.ts (MIT)
// All files of the workspace in memory, so that quick open answers while the user types. The watcher keeps it up to date.
package wb_files

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/info"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
UPDATE_DELAY :: 200 // ms
@(private = "file")
MAX_CHANGES :: 2000 // with more it is faster to start again
@(private = "file")
SMALL_SEGMENT :: 256
@(private = "file")
MAX_SMALL_SEGMENTS :: 64

// A part of the files of one folder. Only `dead` changes.
@(private)
Index_Segment :: struct {
	refs:   int, // main thread
	folder: int,
	batch:  ^File_Batch,
	masks:  []u64, // the characters of each path; see text_mask
	dead:   []u8, // atomic; the file is gone
}

@(private)
Index_Folder :: struct {
	uri:   base.Uri, // owned
	path:  string, // owned
	label: string16, // owned; before the folder of a file when there are several workspace folders, else ""
}

// Counted, because a query may outlast a change of the workspace.
@(private)
Index_Folders :: struct {
	refs: int,
	list: []Index_Folder,
}

File_Index :: struct {
	w:              ^wb.Workbench,
	store:          base.Disposable_Store,
	folders:        ^Index_Folders,
	segments:       [dynamic]^Index_Segment,
	next:           [dynamic]^Index_Segment, // while it is built again
	walk:           ^File_Walk,
	building:       bool, // the walk is over all files
	updating:       bool,
	stale:          bool, // has to be built again
	generation:     int, // of the folders and rules
	changed:        map[string]struct{}, // absolute paths that came or went
	timer:          base.Timer,
	is_complete:    bool, // built at least once
	waiting:        [dynamic]^Index_Query,
	on_did_change:  base.Emitter(struct{}),
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

file_index_create :: proc(w: ^wb.Workbench) -> ^File_Index {
	x := new(File_Index, heap())
	x.w = w
	for list in ([?]^[dynamic]^Index_Segment{&x.segments, &x.next}) do list.allocator = heap()
	x.waiting.allocator, x.changed.allocator = heap(), heap()
	base.store_add(&x.store, base.subscribe(&w.services.files.on_did_files_change, x, on_files_change))
	base.store_add(&x.store, base.subscribe(&w.workspace_info.service.on_did_change_workspace_folders, x, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		file_index_rebuild((^File_Index)(data), true)
	}))
	base.store_add(&x.store, base.subscribe(&w.services.configuration.on_did_change_configuration, x, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, "files.exclude", "search.exclude", "search.useIgnoreFiles", "search.useParentIgnoreFiles", "search.useGlobalIgnoreFiles", "search.followSymlinks") {
			file_index_rebuild((^File_Index)(data))
		}
	}))
	file_index_rebuild(x, true)
	return x
}

file_index_destroy :: proc(x: ^File_Index) {
	if x == nil do return
	context.allocator = heap()
	base.store_destroy(&x.store)
	wb.sh_clear_timer(&x.timer)
	stop_walk(x)
	for q in x.waiting do query_finish(q, base.cancellation_error())
	delete(x.waiting)
	segments_clear(&x.segments)
	segments_clear(&x.next)
	delete(x.segments)
	delete(x.next)
	for path in x.changed do delete(path)
	delete(x.changed)
	folders_release(x.folders)
	base.emitter_destroy(&x.on_did_change)
	free(x)
}

@(private = "file")
folders_release :: proc(f: ^Index_Folders) {
	if f == nil do return
	f.refs -= 1
	if f.refs > 0 do return
	for folder in f.list {
		base.uri_destroy(folder.uri, heap())
		delete(folder.path, heap())
		delete(transmute([]u16)folder.label, heap())
	}
	delete(f.list, heap())
	free(f, heap())
}

@(private = "file")
segment_release :: proc(s: ^Index_Segment) {
	s.refs -= 1
	if s.refs > 0 do return
	file_batch_destroy(s.batch)
	delete(s.masks, heap())
	delete(s.dead, heap())
	free(s, heap())
}

@(private = "file")
segments_clear :: proc(list: ^[dynamic]^Index_Segment) {
	for s in list do segment_release(s)
	clear(list)
}

// Letters, digits and common punctuation have a bit each. All other characters share the last one.
@(private = "file")
text_mask :: proc "contextless" (text: $T/[]$U) -> (mask: u64) {
	for c in text {
		switch c {
		case 'a' ..= 'z': mask |= 1 << u64(c - 'a')
		case 'A' ..= 'Z': mask |= 1 << u64(c - 'A')
		case '0' ..= '9': mask |= 1 << u64(26 + c - '0')
		case '.': mask |= 1 << 36
		case '_': mask |= 1 << 37
		case '-': mask |= 1 << 38
		case ' ': mask |= 1 << 39
		case '/', '\\': mask |= 1 << 40
		case: mask |= 1 << 63
		}
	}
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Building

@(private = "file")
Walk_Data :: struct {
	index:      ^File_Index, // nil when the walk is not wanted any more; main thread
	is_update:  bool,
	found:      [dynamic]^Index_Segment, // of an update
}

@(private = "file")
current: map[^File_Walk]^Walk_Data // main thread

@(private = "file")
stop_walk :: proc(x: ^File_Index) {
	if x.walk == nil do return
	current[x.walk].index = nil
	file_walk_cancel(x.walk)
	x.walk = nil
	x.building = false
}

// Starts from nothing; the old files stay until the new ones are complete, unless the folders are others.
file_index_rebuild :: proc(x: ^File_Index, folders_changed := false) {
	if folders_changed {
		stop_walk(x)
		segments_clear(&x.segments)
		x.is_complete = false
		old := x.folders
		x.folders = new(Index_Folders, heap())
		x.folders.refs = 1
		x.folders.list = make([]Index_Folder, len(x.w.workspace.folders), heap())
		for f, i in x.w.workspace.folders {
			label := base.string_to_utf16(f.name, heap()) if len(x.w.workspace.folders) > 1 else ""
			x.folders.list[i] = {base.uri_clone(f.uri, heap()), base.uri_fs_path(f.uri, heap()), label}
		}
		folders_release(old)
	}
	x.stale = true
	x.generation += 1
	next_step(x)
}

@(private = "file")
next_step :: proc(x: ^File_Index) {
	if x.updating do return
	if x.stale {
		stop_walk(x)
		x.stale, x.building = false, true
		segments_clear(&x.next)
		for path in x.changed do delete(path, heap())
		clear(&x.changed)
		start_walk(x, nil)
		return
	}
	if x.walk == nil && len(x.changed) > 0 && x.timer == 0 do x.timer = base.set_timeout(UPDATE_DELAY, x, proc(data: rawptr) {
		x := (^File_Index)(data)
		x.timer = 0
		if !x.updating && x.walk == nil do apply_changes(x)
	})
}

@(private = "file")
start_walk :: proc(x: ^File_Index, starts: [][]string) {
	w := x.w
	roots := make([dynamic]File_Walk_Root, context.temp_allocator)
	batch_folders := make([dynamic]int, context.temp_allocator)
	flag :: proc(w: ^wb.Workbench, key: string, default: bool, folder: base.Uri) -> bool {
		return platform.configuration_service_get_bool(w.services.configuration, key, default, {resource = folder})
	}
	options := File_Walk_Options{follow_symlinks = true}
	has_options := false
	for folder, i in x.folders.list {
		root := File_Walk_Root{path = folder.path}
		// An empty root keeps the numbers of the folders and the roots equal
		@(static, rodata) none: [1]string
		root.starts = none[:0]
		if folder.uri.scheme == base.SCHEMAS_FILE {
			root.excludes = exclude_rules_for_folder(w, folder.uri, "files.exclude", "search.exclude")
			root.starts = nil if starts == nil else starts[i]
			if starts != nil && root.starts == nil do root.starts = none[:0]
			// These settings are read for the first folder; they hardly differ
			if !has_options {
				has_options = true
				options.use_ignore_files = flag(w, "search.useIgnoreFiles", true, folder.uri)
				options.use_parent_ignore_files = flag(w, "search.useParentIgnoreFiles", false, folder.uri)
				options.follow_symlinks = flag(w, "search.followSymlinks", true, folder.uri)
				options.ignore_case = !platform.file_service_has_capability(w.services.files, folder.uri, .Path_Case_Sensitive)
				if flag(w, "search.useGlobalIgnoreFiles", false, folder.uri) do options.global_ignore_file = file_walk_default_global_ignore_file(context.temp_allocator)
			}
		}
		append(&roots, root)
	}
	options.roots = roots[:]
	d := new(Walk_Data, heap())
	d.index, d.is_update, d.found.allocator = x, starts != nil, heap()
	x.walk = file_walk_start(options, {d, nil, on_worker_batch, on_walk_done})
	if current == nil do current = make(map[^File_Walk]^Walk_Data, heap())
	current[x.walk] = d
	for root in roots do exclude_rules_release(root.excludes)
}

@(private = "file")
on_worker_batch :: proc(data: rawptr, b: ^File_Batch, job: ^base.Job) {
	s := new(Index_Segment, heap())
	s.refs, s.folder, s.batch = 1, b.root, b
	s.masks = make([]u64, len(b.files), heap())
	s.dead = make([]u8, len(b.files), heap())
	for i in 0 ..< len(b.files) do s.masks[i] = text_mask(transmute([]u8)file_batch_path(b, i))
	Message :: struct {
		d: ^Walk_Data,
		s: ^Index_Segment,
	}
	base.main_queue_post(new_clone(Message{(^Walk_Data)(data), s}, heap()), proc(data: rawptr) {
		m := (^Message)(data)
		x := m.d.index
		switch {
		case x == nil: segment_release(m.s)
		case m.d.is_update: append(&m.d.found, m.s)
		case x.is_complete: append(&x.next, m.s)
		case: append(&x.segments, m.s)
		}
		free(m, heap())
	})
}

@(private = "file")
on_walk_done :: proc(data: rawptr, _: File_Walk_Result) {
	d := (^Walk_Data)(data)
	for walk, other in current do if other == d {
		delete_key(&current, walk)
		break
	}
	x := d.index
	if x == nil {
		for s in d.found do segment_release(s)
	} else {
		x.walk = nil
		if d.is_update {
			append(&x.segments, ..d.found[:])
			merge_small_segments(x)
		} else {
			if x.is_complete {
				segments_clear(&x.segments)
				x.segments, x.next = x.next, x.segments
			}
			x.building, x.is_complete = false, true
			for len(x.waiting) > 0 do query_start(pop(&x.waiting))
		}
		base.fire(&x.on_did_change, struct{}{})
		next_step(x)
	}
	delete(d.found)
	free(d, heap())
}

// Each update adds one, and a query would look at thousands of them after a while.
@(private = "file")
merge_small_segments :: proc(x: ^File_Index) {
	small := make([dynamic]^Index_Segment, context.temp_allocator)
	for s in x.segments do if len(s.batch.files) < SMALL_SEGMENT do append(&small, s)
	if len(small) < MAX_SMALL_SEGMENTS do return
	slice.stable_sort_by(small[:], proc(a, b: ^Index_Segment) -> bool {return a.folder < b.folder})
	merged := make([dynamic]^Index_Segment, context.temp_allocator)
	for start := 0; start < len(small); {
		end := start
		for end < len(small) && small[end].folder == small[start].folder do end += 1
		text := make([dynamic]u8, heap())
		files := make([dynamic]File_Walk_Entry, heap())
		masks := make([dynamic]u64, heap())
		for s in small[start:end] do for e, i in s.batch.files {
			if intrinsics.atomic_load(&s.dead[i]) != 0 do continue
			append(&files, File_Walk_Entry{u32(len(text)), e.length, e.name_start})
			append(&masks, s.masks[i])
			append(&text, file_batch_path(s.batch, i))
		}
		m := new(Index_Segment, heap())
		m.refs, m.folder = 1, small[start].folder
		m.batch = new_clone(File_Batch{m.folder, text[:], files[:]}, heap())
		m.masks = masks[:]
		m.dead = make([]u8, len(files), heap())
		append(&merged, m)
		start = end
	}
	kept := 0
	for s in x.segments {
		if len(s.batch.files) < SMALL_SEGMENT do segment_release(s)
		else {
			x.segments[kept] = s
			kept += 1
		}
	}
	resize(&x.segments, kept)
	append(&x.segments, ..merged[:])
}

// ---------------------------------------------------------------------------------------------------------------------
// Changes on the disk

@(private = "file")
on_files_change :: proc(data: rawptr, e: ^platform.File_Changes_Event) {
	x := (^File_Index)(data)
	rules_changed := false
	for list, k in ([?][]base.Uri{e.added, e.deleted, e.updated}) do for uri in list {
		if uri.scheme != base.SCHEMAS_FILE do continue
		inside := false
		for f in x.folders.list do inside ||= base.ext_uri_is_equal_or_parent(base.EXT_URI_BIASED_IGNORE_PATH_CASE, uri, f.uri)
		if !inside do continue
		name := uri.path[strings.last_index_byte(uri.path, '/') + 1:]
		if name == ".gitignore" || name == ".ignore" do rules_changed = true
		if k == 2 || x.stale do continue // the content does not matter
		path := base.uri_fs_path(uri, context.temp_allocator)
		if path not_in x.changed do x.changed[strings.clone(path, heap())] = {}
	}
	if rules_changed || len(x.changed) > MAX_CHANGES do file_index_rebuild(x)
	else do next_step(x)
}

@(private = "file")
Update :: struct {
	index:      ^File_Index, // nil after its end; main thread
	segments:   []^Index_Segment, // retained
	folders:    ^Index_Folders, // retained
	gone:       []map[string]struct{}, // of each folder, relative and in lower case; what is below them is gone as well
	starts:     [][]string, // of each folder; what exists of them comes back
	generation: int,
}

@(private = "file")
updates: [dynamic]^Update // main thread

// First everything at the changed paths dies, then a walk adds what is there now.
@(private = "file")
apply_changes :: proc(x: ^File_Index) {
	context.allocator = heap()
	u := new(Update)
	u.index, u.generation, u.folders = x, x.generation, x.folders
	u.folders.refs += 1
	count := len(x.folders.list)
	u.gone = make([]map[string]struct{}, count)
	u.starts = make([][]string, count)
	for f, i in x.folders.list {
		starts := make([dynamic]string)
		for path in x.changed {
			if len(path) <= len(f.path) || path[len(f.path)] != '/' || !strings.equal_fold(path[:len(f.path)], f.path) do continue
			relative := path[len(f.path) + 1:]
			// A folder that came with its files is reported once for each of them
			covered := false
			for k in 0 ..< len(relative) do if relative[k] == '/' && strings.concatenate({f.path, "/", relative[:k]}, context.temp_allocator) in x.changed do covered = true
			if covered do continue
			u.gone[i][strings.to_lower(relative)] = {}
			append(&starts, strings.clone(relative))
		}
		u.starts[i] = starts[:]
	}
	for path in x.changed do delete(path)
	clear(&x.changed)
	u.segments = slice.clone(x.segments[:])
	for s in u.segments do s.refs += 1
	x.updating = true
	append(&updates, u)

	base.job_run(u, proc(data: rawptr, job: ^base.Job) {
		u := (^Update)(data)
		for s in u.segments {
			gone := u.gone[s.folder]
			if len(gone) == 0 do continue
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			for i in 0 ..< len(s.batch.files) {
				runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
				path := strings.to_lower(file_batch_path(s.batch, i), context.temp_allocator)
				for k in 1 ..= len(path) do if (k == len(path) || path[k] == '/') && path[:k] in gone {
					intrinsics.atomic_store(&s.dead[i], 1)
					break
				}
			}
		}
	}, proc(data: rawptr, _: bool) {
		context.allocator = heap()
		u := (^Update)(data)
		if x := u.index; x != nil {
			x.updating = false
			if x.generation == u.generation && x.walk == nil do start_walk(x, u.starts)
			else do next_step(x)
		}
		for other, i in updates do if other == u {
			unordered_remove(&updates, i)
			break
		}
		for s in u.segments do segment_release(s)
		delete(u.segments)
		for &gone in u.gone {
			for path in gone do delete(path)
			delete(gone)
		}
		delete(u.gone)
		for starts in u.starts {
			for start in starts do delete(start)
			delete(starts)
		}
		delete(u.starts)
		folders_release(u.folders)
		free(u)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Queries

Index_Result :: struct {
	resource:    base.Uri,
	label:       string16,
	description: string16, // the folder, with the name of the workspace folder when there are several
	path:        string16, // what the user might type; for the scorer
}

// The best files, best first.
Index_Results :: struct {
	list:       []Index_Result,
	matches:    int, // all of them
	incomplete: bool, // the index was still being built
	arena:      runtime.Arena,
}

index_results_destroy :: proc(r: ^Index_Results) {
	if r == nil do return
	runtime.arena_destroy(&r.arena)
	free(r, heap())
}

@(private = "file")
Candidate :: struct {
	rank:    Item_Rank,
	segment: int,
	entry:   int,
}

@(private)
Index_Query :: struct {
	index:       ^File_Index, // only while waiting
	text:        string16, // owned
	query:       base.Prepared_Query,
	limit:       int,
	folders:     ^Index_Folders, // retained
	folder_masks: []u64,
	segments:    []^Index_Segment, // retained
	incomplete:  bool,
	next:        int, // atomic; the next segment to score
	matches:     int, // atomic
	open:        int, // jobs, main thread
	jobs:        [dynamic]base.Job_Id,
	mutex:       sync.Mutex,
	best:        [dynamic]Candidate, // of all jobs
	promise:     ^base.Promise(^Index_Results),
	timer:       base.Timer,
	cancelled:   bool,
	on_cancel:   base.Disposable,
	started:     bool,
}

// Main thread. The best `limit` files for what the user typed. While the index is being built for the first time this waits, but not longer
// than `patience` ms. The results belong to the promise.
file_index_query :: proc(x: ^File_Index, text: string16, limit: int, token: base.Cancellation_Token = nil, patience: f64 = 1000) -> ^base.Promise(^Index_Results) {
	q := new(Index_Query, heap())
	q.index, q.limit = x, limit
	q.query = base.prepare_query(text, heap())
	q.jobs.allocator, q.best.allocator = heap(), heap()
	q.promise = base.promise_create(^Index_Results, index_results_destroy)
	out := base.promise_retain(q.promise)
	if base.cancellation_token_is_cancellation_requested(token) {
		query_finish(q, base.cancellation_error())
		return out
	}
	q.on_cancel = base.cancellation_token_on_cancellation_requested(token, q, proc(data: rawptr, _: struct{}) {
		q := (^Index_Query)(data)
		q.cancelled = true
		if q.started {
			for id in q.jobs do base.job_cancel(id)
			return // the last job cleans up
		}
		for other, i in q.index.waiting do if other == q {
			unordered_remove(&q.index.waiting, i)
			break
		}
		query_finish(q, base.cancellation_error())
	})
	if x.is_complete || patience <= 0 {
		query_start(q)
	} else {
		append(&x.waiting, q)
		q.timer = base.set_timeout(patience, q, proc(data: rawptr) {
			q := (^Index_Query)(data)
			q.timer = 0
			for other, i in q.index.waiting do if other == q {
				unordered_remove(&q.index.waiting, i)
				break
			}
			query_start(q)
		})
	}
	return out
}

@(private = "file")
query_start :: proc(q: ^Index_Query) {
	x := q.index
	wb.sh_clear_timer(&q.timer)
	q.started = true
	q.incomplete = !x.is_complete
	q.index = nil
	q.folders = x.folders
	q.folders.refs += 1
	q.folder_masks = make([]u64, len(q.folders.list), heap())
	for f, i in q.folders.list do q.folder_masks[i] = text_mask(transmute([]u16)f.label) | 1 << 40
	q.segments = slice.clone(x.segments[:], heap())
	for s in q.segments do s.refs += 1
	_, logical, _ := info.cpu_core_count()
	q.open = clamp(len(q.segments), 1, clamp(logical - 2, 1, 8))
	for _ in 0 ..< q.open do append(&q.jobs, base.job_run(q, query_work, proc(data: rawptr, _: bool) {
		q := (^Index_Query)(data)
		q.open -= 1
		if q.open == 0 do query_finish(q, base.cancellation_error() if q.cancelled else nil)
	}))
}

// The label, folder and path of an entry as UTF-16, in buffers of the caller.
@(private = "file")
entry_scorable :: proc(path: string, name_start: int, folder_label: string16, buffer: ^[dynamic]u16) -> Scorable {
	clear(buffer)
	append(buffer, ..transmute([]u16)folder_label)
	if len(folder_label) > 0 && name_start > 0 do append(buffer, ' ', 0x2022, ' ')
	path_start := len(buffer)
	name_at := path_start
	for r, i in path {
		if i == name_start do name_at = len(buffer)
		if r >= 0x10000 do append(buffer, u16(0xD800 + (u32(r) - 0x10000) >> 10), u16(0xDC00 + (u32(r) - 0x10000) & 0x3FF))
		else do append(buffer, u16(r))
	}
	all := string16(buffer[:])
	return {all[name_at:], all[:max(name_at - 1, path_start) if name_start > 0 else path_start], all[path_start:]}
}

@(private = "file")
candidate_before :: proc(q: ^Index_Query, a, b: Candidate) -> bool {
	if order := compare_item_ranks(a.rank, b.rank); order != 0 do return order < 0
	// The main thread sorts these again, with the collation of the user
	x, y := q.segments[a.segment], q.segments[b.segment]
	if x.folder != y.folder do return x.folder < y.folder
	return file_batch_path(x.batch, a.entry) < file_batch_path(y.batch, b.entry)
}

// `list` is a heap with the worst one at the top.
@(private = "file")
keep_best :: proc(q: ^Index_Query, list: ^[dynamic]Candidate, c: Candidate) {
	if len(list) < q.limit {
		append(list, c)
		for i := len(list) - 1; i > 0; {
			parent := (i - 1) / 2
			if !candidate_before(q, list[parent], list[i]) do break
			list[parent], list[i] = list[i], list[parent]
			i = parent
		}
		return
	}
	if len(list) == 0 || !candidate_before(q, c, list[0]) do return
	list[0] = c
	for i := 0; true; {
		worst := i
		for child in ([2]int{2 * i + 1, 2 * i + 2}) do if child < len(list) && candidate_before(q, list[worst], list[child]) do worst = child
		if worst == i do break
		list[worst], list[i] = list[i], list[worst]
		i = worst
	}
}

@(private = "file")
query_work :: proc(data: rawptr, job: ^base.Job) {
	q := (^Index_Query)(data)
	scorer: Item_Scorer
	item_scorer_init(&scorer, heap())
	defer item_scorer_destroy(&scorer)
	best := make([dynamic]Candidate, heap())
	defer delete(best)
	buffer := make([dynamic]u16, heap())
	defer delete(buffer)
	wanted := text_mask(transmute([]u16)q.query.normalized_lowercase)
	matches := 0
	for {
		index := intrinsics.atomic_add(&q.next, 1)
		if index >= len(q.segments) do break
		s := q.segments[index]
		folder := &q.folders.list[s.folder]
		mask := q.folder_masks[s.folder]
		for i in 0 ..< len(s.batch.files) {
			if i % 512 == 0 && base.job_is_cancelled(job) do return
			if wanted & ~(s.masks[i] | mask) != 0 || intrinsics.atomic_load(&s.dead[i]) != 0 do continue
			item := entry_scorable(file_batch_path(s.batch, i), int(s.batch.files[i].name_start), folder.label, &buffer)
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			score: Item_Score
			if len(q.query.normalized) > 0 {
				score = score_item_fuzzy(&scorer, item, &q.query, true, context.temp_allocator)
				if score.score == 0 do continue
			}
			matches += 1
			keep_best(q, &best, {item_rank(item, score), index, i})
		}
	}
	intrinsics.atomic_add(&q.matches, matches)
	sync.mutex_lock(&q.mutex)
	defer sync.mutex_unlock(&q.mutex)
	for c in best do keep_best(q, &q.best, c)
}

@(private = "file")
query_finish :: proc(q: ^Index_Query, err: base.Error) {
	context.allocator = heap()
	base.dispose(&q.on_cancel)
	wb.sh_clear_timer(&q.timer)
	if err != nil {
		base.promise_reject(q.promise, err)
	} else {
		r := new(Index_Results)
		r.arena.backing_allocator = heap()
		a := runtime.arena_allocator(&r.arena)
		r.matches, r.incomplete = q.matches, q.incomplete
		Found :: struct {
			using result: Index_Result,
			rank:         Item_Rank,
		}
		found := make([]Found, len(q.best), context.temp_allocator)
		for c, i in q.best {
			s := q.segments[c.segment]
			folder := &q.folders.list[s.folder]
			path := file_batch_path(s.batch, c.entry)
			buffer := make([dynamic]u16, a)
			item := entry_scorable(path, int(s.batch.files[c.entry].name_start), folder.label, &buffer)
			found[i] = {{base.resources_join_path(folder.uri, path, allocator = a), item.label, item.description, item.path}, c.rank}
		}
		query := &q.query
		context.user_ptr = query
		slice.stable_sort_by(found, proc(a, b: Found) -> bool {
			order := compare_item_ranks(a.rank, b.rank)
			if order == 0 do order = compare_scorables({a.label, a.description, a.path}, {b.label, b.description, b.path}, (^base.Prepared_Query)(context.user_ptr))
			return order < 0
		})
		r.list = make([]Index_Result, len(found), a)
		for f, i in found do r.list[i] = f.result
		base.promise_resolve(q.promise, r)
	}
	base.promise_release(q.promise)
	for s in q.segments do segment_release(s)
	delete(q.segments)
	delete(q.folder_masks)
	folders_release(q.folders)
	base.prepared_query_destroy(&q.query, heap())
	delete(q.jobs)
	delete(q.best)
	free(q)
}
