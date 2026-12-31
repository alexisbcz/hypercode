// Commands for snippets. Behaviour follows vscode/src/vs/workbench/contrib/snippets/browser/commands/*.ts (MIT).
package wb_settings

import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private = "file")
Pick :: struct {
	editor:    int,
	set:       ^Snippet_Set, // keeps the snippets
	rows:      []^Snippet, // nil for the titles of groups
	languages: []string, // for whole files; borrowed from the snippets
}

@(private = "file")
pick_free :: proc(p: ^Pick) {
	snippet_set_release(p.set)
	delete(p.rows, heap())
	delete(p.languages, heap())
	free(p, heap())
}

@(private = "file")
editor_of :: proc(w: ^wb.Workbench, id: int) -> ^eb.Code_Editor {
	editor := eb.get_focused_or_active_code_editor(w.services)
	return editor if editor != nil && editor.id == id && eb.code_editor_has_model(editor) else nil
}

@(private = "file")
pick_and_insert :: proc(w: ^wb.Workbench, s: ^Snippets, editor: ^eb.Code_Editor, list: []^Snippet) {
	if s == nil || len(list) == 0 {
		platform.notification_service_info(w.services.notification, "No snippet available. \"Snippets: Configure Snippets\" creates some.")
		return
	}
	slice.stable_sort_by(list, proc(a, b: ^Snippet) -> bool {return a.source < b.source})
	choices := make([dynamic]Choice, context.temp_allocator)
	rows := make([dynamic]^Snippet, heap())
	for x, i in list {
		if i == 0 || list[i - 1].source != x.source {
			append(&choices, Choice{label = "User Snippets" if x.source == .User else "Workspace Snippets" if x.source == .Workspace else "Extension Snippets", is_group = true})
			append(&rows, nil)
		}
		append(&choices, Choice{label = to8(x.prefix) if len(x.prefix) > 0 else x.name, description = x.name if len(x.prefix) > 0 else "", detail = x.description if x.description != "" else to8(x.body)})
		append(&rows, x)
	}
	choose_from(w, choices[:], {placeholder = "Select a snippet"}, new_clone(Pick{editor = editor.id, set = snippet_set_retain(s.set), rows = rows[:]}, heap()), proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool) {
		p := (^Pick)(data)
		defer pick_free(p)
		if !ok || len(chosen) == 0 do return
		x := p.rows[chosen[0]]
		target := editor_of(w, p.editor)
		if target == nil || x == nil do return
		eb.code_editor_focus(target)
		snippet_insert(target, x)
	})
}

// The arguments: {snippet: text} inserts that, {name} one of the snippets, {langId} offers those of a language.
@(private = "file")
insert_snippet :: proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
	editor := eb.get_focused_or_active_code_editor(w.services)
	if editor == nil || !eb.code_editor_has_model(editor) do return nil
	o: ^base.Js_Object
	if len(args) > 0 do if v, ok := args[0].(base.Js_Value); ok do o, _ = v.(^base.Js_Object)
	text, name, language: string
	if o != nil do text, name, language = wb.sh_text(base.js_object_get(o, "snippet")), wb.sh_text(base.js_object_get(o, "name")), wb.sh_text(base.js_object_get(o, "langId"))
	if text != "" {
		options := contrib.SNIPPET_INSERT_DEFAULT_OPTIONS
		template := to16(text)
		if contrib.snippet_parser_guess_needs_clipboard(template) do options.clipboard_text = platform.clipboard_service_read_text(w.services.clipboard, allocator = context.temp_allocator)
		eb.code_editor_focus(editor)
		if c := contrib.snippet_controller2_get(editor); c != nil do contrib.snippet_controller2_insert(c, template, options)
		return nil
	}
	s := snippets_of(w.id)
	model := eb.code_editor_get_model(editor)
	if language == "" do language = snippet_language_at(w, model, eb.code_editor_get_position(editor).? or_else ec.Position{1, 1})
	else if !ec.language_service_is_registered_language_id(w.editor_services.languages, language) do return nil
	if name != "" {
		for x in snippets_find(s, language, {with_no_prefix = true}) do if x.name == name {
			eb.code_editor_focus(editor)
			snippet_insert(editor, x)
			break
		}
		return nil
	}
	pick_and_insert(w, s, editor, snippets_find(s, language, {resource = model.uri, with_no_prefix = true}))
	return nil
}

@(private = "file")
surround :: proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
	editor := eb.get_focused_or_active_code_editor(w.services)
	if editor == nil || !eb.code_editor_has_model(editor) do return nil
	s := snippets_of(w.id)
	pick_and_insert(w, s, editor, snippets_around(s, w, eb.code_editor_get_model(editor), eb.code_editor_get_position(editor).? or_else ec.Position{1, 1}))
	return nil
}

@(private = "file")
fill_file :: proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
	editor := eb.get_focused_or_active_code_editor(w.services)
	if editor == nil || !eb.code_editor_has_model(editor) do return nil
	s := snippets_of(w.id)
	found := snippets_find(s, "", {resource = eb.code_editor_get_model(editor).uri, with_no_prefix = true, templates = true, not_by_use = true})
	if len(found) == 0 {
		platform.notification_service_info(w.services.notification, "No snippet is made for whole files. Such snippets have \"isFileTemplate\": true.")
		return nil
	}
	Entry :: struct {
		language: string,
		snippet:  ^Snippet,
	}
	all := make([dynamic]Entry, context.temp_allocator)
	for x in found {
		if len(x.scopes) == 0 do append(&all, Entry{"", x})
		for language in x.scopes do append(&all, Entry{language, x})
	}
	slice.stable_sort_by(all[:], proc(a, b: Entry) -> bool {return a.language < b.language})
	choices := make([dynamic]Choice, context.temp_allocator)
	rows, languages := make([dynamic]^Snippet, heap()), make([dynamic]string, heap())
	for e, i in all {
		if i == 0 || all[i - 1].language != e.language {
			title := ec.language_service_get_language_name(w.editor_services.languages, e.language)
			append(&choices, Choice{label = title if title != "" else e.language if e.language != "" else "All Languages", is_group = true})
			append(&rows, nil)
			append(&languages, "")
		}
		append(&choices, Choice{label = to8(e.snippet.prefix) if len(e.snippet.prefix) > 0 else e.snippet.name, detail = e.snippet.description})
		append(&rows, e.snippet)
		append(&languages, e.language)
	}
	choose_from(w, choices[:], {placeholder = "Select a snippet"}, new_clone(Pick{editor.id, snippet_set_retain(s.set), rows[:], languages[:]}, heap()), proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool) {
		p := (^Pick)(data)
		defer pick_free(p)
		if !ok || len(chosen) == 0 do return
		x := p.rows[chosen[0]]
		target := editor_of(w, p.editor)
		if target == nil || x == nil do return
		model := eb.code_editor_get_model(target)
		// The language first: variables for comments depend on it
		if language := p.languages[chosen[0]]; language != "" do ec.text_model_set_language(model, language, "workbench.action.populateFileFromSnippet")
		snippet_look_into(x)
		if c := contrib.snippet_controller2_get(target); c != nil do contrib.snippet_controller2_apply(c, {{range = ec.text_model_get_full_model_range(model), template = x.code}})
		eb.code_editor_focus(target)
	})
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Configure Snippets

@(private = "file")
Target_Kind :: enum u8 {
	None, // a title
	Open,
	New_Language,
	New_Global,
	New_Workspace,
}

@(private = "file")
Target :: struct {
	kind: Target_Kind,
	path: string, // of the file, or of the folder for a new file with several languages
	name: string, // of the language or folder
}

@(private = "file")
targets_free :: proc(list: []Target) {
	for t in list {
		delete(t.path, heap())
		delete(t.name, heap())
	}
	delete(list, heap())
}

@(private = "file")
configure :: proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
	choices := make([dynamic]Choice, context.temp_allocator)
	targets := make([dynamic]Target, heap())
	add :: proc(choices: ^[dynamic]Choice, targets: ^[dynamic]Target, choice: Choice, kind: Target_Kind, path := "", name := "") {
		append(choices, choice)
		append(targets, Target{kind, strings.clone(path, heap()), strings.clone(name, heap())})
	}
	languages := w.editor_services.languages
	active := ""
	if editor := eb.get_focused_or_active_code_editor(w.services); editor != nil && eb.code_editor_has_model(editor) do active = ec.text_model_get_language_id(eb.code_editor_get_model(editor))

	seen := make(map[string]bool, context.temp_allocator)
	files := make([dynamic]^Snippet_File, context.temp_allocator)
	if s := snippets_of(w.id); s != nil && s.set != nil do for &f in s.set.files do if f.source != .Extension do append(&files, &f)
	Order :: struct {
		active: string,
	}
	context.user_ptr = &Order{active}
	slice.stable_sort_by(files[:], proc(a, b: ^Snippet_File) -> bool {
		first := (^Order)(context.user_ptr).active
		if (a.language == first && first != "") != (b.language == first && first != "") do return a.language == first
		if a.is_global != b.is_global do return a.is_global
		return a.path < b.path
	})
	if len(files) > 0 do add(&choices, &targets, {label = "Existing Snippets", is_group = true}, .None)
	for f in files {
		name := f.path[strings.last_index_byte(f.path, '/') + 1:]
		description := ""
		if f.is_global {
			names := make([dynamic]string, context.temp_allocator)
			scopes: for x in f.snippets do for scope in x.scopes {
				label := ec.language_service_get_language_name(languages, scope)
				if label == "" || slice.contains(names[:], label) do continue
				if len(names) >= 4 {
					append(&names, joined(label, "..."))
					break scopes
				}
				append(&names, label)
			}
			description = "(global)" if len(names) == 0 else joined("(", strings.join(names[:], ", ", context.temp_allocator), ")")
		} else {
			seen[f.language] = true
			label := ec.language_service_get_language_name(languages, f.language)
			description = joined("(", label if label != "" else f.language, ")", " - language of the current file" if f.language == active else "")
		}
		add(&choices, &targets, {label = name, description = description, detail = f.path if f.source == .Workspace else ""}, .Open, f.path)
	}
	add(&choices, &targets, {label = "New Snippets", is_group = true}, .None)
	add(&choices, &targets, {label = "New Global Snippets file..."}, .New_Global, user_snippets_folder(), "global")
	for f in w.workspace.folders do if f.uri.scheme == base.SCHEMAS_FILE {
		add(&choices, &targets, {label = joined("New Snippets file for '", f.name, "'...")}, .New_Workspace, joined(base.uri_fs_path(f.uri, context.temp_allocator), "/.vscode"), joined(f.name, " workspace"))
	}
	for pass in 0 ..< 2 do for l in sorted_languages(w) {
		if l.language_id in seen || (l.language_id == active) != (pass == 0) do continue
		add(&choices, &targets, {label = l.language_name, description = joined("(", l.language_id, ")", " - language of the current file" if pass == 0 else "")}, .New_Language, joined(user_snippets_folder(), "/", l.language_id, ".json"), l.language_name)
	}
	kept := new_clone(targets[:], heap())
	choose_from(w, choices[:], {placeholder = "Select Snippets File or Create Snippets"}, kept, proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool) {
		list := (^[]Target)(data)
		defer {
			targets_free(list^)
			free(list, heap())
		}
		if !ok || len(chosen) == 0 do return
		t := list[chosen[0]]
		switch t.kind {
		case .None:
		case .Open: open_resource(w, base.uri_file(t.path, context.temp_allocator))
		case .New_Language: open_or_create(w, base.uri_file(t.path, context.temp_allocator), language_template(t.name))
		case .New_Global, .New_Workspace: ask_for_name(w, t)
		}
	})
	return nil
}

@(private = "file")
name_problem :: proc(folder, name: string) -> string {
	if name == "" do return "Invalid file name"
	if strings.contains_any(name, "/\\:\x00") || name == "." || name == ".." || strings.trim_space(name) != name do return joined("'", name, "' is not a valid file name")
	if os.exists(file_for(folder, name)) do return joined("'", name, "' already exists")
	return ""
}

@(private = "file")
file_for :: proc(folder, name: string) -> string {
	return joined(folder, "/", name, "" if strings.has_suffix(name, SNIPPETS_EXTENSION) else SNIPPETS_EXTENSION)
}

@(private = "file")
ask_for_name :: proc(w: ^wb.Workbench, target: Target) {
	Question :: struct {
		window:       int,
		folder, name: string,
	}
	q := new_clone(Question{w.id, strings.clone(target.path, heap()), strings.clone(target.name, heap())}, heap())
	p := platform_ui.quick_input_service_input(w.ui.quick_input, {placeholder = "Type snippet file name", data = q, validate = proc(data: rawptr, value: string) -> ^base.Promise(platform_ui.Quick_Input_Validation) {
		q := (^Question)(data)
		return base.promise_resolved(platform_ui.Quick_Input_Validation{content = name_problem(q.folder, value), severity = .Error})
	}})
	defer base.promise_release(p)
	_ = wb.sh_then(p, q, proc(data: rawptr, value: Maybe(string), err: base.Error) {
		q := (^Question)(data)
		w := wb.application_get_window(q.window)
		name, ok := value.?
		if w == nil || err != nil || !ok || name_problem(q.folder, name) != "" do return
		open_or_create(w, base.uri_file(file_for(q.folder, name), context.temp_allocator), global_template(q.name))
	}, proc(data: rawptr) {
		q := (^Question)(data)
		delete(q.folder, heap())
		delete(q.name, heap())
		free(q, heap())
	})
}

@(private = "file")
global_template :: proc(scope: string) -> string {
	return joined("{\n\t// Place your ", scope, ` snippets here. Each snippet is defined under a snippet name and has a scope, prefix, body and
	// description. Add comma separated ids of the languages where the snippet is applicable in the scope field. If scope
	// is left empty or omitted, the snippet gets applied to all languages. The prefix is what is
	// used to trigger the snippet and the body will be expanded and inserted. Possible variables are:
	// $1, $2 for tab stops, $0 for the final cursor position, and ${1:label}, ${2:another} for placeholders.
	// Placeholders with the same ids are connected.
	// Example:
	// "Print to console": {
	// 	"scope": "javascript,typescript",
	// 	"prefix": "log",
	// 	"body": [
	// 		"console.log('$1');",
	// 		"$2"
	// 	],
	// 	"description": "Log output to console"
	// }
	//
	// You can also restrict snippets to specific files using include/exclude patterns:
	// "Test snippet": {
	// 	"scope": "javascript,typescript",
	// 	"prefix": "test",
	// 	"body": "test('$1', () => {\n\t$0\n});",
	// 	"include": ["**/*.test.ts", "*.spec.ts"],
	// 	"exclude": ["**/temp/*.ts"],
	// 	"description": "Insert test block"
	// }
}
`)
}

@(private = "file")
language_template :: proc(language: string) -> string {
	return joined("{\n\t// Place your snippets for ", language, ` here. Each snippet is defined under a snippet name and has a prefix, body and
	// description. The prefix is what is used to trigger the snippet and the body will be expanded and inserted. Possible variables are:
	// $1, $2 for tab stops, $0 for the final cursor position, and ${1:label}, ${2:another} for placeholders. Placeholders with the
	// same ids are connected.
	// Example:
	// "Print to console": {
	// 	"prefix": "log",
	// 	"body": [
	// 		"console.log('$1');",
	// 		"$2"
	// 	],
	// 	"description": "Log output to console"
	// }
	//
	// You can also restrict snippets to specific files using include/exclude patterns:
	// "Test snippet": {
	// 	"prefix": "test",
	// 	"body": "test('$1', () => {\n\t$0\n});",
	// 	"include": ["**/*.test.ts", "*.spec.ts"],
	// 	"exclude": ["**/temp/*.ts"],
	// 	"description": "Insert test block"
	// }
}
`)
}

@(private)
register_snippet_commands :: proc() {
	register_tab_completion()
	writable := platform.context_key_expr_not("editorReadonly")
	wb.register_command({id = MARK_USED_COMMAND, title = "Mark Snippet as Used", run = proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		snippet_mark_used(w, wb.sh_arg_string(args, 0))
		return nil
	}})
	wb.register_command({id = "editor.action.insertSnippet", title = "Insert Snippet", category = "Snippets", palette = true, precondition = writable, run = insert_snippet})
	wb.register_command({id = "editor.action.surroundWithSnippet", title = "Surround with Snippet...", category = "Snippets", palette = true, precondition = platform.context_key_expr_and(writable, platform.context_key_expr_has("editorHasSelection")), run = surround})
	wb.register_command({id = "workbench.action.populateFileFromSnippet", title = "Fill File with Snippet", category = "Snippets", palette = true, run = fill_file})
	menus := [?]platform.Action2_Menu{{id = platform.MENU_MENUBAR_PREFERENCES_MENU, group = "2_configuration", order = 5}, {id = platform.MENU_GLOBAL_ACTIVITY, group = "2_configuration", order = 5}}
	wb.register_command({id = "workbench.action.openSnippets", title = "Configure Snippets", mnemonic_title = "Configure &&Snippets", category = "Snippets", palette = true, menus = menus[:], run = configure})
}
