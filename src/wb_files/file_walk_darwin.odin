// Written for Hypercode. What the file walker needs from macOS. All procedures can run on any thread.
package wb_files

import "base:runtime"
import "core:c"
import "core:strings"
import cf "core:sys/darwin/CoreFoundation"
import "core:sys/posix"

foreign import walk_Core_Foundation "system:CoreFoundation.framework"

@(private = "file")
@(default_calling_convention = "c")
foreign walk_Core_Foundation {
	@(link_name = "CFStringCreateWithBytes")
	string_create :: proc(allocator: rawptr, bytes: [^]u8, count: c.long, encoding: u32, external: b8) -> rawptr ---
	@(link_name = "CFStringCreateMutableCopy")
	string_mutable_copy :: proc(allocator: rawptr, max_length: c.long, s: rawptr) -> rawptr ---
	@(link_name = "CFStringNormalize")
	string_normalize :: proc(s: rawptr, form: c.long) ---
	@(link_name = "CFStringGetLength")
	string_length :: proc(s: rawptr) -> c.long ---
	@(link_name = "CFRelease")
	object_release :: proc(o: rawptr) ---
}

@(private = "file") UTF8 :: 0x08000100

Disk_Kind :: enum u8 {
	Unknown,
	File,
	Directory,
	Symbolic_Link,
	Other, // sockets, devices, pipes
}

@(private)
Disk_Child :: struct {
	name: string, // NFC, as the file service gives it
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
		append(&out, Disk_Child{name_to_nfc(name, allocator), kind})
	}
	return out[:], posix.errno() == .NONE
}

// A copy in the allocator.
@(private = "file")
name_to_nfc :: proc(name: string, allocator: runtime.Allocator) -> string {
	ascii := true
	for b in transmute([]u8)name do ascii &&= b < 0x80
	if ascii do return strings.clone(name, allocator)
	s := string_create(nil, raw_data(name), c.long(len(name)), UTF8, false)
	if s == nil do return strings.clone(name, allocator)
	defer object_release(s)
	m := string_mutable_copy(nil, 0, s)
	defer object_release(m)
	string_normalize(m, 2) // form C
	size := cf.StringGetMaximumSizeForEncoding(cf.Index(string_length(m)), UTF8) + 1
	buffer := make([]u8, size, allocator)
	if !cf.StringGetCString(cf.String(m), raw_data(buffer), size, UTF8) do return strings.clone(name, allocator)
	return string(cstring(raw_data(buffer)))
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
	buffer: [1024]u8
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
