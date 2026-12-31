// Which documents this package understands (settings, keybindings, snippets, workspace files), their schemas and their diagnostics.
// Behaviour follows vscode/src/vs/workbench/contrib/preferences/browser/preferencesRenderers.ts (MIT).
package wb_settings

import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

Json_Kind :: enum u8 {
	None,
	User_Settings,
	Folder_Settings, // .vscode/settings.json
	Workspace_File, // *.code-workspace
	Default_Settings,
	Keybindings,
	Default_Keybindings,
	Language_Snippets, // <user>/snippets/<language>.json
	Global_Snippets, // *.code-snippets
	Launch, // .vscode/launch.json
	Tasks, // .vscode/tasks.json
}

MARKER_OWNER :: "settings"
SNIPPETS_SCHEMA_ID :: "vscode://schemas/snippets"
GLOBAL_SNIPPETS_SCHEMA_ID :: "vscode://schemas/global-snippets"
WORKSPACE_FILE_SCHEMA_ID :: "vscode://schemas/workspaceConfig"
LAUNCH_SCHEMA_ID :: "vscode://schemas/launch"
TASKS_SCHEMA_ID :: "vscode://schemas/tasks"

json_kind_of :: proc(w: ^wb.Workbench, uri: base.Uri) -> Json_Kind {
	if uri.scheme == DEFAULTS_SCHEME {
		if uri.path == DEFAULT_SETTINGS_PATH do return .Default_Settings
		if uri.path == DEFAULT_KEYBINDINGS_PATH do return .Default_Keybindings
		return .None
	}
	if uri.scheme != base.SCHEMAS_FILE do return .None
	paths := wb.application().paths
	path := base.uri_fs_path(uri, context.temp_allocator)
	name := base.resources_basename(uri)
	switch {
	case same_path(w, uri, paths.settings): return .User_Settings
	case same_path(w, uri, paths.keybindings): return .Keybindings
	case strings.has_suffix(name, SNIPPETS_EXTENSION): return .Global_Snippets
	case strings.has_suffix(name, ".code-workspace"): return .Workspace_File
	case strings.has_suffix(path, "/.vscode/settings.json"): return .Folder_Settings
	case strings.has_suffix(path, "/.vscode/launch.json"): return .Launch
	case strings.has_suffix(path, "/.vscode/tasks.json"): return .Tasks
	case strings.has_suffix(name, ".json") && strings.has_prefix(path, joined(user_snippets_folder(), "/")): return .Language_Snippets
	}
	return .None
}

@(private = "file")
same_path :: proc(w: ^wb.Workbench, uri: base.Uri, path: string) -> bool {
	return path != "" && base.ext_uri_is_equal(w.services.uri_identity.ext_uri, uri, base.uri_file(path, context.temp_allocator))
}

// nil when nobody registered one.
json_schema_of_kind :: proc(kind: Json_Kind) -> ^base.Json_Schema {
	id: string
	switch kind {
	case .None: return nil
	case .User_Settings, .Folder_Settings, .Default_Settings:
		return platform.configuration_registry_get_settings_schema(platform.get_configuration_registry(), .All)
	case .Keybindings, .Default_Keybindings: id = "vscode://schemas/keybindings"
	case .Workspace_File: id = WORKSPACE_FILE_SCHEMA_ID
	case .Language_Snippets: id = SNIPPETS_SCHEMA_ID
	case .Global_Snippets: id = GLOBAL_SNIPPETS_SCHEMA_ID
	case .Launch: id = LAUNCH_SCHEMA_ID
	case .Tasks: id = TASKS_SCHEMA_ID
	}
	return base.js_map_get(platform.json_contribution_registry_get_schema_contributions(platform.get_json_contribution_registry()), id) or_else nil
}

// ---------------------------------------------------------------------------------------------------------------------
// The schemas of this package

@(private = "file") text_schema := base.Json_Schema{type = {.String}}
@(private = "file") folder_path_schema := base.Json_Schema{type = {.String}, description = "A file path. e.g. `/root/folderA` or `./folderA` for a relative path that will be resolved against the location of the workspace file."}
@(private = "file") folder_name_schema := base.Json_Schema{type = {.String}, description = "An optional name for the folder. "}
@(private = "file") folder_uri_schema := base.Json_Schema{type = {.String}, description = "URI of the folder"}
@(private = "file") folder_schema := base.Json_Schema{type = {.Object}}
@(private = "file") folders_schema := base.Json_Schema{type = {.Array}, min_items = 0, unique_items = true, description = "List of folders to be loaded in the workspace.", items = &folder_schema}
@(private = "file") workspace_settings_schema := base.Json_Schema{type = {.Object}, description = "Workspace settings"}
@(private = "file") workspace_launch_schema := base.Json_Schema{type = {.Object}, description = "Workspace launch configurations"}
@(private = "file") workspace_tasks_schema := base.Json_Schema{type = {.Object}, description = "Workspace task configurations"}
@(private = "file") workspace_extensions_schema := base.Json_Schema{type = {.Object}, description = "Workspace extensions"}
@(private = "file") workspace_file_schema := base.Json_Schema{type = {.Object}, allow_comments = true, allow_trailing_commas = true}

@(private = "file") prefix_schema := base.Json_Schema{description = "The prefix to use when selecting the snippet in intellisense", type = {.String, .Array}, items = &text_schema}
@(private = "file") file_template_schema := base.Json_Schema{description = "The snippet is meant to populate or replace a whole file", type = {.Boolean}}
@(private = "file") body_schema := base.Json_Schema{
	markdown_description = "The snippet content. Use `$1`, `${1:defaultText}` to define cursor positions, use `$0` for the final cursor position. Insert variable values with `${varName}` and `${varName:defaultText}`, e.g. `This is file: $TM_FILENAME`.",
	type                 = {.String, .Array},
	items                = &text_schema,
}
@(private = "file") description_schema := base.Json_Schema{description = "The snippet description.", type = {.String, .Array}, items = &text_schema}
@(private = "file") scope_schema := base.Json_Schema{description = "A list of language names to which this snippet applies, e.g. 'typescript,javascript'.", type = {.String}}
@(private = "file") include_schema := base.Json_Schema{
	markdown_description = "A list of glob patterns to include the snippet for specific files, e.g. `[\"**/*.test.ts\", \"*.spec.ts\"]` or `\"**/*.spec.ts\"`. Patterns will match on the absolute path of a file if they contain a path separator and will match on the name of the file otherwise. You can exclude matching files via the `exclude` property.",
	type                 = {.String, .Array},
	items                = &text_schema,
}
@(private = "file") exclude_schema := base.Json_Schema{
	markdown_description = "A list of glob patterns to exclude the snippet from specific files, e.g. `[\"**/*.min.js\"]` or `\"**/*.min.js\"`. Patterns will match on the absolute path of a file if they contain a path separator and will match on the name of the file otherwise. Exclude patterns take precedence over `include` patterns.",
	type                 = {.String, .Array},
	items                = &text_schema,
}
@(private = "file") snippet_required := [?]string{"body"}
@(private = "file") folder_path_required := [?]string{"path"}
@(private = "file") folder_uri_required := [?]string{"uri"}
@(private = "file") folder_by_path := base.Json_Schema{required = folder_path_required[:]}
@(private = "file") folder_by_uri := base.Json_Schema{required = folder_uri_required[:]}
@(private = "file") folder_forms := [?]^base.Json_Schema{&folder_by_path, &folder_by_uri}
@(private = "file") snippet_schema := base.Json_Schema{type = {.Object}, required = snippet_required[:], additional_properties = false}
@(private = "file") global_snippet_schema := base.Json_Schema{type = {.Object}, required = snippet_required[:], additional_properties = false}
@(private = "file") snippets_schema := base.Json_Schema{type = {.Object}, description = "User snippet configuration", allow_comments = true, allow_trailing_commas = true, additional_properties = &snippet_schema}
@(private = "file") global_snippets_schema := base.Json_Schema{type = {.Object}, description = "User snippet configuration", allow_comments = true, allow_trailing_commas = true, additional_properties = &global_snippet_schema}
@(private = "file") snippet_examples: [2]base.Json_Schema_Snippet

@(private = "file")
schema_objects: base.Js_Value // the bodies of the examples

@(private)
register_json_schemas :: proc() {
	set :: proc(s: ^base.Json_Schema, name: string, child: ^base.Json_Schema) {
		if s.properties.entries.allocator.procedure == nil do base.js_map_init(&s.properties, heap())
		base.js_map_set(&s.properties, name, child)
	}
	for s in ([?]^base.Json_Schema{&snippet_schema, &global_snippet_schema}) {
		set(s, "prefix", &prefix_schema)
		set(s, "isFileTemplate", &file_template_schema)
		set(s, "body", &body_schema)
		set(s, "description", &description_schema)
		set(s, "include", &include_schema)
		set(s, "exclude", &exclude_schema)
	}
	set(&global_snippet_schema, "scope", &scope_schema)

	schema_objects = base.json_parse(`[
		{"${1:snippetName}": {"prefix": "${2:prefix}", "body": "${3:snippet}", "description": "${4:description}"}},
		{"${1:snippetName}": {"scope": "${2:scope}", "prefix": "${3:prefix}", "body": "${4:snippet}", "description": "${5:description}"}}
	]`, nil, allocator = heap())
	bodies := schema_objects.(^base.Js_Array).items
	snippet_examples[0] = {label = "Empty snippet", body = bodies[0]}
	snippet_examples[1] = {label = "Empty snippet", body = bodies[1]}
	snippets_schema.default_snippets = snippet_examples[:1]
	global_snippets_schema.default_snippets = snippet_examples[1:]

	set(&folder_schema, "path", &folder_path_schema)
	set(&folder_schema, "name", &folder_name_schema)
	set(&folder_schema, "uri", &folder_uri_schema)
	folder_schema.any_of = folder_forms[:]
	workspace_settings_schema.ref = "vscode://schemas/settings/all"
	set(&workspace_file_schema, "folders", &folders_schema)
	set(&workspace_file_schema, "settings", &workspace_settings_schema)
	set(&workspace_file_schema, "launch", &workspace_launch_schema)
	set(&workspace_file_schema, "tasks", &workspace_tasks_schema)
	set(&workspace_file_schema, "extensions", &workspace_extensions_schema)

	r := platform.get_json_contribution_registry()
	wb.register_disposable(platform.json_contribution_registry_register_schema(r, SNIPPETS_SCHEMA_ID, &snippets_schema))
	wb.register_disposable(platform.json_contribution_registry_register_schema(r, GLOBAL_SNIPPETS_SCHEMA_ID, &global_snippets_schema))
	wb.register_disposable(platform.json_contribution_registry_register_schema(r, WORKSPACE_FILE_SCHEMA_ID, &workspace_file_schema))
	wb.register_disposable(platform.json_contribution_registry_register_schema(r, "vscode://schemas/settings/all",
		platform.configuration_registry_get_settings_schema(platform.get_configuration_registry(), .All)))
}

@(private)
json_documents_shutdown :: proc() {
	for s in ([?]^base.Json_Schema{&snippet_schema, &global_snippet_schema, &folder_schema, &workspace_file_schema}) do base.js_map_destroy(&s.properties)
	base.js_value_destroy(schema_objects, heap())
	schema_objects = nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Problems of a document

// All memory is temporary.
json_problems :: proc(w: ^wb.Workbench, kind: Json_Kind, text: string16) -> []Json_Problem {
	tree: base.Json_Tree
	errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
	base.json_parse_tree(&tree, text, &errors, {allow_trailing_comma = true, allow_empty_content = true})
	defer base.json_tree_destroy(&tree)
	out := make([dynamic]Json_Problem, context.temp_allocator)
	for e in errors do append(&out, Json_Problem{e.offset, max(e.length, 1), json_parse_error_message(e.error), .Error, false})
	if tree.root == nil do return out[:]

	check := json_check_create()
	schema := json_schema_of_kind(kind)
	json_check(&check, tree.root, {schema, schema})
	append(&out, ..check.problems[:])
	duplicate_keys(tree.root, &out)
	#partial switch kind {
	case .User_Settings, .Folder_Settings: settings_problems(w, kind, tree.root, &out)
	case .Workspace_File:
		_, settings := node_property(tree.root, "settings")
		settings_problems(w, kind, settings, &out)
	case .Keybindings: keybinding_problems(w, tree.root, &out)
	}
	return out[:]
}

@(private = "file")
duplicate_keys :: proc(node: ^base.Json_Node, out: ^[dynamic]Json_Problem) {
	if node.type == .Object {
		seen := make(map[string]^base.Json_Node, context.temp_allocator)
		for property in node.children {
			if len(property.children) == 0 do continue
			key := property.children[0]
			name := key.value.(string) or_else ""
			if first, twice := seen[name]; twice {
				if first != nil do append(out, Json_Problem{first.offset, node_length(first), "Duplicate object key", .Warning, false})
				seen[name] = nil
				append(out, Json_Problem{key.offset, node_length(key), "Duplicate object key", .Warning, false})
			} else do seen[name] = key
		}
	}
	for child in node.children do duplicate_keys(child, out)
}

// Settings that the file cannot decide.
@(private = "file")
settings_problems :: proc(w: ^wb.Workbench, kind: Json_Kind, settings: ^base.Json_Node, out: ^[dynamic]Json_Problem) {
	if settings == nil || settings.type != .Object do return
	r := platform.get_configuration_registry()
	properties := platform.configuration_registry_get_configuration_properties(r)
	excluded := platform.configuration_registry_get_excluded_configuration_properties(r)
	for property in settings.children {
		if len(property.children) == 0 do continue
		key := property.children[0]
		name := key.value.(string) or_else ""
		if platform.is_override_property(name) {
			if len(property.children) > 1 do language_problems(property.children[1], properties, excluded, out)
			continue
		}
		schema := base.js_map_get(properties, name) or_else nil
		if schema == nil {
			if !base.js_map_has(excluded, name) do append(out, Json_Problem{key.offset, node_length(key), "Unknown Configuration Setting", .Hint, false})
			continue
		}
		if kind == .User_Settings do continue
		if message := scope_problem(w, kind, name, schema); message != "" do append(out, Json_Problem{key.offset, node_length(key), message, .Hint if strings.has_prefix(message, "This setting cannot be applied in this") else .Warning, false})
	}
}

// Why a file of a folder or workspace cannot decide the setting; "" when it can.
@(private)
scope_problem :: proc(w: ^wb.Workbench, kind: Json_Kind, key: string, schema: ^platform.Configuration_Property_Schema) -> string {
	#partial switch schema.scope.? or_else .Window {
	case .Application: return "This setting has an application scope and can be set only in the user settings file."
	case .Machine, .Application_Machine: return "This setting has a machine scope and can be applied only in user settings. The value of this file is ignored."
	case .Window:
		if kind == .Folder_Settings && len(w.workspace.folders) > 1 do return "This setting cannot be applied in this workspace. It will be applied when you open the containing workspace folder directly."
	}
	if (schema.restricted.? or_else false) && !wb.workspace_is_trusted(w) do return "This setting can only be applied in a trusted workspace. Its value is ignored until you trust the folder."
	return ""
}

@(private = "file")
language_problems :: proc(block: ^base.Json_Node, properties, excluded: ^base.Js_Map(string, ^platform.Configuration_Property_Schema), out: ^[dynamic]Json_Problem) {
	if block.type != .Object do return
	for property in block.children {
		if len(property.children) == 0 do continue
		key := property.children[0]
		name := key.value.(string) or_else ""
		schema := base.js_map_get(properties, name) or_else nil
		if schema == nil {
			if !base.js_map_has(excluded, name) do append(out, Json_Problem{key.offset, node_length(key), "Unknown Configuration Setting", .Hint, false})
		} else if (schema.scope.? or_else .Window) != .Language_Overridable {
			append(out, Json_Problem{key.offset, node_length(key), "This setting cannot be set for a language. It is ignored here.", .Warning, false})
		}
	}
}

@(private = "file")
keybinding_problems :: proc(w: ^wb.Workbench, root: ^base.Json_Node, out: ^[dynamic]Json_Problem) {
	if root.type != .Array do return
	for item in root.children {
		if _, key := node_property(item, "key"); key != nil {
			if text, ok := key.value.(string); ok && strings.trim_space(text) != "" {
				resolved := platform.keybinding_service_resolve_user_binding(w.services.keybindings, text)
				if len(resolved) == 0 do append(out, Json_Problem{key.offset, node_length(key), "You won't be able to produce this key combination under your current keyboard layout.", .Warning, false})
			}
		}
		if _, when_ := node_property(item, "when"); when_ != nil {
			text, ok := when_.value.(string)
			if !ok || strings.trim_space(text) == "" do continue
			for e in platform.validate_when_clause(text, context.temp_allocator) {
				// The position inside of the string is only exact without escapes
				message := e.error_message
				append(out, Json_Problem{when_.offset, node_length(when_), message, .Warning, false})
			}
		}
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Diagnostics of open documents, one object per window

@(private)
Json_Diagnostics :: struct {
	window: int,
	docs:   [dynamic]^Checked_Document,
	store:  base.Disposable_Store,
}

@(private = "file")
Checked_Document :: struct {
	owner:    ^Json_Diagnostics,
	file:     ^wb.Text_File, // borrowed until on_will_destroy
	model:    ^ec.Text_Model,
	kind:     Json_Kind,
	resource: base.Uri,
	timer:    base.Timer,
	listener: base.Disposable,
}

@(private = "file")
CHECK_DELAY :: 300 // ms

@(private)
json_diagnostics_create :: proc(w: ^wb.Workbench) -> ^Json_Diagnostics {
	d := new(Json_Diagnostics, heap())
	d.window = w.id
	d.docs.allocator = heap()
	d.store.items.allocator = heap()
	files := wb.editors_of(w).files
	for f in files.list do watch_document(d, w, f)
	base.store_add(&d.store, base.subscribe(&files.on_did_resolve, d, proc(data: rawptr, f: ^wb.Text_File) {
		d := (^Json_Diagnostics)(data)
		if w := wb.application_get_window(d.window); w != nil do watch_document(d, w, f)
	}))
	base.store_add(&d.store, base.subscribe(&files.on_will_destroy, d, proc(data: rawptr, f: ^wb.Text_File) {
		d := (^Json_Diagnostics)(data)
		for doc, i in d.docs do if doc.file == f {
			unordered_remove(&d.docs, i)
			forget_document(doc, true)
			return
		}
	}))
	again :: proc(data: rawptr) {
		for doc in (^Json_Diagnostics)(data).docs do schedule(doc)
	}
	r := platform.get_configuration_registry()
	base.store_add(&d.store, base.subscribe(&r.on_did_schema_change, d, proc(data: rawptr, _: struct{}) {again(data)}))
	base.store_add(&d.store, base.subscribe(&w.trust.management.on_did_change_trust, d, proc(data: rawptr, _: bool) {again(data)}))
	base.store_add(&d.store, base.subscribe(&w.services.keybindings.on_did_update_keybindings, d, proc(data: rawptr, _: struct{}) {again(data)}))
	return d
}

@(private)
json_diagnostics_destroy :: proc(d: ^Json_Diagnostics) {
	base.store_destroy(&d.store)
	for doc in d.docs do forget_document(doc, false)
	delete(d.docs)
	free(d, heap())
}

@(private = "file")
watch_document :: proc(d: ^Json_Diagnostics, w: ^wb.Workbench, f: ^wb.Text_File) {
	if f.model == nil do return
	for doc in d.docs do if doc.file == f {
		if doc.model != f.model {
			base.dispose(&doc.listener)
			doc.model = f.model
			listen(doc)
		}
		schedule(doc)
		return
	}
	kind := json_kind_of(w, f.resource)
	if kind == .None || kind == .Default_Settings || kind == .Default_Keybindings do return
	doc := new_clone(Checked_Document{owner = d, file = f, model = f.model, kind = kind, resource = base.uri_clone(f.resource, heap())}, heap())
	append(&d.docs, doc)
	listen(doc)
	schedule(doc)
}

@(private = "file")
listen :: proc(doc: ^Checked_Document) {
	doc.listener = base.subscribe(&doc.model.on_did_change_content, doc, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {schedule((^Checked_Document)(data))})
}

@(private = "file")
forget_document :: proc(doc: ^Checked_Document, clear_markers: bool) {
	wb.sh_clear_timer(&doc.timer)
	base.dispose(&doc.listener)
	if w := wb.application_get_window(doc.owner.window); w != nil && clear_markers do platform.marker_service_remove(w.services.markers, MARKER_OWNER, {doc.resource})
	base.uri_destroy(doc.resource, heap())
	free(doc, heap())
}

@(private = "file")
schedule :: proc(doc: ^Checked_Document) {
	wb.sh_clear_timer(&doc.timer)
	doc.timer = base.set_timeout(CHECK_DELAY, doc, proc(data: rawptr) {
		doc := (^Checked_Document)(data)
		doc.timer = 0
		w := wb.application_get_window(doc.owner.window)
		if w == nil || ec.text_model_is_disposed(doc.model) do return
		text := ec.text_model_get_value(doc.model, allocator = context.temp_allocator)
		problems := json_problems(w, doc.kind, text)
		markers := make([]platform.Marker_Data, len(problems), context.temp_allocator)
		unnecessary := [?]platform.Marker_Tag{.Unnecessary}
		deprecated := [?]platform.Marker_Tag{.Deprecated}
		for p, i in problems {
			start := ec.text_model_get_position_at(doc.model, p.offset)
			end := ec.text_model_get_position_at(doc.model, p.offset + p.length)
			markers[i] = {
				severity = .Hint if p.is_deprecation else p.severity, message = p.message, source = "jsonc", start_line_number = start.line_number, start_column = start.column,
				end_line_number = end.line_number, end_column = end.column,
			}
			if p.is_deprecation do markers[i].tags = deprecated[:]
			else if p.severity == .Hint do markers[i].tags = unnecessary[:]
		}
		platform.marker_service_change_one(w.services.markers, MARKER_OWNER, doc.resource, markers)
	})
}

// The document of a model, if this package understands it.
@(private)
json_kind_of_model :: proc(window: int, model: ^ec.Text_Model) -> (w: ^wb.Workbench, kind: Json_Kind) {
	w = wb.application_get_window(window)
	if w == nil do return nil, .None
	return w, json_kind_of(w, model.uri)
}
