// The application: one per process. It owns what the windows share, opens and closes them, and remembers them for the next session.
// Behaviour follows vscode/src/vs/platform/{windows,launch,workspaces}/electron-main (MIT).
package workbench

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"

APPLICATION_NAME :: "Hypercode"
APPLICATION_VERSION :: "0.1.0"

Application_Paths :: struct {
	home:        string,
	user_data:   string, // ~/Library/Application Support/Hypercode
	settings:    string, // settings.json of the user
	keybindings: string,
	storage:     string, // the state of the user interface that all windows share
	workspaces:  string, // a folder with one storage file per window or folder
	backups:     string, // a folder for the contents of unsaved files
	untitled:    string, // a folder with one folder per workspace that was never saved
	themes:      string, // a folder for the themes that the user installs; see docs/WORKBENCH.md
	extensions:  string, // the folder of the installed VS Code extensions; see docs/EXTENSIONS.md
}

Application :: struct {
	paths:         Application_Paths,
	services:      ^platform.Services, // without a window; files, uri_identity, theme and clipboard are those of all windows
	layout:        platform.Layout_Service, // finds the container of any window
	hovers:        ^platform_ui.Hover_Service,
	style_sheet:   ^platform_ui.Theme_Style_Sheet,
	themes:        ^Theme_Manager,
	menu_bar:      ^Menu_Bar,
	windows:       [dynamic]^Workbench,
	active:        ^Workbench, // the window that has or had the focus; nil without windows
	on_did_open_window: base.Emitter(^Workbench),
	on_did_change_active_window: base.Emitter(^Workbench),
	environment:   ^base.Promise([]string), // of the login shell: "NAME=value"
	recents:       ^Recents,
	next_id:       int,
	started:       bool, // the settings are read, windows can open
	waiting:       [dynamic]Pending_Open, // came before that
	opening:       int, // paths whose kind is being looked up; a window comes
	quitting:      bool, // the windows are being asked
	quit_approved: bool,
	system_asks:   bool, // inside on_should_quit
	store:         base.Disposable_Store,
}

@(private)
Pending_Open :: struct {
	paths:   []Open_Path, // owned
	request: Open_Request,
}

// A file, folder or .code-workspace file.
Open_Path :: struct {
	path:         string, // absolute
	line, column: int, // from 1; 0 = none
}

Open_Request :: struct {
	window:       int, // the id of the window that asks; 0 = none
	new_window:   bool,
	reuse_window: bool, // also for a folder
	restricted:   bool, // a new window that stays in Restricted Mode
}

Application_Options :: struct {
	arguments: []string, // of the command line, without the program
	// Registers the feature packages. Runs after the shell has registered itself and before any setting is read.
	register:  proc(),
}

@(private)
the_application: ^Application

application :: proc() -> ^Application {return the_application}

// ---------------------------------------------------------------------------------------------------------------------
// Start and end

when ODIN_OS == .Darwin {
	// For the command `hc`: gives the command line to the Hypercode that runs, and starts nothing. False when none runs.
	application_hand_over :: proc(arguments: []string) -> bool {
		request, list := parse_arguments(arguments)
		return os_instance_hand_over(os_user_data_directory(os_home_directory(context.temp_allocator), context.temp_allocator), instance_text(list, request))
	}
}

// The whole life of the program. False when another instance took over the arguments, or without a graphical session.
application_run :: proc(options: Application_Options) -> bool {
	paths := application_paths()
	request, list := parse_arguments(options.arguments)
	if !instance_claim(paths.user_data, list, request) {
		paths_destroy(paths)
		return false
	}
	if !gfx.app_init() {
		instance_release()
		paths_destroy(paths)
		return false
	}
	gfx.app_set_fallback_icon(#load("../../assets/app/Hypercode.icns"))
	base.main_queue_init(nil, proc(_: rawptr) {gfx.app_post(nil, proc(_: rawptr) {base.main_queue_drain()})})
	app := sh_new(Application)
	the_application = app
	app.paths = paths
	app.windows.allocator, app.waiting.allocator = sh_heap(), sh_heap()

	register_everything(options)

	app.services = platform.services_create({
		user_settings = base.uri_file(paths.settings, allocator = context.temp_allocator),
		user_keybindings = base.uri_file(paths.keybindings, allocator = context.temp_allocator),
		storage_file = paths.storage,
		user_home = paths.home,
		untitled_workspaces_home = base.uri_file(paths.untitled, allocator = context.temp_allocator),
	})
	app.environment = resolve_shell_environment()
	app.recents = recents_create(app)
	make_layout(app)
	app.hovers = platform_ui.hover_service_create(app.services)
	app.style_sheet = platform_ui.theme_style_sheet_create(app.services)
	app.menu_bar = menu_bar_create(app)
	queue_paths(app, list, request)

	gfx.app_set_handlers({
		data = app,
		on_open = proc(data: rawptr, paths: []string) {
			list := make([]Open_Path, len(paths), context.temp_allocator)
			for path, i in paths do list[i].path = path
			application_open_paths(list, {})
		},
		on_should_quit = proc(data: rawptr) -> bool {
			app := (^Application)(data)
			if app.quit_approved do return true
			app.system_asks = true
			application_quit()
			app.system_asks = false
			return app.quit_approved
		},
		on_will_quit = proc(data: rawptr) {shut_down((^Application)(data))},
		on_reopen = proc(data: rawptr) {
			app := (^Application)(data)
			if app.started && len(app.windows) == 0 && app.opening == 0 do _ = application_open_window({})
		},
		on_active = proc(data: rawptr, active: bool) {
			app := (^Application)(data)
			if active && app.themes != nil do theme_manager_appearance_changed(app.themes)
		},
	})

	// The settings decide about the theme and the windows, so they come first
	settings := platform.configuration_service_initialize(app.services.configuration)
	_ = sh_finally(settings, app, proc(data: rawptr) {
		app := (^Application)(data)
		app.themes = theme_manager_create(app)
		app.started = true
		open_first_windows(app)
	})
	base.promise_release(settings)
	gfx.app_run()
	return true
}

// In the order that the packages ask for: their defaults must be known before a service reads them.
@(private = "file")
register_everything :: proc(options: Application_Options) {
	platform.register_platform()
	ec.register_editor_colors()
	ec.register_editor_context_keys()
	ec.register_editor_configuration()
	platform_ui.install_context_key_target_hooks()
	platform_ui.register_hover_configuration()
	platform_ui.register_list_configuration()
	platform_ui.register_quick_input_actions()
	platform_ui.register_action_widget()
	eb.register_core_commands()
	contrib.register_all()
	register_workbench_colors()
	register_workbench()
	if options.register != nil do options.register()
}

@(private = "file")
shut_down :: proc(app: ^Application) {
	// Only when the system ends us without asking: the windows that are left save what they have
	for len(app.windows) > 0 do window_destroy(app.windows[len(app.windows) - 1])
	base.run_microtasks()
	menu_bar_destroy(app.menu_bar)
	theme_manager_destroy(app.themes)
	platform_ui.theme_style_sheet_destroy(app.style_sheet)
	platform_ui.hover_service_destroy(app.hovers)
	recents_destroy(app.recents)
	base.store_destroy(&app.store)
	base.promise_release(app.environment)
	base.async_shutdown()
	app.services.layout = nil
	platform.services_destroy(app.services)
	platform.layout_service_destroy_events(&app.layout)
	base.emitter_destroy(&app.on_did_open_window)
	base.emitter_destroy(&app.on_did_change_active_window)
	registry_shutdown()
	eb.editor_extensions_shutdown()
	platform.platform_shutdown()
	instance_release()
	for p in app.waiting do free_paths(p.paths)
	delete(app.waiting)
	delete(app.windows)
	paths_destroy(app.paths)
	the_application = nil
	free(app, sh_heap())
}

@(private = "file")
paths_destroy :: proc(p: Application_Paths) {
	for s in ([?]string{p.home, p.user_data, p.settings, p.keybindings, p.storage, p.workspaces, p.backups, p.untitled, p.themes}) do sh_drop(s)
}

// Hovers and popups that belong to no single window ask here.
@(private = "file")
make_layout :: proc(app: ^Application) {
	s := &app.layout
	s.data = app
	s.get_container = proc(data: rawptr, window: rawptr) -> platform.Layout_Container {
		for w in (^Application)(data).windows do if w.doc != nil && rawptr(w.doc) == window do return w.container
		return nil
	}
	s.main_container = proc(data: rawptr) -> platform.Layout_Container {
		app := (^Application)(data)
		return app.active.container if app.active != nil else nil
	}
	s.active_container = s.main_container
	s.containers = proc(data: rawptr, allocator := context.allocator) -> []platform.Layout_Container {
		app := (^Application)(data)
		out := make([dynamic]platform.Layout_Container, allocator)
		for w in app.windows do if w.container != nil do append(&out, platform.Layout_Container(w.container))
		return out[:]
	}
	s.main_container_dimension = proc(data: rawptr) -> platform.Dimension {
		app := (^Application)(data)
		return {app.active.layout.width, app.active.layout.height} if app.active != nil && app.active.layout != nil else {}
	}
	s.active_container_dimension = s.main_container_dimension
	s.main_container_offset = proc(data: rawptr) -> platform.Layout_Offset_Info {
		app := (^Application)(data)
		if app.active == nil || app.active.layout == nil do return {}
		l := &app.active.layout.service
		return l.main_container_offset(l.data)
	}
	s.active_container_offset = s.main_container_offset
	s.focus = proc(data: rawptr) {
		app := (^Application)(data)
		if app.active != nil && app.active.layout != nil do layout_focus_part(app.active, .Editor)
	}
	app.services.layout = s
}

@(private)
application_about_text :: proc(allocator := context.allocator) -> string {
	return joined_in(allocator, "Version ", APPLICATION_VERSION, "\nOdin ", ODIN_VERSION)
}

// ---------------------------------------------------------------------------------------------------------------------
// Windows

application_get_window :: proc(id: int) -> ^Workbench {
	if the_application == nil do return nil
	for w in the_application.windows do if w.id == id && !w.closing do return w
	return nil
}

// The window with the focus, or the last one that had it.
application_active_window :: proc() -> ^Workbench {return the_application.active if the_application != nil else nil}

@(private)
application_set_active :: proc(app: ^Application, w: ^Workbench) {
	if app.active == w do return
	app.active = w
	// These belong to the process, not to a window
	eb.screen_reader_keybinding_service = w.services.keybindings if w != nil else nil
	base_ui.set_aria_container(w.container if w != nil else nil)
	base.fire(&app.on_did_change_active_window, w)
}

// The variables of the user's login shell, "NAME=value". An application started from the Dock has a very short PATH of its own, so
// give this to every program that you start. The reference belongs to the caller; it never rejects.
application_shell_environment :: proc() -> ^base.Promise([]string) {return base.promise_retain(the_application.environment)}

@(private)
application_last_folder :: proc(app: ^Application) -> (path: string, ok: bool) {
	for r in app.recents.list do if r.kind == .Folder do return base.path_dirname(r.path), true
	return
}

// Opens files and folders where they belong: a folder that is open gets the focus, files go to the window of their folder.
application_open_paths :: proc(paths: []Open_Path, request := Open_Request{}) {
	app := the_application
	if len(paths) == 0 do return
	if !app.started {
		queue_paths(app, paths, request)
		return
	}
	Open :: struct {
		paths:   []Open_Path,
		kinds:   []Path_Kind,
		request: Open_Request,
	}
	o := sh_new(Open)
	app.opening += 1
	o.paths, o.request = clone_paths(paths), request
	o.kinds = make([]Path_Kind, len(paths), sh_heap())
	p := base.promise_from_job(o, proc(data: rawptr, _: ^base.Job) -> (struct{}, base.Error) {
		o := (^Open)(data)
		for path, i in o.paths do o.kinds[i] = path_kind(path.path)
		return {}, nil
	})
	defer base.promise_release(p)
	_ = sh_then(p, o, proc(data: rawptr, _: struct{}, err: base.Error) {
		o := (^Open)(data)
		if err == nil && the_application != nil do open_resolved(the_application, o.paths, o.kinds, o.request)
	}, proc(data: rawptr) {
		o := (^Open)(data)
		if the_application != nil do the_application.opening -= 1
		free_paths(o.paths)
		delete(o.kinds, sh_heap())
		free(o, sh_heap())
	})
}

@(private)
Path_Kind :: enum u8 {
	File, // or nothing yet: an editor for a new file
	Folder,
	Workspace_File,
}

@(private = "file")
queue_paths :: proc(app: ^Application, paths: []Open_Path, request: Open_Request) {
	if len(paths) > 0 || request.new_window do append(&app.waiting, Pending_Open{clone_paths(paths), request})
}

@(private)
clone_paths :: proc(paths: []Open_Path) -> []Open_Path {
	out := slice.clone(paths, sh_heap())
	for &p in out do p.path = sh_clone(p.path)
	return out
}

@(private)
free_paths :: proc(paths: []Open_Path) {
	for p in paths do sh_drop(p.path)
	delete(paths, sh_heap())
}

@(private = "file")
open_resolved :: proc(app: ^Application, paths: []Open_Path, kinds: []Path_Kind, request: Open_Request) {
	files := make([dynamic]Open_Path, context.temp_allocator)
	for path, i in paths do if kinds[i] == .File do append(&files, path)
	asking := application_get_window(request.window)
	last: ^Workbench
	reused := false
	for path, i in paths {
		target: Workspace_Target
		switch kinds[i] {
		case .File: continue
		case .Folder: target.folder = trim_slash(path.path)
		case .Workspace_File: target.file = path.path
		}
		open: ^Workbench
		for w in app.windows do if !w.closing && w.workspace_info != nil && w.workspace_info.target.folder == target.folder && w.workspace_info.target.file == target.file do open = w
		if open != nil && !request.new_window {
			window_focus(open)
			last = open
			continue
		}
		// A window without a folder, or the one where the user chose it, takes the folder. One window per folder beyond the first
		reuse: ^Workbench
		if !request.new_window && last == nil && !reused {
			setting := platform.configuration_service_get_string(app.services.configuration, "window.openFoldersInNewWindow", "default")
			candidate := asking if asking != nil else app.active
			if candidate != nil && (request.reuse_window || setting == "off" || setting == "default" && (asking != nil || workbench_state(candidate) == .Empty && candidate.editors.dirty_count != nil && candidate.editors.dirty_count(candidate.editors.data) == 0 && len(candidate.editors.all_inputs(candidate.editors.data, context.temp_allocator)) == 0)) {
				reuse = candidate
			}
		}
		if reuse != nil {
			base.promise_release(workbench_change(reuse, {target = target, files = files[:]}))
			clear(&files)
			reused = true
			continue
		}
		last = application_open_window({target = target, restricted = request.restricted})
		recents_add(app.recents, .Folder if target.folder != "" else .Workspace, path.path)
	}
	if len(files) == 0 do return

	w := last
	new_window := request.new_window || platform.configuration_service_get_string(app.services.configuration, "window.openFilesInNewWindow", "off") == "on" && asking == nil
	if w == nil && !new_window {
		w = asking
		// The window whose folder has the first file
		best := 0
		if w == nil do for x in app.windows do if !x.closing do for f in x.workspace.folders {
			folder := base.uri_fs_path(f.uri, allocator = context.temp_allocator)
			if len(folder) > best && platform.is_parent(files[0].path, folder) do w, best = x, len(folder)
		}
		if w == nil do w = app.active
	}
	if w == nil || w.closing do w = application_open_window({restricted = request.restricted})
	if w == nil do return
	window_open_files(w, files[:])
	window_focus(w)
}

@(private)
trim_slash :: proc(path: string) -> string {return strings.trim_right(path, "/") if len(path) > 1 else path}

// Closes the folder or workspace of a window: it goes on empty.
application_close_folder :: proc(w: ^Workbench) {
	if workbench_state(w) != .Empty do base.promise_release(workbench_change(w, {}))
}

// The same folder again, with fresh services.
application_reload_window :: proc(w: ^Workbench) {
	target := w.workspace_info.target
	base.promise_release(workbench_change(w, {target = target, keeps = true, restricted = w.trust != nil && w.trust.restricted}))
}

// Asks the windows one after the other, then ends the program.
application_quit :: proc() {
	app := the_application
	if app.quitting || app.quit_approved do return
	app.quitting = true
	// Without windows the ones that were closed last come back
	if len(app.windows) > 0 do sessions_save(app)
	quit_next(app)
}

@(private = "file")
quit_next :: proc(app: ^Application) {
	w: ^Workbench
	for x in app.windows do if !x.closing do w = x
	if w == nil {
		if len(app.windows) > 0 do return // the last ones are ending; window_destroy calls again
		app.quit_approved = true
		if !app.system_asks do gfx.app_quit() // else it gets the answer now
		return
	}
	p := workbench_close(w, .Quit)
	defer base.promise_release(p)
	_ = sh_then(p, app, proc(data: rawptr, closed: bool, err: base.Error) {
		app := (^Application)(data)
		if closed && err == nil do quit_next(app)
		else do app.quitting = false
	})
}

@(private)
application_window_gone :: proc(app: ^Application, w: ^Workbench) {
	if app.active == w {
		next: ^Workbench
		for x in app.windows do if x != w && !x.closing do next = x
		application_set_active(app, next)
	}
	if app.quitting do base.set_timeout(0, app, proc(data: rawptr) {
		if the_application != nil && the_application.quitting && !the_application.quit_approved do quit_next(the_application)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The windows of the last session

@(private = "file")
SESSION_KEY :: "windows.session"

@(private)
sessions_save :: proc(app: ^Application) {
	a := context.temp_allocator
	list := base.js_array_create(a)
	for w in app.windows do if !w.closing {
		place := window_place(w)
		o := base.js_object_create(a)
		t := w.workspace_info.target
		base.js_object_set(o, "folder", t.folder)
		base.js_object_set(o, "file", t.file)
		base.js_object_set(o, "emptyId", t.empty_id)
		frame := place.frame.? or_else {}
		base.js_object_set(o, "x", f64(frame.x))
		base.js_object_set(o, "y", f64(frame.y))
		base.js_object_set(o, "width", f64(frame.w))
		base.js_object_set(o, "height", f64(frame.h))
		base.js_object_set(o, "fullscreen", place.fullscreen)
		base.js_object_set(o, "maximized", place.maximized)
		base.js_object_set(o, "active", w == app.active)
		append(&list.items, o)
	}
	platform.storage_service_store(app.services.storage, SESSION_KEY, list, .Application, .Machine)
}

// A workspace has got another name: the saved session follows, also when its last window closes with that.
@(private)
sessions_rename :: proc(app: ^Application, from, to: string) {
	list, ok := platform.storage_service_get_object(app.services.storage, SESSION_KEY, .Application, context.temp_allocator).(^base.Js_Array)
	if !ok do return
	changed := false
	for v in list.items do if o, is_object := v.(^base.Js_Object); is_object && sh_text(base.js_object_get(o, "file")) == from {
		base.js_object_set(o, "file", to)
		changed = true
	}
	if changed do platform.storage_service_store(app.services.storage, SESSION_KEY, list, .Application, .Machine)
}

@(private)
Saved_Window :: struct {
	options: Window_Options, // strings in the temp allocator
	active:  bool,
}

@(private)
sessions_load :: proc(app: ^Application) -> []Saved_Window {
	out := make([dynamic]Saved_Window, context.temp_allocator)
	list, ok := platform.storage_service_get_object(app.services.storage, SESSION_KEY, .Application, context.temp_allocator).(^base.Js_Array)
	if ok do for v in list.items do if o, is_object := v.(^base.Js_Object); is_object {
		s: Saved_Window
		s.options.target = {folder = sh_text(base.js_object_get(o, "folder")), file = sh_text(base.js_object_get(o, "file")), empty_id = sh_text(base.js_object_get(o, "emptyId"))}
		frame := gfx.Rect{f32(sh_json_number(o, "x")), f32(sh_json_number(o, "y")), f32(sh_json_number(o, "width")), f32(sh_json_number(o, "height"))}
		if frame.w >= platform.WINDOW_MINIMUM_WIDTH && frame.h >= platform.WINDOW_MINIMUM_HEIGHT do s.options.place.frame = frame
		s.options.place.fullscreen, s.options.place.maximized = sh_json_bool(o, "fullscreen"), sh_json_bool(o, "maximized")
		s.active = sh_json_bool(o, "active")
		append(&out, s)
	}
	return out[:]
}

@(private = "file")
open_first_windows :: proc(app: ^Application) {
	mode := platform.configuration_service_get_string(app.services.configuration, "window.restoreWindows", "all")
	saved := sessions_load(app)
	// Files and folders from outside come alone, unless the setting is "preserve"
	restore := len(app.waiting) == 0 || mode == "preserve"
	chosen := make([dynamic]Saved_Window, context.temp_allocator)
	focus := 0
	untitled := untitled_workspaces(app)
	if restore && mode != "none" do for s in saved {
		// Discarded when its window closed
		if path_is_untitled_workspace(app, s.options.target.file) && !slice.contains(untitled, s.options.target.file) do continue
		is_empty := s.options.target.folder == "" && s.options.target.file == ""
		if mode == "folders" && is_empty || mode == "one" && !s.active && len(saved) > 1 do continue
		if s.active do focus = len(chosen)
		append(&chosen, s)
	}
	// Workspaces without a name are in no list of recent ones, so they always come back
	next: for file in untitled {
		for s in chosen do if s.options.target.file == file do continue next
		fresh := Saved_Window{options = {target = {file = file}}}
		for s in saved do if s.options.target.file == file do fresh.options.place = s.options.place
		append(&chosen, fresh)
	}
	for &s, i in chosen {
		s.options.background = i != focus
		w := application_open_window(s.options)
		if i == focus do app.active = w
	}
	waiting := slice.clone(app.waiting[:], context.temp_allocator)
	clear(&app.waiting)
	for p in waiting {
		if len(p.paths) > 0 do application_open_paths(p.paths, p.request)
		else do _ = application_open_window({restricted = p.request.restricted})
		free_paths(p.paths)
	}
	if len(app.windows) == 0 && len(waiting) == 0 do _ = application_open_window({})
}

// What the command line says: [--new-window] [--reuse-window] [--goto] [--] path[:line[:column]]...
@(private = "file")
parse_arguments :: proc(arguments: []string) -> (request: Open_Request, paths: []Open_Path) {
	out := make([dynamic]Open_Path, context.temp_allocator)
	goto_, only_paths := false, false
	for argument in arguments {
		if !only_paths && strings.has_prefix(argument, "-") {
			switch argument {
			case "-n", "--new-window": request.new_window = true
			case "-r", "--reuse-window": request.reuse_window = true
			case "-g", "--goto": goto_ = true
			case "--": only_paths = true
			}
			continue // also what the system adds, such as -psn_0_1234
		}
		p := Open_Path{path = argument}
		if goto_ do p = split_position(argument)
		p.path = absolute_path(p.path, context.temp_allocator)
		append(&out, p)
	}
	return request, out[:]
}

@(private = "file")
split_position :: proc(argument: string) -> (p: Open_Path) {
	p.path = argument
	numbers: [2]int
	count := 0
	for count < 2 {
		at := strings.last_index_byte(p.path, ':')
		if at <= 0 || at == len(p.path) - 1 do break
		n := 0
		digits := true
		for c in p.path[at + 1:] {
			if c < '0' || c > '9' || n > 100_000_000 {
				digits = false
				break
			}
			n = n * 10 + int(c - '0')
		}
		if !digits do break
		numbers[count] = n
		count += 1
		p.path = p.path[:at]
	}
	if count == 1 do p.line = numbers[0]
	if count == 2 do p.line, p.column = numbers[1], numbers[0]
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Recently opened files and folders

Recent_Kind :: enum u8 {
	Folder,
	Workspace,
	File,
}

Recent :: struct {
	kind: Recent_Kind,
	path: string, // owned by the list
}

Recents :: struct {
	app:           ^Application,
	list:          [dynamic]Recent, // the newest first
	on_did_change: base.Emitter(struct{}),
}

@(private = "file")
RECENTS_KEY :: "history.recentlyOpenedPathsList"
@(private = "file")
MAX_RECENTS :: 200

application_recents :: proc() -> []Recent {return the_application.recents.list[:]}

@(private)
recents_create :: proc(app: ^Application) -> ^Recents {
	r := sh_new(Recents)
	r.app, r.list.allocator = app, sh_heap()
	if list, ok := platform.storage_service_get_object(app.services.storage, RECENTS_KEY, .Application, context.temp_allocator).(^base.Js_Array); ok {
		for v in list.items do if o, is_object := v.(^base.Js_Object); is_object {
			path := sh_text(base.js_object_get(o, "path"))
			kind := Recent_Kind.File
			switch sh_text(base.js_object_get(o, "kind")) {
			case "folder": kind = .Folder
			case "workspace": kind = .Workspace
			}
			if path != "" do append(&r.list, Recent{kind, sh_clone(path)})
		}
	}
	return r
}

@(private)
recents_destroy :: proc(r: ^Recents) {
	for x in r.list do sh_drop(x.path)
	delete(r.list)
	base.emitter_destroy(&r.on_did_change)
	free(r, sh_heap())
}

// Call it with every file that the user opens.
recents_add :: proc(r: ^Recents, kind: Recent_Kind, path: string) {
	if kind == .Workspace && path_is_untitled_workspace(r.app, path) do return
	fresh := sh_clone(path)
	for x, i in r.list do if x.kind == kind && x.path == path {
		ordered_remove(&r.list, i)
		sh_drop(x.path)
		break
	}
	inject_at(&r.list, 0, Recent{kind, fresh})
	for len(r.list) > MAX_RECENTS do sh_drop(pop(&r.list).path)
	recents_save(r)
}

recents_remove :: proc(r: ^Recents, path: string) {
	doomed := sh_clone(path)
	defer sh_drop(doomed)
	for i := len(r.list) - 1; i >= 0; i -= 1 do if r.list[i].path == doomed {
		sh_drop(r.list[i].path)
		ordered_remove(&r.list, i)
	}
	recents_save(r)
}

recents_clear :: proc(r: ^Recents) {
	for x in r.list do sh_drop(x.path)
	clear(&r.list)
	recents_save(r)
}

@(private = "file")
recents_save :: proc(r: ^Recents) {
	a := context.temp_allocator
	list := base.js_array_create(a)
	names := [Recent_Kind]string{.Folder = "folder", .Workspace = "workspace", .File = "file"}
	for x in r.list {
		o := base.js_object_create(a)
		base.js_object_set(o, "kind", names[x.kind])
		base.js_object_set(o, "path", x.path)
		append(&list.items, o)
	}
	platform.storage_service_store(r.app.services.storage, RECENTS_KEY, list, .Application, .Machine)
	base.fire(&r.on_did_change, struct{}{})
}

