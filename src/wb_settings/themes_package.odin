// Copies the themes of a VS Code extension, packed (.vsix) or not, into the themes folder. Everything here runs on a worker and treats
// the extension as data: only files that its themes name are read, only below the package, and only plain files are written into a new
// folder. No program or script of it is written or run. Written for Hypercode.
package wb_settings

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "hc:base"
import wb "hc:workbench"

@(private = "file")
MAX_INCLUDES :: 10
@(private = "file")
MAX_FILES :: 10_000
@(private = "file")
MAX_BYTES :: 256 * 1024 * 1024

// Where the files of a package come from: an archive, or a folder.
@(private = "file")
Package_Source :: struct {
	folder:  string, // "" = the archive
	archive: []u8,
	entries: map[string]Zip_Entry, // by the path in the package
}

@(private = "file")
source_read :: proc(s: ^Package_Source, path: string) -> (data: []u8, problem: string) {
	a := context.temp_allocator
	if why := relative_path_problem(path); why != "" do return nil, joined("The file '", path, "' ", why, ".")
	if s.folder == "" {
		e, ok := s.entries[path]
		if !ok do return nil, joined("The file '", path, "' is missing.")
		bytes, why := zip_read(s.archive, e, a)
		return bytes, joined("The file '", path, "' ", why, ".") if why != "" else ""
	}
	full := joined(s.folder, "/", path)
	info, err := os.lstat(full, a)
	if err != nil do return nil, joined("The file '", path, "' is missing.")
	if info.type != .Regular do return nil, joined("'", path, "' is no plain file.")
	if info.size > MAX_UNPACKED_FILE do return nil, joined("The file '", path, "' is too large.")
	bytes, read_err := os.read_entire_file(full, a)
	return bytes, joined("The file '", path, "' cannot be read.") if read_err != nil else ""
}

// `path` as seen from the folder of `from`, from the root of the package. false when it leads out of it.
@(private = "file")
resolve_in_package :: proc(from, path: string) -> (out: string, ok: bool) {
	text, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	if text == "" || text[0] == '/' || text[0] == '~' || strings.contains_rune(text, ':') do return
	parts := make([dynamic]string, context.temp_allocator)
	add :: proc(parts: ^[dynamic]string, text: string) -> bool {
		rest := text
		for part in strings.split_iterator(&rest, "/") {
			switch part {
			case "", ".":
			case "..":
				if len(parts) == 0 do return false
				pop(parts)
			case: append(parts, part)
			}
		}
		return true
	}
	if slash := strings.last_index_byte(from, '/'); slash >= 0 && !add(&parts, from[:slash]) do return
	if !add(&parts, text) || len(parts) == 0 do return
	out = strings.join(parts[:], "/", context.temp_allocator)
	return out, relative_path_problem(out) == ""
}

@(private = "file")
parse_object :: proc(data: []u8) -> ^base.Js_Object {
	errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
	o, _ := base.json_parse(to16(strip_bom(string(data))), &errors, {allow_trailing_comma = true}, context.temp_allocator).(^base.Js_Object)
	return o
}

// ---------------------------------------------------------------------------------------------------------------------
// Collecting

@(private = "file")
Collected :: struct {
	source: ^Package_Source,
	files:  base.Js_Map(string, []u8), // what will be written
	bytes:  int,
}

@(private = "file")
collect :: proc(c: ^Collected, path: string) -> (data: []u8, problem: string) {
	if known, ok := base.js_map_get(&c.files, path); ok do return known, ""
	data, problem = source_read(c.source, path)
	if problem != "" do return nil, problem
	c.bytes += len(data)
	if c.bytes > MAX_BYTES || base.js_map_len(&c.files) >= MAX_FILES do return nil, "The package is too large."
	base.js_map_set(&c.files, path, data)
	return data, ""
}

@(private = "file")
collect_color_theme :: proc(c: ^Collected, path: string, depth := 0) -> string {
	if strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".tmtheme") do return joined("'", path, "' is a TextMate file, which Hypercode cannot read.")
	if depth > MAX_INCLUDES do return joined("'", path, "' includes itself.")
	data, problem := collect(c, path)
	if problem != "" do return problem
	o := parse_object(data)
	if o == nil do return joined("The file '", path, "' is not valid JSON.")
	include := wb.sh_text(base.js_object_get(o, "include"))
	is_theme := include != ""
	for key in ([?]string{"colors", "tokenColors", "settings", "semanticTokenColors"}) do is_theme |= base.js_object_has(o, key)
	if !is_theme do return joined("The file '", path, "' is no color theme.")
	if include == "" do return ""
	next, ok := resolve_in_package(path, include)
	if !ok do return joined("'", path, "' includes a file outside of its folder.")
	return collect_color_theme(c, next, depth + 1)
}

@(private = "file")
collect_icon_theme :: proc(c: ^Collected, path: string) -> string {
	data, problem := collect(c, path)
	if problem != "" do return problem
	o := parse_object(data)
	if o == nil do return joined("The file '", path, "' is not valid JSON.")
	definitions, has := base.js_object_get(o, "iconDefinitions").(^base.Js_Object)
	if !has do return joined("The file '", path, "' is no icon theme.")
	// A picture that is missing only leaves a gap, a path that leads out of the package stops everything
	take :: proc(c: ^Collected, from, path: string) -> string {
		if path == "" do return ""
		full, ok := resolve_in_package(from, path)
		if !ok do return joined("'", from, "' names a file outside of the package: '", path, "'.")
		if extension := strings.to_lower(base.path_extname(full), context.temp_allocator); !is_picture_or_font(extension) do return ""
		_, why := collect(c, full)
		return why if why == "The package is too large." else ""
	}
	cursor: base.Js_Map_Cursor
	for _, v in base.js_map_next(&definitions.props, &cursor) {
		d := v.(^base.Js_Object) or_continue
		for key in ([?]string{"iconPath", "iconMaskPath"}) do if why := take(c, path, wb.sh_text(base.js_object_get(d, key))); why != "" do return why
	}
	if fonts, is_list := base.js_object_get(o, "fonts").(^base.Js_Array); is_list do for f in fonts.items {
		font := f.(^base.Js_Object) or_continue
		sources := base.js_object_get(font, "src").(^base.Js_Array) or_continue
		for s in sources.items {
			source := s.(^base.Js_Object) or_continue
			if why := take(c, path, wb.sh_text(base.js_object_get(source, "path"))); why != "" do return why
		}
	}
	return ""
}

@(private = "file")
is_picture_or_font :: proc(extension: string) -> bool {
	switch extension {
	case ".svg", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".ico", ".woff", ".woff2", ".ttf", ".otf": return true
	}
	return false
}

// ---------------------------------------------------------------------------------------------------------------------
// The result

@(private)
Installed_Package :: struct {
	name:    string, // for people
	folder:  string, // its entry in the themes folder; "" = nothing was installed
	problem: string, // why; also when only some themes could be used
}

@(private)
installed_package_destroy :: proc(p: Installed_Package) {
	delete(p.name, heap())
	delete(p.folder, heap())
	delete(p.problem, heap())
}

// Strings of the heap.
@(private = "file")
result :: proc(name, folder, problem: string) -> Installed_Package {
	return {strings.clone(name, heap()), strings.clone(folder, heap()), strings.clone(problem, heap())}
}

// A name for a folder or file: letters, digits, and "._-" inside.
@(private = "file")
plain_name :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in text {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-': strings.write_rune(&b, c)
		case '.': if strings.builder_len(b) > 0 do strings.write_rune(&b, c)
		case: strings.write_rune(&b, '-')
		}
		if strings.builder_len(b) >= 100 do break
	}
	return strings.trim_right(strings.to_string(b), ".")
}

@(private = "file")
unique: u64

@(private = "file")
hidden_name :: proc(themes: string) -> string {
	return fmt.tprintf("%s/.tmp-%x-%d", themes, time.to_unix_nanoseconds(time.now()), sync.atomic_add(&unique, 1))
}

// Writes the files into a new folder, and puts it in the place of `name` when all are there.
@(private = "file")
write_package :: proc(c: ^Collected, themes, name: string, manifest: string) -> string {
	os.make_directory_all(themes)
	target := hidden_name(themes)
	if err := os.make_directory(target); err != nil do return "The themes folder cannot be written."
	done := false
	defer if !done do os.remove_all(target)
	cursor: base.Js_Map_Cursor
	for path, data in base.js_map_next(&c.files, &cursor) {
		if path == "package.json" do continue
		// Was tested before it was read; here it matters
		if relative_path_problem(path) != "" do return joined("'", path, "' cannot be written.")
		if slash := strings.last_index_byte(path, '/'); slash >= 0 {
			if err := os.make_directory_all(joined(target, "/", path[:slash])); err != nil && err != .Exist do return joined("'", path, "' cannot be written.")
		}
		full := joined(target, "/", path)
		if os.exists(full) do return joined("The package has '", path, "' twice.") // only with other upper case letters
		if os.write_entire_file(full, data) != nil do return joined("'", path, "' cannot be written.")
	}
	if os.write_entire_file(joined(target, "/package.json"), manifest) != nil do return "The file package.json cannot be written."

	place := joined(themes, "/", name)
	old := ""
	if _, err := os.lstat(place, context.temp_allocator); err == nil {
		old = hidden_name(themes)
		if os.rename(place, old) != nil do return "The old version cannot be replaced."
	}
	if os.rename(target, place) != nil {
		if old != "" do os.rename(old, place)
		return "The themes folder cannot be written."
	}
	done = true
	if old != "" do os.remove_all(old)
	return ""
}

// Other versions of the same package: "publisher.name-" and a number. They would show every theme twice.
@(private = "file")
remove_other_versions :: proc(themes, id, keep: string) {
	entries, err := os.read_all_directory_by_path(themes, context.temp_allocator)
	if err != nil do return
	prefix := joined(id, "-")
	for e in entries {
		if e.type != .Directory || e.name == keep || !strings.has_prefix(e.name, prefix) || len(e.name) == len(prefix) do continue
		if c := e.name[len(prefix)]; c < '0' || c > '9' do continue
		manifest, read_err := os.read_entire_file(joined(themes, "/", e.name, "/package.json"), context.temp_allocator)
		if read_err != nil do continue
		o := parse_object(manifest)
		if o != nil && joined(plain_name(wb.sh_text(base.js_object_get(o, "publisher"))), ".", plain_name(wb.sh_text(base.js_object_get(o, "name")))) == id do os.remove_all(joined(themes, "/", e.name))
	}
}

@(private = "file")
manifest_text :: proc(o: ^base.Js_Object) -> string {
	return joined(base.json_to_formatted_string(o, {insert_spaces = false}, context.temp_allocator), "\n")
}

// Installs the themes of a package. `themes` is the themes folder.
@(private = "file")
install_package :: proc(s: ^Package_Source, themes, fallback_name: string) -> Installed_Package {
	bytes, problem := source_read(s, "package.json")
	if problem != "" do return result(fallback_name, "", problem)
	o := parse_object(bytes)
	if o == nil do return result(fallback_name, "", "The file package.json is not valid JSON.")
	publisher, short, version := wb.sh_text(base.js_object_get(o, "publisher")), wb.sh_text(base.js_object_get(o, "name")), wb.sh_text(base.js_object_get(o, "version"))
	if short == "" do short = fallback_name
	texts: ^base.Js_Object
	if nls, why := source_read(s, "package.nls.json"); why == "" do texts = parse_object(nls)
	title := translated(texts, wb.sh_text(base.js_object_get(o, "displayName")))
	if title == "" do title = short

	a := context.temp_allocator
	c := Collected{source = s}
	base.js_map_init(&c.files, a)
	contributes, _ := base.js_object_get(o, "contributes").(^base.Js_Object)
	kept := base.js_object_create(a)
	problems := make([dynamic]string, a)
	count := 0
	for point in ([?]string{"themes", "iconThemes"}) {
		if contributes == nil do break
		list, is_list := base.js_object_get(contributes, point).(^base.Js_Array)
		if !is_list do continue
		out := base.js_array_create(a)
		for v in list.items {
			theme := v.(^base.Js_Object) or_continue
			label := translated(texts, wb.sh_text(base.js_object_get(theme, "label")))
			id := wb.sh_text(base.js_object_get(theme, "id"))
			if label == "" do label = id
			path, ok := resolve_in_package("", wb.sh_text(base.js_object_get(theme, "path")))
			if !ok {
				append(&problems, joined("The theme '", label, "' names a file outside of the package."))
				continue
			}
			why := collect_color_theme(&c, path) if point == "themes" else collect_icon_theme(&c, path)
			if why != "" {
				append(&problems, why)
				continue
			}
			clean := base.js_object_create(a)
			if id != "" do base.js_object_set(clean, "id", id)
			base.js_object_set(clean, "label", label)
			if ui := wb.sh_text(base.js_object_get(theme, "uiTheme")); ui != "" do base.js_object_set(clean, "uiTheme", ui)
			base.js_object_set(clean, "path", path)
			append(&out.items, clean)
			count += 1
		}
		if len(out.items) > 0 do base.js_object_set(kept, point, out)
	}
	notes := strings.join(problems[:], " ", a)
	if count == 0 do return result(title, "", notes if notes != "" else "It has no color or icon themes. Hypercode uses nothing else of VS Code extensions.")

	// Only what the shell needs: no scripts, no "main", no paths that were not tested
	manifest := base.js_object_create(a)
	base.js_object_set(manifest, "name", short)
	base.js_object_set(manifest, "publisher", publisher)
	base.js_object_set(manifest, "version", version)
	base.js_object_set(manifest, "displayName", title)
	for key in ([?]string{"license", "homepage"}) do if text := wb.sh_text(base.js_object_get(o, key)); text != "" do base.js_object_set(manifest, key, text)
	base.js_object_set(manifest, "contributes", kept)
	// The licence comes along
	for name in ([?]string{"LICENSE", "LICENSE.txt", "LICENSE.md", "LICENCE", "license.txt"}) do if license, why := source_read(s, name); why == "" {
		base.js_map_set(&c.files, "LICENSE.txt", license)
		break
	}
	id := joined(plain_name(publisher), ".", plain_name(short)) if plain_name(publisher) != "" else plain_name(short)
	if id == "" do id = "theme"
	folder := joined(id, "-", plain_name(version)) if plain_name(version) != "" else id
	if why := write_package(&c, themes, folder, manifest_text(manifest)); why != "" do return result(title, "", why)
	remove_other_versions(themes, id, folder)
	return result(title, folder, notes)
}

@(private)
translated :: proc(texts: ^base.Js_Object, text: string) -> string {
	if texts == nil || len(text) < 3 || text[0] != '%' || text[len(text) - 1] != '%' do return text
	#partial switch v in base.js_object_get(texts, text[1:len(text) - 1]) {
	case string: return v
	case ^base.Js_Object: if message := wb.sh_text(base.js_object_get(v, "message")); message != "" do return message
	}
	return text
}

// On a worker. A .vsix file.
@(private)
install_archive :: proc(path, themes: string) -> Installed_Package {
	name := base.path_basename(path)
	info, err := os.stat(path, context.temp_allocator)
	if err != nil || info.type != .Regular do return result(name, "", "The file cannot be read.")
	if info.size > MAX_ARCHIVE do return result(name, "", "The file is too large.")
	bytes, read_err := os.read_entire_file(path, heap())
	defer delete(bytes, heap())
	if read_err != nil do return result(name, "", "The file cannot be read.")
	entries, problem := zip_entries(bytes, context.temp_allocator)
	if problem != "" do return result(name, "", problem)
	s := Package_Source{archive = bytes}
	s.entries.allocator = context.temp_allocator
	for e in entries {
		// One bad name, and nothing of the archive is used: no tool for making extensions writes such names
		if why := relative_path_problem(strings.trim_suffix(e.name, "/")); why != "" do return result(name, "", joined("The archive is not safe: an entry ", why, "."))
		if e.is_link do return result(name, "", "The archive is not safe: it has links in it.")
		if e.is_folder || !strings.has_prefix(e.name, "extension/") do continue
		path_in := e.name[len("extension/"):]
		if path_in in s.entries do return result(name, "", "The archive is damaged: it has a file twice.")
		s.entries[path_in] = e
	}
	if "package.json" not_in s.entries do return result(name, "", "The file is no VS Code extension.")
	return install_package(&s, themes, strings.trim_suffix(name, ".vsix"))
}

// On a worker. An extension that VS Code has unpacked.
@(private)
install_unpacked :: proc(folder, themes: string) -> Installed_Package {
	s := Package_Source{folder = folder}
	return install_package(&s, themes, base.path_basename(folder))
}

// On a worker. A colour theme alone. With `include` it becomes a package with the files it needs.
@(private)
install_theme_file :: proc(path, themes: string) -> Installed_Package {
	name := base.path_basename(path)
	stem := name[:max(strings.last_index_byte(name, '.'), 0)]
	s := Package_Source{folder = base.path_dirname(path)}
	c := Collected{source = &s}
	base.js_map_init(&c.files, context.temp_allocator)
	if why := collect_color_theme(&c, name); why != "" do return result(name, "", why)
	id := plain_name(stem)
	if id == "" do id = "theme"
	data := base.js_map_get(&c.files, name) or_else nil
	if base.js_map_len(&c.files) == 1 {
		extension := ".jsonc" if strings.has_suffix(name, ".jsonc") else ".json"
		target := hidden_name(themes)
		os.make_directory_all(themes)
		if os.write_entire_file(target, data) != nil || os.rename(target, joined(themes, "/", id, extension)) != nil {
			os.remove(target)
			return result(name, "", "The themes folder cannot be written.")
		}
		return result(stem, joined(id, extension), "")
	}
	o := parse_object(data)
	label := wb.sh_text(base.js_object_get(o, "displayName"))
	if label == "" do label = wb.sh_text(base.js_object_get(o, "name"))
	if label == "" do label = stem
	a := context.temp_allocator
	theme, contributes, manifest, list := base.js_object_create(a), base.js_object_create(a), base.js_object_create(a), base.js_array_create(a)
	base.js_object_set(theme, "label", label)
	base.js_object_set(theme, "uiTheme", "vs" if strings.contains(wb.sh_text(base.js_object_get(o, "type")), "light") else "vs-dark")
	base.js_object_set(theme, "path", name)
	append(&list.items, theme)
	base.js_object_set(contributes, "themes", list)
	base.js_object_set(manifest, "name", stem)
	base.js_object_set(manifest, "contributes", contributes)
	if why := write_package(&c, themes, id, manifest_text(manifest)); why != "" do return result(name, "", why)
	return result(label, id, "")
}

// The entry that install_theme_file would replace, or "".
@(private)
theme_file_target :: proc(path, themes: string) -> string {
	name := base.path_basename(path)
	id := plain_name(name[:max(strings.last_index_byte(name, '.'), 0)])
	if id == "" do id = "theme"
	for entry in ([?]string{joined(id, ".jsonc") if strings.has_suffix(name, ".jsonc") else joined(id, ".json"), id}) do if os.exists(joined(themes, "/", entry)) do return entry
	return ""
}
