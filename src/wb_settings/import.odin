// The command "Import from VS Code or Cursor": looks for installations, lets the user choose what to take, says what would change, and
// writes only after that. Written for Hypercode.
package wb_settings

import "core:fmt"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
Stage :: enum u8 {
	Start,
	Themes,
	Settings,
	Keybindings,
	Snippets,
	Done,
}

@(private = "file")
Import :: struct {
	window:       int,
	scan:         ^Import_Scan,
	source:       ^Installation,
	settings:     bool, // what the user chose
	keybindings:  bool,
	snippets:     bool,
	themes:       [dynamic]string, // folders; the strings belong to the scan
	replace:      bool, // values that Hypercode has already
	stage:        Stage,
	next_snippet: int,
	// What happened
	setting_count, keybinding_count, snippet_files, theme_count: int,
	failed:       [dynamic]string, // owned
}

@(private = "file")
import_free :: proc(i: ^Import) {
	import_scan_destroy(i.scan)
	for s in i.failed do delete(s, heap())
	delete(i.failed)
	delete(i.themes)
	free(i, heap())
}

@(private)
import_command :: proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
	p := base.promise_from_job(rawptr(new_clone(strings.clone(wb.application().paths.home, heap()), heap())), proc(data: rawptr, _: ^base.Job) -> (^Import_Scan, base.Error) {
		return import_scan((^string)(data)^), nil
	}, proc(data: rawptr) {
		delete((^string)(data)^, heap())
		free(data, heap())
	})
	defer base.promise_release(p)
	settled_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, scan: ^Import_Scan, err: base.Error) {
		w := wb.application_get_window(int(uintptr(data)))
		if w == nil || scan == nil {
			import_scan_destroy(scan)
			if w != nil do wb.sh_report(w, err)
			return
		}
		i := new(Import, heap())
		i.window, i.scan = w.id, scan
		i.failed.allocator, i.themes.allocator = heap(), heap()
		if len(scan.list) == 0 {
			platform.notification_service_info(w.services.notification, "No settings of VS Code, Cursor or VSCodium were found on this computer.")
			import_free(i)
			return
		}
		if len(scan.list) == 1 {
			i.source = &scan.list[0]
			choose_parts(i, w)
			return
		}
		choices := make([]Choice, len(scan.list), context.temp_allocator)
		for x, n in scan.list do choices[n] = {label = x.label, description = describe(x)}
		choose_from(w, choices, {title = "Import Settings", placeholder = "Select where to import from. Nothing is written yet."}, i, proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool) {
			i := (^Import)(data)
			if !ok || len(chosen) == 0 {
				import_free(i)
				return
			}
			i.source = &i.scan.list[chosen[0]]
			choose_parts(i, w)
		})
	})
	return nil
}

@(private = "file")
describe :: proc(x: Installation) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	if x.setting_count > 0 do append(&parts, plural(x.setting_count, "setting", "settings"))
	if x.keybinding_count > 0 do append(&parts, plural(x.keybinding_count, "keyboard shortcut", "keyboard shortcuts"))
	if len(x.snippets) > 0 do append(&parts, plural(len(x.snippets), "snippet file", "snippet files"))
	if len(x.themes) > 0 do append(&parts, plural(len(x.themes), "theme extension", "theme extensions"))
	return strings.join(parts[:], ", ", context.temp_allocator)
}

@(private = "file")
Part :: enum u8 {
	Settings,
	Keybindings,
	Snippets,
	Theme, // plus the index
}

@(private = "file")
parts_of :: proc(x: ^Installation) -> (choices: []Choice, values: []int) {
	list, numbers := make([dynamic]Choice, context.temp_allocator), make([dynamic]int, context.temp_allocator)
	if x.setting_count > 0 && !x.settings_broken {
		append(&list, Choice{label = "Settings", description = plural(x.setting_count, "setting", "settings"), picked = true})
		append(&numbers, int(Part.Settings))
	}
	if x.keybinding_count > 0 && !x.keybindings_broken {
		append(&list, Choice{label = "Keyboard Shortcuts", description = plural(x.keybinding_count, "shortcut", "shortcuts"), picked = true})
		append(&numbers, int(Part.Keybindings))
	}
	if len(x.snippets) > 0 {
		names := make([dynamic]string, context.temp_allocator)
		for s in x.snippets do append(&names, s.name)
		append(&list, Choice{label = "Snippets", description = plural(len(x.snippets), "file", "files"), detail = strings.join(names[:], ", ", context.temp_allocator), picked = true})
		append(&numbers, int(Part.Snippets))
	}
	for t, n in x.themes {
		if n == 0 {
			append(&list, Choice{label = "Themes", is_group = true})
			append(&numbers, -1)
		}
		what := make([dynamic]string, context.temp_allocator)
		if t.colors > 0 do append(&what, plural(t.colors, "color theme", "color themes"))
		if t.icons > 0 do append(&what, plural(t.icons, "icon theme", "icon themes"))
		if t.current do append(&what, "in use")
		append(&list, Choice{label = t.title, description = strings.join(what[:], ", ", context.temp_allocator), picked = true})
		append(&numbers, int(Part.Theme) + n)
	}
	return list[:], numbers[:]
}

@(private = "file")
choose_parts :: proc(i: ^Import, w: ^wb.Workbench) {
	x := i.source
	broken := make([dynamic]string, context.temp_allocator)
	if x.settings_broken do append(&broken, "settings.json")
	if x.keybindings_broken do append(&broken, "keybindings.json")
	if len(broken) > 0 do platform.notification_service_warn(w.services.notification, fmt.tprintf("%s of %s cannot be imported, because of errors in it.", strings.join(broken[:], " and ", context.temp_allocator), x.label))
	choices, _ := parts_of(x)
	if len(choices) == 0 {
		if len(broken) == 0 do platform.notification_service_info(w.services.notification, fmt.tprintf("%s has nothing to import.", x.label))
		import_free(i)
		return
	}
	choose_from(w, choices, {title = joined("Import from ", x.label), placeholder = "Select what to import. Nothing is written yet.", many = true}, i, proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool) {
		i := (^Import)(data)
		if !ok || len(chosen) == 0 {
			import_free(i)
			return
		}
		_, values := parts_of(i.source)
		for c in chosen {
			switch value := values[c]; value {
			case int(Part.Settings): i.settings = true
			case int(Part.Keybindings): i.keybindings = true
			case int(Part.Snippets): i.snippets = true
			case int(Part.Theme) ..= max(int): append(&i.themes, i.source.themes[value - int(Part.Theme)].folder)
			}
		}
		confirm(i, w)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The plan

@(private = "file")
is_theme_setting :: proc(key: string) -> bool {
	switch key {
	case "workbench.colorTheme", "workbench.preferredDarkColorTheme", "workbench.preferredLightColorTheme", "workbench.iconTheme": return true
	}
	return false
}

@(private = "file")
Planned :: struct {
	language: string, // "[json]", or ""
	key:      string,
	value:    base.Js_Value,
}

@(private = "file")
Setting_Plan :: struct {
	take:       [dynamic]Planned,
	unknown:    int, // not in Hypercode
	invalid:    int, // of another type, or a theme that is not here
	conflicts:  int, // the user has another value
	programs:   int, // name a program or a script
}

// Temporary. `root`: the settings of the user as they are. `themes_ready`: the themes are installed, so their names can be tested.
@(private = "file")
plan_settings :: proc(text: string, root: base.Js_Value, themes_ready: bool) -> (p: Setting_Plan) {
	p.take.allocator = context.temp_allocator
	parsed, _ := parse_strictly(text)
	source, ok := parsed.(^base.Js_Object)
	if !ok do return
	mine, _ := root.(^base.Js_Object)
	add :: proc(p: ^Setting_Plan, mine: ^base.Js_Object, language, key: string, value: base.Js_Value, themes_ready: bool) {
		schema := base.js_map_get(platform.configuration_registry_get_configuration_properties(platform.get_configuration_registry()), key) or_else nil
		if schema == nil || language != "" && (schema.scope.? or_else .Window) != .Language_Overridable {
			p.unknown += 1
			return
		}
		if (themes_ready || !is_theme_setting(key)) && validate_setting_value(&schema.json, value) != "" {
			p.invalid += 1
			return
		}
		if old := base.js_object_get(mine, key) if mine != nil else nil; old != nil {
			if base.js_value_equals(old, value) do return
			p.conflicts += 1
		}
		if schema.restricted.? or_else false do p.programs += 1
		append(&p.take, Planned{language, key, value})
	}
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&source.props, &cursor) {
		if !platform.is_override_property(key) {
			add(&p, mine, "", key, value, themes_ready)
			continue
		}
		inner := value.(^base.Js_Object) or_continue
		my_language: ^base.Js_Object
		if mine != nil do my_language, _ = base.js_object_get(mine, key).(^base.Js_Object)
		inner_cursor: base.Js_Map_Cursor
		for name, v in base.js_map_next(&inner.props, &inner_cursor) do add(&p, my_language, key, name, v, themes_ready)
	}
	return
}

@(private = "file")
Keybinding_Plan :: struct {
	take:    [dynamic]base.Js_Value,
	unknown: int, // commands that Hypercode does not have
	taken:   int, // other shortcuts of the user have the same keys
}

@(private = "file")
plan_keybindings :: proc(text: string, root: base.Js_Value) -> (p: Keybinding_Plan) {
	p.take.allocator = context.temp_allocator
	parsed, _ := parse_strictly(text)
	source, ok := parsed.(^base.Js_Array)
	if !ok do return
	mine, _ := root.(^base.Js_Array)
	field :: proc(v: base.Js_Value, key: string) -> string {
		o, is_object := v.(^base.Js_Object)
		return wb.sh_text(base.js_object_get(o, key)) if is_object else ""
	}
	next: for item in source.items {
		key, command, when_ := field(item, "key"), field(item, "command"), field(item, "when")
		if key == "" || command == "" do continue
		id := strings.trim_prefix(command, "-")
		if _, known := platform.commands_registry_get_command(id); !known do if _, in_menu := platform.menu_registry_get_command(id); !in_menu {
			p.unknown += 1
			continue
		}
		same_keys := false
		if mine != nil do for m in mine.items {
			if field(m, "key") != key || field(m, "when") != when_ do continue
			if field(m, "command") == command do continue next
			if command[0] != '-' && !strings.has_prefix(field(m, "command"), "-") do same_keys = true
		}
		if same_keys do p.taken += 1
		append(&p.take, item)
	}
	return
}

@(private = "file")
read_mine :: proc(path: string) -> base.Js_Value {
	bytes, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil
	root, _ := parse_strictly(strip_bom(string(bytes)))
	return root
}

@(private = "file")
confirm :: proc(i: ^Import, w: ^wb.Workbench) {
	lines := make([dynamic]string, context.temp_allocator)
	paths := wb.application().paths
	conflicts := 0
	if i.settings {
		p := plan_settings(i.source.settings, read_mine(paths.settings), false)
		append(&lines, fmt.tprintf("%s will be written to settings.json.", plural(len(p.take) - p.conflicts, "new setting", "new settings")))
		if p.conflicts > 0 do append(&lines, fmt.tprintf("%s another value in Hypercode.", plural(p.conflicts, "setting has", "settings have")))
		if p.programs > 0 do append(&lines, fmt.tprintf("%s programs or scripts, which Hypercode may then run.", plural(p.programs, "of them names", "of them name")))
		if p.unknown > 0 do append(&lines, fmt.tprintf("%s not exist in Hypercode and will be left out.", plural(p.unknown, "setting does", "settings do")))
		if p.invalid > 0 do append(&lines, fmt.tprintf("%s a value that Hypercode does not accept and will be left out.", plural(p.invalid, "setting has", "settings have")))
		conflicts += p.conflicts
	}
	if i.keybindings {
		p := plan_keybindings(i.source.keybindings, read_mine(paths.keybindings))
		append(&lines, fmt.tprintf("%s will be added to keybindings.json.", plural(len(p.take), "keyboard shortcut", "keyboard shortcuts")))
		if p.taken > 0 do append(&lines, fmt.tprintf("%s the same keys as one of yours.", plural(p.taken, "of them has", "of them have")))
		if p.unknown > 0 do append(&lines, fmt.tprintf("%s for commands that Hypercode does not have and will be left out.", plural(p.unknown, "shortcut is", "shortcuts are")))
		conflicts += p.taken
	}
	if i.snippets {
		append(&lines, fmt.tprintf("%s will be added to your snippets.", plural(len(i.source.snippets), "snippet file", "snippet files")))
		same := 0
		for s in i.source.snippets do same += snippet_conflicts(s)
		if same > 0 do append(&lines, fmt.tprintf("%s the same name as one of yours, but another content.", plural(same, "snippet has", "snippets have")))
		conflicts += same
	}
	if len(i.themes) > 0 do append(&lines, fmt.tprintf("%s will be copied to the themes folder. Only the theme files are used; no program in them runs.", plural(len(i.themes), "theme extension", "theme extensions")))
	buttons := [?]string{"Import and Keep My Values", "Import and Replace My Values"}
	if conflicts == 0 do buttons[0] = "Import"
	ask(w, .Question, joined("Import from ", i.source.label, "?"), strings.join(lines[:], "\n", context.temp_allocator), buttons[:1 if conflicts == 0 else 2], i, proc(data: rawptr, w: ^wb.Workbench, choice: int) {
		i := (^Import)(data)
		if choice < 0 || w == nil {
			import_free(i)
			return
		}
		i.replace = choice == 1
		step_on(i)
	})
}

@(private = "file")
snippet_conflicts :: proc(s: Snippet_Copy) -> (count: int) {
	mine, _ := read_mine(joined(user_snippets_folder(), "/", s.name)).(^base.Js_Object)
	theirs, _ := parse_strictly(s.text)
	o, _ := theirs.(^base.Js_Object)
	if mine == nil || o == nil do return
	cursor: base.Js_Map_Cursor
	for name, value in base.js_map_next(&o.props, &cursor) do if old := base.js_object_get(mine, name); old != nil && !base.js_value_equals(old, value) do count += 1
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Writing, one part after the other

@(private = "file")
fail :: proc(i: ^Import, text: string) {append(&i.failed, strings.clone(text, heap()))}

@(private = "file")
step_on :: proc(i: ^Import) {
	w := wb.application_get_window(i.window)
	if w == nil {
		import_free(i)
		return
	}
	paths := wb.application().paths
	if i.stage != .Snippets || i.next_snippet >= len(i.source.snippets) do i.stage = Stage(int(i.stage) + 1)
	switch i.stage {
	case .Start:
	case .Themes: // first, so that the settings can name them
		if len(i.themes) == 0 {
			step_on(i)
			return
		}
		p := install_themes(i.themes[:], true)
		defer base.promise_release(p)
		settled_then(p, i, proc(data: rawptr, results: ^Package_Results, _: base.Error) {
			i := (^Import)(data)
			defer package_results_destroy(results)
			if results != nil do for r in results.list {
				if r.folder != "" do i.theme_count += 1
				if r.problem != "" do fail(i, joined(r.name, ": ", r.problem))
			}
			reload := wb.application_reload_themes()
			defer base.promise_release(reload)
			settled_then(reload, i, proc(data: rawptr, _: struct{}, _: base.Error) {step_on((^Import)(data))})
		})
	case .Settings:
		if !i.settings {
			step_on(i)
			return
		}
		p := json_file_edit(w, base.uri_file(paths.settings, context.temp_allocator), {i, proc(data: rawptr, root: base.Js_Value, steps: ^[dynamic]Json_Step) {
			i := (^Import)(data)
			plan := plan_settings(i.source.settings, root, true)
			mine, _ := root.(^base.Js_Object)
			i.setting_count = 0
			for t in plan.take {
				scope := mine
				if t.language != "" && mine != nil do scope, _ = base.js_object_get(mine, t.language).(^base.Js_Object)
				if !i.replace && scope != nil && base.js_object_get(scope, t.key) != nil do continue
				segments := make([]base.Json_Segment, 1 if t.language == "" else 2, context.temp_allocator)
				if t.language != "" do segments[0] = t.language
				segments[len(segments) - 1] = t.key
				append(steps, Json_Step{segments, t.value})
				i.setting_count += 1
			}
		}, nil})
		defer base.promise_release(p)
		settled_then(p, i, proc(data: rawptr, _: struct{}, err: base.Error) {
			i := (^Import)(data)
			if err != nil {
				i.setting_count = 0
				fail(i, "settings.json was not changed.")
			}
			step_on(i)
		})
	case .Keybindings:
		if !i.keybindings {
			step_on(i)
			return
		}
		p := json_file_edit(w, base.uri_file(paths.keybindings, context.temp_allocator), {i, write_keybindings, nil}, is_list = true)
		defer base.promise_release(p)
		settled_then(p, i, proc(data: rawptr, _: struct{}, err: base.Error) {
			i := (^Import)(data)
			if err != nil {
				i.keybinding_count = 0
				fail(i, "keybindings.json was not changed.")
			}
			step_on(i)
		})
	case .Snippets:
		if !i.snippets || i.next_snippet >= len(i.source.snippets) {
			i.next_snippet = len(i.source.snippets)
			step_on(i)
			return
		}
		write_snippets(i, w)
	case .Done: finish(i, w)
	}
}

// New entries go to the end, where they win over the ones before. To keep the user's own, those with the same keys are left out.
@(private = "file")
write_keybindings :: proc(data: rawptr, root: base.Js_Value, steps: ^[dynamic]Json_Step) {
	i := (^Import)(data)
	plan := plan_keybindings(i.source.keybindings, root)
	mine, _ := root.(^base.Js_Array)
	count := len(mine.items) if mine != nil else 0
	i.keybinding_count = 0
	for item in plan.take {
		if !i.replace && count > 0 && mine != nil && has_same_keys(mine.items[:], item) do continue
		segments := make([]base.Json_Segment, 1, context.temp_allocator)
		segments[0] = count
		append(steps, Json_Step{segments, item})
		count += 1
		i.keybinding_count += 1
	}
}

@(private = "file")
has_same_keys :: proc(mine: []base.Js_Value, item: base.Js_Value) -> bool {
	o := item.(^base.Js_Object)
	if strings.has_prefix(wb.sh_text(base.js_object_get(o, "command")), "-") do return false
	for m in mine {
		x := m.(^base.Js_Object) or_continue
		if strings.has_prefix(wb.sh_text(base.js_object_get(x, "command")), "-") do continue
		if wb.sh_text(base.js_object_get(x, "key")) == wb.sh_text(base.js_object_get(o, "key")) && wb.sh_text(base.js_object_get(x, "when")) == wb.sh_text(base.js_object_get(o, "when")) do return true
	}
	return false
}

@(private = "file")
write_snippets :: proc(i: ^Import, w: ^wb.Workbench) {
	s := i.source.snippets[i.next_snippet]
	resource := base.uri_file(joined(user_snippets_folder(), "/", s.name), context.temp_allocator)
	after :: proc(i: ^Import, err: base.Error) {
		if err == nil do i.snippet_files += 1
		else do fail(i, joined("The snippets of ", i.source.snippets[i.next_snippet].name, " were not written."))
		i.next_snippet += 1
		step_on(i)
	}
	if !os.exists(joined(user_snippets_folder(), "/", s.name)) {
		// The whole file, with its comments
		p := platform.file_service_write_file(w.services.files, resource, transmute([]u8)s.text)
		defer base.promise_release(p)
		settled_then(p, i, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {after((^Import)(data), err)})
		return
	}
	p := json_file_edit(w, resource, {i, proc(data: rawptr, root: base.Js_Value, steps: ^[dynamic]Json_Step) {
		i := (^Import)(data)
		theirs, _ := parse_strictly(i.source.snippets[i.next_snippet].text)
		o, _ := theirs.(^base.Js_Object)
		mine, _ := root.(^base.Js_Object)
		if o == nil do return
		cursor: base.Js_Map_Cursor
		for name, value in base.js_map_next(&o.props, &cursor) {
			if old := base.js_object_get(mine, name) if mine != nil else nil; old != nil && (!i.replace || base.js_value_equals(old, value)) do continue
			segments := make([]base.Json_Segment, 1, context.temp_allocator)
			segments[0] = name
			append(steps, Json_Step{segments, value})
		}
	}, nil})
	defer base.promise_release(p)
	settled_then(p, i, proc(data: rawptr, _: struct{}, err: base.Error) {after((^Import)(data), err)})
}

@(private = "file")
finish :: proc(i: ^Import, w: ^wb.Workbench) {
	parts := make([dynamic]string, context.temp_allocator)
	if i.settings do append(&parts, plural(i.setting_count, "setting", "settings"))
	if i.keybindings do append(&parts, plural(i.keybinding_count, "keyboard shortcut", "keyboard shortcuts"))
	if i.snippets do append(&parts, plural(i.snippet_files, "snippet file", "snippet files"))
	if len(i.themes) > 0 do append(&parts, plural(i.theme_count, "theme extension", "theme extensions"))
	text := fmt.tprintf("Imported from %s: %s.", i.source.label, strings.join(parts[:], ", ", context.temp_allocator))
	if len(i.failed) == 0 do platform.notification_service_info(w.services.notification, text)
	else do platform.notification_service_warn(w.services.notification, joined(text, " ", strings.join(i.failed[:], " ", context.temp_allocator)))
	import_free(i)
}
