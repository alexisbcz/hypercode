// Hit testing in reverse paint order.
package dom

import "hc:gfx"

@(private = "file")
Hit :: struct {
	all:     ^[dynamic]^Element, // nil = stop at the first element
	first:   ^Element,
	on_text: bool,
}

// Records an element; true = finished.
@(private = "file")
hit_add :: proc(h: ^Hit, n: ^Node) -> bool {
	el := n
	for el != nil && (.Generated in el.flags || el.kind != .Element) do el = flat_parent(el)
	if el == nil do return false
	if h.first == nil do h.first = el
	if h.all == nil do return true
	for x in h.all do if x == el do return false
	append(h.all, el)
	return false
}

@(private = "file")
can_hit :: proc(n: ^Node) -> bool {
	s := n.style
	if s == nil || s.pointer_events == .None || s.visibility != .Visible || s.clip_all do return false
	if n.doc.has_inert do for p := n; p != nil; p = flat_parent(p) do if p.kind == .Element && has_attribute(p, "inert") do return false
	return true
}

@(private = "file")
in_corners :: proc(n: ^Node, x, y: f64) -> bool {
	if x < 0 || y < 0 || x >= n.w || y >= n.h do return false
	r := corner_radii(n, false)
	if r == {} do return true
	out :: proc(dx, dy, r: f64) -> bool {return r > 0 && dx < r && dy < r && (r - dx) * (r - dx) + (r - dy) * (r - dy) > r * r}
	return !out(x, y, f64(r[0])) && !out(n.w - x, y, f64(r[1])) && !out(n.w - x, n.h - y, f64(r[2])) && !out(x, n.h - y, f64(r[3]))
}

@(private = "file")
in_clip :: proc(n: ^Node, x, y: f64) -> bool {
	s := n.style
	if !clips(s) do return true
	b := Box{n.bord[3], n.bord[0], n.w - n.bord[1] - n.bord[3], n.h - n.bord[0] - n.bord[2]}
	paint := .Paint in s.contain
	return (s.overflow_x == .Visible && !paint || x >= b.x && x < b.x + b.w) && (s.overflow_y == .Visible && !paint || y >= b.y && y < b.y + b.h)
}

@(private = "file")
layered :: proc(s: ^Style) -> bool {return s.position != .Static || creates_context(s)}

// (x, y) is relative to the border box of `ctx`.
@(private = "file")
hit_context :: proc(h: ^Hit, ctx: ^Node, x, y: f64) -> bool {
	list := layers_of(ctx)
	i := len(list) - 1
	for ; i >= 0 && list[i].z >= 0; i -= 1 do if hit_entry(h, ctx, list[i], x, y) do return true
	if hit_flow(h, ctx, x, y) do return true
	for ; i >= 0; i -= 1 do if hit_entry(h, ctx, list[i], x, y) do return true
	return ctx.kind == .Element && in_corners(ctx, x, y) && can_hit(ctx) && hit_add(h, ctx)
}

@(private = "file")
hit_entry :: proc(h: ^Hit, ctx: ^Node, e: Layer_Entry, x, y: f64) -> bool {
	n := e.node
	if e.bars || n.cb == nil || .Laid_Out not_in n.flags || n.style.clip_all do return false
	// Position of `n` in the coordinates of `ctx`, checking the clips on the way.
	ox, oy := box_pos(n)
	chain := make([dynamic][2]f64, 0, 8, context.temp_allocator)
	nodes := make([dynamic]^Node, 0, 8, context.temp_allocator)
	at := n.cb
	for at != nil && at != ctx && at.kind != .Document {
		bx, by := box_pos(at)
		append(&nodes, at)
		append(&chain, [2]f64{bx, by})
		at = at.cb
	}
	px_, py := x, y
	if at != ctx {
		// The containing block is outside of the context: compare in viewport coordinates without transforms.
		for p := ctx; p != nil && p.kind != .Document; p = p.cb {
			cx, cy := box_pos(p)
			px_ += cx
			py += cy
		}
	} else if ctx.kind == .Element && !in_clip(ctx, x, y) do return false
	#reverse for c, k in chain {
		px_ -= c[0]
		py -= c[1]
		if !in_clip(nodes[k], px_, py) do return false
	}
	return hit_layer(h, n, px_ - ox, py - oy)
}

@(private = "file")
hit_layer :: proc(h: ^Hit, n: ^Node, x, y: f64) -> bool {
	s := n.style
	lx, ly := x, y
	if has_transform(s) && s.display != .Inline {
		inv, ok := matrix_invert(transform_matrix(s, n.w, n.h))
		if !ok do return false
		lx, ly = matrix_apply(inv, x, y)
	}
	if s.display == .Inline && !is_replaced(n) {
		if n.ifc == nil do return false
		return hit_run(h, n.ifc, n, lx + n.x, ly + n.y)
	}
	if creates_context(s) do return hit_context(h, n, lx, ly)
	return hit_node(h, n, lx, ly)
}

@(private = "file")
hit_node :: proc(h: ^Hit, n: ^Node, x, y: f64) -> bool {
	if !box_contains(ink_bounds(n), x, y) do return false
	if hit_flow(h, n, x, y) do return true
	return in_corners(n, x, y) && can_hit(n) && hit_add(h, n)
}

@(private = "file")
hit_flow :: proc(h: ^Hit, n: ^Node, x, y: f64) -> bool {
	if is_replaced(n) || n.style.clip_all || !in_clip(n, x, y) do return false
	cx, cy := x + n.scroll_x, y + n.scroll_y
	#reverse for r in n.segs do if hit_run(h, r, nil, cx, cy) do return true
	return hit_children(h, n, n, cx, cy)
}

@(private = "file")
hit_children :: proc(h: ^Hit, n, owner: ^Node, x, y: f64) -> bool {
	kids := make([dynamic]^Node, 0, 16, context.temp_allocator)
	it := flat_iter(n)
	for c in flat_next(&it) do if c.kind == .Element && c.style != nil && c.style.display != .None do append(&kids, c)
	#reverse for c in kids {
		s := c.style
		if layered(s) do continue
		if s.display == .Contents {
			if hit_children(h, c, owner, x, y) do return true
			continue
		}
		if .Laid_Out not_in c.flags || c.cb == nil || c.ifc != nil && s.float == .None do continue
		lx, ly := x - c.x, y - c.y
		if c.cb != owner {
			if c.cb != owner.cb do continue
			lx += owner.x
			ly += owner.y
		}
		if hit_node(h, c, lx, ly) do return true
	}
	return false
}

@(private = "file")
hit_run :: proc(h: ^Hit, r: ^Inline, only: ^Node, x, y: f64) -> bool {
	stop := only == nil ? r.owner : only
	belongs :: proc(n, stop: ^Node) -> bool {
		q := n
		if q.kind == .Text do q = flat_parent(q)
		for ; q != nil && q != stop; q = flat_parent(q) do if q.style != nil && q.style.display != .Contents && layered(q.style) do return false
		return q != nil
	}
	#reverse for l in r.lines {
		// Inline boxes may be taller than their line.
		if y < l.y - l.h || y > l.y + 2 * l.h do continue
		for i := int(l.f1) - 1; i >= int(l.f0); i -= 1 {
			f := &r.frags[i]
			if f.hidden || !belongs(f.node, stop) do continue
			switch f.kind {
			case .Atomic:
				if !layered(f.node.style) && hit_node(h, f.node, x - f.x, y - f.y) do return true
			case .Text, .Box:
				if x < f.x || x >= f.x + f.w || y < f.y || y >= f.y + f.h do continue
				el := f.kind == .Text ? flat_parent(f.node) : f.node
				if el == nil || !can_hit(el) do continue
				if f.kind == .Text && h.first == nil do h.on_text = true
				if hit_add(h, el) do return true
			}
		}
	}
	return false
}

// Topmost element at a viewport position, looking into shadow trees. <html> when nothing else is hit, nil outside of the viewport.
element_from_point :: proc(d: ^Document, x, y: f64) -> ^Element {
	el, _ := hit_test(d, x, y)
	return el
}

@(private)
hit_test :: proc(d: ^Document, x, y: f64) -> (el: ^Element, on_text: bool) {
	layout_flush(d)
	if x < 0 || y < 0 || x >= d.width || y >= d.height do return nil, false
	h: Hit
	hit_context(&h, d.root, x, y)
	return h.first == nil ? d.html : h.first, h.on_text
}

// document.elementsFromPoint(x, y), topmost first.
elements_from_point :: proc(d: ^Document, x, y: f64, allocator := context.temp_allocator) -> []^Element {
	layout_flush(d)
	out := make([dynamic]^Element, 0, 16, allocator)
	h := Hit{all = &out}
	hit_context(&h, d.root, x, y)
	hit_add(&h, d.html)
	return out[:]
}

// Native scrollbar under a viewport position: the scroller and the part.
@(private)
scrollbar_at :: proc(el: ^Element, x, y: f64) -> (n: ^Node, vertical: bool, part: Scrollbar_Part) {
	for p := el; p != nil && p.kind == .Element; p = p.cb {
		if p.style == nil do return
		if p.style.overflow_x != .Auto && p.style.overflow_x != .Scroll && p.style.overflow_y != .Auto && p.style.overflow_y != .Scroll do continue
		inv := matrix_invert(viewport_matrix(p)) or_continue
		lx, ly := matrix_apply(inv, x, y)
		for v in ([2]bool{true, false}) {
			track, thumb := scrollbar_boxes(p, v) or_continue
			if !box_contains(track, lx, ly) do continue
			if thumb.w <= 0 || thumb.h <= 0 do continue
			return p, v, box_contains(thumb, lx, ly) ? .Thumb : .Track
		}
	}
	return
}

// Cursor for the element under the pointer.
@(private)
cursor_for :: proc(el: ^Element, on_text: bool) -> gfx.Cursor {
	if el == nil || el.style == nil do return .Default
	s := el.style
	if !s.cursor_auto do return s.cursor
	if el.rare != nil && el.rare.control != nil do return .Text
	return on_text && can_select(el) ? .Text : .Default
}
