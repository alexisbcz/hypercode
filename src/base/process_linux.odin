// Written for Hypercode. What several packages need to run programs on Linux.
package base

import "core:c"
import "core:sys/posix"

foreign import libc_process "system:c"

@(private = "file")
Spawn_Actions :: struct #align (16) {
	_: [256]u8, // 80 bytes in glibc
}
@(private = "file")
Spawn_Attributes :: struct #align (16) {
	_: [512]u8, // 336 bytes in glibc
}

@(private = "file", default_calling_convention = "c")
foreign libc_process {
	posix_spawn_file_actions_init :: proc(actions: ^Spawn_Actions) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(actions: ^Spawn_Actions) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(actions: ^Spawn_Actions, from, to: posix.FD) -> c.int ---
	posix_spawn_file_actions_addchdir_np :: proc(actions: ^Spawn_Actions, path: cstring) -> c.int --- // glibc 2.29
	posix_spawn_file_actions_addclosefrom_np :: proc(actions: ^Spawn_Actions, from: posix.FD) -> c.int --- // glibc 2.34
	posix_spawnattr_init :: proc(attributes: ^Spawn_Attributes) -> c.int ---
	posix_spawnattr_destroy :: proc(attributes: ^Spawn_Attributes) -> c.int ---
	posix_spawnattr_setflags :: proc(attributes: ^Spawn_Attributes, flags: c.short) -> c.int ---
	posix_spawnattr_setpgroup :: proc(attributes: ^Spawn_Attributes, group: posix.pid_t) -> c.int ---
	posix_spawnattr_setsigdefault :: proc(attributes: ^Spawn_Attributes, signals: ^posix.sigset_t) -> c.int ---
	posix_spawnattr_setsigmask :: proc(attributes: ^Spawn_Attributes, signals: ^posix.sigset_t) -> c.int ---
	sigtimedwait :: proc(signals: ^posix.sigset_t, info: rawptr, timeout: ^posix.timespec) -> c.int ---
}

@(private = "file") SPAWN_SETPGROUP :: 0x02
@(private = "file") SPAWN_SETSIGDEF :: 0x04
@(private = "file") SPAWN_SETSIGMASK :: 0x08
@(private = "file") SPAWN_SETSID :: 0x80

// What the process leads, so that everything it starts can be ended with it.
Spawn_Group :: enum u8 {
	Process_Group,
	Session, // also without a terminal
}

// Starts a program without a shell. `stdio` becomes its stdin, stdout and stderr; it gets no other descriptor, no blocked and no ignored
// signal. `directory` may be nil. Any thread. NONE = done.
spawn_process :: proc(
	pid: ^posix.pid_t,
	path: cstring,
	stdio: [3]posix.FD,
	directory: cstring,
	argv, envp: [^]cstring,
	group: Spawn_Group,
) -> posix.Errno {
	actions: Spawn_Actions
	if e := posix_spawn_file_actions_init(&actions); e != 0 do return posix.Errno(e)
	defer posix_spawn_file_actions_destroy(&actions)
	for fd, i in stdio {
		if e := posix_spawn_file_actions_adddup2(&actions, fd, posix.FD(i)); e != 0 do return posix.Errno(e)
	}
	if e := posix_spawn_file_actions_addclosefrom_np(&actions, 3); e != 0 do return posix.Errno(e)
	if directory != nil {
		if e := posix_spawn_file_actions_addchdir_np(&actions, directory); e != 0 do return posix.Errno(e)
	}

	attributes: Spawn_Attributes
	if e := posix_spawnattr_init(&attributes); e != 0 do return posix.Errno(e)
	defer posix_spawnattr_destroy(&attributes)
	all, none: posix.sigset_t
	posix.sigfillset(&all)
	posix.sigemptyset(&none)
	posix_spawnattr_setsigdefault(&attributes, &all)
	posix_spawnattr_setsigmask(&attributes, &none)
	flags := c.short(SPAWN_SETSIGDEF | SPAWN_SETSIGMASK)
	switch group {
	case .Process_Group:
		posix_spawnattr_setpgroup(&attributes, 0)
		flags |= SPAWN_SETPGROUP
	case .Session: flags |= SPAWN_SETSID
	}
	if e := posix_spawnattr_setflags(&attributes, flags); e != 0 do return posix.Errno(e)
	return posix.posix_spawn(pid, path, &actions, &attributes, argv, envp)
}

@(private = "file")
broken_pipe_set :: proc() -> (set: posix.sigset_t) {
	posix.sigemptyset(&set)
	posix.sigaddset(&set, .SIGPIPE)
	return
}

// Writing to a program or socket that is gone raises SIGPIPE in the thread that writes, which would end the editor. A blocked one stays
// with the thread, and the write fails with EPIPE. For threads that end by themselves.
thread_block_broken_pipe_signal :: proc() {
	set := broken_pipe_set()
	posix.pthread_sigmask(.BLOCK, &set, nil)
}

Broken_Pipe_State :: struct {
	mask:        posix.sigset_t,
	was_pending: bool,
}

// The same for a while, on a thread that goes on to do something else.
broken_pipe_signal_block :: proc() -> (state: Broken_Pipe_State) {
	pending: posix.sigset_t
	posix.sigpending(&pending)
	state.was_pending = posix.sigismember(&pending, .SIGPIPE) == 1
	set := broken_pipe_set()
	posix.pthread_sigmask(.BLOCK, &set, &state.mask)
	return
}

broken_pipe_signal_restore :: proc(state: Broken_Pipe_State) {
	state := state
	if !state.was_pending {
		set := broken_pipe_set()
		none: posix.timespec
		for sigtimedwait(&set, nil, &none) < 0 && posix.errno() == .EINTR {}
	}
	posix.pthread_sigmask(.SETMASK, &state.mask, nil)
}
