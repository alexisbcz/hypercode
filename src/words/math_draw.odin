// Ported from pierre/packages/words/src/math.wat (Apache-2.0)
package words

import "core:math"

// A laid out formula as drawing operations, for a native painter and for SVG. Coordinates are
// thousandths of the em of the surrounding text, from the start of the baseline; y grows down.
// Glyphs of the math font print text that is already mapped to Unicode math alphanumerics.

Math_Op_Kind :: enum u8 {
	Glyph, // `cp` at (x, y), with a combining long solidus when `negated`
	Text, // `text` at (x, y) in `styles`; see math_text_cp for bold
	Rect, // filled
	Path, // `points`: stroked when `stroke` is not 0, else filled
	Color_Begin, // `text` is a CSS color name or hex, "" for an unknown command
	Color_End,
}

Math_Op :: struct {
	kind:    Math_Op_Kind,
	styles:  Math_Text_Styles,
	negated: bool,
	mirror:  bool, // flip a path: x becomes `mirror_x` - x
	scale:   u16, // font size, thousandths
	x, y:    i32,
	w, h:    i32,
	cp:      u32,
	stroke:  i32,
	mirror_x: i32,
	first:   int, // the points of a path
	count:   int,
	text:    string,
}

// An SVG path command: `M`, `L`, `C`, `Q`, `H` (x only), `V` (y only) or `Z`. A space goes on
// with the control points or the end point of the curve before.
Math_Point :: struct {
	command: u8,
	x, y:    i32,
}

Math_Drawing :: struct {
	width, height, depth: i32,
	ops:                  []Math_Op,
	points:               []Math_Point,
}

// Lay out `tex`. False when the formula is too complex: show its source as code then. The
// drawing is borrowed until the next formula that `m` lays out.
math_layout :: proc(m: ^Math_State, tex: string, display: bool) -> (drawing: Math_Drawing, ok: bool) {
	root := math_parse(m, transmute([]u8)tex, display) or_return
	t := m.work
	clear(&t.ops)
	clear(&t.points)
	draw_node(t, root, 0, 0)
	n := t.nodes[root]
	return {max(n.w, 1), max(n.h, 0), max(n.d, 0), t.ops[:], t.points[:]}, true
}

@(private = "file")
draw_node :: proc(t: ^Math_Work, n, x, y: i32) {
	nd := &t.nodes[n]
	switch nd.kind {
	case .Kern:
	case .Glyph:
		append(&t.ops, Math_Op{kind = .Glyph, x = x, y = y, scale = nd.scale, cp = nd.cp, negated = nd.negated})
	case .Text:
		append(&t.ops, Math_Op{kind = .Text, x = x, y = y, scale = nd.scale, text = nd.text, styles = nd.styles})
	case .Rule:
		draw_rect(t, x, y - nd.h, nd.w, nd.h + nd.d)
	case .Path:
		draw_path(t, nd^, x, y)
	case .List:
		colored := nd.unknown || nd.text != ""
		if colored do append(&t.ops, Math_Op{kind = .Color_Begin, text = nd.unknown ? "" : nd.text})
		for c := nd.first; c != 0; c = t.nodes[c].next {
			draw_node(t, c, x + t.nodes[c].x, y + t.nodes[c].y)
		}
		if colored do append(&t.ops, Math_Op{kind = .Color_End})
	}
}

@(private = "file")
draw_rect :: proc(t: ^Math_Work, x, y, w, h: i32) {
	append(&t.ops, Math_Op{kind = .Rect, x = x, y = y, w = w, h = h})
}

@(private = "file")
draw_path :: proc(t: ^Math_Work, nd: Math_Node, x, y: i32) {
	open :: proc(t: ^Math_Work, stroke: i32) {
		append(&t.ops, Math_Op{kind = .Path, stroke = stroke, first = len(t.points)})
	}
	pt :: proc(t: ^Math_Work, command: u8, x, y: i32) {
		append(&t.points, Math_Point{command, x, y})
		t.ops[len(t.ops) - 1].count += 1
	}
	shape := nd.cp & 0xff
	w, e, s := nd.w, nd.e, i32(nd.scale)
	top, bot := y - nd.h, y + nd.d
	mid := (top + bot) >> 1
	size := bot - top
	line := min(45 * s / 1000 + size / 90, 90)
	first_op := len(t.ops)
	switch shape {
	case 1:
		// Parenthesis: two curves, thick in the middle.
		ax := x + w - w / 6
		cx := x + w / 5
		k := min(size / 4, w * 2)
		// A cubic with equal controls reaches 3/4 of the way to them.
		cx = ax - (ax - cx) * 4 / 3
		open(t, 0)
		pt(t, 'M', ax, top)
		pt(t, 'C', cx, top + k)
		pt(t, ' ', cx, bot - k)
		pt(t, ' ', ax, bot)
		pt(t, 'L', ax + line >> 2, bot)
		cx += line * 4 / 3
		pt(t, 'C', cx, bot - k)
		pt(t, ' ', cx, top + k)
		pt(t, ' ', ax + line >> 2, top)
		pt(t, 'Z', 0, 0)
	case 2, 7, 8:
		// Bracket; a floor has no top arm and a ceiling no bottom arm.
		ax := x + w - w / 8
		cx := x + w / 3
		k := max(line / 2, 36)
		up, low := shape != 7, shape != 8
		open(t, 0)
		pt(t, 'M', up ? ax : cx, top)
		if up do pt(t, 'L', cx, top)
		pt(t, 'L', cx, bot)
		if low {
			pt(t, 'L', ax, bot)
			pt(t, 'L', ax, bot - k)
		}
		pt(t, 'L', cx + line, low ? bot - k : bot)
		pt(t, 'L', cx + line, up ? top + k : top)
		if up do pt(t, 'L', ax, top + k)
		pt(t, 'Z', 0, 0)
	case 3:
		// Brace.
		ax := x + w - w / 8
		cx := x + w >> 1
		r := min(ax - cx, size / 6)
		k := x + w / 8
		open(t, line * 3 >> 2)
		pt(t, 'M', ax, top)
		pt(t, 'Q', cx, top)
		pt(t, ' ', cx, top + r)
		pt(t, 'L', cx, mid - r)
		pt(t, 'Q', cx, mid)
		pt(t, ' ', k, mid)
		pt(t, 'Q', cx, mid)
		pt(t, ' ', cx, mid + r)
		pt(t, 'L', cx, bot - r)
		pt(t, 'Q', cx, bot)
		pt(t, ' ', ax, bot)
	case 4:
		// Vertical bar.
		draw_rect(t, x + w >> 1 - 25, top, 50, size)
	case 5:
		// Double bar.
		draw_rect(t, x + w >> 1 - 115, top, 50, size)
		draw_rect(t, x + w >> 1 + 65, top, 50, size)
	case 6:
		// Angle bracket.
		open(t, line)
		pt(t, 'M', x + w - w / 5, top)
		pt(t, 'L', x + w / 5, mid)
		pt(t, 'L', x + w - w / 5, bot)
	case 9:
		// Slash.
		open(t, line >> 1)
		pt(t, 'M', x + w, top)
		pt(t, 'L', x, bot)
	case 10:
		// Backslash.
		open(t, line >> 1)
		pt(t, 'M', x, top)
		pt(t, 'L', x + w, bot)
	case 11:
		// Radical: a short tick, a heavy down stroke, a long up stroke, then the bar.
		k := min(size, 1000 * s / 1000)
		rule := max(MATH_RULE * s / 1000, 20)
		open(t, rule)
		pt(t, 'M', x + e / 12, bot - k * 9 / 20)
		pt(t, 'L', x + e / 5, bot - k * 11 / 20)
		pt(t, 'L', x + e * 9 / 20, bot)
		pt(t, 'L', x + e, top + rule >> 1)
		pt(t, 'L', x + w, top + rule >> 1)
		open(t, rule * 2)
		pt(t, 'M', x + e / 5, bot - k * 11 / 20)
		pt(t, 'L', x + e * 9 / 20, bot)
	case 23:
		// Widehat: from the bottom corners to a peak; widecheck is the reverse.
		open(t, e)
		pt(t, 'M', x, y)
		pt(t, 'L', x + w >> 1, top)
		pt(t, 'L', x + w, y)
	case 24:
		// Widetilde.
		open(t, e)
		pt(t, 'M', x, y - size >> 3)
		pt(t, 'C', x + w / 3, top)
		pt(t, ' ', x + w * 2 / 3, y)
		pt(t, ' ', x + w, top + size >> 3)
	case 30:
		// Widecheck.
		open(t, e)
		pt(t, 'M', x, top)
		pt(t, 'L', x + w >> 1, y)
		pt(t, 'L', x + w, top)
	case 27, 28, 33, 34, 35, 36:
		// Overbrace, overbracket and overgroup, then the same upside down below the body.
		from, to := y, top
		if shape & 1 == 0 do from, to = top, y
		cx := x + w >> 1
		ax := min(w / 8, size)
		half := (from + to) >> 1
		open(t, e)
		pt(t, 'M', x, from)
		// A bracket has square ends, a group round ones.
		if shape >= 35 {
			pt(t, 'Q', x, to)
			pt(t, ' ', x + ax, to)
			pt(t, 'L', x + w - ax, to)
			pt(t, 'Q', x + w, to)
			pt(t, ' ', x + w, from)
		} else if shape >= 33 {
			pt(t, 'L', x, to)
			pt(t, 'L', x + w, to)
			pt(t, 'L', x + w, from)
		} else {
			pt(t, 'Q', x, half)
			pt(t, ' ', x + ax, half)
			pt(t, 'L', cx - ax, half)
			pt(t, 'Q', cx, half)
			pt(t, ' ', cx, to)
			pt(t, 'Q', cx, half)
			pt(t, ' ', cx + ax, half)
			pt(t, 'L', x + w - ax, half)
			pt(t, 'Q', x + w, half)
			pt(t, ' ', x + w, from)
		}
	case 25, 31:
		// Arrows: e = heads (1 right, 2 left) | 4 double | 8 bar at the left end | 16 harpoon with
		// the upper barb | 32 bar at the right end | 64 harpoon with the lower barb | 128 two
		// arrows, the right one on top (256: below), harpoons with the outer barb; the stroke width
		// above bit 10. The shaft of an extensible arrow (31) is at the axis.
		mid = shape == 31 ? y - MATH_AXIS * s / 1000 : top + size >> 1
		k := 130 * s / 1000
		r: i32
		if e & 4 != 0 do r = k >> 1
		if e & 128 != 0 do r = k
		open(t, e >> 10)
		pt(t, 'M', x, mid - r)
		pt(t, 'L', x + w, mid - r)
		if r != 0 {
			pt(t, 'M', x, mid + r)
			pt(t, 'L', x + w, mid + r)
		}
		// The right head, then the left one.
		for i in i32(0) ..< 2 {
			if e >> uint(i) & 1 == 0 do continue
			ax := i != 0 ? x : x + w
			cx := i != 0 ? x + k : x + w - k
			off: i32 // of the head below the middle
			if e & 128 != 0 do off = i ~ (e >> 8 & 1) != 0 ? r : -r
			hy := mid + off
			if e & 64 != 0 || (e & 16 != 0 && off > 0) {
				pt(t, 'M', ax, hy)
			} else {
				pt(t, 'M', cx, hy - k)
				pt(t, 'L', ax, hy)
			}
			if !(e & 16 != 0 && off <= 0) do pt(t, 'L', cx, hy + k)
		}
		// Bars at the ends, as in \mapsto.
		if e & 8 != 0 {
			pt(t, 'M', x, mid - k)
			pt(t, 'L', x, mid + k)
		}
		if e & 32 != 0 {
			pt(t, 'M', x + w, mid - k)
			pt(t, 'L', x + w, mid + k)
		}
	case 32:
		// \boxed frame.
		half := e >> 1
		open(t, e)
		pt(t, 'M', x + half, top + half)
		pt(t, 'H', x + w - half, 0)
		pt(t, 'V', 0, bot - half)
		pt(t, 'H', x + half, 0)
		pt(t, 'Z', 0, 0)
	}
	// Mirror the left-hand shapes.
	if nd.cp & 0x100 != 0 {
		for &op in t.ops[first_op:] {
			op.mirror = true
			op.mirror_x = x << 1 + w
		}
	}
}

// SVG output.

// Append a signed decimal.
@(private = "file")
append_int :: proc(dst: ^[dynamic]u8, v: i32) {
	if v < 0 do append(dst, '-')
	append_number(dst, u32(math.abs(v)))
}

// Append thousandths as a decimal number.
@(private = "file")
append_milli :: proc(dst: ^[dynamic]u8, v: i32) {
	if v < 0 do append(dst, '-')
	n := u32(math.abs(v))
	append_number(dst, n / 1000)
	f := n % 1000
	if f == 0 do return
	// ".ddd" without its trailing zeros.
	append(dst, '.')
	for unit := u32(100); f != 0; unit /= 10 {
		append(dst, '0' + u8(f / unit))
		f %= unit
	}
}

@(private = "file")
append_math_cp :: proc(dst: ^[dynamic]u8, cp: u32) {
	switch cp {
	case '<':
		append(dst, "&lt;")
	case '>':
		append(dst, "&gt;")
	case '&':
		append(dst, "&amp;")
	case:
		append_utf8(dst, cp)
	}
}

// `<text x=".." y=".."` and a font size other than the formula's.
@(private = "file")
append_text_open :: proc(dst: ^[dynamic]u8, op: Math_Op) {
	append(dst, "<text x=\"")
	append_int(dst, op.x)
	append(dst, "\" y=\"")
	append_int(dst, op.y)
	append(dst, '"')
	if op.scale != 1000 {
		append(dst, " font-size=\"")
		append_number(dst, u32(op.scale))
		append(dst, '"')
	}
}

@(private = "file")
append_svg_text :: proc(dst: ^[dynamic]u8, op: Math_Op) {
	append_text_open(dst, op)
	// Monospace keeps the font's bold and italic; others print bold and bold italic as
	// math_text_cp does.
	mapped := .Bold in op.styles && .Mono not_in op.styles
	if .Bold in op.styles && .Mono in op.styles do append(dst, " font-weight=\"bold\"")
	if .Italic in op.styles && !mapped do append(dst, " font-style=\"italic\"")
	if .Mono in op.styles do append(dst, " font-family=\"monospace\"")
	append(dst, " style=\"white-space:pre\">")
	bytes := transmute([]u8)op.text
	open := false
	for p := u32(0); p < u32(len(bytes)); {
		cp, next := utf8_at(bytes, p, u32(len(bytes)))
		p = next
		shown := math_text_cp(cp, op.styles)
		// Other characters in bold get a stroke, one tspan per run; a space keeps the run.
		if mapped && cp != ' ' && open != (shown == cp) {
			append(dst, open ? "</tspan>" : "<tspan stroke=\"currentColor\" stroke-width=\"30\">")
			open = !open
		}
		append_math_cp(dst, shown)
	}
	if open do append(dst, "</tspan>")
	append(dst, "</text>")
}

@(private = "file")
append_svg_path :: proc(dst: ^[dynamic]u8, op: Math_Op, points: []Math_Point) {
	append(dst, "<path ")
	if op.stroke != 0 {
		append(dst, "fill=\"none\" stroke=\"currentColor\" stroke-width=\"")
		append_int(dst, op.stroke)
		append(dst, "\" ")
	}
	append(dst, "d=\"")
	for p in points[op.first:][:op.count] {
		append(dst, p.command)
		if p.command == 'Z' do continue
		if p.command != 'V' do append_int(dst, p.x)
		if p.command != 'H' && p.command != 'V' do append(dst, ' ')
		if p.command != 'H' do append_int(dst, p.y)
	}
	append(dst, "\"/>")
}

@(private = "file")
append_rect :: proc(dst: ^[dynamic]u8, op: Math_Op) {
	append(dst, "<rect x=\"")
	append_int(dst, op.x)
	append(dst, "\" y=\"")
	append_int(dst, op.y)
	append(dst, "\" width=\"")
	append_int(dst, op.w)
	append(dst, "\" height=\"")
	append_int(dst, op.h)
	append(dst, "\"/>")
}

// Append `tex` as SVG, in display style when `display` is set. `open` says that the formula may
// still grow, so unknown commands are gray instead of red. `mark` adds the `data-markdown`
// attribute. Appends nothing and returns false when the formula is too complex.
math_append_svg :: proc(
	m: ^Math_State,
	dst: ^[dynamic]u8,
	tex: string,
	display: bool,
	open := false,
	mark := false,
) -> bool {
	drawing := math_layout(m, tex, display) or_return
	append(dst, "<svg xmlns=\"http://www.w3.org/2000/svg\"")
	if mark do append(dst, display ? " data-markdown=\"math-display\"" : " data-markdown=\"math\"")
	append(dst, " width=\"")
	append_milli(dst, drawing.width)
	append(dst, "em\" height=\"")
	append_milli(dst, drawing.height + drawing.depth)
	append(dst, "em\" viewBox=\"0 ")
	append_int(dst, -drawing.height)
	append(dst, ' ')
	append_int(dst, drawing.width)
	append(dst, ' ')
	append_int(dst, drawing.height + drawing.depth)
	if display {
		append(dst, "\" style=\"display:block;margin:1em auto;overflow:visible")
	} else {
		append(dst, "\" style=\"display:inline;vertical-align:")
		append_milli(dst, -drawing.depth)
		append(dst, "em;overflow:visible")
	}
	append(
		dst,
		"\" fill=\"currentColor\" font-family=\"'STIX Two Math','Cambria Math','Latin Modern Math',math,serif\" role=\"img\" aria-label=\"",
	)
	append_escaped(dst, transmute([]u8)tex)
	// The root's own font size would change what its em width means.
	append(dst, "\"><g font-size=\"1000\">")
	mirrored := false
	for op in drawing.ops {
		if op.mirror && !mirrored {
			append(dst, "<g transform=\"matrix(-1 0 0 1 ")
			append_int(dst, op.mirror_x)
			append(dst, " 0)\">")
			mirrored = true
		}
		switch op.kind {
		case .Glyph:
			append_text_open(dst, op)
			append(dst, '>')
			append_math_cp(dst, op.cp)
			if op.negated do append_utf8(dst, 0x338)
			append(dst, "</text>")
		case .Text:
			append_svg_text(dst, op)
		case .Rect:
			append_rect(dst, op)
		case .Path:
			append_svg_path(dst, op, drawing.points)
		case .Color_Begin:
			color := op.text != "" ? op.text : open ? "#888" : "#c00"
			append(dst, "<g color=\"")
			append(dst, color)
			append(dst, "\" fill=\"")
			append(dst, color)
			append(dst, "\">")
		case .Color_End:
			append(dst, "</g>")
		}
		// Each mirrored shape is one path.
		if mirrored {
			append(dst, "</g>")
			mirrored = false
		}
	}
	append(dst, "</g></svg>")
	return true
}

// Inline math with content [beg, end) of the current leaf. False for a formula that does not
// fit, which the caller shows as a code span.
@(private)
math_inline :: proc(c: ^Context, beg, end: u32, display: bool) -> bool {
	if end - beg >= MATH_SOURCE_LIMIT || c.config.math_as_code do return false
	tex := string(content_slice(c, beg, end))
	return math_append_svg(&c.math, &c.out, tex, display, false, formatted(c))
}

// The TeX of a `$$` or `math` fence, in the temp allocator; false for other blocks and for
// source that is too long.
@(private)
math_block_source :: proc(c: ^Context, r: u32) -> (tex: string, ok: bool) {
	rec := &c.recs[r]
	if rec.type != .Code do return
	if .Math not_in rec.flags {
		if .Fenced not_in rec.flags || rec.aux - rec.data < 4 || !has_at(c.text[:], rec.data, "math") do return
		if rec.aux - rec.data != 4 && !is_white_byte(c.text[rec.data + 4]) do return
	}
	source := make([dynamic]u8, context.temp_allocator)
	for line in rec_lines(c, r) {
		if u32(len(source)) + line.end - line.beg >= MATH_SOURCE_LIMIT do return
		append(&source, ..c.text[line.beg:line.end])
		append(&source, '\n')
	}
	return string(source[:]), true
}

// Write a `$$` or `math` fence as display math. False for other blocks and for a formula that
// does not fit (it renders as code).
@(private)
math_block :: proc(c: ^Context, r: u32) -> bool {
	if c.config.math_as_code do return false
	tex := math_block_source(c, r) or_return
	cr(c)
	if !math_append_svg(&c.math, &c.out, tex, true, r == c.incomplete_code_rec, formatted(c)) do return false
	out_byte(c, '\n')
	return true
}
