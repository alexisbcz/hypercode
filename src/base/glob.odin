// Ported from vscode/src/vs/base/common/glob.ts (MIT)
//
// Simplified glob matching. Supports a subset of glob patterns:
// * `*` to match zero or more characters in a path segment
// * `?` to match on one character in a path segment
// * `**` to match any number of path segments, including none
// * `{}` to group conditions (e.g. *.{ts,js} matches all TypeScript and JavaScript files)
// * `[]` to declare a range of characters to match in a path segment (e.g., `example.[0-9]`)
// * `[!...]` to negate a range of characters to match in a path segment
//
// Upstream turns non-trivial patterns into JS regular expressions. The same expression source is built here, because its
// length limit and its syntax errors are observable, but a small automaton matches it in linear time. It works on
// UTF-16 units like the JS expression: `?` matches half of a surrogate pair.
package base

import "base:runtime"
import "core:strings"

Relative_Pattern :: struct {
	base:    string, // paths are matched relative to this path
	pattern: string, // e.g. `*.{ts,js}`
}

// The pattern counts only if a sibling exists whose name is `when`, in which `$(basename)` stands for the file name
// without extension.
Glob_Sibling_Clause :: struct {
	when_: string,
}

Glob_Expression_Entry :: struct {
	pattern: string,
	value:   union {
		bool,
		Glob_Sibling_Clause,
	}, // false or nil disables the pattern
}

// In upstream's key order.
Glob_Expression :: []Glob_Expression_Entry

Glob_Options :: struct {
	// Simplify patterns for use as exclusion filters during tree traversal to skip entire subtrees.
	trim_for_exclusions: bool,
	// Whether matching is case insensitive. nil matches case sensitively, except for the base of relative patterns,
	// which ignores case on all systems but Linux.
	ignore_case:         Maybe(bool),
}

Glob_Has_Sibling :: struct {
	data: rawptr,
	call: proc(data: rawptr, name: string) -> bool,
}

// Free with parsed_pattern_destroy. The zero value matches nothing (upstream's FALSE).
Parsed_Pattern :: struct {
	node:     ^Glob_Node,
	relative: Maybe(Glob_Relative),
}

// Free with parsed_expression_destroy. The zero value matches nothing (upstream's NULL).
Parsed_Expression :: struct {
	entries:   []Glob_Expression_Node, // in upstream's evaluation order; owned
	allocator: runtime.Allocator,
}

@(private)
Glob_Relative :: struct {
	base:        string, // owned
	ignore_case: bool,
}

@(private)
Glob_Expression_Node :: struct {
	node:    ^Glob_Node,
	pattern: string, // owned; the key as written, reported by sibling patterns
	when_:   string, // owned
	sibling: bool,
}

@(private)
Glob_Kind :: enum u8 {
	Ends_With, // **/*.txt
	Basename, // **/some.txt
	Any_Of, // {**/*.txt,**/*.png}
	Path_Ends, // **/something/else
	Path_Equals, // something/else
	Literal, // no glob characters, or one brace group of literals
	Reg_Exp,
}

// Immutable after creation. Shared between the cache and all parsed patterns.
@(private)
Glob_Node :: struct {
	refs:        int,
	kind:        Glob_Kind,
	pattern:     string, // what a match reports
	ignore_case: bool,
	targets:     []string,
	children:    []^Glob_Node,
	program:     []Glob_Instruction,
	classes:     []Glob_Class,
}

@(private = "file")
GLOBSTAR :: "**"
@(private = "file")
MAX_REGEX_LENGTH :: 8192
@(private = "file")
MAX_CACHED_PATTERNS :: 10000

@(private = "file")
cache: map[string]^Glob_Node // holds one reference each

@(private = "file")
node_release :: proc(node: ^Glob_Node) {
	if node == nil do return
	node.refs -= 1
	if node.refs > 0 do return
	context.allocator = runtime.heap_allocator()
	for t in node.targets do delete(t)
	delete(node.targets)
	for c in node.children do node_release(c)
	delete(node.children)
	delete(node.program)
	for c in node.classes do delete(c.ranges)
	delete(node.classes)
	delete(node.pattern)
	free(node)
}

//#region Trivial patterns

@(private = "file")
is_name_byte :: proc(c: u8) -> bool {return text_is_word_char(u32(c)) || c == '.' || c == '-'}

// Skips `[\w\.-]+`; returns `from` if nothing matches.
@(private = "file")
skip_name :: proc(s: string, from: int) -> int {
	i := from
	for i < len(s) && is_name_byte(s[i]) do i += 1
	return i
}

// `[\w\.-]+(\/[\w\.-]+)*\/?` up to the end; returns the part without the trailing slash.
@(private = "file")
match_names :: proc(s: string) -> (names: string, ok: bool) {
	i := 0
	for {
		end := skip_name(s, i)
		if end == i do return "", false
		if end == len(s) do return s, true
		if s[end] != '/' do return "", false
		if end + 1 == len(s) do return s[:end], true
		i = end + 1
	}
}

// {**/*.something,**/*.else} or {**/package.json,**/project.json}, for exclusions with optional trailing /**
@(private = "file")
match_simple_group :: proc(s: string, trim_for_exclusions: bool) -> bool {
	if len(s) < 2 || s[0] != '{' do return false
	i := 1
	for {
		if !text_starts_with(s, "**/", i) do return false
		i += 3
		if i < len(s) && s[i] == '*' do i += 1
		end := skip_name(s, i)
		if end == i || end == len(s) do return false
		i = end
		if s[i] == '/' {
			i += 1
			if trim_for_exclusions && text_starts_with(s, GLOBSTAR, i) do i += 2
			if i == len(s) do return false
		}
		if s[i] == '}' do return i == len(s) - 1
		if s[i] != ',' do return false
		i += 1
	}
}

@(private = "file")
has_metacharacters :: proc(s: string) -> bool {return strings.index_any(s, "*?{}[]") >= 0}

// Splits outside of braces and brackets. The segments borrow from `pattern`; an empty last segment is dropped.
@(private = "file")
split_glob_aware :: proc(pattern: $S, split_char: u8) -> []S {
	segments := make([dynamic]S, 0, 8, context.temp_allocator)
	in_braces, in_brackets := false, false
	start := 0
	for i in 0 ..< len(pattern) {
		switch pattern[i] {
		case '{': in_braces = true
		case '}': in_braces = false
		case '[': in_brackets = true
		case ']': in_brackets = false
		case:
			if u32(pattern[i]) == u32(split_char) && !in_braces && !in_brackets {
				append(&segments, pattern[start:i])
				start = i + 1
			}
		}
	}
	if start < len(pattern) do append(&segments, pattern[start:])
	return segments[:]
}

@(private = "file")
node_create :: proc(kind: Glob_Kind, pattern: string, ignore_case: bool, targets: ..string) -> ^Glob_Node {
	context.allocator = runtime.heap_allocator()
	node := new(Glob_Node)
	node^ = {refs = 1, kind = kind, pattern = strings.clone(pattern), ignore_case = ignore_case}
	node.targets = make([]string, len(targets))
	for t, i in targets do node.targets[i] = strings.clone(t)
	return node
}

// Returns a new reference, or nil for a pattern that never matches. `cache_key` differs from "" for expression keys.
@(private = "file")
parse_pattern :: proc(raw_pattern: string, options: Glob_Options, cache_key := "", has_cache_key := false) -> ^Glob_Node {
	if raw_pattern == "" do return nil
	pattern := text_trim(raw_pattern)
	ignore_case := options.ignore_case.? or_else false

	key := ""
	if len(pattern) <= MAX_REGEX_LENGTH && len(cache_key) <= MAX_REGEX_LENGTH {
		key = strings.concatenate(
			{
				"custom:" if has_cache_key else "default:",
				cache_key if has_cache_key else pattern,
				"_t" if options.trim_for_exclusions else "_f",
				"_t" if ignore_case else "_f",
			},
			context.temp_allocator,
		)
		if cached, ok := cache[key]; ok {
			cached.refs += 1
			return cached
		}
	}

	node := create_pattern(pattern, options, ignore_case)
	if node != nil && key != "" {
		context.allocator = runtime.heap_allocator()
		if cache == nil do cache = make(map[string]^Glob_Node)
		if len(cache) >= MAX_CACHED_PATTERNS {
			// Upstream evicts the least recently used pattern; nobody can observe the difference.
			for k, v in cache {
				node_release(v)
				delete(k)
			}
			clear(&cache)
		}
		node.refs += 1
		cache[strings.clone(key)] = node
	}
	return node
}

@(private = "file")
create_pattern :: proc(pattern: string, options: Glob_Options, ignore_case: bool) -> ^Glob_Node {
	// Check for Trivials
	if text_starts_with(pattern, "**/*.") && len(pattern) > 5 && skip_name(pattern, 5) == len(pattern) {
		return node_create(.Ends_With, pattern, ignore_case, pattern[4:])
	}
	trimmed := pattern
	// dropping **, tailing / is dropped later
	if options.trim_for_exclusions && text_ends_with(pattern, "/**") do trimmed = pattern[:len(pattern) - 2]

	if text_starts_with(trimmed, "**/") {
		if names, ok := match_names(trimmed[3:]); ok && strings.index_byte(names, '/') < 0 {
			return node_create(.Basename, pattern, ignore_case, names)
		}
	}
	if match_simple_group(pattern, options.trim_for_exclusions) do return create_any_of(pattern, options, ignore_case)
	if text_starts_with(trimmed, "**/") {
		if names, ok := match_names(trimmed[3:]); ok do return node_create(.Path_Ends, pattern, ignore_case, names)
	}
	if names, ok := match_names(trimmed); ok do return node_create(.Path_Equals, pattern, ignore_case, names)

	without_slash :: proc(s: string) -> string {return s[:len(s) - 1] if text_ends_with(s, "/") else s}
	if !has_metacharacters(pattern) do return node_create(.Literal, pattern, ignore_case, without_slash(pattern))
	if len(pattern) >= 2 && pattern[0] == '{' && pattern[len(pattern) - 1] == '}' && !has_metacharacters(pattern[1:len(pattern) - 1]) {
		choices := split_glob_aware(pattern[1:len(pattern) - 1], ',')
		if len(choices) == 0 do return node_create(.Literal, pattern, ignore_case, "")
		for &c in choices do c = without_slash(c)
		return node_create(.Literal, pattern, ignore_case, ..choices)
	}
	return create_reg_exp_node(pattern, ignore_case)
}

@(private = "file")
create_any_of :: proc(pattern: string, options: Glob_Options, ignore_case: bool) -> ^Glob_Node {
	children := make([dynamic]^Glob_Node, 0, 8, runtime.heap_allocator())
	for part in strings.split(pattern[1:len(pattern) - 1], ",", context.temp_allocator) {
		if child := parse_pattern(part, options); child != nil do append(&children, child)
	}
	if len(children) < 2 {
		// A single pattern reports itself, not the group
		child := children[0] if len(children) == 1 else nil
		delete(children)
		return child
	}
	node := node_create(.Any_Of, pattern, ignore_case)
	node.children = children[:]
	return node
}

//#endregion

//#region Regular expression

@(private = "file")
append_ascii :: proc(out: ^[dynamic]u16, s: string) {for c in transmute([]u8)s do append(out, u16(c))}

@(private = "file")
PATH_REGEX :: `[/\\]` // any slash or backslash
@(private = "file")
NO_PATH_REGEX :: `[^/\\]` // any non-slash and non-backslash

// Builds the source of the JS regular expression. Fails if it gets longer than `max_length`. Temporary memory.
@(private = "file")
parse_reg_exp :: proc(pattern: string16, max_length: int) -> (reg_ex: []u16, ok: bool) {
	if len(pattern) == 0 do return nil, true
	out := make([dynamic]u16, 0, 2 * len(pattern) + 16, context.temp_allocator)
	globstar := string16(GLOBSTAR)

	// Split up into segments for each slash found
	segments := split_glob_aware(pattern, '/')

	// Special case where we only have globstars
	only_globstars := true
	for s in segments do if s != globstar do only_globstars = false
	if only_globstars {
		append_ascii(&out, ".*")
		return out[:], true
	}

	append_escaped :: proc(out: ^[dynamic]u16, c: u16) {
		switch c {
		case '\\', '{', '}', '*', '+', '?', '|', '^', '$', '.', '[', ']', '(', ')': append(out, '\\')
		}
		append(out, c)
	}

	// Build regex over segments
	previous_segment_was_globstar := false
	for segment, index in segments {
		is_last := index == len(segments) - 1
		if segment == globstar {
			// if we have more than one globstar after another, just ignore it
			if previous_segment_was_globstar do continue
			// (Path Sep OR Path Val followed by Path Sep) 0-many times, except when it's the last pattern in which case
			// it also matches (Path Sep followed by Path Val)
			append_ascii(&out, "(?:" + PATH_REGEX + "|" + NO_PATH_REGEX + "+" + PATH_REGEX)
			if is_last do append_ascii(&out, "|" + PATH_REGEX + NO_PATH_REGEX + "+")
			append_ascii(&out, ")*?")
		} else {
			in_braces := false
			brace_start := 0
			in_brackets := false
			bracket_val := make([dynamic]u16, 0, 16, context.temp_allocator)
			previous_char_was_star := false

			for i in 0 ..< len(segment) {
				char := segment[i]
				// Support brace expansion
				if char != '}' && in_braces do continue

				// Support brackets: ] is literally only allowed as first character in brackets to match it
				if in_brackets && (char != ']' || len(bracket_val) == 0) {
					switch {
					case char == '-': append(&bracket_val, char) // range operator
					case (char == '^' || char == '!') && len(bracket_val) == 0: append(&bracket_val, '^') // negation
					case char == '/': // glob split matching is not allowed within character ranges
					case: append_escaped(&bracket_val, char)
					}
					continue
				}

				if char == '*' {
					if !previous_char_was_star {
						append_ascii(&out, NO_PATH_REGEX + "*?")
						previous_char_was_star = true
						if len(out) > max_length do return nil, false
					}
					continue
				}
				previous_char_was_star = false

				switch char {
				case '{':
					in_braces = true
					brace_start = i + 1
					continue
				case '[':
					in_brackets = true
					continue
				case '}':
					brace_val := segment[brace_start:i] if in_braces else segment[:0]
					choices := split_glob_aware(brace_val, ',')
					// Converts {foo,bar} => (?:foo|bar)
					remaining := max_length - len(out) - 4
					if remaining < 0 do return nil, false
					append_ascii(&out, "(?:")
					for choice, k in choices {
						if k > 0 {
							remaining -= 1
							if remaining < 0 do return nil, false
							append(&out, '|')
						}
						choice_reg_exp := parse_reg_exp(choice, remaining) or_return
						append(&out, ..choice_reg_exp)
						remaining -= len(choice_reg_exp)
					}
					append(&out, ')')
					in_braces = false
				case ']':
					append(&out, '[')
					append(&out, ..bracket_val[:])
					append(&out, ']')
					in_brackets = false
					clear(&bracket_val)
				case '?':
					append_ascii(&out, NO_PATH_REGEX)
				case:
					append_escaped(&out, char)
				}
				if len(out) > max_length do return nil, false
			}

			// Tail: Add the slash we had split on if there is more to come and the remaining pattern is not a globstar.
			// For example if pattern: some/**/*.js we want the "/" after some to be included in the RegEx to prevent a
			// folder called "something" to match as well.
			if !is_last && (segments[index + 1] != globstar || index + 2 < len(segments)) do append_ascii(&out, PATH_REGEX)
		}
		if len(out) > max_length do return nil, false
		previous_segment_was_globstar = segment == globstar
	}
	return out[:], true
}

@(private)
Glob_Op :: enum u8 {
	Char, // arg: the unit
	Class, // arg: index of the class
	Any, // `.`: anything but a line terminator
	Split, // continue at both `arg` and the next instruction
	Jump, // continue at `arg`
	Match,
}

@(private)
Glob_Instruction :: struct {
	op:  Glob_Op,
	arg: i32,
}

@(private)
Glob_Class :: struct {
	negated: bool,
	ranges:  [][2]u16,
}

@(private = "file")
Compiler :: struct {
	source:  []u16,
	pos:     int,
	program: [dynamic]Glob_Instruction,
	classes: [dynamic]Glob_Class,
}

// Compiles the subset of the JS syntax that parse_reg_exp produces. Fails where `new RegExp` throws.
@(private = "file")
compile_alternatives :: proc(c: ^Compiler) -> bool {
	jumps := make([dynamic]int, 0, 8, context.temp_allocator)
	for {
		split := len(c.program)
		append(&c.program, Glob_Instruction{.Split, 0})
		for c.pos < len(c.source) && c.source[c.pos] != '|' && c.source[c.pos] != ')' do compile_term(c) or_return
		if c.pos >= len(c.source) || c.source[c.pos] == ')' {
			// The last alternative has nothing to fall back to
			c.program[split] = {.Jump, i32(split + 1)}
			break
		}
		c.pos += 1
		append(&jumps, len(c.program))
		append(&c.program, Glob_Instruction{.Jump, 0})
		c.program[split].arg = i32(len(c.program))
	}
	for j in jumps do c.program[j].arg = i32(len(c.program))
	return true
}

@(private = "file")
compile_term :: proc(c: ^Compiler) -> bool {
	start := len(c.program)
	unit := c.source[c.pos]
	c.pos += 1
	switch unit {
	case '(':
		// A star before the group needs room for its Split
		append(&c.program, Glob_Instruction{.Jump, i32(start + 1)})
		c.pos += 2 // ?:
		compile_alternatives(c) or_return
		c.pos += 1 // )
	case '[':
		append(&c.program, Glob_Instruction{.Jump, i32(start + 1)})
		compile_class(c) or_return
	case '.':
		append(&c.program, Glob_Instruction{.Jump, i32(start + 1)}, Glob_Instruction{.Any, 0})
	case '\\':
		append(&c.program, Glob_Instruction{.Char, i32(c.source[c.pos])})
		c.pos += 1
		return true
	case:
		append(&c.program, Glob_Instruction{.Char, i32(unit)})
		return true
	}
	if c.pos >= len(c.source) do return true
	switch c.source[c.pos] {
	case '+':
		c.pos += 1
		append(&c.program, Glob_Instruction{.Split, i32(start + 1)})
	case '*':
		// Whether the star is greedy does not matter for a yes or no answer
		c.pos += 1
		if c.pos < len(c.source) && c.source[c.pos] == '?' do c.pos += 1
		append(&c.program, Glob_Instruction{.Jump, i32(start)})
		c.program[start] = {.Split, i32(len(c.program))}
	}
	return true
}

@(private = "file")
compile_class :: proc(c: ^Compiler) -> bool {
	class: Glob_Class
	if c.source[c.pos] == '^' {
		class.negated = true
		c.pos += 1
	}
	ranges := make([dynamic][2]u16, 0, 4, c.classes.allocator)
	defer {
		class.ranges = ranges[:]
		append(&c.classes, class) // also on failure, so that the caller frees it
	}
	next_atom :: proc(c: ^Compiler) -> u16 {
		if c.source[c.pos] == '\\' do c.pos += 1
		c.pos += 1
		return c.source[c.pos - 1]
	}
	for c.source[c.pos] != ']' {
		lo := next_atom(c)
		hi := lo
		if c.source[c.pos] == '-' && c.source[c.pos + 1] != ']' {
			c.pos += 1
			hi = next_atom(c)
			if lo > hi do return false // Range out of order in character class
		}
		append(&ranges, [2]u16{lo, hi})
	}
	c.pos += 1
	append(&c.program, Glob_Instruction{.Class, i32(len(c.classes))})
	return true
}

@(private = "file")
create_reg_exp_node :: proc(pattern: string, ignore_case: bool) -> ^Glob_Node {
	units := string_to_utf16(pattern, context.temp_allocator)
	if len(units) > MAX_REGEX_LENGTH do return nil
	source, ok := parse_reg_exp(units, MAX_REGEX_LENGTH)
	if !ok do return nil

	heap := runtime.heap_allocator()
	c := Compiler {
		source  = source,
		program = make([dynamic]Glob_Instruction, 0, len(source), heap),
		classes = make([dynamic]Glob_Class, 0, 8, heap),
	}
	ok = compile_alternatives(&c)
	append(&c.program, Glob_Instruction{.Match, 0})
	node := node_create(.Reg_Exp, pattern, ignore_case)
	node.program = c.program[:]
	node.classes = c.classes[:]
	if !ok {
		node_release(node)
		return nil
	}
	return node
}

// The `Canonicalize` operation of JS regular expressions without the `u` flag.
@(private)
js_canonicalize_unit :: proc(code: u32) -> u32 {
	if code < 128 do return code - 32 if code >= 'a' && code <= 'z' else code
	if code >= 0x10000 do return code
	upper, n := unicode_case_map(code, true)
	return code if n != 1 || upper[0] < 128 || upper[0] >= 0x10000 else upper[0]
}

@(private = "file")
class_matches :: proc(class: ^Glob_Class, unit: u16, ignore_case: bool) -> bool {
	in_ranges :: proc(class: ^Glob_Class, unit: u32) -> bool {
		for r in class.ranges do if unit >= u32(r[0]) && unit <= u32(r[1]) do return true
		return false
	}
	found := in_ranges(class, u32(unit))
	if !found && ignore_case {
		// Some member of the class must have the same canonical form
		canonical := js_canonicalize_unit(u32(unit))
		found = in_ranges(class, canonical) && js_canonicalize_unit(canonical) == canonical
		if canonical < 128 {
			if !found && canonical >= 'A' && canonical <= 'Z' do found = in_ranges(class, canonical + 32)
		} else if !found {
			for row in UNICODE_UPPER_SINGLE do if row[1] == canonical && in_ranges(class, row[0]) {
				found = true
				break
			}
		}
	}
	return found != class.negated
}

@(private = "file")
reg_exp_matches :: proc(node: ^Glob_Node, path: string) -> bool {
	text := string_to_utf16(path, context.temp_allocator)
	program := node.program
	State_Set :: struct {
		items: [dynamic]i32,
		seen:  []int, // step in which the instruction was added
	}
	add :: proc(set: ^State_Set, stack: ^[dynamic]i32, program: []Glob_Instruction, first: i32, step: int) {
		append(stack, first)
		for len(stack) > 0 {
			pc := pop(stack)
			if set.seen[pc] == step do continue
			set.seen[pc] = step
			#partial switch program[pc].op {
			case .Jump:
				append(stack, program[pc].arg)
			case .Split:
				append(stack, program[pc].arg, pc + 1)
			case:
				append(&set.items, pc)
			}
		}
	}
	current, next: State_Set
	current = {make([dynamic]i32, 0, 64, context.temp_allocator), make([]int, len(program), context.temp_allocator)}
	next = {make([dynamic]i32, 0, 64, context.temp_allocator), make([]int, len(program), context.temp_allocator)}
	stack := make([dynamic]i32, 0, 64, context.temp_allocator)

	add(&current, &stack, program, 0, 1)
	for i in 0 ..< len(text) {
		unit := text[i]
		clear(&next.items)
		for pc in current.items {
			hit := false
			#partial switch program[pc].op {
			case .Char:
				hit = i32(unit) == program[pc].arg
				if !hit && node.ignore_case {
					hit = js_canonicalize_unit(u32(unit)) == js_canonicalize_unit(u32(program[pc].arg))
				}
			case .Class:
				hit = class_matches(&node.classes[program[pc].arg], unit, node.ignore_case)
			case .Any:
				hit = unit != '\n' && unit != '\r' && unit != 0x2028 && unit != 0x2029
			}
			if hit do add(&next, &stack, program, pc + 1, i + 2)
		}
		if len(next.items) == 0 do return false
		current, next = next, current
	}
	for pc in current.items do if program[pc].op == .Match do return true
	return false
}

//#endregion

//#region Matching

// A slash in the target also matches a backslash of the path.
@(private = "file")
matches_literal :: proc(target, path: string, ignore_case: bool) -> bool {
	i, k := 0, 0
	for i < len(target) && k < len(path) {
		a, wa := text_code_point_at(target, i)
		b, wb := text_code_point_at(path, k)
		i += wa
		k += wb
		if a == b || (a == '/' && b == '\\') do continue
		if !ignore_case || js_canonicalize_unit(a) != js_canonicalize_unit(b) do return false
	}
	return i == len(target) && k == len(path)
}

@(private = "file")
is_separator_byte :: proc(c: u8) -> bool {return c == '/' || c == '\\'}

@(private = "file")
node_matches :: proc(node: ^Glob_Node, path, basename: string) -> bool {
	equal :: proc(node: ^Glob_Node, a, b: string) -> bool {return strings_equals(a, b, node.ignore_case)}

	switch node.kind {
	case .Ends_With:
		if node.ignore_case do return ends_with_ignore_case(path, node.targets[0])
		return text_ends_with(path, node.targets[0])
	case .Basename:
		name := basename
		if name == "" {
			i := len(path)
			for i > 0 && !is_separator_byte(path[i - 1]) do i -= 1
			name = path[i:]
		}
		return equal(node, name, node.targets[0])
	case .Any_Of:
		for child in node.children do if node_matches(child, path, basename) do return true
		return false
	case .Path_Ends, .Path_Equals:
		matches :: proc(node: ^Glob_Node, path, target, separator: string) -> bool {
			if equal(node, path, target) do return true
			if node.kind == .Path_Equals do return false
			end := strings.concatenate({separator, target}, context.temp_allocator)
			return ends_with_ignore_case(path, end) if node.ignore_case else text_ends_with(path, end)
		}
		target := node.targets[0]
		when PATH_SEP != POSIX_SEP {
			native := text_replace_byte(target, '/', PATH_SEP[0], context.temp_allocator)
			if matches(node, path, native, PATH_SEP) do return true
		}
		return matches(node, path, target, POSIX_SEP)
	case .Literal:
		for target in node.targets do if matches_literal(target, path, node.ignore_case) do return true
		return false
	case .Reg_Exp:
		return reg_exp_matches(node, path)
	}
	return false
}

// `basename` is the last segment of `path` if the caller already knows it.
parsed_pattern_matches :: proc(p: Parsed_Pattern, path: string, basename := "") -> bool {
	if p.node == nil do return false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	rest := path
	if relative, ok := p.relative.?; ok {
		// skip glob matching if `base` is not a parent of `path`
		if !extpath_is_equal_or_parent(path, relative.base, relative.ignore_case) do return false
		// `base` might end in a path separator (https://github.com/microsoft/vscode/issues/162498)
		end, _ := utf8_offset_forward(path, utf16_length(relative.base))
		rest = ltrim(path[end:], PATH_SEP)
	}
	return node_matches(p.node, rest, basename)
}

// The matching pattern, borrowed from `e`.
parsed_expression_match :: proc(
	e: Parsed_Expression,
	path: string,
	basename := "",
	has_sibling := Glob_Has_Sibling{},
) -> (
	pattern: string,
	ok: bool,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	base := basename
	name := ""
	for entry in e.entries {
		if entry.sibling {
			if has_sibling.call == nil do continue
			if base == "" do base = path_basename(path)
			if name == "" do name = base[:max(0, len(base) - len(path_extname(path)))]
		}
		if !node_matches(entry.node, path, base) do continue
		if !entry.sibling do return entry.node.pattern, true
		clause, _ := strings.replace(entry.when_, "$(basename)", name, 1, context.temp_allocator)
		if has_sibling.call(has_sibling.data, clause) do return entry.pattern, true
	}
	return
}

//#endregion

// Always succeeds; an invalid pattern matches nothing.
glob_parse_pattern :: proc(pattern: string, options: Glob_Options = {}) -> Parsed_Pattern {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return {node = parse_pattern(pattern, options)}
}

glob_parse_relative_pattern :: proc(pattern: Relative_Pattern, options: Glob_Options = {}) -> Parsed_Pattern {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	result := Parsed_Pattern{node = parse_pattern(pattern.pattern, options)}
	if result.node != nil {
		result.relative = Glob_Relative {
			base        = strings.clone(pattern.base, runtime.heap_allocator()),
			ignore_case = options.ignore_case.? or_else (ODIN_OS != .Linux),
		}
	}
	return result
}

glob_parse_expression :: proc(
	expression: Glob_Expression,
	options: Glob_Options = {},
	allocator := context.allocator,
) -> Parsed_Expression {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	is_basename :: proc(e: Glob_Expression_Node) -> bool {
		if e.sibling do return false
		if e.node.kind == .Basename do return true
		if e.node.kind != .Any_Of do return false
		for child in e.node.children do if child.kind != .Basename do return false
		return true
	}

	nodes := make([dynamic]Glob_Expression_Node, 0, len(expression), context.temp_allocator)
	basename_count := 0
	for entry in expression {
		enabled, is_bool := entry.value.(bool)
		if entry.value == nil || (is_bool && !enabled) do continue
		node := parse_pattern(entry.pattern, options, entry.pattern, true)
		if node == nil do continue
		e := Glob_Expression_Node{node = node}
		if clause, ok := entry.value.(Glob_Sibling_Clause); ok {
			e.sibling = true
			e.pattern = strings.clone(entry.pattern, allocator)
			e.when_ = strings.clone(clause.when_, allocator)
		}
		append(&nodes, e)
		if is_basename(e) do basename_count += 1
	}

	// Upstream aggregates two or more basename patterns into one matcher, which it tries after all others.
	result := make([dynamic]Glob_Expression_Node, 0, len(nodes), allocator)
	aggregate := basename_count >= 2
	for e in nodes do if !aggregate || !is_basename(e) do append(&result, e)
	if aggregate do for e in nodes do if is_basename(e) do append(&result, e)
	return {result[:], allocator}
}

glob_parse :: proc {
	glob_parse_pattern,
	glob_parse_relative_pattern,
	glob_parse_expression,
}

parsed_pattern_destroy :: proc(p: ^Parsed_Pattern) {
	node_release(p.node)
	if relative, ok := p.relative.?; ok do delete(relative.base, runtime.heap_allocator())
	p^ = {}
}

parsed_expression_destroy :: proc(e: ^Parsed_Expression) {
	for entry in e.entries {
		node_release(entry.node)
		if entry.sibling {
			delete(entry.pattern, e.allocator)
			delete(entry.when_, e.allocator)
		}
	}
	delete(e.entries, e.allocator)
	e^ = {}
}

glob_match_pattern :: proc(pattern, path: string, options: Glob_Options = {}) -> bool {
	parsed := glob_parse_pattern(pattern, options)
	defer parsed_pattern_destroy(&parsed)
	return parsed_pattern_matches(parsed, path)
}
glob_match_relative_pattern :: proc(pattern: Relative_Pattern, path: string, options: Glob_Options = {}) -> bool {
	parsed := glob_parse_relative_pattern(pattern, options)
	defer parsed_pattern_destroy(&parsed)
	return parsed_pattern_matches(parsed, path)
}
glob_match_expression :: proc(expression: Glob_Expression, path: string, options: Glob_Options = {}) -> bool {
	parsed := glob_parse_expression(expression, options)
	defer parsed_expression_destroy(&parsed)
	_, ok := parsed_expression_match(parsed, path)
	return ok
}
// Parses and matches once. Simple patterns are cached, so repeated calls are cheap.
glob_match :: proc {
	glob_match_pattern,
	glob_match_relative_pattern,
	glob_match_expression,
}
