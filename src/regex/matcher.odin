// Written for Hypercode. Backtracking matcher with an explicit stack.
package hc_regex

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "core:sync"

// Text that is stored in pieces. read returns the chunk that contains offset (0 <= offset < length) and the offset of
// its first unit; the chunk only has to stay valid until the next call. Reads are mostly local, but look-behind,
// back-references and backtracking go backwards. Offsets are those of the text the reader presents: a reader that hides
// the \r of \r\n has to map match offsets back itself.
Chunk_Reader :: struct {
	data:   rawptr,
	length: int,
	read:   proc(data: rawptr, offset: int) -> (chunk: []u16, chunk_start: int),
}

Input :: struct {
	units:  []u16,        // the whole text, unless reader.read is set
	reader: Chunk_Reader,
}

input_from_units :: proc "contextless" (units: []u16) -> Input {return {units = units}}
input_from_string16 :: proc "contextless" (text: string16) -> Input {return {units = transmute([]u16)text}}
input_from_reader :: proc "contextless" (reader: Chunk_Reader) -> Input {return {reader = reader}}
input :: proc {
	input_from_units,
	input_from_string16,
	input_from_reader,
}

input_length :: proc "contextless" (text: Input) -> int {
	return text.reader.length if text.reader.read != nil else len(text.units)
}

Status :: enum u8 {
	No_Match,
	Match,
	Budget_Exceeded, // the step budget ran out: a catastrophic pattern
	Cancelled,
	Out_Of_Memory,   // the backtrack stack reached Matcher.max_frames, or the allocator failed
}

Capture :: struct {
	start, end: int, // both -1 when the group took no part in the match
}

// captures[0] is the whole match. Borrowed from the matcher until its next search.
Match :: struct {
	captures: []Capture,
}

// Steps for a search when Matcher.step_budget is 0: a base plus a share per unit of text.
DEFAULT_STEP_BUDGET :: 50_000_000
DEFAULT_STEPS_PER_UNIT :: 64
DEFAULT_MAX_FRAMES :: 4 << 20 // 32 bytes each

// The scratch memory of one thread. The zero value works; it then allocates from context.allocator.
Matcher :: struct {
	// Settings, may be changed between searches.
	step_budget: int,   // steps per search; 0: the default above, negative: unlimited
	cancel:      ^bool, // optional; read atomically during a search, which stops soon after it becomes true
	max_frames:  int,   // limit of the backtrack stack; 0: DEFAULT_MAX_FRAMES
	allocator:   runtime.Allocator,

	stack:       []Frame,
	top:         int,
	registers:   []int,
	text:        Input,
	length:      int,
	chunk:       []u16,
	chunk_start: int,
	steps_left:  int,
	unlimited:   bool,
	fuel:        int, // steps until the budget and the cancellation flag are looked at again
}

@(private)
FUEL :: 4096
@(private)
SCAN_BLOCK :: 1 << 16 // units scanned between two looks at the cancellation flag

@(private)
Frame_Kind :: enum i32 {
	Choice,   // continue at pc, pos
	Restore,  // registers[index] = pos
	Run,      // a greedy run of elems[index] that ends at pos and must not go below limit
	Run_Lazy, // a lazy run at pos that may take limit more
}

@(private)
Frame :: struct {
	kind:  Frame_Kind,
	pc:    i32,
	pos:   int,
	limit: int,
	index: i32,
}

matcher_init :: proc(m: ^Matcher, allocator := context.allocator) {
	m^ = {
		allocator = allocator,
	}
}

matcher_destroy :: proc(m: ^Matcher) {
	if m.allocator.procedure != nil {
		delete(m.stack, m.allocator)
		delete(m.registers, m.allocator)
	}
	m^ = {}
}

// Finds the first match at or after start; when sticky, only one that starts exactly there. The g and y flags of the
// program play no part here, regex_exec implements them. With u or v, a start inside a surrogate pair means the pair.
exec :: proc(m: ^Matcher, p: ^Program, text: Input, start := 0, sticky := false) -> (match: Match, status: Status) {
	begin(m, p, text) or_return
	if start < 0 || start > m.length {
		return {}, .No_Match
	}
	pos := start
	if p.unicode && inside_pair(m, pos) {
		pos -= 1
	}
	for {
		if !sticky {
			found: bool
			pos, found = next_candidate(m, p, pos) or_return
			if !found {
				return {}, .No_Match
			}
		}
		if m.length - pos < p.min_length {
			return {}, .No_Match
		}
		status = run(m, p, pos)
		if status == .Match {
			return {([^]Capture)(raw_data(m.registers))[:p.group_count]}, .Match
		}
		if status != .No_Match || sticky || pos >= m.length {
			return {}, status
		}
		pos += 1
		if p.unicode && inside_pair(m, pos) {
			pos += 1
		}
	}
}

// RegExp.prototype.test from offset 0.
test :: proc(m: ^Matcher, p: ^Program, text: Input) -> bool {
	_, status := exec(m, p, text, 0, .Sticky in p.flags)
	return status == .Match
}

// The unit at an offset of the text of the current or last search.
matcher_unit_at :: proc(m: ^Matcher, offset: int) -> u16 {return unit_at(m, offset)}

// Prepares a search. .No_Match, the zero value that or_return passes over, means ready.
@(private = "file")
begin :: proc(m: ^Matcher, p: ^Program, text: Input) -> Status {
	if m.allocator.procedure == nil {
		m.allocator = context.allocator
	}
	if len(m.registers) < p.register_count {
		delete(m.registers, m.allocator)
		err: runtime.Allocator_Error
		m.registers, err = make([]int, max(p.register_count, 32), m.allocator)
		if err != nil {
			m.registers = nil
			return .Out_Of_Memory
		}
	}
	for &r in m.registers[:p.register_count] {
		r = -1
	}
	m.text = text
	m.length = input_length(text)
	m.chunk = nil if text.reader.read != nil else text.units
	m.chunk_start = 0
	m.top = 0
	m.unlimited = m.step_budget < 0
	m.steps_left = m.step_budget
	if m.step_budget == 0 {
		m.steps_left = DEFAULT_STEP_BUDGET + m.length * DEFAULT_STEPS_PER_UNIT
	}
	m.fuel = 0
	if refuel(m) != .Match {
		return .Cancelled
	}
	return .No_Match
}

// .Match: go on.
@(private = "file")
refuel :: proc(m: ^Matcher) -> Status {
	if m.cancel != nil && sync.atomic_load_explicit(m.cancel, .Relaxed) {
		return .Cancelled
	}
	if m.unlimited {
		m.fuel = FUEL
		return .Match
	}
	m.steps_left += min(m.fuel, 0) // what the last instruction used beyond its share
	if m.steps_left <= 0 {
		return .Budget_Exceeded
	}
	m.fuel = min(FUEL, m.steps_left)
	m.steps_left -= m.fuel
	return .Match
}

@(private)
unit_at :: #force_inline proc(m: ^Matcher, pos: int) -> u16 {
	i := pos - m.chunk_start
	if uint(i) < uint(len(m.chunk)) {
		#no_bounds_check return m.chunk[i]
	}
	return load_chunk(m, pos)
}

@(private = "file")
load_chunk :: #force_no_inline proc(m: ^Matcher, pos: int) -> u16 {
	assert(m.text.reader.read != nil && pos >= 0 && pos < m.length, "regex: read outside of the text")
	m.chunk, m.chunk_start = m.text.reader.read(m.text.reader.data, pos)
	i := pos - m.chunk_start
	assert(i >= 0 && i < len(m.chunk), "regex: the reader returned a chunk without the requested offset")
	return m.chunk[i]
}

@(private)
inside_pair :: proc(m: ^Matcher, pos: int) -> bool {
	return pos > 0 && pos < m.length && is_low(unit_at(m, pos)) && is_high(unit_at(m, pos - 1))
}

@(private = "file")
class_contains :: #force_inline proc "contextless" (p: ^Program, class: i32, cp: u32) -> bool {
	#no_bounds_check c := &p.classes[class]
	if cp < 256 {
		#no_bounds_check return c.latin[cp >> 6] >> (cp & 63) & 1 != 0
	}
	return ranges_contain(p.ranges[c.start:][:c.count], cp)
}

@(private = "file")
push :: #force_inline proc(m: ^Matcher, f: Frame) -> bool {
	if m.top >= len(m.stack) {
		grow_stack(m) or_return
	}
	#no_bounds_check m.stack[m.top] = f
	m.top += 1
	return true
}

@(private = "file")
grow_stack :: #force_no_inline proc(m: ^Matcher) -> bool {
	limit := m.max_frames if m.max_frames > 0 else DEFAULT_MAX_FRAMES
	if len(m.stack) >= limit {
		return false
	}
	grown, err := make([]Frame, clamp(len(m.stack) * 2, min(256, limit), limit), m.allocator)
	if err != nil {
		return false
	}
	copy(grown, m.stack[:m.top])
	delete(m.stack, m.allocator)
	m.stack = grown
	return true
}

@(private = "file")
set_register :: #force_inline proc(m: ^Matcher, index: i32, value: int) -> bool {
	#no_bounds_check {
		push(m, {kind = .Restore, index = index, pos = m.registers[index]}) or_return
		m.registers[index] = value
	}
	return true
}

// One element at pos, in its own direction.
@(private = "file")
match_elem :: #force_inline proc(m: ^Matcher, p: ^Program, e: ^Elem, pos: int) -> (after: int, ok: bool) {
	cp: u32
	if e.back {
		if pos <= 0 {
			return pos, false
		}
		after = pos - 1
		u := unit_at(m, after)
		cp = u32(u)
		if e.wide && is_low(u) && after > 0 {
			if hi := unit_at(m, after - 1); is_high(hi) {
				cp = join_surrogates(hi, u)
				after -= 1
			}
		}
	} else {
		if pos >= m.length {
			return pos, false
		}
		after = pos + 1
		u := unit_at(m, pos)
		cp = u32(u)
		if e.wide && is_high(u) && after < m.length {
			if lo := unit_at(m, after); is_low(lo) {
				cp = join_surrogates(u, lo)
				after += 1
			}
		}
	}
	switch e.kind {
	case .Unit:
		ok = cp == u32(e.a)
	case .Unit2:
		ok = cp == u32(e.a) || cp == u32(e.b)
	case .Any:
		ok = cp > 0xFFFF || !is_line_terminator(u16(cp))
	case .All:
		ok = true
	case .Class:
		ok = class_contains(p, e.class, cp)
	}
	return
}

// Takes up to count more elements forwards. Code points need no counting when the run is unlimited.
@(private = "file")
extend_run :: proc(m: ^Matcher, p: ^Program, e: ^Elem, from: int, count: int) -> int {
	pos := from
	if !e.back && (!e.wide || count == int(INFINITE)) {
		limit := m.length if count == int(INFINITE) else min(m.length, pos + count)
		if e.kind == .All {
			return limit
		}
		if e.kind == .Any {
			for pos < limit {
				unit_at(m, pos)
				base := m.chunk_start
				end := min(limit - base, len(m.chunk))
				i := scan_units(m.chunk[:end], pos - base, {'\n', '\r', 0x2028, 0x2029})
				pos = base + i
				if i < end {
					break
				}
			}
			return pos
		}
		if !e.wide {
			for pos < limit {
				u := unit_at(m, pos)
				#partial switch e.kind {
				case .Unit:
					if u != e.a {return pos}
				case .Unit2:
					if u != e.a && u != e.b {return pos}
				case:
					if !class_contains(p, e.class, u32(u)) {return pos}
				}
				pos += 1
			}
			return pos
		}
	}
	for _ in 0 ..< count {
		pos = match_elem(m, p, e, pos) or_break
	}
	return pos
}

// Gives the last element of a run back.
@(private = "file")
shrink_run :: #force_inline proc(m: ^Matcher, e: ^Elem, pos, limit: int) -> int {
	if e.back {
		if e.wide && pos + 2 <= limit && is_high(unit_at(m, pos)) && is_low(unit_at(m, pos + 1)) {
			return pos + 2
		}
		return pos + 1
	}
	if e.wide && pos - 2 >= limit && is_low(unit_at(m, pos - 1)) && is_high(unit_at(m, pos - 2)) {
		return pos - 2
	}
	return pos - 1
}

@(private = "file")
match_units :: #force_inline proc(m: ^Matcher, units: []u16, pos: int) -> bool {
	if pos < 0 || pos + len(units) > m.length {
		return false
	}
	#no_bounds_check for u, i in units {
		if unit_at(m, pos + i) != u {
			return false
		}
	}
	return true
}

@(private = "file")
match_backref :: proc(m: ^Matcher, group: i32, flags: Backref_Flags, pos: int) -> (after: int, ok: bool) {
	start, end := m.registers[group * 2], m.registers[group * 2 + 1]
	if start < 0 || end < 0 {
		return pos, true
	}
	n := end - start
	at := pos - n if .Back in flags else pos
	if at < 0 || at + n > m.length {
		return pos, false
	}
	after = at if .Back in flags else at + n
	unicode := .Unicode in flags
	m.fuel -= n >> 2
	for i := 0; i < n; i += 1 {
		a, b := unit_at(m, start + i), unit_at(m, at + i)
		if a == b {
			continue
		}
		if .Ignore_Case not_in flags {
			return pos, false
		}
		x, y := u32(a), u32(b)
		if unicode && is_low(a) && is_low(b) && i > 0 {
			// The high halves are equal or already compared: case pairs share their high surrogate.
			hi_a, hi_b := unit_at(m, start + i - 1), unit_at(m, at + i - 1)
			if !is_high(hi_a) || !is_high(hi_b) {
				return pos, false
			}
			x, y = join_surrogates(hi_a, a), join_surrogates(hi_b, b)
		}
		if !equal_ignoring_case(x, y, unicode) {
			return pos, false
		}
	}
	if unicode && n > 0 && inside_pair(m, after) {
		return pos, false
	}
	return after, true
}

// Tries to match at start. On .No_Match all registers are back at -1 where captures are concerned.
@(private = "file")
run :: proc(m: ^Matcher, p: ^Program, start: int) -> Status {
	pc := i32(0)
	pos := start
	insts := raw_data(p.insts)
	m.top = 0

	execute: for {
		m.fuel -= 1
		if m.fuel <= 0 {
			if s := refuel(m); s != .Match {
				return s
			}
		}
		in_ := &insts[pc]
		switch in_.op {
		case .Match:
			m.registers[0], m.registers[1] = start, pos
			return .Match
		case .Unit:
			if pos < m.length && unit_at(m, pos) == in_.n {
				pos += 1
				pc += 1
				continue execute
			}
		case .Unit2:
			if pos < m.length {
				u := unit_at(m, pos)
				if u == in_.n || i32(u) == in_.x {
					pos += 1
					pc += 1
					continue execute
				}
			}
		case .Any:
			if pos < m.length && !is_line_terminator(unit_at(m, pos)) {
				pos += 1
				pc += 1
				continue execute
			}
		case .All:
			if pos < m.length {
				pos += 1
				pc += 1
				continue execute
			}
		case .Class:
			if pos < m.length && class_contains(p, in_.x, u32(unit_at(m, pos))) {
				pos += 1
				pc += 1
				continue execute
			}
		case .Units:
			if match_units(m, p.units[in_.x:][:in_.y], pos) {
				pos += int(in_.y)
				pc += 1
				continue execute
			}
		case .Units_Back:
			if match_units(m, p.units[in_.x:][:in_.y], pos - int(in_.y)) {
				pos -= int(in_.y)
				pc += 1
				continue execute
			}
		case .Elem:
			if after, ok := match_elem(m, p, &p.elems[in_.x], pos); ok {
				pos = after
				pc += 1
				continue execute
			}
		case .Run, .Run_Lazy:
			e := &p.elems[in_.x]
			ok := true
			from := pos
			if !e.wide && !e.back && m.length - pos < int(e.min) {
				ok = false
			} else {
				for _ in 0 ..< e.min {
					pos, ok = match_elem(m, p, e, pos)
					if !ok {
						break
					}
				}
			}
			m.fuel -= abs(pos - from) >> 3
			if !ok {
				break
			}
			more := int(e.max) if e.max == INFINITE else int(e.max - e.min)
			if in_.op == .Run_Lazy {
				if more > 0 {
					push(m, {kind = .Run_Lazy, index = in_.x, pc = pc + 1, pos = pos, limit = more}) or_break execute
				}
			} else if more > 0 {
				limit := pos
				pos = extend_run(m, p, e, pos, more)
				m.fuel -= abs(pos - limit) >> 3
				if pos != limit && !e.no_retry {
					push(m, {kind = .Run, index = in_.x, pc = pc + 1, pos = pos, limit = limit}) or_break execute
				}
			}
			pc += 1
			continue execute
		case .Split_Next:
			push(m, {kind = .Choice, pc = in_.x, pos = pos}) or_break execute
			pc += 1
			continue execute
		case .Split_Unit:
			if pos < m.length && unit_at(m, pos) == in_.n {
				push(m, {kind = .Choice, pc = in_.x, pos = pos}) or_break execute
				pc += 1
			} else {
				pc = in_.x
			}
			continue execute
		case .Split_To:
			push(m, {kind = .Choice, pc = pc + 1, pos = pos}) or_break execute
			pc = in_.x
			continue execute
		case .Jump:
			pc = in_.x
			continue execute
		case .Save:
			set_register(m, in_.x, pos) or_break execute
			pc += 1
			continue execute
		case .Reset:
			for r in in_.x * 2 ..< in_.y * 2 {
				if m.registers[r] != -1 {
					set_register(m, r, -1) or_break execute
				}
			}
			pc += 1
			continue execute
		case .Check_Advance:
			if m.registers[in_.x] != pos {
				pc += 1
				continue execute
			}
		case .Loop_Init:
			set_register(m, p.loops[in_.x].counter, 0) or_break execute
			pc += 1
			continue execute
		case .Loop_Head:
			l := &p.loops[in_.x]
			count := m.registers[l.counter]
			switch {
			case count < int(l.min):
				pc += 1
			case l.max != INFINITE && count >= int(l.max):
				pc = l.exit
			case l.lazy:
				push(m, {kind = .Choice, pc = pc + 1, pos = pos}) or_break execute
				pc = l.exit
			case:
				push(m, {kind = .Choice, pc = l.exit, pos = pos}) or_break execute
				pc += 1
			}
			continue execute
		case .Loop_Next:
			l := &p.loops[in_.x]
			count := m.registers[l.counter]
			if l.pos_reg < 0 || count < int(l.min) || m.registers[l.pos_reg] != pos {
				set_register(m, l.counter, count + 1) or_break execute
				pc = l.head
				continue execute
			}
		case .Backref:
			if after, ok := match_backref(m, in_.x, transmute(Backref_Flags)in_.n, pos); ok {
				pos = after
				pc += 1
				continue execute
			}
		case .Look:
			// The registers keep the stack height and the position to come back to.
			height := m.top + 2
			set_register(m, in_.x, height) or_break execute
			set_register(m, in_.x + 1, pos) or_break execute
			pc += 1
			continue execute
		case .Look_End:
			// Succeeded: forget the choices of the body, but keep what is needed to undo its captures.
			height := m.registers[in_.x]
			pos = m.registers[in_.x + 1]
			kept := height
			for i in height ..< m.top {
				if m.stack[i].kind == .Restore {
					m.stack[kept] = m.stack[i]
					kept += 1
				}
			}
			m.top = kept
			pc += 1
			continue execute
		case .Look_Not:
			height := m.top + 1
			set_register(m, in_.x, height) or_break execute
			push(m, {kind = .Choice, pc = in_.y, pos = pos}) or_break execute
			pc += 1
			continue execute
		case .Look_Not_End:
			// The body matched, so the assertion fails: undo everything since Look_Not, its choice included.
			height := m.registers[in_.x]
			for m.top > height {
				m.top -= 1
				if f := &m.stack[m.top]; f.kind == .Restore {
					m.registers[f.index] = f.pos
				}
			}
		case .Text_Start:
			if pos == 0 {
				pc += 1
				continue execute
			}
		case .Text_End:
			if pos == m.length {
				pc += 1
				continue execute
			}
		case .Line_Start:
			if pos == 0 || is_line_terminator(unit_at(m, pos - 1)) {
				pc += 1
				continue execute
			}
		case .Line_End:
			if pos == m.length || is_line_terminator(unit_at(m, pos)) {
				pc += 1
				continue execute
			}
		case .Word_Boundary, .Not_Word_Boundary:
			fold := in_.n != 0
			before := pos > 0 && is_word_unit(unit_at(m, pos - 1), fold)
			after := pos < m.length && is_word_unit(unit_at(m, pos), fold)
			if (before != after) == (in_.op == .Word_Boundary) {
				pc += 1
				continue execute
			}
		}

		// The instruction failed: go back to the last choice.
		for {
			if m.top == 0 {
				return .No_Match
			}
			f := &m.stack[m.top - 1]
			switch f.kind {
			case .Restore:
				m.registers[f.index] = f.pos
				m.top -= 1
			case .Choice:
				pc, pos = f.pc, f.pos
				m.top -= 1
				continue execute
			case .Run:
				e := &p.elems[f.index]
				at := f.pos
				usable := false
				for at != f.limit {
					at = shrink_run(m, e, at, f.limit)
					if e.next_unit < 0 || (at < m.length && i32(unit_at(m, at)) == e.next_unit) {
						usable = true
						break
					}
				}
				m.fuel -= abs(f.pos - at) >> 3
				f.pos = at
				pc, pos = f.pc, at
				if at == f.limit {
					m.top -= 1
				}
				if usable {
					continue execute
				}
			case .Run_Lazy:
				after, ok := match_elem(m, p, &p.elems[f.index], f.pos)
				if !ok {
					m.top -= 1
					continue
				}
				pc, pos = f.pc, after
				f.pos = after
				if f.limit != int(INFINITE) {
					f.limit -= 1
					if f.limit == 0 {
						m.top -= 1
					}
				}
				continue execute
			}
		}
	}
	return .Out_Of_Memory // only push fails this way
}

// The next offset at or after from where the prefilter lets a match start.
@(private = "file")
next_candidate :: proc(m: ^Matcher, p: ^Program, from: int) -> (pos: int, found: bool, status: Status) {
	pos = from
	f := &p.prefilter
	switch f.kind {
	case .None:
		return pos, true, .No_Match
	case .Text_Start:
		return pos, pos == 0, .No_Match
	case .Line_Start:
		if pos == 0 || is_line_terminator(unit_at(m, pos - 1)) {
			return pos, true, .No_Match
		}
	case .Literal, .Units, .Map:
	}
	needles: [4]u16
	#partial switch f.kind {
	case .Line_Start:
		needles = {'\n', '\r', 0x2028, 0x2029}
	case .Literal:
		needles = f.literal[0]
	case .Units:
		needles = f.units
	}
	last := m.length - max(p.min_length, 1)
	for pos <= last {
		unit_at(m, pos)
		base := m.chunk_start
		end := min(len(m.chunk), last + 1 - base, pos - base + SCAN_BLOCK)
		i := pos - base
		#partial switch f.kind {
		case .Map:
			#no_bounds_check for ; i < end; i += 1 {
				u := uint(m.chunk[i])
				if u < 256 {
					if f.latin[u >> 6] >> (u & 63) & 1 != 0 {break}
				} else if f.high[u >> 14] >> (u >> 8 & 63) & 1 != 0 {
					break
				}
			}
		case .Literal:
			i = scan_literal(m.chunk, i, end, f.literal)
		case:
			i = scan_units(m.chunk[:end], i, needles)
		}
		pos = base + i
		if i >= end {
			if m.cancel != nil && sync.atomic_load_explicit(m.cancel, .Relaxed) {
				return pos, false, .Cancelled
			}
			continue
		}
		#partial switch f.kind {
		case .Line_Start:
			return pos + 1, true, .No_Match
		case .Literal:
			if !match_units(m, f.literal, pos) {
				pos += 1
				continue
			}
		}
		// A match can't start in the middle of a pair.
		if p.unicode && inside_pair(m, pos) {
			pos += 1
			continue
		}
		return pos, true, .No_Match
	}
	return pos, false, .No_Match
}

@(private = "file")
Lanes :: #simd[8]u16

// The first index at or after from whose unit is one of the needles, or len(units).
@(private = "file")
scan_units :: proc "contextless" (units: []u16, from: int, needles: [4]u16) -> int #no_bounds_check {
	i := from
	a, b, c, d := Lanes(needles[0]), Lanes(needles[1]), Lanes(needles[2]), Lanes(needles[3])
	single := needles[0] == needles[1] && needles[0] == needles[2] && needles[0] == needles[3]
	for ; i + 8 <= len(units); i += 8 {
		v := intrinsics.unaligned_load((^Lanes)(&units[i]))
		hits := simd.lanes_eq(v, a)
		if !single {
			hits |= simd.lanes_eq(v, b) | simd.lanes_eq(v, c) | simd.lanes_eq(v, d)
		}
		if simd.reduce_or(hits) != 0 {
			break
		}
	}
	for ; i < len(units); i += 1 {
		u := units[i]
		if u == needles[0] || u == needles[1] || u == needles[2] || u == needles[3] {
			return i
		}
	}
	return i
}

// The first index in [from, end) where the first unit of the literal is, and also its last unit as far as the chunk
// shows. The caller compares the rest.
@(private = "file")
scan_literal :: proc "contextless" (chunk: []u16, from, end: int, literal: []u16) -> int #no_bounds_check {
	i := from
	reach := len(literal) - 1
	head, tail := literal[0], literal[reach]
	a, b := Lanes(head), Lanes(tail)
	for ; i + 8 <= end && i + reach + 8 <= len(chunk); i += 8 {
		v := intrinsics.unaligned_load((^Lanes)(&chunk[i]))
		w := intrinsics.unaligned_load((^Lanes)(&chunk[i + reach]))
		if simd.reduce_or(simd.lanes_eq(v, a) & simd.lanes_eq(w, b)) != 0 {
			break
		}
	}
	for ; i < end; i += 1 {
		if chunk[i] == head && (i + reach >= len(chunk) || chunk[i + reach] == tail) {
			return i
		}
	}
	return i
}
