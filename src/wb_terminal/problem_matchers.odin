// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/tasks/common/problemMatcher.ts (MIT)
// Problem matchers: how to find errors and warnings in the output of a task. Those of tasks.json and the built-in ones have the same
// format and the same parser.
package wb_terminal

import "core:fmt"
import "core:mem"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:regex"
import wb "hc:workbench"

@(private)
Apply_To :: enum u8 {
	All_Documents,
	Open_Documents,
	Closed_Documents,
}

@(private)
File_Location :: enum u8 {
	Absolute,
	Relative,
	Auto_Detect, // relative if that exists, else absolute
	Search, // anywhere below some folders
}

// Which group of the expression holds what; -1 = none.
@(private)
Problem_Pattern :: struct {
	program:                                 ^regex.Program,
	file, message, location, line, column:   int,
	end_line, end_column, code, severity:    int,
	loop:                                    bool, // the last of several patterns goes on for more lines
	whole_file:                              bool, // kind "file"
}

@(private)
Watch_Pattern :: struct {
	program: ^regex.Program,
	file:    int, // -1 = none
}

@(private)
Problem_Matcher :: struct {
	name, label:   string, // "" for one that is written in the task
	owner, source: string,
	apply_to:      Apply_To,
	location:      File_Location,
	prefix:        string, // with variables, for relative paths
	include:       []string, // of .Search, with variables
	exclude:       []string,
	patterns:      []Problem_Pattern,
	severity:      Maybe(platform.Marker_Severity), // when the output has none
	is_background: bool,
	active_on_start: bool,
	begins, ends:  Watch_Pattern,
}

// Holds everything that parsing makes. Not movable while in use.
@(private)
Matcher_Pool :: struct {
	arena:    mem.Dynamic_Arena,
	programs: [dynamic]^regex.Program,
	matchers: [dynamic]^Problem_Matcher, // that have a name
	patterns: map[string][]Problem_Pattern,
	problems: ^[dynamic]string, // optional: messages for the user, owned by that list
}

@(private)
pool_init :: proc(p: ^Matcher_Pool) {
	h := wb.sh_heap()
	mem.dynamic_arena_init(&p.arena, h, h)
	p.programs.allocator, p.matchers.allocator, p.patterns.allocator = h, h, h
}

@(private)
pool_destroy :: proc(p: ^Matcher_Pool) {
	for program in p.programs do regex.program_destroy(program)
	delete(p.programs)
	delete(p.matchers)
	delete(p.patterns)
	mem.dynamic_arena_destroy(&p.arena)
	p^ = {}
}

@(private = "file")
builtin_pool: ^Matcher_Pool

// Parsed when the first task needs them; they stay.
@(private)
builtin_matchers :: proc() -> ^Matcher_Pool {
	if builtin_pool != nil do return builtin_pool
	p := wb.sh_new(Matcher_Pool)
	pool_init(p)
	builtin_pool = p
	if patterns, ok := base.json_parse(string(BUILTIN_PROBLEM_PATTERNS), allocator = context.temp_allocator).(^base.Js_Object); ok {
		cursor: base.Js_Map_Cursor
		for {
			name, value := base.js_map_next(&patterns.props, &cursor) or_break
			if parsed, valid := parse_patterns(p, value); valid do p.patterns[pool_text(p, name)] = parsed
		}
	}
	if matchers, ok := base.json_parse(string(BUILTIN_PROBLEM_MATCHERS), allocator = context.temp_allocator).(^base.Js_Array); ok {
		for item in matchers.items {
			o := item.(^base.Js_Object) or_continue
			m := parse_matcher(p, o) or_continue
			append(&p.matchers, m)
		}
	}
	return p
}

@(private)
builtin_matchers_shutdown :: proc() {
	if builtin_pool == nil do return
	pool_destroy(builtin_pool)
	free(builtin_pool, wb.sh_heap())
	builtin_pool = nil
}

@(private = "file")
pool_text :: proc(p: ^Matcher_Pool, s: string) -> string {return strings.clone(s, mem.dynamic_arena_allocator(&p.arena))}

@(private = "file")
complain :: proc(p: ^Matcher_Pool, format: string, args: ..any) {
	if p.problems != nil do append(p.problems, fmt.aprintf(format, ..args, allocator = wb.sh_heap()))
}

// Without the "$".
@(private)
matcher_by_name :: proc(p: ^Matcher_Pool, name: string) -> ^Problem_Matcher {
	if p != nil do for m in p.matchers do if m.name == name do return m
	for m in builtin_matchers().matchers do if m.name == name do return m
	return nil
}

@(private = "file")
compile_expression :: proc(p: ^Matcher_Pool, source: string) -> ^regex.Program {
	program, err := regex.compile(source, {}, wb.sh_heap())
	if err.kind != .None {
		complain(p, "Error: The string %s is not a valid regular expression.", source)
		return nil
	}
	append(&p.programs, program)
	return program
}

@(private = "file")
parse_pattern :: proc(p: ^Matcher_Pool, o: ^base.Js_Object, set_defaults: bool) -> (out: Problem_Pattern, ok: bool) {
	source := js_text(o, "regexp")
	if source == "" {
		complain(p, "Error: a problem pattern is missing a regular expression.")
		return
	}
	out.program = compile_expression(p, source)
	if out.program == nil do return
	group :: proc(o: ^base.Js_Object, key: string) -> int {return js_int(o, key, -1)}
	out.file, out.message, out.location, out.line, out.column = group(o, "file"), group(o, "message"), group(o, "location"), group(o, "line"), group(o, "column")
	out.end_line, out.end_column, out.code, out.severity = group(o, "endLine"), group(o, "endColumn"), group(o, "code"), group(o, "severity")
	out.loop, out.whole_file = js_flag(o, "loop"), js_text(o, "kind") == "file"
	if set_defaults {
		if out.file < 0 do out.file = 1
		if out.message < 0 do out.message = 0
		if out.location <= 0 && !out.whole_file {
			if out.line < 0 do out.line = 2
			if out.column < 0 do out.column = 3
		}
	}
	return out, true
}

// "$name", an object, or a list of objects that match successive lines.
@(private = "file")
parse_patterns :: proc(p: ^Matcher_Pool, value: base.Js_Value) -> (out: []Problem_Pattern, ok: bool) {
	arena := mem.dynamic_arena_allocator(&p.arena)
	#partial switch v in value {
	case string:
		name := strings.trim_prefix(v, "$")
		if found, has := p.patterns[name]; has do return found, true
		if builtin_pool != nil do if found, has := builtin_pool.patterns[name]; has do return found, true
		complain(p, "Error: the pattern with the identifier %s doesn't exist.", v)
		return
	case ^base.Js_Object:
		pattern := parse_pattern(p, v, true) or_return
		out = make([]Problem_Pattern, 1, arena)
		out[0] = pattern
	case ^base.Js_Array:
		if len(v.items) == 0 {
			complain(p, "The problem pattern is invalid. It must contain at least one pattern.")
			return
		}
		out = make([]Problem_Pattern, len(v.items), arena)
		for item, i in v.items {
			o, is_object := item.(^base.Js_Object)
			if !is_object do return nil, false
			out[i] = parse_pattern(p, o, false) or_return
			if out[i].loop && i < len(v.items) - 1 {
				complain(p, "The loop property is only supported on the last line matcher.")
				out[i].loop = false
			}
		}
	case: return
	}
	file, message, location: bool
	for pattern in out {
		file ||= pattern.file >= 0
		message ||= pattern.message >= 0
		location ||= pattern.location >= 0 || pattern.line >= 0
	}
	if !file || !message {
		complain(p, "The problem pattern is invalid. It must have at least have a file and a message.")
		return nil, false
	}
	if !out[0].whole_file && !location {
		complain(p, "The problem pattern is invalid. It must either have kind: \"file\" or have a line or location match group.")
		return nil, false
	}
	return out, true
}

@(private)
severity_from_text :: proc(text: string) -> Maybe(platform.Marker_Severity) {
	switch strings.to_lower(text, context.temp_allocator) {
	case "error": return .Error
	case "warning", "warn": return .Warning
	case "info": return .Info
	case "hint", "note": return .Info
	}
	return nil
}

@(private = "file")
parse_location :: proc(p: ^Matcher_Pool, m: ^Problem_Matcher, value: base.Js_Value) -> bool {
	arena := mem.dynamic_arena_allocator(&p.arena)
	kind_of :: proc(text: string) -> (kind: File_Location, ok: bool) {
		switch strings.to_lower(text, context.temp_allocator) {
		case "absolute": return .Absolute, true
		case "relative": return .Relative, true
		case "autodetect": return .Auto_Detect, true
		case "search": return .Search, true
		}
		return
	}
	FOLDER :: "${workspaceFolder}"
	folder_only := make([]string, 1, arena)
	folder_only[0] = FOLDER
	#partial switch v in value {
	case nil:
		m.location, m.prefix = .Relative, FOLDER
		return true
	case string:
		m.location = kind_of(v) or_return
		m.prefix, m.include = FOLDER, folder_only
		return true
	case ^base.Js_Array:
		if len(v.items) == 0 do return false
		m.location = kind_of(v.items[0].(string) or_else "") or_return
		m.prefix, m.include = FOLDER, folder_only
		if len(v.items) < 2 do return m.location == .Absolute || m.location == .Search
		#partial switch second in v.items[1] {
		case string:
			if m.location != .Relative && m.location != .Auto_Detect || second == "" do return false
			m.prefix = strings.clone(second, arena)
			return true
		case ^base.Js_Object:
			if m.location != .Search do return false
			list :: proc(value: base.Js_Value, arena: mem.Allocator) -> []string {
				if text, ok := value.(string); ok {
					out := make([]string, 1, arena)
					out[0] = strings.clone(text, arena)
					return out
				}
				texts := js_strings(value)
				out := make([]string, len(texts), arena)
				for text, i in texts do out[i] = strings.clone(text, arena)
				return out
			}
			if include := list(base.js_object_get(second, "include"), arena); len(include) > 0 do m.include = include
			m.exclude = list(base.js_object_get(second, "exclude"), arena)
			return true
		}
		return false
	}
	return false
}

@(private = "file")
parse_watch_pattern :: proc(p: ^Matcher_Pool, value: base.Js_Value) -> (out: Watch_Pattern, ok: bool) {
	out.file = -1
	#partial switch v in value {
	case string: out.program = compile_expression(p, v)
	case ^base.Js_Object:
		out.program = compile_expression(p, js_text(v, "regexp"))
		out.file = js_int(v, "file", -1)
	}
	return out, out.program != nil
}

@(private = "file")
parse_matcher :: proc(p: ^Matcher_Pool, o: ^base.Js_Object) -> (m: ^Problem_Matcher, ok: bool) {
	arena := mem.dynamic_arena_allocator(&p.arena)
	m = new(Problem_Matcher, arena)
	if parent := js_text(o, "base"); parent != "" {
		found := matcher_by_name(p, strings.trim_prefix(parent, "$"))
		if found == nil {
			complain(p, "Error: the problem matcher %s doesn't exist.", parent)
			return nil, false
		}
		m^ = found^
	}
	m.name, m.label = pool_text(p, strings.trim_prefix(js_text(o, "name"), "$")), pool_text(p, js_text(o, "label"))
	if m.label == "" do m.label = m.name
	if owner := js_text(o, "owner"); owner != "" do m.owner = pool_text(p, owner)
	if source := js_text(o, "source"); source != "" do m.source = pool_text(p, source)
	if m.owner == "" do m.owner = base.generate_uuid(arena)
	switch js_text(o, "applyTo") {
	case "allDocuments": m.apply_to = .All_Documents
	case "openDocuments": m.apply_to = .Open_Documents
	case "closedDocuments": m.apply_to = .Closed_Documents
	}
	if base.js_object_has(o, "fileLocation") || js_text(o, "base") == "" {
		if !parse_location(p, m, base.js_object_get(o, "fileLocation")) {
			complain(p, "Error: the description doesn't define a file location: %s", base.js_value_stringify(o, allocator = context.temp_allocator))
			return nil, false
		}
	}
	if base.js_object_has(o, "pattern") {
		patterns, valid := parse_patterns(p, base.js_object_get(o, "pattern"))
		if !valid do return nil, false
		m.patterns = patterns
	}
	if len(m.patterns) == 0 {
		complain(p, "Error: the description doesn't define a valid problem pattern: %s", base.js_value_stringify(o, allocator = context.temp_allocator))
		return nil, false
	}
	if text := js_text(o, "severity"); text != "" {
		m.severity = severity_from_text(text)
		if m.severity == nil do complain(p, "Info: unknown severity %s. Valid values are error, warning and info.", text)
	}
	background := js_object(o, "background")
	if background == nil do background = js_object(o, "watching")
	if background != nil {
		begins, has_begin := parse_watch_pattern(p, base.js_object_get(background, "beginsPattern"))
		ends, has_end := parse_watch_pattern(p, base.js_object_get(background, "endsPattern"))
		if has_begin && has_end {
			m.is_background, m.begins, m.ends = true, begins, ends
			m.active_on_start = js_flag(background, "activeOnStart")
		} else if has_begin || has_end do complain(p, "A problem matcher must define both a begin pattern and an end pattern for watching.")
	}
	return m, true
}

// The "problemMatcher" of a task: "$name", an object, or a list of them.
@(private)
parse_problem_matchers :: proc(p: ^Matcher_Pool, value: base.Js_Value) -> []^Problem_Matcher {
	out := make([dynamic]^Problem_Matcher, mem.dynamic_arena_allocator(&p.arena))
	one :: proc(p: ^Matcher_Pool, value: base.Js_Value, out: ^[dynamic]^Problem_Matcher) {
		#partial switch v in value {
		case string:
			if v == "" do return
			if m := matcher_by_name(p, strings.trim_prefix(v, "$")); m != nil do append(out, m)
			else do complain(p, "Error: Invalid problemMatcher reference: %s", v)
		case ^base.Js_Object:
			if m, ok := parse_matcher(p, v); ok do append(out, m)
		}
	}
	if list, ok := value.(^base.Js_Array); ok {
		for item in list.items do one(p, item, &out)
	} else do one(p, value, &out)
	return out[:]
}
