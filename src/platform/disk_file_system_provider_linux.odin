// Ported from vscode/src/vs/platform/files/node/diskFileSystemProvider.ts (MIT)
// Linux side of disk_file_system_provider_posix.odin.
package platform

import "core:strings"
import "core:sys/posix"
import "hc:base"

@(private)
SYSTEM_CAPABILITIES :: File_System_Capabilities{.Path_Case_Sensitive}

// The time of the last change of its state where the volume does not keep the other one, as node.js.
@(private)
creation_time :: proc(path: string, st: ^posix.stat_t) -> posix.timespec {
	return base.file_birth_time(c_path(path)) or_else st.st_ctim
}

@(private)
flush_to_disk :: proc(fd: posix.FD) -> bool {return posix.fsync(fd) == .OK}

@(private)
move_to_trash :: proc(path: string) -> bool {
	_, _, ok := base.trash_move(path, context.temp_allocator)
	return ok
}

// The path on disk without links; `path` itself when it does not exist.
@(private)
real_path_of :: proc(path: string, allocator := context.allocator) -> string {
	buffer: [posix.PATH_MAX]u8
	resolved := posix.realpath(c_path(path), raw_data(buffer[:]))
	return strings.clone(string(resolved) if resolved != nil else path, allocator)
}

// The content, the permissions and what the volume of the target takes of the extended attributes. A new file that cannot be completed
// is removed.
@(private)
copy_one_file :: proc(from, to: string) -> posix.Errno {
	source := posix.open(c_path(from), {.NONBLOCK, .CLOEXEC})
	if source < 0 do return posix.errno()
	defer posix.close(source)
	st, existing: posix.stat_t
	if posix.fstat(source, &st) != .OK do return posix.errno()
	if posix.S_ISDIR(st.st_mode) do return .EISDIR
	if !posix.S_ISREG(st.st_mode) do return .EOPNOTSUPP
	exists := posix.stat(c_path(to), &existing) == .OK
	if exists && existing.st_dev == st.st_dev && existing.st_ino == st.st_ino do return .NONE // would empty itself
	if exists && !posix.S_ISREG(existing.st_mode) do return .EISDIR if posix.S_ISDIR(existing.st_mode) else .EOPNOTSUPP
	mode := st.st_mode & FOLDER_MODE
	// Until it is complete, nobody else can read it
	target := posix.open(c_path(to), {.WRONLY, .CREAT, .CLOEXEC, .TRUNC}, {.IRUSR, .IWUSR})
	if target < 0 do return posix.errno()
	errno := base.file_copy_content(source, target)
	if errno == .NONE {
		base.file_copy_attributes(source, target)
		if posix.fchmod(target, mode) != .OK && !exists do errno = posix.errno()
	}
	if posix.close(target) != .OK && errno == .NONE do errno = posix.errno()
	if errno != .NONE && !exists do posix.unlink(c_path(to))
	return errno
}
