// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/browser/{fileActions,fileImportExport}.ts and
// views/explorerViewer.ts (FileDragAndDrop; MIT)
// Moving and copying files: cut, copy, paste, duplicate, and drag and drop, also from and to the Finder.
package wb_files

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

@(private = "file")
Transfer :: struct {
	window:      int,
	sources:     []base.Uri, // owned
	folder:      base.Uri, // owned: the target
	is_copy:     bool,
	naming:      bool, // give copies a new name when theirs is taken
	open:        bool, // open a single file afterwards
	clear_cut:   bool,
	targets:     []base.Uri, // owned, one per source
	overwrites:  []bool,
	refs:        int,
}

@(private = "file")
transfer_release :: proc(data: rawptr) {
	t := (^Transfer)(data)
	t.refs -= 1
	if t.refs > 0 do return
	for uri in t.sources do base.uri_destroy(uri, heap())
	for uri in t.targets do base.uri_destroy(uri, heap())
	delete(t.sources, heap())
	delete(t.targets, heap())
	delete(t.overwrites, heap())
	base.uri_destroy(t.folder, heap())
	free(t, heap())
}

@(private = "file")
Transfer_Options :: struct {
	is_copy, naming, open, clear_cut: bool,
}

// Moves or copies into a folder. Never replaces anything without asking.
@(private = "file")
transfer_start :: proc(w: ^wb.Workbench, sources: []base.Uri, folder: base.Uri, options: Transfer_Options) {
	t := new(Transfer, heap())
	t^ = {window = w.id, folder = base.uri_clone(folder, heap()), is_copy = options.is_copy, naming = options.naming, open = options.open, clear_cut = options.clear_cut, refs = 1}
	list := make([dynamic]base.Uri, heap())
	for uri in sources {
		// Moving something to where it is changes nothing
		if !t.is_copy && same_uri(base.resources_dirname(uri, temp()), folder) do continue
		if uri_is_inside(folder, uri) && !(t.is_copy && same_uri(folder, uri)) {
			wb.sh_report(w, base.error_create(fmt.tprintf("'%s' cannot go into itself.", uri_name(uri))))
			continue
		}
		append(&list, base.uri_clone(uri, heap()))
	}
	t.sources = list[:]
	defer transfer_release(t)
	if len(t.sources) == 0 {
		if t.clear_cut do explorer_set_cut(w, nil)
		return
	}
	t.refs += 1
	p := platform.file_service_resolve(w.services.files, folder)
	defer base.promise_release(p)
	_ = wb.sh_then(p, t, transfer_name, transfer_release)
}

// The folder is known: finds the names and what they would replace.
@(private = "file")
transfer_name :: proc(data: rawptr, stat: platform.File_Stat, err: base.Error) {
	t := (^Transfer)(data)
	w := wb.application_get_window(t.window)
	if w == nil do return
	if err != nil {
		wb.sh_report(w, err)
		return
	}
	ignore_case := !platform.file_service_has_capability(w.services.files, t.folder, .Path_Case_Sensitive)
	fold :: proc(name: string, ignore_case: bool) -> string {return strings.to_lower(name, temp()) if ignore_case else name}
	taken := make(map[string]struct{}, temp())
	for child in stat.children do taken[fold(child.name, ignore_case)] = {}
	folders := make(map[string]struct{}, temp())
	for child in stat.children do if child.is_directory do folders[child.name] = {}
	smart := wb.sh_string(w, "explorer.incrementalNaming", "simple") == "smart"

	for source in t.sources {
		target := base.resources_join_path(t.folder, uri_name(source), allocator = temp())
		if !t.naming && !same_uri(source, target) && uri_is_inside(source, target) {
			wb.sh_report(w, base.error_create(fmt.tprintf("'%s' cannot replace the folder that it is in.", uri_name(source))))
			return
		}
	}

	targets := make([]base.Uri, len(t.sources), heap())
	t.overwrites = make([]bool, len(t.sources), heap())
	replaced := make([dynamic]string, temp())
	for source, i in t.sources {
		name := uri_name(source)
		// A copy next to the original always gets a new name
		if t.naming || t.is_copy && same_uri(base.resources_join_path(t.folder, name, allocator = temp()), source) {
			is_folder := uri_is_folder(w, source, folders, t.folder)
			for (fold(name, ignore_case) in taken) do name = increment_file_name(name, is_folder, smart)
		} else if fold(name, ignore_case) in taken {
			t.overwrites[i] = true
			append(&replaced, name)
		}
		taken[fold(name, ignore_case)] = {}
		targets[i] = base.resources_join_path(t.folder, name, allocator = heap())
	}
	t.targets = targets
	if len(replaced) == 0 {
		transfer_run(t, w)
		return
	}
	message, detail := "", "This action is irreversible!"
	if len(replaced) == 1 {
		message = fmt.tprintf("A file or folder with the name '%s' already exists in the destination folder. Do you want to replace it?", replaced[0])
	} else {
		message = fmt.tprintf("The following %d files and/or folders already exist in the destination folder. Do you want to replace them?", len(replaced))
		detail = strings.concatenate({platform.get_file_names_message(replaced[:], temp()), "\n", detail}, temp())
	}
	if has_trash(w.services.files, t.folder) {
		detail, _ = strings.replace(detail, "This action is irreversible!", "What is replaced goes to the Trash.", 1, temp())
	}
	t.refs += 1
	p := w.services.dialog.confirm(w.services.dialog.data, {base_options = {type = .Warning, message = message, detail = detail}, primary_button = "&&Replace"})
	defer base.promise_release(p)
	_ = wb.sh_then(p, t, proc(data: rawptr, r: platform.Confirmation_Result, _: base.Error) {
		t := (^Transfer)(data)
		if w := wb.application_get_window(t.window); w != nil && r.confirmed do transfer_run(t, w)
	}, transfer_release)
}

// The new name of a folder has its number at the end, that of a file before the extension.
@(private = "file")
uri_is_folder :: proc(w: ^wb.Workbench, uri: base.Uri, folders: map[string]struct{}, folder: base.Uri) -> bool {
	if e := explorer_of(w); e != nil do if item := explorer_find(e, uri); item != nil do return item.is_directory
	if same_uri(base.resources_dirname(uri, temp()), folder) do return uri_name(uri) in folders
	return uri.scheme == base.SCHEMAS_FILE && disk_kind_of(base.uri_fs_path(uri, temp()), true) == .Directory
}

@(private = "file")
transfer_run :: proc(t: ^Transfer, w: ^wb.Workbench) {
	f := files_of(w)
	if f == nil do return
	use_trash := has_trash(w.services.files, t.folder)
	steps := make([]File_Step, len(t.sources), temp())
	for source, i in t.sources {
		steps[i] = {kind = .Copy if t.is_copy else .Move, uri = source, target = t.targets[i], overwrite = t.overwrites[i], use_trash = use_trash}
	}
	verb := "Copy" if t.is_copy else "Move"
	label := fmt.tprintf("%s %d files", verb, len(steps))
	if len(steps) == 1 do label = fmt.tprintf("%s %s", verb, uri_name(t.sources[0]))
	undoable, confirm := file_operations_undoable(w, len(steps) > 1)
	t.refs += 1
	p := file_operations_run(f.operations, steps, {label = label, code = "undoredo.copy" if t.is_copy else "undoredo.move", undoable = undoable, confirm = confirm})
	defer base.promise_release(p)
	_ = wb.sh_then(p, t, proc(data: rawptr, outcome: File_Operation_Outcome, err: base.Error) {
		t := (^Transfer)(data)
		w := wb.application_get_window(t.window)
		if w == nil do return
		if t.clear_cut do explorer_set_cut(w, nil)
		if err != nil {
			wb.sh_report(w, err)
			return
		}
		e := explorer_of(w)
		if len(outcome.resources) == 0 do return
		last := outcome.resources[len(outcome.resources) - 1]
		Done :: struct {
			open: bool,
		}
		if e == nil do return
		explorer_refresh(e, explorer_find(e, t.folder))
		explorer_locate(e, last, new_clone(Done{t.open && len(outcome.resources) == 1}, heap()), proc(e: ^Explorer, item: ^Explorer_Item, data: rawptr) {
			if item == nil do return
			explorer_select_item(e, item, {focus = true})
			if (^Done)(data).open && !item.is_directory do open_resource(e.w, item.resource, {pinned = true, preserve_focus = true})
		}, proc(data: rawptr) {free(data, heap())})
	}, transfer_release)
}

// ---------------------------------------------------------------------------------------------------------------------
// The clipboard

// The rows of these files are pale until they are pasted. nil: none.
@(private)
explorer_set_cut :: proc(w: ^wb.Workbench, uris: []base.Uri) {
	e := explorer_of(w)
	if e == nil do return
	for uri in e.cut do base.uri_destroy(uri, heap())
	clear(&e.cut)
	for uri in uris do append(&e.cut, base.uri_clone(uri, heap()))
	platform.context_key_set(e.keys.cut, len(e.cut) > 0)
	explorer_redraw(e)
}

@(private)
explorer_copy :: proc(e: ^Explorer, items: []^Explorer_Item, is_cut: bool) {
	list := make([dynamic]^Explorer_Item, temp())
	for item in items do if !is_cut || item.parent != nil do append(&list, item)
	if len(list) == 0 do return
	uris := item_resources(list[:])
	platform.clipboard_service_write_resources(e.w.services.clipboard, uris)
	explorer_set_cut(e.w, uris if is_cut else nil)
}

@(private = "file")
Paste :: struct {
	window: int,
	folder: base.Uri, // owned
	list:   []base.Uri, // owned
}

@(private)
explorer_paste :: proc(e: ^Explorer, target: ^Explorer_Item) {
	w := e.w
	uris := platform.clipboard_service_read_resources(w.services.clipboard, temp())
	folder := item_folder(target)
	if len(uris) == 0 || folder == nil do return
	// A folder that is pasted on itself goes next to itself
	if folder.parent != nil && len(uris) == 1 && same_uri(folder.resource, uris[0]) do folder = folder.parent
	is_cut := len(e.cut) == len(uris) && len(uris) > 0
	if is_cut do for uri in e.cut {
		found := false
		for other in uris do if same_uri(uri, other) do found = true
		if !found do is_cut = false
	}
	if is_cut {
		transfer_start(w, uris, folder.resource, {clear_cut = true})
		return
	}
	// Files from other applications, which may be anywhere, and many
	is_native := platform.clipboard_service_has_native_files(w.services.clipboard)
	for uri in uris do if folder_of(w, uri) != nil do is_native = false
	if !is_native || !wb.sh_bool(w, "explorer.confirmPasteNative", true) {
		paste_copies(w, uris, folder.resource)
		return
	}
	names := make([]string, len(uris), temp())
	for uri, i in uris do names[i] = uri_name(uri)
	message := fmt.tprintf("Are you sure you want to paste the following %d files?", len(uris))
	if len(uris) == 1 do message = fmt.tprintf("Are you sure you want to paste '%s'?", names[0])
	n := new(Paste, heap())
	n^ = {w.id, base.uri_clone(folder.resource, heap()), make([]base.Uri, len(uris), heap())}
	for uri, i in uris do n.list[i] = base.uri_clone(uri, heap())
	p := w.services.dialog.confirm(w.services.dialog.data, {
		base_options = {
			message = message, checkbox = platform.Dialog_Checkbox{label = "Do not ask me again"},
			detail = platform.get_file_names_message(names, temp()) if len(uris) > 1 else nil,
		},
		primary_button = "&&Paste",
	})
	defer base.promise_release(p)
	_ = wb.sh_then(p, n, proc(data: rawptr, r: platform.Confirmation_Result, _: base.Error) {
		n := (^Paste)(data)
		w := wb.application_get_window(n.window)
		if w == nil || !r.confirmed do return
		if r.checkbox_checked.? or_else false do wb.setting_update(w, "explorer.confirmPasteNative", false)
		paste_copies(w, n.list, n.folder)
	}, paste_free)
}

@(private = "file")
paste_copies :: proc(w: ^wb.Workbench, uris: []base.Uri, folder: base.Uri) {
	transfer_start(w, uris, folder, {is_copy = true, naming = wb.sh_string(w, "explorer.incrementalNaming", "simple") != "disabled", open = true})
}

// A copy of each item next to it.
@(private)
explorer_duplicate :: proc(e: ^Explorer, items: []^Explorer_Item) {
	folders := make([dynamic]^Explorer_Item, temp())
	for item in items do if item.parent != nil && !slice.contains(folders[:], item.parent) do append(&folders, item.parent)
	for folder in folders {
		list := make([dynamic]^Explorer_Item, temp())
		for item in items do if item.parent == folder do append(&list, item)
		transfer_start(e.w, item_resources(list[:]), folder.resource, {is_copy = true, naming = true, open = len(items) == 1})
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Drag and drop

@(private)
explorer_drag_config :: proc(e: ^Explorer) -> trees.Drag_And_Drop_Config {
	return {
		data = e, can_drag = can_drag, can_drop = can_drop, open_on_drop_delay = 500, on_drag_start = on_drag_start,
		can_drop_external = can_drop_external, on_drop_external = on_drop_external,
	}
}

@(private = "file")
can_drag :: proc(data: rawptr, paths: []string) -> bool {
	e := (^Explorer)(data)
	if explorer_is_editing(e) do return false
	for path in paths do if item := explorer_item(e, path); item == nil || item.parent == nil do return false
	return true
}

// Other applications get the files, for a copy.
@(private = "file")
on_drag_start :: proc(data: rawptr, transfer: ^dom.Data_Transfer, paths: []string) {
	e := (^Explorer)(data)
	uris := make([dynamic]base.Uri, temp())
	text := make([dynamic]string, temp())
	for path in paths do if item := explorer_item(e, path); item != nil {
		append(&uris, item.resource)
		if item.resource.scheme != base.SCHEMAS_FILE do continue
		file := base.uri_fs_path(item.resource, temp())
		append(&text, file)
		append(&transfer.files, strings.clone(file, transfer.files.allocator))
	}
	transfer.effect_allowed = {.Copy, .Move}
	dom.transfer_set_data(transfer, "text/uri-list", base.uri_list_create(uris[:], temp()))
	dom.transfer_set_data(transfer, "text/plain", strings.join(text[:], "\n", temp()))
}

@(private = "file")
drop_folder :: proc(e: ^Explorer, target: trees.Drop_Target) -> ^Explorer_Item {
	if target.kind == .Root || target.directory_path == "" {
		// Below the rows of a workspace: its last folder
		return e.roots[len(e.roots) - 1] if len(e.roots) > 0 else nil
	}
	return item_folder(explorer_item(e, target.directory_path))
}

@(private = "file")
can_drop :: proc(data: rawptr, event: trees.Drop_Context) -> bool {
	e := (^Explorer)(data)
	folder := drop_folder(e, event.target)
	if folder == nil || folder.readonly do return false
	for path in event.dragged_paths do if item := explorer_item(e, path); item == nil || item_is_in(folder, item) do return false
	return true
}

@(private = "file")
can_drop_external :: proc(data: rawptr, transfer: ^dom.Data_Transfer, target: trees.Drop_Target) -> bool {
	folder := drop_folder((^Explorer)(data), target)
	return folder != nil && dom.transfer_has(transfer, "Files")
}

// The tree would move the rows at once. The drop is taken before it gets there, because the user is asked first.
@(private)
explorer_listen_drop :: proc(e: ^Explorer) {
	wb.sh_listen(&e.store, e.view.body, .Drag_Over, e, proc(data: rawptr, event: ^dom.Event) {
		// After the tree, which always wants to move
		e := (^Explorer)(data)
		if e.tree == nil || !event.default_prevented do return
		if _, is_own := trees.file_tree_controller_get_drag_session(e.tree.controller); is_own do event.transfer.drop_effect = .Copy if event.alt_key else .Move
	})
	wb.sh_listen(&e.store, e.view.body, .Drop, e, proc(data: rawptr, event: ^dom.Event) {
		e := (^Explorer)(data)
		if e.tree == nil do return
		c := e.tree.controller
		session, is_own := trees.file_tree_controller_get_drag_session(c)
		if !is_own do return
		dom.prevent_default(event)
		dom.stop_propagation(event)
		folder := drop_folder(e, session.target) if session.has_target else nil
		items := make([dynamic]^Explorer_Item, temp())
		for path in session.dragged_paths do if item := explorer_item(e, path); item != nil do append(&items, item)
		is_copy := event.alt_key
		trees.file_tree_controller_cancel_drag(c)
		if folder != nil && len(items) > 0 do drop_own(e, items[:], folder, is_copy)
	}, true)
}

@(private = "file")
drop_own :: proc(e: ^Explorer, items: []^Explorer_Item, folder: ^Explorer_Item, is_copy: bool) {
	w := e.w
	list := make([dynamic]^Explorer_Item, temp())
	for item in items {
		if !is_copy && item.parent == folder do continue
		// The files below a closed row come along
		append(&list, item)
		if item.nest_count > 0 && item.parent != nil {
			handle, ok := trees.file_tree_controller_get_item(e.tree.controller, item.key, temp())
			if !ok || !trees.item_is_expanded(handle) do for other in item.parent.children do if other.nested_in == item && !slice.contains(items, other) do append(&list, other)
		}
	}
	if len(list) == 0 do return
	uris := item_resources(list[:])
	if is_copy {
		paste_copies(w, uris, folder.resource)
		return
	}
	if !wb.sh_bool(w, "explorer.confirmDragAndDrop", true) {
		transfer_start(w, uris, folder.resource, {})
		return
	}
	names := make([]string, len(uris), temp())
	for uri, i in uris do names[i] = uri_name(uri)
	message := fmt.tprintf("Are you sure you want to move the following %d files into '%s'?", len(uris), folder.name)
	if len(uris) == 1 do message = fmt.tprintf("Are you sure you want to move '%s' into '%s'?", names[0], folder.name)
	n := new(Paste, heap())
	n^ = {w.id, base.uri_clone(folder.resource, heap()), make([]base.Uri, len(uris), heap())}
	for uri, i in uris do n.list[i] = base.uri_clone(uri, heap())
	p := w.services.dialog.confirm(w.services.dialog.data, {
		base_options = {
			message = message, checkbox = platform.Dialog_Checkbox{label = "Do not ask me again"},
			detail = platform.get_file_names_message(names, temp()) if len(uris) > 1 else nil,
		},
		primary_button = "&&Move",
	})
	defer base.promise_release(p)
	_ = wb.sh_then(p, n, proc(data: rawptr, r: platform.Confirmation_Result, _: base.Error) {
		n := (^Paste)(data)
		w := wb.application_get_window(n.window)
		if w == nil || !r.confirmed do return
		if r.checkbox_checked.? or_else false do wb.setting_update(w, "explorer.confirmDragAndDrop", false)
		transfer_start(w, n.list, n.folder, {})
	}, paste_free)
}

@(private = "file")
paste_free :: proc(data: rawptr) {
	n := (^Paste)(data)
	for uri in n.list do base.uri_destroy(uri, heap())
	delete(n.list, heap())
	base.uri_destroy(n.folder, heap())
	free(n, heap())
}

// Files of the Finder are copied. Folders on the empty space can also become folders of the workspace.
@(private = "file")
on_drop_external :: proc(data: rawptr, transfer: ^dom.Data_Transfer, target: trees.Drop_Target, _: bool) {
	e := (^Explorer)(data)
	w := e.w
	folder := drop_folder(e, target)
	paths := dom.transfer_files(transfer)
	if folder == nil || len(paths) == 0 do return
	uris := make([]base.Uri, len(paths), temp())
	only_folders := true
	for path, i in paths {
		uris[i] = base.uri_file(path, temp())
		if disk_kind_of(path, true) != .Directory do only_folders = false
	}
	if !only_folders || target.kind != .Root || target.hovered_path != "" {
		drop_copies(w, uris, folder.resource)
		return
	}

	n := new(Paste, heap())
	n^ = {w.id, base.uri_clone(folder.resource, heap()), make([]base.Uri, len(uris), heap())}
	for uri, i in uris do n.list[i] = base.uri_clone(uri, heap())
	many := len(uris) > 1
	message := fmt.tprintf("Do you want to copy the folders or add them to the workspace?")
	if !many do message = fmt.tprintf("Do you want to copy '%s' or add '%s' as a folder to the workspace?", uri_name(uris[0]), uri_name(uris[0]))
	buttons := [2]platform.Prompt_Button {
		{"&&Add Folders to Workspace" if many else "&&Add Folder to Workspace", n, proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
			return base.promise_resolved(base.Js_Value(f64(1)))
		}},
		{"&&Copy Folders" if many else "&&Copy Folder", n, proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
			return base.promise_resolved(base.Js_Value(f64(2)))
		}},
	}
	p := w.services.dialog.prompt(w.services.dialog.data, {base_options = {type = .Question, message = message}, buttons = buttons[:], cancel_button = true})
	defer base.promise_release(p)
	_ = wb.sh_then(p, n, proc(data: rawptr, r: platform.Prompt_Result, _: base.Error) {
		n := (^Paste)(data)
		w := wb.application_get_window(n.window)
		if w == nil do return
		switch r.result.(f64) or_else 0 {
		case 1:
			list := make([]string, len(n.list), temp())
			for uri, i in n.list do list[i] = base.uri_fs_path(uri, temp())
			base.promise_release(wb.workspace_add_folders(w, list)) // reports its errors
		case 2: drop_copies(w, n.list, n.folder)
		}
	}, paste_free)
}

@(private = "file")
drop_copies :: proc(w: ^wb.Workbench, uris: []base.Uri, folder: base.Uri) {
	transfer_start(w, uris, folder, {is_copy = true, open = wb.sh_bool(w, "explorer.autoOpenDroppedFile", true)})
}
