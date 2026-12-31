// Written for Hypercode; a copy of src/lsp/process_darwin.odin, because packages at this level only import `base`
// macOS side of process.odin: posix_spawn and poll.
package dap

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

foreign import libsystem "system:System"

@(private = "file")
Spawn_Actions :: distinct rawptr
@(private = "file")
Spawn_Attributes :: distinct rawptr

@(private = "file", default_calling_convention = "c")
foreign libsystem {
	posix_spawn_file_actions_init :: proc(actions: ^Spawn_Actions) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(actions: ^Spawn_Actions) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(actions: ^Spawn_Actions, from, to: posix.FD) -> c.int ---
	posix_spawn_file_actions_addchdir_np :: proc(actions: ^Spawn_Actions, path: cstring) -> c.int ---
	posix_spawnattr_init :: proc(attributes: ^Spawn_Attributes) -> c.int ---
	posix_spawnattr_destroy :: proc(attributes: ^Spawn_Attributes) -> c.int ---
	posix_spawnattr_setflags :: proc(attributes: ^Spawn_Attributes, flags: c.short) -> c.int ---
	posix_spawnattr_setpgroup :: proc(attributes: ^Spawn_Attributes, group: posix.pid_t) -> c.int ---
	posix_spawnattr_setsigdefault :: proc(attributes: ^Spawn_Attributes, signals: ^posix.sigset_t) -> c.int ---
	posix_spawnattr_setsigmask :: proc(attributes: ^Spawn_Attributes, signals: ^posix.sigset_t) -> c.int ---
}

@(private = "file")
SPAWN_SETPGROUP :: 0x0002
@(private = "file")
SPAWN_SETSIGDEF :: 0x0004
@(private = "file")
SPAWN_SETSIGMASK :: 0x0008
@(private = "file")
SPAWN_CLOEXEC_DEFAULT :: 0x4000 // the child only gets the descriptors named in the file actions
@(private = "file")
F_SETNOSIGPIPE :: 73 // writing to a dead adapter must give an error instead of a signal that ends the editor

@(private = "file")
READ_CHUNK :: 64 * 1024

@(private, rodata)
OS_EXECUTABLE_EXTENSIONS := [1]string{""}

@(private)
Os_Process :: struct {
	stdin, stdout, stderr: posix.FD, // the editor's ends; owned by the I/O thread once it runs. 0 = closed
	wake:                  [2]posix.FD, // self-pipe that interrupts poll()
	pid:                   posix.pid_t,
}

@(private = "file")
close_fd :: proc(fd: ^posix.FD) {
	if fd^ > 0 do posix.close(fd^)
	fd^ = 0
}

@(private)
os_process_destroy :: proc(p: ^Process) {
	close_fd(&p.stdin)
	close_fd(&p.stdout)
	close_fd(&p.stderr)
	close_fd(&p.wake[0])
	close_fd(&p.wake[1])
}

@(private)
os_process_wake :: proc(p: ^Process) {
	byte := [1]u8{0}
	posix.write(p.wake[1], &byte[0], 1) // a full pipe already means "awake"
}

@(private)
os_process_id :: proc(p: ^Process) -> int {
	return int(p.pid)
}

// The caller holds `mutex` and has checked `exited`.
@(private)
os_process_signal :: proc(p: ^Process, force: bool) {
	if p.pid > 0 do posix.kill(-p.pid, .SIGKILL if force else .SIGTERM)
}

@(private)
os_is_executable :: proc(path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	path_c := strings.clone_to_cstring(path, context.temp_allocator)
	info: posix.stat_t
	return posix.stat(path_c, &info) == .OK && posix.S_ISREG(info.st_mode) && posix.access(path_c, {.X_OK}) == .OK
}

@(private)
os_process_spawn :: proc(p: ^Process, options: Process_Options) -> Process_Error {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	set_flags :: proc(fd: posix.FD, nonblocking: bool) {
		posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
		if nonblocking do posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | c.int(posix.O_NONBLOCK))
	}

	child: [3]posix.FD // stdin, stdout, stderr of the child
	defer for &fd in child do close_fd(&fd)
	ours := [3]^posix.FD{&p.stdin, &p.stdout, &p.stderr}
	for i in 0 ..< 3 {
		ends: [2]posix.FD // read, write
		if posix.pipe(&ends) != .OK do return .No_Pipe
		child[i], ours[i]^ = ends[0 if i == 0 else 1], ends[1 if i == 0 else 0]
		set_flags(child[i], false)
		set_flags(ours[i]^, true)
	}
	posix.fcntl(p.stdin, posix.FCNTL_Cmd(F_SETNOSIGPIPE), c.int(1))
	if posix.pipe(&p.wake) != .OK do return .No_Pipe
	set_flags(p.wake[0], true)
	set_flags(p.wake[1], true)

	actions: Spawn_Actions
	posix_spawn_file_actions_init(&actions)
	defer posix_spawn_file_actions_destroy(&actions)
	for fd, i in child do posix_spawn_file_actions_adddup2(&actions, fd, posix.FD(i))
	if options.working_directory != "" {
		directory := strings.clone_to_cstring(options.working_directory, scratch)
		info: posix.stat_t
		if posix.stat(directory, &info) != .OK || !posix.S_ISDIR(info.st_mode) || posix.access(directory, {.X_OK}) != .OK {
			return .Working_Directory
		}
		posix_spawn_file_actions_addchdir_np(&actions, directory)
	}

	// A process group of its own, so that the helpers an adapter starts can be ended with it.
	attributes: Spawn_Attributes
	posix_spawnattr_init(&attributes)
	defer posix_spawnattr_destroy(&attributes)
	all, none: posix.sigset_t
	posix.sigfillset(&all)
	posix.sigemptyset(&none)
	posix_spawnattr_setsigdefault(&attributes, &all)
	posix_spawnattr_setsigmask(&attributes, &none)
	posix_spawnattr_setpgroup(&attributes, 0)
	posix_spawnattr_setflags(&attributes, SPAWN_SETPGROUP | SPAWN_SETSIGDEF | SPAWN_SETSIGMASK | SPAWN_CLOEXEC_DEFAULT)

	command := strings.clone_to_cstring(options.command, scratch)
	argv := make([]cstring, len(options.arguments) + 2, scratch)
	argv[0] = command
	for argument, i in options.arguments do argv[i + 1] = strings.clone_to_cstring(argument, scratch)
	envp := make([]cstring, len(options.environment) + 1, scratch)
	for entry, i in options.environment do envp[i] = strings.clone_to_cstring(entry, scratch)

	errno := posix.posix_spawn(&p.pid, command, &actions, &attributes, raw_data(argv), raw_data(envp))
	if errno != nil {
		p.pid = 0
		return .Not_Found if errno == .ENOENT else .Exec_Failed
	}

	// The threads get the default context: the owner's may hold allocators that belong to its thread.
	process_retain(p)
	if thread.create_and_start_with_data(p, wait_thread, self_cleanup = true, name = "dap wait") == nil {
		process_release(p)
		posix.kill(-p.pid, .SIGKILL)
		reap(p.pid)
		return .Thread_Failed
	}
	process_retain(p)
	if thread.create_and_start_with_data(p, io_thread, self_cleanup = true, name = "dap io") == nil {
		// The wait thread reaps the process and drops its own reference.
		process_release(p)
		posix.kill(-p.pid, .SIGKILL)
		return .Thread_Failed
	}
	return .None
}

@(private = "file")
reap :: proc(pid: posix.pid_t) -> (status: c.int) {
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	return
}

@(private = "file")
wait_thread :: proc(data: rawptr) {
	p := cast(^Process)data
	defer process_release(p)
	// Wait without reaping: the pid stays reserved until `exited` is set, so nobody can signal a recycled one.
	info: posix.siginfo_t
	for posix.waitid(.P_PID, posix.id_t(p.pid), &info, {.EXITED, .NOWAIT}) < 0 && posix.errno() == .EINTR {}
	sync.mutex_lock(&p.mutex)
	os_process_signal(p, force = false) // helpers that the adapter left behind
	status := reap(p.pid)
	if posix.WIFSIGNALED(status) {
		signal := int(posix.WTERMSIG(status))
		p.status = {128 + signal, signal}
	} else {
		p.status = {int(posix.WEXITSTATUS(status)), 0}
	}
	p.exited = true
	sync.mutex_unlock(&p.mutex)
	os_process_wake(p)
}

@(private = "file")
io_thread :: proc(data: rawptr) {
	p := cast(^Process)data
	defer process_release(p)
	chunk := make([]u8, READ_CHUNK, runtime.heap_allocator())
	defer delete(chunk, runtime.heap_allocator())

	// Returns false at the end of the stream.
	forward :: proc(p: ^Process, fd: ^posix.FD, chunk: []u8, call: proc(data: rawptr, bytes: []u8)) -> bool {
		n := posix.read(fd^, raw_data(chunk), len(chunk))
		if n > 0 {
			if call != nil do call(p.options.data, chunk[:n])
		} else if n == 0 || posix.errno() != .EINTR && posix.errno() != .EAGAIN {
			close_fd(fd)
			return false
		}
		return true
	}

	for {
		sync.mutex_lock(&p.mutex)
		exited, terminating, kill_at := p.exited, p.terminating, p.kill_at
		has_input := p.input_start < len(p.input)
		if p.stdin != 0 && (exited || p.close_input && !has_input) {
			close_fd(&p.stdin)
			p.input_closed = true
		}
		sync.mutex_unlock(&p.mutex)
		if exited && p.stdout == 0 && p.stderr == 0 do break

		timeout := c.int(-1)
		if exited {
			timeout = c.int(PROCESS_FLUSH_DELAY / time.Millisecond)
		} else if terminating {
			remaining := time.tick_diff(time.tick_now(), kill_at)
			if remaining <= 0 {
				sync.mutex_lock(&p.mutex)
				if !p.exited do os_process_signal(p, force = true)
				sync.mutex_unlock(&p.mutex)
			} else {
				timeout = c.int(remaining / time.Millisecond) + 1
			}
		}

		// poll() ignores negative descriptors.
		wants_write := has_input && p.stdin != 0
		fds := [4]posix.pollfd {
			{fd = p.wake[0], events = {.IN}},
			{fd = p.stdout if p.stdout != 0 else -1, events = {.IN}},
			{fd = p.stderr if p.stderr != 0 else -1, events = {.IN}},
			{fd = p.stdin if wants_write else -1, events = {.OUT}},
		}
		ready := posix.poll(&fds[0], len(fds), timeout)
		if ready < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN do continue
			break
		}
		if ready == 0 {
			if exited do break // its output has dried up
			continue
		}

		if fds[0].revents != {} {
			drain: [256]u8
			for posix.read(p.wake[0], &drain[0], len(drain)) > 0 {}
		}
		if fds[3].revents != {} do send_input(p)
		if fds[2].revents != {} do forward(p, &p.stderr, chunk, p.options.on_error_output)
		if fds[1].revents != {} && !forward(p, &p.stdout, chunk, p.options.on_output) && !p.options.keep_without_output {
			process_terminate(p) // an adapter that cannot answer any more is useless
		}
	}

	// poll() can only fail for lack of memory; do not leave the process alone then.
	process_terminate(p)
	for {
		sync.mutex_lock(&p.mutex)
		exited, status := p.exited, p.status
		if !exited && time.tick_diff(time.tick_now(), p.kill_at) <= 0 do os_process_signal(p, force = true)
		sync.mutex_unlock(&p.mutex)
		if exited {
			if p.options.on_exit != nil do p.options.on_exit(p.options.data, status)
			return
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private = "file")
send_input :: proc(p: ^Process) {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	for p.input_start < len(p.input) {
		pending := p.input[p.input_start:]
		n := posix.write(p.stdin, raw_data(pending), len(pending))
		if n < 0 && posix.errno() == .EINTR do continue
		if n < 0 && posix.errno() == .EAGAIN do return // full; poll reports when there is room
		if n <= 0 {
			// The adapter closed its end.
			close_fd(&p.stdin)
			p.input_closed = true
			break
		}
		p.input_start += n
	}
	clear(&p.input)
	p.input_start = 0
}
