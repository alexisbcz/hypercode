// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{debugTaskRunner,debugSession}.ts (MIT).
// What this package needs from the terminal and the tasks, which it does not import. The application connects them at startup.
package wb_debug

import "hc:base"
import "hc:dap"
import "hc:platform"
import wb "hc:workbench"

// A program that an adapter wants to run in a terminal. Everything is borrowed for the call. The workspace is trusted.
Terminal_Request :: struct {
	session_id:           string, // terminals of one session may be used again once their program has ended
	title:                string,
	cwd:                  string, // absolute, or "" for the folder of the window
	args:                 []string, // args[0] is the program
	env:                  []dap.Env_Var, // on top of that of the terminal; nil removes
	external:             bool, // in Terminal.app instead of the panel
	interpreted_by_shell: bool, // pass the arguments unquoted
}

Terminal_Answer :: struct {
	process_id:       Maybe(int),
	shell_process_id: Maybe(int),
	error:            string, // not "" = the program was not started; borrowed
}

Task_Request :: struct {
	folder: ^platform.Workspace_Folder, // nil = the workspace
	task:   base.Js_Value, // its label, or an object that identifies it. Borrowed
}

Task_Outcome :: enum u8 {
	Done, // ended, or a background task that is ready
	Not_Found,
	Cancelled,
	Failed_To_Start,
}

Task_Answer :: struct {
	outcome:   Task_Outcome,
	exit_code: Maybe(int), // nil for a background task
	message:   string, // of a failure; borrowed
}

// Each `done` runs exactly once, now or later.
Hooks :: struct {
	run_in_terminal: proc(w: ^wb.Workbench, request: Terminal_Request, data: rawptr, done: proc(data: rawptr, answer: Terminal_Answer)),
	session_ended:   proc(w: ^wb.Workbench, session_id: string), // optional
	run_task:        proc(w: ^wb.Workbench, request: Task_Request, data: rawptr, done: proc(data: rawptr, answer: Task_Answer)),
}

@(private)
hooks: Hooks

set_hooks :: proc(h: Hooks) {hooks = h}
