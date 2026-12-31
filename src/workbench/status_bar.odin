// The status bar and its entries. Behaviour follows vscode/src/vs/workbench/browser/parts/statusbar (MIT).
package workbench

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

Status_Bar_Alignment :: enum u8 {
	Left,
	Right,
}

Status_Bar_Entry_Kind :: enum u8 {
	Standard,
	Warning,
	Error,
	Prominent,
	Remote,
	Offline,
}

// Everything is copied, except `icon ids` inside of the text.
Status_Bar_Entry :: struct {
	name:          string, // for the menu that hides entries: "Editor Language"
	text:          string, // with `$(icon)` and `$(icon~spin)`
	aria_label:    string, // "" = the text without icons
	tooltip:       string,
	markdown:      Maybe(base.Markdown_String), // a tooltip with links; wins over `tooltip`
	command:       string, // on click
	argument:      base.Js_Value, // of the command
	kind:          Status_Bar_Entry_Kind,
	color:         string, // CSS; "" = that of the kind
	show_progress: bool, // spins in front of the text
	// Instead of a command. `anchor` is the element, for popups.
	data:          rawptr,
	on_click:      proc(data: rawptr, w: ^Workbench, anchor: ^dom.Element),
	compact:       bool, // sticks to the entry at its left
}

Status_Bar_Item :: struct {
	w:         ^Workbench,
	id:        string, // owned
	alignment: Status_Bar_Alignment,
	priority:  f64,
	entry:     Status_Bar_Entry, // strings owned
	element:   ^dom.Element, // .statusbar-item, retained
	label:     ^dom.Element,
	hover:     base_ui.Managed_Hover,
	sequence:  int,
	store:     base.Disposable_Store,
}

@(private)
Status_Bar :: struct {
	w:        ^Workbench,
	element:  ^dom.Element, // .part.statusbar, retained
	left:     ^dom.Element,
	right:    ^dom.Element,
	items:    [dynamic]^Status_Bar_Item,
	hidden:   base.Js_Set(string), // ids, owned
	sequence: int,
	store:    base.Disposable_Store,
}

@(private = "file")
HIDDEN_KEY :: "workbench.statusbar.hidden"

@(private)
status_bar_create :: proc(w: ^Workbench) -> ^Status_Bar {
	b := sh_new(Status_Bar)
	w.status_bar = b
	b.w = w
	b.items.allocator = sh_heap()
	base.js_set_init(&b.hidden, sh_heap())
	if list, ok := platform.storage_service_get_object(w.services.storage, HIDDEN_KEY, .Profile, context.temp_allocator).(^base.Js_Array); ok {
		for v in list.items do if id := sh_text(v); id != "" do base.js_set_add(&b.hidden, sh_clone(id))
	}
	b.element = sh_element(w.doc, "part statusbar")
	dom.set_attribute(b.element, "role", "status")
	dom.set_attribute(b.element, "aria-live", "off")
	dom.set_attribute(b.element, "tabindex", "-1")
	b.left = sh_append(b.element, "left-items items-container")
	b.right = sh_append(b.element, "right-items items-container")
	sh_listen(&b.store, b.element, .Contextmenu, b, proc(data: rawptr, e: ^dom.Event) {
		base_ui.event_helper_stop(e, true)
		show_menu((^Status_Bar)(data), e)
	})
	sh_listen(&b.store, b.element, .Key_Down, b, on_key_down)
	update_colors :: proc(b: ^Status_Bar) {
		dom.toggle_class(b.element, "no-folder", len(b.w.workspace.folders) == 0)
	}
	base.store_add(&b.store, base.subscribe(&w.services.workspace.on_did_change_workbench_state, b, proc(data: rawptr, _: platform.Workbench_State) {update_colors((^Status_Bar)(data))}))
	update_colors(b)
	return b
}

@(private)
status_bar_destroy :: proc(b: ^Status_Bar) {
	if b == nil do return
	for len(b.items) > 0 do status_bar_remove_entry(b.items[0])
	delete(b.items)
	cursor: base.Js_Map_Cursor
	for id in base.js_map_next(&b.hidden.m, &cursor) do sh_drop(id)
	base.js_set_destroy(&b.hidden)
	base.store_destroy(&b.store)
	sh_release(&b.element)
	b.w.status_bar = nil
	sh_free_later(b)
}

// Higher priorities are farther from the middle. The id is for hiding: "status.editor.mode". Several entries may share one.
// Valid until status_bar_remove_entry; entries that remain end with the window.
status_bar_add_entry :: proc(w: ^Workbench, entry: Status_Bar_Entry, id: string, alignment: Status_Bar_Alignment, priority: f64 = 0) -> ^Status_Bar_Item {
	b := w.status_bar
	i := sh_new(Status_Bar_Item)
	i.w, i.id, i.alignment, i.priority = w, sh_clone(id), alignment, priority
	b.sequence += 1
	i.sequence = b.sequence
	i.element = sh_element(w.doc, "statusbar-item")
	i.label = sh_append(i.element, "statusbar-item-label", "a")
	dom.set_attribute(i.label, "tabindex", "-1")
	dom.set_attribute(i.label, "role", "button")
	sh_listen(&i.store, i.label, .Click, i, proc(data: rawptr, _: ^dom.Event) {run((^Status_Bar_Item)(data))})
	append(&b.items, i)
	slice.stable_sort_by(b.items[:], proc(a, b: ^Status_Bar_Item) -> bool {
		return a.priority > b.priority if a.priority != b.priority else a.sequence < b.sequence
	})
	status_bar_update_entry(i, entry)
	place_items(b)
	return i
}

status_bar_update_entry :: proc(i: ^Status_Bar_Item, entry: Status_Bar_Entry) {
	old := i.entry
	e := entry
	e.name, e.text, e.aria_label, e.tooltip = sh_clone(entry.name), sh_clone(entry.text), sh_clone(entry.aria_label), sh_clone(entry.tooltip)
	e.command, e.color = sh_clone(entry.command), sh_clone(entry.color)
	e.argument = base.js_value_clone(entry.argument, sh_heap())
	if m, ok := entry.markdown.?; ok do e.markdown = base.markdown_string_clone(m, sh_heap())
	same_text := old.text == e.text && old.show_progress == e.show_progress && i.label.first != nil
	i.entry = e
	if !same_text {
		dom.clear_children(i.label)
		text := e.text
		if e.show_progress do text = joined("$(loading~spin) ", text)
		base_ui.render_label_with_icons(i.label, base.string_to_utf16(text, context.temp_allocator))
	}
	label := e.aria_label
	if label == "" do label = strings.trim_space(base.strip_icons(e.text, context.temp_allocator))
	dom.set_attribute(i.label, "aria-label", label)
	clickable := e.command != "" || e.on_click != nil
	dom.toggle_class(i.label, "disabled", !clickable)
	dom.toggle_class(i.element, "has-command", clickable)
	dom.toggle_class(i.element, "compact-left", e.compact)
	kinds := [Status_Bar_Entry_Kind]string{.Standard = "", .Warning = "warning-kind", .Error = "error-kind", .Prominent = "prominent-kind", .Remote = "remote-kind", .Offline = "offline-kind"}
	for name, kind in kinds do if name != "" do dom.toggle_class(i.element, name, kind == e.kind)
	dom.toggle_class(i.element, "has-background-color", e.kind != .Standard)
	dom.style_set(i.element, .Color, e.color)
	content: base_ui.Managed_Hover_Content
	if m, ok := e.markdown.?; ok do content = base_ui.Managed_Hover_Markdown{markdown = m}
	else if e.tooltip != "" do content = e.tooltip
	if i.hover.data == nil {
		if content != nil {
			d := base_ui.get_base_layer_hover_delegate()
			i.hover = d.setup_managed_hover(d.data, base_ui.get_default_hover_delegate(.Element), i.element, content, {})
		}
	} else if content == nil do base_ui.managed_hover_dispose(&i.hover)
	else do base_ui.managed_hover_update(i.hover, content)
	entry_free(old)
}

@(private = "file")
entry_free :: proc(e: Status_Bar_Entry) {
	sh_drop(e.name)
	sh_drop(e.text)
	sh_drop(e.aria_label)
	sh_drop(e.tooltip)
	sh_drop(e.command)
	sh_drop(e.color)
	base.js_value_destroy(e.argument, sh_heap())
	if m, ok := e.markdown.?; ok do base.markdown_string_destroy(&m)
}

status_bar_remove_entry :: proc(i: ^Status_Bar_Item) {
	if i == nil do return
	b := i.w.status_bar
	for other, at in b.items do if other == i {
		ordered_remove(&b.items, at)
		break
	}
	base_ui.managed_hover_dispose(&i.hover)
	base.store_destroy(&i.store)
	sh_release(&i.element)
	entry_free(i.entry)
	sh_drop(i.id)
	i.entry = {}
	sh_free_later(i)
	mark_ends(b)
}

@(private = "file")
run :: proc(i: ^Status_Bar_Item) {
	if i.entry.on_click != nil do i.entry.on_click(i.entry.data, i.w, i.element)
	else if i.entry.command != "" {
		if i.entry.argument != nil do run_command_by_id(i.w, i.entry.command, i.entry.argument)
		else do run_command_by_id(i.w, i.entry.command)
	}
}

@(private = "file")
place_items :: proc(b: ^Status_Bar) {
	for i in b.items {
		if i.alignment == .Left do dom.append_child(b.left, i.element)
	}
	// The right side is laid out from right to left, so that the entries near the middle wrap first
	#reverse for i in b.items do if i.alignment == .Right do dom.prepend_child(b.right, i.element)
	mark_ends(b)
}

@(private = "file")
is_shown :: proc(b: ^Status_Bar, i: ^Status_Bar_Item) -> bool {return !base.js_set_has(&b.hidden, i.id)}

@(private = "file")
mark_ends :: proc(b: ^Status_Bar) {
	first_left, first_right := true, true
	for i in b.items {
		shown := is_shown(b, i)
		sh_show(i.element, shown)
		dom.toggle_class(i.element, "left", i.alignment == .Left)
		dom.toggle_class(i.element, "right", i.alignment == .Right)
		dom.toggle_class(i.element, "first-visible-item", shown && i.alignment == .Left && first_left)
		dom.toggle_class(i.element, "last-visible-item", shown && i.alignment == .Right && first_right)
		if shown do if i.alignment == .Left do first_left = false
		else do first_right = false
	}
}

@(private)
status_bar_focus :: proc(w: ^Workbench) {
	b := w.status_bar
	for i in b.items do if is_shown(b, i) && i.alignment == .Left {
		dom.focus(i.label)
		return
	}
	dom.focus(b.element)
}

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	b := (^Status_Bar)(data)
	list := make([dynamic]^Status_Bar_Item, context.temp_allocator)
	for i in b.items do if i.alignment == .Left && is_shown(b, i) do append(&list, i)
	#reverse for i in b.items do if i.alignment == .Right && is_shown(b, i) do append(&list, i)
	at := -1
	for i, n in list do if i.label == dom.active_element(b.w.doc) do at = n
	if len(list) == 0 do return
	switch e.key {
	case "ArrowRight": dom.focus(list[(at + 1) %% len(list)].label)
	case "ArrowLeft": dom.focus(list[(max(at, 0) - 1) %% len(list)].label)
	case "Home": dom.focus(list[0].label)
	case "End": dom.focus(list[len(list) - 1].label)
	case "Enter", " ": if at >= 0 do run(list[at])
	case "Escape": editor_area_focus(b.w)
	case: return
	}
	base_ui.event_helper_stop(e, true)
}

@(private)
status_bar_set_hidden :: proc(w: ^Workbench, id: string, hidden: bool) {
	b := w.status_bar
	if base.js_set_has(&b.hidden, id) == hidden do return
	list := base.js_array_create(context.temp_allocator)
	kept := make([dynamic]string, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for old in base.js_map_next(&b.hidden.m, &cursor) do if old != id do append(&kept, old)
	if hidden do append(&kept, id)
	fresh: base.Js_Set(string)
	base.js_set_init(&fresh, sh_heap())
	for x in kept {
		base.js_set_add(&fresh, sh_clone(x))
		append(&list.items, x)
	}
	cursor = {}
	for old in base.js_map_next(&b.hidden.m, &cursor) do sh_drop(old)
	base.js_set_destroy(&b.hidden)
	b.hidden = fresh
	mark_ends(b)
	platform.storage_service_store(w.services.storage, HIDDEN_KEY, list, .Profile, .User)
}

@(private = "file")
show_menu :: proc(b: ^Status_Bar, e: ^dom.Event) {
	m := simple_menu_create(b.w)
	simple_menu_add(m, "workbench.action.toggleStatusbarVisibility", "Hide Status Bar", run = proc(m: ^Simple_Menu, id: string) {run_command_by_id(m.w, id)})
	simple_menu_separator(m)
	seen := make([dynamic]string, context.temp_allocator)
	for i in b.items {
		if i.entry.name == "" || slice.contains(seen[:], i.id) do continue
		append(&seen, i.id)
		simple_menu_add(m, i.id, i.entry.name, checked = is_shown(b, i), run = proc(m: ^Simple_Menu, id: string) {
			status_bar_set_hidden(m.w, id, !base.js_set_has(&m.w.status_bar.hidden, id))
		})
	}
	target := base_ui.find_parent_with_class(e.target, "statusbar-item", stop_at_node = b.element)
	for i in b.items do if target != nil && i.element == target && i.entry.name != "" {
		simple_menu_separator(m)
		simple_menu_add(m, i.id, joined("Hide '", i.entry.name, "'"), run = proc(m: ^Simple_Menu, id: string) {status_bar_set_hidden(m.w, id, true)})
	}
	simple_menu_show(m, base_ui.standard_mouse_event(e))
}
