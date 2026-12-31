// How a text file is replaced on Windows. Written for Hypercode.
//
// The new content goes to a temporary file next to the target that only the user can open, gets the access list and the attributes of the
// target, and is flushed to the disk. ReplaceFileW then puts it in the place of the target, with its creation date and hidden streams, and
// keeps what was there under another name. If that was not the expected file, it is moved back. Links lead to their target.
//
// Files with several hard links, in a folder where we may not create files, or that another program holds open so that they cannot be
// replaced, are written in place, after a complete copy of the new content is safe elsewhere.
package workbench

import "core:strings"
import win "core:sys/windows"
import "core:time"
import "hc:base"

foreign import text_file_kernel32 "system:Kernel32.lib"
foreign import text_file_advapi32 "system:Advapi32.lib"

@(private = "file", default_calling_convention = "system")
foreign text_file_kernel32 {
	@(link_name = "ReplaceFileW")
	replace_file :: proc(replaced, replacement, backup: win.wstring, flags: u32, _, _: rawptr) -> win.BOOL ---
}

@(private = "file", default_calling_convention = "system")
foreign text_file_advapi32 {
	GetKernelObjectSecurity :: proc(handle: win.HANDLE, information: u32, descriptor: rawptr, length: u32, needed: ^u32) -> win.BOOL ---
	SetKernelObjectSecurity :: proc(handle: win.HANDLE, information: u32, descriptor: rawptr) -> win.BOOL ---
	GetSecurityDescriptorControl :: proc(descriptor: rawptr, control: ^u16, revision: ^u32) -> win.BOOL ---
	SetSecurityDescriptorControl :: proc(descriptor: rawptr, mask, bits: u16) -> win.BOOL ---
}

@(private = "file") READ_ONLY :: u32(0x1)
@(private = "file") NORMAL :: u32(0x80)

@(private = "file")
fail_system :: proc(e: ^Text_File_Error, error: base.Win_Error, what: string) {
	kind := Text_File_Error_Kind.Other
	switch error {
	case base.WIN_ACCESS_DENIED, base.WIN_WRITE_PROTECT, base.WIN_SHARING_VIOLATION, base.WIN_LOCK_VIOLATION: kind = .No_Permission
	case base.WIN_DISK_FULL, base.WIN_DISK_QUOTA: kind = .No_Space
	case: if base.win_is_missing(error) do kind = .Not_Found
	}
	text_file_fail(e, kind, "%s: %s", what, base.win_error_text(error))
}

@(private = "file")
stamp_from :: proc(st: base.Win_Stat) -> File_Stamp {
	return {exists = true, device = st.volume, inode = st.index, size = st.size, mtime = st.modified}
}

@(private = "file")
same_state :: proc(a, b: File_Stamp) -> bool {
	return a.exists == b.exists && a.device == b.device && a.inode == b.inode && a.size == b.size && a.mtime == b.mtime
}

@(private = "file")
same_content_state :: proc(a, b: File_Stamp) -> bool {return a.size == b.size && a.mtime == b.mtime}

@(private)
sys_sleep_ms :: proc(ms: int) {time.sleep(time.Duration(ms) * time.Millisecond)}

@(private)
sys_close :: proc(fd: win.HANDLE) {win.CloseHandle(fd)}

@(private)
sys_stamp_of :: proc(fd: win.HANDLE) -> (stamp: File_Stamp, ok: bool) {
	st, error := base.win_stat_handle(fd)
	if error != 0 do return
	return stamp_from(st), true
}

// Follows links. ok = false only when we cannot tell; a missing file is the zero stamp.
@(private)
sys_stamp_at :: proc(path: string) -> (stamp: File_Stamp, ok: bool) {
	st, error := base.win_stat(path, true)
	if error == 0 do return stamp_from(st), true
	return {}, error == base.WIN_FILE_NOT_FOUND || error == base.WIN_PATH_NOT_FOUND
}

@(private)
sys_is_writable :: proc(path: string) -> bool {
	// Only asks; nothing is changed
	handle := win.CreateFileW(base.win_path(path), win.GENERIC_WRITE, base.WIN_SHARE_ALL, nil, win.OPEN_EXISTING, NORMAL, nil)
	if handle == win.INVALID_HANDLE_VALUE do return win.GetLastError() == base.WIN_SHARING_VIOLATION
	win.CloseHandle(handle)
	return true
}

@(private = "file")
open_file :: proc(path: string, access: u32, extra_flags: u32 = 0) -> (handle: win.HANDLE, error: base.Win_Error) {
	IDENTIFICATION_ONLY :: 0x00100000 | 0x00010000 // the path could lead to a pipe, whose server must not act in the name of the user
	handle = win.CreateFileW(base.win_path(path), access, base.WIN_SHARE_ALL, nil, win.OPEN_EXISTING, base.WIN_OPEN_FOLDERS | IDENTIFICATION_ONLY | extra_flags, nil)
	if handle == win.INVALID_HANDLE_VALUE do return nil, win.GetLastError()
	return handle, 0
}

@(private)
sys_open_for_read :: proc(path: string, error: ^Text_File_Error) -> (fd: win.HANDLE, stamp: File_Stamp, ok: bool) {
	code: base.Win_Error
	fd, code = open_file(path, win.GENERIC_READ)
	if code != 0 {
		fail_system(error, code, "Unable to read the file")
		return
	}
	st, stat_error := base.win_stat_handle(fd)
	if stat_error != 0 {
		fail_system(error, stat_error, "Unable to read the file")
	} else if !st.is_disk {
		text_file_fail(error, .Not_Regular, "This is not a regular file.")
	} else if base.win_is_folder(st) {
		text_file_fail(error, .Is_Directory, "The file is a directory.")
	} else {
		return fd, stamp_from(st), true
	}
	win.CloseHandle(fd)
	return nil, {}, false
}

@(private)
sys_read :: proc(fd: win.HANDLE, buffer: []u8, error: ^Text_File_Error) -> (n: int, ok: bool) {
	count: u32
	if win.ReadFile(fd, raw_data(buffer), u32(min(len(buffer), 1 << 30)), &count, nil) do return int(count), true
	fail_system(error, win.GetLastError(), "Unable to read the file")
	return 0, false
}

// In the heap allocator.
@(private)
sys_read_whole :: proc(path: string, error: ^Text_File_Error) -> (bytes: []u8, ok: bool) {
	fd, stamp := sys_open_for_read(path, error) or_return
	defer win.CloseHandle(fd)
	return read_all(fd, int(stamp.size), error)
}

@(private = "file")
read_all :: proc(fd: win.HANDLE, size: int, error: ^Text_File_Error) -> (bytes: []u8, ok: bool) {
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
flush :: proc(fd: win.HANDLE) -> base.Win_Error {
	INVALID_FUNCTION :: 1
	if win.FlushFileBuffers(fd) do return 0
	error := win.GetLastError()
	return 0 if error == INVALID_FUNCTION || error == base.WIN_NOT_SUPPORTED else error // this kind of volume cannot flush
}

@(private = "file")
folder_of :: proc(path: string) -> string {return base.path_dirname(path)}

@(private = "file")
join :: proc(folder, name: string) -> string {
	return strings.concatenate({strings.trim_suffix(folder, "/"), "/", name}, context.temp_allocator)
}

// Where the links lead, also when nothing is there yet. In the temp allocator.
@(private = "file")
resolve_links :: proc(path: string) -> (target: string, error: base.Win_Error) {
	target = strings.clone(path, context.temp_allocator)
	real: string
	if real, error = base.win_real_path(path); error == 0 do return real, 0
	if error == base.WIN_ACCESS_DENIED || error == base.WIN_SHARING_VIOLATION do return target, error
	for _ in 0 ..< 32 {
		st, stat_error := base.win_stat(target, false)
		if stat_error != 0 || !base.win_is_link(st) do return target, 0
		next, _, link_error := base.win_read_link(target)
		if link_error != 0 do return target, link_error
		target = base.path_resolve(folder_of(target), next, allocator = context.temp_allocator)
	}
	return target, base.WIN_CANT_RESOLVE_LINK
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
	target, link_error := resolve_links(w.path)
	if link_error != 0 {
		fail_system(&w.error, link_error, "Unable to follow the link")
		return
	}
	READ_CONTROL :: 0x00020000
	fd, open_error := open_file(target, win.GENERIC_READ | READ_CONTROL)
	digest := digest_of_bytes(bytes)
	if open_error == base.WIN_FILE_NOT_FOUND || open_error == base.WIN_PATH_NOT_FOUND {
		// Also when it was deleted meanwhile: nothing can be overwritten
		create_file(w, target, bytes)
		if w.error.kind == .None do w.stamp.digest = digest
		return
	}
	if open_error != 0 {
		// Not even readable: neither its state nor its attributes can be compared
		fail_system(&w.error, open_error, "Unable to write the file")
		return
	}
	defer if fd != nil do win.CloseHandle(fd)

	st, stat_error := base.win_stat_handle(fd)
	switch {
	case stat_error != 0:
		fail_system(&w.error, stat_error, "Unable to write the file")
		return
	case !st.is_disk:
		text_file_fail(&w.error, .Not_Regular, "Unable to write the file: it is not a regular file.")
		return
	case base.win_is_folder(st):
		text_file_fail(&w.error, .Is_Directory, "Unable to write the file: it is a directory.")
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

	if base.win_is_read_only(st) {
		if !w.unlock {
			text_file_fail(&w.error, .Write_Locked, "The file is read-only.")
			return
		}
		rest := st.attributes & ~READ_ONLY
		if !win.SetFileAttributesW(base.win_path(target), rest if rest != 0 else NORMAL) {
			fail_system(&w.error, win.GetLastError(), "Unable to unlock the file")
			return
		}
		st.attributes = rest
	}
	if !sys_is_writable(target) {
		fail_system(&w.error, win.GetLastError(), "Unable to write the file")
		return
	}

	security := access_list_of(fd)
	win.CloseHandle(fd)
	fd = nil
	result := Replace_Result.Cannot_Replace
	if st.links == 1 && security != nil do result = replace_by_name(w, target, st, security, current, bytes)
	if result == .Cannot_Replace do write_in_place(w, target, current, bytes)
	if w.error.kind == .None do w.stamp.digest = digest
}

@(private = "file") DACL :: u32(0x4)

// As a security descriptor in the temp allocator, or nil.
@(private = "file")
access_list_of :: proc(fd: win.HANDLE) -> rawptr {
	size: u32
	GetKernelObjectSecurity(fd, DACL, nil, 0, &size)
	if size == 0 do return nil
	buffer := make([]uintptr, int(size) / size_of(uintptr) + 1, context.temp_allocator)
	if !GetKernelObjectSecurity(fd, DACL, raw_data(buffer), size, &size) do return nil
	return raw_data(buffer)
}

// Entries that are inherited stay marked as such, and a list that does not inherit stays so.
@(private = "file")
set_access_list :: proc(fd: win.HANDLE, descriptor: rawptr) -> bool {
	AUTO_INHERIT_REQUEST :: 0x0100
	AUTO_INHERITED :: 0x0400
	PROTECTED :: 0x1000
	PROTECTED_DACL :: u32(0x80000000)
	UNPROTECTED_DACL :: u32(0x20000000)
	control: u16
	revision: u32
	if !GetSecurityDescriptorControl(descriptor, &control, &revision) do return false
	if control & AUTO_INHERITED != 0 && !SetSecurityDescriptorControl(descriptor, AUTO_INHERIT_REQUEST, AUTO_INHERIT_REQUEST) do return false
	return bool(SetKernelObjectSecurity(fd, DACL | (PROTECTED_DACL if control & PROTECTED != 0 else UNPROTECTED_DACL), descriptor))
}

// `private`: only the user can open it; else it gets the access that the folder gives to new files.
@(private = "file")
create_temporary :: proc(target: string, private: bool) -> (path: string, fd: win.HANDLE, error: base.Win_Error) {
	READ_CONTROL_WRITE_DAC :: 0x00020000 | 0x00040000
	CREATE_NEW :: 1
	path = join(folder_of(target), strings.concatenate({".hypercode-", base.generate_uuid(context.temp_allocator), ".tmp"}, context.temp_allocator))
	security: base.Win_Private
	if private && !base.win_private_init(&security) do return path, nil, base.WIN_ACCESS_DENIED
	defer base.win_private_destroy(&security)
	fd = win.CreateFileW(base.win_path(path), win.GENERIC_WRITE | win.FILE_READ_ATTRIBUTES | READ_CONTROL_WRITE_DAC, win.FILE_SHARE_READ | win.FILE_SHARE_DELETE, &security.attributes if private else nil, CREATE_NEW, NORMAL, nil)
	if fd == win.INVALID_HANDLE_VALUE do return path, nil, win.GetLastError()
	return path, fd, 0
}

// Writes, flushes and closes.
@(private = "file")
finish_temporary :: proc(fd: win.HANDLE, bytes: []u8) -> (written: base.Win_Stat, error: base.Win_Error) {
	error = base.win_write_all(fd, bytes)
	if error == 0 do error = flush(fd)
	if error == 0 do written, error = base.win_stat_handle(fd)
	if !win.CloseHandle(fd) && error == 0 do error = win.GetLastError()
	if error == 0 && int(written.size) != len(bytes) do error = base.WIN_DISK_FULL
	return
}

@(private = "file")
replace_by_name :: proc(w: ^Text_File_Write, target: string, st: base.Win_Stat, security: rawptr, current: File_Stamp, bytes: []u8) -> Replace_Result {
	UNABLE_TO_MOVE_REPLACEMENT_2 :: 1177 // the target is under the name of the backup by now
	HIDDEN_SYSTEM_NOT_INDEXED :: 0x2 | 0x4 | 0x2000
	ARCHIVE :: 0x20

	temporary, fd, error := create_temporary(target, true)
	if error != 0 {
		if error == base.WIN_ACCESS_DENIED || error == base.WIN_NAME_TOO_LONG do return .Cannot_Replace // the folder is closed, the file is not
		fail_system(&w.error, error, "Unable to write the file")
		return .Failed
	}
	remove := true
	defer if remove do base.win_remove(temporary, false)
	if !set_access_list(fd, security) {
		win.CloseHandle(fd)
		return .Cannot_Replace
	}
	written: base.Win_Stat
	written, error = finish_temporary(fd, bytes)
	if error != 0 {
		fail_system(&w.error, error, "Unable to write the file")
		return .Failed
	}
	win.SetFileAttributesW(base.win_path(temporary), st.attributes & HIDDEN_SYSTEM_NOT_INDEXED | ARCHIVE)

	backup := strings.concatenate({strings.trim_suffix(temporary, ".tmp"), ".old"}, context.temp_allocator)
	for attempt in 0 ..< 6 {
		now, now_ok := sys_stamp_at(target)
		if !w.overwrite && (!now_ok || now.exists && !same_state(now, current)) {
			text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
			return .Failed
		}
		// No flags: an access list or a stream that cannot be kept is an error
		error = 0 if replace_file(base.win_path(target), base.win_path(temporary), base.win_path(backup), 0, nil, nil) else win.GetLastError()
		if !base.win_is_temporary_error(error) do break
		sys_sleep_ms(20 * (attempt + 1))
	}
	if error == base.WIN_FILE_NOT_FOUND { // deleted at the last moment
		if _, exists := base.win_stat(target, false); exists != 0 {
			error = base.win_move(temporary, target, false)
			if error == base.WIN_ALREADY_EXISTS || error == base.WIN_FILE_EXISTS {
				text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
				return .Failed
			}
		}
	} else if error == UNABLE_TO_MOVE_REPLACEMENT_2 {
		if back := base.win_move(backup, target, false); back != 0 {
			text_file_fail(&w.error, .Other, "Unable to write the file. Its content is in '%s'.", backup)
			return .Failed
		}
		return .Cannot_Replace
	}
	if error != 0 do return .Cannot_Replace
	remove = false

	if old, old_error := base.win_stat(backup, false); old_error == 0 {
		if !w.overwrite && !same_content_state(stamp_from(old), current) {
			if base.win_move(backup, target, true) != 0 {
				// The newer content must survive under some name
				text_file_fail(&w.error, .Modified_Since, "The file changed while it was saved. The other version is in '%s'.", backup)
				return .Failed
			}
			text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
			return .Failed
		}
		base.win_remove(backup, false)
	}
	w.stamp = stamp_from(written)
	if now, ok := sys_stamp_at(target); ok && now.exists && same_content_state(now, w.stamp) do w.stamp = now
	return .Done
}

// Never replaces anything, unless the user agreed.
@(private = "file")
create_file :: proc(w: ^Text_File_Write, target: string, bytes: []u8) {
	if error := base.win_create_folders(folder_of(target)); error != 0 {
		fail_system(&w.error, error, "Unable to create the folder")
		return
	}
	temporary, fd, error := create_temporary(target, false)
	if error != 0 {
		fail_system(&w.error, error, "Unable to create the file")
		return
	}
	written: base.Win_Stat
	written, error = finish_temporary(fd, bytes)
	if error == 0 do error = base.win_move(temporary, target, false)
	if error == 0 {
		w.stamp = stamp_from(written)
		if now, ok := sys_stamp_at(target); ok && now.exists do w.stamp = now
		return
	}
	base.win_remove(temporary, false)
	if error == base.WIN_ALREADY_EXISTS || error == base.WIN_FILE_EXISTS do text_file_fail(&w.error, .Modified_Since, "The file was created by another program.")
	else do fail_system(&w.error, error, "Unable to create the file")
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
	fd, error := open_file(target, win.GENERIC_WRITE | win.FILE_READ_ATTRIBUTES, base.WIN_OPEN_LINK)
	if error != 0 {
		fail_system(&w.error, error, "Unable to write the file")
		return
	}
	now, ok := sys_stamp_of(fd)
	if !w.overwrite && (!ok || !same_state(now, current)) {
		win.CloseHandle(fd)
		text_file_fail(&w.error, .Modified_Since, "The content of the file is newer on disk.")
		return
	}
	error = base.win_write_all(fd, bytes)
	if error == 0 && !win.SetEndOfFile(fd) do error = win.GetLastError()
	if error == 0 do error = flush(fd)
	if !win.CloseHandle(fd) && error == 0 do error = win.GetLastError()
	w.stamp, _ = sys_stamp_at(target) // closing may still move the time
	if error != 0 {
		fail_system(&w.error, error, "The file was only partly written, its new content is kept as a backup")
		w.partly_written = true
	}
}

// For backups: only the user may read it. Replaces atomically.
@(private)
sys_write_private_file :: proc(path: string, bytes: []u8, error: ^Text_File_Error) -> bool {
	if code := base.win_create_folders(folder_of(path)); code != 0 {
		fail_system(error, code, "Unable to create the folder of the backups")
		return false
	}
	temporary, fd, code := create_temporary(path, true)
	if code == 0 {
		_, code = finish_temporary(fd, bytes)
		if code == 0 do code = base.win_move(temporary, path, true)
		if code != 0 do base.win_remove(temporary, false)
	}
	if code != 0 {
		fail_system(error, code, "Unable to write the backup")
		return false
	}
	return true
}

@(private)
sys_delete_file :: proc(path: string) {base.win_remove(path, false)}

@(private)
sys_rename_file :: proc(from, to: string) -> bool {return base.win_move(from, to, true) == 0}

// Full paths of the files that end with `suffix`; the caller owns them.
@(private)
sys_list_files :: proc(folder, suffix: string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	entries, _ := base.win_read_folder(folder)
	for entry in entries {
		if !strings.has_prefix(entry.name, ".") && strings.has_suffix(entry.name, suffix) do append(&out, strings.concatenate({folder, "/", entry.name}, allocator))
	}
	return out[:]
}
