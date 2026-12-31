// Keyboard, input methods (IMM32), mouse, wheel and cursors.
//
// Order of events for one key press, the same as in Chromium:
//   Key_Event(down)  ->  if it was not handled: Composition_Event / Text_Event produced by that key  ->  Key_Event(up)
// While an input method consumes the key, Key_Event.key is "Process". Composition events are delivered even when the
// Key_Event was handled, because the input method has already changed its state. When a composition is committed the order is
// Composition_Event(End, text) followed by Text_Event(text): insert only the latter. A cancelled one ends with empty text.
//
// Some input methods (Korean) commit and then hand the key back, e.g. Enter, Tab or an arrow. Then the order is
//   Composition_Event(End) -> Text_Event -> Key_Event(down) with its real `key`  ->  Key_Event(up)
// and there is no "Process" event, so every press still gives exactly one Key_Event(down).
//
// The message loop does not call TranslateMessage. key_down does it, after the application had its chance: a shortcut types nothing and does
// not disturb a dead key. A dead key gives no composition here, as in every program on Windows.
package gfx

import "core:slice"
import win "core:sys/windows"

// Every message of the keyboard, the mouse and the input method.
@(private)
input_message :: proc(w: ^Window_Impl, message: u32, wparam: win.WPARAM, lparam: win.LPARAM) -> (result: win.LRESULT, handled: bool) {
	switch message {
	case win.WM_KEYDOWN, win.WM_SYSKEYDOWN: return key_down(w, message, wparam, lparam)
	case win.WM_KEYUP, win.WM_SYSKEYUP:     return key_up(w, wparam, lparam)
	case win.WM_CHAR:
		character(w, u16(wparam))
		return 0, true
	case win.WM_SYSCHAR:
		return 0, wparam != ' ' // Alt+Space: the system menu
	case win.WM_DEADCHAR, win.WM_SYSDEADCHAR:
		return 0, true
	case win.WM_UNICHAR:
		UNICODE_NOCHAR :: 0xFFFF
		if wparam == UNICODE_NOCHAR do return 1, true
		return 0, false
	case win.WM_INPUTLANGCHANGE:
		keys_layout_changed()
		return 0, false

	case win.WM_IME_SETCONTEXT:
		// The composed text is drawn by the app
		SHOW_COMPOSITION_WINDOW :: 0x80000000
		return win.DefWindowProcW(w.window, message, wparam, lparam & ~int(SHOW_COMPOSITION_WINDOW)), true
	case win.WM_IME_STARTCOMPOSITION:
		ime_place(w)
		return 0, true
	case win.WM_IME_COMPOSITION:
		ime_composition(w, u32(lparam))
		return 0, true
	case win.WM_IME_ENDCOMPOSITION:
		if w.composing || len(w.ime_ops) > 0 do ime_op(w, {kind = .Mark})
		return 0, true
	case win.WM_IME_REQUEST:
		return ime_request(w, wparam, lparam)

	case win.WM_MOUSEMOVE, win.WM_NCMOUSEMOVE:
		if message == win.WM_NCMOUSEMOVE && wparam != win.HTMAXBUTTON do return 0, false
		mouse_move(w, message, lparam)
		return 0, true
	case win.WM_MOUSELEAVE, win.WM_NCMOUSELEAVE:
		mouse_leave(w)
		return 0, true
	case win.WM_LBUTTONDOWN, win.WM_LBUTTONDBLCLK: return mouse_button(w, .Left, true, client_point(lparam))
	case win.WM_LBUTTONUP:                         return mouse_button(w, .Left, false, client_point(lparam))
	case win.WM_RBUTTONDOWN, win.WM_RBUTTONDBLCLK: return mouse_button(w, .Right, true, client_point(lparam))
	case win.WM_RBUTTONUP:                         return mouse_button(w, .Right, false, client_point(lparam))
	case win.WM_MBUTTONDOWN, win.WM_MBUTTONDBLCLK: return mouse_button(w, .Middle, true, client_point(lparam))
	case win.WM_MBUTTONUP:                         return mouse_button(w, .Middle, false, client_point(lparam))
	case win.WM_XBUTTONDOWN, win.WM_XBUTTONDBLCLK, win.WM_XBUTTONUP:
		button := Mouse_Button.Back if high_i16(int(wparam)) == 1 else .Forward
		mouse_button(w, button, message != win.WM_XBUTTONUP, client_point(lparam))
		return 1, true
	// The maximise button belongs to the system for hit testing, see window_windows.odin. The system must not press it, or it draws an old one
	case win.WM_NCLBUTTONDOWN, win.WM_NCLBUTTONDBLCLK:
		if wparam != win.HTMAXBUTTON do return 0, false
		return mouse_button(w, .Left, true, screen_point(w, lparam))
	case win.WM_NCLBUTTONUP:
		if wparam != win.HTMAXBUTTON do return 0, false
		return mouse_button(w, .Left, false, screen_point(w, lparam))
	case win.WM_NCRBUTTONDOWN, win.WM_NCRBUTTONUP:
		if wparam != win.HTMAXBUTTON do return 0, false
		return mouse_button(w, .Right, message == win.WM_NCRBUTTONDOWN, screen_point(w, lparam))
	case win.WM_CAPTURECHANGED:
		if HWND(uintptr(lparam)) != w.window && !w.capture_moves do release_all(w)
		return 0, true
	case win.WM_CANCELMODE:
		if w.buttons != {} do release_all(w)
		return 0, false
	case win.WM_MOUSEWHEEL, win.WM_MOUSEHWHEEL:
		wheel(w, message == win.WM_MOUSEHWHEEL, high_i16(int(wparam)), lparam)
		return 0, true
	case win.WM_SETCURSOR:
		hit := int(u16(lparam))
		if hit != win.HTCLIENT && hit != win.HTMAXBUTTON do return 0, false
		win.SetCursor(cursor_object(w.cursor))
		return 1, true
	}
	return 0, false
}

// ---- Input method state

// Queues or dispatches what the input method did. `text` is copied.
@(private = "file")
ime_op :: proc(w: ^Window_Impl, op: Ime_Op) {
	copied := op
	copied.text = transmute(string16)slice.clone(transmute([]u16)op.text, app.ctx.allocator)
	if w.in_key_down {
		append(&w.ime_ops, copied)
	} else {
		ime_apply(w, copied)
	}
}

@(private = "file")
ime_apply :: proc(w: ^Window_Impl, op: Ime_Op) {
	defer delete(op.text, app.ctx.allocator)
	switch op.kind {
	case .Mark:
		if len(op.text) == 0 {
			composition_end(w, {})
			return
		}
		if !w.composing {
			w.composing = true
			window_dispatch(w, Composition_Event{phase = .Start})
		}
		window_dispatch(w, Composition_Event{.Update, op.text, op.selection_start, op.selection_length})
	case .Insert:
		composition_end(w, op.text)
		if len(op.text) > 0 do window_dispatch(w, Text_Event{op.text})
	}
}

@(private = "file")
ime_apply_all :: proc(w: ^Window_Impl) {
	ops := slice.clone(w.ime_ops[:], context.temp_allocator)
	clear(&w.ime_ops)
	for op in ops do ime_apply(w, op)
}

@(private = "file")
composition_end :: proc(w: ^Window_Impl, text: string16) {
	if !w.composing do return
	w.composing = false
	window_dispatch(w, Composition_Event{.End, text, len(text), 0})
}

// Drops an unfinished composition. The input method must not keep its candidate window open.
@(private = "file")
composition_cancel :: proc(w: ^Window_Impl) {
	if !w.composing do return
	composition_end(w, {}) // first: what the input method says about it has no effect then
	if w.window == nil do return
	ctx := ImmGetContext(w.window)
	if ctx == nil do return
	COMPOSITIONSTR, CANCEL :: 0x15, 4
	ImmNotifyIME(ctx, COMPOSITIONSTR, CANCEL, 0)
	ImmReleaseContext(w.window, ctx)
}

@(private)
input_focus_lost :: proc(w: ^Window_Impl) {
	composition_cancel(w)
	w.fake_control = false
	w.high_surrogate = 0
}

@(private = "file")
ime_string :: proc(ctx: HIMC, what: u32) -> string16 {
	size := ImmGetCompositionStringW(ctx, what, nil, 0) // bytes, or a negative error
	if size <= 0 do return {}
	units := make([]u16, int(size + 1) / 2, context.temp_allocator)
	size = ImmGetCompositionStringW(ctx, what, raw_data(units), u32(size))
	return transmute(string16)units[:max(int(size), 0) / 2]
}

@(private = "file")
ime_composition :: proc(w: ^Window_Impl, changes: u32) {
	ctx := ImmGetContext(w.window)
	if ctx == nil do return
	defer ImmReleaseContext(w.window, ctx)
	if changes & GCS_RESULTSTR != 0 {
		if text := ime_string(ctx, GCS_RESULTSTR); len(text) > 0 do ime_op(w, {kind = .Insert, text = text})
	}
	if changes & GCS_COMPSTR != 0 {
		text := ime_string(ctx, GCS_COMPSTR)
		start, length := clamp(int(ImmGetCompositionStringW(ctx, GCS_CURSORPOS, nil, 0) & 0xFFFF), 0, len(text)), 0
		// The clause that is being converted is the selection
		if size := ImmGetCompositionStringW(ctx, GCS_COMPATTR, nil, 0); size > 0 {
			TARGET_CONVERTED, TARGET_NOTCONVERTED :: 1, 3
			attributes := make([]u8, size, context.temp_allocator)
			size = ImmGetCompositionStringW(ctx, GCS_COMPATTR, raw_data(attributes), u32(size))
			first, last := -1, -1
			for a, i in attributes[:clamp(int(size), 0, min(len(attributes), len(text)))] {
				if a != TARGET_CONVERTED && a != TARGET_NOTCONVERTED do continue
				if first < 0 do first = i
				last = i
			}
			if first >= 0 do start, length = first, last + 1 - first
		}
		ime_op(w, {.Mark, text, start, length})
	} else if changes == 0 {
		ime_op(w, {kind = .Mark})
	}
	ime_place(w)
}

@(private = "file")
ime_pixels :: proc(w: ^Window_Impl) -> RECT {
	r, k := w.ime_rect, w.scale
	return {i32(r.x * k), i32(r.y * k), i32((r.x + r.w) * k + 0.5), i32((r.y + r.h) * k + 0.5)}
}

// Tells the input method where the caret is.
@(private = "file")
ime_place :: proc(w: ^Window_Impl) {
	ctx := ImmGetContext(w.window)
	if ctx == nil do return
	defer ImmReleaseContext(w.window, ctx)
	CFS_POINT, CFS_EXCLUDE :: 0x2, 0x80
	r := ime_pixels(w)
	composition := COMPOSITIONFORM{style = CFS_POINT, pos = {r.left, r.top}}
	ImmSetCompositionWindow(ctx, &composition)
	candidates := CANDIDATEFORM{style = CFS_EXCLUDE, pos = {r.left, r.bottom}, area = r}
	ImmSetCandidateWindow(ctx, &candidates)
}

@(private = "file")
ime_request :: proc(w: ^Window_Impl, what: win.WPARAM, lparam: win.LPARAM) -> (win.LRESULT, bool) {
	QUERY_CHARACTER_POSITION :: 6
	if what != QUERY_CHARACTER_POSITION || lparam == 0 do return 0, false
	out := (^IMECHARPOSITION)(uintptr(lparam))
	r := ime_pixels(w)
	p := POINT{r.left, r.top}
	win.ClientToScreen(w.window, &p)
	out.pos = p
	out.line_height = u32(max(r.bottom - r.top, 1))
	win.GetClientRect(w.window, &out.document)
	corner: POINT
	win.ClientToScreen(w.window, &corner)
	out.document = {out.document.left + corner.x, out.document.top + corner.y, out.document.right + corner.x, out.document.bottom + corner.y}
	return 1, true
}

// Rectangle of the caret (or of the composed text) in window coordinates; candidate windows open next to it.
window_set_ime_rect :: proc(w: ^Window, rect: Rect) {
	i := impl(w)
	if i.ime_rect == rect do return
	i.ime_rect = rect
	if i.composing do ime_place(i)
}

// Whether a text field has the focus. While disabled there are only Key_Events: no Text_Event and no composition.
// Enabled by default. Disabling cancels a running composition.
window_set_ime_enabled :: proc(w: ^Window, enabled: bool) {
	i := impl(w)
	if i.ime_enabled == enabled || i.destroyed do return
	if !enabled do composition_cancel(i)
	i.ime_enabled = enabled
	DEFAULT :: 0x10
	ImmAssociateContextEx(i.window, nil, DEFAULT if enabled else 0)
}

// Ends a running composition without its text, e.g. when the caret is moved with the mouse.
window_cancel_composition :: proc(w: ^Window) { composition_cancel(impl(w)) }

// Shows the emoji and symbol panel; the choice arrives as Text_Event. There is no other way than to press its shortcut, Win+".".
window_show_emoji_panel :: proc(w: ^Window) {
	key :: proc(code: u16, up: bool) -> win.INPUT {
		KEYEVENTF_KEYUP :: 2
		input: win.INPUT
		input.type = .KEYBOARD
		input.ki.wVk = code
		input.ki.dwFlags = KEYEVENTF_KEYUP if up else 0
		return input
	}
	keys := [4]win.INPUT{key(win.VK_LWIN, false), key(win.VK_OEM_PERIOD, false), key(win.VK_OEM_PERIOD, true), key(win.VK_LWIN, true)}
	win.SendInput(len(keys), &keys[0], size_of(win.INPUT))
}

// ---- Keyboard

// Makes WM_CHAR and the messages of the input method out of the current key message. Inside of a loop of Windows, that loop has done it.
@(private = "file")
translate :: proc(w: ^Window_Impl) {
	m := app.message
	if m != nil && m.hwnd == w.window do win.TranslateMessage(m)
}

@(private = "file")
key_down :: proc(w: ^Window_Impl, message: u32, wparam: win.WPARAM, lparam: win.LPARAM) -> (win.LRESULT, bool) {
	key := u32(wparam)
	switch key {
	case VK_PACKET: // text from another program or from the emoji panel, not a key
		translate(w)
		return 0, true
	case VK_PROCESSKEY:
		process_key(w, lparam)
		return 0, true
	case win.VK_CONTROL:
		if u32(lparam) & (1 << 24) == 0 && comes_with_alt_gr(w) {
			w.fake_control = true
			return 0, true
		}
	}
	e := key_event_of(key, lparam, true, w.fake_control)
	handled := window_dispatch(w, e)
	if w.destroyed do return 0, true
	if handled do return 0, true
	if message == win.WM_SYSKEYDOWN && key == win.VK_F4 do return 0, false // closes the window
	// Ctrl alone never types: Ctrl+Space would give a space
	if .Ctrl in e.mods && .Alt not_in e.mods && e.key != "Dead" do return 0, true
	translate(w)
	return 0, true
}

// The input method has taken the key. It may hand it back after a commit: then a second message with the real key waits already.
@(private = "file")
process_key :: proc(w: ^Window_Impl, lparam: win.LPARAM) {
	w.in_key_down = true
	translate(w)
	POSTED :: 0x0008 << 16 // PM_QS_POSTMESSAGE: does not touch keys that are still to come
	m: win.MSG
	for win.PeekMessageW(&m, w.window, win.WM_IME_STARTCOMPOSITION, win.WM_IME_COMPOSITION, win.PM_REMOVE | POSTED) do win.DispatchMessageW(&m)
	for win.PeekMessageW(&m, w.window, win.WM_IME_SETCONTEXT, win.WM_IME_REQUEST, win.PM_REMOVE | POSTED) do win.DispatchMessageW(&m)
	w.in_key_down = false
	if w.destroyed do return

	scan, extended := scan_of(VK_PROCESSKEY, lparam)
	handed_back := false
	if win.PeekMessageW(&m, w.window, win.WM_KEYDOWN, win.WM_KEYDOWN, win.PM_NOREMOVE | POSTED) && m.wParam != VK_PROCESSKEY {
		other, other_extended := scan_of(u32(m.wParam), m.lParam)
		handed_back = scan == other && extended == other_extended
	}
	if !handed_back {
		e := Key_Event{down = true, repeat = u32(lparam) & (1 << 30) != 0, code = code_of(VK_PROCESSKEY, lparam), key = "Process"}
		e.left_mods, e.right_mods = modifier_sides(w.fake_control)
		e.mods = modifiers_now(w.fake_control)
		// The names are those of the key without the input method
		VSC_TO_VK_EX :: 3
		if real := MapVirtualKeyExW(scan | (0xE000 if extended else 0), VSC_TO_VK_EX, GetKeyboardLayout(0)); real != 0 {
			plain := key_event_of(real, lparam, true, w.fake_control)
			e.key_unmodified, e.key_shifted = plain.key_unmodified, plain.key_shifted
		}
		window_dispatch(w, e)
	}
	ime_apply_all(w)
}

// AltGr sends a left Ctrl and then the right Alt, at the same moment.
@(private = "file")
comes_with_alt_gr :: proc(w: ^Window_Impl) -> bool {
	next: win.MSG
	if !win.PeekMessageW(&next, w.window, win.WM_KEYFIRST, win.WM_KEYLAST, win.PM_NOREMOVE) do return false
	if next.message != win.WM_KEYDOWN && next.message != win.WM_SYSKEYDOWN do return false
	return next.wParam == win.VK_MENU && u32(next.lParam) & (1 << 24) != 0 && i32(next.time) == GetMessageTime()
}

@(private = "file")
key_up :: proc(w: ^Window_Impl, wparam: win.WPARAM, lparam: win.LPARAM) -> (win.LRESULT, bool) {
	key := u32(wparam)
	if key == VK_PACKET do return 0, true
	if key == win.VK_CONTROL && w.fake_control && u32(lparam) & (1 << 24) == 0 {
		w.fake_control = false
		return 0, true
	}
	window_dispatch(w, key_event_of(key, lparam, false, w.fake_control))
	if !w.destroyed do translate(w) // the end of Alt + digits gives a character
	return 0, true
}

@(private = "file")
character :: proc(w: ^Window_Impl, unit: u16) {
	units := [2]u16{unit, 0}
	count := 1
	if unit >= 0xD800 && unit < 0xDC00 {
		w.high_surrogate = unit
		return
	}
	high := w.high_surrogate
	w.high_surrogate = 0
	if unit >= 0xDC00 && unit < 0xE000 {
		if high == 0 do return
		units, count = {high, unit}, 2
	}
	if !w.ime_enabled || unit < 0x20 || unit == 0x7F do return
	window_dispatch(w, Text_Event{transmute(string16)units[:count]})
}

// ---- Mouse

@(private = "file")
client_point :: proc(lparam: win.LPARAM) -> [2]i32 { return {low_i16(lparam), high_i16(lparam)} }

@(private)
screen_point :: proc(w: ^Window_Impl, lparam: win.LPARAM) -> [2]i32 {
	p := POINT{low_i16(lparam), high_i16(lparam)}
	win.ScreenToClient(w.window, &p)
	return {p.x, p.y}
}

@(private)
to_points :: proc(w: ^Window_Impl, p: [2]i32) -> Vec2 { return Vec2{f32(p.x), f32(p.y)} / w.scale }

@(private = "file")
mouse_event :: proc(w: ^Window_Impl, kind: Mouse_Kind, at: [2]i32) {
	window_dispatch(w, Mouse_Event{kind = kind, pos = to_points(w, at), buttons = w.buttons, mods = modifiers_now(w.fake_control)})
}

@(private = "file")
mouse_move :: proc(w: ^Window_Impl, message: u32, lparam: win.LPARAM) {
	in_frame := message == win.WM_NCMOUSEMOVE
	at := screen_point(w, lparam) if in_frame else client_point(lparam)
	// Each call replaces the other kind; the messages for leaving one part while the pointer is on the other are sorted out in mouse_leave
	track := win.TRACKMOUSEEVENT{cbSize = size_of(win.TRACKMOUSEEVENT), dwFlags = win.TME_LEAVE | (win.TME_NONCLIENT if in_frame else 0), hwndTrack = w.window}
	win.TrackMouseEvent(&track)
	if !w.mouse_inside {
		w.mouse_inside = true
		w.last_pos = at
		mouse_event(w, .Enter, at)
		if w.destroyed do return
		mouse_event(w, .Move, at)
		return
	}
	if at == w.last_pos do return // Windows repeats the last one whenever windows change
	w.last_pos = at
	mouse_event(w, .Move, at)
}

@(private = "file")
mouse_leave :: proc(w: ^Window_Impl) {
	if !w.mouse_inside do return
	p: POINT
	win.GetCursorPos(&p)
	if win.WindowFromPoint(p) == w.window {
		hit := win.SendMessageW(w.window, win.WM_NCHITTEST, 0, int(u32(u16(p.x)) | u32(u16(p.y)) << 16))
		if hit == win.HTCLIENT || hit == win.HTMAXBUTTON do return // from one part of the window to the other
	}
	w.mouse_inside = false
	mouse_event(w, .Leave, w.last_pos)
}

@(private = "file")
mouse_button :: proc(w: ^Window_Impl, button: Mouse_Button, down: bool, at: [2]i32) -> (win.LRESULT, bool) {
	if down {
		// Counted here, because Windows stops at two
		time := u32(GetMessageTime())
		c := &w.click
		near := abs(at.x - c.pos.x) <= win.GetSystemMetrics(win.SM_CXDOUBLECLK) / 2 && abs(at.y - c.pos.y) <= win.GetSystemMetrics(win.SM_CYDOUBLECLK) / 2
		c.count = c.count + 1 if near && c.button == button && time - c.time <= GetDoubleClickTime() && c.count > 0 else 1
		c.button, c.time, c.pos = button, time, at
		if w.buttons == {} do win.SetCapture(w.window)
		w.buttons += {button}
	} else {
		if button not_in w.buttons do return 0, true // the press went to a menu, or the release was already synthesized
		w.buttons -= {button}
		if w.buttons == {} {
			w.capture_moves = true
			win.ReleaseCapture()
			w.capture_moves = false
		}
	}
	window_dispatch(w, Mouse_Event{
		kind = .Down if down else .Up, pos = to_points(w, at), button = button, buttons = w.buttons, mods = modifiers_now(w.fake_control),
		clicks = max(w.click.count, 1),
	})
	return 0, true
}

@(private = "file")
KEY_OF_BUTTON := [Mouse_Button]i32{.Left = win.VK_LBUTTON, .Middle = win.VK_MBUTTON, .Right = win.VK_RBUTTON, .Back = win.VK_XBUTTON1, .Forward = win.VK_XBUTTON2}

@(private = "file")
button_is_down :: proc(button: Mouse_Button) -> bool {
	b := button
	// This call knows the buttons of the device, not their meaning
	if win.GetSystemMetrics(win.SM_SWAPBUTTON) != 0 {
		if b == .Left do b = .Right
		else if b == .Right do b = .Left
	}
	return win.GetAsyncKeyState(KEY_OF_BUTTON[b]) < 0
}
@(private)
left_button_is_down :: proc() -> bool { return button_is_down(.Left) }

@(private = "file")
release :: proc(w: ^Window_Impl, only_released: bool) {
	p: POINT
	win.GetCursorPos(&p)
	win.ScreenToClient(w.window, &p)
	for button in Mouse_Button {
		if w.destroyed do return
		if button not_in w.buttons || (only_released && button_is_down(button)) do continue
		w.buttons -= {button}
		window_dispatch(w, Mouse_Event{kind = .Up, pos = to_points(w, {p.x, p.y}), button = button, buttons = w.buttons, mods = modifiers_now(), clicks = 1})
	}
}

// Reports releases that a menu or a drag session swallowed.
@(private)
sync_buttons :: proc(w: ^Window_Impl) { release(w, true) }

// The mouse now belongs to another window, which will get the releases.
@(private = "file")
release_all :: proc(w: ^Window_Impl) { release(w, false) }

@(private = "file")
wheel_settings: struct { known: bool, lines, characters: u32 }

@(private)
wheel_settings_changed :: proc() { wheel_settings.known = false }

// Wheel deltas have the DOM sign (positive = towards the end of the content) and are in points. A notch of an ordinary mouse
// wheel is 100 points for the usual three lines, as in Chromium. Touchpads and fine wheels send parts of a notch.
@(private = "file")
wheel :: proc(w: ^Window_Impl, horizontal: bool, amount: i32, lparam: win.LPARAM) {
	NOTCH :: 120
	if amount == 0 do return
	if !wheel_settings.known {
		SPI_GETWHEELSCROLLLINES, SPI_GETWHEELSCROLLCHARS :: 0x68, 0x6C
		wheel_settings = {true, 3, 3}
		win.SystemParametersInfoW(SPI_GETWHEELSCROLLLINES, 0, &wheel_settings.lines, 0)
		win.SystemParametersInfoW(SPI_GETWHEELSCROLLCHARS, 0, &wheel_settings.characters, 0)
	}
	time := now()
	// Some deltas of a touchpad are whole notches by chance
	if amount % NOTCH != 0 do w.wheel_precise_until = time + 0.5
	precise := time < w.wheel_precise_until
	PAGE :: max(u32)
	LINE :: 100.0 / 3
	lines := wheel_settings.characters if horizontal else wheel_settings.lines
	step := (w.size.x if horizontal else w.size.y) * 0.9 if lines == PAGE else f32(min(lines, 100)) * LINE
	distance := f32(amount) / NOTCH * step
	if distance == 0 do return
	window_dispatch(w, Wheel_Event{
		pos = to_points(w, screen_point(w, lparam)), delta = {distance, 0} if horizontal else {0, -distance}, precise = precise,
		mods = modifiers_now(w.fake_control), // pinching arrives with Ctrl from Windows
	})
}

// ---- Cursors

@(private = "file")
cursor_object :: proc(cursor: Cursor) -> win.HCURSOR {
	@(static) cache_: [Cursor]win.HCURSOR
	if cursor == .None do return nil
	if cache_[cursor] != nil do return cache_[cursor]
	system :: proc(number: uintptr) -> win.HCURSOR { return win.LoadCursorW(nil, cstring16(rawptr(number))) }
	ARROW, IBEAM, WAIT, CROSS, NWSE, NESW, WE, NS, ALL, NO, HAND :: 32512, 32513, 32514, 32515, 32642, 32643, 32644, 32645, 32646, 32648, 32649
	// The cursors of dragging are in the library that does it
	ole :: proc(number: uintptr) -> win.HCURSOR { return win.LoadCursorW(win.HINSTANCE(win.GetModuleHandleW("ole32.dll")), cstring16(rawptr(number))) }
	c: win.HCURSOR
	switch cursor {
	case .Default, .None:       c = system(ARROW)
	case .Pointer, .Grab:       c = system(HAND)
	case .Text, .Vertical_Text: c = system(IBEAM)
	case .Crosshair:            c = system(CROSS)
	case .Move, .Grabbing:      c = system(ALL)
	case .Not_Allowed:          c = system(NO)
	case .Col_Resize:           c = system(WE)
	case .Row_Resize:           c = system(NS)
	case .Nwse_Resize:          c = system(NWSE)
	case .Nesw_Resize:          c = system(NESW)
	case .Copy:                 c = ole(3)
	case .Alias:                c = ole(4)
	case .Wait:                 c = system(WAIT)
	}
	if c == nil do c = system(ARROW)
	cache_[cursor] = c
	return c
}

window_set_cursor :: proc(w: ^Window, cursor: Cursor) {
	i := impl(w)
	if i.cursor == cursor do return
	i.cursor = cursor
	if i.mouse_inside do win.SetCursor(cursor_object(cursor))
}
