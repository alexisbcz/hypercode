// Text fields in the accessibility tree: <input>, <textarea>, and elements that show a text of their own (editor, terminal).
package dom

import "base:runtime"
import "core:slice"
import "hc:gfx"

// The text behind an element that draws it itself. Offsets are UTF-16 units of the whole text; lines are those on the screen, from 0, and the
// range of a line includes its line break. Boxes and points are in viewport coordinates. Only called when a client asks.
// `frame`, `select` and `replace` may be nil.
Accessible_Text :: struct {
	data:      rawptr,
	frame:     proc(data: rawptr) -> Box, // where the text is, if that is not the box of the element
	info:      proc(data: rawptr) -> gfx.Accessible_Text_Info,
	slice:     proc(data: rawptr, start, end: int, allocator: runtime.Allocator) -> string16,
	line_at:   proc(data: rawptr, offset: int) -> int,
	line:      proc(data: rawptr, line: int) -> (start, end: int, ok: bool),
	bounds:    proc(data: rawptr, start, end: int) -> (Box, bool), // of the part on the screen
	offset_at: proc(data: rawptr, x, y: f64) -> (int, bool),
	select:    proc(data: rawptr, start, end: int),
	replace:   proc(data: rawptr, text: string16, all: bool), // the selection, or everything
}

@(private = "file")
KEY :: "accessible-text"

// `text` is borrowed until nil takes it away, which has to happen before the element is destroyed. Report changes with accessible_changed.
set_accessible_text :: proc(el: ^Element, text: ^Accessible_Text) {
	set_data(el, KEY, text)
	if accessible_texts.allocator.procedure == nil do accessible_texts.allocator = heap()
	i, known := slice.linear_search(accessible_texts[:], el)
	if text != nil && !known do append(&accessible_texts, el)
	if text == nil && known do unordered_remove(&accessible_texts, i)
}

@(private)
accessible_texts: [dynamic]^Element

@(private)
accessible_text_of :: proc(el: ^Element) -> ^Accessible_Text {
	if el.rare == nil || len(el.rare.data) == 0 do return nil
	return (^Accessible_Text)(get_data(el, KEY))
}

@(private = "file")
field :: proc(d: ^Document, id: Accessible_Id) -> (n: ^Node, t: ^Accessible_Text, c: ^Text_Control) {
	n = node_of(d, id)
	if n == nil || !takes_text(n) do return nil, nil, nil
	t = accessible_text_of(n)
	if t == nil do c = n.rare.control
	return
}

@(private)
text_info :: proc(data: rawptr, id: Accessible_Id) -> gfx.Accessible_Text_Info {
	d := asked(data)
	defer answered(d)
	n, t, c := field(d, id)
	if n == nil do return {}
	if t != nil do return t.info(t.data)
	return {length = len(c.value), start = c.start, end = c.end, backward = c.backward, visible_end = len(c.value)}
}

@(private)
text_slice :: proc(data: rawptr, id: Accessible_Id, start, end: int, allocator := context.temp_allocator) -> string16 {
	d := asked(data)
	defer answered(d)
	n, t, c := field(d, id)
	if n == nil do return {}
	if t != nil {
		length := t.info(t.data).length
		a := clamp(start, 0, length)
		return t.slice(t.data, a, clamp(end, a, length), allocator)
	}
	a := clamp(start, 0, len(c.value))
	units := slice.clone(c.value[a:clamp(end, a, len(c.value))], allocator)
	if c.kind == .Password do for &u in units do u = 0x2022
	return string16(units)
}

// The lines of a control, from the top.
@(private = "file")
control_line :: proc(n: ^Node, line: int) -> (start, end: int, ok: bool) {
	c := n.rare.control
	if !c.multiline do return 0, len(c.value), line == 0
	at := 0
	for i := 0; ; i += 1 {
		_, b := control_line_range(n, at)
		has_break := b < len(c.value) && c.value[b] == '\n'
		if has_break do b += 1
		if i == line do return at, b, true
		if b >= len(c.value) && !has_break || b <= at do return 0, 0, false
		at = b
	}
}

@(private)
text_line_at :: proc(data: rawptr, id: Accessible_Id, offset: int) -> int {
	d := asked(data)
	defer answered(d)
	n, t, c := field(d, id)
	if n == nil do return 0
	if t != nil do return t.line_at(t.data, clamp(offset, 0, t.info(t.data).length))
	last := 0
	for line := 0; ; line += 1 {
		a, b, ok := control_line(n, line)
		if !ok do return last
		last = line
		if offset >= a && offset < b || b >= len(c.value) && (b == a || c.value[b - 1] != '\n') do return line
	}
}

@(private)
text_line :: proc(data: rawptr, id: Accessible_Id, line: int) -> (start, end: int, ok: bool) {
	d := asked(data)
	defer answered(d)
	n, t, _ := field(d, id)
	if n == nil || line < 0 do return
	if t != nil do return t.line(t.data, line)
	return control_line(n, line)
}

@(private)
text_bounds :: proc(data: rawptr, id: Accessible_Id, start, end: int) -> (r: gfx.Rect, ok: bool) {
	d := asked(data)
	defer answered(d)
	n, t, c := field(d, id)
	if n == nil do return
	box: Box
	if t != nil {
		box = t.bounds(t.data, start, end) or_return
	} else {
		a := clamp(start, 0, len(c.value))
		b := clamp(end, a, len(c.value))
		p, q := control_caret_box(n, a), control_caret_box(n, b)
		if p.y == q.y do box = {p.x, p.y, max(q.x - p.x, 1), p.h}
		else {
			whole := get_bounding_client_rect(n)
			box = {whole.x, p.y, whole.w, q.y + q.h - p.y}
		}
	}
	return to_window(d, box), true
}

@(private)
text_offset_at :: proc(data: rawptr, id: Accessible_Id, pos: gfx.Vec2) -> (offset: int, ok: bool) {
	d := asked(data)
	defer answered(d)
	n, t, _ := field(d, id)
	if n == nil do return
	z := zoom_of(d)
	x, y := f64(pos.x) / z, f64(pos.y) / z
	if t != nil do return t.offset_at(t.data, x, y)
	return control_offset_at(n, x, y), true
}

@(private)
text_select :: proc(data: rawptr, id: Accessible_Id, start, end: int) -> bool {
	d := asked(data)
	defer answered(d)
	n, t, _ := field(d, id)
	if n == nil || start < 0 || end < start do return false
	if t != nil {
		if t.select == nil do return false
		length := t.info(t.data).length
		t.select(t.data, min(start, length), min(end, length))
	} else do control_select(n, start, end)
	checkpoint(d)
	return true
}

@(private)
text_replace :: proc(data: rawptr, id: Accessible_Id, text: string16, all: bool) -> bool {
	d := asked(data)
	defer answered(d)
	n, t, c := field(d, id)
	if n == nil || .Disabled in n.state do return false
	if t != nil {
		if t.replace == nil do return false
		t.replace(t.data, text, all)
	} else {
		if c.read_only do return false
		if all do control_select_all(n)
		if len(text) > 0 do insert_text_event(n, text, "insertReplacementText")
		else do control_delete_selection(n, "deleteContentBackward")
	}
	checkpoint(d)
	return true
}
