// The settings as the editor shows them: names, groups, search and values per scope. Behaviour follows
// vscode/src/vs/workbench/contrib/preferences/browser/{settingsLayout,settingsTreeModels,preferencesSearch}.ts (MIT).
package wb_settings

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

Setting_Kind :: enum u8 {
	Boolean,
	Enum,
	Number, // or integer; may be null
	String,
	Multiline,
	String_List, // an array of strings, or of enum values
	Object, // keys with string, boolean or enum values
	Checkbox_Object, // an object of which all keys are known booleans
	Pattern_List, // an object with glob patterns as keys, true = in use
	Complex, // only in the file
}

Setting_Item :: struct {
	key:             string, // borrowed from the registry
	schema:          ^platform.Configuration_Property_Schema,
	node_title:      string,
	category, label: string,
	kind:            Setting_Kind,
	order:           int,
	// Lower case, for the search
	low_key, low_name, low_description, low_words: string,
}

Toc_Group :: struct {
	id, label: string,
	depth:     int, // 0 = top level
	parent:    int, // -1 = none
	items:     []^Setting_Item, // without those of the groups below
}

// Everything lives in the arena; build a new one when the registry changes.
Settings_Model :: struct {
	arena:  virtual.Arena,
	items:  []^Setting_Item,
	by_key: map[string]^Setting_Item,
	groups: []Toc_Group, // depth first
	common: []^Setting_Item,
}

@(private = "file")
Toc_Entry :: struct {
	id, label: string,
	patterns:  []string,
}

@(private = "file")
COMMON := [?]string{
	"editor.fontSize", "editor.formatOnSave", "files.autoSave", "editor.defaultFormatter", "editor.fontFamily", "editor.wordWrap", "files.exclude",
	"workbench.colorTheme", "editor.tabSize", "editor.mouseWheelZoom", "editor.formatOnPaste",
}

// A group comes before the groups below it. Patterns are in lower case.
@(private = "file")
TOC := [?]Toc_Entry{
	{"editor", "Text Editor", {"editor.*"}},
	{"editor/cursor", "Cursor", {"editor.cursor*"}},
	{"editor/find", "Find", {"editor.find.*"}},
	{"editor/font", "Font", {"editor.font*"}},
	{"editor/format", "Formatting", {"editor.format*"}},
	{"editor/diffEditor", "Diff Editor", {"diffeditor.*"}},
	{"editor/multiDiffEditor", "Multi-File Diff Editor", {"multidiffeditor.*"}},
	{"editor/minimap", "Minimap", {"editor.minimap.*"}},
	{"editor/suggestions", "Suggestions", {"editor.*suggest*"}},
	{"editor/files", "Files", {"files.*"}},
	{"workbench", "Workbench", {"workbench.*"}},
	{"workbench/appearance", "Appearance", {"workbench.activitybar.*", "workbench.*color*", "workbench.fontaliasing", "workbench.icontheme", "workbench.sidebar.location", "workbench.*.visible", "workbench.tips.enabled", "workbench.tree.*", "workbench.view.*"}},
	{"workbench/breadcrumbs", "Breadcrumbs", {"breadcrumbs.*"}},
	{"workbench/editor", "Editor Management", {"workbench.editor.*"}},
	{"workbench/settings", "Settings Editor", {"workbench.settings.*"}},
	{"workbench/zenmode", "Zen Mode", {"zenmode.*"}},
	{"workbench/screencastmode", "Screencast Mode", {"screencastmode.*"}},
	{"window", "Window", {"window.*"}},
	{"window/newWindow", "New Window", {"window.*newwindow*"}},
	{"features", "Features", {}},
	{"features/accessibilitySignals", "Accessibility Signals", {"accessibility.signal*"}},
	{"features/accessibility", "Accessibility", {"accessibility.*"}},
	{"features/explorer", "Explorer", {"explorer.*", "outline.*"}},
	{"features/search", "Search", {"search.*"}},
	{"features/debug", "Debug", {"debug.*", "launch"}},
	{"features/testing", "Testing", {"testing.*"}},
	{"features/scm", "Source Control", {"scm.*", "git.*"}},
	{"features/extensions", "Extensions", {"extensions.*"}},
	{"features/terminal", "Terminal", {"terminal.*"}},
	{"features/task", "Task", {"task.*"}},
	{"features/problems", "Problems", {"problems.*"}},
	{"features/output", "Output", {"output.*"}},
	{"features/comments", "Comments", {"comments.*"}},
	{"features/timeline", "Timeline", {"timeline.*"}},
	{"features/mergeEditor", "Merge Editor", {"mergeeditor.*"}},
	{"application", "Application", {}},
	{"application/http", "Proxy", {"http.*"}},
	{"application/keyboard", "Keyboard", {"keyboard.*"}},
	{"application/update", "Update", {"update.*"}},
	{"application/telemetry", "Telemetry", {"telemetry.*"}},
	{"application/other", "Other", {"application.*"}},
	{"security", "Security", {"security.*"}},
}

@(private = "file")
wildcard :: proc(pattern, text: string) -> bool {
	p, t, star, mark := 0, 0, -1, 0
	for t < len(text) {
		if p < len(pattern) && pattern[p] == '*' {
			star, mark = p, t
			p += 1
		} else if p < len(pattern) && pattern[p] == text[t] {
			p, t = p + 1, t + 1
		} else if star >= 0 {
			mark += 1
			p, t = star + 1, mark
		} else do return false
	}
	for p < len(pattern) && pattern[p] == '*' do p += 1
	return p == len(pattern)
}

// ---------------------------------------------------------------------------------------------------------------------
// Names

@(private = "file")
ACRONYMS := [?]string{"css", "html", "scss", "less", "json", "js", "ts", "ie", "id", "php", "scm", "ui", "url", "lsp", "http", "macos"}

@(private = "file")
TERMS := [?][2]string{{"power shell", "PowerShell"}, {"powershell", "PowerShell"}, {"javascript", "JavaScript"}, {"typescript", "TypeScript"}, {"github", "GitHub"}, {"jetbrains", "JetBrains"}, {"mac os", "macOS"}, {"macos", "macOS"}}

@(private = "file")
is_low :: proc(c: u8) -> bool {return c >= 'a' && c <= 'z' || c >= '0' && c <= '9'}
@(private = "file")
is_up :: proc(c: u8) -> bool {return c >= 'A' && c <= 'Z'}

// "editor.wordWrapColumn" -> "Editor › Word Wrap Column"
@(private)
wordify :: proc(key: string, allocator := context.temp_allocator) -> string {
	if key == "" do return ""
	spaced := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(key) {
		c := key[i]
		before := key[i - 1] if i > 0 else 0
		after := key[i + 1] if i + 1 < len(key) else 0
		switch {
		case c == '.' && after != 0: strings.write_string(&spaced, " › ")
		case i == 0 || before == '.': strings.write_byte(&spaced, c - 32 if c >= 'a' && c <= 'z' else c)
		case is_up(c) && is_low(before) || is_up(c) && is_up(before) && after >= 'a' && after <= 'z':
			strings.write_byte(&spaced, ' ')
			strings.write_byte(&spaced, c)
		case: strings.write_byte(&spaced, c)
		}
	}
	words := strings.split(strings.to_string(spaced), " ", context.temp_allocator)
	for &word in words {
		low := strings.to_lower(word, context.temp_allocator)
		if slice.contains(ACRONYMS[:], low) do word = strings.to_upper(word, context.temp_allocator)
	}
	text := strings.join(words, " ", context.temp_allocator)
	for term in TERMS {
		low := strings.to_lower(text, context.temp_allocator)
		from := 0
		for {
			i := strings.index(low[from:], term[0])
			if i < 0 do break
			at := from + i
			end := at + len(term[0])
			from = end
			if at > 0 && text[at - 1] != ' ' || end < len(text) && text[end] != ' ' do continue
			text = joined(text[:at], term[1], text[end:])
			low = strings.to_lower(text, context.temp_allocator)
			from = at + len(term[1])
		}
	}
	return strings.clone(text, allocator)
}

// The part of the category that the group does not say already.
@(private = "file")
trim_category :: proc(category, group: string) -> string {
	parts := strings.split(group, "/", context.temp_allocator)
	try :: proc(category: string, parts: []string) -> (string, bool) {
		prefix := strings.join(parts, ".", context.temp_allocator)
		if len(category) < len(prefix) || !strings.equal_fold(category[:len(prefix)], prefix) do return "", false
		if len(category) == len(prefix) do return "", true
		if category[len(prefix)] == '.' do return category[len(prefix) + 1:], true
		return "", false
	}
	for n := len(parts); n > 0; n -= 1 do if rest, ok := try(category, parts[:n]); ok do return rest
	for n in 1 ..< len(parts) do if rest, ok := try(category, parts[n:]); ok do return rest
	return category
}

@(private = "file")
kind_of :: proc(s: ^platform.Configuration_Property_Schema) -> Setting_Kind {
	is_text :: proc(x: ^base.Json_Schema) -> bool {return x.type == {.String}}
	simple :: proc(x: ^base.Json_Schema) -> bool {
		if x == nil do return false
		if len(x.any_of) > 0 {
			for child in x.any_of do if !simple(child) do return false
			return true
		}
		return x.type == {.String} || x.type == {.Boolean} || x.type == {.Integer} || x.type == {.Number}
	}
	// { "**/*.js": true } or { "**/*.js": { "when": "$(basename).ts" } }
	takes_patterns :: proc(object: ^base.Json_Schema, extra: ^base.Json_Schema) -> bool {
		boolean, other := .Boolean in extra.type, false
		for child in extra.any_of {
			if .Boolean in child.type do boolean = true
			else if child.type == {.Object} && base.js_map_has(&child.properties, "when") do other = true
			else do return false
		}
		if boolean && other do return true
		// Declared with patterns as defaults
		defaults, ok := object.default.(^base.Js_Object)
		if !boolean || extra.type != {.Boolean} || !ok do return false
		cursor: base.Js_Map_Cursor
		for key in base.js_map_next(&defaults.props, &cursor) do if strings.contains_rune(key, '*') do return true
		return false
	}
	texts_only :: proc(values: []base.Js_Value) -> bool {
		for v in values do if _, ok := v.(string); !ok do return false
		return true
	}
	if len(s.any_of) > 0 || len(s.one_of) > 0 do if s.type == {} do return .Complex
	switch {
	case s.type == {.Boolean}: return .Boolean
	case s.type - {.Null} == {.String} && len(s.enum_) > 0, s.type == {} && len(s.enum_) > 0:
		return .Enum
	case s.type == {.String}: return .Multiline if s.edit_presentation == .Multiline else .String
	case s.type != {} && s.type - {.Integer, .Number, .Null} == {} && (.Integer in s.type || .Number in s.type):
		return .Enum if len(s.enum_) > 0 else .Number
	case s.type == {.String, .Null}: return .String
	case s.type == {.Array}:
		if items, ok := s.items.(^base.Json_Schema); ok && is_text(items) && texts_only(items.enum_) do return .String_List
	case s.type == {.Object}:
		if extra, ok := s.additional_properties.(^base.Json_Schema); ok && takes_patterns(s, extra) do return .Pattern_List
		any_properties := base.js_map_len(&s.properties) > 0 || base.js_map_len(&s.pattern_properties) > 0
		all_boolean := base.js_map_len(&s.properties) > 0
		cursor: base.Js_Map_Cursor
		for _, child in base.js_map_next(&s.properties, &cursor) {
			if !simple(child) do return .Complex
			if child.type != {.Boolean} do all_boolean = false
		}
		cursor = {}
		for _, child in base.js_map_next(&s.pattern_properties, &cursor) {
			if !simple(child) do return .Complex
			all_boolean = false
		}
		switch extra in s.additional_properties {
		case bool: return .Checkbox_Object if !extra && all_boolean else .Object if any_properties && !extra else .Complex
		case ^base.Json_Schema: return .Object if simple(extra) else .Complex
		}
		return .Complex
	}
	return .Complex
}

@(private)
settings_model_create :: proc() -> ^Settings_Model {
	m := new(Settings_Model, heap())
	err := virtual.arena_init_growing(&m.arena)
	assert(err == nil, "out of memory")
	a := virtual.arena_allocator(&m.arena)
	m.by_key = make(map[string]^Setting_Item, a)

	items := make([dynamic]^Setting_Item, a)
	extra_groups := make([dynamic]string, context.temp_allocator)
	group_of := make(map[^Setting_Item]string, context.temp_allocator)
	add_node :: proc(m: ^Settings_Model, node: ^platform.Configuration_Node, title: string, items: ^[dynamic]^Setting_Item) {
		alloc := virtual.arena_allocator(&m.arena)
		own_title := node.title if node.title != "" else title
		cursor: base.Js_Map_Cursor
		for key, schema in base.js_map_next(&node.properties, &cursor) {
			registered := base.js_map_get(platform.configuration_registry_get_configuration_properties(platform.get_configuration_registry()), key) or_else nil
			if registered != schema || schema == nil || platform.is_override_property(key) || key in m.by_key do continue
			item := new(Setting_Item, alloc)
			item^ = {key = key, schema = schema, node_title = strings.clone(own_title, alloc), kind = kind_of(schema), order = schema.order.? or_else max(int)}
			m.by_key[item.key] = item
			append(items, item)
		}
		for child in node.all_of do add_node(m, child, own_title, items)
	}
	for node in platform.configuration_registry_get_configurations(platform.get_configuration_registry()) do add_node(m, node, node.id, &items)

	// The most special pattern decides: groups below come before their parents
	for item in items {
		low := strings.to_lower(item.key, context.temp_allocator)
		best, best_depth := "", -1
		for entry in TOC {
			depth := strings.count(entry.id, "/")
			if depth <= best_depth do continue
			for pattern in entry.patterns do if wildcard(pattern, low) {
				best, best_depth = entry.id, depth
				break
			}
		}
		if best == "" {
			best = joined("more/", item.node_title)
			if !slice.contains(extra_groups[:], item.node_title) do append(&extra_groups, item.node_title)
		}
		group_of[item] = best
		dot := strings.last_index_byte(item.key, '.')
		item.category = wordify(trim_category(item.key[:dot] if dot >= 0 else "", best if !strings.has_prefix(best, "more/") else ""), a)
		item.label = wordify(item.key[dot + 1:], a)
		item.low_key = strings.to_lower(item.key, a)
		item.low_name = strings.to_lower(joined(wordify(item.key[:max(dot, 0)]), " ", item.label), a)
		item.low_description = strings.to_lower(schema_markdown(item.schema), a)
		words := strings.builder_make(context.temp_allocator)
		for k in item.schema.keywords do fmt.sbprintf(&words, "%s ", k)
		for v in item.schema.enum_ do fmt.sbprintf(&words, "%s ", v.(string) or_else "")
		for v in item.schema.enum_descriptions do fmt.sbprintf(&words, "%s ", v)
		for v in item.schema.markdown_enum_descriptions do fmt.sbprintf(&words, "%s ", v)
		for v in item.schema.enum_item_labels do fmt.sbprintf(&words, "%s ", v)
		item.low_words = strings.to_lower(strings.to_string(words), a)
	}
	slice.stable_sort_by(items[:], proc(x, y: ^Setting_Item) -> bool {
		if x.order != y.order do return x.order < y.order
		return x.low_key < y.low_key
	})
	m.items = items[:]

	common := make([dynamic]^Setting_Item, a)
	for key in COMMON do if item := m.by_key[key]; item != nil do append(&common, item)
	m.common = common[:]

	groups := make([dynamic]Toc_Group, a)
	append(&groups, Toc_Group{id = "commonlyUsed", label = "Commonly Used", parent = -1, items = m.common})
	add_group :: proc(m: ^Settings_Model, groups: ^[dynamic]Toc_Group, group_of: map[^Setting_Item]string, id, label: string, parent: int) -> int {
		alloc := virtual.arena_allocator(&m.arena)
		mine := make([dynamic]^Setting_Item, alloc)
		for item in m.items do if group_of[item] == id do append(&mine, item)
		append(groups, Toc_Group{id = strings.clone(id, alloc), label = strings.clone(label, alloc), depth = 0 if parent < 0 else 1, parent = parent, items = mine[:]})
		return len(groups) - 1
	}
	top := -1
	for entry in TOC {
		is_top := !strings.contains(entry.id, "/")
		i := add_group(m, &groups, group_of, entry.id, entry.label, -1 if is_top else top)
		if is_top do top = i
	}
	if len(extra_groups) > 0 {
		slice.sort(extra_groups[:])
		top = add_group(m, &groups, group_of, "more", "More", -1)
		for title in extra_groups do add_group(m, &groups, group_of, joined("more/", title), title, top)
	}
	// Without the empty ones
	kept := make([dynamic]Toc_Group, a)
	new_index := make([]int, len(groups), context.temp_allocator)
	for g, i in groups {
		new_index[i] = -1
		has_items := len(g.items) > 0
		if g.parent < 0 do for child in groups do if child.parent == i && len(child.items) > 0 do has_items = true
		if !has_items do continue
		new_index[i] = len(kept)
		copied := groups[i]
		if copied.parent >= 0 do copied.parent = new_index[copied.parent]
		append(&kept, copied)
	}
	m.groups = kept[:]
	return m
}

@(private)
settings_model_destroy :: proc(m: ^Settings_Model) {
	if m == nil do return
	virtual.arena_destroy(&m.arena)
	free(m, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Scopes

Scope_Kind :: enum u8 {
	User,
	Workspace,
	Folder,
}

Setting_Scope :: struct {
	kind:   Scope_Kind,
	folder: base.Uri, // of .Folder; borrowed
}

// What one scope says about a setting. The values are borrowed until the next change of the configuration.
Setting_State :: struct {
	value:           base.Js_Value, // what the editor shows
	own:             base.Js_Value, // what the scope says; nil = nothing
	default:         base.Js_Value,
	is_configured:   bool,
	is_untrusted:    bool, // the folder has a value that is ignored until the user trusts it
	elsewhere:       [dynamic]Scope_Kind, // other scopes with a value; temp
	languages:       []string, // with a value of their own
}

@(private)
scope_can_hold :: proc(w: ^wb.Workbench, scope: Scope_Kind, schema: ^platform.Configuration_Property_Schema) -> bool {
	s := schema.scope.? or_else .Window
	switch scope {
	case .User: return true
	case .Workspace: return s != .Application && s != .Machine && s != .Application_Machine
	case .Folder: return s == .Resource || s == .Language_Overridable || s == .Machine_Overridable
	}
	return true
}

@(private)
setting_state :: proc(w: ^wb.Workbench, scope: Setting_Scope, item: ^Setting_Item, language: string, restricted: []string) -> (out: Setting_State) {
	resource: Maybe(base.Uri)
	if scope.kind == .Folder do resource = scope.folder
	else if scope.kind == .Workspace && len(w.workspace.folders) == 1 do resource = w.workspace.folders[0].uri
	v := platform.configuration_service_inspect(w.services.configuration, item.key, {overrides = {language, resource}})
	pick :: proc(v: platform.Inspect_Value, language: string) -> base.Js_Value {return v.override if language != "" else v.value}
	targets := [Scope_Kind]platform.Configuration_Target{.User = .User, .Workspace = .Workspace, .Folder = .Workspace_Folder}
	own := v.targets[targets[scope.kind]]
	out.own = pick(own, language)
	// In a window with one folder the folder is the workspace
	if scope.kind == .Workspace && out.own == nil && wb.workbench_state(w) == .Folder do out.own = pick(v.targets[.Workspace_Folder], language)
	out.default = pick(v.targets[.Default], language)
	if out.default == nil do out.default = v.targets[.Default].value
	if out.default == nil do out.default = item.schema.default
	if language != "" && out.own == nil {
		// Without a value of the language the general one counts
		if general := own.value; general != nil do out.default = general
	}
	out.is_configured = out.own != nil
	out.value = out.own if out.own != nil else out.default
	out.elsewhere.allocator = context.temp_allocator
	for kind in Scope_Kind {
		if kind == scope.kind || kind == .Folder && wb.workbench_state(w) != .Workspace do continue
		if pick(v.targets[targets[kind]], language) != nil do append(&out.elsewhere, kind)
	}
	out.languages = v.override_identifiers
	out.is_untrusted = slice.contains(restricted, item.key)
	return
}

// Changes a value; nil removes it. The promise settles when the file is written (see json_file_edit).
setting_write :: proc(w: ^wb.Workbench, scope: Setting_Scope, key: string, value: base.Js_Value, language := "") -> ^base.Promise(struct{}) {
	resource, in_workspace_file, ok := settings_file_of(w, scope)
	if !ok do return base.promise_rejected(struct{}, base.error_create("Open a folder first: this window has no folder settings."))
	Change :: struct {
		key, language: string,
		value:         base.Js_Value,
		in_workspace:  bool,
	}
	c := new_clone(Change{strings.clone(key, heap()), strings.clone(language, heap()), base.js_value_clone(value, heap()), in_workspace_file}, heap())
	return json_file_edit(w, resource, {c, proc(data: rawptr, root: base.Js_Value, steps: ^[dynamic]Json_Step) {
		c := (^Change)(data)
		path := make([dynamic]base.Json_Segment, context.temp_allocator)
		if c.in_workspace do append(&path, "settings")
		if c.language != "" do append(&path, fmt.tprintf("[%s]", c.language))
		append(&path, c.key)
		if c.value == nil {
			// Nothing to remove
			at := root
			for segment in path {
				o, is_object := at.(^base.Js_Object)
				if !is_object || !base.js_object_has(o, segment.(string)) do return
				at = base.js_object_get(o, segment.(string))
			}
		}
		append(steps, Json_Step{path[:], c.value})
	}, proc(data: rawptr) {
		c := (^Change)(data)
		delete(c.key, heap())
		delete(c.language, heap())
		base.js_value_destroy(c.value, heap())
		free(c, heap())
	}})
}

// The URI is in the temp allocator.
@(private)
settings_file_of :: proc(w: ^wb.Workbench, scope: Setting_Scope) -> (resource: base.Uri, in_workspace_file, ok: bool) {
	switch scope.kind {
	case .User: return base.uri_file(wb.application().paths.settings, context.temp_allocator), false, true
	case .Workspace:
		if file, has_file := w.workspace.configuration.?; has_file do return file, true, true
		if len(w.workspace.folders) == 0 do return
		return base.uri_join_path(w.workspace.folders[0].uri, wb.FOLDER_SETTINGS_PATH, allocator = context.temp_allocator), false, true
	case .Folder: return base.uri_join_path(scope.folder, wb.FOLDER_SETTINGS_PATH, allocator = context.temp_allocator), false, true
	}
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Search

Settings_Query :: struct {
	text:       string, // lower case, without the filters
	is_exact:   bool, // in quotes
	modified:   bool,
	untrusted:  bool, // @tag:requireTrustedWorkspace
	language:   string,
	ids:        [dynamic]string,
	features:   [dynamic]string,
	tags:       [dynamic]string,
	extensions: [dynamic]string, // ids
}

TRUST_TAG :: "requireTrustedWorkspace"

// All memory is temporary.
@(private)
parse_settings_query :: proc(text: string) -> (q: Settings_Query) {
	q.ids.allocator = context.temp_allocator
	q.features.allocator = context.temp_allocator
	q.tags.allocator = context.temp_allocator
	q.extensions.allocator = context.temp_allocator
	words := make([dynamic]string, context.temp_allocator)
	rest := strings.trim_space(text)
	for rest != "" {
		word: string
		end := 0
		quoted := false
		for end < len(rest) && (quoted || rest[end] != ' ') {
			if rest[end] == '"' do quoted = !quoted
			end += 1
		}
		word, rest = rest[:end], strings.trim_left_space(rest[end:])
		value :: proc(word, prefix: string) -> (string, bool) {
			if !strings.has_prefix(word, prefix) do return "", false
			return strings.trim(word[len(prefix):], "\""), true
		}
		if word == "@modified" do q.modified = true
		else if v, ok := value(word, "@lang:"); ok do q.language = v
		else if v2, ok2 := value(word, "@id:"); ok2 do append_list(&q.ids, v2)
		else if v3, ok3 := value(word, "@feature:"); ok3 do append_list(&q.features, v3)
		else if v5, ok5 := value(word, "@ext:"); ok5 do append_list(&q.extensions, v5)
		else if v4, ok4 := value(word, "@tag:"); ok4 {
			if v4 == TRUST_TAG do q.untrusted = true
			else do append_list(&q.tags, v4)
		} else do append(&words, word)
	}
	joined_words := strings.join(words[:], " ", context.temp_allocator)
	if len(joined_words) > 2 && joined_words[0] == '"' && joined_words[len(joined_words) - 1] == '"' {
		q.is_exact = true
		joined_words = joined_words[1:len(joined_words) - 1]
	}
	q.text = strings.to_lower(joined_words, context.temp_allocator)
	return
}

@(private = "file")
append_list :: proc(list: ^[dynamic]string, values: string) {
	for v in strings.split(values, ",", context.temp_allocator) do if v != "" do append(list, strings.to_lower(v, context.temp_allocator))
}

// How well the setting fits to the words; 0 = not at all.
@(private)
rank_setting :: proc(item: ^Setting_Item, q: Settings_Query, words: []string) -> int {
	text := q.text
	if text == "" do return 1
	word_starts :: proc(text, word: string) -> bool {
		from := 0
		for {
			i := strings.index(text[from:], word)
			if i < 0 do return false
			at := from + i
			if at == 0 || !(text[at - 1] >= 'a' && text[at - 1] <= 'z' || text[at - 1] >= '0' && text[at - 1] <= '9') do return true
			from = at + 1
		}
	}
	if q.is_exact {
		if item.low_key == text do return 1000
		if has(item.low_key, text) || has(item.low_name, text) do return 700
		return 300 if has(item.low_description, text) || has(item.low_words, text) else 0
	}
	if item.low_key == text do return 1000
	if strings.has_prefix(item.low_key, text) do return 900
	if has(item.low_key, text) do return 850
	if has(item.low_name, text) do return 820 if word_starts(item.low_name, text) else 780
	compact, _ := strings.remove_all(text, " ", context.temp_allocator)
	if compact != "" && has(item.low_key, compact) do return 760

	in_name, in_all, starts := 0, 0, 0
	for word in words {
		if has(item.low_name, word) || has(item.low_key, word) {
			in_name += 1
			in_all += 1
			if word_starts(item.low_name, word) do starts += 1
		} else if word_starts(item.low_description, word) || word_starts(item.low_words, word) do in_all += 1
	}
	if in_name == len(words) do return 600 + 100 * starts / len(words)
	if in_all == len(words) do return 300 + 200 * in_name / len(words)
	if has(item.low_description, text) do return 300
	if len(text) >= 3 && len(words) == 1 {
		// Letters in the right order, close together, starting with a word: "fntsz" finds "Font Size"
		if score := loose_score(item.low_name, text); score > 0 do return score
	}
	// Some of many words, for whole questions
	if len(words) >= 3 && in_name > 0 && in_all * 3 >= len(words) * 2 do return 100 + 50 * in_all / len(words)
	return 0
}

@(private = "file")
loose_score :: proc(name, text: string) -> int {
	best := 0
	for start in 0 ..< len(name) {
		if start > 0 && name[start - 1] != ' ' || name[start] != text[0] do continue
		at, gaps := start, 0
		found := true
		for i in 1 ..< len(text) {
			next := strings.index_byte(name[at + 1:], text[i])
			if next < 0 || next > 6 {
				found = false
				break
			}
			gaps += next
			at += next + 1
		}
		if found && gaps <= len(text) * 2 do best = max(best, max(1, 90 - gaps * 4))
	}
	return best
}

// Whether the filters (not the words) let the setting through.
@(private)
filter_setting :: proc(w: ^wb.Workbench, item: ^Setting_Item, q: Settings_Query, state: Setting_State, m: ^Settings_Model) -> bool {
	if q.modified && !state.is_configured do return false
	if q.untrusted && !(item.schema.restricted.? or_else false) do return false
	if q.language != "" && (item.schema.scope.? or_else .Window) != .Language_Overridable do return false
	if len(q.ids) > 0 {
		found := false
		for id in q.ids do if item.low_key == id || strings.contains_rune(id, '*') && wildcard(id, item.low_key) do found = true
		if !found do return false
	}
	if len(q.features) > 0 {
		found := false
		for feature in q.features do for g in m.groups do if id := strings.to_lower(g.id, context.temp_allocator); id == feature || strings.has_suffix(id, joined("/", feature)) || strings.has_prefix(id, joined(feature, "/")) {
			if slice.contains(g.items, item) do found = true
		}
		if !found do return false
	}
	if len(q.extensions) > 0 {
		found := false
		for id in q.extensions do if strings.equal_fold(item.schema.source.id, id) do found = true
		if !found do return false
	}
	for tag in q.tags {
		found := false
		for t in item.schema.tags do if strings.equal_fold(t, tag) do found = true
		if !found do return false
	}
	return true
}

@(private)
is_deprecated_setting :: proc(item: ^Setting_Item) -> bool {
	_, a := item.schema.deprecation_message.?
	_, b := item.schema.markdown_deprecation_message.?
	return a || b
}
