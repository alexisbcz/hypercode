#+build darwin, linux
// Ported from vscode/src/vs/platform/terminal/node/terminalEnvironment.ts (MIT)
package hc_terminal

import "core:strings"
import "core:sys/posix"

// Mode 1700: nobody else can read, replace or delete the scripts. chmod fails if the directory belongs to another user.
@(private)
make_private_directory :: proc(path: string) -> Injection_Failure {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	mode := posix.mode_t{.IRUSR, .IWUSR, .IXUSR, .ISVXT} // sic: the sticky bit
	if posix.chmod(name, mode) == .OK do return .None
	if posix.errno() != .ENOENT do return .Unsafe_Directory
	if posix.mkdir(name, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST do return .No_Temporary_Directory
	return .None if posix.chmod(name, mode) == .OK else .Unsafe_Directory
}
