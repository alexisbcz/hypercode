// Widgets that the editors of this package share: menus, an input with suggestions, and the styles. Behaviour follows
// vscode/src/vs/workbench/contrib/codeEditor/browser/suggestEnabledInput/suggestEnabledInput.ts (MIT); written for Hypercode.
package wb_settings

import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform_ui"
import wb "hc:workbench"

// ---------------------------------------------------------------------------------------------------------------------
// A menu of a few entries

@(private)
Menu_Entry :: struct {
	label:    string, // "" = a line between groups
	run:      proc(data: rawptr, w: ^wb.Workbench),
	disabled: bool,
	checked:  Maybe(bool),
}

@(private = "file")
Open_Menu :: struct {
	window:  int,
	anchor:  base_ui.Context_Menu_Anchor,
	actions: []^base.Action,
	runs:    []proc(data: rawptr, w: ^wb.Workbench),
	data:    rawptr,
	free:    proc(data: rawptr),
}

// Shows the entries; `data` goes to the chosen one, `free` runs once afterwards (optional).
@(private)
show_menu :: proc(w: ^wb.Workbench, anchor: base_ui.Context_Menu_Anchor, entries: []Menu_Entry, data: rawptr, free_data: proc(data: rawptr) = nil) {
	m := new_clone(Open_Menu{window = w.id, anchor = anchor, data = data, free = free_data}, heap())
	if el, ok := anchor.(^dom.Element); ok do dom.node_retain(el)
	m.actions = make([]^base.Action, len(entries), heap())
	m.runs = make([]proc(data: rawptr, w: ^wb.Workbench), len(entries), heap())
	for entry, i in entries {
		if entry.label == "" {
			m.actions[i] = base.separator_create()
			continue
		}
		m.runs[i] = entry.run
		a := base.action_create("settings.menu", entry.label, "", !entry.disabled, m, proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			m := (^Open_Menu)(data)
			for other, k in m.actions do if other == action {
				if w := wb.application_get_window(m.window); w != nil && m.runs[k] != nil do m.runs[k](m.data, w)
				break
			}
			return base.promise_resolved(struct{}{})
		})
		if _, has_check := entry.checked.?; has_check do base.action_set_checked(a, entry.checked)
		m.actions[i] = a
	}
	platform_ui.context_menu_service_show(w.ui.context_menus, {delegate = {
		data = m,
		get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (^Open_Menu)(data).anchor},
		get_actions = proc(data: rawptr) -> []^base.Action {return (^Open_Menu)(data).actions},
		on_hide = proc(data: rawptr, _: bool) {
			// The chosen action may still run after the menu went away
			_ = base.set_timeout(0, data, proc(data: rawptr) {
				_ = base.set_timeout(0, data, proc(data: rawptr) {
					m := (^Open_Menu)(data)
					for a in m.actions do base.action_destroy(a)
					delete(m.actions, heap())
					delete(m.runs, heap())
					if el, ok := m.anchor.(^dom.Element); ok do dom.node_release(el)
					if m.free != nil do m.free(m.data)
					free(m, heap())
				})
			})
		},
	}})
}

// ---------------------------------------------------------------------------------------------------------------------
// An input box with suggestions below it

@(private)
Suggestion :: struct {
	label, detail: string,
	insert:        string, // replaces the text from `start` to the cursor
}

// The suggestions for the text before the cursor, and where the replaced part starts (bytes). Temporary memory.
@(private)
Suggest_Provider :: struct {
	data:    rawptr,
	provide: proc(data: rawptr, before: string) -> (list: []Suggestion, start: int),
}

@(private)
Suggest_Input :: struct {
	window:    int,
	box:       ^base_ui.Input_Box,
	provider:  Suggest_Provider,
	list:      []Suggestion, // owned
	start:     int,
	selected:  int,
	popup:     ^dom.Element, // while it shows
	view:      base.Disposable,
	applying:  bool,
	store:     base.Disposable_Store,
	data:      rawptr,
	on_change: proc(data: rawptr, value: string), // optional
	on_enter:  proc(data: rawptr), // optional: Enter without open suggestions
	on_escape: proc(data: rawptr) -> bool, // optional
	on_down:   proc(data: rawptr), // optional: the down key without open suggestions
}

@(private = "file")
MAX_SUGGESTIONS :: 60

@(private)
suggest_input_create :: proc(w: ^wb.Workbench, container: ^dom.Element, options: base_ui.Input_Options, provider: Suggest_Provider, data: rawptr) -> ^Suggest_Input {
	s := new(Suggest_Input, heap())
	s.window, s.provider, s.data = w.id, provider, data
	s.store.items.allocator = heap()
	s.box = base_ui.input_box_create(container, platform_ui.context_view_provider(w.services), options)
	base.store_add(&s.store, base.subscribe(&s.box.on_did_change, s, proc(data: rawptr, value: string) {
		s := (^Suggest_Input)(data)
		if !s.applying do suggest_input_update(s)
		if s.on_change != nil do s.on_change(s.data, value)
	}))
	wb.sh_listen(&s.store, s.box.input, .Key_Down, s, on_key, true)
	wb.sh_listen(&s.store, s.box.input, .Blur, s, proc(data: rawptr, _: ^dom.Event) {hide_suggestions((^Suggest_Input)(data))})
	return s
}

@(private)
suggest_input_destroy :: proc(s: ^Suggest_Input) {
	hide_suggestions(s)
	base.store_destroy(&s.store)
	base_ui.input_box_destroy(s.box)
	wb.sh_free_later(s)
}

@(private)
suggest_input_value :: proc(s: ^Suggest_Input) -> string {return base_ui.input_box_value(s.box)}

// Without suggestions.
@(private)
suggest_input_set_value :: proc(s: ^Suggest_Input, value: string) {
	s.applying = true
	base_ui.input_box_set_value(s.box, value)
	s.applying = false
	hide_suggestions(s)
}

@(private = "file")
before_cursor :: proc(s: ^Suggest_Input) -> (before, after: string) {
	value := base_ui.input_box_value_utf16(s.box)
	at := clamp(base_ui.input_box_get_selection(s.box).start, 0, len(value))
	return to8(value[:at]), to8(value[at:])
}

@(private)
suggest_input_update :: proc(s: ^Suggest_Input) {
	before, _ := before_cursor(s)
	list, start := s.provider.provide(s.provider.data, before)
	// Only what fits to the word that is written; an exact single match needs no help
	word := strings.to_lower(before[clamp(start, 0, len(before)):], context.temp_allocator)
	fitting := make([dynamic]Suggestion, context.temp_allocator)
	for pass in 0 ..< 2 do for item in list {
		low := strings.to_lower(item.label, context.temp_allocator)
		is_prefix := strings.has_prefix(low, word)
		if pass == 0 && is_prefix || pass == 1 && !is_prefix && has(low, word) do if len(fitting) < MAX_SUGGESTIONS do append(&fitting, item)
	}
	if len(fitting) == 1 && strings.trim_space(fitting[0].insert) == before[clamp(start, 0, len(before)):] do clear(&fitting)
	if len(fitting) == 0 {
		hide_suggestions(s)
		return
	}
	free_list(s)
	s.list = make([]Suggestion, len(fitting), heap())
	for item, i in fitting do s.list[i] = {strings.clone(item.label, heap()), strings.clone(item.detail, heap()), strings.clone(item.insert, heap())}
	s.start, s.selected = start, 0
	if s.popup == nil do show_popup(s)
	else do fill_popup(s)
}

@(private = "file")
free_list :: proc(s: ^Suggest_Input) {
	for item in s.list {
		delete(item.label, heap())
		delete(item.detail, heap())
		delete(item.insert, heap())
	}
	delete(s.list, heap())
	s.list = nil
}

@(private = "file")
hide_suggestions :: proc(s: ^Suggest_Input) {
	if s.popup != nil {
		s.popup = nil
		base.dispose(&s.view)
	}
	free_list(s)
	dom.set_attribute(s.box.input, "aria-expanded", "false")
}

@(private = "file")
show_popup :: proc(s: ^Suggest_Input) {
	w := wb.application_get_window(s.window)
	if w == nil do return
	view := platform_ui.context_view_service_show(w.ui.context_views, {
		data = s,
		get_anchor = proc(data: rawptr) -> base_ui.View_Anchor {return (^Suggest_Input)(data).box.element},
		render = proc(data: rawptr, container: ^dom.Element, _: base_ui.Context_View_Render_Context) -> base.Disposable {
			s := (^Suggest_Input)(data)
			s.popup = wb.sh_append(container, "settings-suggest")
			dom.set_attribute(s.popup, "role", "listbox")
			fill_popup(s)
			return {}
		},
		on_hide = proc(data: rawptr, _: rawptr) {
			s := (^Suggest_Input)(data)
			s.popup = nil
			free_list(s)
		},
	})
	if s.popup != nil do s.view = view
	else do base.dispose(&view)
	dom.set_attribute(s.box.input, "aria-expanded", "true")
}

@(private = "file")
fill_popup :: proc(s: ^Suggest_Input) {
	dom.clear_children(s.popup)
	for item, i in s.list {
		row := wb.sh_append(s.popup, "settings-suggest-row")
		dom.set_attribute(row, "role", "option")
		dom.set_attribute(row, "data-index", wb.sh_int(i))
		text_element(row, "settings-suggest-label", item.label, "span")
		if item.detail != "" do text_element(row, "settings-suggest-detail", item.detail, "span")
		_ = dom.add_listener(row, .Mouse_Down, s, proc(data: rawptr, e: ^dom.Event) {
			s := (^Suggest_Input)(data)
			base_ui.event_helper_stop(e, true) // keeps the focus in the input
			for child, k in dom_children(s.popup) do if child == e.current_target {
				accept(s, k)
				return
			}
		})
	}
	mark_selected(s)
	if w := wb.application_get_window(s.window); w != nil do platform_ui.context_view_service_layout(w.ui.context_views)
}

@(private)
dom_children :: proc(el: ^dom.Element) -> []^dom.Node {
	out := make([dynamic]^dom.Node, context.temp_allocator)
	for n := el.first; n != nil; n = n.next do append(&out, n)
	return out[:]
}

@(private = "file")
mark_selected :: proc(s: ^Suggest_Input) {
	for child, i in dom_children(s.popup) {
		dom.toggle_class(child, "selected", i == s.selected)
		dom.set_attribute(child, "aria-selected", "true" if i == s.selected else "false")
		if i == s.selected do dom.scroll_into_view(child)
	}
	if s.selected < len(s.list) do dom.announce(s.popup.doc, s.list[s.selected].label)
}

@(private = "file")
accept :: proc(s: ^Suggest_Input, index: int) {
	if index < 0 || index >= len(s.list) do return
	before, after := before_cursor(s)
	head := joined(before[:clamp(s.start, 0, len(before))], s.list[index].insert)
	hide_suggestions(s)
	s.applying = true
	base_ui.input_box_set_value(s.box, joined(head, after))
	s.applying = false
	at := base.utf16_length(head)
	base_ui.input_box_select(s.box, base_ui.Input_Range{at, at})
	if strings.has_suffix(head, ":") do suggest_input_update(s) // a filter that takes a value
}

@(private = "file")
on_key :: proc(data: rawptr, e: ^dom.Event) {
	s := (^Suggest_Input)(data)
	if e.is_composing do return
	if s.popup != nil {
		handled := true
		switch e.key {
		case "ArrowDown":
			s.selected = (s.selected + 1) % len(s.list)
			mark_selected(s)
		case "ArrowUp":
			s.selected = (s.selected + len(s.list) - 1) % len(s.list)
			mark_selected(s)
		case "Enter", "Tab": accept(s, s.selected)
		case "Escape": hide_suggestions(s)
		case: handled = false
		}
		if handled do base_ui.event_helper_stop(e, true)
		return
	}
	switch e.key {
	case "Enter":
		if s.on_enter == nil do return
		base_ui.event_helper_stop(e, true)
		s.on_enter(s.data)
	case "Escape":
		if s.on_escape != nil && s.on_escape(s.data) do base_ui.event_helper_stop(e, true)
	case "ArrowDown":
		if s.on_down == nil do return
		base_ui.event_helper_stop(e, true)
		s.on_down(s.data)
	case " ":
		if !e.ctrl_key do return
		base_ui.event_helper_stop(e, true)
		suggest_input_update(s)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Links to settings in descriptions

// Turns `#editor.wordWrap#` into a link with the readable name.
@(private)
fix_setting_links :: proc(markdown: string) -> string {
	if !strings.contains(markdown, "#`") do return markdown
	b := strings.builder_make(context.temp_allocator)
	rest := markdown
	for {
		start := strings.index(rest, "`#")
		if start < 0 do break
		length := strings.index(rest[start + 2:], "#`")
		if length < 0 do break
		key := rest[start + 2:][:length]
		strings.write_string(&b, rest[:start])
		if strings.contains_any(key, " \n`") || key == "" do strings.write_string(&b, rest[start:][:length + 4])
		else {
			dot := strings.last_index_byte(key, '.')
			strings.write_string(&b, "[")
			if dot > 0 {
				strings.write_string(&b, wordify(key[:dot]))
				strings.write_string(&b, ": ")
			}
			strings.write_string(&b, wordify(key[dot + 1:]))
			strings.write_string(&b, "](#")
			strings.write_string(&b, key)
			strings.write_string(&b, ")")
		}
		rest = rest[start + 2 + length + 2:]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------------------------------------------

@(init, private = "file")
register_css :: proc "contextless" () {
	base_ui.register_widget_css("~workbench-settings", SETTINGS_CSS)
	base_ui.register_widget_css("~workbench-keybindings", KEYBINDINGS_CSS)
}

@(private = "file")
SETTINGS_CSS :: `
.settings-suggest { min-width: 260px; max-height: 260px; overflow: auto; padding: 2px; box-sizing: border-box; border: 1px solid var(--vscode-editorSuggestWidget-border); background: var(--vscode-editorSuggestWidget-background); color: var(--vscode-editorSuggestWidget-foreground); box-shadow: var(--vscode-shadow-lg); }
.settings-suggest-row { display: flex; height: 22px; line-height: 22px; padding: 0 6px; cursor: pointer; white-space: nowrap; }
.settings-suggest-row:hover { background: var(--vscode-list-hoverBackground); }
.settings-suggest-row.selected { background: var(--vscode-editorSuggestWidget-selectedBackground); color: var(--vscode-editorSuggestWidget-selectedForeground); }
.settings-suggest-detail { margin-left: 16px; opacity: 0.7; overflow: hidden; text-overflow: ellipsis; }
.settings-icon-button { display: flex; align-items: center; justify-content: center; flex-shrink: 0; width: 22px; height: 22px; border-radius: 5px; cursor: pointer; }
.settings-icon-button:hover { background: var(--vscode-toolbar-hoverBackground); }

.settings-editor { position: relative; height: 100%; overflow: hidden; outline: none; user-select: none; }
.settings-header { box-sizing: border-box; padding: 11px 24px 0; }
.settings-search { position: relative; display: flex; align-items: center; }
.settings-search .monaco-inputbox { flex: 1; }
.settings-search .settings-count { position: absolute; right: 62px; padding: 0 6px; border-radius: 11px; line-height: 18px; font-size: 11px; background: var(--vscode-badge-background); color: var(--vscode-badge-foreground); }
.settings-search .settings-search-actions { position: absolute; right: 4px; display: flex; }
.settings-tabs { display: flex; align-items: center; height: 34px; border-bottom: 1px solid var(--vscode-settings-headerBorder, var(--vscode-panel-border)); }
.settings-tab { height: 34px; line-height: 34px; margin-right: 16px; cursor: pointer; opacity: 0.8; border-bottom: 1px solid transparent; box-sizing: border-box; }
.settings-tab:hover { opacity: 1; }
.settings-tab.active { opacity: 1; color: var(--vscode-settings-headerForeground, var(--vscode-foreground)); border-bottom-color: var(--vscode-panelTitle-activeBorder); }
.settings-tabs-space { flex: 1; }
.settings-banner { display: none; align-items: center; margin-top: 8px; padding: 6px 10px; background: var(--vscode-banner-background); color: var(--vscode-banner-foreground); }
.settings-banner.visible { display: flex; }
.settings-banner .codicon { margin-right: 8px; color: var(--vscode-banner-iconForeground); }
.settings-banner-text { flex: 1; }
.settings-link { color: var(--vscode-textLink-foreground); cursor: pointer; margin-left: 10px; }
.settings-link:hover { text-decoration: underline; color: var(--vscode-textLink-activeForeground); }
.settings-body { display: flex; overflow: hidden; }
.settings-toc { flex-shrink: 0; box-sizing: border-box; padding: 5px 0 0 10px; }
.settings-toc-row { display: flex; line-height: 22px; padding-right: 8px; cursor: pointer; opacity: 0.9; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
.settings-toc-row.top { font-weight: 600; }
.settings-toc-row .settings-toc-count { margin-left: 6px; font-weight: 400; opacity: 0.7; }
.settings-toc .settings-toc-row .codicon { flex-shrink: 0; width: 16px; line-height: 22px; }
.settings-list { flex: 1; min-width: 0; }
.settings-message { padding: 20px 24px; }

.settings-group-title { padding: 18px 24px 4px; font-size: 20px; line-height: 28px; font-weight: 600; color: var(--vscode-settings-headerForeground, var(--vscode-foreground)); }
.settings-group-title.sub { font-size: 16px; line-height: 24px; }
.setting-item { position: relative; box-sizing: border-box; padding: 12px 24px 14px 24px; white-space: normal; line-height: 18px; }
.monaco-list-row:hover .setting-item { background: var(--vscode-settings-rowHoverBackground, transparent); }
.setting-item-modified { position: absolute; display: none; left: 14px; top: 13px; bottom: 15px; width: 2px; background: var(--vscode-settings-modifiedItemIndicator, var(--vscode-editorGutter-modifiedBackground)); }
.setting-item.configured .setting-item-modified { display: block; }
.setting-item-title { display: flex; flex-wrap: wrap; align-items: center; min-height: 22px; }
.setting-item-category { opacity: 0.9; font-weight: 600; white-space: pre; }
.setting-item-label { font-weight: 600; user-select: text; color: var(--vscode-settings-headerForeground, var(--vscode-foreground)); }
.setting-item-indicator { margin-left: 8px; font-size: 12px; font-style: italic; opacity: 0.85; }
.setting-item-indicator.link { cursor: pointer; }
.setting-item-indicator.link:hover { text-decoration: underline; }
.setting-item-gear { visibility: hidden; margin-left: 6px; }
.monaco-list-row:hover .setting-item-gear, .monaco-list-row.focused .setting-item-gear, .setting-item-gear:focus { visibility: visible; }
.setting-item-notice { display: flex; margin: 3px 0; color: var(--vscode-editorWarning-foreground, var(--vscode-foreground)); }
.setting-item-notice .codicon { margin-right: 6px; }
.setting-item-description { margin: 3px 0 7px; max-width: 900px; opacity: 0.9; user-select: text; }
.setting-item-description p { margin: 0 0 6px; }
.setting-item-description p:last-child { margin-bottom: 0; }
.setting-item-description a { color: var(--vscode-textLink-foreground); cursor: pointer; }
.setting-item-description code { font-family: var(--monaco-monospace-font); font-size: 12px; }
.setting-item-checkline { display: flex; align-items: flex-start; }
.setting-item-checkline .setting-item-description { margin: 0; flex: 1; min-width: 0; }
.setting-item-checkline .monaco-custom-toggle { flex-shrink: 0; margin: 0 9px 0 0; }
.setting-item-control { max-width: 600px; }
.setting-item-control .monaco-select-box { width: 320px; max-width: 100%; height: 26px; padding: 2px 6px; box-sizing: border-box; }
.setting-item-control.number .monaco-inputbox { width: 200px; }
.setting-item-control.text .monaco-inputbox { width: 420px; max-width: 100%; }
.setting-item-control.multiline .monaco-inputbox { width: 100%; }
.setting-item-invalid { display: none; margin-top: 4px; padding: 5px; max-width: 600px; box-sizing: border-box; background: var(--vscode-inputValidation-errorBackground); border: 1px solid var(--vscode-inputValidation-errorBorder); color: var(--vscode-inputValidation-errorForeground, var(--vscode-foreground)); }
.setting-item-invalid.visible { display: block; }
.setting-item-deprecation { margin-top: 6px; opacity: 0.9; color: var(--vscode-editorWarning-foreground, var(--vscode-foreground)); }

.setting-list-row { display: flex; align-items: center; min-height: 24px; padding-left: 4px; border: 1px solid transparent; }
.setting-list-row:hover { background: var(--vscode-list-hoverBackground); }
.setting-list-row.header { font-weight: 600; }
.setting-list-row.header:hover { background: transparent; }
.setting-list-text { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; user-select: text; }
.setting-list-row.from-default .setting-list-text { opacity: 0.75; }
.setting-list-actions { display: flex; visibility: hidden; }
.setting-list-row:hover .setting-list-actions, .setting-list-row .setting-list-actions:focus-within { visibility: visible; }
.setting-list-edit { display: flex; align-items: center; padding: 2px 0; }
.setting-list-edit .setting-list-field { flex: 1; min-width: 0; margin-right: 6px; }
.setting-list-edit .monaco-button { width: auto; margin-right: 4px; padding: 3px 10px; }
.setting-list-edit .monaco-select-box { width: 100%; }
.setting-list-add { margin-top: 6px; }
.setting-list-add .monaco-button { display: inline-block; width: auto; padding: 3px 12px; }
.setting-list-check { display: flex; align-items: flex-start; padding: 2px 0; }
.setting-list-check .monaco-custom-toggle { flex-shrink: 0; margin: 0 9px 0 0; }
`

@(private = "file")
KEYBINDINGS_CSS :: `
.keybindings-editor { position: relative; height: 100%; overflow: hidden; outline: none; padding: 11px 0 0 24px; box-sizing: border-box; }
.keybindings-header { position: relative; display: flex; align-items: center; padding: 0 24px 11px 0; }
.keybindings-header .monaco-inputbox { flex: 1; }
.keybindings-header .keybindings-actions { position: absolute; right: 28px; display: flex; align-items: center; }
.keybindings-header .keybindings-recording { display: none; margin-right: 8px; padding: 0 8px; border-radius: 10px; line-height: 18px; font-size: 11px; background: var(--vscode-badge-background); color: var(--vscode-badge-foreground); }
.keybindings-header .keybindings-recording.visible { display: block; }
.settings-icon-button.checked { background: var(--vscode-inputOption-activeBackground); color: var(--vscode-inputOption-activeForeground); outline: 1px solid var(--vscode-inputOption-activeBorder); outline-offset: -1px; }
.keybindings-row { display: flex; height: 24px; line-height: 24px; align-items: center; }
.keybindings-columns { padding-right: 12px; font-weight: 600; border-bottom: 1px solid var(--vscode-tree-tableColumnsBorder); }
.keybindings-list .monaco-list-row:nth-child(even):not(.focused):not(.selected):not(:hover) { background: var(--vscode-keybindingTable-rowsBackground); }
.keybindings-cell { box-sizing: border-box; padding: 0 10px; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
.keybindings-cell.actions { display: flex; width: 34px; padding: 0 6px; flex-shrink: 0; }
.keybindings-cell.command { flex: 3; min-width: 0; }
.keybindings-cell.key { flex: 2; min-width: 0; display: flex; align-items: center; }
.keybindings-cell.when { flex: 3; min-width: 0; }
.keybindings-cell.source { flex: 1; min-width: 60px; }
.keybindings-cell.command .command-id { margin-left: 8px; opacity: 0.6; font-family: var(--monaco-monospace-font); font-size: 12px; }
.keybindings-cell.when.code, .keybindings-cell.command.code { font-family: var(--monaco-monospace-font); font-size: 12px; }
.keybindings-cell .settings-link { margin-left: 0; }
.keybindings-cell .highlight { font-weight: bold; color: var(--vscode-list-highlightForeground); }
.keybindings-cell .layout-hint { margin-left: 8px; opacity: 0.7; font-size: 12px; }
.keybindings-cell .monaco-inputbox { width: 100%; }
.keybindings-list .settings-icon-button { visibility: hidden; }
.keybindings-list .monaco-list-row:hover .settings-icon-button, .keybindings-list .monaco-list-row.focused .settings-icon-button { visibility: visible; }
.keybindings-empty { padding: 20px 0; }
.define-keybinding { position: absolute; left: 50%; top: 80px; width: 420px; margin-left: -210px; padding: 12px; box-sizing: border-box; z-index: 40; text-align: center; background: var(--vscode-editorWidget-background); color: var(--vscode-editorWidget-foreground); border: 1px solid var(--vscode-editorWidget-border); box-shadow: var(--vscode-shadow-lg); }
.define-keybinding-title { padding-bottom: 10px; }
.define-keybinding-field { height: 26px; line-height: 26px; border: 1px solid var(--vscode-focusBorder); background: var(--vscode-input-background); color: var(--vscode-input-foreground); outline: none; }
.define-keybinding-output { display: flex; justify-content: center; min-height: 26px; padding-top: 12px; }
.define-keybinding-hint { padding-top: 6px; opacity: 0.8; }
.define-keybinding-conflict { padding-top: 6px; }
`
