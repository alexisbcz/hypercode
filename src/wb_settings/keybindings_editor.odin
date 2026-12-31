// The editor for keyboard shortcuts. Behaviour follows
// vscode/src/vs/workbench/contrib/preferences/browser/keybindingsEditor.ts (MIT); written for Hypercode.
package wb_settings

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

KEYBINDINGS_INPUT :: "workbench.input.keybindings"
KEYBINDINGS_PANE :: "workbench.editor.keybindings"

@(private = "file")
ROW_HEIGHT :: 24

@(private = "file")
keybindings_input_procs := wb.Editor_Input_Procs {
	get_name = proc(_: ^wb.Editor_Input, allocator := context.allocator) -> string {return strings.clone("Keyboard Shortcuts", allocator)},
	get_icon = proc(_: ^wb.Editor_Input) -> base.Theme_Icon {return base.CODICON_KEYBOARD},
	matches = proc(input, other: ^wb.Editor_Input) -> bool {return other != nil && input.type_id == other.type_id},
	destroy = proc(input: ^wb.Editor_Input) {free(input, heap())},
}

@(private)
keybindings_input_create :: proc() -> ^wb.Editor_Input {
	input := new(wb.Editor_Input, heap())
	wb.editor_input_init(input, KEYBINDINGS_INPUT, &keybindings_input_procs, {.Readonly, .Singleton})
	return input
}

@(private = "file")
Keybinding_Row :: struct {
	using hit:  Keybinding_Hit, // the matches are owned
	is_editing: bool, // the condition
}

@(private)
Keybindings_Editor :: struct {
	using pane:    wb.Editor_Pane, // first
	window:        int,
	model:         ^Keybindings_Model,
	search:        ^Suggest_Input,
	recording_tag: ^dom.Element,
	record_button: ^dom.Element,
	sort_button:   ^dom.Element,
	header:        ^dom.Element,
	columns:       ^dom.Element,
	list_element:  ^dom.Element,
	empty:         ^dom.Element,
	list:          ^platform_ui.Workbench_List,
	rows:          [dynamic]^Keybinding_Row,
	is_recording:  bool,
	recording:     Key_Recording,
	by_precedence: bool,
	when_input:    ^Suggest_Input, // while a condition is edited
	select_next:   Selected_Entry, // owned: found again after the next change
	search_timer:  base.Timer,
	width, height: f64,
	store:         base.Disposable_Store,
}

@(private = "file")
Selected_Entry :: struct {
	command, user_label, when_: string,
}

@(private)
keybinding_editors: [dynamic]^Keybindings_Editor

@(private)
keybindings_editor_of :: proc(window: int) -> ^Keybindings_Editor {
	for e in keybinding_editors do if e.window == window do return e
	return nil
}

// Opens the editor; with a query it shows the results.
keybindings_open :: proc(w: ^wb.Workbench, query: Maybe(string) = nil) {
	Opening :: struct {
		window:    int,
		query:     string,
		has_query: bool,
	}
	text, has_query := query.?
	o := new_clone(Opening{w.id, strings.clone(text, heap()), has_query}, heap())
	input := keybindings_input_create()
	defer wb.editor_input_release(input)
	p := w.editors.open_input(w.editors.data, input, {pinned = true, reveal_if_opened = true}, .Active_Group)
	if p == nil {
		delete(o.query, heap())
		free(o, heap())
		return
	}
	defer base.promise_release(p)
	_ = wb.sh_then(p, o, proc(data: rawptr, pane: ^wb.Editor_Pane, err: base.Error) {
		o := (^Opening)(data)
		w := wb.application_get_window(o.window)
		if w == nil do return
		if err != nil {
			wb.sh_report(w, err)
			return
		}
		e := keybindings_editor_of(o.window)
		if pane != nil && pane.procs == &keybindings_pane_procs do e = (^Keybindings_Editor)(pane)
		if e == nil do return
		if o.has_query do keybindings_search_for(e, o.query)
		base_ui.input_box_focus(e.search.box)
	}, proc(data: rawptr) {
		o := (^Opening)(data)
		delete(o.query, heap())
		free(o, heap())
	})
}

@(private = "file")
keybindings_pane_procs := wb.Editor_Pane_Procs {
	set_input = proc(pane: ^wb.Editor_Pane, _: ^wb.Editor_Input, _: ^platform.Text_Editor_Options, _: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		reload((^Keybindings_Editor)(pane))
		return base.promise_resolved(struct{}{})
	},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		e := (^Keybindings_Editor)(pane)
		e.width, e.height = width, height
		dom.style_set_px(e.element, .Width, width)
		dom.style_set_px(e.element, .Height, height)
		base_ui.input_box_layout(e.search.box)
		list_height := max(height - 11 - dom.offset_height(e.header) - dom.offset_height(e.columns), 0)
		dom.style_set_px(e.list_element, .Height, list_height)
		base_ui.list_layout(e.list.list, list_height, max(width - 24, 0))
	},
	focus = proc(pane: ^wb.Editor_Pane) {
		e := (^Keybindings_Editor)(pane)
		base_ui.input_box_focus(e.search.box)
	},
	get_view_state = proc(pane: ^wb.Editor_Pane) -> base.Js_Value {
		e := (^Keybindings_Editor)(pane)
		o := base.js_object_create(heap())
		base.js_object_set(o, "query", base.js_string(suggest_input_value(e.search), heap()))
		base.js_object_set(o, "precedence", e.by_precedence)
		base.js_object_set(o, "scroll", base_ui.list_get_scroll_top(e.list.list))
		return o
	},
	restore_view_state = proc(pane: ^wb.Editor_Pane, state: base.Js_Value) {
		e := (^Keybindings_Editor)(pane)
		o, ok := state.(^base.Js_Object)
		if !ok do return
		e.by_precedence = wb.sh_json_bool(o, "precedence")
		mark_button(e.sort_button, e.by_precedence)
		suggest_input_set_value(e.search, wb.sh_text(base.js_object_get(o, "query")))
		update(e)
		base_ui.list_set_scroll_top(e.list.list, wb.sh_json_number(o, "scroll"))
	},
	destroy = proc(pane: ^wb.Editor_Pane) {
		e := (^Keybindings_Editor)(pane)
		for other, i in keybinding_editors do if other == e {
			unordered_remove(&keybinding_editors, i)
			break
		}
		wb.sh_clear_timer(&e.search_timer)
		base.store_destroy(&e.store)
		suggest_input_destroy(e.search)
		platform_ui.workbench_list_destroy(e.list)
		free_rows(e.rows)
		keybindings_model_destroy(e.model)
		recording_free(&e.recording)
		forget_selected(e)
		base.emitter_destroy(&e.on_did_change_selection)
		base.emitter_destroy(&e.on_did_change_control)
		base.emitter_destroy(&e.on_did_focus)
		wb.sh_release(&e.element)
		wb.sh_free_later(e)
	},
}

@(private = "file")
free_rows :: proc(rows: [dynamic]^Keybinding_Row) {
	for r in rows {
		delete(r.in_title, heap())
		delete(r.in_command, heap())
		delete(r.in_when, heap())
		free(r, heap())
	}
	delete(rows)
}

@(private = "file")
forget_selected :: proc(e: ^Keybindings_Editor) {
	delete(e.select_next.command, heap())
	delete(e.select_next.user_label, heap())
	delete(e.select_next.when_, heap())
	e.select_next = {}
}

@(private = "file")
select_later :: proc(e: ^Keybindings_Editor, command, user_label, when_: string) {
	forget_selected(e)
	e.select_next = {strings.clone(command, heap()), strings.clone(user_label, heap()), strings.clone(when_, heap())}
}

@(private = "file")
mark_button :: proc(el: ^dom.Element, on: bool) {
	dom.toggle_class(el, "checked", on)
	dom.set_attribute(el, "aria-pressed", "true" if on else "false")
}

@(private)
keybindings_pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	e := new(Keybindings_Editor, heap())
	e.window, e.procs = w.id, &keybindings_pane_procs
	e.minimum_width, e.minimum_height = 375, 150
	e.store.items.allocator, e.rows.allocator = heap(), heap()
	if keybinding_editors == nil do keybinding_editors = make([dynamic]^Keybindings_Editor, heap())
	append(&keybinding_editors, e)
	e.element = wb.sh_element(w.doc, "keybindings-editor")
	dom.set_attribute(e.element, "tabindex", "-1")
	e.header = wb.sh_append(e.element, "keybindings-header")
	e.search = suggest_input_create(w, e.header, {placeholder = "Type to search in keybindings", aria_label = "Search keybindings", input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES}, {e, provide_keybinding_filters}, e)
	base_ui.input_box_set_padding_right(e.search.box, 190)
	e.search.on_change = proc(data: rawptr, _: string) {
		e := (^Keybindings_Editor)(data)
		if e.is_recording do return
		wb.sh_clear_timer(&e.search_timer)
		e.search_timer = base.set_timeout(200, e, proc(data: rawptr) {
			e := (^Keybindings_Editor)(data)
			e.search_timer = 0
			update(e)
		})
	}
	e.search.on_enter = proc(data: rawptr) {
		e := (^Keybindings_Editor)(data)
		wb.sh_clear_timer(&e.search_timer)
		update(e)
	}
	e.search.on_escape = proc(data: rawptr) -> bool {
		e := (^Keybindings_Editor)(data)
		if suggest_input_value(e.search) == "" do return false
		keybindings_search_for(e, "")
		return true
	}
	e.search.on_down = proc(data: rawptr) {focus_rows((^Keybindings_Editor)(data))}
	// Before the input and its suggestions
	wb.sh_listen(&e.store, e.header, .Key_Down, e, on_record_key, true)

	actions := wb.sh_append(e.header, "keybindings-actions")
	e.recording_tag = text_element(actions, "keybindings-recording", "Recording Keys")
	e.record_button = icon_button(actions, base.CODICON_RECORD_KEYS, "Record Keys", e, proc(data: rawptr, _: ^dom.Event) {
		e := (^Keybindings_Editor)(data)
		keybindings_set_recording(e, !e.is_recording)
	})
	e.sort_button = icon_button(actions, base.CODICON_SORT_PRECEDENCE, "Sort by Precedence (Highest first)", e, proc(data: rawptr, _: ^dom.Event) {keybindings_toggle_sort((^Keybindings_Editor)(data))})
	icon_button(actions, base.CODICON_CLEAR_ALL, "Clear Keybindings Search Input", e, proc(data: rawptr, _: ^dom.Event) {
		e := (^Keybindings_Editor)(data)
		keybindings_set_recording(e, false)
		keybindings_search_for(e, "")
		base_ui.input_box_focus(e.search.box)
	})
	icon_button(actions, base.CODICON_GO_TO_FILE, "Open Keyboard Shortcuts (JSON)", e, proc(data: rawptr, _: ^dom.Event) {
		if w := wb.application_get_window((^Keybindings_Editor)(data).window); w != nil do open_keybindings_file(w)
	})
	mark_button(e.record_button, false)
	mark_button(e.sort_button, false)

	e.columns = wb.sh_append(e.element, "keybindings-row keybindings-columns")
	wb.sh_append(e.columns, "keybindings-cell actions")
	for column in ([?][2]string{{"command", "Command"}, {"key", "Keybinding"}, {"when", "When"}, {"source", "Source"}}) do text_element(e.columns, joined("keybindings-cell ", column[0]), column[1])
	e.empty = text_element(e.element, "keybindings-empty", "No keybindings match the search.")
	wb.sh_show(e.empty, false)
	e.list_element = wb.sh_append(e.element, "keybindings-list")
	create_list(e, w)

	wb.sh_listen(&e.store, e.element, .Focusin, e, proc(data: rawptr, _: ^dom.Event) {base.fire(&(^Keybindings_Editor)(data).on_did_focus, struct{}{})})
	wb.sh_listen(&e.store, e.list_element, .Key_Down, e, on_list_key)
	wb.sh_listen(&e.store, e.element, .Key_Down, e, on_editor_key)
	base.store_add(&e.store, base.subscribe(&w.services.keybindings.on_did_update_keybindings, e, proc(data: rawptr, _: struct{}) {reload((^Keybindings_Editor)(data))}))
	reload(e)
	return e
}

@(private = "file")
provide_keybinding_filters :: proc(data: rawptr, before: string) -> (list: []Suggestion, start: int) {
	e := (^Keybindings_Editor)(data)
	if e.is_recording || !strings.has_prefix(before, "@") do return
	out := make([dynamic]Suggestion, context.temp_allocator)
	if strings.has_prefix(before, "@source:") {
		append(&out, Suggestion{"user", "", "user "}, Suggestion{"default", "", "default "})
		return out[:], len("@source:")
	}
	if strings.has_prefix(before, "@command:") {
		seen := make(map[string]bool, context.temp_allocator)
		for entry in e.model.sorted do if entry.command not_in seen {
			seen[entry.command] = true
			append(&out, Suggestion{entry.command, entry.title, entry.command})
		}
		return out[:], len("@command:")
	}
	if strings.contains_rune(before, ':') do return
	append(&out, Suggestion{"@source:", "Changed by the user, or defaults", "@source:"}, Suggestion{"@command:", "One command by its ID", "@command:"}, Suggestion{"@keybinding:", "Exactly these keys", "@keybinding:"})
	return out[:], 0
}

// ---------------------------------------------------------------------------------------------------------------------
// Search by keys

@(private)
keybindings_set_recording :: proc(e: ^Keybindings_Editor, on: bool) {
	if on == e.is_recording do return
	e.is_recording = on
	mark_button(e.record_button, on)
	dom.toggle_class(e.recording_tag, "visible", on)
	base_ui.input_box_set_placeholder(e.search.box, "Recording keys. Press Escape to exit" if on else "Type to search in keybindings")
	recording_clear(&e.recording)
	if on do keybindings_search_for(e, "")
	base_ui.input_box_focus(e.search.box)
	dom.announce(e.element.doc, "Recording keys. Press Escape to exit." if on else "Stopped recording keys.")
}

@(private = "file")
on_record_key :: proc(data: rawptr, ev: ^dom.Event) {
	e := (^Keybindings_Editor)(data)
	if !e.is_recording || !base_ui.input_box_has_focus(e.search.box) do return
	base_ui.event_helper_stop(ev, true)
	dom.stop_immediate_propagation(ev)
	if ev.key == "Escape" && !ev.ctrl_key && !ev.shift_key && !ev.alt_key && !ev.meta_key {
		keybindings_set_recording(e, false)
		return
	}
	w := wb.application_get_window(e.window)
	if w != nil && recording_add(&e.recording, w, ev) do keybindings_search_for(e, joined("\"", recording_text(&e.recording), "\""))
}

@(private)
keybindings_search_for :: proc(e: ^Keybindings_Editor, query: string) {
	wb.sh_clear_timer(&e.search_timer)
	suggest_input_set_value(e.search, query)
	update(e)
	base_ui.list_set_scroll_top(e.list.list, 0)
}

@(private)
keybindings_toggle_sort :: proc(e: ^Keybindings_Editor) {
	e.by_precedence = !e.by_precedence
	mark_button(e.sort_button, e.by_precedence)
	update(e)
}

// ---------------------------------------------------------------------------------------------------------------------
// Rows

@(private = "file")
Row_Cells :: struct {
	editor:     ^Keybindings_Editor,
	container:  ^dom.Element,
	label:      ^base_ui.Keybinding_Label,
	when_input: ^Suggest_Input,
	row:        ^Keybinding_Row,
}

@(private = "file")
create_list :: proc(e: ^Keybindings_Editor, w: ^wb.Workbench) {
	identity_provider_1 := base_ui.List_Identity_Provider{get_id = proc(_: rawptr, element: rawptr) -> string {
		x := (^Keybinding_Row)(element).entry
		return joined(x.command, " ", x.user_label, " ", x.when_, " ", "user" if x.source == .User else "default", " wide" if x.system_wide else "")
	}}
	keyboard_navigation_label_provider_2 := base_ui.List_Keyboard_Navigation_Label_Provider{nil, proc(_: rawptr, element: rawptr) -> (string, bool) {
		x := (^Keybinding_Row)(element).entry
		return x.title if x.title != "" else x.command, true
	}}
	accessibility_provider_3 := base_ui.List_Accessibility_Provider{
		get_aria_label = proc(_: rawptr, element: rawptr) -> base_ui.List_Aria_Label {
			x := (^Keybinding_Row)(element).entry
			return fmt.tprintf("Command is %s, keybinding is %s, when is %s, source is %s.", x.title if x.title != "" else x.command, x.aria_label if x.aria_label != "" else "not assigned", x.when_ if x.when_ != "" else "always", x.source)
		},
		get_widget_aria_label = proc(_: rawptr) -> base_ui.List_Aria_Label {return "Keybindings"},
	}
	e.list = platform_ui.workbench_list_create(w.services, "KeybindingsEditor", e.list_element, {
		get_height = proc(_: rawptr, _: rawptr) -> f64 {return ROW_HEIGHT},
		get_template_id = proc(_: rawptr, _: rawptr) -> string {return "keybinding"},
	}, {{
		data = e, template_id = "keybinding",
		render_template = proc(data: rawptr, container: ^dom.Element) -> rawptr {return new_clone(Row_Cells{editor = (^Keybindings_Editor)(data), container = container}, heap())},
		render_element = proc(_: rawptr, element: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {show_row((^Row_Cells)(template_data), (^Keybinding_Row)(element))},
		dispose_element = proc(_: rawptr, _: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {clear_row((^Row_Cells)(template_data))},
		dispose_template = proc(_: rawptr, template_data: rawptr) {
			clear_row((^Row_Cells)(template_data))
			free(template_data, heap())
		},
	}}, {
		multiple_selection_support = false, context_keys = w.services.context_keys,
		identity_provider = identity_provider_1,
		keyboard_navigation_label_provider = keyboard_navigation_label_provider_2,
		accessibility_provider = accessibility_provider_3,
	})
	base.store_add(&e.store, base.subscribe(&e.list.list.on_context_menu, e, proc(data: rawptr, ev: base_ui.List_Context_Menu_Event) {
		e := (^Keybindings_Editor)(data)
		if ev.element == nil do return
		if ev.browser_event != nil do base_ui.event_helper_stop(ev.browser_event, true)
		base_ui.list_set_focus(e.list.list, {ev.index})
		show_row_menu(e, (^Keybinding_Row)(ev.element), ev.anchor)
	}))
	wb.sh_listen(&e.store, e.list_element, .Dblclick, e, proc(data: rawptr, ev: ^dom.Event) {
		e := (^Keybindings_Editor)(data)
		if row := focused_row(e); row != nil && e.when_input == nil {
			on_when := ev.target != nil && dom.closest(ev.target if ev.target.kind == .Element else ev.target.parent, ".keybindings-cell.when") != nil
			if on_when && row.entry.label != "" do edit_when(e, row)
			else do change_keys(e, row, false)
		}
	})
}

@(private = "file")
clear_row :: proc(c: ^Row_Cells) {
	if c.when_input != nil {
		if c.editor.when_input == c.when_input do c.editor.when_input = nil
		suggest_input_destroy(c.when_input)
		c.when_input = nil
	}
	if c.label != nil do base_ui.keybinding_label_destroy(c.label)
	c.label, c.row = nil, nil
	dom.clear_children(c.container)
}

@(private = "file")
highlighted :: proc(parent: ^dom.Element, text: string, matches: []base.Match, classes := "") {
	target := to16(text)
	el := wb.sh_append(parent, classes, "span")
	at := 0
	for m in matches {
		start, end := clamp(m.start, at, len(target)), clamp(m.end, at, len(target))
		if start > at do text_element(el, "", to8(target[at:start]), "span")
		if end > start do text_element(el, "highlight", to8(target[start:end]), "span")
		at = end
	}
	if at < len(target) do text_element(el, "", to8(target[at:]), "span")
}

@(private = "file")
show_row :: proc(c: ^Row_Cells, row: ^Keybinding_Row) {
	clear_row(c)
	x := row.entry
	c.row = row
	line := wb.sh_append(c.container, "keybindings-row")
	actions := wb.sh_append(line, "keybindings-cell actions")
	icon_button(actions, base.CODICON_EDIT if x.label != "" else base.CODICON_ADD, "Change Keybinding" if x.label != "" else "Add Keybinding", c, proc(data: rawptr, ev: ^dom.Event) {
		c := (^Row_Cells)(data)
		base_ui.event_helper_stop(ev, true)
		if c.row != nil do change_keys(c.editor, c.row, false)
	})
	command := wb.sh_append(line, "keybindings-cell command")
	dom.set_attribute(command, "title", joined(x.title, " (", x.command, ")") if x.title != "" else x.command)
	if x.title != "" do highlighted(command, x.title, row.in_title)
	if x.title == "" || row.in_command != nil do highlighted(command, x.command, row.in_command, "command-id" if x.title != "" else "")
	if x.title == "" do dom.add_class(command, "code")

	key := wb.sh_append(line, "keybindings-cell key")
	if k, ok := x.keybinding.?; ok {
		c.label = base_ui.keybinding_label_create(key, base.OS, {styles = platform_ui.DEFAULT_KEYBINDING_LABEL_STYLES})
		base_ui.keybinding_label_set(c.label, &k)
		if !x.is_wysiwyg {
			hint := text_element(key, "layout-hint", x.user_label, "span")
			dom.set_attribute(hint, "title", "keybindings.json names this key by its place on the keyboard, because the current keyboard layout has another name for it.")
		}
		if x.system_wide do text_element(key, "layout-hint", "(system-wide)", "span")
	}

	when_ := wb.sh_append(line, "keybindings-cell when")
	if row.is_editing do show_when_input(c, when_)
	else {
		dom.add_class(when_, "code")
		dom.set_attribute(when_, "title", x.when_)
		highlighted(when_, x.when_ if x.when_ != "" else "-", row.in_when)
	}
	source := wb.sh_append(line, "keybindings-cell source")
	link(source, "User" if x.source == .User else "Default", c, proc(data: rawptr, ev: ^dom.Event) {
		c := (^Row_Cells)(data)
		base_ui.event_helper_stop(ev, true)
		if c.row == nil do return
		later(c.editor, proc(e: ^Keybindings_Editor, data: rawptr) {
			keybindings_search_for(e, "@source:user" if data != nil else "@source:default")
		}, rawptr(uintptr(1)) if c.row.entry.source == .User else nil)
	})
}

// For actions that replace the rows, out of a handler of a row.
@(private = "file")
later :: proc(e: ^Keybindings_Editor, run: proc(e: ^Keybindings_Editor, data: rawptr), data: rawptr) {
	Later :: struct {
		window: int,
		run:    proc(e: ^Keybindings_Editor, data: rawptr),
		data:   rawptr,
	}
	_ = base.set_timeout(0, new_clone(Later{e.window, run, data}, heap()), proc(data: rawptr) {
		l := (^Later)(data)
		if e := keybindings_editor_of(l.window); e != nil do l.run(e, l.data)
		free(l, heap())
	})
}

@(private = "file")
reload :: proc(e: ^Keybindings_Editor) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	old := e.model
	e.model = keybindings_model_create(w)
	update(e)
	keybindings_model_destroy(old)
}

@(private = "file")
update :: proc(e: ^Keybindings_Editor) {
	if e.model == nil do return
	hits := keybindings_search(e.model, suggest_input_value(e.search), e.by_precedence)
	next := make([dynamic]^Keybinding_Row, 0, len(hits), heap())
	elements := make([]rawptr, len(hits), context.temp_allocator)
	selected := -1
	for hit, i in hits {
		row := new_clone(Keybinding_Row{hit = hit}, heap())
		row.in_title, row.in_command, row.in_when = clone_matches(hit.in_title), clone_matches(hit.in_command), clone_matches(hit.in_when)
		append(&next, row)
		elements[i] = row
		wanted := e.select_next
		if selected < 0 && wanted.command != "" && hit.entry.command == wanted.command && hit.entry.user_label == wanted.user_label && hit.entry.when_ == wanted.when_ do selected = i
	}
	old := e.rows
	scroll := base_ui.list_get_scroll_top(e.list.list)
	had_focus := base_ui.list_is_dom_focused(e.list.list) || e.when_input != nil
	e.rows = next
	base_ui.list_splice(e.list.list, 0, len(old), elements)
	free_rows(old)
	base_ui.list_set_scroll_top(e.list.list, scroll)
	if selected >= 0 {
		forget_selected(e)
		base_ui.list_set_focus(e.list.list, {selected})
		base_ui.list_set_selection(e.list.list, {selected})
		base_ui.list_reveal(e.list.list, selected)
		if had_focus do base_ui.list_dom_focus(e.list.list)
	}
	wb.sh_show(e.empty, len(hits) == 0)
	wb.sh_show(e.list_element, len(hits) > 0)
	dom.set_attribute(e.search.box.input, "aria-description", plural(len(hits), "keybinding", "keybindings"))
}

@(private = "file")
clone_matches :: proc(list: []base.Match) -> []base.Match {
	if len(list) == 0 do return nil
	out := make([]base.Match, len(list), heap())
	copy(out, list)
	return out
}

@(private = "file")
focused_row :: proc(e: ^Keybindings_Editor) -> ^Keybinding_Row {
	focus := base_ui.list_get_focus(e.list.list)
	return e.rows[focus[0]] if len(focus) > 0 && focus[0] < len(e.rows) else nil
}

@(private = "file")
focus_rows :: proc(e: ^Keybindings_Editor) {
	if len(e.rows) == 0 do return
	if len(base_ui.list_get_focus(e.list.list)) == 0 do base_ui.list_set_focus(e.list.list, {0})
	base_ui.list_dom_focus(e.list.list)
}

// ---------------------------------------------------------------------------------------------------------------------
// Actions

@(private = "file")
edit_of :: proc(x: ^Keybinding_Entry, kind: Keybinding_Edit_Kind) -> Keybinding_Edit {
	return {kind = kind, command = x.command, args = x.args, old_key = x.user_label, old_when = x.when_, is_default = x.source == .Default, key = x.user_label, when_ = x.when_}
}

@(private = "file")
write :: proc(e: ^Keybindings_Editor, edit: Keybinding_Edit) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	select_later(e, edit.command, edit.key, edit.when_)
	base.promise_release(keybinding_edit(w, edit))
}

// Asks for keys. `add` leaves the ones that are there.
@(private = "file")
change_keys :: proc(e: ^Keybindings_Editor, row: ^Keybinding_Row, add: bool) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	base_ui.list_dom_focus(e.list.list)
	define_keybinding(w, e.element, row.entry.command, new_clone(Pending_Entry{entry = clone_entry(row.entry), add = add}, heap()), proc(data: rawptr, w: ^wb.Workbench, keys: string, ok: bool) {
		p := (^Pending_Entry)(data)
		defer free_pending(p)
		if !ok do return
		edit := edit_of(&p.entry, .Add if p.add || p.entry.user_label == "" else .Change)
		edit.key = keys
		if edit.kind == .Change && keys == p.entry.user_label do return
		if e := keybindings_editor_of(w.id); e != nil do write(e, edit)
		else do base.promise_release(keybinding_edit(w, edit))
	})
}

@(private = "file")
Pending_Entry :: struct {
	entry: Keybinding_Entry, // strings and arguments are owned
	add:   bool,
}

@(private = "file")
clone_entry :: proc(x: ^Keybinding_Entry) -> Keybinding_Entry {
	out := x^
	out.keybinding = nil
	out.command, out.title = strings.clone(x.command, heap()), strings.clone(x.title, heap())
	out.label, out.aria_label = strings.clone(x.label, heap()), strings.clone(x.aria_label, heap())
	out.user_label, out.when_ = strings.clone(x.user_label, heap()), strings.clone(x.when_, heap())
	out.args = base.js_value_clone(x.args, heap())
	return out
}

@(private = "file")
free_pending :: proc(p: ^Pending_Entry) {
	x := p.entry
	for s in ([?]string{x.command, x.title, x.label, x.aria_label, x.user_label, x.when_}) do delete(s, heap())
	base.js_value_destroy(x.args, heap())
	free(p, heap())
}

@(private = "file")
remove_row :: proc(e: ^Keybindings_Editor, row: ^Keybinding_Row) {
	if row.entry.user_label == "" do return
	write(e, edit_of(row.entry, .Remove))
}

@(private = "file")
edit_when :: proc(e: ^Keybindings_Editor, row: ^Keybinding_Row) {
	if row.entry.user_label == "" do return
	for r, i in e.rows do if r == row {
		r.is_editing = true
		element := rawptr(r)
		base_ui.list_splice(e.list.list, i, 1, {element}) // draws the row again
		base_ui.list_set_focus(e.list.list, {i})
		if e.when_input != nil {
			base_ui.input_box_focus(e.when_input.box)
			base_ui.input_box_select(e.when_input.box)
		}
		return
	}
}

@(private = "file")
stop_when :: proc(e: ^Keybindings_Editor) {
	later(e, proc(e: ^Keybindings_Editor, _: rawptr) {
		for r, i in e.rows do if r.is_editing {
			r.is_editing = false
			base_ui.list_splice(e.list.list, i, 1, {rawptr(r)})
			base_ui.list_set_focus(e.list.list, {i})
			base_ui.list_dom_focus(e.list.list)
		}
	}, nil)
}

@(private = "file")
show_when_input :: proc(c: ^Row_Cells, cell: ^dom.Element) {
	w := wb.application_get_window(c.editor.window)
	if w == nil do return
	c.when_input = suggest_input_create(w, cell, {
		placeholder = "Type when context. Press Enter to confirm or Escape to cancel.", aria_label = "Type when context. Press Enter to confirm or Escape to cancel.",
		input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES,
		validation = {nil, proc(_: rawptr, value: string) -> Maybe(base_ui.Input_Message) {
			text := strings.trim_space(value)
			if text == "" do return nil
			for problem in platform.validate_when_clause(text, context.temp_allocator) do return base_ui.Input_Message{content = problem.error_message, type = .Warning}
			return nil
		}},
	}, {nil, provide_when_words}, c)
	c.editor.when_input = c.when_input
	suggest_input_set_value(c.when_input, c.row.entry.when_)
	c.when_input.on_enter = proc(data: rawptr) {
		c := (^Row_Cells)(data)
		if c.row == nil || c.when_input == nil do return
		text := strings.trim_space(suggest_input_value(c.when_input))
		if _, invalid := base_ui.input_box_validate(c.when_input.box); invalid do return // the message shows
		if text != c.row.entry.when_ {
			edit := edit_of(c.row.entry, .Change)
			edit.when_ = text
			write(c.editor, edit)
		}
		stop_when(c.editor)
	}
	c.when_input.on_escape = proc(data: rawptr) -> bool {
		stop_when((^Row_Cells)(data).editor)
		return true
	}
}

@(private)
provide_when_words :: proc(_: rawptr, before: string) -> (list: []Suggestion, start: int) {
	start_, operators := context_key_proposals(before)
	out := make([dynamic]Suggestion, context.temp_allocator)
	if operators do for o in WHEN_OPERATORS do append(&out, Suggestion{o[0], o[1], joined(o[0], " ")})
	else do for info in platform.raw_context_key_all() do append(&out, Suggestion{info.key, info.description if info.description != "" else info.type, info.key})
	return out[:], start_
}

@(private = "file")
on_list_key :: proc(data: rawptr, ev: ^dom.Event) {
	e := (^Keybindings_Editor)(data)
	if ev.default_prevented || !base_ui.list_is_dom_focused(e.list.list) do return
	row := focused_row(e)
	command := ev.meta_key if base.IS_MACINTOSH else ev.ctrl_key
	switch {
	case row == nil: return
	case ev.key == "Enter" && !command && !ev.shift_key && !ev.alt_key: change_keys(e, row, false)
	case ev.key == "Enter" && ev.shift_key && !command: change_keys(e, row, true)
	case ev.key == "Delete" || ev.key == "Backspace" && command: remove_row(e, row)
	case ev.key == "c" && command: copy_row(e, row)
	case ev.key == "F2": edit_when(e, row)
	case ev.key == "Escape": base_ui.input_box_focus(e.search.box)
	case: return
	}
	base_ui.event_helper_stop(ev, true)
}

// Everywhere in the editor: find, record keys, sort by precedence.
@(private = "file")
on_editor_key :: proc(data: rawptr, ev: ^dom.Event) {
	e := (^Keybindings_Editor)(data)
	if ev.default_prevented || e.is_recording do return
	command := ev.meta_key if base.IS_MACINTOSH else ev.ctrl_key
	switch {
	case command && !ev.shift_key && !ev.alt_key && ev.key == "f":
		base_ui.input_box_focus(e.search.box)
		base_ui.input_box_select(e.search.box)
	case ev.alt_key && !ev.shift_key && command == base.IS_MACINTOSH && ev.code == "KeyK": keybindings_set_recording(e, true)
	case ev.alt_key && !ev.shift_key && command == base.IS_MACINTOSH && ev.code == "KeyP": keybindings_toggle_sort(e)
	case: return
	}
	base_ui.event_helper_stop(ev, true)
}

@(private = "file")
row_json :: proc(x: ^Keybinding_Entry) -> string {
	o := base.js_object_create(context.temp_allocator)
	base.js_object_set(o, "key", x.user_label)
	base.js_object_set(o, "command", x.command)
	if x.when_ != "" do base.js_object_set(o, "when", x.when_)
	if x.args != nil do base.js_object_set(o, "args", base.js_value_clone(x.args, context.temp_allocator))
	return base.json_to_formatted_string(o, {tab_size = 2, insert_spaces = true}, context.temp_allocator)
}

@(private = "file")
copy_row :: proc(e: ^Keybindings_Editor, row: ^Keybinding_Row) {
	if w := wb.application_get_window(e.window); w != nil do copy_text(w, row_json(row.entry))
}

@(private = "file")
show_row_menu :: proc(e: ^Keybindings_Editor, row: ^Keybinding_Row, anchor: base_ui.Context_Menu_Anchor) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	// The rows may be replaced while the menu is open, so the entry is a copy
	p := new_clone(Pending_Entry{entry = clone_entry(row.entry)}, heap())
	find :: proc(data: rawptr, w: ^wb.Workbench) -> (e: ^Keybindings_Editor, row: ^Keybinding_Row) {
		x := &(^Pending_Entry)(data).entry
		e = keybindings_editor_of(w.id)
		if e == nil do return
		for r in e.rows do if r.entry.command == x.command && r.entry.user_label == x.user_label && r.entry.when_ == x.when_ && r.entry.source == x.source do return e, r
		return
	}
	has_keys := row.entry.user_label != ""
	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	append(&entries, Menu_Entry{label = "Copy", run = proc(data: rawptr, w: ^wb.Workbench) {copy_text(w, row_json(&(^Pending_Entry)(data).entry))}})
	append(&entries, Menu_Entry{label = "Copy Command ID", run = proc(data: rawptr, w: ^wb.Workbench) {copy_text(w, (^Pending_Entry)(data).entry.command)}})
	append(&entries, Menu_Entry{label = "Copy Command Title", disabled = row.entry.title == "", run = proc(data: rawptr, w: ^wb.Workbench) {copy_text(w, (^Pending_Entry)(data).entry.title)}})
	append(&entries, Menu_Entry{})
	if has_keys do append(&entries, Menu_Entry{label = "Change Keybinding...", run = proc(data: rawptr, w: ^wb.Workbench) {if e, r := find(data, w); r != nil do change_keys(e, r, false)}})
	append(&entries, Menu_Entry{label = "Add Keybinding...", run = proc(data: rawptr, w: ^wb.Workbench) {if e, r := find(data, w); r != nil do change_keys(e, r, true)}})
	append(&entries, Menu_Entry{label = "Remove Keybinding", disabled = !has_keys, run = proc(data: rawptr, w: ^wb.Workbench) {if e, r := find(data, w); r != nil do remove_row(e, r)}})
	append(&entries, Menu_Entry{label = "Reset Keybinding", disabled = row.entry.source != .User, run = proc(data: rawptr, w: ^wb.Workbench) {if e, r := find(data, w); r != nil do write(e, edit_of(r.entry, .Reset))}})
	append(&entries, Menu_Entry{})
	append(&entries, Menu_Entry{label = "Change When Expression", disabled = !has_keys, run = proc(data: rawptr, w: ^wb.Workbench) {if e, r := find(data, w); r != nil do edit_when(e, r)}})
	append(&entries, Menu_Entry{})
	append(&entries, Menu_Entry{label = "Show Same Keybindings", disabled = !has_keys, run = proc(data: rawptr, w: ^wb.Workbench) {
		if e := keybindings_editor_of(w.id); e != nil do keybindings_search_for(e, joined("\"", (^Pending_Entry)(data).entry.user_label, "\""))
	}})
	show_menu(w, anchor, entries[:], p, proc(data: rawptr) {free_pending((^Pending_Entry)(data))})
}
