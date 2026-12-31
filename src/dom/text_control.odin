// <input> and <textarea>: value, selection, editing keys, undo, composition, layout and painting. Also checkboxes and radios.
package dom

import "core:math"
import "core:slice"
import "hc:base"
import "hc:gfx"

Control_Kind :: enum u8 { Text, Password, Checkbox, Radio, Hidden, Button }

@(private)
Undo_Step :: struct { value: []u16, start, end: int }

@(private)
Text_Control :: struct {
	kind:       Control_Kind,
	multiline:  bool,
	value:      [dynamic]u16,
	start, end: int, // selection
	backward:   bool,
	goal_x:     f64, // column kept by up and down; NaN = none
	comp_start, comp_len: int, // composed text inside `value`
	inner:      ^Node, // block with the text; styled by this file
	placeholder: ^Node,
	parts:      [2]^Node,
	undo, redo: [dynamic]Undo_Step,
	typing:     bool, // the last step can be extended
	committed:  []u16, // value when the focus came, for `change`
	caret_on:   bool,
	blinks:     int, // since the caret last moved
	timer:      base.Timer,
	word_anchor: [2]int, // unit selected by a double or triple click
	granularity: int,
	dirty:      bool, // the user or a program set the value: attributes no longer do
	reveal:     bool, // scroll the caret into view after the next layout
	read_only:  bool,
}

@(private)
control_attach :: proc(n: ^Node) {
	d := n.doc
	c := new(Text_Control, d.allocator)
	c.multiline = atom_string(n.tag) == "textarea"
	c.value.allocator = d.allocator
	c.undo.allocator = d.allocator
	c.redo.allocator = d.allocator
	c.goal_x = NAN()
	rare_get(n).control = c
	part :: proc(n: ^Node) -> ^Node {
		p := node_new(n.doc, .Element)
		p.flags += {.Generated}
		p.tag = atom("::text")
		p.parent = n
		p.style_owned = true
		t := create_text(n.doc, {})
		link_before(p, t, nil)
		return p
	}
	c.inner = part(n)
	c.placeholder = part(n)
	n.state += {.Placeholder_Shown}
}

// The inner nodes die with the control, before its boxes are freed.
@(private)
control_drop_parts :: proc(n: ^Node) {
	c := n.rare.control
	base.clear_timeout(c.timer)
	c.timer = 0
	c.kind = .Hidden // keeps the remaining code away from the parts
	destroy_detached(c.inner)
	destroy_detached(c.placeholder)
}

@(private)
control_free :: proc(n: ^Node) {
	c := n.rare.control
	d := n.doc
	base.clear_timeout(c.timer)
	n.rare.control = nil
	steps_free(d, &c.undo)
	steps_free(d, &c.redo)
	delete(c.undo)
	delete(c.redo)
	delete(c.value)
	delete(c.committed, d.allocator)
	free(c, d.allocator)
}

@(private = "file")
steps_free :: proc(d: ^Document, s: ^[dynamic]Undo_Step) {
	for x in s do delete(x.value, d.allocator)
	clear(s)
}

@(private)
is_text :: proc(c: ^Text_Control) -> bool {return c.kind == .Text || c.kind == .Password}

@(private)
control_parts :: proc(n: ^Node) -> []^Node {
	c := n.rare.control
	if !is_text(c) do return nil
	c.parts = {c.inner, c.placeholder}
	return len(c.value) == 0 ? c.parts[:] : c.parts[:1]
}

@(private)
control_accepts_text :: proc(n: ^Node) -> bool {return is_text(n.rare.control) && !n.rare.control.read_only && .Disabled not_in n.state}

// ---- styles ----

@(private = "file")
inner_style :: proc(n: ^Node, pseudo: ^Style) -> ^Style {
	c := n.rare.control
	s := style_new(n.doc, &initial_style)
	s.inh = n.style.inh
	if pseudo != nil {
		s.color, s.opacity = pseudo.color, pseudo.opacity
		s.font_style = pseudo.font_style
	}
	s.display = .Block
	s.white_space = !c.multiline ? .Pre : n.style.white_space == .Nowrap || n.style.white_space == .Pre ? .Pre : .Pre_Wrap
	s.overflow_wrap = .Break_Word
	s.deco = {}
	s.text_indent = px(0)
	return s
}

// The style of the control changed: derive the styles of its parts.
@(private)
control_restyle :: proc(n: ^Node) {
	c := n.rare.control
	install_style(c.inner, inner_style(n, nil))
	ps := pseudo_style(n, .Placeholder)
	s := inner_style(n, ps)
	if ps == nil do s.color.a *= 0.5
	s.position = .Absolute // does not contribute to the content
	s.inset = {px(0), {kind = .Auto}, {kind = .Auto}, px(0)}
	s.text_overflow, s.overflow_x, s.overflow_y = .Ellipsis, .Clip, .Clip
	install_style(c.placeholder, s)
}

@(private)
control_attribute_changed :: proc(n: ^Node, name: Atom) {
	c := n.rare.control
	switch atom_string(name) {
	case "type":
		if c.multiline do return
		switch get_attribute(n, "type") {
		case "checkbox": c.kind = .Checkbox
		case "radio": c.kind = .Radio
		case "password": c.kind = .Password
		case "hidden": c.kind = .Hidden
		case "button", "submit", "reset": c.kind = .Button
		case: c.kind = .Text
		}
		sync_text(n)
		mark_children_layout(n)
	case "value": if !c.dirty do control_assign(n, base.text_units(base.string_to_utf16(get_attribute(n, "value"), context.temp_allocator)))
	case "checked": set_state(n, .Checked, has_attribute(n, "checked"))
	case "readonly": c.read_only = has_attribute(n, "readonly")
	case "placeholder":
		set_text_utf8(c.placeholder.first, get_attribute(n, "placeholder"))
		mark_layout(n)
		mark_paint(n)
	case "rows", "cols": mark_layout_child(n)
	}
}

// ---- value ----

@(private = "file")
sync_text :: proc(n: ^Node) {
	c := n.rare.control
	units := c.value[:]
	if c.kind == .Password {
		dots := make([]u16, len(units), context.temp_allocator)
		for &x in dots do x = 0x2022
		units = dots
	} else if c.kind == .Button || c.kind == .Checkbox || c.kind == .Radio || c.kind == .Hidden do units = nil
	set_text(c.inner.first, string16(units))
	empty := len(c.value) == 0
	accessible_changed(n, .Value)
	if (.Placeholder_Shown in n.state) != empty {
		set_state(n, .Placeholder_Shown, empty)
		mark_children_layout(n)
	}
	mark_layout(n)
	mark_paint(n)
}

@(private = "file")
control_assign :: proc(n: ^Node, units: []u16) {
	c := n.rare.control
	if slice.equal(c.value[:], units) do return
	clear(&c.value)
	for u in units do if u != '\r' && (c.multiline || u != '\n') do append(&c.value, u)
	c.start, c.end = len(c.value), len(c.value)
	c.comp_len = 0
	c.reveal = true
	sync_text(n)
}

// input.value; a copy.
control_value :: proc(el: ^Element, allocator := context.temp_allocator) -> string16 {
	return string16(slice.clone(el.rare.control.value[:], allocator))
}

// input.value = text. Moves the caret to the end when the text changes; no events; clears the undo history.
control_set_value :: proc(el: ^Element, text: string16) {
	c := el.rare.control
	c.dirty = true
	units := base.text_units(text)
	if slice.equal(c.value[:], units) do return
	steps_free(el.doc, &c.undo)
	steps_free(el.doc, &c.redo)
	control_assign(el, units)
}

control_checked :: proc(el: ^Element) -> bool {return .Checked in el.state}
control_set_checked :: proc(el: ^Element, checked: bool) {
	if checked && el.rare.control.kind == .Radio do radio_clear_group(el)
	set_state(el, .Checked, checked)
	mark_paint(el)
	accessible_changed(el, .State)
}

@(private = "file")
radio_clear_group :: proc(el: ^Element) {
	name := get_attribute(el, "name")
	root := root_node(el)
	for n := root; n != nil; n = next_node(n, root) do if n != el && n.kind == .Element && n.rare != nil && n.rare.control != nil && n.rare.control.kind == .Radio && get_attribute(n, "name") == name {
		set_state(n, .Checked, false)
		mark_paint(n)
	}
}

// selectionStart, selectionEnd, selectionDirection === 'backward'
control_selection :: proc(el: ^Element) -> (start, end: int, backward: bool) {
	c := el.rare.control
	return c.start, c.end, c.backward
}

// setSelectionRange(start, end, direction)
control_select :: proc(el: ^Element, start, end: int, backward := false) {
	c := el.rare.control
	e := clamp(end, 0, len(c.value))
	s := clamp(start, 0, e)
	if c.start == s && c.end == e && c.backward == (backward && s != e) do return
	c.start, c.end = s, e
	c.backward = backward && s != e
	c.goal_x = NAN()
	c.typing = false
	c.reveal = true
	caret_restart(el)
	queue_event(el, .Select)
	queue_event(el.doc.root, .Selection_Change)
}

control_select_all :: proc(el: ^Element) {control_select(el, 0, len(el.rare.control.value))}

@(private)
control_select_all_if_input :: proc(el: ^Element) {if !el.rare.control.multiline do control_select_all(el)}

control_selected_text :: proc(el: ^Element, allocator := context.temp_allocator) -> string16 {
	c := el.rare.control
	if c.kind == .Password do return {}
	return string16(slice.clone(c.value[c.start:c.end], allocator))
}

// ---- editing ----

@(private = "file")
snapshot :: proc(n: ^Node, typing: bool) {
	c := n.rare.control
	if typing && c.typing do return
	append(&c.undo, Undo_Step{slice.clone(c.value[:], n.doc.allocator), c.start, c.end})
	if len(c.undo) > 200 {
		delete(c.undo[0].value, n.doc.allocator)
		ordered_remove(&c.undo, 0)
	}
	steps_free(n.doc, &c.redo)
	c.typing = typing
}

@(private = "file")
replace_units :: proc(n: ^Node, a, b: int, text: []u16) {
	c := n.rare.control
	clean := text
	if !c.multiline {
		out := make([dynamic]u16, 0, len(text), context.temp_allocator)
		for u in text do if u != '\n' && u != '\r' do append(&out, u)
		clean = out[:]
	} else {
		out := make([dynamic]u16, 0, len(text), context.temp_allocator)
		for u, i in text do if u != '\r' || i + 1 >= len(text) || text[i + 1] != '\n' do append(&out, u == '\r' ? '\n' : u)
		clean = out[:]
	}
	if v, ok := get_attribute(n, "maxlength"); ok {
		room := max(0, int(css_parse_number(v)) - (len(c.value) - (b - a)))
		clean = clean[:min(len(clean), room)]
	}
	tail := slice.clone(c.value[b:], context.temp_allocator)
	resize(&c.value, a)
	append(&c.value, ..clean)
	append(&c.value, ..tail)
	c.start = a + len(clean)
	c.end = c.start
	c.backward = false
	c.goal_x = NAN()
	c.dirty = true
	c.reveal = true
	caret_restart(n)
	sync_text(n)
}

@(private = "file")
fire_input :: proc(n: ^Node, input_type: string, text: string16) {
	e := Event{type = .Input, input_type = input_type, data = text, trusted = true, is_composing = n.doc.composing}
	dispatch(n, &e)
}

@(private)
control_insert :: proc(n: ^Node, text: string16, input_type: string) {
	c := n.rare.control
	snapshot(n, input_type == "insertText" && c.start == c.end)
	replace_units(n, c.start, c.end, base.text_units(text))
	fire_input(n, input_type, text)
}

@(private)
control_delete_selection :: proc(n: ^Node, input_type: string) {
	c := n.rare.control
	if c.start == c.end || c.read_only do return
	delete_range(n, c.start, c.end, input_type, false)
}

@(private = "file")
delete_range :: proc(n: ^Node, a, b: int, input_type: string, typing: bool) {
	c := n.rare.control
	if a == b || c.read_only do return
	e := Event{type = .Before_Input, input_type = input_type, trusted = true}
	if !dispatch(n, &e) || .Destroyed in n.flags do return
	x, y := clamp(a, 0, len(c.value)), clamp(b, 0, len(c.value))
	snapshot(n, typing)
	replace_units(n, x, y, nil)
	fire_input(n, input_type, {})
}

@(private = "file")
undo_step :: proc(n: ^Node, from, to: ^[dynamic]Undo_Step, input_type: string) -> bool {
	c := n.rare.control
	if len(from) == 0 || c.read_only do return false
	e := Event{type = .Before_Input, input_type = input_type, trusted = true}
	if !dispatch(n, &e) || .Destroyed in n.flags do return true
	append(to, Undo_Step{slice.clone(c.value[:], n.doc.allocator), c.start, c.end})
	s := pop(from)
	clear(&c.value)
	append(&c.value, ..s.value)
	c.start, c.end = s.start, s.end
	delete(s.value, n.doc.allocator)
	c.typing = false
	c.reveal = true
	caret_restart(n)
	sync_text(n)
	fire_input(n, input_type, {})
	return true
}

@(private)
control_undo :: proc(n: ^Node) -> bool {return undo_step(n, &n.rare.control.undo, &n.rare.control.redo, "historyUndo")}
@(private)
control_redo :: proc(n: ^Node) -> bool {return undo_step(n, &n.rare.control.redo, &n.rare.control.undo, "historyRedo")}

@(private)
control_composition :: proc(n: ^Node, e: gfx.Composition_Event) {
	c := n.rare.control
	switch e.phase {
	case .Start:
		if c.start != c.end {
			snapshot(n, false)
			replace_units(n, c.start, c.end, nil)
		}
		c.comp_start, c.comp_len = c.start, 0
	case .Update:
		units := base.text_units(e.text)
		before := len(c.value)
		replace_units(n, c.comp_start, c.comp_start + c.comp_len, units)
		c.comp_len = len(c.value) - (before - c.comp_len)
		c.start = c.comp_start + clamp(e.selection_start, 0, c.comp_len)
		c.end = c.start + clamp(e.selection_length, 0, c.comp_len - (c.start - c.comp_start))
		fire_input(n, "insertCompositionText", e.text)
	case .End:
		// The committed text follows as a text event.
		if c.comp_len > 0 do replace_units(n, c.comp_start, c.comp_start + c.comp_len, nil)
		c.comp_len = 0
	}
}

// ---- movement ----

@(private = "file")
is_word_unit :: proc(u: u16) -> bool {
	return u >= '0' && u <= '9' || u >= 'a' && u <= 'z' || u >= 'A' && u <= 'Z' || u == '_' || u > 0x7f && u != 0xa0 && !(u >= 0x2000 && u <= 0x206f) && !(u >= 0x3000 && u <= 0x3002)
}

@(private)
word_start :: proc(t: []u16, at: int) -> int {
	i := at
	for i > 0 && !is_word_unit(t[i - 1]) do i -= 1
	for i > 0 && is_word_unit(t[i - 1]) do i -= 1
	return i
}
@(private)
word_end :: proc(t: []u16, at: int) -> int {
	i := at
	for i < len(t) && !is_word_unit(t[i]) do i += 1
	for i < len(t) && is_word_unit(t[i]) do i += 1
	return i
}

// Word (or run of other characters) around `at`.
@(private)
word_around :: proc(t: []u16, at: int) -> (a, b: int) {
	if len(t) == 0 do return 0, 0
	i := min(at, len(t) - 1)
	kind :: proc(u: u16) -> int {return is_word_unit(u) ? 0 : u == ' ' || u == '\t' || u == 0xa0 ? 1 : u == '\n' ? 2 : 3}
	k := kind(t[i])
	a, b = i, i + 1
	for a > 0 && kind(t[a - 1]) == k do a -= 1
	for b < len(t) && kind(t[b]) == k do b += 1
	return
}

@(private = "file")
next_char :: proc(t: []u16, at: int) -> int {
	i := min(at + 1, len(t))
	for i < len(t) && is_cluster_extend(t[i]) do i += 1
	// The unit after a zero-width joiner belongs to the same character.
	for i < len(t) && i > 0 && t[i - 1] == 0x200d {
		i += 1
		for i < len(t) && is_cluster_extend(t[i]) do i += 1
	}
	return i
}
@(private = "file")
prev_char :: proc(t: []u16, at: int) -> int {
	i := max(at - 1, 0)
	for i > 0 && (is_cluster_extend(t[i]) || t[i - 1] == 0x200d) do i -= 1
	return i
}

@(private = "file")
inner_run :: proc(c: ^Text_Control) -> ^Inline {return len(c.inner.segs) == 0 ? nil : c.inner.segs[0]}

// Caret box for a position, relative to the inner block.
@(private = "file")
caret_box :: proc(n: ^Node, at: int) -> Box {
	c := n.rare.control
	d := n.doc
	lh := line_height_px(d, n.style)
	f := font_for(d, n.style)
	h := f.ascent + f.descent
	r := inner_run(c)
	if r == nil || len(r.lines) == 0 do return {0, max(0, (lh - h) / 2), 1, h}
	for &l, li in r.lines {
		for i in l.f0 ..< l.f1 {
			fr := &r.frags[i]
			if fr.kind != .Text do continue
			it := &r.items[fr.item]
			a, b := item_dom_offset(it, int(fr.a)), item_dom_offset(it, int(fr.b))
			if at < a || at > b do continue
			if at == b && (it.kind == .Newline || i + 1 < l.f1 || li + 1 < len(r.lines) && r.lines[li + 1].f0 < r.lines[li + 1].f1 && first_offset(r, &r.lines[li + 1]) == at) do continue
			u := it.kind == .Text ? item_unit(it, at) : at > a ? int(fr.b) : int(fr.a)
			return {fr.x + frag_caret(fr, u), fr.y, 1, fr.h}
		}
	}
	// After a final newline: an empty line that has no box of its own.
	last := r.lines[len(r.lines) - 1]
	y := last.y
	if len(c.value) > 0 && c.value[len(c.value) - 1] == '\n' && at == len(c.value) do y += last.h
	return {last.x, y + max(0, (lh - h) / 2), 1, h}
}

@(private = "file")
first_offset :: proc(r: ^Inline, l: ^Line) -> int {
	for i in l.f0 ..< l.f1 do if r.frags[i].kind == .Text do return item_dom_offset(&r.items[r.frags[i].item], int(r.frags[i].a))
	return -1
}

@(private = "file")
position_at :: proc(n: ^Node, x, y: f64) -> int {
	c := n.rare.control
	r := inner_run(c)
	if r == nil || len(r.lines) == 0 || len(c.value) == 0 do return 0
	last := r.lines[len(r.lines) - 1]
	if c.multiline && y >= last.y + last.h do return len(c.value)
	pos, ok := caret_in_block(c.inner, x, c.multiline ? y : last.y + 1)
	return ok ? clamp(pos.offset, 0, len(c.value)) : 0
}

@(private = "file")
line_range :: proc(n: ^Node, at: int) -> (a, b: int) {
	c := n.rare.control
	if !c.multiline do return 0, len(c.value)
	b0 := caret_box(n, at)
	mid := b0.y + b0.h / 2
	a = position_at(n, -1e6, mid)
	b = position_at(n, 1e6, mid)
	return min(a, at), max(b, at)
}

// ---- keys ----

@(private)
control_key :: proc(n: ^Node, k: gfx.Key_Event) -> bool {
	c := n.rare.control
	if !is_text(c) {
		if (c.kind == .Checkbox || c.kind == .Radio) && k.key == " " && !k.repeat {
			click(n)
			return true
		}
		return false
	}
	shift, alt, ctrl, meta := .Shift in k.mods, .Alt in k.mods, .Ctrl in k.mods, .Meta in k.mods
	t := c.value[:]
	focus_at := c.backward ? c.start : c.end
	anchor := c.backward ? c.end : c.start
	move :: proc(n: ^Node, anchor, to: int, extend: bool) {
		if extend do control_select(n, min(anchor, to), max(anchor, to), to < anchor)
		else do control_select(n, to, to)
	}
	vertical :: proc(n: ^Node, from: int, dir: f64) -> (int, f64) {
		c := n.rare.control
		b := caret_box(n, from)
		x := is_nan(c.goal_x) ? b.x : c.goal_x
		lh := line_height_px(n.doc, n.style)
		y := b.y + b.h / 2 + dir * lh
		if y < 0 do return 0, x
		r := inner_run(c)
		if r == nil do return from, x
		last := r.lines[len(r.lines) - 1]
		bottom := last.y + last.h
		if len(c.value) > 0 && c.value[len(c.value) - 1] == '\n' do bottom += lh
		if y > bottom do return len(c.value), x
		return position_at(n, x, y), x
	}
	key := k.key
	if ctrl && !meta && !alt {
		// The Emacs-style keys of every macOS text field.
		switch key {
		case "a": key = "Home"
		case "e": key = "End"
		case "b": key = "ArrowLeft"
		case "f": key = "ArrowRight"
		case "p": key = "ArrowUp"
		case "n": key = "ArrowDown"
		case "h": key = "Backspace"
		case "d": key = "Delete"
		case "k":
			_, e := line_range(n, focus_at)
			if e == focus_at && e < len(t) do e += 1
			delete_range(n, focus_at, e, "deleteSoftLineForward", false)
			return true
		case: return false
		}
	}
	if meta && !alt && !ctrl do switch key {
	case "z", "Z": return shift ? control_redo(n) : control_undo(n)
	case "c", "x", "v", "a": return false // handled by exec_command
	}
	switch key {
	case "ArrowLeft", "ArrowRight":
		left := key == "ArrowLeft"
		if n.style.direction == .Rtl do left = !left
		to: int
		switch {
		case meta:
			a, b := line_range(n, focus_at)
			to = left ? a : b
		case alt: to = left ? word_start(t, focus_at) : word_end(t, focus_at)
		case c.start != c.end && !shift: to = left ? c.start : c.end
		case: to = left ? prev_char(t, focus_at) : next_char(t, focus_at)
		}
		move(n, anchor, to, shift)
		return true
	case "ArrowUp", "ArrowDown":
		up := key == "ArrowUp"
		if !c.multiline || meta {
			move(n, anchor, up ? 0 : len(t), shift)
			return true
		}
		layout_flush(n.doc)
		to, goal := vertical(n, focus_at, up ? -1 : 1)
		move(n, anchor, to, shift)
		c.goal_x = goal
		return true
	case "Home", "End":
		layout_flush(n.doc)
		a, b := line_range(n, focus_at)
		move(n, anchor, key == "Home" ? a : b, shift)
		return true
	case "PageUp", "PageDown":
		if !c.multiline do return false
		layout_flush(n.doc)
		lines := max(1, math.floor((n.h - vpb(n)) / line_height_px(n.doc, n.style)) - 1)
		to, goal := vertical(n, focus_at, key == "PageUp" ? -lines : lines)
		move(n, anchor, to, shift)
		c.goal_x = goal
		return true
	case "Backspace", "Delete":
		back := key == "Backspace"
		if c.start != c.end {
			control_delete_selection(n, back ? "deleteContentBackward" : "deleteContentForward")
			return true
		}
		a, b := c.start, c.start
		type := back ? "deleteContentBackward" : "deleteContentForward"
		switch {
		case meta:
			x, y := line_range(n, a)
			if back do a = x
			else do b = y
			type = back ? "deleteSoftLineBackward" : "deleteSoftLineForward"
		case alt:
			if back do a = word_start(t, a)
			else do b = word_end(t, b)
			type = back ? "deleteWordBackward" : "deleteWordForward"
		case back: a = prev_char(t, a)
		case: b = next_char(t, b)
		}
		delete_range(n, a, b, type, !meta && !alt)
		return true
	case "Enter":
		if meta || ctrl || alt do return false
		if c.multiline && !c.read_only {
			insert_text_event(n, "\n", "insertLineBreak")
			return true
		}
		control_commit_change(n)
		return false
	}
	return false
}

// ---- mouse ----

@(private = "file")
local_position :: proc(n: ^Node, x, y: f64) -> int {
	c := n.rare.control
	inv, ok := matrix_invert(viewport_matrix(n))
	if !ok do return 0
	lx, ly := matrix_apply(inv, x, y)
	return position_at(n, lx + n.scroll_x - c.inner.x, ly + n.scroll_y - c.inner.y)
}

@(private = "file")
unit_range :: proc(n: ^Node, at, granularity: int) -> (int, int) {
	c := n.rare.control
	t := c.value[:]
	if granularity == 2 do return word_around(t, at)
	if granularity >= 3 {
		a, b := at, at
		for a > 0 && t[a - 1] != '\n' do a -= 1
		for b < len(t) && t[b] != '\n' do b += 1
		return a, b
	}
	return at, at
}

@(private)
control_mouse_down :: proc(n: ^Node, x, y: f64, clicks: int, shift: bool) {
	c := n.rare.control
	if !is_text(c) do return
	layout_flush(n.doc)
	if n.doc.composing && n.doc.host.cancel_composition != nil {
		n.doc.host.cancel_composition(n.doc.host.data) // commits the text
		if .Destroyed in n.flags do return
		layout_flush(n.doc)
	}
	at := local_position(n, x, y)
	if shift {
		anchor := c.backward ? c.end : c.start
		c.word_anchor, c.granularity = {anchor, anchor}, 1
		control_select(n, min(anchor, at), max(anchor, at), at < anchor)
		return
	}
	c.granularity = clicks <= 0 ? 1 : (clicks - 1) % 3 + 1
	a, b := unit_range(n, at, c.granularity)
	c.word_anchor = {a, b}
	control_select(n, a, b)
}

@(private)
control_mouse_drag :: proc(n: ^Node, x, y: f64) {
	c := n.rare.control
	if !is_text(c) do return
	layout_flush(n.doc)
	a, b := unit_range(n, local_position(n, x, y), c.granularity)
	lo, hi := c.word_anchor[0], c.word_anchor[1]
	if a < lo do control_select(n, a, hi, true)
	else do control_select(n, lo, max(b, hi))
}

// Toggles checkboxes and radios. True = the click was for this control.
@(private)
control_click :: proc(n: ^Node) -> bool {
	c := n.rare.control
	#partial switch c.kind {
	case .Checkbox: control_set_checked(n, .Checked not_in n.state)
	case .Radio:
		if .Checked in n.state do return true
		control_set_checked(n, true)
	case: return true
	}
	i := Event{type = .Input, trusted = true}
	dispatch(n, &i)
	if .Destroyed in n.flags do return true
	ch := Event{type = .Change, trusted = true}
	dispatch(n, &ch)
	return true
}

@(private)
control_wheel :: proc(n: ^Node, dx, dy: f64) -> bool {
	c := n.rare.control
	if c.multiline || !is_text(c) || dx == 0 do return false
	mx, _ := scroll_range(n)
	return set_scroll(n, clamp(n.scroll_x + dx, 0, mx), 0)
}

// ---- focus and caret ----

@(private = "file")
BLINK :: 530.0
@(private = "file")
BLINK_LIMIT :: 20 // then the caret stays on, so that an idle window draws nothing

@(private = "file")
caret_restart :: proc(n: ^Node) {
	c := n.rare.control
	base.clear_timeout(c.timer)
	c.timer = 0
	c.caret_on = true
	c.blinks = 0
	mark_paint(n)
	accessible_changed(n, .Selection)
	if n.doc.focus == n && n.doc.window_focused do c.timer = base.set_timeout(BLINK, n, caret_blink)
}

@(private = "file")
caret_blink :: proc(data: rawptr) {
	n := (^Node)(data)
	c := n.rare.control
	c.caret_on = !c.caret_on
	mark_paint(n)
	c.blinks += 1
	c.timer = 0 if c.blinks >= BLINK_LIMIT && c.caret_on else base.set_timeout(BLINK, n, caret_blink)
}

@(private)
control_focus_changed :: proc(n: ^Node, focused: bool) {
	if n.rare == nil || n.rare.control == nil || .Destroyed in n.flags do return
	c := n.rare.control
	if focused {
		delete(c.committed, n.doc.allocator)
		c.committed = slice.clone(c.value[:], n.doc.allocator)
		caret_restart(n)
		return
	}
	base.clear_timeout(c.timer)
	c.timer = 0
	c.caret_on = false
	c.typing = false
	if c.comp_len > 0 && .Destroyed not_in n.flags {
		replace_units(n, c.comp_start, c.comp_start + c.comp_len, nil)
		c.comp_len = 0
	}
	if .Destroyed not_in n.flags do mark_paint(n)
}

// Fires `change` when the user edited the value since the last time.
@(private)
control_commit_change :: proc(n: ^Node) {
	if n.rare == nil || n.rare.control == nil || .Destroyed in n.flags do return
	c := n.rare.control
	if !is_text(c) || slice.equal(c.committed, c.value[:]) do return
	delete(c.committed, n.doc.allocator)
	c.committed = slice.clone(c.value[:], n.doc.allocator)
	e := Event{type = .Change, trusted = true}
	dispatch(n, &e)
}

// For elements that draw their own caret (contenteditable editors): where the input method shows its candidates, relative to the
// border box of `el`. Applies while `el` has the focus.
set_ime_caret :: proc(el: ^Element, caret: Box) {
	d := el.doc
	if d.ime_owner == el && d.ime_caret == caret do return
	d.ime_owner, d.ime_caret = el, caret
	request_frame(d)
}

// Tells the OS where the caret is, once per frame.
@(private)
ime_update :: proc(d: ^Document) {
	el := d.focus
	control := el != nil && el.rare != nil && el.rare.control != nil
	enabled := control && control_accepts_text(el) || !control && el != nil && is_content_editable(el)
	if enabled != d.ime_enabled {
		d.ime_enabled = enabled
		if d.host.set_ime_enabled != nil do d.host.set_ime_enabled(d.host.data, enabled)
	}
	if !enabled || d.host.set_ime_rect == nil do return
	b: Box
	if control {
		if .Laid_Out not_in el.flags do return
		c := el.rare.control
		// The window of an input method belongs to the part that is being converted.
		at := c.comp_len > 0 ? (c.end > c.start ? c.start : c.comp_start) : c.backward ? c.start : c.end
		b = caret_box(el, at)
		b.x += c.inner.x - el.scroll_x
		b.y += c.inner.y - el.scroll_y
		b = matrix_box(viewport_matrix(el), b)
	} else if d.ime_owner == el {
		b = matrix_box(viewport_matrix(el), d.ime_caret)
	} else if d.selection.focus.node != nil && contains_composed(el, d.selection.focus.node) {
		b = get_range_bounding_rect({d.selection.focus, d.selection.focus})
	} else do b = get_bounding_client_rect(el)
	d.host.set_ime_rect(d.host.data, {f32(b.x), f32(b.y), f32(b.w), f32(b.h)})
}

// ---- for the accessibility tree ----

@(private)
control_line_range :: proc(n: ^Node, at: int) -> (int, int) {return line_range(n, at)}
@(private)
control_offset_at :: proc(n: ^Node, x, y: f64) -> int {return local_position(n, x, y)}
// In viewport coordinates.
@(private)
control_caret_box :: proc(n: ^Node, at: int) -> Box {
	b := caret_box(n, at)
	b.x += n.rare.control.inner.x - n.scroll_x
	b.y += n.rare.control.inner.y - n.scroll_y
	return matrix_box(viewport_matrix(n), b)
}

// ---- layout and painting ----

@(private)
control_natural_size :: proc(n: ^Node) -> (w, h: f64) {
	c := n.rare.control
	if c.kind == .Hidden do return 0, 0
	if c.kind == .Checkbox || c.kind == .Radio do return 13, 13
	if n.style == nil do return 0, 0
	f := font_for(n.doc, n.style)
	if c.multiline {
		cols, rows := 20.0, 2.0
		if v, ok := get_attribute(n, "cols"); ok do cols = max(1, css_parse_number(v))
		if v, ok := get_attribute(n, "rows"); ok do rows = max(1, css_parse_number(v))
		return math.ceil(cols * f.ch), rows * line_height_px(n.doc, n.style)
	}
	size := 20.0
	if v, ok := get_attribute(n, "size"); ok do size = max(1, css_parse_number(v))
	return math.ceil(size * f.ch), line_height_px(n.doc, n.style)
}

@(private)
control_layout :: proc(n: ^Node, cw, ch: f64) -> f64 {
	c := n.rare.control
	_, natural := control_natural_size(n)
	h := is_nan(ch) ? natural : ch
	if !is_text(c) || c.inner.style == nil do return h
	x, y := n.bord[3] + n.pad[3], n.bord[0] + n.pad[0]
	inner := c.inner
	w := cw
	if !c.multiline {
		_, text := intrinsic(inner)
		w = max(cw, text + 1)
	}
	layout_box(inner, w, NAN(), cw, NAN())
	line := line_height_px(n.doc, n.style)
	// Single-line text is centered vertically.
	place(inner, n, x, c.multiline ? y : y + (h - max(inner.h, line)) / 2)
	if len(c.value) == 0 && c.placeholder.style != nil {
		p := c.placeholder
		p.cb = n
		layout_box(p, cw, NAN(), cw, NAN())
		place(p, n, x, inner.y)
	}
	inner.base_last = is_nan(inner.base_first) ? font_for(n.doc, n.style).ascent + (line - font_for(n.doc, n.style).ascent - font_for(n.doc, n.style).descent) / 2 : inner.base_first
	if !c.multiline {
		n.base_first = inner.y + inner.base_last
		n.base_last = n.base_first
	}
	return h
}

// Size of the text for scrolling.
@(private)
control_scroll_size :: proc(n: ^Node) -> (w, h: f64) {
	c := n.rare.control
	if !is_text(c) || .Laid_Out not_in c.inner.flags do return 0, 0
	r := inner_run(c)
	if r != nil do for l in r.lines do w = max(w, l.w)
	h = c.inner.h
	if c.multiline && len(c.value) > 0 && c.value[len(c.value) - 1] == '\n' do h = max(h, caret_box(n, len(c.value)).y + line_height_px(n.doc, n.style))
	return w + n.pad[1] + n.pad[3] + 1, c.multiline ? h + n.pad[0] + n.pad[2] : 0
}

@(private = "file")
reveal_caret :: proc(n: ^Node) {
	c := n.rare.control
	c.reveal = false
	b := caret_box(n, c.backward ? c.start : c.end)
	vw, vh := n.w - hpb(n) - n.bar_w, n.h - vpb(n) - n.bar_h
	mx, my := scroll_range(n)
	x, y := n.scroll_x, n.scroll_y
	if b.x < x do x = b.x
	else if b.x + 1 > x + vw do x = b.x + 1 - vw
	if c.multiline {
		if b.y < y do y = b.y
		else if b.y + b.h > y + vh do y = b.y + b.h - vh
	}
	x, y = clamp(x, 0, max(mx, 0)), c.multiline ? clamp(y, 0, max(my, 0)) : 0
	if x != n.scroll_x || y != n.scroll_y {
		n.scroll_x, n.scroll_y = x, y
		touch_geometry(n)
		queue_event(n, .Scroll)
	}
}

@(private)
control_paint :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	c := n.rare.control
	d := p.doc
	s := n.style
	if c.kind == .Checkbox || c.kind == .Radio {
		paint_check(p, n, x, y)
		return
	}
	if !is_text(c) || .Laid_Out not_in c.inner.flags do return
	if c.reveal && d.focus == n do reveal_caret(n)
	clip := gfx.Rect{f32(x + n.bord[3] + n.pad[3] - 1), f32(y + n.bord[0]), f32(n.w - hpb(n) - n.bar_w + 2), f32(n.h - n.bord[0] - n.bord[2] - n.bar_h)}
	append(p.out, gfx.Cmd_Push_Clip{clip, {}})
	defer append(p.out, gfx.Cmd_Pop_Clip{})
	ix, iy := x + c.inner.x - n.scroll_x, y + c.inner.y - n.scroll_y
	focused := d.focus == n && d.window_focused
	if len(c.value) == 0 && c.placeholder.style != nil && len(c.placeholder.first.text) > 0 && .Laid_Out in c.placeholder.flags {
		if c.placeholder.style.opacity < 1 do append(p.out, gfx.Cmd_Push_Opacity{c.placeholder.style.opacity})
		paint_flow(p, c.placeholder, x + c.placeholder.x, y + c.placeholder.y)
		if c.placeholder.style.opacity < 1 do append(p.out, gfx.Cmd_Pop_Opacity{})
	}
	r := inner_run(c)
	sel := pseudo_style(n, .Selection)
	if c.start != c.end && (focused || sel != nil) && r != nil {
		color := sel != nil ? sel.bg_color : default_selection_color(d, focused)
		boxes := make([dynamic]Box, 0, 8, context.temp_allocator)
		for &f in r.frags do if f.kind == .Text {
			it := &r.items[f.item]
			if it.kind == .Text {
				a, b := item_unit(it, c.start), item_unit(it, c.end)
				if a < b do frag_ranges(&f, a, b, &boxes)
			} else if c.start <= int(it.start) && c.end > int(it.start) do append(&boxes, Box{f.x, f.y, max(f.w, it.kind == .Newline ? 4 : 0), f.h})
		}
		for b in boxes do append(p.out, gfx.Cmd_Rect{rect = {f32(ix + b.x), f32(iy + b.y), f32(b.w), f32(b.h)}, fill = color})
	}
	paint_flow(p, c.inner, ix, iy)
	if c.comp_len > 0 && r != nil {
		boxes := make([dynamic]Box, 0, 2, context.temp_allocator)
		for &f in r.frags do if f.kind == .Text && r.items[f.item].kind == .Text {
			it := &r.items[f.item]
			a, b := item_unit(it, c.comp_start), item_unit(it, c.comp_start + c.comp_len)
			if a < b do frag_ranges(&f, a, b, &boxes)
		}
		for b in boxes do append(p.out, gfx.Cmd_Line{{f32(ix + b.x), f32(iy + b.y + b.h - 1)}, {f32(ix + b.x + b.w), f32(iy + b.y + b.h - 1)}, 1, s.color, .Solid})
	}
	if focused && c.caret_on && c.start == c.end {
		b := caret_box(n, c.start)
		color := s.caret_color.kind == .Color ? s.caret_color.color : s.color
		append(p.out, gfx.Cmd_Rect{rect = {f32(ix + b.x), f32(iy + b.y), 1, f32(b.h)}, fill = color})
	}
}

@(private = "file")
paint_check :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	s := n.style
	if s.appearance_none do return
	c := n.rare.control
	on := .Checked in n.state
	w, h := f32(n.w), f32(n.h)
	r := c.kind == .Radio ? w / 2 : 2.5
	dark := scheme_is_dark(p.doc, s)
	accent := gfx.Color{0, 0.478, 1, 1}
	edge := dark ? gfx.Color{1, 1, 1, 0.45} : gfx.Color{0, 0, 0, 0.45}
	if on do edge = accent
	alpha: f32 = .Disabled in n.state ? 0.5 : 1
	fill := on ? accent : dark ? gfx.Color{1, 1, 1, 0.08} : gfx.Color{1, 1, 1, 1}
	fill.a *= alpha
	edge.a *= alpha
	append(p.out, gfx.Cmd_Rect{rect = {f32(x), f32(y), w, h}, radii = {r, r, r, r}, fill = fill, border_widths = {1, 1, 1, 1}, border_colors = {edge, edge, edge, edge}})
	if !on do return
	if c.kind == .Radio {
		q := w * 0.2
		append(p.out, gfx.Cmd_Rect{rect = {f32(x) + w / 2 - q, f32(y) + h / 2 - q, 2 * q, 2 * q}, radii = {q, q, q, q}, fill = {1, 1, 1, alpha}})
		return
	}
	pts := paint_alloc(p, gfx.Vec2, 6)
	for q, i in ([6]gfx.Vec2{{0.2, 0.52}, {0.3, 0.42}, {0.43, 0.56}, {0.71, 0.24}, {0.81, 0.34}, {0.43, 0.77}}) do pts[i] = {f32(x) + q.x * w, f32(y) + q.y * h}
	append(p.out, gfx.Cmd_Path{points = pts, color = {1, 1, 1, alpha}})
}
