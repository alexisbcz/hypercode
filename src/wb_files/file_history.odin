// Written for Hypercode; behaviour follows getHistory of vscode/src/vs/workbench/services/history/browser/historyService.ts (MIT)
// The resources that were open in the editors of a window, the last one first. It belongs to the workspace.
package wb_files

import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
MAX_ENTRIES :: 200
@(private = "file")
STORAGE_KEY :: "files.recentlyOpened"

File_History :: struct {
	w:     ^wb.Workbench,
	store: base.Disposable_Store,
	list:  [dynamic]base.Uri, // owned
	timer: base.Timer,
}

@(private)
file_history_create :: proc(w: ^wb.Workbench) -> ^File_History {
	h := new(File_History, heap())
	h.w = w
	h.list.allocator, h.store.items.allocator = heap(), heap()
	saved := platform.storage_service_get_object(w.services.storage, STORAGE_KEY, .Workspace, temp())
	if array, ok := saved.(^base.Js_Array); ok && array != nil do for item in array.items {
		text := item.(string) or_else ""
		if text == "" || len(h.list) >= MAX_ENTRIES do continue
		if uri, valid := base.uri_parse(text, allocator = heap()); valid do append(&h.list, uri)
	}
	base.store_add(&h.store, base.subscribe(&w.editors.on_did_active_editor_change, h, proc(data: rawptr, _: struct{}) {
		h := (^File_History)(data)
		input := h.w.editors.active_input(h.w.editors.data)
		if input == nil do return
		if uri, ok := input.resource.?; ok do file_history_add(h, uri)
	}))
	base.store_add(&h.store, base.subscribe(&w.services.files.on_did_run_operation, h, proc(data: rawptr, e: platform.File_Operation_Event) {
		h := (^File_History)(data)
		#partial switch e.operation {
		case .Delete: file_history_remove(h, e.resource)
		case .Move: if e.target != nil do history_move(h, e.resource, e.target.resource)
		}
	}))
	base.store_add(&h.store, base.subscribe(&w.services.files.on_did_files_change, h, proc(data: rawptr, e: ^platform.File_Changes_Event) {
		h := (^File_History)(data)
		if len(e.deleted) == 0 do return
		#reverse for uri in h.list do if platform.file_changes_event_contains(e, uri, {.Deleted}) && !platform.file_changes_event_contains(e, uri, {.Added}) {
			file_history_remove(h, uri)
		}
	}))
	return h
}

@(private)
file_history_destroy :: proc(h: ^File_History) {
	base.store_destroy(&h.store)
	if h.timer != 0 do save(h)
	wb.sh_clear_timer(&h.timer)
	for uri in h.list do base.uri_destroy(uri, heap())
	delete(h.list)
	free(h, heap())
}

@(private = "file")
save_later :: proc(h: ^File_History) {
	if h.timer != 0 do return
	h.timer = base.set_timeout(1000, h, proc(data: rawptr) {
		h := (^File_History)(data)
		h.timer = 0
		save(h)
	})
}

@(private = "file")
save :: proc(h: ^File_History) {
	array := base.js_array_create(temp())
	// Untitled documents have other names in the next session
	for uri in h.list do if uri.scheme != base.SCHEMAS_UNTITLED do append(&array.items, base.uri_to_string(uri, allocator = temp()))
	platform.storage_service_store(h.w.services.storage, STORAGE_KEY, array, .Workspace, .Machine)
}

// Puts the resource first.
file_history_add :: proc(h: ^File_History, uri: base.Uri) {
	if len(h.list) > 0 && same_uri(h.list[0], uri) do return
	own := base.uri_clone(uri, heap())
	for other, i in h.list do if same_uri(other, own) {
		base.uri_destroy(other, heap())
		ordered_remove(&h.list, i)
		break
	}
	inject_at(&h.list, 0, own)
	if len(h.list) > MAX_ENTRIES do base.uri_destroy(pop(&h.list), heap())
	save_later(h)
}

// Forgets the resource and everything in it.
file_history_remove :: proc(h: ^File_History, uri: base.Uri) {
	gone := base.uri_clone(uri, temp()) // may be one of ours
	#reverse for other, i in h.list do if uri_is_inside(other, gone) {
		base.uri_destroy(other, heap())
		ordered_remove(&h.list, i)
		save_later(h)
	}
}

file_history_clear :: proc(h: ^File_History) {
	for uri in h.list do base.uri_destroy(uri, heap())
	clear(&h.list)
	save_later(h)
}

@(private = "file")
history_move :: proc(h: ^File_History, from, to: base.Uri) {
	for &uri in h.list do if uri_is_inside(uri, from) {
		next := uri_moved(uri, from, to, heap())
		base.uri_destroy(uri, heap())
		uri = next
		save_later(h)
	}
}

// The resources that quick open offers: no closed untitled documents, and nothing that the settings hide. Borrowed.
file_history_visible :: proc(h: ^File_History, allocator := context.allocator) -> []base.Uri {
	w := h.w
	out := make([dynamic]base.Uri, allocator)
	rules := make([]^Exclude_Rules, len(w.workspace.folders), temp())
	defer for r in rules do exclude_rules_release(r)
	open := w.editors.all_inputs(w.editors.data, temp())
	next: for uri in h.list {
		is_open := false
		for input in open do if other, ok := input.resource.?; ok && same_uri(other, uri) do is_open = true
		if uri.scheme == base.SCHEMAS_UNTITLED && !is_open do continue
		if folder := folder_of(w, uri); folder != nil && !is_open {
			index := 0
			for f, i in w.workspace.folders do if f == folder do index = i
			if rules[index] == nil do rules[index] = exclude_rules_for_folder(w, folder.uri, "files.exclude", "search.exclude")
			path := strings.trim_prefix(uri.path[min(len(folder.uri.path), len(uri.path)):], "/")
			excluded := false
			for i in 1 ..= len(path) {
				if i < len(path) && path[i] != '/' do continue
				part := path[:i]
				excluded, _ = exclude_rules_evaluate(rules[index], {path = part, name = part[strings.last_index_byte(part, '/') + 1:], is_directory = i < len(path), is_parent_excluded = excluded})
			}
			if excluded do continue next
		}
		append(&out, uri)
	}
	return out[:]
}
