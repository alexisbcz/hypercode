// Ported from vscode/src/vs/platform/files/node/diskFileSystemProvider.ts (MIT)
// macOS side of disk_file_system_provider_posix.odin.
package platform

import "core:c"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"
import "hc:gfx"

foreign import provider_fcntl "system:System"

@(private = "file")
@(default_calling_convention = "c")
foreign provider_fcntl {
	@(link_name = "fcntl")
	fcntl_c :: proc(fd: posix.FD, command: c.int, #c_vararg args: ..any) -> c.int ---
}

@(private = "file") F_FULLFSYNC :: 51
@(private = "file") F_GETPATH :: 50
@(private = "file") O_EVTONLY :: 0x8000

@(private)
SYSTEM_CAPABILITIES :: File_System_Capabilities{}

@(private)
creation_time :: proc(path: string, st: ^posix.stat_t) -> posix.timespec {return st.st_birthtimespec}

// Down to the medium where the volume supports it.
@(private)
flush_to_disk :: proc(fd: posix.FD) -> bool {
	return fcntl_c(fd, F_FULLFSYNC) == 0 || posix.fsync(fd) == .OK
}

@(private)
move_to_trash :: proc(path: string) -> bool {return gfx.shell_trash(path)}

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

// Clones the blocks on APFS when the target does not exist.
@(private)
copy_one_file :: proc(from, to: string) -> posix.Errno {
	flags := darwin.COPYFILE_ALL
	if posix.access(c_path(to), posix.F_OK) != .OK do flags += {.CLONE}
	return .NONE if darwin.copyfile(c_path(from), c_path(to), nil, flags) == 0 else posix.errno()
}
