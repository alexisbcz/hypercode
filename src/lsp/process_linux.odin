// Written for Hypercode; takes the place of the transports in monaco-editor/monaco-lsp-client (MIT), which has no processes
// Linux side of process_posix.odin.
package lsp

import "core:sys/posix"
import "hc:base"

// Linux has no such flag for a pipe: the I/O thread, which alone writes to it, blocks the signal.
@(private)
prevent_broken_pipe_signal :: proc(fd: posix.FD) {}

// `stdio`: what becomes stdin, stdout and stderr; the child gets no other descriptor. `directory` may be nil.
// A process group of its own, so that the helpers a server starts can be ended with it.
@(private)
spawn_child :: proc(pid: ^posix.pid_t, command: cstring, stdio: [3]posix.FD, directory: cstring, argv, envp: [^]cstring) -> posix.Errno {
	return base.spawn_process(pid, command, stdio, directory, argv, envp, .Process_Group)
}
