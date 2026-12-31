// Keyboard, input methods (NSTextInputClient), mouse, wheel and cursors.
//
// Order of events for one key press, the same as in Chromium:
//   Key_Event(down)  ->  if it was not handled: Composition_Event / Text_Event produced by that key  ->  Key_Event(up)
// While an input method consumes the key, Key_Event.key is "Process". Composition events are delivered even when the
// Key_Event was handled, because the input method has already changed its state. When a composition is committed the order is
// Composition_Event(End, text) followed by Text_Event(text): insert only the latter. A cancelled one ends with empty text.
//
// Some input methods (Korean, dead keys) commit and then hand the key back, e.g. Enter, Tab or an arrow. Then the order is
//   Composition_Event(End) -> Text_Event -> Key_Event(down) with its real `key`  ->  Key_Event(up)
// and there is no "Process" event, so every press still gives exactly one Key_Event(down).
package gfx

import "base:runtime"
import "core:slice"
import NS "core:sys/darwin/Foundation"

// ---- Input method state

// Queues or dispatches what the input method did. `text` is copied.
@(private = "file")
ime_op :: proc(w: ^Window_Impl, op: Ime_Op) {
	copied := op
	copied.text = transmute(string16)slice.clone(transmute([]u16)op.text)
	if w.in_key_down {
		append(&w.ime_ops, copied)
	} else {
		ime_apply(w, copied)
	}
}

@(private = "file")
ime_apply :: proc(w: ^Window_Impl, op: Ime_Op) {
	defer delete(op.text)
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
composition_end :: proc(w: ^Window_Impl, text: string16) {
	if !w.composing do return
	w.composing = false
	window_dispatch(w, Composition_Event{.End, text, len(text), 0})
}

@(private = "file")
input_context :: proc(w: ^Window_Impl) -> id { return send(id, w.view, "inputContext") }

// Ends an unfinished composition and keeps its text, as browsers do. The input method must not keep its candidate window open.
@(private = "file")
composition_finish :: proc(w: ^Window_Impl) {
	if len(w.marked) == 0 && !w.composing do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	// What the input method did with the key that is being handled belongs to this composition. Without one it is just about to start.
	ops := slice.clone(w.ime_ops[:], context.temp_allocator)
	clear(&w.ime_ops)
	text := slice.clone(w.marked[:], context.temp_allocator)
	clear(&w.marked)
	w.marked_selection = {}
	send(nil, input_context(w), "discardMarkedText")
	for op in ops {
		if w.composing do ime_apply(w, op)
		else do delete(op.text)
	}
	if w.composing do ime_apply(w, {kind = .Insert, text = transmute(string16)slice.clone(text)})
}

@(private)
input_focus_lost :: proc(w: ^Window_Impl) {
	composition_finish(w)
}

// Rectangle of the caret (or of the composed text) in window coordinates; candidate windows open next to it.
window_set_ime_rect :: proc(w: ^Window, rect: Rect) {
	i := impl(w)
	if i.ime_rect == rect do return
	i.ime_rect = rect
	if len(i.marked) > 0 do send(nil, input_context(i), "invalidateCharacterCoordinates")
}

// Whether a text field has the focus. While disabled there are only Key_Events: no Text_Event and no composition.
// Enabled by default. Disabling ends a running composition.
window_set_ime_enabled :: proc(w: ^Window, enabled: bool) {
	i := impl(w)
	if i.ime_enabled == enabled do return
	if !enabled do composition_finish(i)
	i.ime_enabled = enabled
}

// Ends a running composition, e.g. when the caret is moved with the mouse. Its text is committed: Composition_Event(End) and Text_Event
// arrive before this returns.
window_cancel_composition :: proc(w: ^Window) { composition_finish(impl(w)) }

// Shows the emoji and symbol panel; the choice arrives as Text_Event.
window_show_emoji_panel :: proc(w: ^Window) { send(nil, app.ns, "orderFrontCharacterPalette:", id(nil)) }

// ---- NSTextInputClient

// Input methods and dictation can insert function-key and control characters for keys they do not know.
@(private = "file")
printable :: proc(text: string16) -> bool {
	for u in transmute([]u16)text {
		if (u >= 0x20 && u != 0x7F && !(u >= 0xF700 && u <= 0xF7FF)) || u == '\n' || u == '\t' do return true
	}
	return false
}

// The part of the composed text that a replacement range names. Not ok: the range names nothing, or text outside of the composition,
// which is not known here; then the whole composition is meant.
@(private = "file")
marked_part :: proc(w: ^Window_Impl, r: NSRange) -> (from, to: int, ok: bool) {
	n := uint(len(w.marked))
	if n == 0 || r.location > n || r.length > n - r.location do return
	return int(r.location), int(r.location + r.length), true
}

@(private = "file")
insert_text :: proc "c" (self: id, _: SEL, object: id, replacement: NSRange) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	was_marked := len(w.marked) > 0
	if was_marked do w.ime_touched = true
	text := string16_from_ns(object)
	if from, to, ok := marked_part(w, replacement); ok {
		text = transmute(string16)slice.concatenate([][]u16{w.marked[:from], transmute([]u16)text, w.marked[to:]}, context.temp_allocator)
	}
	clear(&w.marked)
	w.marked_selection = {}
	if !printable(text) {
		if was_marked do ime_op(w, {kind = .Mark})
		return
	}
	if was_marked && w.in_key_down do w.ime_committed = true
	ime_op(w, {kind = .Insert, text = text})
}

@(private = "file")
set_marked_text :: proc "c" (self: id, _: SEL, object: id, selected, replacement: NSRange) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	text := string16_from_ns(object)
	w.ime_touched = true
	start := min(selected.location, uint(len(text))) if selected.location != NOT_FOUND else uint(len(text))
	length := min(selected.length, uint(len(text)) - start)
	if from, to, ok := marked_part(w, replacement); ok {
		start += uint(from)
		text = transmute(string16)slice.concatenate([][]u16{w.marked[:from], transmute([]u16)text, w.marked[to:]}, context.temp_allocator)
	}
	clear(&w.marked)
	append(&w.marked, ..transmute([]u16)text)
	w.marked_selection = {start, length}
	ime_op(w, {.Mark, text, int(start), int(length)})
}

@(private = "file")
unmark_text :: proc "c" (self: id, _: SEL) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	if len(w.marked) == 0 do return
	// The text stays: this commits it.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	text := slice.clone(w.marked[:], context.temp_allocator)
	clear(&w.marked)
	w.marked_selection = {}
	w.ime_touched = true
	if w.in_key_down do w.ime_committed = true
	ime_op(w, {kind = .Insert, text = transmute(string16)text})
}

@(private = "file")
has_marked_text :: proc "c" (self: id, _: SEL) -> NS.BOOL {
	w := (^Window_Impl)(object_slot(self)^)
	return w != nil && len(w.marked) > 0
}
@(private = "file")
marked_range :: proc "c" (self: id, _: SEL) -> NSRange {
	w := (^Window_Impl)(object_slot(self)^)
	return {0, uint(len(w.marked))} if w != nil && len(w.marked) > 0 else {NOT_FOUND, 0}
}
@(private = "file")
selected_range :: proc "c" (self: id, _: SEL) -> NSRange {
	w := (^Window_Impl)(object_slot(self)^)
	return w.marked_selection if w != nil else {}
}

@(private = "file")
attributed_substring :: proc "c" (self: id, _: SEL, range: NSRange, actual: ^NSRange) -> id {
	context = app.ctx
	w := (^Window_Impl)(object_slot(self)^)
	if w == nil || range.location >= uint(len(w.marked)) do return nil // only the composition is known here
	r := NSRange{range.location, min(range.length, uint(len(w.marked)) - range.location)}
	if actual != nil do actual^ = r
	text := transmute(string16)w.marked[r.location:][:r.length]
	object := send(id, send(id, class("NSAttributedString"), "alloc"), "initWithString:", ns_string16(text))
	return send(id, object, "autorelease")
}

@(private = "file")
valid_attributes :: proc "c" (self: id, _: SEL) -> id { return send(id, class("NSArray"), "array") }

@(private = "file")
first_rect :: proc "c" (self: id, _: SEL, range: NSRange, actual: ^NSRange) -> NSRect {
	context = app.ctx
	w := (^Window_Impl)(object_slot(self)^)
	if w == nil do return {}
	if actual != nil do actual^ = range
	r := w.ime_rect
	in_window := send(NSRect, w.view, "convertRect:toView:", NSRect{f64(r.x), f64(r.y), f64(r.w), f64(r.h)}, id(nil))
	return send(NSRect, w.window, "convertRectToScreen:", in_window)
}

@(private = "file")
character_index :: proc "c" (self: id, _: SEL, point: NSPoint) -> uint { return NOT_FOUND }

// Commands such as deleteBackward: carry no news, the key is reported as Key_Event. But a command right after a commit says
// that the input method did not consume the key. That includes noop:, which AppKit sends for keys without a binding.
@(private = "file")
do_command :: proc "c" (self: id, _: SEL, command: SEL) {
	w := (^Window_Impl)(object_slot(self)^)
	if w != nil && w.in_key_down && w.ime_committed do w.ime_passed_on = true
}

// ---- Keyboard

@(private = "file")
key_down :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	send(nil, class("NSCursor"), "setHiddenUntilMouseMoves:", YES)
	e := key_event_of(event, true)
	reported := w.equivalent_time != 0 && w.equivalent_time == send(f64, event, "timestamp")
	w.equivalent_time = 0

	if w.ime_enabled {
		// The input method goes first, because only it knows whether the key belongs to a composition.
		w.ime_touched = len(w.marked) > 0
		w.ime_committed, w.ime_passed_on = false, false
		w.in_key_down = true
		send(nil, self, "interpretKeyEvents:", ns_array(event))
		w.in_key_down = false
		if w.ime_passed_on && len(w.marked) == 0 {
			ops := slice.clone(w.ime_ops[:], context.temp_allocator)
			clear(&w.ime_ops)
			for op in ops do ime_apply(w, op)
			if !reported do window_dispatch(w, e)
			return
		}
		if w.ime_touched && e.key != "Dead" do e.key = "Process"
	}
	handled := !reported && window_dispatch(w, e)
	ops := slice.clone(w.ime_ops[:], context.temp_allocator)
	clear(&w.ime_ops)
	for op in ops {
		if handled && op.kind == .Insert && !w.composing {
			delete(op.text) // a shortcut, not text
		} else {
			ime_apply(w, op)
		}
	}
}

@(private = "file")
key_up :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	window_dispatch(w, key_event_of(event, false))
}

@(private = "file")
flags_changed :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	key_code := send(u16, event, "keyCode")
	flags := send(uint, event, "modifierFlags")
	down, known := modifier_is_down(key_code, flags)
	if !known do return
	name := KEYS[key_code]
	e := Key_Event{down = down, code = name.code, key = name.key, mods = modifiers_of(flags)}
	e.left_mods, e.right_mods = modifier_sides(flags)
	window_dispatch(w, e)
}

// Called before the menu bar sees a key with Command or Control: the application's own key bindings win over menu items.
@(private = "file")
perform_key_equivalent :: proc "c" (self: id, _: SEL, event: id) -> NS.BOOL {
	context = app.ctx
	KEY_DOWN :: uint(10)
	if send(uint, event, "type") != KEY_DOWN do return false
	w := callback_begin(self)
	if w == nil do return false
	defer callback_end(w)
	if !send(bool, w.window, "isKeyWindow") || len(w.marked) > 0 do return false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	flags := send(uint, event, "modifierFlags")
	if flags & (FLAG_META | FLAG_CTRL) == 0 do return false // plain keys come through keyDown:
	time := send(f64, event, "timestamp")
	if time == w.equivalent_time do return false
	w.equivalent_time = time // keyDown: follows if no menu item takes the key
	return window_dispatch(w, key_event_of(event, true))
}

// Edit menu items with a standard role, when the focus is in our view.
@(private = "file")
edit_action :: proc "c" (self: id, _: SEL, sender: id) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if app.menu_call != nil && responds(sender, "tag") do app.menu_call(app.menu_data, send(int, sender, "tag"))
}

// ---- Mouse

@(private)
event_position :: proc "contextless" (w: ^Window_Impl, in_window: NSPoint) -> Vec2 {
	p := send(NSPoint, w.view, "convertPoint:fromView:", in_window, id(nil))
	return {f32(p.x), f32(p.y)}
}

@(private = "file")
button_of :: proc "contextless" (number: int) -> (Mouse_Button, bool) {
	switch number { // AppKit: 0 left, 1 right, 2 middle
	case 0: return .Left, true
	case 1: return .Right, true
	case 2: return .Middle, true
	case 3: return .Back, true
	case 4: return .Forward, true
	}
	return .Left, false
}

@(private = "file")
mouse_event :: proc(self, event: id, kind: Mouse_Kind) {
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	e := Mouse_Event{kind = kind, pos = event_position(w, send(NSPoint, event, "locationInWindow"))}
	e.mods = modifiers_of(send(uint, event, "modifierFlags"))
	if kind == .Down || kind == .Up {
		button, known := button_of(send(int, event, "buttonNumber"))
		if !known do return
		e.button = button
		e.clicks = send(int, event, "clickCount")
		if kind == .Down {
			w.buttons += {button}
			release(w.last_mouse)
			w.last_mouse = retain(event)
		} else {
			if button not_in w.buttons do return // the press went to a menu, or the release was already synthesized
			w.buttons -= {button}
		}
	}
	e.buttons = w.buttons
	window_dispatch(w, e)
}

// Reports releases that a menu or a drag session swallowed.
@(private)
sync_buttons :: proc(w: ^Window_Impl) {
	pressed := send(uint, class("NSEvent"), "pressedMouseButtons")
	pos := event_position(w, send(NSPoint, w.window, "mouseLocationOutsideOfEventStream"))
	mods := modifiers_of(send(uint, class("NSEvent"), "modifierFlags"))
	for number in 0 ..= 4 {
		button, _ := button_of(number)
		if button not_in w.buttons || pressed & (1 << uint(number)) != 0 do continue
		w.buttons -= {button}
		window_dispatch(w, Mouse_Event{kind = .Up, pos = pos, button = button, buttons = w.buttons, mods = mods, clicks = 1})
	}
}

@(private = "file")
mouse_down :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	mouse_event(self, event, .Down)
}
@(private = "file")
mouse_up :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	mouse_event(self, event, .Up)
}
@(private = "file")
mouse_moved :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	if w := (^Window_Impl)(object_slot(self)^); w != nil do w.mouse_inside = true
	mouse_event(self, event, .Move)
}
@(private = "file")
mouse_entered :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	if w := (^Window_Impl)(object_slot(self)^); w != nil do w.mouse_inside = true
	mouse_event(self, event, .Enter)
}
@(private = "file")
mouse_exited :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	if w := (^Window_Impl)(object_slot(self)^); w != nil do w.mouse_inside = false
	mouse_event(self, event, .Leave)
}

// Wheel deltas have the DOM sign (positive = towards the end of the content) and are in points. A notch of an ordinary mouse
// wheel is 40 points per line, as in Chromium.
@(private = "file")
scroll_wheel :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	precise := send(bool, event, "hasPreciseScrollingDeltas")
	delta := Vec2{f32(send(f64, event, "scrollingDeltaX")), f32(send(f64, event, "scrollingDeltaY"))} * -1
	if !precise do delta *= 40
	if delta == {} do return
	window_dispatch(w, Wheel_Event{
		pos = event_position(w, send(NSPoint, event, "locationInWindow")), delta = delta, precise = precise,
		momentum = send(uint, event, "momentumPhase") != 0, mods = modifiers_of(send(uint, event, "modifierFlags")),
	})
}

// Pinching arrives as a wheel event with Ctrl, like in browsers.
@(private = "file")
magnify :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	amount := f32(send(f64, event, "magnification"))
	if amount == 0 do return
	window_dispatch(w, Wheel_Event{
		pos = event_position(w, send(NSPoint, event, "locationInWindow")), delta = {0, -amount * 100}, precise = true,
		mods = modifiers_of(send(uint, event, "modifierFlags")) + {.Ctrl},
	})
}

@(private = "file")
returns_yes :: proc "c" (self: id, _: SEL) -> NS.BOOL { return true }
@(private = "file")
returns_no :: proc "c" (self: id, _: SEL) -> NS.BOOL { return false }
@(private = "file")
returns_no_event :: proc "c" (self: id, _: SEL, event: id) -> NS.BOOL { return false }

// ---- Cursors

@(private = "file")
invisible_cursor: id

@(private = "file")
cursor_object :: proc(cursor: Cursor) -> id {
	c := class("NSCursor")
	// Diagonal resize, move and wait cursors are public only from macOS 15 on, or not at all; ask before using them.
	optional :: proc(name: cstring, fallback: id) -> id {
		return send(id, class("NSCursor"), "performSelector:", selector(name)) if responds(class("NSCursor"), name) else fallback
	}
	frame_resize :: proc(position: uint, private_name: cstring) -> id {
		cursors := class("NSCursor")
		ALL_DIRECTIONS :: uint(3)
		if responds(cursors, "frameResizeCursorFromPosition:inDirections:") {
			return send(id, cursors, "frameResizeCursorFromPosition:inDirections:", position, ALL_DIRECTIONS)
		}
		return optional(private_name, send(id, cursors, "crosshairCursor"))
	}
	switch cursor {
	case .Default:       return send(id, c, "arrowCursor")
	case .Pointer:       return send(id, c, "pointingHandCursor")
	case .Text:          return send(id, c, "IBeamCursor")
	case .Vertical_Text: return send(id, c, "IBeamCursorForVerticalLayout")
	case .Crosshair:     return send(id, c, "crosshairCursor")
	case .Move:          return optional("_moveCursor", send(id, c, "openHandCursor"))
	case .Grab:          return send(id, c, "openHandCursor")
	case .Grabbing:      return send(id, c, "closedHandCursor")
	case .Not_Allowed:   return send(id, c, "operationNotAllowedCursor")
	case .Col_Resize:    return optional("columnResizeCursor", send(id, c, "resizeLeftRightCursor"))
	case .Row_Resize:    return optional("rowResizeCursor", send(id, c, "resizeUpDownCursor"))
	case .Nwse_Resize:   return frame_resize(1 | 2, "_windowResizeNorthWestSouthEastCursor")
	case .Nesw_Resize:   return frame_resize(1 | 8, "_windowResizeNorthEastSouthWestCursor")
	case .Copy:          return send(id, c, "dragCopyCursor")
	case .Alias:         return send(id, c, "dragLinkCursor")
	case .Wait:          return optional("busyButClickableCursor", send(id, c, "arrowCursor"))
	case .None:
		if invisible_cursor == nil {
			image := send(id, send(id, class("NSImage"), "alloc"), "initWithSize:", NSSize{1, 1})
			invisible_cursor = send(id, send(id, c, "alloc"), "initWithImage:hotSpot:", image, NSPoint{})
			release(image)
		}
		return invisible_cursor
	}
	return send(id, c, "arrowCursor")
}

window_set_cursor :: proc(w: ^Window, cursor: Cursor) {
	i := impl(w)
	if i.cursor == cursor do return
	i.cursor = cursor
	autorelease_pool()
	if i.mouse_inside do send(nil, cursor_object(cursor), "set")
}

@(private = "file")
cursor_update :: proc "c" (self: id, _: SEL, event: id) {
	context = app.ctx
	w := (^Window_Impl)(object_slot(self)^)
	if w != nil do send(nil, cursor_object(w.cursor), "set")
}

@(private)
input_methods :: proc() -> []Method {
	return slice.clone([]Method{
		{"isFlipped", rawptr(returns_yes), "B@:"},
		{"isOpaque", rawptr(returns_yes), "B@:"},
		{"acceptsFirstResponder", rawptr(returns_yes), "B@:"},
		{"mouseDownCanMoveWindow", rawptr(returns_no), "B@:"},
		{"acceptsFirstMouse:", rawptr(returns_no_event), "B@:@"},

		{"keyDown:", rawptr(key_down), "v@:@"},
		{"keyUp:", rawptr(key_up), "v@:@"},
		{"flagsChanged:", rawptr(flags_changed), "v@:@"},
		{"performKeyEquivalent:", rawptr(perform_key_equivalent), "B@:@"},
		{"undo:", rawptr(edit_action), "v@:@"},
		{"redo:", rawptr(edit_action), "v@:@"},
		{"cut:", rawptr(edit_action), "v@:@"},
		{"copy:", rawptr(edit_action), "v@:@"},
		{"paste:", rawptr(edit_action), "v@:@"},
		{"selectAll:", rawptr(edit_action), "v@:@"},

		{"mouseDown:", rawptr(mouse_down), "v@:@"},
		{"rightMouseDown:", rawptr(mouse_down), "v@:@"},
		{"otherMouseDown:", rawptr(mouse_down), "v@:@"},
		{"mouseUp:", rawptr(mouse_up), "v@:@"},
		{"rightMouseUp:", rawptr(mouse_up), "v@:@"},
		{"otherMouseUp:", rawptr(mouse_up), "v@:@"},
		{"mouseMoved:", rawptr(mouse_moved), "v@:@"},
		{"mouseDragged:", rawptr(mouse_moved), "v@:@"},
		{"rightMouseDragged:", rawptr(mouse_moved), "v@:@"},
		{"otherMouseDragged:", rawptr(mouse_moved), "v@:@"},
		{"mouseEntered:", rawptr(mouse_entered), "v@:@"},
		{"mouseExited:", rawptr(mouse_exited), "v@:@"},
		{"cursorUpdate:", rawptr(cursor_update), "v@:@"},
		{"scrollWheel:", rawptr(scroll_wheel), "v@:@"},
		{"magnifyWithEvent:", rawptr(magnify), "v@:@"},

		{"insertText:replacementRange:", rawptr(insert_text), "v@:@{_NSRange=QQ}"},
		{"setMarkedText:selectedRange:replacementRange:", rawptr(set_marked_text), "v@:@{_NSRange=QQ}{_NSRange=QQ}"},
		{"unmarkText", rawptr(unmark_text), "v@:"},
		{"hasMarkedText", rawptr(has_marked_text), "B@:"},
		{"markedRange", rawptr(marked_range), "{_NSRange=QQ}@:"},
		{"selectedRange", rawptr(selected_range), "{_NSRange=QQ}@:"},
		{"attributedSubstringForProposedRange:actualRange:", rawptr(attributed_substring), "@@:{_NSRange=QQ}^{_NSRange=QQ}"},
		{"validAttributesForMarkedText", rawptr(valid_attributes), "@@:"},
		{"firstRectForCharacterRange:actualRange:", rawptr(first_rect), "{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}"},
		{"characterIndexForPoint:", rawptr(character_index), "Q@:{CGPoint=dd}"},
		{"doCommandBySelector:", rawptr(do_command), "v@::"},
	}, context.temp_allocator)
}
