// Turns native events into DOM events with their default actions: hover, clicks, focus, wheel scrolling, keys and text.
package dom

import "core:math"
import "core:slice"
import "hc:gfx"

@(private)
Mouse_State :: struct {
	x, y:      f64,
	down_x, down_y: f64,
	inside:    bool,
	buttons:   gfx.Mouse_Buttons,
	mods:      gfx.Modifiers,
	pressed:   map[int]^Node, // target of the press, per button
	drag_source: ^Element, // candidate until the pointer moved far enough
	selecting: bool, // extends the document selection
	control:   ^Element, // text control that is selecting with the mouse
	version:   u64, // geometry the hover state was computed for
	wheel:     ^Node, // scroller a wheel gesture is latched to
	wheel_time: f64,
	suppress_click: bool,
}

@(private)
mouse_forget :: proc(d: ^Document, n: ^Node) {
	m := &d.mouse
	for k, v in m.pressed do if v == n do m.pressed[k] = nil
	if m.drag_source == n do m.drag_source = nil
	if m.control == n do m.control = nil
	if m.wheel == n do m.wheel = nil
	if d.scrollbar.hover == n do d.scrollbar.hover = nil
	if d.scrollbar.drag == n do d.scrollbar.drag = nil
	if d.scrollbar.shown == n do d.scrollbar.shown = nil
}

@(private)
button_number :: proc(b: gfx.Mouse_Button) -> int {
	switch b {
	case .Left: return 0
	case .Middle: return 1
	case .Right: return 2
	case .Back: return 3
	case .Forward: return 4
	}
	return 0
}

@(private)
buttons_mask :: proc(b: gfx.Mouse_Buttons) -> (m: int) {
	if .Left in b do m |= 1
	if .Right in b do m |= 2
	if .Middle in b do m |= 4
	if .Back in b do m |= 8
	if .Forward in b do m |= 16
	return
}

// Feeds one native event into the document. True = handled: the default was prevented or an action was taken, so the host must
// not process the event further.
document_handle_event :: proc(d: ^Document, event: gfx.Event) -> bool {
	d.busy += 1
	defer {
		d.busy -= 1
		graveyard_sweep(d)
	}
	handled := false
	switch e in event {
	case gfx.Mouse_Event: handled = handle_mouse(d, e)
	case gfx.Wheel_Event: handled = handle_wheel(d, e)
	case gfx.Key_Event: handled = handle_key(d, e)
	case gfx.Text_Event: handled = handle_text(d, e.text)
	case gfx.Composition_Event: handled = handle_composition(d, e)
	case gfx.Drag_Event: handled = handle_drag(d, e)
	case gfx.Resize_Event:
		document_resize(d, f64(e.size.x), f64(e.size.y), f64(e.scale))
		handled = true
	case gfx.Focus_Event:
		window_focus_changed(d, e.focused)
		handled = true
	case gfx.Appearance_Event:
		document_set_appearance(d, e.dark, e.high_contrast, e.reduced_motion)
		handled = true
	case gfx.Close_Event:
	case gfx.Frame_Event:
		d.busy -= 1
		commands := document_render(d)
		d.busy += 1
		if d.repainted && d.host.present != nil do d.host.present(d.host.data, commands, document_background(d))
		return true
	}
	checkpoint(d)
	return handled
}

@(private)
mouse_event :: proc(d: ^Document, type: Event_Type, button := 0, detail := 0) -> Event {
	m := &d.mouse
	return Event{
		type = type, client_x = m.x, client_y = m.y, button = button, buttons = buttons_mask(m.buttons), mods = m.mods, detail = detail,
		pointer_id = 1, trusted = true,
	}
}

// ---- hover ----

@(private = "file")
flat_path :: proc(n: ^Node, out: ^[dynamic]^Node) {
	for p := n; p != nil; p = flat_parent(p) do if p.kind == .Element do append(out, p)
}

// Moves the hover state and fires the over/out/enter/leave events.
@(private)
set_hover :: proc(d: ^Document, el: ^Element) {
	old := d.hover
	if old == el do return
	d.hover = el
	a := make([dynamic]^Node, 0, 32, context.temp_allocator)
	b := make([dynamic]^Node, 0, 32, context.temp_allocator)
	flat_path(old, &a)
	flat_path(el, &b)
	for n in a do if !slice.contains(b[:], n) do set_state(n, .Hover, false)
	for n in b do set_state(n, .Hover, true)
	send :: proc(d: ^Document, n: ^Node, type: Event_Type, related: ^Node) {
		if n == nil || .Destroyed in n.flags do return
		e := mouse_event(d, type, 0, 0)
		e.related_target = related
		if type == .Pointer_Over || type == .Pointer_Out || type == .Pointer_Enter || type == .Pointer_Leave do e.button = -1
		dispatch(n, &e)
	}
	if old != nil {
		send(d, old, .Pointer_Out, el)
		for n in a do if !slice.contains(b[:], n) do send(d, n, .Pointer_Leave, el)
		send(d, old, .Mouse_Out, el)
		for n in a do if !slice.contains(b[:], n) do send(d, n, .Mouse_Leave, el)
	}
	if el != nil {
		send(d, el, .Pointer_Over, old)
		#reverse for n in b do if !slice.contains(a[:], n) do send(d, n, .Pointer_Enter, old)
		send(d, el, .Mouse_Over, old)
		#reverse for n in b do if !slice.contains(a[:], n) do send(d, n, .Mouse_Enter, old)
	}
}

@(private)
update_cursor :: proc(d: ^Document, c: gfx.Cursor) {
	if d.cursor == c do return
	d.cursor = c
	if d.host.set_cursor != nil do d.host.set_cursor(d.host.data, c)
}

// After layout moved things under a resting pointer.
@(private)
mouse_refresh :: proc(d: ^Document) {
	if d.mouse.version == d.geometry_version do return
	d.mouse.version = d.geometry_version
	if !d.mouse.inside || d.mouse.buttons != {} || d.drag.active do return
	el, on_text := hit_test(d, d.mouse.x, d.mouse.y)
	set_hover(d, el)
	update_cursor(d, cursor_for(el, on_text))
	checkpoint(d)
}

// ---- pointer capture ----

// el.setPointerCapture(e.pointerId)
set_pointer_capture :: proc(el: ^Element) {
	d := el.doc
	if d.capture == el || d.mouse.buttons == {} do return
	release_pointer_capture(el)
	d.capture = el
	queue_event(el, .Got_Pointer_Capture)
}
// Ends the capture of whichever element holds it.
release_pointer_capture :: proc(el: ^Element) {
	d := el.doc
	if d.capture == nil do return
	old := d.capture
	d.capture = nil
	queue_event(old, .Lost_Pointer_Capture)
}
has_pointer_capture :: proc(el: ^Element) -> bool {return el.doc.capture == el}

// ---- mouse ----

@(private = "file")
handle_mouse :: proc(d: ^Document, e: gfx.Mouse_Event) -> bool {
	m := &d.mouse
	old_x, old_y := m.x, m.y
	m.x, m.y = f64(e.pos.x), f64(e.pos.y)
	m.mods = e.mods
	m.buttons = e.buttons
	switch e.kind {
	case .Enter, .Move:
		m.inside = true
		return mouse_moved(d, m.x - old_x, m.y - old_y)
	case .Leave:
		m.inside = false
		if e.buttons == {} {
			set_hover(d, nil)
			if d.scrollbar.hover != nil {
				mark_paint(d.scrollbar.hover)
				d.scrollbar.hover = nil
			}
			out := mouse_event(d, .Mouse_Leave)
			dispatch(d.root, &out)
			d.cursor = .Default
		}
		return false
	case .Down: return mouse_down(d, e)
	case .Up: return mouse_up(d, e)
	}
	return false
}

@(private = "file")
mouse_moved :: proc(d: ^Document, dx, dy: f64) -> bool {
	m := &d.mouse
	if d.scrollbar.drag != nil {
		scrollbar_drag(d)
		return true
	}
	if d.drag.active && !d.drag.native {
		drag_move(d, m.x, m.y)
		return true
	}
	if m.drag_source != nil && .Left in m.buttons && math.hypot(m.x - m.down_x, m.y - m.down_y) >= 4 {
		source := m.drag_source
		m.drag_source = nil
		if drag_begin(d, source) do return true
	}
	el, on_text := hit_test(d, m.x, m.y)
	target := d.capture != nil ? d.capture : el
	d.mouse.version = d.geometry_version
	if m.buttons == {} || d.capture == nil {
		set_hover(d, target)
		// Overlay scrollbars appear under the pointer.
		bar, _, _ := scrollbar_at(el, m.x, m.y)
		if bar != d.scrollbar.hover {
			if d.scrollbar.hover != nil do mark_paint(d.scrollbar.hover)
			if bar != nil do mark_paint(bar)
			d.scrollbar.hover = bar
		}
		if m.buttons == {} do update_cursor(d, bar != nil ? .Default : cursor_for(el, on_text))
	}
	if target == nil || .Destroyed in target.flags do target = d.html
	p := mouse_event(d, .Pointer_Move)
	p.button = -1
	p.movement_x, p.movement_y = dx, dy
	dispatch(target, &p)
	if .Destroyed in target.flags do return true
	q := mouse_event(d, .Mouse_Move)
	q.movement_x, q.movement_y = dx, dy
	ok := dispatch(target, &q)
	if ok && .Left in m.buttons {
		if m.control != nil do control_mouse_drag(m.control, m.x, m.y)
		else if m.selecting do selection_drag(d, m.x, m.y)
	}
	return !p.default_prevented && ok ? false : true
}

@(private = "file")
set_active :: proc(d: ^Document, el: ^Element) {
	for n := d.active; n != nil; n = flat_parent(n) do if n.kind == .Element do set_state(n, .Active, false)
	d.active = el
	for n := el; n != nil; n = flat_parent(n) do if n.kind == .Element do set_state(n, .Active, true)
}

@(private = "file")
is_disabled :: proc(el: ^Element) -> bool {
	for n := el; n != nil; n = flat_parent(n) do if .Disabled in n.state {
		switch atom_string(n.tag) {
		case "button", "input", "textarea", "select", "option", "fieldset": return true
		}
	}
	return false
}

@(private = "file")
mouse_down :: proc(d: ^Document, e: gfx.Mouse_Event) -> bool {
	m := &d.mouse
	m.down_x, m.down_y = m.x, m.y
	d.focus_visible = false
	m.selecting, m.control, m.drag_source, m.suppress_click = false, nil, nil, false
	el, _ := hit_test(d, m.x, m.y)
	if el == nil do el = d.html
	set_hover(d, el)
	if e.button == .Left do if bar, vertical, part := scrollbar_at(el, m.x, m.y); bar != nil {
		scrollbar_press(d, bar, vertical, part)
		return true
	}
	button := button_number(e.button)
	m.pressed[button] = el
	if e.button == .Left do set_active(d, el)
	p := mouse_event(d, .Pointer_Down, button, 0)
	dispatch(el, &p)
	if .Destroyed in el.flags do return true
	disabled := is_disabled(el)
	ok := true
	if !disabled && !p.default_prevented {
		q := mouse_event(d, .Mouse_Down, button, e.clicks)
		ok = dispatch(el, &q)
	}
	if ok && .Destroyed not_in el.flags {
		// Focus moves to the nearest focusable ancestor, or away.
		f := el
		for f != nil && !is_focusable(f, false) do f = flat_parent(f)
		if f != nil && f.kind == .Element do focus_element(f, false, false)
		else if d.focus != nil do blur(d.focus)
		if e.button == .Left && .Destroyed not_in el.flags {
			if el.rare != nil && el.rare.control != nil {
				m.control = el
				control_mouse_down(el, m.x, m.y, e.clicks, .Shift in e.mods)
			} else {
				if s := draggable_ancestor(el); s != nil do m.drag_source = s
				else do m.selecting = selection_press(d, el, m.x, m.y, e.clicks, .Shift in e.mods)
			}
		}
	}
	// macOS: a right press, or Ctrl with the left button, opens the context menu.
	if e.button == .Right || e.button == .Left && .Ctrl in e.mods {
		if .Destroyed in el.flags do return true
		if e.button == .Left do m.suppress_click = true
		c := mouse_event(d, .Contextmenu, 2, 0)
		dispatch(el, &c)
	}
	return true
}

@(private = "file")
mouse_up :: proc(d: ^Document, e: gfx.Mouse_Event) -> bool {
	m := &d.mouse
	button := button_number(e.button)
	if e.button == .Left && d.scrollbar.drag != nil {
		mark_paint(d.scrollbar.drag)
		d.scrollbar.drag = nil
		return true
	}
	if d.drag.active && !d.drag.native {
		drag_finish(d, true)
		return true
	}
	el, _ := hit_test(d, m.x, m.y)
	target := d.capture != nil ? d.capture : el
	if target == nil do target = d.html
	p := mouse_event(d, .Pointer_Up, button, 0)
	dispatch(target, &p)
	if .Destroyed not_in target.flags && !is_disabled(target) {
		q := mouse_event(d, .Mouse_Up, button, e.clicks)
		dispatch(target, &q)
	}
	captured := d.capture
	if d.capture != nil && e.buttons == {} do release_pointer_capture(d.capture)
	pressed := m.pressed[button]
	delete_key(&m.pressed, button)
	if e.button == .Left {
		set_active(d, nil)
		if m.selecting do selection_release(d)
		m.selecting, m.control, m.drag_source = false, nil, nil
	}
	defer if m.buttons == {} do d.mouse.version = 0
	if pressed == nil || .Destroyed in pressed.flags || el == nil || m.suppress_click && e.button == .Left do return true
	if captured != nil && .Destroyed not_in captured.flags do el = captured
	// The click goes to the common ancestor of press and release.
	common := pressed
	for common != nil && !contains_composed(common, el) do common = flat_parent(common)
	if common == nil || common.kind != .Element || is_disabled(common) do return true
	if e.button == .Left {
		c := mouse_event(d, .Click, 0, e.clicks)
		if dispatch(common, &c) && .Destroyed not_in common.flags do click_default(common)
		if e.clicks % 2 == 0 && e.clicks > 0 && .Destroyed not_in common.flags {
			c = mouse_event(d, .Dblclick, 0, e.clicks)
			dispatch(common, &c)
		}
	} else {
		c := mouse_event(d, .Auxclick, button, e.clicks)
		dispatch(common, &c)
	}
	return true
}

// Default actions of a click: labels, checkboxes, <summary>.
@(private)
click_default :: proc(el: ^Element) {
	for n := el; n != nil; n = flat_parent(n) do if n.kind == .Element {
		if n.rare != nil && n.rare.control != nil && control_click(n) do return
		switch atom_string(n.tag) {
		case "button", "a": return
		case "label":
			target: ^Element
			if id, ok := get_attribute(n, "for"); ok do target = get_element_by_id(root_node(n), id)
			else do for c := n.first; c != nil; c = next_node(c, n) do if c.kind == .Element && c.rare != nil && c.rare.control != nil {
				target = c
				break
			}
			if target != nil && target != el && !contains(target, el) {
				focus_element(target, false, false)
				click(target)
			}
			return
		case "summary":
			details := parent_element(n)
			if details != nil && atom_string(details.tag) == "details" {
				toggle_attribute(details, "open")
				queue_event(details, .Toggle)
			}
			return
		}
	}
}

// ---- scrollbars ----

@(private = "file")
scrollbar_press :: proc(d: ^Document, n: ^Node, vertical: bool, part: Scrollbar_Part) {
	inv, ok := matrix_invert(viewport_matrix(n))
	if !ok do return
	x, y := matrix_apply(inv, d.mouse.x, d.mouse.y)
	_, thumb, has := scrollbar_boxes(n, vertical)
	if !has do return
	d.scrollbar.drag, d.scrollbar.vertical = n, vertical
	if part == .Track {
		// Jump: the thumb is centered under the pointer.
		d.scrollbar.grab = (vertical ? thumb.h : thumb.w) / 2
		scrollbar_drag(d)
	} else do d.scrollbar.grab = vertical ? y - thumb.y : x - thumb.x
	mark_paint(n)
}

@(private = "file")
scrollbar_drag :: proc(d: ^Document) {
	n := d.scrollbar.drag
	inv, ok := matrix_invert(viewport_matrix(n))
	if !ok do return
	x, y := matrix_apply(inv, d.mouse.x, d.mouse.y)
	track, thumb, has := scrollbar_boxes(n, d.scrollbar.vertical)
	if !has do return
	mx, my := scroll_range(n)
	if d.scrollbar.vertical {
		room := track.h - thumb.h
		if room > 0 do scroll_to(n, n.scroll_x, (y - d.scrollbar.grab - track.y) / room * my)
	} else {
		room := track.w - thumb.w
		if room > 0 do scroll_to(n, (x - d.scrollbar.grab - track.x) / room * mx, n.scroll_y)
	}
}

// ---- wheel ----

@(private = "file")
handle_wheel :: proc(d: ^Document, e: gfx.Wheel_Event) -> bool {
	m := &d.mouse
	m.x, m.y, m.mods = f64(e.pos.x), f64(e.pos.y), e.mods
	el, _ := hit_test(d, m.x, m.y)
	if el == nil do return false
	w := mouse_event(d, .Wheel)
	w.delta_x, w.delta_y = f64(e.delta.x), f64(e.delta.y)
	// Shift turns a vertical mouse wheel sideways.
	if .Shift in e.mods && !e.precise && w.delta_x == 0 do w.delta_x, w.delta_y = w.delta_y, 0
	w.precise, w.momentum = e.precise, e.momentum
	if !dispatch(el, &w) do return true
	if .Ctrl in e.mods do return false
	now := now_ms(d)
	// A running gesture stays with the box it started in.
	latched := m.wheel != nil && now - m.wheel_time < 200 && e.precise
	m.wheel_time = now
	start := latched ? m.wheel : el
	for n := start; n != nil && n.kind != .Document; n = flat_parent(n) {
		if n.kind != .Element || n.style == nil || .Laid_Out not_in n.flags do continue
		if n.rare != nil && n.rare.control != nil && control_wheel(n, w.delta_x, w.delta_y) {
			m.wheel = n
			return true
		}
		s := n.style
		sx, sy := s.overflow_x == .Auto || s.overflow_x == .Scroll, s.overflow_y == .Auto || s.overflow_y == .Scroll
		if !sx && !sy do continue
		mx, my := scroll_range(n)
		x, y := n.scroll_x, n.scroll_y
		if sx do x = clamp(x + w.delta_x, 0, mx)
		if sy do y = clamp(y + w.delta_y, 0, my)
		if set_scroll(n, x, y) {
			m.wheel = n
			return true
		}
		if latched do return true
	}
	return false
}

// ---- keyboard and text ----

@(private = "file")
key_target :: proc(d: ^Document) -> ^Node {return d.focus != nil ? d.focus : d.body != nil ? d.body : d.html}

@(private = "file")
is_text_target :: proc(n: ^Node) -> bool {
	if n == nil do return false
	if n.rare != nil && n.rare.control != nil do return control_accepts_text(n)
	return is_content_editable(n)
}

is_content_editable :: proc(el: ^Element) -> bool {
	for n := el; n != nil; n = n.parent do if n.kind == .Element do if v, ok := get_attribute(n, "contenteditable"); ok do return v != "false"
	return false
}

@(private = "file")
handle_key :: proc(d: ^Document, k: gfx.Key_Event) -> bool {
	d.mouse.mods = k.mods
	target := key_target(d)
	if target == nil do return false
	if d.drag.active && !d.drag.native && k.down && k.key == "Escape" {
		drag_finish(d, false)
		return true
	}
	e := Event{
		type = k.down ? .Key_Down : .Key_Up, key = k.key, code = k.code, mods = k.mods, repeat = k.repeat, trusted = true,
		key_unmodified = k.key_unmodified, key_shifted = k.key_shifted, is_composing = d.composing || k.key == "Process",
	}
	if k.down do d.focus_visible = true
	if !dispatch(target, &e) do return true
	if !k.down || e.is_composing do return false
	target = key_target(d)
	if target == nil do return false
	command := .Meta in k.mods
	if target.rare == nil || target.rare.control == nil do if type := editing_input_type(target, k); type != "" {
		prevented := !input_type_event(target, type)
		// Nobody undid anything: leave the key to the menu.
		return prevented || type != "historyUndo" && type != "historyRedo"
	}
	if target.rare != nil && target.rare.control != nil && control_key(target, k) do return true
	if command && .Ctrl not_in k.mods && .Alt not_in k.mods {
		switch k.key {
		case "c": return exec_command(d, .Copy)
		case "x": return exec_command(d, .Cut)
		case "v": return exec_command(d, .Paste)
		case "a": return exec_command(d, .Select_All)
		}
		return false
	}
	switch k.key {
	case "Tab":
		if .Ctrl in k.mods || .Alt in k.mods || command do return false
		return focus_next(d, .Shift in k.mods)
	case "Enter", " ":
		if k.mods - {.Caps_Lock, .Shift} != {} || k.repeat do return false
		switch atom_string(target.tag) {
		case "button", "summary":
			click(target)
			return true
		case "a":
			if k.key == "Enter" && has_attribute(target, "href") {
				click(target)
				return true
			}
		}
	}
	if k.mods - {.Caps_Lock} == {} && !is_text_target(target) do return scroll_key(target, k.key)
	return false
}

// What a key without text asks a contenteditable element to do: the standard macOS key bindings, as browsers report them.
// "" for other keys. Text controls handle the same keys in control_key.
@(private = "file")
editing_input_type :: proc(target: ^Node, k: gfx.Key_Event) -> string {
	if !is_content_editable(target) do return ""
	switch atom_string(target.tag) {
	case "button", "summary", "a": return ""
	}
	shift, alt, ctrl, meta := .Shift in k.mods, .Alt in k.mods, .Ctrl in k.mods, .Meta in k.mods
	switch k.key {
	case "Enter":
		if meta do return ""
		return shift || ctrl ? "insertLineBreak" : "insertParagraph"
	case "Backspace": return meta ? "deleteSoftLineBackward" : alt ? "deleteWordBackward" : "deleteContentBackward"
	case "Delete": return meta ? "deleteSoftLineForward" : alt ? "deleteWordForward" : "deleteContentForward"
	case "h": if ctrl && !shift && !alt && !meta do return "deleteContentBackward"
	case "d": if ctrl && !shift && !alt && !meta do return "deleteContentForward"
	case "k": if ctrl && !shift && !alt && !meta do return "deleteSoftLineForward"
	case "z", "Z": if meta && !ctrl && !alt do return shift ? "historyRedo" : "historyUndo"
	}
	return ""
}

// beforeinput without text. False when it was prevented.
@(private = "file")
input_type_event :: proc(target: ^Node, input_type: string) -> bool {
	e := Event{type = .Before_Input, input_type = input_type, trusted = true}
	return dispatch(target, &e)
}

// Keys that scroll the nearest scroller around the focus.
@(private = "file")
scroll_key :: proc(target: ^Node, key: string) -> bool {
	dx, dy: f64
	for n := target; n != nil && n.kind != .Document; n = flat_parent(n) {
		if n.kind != .Element || n.style == nil || .Laid_Out not_in n.flags do continue
		s := n.style
		if s.overflow_y != .Auto && s.overflow_y != .Scroll && s.overflow_x != .Auto && s.overflow_x != .Scroll do continue
		mx, my := scroll_range(n)
		page := max(n.h * 0.875, n.h - 40)
		dx, dy = 0, 0
		switch key {
		case "ArrowDown": dy = 40
		case "ArrowUp": dy = -40
		case "ArrowRight": dx = 40
		case "ArrowLeft": dx = -40
		case "PageDown", " ": dy = page
		case "PageUp": dy = -page
		case "Home": dy = -my
		case "End": dy = my
		case: return false
		}
		if s.overflow_x != .Auto && s.overflow_x != .Scroll do dx = 0
		if s.overflow_y != .Auto && s.overflow_y != .Scroll do dy = 0
		if set_scroll(n, clamp(n.scroll_x + dx, 0, mx), clamp(n.scroll_y + dy, 0, my)) do return true
	}
	return false
}

@(private = "file")
handle_text :: proc(d: ^Document, text: string16) -> bool {
	// The text of a composition goes where it was composed, whatever the listeners of compositionend did to the focus.
	committed, dropped := d.commit_target, d.commit_dropped
	d.commit_target, d.commit_dropped = nil, false
	if dropped do return true
	if committed != nil do return insert_text_event(committed, text, "insertText")
	target := key_target(d)
	if !is_text_target(target) do return false
	return insert_text_event(target, text, "insertText")
}

// beforeinput, the edit, then input.
@(private)
insert_text_event :: proc(target: ^Node, text: string16, input_type: string) -> bool {
	if target.rare != nil && target.rare.control != nil && !control_accepts_text(target) do return false
	e := Event{type = .Before_Input, input_type = input_type, data = text, trusted = true}
	if !dispatch(target, &e) || .Destroyed in target.flags do return true
	if target.rare != nil && target.rare.control != nil do control_insert(target, text, input_type)
	return true
}

@(private = "file")
handle_composition :: proc(d: ^Document, c: gfx.Composition_Event) -> bool {
	d.commit_target, d.commit_dropped = nil, false
	if c.phase == .Start {
		start := key_target(d)
		d.composition_target = is_text_target(start) ? start : nil
	}
	target := d.composition_target
	if target == nil {
		// The element lost the focus or died: the text event that follows a commit must not reach another one.
		d.composing = false
		d.commit_dropped = c.phase == .End && len(c.text) > 0
		return false
	}
	if c.phase == .End {
		d.composition_target = nil
		if len(c.text) > 0 do d.commit_target = target
	}
	types := [gfx.Composition_Phase]Event_Type{.Start = .Composition_Start, .Update = .Composition_Update, .End = .Composition_End}
	d.composing = c.phase != .End
	e := Event{type = types[c.phase], data = c.text, selection_start = c.selection_start, selection_length = c.selection_length, trusted = true, is_composing = true}
	has_control := target.rare != nil && target.rare.control != nil
	if has_control && c.phase == .End do control_composition(target, c)
	dispatch(target, &e)
	if .Destroyed not_in target.flags && has_control && c.phase != .End do control_composition(target, c)
	return true
}

// ---- commands ----

Command :: enum u8 { Copy, Cut, Paste, Select_All, Undo, Redo, Delete }

// document.execCommand and the standard Edit menu items, on the focused element. True when something happened.
exec_command :: proc(d: ^Document, c: Command) -> bool {
	target := key_target(d)
	if target == nil do return false
	control := target.rare != nil && target.rare.control != nil
	switch c {
	case .Copy, .Cut:
		t := Data_Transfer{}
		t.items.allocator = d.allocator
		defer transfer_destroy(&t)
		e := Event{type = c == .Copy ? .Copy : .Cut, transfer = &t, trusted = true}
		node := target
		if !control && d.selection.anchor.node != nil && !selection_is_collapsed(d) && d.focus == nil do node = parent_of_text(d.selection.anchor.node)
		deletes := false
		if dispatch(node, &e) {
			text := control ? control_selected_text(target) : range_text(selection_range(d), context.temp_allocator)
			if len(text) == 0 do return false
			transfer_set_text(&t, text)
			if control && c == .Cut do control_delete_selection(target, "deleteByCut")
			deletes = c == .Cut && !control && is_content_editable(target)
		}
		if len(t.items) == 0 do return e.default_prevented
		if d.host.clipboard_write != nil do d.host.clipboard_write(d.host.data, t.items[:])
		if deletes && .Destroyed not_in target.flags do input_type_event(target, "deleteByCut")
		return true
	case .Paste:
		t := Data_Transfer{doc = d, clipboard = true}
		t.items.allocator = d.allocator
		defer transfer_destroy(&t)
		e := Event{type = .Paste, transfer = &t, trusted = true}
		if !dispatch(target, &e) do return true
		if control {
			text := transfer_get_text(&t)
			if len(text) == 0 do return false
			return insert_text_event(target, text, "insertFromPaste")
		}
		if !is_content_editable(target) do return false
		b := Event{type = .Before_Input, input_type = "insertFromPaste", data = transfer_get_text(&t), transfer = &t, trusted = true}
		dispatch(target, &b)
		return true
	case .Select_All:
		if control {
			control_select(target, 0, len(target.rare.control.value))
			return true
		}
		selection_select_all(d, target)
		return true
	case .Undo: return control ? control_undo(target) : is_content_editable(target) && !input_type_event(target, "historyUndo")
	case .Redo: return control ? control_redo(target) : is_content_editable(target) && !input_type_event(target, "historyRedo")
	case .Delete:
		if !control {
			if !is_content_editable(target) do return false
			input_type_event(target, "deleteContentBackward")
			return true
		}
		control_delete_selection(target, "deleteContentBackward")
		return true
	}
	return false
}

@(private = "file")
parent_of_text :: proc(n: ^Node) -> ^Node {return n.kind == .Text && n.parent != nil ? n.parent : n}
