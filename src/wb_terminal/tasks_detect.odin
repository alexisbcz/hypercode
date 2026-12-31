// Written for Hypercode; behaviour follows vscode/extensions/npm/src/tasks.ts and
// vscode/src/vs/workbench/contrib/tasks/browser/abstractTaskService.ts (MIT)
// Reads all tasks.json files and looks for the tasks of npm, make, cargo and odin. The files are read on a worker thread; nothing of
// them runs.
package wb_terminal

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
DEPTH_LIMIT :: 6 // of folders below the workspace

@(private = "file")
FOLDER_LIMIT :: 5000

@(private = "file")
Found_File :: struct {
	source: Task_Source,
	folder: int, // index in `folders`, -1 = none
	path:   string,
	text:   string,
}

@(private = "file")
Found_Task :: struct {
	folder:         int,
	type:           string,
	name:           string, // script, target or command
	path:           string, // relative folder, "" = the root
	manager:        string, // npm, yarn, pnpm, bun
	package_:       string, // odin: the folder to build
	detail, group:  string,
}

// Everything is in the arena.
@(private = "file")
Scan :: struct {
	arena:             mem.Dynamic_Arena,
	window:            int,
	folders:           []string, // paths
	uris:              []string,
	workspace_file:    string,
	user_file:         string,
	npm, make_, cargo, odin: bool,
	npm_manager:       string,
	npm_exclude:       []string,
	files:             [dynamic]Found_File,
	tasks:             [dynamic]Found_Task,
	visited:           int,
}

@(private)
user_tasks_path :: proc(allocator := context.temp_allocator) -> string {
	return base.posix_join(wb.application().paths.user_data, "tasks.json", allocator = allocator)
}

// Reads all files again. The set belongs to the caller. In an untrusted workspace only the tasks of the user exist.
@(private)
task_set_load :: proc(w: ^wb.Workbench) -> ^base.Promise(^Task_Set) {
	h := wb.sh_heap()
	s := wb.sh_new(Scan)
	mem.dynamic_arena_init(&s.arena, h, h)
	a := mem.dynamic_arena_allocator(&s.arena)
	s.window = w.id
	s.files.allocator, s.tasks.allocator = a, a
	s.user_file = user_tasks_path(a)
	if wb.workspace_is_trusted(w) {
		s.folders, s.uris = folder_paths(w, a), make([]string, len(w.workspace.folders), a)
		for f, i in w.workspace.folders do s.uris[i] = base.uri_to_string(f.uri, allocator = a)
		if uri, ok := w.workspace.configuration.?; ok do s.workspace_file = base.uri_fs_path(uri, a)
		if wb.sh_string(w, "task.autoDetect", "on") == "on" {
			s.npm = wb.sh_string(w, "npm.autoDetect", "on") == "on"
			s.make_ = wb.sh_string(w, "make.autoDetect", "on") == "on"
			s.cargo = wb.sh_string(w, "cargo.autoDetect", "on") == "on"
			s.odin = wb.sh_string(w, "odin.autoDetect", "on") == "on"
		}
		s.npm_manager = strings.clone(wb.sh_string(w, "npm.packageManager", "auto"), a)
		s.npm_exclude = make([]string, len(js_strings(platform.configuration_service_get_value(w.services.configuration, "npm.exclude"))), a)
		for text, i in js_strings(platform.configuration_service_get_value(w.services.configuration, "npm.exclude")) do s.npm_exclude[i] = strings.clone(text, a)
	}
	job := base.promise_from_job(s, proc(data: rawptr, _: ^base.Job) -> (struct{}, base.Error) {
		scan((^Scan)(data))
		return {}, nil
	})
	defer base.promise_release(job)
	out := base.promise_create(^Task_Set, task_set_release)
	Loading :: struct {
		scan: ^Scan,
		out:  ^base.Promise(^Task_Set),
	}
	l := wb.sh_new(Loading)
	l^ = {s, base.promise_retain(out)}
	_ = wb.sh_then(job, l, proc(data: rawptr, _: struct{}, _: base.Error) {
		l := (^Loading)(data)
		base.promise_resolve(l.out, build_set(l.scan))
	}, proc(data: rawptr) {
		l := (^Loading)(data)
		mem.dynamic_arena_destroy(&l.scan.arena)
		free(l.scan, wb.sh_heap())
		base.promise_release(l.out)
		free(l, wb.sh_heap())
	})
	return out
}

@(private = "file")
read_text :: proc(path: string, a: mem.Allocator) -> (text: string, ok: bool) {
	bytes, err := os.read_entire_file(path, a)
	if err != nil do return
	return strings.trim_prefix(string(bytes), "\ufeff"), true
}

@(private = "file")
scan :: proc(s: ^Scan) {
	a := mem.dynamic_arena_allocator(&s.arena)
	add :: proc(s: ^Scan, source: Task_Source, folder: int, path: string, a: mem.Allocator) {
		if path == "" do return
		if text, ok := read_text(path, a); ok do append(&s.files, Found_File{source, folder, path, text})
	}
	add(s, .User, -1, s.user_file, a)
	add(s, .Workspace_File, -1, s.workspace_file, a)
	for folder, i in s.folders {
		add(s, .Folder, i, base.posix_join(folder, ".vscode/tasks.json", allocator = a), a)
		s.visited = 0
		if s.npm || s.make_ || s.cargo || s.odin do scan_folder(s, i, "", 0)
	}
}

@(private = "file")
scan_folder :: proc(s: ^Scan, folder: int, relative: string, depth: int) {
	s.visited += 1
	if s.visited > FOLDER_LIMIT do return
	a := mem.dynamic_arena_allocator(&s.arena)
	path := s.folders[folder] if relative == "" else base.posix_join(s.folders[folder], relative, allocator = a)
	entries, err := os.read_all_directory_by_path(path, a)
	if err != nil do return
	slice.sort_by(entries, proc(x, y: os.File_Info) -> bool {return x.name < y.name})
	has :: proc(entries: []os.File_Info, name: string) -> bool {
		for e in entries do if e.name == name do return true
		return false
	}
	has_odin := false
	for e in entries {
		if e.type == .Directory do continue
		switch e.name {
		case "package.json":
			excluded := false
			for pattern in s.npm_exclude do if base.glob_match_pattern(pattern, base.posix_join(path, e.name, allocator = a)) do excluded = true
			if s.npm && !excluded {
				manager := s.npm_manager
				if manager == "auto" || manager == "" do manager = "pnpm" if has(entries, "pnpm-lock.yaml") else "yarn" if has(entries, "yarn.lock") else "bun" if has(entries, "bun.lockb") || has(entries, "bun.lock") else "npm"
				scan_npm(s, folder, relative, base.posix_join(path, e.name, allocator = a), manager)
			}
		case "Makefile", "makefile", "GNUmakefile":
			if s.make_ do scan_make(s, folder, relative, base.posix_join(path, e.name, allocator = a))
		case "Cargo.toml":
			// Members of a cargo workspace build with their root
			if s.cargo && relative == "" do scan_cargo(s, folder, base.posix_join(path, e.name, allocator = a), entries)
		}
		if strings.has_suffix(e.name, ".odin") do has_odin = true
	}
	if s.odin && has_odin && (relative == "" || relative == "src") {
		package_ := "." if relative == "" else relative
		main := false
		for e in entries do if e.type != .Directory && strings.has_suffix(e.name, ".odin") && !main {
			if text, ok := read_text(base.posix_join(path, e.name, allocator = a), a); ok do main = strings.contains(text, "\nmain :: proc")
		}
		append(&s.tasks, Found_Task{folder = folder, type = "odin", name = "check", package_ = package_, detail = "odin check"})
		append(&s.tasks, Found_Task{folder = folder, type = "odin", name = "test", package_ = package_, detail = "odin test", group = "test"})
		if main {
			append(&s.tasks, Found_Task{folder = folder, type = "odin", name = "build", package_ = package_, detail = "odin build", group = "build"})
			append(&s.tasks, Found_Task{folder = folder, type = "odin", name = "run", package_ = package_, detail = "odin run"})
		}
	}
	if depth >= DEPTH_LIMIT do return
	for e in entries {
		if e.type != .Directory || strings.has_prefix(e.name, ".") || e.name == "node_modules" || e.name == "target" || e.name == "vendor" do continue
		scan_folder(s, folder, e.name if relative == "" else base.posix_join(relative, e.name, allocator = a), depth + 1)
	}
}

@(private = "file")
scan_npm :: proc(s: ^Scan, folder: int, relative, path, manager: string) {
	a := mem.dynamic_arena_allocator(&s.arena)
	text, ok := read_text(path, a)
	if !ok do return
	root, is_object := base.json_parse(text, allocator = a).(^base.Js_Object)
	if !is_object do return
	scripts := js_object(root, "scripts")
	if scripts != nil {
		names := make([dynamic]string, a)
		cursor: base.Js_Map_Cursor
		for {
			name, _ := base.js_map_next(&scripts.props, &cursor) or_break
			append(&names, name)
		}
		for name in names {
			detail := js_text(scripts, name)
			if detail == "" do continue
			group := ""
			lower := strings.to_lower(name, a)
			// "prebuild" runs with "build"
			hook := (strings.has_prefix(name, "pre") || strings.has_prefix(name, "post")) && contains_string(names[:], strings.trim_prefix(strings.trim_prefix(name, "pre"), "post"))
			if !hook {
				for word in ([]string{"build", "compile", "watch"}) do if strings.contains(lower, word) do group = "build"
				if lower == "test" do group = "test"
			}
			append(&s.tasks, Found_Task{folder = folder, type = "npm", name = name, path = relative, manager = manager, detail = detail, group = group})
		}
	}
	append(&s.tasks, Found_Task{folder = folder, type = "npm", name = "install", path = relative, manager = manager, detail = "install dependencies from package", group = "clean"})
}

// Targets that a user can ask for, in the order of the file.
@(private)
make_targets :: proc(text: string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	rest := text
	continued := false
	for line in strings.split_lines_iterator(&rest) {
		was_continued := continued
		continued = strings.has_suffix(line, "\\")
		if was_continued || line == "" || line[0] == '\t' || line[0] == '#' || line[0] == ' ' || line[0] == '.' do continue
		colon := strings.index_byte(line, ':')
		if colon <= 0 do continue
		if rule := line[colon + 1:]; strings.has_prefix(rule, "=") || strings.has_prefix(rule, ":=") do continue
		names := line[:colon]
		if strings.index_any(names, "=$%") >= 0 do continue
		for name in strings.fields_iterator(&names) do if !contains_string(out[:], name) do append(&out, name)
	}
	return out[:]
}

@(private = "file")
scan_make :: proc(s: ^Scan, folder: int, relative, path: string) {
	a := mem.dynamic_arena_allocator(&s.arena)
	text, ok := read_text(path, a)
	if !ok do return
	for name in make_targets(text, a) {
		group := ""
		switch name {
		case "all", "build", "compile": group = "build"
		case "test", "check": group = "test"
		case "clean", "distclean": group = "clean"
		}
		append(&s.tasks, Found_Task{folder = folder, type = "make", name = name, path = relative, group = group})
	}
}

@(private = "file")
scan_cargo :: proc(s: ^Scan, folder: int, path: string, entries: []os.File_Info) {
	a := mem.dynamic_arena_allocator(&s.arena)
	text, ok := read_text(path, a)
	if !ok do return
	runs := strings.contains(text, "[[bin]]") || strings.contains(text, "default-run") || os.exists(base.posix_join(s.folders[folder], "src/main.rs", allocator = a))
	append(&s.tasks, Found_Task{folder = folder, type = "cargo", name = "build", group = "build"})
	append(&s.tasks, Found_Task{folder = folder, type = "cargo", name = "check", group = "build"})
	append(&s.tasks, Found_Task{folder = folder, type = "cargo", name = "test", group = "test"})
	append(&s.tasks, Found_Task{folder = folder, type = "cargo", name = "clippy"})
	append(&s.tasks, Found_Task{folder = folder, type = "cargo", name = "clean", group = "clean"})
	if runs do append(&s.tasks, Found_Task{folder = folder, type = "cargo", name = "run"})
}

// Runs on the main thread.
@(private = "file")
build_set :: proc(s: ^Scan) -> ^Task_Set {
	set := task_set_create()
	a := task_arena(set)
	for f in s.files {
		errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
		root, ok := base.json_parse(f.text, &errors, allocator = context.temp_allocator).(^base.Js_Object)
		if len(errors) > 0 && f.source != .Workspace_File do complain(set, "%s: The file is not valid JSON.", f.path)
		if !ok do continue
		if f.source == .Workspace_File {
			root = js_object(root, "tasks")
			if root == nil do continue
		}
		parse_tasks(set, root, f.source, s.uris[f.folder] if f.folder >= 0 else "", f.path)
	}
	configured := len(set.tasks)
	for d in s.tasks {
		definition := base.js_object_create(a)
		js_put_text(definition, "type", d.type, a)
		switch d.type {
		case "npm":
			js_put_text(definition, "script", d.name, a)
			if d.manager != "npm" do js_put_text(definition, "packageManager", d.manager, a)
		case "make": js_put_text(definition, "target", d.name, a)
		case "cargo": js_put_text(definition, "command", d.name, a)
		case "odin":
			js_put_text(definition, "command", d.name, a)
			js_put_text(definition, "package", d.package_, a)
		}
		if d.path != "" do js_put_text(definition, "path", d.path, a)
		folder := s.uris[d.folder]
		// tasks.json has a version of its own
		customized := false
		for t in set.tasks[:configured] do if t.definition != nil && (t.folder == folder || t.folder == "") && same_definition(t.definition, definition) do customized = true
		if customized do continue
		launch, label, valid := launch_of_definition(definition, a)
		if !valid do continue
		t := new(Task, a)
		t.set, t.source, t.folder, t.index = set, .Detected, strings.clone(folder, a), -1
		t.label, t.type, t.is_shell, t.launch = label, js_text(definition, "type"), true, launch
		t.group, t.detail, t.definition = strings.clone(d.group, a), strings.clone(d.detail, a), definition
		t.presentation, t.instance_limit, t.reevaluate = DEFAULT_PRESENTATION, 1, true
		t.matchers = parse_problem_matchers(&set.pool, default_matcher(t.type))
		t.key = strings.concatenate({"Detected|", folder, "|", label}, a)
		append(&set.tasks, t)
	}
	return set
}
