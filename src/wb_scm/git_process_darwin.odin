// Written for Hypercode; behaviour follows vscode/extensions/git/src/git.ts (MIT)
// Runs one git process and waits for it, on the thread of a flow (see flow.odin). The process gets a session of its own: git, ssh
// and hooks cannot talk to a terminal, and everything they start can be ended together.
package wb_scm

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import "core:sys/posix"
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
	posix_spawnattr_setsigdefault :: proc(attributes: ^Spawn_Attributes, signals: ^posix.sigset_t) -> c.int ---
	posix_spawnattr_setsigmask :: proc(attributes: ^Spawn_Attributes, signals: ^posix.sigset_t) -> c.int ---
}

@(private = "file")
SPAWN_SETSIGDEF :: 0x0004
@(private = "file")
SPAWN_SETSIGMASK :: 0x0008
@(private = "file")
SPAWN_SETSID :: 0x0400
@(private = "file")
SPAWN_CLOEXEC_DEFAULT :: 0x4000 // the child only gets the descriptors named in the file actions
@(private = "file")
F_SETNOSIGPIPE :: 73 // writing to a process that has ended must give an error, not a signal that ends the editor

// How long a cancelled process may take to clean up its lock files.
@(private = "file")
KILL_DELAY :: 3 * time.Second
// Helpers such as the master of a shared ssh connection keep the pipes open after git has ended.
@(private = "file")
DRAIN_DELAY :: 200 * time.Millisecond

// Lets other threads end the process.
@(private)
Process_Control :: struct {
	mutex:     sync.Mutex,
	pid:       posix.pid_t, // 0 = not running
	cancelled: bool,
	kill_at:   time.Tick,
}

@(private)
Process_Options :: struct {
	executable:  string, // absolute
	arguments:   []string,
	environment: []string,
	directory:   string,
	stdin:       []u8,
	max_output:  int, // the process ends when it writes more
	data:        rawptr,
	on_stderr:   proc(data: rawptr, bytes: []u8), // on this thread
	askpass:     ^Askpass, // or nil
}

@(private)
Process_Failure :: enum u8 {
	None,
	Not_Found,
	No_Directory,
	Cannot_Start,
	Too_Much_Output,
	Cancelled,
}

@(private)
Process_Result :: struct {
	stdout, stderr: []u8,
	exit_code:      int, // 128 + n for a signal
	failure:        Process_Failure,
}

@(private)
process_cancel :: proc(p: ^Process_Control) {
	sync.mutex_guard(&p.mutex)
	if p.cancelled do return
	p.cancelled = true
	p.kill_at = time.tick_add(time.tick_now(), KILL_DELAY)
	if p.pid > 0 do posix.kill(-p.pid, .SIGTERM)
}

@(private)
process_is_cancelled :: proc(p: ^Process_Control) -> bool {
	sync.mutex_guard(&p.mutex)
	return p.cancelled
}

@(private = "file")
close_fd :: proc(fd: ^posix.FD) {
	if fd^ > 0 do posix.close(fd^)
	fd^ = 0
}

// Pointers in the result come from `allocator`.
@(private)
process_run :: proc(control: ^Process_Control, options: Process_Options, allocator: runtime.Allocator) -> (result: Process_Result) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)
	heap := runtime.heap_allocator()

	set_flags :: proc(fd: posix.FD, nonblocking: bool) {
		posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
		if nonblocking do posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | c.int(posix.O_NONBLOCK))
	}

	child, ours: [3]posix.FD // stdin, stdout, stderr
	defer for i in 0 ..< 3 {
		close_fd(&child[i])
		close_fd(&ours[i])
	}
	for i in 0 ..< 3 {
		ends: [2]posix.FD // read, write
		if posix.pipe(&ends) != .OK {
			result.failure = .Cannot_Start
			return
		}
		child[i], ours[i] = ends[0 if i == 0 else 1], ends[1 if i == 0 else 0]
		set_flags(child[i], false)
		set_flags(ours[i], true)
	}
	posix.fcntl(ours[0], posix.FCNTL_Cmd(F_SETNOSIGPIPE), c.int(1))

	actions: Spawn_Actions
	posix_spawn_file_actions_init(&actions)
	defer posix_spawn_file_actions_destroy(&actions)
	for fd, i in child do posix_spawn_file_actions_adddup2(&actions, fd, posix.FD(i))
	if options.directory != "" {
		directory := strings.clone_to_cstring(options.directory, scratch)
		info: posix.stat_t
		if posix.stat(directory, &info) != .OK || !posix.S_ISDIR(info.st_mode) || posix.access(directory, {.X_OK}) != .OK {
			result.failure = .No_Directory
			return
		}
		posix_spawn_file_actions_addchdir_np(&actions, directory)
	}

	attributes: Spawn_Attributes
	posix_spawnattr_init(&attributes)
	defer posix_spawnattr_destroy(&attributes)
	all, none: posix.sigset_t
	posix.sigfillset(&all)
	posix.sigemptyset(&none)
	posix_spawnattr_setsigdefault(&attributes, &all)
	posix_spawnattr_setsigmask(&attributes, &none)
	posix_spawnattr_setflags(&attributes, SPAWN_SETSID | SPAWN_SETSIGDEF | SPAWN_SETSIGMASK | SPAWN_CLOEXEC_DEFAULT)

	command := strings.clone_to_cstring(options.executable, scratch)
	argv := make([]cstring, len(options.arguments) + 2, scratch)
	argv[0] = command
	for argument, i in options.arguments do argv[i + 1] = strings.clone_to_cstring(argument, scratch)
	envp := make([]cstring, len(options.environment) + 1, scratch)
	for entry, i in options.environment do envp[i] = strings.clone_to_cstring(entry, scratch)

	pid: posix.pid_t
	{
		sync.mutex_guard(&control.mutex)
		if control.cancelled {
			result.failure = .Cancelled
			return
		}
		errno := posix.posix_spawn(&pid, command, &actions, &attributes, raw_data(argv), raw_data(envp))
		if errno != nil {
			result.failure = .Not_Found if errno == .ENOENT else .Cannot_Start
			return
		}
		control.pid = pid
	}
	for &fd in child do close_fd(&fd)

	stdout := make([dynamic]u8, heap)
	defer delete(stdout)
	stderr := make([dynamic]u8, heap)
	defer delete(stderr)
	chunk := make([]u8, 64 * 1024, scratch)
	input := options.stdin
	if len(input) == 0 do close_fd(&ours[0])
	max_output := options.max_output if options.max_output > 0 else 512 * 1024 * 1024

	exited := false
	status: c.int
	drain_until: time.Tick
	pause := time.Millisecond

	// Returns the bytes of one read; closes the descriptor at the end of the stream.
	read_some :: proc(fd: ^posix.FD, chunk: []u8) -> []u8 {
		n := posix.read(fd^, raw_data(chunk), len(chunk))
		if n > 0 do return chunk[:n]
		if n == 0 || posix.errno() != .EINTR && posix.errno() != .EAGAIN do close_fd(fd)
		return nil
	}

	for {
		if !exited {
			// Under the mutex, so that nobody signals the id of a process that has been reaped.
			sync.mutex_guard(&control.mutex)
			if posix.waitpid(pid, &status, {.NOHANG}) != 0 {
				exited = true
				control.pid = 0
				drain_until = time.tick_add(time.tick_now(), DRAIN_DELAY)
			} else if control.cancelled && time.tick_diff(time.tick_now(), control.kill_at) <= 0 {
				posix.kill(-pid, .SIGKILL)
			}
		}
		open := ours[1] != 0 || ours[2] != 0
		if exited && (!open || time.tick_diff(time.tick_now(), drain_until) <= 0) do break
		if !open {
			// It has closed its output and is about to end
			time.sleep(pause)
			pause = min(pause * 2, 20 * time.Millisecond)
			if options.askpass != nil do askpass_poll(options.askpass, control)
			continue
		}

		fds := [4]posix.pollfd {
			{fd = ours[1] if ours[1] != 0 else -1, events = {.IN}},
			{fd = ours[2] if ours[2] != 0 else -1, events = {.IN}},
			{fd = ours[0] if ours[0] != 0 else -1, events = {.OUT}},
			{fd = options.askpass.questions if options.askpass != nil else -1, events = {.IN}},
		}
		if posix.poll(&fds[0], len(fds), 20 if exited else 50) <= 0 do continue
		if fds[0].revents != {} {
			append(&stdout, ..read_some(&ours[1], chunk))
			if len(stdout) > max_output && result.failure == .None {
				result.failure = .Too_Much_Output
				sync.mutex_guard(&control.mutex)
				if control.pid > 0 do posix.kill(-control.pid, .SIGTERM)
				close_fd(&ours[1])
			}
		}
		if fds[1].revents != {} {
			bytes := read_some(&ours[2], chunk)
			if len(stderr) < 4 * 1024 * 1024 do append(&stderr, ..bytes)
			if len(bytes) > 0 && options.on_stderr != nil do options.on_stderr(options.data, bytes)
		}
		if fds[2].revents != {} {
			n := posix.write(ours[0], raw_data(input), len(input))
			if n > 0 do input = input[n:]
			if len(input) == 0 || n < 0 && posix.errno() != .EINTR && posix.errno() != .EAGAIN do close_fd(&ours[0])
		}
		if fds[3].revents != {} do askpass_poll(options.askpass, control)
	}

	result.exit_code = 128 + int(posix.WTERMSIG(status)) if posix.WIFSIGNALED(status) else int(posix.WEXITSTATUS(status))
	result.stdout = make([]u8, len(stdout), allocator)
	copy(result.stdout, stdout[:])
	result.stderr = make([]u8, len(stderr), allocator)
	copy(result.stderr, stderr[:])
	if process_is_cancelled(control) do result.failure = .Cancelled
	return
}

@(private)
path_is_executable :: proc(path: string) -> bool {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	path_c := strings.clone_to_cstring(path, runtime.arena_allocator(&arena))
	info: posix.stat_t
	return posix.stat(path_c, &info) == .OK && posix.S_ISREG(info.st_mode) && posix.access(path_c, {.X_OK}) == .OK
}
