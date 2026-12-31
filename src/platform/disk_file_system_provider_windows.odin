// Ported from vscode/src/vs/platform/files/node/diskFileSystemProvider.ts, common/diskFileSystemProvider.ts and
// vscode/src/vs/base/node/pfs.ts (MIT)
// The Windows counterpart of disk_file_system_provider_posix.odin. Files are opened so that others may read, write, move and delete them
// meanwhile, as on the other systems.
package platform

import "core:fmt"
import "core:path/slashpath"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:time"
import "hc:base"
import "hc:gfx"

@(private = "file")
Open_File :: struct {
	resource:   base.Uri, // owned, for writes
	writing:    bool,
	named_pipe: bool,
	has_read:   bool, // whether a pipe delivered data
	position:   i64,
	ticket:     Lock_Ticket,
}

// The files of this computer, for the scheme `file`.
Disk_File_System_Provider :: struct {
	using provider: File_System_Provider, // register this
	watcher:        Disk_Watcher,
	locks:          Keyed_Locks,
	mutex:          sync.Mutex, // for the fields below
	files:          map[int]^Open_File,
	can_flush:      bool,
}

disk_file_system_provider_create :: proc() -> ^Disk_File_System_Provider {
	p := new(Disk_File_System_Provider, heap())
	p.files.allocator = heap()
	p.can_flush = true
	p.provider = {
		data = p,
		capabilities = {
			.File_Read_Write, .File_Open_Read_Write_Close, .File_Folder_Copy, .File_Write_Unlock, .File_Append, .File_Atomic_Read,
			.File_Atomic_Write, .File_Atomic_Delete, .File_Atomic_Rename, .File_Clone, .File_Realpath, .Trash,
		},
		watch = disk_watch,
		stat = disk_stat,
		mkdir = disk_mkdir,
		readdir = disk_readdir,
		delete = disk_delete,
		rename = disk_rename,
		rename_file_atomic = disk_rename_file_atomic,
		copy = disk_copy,
		read_file = disk_read_file,
		write_file = disk_write_file,
		open = disk_open,
		close = disk_close,
		read = disk_read,
		write = disk_write,
		clone_file = disk_clone_file,
		realpath = disk_realpath,
	}
	disk_watcher_init(&p.watcher, p, proc(data: rawptr, changes: []File_Change) {
		base.fire(&(cast(^Disk_File_System_Provider)data).on_did_change_file, changes)
	}, proc(data: rawptr, message: string) {
		base.fire(&(cast(^Disk_File_System_Provider)data).on_did_watch_error, message)
	})
	return p
}

// After the file service, so that no operation uses it any more.
disk_file_system_provider_destroy :: proc(p: ^Disk_File_System_Provider) {
	disk_watcher_destroy(&p.watcher)
	for fd, file in p.files {
		win.CloseHandle(win.HANDLE(uintptr(fd)))
		base.uri_destroy(file.resource, heap())
		delete(file.ticket.key, heap())
		free(file, heap())
	}
	delete(p.files)
	keyed_locks_destroy(&p.locks)
	file_system_provider_destroy_events(&p.provider)
	free(p, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Helpers

@(private = "file")
self_of :: proc(data: rawptr) -> ^Disk_File_System_Provider {return cast(^Disk_File_System_Provider)data}

@(private = "file")
handle_of :: proc(fd: int) -> win.HANDLE {return win.HANDLE(uintptr(fd))}

@(private = "file")
to_path :: proc(resource: base.Uri) -> string {
	return base.path_normalize(base.uri_fs_path(resource, context.temp_allocator), context.temp_allocator)
}

@(private = "file")
error_code_of :: proc(error: base.Win_Error) -> File_System_Error_Code {
	switch error {
	case base.WIN_DIRECTORY: return .File_Not_A_Directory
	case base.WIN_FILE_EXISTS, base.WIN_ALREADY_EXISTS: return .File_Exists
	case base.WIN_ACCESS_DENIED, base.WIN_WRITE_PROTECT, base.WIN_SHARING_VIOLATION, base.WIN_LOCK_VIOLATION, 1314 /* privilege not held */: return .No_Permissions
	}
	return .File_Not_Found if base.win_is_missing(error) else .Unknown
}

@(private = "file")
error_text :: proc(error: base.Win_Error, call, path: string) -> string {
	return fmt.tprintf("%s (%d), %s '%s'", base.win_error_text(error), error, call, path)
}

@(private = "file")
system_error :: proc(error: base.Win_Error, call, path: string) -> base.Error {
	return file_error(error_code_of(error), "%s", error_text(error, call, path))
}

// If the error signals permission issues, see whether the file is write locked.
@(private = "file")
system_write_error :: proc(error: base.Win_Error, call, path: string) -> base.Error {
	code := error_code_of(error)
	if code == .No_Permissions {
		st, _, err := link_stat(path)
		if err == 0 && base.win_is_read_only(st) do code = .File_Write_Locked
	}
	return file_error(code, "%s", error_text(error, call, path))
}

@(private = "file")
Link_Kind :: enum u8 {
	None,
	Link,
	Dangling,
}

// Follows links, but falls back to the link itself when it leads nowhere.
@(private = "file")
link_stat :: proc(path: string) -> (st: base.Win_Stat, link: Link_Kind, err: base.Win_Error) {
	lst, link_error := base.win_stat(path, false)
	if link_error == 0 && !base.win_is_link(lst) do return lst, .None, 0
	st, err = base.win_stat(path, true)
	if err == 0 do return st, .Link if link_error == 0 else .None, 0
	// If the link points to a nonexistent file we still want to return it as result while setting dangling: true flag
	if link_error == 0 && (base.win_is_missing(err) || err == base.WIN_CANT_RESOLVE_LINK) do return lst, .Dangling, 0
	return
}

@(private = "file")
type_of_stat :: proc(st: base.Win_Stat, link: Link_Kind) -> (type: File_Types) {
	if link != .Dangling && st.is_disk do type = {.Directory} if base.win_is_folder(st) else {.File}
	// Always signal symbolic link as file type additionally
	if link != .None do type += {.Symbolic_Link}
	return
}

@(private = "file")
stat_of_path :: proc(path: string) -> (out: Provider_Stat, err: base.Error) {
	st, link, error := link_stat(path)
	if error != 0 do return {}, system_error(error, "stat", path)
	out = {type = type_of_stat(st, link), mtime = st.modified / 1_000_000, ctime = st.created / 1_000_000, size = st.size}
	// The attribute means something else for folders
	if base.win_is_read_only(st) && !base.win_is_folder(st) do out.permissions += {.Locked}
	if !base.win_is_folder(st) do for e in base.WIN_EXECUTABLE_EXTENSIONS do if len(path) > len(e) && strings.equal_fold(path[len(path) - len(e):], e) do out.permissions += {.Executable}
	return out, nil
}

// The path on disk, without links and with the right casing; `path` itself when it does not exist.
@(private)
real_path_of :: proc(path: string, allocator := context.allocator) -> string {
	if real, error := base.win_real_path(path, allocator); error == 0 do return real
	return strings.clone(path, allocator)
}

@(private = "file")
lock_resource :: proc(p: ^Disk_File_System_Provider, resource: base.Uri) -> Lock_Ticket {
	return keyed_locks_acquire(&p.locks, lock_key(&p.provider, resource))
}

// ---------------------------------------------------------------------------------------------------------------------
// Metadata

@(private = "file")
disk_stat :: proc(_: rawptr, resource: base.Uri) -> (Provider_Stat, base.Error) {
	return stat_of_path(to_path(resource))
}

@(private = "file")
disk_realpath :: proc(_: rawptr, resource: base.Uri) -> (string, base.Error) {
	path := to_path(resource)
	real, error := base.win_real_path(path, context.allocator)
	if error != 0 do return "", system_error(error, "realpath", path)
	return real, nil
}

@(private = "file")
disk_readdir :: proc(_: rawptr, resource: base.Uri, max_children: Maybe(int)) -> ([]Directory_Entry, base.Error) {
	path := to_path(resource)
	limit, has_limit := max_children.?
	children, error := base.win_read_folder(path, limit + 1 if has_limit else max(int))
	if error != 0 do return nil, system_error(error, "scandir", path)
	if has_limit && len(children) > limit do return nil, file_error(.File_Too_Large, "The folder contains more than %d entries.", limit)
	out := make([dynamic]Directory_Entry, 0, len(children))
	for child in children {
		st := base.Win_Stat{attributes = child.attributes, reparse_tag = child.reparse_tag, is_disk = true}
		link := Link_Kind.None
		if base.win_is_link(st) {
			// always resolve target the link points to if any
			err: base.Win_Error
			st, link, err = link_stat(slashpath.join({path, child.name}, context.temp_allocator))
			if err != 0 do continue
		}
		append(&out, Directory_Entry{strings.clone(child.name), type_of_stat(st, link)})
	}
	return out[:], nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading and writing

@(private = "file") TYPE_PIPE :: 3

@(private = "file")
open_for_read :: proc(path: string) -> (handle: win.HANDLE, size: i64, named_pipe: bool, err: base.Error) {
	// A server must not act in the name of the user when the path is a pipe: only identification
	IDENTIFICATION_ONLY :: 0x00100000 | 0x00010000
	handle = win.CreateFileW(base.win_path(path), win.GENERIC_READ, base.WIN_SHARE_ALL, nil, win.OPEN_EXISTING, base.WIN_OPEN_FOLDERS | IDENTIFICATION_ONLY, nil)
	if handle == win.INVALID_HANDLE_VALUE do return handle, 0, false, system_error(win.GetLastError(), "open", path)
	st, error := base.win_stat_handle(handle)
	if error != 0 do err = system_error(error, "fstat", path)
	else if base.win_is_folder(st) do err = file_error(.File_Is_A_Directory, "File is a directory")
	else if win.GetFileType(handle) == TYPE_PIPE do return handle, 0, true, nil
	else if !st.is_disk do err = file_error(.Unavailable, "File is not a regular file")
	if err != nil do win.CloseHandle(handle)
	return handle, st.size, false, err
}

// An existing file is emptied, not made again: it keeps its attributes, its other streams and who may read it
// (https://github.com/microsoft/vscode/issues/931, https://github.com/microsoft/vscode/issues/6363).
@(private = "file")
open_for_write :: proc(path: string, append_to: bool) -> (handle: win.HANDLE, named_pipe: bool, err: base.Error) {
	APPEND_DATA_ATTRIBUTES_SYNCHRONIZE :: 0x4 | 0x80 | 0x00100000
	IDENTIFICATION_ONLY :: 0x00100000 | 0x00010000
	NORMAL :: 0x80
	handle = win.CreateFileW(base.win_path(path), APPEND_DATA_ATTRIBUTES_SYNCHRONIZE if append_to else win.GENERIC_WRITE | win.FILE_READ_ATTRIBUTES, base.WIN_SHARE_ALL, nil, win.OPEN_ALWAYS, IDENTIFICATION_ONLY | NORMAL, nil)
	if handle == win.INVALID_HANDLE_VALUE {
		error := win.GetLastError()
		if error == 231 /* pipe busy */ do return handle, true, file_error(.Unavailable, "Named pipe has no reader")
		if st, _, e := link_stat(path); e == 0 && base.win_is_folder(st) do return handle, false, file_error(.File_Is_A_Directory, "File is a directory")
		return handle, false, system_write_error(error, "open", path)
	}
	if win.GetFileType(handle) == TYPE_PIPE do return handle, true, nil
	if !append_to && !win.SetEndOfFile(handle) {
		err = system_write_error(win.GetLastError(), "truncate", path)
		win.CloseHandle(handle)
	}
	return handle, false, err
}

@(private = "file")
is_cancelled :: proc(job: ^base.Job) -> bool {return job != nil && base.job_is_cancelled(job)}

// Every access says where, so that nobody depends on the position of the handle.
@(private = "file")
at_position :: proc(position: i64) -> (o: win.OVERLAPPED) {
	o.Offset, o.OffsetHigh = u32(u64(position)), u32(u64(position) >> 32)
	return
}

// Reads once. A pipe waits until its writer has caught up.
@(private = "file")
read_some :: proc(handle: win.HANDLE, named_pipe: bool, has_read: ^bool, buffer: []u8, position: i64, job: ^base.Job) -> (int, base.Error) {
	HANDLE_EOF :: 38
	PIPE_NOT_CONNECTED :: 233
	if len(buffer) == 0 do return 0, nil
	want := u32(min(len(buffer), 1 << 30))
	n: u32
	if !named_pipe {
		o := at_position(position)
		if win.ReadFile(handle, raw_data(buffer), want, &n, &o) do return int(n), nil
		error := win.GetLastError()
		if error == HANDLE_EOF do return 0, nil
		return 0, system_error(error, "read", "")
	}
	delay := 10
	for {
		available: u32
		if !win.PeekNamedPipe(handle, nil, 0, nil, &available, nil) {
			error := win.GetLastError()
			if error != base.WIN_BROKEN_PIPE && error != PIPE_NOT_CONNECTED do return 0, system_error(error, "read", "")
			// A pipe whose writer closed without writing tells nothing
			if !has_read^ do return 0, file_error(.Unavailable, "Named pipe has no data and no writer")
			return 0, nil
		}
		if available > 0 {
			if !win.ReadFile(handle, raw_data(buffer), min(want, available), &n, nil) do return 0, system_error(win.GetLastError(), "read", "")
			has_read^ = true
			return int(n), nil
		}
		if is_cancelled(job) do return 0, base.cancellation_error()
		time.sleep(time.Duration(delay) * time.Millisecond)
		delay = min(delay * 2, 100)
	}
}

@(private = "file")
disk_read_file :: proc(data: rawptr, resource: base.Uri, atomic: bool, job: ^base.Job) -> (content: []u8, err: base.Error) {
	p := self_of(data)
	// When the read should be atomic, await any pending locks for the resource and lock for the duration of the read
	ticket: Lock_Ticket
	if atomic do ticket = lock_resource(p, resource)
	defer keyed_locks_release(&p.locks, &ticket)
	handle, size, named_pipe := open_for_read(to_path(resource)) or_return
	defer win.CloseHandle(handle)
	out := make([dynamic]u8, int(size) + 1 if !named_pipe else 64 * 1024)
	defer if err != nil do delete(out)
	length := 0
	has_read := false
	for {
		if is_cancelled(job) do return nil, base.cancellation_error()
		if length == len(out) do resize(&out, max(len(out) * 2, 64 * 1024))
		n := read_some(handle, named_pipe, &has_read, out[length:], i64(length), job) or_return
		if n == 0 do break
		length += n
	}
	resize(&out, length)
	return out[:], nil
}

@(private = "file")
disk_write_file :: proc(data: rawptr, resource: base.Uri, content: []u8, options: File_Write_Options) -> base.Error {
	p := self_of(data)
	if options.atomic_postfix == "" do return write_whole_file(p, resource, content, options, false)
	// Atomic writes are unsupported for symbolic links because we need to ensure that the `rename` operation is atomic and that
	// only works if the link is on the same disk.
	_, link, error := link_stat(to_path(resource))
	if error == 0 && link != .None do return write_whole_file(p, resource, content, options, false)

	name := strings.concatenate({base.resources_basename(resource), options.atomic_postfix}, context.temp_allocator)
	temporary := base.resources_join_path(base.resources_dirname(resource, context.temp_allocator), name, allocator = context.temp_allocator)
	ticket := lock_resource(p, resource)
	defer keyed_locks_release(&p.locks, &ticket)
	temporary_ticket := lock_resource(p, temporary)
	defer keyed_locks_release(&p.locks, &temporary_ticket)
	// Write to temp resource first
	o := options
	o.create, o.overwrite = true, true
	write_whole_file(p, temporary, content, o, true) or_return
	// Rename over existing to ensure atomic replace
	if err := disk_rename(data, temporary, resource, true); err != nil {
		base.win_remove(to_path(temporary), false)
		return err
	}
	return nil
}

@(private = "file")
write_whole_file :: proc(p: ^Disk_File_System_Provider, resource: base.Uri, content: []u8, options: File_Write_Options, locked: bool) -> (err: base.Error) {
	path := to_path(resource)
	if !options.create || !options.overwrite {
		exists := base.win_exists(path)
		if exists && !options.overwrite do return file_error(.File_Exists, "File already exists")
		if !exists && !options.create do return file_error(.File_Not_Found, "File does not exist")
	}
	fd := open_file(p, resource, {write = true, unlock = options.unlock, append = options.append}, locked) or_return
	defer {
		close_err := disk_close(p, fd)
		if err == nil do err = close_err
		else do base.error_destroy(close_err)
	}
	written := 0
	for written < len(content) do written += disk_write(p, fd, i64(written), content[written:]) or_return
	return nil
}

@(private = "file")
disk_open :: proc(data: rawptr, resource: base.Uri, options: File_Open_Options) -> (int, base.Error) {
	return open_file(self_of(data), resource, options, false)
}

// Writes hold the lock of the resource until the file is closed, to prevent races when writing from multiple places.
@(private = "file")
open_file :: proc(p: ^Disk_File_System_Provider, resource: base.Uri, options: File_Open_Options, locked: bool) -> (fd: int, err: base.Error) {
	path := to_path(resource)
	ticket: Lock_Ticket
	if options.write && !locked do ticket = lock_resource(p, resource)
	defer if err != nil do keyed_locks_release(&p.locks, &ticket)
	handle: win.HANDLE
	named_pipe: bool
	if options.write {
		if options.unlock {
			READ_ONLY :: u32(0x1)
			st, _, error := link_stat(path)
			if error == 0 && base.win_is_read_only(st) {
				// A real path, because the attributes of a link are its own
				rest := st.attributes & ~READ_ONLY
				win.SetFileAttributesW(base.win_path(real_path_of(path, context.temp_allocator)), rest if rest != 0 else 0x80)
			}
		}
		handle, named_pipe = open_for_write(path, options.append) or_return
	} else {
		handle, _, named_pipe = open_for_read(path) or_return
	}
	fd = int(uintptr(handle))
	file := new(Open_File, heap())
	file^ = {writing = options.write, named_pipe = named_pipe, ticket = ticket}
	if options.write do file.resource = base.uri_clone(resource, heap())
	sync.mutex_lock(&p.mutex)
	p.files[fd] = file
	sync.mutex_unlock(&p.mutex)
	return fd, nil
}

@(private = "file")
file_of :: proc(p: ^Disk_File_System_Provider, fd: int) -> ^Open_File {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	return p.files[fd]
}

@(private = "file")
disk_close :: proc(data: rawptr, fd: int) -> base.Error {
	p := self_of(data)
	sync.mutex_lock(&p.mutex)
	file := p.files[fd]
	delete_key(&p.files, fd)
	flush := p.can_flush
	sync.mutex_unlock(&p.mutex)
	if file == nil do return system_error(base.WIN_INVALID_HANDLE, "close", "")
	// Flush the contents to disk if possible (https://github.com/microsoft/vscode/issues/9589). Named pipes have nothing to flush.
	if file.writing && !file.named_pipe && flush && !win.FlushFileBuffers(handle_of(fd)) {
		// In some exotic setups it is well possible that this fails: disable flushing
		sync.mutex_lock(&p.mutex)
		p.can_flush = false
		sync.mutex_unlock(&p.mutex)
	}
	error: base.Win_Error
	if !win.CloseHandle(handle_of(fd)) do error = win.GetLastError()
	keyed_locks_release(&p.locks, &file.ticket)
	base.uri_destroy(file.resource, heap())
	free(file, heap())
	return system_error(error, "close", "") if error != 0 else nil
}

@(private = "file")
disk_read :: proc(data: rawptr, fd: int, position: i64, buffer: []u8, job: ^base.Job) -> (int, base.Error) {
	file := file_of(self_of(data), fd)
	if file == nil do return 0, system_error(base.WIN_INVALID_HANDLE, "read", "")
	return read_some(handle_of(fd), file.named_pipe, &file.has_read, buffer, position, job)
}

@(private = "file")
disk_write :: proc(data: rawptr, fd: int, position: i64, buffer: []u8) -> (int, base.Error) {
	file := file_of(self_of(data), fd)
	if file == nil do return 0, system_error(base.WIN_INVALID_HANDLE, "write", "")
	written, retries := 0, 0
	for written < len(buffer) {
		rest := buffer[written:]
		n: u32
		o := at_position(position + i64(written)) // ignored by a handle that can only append
		if win.WriteFile(handle_of(fd), raw_data(rest), u32(min(len(rest), 1 << 30)), &n, nil if file.named_pipe else &o) {
			written += int(n)
			if !file.named_pipe do break
			continue
		}
		error := win.GetLastError()
		// The file to write to is truncated and thus empty: try hard to ensure the write succeeds. Data that reached a named pipe
		// cannot be taken back.
		if !file.named_pipe && retries < 3 {
			retries += 1
			time.sleep(100 * time.Millisecond)
			continue
		}
		return written, system_write_error(error, "write", to_path(file.resource))
	}
	return written, nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Folders, moving, copying and deleting

@(private = "file")
disk_mkdir :: proc(_: rawptr, resource: base.Uri) -> base.Error {
	path := to_path(resource)
	error := base.win_create_folder(path)
	return system_error(error, "mkdir", path) if error != 0 else nil
}

// Moves the path away first, which is fast and frees the name at once. The files are deleted later.
@(private = "file")
remove_by_moving :: proc(path, move_to: string) -> base.Win_Error {
	target := move_to
	if target == "" {
		folder := base.win_environment("TEMP")
		if folder == "" do return base.win_remove_recursively(path)
		target = slashpath.join({base.win_editor_path(folder), base.generate_uuid(context.temp_allocator)}, context.temp_allocator)
	}
	if !win.MoveFileExW(base.win_path(path), base.win_path(target), 0) { // no patience: deleting also works
		if base.win_is_missing(win.GetLastError()) && !link_exists(path) do return 0 // ignore - path to delete did not exist
		return base.win_remove_recursively(path)
	}
	base.main_queue_post(new_clone(strings.clone(target, heap()), heap()), proc(data: rawptr) {
		base.job_run(data, proc(job_data: rawptr, _: ^base.Job) {
			base.win_remove_recursively((cast(^string)job_data)^)
		}, proc(job_data: rawptr, _: bool) {
			delete((cast(^string)job_data)^, heap())
			free(job_data, heap())
		})
	})
	return 0
}

@(private = "file")
link_exists :: proc(path: string) -> bool {
	_, error := base.win_stat(path, false)
	return error == 0
}

@(private = "file")
is_root :: proc(path: string) -> bool {
	root := base.get_root(path, allocator = context.temp_allocator)
	return strings.trim_right(path, "/") == strings.trim_right(root, "/")
}

@(private = "file")
disk_delete :: proc(_: rawptr, resource: base.Uri, options: File_Delete_Options) -> base.Error {
	path := to_path(resource)
	if options.use_trash {
		if gfx.shell_trash(path) do return nil
		return file_error(.Unknown, "Failed to move '%s' to the recycle bin", path)
	}
	if options.recursive {
		if is_root(path) do return file_error(.Unknown, "rimraf - will refuse to recursively delete root")
		move_to := strings.concatenate({strings.trim_right(path, "/"), options.atomic_postfix}, context.temp_allocator) if options.atomic_postfix != "" else ""
		if error := remove_by_moving(path, move_to); error != 0 do return system_error(error, "rm", path)
		return nil
	}
	error := base.win_remove(path, true)
	return system_error(error, "unlink", path) if error != 0 else nil
}

@(private = "file")
validate_move_copy :: proc(from_path, to_path_: string, move, overwrite, atomic: bool) -> (from: Provider_Stat, err: base.Error) {
	from, err = stat_of_path(from_path)
	if err != nil {
		if atomic do return {}, err
		base.error_destroy(err)
		return {}, file_error(.File_Not_Found, "File to move/copy does not exist")
	}
	if atomic && .File not_in from.type do return {}, file_error(.Unavailable, "Atomic renames only support files.")
	if strings.equal_fold(from_path, to_path_) {
		// You can move the same file to the same location with different path case on case insensitive file systems
		if move do return from, nil
		return {}, file_error(.File_Exists, "File cannot be copied to same path with different path case")
	}
	to, to_err := stat_of_path(to_path_)
	if to_err != nil {
		if atomic && to_file_system_error_code(to_err) != .File_Not_Found do return {}, to_err
		base.error_destroy(to_err)
		return from, nil // target does not exist so we are good
	}
	if atomic && .File not_in to.type do return {}, file_error(.Unavailable, "Atomic renames only support replacing files.")
	if !overwrite {
		return {}, file_error(.File_Exists, "File at target already exists and thus will not be moved/copied to unless overwrite is specified")
	}
	// A file can replace a file without having to delete it first
	if .File in from.type && .File in to.type do return from, nil
	if error := remove_by_moving(to_path_, ""); error != 0 do return {}, system_error(error, "rm", to_path_)
	return from, nil
}

@(private = "file")
disk_rename :: proc(_: rawptr, from, to: base.Uri, overwrite: bool) -> base.Error {
	return rename_path(to_path(from), to_path(to), overwrite, false)
}

@(private = "file")
disk_rename_file_atomic :: proc(_: rawptr, from, to: base.Uri, overwrite: bool) -> base.Error {
	return rename_path(to_path(from), to_path(to), overwrite, true)
}

@(private = "file")
rename_path :: proc(from, to: string, overwrite, atomic: bool) -> base.Error {
	if from == to do return nil // simulate node.js behaviour here and do a no-op if paths match
	validate_move_copy(from, to, true, overwrite, atomic) or_return
	error := base.win_move(from, to, true)
	if error == 0 do return nil
	// Between volumes: copy and delete
	if !atomic && !strings.equal_fold(from, to) && error == base.WIN_NOT_SAME_DEVICE {
		if error = copy_recursively(from, to, false); error == 0 {
			remove_by_moving(from, "")
			return nil
		}
	}
	return readable_error(error, "move", "rename", from, to)
}

// Rewrites some typical errors that can happen especially around symlinks to something the user can better understand.
@(private = "file")
readable_error :: proc(error: base.Win_Error, verb, call, from, to: string) -> base.Error {
	text := error_text(error, call, from)
	switch error {
	case base.WIN_INVALID_PARAMETER, base.WIN_NAME_TOO_LONG, base.WIN_SHARING_VIOLATION, base.WIN_INVALID_NAME:
		return file_error(.Unknown, "Unable to %s '%s' into '%s' (%s).", verb, base.path_basename(from), base.path_basename(base.path_dirname(to)), text)
	}
	return file_error(error_code_of(error), "%s", text)
}

@(private = "file")
disk_copy :: proc(_: rawptr, from, to: base.Uri, overwrite: bool) -> base.Error {
	from_path, target := to_path(from), to_path(to)
	if from_path == target do return nil // simulate node.js behaviour here and do a no-op if paths match
	validate_move_copy(from_path, target, false, overwrite, false) or_return
	if error := copy_recursively(from_path, target, true); error != 0 do return readable_error(error, "copy", "copyfile", from_path, target)
	return nil
}

@(private = "file")
copy_recursively :: proc(from, to: string, preserve_symlinks: bool) -> base.Win_Error {
	Copy :: struct {
		preserve_symlinks: bool,
		handled:           map[string]bool, // to prevent endless cycles through links
	}
	run :: proc(state: ^Copy, from, to: string) -> base.Win_Error {
		st, link, error := link_stat(from)
		if error != 0 do return error
		if link == .Dangling && !state.preserve_symlinks do return 0 // broken symlinks are ignored
		if link != .None && state.preserve_symlinks {
			target, is_junction, link_error := base.win_read_link(from)
			if link_error == 0 {
				base.win_remove(to, true) // like cp, replace what is there
				if link_error = base.win_create_link(to, target, is_junction || base.win_is_folder(st)); link_error == 0 do return 0
			}
			// Making links needs a right that most people do not have: copy what it leads to, as upstream does
			if link == .Dangling do return link_error
		}
		if link != .None {
			// A link to a folder above would never end under ever new names, so the place counts
			real, real_error := base.win_real_path(from)
			if real_error != 0 do real = from
			if real in state.handled do return 0
			state.handled[strings.clone(real, context.temp_allocator)] = true
		}
		if base.win_is_folder(st) {
			if e := base.win_create_folder(to); e != 0 && e != base.WIN_ALREADY_EXISTS do return e
			children, read_error := base.win_read_folder(from)
			if read_error != 0 do return read_error
			for child in children {
				if e := run(state, slashpath.join({from, child.name}, context.temp_allocator), slashpath.join({to, child.name}, context.temp_allocator)); e != 0 do return e
			}
			return 0
		}
		if !st.is_disk do return base.WIN_NOT_SUPPORTED
		return copy_one_file(from, to)
	}
	state := Copy{preserve_symlinks = preserve_symlinks}
	state.handled.allocator = context.temp_allocator
	return run(&state, from, to)
}

// With attributes and all streams. Shares the blocks on volumes that can.
@(private = "file")
copy_one_file :: proc(from, to: string) -> base.Win_Error {
	return 0 if win.CopyFileExW(base.win_path(from), base.win_path(to), nil, nil, nil, 0) else win.GetLastError()
}

@(private = "file")
disk_clone_file :: proc(data: rawptr, from, to: base.Uri) -> base.Error {
	p := self_of(data)
	from_path, target := to_path(from), to_path(to)
	if strings.equal_fold(from_path, target) do return nil // cloning is only supported `from` and `to` are different files
	from_ticket := lock_resource(p, from)
	defer keyed_locks_release(&p.locks, &from_ticket)
	to_ticket := lock_resource(p, to)
	defer keyed_locks_release(&p.locks, &to_ticket)
	error := copy_one_file(from_path, target)
	if error == base.WIN_PATH_NOT_FOUND {
		// optimistically assumed that parent folders exist
		if error = base.win_create_folders(base.path_dirname(target)); error == 0 do error = copy_one_file(from_path, target)
	}
	return system_error(error, "copyfile", from_path) if error != 0 else nil
}

@(private = "file")
disk_watch :: proc(data: rawptr, resource: base.Uri, options: Watch_Options) -> base.Disposable {
	path := to_path(resource)
	if !is_root(path) do path = strings.trim_suffix(path, "/")
	return disk_watcher_watch(&self_of(data).watcher, path, options)
}
