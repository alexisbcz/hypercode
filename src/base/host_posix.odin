#+build darwin, linux
// Written for Hypercode: the few facts about the computer that shared code asks for. The counterpart is host_windows.odin.
package base

import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"

Local_Time :: struct {
	year, month, day:     int, // month from 1
	hour, minute, second: int,
	weekday:              int, // 0 = Sunday
	offset:               int, // seconds east of UTC, with the summer time
}

local_time :: proc(unix_seconds: i64) -> Local_Time {
	seconds := posix.time_t(unix_seconds)
	tm: posix.tm
	posix.localtime_r(&seconds, &tm)
	return {int(tm.tm_year) + 1900, int(tm.tm_mon) + 1, int(tm.tm_mday), int(tm.tm_hour), int(tm.tm_min), int(tm.tm_sec), int(tm.tm_wday), int(tm.tm_gmtoff)}
}

// The IANA name, like "Europe/Paris".
time_zone_name :: proc(allocator := context.temp_allocator) -> string {
	if name, ok := os.lookup_env("TZ", context.temp_allocator); ok && name != "" do return strings.clone(strings.trim_prefix(name, ":"), allocator)
	buffer: [1024]c.char
	n := posix.readlink("/etc/localtime", raw_data(buffer[:]), len(buffer))
	if n > 0 {
		path := string((cast([^]u8)raw_data(buffer[:]))[:n])
		if i := strings.index(path, "zoneinfo/"); i >= 0 do return strings.clone(path[i + len("zoneinfo/"):], allocator)
	}
	return strings.clone("UTC", allocator)
}

// Where a path really leads, without links; false when nothing is there.
real_path :: proc(path: string, allocator := context.temp_allocator) -> (real: string, ok: bool) {
	buffer: [posix.PATH_MAX]u8
	found := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator), raw_data(buffer[:]))
	if found == nil do return
	return strings.clone(string(found), allocator), true
}
