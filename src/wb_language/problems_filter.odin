// The filter of the problems view: words, globs with `!` for exclusions, `@source:name`, severities and files.exclude.
// Behaviour follows vscode/src/vs/workbench/contrib/markers/browser/{markersFilterOptions,markersTreeViewer}.ts (MIT).
package wb_language

import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

// What the user chose; `text` is owned.
@(private)
Problems_Filter :: struct {
	text:         string,
	errors:       bool,
	warnings:     bool,
	infos:        bool,
	active_file:  bool,
	hide_excluded: bool, // files.exclude
}

@(private)
PROBLEMS_FILTER_DEFAULT :: Problems_Filter{errors = true, warnings = true, infos = true}

// The parsed form, for one pass over the markers. Free with filter_destroy.
@(private)
Parsed_Filter :: struct {
	using choice:    Problems_Filter, // `text` borrowed
	words:           string, // what is left for the messages, borrowed or temporary
	negate:          bool,
	include_sources: [dynamic]string, // lowercase, temporary
	exclude_sources: [dynamic]string,
	includes:        base.Parsed_Expression,
	excludes:        base.Parsed_Expression,
	has_includes:    bool,
	roots:           [dynamic]Root_Filter, // temporary
}

@(private = "file")
Root_Filter :: struct {
	root:     base.Uri, // borrowed from the workspace
	excludes: base.Parsed_Expression,
}

@(private)
filter_parse :: proc(w: ^wb.Workbench, choice: Problems_Filter) -> (f: Parsed_Filter) {
	a := context.temp_allocator
	f.choice = choice
	f.include_sources.allocator, f.exclude_sources.allocator, f.roots.allocator = a, a, a
	text := take_sources(strings.trim_space(choice.text), &f)
	f.negate = strings.has_prefix(text, "!")
	f.words = strings.trim_space(strings.trim_left(text, "!"))

	includes := make([dynamic]base.Glob_Expression_Entry, a)
	excludes := make([dynamic]base.Glob_Expression_Entry, a)
	for part in split_patterns(text) {
		pattern := strings.trim_space(part)
		if pattern == "" do continue
		if strings.has_prefix(pattern, "!") {
			if pattern = strings.trim_left(pattern, "!"); pattern != "" do add_pattern(&excludes, pattern)
		} else {
			add_pattern(&includes, pattern)
		}
	}
	f.has_includes = len(includes) > 0
	f.includes = base.glob_parse_expression(includes[:], {}, wb.sh_heap())
	f.excludes = base.glob_parse_expression(excludes[:], {trim_for_exclusions = true}, wb.sh_heap())

	if choice.hide_excluded {
		if len(w.workspace.folders) == 0 do append(&f.roots, Root_Filter{excludes = files_exclude(w, nil)})
		for folder in w.workspace.folders do append(&f.roots, Root_Filter{root = folder.uri, excludes = files_exclude(w, folder.uri)})
	}
	return
}

@(private)
filter_destroy :: proc(f: ^Parsed_Filter) {
	base.parsed_expression_destroy(&f.includes)
	base.parsed_expression_destroy(&f.excludes)
	for &root in f.roots do base.parsed_expression_destroy(&root.excludes)
}

// Moves `@source:name` and `!@source:"some name"` out of the text.
@(private = "file")
take_sources :: proc(text: string, f: ^Parsed_Filter) -> string {
	TAG :: "@source:"
	rest := text
	for {
		at := strings.index(strings.to_lower(rest, context.temp_allocator), TAG)
		if at < 0 do return rest
		start := at
		negate := at > 0 && rest[at - 1] == '!'
		if negate do start -= 1
		value := rest[at + len(TAG):]
		end := 0
		name: string
		if strings.has_prefix(value, `"`) && strings.index_byte(value[1:], '"') >= 0 {
			closing := strings.index_byte(value[1:], '"') + 1
			name, end = value[1:closing], closing + 1
		} else {
			for end < len(value) && value[end] != ',' && !strings.is_space(rune(value[end])) do end += 1
			name = value[:end]
		}
		if end == 0 do return rest // still being typed
		append(&f.exclude_sources if negate else &f.include_sources, strings.to_lower(name, context.temp_allocator))
		rest = strings.trim_space(strings.concatenate({rest[:start], strings.trim_left_space(value[end:])}, context.temp_allocator))
	}
}

@(private = "file")
add_pattern :: proc(expression: ^[dynamic]base.Glob_Expression_Entry, pattern: string) {
	a := context.temp_allocator
	p := pattern
	if p[0] == '.' do p = strings.concatenate({"*", p}, a) // ".js" is "*.js"
	append(expression, base.Glob_Expression_Entry{pattern = strings.concatenate({"**/", p, "/**"}, a), value = true})
	append(expression, base.Glob_Expression_Entry{pattern = strings.concatenate({"**/", p}, a), value = true})
}

@(private = "file")
files_exclude :: proc(w: ^wb.Workbench, folder: Maybe(base.Uri)) -> base.Parsed_Expression {
	a := context.temp_allocator
	entries := make([dynamic]base.Glob_Expression_Entry, a)
	value := platform.configuration_service_get_value(w.services.configuration, platform.FILES_EXCLUDE_CONFIG, {resource = folder})
	if object, ok := value.(^base.Js_Object); ok {
		cursor: base.Js_Map_Cursor
		for pattern, enabled in base.js_map_next(&object.props, &cursor) {
			if !(enabled.(bool) or_else false) do continue
			append(&entries, base.Glob_Expression_Entry{pattern = pattern, value = true})
			// Everything below a hidden folder
			if !strings.has_suffix(pattern, "/**") do append(&entries, base.Glob_Expression_Entry{pattern = strings.concatenate({strings.trim_right(pattern, "/"), "/**"}, a), value = true})
		}
	}
	return base.glob_parse_expression(entries[:], {trim_for_exclusions = true}, wb.sh_heap())
}

@(private)
Filter_Match :: enum u8 {
	Hidden,
	Shown, // decide about each marker
	All, // the name or path of the file matches: all of its markers show
}

// Whether a file can show at all. `name` is its base name.
@(private)
filter_resource :: proc(f: ^Parsed_Filter, resource: base.Uri, name: string) -> Filter_Match {
	for &root in f.roots {
		path := resource.path
		if root.root.path != "" {
			prefix := strings.trim_right(root.root.path, "/")
			if resource.scheme != root.root.scheme || !strings.has_prefix(path, prefix) || len(path) <= len(prefix) || path[len(prefix)] != '/' do continue
			path = path[len(prefix) + 1:]
		}
		if expression_matches(root.excludes, path) do return .Hidden
	}
	if expression_matches(f.excludes, resource.path) do return .Hidden
	if f.has_includes && expression_matches(f.includes, resource.path) do return .All
	if f.words != "" && !f.negate && contains_ignoring_case(name, strings.to_lower(f.words, context.temp_allocator)) do return .All
	return .Shown
}

// Severity and source hold for all markers, also in files that match.
@(private)
filter_severity_and_source :: proc(f: ^Parsed_Filter, m: ^platform.Marker) -> bool {
	switch m.severity {
	case .Error: if !f.errors do return false
	case .Warning: if !f.warnings do return false
	case .Info, .Hint: if !f.infos do return false
	}
	if len(f.include_sources) == 0 && len(f.exclude_sources) == 0 do return true
	source := strings.to_lower(m.source, context.temp_allocator)
	if source != "" do for other in f.exclude_sources do if other == source do return false
	if len(f.include_sources) == 0 do return true
	for other in f.include_sources do if other == source do return true
	return false
}

// Message, source, code and the related places.
@(private)
filter_words :: proc(f: ^Parsed_Filter, m: ^platform.Marker) -> bool {
	if f.words == "" do return true
	words := strings.to_lower(f.words, context.temp_allocator)
	found := contains_ignoring_case(m.message, words) || contains_ignoring_case(m.source, words) || contains_ignoring_case(m.code.value, words)
	if !found do for r in m.related_information do if contains_ignoring_case(r.message, words) || contains_ignoring_case(base_name(r.resource), words) {
		found = true
		break
	}
	return found != f.negate
}

@(private = "file")
expression_matches :: proc(e: base.Parsed_Expression, path: string) -> bool {
	_, ok := base.parsed_expression_match(e, path)
	return ok
}

// At the commas that are not inside of braces or brackets.
@(private = "file")
split_patterns :: proc(text: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	depth, start := 0, 0
	for i in 0 ..< len(text) {
		switch text[i] {
		case '{', '[': depth += 1
		case '}', ']': depth = max(depth - 1, 0)
		case ',':
			if depth > 0 do continue
			append(&out, text[start:i])
			start = i + 1
		}
	}
	append(&out, text[start:])
	return out[:]
}
