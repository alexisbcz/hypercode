// Ported from pierre/packages/words/src/math.wat (Apache-2.0)
package words

import "base:runtime"

// TeX math to boxes. Lays out boxes while parsing, as in TeX's appendix G: atoms collect on a
// stack until their list ends, then scripts attach and inter-atom spaces apply. Lengths are
// thousandths of the surrounding em. Metrics come from STIX Two Math; glyphs print as Unicode
// math alphanumerics. math_draw.odin turns the boxes into drawing operations and SVG.

@(private)
MATH_SOURCE_LIMIT :: 16000

@(private = "file")
SRC_SIZE :: 16384
@(private = "file")
MAX_NODES :: 2730
@(private = "file")
MAX_ATOMS :: 1024
@(private = "file")
CELL_WORDS :: 1984
@(private = "file")
MAX_SPLITS :: 128
@(private = "file")
MAX_DEPTH :: 48

// The work areas of the formula layout, allocated by the first formula. One thread at a time.
Math_State :: struct {
	allocator: runtime.Allocator,
	work:      ^Math_Work,
}

@(private)
Math_Node_Kind :: enum u8 {
	Kern,
	Glyph,
	List,
	Rule,
	Path,
	Text,
}

// Text that is set in another style than the formula font.
Math_Text_Style :: enum u8 {
	Bold,
	Italic,
	Mono,
}

Math_Text_Styles :: bit_set[Math_Text_Style;u8]

@(private)
Math_Node :: struct {
	kind:       Math_Node_Kind,
	one_glyph:  bool, // an accent over one glyph, which takes scripts as the glyph does
	negated:    bool, // a glyph after \not
	unknown:    bool, // a list that shows an unknown command
	styles:     Math_Text_Styles,
	scale:      u16, // font size, thousandths
	x, y:       i32, // in the parent; down is positive
	w, h, d:    i32,
	cp:         u32, // code point of a glyph, shape of a path
	first:      i32, // children of a list
	tail, next: i32,
	ic:         i32, // italic correction
	e:          i32, // path parameter
	acc:        i32, // glyph top accent position less half its width
	text:       string, // the text of a text node, the color of a list
}

@(private = "file")
Atom_Flag :: enum u8 {
	Limits,
	No_Limits,
	Display_Limits,
	Op,
	Middle, // a delimiter of \left ... \right, in `delim`
}

@(private = "file")
Atom_Flags :: bit_set[Atom_Flag;u8]

// 0 ord, 1 op, 2 bin, 3 rel, 4 open, 5 close, 6 punct, 7 inner, 8 none (a space)
@(private = "file")
Math_Atom :: struct {
	nuc, sup, sub: i32,
	class:         u8,
	flags:         Atom_Flags,
	delim:         u32,
}

@(private)
Math_Work :: struct {
	// The source, then macro bodies with their arguments.
	src:        [SRC_SIZE]u8,
	nodes:      [MAX_NODES]Math_Node, // node 0 stands for "no box"
	n:          i32,
	atoms:      [MAX_ATOMS]Math_Atom,
	a:          int,
	// Per grid: cells of four words (node, column, row, extra space below the row), then the
	// column widths, three words per row, and the column positions.
	cells:      [CELL_WORDS]i32,
	c:          int,
	fail:       bool,
	// The text being read, `src` or a macro body, and the position and end in it.
	s:          []u8,
	in_src:     bool,
	p, e:       int,
	depth:      int,
	style:      i32, // 0 display, 1 text, 2 script, 3 scriptscript; 4 = cramped
	size:       i32,
	variant:    i32, // font of letters: -1 default, else the font command's value
	not:        bool,
	last_class: u8,
	hline:      bool,
	cmd_p:      int,
	cmd_len:    int,
	top:        int, // where the next macro expansion with an argument goes
	pin:        int, // end of the last copied macro byte that a node points to
	splits:     [MAX_SPLITS][2]int, // (start, split) pairs of lists that `\over` splits
	n_splits:   int,
	split_at:   [SRC_SIZE]bool, // a pair starts here
	any_split:  bool,
	reparse:    int, // numerators being parsed again
	ops:        [dynamic]Math_Op,
	points:     [dynamic]Math_Point,
}

math_state_init :: proc(m: ^Math_State, allocator := context.allocator) {
	m^ = {
		allocator = allocator,
	}
}

math_state_destroy :: proc(m: ^Math_State) {
	if m.work != nil {
		delete(m.work.ops)
		delete(m.work.points)
		free(m.work, m.allocator)
	}
	m^ = {}
}

// Lay out `tex`. Returns the root node, or false when the formula is too complex.
@(private)
math_parse :: proc(m: ^Math_State, tex: []u8, display: bool) -> (root: i32, ok: bool) {
	if len(tex) >= MATH_SOURCE_LIMIT + 1 do return 0, false
	if m.work == nil {
		m.work = new(Math_Work, m.allocator)
		if m.work == nil do return 0, false
		m.work.ops.allocator = m.allocator
		m.work.points.allocator = m.allocator
	}
	t := m.work
	copy(t.src[:], tex)
	for &b in t.src[len(tex):][:8] do b = 0
	t.n = 0
	t.nodes[0] = {}
	t.a = 0
	t.c = 0
	t.fail = false
	t.depth = 0
	t.variant = -1
	t.not = false
	t.last_class = 0
	t.s = t.src[:]
	t.in_src = true
	t.p = 0
	t.e = len(tex)
	set_style(t, display ? 0 : 1)
	t.top = t.e + 8
	t.pin = 0
	t.reparse = 0
	if t.any_split {
		t.any_split = false
		t.split_at = {}
	}
	t.n_splits = 0
	root = grid(t, "", true)
	return root, !t.fail
}

// Layout constants from the MATH table of STIX Two Math, in thousandths of an em.
@(private)
MATH_AXIS :: 258
@(private)
MATH_RULE :: 68
@(private = "file")
ACCENT_BASE :: 480
@(private = "file")
SUB_SHIFT :: 210
@(private = "file")
SUB_TOP_MAX :: 368
@(private = "file")
SUB_DROP :: 160
@(private = "file")
SUP_SHIFT :: 360
@(private = "file")
SUP_SHIFT_CRAMPED :: 252
@(private = "file")
SUP_BOTTOM_MIN :: 120
@(private = "file")
SUP_DROP :: 230
@(private = "file")
SUB_SUP_GAP :: 150
@(private = "file")
SUP_BOTTOM_MAX_WITH_SUB :: 380
@(private = "file")
SPACE_AFTER_SCRIPT :: 40
@(private = "file")
UPPER_GAP :: 135
@(private = "file")
UPPER_RISE :: 300
@(private = "file")
LOWER_GAP :: 135
@(private = "file")
LOWER_DROP :: 670
@(private = "file")
STACK_TOP :: 470
@(private = "file")
STACK_TOP_DISPLAY :: 780
@(private = "file")
STACK_BOTTOM :: 385
@(private = "file")
STACK_BOTTOM_DISPLAY :: 690
@(private = "file")
STACK_GAP :: 150
@(private = "file")
STACK_GAP_DISPLAY :: 300
@(private = "file")
FRAC_SHIFT :: 585 // of the numerator and the denominator
@(private = "file")
FRAC_SHIFT_DISPLAY :: 640
@(private = "file")
FRAC_GAP :: 68
@(private = "file")
FRAC_GAP_DISPLAY :: 150
@(private = "file")
OVERBAR_GAP :: 175
@(private = "file")
RADICAL_GAP :: 85
@(private = "file")
RADICAL_GAP_DISPLAY :: 170
@(private = "file")
RADICAL_ASCENDER :: 78
@(private = "file")
RADICAL_KERN_BEFORE :: 65
@(private = "file")
RADICAL_KERN_AFTER :: 335 // subtracted
@(private = "file")
RADICAL_RAISE :: 55

// `v` at the current size.
@(private = "file")
sc :: #force_inline proc(t: ^Math_Work, v: i32) -> i32 {
	return v * t.size / 1000
}

@(private = "file")
set_style :: proc(t: ^Math_Work, s: i32) {
	sizes := [4]i32{1000, 1000, 700, 550}
	t.style = s
	t.size = sizes[s & 3]
}

// The style of scripts and of fractions in style `s`.
@(private = "file")
sup_style :: proc(s: i32) -> i32 {
	return s & 4 | (s & 3 < 2 ? 2 : 3)
}

@(private = "file")
frac_style :: proc(s: i32) -> i32 {
	return s & 4 | min(s & 3 + 1, 3)
}

// Nodes.

// A new node at the current size. On overflow the parse fails and this returns node 0, which
// nothing reads back.
@(private = "file")
node :: proc(t: ^Math_Work, kind: Math_Node_Kind) -> i32 {
	i := t.n + 1
	if i >= MAX_NODES {
		t.fail = true
		i = 0
	} else {
		t.n = i
	}
	t.nodes[i] = {
		kind  = kind,
		scale = u16(t.size),
	}
	return i
}

@(private = "file")
set_box :: proc(t: ^Math_Work, n, w, h, d: i32) {
	nd := &t.nodes[n]
	nd.w, nd.h, nd.d = w, h, d
}

@(private = "file")
kern :: proc(t: ^Math_Work, w: i32) -> i32 {
	n := node(t, .Kern)
	t.nodes[n].w = w
	return n
}

// Put child `c` into list `l` at (x, y) and grow the list's box over it.
@(private = "file")
put :: proc(t: ^Math_Work, l, c, x, y: i32) {
	if c == 0 || l == 0 do return
	list, child := &t.nodes[l], &t.nodes[c]
	child.x, child.y = x, y
	child.next = 0
	if list.first != 0 {
		t.nodes[list.tail].next = c
	} else {
		list.first = c
	}
	list.tail = c
	list.w = max(list.w, x + child.w)
	list.h = max(list.h, child.h - y)
	list.d = max(list.d, child.d + y)
}

// A list that holds `c` at its origin.
@(private = "file")
wrap :: proc(t: ^Math_Work, c: i32) -> i32 {
	l := node(t, .List)
	put(t, l, c, 0, 0)
	return l
}

// Glyph metrics, unscaled.
@(private = "file")
Metrics :: struct {
	d, h, i, w, a: i32,
}

// The metrics of `cp`, or a guess for a character the table lacks.
@(private = "file")
metrics :: proc(cp: u32) -> Metrics {
	lo, hi := 0, len(MATH_GLYPHS)
	for lo < hi {
		mid := (lo + hi) >> 1
		g := MATH_GLYPHS[mid]
		if g.cp == cp {
			return {i32(g.depth) * 10, i32(g.height) * 10, i32(g.italic) * 10, i32(g.width) * 10, i32(g.accent) * 10}
		}
		if cp < g.cp {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	if is_cjk_cp(cp) do return {w = 1000, h = 880, d = 120}
	return {w = 600, h = 700}
}

@(private = "file")
glyph :: proc(t: ^Math_Work, cp: u32) -> i32 {
	g := metrics(cp)
	n := node(t, .Glyph)
	nd := &t.nodes[n]
	nd.cp = cp
	nd.w = sc(t, g.w)
	nd.h = sc(t, g.h)
	nd.d = sc(t, g.d)
	nd.ic = sc(t, g.i)
	nd.acc = sc(t, g.a)
	return n
}

// Characters and fonts.

@(private = "file")
Pair :: [2]u32

@(private = "file")
pair :: proc(pairs: []Pair, cp: u32) -> u32 {
	for p in pairs do if p[0] == cp do return p[1]
	return 0
}

// Letters that the BMP letterlike block holds instead of the math alphanumerics.
@(private = "file", rodata)
HOLES_ITALIC := [?]Pair{{'h', 0x210e}}
@(private = "file", rodata)
HOLES_SCRIPT := [?]Pair {
	{'B', 0x212c},
	{'E', 0x2130},
	{'F', 0x2131},
	{'H', 0x210b},
	{'I', 0x2110},
	{'L', 0x2112},
	{'M', 0x2133},
	{'R', 0x211b},
	{'e', 0x212f},
	{'g', 0x210a},
	{'o', 0x2134},
}
@(private = "file", rodata)
HOLES_FRAKTUR := [?]Pair{{'C', 0x212d}, {'H', 0x210c}, {'I', 0x2111}, {'R', 0x211c}, {'Z', 0x2128}}
@(private = "file", rodata)
HOLES_DOUBLE := [?]Pair {
	{'C', 0x2102},
	{'H', 0x210d},
	{'N', 0x2115},
	{'P', 0x2119},
	{'Q', 0x211a},
	{'R', 0x211d},
	{'Z', 0x2124},
}

// Greek variant letters and their index plus one.
@(private = "file", rodata)
GREEK_VARIANTS := [?]Pair{{0x3f5, 1}, {0x3d1, 2}, {0x3f0, 3}, {0x3d5, 4}, {0x3f1, 5}, {0x3d6, 6}}

// A Greek letter in the block whose capital alpha is at `upper`; lowercase letters follow 26
// later, and the variants 26 after the lowercase.
@(private = "file")
greek :: proc(cp, upper: u32) -> u32 {
	if cp - 0x391 <= 0x18 do return upper + (cp - 0x391)
	if cp - 0x3b1 <= 0x18 do return upper + (cp - 0x397)
	if v := pair(GREEK_VARIANTS[:], cp); v != 0 do return upper + v + 0x33
	return cp
}

// The code point that prints letter, digit or Greek letter `cp` in the current font.
@(private = "file")
styled :: proc(t: ^Math_Work, cp: u32) -> u32 {
	alpha :: proc(cp, upper_base, lower_base: u32, holes: []Pair) -> u32 {
		if hole := pair(holes, cp); hole != 0 do return hole
		return cp - 'A' <= 25 ? upper_base + (cp - 'A') : lower_base + (cp - 'a')
	}
	v := t.variant
	if cp - '0' <= 9 {
		switch v {
		case 2, 9:
			return cp + 0x1d79e // bold
		case 3:
			return cp + 0x1d7a8 // double-struck
		case 7:
			return cp + 0x1d7b2 // sans-serif
		case 8:
			return cp + 0x1d7c6 // monospace
		}
		return cp
	}
	low_greek := cp - 0x3b1 <= 0x18 || (cp > 0x3c9 && pair(GREEK_VARIANTS[:], cp) != 0)
	if low_greek || cp - 0x391 <= 0x18 {
		if v == 2 do return greek(cp, 0x1d6a8)
		if v == 9 do return greek(cp, 0x1d71c)
		// Capitals are upright unless \mathit; \mathrm makes all upright.
		if v == 0 || (!low_greek && v != 1) do return cp
		return greek(cp, 0x1d6e2)
	}
	if cp - 'A' > 25 && cp - 'a' > 25 do return cp
	switch v {
	case 0:
		return cp
	case 2:
		return alpha(cp, 0x1d400, 0x1d41a, nil)
	case 3:
		return alpha(cp, 0x1d538, 0x1d552, HOLES_DOUBLE[:])
	case 4, 5:
		return alpha(cp, 0x1d49c, 0x1d4b6, HOLES_SCRIPT[:])
	case 6:
		return alpha(cp, 0x1d504, 0x1d51e, HOLES_FRAKTUR[:])
	case 7:
		return alpha(cp, 0x1d5a0, 0x1d5ba, nil)
	case 8:
		return alpha(cp, 0x1d670, 0x1d68a, nil)
	case 9:
		return alpha(cp, 0x1d468, 0x1d482, nil)
	}
	return alpha(cp, 0x1d434, 0x1d44e, HOLES_ITALIC[:])
}

@(private = "file")
letter :: proc(t: ^Math_Work, cp: u32) -> i32 {
	return glyph(t, styled(t, cp))
}

// Relations and their negated forms after \not.
@(private = "file", rodata)
NEGATED := [?]Pair {
	{0x3d, 0x2260},
	{0x2208, 0x2209},
	{0x3c, 0x226e},
	{0x3e, 0x226f},
	{0x2261, 0x2262},
	{0x2282, 0x2284},
	{0x2283, 0x2285},
	{0x2286, 0x2288},
	{0x2287, 0x2289},
	{0x223c, 0x2241},
	{0x2248, 0x2249},
	{0x2264, 0x2270},
	{0x2265, 0x2271},
	{0x2245, 0x2247},
	{0x2223, 0x2224},
	{0x2225, 0x2226},
	{0x220b, 0x220c},
	{0x2203, 0x2204},
}

// A symbol glyph from the command table or the input, negated after \not.
@(private = "file")
symbol :: proc(t: ^Math_Work, char: u32) -> i32 {
	cp := char
	if cp - 0x391 <= 0x64 || (cp < 128 && is_alnum(u8(cp))) do return letter(t, cp)
	if t.not {
		if neg := pair(NEGATED[:], cp); neg != 0 {
			cp = neg
			t.not = false
		}
	}
	n := glyph(t, cp)
	if t.not {
		t.nodes[n].negated = true
		t.not = false
	}
	return n
}

// The atom stack.

@(private = "file")
push :: proc(t: ^Math_Work, nuc: i32, class: u8 = 0, flags: Atom_Flags = {}) {
	if t.a >= MAX_ATOMS {
		t.fail = true
		return
	}
	t.atoms[t.a] = {
		nuc   = nuc,
		class = class,
		flags = flags,
	}
	t.not = false
	t.a += 1
}

// Attach scripts: TeX's rule 18, or limits above and below.
@(private = "file")
atom_box :: proc(t: ^Math_Work, a: ^Math_Atom) -> i32 {
	if a.sup == 0 && a.sub == 0 do return a.nuc
	l := node(t, .List)
	nuc, sup, sub := t.nodes[a.nuc], t.nodes[a.sup], t.nodes[a.sub]
	if .Limits in a.flags ||
	   (.Display_Limits in a.flags && t.style & 3 == 0 && .No_Limits not_in a.flags) {
		w := max(nuc.w, sup.w, sub.w)
		put(t, l, a.nuc, (w - nuc.w) >> 1, 0)
		if a.sup != 0 {
			rise := max(sc(t, UPPER_GAP), sc(t, UPPER_RISE) - sup.d)
			put(t, l, a.sup, (w - sup.w) >> 1 + nuc.ic >> 1, -(nuc.h + sup.d + rise))
		}
		if a.sub != 0 {
			drop := max(sc(t, LOWER_GAP), sc(t, LOWER_DROP) - sub.h)
			put(t, l, a.sub, (w - sub.w) >> 1 - nuc.ic >> 1, nuc.d + sub.h + drop)
		}
		t.nodes[l].w = w
		return l
	}
	u, v: i32 // how far the scripts shift up and down
	if nuc.kind != .Glyph && !nuc.one_glyph {
		u = nuc.h - sc(t, SUP_DROP)
		v = nuc.d + sc(t, SUB_DROP)
	}
	if a.sup != 0 {
		u = max(u, sc(t, t.style & 4 != 0 ? SUP_SHIFT_CRAMPED : SUP_SHIFT), sup.d + sc(t, SUP_BOTTOM_MIN))
		if a.sub != 0 {
			v = max(v, sc(t, SUB_SHIFT))
			gap := u - sup.d - (sub.h - v)
			if gap < sc(t, SUB_SUP_GAP) {
				v += sc(t, SUB_SUP_GAP) - gap
				gap = sc(t, SUP_BOTTOM_MAX_WITH_SUB) - (u - sup.d)
				if gap > 0 {
					u += gap
					v -= gap
				}
			}
		}
	} else {
		v = max(v, sc(t, SUB_SHIFT), sub.h - sc(t, SUB_TOP_MAX))
	}
	put(t, l, a.nuc, 0, 0)
	op := .Op in a.flags
	x := nuc.w
	if a.sup != 0 {
		// An operator's width already holds its italic correction.
		x = op ? nuc.w : nuc.w + nuc.ic
		put(t, l, a.sup, x, -u)
		x += sup.w
	}
	if a.sub != 0 {
		at := op ? nuc.w - nuc.ic : nuc.w
		put(t, l, a.sub, at, v)
		x = max(x, at + sub.w)
	}
	t.nodes[l].w = x + sc(t, SPACE_AFTER_SCRIPT)
	return l
}

// Spacing between atom classes, by left then right class: 1 thin, 2 medium, 3 thick, plus 4
// when script styles drop it.
@(private = "file", rodata)
SPACING := [8][8]u8 {
	{0, 1, 6, 7, 0, 0, 0, 5},
	{1, 1, 0, 7, 0, 0, 0, 5},
	{6, 6, 0, 0, 6, 0, 0, 6},
	{7, 7, 0, 0, 7, 0, 0, 7},
	{0, 0, 0, 0, 0, 0, 0, 0},
	{0, 1, 6, 7, 0, 0, 0, 5},
	{5, 5, 0, 5, 5, 5, 5, 5},
	{5, 1, 6, 7, 5, 0, 5, 5},
}

// Lay out the atoms from `base` on as one horizontal list and pop them.
@(private = "file")
finish :: proc(t: ^Math_Work, base: int) -> i32 {
	// A binary operator without operands on both sides is ordinary.
	prev: u8 = 1
	prev_at: ^Math_Atom
	n := 0
	atoms := t.atoms[base:max(base, t.a)]
	for &a in atoms {
		if a.class == 8 do continue
		if a.class == 2 && 0x5e >> uint(prev) & 1 != 0 do a.class = 0
		if 0x68 >> uint(a.class) & 1 != 0 && prev == 2 do prev_at.class = 0
		prev = a.class
		prev_at = &a
		n += 1
	}
	if prev == 2 do prev_at.class = 0
	t.last_class = n == 1 ? prev_at.class : 0
	l := node(t, .List)
	left := -1
	x, box: i32
	for &a in atoms {
		box = atom_box(t, &a)
		if a.class != 8 {
			if left >= 0 {
				k := i32(SPACING[left][a.class])
				if k != 0 && (t.style & 3 < 2 || k & 4 == 0) do x += sc(t, 111 + k & 3 * 56)
			}
			left = int(a.class)
		}
		put(t, l, box, x, 0)
		x += t.nodes[box].w
	}
	t.nodes[l].w = x
	// A single italic letter keeps its correction for scripts on the group.
	if n == 1 do t.nodes[l].ic = t.nodes[box].ic
	t.a = base
	return l
}

// Reading the source.

// The byte at the position, 0 at the end. A NUL byte also reads 0: the list and text loops
// check the position against the end and read it as U+FFFD.
@(private = "file")
peek :: #force_inline proc(t: ^Math_Work) -> u8 {
	return t.p >= t.e ? 0 : byte_at(t.s, u32(t.p))
}

@(private = "file")
read_cp :: proc(t: ^Math_Work) -> u32 {
	cp, next := utf8_at(t.s, u32(t.p), u32(t.e))
	t.p = int(next)
	return cp
}

@(private = "file")
skip_blank :: proc(t: ^Math_Work) {
	for {
		ch := peek(t)
		if ch == '%' {
			t.p += 1
			for peek(t) != '\n' && peek(t) != 0 do t.p += 1
		} else if is_white_byte(ch) {
			t.p += 1
		} else do return
	}
}

// Skip the byte `ch` if it is next.
@(private = "file")
eat :: proc(t: ^Math_Work, ch: u8) -> bool {
	if peek(t) != ch do return false
	t.p += 1
	return true
}

@(private = "file")
lookup :: proc(name: string) -> ^Math_Command {
	if len(name) == 0 || len(name) > 31 do return nil
	lo, hi := 0, len(MATH_COMMANDS)
	for lo < hi {
		mid := (lo + hi) >> 1
		cmd := &MATH_COMMANDS[mid]
		if cmd.name == name do return cmd
		if len(name) < len(cmd.name) || (len(name) == len(cmd.name) && name < cmd.name) {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return nil
}

// The first symbol command that prints `cp`.
@(private = "file")
lookup_cp :: proc(cp: u32) -> ^Math_Command {
	for &cmd in MATH_COMMANDS do if cmd.kind <= .Opl && u32(cmd.value) == cp do return &cmd
	return nil
}

// Read the command after a backslash at the position. Leaves its name in `cmd_p` and `cmd_len`.
@(private = "file")
read_cmd :: proc(t: ^Math_Work) -> ^Math_Command {
	t.p += 1
	p := t.p
	t.cmd_p = p
	if is_alpha(peek(t)) {
		for is_alpha(peek(t)) do t.p += 1
		t.cmd_len = t.p - p
		if peek(t) == '*' {
			if cmd := lookup(string(t.s[p:t.p + 1])); cmd != nil {
				t.p += 1
				t.cmd_len += 1
				skip_blank(t)
				return cmd
			}
		}
		skip_blank(t)
		return lookup(string(t.s[p:][:t.cmd_len]))
	}
	if t.p >= t.e {
		t.cmd_len = 0
		return nil
	}
	// A whole code point, so `\é` stays valid UTF-8.
	read_cp(t)
	t.cmd_len = t.p - p
	return lookup(string(t.s[p:t.p]))
}

// Read a brace group's raw text, or one token. Returns its start and length and moves past the
// closing brace.
@(private = "file")
raw_arg :: proc(t: ^Math_Work) -> (start, size: int) {
	skip_blank(t)
	if peek(t) != '{' {
		p := t.p
		if peek(t) == '\\' {
			t.p += 1
			if is_alpha(peek(t)) {
				for is_alpha(peek(t)) do t.p += 1
				return p, t.p - p
			}
		}
		if peek(t) != 0 do read_cp(t)
		return p, t.p - p
	}
	t.p += 1
	p := t.p
	depth := 0
	for peek(t) != 0 {
		if peek(t) == '}' {
			if depth == 0 do break
			depth -= 1
		}
		if peek(t) == '{' do depth += 1
		if peek(t) == '\\' do t.p += 1
		if peek(t) != 0 do t.p += 1
	}
	size = t.p - p
	if peek(t) != 0 do t.p += 1
	return p, size
}

// Units and their size in thousandths of a point (mu: of an em).
@(private = "file")
unit_size :: proc(a, b: u8) -> i32 {
	name := [2]u8{a, b}
	switch string(name[:]) {
	case "em":
		return 1000
	case "ex":
		return 431
	case "pt", "bp":
		return 100
	case "mu":
		return 56
	case "px":
		return 63
	case "cm":
		return 2845
	case "mm":
		return 285
	case "in":
		return 7227
	case "pc":
		return 1200
	}
	return 0
}

// A dimension such as `2em`, `-3mu` or `{0.5cm}` in thousandths of an em. Bare numbers are in
// mu when `mu` is set, else in points.
@(private = "file")
dimen :: proc(t: ^Math_Work, mu: bool) -> i32 {
	skip_blank(t)
	brace := eat(t, '{')
	if brace do skip_blank(t)
	neg := eat(t, '-')
	v: i32
	frac: i32 = 1000
	for {
		ch := peek(t)
		if is_digit(ch) {
			if v < 10000000 {
				digit := i32(ch - '0')
				if frac < 1000 {
					v += digit * frac
					frac /= 10
				} else {
					v = v * 10 + digit * 1000
				}
			}
		} else if ch == '.' && frac == 1000 {
			frac = 100
		} else do break
		t.p += 1
	}
	// `v` holds thousandths of the unit.
	skip_blank(t)
	a, b := peek(t), byte_at(t.s, u32(t.p + 1))
	unit := unit_size(a, b)
	if unit == 0 do unit = mu ? 56 : 100
	if is_alpha(a) && is_alpha(b) do t.p += 2
	if brace {
		for peek(t) != '}' && peek(t) != 0 do t.p += 1
		if peek(t) != 0 do t.p += 1
	}
	// At most 1000em, so sums of many kerns stay far from overflow. The product wraps and is
	// divided as unsigned, like upstream.
	v = sc(t, min(i32(u32(v) * u32(unit) / 1000), 1000000))
	return neg ? -v : v
}

// Parsing.

@(private = "file")
List_Flag :: enum u8 {
	Brace,
	Single,
	Lead_Ord,
	Cell,
	Dollar,
	Right,
	Bracket,
	// A macro body: its atoms join the list that is reading the command.
	Inline,
}

@(private = "file")
List_Flags :: bit_set[List_Flag;u8]

// An argument: a brace group, or one token.
@(private = "file")
arg :: proc(t: ^Math_Work) -> i32 {
	skip_blank(t)
	if eat(t, '{') {
		n := parse_list(t, {.Brace})
		eat(t, '}')
		return n
	}
	return parse_list(t, {.Single})
}

@(private = "file")
arg_in :: proc(t: ^Math_Work, style: i32) -> i32 {
	old := t.style
	set_style(t, style)
	n := arg(t)
	set_style(t, old)
	return n
}

// An optional `[...]` argument in `style`, or 0.
@(private = "file")
opt_arg :: proc(t: ^Math_Work, style: i32) -> i32 {
	skip_blank(t)
	if !eat(t, '[') do return 0
	old := t.style
	set_style(t, style)
	n := parse_list(t, {.Bracket})
	set_style(t, old)
	eat(t, ']')
	return n
}

// Attach a script to the last atom since `base`, or to a new empty one.
@(private = "file")
script :: proc(t: ^Math_Work, sup: bool, base: int) {
	t.p += 1
	a := t.a - 1
	if a < base || (sup ? t.atoms[a].sup : t.atoms[a].sub) != 0 {
		push(t, node(t, .List))
		a = t.a - 1
	}
	n := arg_in(t, sup_style(t.style) | (sup ? 0 : 4))
	if t.fail do return
	if sup {
		t.atoms[a].sup = n
	} else {
		t.atoms[a].sub = n
	}
}

// Read a delimiter after \left, \right, \middle or \big: its code point, or `.` for none.
@(private = "file")
read_delim :: proc(t: ^Math_Work) -> u32 {
	skip_blank(t)
	switch peek(t) {
	case 0:
		return '.'
	case '\\':
		cmd := read_cmd(t)
		return cmd != nil && cmd.kind == .Sym ? u32(cmd.value) : '.'
	}
	switch cp := read_cp(t); cp {
	case '<':
		return 0x27e8
	case '>':
		return 0x27e9
	case:
		return cp
	}
}

// Delimiters drawn as paths: shape id | mirrored << 8.
@(private = "file", rodata)
DELIM_SHAPES := [?]Pair {
	{'(', 1},
	{0x27ee, 1},
	{')', 0x101},
	{0x27ef, 0x101},
	{'[', 2},
	{']', 0x102},
	{'{', 3},
	{'}', 0x103},
	{'|', 4},
	{0x2223, 4},
	{0x2016, 5},
	{0x2225, 5},
	{0x27e8, 6},
	{0x2329, 6},
	{0x27e9, 0x106},
	{0x232a, 0x106},
	{0x230a, 7},
	{0x230b, 0x107},
	{0x2308, 8},
	{0x2309, 0x108},
	{'/', 9},
	{'\\', 10},
}

// A delimiter at least `size` tall (total height, base units), centered on the axis when it
// has to grow.
@(private = "file")
delim :: proc(t: ^Math_Work, cp: u32, size: i32) -> i32 {
	if cp == '.' do return kern(t, sc(t, 120))
	n := symbol(t, cp)
	nd := &t.nodes[n]
	if size <= nd.h + nd.d + sc(t, 20) do return n
	axis := sc(t, MATH_AXIS)
	shape := pair(DELIM_SHAPES[:], cp)
	if shape == 0 {
		// No drawn shape: scale the glyph itself, centered on the axis.
		by := size * 1000 / max(nd.h + nd.d, 1)
		nd.scale = u16(min(t.size * by / 1000, 60000))
		nd.w = nd.w * by / 1000
		l := node(t, .List)
		put(t, l, n, 0, (nd.h - nd.d) * by / 2000 - axis)
		set_box(t, l, nd.w, size >> 1 + axis, size >> 1 - axis)
		return l
	}
	nd.kind = .Path
	nd.cp = shape
	w: i32 = 300
	switch shape & 0xff {
	case 1:
		w = min(420 + size / 20, 750)
	case 2, 7, 8:
		w = min(400 + size / 40, 600)
	case 3:
		w = min(480 + size / 30, 750)
	case 5:
		w = 480
	case 6:
		w = min(400 + size / 30, 700)
	case 9, 10:
		w = 100 + size / 3
	}
	set_box(t, n, sc(t, w), size >> 1 + axis, size >> 1 - axis)
	nd.ic = 0
	return n
}

// The size that \left and \right need around a box of height `h` and depth `d`.
@(private = "file")
fence_size :: proc(t: ^Math_Work, h, d: i32) -> i32 {
	delta := max(h - sc(t, MATH_AXIS), d + sc(t, MATH_AXIS))
	return max(delta * 1802 / 1000, delta << 1 - sc(t, 500))
}

// \left ... \middle ... \right
@(private = "file")
left_right :: proc(t: ^Math_Work) -> i32 {
	// The delimiters get their size when the list is complete.
	push_delim :: proc(t: ^Math_Work, cp: u32) {
		push(t, 0, 0, {.Middle})
		if !t.fail do t.atoms[t.a - 1].delim = cp
	}
	base := t.a
	push_delim(t, read_delim(t))
	h, d: i32
	right: u32
	for {
		n := parse_list(t, {.Right})
		push(t, n)
		h = max(h, t.nodes[n].h)
		d = max(d, t.nodes[n].d)
		right = '.'
		if peek(t) != '\\' do break
		cmd := read_cmd(t)
		right = read_delim(t)
		if cmd == nil || cmd.kind != .Left || cmd.value != 2 do break
		push_delim(t, right)
		if t.fail do break
	}
	push_delim(t, right)
	size := fence_size(t, h, d)
	l := node(t, .List)
	x: i32
	for a in t.atoms[base:max(base, t.a)] {
		n := a.nuc
		if .Middle in a.flags do n = delim(t, a.delim, size)
		put(t, l, n, x, 0)
		x += t.nodes[n].w
	}
	t.nodes[l].w = x
	t.a = base
	return l
}

// Text in \text{...}: a brace group, or one character.
@(private = "file")
text_arg :: proc(t: ^Math_Work, styles: Math_Text_Styles) -> i32 {
	skip_blank(t)
	if !eat(t, '{') {
		start := t.p
		if peek(t) != 0 do read_cp(t)
		return source_text(t, start, t.p - start, styles)
	}
	return text_run(t, styles)
}

// The text of a group up to its closing brace: runs of literal bytes, escapes, spaces, $...$,
// symbols, spaces and kerns, and nested text commands. A font switch such as \bf sets the rest
// of the group.
@(private = "file")
text_run :: proc(t: ^Math_Work, styles: Math_Text_Styles) -> i32 {
	base := t.a
	t.depth += 1
	if t.depth > MAX_DEPTH do t.fail = true
	start := t.p
	depth := 0
	run: for !t.fail {
		ch := peek(t)
		if t.p < t.e && ch != '\\' && ch != '$' && ch != '{' && ch != '}' && ch != '~' {
			read_cp(t)
			continue
		}
		if t.p > start do push(t, source_text(t, start, t.p - start, styles))
		if t.p >= t.e do break
		t.p += 1
		switch ch {
		case '}':
			if depth == 0 do break run
			depth -= 1
		case '{':
			depth += 1
		case '~':
			push(t, kern(t, sc(t, 333)))
		case '$':
			old := t.style
			set_style(t, old & 4 | max(old & 3, 1))
			push(t, parse_list(t, {.Dollar}))
			set_style(t, old)
			eat(t, '$')
		case '\\':
			ch = peek(t)
			if is_alpha(ch) {
				t.p -= 1
				cmd := read_cmd(t)
				if cmd == nil {
					// Others print their name.
					push(t, source_text(t, t.cmd_p - 1, t.cmd_len + 1, styles))
					break
				}
				#partial switch cmd.kind {
				case .Font, .Text:
					if cmd.kind == .Font && cmd.value & 0x40 != 0 {
						// A font switch: the rest of the group in its style.
						push(t, text_run(t, text_styles(cmd.value)))
						if depth == 0 do break run
						depth -= 1
					} else {
						// Text and font commands nest, adding their style.
						push(t, text_arg(t, styles + text_styles(cmd.value)))
					}
				case .Sym, .Ital:
					push(t, glyph(t, u32(cmd.value)))
				case .Space, .Kern, .Macro:
					command(t, cmd, base, {})
				case:
					push(t, source_text(t, t.cmd_p - 1, t.cmd_len + 1, styles))
				}
			} else {
				// A whole code point, so `\é` stays valid UTF-8.
				start = t.p
				if ch != 0 do read_cp(t)
				if ch == ' ' || ch == ',' {
					push(t, kern(t, sc(t, ch == ' ' ? 333 : 167)))
				} else if ch != '\\' && ch != 0 {
					push(t, source_text(t, start, t.p - start, styles))
				}
			}
		}
		start = t.p
	}
	t.depth -= 1
	return finish(t, base)
}

// The styles of a \text command's value.
@(private = "file")
text_styles :: proc(value: u16) -> Math_Text_Styles {
	switch value & 0xf {
	case 2:
		return {.Bold}
	case 1:
		return {.Italic}
	case 8:
		return {.Mono}
	}
	return {}
}

// The code point that prints `cp` in text of `styles`. STIX Two Math has no bold face, so bold
// letters, digits and Greek print as math bold ones.
math_text_cp :: proc(cp: u32, styles: Math_Text_Styles) -> u32 {
	if .Bold not_in styles || .Mono in styles do return cp
	italic := .Italic in styles
	if cp - 'A' <= 25 do return cp + (italic ? 0x1d427 : 0x1d3bf)
	if cp - 'a' <= 25 do return cp + (italic ? 0x1d421 : 0x1d3b9)
	if cp - '0' <= 9 do return cp + 0x1d79e
	return greek(cp, italic ? 0x1d71c : 0x1d6a8)
}

// A run of source text, which keeps a macro copy it points into.
@(private = "file")
source_text :: proc(t: ^Math_Work, start, size: int, styles: Math_Text_Styles) -> i32 {
	if t.in_src do t.pin = max(t.pin, start + size)
	return text_node(t, string(t.s[start:][:size]), styles)
}

// A text run measured with the main fonts.
@(private = "file")
text_node :: proc(t: ^Math_Work, text: string, styles: Math_Text_Styles) -> i32 {
	n := node(t, .Text)
	t.nodes[n].text = text
	t.nodes[n].styles = styles
	mono := .Mono in styles
	w, h, d: i32
	bytes := transmute([]u8)text
	for p := u32(0); p < u32(len(bytes)); {
		cp, next := utf8_at(bytes, p, u32(len(bytes)))
		p = next
		if cp == ' ' {
			w += mono ? 600 : 333
			continue
		}
		g := metrics(math_text_cp(cp, styles))
		w += mono ? 600 : g.w
		h = max(h, g.h)
		d = max(d, g.d)
	}
	set_box(t, n, sc(t, w), sc(t, h), sc(t, d))
	return n
}

// A big operator: in display style the text glyph grows to the display size (integrals to the
// font's minimum display height), centered on the axis.
@(private = "file")
big_op :: proc(t: ^Math_Work, cp: u32) -> i32 {
	n := glyph(t, cp)
	g := &t.nodes[n]
	f: i32 = 1000
	if t.style & 3 == 0 do f = cp - 0x222b <= 8 ? 1800 : 1300
	g.scale = u16(t.size * f / 1000)
	half := (g.h + g.d) * f / 2000
	axis := sc(t, MATH_AXIS)
	l := node(t, .List)
	put(t, l, n, 0, (g.h - g.d) * f / 2000 - axis)
	// The italic correction widens the operator; a subscript tucks under it.
	ic := g.ic * f / 1000
	set_box(t, l, g.w * i32(g.scale) / t.size + ic, half + axis, half - axis)
	t.nodes[l].ic = ic
	return l
}

// An operator name such as `lim`; `split` puts a thin space after that many letters.
@(private = "file")
op_name :: proc(t: ^Math_Work, start, size, split: int) -> i32 {
	if split == 0 do return source_text(t, start, size, {})
	l := node(t, .List)
	n := source_text(t, start, split, {})
	put(t, l, n, 0, 0)
	put(t, l, source_text(t, start + split, size - split, {}), t.nodes[n].w + sc(t, 167), 0)
	return l
}

// A delimiter in braces, as \genfrac takes them: its code point, or `.`.
@(private = "file")
brace_delim :: proc(t: ^Math_Work) -> u32 {
	start, size := raw_arg(t)
	if size == 0 do return '.'
	end := t.p
	t.p = start
	cp := read_delim(t)
	t.p = end
	return cp
}

// \frac, \binom, \genfrac and their kin. `x`: style (0 the current one, 1 display, 2 text) |
// an ENV_DELIMS pair << 2 | 16 without a rule | 32 for \genfrac, which reads its delimiters,
// rule and style first. A `num` of -1 reads both parts as arguments (`\over` passes the parts
// it parsed); a `rule` of -1 is the default rule.
@(private = "file")
frac :: proc(t: ^Math_Work, x: u32, num: i32 = -1, den: i32 = 0, rule: i32 = -1) -> i32 {
	num, den, rule := num, den, rule
	old := t.style
	style := old
	if x & 3 != 0 do style = old & 4 | i32(x & 3 - 1)
	left := ENV_DELIMS[x >> 2 & 3][0]
	right := ENV_DELIMS[x >> 2 & 3][1]
	if x & 16 != 0 do rule = 0
	if x & 32 != 0 {
		left = brace_delim(t)
		right = brace_delim(t)
		// An empty rule argument is the default rule.
		skip_blank(t)
		if has_at(t.s, u32(t.p), "{}") {
			t.p += 2
		} else {
			rule = dimen(t, false)
		}
		start, size := raw_arg(t)
		if size != 0 do style = old & 4 | i32(t.s[start] - '0') & 3
	}
	if num < 0 {
		num = arg_in(t, frac_style(style))
		den = arg_in(t, frac_style(style) | 4)
	}
	set_style(t, style)
	display := style & 3 == 0
	if rule < 0 do rule = sc(t, MATH_RULE)
	axis := sc(t, MATH_AXIS)
	fenced := left != '.' || right != '.'
	// A fraction without delimiters has null delimiter spaces.
	pad := fenced ? 0 : sc(t, 120)
	n, d := t.nodes[num], t.nodes[den]
	u, v: i32
	if rule == 0 {
		u = sc(t, display ? STACK_TOP_DISPLAY : STACK_TOP)
		v = sc(t, display ? STACK_BOTTOM_DISPLAY : STACK_BOTTOM)
		clear_gap := sc(t, display ? STACK_GAP_DISPLAY : STACK_GAP)
		gap := u - n.d - (d.h - v)
		if gap < clear_gap {
			gap = (clear_gap - gap) >> 1
			u += gap
			v += gap
		}
	} else {
		u = sc(t, display ? FRAC_SHIFT_DISPLAY : FRAC_SHIFT)
		v = u
		clear_gap := sc(t, display ? FRAC_GAP_DISPLAY : FRAC_GAP)
		gap := u - n.d - (axis + rule >> 1)
		if gap < clear_gap do u += clear_gap - gap
		gap = axis - rule >> 1 - (d.h - v)
		if gap < clear_gap do v += clear_gap - gap
	}
	w := max(n.w, d.w)
	l := node(t, .List)
	put(t, l, num, pad + (w - n.w) >> 1, -u)
	put(t, l, den, pad + (w - d.w) >> 1, v)
	if rule != 0 {
		r := node(t, .Rule)
		set_box(t, r, w, rule >> 1, rule - rule >> 1)
		put(t, l, r, pad, -axis)
	}
	t.nodes[l].w = w + pad << 1
	if fenced {
		size := sc(t, display ? 2390 : 1010)
		o := node(t, .List)
		r := delim(t, left, size)
		put(t, o, r, 0, 0)
		at := t.nodes[r].w
		put(t, o, l, at, 0)
		at += t.nodes[l].w
		r = delim(t, right, size)
		put(t, o, r, at, 0)
		t.nodes[o].w = at + t.nodes[r].w
		l = o
	}
	set_style(t, old)
	return l
}

// \sqrt[index]{body}: a drawn radical sign whose bar runs over the body.
@(private = "file")
sqrt :: proc(t: ^Math_Work) -> i32 {
	index := opt_arg(t, 3)
	body := arg_in(t, t.style | 4)
	b := t.nodes[body]
	rule := sc(t, MATH_RULE)
	gap := sc(t, t.style & 3 == 0 ? RADICAL_GAP_DISPLAY : RADICAL_GAP)
	inner := b.h + b.d + gap + rule
	size := max(inner, sc(t, 1100))
	gap += (size - inner) >> 1
	sign := sc(t, 640) + min(size / 12, 300)
	h := b.h + gap + rule
	path := path_node(t, 11, sign + b.w + sc(t, 60), h, sign)
	t.nodes[path].d = size - h
	l := node(t, .List)
	x: i32
	if index != 0 {
		// The degree sits over the sign's tick, and the sign moves right when the degree is wide.
		at := sc(t, RADICAL_KERN_BEFORE)
		x = at + t.nodes[index].w - sc(t, RADICAL_KERN_AFTER)
		if x < 0 {
			at -= x
			x = 0
		}
		put(t, l, index, at, size - h - size * RADICAL_RAISE / 100)
	}
	put(t, l, path, x, 0)
	put(t, l, body, x + sign, 0)
	t.nodes[l].h += sc(t, RADICAL_ASCENDER)
	return l
}

// A path node above or below a box: hats, tildes, arrows, braces.
@(private = "file")
path_node :: proc(t: ^Math_Work, shape: u32, w, h, e: i32) -> i32 {
	n := node(t, .Path)
	t.nodes[n].cp = shape
	t.nodes[n].e = e
	set_box(t, n, w, h, 0)
	return n
}

// Heads of the wide arrows 17 to 23 (see the arrow path).
@(private = "file", rodata)
WIDE_ARROWS := [7]i32{0x01, 0x02, 0x03, 0x05, 0x11, 0x12, 0x28}

// \overline, \widehat, \overbrace and the other wide accents. `x`: the shape (1 and 2 are
// rules, 17 to 23 arrows, others path 20 + shape) | 32 below the body | 64 limits.
@(private = "file")
wide :: proc(t: ^Math_Work, x: u32, body: i32) -> i32 {
	shape := x & 31
	l := wrap(t, body)
	list := &t.nodes[l]
	b := t.nodes[body]
	w := b.w
	if shape <= 2 {
		rule := sc(t, MATH_RULE)
		n := node(t, .Rule)
		set_box(t, n, w, rule, 0)
		if shape == 1 {
			put(t, l, n, 0, -(b.h + sc(t, OVERBAR_GAP)))
			list.h += rule
		} else {
			put(t, l, n, 0, b.d + sc(t, OVERBAR_GAP) + rule)
			list.d += rule
		}
		list.ic = b.ic
		return l
	}
	w = max(w, sc(t, 450))
	h := sc(t, shape >= 5 ? 250 : min(160 + w / 25, 320))
	stroke := sc(t, 50)
	if shape >= 17 {
		stroke = WIDE_ARROWS[shape - 17] | stroke << 10
		shape = 5
	}
	n := path_node(t, shape + 20, w, h, stroke)
	if x & 32 != 0 {
		put(t, l, n, (b.w - w) >> 1, b.d + h + sc(t, 100))
		list.d += sc(t, 60)
	} else {
		put(t, l, n, (b.w - w) >> 1, -(b.h + sc(t, 100)))
		list.h += sc(t, 40)
	}
	list.w = b.w
	return l
}

// \hat and the other accents over one box.
@(private = "file")
accent :: proc(t: ^Math_Work, cp: u32, body: i32) -> i32 {
	b := t.nodes[body]
	raise := b.h - min(b.h, sc(t, ACCENT_BASE))
	a: i32
	if cp == 0x20d7 {
		a = path_node(t, 25, min(max(b.w, sc(t, 380)), sc(t, 560)), sc(t, 180), 1 | sc(t, 36) << 10)
		raise += sc(t, ACCENT_BASE) + sc(t, 60)
	} else {
		a = glyph(t, cp)
		// \dddot and \ddddot: three or four dot accents in a row.
		if cp - 0x20db <= 1 {
			a = node(t, .List)
			for i := i32(cp - 0x20d8) - 1; i >= 0; i -= 1 do put(t, a, glyph(t, 0x2d9), i * sc(t, 210), 0)
		}
	}
	l := wrap(t, body)
	// The accent's attachment point goes over the base's.
	put(t, l, a, (b.w - t.nodes[a].w) >> 1 + b.acc - t.nodes[a].acc, -raise)
	list := &t.nodes[l]
	list.w = b.w
	list.ic = b.ic
	// An accent over one glyph takes scripts as the glyph does: \hat{y}_c sets c as high as in
	// y_c.
	list.one_glyph = t.nodes[core(t, body)].kind == .Glyph
	return l
}

// The node inside lists that hold only one child each.
@(private = "file")
core :: proc(t: ^Math_Work, n: i32) -> i32 {
	i := n
	for {
		nd := &t.nodes[i]
		if nd.kind != .List || nd.first == 0 || nd.first != nd.tail do return i
		i = nd.first
	}
}

// Arrow heads of the extensible arrows other than right (see the arrow path).
@(private = "file", rodata)
ARROW_HEADS := [?]Pair {
	{0x2190, 0x02},
	{0x21a9, 0x02},
	{0x21d0, 0x06},
	{0x21d2, 0x05},
	{0x2194, 0x03},
	{0x21cc, 0x93},
	{0x21d4, 0x07},
	{0x21a6, 0x09},
	{0x21c0, 0x11},
	{0x21c1, 0x41},
	{0x21bc, 0x12},
	{0x21bd, 0x42},
	{0x21cb, 0x193},
	{0x21c4, 0x83},
	{0x219e, 0x02},
	{'=', 0x04},
}

// \xrightarrow[below]{above} and the other extensible arrows.
@(private = "file")
xarrow :: proc(t: ^Math_Work, cp: u32) -> i32 {
	below := opt_arg(t, sup_style(t.style))
	above := arg_in(t, sup_style(t.style))
	w := max(max(t.nodes[above].w, t.nodes[below].w) + sc(t, 560), sc(t, 1000))
	heads := pair(ARROW_HEADS[:], cp)
	if heads == 0 do heads = 1
	axis := sc(t, MATH_AXIS)
	n := path_node(t, 31, w, axis + sc(t, 130), i32(heads) | sc(t, 40) << 10)
	l := wrap(t, n)
	put(t, l, above, (w - t.nodes[above].w) >> 1, -(axis + sc(t, 220) + t.nodes[above].d))
	put(t, l, below, (w - t.nodes[below].w) >> 1, sc(t, 220) - axis + t.nodes[below].h)
	t.nodes[l].w = w
	return l
}

// Environments.

@(private = "file")
Env_Kind :: enum u8 {
	Matrix,
	Cases,
	Aligned,
	Gathered,
	Array,
}

@(private = "file")
Env :: struct {
	name:        string,
	kind:        Env_Kind,
	cell_style:  u8, // 0 text, 1 display, 2 script
	left, right: u8, // ENV_DELIMS index, 0 for none
	takes_arg:   bool,
}

@(private = "file", rodata)
ENVS := [?]Env {
	{"matrix", .Matrix, 0, 0, 0, false},
	{"pmatrix", .Matrix, 0, 1, 1, false},
	{"bmatrix", .Matrix, 0, 2, 2, false},
	{"Bmatrix", .Matrix, 0, 3, 3, false},
	{"vmatrix", .Matrix, 0, 4, 4, false},
	{"Vmatrix", .Matrix, 0, 5, 5, false},
	{"smallmatrix", .Matrix, 2, 0, 0, false},
	{"cases", .Cases, 0, 3, 0, false},
	{"dcases", .Cases, 1, 3, 0, false},
	{"rcases", .Cases, 0, 0, 3, false},
	{"aligned", .Aligned, 1, 0, 0, false},
	{"align", .Aligned, 1, 0, 0, false},
	{"align*", .Aligned, 1, 0, 0, false},
	{"split", .Aligned, 1, 0, 0, false},
	{"flalign", .Aligned, 1, 0, 0, false},
	{"flalign*", .Aligned, 1, 0, 0, false},
	{"alignat", .Aligned, 1, 0, 0, true},
	{"alignat*", .Aligned, 1, 0, 0, true},
	{"alignedat", .Aligned, 1, 0, 0, true},
	{"gathered", .Gathered, 1, 0, 0, false},
	{"gather", .Gathered, 1, 0, 0, false},
	{"gather*", .Gathered, 1, 0, 0, false},
	{"equation", .Gathered, 1, 0, 0, false},
	{"equation*", .Gathered, 1, 0, 0, false},
	{"multline", .Gathered, 1, 0, 0, false},
	{"multline*", .Gathered, 1, 0, 0, false},
	{"array", .Array, 0, 0, 0, false},
	{"darray", .Array, 1, 0, 0, false},
	{"subarray", .Array, 2, 0, 0, false},
	{"CD", .Matrix, 0, 0, 0, false},
}

@(private = "file", rodata)
ENV_DELIMS := [6][2]u32{{'.', '.'}, {'(', ')'}, {'[', ']'}, {'{', '}'}, {'|', '|'}, {0x2016, 0x2016}}

// Rows and columns separated by `&` and `\\`: the environment `name`, or with `root` the whole
// formula.
@(private = "file")
grid :: proc(t: ^Math_Work, name: string, root: bool) -> i32 {
	env: Env
	if root do env.kind = .Aligned
	else do for &e in ENVS do if e.name == name do env = e
	old := t.style
	cell_style := old
	if !root do cell_style = env.cell_style == 1 ? 0 : env.cell_style == 2 ? 2 : 1
	base := t.c
	// 64 bytes of column alignments, then the cells.
	cells := base + 16
	if cells >= CELL_WORDS {
		t.fail = true
		return node(t, .List)
	}
	aligns: [64]u8 = 'c'
	bars: u64
	if env.kind == .Array {
		// The column spec of an array.
		at, size := raw_arg(t)
		end := at + size
		col: uint
		for at < end {
			ch := byte_at(t.s, u32(at))
			at += 1
			if ch == '|' || ch == ':' do bars |= 1 << col
			if ch == 'l' || ch == 'c' || ch == 'r' {
				if col < 63 {
					aligns[col] = ch
					col += 1
				}
			} else if byte_at(t.s, u32(at)) == '{' {
				// Skip the braces of @{...}, p{...} and the like.
				at += 1
				for at < end && t.s[at] != '}' do at += 1
				at += 1
			}
		}
	}
	if env.takes_arg do raw_arg(t)
	t.c = cells
	// Parse the cells.
	hline: u32
	col, row: i32
	for {
		if t.c + 4 >= CELL_WORDS {
			t.fail = true
			break
		}
		t.hline = false
		set_style(t, cell_style)
		n := parse_list(t, env.kind == .Aligned && col & 1 != 0 ? {.Cell, .Lead_Ord} : {.Cell})
		set_style(t, old)
		cell := t.cells[t.c:][:4]
		cell[0], cell[1], cell[2], cell[3] = n, col, row, 0
		if t.hline && row < 32 do hline |= 1 << uint(row)
		t.c += 4
		if t.fail || peek(t) == 0 do break
		if eat(t, '&') {
			col += 1
			continue
		}
		if cmd := read_cmd(t); cmd != nil && cmd.kind == .Cr {
			if eat(t, '[') {
				cell[3] = dimen(t, false)
				eat(t, ']')
			}
			row += 1
			col = 0
			continue
		}
		// \end closes an environment; the formula itself has none.
		raw_arg(t)
		if !root do break
		col += 1
	}
	// A final row that holds one empty cell is dropped.
	if at := t.c - 4; at > cells && t.cells[at + 1] == 0 {
		if n := &t.nodes[t.cells[at]]; n.w == 0 && n.first == 0 do t.c = at
	}
	// One cell: the formula itself.
	if root && t.c == cells + 4 {
		t.c = base
		return t.cells[cells]
	}
	set_style(t, cell_style)
	defer {
		t.c = base
		set_style(t, old)
	}
	// Script-style grids have half the row struts of others, and a subarray no padding, as in
	// KaTeX.
	half := cell_style & 3 == 2
	pad := env.kind == .Array && !half ? sc(t, 500) : 0
	// Column widths, then row heights and depths, after the cells.
	ncols, nrows: i32
	widths := t.c
	for at := cells; at < widths; at += 4 {
		ncols = max(ncols, t.cells[at + 1] + 1)
		nrows = max(nrows, t.cells[at + 2] + 1)
	}
	if widths + int(ncols + nrows * 3) >= CELL_WORDS {
		t.fail = true
		return node(t, .List)
	}
	rows := widths + int(ncols)
	for &word in t.cells[widths:rows + int(nrows) * 3] do word = 0
	for at := cells; at < widths; at += 4 {
		n := &t.nodes[t.cells[at]]
		w := &t.cells[widths + int(t.cells[at + 1])]
		w^ = max(w^, n.w)
		r := t.cells[rows + int(t.cells[at + 2]) * 3:][:3]
		r[0] = max(r[0], n.h)
		r[1] = max(r[1], n.d)
		r[2] = max(r[2], t.cells[at + 3])
	}
	// Struts and row gaps; aligned and gathered rows add \jot.
	total: i32
	jot := env.kind == .Aligned || env.kind == .Gathered ? sc(t, 300) : 0
	for i in 0 ..< nrows {
		r := t.cells[rows + int(i) * 3:][:3]
		r[0] = max(r[0], sc(t, half ? 600 : 840))
		r[1] = max(r[1], sc(t, half ? 257 : 360)) + r[2] + (i + 1 < nrows ? jot : 0)
		total += r[0] + r[1]
	}
	l := node(t, .List)
	top := -(total >> 1 + sc(t, MATH_AXIS))
	columns := rows + int(nrows) * 3
	if columns + int(ncols) >= CELL_WORDS {
		t.fail = true
		return l
	}
	vertical_rule :: proc(t: ^Math_Work, l, x, top, total: i32) {
		rule := node(t, .Rule)
		set_box(t, rule, sc(t, 50), 0, total)
		put(t, l, rule, x, top)
	}
	x := pad
	for i in 0 ..< ncols {
		t.cells[columns + int(i)] = x
		if bars >> uint(i & 63) & 1 != 0 do vertical_rule(t, l, x - (i != 0 ? sc(t, 500) : 0), top, total)
		x += t.cells[widths + int(i)]
		if i + 1 < ncols {
			gap: i32 = half ? 333 : 1000
			if env.kind == .Aligned do gap = i & 1 != 0 ? 1000 : 0
			x += sc(t, gap)
		}
	}
	x += pad
	if bars >> uint(ncols & 63) & 1 != 0 do vertical_rule(t, l, x - sc(t, 50), top, total)
	w := x
	// Place the cells.
	for at := cells; at < widths; at += 4 {
		n, c, r := t.cells[at], int(t.cells[at + 1]), int(t.cells[at + 2])
		y := top
		for i in 0 ..< r do y += t.cells[rows + i * 3] + t.cells[rows + i * 3 + 1]
		y += t.cells[rows + r * 3]
		align: u8 = c < 64 ? aligns[c] : 'c'
		if env.kind == .Cases do align = 'l'
		if env.kind == .Aligned && ncols > 1 do align = c & 1 != 0 ? 'l' : 'r'
		x = t.cells[columns + c]
		gap := t.cells[widths + c] - t.nodes[n].w
		if align == 'c' do x += gap >> 1
		if align == 'r' do x += gap
		put(t, l, n, x, y)
	}
	// Rules from \hline, above their rows.
	y := top
	for i in 0 ..= nrows {
		if i < 32 && hline >> uint(i) & 1 != 0 {
			rule := node(t, .Rule)
			set_box(t, rule, w, 0, sc(t, 50))
			put(t, l, rule, 0, y)
		}
		if i < nrows do y += t.cells[rows + int(i) * 3] + t.cells[rows + int(i) * 3 + 1]
	}
	set_style(t, old)
	set_box(t, l, w, -top, top + total)
	// Delimiters around the grid.
	if env.left == 0 && env.right == 0 do return l
	size := fence_size(t, t.nodes[l].h, t.nodes[l].d)
	o := node(t, .List)
	n := delim(t, ENV_DELIMS[env.left][0], size)
	put(t, o, n, 0, 0)
	x = t.nodes[n].w + (env.left != 0 ? 0 : sc(t, 120))
	put(t, o, l, x, 0)
	x += w
	n = delim(t, ENV_DELIMS[env.right][1], size)
	put(t, o, n, x, 0)
	t.nodes[o].w = x + t.nodes[n].w
	return o
}

// Commands.

// Run a command that the list since `base` is reading.
@(private = "file")
command :: proc(t: ^Math_Work, cmd: ^Math_Command, base: int, flags: List_Flags) {
	x := u32(cmd.value)
	class := cmd.class
	// The flags of a list that takes the rest of the current one.
	rest := flags - {.Single, .Lead_Ord, .Inline}
	switch cmd.kind {
	case .Sym:
		push(t, symbol(t, x), class)
	case .Ital:
		// Greek in the current letter font.
		push(t, letter(t, x))
	case .Op:
		push(t, big_op(t, x), 1, {.Op})
	case .Opl:
		push(t, big_op(t, x), 1, {.Op, .Display_Limits})
	case .Fn:
		push(t, op_name(t, t.cmd_p, t.cmd_len, int(x)), 1)
	case .Fnl:
		push(t, op_name(t, t.cmd_p, t.cmd_len, int(x)), 1, {.Display_Limits})
	case .Accent:
		push(t, accent(t, x, arg(t)))
	case .Wide:
		// Braces take limits like operators.
		n := wide(t, x, arg(t))
		if x & 0x40 != 0 {
			push(t, n, 1, {.Limits})
		} else {
			push(t, n)
		}
	case .Frac:
		// An ordinary atom, as in KaTeX and MathJax, not TeX's inner.
		push(t, frac(t, x))
	case .Sqrt:
		push(t, sqrt(t))
	case .Left:
		// A stray \right or \middle drops its delimiter.
		if x != 0 {
			read_delim(t)
			return
		}
		push(t, left_right(t), 7)
	case .Big:
		cp := read_delim(t)
		push(t, delim(t, cp, sc(t, i32(600 + x * 600))), class)
	case .Font:
		// \bf and the other old switches set the rest of the list.
		if x & 0x40 != 0 {
			t.variant = i32(x & 0xf)
			return
		}
		// \mathsfit (11) sets sans-serif, then slants it.
		old := t.variant
		t.variant = x == 11 ? 7 : i32(x)
		n := arg(t)
		t.variant = old
		if x == 11 do slant(t, n)
		push(t, n, t.last_class)
	case .Text:
		push(t, text_arg(t, text_styles(cmd.value)))
	case .Space:
		// In mu.
		push(t, kern(t, sc(t, (i32(x) - 0x40) * 1000 / 18)), 8)
	case .Style:
		// Style switches set the rest of the list.
		old := t.style
		set_style(t, i32(x))
		n := parse_list(t, rest)
		set_style(t, old)
		push(t, n)
	case .Color:
		// \color{c} sets the rest of the list, \textcolor{c}{x} its argument.
		color := color_arg(t)
		n := x != 0 ? arg(t) : parse_list(t, rest)
		if color != "" do t.nodes[n].text = color
		push(t, n)
	case .Begin:
		start, size := raw_arg(t)
		push(t, grid(t, string(t.s[start:][:size]), false))
	case .End:
		// A stray \end{name}.
		raw_arg(t)
	case .Over:
		// \overset, \underset, \stackrel
		over := arg_in(t, sup_style(t.style))
		n := arg(t)
		push(t, n, x == 2 ? 3 : t.last_class, {.Limits})
		if t.fail do return
		if x == 1 {
			t.atoms[t.a - 1].sub = over
		} else {
			t.atoms[t.a - 1].sup = over
		}
	case .Xarrow:
		push(t, xarrow(t, x), 3)
	case .Phantom:
		phantom(t, x)
	case .Boxed:
		if x >= 4 {
			cancel(t, x)
		} else {
			boxed(t, x)
		}
	case .Not:
		t.not = true
	case .Opname:
		old := t.variant
		t.variant = 0
		n := arg(t)
		t.variant = old
		push(t, n, 1, x != 0 ? {.Display_Limits} : {})
	case .Limits:
		// \limits, \nolimits, \displaylimits
		if t.a - 1 >= base {
			a := &t.atoms[t.a - 1]
			a.flags = a.flags - {.Limits, .No_Limits, .Display_Limits} + {Atom_Flag(x)}
		}
	case .Mod:
		// \bmod, \pmod, \mod, \pod
		if x == 0 {
			push(t, text_node(t, "mod", {}), 2)
			return
		}
		push(t, kern(t, sc(t, t.style & 3 < 2 ? 1000 : 444)), 8)
		if x != 2 do push(t, symbol(t, '('), 4)
		if x != 3 {
			push(t, text_node(t, "mod", {}))
			push(t, kern(t, sc(t, 333)), 8)
		}
		push(t, arg(t))
		if x != 2 do push(t, symbol(t, ')'), 5)
	case .Kern:
		kern_command(t, x)
	case .Cr:
		// A stray \\.
		if peek(t) == '[' {
			dimen(t, false)
			eat(t, ']')
		}
	case .Ignore:
		// \label and \tag drop their argument, \hline marks the row.
		if x == 1 || x == 2 do raw_arg(t)
		if x == 3 do t.hline = true
	case .Mathop:
		// \mathop, \mathbin and the other class commands.
		n := arg(t)
		push(t, n, x == 0 ? 1 : x == 8 ? 0 : u8(x), x == 0 ? {.Display_Limits} : {})
	case .Macro:
		macro(t, cmd)
	}
}

// \phantom, \hphantom, \vphantom, \smash, \mathstrut, and the laps.
@(private = "file")
phantom :: proc(t: ^Math_Work, x: u32) {
	if x == 4 {
		n := kern(t, 0)
		set_box(t, n, 0, sc(t, 750), sc(t, MATH_AXIS))
		push(t, n, 8)
		return
	}
	if x >= 5 {
		// \mathllap, \mathrlap, \mathclap; \llap and the others take text.
		m := x & 8 != 0 ? text_arg(t, {}) : arg(t)
		n := node(t, .List)
		w := t.nodes[m].w
		put(t, n, m, x & 7 == 5 ? -w : x & 7 == 6 ? 0 : w / -2, 0)
		t.nodes[n].w = 0
		push(t, n)
		return
	}
	m := arg(t)
	n: i32
	if x == 3 {
		n = wrap(t, m)
		t.nodes[n].h = 0
		t.nodes[n].d = 0
	} else {
		n = kern(t, x == 2 ? 0 : t.nodes[m].w)
		if x != 1 {
			t.nodes[n].h = t.nodes[m].h
			t.nodes[n].d = t.nodes[m].d
		}
	}
	push(t, n)
}

// \cancel, \bcancel, \xcancel: lines across the box that add no size, padded as KaTeX pads
// them; \sout: a rule at the axis.
@(private = "file")
cancel :: proc(t: ^Math_Work, x: u32) {
	m := arg(t)
	n := wrap(t, m)
	b := t.nodes[m]
	if x == 7 {
		l := node(t, .Rule)
		rule, axis := sc(t, MATH_RULE), sc(t, MATH_AXIS)
		set_box(t, l, b.w, axis + rule >> 1, rule >> 1 - axis)
		put(t, n, l, 0, 0)
	} else {
		// One glyph gets vertical padding, anything else horizontal.
		one := t.nodes[core(t, m)].kind == .Glyph
		pad := sc(t, 200)
		across, up := one ? 0 : pad, one ? pad : 0
		// Path 9 is a slash, 10 a backslash.
		for shape in u32(9) ..= 10 {
			if x != 6 && x + 5 != shape do continue
			l := path_node(t, shape, b.w + across << 1, b.h + up, 0)
			t.nodes[l].d = b.d + up
			put(t, n, l, -across, 0)
		}
	}
	set_box(t, n, b.w, b.h, b.d)
	push(t, n)
}

// \boxed sets its argument in display style, as amsmath does; \fbox, \colorbox{bg} and
// \fcolorbox{frame}{bg} take text.
@(private = "file")
boxed :: proc(t: ^Math_Work, x: u32) {
	frame, fill: string
	if x == 3 do frame = color_arg(t)
	if x >= 2 do fill = color_arg(t)
	m := x != 0 ? text_arg(t, {}) : arg_in(t, 0)
	pad := sc(t, 300)
	b := t.nodes[m]
	n := node(t, .List)
	if fill != "" {
		l := node(t, .Rule)
		set_box(t, l, b.w + pad << 1, b.h + pad, b.d + pad)
		l = wrap(t, l)
		t.nodes[l].text = fill
		put(t, n, l, 0, 0)
	}
	if x != 2 {
		l := path_node(t, 32, b.w + pad << 1, b.h + pad, sc(t, 40))
		t.nodes[l].d = b.d + pad
		if frame != "" {
			l = wrap(t, l)
			t.nodes[l].text = frame
		}
		put(t, n, l, 0, 0)
	}
	put(t, n, m, pad, 0)
	push(t, n)
}

@(private = "file")
kern_command :: proc(t: ^Math_Work, x: u32) {
	switch x {
	case 2:
		// \rule[raise]{width}{height}
		skip_blank(t)
		raise: i32
		if eat(t, '[') {
			raise = dimen(t, false)
			eat(t, ']')
		}
		w := max(dimen(t, false), 0)
		n := node(t, .Rule)
		set_box(t, n, w, raise + max(dimen(t, false), 0), -raise)
		push(t, n)
	case 3, 4:
		// \raisebox{lift}{text}; \vcenter{math} centers its box on the axis.
		m, down: i32
		if x == 3 {
			down = -dimen(t, false)
			m = text_arg(t, {})
		} else {
			m = arg(t)
			down = (t.nodes[m].h - t.nodes[m].d) >> 1 - sc(t, MATH_AXIS)
		}
		n := node(t, .List)
		put(t, n, m, 0, down)
		push(t, n)
	case:
		// \hspace, \kern, \mkern
		push(t, kern(t, dimen(t, x != 0)), 8)
	}
}

// The body's TeX parses here as if it were the source. A body with an argument is copied past
// the source first, with the argument's source for #1 to #4 (see tables/math.txt).
@(private = "file")
macro :: proc(t: ^Math_Work, cmd: ^Math_Command) {
	body := cmd.body
	takes_arg := cmd.class != 0
	start, dst: int
	if takes_arg {
		from, size := raw_arg(t)
		start = t.top
		dst = start
		for i := 0; i < len(body); i += 1 {
			if body[i] != '#' {
				t.src[dst] = body[i]
				dst += 1
			} else {
				i += 1
				which := body[i]
				depth := 0
				for p := from; p < from + size; {
					// A pass writes up to 12 bytes; the area's last 32 stay free.
					if dst >= SRC_SIZE - 32 {
						t.fail = true
						return
					}
					ch := t.s[p]
					p += 1
					if ch == '\\' {
						t.src[dst] = ch
						dst += 1
						ch = byte_at(t.s, u32(p))
						p += 1
					} else {
						depth += int(ch == '{') - int(ch == '}')
						if ch == '|' && depth == 0 && which != '1' {
							// What #2, #3 and #4 put in place of a top-level `|`.
							bar := which == '2' ? `\mid ` : which == '3' ? `\,\middle|\,` : `\;\middle|\;`
							dst += copy(t.src[dst:], bar)
							continue
						}
					}
					t.src[dst] = ch
					dst += 1
				}
			}
			if dst >= SRC_SIZE - 32 {
				t.fail = true
				return
			}
		}
		for &b in t.src[dst:][:8] do b = 0
		t.top = dst + 8
	}
	old_s, old_in_src, old_p, old_e := t.s, t.in_src, t.p, t.e
	splits := t.n_splits
	if takes_arg {
		t.s, t.in_src, t.p, t.e = t.src[:], true, start, dst
	} else {
		t.s, t.in_src, t.p, t.e = transmute([]u8)body, false, 0, len(body)
	}
	parse_list(t, {.Inline})
	t.s, t.in_src, t.p, t.e = old_s, old_in_src, old_p, old_e
	// No node points into the copied body, so its space and the splits found in it are free
	// again.
	if takes_arg && t.pin <= start {
		t.top = start
		t.n_splits = splits
	}
}

// Read a color argument, "" when it is not a safe color name: ASCII letters, digits and `#`, up
// to 32 bytes.
@(private = "file")
color_arg :: proc(t: ^Math_Work) -> string {
	start, size := raw_arg(t)
	if t.in_src do t.pin = max(t.pin, start + size)
	name := t.s[start:][:size]
	if len(name) > 32 do return ""
	for ch in name do if !is_alnum(ch) && ch != '#' do return ""
	return string(name)
}

// Print the sans-serif letters in box `n` as sans-serif italic ones. They keep the upright
// metrics: the font table has no slanted ones.
@(private = "file")
slant :: proc(t: ^Math_Work, n: i32) {
	nd := &t.nodes[n]
	#partial switch nd.kind {
	case .Glyph:
		if nd.cp - 0x1d5a0 < 52 do nd.cp += 0x68
	case .List:
		for i := nd.first; i != 0; i = t.nodes[i].next do slant(t, i)
	}
}

// The class of an ASCII character in math.
@(private = "file")
ascii_class :: proc(ch: u8) -> u8 {
	switch ch {
	case '*', '+', '-':
		return 2
	case ':', '<', '=', '>':
		return 3
	case '(', '[':
		return 4
	case '!', ')', '?', ']':
		return 5
	case ',', ';':
		return 6
	}
	return 0
}

// Parse atoms until the end or a terminator that `flags` names, and lay them out as a list.
// Terminators are left unread.
@(private = "file")
parse_list :: proc(t: ^Math_Work, flags: List_Flags) -> i32 {
	base, start := t.a, t.p
	style, variant := t.style, t.variant
	nodes, top, pin, splits := t.n, t.top, t.pin, t.n_splits
	t.depth += 1
	if t.depth > MAX_DEPTH do t.fail = true
	if .Lead_Ord in flags do push(t, node(t, .List))
	infix: ^Math_Command // `\over` or another infix fraction that splits the list
	save: int // where it starts
	// A list that a pass before found split by `\over` splits again at once, so nested numerators
	// are not searched once per enclosing split.
	if t.in_src && start < SRC_SIZE && t.split_at[start] {
		#reverse for split in t.splits[:t.n_splits] {
			if split[0] != start || split[1] >= t.e do continue
			save = split[1]
			t.p = save
			infix = read_cmd(t)
			break
		}
	}
	scan: for infix == nil && !t.fail {
		if .Single in flags && t.a > base do break
		if t.p >= t.e do break
		ch := peek(t)
		switch ch {
		case ' ', '\t' ..= '\r', '%':
			skip_blank(t)
			continue
		case '}':
			if .Brace in flags do break scan
			t.p += 1
			continue
		case '&':
			if .Cell in flags do break scan
			t.p += 1
			continue
		case '$':
			if .Dollar in flags do break scan
			t.p += 1
			continue
		case ']':
			if .Bracket in flags do break scan
		case '^', '_':
			script(t, ch == '^', base)
			continue
		case '\'':
			t.p += 1
			push(t, glyph(t, 0x2032))
			continue
		case '{':
			t.p += 1
			old := t.style
			n := parse_list(t, {.Brace})
			set_style(t, old)
			eat(t, '}')
			push(t, n)
			continue
		case '~':
			t.p += 1
			push(t, kern(t, sc(t, 333)), 8)
			continue
		case '\\':
			at := t.p
			cmd := read_cmd(t)
			if cmd == nil {
				if t.cmd_len == 0 do continue
				// `\ ` is a space; an unknown command shows its name in red.
				if t.cmd_len == 1 && is_white_byte(t.s[t.cmd_p]) {
					push(t, kern(t, sc(t, 333)), 8)
					continue
				}
				n := wrap(t, source_text(t, t.cmd_p - 1, t.cmd_len + 1, {}))
				t.nodes[n].unknown = true
				push(t, n)
				continue
			}
			if cmd.kind == .Frac && cmd.value & 0x40 != 0 {
				// Macro copies of the first pass are free again, unless a pair points into them.
				if t.n_splits == splits {
					t.top = top
					t.pin = pin
				}
				if t.n_splits < MAX_SPLITS && t.in_src {
					t.splits[t.n_splits] = {start, at}
					t.n_splits += 1
					t.any_split = true
					t.split_at[start] = true
				} else if t.reparse != 0 {
					// Without a pair, each enclosing numerator parsed again would search this list
					// again, doubling the work per level: fail instead.
					t.fail = true
				}
				infix = cmd
				save = at
				break scan
			}
			if (.Cell in flags && (cmd.kind == .Cr || cmd.kind == .End)) ||
			   (.Right in flags && cmd.kind == .Left && cmd.value != 0) {
				t.p = at
				break scan
			}
			command(t, cmd, base, flags)
			continue
		}
		// A character. NUL reads as U+FFFD.
		if ch == 0 || ch >= 0x80 {
			cp := read_cp(t)
			// Unicode symbols take the class their command has.
			if cmd := lookup_cp(cp); cmd != nil {
				command(t, cmd, base, flags)
			} else {
				push(t, symbol(t, cp))
			}
			continue
		}
		t.p += 1
		if is_alnum(ch) {
			push(t, letter(t, u32(ch)))
			continue
		}
		// A hyphen is a minus sign, an asterisk a centered one.
		cp := ch == '-' ? 0x2212 : ch == '*' ? 0x2217 : u32(ch)
		push(t, symbol(t, cp), ascii_class(ch))
	}
	if infix != nil {
		// The atoms before the split were laid out in the wrong style, so they are parsed again as
		// the numerator. No atom keeps the nodes of the first pass, so they are free again.
		t.n = nodes
		rule: i32 = -1
		if infix.value & 0x20 != 0 do rule = dimen(t, false)
		after, end := t.p, t.e
		t.a = base
		t.p, t.e = start, save
		t.variant = variant
		set_style(t, frac_style(style))
		t.reparse += 1
		num := parse_list(t, flags - {.Inline})
		t.reparse -= 1
		t.p, t.e = after, end
		set_style(t, frac_style(style) | 4)
		den := parse_list(t, flags - {.Inline})
		set_style(t, style)
		t.a = base
		push(t, frac(t, u32(infix.value & 0x1f), num, den, rule))
	}
	t.depth -= 1
	// \bf and the other font switches end with the group.
	t.variant = variant
	if .Inline in flags do return 0
	return finish(t, base)
}
