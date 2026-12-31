// Written for Hypercode.
package wb_search

import win "core:sys/windows"
import "hc:base"

@(private)
Read_Status :: enum u8 {
	Ok,
	Failed,
	Skipped, // not a regular file
	Too_Large,
}

// Reads a regular file into `buffer`, whose old contents are lost. Never blocks on pipes and devices. Files that are only in the cloud are
// skipped: a search must not download them.
@(private)
read_file :: proc(path: string, buffer: ^[dynamic]u8, max_size: i64) -> (status: Read_Status, modified: i64) {
	IDENTIFICATION_ONLY :: 0x00100000 | 0x00010000
	SEQUENTIAL :: 0x08000000
	OFFLINE_OR_RECALL :: 0x1000 | 0x00040000 | 0x00400000
	clear(buffer)
	handle := win.CreateFileW(base.win_path(path), win.GENERIC_READ, base.WIN_SHARE_ALL, nil, win.OPEN_EXISTING, base.WIN_OPEN_FOLDERS | IDENTIFICATION_ONLY | SEQUENTIAL, nil)
	if handle == win.INVALID_HANDLE_VALUE do return .Failed, 0
	defer win.CloseHandle(handle)
	info, error := base.win_stat_handle(handle)
	if error != 0 do return .Failed, 0
	if !info.is_disk || base.win_is_folder(info) || info.attributes & OFFLINE_OR_RECALL != 0 do return .Skipped, 0
	if info.size > max_size do return .Too_Large, 0
	// It may grow or shrink meanwhile
	want := int(info.size) + 1
	for {
		have := len(buffer)
		if want - have <= 0 do want = have + max(4096, have / 2)
		if i64(have) > max_size do return .Too_Large, 0
		resize(buffer, want)
		n: u32
		if !win.ReadFile(handle, raw_data(buffer[have:]), u32(min(want - have, 1 << 30)), &n, nil) {
			resize(buffer, have)
			return .Failed, 0
		}
		resize(buffer, have + int(n))
		if n == 0 do return .Ok, info.modified
	}
}

// Without symbolic links and junctions; "" when it does not exist.
@(private)
real_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	real, error := base.win_real_path(path, allocator)
	return real if error == 0 else ""
}
