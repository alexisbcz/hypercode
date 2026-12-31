// Written for Hypercode. What several packages need for files on Linux and `core:sys/posix` does not have.
package base

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

foreign import libc_file "system:c"

@(private = "file", default_calling_convention = "c")
foreign libc_file {
	renameat2 :: proc(from_folder: posix.FD, from: cstring, to_folder: posix.FD, to: cstring, flags: c.uint) -> c.int ---
	flistxattr :: proc(fd: posix.FD, names: [^]u8, size: c.size_t) -> c.ssize_t ---
	fgetxattr :: proc(fd: posix.FD, name: cstring, value: rawptr, size: c.size_t) -> c.ssize_t ---
	fsetxattr :: proc(fd: posix.FD, name: cstring, value: rawptr, size: c.size_t, flags: c.int) -> c.int ---
	fremovexattr :: proc(fd: posix.FD, name: cstring) -> c.int ---
	copy_file_range :: proc(from: posix.FD, from_offset: ^i64, to: posix.FD, to_offset: ^i64, size: c.size_t, flags: c.uint) -> c.ssize_t ---
	@(link_name = "ioctl")
	file_ioctl :: proc(fd: posix.FD, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

// core:sys/posix (dev-2026-09) has the O_NOFOLLOW of x86 for every processor. On ARM that bit means something else and links are followed.
when ODIN_ARCH == .arm64 || ODIN_ARCH == .arm32 {
	FILE_NO_FOLLOW :: 0o100_000
} else {
	FILE_NO_FOLLOW :: 0o400_000
}
file_no_follow :: #force_inline proc "contextless" () -> posix.O_Flags {return transmute(posix.O_Flags)c.int(FILE_NO_FOLLOW)}

File_Rename_Kind :: enum c.uint {
	Exclusive = 1, // fails with EEXIST instead of replacing something
	Exchange  = 2, // both exist and change places, in one step
}

// EINVAL: the volume cannot do that.
file_rename :: proc(from, to: cstring, kind: File_Rename_Kind) -> posix.Errno {
	return .NONE if renameat2(posix.AT_FDCWD, from, posix.AT_FDCWD, to, c.uint(kind)) == 0 else posix.errno()
}

// ok is false when the volume does not keep it.
file_birth_time :: proc(path: cstring) -> (time: posix.timespec, ok: bool) {
	info: linux.Statx
	if linux.statx(linux.AT_FDCWD, path, {}, {.BTIME}, &info) != .NONE || .BTIME not_in info.mask do return
	return {posix.time_t(info.btime.sec), c.long(info.btime.nsec)}, true
}

// Extended attributes, which include the access control list. false = something would get lost. Attributes that depend on the content or
// that every write removes are left out.
file_copy_attributes :: proc(from, to: posix.FD) -> bool {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)
	ignored :: proc(name: string) -> bool {
		switch name {
		case "", "security.capability", "security.ima", "security.evm": return true
		}
		return false
	}
	list :: proc(fd: posix.FD, allocator: runtime.Allocator) -> (names: []string, ok: bool) {
		size := flistxattr(fd, nil, 0)
		if size < 0 do return nil, posix.errno() == .EOPNOTSUPP
		if size == 0 do return nil, true
		buffer := make([]u8, size + 1024, allocator)
		size = flistxattr(fd, raw_data(buffer), len(buffer))
		if size < 0 do return nil, false
		return strings.split(string(buffer[:size]), "\x00", allocator), true
	}
	value :: proc(fd: posix.FD, name: cstring, allocator: runtime.Allocator) -> (bytes: []u8, ok: bool) {
		size := fgetxattr(fd, name, nil, 0)
		if size < 0 do return
		bytes = make([]u8, size + 256, allocator)
		size = fgetxattr(fd, name, raw_data(bytes), len(bytes))
		if size < 0 do return nil, false
		return bytes[:size], true
	}
	wanted, wanted_ok := list(from, scratch)
	present, present_ok := list(to, scratch)
	if !wanted_ok || !present_ok do return false
	// A new file may have inherited an access control list from its folder
	extra: for name in present {
		if ignored(name) || strings.has_prefix(name, "security.") do continue
		for other in wanted do if other == name do continue extra
		if fremovexattr(to, strings.clone_to_cstring(name, scratch)) != 0 do return false
	}
	for name in wanted {
		if ignored(name) do continue
		name_c := strings.clone_to_cstring(name, scratch)
		bytes, ok := value(from, name_c, scratch)
		if !ok do return false
		if now, has := value(to, name_c, scratch); has && string(now) == string(bytes) do continue
		if fsetxattr(to, name_c, raw_data(bytes), len(bytes), 0) != 0 do return false
	}
	return true
}

// Copies from the start of one regular file to the start of another, empty one. Shares the blocks where the volume can.
file_copy_content :: proc(from, to: posix.FD) -> posix.Errno {
	FICLONE :: 0x40049409
	if file_ioctl(to, FICLONE, c.int(from)) == 0 do return .NONE
	copied := false
	for {
		n := copy_file_range(from, nil, to, nil, 1 << 30, 0)
		if n > 0 {
			copied = true
			continue
		}
		// Files of /proc say that they are empty
		if n == 0 && copied do return .NONE
		if n == 0 do break
		errno := posix.errno()
		if errno == .EINTR do continue
		if copied do return errno
		break // not between these two volumes
	}
	buffer := make([]u8, 256 * 1024, runtime.heap_allocator())
	defer delete(buffer, runtime.heap_allocator())
	for {
		n := posix.read(from, raw_data(buffer), len(buffer))
		if n == 0 do return .NONE
		if n < 0 {
			if posix.errno() == .EINTR do continue
			return posix.errno()
		}
		rest := buffer[:n]
		for len(rest) > 0 {
			written := posix.write(to, raw_data(rest), len(rest))
			if written < 0 {
				if posix.errno() == .EINTR do continue
				return posix.errno()
			}
			rest = rest[written:]
		}
	}
}
