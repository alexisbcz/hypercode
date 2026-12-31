// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/node/terminals.ts (prepareCommand) and
// vscode/src/vs/workbench/api/node/extHostDebugService.ts (MIT)
// Programs that a debug adapter wants to run in a terminal.
package wb_terminal

@(require) import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:pty"
import wb "hc:workbench"

// Everything is borrowed for the call.
Run_In_Terminal :: struct {
	title:        string, // of the tab; "" = "Debug Console"
	args:         []string, // the program and its arguments
	cwd:          string, // "" = as other terminals
	env:          []pty.Env_Var, // nil as value removes a variable
	shell_syntax: bool, // the arguments may contain shell syntax, so they are not quoted (argsCanBeInterpretedByShell)
	reveal:       bool, // bring the terminal to the front, without the focus
}

Run_In_Terminal_Result :: struct {
	terminal:  int, // for terminal_show, terminal_close and terminal_send_text
	shell_pid: int, // the process id of the shell, not of the program
}

@(private = "file")
Pending_Run :: struct {
	window:  int,
	command: string, // owned
	out:     ^base.Promise(Run_In_Terminal_Result), // nil after it settled
}

// Runs a program in a shell of an integrated terminal, for the "runInTerminal" request of the debug adapter protocol. An idle terminal
// of an earlier run with the same title is used again. Rejects in an untrusted workspace, without a question: the debugger asks itself.
run_in_terminal :: proc(w: ^wb.Workbench, request: Run_In_Terminal) -> ^base.Promise(Run_In_Terminal_Result) {
	t := terminals_of(w)
	if t == nil do return base.promise_rejected(Run_In_Terminal_Result, base.error_create("The window has no terminals."))
	if !wb.workspace_is_trusted(w) do return base.promise_rejected(Run_In_Terminal_Result, base.error_create("Programs do not run in a terminal while the workspace is not trusted."))
	if len(request.args) == 0 do return base.promise_rejected(Run_In_Terminal_Result, base.error_create("There is no program to run."))
	title := request.title if request.title != "" else "Debug Console"

	for i in t.instances do if i.launch.kind == .Program && i.launch.name == title && i.ready && !i.exited && i.shell_pid > 0 && !instance_is_busy(i) {
		cwd := request.cwd if request.cwd != "" else initial_directory(t, active_folder(w))
		instance_send_text(i, prepare_command(shell_name(i), request.args, request.shell_syntax, cwd, request.env), true)
		if request.reveal do instance_show(i, false)
		return base.promise_resolved(Run_In_Terminal_Result{i.id, i.shell_pid})
	}

	launch := automation_launch(t)
	launch.kind, launch.name, launch.cwd, launch.transient = .Program, title, request.cwd, true
	if launch.icon == "" do launch.icon = "debug"
	p := wb.sh_new(Pending_Run)
	p.window = w.id
	p.out = base.promise_create(Run_In_Terminal_Result)
	result := base.promise_retain(p.out)
	settle :: proc(p: ^Pending_Run, value: Run_In_Terminal_Result, err: base.Error) {
		if p.out == nil do return
		out := p.out
		p.out = nil
		if err != nil do base.promise_reject(out, err)
		else do base.promise_resolve(out, value)
		base.promise_release(out)
	}
	launch.hook = {
		data = p,
		on_start = proc(data: rawptr, i: ^Instance, pid: int) {settle((^Pending_Run)(data), {i.id, pid}, nil)},
		on_failure = proc(data: rawptr, i: ^Instance, message: string) {settle((^Pending_Run)(data), {}, base.error_create(message))},
		on_dispose = proc(data: rawptr, i: ^Instance) {
			p := (^Pending_Run)(data)
			i.launch.hook = {}
			settle(p, {}, base.error_create("The terminal was closed."))
			wb.sh_drop(p.command)
			free(p, wb.sh_heap())
		},
	}
	i := terminal_create(w, launch, .Panel)
	if i == nil {
		settle(p, {}, base.error_create("The window closes."))
		free(p, wb.sh_heap())
		return result
	}
	instance_send_text(i, prepare_command(shell_name(i), request.args, request.shell_syntax, request.cwd, request.env), true)
	if request.reveal do instance_show(i, false)
	return result
}

@(private)
shell_name :: proc(i: ^Instance) -> string {
	path := i.launch.shell
	if path == "" do path = pty.default_shell(context.temp_allocator)
	return base.path_basename(path)
}

// One line for the given shell that changes the directory, sets the environment and runs the program. A space in front keeps it out of
// the history of the shell.
prepare_command :: proc(shell: string, args: []string, shell_syntax: bool, cwd: string, env: []pty.Env_Var, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, ' ')
	if strings.contains(shell, "pwsh") || strings.contains(shell, "powershell") {
		quote :: proc(s: string) -> string {
			when ODIN_OS == .Windows do return power_shell_quote(s)
			inner, _ := strings.replace_all(s, "'", "''", context.temp_allocator)
			return strings.concatenate({"'", inner, "'"}, context.temp_allocator)
		}
		if cwd != "" {
			strings.write_string(&b, "cd ")
			strings.write_string(&b, quote(cwd))
			strings.write_string(&b, "; ")
		}
		for v in env {
			name := quote(v.name)
			strings.write_string(&b, "${env:")
			strings.write_string(&b, name[1:len(name) - 1])
			strings.write_string(&b, "}=")
			if text, ok := v.value.?; ok do strings.write_string(&b, quote(text))
			else do strings.write_string(&b, "$null")
			strings.write_string(&b, "; ")
		}
		if len(args) > 0 do strings.write_string(&b, "& ")
		for a, i in args {
			if i > 0 do strings.write_byte(&b, ' ')
			strings.write_string(&b, a if shell_syntax else quote(a))
		}
		return strings.to_string(b)
	}
	when ODIN_OS == .Windows do if shell_kind(shell) == .Cmd {
		if cwd != "" do fmt.sbprintf(&b, "cd /d %s && ", cmd_quote(cwd))
		for v in env {
			// The quotes are around both, so that no space becomes part of the value
			inner, _ := strings.replace_all(strings.concatenate({v.name, "=", v.value.? or_else ""}, context.temp_allocator), "\"", "", context.temp_allocator)
			fmt.sbprintf(&b, `set "%s" && `, inner)
		}
		for a, i in args {
			if i > 0 do strings.write_byte(&b, ' ')
			strings.write_string(&b, a if shell_syntax else cmd_quote(a))
		}
		return strings.to_string(b)
	}
	fish := strings.contains(shell, "fish")
	quote :: proc(s: string, fish: bool) -> string {
		if !fish do return shell_quote(s)
		// In fish a backslash is special in single quotes too
		escaped, _ := strings.replace_all(s, "\\", "\\\\", context.temp_allocator)
		escaped, _ = strings.replace_all(escaped, "'", "\\'", context.temp_allocator)
		return strings.concatenate({"'", escaped, "'"}, context.temp_allocator)
	}
	if cwd != "" {
		strings.write_string(&b, "cd ")
		strings.write_string(&b, quote(cwd, fish))
		strings.write_string(&b, "; and " if fish else " && ")
	}
	if len(env) > 0 {
		strings.write_string(&b, "env")
		for v in env do if _, ok := v.value.?; !ok {
			strings.write_string(&b, " -u ")
			strings.write_string(&b, quote(v.name, fish))
		}
		for v in env do if text, ok := v.value.?; ok {
			strings.write_byte(&b, ' ')
			strings.write_string(&b, quote(strings.concatenate({v.name, "=", text}, context.temp_allocator), fish))
		}
		strings.write_byte(&b, ' ')
	}
	for a, i in args {
		if i > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, a if shell_syntax else quote(a, fish))
	}
	return strings.to_string(b)
}
