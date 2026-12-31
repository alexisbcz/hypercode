// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/browser/{fileActions.contribution,fileCommands,
// fileActions}.ts (MIT)
// The commands of the explorer and of the open editors, with their keys and menus. Commands of the explorer take the uri of an item as
// their first argument; without one they act on its selection.
package wb_files

import "core:fmt"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import "hc:gfx"
import "hc:platform"
import pui "hc:platform_ui"
import "hc:trees"
import wb "hc:workbench"

// Opens terminals in folders. The terminal package fills it through the application.
Open_In_Terminal_Hook :: struct {
	data: rawptr,
	open: proc(data: rawptr, w: ^wb.Workbench, folders: []string), // absolute paths, borrowed for the call
}

@(private)
open_in_terminal_hook: Open_In_Terminal_Hook

// Once at the start, before a window opens. Without it there is no "Open in Integrated Terminal".
set_open_in_terminal :: proc(hook: Open_In_Terminal_Hook) {open_in_terminal_hook = hook}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Run :: #type proc(w: ^wb.Workbench, args: []any)

@(private = "file")
Extra :: struct {
	category:       string, // "" = "File"
	palette:        bool,
	icon:           base.Theme_Icon,
	key, mac:       u32,
	mac_too:        u32, // a second key on the Mac
	key_when:       ^platform.Context_Key_Expression,
	when_:          ^platform.Context_Key_Expression, // enabled
	menus:          []platform.Action2_Menu,
	requires_trust: bool,
}

@(private = "file")
command :: proc(id, title: string, run: Run, x := Extra{}) {
	Entry :: struct {run: Run}
	entry := new_clone(Entry{run}, heap())
	wb.register_disposable(base.to_disposable(entry, proc(data: rawptr) {free(data, heap())}))
	second := [1]u32{x.mac_too}
	rule := platform.Keybinding_Rule{when_ = x.key_when, weight = int(platform.Keybinding_Weight.Workbench_Contrib) + 10}
	rule.keys.primary = x.key
	if x.mac != 0 do rule.keys.mac = platform.Platform_Keys{primary = x.mac, secondary = second[:] if x.mac_too != 0 else nil}
	rules := [1]platform.Keybinding_Rule{rule}
	d := wb.Command_Descriptor {
		id = id, title = title, category = x.category if x.category != "" else "File", icon = x.icon, precondition = x.when_, palette = x.palette,
		menus = x.menus, keybindings = rules[:] if x.key != 0 || x.mac != 0 else nil, requires_trust = x.requires_trust, data = entry,
		run = run_entry,
	}
	wb.register_command(d)

	run_entry :: proc(data: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		(^Entry)(data).run(w, args)
		return nil
	}
}

@(private = "file")
has :: proc(name: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_has(name)}
@(private = "file")
no :: proc(name: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_not(name)}
@(private = "file")
all_of :: proc(list: ..^platform.Context_Key_Expression) -> ^platform.Context_Key_Expression {return platform.context_key_expr_and(..list)}

// The items to act on, with those of the selection when the argument is one of them.
@(private = "file")
targets_of :: proc(w: ^wb.Workbench, args: []any) -> (e: ^Explorer, item: ^Explorer_Item, targets: []^Explorer_Item) {
	e = explorer_of(w)
	if e == nil do return
	if text := wb.sh_arg_string(args, 0); text != "" {
		uri, ok := base.uri_parse(text, allocator = temp())
		if !ok do return
		item = explorer_find(e, uri)
		if item == nil do return
	} else if e.tree != nil {
		targets = explorer_targets(e, nil)
		if len(targets) > 0 do item = targets[0]
		return
	}
	return e, item, explorer_targets(e, item)
}

// The argument, or the file of the active editor.
@(private = "file")
resource_of :: proc(w: ^wb.Workbench, args: []any) -> (uri: base.Uri, ok: bool) {
	if text := wb.sh_arg_string(args, 0); text != "" do return base.uri_parse(text, allocator = temp())
	input := w.editors.active_input(w.editors.data) if w.editors.active_input != nil else nil
	if input == nil do return
	return input.resource.?
}

@(private)
register_file_commands :: proc() {
	context_menu, title := platform.MENU_EXPLORER_CONTEXT, platform.MENU_VIEW_TITLE
	in_explorer := platform.context_key_expr_equals("view", EXPLORER_VIEW_ID)
	focus := has("filesExplorerFocus")
	is_folder, is_root, is_writable := has("explorerResourceIsFolder"), has("explorerResourceIsRoot"), no("explorerResourceReadonly")
	is_file, not_root := no("explorerResourceIsFolder"), no("explorerResourceIsRoot")
	has_folder := platform.context_key_expr_not_equals("workspaceFolderCount", "0")
	key :: proc(k: base.Key_Code) -> u32 {return u32(k)}

	// Making
	create :: proc(w: ^wb.Workbench, args: []any, is_folder: bool) {
		if len(w.workspace.folders) == 0 do return
		_, item, _ := targets_of(w, args)
		folder := base.uri_clone(item_folder(item).resource if item != nil else w.workspace.folders[0].uri, temp())
		wb.views_open_view(w, EXPLORER_VIEW_ID, true)
		if e := explorer_of(w); e != nil do explorer_start_create(e, folder, is_folder)
	}
	command("explorer.newFile", "New File...", proc(w: ^wb.Workbench, args: []any) {create(w, args, false)}, {
		palette = true, icon = base.CODICON_NEW_FILE, when_ = all_of(has_folder, is_writable),
		menus = {{id = title, group = "navigation", order = 10, when_ = in_explorer}, {id = context_menu, group = "navigation", order = 4, when_ = is_folder}},
	})
	command("explorer.newFolder", "New Folder...", proc(w: ^wb.Workbench, args: []any) {create(w, args, true)}, {
		palette = true, icon = base.CODICON_NEW_FOLDER, when_ = all_of(has_folder, is_writable),
		menus = {{id = title, group = "navigation", order = 20, when_ = in_explorer}, {id = context_menu, group = "navigation", order = 6, when_ = is_folder}},
	})

	// The view
	command("workbench.files.action.refreshFilesExplorer", "Refresh Explorer", proc(w: ^wb.Workbench, _: []any) {
		if e := explorer_of(w); e != nil do explorer_refresh_all(e)
	}, {palette = true, icon = base.CODICON_REFRESH, when_ = has_folder, menus = {{id = title, group = "navigation", order = 30, when_ = in_explorer}}})
	command("workbench.files.action.collapseExplorerFolders", "Collapse Folders in Explorer", proc(w: ^wb.Workbench, _: []any) {
		e := explorer_of(w)
		if e == nil || e.tree == nil do return
		c := e.tree.controller
		paths := trees.file_tree_controller_get_expanded_paths(c, temp())
		// The innermost ones first. The folders of the window stay open when they are all there is
		#reverse for path in paths {
			item := explorer_item(e, path)
			if item != nil && item.parent == nil && len(e.roots) == 1 do continue
			if handle, ok := trees.file_tree_controller_get_item(c, path, temp()); ok do trees.item_collapse(handle)
		}
	}, {palette = true, icon = base.CODICON_COLLAPSE_ALL, when_ = has_folder, menus = {{id = title, group = "navigation", order = 40, when_ = in_explorer}}})
	reveal :: proc(w: ^wb.Workbench, args: []any) {
		if uri, ok := resource_of(w, args); ok && folder_of(w, uri) != nil do explorer_reveal(w, uri)
	}
	command("revealInExplorer", "Reveal in Explorer View", reveal, {
		menus = {
			{id = platform.MENU_EDITOR_TITLE_CONTEXT, group = "2_files", order = 30, when_ = all_of(has("isFileSystemResource"), has_folder)},
			{id = platform.MENU_OPEN_EDITORS_CONTEXT, group = "navigation", order = 40, when_ = all_of(has("isFileSystemResource"), has_folder, no("groupFocusedInOpenEditors"))},
		},
	})
	command("workbench.files.action.showActiveFileInExplorer", "Reveal Active File in Explorer View", proc(w: ^wb.Workbench, _: []any) {reveal(w, nil)}, {palette = true, when_ = has_folder})

	// Opening
	command("explorer.openToSide", "Open to the Side", proc(w: ^wb.Workbench, args: []any) {
		if e, _, targets := targets_of(w, args); e != nil && len(targets) > 0 {
			for item in targets do if !item.is_directory do open_resource(w, item.resource, {pinned = true}, .Side_Group)
			return
		}
		if uri, ok := resource_of(w, args); ok do open_resource(w, uri, {pinned = true}, .Side_Group)
	}, {
		key = CMD | key(.Enter), mac = CTRL | key(.Enter), key_when = all_of(focus, is_file),
		menus = {
			{id = context_menu, group = "navigation", order = 10, when_ = is_file},
			{id = platform.MENU_OPEN_EDITORS_CONTEXT, group = "navigation", order = 10, when_ = all_of(has("resourceSet"), no("groupFocusedInOpenEditors"))},
		},
	})
	command("filesExplorer.openFilePreserveFocus", "Open File without Moving the Focus", proc(w: ^wb.Workbench, args: []any) {
		_, _, targets := targets_of(w, args)
		for item in targets do if !item.is_directory do open_resource(w, item.resource, {preserve_focus = true, pinned = len(targets) > 1})
	})
	command("explorer.revealInFinder", platform.REVEAL_LABEL, proc(w: ^wb.Workbench, args: []any) {
		_, _, targets := targets_of(w, args)
		paths := make([dynamic]string, temp())
		for item in targets do if item.resource.scheme == base.SCHEMAS_FILE do append(&paths, base.uri_fs_path(item.resource, temp()))
		if len(paths) > 0 do gfx.shell_reveal(paths[:])
	}, {mac = CMD | ALT | key(.Key_R), key = SHIFT | ALT | key(.Key_R), key_when = focus, menus = {{id = context_menu, group = "navigation", order = 20, when_ = has("isFileSystemResource")}}})
	command("explorer.openInIntegratedTerminal", "Open in Integrated Terminal", proc(w: ^wb.Workbench, args: []any) {
		if open_in_terminal_hook.open == nil do return
		folders := make([dynamic]string, temp())
		add :: proc(folders: ^[dynamic]string, uri: base.Uri) {
			if uri.scheme != base.SCHEMAS_FILE do return
			path := base.uri_fs_path(uri, temp())
			for other in folders do if other == path do return
			append(folders, path)
		}
		_, _, targets := targets_of(w, args)
		for item in targets do if folder := item_folder(item); folder != nil do add(&folders, folder.resource)
		if len(targets) == 0 do if uri, ok := resource_of(w, args); ok do add(&folders, base.resources_dirname(uri, temp()))
		if len(folders) > 0 do open_in_terminal_hook.open(open_in_terminal_hook.data, w, folders[:])
	}, {
		requires_trust = true,
		menus = {
			{id = context_menu, group = "navigation", order = 25, when_ = all_of(has("filesTerminalAvailable"), has("isFileSystemResource"))},
			{id = platform.MENU_OPEN_EDITORS_CONTEXT, group = "navigation", order = 30, when_ = all_of(has("filesTerminalAvailable"), has("isFileSystemResource"))},
		},
	})

	// The folders of the workspace
	wb.register_menu_item(context_menu, "workbench.action.addRootFolder", "Add Folder to Workspace...", "2_workspace", 10, is_root)
	command("explorer.removeFolderFromWorkspace", "Remove Folder from Workspace", proc(w: ^wb.Workbench, args: []any) {
		_, _, targets := targets_of(w, args)
		paths := make([dynamic]string, temp())
		for item in targets do if item.parent == nil do append(&paths, base.uri_fs_path(item.resource, temp()))
		if len(paths) > 0 do base.promise_release(wb.workspace_remove_folders(w, paths[:])) // reports its errors
	}, {menus = {{id = context_menu, group = "2_workspace", order = 30, when_ = all_of(is_root, platform.context_key_expr_equals("workbenchState", "workspace"))}}})

	register_compare_commands()

	// Cut, copy, paste
	command("filesExplorer.cut", "Cut", proc(w: ^wb.Workbench, args: []any) {
		e, item, _ := targets_of(w, args)
		if e != nil do explorer_copy(e, explorer_operation_targets(e, item), true)
	}, {key = CMD | key(.Key_X), key_when = all_of(focus, not_root), menus = {{id = context_menu, group = "5_cutcopypaste", order = 8, when_ = all_of(not_root, is_writable)}}})
	command("filesExplorer.copy", "Copy", proc(w: ^wb.Workbench, args: []any) {
		e, item, _ := targets_of(w, args)
		if e != nil do explorer_copy(e, explorer_operation_targets(e, item), false)
	}, {key = CMD | key(.Key_C), key_when = all_of(focus, not_root), menus = {{id = context_menu, group = "5_cutcopypaste", order = 10, when_ = not_root}}})
	command("filesExplorer.paste", "Paste", proc(w: ^wb.Workbench, args: []any) {
		if e, item, _ := targets_of(w, args); e != nil && item != nil do explorer_paste(e, item)
	}, {key = CMD | key(.Key_V), key_when = all_of(focus, is_writable), menus = {{id = context_menu, group = "5_cutcopypaste", order = 20, when_ = all_of(is_folder, is_writable)}}})
	command("explorer.duplicate", "Duplicate", proc(w: ^wb.Workbench, args: []any) {
		e, item, _ := targets_of(w, args)
		if e != nil do explorer_duplicate(e, explorer_operation_targets(e, item))
	}, {menus = {{id = context_menu, group = "5_cutcopypaste", order = 30, when_ = not_root}}})
	command("filesExplorer.cancelCut", "Cancel Cut", proc(w: ^wb.Workbench, _: []any) {
		explorer_set_cut(w, nil)
		platform.clipboard_service_write_resources(w.services.clipboard, nil)
	}, {key = key(.Escape), key_when = all_of(focus, has("explorerResourceCut"))})

	// Paths
	copy_paths :: proc(w: ^wb.Workbench, args: []any, relative: bool) {
		_, _, targets := targets_of(w, args)
		lines := make([]string, len(targets), temp())
		separator := wb.sh_string(w, "explorer.copyRelativePathSeparator" if relative else "explorer.copyPathSeparator", "auto")
		for item, i in targets {
			if relative do lines[i] = platform.label_service_get_uri_label(w.services.labels, item.resource, {relative = true, no_prefix = true}, temp())
			else do lines[i] = base.uri_fs_path(item.resource, temp())
			if separator == "\\" do lines[i], _ = strings.replace_all(lines[i], "/", "\\", temp())
		}
		if len(lines) > 0 do platform.clipboard_service_write_text(w.services.clipboard, u16s(strings.join(lines, "\n", temp())))
	}
	command("explorer.copyPath", "Copy Path", proc(w: ^wb.Workbench, args: []any) {copy_paths(w, args, false)}, {
		key = SHIFT | ALT | key(.Key_C), mac = CMD | ALT | key(.Key_C), key_when = focus, menus = {{id = context_menu, group = "6_copypath", order = 10}},
	})
	command("explorer.copyRelativePath", "Copy Relative Path", proc(w: ^wb.Workbench, args: []any) {copy_paths(w, args, true)}, {
		mac = SHIFT | CMD | ALT | key(.Key_C), key_when = focus, menus = {{id = context_menu, group = "6_copypath", order = 20}},
	})

	// Renaming and deleting
	command("renameFile", "Rename...", proc(w: ^wb.Workbench, args: []any) {
		if e, item, _ := targets_of(w, args); e != nil do explorer_start_rename(e, item)
	}, {
		key = key(.F2), mac = key(.Enter), mac_too = key(.F2), key_when = all_of(focus, not_root, is_writable), when_ = is_writable,
		menus = {{id = context_menu, group = "7_modification", order = 10, when_ = not_root}},
	})
	remove :: proc(w: ^wb.Workbench, args: []any, use_trash: bool) {
		e, item, _ := targets_of(w, args)
		if e != nil do explorer_delete(e, explorer_operation_targets(e, item), use_trash)
	}
	trash := has("explorerResourceMoveableToTrash")
	command("moveFileToTrash", "Delete", proc(w: ^wb.Workbench, args: []any) {remove(w, args, true)}, {
		key = key(.Delete), mac = CMD | key(.Backspace), mac_too = key(.Delete), key_when = all_of(focus, trash),
		menus = {{id = context_menu, group = "7_modification", order = 20, when_ = all_of(not_root, trash)}},
	})
	command("deleteFile", "Delete Permanently", proc(w: ^wb.Workbench, args: []any) {remove(w, args, false)}, {
		key = SHIFT | key(.Delete), mac = CMD | ALT | key(.Backspace), mac_too = SHIFT | key(.Delete), key_when = all_of(focus, not_root),
		menus = {{id = context_menu, group = "7_modification", order = 20, when_ = all_of(not_root, no("explorerResourceMoveableToTrash"))}},
	})
	// The keys of "Delete" where there is no Trash
	command("explorer.deleteWithoutTrash", "Delete Permanently", proc(w: ^wb.Workbench, args: []any) {remove(w, args, false)}, {
		key = key(.Delete), mac = CMD | key(.Backspace), mac_too = key(.Delete), key_when = all_of(focus, not_root, no("explorerResourceMoveableToTrash")),
	})

	register_undo()
	register_open_editors_menus()
}

@(private = "file")
register_undo :: proc() {
	focus := has("filesExplorerFocus")
	undo :: proc(_: rawptr, services: ^platform.Services, _: base.Js_Value) -> (bool, ^base.Promise(struct{})) {
		f, s := files_of(wb.workbench_of(services)), services.undo_redo
		if f == nil || s == nil || !platform.undo_redo_service_can_undo(s, f.operations.source) do return false, nil
		return true, platform.undo_redo_service_undo(s, f.operations.source)
	}
	redo :: proc(_: rawptr, services: ^platform.Services, _: base.Js_Value) -> (bool, ^base.Promise(struct{})) {
		f, s := files_of(wb.workbench_of(services)), services.undo_redo
		if f == nil || s == nil || !platform.undo_redo_service_can_redo(s, f.operations.source) do return false, nil
		return true, platform.undo_redo_service_redo(s, f.operations.source)
	}
	if eb.undo_command != nil do wb.register_disposable(eb.multi_command_add_implementation(eb.undo_command, 110, "explorer", nil, undo, focus))
	if eb.redo_command != nil do wb.register_disposable(eb.multi_command_add_implementation(eb.redo_command, 110, "explorer", nil, redo, focus))
}

// Commands that exist already, for the menu of an open editor.
@(private = "file")
register_open_editors_menus :: proc() {
	menu := platform.MENU_OPEN_EDITORS_CONTEXT
	editor, on_disk, dirty := no("groupFocusedInOpenEditors"), has("isFileSystemResource"), has("dirtyEditorFocusedInOpenEditors")
	Item :: struct {
		id, title, group: string,
		order:            f64,
		when_:            ^platform.Context_Key_Expression,
	}
	items := [?]Item {
		{"revealFileInOS", platform.REVEAL_LABEL, "navigation", 20, all_of(editor, on_disk)},
		{"copyFilePath", "Copy Path", "1_cutcopypaste", 10, all_of(editor, on_disk)},
		{"copyRelativeFilePath", "Copy Relative Path", "1_cutcopypaste", 20, all_of(editor, on_disk)},
		{"workbench.action.files.save", "Save", "2_save", 10, all_of(editor, dirty)},
		{"workbench.action.files.revert", "Revert File", "2_save", 20, all_of(editor, has("revertableEditorFocusedInOpenEditors"))},
		{"workbench.action.files.saveAll", "Save All", "2_save", 30, nil},
		{"workbench.files.action.compareWithSaved", "Compare with Saved", "3_compare", 10, all_of(editor, on_disk, dirty)},
		{"compareFiles", "Compare with Selected", "3_compare", 20, all_of(editor, on_disk, has("resourceSelectedForCompare"))},
		{"selectForCompare", "Select for Compare", "3_compare", 30, all_of(editor, on_disk)},
		{"workbench.action.closeActiveEditor", "Close", "4_close", 10, editor},
		{"workbench.action.closeOtherEditors", "Close Others", "4_close", 20, editor},
		{"workbench.action.closeUnmodifiedEditors", "Close Saved", "4_close", 30, nil},
		{"workbench.action.closeEditorsInGroup", "Close All", "4_close", 40, nil},
	}
	for i in items do wb.register_menu_item(menu, i.id, i.title, i.group, i.order, i.when_)

	in_view := platform.context_key_expr_equals("view", OPEN_EDITORS_VIEW_ID)
	command("openEditors.newUntitledFile", "New Untitled Text File", proc(w: ^wb.Workbench, _: []any) {
		wb.run_command_by_id(w, "workbench.action.files.newUntitledFile")
	}, {icon = base.CODICON_NEW_FILE, menus = {{id = platform.MENU_VIEW_TITLE, group = "navigation", order = 10, when_ = in_view}}})
	command("openEditors.saveAll", "Save All", proc(w: ^wb.Workbench, _: []any) {
		wb.run_command_by_id(w, "workbench.action.files.saveAll")
	}, {icon = base.CODICON_SAVE_ALL, menus = {{id = platform.MENU_VIEW_TITLE, group = "navigation", order = 20, when_ = in_view}}})
	command("openEditors.closeAll", "Close All Editors", proc(w: ^wb.Workbench, _: []any) {
		wb.run_command_by_id(w, "workbench.action.closeAllEditors")
	}, {icon = base.CODICON_CLOSE_ALL, menus = {{id = platform.MENU_VIEW_TITLE, group = "navigation", order = 30, when_ = in_view}}})
}

// ---------------------------------------------------------------------------------------------------------------------
// Comparing

@(private = "file")
CLIPBOARD_SCHEME :: "clipboardCompare"

// The text of the clipboard as a document, for one window.
@(private)
register_clipboard_text :: proc(f: ^Files) {
	s := wb.editors_of(f.w)
	if s == nil || s.files == nil do return
	provider := wb.Text_Content_Provider {
		provide = proc(_: rawptr, w: ^wb.Workbench, _: base.Uri) -> ^base.Promise(string16) {
			p := base.promise_create(string16, proc(text: string16) {delete(base.text_units(text), heap())})
			base.promise_resolve(p, platform.clipboard_service_read_text(w.services.clipboard, allocator = heap()))
			return p
		},
	}
	base.store_add(&f.store, wb.text_files_register_content_provider(s.files, CLIPBOARD_SCHEME, provider))
}

@(private = "file")
Compare :: struct {
	window: int,
	uri:    base.Uri, // owned
}

@(private = "file")
register_compare_commands :: proc() {
	menu := platform.MENU_EXPLORER_CONTEXT
	is_file := all_of(no("explorerResourceIsFolder"), has("isFileSystemResource"))
	one := no("explorerTwoFilesSelected")
	wb.register_menu_item(menu, "compareFiles", "Compare with Selected", "3_compare", 20, all_of(is_file, one, has("resourceSelectedForCompare")))
	wb.register_menu_item(menu, "selectForCompare", "Select for Compare", "3_compare", 30, all_of(is_file, one))
	command("compareSelected", "Compare Selected", proc(w: ^wb.Workbench, args: []any) {
		_, _, targets := targets_of(w, args)
		if len(targets) != 2 || targets[0].is_directory || targets[1].is_directory do return
		report(w, wb.open_diff_editor(w, targets[0].resource, targets[1].resource, options = {pinned = true}))
	}, {menus = {{id = menu, group = "3_compare", order = 30, when_ = has("explorerTwoFilesSelected")}}})

	command("workbench.files.action.compareFileWith", "Compare Active File With...", proc(w: ^wb.Workbench, args: []any) {
		uri, ok := resource_of(w, args)
		if !ok {
			platform.notification_service_info(w.services.notification, "Please open a file first to compare it with another file.")
			return
		}
		c := new_clone(Compare{w.id, base.uri_clone(uri, heap())}, heap())
		p := pui.quick_access_pick(pui.quick_input_service_quick_access(w.ui.quick_input), "", {placeholder = "Select a file to compare with", item_activation = .Second, enabled_provider_prefixes = []string{""}})
		defer base.promise_release(p)
		_ = wb.sh_then(p, c, proc(data: rawptr, result: pui.Quick_Pick_Result, err: base.Error) {
			c := (^Compare)(data)
			w := wb.application_get_window(c.window)
			if w == nil || err != nil || !result.accepted || len(result.items) == 0 do return
			if other, found := result.items[0].resource.?; found do report(w, wb.open_diff_editor(w, c.uri, other, options = {pinned = true}))
		}, proc(data: rawptr) {
			base.uri_destroy((^Compare)(data).uri, heap())
			free(data, heap())
		})
	}, {palette = true})

	command("workbench.files.action.compareWithClipboard", "Compare Active File with Clipboard", proc(w: ^wb.Workbench, args: []any) {
		uri, ok := resource_of(w, args)
		s := wb.editors_of(w)
		if !ok || s == nil do return
		clipboard := uri
		clipboard.scheme = CLIPBOARD_SCHEME
		wb.text_files_refresh_virtual(s.files, clipboard)
		name := uri_name(uri)
		report(w, wb.open_diff_editor(w, clipboard, uri, fmt.tprintf("Clipboard \u2194 %s", name), {pinned = true}))
	}, {palette = true, key = base.key_chord(CMD | u32(base.Key_Code.Key_K), u32(base.Key_Code.Key_C)), key_when = no("editorTextFocus")})
}
