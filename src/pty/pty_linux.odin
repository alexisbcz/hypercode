// Written for Hypercode; process names follow node-pty/src/unix/pty.cc (MIT). Linux side of pty_posix.odin: close_range and /proc.
package pty

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sys/posix"

@(private) TIOCSWINSZ :: 0x5414
@(private) TIOCSCTTY :: 0x540E
@(private) SIGNAL_COUNT :: 65
@(private) FALLBACK_SHELL :: "/bin/sh"

// In the forked child. Closes everything the editor had open without close-on-exec, except for `error_pipe`.
@(private)
child_close_descriptors :: proc "contextless" (child: ^Child) {
	SYS_close_range :: uintptr(436) // Linux 5.9, the same number on all architectures
	close_range :: proc "contextless" (first, last: u32) -> bool {
		if first > last do return true
		return intrinsics.syscall(SYS_close_range, uintptr(first), uintptr(last), 0) == 0
	}
	kept := u32(child.error_pipe)
	if close_range(3, kept - 1) && close_range(kept + 1, max(u32)) do return
	limit: posix.rlimit
	last := 65536
	if posix.getrlimit(.NOFILE, &limit) == .OK do last = clamp(int(limit.rlim_cur), 256, 1 << 20)
	for fd in 3 ..< last do if posix.FD(fd) != child.error_pipe do posix.close(posix.FD(fd))
}

// The name that the program was started with, as upstream shows it: of a script that is its interpreter. The first argument may be
// hidden or missing (kernel threads); then the name of the kernel, at most 15 bytes.
@(private)
os_process_name :: proc(pid: int, allocator: runtime.Allocator) -> string {
	buffer: [4096]u8
	name := string(read_process_file(pid, "cmdline", buffer[:]))
	if end := strings.index_byte(name, 0); end >= 0 do name = name[:end]
	name = name[strings.last_index_byte(name, '/') + 1:]
	name = strings.trim_prefix(name, "-") // of a login shell
	if name == "" do name = strings.trim_right(string(read_process_file(pid, "comm", buffer[:])), "\n")
	return strings.clone(name, allocator)
}

@(private = "file")
read_process_file :: proc(pid: int, file: string, buffer: []u8) -> []u8 {
	path: [64]u8
	fmt.bprintf(path[:len(path) - 1], "/proc/%d/%s", pid, file)
	fd := posix.open(cstring(&path[0]), {.CLOEXEC})
	if fd < 0 do return nil
	defer posix.close(fd)
	n := posix.read(fd, raw_data(buffer), len(buffer))
	return buffer[:max(n, 0)]
}

@(private)
os_process_directory :: proc(pid: int, allocator: runtime.Allocator) -> string {
	path: [64]u8
	fmt.bprintf(path[:len(path) - 1], "/proc/%d/cwd", pid)
	buffer: [posix.PATH_MAX]u8
	n := posix.readlink(cstring(&path[0]), raw_data(buffer[:]), len(buffer))
	if n <= 0 || n == len(buffer) do return ""
	return strings.clone(strings.trim_suffix(string(buffer[:n]), " (deleted)"), allocator)
}
