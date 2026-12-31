// Ported from vscode/src/vs/platform/files/common/watcher.ts, node/watcher/baseWatcher.ts and
// node/watcher/parcel/parcelWatcher.ts (MIT)
package platform

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"

GLOBSTAR :: "**"

// Owns its strings.
Watch_Request :: struct {
	path:          string, // without a trailing separator
	using options: Watch_Options,
}

@(private)
watch_options_clone :: proc(o: Watch_Options) -> Watch_Options {
	out := o
	out.excludes = make([]string, len(o.excludes), heap())
	for e, i in o.excludes do out.excludes[i] = strings.clone(e, heap())
	out.includes = make([]Watch_Pattern, len(o.includes), heap())
	for p, i in o.includes do switch v in p {
	case string: out.includes[i] = strings.clone(v, heap())
	case base.Relative_Pattern: out.includes[i] = base.Relative_Pattern{strings.clone(v.base, heap()), strings.clone(v.pattern, heap())}
	}
	return out
}

@(private)
watch_options_destroy :: proc(o: Watch_Options) {
	for e in o.excludes do delete(e, heap())
	delete(o.excludes, heap())
	for p in o.includes do switch v in p {
	case string: delete(v, heap())
	case base.Relative_Pattern:
		delete(v.base, heap())
		delete(v.pattern, heap())
	}
	delete(o.includes, heap())
}

@(private = "file")
request_create :: proc(path: string, options: Watch_Options) -> ^Watch_Request {
	return new_clone(Watch_Request{strings.clone(path, heap()), watch_options_clone(options)}, heap())
}

@(private = "file")
request_destroy :: proc(r: ^Watch_Request) {
	delete(r.path, heap())
	watch_options_destroy(r.options)
	free(r, heap())
}

@(private = "file")
request_equals :: proc(a, b: ^Watch_Request) -> bool {
	if a.path != b.path || a.recursive != b.recursive || a.filter != b.filter || a.correlation_id != b.correlation_id do return false
	return slice.equal(a.excludes, b.excludes) && slice.equal(a.includes, b.includes)
}

// Patterns are always matched on the full absolute path of the event: anything else becomes relative to `path`.
@(private)
parse_watcher_pattern :: proc(path: string, pattern: Watch_Pattern, ignore_case: bool) -> base.Parsed_Pattern {
	options := base.Glob_Options{ignore_case = ignore_case}
	switch p in pattern {
	case string:
		if strings.has_prefix(p, GLOBSTAR) || os.is_absolute_path(p) do return base.glob_parse(p, options)
		return base.glob_parse(base.Relative_Pattern{path, p}, options)
	case base.Relative_Pattern: return base.glob_parse(p, options)
	}
	return {}
}

// Whether the filter of a request drops the change.
is_file_change_filtered :: proc(change: File_Change, filter: Maybe(File_Change_Types)) -> bool {
	f, ok := filter.?
	return ok && change.type not_in f
}

// Merges the changes of each path into one and drops the deletions below a deleted folder. The slice is allocated, the
// resources are borrowed from `changes`, all of which must be `file` uris.
coalesce_file_changes :: proc(changes: []File_Change, allocator := context.allocator) -> []File_Change {
	Slot :: struct {
		change: File_Change,
		live:   bool,
	}
	slots := make([dynamic]Slot, context.temp_allocator)
	by_path := make(map[string]int, context.temp_allocator)
	for change in changes {
		path := change.resource.path
		key := path if base.IS_LINUX else base.text_to_lower_case(path, context.temp_allocator)
		index, exists := by_path[key]
		keep := !exists
		if exists {
			existing := &slots[index].change
			switch {
			case existing.resource.path != path && change.type != .Updated:
				keep = true // track renames to different case by keeping both events
			case existing.type == .Added && change.type == .Deleted:
				delete_key(&by_path, key)
				slots[index].live = false
			case existing.type == .Deleted && change.type == .Added: existing.type = .Updated
			case existing.type == .Added && change.type == .Updated: // keep the created event
			case: existing.type = change.type
			}
		}
		if keep {
			by_path[key] = len(slots)
			append(&slots, Slot{change, true})
		}
	}

	out := make([dynamic]File_Change, allocator)
	for s in slots do if s.live && s.change.type == .Deleted do append(&out, s.change)
	// shortest path first
	slice.stable_sort_by(out[:], proc(a, b: File_Change) -> bool {return len(a.resource.path) < len(b.resource.path)})
	n := 0
	outer: for change in out {
		for parent in out[:n] do if is_parent(change.resource.path, parent.resource.path, !base.IS_LINUX) do continue outer
		out[n] = change
		n += 1
	}
	resize(&out, n)
	for s in slots do if s.live && s.change.type != .Deleted do append(&out, s.change)
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// The watcher: keeps one native watcher per request. Main thread only.

@(private)
Watcher_Instance :: struct {
	watcher: ^Disk_Watcher,
	request: ^Watch_Request, // owned
	native:  ^Native_Watch,
	pending: [dynamic]File_Change, // owned resources
	timer:   base.Timeout_Timer,
}

@(private = "file")
Suspended_Request :: struct {
	request: ^Watch_Request, // owned copy
}

@(private = "file") REFRESH_DELAY_MANY :: 500 // with many requests, to reduce the pressure
@(private = "file") FILE_CHANGES_HANDLER_DELAY :: 75
@(private = "file") SUSPENDED_POLLING_INTERVAL :: 5007
@(private = "file") UPDATE_WATCHERS_DELAY :: 800
@(private = "file") MAX_WORK_CHUNK_SIZE :: 500
@(private = "file") THROTTLE_DELAY :: 200
@(private = "file") MAX_BUFFERED_WORK :: 30000

// The callbacks get borrowed data. Must not move.
@(private)
Disk_Watcher :: struct {
	data:            rawptr,
	on_changes:      proc(data: rawptr, changes: []File_Change),
	on_error:        proc(data: rawptr, message: string),
	requests:        [dynamic]^Watch_Request,
	instances:       [dynamic]^Watcher_Instance,
	suspended:       [dynamic]Suspended_Request,
	refresh_timer:   base.Timeout_Timer,
	suspended_timer: base.Interval_Timer,
	buffer:          [dynamic]File_Change, // owned resources, waiting for the throttle
	throttle_timer:  base.Timeout_Timer,
	throttled:       bool,
}

@(private)
disk_watcher_init :: proc(w: ^Disk_Watcher, data: rawptr, on_changes: proc(data: rawptr, changes: []File_Change), on_error: proc(data: rawptr, message: string)) {
	w^ = {data = data, on_changes = on_changes, on_error = on_error}
	w.requests.allocator = heap()
	w.instances.allocator = heap()
	w.suspended.allocator = heap()
	w.buffer.allocator = heap()
}

@(private)
disk_watcher_destroy :: proc(w: ^Disk_Watcher) {
	base.timeout_timer_destroy(&w.refresh_timer)
	base.interval_timer_destroy(&w.suspended_timer)
	base.timeout_timer_destroy(&w.throttle_timer)
	for i in w.instances do instance_destroy(i)
	for r in w.requests do request_destroy(r)
	for s in w.suspended do request_destroy(s.request)
	changes_free(&w.buffer)
	delete(w.instances)
	delete(w.requests)
	delete(w.suspended)
	delete(w.buffer)
}

@(private = "file")
changes_free :: proc(changes: ^[dynamic]File_Change) {
	for c in changes do base.uri_destroy(c.resource, heap())
	clear(changes)
}

@(private = "file")
Watch_Token :: struct {
	watcher: ^Disk_Watcher,
	request: ^Watch_Request,
}

// Dispose before the watcher is destroyed.
@(private)
disk_watcher_watch :: proc(w: ^Disk_Watcher, path: string, options: Watch_Options) -> base.Disposable {
	r := request_create(path, options)
	append(&w.requests, r)
	refresh_later(w)
	return base.to_disposable(new_clone(Watch_Token{w, r}, heap()), proc(data: rawptr) {
		token := cast(^Watch_Token)data
		if i, found := slice.linear_search(token.watcher.requests[:], token.request); found {
			ordered_remove(&token.watcher.requests, i)
			request_destroy(token.request)
			refresh_later(token.watcher)
		}
		free(token, heap())
	})
}

// Delayed, to deduplicate requests and to reuse existing watchers.
@(private = "file")
refresh_later :: proc(w: ^Disk_Watcher) {
	base.timeout_timer_set_if_not_set(&w.refresh_timer, w, proc(data: rawptr) {
		watcher := cast(^Disk_Watcher)data
		base.timeout_timer_cancel(&watcher.refresh_timer)
		refresh(watcher)
	}, REFRESH_DELAY_MANY if len(w.requests) > 200 else 0)
}

@(private = "file")
refresh :: proc(w: ^Disk_Watcher) {
	// Suspended requests that are no longer watched
	#reverse for s, i in w.suspended {
		wanted := false
		for r in w.requests do if request_equals(r, s.request) do wanted = true
		if wanted do continue
		request_destroy(s.request)
		ordered_remove(&w.suspended, i)
	}

	wanted := normalize_requests(w)
	defer {
		for r in wanted do request_destroy(r)
		delete(wanted)
	}
	#reverse for instance, i in w.instances {
		keep := false
		for &r, j in wanted do if request_equals(r, instance.request) {
			request_destroy(r)
			unordered_remove(&wanted, j)
			keep = true
			break
		}
		if keep do continue
		ordered_remove(&w.instances, i)
		instance_flush(instance)
		instance_destroy(instance)
	}
	for r in wanted {
		instance := new(Watcher_Instance, heap())
		instance.watcher = w
		instance.request = request_create(r.path, r.options)
		instance.pending.allocator = heap()
		instance.native = native_watch_start(instance, instance.request)
		if instance.native == nil {
			report_error(w, fmt.tprintf("Unable to watch for file changes in %s", r.path))
			suspend(w, instance.request)
			instance_destroy(instance)
			continue
		}
		append(&w.instances, instance)
	}
}

@(private = "file")
report_error :: proc(w: ^Disk_Watcher, message: string) {
	w.on_error(w.data, fmt.tprintf("[File Watcher (universal)] %s", message))
}

@(private = "file")
instance_destroy :: proc(i: ^Watcher_Instance) {
	native_watch_stop(i.native)
	base.timeout_timer_destroy(&i.timer)
	changes_free(&i.pending)
	delete(i.pending)
	request_destroy(i.request)
	free(i, heap())
}

@(private = "file")
is_suspended :: proc(w: ^Disk_Watcher, r: ^Watch_Request) -> bool {
	for s in w.suspended do if request_equals(s.request, r) do return true
	return false
}

// The requests without duplicates and without those that another one covers. The result owns its requests.
@(private = "file")
normalize_requests :: proc(w: ^Disk_Watcher) -> [dynamic]^Watch_Request {
	sorted := make([dynamic]^Watch_Request, context.temp_allocator)
	for r in w.requests {
		if is_suspended(w, r) || slice.contains(r.excludes, GLOBSTAR) do continue
		append(&sorted, r)
	}
	// Shortest path first, to prevent children to be watched if parents exist
	slice.stable_sort_by(sorted[:], proc(a, b: ^Watch_Request) -> bool {return len(a.path) < len(b.path)})

	merged := make([dynamic]^Watch_Request, heap())
	requests: for r in sorted {
		for &previous in merged {
			if previous.recursive != r.recursive || previous.correlation_id != r.correlation_id || !same_path(previous.path, r.path) do continue
			options := r.options
			if r.correlation_id == nil {
				// Serve both: everything that one of them includes, without what both exclude
				excludes := make([dynamic]string, context.temp_allocator)
				for e in previous.excludes do if slice.contains(r.excludes, e) do append(&excludes, e)
				includes := make([dynamic]Watch_Pattern, context.temp_allocator)
				if len(previous.includes) > 0 && len(r.includes) > 0 {
					append(&includes, ..previous.includes)
					append(&includes, ..r.includes)
				}
				options.excludes, options.includes = excludes[:], includes[:]
			}
			combined := request_create(r.path, options)
			request_destroy(previous)
			previous = combined
			continue requests
		}
		append(&merged, request_create(r.path, r.options))
	}

	// Drop recursive requests below another one, except for symbolic links and folders that the parent excludes
	out := make([dynamic]^Watch_Request, heap())
	outer: for r in merged {
		if r.recursive {
			for parent in out {
				if !parent.recursive || parent.correlation_id != r.correlation_id || !is_parent(r.path, parent.path, !base.IS_LINUX) do continue
				if excluded_by_parent(parent, r.path) || native_is_symbolic_link(r.path) do continue
				request_destroy(r)
				continue outer
			}
		}
		if !native_watch_is_path_valid(r.path, r.recursive) {
			suspend(w, r)
			request_destroy(r)
			continue
		}
		append(&out, r)
	}
	delete(merged)
	return out
}

@(private = "file")
same_path :: proc(a, b: string) -> bool {
	return a == b if base.IS_LINUX else strings.equal_fold(a, b)
}

@(private = "file")
excluded_by_parent :: proc(parent: ^Watch_Request, path: string) -> bool {
	for exclude in parent.excludes {
		if os.is_absolute_path(exclude) || strings.index_any(exclude, "!*?{}()[]") >= 0 do continue
		if base.extpath_is_equal_or_parent(path, base.posix_resolve(parent.path, exclude, allocator = context.temp_allocator), !base.IS_LINUX) do return true
	}
	return false
}

// Waits for the path to exist (again).
@(private = "file")
suspend :: proc(w: ^Disk_Watcher, r: ^Watch_Request) {
	if is_suspended(w, r) do return
	append(&w.suspended, Suspended_Request{request_create(r.path, r.options)})
	if len(w.suspended) > 1 do return
	base.interval_timer_cancel_and_set(&w.suspended_timer, w, proc(data: rawptr) {
		watcher := cast(^Disk_Watcher)data
		resumed := make([dynamic]^Watch_Request, context.temp_allocator)
		#reverse for s, i in watcher.suspended {
			if !native_watch_is_path_valid(s.request.path, s.request.recursive) do continue
			append(&resumed, s.request)
			ordered_remove(&watcher.suspended, i)
		}
		if len(watcher.suspended) == 0 do base.interval_timer_cancel(&watcher.suspended_timer)
		if len(resumed) == 0 do return
		changes := make([dynamic]File_Change, context.temp_allocator)
		for r in resumed do append(&changes, File_Change{.Added, base.uri_file(r.path, context.temp_allocator), r.correlation_id})
		refresh_later(watcher)
		watcher.on_changes(watcher.data, changes[:])
		for r in resumed do request_destroy(r)
	}, SUSPENDED_POLLING_INTERVAL)
}

Raw_File_Change :: struct {
	type: File_Change_Type,
	path: string,
}

// Called by the native watcher on the main thread with changes that passed the patterns.
@(private)
watcher_instance_on_changes :: proc(i: ^Watcher_Instance, changes: []Raw_File_Change) {
	for c in changes do append(&i.pending, File_Change{c.type, base.uri_file(c.path, heap()), i.request.correlation_id})
	if len(i.pending) == 0 do return
	base.timeout_timer_set_if_not_set(&i.timer, i, proc(data: rawptr) {
		instance := cast(^Watcher_Instance)data
		base.timeout_timer_cancel(&instance.timer)
		instance_flush(instance)
	}, FILE_CHANGES_HANDLER_DELAY)
}

@(private)
watcher_instance_on_error :: proc(i: ^Watcher_Instance, message: string) {
	report_error(i.watcher, message)
}

// May destroy other instances through the listeners' reactions, but not before the next refresh.
@(private = "file")
instance_flush :: proc(i: ^Watcher_Instance) {
	w := i.watcher
	root_deleted := false
	for change in coalesce_file_changes(i.pending[:], context.temp_allocator) {
		root := change.type == .Deleted && same_path(base.uri_fs_path(change.resource, context.temp_allocator), i.request.path)
		root_deleted |= root
		if i.request.correlation_id != nil && is_file_change_filtered(change, i.request.filter) do continue
		if len(w.buffer) >= MAX_BUFFERED_WORK {
			report_error(w, fmt.tprintf("started ignoring events due to too many file change events at once (most recent change: %s). Use 'files.watcherExclude' setting to exclude folders with lots of changing files (e.g. compilation output).", change.resource.path))
			break
		}
		append(&w.buffer, File_Change{change.type, base.uri_clone(change.resource, heap()), change.correlation_id})
	}
	changes_free(&i.pending)
	if root_deleted {
		suspend(w, i.request)
		if index, found := slice.linear_search(w.instances[:], i); found {
			ordered_remove(&w.instances, index)
			instance_destroy(i)
		}
	}
	if !w.throttled do emit_buffer(w)
}

// Up to 500 changes at once, then a rest of 200ms.
@(private = "file")
emit_buffer :: proc(w: ^Disk_Watcher) {
	n := min(len(w.buffer), MAX_WORK_CHUNK_SIZE)
	if n == 0 do return
	chunk := make([dynamic]File_Change, heap())
	append(&chunk, ..w.buffer[:n])
	remove_range(&w.buffer, 0, n)
	if len(w.buffer) > 0 {
		w.throttled = true
		base.timeout_timer_cancel_and_set(&w.throttle_timer, w, proc(data: rawptr) {
			watcher := cast(^Disk_Watcher)data
			watcher.throttled = false
			emit_buffer(watcher)
		}, THROTTLE_DELAY)
	}
	w.on_changes(w.data, chunk[:])
	changes_free(&chunk)
	delete(chunk)
}
