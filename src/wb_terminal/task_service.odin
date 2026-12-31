// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/tasks/browser/{abstractTaskService,runAutomaticTasks,taskQuickPick,tasksQuickAccess,task.contribution}.ts (MIT)
// The commands around tasks: which task to run, what to do before it runs, changes of tasks.json, and tasks that want to run by themselves.
package wb_terminal

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private = "file")
RECENT_KEY :: "workbench.tasks.recentlyUsedTasks"
@(private = "file")
AUTOMATIC_KEY :: "tasks.run.allowedAutomatic"
@(private = "file")
MAXIMUM_AGE :: 2 * time.Second

@(private)
tasks_create :: proc(t: ^Terminals) -> ^Tasks {
	h := wb.sh_heap()
	ts := wb.sh_new(Tasks)
	ts.t = t
	ts.runs.allocator, ts.terminals.allocator, ts.kept.allocator, ts.recent.allocator, ts.store.items.allocator = h, h, h, h, h
	ts.log = strings.builder_make(h)
	for key in js_strings(platform.storage_service_get_object(t.w.services.storage, RECENT_KEY, .Workspace, context.temp_allocator)) do append(&ts.recent, wb.sh_clone(key))
	base.store_add(&ts.store, base.subscribe(&t.on_did_dispose, ts, proc(data: rawptr, id: int) {tasks_terminal_closed((^Tasks)(data), id)}))
	base.store_add(&ts.store, base.subscribe(&t.w.on_did_change_phase, ts, proc(data: rawptr, phase: wb.Lifecycle_Phase) {
		if phase == .Eventually do automatic_check((^Tasks)(data))
	}))
	base.store_add(&ts.store, base.subscribe(&t.w.trust.management.on_did_change_trust, ts, proc(data: rawptr, trusted: bool) {
		tasks := (^Tasks)(data)
		tasks.is_stale = true
		if trusted && tasks.t.w.phase >= .Eventually do automatic_check(tasks)
	}))
	return ts
}

@(private)
tasks_destroy :: proc(ts: ^Tasks) {
	if ts == nil do return
	ts.destroyed = true
	base.store_destroy(&ts.store)
	runs_cancel_all(ts)
	delete(ts.runs)
	for x in ts.terminals {
		wb.sh_drop(x.key)
		wb.sh_drop(x.group)
	}
	delete(ts.terminals)
	for k in ts.kept {
		wb.sh_drop(k.key)
		base.promise_release(k.values)
	}
	delete(ts.kept)
	for key in ts.recent do wb.sh_drop(key)
	delete(ts.recent)
	wb.sh_drop(ts.last_key)
	wb.sh_drop(ts.told)
	strings.builder_destroy(&ts.log)
	if ts.loading != nil do base.promise_release(ts.loading)
	task_set_release(ts.set)
	ts.t.tasks = nil
	free(ts, wb.sh_heap())
}

// The state of the running tasks, for the status bar and menus.
@(private)
tasks_changed :: proc(ts: ^Tasks) {
	if ts.destroyed || ts.t.closing do return
	context_keys_task(ts.t, len(ts.runs) > 0)
	w := ts.t.w
	if len(ts.runs) == 0 {
		if ts.status != nil do wb.status_bar_remove_entry(ts.status)
		ts.status = nil
		return
	}
	tooltip := strings.builder_make(context.temp_allocator)
	for r, i in ts.runs {
		if i > 0 do strings.write_string(&tooltip, ", ")
		strings.write_string(&tooltip, task_title(w, r.task))
	}
	entry := wb.Status_Bar_Entry{name = "Running Tasks", text = fmt.tprintf("$(tools) %d", len(ts.runs)), aria_label = fmt.tprintf("%d running tasks", len(ts.runs)), tooltip = strings.to_string(tooltip), command = A + "tasks.showTasks"}
	if ts.status == nil do ts.status = wb.status_bar_add_entry(w, entry, "status.runningTasks", .Left, 49)
	else do wb.status_bar_update_entry(ts.status, entry)
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading

@(private = "file")
Fetch :: struct {
	window: int,
	data:   rawptr,
	call:   proc(ts: ^Tasks, set: ^Task_Set, data: rawptr),
	end:    proc(data: rawptr),
}

// Calls back with the tasks of now, unless the window closed. `end` always runs and frees `data`.
@(private)
tasks_fetch :: proc(ts: ^Tasks, data: rawptr, call: proc(ts: ^Tasks, set: ^Task_Set, data: rawptr), end: proc(data: rawptr) = nil) {
	if ts.set == nil || ts.is_stale || time.tick_since(ts.loaded_at) > MAXIMUM_AGE {
		if ts.loading == nil do ts.loading = task_set_load(ts.t.w)
	}
	p := base.promise_retain(ts.loading) if ts.loading != nil else base.promise_resolved(task_set_retain(ts.set), task_set_release)
	defer base.promise_release(p)
	f := wb.sh_new(Fetch)
	f^ = {ts.t.w.id, data, call, end}
	_ = wb.sh_then(p, f, proc(data: rawptr, set: ^Task_Set, err: base.Error) {
		f := (^Fetch)(data)
		ts := tasks_in(f.window)
		if ts == nil || err != nil || set == nil do return
		if ts.loading != nil && ts.loading.value == set {
			task_set_release(ts.set)
			ts.set = task_set_retain(set)
			base.promise_release(ts.loading)
			ts.loading = nil
			ts.loaded_at, ts.is_stale = time.tick_now(), false
			tell_problems(ts)
		}
		task_set_retain(set)
		defer task_set_release(set)
		f.call(ts, set, f.data)
	}, proc(data: rawptr) {
		f := (^Fetch)(data)
		if f.end != nil do f.end(f.data)
		free(f, wb.sh_heap())
	})
}

@(private = "file")
tell_problems :: proc(ts: ^Tasks) {
	text := strings.join(ts.set.problems[:], "\n", context.temp_allocator)
	if text == ts.told do return
	wb.sh_assign(&ts.told, text)
	if text == "" do return
	tasks_log(ts, "%s", text)
	platform.notification_service_warn(ts.t.w.services.notification, fmt.tprintf("There are errors in the configured tasks: %s%s", ts.set.problems[0], "" if len(ts.set.problems) == 1 else fmt.tprintf(" (and %d more, see \"Tasks: Show Task Log\")", len(ts.set.problems) - 1)))
}

@(private)
remember_recent :: proc(ts: ^Tasks, key: string) {
	limit := int(wb.sh_number(ts.t.w, "task.quickOpen.history", 30))
	for old, i in ts.recent do if old == key {
		wb.sh_drop(old)
		ordered_remove(&ts.recent, i)
		break
	}
	inject_at(&ts.recent, 0, wb.sh_clone(key))
	for len(ts.recent) > max(limit, 0) do wb.sh_drop(pop(&ts.recent))
	a := base.js_array_create(context.temp_allocator)
	for k in ts.recent do append(&a.items, base.Js_Value(k))
	platform.storage_service_store(ts.t.w.services.storage, RECENT_KEY, a, .Workspace, .Machine)
}

// ---------------------------------------------------------------------------------------------------------------------
// Picker

@(private = "file")
Task_Pick :: struct {
	set:       ^Task_Set, // retained
	window:    int,
	call:      proc(ts: ^Tasks, task: ^Task),
	title:     string, // static
	configure: string, // key of the task whose gear was pressed, owned
}

@(private = "file")
CONFIGURE := platform_ui.Quick_Input_Button{icon_class = "codicon codicon-gear", tooltip = "Configure Task"}
@(private = "file")
CONFIGURE_BUTTONS := [?]^platform_ui.Quick_Input_Button{&CONFIGURE}

@(private = "file")
TYPE_PREFIX :: "type:"
@(private = "file")
SHOW_ALL :: "all:"

@(private = "file")
Level :: enum u8 {
	Grouped, // detected tasks by their kind
	All,
}

// Lets the user choose one of the tasks. With one task and task.quickOpen.skip it is chosen at once.
@(private = "file")
task_pick :: proc(ts: ^Tasks, set: ^Task_Set, tasks: []^Task, title: string, call: proc(ts: ^Tasks, task: ^Task), level := Level.All, only_type := "") {
	w := ts.t.w
	list := make([dynamic]^Task, context.temp_allocator)
	for t in tasks do if !t.hide && (only_type == "" || t.source == .Detected && t.type == only_type) do append(&list, t)
	if len(list) == 0 {
		platform.notification_service_info(w.services.notification, "No tasks were found. \"Tasks: Configure Task\" makes a tasks.json file.")
		return
	}
	if len(list) == 1 && wb.sh_bool(w, "task.quickOpen.skip") {
		call(ts, list[0])
		return
	}
	task_order(list[:])
	l := pick_list_create()
	detail := wb.sh_bool(w, "task.quickOpen.detail", true)
	add :: proc(l: ^Pick_List, w: ^wb.Workbench, t: ^Task, detail: bool) {
		label := strings.concatenate({"$(", t.icon, ") ", t.label}, context.temp_allocator) if t.icon != "" else t.label
		description := ""
		if len(w.workspace.folders) > 1 do if f := task_folder(w, t); f != nil do description = f.name
		if t.source == .User do description = "User"
		item := pick_list_add(l, t.key, label, description, t.detail if detail else "")
		item.buttons = CONFIGURE_BUTTONS[:]
	}
	done := make(map[string]struct{}, context.temp_allocator)
	first := true
	if only_type == "" do for key in ts.recent do for t in list do if t.key == key {
		if first do pick_list_separator(l, "recently used")
		first = false
		add(l, w, t, detail)
		done[key] = {}
	}
	first = true
	for t in list do if t.source != .Detected && t.key not_in done {
		if first do pick_list_separator(l, "configured")
		first = false
		add(l, w, t, detail)
	}
	first = true
	if level == .Grouped {
		types := make([dynamic]string, context.temp_allocator)
		for t in list do if t.source == .Detected && !contains_string(types[:], t.type) do append(&types, t.type)
		slice.sort(types[:])
		for type in types {
			if first do pick_list_separator(l, "contributed")
			first = false
			pick_list_add(l, strings.concatenate({TYPE_PREFIX, type}, context.temp_allocator), strings.concatenate({"$(folder) ", type}, context.temp_allocator))
		}
		if len(types) > 1 do pick_list_add(l, SHOW_ALL, "Show All Tasks...")
	} else do for t in list do if t.source == .Detected && t.key not_in done {
		if first do pick_list_separator(l, "detected")
		first = false
		add(l, w, t, detail)
	}
	p := wb.sh_new(Task_Pick)
	p^ = {set = task_set_retain(set), window = w.id, call = call, title = title}
	pick_show(w, l, {
		placeholder = title, match_on_description = true, sort_by_label = false, data = p,
		on_did_trigger_item_button = proc(data: rawptr, pick: ^platform_ui.Quick_Pick, e: platform_ui.Quick_Pick_Item_Button_Event) {
			wb.sh_assign(&(^Task_Pick)(data).configure, e.item.id)
			platform_ui.quick_input_hide(pick)
		},
	}, p, proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		p := (^Task_Pick)(data)
		ts := tasks_in(p.window)
		if ts == nil do return
		if p.configure != "" {
			if t := task_find(p.set, p.configure); t != nil do configure_task(ts, t, nil)
			return
		}
		if item == nil do return
		if strings.has_prefix(item.id, TYPE_PREFIX) {
			task_pick(ts, p.set, p.set.tasks[:], p.title, p.call, .All, strings.clone(item.id[len(TYPE_PREFIX):], context.temp_allocator))
			return
		}
		if item.id == SHOW_ALL {
			task_pick(ts, p.set, p.set.tasks[:], p.title, p.call, .All)
			return
		}
		if t := task_find(p.set, item.id); t != nil do p.call(ts, t)
	}, proc(data: rawptr) {
		p := (^Task_Pick)(data)
		task_set_release(p.set)
		wb.sh_drop(p.configure)
		free(p, wb.sh_heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Before a task runs

@(private = "file")
Task_Ref :: struct {
	window: int,
	task:   ^Task, // its set is retained
}

@(private = "file")
task_ref :: proc(ts: ^Tasks, t: ^Task) -> ^Task_Ref {
	r := wb.sh_new(Task_Ref)
	task_set_retain(t.set)
	r^ = {ts.t.w.id, t}
	return r
}

@(private = "file")
task_ref_free :: proc(data: rawptr) {
	r := (^Task_Ref)(data)
	task_set_release(r.task.set)
	free(r, wb.sh_heap())
}

// The user wants to run this task.
@(private)
task_run :: proc(ts: ^Tasks, task: ^Task) {
	active := 0
	newest, oldest: ^Task_Run
	for r in ts.runs do if r.task.key == task.key {
		active += 1
		if oldest == nil do oldest = r
		newest = r
	}
	w := ts.t.w
	if active >= max(task.instance_limit, 1) {
		switch task.policy {
		case .Silent: return
		case .Warn:
			platform.notification_service_warn(w.services.notification, fmt.tprintf("The instance limit for the task '%s' has been reached.", task.label))
			return
		case .Terminate_Newest: run_terminate(newest)
		case .Terminate_Oldest: run_terminate(oldest)
		case .Prompt:
			if i := instance_from_id(ts.t, newest.instance); i != nil do instance_show(i, false)
			r := task_ref(ts, task)
			choices := [2]platform.Prompt_Choice {
				{label = "Terminate Task", data = r, run = proc(data: rawptr) {
					r := (^Task_Ref)(data)
					tasks := tasks_in(r.window)
					if tasks == nil do return
					if run := active_run(tasks, r.task.key); run != nil do run_terminate(run)
				}},
				{label = "Restart Task", data = r, run = proc(data: rawptr) {
					r := (^Task_Ref)(data)
					tasks := tasks_in(r.window)
					if tasks == nil do return
					if run := active_run(tasks, r.task.key); run != nil do run_terminate(run, true)
					else do task_run(tasks, r.task)
				}},
			}
			_ = w.services.notification.prompt(w.services.notification.data, .Warning, fmt.tprintf("The task '%s' is already active.", task_title(w, task)), choices[:], {}, r, task_ref_free)
			return
		}
	}
	ask_matcher(ts, task)
}

@(private = "file")
ask_matcher :: proc(ts: ^Tasks, task: ^Task) {
	w := ts.t.w
	never := false
	#partial switch v in platform.configuration_service_get_value(w.services.configuration, "task.problemMatchers.neverPrompt") {
	case bool: never = v
	case ^base.Js_Object: never = js_flag(v, task.type)
	}
	// Only for tasks that build or whose purpose is unknown
	if never || task.has_matchers || len(task.matchers) > 0 || task.launch == nil || task.group != "build" && task.group != "" || !wb.workspace_is_trusted(w) {
		save_first(ts, task)
		return
	}
	l := pick_list_create()
	pick_list_add(l, "continue", "Continue without scanning the task output")
	pick_list_add(l, "never", "Never scan the task output for this task")
	pick_list_add(l, "never-type", fmt.tprintf("Never scan the task output for %s tasks", task.type))
	pick_list_separator(l, "registered")
	pools := [2]^Matcher_Pool{&task.set.pool, builtin_matchers()}
	for pool in pools do for m in pool.matchers do if m.name != "" && m.is_background == task.is_background do pick_list_add(l, strings.concatenate({"$", m.name}, context.temp_allocator), m.label, strings.concatenate({"$", m.name}, context.temp_allocator))
	pick_show(w, l, {placeholder = "Select for which kind of errors and warnings to scan the task output", sort_by_label = false}, task_ref(ts, task), proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		r := (^Task_Ref)(data)
		tasks := tasks_in(r.window)
		if item == nil || tasks == nil do return
		changes := base.js_object_create(context.temp_allocator)
		switch item.id {
		case "continue":
		case "never":
			base.js_object_set(changes, "problemMatcher", base.js_array_create(context.temp_allocator))
			configure_task(tasks, r.task, changes, open = false)
			r.task.has_matchers = true
		case "never-type":
			old := platform.configuration_service_get_value(w.services.configuration, "task.problemMatchers.neverPrompt")
			o, ok := base.js_value_clone(old, context.temp_allocator).(^base.Js_Object)
			if !ok do o = base.js_object_create(context.temp_allocator)
			base.js_object_set(o, r.task.type, true)
			wb.setting_update(w, "task.problemMatchers.neverPrompt", o)
		case:
			list := base.js_array_create(context.temp_allocator)
			append(&list.items, base.Js_Value(item.id))
			base.js_object_set(changes, "problemMatcher", list)
			r.task.matchers = parse_problem_matchers(&r.task.set.pool, item.id)
			r.task.has_matchers = true
			configure_task(tasks, r.task, changes, open = false)
		}
		save_first(tasks, r.task)
	}, task_ref_free)
}

@(private = "file")
save_first :: proc(ts: ^Tasks, task: ^Task) {
	w := ts.t.w
	mode := wb.sh_string(w, "task.saveBeforeRun", "always")
	if mode == "never" || w.editors.dirty_count(w.editors.data) == 0 {
		base.promise_release(task_execute(ts, task))
		return
	}
	save :: proc(w: ^wb.Workbench, r: ^Task_Ref) {
		p := w.editors.save_all(w.editors.data, false)
		defer base.promise_release(p)
		_ = wb.sh_then(p, r, proc(data: rawptr, _: bool, _: base.Error) {
			r := (^Task_Ref)(data)
			if tasks := tasks_in(r.window); tasks != nil do base.promise_release(task_execute(tasks, r.task))
		}, task_ref_free)
	}
	if mode != "prompt" {
		save(w, task_ref(ts, task))
		return
	}
	dialog := w.services.dialog
	yes, no := new_clone(true, wb.sh_heap()), new_clone(false, wb.sh_heap())
	answer :: proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {return base.promise_resolved(base.Js_Value((^bool)(data)^))}
	p := dialog.prompt(dialog.data, {
		message = "Save all editors?", detail = "Do you want to save all editors before running the task?",
		buttons = {{label = "Save", data = yes, run = answer}, {label = "Don't Save", data = no, run = answer}},
	})
	defer base.promise_release(p)
	Asked :: struct {
		r:       ^Task_Ref,
		yes, no: ^bool,
	}
	a := wb.sh_new(Asked)
	a^ = {task_ref(ts, task), yes, no}
	_ = wb.sh_then(p, a, proc(data: rawptr, result: platform.Prompt_Result, err: base.Error) {
		a := (^Asked)(data)
		tasks := tasks_in(a.r.window)
		wants, answered := result.result.(bool)
		if tasks == nil || err != nil || !answered do return
		if wants do save(tasks.t.w, task_ref(tasks, a.r.task))
		else do base.promise_release(task_execute(tasks, a.r.task))
	}, proc(data: rawptr) {
		a := (^Asked)(data)
		task_ref_free(a.r)
		free(a.yes, wb.sh_heap())
		free(a.no, wb.sh_heap())
		free(a, wb.sh_heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// For other packages

// Runs a task by its label, "preLaunchTask" and "postDebugTask" of the debugger. `folder` is a uri as text or "" and is searched first;
// the name "${defaultBuildTask}" is the default build task. The promise settles when the task ended, or when a background task is ready.
// Does not ask for trust: it rejects in an untrusted workspace.
tasks_run_by_name :: proc(w: ^wb.Workbench, folder, name: string) -> ^base.Promise(Task_Result) {return tasks_run(w, folder, name)}

// The same for a task that is given as in "dependsOn" and "preLaunchTask": its label, or an object like {"type": "npm", "script": "build"}.
// `task` is borrowed for the call.
tasks_run :: proc(w: ^wb.Workbench, folder: string, task: base.Js_Value) -> ^base.Promise(Task_Result) {
	ts := tasks_in(w.id)
	if ts == nil || !wb.workspace_is_trusted(w) do return base.promise_rejected(Task_Result, base.error_create("Tasks do not run while the workspace is not trusted."))
	By_Name :: struct {
		folder, name: string, // owned
		definition:   base.Js_Value, // owned; an object instead of the name
		out:          ^base.Promise(Task_Result),
		looked:       bool, // the promise has its answer or follows a run
	}
	b := wb.sh_new(By_Name)
	name, _ := task.(string)
	object, is_object := task.(^base.Js_Object)
	if is_object {
		name = js_text(object, "label")
		if name == "" do name = js_text(object, "task")
	}
	b^ = {folder = wb.sh_clone(folder), name = wb.sh_clone(name), definition = base.js_value_clone(task, wb.sh_heap()) if is_object else nil, out = base.promise_create(Task_Result)}
	out := base.promise_retain(b.out)
	tasks_fetch(ts, b, proc(ts: ^Tasks, set: ^Task_Set, data: rawptr) {
		b := (^By_Name)(data)
		b.looked = true
		task: ^Task
		if b.name == "${defaultBuildTask}" {
			for t in set.tasks do if t.group == "build" && t.is_default && (task == nil || t.folder == b.folder) do task = t
		} else if definition, ok := b.definition.(^base.Js_Object); ok && js_text(definition, "type") != "" && launchable(definition) {
			for t in set.tasks do if same_definition(t.definition, definition) && (task == nil || t.folder == b.folder && task.folder != b.folder) do task = t
		} else if b.name != "" {
			for t in set.tasks do if t.label == b.name && (task == nil || t.folder == b.folder && task.folder != b.folder) do task = t
			// "npm: build" may be customized under another label
			if task == nil do for t in set.tasks do if t.definition != nil && t.label != b.name {
				_, usual, valid := launch_of_definition(t.definition, context.temp_allocator)
				if valid && usual == b.name do task = t
			}
		}
		if task == nil {
			base.promise_resolve(b.out, Task_Result{})
			return
		}
		p: ^base.Promise(Task_Result)
		if run := active_run(ts, task.key); run != nil do p = base.promise_retain(run.ready)
		else do p = task_execute(ts, task)
		base.promise_follow(b.out, p)
		base.promise_release(p)
	}, proc(data: rawptr) {
		b := (^By_Name)(data)
		if !b.looked do base.promise_resolve(b.out, Task_Result{cancelled = true})
		base.promise_release(b.out)
		wb.sh_drop(b.folder)
		wb.sh_drop(b.name)
		base.js_value_destroy(b.definition, wb.sh_heap())
		free(b, wb.sh_heap())
	})
	return out
}

// Whether the definition is of a kind that is detected; "shell" and "process" have only their label.
@(private = "file")
launchable :: proc(definition: ^base.Js_Object) -> bool {
	_, _, ok := launch_of_definition(definition, context.temp_allocator)
	return ok
}

// ---------------------------------------------------------------------------------------------------------------------
// tasks.json

@(private = "file")
EMPTY_FILE :: "{\n\t\"version\": \"2.0.0\",\n\t\"tasks\": []\n}\n"

@(private = "file")
Change :: struct {
	window:        int,
	path:          string, // owned
	inside:        bool, // of a workspace file, below "tasks"
	index:         int, // -1 = a new task
	values:        base.Js_Value, // owned object
	open:          bool,
	default_group: string, // owned: no other task stays the default of this group
}

@(private = "file")
tasks_file_of :: proc(ts: ^Tasks, task: ^Task) -> (path: string, inside: bool) {
	w := ts.t.w
	switch task.source {
	case .User: return user_tasks_path(), false
	case .Workspace_File: if uri, ok := w.workspace.configuration.?; ok do return base.uri_fs_path(uri, context.temp_allocator), true
	case .Folder, .Detected: if f := task_folder(w, task); f != nil do return base.posix_join(base.uri_fs_path(f.uri, context.temp_allocator), ".vscode/tasks.json", allocator = context.temp_allocator), false
	}
	return user_tasks_path(), false
}

@(private)
open_file_path :: proc(w: ^wb.Workbench, path: string) {
	base.promise_release(w.editors.open(w.editors.data, {resource = base.uri_file(path, context.temp_allocator), options = {pinned = true}}, .Active_Group))
}

// Writes members of a task into its file and opens it. A detected task gets an entry of its own. nil = only that.
@(private)
configure_task :: proc(ts: ^Tasks, task: ^Task, changes: ^base.Js_Object, open := true, default_group := "") {
	path, inside := tasks_file_of(ts, task)
	if task.source != .Detected && changes == nil {
		open_file_path(ts.t.w, path)
		return
	}
	h := wb.sh_heap()
	values: ^base.Js_Object
	if task.source == .Detected {
		values = base.js_value_clone(task.definition, h).(^base.Js_Object)
		if !(changes != nil && base.js_object_has(changes, "problemMatcher")) {
			list := base.js_array_create(h)
			for m in task.matchers do if m.name != "" do append(&list.items, base.js_string(strings.concatenate({"$", m.name}, context.temp_allocator), h))
			base.js_object_set(values, "problemMatcher", list)
		}
		if task.group != "" && !(changes != nil && base.js_object_has(changes, "group")) do js_put_text(values, "group", task.group, h)
		js_put_text(values, "label", task.label, h)
		if task.detail != "" do js_put_text(values, "detail", task.detail, h)
	} else do values = base.js_object_create(h)
	if changes != nil {
		cursor: base.Js_Map_Cursor
		for {
			key, value := base.js_map_next(&changes.props, &cursor) or_break
			base.js_object_set(values, key, base.js_value_clone(value, h))
		}
	}
	c := wb.sh_new(Change)
	c^ = {ts.t.w.id, wb.sh_clone(path), inside, task.index if task.source != .Detected else -1, values, open, wb.sh_clone(default_group)}
	change_file(ts, c)
}

@(private = "file")
change_file :: proc(ts: ^Tasks, c: ^Change) {
	p := platform.file_service_read_file(ts.t.w.services.files, base.uri_file(c.path, context.temp_allocator))
	defer base.promise_release(p)
	_ = wb.sh_then(p, c, proc(data: rawptr, content: platform.File_Content, err: base.Error) {
		c := (^Change)(data)
		ts := tasks_in(c.window)
		if ts == nil do return
		w := ts.t.w
		if err != nil && platform.to_file_operation_result(err) != .File_Not_Found {
			wb.sh_report(w, err)
			return
		}
		text := string(content.value) if err == nil else EMPTY_FILE
		if strings.trim_space(text) == "" do text = EMPTY_FILE
		edited := text16(text)
		format := base.Json_Formatting_Options{tab_size = 4, insert_spaces = false}
		set :: proc(text: ^string16, path: base.Json_Path, value: base.Js_Value, format: base.Json_Formatting_Options) -> bool {
			edits := base.json_set_property(text^, path, value, format, allocator = context.temp_allocator) or_return
			text^ = base.json_apply_edits(text^, edits, context.temp_allocator) or_return
			return true
		}
		prefix := make([dynamic]base.Json_Segment, context.temp_allocator)
		if c.inside do append(&prefix, "tasks")
		append(&prefix, "tasks")
		path_of :: proc(prefix: []base.Json_Segment, more: ..base.Json_Segment) -> base.Json_Path {
			return slice.concatenate([][]base.Json_Segment{prefix, more}, context.temp_allocator)
		}
		errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
		root, is_root := base.json_parse(text, &errors, allocator = context.temp_allocator).(^base.Js_Object)
		if c.inside do root = js_object(root, "tasks")
		items := js_items(root, "tasks")
		ok := is_root && len(errors) == 0
		if ok && c.default_group != "" do for item, i in items {
			o := item.(^base.Js_Object) or_continue
			group := js_object(o, "group")
			if group != nil && js_text(group, "kind") == c.default_group && i != c.index do ok &= set(&edited, path_of(prefix[:], i, "group"), c.default_group, format)
		}
		if !ok {
			// Told below
		} else if c.index < 0 {
			if root == nil || !base.js_object_has(root, "tasks") do ok &= set(&edited, prefix[:], base.js_array_create(context.temp_allocator), format)
			ok &= set(&edited, path_of(prefix[:], len(items)), c.values, format)
		} else if values, is_object := c.values.(^base.Js_Object); is_object {
			cursor: base.Js_Map_Cursor
			for {
				key, value := base.js_map_next(&values.props, &cursor) or_break
				ok &= set(&edited, path_of(prefix[:], c.index, key), value, format)
			}
		}
		if !ok {
			platform.notification_service_error(w.services.notification, fmt.tprintf("The file %s can not be changed, because it has errors.", c.path))
			open_file_path(w, c.path)
			return
		}
		write_tasks_file(ts, c.path, base.utf16_to_string(edited, context.temp_allocator), c.open)
	}, proc(data: rawptr) {
		c := (^Change)(data)
		wb.sh_drop(c.path)
		wb.sh_drop(c.default_group)
		base.js_value_destroy(c.values, wb.sh_heap())
		free(c, wb.sh_heap())
	})
}

@(private = "file")
Written :: struct {
	window: int,
	path:   string, // owned
	open:   bool,
}

@(private = "file")
write_tasks_file :: proc(ts: ^Tasks, path, text: string, open: bool) {
	p := platform.file_service_write_file(ts.t.w.services.files, base.uri_file(path, context.temp_allocator), transmute([]u8)text)
	defer base.promise_release(p)
	x := wb.sh_new(Written)
	x^ = {ts.t.w.id, wb.sh_clone(path), open}
	_ = wb.sh_then(p, x, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
		x := (^Written)(data)
		tasks := tasks_in(x.window)
		if tasks == nil do return
		if err != nil {
			wb.sh_report(tasks.t.w, err)
			return
		}
		tasks.is_stale = true
		if x.open do open_file_path(tasks.t.w, x.path)
	}, proc(data: rawptr) {
		x := (^Written)(data)
		wb.sh_drop(x.path)
		free(x, wb.sh_heap())
	})
}

@(private = "file")
Template :: struct {
	id, label, description, text: string,
}

@(private = "file")
TEMPLATES := [?]Template {
	{"others", "Others", "Example to run an arbitrary external command", `{
	"version": "2.0.0",
	"tasks": [
		{
			"label": "echo",
			"type": "shell",
			"command": "echo Hello"
		}
	]
}
`},
	{"odin", "Odin", "Builds the package in this folder", `{
	"version": "2.0.0",
	"tasks": [
		{
			"label": "build",
			"type": "shell",
			"command": "odin build . -debug",
			"group": {
				"kind": "build",
				"isDefault": true
			},
			"problemMatcher": "$odin"
		}
	]
}
`},
	{"dotnetCore", ".NET Core", "Executes .NET Core build command", `{
	"version": "2.0.0",
	"tasks": [
		{
			"label": "build",
			"command": "dotnet",
			"type": "shell",
			"args": [
				"build",
				// Ask dotnet build to generate full paths for file names.
				"/property:GenerateFullPaths=true",
				// Do not generate summary otherwise it leads to duplicate errors in Problems panel
				"/consoleloggerparameters:NoSummary"
			],
			"group": "build",
			"presentation": {
				"reveal": "silent"
			},
			"problemMatcher": "$msCompile"
		}
	]
}
`},
	{"maven", "maven", "Executes common maven commands", `{
	"version": "2.0.0",
	"tasks": [
		{
			"label": "verify",
			"type": "shell",
			"command": "mvn -B verify",
			"group": "build"
		},
		{
			"label": "test",
			"type": "shell",
			"command": "mvn -B test",
			"group": "test"
		}
	]
}
`},
}

// Creates the file from a template that the user picks, or opens it when it exists.
@(private = "file")
open_or_create :: proc(ts: ^Tasks, path: string) {
	x := wb.sh_new(Written)
	x^ = {ts.t.w.id, wb.sh_clone(path), true}
	p := platform.file_service_exists(ts.t.w.services.files, base.uri_file(path, context.temp_allocator))
	defer base.promise_release(p)
	_ = base.promise_then(p, x, proc(data: rawptr, exists: bool, _: base.Error) {
		x := (^Written)(data)
		tasks := tasks_in(x.window)
		if tasks == nil || exists {
			if tasks != nil do open_file_path(tasks.t.w, x.path)
			written_free(x)
			return
		}
		l := pick_list_create()
		for t in TEMPLATES do pick_list_add(l, t.id, t.label, "", t.description)
		pick_show(tasks.t.w, l, {placeholder = "Select a Task Template", sort_by_label = false}, x, proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
			x := (^Written)(data)
			ts := tasks_in(x.window)
			if item == nil || ts == nil do return
			for t in TEMPLATES do if t.id == item.id do write_tasks_file(ts, x.path, t.text, true)
		}, written_free)
	}, written_free)
}

@(private = "file")
written_free :: proc(data: rawptr) {
	x := (^Written)(data)
	wb.sh_drop(x.path)
	free(x, wb.sh_heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Tasks that run when the folder opens

@(private = "file")
gather :: proc(set: ^Task_Set, t: ^Task, seen: ^[dynamic]^Task) {
	if slice.contains(seen[:], t) do return
	append(seen, t)
	for d in t.depends do if other := find_dependency(set, t, d); other != nil do gather(set, other, seen)
}

@(private = "file")
automatic_tasks :: proc(set: ^Task_Set) -> (list: []^Task, signature: string) {
	out := make([dynamic]^Task, context.temp_allocator)
	for t in set.tasks do if t.run_on_open && t.source != .User do append(&out, t)
	if len(out) == 0 do return
	// The consent is for exactly these commands
	all := make([dynamic]^Task, context.temp_allocator)
	for t in out do gather(set, t, &all)
	b := strings.builder_make(context.temp_allocator)
	for t in all {
		fmt.sbprintf(&b, "%s\x00%s\x00", t.key, t.detail)
		if t.launch != nil do strings.write_string(&b, base.js_value_stringify(t.launch, allocator = context.temp_allocator))
		strings.write_string(&b, base.js_value_stringify(t.inputs, allocator = context.temp_allocator))
		strings.write_byte(&b, 0)
	}
	digest := hash.hash_string(.SHA256, strings.to_string(b), context.temp_allocator)
	encoded, _ := hex.encode(digest, context.temp_allocator)
	return out[:], string(encoded)
}

@(private = "file")
run_automatic :: proc(ts: ^Tasks, list: []^Task) {
	for t in list do if active_run(ts, t.key) == nil do base.promise_release(task_execute(ts, t))
}

@(private = "file")
automatic_check :: proc(ts: ^Tasks) {
	w := ts.t.w
	if ts.asked_auto || !wb.workspace_is_trusted(w) || wb.sh_string(w, "task.allowAutomaticTasks", "ask") == "off" do return
	ts.asked_auto = true
	tasks_fetch(ts, nil, proc(ts: ^Tasks, set: ^Task_Set, _: rawptr) {
		w := ts.t.w
		list, signature := automatic_tasks(set)
		if len(list) == 0 || !wb.workspace_is_trusted(w) do return
		stored, _ := platform.storage_service_get(w.services.storage, AUTOMATIC_KEY, .Workspace)
		if stored == signature {
			run_automatic(ts, list)
			return
		}
		if stored == "never" do return
		names := make([]string, len(list), context.temp_allocator)
		for t, i in list do names[i] = t.label
		path, _ := tasks_file_of(ts, list[0])
		Asked :: struct {
			window: int,
			path:   string, // owned
		}
		a := wb.sh_new(Asked)
		a^ = {w.id, wb.sh_clone(path)}
		choices := [3]platform.Prompt_Choice {
			{label = "Allow and Run", data = a, run = proc(data: rawptr) {
				if tasks := tasks_in((^Asked)(data).window); tasks != nil do automatic_allow(tasks)
			}},
			{label = "Never in This Workspace", data = a, run = proc(data: rawptr) {
				if tasks := tasks_in((^Asked)(data).window); tasks != nil do platform.storage_service_store(tasks.t.w.services.storage, AUTOMATIC_KEY, "never", .Workspace, .Machine)
			}},
			{label = "Open File", keep_open = true, data = a, run = proc(data: rawptr) {
				a := (^Asked)(data)
				if tasks := tasks_in(a.window); tasks != nil do open_file_path(tasks.t.w, a.path)
			}},
		}
		_ = w.services.notification.prompt(
			w.services.notification.data, .Info,
			fmt.tprintf("This workspace has tasks (%s) defined (%s) that can launch processes automatically when you open this workspace. Do you want to allow automatic tasks to run in this workspace?", strings.join(names, ", ", context.temp_allocator), path),
			choices[:], {sticky = true}, a, proc(data: rawptr) {
				a := (^Asked)(data)
				wb.sh_drop(a.path)
				free(a, wb.sh_heap())
			},
		)
	})
}

// Remembers the consent for the commands of now and runs them.
@(private = "file")
automatic_allow :: proc(ts: ^Tasks) {
	tasks_fetch(ts, nil, proc(ts: ^Tasks, set: ^Task_Set, _: rawptr) {
		list, signature := automatic_tasks(set)
		if len(list) == 0 || !wb.workspace_is_trusted(ts.t.w) do return
		platform.storage_service_store(ts.t.w.services.storage, AUTOMATIC_KEY, signature, .Workspace, .Machine)
		run_automatic(ts, list)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

@(private = "file")
Named :: struct {
	name: string, // owned
	type: string, // owned
}

@(private = "file")
named_free :: proc(data: rawptr) {
	n := (^Named)(data)
	wb.sh_drop(n.name)
	wb.sh_drop(n.type)
	free(n, wb.sh_heap())
}

@(private = "file")
run_group :: proc(ts: ^Tasks, set: ^Task_Set, group: string) {
	w := ts.t.w
	list := make([dynamic]^Task, context.temp_allocator)
	defaults := make([dynamic]^Task, context.temp_allocator)
	matching := make([dynamic]^Task, context.temp_allocator)
	file := active_file_path(w)
	for t in set.tasks do if t.group == group {
		append(&list, t)
		if t.is_default do append(&defaults, t)
		if t.default_glob != "" && file != "" {
			pattern := variables_resolve_sync(w, task_folder(w, t), t.default_glob)
			if base.glob_match_pattern(pattern, file) do append(&matching, t)
		}
	}
	if len(matching) == 0 do matching = defaults
	folder := active_folder(w)
	if len(matching) > 1 && folder != nil {
		// Of the folder that the user works in
		uri := base.uri_to_string(folder.uri, allocator = context.temp_allocator)
		own := make([dynamic]^Task, context.temp_allocator)
		for t in matching do if t.folder == uri do append(&own, t)
		if len(own) == 1 do matching = own
	}
	if len(matching) == 1 {
		task_run(ts, matching[0])
		return
	}
	if len(matching) > 1 {
		task_pick(ts, set, matching[:], "Select the build task to run" if group == "build" else "Select the test task to run", task_run)
		return
	}
	if len(list) == 0 {
		Configure :: struct {window: int}
		c := wb.sh_new(Configure)
		c.window = w.id
		choices := [1]platform.Prompt_Choice{{label = "Configure Build Task..." if group == "build" else "Configure Test Task...", data = c, run = proc(data: rawptr) {
			if tasks := tasks_in((^Configure)(data).window); tasks != nil do wb.run_command_by_id(tasks.t.w, A + "tasks.configureTaskRunner")
		}}}
		_ = w.services.notification.prompt(w.services.notification.data, .Info, "No build task to run found." if group == "build" else "No test task to run found.", choices[:], {}, c, free_ref)
		return
	}
	task_pick(ts, set, list[:], "Select the build task to run" if group == "build" else "Select the test task to run", task_run)
}

// Lets the user pick a running task; with one it is chosen at once.
@(private = "file")
pick_active :: proc(ts: ^Tasks, title: string, call: proc(w: ^wb.Workbench, run: int), all := "") {
	if len(ts.runs) == 0 {
		platform.notification_service_info(ts.t.w.services.notification, "No task is currently running")
		return
	}
	if len(ts.runs) == 1 {
		call(ts.t.w, ts.runs[0].id)
		return
	}
	l := pick_list_create()
	for r in ts.runs do pick_list_add(l, wb.sh_int(r.id), task_title(ts.t.w, r.task), "", r.task.detail)
	if all != "" do pick_list_add(l, "all", all)
	pick_show(ts.t.w, l, {placeholder = title, sort_by_label = false}, rawptr(call), proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		if item == nil do return
		call := (proc(w: ^wb.Workbench, run: int))(data)
		tasks := tasks_in(w.id)
		if tasks == nil do return
		if item.id != "all" {
			call(w, parse_id(item.id))
			return
		}
		ids := make([dynamic]int, context.temp_allocator)
		for r in tasks.runs do append(&ids, r.id)
		for id in ids do call(w, id)
	})
}

@(private = "file")
run_by_id :: proc(w: ^wb.Workbench, id: int) -> ^Task_Run {
	ts := tasks_in(w.id)
	if ts != nil do for r in ts.runs do if r.id == id do return r
	return nil
}

@(private = "file")
command :: proc(id, title: string, run: Run, menus: []platform.Action2_Menu = nil, mnemonic := "", key_mac: u32 = 0, when_key := "", precondition := "", trust := true, icon := base.Theme_Icon{}) {
	rules := [1]platform.Keybinding_Rule{{keys = {primary = key_mac}, when_ = expr(when_key)}}
	wb.register_command({
		id = id, title = title, mnemonic_title = mnemonic, category = "Tasks", palette = true, menus = menus, keybindings = rules[:] if key_mac != 0 else nil,
		precondition = expr(precondition), requires_trust = trust, icon = icon, run = run,
	})
}

@(private)
register_task_actions :: proc() {
	BAR :: platform.MENU_MENUBAR_TERMINAL_MENU
	menu :: proc(id: platform.Menu_Id, group: string, order: f64, when_ := "") -> platform.Action2_Menu {return {id = id, group = group, order = order, when_ = expr(when_)}}
	command(A + "tasks.runTask", "Run Task", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		ts := tasks_in(w.id)
		if ts == nil do return nil
		n := wb.sh_new(Named)
		n.name, n.type = wb.sh_clone(arg_text(args, "task")), wb.sh_clone(js_text(arg_object(args), "type"))
		tasks_fetch(ts, n, proc(ts: ^Tasks, set: ^Task_Set, data: rawptr) {
			n := (^Named)(data)
			if n.name != "" do for t in set.tasks do if t.label == n.name && (n.type == "" || t.type == n.type) {
				task_run(ts, t)
				return
			}
			task_pick(ts, set, set.tasks[:], "Select the task to run", task_run, .All if wb.sh_bool(ts.t.w, "task.quickOpen.showAll") else .Grouped)
		}, named_free)
		return nil
	}, {menu(BAR, "2_run", 1), menu(platform.MENU_VIEW_TITLE, "8_run", 4, "view == 'terminal'")}, "&&Run Task...")
	command(A + "tasks.build", "Run Build Task", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if ts := tasks_in(w.id); ts != nil do tasks_fetch(ts, nil, proc(ts: ^Tasks, set: ^Task_Set, _: rawptr) {run_group(ts, set, "build")})
		return nil
	}, {menu(BAR, "2_run", 2)}, "Run &&Build Task...", key(.Key_B, CMD | SHIFT))
	command(A + "tasks.test", "Run Test Task", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if ts := tasks_in(w.id); ts != nil do tasks_fetch(ts, nil, proc(ts: ^Tasks, set: ^Task_Set, _: rawptr) {run_group(ts, set, "test")})
		return nil
	})
	command(A + "tasks.reRunTask", "Rerun Last Task", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if ts := tasks_in(w.id); ts != nil do tasks_fetch(ts, nil, proc(ts: ^Tasks, set: ^Task_Set, _: rawptr) {
			key_ := ts.last_key if ts.last_key != "" else ts.recent[0] if len(ts.recent) > 0 else ""
			if t := task_find(set, key_); t != nil do task_run(ts, t)
			else do wb.run_command_by_id(ts.t.w, A + "tasks.runTask")
		})
		return nil
	})
	command(A + "tasks.rerunForActiveTerminal", "Rerun Task", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		ts := tasks_in(w.id)
		i := current(w)
		if ts == nil || i == nil do return nil
		for r in ts.runs do if r.instance == i.id {
			run_terminate(r, true)
			return nil
		}
		for x in ts.terminals do if x.instance == i.id {
			n := wb.sh_new(Named)
			n.name = wb.sh_clone(x.key)
			tasks_fetch(ts, n, proc(ts: ^Tasks, set: ^Task_Set, data: rawptr) {
				if t := task_find(set, (^Named)(data).name); t != nil do task_run(ts, t)
				else do platform.notification_service_info(ts.t.w.services.notification, "This task does not exist any more.")
			}, named_free)
			return nil
		}
		return nil
	}, {menu(platform.MENU_TERMINAL_INSTANCE_CONTEXT, "1_create", 4, "taskTerminalActive")}, "", key(.Key_R, CTRL | SHIFT), "terminalFocus && taskTerminalActive", icon = platform.register_icon("rerun-task", base.CODICON_REFRESH, "View icon of the rerun task."))
	command(A + "tasks.showTasks", "Show Running Tasks", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if ts := tasks_in(w.id); ts != nil do pick_active(ts, "Select the task to show its output", proc(w: ^wb.Workbench, run: int) {
			if r := run_by_id(w, run); r != nil do terminal_show(w, r.instance)
		})
		return nil
	}, {menu(BAR, "3_manage", 1, "taskRunning")}, "Show Runnin&&g Tasks...", trust = false)
	command(A + "tasks.restartTask", "Restart Running Task", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if ts := tasks_in(w.id); ts != nil do pick_active(ts, "Select the task to restart", proc(w: ^wb.Workbench, run: int) {
			if r := run_by_id(w, run); r != nil do run_terminate(r, true)
		}, "All Running Tasks")
		return nil
	}, {menu(BAR, "3_manage", 2, "taskRunning")}, "R&&estart Running Task...")
	command(A + "tasks.terminate", "Terminate Task", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		ts := tasks_in(w.id)
		if ts == nil do return nil
		if name := arg_text(args, "task"); name != "" {
			if name == "terminateAll" {
				for len(ts.runs) > 0 {
					before := len(ts.runs)
					run_terminate(ts.runs[0])
					if len(ts.runs) >= before do break
				}
				return nil
			}
			for r in ts.runs do if r.task.label == name {
				run_terminate(r)
				return nil
			}
		}
		pick_active(ts, "Select a task to terminate", proc(w: ^wb.Workbench, run: int) {
			if r := run_by_id(w, run); r != nil do run_terminate(r)
		}, "All Running Tasks")
		return nil
	}, {menu(BAR, "3_manage", 3, "taskRunning")}, "&&Terminate Task...", trust = false)
	command(A + "tasks.showLog", "Show Task Log", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		ts := tasks_in(w.id)
		if ts == nil do return nil
		text := strings.to_string(ts.log)
		base.promise_release(w.editors.open(w.editors.data, {contents = text if text != "" else "No task ran in this window yet.\n", language_id = "log", label = "Tasks"}, .Active_Group))
		return nil
	}, trust = false)
	command(A + "tasks.configureTaskRunner", "Configure Task", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if ts := tasks_in(w.id); ts != nil do tasks_fetch(ts, nil, proc(ts: ^Tasks, set: ^Task_Set, _: rawptr) {
			w := ts.t.w
			l := pick_list_create()
			tasks := slice.clone(set.tasks[:], context.temp_allocator)
			task_order(tasks)
			for f in w.workspace.folders {
				uri := base.uri_to_string(f.uri, allocator = context.temp_allocator)
				if len(w.workspace.folders) > 1 do pick_list_separator(l, f.name)
				for t in tasks do if t.folder == uri do pick_list_add(l, t.key, t.label, "configured" if t.source != .Detected else "", t.detail)
				configured := false
				for t in tasks do if t.folder == uri && t.source == .Folder do configured = true
				path := base.posix_join(base.uri_fs_path(f.uri, context.temp_allocator), ".vscode/tasks.json", allocator = context.temp_allocator)
				pick_list_add(l, strings.concatenate({"file:", path}, context.temp_allocator), "$(gear) Open tasks.json file" if configured else "$(plus) Create tasks.json file from template", f.name if len(w.workspace.folders) > 1 else "")
			}
			pick_list_add(l, strings.concatenate({"file:", user_tasks_path()}, context.temp_allocator), "$(gear) Open user tasks")
			pick_show(w, l, {placeholder = "Select a task to configure", match_on_description = true, sort_by_label = false}, configure_pick(set, w.id), proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
				p := (^Task_Pick)(data)
				ts := tasks_in(p.window)
				if item == nil || ts == nil do return
				if strings.has_prefix(item.id, "file:") do open_or_create(ts, item.id[5:])
				else if t := task_find(p.set, item.id); t != nil do configure_task(ts, t, nil)
			}, configure_free)
		})
		return nil
	}, {menu(BAR, "4_configure", 1), menu(platform.MENU_VIEW_TITLE, "9_configure", 3, "view == 'terminal'")}, "&&Configure Tasks...")
	configure_default: Run : proc(data: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		ts := tasks_in(w.id)
		if ts == nil do return nil
		tasks_fetch(ts, data, proc(ts: ^Tasks, set: ^Task_Set, data: rawptr) {
			if data == nil do task_pick(ts, set, set.tasks[:], "Select a task to be used as the default build task", proc(ts: ^Tasks, task: ^Task) {set_default(ts, task, "build")})
			else do task_pick(ts, set, set.tasks[:], "Select a task to be used as the default test task", proc(ts: ^Tasks, task: ^Task) {set_default(ts, task, "test")})
		})
		return nil
	}
	wb.register_command({id = A + "tasks.configureDefaultBuildTask", title = "Configure Default Build Task", mnemonic_title = "Configure De&&fault Build Task...", category = "Tasks", palette = true, requires_trust = true, menus = {menu(BAR, "4_configure", 2)}, run = configure_default})
	@(static) is_test := true
	wb.register_command({id = A + "tasks.configureDefaultTestTask", title = "Configure Default Test Task", category = "Tasks", palette = true, requires_trust = true, data = &is_test, run = configure_default})
	command(A + "tasks.openUserTasks", "Open User Tasks", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if ts := tasks_in(w.id); ts != nil do open_or_create(ts, user_tasks_path())
		return nil
	}, trust = false)
	command(A + "tasks.openWorkspaceFileTasks", "Open Workspace Tasks", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if uri, ok := w.workspace.configuration.?; ok do open_file_path(w, base.uri_fs_path(uri, context.temp_allocator))
		return nil
	}, precondition = "workbenchState == 'workspace'", trust = false)
	command(A + "tasks.manageAutomaticRunning", "Manage Automatic Tasks", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		l := pick_list_create()
		pick_list_add(l, "allow", "Allow Automatic Tasks", "", "The commands that tasks.json has now. After changes you are asked again.")
		pick_list_add(l, "never", "Disallow Automatic Tasks")
		pick_show(w, l, {placeholder = "Automatic tasks of this workspace", sort_by_label = false}, nil, proc(_: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
			ts := tasks_in(w.id)
			if item == nil || ts == nil do return
			if item.id == "allow" do automatic_allow(ts)
			else do platform.storage_service_store(w.services.storage, AUTOMATIC_KEY, "never", .Workspace, .Machine)
		})
		return nil
	})
	register_task_quick_access()
}

@(private = "file")
configure_pick :: proc(set: ^Task_Set, window: int) -> ^Task_Pick {
	p := wb.sh_new(Task_Pick)
	p.set, p.window = task_set_retain(set), window
	return p
}

@(private = "file")
configure_free :: proc(data: rawptr) {
	p := (^Task_Pick)(data)
	task_set_release(p.set)
	free(p, wb.sh_heap())
}

@(private = "file")
set_default :: proc(ts: ^Tasks, task: ^Task, kind: string) {
	changes := base.js_object_create(context.temp_allocator)
	group := base.js_object_create(context.temp_allocator)
	base.js_object_set(group, "kind", kind)
	base.js_object_set(group, "isDefault", true)
	base.js_object_set(changes, "group", group)
	configure_task(ts, task, changes, open = true, default_group = kind)
}

// ---------------------------------------------------------------------------------------------------------------------
// "task " in quick open

@(private = "file")
Task_Provider :: struct {
	using picker: platform_ui.Picker_Quick_Access_Provider, // first field
	w:            ^wb.Workbench,
}

@(private = "file")
Task_Item :: struct {
	using access: platform_ui.Quick_Access_Item, // first field
	window:       int,
	key:          string,
}

@(private = "file")
TASK_HELP := [?]platform_ui.Quick_Access_Help{{description = "Run Task", command_id = A + "tasks.runTask"}}

@(private = "file")
register_task_quick_access :: proc() {
	wb.register_disposable(platform_ui.quick_access_register_provider({
		prefix = "task ", placeholder = "Type the name of a task to run.", help_entries = TASK_HELP[:], context_key = "inTasksPicker",
		create = proc(services: ^platform.Services) -> platform_ui.Quick_Access_Provider {
			p := wb.sh_new(Task_Provider)
			p.prefix, p.w = "task ", wb.workbench_of(services)
			p.get_picks = task_picks
			return platform_ui.picker_quick_access_provider(p, proc(data: rawptr) {free(data, wb.sh_heap())})
		},
	}))
}

@(private = "file")
task_picks :: proc(p: ^platform_ui.Picker_Quick_Access_Provider, filter: string, _: ^base.Disposable_Store, _: base.Cancellation_Token, _: ^platform_ui.Quick_Access_Run_Options) -> platform_ui.Picks_Result {
	w := (^Task_Provider)(p).w
	ts := tasks_in(w.id)
	if ts == nil do return platform_ui.Picks{}
	Answer :: struct {
		filter: string, // owned
		out:    ^base.Promise(platform_ui.Picks_Answer),
	}
	a := wb.sh_new(Answer)
	a^ = {wb.sh_clone(filter), base.promise_create(platform_ui.Picks_Answer)}
	out := base.promise_retain(a.out)
	tasks_fetch(ts, a, proc(ts: ^Tasks, set: ^Task_Set, data: rawptr) {
		a := (^Answer)(data)
		h := wb.sh_heap()
		arena := wb.sh_new(mem.Dynamic_Arena)
		mem.dynamic_arena_init(arena, h, h)
		alloc := mem.dynamic_arena_allocator(arena)
		list := make([dynamic]^platform_ui.Quick_Pick_Item, alloc)
		tasks := slice.clone(set.tasks[:], context.temp_allocator)
		task_order(tasks)
		filter16 := text16(a.filter)
		for t in tasks do if !t.hide {
			label := base.string_to_utf16(t.label, alloc)
			matches, ok := base.matches_fuzzy(filter16, label, true, alloc)
			if !ok && len(filter16) > 0 do continue
			item := new(Task_Item, alloc)
			item.label, item.highlights.label = label, matches
			item.detail = base.string_to_utf16(t.detail, alloc)
			if f := task_folder(ts.t.w, t); f != nil && len(ts.t.w.workspace.folders) > 1 do item.description = base.string_to_utf16(f.name, alloc)
			item.window, item.key = ts.t.w.id, strings.clone(t.key, alloc)
			item.accept = proc(item: ^platform_ui.Quick_Access_Item, _: platform_ui.Key_Mods, _: platform_ui.Quick_Pick_Accept_Event) {
				pick := (^Task_Item)(item)
				tasks := tasks_in(pick.window)
				if tasks == nil do return
				n := wb.sh_new(Named)
				n.name = wb.sh_clone(pick.key)
				tasks_fetch(tasks, n, proc(ts: ^Tasks, set: ^Task_Set, data: rawptr) {
					t := task_find(set, (^Named)(data).name)
					if t == nil do return
					if wb.workspace_is_trusted(ts.t.w) do task_run(ts, t)
					else do trust_and_run(ts, t)
				}, named_free)
			}
			append(&list, item)
		}
		base.promise_resolve(a.out, platform_ui.Picks_Answer(platform_ui.Picks{items = list[:], data = arena, drop = proc(data: rawptr, _: []^platform_ui.Quick_Pick_Item) {
			arena := (^mem.Dynamic_Arena)(data)
			mem.dynamic_arena_destroy(arena)
			free(arena, wb.sh_heap())
		}}))
	}, proc(data: rawptr) {
		a := (^Answer)(data)
		if !base.promise_is_settled(a.out) do base.promise_resolve(a.out, platform_ui.Picks_Answer(platform_ui.Picks{}))
		base.promise_release(a.out)
		wb.sh_drop(a.filter)
		free(a, wb.sh_heap())
	})
	return out
}

// Only tasks of the user exist in an untrusted workspace, and those do not run in it either.
@(private = "file")
trust_and_run :: proc(ts: ^Tasks, t: ^Task) {
	p := wb.workspace_request_trust(ts.t.w, "Running tasks requires executing code")
	defer base.promise_release(p)
	_ = wb.sh_then(p, task_ref(ts, t), proc(data: rawptr, trusted: bool, _: base.Error) {
		r := (^Task_Ref)(data)
		if tasks := tasks_in(r.window); tasks != nil && trusted do task_run(tasks, r.task)
	}, task_ref_free)
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings

@(private = "file")
ON_OFF := [?]base.Js_Value{"on", "off"}
@(private = "file")
SAVE_MODES := [?]base.Js_Value{"always", "never", "prompt"}
@(private = "file")
SAVE_TEXTS := [?]string{"Always saves all editors before running.", "Never saves editors before running.", "Prompts whether to save editors before running."}
@(private = "file")
AUTOMATIC := [?]base.Js_Value{"ask", "off"}
@(private = "file")
AUTOMATIC_TEXTS := [?]string{"Ask before tasks run when a folder opens, once for each set of commands.", "Never run tasks when a folder opens."}
@(private = "file")
MANAGERS := [?]base.Js_Value{"auto", "npm", "yarn", "pnpm", "bun"}

@(private)
register_task_settings :: proc() {
	automatic := wb.setting_enum("task.allowAutomaticTasks", "Controls tasks that want to run when a folder opens. They never run in an untrusted workspace.", "ask", AUTOMATIC[:], AUTOMATIC_TEXTS[:], .Application)
	automatic.schema.restricted = true
	manager := wb.setting_enum("npm.packageManager", "The package manager used to run scripts. auto: by the lock file.", "auto", MANAGERS[:])
	manager.schema.restricted = true
	exclude := wb.Setting{"npm.exclude", {type = {.Array}, description = "Configure glob patterns for folders that should be excluded from automatic script detection.", default = base.js_array_create(wb.sh_heap()), scope = .Resource}}
	wb.register_settings("task", "Tasks", 101, {
		{"task.problemMatchers.neverPrompt", {type = {.Boolean, .Object}, description = "Configures whether to show the problem matcher prompt when running a task. Set to true to never prompt, or use a dictionary of task types to turn off prompting only for specific task types.", default = false}},
		wb.setting_enum("task.autoDetect", "Controls the detection of tasks in package.json, Makefile, Cargo.toml and Odin packages.", "on", ON_OFF[:]),
		wb.setting_number("task.quickOpen.history", "Controls the number of recent items tracked in task quick open dialog.", 30, 0, 30),
		wb.setting_bool("task.quickOpen.detail", "Controls whether to show the task detail for tasks that have a detail in task quick picks, such as Run Task.", true),
		wb.setting_bool("task.quickOpen.skip", "Controls whether the task quick pick is skipped when there is only one task to pick from.", false),
		wb.setting_bool("task.quickOpen.showAll", "Causes the Tasks: Run Task command to use the \"show all\" behavior instead of the two level picker where tasks are grouped by type.", false),
		automatic,
		wb.setting_enum("task.saveBeforeRun", "Save all dirty editors before running a task.", "always", SAVE_MODES[:], SAVE_TEXTS[:]),
		wb.setting_enum("npm.autoDetect", "Controls whether npm scripts should be automatically detected.", "on", ON_OFF[:]),
		manager,
		exclude,
		wb.setting_enum("make.autoDetect", "Controls whether targets of makefiles should be automatically detected.", "on", ON_OFF[:]),
		wb.setting_enum("cargo.autoDetect", "Controls whether tasks of cargo should be automatically detected.", "on", ON_OFF[:]),
		wb.setting_enum("odin.autoDetect", "Controls whether tasks of Odin packages should be automatically detected.", "on", ON_OFF[:]),
	})
}
