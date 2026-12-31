// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/{common/debugger,browser/debugAdapterManager}.ts (MIT).
// Which program debugs what. Upstream gets its debug adapters from extensions; here they are built in for programs that are already
// installed, and the user can add others in the settings. Paths come from the settings of the user only: an adapter is a program that
// runs, so a folder must not choose it, trusted or not.
package wb_debug

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dap"
import "hc:platform"
import wb "hc:workbench"

@(private)
Adapter_Kind :: enum u8 {
	Lldb,
	Debugpy,
	Delve,
	Js,
	Custom,
}

@(private)
Adapter_Definition :: struct {
	kind:      Adapter_Kind,
	type:      string, // of launch.json
	aliases:   []string,
	label:     string,
	languages: []string,
	id:        string, // what the adapter calls itself in `initialize`
	initial:   string, // configurations for a new launch.json
	program:   string, // the default for a single file; "" = the user has to say
	custom:    ^base.Js_Object, // of the setting; borrowed
}

@(private)
LLDB_LANGUAGES := [?]string{"c", "cpp", "objective-c", "objective-cpp", "cuda-cpp", "odin", "zig", "rust", "swift"}
@(private = "file")
PYTHON_LANGUAGES := [?]string{"python"}
@(private = "file")
GO_LANGUAGES := [?]string{"go"}
@(private = "file")
JS_LANGUAGES := [?]string{"javascript", "typescript", "javascriptreact", "typescriptreact"}
@(private = "file")
LLDB_ALIASES := [?]string{"lldb", "codelldb", "cppdbg"}
@(private = "file")
PYTHON_ALIASES := [?]string{"python"}
@(private = "file")
JS_ALIASES := [?]string{"node", "pwa-chrome", "chrome", "pwa-msedge", "msedge", "pwa-extensionHost", "node-terminal"}

@(private)
LLDB_INITIAL :: `{
			"type": "lldb-dap",
			"request": "launch",
			"name": "Debug",
			"program": "${workspaceFolder}/<program>",
			"args": [],
			"cwd": "${workspaceFolder}"
		}`
@(private)
PYTHON_INITIAL :: `{
			"type": "debugpy",
			"request": "launch",
			"name": "Python: Current File",
			"program": "${file}",
			"console": "integratedTerminal"
		}`
@(private)
GO_INITIAL :: `{
			"type": "go",
			"request": "launch",
			"name": "Launch Package",
			"mode": "auto",
			"program": "${fileDirname}"
		}`
@(private)
JS_INITIAL :: `{
			"type": "pwa-node",
			"request": "launch",
			"name": "Launch Program",
			"skipFiles": ["<node_internals>/**"],
			"program": "${file}"
		}`

@(private)
BUILT_IN := [?]Adapter_Definition {
	{kind = .Lldb, type = "lldb-dap", aliases = LLDB_ALIASES[:], label = "LLDB", languages = LLDB_LANGUAGES[:], id = "lldb-dap", initial = LLDB_INITIAL},
	{kind = .Debugpy, type = "debugpy", aliases = PYTHON_ALIASES[:], label = "Python Debugger", languages = PYTHON_LANGUAGES[:], id = "debugpy", initial = PYTHON_INITIAL, program = "${file}"},
	{kind = .Delve, type = "go", label = "Go (Delve)", languages = GO_LANGUAGES[:], id = "go", initial = GO_INITIAL, program = "${fileDirname}"},
	{kind = .Js, type = "pwa-node", aliases = JS_ALIASES[:], label = "Node.js", languages = JS_LANGUAGES[:], id = "pwa-node", initial = JS_INITIAL, program = "${file}"},
}

@(private)
SETTING_CUSTOM :: "debug.adapters.custom"

// A setting as the user wrote it. What a folder says is not even looked at, although the scope of these settings forbids it already.
@(private)
user_setting :: proc(d: ^Debug, key: string) -> base.Js_Value {
	v := platform.configuration_service_inspect(d.w.services.configuration, key)
	if user := platform.get_config_value_in_target(v, .User); user != nil do return user
	return platform.get_config_value_in_target(v, .Default)
}

@(private)
user_setting_text :: proc(d: ^Debug, key: string) -> string {
	text := strings.trim_space(user_setting(d, key).(string) or_else "")
	if strings.has_prefix(text, "~/") do return strings.concatenate({base.home_folder(context.temp_allocator), text[1:]}, context.temp_allocator)
	return text
}

// Every adapter, those of the settings first. In the temp allocator.
@(private)
adapter_definitions :: proc(d: ^Debug) -> []Adapter_Definition {
	out := make([dynamic]Adapter_Definition, context.temp_allocator)
	if all, ok := user_setting(d, SETTING_CUSTOM).(^base.Js_Object); ok {
		cursor: base.Js_Map_Cursor
		for {
			type, item := base.js_map_next(&all.props, &cursor) or_break
			o := item.(^base.Js_Object) or_continue
			label := js_text(o, "label")
			append(&out, Adapter_Definition{
				kind = .Custom, type = type, id = type, custom = o, label = label if label != "" else type,
				languages = js_strings(base.js_object_get(o, "languages")), program = js_text(o, "program"),
				initial = fmt.tprintf(`{{"type": %s, "request": "launch", "name": "Launch", "program": "${{file}}"}}`, base.js_value_stringify(base.Js_Value(type), allocator = context.temp_allocator)),
			})
		}
	}
	append(&out, ..BUILT_IN[:])
	return out[:]
}

@(private)
adapter_find :: proc(d: ^Debug, type: string) -> (Adapter_Definition, bool) {
	for a in adapter_definitions(d) do if a.type == type || contains_string(a.aliases, type) do return a, true
	return {}, false
}

@(private)
adapter_for_language :: proc(d: ^Debug, language: string) -> (Adapter_Definition, bool) {
	if language == "" do return {}, false
	for a in adapter_definitions(d) do if contains_string(a.languages, language) do return a, true
	return {}, false
}

@(private)
language_takes_breakpoints :: proc(d: ^Debug, language: string) -> bool {
	if wb.sh_bool(d.w, "debug.allowBreakpointsEverywhere") do return true
	_, ok := adapter_for_language(d, language)
	return ok || language == "asm" || language == "disassembly"
}

// ---- Starting one

@(private)
Adapter_Launch :: struct { // in the temp allocator
	options:  dap.Transport_Options,
	terminal: []string, // the adapter runs in a terminal, where the program gets its input from, and is reached at the endpoint
	cwd:      string, // of the terminal
	external: bool, // Terminal.app instead of the panel
	problem:  string, // not "" = it cannot start
}

@(private = "file")
search_path :: proc(d: ^Debug) -> string {
	path := dap.environment_get(d.environment, "PATH")
	if path == "" do path = os.get_env("PATH", context.temp_allocator)
	when ODIN_OS == .Windows do return path
	else do return strings.concatenate({path, ":/opt/homebrew/bin:/usr/local/bin:/usr/bin"}, context.temp_allocator)
}

@(private = "file")
find :: proc(d: ^Debug, name: string) -> string {
	path, _ := dap.find_executable(name, search_path(d), context.temp_allocator)
	return path
}

@(private = "file")
is_directory :: proc(path: string) -> bool {return path != "" && os.is_dir(path)}

// The first of the paths with a wildcard-free name that exists.
@(private = "file")
first_file :: proc(paths: ..string) -> string {
	for p in paths do if p != "" && os.is_file(p) do return p
	return ""
}

// Delve cannot ask for a terminal. The program shares that of Delve, so Delve itself has to run in one.
@(private = "file")
delve_in_terminal :: proc(config: ^base.Js_Object) -> bool {
	when ODIN_OS == .Windows do return false // Delve knows no pipes
	else {
		console := js_text(config, "console")
		return hooks.run_in_terminal != nil && js_text(config, "request") != "attach" && (console == "integratedTerminal" || console == "externalTerminal")
	}
}

// A free path in the user's folder for temporary files. "" when it is too long for a socket.
@(private = "file")
delve_socket :: proc() -> string {
	folder, err := os.temp_directory(context.temp_allocator)
	if err != nil do return ""
	name := base.generate_uuid(context.temp_allocator)
	path := strings.concatenate({strings.trim_right(folder, "/"), "/hypercode-dlv-", name[:8], ".sock"}, context.temp_allocator)
	return path if len(path) < 100 else ""
}

// How to reach the adapter for a configuration. `folder` is the folder of the workspace, "" = none.
@(private)
adapter_launch :: proc(d: ^Debug, definition: Adapter_Definition, known: bool, config: ^base.Js_Object, folder: string) -> (out: Adapter_Launch) {
	// The user started the server
	#partial switch server in base.js_object_get(config, "debugServer") {
	case f64:
		if server < 1 || server > 65535 {
			out.problem = "'debugServer' must be the number of a port."
			return
		}
		out.options.endpoint = dap.Tcp_Endpoint{port = int(server)}
		return
	case string:
		if !base.path_is_absolute(server) {
			out.problem = "'debugServer' must be the number of a port or the absolute path of a socket."
			return
		}
		out.options.endpoint = dap.Unix_Endpoint{server}
		return
	}
	if !known {
		out.problem = fmt.tprintf("Configured debug type '%s' is not supported.", clipped(js_text(config, "type"), 100))
		return
	}
	directory := js_text(config, "cwd")
	if !is_directory(directory) do directory = folder
	if !is_directory(directory) do directory = base.home_folder(context.temp_allocator)
	p := dap.Process_Options{environment = d.environment, working_directory = directory}
	arguments := make([dynamic]string, context.temp_allocator)
	switch definition.kind {
	case .Lldb:
		p.command = user_setting_text(d, "debug.adapters.lldb.path")
		if p.command == "" do p.command = find(d, "lldb-dap")
		if p.command == "" do p.command = lldb_dap_of_system()
		if p.command == "" do p.command = find(d, "lldb-vscode")
		if p.command == "" {
			when ODIN_OS == .Windows do out.problem = "lldb-dap was not found. It comes with LLVM (winget install LLVM.LLVM). Its path can also be set in 'debug.adapters.lldb.path'."
			else do out.problem = "lldb-dap was not found. It comes with Xcode and its command line tools (xcode-select --install) and with LLVM. Its path can also be set in 'debug.adapters.lldb.path'."
			return
		}
	case .Debugpy:
		// A program that was started with debugpy serves the protocol itself
		if js_text(config, "request") == "attach" && js_object(config, "listen") == nil {
			server := js_object(config, "connect")
			if server == nil do server = config
			port, _ := base.js_object_get(server, "port").(f64)
			if text := js_text(server, "port"); text != "" do port = f64(strconv.parse_int(text, 10) or_else 0)
			if port >= 1 && port <= 65535 {
				out.options.endpoint = dap.Tcp_Endpoint{host = js_text(server, "host"), port = int(port)}
				return
			}
		}
		p.command = user_setting_text(d, "debug.adapters.python.path")
		if p.command == "" {
			if ready := find(d, "debugpy-adapter"); ready != "" do p.command = ready
			else do p.command = find(d, "python" when ODIN_OS == .Windows else "python3") // "python3" may be a link to the Store
			if p.command == "" do p.command = find(d, "python")
		}
		if p.command == "" {
			out.problem = "Python was not found. Set the path of an interpreter with debugpy in 'debug.adapters.python.path'."
			return
		}
		if !strings.has_prefix(base_of(p.command), "debugpy") do append(&arguments, "-m", "debugpy.adapter")
		p.working_directory = base.win_system_folder() when ODIN_OS == .Windows else "/" // Python looks for modules in its directory first; the workspace must not lend it a debugpy
	case .Delve:
		p.command = user_setting_text(d, "debug.adapters.delve.path")
		if p.command == "" do p.command = find(d, "dlv")
		if p.command == "" {
			home := dap.environment_get(d.environment, "GOPATH")
			if home == "" do home = strings.concatenate({base.home_folder(context.temp_allocator), "/go"}, context.temp_allocator)
			for part in strings.split_iterator(&home, ";" when ODIN_OS == .Windows else ":") do if p.command == "" {
				p.command, _ = dap.find_executable(strings.concatenate({part, "/bin/dlv.exe" when ODIN_OS == .Windows else "/bin/dlv"}, context.temp_allocator), "", context.temp_allocator)
			}
		}
		if p.command == "" {
			out.problem = "Delve (dlv) was not found. Install it with 'go install github.com/go-delve/delve/cmd/dlv@latest', or set its path in 'debug.adapters.delve.path'."
			return
		}
		// Delve builds in its own directory, which has to be in the module
		program := js_text(config, "program")
		if is_directory(program) do p.working_directory = program
		else if program != "" && is_directory(base.path_dirname(program)) do p.working_directory = base.path_dirname(program)
		if delve_in_terminal(config) && os.is_absolute_path(p.command) do if socket := delve_socket(); socket != "" {
			out.terminal = make([]string, 3, context.temp_allocator)
			out.terminal[0], out.terminal[1], out.terminal[2] = p.command, "dap", strings.concatenate({"--listen=unix:", socket}, context.temp_allocator)
			out.cwd, out.external = p.working_directory, js_text(config, "console") == "externalTerminal"
			out.options.endpoint = dap.Unix_Endpoint{socket}
			out.options.connect_time_ms = 60_000 // the shell of the terminal starts first
			return
		}
		append(&arguments, "dap", "--listen=127.0.0.1:0")
		p.keep_without_output = true
		out.options.endpoint = dap.Tcp_Endpoint{}
	case .Js:
		home := base.home_folder(context.temp_allocator)
		server := user_setting_text(d, "debug.adapters.javascript.server")
		if server == "" {
			server = first_file(
				strings.concatenate({home, "/.local/share/js-debug/src/dapDebugServer.js"}, context.temp_allocator),
				strings.concatenate({home, "/.local/share/nvim/mason/packages/js-debug-adapter/js-debug/src/dapDebugServer.js"}, context.temp_allocator),
			)
		}
		if server != "" {
			p.command = user_setting_text(d, "debug.adapters.javascript.node")
			if p.command == "" do p.command = find(d, "node")
			if p.command == "" {
				out.problem = "Node.js was not found. Its path can be set in 'debug.adapters.javascript.node'."
				return
			}
			append(&arguments, server)
		} else do p.command = find(d, "js-debug-adapter")
		if p.command == "" {
			out.problem = "The JavaScript debugger was not found. Unpack js-debug-dap from github.com/microsoft/vscode-js-debug and set the path of dapDebugServer.js in 'debug.adapters.javascript.server'."
			return
		}
		append(&arguments, "0", "127.0.0.1")
		p.keep_without_output = true
		out.options.endpoint = dap.Tcp_Endpoint{}
	case .Custom:
		o := definition.custom
		command := js_text(o, "command")
		if strings.has_prefix(command, "~/") do command = strings.concatenate({base.home_folder(context.temp_allocator), command[1:]}, context.temp_allocator)
		p.command = find(d, command)
		if p.command == "" {
			out.problem = fmt.tprintf("The program '%s' of the debug adapter '%s' was not found.", command, definition.type)
			return
		}
		append(&arguments, ..js_strings(base.js_object_get(o, "args")))
		p.environment = environment_with(d.environment, js_object(o, "env"))
		if socket := js_text(o, "socket"); socket != "" {
			out.options.endpoint = dap.Unix_Endpoint{socket}
			p.keep_without_output = true
		} else if port, ok := base.js_object_get(o, "port").(f64); ok && port >= 0 && port <= 65535 {
			out.options.endpoint = dap.Tcp_Endpoint{port = int(port)}
			p.keep_without_output = true
		}
	}
	if !os.is_absolute_path(p.command) {
		out.problem = fmt.tprintf("The path of a debug adapter must be absolute: '%s'.", p.command)
		return
	}
	p.arguments = arguments[:]
	out.options.process = p
	return
}

@(private)
base_of :: proc(path: string) -> string {return path[strings.last_index_byte(path, '/') + 1:]}

// The environment with the changes of a JSON object; null removes a variable.
@(private)
environment_with :: proc(environment: []string, changes: ^base.Js_Object) -> []string {
	if changes == nil do return environment
	list := make([dynamic]string, context.temp_allocator)
	for entry in environment {
		equals := strings.index_byte(entry, '=')
		if equals < 0 || !base.js_object_has(changes, entry[:equals]) do append(&list, entry)
	}
	cursor: base.Js_Map_Cursor
	for {
		key, item := base.js_map_next(&changes.props, &cursor) or_break
		if text, ok := plain_text(item); ok && key != "" && !strings.contains_rune(key, '=') do append(&list, fmt.tprintf("%s=%s", key, text))
	}
	return list[:]
}

// A string, number or boolean as text.
@(private)
plain_text :: proc(v: base.Js_Value) -> (string, bool) {
	#partial switch x in v {
	case string: return x, true
	case f64, bool: return base.js_value_stringify(v, allocator = context.temp_allocator), true
	}
	return "", false
}

// ---- Configurations

// Adds what the adapters expect and extensions of upstream fill in: the working directory, the variables of `envFile`, and other names
// of the same thing. The configuration is in an arena and changes in place.
@(private)
config_prepare :: proc(d: ^Debug, definition: Adapter_Definition, config: ^base.Js_Object, folder: string) -> (problem: string) {
	a := config.allocator
	rename :: proc(o: ^base.Js_Object, from, to: string) {
		if v := base.js_object_get(o, from); v != nil && !base.js_object_has(o, to) do base.js_object_set(o, to, v)
	}
	launch := js_text(config, "request") != "attach"
	if file := js_text(config, "envFile"); file != "" && definition.kind != .Js {
		bytes, err := os.read_entire_file(file, context.temp_allocator)
		if err != nil do return fmt.tprintf("The file '%s' of 'envFile' cannot be read.", file)
		env := js_object(config, "env")
		if env == nil do env = base.js_object_create(a)
		text := string(bytes)
		for line in strings.split_lines_iterator(&text) {
			entry := strings.trim_space(line)
			if entry == "" || entry[0] == '#' do continue
			entry = strings.trim_space(strings.trim_prefix(entry, "export "))
			equals := strings.index_byte(entry, '=')
			if equals <= 0 do continue
			key, value := strings.trim_space(entry[:equals]), strings.trim_space(entry[equals + 1:])
			if len(value) >= 2 && (value[0] == '"' || value[0] == '\'') && value[len(value) - 1] == value[0] do value = value[1:len(value) - 1]
			// What the configuration says itself wins
			if !base.js_object_has(env, key) do base.js_object_set(env, strings.clone(key, a), base.js_string(value, a))
		}
		base.js_object_set(config, "env", env)
	}
	if launch && folder != "" && js_text(config, "cwd") == "" && (definition.kind == .Lldb || definition.kind == .Debugpy || definition.kind == .Js) {
		base.js_object_set(config, "cwd", base.js_string(folder, a))
	}
	switch definition.kind {
	case .Lldb:
		rename(config, "processId", "pid")
		if pid, ok := base.js_object_get(config, "pid").(string); ok {
			if n, valid := strconv.parse_int(pid, 10); valid do base.js_object_set(config, "pid", f64(n))
		}
		terminal := js_text(config, "terminal")
		console := js_text(config, "console")
		if terminal == "integrated" || terminal == "external" || console == "integratedTerminal" || console == "externalTerminal" {
			if !base.js_object_has(config, "runInTerminal") do base.js_object_set(config, "runInTerminal", true)
		}
		rename(config, "stopAtEntry", "stopOnEntry")
		// Old versions know only a list of NAME=value
		if env := js_object(config, "env"); env != nil {
			list := base.js_array_create(a)
			cursor: base.Js_Map_Cursor
			for {
				key, item := base.js_map_next(&env.props, &cursor) or_break
				if text, ok := plain_text(item); ok do append(&list.items, base.js_string(fmt.tprintf("%s=%s", key, text), a))
			}
			base.js_object_set(config, "env", list)
		}
		if launch && js_text(config, "program") == "" && !base.js_object_has(config, "launchCommands") do return "The attribute 'program' is missing in the chosen debug configuration."
	case .Debugpy:
		if launch && !base.js_object_has(config, "console") do base.js_object_set(config, "console", "integratedTerminal")
		if !base.js_object_has(config, "python") && !base.js_object_has(config, "pythonPath") {
			if python := python_of_folder(folder); python != "" do base.js_object_set(config, "python", base.js_string(python, a))
			else if python = user_setting_text(d, "debug.adapters.python.path"); python != "" && !strings.has_prefix(base_of(python), "debugpy") do base.js_object_set(config, "python", base.js_string(python, a))
			else if python = find(d, "python3"); python != "" do base.js_object_set(config, "python", base.js_string(python, a))
		}
	case .Delve:
		mode := js_text(config, "mode")
		if launch && (mode == "" || mode == "auto") {
			program := js_text(config, "program")
			base.js_object_set(config, "mode", "test" if strings.has_suffix(program, "_test.go") else "debug")
		}
		if !launch && mode == "" do base.js_object_set(config, "mode", "local")
		if pid, ok := strconv.parse_int(js_text(config, "processId"), 10); ok do base.js_object_set(config, "processId", f64(pid)) // as the picker answers it
		// Otherwise the program writes to the output of Delve, which nobody sees
		if launch && !base.js_object_has(config, "outputMode") && !delve_in_terminal(config) do base.js_object_set(config, "outputMode", "remote")
	case .Js:
		// Without it the adapter leaves out the paths of source maps and shows whole paths
		if folder != "" && !base.js_object_has(config, "__workspaceFolder") do base.js_object_set(config, "__workspaceFolder", base.js_string(folder, a))
		// The names without "pwa-" belong to the interface, the adapter knows only the others
		switch js_text(config, "type") {
		case "node": base.js_object_set(config, "type", "pwa-node")
		case "chrome": base.js_object_set(config, "type", "pwa-chrome")
		case "msedge": base.js_object_set(config, "type", "pwa-msedge")
		}
	case .Custom:
	}
	return ""
}

// The interpreter of a virtual environment in the folder. The debugged program is code of the folder in any case.
@(private = "file")
python_of_folder :: proc(folder: string) -> string {
	if folder == "" do return ""
	when ODIN_OS == .Windows do return first_file(strings.concatenate({folder, "/.venv/Scripts/python.exe"}, context.temp_allocator), strings.concatenate({folder, "/venv/Scripts/python.exe"}, context.temp_allocator))
	else do return first_file(strings.concatenate({folder, "/.venv/bin/python"}, context.temp_allocator), strings.concatenate({folder, "/venv/bin/python"}, context.temp_allocator))
}

@(private)
adapters_languages :: proc(d: ^Debug) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for a in adapter_definitions(d) do for l in a.languages do if !slice.contains(out[:], l) do append(&out, l)
	return out[:]
}
