// Written for Hypercode; behaviour follows the network adapters in vscode/src/vs/workbench/contrib/debug/node/debugAdapter.ts (MIT)
// A client connection to a TCP or Unix socket. This file is OS-neutral; socket_<os>.odin provides the os_ procs.
//
// One I/O thread connects, trying again until the time limit while the server starts, and then moves the bytes. The owner calls
// every proc from one thread; no call blocks. The callbacks run on the I/O thread.
package dap

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"

@(private)
Socket_Options :: struct {
	endpoint:     Endpoint, // strings are only read during socket_start. TCP port 0 = wait for socket_set_port
	time_limit:   time.Duration, // for connecting
	data:         rawptr,
	on_connected: proc(data: rawptr),
	on_input:     proc(data: rawptr, bytes: []u8), // the bytes are borrowed
	on_closed:    proc(data: rawptr, never_connected: bool), // exactly once, the last callback
}

@(private)
Socket :: struct {
	using _os:    Os_Socket,
	allocator:    runtime.Allocator,
	refs:         int, // owner, I/O thread; atomic
	options:      Socket_Options,
	host_or_path: string, // owned

	// Guarded by `mutex`.
	mutex:        sync.Mutex,
	port:         int,
	output:       [dynamic]u8, // output[output_start:] is not sent yet
	output_start: int,
	closed:       bool, // nothing can be sent any more
	abandoned:    bool, // the owner is gone: end at once
	finishing:    bool, // the server is gone: read what is left, then end
}

// nil when no thread or pipe could be made. `allocator` must be usable from any thread.
@(private)
socket_start :: proc(options: Socket_Options, allocator: runtime.Allocator) -> ^Socket {
	s := new(Socket, allocator)
	s.allocator = allocator
	s.options = options
	s.output.allocator = allocator
	switch e in options.endpoint {
	case Tcp_Endpoint: s.host_or_path, s.port = strings.clone(e.host, allocator), e.port
	case Unix_Endpoint: s.host_or_path = strings.clone(e.path, allocator)
	}
	s.refs = 2
	if !os_socket_start(s) {
		s.refs = 1
		socket_release(s)
		return nil
	}
	return s
}

@(private)
socket_set_port :: proc(s: ^Socket, port: int) {
	sync.mutex_lock(&s.mutex)
	s.port = port
	sync.mutex_unlock(&s.mutex)
	os_socket_wake(s)
}

// Queues a copy of the bytes, also before the connection exists.
@(private)
socket_write :: proc(s: ^Socket, chunks: ..[]u8) -> bool {
	sync.mutex_lock(&s.mutex)
	ok := !s.closed && !s.finishing
	if ok do for chunk in chunks do append(&s.output, ..chunk)
	sync.mutex_unlock(&s.mutex)
	if ok do os_socket_wake(s)
	return ok
}

@(private)
socket_finish :: proc(s: ^Socket) {
	sync.mutex_lock(&s.mutex)
	s.finishing = true
	sync.mutex_unlock(&s.mutex)
	os_socket_wake(s)
}

// nil is allowed.
@(private)
socket_destroy :: proc(s: ^Socket) {
	if s == nil do return
	sync.mutex_lock(&s.mutex)
	s.abandoned = true
	sync.mutex_unlock(&s.mutex)
	os_socket_wake(s)
	socket_release(s)
}

@(private)
socket_release :: proc(s: ^Socket) {
	if sync.atomic_sub(&s.refs, 1) != 1 do return
	os_socket_destroy(s)
	delete(s.output)
	delete(s.host_or_path, s.allocator)
	free(s, s.allocator)
}
