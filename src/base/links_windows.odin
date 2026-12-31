// Written for Hypercode. Symbolic links and junctions of Windows, moving and deleting with the patience that other programs make necessary.
package base

import "core:strings"
import "core:time"
import win "core:sys/windows"

// Where a link leads, as it is written in it, in the form of the editor.
win_read_link :: proc(path: string, allocator := context.temp_allocator) -> (target: string, is_junction: bool, error: Win_Error) {
	FSCTL_GET_REPARSE_POINT :: 0x000900A8
	Reparse_Data :: struct {
		tag:                                u32,
		data_length, reserved:              u16,
		substitute_offset, substitute_length: u16, // bytes
		print_offset, print_length:         u16,
		rest:                               [16 * 1024 - 16]u8, // of a symbolic link: flags (u32), then the names
	}
	#assert(size_of(Reparse_Data) == 16 * 1024)
	handle := win.CreateFileW(win_path(path), win.FILE_READ_ATTRIBUTES, WIN_SHARE_ALL, nil, win.OPEN_EXISTING, WIN_OPEN_FOLDERS | WIN_OPEN_LINK, nil)
	if handle == win.INVALID_HANDLE_VALUE do return "", false, win.GetLastError()
	defer win.CloseHandle(handle)
	data := new(Reparse_Data, context.temp_allocator)
	size: u32
	if !win.DeviceIoControl(handle, FSCTL_GET_REPARSE_POINT, nil, 0, data, size_of(Reparse_Data), &size, nil) do return "", false, win.GetLastError()
	start := 0
	switch data.tag {
	case 0xA000000C: start = 4
	case 0xA0000003: is_junction = true
	case: return "", false, WIN_NOT_SUPPORTED
	}
	name :: proc(data: ^Reparse_Data, start, offset, length: int) -> string {
		if length == 0 || length % 2 != 0 || start + offset + length > len(data.rest) do return ""
		units := make([]u16, length / 2, context.temp_allocator)
		for &u, i in units do u = u16(data.rest[start + offset + 2 * i]) | u16(data.rest[start + offset + 2 * i + 1]) << 8
		text, _ := win.utf16_to_utf8(units, context.temp_allocator)
		return text
	}
	text := name(data, start, int(data.print_offset), int(data.print_length))
	if text == "" {
		text = name(data, start, int(data.substitute_offset), int(data.substitute_length))
		if strings.has_prefix(text, `\??\`) do text = strings.concatenate({`\\?\`, text[4:]}, context.temp_allocator)
	}
	if text == "" do return "", is_junction, WIN_CANT_RESOLVE_LINK
	return win_editor_path(text, allocator), is_junction, 0
}

// Needs the developer mode or an administrator, else ERROR_PRIVILEGE_NOT_HELD.
win_create_link :: proc(path, target: string, is_folder: bool) -> Win_Error {
	DIRECTORY :: 0x1
	ALLOW_UNPRIVILEGED_CREATE :: 0x2
	native := win.utf8_to_wstring(win_native_path(target), context.temp_allocator) // it may be relative
	flags := u32(ALLOW_UNPRIVILEGED_CREATE) | (DIRECTORY if is_folder else 0)
	return 0 if win.CreateSymbolicLinkW(win_path(path), native, flags) != win.BOOLEAN(false) else win.GetLastError()
}

// Moves within a volume; ERROR_NOT_SAME_DEVICE otherwise. Tries again for two seconds when another program has the file open for a moment.
win_move :: proc(from, to: string, replace: bool) -> Win_Error {
	REPLACE_EXISTING :: 0x1
	start := time.tick_now()
	for attempt := 0; ; attempt += 1 {
		if win.MoveFileExW(win_path(from), win_path(to), REPLACE_EXISTING if replace else 0) do return 0
		error := win.GetLastError()
		if !win_is_temporary_error(error) || time.tick_since(start) > 2 * time.Second do return error
		if attempt == 0 {
			// A folder or a read-only file at the target will not go away
			if st, e := win_stat(to, false); e == 0 && (win_is_folder(st) || win_is_read_only(st)) do return error
			if _, e := win_stat(from, false); e != 0 do return error
		}
		time.sleep(time.Duration(min(100, 10 * (attempt + 1))) * time.Millisecond)
	}
}

// Deletes a file, a link itself, or an empty folder if `folder`. Also when it is read-only, as on the other systems.
win_remove :: proc(path: string, folder: bool) -> Win_Error {
	READ_ONLY :: 0x1
	NORMAL :: 0x80
	name := win_path(path)
	st, stat_error := win_stat(path, false)
	if stat_error != 0 do return stat_error
	as_folder := win_is_folder(st)
	if as_folder && !folder && !win_is_link(st) do return WIN_ACCESS_DENIED
	if win_is_read_only(st) && !win.SetFileAttributesW(name, st.attributes & ~u32(READ_ONLY) if st.attributes & ~u32(READ_ONLY) != 0 else NORMAL) do return win.GetLastError()
	error: Win_Error
	for attempt in 0 ..< 6 {
		if win.RemoveDirectoryW(name) if as_folder else win.DeleteFileW(name) do return 0
		error = win.GetLastError()
		if error != WIN_SHARING_VIOLATION && error != WIN_DIR_NOT_EMPTY do break
		if error == WIN_DIR_NOT_EMPTY { // files that are being deleted are still there for a moment
			if entries, _ := win_read_folder(path, 1); len(entries) > 0 && attempt >= 2 do break
		}
		time.sleep(time.Duration(20 * (attempt + 1)) * time.Millisecond)
	}
	if win_is_read_only(st) do win.SetFileAttributesW(name, st.attributes)
	return error
}

// With everything in it. Links are deleted, never followed. No error when there is nothing.
win_remove_recursively :: proc(path: string) -> Win_Error {
	st, stat_error := win_stat(path, false)
	if stat_error != 0 do return 0 if win_is_missing(stat_error) else stat_error
	first: Win_Error
	if win_is_folder(st) && !win_is_link(st) {
		entries, error := win_read_folder(path)
		if error != 0 do return error
		for entry in entries {
			if e := win_remove_recursively(strings.concatenate({strings.trim_suffix(path, "/"), "/", entry.name}, context.temp_allocator)); e != 0 && first == 0 do first = e
		}
	}
	if first != 0 do return first
	error := win_remove(path, true)
	return 0 if win_is_missing(error) else error
}
