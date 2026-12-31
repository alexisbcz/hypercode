// The Problems view, the counters of the status bar and the problem at the cursor.
// Behaviour follows vscode/src/vs/workbench/contrib/markers/browser/{markers.contribution,markersView,markersTreeViewer,markersModel,messages}.ts
// and browser/parts/editor/editorStatus.ts (MIT).
package wb_language

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:icons"
import "hc:platform"
import "hc:platform_ui"
import "hc:trees"
import wb "hc:workbench"

@(private)
PROBLEMS_FEATURE :: "language.problems"
@(private)
PROBLEMS_CONTAINER :: "workbench.panel.markers"
@(private)
PROBLEMS_VIEW :: "workbench.panel.markers.view"
@(private = "file")
FILTER_MENU :: platform.Menu_Id("ProblemsFilter")
@(private = "file")
FILTER_STATE :: "workbench.panel.markers.filter"
@(private = "file")
SEVERITIES :: int(platform.Marker_Severity.Error) | int(platform.Marker_Severity.Warning) | int(platform.Marker_Severity.Info)
@(private = "file")
SHOW_CURRENT_SETTING :: "problems.showCurrentInStatus"
@(private = "file")
AUTO_REVEAL_SETTING :: "problems.autoReveal"

// Per window, also while the view does not exist.
@(private)
Problems :: struct {
	w:       ^wb.Workbench,
	item:    ^wb.Status_Bar_Item,
	current: ^wb.Status_Bar_Item, // the problem at the cursor; nil while it is off
	message: string, // owned; of `current`
	view:    ^Problems_View,
	filter:  Problems_Filter,
	timer:   base.Timer,
	watch:   base.Disposable_Store, // of the active editor
	store:   base.Disposable_Store,
}

@(private = "file")
problems_of :: proc(w: ^wb.Workbench) -> ^Problems {return cast(^Problems)wb.feature_instance(w, PROBLEMS_FEATURE)}

@(private = "file")
Problem_Kind :: enum u8 {
	Resource,
	Marker,
	Related,
}

// Everything is owned: the markers of the service change under the view.
@(private = "file")
Problem :: struct {
	kind:     Problem_Kind,
	parent:   int, // of a related place: the marker
	resource: base.Uri,
	range:    ec.Range,
	marker:   platform.Marker_Data, // Marker only
	label:    string,
	detail:   string,
	tooltip:  string,
	icon:     string, // file icon or codicon; static
	color:    string, // static
}

@(private)
Problems_View :: struct {
	w:        ^wb.Workbench,
	p:        ^Problems, // nil after the feature has ended
	view:     ^wb.View,
	root:     ^dom.Element,
	header:   ^dom.Element,
	message:  ^dom.Element,
	body:     ^dom.Element,
	input:    ^base_ui.Input_Box,
	tree:     ^Key_Tree,
	items:    [dynamic]Problem,
	shown, total: int,
	target:   int, // the row of the open menu, -1
	timer:    base.Timer,
	fixing:   ^Fix_Request,
	store:    base.Disposable_Store,
}

@(private = "file")
CSS :: `
.problems-view { display: flex; flex-direction: column; width: 100%; height: 100%; overflow: hidden; }
.problems-view > .problems-filter { flex: none; display: flex; align-items: center; gap: 4px; height: 32px; padding: 0 12px; box-sizing: border-box; }
.problems-view > .problems-filter > .problems-filter-input { flex: 1; min-width: 0; max-width: 600px; }
.problems-view > .problems-filter > .problems-filter-count { flex: none; opacity: 0.8; font-size: 11px; padding: 0 6px; }
.problems-view > .problems-filter > .problems-filter-button { flex: none; width: 22px; height: 22px; display: flex; align-items: center; justify-content: center; border-radius: 5px; cursor: pointer; }
.problems-view > .problems-filter > .problems-filter-button:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.problems-view > .problems-filter > .problems-filter-button.active { color: var(--vscode-inputOption-activeForeground); background-color: var(--vscode-inputOption-activeBackground); }
.problems-view > .problems-message { flex: none; padding: 8px 20px; line-height: 22px; }
.problems-view > .problems-message > a { color: var(--vscode-textLink-foreground); cursor: pointer; margin-left: 4px; }
.problems-view > .problems-list { flex: 1; min-height: 0; overflow: hidden; }
`

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("~problems-view", CSS)}

// ---- Registration

@(private)
register_problems :: proc() {
	settings := [?]wb.Setting {
		wb.setting_bool(AUTO_REVEAL_SETTING, "Controls whether the Problems view reveals the file of the active editor.", true),
		wb.setting_bool(SHOW_CURRENT_SETTING, "Shows the problem at the cursor in the status bar.", false),
		wb.setting_bool("problems.decorations.enabled", "Show errors and warnings on files and folders in the Explorer.", true),
	}
	wb.register_settings("problems", "Problems", 101, settings[:])
	wb.register_view_container({id = PROBLEMS_CONTAINER, title = "Problems", icon = {id = "warning"}, order = 0, location = .Panel, merge_single_view = true})
	wb.register_view({
		id = PROBLEMS_VIEW, container_id = PROBLEMS_CONTAINER, name = "Problems", icon = {id = "warning"}, order = 1, create = view_create,
		focus_command = wb.View_Open_Command{id = "workbench.actions.view.problems", title = "Problems", mnemonic_title = "&&Problems", keybinding = {primary = CMD | SHIFT | code(.Key_M)}},
	})
	wb.register_feature({id = PROBLEMS_FEATURE, phase = .Ready, create = problems_create, destroy = problems_destroy})

	command("workbench.actions.view.toggleProblems", "Toggle Problems (Errors, Warnings, Infos)", "View", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if wb.views_is_view_visible(w, PROBLEMS_VIEW) do wb.views_close_container(w, PROBLEMS_CONTAINER)
		else do wb.views_open_view(w, PROBLEMS_VIEW, true)
		return nil
	})
	command("workbench.action.problems.focus", "Focus Problems (Errors, Warnings, Infos)", "View", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		wb.views_open_view(w, PROBLEMS_VIEW, true)
		return nil
	})

	// The filter
	@(static) toggles := [?]Toggle {
		{"toggleErrors", "Show Errors", "problems.showErrors", .Errors},
		{"toggleWarnings", "Show Warnings", "problems.showWarnings", .Warnings},
		{"toggleInfos", "Show Infos", "problems.showInfos", .Infos},
		{"toggleActiveFile", "Show Active File Only", "problems.showActiveFile", .Active_File},
		{"toggleExcludedFiles", "Hide Excluded Files", "problems.hideExcludedFiles", .Hide_Excluded},
	}
	@(static) toggle_ids := [?]string {
		"workbench.actions.workbench.panel.markers.view.toggleErrors", "workbench.actions.workbench.panel.markers.view.toggleWarnings",
		"workbench.actions.workbench.panel.markers.view.toggleInfos", "workbench.actions.workbench.panel.markers.view.toggleActiveFile",
		"workbench.actions.workbench.panel.markers.view.toggleExcludedFiles",
	}
	for &t, i in toggles {
		menus := [?]platform.Action2_Menu{{id = FILTER_MENU, group = "1_filter" if t.field in Filter_Fields{.Errors, .Warnings, .Infos} else "2_files", order = f64(i)}}
		command(toggle_ids[i], t.title, "Problems", proc(data: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
			p := problems_of(w)
			if p == nil do return nil
			switch (cast(^Toggle)data).field {
			case .Errors: p.filter.errors = !p.filter.errors
			case .Warnings: p.filter.warnings = !p.filter.warnings
			case .Infos: p.filter.infos = !p.filter.infos
			case .Active_File: p.filter.active_file = !p.filter.active_file
			case .Hide_Excluded: p.filter.hide_excluded = !p.filter.hide_excluded
			}
			filter_changed(p)
			return nil
		}, {hidden = true, data = &t, toggled = platform.context_key_expr_has(t.key), menus = menus[:]})
	}

	only := platform.context_key_expr_equals("view", PROBLEMS_VIEW)
	in_tree := platform.context_key_expr_and(platform.context_key_expr_equals("focusedView", PROBLEMS_VIEW), platform.context_key_expr_not("inputFocus"))
	in_view := platform.context_key_expr_equals("focusedView", PROBLEMS_VIEW)
	in_filter := platform.context_key_expr_and(platform.context_key_expr_equals("focusedView", PROBLEMS_VIEW), platform.context_key_expr_has("inputFocus"))
	menu := platform.MENU_PROBLEMS_PANEL_CONTEXT
	on_marker := platform.context_key_expr_equals("problemItem", "marker")
	on_related := platform.context_key_expr_equals("problemItem", "related")

	command("workbench.actions.treeView.workbench.panel.markers.view.collapseAll", "Collapse All", "Problems", view_command(proc(v: ^Problems_View) {key_tree_set_all_open(v.tree, false)}), {
		hidden = true, icon = "collapse-all", menus = {{id = platform.MENU_VIEW_TITLE, when_ = only, group = "navigation", order = 2}},
	})
	command("problems.action.open", "Open", "Problems", view_command(proc(v: ^Problems_View) {open_problem(v, target_of(v), {pinned = true})}), {
		hidden = true, key_when = in_tree, keys = {primary = CMD | code(.Down_Arrow)}, menus = {{id = menu, group = "navigation", order = 1}},
	})
	command("problems.action.openToSide", "Open to the Side", "Problems", view_command(proc(v: ^Problems_View) {open_problem(v, target_of(v), {pinned = true, to_side = true})}), {
		hidden = true, key_when = in_tree, keys = {primary = (base.KEY_MOD_WIN_CTRL when base.IS_MACINTOSH else base.KEY_MOD_CTRL_CMD) | code(.Enter)}, menus = {{id = menu, group = "navigation", order = 2}},
	})
	command("problems.action.showQuickFixes", "Show Quick Fixes...", "Problems", view_command(proc(v: ^Problems_View) {
		node := target_of(v)
		if node >= 0 do show_fixes(v, node)
	}), {hidden = true, key_when = in_tree, keys = {primary = CMD | code(.Period)}, menus = {{id = menu, group = "1_fix", when_ = on_marker, order = 1}}})
	command("problems.action.copy", "Copy", "Problems", view_command(proc(v: ^Problems_View) {copy_problem(v, target_of(v))}), {
		hidden = true, key_when = in_tree, keys = {primary = CMD | code(.Key_C)}, menus = {{id = menu, group = "2_copy", order = 1}},
	})
	command("problems.action.copyMessage", "Copy Message", "Problems", view_command(proc(v: ^Problems_View) {
		if item := item_of(v, target_of(v)); item != nil {
			if item.kind == .Marker do copy_text(v.w, item.marker.message)
			if item.kind == .Related do copy_text(v.w, item.label)
		}
	}), {hidden = true, menus = {{id = menu, group = "2_copy", when_ = platform.context_key_expr_or(on_marker, on_related), order = 2}}})
	command("problems.action.focusFilter", "Focus Problems Filter", "Problems", view_command(proc(v: ^Problems_View) {
		base_ui.input_box_focus(v.input)
		base_ui.input_box_select(v.input)
	}), {hidden = true, key_when = in_view, keys = {primary = CMD | code(.Key_F)}})
	command("problems.action.focusProblemsFromFilter", "Focus Problems View", "Problems", view_command(proc(v: ^Problems_View) {key_tree_focus(v.tree)}), {
		hidden = true, key_when = in_filter, keys = {primary = CMD | code(.Down_Arrow)},
	})
	command("problems.action.clearFilterText", "Clear Filters Text", "Problems", view_command(proc(v: ^Problems_View) {base_ui.input_box_set_value(v.input, "")}), {
		hidden = true, key_when = in_filter, keys = {primary = code(.Escape)},
	})
	command("problems.action.clearFilters", "Clear Filters", "Problems", view_command(proc(v: ^Problems_View) {clear_filters(v)}), {hidden = true})
}

@(private = "file")
Filter_Field :: enum u8 {
	Errors,
	Warnings,
	Infos,
	Active_File,
	Hide_Excluded,
}
@(private = "file")
Filter_Fields :: bit_set[Filter_Field]

@(private = "file")
Toggle :: struct {
	id, title, key: string,
	field:          Filter_Field,
}

// A command that needs the view; it does nothing while the view does not exist. The procedure goes through the data of the command.
@(private = "file")
view_command :: proc($call: proc(v: ^Problems_View)) -> Run {
	return proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if p := problems_of(w); p != nil && p.view != nil do call(p.view)
		return nil
	}
}

// ---- The feature

@(private = "file")
problems_create :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	p := wb.sh_new(Problems)
	p.w = w
	p.store.items.allocator, p.watch.items.allocator = heap(), heap()
	load_filter(p)
	p.item = wb.status_bar_add_entry(w, {name = "Problems", command = "workbench.actions.view.toggleProblems"}, "status.problems", .Left, 50)
	base.store_add(&p.store, platform.marker_service_on_marker_changed(w.services.markers, p, proc(data: rawptr, _: []base.Uri) {schedule(cast(^Problems)data)}))
	base.store_add(&p.store, base.subscribe(&w.editors.on_did_active_editor_change, p, proc(data: rawptr, _: struct{}) {
		p := cast(^Problems)data
		watch_editor(p)
		if p.view == nil do return
		if p.filter.active_file do schedule(p)
		else do reveal_active(p.view)
	}))
	base.store_add(&p.store, base.subscribe(&w.services.configuration.on_did_change_configuration, p, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		p := cast(^Problems)data
		if wb.sh_affects(e, platform.FILES_EXCLUDE_CONFIG) do schedule(p)
		if wb.sh_affects(e, SHOW_CURRENT_SETTING) do watch_editor(p)
	}))
	apply_context_keys(p)
	update_counters(p)
	watch_editor(p)
	return p
}

@(private = "file")
problems_destroy :: proc(instance: rawptr) {
	p := cast(^Problems)instance
	if p.view != nil {
		wb.sh_clear_timer(&p.view.timer)
		p.view.p = nil
	}
	wb.sh_clear_timer(&p.timer)
	base.store_destroy(&p.watch)
	base.store_destroy(&p.store)
	wb.status_bar_remove_entry(p.item)
	if p.current != nil do wb.status_bar_remove_entry(p.current)
	wb.sh_drop(p.message)
	wb.sh_drop(p.filter.text)
	free(p, heap())
}

@(private = "file")
load_filter :: proc(p: ^Problems) {
	p.filter = PROBLEMS_FILTER_DEFAULT
	object, ok := platform.storage_service_get_object(p.w.services.storage, FILTER_STATE, .Workspace, context.temp_allocator).(^base.Js_Object)
	if !ok do return
	p.filter.text = wb.sh_clone(wb.sh_text(base.js_object_get(object, "text")))
	p.filter.errors = wb.sh_json_bool(object, "errors", true)
	p.filter.warnings = wb.sh_json_bool(object, "warnings", true)
	p.filter.infos = wb.sh_json_bool(object, "infos", true)
	p.filter.active_file = wb.sh_json_bool(object, "activeFile")
	p.filter.hide_excluded = wb.sh_json_bool(object, "hideExcluded")
}

@(private = "file")
save_filter :: proc(p: ^Problems) {
	a := context.temp_allocator
	object := base.js_object_create(a)
	base.js_object_set(object, "text", base.js_string(p.filter.text, a))
	base.js_object_set(object, "errors", p.filter.errors)
	base.js_object_set(object, "warnings", p.filter.warnings)
	base.js_object_set(object, "infos", p.filter.infos)
	base.js_object_set(object, "activeFile", p.filter.active_file)
	base.js_object_set(object, "hideExcluded", p.filter.hide_excluded)
	platform.storage_service_store(p.w.services.storage, FILTER_STATE, object, .Workspace, .Machine)
}

@(private = "file")
apply_context_keys :: proc(p: ^Problems) {
	keys := p.w.services.context_keys
	set_key(keys, "problems.showErrors", p.filter.errors)
	set_key(keys, "problems.showWarnings", p.filter.warnings)
	set_key(keys, "problems.showInfos", p.filter.infos)
	set_key(keys, "problems.showActiveFile", p.filter.active_file)
	set_key(keys, "problems.hideExcludedFiles", p.filter.hide_excluded)
}

@(private = "file")
filter_changed :: proc(p: ^Problems) {
	apply_context_keys(p)
	save_filter(p)
	if p.view != nil do update_view(p.view)
}

@(private = "file")
schedule :: proc(p: ^Problems) {
	if p.timer != 0 do return
	p.timer = base.set_timeout(100, p, proc(data: rawptr) {
		p := cast(^Problems)data
		p.timer = 0
		update_counters(p)
		update_current(p)
		if p.view != nil do update_view(p.view)
	})
}

// "10K+" keeps the entry small.
@(private = "file")
pack_number :: proc(n: int) -> string {
	if n > 9999 do return "10K+"
	if n > 999 do return fmt.tprintf("%dK+", n / 1000)
	return fmt.tprint(n)
}

@(private = "file")
update_counters :: proc(p: ^Problems) {
	stats := platform.marker_service_get_statistics(p.w.services.markers)
	parts := make([dynamic]string, context.temp_allocator)
	if stats.errors > 0 do append(&parts, count_text(stats.errors, "Error", "Errors"))
	if stats.warnings > 0 do append(&parts, count_text(stats.warnings, "Warning", "Warnings"))
	if stats.infos > 0 do append(&parts, count_text(stats.infos, "Info", "Infos"))
	tooltip := strings.join(parts[:], ", ", context.temp_allocator) if len(parts) > 0 else "No Problems"
	text := fmt.tprintf("$(error) %s $(warning) %s", pack_number(stats.errors), pack_number(stats.warnings))
	if stats.infos > 0 do text = fmt.tprintf("%s $(info) %s", text, pack_number(stats.infos))
	wb.status_bar_update_entry(p.item, {name = "Problems", text = text, aria_label = tooltip, tooltip = tooltip, command = "workbench.actions.view.toggleProblems"})
	total := stats.errors + stats.warnings + stats.infos
	badge: Maybe(wb.View_Badge)
	if total > 0 do badge = wb.View_Badge{kind = .Number, count = total, tooltip = fmt.tprintf("Total %s", count_text(total, "Problem", "Problems"))}
	wb.view_container_set_badge(p.w, PROBLEMS_CONTAINER, badge)
}

// ---- The problem at the cursor

@(private = "file")
watch_editor :: proc(p: ^Problems) {
	base.store_clear(&p.watch)
	if wb.sh_bool(p.w, SHOW_CURRENT_SETTING) {
		if e := p.w.editors.active_code_editor(p.w.editors.data) if p.w.editors.active_code_editor != nil else nil; e != nil {
			base.store_add(&p.watch, base.subscribe(&e.on_did_change_cursor_position, p, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {update_current(cast(^Problems)data)}))
		}
	}
	update_current(p)
}

@(private = "file")
update_current :: proc(p: ^Problems) {
	message := ""
	severity: platform.Marker_Severity
	if wb.sh_bool(p.w, SHOW_CURRENT_SETTING) && p.w.editors.active_code_editor != nil {
		e := p.w.editors.active_code_editor(p.w.editors.data)
		if model := code_editor_model(e); model != nil do if position, ok := eb.code_editor_get_position(e).?; ok {
			best: ec.Range
			for m in platform.marker_service_read(p.w.services.markers, {resource = model.uri, severities = SEVERITIES}, context.temp_allocator) {
				r := marker_range(m)
				if !ec.range_contains_position(r, position) do continue
				// The most severe one, then the smallest
				if message != "" && (m.severity < severity || m.severity == severity && !ec.range_contains_range(best, r)) do continue
				message, severity, best = m.message, m.severity, r
			}
		}
	}
	line := strings.trim_space(first_line(message))
	if line == p.message do return
	wb.sh_assign(&p.message, line)
	if line == "" {
		if p.current != nil do wb.status_bar_remove_entry(p.current)
		p.current = nil
		return
	}
	icon := "info"
	#partial switch severity {
	case .Error: icon = "error"
	case .Warning: icon = "warning"
	}
	shown := line
	if len(shown) > 200 {
		at := 200
		for at > 0 && shown[at] & 0xc0 == 0x80 do at -= 1
		shown = fmt.tprintf("%s…", shown[:at])
	}
	entry := wb.Status_Bar_Entry{name = "Current Problem", text = fmt.tprintf("$(%s) %s", icon, base.escape_icons(shown, context.temp_allocator)), aria_label = line, tooltip = message}
	if p.current == nil do p.current = wb.status_bar_add_entry(p.w, entry, "statusbar.currentProblem", .Left)
	else do wb.status_bar_update_entry(p.current, entry)
}

@(private = "file")
marker_range :: proc(m: platform.Marker_Data) -> ec.Range {return {m.start_line_number, m.start_column, m.end_line_number, m.end_column}}

@(private = "file")
first_line :: proc(text: string) -> string {
	at := strings.index_any(text, "\r\n")
	return text[:at] if at >= 0 else text
}

// ---- The view

@(private = "file")
view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	context.allocator = heap()
	v := new(Problems_View)
	v.w, v.view, v.target = w, view, -1
	v.items.allocator, v.store.items.allocator = heap(), heap()
	v.p = problems_of(w)
	v.root = dom.node_retain(wb.sh_append(view.body, "problems-view"))
	v.header = wb.sh_append(v.root, "problems-filter")
	v.message = wb.sh_append(v.root, "problems-message")
	v.body = wb.sh_append(v.root, "problems-list")

	container := wb.sh_append(v.header, "problems-filter-input")
	v.input = base_ui.input_box_create(container, platform_ui.context_view_provider(w.services), {
		placeholder = "Filter (e.g. text, **/*.ts, !**/node_modules/**, @source:ts)", aria_label = "Filter Problems", input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES,
	})
	count := wb.sh_append(v.header, "problems-filter-count")
	dom.set_attribute(count, "aria-live", "polite")
	button := wb.sh_append(v.header, "problems-filter-button", "a")
	dom.set_attribute(button, "tabindex", "0")
	dom.set_attribute(button, "role", "button")
	dom.set_attribute(button, "aria-label", "More Filters...")
	dom.set_attribute(button, "title", "More Filters...")
	_ = wb.sh_icon(button, {id = "filter"})
	open_menu :: proc(data: rawptr, e: ^dom.Event) {
		v := cast(^Problems_View)data
		if e.type == .Key_Down && e.key != "Enter" && e.key != " " do return
		dom.prevent_default(e)
		wb.popup_menu_show(v.w, {menu = FILTER_MENU, anchor = e.current_target})
	}
	wb.sh_listen(&v.store, button, .Click, v, open_menu)
	wb.sh_listen(&v.store, button, .Key_Down, v, open_menu)
	if v.p != nil {
		v.p.view = v
		base_ui.input_box_set_value(v.input, v.p.filter.text)
	}
	base.store_add(&v.store, base.subscribe(&v.input.on_did_change, v, proc(data: rawptr, value: string) {
		v := cast(^Problems_View)data
		if v.p == nil do return
		wb.sh_assign(&v.p.filter.text, value)
		if v.timer == 0 do v.timer = base.set_timeout(150, v, proc(data: rawptr) {
			v := cast(^Problems_View)data
			v.timer = 0
			if v.p != nil do filter_changed(v.p)
		})
	}))

	hooks := trees.Row_Hooks {
		data = v,
		label = proc(data: rawptr, row: ^trees.Visible_Row) -> (string, bool) {
			item := row_item(data, row)
			return item.label if item != nil else "", item != nil
		},
		detail = proc(data: rawptr, row: ^trees.Visible_Row) -> string {
			item := row_item(data, row)
			return item.detail if item != nil else ""
		},
		tooltip = proc(data: rawptr, row: ^trees.Visible_Row) -> string {
			item := row_item(data, row)
			return item.tooltip if item != nil else ""
		},
		icon = proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {
			item := row_item(data, row)
			if item == nil do return {}, true
			if item.kind == .Resource do return {name = item.icon}, true
			return {codicon = item.icon, color = item.color}, true
		},
		highlights = row_highlights,
		actions = proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Action {
			item := row_item(data, row)
			if item == nil || item.kind != .Marker do return nil
			out := make([]trees.Row_Action, 1, context.temp_allocator)
			out[0] = {id = "fix", label = "Show Fixes", icon = {codicon = "lightbulb"}}
			return out
		},
		on_action = proc(data: rawptr, row: ^trees.Visible_Row, action_id: string, button: ^dom.Element) {
			v := cast(^Problems_View)data
			if node, ok := key_tree_row(v.tree, row.path); ok && action_id == "fix" do show_fixes(v, node)
		},
		on_activate = proc(data: rawptr, row: ^trees.Visible_Row, event: trees.Activation_Event) {
			v := cast(^Problems_View)data
			node, ok := key_tree_row(v.tree, row.path)
			if !ok do return
			how := Reveal{preserve_focus = event.kind == .Click, pinned = event.kind != .Click, to_side = event.alt_key || event.meta_key || event.ctrl_key}
			// A click on a file opens and closes it, like in the tree of the explorer
			if v.items[v.tree.nodes[node].item].kind == .Resource && event.kind != .Double_Click && event.kind != .Middle_Click do return
			open_problem(v, node, how)
		},
	}
	v.tree = key_tree_create(w, v.body, {data = v, label = "Problems View", hooks = hooks, on_menu = proc(data: rawptr, node: int, anchor: base_ui.Context_Menu_Anchor) {
		v := cast(^Problems_View)data
		v.target = node
		KINDS := [Problem_Kind]string{.Resource = "resource", .Marker = "marker", .Related = "related"}
		set_key(v.view.context_keys, "problemItem", KINDS[v.items[v.tree.nodes[node].item].kind])
		wb.popup_menu_show(v.w, {menu = platform.MENU_PROBLEMS_PANEL_CONTEXT, context_keys = v.view.context_keys, anchor = anchor, data = rawptr(uintptr(v.w.id)), on_hide = proc(data: rawptr) {
			// The command of the menu runs after this and still needs the row
			base.set_timeout(0, data, proc(data: rawptr) {
				w := wb.application_get_window(int(uintptr(data)))
				if w == nil do return
				if p := problems_of(w); p != nil && p.view != nil {
					p.view.target = -1
					key_tree_close_menu(p.view.tree)
				}
			})
		}})
	}})
	update_view(v)
	return {
		data = v,
		focus = proc(data: rawptr) {
			v := cast(^Problems_View)data
			if v.shown > 0 do key_tree_focus(v.tree)
			else do base_ui.input_box_focus(v.input)
		},
		set_visible = proc(data: rawptr, visible: bool) {if visible do update_view(cast(^Problems_View)data)},
		destroy = view_destroy,
	}
}

@(private = "file")
view_destroy :: proc(data: rawptr) {
	v := cast(^Problems_View)data
	context.allocator = heap()
	if v.p != nil do v.p.view = nil
	wb.sh_clear_timer(&v.timer)
	if v.fixing != nil do v.fixing.view = nil
	base.store_destroy(&v.store)
	base_ui.input_box_destroy(v.input)
	key_tree_destroy(v.tree)
	clear_items(v)
	delete(v.items)
	wb.sh_release(&v.root)
	wb.sh_free_later(v)
}

@(private = "file")
row_item :: proc(data: rawptr, row: ^trees.Visible_Row) -> ^Problem {
	v := cast(^Problems_View)data
	if v.tree == nil do return nil
	node, ok := key_tree_row(v.tree, row.path)
	return item_of(v, node) if ok else nil
}

@(private = "file")
item_of :: proc(v: ^Problems_View, node: int) -> ^Problem {
	if node < 0 || node >= len(v.tree.nodes) do return nil
	at := v.tree.nodes[node].item
	return &v.items[at] if at < len(v.items) else nil
}

@(private = "file")
target_of :: proc(v: ^Problems_View) -> int {return v.target if v.target >= 0 && v.target < len(v.tree.nodes) else key_tree_focused(v.tree)}

@(private = "file")
row_highlights :: proc(data: rawptr, row: ^trees.Visible_Row, label: string) -> [][2]int {
	v := cast(^Problems_View)data
	if v.p == nil || v.p.filter.text == "" do return nil
	words := strings.trim_space(v.p.filter.text)
	if strings.has_prefix(words, "!") || strings.contains(words, "@source:") do return nil
	at := index_ignoring_case(label, strings.to_lower(words, context.temp_allocator))
	if at < 0 do return nil
	out := make([][2]int, 1, context.temp_allocator)
	out[0] = {at, at + len(words)}
	return out
}

@(private = "file")
clear_items :: proc(v: ^Problems_View) {
	for item in v.items {
		base.uri_destroy(item.resource, heap())
		if item.kind == .Marker do platform.marker_data_destroy(item.marker, heap())
		wb.sh_drop(item.label)
		wb.sh_drop(item.detail)
		wb.sh_drop(item.tooltip)
	}
	clear(&v.items)
}

@(private = "file")
Group :: struct {
	resource: base.Uri, // borrowed
	name:     string,
	markers:  [dynamic]platform.Marker,
}

@(private = "file")
by_severity_and_place :: proc(a, b: platform.Marker) -> bool {
	if order := platform.marker_severity_compare(a.severity, b.severity); order != 0 do return order < 0
	if a.start_line_number != b.start_line_number do return a.start_line_number < b.start_line_number
	if a.start_column != b.start_column do return a.start_column < b.start_column
	if a.end_line_number != b.end_line_number do return a.end_line_number < b.end_line_number
	return a.end_column < b.end_column
}

@(private = "file")
update_view :: proc(v: ^Problems_View) {
	if v.p == nil || !v.view.visible do return
	a := context.temp_allocator
	filter := filter_parse(v.w, v.p.filter)
	defer filter_destroy(&filter)

	read := platform.Marker_Read_Options{severities = SEVERITIES}
	active := active_model(v.w)
	if filter.active_file && active != nil do read.resource = active.uri
	markers := platform.marker_service_read(v.w.services.markers, read, a)
	if filter.active_file && active == nil do markers = nil

	groups := make([dynamic]^Group, a)
	by_uri := make(map[string]^Group, a)
	total := 0
	for m in markers {
		if m.resource.scheme == "output" do continue
		total += 1
		key := uri_key(m.resource)
		g := by_uri[key]
		if g == nil {
			g = new(Group, a)
			g.resource, g.name, g.markers.allocator = m.resource, base_name(m.resource), a
			by_uri[key] = g
			append(&groups, g)
		}
		append(&g.markers, m)
	}
	shown := 0
	kept := make([dynamic]^Group, a)
	for g in groups {
		match := filter_resource(&filter, g.resource, g.name)
		if match == .Hidden do continue
		n := 0
		for &m in g.markers do if filter_severity_and_source(&filter, &m) && (match == .All || filter_words(&filter, &m)) {
			g.markers[n] = m
			n += 1
		}
		if n == 0 do continue
		resize(&g.markers, n)
		slice.stable_sort_by(g.markers[:], by_severity_and_place)
		shown += n
		append(&kept, g)
	}
	slice.stable_sort_by(kept[:], proc(a, b: ^Group) -> bool {
		if order := platform.marker_severity_compare(a.markers[0].severity, b.markers[0].severity); order != 0 do return order < 0
		return a.resource.path < b.resource.path
	})

	// Problems of a language server can be many: the rows are cheap, but the texts are copied
	clear_items(v)
	nodes := make([dynamic]Key_Node, a)
	for g in kept {
		label := relative_label(v.w, g.resource)
		directory := label[:max(strings.last_index_byte(label, '/'), 0)]
		icon := icons.file_icon_for_path(g.name)
		parent := len(nodes)
		uri := uri_key(g.resource)
		append(&nodes, Key_Node{uri, -1, len(v.items)})
		append(&v.items, Problem {
			kind = .Resource, parent = -1, resource = base.uri_clone(g.resource, heap()), label = wb.sh_clone(g.name),
			detail = fmt.aprintf("%s  %d", directory, len(g.markers), allocator = heap()) if directory != "" else fmt.aprintf("%d", len(g.markers), allocator = heap()),
			tooltip = wb.sh_clone(label), icon = icon.name if icon != nil else "",
		})
		previous := ""
		repeats := 0
		for m in g.markers {
			key := fmt.tprintf("%s#%s", uri, platform.marker_data_make_key(m.data, a))
			// Two servers can say the same
			if key == previous do repeats += 1
			else do repeats = 0
			previous = key
			if repeats > 0 do key = fmt.tprintf("%s %d", key, repeats)
			at := len(nodes)
			append(&nodes, Key_Node{key, parent, len(v.items)})
			append(&v.items, problem_of(m))
			for r, i in m.related_information {
				append(&nodes, Key_Node{fmt.tprintf("%s>%d", key, i), at, len(v.items)})
				append(&v.items, Problem {
					kind = .Related, parent = at, resource = base.uri_clone(r.resource, heap()), range = {r.start_line_number, r.start_column, r.end_line_number, r.end_column},
					label = wb.sh_clone(r.message), icon = "references", color = "var(--vscode-descriptionForeground)",
					detail = fmt.aprintf("%s [Ln %d, Col %d]", base_name(r.resource), r.start_line_number, r.start_column, allocator = heap()),
					tooltip = fmt.aprintf("%s\n%s", r.message, relative_label(v.w, r.resource), allocator = heap()),
				})
			}
		}
	}
	v.target = -1
	v.shown, v.total = shown, total
	key_tree_set(v.tree, nodes[:])
	update_message(v)
	reveal_active(v)
}

@(private = "file")
problem_of :: proc(m: platform.Marker) -> (item: Problem) {
	item = {kind = .Marker, resource = base.uri_clone(m.resource, heap()), marker = platform.marker_data_clone(m.data, heap()), range = marker_range(m.data)}
	line := first_line(m.message)
	item.label = strings.concatenate({line, " …"}, heap()) if len(line) < len(strings.trim_space(m.message)) else wb.sh_clone(line)
	origin := m.source
	if m.code.value != "" do origin = fmt.tprintf("%s(%s)", m.source, m.code.value)
	place := fmt.tprintf("[Ln %d, Col %d]", m.start_line_number, m.start_column)
	item.detail = strings.concatenate({origin, " ", place}, heap()) if origin != "" else wb.sh_clone(place)
	item.tooltip = strings.concatenate({m.message, "\n", item.detail}, heap())
	switch m.severity {
	case .Error: item.icon, item.color = "error", "var(--vscode-problemsErrorIcon-foreground)"
	case .Warning: item.icon, item.color = "warning", "var(--vscode-problemsWarningIcon-foreground)"
	case .Info, .Hint: item.icon, item.color = "info", "var(--vscode-problemsInfoIcon-foreground)"
	}
	return
}

@(private = "file")
is_filtering :: proc(p: ^Problems) -> bool {
	f := p.filter
	return f.text != "" || !f.errors || !f.warnings || !f.infos || f.hide_excluded
}

@(private = "file")
update_message :: proc(v: ^Problems_View) {
	f := &v.p.filter
	count := dom.next_element(v.input.element.parent)
	dom.set_text_utf8(count, fmt.tprintf("Showing %d of %d", v.shown, v.total) if v.shown != v.total else "")
	dom.toggle_class(dom.next_element(count), "active", !f.errors || !f.warnings || !f.infos || f.active_file || f.hide_excluded)
	wb.sh_show(v.message, v.shown == 0)
	wb.sh_show(v.body, v.shown > 0)
	if v.shown > 0 do return
	dom.clear_children(v.message)
	text := wb.sh_append(v.message, "", "span")
	if v.total > 0 || is_filtering(v.p) && !f.active_file {
		dom.set_text_utf8(text, "No results found with provided filter criteria." if v.total > 0 else "No problems have been detected in the workspace.")
		if v.total == 0 do return
		link := wb.sh_append(v.message, "monaco-link", "a")
		dom.set_attribute(link, "tabindex", "0")
		dom.set_attribute(link, "role", "button")
		dom.set_text_utf8(link, "Clear Filters")
		// The element ends with the next message, and its listeners with it
		dom.add_listener(link, .Click, v, proc(data: rawptr, _: ^dom.Event) {clear_filters(cast(^Problems_View)data)})
		dom.add_listener(link, .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {if e.key == "Enter" || e.key == " " do clear_filters(cast(^Problems_View)data)})
		return
	}
	dom.set_text_utf8(text, "No problems have been detected in the current file." if f.active_file else "No problems have been detected in the workspace.")
}

@(private = "file")
clear_filters :: proc(v: ^Problems_View) {
	if v.p == nil do return
	wb.sh_drop(v.p.filter.text)
	v.p.filter = PROBLEMS_FILTER_DEFAULT
	base_ui.input_box_set_value(v.input, "")
	wb.sh_clear_timer(&v.timer)
	// Later: the link that led here is inside of the message
	base.main_queue_post(rawptr(uintptr(v.w.id)), proc(data: rawptr) {
		w := wb.application_get_window(int(uintptr(data)))
		if w == nil do return
		if p := problems_of(w); p != nil do filter_changed(p)
	})
}

@(private = "file")
reveal_active :: proc(v: ^Problems_View) {
	if !v.view.visible || !wb.sh_bool(v.w, AUTO_REVEAL_SETTING, true) || wb.view_has_focus(v.view) do return
	model := active_model(v.w)
	if model == nil do return
	selected := key_tree_selected(v.tree)
	key := uri_key(model.uri)
	for n, i in v.tree.nodes {
		if n.parent >= 0 || n.id != key do continue
		// A problem of this file stays selected
		for at := selected; at >= 0; at = v.tree.nodes[at].parent do if at == i do return
		key_tree_reveal(v.tree, i)
		return
	}
}

@(private = "file")
open_problem :: proc(v: ^Problems_View, node: int, how: Reveal) {
	item := item_of(v, node)
	if item == nil do return
	open_at(v.w, item.resource, item.range if item.kind != .Resource else nil, how)
}

// Files and markers as JSON, like in the problem matchers of other tools.
@(private = "file")
copy_problem :: proc(v: ^Problems_View, node: int) {
	item := item_of(v, node)
	if item == nil do return
	a := context.temp_allocator
	if item.kind == .Related {
		copy_text(v.w, item.label)
		return
	}
	list := base.js_array_create(a)
	for n, i in v.tree.nodes {
		other := &v.items[n.item]
		if other.kind != .Marker || i != node && n.parent != node do continue
		m := &other.marker
		o := base.js_object_create(a)
		base.js_object_set(o, "resource", base.js_string(other.resource.path, a))
		if m.code.value != "" do base.js_object_set(o, "code", base.js_string(m.code.value, a))
		base.js_object_set(o, "severity", f64(m.severity))
		base.js_object_set(o, "message", base.js_string(m.message, a))
		if m.source != "" do base.js_object_set(o, "source", base.js_string(m.source, a))
		base.js_object_set(o, "startLineNumber", f64(m.start_line_number))
		base.js_object_set(o, "startColumn", f64(m.start_column))
		base.js_object_set(o, "endLineNumber", f64(m.end_line_number))
		base.js_object_set(o, "endColumn", f64(m.end_column))
		append(&list.items, base.Js_Value(o))
	}
	copy_text(v.w, base.js_value_stringify(list, allocator = a))
}

// ---- Quick fixes

@(private = "file")
show_fixes :: proc(v: ^Problems_View, node: int) {
	item := item_of(v, node)
	if item == nil || item.kind != .Marker do return
	if v.fixing != nil do fix_request_end(v.fixing)
	v.fixing = fix_request_start(v, item.resource, item.range, element_anchor(key_tree_anchor(v.tree, node)))
}
