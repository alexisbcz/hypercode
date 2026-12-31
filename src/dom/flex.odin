// Flexible box layout.
package dom

import "core:math"
import "core:slice"

@(private = "file")
Item :: struct {
	node:           ^Node, // nil: run of text
	run:            ^Inline,
	mar:            [4]f64,
	auto:           [4]bool, // auto margins
	base, hypo:     f64, // main sizes of the border box
	lo, hi:         f64,
	main, cross:    f64,
	up:             f64, // outer top to baseline
	align:          Align,
	frozen:         bool,
	order:          i32,
}

@(private = "file")
is_blank_run :: proc(text: []u16) -> bool {
	for c in text do if c != ' ' && c != '\n' && c != '\t' && c != '\r' do return false
	return true
}

// Items of a flex or grid container: elements, or runs of text as anonymous boxes. Absolutely positioned children go to `abs`.
@(private)
Child_Item :: struct { node: ^Node, run: ^Inline }
@(private)
container_items :: proc(n: ^Node, abs: ^[dynamic]^Node) -> []Child_Item {
	kids := children_of(n)
	build := .Segs_Valid not_in n.flags
	old: []^Inline
	if build {
		old = slice.clone(n.segs[:], context.temp_allocator)
		clear(&n.segs)
	}
	out := make([dynamic]Child_Item, 0, len(kids), context.temp_allocator)
	seg := 0
	i := 0
	for i < len(kids) {
		c := kids[i]
		if c.kind != .Text {
			if is_abs(c.style) do append(abs, c)
			else do append(&out, Child_Item{node = c})
			i += 1
			continue
		}
		j := i
		blank := true
		for j < len(kids) && kids[j].kind == .Text {
			if !is_blank_run(kids[j].text) do blank = false
			j += 1
		}
		if !blank {
			if build {
				r := inline_new(n)
				r.anonymous = true
				space := true
				for k in kids[i:j] do inline_add(r, k, &space)
				append(&n.segs, r)
			}
			append(&out, Child_Item{run = n.segs[seg]})
			seg += 1
		}
		i = j
	}
	if build {
		for r in old do inline_free(n.doc, r)
		n.flags += {.Segs_Valid}
	}
	return out[:]
}

@(private = "file")
is_row :: proc(s: ^Style) -> bool {return s.flex_direction == .Row || s.flex_direction == .Row_Reverse}

@(private)
flex_intrinsic :: proc(n: ^Node) -> (min_w, max_w: f64) {
	s := n.style
	abs := make([dynamic]^Node, 0, 0, context.temp_allocator)
	items := container_items(n, &abs)
	gap := len_resolve(s.column_gap, 0)
	for it, i in items {
		a, b, m: f64
		if it.run != nil do a, b = inline_intrinsic(it.run)
		else {
			c := it.node
			cs := c.style
			a, b = intrinsic(c)
			m = len_resolve(cs.margin[1], 0) + len_resolve(cs.margin[3], 0)
			if is_row(s) {
				if cs.flex_basis.kind == .Fixed && cs.flex_basis.pct == 0 && cs.flex_basis.px > 0 {
					_, pad, bord := calc_edges(cs, 0)
					e := pad[1] + pad[3] + bord[1] + bord[3]
					v := cs.box_sizing == .Border_Box ? max(cs.flex_basis.px, e) : cs.flex_basis.px + e
					b = cs.flex_grow > 0 ? max(b, v) : v
				}
				if cs.flex_shrink == 0 && s.flex_wrap == .Nowrap do a = b
				else if is_scroller(cs) && cs.min_width.kind == .Auto {
					_, pad, bord := calc_edges(cs, 0)
					a = min(a, pad[1] + pad[3] + bord[1] + bord[3])
				}
			}
		}
		if is_row(s) {
			g := i > 0 ? gap : 0
			max_w += b + m + g
			min_w = s.flex_wrap == .Nowrap ? min_w + a + m + g : max(min_w, a + m)
		} else {
			min_w, max_w = max(min_w, a + m), max(max_w, b + m)
		}
	}
	return
}

@(private)
item_align :: proc(self, items: Align) -> Align {
	a := self == .Auto || self == .Normal ? items : self
	#partial switch a {
	case .Normal, .Auto: return .Stretch
	case .Self_Start, .Left: return .Start
	case .Self_End, .Right: return .End
	}
	return a
}

// Offsets for align-content / justify-content: position of the first item and extra space between items.
@(private)
distribute :: proc(a: Align, free_space: f64, count: int, reversed := false) -> (first, between: f64) {
	#partial switch a {
	case .Center: return free_space / 2, 0
	case .End, .Right: return reversed ? 0 : free_space, 0
	case .Flex_End: return free_space, 0
	case .Start, .Left: return reversed ? free_space : 0, 0
	case .Space_Between: return 0, count > 1 ? max(0, free_space) / f64(count - 1) : 0
	case .Space_Around:
		g := max(0, free_space) / f64(max(count, 1))
		return g / 2, g
	case .Space_Evenly:
		g := max(0, free_space) / f64(count + 1)
		return g, g
	}
	return 0, 0
}

@(private = "file")
hypothetical :: proc(it: ^Item) {it.hypo = max(it.lo, min(it.base, it.hi))}

// Flex base size and limits along a row.
@(private = "file")
prepare_row :: proc(it: ^Item, cw: f64) {
	if it.run != nil {
		a, b := inline_intrinsic(it.run)
		it.base, it.lo, it.hi = b, a, math.INF_F64
		hypothetical(it)
		return
	}
	c := it.node
	s := c.style
	extra := hpb(c)
	avail := cw - it.mar[1] - it.mar[3]
	basis := s.flex_basis
	if basis.kind == .Auto do basis = s.width
	v, ok := sized(c, basis, avail, cw)
	if !ok {
		if is_replaced(c) do v = resolve_width(c, avail, cw, .Shrink)
		else {
			_, b := intrinsic_content(c)
			v = b + extra
		}
	}
	it.base = max(v, extra)
	it.hi = math.INF_F64
	if m, has := sized(c, s.max_width, avail, cw); has do it.hi = max(m, extra)
	if m, has := sized(c, s.min_width, avail, cw); has do it.lo = max(m, extra)
	else if s.overflow_x == .Visible || s.overflow_x == .Clip {
		a, _ := intrinsic_content(c)
		it.lo = a + extra
		if w, definite := sized(c, s.width, avail, cw); definite do it.lo = min(it.lo, w)
		if is_replaced(c) do it.lo = min(it.lo, it.base)
		it.lo = min(it.lo, it.hi)
	} else do it.lo = extra
	it.hi = max(it.hi, it.lo)
	hypothetical(it)
}

// Same along a column; the cross size is already known.
@(private = "file")
prepare_column :: proc(it: ^Item, cw, ch: f64) {
	if it.run != nil {
		it.base = inline_layout(it.run, it.cross, 0, 0, nil, ch)
		it.lo, it.hi = it.base, math.INF_F64
		it.hypo = it.base
		return
	}
	c := it.node
	s := c.style
	extra := vpb(c)
	basis := s.flex_basis
	if basis.kind == .Auto do basis = s.height
	content := NAN()
	measure :: proc(c: ^Node, content: ^f64, w, cw, ch: f64) -> f64 {
		if is_nan(content^) {
			layout_box(c, w, NAN(), cw, ch)
			content^ = c.h
		}
		return content^
	}
	if len_definite(basis) && !(len_has_pct(basis) && is_nan(ch)) {
		v := len_resolve(basis, ch)
		it.base = s.box_sizing == .Border_Box ? max(v, extra) : max(0, v) + extra
	} else do it.base = measure(c, &content, it.cross, cw, ch)
	it.lo, it.hi = height_limits(c, ch)
	if !len_definite(s.min_height) && (s.overflow_y == .Visible || s.overflow_y == .Clip) {
		// Only items that could shrink below their content need the automatic minimum.
		own := resolve_height(c, ch)
		it.lo = measure(c, &content, it.cross, cw, ch)
		if !is_nan(own) do it.lo = min(it.lo, own)
		it.lo = min(it.lo, it.hi)
	}
	it.lo = max(it.lo, extra)
	it.hi = max(it.hi, it.lo)
	hypothetical(it)
}

@(private = "file")
resolve_flexible :: proc(items: []Item, avail, gap: f64, row: bool) {
	outer :: proc(it: ^Item, v: f64, row: bool) -> f64 {return v + (row ? it.mar[1] + it.mar[3] : it.mar[0] + it.mar[2])}
	grow :: proc(it: ^Item) -> f64 {return it.node == nil ? 0 : f64(it.node.style.flex_grow)}
	shrink :: proc(it: ^Item) -> f64 {return it.node == nil ? 1 : f64(it.node.style.flex_shrink)}
	gaps := gap * f64(len(items) - 1)
	total := gaps
	for &it in items do total += outer(&it, it.hypo, row)
	growing := total < avail
	for &it in items {
		it.main = it.hypo
		factor := growing ? grow(&it) : shrink(&it)
		it.frozen = factor == 0 || growing && it.base > it.hypo || !growing && it.base < it.hypo
	}
	space :: proc(items: []Item, avail, gaps: f64, row: bool) -> f64 {
		used := gaps
		for &it in items do used += outer(&it, it.frozen ? it.main : it.base, row)
		return avail - used
	}
	initial := space(items, avail, gaps, row)
	for _ in 0 ..= len(items) {
		free_space := space(items, avail, gaps, row)
		sum, scaled := 0.0, 0.0
		open := 0
		for &it in items do if !it.frozen {
			open += 1
			f := growing ? grow(&it) : shrink(&it)
			sum += f
			scaled += f * inner_base(&it, row)
		}
		if open == 0 do break
		if sum < 1 {
			v := initial * sum
			if abs(v) < abs(free_space) do free_space = v
		}
		violation := 0.0
		for &it in items do if !it.frozen {
			v := it.base
			if growing do v += free_space * grow(&it) / sum
			else if scaled > 0 do v += free_space * shrink(&it) * inner_base(&it, row) / scaled
			it.main = clamp(v, it.lo, it.hi)
			violation += it.main - v
		}
		for &it in items do if !it.frozen {
			v := it.base
			if growing do v += free_space * grow(&it) / sum
			else if scaled > 0 do v += free_space * shrink(&it) * inner_base(&it, row) / scaled
			if abs(violation) < 1e-9 || violation > 0 && it.main > v || violation < 0 && it.main < v do it.frozen = true
		}
		if abs(violation) < 1e-9 do break
	}
}

@(private = "file")
inner_base :: proc(it: ^Item, row: bool) -> f64 {
	if it.node == nil do return it.base
	return max(0, it.base - (row ? hpb(it.node) : vpb(it.node)))
}

// A relayout with the same but now definite height only matters when a child refers to it.
@(private)
height_matters :: proc(n: ^Node) -> bool {
	it := flat_iter(n)
	for c in flat_next(&it) do if c.kind == .Element && c.style != nil && (uses_pct_height(c.style) || c.style.display == .Contents) do return true
	return false
}

// Gives a content-sized box its final height.
@(private)
stretch_height :: proc(c: ^Node, w, h, cb_w, cb_h: f64) {
	if abs(c.h - h) < 1e-6 && !height_matters(c) do return
	layout_box(c, w, h, cb_w, cb_h)
}

@(private)
flex_layout :: proc(n: ^Node, cw, ch, min_ch, max_ch: f64) -> f64 {
	s := n.style
	x0, y0 := n.bord[3] + n.pad[3], n.bord[0] + n.pad[0]
	row := is_row(s)
	reverse := s.flex_direction == .Row_Reverse || s.flex_direction == .Column_Reverse
	rtl := s.direction == .Rtl
	abs_kids := make([dynamic]^Node, 0, 0, context.temp_allocator)
	source := container_items(n, &abs_kids)
	items := make([]Item, len(source), context.temp_allocator)
	ordered := false
	for src, i in source {
		it := &items[i]
		it.node, it.run = src.node, src.run
		it.align = item_align(.Auto, s.align_items)
		if it.node != nil {
			c := it.node
			edges(c, cw)
			it.mar = c.mar
			for k in 0 ..< 4 do it.auto[k] = c.style.margin[k].kind == .Auto
			it.align = item_align(c.style.align_self, s.align_items)
			it.order = c.style.order
			if it.order != 0 do ordered = true
		}
	}
	if ordered do slice.stable_sort_by(items, proc(a, b: Item) -> bool {return a.order < b.order})
	main_avail := row ? cw : ch
	main_gap := row ? len_resolve(s.column_gap, cw) : len_resolve(s.row_gap, is_nan(ch) ? 0 : ch)
	cross_gap := row ? len_resolve(s.row_gap, is_nan(ch) ? 0 : ch) : len_resolve(s.column_gap, cw)
	single := s.flex_wrap == .Nowrap

	for &it in items {
		if row {
			prepare_row(&it, cw)
			continue
		}
		// Column: the width comes first.
		room := cw - it.mar[1] - it.mar[3]
		if it.run != nil {
			_, b := inline_intrinsic(it.run)
			it.cross = it.align == .Stretch && single ? cw : min(cw, b)
		} else {
			fill := it.align == .Stretch && !it.auto[1] && !it.auto[3] && single
			it.cross = resolve_width(it.node, room, cw, fill && !is_replaced(it.node) ? .Fill : .Shrink)
		}
		prepare_column(&it, cw, ch)
	}

	// Lines.
	starts := make([dynamic]int, 0, 4, context.temp_allocator)
	append(&starts, 0)
	limit := is_nan(main_avail) ? max_ch : main_avail
	if !single {
		used := 0.0
		for &it, i in items {
			o := it.hypo + (row ? it.mar[1] + it.mar[3] : it.mar[0] + it.mar[2])
			if i > starts[len(starts) - 1] {
				if used + main_gap + o > limit + 0.01 {
					append(&starts, i)
					used = 0
				} else do used += main_gap
			}
			used += o
		}
	}
	append(&starts, len(items))
	line_count := len(starts) - 1
	Flex_Line :: struct { a, b: int, cross, up: f64 }
	lines := make([]Flex_Line, line_count, context.temp_allocator)
	main_used := 0.0
	for &l, li in lines {
		l.a, l.b = starts[li], starts[li + 1]
		part := items[l.a:l.b]
		if len(part) == 0 do continue
		avail := main_avail
		if is_nan(avail) {
			sum := main_gap * f64(len(part) - 1)
			for &it in part do sum += it.hypo + it.mar[0] + it.mar[2]
			avail = clamp(sum, min_ch, max(min_ch, max_ch))
		}
		resolve_flexible(part, avail, main_gap, row)
		sum := main_gap * f64(len(part) - 1)
		for &it in part do sum += it.main + (row ? it.mar[1] + it.mar[3] : it.mar[0] + it.mar[2])
		main_used = max(main_used, sum)
	}
	main_size := row ? cw : (is_nan(ch) ? clamp(main_used, min_ch, max(min_ch, max_ch)) : ch)

	// Cross sizes.
	cross_avail := row ? ch : cw
	for &l in lines {
		up, down := 0.0, 0.0
		for &it in items[l.a:l.b] {
			if row {
				if it.run != nil {
					it.cross = inline_layout(it.run, it.main, 0, 0, nil, ch)
					if len(it.run.lines) > 0 do it.up = it.run.lines[0].base
				} else {
					c := it.node
					h := resolve_height(c, ch)
					if is_nan(h) && it.align == .Stretch && !it.auto[0] && !it.auto[2] && single && !is_nan(ch) && !is_replaced(c) {
						lo, hi := height_limits(c, ch)
						h = clamp(max(ch - it.mar[0] - it.mar[2], vpb(c)), lo, hi)
					}
					layout_box(c, it.main, h, cw, ch)
					it.cross = c.h
					it.up = it.mar[0] + (is_nan(c.base_first) ? c.h + it.mar[2] : c.base_first)
				}
				outer := it.cross + it.mar[0] + it.mar[2]
				if it.align == .Baseline {
					up = max(up, it.up)
					down = max(down, outer - it.up)
				} else do l.cross = max(l.cross, outer)
			} else do l.cross = max(l.cross, it.cross + it.mar[1] + it.mar[3])
		}
		l.cross = max(l.cross, up + down)
		l.up = up
	}
	if single && line_count == 1 {
		if !is_nan(cross_avail) do lines[0].cross = cross_avail
		else do lines[0].cross = clamp(lines[0].cross, min_ch, max(min_ch, max_ch))
	}
	cross_used := cross_gap * f64(line_count - 1)
	for l in lines do cross_used += l.cross
	cross_size := is_nan(cross_avail) ? clamp(cross_used, min_ch, max(min_ch, max_ch)) : cross_avail
	free_cross := cross_size - cross_used
	cross_at, cross_between: f64
	if !single {
		if (s.align_content == .Normal || s.align_content == .Stretch) && free_cross > 0 {
			for &l in lines do l.cross += free_cross / f64(line_count)
		} else do cross_at, cross_between = distribute(s.align_content, free_cross, line_count)
	}

	// Positions.
	for &l, li in lines {
		part := items[l.a:l.b]
		used := main_gap * f64(len(part) - 1)
		autos := 0
		for &it in part {
			used += it.main + (row ? it.mar[1] + it.mar[3] : it.mar[0] + it.mar[2])
			for side in 0 ..< 4 do if it.auto[side] && (side % 2 == 1) == row do autos += 1
		}
		free_space := main_size - used
		at, between: f64
		auto_space := autos > 0 && free_space > 0 ? free_space / f64(autos) : 0
		flip := reverse != (row && rtl)
		if auto_space == 0 {
			jc := s.justify_content
			at, between = distribute(jc, free_space, len(part), reverse)
			if row && rtl && (jc == .Left || jc == .Right) do at, between = distribute(jc == .Left ? .End : .Start, free_space, len(part), reverse)
		}
		cross_pos := s.flex_wrap == .Wrap_Reverse ? cross_size - cross_at - l.cross : cross_at
		for &it in part {
			start_side, end_side := row ? 3 : 0, row ? 1 : 2
			if flip do start_side, end_side = end_side, start_side
			m0 := it.auto[start_side] ? auto_space : it.mar[start_side]
			m1 := it.auto[end_side] ? auto_space : it.mar[end_side]
			at += m0
			main_pos := flip ? main_size - at - it.main : at
			at += it.main + m1 + main_gap + between
			// Cross axis.
			c0, c1 := row ? 0 : 3, row ? 2 : 1
			if it.align == .Stretch && !it.auto[c0] && !it.auto[c1] && it.node != nil && !is_replaced(it.node) {
				c := it.node
				if row && c.style.height.kind == .Auto {
					lo, hi := height_limits(c, ch)
					it.cross = clamp(max(l.cross - it.mar[0] - it.mar[2], vpb(c)), lo, hi)
				} else if !row && c.style.width.kind == .Auto && !single {
					it.cross = clamp_width(c, l.cross - it.mar[1] - it.mar[3], l.cross, cw)
				}
			}
			room := l.cross - it.cross - it.mar[c0] - it.mar[c1]
			cross_off := it.mar[c0]
			switch {
			case it.auto[c0] && it.auto[c1]: cross_off += max(0, room / 2)
			case it.auto[c0]: cross_off += max(0, room)
			case it.auto[c1]:
			case:
				#partial switch it.align {
				case .Center: cross_off += room / 2
				case .End: cross_off += room
				case .Flex_End: if s.flex_wrap != .Wrap_Reverse do cross_off += room
				case .Flex_Start, .Stretch: if s.flex_wrap == .Wrap_Reverse || !row && rtl do cross_off += room
				case .Start: if !row && rtl do cross_off += room
				case .Baseline: if row do cross_off += l.up - it.up
				}
			}
			x := row ? main_pos : cross_pos + cross_off
			y := row ? cross_pos + cross_off : main_pos
			if it.run != nil {
				if !row do inline_layout(it.run, it.cross, 0, 0, nil, ch)
				inline_shift(it.run, x0 + x, y0 + y)
				if is_nan(n.base_first) && len(it.run.lines) > 0 {
					n.base_first = it.run.lines[0].base
					n.base_last = n.base_first
				}
				continue
			}
			c := it.node
			if row do stretch_height(c, it.main, it.cross, cw, ch)
			else if is_nan(ch) && abs(it.main - it.base) < 1e-6 && it.main == c.h && .Layout_Dirty not_in c.flags && c.laid.w == it.cross && !height_matters(c) {
				// already laid out at its content height
			} else do layout_box(c, it.cross, it.main, cw, ch)
			c.mar = it.mar
			if it.auto[start_side] do c.mar[start_side] = m0
			if it.auto[end_side] do c.mar[end_side] = m1
			place(c, n, x0 + x, y0 + y)
			if is_nan(n.base_first) && !is_nan(c.base_first) && li == 0 {
				n.base_first = c.y + c.base_first
				n.base_last = n.base_first
			}
		}
		cross_at += l.cross + cross_gap + cross_between
	}
	content := row ? cross_size : main_size
	for c in abs_kids {
		c.static_x, c.static_y = x0, y0
		c.static_space = {cw, is_nan(ch) ? content : ch}
		main_align := s.justify_content
		fraction :: proc(a: Align) -> f32 {
			#partial switch a {
			case .Center, .Space_Around, .Space_Evenly: return 0.5
			case .End, .Flex_End, .Right: return 1
			}
			return 0
		}
		m := fraction(main_align)
		if reverse do m = 1 - m
		x := fraction(item_align(c.style.align_self, s.align_items))
		c.static_align = row ? {m, x} : {x, m}
		register_abs(c)
	}
	return content
}
