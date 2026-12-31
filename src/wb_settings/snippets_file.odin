// Snippet files of the user and of the open folders. Behaviour follows
// vscode/src/vs/workbench/contrib/snippets/browser/snippetsFile.ts (MIT).
package wb_settings

import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import contrib "hc:editor_contrib"
import wb "hc:workbench"

SNIPPETS_EXTENSION :: ".code-snippets"

@(private = "file")
MAX_SNIPPET_FILE :: 8 * 1024 * 1024

// Without a slash at the end. Temporary.
user_snippets_folder :: proc() -> string {return joined(wb.application().paths.user_data, "/snippets")}

Snippet_Source :: enum u8 {
	User,
	Workspace,
	Extension,
}

// Lives as long as its set.
Snippet :: struct {
	set:              ^Snippet_Set,
	is_file_template: bool,
	scopes:           []string, // language ids; empty = all
	name:             string,
	prefix:           string16,
	prefix_low:       string16,
	description:      string,
	body:             string16,
	source:           Snippet_Source,
	source_name:      string, // "User Snippet"
	id:               string, // "file/name", for the time of the last use
	include, exclude: []string,
	// Found out when first needed, see snippet_look_into
	is_examined:      bool,
	code:             string16, // the body, with unknown variables made to placeholders
	needs_clipboard:  bool,
	uses_selection:   bool,
}

Snippet_File :: struct {
	path:      string,
	source:    Snippet_Source,
	is_global: bool, // *.code-snippets: the snippets name their languages
	language:  string, // of the others
	extension: string, // the name of the extension it is from
	languages: []string, // that this extension names; empty = the snippets do it
	snippets:  []Snippet,
}

// All that was read at one time. Reference counted, main thread.
Snippet_Set :: struct {
	arena: ^Answer_Arena,
	refs:  int,
	files: []Snippet_File,
}

snippet_set_retain :: proc(set: ^Snippet_Set) -> ^Snippet_Set {
	if set != nil do set.refs += 1
	return set
}

snippet_set_release :: proc(set: ^Snippet_Set) {
	if set == nil do return
	set.refs -= 1
	if set.refs == 0 do answer_arena_destroy(set.arena) // the set is in it
}

@(private)
Snippet_Folder :: struct {
	path:   string,
	source: Snippet_Source,
}

@(private = "file")
Raw_File :: struct {
	path:   string,
	source: Snippet_Source,
	text:   string,
	extension: wb.Extension_Snippets,
}

// The files with their texts, before they are parsed.
@(private)
Raw_Snippets :: struct {
	arena: ^Answer_Arena,
	files: []Raw_File,
}

@(private)
raw_snippets_destroy :: proc(raw: ^Raw_Snippets) {
	if raw != nil do answer_arena_destroy(raw.arena) // raw is in it
}

// For another thread. Folders and files that are not there or cannot be read are left out.
@(private)
raw_snippets_read :: proc(folders: []Snippet_Folder, extensions: []wb.Extension_Snippets) -> ^Raw_Snippets {
	arena := answer_arena_create()
	a := answer_arena_allocator(arena)
	raw := new(Raw_Snippets, a)
	raw.arena = arena
	files := make([dynamic]Raw_File, a)
	for folder in folders {
		entries, err := os.read_all_directory_by_path(folder.path, context.temp_allocator)
		if err != nil do continue
		slice.sort_by(entries, proc(x, y: os.File_Info) -> bool {return x.name < y.name})
		for e in entries {
			is_global := strings.has_suffix(e.name, SNIPPETS_EXTENSION)
			if !is_global && (folder.source != .User || !strings.has_suffix(e.name, ".json")) do continue
			path := strings.concatenate({folder.path, "/", e.name}, a)
			info, stat_err := os.stat(path, context.temp_allocator) // follows links
			if stat_err != nil || info.type != .Regular || info.size > MAX_SNIPPET_FILE do continue
			bytes, read_err := os.read_entire_file(path, a)
			if read_err == nil do append(&files, Raw_File{path = path, source = folder.source, text = strip_bom(string(bytes))})
		}
	}
	for x in extensions {
		info, stat_err := os.stat(x.path, context.temp_allocator)
		if stat_err != nil || info.type != .Regular || info.size > MAX_SNIPPET_FILE do continue
		bytes, read_err := os.read_entire_file(x.path, a)
		if read_err == nil do append(&files, Raw_File{path = x.path, source = .Extension, text = strip_bom(string(bytes)), extension = x})
	}
	raw.files = files[:]
	return raw
}

// Parses what was read, and frees it. The caller gets the first reference.
@(private)
snippet_set_create :: proc(raw: ^Raw_Snippets) -> ^Snippet_Set {
	arena := raw.arena
	a := answer_arena_allocator(arena)
	set := new(Snippet_Set, a)
	set.arena, set.refs = arena, 1
	files := make([dynamic]Snippet_File, a)
	for f in raw.files {
		name := f.path[strings.last_index_byte(f.path, '/') + 1:]
		file := Snippet_File{path = f.path, source = f.source, is_global = f.source == .Extension || strings.has_suffix(name, SNIPPETS_EXTENSION)}
		file.extension, file.languages = f.extension.extension, f.extension.languages
		if !file.is_global do file.language = strings.trim_suffix(name, ".json")
		list := make([dynamic]Snippet, a)
		errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
		root := base.json_parse(to16(f.text), &errors, {allow_trailing_comma = true, allow_empty_content = true}, a)
		if o, ok := root.(^base.Js_Object); ok {
			cursor: base.Js_Map_Cursor
			for key, value in base.js_map_next(&o.props, &cursor) {
				inner := value.(^base.Js_Object) or_continue
				if base.js_object_get(inner, "body") != nil {
					add_snippets(set, &file, &list, key, inner)
					continue
				}
				// An older form: groups by scope
				group: base.Js_Map_Cursor
				for name_in_group, template in base.js_map_next(&inner.props, &group) {
					if t, is_object := template.(^base.Js_Object); is_object do add_snippets(set, &file, &list, name_in_group, t)
				}
			}
		}
		file.snippets = list[:]
		append(&files, file)
	}
	set.files = files[:]
	return set
}

@(private = "file")
texts_of :: proc(value: base.Js_Value, allocator := context.temp_allocator) -> []string {
	#partial switch v in value {
	case string:
		if v == "" do return nil
		out := make([]string, 1, allocator)
		out[0] = v
		return out
	case ^base.Js_Array:
		out := make([dynamic]string, allocator)
		for item in v.items do if s, ok := item.(string); ok && s != "" do append(&out, s)
		return out[:]
	}
	return nil
}

@(private = "file")
lines_of :: proc(value: base.Js_Value) -> string {
	#partial switch v in value {
	case string: return v
	case ^base.Js_Array:
		out := make([dynamic]string, context.temp_allocator)
		for item in v.items do append(&out, item.(string) or_else "")
		return strings.join(out[:], "\n", context.temp_allocator)
	}
	return ""
}

@(private = "file")
add_snippets :: proc(set: ^Snippet_Set, file: ^Snippet_File, list: ^[dynamic]Snippet, name: string, o: ^base.Js_Object) {
	a := answer_arena_allocator(set.arena)
	body := lines_of(base.js_object_get(o, "body"))
	if body == "" do return
	s := Snippet {
		set = set, name = strings.clone(name, a), body = base.string_to_utf16(body, a), source = file.source, description = strings.clone(lines_of(base.js_object_get(o, "description")), a),
		is_file_template = wb.sh_json_bool(o, "isFileTemplate"), include = texts_of(base.js_object_get(o, "include"), a), exclude = texts_of(base.js_object_get(o, "exclude"), a),
	}
	s.source_name = file.extension if file.source == .Extension else "Workspace Snippet" if file.source == .Workspace else "Global User Snippet" if file.is_global else "User Snippet"
	s.id = strings.concatenate({file.extension, "/" if file.extension != "" else "", file.path[strings.last_index_byte(file.path, '/') + 1:], "/", name}, a)
	scopes := make([dynamic]string, a)
	if !file.is_global do append(&scopes, file.language)
	else if len(file.languages) > 0 do append(&scopes, ..file.languages)
	else do for part in strings.split(wb.sh_text(base.js_object_get(o, "scope")), ",", context.temp_allocator) do if scope := strings.trim_space(part); scope != "" do append(&scopes, strings.clone(scope, a))
	s.scopes = scopes[:]
	prefixes := texts_of(base.js_object_get(o, "prefix"))
	if len(prefixes) == 0 {
		append(list, s)
		return
	}
	for prefix in prefixes {
		s.prefix = base.string_to_utf16(prefix, a)
		s.prefix_low = base.text_to_lower_case(s.prefix, a)
		append(list, s)
	}
}

// Fills in `code`, `needs_clipboard` and `uses_selection`.
@(private)
snippet_look_into :: proc(s: ^Snippet) {
	if s.is_examined do return
	s.is_examined = true
	s.code = s.body
	parsed := contrib.snippet_parser_parse(s.body, allocator = context.temp_allocator)
	highest: f64 = 0
	for p in contrib.snippet_placeholders(parsed) do highest = max(highest, p.index)
	numbers := make(map[string]f64, context.temp_allocator)
	is_bogus := false
	stack := make([dynamic]^contrib.Snippet_Marker, context.temp_allocator)
	#reverse for child in parsed.children do append(&stack, child)
	for len(stack) > 0 {
		marker := pop(&stack)
		if marker.kind != .Variable {
			#reverse for child in marker.children do append(&stack, child)
			continue
		}
		name := to8(marker.value)
		if len(marker.children) == 0 && !slice.contains(contrib.SNIPPET_KNOWN_VARIABLE_NAMES[:], name) {
			// `${foo}` is no variable: it becomes `${1:foo}`
			index, seen := numbers[name]
			if !seen {
				highest += 1
				index = highest
				numbers[name] = index
			}
			placeholder := contrib.snippet_placeholder_create(index, context.temp_allocator)
			contrib.snippet_marker_append_child(placeholder, contrib.snippet_text_create(marker.value, context.temp_allocator))
			contrib.snippet_replace(parsed, marker, {placeholder})
			is_bogus = true
		}
		switch name {
		case "CLIPBOARD": s.needs_clipboard = true
		case "SELECTION", "TM_SELECTED_TEXT": s.uses_selection = true
		}
	}
	if is_bogus do s.code = contrib.snippet_marker_to_textmate_string(parsed, answer_arena_allocator(s.set.arena))
}

@(private)
snippet_is_for_file :: proc(s: ^Snippet, resource: base.Uri) -> bool {
	if len(s.include) == 0 && len(s.exclude) == 0 do return true
	path := base.uri_fs_path(resource, context.temp_allocator) if resource.scheme == base.SCHEMAS_FILE else resource.path
	name := path[strings.last_index_byte(path, '/') + 1:]
	fits :: proc(patterns: []string, path, name: string) -> bool {
		for p in patterns do if base.glob_match_pattern(p, path if strings.contains_rune(p, '/') else name, {ignore_case = true}) do return true
		return false
	}
	if fits(s.exclude, path, name) do return false
	return len(s.include) == 0 || fits(s.include, path, name)
}
