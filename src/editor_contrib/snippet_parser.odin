// Ported from vscode/src/vs/editor/contrib/snippet/browser/snippetParser.ts (MIT)
//
// Memory: a parsed snippet is a tree of markers that move between snippets, so nothing is freed one by one. Everything comes from the
// allocator given to the parser; pass an arena and free that. Strings returned by `*_to_string` belong to the caller.
package editor_contrib

import "base:runtime"
import "hc:base"
import "hc:regex"

Snippet_Token_Type :: enum u8 {
	Dollar,
	Colon,
	Comma,
	Curly_Open,
	Curly_Close,
	Backslash,
	Forwardslash,
	Pipe,
	Int,
	Variable_Name,
	Format,
	Plus,
	Dash,
	Question_Mark,
	EOF,
}

Snippet_Token :: struct {
	type: Snippet_Token_Type,
	pos:  int,
	len:  int,
}

Snippet_Scanner :: struct {
	value: string16,
	pos:   int,
}

@(private = "file")
static_token :: proc(ch: int) -> (type: Snippet_Token_Type, ok: bool) {
	switch ch {
	case '$': return .Dollar, true
	case ':': return .Colon, true
	case ',': return .Comma, true
	case '{': return .Curly_Open, true
	case '}': return .Curly_Close, true
	case '\\': return .Backslash, true
	case '/': return .Forwardslash, true
	case '|': return .Pipe, true
	case '+': return .Plus, true
	case '-': return .Dash, true
	case '?': return .Question_Mark, true
	}
	return
}

@(private = "file")
is_digit :: proc(ch: int) -> bool {return ch >= '0' && ch <= '9'}

@(private = "file")
is_variable_character :: proc(ch: int) -> bool {return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')}

snippet_scanner_text :: proc(s: ^Snippet_Scanner, value: string16) {s^ = {value, 0}}

snippet_scanner_token_text :: proc(s: ^Snippet_Scanner, token: Snippet_Token) -> string16 {
	return s.value[token.pos:token.pos + token.len]
}

snippet_scanner_next :: proc(s: ^Snippet_Scanner) -> Snippet_Token {
	at :: proc(s: ^Snippet_Scanner, i: int) -> int {return int(s.value[i]) if i < len(s.value) else -1}
	if s.pos >= len(s.value) do return {.EOF, s.pos, 0}
	pos := s.pos
	length := 0
	ch := at(s, pos)

	if type, ok := static_token(ch); ok {
		s.pos += 1
		return {type, pos, 1}
	}
	type: Snippet_Token_Type
	switch {
	case is_digit(ch):
		type = .Int
		for is_digit(ch) {
			length += 1
			ch = at(s, pos + length)
		}
	case is_variable_character(ch):
		type = .Variable_Name
		for is_variable_character(ch) || is_digit(ch) {
			length += 1
			ch = at(s, pos + length)
		}
	case:
		type = .Format
		for {
			length += 1
			ch = at(s, pos + length)
			if ch == -1 || is_digit(ch) || is_variable_character(ch) do break
			if _, static := static_token(ch); static do break
		}
	}
	s.pos += length
	return {type, pos, length}
}

// ---------------------------------------------------------------------------------------------------------------------
// Markers

Snippet_Marker_Kind :: enum u8 {
	Text,
	Placeholder,
	Choice,
	Transform,
	Format_String,
	Variable,
	Snippet, // `TextmateSnippet`
}

// All marker classes in one struct; the fields used depend on `kind`.
Snippet_Marker :: struct {
	kind:           Snippet_Marker_Kind,
	parent:         ^Snippet_Marker,
	children:       [dynamic]^Snippet_Marker, // replaced, never edited in the middle: old slices of it stay valid
	allocator:      runtime.Allocator,
	value:          string16, // Text: the text. Variable: the name
	buffer:         [dynamic]u16, // Text: holds `value` once other text was merged into it
	index:          f64, // Placeholder: merged snippets get fractions. Format_String: the group
	transform:      ^Snippet_Marker, // Placeholder, Variable; may be nil
	options:        [dynamic]^Snippet_Marker, // Choice: texts
	regexp:         regex.Regex, // Transform
	shorthand_name: string16, // Format_String, "" = none; so are the next two
	if_value:       string16,
	else_value:     string16,
	placeholders:   [dynamic]^Snippet_Marker, // Snippet: valid with has_info
	last:           ^Snippet_Marker, // Snippet: the placeholder with the highest index
	has_info:       bool,
}

Textmate_Snippet :: Snippet_Marker

// Finds the value of a variable. `ok` = false: unknown. The result must live as long as the snippet: use `allocator`.
Snippet_Variable_Resolver :: struct {
	data:    rawptr,
	resolve: proc(data: rawptr, variable: ^Snippet_Marker, allocator: runtime.Allocator) -> (value: string16, ok: bool),
}

snippet_marker_create :: proc(kind: Snippet_Marker_Kind, allocator := context.allocator) -> ^Snippet_Marker {
	m := new(Snippet_Marker, allocator)
	m.kind = kind
	m.allocator = allocator
	m.children.allocator = allocator
	m.options.allocator = allocator
	m.placeholders.allocator = allocator
	m.buffer.allocator = allocator
	return m
}

snippet_text_create :: proc(value: string16, allocator := context.allocator) -> ^Snippet_Marker {
	m := snippet_marker_create(.Text, allocator)
	m.value = value
	return m
}

snippet_placeholder_create :: proc(index: f64, allocator := context.allocator) -> ^Snippet_Marker {
	m := snippet_marker_create(.Placeholder, allocator)
	m.index = index
	return m
}

snippet_variable_create :: proc(name: string16, allocator := context.allocator) -> ^Snippet_Marker {
	m := snippet_marker_create(.Variable, allocator)
	m.value = name
	return m
}

@(private = "file")
format_string_create :: proc(index: f64, shorthand_name, if_value, else_value: string16, allocator: runtime.Allocator) -> ^Snippet_Marker {
	m := snippet_marker_create(.Format_String, allocator)
	m.index, m.shorthand_name, m.if_value, m.else_value = index, shorthand_name, if_value, else_value
	return m
}

snippet_marker_append_child :: proc(m, child: ^Snippet_Marker) {
	if m.kind == .Choice {
		if child.kind == .Text {
			child.parent = m
			append(&m.options, child)
		}
		return
	}
	m.has_info = false
	if n := len(m.children); child.kind == .Text && n > 0 && m.children[n - 1].kind == .Text {
		// this and previous child are text -> merge them
		last := m.children[n - 1]
		if len(last.buffer) == 0 do append(&last.buffer, ..base.text_units(last.value))
		append(&last.buffer, ..base.text_units(child.value))
		last.value = transmute(string16)last.buffer[:]
		return
	}
	child.parent = m
	append(&m.children, child)
}

// Replaces a descendant of `snippet` by others, which are adopted.
snippet_replace :: proc(snippet: ^Textmate_Snippet, child: ^Snippet_Marker, others: []^Snippet_Marker) {
	fix_parent :: proc(children: []^Snippet_Marker, parent: ^Snippet_Marker) {
		for child in children {
			child.parent = parent
			fix_parent(child.children[:], child)
		}
	}
	snippet.has_info = false
	parent := child.parent
	children := make([dynamic]^Snippet_Marker, 0, len(parent.children) + len(others), parent.allocator)
	for c in parent.children {
		if c == child do append(&children, ..others)
		else do append(&children, c)
	}
	parent.children = children
	fix_parent(others, parent)
}

snippet_marker_right_most_descendant :: proc(m: ^Snippet_Marker) -> ^Snippet_Marker {
	m := m
	for len(m.children) > 0 do m = m.children[len(m.children) - 1]
	return m
}

// The snippet that contains the marker, or nil.
snippet_marker_snippet :: proc(m: ^Snippet_Marker) -> ^Textmate_Snippet {
	for candidate := m; candidate != nil; candidate = candidate.parent do if candidate.kind == .Snippet do return candidate
	return nil
}

@(private = "file")
write_string :: proc(out: ^[dynamic]u16, m: ^Snippet_Marker) {
	switch m.kind {
	case .Text: append(out, ..base.text_units(m.value))
	case .Choice: append(out, ..base.text_units(m.options[0].value))
	case .Transform:
	case .Placeholder, .Format_String, .Variable, .Snippet: for child in m.children do write_string(out, child)
	}
}

// The text without placeholders and variables.
snippet_marker_to_string :: proc(m: ^Snippet_Marker, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, allocator)
	write_string(&out, m)
	return base.text_finish(out)
}

// Of the marker itself, without its children.
snippet_marker_len :: proc(m: ^Snippet_Marker) -> int {
	#partial switch m.kind {
	case .Text: return len(m.value)
	case .Choice: return len(m.options[0].value)
	}
	return 0
}

@(private = "file")
write_escaped :: proc(out: ^[dynamic]u16, value: string16, a, b, c: u16) {
	for unit in base.text_units(value) {
		if unit == a || unit == b || unit == c do append(out, '\\')
		append(out, unit)
	}
}

@(private = "file")
write_ascii :: proc(out: ^[dynamic]u16, s: string) {for c in transmute([]u8)s do append(out, u16(c))}

@(private = "file")
write_number :: proc(out: ^[dynamic]u16, n: f64) {write_ascii(out, base.js_number_to_string(n, context.temp_allocator))}

// RegExp.prototype.source
@(private = "file")
write_regexp_source :: proc(out: ^[dynamic]u16, source: string16) {
	if len(source) == 0 {
		write_ascii(out, "(?:)")
		return
	}
	in_class, escaped := false, false
	for unit in base.text_units(source) {
		switch {
		case unit == '\n':
			write_ascii(out, "n" if escaped else "\\n")
			escaped = false
			continue
		case unit == '\r':
			write_ascii(out, "r" if escaped else "\\r")
			escaped = false
			continue
		case escaped:
			escaped = false
		case unit == '\\':
			escaped = true
		case unit == '[':
			in_class = true
		case unit == ']':
			in_class = false
		case unit == '/' && !in_class:
			append(out, '\\')
		}
		append(out, unit)
	}
}

@(private = "file")
write_textmate_string :: proc(out: ^[dynamic]u16, m: ^Snippet_Marker) {
	switch m.kind {
	case .Text:
		write_escaped(out, m.value, '$', '}', '\\')
	case .Placeholder:
		append(out, '$')
		if len(m.children) == 0 && m.transform == nil {
			write_number(out, m.index)
			return
		}
		append(out, '{')
		write_number(out, m.index)
		if choice := snippet_placeholder_choice(m); choice != nil {
			append(out, '|')
			write_textmate_string(out, choice)
			append(out, '|')
		} else if len(m.children) > 0 {
			append(out, ':')
			for child in m.children do write_textmate_string(out, child)
		}
		if m.transform != nil do write_textmate_string(out, m.transform)
		append(out, '}')
	case .Choice:
		for option, i in m.options {
			if i > 0 do append(out, ',')
			write_escaped(out, option.value, '|', ',', '\\')
		}
	case .Transform:
		append(out, '/')
		write_regexp_source(out, m.regexp.program.source)
		append(out, '/')
		for child in m.children do write_textmate_string(out, child)
		append(out, '/')
		if .Ignore_Case in m.regexp.program.flags do append(out, 'i')
		if .Global in m.regexp.program.flags do append(out, 'g')
	case .Format_String:
		write_ascii(out, "${")
		write_number(out, m.index)
		switch {
		case m.shorthand_name != "":
			write_ascii(out, ":/")
			append(out, ..base.text_units(m.shorthand_name))
		case m.if_value != "" && m.else_value != "":
			write_ascii(out, ":?")
			append(out, ..base.text_units(m.if_value))
			append(out, ':')
			append(out, ..base.text_units(m.else_value))
		case m.if_value != "":
			write_ascii(out, ":+")
			append(out, ..base.text_units(m.if_value))
		case m.else_value != "":
			write_ascii(out, ":-")
			append(out, ..base.text_units(m.else_value))
		}
		append(out, '}')
	case .Variable:
		write_ascii(out, "${")
		append(out, ..base.text_units(m.value))
		if len(m.children) > 0 {
			append(out, ':')
			for child in m.children do write_textmate_string(out, child)
		}
		if m.transform != nil do write_textmate_string(out, m.transform)
		append(out, '}')
	case .Snippet:
		for child in m.children do write_textmate_string(out, child)
	}
}

snippet_marker_to_textmate_string :: proc(m: ^Snippet_Marker, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, allocator)
	write_textmate_string(&out, m)
	return base.text_finish(out)
}

// Shares the strings with the original, so it must not live longer.
snippet_marker_clone :: proc(m: ^Snippet_Marker, allocator := context.allocator) -> ^Snippet_Marker {
	ret := snippet_marker_create(m.kind, allocator)
	ret.value, ret.index = m.value, m.index
	ret.shorthand_name, ret.if_value, ret.else_value = m.shorthand_name, m.if_value, m.else_value
	if m.transform != nil do ret.transform = snippet_marker_clone(m.transform, allocator)
	if m.kind == .Transform {
		ret.regexp = m.regexp
		ret.regexp.last_index = 0
		// The clone keeps only these flags
		if flags := m.regexp.program.flags & {.Ignore_Case, .Global}; flags != m.regexp.program.flags {
			if program, err := regex.compile(m.regexp.program.source, flags, allocator); err.kind == .None do ret.regexp.program = program
		}
	}
	for option in m.options do snippet_marker_append_child(ret, snippet_text_create(option.value, allocator))
	for child in m.children {
		c := snippet_marker_clone(child, allocator)
		c.parent = ret
		append(&ret.children, c)
	}
	return ret
}

snippet_placeholder_compare_by_index :: proc(a, b: ^Snippet_Marker) -> int {
	switch {
	case a.index == b.index: return 0
	case snippet_placeholder_is_final_tabstop(a): return 1
	case snippet_placeholder_is_final_tabstop(b): return -1
	case a.index < b.index: return -1
	case a.index > b.index: return 1
	}
	return 0
}

snippet_placeholder_is_final_tabstop :: proc(m: ^Snippet_Marker) -> bool {return m.index == 0}

// nil when the placeholder is no choice.
snippet_placeholder_choice :: proc(m: ^Snippet_Marker) -> ^Snippet_Marker {
	return m.children[0] if len(m.children) == 1 && m.children[0].kind == .Choice else nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Transformations

@(private = "file")
matcher: regex.Matcher

@(private = "file")
Pattern :: enum u8 {
	Word,
	Kebab_Parts,
	Case_Boundary,
}

@(private = "file")
patterns: [Pattern]^regex.Program

@(private = "file")
get_matcher :: proc() -> ^regex.Matcher {
	if matcher.allocator.procedure == nil do regex.matcher_init(&matcher, runtime.heap_allocator())
	return &matcher
}

@(private = "file")
get_pattern :: proc(p: Pattern) -> ^regex.Program {
	if patterns[p] == nil {
		source: string
		switch p {
		case .Word: source = `[\p{L}0-9]+`
		case .Kebab_Parts: source = `\p{Lu}{2,}(?=\p{Lu}\p{Ll}+[0-9]*|[\s_-]|$)|\p{Lu}?\p{Ll}+[0-9]*|\p{Lu}(?=\p{Lu}\p{Ll})|\p{Lu}(?=[\s_-]|$)|[0-9]+`
		case .Case_Boundary: source = `(\p{Ll})(\p{Lu})`
		}
		program, err := regex.compile(source, {.Global, .Unicode}, runtime.heap_allocator())
		assert(err.kind == .None)
		patterns[p] = program
	}
	return patterns[p]
}

// value.match(/.../gu); none of the patterns matches an empty string. Borrowed from `value`.
@(private = "file")
match_all :: proc(value: string16, p: Pattern) -> []string16 {
	r := regex.Regex{program = get_pattern(p), matcher = get_matcher()}
	out := make([dynamic]string16, context.temp_allocator)
	for {
		m, status := regex.regex_exec(&r, regex.input(value))
		if status != .Match do break
		append(&out, value[m.captures[0].start:m.captures[0].end])
	}
	return out[:]
}

@(private = "file")
is_separator :: proc(unit: u16) -> bool {return unit == '_' || base.text_is_white_space(u32(unit))}

@(private = "file")
trim_underscores :: proc(value: string16) -> string16 {
	return base.rtrim(base.ltrim(value, string16("_")), string16("_"))
}

// Note: word-based case transforms rely on uppercase/lowercase distinctions.
// For scripts without case, transforms are effectively no-ops.
@(private = "file")
to_kebab_case :: proc(value: string16, allocator: runtime.Allocator) -> string16 {
	if len(match_all(value, .Word)) == 0 do return base.text_clone(value, allocator)
	cleaned := trim_underscores(base.text_trim(value))
	parts := match_all(cleaned, .Kebab_Parts)
	if len(parts) == 0 {
		words := make([dynamic]string16, context.temp_allocator)
		start := 0
		for unit, i in base.text_units(cleaned) do if unit == '-' || is_separator(unit) {
			if i > start do append(&words, cleaned[start:i])
			start = i + 1
		}
		if start < len(cleaned) do append(&words, cleaned[start:])
		parts = words[:]
	}
	return base.text_to_lower_case(base.text_join(parts, string16("-"), context.temp_allocator), allocator)
}

@(private = "file")
to_pascal_case :: proc(value: string16, first_lower: bool, allocator: runtime.Allocator) -> string16 {
	words := match_all(value, .Word)
	if len(words) == 0 do return base.text_clone(value, allocator)
	out := make([dynamic]u16, allocator)
	for word, i in words {
		first := base.text_to_lower_case(word[:1], context.temp_allocator) if first_lower && i == 0 else base.text_to_upper_case(word[:1], context.temp_allocator)
		append(&out, ..base.text_units(first))
		append(&out, ..base.text_units(word[1:]))
	}
	return base.text_finish(out)
}

@(private = "file")
to_snake_case :: proc(value: string16, allocator: runtime.Allocator) -> string16 {
	out := make([dynamic]u16, context.temp_allocator)
	r := regex.Regex{program = get_pattern(.Case_Boundary), matcher = get_matcher()}
	last := 0
	for {
		m, status := regex.regex_exec(&r, regex.input(value))
		if status != .Match do break
		append(&out, ..base.text_units(value[last:m.captures[1].end]))
		append(&out, '_')
		last = m.captures[1].end
	}
	append(&out, ..base.text_units(value[last:]))
	n := 0
	in_run := false
	for unit in out {
		separator := unit == '-' || base.text_is_white_space(u32(unit))
		if separator && in_run do continue
		in_run = separator
		out[n] = '_' if separator else unit
		n += 1
	}
	return base.text_to_lower_case(transmute(string16)out[:n], allocator)
}

snippet_format_string_resolve :: proc(m: ^Snippet_Marker, value: string16, allocator := context.allocator) -> string16 {
	switch m.shorthand_name {
	case "upcase": return base.text_to_upper_case(value, allocator)
	case "downcase": return base.text_to_lower_case(value, allocator)
	case "capitalize":
		if value == "" do return ""
		return base.text_concat_utf16(allocator, base.text_to_upper_case(value[:1], context.temp_allocator), value[1:])
	case "pascalcase": return to_pascal_case(value, false, allocator)
	case "camelcase": return to_pascal_case(value, true, allocator)
	case "kebabcase": return to_kebab_case(value, allocator)
	case "snakecase": return to_snake_case(value, allocator)
	}
	switch {
	case value != "" && m.if_value != "": return base.text_clone(m.if_value, allocator)
	case value == "" && m.else_value != "": return base.text_clone(m.else_value, allocator)
	}
	return base.text_clone(value, allocator)
}

@(private = "file")
transform_replace :: proc(out: ^[dynamic]u16, m: ^Snippet_Marker, value: string16, captures: []regex.Capture) {
	for marker in m.children {
		if marker.kind == .Format_String {
			group: string16
			if i := int(marker.index); i < len(captures) && captures[i].start >= 0 do group = value[captures[i].start:captures[i].end]
			append(out, ..base.text_units(snippet_format_string_resolve(marker, group, context.temp_allocator)))
		} else {
			write_string(out, marker)
		}
	}
}

snippet_transform_resolve :: proc(m: ^Snippet_Marker, value: string16, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, allocator)
	r := &m.regexp
	r.matcher = get_matcher()
	flags := r.program.flags
	if .Global in flags do r.last_index = 0
	last := 0
	did_match := false
	for {
		if r.last_index > len(value) {
			r.last_index = 0
			break
		}
		match, status := regex.regex_exec(r, regex.input(value))
		if status != .Match do break
		did_match = true
		whole := match.captures[0]
		append(&out, ..base.text_units(value[last:whole.start]))
		transform_replace(&out, m, value, match.captures)
		last = whole.end
		if .Global not_in flags do break
		if whole.start == whole.end {
			width := 1
			if (.Unicode in flags || .Unicode_Sets in flags) && whole.end < len(value) do _, width = base.text_code_point_at(value, whole.end)
			r.last_index = whole.end + width
		}
	}
	append(&out, ..base.text_units(value[last:]))
	// when the regex didn't match and when the transform has
	// else branches, then run those
	if !did_match {
		for child in m.children do if child.kind == .Format_String && child.else_value != "" {
			clear(&out)
			transform_replace(&out, m, "", nil)
			break
		}
	}
	return base.text_finish(out)
}

snippet_variable_resolve :: proc(m: ^Snippet_Marker, resolver: Snippet_Variable_Resolver) -> bool {
	value, ok := resolver.resolve(resolver.data, m, m.allocator)
	if m.transform != nil {
		value = snippet_transform_resolve(m.transform, value if ok else "", m.allocator)
		ok = true
	}
	if !ok do return false
	m.children = make([dynamic]^Snippet_Marker, m.allocator)
	text := snippet_text_create(value, m.allocator)
	text.parent = m
	append(&m.children, text)
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// TextmateSnippet

// Visits markers in document order. The children of a marker are read when the next one is asked for.
Snippet_Walker :: struct {
	stack: [dynamic]^Snippet_Marker, // the next one is the last
	last:  ^Snippet_Marker,
}

// Uses the temp allocator. Walks the children of `m`, or also `m` itself.
snippet_walk :: proc(m: ^Snippet_Marker, include_self := false) -> Snippet_Walker {
	w := Snippet_Walker{stack = make([dynamic]^Snippet_Marker, context.temp_allocator)}
	if include_self do append(&w.stack, m)
	else do w.last = m
	return w
}

snippet_walk_next :: proc(w: ^Snippet_Walker) -> (^Snippet_Marker, bool) {
	if w.last != nil do #reverse for child in w.last.children do append(&w.stack, child)
	w.last = nil
	if len(w.stack) == 0 do return nil, false
	w.last = pop(&w.stack)
	return w.last, true
}

// All placeholders in document order, and the one with the highest index. Borrowed until the snippet changes.
snippet_placeholder_info :: proc(s: ^Textmate_Snippet) -> (all: []^Snippet_Marker, last: ^Snippet_Marker) {
	if !s.has_info {
		s.placeholders = make([dynamic]^Snippet_Marker, s.allocator)
		s.last = nil
		w := snippet_walk(s)
		for candidate in snippet_walk_next(&w) do if candidate.kind == .Placeholder {
			append(&s.placeholders, candidate)
			if s.last == nil || s.last.index < candidate.index do s.last = candidate
		}
		s.has_info = true
	}
	return s.placeholders[:], s.last
}

snippet_placeholders :: proc(s: ^Textmate_Snippet) -> []^Snippet_Marker {
	all, _ := snippet_placeholder_info(s)
	return all
}

// Where the marker starts in the text, -1 if it is not in the snippet.
snippet_offset :: proc(s: ^Textmate_Snippet, marker: ^Snippet_Marker) -> int {
	pos := 0
	w := snippet_walk(s)
	for candidate in snippet_walk_next(&w) {
		if candidate == marker do return pos
		pos += snippet_marker_len(candidate)
	}
	return -1
}

// With all descendants.
snippet_full_len :: proc(marker: ^Snippet_Marker) -> int {
	ret := 0
	w := snippet_walk(marker, true)
	for m in snippet_walk_next(&w) do ret += snippet_marker_len(m)
	return ret
}

// The innermost comes first.
snippet_enclosing_placeholders :: proc(placeholder: ^Snippet_Marker, allocator := context.allocator) -> []^Snippet_Marker {
	ret := make([dynamic]^Snippet_Marker, allocator)
	for parent := placeholder.parent; parent != nil; parent = parent.parent do if parent.kind == .Placeholder do append(&ret, parent)
	return ret[:]
}

snippet_resolve_variables :: proc(s: ^Textmate_Snippet, resolver: Snippet_Variable_Resolver) {
	w := snippet_walk(s)
	for candidate in snippet_walk_next(&w) do if candidate.kind == .Variable && snippet_variable_resolve(candidate, resolver) do s.has_info = false
}

// ---------------------------------------------------------------------------------------------------------------------
// SnippetParser

snippet_parser_escape :: proc(value: string16, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, len(value), allocator)
	write_escaped(&out, value, '$', '}', '\\')
	return base.text_finish(out)
}

// Takes a snippet and returns the insertable string, e.g return the snippet-string
// without any placeholder, tabstop, variables etc...
snippet_parser_as_insert_text :: proc(value: string16, allocator := context.allocator) -> string16 {
	return snippet_marker_to_string(snippet_parser_parse(value, allocator = context.temp_allocator), allocator)
}

snippet_parser_guess_needs_clipboard :: proc(template: string16) -> bool {
	return base.text_includes(template, string16("$CLIPBOARD")) || base.text_includes(template, string16("${CLIPBOARD"))
}

@(private = "file")
Parser :: struct {
	scanner:   Snippet_Scanner,
	token:     Snippet_Token,
	allocator: runtime.Allocator,
}

snippet_parser_parse :: proc(value: string16, insert_final_tabstop := false, enforce_final_tabstop := false, allocator := context.allocator) -> ^Textmate_Snippet {
	snippet := snippet_marker_create(.Snippet, allocator)
	snippet_parser_parse_fragment(value, snippet)
	snippet_parser_ensure_final_tabstop(snippet, enforce_final_tabstop, insert_final_tabstop)
	return snippet
}

// Appends to the snippet, with its allocator, and returns the new children. `value` is copied.
snippet_parser_parse_fragment :: proc(value: string16, snippet: ^Textmate_Snippet) -> []^Snippet_Marker {
	allocator := snippet.allocator
	offset := len(snippet.children)
	p := Parser{allocator = allocator}
	snippet_scanner_text(&p.scanner, base.text_clone(value, allocator))
	p.token = snippet_scanner_next(&p.scanner)
	for parse(&p, snippet) {}

	// fill in values for placeholders. the first placeholder of an index
	// that has a value defines the value for all placeholders with that index
	default_values := make(map[f64][]^Snippet_Marker, context.temp_allocator)
	incomplete := make([dynamic]^Snippet_Marker, context.temp_allocator)
	w := snippet_walk(snippet)
	for marker in snippet_walk_next(&w) do if marker.kind == .Placeholder {
		switch {
		case snippet_placeholder_is_final_tabstop(marker): default_values[0] = nil
		case marker.index not_in default_values && len(marker.children) > 0: default_values[marker.index] = marker.children[:]
		case: append(&incomplete, marker)
		}
	}

	fill_in :: proc(snippet, placeholder: ^Snippet_Marker, default_values: ^map[f64][]^Snippet_Marker, stack: ^map[f64]struct{}) {
		values := default_values[placeholder.index]
		if len(values) == 0 do return
		clone := snippet_placeholder_create(placeholder.index, snippet.allocator)
		clone.transform = placeholder.transform
		for child in values {
			new_child := snippet_marker_clone(child, snippet.allocator)
			snippet_marker_append_child(clone, new_child)

			// "recurse" on children that are again placeholders
			if new_child.kind == .Placeholder && new_child.index in default_values && new_child.index not_in stack {
				stack[new_child.index] = {}
				fill_in(snippet, new_child, default_values, stack)
				delete_key(stack, new_child.index)
			}
		}
		snippet_replace(snippet, placeholder, {clone})
	}

	stack := make(map[f64]struct{}, context.temp_allocator)
	for placeholder in incomplete do fill_in(snippet, placeholder, &default_values, &stack)

	return snippet.children[offset:]
}

snippet_parser_ensure_final_tabstop :: proc(snippet: ^Textmate_Snippet, enforce_final_tabstop, insert_final_tabstop: bool) {
	if enforce_final_tabstop || insert_final_tabstop && len(snippet_placeholders(snippet)) > 0 {
		for p in snippet_placeholders(snippet) do if p.index == 0 do return
		// the snippet uses placeholders but has no
		// final tabstop defined -> insert at the end
		snippet_marker_append_child(snippet, snippet_placeholder_create(0, snippet.allocator))
	}
}

@(private = "file")
accept :: proc(p: ^Parser, type: Snippet_Token_Type) -> bool {
	if p.token.type != type do return false
	p.token = snippet_scanner_next(&p.scanner)
	return true
}

// "" when the token has another type.
@(private = "file")
accept_text :: proc(p: ^Parser, type: Snippet_Token_Type) -> string16 {
	if p.token.type != type do return ""
	return accept_any(p)
}

// "" at the end.
@(private = "file")
accept_any :: proc(p: ^Parser) -> string16 {
	text := snippet_scanner_token_text(&p.scanner, p.token)
	p.token = snippet_scanner_next(&p.scanner)
	return text
}

@(private = "file")
back_to :: proc(p: ^Parser, token: Snippet_Token) -> bool {
	p.scanner.pos = token.pos + token.len
	p.token = token
	return false
}

@(private = "file")
until :: proc(p: ^Parser, type: Snippet_Token_Type) -> (value: string16, ok: bool) {
	start := p.token
	for p.token.type != type {
		if p.token.type == .EOF {
			return
		} else if p.token.type == .Backslash {
			next := snippet_scanner_next(&p.scanner)
			if next.type != .Dollar && next.type != .Curly_Close && next.type != .Backslash do return
		}
		p.token = snippet_scanner_next(&p.scanner)
	}
	raw := base.text_units(p.scanner.value[start.pos:p.token.pos])
	out := make([dynamic]u16, 0, len(raw), p.allocator)
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '\\' && i + 1 < len(raw) && (raw[i + 1] == '$' || raw[i + 1] == '}' || raw[i + 1] == '\\') do i += 1
		append(&out, raw[i])
	}
	p.token = snippet_scanner_next(&p.scanner)
	return base.text_finish(out), true
}

@(private = "file")
to_number :: proc(digits: string16) -> f64 {
	n: f64
	for c in base.text_units(digits) do n = n * 10 + f64(c - '0')
	return n
}

@(private = "file")
append_text :: proc(p: ^Parser, parent: ^Snippet_Marker, value: string16) {
	snippet_marker_append_child(parent, snippet_text_create(value, p.allocator))
}

@(private = "file")
parse :: proc(p: ^Parser, marker: ^Snippet_Marker) -> bool {
	return parse_escaped(p, marker) || parse_tabstop_or_variable_name(p, marker) || parse_complex_placeholder(p, marker) || parse_complex_variable(p, marker) || parse_anything(p, marker)
}

// \$, \\, \} -> just text
@(private = "file")
parse_escaped :: proc(p: ^Parser, marker: ^Snippet_Marker) -> bool {
	value := accept_text(p, .Backslash)
	if value == "" do return false
	// saw a backslash, append escaped token or that backslash
	#partial switch p.token.type {
	case .Dollar, .Curly_Close, .Backslash: value = accept_any(p)
	}
	append_text(p, marker, value)
	return true
}

// $foo -> variable, $1 -> tabstop
@(private = "file")
parse_tabstop_or_variable_name :: proc(p: ^Parser, parent: ^Snippet_Marker) -> bool {
	token := p.token
	if !accept(p, .Dollar) do return back_to(p, token)
	if name := accept_text(p, .Variable_Name); name != "" {
		snippet_marker_append_child(parent, snippet_variable_create(name, p.allocator))
		return true
	}
	if index := accept_text(p, .Int); index != "" {
		snippet_marker_append_child(parent, snippet_placeholder_create(to_number(index), p.allocator))
		return true
	}
	return back_to(p, token)
}

// The children of `${1:<children>}` and `${foo:<children>}`
@(private = "file")
parse_default_value :: proc(p: ^Parser, parent, marker: ^Snippet_Marker, name: string16) -> bool {
	for {
		// ...} -> done
		if accept(p, .Curly_Close) {
			snippet_marker_append_child(parent, marker)
			return true
		}
		if parse(p, marker) do continue

		// fallback
		append_text(p, parent, base.text_concat_utf16(p.allocator, "${", name, ":"))
		for child in marker.children do snippet_marker_append_child(parent, child)
		return true
	}
}

// ${1:<children>}, ${1} -> placeholder
@(private = "file")
parse_complex_placeholder :: proc(p: ^Parser, parent: ^Snippet_Marker) -> bool {
	token := p.token
	if !accept(p, .Dollar) || !accept(p, .Curly_Open) do return back_to(p, token)
	index := accept_text(p, .Int)
	if index == "" do return back_to(p, token)

	placeholder := snippet_placeholder_create(to_number(index), p.allocator)

	if accept(p, .Colon) {
		return parse_default_value(p, parent, placeholder, index)

	} else if placeholder.index > 0 && accept(p, .Pipe) {
		// ${1|one,two,three|}
		choice := snippet_marker_create(.Choice, p.allocator)
		for {
			if parse_choice_element(p, choice) {
				// opt, -> more
				if accept(p, .Comma) do continue

				if accept(p, .Pipe) {
					snippet_marker_append_child(placeholder, choice)
					if accept(p, .Curly_Close) {
						// ..|} -> done
						snippet_marker_append_child(parent, placeholder)
						return true
					}
				}
			}
			return back_to(p, token)
		}

	} else if accept(p, .Forwardslash) {
		// ${1/<regex>/<format>/<options>}
		if parse_transform(p, placeholder) {
			snippet_marker_append_child(parent, placeholder)
			return true
		}
		return back_to(p, token)

	} else if accept(p, .Curly_Close) {
		// ${1}
		snippet_marker_append_child(parent, placeholder)
		return true
	}
	// ${1 <- missing curly or colon
	return back_to(p, token)
}

@(private = "file")
parse_choice_element :: proc(p: ^Parser, parent: ^Snippet_Marker) -> bool {
	token := p.token
	values := make([dynamic]u16, p.allocator)
	for p.token.type != .Comma && p.token.type != .Pipe {
		value := accept_text(p, .Backslash)
		if value != "" {
			// \, \|, or \\
			#partial switch p.token.type {
			case .Comma, .Pipe, .Backslash: value = accept_any(p)
			}
		} else {
			value = accept_any(p)
		}
		if value == "" do return back_to(p, token) // EOF
		append(&values, ..base.text_units(value))
	}
	if len(values) == 0 do return back_to(p, token)
	append_text(p, parent, transmute(string16)values[:])
	return true
}

// ${foo:<children>}, ${foo} -> variable
@(private = "file")
parse_complex_variable :: proc(p: ^Parser, parent: ^Snippet_Marker) -> bool {
	token := p.token
	if !accept(p, .Dollar) || !accept(p, .Curly_Open) do return back_to(p, token)
	name := accept_text(p, .Variable_Name)
	if name == "" do return back_to(p, token)

	variable := snippet_variable_create(name, p.allocator)

	if accept(p, .Colon) {
		return parse_default_value(p, parent, variable, name)

	} else if accept(p, .Forwardslash) {
		// ${foo/<regex>/<format>/<options>}
		if parse_transform(p, variable) {
			snippet_marker_append_child(parent, variable)
			return true
		}
		return back_to(p, token)

	} else if accept(p, .Curly_Close) {
		// ${foo}
		snippet_marker_append_child(parent, variable)
		return true
	}
	// ${foo <- missing curly or colon
	return back_to(p, token)
}

// ...<regex>/<format>/<options>}
@(private = "file")
parse_transform :: proc(p: ^Parser, parent: ^Snippet_Marker) -> bool {
	transform := snippet_marker_create(.Transform, p.allocator)
	regex_value := make([dynamic]u16, context.temp_allocator)
	regex_options := make([dynamic]u16, context.temp_allocator)

	// (1) /regex
	for !accept(p, .Forwardslash) {
		if escaped := accept_text(p, .Backslash); escaped != "" {
			if p.token.type == .Forwardslash do escaped = accept_any(p)
			append(&regex_value, ..base.text_units(escaped))
			continue
		}
		if p.token.type == .EOF do return false
		append(&regex_value, ..base.text_units(accept_any(p)))
	}

	// (2) /format
	for !accept(p, .Forwardslash) {
		if escaped := accept_text(p, .Backslash); escaped != "" {
			if p.token.type == .Backslash || p.token.type == .Forwardslash do escaped = accept_any(p)
			append_text(p, transform, escaped)
			continue
		}
		if !parse_format_string(p, transform) && !parse_anything(p, transform) do return false
	}

	// (3) /option
	for !accept(p, .Curly_Close) {
		if p.token.type == .EOF do return false
		append(&regex_options, ..base.text_units(accept_any(p)))
	}

	flags, flags_err := regex.parse_flags(base.utf16_to_string(transmute(string16)regex_options[:], context.temp_allocator))
	if flags_err.kind != .None do return false
	program, err := regex.compile(transmute(string16)regex_value[:], flags, p.allocator)
	if err.kind != .None do return false // invalid regexp
	transform.regexp = {program = program}
	parent.transform = transform
	return true
}

@(private = "file")
parse_format_string :: proc(p: ^Parser, parent: ^Snippet_Marker) -> bool {
	token := p.token
	if !accept(p, .Dollar) do return false

	complex_ := accept(p, .Curly_Open)
	index_text := accept_text(p, .Int)
	if index_text == "" do return back_to(p, token)
	index := to_number(index_text)

	// $1, ${1}
	if !complex_ || accept(p, .Curly_Close) {
		snippet_marker_append_child(parent, format_string_create(index, "", "", "", p.allocator))
		return true
	}
	if !accept(p, .Colon) do return back_to(p, token)

	shorthand, if_value, else_value: string16
	ok: bool
	if accept(p, .Forwardslash) {
		// ${1:/upcase}
		shorthand = accept_text(p, .Variable_Name)
		ok = shorthand != "" && accept(p, .Curly_Close)
	} else if accept(p, .Plus) {
		// ${1:+<if>}
		if_value, _ = until(p, .Curly_Close)
		ok = if_value != ""
	} else if accept(p, .Dash) {
		// ${2:-<else>}
		else_value, _ = until(p, .Curly_Close)
		ok = else_value != ""
	} else if accept(p, .Question_Mark) {
		// ${2:?<if>:<else>}
		if_value, _ = until(p, .Colon)
		if if_value != "" {
			else_value, _ = until(p, .Curly_Close)
			ok = else_value != ""
		}
	} else {
		// ${1:<else>}
		else_value, _ = until(p, .Curly_Close)
		ok = else_value != ""
	}
	if !ok do return back_to(p, token)
	snippet_marker_append_child(parent, format_string_create(index, shorthand, if_value, else_value, p.allocator))
	return true
}

@(private = "file")
parse_anything :: proc(p: ^Parser, marker: ^Snippet_Marker) -> bool {
	if p.token.type == .EOF do return false
	append_text(p, marker, accept_any(p))
	return true
}

@(private)
snippet_parser_shutdown :: proc() {
	for &program in patterns {
		if program != nil do regex.program_destroy(program)
		program = nil
	}
	if matcher.allocator.procedure != nil do regex.matcher_destroy(&matcher)
	matcher = {}
}
