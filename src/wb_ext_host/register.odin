// The entry point. The application calls register_ext_host once before the first window opens, and set_extension_folders with the folders of
// the enabled extensions, at first and after every change. Written for Hypercode.
package wb_ext_host

import "core:os"
import "core:strings"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

// Folders of extensions that somebody works on, with ":" between them, on Windows ";". They come on top of the installed ones and may use proposed API.
DEVELOPMENT_VARIABLE :: "HYPERCODE_EXTENSION_FOLDERS"

@(private)
folders: [dynamic]x.Extension_Folder // for all windows; owned paths
// Fires when window_host_state may give another answer, for any window.
on_did_change_state: base.Emitter(struct{})

@(private = "file")
development: []x.Extension_Folder

register_ext_host :: proc() {
	folders.allocator = heap()
	settings := [?]wb.Setting {
		wb.setting_string(NODE_PATH, "The Node.js program that runs extensions, version 22.15 or newer. Empty: `node` on the PATH of your login shell. Hypercode never downloads it.", "", .Application),
	}
	settings[0].schema.restricted = true
	wb.register_settings("extensionHost", "Extensions", 13, settings[:])
	wb.register_feature({id = FEATURE, phase = .Starting, create = service_create, destroy = service_destroy})
	wb.register_feature({id = FEATURE + ".start", phase = .Restored, create = service_start})
	wb.register_close_participant({id = FEATURE, will_close = service_will_close})
	register_output()
	register_api_commands()

	CATEGORY :: "Developer"
	wb.register_command({id = "workbench.action.restartExtensionHost", title = "Restart Extension Host", category = CATEGORY, palette = true, run = proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if s := service_of(w); s != nil do restart(s)
		return nil
	}})
	wb.register_command({id = "workbench.action.stopExtensionHost", title = "Stop Extension Host", category = CATEGORY, palette = true, run = proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if s := service_of(w); s != nil && s.host != nil do base.promise_release(x.host_stop(s.host))
		return nil
	}})

	if list := os.get_env(DEVELOPMENT_VARIABLE, context.temp_allocator); list != "" {
		found := make([dynamic]x.Extension_Folder, heap())
		for path in strings.split(list, ";" when ODIN_OS == .Windows else ":", context.temp_allocator) do if path != "" do append(&found, x.Extension_Folder{path = wb.sh_clone(path), under_development = true})
		development = found[:]
		set_extension_folders(nil)
	}
}

// All enabled extensions, also those without code: others may ask for them. Copies what it needs.
set_extension_folders :: proc(installed: []x.Extension_Folder) {
	for f in folders do delete(f.path, heap())
	clear(&folders)
	for f in installed do append(&folders, x.Extension_Folder{wb.sh_clone(f.path), f.is_builtin, f.under_development})
	for f in development do append(&folders, x.Extension_Folder{wb.sh_clone(f.path), false, true})
	contributions_update()
	defer base.fire(&on_did_change_state, struct{}{})
	app := wb.application()
	if app == nil do return
	for w in app.windows do if s := service_of(w); s != nil && s.host != nil {
		x.host_set_extensions(s.host, folders[:])
		start_if_needed(s)
		// An open file may be what a new extension waits for
		for id in w.editor_services.languages.requested_rich_languages do activate_quietly(s, strings.concatenate({"onLanguage:", id}, context.temp_allocator))
	}
}

// The host of a window. `message` says why it failed; borrowed until the state changes.
window_host_state :: proc(w: ^wb.Workbench) -> (state: x.Host_State, failure: x.Failure, message: string) {
	s := service_of(w)
	if s == nil || s.host == nil do return .Stopped, .None, ""
	if s.host.state != .Failed do return s.host.state, .None, ""
	return .Failed, s.host.failure, s.host.failure_text
}

// A link "hypercode://publisher.name/path" for an extension. False when no extension of that name takes links.
open_extension_url :: proc(w: ^wb.Workbench, url: base.Uri) -> bool {
	s := service_of(w)
	return s != nil && urls_open(s, url)
}

@(private)
warn :: proc(w: ^wb.Workbench, message: string) {
	if w.services.notification != nil do platform.notification_service_warn(w.services.notification, message)
}
