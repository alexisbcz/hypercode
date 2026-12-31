// Written for Hypercode. What the file walker needs from Windows. All procedures can run on any thread.
package wb_files

import "base:runtime"
import "core:strings"
import "hc:base"

Disk_Kind :: enum u8 {
	Unknown,
	File,
	Directory,
	Symbolic_Link, // also a junction
	Other, // devices, pipes
}

@(private)
Disk_Child :: struct {
	name: string, // as the file service gives it
	kind: Disk_Kind,
}

@(private = "file")
kind_of :: proc(st: base.Win_Stat) -> Disk_Kind {
	switch {
	case !st.is_disk: return .Other
	case base.win_is_link(st): return .Symbolic_Link
	case base.win_is_folder(st): return .Directory
	}
	return .File
}

// The entries of a folder in the order of the disk. false: it cannot be read.
@(private)
disk_read_directory :: proc(path: string, allocator: runtime.Allocator) -> (children: []Disk_Child, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator.data == context.temp_allocator.data)
	entries, error := base.win_read_folder(path, allocator = allocator)
	out := make([]Disk_Child, len(entries), allocator)
	for entry, i in entries do out[i] = {entry.name, kind_of({attributes = entry.attributes, reparse_tag = entry.reparse_tag, is_disk = true})}
	return out, error == 0
}

// Names stay as they are on the disk.
@(private)
name_for_editor :: proc(name: string, allocator: runtime.Allocator) -> string {return strings.clone(name, allocator)}

// `follow`: that of the target of a link. .Unknown: there is nothing.
@(private)
disk_kind_of :: proc(path: string, follow: bool) -> Disk_Kind {
	st, error := base.win_stat(path, follow)
	return kind_of(st) if error == 0 else .Unknown
}

// "" when it does not exist.
@(private)
disk_real_path :: proc(path: string, allocator: runtime.Allocator) -> string {
	real, error := base.win_real_path(path, allocator)
	return real if error == 0 else ""
}

// -1 when there is none.
@(private)
disk_file_size :: proc(path: string) -> int {
	st, error := base.win_stat(path, true)
	return int(st.size) if error == 0 else -1
}
