#+build darwin, linux
// Written for Hypercode.
package wb_search

import "core:strings"
import "core:sys/posix"

@(private)
Read_Status :: enum u8 {
	Ok,
	Failed,
	Skipped, // not a regular file
	Too_Large,
}

// Reads a regular file into `buffer`, whose old contents are lost. Never blocks on pipes and devices.
@(private)
read_file :: proc(path: string, buffer: ^[dynamic]u8, max_size: i64) -> (status: Read_Status, modified: i64) {
	clear(buffer)
	name := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(name, {.NONBLOCK, .CLOEXEC, .NOCTTY})
	if fd < 0 do return .Failed, 0
	defer posix.close(fd)
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK do return .Failed, 0
	if !posix.S_ISREG(info.st_mode) do return .Skipped, 0
	if i64(info.st_size) > max_size do return .Too_Large, 0
	// It may grow or shrink meanwhile
	want := int(info.st_size) + 1
	for {
		have := len(buffer)
		if want - have <= 0 do want = have + max(4096, have / 2)
		if i64(have) > max_size do return .Too_Large, 0
		resize(buffer, want)
		n := posix.read(fd, raw_data(buffer[have:]), uint(want - have))
		if n < 0 {
			resize(buffer, have)
			if posix.errno() == .EINTR do continue
			return .Failed, 0
		}
		resize(buffer, have + int(n))
		if n == 0 do return .Ok, i64(info.st_mtim.tv_sec) * 1e9 + i64(info.st_mtim.tv_nsec)
	}
}

// Without symbolic links; "" when it does not exist.
@(private)
real_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	buffer: [posix.PATH_MAX]u8
	resolved := posix.realpath(name, raw_data(buffer[:]))
	return strings.clone(string(resolved), allocator) if resolved != nil else ""
}
