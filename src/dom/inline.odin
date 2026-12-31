// Inline formatting: item collection, white space, line breaking, vertical alignment, ellipsis and simple bidi ordering.
package dom

import "core:math"
import "core:slice"
import "hc:gfx"

@(private)
Item_Kind :: enum u8 { Text, Tab, Open, Close, Atomic, Newline, Wbr, Abs, Float }

@(private)
Inline_Item :: struct {
	node:     ^Node, // text node or element
	style:    ^Style, // of the text's parent, or of the element; refreshed before each use, see refresh_styles
	sh:       ^Shaped,
	start:    i32, // DOM offset of the first unit
	n:        i32, // number of units (1 for tabs and newlines)
	offsets:  []i32, // DOM offset per unit (n + 1) when white space was collapsed; nil = identity
	kind:     Item_Kind,
	wraps:    bool,
	collapse: bool, // trailing spaces vanish at line ends
	block:    bool, // block-level box inside an inline: takes a line of its own
	w:        f64,
}

@(private)
Frag_Kind :: enum u8 { Text, Box, Atomic }
@(private)
Frag :: struct {
	node:        ^Node,
	style:       ^Style, // only valid during layout
	sh:          ^Shaped, // nil for tabs
	glyphs:      []gfx.Glyph,
	x, y, w, h:  f64, // relative to the owner's border box; text: the font's content area
	base:        f64, // baseline y
	gx:          f32, // x of the first glyph inside its run
	item, a, b:  i32, // units [a, b) of the item
	kind:        Frag_Kind,
	owned:       bool, // glyphs must be freed
	first, last: bool, // Box: contains the start / end edge
	hidden:      bool, // behind an ellipsis
}
@(private)
Line :: struct {
	y, h, base, x, w: f64,
	f0, f1:           i32,
	ellipsis_x:       f64, // NaN = none
}
@(private)
Pos :: struct { item, off: int }

// One run of inline content of a block container.
@(private)
Inline :: struct {
	owner:        ^Node,
	style:        ^Style, // owner's style
	items:        [dynamic]Inline_Item,
	frags:        [dynamic]Frag,
	lines:        [dynamic]Line,
	ellipsis:     ^Shaped,
	h:            f64,
	min_w, max_w: f64,
	has_rtl:      bool,
	anonymous:    bool, // item of a flex or grid container: text-overflow does not apply
	substance:    bool,
}

@(private)
inline_new :: proc(owner: ^Node) -> ^Inline {
	a := owner.doc.allocator
	r := new(Inline, a)
	r.owner = owner
	r.style = owner.style
	r.items.allocator = a
	r.frags.allocator = a
	r.lines.allocator = a
	return r
}

@(private = "file")
frags_clear :: proc(doc: ^Document, r: ^Inline) {
	for f in r.frags do if f.owned do delete(f.glyphs, doc.allocator)
	clear(&r.frags)
	clear(&r.lines)
}

@(private)
inline_free :: proc(doc: ^Document, r: ^Inline) {
	frags_clear(doc, r)
	for it in r.items {
		shaped_release(doc, it.sh)
		delete(it.offsets, doc.allocator)
		if it.node != nil && .Destroyed not_in it.node.flags && it.node.ifc == r do it.node.ifc = nil
	}
	shaped_release(doc, r.ellipsis)
	delete(r.items)
	delete(r.frags)
	delete(r.lines)
	free(r, doc.allocator)
}

@(private)
is_replaced :: proc(n: ^Node) -> bool {
	switch atom_string(n.tag) {
	case "img", "canvas", "svg", "input", "textarea": return true
	}
	return false
}

// ---- items ----

@(private)
inline_add :: proc(r: ^Inline, n: ^Node, prev_space: ^bool) {
	n.ifc = r
	n.first_frag = -1
	if n.kind == .Text {
		add_text(r, n, prev_space)
		return
	}
	s := n.style
	if s == nil || s.display == .None do return
	if s.display == .Contents {
		it := flat_iter(n)
		for c in flat_next(&it) do inline_add(r, c, prev_space)
		return
	}
	if is_abs(s) {
		append(&r.items, Inline_Item{kind = .Abs, node = n, style = s})
		return
	}
	if s.float != .None {
		append(&r.items, Inline_Item{kind = .Float, node = n, style = s})
		return
	}
	tag := atom_string(n.tag)
	if tag == "br" {
		append(&r.items, Inline_Item{kind = .Newline, node = n, style = s})
		r.substance = true
		prev_space^ = true
		return
	}
	if tag == "wbr" {
		append(&r.items, Inline_Item{kind = .Wbr, node = n, style = s})
		return
	}
	if s.display != .Inline || is_replaced(n) {
		append(&r.items, Inline_Item{kind = .Atomic, node = n, style = s, block = !is_inline_level(s)})
		r.substance = true
		prev_space^ = false
		return
	}
	append(&r.items, Inline_Item{kind = .Open, node = n, style = s})
	it := flat_iter(n)
	for c in flat_next(&it) do inline_add(r, c, prev_space)
	append(&r.items, Inline_Item{kind = .Close, node = n, style = s})
}

@(private = "file")
add_text :: proc(r: ^Inline, n: ^Node, prev_space: ^bool) {
	doc := n.doc
	p := flat_parent(n)
	if p == nil || p.style == nil || len(n.text) == 0 do return
	s := p.style
	ws := s.white_space
	collapse := ws == .Normal || ws == .Nowrap || ws == .Pre_Line
	wraps := ws != .Nowrap && ws != .Pre
	push :: proc(r: ^Inline, doc: ^Document, n: ^Node, s: ^Style, text: []u16, start: int, offsets: []i32, wraps, collapse: bool) {
		if len(text) == 0 do return
		sh := shape_text(doc, s, text_transformed(s, text))
		if sh.sides != nil do r.has_rtl = true
		append(&r.items, Inline_Item{kind = .Text, node = n, style = s, sh = sh, start = i32(start), n = i32(len(text)), offsets = offsets, wraps = wraps, collapse = collapse, w = sh.width})
		r.substance = true
	}
	if !collapse {
		start := 0
		for c, i in n.text {
			if c != '\n' && c != '\t' && c != '\r' do continue
			push(r, doc, n, s, n.text[start:i], start, nil, wraps, false)
			start = i + 1
			if c == '\r' && i + 1 < len(n.text) && n.text[i + 1] == '\n' do continue
			append(&r.items, Inline_Item{kind = c == '\t' ? .Tab : .Newline, node = n, style = s, start = i32(i), n = 1, wraps = wraps})
			r.substance = true
		}
		push(r, doc, n, s, n.text[start:], start, nil, wraps, false)
		prev_space^ = false
		return
	}
	// Collapse white space; remember where each kept unit came from.
	out := make([dynamic]u16, 0, len(n.text), context.temp_allocator)
	offs := make([dynamic]i32, 0, len(n.text) + 1, context.temp_allocator)
	first := 0
	flush :: proc(r: ^Inline, doc: ^Document, n: ^Node, s: ^Style, out: ^[dynamic]u16, offs: ^[dynamic]i32, end: int, wraps: bool) {
		if len(out) == 0 do return
		start := int(offs[0])
		identity := true
		for o, i in offs do if int(o) != start + i {
			identity = false
			break
		}
		if end != start + len(out) do identity = false
		m: []i32
		if !identity {
			append(offs, i32(end))
			m = slice.clone(offs[:], doc.allocator)
		}
		push(r, doc, n, s, out[:], start, m, wraps, true)
		clear(out)
		clear(offs)
	}
	for c, i in n.text {
		if c == '\n' && ws == .Pre_Line {
			flush(r, doc, n, s, &out, &offs, i, wraps)
			append(&r.items, Inline_Item{kind = .Newline, node = n, style = s, start = i32(i), n = 1, wraps = wraps})
			r.substance = true
			prev_space^ = true
			first = i + 1
			continue
		}
		if c == ' ' || c == '\n' || c == '\t' || c == '\r' {
			if prev_space^ do continue
			prev_space^ = true
			append(&out, ' ')
		} else {
			prev_space^ = false
			append(&out, c)
		}
		append(&offs, i32(i))
	}
	flush(r, doc, n, s, &out, &offs, len(n.text), wraps)
}

@(private)
item_dom_offset :: proc(it: ^Inline_Item, unit: int) -> int {
	if it.offsets != nil do return int(it.offsets[clamp(unit, 0, len(it.offsets) - 1)])
	return int(it.start) + unit
}

// Unit of the item at a DOM offset.
@(private)
item_unit :: proc(it: ^Inline_Item, offset: int) -> int {
	if it.offsets == nil do return clamp(offset - int(it.start), 0, int(it.n))
	for o, i in it.offsets do if int(o) >= offset do return i
	return int(it.n)
}

@(private = "file")
tab_advance :: proc(doc: ^Document, s: ^Style, x: f64) -> f64 {
	f := font_for(doc, s)
	w := s.tab_size < 0 ? f64(-s.tab_size) : f64(s.tab_size) * (f.space + f64(s.word_spacing))
	if w <= 0 do return 0
	next := (math.floor(x / w + 1e-6) + 1) * w
	if next - x < f.space * 0.5 && s.tab_size > 1 do next += w
	return next - x
}

// Horizontal margin + border + padding of an inline box edge.
@(private = "file")
edge_width :: proc(n: ^Node, end: bool) -> f64 {
	side := end ? 1 : 3
	return n.mar[side] + n.bord[side] + n.pad[side]
}

// The same without a containing width, and without touching the node.
@(private = "file")
edge_intrinsic :: proc(s: ^Style, end: bool) -> f64 {
	side := end ? 1 : 3
	return len_resolve(s.margin[side], 0) + border_used(s, side) + len_resolve(s.padding[side], 0)
}

// Styles are replaced when only colors change, so the pointers of an older layout may be stale.
@(private = "file")
refresh_styles :: proc(r: ^Inline) {
	r.style = r.owner.style
	for &it in r.items do it.style = frag_style(it.node, r)
}

// Current style of a text node or inline element of a run.
@(private)
frag_style :: proc(n: ^Node, r: ^Inline) -> ^Style {
	if n.kind == .Text {
		p := flat_parent(n)
		return p == nil || p.style == nil ? r.owner.style : p.style
	}
	return n.style == nil ? r.owner.style : n.style
}

// ---- intrinsic widths ----

@(private)
inline_intrinsic :: proc(r: ^Inline) -> (min_w, max_w: f64) {
	doc := r.owner.doc
	refresh_styles(r)
	line, word: f64
	pending_space: f64 // trailing space does not count at the end of a word or line
	prev: u16
	end_word :: proc(word: ^f64, m: ^f64) {
		m^ = max(m^, word^)
		word^ = 0
	}
	for &it in r.items {
		switch it.kind {
		case .Text:
			sh := it.sh
			anywhere := it.style.overflow_wrap == .Anywhere || it.style.word_break == .Break_Word
			if !it.wraps {
				word += pending_space + it.w
				line += it.w
				pending_space = 0
				prev = sh.text[len(sh.text) - 1]
				continue
			}
			for c, i in sh.text {
				w := f64(sh.xs[i + 1] - sh.xs[i])
				if prev != 0 && (can_break(prev, c, it.style.word_break) || anywhere && !is_cluster_extend(c)) {
					end_word(&word, &min_w)
					pending_space = 0
				}
				if c == ' ' && it.collapse {
					pending_space += w
				} else {
					word += pending_space + w
					pending_space = 0
				}
				line += w
				prev = c
			}
		case .Tab:
			w := tab_advance(doc, it.style, line)
			line += w
			word += w
			prev = '\t'
		case .Open, .Close:
			w := edge_intrinsic(it.style, it.kind == .Close)
			word += w
			line += w
		case .Atomic:
			a, b := intrinsic(it.node)
			m := len_resolve(it.style.margin[1], 0) + len_resolve(it.style.margin[3], 0)
			if r.style.white_space != .Nowrap && r.style.white_space != .Pre do end_word(&word, &min_w)
			word += a + m
			if it.block {
				max_w = max(max_w, line - pending_space, b + m)
				line = 0
			} else do line += b + m
			if r.style.white_space != .Nowrap && r.style.white_space != .Pre do end_word(&word, &min_w)
			prev = 0
			pending_space = 0
		case .Newline:
			end_word(&word, &min_w)
			max_w = max(max_w, line - pending_space)
			line, pending_space = 0, 0
			prev = 0
		case .Wbr:
			end_word(&word, &min_w)
			prev = 0
		case .Float:
			a, b := intrinsic(it.node)
			m := len_resolve(it.style.margin[1], 0) + len_resolve(it.style.margin[3], 0)
			min_w = max(min_w, a + m)
			line += b + m
		case .Abs:
		}
	}
	min_w = max(min_w, word)
	max_w = max(max_w, line - pending_space)
	indent := len_resolve(r.style.text_indent, 0)
	return max(0, min_w), max(0, max_w + indent)
}

// ---- line layout ----

@(private = "file")
Open_Box :: struct { node: ^Node, style: ^Style, frag: int, shift: f64, asc, desc: f64 }

@(private = "file")
text_extent :: proc(doc: ^Document, s: ^Style) -> (top, bottom, asc, desc: f64) {
	f := font_for(doc, s)
	lh := line_height_px(doc, s)
	half := (lh - f.ascent - f.descent) / 2
	// Whole pixels above the baseline keep text on the pixel grid.
	up := math.floor(half + f.ascent + 0.5)
	return up, lh - up, f.ascent, f.descent
}

// How far a box is moved down relative to its parent's baseline.
@(private = "file")
vertical_shift :: proc(doc: ^Document, s: ^Style, parent: ^Open_Box, above, below: f64) -> f64 {
	switch s.vertical_align {
	case .Baseline, .Top, .Bottom: return 0
	case .Sub: return f64(parent.style.font_size) * 0.2
	case .Super: return -f64(parent.style.font_size) * 0.34
	case .Length: return -f64(s.vertical_len)
	case .Middle: return (above - below) / 2 - font_for(doc, parent.style).ex / 2
	case .Text_Top: return above - parent.asc
	case .Text_Bottom: return parent.desc - below
	}
	return 0
}

// Whether a line may break between two neighbours: the nearest box around both decides.
@(private = "file")
wraps_between :: proc(a, b: ^Node) -> bool {
	for p := flat_parent(a); p != nil; p = flat_parent(p) do if contains_composed(p, b) {
		return p.style == nil || p.style.white_space != .Nowrap && p.style.white_space != .Pre
	}
	return true
}

// Finds where the line starting at `from` ends. `hard` = ended by a newline (which is consumed).
@(private = "file")
line_end :: proc(r: ^Inline, from: Pos, avail, indent: f64) -> (end: Pos, hard: bool) {
	doc := r.owner.doc
	EPS :: 0.01
	x := indent
	brk := Pos{-1, 0}
	prev: u16
	started := false // something visible is on the line
	i := from.item
	off := from.off
	for i < len(r.items) {
		it := &r.items[i]
		switch it.kind {
		case .Text:
			sh := it.sh
			if !it.wraps {
				if started && prev == ' ' && i > from.item && wraps_between(r.items[i - 1].node, it.node) do brk = {i, off}
				w := f64(sh.xs[it.n] - sh.xs[off])
				if x + w > avail + EPS && brk.item >= 0 do return brk, false
				x += w
				started = true
				prev = sh.text[it.n - 1]
				break
			}
			x0 := f64(sh.xs[off])
			anywhere := it.style.overflow_wrap != .Normal || it.style.word_break == .Break_Word || it.style.word_break == .Break_All || it.style.white_space == .Break_Spaces
			for k in off ..< int(it.n) {
				c := sh.text[k]
				if started && prev != 0 && can_break(prev, c, it.style.word_break) do brk = {i, k}
				hangs := c == ' ' && it.style.white_space != .Break_Spaces
				if !hangs && x + f64(sh.xs[k + 1]) - x0 > avail + EPS {
					if brk.item >= 0 do return brk, false
					if anywhere && started && !is_cluster_extend(c) && !(i == from.item && k == from.off) do return {i, k}, false
				}
				started = true
				prev = c
			}
			x += f64(sh.xs[it.n]) - x0
		case .Tab:
			w := tab_advance(doc, it.style, x - indent)
			if it.wraps && started && x + w > avail + EPS do return {i, 0}, false
			x += w
			started = true
			prev = '\t'
		case .Open, .Close: x += edge_width(it.node, it.kind == .Close)
		case .Atomic:
			can_wrap := r.style.white_space != .Nowrap && r.style.white_space != .Pre
			if it.block && started do return {i, 0}, false
			if started && can_wrap do brk = {i, 0}
			w := it.node.w + it.node.mar[1] + it.node.mar[3]
			if x + w > avail + EPS && brk.item >= 0 && started do return brk, false
			x += w
			started = true
			prev = can_wrap ? 0x200b : 0
			if it.block do return {i + 1, 0}, false
		case .Newline: return {i + 1, 0}, true
		case .Wbr: if started do brk = {i + 1, 0}
		case .Abs, .Float:
		}
		i += 1
		off = 0
	}
	return {i, 0}, false
}

// Lays the run out in `cw` starting at (x0, y0) relative to the owner's border box. Returns the height.
@(private)
inline_layout :: proc(r: ^Inline, cw, x0, y0: f64, floats: ^Floats, cb_h: f64) -> f64 {
	doc := r.owner.doc
	frags_clear(doc, r)
	refresh_styles(r)
	r.h = 0
	if len(r.items) == 0 do return 0
	for &it in r.items do it.node.first_frag = -1
	for &it in r.items do #partial switch it.kind {
	case .Open:
		edges(it.node, cw)
		it.node.cb = r.owner
	case .Atomic:
		c := it.node
		edges(c, cw)
		w := resolve_width(c, cw - c.mar[1] - c.mar[3], cw, it.block ? .Fill : .Shrink)
		layout_box(c, w, resolve_height(c, cb_h), cw, cb_h)
	}
	s := r.style
	root := Open_Box{style = s, frag = -1}
	root_top, root_bottom: f64
	root_top, root_bottom, root.asc, root.desc = text_extent(doc, s)
	open := make([dynamic]Open_Box, 0, 8, context.temp_allocator)
	append(&open, root)
	y := y0
	from := Pos{0, 0}
	first := true
	for from.item < len(r.items) {
		left, right := 0.0, cw
		if floats != nil do left, right = float_edges(floats, y - y0 + floats.origin, cw)
		// Floats at the start of the line take their space first.
		for i := from.item; i < len(r.items) && floats != nil; i += 1 {
			it := &r.items[i]
			if it.kind == .Float {
				float_place(floats, r.owner, it.node, cw, y - y0 + floats.origin, cb_h, x0, y0 - floats.origin)
				left, right = float_edges(floats, y - y0 + floats.origin, cw)
			} else if it.kind != .Abs do break
		}
		indent := first ? len_resolve(s.text_indent, cw) : 0
		end, _ := line_end(r, from, right - left, indent)
		if end == from do end = {from.item + 1, 0}
		h := emit_line(r, from, end, x0 + left, y, right - left, indent, &open, root_top, root_bottom)
		// Floats in the middle of the line go below it or beside it when there is room.
		for i in from.item ..< min(end.item + 1, len(r.items)) do if r.items[i].kind == .Float && floats != nil {
			if r.items[i].node.cb == nil || !floats_has(floats, r.items[i].node) do float_place(floats, r.owner, r.items[i].node, cw, y - y0 + floats.origin, cb_h, x0, y0 - floats.origin)
		}
		y += h
		from = end
		// Spaces after a soft break belong to neither line.
		for from.item < len(r.items) && from.off > 0 {
			it := &r.items[from.item]
			if it.kind != .Text || !it.wraps || it.style.white_space == .Break_Spaces do break
			if from.off >= int(it.n) {
				from = {from.item + 1, 0}
				continue
			}
			if !it.collapse || it.sh.text[from.off] != ' ' do break
			from.off += 1
		}
		first = false
	}
	r.h = y - y0
	finish_boxes(r)
	return r.h
}

@(private = "file")
emit_line :: proc(r: ^Inline, from, end: Pos, x0, y, avail, indent: f64, open: ^[dynamic]Open_Box, root_top, root_bottom: f64) -> f64 {
	doc := r.owner.doc
	f0 := len(r.frags)
	x := x0 + indent
	above, below := root_top, root_bottom
	substance := false
	grow :: proc(above, below: ^f64, up, down, shift: f64) {
		above^ = max(above^, up - shift)
		below^ = max(below^, down + shift)
	}
	for &o, i in open do if i > 0 {
		o.frag = len(r.frags)
		append(&r.frags, Frag{node = o.node, style = o.style, kind = .Box, x = x, w = 0, base = o.shift, item = -1})
	}
	tallest := 0.0 // of top/bottom aligned boxes
	last_text := -1
	for i in from.item ..= end.item {
		if i >= len(r.items) || i == end.item && end.off == 0 do break
		it := &r.items[i]
		top := &open[len(open) - 1]
		switch it.kind {
		case .Text:
			a := i == from.item ? from.off : 0
			b := i == end.item ? end.off : int(it.n)
			if a >= b do continue
			f := Frag{node = it.node, style = it.style, sh = it.sh, kind = .Text, item = i32(i), a = i32(a), b = i32(b), x = x, base = top.shift}
			f.w = f64(it.sh.xs[b] - it.sh.xs[a])
			if it.node.first_frag < 0 do it.node.first_frag = i32(len(r.frags))
			last_text = len(r.frags)
			append(&r.frags, f)
			x += f.w
			substance = true
		case .Tab:
			f := Frag{node = it.node, style = it.style, kind = .Text, item = i32(i), a = 0, b = 1, x = x, base = top.shift}
			f.w = tab_advance(doc, it.style, x - x0 - indent)
			if it.node.first_frag < 0 do it.node.first_frag = i32(len(r.frags))
			append(&r.frags, f)
			x += f.w
			substance = true
			last_text = -1
		case .Newline:
			// A zero-width fragment gives carets and ranges a position at the end of the line.
			f := Frag{node = it.node, style = it.style, kind = .Text, item = i32(i), a = 0, b = 1, x = x, base = top.shift}
			if it.node.first_frag < 0 do it.node.first_frag = i32(len(r.frags))
			append(&r.frags, f)
			substance = true
		case .Open:
			o := Open_Box{node = it.node, style = it.style, frag = len(r.frags)}
			up, down: f64
			up, down, o.asc, o.desc = text_extent(doc, it.style)
			o.shift = top.shift + vertical_shift(doc, it.style, top, up, down)
			grow(&above, &below, up, down, o.shift)
			n := it.node
			if n.pad[1] + n.pad[3] + n.bord[1] + n.bord[3] + n.mar[1] + n.mar[3] != 0 do substance = true
			x += n.mar[3]
			n.first_frag = i32(len(r.frags))
			append(&r.frags, Frag{node = n, style = it.style, kind = .Box, x = x, base = o.shift, item = i32(i), first = true})
			x += n.bord[3] + n.pad[3]
			append(open, o)
		case .Close:
			n := it.node
			x += n.pad[1] + n.bord[1]
			if len(open) > 1 {
				o := pop(open)
				f := &r.frags[o.frag]
				f.w = x - f.x
				f.last = true
			}
			x += n.mar[1]
		case .Atomic:
			n := it.node
			up := is_nan(n.base_last) ? n.h + n.mar[2] : n.base_last
			up += n.mar[0]
			down := n.h + n.mar[0] + n.mar[2] - up
			f := Frag{node = n, style = it.style, kind = .Atomic, item = i32(i), x = x + n.mar[3], w = n.w, h = n.h}
			if it.style.vertical_align == .Top || it.style.vertical_align == .Bottom {
				tallest = max(tallest, up + down)
				f.base = 0
			} else {
				f.base = top.shift + vertical_shift(doc, it.style, top, up, down)
				grow(&above, &below, up, down, f.base)
			}
			n.first_frag = i32(len(r.frags))
			f.y = up // distance from the top margin edge to the baseline, resolved below
			append(&r.frags, f)
			x += n.w + n.mar[1] + n.mar[3]
			substance = true
			last_text = -1
		case .Abs:
			n := it.node
			n.static_x, n.static_y = x, y
			n.static_align = {}
			register_abs(n)
		case .Float, .Wbr:
		}
	}
	// Collapsible trailing spaces have no width.
	if last_text >= 0 {
		f := &r.frags[last_text]
		it := &r.items[f.item]
		if it.collapse && it.wraps || it.collapse && end.item >= len(r.items) {
			b := f.b
			for b > f.a && it.sh.text[b - 1] == ' ' do b -= 1
			cut := f64(it.sh.xs[f.b] - it.sh.xs[b])
			if cut > 0 {
				f.w -= cut
				f.b = b
				x -= cut
			}
		}
	}
	for &o, i in open do if i > 0 do r.frags[o.frag].w = x - r.frags[o.frag].x
	if !substance {
		// Only collapsed white space or empty inline boxes: the line has no height.
		for &f in r.frags[f0:] do f.y, f.h, f.base = y, 0, y
		append(&r.lines, Line{y = y, x = x0, f0 = i32(f0), f1 = i32(len(r.frags)), base = y, ellipsis_x = NAN()})
		return 0
	}
	if above + below < tallest do below = tallest - above
	h := above + below
	base := y + above
	for &f in r.frags[f0:] {
		switch f.kind {
		case .Text, .Box:
			fi := font_for(doc, f.style)
			f.base += base
			f.y = f.base - fi.ascent
			f.h = fi.ascent + fi.descent
			if f.kind == .Box {
				f.y -= f.node.pad[0] + f.node.bord[0]
				f.h += f.node.pad[0] + f.node.bord[0] + f.node.pad[2] + f.node.bord[2]
			}
		case .Atomic:
			n := f.node
			#partial switch f.style.vertical_align {
			case .Top: f.y = y + n.mar[0]
			case .Bottom: f.y = y + h - n.mar[2] - n.h
			case: f.y = base + f.base - f.y + n.mar[0]
			}
			f.base = base
		}
	}
	line := Line{y = y, h = h, base = base, f0 = i32(f0), f1 = i32(len(r.frags)), w = x - x0, ellipsis_x = NAN()}
	if r.has_rtl do reorder_line(r, f0, x0 + indent)
	align_line(r, &line, x0, avail)
	for &f in r.frags[f0:] {
		if f.kind == .Text && f.sh != nil do f.glyphs, f.gx, f.owned = shaped_glyphs(doc, f.sh, int(f.a), int(f.b))
		if f.kind == .Atomic do place(f.node, r.owner, f.x, f.y)
	}
	append(&r.lines, line)
	return h
}

// Reverses the order of adjacent right-to-left fragments (one embedding level; runs themselves are ordered by the shaper).
@(private = "file")
reorder_line :: proc(r: ^Inline, f0: int, x0: f64) {
	rtl_base := r.style.direction == .Rtl
	Dir :: enum { Neutral, Ltr, Rtl }
	direction :: proc(f: ^Frag) -> Dir {
		if f.kind != .Text || f.sh == nil do return .Neutral
		for c in f.sh.text[f.a:f.b] {
			if is_rtl_char(c) do return .Rtl
			if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c > 0x7f && !(c >= 0x2000 && c < 0x2070) do return .Ltr
		}
		return .Neutral
	}
	idx := make([dynamic]int, 0, 16, context.temp_allocator)
	for i in f0 ..< len(r.frags) do if r.frags[i].kind == .Text do append(&idx, i)
	i := 0
	for i < len(idx) {
		if direction(&r.frags[idx[i]]) != .Rtl {
			i += 1
			continue
		}
		j, end := i, i
		for j < len(idx) {
			d := direction(&r.frags[idx[j]])
			if d == .Ltr do break
			if d == .Rtl || rtl_base do end = j
			j += 1
		}
		if end > i {
			left := r.frags[idx[i]].x
			#reverse for k in idx[i:end + 1] {
				r.frags[k].x = left
				left += r.frags[k].w
			}
		}
		i = end + 1
	}
}

@(private = "file")
align_line :: proc(r: ^Inline, line: ^Line, x0, avail: f64) {
	doc := r.owner.doc
	s := r.style
	rtl := s.direction == .Rtl
	free_space := avail - line.w
	shift := 0.0
	align := s.text_align
	if align == .Start do align = rtl ? .Right : .Left
	if align == .End do align = rtl ? .Left : .Right
	#partial switch align {
	case .Center: shift = free_space / 2
	case .Right: shift = free_space
	}
	if free_space < 0 do shift = rtl ? free_space : 0 // overflow goes to the end side
	if shift != 0 do for &f in r.frags[line.f0:line.f1] do f.x += shift
	line.x = x0 + shift
	if free_space >= -0.5 || r.anonymous || s.text_overflow != .Ellipsis || s.overflow_x == .Visible do return
	if r.ellipsis == nil {
		dots := []u16{0x2026}
		r.ellipsis = shape_text(doc, s, dots)
	}
	ew := r.ellipsis.width
	lo, hi := x0, x0 + avail
	if rtl do lo += ew
	else do hi -= ew
	line.ellipsis_x = rtl ? x0 : hi
	any_left := false
	edge := rtl ? x0 + avail : x0
	for &f in r.frags[line.f0:line.f1] {
		if f.x >= lo - 0.01 && f.x + f.w <= hi + 0.01 {
			if f.kind != .Box {
				any_left = true
				edge = rtl ? min(edge, f.x) : max(edge, f.x + f.w)
			}
			continue
		}
		if f.kind == .Box do continue
		if f.kind == .Atomic || f.sh == nil || f.x >= hi || f.x + f.w <= lo {
			f.hidden = true
			continue
		}
		// Keep the characters that fit completely.
		xs := f.sh.xs
		if rtl {
			a := f.a
			for a < f.b && f.x + f64(xs[a] - xs[f.a]) < lo do a += 1
			f.x += f64(xs[a] - xs[f.a])
			f.w = f64(xs[f.b] - xs[a])
			f.a = a
		} else {
			b := f.b
			for b > f.a && f.x + f64(xs[b] - xs[f.a]) > hi do b -= 1
			f.b = b
			f.w = f64(xs[b] - xs[f.a])
		}
		if f.a >= f.b do f.hidden = true
		else {
			any_left = true
			edge = rtl ? min(edge, f.x) : max(edge, f.x + f.w)
		}
	}
	// The ellipsis follows the last visible character.
	if any_left || !rtl do line.ellipsis_x = rtl ? edge - ew : edge
}

// Boxes of inline elements and text nodes: the union of their fragments, relative to the owner.
@(private = "file")
finish_boxes :: proc(r: ^Inline) {
	for &it in r.items do if it.kind == .Open || it.kind == .Text || it.kind == .Tab || it.kind == .Newline {
		n := it.node
		n.cb = r.owner
		n.x, n.y, n.w, n.h = 0, 0, 0, 0
		n.flags -= {.Layout_Dirty}
		n.flags += {.Laid_Out}
	}
	seen := make(map[^Node]Box, 16, context.temp_allocator)
	for f in r.frags do if f.kind != .Atomic {
		b := Box{f.x, f.y, f.w, f.h}
		if old, ok := seen[f.node]; ok {
			x, y := min(old.x, b.x), min(old.y, b.y)
			b = {x, y, max(old.x + old.w, b.x + b.w) - x, max(old.y + old.h, b.y + b.h) - y}
		}
		seen[f.node] = b
	}
	for n, b in seen do n.x, n.y, n.w, n.h = b.x, b.y, b.w, b.h
}

// Moves a laid out run.
@(private)
inline_shift :: proc(r: ^Inline, dx, dy: f64) {
	if dx == 0 && dy == 0 do return
	for &f in r.frags {
		f.x += dx
		f.y += dy
		f.base += dy
		if f.kind == .Atomic do place(f.node, r.owner, f.x, f.y)
	}
	for &l in r.lines {
		l.x += dx
		l.y += dy
		l.base += dy
		if !is_nan(l.ellipsis_x) do l.ellipsis_x += dx
	}
	finish_boxes(r)
}
