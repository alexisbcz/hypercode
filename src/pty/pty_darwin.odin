// Written for Hypercode. macOS side of pty_posix.odin: libproc for descriptors and process names.
package pty

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"

foreign import libsystem_proc "system:System"

@(private = "file", default_calling_convention = "c")
foreign libsystem_proc {
	proc_name :: proc(pid: c.int, buffer: rawptr, size: u32) -> c.int ---
}

@(private) TIOCSWINSZ :: 0x80087467
@(private) TIOCSCTTY :: 0x20007461
@(private) SIGNAL_COUNT :: 32
@(private) FALLBACK_SHELL :: "/bin/zsh"

@(private = "file")
Fd_Info :: struct {
	fd:   i32,
	type: u32,
}

// In the forked child. Closes everything the editor had open without close-on-exec, except for `error_pipe`. Descriptors that do not fit
// in the list are found by the next round, because the first ones are closed by then.
@(private)
child_close_descriptors :: proc "contextless" (child: ^Child) {
	fds := cast([^]Fd_Info)raw_data(child.scratch)
	fds_size := i32(len(child.scratch) * size_of(u64))
	for {
		size := darwin.proc_pidinfo(posix.getpid(), .LISTFDS, 0, fds, fds_size)
		closed := 0
		for i in 0 ..< int(size) / size_of(Fd_Info) {
			fd := posix.FD(fds[i].fd)
			if fd > 2 && fd != child.error_pipe {
				posix.close(fd)
				closed += 1
			}
		}
		if closed == 0 || size < fds_size do break
	}
}

@(private)
os_process_name :: proc(pid: int, allocator: runtime.Allocator) -> string {
	buffer: [darwin.PIDPATHINFO_MAXSIZE]u8
	n := darwin.proc_pidpath(posix.pid_t(pid), &buffer[0], len(buffer))
	if n > 0 {
		path := string(buffer[:n])
		return strings.clone(path[strings.last_index_byte(path, '/') + 1:], allocator)
	}
	n = proc_name(c.int(pid), &buffer[0], len(buffer))
	return strings.clone(string(buffer[:max(n, 0)]), allocator)
}

@(private)
os_process_directory :: proc(pid: int, allocator: runtime.Allocator) -> string {
	#assert(size_of(darwin.proc_vnodepathinfo) == 2352)
	info: darwin.proc_vnodepathinfo
	n := darwin.proc_pidinfo(posix.pid_t(pid), .VNODEPATHINFO, 0, &info, size_of(info))
	if n < size_of(info) do return ""
	return strings.clone(string(cstring(&info.pvi_cdir.vip_path[0])), allocator)
}
