// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/tasks/common/{tasks,taskConfiguration}.ts (MIT)
// What a task is, and how tasks.json (version 2.0.0) becomes tasks.
package wb_terminal

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private)
Task_Source :: enum u8 {
	Folder, // .vscode/tasks.json
	Workspace_File, // "tasks" of the .code-workspace file
	User, // tasks.json of the user
	Detected, // package.json, Makefile, Cargo.toml, *.odin
}

@(private)
Task_Reveal :: enum u8 {
	Always,
	Silent, // when something went wrong
	Never,
}

@(private)
Reveal_Problems :: enum u8 {
	Never,
	On_Problem,
	Always,
}

@(private)
Task_Panel :: enum u8 {
	Shared, // with other tasks
	Dedicated, // only for this task
	New, // a new terminal every time
}

@(private)
Presentation :: struct {
	echo, focus, clear, close, show_reuse_message: bool,
	reveal:          Task_Reveal,
	reveal_problems: Reveal_Problems,
	panel:           Task_Panel,
	group:           string, // split with other terminals of this group
}

@(private)
Instance_Policy :: enum u8 {
	Prompt,
	Silent,
	Warn,
	Terminate_Newest,
	Terminate_Oldest,
}

@(private)
Dependency :: struct {
	label:      string,
	definition: ^base.Js_Object, // instead of a label: {type, ...}
}

// Lives in the arena of its set.
@(private)
Task :: struct {
	set:             ^Task_Set,
	source:          Task_Source,
	folder:          string, // uri of the folder of the workspace; "" for tasks of the user and of the workspace file
	index:           int, // in "tasks" of its file
	label:           string,
	key:             string, // the same in every session
	type:            string, // "shell", "process" or "npm", "make", "cargo", "odin"
	is_shell:        bool,
	// {command, args, cwd, env, shell, shellArgs}: every string may contain variables
	launch:          ^base.Js_Object, // nil: only dependencies
	group:           string, // "build", "test", "clean", "none", ""
	is_default:      bool, // of its group
	default_glob:    string, // default while the active file matches
	presentation:    Presentation,
	matchers:        []^Problem_Matcher,
	has_matchers:    bool, // "problemMatcher" is written down, maybe as an empty list
	is_background:   bool,
	run_on_open:     bool,
	reevaluate:      bool, // the variables on every run again
	instance_limit:  int,
	policy:          Instance_Policy,
	depends:         []Dependency,
	in_sequence:     bool,
	detail:          string,
	hide:            bool,
	icon, color:     string,
	definition:      ^base.Js_Object, // detected and customized tasks: {type, script, ...}
	inputs:          base.Js_Value, // of its file
}

// The tasks of one reading of all files. Running tasks keep their set.
@(private)
Task_Set :: struct {
	refs:     int,
	pool:     Matcher_Pool,
	tasks:    [dynamic]^Task,
	problems: [dynamic]string, // owned; what is wrong in the files
}

@(private)
task_set_create :: proc() -> ^Task_Set {
	s := wb.sh_new(Task_Set)
	s.refs = 1
	s.tasks.allocator, s.problems.allocator = wb.sh_heap(), wb.sh_heap()
	pool_init(&s.pool)
	s.pool.problems = &s.problems
	return s
}

@(private)
task_set_retain :: proc(s: ^Task_Set) -> ^Task_Set {
	s.refs += 1
	return s
}

@(private)
task_set_release :: proc(s: ^Task_Set) {
	if s == nil do return
	s.refs -= 1
	if s.refs > 0 do return
	for p in s.problems do wb.sh_drop(p)
	delete(s.problems)
	delete(s.tasks)
	pool_destroy(&s.pool)
	free(s, wb.sh_heap())
}

@(private)
task_arena :: proc(s: ^Task_Set) -> mem.Allocator {return mem.dynamic_arena_allocator(&s.pool.arena)}

@(private)
complain :: proc(s: ^Task_Set, format: string, args: ..any) {append(&s.problems, fmt.aprintf(format, ..args, allocator = wb.sh_heap()))}

// The name of its folder follows in a workspace with several.
@(private)
task_title :: proc(w: ^wb.Workbench, t: ^Task) -> string {
	if t.folder == "" || len(w.workspace.folders) < 2 do return t.label
	if f := task_folder(w, t); f != nil do return fmt.tprintf("%s (%s)", t.label, f.name)
	return t.label
}

@(private)
task_folder :: proc(w: ^wb.Workbench, t: ^Task) -> ^platform.Workspace_Folder {
	for f in w.workspace.folders do if t.folder != "" && base.uri_to_string(f.uri, allocator = context.temp_allocator) == t.folder do return f
	return nil
}

@(private)
task_find :: proc(s: ^Task_Set, key: string) -> ^Task {
	if s != nil do for t in s.tasks do if t.key == key do return t
	return nil
}

DEFAULT_PRESENTATION :: Presentation{echo = true, show_reuse_message = true}

@(private = "file")
parse_presentation :: proc(o: ^base.Js_Object, before: Presentation, a: mem.Allocator) -> Presentation {
	p := before
	if o == nil do return p
	p.echo, p.focus, p.clear, p.close = js_flag(o, "echo", p.echo), js_flag(o, "focus", p.focus), js_flag(o, "clear", p.clear), js_flag(o, "close", p.close)
	p.show_reuse_message = js_flag(o, "showReuseMessage", p.show_reuse_message)
	switch js_text(o, "reveal") {
	case "always": p.reveal = .Always
	case "silent": p.reveal = .Silent
	case "never": p.reveal = .Never
	}
	switch js_text(o, "revealProblems") {
	case "always": p.reveal_problems = .Always
	case "onProblem": p.reveal_problems = .On_Problem
	case "never": p.reveal_problems = .Never
	}
	switch js_text(o, "panel") {
	case "shared": p.panel = .Shared
	case "dedicated": p.panel = .Dedicated
	case "new": p.panel = .New
	}
	if group := js_text(o, "group"); group != "" do p.group = strings.clone(group, a)
	return p
}

// The members of `over` on top of those of `under`, one level deep for "options" and "presentation". Values are borrowed.
@(private = "file")
overlay :: proc(under, over: ^base.Js_Object, nested := true) -> ^base.Js_Object {
	out := base.js_object_create(context.temp_allocator)
	for o in ([2]^base.Js_Object{under, over}) do if o != nil {
		cursor: base.Js_Map_Cursor
		for {
			key, value := base.js_map_next(&o.props, &cursor) or_break
			if nested && (key == "options" || key == "presentation" || key == "env") {
				old, new_: ^base.Js_Object
				old, _ = base.js_object_get(out, key).(^base.Js_Object)
				new_, _ = value.(^base.Js_Object)
				if old != nil && new_ != nil {
					base.js_map_set(&out.props, key, base.Js_Value(overlay(old, new_)))
					continue
				}
			}
			base.js_map_set(&out.props, key, value)
		}
	}
	return out
}

@(private = "file")
PLATFORM_KEY :: "osx" when ODIN_OS == .Darwin else "windows" when ODIN_OS == .Windows else "linux"

// The tasks of a file. `root` has "tasks" and "inputs"; it is borrowed for the call.
@(private)
parse_tasks :: proc(s: ^Task_Set, root: ^base.Js_Object, source: Task_Source, folder: string, file: string) {
	a := task_arena(s)
	if version := js_text(root, "version"); version != "" && version != "2.0.0" {
		complain(s, "%s: The task version %s is not supported. Use the version 2.0.0.", file, version)
		return
	}
	folder_copy := strings.clone(folder, a)
	inputs := base.js_value_clone(base.js_object_get(root, "inputs"), a)

	// What stands beside "tasks" are the defaults of all tasks
	globals := base.js_object_create(context.temp_allocator)
	for key in ([]string{"type", "options", "presentation", "problemMatcher", "isBackground", "isShellCommand"}) {
		if base.js_object_has(root, key) do base.js_map_set(&globals.props, key, base.js_object_get(root, key))
	}
	if platform_root := js_object(root, PLATFORM_KEY); platform_root != nil do globals = overlay(globals, platform_root)

	// Patterns and matchers of this file by name
	items := js_items(root, "tasks")
	if len(items) == 0 {
		if command := js_text(root, "command"); command != "" {
			single := overlay(root, nil)
			if js_text(single, "label") == "" do base.js_map_set(&single.props, "label", base.Js_Value(command))
			if t := parse_task(s, single, globals, source, folder_copy, 0, file); t != nil {
				t.inputs = inputs
				append(&s.tasks, t)
			}
		}
		return
	}
	first := len(s.tasks)
	for item, index in items {
		o, ok := item.(^base.Js_Object)
		if !ok do continue
		t := parse_task(s, o, globals, source, folder_copy, index, file)
		if t == nil do continue
		t.inputs = inputs
		// The later one of two tasks with one name wins
		for old, i in s.tasks[first:] do if old.label == t.label {
			ordered_remove(&s.tasks, first + i)
			break
		}
		append(&s.tasks, t)
	}
	// Names that say it all
	for kind in ([2]string{"build", "test"}) {
		has := false
		for t in s.tasks[first:] do if t.group == kind do has = true
		if !has do for t in s.tasks[first:] do if t.group == "" && t.label == kind do t.group = kind
	}
}

@(private = "file")
parse_task :: proc(s: ^Task_Set, own, globals: ^base.Js_Object, source: Task_Source, folder: string, index: int, file: string) -> ^Task {
	a := task_arena(s)
	o := overlay(globals, own)
	if platform_part := js_object(own, PLATFORM_KEY); platform_part != nil do o = overlay(o, platform_part)
	t := new(Task, a)
	t.set, t.source, t.folder, t.index = s, source, folder, index
	t.type = strings.clone(js_text(o, "type"), a)
	t.instance_limit, t.reevaluate = 1, true
	t.presentation = parse_presentation(js_object(o, "presentation"), DEFAULT_PRESENTATION, a)

	label := js_text(o, "label")
	if label == "" do label = js_text(o, "taskName")
	custom := t.type != "" && t.type != "shell" && t.type != "process"
	if t.type == "" do t.type = "shell" if js_flag(o, "isShellCommand", source != .Detected && base.js_object_has(root_shell(o), "shell")) else "process"
	if custom {
		launch, default_label, ok := launch_of_definition(o, a)
		if !ok {
			complain(s, "%s: There is no task provider for tasks of type \"%s\".", file, t.type)
			return nil
		}
		t.launch, t.is_shell = launch, true
		t.definition, _ = base.js_value_clone(own, a).(^base.Js_Object)
		if label == "" do label = default_label
	} else {
		t.is_shell = t.type == "shell"
		command := base.js_object_get(o, "command")
		if command == nil do if label != "" && js_text(own, "taskName") != "" && !base.js_object_has(o, "dependsOn") do command = base.Js_Value(js_text(globals, "command"))
		has_command := false
		#partial switch v in command {
		case string: has_command = v != ""
		case ^base.Js_Object, ^base.Js_Array: has_command = true
		}
		if has_command {
			t.launch = base.js_object_create(a)
			base.js_object_set(t.launch, "command", base.js_value_clone(command, a))
			if base.js_object_has(o, "args") do base.js_object_set(t.launch, "args", base.js_value_clone(base.js_object_get(o, "args"), a))
		}
		if label == "" do label, _ = command.(string)
	}
	if label == "" {
		complain(s, "%s: Error: a task must provide a label property. The task will be ignored.", file)
		return nil
	}
	t.label = strings.clone(label, a)
	if t.launch != nil {
		if options := js_object(o, "options"); options != nil {
			if cwd := js_text(options, "cwd"); cwd != "" do js_put_text(t.launch, "cwd", cwd, a)
			if env := js_object(options, "env"); env != nil do base.js_object_set(t.launch, "env", base.js_value_clone(env, a))
			if shell := js_object(options, "shell"); shell != nil {
				js_put_text(t.launch, "shell", js_text(shell, "executable"), a)
				if base.js_object_has(shell, "args") do base.js_object_set(t.launch, "shellArgs", base.js_value_clone(base.js_object_get(shell, "args"), a))
			}
		}
	}

	#partial switch group in base.js_object_get(o, "group") {
	case string: t.group = strings.clone(group, a)
	case ^base.Js_Object:
		t.group = strings.clone(js_text(group, "kind"), a)
		#partial switch d in base.js_object_get(group, "isDefault") {
		case bool: t.is_default = d
		case string: t.default_glob = strings.clone(d, a)
		}
	}
	if base.js_object_has(o, "problemMatcher") {
		t.has_matchers = true
		t.matchers = parse_problem_matchers(&s.pool, base.js_object_get(o, "problemMatcher"))
	} else if custom do t.matchers = parse_problem_matchers(&s.pool, default_matcher(t.type))
	t.is_background = js_flag(o, "isBackground")
	if run := js_object(o, "runOptions"); run != nil {
		t.reevaluate = js_flag(run, "reevaluateOnRerun", true)
		t.run_on_open = js_text(run, "runOn") == "folderOpen"
		t.instance_limit = max(js_int(run, "instanceLimit", 1), 1)
		switch js_text(run, "instancePolicy") {
		case "silent": t.policy = .Silent
		case "warn": t.policy = .Warn
		case "terminateNewest": t.policy = .Terminate_Newest
		case "terminateOldest": t.policy = .Terminate_Oldest
		}
	}
	depends := make([dynamic]Dependency, a)
	one :: proc(list: ^[dynamic]Dependency, value: base.Js_Value, a: mem.Allocator) {
		#partial switch v in value {
		case string: append(list, Dependency{label = strings.clone(v, a)})
		case ^base.Js_Object:
			definition, _ := base.js_value_clone(v, a).(^base.Js_Object)
			append(list, Dependency{label = js_text(definition, "task"), definition = definition if js_text(definition, "type") != "" else nil})
		}
	}
	if list, ok := base.js_object_get(o, "dependsOn").(^base.Js_Array); ok {
		for item in list.items do one(&depends, item, a)
	} else do one(&depends, base.js_object_get(o, "dependsOn"), a)
	t.depends = depends[:]
	t.in_sequence = js_text(o, "dependsOrder") == "sequence"
	if t.launch == nil && len(t.depends) == 0 {
		complain(s, "%s: Error: the task '%s' neither specifies a command nor a dependsOn property. The task will be ignored.", file, label)
		return nil
	}
	t.detail, t.hide = strings.clone(js_text(o, "detail"), a), js_flag(o, "hide")
	if icon := js_object(o, "icon"); icon != nil do t.icon, t.color = strings.clone(js_text(icon, "id"), a), strings.clone(js_text(icon, "color"), a)
	t.key = fmt.aprintf("%v|%s|%s", source, folder, t.label, allocator = a)
	return t
}

@(private = "file")
root_shell :: proc(o: ^base.Js_Object) -> ^base.Js_Object {
	options := js_object(o, "options")
	return options if options != nil else o
}

// ---------------------------------------------------------------------------------------------------------------------
// Detected tasks. Their definition is what a user can write into tasks.json to change them.

@(private)
default_matcher :: proc(type: string) -> base.Js_Value {
	switch type {
	case "cargo": return "$rustc"
	case "odin": return "$odin"
	}
	return nil
}

@(private = "file")
put_args :: proc(launch: ^base.Js_Object, args: []string, a: mem.Allocator) {
	list := base.js_array_create(a)
	for s in args do append(&list.items, base.js_string(s, a))
	base.js_object_set(launch, "args", list)
}

// How to run {type: "npm", script, path, packageManager} and its like, and the usual label.
@(private)
launch_of_definition :: proc(o: ^base.Js_Object, a: mem.Allocator) -> (launch: ^base.Js_Object, label: string, ok: bool) {
	path := js_text(o, "path")
	suffix := strings.concatenate({" - ", strings.trim_suffix(path, "/")}, a) if path != "" else ""
	launch = base.js_object_create(a)
	folder := "${workspaceFolder}"
	if path != "" do folder = base.posix_join(folder, path, allocator = a)
	js_put_text(launch, "cwd", folder, a)
	args := make([dynamic]string, context.temp_allocator)
	name := ""
	switch js_text(o, "type") {
	case "npm":
		name = js_text(o, "script")
		manager := js_text(o, "packageManager")
		js_put_text(launch, "command", manager if manager != "" else "npm", a)
		if name == "install" do append(&args, "install")
		else do append(&args, "run", name)
	case "make":
		name = js_text(o, "target")
		js_put_text(launch, "command", "make", a)
		if name != "" do append(&args, name)
	case "cargo":
		name = js_text(o, "command")
		js_put_text(launch, "command", "cargo", a)
		append(&args, name)
	case "odin":
		name = js_text(o, "command")
		package_ := js_text(o, "package")
		js_put_text(launch, "command", "odin", a)
		append(&args, name, package_ if package_ != "" else ".")
		if package_ != "" && package_ != "." do name = strings.concatenate({name, " ", package_}, a)
	case: return nil, "", false
	}
	if name == "" do return nil, "", false
	for extra in js_strings(base.js_object_get(o, "args")) do append(&args, extra)
	put_args(launch, args[:], a)
	return launch, strings.concatenate({js_text(o, "type"), ": ", name, suffix}, a), true
}

// Whether both describe the same script, target or command.
@(private)
same_definition :: proc(x, y: ^base.Js_Object) -> bool {
	if x == nil || y == nil do return false
	for key in ([]string{"type", "script", "target", "command", "package", "path"}) {
		// The folder of the workspace is "", "." or "./"
		mine, other := strings.trim_suffix(js_text(x, key), "/"), strings.trim_suffix(js_text(y, key), "/")
		if ("" if mine == "." else mine) != ("" if other == "." else other) do return false
	}
	return true
}

@(private)
task_order :: proc(list: []^Task) {
	slice.stable_sort_by(list, proc(a, b: ^Task) -> bool {
		if (a.source == .Detected) != (b.source == .Detected) do return b.source == .Detected
		return a.label < b.label
	})
}
