// The settings editor. Behaviour follows vscode/src/vs/workbench/contrib/preferences/browser/{settingsEditor2,tocTree,settingsWidgets}.ts
// (MIT); written for Hypercode.
package wb_settings

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

SETTINGS_INPUT :: "workbench.input.settings2"
SETTINGS_PANE :: "workbench.editor.settings2"

@(private = "file")
TOC_WIDTH :: 200
@(private = "file")
NARROW :: 600 // without the table of contents below this width

// ---------------------------------------------------------------------------------------------------------------------
// The input: nothing but its identity. What to show comes with settings_open.

@(private = "file")
settings_input_procs := wb.Editor_Input_Procs {
	get_name = proc(_: ^wb.Editor_Input, allocator := context.allocator) -> string {return strings.clone("Settings", allocator)},
	get_icon = proc(_: ^wb.Editor_Input) -> base.Theme_Icon {return base.CODICON_SETTINGS_GEAR},
	matches = proc(input, other: ^wb.Editor_Input) -> bool {return other != nil && input.type_id == other.type_id},
	destroy = proc(input: ^wb.Editor_Input) {free(input, heap())},
}

@(private)
settings_input_create :: proc() -> ^wb.Editor_Input {
	input := new(wb.Editor_Input, heap())
	wb.editor_input_init(input, SETTINGS_INPUT, &settings_input_procs, {.Readonly, .Singleton})
	return input
}

// ---------------------------------------------------------------------------------------------------------------------

Settings_Row_Kind :: enum u8 {
	Title,
	Setting,
	Message,
}

Settings_Row :: struct {
	kind:   Settings_Row_Kind,
	item:   ^Setting_Item,
	group:  int, // of the model; -1 = none
	text:   string, // of a message; a constant
	height: f64, // measured; 0 = not yet
}

@(private)
Toc_Row :: struct {
	group: int,
	count: int,
	has_children, is_open: bool,
}

@(private)
Settings_Editor :: struct {
	using pane:      wb.Editor_Pane, // first
	window:          int,
	model:           ^Settings_Model,
	search:          ^Suggest_Input,
	count:           ^dom.Element,
	banner:          ^dom.Element,
	banner_text:     ^dom.Element,
	header:          ^dom.Element,
	tabs:            [Scope_Kind]^dom.Element,
	body:            ^dom.Element,
	toc_element:     ^dom.Element,
	list_element:    ^dom.Element,
	toc:             ^platform_ui.Workbench_List,
	list:            ^platform_ui.Workbench_List,
	rows:            [dynamic]^Settings_Row,
	toc_rows:        [dynamic]^Toc_Row,
	open_groups:     map[string]bool, // ids, owned
	live:            [dynamic]^Row_View, // the rows on the screen
	scope:           Scope_Kind,
	folder:          base.Uri, // owned, for .Folder
	query:           Settings_Query, // temp; only valid inside of one update
	language:        string, // owned: of @lang:
	is_searching:    bool,
	search_group:    string, // owned: the group whose results show; "" = all
	restricted:      []string, // owned: settings that are ignored until the user trusts the folder
	search_timer:    base.Timer,
	refresh_timer:   base.Timer,
	revealing:       bool,
	width, height:   f64,
	store:           base.Disposable_Store,
}

@(private)
editors: [dynamic]^Settings_Editor // all open ones, to find the one of a window

@(private)
settings_editor_of :: proc(window: int) -> ^Settings_Editor {
	for e in editors do if e.window == window do return e
	return nil
}

@(private)
Settings_Request :: struct {
	scope:     Scope_Kind,
	folder:    base.Uri,
	has_scope: bool,
	query:     string,
	has_query: bool,
}

// Opens the settings editor, or the file when the setting workbench.settings.editor says so.
settings_open :: proc(w: ^wb.Workbench, request := Settings_Request{}, force_editor := false) {
	if !force_editor && wb.sh_string(w, "workbench.settings.editor", "ui") == "json" {
		open_settings_file(w, {request.scope, request.folder})
		return
	}
	Opening :: struct {
		window:  int,
		request: Settings_Request,
	}
	o := new_clone(Opening{w.id, request}, heap())
	o.request.folder = base.uri_clone(request.folder, heap())
	o.request.query = strings.clone(request.query, heap())
	input := settings_input_create()
	defer wb.editor_input_release(input)
	p := w.editors.open_input(w.editors.data, input, {pinned = true, reveal_if_opened = true}, .Active_Group)
	defer if p != nil do base.promise_release(p)
	end :: proc(data: rawptr) {
		o := (^Opening)(data)
		base.uri_destroy(o.request.folder, heap())
		delete(o.request.query, heap())
		free(o, heap())
	}
	if p == nil {
		end(o)
		return
	}
	_ = wb.sh_then(p, o, proc(data: rawptr, pane: ^wb.Editor_Pane, err: base.Error) {
		o := (^Opening)(data)
		w := wb.application_get_window(o.window)
		if w == nil do return
		if err != nil {
			wb.sh_report(w, err)
			return
		}
		e := settings_editor_of(o.window)
		if pane != nil && pane.procs == &settings_pane_procs do e = (^Settings_Editor)(pane)
		if e == nil do return
		if o.request.has_scope do set_scope(e, o.request.scope, o.request.folder)
		if o.request.has_query {
			suggest_input_set_value(e.search, o.request.query)
			update_rows(e)
		}
		base_ui.input_box_focus(e.search.box)
	}, end)
}

// ---------------------------------------------------------------------------------------------------------------------
// The pane

@(private = "file")
settings_pane_procs := wb.Editor_Pane_Procs {
	set_input = proc(pane: ^wb.Editor_Pane, _: ^wb.Editor_Input, _: ^platform.Text_Editor_Options, _: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		update_rows((^Settings_Editor)(pane))
		return base.promise_resolved(struct{}{})
	},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		e := (^Settings_Editor)(pane)
		e.width, e.height = width, height
		layout(e)
	},
	focus = proc(pane: ^wb.Editor_Pane) {
		e := (^Settings_Editor)(pane)
		base_ui.input_box_focus(e.search.box)
	},
	get_view_state = proc(pane: ^wb.Editor_Pane) -> base.Js_Value {
		e := (^Settings_Editor)(pane)
		o := base.js_object_create(heap())
		base.js_object_set(o, "query", base.js_string(suggest_input_value(e.search), heap()))
		base.js_object_set(o, "scope", f64(e.scope))
		if e.scope == .Folder do base.js_object_set(o, "folder", base.js_string(base.uri_to_string(e.folder, allocator = context.temp_allocator), heap()))
		base.js_object_set(o, "scroll", base_ui.list_get_scroll_top(e.list.list))
		return o
	},
	restore_view_state = proc(pane: ^wb.Editor_Pane, state: base.Js_Value) {
		e := (^Settings_Editor)(pane)
		o, ok := state.(^base.Js_Object)
		if !ok do return
		scope := Scope_Kind(clamp(int(wb.sh_json_number(o, "scope")), 0, len(Scope_Kind) - 1))
		folder: base.Uri
		if text := wb.sh_text(base.js_object_get(o, "folder")); text != "" do folder, _ = base.uri_parse(text, allocator = context.temp_allocator)
		if scope == .Folder && !is_open_folder(e, folder) do scope = .User
		set_scope(e, scope, folder)
		if query := wb.sh_text(base.js_object_get(o, "query")); query != "" do suggest_input_set_value(e.search, query)
		update_rows(e)
		base_ui.list_set_scroll_top(e.list.list, wb.sh_json_number(o, "scroll"))
	},
	destroy = proc(pane: ^wb.Editor_Pane) {
		e := (^Settings_Editor)(pane)
		for other, i in editors do if other == e {
			unordered_remove(&editors, i)
			break
		}
		wb.sh_clear_timer(&e.search_timer)
		wb.sh_clear_timer(&e.refresh_timer)
		base.store_destroy(&e.store)
		suggest_input_destroy(e.search)
		platform_ui.workbench_list_destroy(e.list)
		platform_ui.workbench_list_destroy(e.toc)
		for r in e.rows do free(r, heap())
		for r in e.toc_rows do free(r, heap())
		delete(e.rows)
		delete(e.toc_rows)
		delete(e.live)
		for id in e.open_groups do delete(id, heap())
		delete(e.open_groups)
		settings_model_destroy(e.model)
		base.uri_destroy(e.folder, heap())
		delete(e.language, heap())
		delete(e.search_group, heap())
		free_strings(e.restricted)
		base.emitter_destroy(&e.on_did_change_selection)
		base.emitter_destroy(&e.on_did_change_control)
		base.emitter_destroy(&e.on_did_focus)
		wb.sh_release(&e.element)
		wb.sh_free_later(e)
	},
}

@(private)
free_strings :: proc(list: []string) {
	for s in list do delete(s, heap())
	delete(list, heap())
}

@(private)
clone_strings :: proc(list: []string) -> []string {
	out := make([]string, len(list), heap())
	for s, i in list do out[i] = strings.clone(s, heap())
	return out
}

@(private)
settings_pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	e := new(Settings_Editor, heap())
	e.window, e.procs = w.id, &settings_pane_procs
	e.minimum_width, e.minimum_height = 375, 200
	e.store.items.allocator = heap()
	e.rows.allocator, e.toc_rows.allocator, e.live.allocator = heap(), heap(), heap()
	e.open_groups = make(map[string]bool, heap())
	if editors == nil do editors = make([dynamic]^Settings_Editor, heap())
	append(&editors, e)
	e.model = settings_model_create()
	e.restricted = clone_strings(wb.workspace_restricted_settings(w, context.temp_allocator))

	e.element = wb.sh_element(w.doc, "settings-editor")
	dom.set_attribute(e.element, "tabindex", "-1")
	create_header(e, w)
	e.body = wb.sh_append(e.element, "settings-body")
	e.toc_element = wb.sh_append(e.body, "settings-toc")
	e.list_element = wb.sh_append(e.body, "settings-list")
	create_toc(e, w)
	create_list(e, w)

	wb.sh_listen(&e.store, e.element, .Focusin, e, proc(data: rawptr, _: ^dom.Event) {base.fire(&(^Settings_Editor)(data).on_did_focus, struct{}{})})
	wb.sh_listen(&e.store, e.element, .Key_Down, e, on_editor_key)
	r := platform.get_configuration_registry()
	base.store_add(&e.store, base.subscribe(&r.on_did_update_configuration, e, proc(data: rawptr, _: platform.Configuration_Registry_Update) {
		e := (^Settings_Editor)(data)
		wb.sh_clear_timer(&e.refresh_timer)
		e.refresh_timer = base.set_timeout(50, e, proc(data: rawptr) {
			e := (^Settings_Editor)(data)
			e.refresh_timer = 0
			rebuild_model(e)
		})
	}))
	base.store_add(&e.store, base.subscribe(&w.services.configuration.on_did_change_configuration, e, proc(data: rawptr, _: ^platform.Configuration_Change_Event) {
		values_changed((^Settings_Editor)(data))
	}))
	base.store_add(&e.store, base.subscribe(&w.trust.management.on_did_change_trust, e, proc(data: rawptr, _: bool) {values_changed((^Settings_Editor)(data))}))
	base.store_add(&e.store, base.subscribe(&w.workspace_info.service.on_did_change_workspace_folders, e, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		e := (^Settings_Editor)(data)
		if e.scope == .Folder && !is_open_folder(e, e.folder) do set_scope(e, .User, {})
		show_scope(e)
		values_changed(e)
	}))
	show_scope(e)
	return e
}

@(private = "file")
create_header :: proc(e: ^Settings_Editor, w: ^wb.Workbench) {
	e.header = wb.sh_append(e.element, "settings-header")
	line := wb.sh_append(e.header, "settings-search")
	e.search = suggest_input_create(w, line, {placeholder = "Search settings", aria_label = "Search settings", input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES}, {e, provide_filters}, e)
	base_ui.input_box_set_padding_right(e.search.box, 120)
	e.search.on_change = proc(data: rawptr, _: string) {
		e := (^Settings_Editor)(data)
		wb.sh_clear_timer(&e.search_timer)
		e.search_timer = base.set_timeout(200, e, proc(data: rawptr) {
			e := (^Settings_Editor)(data)
			e.search_timer = 0
			update_rows(e)
		})
	}
	e.search.on_enter = proc(data: rawptr) {
		e := (^Settings_Editor)(data)
		wb.sh_clear_timer(&e.search_timer)
		update_rows(e)
	}
	e.search.on_escape = proc(data: rawptr) -> bool {
		e := (^Settings_Editor)(data)
		if suggest_input_value(e.search) == "" do return false
		clear_search(e)
		return true
	}
	e.search.on_down = proc(data: rawptr) {focus_list((^Settings_Editor)(data))}
	e.count = wb.sh_append(line, "settings-count")
	dom.set_attribute(e.count, "aria-live", "polite")
	actions := wb.sh_append(line, "settings-search-actions")
	icon_button(actions, base.CODICON_FILTER, "Filter Settings", e, proc(data: rawptr, ev: ^dom.Event) {show_filter_menu((^Settings_Editor)(data), ev.current_target)})
	icon_button(actions, base.CODICON_CLEAR_ALL, "Clear Settings Search Input", e, proc(data: rawptr, _: ^dom.Event) {
		e := (^Settings_Editor)(data)
		clear_search(e)
		base_ui.input_box_focus(e.search.box)
	})

	e.banner = wb.sh_append(e.header, "settings-banner")
	wb.sh_icon(e.banner, base.CODICON_SHIELD)
	e.banner_text = wb.sh_append(e.banner, "settings-banner-text")
	link(e.banner, "Show Them", e, proc(data: rawptr, _: ^dom.Event) {
		e := (^Settings_Editor)(data)
		set_scope(e, .Workspace, {})
		suggest_input_set_value(e.search, joined("@tag:", TRUST_TAG))
		update_rows(e)
	})
	link(e.banner, "Manage Workspace Trust", e, proc(data: rawptr, _: ^dom.Event) {
		if w := wb.application_get_window((^Settings_Editor)(data).window); w != nil do run_command(w, "workbench.trust.manage")
	})

	tabs := wb.sh_append(e.header, "settings-tabs")
	dom.set_attribute(tabs, "role", "tablist")
	names := [Scope_Kind]string{.User = "User", .Workspace = "Workspace", .Folder = "Folder"}
	for kind in Scope_Kind {
		tab := text_element(tabs, "settings-tab", names[kind])
		dom.set_attribute(tab, "role", "tab")
		dom.set_attribute(tab, "tabindex", "0")
		e.tabs[kind] = tab
	}
	wb.sh_listen(&e.store, e.tabs[.User], .Click, e, proc(data: rawptr, _: ^dom.Event) {change_scope((^Settings_Editor)(data), .User, {})})
	wb.sh_listen(&e.store, e.tabs[.Workspace], .Click, e, proc(data: rawptr, _: ^dom.Event) {change_scope((^Settings_Editor)(data), .Workspace, {})})
	wb.sh_listen(&e.store, e.tabs[.Folder], .Click, e, proc(data: rawptr, ev: ^dom.Event) {choose_folder((^Settings_Editor)(data), ev.current_target)})
	wb.sh_listen(&e.store, tabs, .Key_Down, nil, proc(_: rawptr, ev: ^dom.Event) {
		if ev.key != "Enter" && ev.key != " " do return
		if ev.target == nil || !dom.has_class(ev.target, "settings-tab") do return
		base_ui.event_helper_stop(ev, true)
		dom.click(ev.target)
	})
	wb.sh_append(tabs, "settings-tabs-space")
	icon_button(tabs, base.CODICON_GO_TO_FILE, "Open Settings (JSON)", e, proc(data: rawptr, _: ^dom.Event) {
		e := (^Settings_Editor)(data)
		if w := wb.application_get_window(e.window); w != nil do open_settings_file(w, {e.scope, e.folder})
	})
}

@(private)
link :: proc(parent: ^dom.Node, text: string, data: rawptr, run: proc(data: rawptr, e: ^dom.Event), classes := "settings-link") -> ^dom.Element {
	el := text_element(parent, classes, text, "span")
	dom.set_attribute(el, "role", "button")
	dom.set_attribute(el, "tabindex", "0")
	_ = dom.add_listener(el, .Click, data, run)
	_ = dom.add_listener(el, .Key_Down, nil, proc(_: rawptr, e: ^dom.Event) {
		if e.key != "Enter" && e.key != " " do return
		base_ui.event_helper_stop(e, true)
		dom.click(e.current_target)
	})
	return el
}

@(private)
run_command :: proc(w: ^wb.Workbench, id: string, args: ..any) {wb.run_command_by_id(w, id, ..args)}

@(private = "file")
on_editor_key :: proc(data: rawptr, ev: ^dom.Event) {
	e := (^Settings_Editor)(data)
	if ev.default_prevented do return
	switch {
	case ev.key == "f" && ev.meta_key && !ev.shift_key && !ev.alt_key:
		base_ui.input_box_focus(e.search.box)
		base_ui.input_box_select(e.search.box)
	case ev.key == "Escape" && !base_ui.input_box_has_focus(e.search.box):
		// Out of a control: back to the row, then to the search
		if base_ui.list_is_dom_focused(e.list.list) do base_ui.input_box_focus(e.search.box)
		else do base_ui.list_dom_focus(e.list.list)
	case: return
	}
	base_ui.event_helper_stop(ev, true)
}

@(private = "file")
clear_search :: proc(e: ^Settings_Editor) {
	wb.sh_clear_timer(&e.search_timer)
	suggest_input_set_value(e.search, "")
	update_rows(e)
}

@(private)
search_for :: proc(e: ^Settings_Editor, query: string) {
	suggest_input_set_value(e.search, query)
	update_rows(e)
	base_ui.list_set_scroll_top(e.list.list, 0)
}

@(private = "file")
show_filter_menu :: proc(e: ^Settings_Editor, anchor: ^dom.Element) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	add :: proc(data: rawptr, text: string) {
		e := settings_editor_of(int(uintptr(data)))
		if e == nil do return
		old := strings.trim_space(suggest_input_value(e.search))
		if strings.contains(old, text) do return
		suggest_input_set_value(e.search, joined(text, " ", old) if strings.has_prefix(text, "@modified") else joined(old, "" if old == "" else " ", text))
		update_rows(e)
		base_ui.input_box_focus(e.search.box)
		if strings.has_suffix(text, ":") do suggest_input_update(e.search)
	}
	show_menu(w, anchor, {
		{label = "Modified", run = proc(data: rawptr, _: ^wb.Workbench) {add(data, "@modified")}},
		{},
		{label = "Setting ID...", run = proc(data: rawptr, _: ^wb.Workbench) {add(data, "@id:")}},
		{label = "Feature...", run = proc(data: rawptr, _: ^wb.Workbench) {add(data, "@feature:")}},
		{label = "Language...", run = proc(data: rawptr, _: ^wb.Workbench) {add(data, "@lang:")}},
		{label = "Tag...", run = proc(data: rawptr, _: ^wb.Workbench) {add(data, "@tag:")}},
		{},
		{label = "Requires a Trusted Folder", run = proc(data: rawptr, _: ^wb.Workbench) {add(data, "@tag:requireTrustedWorkspace")}},
	}, rawptr(uintptr(e.window)))
}

// Suggestions behind "@".
@(private = "file")
provide_filters :: proc(data: rawptr, before: string) -> (list: []Suggestion, start: int) {
	e := (^Settings_Editor)(data)
	w := wb.application_get_window(e.window)
	start = strings.last_index_byte(before, ' ') + 1
	word := before[start:]
	if w == nil || !strings.has_prefix(word, "@") do return
	out := make([dynamic]Suggestion, context.temp_allocator)
	colon := strings.index_byte(word, ':')
	if colon < 0 {
		append(&out, Suggestion{"@modified", "Settings that were changed", "@modified "})
		append(&out, Suggestion{"@lang:", "Settings of a language", "@lang:"}, Suggestion{"@id:", "Settings by their ID", "@id:"})
		append(&out, Suggestion{"@feature:", "Settings of a part of the application", "@feature:"}, Suggestion{"@tag:", "Settings with a tag", "@tag:"})
		return out[:], start
	}
	start += colon + 1
	switch word[:colon + 1] {
	case "@lang:": for l in sorted_languages(w) do append(&out, Suggestion{l.language_id, l.language_name, joined(l.language_id, " ")})
	case "@id:": for item in e.model.items do append(&out, Suggestion{item.key, "", joined(item.key, " ")})
	case "@feature:": for g in e.model.groups do if strings.has_prefix(g.id, "features/") do append(&out, Suggestion{g.id[len("features/"):], g.label, joined(g.id[len("features/"):], " ")})
	case "@tag:":
		append(&out, Suggestion{TRUST_TAG, "Ignored until the folder is trusted", TRUST_TAG + " "})
		seen := make(map[string]bool, context.temp_allocator)
		for item in e.model.items do for tag in item.schema.tags do if tag not_in seen {
			seen[tag] = true
			append(&out, Suggestion{tag, "", joined(tag, " ")})
		}
	}
	return out[:], start
}

// ---------------------------------------------------------------------------------------------------------------------
// Scopes

@(private = "file")
is_open_folder :: proc(e: ^Settings_Editor, folder: base.Uri) -> bool {
	w := wb.application_get_window(e.window)
	if w == nil do return false
	for f in w.workspace.folders do if base.resources_is_equal(f.uri, folder) do return true
	return false
}

@(private)
scope_of :: proc(e: ^Settings_Editor) -> Setting_Scope {return {e.scope, e.folder}}

@(private)
set_scope :: proc(e: ^Settings_Editor, scope: Scope_Kind, folder: base.Uri) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	kind := scope
	if kind != .User && wb.workbench_state(w) == .Empty do kind = .User
	if kind == .Folder && wb.workbench_state(w) != .Workspace do kind = .Workspace
	copied := base.uri_clone(folder, heap())
	base.uri_destroy(e.folder, heap())
	e.scope, e.folder = kind, copied
	show_scope(e)
}

@(private)
change_scope :: proc(e: ^Settings_Editor, scope: Scope_Kind, folder: base.Uri) {
	set_scope(e, scope, folder)
	update_rows(e)
}

@(private = "file")
show_scope :: proc(e: ^Settings_Editor) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	state := wb.workbench_state(w)
	wb.sh_show(e.tabs[.Workspace], state != .Empty)
	wb.sh_show(e.tabs[.Folder], state == .Workspace && len(w.workspace.folders) > 0)
	name := "Folder"
	if e.scope == .Folder do for f in w.workspace.folders do if base.resources_is_equal(f.uri, e.folder) do name = f.name
	dom.set_text_utf8(e.tabs[.Folder], joined(name, " ▾"))
	for tab, kind in e.tabs {
		dom.toggle_class(tab, "active", kind == e.scope)
		dom.set_attribute(tab, "aria-selected", "true" if kind == e.scope else "false")
	}
}

@(private = "file")
choose_folder :: proc(e: ^Settings_Editor, anchor: ^dom.Element) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	if len(w.workspace.folders) == 1 {
		change_scope(e, .Folder, w.workspace.folders[0].uri)
		return
	}
	ask_for_folder(w, rawptr(uintptr(e.window)), proc(data: rawptr, _: ^wb.Workbench, folder: base.Uri) {
		if e := settings_editor_of(int(uintptr(data))); e != nil do change_scope(e, .Folder, folder)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The lists

@(private = "file")
create_toc :: proc(e: ^Settings_Editor, w: ^wb.Workbench) {
	Template :: struct {
		row, arrow, label, count: ^dom.Element,
	}
	identity_provider_1 := base_ui.List_Identity_Provider{data = e, get_id = proc(data: rawptr, element: rawptr) -> string {return (^Settings_Editor)(data).model.groups[(^Toc_Row)(element).group].id}}
	keyboard_navigation_label_provider_2 := base_ui.List_Keyboard_Navigation_Label_Provider{e, proc(data: rawptr, element: rawptr) -> (string, bool) {
		return (^Settings_Editor)(data).model.groups[(^Toc_Row)(element).group].label, true
	}}
	accessibility_provider_3 := base_ui.List_Accessibility_Provider{
		view = {data = e},
		get_aria_label = proc(data: rawptr, element: rawptr) -> base_ui.List_Aria_Label {
			e, row := (^Settings_Editor)(data), (^Toc_Row)(element)
			if e.is_searching do return fmt.tprintf("%s, %s", e.model.groups[row.group].label, plural(row.count, "result", "results"))
			return e.model.groups[row.group].label
		},
		get_widget_aria_label = proc(_: rawptr) -> base_ui.List_Aria_Label {return "Settings Table of Contents"},
		get_aria_level = proc(data: rawptr, element: rawptr) -> Maybe(int) {return (^Settings_Editor)(data).model.groups[(^Toc_Row)(element).group].depth + 1},
	}
	e.toc = platform_ui.workbench_list_create(w.services, "SettingsToc", e.toc_element, {
		get_height = proc(_: rawptr, _: rawptr) -> f64 {return 22},
		get_template_id = proc(_: rawptr, _: rawptr) -> string {return "toc"},
	}, {{
		data = e,
		template_id = "toc",
		render_template = proc(_: rawptr, container: ^dom.Element) -> rawptr {
			t := new(Template, heap())
			t.row = wb.sh_append(container, "settings-toc-row")
			t.arrow = wb.sh_icon(t.row, base.CODICON_CHEVRON_RIGHT)
			t.label = wb.sh_append(t.row, "settings-toc-label", "span")
			t.count = wb.sh_append(t.row, "settings-toc-count", "span")
			return t
		},
		render_element = proc(data: rawptr, element: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {
			e, row, t := (^Settings_Editor)(data), (^Toc_Row)(element), (^Template)(template_data)
			g := e.model.groups[row.group]
			dom.toggle_class(t.row, "top", g.depth == 0)
			dom.style_set_px(t.row, .Padding_Left, f64(g.depth) * 12)
			dom.set_class_name(t.arrow, joined("codicon codicon-chevron-", "down" if row.is_open else "right"))
			dom.style_set(t.arrow, .Visibility, "visible" if row.has_children else "hidden")
			dom.set_text_utf8(t.label, g.label)
			dom.set_text_utf8(t.count, fmt.tprintf("(%d)", row.count) if e.is_searching else "")
		},
		dispose_template = proc(_: rawptr, template_data: rawptr) {free(template_data, heap())},
	}}, {
		multiple_selection_support = false,
		context_keys = w.services.context_keys,
		open_on_single_click = true,
		identity_provider = identity_provider_1,
		keyboard_navigation_label_provider = keyboard_navigation_label_provider_2,
		accessibility_provider = accessibility_provider_3,
	})
	base.store_add(&e.store, base.subscribe(&e.toc.on_did_open, e, proc(data: rawptr, ev: platform_ui.List_Open_Event) {
		e := (^Settings_Editor)(data)
		if ev.element != nil do open_group(e, (^Toc_Row)(ev.element))
	}))
	wb.sh_listen(&e.store, e.toc_element, .Key_Down, e, proc(data: rawptr, ev: ^dom.Event) {
		e := (^Settings_Editor)(data)
		focus := base_ui.list_get_focus(e.toc.list)
		if len(focus) == 0 || ev.key != "ArrowRight" && ev.key != "ArrowLeft" do return
		row := e.toc_rows[focus[0]]
		if !row.has_children || row.is_open == (ev.key == "ArrowRight") do return
		base_ui.event_helper_stop(ev, true)
		toggle_group(e, row.group)
	}, true)
}

@(private = "file")
create_list :: proc(e: ^Settings_Editor, w: ^wb.Workbench) {
	identity_provider_4 := base_ui.List_Identity_Provider{data = e, get_id = proc(data: rawptr, element: rawptr) -> string {
		row := (^Settings_Row)(element)
		switch row.kind {
		case .Setting: return row.item.key
		case .Title: return joined("group:", (^Settings_Editor)(data).model.groups[row.group].id)
		case .Message:
		}
		return "message"
	}}
	accessibility_provider_5 := base_ui.List_Accessibility_Provider{
		view = {data = e},
		get_aria_label = proc(data: rawptr, element: rawptr) -> base_ui.List_Aria_Label {
			e, row := (^Settings_Editor)(data), (^Settings_Row)(element)
			switch row.kind {
			case .Title: return e.model.groups[row.group].label
			case .Message: return row.text
			case .Setting: return setting_aria_label(e, row.item)
			}
			return ""
		},
		get_widget_aria_label = proc(_: rawptr) -> base_ui.List_Aria_Label {return "Settings"},
	}
	e.list = platform_ui.workbench_list_create(w.services, "SettingsEditor", e.list_element, {
		data = e,
		get_height = proc(_: rawptr, element: rawptr) -> f64 {
			row := (^Settings_Row)(element)
			if row.height > 0 do return row.height
			return 44 if row.kind == .Title else 90
		},
		get_template_id = proc(_: rawptr, _: rawptr) -> string {return "row"},
		has_dynamic_height = proc(_: rawptr, _: rawptr) -> bool {return true},
		set_dynamic_height = proc(_: rawptr, element: rawptr, height: f64) {(^Settings_Row)(element).height = height},
	}, {{
		data = e, template_id = "row",
		render_template = row_view_create,
		render_element = proc(_: rawptr, element: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {row_view_show((^Row_View)(template_data), (^Settings_Row)(element))},
		dispose_element = proc(_: rawptr, _: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {row_view_clear((^Row_View)(template_data))},
		dispose_template = proc(_: rawptr, template_data: rawptr) {row_view_destroy((^Row_View)(template_data))},
	}}, {
		support_dynamic_heights = true,
		set_row_line_height = false,
		multiple_selection_support = false,
		type_navigation_enabled = false,
		context_keys = w.services.context_keys,
		override_styles = list_styles(),
		identity_provider = identity_provider_4,
		accessibility_provider = accessibility_provider_5,
	})
	base.store_add(&e.store, base.subscribe(base_ui.list_view_on_did_scroll(e.list.list.view), e, proc(data: rawptr, _: base.Scroll_Event) {follow_scroll((^Settings_Editor)(data))}))
	wb.sh_listen(&e.store, e.list_element, .Key_Down, e, proc(data: rawptr, ev: ^dom.Event) {
		e := (^Settings_Editor)(data)
		// Enter on a row goes into its control
		if !base_ui.list_is_dom_focused(e.list.list) || ev.key != "Enter" && ev.key != " " do return
		focus := base_ui.list_get_focus(e.list.list)
		if len(focus) == 0 do return
		for v in e.live do if v.row == e.rows[focus[0]] {
			base_ui.event_helper_stop(ev, true)
			if v.first_control != nil do dom.focus(v.first_control)
			return
		}
	}, true)
}

// Rows of settings show no selection.
@(private)
list_styles :: proc() -> base_ui.List_Styles {
	s := platform_ui.DEFAULT_LIST_STYLES
	s.list_active_selection_background = "transparent"
	s.list_active_selection_foreground = "var(--vscode-foreground)"
	s.list_focus_and_selection_background = "transparent"
	s.list_focus_and_selection_foreground = "var(--vscode-foreground)"
	s.list_focus_background = "var(--vscode-settings-focusedRowBackground, transparent)"
	s.list_focus_foreground = "var(--vscode-foreground)"
	s.list_hover_background = "transparent"
	s.list_hover_foreground = "var(--vscode-foreground)"
	s.list_inactive_selection_background = "transparent"
	s.list_inactive_selection_foreground = "var(--vscode-foreground)"
	s.list_inactive_focus_background = "transparent"
	return s
}

@(private)
focus_list :: proc(e: ^Settings_Editor) {
	if len(e.rows) == 0 do return
	if len(base_ui.list_get_focus(e.list.list)) == 0 {
		first := clamp(base_ui.list_first_visible_index(e.list.list), 0, len(e.rows) - 1)
		for first < len(e.rows) - 1 && e.rows[first].kind != .Setting do first += 1
		base_ui.list_set_focus(e.list.list, {first})
	}
	base_ui.list_dom_focus(e.list.list)
}

// ---------------------------------------------------------------------------------------------------------------------
// Content

@(private = "file")
rebuild_model :: proc(e: ^Settings_Editor) {
	old := e.model
	e.model = settings_model_create()
	update_rows(e) // no row refers to the old model afterwards
	settings_model_destroy(old)
}

@(private = "file")
is_visible_setting :: proc(e: ^Settings_Editor, w: ^wb.Workbench, item: ^Setting_Item) -> bool {
	return scope_can_hold(w, e.scope, item.schema)
}

@(private)
update_rows :: proc(e: ^Settings_Editor) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	text := suggest_input_value(e.search)
	q := parse_settings_query(text)
	wb.sh_assign(&e.language, q.language)
	was_searching := e.is_searching
	e.is_searching = strings.trim_space(text) != ""
	if !e.is_searching do wb.sh_assign(&e.search_group, "")

	next := make([dynamic]^Settings_Row, heap())
	add :: proc(next: ^[dynamic]^Settings_Row, row: Settings_Row) {append(next, new_clone(row, heap()))}
	counts := make([]int, len(e.model.groups), context.temp_allocator)
	total := 0
	if e.is_searching {
		Hit :: struct {
			item:  ^Setting_Item,
			score: int,
		}
		words := make([dynamic]string, context.temp_allocator)
		for word in strings.fields(q.text, context.temp_allocator) do append(&words, word)
		// "how do I ..." words say nothing, if others do
		if len(words) > 2 {
			kept := make([dynamic]string, context.temp_allocator)
			for word in words do if !slice.contains(EMPTY_WORDS[:], word) do append(&kept, word)
			if len(kept) > 0 do words = kept
		}
		hits := make([dynamic]Hit, context.temp_allocator)
		hidden := false
		for item in e.model.items {
			if !is_visible_setting(e, w, item) {
				if q.text != "" && rank_setting(item, q, words[:]) >= 600 || slice.contains(q.ids[:], item.low_key) do hidden = true
				continue
			}
			state := setting_state(w, scope_of(e), item, e.language, e.restricted)
			if is_deprecated_setting(item) && !state.is_configured && q.text != item.low_key do continue
			if !filter_setting(w, item, q, state, e.model) do continue
			score := rank_setting(item, q, words[:])
			if score > 0 do append(&hits, Hit{item, score})
		}
		if q.text != "" do slice.stable_sort_by(hits[:], proc(a, b: Hit) -> bool {return a.score > b.score})
		for g, i in e.model.groups {
			if g.id == "commonlyUsed" do continue
			for hit in hits do if slice.contains(g.items, hit.item) {
				counts[i] += 1
				if g.parent >= 0 do counts[g.parent] += 1
			}
		}
		total = len(hits)
		chosen := group_index(e, e.search_group)
		if chosen >= 0 && counts[chosen] == 0 {
			chosen = -1
			wb.sh_assign(&e.search_group, "")
		}
		for hit in hits {
			if chosen >= 0 && !in_group(e, chosen, hit.item) do continue
			add(&next, {kind = .Setting, item = hit.item, group = -1})
		}
		if len(next) == 0 {
			message := "No Settings Found"
			if q.modified && q.text == "" do message = "No settings were changed here."
			add(&next, {kind = .Message, text = message, group = -1})
		}
		if hidden do add(&next, {kind = .Message, group = -1, text = USER_ONLY})
	} else {
		for g, i in e.model.groups {
			visible := make([dynamic]^Setting_Item, context.temp_allocator)
			for item in g.items {
				if !is_visible_setting(e, w, item) do continue
				if is_deprecated_setting(item) && !setting_state(w, scope_of(e), item, "", e.restricted).is_configured do continue
				append(&visible, item)
			}
			counts[i] = len(visible)
			if g.parent >= 0 do counts[g.parent] += len(visible)
			if len(visible) == 0 {
				// A title alone, for the groups below
				below := false
				if g.parent < 0 do for child in e.model.groups do if child.parent == i do for item in child.items do if is_visible_setting(e, w, item) do below = true
				if !below do continue
			}
			add(&next, {kind = .Title, group = i})
			for item in visible do add(&next, {kind = .Setting, item = item, group = i})
		}
		if len(next) == 0 do add(&next, {kind = .Message, text = "There are no settings for this scope.", group = -1})
	}

	old_scroll := base_ui.list_get_scroll_top(e.list.list)
	old_rows := e.rows
	e.rows = next
	elements := make([]rawptr, len(next), context.temp_allocator)
	for r, i in next do elements[i] = r
	base_ui.list_splice(e.list.list, 0, len(old_rows), elements)
	for r in old_rows do free(r, heap())
	delete(old_rows)
	base_ui.list_set_scroll_top(e.list.list, 0 if was_searching != e.is_searching || e.is_searching else old_scroll)

	dom.set_text_utf8(e.count, plural(total, "Setting Found", "Settings Found") if e.is_searching && total > 0 else "")
	wb.sh_show(e.count, e.is_searching && total > 0)
	update_toc(e, counts)
	update_banner(e, w)
}

@(private = "file")
USER_ONLY :: "More settings match, but they apply to the whole application, to this machine or to a window. They cannot be changed for this scope: values for them in the files of a folder are ignored."

@(private = "file")
EMPTY_WORDS := [?]string{"how", "do", "i", "to", "the", "a", "an", "of", "in", "is", "can", "my", "for", "with", "when", "and", "or", "change", "set", "setting", "settings"}

@(private = "file")
group_index :: proc(e: ^Settings_Editor, id: string) -> int {
	if id != "" do for g, i in e.model.groups do if g.id == id do return i
	return -1
}

@(private = "file")
in_group :: proc(e: ^Settings_Editor, group: int, item: ^Setting_Item) -> bool {
	for g, i in e.model.groups do if i == group || g.parent == group do if slice.contains(g.items, item) do return true
	return false
}

@(private = "file")
update_toc :: proc(e: ^Settings_Editor, counts: []int) {
	next := make([dynamic]^Toc_Row, heap())
	for g, i in e.model.groups {
		if counts[i] == 0 do continue
		if g.parent >= 0 && !(e.model.groups[g.parent].id in e.open_groups) && !e.is_searching do continue
		has_children := false
		for child, k in e.model.groups do if child.parent == i && counts[k] > 0 do has_children = true
		append(&next, new_clone(Toc_Row{i, counts[i], has_children, has_children && (e.is_searching || g.id in e.open_groups)}, heap()))
	}
	elements := make([]rawptr, len(next), context.temp_allocator)
	for r, i in next do elements[i] = r
	old := e.toc_rows
	e.toc_rows = next
	base_ui.list_splice(e.toc.list, 0, len(old), elements)
	for r in old do free(r, heap())
	delete(old)
	follow_scroll(e)
}

@(private = "file")
toggle_group :: proc(e: ^Settings_Editor, group: int) {
	if e.is_searching do return
	id := e.model.groups[group].id
	if key, open := e.open_groups[id]; open || key {
		old, _ := delete_key(&e.open_groups, id)
		delete(old, heap())
	} else do e.open_groups[strings.clone(id, heap())] = true
	counts := make([]int, len(e.model.groups), context.temp_allocator)
	for r in e.rows do if r.kind == .Setting && r.group >= 0 {
		counts[r.group] += 1
		if parent := e.model.groups[r.group].parent; parent >= 0 do counts[parent] += 1
	}
	update_toc(e, counts)
}

@(private = "file")
open_group :: proc(e: ^Settings_Editor, row: ^Toc_Row) {
	group := row.group
	id := e.model.groups[group].id
	if e.is_searching {
		wb.sh_assign(&e.search_group, "" if e.search_group == id else id)
		update_rows(e)
		return
	}
	target := -1
	for r, i in e.rows do if r.kind == .Title && r.group == group do target = i
	if row.has_children do toggle_group(e, group)
	if target < 0 do return
	e.revealing = true
	base_ui.list_reveal(e.list.list, target, 0)
	base_ui.list_set_focus(e.list.list, {target})
	e.revealing = false
	mark_group(e, group)
}

// The table of contents shows where the list is.
@(private = "file")
follow_scroll :: proc(e: ^Settings_Editor) {
	if e.revealing || e.list == nil || len(e.rows) == 0 do return
	if e.is_searching {
		mark_group(e, group_index(e, e.search_group))
		return
	}
	first := clamp(base_ui.list_first_visible_index(e.list.list), 0, len(e.rows) - 1)
	mark_group(e, e.rows[first].group)
}

@(private = "file")
mark_group :: proc(e: ^Settings_Editor, group: int) {
	index := -1
	for r, i in e.toc_rows do if r.group == group do index = i
	if index < 0 && group >= 0 do for r, i in e.toc_rows do if r.group == e.model.groups[group].parent do index = i
	selection := base_ui.list_get_selection(e.toc.list)
	if index < 0 {
		if len(selection) > 0 do base_ui.list_set_selection(e.toc.list, nil)
		return
	}
	if len(selection) == 1 && selection[0] == index do return
	base_ui.list_set_selection(e.toc.list, {index})
	base_ui.list_reveal(e.toc.list, index)
}

@(private = "file")
update_banner :: proc(e: ^Settings_Editor, w: ^wb.Workbench) {
	show := !wb.workspace_is_trusted(w) && len(e.restricted) > 0
	was := dom.has_class(e.banner, "visible")
	dom.toggle_class(e.banner, "visible", show)
	if show do dom.set_text_utf8(e.banner_text, fmt.tprintf("Restricted Mode: this folder sets %s that could run code. The values are ignored until you trust the folder.", plural(len(e.restricted), "setting", "settings")))
	if show != was do layout(e)
}

// Settings changed on the disk or by a command.
@(private = "file")
values_changed :: proc(e: ^Settings_Editor) {
	w := wb.application_get_window(e.window)
	if w == nil do return
	free_strings(e.restricted)
	e.restricted = clone_strings(wb.workspace_restricted_settings(w, context.temp_allocator))
	update_banner(e, w)
	for v in e.live do row_view_refresh(v)
}

@(private = "file")
layout :: proc(e: ^Settings_Editor) {
	if e.width <= 0 || e.height <= 0 do return
	dom.style_set_px(e.element, .Width, e.width)
	dom.style_set_px(e.element, .Height, e.height)
	base_ui.input_box_layout(e.search.box)
	height := max(e.height - dom.offset_height(e.header), 50)
	show_toc := e.width > NARROW
	wb.sh_show(e.toc_element, show_toc)
	toc_width := f64(TOC_WIDTH) if show_toc else 0
	list_width := e.width - toc_width
	dom.style_set_px(e.body, .Height, height)
	dom.style_set_px(e.toc_element, .Width, toc_width)
	dom.style_set_px(e.toc_element, .Height, height)
	dom.style_set_px(e.list_element, .Width, list_width)
	dom.style_set_px(e.list_element, .Height, height)
	if show_toc do base_ui.list_layout(e.toc.list, height - 5, toc_width - 10)
	base_ui.list_layout(e.list.list, height, list_width)
	for v in e.live do row_view_layout(v)
}
