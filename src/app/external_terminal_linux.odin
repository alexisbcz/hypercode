// Written for Hypercode; the choice of the terminal follows
// vscode/src/vs/platform/externalTerminal/node/externalTerminalService.ts (MIT)
package app

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "hc:base"
import "hc:pty"
import "hc:wb_debug"
import "hc:wb_terminal"
import wb "hc:workbench"

@(private = "file")
External_Run :: struct {
	script: string, // owned; its text on the way to the thread
	error:  string, // owned
	data:   rawptr,
	done:   proc(data: rawptr, answer: wb_debug.Terminal_Answer),
}

// Runs a program of the debugger in a terminal of the desktop: a script that removes itself and then runs the program. Nobody learns the
// process id; the adapter gets on without it.
@(private)
run_in_external_terminal :: proc(request: wb_debug.Terminal_Request, env: []pty.Env_Var, data: rawptr, done: proc(data: rawptr, answer: wb_debug.Terminal_Answer)) {
	command := wb_terminal.prepare_command("sh", request.args, request.interpreted_by_shell, request.cwd, env)
	r := new(External_Run, wb.sh_heap())
	r.data, r.done = data, done
	// Most terminals close with the program, and its last words with them
	r.script = strings.concatenate({"rm -f -- \"$0\"\n", strings.trim_space(command), "\necho\nprintf 'Press Enter to close the terminal...'\nread -r _\n"}, wb.sh_heap())
	base.job_run(r, proc(data: rawptr, _: ^base.Job) {
		r := cast(^External_Run)data
		r.error = open_script(r.script)
	}, proc(data: rawptr, cancelled: bool) {
		r := cast(^External_Run)data
		r.done(r.data, {error = "The application ends." if cancelled else r.error})
		delete(r.script, wb.sh_heap())
		delete(r.error, wb.sh_heap())
		free(r, wb.sh_heap())
	})
}

@(private = "file")
Terminal_Program :: struct {
	name: string,
	flag: string, // before the command and its arguments; "" = nothing
}

// The one of the desktop first, then the choice of the distribution, then whatever is there.
@(private = "file")
find_terminal :: proc() -> (path: string, program: Terminal_Program, ok: bool) {
	known := [?]Terminal_Program {
		{"gnome-terminal", "--"}, {"kgx", "--"}, {"ptyxis", "--"}, {"konsole", "-e"}, {"xfce4-terminal", "-x"}, {"mate-terminal", "-x"},
		{"x-terminal-emulator", "-e"}, {"tilix", "-e"}, {"kitty", ""}, {"alacritty", "-e"}, {"foot", ""}, {"ghostty", "-e"}, {"wezterm", "start"},
		{"terminator", "-x"}, {"qterminal", "-e"}, {"lxterminal", "-e"}, {"urxvt", "-e"}, {"st", "-e"}, {"xterm", "-e"},
	}
	wanted := make([dynamic]string, context.temp_allocator)
	desktop := strings.to_lower(strings.concatenate({os.get_env("XDG_CURRENT_DESKTOP", context.temp_allocator), ":", os.get_env("DESKTOP_SESSION", context.temp_allocator)}, context.temp_allocator), context.temp_allocator)
	if strings.contains(desktop, "kde") || strings.contains(desktop, "plasma") do append(&wanted, "konsole")
	if strings.contains(desktop, "xfce") do append(&wanted, "xfce4-terminal")
	if strings.contains(desktop, "mate") do append(&wanted, "mate-terminal")
	if strings.contains(desktop, "gnome") do append(&wanted, "ptyxis", "kgx", "gnome-terminal")
	append(&wanted, "x-terminal-emulator")
	for p in known do append(&wanted, p.name)
	for name in wanted {
		search := os.get_env("PATH", context.temp_allocator)
		if search == "" do search = "/usr/local/bin:/usr/bin:/bin"
		for folder in strings.split_iterator(&search, ":") {
			if !strings.has_prefix(folder, "/") do continue
			candidate := strings.concatenate({folder, "/", name}, context.temp_allocator)
			if !os.is_file(candidate) || posix.access(strings.clone_to_cstring(candidate, context.temp_allocator), {.X_OK}) != .OK do continue
			for p in known do if p.name == name do return candidate, p, true
		}
	}
	return
}

// On a worker thread. "" = done.
@(private = "file")
open_script :: proc(script: string) -> string {
	terminal, program, found := find_terminal()
	if !found do return strings.clone("No terminal was found. Install one, for example xterm.", wb.sh_heap())
	file, error := os.create_temp_file("", "hypercode-debug-*.sh")
	if error != nil do return fmt.aprintf("The script for the terminal could not be written: %v", error, allocator = wb.sh_heap())
	path := strings.clone(os.name(file), context.temp_allocator)
	error = os.chmod(path, {.Read_User, .Write_User})
	if error == nil do _, error = os.write_string(file, script)
	os.close(file)
	if error != nil {
		os.remove(path)
		return fmt.aprintf("The script for the terminal could not be written: %v", error, allocator = wb.sh_heap())
	}

	arguments := make([dynamic]cstring, context.temp_allocator)
	name := strings.clone_to_cstring(terminal, context.temp_allocator)
	append(&arguments, name)
	if program.flag != "" do append(&arguments, strings.clone_to_cstring(program.flag, context.temp_allocator))
	append(&arguments, "/bin/sh", strings.clone_to_cstring(path, context.temp_allocator), nil)
	nothing := posix.open("/dev/null", {.RDWR, .CLOEXEC})
	defer posix.close(nothing)
	pid: posix.pid_t
	if errno := base.spawn_process(&pid, name, nothing, "/", raw_data(arguments), posix.environ, .Session); errno != .NONE {
		os.remove(path)
		return fmt.aprintf("The terminal %s could not be started: %s", terminal, posix.strerror(errno), allocator = wb.sh_heap())
	}
	// Some terminals stay until the window closes, others hand over to a server and end. One that fails says so at once.
	for _ in 0 ..< 20 {
		time.sleep(50 * time.Millisecond)
		status: i32
		if posix.waitpid(pid, &status, {.NOHANG}) != pid do continue
		if posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0 do return ""
		if !os.exists(path) do return "" // the script has run: that was the result of the program
		os.remove(path)
		return fmt.aprintf("The terminal %s could not open a window.", terminal, allocator = wb.sh_heap())
	}
	thread.create_and_start_with_poly_data(pid, proc(pid: posix.pid_t) {
		status: i32
		for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	}, self_cleanup = true)
	return ""
}
