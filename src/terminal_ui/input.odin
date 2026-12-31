// Ported from vscode/src/vs/workbench/contrib/terminal/browser/{terminalInstance,terminalActions}.ts and xterm.js/src/browser/{CoreBrowserTerminal,input/CompositionHelper}.ts (MIT)
// Also vscode/src/vs/workbench/contrib/terminalContrib/clipboard/browser/terminalClipboard.ts (MIT).
// Keyboard, input methods, mouse, clipboard and dropped files.
package terminal_ui

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"

// Things to do that have a default key, or that an application can offer in its menus.
Action :: enum u8 {
	Copy,
	Copy_As_Html,
	Copy_Last_Command,
	Copy_Last_Command_Output,
	Copy_Last_Command_And_Output,
	Paste,
	Select_All,
	Clear_Selection,
	Clear,
	Scroll_Up_Line,
	Scroll_Down_Line,
	Scroll_Up_Page,
	Scroll_Down_Page,
	Scroll_To_Top,
	Scroll_To_Bottom,
	Scroll_To_Previous_Command,
	Scroll_To_Next_Command,
	Select_To_Previous_Command,
	Select_To_Next_Command,
	Find,
	Hide_Find,
	Find_Next,
	Find_Previous,
	Toggle_Find_Regex,
	Toggle_Find_Whole_Word,
	Toggle_Find_Case_Sensitive,
}

@(private)
Input_State :: struct {
	left_mods, right_mods: gfx.Modifiers, // held sides, as far as the key events told
	composition:     [dynamic]u16,
	composition_caret: int, // UTF-16 offset
	clause_start:    int, // of the part that is being converted, else 0
	composing:       bool,
	selecting:       bool, // the left button is down and selects
	right_captured:  bool, // the program got the right button
	drags:           int,  // elements of the view under a drag
}

@(private)
Pending_Paste :: struct {
	view:    ^Terminal_View, // nil once the view is gone
	session: ^terminal.Session,
	text:    string,
	allocator: runtime.Allocator,
}

@(private)
input_init :: proc(v: ^Terminal_View) {
	v.input.composition.allocator = v.allocator
	Handler :: proc(data: rawptr, e: ^dom.Event)
	on :: proc(v: ^Terminal_View, node: ^dom.Node, type: dom.Event_Type, call: Handler) {
		base.store_add(&v.store, dom.add_listener(node, type, v, call))
	}
	on(v, v.screen, .Key_Down, on_key_down)
	on(v, v.screen, .Key_Up, on_key_up)
	on(v, v.screen, .Before_Input, on_before_input)
	on(v, v.screen, .Composition_Start, on_composition)
	on(v, v.screen, .Composition_Update, on_composition)
	on(v, v.screen, .Composition_End, on_composition)
	on(v, v.screen, .Focus, on_focus)
	on(v, v.screen, .Blur, on_blur)
	on(v, v.doc.window, .Focus, on_window_focus)
	on(v, v.doc.window, .Blur, on_blur)
	on(v, v.screen, .Mouse_Down, on_mouse_down)
	on(v, v.screen, .Mouse_Move, on_mouse_move)
	on(v, v.screen, .Mouse_Up, on_mouse_up)
	on(v, v.screen, .Mouse_Leave, on_mouse_leave)
	on(v, v.screen, .Contextmenu, on_context_menu)
	on(v, v.root, .Wheel, on_wheel)
	on(v, v.screen, .Copy, on_copy)
	on(v, v.screen, .Cut, on_copy)
	on(v, v.screen, .Paste, on_paste)
	on(v, v.root, .Drag_Enter, on_drag_enter)
	on(v, v.root, .Drag_Over, on_drag_over)
	on(v, v.root, .Drag_Leave, on_drag_leave)
	on(v, v.root, .Drop, on_drop)
}

@(private)
input_destroy :: proc(v: ^Terminal_View) {delete(v.input.composition)}

// ---- Actions

// False when there was nothing to do.
view_run_action :: proc(v: ^Terminal_View, action: Action) -> bool {
	s := v.session
	if s == nil do return false
	context.allocator = v.allocator
	switch action {
	case .Copy:                         return copy_selection(v, .Plain)
	case .Copy_As_Html:                 return copy_selection(v, .Html)
	case .Copy_Last_Command:            return copy_last_command(v, true, false)
	case .Copy_Last_Command_Output:     return copy_last_command(v, false, true)
	case .Copy_Last_Command_And_Output: return copy_last_command(v, true, true)
	case .Paste:
		if v.doc.host.clipboard_read == nil do return false
		bytes := v.doc.host.clipboard_read(v.doc.host.data, "text/plain", context.temp_allocator)
		if len(bytes) == 0 do return false
		view_paste(v, string(bytes))
	case .Select_All:                   return terminal.session_select_all(s)
	case .Clear_Selection:
		if !terminal.session_has_selection(s) do return false
		terminal.session_clear_selection(s)
	case .Clear:
		navigation_clear(v)
		terminal.session_clear(s)
	case .Scroll_Up_Line:               terminal.session_scroll_lines(s, -1)
	case .Scroll_Down_Line:             terminal.session_scroll_lines(s, 1)
	case .Scroll_Up_Page:               terminal.session_scroll_pages(s, -1)
	case .Scroll_Down_Page:             terminal.session_scroll_pages(s, 1)
	case .Scroll_To_Top:                terminal.session_scroll_to_top(s)
	case .Scroll_To_Bottom:             terminal.session_scroll_to_bottom(s)
	case .Scroll_To_Previous_Command:   return navigate(v, -1, false)
	case .Scroll_To_Next_Command:       return navigate(v, 1, false)
	case .Select_To_Previous_Command:   return navigate(v, -1, true)
	case .Select_To_Next_Command:       return navigate(v, 1, true)
	case .Find:                         view_show_find(v)
	case .Hide_Find:
		if !v.find.visible do return false
		view_hide_find(v)
	case .Find_Next:                    return find_step(v, .Down)
	case .Find_Previous:                return find_step(v, .Up)
	case .Toggle_Find_Regex:            find_toggle(v, .Regex)
	case .Toggle_Find_Whole_Word:       find_toggle(v, .Whole_Word)
	case .Toggle_Find_Case_Sensitive:   find_toggle(v, .Case_Sensitive)
	}
	return true
}

// The action that a key has by default, in the terminal or in its find widget.
default_action_for_key :: proc(v: ^Terminal_View, code: string, mods: gfx.Modifiers) -> (action: Action, ok: bool) {
	if v.session == nil do return
	held := mods - {.Caps_Lock}
	normal := !terminal.grid_is_alternate(v.session)
	switch held {
	case {}:
		switch code {
		case "Escape":
			if v.find.visible do return .Hide_Find, true
			return .Clear_Selection, terminal.session_has_selection(v.session)
		case "PageUp":   return .Scroll_Up_Page, normal
		case "PageDown": return .Scroll_Down_Page, normal
		case "F3":       return .Find_Next, v.find.visible
		}
	case {.Shift}:
		if code == "F3" do return .Find_Previous, v.find.visible
	case {.Meta}:
		switch code {
		case "KeyF":      return .Find, true
		case "KeyG":      return .Find_Next, true
		case "KeyK":      return .Clear, true
		case "KeyA":      return .Select_All, true
		case "Home":      return .Scroll_To_Top, normal
		case "End":       return .Scroll_To_Bottom, normal
		case "ArrowUp":   return .Scroll_To_Previous_Command, !v.settings.screen_reader
		case "ArrowDown": return .Scroll_To_Next_Command, !v.settings.screen_reader
		}
	case {.Meta, .Shift}:
		switch code {
		case "KeyG":      return .Find_Previous, true
		case "ArrowUp":   return .Select_To_Previous_Command, true
		case "ArrowDown": return .Select_To_Next_Command, true
		}
	case {.Meta, .Alt}:
		switch code {
		case "PageUp":   return .Scroll_Up_Line, normal
		case "PageDown": return .Scroll_Down_Line, normal
		case "KeyR":     return .Toggle_Find_Regex, v.find.visible
		case "KeyW":     return .Toggle_Find_Whole_Word, v.find.visible
		case "KeyC":     return .Toggle_Find_Case_Sensitive, v.find.visible
		}
	}
	return
}

// ---- Keyboard

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	if v.session == nil do return
	context.allocator = v.allocator
	track_sides(v, e, true)
	link_modifiers_changed(v, e.mods)
	if e.is_composing do return
	if !v.settings.no_key_bindings {
		if action, ok := default_action_for_key(v, e.code, e.mods); ok {
			view_run_action(v, action)
			dom.prevent_default(e)
			dom.stop_propagation(e)
			return
		}
	}
	// Clipboard keys go on to on_copy and on_paste, also when the program asked for all keys.
	if !v.settings.no_key_bindings && e.mods - {.Caps_Lock} == {.Meta} {
		if e.code == "KeyV" || (e.code == "KeyC" || e.code == "KeyX") && terminal.session_has_selection(v.session) do return
	}
	if terminal.session_handle_key(v.session, key_event(v, e, true)) {
		dom.prevent_default(e)
		dom.stop_propagation(e)
		typed(v)
	}
}

@(private = "file")
on_key_up :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	if v.session == nil do return
	context.allocator = v.allocator
	event := key_event(v, e, false)
	track_sides(v, e, false)
	link_modifiers_changed(v, e.mods)
	if terminal.session_handle_key(v.session, event) do dom.prevent_default(e)
}

// dom.Event does not tell the sides of modifiers, so they come from the events of the modifier keys.
@(private = "file")
track_sides :: proc(v: ^Terminal_View, e: ^dom.Event, down: bool) {
	i := &v.input
	side: ^gfx.Modifiers
	mod: gfx.Modifiers
	switch e.code {
	case "ShiftLeft":    side, mod = &i.left_mods, {.Shift}
	case "ShiftRight":   side, mod = &i.right_mods, {.Shift}
	case "ControlLeft":  side, mod = &i.left_mods, {.Ctrl}
	case "ControlRight": side, mod = &i.right_mods, {.Ctrl}
	case "AltLeft":      side, mod = &i.left_mods, {.Alt}
	case "AltRight":     side, mod = &i.right_mods, {.Alt}
	case "MetaLeft":     side, mod = &i.left_mods, {.Meta}
	case "MetaRight":    side, mod = &i.right_mods, {.Meta}
	}
	if side != nil {
		if down do side^ += mod
		else do side^ -= mod
	}
	i.left_mods &= e.mods
	i.right_mods &= e.mods
}

@(private = "file")
key_event :: proc(v: ^Terminal_View, e: ^dom.Event, down: bool) -> gfx.Key_Event {
	right := v.input.right_mods & e.mods
	return {
		down           = down,
		repeat         = e.repeat,
		code           = e.code,
		key            = e.key,
		mods           = e.mods,
		key_unmodified = e.key_unmodified,
		key_shifted    = e.key_shifted,
		left_mods      = (v.input.left_mods & e.mods) | (e.mods - right - {.Caps_Lock}), // an unknown side counts as left
		right_mods     = right,
	}
}

@(private = "file")
typed :: proc(v: ^Terminal_View) {
	navigation_clear(v)
	links_hide_tooltip(v)
	speech_typed(v)
	blink_restart(v)
}

@(private = "file")
on_before_input :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	dom.prevent_default(e)
	if v.session == nil || len(e.data) == 0 do return
	context.allocator = v.allocator
	if terminal.session_handle_text(v.session, e.data) do typed(v)
}

@(private = "file")
on_composition :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	if v.session == nil do return
	context.allocator = v.allocator
	i := &v.input
	event := gfx.Composition_Event{phase = .Update, text = e.data, selection_start = e.selection_start, selection_length = e.selection_length}
	if e.type == .Composition_Start do event.phase = .Start
	if e.type == .Composition_End do event.phase = .End
	i.composing = event.phase != .End
	clear(&i.composition)
	if i.composing {
		append(&i.composition, ..base.text_units(e.data))
		i.composition_caret = clamp(e.selection_start + e.selection_length, 0, len(i.composition))
		i.clause_start = clamp(e.selection_start, 0, i.composition_caret) if e.selection_length > 0 else 0
		if v.session.settings.scroll_on_input do terminal.session_scroll_to_bottom(v.session)
	}
	terminal.session_handle_composition(v.session, event)
	input_update_caret(v)
	dom.canvas_commit(v.canvas)
}

@(private = "file")
composition_text :: proc(v: ^Terminal_View, end: int) -> string {
	return base.utf16_to_string(string16(v.input.composition[:end]), context.temp_allocator)
}

// Where the composed text starts, in points from the grid. It moves to the left when it does not fit into the line.
@(private = "file")
composition_place :: proc(v: ^Terminal_View, cell: gfx.Vec2) -> (at: gfx.Vec2, width: f32, shaped: Shaped) {
	r := &v.renderer
	shaped = fonts_shape(&v.fonts, 0, composition_text(v, len(v.input.composition)))
	width = shaped.width
	line := cell.x * f32(r.cols)
	at = {max(0, min(f32(r.cursor.x) * cell.x, line - width)), f32(r.cursor.y) * cell.y}
	at.x = snap(at.x, v.fonts.scale)
	return
}

// Draws the text that an input method composes in place of the cursor.
@(private)
paint_composition :: proc(v: ^Terminal_View, out: ^[dynamic]gfx.Command, cell: gfx.Vec2) -> bool {
	i := &v.input
	if !i.composing || len(i.composition) == 0 || v.renderer.cursor.y >= len(v.renderer.rows) do return false
	caret := offset_in_composition(v, v.input.composition_caret)
	at, width, shaped := composition_place(v, cell)
	scale := v.fonts.scale
	foreground := terminal.to_gfx_color(v.renderer.foreground)
	line := f32(v.fonts.line_width) / scale
	baseline := f32(v.fonts.baseline) / scale
	append(out, gfx.Cmd_Rect{rect = {at.x, at.y, width, cell.y}, fill = terminal.to_gfx_color(v.renderer.background)})
	append(out, gfx.Cmd_Glyphs{origin = {at.x, at.y + baseline}, glyphs = shaped.glyphs, color = foreground})
	append(out, gfx.Cmd_Rect{rect = {at.x, at.y + min(baseline + line, cell.y - line), width, line}, fill = foreground})
	append(out, gfx.Cmd_Rect{rect = {at.x + caret, at.y, max(1 / scale, v.settings.cursor_width), cell.y}, fill = terminal.to_gfx_color(v.renderer.cursor.color)})
	return true
}

@(private = "file")
offset_in_composition :: proc(v: ^Terminal_View, at: int) -> f32 {
	if at == 0 do return 0
	return fonts_shape(&v.fonts, 0, composition_text(v, at)).width
}

// Tells the input method where its window belongs.
@(private)
input_update_caret :: proc(v: ^Terminal_View) {
	r := &v.renderer
	cell := gfx.Vec2{f32(v.fonts.cell.x), f32(v.fonts.cell.y)} / v.fonts.scale
	at := gfx.Vec2{f32(r.cursor.x) * cell.x, f32(r.cursor.y) * cell.y}
	if v.input.composing && len(v.input.composition) > 0 {
		clause := offset_in_composition(v, v.input.clause_start)
		at, _, _ = composition_place(v, cell)
		at.x += clause
	}
	dom.set_ime_caret(v.screen, {GUTTER_WIDTH + f64(at.x), r.top + f64(at.y), 1, f64(cell.y)})
}

// ---- Focus

@(private = "file")
set_focused :: proc(v: ^Terminal_View, focused: bool) {
	if v.focused == focused do return
	context.allocator = v.allocator
	v.focused = focused
	v.input.left_mods, v.input.right_mods = {}, {}
	if !focused {
		v.input.composing = false
		clear(&v.input.composition)
		link_modifiers_changed(v, {})
	}
	dom.toggle_class(v.root, "focused", focused)
	v.renderer.rebuild = true // the selection has another colour
	if v.session != nil do terminal.session_handle_focus(v.session, focused)
	blink_restart(v)
	schedule_frame(v)
	send_event(v, Focus_Changed{focused})
}

@(private = "file")
on_focus :: proc(data: rawptr, _: ^dom.Event) {
	v := cast(^Terminal_View)data
	set_focused(v, v.doc.window_focused)
}

@(private = "file")
on_window_focus :: proc(data: rawptr, _: ^dom.Event) {
	v := cast(^Terminal_View)data
	if dom.active_element(v.doc) == v.screen do set_focused(v, true)
}

@(private = "file")
on_blur :: proc(data: rawptr, _: ^dom.Event) {set_focused(cast(^Terminal_View)data, false)}

// ---- Mouse

@(private)
mouse_position :: proc(e: ^dom.Event) -> gfx.Vec2 {return {f32(e.client_x), f32(e.client_y)}}

@(private = "file")
mouse_event :: proc(e: ^dom.Event, kind: gfx.Mouse_Kind) -> (m: gfx.Mouse_Event) {
	BUTTONS := [?]gfx.Mouse_Button{.Left, .Middle, .Right, .Back, .Forward} // by e.button
	MASK := [?]gfx.Mouse_Button{.Left, .Right, .Middle, .Back, .Forward} // by bit of e.buttons
	m = {kind = kind, pos = mouse_position(e), mods = e.mods, clicks = max(e.detail, 1)}
	if e.button >= 0 && e.button < len(BUTTONS) do m.button = BUTTONS[e.button]
	for button, bit in MASK do if e.buttons & (1 << uint(bit)) != 0 do m.buttons += {button}
	return
}

@(private = "file")
on_mouse_down :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	dom.prevent_default(e)
	view_focus(v)
	s := v.session
	if s == nil do return
	context.allocator = v.allocator
	sync_origin(v)
	links_hide_tooltip(v)
	dom.set_pointer_capture(v.screen)
	if e.button == 0 && link_press(v, e) do return

	captured := terminal.session_mouse_is_captured(s, e.mods)
	if e.button == 2 || e.ctrl_key do v.input.right_captured = captured
	if e.button == 0 do v.input.selecting = !captured
	terminal.session_handle_mouse(s, mouse_event(e, .Down))
	if v.session != s do return
	if e.button == 1 && !captured && v.settings.middle_click_pastes do view_run_action(v, .Paste)
}

@(private = "file")
on_mouse_move :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	if v.session == nil do return
	context.allocator = v.allocator
	sync_origin(v)
	if !v.links.pressed do terminal.session_handle_mouse(v.session, mouse_event(e, .Move))
	if v.session == nil do return
	if e.buttons == 0 do link_move(v, e)
	update_pointer(v, e.mods)
}

@(private = "file")
on_mouse_up :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	s := v.session
	if s == nil do return
	context.allocator = v.allocator
	sync_origin(v)
	if e.button == 0 && link_release(v, e) do return
	terminal.session_handle_mouse(s, mouse_event(e, .Up))
	if v.session != s || e.button != 0 do return
	was_selecting := v.input.selecting
	v.input.selecting = false
	if was_selecting do selection_changed(v)
}

@(private = "file")
on_mouse_leave :: proc(data: rawptr, _: ^dom.Event) {link_leave(cast(^Terminal_View)data, true)}

@(private)
update_pointer :: proc(v: ^Terminal_View, mods: gfx.Modifiers) {
	if v.session == nil do return
	cursor := terminal.session_mouse_cursor(v.session, mods)
	if v.links.active && v.links.modifier_down do cursor = .Pointer
	name := "text"
	switch cursor {
	case .Default:       name = "default"
	case .Pointer:       name = "pointer"
	case .Text:          name = "text"
	case .Vertical_Text: name = "vertical-text"
	case .Crosshair:     name = "crosshair"
	case .Move:          name = "move"
	case .Grab:          name = "grab"
	case .Grabbing:      name = "grabbing"
	case .Not_Allowed:   name = "not-allowed"
	case .Col_Resize:    name = "col-resize"
	case .Row_Resize:    name = "row-resize"
	case .Nwse_Resize:   name = "nwse-resize"
	case .Nesw_Resize:   name = "nesw-resize"
	case .Copy:          name = "copy"
	case .Alias:         name = "alias"
	case .Wait:          name = "wait"
	case .None:          name = "none"
	}
	dom.style_set(v.screen, .Cursor, name)
}

@(private = "file")
on_context_menu :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	dom.prevent_default(e)
	dom.stop_propagation(e)
	s := v.session
	if s == nil || v.input.right_captured do return
	context.allocator = v.allocator
	sync_origin(v)
	menu := Open_Menu{x = e.client_x, y = e.client_y}
	switch v.settings.right_click {
	case .Default:
		send_event(v, menu)
	case .Copy_Paste:
		if view_run_action(v, .Copy) do terminal.session_clear_selection(s)
		else do view_run_action(v, .Paste)
	case .Paste:
		view_run_action(v, .Paste)
	case .Select_Word:
		if p, inside := terminal.session_position_at(s, mouse_position(e)); inside {
			r, _, has := terminal.session_selection_range(s)
			if !has || !terminal.range_contains(r, p) do terminal.session_select_word_at(s, p)
		}
		send_event(v, menu)
	case .Nothing:
	}
}

@(private)
on_wheel :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	if v.session == nil do return
	context.allocator = v.allocator
	sync_origin(v)
	event := gfx.Wheel_Event{pos = mouse_position(e), delta = {f32(e.delta_x), f32(e.delta_y)}, precise = e.precise, momentum = e.momentum, mods = e.mods}
	if terminal.session_handle_wheel(v.session, event) {
		dom.prevent_default(e)
		dom.stop_propagation(e)
	}
}

// ---- Clipboard

@(private)
write_clipboard :: proc(v: ^Terminal_View, text: string, html := "") {
	if v.doc.host.clipboard_write == nil do return
	items := [2]dom.Transfer_Item{{format = "text/plain", data = transmute([]u8)text}, {format = "text/html", data = transmute([]u8)html}}
	v.doc.host.clipboard_write(v.doc.host.data, items[:2 if html != "" else 1])
}

@(private = "file")
Copy_Kind :: enum u8 {
	Plain,
	Html,
}

@(private = "file")
copy_selection :: proc(v: ^Terminal_View, kind: Copy_Kind) -> bool {
	s := v.session
	if !terminal.session_has_selection(s) do return false
	text := terminal.session_selected_text(s, allocator = context.temp_allocator)
	if text == "" do return false
	html := terminal.session_selected_text(s, .Html, context.temp_allocator) if kind == .Html else ""
	write_clipboard(v, text, html)
	return true
}

@(private = "file")
copy_last_command :: proc(v: ^Terminal_View, line, output: bool) -> bool {
	commands := terminal.commands_list(v.session)
	if len(commands) == 0 do return false
	text := command_text(v, commands[len(commands) - 1], line, output)
	if text == "" do return false
	write_clipboard(v, text)
	return true
}

@(private)
selection_changed :: proc(v: ^Terminal_View) {
	if v.settings.copy_on_selection && !v.input.selecting do view_run_action(v, .Copy)
}

@(private = "file")
on_copy :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	dom.prevent_default(e)
	if v.session == nil || !terminal.session_has_selection(v.session) do return
	text := terminal.session_selected_text(v.session, allocator = context.temp_allocator)
	if text != "" && e.transfer != nil do dom.transfer_set_data(e.transfer, "text/plain", text)
}

@(private = "file")
on_paste :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	dom.prevent_default(e)
	if e.transfer != nil do paste_transfer(v, e.transfer)
}

@(private = "file")
paste_transfer :: proc(v: ^Terminal_View, transfer: ^dom.Data_Transfer) {
	if v.session == nil do return
	context.allocator = v.allocator
	if files := dom.transfer_files(transfer); len(files) > 0 {
		view_paste_files(v, files)
		return
	}
	if text := dom.transfer_get_data(transfer, "text/plain"); text != "" do view_paste(v, text)
}

// Pastes paths, quoted for the shell.
view_paste_files :: proc(v: ^Terminal_View, paths: []string) {
	if v.session == nil || len(paths) == 0 do return
	view_paste(v, terminal.quote_paths(v.session, paths, context.temp_allocator))
	blink_restart(v)
}

// Pastes text, after a question when it could run commands; see View_Settings.paste_warning.
view_paste :: proc(v: ^Terminal_View, text: string) {
	s := v.session
	if s == nil || text == "" || v.paste != nil do return
	context.allocator = v.allocator
	navigation_clear(v)
	// One line with its line feed is a line that was copied whole.
	line := strings.trim_suffix(strings.trim_suffix(text, "\n"), "\r")
	is_single := !strings.contains_any(line, "\r\n")
	switch v.settings.paste_warning {
	case .Never:
		terminal.session_paste(s, text, true)
		return
	case .Auto:
		if terminal.session_paste(s, text) != .Needs_Confirmation do return
		if v.session != s do return
		if is_single && line != text && terminal.session_paste(s, line) != .Needs_Confirmation do return
	case .Always:
		if is_single && terminal.session_paste(s, line) != .Needs_Confirmation do return
	}
	if v.session == s do ask_before_paste(v, text)
}

@(private = "file")
ask_before_paste :: proc(v: ^Terminal_View, text: string) {
	normal, _ := strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
	normal, _ = strings.replace_all(normal, "\r", "\n", context.temp_allocator)
	lines := strings.split(normal, "\n", context.temp_allocator)
	detail := strings.builder_make(context.temp_allocator)
	strings.write_string(&detail, "Preview:")
	for line, i in lines {
		if i == 3 do break
		strings.write_byte(&detail, '\n')
		count := 0
		for r in line {
			if count == 30 {
				strings.write_string(&detail, "…")
				break
			}
			strings.write_rune(&detail, r if r >= 0x20 && r != 0x7f else '\ufffd')
			count += 1
		}
	}
	if len(lines) > 3 do strings.write_string(&detail, "\n…")
	message := fmt.tprintf("Are you sure you want to paste %d lines of text into the terminal?", len(lines))
	if len(lines) == 1 do message = "The text contains control characters that could run commands. Are you sure you want to paste it into the terminal?"

	pending := new(Pending_Paste, v.allocator)
	pending^ = {v, v.session, clone_text(text, v.allocator), v.allocator}
	v.paste = pending
	buttons := [3]string{"Paste", "Paste as one line", "Cancel"}
	options := gfx.Message_Options{kind = .Warning, message = message, detail = strings.to_string(detail), buttons = buttons[:], cancel = 2, checkbox = "Do not ask me again"}
	if !ask(v, options, pending, paste_answered) {
		v.paste = nil
		delete(pending.text, v.allocator)
		free(pending, v.allocator)
	}
}

// False when there is no way to ask; `done` is not called then.
@(private)
ask :: proc(v: ^Terminal_View, options: gfx.Message_Options, data: rawptr, done: gfx.Dialog_Message_Done) -> bool {
	if v.ask != nil do v.ask(v.ask_data, options, data, done)
	else if v.window != nil do gfx.dialog_message(v.window, options, data, done)
	else do return false
	return true
}

@(private = "file")
paste_answered :: proc(data: rawptr, button: int, checkbox: bool) {
	p := cast(^Pending_Paste)data
	v := p.view
	allocator := p.allocator
	defer {
		delete(p.text, allocator)
		free(p, allocator)
	}
	if v == nil do return
	context.allocator = v.allocator
	v.paste = nil
	if button != 0 && button != 1 do return
	if checkbox {
		v.settings.paste_warning = .Never
		send_event(v, Paste_Warning_Disabled{})
	}
	if v.session == nil || v.session != p.session do return
	text := p.text
	if button == 1 {
		text, _ = strings.remove_all(text, "\r", context.temp_allocator)
		text, _ = strings.remove_all(text, "\n", context.temp_allocator)
	}
	terminal.session_paste(v.session, text, true)
	view_focus(v)
}

// ---- Drag and drop

@(private = "file")
accepts :: proc(e: ^dom.Event) -> bool {
	return e.transfer != nil && (dom.transfer_has(e.transfer, "Files") || dom.transfer_has(e.transfer, "text/plain"))
}

@(private = "file")
on_drag_enter :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	if v.session == nil || !accepts(e) do return
	dom.prevent_default(e)
	v.input.drags += 1
	dom.add_class(v.root, "drop")
}

@(private = "file")
on_drag_over :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	if v.session == nil || !accepts(e) do return
	dom.prevent_default(e)
	e.transfer.drop_effect = .Copy
}

@(private = "file")
on_drag_leave :: proc(data: rawptr, _: ^dom.Event) {
	v := cast(^Terminal_View)data
	v.input.drags = max(0, v.input.drags - 1)
	if v.input.drags == 0 do dom.remove_class(v.root, "drop")
}

@(private = "file")
on_drop :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Terminal_View)data
	v.input.drags = 0
	dom.remove_class(v.root, "drop")
	if v.session == nil || !accepts(e) do return
	dom.prevent_default(e)
	dom.stop_propagation(e)
	view_focus(v)
	paste_transfer(v, e.transfer)
}
