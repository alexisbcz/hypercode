// Written for Hypercode. Linux side of text_file_io_posix.odin. The creation date of a file cannot be set on Linux, so a saved file gets
// a new one. Inode flags (chattr) are not looked at: a file that they protect gives the error of the system.
package workbench

import "core:sys/posix"
import "hc:base"

@(private)
sys_no_follow :: #force_inline proc "contextless" () -> posix.O_Flags {return base.file_no_follow()}

@(private)
sys_rename_with :: proc(from, to: cstring, kind: Sys_Rename_Kind) -> bool {
	errno := base.file_rename(from, to, .Exchange if kind == .Exchange else .Exclusive)
	posix.set_errno(errno)
	return errno == .NONE
}

@(private)
sys_is_immutable :: proc(st: ^posix.stat_t) -> bool {return false}

@(private)
sys_clear_immutable :: proc(path: string, st: ^posix.stat_t) {}

@(private)
sys_flush :: proc(fd: posix.FD) -> posix.Errno {
	if posix.fsync(fd) == .OK do return .NONE
	errno := posix.errno()
	#partial switch errno {
	case .EINVAL, .EOPNOTSUPP: return .NONE // this kind of volume cannot flush
	}
	return errno
}

// Gives `to` everything of `from` except the content. false = something would get lost.
@(private)
sys_copy_metadata :: proc(from, to: posix.FD, st: ^posix.stat_t) -> bool {
	now: posix.stat_t
	if posix.fstat(to, &now) != .OK do return false
	if (now.st_uid != st.st_uid || now.st_gid != st.st_gid) && posix.fchown(to, st.st_uid, st.st_gid) != .OK do return false
	if !base.file_copy_attributes(from, to) do return false
	if posix.fchmod(to, st.st_mode & ~posix.S_IFMT) != .OK do return false
	if posix.fstat(to, &now) != .OK do return false
	return now.st_uid == st.st_uid && now.st_gid == st.st_gid && now.st_mode == st.st_mode
}
