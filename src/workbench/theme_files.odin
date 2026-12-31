// The themes that the user installs: colour themes and themes for file icons, in the folder `Application_Paths.themes`. The layout of
// that folder is described in docs/WORKBENCH.md. Behaviour follows
// vscode/src/vs/workbench/services/themes/common/themeExtensionPoints.ts (MIT).
package workbench

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "hc:base"
import "hc:platform"
import "hc:theming"

Installed_Theme_Kind :: enum u8 {
	Color,
	File_Icons,
}

// All strings live until the application ends.
Installed_Theme :: struct {
	kind:   Installed_Theme_Kind,
	name:   string, // the value of the settings
	label:  string, // for people
	path:   string, // of the theme file
	folder: string, // its entry in the themes folder: a file, or a folder with a package.json
	from_extension: bool, // `folder` is that of an installed extension instead
	scheme: Maybe(theming.Color_Scheme), // of a colour theme; nil = unknown, because the file is broken
}

// One reading of the folder. Lists stay until the end, because settings, pickers and loaders have their strings.
@(private)
Theme_List :: struct {
	arena:    runtime.Arena,
	themes:   []Installed_Theme,
	problems: []string, // files that nobody can use
	schemas:  Theme_Schemas,
}

@(private)
Theme_Schemas :: struct {
	all, dark, light, icons:                      []base.Js_Value,
	all_labels, dark_labels, light_labels, icon_labels: []string,
}

// Loaders run on workers, also while the application ends.
@(private = "file")
shared: struct {
	mutex: sync.Mutex,
	list:  ^Theme_List, // the newest
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading the folder

@(private = "file")
Scan :: struct {
	list:     ^Theme_List,
	a:        runtime.Allocator, // of the list
	themes:   [dynamic]Installed_Theme,
	problems: [dynamic]string,
	built_in: []theming.Theme_Descriptor, // their strings are constants
	in_extension: bool,
}

// Blocks. For a job, and once at startup. `extensions` are the folders of installed extensions.
@(private)
theme_list_read :: proc(folder: string, extensions: []string) -> ^Theme_List {
	l := sh_new(Theme_List)
	l.arena.backing_allocator = sh_heap()
	s := Scan{list = l, a = runtime.arena_allocator(&l.arena)}
	s.themes.allocator, s.problems.allocator = s.a, s.a
	s.built_in = theming.pierre_themes_create(context.temp_allocator).themes
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil && err != .Not_Exist do append(&s.problems, joined_in(s.a, "Cannot read the themes folder '", folder, "'."))
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		path := joined(folder, "/", e.name)
		if os.is_directory(path) do scan_package(&s, path, e.name) // follows links
		else if strings.has_suffix(e.name, ".json") || strings.has_suffix(e.name, ".jsonc") do scan_file(&s, path, e.name)
	}
	s.in_extension = true
	for path in extensions do scan_package(&s, path, base.path_basename(path))
	l.themes, l.problems = s.themes[:], s.problems[:]
	fill_schemas(&s)
	return l
}

@(private)
theme_list_destroy :: proc(l: ^Theme_List) {
	runtime.arena_destroy(&l.arena)
	free(l, sh_heap())
}

@(private = "file")
add_theme :: proc(s: ^Scan, theme: Installed_Theme) {
	t := theme
	taken :: proc(s: ^Scan, t: Installed_Theme, name: string) -> bool {
		for x in s.themes do if x.kind == t.kind && x.name == name do return true
		if t.kind == .File_Icons do return name == ICON_THEME_BUILT_IN || name == ICON_THEME_NONE
		for x in s.built_in do if x.name == name do return true
		return false
	}
	name, label := t.name, t.label
	if taken(s, t, name) {
		name = joined(t.name, " (", t.folder, ")")
		label = joined(t.label, " (", t.folder, ")")
		if taken(s, t, name) do name = joined(t.name, " (", t.folder, ", ", base.path_basename(t.path), ")")
		if taken(s, t, name) do return // the same file twice
	}
	t.name, t.label = strings.clone(name, s.a), strings.clone(label, s.a)
	t.path, t.folder = strings.clone(t.path, s.a), strings.clone(t.folder, s.a)
	append(&s.themes, t)
}

// A colour theme alone. Its name is that of the file; a "displayName" or "name" in it is the label.
@(private = "file")
scan_file :: proc(s: ^Scan, path, name: string) {
	stem := name[:strings.last_index_byte(name, '.')]
	out := Installed_Theme{kind = .Color, name = stem, label = stem, path = path, folder = name}
	theme, err := theming.theme_load_file(path, allocator = sh_heap())
	defer theming.theme_destroy(theme)
	defer base.error_destroy(err)
	if err == nil {
		if theme.display_name != "" do out.label = theme.display_name
		else if theme.name != "" do out.label = theme.name
		// Most files do not say their type, and then count as dark
		out.scheme = .Dark if theme.type == .Dark && theming.is_dark_surface(theme.bg, theme.fg) else .Light
	}
	add_theme(s, out)
}

// An unpacked extension of VS Code: package.json with "contributes". An archive (.vsix) has it in a folder named "extension".
@(private = "file")
scan_package :: proc(s: ^Scan, path, name: string) {
	a := context.temp_allocator
	root := path
	if !os.exists(joined(root, "/package.json")) {
		if !os.exists(joined(path, "/extension/package.json")) do return
		root = joined(path, "/extension")
	}
	manifest, ok := read_json(joined(root, "/package.json"))
	if !ok {
		append(&s.problems, joined_in(s.a, "The file package.json of the theme '", name, "' is broken."))
		return
	}
	contributes, has := base.js_object_get(manifest, "contributes").(^base.Js_Object)
	if !has do return
	texts, _ := read_json(joined(root, "/package.nls.json"))
	translate :: proc(texts: ^base.Js_Object, text: string) -> string {
		if texts == nil || len(text) < 3 || text[0] != '%' || text[len(text) - 1] != '%' do return text
		#partial switch v in base.js_object_get(texts, text[1:len(text) - 1]) {
		case string: return v
		case ^base.Js_Object: if message := sh_text(base.js_object_get(v, "message")); message != "" do return message
		}
		return text
	}
	points := [Installed_Theme_Kind]string{.Color = "themes", .File_Icons = "iconThemes"}
	for point, kind in points {
		list, is_list := base.js_object_get(contributes, point).(^base.Js_Array)
		if !is_list do continue
		for v in list.items {
			o, is_object := v.(^base.Js_Object)
			if !is_object do continue
			id, file := sh_text(base.js_object_get(o, "id")), sh_text(base.js_object_get(o, "path"))
			label := translate(texts, sh_text(base.js_object_get(o, "label")))
			if id == "" do id = label
			if label == "" do label = id
			if id == "" || file == "" do continue
			full, _ := filepath.clean(joined(root, "/", file), a)
			if base.IS_WINDOWS do full = base.path_normalize(full, a)
			t := Installed_Theme{kind = kind, name = id, label = label, path = full, folder = name, from_extension = s.in_extension}
			if s.in_extension && !strings.has_prefix(full, joined(root, "/")) do continue // an extension only has its own files
			if kind == .Color {
				base_theme := sh_text(base.js_object_get(o, "uiTheme"))
				t.scheme = .Light if base_theme == "vs" || base_theme == "hc-light" else .Dark
				if strings.has_suffix(strings.to_lower(file, a), ".tmtheme") {
					if !s.in_extension do append(&s.problems, joined_in(s.a, "The color theme '", label, "' is a TextMate file, which Hypercode cannot read."))
					continue
				}
			}
			add_theme(s, t)
		}
	}
}

// In the temp allocator.
@(private)
read_json :: proc(path: string) -> (root: ^base.Js_Object, ok: bool) {
	a := context.temp_allocator
	bytes, err := os.read_entire_file(path, a)
	if err != nil do return
	errors := make([dynamic]base.Json_Parse_Error, a)
	root, ok = base.json_parse(strings.trim_prefix(string(bytes), "\ufeff"), &errors, {allow_trailing_comma = true}, a).(^base.Js_Object)
	return root, ok && len(errors) == 0
}

@(private = "file")
fill_schemas :: proc(s: ^Scan) {
	Names :: struct {
		values: [dynamic]base.Js_Value,
		labels: [dynamic]string,
	}
	add :: proc(n: ^Names, value, label: string) {
		append(&n.values, base.Js_Value(value))
		append(&n.labels, label)
	}
	all, dark, light, icons: Names
	for n in ([?]^Names{&all, &dark, &light, &icons}) do n.values.allocator, n.labels.allocator = s.a, s.a
	for x in s.built_in {
		add(&all, x.name, x.display_name)
		add(&dark if x.color_scheme == .Dark else &light, x.name, x.display_name)
	}
	add(&icons, ICON_THEME_BUILT_IN, "Hypercode")
	add(&icons, ICON_THEME_NONE, "None")
	for t in s.themes {
		if t.kind == .File_Icons {
			add(&icons, t.name, t.label)
			continue
		}
		add(&all, t.name, t.label)
		if t.scheme != .Light do add(&dark, t.name, t.label)
		if t.scheme != .Dark do add(&light, t.name, t.label)
	}
	s.list.schemas = {all.values[:], dark.values[:], light.values[:], icons.values[:], all.labels[:], dark.labels[:], light.labels[:], icons.labels[:]}
}

// ---------------------------------------------------------------------------------------------------------------------
// The newest list

// Takes the list over: loaders, settings and pickers use it from now on.
@(private)
theme_list_set :: proc(t: ^Theme_Manager, l: ^Theme_List) {
	append(&t.lists, l)
	sync.lock(&shared.mutex)
	shared.list = l
	sync.unlock(&shared.mutex)

	clear(&t.known)
	for x in t.catalog.themes do append(&t.known, x)
	for x in l.themes do if x.kind == .Color do append(&t.known, theming.Theme_Descriptor{name = x.name, display_name = x.label, color_scheme = x.scheme})

	registry_ := platform.get_configuration_registry()
	properties := platform.configuration_registry_get_configuration_properties(registry_)
	set :: proc(properties: ^base.Js_Map(string, ^platform.Configuration_Property_Schema), key: string, values: []base.Js_Value, labels: []string) {
		if p := base.js_map_get(properties, key) or_else nil; p != nil do p.enum_, p.enum_item_labels = values, labels
	}
	s := l.schemas
	set(properties, "workbench.colorTheme", s.all, s.all_labels)
	set(properties, "workbench.preferredDarkColorTheme", s.dark, s.dark_labels)
	set(properties, "workbench.preferredLightColorTheme", s.light, s.light_labels)
	set(properties, "workbench.iconTheme", s.icons, s.icon_labels)
	platform.configuration_registry_notify_configuration_schema_updated(registry_)
}

@(private)
theme_lists_destroy :: proc(t: ^Theme_Manager) {
	sync.lock(&shared.mutex)
	shared.list = nil
	sync.unlock(&shared.mutex)
	for l in t.lists do theme_list_destroy(l)
	delete(t.lists)
	delete(t.known)
}

// The themes in the themes folder, as of the last reading. Those that come with the application are not among them.
application_installed_themes :: proc() -> []Installed_Theme {
	t := the_application.themes
	return t.lists[len(t.lists) - 1].themes if t != nil && len(t.lists) > 0 else nil
}

// The file of a theme, on any thread. The strings are clones.
@(private)
installed_theme_find :: proc(kind: Installed_Theme_Kind, name: string, allocator: runtime.Allocator) -> (theme: Installed_Theme, ok: bool) {
	sync.guard(&shared.mutex)
	if shared.list == nil do return
	for x in shared.list.themes do if x.kind == kind && x.name == name {
		theme = x
		theme.name, theme.label = strings.clone(x.name, allocator), strings.clone(x.label, allocator)
		theme.path, theme.folder = strings.clone(x.path, allocator), strings.clone(x.folder, allocator)
		return theme, true
	}
	return
}

// Loads the installed colour themes, on a worker.
@(private)
installed_theme_loader :: proc() -> theming.Theme_Loader {
	return {nil, proc(_: rawptr, name: string) -> (^theming.Theme, base.Error) {
		x, ok := installed_theme_find(.Color, name, context.temp_allocator)
		if !ok do return nil, base.error_format(.Error, "There is no color theme '%s'.", name)
		t, err := theming.theme_load_file(x.path, name, sh_heap())
		if err != nil do return nil, err
		t.display_name = strings.clone(x.label, theming.theme_allocator(t))
		if scheme, known := x.scheme.?; known && scheme != t.type do change_scheme(t, scheme)
		return t, nil
	}}
}

// The package says light, but the file says nothing and was resolved as dark, or the other way round.
@(private = "file")
change_scheme :: proc(t: ^theming.Theme, scheme: theming.Color_Scheme) {
	// Base colours that only come from the wrong scheme
	fg: string = "#333333" if t.type == .Light else "#bbbbbb"
	bg: string = "#fffffe" if t.type == .Light else "#1e1e1e"
	guessed := make([dynamic]string, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for id, value in base.js_map_next(&t.colors, &cursor) do if t.bg == bg && value == bg || t.fg == fg && value == fg do append(&guessed, id)
	for id in guessed do base.js_map_delete(&t.colors, id)
	if t.bg == bg do t.bg = ""
	if t.fg == fg do t.fg = ""
	t.type = scheme
	theming.theme_resolve(t)
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading it again

// Call it after files in the themes folder (`application().paths.themes`) were added, changed or removed. The lists of themes, the
// settings pages and what is on the screen follow. Resolves when everything is done, and never rejects: a broken file is reported with
// a notification, and the theme on the screen stays. To install a theme: write its files, call this, then set the setting.
application_reload_themes :: proc() -> ^base.Promise(struct{}) {
	t := the_application.themes
	out := base.promise_create(struct{})
	if t == nil { // before the first window; the start reads the folder anyway
		base.promise_resolve(out, struct{}{})
		return out
	}
	t.reload += 1
	Reload :: struct {
		folder:     string,
		extensions: []string,
		generation: int,
		out:        ^base.Promise(struct{}),
	}
	r := sh_new(Reload)
	r^ = {sh_clone(the_application.paths.themes), application_extension_contributions().theme_folders, t.reload, base.promise_retain(out)}
	read := base.promise_from_job(r, proc(data: rawptr, _: ^base.Job) -> (^Theme_List, base.Error) {
		r := (^Reload)(data)
		return theme_list_read(r.folder, r.extensions), nil
	})
	defer base.promise_release(read)
	_ = sh_then(read, r, proc(data: rawptr, l: ^Theme_List, err: base.Error) {
		r := (^Reload)(data)
		if l == nil do return
		t := the_application.themes if the_application != nil else nil
		if t == nil || r.generation != t.reload { // a newer one is on its way
			theme_list_destroy(l)
			return
		}
		theme_list_set(t, l)
		clear_reported(t)
		for problem in l.problems do theme_report(t, problem, problem)
		theme_manager_reload(t)
		icon_theme_update(t, reload = true)
		base.fire(&t.on_did_change_list, struct{}{})
	}, proc(data: rawptr) {
		r := (^Reload)(data)
		base.promise_resolve(r.out, struct{}{})
		base.promise_release(r.out)
		sh_drop(r.folder)
		free(r, sh_heap())
	})
	return out
}

@(private)
clear_reported :: proc(t: ^Theme_Manager) {
	for key in t.reported do sh_drop(key)
	clear(&t.reported)
	for name in t.failed do sh_drop(name)
	clear(&t.failed)
}

// A notification, once per key until the next reload. At startup it waits for the first window.
@(private)
theme_report :: proc(t: ^Theme_Manager, key, message: string) {
	for x in t.reported do if x == key do return
	append(&t.reported, sh_clone(key))
	if w := t.app.active; w != nil && w.phase >= .Ready && !w.closing && w.services.notification != nil {
		platform.notification_service_error(w.services.notification, message)
	} else do append(&t.messages, sh_clone(message))
}

@(private)
theme_messages_flush :: proc(t: ^Theme_Manager, w: ^Workbench) {
	for m in t.messages {
		platform.notification_service_error(w.services.notification, m)
		sh_drop(m)
	}
	clear(&t.messages)
}
