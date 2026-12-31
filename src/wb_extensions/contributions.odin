// What enabled extensions give to the services of the application: themes, snippets, settings, defaults of settings, keybindings, and per
// window the languages. Written for Hypercode; the rules follow vscode/src/vs/workbench/api/common/configurationExtensionPoint.ts and
// .../services/keybinding/browser/keybindingService.ts (MIT).
package wb_extensions

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:extensions"
import "hc:platform"
import wb "hc:workbench"

// One state of the installed extensions, as the services have it. Services, loaders and pages keep pointers into it, so it stays until the
// process ends.
@(private)
Contributed :: struct {
	list:           ^extensions.Extension_List,
	arena:          runtime.Arena,
	nodes:          []^platform.Configuration_Node,
	defaults:       []^platform.Configuration_Defaults,
	languages:      []ec.Language_Extension_Point,
	configurations: []Language_Configuration_File,
}

@(private)
Window_Languages :: struct {
	w:     ^wb.Workbench,
	store: base.Disposable_Store,
}

@(private = "file")
windows: [dynamic]^Window_Languages

// Takes the list over. The themes follow with application_reload_themes, which is the caller's.
@(private)
contributions_apply :: proc(old: ^Contributed, list: ^extensions.Extension_List) -> ^Contributed {
	c := new(Contributed, heap())
	c.list = list
	c.arena.backing_allocator = heap()
	a := runtime.arena_allocator(&c.arena)

	themes := make([dynamic]string, a)
	snippets := make([dynamic]wb.Extension_Snippets, a)
	nodes := make([dynamic]^platform.Configuration_Node, a)
	languages := make([dynamic]ec.Language_Extension_Point, a)
	configurations := make([dynamic]Language_Configuration_File, a)
	for e in list.items {
		if !e.enabled || e.contributes == nil do continue
		if len(list_of(e.contributes, "themes")) + len(list_of(e.contributes, "iconThemes")) > 0 do append(&themes, e.folder)
		add_snippets(e, &snippets, a)
		add_settings(e, &nodes, a)
		language_points(e, &languages, &configurations, a)
	}
	c.nodes, c.languages, c.configurations = nodes[:], languages[:], configurations[:]
	wb.application_set_extension_contributions({themes[:], snippets[:]})

	registry := platform.get_configuration_registry()
	delta := platform.Configuration_Delta{added_configurations = c.nodes}
	if old != nil do delta.removed_defaults, delta.removed_configurations = old.defaults, old.nodes
	if len(delta.removed_defaults) + len(delta.removed_configurations) + len(delta.added_configurations) > 0 do platform.configuration_registry_delta_configuration(registry, delta)
	// Only now: whether a default may be changed is known when all settings are
	c.defaults = setting_defaults(list, a)
	if len(c.defaults) > 0 do platform.configuration_registry_register_default_configurations(registry, c.defaults)

	keybindings_apply(list)
	if len(c.languages) > 0 || old != nil && len(old.languages) > 0 do for l in windows do languages_apply(l, c)
	return c
}

// ---- Snippets

@(private = "file")
add_snippets :: proc(e: ^extensions.Extension, out: ^[dynamic]wb.Extension_Snippets, a: runtime.Allocator) {
	File :: struct {
		path:      string,
		languages: [dynamic]string,
	}
	files := make([dynamic]File, context.temp_allocator) // one file is often there for several languages
	next: for v in list_of(e.contributes, "snippets") {
		o := v.(^base.Js_Object) or_continue
		path, language := package_file(e, text_of(o, "path"), a), text_of(o, "language")
		if path == "" || language == "" && !strings.has_suffix(path, ".code-snippets") do continue
		for &f in files do if f.path == path {
			if language != "" do append(&f.languages, language)
			continue next
		}
		f := File{path = path}
		f.languages.allocator = a
		if language != "" do append(&f.languages, language)
		append(&files, f)
	}
	for f in files do append(out, wb.Extension_Snippets{path = f.path, languages = f.languages[:], extension = e.display_name})
}

// ---- Settings

@(private = "file")
add_settings :: proc(e: ^extensions.Extension, out: ^[dynamic]^platform.Configuration_Node, a: runtime.Allocator) {
	restricted := texts_of(object_of(object_of(e.root, "capabilities"), "untrustedWorkspaces"), "restrictedConfigurations", a)
	add :: proc(e: ^extensions.Extension, o: ^base.Js_Object, restricted: []string, out: ^[dynamic]^platform.Configuration_Node, a: runtime.Allocator) {
		properties := object_of(o, "properties")
		if properties == nil do return
		id, title := text_of(o, "id"), text_of(o, "title")
		if id == "" do id = e.id
		if title == "" do title = e.display_name
		order: Maybe(int)
		if n, ok := base.js_object_get(o, "order").(f64); ok do order = int(clamp(n, -1e6, 1e6)) if n == n else 0
		node := platform.configuration_node_create(id, title, order, .Window)
		node.source, node.restricted_properties = {e.id, e.display_name}, restricted
		cursor: base.Js_Map_Cursor
		for key, v in base.js_map_next(&properties.props, &cursor) {
			property := v.(^base.Js_Object) or_continue
			platform.configuration_node_add_property(node, key, property_schema(property, a))
		}
		append(out, node)
	}
	#partial switch v in base.js_object_get(e.contributes, "configuration") {
	case ^base.Js_Object: add(e, v, restricted, out, a)
	case ^base.Js_Array: for item in v.items do if o, ok := item.(^base.Js_Object); ok do add(e, o, restricted, out, a)
	}
}

// Whether an extension may bring another default for a setting. Stricter than VS Code: settings that count only in trusted folders, such as
// the paths of programs, keep their defaults, unless they are the extension's own.
@(private = "file")
default_is_allowed :: proc(e: ^extensions.Extension, key: string) -> bool {
	p := base.js_map_get(platform.configuration_registry_get_configuration_properties(platform.get_configuration_registry()), key) or_else nil
	if p == nil do return true // a setting of an extension that is not here
	if p.disallow_configuration_default do return false
	if p.restricted.? or_else false do return extensions.id_equal(p.source.id, e.id)
	#partial switch p.scope.? or_else .Window {
	case .Machine_Overridable, .Window, .Resource, .Language_Overridable: return true
	}
	return false
}

@(private = "file")
setting_defaults :: proc(list: ^extensions.Extension_List, a: runtime.Allocator) -> []^platform.Configuration_Defaults {
	out := make([dynamic]^platform.Configuration_Defaults, a)
	for e in list.items {
		if !e.enabled do continue
		given := object_of(e.contributes, "configurationDefaults")
		if given == nil do continue
		kept := base.js_object_create(a)
		cursor: base.Js_Map_Cursor
		for key, value in base.js_map_next(&given.props, &cursor) {
			if !strings.has_prefix(key, "[") {
				if default_is_allowed(e, key) do base.js_object_set(kept, key, base.js_value_clone(value, a))
				continue
			}
			settings, ok := value.(^base.Js_Object)
			if !ok do continue
			inner := base.js_object_create(a)
			in_language: base.Js_Map_Cursor
			for name, v in base.js_map_next(&settings.props, &in_language) do if default_is_allowed(e, name) do base.js_object_set(inner, name, base.js_value_clone(v, a))
			if base.js_map_len(&inner.props) > 0 do base.js_object_set(kept, key, inner)
		}
		if base.js_map_len(&kept.props) > 0 do append(&out, new_clone(platform.Configuration_Defaults{kept, {e.id, e.display_name}}, a))
	}
	return out[:]
}

// ---- Keybindings

// Also after the state of the extension host changed: a key whose command nobody runs would only take the key away.
@(private)
keybindings_apply :: proc(list: ^extensions.Extension_List) {
	rules := make([dynamic]platform.Extension_Keybinding_Rule, context.temp_allocator)
	add :: proc(e: ^extensions.Extension, o: ^base.Js_Object, index: int, rules: ^[dynamic]platform.Extension_Keybinding_Rule) {
		command, key := text_of(o, "command"), ""
		when ODIN_OS == .Darwin do key = text_of(o, "mac")
		else when ODIN_OS == .Windows do key = text_of(o, "win")
		else do key = text_of(o, "linux")
		if key == "" do key = text_of(o, "key")
		if command == "" || key == "" || command[0] == '-' do return
		if _, exists := platform.commands_registry_get_command(command); !exists && !host_has_command(e, command) do return
		keybinding, ok := base.keybinding_parser_parse_keybinding(key, context.temp_allocator).?
		if !ok do return
		condition: ^platform.Context_Key_Expression
		if text := text_of(o, "when"); text != "" {
			condition = platform.context_key_expr_deserialize(text)
			if condition == nil do return // broken: "always" would be wrong
		}
		append(rules, platform.Extension_Keybinding_Rule {
			keybinding = keybinding, id = command, args = base.js_object_get(o, "args"), weight = int(platform.Keybinding_Weight.External_Extension) + index, when_ = condition, extension_id = e.id,
		})
	}
	for e in list.items do if e.enabled {
		#partial switch v in base.js_object_get(e.contributes, "keybindings") if e.contributes != nil else nil {
		case ^base.Js_Object: add(e, v, 0, &rules)
		case ^base.Js_Array: for item, i in v.items do if o, ok := item.(^base.Js_Object); ok do add(e, o, min(i, 90), &rules)
		}
	}
	@(static) had_some: bool
	if len(rules) > 0 || had_some do platform.set_extension_keybindings(rules[:])
	had_some = len(rules) > 0
}

// ---- Languages, once per window

@(private = "file")
PRIORITY :: 60 // above the configurations that come with the application

@(private = "file")
languages_apply :: proc(l: ^Window_Languages, c: ^Contributed) {
	// The new ones first: a document should not lose its language in between
	next: base.Disposable_Store
	next.items.allocator = heap()
	services := l.w.editor_services
	if len(c.languages) > 0 do base.store_add(&next, ec.language_service_register_languages(services.languages, c.languages))
	for x in c.configurations do base.store_add(&next, ec.language_configuration_service_register(services.language_configurations, x.language, x.config, PRIORITY))
	base.store_destroy(&l.store)
	l.store = next
}

@(private)
languages_create :: proc(w: ^wb.Workbench, c: ^Contributed) -> ^Window_Languages {
	l := new(Window_Languages, heap())
	l.w = w
	l.store.items.allocator = heap()
	if windows.allocator.procedure == nil do windows.allocator = heap()
	append(&windows, l)
	if c != nil && len(c.languages) > 0 do languages_apply(l, c)
	return l
}

@(private)
languages_destroy :: proc(l: ^Window_Languages) {
	for other, i in windows do if other == l {
		unordered_remove(&windows, i)
		break
	}
	base.store_destroy(&l.store)
	free(l, heap())
}
