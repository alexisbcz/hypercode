// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/scm (MIT)
// Small helpers of the views: menus made on the spot, and what files are called.
package wb_scm

import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import pui "hc:platform_ui"
import wb "hc:workbench"

// An entry of a menu that depends on what was clicked. A label of "" is a separator.
@(private)
Menu_Entry :: struct {
	label:    string,
	id:       int, // given to `run`
	disabled: bool,
	checked:  Maybe(bool),
	key:      string, // the id of a command whose keybinding shows
}

@(private = "file")
Entry_Menu :: struct {
	actions: []^base.Action,
	anchor:  base_ui.Context_Menu_Anchor,
	data:    rawptr,
	run:     proc(data: rawptr, id: int),
	drop:    proc(data: rawptr),
}

// `run` may destroy whatever it likes. `drop` runs once the menu has gone, after `run`; optional.
@(private)
menu_show :: proc(w: ^wb.Workbench, anchor: base_ui.Context_Menu_Anchor, entries: []Menu_Entry, data: rawptr, run: proc(data: rawptr, id: int), drop: proc(data: rawptr) = nil) {
	h := wb.sh_heap()
	m := wb.sh_new(Entry_Menu)
	m.anchor, m.data, m.run, m.drop = anchor, data, run, drop
	if el, ok := anchor.(^dom.Element); ok do dom.node_retain(el)
	m.actions = make([]^base.Action, len(entries), h)
	Item :: struct {
		menu: ^Entry_Menu,
		id:   int,
	}
	for e, i in entries {
		if e.label == "" {
			m.actions[i] = base.separator_create()
			continue
		}
		item := wb.sh_new(Item)
		item^ = {m, e.id}
		m.actions[i] = base.to_action({id = e.key if e.key != "" else e.label, label = e.label, enabled = !e.disabled, checked = e.checked, data = item, callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			item := cast(^Item)data
			item.menu.run(item.menu.data, item.id)
			return nil
		}})
	}
	pui.context_menu_service_show(w.ui.context_menus, {delegate = {
		data        = m,
		get_anchor  = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (cast(^Entry_Menu)data).anchor},
		get_actions = proc(data: rawptr) -> []^base.Action {return (cast(^Entry_Menu)data).actions},
		on_hide     = proc(data: rawptr, _: bool) {
			// The action runs after the menu has gone
			base.set_timeout(0, data, proc(data: rawptr) {base.set_timeout(0, data, proc(data: rawptr) {
				m := cast(^Entry_Menu)data
				if m.drop != nil do m.drop(m.data)
				for a in m.actions {
					if a.kind != .Separator do free(a.data, wb.sh_heap())
					base.action_destroy(a)
				}
				delete(m.actions, wb.sh_heap())
				if el, ok := m.anchor.(^dom.Element); ok do dom.node_release(el)
				free(m, wb.sh_heap())
			})})
		},
	}})
}

@(private)
context_provider :: proc(w: ^wb.Workbench) -> base_ui.Context_View_Provider {return pui.context_view_provider(w.services)}

// Opens a file of the disk in the active group.
@(private)
open_file :: proc(w: ^wb.Workbench, path: string, options := platform.Text_Editor_Options{}, target := wb.Open_Editor_Target.Active_Group) {
	input := wb.file_input_create(w, base.uri_file(path, context.temp_allocator))
	defer wb.editor_input_release(input)
	p := w.editors.open_input(w.editors.data, input, options, target)
	base.promise_release(p)
}

@(private)
copy_text :: proc(w: ^wb.Workbench, text: string) {
	platform.clipboard_service_write_text(w.services.clipboard, base.string_to_utf16(text, context.temp_allocator))
}

// "src/a.odin" -> "a.odin", "src"
@(private)
split_path :: proc(path: string) -> (name, folder: string) {
	p := strings.trim_suffix(path, "/")
	at := strings.last_index_byte(p, '/')
	return p[at + 1:], p[:max(at, 0)]
}

@(private)
css_color :: proc(id: string) -> string {
	dashed, _ := strings.replace_all(id, ".", "-", context.temp_allocator)
	return strings.concatenate({"var(--vscode-", dashed, ")"}, context.temp_allocator)
}

@(private)
dom_class :: proc(el: ^dom.Element) -> string {return dom.get_attribute(el, "class")}
