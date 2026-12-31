// Ported from pierre/packages/diffs/src/utils/{getFiletypeFromFileName,isDiffPlainText,isFilePlainText}.ts (Apache-2.0)
// Which language a file is highlighted as, by its name. Main thread only: the custom table can change.
package diffs

import "base:runtime"
import "core:log"
import "core:strings"

@(private = "file")
custom_file_types: map[string]Supported_Languages

// "text" when nothing matches.
get_filetype_from_file_name :: proc(file_name: string) -> Supported_Languages {
	if format := match_file_type(file_name); format != "" do return format
	// Special files are listed by their exact name (Dockerfile), but callers pass a path. Only when the path matched nothing,
	// so `docker/Dockerfile.ts` is still TypeScript.
	base_name := file_name[strings.last_index_any(file_name, "/\\") + 1:]
	if len(base_name) == len(file_name) do return "text"
	format := match_file_type(base_name)
	return format if format != "" else "text"
}

// Highlights files named or ending with `key` (without the dot) as `lang`. Returns whether that changed anything.
set_custom_extension :: proc(key: string, lang: Supported_Languages) -> bool {
	if existing, ok := custom_file_types[key]; ok {
		if existing == lang do return false
		log.warnf("set_custom_extension: overriding custom mapping for %q from %q to %q", key, existing, lang)
		delete(existing, runtime.heap_allocator())
		custom_file_types[key] = strings.clone(lang, runtime.heap_allocator())
		return true
	}
	if custom_file_types == nil do custom_file_types = make(map[string]Supported_Languages, runtime.heap_allocator())
	custom_file_types[strings.clone(key, runtime.heap_allocator())] = strings.clone(lang, runtime.heap_allocator())
	return true
}

file_language :: proc(f: ^File_Contents) -> Supported_Languages {
	return f.lang if f.lang != "" else get_filetype_from_file_name(f.name)
}

// A rename can need two different languages.
diff_languages :: proc(d: ^File_Diff_Metadata) -> [Selection_Side]Supported_Languages {
	if d.lang != "" do return {.Deletions = d.lang, .Additions = d.lang}
	return {
		.Deletions = get_filetype_from_file_name(d.prev_name if d.prev_name != "" else d.name),
		.Additions = get_filetype_from_file_name(d.name),
	}
}

is_file_plain_text :: proc(f: ^File_Contents) -> bool {
	return file_language(f) == "text"
}

is_diff_plain_text :: proc(d: ^File_Diff_Metadata) -> bool {
	languages := diff_languages(d)
	// Upstream counts the old side as plain when there was no rename.
	return languages[.Additions] == "text" && (d.prev_name == "" || languages[.Deletions] == "text")
}

@(private = "file")
find_file_type :: proc(key: string) -> (Supported_Languages, bool) {
	if lang, ok := custom_file_types[key]; ok do return lang, true
	low, high := 0, len(FILE_TYPES)
	for low < high {
		middle := (low + high) / 2
		switch strings.compare(FILE_TYPES[middle].key, key) {
		case 0: return FILE_TYPES[middle].language, true
		case -1: low = middle + 1
		case: high = middle
		}
	}
	return "", false
}

// "" when nothing matches.
@(private = "file")
match_file_type :: proc(file_name: string) -> Supported_Languages {
	if lang, ok := find_file_type(file_name); ok do return lang
	// The longest compound extension (.blade.php, .component.ts): everything after the first dot of the last path part that
	// still has text on both sides of another dot. /\.([^/\\]+\.[^/\\]+)$/
	base_start := strings.last_index_any(file_name, "/\\") + 1
	for i in base_start ..< len(file_name) {
		if file_name[i] != '.' do continue
		rest := file_name[i + 1:]
		if len(rest) < 3 do break
		second := strings.index_byte(rest[1:], '.')
		if second < 0 || second + 2 >= len(rest) do break
		if lang, ok := find_file_type(rest); ok do return lang
		break
	}
	extension := file_name[strings.last_index_byte(file_name, '.') + 1:]
	if len(extension) == len(file_name) do extension = ""
	lang, _ := find_file_type(extension)
	return lang
}
