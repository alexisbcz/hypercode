package app

import "hc:base"
import "hc:dap"
import "hc:pty"
import "hc:wb_debug"
import "hc:wb_files"
import "hc:wb_language"
import "hc:wb_scm"
import "hc:wb_search"
import "hc:wb_settings"
import "hc:wb_terminal"
import wb "hc:workbench"

// The features in the order of their first use. They do not know each other; what one needs from another is joined here.
@(private)
register_features :: proc() {
	// First: a package leaves out the commands for what nobody offers
	wb_files.set_file_decoration_provider({decorate = decorate, changed = decorations_changed})
	wb_files.set_open_in_terminal({open = open_in_terminals})
	wb_debug.set_hooks({run_in_terminal = run_in_terminal, run_task = run_task})

	wb_files.register_files()
	wb_search.register_search()
	wb_scm.register_scm()
	wb_language.register_language()
	wb_terminal.register_terminal()
	wb_debug.register_debug()
	wb_settings.register_settings()
	register_licenses()
}

// ---- What source control says about a file, for the explorer and the open editors

@(private = "file")
decorate :: proc(_: rawptr, w: ^wb.Workbench, path: string, is_directory: bool) -> (out: wb_files.File_Decoration, ok: bool) {
	d := wb_scm.file_decoration(w, path, is_directory) or_return
	return {badge = d.badge, tooltip = d.tooltip, color_id = d.color_id, strikethrough = d.strikethrough, is_ignored = d.is_ignored}, true
}

@(private = "file")
decorations_changed :: proc(_: rawptr, w: ^wb.Workbench) -> ^base.Emitter(struct{}) {return wb_scm.file_decorations_changed(w)}

// ---- "Open in Integrated Terminal" of the explorer

@(private = "file")
open_in_terminals :: proc(_: rawptr, w: ^wb.Workbench, folders: []string) {
	last: ^wb_terminal.Instance
	for folder in folders do if i := wb_terminal.terminal_create(w, {cwd = folder}); i != nil do last = i
	if last != nil do wb_terminal.terminal_show(w, last.id)
}

// ---- Programs of the debugger in a terminal

@(private = "file")
Terminal_Wait :: struct {
	data: rawptr,
	done: proc(data: rawptr, answer: wb_debug.Terminal_Answer),
}

@(private = "file")
run_in_terminal :: proc(w: ^wb.Workbench, request: wb_debug.Terminal_Request, data: rawptr, done: proc(data: rawptr, answer: wb_debug.Terminal_Answer)) {
	env := environment(request.env)
	if request.external {
		run_in_external_terminal(request, env, data, done)
		return
	}
	p := wb_terminal.run_in_terminal(w, {
		title = request.title, args = request.args, cwd = request.cwd, env = env, shell_syntax = request.interpreted_by_shell, reveal = true,
	})
	defer base.promise_release(p)
	wait := wb.sh_new(Terminal_Wait)
	wait^ = {data, done}
	_ = base.promise_then(p, wait, proc(data: rawptr, result: wb_terminal.Run_In_Terminal_Result, err: base.Error) {
		wait := (^Terminal_Wait)(data)^
		free(data, wb.sh_heap())
		if info, failed := err.?; failed {
			wait.done(wait.data, {error = info.message if info.message != "" else "The terminal could not be started."})
			return
		}
		answer: wb_debug.Terminal_Answer
		if result.shell_pid > 0 do answer.shell_process_id = result.shell_pid
		wait.done(wait.data, answer)
	}, proc(data: rawptr) {
		wait := (^Terminal_Wait)(data)^
		free(data, wb.sh_heap())
		wait.done(wait.data, {error = "The terminal was closed."})
	})
}

@(private)
environment :: proc(env: []dap.Env_Var) -> []pty.Env_Var {
	out := make([]pty.Env_Var, len(env), context.temp_allocator)
	for v, i in env do out[i] = {v.name, v.value}
	return out
}

// ---- Tasks of the debugger

@(private = "file")
Task_Wait :: struct {
	data: rawptr,
	done: proc(data: rawptr, answer: wb_debug.Task_Answer),
}

@(private = "file")
run_task :: proc(w: ^wb.Workbench, request: wb_debug.Task_Request, data: rawptr, done: proc(data: rawptr, answer: wb_debug.Task_Answer)) {
	folder := base.uri_to_string(request.folder.uri, allocator = context.temp_allocator) if request.folder != nil else ""
	p := wb_terminal.tasks_run(w, folder, request.task)
	defer base.promise_release(p)
	wait := wb.sh_new(Task_Wait)
	wait^ = {data, done}
	_ = base.promise_then(p, wait, proc(data: rawptr, result: wb_terminal.Task_Result, err: base.Error) {
		wait := (^Task_Wait)(data)^
		free(data, wb.sh_heap())
		if info, failed := err.?; failed {
			if base.is_cancellation_error(err) do wait.done(wait.data, {outcome = .Cancelled})
			else do wait.done(wait.data, {outcome = .Failed_To_Start, message = info.message})
			return
		}
		switch {
		case result.cancelled: wait.done(wait.data, {outcome = .Cancelled})
		case !result.found: wait.done(wait.data, {outcome = .Not_Found})
		case result.failed_to_start: wait.done(wait.data, {outcome = .Failed_To_Start})
		case: wait.done(wait.data, {outcome = .Done, exit_code = result.exit_code})
		}
	}, proc(data: rawptr) {
		wait := (^Task_Wait)(data)^
		free(data, wb.sh_heap())
		wait.done(wait.data, {outcome = .Cancelled})
	})
}
