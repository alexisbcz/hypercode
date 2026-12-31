// Written for Hypercode. Pattern parser: ECMAScript 2025 syntax, with the Annex B leniencies when neither u nor v is set.
//
// Everything here is allocated from the arena that compile_units installs as context.allocator.
package hc_regex

import "core:slice"

@(private)
MAX_PATTERN_LENGTH :: 1 << 22
@(private)
MAX_CAPTURES :: 1 << 15
@(private)
MAX_NESTING :: 250 // the parser and the code generator recurse once per nesting level
@(private)
INFINITE :: max(i32)

@(private)
Node_Kind :: enum u8 {
	Empty,
	Char,            // x: code point, or unit without u/v
	Any,
	Class,           // x: index into Parser.sets
	Seq,             // child list
	Alt,             // child list
	Group,           // x: capture index; child
	Backref,         // x: capture index
	Named_Backref,   // x: index into Parser.named_refs
	Look,            // child; behind, negate
	Repeat,          // child; min, max, lazy; resets captures [group_from, group_to)
	Line_Start,
	Line_End,
	Word_Boundary,   // negate: \B
}

@(private)
Mode_Flag :: enum u8 {Ignore_Case, Multiline, Dot_All}
@(private)
Mode :: bit_set[Mode_Flag;u8] // the flags that (?ims-ims:) can change

@(private)
Node_Index :: distinct i32 // 0: none

@(private)
Node :: struct {
	kind:                 Node_Kind,
	mode:                 Mode,
	lazy, negate, behind: bool,
	x:                    u32,
	min, max:             i32,
	group_from, group_to: i32,
	child, next:          Node_Index,
}

@(private)
Named_Ref :: struct {
	name:   string16,
	offset: int,
	length: int,
}

@(private)
Parser :: struct {
	src:          []u16,
	pos:          int,
	unicode:      bool, // u or v
	sets_mode:    bool, // v
	has_names:    bool,
	total_groups: int, // captures in the whole pattern, without group 0
	mode:         Mode,
	depth:        int,
	group_count:  int, // captures opened so far, without group 0
	nodes:        [dynamic]Node,
	sets:         [dynamic]Code_Set,
	names:        [dynamic]Group_Name,
	active_names: [dynamic]int, // names that may take part in the same match as what comes next
	named_refs:   [dynamic]Named_Ref,
	err:          Error,
}

@(private)
parse_pattern :: proc(p: ^Parser, src: []u16, flags: Flags) -> (root: Node_Index, ok: bool) {
	p.src = src
	p.sets_mode = .Unicode_Sets in flags
	p.unicode = p.sets_mode || .Unicode in flags
	if .Ignore_Case in flags {p.mode += {.Ignore_Case}}
	if .Multiline in flags {p.mode += {.Multiline}}
	if .Dot_All in flags {p.mode += {.Dot_All}}
	append(&p.nodes, Node{}) // index 0 means none
	count_groups(p)
	if p.total_groups >= MAX_CAPTURES {
		return 0, fail(p, .Too_Many_Captures, 0, len(src))
	}
	root = parse_disjunction(p) or_return
	if p.pos < len(src) {
		return 0, fail(p, .Unmatched_Paren, p.pos, 1)
	}
	for ref in p.named_refs {
		found := false
		for n in p.names {
			found |= n.name == ref.name
		}
		if !found {
			return 0, fail(p, .Invalid_Named_Capture_Referenced, ref.offset, ref.length)
		}
	}
	return root, true
}

// \1 and \k mean different things depending on groups that may come later, so they are counted first.
@(private = "file")
count_groups :: proc(p: ^Parser) {
	s := p.src
	class_depth := 0
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '\\':
			i += 1
		case '[':
			if class_depth == 0 || p.sets_mode {
				class_depth += 1
			}
		case ']':
			class_depth = max(class_depth - 1, 0)
		case '(':
			if class_depth > 0 {
				continue
			}
			if i + 1 < len(s) && s[i + 1] == '?' {
				if i + 3 < len(s) && s[i + 2] == '<' && s[i + 3] != '=' && s[i + 3] != '!' {
					p.has_names = true
					p.total_groups += 1
				}
			} else {
				p.total_groups += 1
			}
		}
	}
}

@(private = "file")
fail :: proc(p: ^Parser, kind: Error_Kind, offset: int, length: int) -> bool {
	at := min(offset, len(p.src))
	p.err = {kind, at, clamp(length, 0, len(p.src) - at)}
	return false
}

@(private = "file")
new_node :: proc(p: ^Parser, node: Node) -> Node_Index {
	n := node
	n.mode = p.mode
	append(&p.nodes, n)
	return Node_Index(len(p.nodes) - 1)
}

@(private = "file")
peek :: #force_inline proc(p: ^Parser, ahead := 0) -> u16 {
	i := p.pos + ahead
	return p.src[i] if i < len(p.src) else 0
}

@(private = "file")
at_end :: #force_inline proc(p: ^Parser) -> bool {return p.pos >= len(p.src)}

@(private = "file")
looking_at :: #force_inline proc(p: ^Parser, c: u16) -> bool {return p.pos < len(p.src) && p.src[p.pos] == c}

@(private = "file")
eat :: proc(p: ^Parser, c: u16) -> bool {
	if looking_at(p, c) {
		p.pos += 1
		return true
	}
	return false
}

// One source character: a code point with u or v, else a unit.
@(private = "file")
next_char :: proc(p: ^Parser) -> u32 {
	if p.unicode {
		cp, w := decode_at(p.src, p.pos)
		p.pos += w
		return cp
	}
	p.pos += 1
	return u32(p.src[p.pos - 1])
}

@(private = "file")
Node_List :: struct {
	first, last: Node_Index,
	count:       int,
}

@(private = "file")
list_push :: proc(p: ^Parser, l: ^Node_List, n: Node_Index) {
	if l.count == 0 {
		l.first = n
	} else {
		p.nodes[l.last].next = n
	}
	l.last = n
	l.count += 1
}

@(private = "file")
list_finish :: proc(p: ^Parser, l: Node_List, kind: Node_Kind) -> Node_Index {
	switch l.count {
	case 0:
		return new_node(p, {kind = .Empty})
	case 1:
		return l.first
	}
	return new_node(p, {kind = kind, child = l.first})
}

@(private = "file")
parse_disjunction :: proc(p: ^Parser) -> (node: Node_Index, ok: bool) {
	p.depth += 1
	defer p.depth -= 1
	if p.depth > MAX_NESTING {
		return 0, fail(p, .Nested_Too_Deeply, p.pos, 1)
	}
	alternatives: Node_List
	base := len(p.active_names)
	finished: [dynamic]int // names of the alternatives already parsed; the next one may reuse them
	for {
		terms: Node_List
		for !at_end(p) && !looking_at(p, '|') && !looking_at(p, ')') {
			list_push(p, &terms, parse_term(p) or_return)
		}
		list_push(p, &alternatives, list_finish(p, terms, .Seq))
		if !eat(p, '|') {
			break
		}
		append(&finished, ..p.active_names[base:])
		resize(&p.active_names, base)
	}
	append(&p.active_names, ..finished[:])
	return list_finish(p, alternatives, .Alt), true
}

@(private = "file")
parse_term :: proc(p: ^Parser) -> (node: Node_Index, ok: bool) {
	start := p.pos
	groups_before := p.group_count
	quantifiable := true
	c := p.src[p.pos]
	switch c {
	case '^':
		p.pos += 1
		return new_node(p, {kind = .Line_Start}), true
	case '$':
		p.pos += 1
		return new_node(p, {kind = .Line_End}), true
	case '(':
		node, quantifiable = parse_group(p) or_return
	case '.':
		p.pos += 1
		node = new_node(p, {kind = .Any})
	case '[':
		node = parse_class(p) or_return
	case '\\':
		node, quantifiable = parse_atom_escape(p) or_return
	case '*', '+', '?':
		return 0, fail(p, .Nothing_To_Repeat, start, 1)
	case '{':
		if p.unicode {
			return 0, fail(p, .Nothing_To_Repeat, start, 1)
		}
		if _, _, end, is_quantifier := scan_braces(p); is_quantifier {
			return 0, fail(p, .Nothing_To_Repeat, start, end - start)
		}
		p.pos += 1
		node = new_node(p, {kind = .Char, x = '{'})
	case '}', ']':
		if p.unicode {
			return 0, fail(p, .Lone_Quantifier_Brackets, start, 1)
		}
		p.pos += 1
		node = new_node(p, {kind = .Char, x = u32(c)})
	case:
		node = new_node(p, {kind = .Char, x = next_char(p)})
	}
	if !quantifiable || at_end(p) {
		return node, true
	}

	lo, hi: i32
	at := p.pos
	switch p.src[p.pos] {
	case '*':
		lo, hi = 0, INFINITE
		p.pos += 1
	case '+':
		lo, hi = 1, INFINITE
		p.pos += 1
	case '?':
		lo, hi = 0, 1
		p.pos += 1
	case '{':
		end: int
		valid: bool
		lo, hi, end, valid = scan_braces(p)
		if !valid {
			if p.unicode {
				return 0, fail(p, .Incomplete_Quantifier, at, 1)
			}
			return node, true // a literal brace, read as the next term
		}
		if lo > hi {
			return 0, fail(p, .Quantifier_Out_Of_Order, at, end - at)
		}
		p.pos = end
	case:
		return node, true
	}
	lazy := eat(p, '?')
	return new_node(
			p,
			{
				kind = .Repeat,
				child = node,
				min = lo,
				max = hi,
				lazy = lazy,
				group_from = i32(groups_before + 1),
				group_to = i32(p.group_count + 1),
			},
		),
		true
}

// {n}, {n,} or {n,m} at the current position, without consuming it. Large counts saturate.
@(private = "file")
scan_braces :: proc(p: ^Parser) -> (lo, hi: i32, end: int, ok: bool) {
	number :: proc(s: []u16, at: int) -> (value: i32, end: int) {
		v := i64(0)
		i := at
		for ; i < len(s) && s[i] >= '0' && s[i] <= '9'; i += 1 {
			v = min(v * 10 + i64(s[i] - '0'), i64(INFINITE))
		}
		return i32(v), i
	}
	s := p.src
	i := p.pos + 1
	lo, end = number(s, i)
	if end == i {
		return
	}
	hi = lo
	if end < len(s) && s[end] == ',' {
		i = end + 1
		hi, end = number(s, i)
		if end == i {
			hi = INFINITE
		}
	}
	if end >= len(s) || s[end] != '}' {
		return
	}
	return lo, hi, end + 1, true
}

@(private = "file")
parse_group :: proc(p: ^Parser) -> (node: Node_Index, quantifiable: bool, ok: bool) {
	open := p.pos
	saved_mode := p.mode
	p.pos += 1
	kind := Node_Kind.Empty // non-capturing
	index := 0
	behind, negate := false, false
	quantifiable = true
	if eat(p, '?') {
		c := peek(p)
		switch c {
		case ':':
			p.pos += 1
		case '=', '!':
			p.pos += 1
			kind = .Look
			negate = c == '!'
			quantifiable = !p.unicode
		case '<':
			p.pos += 1
			if d := peek(p); d == '=' || d == '!' {
				p.pos += 1
				kind = .Look
				behind = true
				negate = d == '!'
				quantifiable = false
				break
			}
			kind = .Group
			p.group_count += 1
			index = p.group_count
			at := p.pos
			name := parse_group_name(p, .Invalid_Capture_Group_Name) or_return
			for i in p.active_names {
				if p.names[i].name == name {
					return 0, false, fail(p, .Duplicate_Capture_Group_Name, at, p.pos - 1 - at)
				}
			}
			append(&p.active_names, len(p.names))
			append(&p.names, Group_Name{name, index})
		case 'i', 'm', 's', '-':
			p.mode = parse_modifiers(p) or_return
		case:
			return 0, false, fail(p, .Invalid_Group, open, p.pos - open + 1)
		}
	} else {
		kind = .Group
		p.group_count += 1
		index = p.group_count
	}
	body := parse_disjunction(p) or_return
	if !eat(p, ')') {
		return 0, false, fail(p, .Unterminated_Group, open, 1)
	}
	p.mode = saved_mode
	if kind == .Empty {
		return body, quantifiable, true
	}
	return new_node(p, {kind = kind, child = body, x = u32(index), behind = behind, negate = negate}), quantifiable, true
}

// "ims-ims:" after "(?".
@(private = "file")
parse_modifiers :: proc(p: ^Parser) -> (mode: Mode, ok: bool) {
	mode = p.mode
	seen: Mode
	start := p.pos
	removing := false
	for {
		f: Mode_Flag
		switch peek(p) {
		case 'i':
			f = .Ignore_Case
		case 'm':
			f = .Multiline
		case 's':
			f = .Dot_All
		case '-':
			if removing {
				return {}, fail(p, .Invalid_Group, p.pos, 1)
			}
			removing = true
			p.pos += 1
			continue
		case ':':
			if removing && p.pos == start + 1 { 	// (?-:
				return {}, fail(p, .Invalid_Group, start, 2)
			}
			p.pos += 1
			return mode, true
		case:
			return {}, fail(p, .Invalid_Group, p.pos, 1)
		}
		if f in seen {
			return {}, fail(p, .Repeated_Modifier, p.pos, 1)
		}
		seen += {f}
		if removing {mode -= {f}} else {mode += {f}}
		p.pos += 1
	}
}

// The name after '<', and the '>'.
@(private = "file")
parse_group_name :: proc(p: ^Parser, kind: Error_Kind) -> (name: string16, ok: bool) {
	units: [dynamic]u16
	start := p.pos
	for {
		if at_end(p) {
			return "", fail(p, kind, start, p.pos - start)
		}
		at := p.pos
		if eat(p, '>') {
			if len(units) == 0 {
				return "", fail(p, kind, at, 1)
			}
			return string16(units[:]), true
		}
		cp, w := decode_at(p.src, p.pos)
		p.pos += w
		if cp == '\\' {
			if !eat(p, 'u') {
				return "", fail(p, .Invalid_Unicode_Escape, at, 2)
			}
			valid: bool
			cp, valid = scan_unicode_escape(p, true)
			if !valid {
				return "", fail(p, .Invalid_Unicode_Escape, at, max(p.pos - at, 2))
			}
		}
		if !(is_id_start(cp) if len(units) == 0 else is_id_continue(cp)) {
			return "", fail(p, kind, at, p.pos - at)
		}
		append_code_point(&units, cp)
	}
}

// What follows "\u": HHHH, and when full also {H...} and surrogate pairs. Consumes nothing when invalid.
@(private = "file")
scan_unicode_escape :: proc(p: ^Parser, full: bool) -> (cp: u32, ok: bool) {
	start := p.pos
	if full && eat(p, '{') {
		digits := 0
		for ; !at_end(p); p.pos += 1 {
			d, is_hex := hex_digit(p.src[p.pos])
			if !is_hex {
				break
			}
			cp = min(cp * 16 + d, MAX_CODE_POINT + 1)
			digits += 1
		}
		if digits == 0 || cp > MAX_CODE_POINT || !eat(p, '}') {
			p.pos = start
			return 0, false
		}
		return cp, true
	}
	cp = scan_hex(p, 4) or_return
	if full && is_high(u16(cp)) && peek(p) == '\\' && peek(p, 1) == 'u' {
		after := p.pos
		p.pos += 2
		if lo, valid := scan_hex(p, 4); valid && is_low(u16(lo)) {
			return join_surrogates(u16(cp), u16(lo)), true
		}
		p.pos = after
	}
	return cp, true
}

@(private = "file")
hex_digit :: proc(c: u16) -> (value: u32, ok: bool) {
	switch c {
	case '0' ..= '9':
		return u32(c - '0'), true
	case 'a' ..= 'f':
		return u32(c - 'a') + 10, true
	case 'A' ..= 'F':
		return u32(c - 'A') + 10, true
	}
	return 0, false
}

@(private = "file")
scan_hex :: proc(p: ^Parser, digits: int) -> (value: u32, ok: bool) {
	if p.pos + digits > len(p.src) {
		return 0, false
	}
	for c in p.src[p.pos:][:digits] {
		d := hex_digit(c) or_return
		value = value * 16 + d
	}
	p.pos += digits
	return value, true
}

@(private = "file")
parse_atom_escape :: proc(p: ^Parser) -> (node: Node_Index, quantifiable: bool, ok: bool) {
	start := p.pos
	if start + 1 >= len(p.src) {
		return 0, false, fail(p, .Trailing_Backslash, start, 1)
	}
	c := p.src[start + 1]
	switch c {
	case 'b', 'B':
		p.pos += 2
		return new_node(p, {kind = .Word_Boundary, negate = c == 'B'}), false, true
	case 'k':
		if !p.unicode && !p.has_names {
			break // an identity escape
		}
		p.pos += 2
		if !eat(p, '<') {
			return 0, false, fail(p, .Invalid_Named_Reference, start, 2)
		}
		name := parse_group_name(p, .Invalid_Named_Reference) or_return
		append(&p.named_refs, Named_Ref{name, start, p.pos - start})
		return new_node(p, {kind = .Named_Backref, x = u32(len(p.named_refs) - 1)}), true, true
	case '1' ..= '9':
		value := 0
		end := start + 1
		for ; end < len(p.src) && p.src[end] >= '0' && p.src[end] <= '9'; end += 1 {
			value = min(value * 10 + int(p.src[end] - '0'), MAX_CAPTURES)
		}
		if value <= p.total_groups {
			p.pos = end
			return new_node(p, {kind = .Backref, x = u32(value)}), true, true
		}
		if p.unicode {
			return 0, false, fail(p, .Invalid_Escape, start, end - start)
		}
	// else a legacy octal or identity escape
	}
	if set, strings, is_class := parse_class_escape(p) or_return; is_class {
		return class_node(p, {set = set, strings = strings}, false), true, true
	}
	cp := parse_character_escape(p, false) or_return
	return new_node(p, {kind = .Char, x = cp}), true, true
}

// A backslash escape that stands for one character.
@(private = "file")
parse_character_escape :: proc(p: ^Parser, in_class: bool) -> (cp: u32, ok: bool) {
	start := p.pos
	p.pos += 1
	if at_end(p) {
		return 0, fail(p, .Trailing_Backslash, start, 1)
	}
	c := p.src[p.pos]
	switch c {
	case 't':
		p.pos += 1
		return '\t', true
	case 'n':
		p.pos += 1
		return '\n', true
	case 'v':
		p.pos += 1
		return '\v', true
	case 'f':
		p.pos += 1
		return '\f', true
	case 'r':
		p.pos += 1
		return '\r', true
	case 'b':
		if in_class {
			p.pos += 1
			return '\b', true
		}
	case '-':
		if in_class && p.unicode {
			p.pos += 1
			return '-', true
		}
	case 'c':
		d := peek(p, 1)
		letter := (d | 0x20) >= 'a' && (d | 0x20) <= 'z' && d < 128
		if letter || (in_class && !p.unicode && ((d >= '0' && d <= '9') || d == '_')) {
			p.pos += 2
			return u32(d) & 31, true
		}
		if p.unicode {
			return 0, fail(p, .Invalid_Unicode_Escape, start, 2)
		}
		return '\\', true // the backslash is literal, and the c is read next
	case 'x':
		p.pos += 1
		if value, valid := scan_hex(p, 2); valid {
			return value, true
		}
		if p.unicode {
			return 0, fail(p, .Invalid_Escape, start, 2)
		}
		return 'x', true
	case 'u':
		p.pos += 1
		if value, valid := scan_unicode_escape(p, p.unicode); valid {
			return value, true
		}
		if p.unicode {
			return 0, fail(p, .Invalid_Unicode_Escape, start, 2)
		}
		return 'u', true
	case '0' ..= '7':
		if p.unicode {
			d := peek(p, 1)
			if c == '0' && !(d >= '0' && d <= '9') {
				p.pos += 1
				return 0, true
			}
			return 0, fail(p, .Invalid_Class_Escape if in_class else .Invalid_Decimal_Escape, start, 2)
		}
		// Legacy octal: up to three digits, at most \377.
		value := u32(c - '0')
		p.pos += 1
		for _ in 0 ..< (2 if c <= '3' else 1) {
			d := peek(p)
			if d < '0' || d > '7' {
				break
			}
			value = value * 8 + u32(d - '0')
			p.pos += 1
		}
		return value, true
	}
	if p.unicode {
		switch c {
		case '^', '$', '\\', '.', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '/':
			p.pos += 1
			return u32(c), true
		}
		_, w := decode_at(p.src, p.pos)
		return 0, fail(p, .Invalid_Escape, start, 1 + w)
	}
	if c == 'k' && p.has_names {
		return 0, fail(p, .Invalid_Escape, start, 2)
	}
	p.pos += 1
	return u32(c), true
}

// \d \D \s \S \w \W \p{..} \P{..}. is_class is false, and nothing is consumed, for any other escape.
@(private = "file")
parse_class_escape :: proc(p: ^Parser) -> (set: Code_Set, strings: [dynamic][]u32, is_class: bool, ok: bool) {
	start := p.pos
	c := peek(p, 1)
	ignore_case := .Ignore_Case in p.mode
	switch c {
	case 'd', 'D':
		append(&set, ..DIGIT_RANGES[:])
	case 's', 'S':
		append(&set, ..SPACE_RANGES[:])
	case 'w', 'W':
		if p.unicode && ignore_case {
			append(&set, ..WORD_FOLD_RANGES[:])
		} else {
			append(&set, ..WORD_RANGES[:])
		}
	case 'p', 'P':
		if !p.unicode {
			return nil, nil, false, true
		}
		p.pos += 2
		set, strings = parse_property(p, start) or_return
		if len(strings) > 0 && c == 'P' {
			return nil, nil, false, fail(p, .Invalid_Property_Name, start, p.pos - start)
		}
		// With v the property is folded before it is complemented, with u after.
		if p.sets_mode && ignore_case {
			set_close_over_case(&set, true)
		}
		if c == 'P' {
			set = set_invert(set)
		}
		return set, strings, true, true
	case:
		return nil, nil, false, true
	}
	p.pos += 2
	if c < 'a' {
		set = set_invert(set)
	}
	return set, nil, true, true
}

// "{Name}" or "{Name=Value}". escape is the offset of the backslash.
@(private = "file")
parse_property :: proc(p: ^Parser, escape: int) -> (set: Code_Set, strings: [dynamic][]u32, ok: bool) {
	if !eat(p, '{') {
		return nil, nil, fail(p, .Invalid_Property_Name, escape, 2)
	}
	name, value: [dynamic]u8
	has_value := false
	for {
		c := peek(p)
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
			append(&value if has_value else &name, u8(c))
		case '=':
			if has_value {
				return nil, nil, fail(p, .Invalid_Property_Name, escape, p.pos - escape + 1)
			}
			has_value = true
		case '}':
			p.pos += 1
			ranges: []Range
			found: bool
			n, v := string(name[:]), string(value[:])
			if has_value {
				switch n {
				case "General_Category", "gc":
					ranges, found = property_find(v, .General_Category)
				case "Script", "sc":
					ranges, found = property_find(v, .Script)
				case "Script_Extensions", "scx":
					if _, found = property_find(v, .Script); found {
						return nil, nil, fail(p, .Unsupported_Property, escape, p.pos - escape)
					}
				}
			} else {
				ranges, found = property_find(n, .General_Category)
				if !found {
					ranges, found = property_find(n, .Binary)
				}
				if !found && p.sets_mode {
					switch n {
					case "Emoji_Keycap_Sequence":
						for key in "#*0123456789" {
							append(&strings, slice.clone([]u32{u32(key), 0xFE0F, 0x20E3}))
						}
						return nil, strings, true
					case "Basic_Emoji", "RGI_Modifier_Sequence", "RGI_Flag_Sequence", "RGI_Emoji",
					     "RGI_Emoji_Modifier_Sequence", "RGI_Emoji_Flag_Sequence", "RGI_Emoji_Tag_Sequence",
					     "RGI_Emoji_ZWJ_Sequence":
						return nil, nil, fail(p, .Unsupported_Property, escape, p.pos - escape)
					}
				}
			}
			if !found {
				return nil, nil, fail(p, .Invalid_Property_Name, escape, p.pos - escape)
			}
			append(&set, ..ranges)
			return set, nil, true
		case:
			return nil, nil, fail(p, .Invalid_Property_Name, escape, p.pos - escape)
		}
		p.pos += 1
	}
}

// The contents of a class. strings holds the members that are not exactly one character (v flag only).
@(private = "file")
Class_Value :: struct {
	set:         Code_Set,
	strings:     [dynamic][]u32,
	may_strings: bool, // whether the syntax allows strings, even if none are left
}

@(private = "file")
class_node :: proc(p: ^Parser, value: Class_Value, negate: bool) -> Node_Index {
	set := value.set
	set_normalize(&set)
	if .Ignore_Case in p.mode {
		set_close_over_case(&set, p.unicode)
	}
	if negate {
		set = set_invert(set)
	}
	append(&p.sets, set)
	node := new_node(p, {kind = .Class, x = u32(len(p.sets) - 1)})
	if len(value.strings) == 0 {
		return node
	}
	// The longest strings match first, then single characters, then the empty string.
	strings := value.strings
	slice.stable_sort_by(strings[:], proc(a, b: []u32) -> bool {return len(a) > len(b)})
	alternatives: Node_List
	has_empty := false
	for s in strings {
		if len(s) == 0 {
			has_empty = true
			continue
		}
		chars: Node_List
		for cp in s {
			list_push(p, &chars, new_node(p, {kind = .Char, x = cp}))
		}
		list_push(p, &alternatives, list_finish(p, chars, .Seq))
	}
	list_push(p, &alternatives, node)
	if has_empty {
		list_push(p, &alternatives, new_node(p, {kind = .Empty}))
	}
	return list_finish(p, alternatives, .Alt)
}

@(private = "file")
parse_class :: proc(p: ^Parser) -> (node: Node_Index, ok: bool) {
	start := p.pos
	p.pos += 1
	if p.sets_mode {
		return class_node(p, parse_class_set(p, start) or_return, false), true
	}
	negate := eat(p, '^')
	value: Class_Value
	for !eat(p, ']') {
		at := p.pos
		lo, lo_set := parse_class_atom(p, start) or_return
		if looking_at(p, '-') && p.pos + 1 < len(p.src) && p.src[p.pos + 1] != ']' {
			p.pos += 1
			hi, hi_set := parse_class_atom(p, start) or_return
			if lo_set == nil && hi_set == nil {
				if lo > hi {
					return 0, fail(p, .Class_Range_Out_Of_Order, at, p.pos - at)
				}
				set_add(&value.set, lo, hi)
				continue
			}
			if p.unicode {
				return 0, fail(p, .Invalid_Character_Class, at, p.pos - at)
			}
			set_add(&value.set, '-', '-') // Annex B: [\w-x] is a union
			if hi_set == nil {
				set_add(&value.set, hi, hi)
			} else {
				append(&value.set, ..hi_set[:])
			}
		}
		if lo_set == nil {
			set_add(&value.set, lo, lo)
		} else {
			append(&value.set, ..lo_set[:])
		}
	}
	return class_node(p, value, negate), true
}

// A character, or a class escape when set is not nil. No class escape stands for an empty set.
@(private = "file")
parse_class_atom :: proc(p: ^Parser, class_start: int) -> (cp: u32, set: Code_Set, ok: bool) {
	if at_end(p) {
		return 0, nil, fail(p, .Unterminated_Class, class_start, 1)
	}
	if !looking_at(p, '\\') {
		return next_char(p), nil, true
	}
	is_class: bool
	set, _, is_class = parse_class_escape(p) or_return
	if is_class {
		return 0, set, true
	}
	cp = parse_character_escape(p, true) or_return
	return cp, nil, true
}

// v flag: the class after '[', with nested classes, "--", "&&" and \q{}. Every set is closed over case as it is built,
// so that set operations and complements see whole case-insensitive classes.
@(private = "file")
parse_class_set :: proc(p: ^Parser, start: int) -> (value: Class_Value, ok: bool) {
	Operator :: enum {Union, Intersection, Subtraction}
	p.depth += 1
	defer p.depth -= 1
	if p.depth > MAX_NESTING {
		return {}, fail(p, .Nested_Too_Deeply, start, 1)
	}
	negate := eat(p, '^')
	operator := Operator.Union
	operands := 0
	had_range := false
	for {
		if at_end(p) {
			return {}, fail(p, .Unterminated_Class, start, 1)
		}
		if eat(p, ']') {
			break
		}
		at := p.pos
		if operands > 0 {
			c := p.src[at]
			next := Operator.Union
			if (c == '&' || c == '-') && peek(p, 1) == c {
				next = .Intersection if c == '&' else .Subtraction
				p.pos += 2
				if had_range || (operands > 1 && operator != next) || looking_at(p, '&') && c == '&' {
					return {}, fail(p, .Invalid_Class_Set_Operation, at, 2)
				}
				if at_end(p) {
					return {}, fail(p, .Unterminated_Class, start, 1)
				}
			} else if operator != .Union {
				return {}, fail(p, .Invalid_Class_Set_Operation, at, 1)
			}
			operator = next
		}
		operand, cp, is_char := parse_class_operand(p, start) or_return
		operands += 1
		if operator == .Union && is_char && looking_at(p, '-') && peek(p, 1) != '-' {
			p.pos += 1
			if at_end(p) {
				return {}, fail(p, .Unterminated_Class, start, 1)
			}
			_, hi, hi_is_char := parse_class_operand(p, start) or_return
			if !hi_is_char {
				return {}, fail(p, .Invalid_Character_Class, at, p.pos - at)
			}
			if cp > hi {
				return {}, fail(p, .Class_Range_Out_Of_Order, at, p.pos - at)
			}
			had_range = true
			operands += 1 // a range can't be the operand of a set operation
			clear(&operand.set)
			set_add(&operand.set, cp, hi)
		}
		set_normalize(&operand.set)
		if .Ignore_Case in p.mode {
			set_close_over_case(&operand.set, true)
		}
		switch operator {
		case .Union:
			append(&value.set, ..operand.set[:])
			set_normalize(&value.set)
			value.may_strings |= operand.may_strings
			for s in operand.strings {
				if !contains_string(p, value.strings[:], s) {
					append(&value.strings, s)
				}
			}
		case .Intersection, .Subtraction:
			keep := operator == .Intersection
			value.set = set_intersect(value.set, operand.set if keep else set_invert(operand.set))
			value.may_strings &&= operand.may_strings || !keep
			left := value.strings
			value.strings = nil
			for s in left {
				if contains_string(p, operand.strings[:], s) == keep {
					append(&value.strings, s)
				}
			}
		}
	}
	if negate {
		if value.may_strings {
			return {}, fail(p, .Negated_Class_With_Strings, start, p.pos - start)
		}
		value.set = set_invert(value.set)
	}
	return value, true
}

@(private = "file")
contains_string :: proc(p: ^Parser, strings: [][]u32, s: []u32) -> bool {
	outer: for t in strings {
		if len(t) != len(s) {
			continue
		}
		for cp, i in s {
			if cp != t[i] && !(.Ignore_Case in p.mode && equal_ignoring_case(cp, t[i], true)) {
				continue outer
			}
		}
		return true
	}
	return false
}

@(private = "file")
parse_class_operand :: proc(p: ^Parser, start: int) -> (value: Class_Value, cp: u32, is_char: bool, ok: bool) {
	at := p.pos
	if eat(p, '[') {
		value = parse_class_set(p, at) or_return
		return value, 0, false, true
	}
	if looking_at(p, '\\') {
		if peek(p, 1) == 'q' {
			value = parse_class_strings(p, start) or_return
			return value, 0, false, true
		}
		set, strings, is_class := parse_class_escape(p) or_return
		if is_class {
			return {set, strings, len(strings) > 0}, 0, false, true
		}
	}
	cp = parse_class_set_character(p) or_return
	set_add(&value.set, cp, cp)
	return value, cp, true, true
}

@(private = "file")
parse_class_set_character :: proc(p: ^Parser) -> (cp: u32, ok: bool) {
	at := p.pos
	c := p.src[at]
	d := peek(p, 1)
	if c == '\\' {
		switch d {
		case '&', '!', '#', '%', ',', ':', ';', '<', '=', '>', '@', '`', '~':
			p.pos += 2
			return u32(d), true
		}
		return parse_character_escape(p, true)
	}
	switch c {
	case '(', ')', '[', ']', '{', '}', '/', '-', '|':
		return 0, fail(p, .Invalid_Class_Set_Character, at, 1)
	case '&', '!', '#', '$', '%', '*', '+', ',', '.', ':', ';', '<', '=', '>', '?', '@', '^', '`', '~':
		if c == d {
			return 0, fail(p, .Invalid_Class_Set_Operation, at, 2)
		}
	}
	return next_char(p), true
}

// \q{abc|d|}
@(private = "file")
parse_class_strings :: proc(p: ^Parser, start: int) -> (value: Class_Value, ok: bool) {
	at := p.pos
	p.pos += 2
	if !eat(p, '{') {
		return {}, fail(p, .Invalid_Escape, at, 2)
	}
	current: [dynamic]u32
	for {
		if at_end(p) {
			return {}, fail(p, .Unterminated_Class, start, 1)
		}
		if c := p.src[p.pos]; c == '|' || c == '}' {
			p.pos += 1
			if len(current) == 1 {
				set_add(&value.set, current[0], current[0])
			} else {
				value.may_strings = true
				if !contains_string(p, value.strings[:], current[:]) {
					append(&value.strings, current[:])
				}
			}
			current = nil
			if c == '}' {
				return value, true
			}
			continue
		}
		append(&current, parse_class_set_character(p) or_return)
	}
}
