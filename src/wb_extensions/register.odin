// VS Code extensions in the user interface: the Extensions view, the page of one extension, and the commands. What extensions bring as data
// works in the services that exist; their code belongs to the extension host, which `app` joins with set_host_hooks.
// register_extensions is the only other entry point. See docs/EXTENSIONS.md. Written for Hypercode.
package wb_extensions

import "core:strings"
import "hc:base"
import "hc:extensions"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
CMD :: base.KEY_MOD_CTRL_CMD

@(private = "file")
Run :: proc(data: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value)

@(private = "file")
command :: proc(id, title: string, run: Run, palette := true, icon := base.Theme_Icon{}, menus: []platform.Action2_Menu = nil) {
	wb.register_command({id = id, title = title, category = "Extensions", palette = palette, icon = icon, menus = menus, run = run})
}

// Before the settings are read and windows exist: themes and settings of extensions belong to the first frame.
register_extensions :: proc() {
	manager_start()
	wb.register_disposable(base.to_disposable(nil, proc(_: rawptr) {
		manager_stop()
		pictures_shutdown()
		readme_shutdown()
	}))

	wb.register_view_container({
		id = CONTAINER, title = "Extensions", icon = base.CODICON_EXTENSIONS, order = 4, location = .Side_Bar, merge_single_view = true,
		open_command = wb.View_Open_Command{title = "Show Extensions", mnemonic_title = "E&&xtensions", keybinding = {primary = CMD | base.KEY_MOD_SHIFT | u32(base.Key_Code.Key_X)}},
	})
	wb.register_view({id = VIEW, container_id = CONTAINER, name = "Extensions", icon = base.CODICON_EXTENSIONS, order = 1, cannot_hide = true, create = view_create})
	register_details()

	// The languages of a window exist before its editors come back
	wb.register_feature({id = "extensions.languages", phase = .Starting, create = proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
		return languages_create(w, manager.current)
	}, destroy = proc(instance: rawptr) {languages_destroy((^Window_Languages)(instance))}})
	// Folders that look like extensions, but are none
	wb.register_feature({id = "extensions.problems", phase = .Restored, create = proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
		@(static) told: bool
		if told || manager.current == nil do return nil
		told = true
		for problem in manager.current.list.problems do platform.notification_service_warn(w.services.notification, problem)
		return nil
	}})
	register_commands()
}

@(private = "file")
register_commands :: proc() {
	only := platform.context_key_expr_equals("view", VIEW)
	in_menu :: proc(only: ^platform.Context_Key_Expression, group: string, order: f64) -> platform.Action2_Menu {return {id = platform.MENU_VIEW_TITLE, when_ = only, group = group, order = order}}

	command("workbench.extensions.action.installVSIX", "Install from VSIX...", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		if path := argument(args); path != "" {
			install_file(w, path)
			return nil
		}
		types := [?]string{"vsix"}
		filters := [?]platform.File_Filter{{name = "VSIX Extensions", extensions = types[:]}}
		files := w.services.file_dialog
		p := files.show_open_dialog(files.data, {title = "Install from VSIX", open_label = {with_mnemonic = "&&Install"}, can_select_files = true, can_select_many = true, filters = filters[:]})
		defer base.promise_release(p)
		_ = wb.sh_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, uris: []base.Uri, err: base.Error) {
			w := wb.application_get_window(int(uintptr(data)))
			if w == nil do return
			if err != nil do wb.sh_report(w, err)
			for uri in uris do install_file(w, base.uri_fs_path(uri, context.temp_allocator))
		})
		return nil
	}, icon = {id = "folder-opened"}, menus = {in_menu(only, "3_install", 1)})
	command("workbench.extensions.action.checkForUpdates", "Check for Extension Updates", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		check_updates(w)
		return nil
	}, icon = base.CODICON_REFRESH, menus = {in_menu(only, "navigation", 1)})
	command("workbench.extensions.action.updateAllExtensions", "Update All Extensions", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if updates_count() > 0 do update_all(w)
		else do check_updates(w, true)
		return nil
	}, menus = {in_menu(only, "1_updates", 2)})
	command("workbench.extensions.action.enableAll", "Enable All Extensions", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		set_enabled(w, all_ids(), true)
		return nil
	}, menus = {in_menu(only, "2_enablement", 1)})
	command("workbench.extensions.action.disableAll", "Disable All Installed Extensions", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		set_enabled(w, all_ids(), false)
		return nil
	}, menus = {in_menu(only, "2_enablement", 2)})
	command("workbench.extensions.action.openExtensionsFolder", "Open Extensions Folder", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		platform.command_service_run(w.services.commands, "revealFileInOS", base.uri_file(manager.folder, context.temp_allocator))
		return nil
	}, menus = {in_menu(only, "3_install", 2)})

	Search :: struct {
		id, title, text: string,
	}
	@(static, rodata) searches := [?]Search {
		{"workbench.extensions.action.showInstalledExtensions", "Show Installed Extensions", "@installed "},
		{"workbench.extensions.action.showEnabledExtensions", "Show Enabled Extensions", "@enabled "},
		{"workbench.extensions.action.showDisabledExtensions", "Show Disabled Extensions", "@disabled "},
		{"workbench.extensions.action.listOutdatedExtensions", "Show Outdated Extensions", "@outdated "},
		{"workbench.extensions.action.showPopularExtensions", "Show Popular Extensions", "@popular "},
		{"workbench.extensions.action.installExtensions", "Install Extensions", ""},
		{"workbench.extensions.action.clearExtensionsSearchResults", "Clear Extensions Search Results", ""},
	}
	for &s in searches do wb.register_command({id = s.id, title = s.title, category = "Extensions", palette = true, data = &s, run = proc(data: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		view_search(w, (^Search)(data).text)
		return nil
	}})

	// With an id or a text, for other commands and keybindings
	command("workbench.extensions.search", "Search Extensions", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		view_search(w, argument(args))
		return nil
	}, palette = false)
	command("extension.open", "Open Extension", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		if id := argument(args); extensions.id_is_valid(id) do details_open(w, id, nil, nil, true)
		return nil
	}, palette = false)
	command("workbench.extensions.installExtension", "Install Extension", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		if id := argument(args); strings.has_suffix(id, ".vsix") do install_file(w, id)
		else if id != "" do install(w, {id})
		return nil
	}, palette = false)
	command("workbench.extensions.uninstallExtension", "Uninstall Extension", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		uninstall(w, argument(args))
		return nil
	}, palette = false)
}

// A text, or the address of a file.
@(private = "file")
argument :: proc(args: []any) -> string {
	if len(args) == 0 do return ""
	if uri, ok := args[0].(base.Uri); ok do return base.uri_fs_path(uri, context.temp_allocator)
	return wb.sh_arg_string(args, 0)
}

@(private = "file")
all_ids :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for e in installed_all() do append(&out, e.id)
	return out[:]
}
