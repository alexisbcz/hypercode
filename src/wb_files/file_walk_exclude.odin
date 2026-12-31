// Ported from vscode/src/vs/base/common/glob.ts, region "Exclude exceptions" (MIT)
// Exclude settings such as files.exclude, whose keys may be exceptions: "!node_modules/@types".
package wb_files

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

// Reference counted and otherwise immutable. Create, retain and release it on the main thread; match on any thread.
Exclude_Rules :: struct {
	refs:        int,
	excludes:    []base.Parsed_Expression, // of each setting
	exceptions:  []Exception,
	vcs_skipped: []string, // version control folders that no exception names
	ignore_case: bool,
}

@(private = "file")
Exception :: struct {
	pattern:      base.Parsed_Pattern,
	alternatives: [][]Segment, // one for each way to choose from the braces
}

@(private = "file")
Segment :: struct {
	pattern:  base.Parsed_Pattern,
	any_dirs: bool, // "**"
}

@(private = "file")
VERSION_CONTROL_FOLDERS := [?]string{".git", ".svn", ".hg", ".jj"}

// Each value is an object of a setting, pattern -> bool or {"when": ...}. Values of other types are skipped.
exclude_rules_create :: proc(settings: []base.Js_Value, ignore_case: bool) -> ^Exclude_Rules {
	context.allocator = runtime.heap_allocator()
	r := new(Exclude_Rules)
	r.refs, r.ignore_case = 1, ignore_case
	excludes := make([dynamic]base.Parsed_Expression)
	exceptions := make([dynamic]Exception)
	names := make([dynamic]string, context.temp_allocator) // segments of all exceptions
	for setting in settings {
		object, is_object := setting.(^base.Js_Object)
		if !is_object || object == nil do continue
		entries := make([dynamic]base.Glob_Expression_Entry, context.temp_allocator)
		cursor: base.Js_Map_Cursor
		for key, value in base.js_map_next(&object.props, &cursor) {
			enabled := value.(bool) or_else false
			trimmed := strings.trim_left_space(key)
			if strings.has_prefix(trimmed, "!") {
				pattern := strings.trim_right(strings.trim_space(trimmed[1:]), "/")
				// Exceptions are relative to the folder that is shown
				if enabled && pattern != "" && !base.posix_is_absolute(pattern) do add_exception(&exceptions, &names, pattern, ignore_case)
				continue
			}
			if enabled do append(&entries, base.Glob_Expression_Entry{key, true})
			else if clause, ok := value.(^base.Js_Object); ok && clause != nil {
				if when_, has := base.js_object_get(clause, "when").(string); has do append(&entries, base.Glob_Expression_Entry{key, base.Glob_Sibling_Clause{when_}})
			}
		}
		append(&excludes, base.glob_parse(entries[:], base.Glob_Options{ignore_case = ignore_case}))
	}
	r.excludes, r.exceptions = excludes[:], exceptions[:]
	if len(r.exceptions) > 0 {
		skipped := make([dynamic]string)
		for folder in VERSION_CONTROL_FOLDERS do if !slice.contains(names[:], folder) do append(&skipped, folder)
		r.vcs_skipped = skipped[:]
	}
	return r
}

exclude_rules_retain :: proc(r: ^Exclude_Rules) -> ^Exclude_Rules {
	r.refs += 1
	return r
}

exclude_rules_release :: proc(r: ^Exclude_Rules) {
	if r == nil do return
	r.refs -= 1
	if r.refs > 0 do return
	context.allocator = runtime.heap_allocator()
	for &e in r.excludes do base.parsed_expression_destroy(&e)
	delete(r.excludes)
	for &e in r.exceptions {
		base.parsed_pattern_destroy(&e.pattern)
		for alternative in e.alternatives {
			for &s in alternative do base.parsed_pattern_destroy(&s.pattern)
			delete(alternative)
		}
		delete(e.alternatives)
	}
	delete(r.exceptions)
	delete(r.vcs_skipped)
	free(r)
}

// The rules of settings with the same shape as files.exclude, for one workspace folder.
exclude_rules_for_folder :: proc(w: ^wb.Workbench, folder: base.Uri, keys: ..string) -> ^Exclude_Rules {
	values := make([]base.Js_Value, len(keys), context.temp_allocator)
	for key, i in keys do values[i] = platform.configuration_service_get_value(w.services.configuration, key, {resource = folder})
	return exclude_rules_create(values, !platform.file_service_has_capability(w.services.files, folder, .Path_Case_Sensitive))
}

@(private = "file")
add_exception :: proc(exceptions: ^[dynamic]Exception, names: ^[dynamic]string, pattern: string, ignore_case: bool) {
	options := base.Glob_Options{ignore_case = ignore_case}
	e := Exception{pattern = base.glob_parse(pattern, options)}
	alternatives := make([dynamic][]Segment)
	for choice in expand_braces(pattern) {
		segments := make([dynamic]Segment)
		for part in split_glob_aware(choice, '/') {
			append(names, strings.to_lower(part, context.temp_allocator) if ignore_case else part)
			append(&segments, Segment{any_dirs = true} if part == "**" else Segment{pattern = base.glob_parse(part, options)})
		}
		append(&alternatives, segments[:])
	}
	e.alternatives = alternatives[:]
	append(exceptions, e)
}

// In the temp allocator. Braces do not nest.
@(private = "file")
expand_braces :: proc(pattern: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	start := strings.index_byte(pattern, '{')
	length := strings.index_byte(pattern[max(start, 0):], '}')
	if start < 0 || length < 0 {
		append(&out, pattern)
		return out[:]
	}
	suffixes := expand_braces(pattern[start + length + 1:])
	choices := split_glob_aware(pattern[start + 1:start + length], ',')
	for choice in choices do for suffix in suffixes {
		append(&out, strings.concatenate({pattern[:start], choice, suffix}, context.temp_allocator))
	}
	return out[:]
}

// Splits outside of braces and brackets, in the temp allocator.
@(private = "file")
split_glob_aware :: proc(pattern: string, separator: u8) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	start := 0
	in_braces, in_brackets := false, false
	for i in 0 ..< len(pattern) {
		switch c := pattern[i]; c {
		case '{': in_braces = true
		case '}': in_braces = false
		case '[': in_brackets = true
		case ']': in_brackets = false
		case:
			if c == separator && !in_braces && !in_brackets {
				append(&out, pattern[start:i])
				start = i + 1
			}
		}
	}
	if start < len(pattern) || len(out) == 0 do append(&out, pattern[start:])
	return out[:]
}

@(private = "file")
is_in_skipped_folder :: proc(r: ^Exclude_Rules, path: string) -> bool {
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		for folder in r.vcs_skipped do if part == folder || r.ignore_case && strings.equal_fold(part, folder) do return true
	}
	return false
}

// Whether an exception matches the path or a folder that it is in.
exclude_rules_is_excepted :: proc(r: ^Exclude_Rules, path: string) -> bool {
	if len(r.exceptions) == 0 do return false
	found := false
	search: for &e in r.exceptions {
		for i in 1 ..= len(path) {
			if i < len(path) && path[i] != '/' do continue
			if base.parsed_pattern_matches(e.pattern, path[:i]) {
				found = true
				break search
			}
		}
	}
	return found && !is_in_skipped_folder(r, path)
}

// Whether an exception could match something in the folder.
exclude_rules_could_except_beneath :: proc(r: ^Exclude_Rules, folder: string) -> bool {
	if len(r.exceptions) == 0 || is_in_skipped_folder(r, folder) do return false
	for &e in r.exceptions do for alternative in e.alternatives {
		rest := folder
		i := 0
		fits := true
		for part in strings.split_iterator(&rest, "/") {
			if i < len(alternative) && alternative[i].any_dirs do return true
			if i >= len(alternative) || !base.parsed_pattern_matches(alternative[i].pattern, part) {
				fits = false
				break
			}
			i += 1
		}
		if fits && i < len(alternative) do return true
	}
	return false
}

Exclude_Entry :: struct {
	path:               string, // relative to the workspace folder
	name:               string,
	is_directory:       bool,
	is_parent_excluded: bool, // as this gave it for the parent
	is_ignored:         bool, // by an ignore file. Exceptions win over it too
	siblings:           base.Glob_Has_Sibling,
}

// `is_visited`: the entry shows, or it is a folder that leads to an exception.
exclude_rules_evaluate :: proc(r: ^Exclude_Rules, entry: Exclude_Entry) -> (is_excluded, is_visited: bool) {
	is_excluded = entry.is_parent_excluded || entry.is_ignored
	if r == nil do return is_excluded, !is_excluded
	if !is_excluded do for e in r.excludes {
		if _, matched := base.parsed_expression_match(e, entry.path, entry.name, entry.siblings); matched {
			is_excluded = true
			break
		}
	}
	if is_excluded && exclude_rules_is_excepted(r, entry.path) do is_excluded = false
	return is_excluded, !is_excluded || entry.is_directory && exclude_rules_could_except_beneath(r, entry.path)
}
