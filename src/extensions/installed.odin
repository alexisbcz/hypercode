// The folder of the installed extensions: one folder "publisher.name-version" each, and state.json with those that are switched off.
package extensions

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"

@(private = "file")
STATE_FILE :: "state.json"

Extension :: struct {
	using manifest: Manifest,
	folder:         string, // absolute
	folder_name:    string,
	readme:         string, // absolute path; "" = none
	changelog:      string,
	enabled:        bool,
	problem:        string, // why it is not used, although it is enabled; "" = fine
}

// One reading of the folder, in its own arena.
Extension_List :: struct {
	arena:    runtime.Arena,
	items:    []^Extension, // by name; each id once
	problems: []string, // about folders that are no extension
}

extension_list_destroy :: proc(l: ^Extension_List) {
	if l == nil do return
	runtime.arena_destroy(&l.arena)
	free(l, heap())
}

extension_list_find :: proc(l: ^Extension_List, id: string) -> ^Extension {
	if l != nil do for e in l.items do if id_equal(e.id, id) do return e
	return nil
}

// Blocks: for a worker, and once before the first window.
extension_list_read :: proc(extensions: string) -> ^Extension_List {
	l := new(Extension_List, heap())
	l.arena.backing_allocator = heap()
	a := runtime.arena_allocator(&l.arena)
	items, problems := make([dynamic]^Extension, a), make([dynamic]string, a)
	disabled := state_read(extensions)
	entries, _ := os.read_all_directory_by_path(extensions, context.temp_allocator)
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	next: for entry in entries {
		if strings.has_prefix(entry.name, ".") do continue
		folder := joined(extensions, "/", entry.name)
		if !os.is_directory(folder) do continue // follows links: the author of an extension may have one here
		text, ok := read_file(joined(folder, "/package.json"), MAX_MANIFEST)
		if !ok {
			append(&problems, strings.concatenate({"The folder '", entry.name, "' of the extensions has no readable package.json."}, a))
			continue
		}
		nls, _ := read_file(joined(folder, "/package.nls.json"), MAX_MANIFEST)
		manifest, why := manifest_parse(string(text), string(nls), a)
		if why != "" {
			append(&problems, strings.concatenate({"The extension in '", entry.name, "' cannot be used. ", why}, a))
			continue
		}
		e := new(Extension, a)
		e.manifest = manifest
		e.folder, e.folder_name = strings.clone(folder, a), strings.clone(entry.name, a)
		e.enabled = true
		for id in disabled do if id_equal(id, e.id) do e.enabled = false
		if manifest_has_code(&e.manifest) do e.problem = strings.clone(engine_problem(e.engine), a)
		files, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
		for f in files do switch strings.to_lower(f.name, context.temp_allocator) {
		case "readme.md", "readme", "readme.txt": if e.readme == "" || strings.has_suffix(f.name, ".md") do e.readme = strings.concatenate({folder, "/", f.name}, a)
		case "changelog.md", "changelog", "changelog.txt": if e.changelog == "" || strings.has_suffix(f.name, ".md") do e.changelog = strings.concatenate({folder, "/", f.name}, a)
		}
		// Two versions are only there after an update that was cut off
		for other, i in items do if id_equal(other.id, e.id) {
			if version_compare(other.version, e.version) < 0 do items[i] = e
			continue next
		}
		append(&items, e)
	}
	slice.stable_sort_by(items[:], proc(a, b: ^Extension) -> bool {return base.compare_ignore_case(a.display_name, b.display_name) < 0})
	l.items, l.problems = items[:], problems[:]
	return l
}

// ---- state.json

@(private = "file")
state_read :: proc(extensions: string) -> []string {
	text, ok := read_file(joined(extensions, "/", STATE_FILE), MAX_MANIFEST)
	if !ok do return nil
	return texts_of(parse_object(string(text)), "disabled", context.temp_allocator)
}

// Remembers which extensions are switched off. "" = done, else a text for people.
state_write :: proc(extensions: string, disabled: []string) -> (problem: string) {
	FAILED :: "The state of the extensions cannot be saved."
	a := context.temp_allocator
	o, list := base.js_object_create(a), base.js_array_create(a)
	for id in disabled do append(&list.items, base.js_string(id, a))
	base.js_object_set(o, "version", 1.0)
	base.js_object_set(o, "disabled", list)
	if err := os.make_directory_all(extensions, FOLDER_MODE); err != nil && err != .Exist do return FAILED
	target := hidden_name(extensions)
	if os.write_entire_file(target, base.js_value_stringify(o, allocator = a), FILE_MODE) != nil || os.rename(target, joined(extensions, "/", STATE_FILE)) != nil {
		os.remove(target)
		return FAILED
	}
	return ""
}

// ---- Removing

// Removes every version of an extension. "" = done, else a text for people.
extension_remove :: proc(extensions, id: string) -> (problem: string) {
	if !remove_versions(extensions, id, "") do return "Some files of the extension cannot be removed."
	// If it comes back one day, it is enabled
	disabled := state_read(extensions)
	kept := make([dynamic]string, context.temp_allocator)
	for x in disabled do if !id_equal(x, id) do append(&kept, x)
	return state_write(extensions, kept[:]) if len(kept) < len(disabled) else ""
}

// All folders of this extension except `keep`. The folders are hidden first, so that a half removed one is never read.
@(private)
remove_versions :: proc(extensions, id, keep: string) -> (ok: bool) {
	ok = true
	entries, err := os.read_all_directory_by_path(extensions, context.temp_allocator)
	if err != nil do return false
	prefix := strings.to_lower(joined(id, "-"), context.temp_allocator)
	for e in entries {
		if strings.equal_fold(e.name, keep) || strings.has_prefix(e.name, ".") do continue
		folder := joined(extensions, "/", e.name)
		text, readable := read_file(joined(folder, "/package.json"), MAX_MANIFEST)
		if readable {
			o := parse_object(string(text))
			if !id_equal(joined(text_of(o, "publisher"), ".", text_of(o, "name")), id) do continue
		} else {
			// Nothing to read any more: only the name tells whose it is
			lower := strings.to_lower(e.name, context.temp_allocator)
			if !strings.has_prefix(lower, prefix) || len(lower) == len(prefix) || lower[len(prefix)] < '0' || lower[len(prefix)] > '9' do continue
		}
		hidden := hidden_name(extensions)
		if os.rename(folder, hidden) != nil {
			ok = false
			continue
		}
		remove_entry(hidden)
	}
	return
}

// A link goes, not what it leads to.
@(private)
remove_entry :: proc(path: string) {
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil do return
	if info.type == .Directory do os.remove_all(path)
	else do os.remove(path)
}

// Hidden folders of installations that were cut off, once they are an hour old.
@(private)
remove_leftovers :: proc(extensions: string) {
	entries, err := os.read_all_directory_by_path(extensions, context.temp_allocator)
	if err != nil do return
	for e in entries do if strings.has_prefix(e.name, HIDDEN_PREFIX) && time.since(e.modification_time) > time.Hour do remove_entry(joined(extensions, "/", e.name))
}
