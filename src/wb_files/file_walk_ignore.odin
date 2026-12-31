// Written for Hypercode; behaviour follows git's gitignore(5) and vscode/src/vs/workbench/services/search/common/ignoreFile.ts (MIT)
// The rules of .gitignore and .ignore files. A parsed file is immutable and can be used on any thread.
package wb_files

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

Ignore_Verdict :: enum u8 {
	None, // no rule says anything
	Ignored,
	Included, // by a rule with "!"
}

@(private = "file")
Op_Kind :: enum u8 {
	Literal,
	Any_Char, // ?
	Star, // *: anything within a segment
	Class,
	Any_Dirs, // "**/": no or some whole segments
	Rest, // "**" at the end: something, whatever it is
}

@(private = "file")
Op :: struct {
	kind:  Op_Kind,
	char:  rune, // of a literal, folded
	class: int,
}

@(private = "file")
Class :: struct {
	negated: bool,
	ranges:  [][2]rune,
}

@(private = "file")
Match_Kind :: enum u8 {
	General,
	Exact, // the whole text
	Suffix, // "*" + text
	Prefix, // text + "*"
}

@(private = "file")
Rule :: struct {
	negated:   bool,
	dir_only:  bool,
	anchored:  bool, // compares the path from the folder of the file, else only the name
	kind:      Match_Kind,
	text:      string, // of the simple kinds, folded
	ops:       []Op,
	classes:   []Class,
}

// Owned by whoever parsed it.
Ignore_File :: struct {
	rules:       []Rule, // the last one that matches wins
	ignore_case: bool,
	arena:       runtime.Arena,
}

// Lines as git reads them. Never fails: a pattern that makes no sense matches nothing.
ignore_file_parse :: proc(contents: string, ignore_case: bool) -> ^Ignore_File {
	f := new(Ignore_File, runtime.heap_allocator())
	f.ignore_case = ignore_case
	f.arena.backing_allocator = runtime.heap_allocator()
	allocator := runtime.arena_allocator(&f.arena)
	rules := make([dynamic]Rule, allocator)
	rest := strings.trim_prefix(contents, "\uFEFF")
	for line in strings.split_lines_iterator(&rest) {
		if rule, ok := parse_rule(line, ignore_case, allocator); ok do append(&rules, rule)
	}
	f.rules = rules[:]
	return f
}

ignore_file_destroy :: proc(f: ^Ignore_File) {
	if f == nil do return
	runtime.arena_destroy(&f.arena)
	free(f, runtime.heap_allocator())
}

// `path` is relative to the folder of the file, with "/" and without one at its ends. The caller has checked the parent folders: what is
// inside of an ignored folder is ignored whatever the rules say about it.
ignore_file_match :: proc(f: ^Ignore_File, path: string, is_directory: bool) -> Ignore_Verdict {
	name := path[strings.last_index_byte(path, '/') + 1:]
	#reverse for &rule in f.rules {
		if rule.dir_only && !is_directory do continue
		if rule_matches(&rule, path if rule.anchored else name, f.ignore_case) do return .Included if rule.negated else .Ignored
	}
	return .None
}

@(private = "file")
fold :: proc "contextless" (r: rune, ignore_case: bool) -> rune {
	return r + 32 if ignore_case && r >= 'A' && r <= 'Z' else r
}

@(private = "file")
parse_rule :: proc(source: string, ignore_case: bool, allocator: runtime.Allocator) -> (rule: Rule, ok: bool) {
	line := strings.trim_suffix(source, "\r")
	// Spaces at the end count only when they are escaped
	for len(line) > 0 && (line[len(line) - 1] == ' ' || line[len(line) - 1] == '\t') {
		slashes := 0
		for i := len(line) - 2; i >= 0 && line[i] == '\\'; i -= 1 do slashes += 1
		if slashes % 2 == 1 do break
		line = line[:len(line) - 1]
	}
	if line == "" || line[0] == '#' do return
	if line[0] == '!' {
		rule.negated = true
		line = line[1:]
	}
	if strings.has_suffix(line, "/") {
		rule.dir_only = true
		line = line[:len(line) - 1]
	}
	if line == "" do return
	rule.anchored = strings.index_byte(line, '/') >= 0
	line = strings.trim_prefix(line, "/")
	if line == "" do return

	ops := make([dynamic]Op, allocator)
	classes := make([dynamic]Class, allocator)
	for i := 0; i < len(line); {
		c := line[i]
		switch c {
		case '*':
			end := i
			for end < len(line) && line[end] == '*' do end += 1
			starts_segment := i == 0 || line[i - 1] == '/'
			switch {
			case end - i == 2 && starts_segment && end == len(line):
				append(&ops, Op{kind = .Rest})
			case end - i == 2 && starts_segment && line[end] == '/':
				append(&ops, Op{kind = .Any_Dirs})
				end += 1
			case:
				append(&ops, Op{kind = .Star})
			}
			i = end
		case '?':
			append(&ops, Op{kind = .Any_Char})
			i += 1
		case '[':
			class, end, valid := parse_class(line, i, ignore_case, allocator)
			if !valid do return
			append(&ops, Op{kind = .Class, class = len(classes)})
			append(&classes, class)
			i = end
		case:
			if c == '\\' {
				i += 1
				if i == len(line) do return // git: such a pattern never matches
			}
			r, width := utf8.decode_rune_in_string(line[i:])
			append(&ops, Op{kind = .Literal, char = fold(r, ignore_case)})
			i += width
		}
	}
	rule.ops, rule.classes = ops[:], classes[:]
	simplify(&rule, allocator)
	return rule, true
}

// Nearly all patterns are a name, "*.ext" or "name*": these need no automaton.
@(private = "file")
simplify :: proc(rule: ^Rule, allocator: runtime.Allocator) {
	ops := rule.ops
	kind := Match_Kind.Exact
	if len(ops) > 1 && !rule.anchored {
		if ops[0].kind == .Star do kind, ops = .Suffix, ops[1:]
		else if ops[len(ops) - 1].kind == .Star do kind, ops = .Prefix, ops[:len(ops) - 1]
	}
	// "**/name" is the same as "name"
	if rule.anchored && len(ops) > 1 && ops[0].kind == .Any_Dirs {
		single := true
		for op in ops[1:] do if op.kind != .Literal || op.char == '/' do single = false
		if single do rule.anchored, ops = false, ops[1:]
	}
	b := strings.builder_make(allocator)
	for op in ops {
		if op.kind != .Literal do return
		strings.write_rune(&b, op.char)
	}
	rule.kind, rule.text = kind, strings.to_string(b)
}

@(private = "file")
parse_class :: proc(line: string, start: int, ignore_case: bool, allocator: runtime.Allocator) -> (class: Class, end: int, ok: bool) {
	Named :: struct {
		name:   string,
		ranges: [][2]rune,
	}
	@(static, rodata)
	alnum := [?][2]rune{{'0', '9'}, {'A', 'Z'}, {'a', 'z'}}
	@(static, rodata)
	blank := [?][2]rune{{' ', ' '}, {'\t', '\t'}}
	@(static, rodata)
	cntrl := [?][2]rune{{0, 31}, {127, 127}}
	@(static, rodata)
	graph := [?][2]rune{{33, 126}}
	@(static, rodata)
	print := [?][2]rune{{32, 126}}
	@(static, rodata)
	punct := [?][2]rune{{33, 47}, {58, 64}, {91, 96}, {123, 126}}
	@(static, rodata)
	space := [?][2]rune{{' ', ' '}, {9, 13}}
	@(static, rodata)
	xdigit := [?][2]rune{{'0', '9'}, {'A', 'F'}, {'a', 'f'}}
	named := [?]Named {
		{"alnum", alnum[:]}, {"alpha", alnum[1:]}, {"blank", blank[:]}, {"cntrl", cntrl[:]}, {"digit", alnum[:1]}, {"graph", graph[:]},
		{"lower", alnum[2:]}, {"print", print[:]}, {"punct", punct[:]}, {"space", space[:]}, {"upper", alnum[1:2]}, {"xdigit", xdigit[:]},
	}

	ranges := make([dynamic][2]rune, allocator)
	next :: proc(line: string, i: ^int) -> (rune, bool) {
		if i^ < len(line) && line[i^] == '\\' do i^ += 1
		if i^ >= len(line) do return 0, false
		r, width := utf8.decode_rune_in_string(line[i^:])
		i^ += width
		return r, true
	}
	i := start + 1
	if i < len(line) && (line[i] == '!' || line[i] == '^') {
		class.negated = true
		i += 1
	}
	first := true
	scan: for {
		if i >= len(line) do return
		if line[i] == ']' && !first do break
		first = false
		if strings.has_prefix(line[i:], "[:") {
			if close := strings.index(line[i:], ":]"); close > 0 {
				name := line[i + 2:i + close]
				for n in named do if n.name == name {
					append(&ranges, ..n.ranges)
					if ignore_case && (name == "upper" || name == "lower") do append(&ranges, ..alnum[1:])
					i += close + 2
					continue scan
				}
				return
			}
		}
		low := next(line, &i) or_return
		high := low
		if i + 1 < len(line) && line[i] == '-' && line[i + 1] != ']' {
			i += 1
			high = next(line, &i) or_return
		}
		append(&ranges, [2]rune{low, high})
	}
	class.ranges = ranges[:]
	return class, i + 1, true
}

@(private = "file")
class_matches :: proc(class: ^Class, r: rune, ignore_case: bool) -> bool {
	if r == '/' do return false
	found := false
	for range in class.ranges {
		found = r >= range[0] && r <= range[1]
		if !found && ignore_case {
			other := r
			if r >= 'a' && r <= 'z' do other = r - 32
			else if r >= 'A' && r <= 'Z' do other = r + 32
			found = other >= range[0] && other <= range[1]
		}
		if found do break
	}
	return found != class.negated
}

@(private = "file")
equal_folded :: proc(folded, text: string, ignore_case: bool) -> bool {
	if len(folded) != len(text) do return false
	if !ignore_case do return folded == text
	for i in 0 ..< len(text) do if u8(fold(rune(text[i]), true)) != folded[i] do return false
	return true
}

// Follows all ways through the pattern at once, so the time is linear whatever the pattern is.
@(private = "file")
rule_matches :: proc(rule: ^Rule, text: string, ignore_case: bool) -> bool {
	n := len(rule.text)
	switch rule.kind {
	case .Exact: return equal_folded(rule.text, text, ignore_case)
	case .Suffix: return len(text) >= n && equal_folded(rule.text, text[len(text) - n:], ignore_case)
	case .Prefix: return len(text) >= n && equal_folded(rule.text, text[:n], ignore_case)
	case .General:
	}
	ops := rule.ops
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	buffer: [2][256]bool
	now, later := buffer[0][:], buffer[1][:]
	if len(ops) >= len(now) {
		now, later = make([]bool, len(ops) + 1, context.temp_allocator), make([]bool, len(ops) + 1, context.temp_allocator)
	} else {
		now, later = now[:len(ops) + 1], later[:len(ops) + 1]
	}
	// Also steps over what may match nothing
	enter :: proc(set: []bool, ops: []Op, start: int) {
		for i := start;; i += 1 {
			set[i] = true
			if i == len(ops) || ops[i].kind != .Star && ops[i].kind != .Any_Dirs do return
		}
	}
	enter(now, ops, 0)
	for r in text {
		c := fold(r, ignore_case)
		slice.zero(later)
		alive := false
		for op, i in ops {
			if !now[i] do continue
			switch op.kind {
			case .Literal: if c == op.char do enter(later, ops, i + 1)
			case .Any_Char: if r != '/' do enter(later, ops, i + 1)
			case .Class: if class_matches(&rule.classes[op.class], r, ignore_case) do enter(later, ops, i + 1)
			case .Star: if r != '/' do enter(later, ops, i)
			case .Any_Dirs:
				later[i] = true
				if r == '/' do enter(later, ops, i + 1)
			case .Rest:
				later[i], later[i + 1] = true, true
			}
		}
		for set in later do alive ||= set
		if !alive do return false
		now, later = later, now
	}
	return now[len(ops)]
}
