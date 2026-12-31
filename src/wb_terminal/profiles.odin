// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminal/browser/{terminalProfileService,terminalProfileResolverService,terminalProfileQuickpick}.ts and
// vscode/src/vs/platform/terminal/node/{terminalProfiles,terminalEnvironment}.ts (MIT)
// Which shells there are, how a new terminal starts, in which directory and with which environment.
package wb_terminal

import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:platform_ui"
import "hc:pty"
import wb "hc:workbench"

// A shell that the user can choose. Strings are borrowed from the allocator it was listed with.
Profile :: struct {
	name:         string,
	path:         string, // absolute
	args:         []string,
	icon, color:  string,
	env:          []pty.Env_Var,
	override:     bool, // the name of the profile is the title
	login:        bool,
	is_default:   bool,
	is_detected:  bool, // from the list of shells of the system, not from the settings
}

LOGIN_SHELL_NAME :: "Login Shell"

@(private)
default_profiles :: proc() -> base.Js_Value {
	h := wb.sh_heap()
	profiles := base.js_object_create(h)
	for p in DEFAULT_PROFILES {
		o := base.js_object_create(h)
		base.js_object_set(o, "path", p.path)
		if p.login {
			args := base.js_array_create(h)
			append(&args.items, base.Js_Value("-l"))
			base.js_object_set(o, "args", args)
		}
		if p.icon != "" do base.js_object_set(o, "icon", p.icon)
		base.js_object_set(profiles, p.name, o)
	}
	return profiles
}

@(private = "file")
is_program :: proc(path: string) -> bool {
	return path != "" && os.exists(path) && !os.is_dir(path)
}

// Looks up a program in the PATH of the terminals and in the usual places.
@(private = "file")
find_program :: proc(t: ^Terminals, name: string, allocator := context.temp_allocator) -> string {
	when ODIN_OS == .Windows {
		search_path, _ := env_lookup(t.environment, "PATH")
		if strings.contains_any(name, "/\\") do return strings.clone(base.win_editor_path(name), allocator) if base.win_is_program(name) else ""
		if found := system_program(name, search_path, allocator); found != "" do return found
		return base.win_find_program(name, search_path, allocator)
	}
	if strings.contains(name, "/") do return strings.clone(name, allocator) if is_program(name) else ""
	path, _ := env_lookup(t.environment, "PATH")
	for dir in strings.split_iterator(&path, ":") {
		if dir == "" do continue
		candidate := base.path_join(dir, name, allocator = context.temp_allocator)
		if is_program(candidate) do return strings.clone(candidate, allocator)
	}
	for dir in PROGRAM_FOLDERS {
		candidate := base.path_join(dir, name, allocator = context.temp_allocator)
		if is_program(candidate) do return strings.clone(candidate, allocator)
	}
	return ""
}

@(private = "file")
env_from_object :: proc(o: ^base.Js_Object, allocator := context.temp_allocator) -> []pty.Env_Var {
	if o == nil do return nil
	out := make([dynamic]pty.Env_Var, allocator)
	cursor: base.Js_Map_Cursor
	for {
		key, value := base.js_map_next(&o.props, &cursor) or_break
		#partial switch v in value {
		case string: append(&out, pty.Env_Var{key, v})
		case base.Js_Null: append(&out, pty.Env_Var{key, nil})
		case f64, bool: append(&out, pty.Env_Var{key, base.js_value_stringify(value, allocator = allocator)})
		}
	}
	return out[:]
}

// A profile from the settings. False when none of its paths exists.
@(private = "file")
profile_from_object :: proc(t: ^Terminals, name: string, o: ^base.Js_Object, allocator := context.temp_allocator) -> (p: Profile, ok: bool) {
	p.name = strings.clone(name, allocator)
	#partial switch path in base.js_object_get(o, "path") {
	case string: p.path = find_program(t, variables_resolve_sync(t.w, nil, path), allocator)
	case ^base.Js_Array:
		for item in path.items {
			text := item.(string) or_continue
			p.path = find_program(t, variables_resolve_sync(t.w, nil, text), allocator)
			if p.path != "" do break
		}
	}
	when ODIN_OS == .Windows do switch js_text(o, "source") { // instead of a path
	case "PowerShell": p.path = system_program("pwsh", "", allocator)
	case "Git Bash": p.path = system_program("git-bash", env_lookup(t.environment, "PATH") or_else "", allocator)
	}
	if p.path == "" do return
	args := make([dynamic]string, allocator)
	#partial switch v in base.js_object_get(o, "args") {
	case string: append(&args, variables_resolve_sync(t.w, nil, v, allocator))
	case ^base.Js_Array: for item in v.items do if s, is_text := item.(string); is_text do append(&args, variables_resolve_sync(t.w, nil, s, allocator))
	}
	p.args = args[:]
	p.icon, p.color = strings.clone(js_text(o, "icon"), allocator), strings.clone(js_text(o, "color"), allocator)
	if nested := js_object(o, "icon"); nested != nil do p.icon = strings.clone(js_text(nested, "id"), allocator)
	p.override = js_flag(o, "overrideName")
	p.env = env_from_object(js_object(o, "env"), allocator)
	return p, true
}

// The profiles of the settings, then the other shells of the system. Everything is in `allocator`, or borrowed from the settings.
profiles_list :: proc(t: ^Terminals, allocator := context.temp_allocator) -> []Profile {
	out := make([dynamic]Profile, allocator)
	configuration := t.w.services.configuration
	default_name := wb.sh_string(t.w, PREFIX + "defaultProfile." + OS_KEY)
	if profiles, ok := platform.configuration_service_get_value(configuration, PREFIX + "profiles." + OS_KEY).(^base.Js_Object); ok {
		cursor: base.Js_Map_Cursor
		for {
			name, value := base.js_map_next(&profiles.props, &cursor) or_break
			o := value.(^base.Js_Object) or_continue
			p := profile_from_object(t, name, o, allocator) or_continue
			p.is_default = name == default_name
			append(&out, p)
		}
	}
	// The shells that the system lists, unless a profile starts them already
	if text, err := os.read_entire_file(SHELL_LIST, context.temp_allocator); err == nil {
		rest := string(text)
		for line in strings.split_lines_iterator(&rest) {
			path := strings.trim_space(line)
			if path == "" || path[0] == '#' || !is_program(path) do continue
			name := base.path_basename(path)
			known := false
			for p in out do if p.path == path || p.name == name do known = true
			if known do continue
			append(&out, Profile{name = strings.clone(name, allocator), path = strings.clone(path, allocator), login = base.IS_MACINTOSH, is_detected = true})
		}
	}
	return out[:]
}

// How a new terminal starts without a choice: the default profile, else the login shell of the user.
@(private)
default_launch :: proc(t: ^Terminals, allocator := context.temp_allocator) -> Launch {
	if name := wb.sh_string(t.w, PREFIX + "defaultProfile." + OS_KEY); name != "" {
		for p in profiles_list(t, allocator) do if p.is_default do return profile_launch(p)
		platform.notification_service_warn(t.w.services.notification, "The default terminal profile does not exist. The login shell starts instead.")
	}
	return {login = base.IS_MACINTOSH} // on Linux the desktop session has read the profile already
}

// For tasks and the debugger: the automation profile, else the default one.
@(private)
automation_launch :: proc(t: ^Terminals, allocator := context.temp_allocator) -> Launch {
	if o, ok := platform.configuration_service_get_value(t.w.services.configuration, PREFIX + "automationProfile." + OS_KEY).(^base.Js_Object); ok {
		if p, found := profile_from_object(t, "", o, allocator); found do return profile_launch(p)
	}
	return default_launch(t, allocator)
}

@(private)
profile_launch :: proc(p: Profile) -> Launch {
	return {
		name = p.name if p.override else "", shell = p.path, args = p.args, login = p.login, env = p.env, icon = p.icon, color = p.color, profile = p.name,
	}
}

@(private = "file")
Profile_Pick :: struct {
	window: int,
	run:    proc(t: ^Terminals, launch: Launch, name: string),
}

// Lets the user choose a profile. `run` borrows the launch.
@(private)
profile_pick :: proc(t: ^Terminals, placeholder: string, run: proc(t: ^Terminals, launch: Launch, name: string)) {
	l := pick_list_create()
	detected := false
	profiles := profiles_list(t)
	for p in profiles do if !p.is_detected {
		if len(l.items) == 0 do pick_list_separator(l, "profiles")
		profile_item(l, p)
	}
	for p in profiles do if p.is_detected {
		if !detected do pick_list_separator(l, "detected")
		detected = true
		profile_item(l, p)
	}
	d := wb.sh_new(Profile_Pick)
	d^ = {t.w.id, run}
	pick_show(t.w, l, {placeholder = placeholder, match_on_description = true}, d, proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		terminals := terminals_of(w)
		if item == nil || terminals == nil do return
		for p in profiles_list(terminals) do if p.name == item.id {
			(^Profile_Pick)(data).run(terminals, profile_launch(p), p.name)
			return
		}
	}, free_ref)
}

@(private = "file")
profile_item :: proc(l: ^Pick_List, p: Profile) {
	icon := p.icon if p.icon != "" else "terminal"
	label := strings.concatenate({"$(", icon, ") ", p.name, " (Default)" if p.is_default else ""}, context.temp_allocator)
	parts := make([dynamic]string, context.temp_allocator)
	append(&parts, p.path)
	append(&parts, ..p.args)
	pick_list_add(l, p.name, label, strings.join(parts[:], " ", context.temp_allocator))
}

// ---------------------------------------------------------------------------------------------------------------------
// Directory

// The folder of the workspace that new terminals belong to: that of the active editor, else the first one. nil without folders.
@(private)
active_folder :: proc(w: ^wb.Workbench) -> ^platform.Workspace_Folder {
	folders := w.workspace.folders
	if len(folders) == 0 do return nil
	if len(folders) > 1 && w.editors.active_input != nil {
		if input := w.editors.active_input(w.editors.data); input != nil {
			if uri, ok := input.resource.?; ok {
				if folder := platform.workspace_get_folder(w.workspace, uri); folder != nil do return folder
			}
		}
	}
	return folders[0]
}

// Where a terminal without an explicit directory starts: terminal.integrated.cwd, relative to the folder, else the folder, else home.
@(private)
initial_directory :: proc(t: ^Terminals, folder: ^platform.Workspace_Folder, allocator := context.temp_allocator) -> string {
	home := pty.home_directory(context.temp_allocator)
	root := base.uri_fs_path(folder.uri, context.temp_allocator) if folder != nil else home
	configured := platform.configuration_service_get_string(t.w.services.configuration, PREFIX + "cwd", "", overrides_for(folder))
	if configured != "" {
		path := strings.trim_space(variables_resolve_sync(t.w, folder, configured))
		if path == "~" do path = home
		else if strings.has_prefix(path, "~/") do path = base.path_join(home, path[2:], allocator = context.temp_allocator)
		else if path != "" && !base.path_is_absolute(path) do path = base.path_join(root, path, allocator = context.temp_allocator)
		if path != "" do return strings.clone(path, allocator)
	}
	return strings.clone(root, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Environment

// What a process of a terminal gets on top of the variables that the terminal itself sets, in the temp allocator.
@(private)
build_environment :: proc(t: ^Terminals, folder: ^platform.Workspace_Folder, extra: []pty.Env_Var) -> []pty.Env_Var {
	out := make([dynamic]pty.Env_Var, context.temp_allocator)
	if wb.sh_bool(t.w, PREFIX + "inheritEnv", true) {
		for entry in t.environment {
			equals := strings.index_byte(entry, '=')
			if equals <= 0 do continue
			// Values that describe another terminal, or this one better
			switch entry[:equals] {
			case "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID", "COLORTERM", "COLUMNS", "LINES", "SHLVL", "PWD", "OLDPWD", "_", "TERMCAP", "TERMINFO", "WINDOWID": continue
			}
			append(&out, pty.Env_Var{entry[:equals], entry[equals + 1:]})
		}
	}
	if o, ok := platform.configuration_service_get_value(t.w.services.configuration, PREFIX + "env." + OS_KEY, overrides_for(folder)).(^base.Js_Object); ok {
		for v in env_from_object(o) {
			text, has := v.value.?
			append(&out, pty.Env_Var{v.name, variables_resolve_sync(t.w, folder, text) if has else nil})
		}
	}
	for v in extra {
		text, has := v.value.?
		// PATH from settings may refer to the variables of the login shell
		append(&out, pty.Env_Var{v.name, variables_resolve_sync(t.w, folder, text) if has && strings.contains(text, "${env:") else v.value})
	}
	return out[:]
}

// Runs once; the result is copied.
@(private)
environment_load :: proc(t: ^Terminals) {
	p := wb.application_shell_environment()
	defer base.promise_release(p)
	id := wb.sh_new(int)
	id^ = t.w.id
	_ = wb.sh_then(p, id, proc(data: rawptr, value: []string, _: base.Error) {
		w := wb.application_get_window((^int)(data)^)
		if w == nil do return
		terminals := terminals_of(w)
		if terminals == nil || terminals.environment_ready do return
		terminals.environment = list_clone(value)
		terminals.environment_ready = true
		waiting := slice.clone(terminals.instances[:], context.temp_allocator)
		for i in waiting do if i.starting do instance_start(i)
	}, free_ref)
}
