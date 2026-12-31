// The document selection, ::selection, and the custom highlight registry (CSS.highlights).
package dom

import "core:slice"
import "hc:gfx"

@(private)
Text_Mark :: struct { a, b: int, style: ^Style, has_color: bool }

@(private)
Selection :: struct {
	anchor, focus: Position_In_Tree,
	unit:          Range, // what a double or triple click selected first
	granularity:   int,
	marks:         map[^Node][dynamic]Text_Mark, // painted ranges per text node, rebuilt for every painted frame
	marks_version: u64,
	marks_dirty:   bool,
	fallback:      ^Style, // for ::selection without a rule
}

@(private)
Highlight :: struct { name: Atom, ranges: []Range, priority: int }

@(private)
selection_free :: proc(d: ^Document) {
	for _, l in d.selection.marks do delete(l)
	delete(d.selection.marks)
	style_release(d, d.selection.fallback)
}

@(private)
default_selection_color :: proc(d: ^Document, focused: bool) -> gfx.Color {
	if !focused do return d.dark ? {0.5, 0.5, 0.5, 0.35} : {0.6, 0.6, 0.6, 0.45}
	return d.dark ? {0.25, 0.44, 0.73, 0.7} : {0.70, 0.84, 1, 1}
}

can_select :: proc(el: ^Element) -> bool {
	return el != nil && el.style != nil && el.style.user_select != .None
}

// ---- document selection ----

@(private = "file")
selection_moved :: proc(d: ^Document) {
	s := &d.selection
	s.marks_dirty = true
	d.paint_dirty = true
	request_frame(d)
	queue_event(d.root, .Selection_Change)
}

// The selection in document order; nodes are nil when there is none.
selection_range :: proc(d: ^Document) -> Range {
	s := &d.selection
	if s.anchor.node == nil do return {}
	if tree_pos_compare(s.anchor, s.focus) <= 0 do return {s.anchor, s.focus}
	return {s.focus, s.anchor}
}

selection_is_collapsed :: proc(d: ^Document) -> bool {return d.selection.anchor == d.selection.focus}

// getSelection().toString()
selection_text :: proc(d: ^Document, allocator := context.allocator) -> string16 {return range_text(selection_range(d), allocator)}

// getSelection().setBaseAndExtent(...). The anchor and focus are d.selection.anchor and d.selection.focus.
selection_set :: proc(d: ^Document, anchor, focus: Position_In_Tree) {
	if d.selection.anchor == anchor && d.selection.focus == focus do return
	d.selection.anchor, d.selection.focus = anchor, focus
	selection_moved(d)
}

// getSelection().removeAllRanges()
selection_clear :: proc(d: ^Document) {
	if d.selection.anchor.node != nil do selection_set(d, {}, {})
}

@(private)
selection_select_all :: proc(d: ^Document, target: ^Node) {
	top := target
	for p := target; p != nil; p = p.parent do if p.kind == .Element && (p.style == nil || p.style.user_select == .Contain || is_content_editable(p)) do top = p
	first, last: ^Node
	for n := top; n != nil; n = next_node(n, top) do if n.kind == .Text && n.ifc != nil && can_select(flat_parent(n)) {
		if first == nil do first = n
		last = n
	}
	if first != nil do selection_set(d, {first, 0}, {last, len(last.text)})
}

// A node leaves the tree: the selection must not refer to it any longer.
@(private)
selection_node_removed :: proc(d: ^Document, n: ^Node) {
	s := &d.selection
	if s.anchor.node == nil do return
	if contains_composed(n, s.anchor.node) || contains_composed(n, s.focus.node) {
		s.anchor, s.focus, s.unit = {}, {}, {}
		selection_moved(d)
	}
}

@(private)
selection_text_changed :: proc(n: ^Node) {
	d := n.doc
	s := &d.selection
	fix :: proc(p: ^Position_In_Tree, n: ^Node) {if p.node == n do p.offset = min(p.offset, len(n.text))}
	fix(&s.anchor, n)
	fix(&s.focus, n)
	fix(&s.unit.start, n)
	fix(&s.unit.end, n)
	for h in d.highlights do for &r in h.ranges {
		fix(&r.start, n)
		fix(&r.end, n)
	}
}

@(private = "file")
expand :: proc(p: Position_In_Tree, granularity: int) -> Range {
	if p.node.kind != .Text || granularity < 2 do return {p, p}
	if granularity == 2 {
		a, b := word_around(p.node.text, p.offset)
		return {{p.node, a}, {p.node, b}}
	}
	// Paragraph: all text of the same block.
	first, last := p.node, p.node
	if r := p.node.ifc; r != nil do for it in r.items do if it.node.kind == .Text {
		if compare_position(it.node, first) < 0 do first = it.node
		if compare_position(it.node, last) > 0 do last = it.node
	}
	return {{first, 0}, {last, len(last.text)}}
}

// Starts a mouse selection. False when the text cannot be selected.
@(private)
selection_press :: proc(d: ^Document, el: ^Element, x, y: f64, clicks: int, shift: bool) -> bool {
	s := &d.selection
	if !can_select(el) {
		return false
	}
	pos, ok := caret_position_from_point(d, x, y)
	if !ok || !can_select(pos.node.kind == .Text ? flat_parent(pos.node) : pos.node) {
		if !shift do selection_clear(d)
		return false
	}
	if shift && s.anchor.node != nil {
		selection_set(d, s.anchor, pos)
		s.unit, s.granularity = {s.anchor, s.anchor}, 1
		return true
	}
	s.granularity = clicks <= 0 ? 1 : (clicks - 1) % 3 + 1
	s.unit = expand(pos, s.granularity)
	selection_set(d, s.unit.start, s.unit.end)
	return true
}

@(private)
selection_drag :: proc(d: ^Document, x, y: f64) {
	s := &d.selection
	if s.unit.start.node == nil do return
	pos, ok := caret_position_from_point(d, clamp(x, 0, d.width - 1), clamp(y, 0, d.height - 1))
	if !ok || !can_select(pos.node.kind == .Text ? flat_parent(pos.node) : pos.node) do return
	u := expand(pos, s.granularity)
	if tree_pos_compare(u.start, s.unit.start) < 0 do selection_set(d, s.unit.end, u.start)
	else do selection_set(d, s.unit.start, tree_pos_compare(u.end, s.unit.end) > 0 ? u.end : s.unit.end)
}

@(private)
selection_release :: proc(d: ^Document) {
	if selection_is_collapsed(d) && !is_content_editable(d.focus) do selection_clear(d)
}

// ---- highlights ----

// CSS.highlights.set(name, new Highlight(...ranges)). Painted with ::highlight(name). The ranges are copied.
highlight_set :: proc(d: ^Document, name: string, ranges: []Range, priority := 0) {
	a := atom(name)
	copied := slice.clone(ranges, d.allocator)
	found := false
	for &h in d.highlights do if h.name == a {
		delete(h.ranges, d.allocator)
		h.ranges, h.priority = copied, priority
		found = true
		break
	}
	if !found do append(&d.highlights, Highlight{a, copied, priority})
	slice.stable_sort_by(d.highlights[:], proc(x, y: Highlight) -> bool {return x.priority < y.priority})
	d.selection.marks_dirty = true
	d.paint_dirty = true
	request_frame(d)
}

// CSS.highlights.delete(name)
highlight_delete :: proc(d: ^Document, name: string) {
	a := atom(name)
	for h, i in d.highlights do if h.name == a {
		delete(h.ranges, d.allocator)
		ordered_remove(&d.highlights, i)
		d.selection.marks_dirty = true
		d.paint_dirty = true
		request_frame(d)
		return
	}
}

// Drops ranges that refer to a dying node.
@(private)
highlights_forget :: proc(d: ^Document, n: ^Node) {
	for &h in d.highlights do for &r in h.ranges do if r.start.node == n || r.end.node == n do r = {}
}

@(private = "file")
highlight_style :: proc(n: ^Node, name: Atom) -> ^Style {
	for p := flat_parent(n); p != nil; p = flat_parent(p) do if p.rare != nil {
		for h in p.rare.highlights do if h.name == name do return h.style
	}
	return nil
}

@(private = "file")
selection_style :: proc(d: ^Document, n: ^Node) -> ^Style {
	for p := flat_parent(n); p != nil; p = flat_parent(p) do if s := pseudo_style(p, .Selection); s != nil do return s
	s := &d.selection
	if s.fallback == nil do s.fallback = style_new(d, &initial_style)
	s.fallback.bg_color = default_selection_color(d, d.window_focused)
	return s.fallback
}

// Rebuilds the marks before painting: style pointers are only valid until the next style change.
@(private)
marks_update :: proc(d: ^Document) {
	s := &d.selection
	if !s.marks_dirty && len(s.marks) == 0 && len(d.highlights) == 0 && s.anchor.node == nil do return
	if s.marks_dirty {
		s.marks_version += 1
		for n in s.marks do if .Destroyed not_in n.flags do for p := n; p != nil; p = flat_parent(p) do p.flags -= {.Chunk_Valid}
	}
	for _, l in s.marks do delete(l)
	clear(&s.marks)
	add :: proc(d: ^Document, n: ^Node, a, b: int, st: ^Style, dirty: bool) {
		if st == nil || a >= b do return
		s := &d.selection
		if n not_in s.marks do s.marks[n] = make([dynamic]Text_Mark, 0, 2, d.allocator)
		append(&s.marks[n], Text_Mark{a, b, st, .Color in declared_colors(st)})
		if dirty do for p := n; p != nil; p = flat_parent(p) do p.flags -= {.Chunk_Valid}
	}
	over :: proc(d: ^Document, r: Range, name: Atom, dirty: bool) {
		if r.start.node == nil || r.end.node == nil do return
		style_for :: proc(d: ^Document, n: ^Node, name: Atom) -> ^Style {return name == 0 ? selection_style(d, n) : highlight_style(n, name)}
		if r.start.node == r.end.node && r.start.node.kind == .Text {
			add(d, r.start.node, r.start.offset, r.end.offset, style_for(d, r.start.node, name), dirty)
			return
		}
		top := r.start.node
		for top != nil && !contains(top, r.end.node) do top = top.parent
		for n := top; n != nil; n = next_node(n, top) do if n.kind == .Text {
			a, b := 0, len(n.text)
			if n == r.start.node do a = r.start.offset
			else if tree_pos_compare({n, 0}, r.start) < 0 do continue
			if n == r.end.node do b = r.end.offset
			else if tree_pos_compare({n, 0}, r.end) > 0 do break
			if name == 0 && !can_select(flat_parent(n)) do continue
			add(d, n, a, b, style_for(d, n, name), dirty)
		}
	}
	for h in d.highlights do for r in h.ranges do over(d, r, h.name, s.marks_dirty)
	if !selection_is_collapsed(d) do over(d, selection_range(d), 0, s.marks_dirty)
	s.marks_dirty = false
}

@(private = "file")
Declared :: enum { Color }
@(private = "file")
declared_colors :: proc(s: ^Style) -> bit_set[Declared] {
	if s.matches == nil do return {}
	for m in s.matches.items do for decl in m.entry.rule.decls do if decl.prop == .Color do return {.Color}
	return {}
}

// Whether any mark lies inside `n`.
@(private)
has_marks :: proc(d: ^Document, n: ^Node) -> bool {
	for t in d.selection.marks do if contains_composed(n, t) do return true
	return false
}
