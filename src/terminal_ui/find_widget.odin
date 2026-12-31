// Ported from vscode/src/vs/workbench/contrib/codeEditor/browser/find/simpleFindWidget.ts and terminalContrib/find/browser/terminalFindWidget.ts (MIT)
// Find in the scrollback.
package terminal_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:terminal"

@(private)
Find_Button :: enum u8 {
	Previous,
	Next,
	Close,
}

@(private)
Find_Option :: enum u8 {
	Regex,
	Whole_Word,
	Case_Sensitive,
}

@(private)
Find_Widget :: struct {
	visible:       bool,
	wrapper, part: ^dom.Element,
	input:         ^base_ui.Find_Input,
	count:         ^dom.Element,
	count_text:    ^dom.Node,
	announced:     string, // owned
	buttons:       [Find_Button]^dom.Element,
	hovers:        [Find_Button]base.Disposable,
	sash:          ^base_ui.Sash,
	width:         f64,
	start_width:   f64,
	history_delay: base.Timeout_Timer,
	hide_delay:    base.Timeout_Timer,
	subscriptions: base.Disposable_Store,
	ignore_change: bool,
}

@(private = "file")
INITIAL_WIDTH :: 419
@(private = "file")
MIN_WIDTH :: 310
@(private = "file")
COUNT_WIDTH :: 73
@(private = "file")
MARGINS :: 64 // that the widget leaves free
@(private = "file")
TRANSITION :: 200 // ms, as in the stylesheet

@(private)
find_init :: proc(v: ^Terminal_View) {
	f := &v.find
	f.subscriptions.items.allocator = v.allocator
	f.width = INITIAL_WIDTH
	f.wrapper = child(v.root, "div", "simple-find-part-wrapper result-count")
	f.part = child(f.wrapper, "div", "simple-find-part")
	f.input = base_ui.find_input_create(v.doc, f.part, nil, {
		label = "Find",
		placeholder = "Find",
		show_common_find_toggles = true,
		append_case_sensitive_label = "" if v.settings.no_key_bindings else (" (⌥⌘C)" when ODIN_OS == .Darwin else " (Alt+C)"),
		append_whole_words_label = "" if v.settings.no_key_bindings else (" (⌥⌘W)" when ODIN_OS == .Darwin else " (Alt+W)"),
		append_regex_label = "" if v.settings.no_key_bindings else (" (⌥⌘R)" when ODIN_OS == .Darwin else " (Alt+R)"),
		validation = {data = v, validate = validate_query},
		toggle_styles = {
			input_active_option_border = "var(--terminal-option-border)",
			input_active_option_foreground = "var(--terminal-option-foreground)",
			input_active_option_background = "var(--terminal-option-background)",
		},
		input_box_styles = {
			input_background = "var(--terminal-input-background)",
			input_foreground = "var(--terminal-input-foreground)",
			input_border = "var(--terminal-input-border)",
			input_validation_error_background = "var(--terminal-error-background)",
			input_validation_error_border = "var(--terminal-error-border)",
		},
	})
	f.count = child(f.part, "div", "matchesCount")
	f.count_text = dom.create_text(v.doc, "")
	dom.append_child(f.count, f.count_text)
	ICONS := [Find_Button]base.Theme_Icon{.Previous = base.CODICON_ARROW_UP, .Next = base.CODICON_ARROW_DOWN, .Close = base.CODICON_CLOSE}
	LABELS := [Find_Button]string{.Previous = "Previous Match", .Next = "Next Match", .Close = "Close"}
	for button in Find_Button {
		el := child(f.part, "div", fmt.tprintf("button %s", base.theme_icon_as_class_name(ICONS[button], context.temp_allocator)))
		f.buttons[button] = el
		dom.set_attribute(el, "role", "button")
		dom.set_attribute(el, "tabindex", "0")
		dom.set_attribute(el, "aria-label", LABELS[button])
		if hover := base_ui.get_base_layer_hover_delegate(); hover.setup_delayed_hover != nil {
			f.hovers[button] = hover.setup_delayed_hover(hover.data, el, {options = {content = LABELS[button]}}, {group_id = "simple-find-widget"})
		}
		base.store_add(&f.subscriptions, dom.add_listener(el, .Click, v, proc(data: rawptr, e: ^dom.Event) {
			press(cast(^Terminal_View)data, e.current_target)
			dom.prevent_default(e)
		}))
		base.store_add(&f.subscriptions, dom.add_listener(el, .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {
			if e.key != "Enter" && e.key != " " do return
			press(cast(^Terminal_View)data, e.current_target)
			dom.prevent_default(e)
			dom.stop_propagation(e)
		}))
	}

	base.store_add(&f.subscriptions, base.subscribe(&f.input.input_box.on_did_change, v, proc(data: rawptr, _: string) {
		view := cast(^Terminal_View)data
		if view.find.ignore_change || !view.find.visible do return
		run_search(view)
		base.timeout_timer_cancel_and_set(&view.find.history_delay, view, proc(data: rawptr) {
			base_ui.find_input_on_search_submit((cast(^Terminal_View)data).find.input)
		}, 500)
	}))
	base.store_add(&f.subscriptions, base.subscribe(&f.input.on_did_option_change, v, proc(data: rawptr, _: bool) {
		view := cast(^Terminal_View)data
		if view.find.visible do run_search(view)
	}))
	// Keys reach this from the input and from the buttons.
	base.store_add(&f.subscriptions, dom.add_listener(f.part, .Key_Down, v, on_key_down))
	base.store_add(&f.subscriptions, dom.add_listener(f.part, .Mouse_Down, v, proc(_: rawptr, e: ^dom.Event) {dom.stop_propagation(e)}))

	f.sash = base_ui.sash_create(f.part, {
		data         = v,
		get_position = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {return 0},
		get_start    = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {return 0},
		get_length   = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {return dom.offset_height((cast(^Terminal_View)data).find.part)},
	}, {orientation = .Vertical, size = 1})
	base.store_add(&f.subscriptions, base.subscribe(&f.sash.on_did_start, v, proc(data: rawptr, _: base_ui.Sash_Event) {
		view := cast(^Terminal_View)data
		view.find.start_width = view.find.width
	}))
	base.store_add(&f.subscriptions, base.subscribe(&f.sash.on_did_change, v, proc(data: rawptr, e: base_ui.Sash_Event) {
		view := cast(^Terminal_View)data
		view.find.width = max(INITIAL_WIDTH, view.find.start_width + e.start_x - e.current_x)
		find_layout(view)
	}))
	base.store_add(&f.subscriptions, base.subscribe(&f.sash.on_did_reset, v, proc(data: rawptr, _: struct{}) {
		view := cast(^Terminal_View)data
		view.find.width = INITIAL_WIDTH if view.find.width > INITIAL_WIDTH else max(INITIAL_WIDTH, view.width - MARGINS)
		find_layout(view)
	}))
	update_results(v)
}

@(private)
find_destroy :: proc(v: ^Terminal_View) {
	f := &v.find
	base.timeout_timer_destroy(&f.history_delay)
	base.timeout_timer_destroy(&f.hide_delay)
	base.store_destroy(&f.subscriptions)
	for &hover in f.hovers do base.dispose(&hover)
	base_ui.sash_destroy(f.sash)
	base_ui.find_input_destroy(f.input)
	delete(f.announced, v.allocator)
}

@(private)
find_layout :: proc(v: ^Terminal_View) {
	f := &v.find
	width := clamp(f.width, 0, max(0, v.width - MARGINS))
	dom.style_set_px(f.part, .Width, width)
	dom.toggle_class(f.part, "reduced-find-widget", v.width <= MIN_WIDTH + COUNT_WIDTH + 28)
	base_ui.sash_layout(f.sash)
}

// ---- API

// Opens the find widget with the selected text, or with `query`, and focuses it.
view_show_find :: proc(v: ^Terminal_View, query := "") {
	if v.session == nil do return
	context.allocator = v.allocator
	f := &v.find
	text := query
	if text == "" && terminal.session_has_selection(v.session) {
		selected := terminal.session_selected_text(v.session, allocator = context.temp_allocator)
		if !strings.contains_any(selected, "\r\n") do text = selected
	}
	was_visible := f.visible
	f.visible = true
	base.timeout_timer_cancel(&f.hide_delay)
	if text != "" {
		f.ignore_change = true
		base_ui.find_input_set_value(f.input, text)
		f.ignore_change = false
	}
	if !was_visible {
		dom.add_class(f.part, "visible")
		dom.add_class(f.part, "visible-transition")
		dom.set_attribute(f.wrapper, "aria-hidden", "false")
		find_layout(v)
	}
	base_ui.find_input_focus(f.input)
	base_ui.find_input_select(f.input)
	run_search(v)
	if !was_visible do send_event(v, Find_Visibility_Changed{true})
}

view_hide_find :: proc(v: ^Terminal_View, focus_terminal := true) {
	f := &v.find
	if !f.visible do return
	context.allocator = v.allocator
	f.visible = false
	base.timeout_timer_cancel(&f.history_delay)
	base_ui.find_input_on_search_submit(f.input)
	dom.remove_class(f.part, "visible-transition")
	dom.set_attribute(f.wrapper, "aria-hidden", "true")
	base.timeout_timer_cancel_and_set(&f.hide_delay, v, proc(data: rawptr) {
		dom.remove_class((cast(^Terminal_View)data).find.part, "visible")
	}, 0 if v.doc.reduced_motion else TRANSITION)
	if v.session != nil do terminal.session_clear_search(v.session)
	update_results(v)
	if focus_terminal do view_focus(v)
	send_event(v, Find_Visibility_Changed{false})
}

// ---- Searching

@(private = "file")
run_search :: proc(v: ^Terminal_View) {
	s := v.session
	f := &v.find
	if s == nil do return
	terminal.session_search(s, base_ui.find_input_get_value(f.input), {
		case_sensitive = base_ui.find_input_get_case_sensitive(f.input),
		whole_word     = base_ui.find_input_get_whole_words(f.input),
		regex          = base_ui.find_input_get_regex(f.input),
	})
	if v.session == s && s.search.query != "" do terminal.session_search_next(s, .Up)
	update_results(v)
	schedule_frame(v)
}

@(private)
find_step :: proc(v: ^Terminal_View, direction: terminal.Search_Direction) -> bool {
	if v.session == nil do return false
	if !v.find.visible {
		view_show_find(v)
		return true
	}
	if v.session.search.query == "" do return false
	base_ui.find_input_on_search_submit(v.find.input)
	return terminal.session_search_next(v.session, direction)
}

@(private)
find_toggle :: proc(v: ^Terminal_View, option: Find_Option) {
	input := v.find.input
	switch option {
	case .Regex:          base_ui.find_input_set_regex(input, !base_ui.find_input_get_regex(input))
	case .Whole_Word:     base_ui.find_input_set_whole_words(input, !base_ui.find_input_get_whole_words(input))
	case .Case_Sensitive: base_ui.find_input_set_case_sensitive(input, !base_ui.find_input_get_case_sensitive(input))
	}
	if v.find.visible do run_search(v)
}

@(private)
find_results_changed :: proc(v: ^Terminal_View) {
	update_results(v)
	if v.find.visible do base_ui.find_input_validate(v.find.input)
}

@(private = "file")
validate_query :: proc(data: rawptr, value: string) -> Maybe(base_ui.Input_Message) {
	v := cast(^Terminal_View)data
	if v.session == nil || v.session.search.query != value do return nil
	switch v.session.search.problem {
	case .None:
	case .Invalid_Pattern: return base_ui.Input_Message{content = "Invalid regular expression", type = .Error}
	case .Too_Complex:     return base_ui.Input_Message{content = "The regular expression takes too long", type = .Error}
	}
	return nil
}

@(private = "file")
update_results :: proc(v: ^Terminal_View) {
	f := &v.find
	query, count, selected, more := "", 0, -1, false
	if s := v.session; s != nil && f.visible {
		query, count, selected, more = s.search.query, s.search.count, s.search.selected, s.search.limited || s.search.running
	}
	label := ""
	if query != "" {
		if count == 0 do label = "" if more else "No results"
		else {
			// The search counts from the newest match, people from the top.
			index := fmt.tprintf("%d", count - selected) if selected >= 0 else "?"
			label = fmt.tprintf("%s of %d%s", index, count, "+" if more else "")
		}
	}
	dom.set_text(f.count_text, base.string_to_utf16(label, context.temp_allocator))
	dom.toggle_class(f.count, "no-results", label == "No results")
	for button in ([2]Find_Button{.Previous, .Next}) {
		enabled := count > 0
		dom.toggle_class(f.buttons[button], "disabled", !enabled)
		dom.set_attribute(f.buttons[button], "aria-disabled", "false" if enabled else "true")
	}
	if more || label == "" do return
	spoken := fmt.tprintf("%s found for '%s'", label, query)
	if spoken == f.announced do return
	delete(f.announced, v.allocator)
	f.announced = clone_text(spoken, v.allocator)
	dom.announce(v.doc, spoken)
}

// ---- Input

@(private = "file")
press :: proc(v: ^Terminal_View, el: ^dom.Element) {
	context.allocator = v.allocator
	for button in Find_Button do if v.find.buttons[button] == el {
		switch button {
		case .Previous: if !dom.has_class(el, "disabled") do find_step(v, .Up)
		case .Next:     if !dom.has_class(el, "disabled") do find_step(v, .Down)
		case .Close:    view_hide_find(v)
		}
		return
	}
}

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	if e.is_composing do return
	context.allocator = v.allocator
	done := true
	held := e.mods - {.Caps_Lock}
	in_input := e.target == base_ui.input_box_input_element(v.find.input.input_box)
	if e.key == "Escape" && held == {} do view_hide_find(v)
	else if in_input && e.key == "Enter" && held == {} do find_step(v, .Up)
	else if in_input && e.key == "Enter" && held == {.Shift} do find_step(v, .Down)
	else if in_input && held == {} && e.key == "ArrowUp" do step_history(v, true)
	else if in_input && held == {} && e.key == "ArrowDown" do step_history(v, false)
	else {
		done = false
		if !v.settings.no_key_bindings do if action, ok := default_action_for_key(v, e.code, e.mods); ok {
			#partial switch action {
			case .Find, .Find_Next, .Find_Previous, .Toggle_Find_Regex, .Toggle_Find_Whole_Word, .Toggle_Find_Case_Sensitive:
				view_run_action(v, action)
				done = true
			}
		}
	}
	if done {
		dom.prevent_default(e)
		dom.stop_propagation(e)
	}
}

@(private = "file")
step_history :: proc(v: ^Terminal_View, previous: bool) {
	box := v.find.input.input_box
	if previous do base_ui.history_input_box_show_previous_value(box)
	else do base_ui.history_input_box_show_next_value(box)
}
