// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/browser/fileActions.ts (openExplorerAndCreate,
// validateFileName, renameHandler; MIT)
// New files and folders, and new names, typed into the rows of the explorer.
package wb_files

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

@(private)
explorer_is_editing :: proc(e: ^Explorer) -> bool {
	return e.tree != nil && trees.file_tree_controller_get_renaming_path(e.tree.controller) != ""
}

@(private)
explorer_renaming_config :: proc(e: ^Explorer) -> trees.Renaming_Config {
	return {data = e, can_rename = can_rename, on_error = on_error, on_rename = on_rename, validate = validate}
}

@(private = "file")
can_rename :: proc(data: rawptr, item: trees.Renaming_Item) -> bool {
	i := explorer_item((^Explorer)(data), item.path)
	return i != nil && i.parent != nil
}

@(private = "file")
on_error :: proc(data: rawptr, message: string) {
	platform.notification_service_error((^Explorer)(data).w.services.notification, message)
}

// The folder of a row that is edited, new rows included.
@(private = "file")
folder_of_row :: proc(e: ^Explorer, path: string) -> ^Explorer_Item {
	slash := strings.last_index_byte(strings.trim_suffix(path, "/"), '/')
	if slash < 0 do return e.roots[0] if !e.is_multi && len(e.roots) > 0 else nil
	return item_folder(explorer_item(e, path[:slash + 1]))
}

@(private = "file")
same_name :: proc(e: ^Explorer, folder: ^Explorer_Item, a, b: string) -> bool {
	if platform.file_service_has_capability(e.w.services.files, folder.resource, .Path_Case_Sensitive) do return a == b
	return strings.equal_fold(a, b)
}

// What is wrong with a name, or "". `item` is the one that gets it, nil for a new one.
@(private = "file")
name_problem :: proc(e: ^Explorer, folder, item: ^Explorer_Item, name: string) -> string {
	if problem := file_name_problem(name); problem != "" do return problem
	first := name
	if slash := strings.index_byte(name, '/'); slash >= 0 && strings.trim_right(name, "/") != name[:slash] do return "" // in another folder, which may not be known
	first = strings.trim_right(first, "/")
	for child in folder.children do if child != item && same_name(e, folder, child.name, first) {
		return fmt.tprintf("A file or folder %s already exists at this location. Please choose a different name.", first)
	}
	return ""
}

@(private = "file")
validate :: proc(data: rawptr, item: trees.Renaming_Item, value: string) -> string {
	e := (^Explorer)(data)
	folder := folder_of_row(e, item.path)
	if folder == nil do return "The folder is gone."
	return name_problem(e, folder, nil if item.is_new else explorer_item(e, item.path), value)
}

@(private = "file")
on_rename :: proc(data: rawptr, event: trees.Rename_Event) {
	e := (^Explorer)(data)
	name := event.destination_path[strings.last_index_byte(event.destination_path, '/') + 1:]
	if event.is_new {
		if folder := folder_of_row(e, event.source_path); folder != nil do create(e, folder, name, event.is_folder, true)
		return
	}
	item := explorer_item(e, strings.concatenate({event.source_path, "/"}, temp()) if event.is_folder else event.source_path)
	if item == nil || item.parent == nil do return
	target := base.resources_join_path(item.parent.resource, name, allocator = temp())
	run_rename(e, item, target)
	// The tree moves the row now, before the disk has the new name. The folder is read again afterwards, whatever happens
	item_rename(e, item, target)
}

@(private = "file")
Edit_Run :: struct {
	window:    int,
	uri:       base.Uri, // owned: the result
	folder:    base.Uri, // owned: to read again
	is_folder: bool,
	open:      bool,
}

@(private = "file")
run_edit :: proc(e: ^Explorer, steps: []File_Step, options: File_Operation_Options, uri, folder: base.Uri, is_folder, open: bool) {
	r := new(Edit_Run, heap())
	r^ = {e.w.id, base.uri_clone(uri, heap()), base.uri_clone(folder, heap()), is_folder, open}
	p := file_operations_run(e.f.operations, steps, options)
	defer base.promise_release(p)
	_ = wb.sh_then(p, r, proc(data: rawptr, _: File_Operation_Outcome, err: base.Error) {
		r := (^Edit_Run)(data)
		w := wb.application_get_window(r.window)
		if w == nil do return
		if err != nil do wb.sh_report(w, err)
		e := explorer_of(w)
		if e != nil do explorer_refresh(e, explorer_find(e, r.folder))
		if err != nil do return
		if r.open do open_resource(w, r.uri, {pinned = true})
		else if e != nil do explorer_select(e, r.uri, true)
	}, proc(data: rawptr) {
		r := (^Edit_Run)(data)
		base.uri_destroy(r.uri, heap())
		base.uri_destroy(r.folder, heap())
		free(r, heap())
	})
}

@(private = "file")
run_rename :: proc(e: ^Explorer, item: ^Explorer_Item, target: base.Uri) {
	undoable, confirm := file_operations_undoable(e.w, false)
	steps := make([dynamic]File_Step, temp())
	add_parents(&steps, item.parent.resource, target)
	append(&steps, File_Step{kind = .Move, uri = item.resource, target = target})
	run_edit(e, steps[:], {
		label = fmt.tprintf("Rename %s to %s", item.name, uri_name(target)), code = "undoredo.rename", undoable = undoable, confirm = confirm,
	}, target, item.parent.resource, item.is_directory, false)
}

// Steps that make the folders between `folder` and the target, for names such as "a/b/c.txt".
@(private = "file")
add_parents :: proc(steps: ^[dynamic]File_Step, folder, target: base.Uri) {
	missing := make([dynamic]base.Uri, temp())
	for at := base.resources_dirname(target, temp()); !same_uri(at, folder) && uri_is_inside(at, folder); at = base.resources_dirname(at, temp()) do append(&missing, at)
	#reverse for uri in missing do append(steps, File_Step{kind = .Create_Folder, uri = uri, ignore_exists = true})
}

// `name` can lead into other folders. `in_tree`: the row of the edit becomes that of the item.
@(private = "file")
create :: proc(e: ^Explorer, folder: ^Explorer_Item, name: string, is_folder, in_tree: bool) {
	target := base.resources_join_path(folder.resource, strings.trim_right(name, "/"), allocator = temp())
	undoable, confirm := file_operations_undoable(e.w, false)
	steps := make([dynamic]File_Step, temp())
	add_parents(&steps, folder.resource, target)
	append(&steps, File_Step{kind = .Create_Folder if is_folder else .Create_File, uri = target})
	folder_uri := base.uri_clone(folder.resource, temp())
	if in_tree do item_add_new(e, folder, target, is_folder)
	run_edit(e, steps[:], {
		label = fmt.tprintf("Create %s", uri_name(target)), code = "undoredo.create", undoable = undoable, confirm = confirm,
	}, target, folder_uri, is_folder, !is_folder)
}

// Enter on a name with slashes, which a row of the tree cannot take. True when this did it.
@(private)
explorer_commit_nested :: proc(e: ^Explorer) -> bool {
	c := e.tree.controller
	name := strings.clone(base.text_trim(trees.file_tree_controller_get_renaming_value(c)), temp())
	if strings.index_byte(name, '/') < 0 do return false
	path := strings.clone(trees.file_tree_controller_get_renaming_path(c), temp())
	is_new := strings.has_suffix(strings.trim_suffix(path, "/"), "\x01")
	folder := folder_of_row(e, path)
	item := explorer_item(e, path) if !is_new else nil
	if folder == nil || !is_new && item == nil do return false
	if problem := name_problem(e, folder, item, name); problem != "" {
		on_error(e, problem)
		return true
	}
	// A slash at the end makes a folder, like upstream
	is_folder := strings.has_suffix(path, "/") || strings.has_suffix(name, "/")
	trees.file_tree_controller_cancel_renaming(c)
	if is_new do create(e, folder, name, is_folder, false)
	else do run_rename(e, item, base.resources_join_path(folder.resource, strings.trim_right(name, "/"), allocator = temp()))
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// Beginning an edit

@(private)
explorer_start_rename :: proc(e: ^Explorer, item: ^Explorer_Item) {
	if e.tree == nil || item == nil || item.parent == nil do return
	trees.file_tree_focus(e.tree)
	trees.file_tree_controller_start_renaming(e.tree.controller, item.key)
}

// Asks for the name of a new file or folder in a folder of the workspace. The explorer must be on the screen.
@(private)
explorer_start_create :: proc(e: ^Explorer, folder: base.Uri, is_folder: bool) {
	Create :: struct {is_folder: bool}
	explorer_locate(e, folder, new_clone(Create{is_folder}, heap()), proc(e: ^Explorer, item: ^Explorer_Item, data: rawptr) {
		if item == nil || !item.is_directory do return
		if item.is_resolved {
			begin_create(e, item, (^Create)(data).is_folder)
			return
		}
		// The new row must not be the only one of a folder that still loads
		Later :: struct {
			window:    int,
			uri:       base.Uri, // owned
			is_folder: bool,
		}
		p := explorer_load(e, item)
		defer base.promise_release(p)
		_ = wb.sh_then(p, new_clone(Later{e.w.id, base.uri_clone(item.resource, heap()), (^Create)(data).is_folder}, heap()), proc(data: rawptr, ok: bool, _: base.Error) {
			l := (^Later)(data)
			e := explorer_in(l.window)
			if e == nil || !ok do return
			if item := explorer_find(e, l.uri); item != nil do begin_create(e, item, l.is_folder)
		}, proc(data: rawptr) {
			base.uri_destroy((^Later)(data).uri, heap())
			free(data, heap())
		})
	}, proc(data: rawptr) {free(data, heap())})
}

@(private = "file")
begin_create :: proc(e: ^Explorer, folder: ^Explorer_Item, is_folder: bool) {
	if e.tree == nil do return
	trees.file_tree_focus(e.tree)
	trees.file_tree_controller_start_creating(e.tree.controller, folder.key, is_folder)
}
