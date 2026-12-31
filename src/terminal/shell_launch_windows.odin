// Ported from vscode/src/vs/platform/terminal/node/terminalEnvironment.ts (MIT)
package hc_terminal

import "hc:base"

// Only the user can read, replace or delete the scripts. A link, and a folder that belongs to somebody else, are refused.
@(private)
make_private_directory :: proc(path: string) -> Injection_Failure {
	switch base.win_private_folder(path) {
	case 0: return .None
	case base.WIN_ACCESS_DENIED: return .Unsafe_Directory
	}
	return .No_Temporary_Directory
}
