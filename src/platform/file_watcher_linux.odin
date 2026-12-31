// Written for Hypercode: watches folders with inotify, in place of the @parcel/watcher and node.js watchers of
// vscode/src/vs/platform/files/node/watcher (MIT)
//
// The system only allows a few inotify instances per user, so all requests share one, served by one thread that lives as long as the
// process. inotify watches single folders: the thread keeps a tree of the folders of each request with what it has seen in them. Events
// are gathered for a moment and then only say where to look; the state on disk decides what is reported. That also repairs the tree when
// the system drops events: everything is compared again, and only what differs is reported.
package platform

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "hc:base"

foreign import libc_inotify "system:c"

@(private = "file", default_calling_convention = "c")
foreign libc_inotify {
	inotify_init1 :: proc(flags: c.int) -> posix.FD ---
	inotify_add_watch :: proc(fd: posix.FD, path: cstring, mask: u32) -> i32 ---
	inotify_rm_watch :: proc(fd: posix.FD, watch: i32) -> c.int ---
}

@(private = "file") IN_NONBLOCK :: 0o4000
@(private = "file") IN_CLOEXEC :: 0o2000000

@(private = "file") IN_MODIFY :: 0x2
@(private = "file") IN_ATTRIB :: 0x4
@(private = "file") IN_CLOSE_WRITE :: 0x8
@(private = "file") IN_MOVED_FROM :: 0x40
@(private = "file") IN_MOVED_TO :: 0x80
@(private = "file") IN_CREATE :: 0x100
@(private = "file") IN_DELETE :: 0x200
@(private = "file") IN_DELETE_SELF :: 0x400
@(private = "file") IN_MOVE_SELF :: 0x800
@(private = "file") IN_UNMOUNT :: 0x2000
@(private = "file") IN_Q_OVERFLOW :: 0x4000
@(private = "file") IN_IGNORED :: 0x8000
@(private = "file") IN_ONLYDIR :: 0x1000000
@(private = "file") IN_DONT_FOLLOW :: 0x2000000
@(private = "file") IN_EXCL_UNLINK :: 0x4000000

// The same for every folder, because two requests may share one watch of the system.
@(private = "file")
WATCHED :: u32(
	IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF |
	IN_ONLYDIR | IN_DONT_FOLLOW | IN_EXCL_UNLINK,
)

@(private = "file") LATENCY :: 50 * time.Millisecond // as the FSEvents stream on macOS

@(private = "file")
Event_Header :: struct {
	watch:  i32,
	mask:   u32,
	cookie: u32,
	length: u32, // of the name that follows, with zeros at its end
}

@(private = "file")
Entry :: struct {
	inode:  u64,
	device: u64,
	ctime:  i64, // of the last change that was seen
	folder: ^Folder, // of a recursive request; owned
	seen:   u32, // the round of `sync_folder` that found it
}

@(private = "file")
Folder :: struct {
	request:  ^Native_Watch,
	parent:   ^Folder, // nil for the root
	name:     string, // borrowed from the key in the parent
	watch:    i32, // of the system; 0 = none
	children: map[string]Entry, // the keys are owned
	round:    u32,
}

@(private)
Native_Watch :: struct {
	refs:       int, // atomic: the instance, the thread and the messages under way
	stopped:    bool, // atomic
	instance:   ^Watcher_Instance, // main thread; nil after the stop
	path:       string, // as requested, owned
	real_path:  string, // on disk, owned
	only_file:  string, // the name when one file is watched; part of `path`
	recursive:  bool,
	excludes:   []base.Parsed_Pattern,
	includes:   []base.Parsed_Pattern,
	// Of the thread
	root:       ^Folder,
	changes:    [dynamic]Raw_File_Change, // owned paths
	error:      string, // a literal
	limit_told: bool,
}

@(private = "file")
Command :: struct {
	watch: ^Native_Watch,
	stop:  bool,
}

@(private = "file")
service: struct {
	mutex:    sync.Mutex,
	commands: [dynamic]Command, // guarded by `mutex`
	started:  bool, // main thread
	fd:       posix.FD,
	wake:     [2]posix.FD,
	// Of the thread
	folders:  map[i32][dynamic]^Folder, // by watch of the system
	requests: [dynamic]^Native_Watch,
	arena:    virtual.Arena, // scratch, freed after each round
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

// A name is bytes on Linux: another form of it would be another file. Returns `path` itself.
@(private)
path_to_nfc :: proc(path: string, allocator := context.allocator) -> string {return path}

@(private = "file")
service_start :: proc() -> bool {
	if service.started do return true
	fd := inotify_init1(IN_NONBLOCK | IN_CLOEXEC)
	if fd < 0 do return false
	ok := posix.pipe(&service.wake) == .OK
	if ok {
		for end in service.wake {
			posix.fcntl(end, .SETFD, c.int(posix.FD_CLOEXEC))
			posix.fcntl(end, .SETFL, posix.fcntl(end, .GETFL) | c.int(posix.O_NONBLOCK))
		}
		service.fd = fd
		service.commands.allocator = heap()
		service.folders.allocator = heap()
		service.requests.allocator = heap()
		ok = thread.create_and_start(watch_thread, self_cleanup = true, name = "file watcher") != nil
		if !ok do for end in service.wake do posix.close(end)
	}
	if !ok {
		posix.close(fd)
		return false
	}
	service.started = true
	return true
}

@(private = "file")
command_send :: proc(command: Command) {
	sync.mutex_lock(&service.mutex)
	append(&service.commands, command)
	sync.mutex_unlock(&service.mutex)
	byte := [1]u8{0}
	posix.write(service.wake[1], &byte[0], 1) // a full pipe already means "awake"
}

// nil when the system refuses.
@(private)
native_watch_start :: proc(instance: ^Watcher_Instance, request: ^Watch_Request) -> ^Native_Watch {
	if !service_start() do return nil
	w := new(Native_Watch, heap())
	w.refs = 2 // the instance and the thread
	w.instance = instance
	w.recursive = request.recursive
	w.changes.allocator = heap()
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
	for e, i in request.excludes do w.excludes[i] = parse_watcher_pattern(request.path, e, false)
	w.includes = make([]base.Parsed_Pattern, len(request.includes), heap())
	for p, i in request.includes do w.includes[i] = parse_watcher_pattern(request.path, p, false)
	command_send({watch = w}) // the thread looks at the folder first; changes count from then on
	return w
}

// Accepts nil. No changes are reported afterwards.
@(private)
native_watch_stop :: proc(w: ^Native_Watch) {
	if w == nil do return
	w.instance = nil
	sync.atomic_store(&w.stopped, true)
	command_send({watch = w, stop = true})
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
	delete(w.changes)
	delete(w.path, heap())
	delete(w.real_path, heap())
	free(w, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Messages to the main thread

// Owns everything.
@(private = "file")
Batch :: struct {
	watch:   ^Native_Watch,
	changes: [dynamic]Raw_File_Change,
	error:   string,
}

@(private = "file")
send_changes :: proc(w: ^Native_Watch) {
	if len(w.changes) == 0 && w.error == "" do return
	b := new(Batch, heap())
	b.watch, b.changes, b.error = w, w.changes, w.error
	w.changes = make([dynamic]Raw_File_Change, heap())
	w.error = ""
	sync.atomic_add(&w.refs, 1)
	base.main_queue_post(b, proc(data: rawptr) {
		b := cast(^Batch)data
		if b.watch.instance != nil && b.error != "" do watcher_instance_on_error(b.watch.instance, b.error)
		if b.watch.instance != nil do watcher_instance_on_changes(b.watch.instance, b.changes[:])
		for change in b.changes do delete(change.path, heap())
		delete(b.changes)
		native_release(b.watch)
		free(b, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The thread

@(private = "file")
Pending_Key :: struct {
	watch: i32,
	name:  string, // "" = the folder itself; scratch
}

@(private = "file")
Pending :: struct {
	order:    [dynamic]Pending_Key,
	masks:    map[Pending_Key]u32,
	overflow: bool,
}

@(private = "file")
watch_thread :: proc() {
	context.allocator = heap()
	context.temp_allocator = virtual.arena_allocator(&service.arena)
	buffer := make([]u8, 256 * 1024, heap())
	for {
		wait(-1)
		pending: Pending
		pending.order.allocator = context.temp_allocator
		pending.masks.allocator = context.temp_allocator
		// Emptying the queue of the system all the time keeps it from overflowing
		if read_events(&pending, buffer) {
			end := time.tick_add(time.tick_now(), LATENCY)
			for {
				rest := time.tick_diff(time.tick_now(), end)
				if rest <= 0 do break
				wait(c.int(rest / time.Millisecond) + 1, commands = false)
				read_events(&pending, buffer)
			}
		}
		run_commands()
		handle(&pending)
		for w in service.requests do send_changes(w)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
wait :: proc(timeout: c.int, commands := true) {
	fds := [2]posix.pollfd{{fd = service.fd, events = {.IN}}, {fd = service.wake[0] if commands else -1, events = {.IN}}}
	posix.poll(&fds[0], len(fds), timeout)
	if fds[1].revents != {} {
		drain: [256]u8
		for posix.read(service.wake[0], &drain[0], len(drain)) > 0 {}
	}
}

@(private = "file")
read_events :: proc(pending: ^Pending, buffer: []u8) -> (any: bool) {
	for {
		n := posix.read(service.fd, raw_data(buffer), len(buffer))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return
		any = true
		for at := 0; at + size_of(Event_Header) <= n; {
			header: Event_Header
			runtime.mem_copy(&header, &buffer[at], size_of(header))
			at += size_of(header)
			name := buffer[at:at + int(header.length)]
			at += int(header.length)
			if header.mask & IN_Q_OVERFLOW != 0 do pending.overflow = true
			if header.watch not_in service.folders do continue // removed by us
			key := Pending_Key{header.watch, string(name)}
			if end := strings.index_byte(key.name, 0); end >= 0 do key.name = key.name[:end]
			if mask, exists := &pending.masks[key]; exists {
				mask^ |= header.mask
				continue
			}
			key.name = strings.clone(key.name, context.temp_allocator)
			pending.masks[key] = header.mask
			append(&pending.order, key)
		}
	}
}

@(private = "file")
run_commands :: proc() {
	sync.mutex_lock(&service.mutex)
	commands := make([]Command, len(service.commands), context.temp_allocator)
	copy(commands, service.commands[:])
	clear(&service.commands)
	sync.mutex_unlock(&service.mutex)
	for command in commands {
		w := command.watch
		if !command.stop {
			append(&service.requests, w)
			w.root = folder_create(w, nil, "")
			sync_folder(w.root, false)
			continue
		}
		for r, i in service.requests do if r == w {
			unordered_remove(&service.requests, i)
			break
		}
		folder_destroy(w.root)
		w.root = nil
		for change in w.changes do delete(change.path, heap())
		clear(&w.changes)
		base.main_queue_post(w, proc(data: rawptr) {native_release(cast(^Native_Watch)data)})
	}
}

@(private = "file")
handle :: proc(pending: ^Pending) {
	for key in pending.order {
		mask := pending.masks[key]
		folders, known := service.folders[key.watch]
		if !known do continue // removed meanwhile
		// The list changes on the way, and its folders may go away with others
		for folder in clone_folders(folders[:]) {
			if !is_attached(folder, key.watch) do continue
			if key.name != "" do look_at(folder, key.name, mask, true)
			else if folder.parent == nil do check_root(folder.request, mask)
			else if mask & (IN_IGNORED | IN_UNMOUNT) != 0 && key.watch == folder.watch {
				// Deleted, which its parent hears too, or what was mounted there has gone
				folder_detach(folder)
				sync_folder(folder, true)
			}
		}
	}
	if pending.overflow {
		for w in service.requests {
			if w.root == nil do continue
			check_root(w, 0)
			sync_folder(w.root, true)
		}
	}
}

@(private = "file")
clone_folders :: proc(folders: []^Folder) -> []^Folder {
	out := make([]^Folder, len(folders), context.temp_allocator)
	copy(out, folders)
	return out
}

@(private = "file")
is_attached :: proc(folder: ^Folder, watch: i32) -> bool {
	folders := service.folders[watch]
	for f in folders do if f == folder do return true
	return false
}

// The folder of the request has gone, or another one has taken its place.
@(private = "file")
check_root :: proc(w: ^Native_Watch, mask: u32) {
	if mask != 0 && mask & (IN_DELETE_SELF | IN_MOVE_SELF | IN_IGNORED | IN_UNMOUNT) == 0 do return
	if native_watch_is_path_valid(w.real_path, true) {
		// The old one may still be watched under its new name
		if mask != 0 {
			folder_detach(w.root)
			sync_folder(w.root, true)
		}
		return
	}
	if len(w.root.children) == 0 && w.root.watch == 0 do return // told already
	folder_destroy(w.root)
	w.root = folder_create(w, nil, "")
	append(&w.changes, Raw_File_Change{.Deleted, strings.clone(w.path, heap())})
}

// ---------------------------------------------------------------------------------------------------------------------
// The tree of a request

@(private = "file")
folder_create :: proc(w: ^Native_Watch, parent: ^Folder, name: string) -> ^Folder {
	f := new(Folder, heap())
	f.request, f.parent, f.name = w, parent, name
	f.children.allocator = heap()
	return f
}

// Accepts nil.
@(private = "file")
folder_destroy :: proc(f: ^Folder) {
	if f == nil do return
	folder_detach(f)
	for name, entry in f.children {
		folder_destroy(entry.folder)
		delete(name, heap())
	}
	delete(f.children)
	free(f, heap())
}

@(private = "file")
folder_detach :: proc(f: ^Folder) {
	if f.watch == 0 do return
	watch := f.watch
	f.watch = 0
	folders, known := &service.folders[watch]
	if !known do return
	for other, i in folders do if other == f {
		unordered_remove(folders, i)
		break
	}
	if len(folders) > 0 do return
	delete(folders^)
	delete_key(&service.folders, watch)
	inotify_rm_watch(service.fd, watch) // fails when the system has removed it
}

// False when the system refuses, also for something that is no folder any more.
@(private = "file")
folder_attach :: proc(f: ^Folder, path: string) -> bool {
	watch := inotify_add_watch(service.fd, strings.clone_to_cstring(path, context.temp_allocator), WATCHED)
	if watch < 0 {
		if posix.errno() == .ENOSPC && !f.request.limit_told {
			f.request.limit_told = true
			f.request.error = "Inotify limit reached (ENOSPC): some folders are not watched. Raise fs.inotify.max_user_watches or exclude folders with the 'files.watcherExclude' setting."
		}
		folder_detach(f)
		return false
	}
	if watch == f.watch do return true
	folder_detach(f) // it watched a folder that was here before
	f.watch = watch
	if watch not_in service.folders do service.folders[watch] = make([dynamic]^Folder, heap())
	append(&service.folders[watch], f)
	return true
}

// Below `real_path`, with a slash in front; "" for the root.
@(private = "file")
relative_path :: proc(f: ^Folder, name: string) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	if name != "" do append(&parts, name, "/")
	for at := f; at.parent != nil; at = at.parent do append(&parts, at.name, "/")
	#reverse for part, i in parts do if i < len(parts) / 2 do parts[i], parts[len(parts) - 1 - i] = parts[len(parts) - 1 - i], part
	return strings.concatenate(parts[:], context.temp_allocator)
}

@(private = "file")
join_root :: proc(root, relative: string) -> string {
	if relative == "" do return root
	return strings.concatenate({"" if root == "/" else root, relative}, context.temp_allocator)
}

// The path as the request would write it.
@(private = "file")
requested_path :: proc(w: ^Native_Watch, relative: string) -> string {
	root := w.path if w.only_file == "" else w.path[:max(len(w.path) - len(w.only_file) - 1, 1)]
	return join_root(root, relative)
}

@(private = "file")
is_excluded :: proc(w: ^Native_Watch, path: string) -> bool {
	for p in w.excludes do if base.parsed_pattern_matches(p, path) do return true
	return false
}

@(private = "file")
report :: proc(w: ^Native_Watch, type: File_Change_Type, requested: string) {
	included := len(w.includes) == 0
	for p in w.includes do if base.parsed_pattern_matches(p, requested) do included = true
	if included do append(&w.changes, Raw_File_Change{type, strings.clone(requested, heap())})
}

// Watches a folder and compares it with what is known about it. Without `tell` the differences are only remembered.
@(private = "file")
sync_folder :: proc(f: ^Folder, tell: bool) {
	w := f.request
	if sync.atomic_load(&w.stopped) do return
	scratch := virtual.arena_temp_begin(&service.arena)
	defer virtual.arena_temp_end(scratch)
	path := join_root(w.real_path, relative_path(f, ""))
	if !folder_attach(f, path) && f.parent != nil && len(f.children) == 0 do return // nobody would tell what happens there
	dir := posix.opendir(strings.clone_to_cstring(path, context.temp_allocator))
	if dir == nil do return
	names := make([dynamic]string, context.temp_allocator)
	for {
		entry := posix.readdir(dir)
		if entry == nil do break
		name := string(cstring(raw_data(entry.d_name[:])))
		if name != "." && name != ".." && (w.only_file == "" || name == w.only_file) do append(&names, strings.clone(name, context.temp_allocator))
	}
	posix.closedir(dir)
	f.round += 1
	for name in names {
		inner := virtual.arena_temp_begin(&service.arena)
		look_at(f, name, 0, tell)
		virtual.arena_temp_end(inner)
		if entry, ok := &f.children[name]; ok do entry.seen = f.round
	}
	gone := make([dynamic]string, context.temp_allocator)
	for name, entry in f.children do if entry.seen != f.round do append(&gone, strings.clone(name, context.temp_allocator))
	for name in gone do look_at(f, name, 0, tell)
}

// Compares one name with what is known about it. `mask` is what the system said, 0 when nobody said anything.
@(private = "file")
look_at :: proc(f: ^Folder, name: string, mask: u32, tell: bool) {
	w := f.request
	if w.only_file != "" && name != w.only_file do return
	relative := relative_path(f, name)
	requested := requested_path(w, relative)
	if is_excluded(w, requested) do return

	st: posix.stat_t
	exists := posix.lstat(strings.clone_to_cstring(join_root(w.real_path, relative), context.temp_allocator), &st) == .OK
	entry, was_known := &f.children[name]
	if !exists {
		if !was_known do return // created and deleted in one go
		key, value := delete_key(&f.children, name)
		if tell do report_gone_below(value.folder)
		folder_destroy(value.folder)
		delete(key, heap())
		if tell do report(w, .Deleted, requested)
		return
	}
	is_folder := bool(posix.S_ISDIR(st.st_mode))
	now := Entry {
		inode  = u64(st.st_ino),
		device = u64(st.st_dev),
		ctime  = i64(st.st_ctim.tv_sec) * 1_000_000_000 + i64(st.st_ctim.tv_nsec),
	}
	if !was_known {
		key := strings.clone(name, heap())
		if is_folder && w.recursive do now.folder = folder_create(w, f, key)
		now.seen = f.round
		f.children[key] = now
		if tell do report(w, .Added, requested)
		// What is in a new folder may have come before we watched it. A folder that was moved here is one change, as on macOS.
		if now.folder != nil do sync_folder(now.folder, tell && mask & IN_MOVED_TO == 0)
		return
	}
	previous := entry^
	now.seen = previous.seen
	now.folder = previous.folder
	replaced := previous.inode != now.inode || previous.device != now.device
	sync_below := false
	if is_folder && w.recursive {
		if now.folder == nil do now.folder = folder_create(w, f, key_of(f, name))
		sync_below = replaced || previous.folder == nil || now.folder.watch == 0
	} else if now.folder != nil {
		if tell do report_gone_below(now.folder)
		folder_destroy(now.folder) // a file has taken its place
		now.folder = nil
	}
	entry^ = now
	// The clock of the volume is coarse: when the system tells of a change, the time need not differ. That of a folder changes with
	// everything in it.
	changed := mask & (IN_MODIFY | IN_ATTRIB) != 0 || replaced || !is_folder && previous.ctime != now.ctime
	if changed && tell do report(w, .Updated, requested)
	if sync_below || mask == 0 && now.folder != nil do sync_folder(now.folder, tell)
}

// Everything in a folder that has gone. coalesce_file_changes drops it again next to the deletion of the folder, but it has to know: a file
// that was new a moment ago would otherwise be reported after that deletion.
@(private = "file")
report_gone_below :: proc(f: ^Folder) {
	if f == nil do return
	for name, entry in f.children {
		report_gone_below(entry.folder)
		report(f.request, .Deleted, requested_path(f.request, relative_path(f, name)))
	}
}

@(private = "file")
key_of :: proc(f: ^Folder, name: string) -> string {
	for key in f.children do if key == name do return key
	return ""
}
