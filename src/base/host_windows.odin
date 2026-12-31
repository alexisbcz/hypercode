// Written for Hypercode: the few facts about the computer that shared code asks for. The counterpart is host_posix.odin.
package base

import "core:strings"
import win "core:sys/windows"

Local_Time :: struct {
	year, month, day:     int, // month from 1
	hour, minute, second: int,
	weekday:              int, // 0 = Sunday
	offset:               int, // seconds east of UTC, with the summer time
}

#assert(size_of(win.SYSTEMTIME) == 16)

local_time :: proc(unix_seconds: i64) -> Local_Time {
	EPOCH :: 116444736000000000
	ticks := u64(unix_seconds * 10_000_000 + EPOCH)
	utc_file := win.FILETIME{dwLowDateTime = u32(ticks), dwHighDateTime = u32(ticks >> 32)}
	utc, local: win.SYSTEMTIME
	win.FileTimeToSystemTime(&utc_file, &utc)
	if !win.SystemTimeToTzSpecificLocalTime(nil, &utc, &local) do local = utc
	local_file: win.FILETIME
	win.SystemTimeToFileTime(&local, &local_file)
	local_ticks := i64(u64(local_file.dwHighDateTime) << 32 | u64(local_file.dwLowDateTime))
	return {int(local.year), int(local.month), int(local.day), int(local.hour), int(local.minute), int(local.second), int(local.day_of_week), int((local_ticks - i64(ticks)) / 10_000_000)}
}

// The IANA name, like "Europe/Paris". Windows has names of its own; the ICU that comes with it since Windows 10 1903 translates. "UTC" without.
time_zone_name :: proc(allocator := context.temp_allocator) -> string {
	if name := win_environment("TZ"); name != "" do return strings.clone(strings.trim_prefix(name, ":"), allocator)
	if library := win.LoadLibraryExW(win.L("icu.dll"), nil, {.LOAD_LIBRARY_SEARCH_SYSTEM32}); library != nil {
		defer win.FreeLibrary(library)
		get := cast(proc "c" (result: [^]u16, capacity: i32, status: ^i32) -> i32)win.GetProcAddress(library, "ucal_getDefaultTimeZone")
		if get != nil {
			buffer: [128]u16
			status: i32
			n := get(raw_data(buffer[:]), len(buffer), &status)
			if status <= 0 && n > 0 && int(n) <= len(buffer) {
				name, _ := win.utf16_to_utf8(buffer[:n], allocator)
				return name
			}
		}
	}
	return strings.clone("UTC", allocator)
}

// Where a path really leads, without links; false when nothing is there.
real_path :: proc(path: string, allocator := context.temp_allocator) -> (real: string, ok: bool) {
	error: Win_Error
	real, error = win_real_path(path, allocator)
	return real, error == 0
}
