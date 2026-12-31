// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{repl,replViewer,replFilter}.ts (MIT).
// The view "Debug Console": a filter, the output of one session as a list with rows of any height, and an input for expressions.
package wb_debug

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
REPL_CONTAINER :: "workbench.panel.repl"
@(private)
REPL_VIEW :: "workbench.panel.repl.view"

@(private = "file")
HISTORY_KEY :: "debug.repl.history"
@(private = "file")
FILTER_KEY :: "debug.repl.filterValue"
@(private = "file")
MAX_HISTORY :: 100
@(private = "file")
REFRESH_MS :: 50

@(private = "file")
Row_Key :: struct {
	item: int,
	e:    Handle, // 0 = the row of the item itself
}

@(private = "file")
Row :: struct {
	v:       ^Console_View,
	key:     Row_Key,
	depth:   int,
	version: u64,
	height:  f64, // 0 = not measured
	used:    int, // the refresh that saw it
}

@(private)
Console_View :: struct {
	d:            ^Debug,
	view:         ^wb.View,
	root:         ^dom.Element, // retained
	filter_row:   ^dom.Element,
	filter:       ^base_ui.Input_Box,
	filter_count: ^dom.Element,
	presets:      ^dom.Element,
	selector:     ^dom.Element,
	list_host:    ^dom.Element,
	list:         ^platform_ui.Workbench_List,
	input_row:    ^dom.Element,
	input:        ^Code_Input,
	session:      Handle, // the one that is shown
	console:      ^Console, // a reference
	rows:         map[Row_Key]^Row,
	order:        [dynamic]^Row,
	open:         map[Handle]struct{}, // expressions
	history:      [dynamic]string, // owned; the newest last
	history_at:   int,
	draft:        string, // owned: what was typed before the history was used
	setting_text: bool,
	timer:        base.Timer,
	visible:      bool,
	stale:        bool,
	refreshes:    int,
	width, height: f64,
	word_wrap:    bool,
	store:        base.Disposable_Store,
	focus:        base_ui.Focus_Tracker,
	target:       Row_Key, // of the menu
}

@(private)
console_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	d := debug_of(w)
	h := heap()
	v := wb.sh_new(Console_View)
	v.d, v.view = d, view
	v.rows.allocator, v.order.allocator, v.open.allocator, v.history.allocator, v.store.items.allocator = h, h, h, h, h
	d.views.console = v
	load_history(v)

	v.root = wb.sh_element(w.doc, "repl debug-repl")
	dom.append_child(view.body, v.root)
	v.filter_row = wb.sh_append(v.root, "repl-filter")
	v.selector = wb.sh_append(v.filter_row, "repl-session")
	dom.set_attribute(v.selector, "role", "button")
	dom.set_attribute(v.selector, "tabindex", "0")
	wb.sh_listen(&v.store, v.selector, .Click, v, proc(data: rawptr, _: ^dom.Event) {select_session_menu((^Console_View)(data))})
	holder := wb.sh_append(v.filter_row, "repl-filter-input")
	v.filter = base_ui.input_box_create(holder, platform_ui.context_view_provider(w.services), {
		placeholder = "Filter (e.g. text, !exclude, \\escape)", aria_label = "Filter debug console", input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES,
	})
	if text, ok := platform.storage_service_get(w.services.storage, FILTER_KEY, .Workspace); ok do base_ui.input_box_set_value(v.filter, text)
	base.store_add(&v.store, base.subscribe(&v.filter.on_did_change, v, proc(data: rawptr, value: string) {
		v := (^Console_View)(data)
		s := v.d.w.services.storage
		if value != "" do platform.storage_service_store(s, FILTER_KEY, value, .Workspace, .User)
		else do platform.storage_service_remove(s, FILTER_KEY, .Workspace)
		refresh(v)
		to_end(v)
	}))
	v.filter_count = wb.sh_append(v.filter_row, "repl-filter-count")
	v.presets = wb.sh_append(v.filter_row, "repl-filter-presets")
	dom.set_attribute(v.presets, "role", "button")
	dom.set_attribute(v.presets, "aria-label", "Filter Presets")
	wb.sh_icon(v.presets, {id = "filter"})
	wb.sh_listen(&v.store, v.presets, .Click, v, proc(data: rawptr, _: ^dom.Event) {presets_menu((^Console_View)(data))})

	v.list_host = wb.sh_append(v.root, "repl-tree")
	labels := base_ui.List_Accessibility_Provider {
		view = {data = v},
		get_aria_label = proc(data: rawptr, element: rawptr) -> base_ui.List_Aria_Label {return clipped(row_text((^Row)(element)), 2000)},
		get_widget_aria_label = proc(_: rawptr) -> base_ui.List_Aria_Label {return "Debug Console"},
	}
	v.list = platform_ui.workbench_list_create(w.services, "DebugRepl", v.list_host, {
		data = v,
		get_height = proc(_: rawptr, element: rawptr) -> f64 {
			row := (^Row)(element)
			return row.height if row.height > 0 else 18
		},
		get_template_id = proc(_: rawptr, _: rawptr) -> string {return "row"},
		has_dynamic_height = proc(_: rawptr, _: rawptr) -> bool {return true},
		set_dynamic_height = proc(_: rawptr, element: rawptr, height: f64) {(^Row)(element).height = height},
	}, {{
		data = v, template_id = "row",
		render_template = row_create,
		render_element = proc(_: rawptr, element: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {row_show((^Row_View)(template_data), (^Row)(element))},
		dispose_element = proc(_: rawptr, _: rawptr, _: int, template_data: rawptr, _: base_ui.List_Element_Render_Details) {(^Row_View)(template_data).key = {}},
		dispose_template = proc(_: rawptr, template_data: rawptr) {row_destroy((^Row_View)(template_data))},
	}}, {
		support_dynamic_heights = true, set_row_line_height = false, multiple_selection_support = false, type_navigation_enabled = false,
		context_keys = view.context_keys,
		accessibility_provider = labels,
	})
	base.store_add(&v.store, base.subscribe(&v.list.list.on_context_menu, v, proc(data: rawptr, e: base_ui.List_Context_Menu_Event) {
		v := (^Console_View)(data)
		if e.browser_event != nil {
			dom.prevent_default(e.browser_event)
			dom.stop_propagation(e.browser_event)
		}
		v.target = (^Row)(e.element).key if e.element != nil else {}
		wb.popup_menu_show(v.d.w, {menu = platform.MENU_DEBUG_CONSOLE_CONTEXT, context_keys = v.view.context_keys, anchor = e.anchor})
	}))
	wb.sh_listen(&v.store, v.list_host, .Key_Down, v, on_list_key)

	v.input_row = wb.sh_append(v.root, "repl-input-wrapper")
	chevron := wb.sh_append(v.input_row, "repl-input-chevron")
	wb.sh_icon(chevron, {id = "arrow-small-right"})
	v.input = code_input_create(d, v.input_row, view.context_keys, "Debug Console", "Evaluate an expression", 10, v, on_input)
	v.input.history = v.history[:]
	base.store_add(&v.store, base.subscribe(&v.input.editor.on_did_change_cursor_position, v, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {update_edges((^Console_View)(data))}))
	base_ui.focus_tracker_init(&v.focus, v.root)
	base.store_add(&v.store, base.subscribe(&v.focus.on_did_focus, v, proc(data: rawptr, _: struct{}) {put((^Console_View)(data).d, .In_Repl, true)}))
	base.store_add(&v.store, base.subscribe(&v.focus.on_did_blur, v, proc(data: rawptr, _: struct{}) {put((^Console_View)(data).d, .In_Repl, false)}))

	base.store_add(&v.store, base.subscribe(&d.on_did_change, v, proc(data: rawptr, c: Change) {
		v := (^Console_View)(data)
		if .Focus in c.kinds || .Sessions in c.kinds do follow_focus(v)
		if c.kinds & {.Console, .Sessions, .State, .Variables} != {} do schedule(v)
	}))
	base.store_add(&v.store, base.subscribe(&w.services.configuration.on_did_change_configuration, v, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		v := (^Console_View)(data)
		if wb.sh_affects(e, "debug.console") do apply_settings(v)
	}))
	apply_settings(v)
	follow_focus(v)
	return {data = v, layout = layout, focus = proc(data: rawptr) {code_input_focus((^Console_View)(data).input)}, set_visible = set_visible, destroy = destroy}
}

@(private = "file")
destroy :: proc(data: rawptr) {
	v := (^Console_View)(data)
	v.d.views.console = nil
	put(v.d, .In_Repl, false)
	wb.sh_clear_timer(&v.timer)
	base.store_destroy(&v.store)
	base_ui.focus_tracker_destroy(&v.focus)
	platform_ui.workbench_list_destroy(v.list)
	code_input_destroy(v.input)
	base_ui.input_box_destroy(v.filter)
	for _, row in v.rows do free(row, heap())
	delete(v.rows)
	delete(v.order)
	delete(v.open)
	for h in v.history do wb.sh_drop(h)
	delete(v.history)
	wb.sh_drop(v.draft)
	console_release(v.console)
	wb.sh_release(cast(^^dom.Node)&v.root)
	wb.sh_free_later(v)
}

@(private = "file")
set_visible :: proc(data: rawptr, visible: bool) {
	v := (^Console_View)(data)
	v.visible = visible
	if visible && v.stale do refresh(v)
}

@(private = "file")
layout :: proc(data: rawptr, width, height: f64) {
	v := (^Console_View)(data)
	v.width, v.height = width, height
	input := code_input_layout(v.input, width - 34)
	dom.style_set_px(v.input_row, .Height, input)
	filter := 32.0
	list := max(height - filter - input - 6, 0)
	dom.style_set_px(v.list_host, .Height, list)
	at_end := is_at_end(v)
	base_ui.list_layout(v.list.list, list, width)
	if at_end do to_end(v)
}

@(private = "file")
apply_settings :: proc(v: ^Console_View) {
	w := v.d.w
	size := input_font_size(w)
	line := wb.sh_number(w, "debug.console.lineHeight", 0)
	if line <= 0 do line = f64(int(size * 1.4 + 0.5))
	dom.style_set_property(v.root, "--vscode-repl-font-size", fmt.tprintf("%.1fpx", size))
	dom.style_set_property(v.root, "--vscode-repl-line-height", fmt.tprintf("%.1fpx", line))
	dom.style_set_property(v.root, "--vscode-repl-font-family", input_font_family(w))
	v.word_wrap = wb.sh_bool(w, "debug.console.wordWrap", true)
	dom.toggle_class(v.list_host, "word-wrap", v.word_wrap)
	presets := js_presets(v)
	wb.sh_show(v.presets, presets != nil && presets.props.count > 0)
	for _, row in v.rows do row.height = 0
	base_ui.list_rerender(v.list.list)
	if v.width > 0 do layout(v, v.width, v.height)
}

// ---- Which session

@(private = "file")
follow_focus :: proc(v: ^Console_View) {
	s := focused_session(v.d)
	if s != nil && s.console != nil && s.console != v.console do console_view_show(v, s)
	else if s != nil && s.console == v.console do v.session = s.handle
	else if get_session(v.session) == nil {
		// The last one that is left
		#reverse for other in v.d.sessions do if other.console != nil {
			console_view_show(v, other)
			return
		}
		v.session = 0
	}
	update_state(v)
}

@(private)
console_view_show :: proc(v: ^Console_View, s: ^Session) {
	v.session = s.handle
	if s.console != v.console {
		console_release(v.console)
		v.console = s.console
		v.console.refs += 1
		clear(&v.open)
	}
	update_state(v)
	refresh(v)
	to_end(v)
}

@(private = "file")
consoles :: proc(d: ^Debug) -> []^Session {
	out := make([dynamic]^Session, context.temp_allocator)
	for s in d.sessions do if s.own_console do append(&out, s)
	return out[:]
}

@(private = "file")
update_state :: proc(v: ^Console_View) {
	s := get_session(v.session)
	several := len(consoles(v.d)) > 1
	wb.sh_show(v.selector, several)
	if several {
		dom.clear_children(v.selector)
		label := wb.sh_append(v.selector, "repl-session-name", "span")
		dom.set_text_utf8(label, one_line(session_label(s), 200) if s != nil else "")
		wb.sh_icon(v.selector, {id = "chevron-down"})
	}
	active := s != nil && !s.ended
	dom.toggle_class(v.input_row, "inactive", !active)
	options: ec.Editor_Options
	options.values[.Read_Only] = !active
	options.values[.Placeholder] = "Evaluate an expression" if active else "Please start a debug session to evaluate expressions"
	options.values[.Accept_Suggestion_On_Enter] = wb.sh_string(v.d.w, "debug.console.acceptSuggestionOnEnter", "off")
	eb.code_editor_update_options(v.input.editor, &options)
}

@(private = "file")
select_session_menu :: proc(v: ^Console_View) {
	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	for s in consoles(v.d) do append(&entries, Menu_Entry{id = s.id, label = one_line(session_label(s), 200), checked = s.console == v.console})
	menu_show(v.d.w, entries[:], v.selector, to_data(v.d.handle), proc(data: rawptr, id: string) {
		d := get_debug(to_handle(data))
		if d == nil do return
		if s := session_by_id(d, id); s != nil do console_select(d, s)
	})
}

// Focuses the session, and with it its console.
@(private)
console_select :: proc(d: ^Debug, s: ^Session) {
	if !s.ended do focus(d, nil, nil, s, {explicit = true})
	if d.views.console != nil do console_view_show(d.views.console, s)
}

@(private)
console_step :: proc(d: ^Debug, step: int) {
	v := d.views.console
	list := consoles(d)
	if v == nil || len(list) == 0 do return
	at := 0
	for s, i in list do if s.console == v.console do at = i
	console_select(d, list[(at + step + len(list)) % len(list)])
	code_input_focus(v.input)
}

// ---- Filter

@(private = "file")
js_presets :: proc(v: ^Console_View) -> ^base.Js_Object {
	return platform.configuration_service_get_value(v.d.w.services.configuration, "debug.console.filters").(^base.Js_Object) or_else nil
}

@(private = "file")
presets_menu :: proc(v: ^Console_View) {
	o := js_presets(v)
	if o == nil do return
	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for {
		name, value := base.js_map_next(&o.props, &cursor) or_break
		if _, ok := value.(string); ok do append(&entries, Menu_Entry{id = name, label = name})
	}
	menu_show(v.d.w, entries[:], v.presets, to_data(v.d.handle), proc(data: rawptr, id: string) {
		d := get_debug(to_handle(data))
		if d == nil || d.views.console == nil do return
		v := d.views.console
		base_ui.input_box_set_value(v.filter, js_text(js_presets(v), id))
		base_ui.input_box_focus(v.filter)
	})
}

@(private = "file")
Pattern :: struct {
	text:    string, // lower case
	exclude: bool,
}

@(private = "file")
filter_patterns :: proc(text: string) -> []Pattern {
	out := make([dynamic]Pattern, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	exclude, started := false, false
	flush :: proc(out: ^[dynamic]Pattern, b: ^strings.Builder, exclude: bool) {
		word := strings.to_lower(strings.trim_space(strings.to_string(b^)), context.temp_allocator)
		if word != "" do append(out, Pattern{word, exclude})
		strings.builder_reset(b)
	}
	for i := 0; i < len(text); i += 1 {
		c := text[i]
		switch {
		case c == '\\' && i + 1 < len(text):
			i += 1
			strings.write_byte(&b, text[i])
			started = true
		case c == ',':
			flush(&out, &b, exclude)
			exclude, started = false, false
		case c == '!' && !started:
			exclude, started = true, true
		case:
			if c != ' ' do started = true
			strings.write_byte(&b, c)
		}
	}
	flush(&out, &b, exclude)
	return out[:]
}

@(private = "file")
passes :: proc(patterns: []Pattern, text: string) -> bool {
	low := strings.to_lower(ansi_plain(text), context.temp_allocator)
	includes, matched := false, false
	for p in patterns {
		found := strings.contains(low, p.text)
		if p.exclude {
			if found do return false
			continue
		}
		includes = true
		if found do matched = true
	}
	return matched || !includes
}

// ---- Rows

@(private = "file")
schedule :: proc(v: ^Console_View) {
	if !v.visible {
		v.stale = true
		return
	}
	if v.timer == {} do v.timer = base.set_timeout(REFRESH_MS, v, proc(data: rawptr) {
		v := (^Console_View)(data)
		v.timer = {}
		refresh(v)
	})
}

@(private = "file")
is_at_end :: proc(v: ^Console_View) -> bool {
	l := v.list.list
	return base_ui.list_get_scroll_top(l) + base_ui.list_render_height(l) >= base_ui.list_scroll_height(l) - 2
}

@(private = "file")
to_end :: proc(v: ^Console_View) {
	base_ui.list_set_scroll_top(v.list.list, base_ui.list_scroll_height(v.list.list))
	// The new rows get their heights only when they are drawn
	base.set_timeout(0, to_data(v.d.handle), proc(data: rawptr) {
		d := get_debug(to_handle(data))
		if d != nil && d.views.console != nil do base_ui.list_set_scroll_top(d.views.console.list.list, base_ui.list_scroll_height(d.views.console.list.list))
	})
}

@(private = "file")
add_row :: proc(v: ^Console_View, order: ^[dynamic]^Row, key: Row_Key, depth: int, version: u64) {
	row := v.rows[key]
	if row == nil {
		row = wb.sh_new(Row)
		row.v, row.key, row.version = v, key, version
		v.rows[key] = row
	}
	if row.version != version || row.depth != depth {
		row.version = version
		row.height = 0
		row.used = -v.refreshes // shown again below
	} else do row.used = v.refreshes
	row.depth = depth
	append(order, row)
}

@(private = "file")
expression_version :: proc(v: ^Console_View, e: ^Expression) -> u64 {
	return u64(uintptr(raw_data(e.value))) * 31 + u64(len(e.value)) * 8 + u64(e.busy) * 4 + u64(e.handle in v.open) * 2 + u64(expression_has_children(e))
}

@(private = "file")
add_children :: proc(v: ^Console_View, order: ^[dynamic]^Row, item: int, e: ^Expression, depth: int) {
	if depth > 64 do return
	for c in e.children {
		add_row(v, order, {item, c.handle}, depth, expression_version(v, c))
		if c.handle not_in v.open do continue
		expression_load(c)
		add_children(v, order, item, c, depth + 1)
	}
}

@(private = "file")
refresh :: proc(v: ^Console_View) {
	wb.sh_clear_timer(&v.timer)
	if !v.visible {
		v.stale = true
		return
	}
	v.stale = false
	v.refreshes += 1
	at_end := is_at_end(v)
	order := make([dynamic]^Row, 0, len(v.order) + 64, heap())
	patterns := filter_patterns(base_ui.input_box_value(v.filter))
	total, shown := 0, 0
	if c := v.console; c != nil {
		passing := make(map[int]struct{}, context.temp_allocator)
		if len(patterns) > 0 do #reverse for item in c.items {
			own := item.kind == .Input || item.kind == .Result || item.cleared || passes(patterns, item_text(item))
			if item.id not_in passing && !own do continue
			passing[item.id] = {}
			if item.parent != 0 do passing[item.parent] = {}
		}
		hidden := make(map[int]struct{}, context.temp_allocator) // closed groups and what is in them
		for item in c.items {
			total += 1
			if len(patterns) > 0 && item.id not_in passing do continue
			shown += 1
			if item.parent in hidden {
				if item.kind == .Group do hidden[item.id] = {}
				continue
			}
			version := u64(item.version) * 4 + u64(item.open) * 2
			if item.expression != nil do version += expression_version(v, item.expression) * 1024
			as_values := item.kind == .Values && strings.builder_len(item.text) == 0
			if !as_values do add_row(v, &order, {item = item.id}, item.depth, version)
			if item.kind == .Group && !item.open do hidden[item.id] = {}
			if item.expression != nil && item.open {
				expression_load(item.expression)
				add_children(v, &order, item.id, item.expression, item.depth + (0 if as_values else 1))
			}
		}
	}
	// Only what differs is changed in the list
	first := 0
	for first < len(order) && first < len(v.order) && order[first] == v.order[first] && order[first].used == v.refreshes do first += 1
	last_new, last_old := len(order), len(v.order)
	for last_new > first && last_old > first && order[last_new - 1] == v.order[last_old - 1] && order[last_new - 1].used == v.refreshes {
		last_new -= 1
		last_old -= 1
	}
	if first < last_new || first < last_old {
		elements := make([]rawptr, last_new - first, context.temp_allocator)
		for row, i in order[first:last_new] do elements[i] = row
		base_ui.list_splice(v.list.list, first, last_old - first, elements)
	}
	delete(v.order)
	v.order = order
	gone := make([dynamic]Row_Key, context.temp_allocator)
	for key, row in v.rows do if abs(row.used) != v.refreshes do append(&gone, key)
	for key in gone {
		free(v.rows[key], heap())
		delete_key(&v.rows, key)
	}
	dom.set_text_utf8(v.filter_count, fmt.tprintf("Showing %d of %d", shown, total) if len(patterns) > 0 && total > 0 else "")
	if at_end do to_end(v)
}

@(private = "file")
Row_View :: struct {
	v:         ^Console_View,
	key:       Row_Key,
	container: ^dom.Element,
	el:        ^dom.Element,
	store:     base.Disposable_Store,
}

@(private = "file")
row_create :: proc(data: rawptr, container: ^dom.Element) -> rawptr {
	r := wb.sh_new(Row_View)
	r.v, r.container = (^Console_View)(data), container
	r.store.items.allocator = heap()
	r.el = wb.sh_append(container, "repl-row")
	wb.sh_listen(&r.store, r.el, .Click, r, on_click)
	return r
}

@(private = "file")
row_destroy :: proc(r: ^Row_View) {
	base.store_destroy(&r.store)
	dom.destroy(r.el)
	wb.sh_free_later(r)
}

@(private = "file")
SEVERITY := [base.Severity]string{.Ignore = " ignore", .Info = " info", .Warning = " warn", .Error = " error"}

@(private = "file")
row_show :: proc(r: ^Row_View, row: ^Row) {
	v := r.v
	r.key = row.key
	dom.clear_children(r.el)
	dom.set_class_name(r.el, "repl-row")
	dom.style_set_px(r.el, .Padding_Left, 8 + f64(row.depth) * 12)
	item := console_item(v.console, row.key.item)
	if item == nil do return
	expandable, open := row_state(v, row.key)
	twistie := wb.sh_append(r.el, "repl-twistie")
	if expandable do wb.sh_icon(twistie, {id = "chevron-down" if open else "chevron-right"})
	if row.key.e != 0 {
		e := get_expression(row.key.e)
		if e != nil do expression_fill(wb.sh_append(r.el, "repl-content"), e, 64 * 1024, true)
		return
	}
	content := wb.sh_append(r.el, "repl-content output")
	switch item.kind {
	case .Output, .Group, .Values:
		dom.set_class_name(content, strings.concatenate({"repl-content output code", SEVERITY[item.severity]}, context.temp_allocator))
		if item.kind == .Group do dom.add_class(content, "group")
		text := strings.trim_suffix(strings.to_string(item.text), "\n")
		if text == "" do text = " "
		if item.count > 1 {
			badge := wb.sh_append(r.el, "repl-count")
			dom.set_text_utf8(badge, fmt.tprint(item.count))
			dom.insert_before(r.el, badge, content)
		}
		ansi_append(content, text, item.style)
		if item.place.key != "" && item.place.line > 0 {
			source := wb.sh_append(r.el, "repl-source")
			dom.dataset_set(source, "source", "true")
			dom.set_text_utf8(source, place_label(v, item.place))
		}
	case .Input:
		dom.add_class(content, "input")
		dom.clear_children(twistie)
		wb.sh_icon(twistie, {id = "arrow-small-right"})
		dom.set_text_utf8(content, strings.to_string(item.text))
	case .Result:
		dom.clear_children(twistie)
		if expandable do wb.sh_icon(twistie, {id = "chevron-down" if open else "chevron-right"})
		else do wb.sh_icon(twistie, {id = "arrow-small-left"})
		expression_fill(content, item.expression, 256 * 1024, true)
	}
}

@(private = "file")
place_label :: proc(v: ^Console_View, place: Console_Place) -> string {
	uri, ok := base.uri_parse(place.key, allocator = context.temp_allocator)
	name := base_name(uri) if ok else ""
	return fmt.tprintf("%s:%d", one_line(name, 200), place.line)
}

@(private = "file")
row_state :: proc(v: ^Console_View, key: Row_Key) -> (expandable, open: bool) {
	if key.e != 0 {
		e := get_expression(key.e)
		return e != nil && expression_has_children(e), key.e in v.open
	}
	item := console_item(v.console, key.item)
	if item == nil do return
	return item.kind == .Group || (item.expression != nil && expression_has_children(item.expression)), item.open
}

@(private = "file")
row_toggle :: proc(v: ^Console_View, key: Row_Key, open: Maybe(bool) = nil) {
	expandable, is_open := row_state(v, key)
	wanted := open.? or_else !is_open
	if !expandable || wanted == is_open do return
	if key.e != 0 {
		if wanted do v.open[key.e] = {}
		else do delete_key(&v.open, key.e)
	} else do console_item(v.console, key.item).open = wanted
	top := base_ui.list_get_scroll_top(v.list.list)
	refresh(v)
	base_ui.list_set_scroll_top(v.list.list, top)
}

@(private = "file")
row_text :: proc(row: ^Row) -> string {
	if row.key.e != 0 {
		e := get_expression(row.key.e)
		return expression_text(e) if e != nil else ""
	}
	item := console_item(row.v.console, row.key.item)
	return ansi_plain(item_text(item)) if item != nil else ""
}

@(private = "file")
on_click :: proc(data: rawptr, e: ^dom.Event) {
	r := (^Row_View)(data)
	v := r.v
	s := get_session(v.session)
	if link_clicked(v.d.w, folder_of_session(s) if s != nil else nil, e) do return
	if !dom.selection_is_collapsed(v.d.w.doc) do return // the user selects text
	item := console_item(v.console, r.key.item)
	if item == nil do return
	if el := e.target; el != nil && dom.has_class(el, "repl-source") {
		if uri, parsed := base.uri_parse(item.place.key, allocator = context.temp_allocator); parsed do open_at(v.d.w, uri, ec.Range{item.place.line, max(item.place.column, 1), item.place.line, max(item.place.column, 1)})
		return
	}
	if x := get_expression(r.key.e); x != nil && x.lazy {
		expression_evaluate_lazy(x)
		return
	}
	if expandable, _ := row_state(v, r.key); expandable do row_toggle(v, r.key)
	else do code_input_focus(v.input)
}

@(private = "file")
on_list_key :: proc(data: rawptr, e: ^dom.Event) {
	v := (^Console_View)(data)
	focused := base_ui.list_get_focused_elements(v.list.list)
	if len(focused) == 0 do return
	key := (^Row)(focused[0]).key
	switch e.key {
	case "ArrowRight": row_toggle(v, key, true)
	case "ArrowLeft": row_toggle(v, key, false)
	case "Enter", " ": row_toggle(v, key)
	case: return
	}
	dom.prevent_default(e)
	dom.stop_propagation(e)
}

// ---- Input

@(private = "file")
load_history :: proc(v: ^Console_View) {
	list := platform.storage_service_get_object(v.d.w.services.storage, HISTORY_KEY, .Workspace, context.temp_allocator)
	for text in js_strings(list) do append(&v.history, wb.sh_clone(text))
	v.history_at = len(v.history)
}

@(private = "file")
on_input :: proc(data: rawptr) {
	v := (^Console_View)(data)
	if v.input == nil do return // while it is made
	if !v.setting_text do v.history_at = len(v.history)
	if v.width > 0 do layout(v, v.width, v.height)
	update_edges(v)
}

// Whether the arrow keys leave the text.
@(private = "file")
update_edges :: proc(v: ^Console_View) {
	at, ok := eb.code_editor_get_position(v.input.editor).?
	if !ok do return
	put(v.d, .Repl_At_Start, at.line_number == 1)
	put(v.d, .Repl_At_End, at.line_number == ec.text_model_get_line_count(v.input.model))
}

@(private)
console_history :: proc(v: ^Console_View, previous: bool) {
	if v.history_at == len(v.history) do wb.sh_assign(&v.draft, code_input_text(v.input))
	at := v.history_at + (-1 if previous else 1)
	if at < 0 || at > len(v.history) do return
	v.history_at = at
	v.setting_text = true
	code_input_set_text(v.input, v.history[at] if at < len(v.history) else v.draft)
	v.setting_text = false
}

@(private)
console_accept :: proc(v: ^Console_View) {
	text := strings.clone(code_input_text(v.input), context.temp_allocator)
	if strings.trim_space(text) == "" do return
	if !console_send(v, text) do return
	code_input_set_text(v.input, "")
}

// Evaluates a text as if the user wrote it.
@(private)
console_send :: proc(v: ^Console_View, text: string) -> bool {
	s := get_session(v.session)
	if s == nil || s.ended do return false
	for h, i in v.history do if h == text {
		wb.sh_drop(h)
		ordered_remove(&v.history, i)
		break
	}
	append(&v.history, wb.sh_clone(text))
	for len(v.history) > MAX_HISTORY {
		wb.sh_drop(v.history[0])
		ordered_remove(&v.history, 0)
	}
	v.history_at = len(v.history)
	v.input.history = v.history[:]
	list := base.js_array_create(context.temp_allocator)
	for h in v.history do append(&list.items, base.js_string(h, context.temp_allocator))
	platform.storage_service_store(v.d.w.services.storage, HISTORY_KEY, list, .Workspace, .User)
	console_evaluate(s, text)
	refresh(v)
	to_end(v)
	return true
}

// ---- Commands

@(private)
console_view_clear :: proc(v: ^Console_View) {
	if v.console != nil do console_clear(v.console)
	code_input_focus(v.input)
}

@(private)
console_view_collapse :: proc(v: ^Console_View) {
	if v.console == nil do return
	clear(&v.open)
	for item in v.console.items do if item.kind != .Values || strings.builder_len(item.text) > 0 do item.open = false
	refresh(v)
}

@(private)
console_view_copy :: proc(v: ^Console_View, everything: bool) {
	w := v.d.w
	if everything {
		if v.console != nil do copy_text(w, console_text(v.console))
		return
	}
	if selected := dom.selection_text(w.doc, context.temp_allocator); len(selected) > 0 {
		platform.clipboard_service_write_text(w.services.clipboard, selected)
		return
	}
	if row := v.rows[v.target]; row != nil do copy_text(w, strings.trim_suffix(row_text(row), "\n"))
}

@(private)
console_view_paste :: proc(v: ^Console_View) {
	text := platform.clipboard_service_read_text(v.d.w.services.clipboard, allocator = context.temp_allocator)
	at := eb.code_editor_get_position(v.input.editor).? or_else {1, 1}
	eb.code_editor_execute_edits(v.input.editor, "debug", {{range = {at.line_number, at.column, at.line_number, at.column}, text = text}})
	code_input_focus(v.input)
}

@(private)
console_view_focus_filter :: proc(v: ^Console_View) {
	base_ui.input_box_focus(v.filter)
	base_ui.input_box_select(v.filter)
}
