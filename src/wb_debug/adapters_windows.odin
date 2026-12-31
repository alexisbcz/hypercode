// Written for Hypercode.
package wb_debug

import "core:strings"
import "hc:base"

// The lldb-dap of LLVM where its installer puts it when it is not in PATH.
@(private)
lldb_dap_of_system :: proc() -> string {
	for variable in ([?]string{"ProgramW6432", "ProgramFiles", "LocalAppData"}) {
		folder := base.win_environment(variable)
		if folder == "" do continue
		path := strings.concatenate({base.win_editor_path(folder), "/Programs" if variable == "LocalAppData" else "", "/LLVM/bin/lldb-dap.exe"}, context.temp_allocator)
		if base.win_is_program(path) do return path
	}
	return ""
}
