#+build darwin, linux
// Written for Hypercode; behaviour follows the network adapters in vscode/src/vs/workbench/contrib/debug/node/debugAdapter.ts (MIT)
// macOS and Linux side of socket.odin: BSD sockets and poll.
package dap

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "hc:base"

@(private = "file")
F_SETNOSIGPIPE :: 73 // macOS: writing to a dead server must give an error instead of a signal that ends the editor
@(private = "file")
RETRY_DELAY :: 50 * time.Millisecond

@(private)
Os_Socket :: struct {
	fd:   posix.FD, // of the I/O thread; 0 = none
	wake: [2]posix.FD, // self-pipe that interrupts poll()
}

@(private = "file")
close_fd :: proc(fd: ^posix.FD) {
	if fd^ > 0 do posix.close(fd^)
	fd^ = 0
}

@(private = "file")
set_flags :: proc(fd: posix.FD) {
	posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
	posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | c.int(posix.O_NONBLOCK))
}

@(private)
os_socket_start :: proc(s: ^Socket) -> bool {
	if posix.pipe(&s.wake) != .OK do return false
	set_flags(s.wake[0])
	set_flags(s.wake[1])
	return thread.create_and_start_with_data(s, socket_thread, self_cleanup = true, name = "dap socket") != nil
}

@(private)
os_socket_wake :: proc(s: ^Socket) {
	byte := [1]u8{0}
	posix.write(s.wake[1], &byte[0], 1)
}

@(private)
os_socket_destroy :: proc(s: ^Socket) {
	close_fd(&s.fd)
	close_fd(&s.wake[0])
	close_fd(&s.wake[1])
}

@(private = "file")
Wanted :: struct {
	port:              int,
	stop, has_output: bool,
	finishing:         bool,
}

@(private = "file")
state_of :: proc(s: ^Socket) -> Wanted {
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	return {s.port, s.abandoned, s.output_start < len(s.output), s.finishing}
}

// Waits for the wake pipe and maybe the socket. ready is false after an interruption or the timeout.
@(private = "file")
wait :: proc(s: ^Socket, events: posix.Poll_Event, timeout: time.Duration) -> (got: posix.Poll_Event, ready: bool, failed: bool) {
	fds := [2]posix.pollfd{{fd = s.wake[0], events = {.IN}}, {fd = s.fd if s.fd != 0 && events != {} else -1, events = events}}
	ms := c.int(-1) if timeout < 0 else c.int(timeout / time.Millisecond) + 1
	n := posix.poll(&fds[0], len(fds), ms)
	if n < 0 do return {}, false, posix.errno() != .EINTR && posix.errno() != .EAGAIN
	if fds[0].revents != {} {
		drain: [256]u8
		for posix.read(s.wake[0], &drain[0], len(drain)) > 0 {}
	}
	return fds[1].revents, fds[1].revents != {}, false
}

@(private = "file")
socket_thread :: proc(data: rawptr) {
	s := cast(^Socket)data
	defer socket_release(s)
	when ODIN_OS == .Linux do base.thread_block_broken_pipe_signal() // what F_SETNOSIGPIPE does on macOS
	connected := connect(s)
	if connected {
		s.options.on_connected(s.options.data)
		transfer(s)
	}
	sync.mutex_lock(&s.mutex)
	s.closed = true
	sync.mutex_unlock(&s.mutex)
	close_fd(&s.fd)
	s.options.on_closed(s.options.data, !connected)
}

@(private = "file")
connect :: proc(s: ^Socket) -> bool {
	deadline := time.tick_add(time.tick_now(), s.options.time_limit)
	for {
		now := state_of(s)
		remaining := time.tick_diff(time.tick_now(), deadline)
		if now.stop || now.finishing || remaining <= 0 do return false
		_, is_tcp := s.options.endpoint.(Tcp_Endpoint)
		if is_tcp && now.port == 0 {
			if _, _, failed := wait(s, {}, remaining); failed do return false
			continue
		}
		if (connect_tcp(s, now.port, deadline) if is_tcp else connect_unix(s, deadline)) do return true
		// Nobody listens yet.
		if _, _, failed := wait(s, {}, min(RETRY_DELAY, remaining)); failed do return false
	}
}

@(private = "file")
connect_tcp :: proc(s: ^Socket, port: int, deadline: time.Tick) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	service := fmt.ctprintf("%d", port)
	hints := posix.addrinfo{ai_socktype = .STREAM}
	list: ^posix.addrinfo
	if posix.getaddrinfo(strings.clone_to_cstring(s.host_or_path, context.temp_allocator), service, &hints, &list) != nil do return false
	defer posix.freeaddrinfo(list)
	for info := list; info != nil; info = info.ai_next {
		fd := posix.socket(info.ai_family, info.ai_socktype, info.ai_protocol)
		if fd < 0 do continue
		s.fd = fd
		if finish_connect(s, info.ai_addr, info.ai_addrlen, deadline) do return true
		close_fd(&s.fd)
	}
	return false
}

@(private = "file")
connect_unix :: proc(s: ^Socket, deadline: time.Tick) -> bool {
	address: posix.sockaddr_un
	if len(s.host_or_path) >= len(address.sun_path) do return false
	address.sun_family = .UNIX
	when ODIN_OS == .Darwin do address.sun_len = u8(size_of(address))
	for i in 0 ..< len(s.host_or_path) do address.sun_path[i] = c.char(s.host_or_path[i])
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return false
	s.fd = fd
	if finish_connect(s, cast(^posix.sockaddr)&address, size_of(address), deadline) do return true
	close_fd(&s.fd)
	return false
}

@(private = "file")
finish_connect :: proc(s: ^Socket, address: ^posix.sockaddr, length: posix.socklen_t, deadline: time.Tick) -> bool {
	set_flags(s.fd)
	when ODIN_OS == .Darwin do posix.fcntl(s.fd, posix.FCNTL_Cmd(F_SETNOSIGPIPE), c.int(1))
	if posix.connect(s.fd, address, length) == .OK do return true
	if posix.errno() != .EINPROGRESS && posix.errno() != .EINTR do return false
	for {
		remaining := time.tick_diff(time.tick_now(), deadline)
		if now := state_of(s); now.stop || now.finishing || remaining <= 0 do return false
		_, ready, failed := wait(s, {.OUT}, remaining)
		if failed do return false
		if !ready do continue
		error: c.int
		size := posix.socklen_t(size_of(error))
		return posix.getsockopt(s.fd, posix.SOL_SOCKET, .ERROR, &error, &size) == .OK && error == 0
	}
}

@(private = "file")
transfer :: proc(s: ^Socket) {
	READ_CHUNK :: 64 * 1024
	chunk := make([]u8, READ_CHUNK, runtime.heap_allocator())
	defer delete(chunk, runtime.heap_allocator())
	for {
		now := state_of(s)
		if now.stop {
			send_output(s) // the last request, if there is room for it
			return
		}
		events := posix.Poll_Event{.IN}
		if now.has_output && !now.finishing do events += {.OUT}
		got, ready, failed := wait(s, events, PROCESS_FLUSH_DELAY if now.finishing else -1)
		if failed do return
		if !ready {
			if now.finishing do return // its output has dried up
			continue
		}
		if .OUT in got && !send_output(s) do return
		if got - {.OUT} != {} {
			n := posix.read(s.fd, raw_data(chunk), len(chunk))
			if n > 0 do s.options.on_input(s.options.data, chunk[:n])
			else if n == 0 || posix.errno() != .EINTR && posix.errno() != .EAGAIN do return
		}
	}
}

// False when the other side has closed the connection.
@(private = "file")
send_output :: proc(s: ^Socket) -> bool {
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	for s.output_start < len(s.output) {
		pending := s.output[s.output_start:]
		n := posix.write(s.fd, raw_data(pending), len(pending))
		if n < 0 && posix.errno() == .EINTR do continue
		if n < 0 && posix.errno() == .EAGAIN do return true
		if n <= 0 do return false
		s.output_start += n
	}
	clear(&s.output)
	s.output_start = 0
	return true
}
