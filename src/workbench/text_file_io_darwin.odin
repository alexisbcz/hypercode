// How a text file is replaced on macOS. Written for Hypercode.
//
// The new content goes to a temporary file next to the target, gets the permissions, owner, access control list, extended attributes and
// creation date of the target, is flushed to the disk and then exchanged with the target in one step. The exchange also shows what was
// there at that moment: if it was not the expected file, it is exchanged back. Links lead to their target, which is what gets replaced.
//
// Some files cannot be replaced without losing something: those with several hard links, with an owner that we cannot give away, or in
// a folder where we may not create files. They are written in place, after a complete copy of the new content is safe elsewhere.
package workbench

import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "hc:base"

foreign import workbench_System "system:System"

@(private = "file")
Attr_List :: struct {
	bitmap_count: u16,
	reserved:     u16,
	common:       u32,
	volume:       u32,
	directory:    u32,
	file:         u32,
	fork:         u32,
}

@(private = "file")
@(default_calling_convention = "c")
foreign workbench_System {
	@(link_name = "fcntl")
	fcntl_c :: proc(fd: posix.FD, command: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "fcopyfile")
	fcopyfile_c :: proc(from, to: posix.FD, state: rawptr, flags: u32) -> c.int ---
	@(link_name = "renamex_np")
	renamex_c :: proc(from, to: cstring, flags: c.uint) -> c.int ---
	@(link_name = "flistxattr")
	flistxattr_c :: proc(fd: posix.FD, names: [^]u8, size: c.size_t, options: c.int) -> c.ssize_t ---
	@(link_name = "fsetattrlist")
	fsetattrlist_c :: proc(fd: posix.FD, list: ^Attr_List, buffer: rawptr, size: c.size_t, options: u32) -> c.int ---
	@(link_name = "chflags")
	chflags_c :: proc(path: cstring, flags: u32) -> c.int ---
}

@(private = "file") F_FULLFSYNC :: 51
@(private = "file") COPYFILE_METADATA :: 1 << 0 | 1 << 1 | 1 << 2 // ACL, STAT, XATTR
@(private = "file") RENAME_SWAP :: 2
@(private = "file") RENAME_EXCL :: 4
@(private = "file") ATTR_CMN_CRTIME :: 0x200
@(private = "file") UF_IMMUTABLE :: 0x2
@(private = "file") SF_IMMUTABLE :: 0x20000

@(private = "file")
c_path :: proc(path: string) -> cstring {return strings.clone_to_cstring(path, context.temp_allocator)}

@(private = "file")
errno_text :: proc(errno: posix.Errno) -> string {return string(posix.strerror(errno))}

@(private = "file")
fail_errno :: proc(e: ^Text_File_Error, errno: posix.Errno, what: string) {
	kind := Text_File_Error_Kind.Other
	#partial switch errno {
	case .ENOENT, .ENOTDIR: kind = .Not_Found
	case .EISDIR: kind = .Is_Directory
	case .EACCES, .EPERM, .EROFS: kind = .No_Permission
	case .ENOSPC, .EDQUOT: kind = .No_Space
	}
	text_file_fail(e, kind, "%s: %s", what, errno_text(errno))
}

@(private = "file")
stamp_from :: proc(st: posix.stat_t) -> File_Stamp {
	return {
		exists = true,
		device = u64(u32(st.st_dev)),
		inode  = u64(st.st_ino),
		size   = i64(st.st_size),
		mtime  = i64(st.st_mtim.tv_sec) * 1_000_000_000 + i64(st.st_mtim.tv_nsec),
	}
}

@(private = "file")
same_state :: proc(a, b: File_Stamp) -> bool {
	return a.exists == b.exists && a.device == b.device && a.inode == b.inode && a.size == b.size && a.mtime == b.mtime
}

@(private)
sys_sleep_ms :: proc(ms: int) {time.sleep(time.Duration(ms) * time.Millisecond)}

@(private)
sys_close :: proc(fd: posix.FD) {posix.close(fd)}

@(private)
sys_stamp_of :: proc(fd: posix.FD) -> (stamp: File_Stamp, ok: bool) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK do return
	return stamp_from(st), true
}

// Follows links. ok = false only when we cannot tell; a missing file is the zero stamp.
@(private)
sys_stamp_at :: proc(path: string) -> (stamp: File_Stamp, ok: bool) {
	st: posix.stat_t
	if posix.stat(c_path(path), &st) == .OK do return stamp_from(st), true
	errno := posix.errno()
	return {}, errno == .ENOENT || errno == .ENOTDIR
}

@(private)
sys_is_writable :: proc(path: string) -> bool {return posix.access(c_path(path), {.W_OK}) == .OK}

@(private)
sys_open_for_read :: proc(path: string, error: ^Text_File_Error) -> (fd: posix.FD, stamp: File_Stamp, ok: bool) {
	fd = posix.open(c_path(path), {.NONBLOCK, .CLOEXEC}) // a pipe would block
	if fd < 0 {
		fail_errno(error, posix.errno(), "Unable to read the file")
		return
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		fail_errno(error, posix.errno(), "Unable to read the file")
	} else if posix.S_ISDIR(st.st_mode) {
		text_file_fail(error, .Is_Directory, "The file is a directory.")
	} else if !posix.S_ISREG(st.st_mode) {
		text_file_fail(error, .Not_Regular, "This is not a regular file.")
	} else {
		return fd, stamp_from(st), true
	}
	posix.close(fd)
	return
}

@(private)
sys_read :: proc(fd: posix.FD, buffer: []u8, error: ^Text_File_Error) -> (n: int, ok: bool) {
	for {
		n = int(posix.read(fd, raw_data(buffer), len(buffer)))
		if n >= 0 do return n, true
		errno := posix.errno()
		if errno == .EINTR do continue
		fail_errno(error, errno, "Unable to read the file")
		return 0, false
	}
}

// In the heap allocator.
@(private)
sys_read_whole :: proc(path: string, error: ^Text_File_Error) -> (bytes: []u8, ok: bool) {
	fd, stamp := sys_open_for_read(path, error) or_return
	defer posix.close(fd)
	return read_all(fd, int(stamp.size), error)
}

@(private = "file")
read_all :: proc(fd: posix.FD, size: int, error: ^Text_File_Error) -> (bytes: []u8, ok: bool) {
	out := make([dynamic]u8, max(size, 0) + 1, wb_heap())
	length := 0
	for {
		if length == len(out) do resize(&out, 2 * len(out))
		n, read_ok := sys_read(fd, out[length:], error)
		if !read_ok {
			delete(out)
			return
		}
		if n == 0 do break
		length += n
	}
	resize(&out, length)
	return out[:], true
}

@(private = "file")
write_all :: proc(fd: posix.FD, bytes: []u8) -> posix.Errno {
	rest := bytes
	for len(rest) > 0 {
		n := posix.write(fd, raw_data(rest), uint(min(len(rest), 1 << 30)))
		if n < 0 {
			errno := posix.errno()
			if errno == .EINTR do continue
			return errno
		}
		if n == 0 do return .EIO
		rest = rest[n:]
	}
	return .NONE
}

// Down to the medium where the volume supports it.
@(private = "file")
flush :: proc(fd: posix.FD) -> posix.Errno {
	if fcntl_c(fd, F_FULLFSYNC) == 0 do return .NONE
	if posix.fsync(fd) == .OK do return .NONE
	errno := posix.errno()
	#partial switch errno {
	case .EINVAL, .ENOTSUP: return .NONE // this kind of volume cannot flush
	}
	return errno
}

@(private = "file")
flush_folder :: proc(folder: string) {
	fd := posix.open(c_path(folder), {.CLOEXEC})
	if fd < 0 do return
	posix.fsync(fd)
	posix.close(fd)
}

@(private = "file")
folder_of :: proc(path: string) -> string {
	i := strings.last_index_byte(path, '/')
	return "." if i < 0 else "/" if i == 0 else path[:i]
}

@(private = "file")
create_folders :: proc(folder: string) -> posix.Errno {
	if posix.mkdir(c_path(folder), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}) == .OK do return .NONE
	errno := posix.errno()
	if errno == .EEXIST do return .NONE
	if errno != .ENOENT || folder == "/" || folder == "." do return errno
	if parent := create_folders(folder_of(folder)); parent != .NONE do return parent
	if posix.mkdir(c_path(folder), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}) == .OK do return .NONE
	errno = posix.errno()
	return .NONE if errno == .EEXIST else errno
}

// Where the links lead, also when nothing is there yet. In the temp allocator.
@(private = "file")
resolve_links :: proc(path: string) -> (target: string, errno: posix.Errno) {
	target = strings.clone(path, context.temp_allocator)
	buffer: [1024]u8
	if resolved := posix.realpath(c_path(path), raw_data(buffer[:])); resolved != nil {
		return strings.clone(string(resolved), context.temp_allocator), .NONE
	}
	if e := posix.errno(); e != .ENOENT do return target, .NONE if e == .ENOTDIR else e
	for _ in 0 ..< 32 {
		st: posix.stat_t
		if posix.lstat(c_path(target), &st) != .OK || !posix.S_ISLNK(st.st_mode) do return target, .NONE
		n := posix.readlink(c_path(target), raw_data(buffer[:]), len(buffer))
		if n <= 0 do return target, posix.errno()
		next := string(buffer[:n])
		if strings.has_prefix(next, "/") do target = strings.clone(next, context.temp_allocator)
		else do target = strings.concatenate({folder_of(target), "/", next}, context.temp_allocator)
	}
	return target, .ELOOP
}

// Every attribute of `from` is on `to`. The system adds com.apple.provenance as it likes.
@(private = "file")
has_all_attributes :: proc(from, to: posix.FD) -> bool {
	list :: proc(fd: posix.FD) -> (names: []u8, ok: bool) {
		size := flistxattr_c(fd, nil, 0, 0)
		if size < 0 do return nil, posix.errno() == .ENOTSUP
		if size == 0 do return nil, true
		names = make([]u8, size, context.temp_allocator)
		size = flistxattr_c(fd, raw_data(names), c.size_t(len(names)), 0)
		if size < 0 do return nil, false
		return names[:size], true
	}
	wanted, wanted_ok := list(from)
	present, present_ok := list(to)
	if !wanted_ok || !present_ok do return false
	rest := string(wanted)
	for name in strings.split_iterator(&rest, "\x00") {
		if name == "" || name == "com.apple.provenance" do continue
		found := false
		others := string(present)
		for other in strings.split_iterator(&others, "\x00") do if other == name do found = true
		if !found do return false
	}
	return true
}

// Gives `to` everything of `from` except the content. false = something would get lost.
@(private = "file")
copy_metadata :: proc(from, to: posix.FD, st: ^posix.stat_t) -> bool {
	if fcopyfile_c(from, to, nil, COPYFILE_METADATA) != 0 do return false
	now: posix.stat_t
	if posix.fstat(to, &now) != .OK do return false
	if now.st_uid != st.st_uid || now.st_gid != st.st_gid || now.st_mode != st.st_mode do return false
	list := Attr_List{bitmap_count = 5, common = ATTR_CMN_CRTIME}
	created := st.st_birthtimespec
	fsetattrlist_c(to, &list, &created, size_of(created), 0) // a wrong creation date is no reason to give up
	return has_all_attributes(from, to)
}

@(private = "file")
Replace_Result :: enum u8 {
	Done,
	Failed, // the error is set, the file is untouched
	Cannot_Replace, // write it in place
}

// Implements text_file_write. `bytes` are the whole new content. Worker thread.
@(private)
sys_replace_file :: proc(w: ^Text_File_Write, bytes: []u8) {
	target, link_errno := resolve_links(w.path)
	if link_errno != .NONE {
		fail_errno(&w.error, link_errno, "Unable to follow the link")
		return
	}
	fd := posix.open(c_path(target), {.NONBLOCK, .CLOEXEC})
	if fd < 0 && posix.errno() != .ENOENT {
		// Not even readable: neither its state nor its attributes can be compared
		fail_errno(&w.error, posix.errno(), "Unable to write the file")
		return
	}
	digest := digest_of_bytes(bytes)
	if fd < 0 {
		// Also when it was deleted meanwhile: nothing can be overwritten
		create_file(w, target, bytes)
		if w.error.kind == .None do w.stamp.digest = digest
		return
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		fail_errno(&w.error, posix.errno(), "Unable to write the file")
		return
	}
	if posix.S_ISDIR(st.st_mode) {
		text_file_fail(&w.error, .Is_Directory, "Unable to write the file: it is a directory.")
		return
	}
	if !posix.S_ISREG(st.st_mode) {
		text_file_fail(&w.error, .Not_Regular, "Unable to write the file: it is not a regular file.")
		return
	}
	current := stamp_from(st)
	if !w.overwrite && !same_state(current, w.expected) {
		// Something touched the file. The same bytes are no conflict.
		same := false
		if w.expected.exists && w.expected.digest != 0 && current.size == w.expected.size {
			content, ok := read_all(fd, int(current.size), &w.error)
			if !ok do return
			same = digest_of_bytes(content) == w.expected.digest
			delete(content, wb_heap())
			again, again_ok := sys_stamp_of(fd)
			same = same && again_ok && same_state(again, current)
		}
		if !same {
			text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
			return
		}
	}

	if posix.access(c_path(target), {.W_OK}) != .OK {
		errno := posix.errno()
		locked := st.st_flags & (UF_IMMUTABLE | SF_IMMUTABLE) != 0 || .IWUSR not_in st.st_mode
		if errno == .EROFS || !locked || st.st_uid != posix.geteuid() {
			fail_errno(&w.error, errno, "Unable to write the file")
			return
		}
		if !w.unlock {
			text_file_fail(&w.error, .Write_Locked, "The file is read-only.")
			return
		}
		if st.st_flags & UF_IMMUTABLE != 0 do chflags_c(c_path(target), st.st_flags &~ UF_IMMUTABLE)
		posix.fchmod(fd, (st.st_mode & ~posix.S_IFMT) + {.IWUSR})
		if posix.fstat(fd, &st) != .OK || posix.access(c_path(target), {.W_OK}) != .OK {
			fail_errno(&w.error, posix.errno(), "Unable to unlock the file")
			return
		}
	}

	result := Replace_Result.Cannot_Replace
	if st.st_nlink == 1 do result = replace_by_exchange(w, target, fd, &st, current, bytes)
	if result == .Cannot_Replace do write_in_place(w, target, current, bytes)
	if w.error.kind == .None do w.stamp.digest = digest
}

@(private = "file")
create_temporary :: proc(target: string, mode := posix.mode_t{.IRUSR, .IWUSR}) -> (path: cstring, fd: posix.FD, errno: posix.Errno) {
	name := strings.concatenate({folder_of(target), "/.hypercode-", base.generate_uuid(context.temp_allocator), ".tmp"}, context.temp_allocator)
	path = c_path(name)
	fd = posix.open(path, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, mode)
	if fd < 0 do errno = posix.errno()
	return
}

@(private = "file")
replace_by_exchange :: proc(w: ^Text_File_Write, target: string, original: posix.FD, st: ^posix.stat_t, current: File_Stamp, bytes: []u8) -> Replace_Result {
	temporary, fd, errno := create_temporary(target)
	if errno != .NONE {
		#partial switch errno {
		case .EACCES, .EPERM, .ENAMETOOLONG: return .Cannot_Replace // the folder is closed, the file is not
		}
		fail_errno(&w.error, errno, "Unable to write the file")
		return .Failed
	}
	is_open := true
	remove := true
	defer {
		if is_open do posix.close(fd)
		if remove do posix.unlink(temporary)
	}
	if !copy_metadata(original, fd, st) do return .Cannot_Replace
	errno = write_all(fd, bytes)
	posix.fchmod(fd, st.st_mode & ~posix.S_IFMT) // writing removes the set-user-id bits
	if errno == .NONE do errno = flush(fd)
	written: posix.stat_t
	if errno == .NONE && posix.fstat(fd, &written) != .OK do errno = posix.errno()
	is_open = false
	if posix.close(fd) != .OK && errno == .NONE do errno = posix.errno()
	if errno != .NONE {
		fail_errno(&w.error, errno, "Unable to write the file")
		return .Failed
	}
	if int(written.st_size) != len(bytes) {
		text_file_fail(&w.error, .Other, "Unable to write the file: the disk did not take all of it.")
		return .Failed
	}

	if renamex_c(temporary, c_path(target), RENAME_SWAP) == 0 {
		// What was at the path is now at the temporary name
		old: posix.stat_t
		if posix.lstat(temporary, &old) == .OK && !same_state(stamp_from(old), current) && !w.overwrite {
			if renamex_c(temporary, c_path(target), RENAME_SWAP) != 0 {
				remove = false // the newer content must survive under some name
				text_file_fail(&w.error, .Modified_Since, "The file changed while it was saved. The other version is in '%s'.", temporary)
				return .Failed
			}
			text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
			return .Failed
		}
	} else {
		errno = posix.errno()
		#partial switch errno {
		case .ENOTSUP, .EINVAL, .ENOSYS: // the volume cannot exchange files
			now, now_ok := sys_stamp_at(target)
			if !w.overwrite && (!now_ok || !same_state(now, current)) {
				text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
				return .Failed
			}
			if posix.rename(temporary, c_path(target)) != 0 do errno = posix.errno()
			else {
				errno = .NONE
				remove = false
			}
		case .ENOENT: // deleted at the last moment
			errno = .NONE
			if renamex_c(temporary, c_path(target), RENAME_EXCL) != 0 do errno = posix.errno()
			else do remove = false
		}
		#partial switch errno {
		case .NONE:
		case .EACCES, .EPERM: return .Cannot_Replace
		case .EEXIST:
			text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
			return .Failed
		case:
			fail_errno(&w.error, errno, "Unable to write the file")
			return .Failed
		}
	}
	flush_folder(folder_of(target))
	w.stamp = stamp_from(written)
	if now, ok := sys_stamp_at(target); ok && now.inode == w.stamp.inode do w.stamp = now
	return .Done
}

// Never replaces anything, unless the user agreed.
@(private = "file")
create_file :: proc(w: ^Text_File_Write, target: string, bytes: []u8) {
	if errno := create_folders(folder_of(target)); errno != .NONE {
		fail_errno(&w.error, errno, "Unable to create the folder")
		return
	}
	temporary, fd, errno := create_temporary(target, {.IRUSR, .IWUSR, .IRGRP, .IWGRP, .IROTH, .IWOTH}) // less the umask, as any new file
	if errno != .NONE {
		fail_errno(&w.error, errno, "Unable to create the file")
		return
	}
	errno = write_all(fd, bytes)
	if errno == .NONE do errno = flush(fd)
	written: posix.stat_t
	if errno == .NONE && posix.fstat(fd, &written) != .OK do errno = posix.errno()
	if posix.close(fd) != .OK && errno == .NONE do errno = posix.errno()
	if errno == .NONE && renamex_c(temporary, c_path(target), RENAME_EXCL) != 0 {
		errno = posix.errno()
		if errno == .ENOTSUP || errno == .EINVAL {
			errno = .NONE
			if posix.link(temporary, c_path(target)) == .OK do posix.unlink(temporary)
			else do errno = posix.errno()
		}
	}
	if errno == .NONE {
		flush_folder(folder_of(target))
		w.stamp = stamp_from(written)
		if now, ok := sys_stamp_at(target); ok do w.stamp = now
		return
	}
	posix.unlink(temporary)
	if errno == .EEXIST do text_file_fail(&w.error, .Modified_Since, "The file was created by another program.")
	else do fail_errno(&w.error, errno, "Unable to create the file")
}

@(private = "file")
write_in_place :: proc(w: ^Text_File_Write, target: string, current: File_Stamp, bytes: []u8) {
	// If the power fails halfway, this copy is all there is
	if !backup_write_now(w.recovery_path, w.recovery_header, w.recovery, &w.error) {
		reason := strings.clone(w.error.message, context.temp_allocator)
		text_file_fail(&w.error, w.error.kind, "The file can only be written in place, and there is no safe copy: %s", reason)
		return
	}
	w.in_place = true
	fd := posix.open(c_path(target), {.WRONLY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		fail_errno(&w.error, posix.errno(), "Unable to write the file")
		return
	}
	now, ok := sys_stamp_of(fd)
	if !w.overwrite && (!ok || !same_state(now, current)) {
		posix.close(fd)
		text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
		return
	}
	errno := write_all(fd, bytes)
	if errno == .NONE && posix.ftruncate(fd, posix.off_t(len(bytes))) != .OK do errno = posix.errno()
	if errno == .NONE do errno = flush(fd)
	st: posix.stat_t
	if errno == .NONE && posix.fstat(fd, &st) != .OK do errno = posix.errno()
	if posix.close(fd) != .OK && errno == .NONE do errno = posix.errno()
	if errno != .NONE {
		fail_errno(&w.error, errno, "The file was only partly written, its new content is kept as a backup")
		w.partly_written = true
		w.stamp, _ = sys_stamp_at(target) // so that saving again is possible
		return
	}
	w.stamp = stamp_from(st)
}

// For backups: only the user may read it. Replaces atomically.
@(private)
sys_write_private_file :: proc(path: string, bytes: []u8, error: ^Text_File_Error) -> bool {
	if errno := create_folders(folder_of(path)); errno != .NONE {
		fail_errno(error, errno, "Unable to create the folder of the backups")
		return false
	}
	temporary, fd, errno := create_temporary(path)
	if errno == .NONE {
		errno = write_all(fd, bytes)
		if errno == .NONE do errno = flush(fd)
		if posix.close(fd) != .OK && errno == .NONE do errno = posix.errno()
		if errno == .NONE && posix.rename(temporary, c_path(path)) != 0 do errno = posix.errno()
		if errno != .NONE do posix.unlink(temporary)
	}
	if errno != .NONE {
		fail_errno(error, errno, "Unable to write the backup")
		return false
	}
	flush_folder(folder_of(path))
	return true
}

@(private)
sys_delete_file :: proc(path: string) {posix.unlink(c_path(path))}

@(private)
sys_rename_file :: proc(from, to: string) -> bool {return posix.rename(c_path(from), c_path(to)) == 0}

// Full paths of the files that end with `suffix`; the caller owns them.
@(private)
sys_list_files :: proc(folder, suffix: string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	dir := posix.opendir(c_path(folder))
	if dir == nil do return out[:]
	defer posix.closedir(dir)
	for entry := posix.readdir(dir); entry != nil; entry = posix.readdir(dir) {
		name := string(cstring(raw_data(entry.d_name[:])))
		if !strings.has_prefix(name, ".") && strings.has_suffix(name, suffix) do append(&out, strings.concatenate({folder, "/", name}, allocator))
	}
	return out[:]
}
