// Written for Hypercode: watches a folder with ReadDirectoryChangesW, in place of the @parcel/watcher and node.js watchers of
// vscode/src/vs/platform/files/node/watcher (MIT)
package platform

import "base:runtime"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "hc:base"

#assert(offset_of(win.FILE_NOTIFY_INFORMATION, FileName) == 12)

@(private = "file") BUFFER_SIZE :: 512 * 1024
@(private = "file") BUFFER_SIZE_NETWORK :: 64 * 1024 // more is refused there
@(private = "file") LATENCY :: 50 * time.Millisecond // collects what belongs together, as the watcher of macOS does
@(private = "file") ROOT_CHECK :: 5 * time.Second

// Everything below `thread` is only used on that thread while it runs.
@(private)
Native_Watch :: struct {
	refs:      int, // atomic: the instance and the messages under way
	stopped:   bool, // atomic
	instance:  ^Watcher_Instance, // main thread; nil after the stop
	path:      string, // as requested, owned
	real_path: string, // of the folder on disk, owned
	only_file: string, // the name when one file is watched; part of `path`
	recursive: bool,
	excludes:  []base.Parsed_Pattern,
	includes:  []base.Parsed_Pattern,
	stop:      win.HANDLE, // event
	thread:    ^thread.Thread,
	folder:    win.HANDLE,
	root_gone: bool, // it was told
}

@(private)
native_is_symbolic_link :: proc(path: string) -> bool {
	st, error := base.win_stat(path, false)
	return error == 0 && base.win_is_link(st)
}

// Recursive requests need a folder.
@(private)
native_watch_is_path_valid :: proc(path: string, recursive: bool) -> bool {
	st, error := base.win_stat(path, true)
	return error == 0 && (!recursive || base.win_is_folder(st))
}

// Windows keeps names as they were written, and so does the editor.
@(private)
path_to_nfc :: proc(path: string, allocator := context.allocator) -> string {return path}

// nil when the system refuses.
@(private)
native_watch_start :: proc(instance: ^Watcher_Instance, request: ^Watch_Request) -> ^Native_Watch {
	w := new(Native_Watch, heap())
	w.refs = 1
	w.instance = instance
	w.recursive = request.recursive
	w.path = strings.clone(request.path, heap())
	folder := request.path
	if st, error := base.win_stat(folder, true); error == 0 && !base.win_is_folder(st) {
		slash := strings.last_index_byte(w.path, '/')
		w.only_file = w.path[slash + 1:]
		folder = w.path[:slash + 1 if slash == 2 else max(slash, 0)] // "c:/" keeps its slash
	}
	w.real_path = real_path_of(folder, heap())
	// Patterns see the path as it was requested
	w.excludes = make([]base.Parsed_Pattern, len(request.excludes), heap())
	for e, i in request.excludes do w.excludes[i] = parse_watcher_pattern(request.path, e, true)
	w.includes = make([]base.Parsed_Pattern, len(request.includes), heap())
	for p, i in request.includes do w.includes[i] = parse_watcher_pattern(request.path, p, true)

	LIST_DIRECTORY :: 0x1
	OVERLAPPED_IO :: 0x40000000
	w.folder = win.CreateFileW(base.win_path(w.real_path), LIST_DIRECTORY, base.WIN_SHARE_ALL, nil, win.OPEN_EXISTING, base.WIN_OPEN_FOLDERS | OVERLAPPED_IO, nil)
	if w.folder == win.INVALID_HANDLE_VALUE do w.folder = nil
	w.stop = win.CreateEventW(nil, true, false, nil)
	reader := new(Reader, heap())
	reader.event = win.CreateEventW(nil, true, false, nil)
	reader.watch = w
	reader.buffer = make([]u32, (BUFFER_SIZE_NETWORK if strings.has_prefix(w.real_path, "//") else BUFFER_SIZE) / size_of(u32), heap())
	// The first request is made here: what happens after this procedure is seen
	if w.folder != nil && w.stop != nil && reader.event != nil && reader_begin(reader) == 0 {
		w.thread = thread.create_and_start_with_data(reader, watch_thread, name = "file watcher")
	}
	if w.thread == nil {
		reader_destroy(reader)
		native_release(w)
		return nil
	}
	return w
}

// Accepts nil. No changes are reported afterwards.
@(private)
native_watch_stop :: proc(w: ^Native_Watch) {
	if w == nil do return
	w.instance = nil
	sync.atomic_store(&w.stopped, true)
	win.SetEvent(w.stop)
	thread.join(w.thread) // it never waits for this thread
	thread.destroy(w.thread)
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
	delete(w.path, heap())
	delete(w.real_path, heap())
	if w.folder != nil do win.CloseHandle(w.folder)
	if w.stop != nil do win.CloseHandle(w.stop)
	free(w, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// The thread

@(private = "file")
Reader :: struct {
	watch:      ^Native_Watch,
	event:      win.HANDLE,
	overlapped: win.OVERLAPPED,
	buffer:     []u32, // aligned as the system wants it
	pending:    bool,
}

@(private = "file")
reader_begin :: proc(r: ^Reader) -> base.Win_Error {
	NAMES_ATTRIBUTES_SIZE_WRITES :: 0x1 | 0x2 | 0x4 | 0x8 | 0x10
	r.overlapped = {hEvent = r.event}
	win.ResetEvent(r.event)
	if !win.ReadDirectoryChangesW(r.watch.folder, raw_data(r.buffer), u32(len(r.buffer) * size_of(u32)), win.BOOL(r.watch.recursive), NAMES_ATTRIBUTES_SIZE_WRITES, nil, &r.overlapped, nil) {
		return win.GetLastError()
	}
	r.pending = true
	return 0
}

@(private = "file")
reader_destroy :: proc(r: ^Reader) {
	if r.pending {
		n: u32
		win.CancelIoEx(r.watch.folder, &r.overlapped)
		win.GetOverlappedResult(r.watch.folder, &r.overlapped, &n, true) // the buffer belongs to the system until then
	}
	if r.event != nil do win.CloseHandle(r.event)
	delete(r.buffer, heap())
	free(r, heap())
}

// One batch on its way to the main thread. Owns everything.
@(private = "file")
Batch :: struct {
	watch:   ^Native_Watch,
	changes: [dynamic]Raw_File_Change,
	rescan:  bool,
	since:   time.Tick,
}

@(private = "file")
watch_thread :: proc(data: rawptr) {
	NOTIFY_ENUM_DIR :: 1022
	r := cast(^Reader)data
	w := r.watch
	defer reader_destroy(r)
	context.allocator = heap()
	batch: ^Batch
	defer batch_free(batch)
	failures := 0
	for !sync.atomic_load(&w.stopped) {
		free_all(context.temp_allocator) // of this thread only
		timeout := ROOT_CHECK
		if batch != nil do timeout = max(LATENCY - time.tick_since(batch.since), 0)
		handles := [2]win.HANDLE{w.stop, r.event}
		waited := win.WaitForMultipleObjects(2, &handles[0], false, u32(timeout / time.Millisecond))
		if sync.atomic_load(&w.stopped) do return
		if waited == win.WAIT_OBJECT_0 + 1 {
			n: u32
			error: base.Win_Error
			if !win.GetOverlappedResult(w.folder, &r.overlapped, &n, false) do error = win.GetLastError()
			if error == base.WIN_IO_INCOMPLETE do continue
			r.pending = false
			if batch == nil {
				batch = new(Batch, heap())
				batch.watch = w
				batch.changes.allocator = heap()
				batch.since = time.tick_now()
			}
			switch {
			case error == NOTIFY_ENUM_DIR, error == 0 && n == 0: batch.rescan = true // more happened than the buffer holds
			case error == 0: read_changes(w, r.buffer, int(n), &batch.changes)
			}
			begin_error := reader_begin(r)
			failures = failures + 1 if error != 0 && error != NOTIFY_ENUM_DIR || begin_error != 0 else 0
			if failures > 0 {
				// The folder is gone, or the drive or server is. The other part of the watcher waits for its return.
				check_root(w, &batch.changes, failures > 3)
				if w.root_gone || begin_error != 0 {
					if !w.root_gone do check_root(w, &batch.changes, true)
					batch_post(batch)
					batch = nil
					win.WaitForSingleObject(w.stop, win.INFINITE)
					return
				}
			}
			continue
		}
		if batch != nil {
			if time.tick_since(batch.since) < LATENCY do continue
			batch_post(batch)
			batch = nil
			continue
		}
		// A folder that is moved keeps its handle and says nothing
		changes := make([dynamic]Raw_File_Change, heap())
		check_root(w, &changes, false)
		if len(changes) == 0 {
			delete(changes)
			continue
		}
		moved := new(Batch, heap())
		moved.watch, moved.changes = w, changes
		batch_post(moved)
	}
}

@(private = "file")
check_root :: proc(w: ^Native_Watch, changes: ^[dynamic]Raw_File_Change, lost: bool) {
	if w.root_gone || !lost && native_watch_is_path_valid(w.real_path, true) do return
	w.root_gone = true
	append(changes, Raw_File_Change{.Deleted, strings.clone(w.path, heap())})
}

@(private = "file")
batch_free :: proc(b: ^Batch) {
	if b == nil do return
	for change in b.changes do delete(change.path, heap())
	delete(b.changes)
	free(b, heap())
}

@(private = "file")
batch_post :: proc(b: ^Batch) {
	if len(b.changes) == 0 && !b.rescan {
		batch_free(b)
		return
	}
	sync.atomic_add(&b.watch.refs, 1)
	base.main_queue_post(b, deliver)
}

@(private = "file")
deliver :: proc(data: rawptr) {
	b := cast(^Batch)data
	w := b.watch
	if w.instance != nil {
		if b.rescan do watcher_instance_on_error(w.instance, "Events were dropped by ReadDirectoryChangesW. File system must be re-scanned.")
		watcher_instance_on_changes(w.instance, b.changes[:])
	}
	batch_free(b)
	native_release(w)
}

// Unlike the events of macOS, these tell what happened, in the right order. A file that is replaced is deleted and added; the coalescing
// makes one update of it, and nothing of a file that came and went.
@(private = "file")
read_changes :: proc(w: ^Native_Watch, buffer: []u32, size: int, changes: ^[dynamic]Raw_File_Change) {
	Action :: enum u32 {
		Added = 1,
		Removed,
		Modified,
		Renamed_Old,
		Renamed_New,
	}
	HEADER :: 12
	bytes := (cast([^]u8)raw_data(buffer))[:min(size, len(buffer) * size_of(u32))]
	at := 0
	for at + HEADER <= len(bytes) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		entry := cast(^win.FILE_NOTIFY_INFORMATION)&bytes[at]
		length := int(entry.FileNameLength)
		if at + HEADER + length > len(bytes) do return
		name_wide := (cast([^]u16)&bytes[at + HEADER])[:length / 2]
		name, _ := win.utf16_to_utf8(name_wide, context.temp_allocator)
		relative, _ := strings.replace_all(name, "\\", "/", context.temp_allocator)
		action := Action(entry.Action)
		next := int(entry.NextEntryOffset)
		if relative != "" do classify(w, relative, .Deleted if action == .Removed || action == .Renamed_Old else .Updated if action == .Modified else .Added, changes)
		if next == 0 do return
		at += next
	}
}

@(private = "file")
classify :: proc(w: ^Native_Watch, relative_path: string, type: File_Change_Type, changes: ^[dynamic]Raw_File_Change) {
	relative := relative_path
	join :: proc(folder, name: string) -> string {return strings.concatenate({strings.trim_suffix(folder, "/"), "/", name}, context.temp_allocator)}
	if type != .Deleted && strings.index_byte(relative, '~') >= 0 {
		// Programs that use the short form of a name cause events with it
		buffer: [1024]u16
		n := win.GetLongPathNameW(base.win_path(join(w.real_path, relative)), win.LPCWSTR(raw_data(buffer[:])), len(buffer))
		if n > 0 && int(n) < len(buffer) {
			long := base.win_from_wide(buffer[:n])
			prefix := len(strings.trim_suffix(w.real_path, "/"))
			if len(long) > prefix + 1 do relative = long[prefix + 1:]
		}
	}
	if w.only_file != "" {
		if !strings.equal_fold(relative, w.only_file) do return
		relative = w.only_file
	}
	root := w.path[:len(w.path) - len(w.only_file)]
	requested := join(root, relative)
	for p in w.excludes do if base.parsed_pattern_matches(p, requested) do return
	if type == .Updated {
		// A folder changes with everything in it, which has its own events
		st, error := base.win_stat(join(w.real_path, relative), false)
		if error != 0 || base.win_is_folder(st) do return
	}
	included := len(w.includes) == 0
	for p in w.includes do if base.parsed_pattern_matches(p, requested) do included = true
	if !included do return
	if n := len(changes); n > 0 && changes[n - 1].type == type && changes[n - 1].path == requested do return
	append(changes, Raw_File_Change{type, strings.clone(requested, heap())})
}
