#+build darwin, linux
// Written for Hypercode. What the file walker needs from macOS and Linux. All procedures can run on any thread.
package wb_files

import "base:runtime"
import "core:strings"
import "core:sys/posix"

Disk_Kind :: enum u8 {
	Unknown,
	File,
	Directory,
	Symbolic_Link,
	Other, // sockets, devices, pipes
}

@(private)
Disk_Child :: struct {
	name: string, // as the file service gives it: on macOS in NFC
	kind: Disk_Kind,
}

// The entries of a folder in the order of the disk. false: it cannot be read.
@(private)
disk_read_directory :: proc(path: string, allocator: runtime.Allocator) -> (children: []Disk_Child, ok: bool) {
	dir := posix.opendir(strings.clone_to_cstring(path, allocator))
	if dir == nil do return
	defer posix.closedir(dir)
	out := make([dynamic]Disk_Child, 0, 64, allocator)
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil do break
		name := string(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." do continue
		kind := Disk_Kind.Other
		#partial switch entry.d_type {
		case .UNKNOWN: kind = .Unknown
		case .REG: kind = .File
		case .DIR: kind = .Directory
		case .LNK: kind = .Symbolic_Link
		}
		append(&out, Disk_Child{name_for_editor(name, allocator), kind})
	}
	return out[:], posix.errno() == .NONE
}

// `follow`: that of the target of a link. .Unknown: there is nothing.
@(private)
disk_kind_of :: proc(path: string, follow: bool) -> Disk_Kind {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	st: posix.stat_t
	name := strings.clone_to_cstring(path, context.temp_allocator)
	if (posix.stat(name, &st) if follow else posix.lstat(name, &st)) != .OK do return .Unknown
	switch {
	case posix.S_ISREG(st.st_mode): return .File
	case posix.S_ISDIR(st.st_mode): return .Directory
	case posix.S_ISLNK(st.st_mode): return .Symbolic_Link
	}
	return .Other
}

// "" when it does not exist.
@(private)
disk_real_path :: proc(path: string, allocator: runtime.Allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	buffer: [posix.PATH_MAX]u8
	resolved := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator), raw_data(buffer[:]))
	return strings.clone(string(resolved), allocator) if resolved != nil else ""
}

// -1 when there is none.
@(private)
disk_file_size :: proc(path: string) -> int {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return -1
	return int(st.st_size)
}
