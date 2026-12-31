// Layout: box sizing, block flow with margin collapsing and floats, absolute positioning, and incremental scheduling.
package dom

import "core:math"
import "core:slice"

@(private)
Fit :: enum { Fill, Shrink }

// Margin, padding and border of `s` for a containing block of width `cb_w`. Auto margins are 0.
@(private)
calc_edges :: proc(s: ^Style, cb_w: f64) -> (mar, pad, bord: [4]f64) {
	b := cb_w >= max(f64) || is_nan(cb_w) ? 0 : cb_w
	for i in 0 ..< 4 {
		mar[i] = len_resolve(s.margin[i], b)
		pad[i] = max(0, len_resolve(s.padding[i], b))
		bord[i] = border_used(s, i)
	}
	return
}

@(private)
edges :: proc(n: ^Node, cb_w: f64) {n.mar, n.pad, n.bord = calc_edges(n.style, cb_w)}

@(private)
hpb :: proc(n: ^Node) -> f64 {return n.pad[1] + n.pad[3] + n.bord[1] + n.bord[3]}
@(private)
vpb :: proc(n: ^Node) -> f64 {return n.pad[0] + n.pad[2] + n.bord[0] + n.bord[2]}

@(private = "file")
to_border_box :: proc(s: ^Style, v, extra: f64) -> f64 {return s.box_sizing == .Border_Box ? max(v, extra) : max(0, v) + extra}

// Border-box size of a width-like value; ok = false when it behaves as auto.
@(private)
sized :: proc(n: ^Node, l: Length, avail, cb_w: f64) -> (v: f64, ok: bool) {
	extra := hpb(n)
	switch l.kind {
	case .Auto, .None: return 0, false
	case .Fixed, .Expr:
		if len_has_pct(l) && (is_nan(cb_w) || cb_w >= max(f64)) do return 0, false
		return to_border_box(n.style, len_resolve(l, cb_w), extra), true
	case .Min_Content:
		a, _ := intrinsic_content(n)
		return a + extra, true
	case .Max_Content:
		_, b := intrinsic_content(n)
		return b + extra, true
	case .Fit_Content:
		a, b := intrinsic_content(n)
		return min(b + extra, max(a + extra, avail)), true
	}
	return 0, false
}

// Used border-box width. `avail` is the room for the border box; edges(n) must be current.
@(private)
resolve_width :: proc(n: ^Node, avail, cb_w: f64, fit: Fit) -> f64 {
	s := n.style
	extra := hpb(n)
	w, ok := sized(n, s.width, avail, cb_w)
	if !ok {
		if is_replaced(n) {
			rw, rh := replaced_size(n)
			w = rw + extra
			if rh > 0 && len_definite(s.height) && !len_has_pct(s.height) && replaced_ratio(n) {
				w = (to_border_box(s, s.height.px, vpb(n)) - vpb(n)) * rw / rh + extra
			}
		} else if fit == .Fill && avail < max(f64) {
			w = avail
		} else {
			a, b := intrinsic_content(n)
			w = max(a + extra, min(b + extra, avail))
			if avail >= max(f64) do w = b + extra
		}
	}
	return max(extra, clamp_width(n, w, avail, cb_w))
}

@(private)
clamp_width :: proc(n: ^Node, width, avail, cb_w: f64) -> f64 {
	w := width
	if m, ok := sized(n, n.style.max_width, avail, cb_w); ok do w = min(w, m)
	if m, ok := sized(n, n.style.min_width, avail, cb_w); ok do w = max(w, m)
	return w
}

@(private = "file")
height_of :: proc(n: ^Node, l: Length, cb_h: f64) -> (v: f64, ok: bool) {
	if !len_definite(l) || len_has_pct(l) && is_nan(cb_h) do return 0, false
	return to_border_box(n.style, len_resolve(l, cb_h), vpb(n)), true
}

@(private)
height_limits :: proc(n: ^Node, cb_h: f64) -> (lo, hi: f64) {
	hi = math.INF_F64
	if v, ok := height_of(n, n.style.max_height, cb_h); ok do hi = v
	if v, ok := height_of(n, n.style.min_height, cb_h); ok do lo = v
	return lo, max(lo, hi)
}

// Border-box height, or NaN when it depends on the content.
@(private)
resolve_height :: proc(n: ^Node, cb_h: f64) -> f64 {
	h, ok := height_of(n, n.style.height, cb_h)
	if !ok do return NAN()
	lo, hi := height_limits(n, cb_h)
	return clamp(h, lo, hi)
}

// ---- children ----

// Rendered children with display:contents expanded; absolutely positioned ones included.
@(private)
layout_children :: proc(n: ^Node, out: ^[dynamic]^Node) {
	it := flat_iter(n)
	for c in flat_next(&it) {
		if c.kind == .Text {
			append(out, c)
			continue
		}
		if c.style == nil || c.style.display == .None do continue
		if c.style.display == .Contents do layout_children(c, out)
		else do append(out, c)
	}
}

@(private)
children_of :: proc(n: ^Node) -> []^Node {
	out := make([dynamic]^Node, 0, int(n.child_count) + 2, context.temp_allocator)
	layout_children(n, &out)
	return out[:]
}

// Nearest flat ancestor that has a box of its own.
@(private)
layout_parent :: proc(n: ^Node) -> ^Node {
	p := flat_parent(n)
	for p != nil && p.style != nil && (p.style.display == .Contents || p.style.display == .Inline && !is_replaced(p)) do p = flat_parent(p)
	return p
}

@(private)
place :: proc(n, cb: ^Node, x, y: f64) {
	if n.cb == cb && n.x == x && n.y == y do return
	n.cb, n.x, n.y = cb, x, y
	touch_geometry(n)
}

@(private = "file")
starts_run :: proc(c: ^Node) -> bool {
	return c.kind == .Text || is_inline_level(c.style) && c.style.float == .None && !is_abs(c.style)
}

@(private = "file")
joins_run :: proc(c: ^Node) -> bool {
	return starts_run(c) || c.kind == .Element && (c.style.float != .None || is_abs(c.style))
}

// Builds the inline runs of a block container.
@(private = "file")
ensure_segs :: proc(n: ^Node, kids: []^Node) {
	if .Segs_Valid in n.flags do return
	doc := n.doc
	old := slice.clone(n.segs[:], context.temp_allocator)
	clear(&n.segs)
	i := 0
	for i < len(kids) {
		if !starts_run(kids[i]) {
			i += 1
			continue
		}
		r := inline_new(n)
		space := true
		for i < len(kids) && joins_run(kids[i]) {
			inline_add(r, kids[i], &space)
			i += 1
		}
		append(&n.segs, r)
	}
	for r in old do inline_free(doc, r) // after building, so shared shaped text survives
	n.flags += {.Segs_Valid}
}

// ---- intrinsic sizes ----

@(private)
intrinsic :: proc(n: ^Node) -> (min_w, max_w: f64) {
	if .Intrinsic_Valid in n.flags do return n.min_w, n.max_w
	s := n.style
	_, pad, bord := calc_edges(s, 0)
	extra := pad[1] + pad[3] + bord[1] + bord[3]
	fixed :: proc(s: ^Style, l: Length, extra: f64) -> (f64, bool) {
		if l.kind != .Fixed || l.pct != 0 do return 0, false
		return to_border_box(s, l.px, extra), true
	}
	if v, ok := fixed(s, s.width, extra); ok {
		min_w, max_w = v, v
	} else {
		a, b := intrinsic_content(n)
		min_w, max_w = a + extra, b + extra
		if s.width.kind == .Min_Content do max_w = min_w
		if s.width.kind == .Max_Content do min_w = max_w
		if is_replaced(n) && len_has_pct(s.width) do min_w = extra
		if is_replaced(n) && len_definite(s.height) && !len_has_pct(s.height) && replaced_ratio(n) {
			rw, rh := replaced_size(n)
			if rh > 0 {
				natural := s.height.px * rw / rh + extra
				min_w, max_w = natural, natural
			}
		}
	}
	if v, ok := fixed(s, s.max_width, extra); ok do min_w, max_w = min(min_w, v), min(max_w, v)
	if s.max_width.kind == .Max_Content || s.max_width.kind == .Min_Content {
		a, b := intrinsic_content(n)
		v := (s.max_width.kind == .Max_Content ? b : a) + extra
		min_w, max_w = min(min_w, v), min(max_w, v)
	}
	if v, ok := fixed(s, s.min_width, extra); ok do min_w, max_w = max(min_w, v), max(max_w, v)
	if s.min_width.kind == .Max_Content || s.min_width.kind == .Min_Content {
		a, b := intrinsic_content(n)
		v := (s.min_width.kind == .Max_Content ? b : a) + extra
		min_w, max_w = max(min_w, v), max(max_w, v)
	}
	n.min_w, n.max_w = min_w, max_w
	n.flags += {.Intrinsic_Valid}
	return
}

// Content-box intrinsic widths, ignoring the width properties.
@(private)
intrinsic_content :: proc(n: ^Node) -> (min_w, max_w: f64) {
	s := n.style
	if .Size in s.contain || .Inline_Size in s.contain || s.container_type != .Normal do return 0, 0
	if is_replaced(n) {
		w, _ := replaced_size(n)
		return w, w
	}
	bar := scrollbar_reserve(n)
	#partial switch s.display {
	case .Flex, .Inline_Flex: min_w, max_w = flex_intrinsic(n)
	case .Grid, .Inline_Grid, .Table, .Inline_Table: min_w, max_w = grid_intrinsic(n)
	case:
		kids := children_of(n)
		ensure_segs(n, kids)
		for r in n.segs {
			a, b := inline_intrinsic(r)
			min_w, max_w = max(min_w, a), max(max_w, b)
		}
		floats := 0.0
		for c in kids {
			if c.kind == .Text || starts_run(c) || is_abs(c.style) || c.ifc != nil && c.style.float != .None do continue
			a, b := intrinsic(c)
			m := len_resolve(c.style.margin[1], 0) + len_resolve(c.style.margin[3], 0)
			min_w = max(min_w, a + m)
			if c.style.float != .None {
				floats += b + m
				max_w = max(max_w, floats)
			} else {
				floats = 0
				max_w = max(max_w, b + m)
			}
		}
	}
	return min_w + bar.x, max_w + bar.x
}

// Border-box height of a laid out content-sized child: lays it out for `w` and reads the height.
@(private)
measure_height :: proc(n: ^Node, w, cb_w, cb_h: f64) -> f64 {
	layout_box(n, w, resolve_height(n, cb_h), cb_w, cb_h)
	return n.h
}

// ---- scrollbars ----

// Width of the vertical and height of the horizontal classic scrollbar; 0 for overlay scrollbars.
@(private)
scrollbar_size :: proc(n: ^Node) -> [2]f64 {
	s := n.style
	if s.scrollbar_width == .None do return {}
	p := pseudo_style(n, .Scrollbar)
	if p == nil || p.display == .None do return {}
	r: [2]f64
	if len_definite(p.width) do r.x = max(0, p.width.px)
	if len_definite(p.height) do r.y = max(0, p.height.px)
	return r
}

@(private = "file")
scrollbar_reserve :: proc(n: ^Node) -> [2]f64 {
	s := n.style
	r: [2]f64
	size := scrollbar_size(n)
	if s.overflow_y == .Scroll || s.scrollbar_gutter == .Stable && (s.overflow_y == .Auto || s.overflow_y == .Hidden) do r.x = size.x
	if s.overflow_x == .Scroll do r.y = size.y
	return r
}

// ---- box layout ----

@(private = "file")
key_equal :: proc(a, b: Layout_Key) -> bool {
	same :: proc(x, y: f64) -> bool {return x == y || is_nan(x) && is_nan(y)}
	return same(a.w, b.w) && same(a.h, b.h) && same(a.cb_w, b.cb_w) && same(a.cb_h, b.cb_h)
}

@(private)
uses_pct_height :: proc(s: ^Style) -> bool {return len_has_pct(s.height) || len_has_pct(s.min_height) || len_has_pct(s.max_height)}
@(private = "file")
uses_pct_edges :: proc(s: ^Style) -> bool {
	for i in 0 ..< 4 do if len_has_pct(s.margin[i]) || len_has_pct(s.padding[i]) do return true
	return false
}

// Lays out `n` with border-box width `w` and height `h` (NaN = from the content) and sets n.w and n.h.
@(private)
layout_box :: proc(n: ^Node, w, h, cb_w, cb_h: f64) {
	s := n.style
	key := Layout_Key{w, h, cb_w, cb_h}
	// Containing sizes that nothing refers to must not defeat the cache.
	if !uses_pct_height(s) do key.cb_h = NAN()
	if !uses_pct_edges(s) do key.cb_w = 0
	if n.flags & {.Layout_Dirty, .Laid_Out} == {.Laid_Out} && key_equal(n.laid, key) do return
	doc := n.doc
	n.laid = key
	n.flags -= {.Layout_Dirty}
	n.flags += {.Laid_Out}
	edges(n, cb_w)
	lo, hi := height_limits(n, cb_h)
	n.base_first, n.base_last = NAN(), NAN()
	n.w = w

	bar := scrollbar_reserve(n)
	for pass in 0 ..< 2 {
		n.bar_w, n.bar_h = bar.x, bar.y
		cw := max(0, w - hpb(n) - bar.x)
		ch := is_nan(h) ? h : max(0, h - vpb(n) - bar.y)
		min_ch := max(0, lo - vpb(n) - bar.y)
		max_ch := hi - vpb(n) - bar.y
		content := 0.0
		switch {
		case is_replaced(n): content = layout_replaced(n, cw, ch)
		case s.display == .Flex || s.display == .Inline_Flex: content = flex_layout(n, cw, ch, min_ch, max_ch)
		case s.display == .Grid || s.display == .Inline_Grid || s.display == .Table || s.display == .Inline_Table:
			content = grid_layout(n, cw, ch, min_ch, max_ch)
		case: content = flow_layout(n, cw, ch)
		}
		if .Size in s.contain && is_nan(h) do content = 0
		n.h = is_nan(h) ? clamp(content + vpb(n) + bar.y, lo, hi) : h
		// Automatic classic scrollbars take room only when something overflows.
		if pass == 1 || s.overflow_x != .Auto && s.overflow_y != .Auto do break
		size := scrollbar_size(n)
		if size == {} do break
		n.flags -= {.Overflow_Valid}
		o := overflow_box(n)
		again := false
		if s.overflow_y == .Auto && bar.x == 0 && size.x > 0 && o.h > n.h - n.bord[0] - n.bord[2] - bar.y + 0.5 do bar.x, again = size.x, true
		if s.overflow_x == .Auto && bar.y == 0 && size.y > 0 && o.w > n.w - n.bord[1] - n.bord[3] - bar.x + 0.5 do bar.y, again = size.y, true
		if !again do break
	}
	if len(n.abs) > 0 do layout_abs_children(n)
	if s.container_type != .Normal {
		r := rare_get(n)
		iw, ih := n.w - hpb(n) - n.bar_w, n.h - vpb(n) - n.bar_h
		if r.container_w != iw || s.container_type == .Size && r.container_h != ih {
			r.container_w, r.container_h = iw, ih
			if !slice.contains(doc.containers[:], n) do append(&doc.containers, n)
		}
	}
	n.flags -= {.Overflow_Valid, .Bounds_Valid, .Chunk_Valid}
	touch_geometry(n)
	if is_scroller(s) do append(&doc.scroll_check, n)
}

@(private)
is_bfc :: proc(n: ^Node) -> bool {
	s := n.style
	#partial switch s.display {
	case .Block, .List_Item:
	case: return true
	}
	if is_scroller(s) || is_abs(s) || s.float != .None || .Layout in s.contain || .Paint in s.contain || s.container_type != .Normal do return true
	p := layout_parent(n)
	if p == nil || p.kind != .Element do return true
	#partial switch p.style.display {
	case .Flex, .Inline_Flex, .Grid, .Inline_Grid, .Table, .Table_Row: return true
	}
	return false
}

@(private = "file")
Margin :: struct { p, n: f64 }
@(private = "file")
margin_add :: proc(a: Margin, v: f64) -> Margin {return v >= 0 ? {max(a.p, v), a.n} : {a.p, min(a.n, v)}}
@(private = "file")
margin_join :: proc(a, b: Margin) -> Margin {return {max(a.p, b.p), min(a.n, b.n)}}
@(private = "file")
margin_value :: proc(m: Margin) -> f64 {return m.p + m.n}

@(private = "file")
is_blank_text :: proc(n: ^Node) -> bool {
	p := flat_parent(n)
	if p != nil && p.style != nil {
		ws := p.style.white_space
		if (ws == .Pre || ws == .Pre_Wrap || ws == .Break_Spaces) && len(n.text) > 0 do return false
	}
	for c in n.text do if c != ' ' && c != '\n' && c != '\t' && c != '\r' do return false
	return true
}

// Margin of the top (or bottom) edge including the children it collapses with.
@(private = "file")
collapsed_margin :: proc(n: ^Node, cw: f64, bottom: bool) -> Margin {
	s := n.style
	side := bottom ? 2 : 0
	m := margin_add({}, len_resolve(s.margin[side], cw))
	if is_bfc(n) || is_replaced(n) || border_used(s, side) > 0 || len_resolve(s.padding[side], cw) > 0 do return m
	if bottom && (len_definite(s.height) || len_definite(s.min_height) && s.min_height.px > 0) do return m
	if c := edge_child(n, bottom); c != nil do m = margin_join(m, collapsed_margin(c, cw, bottom))
	return m
}

// First or last in-flow child when it is a block; nil when inline content comes first.
@(private = "file")
edge_child :: proc(n: ^Node, bottom: bool) -> ^Node {
	check :: proc(c: ^Node) -> (skip: bool) {
		if c.kind == .Text do return is_blank_text(c)
		return c.style == nil || c.style.display == .None || is_abs(c.style) || c.style.float != .None
	}
	if n.rare == nil && n.before == nil && n.after == nil {
		c := bottom ? n.last : n.first
		for c != nil && (c.kind == .Comment || check(c)) do c = bottom ? c.prev : c.next
		if c == nil || c.kind == .Text || is_inline_level(c.style) || c.style.display == .Contents do return nil
		return c
	}
	kids := children_of(n)
	for i in 0 ..< len(kids) {
		c := kids[bottom ? len(kids) - 1 - i : i]
		if check(c) do continue
		return c.kind == .Text || is_inline_level(c.style) ? nil : c
	}
	return nil
}

@(private)
Float_Box :: struct { node: ^Node, box: Box, right: bool }
@(private)
Floats :: struct {
	list:   [dynamic]Float_Box, // margin boxes relative to the content box of the container
	origin: f64, // y of the current inline run
	placed_x, placed_y: f64,
}

@(private)
float_edges :: proc(f: ^Floats, y, cw: f64) -> (left, right: f64) {
	right = cw
	for b in f.list do if y >= b.box.y && y < b.box.y + b.box.h {
		if b.right do right = min(right, b.box.x)
		else do left = max(left, b.box.x + b.box.w)
	}
	return
}

@(private)
floats_has :: proc(f: ^Floats, n: ^Node) -> bool {
	for b in f.list do if b.node == n do return true
	return false
}

@(private = "file")
floats_bottom :: proc(f: ^Floats, side: Clear) -> (y: f64) {
	if side == .None do return 0
	for b in f.list do if side == .Both || (side == .Right) == b.right do y = max(y, b.box.y + b.box.h)
	return
}

// Places a float at or below `y`; (x0, y0) is the content box origin inside `owner`.
@(private)
float_place :: proc(f: ^Floats, owner, n: ^Node, cw, y, cb_h, x0, y0: f64) {
	if floats_has(f, n) do return
	edges(n, cw)
	w := resolve_width(n, cw - n.mar[1] - n.mar[3], cw, .Shrink)
	layout_box(n, w, resolve_height(n, cb_h), cw, cb_h)
	mw, mh := w + n.mar[1] + n.mar[3], n.h + n.mar[0] + n.mar[2]
	at := max(y, floats_bottom(f, n.style.clear))
	for {
		l, r := float_edges(f, at, cw)
		if mw <= r - l + 0.01 || l == 0 && r == cw {
			right := n.style.float == .Right
			x := right ? r - mw : l
			append(&f.list, Float_Box{n, {x, at, mw, mh}, right})
			place(n, owner, x0 + x + n.mar[3], y0 + at + n.mar[0])
			return
		}
		next := math.INF_F64
		for b in f.list do if b.box.y + b.box.h > at do next = min(next, b.box.y + b.box.h)
		if next == math.INF_F64 do next = at + 1
		at = next
	}
}

@(private = "file")
flow_layout :: proc(n: ^Node, cw, ch: f64) -> f64 {
	kids := children_of(n)
	ensure_segs(n, kids)
	x0, y0 := n.bord[3] + n.pad[3], n.bord[0] + n.pad[0]
	bfc := is_bfc(n)
	open_top := !bfc && n.bord[0] == 0 && n.pad[0] == 0
	open_bottom := !bfc && n.bord[2] == 0 && n.pad[2] == 0 && is_nan(ch)
	floats: Floats
	floats.list = make([dynamic]Float_Box, 0, 0, context.temp_allocator)
	y := 0.0
	pending: Margin
	at_start := open_top
	seg := 0
	i := 0
	rtl := n.style.direction == .Rtl
	for i < len(kids) {
		c := kids[i]
		if starts_run(c) {
			r := n.segs[seg]
			seg += 1
			for i < len(kids) && joins_run(kids[i]) do i += 1
			top := y + (at_start ? 0 : margin_value(pending))
			floats.origin = top
			h := inline_layout(r, cw, x0, y0 + top, &floats, ch)
			if h > 0 {
				y = top + h
				pending = {}
				at_start = false
				if len(r.lines) > 0 {
					if is_nan(n.base_first) do for l in r.lines do if l.h > 0 {
						n.base_first = l.base
						break
					}
					n.base_last = r.lines[len(r.lines) - 1].base
				}
			}
			continue
		}
		i += 1
		s := c.style
		if is_abs(s) {
			c.static_x, c.static_y = x0, y0 + y + (at_start ? 0 : margin_value(pending))
			c.static_align = {}
			register_abs(c)
			continue
		}
		if s.float != .None {
			float_place(&floats, n, c, cw, y + (at_start ? 0 : margin_value(pending)), ch, x0, y0)
			continue
		}
		edges(c, cw)
		top := collapsed_margin(c, cw, false)
		bottom := collapsed_margin(c, cw, true)
		if at_start {
			// The margin moves the parent instead.
			at_start = false
			pending = {}
		} else do y += margin_value(margin_join(pending, top))
		if s.clear != .None do y = max(y, floats_bottom(&floats, s.clear))
		left, right := 0.0, cw
		if len(floats.list) > 0 && is_bfc(c) do left, right = float_edges(&floats, y, cw)
		w := resolve_width(c, right - left - c.mar[1] - c.mar[3], cw, s.display == .Table ? .Shrink : .Fill)
		free_space := right - left - w - c.mar[1] - c.mar[3]
		if free_space > 0 {
			auto_l, auto_r := s.margin[3].kind == .Auto, s.margin[1].kind == .Auto
			if auto_l && auto_r do c.mar[3], c.mar[1] = free_space / 2, free_space / 2
			else if auto_l || rtl && !auto_r do c.mar[3] += free_space
		}
		ml := c.mar[3]
		layout_box(c, w, resolve_height(c, ch), cw, ch)
		c.mar[3] = ml
		place(c, n, x0 + left + ml, y0 + y)
		if !is_nan(c.base_first) {
			if is_nan(n.base_first) do n.base_first = y0 + y + c.base_first
			n.base_last = y0 + y + (is_nan(c.base_last) ? c.base_first : c.base_last)
		}
		y += c.h
		pending = c.h == 0 && !is_bfc(c) ? margin_join(margin_join(pending, top), bottom) : bottom
		if c.h == 0 && !is_bfc(c) do y -= margin_value(top) > 0 ? margin_value(top) : 0
	}
	if !open_bottom && !at_start do y += margin_value(pending)
	if bfc do y = max(y, floats_bottom(&floats, .Both))
	if n.style.display == .Inline_Block && is_scroller(n.style) do n.base_last = NAN()
	return max(0, y)
}

// ---- absolute positioning ----

// Element whose padding box contains an absolutely positioned `n`; the document root for the viewport.
@(private)
containing_block :: proc(n: ^Node) -> ^Node {
	fixed := n.style.position == .Fixed
	for p := flat_parent(n); p != nil; p = flat_parent(p) {
		s := p.style
		if s == nil || p.kind == .Document do return n.doc.root
		if s.display == .Contents do continue
		if has_transform(s) || .Layout in s.contain || .Paint in s.contain do return p
		if !fixed && s.position != .Static do return p
	}
	return n.doc.root
}

// Node that owns the layout of boxes positioned by `cb`: an inline element delegates to its block container.
@(private = "file")
abs_owner :: proc(cb: ^Node) -> ^Node {
	if cb.kind == .Element && cb.style.display == .Inline && !is_replaced(cb) do return layout_parent(cb)
	return cb
}

@(private)
register_abs :: proc(n: ^Node) {
	owner := abs_owner(containing_block(n))
	if n.cb != nil && n.cb != owner do unregister_abs(n)
	if !slice.contains(owner.abs[:], n) {
		append(&owner.abs, n)
		queue_layout_root(n) // the owner may already be past its children
	} else if s := n.style; len_definite(s.inset[3]) == false && len_definite(s.inset[1]) == false || len_definite(s.inset[0]) == false && len_definite(s.inset[2]) == false {
		queue_layout_root(n) // the static position may have moved
	}
	n.cb = owner
}

@(private)
unregister_abs :: proc(n: ^Node) {
	if n.cb == nil do return
	if i, ok := slice.linear_search(n.cb.abs[:], n); ok do unordered_remove(&n.cb.abs, i)
}

@(private = "file")
layout_abs_children :: proc(n: ^Node) {
	list := slice.clone(n.abs[:], context.temp_allocator)
	for c in list {
		// Drop boxes that moved elsewhere since they were registered.
		valid := .Destroyed not_in c.flags && c.style != nil && c.style.display != .None && is_abs(c.style) && c.cb == n
		if valid {
			valid = false
			for p := flat_parent(c); p != nil; p = flat_parent(p) {
				if p.style != nil && p.style.display == .None do break
				if p == n {
					valid = true
					break
				}
			}
		}
		if !valid {
			if i, ok := slice.linear_search(n.abs[:], c); ok do unordered_remove(&n.abs, i)
			if .Destroyed not_in c.flags && c.cb == n do c.cb = nil
			continue
		}
		layout_abs(c)
	}
}

// Offset of `n`'s border box inside `up`, without scrolling.
@(private = "file")
offset_in :: proc(n, up: ^Node) -> (x, y: f64) {
	for p := n; p != nil && p != up; p = p.cb {
		x += p.x
		y += p.y
	}
	return
}

@(private)
layout_abs :: proc(n: ^Node) {
	owner := n.cb
	if owner == nil do return
	s := n.style
	cb := containing_block(n)
	area: Box
	if cb == owner {
		area = {owner.bord[3], owner.bord[0], owner.w - owner.bord[1] - owner.bord[3] - owner.bar_w, owner.h - owner.bord[0] - owner.bord[2] - owner.bar_h}
	} else {
		area = {cb.x + cb.bord[3], cb.y + cb.bord[0], cb.w - cb.bord[1] - cb.bord[3], cb.h - cb.bord[0] - cb.bord[2]}
	}
	edges(n, area.w)
	auto: [4]bool
	ins: [4]f64
	for i in 0 ..< 4 {
		auto[i] = !len_definite(s.inset[i])
		ins[i] = len_resolve(s.inset[i], i % 2 == 1 ? area.w : area.h)
	}
	sx, sy: f64
	if auto[3] && auto[1] || auto[0] && auto[2] {
		p := layout_parent(n)
		if p != nil && p != owner do sx, sy = offset_in(p, owner)
		sx += n.static_x
		sy += n.static_y
	}
	avail := area.w - n.mar[1] - n.mar[3]
	if !auto[3] do avail -= ins[3]
	if !auto[1] do avail -= ins[1]
	if auto[3] && auto[1] do avail = max(0, area.x + area.w - sx - n.mar[1] - n.mar[3])
	w := resolve_width(n, avail, area.w, !auto[3] && !auto[1] && !is_replaced(n) ? .Fill : .Shrink)
	h := resolve_height(n, area.h)
	if is_nan(h) && !auto[0] && !auto[2] && !is_replaced(n) && s.height.kind == .Auto {
		lo, hi := height_limits(n, area.h)
		h = clamp(max(0, area.h - ins[0] - ins[2] - n.mar[0] - n.mar[2]), lo, hi)
	}
	layout_box(n, w, h, area.w, area.h)
	x, y: f64
	switch {
	case !auto[3]:
		x = area.x + ins[3] + n.mar[3]
		if !auto[1] {
			free_space := area.w - ins[3] - ins[1] - w - n.mar[1] - n.mar[3]
			l, r := s.margin[3].kind == .Auto, s.margin[1].kind == .Auto
			if l && r do x += max(0, free_space / 2)
			else if l do x += free_space
		}
	case !auto[1]: x = area.x + area.w - ins[1] - n.mar[1] - w
	case: x = sx + n.mar[3] + (n.static_space.x - w - n.mar[1] - n.mar[3]) * f64(n.static_align.x)
	}
	switch {
	case !auto[0]:
		y = area.y + ins[0] + n.mar[0]
		if !auto[2] {
			free_space := area.h - ins[0] - ins[2] - n.h - n.mar[0] - n.mar[2]
			t, b := s.margin[0].kind == .Auto, s.margin[2].kind == .Auto
			if t && b do y += max(0, free_space / 2)
			else if t do y += free_space
		}
	case !auto[2]: y = area.y + area.h - ins[2] - n.mar[2] - n.h
	case: y = sy + n.mar[0] + (n.static_space.y - n.h - n.mar[0] - n.mar[2]) * f64(n.static_align.y)
	}
	place(n, owner, x, y)
}

// ---- scheduling ----

@(private = "file")
queue_layout_root :: proc(n: ^Node) {
	if !slice.contains(n.doc.layout_roots[:], n) do append(&n.doc.layout_roots, n)
	request_frame(n.doc)
}

// A box whose size cannot depend on its content: relayout stops here.
@(private = "file")
is_size_boundary :: proc(n: ^Node) -> bool {
	s := n.style
	if s == nil || .Laid_Out not_in n.flags || n.cb == nil do return false
	if s.display == .Inline || s.display == .Contents || s.display == .None do return false
	if .Size in s.contain && .Layout in s.contain do return true
	fixed :: proc(l: Length) -> bool {return l.kind == .Fixed && l.pct == 0}
	return s.overflow_x != .Visible && s.overflow_y != .Visible && fixed(s.width) && fixed(s.height)
}

// Schedules layout of `n` because its content or its own box properties changed.
@(private)
mark_layout :: proc(n: ^Node) {
	for c := n; c != nil; c = flat_parent(c) {
		already := c != n && .Layout_Dirty in c.flags && (c.style == nil || c.style.display != .Contents)
		c.flags += {.Layout_Dirty}
		c.flags -= {.Intrinsic_Valid, .Segs_Valid}
		if already do return
		if c.kind == .Document {
			queue_layout_root(c)
			return
		}
		if c.style != nil && is_abs(c.style) && c.cb != nil && .Laid_Out in c.flags {
			queue_layout_root(c)
			return
		}
		if c != n && is_size_boundary(c) {
			queue_layout_root(c)
			return
		}
	}
}

// Like mark_layout, but the parent has to place `n` again too.
@(private)
mark_layout_child :: proc(n: ^Node) {
	n.flags += {.Layout_Dirty}
	n.flags -= {.Intrinsic_Valid, .Segs_Valid}
	p := flat_parent(n)
	if p != nil do mark_layout(p)
}

// The set of rendered children of `n` changed.
@(private)
mark_children_layout :: proc(n: ^Node) {
	mark_layout(n)
	mark_stacking(n)
	mark_paint(n)
}

// Absolutely positioned `n`: only its insets changed.
@(private)
mark_position :: proc(n: ^Node, old: ^Style) {
	if n.cb == nil || .Laid_Out not_in n.flags || old == nil {
		mark_layout(n)
		return
	}
	// left/top in pixels before and after: move the box without layout.
	s := n.style
	plain :: proc(l: Length) -> bool {return l.kind == .Fixed && l.pct == 0}
	moved := .Layout_Dirty not_in n.flags
	dx, dy: f64
	for i in 0 ..< 4 {
		if s.inset[i] == old.inset[i] do continue
		if !plain(s.inset[i]) || !plain(old.inset[i]) || i == 1 && plain(s.inset[3]) || i == 2 && plain(s.inset[0]) {
			moved = false
			break
		}
		d := s.inset[i].px - old.inset[i].px
		switch i {
		case 0: dy = d; if len_definite(s.inset[2]) do moved = false
		case 1: dx = -d
		case 2: dy = -d
		case 3: dx = d; if len_definite(s.inset[1]) || !len_definite(s.width) do moved = false
		}
	}
	if !moved {
		mark_layout(n)
		return
	}
	n.x += dx
	n.y += dy
	touch_geometry(n)
	request_frame(n.doc)
}

// Forgets containing-block registrations below `n`; used when `n` stops or starts being a containing block.
@(private)
unplace_abs_subtree :: proc(n: ^Node) {
	unregister_abs(n)
	n.cb = nil
	if len(n.abs) == 0 do return
	for c in n.abs do if c.cb == n do c.cb = nil
	list := slice.clone(n.abs[:], context.temp_allocator)
	clear(&n.abs)
	for c in list do if .Destroyed not_in c.flags do mark_layout_child(c)
}

// Brings styles and layout up to date. Every geometry query calls this first, like browsers do.
layout_flush :: proc(doc: ^Document) {
	if doc.in_layout do return
	for _ in 0 ..< 5 {
		style_flush(doc)
		if len(doc.layout_roots) == 0 && !doc.viewport_dirty do break
		doc.in_layout = true
		doc.busy += 1
		if doc.viewport_dirty {
			doc.viewport_dirty = false
			doc.root.flags += {.Layout_Dirty}
			layout_box(doc.root, doc.width, doc.height, doc.width, doc.height)
		}
		for len(doc.layout_roots) > 0 {
			// Outer roots first: they usually lay the inner ones out as well.
			roots := slice.clone(doc.layout_roots[:], context.temp_allocator)
			clear(&doc.layout_roots)
			slice.stable_sort_by(roots, proc(a, b: ^Node) -> bool {return node_depth(a) < node_depth(b)})
			for r in roots {
				if .Destroyed in r.flags || .Layout_Dirty not_in r.flags && !(r.style != nil && is_abs(r.style)) do continue
				if r.kind == .Document {
					layout_box(r, doc.width, doc.height, doc.width, doc.height)
				} else if !is_rendered(r) {
					continue
				} else if is_abs(r.style) {
					if r.cb == nil do continue
					layout_abs(r)
				} else {
					k := r.laid
					layout_box(r, k.w, k.h, k.cb_w, k.cb_h)
				}
			}
		}
		doc.busy -= 1
		doc.in_layout = false
		if len(doc.containers) > 0 {
			list := slice.clone(doc.containers[:], context.temp_allocator)
			clear(&doc.containers)
			for c in list do if .Destroyed not_in c.flags do mark_container_users(c)
		}
		if !doc.style_dirty do break
	}
	scroll_clamp_all(doc)
	graveyard_sweep(doc)
}

@(private = "file")
node_depth :: proc(n: ^Node) -> (d: int) {
	for p := n; p != nil; p = flat_parent(p) do d += 1
	return
}

// Connected and not inside display:none.
is_rendered :: proc(n: ^Node) -> bool {
	for p := n; p != nil; p = flat_parent(p) {
		if p.kind == .Document do return true
		if p.kind == .Element && (p.style == nil || p.style.display == .None) do return false
	}
	return false
}

@(private = "file")
mark_container_users :: proc(n: ^Node) {
	it := flat_iter(n)
	for c in flat_next(&it) {
		if c.kind != .Element || c.style == nil do continue
		uses := c.style.uses_container
		if c.before != nil && c.before.style.uses_container do uses = true
		if c.after != nil && c.after.style.uses_container do uses = true
		if uses do mark_style(c, {.Style_Self})
		mark_container_users(c)
	}
}
