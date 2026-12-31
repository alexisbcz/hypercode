// Written for Hypercode; takes the place of vscode/src/vs/base/parts/ipc/node/ipc.net.ts (MIT)
// A Unix domain socket in a folder that only this user can enter, and the thread that serves it. The first connection from the
// expected process is taken; then the file is removed, so nobody else can connect.
package ext_host

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

@(private)
Os_Socket :: struct {
	listener:  posix.FD, // 0 = none
	socket:    posix.FD,
	wake:      [2]posix.FD,
	directory: string,
}

@(private = "file")
F_SETNOSIGPIPE :: 73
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

@(private = "file")
close_fd :: proc(fd: ^posix.FD) {
	if fd^ > 0 do posix.close(fd^)
	fd^ = 0
}

@(private = "file")
prepare :: proc(fd: posix.FD) {
	posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
	posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | c.int(posix.O_NONBLOCK))
}

@(private = "file")
remove_files :: proc(s: ^Connection) {
	if s.directory == "" do return
	os.remove(s.path)
	os.remove(s.directory)
	delete(s.directory, heap())
	s.directory = ""
}

@(private)
os_socket_listen :: proc(s: ^Connection) -> bool {
	parents := [2]string{strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), "/tmp"}
	for parent in parents {
		if parent == "" do continue
		template := strings.clone_to_cstring(fmt.tprintf("%s/hypercode-XXXXXX", parent), context.temp_allocator)
		// A socket path holds 104 bytes with the final zero
		if len(template) + len("/s") > 103 do continue
		if posix.mkdtemp(([^]byte)(template)) == nil do continue // mode 0700
		s.directory = strings.clone(string(template), heap())
		s.path = strings.concatenate({s.directory, "/s"}, heap())
		break
	}
	if s.directory == "" do return false
	if posix.pipe(&s.wake) != .OK do return false
	prepare(s.wake[0])
	prepare(s.wake[1])

	s.listener = posix.socket(.UNIX, .STREAM)
	if s.listener < 0 {
		s.listener = 0
		return false
	}
	prepare(s.listener)
	address: posix.sockaddr_un
	address.sun_len = c.uchar(size_of(address))
	address.sun_family = .UNIX
	for i in 0 ..< len(s.path) do address.sun_path[i] = c.char(s.path[i])
	return posix.bind(s.listener, (^posix.sockaddr)(&address), size_of(address)) == .OK && posix.listen(s.listener, 1) == .OK
}

@(private)
os_socket_start :: proc(s: ^Connection) -> bool {
	return thread.create_and_start_with_data(s, io_thread, self_cleanup = true, name = "extension host io") != nil
}

@(private)
os_socket_wake :: proc(s: ^Connection) {
	byte := [1]u8{0}
	posix.write(s.wake[1], &byte[0], 1)
}

@(private)
os_socket_destroy :: proc(s: ^Connection) {
	close_fd(&s.listener)
	close_fd(&s.socket)
	close_fd(&s.wake[0])
	close_fd(&s.wake[1])
	remove_files(s)
}

@(private = "file")
accept_host :: proc(s: ^Connection) {
	fd := posix.accept(s.listener, nil, nil)
	if fd <= 0 do return
	pid: posix.pid_t
	size := posix.socklen_t(size_of(pid))
	if raw_getsockopt(c.int(fd), SOL_LOCAL, LOCAL_PEERPID, &pid, &size) != 0 || int(pid) != s.expected_pid {
		posix.close(fd)
		return
	}
	prepare(fd)
	posix.fcntl(fd, posix.FCNTL_Cmd(F_SETNOSIGPIPE), c.int(1))
	s.socket = fd
	close_fd(&s.listener)
	remove_files(s)
}

// False = the connection is gone.
@(private = "file")
send_output :: proc(s: ^Connection) -> bool {
	sync.mutex_guard(&s.mutex)
	for s.output_start < len(s.output) {
		pending := s.output[s.output_start:]
		n := posix.write(s.socket, raw_data(pending), len(pending))
		if n < 0 && posix.errno() == .EINTR do continue
		if n < 0 && posix.errno() == .EAGAIN do return true
		if n <= 0 do return false
		s.output_start += n
	}
	if cap(s.output) > 4 * 1024 * 1024 {
		delete(s.output)
		s.output = make([dynamic]u8, heap())
	} else {
		clear(&s.output)
	}
	s.output_start = 0
	return true
}

@(private = "file")
io_thread :: proc(data: rawptr) {
	s := (^Connection)(data)
	defer connection_release(s)
	chunk := make([]u8, 256 * 1024, heap())
	defer delete(chunk, heap())
	quit_at: time.Tick
	quitting := false
	for {
		wait := connection_acknowledge(s) if s.socket != 0 else -1
		sync.mutex_lock(&s.mutex)
		has_output := s.output_start < len(s.output) && !s.paused
		quit := s.quit
		sync.mutex_unlock(&s.mutex)
		if quit {
			if s.socket == 0 || !has_output do break
			// The last words may take a second; a host in an endless loop does not read them
			if !quitting do quitting, quit_at = true, time.tick_add(time.tick_now(), time.Second)
			if time.tick_diff(time.tick_now(), quit_at) <= 0 do break
			wait = 50
		}
		fds := [3]posix.pollfd {
			{fd = s.wake[0], events = {.IN}},
			{fd = s.listener if s.listener != 0 else -1, events = {.IN}},
			{fd = s.socket if s.socket != 0 else -1, events = {.IN, .OUT} if has_output else {.IN}},
		}
		if posix.poll(&fds[0], len(fds), c.int(wait)) < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN do continue
			break
		}
		if fds[0].revents != {} {
			drain: [256]u8
			for posix.read(s.wake[0], &drain[0], len(drain)) > 0 {}
		}
		if fds[1].revents != {} do accept_host(s)
		if fds[2].revents != {} {
			if .OUT in fds[2].revents && !send_output(s) do break
			if fds[2].revents & {.IN, .HUP, .ERR} != {} {
				n := posix.read(s.socket, raw_data(chunk), len(chunk))
				if n > 0 {
					if !connection_accept_bytes(s, chunk[:n]) do break
				} else if n == 0 || posix.errno() != .EINTR && posix.errno() != .EAGAIN {
					break
				}
			}
		}
	}
	connection_closed(s)
}
