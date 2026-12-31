// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{debugService,debugTaskRunner}.ts (MIT).
// Starting, restarting and ending sessions, and what has the focus. Nothing here runs in a workspace that the user does not trust: every
// start asks for the trust first, and losing it ends what runs.
package wb_debug

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dap"
import "hc:dom"
import ec "hc:editor_common"
import "hc:gfx"
import "hc:platform"
import wb "hc:workbench"

@(private)
notify :: proc(w: ^wb.Workbench, severity: base.Severity, text: string) {
	if w.services.notification == nil do return
	#partial switch severity {
	case .Error: platform.notification_service_error(w.services.notification, text)
	case .Warning: platform.notification_service_warn(w.services.notification, text)
	case: platform.notification_service_info(w.services.notification, text)
	}
}

// What to start. Every member is owned by the job that runs it.
@(private)
Start_Request :: struct {
	folder:        string, // of the launch, "" = that of the user
	name:          string, // of a configuration or compound; "" with `config`
	config:        ^base.Js_Object, // in place of a name
	no_debug:      bool,
	by_user:       bool, // ask before a second session of the same configuration starts
	restart_data:  base.Js_Value, // from the adapter
	compound:      ^Compound,
	skip_save:     bool,
	child:         bool, // of an adapter: nothing is replaced in it
	parent:        Handle,
}

@(private)
request_clone :: proc(r: Start_Request, allocator: runtime.Allocator) -> Start_Request {
	out := r
	out.folder, out.name = strings.clone(r.folder, allocator), strings.clone(r.name, allocator)
	if r.config != nil do out.config = base.js_value_clone(r.config, allocator).(^base.Js_Object)
	out.restart_data = base.js_value_clone(r.restart_data, allocator)
	return out
}

@(private = "file")
Job :: struct {
	d:          Handle,
	token:      int,
	arena:      mem.Dynamic_Arena,
	r:          Start_Request, // in the arena
	config:     ^base.Js_Object, // resolved step by step; in the arena
	original:   ^base.Js_Object,
	inputs:     base.Js_Value,
	compound:   ^base.Js_Object,
	session:    Handle,
	counted:    bool, // in d.starting
	step:       proc(j: ^Job, d: ^Debug), // after a task
	fallback:   bool, // nothing was configured: the active file
}

@(private = "file")
job_allocator :: proc(j: ^Job) -> runtime.Allocator {return mem.dynamic_arena_allocator(&j.arena)}

@(private = "file")
job_end :: proc(j: ^Job) {
	if d := get_debug(j.d); d != nil && j.counted {
		d.starting -= 1
		update_keys(d)
		changed(d, {.State})
	}
	compound_release(j.r.compound)
	mem.dynamic_arena_destroy(&j.arena)
	free(j, heap())
}

// The window of a job that is still wanted; ends it otherwise.
@(private = "file")
job_debug :: proc(j: ^Job) -> ^Debug {
	d := get_debug(j.d)
	if d == nil || j.token != d.start_token || !wb.workspace_is_trusted(d.w) {
		job_end(j)
		return nil
	}
	return d
}

@(private = "file")
fail :: proc(j: ^Job, message: string, offer_file := true) {
	d := get_debug(j.d)
	if d != nil do show_problem(d, message, launch_by_folder(d, j.r.folder) if offer_file && !j.fallback else nil, j.r.name)
	job_end(j)
}

@(private)
launch_by_folder :: proc(d: ^Debug, folder: string) -> ^Launch {
	for l in d.launches do if l.folder == folder do return l
	return nil
}

// An error in a dialog. With a launch there is a button that opens its file.
@(private)
show_problem :: proc(d: ^Debug, message: string, l: ^Launch = nil, name := "") {
	Problem :: struct {
		d:            Handle,
		folder, name: string,
	}
	if l == nil {
		p := d.w.services.dialog.prompt(d.w.services.dialog.data, {type = .Error, message = clipped(message, 3000), buttons = {}, cancel_button = "OK"})
		base.promise_release(p)
		return
	}
	problem := wb.sh_new(Problem)
	problem^ = {d.handle, wb.sh_clone(l.folder), wb.sh_clone(name)}
	p := d.w.services.dialog.prompt(d.w.services.dialog.data, {
		type = .Error, message = clipped(message, 3000), cancel_button = true,
		buttons = {{label = "Open 'launch.json'" if l.folder != "" else "Open User Settings", data = problem, run = proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
			return base.promise_resolved(base.Js_Value(true))
		}}},
	})
	defer base.promise_release(p)
	_ = wb.sh_then(p, problem, proc(data: rawptr, value: platform.Prompt_Result, err: base.Error) {
		problem := (^Problem)(data)
		d := get_debug(problem.d)
		if d != nil && err == nil && value.result == base.Js_Value(true) do open_launch_file(d, launch_by_folder(d, problem.folder), problem.name)
	}, proc(data: rawptr) {
		problem := (^Problem)(data)
		wb.sh_drop(problem.folder)
		wb.sh_drop(problem.name)
		free(problem, heap())
	})
}

// ---- Starting

// Starts a configuration, or the chosen one. The request is borrowed.
@(private)
start_debugging :: proc(d: ^Debug, request: Start_Request) {
	if d.closing do return
	h := heap()
	j := wb.sh_new(Job)
	mem.dynamic_arena_init(&j.arena, h, h)
	j.d, j.token = d.handle, d.start_token
	j.r = request_clone(request, job_allocator(j))
	if j.r.compound != nil do j.r.compound.refs += 1
	p := wb.workspace_request_trust(d.w, "Running executes build tasks and program code from your workspace." if request.no_debug else "Debugging executes build tasks and program code from your workspace.")
	defer base.promise_release(p)
	_ = base.promise_then(p, j, proc(data: rawptr, trusted: bool, err: base.Error) {
		j := (^Job)(data)
		d := get_debug(j.d)
		if !trusted || err != nil || d == nil {
			job_end(j)
			return
		}
		j.token = d.start_token
		d.starting += 1
		j.counted = true
		d.had_debugged = true
		update_keys(d)
		changed(d, {.State})
		job_save(j)
	}, proc(data: rawptr) {job_end((^Job)(data))})
}

@(private = "file")
job_save :: proc(j: ^Job) {
	d := job_debug(j)
	if d == nil do return
	mode := wb.sh_string(d.w, "debug.saveBeforeStart", "allEditorsInActiveGroup")
	if j.r.skip_save || mode == "none" || d.w.editors.save_all == nil {
		job_environment(j)
		return
	}
	p := d.w.editors.save_all(d.w.editors.data, mode == "allEditorsInActiveGroup")
	defer base.promise_release(p)
	_ = base.promise_then(p, j, proc(data: rawptr, _: bool, _: base.Error) {job_environment((^Job)(data))}, proc(data: rawptr) {job_end((^Job)(data))})
}

@(private = "file")
job_environment :: proc(j: ^Job) {
	d := job_debug(j)
	if d == nil do return
	if len(d.environment) > 0 {
		job_configuration(j)
		return
	}
	p := wb.application_shell_environment()
	defer base.promise_release(p)
	_ = base.promise_then(p, j, proc(data: rawptr, environment: []string, err: base.Error) {
		j := (^Job)(data)
		if d := get_debug(j.d); d != nil && len(d.environment) == 0 {
			source := environment
			if err != nil || len(source) == 0 do source = os.environ(context.temp_allocator) or_else nil
			d.environment = make([]string, len(source), heap())
			for entry, i in source do d.environment[i] = wb.sh_clone(entry)
		}
		job_configuration(j)
	}, proc(data: rawptr) {job_end((^Job)(data))})
}

@(private = "file")
job_configuration :: proc(j: ^Job) {
	d := job_debug(j)
	if d == nil do return
	launches_reload(d)
	a := job_allocator(j)
	if j.r.config != nil {
		j.config = config_for_platform(j.r.config, a)
		job_variables(j)
		return
	}
	l := launch_by_folder(d, j.r.folder)
	name := j.r.name
	if name == "" {
		l, name = selected_launch(d), d.selected_name
		if l != nil do j.r.folder, j.r.name = strings.clone(l.folder, a), strings.clone(name, a)
	}
	if name == "" {
		job_active_file(j)
		return
	}
	entry, found := launch_entry(l, name)
	if !found {
		fail(j, fmt.tprintf("Configuration '%s' is missing in 'launch.json'.", name))
		return
	}
	if l.config != nil do j.inputs = base.js_value_clone(base.js_object_get(l.config, "inputs"), a)
	if entry.compound {
		j.compound = base.js_value_clone(entry.object, a).(^base.Js_Object)
		run_task(j, d, base.js_object_get(j.compound, "preLaunchTask"), job_compound)
		return
	}
	j.config = config_for_platform(entry.object, a)
	base.js_object_set(j.config, "name", base.js_string(entry.name, a))
	job_variables(j)
}

// Without a configuration the active file runs, when its adapter can take one.
@(private = "file")
job_active_file :: proc(j: ^Job) {
	d := get_debug(j.d)
	j.fallback = true
	definition, known := adapter_of_editor(d)
	if !known {
		// The choice makes a file to fill in, so the job is over
		pick_adapter(d, "Select debugger", to_data(d.handle), proc(data: rawptr, definition: Adapter_Definition) {
			d := get_debug(to_handle(data))
			if d != nil do open_launch_file(d, selected_folder_launch(d), "", definition.type)
		})
		job_end(j)
		return
	}
	a := job_allocator(j)
	if definition.program == "" {
		if l := selected_folder_launch(d); l != nil {
			open_launch_file(d, l, "", definition.type)
			if l.exists do notify(d.w, .Info, "Fill in the program to debug in 'launch.json', then start again.")
			job_end(j)
			return
		}
		fail(j, "The active file can not be debugged. Open a folder and add a configuration with the program to debug.")
		return
	}
	configurations := base.json_parse(definition.initial, allocator = a)
	config, ok := configurations.(^base.Js_Object)
	if !ok {
		job_end(j)
		return
	}
	j.config = config
	job_variables(j)
}

@(private = "file")
job_compound :: proc(j: ^Job, d: ^Debug) {
	compound: ^Compound
	if js_flag(j.compound, "stopAll") {
		compound = wb.sh_new(Compound)
		compound^ = {refs = 1, stop_all = true}
	}
	defer compound_release(compound)
	own := js_text(j.compound, "name")
	requests := make([dynamic]Start_Request, context.temp_allocator)
	for item in js_items(j.compound, "configurations") {
		name, folder_name := "", ""
		#partial switch v in item {
		case string: name = v
		case ^base.Js_Object: name, folder_name = js_text(v, "name"), js_text(v, "folder")
		}
		if name == "" || name == own do continue
		matching := make([dynamic]^Launch, context.temp_allocator)
		for l in d.launches do if folder_name == "" || (l.folder != "" && l.name == folder_name) {
			if _, ok := launch_entry(l, name, false); ok do append(&matching, l)
		}
		chosen: ^Launch
		if len(matching) == 1 do chosen = matching[0]
		else do for l in matching do if folder_name == "" && l.folder == j.r.folder do chosen = l
		if chosen == nil {
			if folder_name != "" do fail(j, fmt.tprintf("Can not find folder with name '%s' for configuration '%s' in compound '%s'.", folder_name, name, own))
			else if len(matching) == 0 do fail(j, fmt.tprintf("Could not find launch configuration '%s' in the workspace.", name))
			else do fail(j, fmt.tprintf("There are multiple launch configurations '%s' in the workspace. Use folder name to qualify the configuration.", name))
			return
		}
		append(&requests, Start_Request{folder = chosen.folder, name = name, no_debug = j.r.no_debug, by_user = j.r.by_user, compound = compound, skip_save = true})
	}
	for r in requests do start_debugging(d, r)
	job_end(j)
}

@(private = "file")
job_variables :: proc(j: ^Job) {
	d := get_debug(j.d)
	a := job_allocator(j)
	j.original = base.js_value_clone(j.config, a).(^base.Js_Object)
	if j.r.no_debug || js_flag(j.config, "noDebug") do j.r.no_debug = true
	if js_text(j.config, "type") == "" {
		if definition, ok := adapter_of_editor(d); ok do base.js_object_set(j.config, "type", base.js_string(definition.type, a))
	}
	folder := launch_folder(launch_by_folder(d, j.r.folder))
	if folder == nil && j.fallback && len(d.w.workspace.folders) == 1 do folder = d.w.workspace.folders[0]
	p := variables_resolve(d.w, folder, j.config, j.inputs)
	defer base.promise_release(p)
	_ = base.promise_then(p, j, proc(data: rawptr, value: Resolved_Variables, err: base.Error) {
		j := (^Job)(data)
		d := job_debug(j)
		if d == nil do return
		if err != nil {
			fail(j, base.get_error_message(err))
			return
		}
		config, ok := value.value.(^base.Js_Object)
		if value.cancelled || !ok {
			job_end(j)
			return
		}
		j.config = base.js_value_clone(config, job_allocator(j)).(^base.Js_Object)
		job_check(j, d)
	}, proc(data: rawptr) {job_end((^Job)(data))})
}

@(private = "file")
job_check :: proc(j: ^Job, d: ^Debug) {
	request := js_text(j.config, "request")
	if request != "launch" && request != "attach" {
		if request == "" do fail(j, "Attribute 'request' is missing from the chosen debug configuration.")
		else do fail(j, fmt.tprintf("Attribute 'request' has an unsupported value '%s' in the chosen debug configuration.", request))
		return
	}
	type := js_text(j.config, "type")
	if type == "" {
		fail(j, "Missing property 'type' for the chosen launch configuration.")
		return
	}
	if _, known := adapter_find(d, type); !known && !base.js_object_has(j.config, "debugServer") {
		fail(j, fmt.tprintf("Configured debug type '%s' is not supported.", type))
		return
	}
	name := js_text(j.config, "name")
	if j.r.by_user && !js_flag(j.config, "suppressMultipleSessionWarning") {
		for s in live_sessions(d) do if s.launch_name == name && s.type == type && s.folder == j.r.folder && s.is_attach == (request == "attach") {
			p := d.w.services.dialog.confirm(d.w.services.dialog.data, {message = fmt.tprintf("'%s' is already running. Do you want to start another instance?", session_label(s)), primary_button = "&&Yes", cancel_button = "&&No"})
			defer base.promise_release(p)
			_ = base.promise_then(p, j, proc(data: rawptr, value: platform.Confirmation_Result, err: base.Error) {
				j := (^Job)(data)
				d := job_debug(j)
				if d == nil do return
				if err != nil || !value.confirmed do job_end(j)
				else do run_task(j, d, base.js_object_get(j.config, "preLaunchTask"), job_create)
			}, proc(data: rawptr) {job_end((^Job)(data))})
			return
		}
	}
	run_task(j, d, base.js_object_get(j.config, "preLaunchTask"), job_create)
}

@(private = "file")
job_create :: proc(j: ^Job, d: ^Debug) {
	type := js_text(j.config, "type")
	definition, known := adapter_find(d, type)
	l := launch_by_folder(d, j.r.folder)
	folder := l.path if l != nil else ""
	if folder == "" && len(d.w.workspace.folders) > 0 do folder = base.uri_fs_path(d.w.workspace.folders[0].uri, context.temp_allocator)
	if known {
		if problem := config_prepare(d, definition, j.config, folder); problem != "" {
			fail(j, problem)
			return
		}
	}
	if j.r.restart_data != nil do base.js_object_set(j.config, "__restart", j.r.restart_data)
	launch := adapter_launch(d, definition, known, j.config, folder)
	if launch.problem != "" {
		fail(j, launch.problem)
		return
	}
	name := js_text(j.config, "name")
	if name == "" do name = definition.label
	parent := get_session(j.r.parent)
	s := session_create(d, j.config, j.original, {
		name = name, folder = j.r.folder, launch_name = name, compound = j.r.compound, no_debug = j.r.no_debug, parent = parent,
		hide_toolbar = js_flag(j.config, "suppressDebugToolbar"), hide_status = js_flag(j.config, "suppressDebugStatusbar"), hide_view = js_flag(j.config, "suppressDebugView"),
	})
	sessions_add(d, s)
	j.session = s.handle
	begin(j, d, s, launch, definition.id if known else type)
}

@(private = "file")
begin :: proc(j: ^Job, d: ^Debug, s: ^Session, launch: Adapter_Launch, adapter_id: string) {
	open := wb.sh_string(d.w, "debug.openDebug", "openOnDebugBreak")
	first := !d.had_session
	if !s.no_debug && !s.hide_view && (open == "openOnSessionStart" || (open == "openOnFirstSessionStart" && first)) do wb.views_open_container(d.w, VIEWLET, false)
	session_start(s, launch, adapter_id, j, proc(data: rawptr, s: ^Session, problem: string) {
		j := (^Job)(data)
		d := get_debug(j.d)
		if d == nil || s == nil {
			job_end(j)
			return
		}
		if problem != "" {
			wanted := !s.stopping && j.token == d.start_token
			text := strings.clone(problem, context.temp_allocator)
			session_finish(s, "")
			if wanted do fail(j, text)
			else do job_end(j)
			return
		}
		if j.token != d.start_token || !wb.workspace_is_trusted(d.w) {
			session_terminate(s)
			job_end(j)
			return
		}
		if focused_session(d) == nil || session_state(focused_session(d)) == .Inactive || s.parent == d.session do focus(d, nil, nil, s)
		console_options := js_text(s.config, "internalConsoleOptions")
		if console_options == "" do console_options = wb.sh_string(d.w, "debug.internalConsoleOptions", "openOnFirstSessionStart")
		if s.own_console && (console_options == "openOnSessionStart" || (console_options == "openOnFirstSessionStart" && !d.had_session)) do wb.views_open_view(d.w, REPL_VIEW, false)
		d.had_session = true
		changed(d, {.Sessions, .State}, s)
		// The answer may take as long as the session: some adapters send it at the end of the configuration
		if j.counted {
			d.starting -= 1
			j.counted = false
			update_keys(d)
			changed(d, {.State})
		}
		session_launch(s, j, proc(data: rawptr, s: ^Session, problem: string) {
			j := (^Job)(data)
			if s != nil && problem != "" {
				text := strings.clone(problem, context.temp_allocator)
				if !s.ended do session_disconnect(s)
				if len(s.console.items) > 0 do wb.views_open_view(s.d.w, REPL_VIEW, false)
				fail(j, text)
				return
			}
			job_end(j)
		})
	})
}

// A session that an adapter asks for, for example for a worker or a child process. Its configuration comes from the adapter: no variable
// in it is replaced, no task runs, and the adapter is that of the parent.
@(private)
start_child :: proc(d: ^Debug, parent: ^Session, config: ^base.Js_Object, attach: bool) -> bool {
	if !wb.workspace_is_trusted(d.w) || parent.ended || parent.stopping || len(live_sessions(d)) >= 256 do return false
	definition, known := adapter_find(d, parent.type)
	copied := base.js_value_clone(config, context.temp_allocator).(^base.Js_Object)
	base.js_object_set(copied, "request", "attach" if attach else "launch")
	is_js := known && definition.kind == .Js
	if !is_js || js_text(copied, "type") == "" do base.js_object_set(copied, "type", parent.type)
	base.js_object_delete(copied, "debugServer")
	name := js_text(copied, "name")
	if name == "" {
		name = parent.name
		base.js_object_set(copied, "name", name)
	}
	launch: Adapter_Launch
	if endpoint, ok := dap.transport_tcp_endpoint(parent.transport); ok {
		// The server of the parent serves this one too
		launch.options.endpoint = dap.Tcp_Endpoint{strings.clone(endpoint.host, context.temp_allocator), endpoint.port}
	} else {
		launch = adapter_launch(d, definition, known, copied, launch_path(d, parent.folder))
		if launch.problem != "" do return false
	}
	s := session_create(d, copied, nil, {
		name = one_line(name, 200), folder = parent.folder, launch_name = parent.launch_name, parent = parent, no_debug = parent.no_debug, compound = parent.compound,
		merge_console = is_js, compact = is_js && js_text(parent.config, "type") != "pwa-chrome", managed = false, hide_view = parent.hide_view, hide_status = parent.hide_status, hide_toolbar = parent.hide_toolbar,
	})
	sessions_add(d, s)
	j := wb.sh_new(Job)
	h := heap()
	mem.dynamic_arena_init(&j.arena, h, h)
	j.d, j.token, j.session = d.handle, d.start_token, s.handle
	j.fallback = true // a problem is not one of launch.json
	begin(j, d, s, launch, definition.id if known else parent.type)
	return true
}

@(private = "file")
launch_path :: proc(d: ^Debug, folder: string) -> string {
	l := launch_by_folder(d, folder)
	return l.path if l != nil else ""
}

// Takes the place of ended sessions of the same configuration.
@(private = "file")
sessions_add :: proc(d: ^Debug, s: ^Session) {
	for i := 0; i < len(d.sessions); {
		old := d.sessions[i]
		root := old
		for {
			up := get_session(root.parent)
			if up == nil do break
			root = up
		}
		same := old.launch_name == s.launch_name && old.folder == s.folder
		if old.ended && old.relaunch == nil && s.parent == 0 && (same || (root.ended && root.launch_name == s.launch_name)) {
			ordered_remove(&d.sessions, i)
			sessions_drop(d, old)
		} else do i += 1
	}
	original := strings.clone(s.name, context.temp_allocator)
	for n := 2; ; n += 1 {
		taken := false
		for other in d.sessions do if session_label(other) == session_label(s) do taken = true
		if !taken do break
		wb.sh_assign(&s.name, fmt.tprintf("%s %d", original, n))
	}
	at := len(d.sessions)
	if s.parent != 0 do #reverse for other, i in d.sessions do if other.handle == s.parent || other.parent == s.parent {
		at = i + 1
		break
	}
	inject_at(&d.sessions, at, s)
	changed(d, {.Sessions, .Call_Stack}, s)
}

@(private = "file")
sessions_drop :: proc(d: ^Debug, s: ^Session) {
	if d.session == s.handle do d.session, d.thread, d.frame = 0, 0, 0
	// The callbacks that brought us here may still look at it
	handle_remove(s.handle)
	base.set_timeout(0, s, proc(data: rawptr) {session_destroy((^Session)(data))})
}

@(private)
sessions_destroy :: proc(d: ^Debug) {
	for s in d.sessions {
		s.relaunch = nil
		s.ended = true
		session_destroy(s)
	}
	delete(d.sessions)
}

// ---- Tasks

@(private = "file")
SLOW_TASK :: 10000.0

// Runs a task of a configuration, then goes on with `next`, which gets the job. nil and "" run nothing.
@(private = "file")
run_task :: proc(j: ^Job, d: ^Debug, task: base.Js_Value, next: proc(j: ^Job, d: ^Debug)) {
	if base.js_value_is_falsy(task) {
		next(j, d)
		return
	}
	if hooks.run_task == nil {
		fail(j, fmt.tprintf("Could not find the task '%s'.", task_name(task)))
		return
	}
	j.step = next
	Run :: struct {
		j:       ^Job, // nil once the user no longer waits
		d:       Handle,
		name:    string, // owned
		timer:   base.Timer,
		note:    ^platform.Notification_Handle,
		asking:  bool, // the notification still holds this
		over:    bool, // the task has answered
	}
	// Freed when both the task and the notification have let go
	run_free :: proc(run: ^Run) {
		if !run.over || run.asking do return
		wb.sh_clear_timer(&run.timer)
		wb.sh_drop(run.name)
		free(run, heap())
	}
	run := wb.sh_new(Run)
	run^ = {j = j, d = d.handle, name = wb.sh_clone(task_name(task))}
	if !wb.sh_bool(d.w, "debug.hideSlowPreLaunchWarning") do run.timer = base.set_timeout(SLOW_TASK, run, proc(data: rawptr) {
		run := (^Run)(data)
		run.timer = {}
		d := get_debug(run.d)
		if d == nil do return
		run.asking = true
		// Both leave the task to itself; wb_debug cannot end it
		choices := [?]platform.Prompt_Choice{
			{label = "Debug Anyway", data = run, run = proc(data: rawptr) {
				run := (^Run)(data)
				j := run.j
				run.j = nil
				if j == nil do return
				if d := job_debug(j); d != nil do j.step(j, d)
			}},
			{label = "Abort", data = run, run = proc(data: rawptr) {
				run := (^Run)(data)
				j := run.j
				run.j = nil
				if j != nil do job_end(j)
			}},
		}
		service := d.w.services.notification
		run.note = service.prompt(service.data, .Info, fmt.tprintf("Waiting for preLaunchTask '%s'...", run.name), choices[:], {sticky = true}, run, proc(data: rawptr) {
			run := (^Run)(data)
			run.asking, run.note = false, nil
			run_free(run)
		})
		if !run.asking do run.note = nil
	})
	folder := launch_folder(launch_by_folder(d, j.r.folder))
	hooks.run_task(d.w, {folder = folder, task = task}, run, proc(data: rawptr, answer: Task_Answer) {
		run := (^Run)(data)
		run.over = true
		wb.sh_clear_timer(&run.timer)
		if run.note != nil && run.note.close != nil do run.timer = base.set_timeout(0, run, proc(data: rawptr) {
			run := (^Run)(data)
			run.timer = {}
			if run.note != nil do run.note.close(run.note.data)
		})
		defer run_free(run)
		j := run.j
		run.j = nil
		if j == nil do return
		d := job_debug(j)
		if d == nil do return
		switch answer.outcome {
		case .Cancelled:
			job_end(j)
			return
		case .Not_Found:
			task_question(j, d, answer.message if answer.message != "" else fmt.tprintf("Could not find the task '%s'.", run.name), run.name)
			return
		case .Failed_To_Start:
			task_question(j, d, answer.message if answer.message != "" else fmt.tprintf("The task '%s' could not be started.", run.name), run.name)
			return
		case .Done:
		}
		code, exited := answer.exit_code.?
		errors := 0
		if d.w.services.markers != nil do errors = platform.marker_service_get_statistics(d.w.services.markers).errors
		how := wb.sh_string(d.w, "debug.onTaskErrors", "prompt")
		if (exited && code == 0) || how == "debugAnyway" || (errors == 0 && !exited) {
			j.step(j, d)
			return
		}
		if how == "showErrors" {
			wb.views_open_view(d.w, PROBLEMS_VIEW, true)
			job_end(j)
			return
		}
		if how == "abort" {
			job_end(j)
			return
		}
		message: string
		if errors > 1 do message = fmt.tprintf("Errors exist after running preLaunchTask '%s'.", run.name)
		else if errors == 1 do message = fmt.tprintf("Error exists after running preLaunchTask '%s'.", run.name)
		else do message = fmt.tprintf("The preLaunchTask '%s' terminated with exit code %d.", run.name, code)
		errors_question(j, d, message)
	})
}

@(private = "file")
task_name :: proc(task: base.Js_Value) -> string {
	#partial switch v in task {
	case string: return v
	case ^base.Js_Object:
		for key in ([?]string{"label", "task", "script", "type"}) do if text := js_text(v, key); text != "" do return text
	}
	return "?"
}

@(private = "file")
Task_Choice :: enum {
	Cancel,
	Anyway,
	Show, // the errors, or tasks.json
}

@(private = "file")
choice_button :: proc(label: string, choice: Task_Choice) -> platform.Prompt_Button {
	return {label = label, data = rawptr(uintptr(choice)), run = proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
		return base.promise_resolved(base.Js_Value(f64(uintptr(data))))
	}}
}

@(private = "file")
errors_question :: proc(j: ^Job, d: ^Debug, message: string) {
	p := d.w.services.dialog.prompt(d.w.services.dialog.data, {
		type = .Warning, message = message, buttons = {choice_button("&&Debug Anyway", .Anyway), choice_button("&&Show Errors", .Show)}, cancel_button = "Abort",
		checkbox = platform.Dialog_Checkbox{label = "Remember my choice in user settings"},
	})
	defer base.promise_release(p)
	_ = base.promise_then(p, j, proc(data: rawptr, value: platform.Prompt_Result, err: base.Error) {
		j := (^Job)(data)
		d := job_debug(j)
		if d == nil do return
		choice := Task_Choice(int(value.result.(f64) or_else 0)) if err == nil else .Cancel
		if value.checkbox_checked.? or_else false {
			names := [Task_Choice]string{.Cancel = "abort", .Anyway = "debugAnyway", .Show = "showErrors"}
			saved := platform.configuration_service_update_value(d.w.services.configuration, "debug.onTaskErrors", names[choice])
			base.promise_release(saved)
		}
		if choice == .Anyway {
			j.step(j, d)
			return
		}
		if choice == .Show do wb.views_open_view(d.w, PROBLEMS_VIEW, true)
		job_end(j)
	}, proc(data: rawptr) {job_end((^Job)(data))})
}

@(private = "file")
TASK_CHOICES :: "debug.taskerrorchoice"

@(private = "file")
task_question :: proc(j: ^Job, d: ^Debug, message, name: string) {
	stored, _ := platform.storage_service_get_object(d.w.services.storage, TASK_CHOICES, .Workspace, context.temp_allocator).(^base.Js_Object)
	if remembered, ok := base.js_object_get(stored, name).(f64); stored != nil && ok {
		task_chosen(j, d, Task_Choice(int(remembered)))
		return
	}
	Question :: struct {
		j:    ^Job,
		name: string,
	}
	q := wb.sh_new(Question)
	q^ = {j, wb.sh_clone(name)}
	p := d.w.services.dialog.prompt(d.w.services.dialog.data, {
		type = .Error, message = clipped(message, 1000), buttons = {choice_button("&&Debug Anyway", .Anyway), choice_button("&&Configure Task", .Show)}, cancel_button = true,
		checkbox = platform.Dialog_Checkbox{label = "Remember my choice for this task"},
	})
	defer base.promise_release(p)
	_ = base.promise_then(p, q, proc(data: rawptr, value: platform.Prompt_Result, err: base.Error) {
		q := (^Question)(data)^
		free(data, heap())
		defer wb.sh_drop(q.name)
		d := job_debug(q.j)
		if d == nil do return
		choice := Task_Choice(int(value.result.(f64) or_else 0)) if err == nil else .Cancel
		if value.checkbox_checked.? or_else false {
			stored, ok := platform.storage_service_get_object(d.w.services.storage, TASK_CHOICES, .Workspace, context.temp_allocator).(^base.Js_Object)
			if !ok do stored = base.js_object_create(context.temp_allocator)
			base.js_object_set(stored, q.name, f64(int(choice)))
			platform.storage_service_store(d.w.services.storage, TASK_CHOICES, stored, .Workspace, .Machine)
		}
		task_chosen(q.j, d, choice)
	}, proc(data: rawptr) {
		q := (^Question)(data)^
		free(data, heap())
		wb.sh_drop(q.name)
		job_end(q.j)
	})
}

@(private = "file")
task_chosen :: proc(j: ^Job, d: ^Debug, choice: Task_Choice) {
	if choice == .Anyway {
		j.step(j, d)
		return
	}
	if choice == .Show do wb.run_command_by_id(d.w, "workbench.action.tasks.configureTaskRunner")
	job_end(j)
}

@(private)
PROBLEMS_VIEW :: "workbench.panel.markers.view"

// ---- Ending and restarting

@(private)
stop_session :: proc(d: ^Debug, s: ^Session, disconnect := false, suspend := false) {
	if s != nil {
		request_free(s)
		if disconnect do session_disconnect(s, suspend = suspend)
		else do session_terminate(s)
		return
	}
	// Everything, also what is only starting
	d.start_token += 1
	for other in live_sessions(d) {
		request_free(other)
		if disconnect do session_disconnect(other, suspend = suspend)
		else do session_terminate(other)
	}
}

@(private = "file")
request_free :: proc(s: ^Session) {
	r := s.relaunch
	if r == nil do return
	s.relaunch = nil
	h := heap()
	wb.sh_drop(r.folder)
	wb.sh_drop(r.name)
	if r.config != nil do base.js_value_destroy(r.config, h)
	base.js_value_destroy(r.restart_data, h)
	compound_release(r.compound)
	free(r, h)
}

// `data` is what an adapter gave for its next session, or nil when the user restarts.
@(private)
restart_session :: proc(d: ^Debug, s: ^Session, data: base.Js_Value = nil) {
	if parent := get_session(s.parent); parent != nil && !parent.ended && data == nil {
		restart_session(d, parent)
		return
	}
	if !s.ended && s.caps.supports_restart_request && data == nil {
		ask(s, dap.RESTART, dap.Restart_Arguments{arguments = s.config}, to_data(s.handle), proc(data: rawptr, _: ^struct{}, err: base.Error) {
			if s := get_session(to_handle(data)); s != nil && err != nil do show_problem(s.d, base.get_error_message(err))
		})
		return
	}
	r := Start_Request{folder = s.folder, no_debug = s.no_debug, restart_data = data, skip_save = data != nil, compound = s.compound}
	// The file may have another version by now
	if _, ok := launch_entry(launch_by_folder(d, s.folder), s.launch_name, false); ok do r.name = s.launch_name
	else do r.config = s.original if s.original != nil else s.config
	if s.ended {
		start_debugging(d, r)
		return
	}
	request_free(s)
	s.relaunch = wb.sh_new(Start_Request)
	s.relaunch^ = request_clone(r, heap())
	if r.compound != nil do r.compound.refs += 1
	if data != nil do session_disconnect(s, true)
	else do session_terminate(s, true)
}

// After the end of a session, whoever caused it.
@(private)
session_ended :: proc(d: ^Debug, s: ^Session, problem: string) {
	if problem != "" do notify(d.w, .Error, problem)
	if code, ok := s.exit_code.?; ok && code != 0 && s.relaunch == nil do console_error(s, fmt.tprintf("The program ended with exit code %d.\n", code))
	if hooks.session_ended != nil do hooks.session_ended(d.w, s.id)
	if task := base.js_object_get(s.config, "postDebugTask"); !base.js_value_is_falsy(task) && !d.closing && s.parent == 0 && hooks.run_task != nil && wb.workspace_is_trusted(d.w) {
		Post :: struct {
			d:    Handle,
			name: string,
		}
		post := wb.sh_new(Post)
		post^ = {d.handle, wb.sh_clone(task_name(task))}
		hooks.run_task(d.w, {folder = folder_of_session(s), task = task}, post, proc(data: rawptr, answer: Task_Answer) {
			post := (^Post)(data)^
			free(data, heap())
			defer wb.sh_drop(post.name)
			d := get_debug(post.d)
			if d == nil do return
			#partial switch answer.outcome {
			case .Not_Found: notify(d.w, .Error, fmt.tprintf("Could not find the task '%s'.", post.name))
			case .Failed_To_Start: notify(d.w, .Error, answer.message if answer.message != "" else fmt.tprintf("The task '%s' could not be started.", post.name))
			}
		})
	}
	// The children talk to a server that has gone
	for child in live_sessions(d) do if child.parent == s.handle && child.compact do session_disconnect(child)
	if d.session == s.handle do focus(d, nil, nil, nil, {avoid = s})
	live := live_sessions(d)
	if len(live) == 0 && s.relaunch == nil {
		if wb.sh_bool(d.w, "debug.closeReadonlyTabsOnEnd") do close_readonly_tabs(d)
		if wb.views_is_container_visible(d.w, VIEWLET) && wb.sh_bool(d.w, "debug.openExplorerOnEnd") do wb.views_open_container(d.w, "workbench.view.explorer", false)
		gone := make([dynamic]^Breakpoint, context.temp_allocator)
		for b in d.breakpoints do if (b.kind == .Data && !b.can_persist) || b.temporary || b.kind == .Instruction do append(&gone, b)
		breakpoints_remove(d, gone[:])
		if wb.sh_bool(d.w, "debug.console.closeOnEnd") do wb.views_close_container(d.w, REPL_CONTAINER)
	}
	update_keys(d)
	changed(d, {.State, .Sessions, .Call_Stack, .Sources}, s)
	if s.relaunch != nil {
		Again :: struct {
			d: Handle,
			s: Handle,
		}
		again := wb.sh_new(Again)
		again^ = {d.handle, s.handle}
		// Ports and files of the old program need a moment
		base.set_timeout(300, again, proc(data: rawptr) {
			again := (^Again)(data)^
			free(data, heap())
			d, s := get_debug(again.d), get_session(again.s)
			if d == nil || s == nil || s.relaunch == nil do return
			r := s.relaunch^
			start_debugging(d, r)
			request_free(s)
		})
	}
}

@(private = "file")
close_readonly_tabs :: proc(d: ^Debug) {
	area := d.w.editors
	if area.all_inputs == nil || area.close_input == nil do return
	for input in area.all_inputs(area.data, context.temp_allocator) {
		if uri, ok := input.resource.?; ok && uri.scheme == SCHEME do base.promise_release(area.close_input(area.data, input))
	}
}

// ---- Focus

@(private)
Focus_Options :: struct {
	explicit:       bool, // the user chose it
	preserve_focus: bool, // of the keyboard
	to_side:        bool,
	pinned:         bool,
	keep_editor:    bool, // open nothing
	avoid:          ^Session,
}

// Makes a frame, thread and session the ones that views and commands work with. nil members are chosen from the others.
@(private)
focus :: proc(d: ^Debug, frame: ^Frame, thread: ^Thread, session: ^Session = nil, o := Focus_Options{}) {
	frame, thread, session := frame, thread, session
	if frame != nil do thread = frame.thread
	if session == nil {
		if thread != nil do session = thread.session
		else {
			live := live_sessions(d)
			for s in live do if session == nil && s != o.avoid && session_state(s) == .Stopped do session = s
			for s in live do if session == nil && s != o.avoid do session = s
		}
	}
	if thread == nil && session != nil {
		for t in session.threads do if thread == nil && t.stopped do thread = t
		if thread == nil && len(session.threads) > 0 do thread = session.threads[0]
	}
	if frame == nil && thread != nil && thread.stopped do frame = thread_top_frame(thread)
	before := d.frame
	d.session = session.handle if session != nil else 0
	d.thread = thread.handle if thread != nil else 0
	d.frame = frame.handle if frame != nil else 0
	d.explicit = o.explicit
	update_keys(d)
	changed(d, {.Focus, .State, .Variables}, session)
	if thread != nil && thread.stopped && len(thread.frames) == 0 do thread_load_more(thread)
	if frame == nil do return
	if !o.keep_editor do open_frame(d, frame, {preserve_focus = o.preserve_focus, to_side = o.to_side, pinned = o.pinned})
	if d.frame != before {
		place := fmt.tprintf("%s:%d", source_label(d, frame.source), frame.range.start_line_number) if frame.source != nil else frame.name
		if o.explicit do dom.announce(d.w.doc, fmt.tprintf("Debugger paused at %s.", place), false)
		else do dom.announce(d.w.doc, fmt.tprintf("%s, debugger paused %s, %s", place, frame.thread.details.reason, line_text(d, frame)), true)
	}
}

@(private = "file")
line_text :: proc(d: ^Debug, f: ^Frame) -> string {
	return text_of_line(d, f.source.uri, f.range.start_line_number) if f.source != nil else ""
}

// "" unless the file is open.
@(private)
text_of_line :: proc(d: ^Debug, uri: base.Uri, line: int) -> string {
	files := wb.editors_of(d.w).files
	file := wb.text_files_get(files, uri) if files != nil else nil
	if file == nil || file.model == nil || line < 1 || line > ec.text_model_get_line_count(file.model) do return ""
	return base.utf16_to_string(ec.text_model_get_line_content(file.model, line), context.temp_allocator)
}

@(private)
window_to_front :: proc(w: ^wb.Workbench) {if w.window != nil do gfx.window_focus(w.window)}

// ---- Running to a place

@(private)
run_to :: proc(d: ^Debug, uri: base.Uri, line, column: int) {
	s, t := focused_session(d), focused_thread(d)
	key := uri_key(uri)
	if len(breakpoints_at(d, key, line)) > 0 {
		// It stops there already
		if s == nil || session_state(s) == .Inactive do start_debugging(d, {by_user = true})
		else if t != nil && t.stopped do session_step(s, {kind = .Continue, thread = t.id})
		return
	}
	run_to_clear(d)
	b := breakpoint_create(.Source)
	breakpoint_set_uri(b, uri)
	b.line, b.column, b.temporary = line, column, true
	append(&d.breakpoints, b)
	wb.sh_assign(&d.run_to, b.id)
	d.activated = true
	changed(d, {.Breakpoints})
	if s == nil || session_state(s) == .Inactive {
		start_debugging(d, {by_user = true})
		return
	}
	if t == nil || !t.stopped {
		send_source_breakpoints(d, key)
		return
	}
	Go :: struct {
		s, t: Handle,
		id:   string,
	}
	go := wb.sh_new(Go)
	go^ = {s.handle, t.handle, wb.sh_clone(b.id)}
	session_send_source_breakpoints(s, key, false, go, proc(data: rawptr) {
		go := (^Go)(data)^
		free(data, heap())
		defer wb.sh_drop(go.id)
		s, t := get_session(go.s), get_thread(go.t)
		if s == nil || t == nil || !t.stopped do return
		b := breakpoint_by_id(s.d, go.id)
		if b == nil do return
		if v := breakpoint_verdict_in(b, s.handle); v != nil && !v.verified && v.message != "" do notify(s.d.w, .Info, clipped(v.message, 500))
		session_step(s, {kind = .Continue, thread = t.id})
	})
}

// The temporary breakpoint has done its work once the program stands still.
@(private)
run_to_clear :: proc(d: ^Debug) {
	if d.run_to == "" do return
	b := breakpoint_by_id(d, d.run_to)
	wb.sh_assign(&d.run_to, "")
	if b != nil do breakpoints_remove(d, {b})
}

// Moves the next statement to a place without running what is between.
@(private)
jump_to :: proc(d: ^Debug, uri: base.Uri, line, column: int) {
	s, t := focused_session(d), focused_thread(d)
	if s == nil || t == nil || !s.caps.supports_goto_targets_request do return
	Jump :: struct {
		s:      Handle,
		thread: int,
		names:  []string, // owned
		ids:    []int, // owned
	}
	jump := wb.sh_new(Jump)
	jump^ = {s = s.handle, thread = t.id}
	ask(s, dap.GOTO_TARGETS, dap.Goto_Targets_Arguments{source = raw_source(s, uri_key(uri)), line = line, column = column}, jump, proc(data: rawptr, body: ^dap.Goto_Targets_Response_Body, err: base.Error) {
		jump := (^Jump)(data)
		s := get_session(jump.s)
		if s == nil || err != nil || len(body.targets) == 0 {
			if s != nil do notify(s.d.w, .Warning, base.get_error_message(err) if err != nil else "No executable code is associated at the current cursor position.")
			free(jump, heap())
			return
		}
		if len(body.targets) == 1 {
			session_step(s, {kind = .Goto, thread = jump.thread, target = body.targets[0].id})
			free(jump, heap())
			return
		}
		list := pick_list_create()
		for target in body.targets do pick_list_add(list, fmt.tprint(target.id), one_line(target.label))
		pick_show(s.d.w, list, {placeholder = "Choose the specific location"}, jump, proc(data: rawptr, _: ^wb.Workbench, item: ^Pick_Item) {
			jump := (^Jump)(data)
			if s := get_session(jump.s); s != nil && item != nil do session_step(s, {kind = .Goto, thread = jump.thread, target = int_of(item.id)})
		}, proc(data: rawptr) {free(data, heap())})
	})
}

@(private)
sessions_listen :: proc(d: ^Debug) {
	base.store_add(&d.store, base.subscribe(&d.on_did_change, d, proc(data: rawptr, c: Change) {
		d := (^Debug)(data)
		if d.run_to != "" && .Call_Stack in c.kinds {
			t := focused_thread(d)
			if t != nil && t.stopped && len(t.frames) > 0 do run_to_clear(d)
		}
	}))
	// Without the trust nothing may run any longer
	base.store_add(&d.store, base.subscribe(&d.w.trust.management.on_did_change_trust, d, proc(data: rawptr, trusted: bool) {
		d := (^Debug)(data)
		if !trusted do stop_session(d, nil)
		update_keys(d)
	}))
}

@(private)
sessions_shown :: proc(d: ^Debug) -> []^Session {
	sub := wb.sh_bool(d.w, "debug.showSubSessionsInToolBar")
	out := make([dynamic]^Session, context.temp_allocator)
	for s in live_sessions(d) do if sub || s.parent == 0 do append(&out, s)
	return out[:]
}

@(private)
session_after :: proc(d: ^Debug, step: int) -> ^Session {
	list := live_sessions(d)
	if len(list) == 0 do return nil
	at, found := slice.linear_search(list, focused_session(d))
	if !found do return list[0]
	return list[(at + step + len(list)) % len(list)]
}
