// Ported from ghostty/example/c-vt-selection-gesture/src/main.c (MIT)
// Behaviour follows xterm.js/src/browser/services/SelectionService.ts (MIT).
// Selecting text with the mouse and the keyboard. The selection lives in the terminal, which moves it with its text.
package hc_terminal

import "core:strings"
import "core:unicode/utf8"
import "hc:base"
import "hc:ghostty"
import "hc:gfx"

@(private)
Selection_State :: struct {
	gesture:    ghostty.Selection_Gesture,
	events:     [ghostty.Selection_Gesture_Event_Type]ghostty.Selection_Gesture_Event,
	autoscroll: base.Interval_Timer,
	last_pos:   gfx.Vec2, // of the drag, for autoscroll
	rectangle:  bool,
	pressed:    bool,
	press_mods: gfx.Modifiers,
}

@(private = "file")
AUTOSCROLL_INTERVAL :: 50 // ms, DRAG_SCROLL_INTERVAL

@(private)
selection_init :: proc(s: ^Session) -> ghostty.Result {
	ghostty.selection_gesture_new(nil, &s.selection.gesture) or_return
	for &event, type in s.selection.events do ghostty.selection_gesture_event_new(nil, &event, type) or_return
	return .Success
}

@(private)
selection_destroy :: proc(s: ^Session) {
	base.interval_timer_destroy(&s.selection.autoscroll)
	for event in s.selection.events do if event != nil do ghostty.selection_gesture_event_free(event)
	if s.selection.gesture != nil do ghostty.selection_gesture_free(s.selection.gesture, s.vt)
}

@(private)
selection_apply_settings :: proc(s: ^Session) {
	points := make([dynamic]u32, context.temp_allocator)
	for r in s.settings.word_separators do append(&points, u32(r))
	separators := ghostty.Codepoints{raw_data(points), len(points)}
	for type in ([]ghostty.Selection_Gesture_Event_Type{.Press, .Drag, .Autoscroll_Tick, .Deep_Press}) {
		ghostty.selection_gesture_event_set(s.selection.events[type], .Word_Boundary_Codepoints, &separators if len(points) > 0 else nil)
	}
}

@(private = "file")
install :: proc(s: ^Session, selection: ghostty.Selection) {
	value := selection
	ghostty.terminal_set(s.vt, .Selection, &value)
	emit(s, Selection_Changed{})
	request_frame(s)
}

@(private = "file")
run_gesture :: proc(s: ^Session, type: ghostty.Selection_Gesture_Event_Type) -> bool {
	selection: ghostty.Selection
	if ghostty.selection_gesture_event(s.selection.gesture, s.vt, s.selection.events[type], &selection) != .Success do return false
	install(s, selection)
	return true
}

@(private = "file")
set_event_target :: proc(s: ^Session, type: ghostty.Selection_Gesture_Event_Type, pos: gfx.Vec2) -> bool {
	event := s.selection.events[type]
	target, _ := session_position_at(s, pos)
	ref, ok := cell_ref(s, target.x, target.y)
	if !ok do return false
	ghostty.selection_gesture_event_set(event, .Ref, &ref)
	if type != .Release {
		p := to_grid_pixels(s, pos)
		position := ghostty.Surface_Position{f64(p.x), f64(p.y)}
		ghostty.selection_gesture_event_set(event, .Position, &position)
	}
	return true
}

@(private)
selection_handle_press :: proc(s: ^Session, e: gfx.Mouse_Event) -> bool {
	st := &s.selection
	st.pressed, st.press_mods, st.last_pos = true, e.mods, e.pos
	// Shift extends the selection that exists.
	if .Shift in e.mods && .Alt not_in e.mods && session_has_selection(s) {
		selection := get(s.vt, .Selection, ghostty.Selection)
		target, _ := session_position_at(s, e.pos)
		if ref, ok := cell_ref(s, target.x, target.y); ok {
			selection.end = ref
			install(s, selection)
		}
		dispatch_events(s)
		return true
	}
	selection_clear(s)
	if !set_event_target(s, .Press, e.pos) do return false
	event := st.events[.Press]
	now := monotonic_ns()
	interval := u64(500 * 1000 * 1000)
	distance := f64(s.metrics.cell_width)
	ghostty.selection_gesture_event_set(event, .Time_Ns, &now)
	ghostty.selection_gesture_event_set(event, .Repeat_Interval_Ns, &interval)
	ghostty.selection_gesture_event_set(event, .Repeat_Distance, &distance)
	run_gesture(s, .Press)
	dispatch_events(s)
	return true
}

@(private = "file")
prepare_drag :: proc(s: ^Session, type: ghostty.Selection_Gesture_Event_Type) {
	event := s.selection.events[type]
	geometry := ghostty.Selection_Gesture_Geometry{u32(s.cols), u32(max(s.metrics.cell_width, 1)), 0, u32(s.rows * s.metrics.cell_height)}
	ghostty.selection_gesture_event_set(event, .Geometry, &geometry)
	ghostty.selection_gesture_event_set(event, .Rectangle, &s.selection.rectangle)
}

@(private)
selection_handle_drag :: proc(s: ^Session, e: gfx.Mouse_Event) -> bool {
	st := &s.selection
	if !st.pressed || .Shift in st.press_mods && .Alt not_in st.press_mods && session_has_selection(s) && !gesture_is_active(s) do return false
	st.last_pos = e.pos
	st.rectangle = .Alt in e.mods
	if !set_event_target(s, .Drag, e.pos) do return false
	prepare_drag(s, .Drag)
	if !run_gesture(s, .Drag) && gesture_is_dragged(s) do selection_clear(s)

	autoscroll: ghostty.Selection_Gesture_Autoscroll
	ghostty.selection_gesture_get(st.gesture, s.vt, .Autoscroll, &autoscroll)
	if autoscroll == .None do base.interval_timer_cancel(&st.autoscroll)
	else if st.autoscroll.token == 0 {
		base.interval_timer_cancel_and_set(&st.autoscroll, s, proc(data: rawptr) {
			session := cast(^Session)data
			x, y, _ := session_cell_at(session, session.selection.last_pos)
			event := session.selection.events[.Autoscroll_Tick]
			viewport := ghostty.Point_Coordinate{u16(x), u32(y)}
			ghostty.selection_gesture_event_set(event, .Viewport, &viewport)
			p := to_grid_pixels(session, session.selection.last_pos)
			position := ghostty.Surface_Position{f64(p.x), f64(p.y)}
			ghostty.selection_gesture_event_set(event, .Position, &position)
			prepare_drag(session, .Autoscroll_Tick)
			run_gesture(session, .Autoscroll_Tick)
			request_frame(session)
			dispatch_events(session)
		}, AUTOSCROLL_INTERVAL)
	}
	dispatch_events(s)
	return true
}

@(private = "file")
gesture_is_active :: proc(s: ^Session) -> bool {
	count: u8
	ghostty.selection_gesture_get(s.selection.gesture, s.vt, .Click_Count, &count)
	return count > 0
}

@(private = "file")
gesture_is_dragged :: proc(s: ^Session) -> bool {
	dragged: bool
	ghostty.selection_gesture_get(s.selection.gesture, s.vt, .Dragged, &dragged)
	return dragged
}

@(private)
selection_handle_release :: proc(s: ^Session, e: gfx.Mouse_Event) -> bool {
	st := &s.selection
	if !st.pressed do return false
	st.pressed = false
	base.interval_timer_cancel(&st.autoscroll)
	if set_event_target(s, .Release, e.pos) do run_gesture(s, .Release)
	if s.settings.alt_click_moves_cursor && .Alt in e.mods && .Shift not_in e.mods && !gesture_is_dragged(s) && !session_has_selection(s) {
		target, inside := session_position_at(s, e.pos)
		if inside && target.y >= grid_base_row(s) do move_cursor_to(s, target)
	}
	dispatch_events(s)
	return true
}

// Force click: selects the word under the pointer of the current press.
session_handle_deep_press :: proc(s: ^Session) -> bool {
	selected := run_gesture(s, .Deep_Press)
	dispatch_events(s)
	return selected
}

// ---------------------------------------------------------------------------------------------------------------------
// Programmatic selection

session_has_selection :: proc(s: ^Session) -> bool {
	selection: ghostty.Selection
	return ghostty.terminal_get(s.vt, .Selection, &selection) == .Success
}

// Does not deliver events, after which the session may be gone.
@(private)
selection_clear :: proc(s: ^Session) {
	if !session_has_selection(s) do return
	ghostty.terminal_set(s.vt, .Selection, nil)
	emit(s, Selection_Changed{})
	request_frame(s)
}

session_clear_selection :: proc(s: ^Session) {
	selection_clear(s)
	dispatch_events(s)
}

session_select_all :: proc(s: ^Session) -> bool {
	selection: ghostty.Selection
	if ghostty.terminal_select_all(s.vt, &selection) != .Success do return false
	install(s, selection)
	dispatch_events(s)
	return true
}

session_select_range :: proc(s: ^Session, r: Range, rectangle := false) -> bool {
	start := cell_ref(s, r.start.x, r.start.y) or_return
	end := cell_ref(s, r.end.x, r.end.y) or_return
	install(s, {start, end, rectangle})
	dispatch_events(s)
	return true
}

// The word at a position, by the session's separators. Used for right click and for looking things up.
session_select_word_at :: proc(s: ^Session, p: Position) -> bool {
	options := ghostty.sized(ghostty.Terminal_Select_Word_Options)
	options.ref = cell_ref(s, p.x, p.y) or_return
	points := make([dynamic]u32, context.temp_allocator)
	for r in s.settings.word_separators do append(&points, u32(r))
	options.boundary_codepoints, options.boundary_codepoints_len = raw_data(points), len(points)
	selection: ghostty.Selection
	if ghostty.terminal_select_word(s.vt, &options, &selection) != .Success do return false
	install(s, selection)
	dispatch_events(s)
	return true
}

// Moves the end of the selection, for shift and arrow keys.
session_adjust_selection :: proc(s: ^Session, adjustment: ghostty.Selection_Adjust) -> bool {
	selection: ghostty.Selection
	if ghostty.terminal_get(s.vt, .Selection, &selection) != .Success do return false
	if ghostty.terminal_selection_adjust(s.vt, &selection, adjustment) != .Success do return false
	install(s, selection)
	end: ghostty.Point_Coordinate
	if ghostty.terminal_point_from_grid_ref(s.vt, &selection.end, .Screen, &end) == .Success do reveal_row(s, int(end.y))
	dispatch_events(s)
	return true
}

// Selects a finished command, or only its output.
session_select_command :: proc(s: ^Session, c: ^Command, output_only := false) -> bool {
	first := marker_line(c.executed if output_only else c.start) or_return
	last := marker_line(c.end) or_return
	return session_select_range(s, {{0 if output_only else max(c.start_x, 0), first}, {s.cols - 1, max(first, last - 1)}})
}

// The selection in screen order. Not ok when there is none.
session_selection_range :: proc(s: ^Session) -> (r: Range, rectangle, ok: bool) {
	selection: ghostty.Selection
	if ghostty.terminal_get(s.vt, .Selection, &selection) != .Success do return
	order := ghostty.Selection_Order.Forward
	if ghostty.terminal_selection_ordered(s.vt, &selection, order, &selection) != .Success do return
	start, end: ghostty.Point_Coordinate
	if ghostty.terminal_point_from_grid_ref(s.vt, &selection.start, .Screen, &start) != .Success do return
	if ghostty.terminal_point_from_grid_ref(s.vt, &selection.end, .Screen, &end) != .Success do return
	return {{int(start.x), int(start.y)}, {int(end.x), int(end.y)}}, selection.rectangle, true
}

// Selected text with wrapped lines joined and trailing spaces removed; .Html and .Vt keep the styles. "" = no selection.
// The caller owns the string.
session_selected_text :: proc(s: ^Session, format := ghostty.Formatter_Format.Plain, allocator := context.allocator) -> string {
	selection: ghostty.Selection
	if ghostty.terminal_get(s.vt, .Selection, &selection) != .Success do return ""
	return format_text(s, format, &selection, {}, allocator)
}

@(private)
reveal_row :: proc(s: ^Session, y: int) {
	bar := session_scroll_position(s)
	if y >= bar.offset && y < bar.offset + bar.rows do return
	behavior := ghostty.Terminal_Scroll_Viewport{tag = .Row}
	behavior.value.row = uint(max(0, y - bar.rows / 2))
	scroll(s, behavior)
}

// Word separators as in the editor's word definition; kept here for the word links.
@(private)
is_word_separator :: proc(s: ^Session, r: rune) -> bool {
	return strings.contains_rune(s.settings.word_separators, r) || r >= 0xe0b0 && r <= 0xe0bf || r == utf8.RUNE_ERROR
}
