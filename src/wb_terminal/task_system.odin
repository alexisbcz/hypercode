// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/tasks/browser/{terminalTaskSystem,taskTerminalStatus}.ts (MIT)
// Runs tasks in terminals: dependencies first, then the variables, the terminal, the process, and its problems.
package wb_terminal

import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:platform"
import "hc:pty"
import wb "hc:workbench"

Task_Result :: struct {
	found:     bool, // false: there is no such task
	cancelled: bool, // by the user, its terminal was closed, or it could not be prepared; the user was told
	failed_to_start: bool, // no process; exit_code is -1
	exit_code: Maybe(int), // nil: a background task that is ready but still runs, or a task that never started
	errors:    int, // problems that the matchers found
	warnings:  int,
}

@(private)
Task_Terminal :: struct {
	instance: int,
	key:      string, // of the last task, owned
	panel:    Task_Panel,
	group:    string, // owned
}

@(private)
Task_Run :: struct {
	id:         int,
	ts:         ^Tasks,
	task:       ^Task, // its set is retained
	instance:   int,
	collector:  ^Collector,
	ready:      ^base.Promise(Task_Result), // settles when others may go on
	restart:    bool, // after it ended
	ended:      bool,
	exit_code:  Maybe(int),
	no_process: bool, // it could not start
	is_active:  bool, // a background task: between begin and end
	started_at: time.Tick,
}

@(private)
Kept_Values :: struct {
	key:    string, // owned
	values: ^base.Promise(Resolved_Variables),
}

@(private)
Tasks :: struct {
	t:           ^Terminals,
	set:         ^Task_Set, // the newest; nil before the first use
	loaded_at:   time.Tick,
	loading:     ^base.Promise(^Task_Set),
	is_stale:    bool,
	runs:        [dynamic]^Task_Run,
	next_run:    int,
	terminals:   [dynamic]Task_Terminal,
	kept:        [dynamic]Kept_Values, // of tasks with reevaluateOnRerun = false
	last_key:    string, // owned
	recent:      [dynamic]string, // keys, the newest first; owned
	told:        string, // the last problems of the files that were shown, owned
	status:      ^wb.Status_Bar_Item,
	asked_auto:  bool,
	log:         strings.Builder,
	destroyed:   bool,
	store:       base.Disposable_Store,
}

@(private = "file")
Execution :: struct {
	refs:   int,
	window: int,
	shared: map[string]^base.Promise(Task_Result), // tasks that more than one other needs run once
}

@(private = "file")
Step :: struct {
	x:       ^Execution,
	task:    ^Task, // its set is retained
	out:     ^base.Promise(Task_Result),
	pending: int,
	next:    int, // dependency
	failed:  Maybe(int),
	no_process: bool, // of a dependency
	stopped: bool,
}

@(private)
tasks_in :: proc(window: int) -> ^Tasks {
	w := wb.application_get_window(window)
	if w == nil do return nil
	t := terminals_of(w)
	if t == nil || t.tasks == nil || t.tasks.destroyed do return nil
	return t.tasks
}

@(private)
tasks_running_count :: proc(ts: ^Tasks) -> int {return len(ts.runs) if ts != nil else 0}

@(private)
tasks_log :: proc(ts: ^Tasks, format: string, args: ..any) {
	fmt.sbprintfln(&ts.log, format, ..args)
	if strings.builder_len(ts.log) > 1 << 20 do strings.builder_reset(&ts.log)
}

// ---------------------------------------------------------------------------------------------------------------------
// Order

// Runs a task after the tasks that it depends on. The caller owns the promise. The workspace must be trusted.
@(private)
task_execute :: proc(ts: ^Tasks, task: ^Task) -> ^base.Promise(Task_Result) {
	// The setting that allows terminals in an untrusted workspace is not for tasks
	if !wb.workspace_is_trusted(ts.t.w) do return base.promise_resolved(Task_Result{found = true, cancelled = true})
	x := wb.sh_new(Execution)
	x.refs, x.window = 1, ts.t.w.id
	x.shared.allocator = wb.sh_heap()
	defer execution_release(x)
	wb.sh_assign(&ts.last_key, task.key)
	remember_recent(ts, task.key)
	return step_start(x, ts, task)
}

@(private = "file")
execution_release :: proc(x: ^Execution) {
	x.refs -= 1
	if x.refs > 0 do return
	for key, p in x.shared {
		wb.sh_drop(key)
		base.promise_release(p)
	}
	delete(x.shared)
	free(x, wb.sh_heap())
}

@(private = "file")
step_start :: proc(x: ^Execution, ts: ^Tasks, task: ^Task) -> ^base.Promise(Task_Result) {
	if p, ok := x.shared[task.key]; ok do return base.promise_retain(p)
	s := wb.sh_new(Step)
	s.x, s.task = x, task
	x.refs += 1
	task_set_retain(task.set)
	s.out = base.promise_create(Task_Result)
	x.shared[wb.sh_clone(task.key)] = base.promise_retain(s.out)
	out := base.promise_retain(s.out)
	if task.in_sequence do step_next(s)
	else {
		s.pending = 1 // until all have started
		for i in 0 ..< len(task.depends) do step_depend(s, i)
		s.pending -= 1
		if s.pending == 0 do step_dependencies_done(s)
	}
	return out
}

@(private = "file")
step_end :: proc(s: ^Step, result: Task_Result) {
	base.promise_resolve(s.out, result)
	base.promise_release(s.out)
	task_set_release(s.task.set)
	execution_release(s.x)
	free(s, wb.sh_heap())
}

@(private = "file")
step_next :: proc(s: ^Step) {
	if s.next >= len(s.task.depends) || s.failed != nil || s.stopped {
		step_dependencies_done(s)
		return
	}
	s.pending = 1
	s.next += 1
	step_depend(s, s.next - 1)
}

@(private)
find_dependency :: proc(set: ^Task_Set, from: ^Task, d: Dependency) -> ^Task {
	fits :: proc(t: ^Task, d: Dependency) -> bool {
		if d.definition != nil do return same_definition(t.definition, d.definition)
		return t.label == d.label
	}
	for t in set.tasks do if t.folder == from.folder && fits(t, d) do return t
	for t in set.tasks do if fits(t, d) do return t
	return nil
}

// Whether `task` is `other` or waits for it, directly or not.
@(private = "file")
needs :: proc(set: ^Task_Set, task, other: ^Task, seen: ^[dynamic]^Task) -> bool {
	if task == other do return true
	for t in seen do if t == task do return false
	append(seen, task)
	for d in task.depends do if next := find_dependency(set, task, d); next != nil && needs(set, next, other, seen) do return true
	return false
}

@(private = "file")
step_depend :: proc(s: ^Step, index: int) {
	ts := tasks_in(s.x.window)
	if !s.task.in_sequence do s.pending += 1
	d := s.task.depends[index]
	p: ^base.Promise(Task_Result)
	if ts == nil do p = base.promise_resolved(Task_Result{cancelled = true})
	else {
		task := find_dependency(s.task.set, s.task, d)
		seen := make([dynamic]^Task, context.temp_allocator)
		cycle := task != nil && needs(s.task.set, task, s.task, &seen)
		if task == nil || cycle {
			name := d.label if d.label != "" else base.js_value_stringify(d.definition, allocator = context.temp_allocator)
			message := fmt.tprintf("The dependency cycle of the task '%s' ends at '%s'.", s.task.label, name) if cycle else fmt.tprintf("Couldn't resolve dependent task '%s' of the task '%s'.", name, s.task.label)
			platform.notification_service_error(ts.t.w.services.notification, message)
			tasks_log(ts, "%s", message)
			p = base.promise_resolved(Task_Result{cancelled = true})
		} else if run := active_run(ts, task.key); run != nil do p = base.promise_retain(run.ready)
		else do p = step_start(s.x, ts, task)
	}
	defer base.promise_release(p)
	_ = base.promise_then(p, s, proc(data: rawptr, result: Task_Result, err: base.Error) {
		s := (^Step)(data)
		if err != nil || result.cancelled do s.stopped = true
		if code, ok := result.exit_code.?; ok && code != 0 && s.failed == nil do s.failed, s.no_process = code, result.failed_to_start
		dependency_done(s)
	}, proc(data: rawptr) {
		s := (^Step)(data)
		s.stopped = true
		dependency_done(s)
	})
}

@(private = "file")
dependency_done :: proc(s: ^Step) {
	s.pending -= 1
	if s.pending > 0 do return
	if s.task.in_sequence do step_next(s)
	else do step_dependencies_done(s)
}

@(private = "file")
step_dependencies_done :: proc(s: ^Step) {
	if s.stopped || s.failed != nil {
		step_end(s, {found = true, cancelled = s.stopped, failed_to_start = s.no_process, exit_code = s.failed})
		return
	}
	ts := tasks_in(s.x.window)
	if ts != nil && !wb.workspace_is_trusted(ts.t.w) do ts = nil
	if ts == nil || s.task.launch == nil {
		step_end(s, {found = true, cancelled = ts == nil, exit_code = 0})
		return
	}
	resolve_and_start(s, ts)
}

// ---------------------------------------------------------------------------------------------------------------------
// Start

@(private)
active_run :: proc(ts: ^Tasks, key: string) -> ^Task_Run {
	for r in ts.runs do if r.task.key == key do return r
	return nil
}

@(private = "file")
resolve_and_start :: proc(s: ^Step, ts: ^Tasks) {
	w := ts.t.w
	p: ^base.Promise(Resolved_Variables)
	if !s.task.reevaluate do for kept in ts.kept do if kept.key == s.task.key do p = base.promise_retain(kept.values)
	if p == nil {
		folder := task_folder(w, s.task)
		if folder == nil do folder = active_folder(w)
		cwd, _ := variables_text({w = w, folder = folder}, js_text(s.task.launch, "cwd"))
		p = variables_resolve(w, folder, s.task.launch, s.task.inputs, cwd)
		if !s.task.reevaluate do append(&ts.kept, Kept_Values{wb.sh_clone(s.task.key), base.promise_retain(p)})
	}
	defer base.promise_release(p)
	_ = base.promise_then(p, s, proc(data: rawptr, resolved: Resolved_Variables, err: base.Error) {
		s := (^Step)(data)
		ts := tasks_in(s.x.window)
		launch, ok := resolved.value.(^base.Js_Object)
		if ts == nil || err != nil || resolved.cancelled || !ok || !wb.workspace_is_trusted(ts.t.w) {
			if ts != nil {
				// Ask again the next time
				for kept, i in ts.kept do if kept.key == s.task.key {
					wb.sh_drop(kept.key)
					base.promise_release(kept.values)
					unordered_remove(&ts.kept, i)
					break
				}
				if err != nil {
					platform.notification_service_error(ts.t.w.services.notification, base.get_error_message(err))
					tasks_log(ts, "%s: %s", s.task.label, base.get_error_message(err))
				}
			}
			step_end(s, {found = true, cancelled = true})
			return
		}
		ready := run_start(ts, s.task, launch)
		_ = base.promise_then(ready, s, proc(data: rawptr, result: Task_Result, _: base.Error) {step_end((^Step)(data), result)}, proc(data: rawptr) {step_end((^Step)(data), {found = true, cancelled = true})})
		base.promise_release(ready)
	}, proc(data: rawptr) {step_end((^Step)(data), {found = true, cancelled = true})})
}

@(private = "file")
pack :: proc(ts: ^Tasks, run: int) -> rawptr {return rawptr(uintptr(u64(ts.t.w.id) << 32 | u64(u32(run))))}

@(private = "file")
run_of :: proc(data: rawptr) -> ^Task_Run {
	word := u64(uintptr(data))
	ts := tasks_in(int(word >> 32))
	if ts != nil do for r in ts.runs do if r.id == int(u32(word)) do return r
	return nil
}

// The parts of a shell line: a string, or {value, quoting}.
@(private = "file")
part_text :: proc(value: base.Js_Value) -> (text, quoting: string) {
	#partial switch v in value {
	case string: return v, ""
	case ^base.Js_Object:
		text = js_text(v, "value")
		if text == "" do text = strings.join(js_strings(base.js_object_get(v, "value")), " ", context.temp_allocator)
		quoting = js_text(v, "quoting")
		return text, quoting if quoting != "" else "strong"
	case ^base.Js_Array: return strings.join(js_strings(value), " ", context.temp_allocator), ""
	case f64, bool: return base.js_value_stringify(value, allocator = context.temp_allocator), ""
	}
	return
}

@(private = "file")
needs_quotes :: proc(text: string) -> bool {
	if len(text) >= 2 && (text[0] == '\'' || text[0] == '"') && text[len(text) - 1] == text[0] do return false
	quote: u8
	for i := 0; i < len(text); i += 1 {
		switch {
		case text[i] == '\\': i += 1
		case quote != 0: if text[i] == quote do quote = 0
		case text[i] == '\'' || text[i] == '"': quote = text[i]
		case text[i] == ' ': return true
		}
	}
	return false
}

@(private = "file")
quote_part :: proc(value: base.Js_Value, shell: string) -> string {
	text, quoting := part_text(value)
	when ODIN_OS == .Windows do if kind := shell_kind(shell); kind != .Posix {
		if quoting == "" {
			if !strings.contains(text, " ") || !needs_quotes(strings.trim_right(text, "\\")) && strings.contains_any(text, "'\"") do return text
			quoting = "strong"
		}
		if kind == .Cmd do return cmd_quote(text)
		if quoting == "weak" do return strings.concatenate({"\"", text, "\""}, context.temp_allocator)
		return power_shell_quote(text)
	}
	if quoting == "" {
		if !needs_quotes(text) do return text
		quoting = "strong"
	}
	switch quoting {
	case "escape":
		b := strings.builder_make(context.temp_allocator)
		for i in 0 ..< len(text) {
			if text[i] == ' ' || text[i] == '"' || text[i] == '\'' do strings.write_byte(&b, '\\')
			strings.write_byte(&b, text[i])
		}
		return strings.to_string(b)
	case "weak": return strings.concatenate({"\"", text, "\""}, context.temp_allocator)
	}
	inner, _ := strings.replace_all(text, "'", "'\\''", context.temp_allocator)
	return strings.concatenate({"'", inner, "'"}, context.temp_allocator)
}

// The line for the shell. A command without arguments is shell code and stays as it is.
@(private)
shell_command_line :: proc(command: base.Js_Value, args: []base.Js_Value, shell := "") -> string {
	text, quoting := part_text(command)
	if len(args) == 0 && quoting == "" do return text
	parts := make([dynamic]string, context.temp_allocator)
	append(&parts, quote_part(command, shell))
	// PowerShell takes a text in quotes for a value, not for a program
	when ODIN_OS == .Windows do if shell_kind(shell) == .Power_Shell && (strings.has_prefix(parts[0], "'") || strings.has_prefix(parts[0], "\"")) do inject_at(&parts, 0, "&")
	for a in args do append(&parts, quote_part(a, shell))
	return strings.join(parts[:], " ", context.temp_allocator)
}

@(private = "file")
run_start :: proc(ts: ^Tasks, task: ^Task, values: ^base.Js_Object) -> ^base.Promise(Task_Result) {
	t := ts.t
	w := t.w
	folder := task_folder(w, task)
	command := base.js_object_get(values, "command")
	args := js_items(values, "args")
	cwd := js_text(values, "cwd")
	root := folder if folder != nil else active_folder(w)
	base_folder := base.uri_fs_path(root.uri, context.temp_allocator) if root != nil else pty.home_directory(context.temp_allocator)
	if cwd == "" do cwd = base_folder
	else if !base.path_is_absolute(cwd) do cwd = base.path_join(base_folder, cwd, allocator = context.temp_allocator)

	launch: Launch
	line := ""
	if task.is_shell {
		if shell := js_text(values, "shell"); shell != "" {
			launch.shell = shell
			launch.args = js_strings(base.js_object_get(values, "shellArgs"))
		} else {
			launch = automation_launch(t)
			if launch.shell == "" do launch.shell = pty.default_shell(context.temp_allocator)
		}
		line = shell_command_line(command, args, base.path_basename(launch.shell))
		shell_args := make([dynamic]string, context.temp_allocator)
		append(&shell_args, ..launch.args)
		dash := "-Command" if strings.contains(base.path_basename(launch.shell), "pwsh") else "-c"
		when ODIN_OS == .Windows do switch shell_kind(base.path_basename(launch.shell)) {
		case .Power_Shell: dash = "-Command"
		case .Cmd:
			dash = "/c"
			if !contains_string(shell_args[:], "/d") do append(&shell_args, "/d")
		case .Posix: if strings.equal_fold(base.path_basename(launch.shell), "wsl.exe") do append(&shell_args, "-e", "sh")
		}
		if !contains_string(shell_args[:], dash) do append(&shell_args, dash)
		append(&shell_args, line)
		launch.args = shell_args[:]
	} else {
		launch.shell, _ = part_text(command)
		list := make([dynamic]string, context.temp_allocator)
		for a in args {
			text, _ := part_text(a)
			append(&list, text)
		}
		launch.args = list[:]
		line = strings.join({launch.shell, strings.join(list[:], " ", context.temp_allocator)}, " " if len(list) > 0 else "", context.temp_allocator)
	}
	env := make([dynamic]pty.Env_Var, context.temp_allocator)
	append(&env, ..launch.env)
	if o := js_object(values, "env"); o != nil {
		cursor: base.Js_Map_Cursor
		for {
			name, value := base.js_map_next(&o.props, &cursor) or_break
			#partial switch v in value {
			case string: append(&env, pty.Env_Var{name, v})
			case base.Js_Null: append(&env, pty.Env_Var{name, nil})
			case f64, bool: append(&env, pty.Env_Var{name, base.js_value_stringify(v, allocator = context.temp_allocator)})
			}
		}
	}
	launch.env = env[:]
	launch.name, launch.cwd, launch.kind, launch.transient, launch.no_shell_integration = task.label, cwd, .Task, true, true
	launch.profile = ""
	launch.icon, launch.color = task.icon if task.icon != "" else "tools", task.color
	shows := task.presentation
	launch.wait_on_exit = .No if shows.close else .Key if shows.panel == .New else .Reuse if shows.show_reuse_message else .Silent

	ts.next_run += 1
	run := wb.sh_new(Task_Run)
	run.id, run.ts, run.task, run.started_at = ts.next_run, ts, task, time.tick_now()
	task_set_retain(task.set)
	run.ready = base.promise_create(Task_Result)
	ready := base.promise_retain(run.ready)
	run.collector = collector_create(w, task.matchers, root, cwd, task.is_background, pack(ts, run.id), collector_event)
	append(&ts.runs, run)
	launch.hook = {
		data = pack(ts, run.id),
		on_start = proc(data: rawptr, i: ^Instance, _: int) {
			if run := run_of(data); run != nil do collector_start(run.collector)
		},
		on_output = proc(data: rawptr, i: ^Instance, bytes: []u8) {
			if run := run_of(data); run != nil do collector_feed(run.collector, bytes)
		},
		on_exit = proc(data: rawptr, i: ^Instance, code, signal: int) {
			run := run_of(data)
			if run == nil do return
			run.exit_code = 128 + signal if signal != 0 && code == 0 else code
			collector_finish(run.collector)
		},
		on_failure = proc(data: rawptr, i: ^Instance, message: string) {
			run := run_of(data)
			if run == nil do return
			tasks_log(run.ts, "%s: %s", run.task.label, message)
			run.exit_code, run.no_process = -1, true
			run_end(run, false)
		},
		on_dispose = proc(data: rawptr, i: ^Instance) {
			// After the exit only the last problems are missing
			if run := run_of(data); run != nil && run.exit_code == nil do run_end(run, true)
		},
	}

	reused := idle_terminal(ts, task)
	b := strings.builder_make(context.temp_allocator)
	if reused != nil && shows.clear do strings.write_string(&b, "\x1b[2J\x1b[3J\x1b[H")
	if shows.echo {
		text := fmt.tprintf("Executing task in folder %s: %s", folder.name, line) if folder != nil && len(w.workspace.folders) > 1 else fmt.tprintf("Executing task: %s", line)
		strings.write_string(&b, message_line(text, reused == nil || shows.clear))
		strings.write_string(&b, "\r\n")
	}
	launch.initial_text = strings.to_string(b)
	run_id := run.id
	tasks_log(ts, "%s: %s (in %s)", task.label, line, cwd)

	i := reused
	if i != nil {
		wb.sh_assign(&i.static_title, "")
		run.instance = i.id
		remember_terminal(ts, i.id, task)
		instance_restart(i, &launch, keep_contents = true)
	} else {
		parent := group_terminal(ts, shows.group)
		i = terminal_create(w, launch, .Split if parent != nil else .Panel, parent)
		if i != nil {
			run.instance = i.id
			remember_terminal(ts, i.id, task)
		}
	}
	if i == nil {
		run_end(run, true)
		return ready
	}
	// A process that could not start has ended the run already
	still_runs := false
	for r in ts.runs do if r.id == run_id do still_runs = true
	if still_runs do status_set(i, {id = "task_terminal_status", icon = {id = "loading~spin"}, severity = .Info, tooltip = "Task is running"})
	if shows.reveal == .Always do instance_show(i, shows.focus)
	else if shows.focus && shows.reveal != .Never do instance_show(i, true)
	tasks_changed(ts)
	return ready
}

// ---------------------------------------------------------------------------------------------------------------------
// Terminals

@(private = "file")
remember_terminal :: proc(ts: ^Tasks, id: int, task: ^Task) {
	for &x in ts.terminals do if x.instance == id {
		wb.sh_assign(&x.key, task.key)
		wb.sh_assign(&x.group, task.presentation.group)
		x.panel = task.presentation.panel
		return
	}
	append(&ts.terminals, Task_Terminal{id, wb.sh_clone(task.key), task.presentation.panel, wb.sh_clone(task.presentation.group)})
}

@(private)
tasks_terminal_closed :: proc(ts: ^Tasks, id: int) {
	for x, i in ts.terminals do if x.instance == id {
		wb.sh_drop(x.key)
		wb.sh_drop(x.group)
		ordered_remove(&ts.terminals, i)
		return
	}
}

// One whose process ended and that waits: that of the same task first, then any that tasks share.
@(private = "file")
idle_terminal :: proc(ts: ^Tasks, task: ^Task) -> ^Instance {
	if task.presentation.panel == .New do return nil
	idle :: proc(ts: ^Tasks, x: Task_Terminal) -> ^Instance {
		i := instance_from_id(ts.t, x.instance)
		if i == nil || !i.exited || i.session == nil || i.launch.wait_on_exit != .Reuse && i.launch.wait_on_exit != .Silent do return nil
		for r in ts.runs do if r.instance == x.instance do return nil
		return i
	}
	for x in ts.terminals do if x.key == task.key && x.panel == task.presentation.panel {
		if i := idle(ts, x); i != nil do return i
	}
	if task.presentation.panel != .Shared do return nil
	for x in ts.terminals do if x.panel == .Shared && x.group == task.presentation.group {
		if i := idle(ts, x); i != nil do return i
	}
	return nil
}

@(private = "file")
group_terminal :: proc(ts: ^Tasks, group: string) -> ^Instance {
	if group == "" do return nil
	#reverse for x in ts.terminals do if x.group == group {
		if i := instance_from_id(ts.t, x.instance); i != nil && i.group != nil do return i
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// End

@(private = "file")
collector_event :: proc(data: rawptr, event: Collector_Event) {
	run := run_of(data)
	if run == nil do return
	ts := run.ts
	i := instance_from_id(ts.t, run.instance)
	c := run.collector
	switch event {
	case .Active:
		run.is_active = true
		if i != nil do status_set(i, {id = "task_terminal_status", icon = {id = "loading~spin"}, severity = .Info, tooltip = "Task is running"})
	case .Inactive:
		run.is_active = false
		if i != nil do show_status(i, c, 0, "Task is waiting for changes")
		reveal_result(run, i)
		// Whoever waits for a background task goes on now
		if !base.promise_is_settled(run.ready) do base.promise_resolve(run.ready, Task_Result{found = true, errors = c.errors, warnings = c.warnings})
	case .Done:
		run_end(run, false)
	}
	tasks_changed(ts)
}

@(private = "file")
show_status :: proc(i: ^Instance, c: ^Collector, code: int, fine: string) {
	switch {
	case c.errors > 0 || code != 0:
		status_set(i, {id = "task_terminal_status", icon = base.CODICON_ERROR, severity = .Error, tooltip = "Task has errors" if c.errors > 0 else fmt.tprintf("Task failed with exit code %d", code)})
	case c.warnings > 0: status_set(i, {id = "task_terminal_status", icon = base.CODICON_WARNING, severity = .Warning, tooltip = "Task has warnings"})
	case c.infos > 0: status_set(i, {id = "task_terminal_status", icon = base.CODICON_INFO, severity = .Info, tooltip = "Task has infos"})
	case: status_set(i, {id = "task_terminal_status", icon = base.CODICON_CHECK, severity = .Info, tooltip = fine})
	}
}

@(private = "file")
reveal_result :: proc(run: ^Task_Run, i: ^Instance) {
	c := run.collector
	code := run.exit_code.? or_else 0
	shows := run.task.presentation
	problems := c.errors + c.warnings + c.infos
	if shows.reveal_problems == .Always || shows.reveal_problems == .On_Problem && problems > 0 {
		wb.views_open_view(run.ts.t.w, "workbench.panel.markers.view", run.task.presentation.focus)
	} else if i != nil && !i.disposed && shows.reveal == .Silent && (c.errors > 0 || code != 0 && problems == 0) do instance_show(i, false)
}

@(private = "file")
run_end :: proc(run: ^Task_Run, cancelled: bool) {
	if run.ended do return
	run.ended = true
	ts := run.ts
	c := run.collector
	i := instance_from_id(ts.t, run.instance)
	code, has_code := run.exit_code.?
	if !cancelled {
		if i != nil do show_status(i, c, code, "Task succeeded")
		reveal_result(run, i)
	}
	if has_code do tasks_log(ts, "%s: ended with exit code %d after %v", run.task.label, code, time.duration_round(time.tick_since(run.started_at), time.Millisecond))
	else do tasks_log(ts, "%s: terminated", run.task.label)
	for r, index in ts.runs do if r == run {
		ordered_remove(&ts.runs, index)
		break
	}
	result := Task_Result{found = true, cancelled = cancelled, failed_to_start = run.no_process, exit_code = run.exit_code, errors = c.errors, warnings = c.warnings}
	restart := run.restart && !ts.t.closing && !ts.destroyed
	if !base.promise_is_settled(run.ready) do base.promise_resolve(run.ready, result)
	base.promise_release(run.ready)
	if restart {
		// The terminal has to be gone first
		Again :: struct {
			window: int,
			task:   ^Task,
		}
		again := wb.sh_new(Again)
		task_set_retain(run.task.set)
		again^ = {ts.t.w.id, run.task}
		base.set_timeout(0, again, proc(data: rawptr) {
			again := (^Again)(data)
			if tasks := tasks_in(again.window); tasks != nil do base.promise_release(task_execute(tasks, again.task))
			task_set_release(again.task.set)
			free(again, wb.sh_heap())
		})
	}
	collector_destroy(c)
	task_set_release(run.task.set)
	free(run, wb.sh_heap())
	tasks_changed(ts)
}

// The window closes: whoever waits for a task gets an answer.
@(private)
runs_cancel_all :: proc(ts: ^Tasks) {
	for len(ts.runs) > 0 do run_end(ts.runs[len(ts.runs) - 1], true)
}

// Ends a running task and closes its terminal.
@(private)
run_terminate :: proc(run: ^Task_Run, restart := false) {
	run.restart = restart
	if i := instance_from_id(run.ts.t, run.instance); i != nil do instance_dispose(i)
	else do run_end(run, true)
}
