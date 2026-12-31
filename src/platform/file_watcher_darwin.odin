// Written for Hypercode: watches a folder with FSEvents, in place of the @parcel/watcher and node.js watchers of
// vscode/src/vs/platform/files/node/watcher (MIT)
package platform

import "base:runtime"
import "core:c"
import "core:hash"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import cf "core:sys/darwin/CoreFoundation"
import "core:sys/posix"
import "hc:base"

foreign import CoreServices "system:CoreServices.framework"
foreign import CoreFoundation "system:CoreFoundation.framework"
foreign import libSystem "system:System"

@(private = "file") CF :: rawptr
@(private = "file") UTF8 :: 0x08000100

@(private = "file")
Stream_Context :: struct {
	version:          c.long,
	info:             rawptr,
	retain, release:  rawptr,
	copy_description: rawptr,
}

@(private = "file")
Stream_Callback :: proc "c" (stream: rawptr, info: rawptr, count: c.size_t, paths: [^]cstring, flags: [^]u32, ids: [^]u64)

@(private = "file")
@(default_calling_convention = "c")
foreign CoreServices {
	FSEventStreamCreate :: proc(allocator: CF, callback: Stream_Callback, ctx: ^Stream_Context, paths: CF, since: u64, latency: f64, flags: u32) -> rawptr ---
	FSEventStreamSetDispatchQueue :: proc(stream, queue: rawptr) ---
	FSEventStreamSetExclusionPaths :: proc(stream: rawptr, paths: CF) -> b8 ---
	FSEventStreamStart :: proc(stream: rawptr) -> b8 ---
	FSEventStreamStop :: proc(stream: rawptr) ---
	FSEventStreamInvalidate :: proc(stream: rawptr) ---
	FSEventStreamRelease :: proc(stream: rawptr) ---
}

@(private = "file")
@(default_calling_convention = "c")
foreign CoreFoundation {
	kCFTypeArrayCallBacks: [5]rawptr
	CFArrayCreate :: proc(allocator: CF, values: [^]CF, count: c.long, callbacks: rawptr) -> CF ---
	CFStringCreateWithBytes :: proc(allocator: CF, bytes: [^]u8, count: c.long, encoding: u32, external: b8) -> CF ---
	CFStringCreateMutableCopy :: proc(allocator: CF, max_length: c.long, s: CF) -> CF ---
	CFStringNormalize :: proc(s: CF, form: c.long) ---
	CFStringGetLength :: proc(s: CF) -> c.long ---
	CFRelease :: proc(o: CF) ---
}

@(private = "file")
@(default_calling_convention = "c")
foreign libSystem {
	dispatch_queue_create :: proc(label: cstring, attributes: rawptr) -> rawptr ---
	dispatch_async_f :: proc(queue, data: rawptr, work: proc "c" (data: rawptr)) ---
	dispatch_sync_f :: proc(queue, data: rawptr, work: proc "c" (data: rawptr)) ---
	dispatch_release :: proc(object: rawptr) ---
}

@(private = "file") CREATE_NO_DEFER :: 0x02
@(private = "file") CREATE_WATCH_ROOT :: 0x04
@(private = "file") CREATE_FILE_EVENTS :: 0x10
@(private = "file") SINCE_NOW :: max(u64)
@(private = "file") EVENT_MUST_SCAN_SUB_DIRS :: 0x01
@(private = "file") EVENT_ROOT_CHANGED :: 0x20

@(private = "file")
Known_File :: struct {
	parent: u64,
	ctime:  i64, // of the last change that was seen
}

// Everything below `queue` is only used on that serial queue.
@(private)
Native_Watch :: struct {
	refs:      int, // atomic: the instance and the messages under way
	stopped:   bool, // atomic
	instance:  ^Watcher_Instance, // main thread; nil after the stop
	stream:    rawptr,
	path:      string, // as requested, owned
	real_path: string, // on disk, owned
	only_file: string, // the name when one file is watched; part of `path`
	recursive: bool,
	excludes:  []base.Parsed_Pattern,
	includes:  []base.Parsed_Pattern,
	queue:     rawptr,
	arena:     virtual.Arena, // scratch
	known:     map[u64]Known_File, // by the hash of the path on disk: tells whether a file is new
}

@(private)
native_is_symbolic_link :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && posix.S_ISLNK(st.st_mode)
}

// Recursive requests need a folder.
@(private)
native_watch_is_path_valid :: proc(path: string, recursive: bool) -> bool {
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return false
	return !recursive || posix.S_ISDIR(st.st_mode)
}

@(private = "file")
cf_paths :: proc(paths: ..string) -> CF {
	values := make([]CF, len(paths), context.temp_allocator)
	for p, i in paths do values[i] = CFStringCreateWithBytes(nil, raw_data(p), c.long(len(p)), UTF8, false)
	defer for v in values do CFRelease(v)
	return CFArrayCreate(nil, raw_data(values), c.long(len(values)), &kCFTypeArrayCallBacks)
}

// macOS keeps the unicode form of a name; the editor wants NFC. Returns `path` itself when it is ASCII.
@(private)
path_to_nfc :: proc(path: string, allocator := context.allocator) -> string {
	ascii := true
	for b in transmute([]u8)path do if b >= 0x80 {
		ascii = false
		break
	}
	if ascii do return path
	s := CFStringCreateWithBytes(nil, raw_data(path), c.long(len(path)), UTF8, false)
	if s == nil do return path
	defer CFRelease(s)
	m := CFStringCreateMutableCopy(nil, 0, s)
	defer CFRelease(m)
	CFStringNormalize(m, 2) // form C
	size := cf.StringGetMaximumSizeForEncoding(cf.Index(CFStringGetLength(m)), UTF8) + 1
	buffer := make([]u8, size, allocator)
	if !cf.StringGetCString(cf.String(m), raw_data(buffer), size, UTF8) do return path
	return string(cstring(raw_data(buffer)))
}

@(private = "file")
scratch_context :: proc "contextless" (w: ^Native_Watch) -> runtime.Context {
	ctx := runtime.default_context()
	context = ctx
	ctx.allocator = runtime.heap_allocator()
	ctx.temp_allocator = virtual.arena_allocator(&w.arena)
	return ctx
}

// nil when the system refuses.
@(private)
native_watch_start :: proc(instance: ^Watcher_Instance, request: ^Watch_Request) -> ^Native_Watch {
	w := new(Native_Watch, heap())
	w.refs = 1
	w.instance = instance
	w.recursive = request.recursive
	w.known.allocator = heap()
	w.path = strings.clone(request.path, heap())
	folder := request.path
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(folder, context.temp_allocator), &st) == .OK && !posix.S_ISDIR(st.st_mode) {
		slash := strings.last_index_byte(w.path, '/')
		w.only_file = w.path[slash + 1:]
		folder = w.path[:max(slash, 1)]
	}
	w.real_path = real_path_of(folder, heap())
	// Patterns see the path as it was requested
	w.excludes = make([]base.Parsed_Pattern, len(request.excludes), heap())
	for e, i in request.excludes do w.excludes[i] = parse_watcher_pattern(request.path, e, true)
	w.includes = make([]base.Parsed_Pattern, len(request.includes), heap())
	for p, i in request.includes do w.includes[i] = parse_watcher_pattern(request.path, p, true)

	paths := cf_paths(w.real_path)
	defer CFRelease(paths)
	ctx := Stream_Context{info = w}
	w.stream = FSEventStreamCreate(nil, on_events, &ctx, paths, SINCE_NOW, 0.05, CREATE_NO_DEFER | CREATE_WATCH_ROOT | CREATE_FILE_EVENTS)
	if w.stream == nil {
		native_release(w)
		return nil
	}
	// Looking into this folder opens a permission dialog (https://github.com/microsoft/vscode/issues/208105)
	if containers := containers_path(); base.extpath_is_equal_or_parent(containers, w.real_path, true) {
		excluded := cf_paths(containers)
		FSEventStreamSetExclusionPaths(w.stream, excluded)
		CFRelease(excluded)
	}
	w.queue = dispatch_queue_create("hypercode.file-watcher", nil)
	// The queue is serial, so events wait until the first scan is done
	dispatch_async_f(w.queue, w, proc "c" (data: rawptr) {
		self := cast(^Native_Watch)data
		context = scratch_context(self)
		scan(self, self.real_path, path_hash(self.real_path))
		free_all(context.temp_allocator)
	})
	FSEventStreamSetDispatchQueue(w.stream, w.queue)
	if !FSEventStreamStart(w.stream) {
		native_watch_stop(w)
		return nil
	}
	return w
}

@(private = "file")
containers_path :: proc(allocator := context.temp_allocator) -> string {
	home := posix.getenv("HOME")
	return strings.concatenate({string(home), "/Library/Containers"}, allocator)
}

// Accepts nil. No changes are reported afterwards.
@(private)
native_watch_stop :: proc(w: ^Native_Watch) {
	if w == nil do return
	w.instance = nil
	sync.atomic_store(&w.stopped, true)
	FSEventStreamStop(w.stream)
	FSEventStreamInvalidate(w.stream)
	dispatch_sync_f(w.queue, nil, proc "c" (_: rawptr) {}) // a callback may still run
	FSEventStreamRelease(w.stream)
	dispatch_release(w.queue)
	native_release(w)
}

// Main thread.
@(private = "file")
native_release :: proc(w: ^Native_Watch) {
	if sync.atomic_sub(&w.refs, 1) > 1 do return
	for &p in w.excludes do base.parsed_pattern_destroy(&p)
	for &p in w.includes do base.parsed_pattern_destroy(&p)
	delete(w.excludes, heap())
	delete(w.includes, heap())
	delete(w.known)
	delete(w.path, heap())
	delete(w.real_path, heap())
	virtual.arena_destroy(&w.arena)
	free(w, heap())
}

@(private = "file")
path_hash :: proc(path: string) -> u64 {
	return hash.fnv64a(transmute([]u8)path)
}

@(private = "file")
change_time :: proc(st: ^posix.stat_t) -> i64 {
	return i64(st.st_ctim.tv_sec) * 1_000_000_000 + i64(st.st_ctim.tv_nsec)
}

// The path as the request would write it.
@(private = "file")
requested_path :: proc(w: ^Native_Watch, path: string) -> string {
	root := w.path if w.only_file == "" else w.path[:max(len(w.path) - len(w.only_file) - 1, 0)]
	if root == w.real_path do return path_to_nfc(path, context.temp_allocator)
	return strings.concatenate({root, path_to_nfc(path[len(w.real_path):], context.temp_allocator)}, context.temp_allocator)
}

@(private = "file")
is_excluded :: proc(w: ^Native_Watch, path: string) -> bool {
	for p in w.excludes do if base.parsed_pattern_matches(p, path) do return true
	return false
}

// Remembers what is in a folder, without reporting it.
@(private = "file")
scan :: proc(w: ^Native_Watch, folder: string, folder_hash: u64) {
	if sync.atomic_load(&w.stopped) || w.only_file == "" && strings.equal_fold(folder, containers_path()) do return
	dir := posix.opendir(strings.clone_to_cstring(folder, context.temp_allocator))
	if dir == nil do return
	defer posix.closedir(dir)
	for {
		entry := posix.readdir(dir)
		if entry == nil do return
		name := string(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." || w.only_file != "" && name != w.only_file do continue
		path := strings.concatenate({"" if folder == "/" else folder, "/", name}, context.temp_allocator)
		if is_excluded(w, requested_path(w, path)) do continue
		st: posix.stat_t
		if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do continue
		h := path_hash(path)
		w.known[h] = {folder_hash, change_time(&st)}
		if w.recursive && posix.S_ISDIR(st.st_mode) do scan(w, path, h)
	}
}

@(private = "file")
forget :: proc(w: ^Native_Watch, h: u64) {
	delete_key(&w.known, h)
	below := make([dynamic]u64, context.temp_allocator)
	for key, file in w.known {
		parent := file.parent
		for {
			if parent == h {
				append(&below, key)
				break
			}
			next, ok := w.known[parent]
			if !ok || next.parent == parent do break
			parent = next.parent
		}
	}
	for key in below do delete_key(&w.known, key)
}

// One batch on its way to the main thread. Owns everything.
@(private = "file")
Batch :: struct {
	watch:   ^Native_Watch,
	changes: [dynamic]Raw_File_Change,
	rescan:  bool,
}

@(private = "file")
on_events :: proc "c" (_: rawptr, info: rawptr, count: c.size_t, paths: [^]cstring, flags: [^]u32, _: [^]u64) {
	w := cast(^Native_Watch)info
	context = scratch_context(w)
	defer free_all(context.temp_allocator)
	if sync.atomic_load(&w.stopped) do return
	b := new(Batch, heap())
	b.watch = w
	b.changes.allocator = heap()
	for i in 0 ..< int(count) {
		path := strings.trim_suffix(string(paths[i]), "/")
		if path == "" do path = "/"
		if flags[i] & EVENT_MUST_SCAN_SUB_DIRS != 0 {
			b.rescan = true
			clear(&w.known)
			scan(w, w.real_path, path_hash(w.real_path))
			continue
		}
		if flags[i] & EVENT_ROOT_CHANGED != 0 {
			if native_watch_is_path_valid(w.real_path, true) do continue
			forget(w, path_hash(w.real_path))
			append(&b.changes, Raw_File_Change{.Deleted, strings.clone(w.path, heap())})
			continue
		}
		classify(w, path, &b.changes)
	}
	if len(b.changes) == 0 && !b.rescan {
		delete(b.changes)
		free(b, heap())
		return
	}
	sync.atomic_add(&w.refs, 1)
	base.main_queue_post(b, deliver)
}

@(private = "file")
deliver :: proc(data: rawptr) {
	b := cast(^Batch)data
	if b.watch.instance != nil {
		if b.rescan do watcher_instance_on_error(b.watch.instance, "Events were dropped by the FSEvents client. File system must be re-scanned.")
		watcher_instance_on_changes(b.watch.instance, b.changes[:])
	}
	for change in b.changes do delete(change.path, heap())
	delete(b.changes)
	native_release(b.watch)
	free(b, heap())
}

// The flags of an event collect everything that happened to the path lately, so the state on disk decides.
@(private = "file")
classify :: proc(w: ^Native_Watch, path: string, changes: ^[dynamic]Raw_File_Change) {
	// Also reported for the folder itself
	if path == w.real_path {
		if w.only_file == "" && !native_watch_is_path_valid(path, false) do append(changes, Raw_File_Change{.Deleted, strings.clone(w.path, heap())})
		return
	}
	prefix := len(w.real_path) if w.real_path != "/" else 0
	if len(path) <= prefix + 1 || path[:prefix] != w.real_path[:prefix] || path[prefix] != '/' do return
	relative := path[prefix + 1:]
	if w.only_file != "" {
		if !strings.equal_fold(relative, w.only_file) do return
	} else if !w.recursive && strings.index_byte(relative, '/') >= 0 {
		return
	}
	requested := requested_path(w, path)
	if is_excluded(w, requested) do return

	h := path_hash(path)
	st: posix.stat_t
	exists := posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
	previous, was_known := w.known[h]
	type: File_Change_Type
	switch {
	case !exists && !was_known: return // created and deleted in one go
	case !exists:
		type = .Deleted
		forget(w, h)
	case:
		time := change_time(&st)
		if was_known && previous.ctime == time do return
		type = .Updated if was_known else .Added
		slash := strings.last_index_byte(path, '/')
		w.known[h] = {path_hash(path[:max(slash, 1)]), time}
		if !was_known && w.recursive && posix.S_ISDIR(st.st_mode) do scan(w, path, h)
	}
	included := len(w.includes) == 0
	for p in w.includes do if base.parsed_pattern_matches(p, requested) do included = true
	if included do append(changes, Raw_File_Change{type, strings.clone(requested, heap())})
}
