// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug (MIT).
// Debugging: launch configurations, debug adapters, sessions, breakpoints, the views of the "Run and Debug" side bar, the debug console,
// the widgets in the editor, and the disassembly and memory views. register_debug is the entry point; `set_hooks` connects the terminal and
// the tasks. This file has the helpers that all others use.
package wb_debug

import "base:runtime"
import "core:mem"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
CMD :: base.KEY_MOD_CTRL_CMD
@(private)
SHIFT :: base.KEY_MOD_SHIFT

@(private)
Value_Promise :: ^base.Promise(base.Js_Value)

@(private)
Run :: proc(data: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise

@(private)
Extra :: struct {
	mnemonic: string,
	keys:     platform.Keybindings,
	key_when: ^platform.Context_Key_Expression,
	when_:    ^platform.Context_Key_Expression, // precondition
	toggled:  ^platform.Context_Key_Expression,
	icon:     string,
	menus:    []platform.Action2_Menu,
	hidden:   bool, // not in the palette
	weight:   int,
	data:     rawptr,
	trust:    bool,
}

@(private)
command :: proc(id, title, category: string, run: Run, x := Extra{}) {
	rules := [?]platform.Keybinding_Rule{{keys = x.keys, when_ = x.key_when, weight = x.weight if x.weight != 0 else int(platform.Keybinding_Weight.Workbench_Contrib)}}
	bound := x.keys.primary != 0 || x.keys.mac != nil
	wb.register_command({
		id = id, title = title, mnemonic_title = x.mnemonic, category = category, icon = {id = x.icon}, precondition = x.when_, toggled = x.toggled,
		palette = !x.hidden, menus = x.menus, keybindings = rules[:] if bound else nil, data = x.data, run = run, requires_trust = x.trust,
	})
}

@(private)
code :: proc(c: base.Key_Code) -> u32 {return u32(c)}

@(private)
heap :: proc() -> runtime.Allocator {return wb.sh_heap()}

@(private)
temp :: proc() -> runtime.Allocator {return context.temp_allocator}

@(private)
uri_key :: proc(uri: base.Uri) -> string {return base.uri_to_string(uri, allocator = context.temp_allocator)}

// The path of a file as the user knows it: relative to the folder of the window.
@(private)
relative_label :: proc(w: ^wb.Workbench, uri: base.Uri) -> string {
	return platform.label_service_get_uri_label(w.services.labels, uri, {relative = true}, context.temp_allocator)
}

@(private)
base_name :: proc(uri: base.Uri) -> string {
	at := strings.last_index_byte(uri.path, '/')
	return uri.path[at + 1:] if at + 1 < len(uri.path) else uri.path
}

@(private)
copy_text :: proc(w: ^wb.Workbench, text: string) {
	platform.clipboard_service_write_text(w.services.clipboard, base.string_to_utf16(text, context.temp_allocator))
}

@(private)
Reveal :: struct {
	preserve_focus: bool,
	pinned:         bool,
	to_side:        bool,
}

@(private)
to_selection :: proc(r: ec.Range) -> platform.Text_Editor_Selection {
	return {start_line_number = r.start_line_number, start_column = r.start_column, end_line_number = r.end_line_number, end_column = r.end_column}
}

// Opens a place. Failures are reported by the editor area.
@(private)
open_at :: proc(w: ^wb.Workbench, uri: base.Uri, range: Maybe(ec.Range), how := Reveal{}) {
	if w.editors.open == nil do return
	untyped := platform.Untyped_Editor_Input{resource = uri}
	untyped.options.preserve_focus = how.preserve_focus
	untyped.options.pinned = how.pinned
	untyped.options.selection_source = platform.TEXT_EDITOR_SELECTION_SOURCE_JUMP
	if r, ok := range.?; ok do untyped.options.selection = to_selection(r)
	p := w.editors.open(w.editors.data, untyped, .Side_Group if how.to_side else .Active_Group)
	defer base.promise_release(p)
	_ = base.promise_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		if w := wb.application_get_window(int(uintptr(data))); w != nil && err != nil do wb.sh_report(w, err)
	})
}

// The text of the active editor, nil without one.
@(private)
active_model :: proc(w: ^wb.Workbench) -> ^ec.Text_Model {
	if w.editors.active_code_editor == nil do return nil
	e := w.editors.active_code_editor(w.editors.data)
	return code_editor_model(e)
}

@(private)
contains_ignoring_case :: proc(text, lower_needle: string) -> bool {
	return strings.contains(strings.to_lower(text, context.temp_allocator), lower_needle)
}

// ---- Menus made on the spot

@(private)
Menu_Entry :: struct {
	id:       string,
	label:    string, // "" = a line between groups
	checked:  Maybe(bool),
	disabled: bool,
	tooltip:  string,
}

@(private = "file")
Menu_Run :: struct {
	w:       ^wb.Workbench,
	anchor:  base_ui.Context_Menu_Anchor,
	actions: [dynamic]^base.Action, // owned
	texts:   [dynamic]string, // owned
	data:    rawptr,
	call:    proc(data: rawptr, id: string),
	done:    proc(data: rawptr),
}

// Shows a menu. `call` runs for the chosen entry; `done` once afterwards in any case, to free `data`.
@(private)
menu_show :: proc(w: ^wb.Workbench, entries: []Menu_Entry, anchor: base_ui.Context_Menu_Anchor, data: rawptr, call: proc(data: rawptr, id: string), done: proc(data: rawptr) = nil) {
	context.allocator = heap()
	m := new(Menu_Run)
	m.w, m.anchor, m.data, m.call, m.done = w, anchor, data, call, done
	m.actions.allocator, m.texts.allocator = heap(), heap()
	for e in entries {
		if e.label == "" {
			append(&m.actions, base.separator_create())
			continue
		}
		id, label, tooltip := strings.clone(e.id), strings.clone(e.label), strings.clone(e.tooltip)
		append(&m.texts, id, label, tooltip)
		append(&m.actions, base.to_action({id = id, label = label, tooltip = tooltip, checked = e.checked, enabled = !e.disabled, data = m, callback = proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			m := cast(^Menu_Run)data
			m.call(m.data, action.id)
			return nil
		}}))
	}
	platform_ui.context_menu_service_show(w.ui.context_menus, {delegate = {
		data = m,
		get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (cast(^Menu_Run)data).anchor},
		get_actions = proc(data: rawptr) -> []^base.Action {return (cast(^Menu_Run)data).actions[:]},
		on_hide = proc(data: rawptr, _: bool) {
			// The chosen action still runs after the menu has gone
			base.set_timeout(0, data, proc(data: rawptr) {
				m := cast(^Menu_Run)data
				context.allocator = heap()
				if m.done != nil do m.done(m.data)
				for a in m.actions do base.action_destroy(a)
				for text in m.texts do delete(text)
				delete(m.actions)
				delete(m.texts)
				free(m)
			})
		},
	}})
}

// nil without an editor or without text in it.
@(private)
code_editor_model :: proc(e: ^eb.Code_Editor) -> ^ec.Text_Model {return eb.code_editor_get_model(e) if e != nil else nil}

// ---- JSON

@(private)
contains_string :: proc(list: []string, s: string) -> bool {
	for item in list do if item == s do return true
	return false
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
text16 :: proc(s: string, allocator := context.temp_allocator) -> string16 {return base.string_to_utf16(s, allocator)}

@(private)
folder_of_path :: proc(w: ^wb.Workbench, path: string) -> ^platform.Workspace_Folder {
	if path == "" do return nil
	uri := base.uri_file(path, context.temp_allocator)
	return platform.workspace_get_folder(w.workspace, uri)
}

// ---- Pickers

@(private)
Pick_Item :: platform_ui.Quick_Pick_Item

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

// 0 for what is not a number.
@(private)
int_of :: proc(s: string) -> int {return strconv.parse_int(s, 10) or_else 0}
