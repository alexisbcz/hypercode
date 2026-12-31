// Ported from pierrecomputer/pierre/packages/trees/src/model/pathHelpers.ts, searchHelpers.ts and utils/normalizeInputPath.ts (Apache-2.0)
package trees

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"

// An insertion-ordered set of paths that owns its keys. It is built once and then only read.
@(private)
Path_Set :: struct {
	set:       base.Js_Set(string),
	text:      []u8,
	allocator: runtime.Allocator,
}

// Copies the paths; duplicates are dropped.
@(private)
path_set_create :: proc(paths: []string, allocator: runtime.Allocator) -> (s: Path_Set) {
	s.allocator = allocator
	base.js_set_init(&s.set, allocator)
	size := 0
	for path in paths do size += len(path)
	s.text = make([]u8, size, allocator)
	reserve(&s.set.m.entries, len(paths))
	at := 0
	for path in paths {
		if base.js_set_has(&s.set, path) do continue
		copy(s.text[at:], path)
		base.js_set_add(&s.set, string(s.text[at:at + len(path)]))
		at += len(path)
	}
	return
}

@(private)
path_set_destroy :: proc(s: ^Path_Set) {
	base.js_set_destroy(&s.set)
	delete(s.text, s.allocator)
	s^ = {}
}

@(private)
path_set_replace :: proc(s: ^Path_Set, paths: []string, allocator: runtime.Allocator) {
	next := path_set_create(paths, allocator) // `paths` may point into the old set
	path_set_destroy(s)
	s^ = next
}

@(private)
path_set_has :: proc(s: ^Path_Set, path: string) -> bool {return base.js_set_has(&s.set, path)}

@(private)
path_set_len :: proc(s: ^Path_Set) -> int {return base.js_set_len(&s.set)}

// The strings are borrowed from the set.
@(private)
path_set_items :: proc(s: ^Path_Set, allocator := context.temp_allocator) -> []string {return base.js_set_items(&s.set, allocator)}

// `next` must not contain duplicates.
@(private)
path_set_equals :: proc(s: ^Path_Set, next: []string) -> bool {
	if path_set_len(s) != len(next) do return false
	for path in next do if !path_set_has(s, path) do return false
	return true
}

@(private)
unique_paths :: proc(paths: []string, allocator := context.temp_allocator) -> []string {
	seen: base.Js_Set(string)
	base.js_set_init(&seen, allocator)
	for path in paths do base.js_set_add(&seen, path)
	return base.js_set_items(&seen, allocator)
}

@(private)
sort_paths :: proc(paths: []string) {
	slice.sort_by(paths, proc(a, b: string) -> bool {return base.text_less(a, b)})
}

// Replaces an owned string. `value` may point into the old one.
@(private)
replace_string :: proc(target: ^string, value: string, allocator: runtime.Allocator) {
	if target^ == value do return
	next := strings.clone(value, allocator)
	delete(target^, allocator)
	target^ = next
}

// The parent directory with its slash, or "" for root entries. A slice of `path`.
get_parent_path :: proc(path: string) -> string {
	end := len(path) - (1 if is_directory_path(path) else 0)
	return path[:strings.last_index_byte(path[:max(end, 0)], '/') + 1]
}

// for directory in next_ancestor_path(&rest) { ... } walks from the innermost ancestor outwards; start with rest = path.
next_ancestor_path :: proc(rest: ^string) -> (directory: string, ok: bool) {
	rest^ = get_parent_path(rest^)
	return rest^, rest^ != ""
}

// The ancestor directories, outermost first. They are slices of `path`.
get_ancestor_directory_paths :: proc(path: string, allocator := context.temp_allocator) -> []string {
	count := 0
	rest := path
	for _ in next_ancestor_path(&rest) do count += 1
	out := make([]string, count, allocator)
	rest = path
	for directory in next_ancestor_path(&rest) {
		count -= 1
		out[count] = directory
	}
	return out
}

is_directory_path :: proc(path: string) -> bool {
	return len(path) > 0 && path[len(path) - 1] == '/'
}

// The last segment without a slash.
get_base_name :: proc(path: string) -> string {
	trimmed := strings.trim_suffix(path, "/")
	return trimmed[strings.last_index_byte(trimmed, '/') + 1:]
}

// Trailing slashes mark directories; empty segments are ignored. `path` is allocated only when segments had to be dropped,
// else it is a slice of the input.
@(private)
normalize_input_path :: proc(input: string, allocator := context.temp_allocator) -> (path: string, is_directory, ok: bool) {
	is_directory = is_directory_path(input)
	if input != "" && input[0] != '/' && !strings.contains(input, "//") {
		return input[:len(input) - (1 if is_directory else 0)], is_directory, true
	}
	b := strings.builder_make(0, len(input), allocator)
	rest := input
	for segment in strings.split_iterator(&rest, "/") {
		if segment == "" do continue
		if strings.builder_len(b) > 0 do strings.write_byte(&b, '/')
		strings.write_string(&b, segment)
	}
	return strings.to_string(b), is_directory, strings.builder_len(b) > 0
}

// Search ---------------------------------------------------------------------------------------------------------------

// Trimmed, with '/' separators and in lower case.
@(private)
normalize_search_query :: proc(value: string, allocator := context.allocator) -> string {
	trimmed := base.text_trim(value)
	if strings.index_byte(trimmed, '\\') < 0 do return base.text_to_lower_case(trimmed, allocator)
	separators, _ := strings.replace_all(trimmed, "\\", "/", context.temp_allocator)
	return base.text_to_lower_case(separators, allocator)
}

// text.toLowerCase().includes(query). `query` is in lower case already.
@(private)
contains_ignore_case :: proc(text, query: string) -> bool #no_bounds_check {
	if len(query) == 0 do return true
	lower :: #force_inline proc(c: u8) -> u8 {return c + 32 if c - 'A' < 26 else c}
	ascii := true
	for i in 0 ..< len(text) do if text[i] >= 0x80 {
		ascii = false
		break
	}
	if !ascii {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		return strings.contains(base.text_to_lower_case(text, context.temp_allocator), query)
	}
	first := query[0]
	search: for i in 0 ..= len(text) - len(query) {
		if lower(text[i]) != first do continue
		for j in 1 ..< len(query) do if lower(text[i + j]) != query[j] do continue search
		return true
	}
	return false
}

// Mutable path sets and maps ---------------------------------------------------------------------------------------------

// An insertion-ordered map that owns its keys. Items may be removed and added while iterating with base.js_map_next.
@(private)
Path_Map :: struct($V: typeid) {
	m: base.Js_Map(string, Path_Map_Entry(V)),
}

@(private)
Path_Map_Entry :: struct($V: typeid) {
	path:  string,
	value: V,
}

@(private)
path_map_init :: proc(p: ^Path_Map($V), allocator: runtime.Allocator) {base.js_map_init(&p.m, allocator)}

@(private)
path_map_allocator :: proc(p: ^Path_Map($V)) -> runtime.Allocator {return p.m.entries.allocator}

@(private)
path_map_has :: proc(p: ^Path_Map($V), path: string) -> bool {return base.js_map_has(&p.m, path)}

@(private)
path_map_get :: proc(p: ^Path_Map($V), path: string) -> (value: V, ok: bool) #optional_ok {
	entry, found := base.js_map_get(&p.m, path)
	return entry.value, found
}

@(private)
path_map_len :: proc(p: ^Path_Map($V)) -> int {return base.js_map_len(&p.m)}

@(private)
path_map_set :: proc(p: ^Path_Map($V), path: string, value: V) {
	if entry := base.js_map_get_ptr(&p.m, path); entry != nil {
		entry.value = value
		return
	}
	owned := strings.clone(path, path_map_allocator(p))
	base.js_map_set(&p.m, owned, Path_Map_Entry(V){owned, value})
}

// `path` may be the stored key itself; it is freed.
@(private)
path_map_delete :: proc(p: ^Path_Map($V), path: string) -> (value: V, ok: bool) #optional_ok {
	entry, found := base.js_map_delete(&p.m, path)
	if !found do return
	delete(entry.path, path_map_allocator(p))
	return entry.value, true
}

@(private)
path_map_clear :: proc(p: ^Path_Map($V)) {
	cursor: base.Js_Map_Cursor
	for _, entry in base.js_map_next(&p.m, &cursor) do delete(entry.path, path_map_allocator(p))
	base.js_map_clear(&p.m)
}

@(private)
path_map_destroy :: proc(p: ^Path_Map($V)) {
	path_map_clear(p)
	base.js_map_destroy(&p.m)
}

// Copies of the keys, so that the map can change while they are used.
@(private)
path_map_keys :: proc(p: ^Path_Map($V), allocator := context.temp_allocator) -> []string {
	keys := base.js_map_keys(&p.m, allocator)
	for &key in keys do key = strings.clone(key, allocator)
	return keys
}
