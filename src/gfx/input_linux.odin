// Keyboard, input methods, mouse, wheel and cursors.
//
// Order of events for one key press, the same as in Chromium:
//   Key_Event(down)  ->  if it was not handled: Text_Event produced by that key  ->  Key_Event(up)
// SDL hands a key to the input method first and does not report the ones it takes: then there are only Composition_Events and, for the
// committed text, Composition_Event(End, text) followed by Text_Event(text): insert only the latter.
package gfx

import "core:c"
import "core:unicode/utf16"
import "core:unicode/utf8"
import sdl "vendor:sdl3"

@(private)
utf16_of :: proc(text: string, allocator := context.temp_allocator) -> string16 {
	units := make([]u16, len(text), allocator)
	n := utf16.encode_string(units, text)
	return string16(units[:n])
}

// ---- Input methods

@(private = "file")
composition_end :: proc(w: ^Window_Impl, text: string16) {
	if !w.composing do return
	w.composing = false
	window_dispatch(w, Composition_Event{.End, text, len(text), 0})
}

@(private = "file")
composition_cancel :: proc(w: ^Window_Impl) {
	if !w.composing do return
	_ = sdl.ClearComposition(w.window)
	composition_end(w, {})
}

@(private)
input_focus_lost :: proc(w: ^Window_Impl) {
	composition_cancel(w)
	w.handled_key = 0
}

// Rectangle of the caret (or of the composed text) in window coordinates; candidate windows open next to it.
window_set_ime_rect :: proc(w: ^Window, rect: Rect) {
	i := impl(w)
	if i.ime_rect == rect || i.destroyed do return
	i.ime_rect = rect
	area := sdl.Rect{c.int(rect.x / i.factor), c.int(rect.y / i.factor), c.int(max(rect.w / i.factor, 1)), c.int(max(rect.h / i.factor, 1))}
	_ = sdl.SetTextInputArea(i.window, &area, 0)
}

// Whether a text field has the focus. While disabled there are only Key_Events: no Text_Event and no composition.
// Enabled by default. Disabling cancels a running composition.
window_set_ime_enabled :: proc(w: ^Window, enabled: bool) {
	i := impl(w)
	if i.ime_enabled == enabled || i.destroyed do return
	if !enabled do composition_cancel(i)
	if i.destroyed do return
	i.ime_enabled = enabled
	if enabled do _ = sdl.StartTextInput(i.window)
	else do _ = sdl.StopTextInput(i.window)
}

// Ends a running composition without its text, e.g. when the caret is moved with the mouse.
window_cancel_composition :: proc(w: ^Window) { composition_cancel(impl(w)) }

// The desktops have no panel that a program can open.
window_show_emoji_panel :: proc(w: ^Window) {}

// SDL counts characters, the event UTF-16 units.
@(private = "file")
units_of :: proc(text: string, characters: int) -> (units: int) {
	left := characters
	for r in text {
		if left <= 0 do break
		units += 2 if r > 0xFFFF else 1
		left -= 1
	}
	return
}

// ---- Keyboard

@(private)
keyboard_event :: proc(w: ^Window_Impl, e: ^sdl.Event) {
	#partial switch e.type {
	case .KEY_DOWN:
		w.composed = false
		key := key_event_of(&e.key)
		handled := window_dispatch(w, key)
		w.handled_key = e.key.timestamp if handled else 0
		// SDL makes no text on a Wayland desktop without the text-input-v3 protocol
		if handled || !w.ime_enabled || w.destroyed || sdl.TextInputActive(w.window) do return
		if utf8.rune_count_in_string(key.key) != 1 || key.mods & {.Ctrl, .Alt, .Meta} != {} do return
		window_dispatch(w, Text_Event{utf16_of(key.key)})
	case .KEY_UP:
		window_dispatch(w, key_event_of(&e.key))
	case .TEXT_EDITING:
		if !w.ime_enabled do return
		text := string(e.edit.text)
		if text == "" {
			// Comes before the committed text as well, so wait for that one
			if w.composing do app_post(w, composition_ended_empty)
			w.composed = w.composing
			return
		}
		w.composed = true
		if !w.composing {
			w.composing = true
			window_dispatch(w, Composition_Event{phase = .Start})
		}
		count := utf8.rune_count_in_string(text)
		start := min(int(e.edit.start), count) if e.edit.start >= 0 else count
		length := min(int(e.edit.length), count - start) if e.edit.length > 0 else 0
		from, to := units_of(text, start), units_of(text, start + length)
		window_dispatch(w, Composition_Event{.Update, utf16_of(text), from, to - from})
	case .TEXT_INPUT:
		if !w.ime_enabled do return
		text := string(e.text.text)
		if !printable(text) do return
		if !w.composed && !w.composing {
			// A shortcut, not text
			JUST_NOW :: 100_000_000
			if w.handled_key != 0 && e.text.timestamp - w.handled_key < JUST_NOW do return
			mod := sdl.GetModState()
			if .MODE not_in mod && mod & {.LCTRL, .RCTRL, .LALT, .RALT, .LGUI, .RGUI} != {} do return
		}
		committed := utf16_of(text)
		composition_end(w, committed)
		window_dispatch(w, Text_Event{committed})
	}
}

@(private = "file")
composition_ended_empty :: proc(data: rawptr) {
	w := (^Window_Impl)(data)
	if !window_alive(w) || !w.composing || !w.composed do return
	window_enter(w)
	defer window_leave(w)
	composition_end(w, {})
}

@(private = "file")
printable :: proc(text: string) -> bool {
	for r in text do if (r >= 0x20 && r != 0x7F) || r == '\n' || r == '\t' do return true
	return false
}

// ---- Mouse

@(private = "file")
button_of :: proc "contextless" (number: u8) -> (Mouse_Button, bool) {
	switch number {
	case sdl.BUTTON_LEFT:   return .Left, true
	case sdl.BUTTON_RIGHT:  return .Right, true
	case sdl.BUTTON_MIDDLE: return .Middle, true
	case sdl.BUTTON_X1:     return .Back, true
	case sdl.BUTTON_X2:     return .Forward, true
	}
	return .Left, false
}

@(private)
mouse_event :: proc(w: ^Window_Impl, e: ^sdl.Event) {
	#partial switch e.type {
	case .MOUSE_MOTION:
		w.mouse = Vec2{e.motion.x, e.motion.y} * w.factor
		window_dispatch(w, Mouse_Event{kind = .Move, pos = w.mouse, buttons = w.buttons, mods = modifiers_now()})
	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		button, known := button_of(e.button.button)
		if !known do return
		w.mouse = Vec2{e.button.x, e.button.y} * w.factor
		kind := Mouse_Kind.Down if e.button.down else .Up
		if e.button.down {
			// SDL 3.4 on X11 sends a click a second time, from the core events, when press and release reach it together
			now := i64(e.button.timestamp)
			again := button == w.press.button && near(w.mouse, w.press.pos)
			if again && now - w.press.released < 3_000_000 do return
			w.press.count = w.press.count + 1 if again && now - w.press.time < DOUBLE_CLICK else 1
			w.press.button, w.press.pos, w.press.time = button, w.mouse, now
			w.buttons += {button}
		} else {
			if button not_in w.buttons do return
			w.buttons -= {button}
			if button == w.press.button do w.press.released = i64(e.button.timestamp)
		}
		clicks := w.press.count if button == w.press.button else 1
		// The first press of a double click on the title went to the window manager
		if button == .Left && clicks == 1 && clock() - w.title_press.time < DOUBLE_CLICK && near(w.mouse, w.title_press.pos) do clicks = w.title_press.count + 1
		window_dispatch(w, Mouse_Event{kind, w.mouse, button, w.buttons, modifiers_now(), max(clicks, 1)})
		if kind == .Up && clicks == 2 do w.title_press = {}
	case .MOUSE_WHEEL:
		// SDL: x to the right, y away from the user. DOM: positive = towards the end of the content
		delta := Vec2{e.wheel.x, -e.wheel.y}
		if delta == {} do return
		precise := delta.x != f32(int(delta.x)) || delta.y != f32(int(delta.y))
		w.mouse = Vec2{e.wheel.mouse_x, e.wheel.mouse_y} * w.factor
		window_dispatch(w, Wheel_Event{pos = w.mouse, delta = delta * 40, precise = precise, mods = modifiers_now()})
	}
}

// A press that the window manager took to move the window.
@(private)
title_pressed :: proc(w: ^Window_Impl) {
	now := clock()
	count := 1
	if now - w.title_press.time < DOUBLE_CLICK && near(w.mouse, w.title_press.pos) do count = w.title_press.count + 1
	w.title_press = {now, w.mouse, count}
	if count == 2 do w.title_press = {}
	mods := modifiers_now()
	window_dispatch(w, Mouse_Event{.Down, w.mouse, .Left, {.Left}, mods, count})
	window_dispatch(w, Mouse_Event{.Up, w.mouse, .Left, {}, mods, count})
}

@(private)
mouse_crossed :: proc(w: ^Window_Impl, inside: bool) {
	w.mouse_inside = inside
	if inside {
		x, y: f32
		_ = sdl.GetMouseState(&x, &y)
		w.mouse = Vec2{x, y} * w.factor
		cursor_apply(w.cursor)
	}
	window_dispatch(w, Mouse_Event{kind = .Enter if inside else .Leave, pos = w.mouse, buttons = w.buttons, mods = modifiers_now()})
}

// Pinching arrives as a wheel event with Ctrl, like in browsers.
@(private)
pinch_event :: proc(w: ^Window_Impl, scale: f32) {
	if scale == 1 do return
	window_dispatch(w, Wheel_Event{pos = w.mouse, delta = {0, (1 - scale) * 100}, precise = true, mods = modifiers_now() + {.Ctrl}})
}

// ---- Cursors

@(private = "file")
cursor_apply :: proc(cursor: Cursor) {
	if cursor == .None {
		_ = sdl.HideCursor()
		return
	}
	SYSTEM := [Cursor]sdl.SystemCursor{
		.Default = .DEFAULT, .Pointer = .POINTER, .Text = .TEXT, .Vertical_Text = .TEXT, .Crosshair = .CROSSHAIR, .Move = .MOVE,
		.Grab = .POINTER, .Grabbing = .MOVE, .Not_Allowed = .NOT_ALLOWED, .Col_Resize = .EW_RESIZE, .Row_Resize = .NS_RESIZE,
		.Nwse_Resize = .NWSE_RESIZE, .Nesw_Resize = .NESW_RESIZE, .Copy = .DEFAULT, .Alias = .DEFAULT, .Wait = .PROGRESS, .None = .DEFAULT,
	}
	if app.cursors[cursor] == nil do app.cursors[cursor] = sdl.CreateSystemCursor(SYSTEM[cursor])
	if app.cursors[cursor] != nil do _ = sdl.SetCursor(app.cursors[cursor])
	if !sdl.CursorVisible() do _ = sdl.ShowCursor()
}

window_set_cursor :: proc(w: ^Window, cursor: Cursor) {
	i := impl(w)
	if i.cursor == cursor do return
	i.cursor = cursor
	if i.mouse_inside do cursor_apply(cursor)
}
