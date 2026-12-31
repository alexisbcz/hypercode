// Written for Hypercode.
package ext_host

import "core:c"
import "core:sys/posix"

@(private = "file")
SOL_SOCKET :: 1
@(private = "file")
SO_PEERCRED :: 17

foreign import libc_socket "system:c"

@(private = "file", default_calling_convention = "c")
foreign libc_socket {
	@(link_name = "getsockopt")
	raw_getsockopt :: proc(socket: c.int, level, name: c.int, value: rawptr, length: ^posix.socklen_t) -> c.int ---
}

// The process that connected, as the kernel noted it at that moment. Only of this user.
@(private)
socket_peer_process :: proc(fd: posix.FD) -> (pid: posix.pid_t, ok: bool) {
	Credentials :: struct {
		pid: posix.pid_t,
		uid: posix.uid_t,
		gid: posix.gid_t,
	}
	peer: Credentials
	size := posix.socklen_t(size_of(peer))
	if raw_getsockopt(c.int(fd), SOL_SOCKET, SO_PEERCRED, &peer, &size) != 0 do return
	return peer.pid, int(size) == size_of(peer) && peer.pid > 0 && peer.uid == posix.getuid()
}
