// Grid layout with subgrid, and tables on top of the same track sizing.
package dom

import "core:math"
import "core:slice"

@(private = "file")
Sizing :: struct { base, growth: f64, min, max: Track_Size, fit: f64, is_fit, collapsed: bool }

// Size an item asks of the tracks it spans.
@(private = "file")
Ask :: struct { at, span: int, auto_min, min, max: f64 }

@(private = "file")
Cell :: struct {
	node: ^Node,
	run:  ^Inline,
	r, c: int, // first row and column
	rs, cs: int, // spans
	order: i32,
}

@(private = "file")
Grid :: struct {
	node:       ^Node,
	style:      ^Style,
	cells:      []Cell,
	abs:        [dynamic]^Node,
	rows, cols: int, // track counts
	row0, col0: int, // implicit tracks before the explicit grid
	xrows, xcols: int, // explicit track counts
	row_tracks, col_tracks: []Track,
	col_sizes, col_pos: []f64,
	row_sizes, row_pos: []f64,
	col_gap, row_gap: f64,
	table_rows: []^Node,
	table:      bool,
}

// ---- track sizing ----

@(private = "file")
sizing_init :: proc(tr: Track, avail: f64) -> (s: Sizing) {
	s.min, s.max = tr.min, tr.max
	s.is_fit = bool(tr.is_fit)
	if s.is_fit do s.fit = len_resolve(tr.fit, is_nan(avail) ? math.INF_F64 : avail)
	if s.min.kind == .Length && len_has_pct(s.min.len) && is_nan(avail) do s.min = {}
	if s.max.kind == .Length && len_has_pct(s.max.len) && is_nan(avail) do s.max = {}
	if s.min.kind == .Length do s.base = max(0, len_resolve(s.min.len, avail))
	s.growth = math.INF_F64
	if s.max.kind == .Length do s.growth = max(s.base, len_resolve(s.max.len, avail))
	return
}

// Resolves track sizes. avail NaN: max-content sizing; `min_content`: as small as possible.
@(private = "file")
size_tracks :: proc(tr: []Sizing, asks: []Ask, gap, avail: f64, min_content, stretch: bool, floor := 0.0) {
	want :: proc(k: Track_Kind, a: Ask) -> f64 {
		#partial switch k {
		case .Min_Content: return a.min
		case .Max_Content: return a.max
		}
		return a.auto_min
	}
	for a in asks do if a.span == 1 {
		t := &tr[a.at]
		if t.collapsed do continue
		if t.min.kind != .Length do t.base = max(t.base, min_content && t.min.kind == .Auto ? a.auto_min : want(t.min.kind, a))
		if t.max.kind != .Length && t.max.kind != .Fr {
			g := t.max.kind == .Min_Content ? a.min : a.max
			if t.is_fit do g = min(g, max(t.fit, a.auto_min))
			t.growth = t.growth == math.INF_F64 ? g : max(t.growth, g)
		}
	}
	for &t in tr do if t.growth != math.INF_F64 do t.growth = max(t.growth, t.base)
	spanning := make([dynamic]Ask, 0, 4, context.temp_allocator)
	for a in asks do if a.span > 1 do append(&spanning, a)
	slice.stable_sort_by(spanning[:], proc(a, b: Ask) -> bool {return a.span < b.span})
	for a in spanning {
		part := tr[a.at:a.at + a.span]
		gaps := gap * f64(a.span - 1)
		has_fr := false
		for t in part do if t.max.kind == .Fr do has_fr = true
		used, grown := gaps, gaps
		n, m := 0, 0
		for t in part {
			used += t.base
			grown += t.growth == math.INF_F64 ? t.base : t.growth
			if t.min.kind != .Length && (!has_fr || t.max.kind == .Fr) do n += 1
			if t.max.kind != .Length && t.max.kind != .Fr do m += 1
		}
		needs := a.auto_min
		for t in part do if t.min.kind == .Min_Content || t.min.kind == .Max_Content do needs = max(needs, want(t.min.kind, a))
		if extra := needs - used; extra > 0 && n > 0 {
			for &t in part do if t.min.kind != .Length && (!has_fr || t.max.kind == .Fr) do t.base += extra / f64(n)
		}
		if !has_fr && m > 0 {
			extra := max(0, a.max - grown)
			for &t in part do if t.max.kind != .Length && t.max.kind != .Fr {
				if t.growth == math.INF_F64 do t.growth = t.base
				t.growth += extra / f64(m)
			}
		}
		for &t in part do if t.growth != math.INF_F64 do t.growth = max(t.growth, t.base)
	}
	for &t in tr do if t.growth == math.INF_F64 do t.growth = t.base
	total := gap * f64(max(0, len(tr) - 1))
	for t in tr do total += t.base
	if min_content do return
	// Maximize.
	if is_nan(avail) {
		for &t in tr do if t.max.kind != .Fr do t.base = t.growth
	} else {
		free_space := avail - total
		for free_space > 1e-6 {
			n := 0
			step := free_space
			for t in tr do if t.max.kind != .Fr && t.growth > t.base + 1e-9 {
				n += 1
				step = min(step, t.growth - t.base)
			}
			if n == 0 do break
			step = min(step, free_space / f64(n))
			for &t in tr do if t.max.kind != .Fr && t.growth > t.base + 1e-9 {
				t.base += step
				free_space -= step
			}
		}
	}
	// Flexible tracks.
	fr_sum := 0.0
	for t in tr do if t.max.kind == .Fr && !t.collapsed do fr_sum += t.max.fr
	room := avail
	if is_nan(avail) && floor > 0 do room = floor
	if fr_sum > 0 {
		fr := 0.0
		if is_nan(avail) {
			for t in tr do if t.max.kind == .Fr && t.max.fr > 0 do fr = max(fr, t.base / max(1, t.max.fr))
			for a in asks {
				f, fixed := 0.0, gap * f64(a.span - 1)
				for t in tr[a.at:a.at + a.span] {
					if t.max.kind == .Fr do f += t.max.fr
					else do fixed += t.base
				}
				if f > 0 do fr = max(fr, (a.max - fixed) / max(1, f))
			}
		}
		if !is_nan(room) {
			// Tracks whose minimum exceeds their share become inflexible.
			fixed_flags := make([]bool, len(tr), context.temp_allocator)
			for {
				left := room - gap * f64(max(0, len(tr) - 1))
				sum := 0.0
				for t, i in tr {
					if t.max.kind == .Fr && !fixed_flags[i] && !t.collapsed do sum += t.max.fr
					else do left -= t.base
				}
				share := max(0, left) / max(sum, 1)
				again := false
				for t, i in tr do if t.max.kind == .Fr && !fixed_flags[i] && !t.collapsed && t.base > share * t.max.fr + 1e-9 {
					fixed_flags[i] = true
					again = true
				}
				if !again {
					fr = max(fr, share)
					break
				}
			}
		}
		for &t in tr do if t.max.kind == .Fr && !t.collapsed do t.base = max(t.base, fr * t.max.fr)
	}
	if stretch && !is_nan(room) {
		used := gap * f64(max(0, len(tr) - 1))
		n := 0
		for t in tr {
			used += t.base
			if t.max.kind == .Auto && !t.is_fit && !t.collapsed do n += 1
		}
		if n > 0 && room > used do for &t in tr do if t.max.kind == .Auto && !t.is_fit && !t.collapsed do t.base += (room - used) / f64(n)
	}
}

// ---- placement ----

@(private = "file")
expand_tracks :: proc(l: Track_List, avail, gap: f64, collapsed: ^[dynamic]bool) -> []Track {
	repeats := false
	fixed, unit := 0.0, 0.0
	count, unit_count := 0, 0
	size :: proc(t: Track, avail: f64) -> f64 {
		b := is_nan(avail) ? 0 : avail
		if t.max.kind == .Length do return max(len_resolve(t.max.len, b), t.min.kind == .Length ? len_resolve(t.min.len, b) : 0)
		return t.min.kind == .Length ? len_resolve(t.min.len, b) : 0
	}
	for t in l.tracks {
		if t.auto_fill || t.auto_fit {
			repeats = true
			unit += size(t, avail)
			unit_count += 1
		} else {
			fixed += size(t, avail)
			count += 1
		}
	}
	if !repeats do return l.tracks
	times := 1
	if !is_nan(avail) && avail < 1e7 && unit > 0 {
		times = max(1, int(math.floor((avail - fixed - gap * f64(count) + gap + 0.01) / (unit + gap * f64(unit_count)))))
	}
	out := make([dynamic]Track, 0, count + times * unit_count, context.temp_allocator)
	i := 0
	for i < len(l.tracks) {
		t := l.tracks[i]
		if !t.auto_fill && !t.auto_fit {
			append(&out, t)
			append(collapsed, false)
			i += 1
			continue
		}
		for _ in 0 ..< times do for k in 0 ..< unit_count {
			append(&out, l.tracks[i + k])
			append(collapsed, bool(t.auto_fit)) // cleared for tracks that hold an item
		}
		i += unit_count
	}
	return out[:]
}

// Resolves grid-row / grid-column to (start or -1<<30 = auto, span) relative to the explicit grid.
@(private = "file")
AUTO :: -1 << 30
@(private = "file")
resolve_lines :: proc(g: ^Grid, a, b: Grid_Line, rows: bool, count: int, tracks: []Track) -> (start, span: int) {
	line :: proc(g: ^Grid, l: Grid_Line, end, rows: bool, count: int, tracks: []Track) -> int {
		#partial switch l.kind {
		case .Line:
			if l.name == 0 do return l.n > 0 ? int(l.n) - 1 : count + 1 + int(l.n)
		case .Name:
		case: return AUTO
		}
		if l.n == 0 do for area in g.style.grid_areas.areas do if area.name == l.name {
			if rows do return int(end ? area.r1 : area.r0)
			return int(end ? area.c1 : area.c0)
		}
		nth := l.n == 0 ? 1 : l.n
		seen: i32
		for t, i in tracks do if t.name == l.name {
			seen += 1
			if seen == nth do return i
		}
		return count // unknown names refer to the first implicit line
	}
	s0 := line(g, a, false, rows, count, tracks)
	s1 := line(g, b, true, rows, count, tracks)
	span = 1
	if a.kind == .Span do span = max(1, int(a.n))
	if b.kind == .Span do span = max(1, int(b.n))
	switch {
	case s0 != AUTO && s1 != AUTO:
		if s0 == s1 do return s0, 1
		return min(s0, s1), abs(s1 - s0)
	case s0 != AUTO: return s0, span
	case s1 != AUTO: return s1 - span, span
	}
	return AUTO, span
}

@(private = "file")
subgrid_span :: proc(n: ^Node, rows: bool) -> int {
	return n.rare == nil ? 0 : rows ? len(n.rare.sub_rows) : len(n.rare.sub_cols)
}

// Collects the children and places them. `sub_rows` / `sub_cols`: number of tracks taken over from the parent grid, 0 = none.
@(private = "file")
grid_make :: proc(n: ^Node, avail_w, avail_h: f64, sub_rows, sub_cols: int) -> (g: Grid) {
	g.node = n
	g.style = n.style
	s := n.style
	g.abs.allocator = context.temp_allocator
	if s.display == .Table || s.display == .Inline_Table {
		table_make(&g)
		return
	}
	g.col_gap = len_resolve(s.column_gap, is_nan(avail_w) ? 0 : avail_w)
	g.row_gap = len_resolve(s.row_gap, is_nan(avail_h) ? 0 : avail_h)
	source := container_items(n, &g.abs)
	cells := make([]Cell, len(source), context.temp_allocator)
	ordered := false
	for src, i in source {
		cells[i].node, cells[i].run = src.node, src.run
		if src.node != nil {
			cells[i].order = src.node.style.order
			if cells[i].order != 0 do ordered = true
		}
	}
	if ordered do slice.stable_sort_by(cells, proc(a, b: Cell) -> bool {return a.order < b.order})
	fit_cols := make([dynamic]bool, 0, 0, context.temp_allocator)
	fit_rows := make([dynamic]bool, 0, 0, context.temp_allocator)
	cols := expand_tracks(s.grid_cols, avail_w, g.col_gap, &fit_cols)
	rows := expand_tracks(s.grid_rows, avail_h, g.row_gap, &fit_rows)
	xc := max(len(cols), int(s.grid_areas.cols))
	xr := max(len(rows), int(s.grid_areas.rows))
	if sub_cols > 0 do xc = sub_cols
	if sub_rows > 0 do xr = sub_rows
	// Definite positions decide how many implicit tracks come before the grid.
	for &c in cells {
		c.r, c.c, c.rs, c.cs = AUTO, AUTO, 1, 1
		if c.node != nil {
			gl := c.node.style.grid_line
			c.r, c.rs = resolve_lines(&g, gl[0], gl[2], true, xr, rows)
			c.c, c.cs = resolve_lines(&g, gl[1], gl[3], false, xc, cols)
			if c.r != AUTO && c.r < 0 do g.row0 = max(g.row0, -c.r)
			if c.c != AUTO && c.c < 0 do g.col0 = max(g.col0, -c.c)
		}
	}
	g.cols, g.rows = g.col0 + xc, g.row0 + xr
	for &c in cells {
		if c.r != AUTO {
			c.r += g.row0
			g.rows = max(g.rows, c.r + c.rs)
		}
		if c.c != AUTO {
			c.c += g.col0
			g.cols = max(g.cols, c.c + c.cs)
		}
		if s.grid_flow_column && c.r == AUTO do g.rows = max(g.rows, c.rs)
		if !s.grid_flow_column && c.c == AUTO do g.cols = max(g.cols, c.cs)
	}
	g.cols = max(g.cols, 1)
	g.rows = max(g.rows, s.grid_flow_column ? 1 : 0)
	place_cells(&g, cells)
	g.cells = cells
	g.col_tracks = implicit_tracks(cols, s.grid_auto_cols, g.col0, g.cols)
	g.row_tracks = implicit_tracks(rows, s.grid_auto_rows, g.row0, g.rows)
	// auto-fit tracks without items collapse.
	collapse :: proc(tr: []Track, flags: []bool, off: int, cells: []Cell, rows: bool) {
		for f, i in flags do if f {
			used := false
			for c in cells do if rows ? i + off >= c.r && i + off < c.r + c.rs : i + off >= c.c && i + off < c.c + c.cs {
				used = true
				break
			}
			if !used do tr[i + off] = Track{min = {kind = .Length}, max = {kind = .Length}}
		}
	}
	collapse(g.col_tracks, fit_cols[:], g.col0, cells, false)
	collapse(g.row_tracks, fit_rows[:], g.row0, cells, true)
	return
}

@(private = "file")
implicit_tracks :: proc(explicit, auto: []Track, before, count: int) -> []Track {
	out := make([]Track, count, context.temp_allocator)
	copy(out[min(before, count):], explicit)
	if len(auto) == 0 do return out
	for i in 0 ..< before do out[i] = auto[(len(auto) - before % len(auto) + i) % len(auto)]
	for i in before + len(explicit) ..< count do out[i] = auto[(i - before - len(explicit)) % len(auto)]
	return out
}

@(private = "file")
place_cells :: proc(g: ^Grid, cells: []Cell) {
	flow_col := g.style.grid_flow_column
	// Single-column lists are the common case: no occupancy map needed.
	simple := !flow_col && g.cols == 1
	if simple do for c in cells do if c.r != AUTO do simple = false
	if simple {
		at := 0
		for &c in cells {
			c.r, c.c = at, 0
			at += c.rs
		}
		g.rows = max(g.rows, at)
		return
	}
	// Lines along the flow ("major"), slots across it ("minor").
	minor := flow_col ? g.rows : g.cols
	taken := make([dynamic]bool, 0, minor * 8, context.temp_allocator)
	Span :: struct { a, b, as, bs: int } // major, minor
	get :: proc(c: ^Cell, flow_col: bool) -> Span {return flow_col ? {c.c, c.r, c.cs, c.rs} : {c.r, c.c, c.rs, c.cs}}
	put :: proc(c: ^Cell, flow_col: bool, a, b: int) {
		if flow_col do c.c, c.r = a, b
		else do c.r, c.c = a, b
	}
	fits :: proc(taken: []bool, minor, a, b, as, bs: int) -> bool {
		if b + bs > minor do return false
		for i in a ..< a + as do for j in b ..< b + bs {
			k := i * minor + j
			if k < len(taken) && taken[k] do return false
		}
		return true
	}
	take :: proc(taken: ^[dynamic]bool, minor, a, b, as, bs: int) {
		if need := (a + as) * minor; need > len(taken) do resize(taken, need)
		for i in a ..< a + as do for j in b ..< min(b + bs, minor) do taken[i * minor + j] = true
	}
	for &c in cells {
		s := get(&c, flow_col)
		if s.a != AUTO && s.b != AUTO do take(&taken, minor, s.a, s.b, s.as, s.bs)
	}
	for &c in cells {
		s := get(&c, flow_col)
		if s.a == AUTO || s.b != AUTO do continue
		b := 0
		for b + s.bs < minor && !fits(taken[:], minor, s.a, b, s.as, s.bs) do b += 1
		put(&c, flow_col, s.a, b)
		take(&taken, minor, s.a, b, s.as, s.bs)
	}
	a, b := 0, 0
	for &c in cells {
		s := get(&c, flow_col)
		if s.a != AUTO do continue
		if g.style.grid_dense do a, b = 0, 0
		if s.b != AUTO {
			if s.b < b do a += 1
			b = s.b
			for !fits(taken[:], minor, a, b, s.as, s.bs) do a += 1
		} else {
			for !fits(taken[:], minor, a, b, s.as, s.bs) {
				b += 1
				if b + s.bs > minor do a, b = a + 1, 0
			}
		}
		put(&c, flow_col, a, b)
		take(&taken, minor, a, b, s.as, s.bs)
	}
	for c in cells {
		g.rows = max(g.rows, c.r + c.rs)
		g.cols = max(g.cols, c.c + c.cs)
	}
}

// ---- tables ----

@(private = "file")
span_attr :: proc(n: ^Node, name: string) -> int {
	v, ok := get_attribute(n, name)
	return ok ? clamp(int(css_parse_number(v)), 1, 1000) : 1
}

@(private = "file")
table_make :: proc(g: ^Grid) {
	n := g.node
	g.table = true
	if !g.style.border_collapse do g.col_gap, g.row_gap = f64(g.style.border_spacing), f64(g.style.border_spacing)
	rows := make([dynamic]^Node, 0, 16, context.temp_allocator)
	head := make([dynamic]^Node, 0, 2, context.temp_allocator)
	foot := make([dynamic]^Node, 0, 2, context.temp_allocator)
	captions := make([dynamic]^Node, 0, 0, context.temp_allocator)
	for c in children_of(n) {
		if c.kind == .Text do continue
		if is_abs(c.style) {
			append(&g.abs, c)
			continue
		}
		list := &rows
		#partial switch c.style.display {
		case .Table_Header_Group: list = &head
		case .Table_Footer_Group: list = &foot
		case .Table_Row_Group:
		case .Table_Row:
			append(&rows, c)
			continue
		case:
			append(&captions, c) // captions and stray boxes take a row of their own
			continue
		}
		for r in children_of(c) do if r.kind == .Element && r.style.display == .Table_Row do append(list, r)
	}
	all := make([dynamic]^Node, 0, len(rows) + 4, context.temp_allocator)
	append(&all, ..captions[:])
	append(&all, ..head[:])
	append(&all, ..rows[:])
	append(&all, ..foot[:])
	cells := make([dynamic]Cell, 0, len(all) * 3, context.temp_allocator)
	hold := make([dynamic]int, 0, 8, context.temp_allocator) // rows each column is still covered by a rowspan
	for r, ri in all {
		if ri < len(captions) {
			append(&cells, Cell{node = r, r = ri, rs = 1, cs = 0})
			continue
		}
		col := 0
		for c in children_of(r) {
			if c.kind == .Text || is_abs(c.style) do continue
			for col < len(hold) && hold[col] > 0 do col += 1
			cs, rs := span_attr(c, "colspan"), min(span_attr(c, "rowspan"), len(all) - ri)
			append(&cells, Cell{node = c, r = ri, c = col, rs = rs, cs = cs})
			if len(hold) < col + cs do resize(&hold, col + cs)
			for k in col ..< col + cs do hold[k] = rs
			col += cs
			g.cols = max(g.cols, col)
		}
		for &h in hold do h = max(0, h - 1)
	}
	g.cols = max(1, g.cols)
	for &c in cells do if c.cs == 0 do c.cs = g.cols
	g.rows = len(all)
	g.cells = cells[:]
	g.table_rows = all[:]
	g.col_tracks = make([]Track, g.cols, context.temp_allocator)
	g.row_tracks = make([]Track, g.rows, context.temp_allocator)
	// Declared widths of first cells size the columns.
	for c in cells do if c.cs == 1 && c.node.style.width.kind == .Fixed {
		l := c.node.style.width
		if g.col_tracks[c.c].max.kind == .Auto do g.col_tracks[c.c].max = {kind = .Length, len = l}
	}
}

// ---- asks ----

@(private = "file")
sub_axis :: proc(n: ^Node, rows: bool) -> bool {
	if n == nil || n.style.display != .Grid && n.style.display != .Inline_Grid do return false
	return rows ? n.style.grid_rows.subgrid : n.style.grid_cols.subgrid
}

@(private = "file")
column_asks :: proc(g: ^Grid, offset: int, cw: f64, out: ^[dynamic]Ask) {
	for &c in g.cells {
		at := c.c + offset
		if c.run != nil {
			a, b := inline_intrinsic(c.run)
			append(out, Ask{at, c.cs, a, a, b})
			continue
		}
		s := c.node.style
		if sub_axis(c.node, false) {
			sub := grid_make(c.node, NAN(), NAN(), 0, c.cs)
			column_asks(&sub, at, cw, out)
			continue
		}
		a, b := intrinsic(c.node)
		mar, pad, bord := calc_edges(s, is_nan(cw) ? 0 : cw)
		m := mar[1] + mar[3]
		auto_min := a
		if s.min_width.kind == .Auto && s.width.kind == .Auto && (s.overflow_x != .Visible && s.overflow_x != .Clip) do auto_min = pad[1] + pad[3] + bord[1] + bord[3]
		append(out, Ask{at, c.cs, auto_min + m, a + m, b + m})
	}
}

@(private = "file")
positions :: proc(sizes: []f64, gap: f64) -> []f64 {
	pos := make([]f64, len(sizes) + 1, context.temp_allocator)
	at := 0.0
	for s, i in sizes {
		pos[i] = at
		at += s + gap
	}
	pos[len(sizes)] = at
	return pos
}

@(private = "file")
span_size :: proc(sizes, pos: []f64, at, span: int) -> f64 {
	last := at + span - 1
	return pos[last] + sizes[last] - pos[at]
}

@(private = "file")
run_sizing :: proc(tracks: []Track, asks: []Ask, gap, avail: f64, min_content, stretch: bool, floor := 0.0) -> []f64 {
	tr := make([]Sizing, len(tracks), context.temp_allocator)
	for t, i in tracks {
		tr[i] = sizing_init(t, avail)
	}
	size_tracks(tr, asks, gap, avail, min_content, stretch, floor)
	out := make([]f64, len(tracks), context.temp_allocator)
	for t, i in tr do out[i] = t.base
	return out
}

@(private = "file")
stretches :: proc(a: Align) -> bool {return a == .Normal || a == .Stretch}

@(private = "file")
solve_columns :: proc(g: ^Grid, cw: f64) {
	n := g.node
	if n.rare != nil && len(n.rare.sub_cols) > 0 && n.style.grid_cols.subgrid {
		g.col_sizes = slice.clone(n.rare.sub_cols, context.temp_allocator)
		if len(g.col_sizes) < g.cols {
			more := make([]f64, g.cols, context.temp_allocator)
			copy(more, g.col_sizes)
			g.col_sizes = more
		}
		g.col_gap = n.rare.sub_col_gap
		return
	}
	asks := make([dynamic]Ask, 0, len(g.cells), context.temp_allocator)
	column_asks(g, 0, cw, &asks)
	room := cw
	if g.table do room -= 2 * g.col_gap // spacing also surrounds a table
	g.col_sizes = run_sizing(g.col_tracks, asks[:], g.col_gap, room, false, g.table || stretches(g.style.justify_content))
	if g.table {
		// Columns with a declared width share what auto columns did not take.
		used := g.col_gap * f64(g.cols - 1)
		for v in g.col_sizes do used += v
		if room > used + 0.01 && used > 0 do for &v in g.col_sizes do v += (room - used) / f64(g.cols)
	}
}

@(private)
grid_intrinsic :: proc(n: ^Node) -> (min_w, max_w: f64) {
	g := grid_make(n, NAN(), NAN(), 0, 0)
	asks := make([dynamic]Ask, 0, len(g.cells), context.temp_allocator)
	column_asks(&g, 0, NAN(), &asks)
	extra := g.col_gap * f64(g.table ? g.cols + 1 : g.cols - 1)
	for v in run_sizing(g.col_tracks, asks[:], g.col_gap, NAN(), true, false) do min_w += v
	for v in run_sizing(g.col_tracks, asks[:], g.col_gap, NAN(), false, false) do max_w += v
	return min_w + extra, max(min_w, max_w) + extra
}

// Width a cell gets inside its columns.
@(private = "file")
cell_width :: proc(g: ^Grid, c: ^Cell, cw: f64) -> f64 {
	area := span_size(g.col_sizes, g.col_pos, c.c, c.cs)
	if c.run != nil do return area
	n := c.node
	edges(n, area)
	avail := area - n.mar[1] - n.mar[3]
	if g.table do return max(avail, hpb(n))
	s := n.style
	fill := item_align(s.justify_self, g.style.justify_items) == .Stretch && s.margin[1].kind != .Auto && s.margin[3].kind != .Auto && !is_replaced(n)
	return resolve_width(n, avail, area, fill ? .Fill : .Shrink)
}

@(private = "file")
set_sub :: proc(n: ^Node, rows: bool, sizes: []f64, gap: f64) {
	r := rare_get(n)
	dst := rows ? &r.sub_rows : &r.sub_cols
	old_gap := rows ? &r.sub_row_gap : &r.sub_col_gap
	if slice.equal(dst^, sizes) && old_gap^ == gap do return
	delete(dst^, n.doc.allocator)
	dst^ = slice.clone(sizes, n.doc.allocator)
	old_gap^ = gap
	n.flags += {.Layout_Dirty}
	n.flags -= {.Intrinsic_Valid}
}

@(private = "file")
row_asks :: proc(g: ^Grid, offset: int, cw, ch: f64, out: ^[dynamic]Ask) {
	for &c in g.cells {
		at := c.r + offset
		if c.run != nil {
			h := inline_layout(c.run, span_size(g.col_sizes, g.col_pos, c.c, c.cs), 0, 0, nil, NAN())
			append(out, Ask{at, c.rs, h, h, h})
			continue
		}
		n := c.node
		w := cell_width(g, &c, cw)
		if sub_axis(n, false) do set_sub(n, false, g.col_sizes[c.c:c.c + c.cs], g.col_gap)
		area := span_size(g.col_sizes, g.col_pos, c.c, c.cs)
		if sub_axis(n, true) {
			sub := grid_make(n, w - hpb(n), NAN(), c.rs, sub_axis(n, false) ? c.cs : 0)
			solve_columns(&sub, w - hpb(n))
			sub.col_pos = positions(sub.col_sizes, sub.col_gap)
			first := len(out)
			row_asks(&sub, at, w - hpb(n), NAN(), out)
			// The subgrid's own edges belong to its outer rows.
			top, bottom := n.mar[0] + n.bord[0] + n.pad[0], n.mar[2] + n.bord[2] + n.pad[2]
			if top + bottom > 0 do for &a in out[first:] {
				e := (a.at == at ? top : 0) + (a.at + a.span >= at + c.rs ? bottom : 0)
				a.auto_min += e
				a.min += e
				a.max += e
			}
			continue
		}
		m := n.mar[0] + n.mar[2]
		// Rows of fixed size do not depend on their content: skip measuring.
		if c.rs == 1 && offset == 0 && c.r < len(g.row_tracks) {
			t := g.row_tracks[c.r]
			if t.min.kind == .Length && (t.max.kind == .Length || t.max.kind == .Fr && !is_nan(ch)) && !(len_has_pct(t.min.len) || t.max.kind == .Length && len_has_pct(t.max.len)) {
				append(out, Ask{at, c.rs, 0, 0, 0})
				continue
			}
		}
		h := resolve_height(n, NAN())
		layout_box(n, w, h, area, NAN())
		v := n.h + m
		auto_min := v
		s := n.style
		if s.overflow_y != .Visible && s.overflow_y != .Clip && !len_definite(s.min_height) && !len_definite(s.height) && c.r < len(g.row_tracks) && g.row_tracks[c.r].max.kind == .Fr && !is_nan(ch) {
			auto_min = m + vpb(n)
		}
		append(out, Ask{at, c.rs, auto_min, v, v})
	}
}

// Shifts the content of a table cell for vertical-align.
@(private = "file")
shift_content :: proc(n: ^Node, dy: f64) {
	if dy <= 0 do return
	for r in n.segs do inline_shift(r, 0, dy)
	for c in children_of(n) do if c.kind == .Element && c.cb == n && c.ifc == nil && !is_abs(c.style) do place(c, n, c.x, c.y + dy)
}

@(private)
grid_layout :: proc(n: ^Node, cw, ch, min_ch, max_ch: f64) -> f64 {
	s := n.style
	x0, y0 := n.bord[3] + n.pad[3], n.bord[0] + n.pad[0]
	is_table := s.display == .Table || s.display == .Inline_Table
	sub_r := !is_table && s.grid_rows.subgrid ? subgrid_span(n, true) : 0
	sub_c := !is_table && s.grid_cols.subgrid ? subgrid_span(n, false) : 0
	g := grid_make(n, cw, ch, sub_r, sub_c)
	solve_columns(&g, cw)
	g.col_pos = positions(g.col_sizes, g.col_gap)
	if sub_r > 0 {
		g.row_sizes = make([]f64, max(g.rows, sub_r), context.temp_allocator)
		copy(g.row_sizes, n.rare.sub_rows)
		g.row_gap = n.rare.sub_row_gap
		g.rows = len(g.row_sizes)
	} else {
		asks := make([dynamic]Ask, 0, len(g.cells), context.temp_allocator)
		row_asks(&g, 0, cw, ch, &asks)
		room := is_table && !is_nan(ch) ? ch - 2 * g.row_gap : ch
		g.row_sizes = run_sizing(g.row_tracks, asks[:], g.row_gap, room, false, stretches(s.align_content), min_ch)
	}
	g.row_pos = positions(g.row_sizes, g.row_gap)
	used_w, used_h := 0.0, 0.0
	if len(g.col_sizes) > 0 do used_w = span_size(g.col_sizes, g.col_pos, 0, len(g.col_sizes))
	if len(g.row_sizes) > 0 do used_h = span_size(g.row_sizes, g.row_pos, 0, len(g.row_sizes))
	content := used_h
	if is_table {
		x0 += g.col_gap
		y0 += g.row_gap
		content += 2 * g.row_gap
	} else {
		if sub_c == 0 && !stretches(s.justify_content) {
			first, between := distribute(s.justify_content, cw - used_w, len(g.col_sizes))
			for &p, i in g.col_pos do p += first + between * f64(i)
		}
		box_h := is_nan(ch) ? clamp(used_h, min_ch, max(min_ch, max_ch)) : ch
		if sub_r == 0 && !stretches(s.align_content) {
			first, between := distribute(s.align_content, box_h - used_h, len(g.row_sizes))
			for &p, i in g.row_pos do p += first + between * f64(i)
		}
	}
	rtl := s.direction == .Rtl
	if is_table do for r, i in g.table_rows {
		if r.style.display != .Table_Row do continue
		r.mar, r.pad, r.bord = {}, {}, {}
		r.w, r.h = used_w, g.row_sizes[i]
		r.flags += {.Laid_Out}
		r.flags -= {.Layout_Dirty, .Overflow_Valid, .Bounds_Valid, .Chunk_Valid}
		place(r, n, x0, y0 + g.row_pos[i])
		touch_geometry(r)
	}
	for &c in g.cells {
		area_w := span_size(g.col_sizes, g.col_pos, c.c, c.cs)
		area_h := span_size(g.row_sizes, g.row_pos, c.r, c.rs)
		x := x0 + (rtl ? cw - g.col_pos[c.c] - area_w : g.col_pos[c.c])
		y := y0 + g.row_pos[c.r]
		if c.run != nil {
			inline_layout(c.run, area_w, 0, 0, nil, area_h)
			inline_shift(c.run, x, y)
			if is_nan(n.base_first) && len(c.run.lines) > 0 do n.base_first, n.base_last = c.run.lines[0].base, c.run.lines[0].base
			continue
		}
		child := c.node
		cs := child.style
		w := cell_width(&g, &c, cw)
		if is_table {
			layout_box(child, w, NAN(), area_w, NAN())
			natural := child.h
			inner_shift := 0.0
			h := max(area_h - child.mar[0] - child.mar[2], natural)
			#partial switch cs.vertical_align {
			case .Middle: inner_shift = (h - natural) / 2
			case .Bottom: inner_shift = h - natural
			}
			if h > natural + 0.01 {
				layout_box(child, w, h, area_w, NAN())
				shift_content(child, inner_shift)
			}
			row := g.table_rows[c.r]
			if row == child || row.style.display != .Table_Row do place(child, n, x + child.mar[3], y + child.mar[0])
			else do place(child, row, x - x0 + child.mar[3], child.mar[0])
			if is_nan(n.base_first) && !is_nan(child.base_first) do n.base_first, n.base_last = y + child.base_first, y + child.base_first
			continue
		}
		align := item_align(cs.align_self, s.align_items)
		justify := item_align(cs.justify_self, s.justify_items)
		auto: [4]bool
		for k in 0 ..< 4 do auto[k] = cs.margin[k].kind == .Auto
		if sub_axis(child, true) do set_sub(child, true, g.row_sizes[c.r:c.r + c.rs], g.row_gap)
		if sub_axis(child, false) do set_sub(child, false, g.col_sizes[c.c:c.c + c.cs], g.col_gap)
		h := resolve_height(child, area_h)
		if is_nan(h) && align == .Stretch && !auto[0] && !auto[2] && !is_replaced(child) {
			lo, hi := height_limits(child, area_h)
			h = clamp(max(area_h - child.mar[0] - child.mar[2], vpb(child)), lo, hi)
		}
		mar := child.mar
		if is_nan(h) do layout_box(child, w, h, area_w, area_h)
		else if .Layout_Dirty not_in child.flags && child.laid.w == w && is_nan(child.laid.h) do stretch_height(child, w, h, area_w, area_h)
		else do layout_box(child, w, h, area_w, area_h)
		fx, fy := area_w - w - mar[1] - mar[3], area_h - child.h - mar[0] - mar[2]
		dx, dy := mar[3], mar[0]
		switch {
		case auto[3] && auto[1]: dx += max(0, fx / 2)
		case auto[3]: dx += max(0, fx)
		case auto[1]:
		case:
			#partial switch justify {
			case .Center: dx += fx / 2
			case .End, .Flex_End: if !rtl do dx += fx
			case: if rtl do dx += fx
			}
		}
		switch {
		case auto[0] && auto[2]: dy += max(0, fy / 2)
		case auto[0]: dy += max(0, fy)
		case auto[2]:
		case:
			#partial switch align {
			case .Center: dy += fy / 2
			case .End, .Flex_End: dy += fy
			}
		}
		place(child, n, x + dx, y + dy)
		if is_nan(n.base_first) && !is_nan(child.base_first) do n.base_first, n.base_last = child.y + child.base_first, child.y + child.base_first
	}
	if is_table {
		// Row groups cover their rows.
		for c in children_of(n) do if c.kind == .Element {
			#partial switch c.style.display {
			case .Table_Row_Group, .Table_Header_Group, .Table_Footer_Group:
			case: continue
			}
			b: Box
			for r in children_of(c) do if r.kind == .Element && r.cb == n do b = box_union(b, {r.x, r.y, r.w, r.h})
			c.mar, c.pad, c.bord = {}, {}, {}
			c.w, c.h = b.w, b.h
			c.flags += {.Laid_Out}
			c.flags -= {.Layout_Dirty, .Overflow_Valid, .Bounds_Valid, .Chunk_Valid}
			place(c, n, b.x, b.y)
			touch_geometry(c)
		}
	}
	for c in g.abs {
		c.static_x, c.static_y = x0, y0
		c.static_space = {cw, is_nan(ch) ? content : ch}
		fraction :: proc(a: Align) -> f32 {return a == .Center ? 0.5 : a == .End || a == .Flex_End ? 1 : 0}
		c.static_align = {fraction(item_align(c.style.justify_self, s.justify_items)), fraction(item_align(c.style.align_self, s.align_items))}
		register_abs(c)
	}
	return content
}
