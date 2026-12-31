// Written for Hypercode; takes the place of the transports in monaco-editor/monaco-lsp-client (MIT), which has no processes
// macOS side of process_posix.odin: posix_spawn.
package lsp

import "core:c"
import "core:sys/posix"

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
F_SETNOSIGPIPE :: 73 // writing to a dead server must give an error instead of a signal that ends the editor

@(private)
prevent_broken_pipe_signal :: proc(fd: posix.FD) {
	posix.fcntl(fd, posix.FCNTL_Cmd(F_SETNOSIGPIPE), c.int(1))
}

// `stdio`: what becomes stdin, stdout and stderr; the child gets no other descriptor. `directory` may be nil.
@(private)
spawn_child :: proc(pid: ^posix.pid_t, command: cstring, stdio: [3]posix.FD, directory: cstring, argv, envp: [^]cstring) -> posix.Errno {
	actions: Spawn_Actions
	posix_spawn_file_actions_init(&actions)
	defer posix_spawn_file_actions_destroy(&actions)
	for fd, i in stdio do posix_spawn_file_actions_adddup2(&actions, fd, posix.FD(i))
	if directory != nil do posix_spawn_file_actions_addchdir_np(&actions, directory)

	// A process group of its own, so that the helpers a server starts can be ended with it.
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

	return posix.posix_spawn(pid, command, &actions, &attributes, argv, envp)
}
