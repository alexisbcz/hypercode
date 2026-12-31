// Written for Hypercode. What the Windows files of all packages share: paths, errors, the state of files, folders, and access for the
// current user only. Everything can run on any thread.
//
// Paths in the editor use "/", with a lower case drive letter: "c:/folder/file" and "//server/share/file". win_path makes the form of the
// system from them, win_from_wide leads back. Nothing else should convert.
package base

import "base:runtime"
import "core:os"
import "core:strings"
import win "core:sys/windows"

foreign import system_kernel32 "system:Kernel32.lib"
foreign import system_advapi32 "system:Advapi32.lib"

@(private = "file", default_calling_convention = "system")
foreign system_kernel32 {
	@(link_name = "FindFirstFileExW")
	find_first_file_ex :: proc(name: win.wstring, level: i32, data: ^win.WIN32_FIND_DATAW, search: i32, filter: rawptr, flags: u32) -> win.HANDLE ---
}

@(private = "file", default_calling_convention = "system")
foreign system_advapi32 {
	ConvertStringSecurityDescriptorToSecurityDescriptorW :: proc(text: win.wstring, revision: u32, descriptor: ^rawptr, size: ^u32) -> win.BOOL ---
	GetKernelObjectSecurity :: proc(handle: win.HANDLE, information: u32, descriptor: rawptr, length: u32, needed: ^u32) -> win.BOOL ---
	SetKernelObjectSecurity :: proc(handle: win.HANDLE, information: u32, descriptor: rawptr) -> win.BOOL ---
	GetSecurityDescriptorOwner :: proc(descriptor: rawptr, owner: ^rawptr, defaulted: ^win.BOOL) -> win.BOOL ---
	EqualSid :: proc(a, b: rawptr) -> win.BOOL ---
}

#assert(size_of(win.WIN32_FIND_DATAW) == 592)
#assert(size_of(win.BY_HANDLE_FILE_INFORMATION) == 52)
#assert(size_of(win.SECURITY_ATTRIBUTES) == 24)

// A code of GetLastError; 0 = no error.
Win_Error :: win.DWORD

WIN_FILE_NOT_FOUND :: Win_Error(2)
WIN_PATH_NOT_FOUND :: Win_Error(3)
WIN_ACCESS_DENIED :: Win_Error(5)
WIN_INVALID_HANDLE :: Win_Error(6)
WIN_NOT_SAME_DEVICE :: Win_Error(17)
WIN_WRITE_PROTECT :: Win_Error(19)
WIN_SHARING_VIOLATION :: Win_Error(32)
WIN_LOCK_VIOLATION :: Win_Error(33)
WIN_NOT_SUPPORTED :: Win_Error(50)
WIN_FILE_EXISTS :: Win_Error(80)
WIN_INVALID_PARAMETER :: Win_Error(87)
WIN_BROKEN_PIPE :: Win_Error(109)
WIN_DISK_FULL :: Win_Error(112)
WIN_INVALID_NAME :: Win_Error(123)
WIN_DIR_NOT_EMPTY :: Win_Error(145)
WIN_ALREADY_EXISTS :: Win_Error(183)
WIN_NAME_TOO_LONG :: Win_Error(206)
WIN_DIRECTORY :: Win_Error(267) // the name of a directory is not valid
WIN_IO_INCOMPLETE :: Win_Error(996)
WIN_IO_PENDING :: Win_Error(997)
WIN_DISK_QUOTA :: Win_Error(1295)
WIN_CANT_RESOLVE_LINK :: Win_Error(1921)

win_is_missing :: proc(error: Win_Error) -> bool {
	switch error {
	case WIN_FILE_NOT_FOUND, WIN_PATH_NOT_FOUND, WIN_INVALID_NAME, 53 /* no network path */, 67 /* no network name */, 21 /* drive not ready */, 15 /* no such drive */: return true
	}
	return false
}

// In English if the system has it; without the full stop at the end.
win_error_text :: proc(error: Win_Error, allocator := context.temp_allocator) -> string {
	FROM_SYSTEM_IGNORE_INSERTS :: 0x1000 | 0x200
	ENGLISH :: 0x409
	buffer: [512]u16
	n := win.FormatMessageW(FROM_SYSTEM_IGNORE_INSERTS, nil, error, ENGLISH, raw_data(buffer[:]), len(buffer), nil)
	if n == 0 do n = win.FormatMessageW(FROM_SYSTEM_IGNORE_INSERTS, nil, error, 0, raw_data(buffer[:]), len(buffer), nil)
	if n == 0 do return strings.clone("unknown error", allocator)
	text, _ := win.utf16_to_utf8(buffer[:n], context.temp_allocator)
	return strings.clone(strings.trim_right(text, " \r\n."), allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Paths

// The form of the system for a path of the editor, zero terminated. `prefix`: with `\\?\`, as Node does it: paths may be long, and names such
// as "con" are files, not devices. Without it the path is for programs and the few calls that do not take it. "" for what cannot be a path,
// which every call refuses: with a zero inside, or with a second ":", which would lead into a hidden stream of a file.
win_path :: proc(path: string, allocator := context.temp_allocator, prefix := true) -> win.wstring {
	nothing :: proc(allocator: runtime.Allocator) -> win.wstring {return win.wstring(raw_data(make([]u16, 1, allocator)))}
	if path == "" || strings.index_byte(path, 0) >= 0 do return nothing(allocator)
	is_device := len(path) >= 4 && is_path_separator(int(path[0])) && is_path_separator(int(path[1])) && (path[2] == '?' || path[2] == '.') && is_path_separator(int(path[3]))
	if is_device {
		// Already in the form of the system: pipes, volumes
		slashes, _ := strings.replace_all(path, "/", "\\", context.temp_allocator)
		return win.utf8_to_wstring(slashes, allocator)
	}
	has_drive := has_drive_letter(path)
	if strings.index_byte(path[2:] if has_drive else path, ':') >= 0 do return nothing(allocator)
	// "c:" would be the current folder of the drive, which nobody means here
	full := win32_normalize(strings.concatenate({path, "/"}, context.temp_allocator) if has_drive && len(path) == 2 else path, context.temp_allocator)
	is_share := strings.has_prefix(full, "\\\\")
	is_drive := len(full) >= 3 && has_drive_letter(full) && full[2] == '\\'
	// A root keeps its separator: "C:\", "\\server\share\"
	if len(full) > 3 && !(is_share && strings.count(full, "\\") == 4) do full = strings.trim_suffix(full, "\\")
	if prefix && is_drive do full = strings.concatenate({`\\?\`, full}, context.temp_allocator)
	else if prefix && is_share do full = strings.concatenate({`\\?\UNC\`, full[2:]}, context.temp_allocator)
	return win.utf8_to_wstring(full, allocator)
}

// As text for programs and for people: "C:\folder\file".
win_native_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	out, was_allocated := strings.replace_all(path, "/", "\\", allocator)
	if !was_allocated do out = strings.clone(out, allocator)
	if len(out) == 2 && has_drive_letter(out) do out = strings.concatenate({out, "\\"}, allocator) // "c:" would be the current folder of the drive
	return out
}

// A path of the system in the form of the editor.
win_editor_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	rest := path
	start := ""
	if strings.has_prefix(rest, `\\?\UNC\`) do rest, start = rest[8:], "//"
	else if strings.has_prefix(rest, `\\?\`) do rest = rest[4:]
	out := strings.concatenate({start, rest}, allocator)
	bytes := transmute([]u8)out
	for &b in bytes do if b == '\\' do b = '/'
	if len(out) >= 2 && out[1] == ':' && out[0] >= 'A' && out[0] <= 'Z' do bytes[0] |= 0x20
	return out
}

win_from_wide :: proc(path: []u16, allocator := context.temp_allocator) -> string {
	text, _ := win.utf16_to_utf8(path, context.temp_allocator)
	return win_editor_path(text, allocator)
}

// Makes os.args text in UTF-8, whatever the code page of the process: the C runtime puts question marks for what its code page lacks. The
// line is split by the rules of that runtime, not by those of CommandLineToArgvW, which reads `""` inside of quotes in another way. Call it
// first.
win_read_arguments :: proc() {
	line, _ := win.utf16_to_utf8(wide_slice(win.GetCommandLineW()), context.temp_allocator)
	out := make([dynamic]string)
	b := strings.builder_make(context.temp_allocator)
	i := 0
	quoted := false
	for ; i < len(line) && (quoted || line[i] != ' ' && line[i] != '\t'); i += 1 { // the program: no escapes
		if line[i] == '"' do quoted = !quoted
		else do strings.write_byte(&b, line[i])
	}
	append(&out, strings.clone(strings.to_string(b)))
	for {
		for i < len(line) && (line[i] == ' ' || line[i] == '\t') do i += 1
		if i >= len(line) do break
		strings.builder_reset(&b)
		quoted = false
		for i < len(line) && (quoted || line[i] != ' ' && line[i] != '\t') {
			slashes := 0
			for i < len(line) && line[i] == '\\' do i, slashes = i + 1, slashes + 1
			before_quote := i < len(line) && line[i] == '"'
			for _ in 0 ..< (slashes / 2 if before_quote else slashes) do strings.write_byte(&b, '\\')
			if before_quote {
				i += 1
				if slashes % 2 == 1 do strings.write_byte(&b, '"')
				else if quoted && i < len(line) && line[i] == '"' {
					strings.write_byte(&b, '"')
					i += 1
				} else do quoted = !quoted
			} else if slashes == 0 {
				strings.write_byte(&b, line[i])
				i += 1
			}
		}
		append(&out, strings.clone(strings.to_string(b)))
	}
	os.args = out[:]
}

// A variable of this process; "" when it is missing.
win_environment :: proc(name: string, allocator := context.temp_allocator) -> string {
	name_w := win.utf8_to_wstring(name, context.temp_allocator)
	size := win.GetEnvironmentVariableW(name_w, nil, 0)
	if size == 0 do return ""
	buffer := make([]u16, size, context.temp_allocator)
	n := win.GetEnvironmentVariableW(name_w, win.LPWSTR(raw_data(buffer)), size)
	if n == 0 || n >= size do return ""
	text, _ := win.utf16_to_utf8(buffer[:n], allocator)
	return text
}

// "c:/windows/system32". Never from the environment.
win_system_folder :: proc(allocator := context.temp_allocator) -> string {
	buffer: [512]u16
	n := win.GetSystemDirectoryW(win.LPWSTR(raw_data(buffer[:])), len(buffer))
	if n == 0 || int(n) >= len(buffer) do return strings.clone("c:/windows/system32", allocator)
	return win_from_wide(buffer[:n], allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Files

WIN_SHARE_ALL :: win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE
WIN_OPEN_FOLDERS :: win.DWORD(0x02000000) // FILE_FLAG_BACKUP_SEMANTICS
WIN_OPEN_LINK :: win.DWORD(0x00200000) // FILE_FLAG_OPEN_REPARSE_POINT

@(private = "file") TAG_MOUNT_POINT :: 0xA0000003
@(private = "file") TAG_SYMLINK :: 0xA000000C

Win_Stat :: struct {
	attributes:  u32,
	reparse_tag: u32,
	is_disk:     bool, // false: a pipe or a device
	size:        i64,
	modified:    i64, // nanoseconds since 1970, as the others
	changed:     i64, // content or attributes
	created:     i64,
	volume:      u64,
	index:       u64, // of the file in the volume
	links:       u32,
}

win_is_folder :: proc(st: Win_Stat) -> bool {return st.attributes & 0x10 != 0}
win_is_read_only :: proc(st: Win_Stat) -> bool {return st.attributes & 0x1 != 0}
// Symbolic links and junctions. Other reparse points, such as files of a cloud drive, are what they seem to be.
win_is_link :: proc(st: Win_Stat) -> bool {
	return st.attributes & 0x400 != 0 && (st.reparse_tag == TAG_SYMLINK || st.reparse_tag == TAG_MOUNT_POINT)
}

@(private = "file")
unix_nanoseconds :: proc(ticks: i64) -> i64 {return (ticks - 116444736000000000) * 100}

win_stat_handle :: proc(handle: win.HANDLE) -> (st: Win_Stat, error: Win_Error) {
	FILE_TYPE_DISK :: 1
	if win.GetFileType(handle) != FILE_TYPE_DISK do return st, 0
	st.is_disk = true
	info: win.BY_HANDLE_FILE_INFORMATION
	if !win.GetFileInformationByHandle(handle, &info) do return st, win.GetLastError()
	st.attributes = info.dwFileAttributes
	st.size = i64(u64(info.nFileSizeHigh) << 32 | u64(info.nFileSizeLow))
	st.volume = u64(info.dwVolumeSerialNumber)
	st.index = u64(info.nFileIndexHigh) << 32 | u64(info.nFileIndexLow)
	st.links = info.nNumberOfLinks
	st.modified = win.FILETIME_as_unix_nanoseconds(info.ftLastWriteTime)
	st.created = win.FILETIME_as_unix_nanoseconds(info.ftCreationTime)
	st.changed = st.modified
	basic: win.FILE_BASIC_INFO
	if win.GetFileInformationByHandleEx(handle, .FileBasicInfo, &basic, size_of(basic)) && i64(basic.ChangeTime) != 0 do st.changed = unix_nanoseconds(i64(basic.ChangeTime))
	if st.attributes & 0x400 != 0 {
		tag: win.FILE_ATTRIBUTE_TAG_INFO
		if win.GetFileInformationByHandleEx(handle, .FileAttributeTagInfo, &tag, size_of(tag)) do st.reparse_tag = tag.ReparseTag
	}
	return st, 0
}

// `follow`: that of the target of a link.
win_stat :: proc(path: string, follow: bool) -> (st: Win_Stat, error: Win_Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	handle := win.CreateFileW(win_path(path), win.FILE_READ_ATTRIBUTES, WIN_SHARE_ALL, nil, win.OPEN_EXISTING, WIN_OPEN_FOLDERS | (0 if follow else WIN_OPEN_LINK), nil)
	if handle == win.INVALID_HANDLE_VALUE do return st, win.GetLastError()
	defer win.CloseHandle(handle)
	return win_stat_handle(handle)
}

win_exists :: proc(path: string) -> bool {
	_, error := win_stat(path, true)
	return error == 0
}

win_is_regular_file :: proc(path: string) -> bool {
	st, error := win_stat(path, true)
	return error == 0 && st.is_disk && !win_is_folder(st)
}

// Of an open file: without links, with the casing of the disk. In the form of the editor.
win_path_of_handle :: proc(handle: win.HANDLE, allocator := context.temp_allocator) -> (path: string, error: Win_Error) {
	buffer := make([]u16, 1024, context.temp_allocator)
	for {
		n := win.GetFinalPathNameByHandleW(handle, win.LPCWSTR(raw_data(buffer)), u32(len(buffer)), 0) // normalized, with a drive letter
		if n == 0 do return "", win.GetLastError()
		if int(n) < len(buffer) do return win_from_wide(buffer[:n], allocator), 0
		buffer = make([]u16, n + 1, context.temp_allocator)
	}
}

win_real_path :: proc(path: string, allocator := context.temp_allocator) -> (real: string, error: Win_Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator.data == context.temp_allocator.data)
	handle := win.CreateFileW(win_path(path), win.FILE_READ_ATTRIBUTES, WIN_SHARE_ALL, nil, win.OPEN_EXISTING, WIN_OPEN_FOLDERS, nil)
	if handle == win.INVALID_HANDLE_VALUE do return "", win.GetLastError()
	defer win.CloseHandle(handle)
	return win_path_of_handle(handle, allocator)
}

// The path with the letters that its names have on the disk, in the form of the editor: "c:/WORK/readme.TXT" and "c:/Work/README.txt" become
// the same. Links are not followed; what does not exist stays as it is. Blocks.
win_path_as_on_disk :: proc(path: string, allocator := context.temp_allocator) -> string {
	full := win_editor_path(path, context.temp_allocator)
	if len(full) < 4 || full[1] != ':' || full[2] != '/' || strings.index_any(full, "*?") >= 0 do return strings.clone(full, allocator)
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, full[:2])
	rest := full[3:]
	for rest != "" {
		end := strings.index_byte(rest, '/')
		name := rest[:end] if end >= 0 else rest
		rest = rest[end + 1:] if end >= 0 else ""
		if name == "" do continue
		data: win.WIN32_FIND_DATAW
		handle := win.FindFirstFileW(win_path(strings.concatenate({strings.to_string(out), "/", name}, context.temp_allocator)), &data)
		if handle != win.INVALID_HANDLE_VALUE {
			win.FindClose(handle)
			name = win_from_wide(wide_slice(win.wstring(&data.cFileName[0])), context.temp_allocator)
		}
		strings.write_byte(&out, '/')
		strings.write_string(&out, name)
	}
	return strings.clone(strings.to_string(out), allocator)
}

Win_Child_Entry :: struct {
	name:        string,
	attributes:  u32,
	reparse_tag: u32, // when it is a reparse point
}

// The entries of a folder in the order of the disk, without "." and "..".
win_read_folder :: proc(path: string, limit := max(int), allocator := context.temp_allocator) -> (entries: []Win_Child_Entry, error: Win_Error) {
	EX_INFO_BASIC :: 1 // no 8.3 names
	LARGE_FETCH :: 2
	NO_MORE_FILES :: 18
	// The star is no part of a path that could be checked, so it comes last
	text, _ := win.utf16_to_utf8(wide_slice(win_path(path)), context.temp_allocator)
	pattern := strings.concatenate({strings.trim_suffix(text, "\\"), "\\*"}, context.temp_allocator)
	if text == "" do return nil, WIN_PATH_NOT_FOUND
	data: win.WIN32_FIND_DATAW
	handle := find_first_file_ex(win.utf8_to_wstring(pattern, context.temp_allocator), EX_INFO_BASIC, &data, 0, nil, LARGE_FETCH)
	if handle == win.INVALID_HANDLE_VALUE {
		error = win.GetLastError()
		if error == WIN_FILE_NOT_FOUND { // an empty root of a drive
			if st, e := win_stat(path, true); e == 0 && win_is_folder(st) do return nil, 0
		}
		return nil, error
	}
	defer win.FindClose(handle)
	out := make([dynamic]Win_Child_Entry, 0, 64, allocator)
	for {
		length := 0
		for length < len(data.cFileName) && data.cFileName[length] != 0 do length += 1
		name, _ := win.utf16_to_utf8(data.cFileName[:length], allocator)
		if name != "." && name != ".." {
			if len(out) >= limit do return out[:], 0
			append(&out, Win_Child_Entry{name, data.dwFileAttributes, data.dwReserved0 if data.dwFileAttributes & 0x400 != 0 else 0})
		}
		if !win.FindNextFileW(handle, &data) {
			error = win.GetLastError()
			return out[:], 0 if error == NO_MORE_FILES else error
		}
	}
}

@(private)
wide_slice :: proc(s: win.wstring) -> []u16 {
	p := cast([^]u16)rawptr(s)
	n := 0
	for p[n] != 0 do n += 1
	return p[:n]
}

win_create_folder :: proc(path: string, attributes: ^win.SECURITY_ATTRIBUTES = nil) -> Win_Error {
	return 0 if win.CreateDirectoryW(win_path(path), attributes) else win.GetLastError()
}

// With all parents; no error when it is there already.
win_create_folders :: proc(path: string) -> Win_Error {
	error := win_create_folder(path)
	if error == WIN_ALREADY_EXISTS {
		st, stat_error := win_stat(path, true)
		return 0 if stat_error == 0 && win_is_folder(st) else error
	}
	if error != WIN_PATH_NOT_FOUND do return error
	parent := win32_dirname(path)
	if parent == path || parent == "." do return error
	if error = win_create_folders(parent); error != 0 do return error
	error = win_create_folder(path)
	return 0 if error == WIN_ALREADY_EXISTS else error
}

// Writes everything. The position must be where the file pointer is.
win_write_all :: proc(handle: win.HANDLE, bytes: []u8) -> Win_Error {
	rest := bytes
	for len(rest) > 0 {
		written: u32
		if !win.WriteFile(handle, raw_data(rest), u32(min(len(rest), 1 << 30)), &written, nil) do return win.GetLastError()
		if written == 0 do return WIN_DISK_FULL
		rest = rest[written:]
	}
	return 0
}

// Virus scanners and indexers open new files for a moment; what they block works a little later. As graceful-fs does for Node.
win_is_temporary_error :: proc(error: Win_Error) -> bool {
	return error == WIN_SHARING_VIOLATION || error == WIN_LOCK_VIOLATION || error == WIN_ACCESS_DENIED
}

// ---------------------------------------------------------------------------------------------------------------------
// Access for this user only

// In the allocator; nil when the system does not tell.
@(private = "file")
user_token :: proc(allocator: runtime.Allocator) -> ^win.TOKEN_USER {
	TOKEN_QUERY :: 0x8
	token: win.HANDLE
	if !win.OpenProcessToken(win.GetCurrentProcess(), TOKEN_QUERY, &token) do return nil
	defer win.CloseHandle(token)
	size: u32
	win.GetTokenInformation(token, .TokenUser, nil, 0, &size)
	if size == 0 do return nil
	buffer := make([]uintptr, int(size) / size_of(uintptr) + 1, allocator)
	if !win.GetTokenInformation(token, .TokenUser, raw_data(buffer), size, &size) do return nil
	return cast(^win.TOKEN_USER)raw_data(buffer)
}

// The security of a new file, folder or pipe that only this user can open. `descriptor` must be freed with win_private_destroy.
Win_Private :: struct {
	attributes: win.SECURITY_ATTRIBUTES,
	descriptor: rawptr,
}

// false when it cannot be made; nothing private may be created then.
win_private_init :: proc(p: ^Win_Private, is_folder := false) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	user := user_token(context.temp_allocator)
	if user == nil do return false
	sid_wide: win.LPCWSTR
	if !win.ConvertSidToStringSidW(cast(^win.SID)user.User.Sid, &sid_wide) do return false
	defer win.LocalFree(win.LPVOID(rawptr(sid_wide)))
	sid, _ := win.utf16_to_utf8(wide_slice(sid_wide), context.temp_allocator)
	// Owner, and a protected list with one entry: all rights for the user. What is created in a folder inherits it.
	text := strings.concatenate({"O:", sid, "D:P(A;", "OICI" if is_folder else "", ";FA;;;", sid, ")"}, context.temp_allocator)
	SDDL_REVISION_1 :: 1
	if !ConvertStringSecurityDescriptorToSecurityDescriptorW(win.utf8_to_wstring(text, context.temp_allocator), SDDL_REVISION_1, &p.descriptor, nil) do return false
	p.attributes = {nLength = size_of(win.SECURITY_ATTRIBUTES), lpSecurityDescriptor = p.descriptor}
	return true
}

win_private_destroy :: proc(p: ^Win_Private) {
	if p.descriptor != nil do win.LocalFree(p.descriptor)
	p^ = {}
}

// Makes a folder that only this user can enter, or makes one that is there private again. Fails for a link, and for a folder that belongs to
// somebody else, who could get access again at any time. ERROR_ACCESS_DENIED says so.
win_private_folder :: proc(path: string) -> Win_Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	p: Win_Private
	if !win_private_init(&p, true) do return WIN_ACCESS_DENIED
	defer win_private_destroy(&p)
	error := win_create_folder(path, &p.attributes)
	if error != WIN_ALREADY_EXISTS do return error

	OWNER :: 0x1
	DACL :: 0x4
	PROTECTED_DACL :: 0x80000000
	READ_CONTROL_WRITE_DAC :: 0x00020000 | 0x00040000
	handle := win.CreateFileW(win_path(path), win.FILE_READ_ATTRIBUTES | READ_CONTROL_WRITE_DAC, WIN_SHARE_ALL, nil, win.OPEN_EXISTING, WIN_OPEN_FOLDERS | WIN_OPEN_LINK, nil)
	if handle == win.INVALID_HANDLE_VALUE do return win.GetLastError()
	defer win.CloseHandle(handle)
	st, stat_error := win_stat_handle(handle)
	if stat_error != 0 do return stat_error
	if !win_is_folder(st) || st.attributes & 0x400 != 0 do return WIN_ACCESS_DENIED
	size: u32
	GetKernelObjectSecurity(handle, OWNER, nil, 0, &size)
	if size == 0 do return WIN_ACCESS_DENIED
	buffer := make([]uintptr, int(size) / size_of(uintptr) + 1, context.temp_allocator)
	if !GetKernelObjectSecurity(handle, OWNER, raw_data(buffer), size, &size) do return win.GetLastError()
	owner: rawptr
	defaulted: win.BOOL
	user := user_token(context.temp_allocator)
	if user == nil || !GetSecurityDescriptorOwner(raw_data(buffer), &owner, &defaulted) || owner == nil || !EqualSid(owner, user.User.Sid) do return WIN_ACCESS_DENIED
	return 0 if SetKernelObjectSecurity(handle, DACL | PROTECTED_DACL, p.descriptor) else win.GetLastError()
}
