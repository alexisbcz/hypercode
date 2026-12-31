// Finds VS Code, Cursor and their relatives on this machine, and reads what could be imported. Only reads, on a worker; nothing is sent
// anywhere. Written for Hypercode; the places of the files are those of vscode/src/vs/platform/environment/node/userDataPath.js (MIT).
package wb_settings

import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:extensions"
import wb "hc:workbench"

@(private)
Theme_Package :: struct {
	folder:  string, // absolute
	title:   string,
	colors:  int,
	icons:   int,
	current: bool, // the settings of the installation use a theme of it
}

@(private)
Snippet_Copy :: struct {
	name, text: string,
}

// Settings, shortcuts and snippets of one program, or of one profile in it.
@(private)
Installation :: struct {
	label:              string, // "Cursor", "VS Code, profile Work"
	settings:           string, // the texts of the files; "" = there is none
	keybindings:        string,
	setting_count:      int,
	keybinding_count:   int,
	settings_broken:    bool, // has errors, and is not imported
	keybindings_broken: bool,
	snippets:           []Snippet_Copy,
	themes:             []Theme_Package,
}

@(private)
Import_Scan :: struct {
	arena: ^Answer_Arena, // holds the scan too
	list:  []Installation,
}

@(private)
import_scan_destroy :: proc(s: ^Import_Scan) {if s != nil do answer_arena_destroy(s.arena)}

@(private = "file")
Program :: struct {
	name, data_name, extensions, app: string,
}

@(private = "file", rodata)
PROGRAMS := [?]Program {
	{"VS Code", "Code", ".vscode/extensions", "Visual Studio Code"},
	{"Cursor", "Cursor", ".cursor/extensions", "Cursor"},
	{"VS Code Insiders", "Code - Insiders", ".vscode-insiders/extensions", "Visual Studio Code - Insiders"},
	{"VSCodium", "VSCodium", ".vscode-oss/extensions", "VSCodium"},
}

@(private = "file")
MAX_TEXT :: 16 * 1024 * 1024

@(private = "file")
read_text :: proc(path: string, allocator := context.temp_allocator) -> string {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil || info.type != .Regular || info.size > MAX_TEXT do return ""
	bytes, read_err := os.read_entire_file(path, allocator)
	return strip_bom(string(bytes)) if read_err == nil else ""
}

@(private)
parse_strictly :: proc(text: string) -> (root: base.Js_Value, ok: bool) {
	errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
	root = base.json_parse(to16(text), &errors, {allow_trailing_comma = true, allow_empty_content = true}, context.temp_allocator)
	return root, len(errors) == 0
}

// On a worker.
@(private)
import_scan :: proc(home: string) -> ^Import_Scan {
	arena := answer_arena_create()
	a := answer_arena_allocator(arena)
	scan := new(Import_Scan, a)
	scan.arena = arena
	list := make([dynamic]Installation, a)
	for p in PROGRAMS {
		root: string
		when ODIN_OS == .Darwin do root = joined(home, "/Library/Application Support/", p.data_name, "/User")
		else when ODIN_OS == .Windows do root = joined(home, "/AppData/Roaming/", p.data_name, "/User")
		else do root = joined(home, "/.config/", p.data_name, "/User")
		if !os.is_directory(root) do continue
		packages := theme_packages(joined(home, "/", p.extensions), a)
		built_in: []Theme_Package
		when ODIN_OS == .Darwin {
			for apps in ([?]string{"/Applications", joined(home, "/Applications")}) do if built_in == nil do built_in = theme_packages(joined(apps, "/", p.app, ".app/Contents/Resources/app/extensions"), a)
		}
		add_installation(&list, root, p.name, packages, built_in, a)
		// Profiles have their own files in User/profiles/<location>
		storage, _ := parse_strictly(read_text(joined(root, "/globalStorage/storage.json")))
		o, _ := storage.(^base.Js_Object)
		if o == nil do continue
		profiles := base.js_object_get(o, "userDataProfiles").(^base.Js_Array) or_continue
		for v in profiles.items {
			profile := v.(^base.Js_Object) or_continue
			location, name := wb.sh_text(base.js_object_get(profile, "location")), wb.sh_text(base.js_object_get(profile, "name"))
			if location == "" || name == "" || strings.contains_any(location, "/\\") || location[0] == '.' do continue
			add_installation(&list, joined(root, "/profiles/", location), joined(p.name, ", profile ", name), packages, built_in, a)
		}
	}
	scan.list = list[:]
	return scan
}

@(private = "file")
add_installation :: proc(list: ^[dynamic]Installation, folder, label: string, packages, built_in: []Theme_Package, a := context.allocator) {
	i := Installation{label = strings.clone(label, a), settings = read_text(joined(folder, "/settings.json"), a), keybindings = read_text(joined(folder, "/keybindings.json"), a)}
	settings, settings_ok := parse_strictly(i.settings)
	i.settings_broken = !settings_ok
	names := make([dynamic]string, context.temp_allocator)
	if o, is_object := settings.(^base.Js_Object); is_object {
		i.setting_count = base.js_map_len(&o.props)
		for key in ([?]string{"workbench.colorTheme", "workbench.preferredDarkColorTheme", "workbench.preferredLightColorTheme", "workbench.iconTheme"}) {
			if name := wb.sh_text(base.js_object_get(o, key)); name != "" do append(&names, name)
		}
	}
	keybindings, keybindings_ok := parse_strictly(i.keybindings)
	i.keybindings_broken = !keybindings_ok
	if items, is_list := keybindings.(^base.Js_Array); is_list do i.keybinding_count = len(items.items)

	snippets := make([dynamic]Snippet_Copy, a)
	entries, _ := os.read_all_directory_by_path(joined(folder, "/snippets"), context.temp_allocator)
	slice.sort_by(entries, proc(x, y: os.File_Info) -> bool {return x.name < y.name})
	for e in entries {
		if e.name[0] == '.' || !strings.has_suffix(e.name, ".json") && !strings.has_suffix(e.name, SNIPPETS_EXTENSION) do continue
		text := read_text(joined(folder, "/snippets/", e.name), a)
		root, ok := parse_strictly(text)
		o, is_object := root.(^base.Js_Object)
		if ok && is_object && base.js_map_len(&o.props) > 0 do append(&snippets, Snippet_Copy{strings.clone(e.name, a), text})
	}
	i.snippets = snippets[:]

	// Installed extensions are all offered, those that come with the program only when they are in use
	themes := make([dynamic]Theme_Package, a)
	for source, pass in ([?][]Theme_Package{packages, built_in}) do for p in source {
		x := p
		if len(names) > 0 do x.current = package_has(p.folder, names[:])
		if pass == 0 || x.current do append(&themes, x)
	}
	i.themes = themes[:]
	if i.settings != "" || i.keybindings != "" || len(i.snippets) > 0 do append(list, i)
}

@(private = "file")
manifest_of :: proc(folder: string) -> (manifest, texts: ^base.Js_Object) {
	root, _ := parse_strictly(read_text(joined(folder, "/package.json")))
	manifest, _ = root.(^base.Js_Object)
	if manifest == nil do return
	nls, _ := parse_strictly(read_text(joined(folder, "/package.nls.json")))
	texts, _ = nls.(^base.Js_Object)
	return
}

@(private = "file")
themes_in :: proc(manifest: ^base.Js_Object, point: string) -> []base.Js_Value {
	contributes, ok := base.js_object_get(manifest, "contributes").(^base.Js_Object)
	if !ok do return nil
	list, is_list := base.js_object_get(contributes, point).(^base.Js_Array)
	return list.items[:] if is_list else nil
}

@(private = "file")
package_has :: proc(folder: string, names: []string) -> bool {
	manifest, texts := manifest_of(folder)
	if manifest == nil do return false
	for point in ([?]string{"themes", "iconThemes"}) do for v in themes_in(manifest, point) {
		o := v.(^base.Js_Object) or_continue
		if slice.contains(names, wb.sh_text(base.js_object_get(o, "id"))) || slice.contains(names, extensions.translated(texts, wb.sh_text(base.js_object_get(o, "label")))) do return true
	}
	return false
}

// The extensions of a folder that have themes.
@(private = "file")
theme_packages :: proc(folder: string, a := context.allocator) -> []Theme_Package {
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil do return nil
	slice.sort_by(entries, proc(x, y: os.File_Info) -> bool {return x.name < y.name})
	// Extensions that wait for being deleted
	obsolete, _ := parse_strictly(read_text(joined(folder, "/.obsolete")))
	gone, _ := obsolete.(^base.Js_Object)
	out := make([dynamic]Theme_Package, a)
	places := make(map[string]int, context.temp_allocator)
	for e in entries {
		if e.name[0] == '.' || gone != nil && wb.sh_json_bool(gone, e.name) do continue
		path := joined(folder, "/", e.name)
		if !os.is_directory(path) do continue
		manifest, texts := manifest_of(path)
		if manifest == nil do continue
		p := Theme_Package{colors = len(themes_in(manifest, "themes")), icons = len(themes_in(manifest, "iconThemes"))}
		if p.colors + p.icons == 0 do continue
		title := extensions.translated(texts, wb.sh_text(base.js_object_get(manifest, "displayName")))
		if title == "" do title = wb.sh_text(base.js_object_get(manifest, "name"))
		p.title, p.folder = strings.clone(title if title != "" else e.name, a), strings.clone(path, a)
		// Of several versions the one that was unpacked last
		id := joined(wb.sh_text(base.js_object_get(manifest, "publisher")), ".", wb.sh_text(base.js_object_get(manifest, "name")))
		if at, seen := places[id]; seen {
			old, old_err := os.stat(out[at].folder, context.temp_allocator)
			new_, new_err := os.stat(path, context.temp_allocator)
			if old_err == nil && new_err == nil && new_.modification_time._nsec > old.modification_time._nsec do out[at] = p
			continue
		}
		places[id] = len(out)
		append(&out, p)
	}
	return out[:]
}
