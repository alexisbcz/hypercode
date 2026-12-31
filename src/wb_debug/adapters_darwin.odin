// Written for Hypercode.
package wb_debug

import "core:os"
import "core:strings"

// The lldb-dap of the chosen Xcode or of the command line tools. This reads the link that xcode-select writes instead of starting xcrun,
// which may show a dialog that wants to install something.
@(private)
lldb_dap_of_system :: proc() -> string {
	SUFFIX :: "/usr/bin/lldb-dap"
	if chosen := os.get_env("DEVELOPER_DIR", context.temp_allocator); chosen != "" {
		path := strings.concatenate({chosen, SUFFIX}, context.temp_allocator)
		if os.is_file(path) do return path
	}
	if chosen, err := os.read_link("/var/db/xcode_select_link", context.temp_allocator); err == nil {
		path := strings.concatenate({chosen, SUFFIX}, context.temp_allocator)
		if os.is_file(path) do return path
	}
	for path in ([?]string{"/Applications/Xcode.app/Contents/Developer" + SUFFIX, "/Library/Developer/CommandLineTools" + SUFFIX}) {
		if os.is_file(path) do return path
	}
	return ""
}
