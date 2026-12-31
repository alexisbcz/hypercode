// Written for Hypercode; behaviour follows vscode/extensions/git/src/git.ts (MIT)
// Linux side of git_process_posix.odin.
package wb_scm

import "core:sys/posix"
import "hc:base"

// Linux has no such flag for a pipe: process_run blocks the signal for its thread.
@(private)
prevent_broken_pipe_signal :: proc(fd: posix.FD) {}

// `stdio`: what becomes stdin, stdout and stderr; the child gets no other descriptor. `directory` may be nil.
@(private)
spawn_child :: proc(pid: ^posix.pid_t, command: cstring, stdio: [3]posix.FD, directory: cstring, argv, envp: [^]cstring) -> posix.Errno {
	return base.spawn_process(pid, command, stdio, directory, argv, envp, .Session)
}
