// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/browser/views/openEditorsView.ts and
// contrib/files/common/dirtyFilesIndicator.ts (MIT)
// The view with the editors of all groups.
package wb_files

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import pui "hc:platform_ui"
import wb "hc:workbench"

OPEN_EDITORS_VIEW_ID :: "workbench.explorer.openEditorsView"

@(private = "file")
ROW_HEIGHT :: 22

@(private = "file")
Editor_Row :: struct {
	view:    ^Open_Editors,
	group:   int, // id
	input:   ^wb.Editor_Input, // nil = the group itself. Only compared: the editor can be gone
	element: ^dom.Element,
	action:  ^dom.Element,
	icon:    File_Icon,
	store:   base.Disposable_Store,
}

Open_Editors :: struct {
	f:            ^Files,
	w:            ^wb.Workbench,
	view:         ^wb.View,
	list:         ^dom.Element,
	rows:         [dynamic]^Editor_Row,
	focused:      int, // index of a row, -1 = none
	signature:    string, // owned: everything that the rows show
	was_shown:    ^wb.Editor_Input, // the last active one, only compared
	timer:        base.Timer,
	keys:         struct {focus, group, dirty, readonly, can_revert: platform.Context_Key},
	store:        base.Disposable_Store,
}

@(private)
open_editors_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	f := files_of(w)
	o := new(Open_Editors, heap())
	o.f, o.w, o.view, o.focused = f, w, view, -1
	f.open_editors = o
	o.rows.allocator, o.store.items.allocator = heap(), heap()
	k := view.context_keys
	o.keys = {
		focus      = platform.context_key_service_create_key(k, "openEditorsFocus", false),
		group      = platform.context_key_service_create_key(k, "groupFocusedInOpenEditors", false),
		dirty      = platform.context_key_service_create_key(k, "dirtyEditorFocusedInOpenEditors", false),
		readonly   = platform.context_key_service_create_key(k, "readonlyEditorFocusedInOpenEditors", false),
		can_revert = platform.context_key_service_create_key(k, "revertableEditorFocusedInOpenEditors", false),
	}
	o.list = wb.sh_append(view.body, "open-editors")
	dom.set_attribute(o.list, "tabindex", "0")
	dom.set_attribute(o.list, "role", "tree")
	dom.set_attribute(o.list, "aria-label", "Open Editors")

	s := &o.store
	wb.sh_listen(s, o.list, .Focus, o, proc(data: rawptr, _: ^dom.Event) {
		o := (^Open_Editors)(data)
		platform.context_key_set(o.keys.focus, true)
		if o.focused < 0 do set_focused(o, active_row(o))
		else do mark_focused(o)
	})
	wb.sh_listen(s, o.list, .Blur, o, proc(data: rawptr, _: ^dom.Event) {platform.context_key_set((^Open_Editors)(data).keys.focus, false)})
	wb.sh_listen(s, o.list, .Key_Down, o, on_key)
	wb.sh_listen(s, o.list, .Drag_Over, o, on_drag_over)
	wb.sh_listen(s, o.list, .Drag_Leave, o, proc(data: rawptr, event: ^dom.Event) {
		o := (^Open_Editors)(data)
		if event.related_target == nil || !dom.contains(o.list, event.related_target) do clear_drop_marks(o)
	})
	wb.sh_listen(s, o.list, .Drop, o, on_drop)

	changed :: proc(data: rawptr, _: struct{}) {open_editors_refresh_later((^Open_Editors)(data))}
	base.store_add(s, base.subscribe(&w.editors.on_did_active_editor_change, o, changed))
	base.store_add(s, base.subscribe(&w.editors.on_did_visible_editors_change, o, changed))
	base.store_add(s, base.subscribe(&w.editors.on_did_change_dirty, o, changed))
	base.store_add(s, base.subscribe(&w.editors.on_did_close_editor, o, proc(data: rawptr, _: ^wb.Editor_Input) {open_editors_refresh_later((^Open_Editors)(data))}))
	base.store_add(s, base.subscribe(&w.services.files.on_did_run_operation, o, proc(data: rawptr, _: platform.File_Operation_Event) {open_editors_refresh_later((^Open_Editors)(data))}))
	base.store_add(s, base.subscribe(&w.services.configuration.on_did_change_configuration, o, proc(data: rawptr, event: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(event, "explorer.openEditors", "explorer.decorations") do open_editors_refresh_later((^Open_Editors)(data))
	}))
	base.store_add(s, base.subscribe(&wb.application().themes.on_did_change_icons, o, proc(data: rawptr, _: struct{}) {
		o := (^Open_Editors)(data)
		wb.sh_assign(&o.signature, "")
		open_editors_refresh_later(o)
	}))
	if d := listen_decorations(w, o, changed); d != {} do base.store_add(s, d)
	// Tabs that move or get pinned do not tell. All of that ends with a key or the mouse
	for type in ([]dom.Event_Type{.Pointer_Up, .Key_Up, .Dblclick, .Drag_End, .Drop}) {
		wb.sh_listen(s, w.doc.root, type, o, proc(data: rawptr, _: ^dom.Event) {
			if o := (^Open_Editors)(data); o.view.visible do open_editors_refresh_later(o)
		}, true)
	}
	refresh(o)
	return {
		data = o,
		focus = proc(data: rawptr) {dom.focus((^Open_Editors)(data).list)},
		set_visible = proc(data: rawptr, visible: bool) {if visible do open_editors_refresh_later((^Open_Editors)(data))},
		destroy = open_editors_destroy,
	}
}

@(private = "file")
open_editors_destroy :: proc(data: rawptr) {
	o := (^Open_Editors)(data)
	o.f.open_editors = nil
	wb.sh_clear_timer(&o.timer)
	base.store_destroy(&o.store)
	clear_rows(o)
	delete(o.rows)
	delete(o.signature, heap())
	free(o, heap())
}

@(private)
open_editors_refresh_later :: proc(o: ^Open_Editors) {
	if o == nil || o.timer != 0 do return
	o.timer = base.set_timeout(20, o, proc(data: rawptr) {
		o := (^Open_Editors)(data)
		o.timer = 0
		if o.view.visible do refresh(o)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The rows

@(private = "file")
group_of :: proc(o: ^Open_Editors, id: int) -> ^wb.Editor_Group {
	s := wb.editors_of(o.w)
	if s == nil do return nil
	for g in s.groups do if g.id == id do return g
	return nil
}

// The editor of a row, nil when it was closed.
@(private = "file")
editor_of :: proc(row: ^Editor_Row) -> ^wb.Open_Editor {
	g := group_of(row.view, row.group)
	if g == nil || row.input == nil do return nil
	for e in g.list do if e.input == row.input do return e
	return nil
}

@(private = "file")
clear_rows :: proc(o: ^Open_Editors) {
	for row in o.rows {
		base.store_destroy(&row.store)
		wb.sh_free_later(row) // one of its events may run
	}
	dom.clear_children(o.list)
	clear(&o.rows)
}

@(private = "file")
Entry :: struct {
	group:                               ^wb.Editor_Group,
	editor:                              ^wb.Open_Editor, // nil = the group
	name, description, title, badge, color: string,
	dirty, preview, sticky, active:      bool,
}

@(private = "file")
collect :: proc(o: ^Open_Editors) -> []Entry {
	s := wb.editors_of(o.w)
	out := make([dynamic]Entry, temp())
	if s == nil do return nil
	groups := wb.area_groups_in_order(s)
	order := wb.sh_string(o.w, "explorer.openEditors.sortOrder", "editorOrder")
	colors, badges := wb.sh_bool(o.w, "explorer.decorations.colors", true), wb.sh_bool(o.w, "explorer.decorations.badges", true)
	for g, i in groups {
		if len(groups) > 1 do append(&out, Entry{group = g, name = fmt.tprintf("Group %d", i + 1)})
		start := len(out)
		for e in g.list {
			input := e.input
			n := Entry{group = g, editor = e, name = input.get_name(input, temp())}
			if input.get_description != nil do n.description = input.get_description(input, .Medium, temp())
			n.title = input.get_title(input, .Long, temp()) if input.get_title != nil else n.name
			n.dirty = wb.editor_input_is_dirty(input) && !(input.is_saving != nil && input.is_saving(input))
			n.preview, n.sticky, n.active = !wb.group_is_pinned(g, e), wb.group_is_sticky(g, e), s.active == g && g.active == e
			if uri, ok := input.resource.?; ok do if d, found := file_decoration_of(o.w, uri, false); found {
				if badges do n.badge = d.badge
				if colors do n.color = d.color_id
			}
			append(&out, n)
		}
		switch order {
		case "alphabetical":
			slice.stable_sort_by(out[start:], proc(a, b: Entry) -> bool {return compare_file_names(a.name, b.name, .Default) < 0})
		case "fullPath":
			slice.stable_sort_by(out[start:], proc(a, b: Entry) -> bool {
				x, has_x := a.editor.input.resource.?
				y, has_y := b.editor.input.resource.?
				if has_x != has_y do return has_x
				return compare_file_names(x.path, y.path, .Default) < 0
			})
		}
	}
	return out[:]
}

@(private = "file")
refresh :: proc(o: ^Open_Editors) {
	entries := collect(o)
	b := strings.builder_make(temp())
	count := 0
	for n in entries {
		fmt.sbprintf(&b, "%d:%p:%q:%q:%q:%s:%s:%v%v%v%v;", n.group.id, n.editor, n.name, n.description, n.title, n.badge, n.color, n.dirty, n.preview, n.sticky, n.active)
		if n.dirty do count += 1
	}
	wb.view_set_description(o.view, fmt.tprintf("%d unsaved", count) if count > 0 else "")
	update_limits(o, len(entries))
	if o.signature == strings.to_string(b) do return
	wb.sh_assign(&o.signature, strings.to_string(b))

	old_group, old_input := -1, (^wb.Editor_Input)(nil)
	if o.focused >= 0 && o.focused < len(o.rows) do old_group, old_input = o.rows[o.focused].group, o.rows[o.focused].input
	clear_rows(o)
	for n in entries do append(&o.rows, row_create(o, n))
	o.focused = -1
	for row, i in o.rows do if row.group == old_group && row.input == old_input do o.focused = i
	active := active_row(o)
	shown := o.rows[active].input if active >= 0 else nil
	if shown != o.was_shown && active >= 0 {
		o.focused = active
		dom.scroll_into_view(o.rows[active].element, .Nearest)
	}
	o.was_shown = shown
	mark_focused(o)
}

@(private = "file")
update_limits :: proc(o: ^Open_Editors, count: int) {
	if o.view.pane == nil do return
	most := max(int(wb.sh_number(o.w, "explorer.openEditors.visible", 9)), 1)
	least := clamp(int(wb.sh_number(o.w, "explorer.openEditors.minVisible", 0)), 1, most)
	rows := max(count, 1)
	minimum := f64(min(least, rows) * ROW_HEIGHT)
	// More editors than that: the user can make the view as high as they want
	maximum := f64(max(rows, least) * ROW_HEIGHT) if rows <= most else max(f64)
	if o.view.pane.minimum_body_size == minimum && o.view.pane.maximum_body_size == maximum do return
	wb.pane_set_body_limits(o.view.pane, minimum, maximum)
}

@(private = "file")
row_create :: proc(o: ^Open_Editors, n: Entry) -> ^Editor_Row {
	row := new(Editor_Row, heap())
	row.view, row.group = o, n.group.id
	row.store.items.allocator = heap()
	el := wb.sh_append(o.list, "open-editor" if n.editor != nil else "open-editor editor-group")
	row.element = el
	dom.set_attribute(el, "role", "treeitem")
	row.action = wb.sh_append(el, "action")
	icon := base.CODICON_CLOSE_ALL
	if n.editor != nil {
		icon = base.CODICON_CLOSE
		if n.dirty do icon = base.CODICON_CIRCLE_FILLED
		else if n.sticky do icon = base.CODICON_PINNED
	}
	wb.sh_icon(row.action, icon)
	dom.set_attribute(row.action, "role", "button")
	dom.set_attribute(row.action, "title", "Close All Editors in Group" if n.editor == nil else "Unpin Editor" if n.sticky && !n.dirty else "Close Editor")
	class_toggle(el, "dirty", n.dirty)
	class_toggle(el, "pinned", n.sticky)
	class_toggle(el, "preview", n.preview)
	class_toggle(el, "active", n.active)
	if n.editor != nil {
		row.input = n.editor.input
		file_icon_init(&row.icon, el)
		uri, has_uri := row.input.resource.?
		if !has_uri do uri = base.uri_file(strings.concatenate({"/", n.name}, temp()), temp())
		file_icon_set(&row.icon, o.w, uri)
		dom.set_attribute(el, "draggable", "true")
		dom.set_attribute(el, "title", n.title)
	}
	name := wb.sh_append(el, "name", "span")
	dom.set_text_utf8(name, n.name)
	if n.color != "" do dom.style_set(name, .Color, color_variable(n.color))
	dom.set_text_utf8(wb.sh_append(el, "description", "span"), n.description)
	if n.badge != "" {
		badge := wb.sh_append(el, "badge", "span")
		dom.set_text_utf8(badge, n.badge)
		if n.color != "" do dom.style_set(badge, .Color, color_variable(n.color))
	}

	s := &row.store
	wb.sh_listen(s, el, .Click, row, on_click)
	wb.sh_listen(s, el, .Dblclick, row, proc(data: rawptr, event: ^dom.Event) {
		row := (^Editor_Row)(data)
		if !dom.contains(row.action, event.target) do show_row(row, {pinned = true})
	})
	wb.sh_listen(s, el, .Auxclick, row, proc(data: rawptr, event: ^dom.Event) {
		if event.button == 1 do close_row((^Editor_Row)(data))
	})
	wb.sh_listen(s, el, .Contextmenu, row, proc(data: rawptr, event: ^dom.Event) {
		row := (^Editor_Row)(data)
		dom.prevent_default(event)
		dom.stop_propagation(event)
		o := row.view
		for other, i in o.rows do if other == row do set_focused(o, i)
		show_menu(row, base_ui.standard_mouse_event(event))
	})
	wb.sh_listen(s, el, .Drag_Start, row, on_drag_start)
	wb.sh_listen(s, el, .Drag_End, row, proc(data: rawptr, _: ^dom.Event) {
		o := (^Editor_Row)(data).view
		end_drag(o)
		clear_drop_marks(o)
	})
	return row
}

@(private = "file")
active_row :: proc(o: ^Open_Editors) -> int {
	s := wb.editors_of(o.w)
	if s == nil || s.active == nil || s.active.active == nil do return -1
	for row, i in o.rows do if row.group == s.active.id && row.input == s.active.active.input do return i
	return -1
}

@(private = "file")
mark_focused :: proc(o: ^Open_Editors) {
	for row, i in o.rows do class_toggle(row.element, "focused", i == o.focused)
	row := o.rows[o.focused] if o.focused >= 0 && o.focused < len(o.rows) else nil
	e := editor_of(row) if row != nil else nil
	resource: base.Uri
	if e != nil do resource = e.input.resource.? or_else {}
	platform.context_key_set(o.keys.group, row != nil && row.input == nil)
	platform.context_key_set(o.keys.dirty, e != nil && wb.editor_input_is_dirty(e.input))
	platform.context_key_set(o.keys.readonly, e != nil && .Readonly in e.input.capabilities)
	platform.context_key_set(o.keys.can_revert, e != nil && wb.editor_input_is_dirty(e.input) && e.input.revert != nil && .Untitled not_in e.input.capabilities)
	wb.set_resource_keys(o.w, o.view.context_keys, resource)
}

@(private = "file")
set_focused :: proc(o: ^Open_Editors, index: int) {
	o.focused = index if index < len(o.rows) else -1
	mark_focused(o)
	if o.focused >= 0 do dom.scroll_into_view(o.rows[o.focused].element, .Nearest)
}

// ---------------------------------------------------------------------------------------------------------------------
// Input

@(private = "file")
show_row :: proc(row: ^Editor_Row, options: platform.Text_Editor_Options, side := false) {
	g, e := group_of(row.view, row.group), editor_of(row)
	if g == nil do return
	if e == nil {
		if row.input == nil do wb.area_activate(g.area, g)
		return
	}
	if side {
		report(row.view.w, row.view.w.editors.open_input(row.view.w.editors.data, e.input, options, .Side_Group))
		return
	}
	if options.pinned.? or_else false do wb.group_pin(g, e)
	if !options.preserve_focus do wb.area_activate(g.area, g)
	report(row.view.w, wb.group_show(g, e, options))
	open_editors_refresh_later(row.view)
}

@(private = "file")
close_row :: proc(row: ^Editor_Row) {
	g, e := group_of(row.view, row.group), editor_of(row)
	if g == nil do return
	list := make([dynamic]^wb.Open_Editor, temp())
	if e != nil do append(&list, e)
	else if row.input == nil do for other in g.list do if !wb.group_is_sticky(g, other) do append(&list, other)
	report(row.view.w, wb.area_close(g.area, list[:]))
	open_editors_refresh_later(row.view)
}

@(private = "file")
on_click :: proc(data: rawptr, event: ^dom.Event) {
	row := (^Editor_Row)(data)
	o := row.view
	for other, i in o.rows do if other == row do set_focused(o, i)
	if dom.contains(row.action, event.target) {
		g, e := group_of(o, row.group), editor_of(row)
		if e != nil && wb.group_is_sticky(g, e) && !wb.editor_input_is_dirty(e.input) do wb.group_set_sticky(g, e, false)
		else do close_row(row)
		open_editors_refresh_later(o)
		return
	}
	show_row(row, {preserve_focus = true}, event.alt_key || event.ctrl_key)
}

@(private = "file")
on_key :: proc(data: rawptr, event: ^dom.Event) {
	o := (^Open_Editors)(data)
	if event.meta_key || event.ctrl_key || event.alt_key || len(o.rows) == 0 do return
	row := o.rows[o.focused] if o.focused >= 0 else nil
	switch event.key {
	case "ArrowDown": set_focused(o, min(o.focused + 1, len(o.rows) - 1))
	case "ArrowUp": set_focused(o, max(o.focused - 1, 0))
	case "Home": set_focused(o, 0)
	case "End": set_focused(o, len(o.rows) - 1)
	case "Enter": if row != nil do show_row(row, {pinned = true})
	case " ": if row != nil do show_row(row, {preserve_focus = true})
	case "Delete", "Backspace": if row != nil do close_row(row)
	case: return
	}
	dom.prevent_default(event)
	dom.stop_propagation(event)
}

@(private = "file")
Menu_Session :: struct {
	uri:       string, // owned
	reference: wb.Editor_Reference, // the input is retained
	args:      [2]any,
	window:    int,
}

@(private = "file")
show_menu :: proc(row: ^Editor_Row, anchor: base_ui.Standard_Mouse_Event) {
	g, e := group_of(row.view, row.group), editor_of(row)
	if g == nil do return
	if e == nil do e = g.active // of the group: the commands for the whole group need one of its editors
	if e == nil do return
	m := new(Menu_Session, heap())
	m.window = row.view.w.id
	if uri, ok := e.input.resource.?; ok do m.uri = base.uri_to_string(uri, false, heap())
	m.reference = {g.id, wb.editor_input_retain(e.input)}
	m.args = {any{&m.uri, typeid_of(string)}, any{&m.reference, typeid_of(wb.Editor_Reference)}}
	wb.popup_menu_show(row.view.w, {
		menu = platform.MENU_OPEN_EDITORS_CONTEXT, context_keys = row.view.view.context_keys, args = m.args[:], anchor = anchor, data = m,
		on_hide = proc(data: rawptr) {
			// The chosen command still runs after the menu has gone
			base.set_timeout(0, data, proc(data: rawptr) {
				m := (^Menu_Session)(data)
				if f := files_of_window(m.window); f != nil do open_editors_refresh_later(f.open_editors)
				wb.editor_input_release(m.reference.input)
				delete(m.uri, heap())
				free(m, heap())
			})
		},
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Drag and drop, between the groups and onto the editors

@(private = "file")
on_drag_start :: proc(data: rawptr, event: ^dom.Event) {
	row := (^Editor_Row)(data)
	o, e := row.view, editor_of(row)
	s := wb.editors_of(o.w)
	if e == nil || s == nil {
		dom.prevent_default(event)
		return
	}
	end_drag(o)
	s.drag = {active = true, group = row.group, input = wb.editor_input_retain(e.input)}
	if uri, ok := e.input.resource.?; ok {
		inputs := [?]platform.Dragged_Resource_Editor_Input{{resource = uri}}
		pui.fill_in_editors_drag_data(inputs[:], event)
	}
	base_ui.apply_drag_image(event, e.input.get_name(e.input, temp()))
}

@(private = "file")
end_drag :: proc(o: ^Open_Editors) {
	s := wb.editors_of(o.w)
	if s == nil do return
	if s.drag.input != nil do wb.editor_input_release(s.drag.input)
	s.drag = {}
}

@(private = "file")
clear_drop_marks :: proc(o: ^Open_Editors) {
	for row in o.rows do class_toggle(row.element, "drop-target", false)
}

@(private = "file")
row_at :: proc(o: ^Open_Editors, event: ^dom.Event) -> ^Editor_Row {
	for row in o.rows do if event.target != nil && dom.contains(row.element, event.target) do return row
	return o.rows[len(o.rows) - 1] if len(o.rows) > 0 else nil
}

@(private = "file")
on_drag_over :: proc(data: rawptr, event: ^dom.Event) {
	o := (^Open_Editors)(data)
	s := wb.editors_of(o.w)
	if s == nil || !s.drag.active || event.transfer == nil do return // files open like everywhere in the window
	dom.prevent_default(event)
	dom.stop_propagation(event)
	event.transfer.drop_effect = .Copy if event.alt_key else .Move
	target := row_at(o, event)
	for row in o.rows do class_toggle(row.element, "drop-target", row == target)
}

@(private = "file")
on_drop :: proc(data: rawptr, event: ^dom.Event) {
	o := (^Open_Editors)(data)
	s := wb.editors_of(o.w)
	clear_drop_marks(o)
	if s == nil || !s.drag.active do return
	dom.prevent_default(event)
	dom.stop_propagation(event)
	input := s.drag.input
	if input != nil do wb.editor_input_retain(input)
	defer if input != nil do wb.editor_input_release(input)
	source := group_of(o, s.drag.group)
	end_drag(o)
	row := row_at(o, event)
	if source == nil || row == nil do return
	target := group_of(o, row.group)
	if target == nil do return
	index := 0
	if e := editor_of(row); e != nil do index = wb.group_index_of(target, e)
	if input == nil {
		// The empty space of a tab bar was dragged: the whole group
		if source != target do wb.area_merge(s, source, target)
	} else do for e in source.list do if e.input == input {
		wb.area_transfer(s, e, target, event.alt_key, index, false)
		break
	}
	open_editors_refresh_later(o)
}

// ---------------------------------------------------------------------------------------------------------------------
// The number of unsaved files at the icon of the explorer

@(private)
update_dirty_badge :: proc(w: ^wb.Workbench) {
	count := w.editors.dirty_count(w.editors.data) if w.editors.dirty_count != nil else 0
	if count == 0 {
		wb.view_container_set_badge(w, EXPLORER_CONTAINER_ID, nil)
		return
	}
	wb.view_container_set_badge(w, EXPLORER_CONTAINER_ID, wb.View_Badge{kind = .Number, count = count, tooltip = "1 unsaved file" if count == 1 else fmt.tprintf("%d unsaved files", count)})
}
