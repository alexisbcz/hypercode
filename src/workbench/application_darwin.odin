// The macOS side of application_files.odin.
package workbench

import "core:c"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "hc:pty"

foreign import libsystem "system:System"

@(private = "file")
foreign libsystem {
	flock :: proc "c" (fd: posix.FD, operation: c.int) -> c.int ---
}

@(private = "file")
LOCK_EXCLUSIVE_NOW :: 2 | 4

@(private)
os_home_directory :: proc(allocator := context.allocator) -> string {return pty.home_directory(allocator)}

@(private)
os_user_data_directory :: proc(home: string, allocator := context.allocator) -> string {
	return strings.concatenate({home, "/Library/Application Support/", APPLICATION_NAME}, allocator)
}

// What `env -0` says in the user's login shell, between two markers. Blocks for up to ten seconds; for a job.
@(private)
os_shell_environment :: proc(allocator := context.allocator) -> (text: string, ok: bool) {
	shell := pty.default_shell(context.temp_allocator)
	script :: "printf '%s' '" + MARKER + "'; /usr/bin/env -0; printf '%s' '" + MARKER + "'"
	name := shell[strings.last_index_byte(shell, '/') + 1:]
	// The C shells take "login" only without other options
	flags := "-ic" if name == "csh" || name == "tcsh" else "-ilc"
	r, w, pipe_error := os.pipe()
	if pipe_error != nil do return
	defer os.close(r)
	process, start_error := os.process_start({command = {shell, flags, script}, stdout = w})
	os.close(w)
	if start_error != nil do return
	defer {
		_ = os.process_kill(process)
		_, _ = os.process_wait(process)
	}

	out := make([dynamic]u8, allocator)
	deadline := time.tick_now()
	buffer: [16 * 1024]u8
	fd := posix.FD(os.fd(r))
	for {
		left := 10 * time.Second - time.tick_since(deadline)
		if left <= 0 do break
		wait := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&wait, 1, c.int(time.duration_milliseconds(left)) + 1) <= 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		n := posix.read(fd, &buffer[0], len(buffer))
		if n <= 0 do break
		append(&out, ..buffer[:n])
		// Something that the shell left in the background may hold the pipe open
		if strings.count(string(out[:]), MARKER) >= 2 {
			ok = true
			break
		}
	}
	return string(out[:]), ok
}

// ---------------------------------------------------------------------------------------------------------------------
// One instance: the first one holds a lock, which ends with the process whatever happens, and listens at a socket.

@(private = "file")
Instance :: struct {
	lock:    posix.FD,
	socket:  posix.FD,
	path:    cstring,
	receive: proc(message: string),
	stopped: bool, // atomic
}

@(private = "file")
instance: ^Instance

@(private = "file")
MAX_MESSAGE :: 1 << 20

@(private = "file")
socket_address :: proc(path: string) -> (address: posix.sockaddr_un, ok: bool) {
	address.sun_family = .UNIX
	if len(path) >= len(address.sun_path) do return
	for i in 0 ..< len(path) do address.sun_path[i] = c.char(path[i])
	address.sun_len = c.uchar(size_of(address))
	return address, true
}

@(private)
os_instance_claim :: proc(folder, message: string, receive: proc(message: string)) -> bool {
	lock_path := strings.clone_to_cstring(joined(folder, "/main.lock"), context.temp_allocator)
	lock := posix.open(lock_path, {.CREAT, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
	socket_path := joined(folder, "/main.sock")
	address, fits := socket_address(socket_path)
	if lock < 0 || !fits do return true // go on without this comfort
	if flock(lock, LOCK_EXCLUSIVE_NOW) != 0 {
		posix.close(lock)
		// The first one may just be starting
		for _ in 0 ..< 50 {
			if send_message(&address, message) do return false
			time.sleep(100 * time.Millisecond)
		}
		// It does not answer. Two instances would overwrite each other's state, so this one gives up
		return false
	}

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return true
	posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
	path_c := strings.clone_to_cstring(socket_path, sh_heap())
	posix.unlink(path_c)
	if posix.bind(fd, (^posix.sockaddr)(&address), size_of(address)) != .OK || posix.listen(fd, 8) != .OK {
		posix.close(fd)
		delete(path_c, sh_heap())
		return true
	}
	posix.chmod(path_c, {.IRUSR, .IWUSR})
	instance = sh_new(Instance)
	instance^ = {lock = lock, socket = fd, path = path_c, receive = receive}
	// Ends with the process: accept() cannot be interrupted in a portable way
	_ = thread.create_and_start_with_poly_data(instance, listen_for_others, self_cleanup = true)
	return true
}

// Gives the message to the Hypercode that runs. False when there is none.
@(private)
os_instance_hand_over :: proc(folder, message: string) -> bool {
	lock := posix.open(strings.clone_to_cstring(joined(folder, "/main.lock"), context.temp_allocator), {.RDWR, .CLOEXEC})
	if lock < 0 do return false
	defer posix.close(lock)
	if flock(lock, LOCK_EXCLUSIVE_NOW) == 0 do return false
	address := socket_address(joined(folder, "/main.sock")) or_return
	for _ in 0 ..< 50 { // it may just be starting
		if send_message(&address, message) do return true
		time.sleep(100 * time.Millisecond)
	}
	return false
}

@(private = "file")
send_message :: proc(address: ^posix.sockaddr_un, message: string) -> bool {
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return false
	defer posix.close(fd)
	if posix.connect(fd, (^posix.sockaddr)(address), size_of(address^)) != .OK do return false
	sent := 0
	for sent < len(message) {
		rest := message[sent:]
		n := posix.write(fd, raw_data(rest), len(rest))
		if n <= 0 do return false
		sent += int(n)
	}
	posix.shutdown(fd, .WR)
	// The answer says that the message has arrived
	wait := posix.pollfd{fd = fd, events = {.IN}}
	if posix.poll(&wait, 1, 5000) <= 0 do return false
	answer: [1]u8
	return posix.read(fd, &answer[0], 1) == 1
}

@(private = "file")
listen_for_others :: proc(i: ^Instance) {
	for !sync.atomic_load(&i.stopped) {
		fd := posix.accept(i.socket, nil, nil)
		if fd < 0 {
			if sync.atomic_load(&i.stopped) do return
			time.sleep(100 * time.Millisecond)
			continue
		}
		defer posix.close(fd)
		posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
		text := make([dynamic]u8, sh_heap())
		defer delete(text)
		buffer: [4096]u8
		complete := false
		for len(text) < MAX_MESSAGE {
			wait := posix.pollfd{fd = fd, events = {.IN}}
			if posix.poll(&wait, 1, 5000) <= 0 do break
			n := posix.read(fd, &buffer[0], len(buffer))
			if n < 0 do break
			if n == 0 {
				complete = true
				break
			}
			append(&text, ..buffer[:n])
		}
		if !complete || sync.atomic_load(&i.stopped) do continue
		i.receive(string(text[:]))
		answer := [1]u8{'1'}
		// The other side may be gone: a dead socket must not end this process with a signal
		posix.send(fd, &answer[0], 1, {.NOSIGNAL})
	}
}

@(private)
os_instance_release :: proc() {
	if instance == nil do return
	sync.atomic_store(&instance.stopped, true)
	posix.unlink(instance.path)
	posix.close(instance.socket)
	posix.close(instance.lock)
	// The thread may still look at the struct: it goes with the process
	instance = nil
}
