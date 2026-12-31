// Written for Hypercode. The trash of the desktops, after the FreeDesktop.org Trash specification 1.0.
package base

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private = "file") PRIVATE_FOLDER :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR}

@(private = "file")
Trash_Folder :: struct {
	path: string,
	top:  string, // of its volume; "" for the one in the home folder, which names files with their absolute path
}

// Moves a file, folder or link to the trash; a link itself, not what it points to. Any thread. `path` is absolute. `trashed` is where it is
// now, `message` why it failed; both in the allocator. Never copies: a volume where no trash can be made has none, and nothing is lost.
trash_move :: proc(path: string, allocator := context.allocator) -> (trashed, message: string, ok: bool) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	path := path
	for len(path) > 1 && path[len(path) - 1] == '/' do path = path[:len(path) - 1]
	slash := strings.last_index_byte(path, '/')
	name := path[slash + 1:]
	if slash < 0 || name == "" || name == "." || name == ".." || strings.index_byte(path, 0) >= 0 {
		return "", strings.clone("The path is not valid", allocator), false
	}
	folder, folder_ok := trash_real_path(path[:max(slash, 1)], scratch)
	real := strings.concatenate({"" if folder == "/" else folder, "/", name}, scratch)
	info, folder_info: posix.stat_t
	if !folder_ok || posix.lstat(strings.clone_to_cstring(real, scratch), &info) != .OK || posix.stat(strings.clone_to_cstring(folder, scratch), &folder_info) != .OK {
		return "", strings.clone_from_cstring(posix.strerror(posix.errno()), allocator), false
	}
	// A volume that is mounted here belongs to another one than its folder
	if info.st_dev != folder_info.st_dev do return "", strings.clone("A mounted volume cannot be moved to the trash", allocator), false

	errno := posix.Errno.EXDEV
	if home, home_ok := home_trash(scratch); home_ok {
		trashed, errno = trash_into(real, name, home, scratch, allocator)
		if errno == .NONE do return trashed, "", true
	}
	if errno == .EXDEV {
		top := top_folder(folder, info.st_dev, scratch)
		if other, other_ok := volume_trash(top, info.st_dev, scratch); other_ok {
			trashed, errno = trash_into(real, name, other, scratch, allocator)
			if errno == .NONE do return trashed, "", true
		}
		if errno == .EXDEV do return "", strings.clone("The volume of this file has no trash", allocator), false
	}
	if errno == .EINVAL do return "", strings.clone("The trash cannot be moved to itself", allocator), false
	return "", strings.clone_from_cstring(posix.strerror(errno), allocator), false
}

@(private = "file")
trash_real_path :: proc(path: string, allocator: runtime.Allocator) -> (string, bool) {
	buffer: [posix.PATH_MAX]u8
	resolved := posix.realpath(strings.clone_to_cstring(path, allocator), raw_data(buffer[:]))
	if resolved == nil do return "", false
	return strings.clone(string(resolved), allocator), true
}

@(private = "file")
home_trash :: proc(allocator: runtime.Allocator) -> (trash: Trash_Folder, ok: bool) {
	data := string(posix.getenv("XDG_DATA_HOME"))
	if !strings.has_prefix(data, "/") { // the specification ignores relative paths
		home := string(posix.getenv("HOME"))
		if !strings.has_prefix(home, "/") do return
		data = strings.concatenate({strings.trim_right(home, "/"), "/.local/share"}, allocator)
	}
	for i in 1 ..< len(data) do if data[i] == '/' do posix.mkdir(strings.clone_to_cstring(data[:i], allocator), PRIVATE_FOLDER)
	posix.mkdir(strings.clone_to_cstring(data, allocator), PRIVATE_FOLDER)
	trash.path = strings.concatenate({strings.trim_right(data, "/"), "/Trash"}, allocator)
	return trash, make_trash(trash.path, allocator)
}

// The folder and its two parts exist. Existing ones keep their mode.
@(private = "file")
make_trash :: proc(path: string, allocator: runtime.Allocator) -> bool {
	for part in ([3]string{"", "/files", "/info"}) {
		folder := strings.clone_to_cstring(strings.concatenate({path, part}, allocator), allocator)
		if posix.mkdir(folder, PRIVATE_FOLDER) == .OK do continue
		info: posix.stat_t
		if posix.errno() != .EEXIST || posix.stat(folder, &info) != .OK || !posix.S_ISDIR(info.st_mode) do return false
	}
	return true
}

// Where the volume of `folder` is mounted.
@(private = "file")
top_folder :: proc(folder: string, device: posix.dev_t, allocator: runtime.Allocator) -> string {
	top := folder
	for top != "/" {
		parent := top[:max(strings.last_index_byte(top, '/'), 1)]
		info: posix.stat_t
		if posix.stat(strings.clone_to_cstring(parent, allocator), &info) != .OK || info.st_dev != device do break
		top = parent
	}
	return top
}

@(private = "file")
volume_trash :: proc(top: string, device: posix.dev_t, allocator: runtime.Allocator) -> (trash: Trash_Folder, ok: bool) {
	prefix := "" if top == "/" else top
	user := posix.getuid()
	mine :: proc(path: string, device: posix.dev_t, allocator: runtime.Allocator) -> bool {
		info: posix.stat_t
		if posix.lstat(strings.clone_to_cstring(path, allocator), &info) != .OK do return false
		return posix.S_ISDIR(info.st_mode) && info.st_uid == posix.getuid() && info.st_dev == device
	}
	// The one the administrator has made: a real folder with the sticky bit, else others could exchange what is in it
	shared := fmt.aprintf("%s/.Trash", prefix, allocator = allocator)
	info: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(shared, allocator), &info) == .OK && posix.S_ISDIR(info.st_mode) && .ISVXT in info.st_mode {
		path := fmt.aprintf("%s/%d", shared, user, allocator = allocator)
		posix.mkdir(strings.clone_to_cstring(path, allocator), PRIVATE_FOLDER)
		if mine(path, device, allocator) && make_trash(path, allocator) do return {path, top}, true
	}
	path := fmt.aprintf("%s/.Trash-%d", prefix, user, allocator = allocator)
	posix.mkdir(strings.clone_to_cstring(path, allocator), PRIVATE_FOLDER)
	return {path, top}, mine(path, device, allocator) && make_trash(path, allocator)
}

@(private = "file")
trash_into :: proc(path, name: string, trash: Trash_Folder, scratch, allocator: runtime.Allocator) -> (trashed: string, errno: posix.Errno) {
	// The note about the file comes first; creating it reserves the name
	now := posix.time(nil)
	local: posix.tm
	posix.localtime_r(&now, &local)
	original := path if trash.top == "" else path[len(trash.top) + (0 if trash.top == "/" else 1):]
	note := fmt.aprintf(
		"[Trash Info]\nPath=%s\nDeletionDate=%04d-%02d-%02dT%02d:%02d:%02d\n",
		percent_encoded_path(original, scratch),
		local.tm_year + 1900, local.tm_mon + 1, local.tm_mday, local.tm_hour, local.tm_min, local.tm_sec,
		allocator = scratch,
	)
	extension := strings.last_index_byte(name, '.')
	if extension <= 0 do extension = len(name)
	for attempt in 1 ..< 10000 {
		unique := name
		if attempt > 100 { // many of the same name: do not try them all
			unique = fmt.aprintf("%s.%x%s", name[:extension], time.now()._nsec, name[extension:], allocator = scratch)
		} else if attempt > 1 {
			unique = fmt.aprintf("%s.%d%s", name[:extension], attempt, name[extension:], allocator = scratch)
		}
		MAX_NAME :: 255 - len(".trashinfo")
		if len(unique) > MAX_NAME {
			cut := MAX_NAME - 20
			for cut > 0 && unique[cut] & 0xC0 == 0x80 do cut -= 1
			unique = fmt.aprintf("%s.%x", unique[:cut], time.now()._nsec, allocator = scratch)
		}
		note_path := strings.clone_to_cstring(strings.concatenate({trash.path, "/info/", unique, ".trashinfo"}, scratch), scratch)
		fd := posix.open(note_path, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd < 0 {
			if errno = posix.errno(); errno == .EEXIST do continue
			return
		}
		written := posix.write(fd, raw_data(note), len(note)) == len(note)
		if posix.close(fd) != .OK || !written {
			posix.unlink(note_path)
			return "", .ENOSPC
		}
		target := strings.concatenate({trash.path, "/files/", unique}, scratch)
		from, to := strings.clone_to_cstring(path, scratch), strings.clone_to_cstring(target, scratch)
		errno = file_rename(from, to, .Exclusive)
		if errno == .EINVAL || errno == .ENOSYS { // also what a volume without this kind says
			existing: posix.stat_t
			if posix.lstat(to, &existing) == .OK do errno = .EEXIST
			else do errno = .NONE if posix.rename(from, to) == 0 else posix.errno()
		}
		if errno == .NONE do return strings.clone(target, allocator), .NONE
		posix.unlink(note_path)
		if errno != .EEXIST do return
	}
	return
}

@(private = "file")
percent_encoded_path :: proc(path: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(0, len(path) + 16, allocator)
	for i in 0 ..< len(path) {
		switch path[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~', '!', '*', '\'', '(', ')': strings.write_byte(&b, path[i])
		case: fmt.sbprintf(&b, "%%%02X", path[i])
		}
	}
	return strings.to_string(b)
}
