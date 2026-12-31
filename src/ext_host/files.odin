// Written for Hypercode; follows vscode/src/vs/workbench/services/extensions/electron-browser/localProcessExtensionHost.ts (MIT)
// The host script on the disk, the program that runs it, and its environment.
package ext_host

import "core:fmt"
import "core:os"
import "core:strings"
@(require) import "hc:base"
import "hc:lsp"

@(private = "file", rodata)
script := #load("../../assets/ext_host/extension_host.mjs")

HOST_LICENSES :: #load("../../assets/ext_host/licenses.txt", string)

// Node cannot run a script that is inside of this program. The path is from the temp allocator; "" = it could not be written.
@(private)
write_script :: proc(folder: string) -> string {
	directory := fmt.tprintf("%s/%s-%s", folder, HOST_VERSION, HOST_COMMIT[:10])
	path := fmt.tprintf("%s/extension_host.mjs", directory)
	if old, err := os.read_entire_file(path, heap()); err == nil {
		same := string(old) == string(script)
		delete(old, heap())
		if same do return path
	}
	if err := os.make_directory_all(directory, os.Permissions{.Read_User, .Write_User, .Execute_User}); err != nil && err != .Exist do return ""
	// Two windows may do this at the same time
	draft := fmt.tprintf("%s.%d", path, os.get_pid())
	if os.write_entire_file(draft, script) != nil do return ""
	if os.rename(draft, path) != nil {
		os.remove(draft)
		return ""
	}
	return path
}

// The setting wins; otherwise PATH of the login shell. The path is from the temp allocator.
find_node :: proc(setting: string, environment: []string) -> (path: string, ok: bool) {
	if setting != "" {
		if !os.is_absolute_path(setting) do return
		return lsp.find_executable(setting, "", context.temp_allocator)
	}
	return lsp.find_executable("node", lsp.environment_get(environment, "PATH"), context.temp_allocator)
}

// Drops what changes how Node or the loader work, as upstream does (removeDangerousEnvVariables), and what belongs to another VS Code.
@(private)
host_environment :: proc(inherited: []string, socket: string) -> []string {
	out := make([dynamic]string, 0, len(inherited) + 4, context.temp_allocator)
	for entry in inherited {
		equals := strings.index_byte(entry, '=')
		if equals <= 0 do continue
		name := entry[:equals]
		when ODIN_OS == .Windows do name = strings.to_upper(name, context.temp_allocator)
		switch name {
		case "DEBUG", "NODE_OPTIONS", "NODE_INSPECT_RESUME_ON_START", "NODE_CHANNEL_FD", "ELECTRON_RUN_AS_NODE": continue
		}
		if strings.has_prefix(name, "VSCODE_") || strings.has_prefix(name, "DYLD_") || strings.has_prefix(name, "LD_") do continue
		append(&out, entry)
	}
	append(&out, fmt.tprintf("VSCODE_EXTHOST_IPC_HOOK=%s", socket))
	append(&out, fmt.tprintf("VSCODE_PID=%d", os.get_pid()), fmt.tprintf("VSCODE_CWD=%s", base.home_folder() when ODIN_OS == .Windows else lsp.environment_get(inherited, "HOME")))
	return out[:]
}
