// Written for Hypercode. Code generator: syntax tree to the program that matcher.odin runs.
package hc_regex

import "base:runtime"
import "core:slice"

@(private)
MAX_INSTRUCTIONS :: 1 << 22

@(private)
Op :: enum u8 {
	Match,
	Unit,          // n: the unit
	Unit2,         // n, x: either unit
	Any,           // one unit that is no line terminator
	All,           // one unit
	Class,         // x: class
	Units,         // units[x:][:y], forwards
	Units_Back,    // the same, ending at the position
	Elem,          // x: elem; code points and backward matching
	Run,           // x: elem, repeated greedily elem.min to elem.max times
	Run_Lazy,
	Split_Next,    // go on with the next instruction, on failure with x
	Split_Unit,    // the same, but go straight to x unless the unit at the position is n
	Split_To,      // go on with x, on failure with the next instruction
	Jump,          // x
	Save,          // x: register, set to the position
	Reset,         // forget captures [x, y)
	Check_Advance, // fail when the position is still that in register x
	Loop_Init,     // x: loop
	Loop_Head,     // x: loop; decides between the next instruction and loop.exit
	Loop_Next,     // x: loop; counts the iteration and jumps to loop.head
	Backref,       // x: capture; n: Backref_Flags
	Look,          // x: first of two registers
	Look_Not,      // the same; y: where to continue when the body fails
	Look_End,      // x: registers of Look
	Look_Not_End,  // x: registers of Look_Not
	Text_Start,
	Text_End,
	Line_Start,
	Line_End,
	Word_Boundary, // n: 1 to include the extra word characters of i with u
	Not_Word_Boundary,
}

@(private)
Backref_Flag :: enum u16 {Back, Ignore_Case, Unicode}
@(private)
Backref_Flags :: bit_set[Backref_Flag;u16]

@(private)
Inst :: struct {
	op:   Op,
	n:    u16,
	x, y: i32,
}

// Units below 256 are looked up in a bitmap, the rest in sorted ranges.
@(private)
Class :: struct {
	latin:        [4]u64,
	start, count: i32, // Code.ranges
}

@(private)
Elem_Kind :: enum u8 {Unit, Unit2, Any, All, Class}

// Something that matches exactly one unit, or one code point when wide.
@(private)
Elem :: struct {
	kind:       Elem_Kind,
	wide:       bool,
	back:       bool,
	no_retry:   bool, // Run: the next unit is not in the element, so giving characters back cannot help
	a, b:       u16,
	class:      i32,
	min, max:   i32,
	next_unit:  i32, // Run: the unit that must follow, or -1
}

@(private)
Loop :: struct {
	head, exit:         i32,
	min, max:           i32,
	counter, pos_reg:   i32, // pos_reg: -1 when the body cannot match the empty string
	lazy:               bool,
}

@(private)
Prefilter_Kind :: enum u8 {
	None,
	Text_Start, // only offset 0 can match
	Line_Start, // only line starts can match
	Literal,    // every match starts with these units
	Units,      // every match starts with one of 1 to 4 units
	Map,        // every match starts with a unit in the maps
}

@(private)
Prefilter :: struct {
	kind:    Prefilter_Kind,
	count:   int,
	units:   [4]u16, // unused places repeat the first unit
	literal: []u16,
	latin:   [4]u64, // units below 256
	high:    [4]u64, // high bytes of the other units
}

@(private)
Code :: struct {
	insts:          []Inst,
	units:          []u16,
	classes:        []Class,
	ranges:         []Range,
	elems:          []Elem,
	loops:          []Loop,
	register_count: int, // captures first, two each
	min_length:     int, // units in the shortest match
	unicode:        bool,
	prefilter:      Prefilter,
}

@(private = "file")
Generator :: struct {
	p:         ^Parser,
	unicode:   bool,
	insts:     [dynamic]Inst,
	units:     [dynamic]u16,
	classes:   [dynamic]Class,
	ranges:    [dynamic]Range,
	elems:     [dynamic]Elem,
	loops:     [dynamic]Loop,
	registers: int,
	too_large: bool,
}

// Runs with the arena as context.allocator; the program itself is copied to allocator.
@(private)
generate :: proc(
	p: ^Parser,
	root: Node_Index,
	pattern: []u16,
	flags: Flags,
	allocator: runtime.Allocator,
) -> (
	program: ^Program,
	err: Error,
) {
	g := Generator {
		p         = p,
		unicode   = p.unicode,
		registers = (p.group_count + 1) * 2,
	}
	emit_node(&g, root, false)
	emit(&g, {op = .Match})
	if g.too_large {
		return nil, {.Pattern_Too_Large, 0, len(pattern)}
	}
	link_runs(&g)

	alloc_err: runtime.Allocator_Error
	program, alloc_err = new(Program, allocator)
	if alloc_err != nil {
		return nil, {.Out_Of_Memory, 0, 0}
	}
	copy_out :: proc(s: []$T, allocator: runtime.Allocator, err: ^runtime.Allocator_Error) -> []T {
		if len(s) == 0 || err^ != nil {
			return nil
		}
		out, e := slice.clone(s, allocator)
		err^ = e
		return out
	}
	program.allocator = allocator
	program.flags = flags
	program.group_count = p.group_count + 1
	program.source = transmute(string16)copy_out(pattern, allocator, &alloc_err)
	program.insts = copy_out(g.insts[:], allocator, &alloc_err)
	program.units = copy_out(g.units[:], allocator, &alloc_err)
	program.classes = copy_out(g.classes[:], allocator, &alloc_err)
	program.ranges = copy_out(g.ranges[:], allocator, &alloc_err)
	program.elems = copy_out(g.elems[:], allocator, &alloc_err)
	program.loops = copy_out(g.loops[:], allocator, &alloc_err)
	program.register_count = g.registers
	program.min_length = min_length(&g, root)
	program.unicode = g.unicode
	program.prefilter = build_prefilter(&g, root)
	program.prefilter.literal = copy_out(program.prefilter.literal, allocator, &alloc_err)
	program.names = copy_out(p.names[:], allocator, &alloc_err)
	for &n in program.names {
		n.name = transmute(string16)copy_out(transmute([]u16)n.name, allocator, &alloc_err)
	}
	if alloc_err != nil {
		program_destroy(program)
		return nil, {.Out_Of_Memory, 0, 0}
	}
	return program, {}
}

@(private = "file")
emit :: proc(g: ^Generator, inst: Inst) -> int {
	if len(g.insts) >= MAX_INSTRUCTIONS {
		g.too_large = true
		return 0
	}
	append(&g.insts, inst)
	return len(g.insts) - 1
}

@(private = "file")
here :: #force_inline proc(g: ^Generator) -> i32 {return i32(len(g.insts))}

@(private = "file")
new_registers :: proc(g: ^Generator, count: int) -> i32 {
	g.registers += count
	return i32(g.registers - count)
}

@(private = "file")
emit_node :: proc(g: ^Generator, index: Node_Index, back: bool) {
	if g.too_large {
		return
	}
	n := g.p.nodes[index]
	switch n.kind {
	case .Empty:
	case .Char, .Any, .Class:
		emit_single(g, n, back)
	case .Seq:
		emit_sequence(g, n, back)
	case .Alt:
		ends: [dynamic]int
		for child := n.child; child != 0; {
			next := g.p.nodes[child].next
			if next == 0 {
				emit_node(g, child, back)
				break
			}
			split := emit(g, {op = .Split_Next})
			emit_node(g, child, back)
			append(&ends, emit(g, {op = .Jump}))
			finish_split(g, split)
			child = next
		}
		for at in ends {
			g.insts[at].x = here(g)
		}
	case .Group:
		first, second := i32(n.x * 2), i32(n.x * 2 + 1)
		if back {
			first, second = second, first
		}
		emit(g, {op = .Save, x = first})
		emit_node(g, n.child, back)
		emit(g, {op = .Save, x = second})
	case .Backref:
		emit_backref(g, n, int(n.x), back)
	case .Named_Backref:
		// Groups that share a name are in different alternatives, so at most one took part; the others match empty.
		for name in g.p.names {
			if name.name == g.p.named_refs[n.x].name {
				emit_backref(g, n, name.index, back)
			}
		}
	case .Look:
		reg := new_registers(g, 2)
		look := emit(g, {op = .Look_Not if n.negate else .Look, x = reg})
		emit_node(g, n.child, n.behind)
		emit(g, {op = .Look_Not_End if n.negate else .Look_End, x = reg})
		g.insts[look].y = here(g)
	case .Repeat:
		emit_repeat(g, n, back)
	case .Line_Start:
		emit(g, {op = .Line_Start if .Multiline in n.mode else .Text_Start})
	case .Line_End:
		emit(g, {op = .Line_End if .Multiline in n.mode else .Text_End})
	case .Word_Boundary:
		extra := u16(1) if g.unicode && .Ignore_Case in n.mode else 0
		emit(g, {op = .Not_Word_Boundary if n.negate else .Word_Boundary, n = extra})
	}
}

// The preferred branch of the Split_Next at split ends here. When it starts with a known unit, test that first.
@(private = "file")
finish_split :: proc(g: ^Generator, split: int) {
	if g.too_large {
		return
	}
	g.insts[split].x = here(g)
	if split + 1 >= len(g.insts) {
		return
	}
	#partial switch first := g.insts[split + 1]; first.op {
	case .Unit:
		g.insts[split].op = .Split_Unit
		g.insts[split].n = first.n
	case .Units:
		g.insts[split].op = .Split_Unit
		g.insts[split].n = g.units[first.x]
	}
}

@(private = "file")
emit_backref :: proc(g: ^Generator, n: Node, index: int, back: bool) {
	flags: Backref_Flags
	if back {flags += {.Back}}
	if .Ignore_Case in n.mode {flags += {.Ignore_Case}}
	if g.unicode {flags += {.Unicode}}
	emit(g, {op = .Backref, x = i32(index), n = transmute(u16)flags})
}

// The character when the node matches only that one, and when comparing units is enough to find it.
@(private = "file")
exact_char :: proc(g: ^Generator, n: Node) -> (cp: u32, ok: bool) {
	if n.kind != .Char || (g.unicode && n.x >= 0xD800 && n.x <= 0xDFFF) {
		return 0, false
	}
	if .Ignore_Case in n.mode && orbit_next(n.x, g.unicode) != n.x {
		return 0, false
	}
	return n.x, true
}

@(private = "file")
emit_sequence :: proc(g: ^Generator, seq: Node, back: bool) {
	children: [dynamic]Node_Index
	for child := seq.child; child != 0; child = g.p.nodes[child].next {
		append(&children, child)
	}
	if back {
		slice.reverse(children[:])
	}
	for i := 0; i < len(children); {
		end := i
		for end < len(children) {
			exact_char(g, g.p.nodes[children[end]]) or_break
			end += 1
		}
		if end - i < 2 {
			emit_node(g, children[i], back)
			i += 1
			continue
		}
		literal := children[i:end]
		if back {
			slice.reverse(literal) // text order again
		}
		start := len(g.units)
		for child in literal {
			append_code_point(&g.units, g.p.nodes[child].x)
		}
		emit_units(g, start, back)
		i = end
	}
}

@(private = "file")
emit_units :: proc(g: ^Generator, start: int, back: bool) {
	emit(g, {op = .Units_Back if back else .Units, x = i32(start), y = i32(len(g.units) - start)})
}

@(private = "file")
emit_single :: proc(g: ^Generator, n: Node, back: bool) {
	if cp, ok := exact_char(g, n); ok && cp > 0xFFFF {
		start := len(g.units)
		append_code_point(&g.units, cp)
		emit_units(g, start, back)
		return
	}
	e := element(g, n, back)
	if e.wide || e.back {
		append(&g.elems, e)
		emit(g, {op = .Elem, x = i32(len(g.elems) - 1)})
		return
	}
	switch e.kind {
	case .Unit:
		emit(g, {op = .Unit, n = e.a})
	case .Unit2:
		emit(g, {op = .Unit2, n = e.a, x = i32(e.b)})
	case .Any:
		emit(g, {op = .Any})
	case .All:
		emit(g, {op = .All})
	case .Class:
		emit(g, {op = .Class, x = e.class})
	}
}

@(private = "file")
element :: proc(g: ^Generator, n: Node, back: bool) -> (e: Elem) {
	e.back = back
	e.next_unit = -1
	#partial switch n.kind {
	case .Any:
		e.kind = .All if .Dot_All in n.mode else .Any
		e.wide = g.unicode
	case .Char:
		set := char_set(g, n)
		narrow := true
		for r in set {
			narrow &&= r[1] <= 0xFFFF && !(g.unicode && r[0] <= 0xDFFF && r[1] >= 0xD800)
		}
		if narrow && len(set) == 1 && set[0][0] == set[0][1] {
			e.kind = .Unit
			e.a = u16(set[0][0])
		} else if narrow && len(set) == 2 && set[0][0] == set[0][1] && set[1][0] == set[1][1] {
			e.kind = .Unit2
			e.a, e.b = u16(set[0][0]), u16(set[1][0])
		} else {
			e.kind = .Class
			e.class, e.wide = add_class(g, set)
		}
	case .Class:
		e.kind = .Class
		e.class, e.wide = add_class(g, g.p.sets[n.x])
	}
	return
}

@(private = "file")
char_set :: proc(g: ^Generator, n: Node) -> (set: Code_Set) {
	set_add(&set, n.x, n.x)
	if .Ignore_Case in n.mode {
		set_close_over_case(&set, g.unicode)
	}
	return
}

// wide: the class has surrogates or astral characters, so that it needs whole code points.
@(private = "file")
add_class :: proc(g: ^Generator, set: Code_Set) -> (index: i32, wide: bool) {
	if g.unicode {
		for r in set {
			wide ||= r[1] >= 0xD800 && (r[0] <= 0xDFFF || r[1] > 0xFFFF)
		}
	}
	for c, i in g.classes {
		if int(c.count) == len(set) && slice.equal(g.ranges[c.start:][:c.count], set[:]) {
			return i32(i), wide
		}
	}
	c := Class {
		start = i32(len(g.ranges)),
		count = i32(len(set)),
	}
	append(&g.ranges, ..set[:])
	for r in set {
		for u := r[0]; u <= min(r[1], 255); u += 1 {
			c.latin[u >> 6] |= 1 << (u & 63)
		}
	}
	append(&g.classes, c)
	return i32(len(g.classes) - 1), wide
}

@(private = "file")
emit_repeat :: proc(g: ^Generator, n: Node, back: bool) {
	child := g.p.nodes[n.child]
	if n.max == 0 || child.kind == .Empty {
		return
	}
	if n.min == 1 && n.max == 1 {
		emit_node(g, n.child, back)
		return
	}
	#partial switch child.kind {
	case .Char, .Any, .Class:
		e := element(g, child, back)
		e.min, e.max = n.min, n.max
		append(&g.elems, e)
		emit(g, {op = .Run_Lazy if n.lazy else .Run, x = i32(len(g.elems) - 1)})
		return
	}

	nullable := min_length(g, n.child) == 0
	pos_reg := new_registers(g, 1) if nullable else -1
	reset := Inst{.Reset, 0, n.group_from, n.group_to}
	has_groups := n.group_from < n.group_to

	switch {
	case n.min == 0 && (n.max == 1 || n.max == INFINITE):
		// Each iteration that matches nothing fails, as RepeatMatcher demands once the minimum is reached.
		head := here(g)
		split := emit(g, {op = .Split_To if n.lazy else .Split_Next})
		if nullable {emit(g, {op = .Save, x = pos_reg})}
		if has_groups {emit(g, reset)}
		emit_node(g, n.child, back)
		if nullable {emit(g, {op = .Check_Advance, x = pos_reg})}
		if n.max != 1 {emit(g, {op = .Jump, x = head})}
		if n.lazy {
			g.insts[split].x = here(g)
		} else {
			finish_split(g, split)
		}
	case n.min == 1 && n.max == INFINITE && !nullable:
		head := here(g)
		if has_groups {emit(g, reset)}
		emit_node(g, n.child, back)
		if n.lazy {
			split := emit(g, {op = .Split_Next})
			emit(g, {op = .Jump, x = here(g) + 2})
			g.insts[split].x = here(g)
			emit(g, {op = .Jump, x = head})
		} else {
			emit(g, {op = .Split_To, x = head})
		}
	case:
		append(
			&g.loops,
			Loop{min = n.min, max = n.max, counter = new_registers(g, 1), pos_reg = pos_reg, lazy = n.lazy},
		)
		loop := len(g.loops) - 1
		emit(g, {op = .Loop_Init, x = i32(loop)})
		g.loops[loop].head = here(g)
		emit(g, {op = .Loop_Head, x = i32(loop)})
		if nullable {emit(g, {op = .Save, x = pos_reg})}
		if has_groups {emit(g, reset)}
		emit_node(g, n.child, back)
		emit(g, {op = .Loop_Next, x = i32(loop)})
		g.loops[loop].exit = here(g)
	}
}

// Units in the shortest match of a node, saturating. 0 also stands for "may match the empty string".
@(private = "file")
min_length :: proc(g: ^Generator, index: Node_Index) -> int {
	LIMIT :: 1 << 30
	n := g.p.nodes[index]
	switch n.kind {
	case .Char:
		return 2 if n.x > 0xFFFF else 1
	case .Any, .Class:
		return 1
	case .Seq:
		total := 0
		for child := n.child; child != 0; child = g.p.nodes[child].next {
			total = min(total + min_length(g, child), LIMIT)
		}
		return total
	case .Alt:
		shortest := LIMIT
		for child := n.child; child != 0; child = g.p.nodes[child].next {
			shortest = min(shortest, min_length(g, child))
		}
		return shortest
	case .Group:
		return min_length(g, n.child)
	case .Repeat:
		if n.min == 0 {
			return 0
		}
		return min(min_length(g, n.child) * int(n.min), LIMIT)
	case .Empty, .Backref, .Named_Backref, .Look, .Line_Start, .Line_End, .Word_Boundary:
	}
	return 0
}

// Tells each greedy run which unit has to follow it, so that backtracking can skip hopeless positions.
@(private = "file")
link_runs :: proc(g: ^Generator) {
	for inst, i in g.insts {
		if inst.op != .Run {
			continue
		}
		e := &g.elems[inst.x]
		if e.back {
			continue
		}
		next := i + 1
		for g.insts[next].op == .Save {
			next += 1
		}
		#partial switch follow := g.insts[next]; follow.op {
		case .Unit:
			e.next_unit = i32(follow.n)
		case .Units:
			e.next_unit = i32(g.units[follow.x])
		case:
			continue
		}
		u := u16(e.next_unit)
		if g.unicode && (is_high(u) || is_low(u)) {
			continue
		}
		switch e.kind {
		case .Unit:
			e.no_retry = u != e.a
		case .Unit2:
			e.no_retry = u != e.a && u != e.b
		case .Any:
			e.no_retry = is_line_terminator(u)
		case .All:
		case .Class:
			c := g.classes[e.class]
			e.no_retry = !ranges_contain(g.ranges[c.start:][:c.count], u32(u))
		}
	}
}

@(private = "file")
build_prefilter :: proc(g: ^Generator, root: Node_Index) -> (f: Prefilter) {
	if starts_with_anchor(g, root, false) {
		f.kind = .Text_Start
		return
	}
	if starts_with_anchor(g, root, true) {
		f.kind = .Line_Start
		return
	}
	literal: [dynamic]u16
	literal_prefix(g, root, &literal)
	if len(literal) >= 2 {
		f.kind = .Literal
		f.literal = literal[:]
		return
	}
	set: Code_Set
	if first_units(g, root, &set) {
		return // may match the empty string, or start with anything
	}
	set_normalize(&set)
	total := 0
	for r in set {
		total += int(r[1] - r[0]) + 1
	}
	if total > 0xF000 {
		return
	}
	if total >= 1 && total <= 4 {
		f.kind = .Units
		for r in set {
			for u := r[0]; u <= r[1]; u += 1 {
				f.units[f.count] = u16(u)
				f.count += 1
			}
		}
		for i in f.count ..< 4 {
			f.units[i] = f.units[0]
		}
		return
	}
	f.kind = .Map // also for the empty set, which no unit satisfies
	for r in set {
		for u := r[0]; u <= min(r[1], 255); u += 1 {
			f.latin[u >> 6] |= 1 << (u & 63)
		}
		if r[1] > 255 {
			for h := max(r[0], 256) >> 8; h <= r[1] >> 8; h += 1 {
				f.high[h >> 6] |= 1 << (h & 63)
			}
		}
	}
	return
}

@(private = "file")
starts_with_anchor :: proc(g: ^Generator, index: Node_Index, multiline: bool) -> bool {
	n := g.p.nodes[index]
	#partial switch n.kind {
	case .Line_Start:
		// \A-like anchors are line starts too, but not the other way round.
		return multiline || .Multiline not_in n.mode
	case .Seq, .Group:
		return starts_with_anchor(g, n.child, multiline)
	case .Repeat:
		return n.min > 0 && starts_with_anchor(g, n.child, multiline)
	case .Alt:
		for child := n.child; child != 0; child = g.p.nodes[child].next {
			if !starts_with_anchor(g, child, multiline) {
				return false
			}
		}
		return true
	}
	return false
}

// Collects units that every match starts with. Returns whether the node was used up and the next one can follow.
@(private = "file")
literal_prefix :: proc(g: ^Generator, index: Node_Index, out: ^[dynamic]u16) -> bool {
	n := g.p.nodes[index]
	switch n.kind {
	case .Empty, .Line_Start, .Line_End, .Word_Boundary, .Look:
		return true
	case .Char:
		cp := exact_char(g, n) or_return
		append_code_point(out, cp)
		return true
	case .Seq:
		for child := n.child; child != 0; child = g.p.nodes[child].next {
			literal_prefix(g, child, out) or_return
		}
		return true
	case .Group:
		return literal_prefix(g, n.child, out)
	case .Repeat:
		if n.min == 0 {
			return n.max == 0
		}
		return literal_prefix(g, n.child, out) && n.max == 1
	case .Any, .Class, .Alt, .Backref, .Named_Backref:
	}
	return false
}

// Adds the units a match of the node can start with. Returns whether it can also match without consuming a unit.
@(private = "file")
first_units :: proc(g: ^Generator, index: Node_Index, out: ^Code_Set) -> (nullable: bool) {
	n := g.p.nodes[index]
	switch n.kind {
	case .Empty, .Line_Start, .Line_End, .Word_Boundary, .Look:
		return true
	case .Char:
		add_first_units(g, char_set(g, n), out)
	case .Any:
		set_add(out, 0, 0xFFFF)
	case .Class:
		add_first_units(g, g.p.sets[n.x], out)
	case .Seq:
		for child := n.child; child != 0; child = g.p.nodes[child].next {
			if !first_units(g, child, out) {
				return false
			}
		}
		return true
	case .Alt:
		for child := n.child; child != 0; child = g.p.nodes[child].next {
			nullable |= first_units(g, child, out)
		}
		return
	case .Group:
		return first_units(g, n.child, out)
	case .Repeat:
		if n.max == 0 {
			return true
		}
		return first_units(g, n.child, out) || n.min == 0
	case .Backref, .Named_Backref:
		set_add(out, 0, 0xFFFF)
		return true
	}
	return false
}

@(private = "file")
add_first_units :: proc(g: ^Generator, set: Code_Set, out: ^Code_Set) {
	for r in set {
		if r[0] <= 0xFFFF {
			set_add(out, r[0], min(r[1], 0xFFFF))
		}
		if r[1] > 0xFFFF && g.unicode {
			set_add(out, u32(high_surrogate(max(r[0], 0x10000))), u32(high_surrogate(r[1])))
		}
	}
}
