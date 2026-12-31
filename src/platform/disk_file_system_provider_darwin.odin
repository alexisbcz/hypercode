// Ported from vscode/src/vs/platform/files/node/diskFileSystemProvider.ts, common/diskFileSystemProvider.ts and
// vscode/src/vs/base/node/pfs.ts (MIT)
package platform

import "core:c"
import "core:fmt"
import "core:path/slashpath"
import "core:strings"
import "core:sync"
import "core:sys/darwin"
import "core:sys/posix"
import "core:time"
import "hc:base"
import "hc:gfx"

foreign import provider_System "system:System"

@(private = "file")
@(default_calling_convention = "c")
foreign provider_System {
	@(link_name = "fcntl")
	fcntl_c :: proc(fd: posix.FD, command: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "rename")
	rename_c :: proc(from, to: cstring) -> c.int ---
}

@(private = "file") F_FULLFSYNC :: 51
@(private = "file") F_GETPATH :: 50
@(private = "file") O_EVTONLY :: 0x8000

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
		posix.close(posix.FD(fd))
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
to_path :: proc(resource: base.Uri) -> string {
	return base.posix_normalize(base.uri_fs_path(resource, context.temp_allocator), context.temp_allocator)
}

@(private = "file")
c_path :: proc(path: string) -> cstring {return strings.clone_to_cstring(path, context.temp_allocator)}

@(private = "file")
error_code_of :: proc(errno: posix.Errno) -> File_System_Error_Code {
	#partial switch errno {
	case .ENOENT: return .File_Not_Found
	case .EISDIR: return .File_Is_A_Directory
	case .ENOTDIR: return .File_Not_A_Directory
	case .EEXIST: return .File_Exists
	case .EPERM, .EACCES: return .No_Permissions
	}
	return .Unknown
}

@(private = "file")
errno_text :: proc(errno: posix.Errno, call, path: string) -> string {
	return fmt.tprintf("%v: %s, %s '%s'", errno, base.text_to_lower_case(string(posix.strerror(errno)), context.temp_allocator), call, path)
}

@(private = "file")
errno_error :: proc(errno: posix.Errno, call, path: string) -> base.Error {
	return file_error(error_code_of(errno), "%s", errno_text(errno, call, path))
}

// If the error signals permission issues, see whether the file is write locked.
@(private = "file")
errno_write_error :: proc(errno: posix.Errno, call, path: string) -> base.Error {
	code := error_code_of(errno)
	if code == .No_Permissions {
		st, _, err := link_stat(path)
		if err == .NONE && .IWUSR not_in st.st_mode do code = .File_Write_Locked
	}
	return file_error(code, "%s", errno_text(errno, call, path))
}

@(private = "file")
Link_Kind :: enum u8 {
	None,
	Link,
	Dangling,
}

// Follows links, but falls back to the link itself when it leads nowhere.
@(private = "file")
link_stat :: proc(path: string) -> (st: posix.stat_t, link: Link_Kind, err: posix.Errno) {
	p := c_path(path)
	lst: posix.stat_t
	has_link_stat := posix.lstat(p, &lst) == .OK
	if has_link_stat && !posix.S_ISLNK(lst.st_mode) do return lst, .None, .NONE
	// If the stat is a symbolic link or failed to stat, use stat() which for symbolic links will stat the target they point to
	if posix.stat(p, &st) == .OK do return st, .Link if has_link_stat else .None, .NONE
	err = posix.errno()
	// If the link points to a nonexistent file we still want to return it as result while setting dangling: true flag
	if err == .ENOENT && has_link_stat do return lst, .Dangling, .NONE
	return
}

@(private = "file")
type_of_stat :: proc(st: ^posix.stat_t, link: Link_Kind) -> (type: File_Types) {
	if link != .Dangling {
		if posix.S_ISREG(st.st_mode) do type = {.File}
		else if posix.S_ISDIR(st.st_mode) do type = {.Directory}
	}
	// Always signal symbolic link as file type additionally
	if link != .None do type += {.Symbolic_Link}
	return
}

@(private = "file")
milliseconds :: proc(t: posix.timespec) -> i64 {
	return i64(t.tv_sec) * 1000 + i64(t.tv_nsec) / 1_000_000
}

@(private = "file")
stat_of_path :: proc(path: string) -> (out: Provider_Stat, err: base.Error) {
	st, link, errno := link_stat(path)
	if errno != .NONE do return {}, errno_error(errno, "stat", path)
	out = {type = type_of_stat(&st, link), mtime = milliseconds(st.st_mtim), ctime = milliseconds(st.st_birthtimespec), size = i64(st.st_size)}
	if .IWUSR not_in st.st_mode do out.permissions += {.Locked}
	if st.st_mode & {.IXUSR, .IXGRP, .IXOTH} != {} do out.permissions += {.Executable}
	return out, nil
}

// The path on disk, without links and with the right casing; `path` itself when it does not exist.
@(private)
real_path_of :: proc(path: string, allocator := context.allocator) -> string {
	fd := posix.open(c_path(path), transmute(posix.O_Flags)c.int(O_EVTONLY) + {.CLOEXEC})
	if fd < 0 do return strings.clone(path, allocator)
	defer posix.close(fd)
	buffer: [1024]u8
	if fcntl_c(fd, F_GETPATH, raw_data(buffer[:])) < 0 do return strings.clone(path, allocator)
	return strings.clone(string(cstring(raw_data(buffer[:]))), allocator)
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
	buffer: [1024]u8
	resolved := posix.realpath(c_path(path), raw_data(buffer[:]))
	if resolved == nil do return "", errno_error(posix.errno(), "realpath", path)
	return strings.clone(string(resolved)), nil
}

// Names in NFC. The caller owns them (temp allocator).
@(private = "file")
Child :: struct {
	name: string,
	type: posix.D_Type,
}

@(private = "file")
read_folder :: proc(path: string, limit := max(int)) -> ([]Child, posix.Errno) {
	dir := posix.opendir(c_path(path))
	if dir == nil do return nil, posix.errno()
	defer posix.closedir(dir)
	out := make([dynamic]Child, context.temp_allocator)
	for len(out) < limit {
		posix.set_errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {
			if errno := posix.errno(); errno != .NONE do return nil, errno
			break
		}
		name := string(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." do continue
		append(&out, Child{path_to_nfc(strings.clone(name, context.temp_allocator), context.temp_allocator), entry.d_type})
	}
	return out[:], .NONE
}

@(private = "file")
disk_readdir :: proc(_: rawptr, resource: base.Uri, max_children: Maybe(int)) -> ([]Directory_Entry, base.Error) {
	path := to_path(resource)
	limit, has_limit := max_children.?
	children, errno := read_folder(path, limit + 1 if has_limit else max(int))
	if errno != .NONE do return nil, errno_error(errno, "scandir", path)
	if has_limit && len(children) > limit do return nil, file_error(.File_Too_Large, "The folder contains more than %d entries.", limit)
	out := make([dynamic]Directory_Entry, 0, len(children))
	for child in children {
		type: File_Types
		#partial switch child.type {
		case .REG: type = {.File}
		case .DIR: type = {.Directory}
		case .LNK, .UNKNOWN:
			// always resolve target the link points to if any
			st, link, err := link_stat(slashpath.join({path, child.name}, context.temp_allocator))
			if err != .NONE do continue
			type = type_of_stat(&st, link)
		}
		append(&out, Directory_Entry{strings.clone(child.name), type})
	}
	return out[:], nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading and writing

@(private = "file")
open_for_read :: proc(path: string) -> (fd: posix.FD, named_pipe: bool, err: base.Error) {
	// Open non-blocking so that opening a named pipe without a writer does not block
	fd = posix.open(c_path(path), {.NONBLOCK, .CLOEXEC})
	if fd < 0 do return fd, false, errno_error(posix.errno(), "open", path)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK do err = errno_error(posix.errno(), "fstat", path)
	else if posix.S_ISDIR(st.st_mode) do err = file_error(.File_Is_A_Directory, "File is a directory")
	else if posix.S_ISFIFO(st.st_mode) do return fd, true, nil
	else if !posix.S_ISREG(st.st_mode) do err = file_error(.Unavailable, "File is not a regular file")
	if err != nil do posix.close(fd)
	return
}

@(private = "file")
open_for_write :: proc(path: string, append_to: bool) -> (fd: posix.FD, named_pipe: bool, err: base.Error) {
	flags := posix.O_Flags{.WRONLY, .CREAT, .CLOEXEC, .APPEND if append_to else .TRUNC}
	st: posix.stat_t
	// Opening a named pipe for writing waits for a reader, so open it non-blocking to fail right away when there is none
	named_pipe = posix.stat(c_path(path), &st) == .OK && posix.S_ISFIFO(st.st_mode)
	if named_pipe do flags += {.NONBLOCK}
	fd = posix.open(c_path(path), flags, posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IWGRP, .IROTH, .IWOTH})
	if fd >= 0 do return
	errno := posix.errno()
	if named_pipe && errno == .ENXIO do return fd, true, file_error(.Unavailable, "Named pipe has no reader")
	return fd, named_pipe, errno_write_error(errno, "open", path)
}

@(private = "file")
is_cancelled :: proc(job: ^base.Job) -> bool {return job != nil && base.job_is_cancelled(job)}

// Reads once. A pipe waits until its writer has caught up.
@(private = "file")
read_some :: proc(fd: posix.FD, named_pipe: bool, has_read: ^bool, buffer: []u8, position: i64, use_position: bool, job: ^base.Job) -> (int, base.Error) {
	delay := 10
	for {
		n := posix.pread(fd, raw_data(buffer), len(buffer), posix.off_t(position)) if use_position && !named_pipe else posix.read(fd, raw_data(buffer), len(buffer))
		if n > 0 {
			has_read^ = true
			return n, nil
		}
		if n == 0 {
			// A pipe that never had a writer and one whose writer closed without writing cannot be told apart, so both fail
			if named_pipe && !has_read^ && len(buffer) > 0 do return 0, file_error(.Unavailable, "Named pipe has no data and no writer")
			return 0, nil
		}
		errno := posix.errno()
		if errno == .EINTR do continue
		if errno != .EAGAIN || !named_pipe do return 0, file_error(error_code_of(errno), "%v: %s, read", errno, posix.strerror(errno))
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
	fd, named_pipe := open_for_read(to_path(resource)) or_return
	defer posix.close(fd)
	st: posix.stat_t
	posix.fstat(fd, &st)
	out := make([dynamic]u8, int(st.st_size) + 1 if !named_pipe else 64 * 1024)
	defer if err != nil do delete(out)
	length := 0
	has_read := false
	for {
		if is_cancelled(job) do return nil, base.cancellation_error()
		if length == len(out) do resize(&out, max(len(out) * 2, 64 * 1024))
		n := read_some(fd, named_pipe, &has_read, out[length:], 0, false, job) or_return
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
	_, link, errno := link_stat(to_path(resource))
	if errno == .NONE && link != .None do return write_whole_file(p, resource, content, options, false)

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
		posix.unlink(c_path(to_path(temporary)))
		return err
	}
	return nil
}

@(private = "file")
write_whole_file :: proc(p: ^Disk_File_System_Provider, resource: base.Uri, content: []u8, options: File_Write_Options, locked: bool) -> (err: base.Error) {
	path := to_path(resource)
	if !options.create || !options.overwrite {
		exists := posix.access(c_path(path), posix.F_OK) == .OK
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
open_file :: proc(p: ^Disk_File_System_Provider, resource: base.Uri, options: File_Open_Options, locked: bool) -> (handle: int, err: base.Error) {
	path := to_path(resource)
	ticket: Lock_Ticket
	if options.write && !locked do ticket = lock_resource(p, resource)
	defer if err != nil do keyed_locks_release(&p.locks, &ticket)
	fd: posix.FD
	named_pipe: bool
	if options.write {
		if options.unlock {
			st, _, errno := link_stat(path)
			if errno == .NONE && .IWUSR not_in st.st_mode do posix.chmod(c_path(path), st.st_mode & ~posix.S_IFMT + {.IWUSR})
		}
		fd, named_pipe = open_for_write(path, options.append) or_return
	} else {
		fd, named_pipe = open_for_read(path) or_return
	}
	file := new(Open_File, heap())
	file^ = {writing = options.write, named_pipe = named_pipe, ticket = ticket}
	if options.write do file.resource = base.uri_clone(resource, heap())
	sync.mutex_lock(&p.mutex)
	p.files[int(fd)] = file
	sync.mutex_unlock(&p.mutex)
	return int(fd), nil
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
	if file == nil do return errno_error(.EBADF, "close", "")
	// Flush the contents to disk if possible (https://github.com/microsoft/vscode/issues/9589). Named pipes have nothing to flush.
	if file.writing && !file.named_pipe && flush && fcntl_c(posix.FD(fd), F_FULLFSYNC) != 0 && posix.fsync(posix.FD(fd)) != .OK {
		// In some exotic setups it is well possible that this fails: disable flushing
		sync.mutex_lock(&p.mutex)
		p.can_flush = false
		sync.mutex_unlock(&p.mutex)
	}
	result := posix.close(posix.FD(fd))
	errno := posix.errno()
	keyed_locks_release(&p.locks, &file.ticket)
	base.uri_destroy(file.resource, heap())
	free(file, heap())
	return errno_error(errno, "close", "") if result != .OK else nil
}

@(private = "file")
disk_read :: proc(data: rawptr, fd: int, position: i64, buffer: []u8, job: ^base.Job) -> (int, base.Error) {
	file := file_of(self_of(data), fd)
	if file == nil do return 0, errno_error(.EBADF, "read", "")
	// Avoid a seek, which in some cases can even fail (https://github.com/microsoft/vscode/issues/73884)
	sequential := position == file.position
	n, err := read_some(posix.FD(fd), file.named_pipe, &file.has_read, buffer, position, !sequential, job)
	if sequential do file.position += i64(n)
	return n, err
}

@(private = "file")
disk_write :: proc(data: rawptr, fd: int, position: i64, buffer: []u8) -> (int, base.Error) {
	file := file_of(self_of(data), fd)
	if file == nil do return 0, errno_error(.EBADF, "write", "")
	sequential := position == file.position || file.named_pipe
	written, retries, delay := 0, 0, 10
	for written < len(buffer) {
		rest := buffer[written:]
		n := posix.write(posix.FD(fd), raw_data(rest), len(rest)) if sequential else posix.pwrite(posix.FD(fd), raw_data(rest), len(rest), posix.off_t(position + i64(written)))
		if n >= 0 {
			written += n
			if sequential do file.position += i64(n)
			if !file.named_pipe do break
			delay = 10 // writes are partial when the pipe is almost full
			continue
		}
		errno := posix.errno()
		if errno == .EINTR do continue
		if file.named_pipe && errno == .EAGAIN {
			// The other end is open but has not caught up yet
			time.sleep(time.Duration(delay) * time.Millisecond)
			delay = min(delay * 2, 100)
			continue
		}
		// The file to write to is truncated and thus empty: try hard to ensure the write succeeds. Data that reached a named pipe
		// cannot be taken back.
		if !file.named_pipe && retries < 3 {
			retries += 1
			time.sleep(100 * time.Millisecond)
			continue
		}
		return written, errno_write_error(errno, "write", to_path(file.resource))
	}
	return written, nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Folders, moving, copying and deleting

@(private = "file")
FOLDER_MODE :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}

@(private = "file")
disk_mkdir :: proc(_: rawptr, resource: base.Uri) -> base.Error {
	path := to_path(resource)
	if posix.mkdir(c_path(path), FOLDER_MODE) == .OK do return nil
	return errno_error(posix.errno(), "mkdir", path)
}

@(private = "file")
remove_recursively :: proc(path: string) -> posix.Errno {
	if posix.unlink(c_path(path)) == .OK do return .NONE
	errno := posix.errno()
	if errno == .ENOENT do return .NONE
	st: posix.stat_t
	if posix.lstat(c_path(path), &st) != .OK || !posix.S_ISDIR(st.st_mode) do return errno
	// Raw names, because the normalized ones may not exist
	names := make([dynamic]string, heap())
	defer {
		for name in names do delete(name, heap())
		delete(names)
	}
	dir := posix.opendir(c_path(path))
	if dir == nil do return posix.errno()
	for entry := posix.readdir(dir); entry != nil; entry = posix.readdir(dir) {
		name := string(cstring(raw_data(entry.d_name[:])))
		if name != "." && name != ".." do append(&names, strings.clone(name, heap()))
	}
	posix.closedir(dir)
	first := posix.Errno.NONE
	for name in names do if e := remove_recursively(slashpath.join({path, name}, context.temp_allocator)); e != .NONE && first == .NONE do first = e
	if first != .NONE do return first
	if posix.rmdir(c_path(path)) == .OK || posix.errno() == .ENOENT do return .NONE
	return posix.errno()
}

// Moves the path away first, which is fast and frees the name at once. The files are deleted later.
@(private = "file")
remove_by_moving :: proc(path, move_to: string) -> posix.Errno {
	target := move_to
	if target == "" {
		folder := posix.getenv("TMPDIR")
		target = slashpath.join({string(folder) if folder != nil else "/tmp", base.generate_uuid(context.temp_allocator)}, context.temp_allocator)
	}
	if rename_c(c_path(path), c_path(target)) != 0 {
		if posix.errno() == .ENOENT do return .NONE // ignore - path to delete did not exist
		return remove_recursively(path)
	}
	base.main_queue_post(new_clone(strings.clone(target, heap()), heap()), proc(data: rawptr) {
		base.job_run(data, proc(job_data: rawptr, _: ^base.Job) {
			remove_recursively((cast(^string)job_data)^)
		}, proc(job_data: rawptr, _: bool) {
			delete((cast(^string)job_data)^, heap())
			free(job_data, heap())
		})
	})
	return .NONE
}

@(private = "file")
disk_delete :: proc(_: rawptr, resource: base.Uri, options: File_Delete_Options) -> base.Error {
	path := to_path(resource)
	if options.use_trash {
		if gfx.shell_trash(path) do return nil
		return file_error(.Unknown, "Failed to move '%s' to the trash", path)
	}
	if options.recursive {
		if path == "/" do return file_error(.Unknown, "rimraf - will refuse to recursively delete root")
		move_to := strings.concatenate({path, options.atomic_postfix}, context.temp_allocator) if options.atomic_postfix != "" else ""
		if errno := remove_by_moving(path, move_to); errno != .NONE do return errno_error(errno, "rm", path)
		return nil
	}
	if posix.unlink(c_path(path)) == .OK do return nil
	errno := posix.errno()
	if errno == .EPERM || errno == .EISDIR {
		st, link, stat_err := link_stat(path)
		if stat_err == .NONE && link == .None && posix.S_ISDIR(st.st_mode) {
			if posix.rmdir(c_path(path)) == .OK do return nil
			return errno_error(posix.errno(), "rmdir", path)
		}
	}
	return errno_error(errno, "unlink", path)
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
	if errno := remove_by_moving(to_path_, ""); errno != .NONE do return {}, errno_error(errno, "rm", to_path_)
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
	if rename_c(c_path(from), c_path(to)) == 0 do return nil
	errno := posix.errno()
	// In two cases we fallback to classic copy and delete: across devices, and for paths that end with a dot
	if !atomic && (!strings.equal_fold(from, to) && errno == .EXDEV || strings.has_suffix(from, ".")) {
		if copy_errno := copy_recursively(from, to, false); copy_errno == .NONE {
			remove_by_moving(from, "")
			return nil
		} else {
			errno = copy_errno
		}
	}
	return readable_error(errno, "move", "rename", from, to)
}

// Rewrites some typical errors that can happen especially around symlinks to something the user can better understand.
@(private = "file")
readable_error :: proc(errno: posix.Errno, verb, call, from, to: string) -> base.Error {
	text := errno_text(errno, call, from)
	#partial switch errno {
	case .EINVAL, .EBUSY, .ENAMETOOLONG:
		return file_error(.Unknown, "Unable to %s '%s' into '%s' (%s).", verb, base.posix_basename(from), base.posix_basename(base.posix_dirname(to)), text)
	}
	return file_error(error_code_of(errno), "%s", text)
}

@(private = "file")
disk_copy :: proc(_: rawptr, from, to: base.Uri, overwrite: bool) -> base.Error {
	from_path, target := to_path(from), to_path(to)
	if from_path == target do return nil // simulate node.js behaviour here and do a no-op if paths match
	validate_move_copy(from_path, target, false, overwrite, false) or_return
	if errno := copy_recursively(from_path, target, true); errno != .NONE do return readable_error(errno, "copy", "copyfile", from_path, target)
	return nil
}

@(private = "file")
copy_recursively :: proc(from, to: string, preserve_symlinks: bool) -> posix.Errno {
	Copy :: struct {
		preserve_symlinks: bool,
		handled:           map[string]bool, // to prevent endless cycles through links
	}
	run :: proc(state: ^Copy, from, to: string) -> posix.Errno {
		st, link, errno := link_stat(from)
		if errno != .NONE do return errno
		if link == .Dangling && !state.preserve_symlinks do return .NONE // broken symlinks are ignored
		if link != .None && state.preserve_symlinks {
			buffer: [1024]u8
			n := posix.readlink(c_path(from), raw_data(buffer[:]), len(buffer))
			if n < 0 do return posix.errno()
			target := string(buffer[:n])
			posix.unlink(c_path(to)) // like cp, replace what is there
			return .NONE if posix.symlink(c_path(target), c_path(to)) == .OK else posix.errno()
		}
		if from in state.handled do return .NONE
		if link != .None do state.handled[strings.clone(from, context.temp_allocator)] = true
		if posix.S_ISDIR(st.st_mode) {
			if posix.mkdir(c_path(to), st.st_mode & FOLDER_MODE) != .OK && posix.errno() != .EEXIST do return posix.errno()
			children, read_errno := read_folder(from)
			if read_errno != .NONE do return read_errno
			for child in children {
				run(state, slashpath.join({from, child.name}, context.temp_allocator), slashpath.join({to, child.name}, context.temp_allocator)) or_return
			}
			return .NONE
		}
		if !posix.S_ISREG(st.st_mode) do return .ENOTSUP
		return copy_one_file(from, to)
	}
	state := Copy{preserve_symlinks = preserve_symlinks}
	state.handled.allocator = context.temp_allocator
	return run(&state, from, to)
}

// Clones the blocks on APFS when the target does not exist.
@(private = "file")
copy_one_file :: proc(from, to: string) -> posix.Errno {
	flags := darwin.COPYFILE_ALL
	if posix.access(c_path(to), posix.F_OK) != .OK do flags += {.CLONE}
	return .NONE if darwin.copyfile(c_path(from), c_path(to), nil, flags) == 0 else posix.errno()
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
	errno := copy_one_file(from_path, target)
	if errno == .ENOENT {
		// optimistically assumed that parent folders exist
		for i in 1 ..< len(target) do if target[i] == '/' do posix.mkdir(c_path(target[:i]), FOLDER_MODE)
		errno = copy_one_file(from_path, target)
	}
	return errno_error(errno, "copyfile", from_path) if errno != .NONE else nil
}

@(private = "file")
disk_watch :: proc(data: rawptr, resource: base.Uri, options: Watch_Options) -> base.Disposable {
	path := to_path(resource)
	if len(path) > 1 do path = strings.trim_suffix(path, "/")
	return disk_watcher_watch(&self_of(data).watcher, path, options)
}
