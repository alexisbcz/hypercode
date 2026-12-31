// Ported from installShellCommand in vscode/src/vs/platform/native/electron-main/nativeHostMainService.ts (MIT)
//
// The command `hc` of the terminal: a link from a folder of PATH to Contents/Resources/bin/hc of this app. Unlike VS Code it asks for an
// administrator only if no usual folder of PATH belongs to the user, and it never replaces a file that is not such a link.
package workbench

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "hc:base"
import "hc:platform"

@(private = "file")
NAME :: "hc"
@(private = "file")
IN_BUNDLE :: "/Contents/Resources/bin/" + NAME
@(private = "file")
SYSTEM_FOLDER :: "/usr/local/bin"

@(private = "file")
Work :: struct {
	window:    int,
	uninstall: bool,
	home:      string, // owned, like all strings here
	path:      string, // PATH of the login shell
	message:   string,
	failed:    bool,
}

@(private)
register_shell_command :: proc() {
	register_command({
		id = "workbench.action.installCommandLine", title = "Install 'hc' command in PATH", category = "Shell Command", palette = true,
		run = proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
			start(w, false)
			return nil
		},
	})
	register_command({
		id = "workbench.action.uninstallCommandLine", title = "Uninstall 'hc' command from PATH", category = "Shell Command", palette = true,
		run = proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
			start(w, true)
			return nil
		},
	})
}

@(private = "file")
start :: proc(w: ^Workbench, uninstall: bool) {
	k := sh_new(Work)
	k.window, k.uninstall, k.home = w.id, uninstall, sh_clone(the_application.paths.home)
	environment := application_shell_environment()
	defer base.promise_release(environment)
	_ = sh_then(environment, k, proc(data: rawptr, list: []string, _: base.Error) {
		k := (^Work)(data)
		for entry in list do if strings.has_prefix(entry, "PATH=") do sh_assign(&k.path, entry[len("PATH="):])
		base.job_run(k, proc(data: rawptr, _: ^base.Job) {
			k := (^Work)(data)
			text: string
			ok: bool
			if k.uninstall do text, ok = uninstall(k)
			else do text, ok = install(k)
			k.message, k.failed = sh_clone(text), !ok
		}, proc(data: rawptr, cancelled: bool) {
			k := (^Work)(data)
			w := application_get_window(k.window) if the_application != nil else nil
			if !cancelled && w != nil && k.message != "" {
				if k.failed do platform.notification_service_error(w.services.notification, k.message)
				else do platform.notification_service_info(w.services.notification, k.message)
			}
			sh_drop(k.home)
			sh_drop(k.path)
			sh_drop(k.message)
			free(k, sh_heap())
		})
	})
}

@(private = "file")
Found :: enum u8 {
	Nothing,
	Ours, // a link to some Hypercode.app
	Other,
}

@(private = "file")
look :: proc(file: string) -> Found {
	info, err := os.lstat(file, context.temp_allocator)
	if err != nil do return .Nothing
	if info.type != .Symlink do return .Other
	target, link_error := os.read_link(file, context.temp_allocator)
	return .Ours if link_error == nil && strings.has_suffix(target, IN_BUNDLE) else .Other
}

@(private = "file")
writable :: proc(folder: string) -> bool {
	return os.is_directory(folder) && posix.access(strings.clone_to_cstring(folder, context.temp_allocator), {.W_OK, .X_OK}) == .OK
}

// The folders where people expect such a command, the best first.
@(private = "file")
usual_folders :: proc(home: string) -> [4]string {
	return {SYSTEM_FOLDER, joined(home, "/.local/bin"), joined(home, "/bin"), "/opt/homebrew/bin"}
}

@(private = "file")
install :: proc(k: ^Work) -> (message: string, ok: bool) {
	program, path_error := os.get_executable_path(context.temp_allocator)
	folder :: "/Contents/MacOS/"
	at := strings.last_index(program, folder)
	if path_error != nil || at < 0 do return "Only Hypercode.app has the command 'hc'. This Hypercode runs without its app bundle.", false
	target := joined(program[:at], IN_BUNDLE)
	if !os.exists(target) do return "The command 'hc' is missing in this Hypercode.app.", false
	// macOS runs a downloaded app from a random place until it is moved
	if strings.contains(program, "/AppTranslocation/") || strings.has_prefix(program, "/Volumes/") do return "Move Hypercode to the Applications folder first, then install the command 'hc'.", false

	in_path := strings.split(k.path, ":", context.temp_allocator)
	chosen := ""
	for candidate in in_path {
		file := joined(candidate, "/", NAME)
		switch look(file) {
		case .Nothing:
		case .Other: return fmt.tprintf("'%s' is another program, so the command 'hc' was not installed.", file), false
		case .Ours: if chosen == "" && writable(candidate) do chosen = candidate
		}
	}
	if chosen == "" do search: for usual in usual_folders(k.home) do for candidate in in_path {
		if strings.trim_right(candidate, "/") == usual && writable(usual) {
			chosen = usual
			break search
		}
	}
	if chosen != "" {
		file := joined(chosen, "/", NAME)
		// Made beside it and moved, so that there is always one that works
		temporary := fmt.tprintf("%s.%d", file, posix.getpid())
		os.remove(temporary)
		err := os.symlink(target, temporary)
		if err == nil do err = os.rename(temporary, file)
		if err != nil {
			os.remove(temporary)
			return fmt.tprintf("The command 'hc' could not be installed in %s: %v", chosen, err), false
		}
		return fmt.tprintf("The command 'hc' is installed in %s. Try 'hc .' in a terminal.", chosen), true
	}

	if look(SYSTEM_FOLDER + "/" + NAME) == .Other do return "'" + SYSTEM_FOLDER + "/" + NAME + "' is another program, so the command 'hc' was not installed.", false
	if !as_administrator(`do shell script "/bin/mkdir -p ` + SYSTEM_FOLDER + ` && /bin/ln -sfn " & quoted form of (item 1 of argv) & " ` + SYSTEM_FOLDER + "/" + NAME + `"`, target) do return "The command 'hc' was not installed.", false
	return "The command 'hc' is installed in " + SYSTEM_FOLDER + ". Try 'hc .' in a terminal.", true
}

@(private = "file")
uninstall :: proc(k: ^Work) -> (message: string, ok: bool) {
	removed := false
	usual := usual_folders(k.home)
	folders := make([dynamic]string, context.temp_allocator)
	append(&folders, ..usual[:])
	append(&folders, ..strings.split(k.path, ":", context.temp_allocator))
	for folder in folders {
		file := joined(folder, "/", NAME)
		if folder == "" || look(file) != .Ours do continue
		if writable(folder) {
			if err := os.remove(file); err != nil do return fmt.tprintf("'%s' could not be removed: %v", file, err), false
		} else if !as_administrator(`do shell script "/bin/rm " & quoted form of (item 1 of argv)`, file) {
			return fmt.tprintf("'%s' was not removed.", file), false
		}
		removed = true
	}
	return "The command 'hc' is uninstalled." if removed else "The command 'hc' is not installed.", true
}

// macOS asks for the password. `argument` never becomes part of the script.
@(private = "file")
as_administrator :: proc(script, argument: string) -> bool {
	state, _, _, err := os.process_exec({command = {
		"/usr/bin/osascript", "-e", "on run argv", "-e", joined(script, ` with prompt "Hypercode wants to change the command 'hc'." with administrator privileges`), "-e", "end run", argument,
	}}, context.temp_allocator)
	return err == nil && state.exited && state.exit_code == 0
}
