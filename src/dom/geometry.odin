// Positions, transforms, scrolling and text ranges: offset*, client*, scroll*, getBoundingClientRect, getClientRects,
// caretPositionFromPoint.
package dom

import "core:math"

Matrix :: [6]f64 // a b c d tx ty
IDENTITY :: Matrix{1, 0, 0, 1, 0, 0}

matrix_mul :: proc(a, b: Matrix) -> Matrix { // applies b first
	return {
		a[0] * b[0] + a[2] * b[1], a[1] * b[0] + a[3] * b[1], a[0] * b[2] + a[2] * b[3], a[1] * b[2] + a[3] * b[3],
		a[0] * b[4] + a[2] * b[5] + a[4], a[1] * b[4] + a[3] * b[5] + a[5],
	}
}
matrix_apply :: proc(m: Matrix, x, y: f64) -> (f64, f64) {return m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]}
matrix_invert :: proc(m: Matrix) -> (r: Matrix, ok: bool) {
	det := m[0] * m[3] - m[1] * m[2]
	if abs(det) < 1e-12 do return
	r = {m[3] / det, -m[1] / det, -m[2] / det, m[0] / det, 0, 0}
	r[4] = -(r[0] * m[4] + r[2] * m[5])
	r[5] = -(r[1] * m[4] + r[3] * m[5])
	return r, true
}
matrix_box :: proc(m: Matrix, b: Box) -> Box {
	if m[0] == 1 && m[1] == 0 && m[2] == 0 && m[3] == 1 do return {b.x + m[4], b.y + m[5], b.w, b.h}
	x0, y0, x1, y1 := math.INF_F64, math.INF_F64, -math.INF_F64, -math.INF_F64
	for c in ([4][2]f64{{b.x, b.y}, {b.x + b.w, b.y}, {b.x, b.y + b.h}, {b.x + b.w, b.y + b.h}}) {
		x, y := matrix_apply(m, c[0], c[1])
		x0, y0, x1, y1 = min(x0, x), min(y0, y), max(x1, x), max(y1, y)
	}
	return {x0, y0, x1 - x0, y1 - y0}
}

// ---- transforms ----

@(private)
has_transform :: proc(s: ^Style) -> bool {
	return s.transform.n > 0 || s.rotate != 0 || s.scale != {1, 1} || s.translate[0] != px(0) || s.translate[1] != px(0)
}

// Transform of a box of size w x h around its origin, without its position.
@(private)
transform_matrix :: proc(s: ^Style, w, h: f64) -> Matrix {
	ox, oy := len_resolve(s.origin[0], w), len_resolve(s.origin[1], h)
	m := Matrix{1, 0, 0, 1, ox + len_resolve(s.translate[0], w), oy + len_resolve(s.translate[1], h)}
	if s.rotate != 0 {
		c, n := math.cos(f64(s.rotate)), math.sin(f64(s.rotate))
		m = matrix_mul(m, {c, n, -n, c, 0, 0})
	}
	if s.scale != {1, 1} do m = matrix_mul(m, {f64(s.scale[0]), 0, 0, f64(s.scale[1]), 0, 0})
	for i in 0 ..< int(s.transform.n) {
		op := s.transform.ops[i]
		v := op.v
		switch op.kind {
		case .Translate: m = matrix_mul(m, {1, 0, 0, 1, f64(v[0]) + f64(op.pct[0]) * w, f64(v[1]) + f64(op.pct[1]) * h})
		case .Scale: m = matrix_mul(m, {f64(v[0]), 0, 0, f64(v[1]), 0, 0})
		case .Rotate:
			c, n := math.cos(f64(v[0])), math.sin(f64(v[0]))
			m = matrix_mul(m, {c, n, -n, c, 0, 0})
		case .Skew: m = matrix_mul(m, {1, math.tan(f64(v[1])), math.tan(f64(v[0])), 1, 0, 0})
		case .Matrix: m = matrix_mul(m, {f64(v[0]), f64(v[1]), f64(v[2]), f64(v[3]), f64(v[4]), f64(v[5])})
		}
	}
	return matrix_mul(m, {1, 0, 0, 1, -ox, -oy})
}

// ---- positions ----

// Shift of relative and sticky boxes from their place in flow.
@(private)
flow_shift :: proc(n: ^Node) -> (dx, dy: f64) {
	s := n.style
	if n.kind != .Element || s == nil do return
	#partial switch s.position {
	case .Relative:
		w, h := n.doc.width, NAN()
		if n.cb != nil {
			w = n.cb.w - hpb(n.cb)
			if !is_nan(n.cb.laid.h) do h = n.cb.h - vpb(n.cb)
		}
		use :: proc(l: Length, basis: f64) -> bool {return len_definite(l) && !(len_has_pct(l) && is_nan(basis))}
		if use(s.inset[3], w) do dx = len_resolve(s.inset[3], w)
		else if use(s.inset[1], w) do dx = -len_resolve(s.inset[1], w)
		if use(s.inset[0], h) do dy = len_resolve(s.inset[0], h)
		else if use(s.inset[2], h) do dy = -len_resolve(s.inset[2], h)
	case .Sticky: return sticky_shift(n)
	}
	return
}

@(private = "file")
scroll_parent :: proc(n: ^Node) -> ^Node {
	for p := n.cb; p != nil; p = p.cb do if p.kind == .Document || is_scroller(p.style) do return p
	return n.doc.root
}

@(private = "file")
sticky_shift :: proc(n: ^Node) -> (dx, dy: f64) {
	cb := n.cb
	if cb == nil do return
	s := n.style
	sp := scroll_parent(n)
	// Position inside the scrollport.
	x, y := n.x, n.y
	cx, cy := 0.0, 0.0 // containing block inside the scrollport
	for p := cb; p != nil && p != sp; p = p.cb {
		ox, oy := box_pos(p)
		cx += ox
		cy += oy
	}
	cx -= sp.scroll_x
	cy -= sp.scroll_y
	if cb != sp {
		// `cx` already contains the scroll offset through box_pos of the outermost box.
		cx += sp.scroll_x
		cy += sp.scroll_y
	}
	x += cx
	y += cy
	port_w, port_h := sp.w - sp.bord[1] - sp.bord[3] - sp.bar_w, sp.h - sp.bord[0] - sp.bord[2] - sp.bar_h
	top, left := sp.bord[0], sp.bord[3]
	// Room the box may move in: the content box of the containing block (all of the content for the scroller itself).
	ce := content_extent(cb)
	lim_t, lim_l := cb.bord[0] + cb.pad[0], cb.bord[3] + cb.pad[3]
	lim_b, lim_r := cb.h - cb.bord[2] - cb.pad[2], cb.w - cb.bord[1] - cb.pad[1]
	if is_scroller(cb.style) {
		lim_b = max(lim_b, ce.y + ce.h - cb.pad[2])
		lim_r = max(lim_r, ce.x + ce.w - cb.pad[1])
	}
	if len_definite(s.inset[2]) {
		edge := top + port_h - len_resolve(s.inset[2], port_h)
		if y + n.h + n.mar[2] > edge do dy = max(edge - (y + n.h + n.mar[2]), min(0, lim_t + n.mar[0] - n.y))
	}
	if len_definite(s.inset[0]) {
		edge := top + len_resolve(s.inset[0], port_h)
		if y + dy < edge do dy = min(edge - y, max(0, lim_b - n.mar[2] - n.h - n.y))
	}
	if len_definite(s.inset[1]) {
		edge := left + port_w - len_resolve(s.inset[1], port_w)
		if x + n.w + n.mar[1] > edge do dx = max(edge - (x + n.w + n.mar[1]), min(0, lim_l + n.mar[3] - n.x))
	}
	if len_definite(s.inset[3]) {
		edge := left + len_resolve(s.inset[3], port_w)
		if x + dx < edge do dx = min(edge - x, max(0, lim_r - n.mar[1] - n.w - n.x))
	}
	return
}

// Border-box position relative to the border box of n.cb, scrolling and relative/sticky offsets included; no transforms.
@(private)
box_pos :: proc(n: ^Node) -> (x, y: f64) {
	x, y = n.x, n.y
	if n.cb == nil do return
	x -= n.cb.scroll_x
	y -= n.cb.scroll_y
	if n.kind == .Element && n.style != nil && (n.style.position == .Relative || n.style.position == .Sticky) {
		dx, dy := flow_shift(n)
		x += dx
		y += dy
	}
	// Relatively positioned inline ancestors move their content.
	if n.ifc != nil || n.kind == .Text do for p := flat_parent(n); p != nil && p != n.cb; p = flat_parent(p) {
		if p.style != nil && p.style.position == .Relative {
			dx, dy := flow_shift(p)
			x += dx
			y += dy
		}
	}
	return
}

// Maps local border-box coordinates of `n` to viewport coordinates.
@(private)
viewport_matrix :: proc(n: ^Node) -> Matrix {
	m := IDENTITY
	for p := n; p != nil && p.kind != .Document; p = p.cb {
		x, y := box_pos(p)
		if p.kind == .Element && p.style != nil && has_transform(p.style) && p.style.display != .Inline {
			m = matrix_mul(matrix_mul({1, 0, 0, 1, x, y}, transform_matrix(p.style, p.w, p.h)), m)
		} else {
			m[4] += x
			m[5] += y
		}
	}
	return m
}

// Position or paint area of `n` changed. Invalidates what its ancestors derived from it.
@(private)
touch_geometry :: proc(n: ^Node) {
	n.doc.geometry_version += 1
	for p := n; p != nil; p = flat_parent(p) do p.flags -= {.Overflow_Valid, .Bounds_Valid, .Chunk_Valid}
	n.doc.paint_dirty = true
}

// Moved without layout: transform, relative offset, scrolling.
@(private)
mark_moved :: proc(n: ^Node) {
	touch_geometry(n)
	request_frame(n.doc)
}

// Content including overflow, relative to the border box, before scrolling.
@(private)
content_extent :: proc(n: ^Node) -> Box {
	if .Overflow_Valid in n.flags do return n.overflow
	n.flags += {.Overflow_Valid}
	x1, y1 := n.bord[3], n.bord[0]
	x0, y0 := x1, y1
	grow :: proc(x0, y0, x1, y1: ^f64, b: Box) {
		if b.w <= 0 && b.h <= 0 do return
		x0^, y0^ = min(x0^, b.x), min(y0^, b.y)
		x1^, y1^ = max(x1^, b.x + b.w), max(y1^, b.y + b.h)
	}
	child :: proc(c: ^Node) -> Box {
		x, y := c.x, c.y
		if c.style.position == .Relative {
			dx, dy := flow_shift(c)
			x += dx
			y += dy
		}
		b := Box{0, 0, c.w, c.h}
		if !clips(c.style) && c.kind == .Element && !is_replaced(c) {
			e := content_extent(c)
			b = {min(b.x, e.x), min(b.y, e.y), 0, 0}
			b.w = max(c.w, e.x + e.w) - b.x
			b.h = max(c.h, e.y + e.h) - b.y
		}
		if has_transform(c.style) do b = matrix_box(transform_matrix(c.style, c.w, c.h), b)
		b.x += x
		b.y += y
		return b
	}
	for r in n.segs {
		for l in r.lines do grow(&x0, &y0, &x1, &y1, {l.x, l.y, l.w + n.pad[1], l.h + n.pad[2]})
		for f in r.frags do if f.kind == .Atomic do grow(&x0, &y0, &x1, &y1, child(f.node))
	}
	for c in children_of(n) {
		if c.kind != .Element || is_abs(c.style) || c.cb != n || .Laid_Out not_in c.flags do continue
		if c.ifc != nil && c.ifc.owner == n && c.style.float == .None do continue
		grow(&x0, &y0, &x1, &y1, {c.x - c.mar[3], c.y - c.mar[0], c.w + c.mar[1] + c.mar[3] + n.pad[1], c.h + c.mar[0] + max(0, c.mar[2]) + n.pad[2]})
		grow(&x0, &y0, &x1, &y1, child(c))
	}
	for c in n.abs do if c.cb == n && c.style != nil && c.style.position != .Fixed && .Laid_Out in c.flags do grow(&x0, &y0, &x1, &y1, child(c))
	if n.rare != nil && n.rare.control != nil {
		w, h := control_scroll_size(n)
		grow(&x0, &y0, &x1, &y1, {n.bord[3], n.bord[0], w, h})
	}
	n.overflow = {x0, y0, x1 - x0, y1 - y0}
	return n.overflow
}

// Scrollable size relative to the padding box.
@(private)
overflow_box :: proc(n: ^Node) -> Box {
	e := content_extent(n)
	return {0, 0, max(0, e.x + e.w - n.bord[3]), max(0, e.y + e.h - n.bord[0])}
}

// ---- public metrics ----

@(private = "file")
ready :: proc(el: ^Element) -> bool {
	layout_flush(el.doc)
	return .Laid_Out in el.flags && el.style != nil && el.style.display != .None && is_rendered(el)
}

// Whether the element has a box (offsetParent !== null || getClientRects().length > 0).
has_box :: proc(el: ^Element) -> bool {return ready(el)}

offset_width :: proc(el: ^Element) -> f64 {return ready(el) ? math.round(el.w) : 0}
offset_height :: proc(el: ^Element) -> f64 {return ready(el) ? math.round(el.h) : 0}

// Nearest positioned ancestor, or the body.
offset_parent :: proc(el: ^Element) -> ^Element {
	if !ready(el) || el.style.position == .Fixed do return nil
	for p := flat_parent(el); p != nil && p.kind == .Element; p = flat_parent(p) {
		if p.style.position != .Static || has_transform(p.style) || p == el.doc.body do return p
		tag := atom_string(p.tag)
		if el.style.position == .Static && (tag == "td" || tag == "th" || tag == "table") do return p
	}
	return nil
}

@(private = "file")
offsets :: proc(el: ^Element) -> (x, y: f64) {
	if !ready(el) do return
	op := offset_parent(el)
	for p := el; p != nil && p != op && p.kind != .Document; p = p.cb {
		dx, dy := box_pos(p)
		x += dx
		y += dy
		// Scrolling of the offset parent itself does not count.
		if p.cb != nil {
			x += p.cb.scroll_x
			y += p.cb.scroll_y
			if p.cb != op && p.cb.kind != .Document {
				x -= p.cb.scroll_x
				y -= p.cb.scroll_y
			}
		}
	}
	if op != nil && op != el.doc.body {
		x -= op.bord[3]
		y -= op.bord[0]
	}
	return
}
offset_left :: proc(el: ^Element) -> f64 {
	x, _ := offsets(el)
	return math.round(x)
}
offset_top :: proc(el: ^Element) -> f64 {
	_, y := offsets(el)
	return math.round(y)
}

client_width :: proc(el: ^Element) -> f64 {
	if el == el.doc.html do return el.doc.width
	return ready(el) && el.style.display != .Inline ? math.round(el.w - el.bord[1] - el.bord[3] - el.bar_w) : 0
}
client_height :: proc(el: ^Element) -> f64 {
	if el == el.doc.html do return el.doc.height
	return ready(el) && el.style.display != .Inline ? math.round(el.h - el.bord[0] - el.bord[2] - el.bar_h) : 0
}
client_left :: proc(el: ^Element) -> f64 {return ready(el) ? math.round(el.bord[3]) : 0}
client_top :: proc(el: ^Element) -> f64 {return ready(el) ? math.round(el.bord[0]) : 0}

scroll_width :: proc(el: ^Element) -> f64 {
	if !ready(el) do return 0
	return math.round(max(el.w - el.bord[1] - el.bord[3] - el.bar_w, overflow_box(el).w))
}
scroll_height :: proc(el: ^Element) -> f64 {
	if !ready(el) do return 0
	return math.round(max(el.h - el.bord[0] - el.bord[2] - el.bar_h, overflow_box(el).h))
}

// Used content-box size, e.g. for getComputedStyle(el).width.
content_size :: proc(el: ^Element) -> (w, h: f64) {
	if !ready(el) do return
	if el.style.box_sizing == .Border_Box do return el.w, el.h
	return max(0, el.w - hpb(el) - el.bar_w), max(0, el.h - vpb(el) - el.bar_h)
}

// Used paddings, borders and margins: top, right, bottom, left.
used_padding :: proc(el: ^Element) -> [4]f64 {return ready(el) ? el.pad : {}}
used_border :: proc(el: ^Element) -> [4]f64 {return ready(el) ? el.bord : {}}
used_margin :: proc(el: ^Element) -> [4]f64 {return ready(el) ? el.mar : {}}

// el.getBoundingClientRect()
get_bounding_client_rect :: proc(el: ^Element) -> Box {
	if !ready(el) do return {}
	return matrix_box(viewport_matrix(el), {0, 0, el.w, el.h})
}

// el.getClientRects(): one box per line for inline elements.
get_client_rects :: proc(el: ^Element, allocator := context.temp_allocator) -> []Box {
	out := make([dynamic]Box, 0, 2, allocator)
	if !ready(el) do return out[:]
	if el.style.display == .Inline && el.ifc != nil && el.cb != nil {
		m := viewport_matrix(el)
		for f in el.ifc.frags do if f.node == el do append(&out, matrix_box(m, {f.x - el.x, f.y - el.y, f.w, f.h}))
		return out[:]
	}
	append(&out, get_bounding_client_rect(el))
	return out[:]
}

// ---- scrolling ----

@(private)
scroll_range :: proc(n: ^Node) -> (max_x, max_y: f64) {
	o := overflow_box(n)
	return max(0, o.w - (n.w - n.bord[1] - n.bord[3] - n.bar_w)), max(0, o.h - (n.h - n.bord[0] - n.bord[2] - n.bar_h))
}

scroll_top :: proc(el: ^Element) -> f64 {
	if len(el.doc.layout_roots) > 0 || el.doc.style_dirty do layout_flush(el.doc)
	return el.scroll_y
}
scroll_left :: proc(el: ^Element) -> f64 {
	if len(el.doc.layout_roots) > 0 || el.doc.style_dirty do layout_flush(el.doc)
	return el.scroll_x
}

// el.scrollTo(x, y); clamped. Fires `scroll` before the next frame.
scroll_to :: proc(el: ^Element, x, y: f64) {
	if !ready(el) || !is_scroller(el.style) do return
	mx, my := scroll_range(el)
	set_scroll(el, clamp(x, 0, mx), clamp(y, 0, my))
}
set_scroll_top :: proc(el: ^Element, y: f64) {scroll_to(el, el.scroll_x, y)}
set_scroll_left :: proc(el: ^Element, x: f64) {scroll_to(el, x, el.scroll_y)}

@(private)
set_scroll :: proc(n: ^Node, x, y: f64) -> bool {
	if n.scroll_x == x && n.scroll_y == y do return false
	n.scroll_x, n.scroll_y = x, y
	mark_moved(n)
	scrollbar_show(n)
	queue_event(n, .Scroll)
	return true
}

// Keeps scroll offsets valid after content became smaller.
@(private)
scroll_clamp_all :: proc(doc: ^Document) {
	for n in doc.scroll_check {
		if .Destroyed in n.flags || n.style == nil || .Laid_Out not_in n.flags || n.scroll_x == 0 && n.scroll_y == 0 do continue
		mx, my := scroll_range(n)
		set_scroll(n, min(n.scroll_x, mx), min(n.scroll_y, my))
	}
	clear(&doc.scroll_check)
}

Scroll_Align :: enum u8 { Nearest, Start, Center, End }

// el.scrollIntoView({block, inline})
scroll_into_view :: proc(el: ^Element, block := Scroll_Align.Start, inline := Scroll_Align.Nearest) {
	if !ready(el) do return
	for p := el.cb; p != nil && p.kind == .Element; p = p.cb {
		if !is_scroller(p.style) do continue
		r := get_bounding_client_rect(el)
		c := get_bounding_client_rect(p)
		move :: proc(pos, size, lo, port: f64, a: Scroll_Align) -> f64 {
			switch a {
			case .Start: return pos - lo
			case .End: return pos + size - lo - port
			case .Center: return pos + size / 2 - lo - port / 2
			case .Nearest:
				if pos >= lo && pos + size <= lo + port || pos <= lo && pos + size >= lo + port do return 0
				if (pos < lo) == (size <= port) do return pos - lo
				return pos + size - lo - port
			}
			return 0
		}
		dx := move(r.x, r.w, c.x + p.bord[3], p.w - p.bord[1] - p.bord[3] - p.bar_w, inline)
		dy := move(r.y, r.h, c.y + p.bord[0], p.h - p.bord[0] - p.bord[2] - p.bar_h, block)
		if dx != 0 || dy != 0 do scroll_to(p, p.scroll_x + dx, p.scroll_y + dy)
	}
}

// ---- text ranges ----

// A position in the tree: UTF-16 offset in a text node, or child index in an element.
Position_In_Tree :: struct { node: ^Node, offset: int }
Range :: struct { start, end: Position_In_Tree }

range_of_text :: proc(n: ^Node, start, end: int) -> Range {return {{n, start}, {n, end}}}
// range.selectNodeContents(node)
range_of_contents :: proc(n: ^Node) -> Range {
	return n.kind == .Text ? {{n, 0}, {n, len(n.text)}} : {{n, 0}, {n, int(n.child_count)}}
}

// Boxes of the units [a, b) of a text fragment, relative to the run's owner. One box, or several with right-to-left text.
@(private)
frag_ranges :: proc(f: ^Frag, a, b: int, out: ^[dynamic]Box) {
	lo, hi := max(a, int(f.a)), min(b, int(f.b))
	if lo > hi || lo == hi && a != b do return
	if f.sh == nil {
		append(out, Box{lo > int(f.a) ? f.x + f.w : f.x, f.y, hi > lo ? f.w : 0, f.h})
		return
	}
	if f.sh.sides == nil || lo == hi {
		x0 := f.x + frag_caret(f, lo)
		append(out, Box{x0, f.y, hi > lo ? f.x + frag_caret(f, hi) - x0 : 0, f.h})
		return
	}
	first := math.INF_F32
	for i in f.a ..< f.b do first = min(first, f.sh.sides[i][0])
	for i in lo ..< hi {
		s := f.sh.sides[i]
		x, w := f.x + f64(s[0] - f32(first)), f64(s[1] - s[0])
		if n := len(out); n > 0 && abs(out[n - 1].x + out[n - 1].w - x) < 0.01 && out[n - 1].y == f.y do out[n - 1].w += w
		else if n > 0 && abs(x + w - out[n - 1].x) < 0.01 && out[n - 1].y == f.y {
			out[n - 1].x = x
			out[n - 1].w += w
		} else do append(out, Box{x, f.y, w, f.h})
	}
}

// x of the caret before unit `u`, relative to the fragment.
@(private)
frag_caret :: proc(f: ^Frag, u: int) -> f64 {
	if f.sh == nil do return u > int(f.a) ? f.w : 0
	i := clamp(u, int(f.a), int(f.b))
	if f.sh.sides == nil do return f64(f.sh.xs[i] - f.sh.xs[f.a])
	first := math.INF_F32
	for k in f.a ..< f.b do first = min(first, f.sh.sides[k][0])
	if i < int(f.b) {
		s := f.sh.sides[i]
		return f64((is_rtl_char(f.sh.text[i]) ? s[1] : s[0]) - f32(first))
	}
	if f.b == f.a do return 0
	s := f.sh.sides[f.b - 1]
	return f64((is_rtl_char(f.sh.text[f.b - 1]) ? s[0] : s[1]) - f32(first))
}

@(private = "file")
text_rects :: proc(n: ^Node, a, b: int, out: ^[dynamic]Box) {
	r := n.ifc
	if r == nil || n.cb == nil || n.first_frag < 0 do return
	local := make([dynamic]Box, 0, 4, context.temp_allocator)
	for i in int(n.first_frag) ..< len(r.frags) {
		f := &r.frags[i]
		if f.node != n do continue
		it := &r.items[f.item]
		if a == b {
			// Collapsed: the caret box, once.
			lo, hi := item_dom_offset(it, int(f.a)), item_dom_offset(it, int(f.b))
			if a < lo || a > hi || a == hi && it.kind == .Newline do continue
			u := it.kind == .Text ? item_unit(it, a) : a > lo ? 1 : 0
			append(&local, Box{f.x + frag_caret(f, u), f.y, 0, f.h})
			break
		}
		if it.kind == .Newline do continue
		if it.kind == .Tab {
			if a <= int(it.start) && b > int(it.start) do append(&local, Box{f.x, f.y, f.w, f.h})
			continue
		}
		ua, ub := item_unit(it, a), item_unit(it, b)
		if ua < ub do frag_ranges(f, ua, ub, &local)
	}
	if len(local) == 0 do return
	m := viewport_matrix(n)
	m = matrix_mul(m, {1, 0, 0, 1, -n.x, -n.y})
	for box in local do append(out, matrix_box(m, box))
}

@(private)
tree_pos_compare :: proc(a, b: Position_In_Tree) -> int {
	if a.node == b.node do return a.offset < b.offset ? -1 : a.offset > b.offset ? 1 : 0
	// An element position lies before its offset-th child.
	if a.node.kind != .Text && contains(a.node, b.node) {
		c := b.node
		for c.parent != a.node do c = c.parent
		i := 0
		for p := c.prev; p != nil; p = p.prev do i += 1
		return a.offset <= i ? -1 : 1
	}
	if b.node.kind != .Text && contains(b.node, a.node) do return -tree_pos_compare(b, a)
	return compare_position(a.node, b.node)
}

// range.getClientRects(): text boxes, and border boxes of fully contained elements without text.
get_range_client_rects :: proc(r: Range, allocator := context.temp_allocator) -> []Box {
	out := make([dynamic]Box, 0, 4, allocator)
	if r.start.node == nil do return out[:]
	layout_flush(r.start.node.doc)
	a, b := r.start, r.end
	if a.node == b.node && a.node.kind == .Text {
		text_rects(a.node, a.offset, b.offset, &out)
		return out[:]
	}
	if a == b do return out[:]
	top := a.node
	for !contains(top, b.node) do top = top.parent
	for n := top; n != nil; n = next_node(n, top) {
		if n.kind == .Text {
			lo, hi := 0, len(n.text)
			if n == a.node do lo = a.offset
			else if tree_pos_compare({n, 0}, a) < 0 do continue
			if n == b.node do hi = b.offset
			else if tree_pos_compare({n, 0}, b) > 0 do break
			if lo < hi do text_rects(n, lo, hi, &out)
		} else if n.kind == .Element && n.first == nil && .Laid_Out in n.flags {
			if tree_pos_compare({n, 0}, a) >= 0 && tree_pos_compare({n, 0}, b) < 0 do append(&out, get_bounding_client_rect(n))
		}
	}
	return out[:]
}

// range.getBoundingClientRect()
get_range_bounding_rect :: proc(r: Range) -> (b: Box) {
	for x, i in get_range_client_rects(r) {
		if i == 0 {
			b = x
			continue
		}
		x0, y0 := min(b.x, x.x), min(b.y, x.y)
		b = {x0, y0, max(b.x + b.w, x.x + x.w) - x0, max(b.y + b.h, x.y + x.h) - y0}
	}
	return
}

// Index of the unit whose left half contains `x` (relative to the fragment); clusters are never split.
@(private)
frag_unit_at :: proc(f: ^Frag, x: f64) -> int {
	if f.sh == nil do return x > f.w / 2 ? int(f.b) : int(f.a)
	if f.sh.sides != nil {
		best, dist := int(f.a), math.INF_F64
		for u in f.a ..= f.b {
			d := abs(frag_caret(f, int(u)) - x)
			if d < dist do best, dist = int(u), d
		}
		return best
	}
	base_x := f64(f.sh.xs[f.a])
	lo, hi := int(f.a), int(f.b)
	for lo < hi {
		mid := (lo + hi) / 2
		if f64(f.sh.xs[mid + 1]) - base_x <= x do lo = mid + 1
		else do hi = mid
	}
	if lo >= int(f.b) do return int(f.b)
	end := lo + 1
	for end < int(f.b) && is_cluster_extend(f.sh.text[end]) do end += 1
	start := lo
	for start > int(f.a) && is_cluster_extend(f.sh.text[start]) do start -= 1
	mid := (f64(f.sh.xs[start]) + f64(f.sh.xs[end])) / 2 - base_x
	return x > mid ? end : start
}

// Caret position in the inline content of `n` nearest to a point relative to its border box.
@(private)
caret_in_block :: proc(n: ^Node, x, y: f64) -> (pos: Position_In_Tree, ok: bool) {
	best: ^Inline
	line: ^Line
	dist := math.INF_F64
	for r in n.segs do for &l in r.lines {
		d := y < l.y ? l.y - y : y >= l.y + l.h ? y - (l.y + l.h) + 1e-6 : 0
		if d < dist do best, line, dist = r, &l, d
	}
	if best == nil do return
	near: ^Frag
	near_d := math.INF_F64
	for i in line.f0 ..< line.f1 {
		f := &best.frags[i]
		if f.kind != .Text || f.hidden do continue
		d := x < f.x ? f.x - x : x > f.x + f.w ? x - f.x - f.w : 0
		if d < near_d || d == near_d && f.w > 0 && near.w == 0 do near, near_d = f, d
	}
	if near == nil do return
	it := &best.items[near.item]
	if it.kind == .Newline {
		if near.node.kind != .Text do return {near.node, 0}, true
		return {near.node, int(it.start)}, true
	}
	u := frag_unit_at(near, x - near.x)
	return {near.node, item_dom_offset(it, u)}, true
}

// document.caretPositionFromPoint(x, y)
caret_position_from_point :: proc(doc: ^Document, x, y: f64) -> (pos: Position_In_Tree, ok: bool) {
	el := element_from_point(doc, x, y)
	for n := el; n != nil && n.kind == .Element; n = n.cb {
		if len(n.segs) == 0 do continue
		inv := matrix_invert(viewport_matrix(n)) or_return
		lx, ly := matrix_apply(inv, x, y)
		if p, found := caret_in_block(n, lx + n.scroll_x, ly + n.scroll_y); found do return p, true
	}
	// Blocks inside the element under the point, e.g. below the last line.
	if el == nil do return
	best: ^Node
	dist := math.INF_F64
	for n := el.first; n != nil; n = next_node(n, el) {
		if n.kind != .Element || len(n.segs) == 0 || .Laid_Out not_in n.flags do continue
		b := get_bounding_client_rect(n)
		d := max(b.y - y, y - b.y - b.h, 0) * 1000 + max(b.x - x, x - b.x - b.w, 0)
		if d < dist do best, dist = n, d
	}
	if best == nil do return
	inv := matrix_invert(viewport_matrix(best)) or_return
	lx, ly := matrix_apply(inv, x, y)
	return caret_in_block(best, lx + best.scroll_x, ly + best.scroll_y)
}

// Text of a range, without line breaks between blocks.
range_text :: proc(r: Range, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, 64, allocator)
	if r.start.node == nil do return string16(out[:])
	if r.start.node == r.end.node && r.start.node.kind == .Text {
		append(&out, ..r.start.node.text[r.start.offset:r.end.offset])
		return string16(out[:])
	}
	top := r.start.node
	for !contains(top, r.end.node) do top = top.parent
	last_block: ^Node
	for n := top; n != nil; n = next_node(n, top) do if n.kind == .Text {
		lo, hi := 0, len(n.text)
		if n == r.start.node do lo = r.start.offset
		else if tree_pos_compare({n, 0}, r.start) < 0 do continue
		if n == r.end.node do hi = r.end.offset
		else if tree_pos_compare({n, 0}, r.end) > 0 do break
		if len(out) > 0 && last_block != nil && n.cb != nil && n.cb != last_block do append(&out, '\n')
		append(&out, ..n.text[min(lo, hi):hi])
		if n.cb != nil do last_block = n.cb
	}
	return string16(out[:])
}
