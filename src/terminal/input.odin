// Ported from xterm.js/src/browser/CoreBrowserTerminal.ts and input/{MoveToCell,CompositionHelper}.ts (MIT)
// Turns gfx events into bytes for the program. Every proc returns true when the terminal used the event.
//
// Text input: a key press that types something is left to the text system (the proc returns false), which answers with a
// Text_Event. That event is then encoded together with the pressed key, as the Kitty keyboard protocol needs both.
package hc_terminal

import "core:math"
import "core:reflect"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"
import "hc:ghostty"
import "hc:gfx"

@(private)
Input :: struct {
	key_encoder:   ghostty.Key_Encoder,
	key_event:     ghostty.Key_Event,
	mouse_encoder: ghostty.Mouse_Encoder,
	mouse_event:   ghostty.Mouse_Event,
	pending:       Maybe(Pressed_Key), // waits for its Text_Event
	composing:     bool,
	focused:       bool,
	scroll_rest:   gfx.Vec2, // fractions of a row and a column
	mouse_down:    bool,     // the program got the press of the current drag
}

@(private = "file")
Pressed_Key :: struct {
	key:        ghostty.Key,
	mods:       ghostty.Mods,
	unmodified: rune, // what the key types without modifiers, 0 = nothing
	repeat:     bool,
}

@(private = "file")
key_by_code: map[string]ghostty.Key

// DOM codes are the enum names without underscores, except for letters.
@(private)
key_table_init :: proc() {
	if key_by_code != nil do return
	key_by_code = make(map[string]ghostty.Key)
	names := reflect.enum_field_names(ghostty.Key)
	values := reflect.enum_field_values(ghostty.Key)
	for name, i in names {
		code, _ := strings.remove_all(name, "_")
		if len(name) == 1 do code = strings.concatenate({"Key", name})
		key_by_code[code] = ghostty.Key(values[i])
	}
}

@(private)
input_init :: proc(s: ^Session) -> ghostty.Result {
	i := &s.input
	ghostty.key_encoder_new(nil, &i.key_encoder) or_return
	ghostty.key_event_new(nil, &i.key_event) or_return
	ghostty.mouse_encoder_new(nil, &i.mouse_encoder) or_return
	ghostty.mouse_event_new(nil, &i.mouse_event) or_return
	track := true
	return ghostty.mouse_encoder_set(i.mouse_encoder, .Track_Last_Cell, &track)
}

@(private)
input_destroy :: proc(s: ^Session) {
	i := &s.input
	if i.key_event != nil do ghostty.key_event_free(i.key_event)
	if i.key_encoder != nil do ghostty.key_encoder_free(i.key_encoder)
	if i.mouse_event != nil do ghostty.mouse_event_free(i.mouse_event)
	if i.mouse_encoder != nil do ghostty.mouse_encoder_free(i.mouse_encoder)
}

@(private)
to_mods :: proc(mods: gfx.Modifiers) -> (out: ghostty.Mods) {
	if .Shift in mods do out += {.Shift}
	if .Ctrl in mods do out += {.Ctrl}
	if .Alt in mods do out += {.Alt}
	if .Meta in mods do out += {.Super}
	if .Caps_Lock in mods do out += {.Caps_Lock}
	return
}

// Forwards an event to the matching proc. Mouse events only reach the program or the selection; links and menus are up to
// the caller, before this.
session_handle_event :: proc(s: ^Session, event: gfx.Event) -> bool {
	#partial switch e in event {
	case gfx.Key_Event:         return session_handle_key(s, e)
	case gfx.Text_Event:        return session_handle_text(s, e.text)
	case gfx.Composition_Event: return session_handle_composition(s, e)
	case gfx.Mouse_Event:       return session_handle_mouse(s, e)
	case gfx.Wheel_Event:       return session_handle_wheel(s, e)
	case gfx.Focus_Event:
		session_handle_focus(s, e.focused)
		return true
	}
	return false
}

// ---------------------------------------------------------------------------------------------------------------------
// Keyboard

// Whether the option keys that are held act as Alt for the program, rather than choose other characters.
@(private = "file")
option_is_meta :: proc(s: ^Session, e: gfx.Key_Event) -> bool {
	if .Alt not_in e.mods do return false
	switch s.settings.option_as_meta {
	case .False: return false
	case .True:  return true
	case .Left:  return .Alt in e.left_mods
	case .Right: return .Alt in e.right_mods
	}
	return false
}

// The library knows one side for each modifier. When both option keys are held, the one that acts as Alt counts.
@(private = "file")
sided_mods :: proc(s: ^Session, e: gfx.Key_Event) -> ghostty.Mods {
	mods := to_mods(e.mods)
	right := e.right_mods - e.left_mods
	if s.settings.option_as_meta == .Right && .Alt in e.right_mods do right += {.Alt}
	if .Shift in right do mods += {.Shift_Side}
	if .Ctrl in right do mods += {.Ctrl_Side}
	if .Alt in right do mods += {.Alt_Side}
	if .Meta in right do mods += {.Super_Side}
	return mods
}

@(private = "file")
single_rune :: proc(key: string) -> (r: rune, ok: bool) {
	decoded, n := utf8.decode_rune_in_string(key)
	return decoded, n > 0 && n == len(key) && decoded != utf8.RUNE_ERROR
}

session_handle_key :: proc(s: ^Session, e: gfx.Key_Event) -> bool {
	if s.closed do return false
	pressed := Pressed_Key{key = key_by_code[e.code] or_else .Unidentified, mods = sided_mods(s, e), repeat = e.repeat}
	if r, ok := single_rune(e.key_unmodified); ok do pressed.unmodified = r
	action := ghostty.Key_Action.Repeat if e.repeat else .Press
	kitty := get(s.vt, .Kitty_Keyboard_Flags, ghostty.Kitty_Key_Flags)

	// Command shortcuts belong to the application, unless the program asked for all keys.
	if .Meta in e.mods && kitty == {} do return false
	if !e.down {
		s.input.pending = nil
		if .Report_Events not_in kitty do return false
		return encode_key(s, pressed, .Release, "", {})
	}
	if s.input.composing || e.key == "Process" do return false
	if option_is_meta(s, e) && e.key_unmodified != "" {
		// The layout reports "ß" for option-s, and a dead key for option-e; the program expects "s" and "e" with alt.
		s.input.pending = nil
		if .Shift in e.mods && e.key_shifted != "" do return encode_key(s, pressed, action, e.key_shifted, {.Shift})
		return encode_key(s, pressed, action, e.key_unmodified, {})
	}
	if e.key == "Dead" do return false
	_, is_printable := single_rune(e.key)
	if is_printable && .Ctrl not_in e.mods && .Meta not_in e.mods {
		s.input.pending = pressed
		return false
	}
	s.input.pending = nil
	return encode_key(s, pressed, action, e.key if is_printable else "", {})
}

// Committed text: typed, from an input method, or from the emoji picker.
session_handle_text :: proc(s: ^Session, text: string16) -> bool {
	if s.closed || len(text) == 0 do return false
	bytes := base.utf16_to_string(text, context.temp_allocator)
	pending, has_key := s.input.pending.?
	s.input.pending = nil
	if has_key && !s.input.composing do return encode_key(s, pending, .Repeat if pending.repeat else .Press, bytes, {.Shift, .Alt}) // which chose the character
	session_send_input(s, bytes)
	return true
}

session_handle_composition :: proc(s: ^Session, e: gfx.Composition_Event) -> bool {
	// The preview is drawn by the caller at the cursor. The result arrives as a Text_Event.
	s.input.composing = e.phase != .End
	s.input.pending = nil
	return true
}

// Sends a key that has no gfx event, e.g. for a menu. `unmodified` is the character of a key that types one.
session_send_key :: proc(s: ^Session, key: ghostty.Key, mods: gfx.Modifiers = {}, unmodified: rune = 0) -> bool {
	return encode_key(s, {key = key, mods = to_mods(mods), unmodified = unmodified}, .Press, "", {})
}

@(private = "file")
encode_key :: proc(s: ^Session, pressed: Pressed_Key, action: ghostty.Key_Action, text: string, consumed: ghostty.Mods) -> bool {
	i := &s.input
	ghostty.key_encoder_set_from_terminal(i.key_encoder, s.vt)
	option := s.settings.option_as_meta
	ghostty.key_encoder_set(i.key_encoder, .Macos_Option_As_Alt, &option)

	event := i.key_event
	ghostty.key_event_set_action(event, action)
	ghostty.key_event_set_key(event, pressed.key)
	ghostty.key_event_set_mods(event, pressed.mods)
	ghostty.key_event_set_consumed_mods(event, pressed.mods & consumed)
	ghostty.key_event_set_composing(event, false)
	visible := text
	for r in text do if r < 0x20 || r == 0x7f || r >= 0xf700 && r <= 0xf8ff do visible = "" // control keys, AppKit's function keys
	ghostty.key_event_set_utf8(event, ghostty.to_string(visible)) // borrowed until the encode below
	ghostty.key_event_set_unshifted_codepoint(event, u32(pressed.unmodified))

	buffer: [256]u8
	output := buffer[:]
	written: uint
	result := ghostty.key_encoder_encode(i.key_encoder, event, &buffer[0], len(buffer), &written)
	if result == .Out_Of_Space {
		output = make([]u8, int(written), context.temp_allocator)
		result = ghostty.key_encoder_encode(i.key_encoder, event, raw_data(output), written, &written)
	}
	ghostty.key_event_set_utf8(event, {})
	if result != .Success || written == 0 do return false
	if action == .Release do write_raw(s, output[:written])
	else {
		selection_clear(s)
		session_send_input(s, string(output[:written]))
	}
	return true
}

// Programs that asked for it (mode 1004) learn about the focus.
session_handle_focus :: proc(s: ^Session, focused: bool) {
	if s.input.focused == focused do return
	s.input.focused = focused
	s.input.pending = nil
	if !focused do s.input.composing = false
	if mode_is_set(s, ghostty.MODE_FOCUS_EVENT) {
		buffer: [16]u8
		written: uint
		if ghostty.focus_encode(.Gained if focused else .Lost, &buffer[0], len(buffer), &written) == .Success do write_raw(s, buffer[:written])
	}
	request_frame(s)
	dispatch_events(s)
}

session_is_focused :: proc(s: ^Session) -> bool {return s.input.focused}

// ---------------------------------------------------------------------------------------------------------------------
// Paste

Paste_Result :: enum u8 {
	Pasted,
	Nothing,
	Needs_Confirmation, // the text could run commands; ask, then paste again with allow_unsafe
	Failed,
}

// Pastes text from the clipboard, bracketed if the program supports it.
session_paste :: proc(s: ^Session, text: string, allow_unsafe := false, location := ghostty.Clipboard_Location.Standard) -> Paste_Result {
	source := text
	mimes := [1]ghostty.String{ghostty.to_string("text/plain")}
	paste := ghostty.sized(ghostty.Paste)
	paste.location = location
	paste.source = .Clipboard
	paste.mimes, paste.mimes_len = &mimes[0], len(mimes)
	paste.reader = {
		read = proc "c" (userdata: rawptr, mime: ghostty.String, writer: ghostty.Writer) -> bool {
			data := (cast(^string)userdata)^
			return writer.write(writer.userdata, raw_data(data), len(data))
		},
		userdata = &source,
	}
	paste.allow_unsafe = allow_unsafe
	pasted: bool
	#partial switch ghostty.terminal_paste(s.vt, &paste, &pasted) {
	case .Success:
		if !pasted do return .Nothing
		selection_clear(s)
		prompt_input_handle_user_input(s, text)
		if s.settings.scroll_on_input do scroll_to_bottom(s)
		dispatch_events(s)
		return .Pasted
	case .Rejected:
		return .Needs_Confirmation
	}
	return .Failed
}

// Text to paste for dropped files: the paths, quoted for the shell and separated by spaces. The caller owns the string.
quote_paths :: proc(s: ^Session, paths: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for path, i in paths {
		if i > 0 do strings.write_byte(&b, ' ')
		plain := path != ""
		for r in path do if !unicode.is_letter(r) && !unicode.is_digit(r) && !strings.contains_rune("/._-+:@%,", r) do plain = false
		if plain {
			strings.write_string(&b, path)
			continue
		}
		strings.write_byte(&b, '\'')
		for r in path {
			if r == '\'' {
				switch s.shell_type {
				case .Fish:                             strings.write_string(&b, `\'`)
				case .Pwsh:                             strings.write_string(&b, `''`)
				case .Unknown, .Bash, .Zsh, .Other:     strings.write_string(&b, `'\''`)
				}
			} else if r == '\\' && s.shell_type == .Fish {
				strings.write_string(&b, `\\`)
			} else {
				strings.write_rune(&b, r)
			}
		}
		strings.write_byte(&b, '\'')
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------------------------------------------
// Mouse

// Position in device pixels relative to the grid.
@(private)
to_grid_pixels :: proc(s: ^Session, pos: gfx.Vec2) -> gfx.Vec2 {
	return (pos - s.metrics.origin) * s.metrics.scale
}

// Cell under a window position, clamped to the grid; `inside` tells whether it had to be.
session_cell_at :: proc(s: ^Session, pos: gfx.Vec2) -> (x, y: int, inside: bool) {
	if s.metrics.cell_width <= 0 || s.metrics.cell_height <= 0 do return
	p := to_grid_pixels(s, pos)
	x = int(math.floor(p.x / f32(s.metrics.cell_width)))
	y = int(math.floor(p.y / f32(s.metrics.cell_height)))
	inside = x >= 0 && y >= 0 && x < s.cols && y < s.rows
	return clamp(x, 0, s.cols - 1), clamp(y, 0, s.rows - 1), inside
}

// Screen position (row in the scrollback) of a window position.
session_position_at :: proc(s: ^Session, pos: gfx.Vec2) -> (p: Position, inside: bool) {
	x, y, is_inside := session_cell_at(s, pos)
	return {x, y + grid_viewport_row(s)}, is_inside
}

// The program receives mouse events. Shift gives the mouse back to the selection, unless the program captures shift too.
session_mouse_is_captured :: proc(s: ^Session, mods: gfx.Modifiers) -> bool {
	if !get(s.vt, .Mouse_Tracking, bool) do return false
	if .Shift in mods do return get(s.vt, .Mouse_Shift_Capture, bool)
	return true
}

session_handle_mouse :: proc(s: ^Session, e: gfx.Mouse_Event) -> bool {
	if s.closed do return false
	switch e.kind {
	case .Enter, .Leave:
		return false
	case .Down:
		if session_mouse_is_captured(s, e.mods) {
			s.input.mouse_down = true
			selection_clear(s)
			return encode_mouse(s, .Press, to_button(e.button), e.pos, e.mods, true)
		}
		s.input.mouse_down = false
		if e.button != .Left do return false
		return selection_handle_press(s, e)
	case .Move:
		if s.input.mouse_down || e.buttons == {} && session_mouse_is_captured(s, e.mods) {
			button := ghostty.Mouse_Button.Unknown
			for b in gfx.Mouse_Button do if b in e.buttons {
				button = to_button(b)
				break
			}
			return encode_mouse(s, .Motion, button, e.pos, e.mods, e.buttons != {})
		}
		if .Left not_in e.buttons do return false
		return selection_handle_drag(s, e)
	case .Up:
		if s.input.mouse_down {
			if e.buttons == {} do s.input.mouse_down = false
			return encode_mouse(s, .Release, to_button(e.button), e.pos, e.mods, e.buttons != {})
		}
		if e.button != .Left do return false
		return selection_handle_release(s, e)
	}
	return false
}

@(private = "file")
to_button :: proc(button: gfx.Mouse_Button) -> ghostty.Mouse_Button {
	switch button {
	case .Left:    return .Left
	case .Middle:  return .Middle
	case .Right:   return .Right
	case .Back:    return .Eight
	case .Forward: return .Nine
	}
	return .Unknown
}

@(private = "file")
encode_mouse :: proc(s: ^Session, action: ghostty.Mouse_Action, button: ghostty.Mouse_Button, pos: gfx.Vec2, mods: gfx.Modifiers, any_pressed: bool) -> bool {
	i := &s.input
	if s.metrics.cell_width <= 0 || s.metrics.cell_height <= 0 do return false
	ghostty.mouse_encoder_set_from_terminal(i.mouse_encoder, s.vt)
	size := ghostty.sized(ghostty.Mouse_Encoder_Size)
	size.screen_width = u32(s.cols * s.metrics.cell_width)
	size.screen_height = u32(s.rows * s.metrics.cell_height)
	size.cell_width, size.cell_height = u32(s.metrics.cell_width), u32(s.metrics.cell_height)
	ghostty.mouse_encoder_set(i.mouse_encoder, .Size, &size)
	pressed := any_pressed
	ghostty.mouse_encoder_set(i.mouse_encoder, .Any_Button_Pressed, &pressed)

	event := i.mouse_event
	ghostty.mouse_event_set_action(event, action)
	if button == .Unknown do ghostty.mouse_event_clear_button(event)
	else do ghostty.mouse_event_set_button(event, button)
	ghostty.mouse_event_set_mods(event, to_mods(mods))
	p := to_grid_pixels(s, pos)
	ghostty.mouse_event_set_position(event, {p.x, p.y})
	buffer: [64]u8
	written: uint
	if ghostty.mouse_encoder_encode(i.mouse_encoder, event, &buffer[0], len(buffer), &written) != .Success do return false
	write_raw(s, buffer[:written])
	return true
}

// Scrolls the program (mouse reports, or arrow keys on the alternate screen) or the scrollback.
session_handle_wheel :: proc(s: ^Session, e: gfx.Wheel_Event) -> bool {
	if s.closed || s.metrics.cell_height <= 0 || s.metrics.cell_width <= 0 do return false
	rest := &s.input.scroll_rest
	sensitivity := s.settings.scroll_sensitivity
	if .Alt in e.mods do sensitivity *= s.settings.fast_scroll_sensitivity
	// Deltas are points, for wheels with notches too.
	unit := gfx.Vec2{s.metrics.scale / f32(s.metrics.cell_width), s.metrics.scale / f32(s.metrics.cell_height)}
	rest^ += e.delta * unit * sensitivity
	columns, rows := int(rest.x), int(rest.y)
	rest^ -= {f32(columns), f32(rows)}

	if session_mouse_is_captured(s, e.mods) {
		rest.x = 0
		for _ in 0 ..< min(abs(rows), 64) do encode_mouse(s, .Press, .Four if rows < 0 else .Five, e.pos, e.mods, false)
		for _ in 0 ..< min(abs(columns), 64) do encode_mouse(s, .Press, .Six if columns < 0 else .Seven, e.pos, e.mods, false)
		return true
	}
	rest.x = 0
	if rows == 0 do return e.delta.y != 0
	if grid_is_alternate(s) {
		if !mode_is_set(s, ghostty.MODE_MOUSE_ALTERNATE_SCROLL) do return false
		send_arrows(s, .Arrow_Up if rows < 0 else .Arrow_Down, min(abs(rows), 256))
		return true
	}
	before := session_scroll_position(s).offset
	behavior := ghostty.Terminal_Scroll_Viewport{tag = .Delta}
	behavior.value.delta = rows
	scroll(s, behavior)
	moved := session_scroll_position(s).offset != before
	dispatch_events(s)
	return moved
}

@(private)
send_arrows :: proc(s: ^Session, key: ghostty.Key, count: int) {
	if count <= 0 do return
	application := mode_is_set(s, ghostty.MODE_CURSOR_KEYS)
	sequence := [3]u8{0x1b, 'O' if application else '[', 'A'}
	#partial switch key {
	case .Arrow_Down:  sequence[2] = 'B'
	case .Arrow_Right: sequence[2] = 'C'
	case .Arrow_Left:  sequence[2] = 'D'
	}
	bytes := make([]u8, 3 * count, context.temp_allocator)
	for i in 0 ..< count do copy(bytes[i * 3:], sequence[:])
	write_raw(s, bytes)
}

// Moves the cursor to a clicked cell by sending arrow keys.
@(private)
move_cursor_to :: proc(s: ^Session, target: Position) {
	cursor := grid_cursor(s)
	cols := s.cols
	if !grid_is_alternate(s) {
		// Only horizontally: up and down would walk through the history of the shell.
		delta := (target.y - cursor.y) * cols + target.x - cursor.x
		send_arrows(s, .Arrow_Left if delta < 0 else .Arrow_Right, abs(delta))
		return
	}
	// Editors move by logical lines: go to the start column, then across lines, then along the target line.
	start_first, _ := grid_logical_line(s, cursor.y, s.rows)
	target_first, _ := grid_logical_line(s, target.y, s.rows)
	x, y := cursor.x, cursor.y
	if start_first != target_first {
		send_arrows(s, .Arrow_Left, (y - start_first) * cols)
		lines := 0
		for row in min(start_first, target_first) + 1 ..= max(start_first, target_first) do if !grid_row_is_wrapped(s, row) do lines += 1
		send_arrows(s, .Arrow_Up if target_first < start_first else .Arrow_Down, lines)
		y = target_first
	}
	delta := (target.y - y) * cols + target.x - x
	send_arrows(s, .Arrow_Left if delta < 0 else .Arrow_Right, abs(delta))
}

// Pointer to show over the grid: the shape the program asked for with OSC 22, else text or default.
session_mouse_cursor :: proc(s: ^Session, mods: gfx.Modifiers) -> gfx.Cursor {
	if .Alt in mods && .Shift in mods do return .Crosshair
	switch get(s.vt, .Mouse_Shape, ghostty.Mouse_Shape) {
	case .Text:                                     return .Default if session_mouse_is_captured(s, mods) else .Text
	case .Default, .Context_Menu, .Help:            return .Default
	case .Pointer:                                  return .Pointer
	case .Progress, .Wait:                          return .Wait
	case .Cell, .Crosshair, .Zoom_In, .Zoom_Out:    return .Crosshair
	case .Vertical_Text:                            return .Vertical_Text
	case .Alias:                                    return .Alias
	case .Copy:                                     return .Copy
	case .Move, .All_Scroll:                        return .Move
	case .No_Drop, .Not_Allowed:                    return .Not_Allowed
	case .Grab:                                     return .Grab
	case .Grabbing:                                 return .Grabbing
	case .Col_Resize, .E_Resize, .W_Resize, .Ew_Resize: return .Col_Resize
	case .Row_Resize, .N_Resize, .S_Resize, .Ns_Resize: return .Row_Resize
	case .Ne_Resize, .Sw_Resize, .Nesw_Resize:      return .Nesw_Resize
	case .Nw_Resize, .Se_Resize, .Nwse_Resize:      return .Nwse_Resize
	}
	return .Text
}
