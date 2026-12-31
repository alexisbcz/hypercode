// What the package adds to the application. `register_settings` is its only entry point: the app calls it once, before the
// settings are read and windows exist.
package wb_settings

import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
CMD :: base.KEY_MOD_CTRL_CMD

@(private = "file")
Run :: proc(data: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value)

// One per window.
@(private = "file")
Instance :: struct {
	providers:   rawptr,
	diagnostics: ^Json_Diagnostics,
	window:      int,
	snippets:    ^Snippets,
}

@(private = "file")
EDITOR_VALUES := [?]base.Js_Value{"ui", "json"}
@(private = "file")
EDITOR_TEXTS := [?]string{"Use the settings editor.", "Use the JSON file."}
@(private = "file")
SETTINGS_TYPES := [?]string{SETTINGS_INPUT}
@(private = "file")
KEYBINDINGS_TYPES := [?]string{KEYBINDINGS_INPUT}

register_settings :: proc() {
	register_json_schemas()
	wb.register_disposable(base.to_disposable(nil, proc(_: rawptr) {
		json_documents_shutdown()
		json_schema_shutdown()
		json_files_shutdown()
		delete(editors)
		delete(keybinding_editors)
		editors, keybinding_editors = nil, nil
	}))
	wb.register_settings("workbench.settings", "Settings Editor", 100, {
		wb.setting_enum("workbench.settings.editor", "Determines which editor to use for the settings.", "ui", EDITOR_VALUES[:], EDITOR_TEXTS[:]),
		wb.setting_bool("workbench.settings.openDefaultSettings", "Controls whether opening the settings file also opens a file with all default settings beside it.", false),
		wb.setting_bool("workbench.settings.useSplitJSON", "Controls whether to use the split JSON editor when editing settings as JSON.", false),
		wb.setting_bool("workbench.settings.openDefaultKeybindings", "Controls whether opening the keybindings file also opens a file with all default keybindings beside it.", false),
	})
	wb.register_settings("editor.snippets", "Snippets", 6, {
		wb.setting_bool(SNIPPET_ACTIONS_SETTING, "Controls if surround-with-snippets or file template snippets show as Code Actions.", true),
	})

	wb.register_editor_pane({id = SETTINGS_PANE, name = "Settings Editor", input_types = SETTINGS_TYPES[:], create = settings_pane_create})
	wb.register_editor_pane({id = KEYBINDINGS_PANE, name = "Keyboard Shortcuts Editor", input_types = KEYBINDINGS_TYPES[:], create = keybindings_pane_create})
	serialize :: proc(_: rawptr, _: ^wb.Workbench, _: ^wb.Editor_Input, allocator := context.allocator) -> (string, bool) {return strings.clone("{}", allocator), true}
	wb.register_editor_serializer({type_id = SETTINGS_INPUT, serialize = serialize, deserialize = proc(_: rawptr, _: ^wb.Workbench, _: string) -> ^wb.Editor_Input {return settings_input_create()}})
	wb.register_editor_serializer({type_id = KEYBINDINGS_INPUT, serialize = serialize, deserialize = proc(_: rawptr, _: ^wb.Workbench, _: string) -> ^wb.Editor_Input {return keybindings_input_create()}})

	wb.register_feature({
		id = "settings", phase = .Starting,
		create = proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
			i := new(Instance, heap())
			i.window = w.id
			i.providers = json_providers_create(w)
			i.diagnostics = json_diagnostics_create(w)
			i.snippets = snippets_create(w)
			return i
		},
		destroy = proc(instance: rawptr) {
			i := (^Instance)(instance)
			define_boxes_close(i.window)
			snippets_destroy(i.snippets)
			json_diagnostics_destroy(i.diagnostics)
			json_providers_destroy(i.providers)
			free(i, heap())
		},
	})
	// Needs the text files of the window. Editors that are restored after the start ask for the documents.
	wb.register_feature({
		id = "settings.documents", phase = .Ready,
		create = proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
			store := new(base.Disposable_Store, heap())
			store.items.allocator = heap()
			register_default_documents(w, store)
			return store
		},
		destroy = proc(instance: rawptr) {
			base.store_destroy((^base.Disposable_Store)(instance))
			free(instance, heap())
		},
	})
	register_settings_commands()
	register_keybinding_commands()
	register_snippet_commands()
	register_other_commands()
}

@(private = "file")
command :: proc(id, title: string, run: Run, keys := platform.Keybindings{}, key_when: ^platform.Context_Key_Expression = nil, precondition: ^platform.Context_Key_Expression = nil, menus: []platform.Action2_Menu = nil, mnemonic := "", icon := base.Theme_Icon{}) {
	rules := [?]platform.Keybinding_Rule{{keys = keys, when_ = key_when}}
	wb.register_command({
		id = id, title = title, mnemonic_title = mnemonic, category = "Preferences", icon = icon, precondition = precondition, palette = true, menus = menus,
		keybindings = rules[:] if keys.primary != 0 else nil, run = run,
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings

// The argument: a text to search for, or {query, openToSide...} as VS Code has it.
@(private = "file")
query_of :: proc(args: []any) -> (query: string, ok: bool) {
	if len(args) == 0 do return
	if text := wb.sh_arg_string(args, 0); text != "" do return text, true
	if v, is_value := args[0].(base.Js_Value); is_value do if o, is_object := v.(^base.Js_Object); is_object {
		text := wb.sh_text(base.js_object_get(o, "query"))
		return text, text != ""
	}
	return
}

@(private = "file")
open_scope :: proc(w: ^wb.Workbench, args: []any, scope: Maybe(Scope_Kind), force := false) {
	query, has_query := query_of(args)
	kind, has_scope := scope.?
	settings_open(w, {scope = kind, has_scope = has_scope, query = query, has_query = has_query}, force)
}

// {revealSetting: {key}} moves to that setting.
@(private = "file")
open_json :: proc(w: ^wb.Workbench, args: []any, scope: Setting_Scope) {
	if len(args) > 0 do if v, is_value := args[0].(base.Js_Value); is_value do if o, is_object := v.(^base.Js_Object); is_object {
		if reveal, ok := base.js_object_get(o, "revealSetting").(^base.Js_Object); ok {
			if key := wb.sh_text(base.js_object_get(reveal, "key")); key != "" {
				reveal_setting_in_file(w, scope, key, "")
				return
			}
		}
	}
	open_settings_file(w, scope)
}

@(private = "file")
register_settings_commands :: proc() {
	has_workspace := platform.context_key_expr_not_equals("workbenchState", "empty")
	is_workspace := platform.context_key_expr_equals("workbenchState", "workspace")
	in_settings_file := platform.context_key_expr_equals("resourceFilename", "settings.json")
	menus := [?]platform.Action2_Menu{{id = platform.MENU_MENUBAR_PREFERENCES_MENU, group = "2_configuration", order = 1}, {id = platform.MENU_GLOBAL_ACTIVITY, group = "2_configuration", order = 1}}
	command("workbench.action.openSettings", "Settings", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		open_scope(w, args, nil)
		return nil
	}, {primary = wb.sh_key(.Comma, CMD)}, menus = menus[:], mnemonic = "&&Settings")
	title := [?]platform.Action2_Menu{{id = platform.MENU_EDITOR_TITLE, group = "navigation", order = 1, when_ = in_settings_file}}
	command("workbench.action.openSettings2", "Open Settings (UI)", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		open_scope(w, args, nil, true)
		return nil
	}, menus = title[:], icon = base.CODICON_GO_TO_FILE)
	command("workbench.action.openGlobalSettings", "Open User Settings", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		open_scope(w, args, Scope_Kind.User)
		return nil
	})
	command("workbench.action.openSettingsJson", "Open User Settings (JSON)", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		open_json(w, args, {kind = .User})
		return nil
	})
	command("workbench.action.openWorkspaceSettings", "Open Workspace Settings", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		open_scope(w, args, Scope_Kind.Workspace)
		return nil
	}, precondition = has_workspace)
	command("workbench.action.openWorkspaceSettingsFile", "Open Workspace Settings (JSON)", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		open_json(w, args, {kind = .Workspace})
		return nil
	}, precondition = has_workspace)
	command("workbench.action.openFolderSettings", "Open Folder Settings", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		ask_for_folder(w, nil, proc(_: rawptr, w: ^wb.Workbench, folder: base.Uri) {settings_open(w, {scope = .Folder, folder = folder, has_scope = true})})
		return nil
	}, precondition = is_workspace)
	command("workbench.action.openFolderSettingsFile", "Open Folder Settings (JSON)", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		ask_for_folder(w, nil, proc(_: rawptr, w: ^wb.Workbench, folder: base.Uri) {open_settings_file(w, {.Folder, folder})})
		return nil
	}, precondition = is_workspace)
	command("workbench.action.openRawDefaultSettings", "Open Default Settings (JSON)", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		open_default_settings(w)
		return nil
	})
	command("workbench.action.compareDefaultSettings", "Open Default and User Settings Side by Side (JSON)", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		open_default_settings(w, true)
		return nil
	})
	command("workbench.action.configureLanguageBasedSettings", "Configure Language Specific Settings...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		languages := sorted_languages(w)
		choices := make([]Choice, len(languages), context.temp_allocator)
		ids := make([]string, len(languages), context.temp_allocator)
		for l, i in languages {
			choices[i] = {label = l.language_name, description = joined("(", l.language_id, ")")}
			ids[i] = l.language_id
		}
		kept := new_clone(clone_strings(ids), heap())
		choose_from(w, choices, {placeholder = "Select Language"}, kept, proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool) {
			ids := (^[]string)(data)
			if ok && len(chosen) > 0 do settings_open(w, {scope = .User, has_scope = true, query = joined("@lang:", ids[chosen[0]], " "), has_query = true}, true)
			free_strings(ids^)
			free(ids, heap())
		})
		return nil
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Keyboard shortcuts

@(private = "file")
register_keybinding_commands :: proc() {
	in_keybindings_file := platform.context_key_expr_equals("resourceFilename", "keybindings.json")
	menus := [?]platform.Action2_Menu{
		{id = platform.MENU_MENUBAR_PREFERENCES_MENU, group = "2_configuration", order = 3}, {id = platform.MENU_GLOBAL_ACTIVITY, group = "2_configuration", order = 3},
		{id = platform.MENU_EDITOR_TITLE, group = "navigation", order = 1, when_ = in_keybindings_file},
	}
	command("workbench.action.openGlobalKeybindings", "Keyboard Shortcuts", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		query, ok := query_of(args)
		if ok do keybindings_open(w, query)
		else do keybindings_open(w)
		return nil
	}, {primary = base.key_chord(wb.sh_key(.Key_K, CMD), wb.sh_key(.Key_S, CMD))}, menus = menus[:], mnemonic = "Keyboard Shortcuts", icon = base.CODICON_GO_TO_FILE)
	command("workbench.action.openGlobalKeybindingsFile", "Open Keyboard Shortcuts (JSON)", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		open_keybindings_file(w)
		return nil
	})
	command("workbench.action.openDefaultKeybindingsFile", "Open Default Keyboard Shortcuts (JSON)", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		open_resource(w, default_document(DEFAULT_KEYBINDINGS_PATH), label = "Default Keybindings")
		return nil
	})
	in_file := platform.context_key_expr_and(in_keybindings_file, platform.context_key_expr_has("editorTextFocus"), platform.context_key_expr_not("editorReadonly"))
	command("editor.action.defineKeybinding", "Define Keybinding", define_in_file, {primary = base.key_chord(wb.sh_key(.Key_K, CMD), wb.sh_key(.Key_K, CMD))}, key_when = in_file, precondition = in_keybindings_file)
}

// Records keys and puts a new entry into keybindings.json, where the cursor is.
@(private = "file")
define_in_file :: proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
	editor := eb.get_focused_or_active_code_editor(w.services)
	if editor == nil || !eb.code_editor_has_model(editor) || eb.code_editor_get_options(editor).read_only do return nil
	if json_kind_of(w, eb.code_editor_get_model(editor).uri) != .Keybindings do return nil
	define_keybinding(w, eb.code_editor_get_container_dom_node(editor), "", rawptr(uintptr(editor.id)), proc(data: rawptr, w: ^wb.Workbench, keys: string, ok: bool) {
		if !ok do return
		target := eb.get_focused_or_active_code_editor(w.services)
		if target == nil || target.id != int(uintptr(data)) || !eb.code_editor_has_model(target) do return
		controller := contrib.snippet_controller2_get(target)
		if controller == nil do return
		model := eb.code_editor_get_model(target)
		position := eb.code_editor_get_position(target).? or_else ec.Position{1, 1}
		offset, before, after := place_for_item(ec.text_model_get_value(model, allocator = context.temp_allocator), ec.text_model_get_offset_at(model, position))
		at := ec.text_model_get_position_at(model, offset)
		eb.code_editor_set_selection(target, ec.Range{at.line_number, at.column, at.line_number, at.column})
		key := snippet_escape(base.js_value_stringify(keys, allocator = context.temp_allocator))
		text := joined(before, "{\n\t\"key\": ", key, ",\n\t\"command\": \"${1:commandId}\",\n\t\"when\": \"${2:editorTextFocus}\"\n}$0", after)
		contrib.snippet_controller2_insert(controller, to16(text))
		eb.code_editor_focus(target)
	})
	return nil
}

// Where an entry can go near `offset`, with the brackets and commas that are missing.
@(private = "file")
place_for_item :: proc(text: string16, offset: int) -> (at: int, before, after: string) {
	tree: base.Json_Tree
	base.json_parse_tree(&tree, text, nil, {allow_trailing_comma = true, allow_empty_content = true})
	defer base.json_tree_destroy(&tree)
	root := tree.root
	if root == nil || root.type != .Array do return len(text), "[" if root == nil else "", "]" if root == nil else ""
	first := root.offset + 1
	last := root.offset + root.length
	if last > first && text[last - 1] == ']' do last -= 1
	at = clamp(offset, first, max(first, last))
	previous := -1 // where the item in front ends
	has_next := false
	for child in root.children {
		start, end := child.offset, child.offset + child.length
		if at > start && at < end do at = end // not inside of another entry
		if end <= at do previous = end
		else if start >= at do has_next = true
	}
	// Commas that are there already, but not those in comments
	comma_before, comma_after := false, false
	scanner := base.json_scanner_create(text, true, context.temp_allocator)
	for {
		kind := base.json_scanner_scan(&scanner)
		if kind == .EOF do break
		if kind != .Comma_Token || scanner.token_offset < max(previous, first) do continue
		if scanner.token_offset < at do comma_before = true
		else {
			next_start := max(int)
			for child in root.children do if child.offset >= at do next_start = min(next_start, child.offset)
			if scanner.token_offset < next_start && scanner.token_offset < last do comma_after = true
		}
		if scanner.token_offset >= at do break
	}
	if previous >= 0 && !comma_before {
		before = ","
		if comma_after do return // ", {new} ,": the old comma now stands behind the new entry
	}
	if has_next do after = ","
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Import, themes, fonts

@(private = "file")
register_other_commands :: proc() {
	menus := [?]platform.Action2_Menu{{id = platform.MENU_MENUBAR_PREFERENCES_MENU, group = "3_import", order = 1}, {id = platform.MENU_GLOBAL_ACTIVITY, group = "3_import", order = 1}}
	command("hypercode.action.importSettings", "Import from VS Code or Cursor...", import_command, menus = menus[:])
	themes := [?]platform.Action2_Menu{{id = platform.MENU_MENUBAR_PREFERENCES_MENU, group = "7_themes", order = 5}}
	command("hypercode.action.installTheme", "Install Theme from File (VSIX or JSON)...", install_theme_command, menus = themes[:])
	command("hypercode.action.selectEditorFont", "Select Editor Font...", select_font, menus = nil)
}

@(private = "file")
select_font :: proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
	families := font_families()
	current := wb.sh_string(w, "editor.fontFamily")
	choices := make([dynamic]Choice, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	append(&choices, Choice{label = "Default", description = "the font that Hypercode comes with"})
	append(&names, "")
	for family in families {
		if strings.has_prefix(family, ".") do continue // for the system only
		append(&choices, Choice{label = family, description = "current" if first_family(current) == family else ""})
		append(&names, family)
	}
	kept := new_clone(clone_strings(names[:]), heap())
	choose_from(w, choices[:], {placeholder = "Select the font of the editor"}, kept, proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool) {
		names := (^[]string)(data)
		if ok && len(chosen) > 0 {
			name := names[chosen[0]]
			if name == "" do wb.setting_update(w, "editor.fontFamily", nil)
			else {
				quoted, _ := strings.replace_all(name, "'", "\\'", context.temp_allocator)
				wb.setting_update(w, "editor.fontFamily", joined("'", quoted, "', monospace"))
			}
		}
		free_strings(names^)
		free(names, heap())
	})
	return nil
}

@(private = "file")
first_family :: proc(list: string) -> string {
	end := strings.index_byte(list, ',')
	return strings.trim(strings.trim_space(list if end < 0 else list[:end]), "'\"")
}
