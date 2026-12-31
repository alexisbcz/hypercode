// settings.json and keybindings.json as text, and the documents with all defaults. Behaviour follows
// vscode/src/vs/workbench/services/preferences/{browser/preferencesService,common/preferencesModels}.ts (MIT).
package wb_settings

import "core:fmt"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

DEFAULTS_SCHEME :: "hypercode-defaults"
DEFAULT_SETTINGS_PATH :: "/defaultSettings.jsonc"
DEFAULT_KEYBINDINGS_PATH :: "/defaultKeybindings.jsonc"

@(private)
SETTINGS_TEMPLATE :: "{\n}\n"
@(private)
KEYBINDINGS_TEMPLATE :: "// Place your key bindings in this file to override the defaults\n[\n]\n"
@(private = "file")
WORKSPACE_TEMPLATE :: "{\n\t\"folders\": [],\n\t\"settings\": {}\n}\n"

@(private)
default_document :: proc(path: string) -> base.Uri {return {scheme = DEFAULTS_SCHEME, path = path}}

@(private)
sorted_languages :: proc(w: ^wb.Workbench) -> []ec.Language_Name_Id_Pair {
	return ec.language_service_get_sorted_registered_language_names(w.editor_services.languages, context.temp_allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// The defaults

// All settings with their descriptions and defaults, as VS Code writes them. Temporary.
default_settings_text :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "// Default settings. They cannot be edited here: copy what you want to change into your settings.json.\n{\n")
	model := settings_model_create()
	defer settings_model_destroy(model)
	first := true
	for g in model.groups {
		if g.id == "commonlyUsed" || len(g.items) == 0 do continue
		if !first do strings.write_byte(&b, '\n')
		fmt.sbprintf(&b, "\t// %s\n", g.label)
		for item in g.items {
			strings.write_byte(&b, '\n')
			description := schema_markdown(item.schema)
			if message, ok := item.schema.deprecation_message.?; ok do description = joined(description, "\n", message)
			else if markdown, has_markdown := item.schema.markdown_deprecation_message.?; has_markdown do description = joined(description, "\n", markdown)
			for line in strings.split_lines(fix_code_links(description), context.temp_allocator) do fmt.sbprintf(&b, "\t// %s\n", line)
			for value, i in item.schema.enum_ {
				text := item.schema.markdown_enum_descriptions[i] if i < len(item.schema.markdown_enum_descriptions) else ""
				if text == "" && i < len(item.schema.enum_descriptions) do text = item.schema.enum_descriptions[i]
				flat, _ := strings.replace_all(text, "\n", " ", context.temp_allocator)
				fmt.sbprintf(&b, "\t//  - %s%s%s\n", value.(string) or_else json_value_text(value), ": " if flat != "" else "", flat)
			}
			if where_ := describe_scope(item.schema); where_ != "" do fmt.sbprintf(&b, "\t// %s\n", where_)
			value := base.json_to_formatted_string(item.schema.default if item.schema.default != nil else base.Js_Value(base.Js_Null{}), {insert_spaces = false}, context.temp_allocator)
			indented, _ := strings.replace_all(value, "\n", "\n\t", context.temp_allocator)
			fmt.sbprintf(&b, "\t%s: %s,\n", json_value_text(item.key), indented)
			first = false
		}
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

@(private = "file")
fix_code_links :: proc(text: string) -> string {
	out, _ := strings.replace_all(text, "`#", "`", context.temp_allocator)
	out, _ = strings.replace_all(out, "#`", "`", context.temp_allocator)
	return out
}

@(private = "file")
describe_scope :: proc(s: ^platform.Configuration_Property_Schema) -> string {
	#partial switch s.scope.? or_else .Window {
	case .Application: return "Only in the user settings: it applies to the whole application."
	case .Machine, .Application_Machine: return "Only in the user settings: it applies to this machine."
	}
	return "Ignored in the settings of a folder that is not trusted." if s.restricted.? or_else false else ""
}

@(private)
register_default_documents :: proc(w: ^wb.Workbench, store: ^base.Disposable_Store) {
	files := wb.editors_of(w).files
	base.store_add(store, wb.text_files_register_content_provider(files, DEFAULTS_SCHEME, {nil, proc(_: rawptr, w: ^wb.Workbench, resource: base.Uri) -> ^base.Promise(string16) {
		text: string
		switch resource.path {
		case DEFAULT_SETTINGS_PATH: text = default_settings_text()
		case DEFAULT_KEYBINDINGS_PATH: text = platform.keybinding_service_get_default_keybindings_content(w.services.keybindings, context.temp_allocator)
		case: return base.promise_rejected(string16, base.error_create("There is no such document."))
		}
		return base.promise_resolved(base.string_to_utf16(text, heap()), proc(value: string16) {delete(value, heap())})
	}}))
	Watch :: struct {
		window: int,
		timer:  base.Timer,
		store:  base.Disposable_Store,
	}
	watch := new_clone(Watch{window = w.id}, heap())
	watch.store.items.allocator = heap()
	again :: proc(data: rawptr) {
		watch := (^Watch)(data)
		if watch.timer != 0 do return
		watch.timer = base.set_timeout(500, watch, proc(data: rawptr) {
			watch := (^Watch)(data)
			watch.timer = 0
			window := wb.application_get_window(watch.window)
			if window == nil do return
			for path in ([?]string{DEFAULT_SETTINGS_PATH, DEFAULT_KEYBINDINGS_PATH}) do wb.text_files_refresh_virtual(wb.editors_of(window).files, default_document(path))
		})
	}
	base.store_add(&watch.store, base.subscribe(&platform.get_configuration_registry().on_did_update_configuration, watch, proc(data: rawptr, _: platform.Configuration_Registry_Update) {again(data)}))
	base.store_add(&watch.store, base.subscribe(&w.services.keybindings.on_did_update_keybindings, watch, proc(data: rawptr, _: struct{}) {again(data)}))
	base.store_add(store, base.to_disposable(watch, proc(data: rawptr) {
		watch := (^Watch)(data)
		wb.sh_clear_timer(&watch.timer)
		base.store_destroy(&watch.store)
		free(watch, heap())
	}))
}

// ---------------------------------------------------------------------------------------------------------------------
// Opening

// The file of a scope; made when it is missing. With the setting workbench.settings.openDefaultSettings the defaults open beside it.
open_settings_file :: proc(w: ^wb.Workbench, scope: Setting_Scope) {
	resource, in_workspace, ok := settings_file_of(w, scope)
	if !ok {
		platform.notification_service_info(w.services.notification, "Open a folder first: this window has no folder settings.")
		return
	}
	beside := wb.sh_bool(w, "workbench.settings.useSplitJSON") || wb.sh_bool(w, "workbench.settings.openDefaultSettings")
	if beside do open_resource(w, default_document(DEFAULT_SETTINGS_PATH), label = "Default Settings")
	open_or_create(w, resource, WORKSPACE_TEMPLATE if in_workspace else SETTINGS_TEMPLATE, target = .Side_Group if beside else .Active_Group)
}

// The defaults on the left, the settings of the user on the right.
open_default_settings :: proc(w: ^wb.Workbench, with_user_settings := false) {
	open_resource(w, default_document(DEFAULT_SETTINGS_PATH), label = "Default Settings")
	if !with_user_settings do return
	resource, _, _ := settings_file_of(w, {kind = .User})
	open_or_create(w, resource, SETTINGS_TEMPLATE, target = .Side_Group)
}

open_keybindings_file :: proc(w: ^wb.Workbench) {
	beside := wb.sh_bool(w, "workbench.settings.openDefaultKeybindings", false)
	if beside do open_resource(w, default_document(DEFAULT_KEYBINDINGS_PATH), label = "Default Keybindings")
	open_or_create(w, base.uri_file(wb.application().paths.keybindings, context.temp_allocator), KEYBINDINGS_TEMPLATE, target = .Side_Group if beside else .Active_Group)
}

// ---------------------------------------------------------------------------------------------------------------------
// Showing one setting in its file

@(private = "file")
Reveal :: struct {
	window:        int,
	resource:      base.Uri,
	key, language: string,
	in_workspace:  bool,
}

@(private = "file")
reveal_free :: proc(data: rawptr) {
	r := (^Reveal)(data)
	base.uri_destroy(r.resource, heap())
	delete(r.key, heap())
	delete(r.language, heap())
	free(r, heap())
}

// Opens the file with the cursor at the setting. A setting that is not in the file yet is added with its value of now, not saved, so that
// the user can write.
reveal_setting_in_file :: proc(w: ^wb.Workbench, scope: Setting_Scope, key, language: string) {
	resource, in_workspace, ok := settings_file_of(w, scope)
	if !ok do return
	r := new_clone(Reveal{w.id, base.uri_clone(resource, heap()), strings.clone(key, heap()), strings.clone(language, heap()), in_workspace}, heap())
	exists := platform.file_service_exists(w.services.files, resource)
	defer base.promise_release(exists)
	settled_then(exists, r, proc(data: rawptr, exists: bool, err: base.Error) {
		r := (^Reveal)(data)
		w := wb.application_get_window(r.window)
		if w == nil {
			reveal_free(r)
			return
		}
		if exists {
			reveal_open(r, w)
			return
		}
		template: string = WORKSPACE_TEMPLATE if r.in_workspace else SETTINGS_TEMPLATE
		written := platform.file_service_write_file(w.services.files, r.resource, transmute([]u8)template)
		defer base.promise_release(written)
		settled_then(written, r, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
			r := (^Reveal)(data)
			window := wb.application_get_window(r.window)
			if window != nil && err == nil {
				reveal_open(r, window)
				return
			}
			if window != nil do wb.sh_report(window, err)
			reveal_free(r)
		})
	})
}

@(private = "file")
reveal_open :: proc(r: ^Reveal, w: ^wb.Workbench) {
	untyped := platform.Untyped_Editor_Input{resource = r.resource}
	untyped.options.pinned = true
	untyped.options.reveal_if_opened = true
	p := w.editors.open(w.editors.data, untyped, .Active_Group)
	if p == nil {
		reveal_free(r)
		return
	}
	defer base.promise_release(p)
	settled_then(p, r, proc(data: rawptr, pane: ^wb.Editor_Pane, err: base.Error) {
		r := (^Reveal)(data)
		defer reveal_free(r)
		w := wb.application_get_window(r.window)
		if w == nil do return
		if err != nil {
			wb.sh_report(w, err)
			return
		}
		if pane == nil || pane.get_code_editor == nil do return
		editor := pane.get_code_editor(pane)
		if editor == nil || !eb.code_editor_has_model(editor) do return
		reveal_in_editor(r, w, editor)
	})
}

@(private = "file")
reveal_in_editor :: proc(r: ^Reveal, w: ^wb.Workbench, editor: ^eb.Code_Editor) {
	model := eb.code_editor_get_model(editor)
	path := make([dynamic]base.Json_Segment, context.temp_allocator)
	if r.in_workspace do append(&path, "settings")
	if r.language != "" do append(&path, fmt.tprintf("[%s]", r.language))
	append(&path, r.key)
	select :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, path: []base.Json_Segment) -> bool {
		text := ec.text_model_get_value(model, allocator = context.temp_allocator)
		tree: base.Json_Tree
		base.json_parse_tree(&tree, text, nil, {allow_trailing_comma = true, allow_empty_content = true})
		defer base.json_tree_destroy(&tree)
		node := base.json_find_node_at_location(tree.root, path)
		if node == nil do return false
		start := ec.text_model_get_position_at(model, node.offset)
		end := ec.text_model_get_position_at(model, node_end(node, len(text)))
		range := ec.Range{start.line_number, start.column, end.line_number, end.column}
		eb.code_editor_set_selection(editor, range)
		eb.code_editor_reveal_range_in_center_if_outside_viewport(editor, range)
		eb.code_editor_focus(editor)
		return true
	}
	if select(editor, model, path[:]) do return
	text := ec.text_model_get_value(model, allocator = context.temp_allocator)
	errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
	_ = base.json_parse(text, &errors, {allow_trailing_comma = true, allow_empty_content = true}, context.temp_allocator)
	if len(errors) > 0 { // nothing is added to a file with errors
		eb.code_editor_focus(editor)
		return
	}
	overrides := platform.Configuration_Overrides{override_identifier = r.language}
	value := platform.configuration_service_get_value(w.services.configuration, r.key, overrides = overrides)
	if value == nil do value = base.Js_Null{}
	edits, ok := base.json_set_property(text, path[:], value, json_formatting(w), allocator = context.temp_allocator)
	if !ok do return
	changes := make([]ec.Identified_Single_Edit_Operation, len(edits), context.temp_allocator)
	for edit, i in edits {
		start := ec.text_model_get_position_at(model, edit.offset)
		end := ec.text_model_get_position_at(model, edit.offset + edit.length)
		changes[i] = {range = {start.line_number, start.column, end.line_number, end.column}, text = edit.content}
	}
	eb.code_editor_push_undo_stop(editor)
	eb.code_editor_execute_edits(editor, "settings", changes)
	eb.code_editor_push_undo_stop(editor)
	select(editor, model, path[:])
}
