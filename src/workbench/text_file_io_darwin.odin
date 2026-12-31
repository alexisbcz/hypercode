// Written for Hypercode. macOS side of text_file_io_posix.odin.
package workbench

import "core:c"
import "core:strings"
import "core:sys/posix"

foreign import workbench_System "system:System"

@(private = "file")
Attr_List :: struct {
	bitmap_count: u16,
	reserved:     u16,
	common:       u32,
	volume:       u32,
	directory:    u32,
	file:         u32,
	fork:         u32,
}

@(private = "file")
@(default_calling_convention = "c")
foreign workbench_System {
	@(link_name = "fcntl")
	fcntl_c :: proc(fd: posix.FD, command: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "fcopyfile")
	fcopyfile_c :: proc(from, to: posix.FD, state: rawptr, flags: u32) -> c.int ---
	@(link_name = "renamex_np")
	renamex_c :: proc(from, to: cstring, flags: c.uint) -> c.int ---
	@(link_name = "flistxattr")
	flistxattr_c :: proc(fd: posix.FD, names: [^]u8, size: c.size_t, options: c.int) -> c.ssize_t ---
	@(link_name = "fsetattrlist")
	fsetattrlist_c :: proc(fd: posix.FD, list: ^Attr_List, buffer: rawptr, size: c.size_t, options: u32) -> c.int ---
	@(link_name = "chflags")
	chflags_c :: proc(path: cstring, flags: u32) -> c.int ---
}

@(private = "file") F_FULLFSYNC :: 51
@(private = "file") COPYFILE_METADATA :: 1 << 0 | 1 << 1 | 1 << 2 // ACL, STAT, XATTR
@(private = "file") RENAME_SWAP :: 2
@(private = "file") RENAME_EXCL :: 4
@(private = "file") ATTR_CMN_CRTIME :: 0x200
@(private = "file") UF_IMMUTABLE :: 0x2
@(private = "file") SF_IMMUTABLE :: 0x20000

@(private)
sys_no_follow :: #force_inline proc "contextless" () -> posix.O_Flags {return {.NOFOLLOW}}

@(private)
sys_rename_with :: proc(from, to: cstring, kind: Sys_Rename_Kind) -> bool {
	return renamex_c(from, to, RENAME_SWAP if kind == .Exchange else RENAME_EXCL) == 0
}

// Locked in the Finder, or by the system.
@(private)
sys_is_immutable :: proc(st: ^posix.stat_t) -> bool {return st.st_flags & (UF_IMMUTABLE | SF_IMMUTABLE) != 0}

@(private)
sys_clear_immutable :: proc(path: string, st: ^posix.stat_t) {
	if st.st_flags & UF_IMMUTABLE != 0 do chflags_c(strings.clone_to_cstring(path, context.temp_allocator), st.st_flags &~ UF_IMMUTABLE)
}

// Down to the medium where the volume supports it.
@(private)
sys_flush :: proc(fd: posix.FD) -> posix.Errno {
	if fcntl_c(fd, F_FULLFSYNC) == 0 do return .NONE
	if posix.fsync(fd) == .OK do return .NONE
	errno := posix.errno()
	#partial switch errno {
	case .EINVAL, .ENOTSUP: return .NONE // this kind of volume cannot flush
	}
	return errno
}

// Every attribute of `from` is on `to`. The system adds com.apple.provenance as it likes.
@(private = "file")
has_all_attributes :: proc(from, to: posix.FD) -> bool {
	list :: proc(fd: posix.FD) -> (names: []u8, ok: bool) {
		size := flistxattr_c(fd, nil, 0, 0)
		if size < 0 do return nil, posix.errno() == .ENOTSUP
		if size == 0 do return nil, true
		names = make([]u8, size, context.temp_allocator)
		size = flistxattr_c(fd, raw_data(names), c.size_t(len(names)), 0)
		if size < 0 do return nil, false
		return names[:size], true
	}
	wanted, wanted_ok := list(from)
	present, present_ok := list(to)
	if !wanted_ok || !present_ok do return false
	rest := string(wanted)
	for name in strings.split_iterator(&rest, "\x00") {
		if name == "" || name == "com.apple.provenance" do continue
		found := false
		others := string(present)
		for other in strings.split_iterator(&others, "\x00") do if other == name do found = true
		if !found do return false
	}
	return true
}

// Gives `to` everything of `from` except the content. false = something would get lost.
@(private)
sys_copy_metadata :: proc(from, to: posix.FD, st: ^posix.stat_t) -> bool {
	if fcopyfile_c(from, to, nil, COPYFILE_METADATA) != 0 do return false
	now: posix.stat_t
	if posix.fstat(to, &now) != .OK do return false
	if now.st_uid != st.st_uid || now.st_gid != st.st_gid || now.st_mode != st.st_mode do return false
	list := Attr_List{bitmap_count = 5, common = ATTR_CMN_CRTIME}
	created := st.st_birthtimespec
	fsetattrlist_c(to, &list, &created, size_of(created), 0) // a wrong creation date is no reason to give up
	return has_all_attributes(from, to)
}
