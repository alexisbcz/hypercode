// Ported from vscode/src/vs/platform/terminal/node/terminalProcess.ts (MIT)
// macOS side of the pseudo-terminal: posix_openpt, fork and exec, poll-driven I/O, libproc for process names.
package pty

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import "core:sys/darwin"
import "core:sys/posix"
import "core:thread"
import "core:time"

foreign import libsystem "system:System"

@(default_calling_convention = "c")
foreign libsystem {
	ptsname_r :: proc(fd: posix.FD, buffer: [^]u8, length: c.size_t) -> c.int ---
	@(link_name = "ioctl")
	libc_ioctl :: proc(fd: posix.FD, request: c.ulong, #c_vararg args: ..any) -> c.int ---
	proc_name :: proc(pid: c.int, buffer: rawptr, size: u32) -> c.int ---
}

@(private = "file")
TIOCSWINSZ :: 0x80087467
@(private = "file")
TIOCSCTTY :: 0x20007461
@(private = "file")
IUTF8 :: 0x00004000

@(private = "file")
Winsize :: struct {
	ws_row, ws_col, ws_xpixel, ws_ypixel: u16,
}

@(private = "file")
Fd_Info :: struct {
	fd:   i32,
	type: u32,
}

@(private = "file")
READ_CHUNK :: 64 * 1024
// Output may still be in the device when the exit is seen; this much silence ends it (terminalProcess.ts DataFlushTimeout).
@(private = "file")
DATA_FLUSH_MS :: 250
@(private = "file")
KILL_DELAY :: 5 * time.Second

@(private)
Os_State :: struct {
	master: posix.FD,
	wake:   [2]posix.FD, // self-pipe that interrupts poll()
	pid:    posix.pid_t,
}

@(private = "file")
close_fd :: proc "contextless" (fd: ^posix.FD) {
	if fd^ > 0 do posix.close(fd^)
	fd^ = 0
}

@(private = "file")
set_flags :: proc "contextless" (fd: posix.FD, nonblocking: bool) {
	posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
	if nonblocking {
		flags := posix.fcntl(fd, .GETFL)
		posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK))
	}
}

@(private)
os_destroy :: proc(p: ^Pty) {
	close_fd(&p.master)
	close_fd(&p.wake[0])
	close_fd(&p.wake[1])
}

@(private)
os_wake :: proc(p: ^Pty) {
	byte := [1]u8{0}
	posix.write(p.wake[1], &byte[0], 1) // a full pipe already means "awake"
}

// Which step failed in the child, sent to the parent through a close-on-exec pipe.
@(private = "file")
Child_Error :: struct {
	step:  enum i32 {
		None,
		Session,
		Directory,
		Exec,
	},
	errno: i32,
}

// Everything the child needs, prepared before fork: afterwards only async-signal-safe calls are allowed.
@(private = "file")
Child :: struct {
	slave:      posix.FD,
	error_pipe: posix.FD,
	path:       cstring,
	argv, envp: [^]cstring,
	cwd:        cstring,
	fds:        [^]Fd_Info,
	fds_size:   i32,
}

@(private)
os_spawn :: proc(p: ^Pty, options: Options) -> Error {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	home := os_home_directory(scratch)
	cwd := options.cwd if options.cwd != "" else home
	cwd_c := strings.clone_to_cstring(cwd, scratch)
	info: posix.stat_t
	if posix.stat(cwd_c, &info) != .OK || !posix.S_ISDIR(info.st_mode) do return .Working_Directory

	inherited := make([dynamic]string, scratch)
	for i := 0; posix.environ[i] != nil; i += 1 do append(&inherited, string(posix.environ[i]))
	environment := build_environment(inherited[:], options, cwd, scratch)

	shell := options.shell if options.shell != "" else os_default_shell(scratch)
	path, found := find_executable(shell, environment, cwd, scratch)
	if !found do return .Shell_Not_Found

	argv := make([]cstring, len(options.args) + 2, scratch)
	name := shell[strings.last_index_byte(shell, '/') + 1:]
	argv[0] = strings.clone_to_cstring(strings.concatenate({"-" if options.login else "", name}, scratch), scratch)
	for arg, i in options.args do argv[i + 1] = strings.clone_to_cstring(arg, scratch)
	envp := make([]cstring, len(environment) + 1, scratch)
	for entry, i in environment do envp[i] = strings.clone_to_cstring(entry, scratch)

	// The terminal device.
	master := posix.posix_openpt({.RDWR, .NOCTTY})
	if master < 0 do return .No_Device
	p.master = master
	set_flags(master, true)
	slave_name: [256]u8
	if posix.grantpt(master) != .OK || posix.unlockpt(master) != .OK do return .No_Device
	if ptsname_r(master, &slave_name[0], len(slave_name)) != 0 do return .No_Device
	slave := posix.open(cstring(&slave_name[0]), {.RDWR, .NOCTTY, .CLOEXEC})
	if slave < 0 do return .No_Device
	defer posix.close(slave)

	attributes: posix.termios
	if posix.tcgetattr(slave, &attributes) == .OK {
		// The line editor of the kernel must erase whole UTF-8 characters.
		attributes.c_iflag += transmute(posix.CInput_Flags)posix.tcflag_t(IUTF8)
		posix.tcsetattr(slave, .TCSANOW, &attributes)
	}
	os_resize(p, p.size)

	if posix.pipe(&p.wake) != .OK do return .No_Device
	set_flags(p.wake[0], true)
	set_flags(p.wake[1], true)
	error_pipe: [2]posix.FD
	if posix.pipe(&error_pipe) != .OK do return .No_Device
	defer close_fd(&error_pipe[0])
	defer close_fd(&error_pipe[1])
	set_flags(error_pipe[0], false)
	set_flags(error_pipe[1], false)

	open_fds := make([]Fd_Info, 4096, scratch)
	child := Child {
		slave      = slave,
		error_pipe = error_pipe[1],
		path       = strings.clone_to_cstring(path, scratch),
		argv       = raw_data(argv),
		envp       = raw_data(envp),
		cwd        = cwd_c,
		fds        = raw_data(open_fds),
		fds_size   = i32(len(open_fds) * size_of(Fd_Info)),
	}

	// Signals stay blocked across fork, so that no handler of the editor can run in the child.
	all_signals, previous: posix.sigset_t
	posix.sigfillset(&all_signals)
	posix.pthread_sigmask(.SETMASK, &all_signals, &previous)
	pid := posix.fork()
	if pid == 0 do child_main(&child)
	posix.pthread_sigmask(.SETMASK, &previous, nil)
	if pid < 0 do return .Fork_Failed
	p.pid = pid

	close_fd(&error_pipe[1])
	failure: Child_Error
	for {
		n := posix.read(error_pipe[0], cast([^]u8)&failure, size_of(failure))
		if n < 0 && posix.errno() == .EINTR do continue
		if n != size_of(failure) do failure = {}
		break
	}
	if failure.step != .None {
		reap(pid)
		p.pid = 0
		#partial switch failure.step {
		case .Directory:
			return .Working_Directory
		case .Exec:
			return .Shell_Not_Found if posix.Errno(failure.errno) == .ENOENT else .Exec_Failed
		}
		return .No_Device
	}

	// The threads get the default context: the consumer's may hold allocators that belong to its thread.
	retain(p)
	if thread.create_and_start_with_data(p, wait_thread, self_cleanup = true, name = "pty wait") == nil {
		release(p)
		posix.kill(-pid, .SIGKILL)
		reap(pid)
		return .Thread_Failed
	}
	retain(p)
	if thread.create_and_start_with_data(p, io_thread, self_cleanup = true, name = "pty io") == nil {
		// The wait thread reaps the process and drops its own reference.
		release(p)
		posix.kill(-pid, .SIGKILL)
		return .Thread_Failed
	}
	return .None
}

@(private = "file")
reap :: proc(pid: posix.pid_t) -> (status: c.int) {
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	return
}

// Runs in the forked child and never returns. No allocation, no locks, no Odin runtime.
@(private = "file")
child_main :: proc "contextless" (child: ^Child) -> ! {
	fail :: proc "contextless" (child: ^Child, step: type_of(Child_Error{}.step)) -> ! {
		report := Child_Error{step, i32(posix.errno())}
		posix.write(child.error_pipe, cast([^]u8)&report, size_of(report))
		posix._exit(127)
	}

	// Handlers do not survive exec, but ignored signals do.
	default_action: posix.sigaction_t
	default_action.sa_handler = auto_cast posix.SIG_DFL
	for sig in c.int(1) ..< 32 do posix.sigaction(posix.Signal(sig), &default_action, nil)

	// A new session, with the pseudo-terminal as its controlling terminal.
	if posix.setsid() < 0 do fail(child, .Session)
	if libc_ioctl(child.slave, TIOCSCTTY, c.int(0)) < 0 do fail(child, .Session)
	for target in posix.FD(0) ..< 3 do if posix.dup2(child.slave, target) < 0 do fail(child, .Session)

	// Close everything the editor had open without close-on-exec. Descriptors that do not fit in the list are found by the
	// next round, because the first ones are closed by then.
	for {
		size := darwin.proc_pidinfo(posix.getpid(), .LISTFDS, 0, child.fds, child.fds_size)
		closed := 0
		for i in 0 ..< int(size) / size_of(Fd_Info) {
			fd := posix.FD(child.fds[i].fd)
			if fd > 2 && fd != child.error_pipe {
				posix.close(fd)
				closed += 1
			}
		}
		if closed == 0 || size < child.fds_size do break
	}

	if posix.chdir(child.cwd) != .OK do fail(child, .Directory)
	none: posix.sigset_t
	posix.sigemptyset(&none)
	posix.sigprocmask(.SETMASK, &none, nil)
	posix.execve(child.path, child.argv, child.envp)
	fail(child, .Exec)
}

@(private = "file")
find_executable :: proc(name: string, environment: []string, cwd: string, allocator: runtime.Allocator) -> (path: string, ok: bool) {
	is_executable :: proc(path: string, allocator: runtime.Allocator) -> bool {
		path_c := strings.clone_to_cstring(path, allocator)
		info: posix.stat_t
		return posix.stat(path_c, &info) == .OK && posix.S_ISREG(info.st_mode) && posix.access(path_c, {.X_OK}) == .OK
	}
	if name == "" do return
	if strings.index_byte(name, '/') >= 0 {
		path = name if name[0] == '/' else strings.concatenate({cwd, "/", name}, allocator)
		return path, is_executable(path, allocator)
	}
	search := "/usr/bin:/bin:/usr/sbin:/sbin"
	for entry in environment do if strings.has_prefix(entry, "PATH=") do search = entry[len("PATH="):]
	for directory in strings.split_iterator(&search, ":") {
		path = strings.concatenate({directory if directory != "" else cwd, "/", name}, allocator)
		if is_executable(path, allocator) do return path, true
	}
	return "", false
}

// ---------------------------------------------------------------------------------------------------------------------
// Threads

@(private = "file")
wait_thread :: proc(data: rawptr) {
	p := cast(^Pty)data
	defer release(p)
	// Wait without reaping: the pid stays reserved until `exited` is set, so nobody can signal a recycled one.
	info: posix.siginfo_t
	for posix.waitid(.P_PID, posix.id_t(p.pid), &info, {.EXITED, .NOWAIT}) < 0 && posix.errno() == .EINTR {}
	sync.mutex_lock(&p.mutex)
	status := reap(p.pid)
	if posix.WIFSIGNALED(status) {
		sig := int(posix.WTERMSIG(status))
		p.status = {128 + sig, sig}
	} else {
		p.status = {int(posix.WEXITSTATUS(status)), 0}
	}
	p.exited = true
	if p.output_closed do notify_locked(p)
	sync.mutex_unlock(&p.mutex)
	os_wake(p)
}

@(private = "file")
io_thread :: proc(data: rawptr) {
	p := cast(^Pty)data
	defer release(p)
	chunk := make([]u8, READ_CHUNK, runtime.heap_allocator())
	defer delete(chunk, runtime.heap_allocator())

	for {
		sync.mutex_lock(&p.mutex)
		closing, exited, paused := p.closing, p.exited, p.paused
		wants_write := p.input_start < len(p.input) && !exited
		sync.mutex_unlock(&p.mutex)
		if closing do break

		fds := [2]posix.pollfd{{fd = p.wake[0], events = {.IN}}, {fd = p.master}}
		if !paused do fds[1].events += {.IN}
		if wants_write do fds[1].events += {.OUT}
		// A paused device must not be polled at all: a hang-up would be reported again and again.
		count := posix.nfds_t(2 if fds[1].events != {} else 1)
		ready := posix.poll(&fds[0], count, DATA_FLUSH_MS if exited && !paused else -1)
		if ready < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN do continue
			break
		}
		if ready == 0 do break // the process is gone and its output has dried up

		if fds[0].revents != {} {
			drain: [256]u8
			for posix.read(p.wake[0], &drain[0], len(drain)) > 0 {}
		}
		if .OUT in fds[1].revents do send_input(p)
		if !paused && fds[1].revents & {.IN, .HUP, .ERR} != {} {
			n := posix.read(p.master, raw_data(chunk), len(chunk))
			if n > 0 {
				sync.mutex_lock(&p.mutex)
				append(&p.output, ..chunk[:n])
				if len(p.output) - p.output_start >= HIGH_WATER do p.paused = true
				notify_locked(p)
				sync.mutex_unlock(&p.mutex)
			} else if n == 0 {
				break // every process closed the terminal
			} else if posix.errno() != .EINTR && posix.errno() != .EAGAIN {
				break
			}
		}
	}

	sync.mutex_lock(&p.mutex)
	p.output_closed = true
	clear(&p.input)
	p.input_start = 0
	if p.exited do notify_locked(p)
	closing := p.closing
	sync.mutex_unlock(&p.mutex)
	if closing do kill_leftovers(p)
}

@(private = "file")
send_input :: proc(p: ^Pty) {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	for p.input_start < len(p.input) {
		pending := p.input[p.input_start:]
		n := posix.write(p.master, raw_data(pending), len(pending))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return // full; poll reports when there is room
		p.input_start += n
	}
	clear(&p.input)
	p.input_start = 0
}

// After `destroy`: gives the shell time to handle the hang-up (write its history), then kills it.
@(private = "file")
kill_leftovers :: proc(p: ^Pty) {
	deadline := time.tick_add(time.tick_now(), KILL_DELAY)
	for {
		sync.mutex_lock(&p.mutex)
		exited := p.exited
		late := time.tick_diff(time.tick_now(), deadline) <= 0
		if !exited && late do os_signal(p, .Kill)
		sync.mutex_unlock(&p.mutex)
		if exited || late do return

		// Keep emptying the device, otherwise a shell that prints on exit would block. The exit wakes us up.
		fds := [2]posix.pollfd{{fd = p.wake[0], events = {.IN}}, {fd = p.master, events = {.IN}}}
		remaining := c.int(time.duration_milliseconds(time.tick_diff(time.tick_now(), deadline))) + 1
		posix.poll(&fds[0], 2, max(remaining, 1))
		drain: [4096]u8
		for posix.read(p.wake[0], &drain[0], len(drain)) > 0 {}
		if fds[1].revents != {} && posix.read(p.master, &drain[0], len(drain)) <= 0 do time.sleep(20 * time.Millisecond)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Control. The callers hold `mutex`.

@(private)
os_resize :: proc(p: ^Pty, size: Size) -> bool {
	ws := Winsize{size.rows, size.cols, size.width_px, size.height_px}
	return libc_ioctl(p.master, TIOCSWINSZ, &ws) == 0
}

@(private)
os_signal :: proc(p: ^Pty, sig: Signal) -> bool {
	if p.pid <= 0 do return false
	native: posix.Signal
	switch sig {
	case .Hangup:    native = .SIGHUP
	case .Interrupt: native = .SIGINT
	case .Quit:      native = .SIGQUIT
	case .Terminate: native = .SIGTERM
	case .Kill:      native = .SIGKILL
	case .Continue:  native = .SIGCONT
	case .User_1:    native = .SIGUSR1
	case .User_2:    native = .SIGUSR2
	}
	foreground := posix.tcgetpgrp(p.master)
	if foreground > 0 && foreground != p.pid do posix.kill(-foreground, native)
	ok := posix.kill(-p.pid, native) == .OK
	// A stopped job only sees the signal once it continues.
	if sig == .Hangup || sig == .Terminate {
		if foreground > 0 && foreground != p.pid do posix.kill(-foreground, .SIGCONT)
		posix.kill(-p.pid, .SIGCONT)
	}
	return ok
}

@(private)
os_shell_pid :: proc(p: ^Pty) -> int {
	return int(p.pid)
}

@(private)
os_foreground_pid :: proc(p: ^Pty) -> int {
	return max(0, int(posix.tcgetpgrp(p.master)))
}

// ---------------------------------------------------------------------------------------------------------------------
// Process and user information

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

// The account database: GUI apps may have no SHELL or HOME, or an outdated one.
@(private = "file")
account_field :: proc(shell: bool, allocator: runtime.Allocator) -> string {
	entry: posix.passwd
	result: ^posix.passwd
	buffer: [4096]u8
	if posix.getpwuid_r(posix.getuid(), &entry, &buffer[0], len(buffer), &result) == nil && result != nil {
		value := entry.pw_shell if shell else entry.pw_dir
		if value != nil && len(value) > 0 do return strings.clone(string(value), allocator)
	}
	return ""
}

@(private = "file")
environment_variable :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	return string(value) if value != nil else ""
}

@(private)
os_default_shell :: proc(allocator: runtime.Allocator) -> string {
	if shell := account_field(true, allocator); shell != "" do return shell
	if shell := environment_variable("SHELL"); shell != "" do return strings.clone(shell, allocator)
	return strings.clone("/bin/zsh", allocator)
}

@(private)
os_home_directory :: proc(allocator: runtime.Allocator) -> string {
	if home := environment_variable("HOME"); home != "" do return strings.clone(home, allocator)
	if home := account_field(false, allocator); home != "" do return home
	return strings.clone("/", allocator)
}
