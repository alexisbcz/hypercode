// Written for Hypercode. What this package keeps for each window, and the watching of the workspace folders, which follows
// vscode/src/vs/workbench/contrib/files/browser/workspaceWatcher.ts (MIT).
package wb_files

import "base:runtime"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:platform"
import wb "hc:workbench"

FEATURE_ID :: "files"

Files :: struct {
	w:            ^wb.Workbench,
	store:        base.Disposable_Store,
	watchers:     base.Disposable_Store, // of the workspace folders
	history:      ^File_History,
	index:        ^File_Index, // nil until quick open or the idle time after the start needs it
	quick_open:   Quick_Open_State,
	operations:   ^File_Operations,
	explorer:     ^Explorer, // nil until its view shows
	open_editors: ^Open_Editors, // the same
}

@(private)
CMD :: base.KEY_MOD_CTRL_CMD
@(private)
CTRL :: base.KEY_MOD_WIN_CTRL
@(private)
SHIFT :: base.KEY_MOD_SHIFT
@(private)
ALT :: base.KEY_MOD_ALT

@(private)
key :: proc(code: base.Key_Code) -> u32 {return u32(code)}

@(private)
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
temp :: proc() -> runtime.Allocator {return context.temp_allocator}

// nil while the window opens or closes.
files_of :: proc(w: ^wb.Workbench) -> ^Files {
	return (^Files)(wb.feature_instance(w, FEATURE_ID)) if w != nil else nil
}

// The files of the window with this id, or nil when it is gone. For callbacks.
files_of_window :: proc(id: int) -> ^Files {
	return files_of(wb.application_get_window(id))
}

@(private)
files_create :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	f := new(Files, heap())
	f.w = w
	f.store.items.allocator, f.watchers.items.allocator = heap(), heap()
	f.history = file_history_create(w)
	f.operations = file_operations_create(w)
	quick_open_init(&f.quick_open, w)
	watch_folders(f)
	base.store_add(&f.store, base.subscribe(&w.workspace_info.service.on_did_change_workspace_folders, f, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		watch_folders((^Files)(data))
	}))
	base.store_add(&f.store, base.subscribe(&w.services.configuration.on_did_change_configuration, f, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		f := (^Files)(data)
		if wb.sh_affects(e, "files.watcherExclude", "files.watcherInclude") do watch_folders(f)
	}))
	base.store_add(&f.store, base.subscribe(&w.editors.on_did_change_dirty, f, proc(data: rawptr, _: struct{}) {update_dirty_badge((^Files)(data).w)}))
	register_clipboard_text(f)
	platform.context_key_service_create_key(w.services.context_keys, "filesTerminalAvailable", open_in_terminal_hook.open != nil)
	// Quick open is fast from the first time on
	base.store_add(&f.store, base.subscribe(&w.on_did_change_phase, f, proc(data: rawptr, phase: wb.Lifecycle_Phase) {
		if phase == .Restored do update_dirty_badge((^Files)(data).w)
		if phase == .Eventually do files_index((^Files)(data))
	}))
	return f
}

@(private)
files_destroy :: proc(instance: rawptr) {
	f := (^Files)(instance)
	base.store_destroy(&f.store)
	base.store_destroy(&f.watchers)
	quick_open_destroy(&f.quick_open)
	file_index_destroy(f.index)
	file_history_destroy(f.history)
	file_operations_destroy(f.operations)
	free(f, heap())
}

// The index of all files, built at the first call.
files_index :: proc(f: ^Files) -> ^File_Index {
	if f.index == nil do f.index = file_index_create(f.w)
	return f.index
}

@(private = "file")
watch_folders :: proc(f: ^Files) {
	base.store_clear(&f.watchers)
	files := f.w.services.files
	for folder in f.w.workspace.folders {
		if !platform.file_service_has_provider(files, folder.uri) do continue
		excludes := make([dynamic]string, temp())
		value := platform.configuration_service_get_value(f.w.services.configuration, "files.watcherExclude", {resource = folder.uri})
		if object, ok := value.(^base.Js_Object); ok && object != nil {
			cursor: base.Js_Map_Cursor
			for key, enabled in base.js_map_next(&object.props, &cursor) do if enabled.(bool) or_else false do append(&excludes, key)
		}
		base.store_add(&f.watchers, platform.file_service_watch(files, folder.uri, {recursive = true, excludes = excludes[:]}))
		// Folders elsewhere that the user wants to be watched as well
		more := platform.configuration_service_get_value(f.w.services.configuration, "files.watcherInclude", {resource = folder.uri})
		if list, ok := more.(^base.Js_Array); ok && list != nil do for item in list.items {
			path := strings.trim_space(item.(string) or_else "")
			if path == "" do continue
			uri := base.uri_file(path, temp()) if base.path_is_absolute(path) else base.resources_join_path(folder.uri, path, allocator = temp())
			if base.resources_is_equal_or_parent(uri, folder.uri) do continue
			base.store_add(&f.watchers, platform.file_service_watch(files, uri, {recursive = true, excludes = excludes[:]}))
		}
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Small helpers of this package

@(private)
u16s :: proc(s: string, allocator := context.temp_allocator) -> string16 {return base.string_to_utf16(s, allocator)}

@(private)
uri_name :: proc(uri: base.Uri) -> string {return base.resources_basename_or_authority(uri)}

@(private)
same_uri :: proc(a, b: base.Uri) -> bool {
	return base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, a, b)
}

// Whether `uri` is `parent` or in it.
@(private)
uri_is_inside :: proc(uri, parent: base.Uri) -> bool {
	return base.ext_uri_is_equal_or_parent(base.EXT_URI_BIASED_IGNORE_PATH_CASE, uri, parent)
}

// The innermost workspace folder that has the resource, or nil.
@(private)
folder_of :: proc(w: ^wb.Workbench, uri: base.Uri) -> ^platform.Workspace_Folder {
	best: ^platform.Workspace_Folder
	for folder in w.workspace.folders {
		if uri_is_inside(uri, folder.uri) && (best == nil || len(folder.uri.path) > len(best.uri.path)) do best = folder
	}
	return best
}

// The paths of files under `from` after it has become `to`. In the allocator.
@(private)
uri_moved :: proc(uri, from, to: base.Uri, allocator := context.allocator) -> base.Uri {
	from_path := strings.trim_suffix(from.path, "/")
	rest := strings.trim_prefix(uri.path[min(len(from_path), len(uri.path)):], "/")
	if rest == "" do return base.uri_clone(to, allocator)
	return base.resources_join_path(to, rest, allocator = allocator)
}

@(private)
class_toggle :: proc(el: ^dom.Element, name: string, on: bool) {
	_ = dom.toggle_class(el, name, on)
}
