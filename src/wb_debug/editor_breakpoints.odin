// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/breakpointEditorContribution.ts (MIT).
// Breakpoints in the margin of the editors: icons, clicks, the menu, and the places inside of a line that can have one.
package wb_debug

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dap"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

// What the package keeps for one code editor of the window.
@(private)
Editor_Debug :: struct {
	d:           ^Debug,
	id:          int, // for callbacks that may come after the editor has gone
	editor:      ^eb.Code_Editor,
	store:       base.Disposable_Store,

	marks:       eb.Editor_Decorations_Collection,
	mark_list:   [dynamic]Mark, // in the order of `marks`
	candidates:  eb.Editor_Decorations_Collection,
	hint:        eb.Editor_Decorations_Collection,
	hint_line:   int, // 0 = none
	inline_marks: [dynamic]^Inline_Mark,
	busy:        bool, // the decorations change because of this package
	timer:       base.Timer,
	asked:       int, // serial of the question for candidates
	widget:      ^Breakpoint_Widget,

	frames:      eb.Editor_Decorations_Collection,
	values:      eb.Editor_Decorations_Collection,
	values_timer: base.Timer,
	hover:       Hover,
	exception:   ^Exception_Widget,
	exception_closed: Handle, // the user closed the widget of this frame
}

@(private)
Mark :: struct {
	id:    string, // of the breakpoint; owned
	range: ec.Range,
	is_inline: bool,
}

@(private = "file")
last_editor: int

@(private)
editor_debug_by_id :: proc(d: ^Debug, id: int) -> ^Editor_Debug {
	for e in d.editors do if e.id == id do return e
	return nil
}

@(private)
editor_debug_of :: proc(d: ^Debug, editor: ^eb.Code_Editor) -> ^Editor_Debug {
	for e in d.editors do if e.editor == editor do return e
	return nil
}

@(private)
editor_debug_active :: proc(d: ^Debug) -> ^Editor_Debug {
	if d.w.editors.active_code_editor == nil do return nil
	return editor_debug_of(d, d.w.editors.active_code_editor(d.w.editors.data))
}

@(private)
editors_start :: proc(d: ^Debug) {
	service := d.w.editor_services.code_editors
	for e in service.code_editors do watch_editor(d, e)
	base.store_add(&d.store, base.subscribe(&service.on_code_editor_add, d, proc(data: rawptr, e: ^eb.Code_Editor) {watch_editor((^Debug)(data), e)}))
	base.store_add(&d.store, base.subscribe(&service.on_code_editor_remove, d, proc(data: rawptr, editor: ^eb.Code_Editor) {
		d := (^Debug)(data)
		for e, i in d.editors do if e.editor == editor {
			unordered_remove(&d.editors, i)
			editor_debug_destroy(e)
			return
		}
	}))
	base.store_add(&d.store, base.subscribe(&d.on_did_change, d, proc(data: rawptr, c: Change) {
		d := (^Debug)(data)
		for e in d.editors {
			if c.kinds & {.Breakpoints, .State} != {} do marks_schedule(e)
			if c.kinds & {.Focus, .Call_Stack} != {} do editor_frames_update(e)
			if c.kinds & {.Focus, .Variables} != {} do editor_values_schedule(e)
		}
		if c.kinds & {.Breakpoints, .Focus, .State} != {} do update_editor_keys(d)
	}))
	base.store_add(&d.store, base.subscribe(&d.w.editors.on_did_active_editor_change, d, proc(data: rawptr, _: struct{}) {update_editor_keys((^Debug)(data))}))
	base.store_add(&d.store, base.subscribe(&d.w.services.configuration.on_did_change_configuration, d, proc(data: rawptr, event: ^platform.Configuration_Change_Event) {
		d := (^Debug)(data)
		marks := wb.sh_affects(event, "debug.showBreakpointsInOverviewRuler", "debug.showInlineBreakpointCandidates", "debug.allowBreakpointsEverywhere")
		values := wb.sh_affects(event, "debug.inlineValues")
		for e in d.editors {
			if marks do marks_schedule(e)
			if values do editor_values_schedule(e)
		}
		if marks do update_editor_keys(d)
	}))
	update_editor_keys(d)
}

@(private)
editors_stop :: proc(d: ^Debug) {
	for e in d.editors do editor_debug_destroy(e)
	delete(d.editors)
	d.editors = {}
}

@(private = "file")
watch_editor :: proc(d: ^Debug, editor: ^eb.Code_Editor) {
	if editor.is_simple_widget || editor_debug_of(d, editor) != nil do return
	e := wb.sh_new(Editor_Debug)
	last_editor += 1
	e.d, e.editor, e.id = d, editor, last_editor
	h := heap()
	e.store.items.allocator, e.mark_list.allocator, e.inline_marks.allocator = h, h, h
	for c in ([?]^eb.Editor_Decorations_Collection{&e.marks, &e.candidates, &e.hint, &e.frames, &e.values}) do c.editor = editor
	append(&d.editors, e)
	base.store_add(&e.store, base.subscribe(&editor.on_did_change_model, e, proc(data: rawptr, _: ec.Model_Changed_Event) {
		e := (^Editor_Debug)(data)
		breakpoint_widget_close(e, false)
		marks_show(e)
		editor_model_changed(e)
		update_editor_keys(e.d)
	}))
	base.store_add(&e.store, base.subscribe(&editor.on_did_change_model_language, e, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		marks_schedule((^Editor_Debug)(data))
		update_editor_keys((^Editor_Debug)(data).d)
	}))
	base.store_add(&e.store, base.subscribe(&editor.on_did_change_model_decorations, e, proc(data: rawptr, _: ec.Model_Decorations_Changed_Event) {marks_follow((^Editor_Debug)(data))}))
	base.store_add(&e.store, base.subscribe(&editor.on_mouse_down, e, on_mouse_down))
	base.store_add(&e.store, base.subscribe(&editor.on_context_menu, e, on_context_menu))
	base.store_add(&e.store, base.subscribe(&editor.on_mouse_move, e, proc(data: rawptr, event: eb.Editor_Mouse_Event) {
		e := (^Editor_Debug)(data)
		line := 0
		#partial switch event.target.type {
		case .Gutter_Glyph_Margin, .Gutter_Line_Numbers: line = margin_line(e, event.target)
		}
		hint_show(e, line)
	}))
	base.store_add(&e.store, base.subscribe(&editor.on_mouse_leave, e, proc(data: rawptr, _: eb.Partial_Editor_Mouse_Event) {hint_show((^Editor_Debug)(data), 0)}))
	editor_session_start(e)
	marks_show(e)
	editor_model_changed(e)
}

@(private = "file")
editor_debug_destroy :: proc(e: ^Editor_Debug) {
	breakpoint_widget_close(e, false)
	wb.sh_clear_timer(&e.timer)
	base.store_destroy(&e.store)
	editor_session_stop(e)
	inline_marks_clear(e, false)
	inline_marks_clear(e, true)
	delete(e.inline_marks)
	marks_clear(e)
	delete(e.mark_list)
	for c in ([?]^eb.Editor_Decorations_Collection{&e.marks, &e.candidates, &e.hint, &e.frames, &e.values}) do eb.code_editor_decorations_collection_destroy(c)
	wb.sh_free_later(e)
}

@(private = "file")
marks_clear :: proc(e: ^Editor_Debug) {
	for m in e.mark_list do wb.sh_drop(m.id)
	clear(&e.mark_list)
}

@(private = "file")
marks_schedule :: proc(e: ^Editor_Debug) {
	if e.timer != {} do return
	e.timer = base.set_timeout(30, e, proc(data: rawptr) {
		e := (^Editor_Debug)(data)
		e.timer = {}
		marks_show(e)
	})
}

// The class of a codicon.
@(private)
icon_class :: proc(id: string) -> string {return fmt.tprintf("codicon codicon-%s", id)}

@(private)
code_message :: proc(text: string) -> base.Markdown_String {
	m: base.Markdown_String
	base.markdown_string_init(&m, allocator = context.temp_allocator)
	base.markdown_string_append_codeblock(&m, "", text)
	return m
}

// A column that shows an own icon inside of the line.
@(private = "file")
PLACEHOLDER := ec.Injected_Text_Options{content = "\u00a0", inline_class_name = "debug-breakpoint-placeholder", inline_class_name_affects_letter_spacing = true}

@(private = "file")
marks_show :: proc(e: ^Editor_Debug) {
	d := e.d
	model := eb.code_editor_get_model(e.editor)
	marks_clear(e)
	inline_marks_clear(e, false)
	if model == nil {
		inline_marks_clear(e, true)
		return
	}
	key := uri_key(model.uri)
	shown := make([dynamic]^Breakpoint, context.temp_allocator)
	last := ec.text_model_get_line_count(model)
	for b in d.breakpoints {
		if b.kind != .Source || b.temporary || breakpoint_shown_key(d, b) != key do continue
		line, _ := breakpoint_place(d, b)
		if line >= 1 && line <= last do append(&shown, b)
	}
	list := make([]ec.Model_Delta_Decoration, len(shown), context.temp_allocator)
	ruler := ec.Model_Decoration_Overview_Ruler_Options{color = base.Theme_Color{id = "debugIcon.breakpointForeground"}, position = .Left}
	in_ruler := wb.sh_bool(d.w, "debug.showBreakpointsInOverviewRuler")
	lines := make([dynamic]int, context.temp_allocator)
	for b, i in shown {
		line, column := breakpoint_place(d, b)
		first := max(ec.text_model_get_line_first_non_whitespace_column(model, line), 1)
		others := false
		for other in shown do if other != b {
			other_line, _ := breakpoint_place(d, other)
			if other_line == line do others = true
		}
		is_inline := b.column > 0 && (others || column > first)
		at := column if b.column > 0 && column > 0 else first
		range := ec.text_model_validate_range(model, {line, at, line, at + 1})
		icon, message := breakpoint_look(d, b)
		hover := make([dynamic]base.Markdown_String, context.temp_allocator)
		if message != "" do append(&hover, code_message(clipped(message, 2000)))
		if b.mode_label != "" do append(&hover, code_message(fmt.tprintf("Mode: %s", b.mode_label)))
		o := ec.Model_Decoration_Options {
			description                = "breakpoint-decoration",
			glyph_margin               = ec.Model_Decoration_Glyph_Margin_Options{position = .Right},
			glyph_margin_class_name    = icon_class(icon.id),
			glyph_margin_hover_message = hover[:],
			stickiness                 = .Never_Grows_When_Typing_At_Edges,
			z_index                    = 9999,
		}
		if is_inline do o.before = &PLACEHOLDER
		if in_ruler do o.overview_ruler = &ruler
		list[i] = {range, ec.model_decoration_options_create_dynamic(o)}
		append(&e.mark_list, Mark{wb.sh_clone(b.id), range, is_inline})
		known := false
		for l in lines do if l == line do known = true
		if !known do append(&lines, line)
	}
	e.busy = true
	eb.editor_decorations_collection_set(&e.marks, list)
	e.busy = false
	for item in list do ec.model_decoration_options_release(item.options)
	for b, i in shown do if e.mark_list[i].is_inline {
		icon, _ := breakpoint_look(d, b)
		inline_mark_add(e, e.mark_list[i].range, b.id, icon.id, false)
	}
	candidates_ask(e, key, lines[:])
}

// The text moved, and the breakpoints with it.
@(private = "file")
marks_follow :: proc(e: ^Editor_Debug) {
	if e.busy || len(e.mark_list) == 0 do return
	model := eb.code_editor_get_model(e.editor)
	if model == nil do return
	moved := false
	for &m, i in e.mark_list {
		range, ok := eb.editor_decorations_collection_get_range(&e.marks, i).?
		if !ok || range == m.range do continue
		b := breakpoint_by_id(e.d, m.id)
		m.range = range
		if b == nil do continue
		// Where the adapter put it is of the old text
		b.line = range.start_line_number
		if b.column > 0 do b.column = range.start_column
		for &v in b.verdicts do v.line, v.column = 0, 0
		moved = true
	}
	for m in e.inline_marks {
		if range, ok := eb.editor_decorations_collection_get_range(&e.candidates if m.is_candidate else &e.marks, m.index).?; ok && range != m.range {
			m.range = range
			eb.code_editor_layout_content_widget(e.editor, &m.widget)
		}
	}
	if moved do breakpoints_moved(e.d, uri_key(model.uri))
}

// ---- Places inside of a line

@(private)
Inline_Mark :: struct {
	e:            ^Editor_Debug,
	widget:       eb.Content_Widget,
	id:           string, // of the widget; owned
	node:         ^dom.Element, // retained
	range:        ec.Range,
	index:        int, // in the collection
	breakpoint:   string, // owned; "" = none there yet
	is_candidate: bool,
	store:        base.Disposable_Store,
}

@(private = "file")
last_inline: int

@(private = "file")
inline_mark_add :: proc(e: ^Editor_Debug, range: ec.Range, breakpoint, icon: string, is_candidate: bool, index := -1) {
	m := wb.sh_new(Inline_Mark)
	last_inline += 1
	m.e, m.range, m.is_candidate, m.breakpoint = e, range, is_candidate, wb.sh_clone(breakpoint)
	m.id = wb.sh_clone(fmt.tprintf("inline-breakpoint-%d", last_inline))
	m.index = index
	if index < 0 do for mark, i in e.mark_list do if mark.id == breakpoint do m.index = i
	m.store.items.allocator = heap()
	m.node = wb.sh_element(e.d.w.doc, fmt.tprintf("inline-breakpoint-widget %s", icon_class(icon)))
	height := eb.code_editor_get_options(e.editor).line_height
	dom.style_set_px(m.node, .Height, height)
	dom.style_set_px(m.node, .Width, height * 0.8)
	m.widget = {
		data = m, suppress_mouse_down = true,
		get_id = proc(data: rawptr) -> string {return (^Inline_Mark)(data).id},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (^Inline_Mark)(data).node},
		get_position = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			m := (^Inline_Mark)(data)
			// One column off, so that the text does not jump when the widget is at a wrap
			return eb.Content_Widget_Position{position = ec.Position{m.range.start_line_number, max(m.range.start_column - 1, 1)}, preference = EXACT[:]}
		},
	}
	wb.sh_listen(&m.store, m.node, .Click, m, proc(data: rawptr, event: ^dom.Event) {
		m := (^Inline_Mark)(data)
		d := m.e.d
		dom.prevent_default(event)
		dom.stop_propagation(event)
		if b := breakpoint_by_id(d, m.breakpoint); b != nil do breakpoints_remove(d, {b})
		else if model := eb.code_editor_get_model(m.e.editor); model != nil do breakpoint_add(d, model.uri, {line = m.range.start_line_number, column = m.range.start_column})
	})
	wb.sh_listen(&m.store, m.node, .Contextmenu, m, proc(data: rawptr, event: ^dom.Event) {
		m := (^Inline_Mark)(data)
		dom.prevent_default(event)
		dom.stop_propagation(event)
		menu_at(m.e, m.range.start_line_number, m.range.start_column, base.Anchor{x = event.client_x, y = event.client_y})
	})
	append(&e.inline_marks, m)
	eb.code_editor_add_content_widget(e.editor, &m.widget)
}

@(private = "file")
EXACT := [?]eb.Content_Widget_Position_Preference{.Exact}

@(private = "file")
inline_marks_clear :: proc(e: ^Editor_Debug, candidates: bool) {
	#reverse for m, i in e.inline_marks do if m.is_candidate == candidates {
		ordered_remove(&e.inline_marks, i)
		eb.code_editor_remove_content_widget(e.editor, &m.widget)
		base.store_destroy(&m.store)
		wb.sh_release(cast(^^dom.Node)&m.node)
		wb.sh_drop(m.id)
		wb.sh_drop(m.breakpoint)
		wb.sh_free_later(m)
	}
}

@(private = "file")
Candidates :: struct {
	d:      Handle,
	editor: int,
	asked:  int,
	left:   int, // answers to wait for
	found:  [dynamic][2]int, // line, column
}

// Asks the adapter where else on these lines the program can stop.
@(private = "file")
candidates_ask :: proc(e: ^Editor_Debug, key: string, lines: []int) {
	d := e.d
	e.asked += 1
	s := focused_session(d)
	if len(lines) == 0 || s == nil || !s.ready || !s.caps.supports_breakpoint_locations_request || !wb.sh_bool(d.w, "debug.showInlineBreakpointCandidates", true) {
		candidates_show(e, nil)
		return
	}
	c := wb.sh_new(Candidates)
	c.d, c.editor, c.asked, c.left = d.handle, e.id, e.asked, len(lines)
	c.found.allocator = heap()
	source := raw_source(s, key)
	for line in lines {
		ask(s, dap.BREAKPOINT_LOCATIONS, dap.Breakpoint_Locations_Arguments{source = source, line = line}, c, proc(data: rawptr, body: ^dap.Breakpoint_Locations_Response_Body, err: base.Error) {
			c := (^Candidates)(data)
			if err == nil && len(body.breakpoints) > 1 {
				for l in body.breakpoints[:min(len(body.breakpoints), 200)] do append(&c.found, [2]int{l.line, max(maybe_int(l.column, 1), 1)})
			}
			c.left -= 1
			if c.left > 0 do return
			d := get_debug(c.d)
			e := editor_debug_by_id(d, c.editor) if d != nil else nil
			if e != nil && e.asked == c.asked do candidates_show(e, c.found[:])
			delete(c.found)
			free(c, heap())
		})
	}
}

@(private = "file")
candidates_show :: proc(e: ^Editor_Debug, found: [][2]int) {
	inline_marks_clear(e, true)
	model := eb.code_editor_get_model(e.editor)
	if model == nil do return
	Place :: struct {
		range:      ec.Range,
		breakpoint: string,
	}
	places := make([dynamic]Place, context.temp_allocator)
	next: for at in found {
		line, column := at[0], at[1]
		if line < 1 || line > ec.text_model_get_line_count(model) do continue
		first := ec.text_model_get_line_first_non_whitespace_column(model, line)
		range := ec.Range{line, column, line, column + 1}
		others := false
		on_it := ""
		for m in e.mark_list {
			if m.range.start_line_number == line && m.range.start_column > first do others = true
			if m.range != range do continue
			if m.is_inline do continue next
			on_it = m.id
		}
		// The start of the line has the icon in the margin
		if (column <= first && !others) || column > ec.text_model_get_line_last_non_whitespace_column(model, line) do continue
		for p in places do if p.range == range do continue next
		append(&places, Place{range, on_it})
	}
	list := make([]ec.Model_Delta_Decoration, len(places), context.temp_allocator)
	options := ec.model_decoration_options_create_dynamic({description = "breakpoint-placeholder-decoration", stickiness = .Never_Grows_When_Typing_At_Edges, before = &PLACEHOLDER})
	for p, i in places do list[i] = {p.range, options}
	e.busy = true
	eb.editor_decorations_collection_set(&e.candidates, list)
	e.busy = false
	ec.model_decoration_options_release(options)
	for p, i in places {
		icon := base.CODICON_DEBUG_BREAKPOINT_DISABLED
		if b := breakpoint_by_id(e.d, p.breakpoint); b != nil do icon, _ = breakpoint_look(e.d, b)
		inline_mark_add(e, p.range, p.breakpoint, icon.id, true, i)
	}
}

// ---- The margin

// Icons of others that react to a click leave no room for a breakpoint.
@(private = "file")
margin_is_free :: proc(e: ^Editor_Debug, line: int) -> bool {
	for item in eb.code_editor_get_line_decorations(e.editor, line, context.temp_allocator) {
		class := item.options.glyph_margin_class_name
		if class == "" do continue
		if !strings.contains(class, "codicon-") && !strings.has_prefix(class, "coverage-deco-") do return false
		for name in ([?]string{"codicon-testing-", "codicon-merge-", "codicon-arrow-", "codicon-loading", "codicon-fold", "codicon-gutter-lightbulb", "codicon-lightbulb-sparkle"}) {
			if strings.contains(class, name) do return false
		}
	}
	return true
}

// The line in the margin that a breakpoint can go to, 0 = none.
@(private = "file")
margin_line :: proc(e: ^Editor_Debug, target: eb.Mouse_Target) -> int {
	position, ok := target.position.?
	model := eb.code_editor_get_model(e.editor)
	if !ok || model == nil do return 0
	if margin, is_margin := target.detail.(eb.Mouse_Target_Margin_Data); is_margin && margin.is_after_lines do return 0
	if !editor_takes_breakpoints(e.d, model) || !margin_is_free(e, position.line_number) do return 0
	return position.line_number
}

@(private = "file")
hint_show :: proc(e: ^Editor_Debug, line: int) {
	if e.hint_line == line do return
	e.hint_line = line
	e.busy = true
	defer e.busy = false
	if line == 0 {
		eb.editor_decorations_collection_clear(&e.hint)
		return
	}
	hover := [?]base.Markdown_String{{value = "Click to add a breakpoint"}}
	o := ec.model_decoration_options_create_dynamic({
		description = "breakpoint-helper-decoration", glyph_margin_class_name = icon_class("debug-hint"), glyph_margin_hover_message = hover[:],
		glyph_margin = ec.Model_Decoration_Glyph_Margin_Options{position = .Right}, stickiness = .Never_Grows_When_Typing_At_Edges,
	})
	eb.editor_decorations_collection_set(&e.hint, {{ec.Range{line, 1, line, 1}, o}})
	ec.model_decoration_options_release(o)
}

@(private = "file")
on_mouse_down :: proc(data: rawptr, event: eb.Editor_Mouse_Event) {
	e := (^Editor_Debug)(data)
	d := e.d
	if event.target.type != .Gutter_Glyph_Margin || event.event.right_button || (event.event.left_button && event.event.ctrl_key) do return
	position, has_position := event.target.position.?
	model := eb.code_editor_get_model(e.editor)
	if !has_position || model == nil do return
	if margin, ok := event.target.detail.(eb.Mouse_Target_Margin_Data); ok && margin.is_after_lines do return
	line := position.line_number
	on_breakpoint := event.target.element != nil && strings.contains(dom.class_name(event.target.element), "breakpoint")
	if !on_breakpoint && !margin_is_free(e, line) do return
	list := breakpoints_at(d, uri_key(model.uri), line)
	if len(list) == 0 {
		if !editor_takes_breakpoints(d, model) do return
		if event.event.alt_key do breakpoint_widget_show(e, line, 0, .Condition)
		else if event.event.middle_button {
			switch wb.sh_string(d.w, "debug.gutterMiddleClickAction", "logpoint") {
			case "logpoint": breakpoint_widget_show(e, line, 0, .Log_Message)
			case "conditionalBreakpoint": breakpoint_widget_show(e, line, 0, .Condition)
			case "triggeredBreakpoint": breakpoint_widget_show(e, line, 0, .Trigger)
			}
		} else do breakpoint_add(d, model.uri, {line = line})
		return
	}
	enabled, precious, all_logs := false, false, true
	for b in list {
		if b.enabled do enabled = true
		if b.condition != "" || b.log_message != "" || b.hit_condition != "" || b.triggered_by != "" do precious = true
		if b.log_message == "" do all_logs = false
	}
	if event.event.alt_key do breakpoint_widget_show(e, list[0].line, list[0].column)
	else if event.event.shift_key || (!enabled && !precious) do set_enabled(d, list, !enabled)
	else if precious do removal_ask(d, list, enabled, all_logs)
	else do breakpoints_remove(d, list)
}

@(private = "file")
set_enabled :: proc(d: ^Debug, list: []^Breakpoint, enabled: bool) {
	for b in list do breakpoint_enable(d, b, enabled)
}

// Before a condition or message gets lost.
@(private = "file")
removal_ask :: proc(d: ^Debug, list: []^Breakpoint, enabled, logs: bool) {
	Ask :: struct {
		d:       Handle,
		ids:     []string, // owned
		enabled: bool,
	}
	a := wb.sh_new(Ask)
	a.d, a.enabled = d.handle, enabled
	a.ids = make([]string, len(list), heap())
	for b, i in list do a.ids[i] = wb.sh_clone(b.id)
	kind := "Logpoint" if logs else "Breakpoint"
	small := "logpoint" if logs else "breakpoint"
	message := fmt.tprintf("This %s has a %s that will get lost on remove. Consider %s the %s instead.", small, "message" if logs else "condition", "disabling" if enabled else "enabling", small)
	list_of :: proc(a: ^Ask, d: ^Debug) -> []^Breakpoint {
		out := make([dynamic]^Breakpoint, context.temp_allocator)
		for id in a.ids do if b := breakpoint_by_id(d, id); b != nil do append(&out, b)
		return out[:]
	}
	dialog := d.w.services.dialog
	buttons := [?]platform.Prompt_Button {
		{label = fmt.tprintf("&&Remove %s", kind), data = a, run = proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
			a := (^Ask)(data)
			if d := get_debug(a.d); d != nil do breakpoints_remove(d, list_of(a, d))
			return nil
		}},
		{label = fmt.tprintf("%s %s", "&&Disable" if enabled else "&&Enable", kind), data = a, run = proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
			a := (^Ask)(data)
			if d := get_debug(a.d); d != nil do set_enabled(d, list_of(a, d), !a.enabled)
			return nil
		}},
	}
	p := dialog.prompt(dialog.data, {type = .Info, message = message, buttons = buttons[:], cancel_button = true})
	defer base.promise_release(p)
	_ = wb.sh_finally(p, a, proc(data: rawptr) {}, proc(data: rawptr) {
		a := (^Ask)(data)
		for id in a.ids do wb.sh_drop(id)
		delete(a.ids, heap())
		free(a, heap())
	})
}

@(private = "file")
on_context_menu :: proc(data: rawptr, event: eb.Editor_Mouse_Event) {
	e := (^Editor_Debug)(data)
	#partial switch event.target.type {
	case .Gutter_Glyph_Margin, .Gutter_Line_Numbers:
	case: return
	}
	position, ok := event.target.position.?
	model := eb.code_editor_get_model(e.editor)
	if !ok || model == nil || !editor_takes_breakpoints(e.d, model) do return
	menu_at(e, position.line_number, 0, base.Anchor{x = event.event.posx, y = event.event.posy})
}

@(private = "file")
Margin_Menu :: struct {
	d:            Handle,
	editor:       int,
	line, column: int,
}

@(private = "file")
menu_at :: proc(e: ^Editor_Debug, line, column: int, anchor: base_ui.Context_Menu_Anchor) {
	d := e.d
	model := eb.code_editor_get_model(e.editor)
	if model == nil do return
	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	list := breakpoints_at(d, uri_key(model.uri), line, column)
	if len(list) == 0 {
		append(&entries, Menu_Entry{id = "add", label = "Add Breakpoint"}, Menu_Entry{id = "condition", label = "Add Conditional Breakpoint..."})
		append(&entries, Menu_Entry{id = "log", label = "Add Logpoint..."}, Menu_Entry{id = "trigger", label = "Add Triggered Breakpoint..."})
	}
	for b, i in list {
		if i > 0 do append(&entries, Menu_Entry{})
		kind := "Logpoint" if b.log_message != "" else "Breakpoint"
		where_ := ""
		if len(list) > 1 {
			kind = "Inline Breakpoint" if b.column > 0 else "Line Breakpoint"
			if b.column > 0 do where_ = fmt.tprintf(" on Column %d", b.column)
		}
		append(&entries, Menu_Entry{id = fmt.tprintf("remove:%s", b.id), label = fmt.tprintf("Remove %s%s", kind, where_)})
		append(&entries, Menu_Entry{id = fmt.tprintf("edit:%s", b.id), label = fmt.tprintf("Edit %s%s...", kind, where_)})
		if b.condition != "" || b.hit_condition != "" do append(&entries, Menu_Entry{id = fmt.tprintf("clear:%s", b.id), label = "Clear Condition"})
		append(&entries, Menu_Entry{id = fmt.tprintf("toggle:%s", b.id), label = fmt.tprintf("%s %s%s", "Disable" if b.enabled else "Enable", kind, where_)})
	}
	if debug_state(d) == .Stopped do append(&entries, Menu_Entry{}, Menu_Entry{id = "run", label = "Run to Line"})
	m := wb.sh_new(Margin_Menu)
	m^ = {d.handle, e.id, line, column}
	menu_show(d.w, entries[:], anchor, m, on_menu, proc(data: rawptr) {free(data, heap())})
}

@(private = "file")
on_menu :: proc(data: rawptr, id: string) {
	m := (^Margin_Menu)(data)
	d := get_debug(m.d)
	e := editor_debug_by_id(d, m.editor) if d != nil else nil
	model := eb.code_editor_get_model(e.editor) if e != nil else nil
	if model == nil do return
	switch id {
	case "add":
		breakpoint_add(d, model.uri, {line = m.line, column = m.column})
		return
	case "condition":
		breakpoint_widget_show(e, m.line, m.column, .Condition)
		return
	case "log":
		breakpoint_widget_show(e, m.line, m.column, .Log_Message)
		return
	case "trigger":
		breakpoint_widget_show(e, m.line, m.column, .Trigger)
		return
	case "run":
		run_to(d, model.uri, m.line, 0)
		return
	}
	colon := strings.index_byte(id, ':')
	if colon < 0 do return
	b := breakpoint_by_id(d, id[colon + 1:])
	if b == nil do return
	switch id[:colon] {
	case "remove": breakpoints_remove(d, {b})
	case "edit": breakpoint_widget_show(e, b.line, b.column)
	case "clear": breakpoint_clear_condition(d, b)
	case "toggle": breakpoint_enable(d, b, !b.enabled)
	}
}

@(private)
breakpoint_clear_condition :: proc(d: ^Debug, b: ^Breakpoint) {
	wb.sh_assign(&b.condition, "")
	wb.sh_assign(&b.hit_condition, "")
	breakpoints_changed(d)
	send_kind(d, b.kind, b.key)
}

// ---- Commands

// F9: removes the breakpoints of the lines with a cursor, or adds some.
@(private)
editor_toggle_breakpoint :: proc(e: ^Editor_Debug) {
	d := e.d
	model := eb.code_editor_get_model(e.editor)
	if model == nil do return
	key := uri_key(model.uri)
	takes := editor_takes_breakpoints(d, model)
	done := make([dynamic]int, context.temp_allocator)
	next: for s in eb.code_editor_get_selections(e.editor, context.temp_allocator) {
		line := s.position_line_number
		for other in done do if other == line do continue next
		append(&done, line)
		if list := breakpoints_at(d, key, line); len(list) > 0 do breakpoints_remove(d, list)
		else if takes do breakpoint_add(d, model.uri, {line = line})
	}
}

@(private)
editor_toggle_inline :: proc(e: ^Editor_Debug) {
	d := e.d
	model := eb.code_editor_get_model(e.editor)
	position, ok := eb.code_editor_get_position(e.editor).?
	if model == nil || !ok || !editor_takes_breakpoints(d, model) do return
	first := ec.text_model_get_line_first_non_whitespace_column(model, position.line_number)
	column := position.column if position.column > first else 0
	for b in breakpoints_at(d, uri_key(model.uri), position.line_number) do if b.column == column || (column == 0 && b.column <= 1) do return
	breakpoint_add(d, model.uri, {line = position.line_number, column = column})
}

// The line of the cursor of the active editor, with its breakpoint if there is one.
@(private)
editor_breakpoint :: proc(e: ^Editor_Debug) -> (line: int, b: ^Breakpoint) {
	model := eb.code_editor_get_model(e.editor)
	position, ok := eb.code_editor_get_position(e.editor).?
	if model == nil || !ok do return
	list := breakpoints_at(e.d, uri_key(model.uri), position.line_number)
	if len(list) == 0 do return position.line_number, nil
	// The one nearest to the cursor
	best := list[0]
	for other in list do if abs(other.column - position.column) < abs(best.column - position.column) do best = other
	return position.line_number, best
}

// The next or previous breakpoint, also in other files.
@(private)
breakpoint_go :: proc(d: ^Debug, forward: bool) {
	list := make([dynamic]^Breakpoint, context.temp_allocator)
	for b in d.breakpoints do if b.kind == .Source && !b.temporary do append(&list, b)
	if len(list) == 0 do return
	target := list[0] if forward else list[len(list) - 1]
	e := editor_debug_active(d)
	model := eb.code_editor_get_model(e.editor) if e != nil else nil
	position, ok := (eb.code_editor_get_position(e.editor) if model != nil else nil).?
	if ok {
		key := uri_key(model.uri)
		here, found := -1, false
		// They are sorted by file and place
		for b, i in list do if b.key == key {
			if forward && b.line > position.line_number && !found do here, found = i, true
			if !forward && b.line < position.line_number do here, found = i, true
		}
		if !found {
			first, last := -1, -1
			for b, i in list do if b.key == key {
				if first < 0 do first = i
				last = i
			}
			if first >= 0 do here = (last + 1) %% len(list) if forward else (first - 1) %% len(list)
		}
		if here >= 0 do target = list[here]
	}
	breakpoint_open(d, target, {pinned = false})
}
