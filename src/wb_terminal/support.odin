// Written for Hypercode.
// Small helpers for the files of this package.
package wb_terminal

import "core:mem"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:platform_ui"
import "hc:pty"
import wb "hc:workbench"

@(private)
list_clone :: proc(list: []string) -> []string {
	h := wb.sh_heap()
	out := make([]string, len(list), h)
	for s, i in list do out[i] = strings.clone(s, h)
	return out
}

@(private)
list_free :: proc(list: []string) {
	h := wb.sh_heap()
	for s in list do delete(s, h)
	delete(list, h)
}

@(private)
env_clone :: proc(list: []pty.Env_Var) -> []pty.Env_Var {
	h := wb.sh_heap()
	out := make([]pty.Env_Var, len(list), h)
	for v, i in list {
		out[i].name = strings.clone(v.name, h)
		if text, ok := v.value.?; ok do out[i].value = strings.clone(text, h)
	}
	return out
}

@(private)
env_free :: proc(list: []pty.Env_Var) {
	h := wb.sh_heap()
	for v in list {
		delete(v.name, h)
		if text, ok := v.value.?; ok do delete(text, h)
	}
	delete(list, h)
}

@(private)
contains_string :: proc(list: []string, s: string) -> bool {
	for item in list do if item == s do return true
	return false
}

// The last occurrence wins, as in a shell.
@(private)
env_lookup :: proc(list: []string, name: string) -> (value: string, ok: bool) {
	#reverse for entry in list {
		if len(entry) > len(name) && entry[len(name)] == '=' && (entry[:len(name)] == name || base.IS_WINDOWS && strings.equal_fold(entry[:len(name)], name)) do return entry[len(name) + 1:], true
	}
	return
}

// "" for everything that is not a string.
@(private)
js_text :: proc(o: ^base.Js_Object, key: string) -> string {
	if o == nil do return ""
	return base.js_object_get(o, key).(string) or_else ""
}

@(private)
js_object :: proc(o: ^base.Js_Object, key: string) -> ^base.Js_Object {
	if o == nil do return nil
	return base.js_object_get(o, key).(^base.Js_Object) or_else nil
}

@(private)
js_items :: proc(o: ^base.Js_Object, key: string) -> []base.Js_Value {
	if o == nil do return nil
	if a, ok := base.js_object_get(o, key).(^base.Js_Array); ok do return a.items[:]
	return nil
}

@(private)
js_flag :: proc(o: ^base.Js_Object, key: string, default := false) -> bool {
	if o == nil do return default
	return base.js_object_get(o, key).(bool) or_else default
}

@(private)
js_int :: proc(o: ^base.Js_Object, key: string, default := 0) -> int {
	if o == nil do return default
	if n, ok := base.js_object_get(o, key).(f64); ok do return int(n)
	return default
}

// The strings of an array, borrowed.
@(private)
js_strings :: proc(v: base.Js_Value, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, allocator)
	if a, ok := v.(^base.Js_Array); ok {
		for item in a.items do if s, is_text := item.(string); is_text do append(&out, s)
	}
	return out[:]
}

@(private)
js_put_text :: proc(o: ^base.Js_Object, key, value: string, allocator: mem.Allocator) {
	base.js_object_set(o, key, base.js_string(value, allocator))
}

@(private)
text16 :: proc(s: string, allocator := context.temp_allocator) -> string16 {return base.string_to_utf16(s, allocator)}

@(private)
done :: proc() -> ^base.Promise(base.Js_Value) {return nil}

// Every folder of the window as a path, borrowed uris, in the given allocator.
@(private)
folder_paths :: proc(w: ^wb.Workbench, allocator := context.temp_allocator) -> []string {
	out := make([]string, len(w.workspace.folders), allocator)
	for f, i in w.workspace.folders do out[i] = base.uri_fs_path(f.uri, allocator)
	return out
}

@(private)
folder_of_path :: proc(w: ^wb.Workbench, path: string) -> ^platform.Workspace_Folder {
	if path == "" do return nil
	uri := base.uri_file(path, context.temp_allocator)
	return platform.workspace_get_folder(w.workspace, uri)
}

// The items of one list of a picker, all in one arena. pick_show takes it over.
@(private)
Pick_List :: struct {
	arena: mem.Dynamic_Arena,
	items: [dynamic]^platform_ui.Quick_Pick_Item,
}

@(private)
pick_list_create :: proc() -> ^Pick_List {
	h := wb.sh_heap()
	l := wb.sh_new(Pick_List)
	mem.dynamic_arena_init(&l.arena, h, h)
	l.items.allocator = mem.dynamic_arena_allocator(&l.arena)
	return l
}

@(private)
pick_list_destroy :: proc(l: ^Pick_List) {
	mem.dynamic_arena_destroy(&l.arena)
	free(l, wb.sh_heap())
}

@(private)
pick_list_add :: proc(l: ^Pick_List, id, label: string, description := "", detail := "") -> ^platform_ui.Quick_Pick_Item {
	h := l.items.allocator
	item := new(platform_ui.Quick_Pick_Item, h)
	item.id = strings.clone(id, h)
	item.label = base.string_to_utf16(label, h)
	item.description = base.string_to_utf16(description, h)
	item.detail = base.string_to_utf16(detail, h)
	append(&l.items, item)
	return item
}

@(private)
pick_list_separator :: proc(l: ^Pick_List, label: string) {
	item := pick_list_add(l, "", label)
	item.type = .Separator
}

// The lists that a picker shows now, by their first item slot. The promise of the items ends them.
@(private = "file")
shown_lists: map[rawptr]^Pick_List

// Shows the list and calls back with the picked item, or nil. `drop` always runs last. Takes over the list.
@(private)
pick_show :: proc(
	w: ^wb.Workbench,
	l: ^Pick_List,
	options: platform_ui.Quick_Pick_Options,
	data: rawptr,
	call: proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item),
	drop: proc(data: rawptr) = nil,
) {
	Pick :: struct {
		window: int,
		data:   rawptr,
		call:   proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item),
		drop:   proc(data: rawptr),
	}
	if len(l.items) == 0 {
		pick_list_destroy(l)
		if drop != nil do drop(data)
		return
	}
	p := wb.sh_new(Pick)
	p^ = {w.id, data, call, drop}
	if shown_lists.allocator.procedure == nil do shown_lists.allocator = wb.sh_heap()
	shown_lists[raw_data(l.items)] = l
	picks := base.promise_resolved(l.items[:], proc(items: []^platform_ui.Quick_Pick_Item) {
		list := shown_lists[raw_data(items)]
		delete_key(&shown_lists, raw_data(items))
		pick_list_destroy(list)
	})
	defer base.promise_release(picks)
	result := platform_ui.quick_input_service_pick(w.ui.quick_input, picks, options)
	defer base.promise_release(result)
	_ = wb.sh_then(result, p, proc(data: rawptr, value: platform_ui.Quick_Pick_Result, err: base.Error) {
		pick := (^Pick)(data)
		window := wb.application_get_window(pick.window)
		if window == nil do return
		item := value.items[0] if err == nil && value.accepted && len(value.items) > 0 else nil
		pick.call(pick.data, window, item)
	}, proc(data: rawptr) {
		pick := (^Pick)(data)
		if pick.drop != nil do pick.drop(pick.data)
		free(pick, wb.sh_heap())
	})
}

// Asks for a line of text. `call` gets nil when the user cancelled.
@(private)
input_show :: proc(w: ^wb.Workbench, options: platform_ui.Quick_Input_Options, id: int, call: proc(w: ^wb.Workbench, id: int, value: Maybe(string))) {
	Input :: struct {
		window, id: int,
		call:       proc(w: ^wb.Workbench, id: int, value: Maybe(string)),
	}
	i := wb.sh_new(Input)
	i^ = {w.id, id, call}
	result := platform_ui.quick_input_service_input(w.ui.quick_input, options)
	defer base.promise_release(result)
	_ = wb.sh_then(result, i, proc(data: rawptr, value: Maybe(string), err: base.Error) {
		input := (^Input)(data)
		if window := wb.application_get_window(input.window); window != nil do input.call(window, input.id, value if err == nil else nil)
	}, proc(data: rawptr) {free(data, wb.sh_heap())})
}

// -1 when the text is no number.
@(private)
parse_id :: proc(text: string) -> int {return strconv.parse_int(text, 10) or_else -1}
