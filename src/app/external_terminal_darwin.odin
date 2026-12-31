package app

import "core:fmt"
import "core:os"
import "core:strings"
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

// Runs a program of the debugger in Terminal.app: a script that removes itself and then becomes the program. Nobody learns the process
// id; the adapter gets on without it.
@(private)
run_in_external_terminal :: proc(request: wb_debug.Terminal_Request, env: []pty.Env_Var, data: rawptr, done: proc(data: rawptr, answer: wb_debug.Terminal_Answer)) {
	command := wb_terminal.prepare_command("zsh", request.args, request.interpreted_by_shell, request.cwd, env)
	r := new(External_Run, wb.sh_heap())
	r.data, r.done = data, done
	r.script = strings.concatenate({"#!/bin/zsh -l\nrm -f -- \"$0\"\nclear\n", strings.trim_space(command), "\n"}, wb.sh_heap())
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

// On a worker thread. "" = done.
@(private = "file")
open_script :: proc(script: string) -> string {
	file, error := os.create_temp_file("", "hypercode-debug-*.command")
	if error != nil do return fmt.aprintf("The script for Terminal could not be written: %v", error, allocator = wb.sh_heap())
	path := strings.clone(os.name(file), context.temp_allocator)
	_, error = os.write_string(file, script)
	os.close(file)
	if error == nil do error = os.chmod(path, {.Read_User, .Write_User, .Execute_User})
	if error == nil {
		state, stdout, stderr, failure := os.process_exec({command = {"/usr/bin/open", "-a", "Terminal", path}}, context.temp_allocator)
		_, _ = stdout, stderr
		if failure == nil && state.exit_code == 0 do return ""
		error = failure
	}
	os.remove(path)
	return fmt.aprintf("Terminal could not be opened: %v", error, allocator = wb.sh_heap())
}
