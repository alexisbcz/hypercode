#+build darwin, linux
// Written for Hypercode.
package base

import "core:c"
import "core:sys/posix"

// Whether a status of waitpid is that of a process that a signal has ended. core:sys/posix (dev-2026-09) also says so for the exit code 0
// on Linux.
process_ended_by_signal :: proc "contextless" (status: c.int) -> bool {
	when ODIN_OS == .Linux {
		signal := status & 0x7F
		return signal != 0 && signal != 0x7F
	} else {
		return posix.WIFSIGNALED(status)
	}
}
