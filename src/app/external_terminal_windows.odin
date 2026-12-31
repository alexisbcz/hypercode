// Written for Hypercode; that the window waits at the end follows
// vscode/src/vs/platform/externalTerminal/node/externalTerminalService.ts (MIT)
package app

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "hc:base"
import "hc:pty"
import "hc:wb_debug"
import wb "hc:workbench"

@(private = "file")
External_Run :: struct {
	args:        []string, // these four are owned
	environment: []string,
	directory:   string,
	shell:       bool, // `args` is a command for cmd.exe
	error:       string,
	data:        rawptr,
	done:        proc(data: rawptr, answer: wb_debug.Terminal_Answer),
}

// Runs a program of the debugger in a console window of its own, which stays open until the user has read its last words. Nobody learns the
// process id; the adapter gets on without it.
@(private)
run_in_external_terminal :: proc(request: wb_debug.Terminal_Request, env: []pty.Env_Var, data: rawptr, done: proc(data: rawptr, answer: wb_debug.Terminal_Answer)) {
	h := wb.sh_heap()
	r := new(External_Run, h)
	r.data, r.done, r.shell = data, done, request.interpreted_by_shell
	r.args = make([]string, len(request.args), h)
	for a, i in request.args do r.args[i] = strings.clone(a, h)
	r.directory = strings.clone(request.cwd, h)
	r.environment = environment_with(env)
	base.job_run(r, proc(data: rawptr, _: ^base.Job) {
		r := cast(^External_Run)data
		r.error = open_window(r)
	}, proc(data: rawptr, cancelled: bool) {
		r := cast(^External_Run)data
		h := wb.sh_heap()
		r.done(r.data, {error = "The application ends." if cancelled else r.error})
		for a in r.args do delete(a, h)
		for v in r.environment do delete(v, h)
		delete(r.args, h)
		delete(r.environment, h)
		delete(r.directory, h)
		delete(r.error, h)
		free(r, h)
	})
}

// That of the editor with `env` on top. Owned by the caller.
@(private = "file")
environment_with :: proc(env: []pty.Env_Var) -> []string {
	h := wb.sh_heap()
	out := make([dynamic]string, h)
	inherited, _ := os.environ(context.temp_allocator)
	outer: for entry in inherited {
		for v in env do if len(entry) > len(v.name) && entry[len(v.name)] == '=' && strings.equal_fold(entry[:len(v.name)], v.name) do continue outer
		append(&out, strings.clone(entry, h))
	}
	for v in env do if text, ok := v.value.?; ok do append(&out, strings.concatenate({v.name, "=", text}, h))
	return out[:]
}

// On a worker thread. "" = done.
@(private = "file")
open_window :: proc(r: ^External_Run) -> string {
	h := wb.sh_heap()
	if len(r.args) == 0 do return strings.clone("There is no program to run.", h)
	system := base.win_system_folder()
	program: string
	arguments := r.args[1:]
	if r.shell {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, "/d", "/c")
		append(&command, ..r.args)
		program, arguments = strings.concatenate({system, "/cmd.exe"}, context.temp_allocator), command[:]
	} else if strings.contains_any(r.args[0], "/\\") {
		program = base.path_resolve(r.directory, r.args[0], allocator = context.temp_allocator)
	} else {
		search := ""
		for v in r.environment do if len(v) > 5 && strings.equal_fold(v[:5], "PATH=") do search = v[5:]
		program = base.win_find_program(r.args[0], search)
	}
	if !base.win_is_program(program) do return fmt.aprintf("The program '%s' was not found.", r.args[0], allocator = h)
	file, line, error := base.win_command_line(program, arguments)
	if error != 0 do return fmt.aprintf("The program could not be started: %s", base.win_error_text(error), allocator = h)
	// Without the name of the program, which is in quotes unless it is a batch file
	rest := line[len(file) + 2:] if strings.has_prefix(line, `"`) else line[len("cmd.exe"):]

	// The window belongs to a PowerShell that passes the finished command line on as it is
	quote :: proc(s: string) -> string {
		inner, _ := strings.replace_all(s, "'", "''", context.temp_allocator)
		// PowerShell also ends a text at the other kinds of single quotes
		for q in ([?]string{"\u2018", "\u2019", "\u201a", "\u201b"}) do inner, _ = strings.replace_all(inner, q, strings.concatenate({q, q}, context.temp_allocator), context.temp_allocator)
		return strings.concatenate({"'", inner, "'"}, context.temp_allocator)
	}
	script := strings.concatenate({
		"$i = New-Object System.Diagnostics.ProcessStartInfo\n$i.UseShellExecute = $false\n$i.FileName = ", quote(file), "\n$i.Arguments = ", quote(strings.trim_space(rest)),
		"\n$i.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath\n",
		"try { $p = [System.Diagnostics.Process]::Start($i); $p.WaitForExit() } catch { Write-Host $_ }\n",
		"Write-Host ''\n[void](Read-Host 'Press Enter to close the terminal')\n",
	}, context.temp_allocator)
	units := win.utf8_to_utf16(script, context.temp_allocator)
	bytes := make([]u8, 2 * len(units), context.temp_allocator)
	for u, i in units do bytes[2 * i], bytes[2 * i + 1] = u8(u), u8(u >> 8)
	encoded, encode_error := base64.encode(bytes, allocator = context.temp_allocator)
	if encode_error != nil do return strings.clone("The program could not be started: out of memory", h)

	process, _, spawn_error := base.win_spawn({
		executable  = strings.concatenate({system, "/WindowsPowerShell/v1.0/powershell.exe"}, context.temp_allocator),
		arguments   = {"-NoLogo", "-NoProfile", "-EncodedCommand", encoded},
		environment = r.environment,
		directory   = r.directory,
		new_console = true,
	})
	if spawn_error != 0 do return fmt.aprintf("The console window could not be opened: %s", base.win_error_text(spawn_error), allocator = h)
	win.CloseHandle(process)
	return ""
}
