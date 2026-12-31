// Language features of the workbench: the language servers with their status, the problems and outline views, going to symbols, the choice of
// formatters, code actions on save, and the Markdown preview. register_language is the only entry point.
package wb_language

import "base:runtime"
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

// Lowercase ASCII and unaccented text is enough to find things by name.
@(private)
index_ignoring_case :: proc(text, lower_needle: string) -> int {
	if lower_needle == "" do return -1
	lower := strings.to_lower(text, context.temp_allocator)
	if len(lower) != len(text) do return -1 // the offsets would be wrong
	return strings.index(lower, lower_needle)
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

@(private)
set_key :: proc(keys: ^platform.Context_Key_Service, key: string, value: base.Js_Value) {
	platform.context_key_set({service = keys, key = key}, value)
}
