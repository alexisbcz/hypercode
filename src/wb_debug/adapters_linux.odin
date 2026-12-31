// Written for Hypercode.
package wb_debug

import "core:fmt"
import "core:os"

// The lldb-dap of LLVM where the distributions put it when it is not in PATH: Debian and its relatives add the version to the name.
@(private)
lldb_dap_of_system :: proc() -> string {
	if os.is_file("/usr/bin/lldb-dap") do return "/usr/bin/lldb-dap"
	NEWEST, OLDEST :: 40, 14
	for version := NEWEST; version >= OLDEST; version -= 1 {
		for name in ([?]string{"lldb-dap", "lldb-vscode"}) { // its name until 17
			for path in ([?]string {
				fmt.tprintf("/usr/bin/%s-%d", name, version),
				fmt.tprintf("/usr/lib/llvm-%d/bin/%s", version, name),
				fmt.tprintf("/usr/lib64/llvm%d/bin/%s", version, name),
				fmt.tprintf("/usr/lib/llvm/%d/bin/%s", version, name),
			}) {
				if os.is_file(path) do return path
			}
		}
	}
	return ""
}
