// Written for Hypercode.
package ext_host

import "core:c"
import "core:sys/posix"

@(private = "file")
SOL_LOCAL :: 0
@(private = "file")
LOCAL_PEERPID :: 2

foreign import libsystem "system:System"

@(private = "file", default_calling_convention = "c")
foreign libsystem {
	@(link_name = "getsockopt")
	raw_getsockopt :: proc(socket: c.int, level, name: c.int, value: rawptr, length: ^posix.socklen_t) -> c.int ---
}

// The process that connected.
@(private)
socket_peer_process :: proc(fd: posix.FD) -> (pid: posix.pid_t, ok: bool) {
	size := posix.socklen_t(size_of(pid))
	ok = raw_getsockopt(c.int(fd), SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0
	return
}
