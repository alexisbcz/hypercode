// The files and the environment of the application: where its state lives, which paths the command line means, the variables of the
// login shell, and the message that a second instance sends to the first one.
package workbench

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "hc:base"

// Makes the folders. All strings are owned.
@(private)
application_paths :: proc() -> (p: Application_Paths) {
	p.home = os_home_directory(sh_heap())
	p.user_data = os_user_data_directory(p.home, sh_heap())
	in_data :: proc(p: Application_Paths, name: string) -> string {return joined_in(sh_heap(), p.user_data, "/", name)}
	p.settings = in_data(p, "User/settings.json")
	p.keybindings = in_data(p, "User/keybindings.json")
	p.storage = in_data(p, "User/state.json")
	p.workspaces = in_data(p, "workspaces")
	p.backups = in_data(p, "backups")
	p.untitled = in_data(p, "untitled-workspaces")
	p.themes = in_data(p, "themes")
	p.extensions = in_data(p, "extensions")
	// Others on this machine have no business in unsaved files
	private_folder :: os.Permissions{.Read_User, .Write_User, .Execute_User}
	for folder in ([?]string{p.user_data, joined(p.user_data, "/User"), p.workspaces, p.backups, p.untitled, p.themes, p.extensions}) {
		if err := os.make_directory_all(folder, private_folder); err != nil && err != .Exist do fmt.eprintln("Cannot create", folder, err)
	}
	return
}

@(private)
absolute_path :: proc(path: string, allocator := context.allocator) -> string {
	if out, err := os.get_absolute_path(path, context.temp_allocator if base.IS_WINDOWS else allocator); err == nil {
		when ODIN_OS == .Windows do return base.win_path_as_on_disk(out, allocator)
		else do return out
	}
	return strings.clone(path, allocator)
}

// Blocks; for a job.
@(private)
path_kind :: proc(path: string) -> Path_Kind {
	if os.is_directory(path) do return .Folder
	return .Workspace_File if strings.has_suffix(path, ".code-workspace") else .File
}

// ---------------------------------------------------------------------------------------------------------------------
// The environment of the login shell

@(private)
MARKER :: "__hypercode_environment__"

@(private = "file")
Environment_Job :: struct {
	inherit: bool, // started from a terminal, whose variables are already right
}

@(private)
resolve_shell_environment :: proc() -> ^base.Promise([]string) {
	j := sh_new(Environment_Job)
	j.inherit = os.get_env("TERM", context.temp_allocator) != ""
	return base.promise_from_job(j, proc(data: rawptr, _: ^base.Job) -> ([]string, base.Error) {
		h := sh_heap()
		own, _ := os.environ(h)
		if (^Environment_Job)(data).inherit do return own, nil
		text, ok := os_shell_environment(h)
		defer delete(text, h)
		if !ok do return own, nil
		first := strings.index(text, MARKER)
		last := strings.last_index(text, MARKER)
		if first < 0 || last <= first do return own, nil
		out := make([dynamic]string, h)
		rest := text[first + len(MARKER):last]
		for entry in strings.split_iterator(&rest, "\x00") {
			// Those of the helper shell itself
			if strings.index_byte(entry, '=') <= 0 || strings.has_prefix(entry, "SHLVL=") || strings.has_prefix(entry, "_=") || strings.has_prefix(entry, "PWD=") || strings.has_prefix(entry, "OLDPWD=") do continue
			append(&out, strings.clone(entry, h))
		}
		if len(out) == 0 {
			delete(out)
			return own, nil
		}
		destroy_environment(own)
		return out[:], nil
	}, proc(data: rawptr) {free(data, sh_heap())}, nil, destroy_environment)
}

@(private = "file")
destroy_environment :: proc(list: []string) {
	for s in list do delete(s, sh_heap())
	delete(list, sh_heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// One instance per user. The second one hands over what it was asked to open. Fields end with a zero byte, which no path contains.

// In the temp allocator.
@(private)
instance_text :: proc(paths: []Open_Path, request: Open_Request) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d\x00%d\x00", int(request.new_window), int(request.reuse_window))
	for p in paths do fmt.sbprintf(&b, "%s\x00%d\x00%d\x00", p.path, p.line, p.column)
	return strings.to_string(b)
}

// Whether this process is the first; otherwise the first one has got the request.
@(private)
instance_claim :: proc(user_data: string, paths: []Open_Path, request: Open_Request) -> bool {
	return os_instance_claim(user_data, instance_text(paths, request), proc(message: string) {
		// On a thread of its own
		copied := sh_new(string)
		copied^ = sh_clone(message)
		base.main_queue_post(copied, proc(data: rawptr) {
			text := (^string)(data)
			instance_message(text^)
			sh_drop(text^)
			free(text, sh_heap())
		})
	})
}

@(private)
instance_release :: proc() {os_instance_release()}

@(private = "file")
instance_message :: proc(message: string) {
	if the_application == nil do return
	fields := strings.split(message, "\x00", context.temp_allocator)
	if len(fields) < 2 do return
	request := Open_Request{new_window = fields[0] == "1", reuse_window = fields[1] == "1"}
	list := make([dynamic]Open_Path, context.temp_allocator)
	for i := 2; i + 2 < len(fields); i += 3 {
		if !strings.has_prefix(fields[i], "/") && ODIN_OS != .Windows do continue
		line, _ := strconv.parse_int(fields[i + 1], 10)
		column, _ := strconv.parse_int(fields[i + 2], 10)
		append(&list, Open_Path{fields[i], line, column})
	}
	if len(list) > 0 do application_open_paths(list[:], request)
	else if !the_application.started do return
	else if request.new_window || the_application.active == nil do _ = application_open_window({})
	else do window_focus(the_application.active)
}
