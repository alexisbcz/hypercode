// The snippets of a window: loading, suggestions, completion with Tab, code actions. Behaviour follows
// vscode/src/vs/workbench/contrib/snippets/browser/{snippetsService,snippetCompletionProvider,tabCompletion,snippetCodeActionProvider}.ts (MIT).
package wb_settings

import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
USED_KEY :: "snippets.usageTimestamps"
@(private = "file")
MAX_USED :: 100
@(private)
SNIPPET_ACTIONS_SETTING :: "editor.snippets.codeActions.enabled"
@(private)
MARK_USED_COMMAND :: "_snippet.markAsUsed"
@(private)
TAB_COMPLETION_ID :: "editor.tabCompletionController"

@(private)
Snippets :: struct {
	window:     int,
	set:        ^Snippet_Set, // nil until the first load is done
	generation: int,
	timer:      base.Timer,
	is_watching: bool,
	actions:    ec.Code_Action_Provider,
	has_actions: bool,
	registered: base.Disposable,
	store:      base.Disposable_Store,
	on_did_change: base.Emitter(struct{}),
}

@(private = "file")
services: [dynamic]^Snippets
@(private = "file")
suggest_provider: ec.Completion_Item_Provider

@(private)
snippets_of :: proc(window: int) -> ^Snippets {
	for s in services do if s.window == window do return s
	return nil
}

@(private)
snippets_create :: proc(w: ^wb.Workbench) -> ^Snippets {
	s := new(Snippets, heap())
	s.window = w.id
	s.store.items.allocator = heap()
	if services == nil {
		services = make([dynamic]^Snippets, heap())
		// The suggest widget has one provider for snippets, for all windows
		suggest_provider = {debug_display_name = "snippetCompletions", provide_completion_items = provide_snippets}
		contrib.set_snippet_suggest_support(&suggest_provider)
	}
	append(&services, s)
	base.store_add(&s.store, base.subscribe(&w.workspace_info.service.on_did_change_workspace_folders, s, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {reload_soon((^Snippets)(data))}))
	base.store_add(&s.store, base.subscribe(&w.services.files.on_did_files_change, s, proc(data: rawptr, e: ^platform.File_Changes_Event) {
		s := (^Snippets)(data)
		w := wb.application_get_window(s.window)
		if w == nil do return
		for folder in snippet_folders(w) do if platform.file_changes_event_affects(e, base.uri_file(folder.path, context.temp_allocator)) {
			reload_soon(s)
			return
		}
	}))
	base.store_add(&s.store, base.subscribe(&w.services.configuration.on_did_change_configuration, s, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, SNIPPET_ACTIONS_SETTING) do update_actions((^Snippets)(data))
	}))
	base.store_add(&s.store, base.subscribe(&wb.application_on_did_change_extension_contributions, s, proc(data: rawptr, _: struct{}) {reload_soon((^Snippets)(data))}))
	s.actions = {data = s, display_name = "Snippets", provide_code_actions = provide_snippet_actions}
	update_actions(s)
	load(s)
	return s
}

@(private)
snippets_destroy :: proc(s: ^Snippets) {
	for other, i in services do if other == s {
		ordered_remove(&services, i)
		break
	}
	if len(services) == 0 {
		contrib.set_snippet_suggest_support(nil)
		delete(services)
		services = nil
	}
	wb.sh_clear_timer(&s.timer)
	base.dispose(&s.registered)
	base.store_destroy(&s.store)
	base.emitter_destroy(&s.on_did_change)
	snippet_set_release(s.set)
	free(s, heap())
}

@(private = "file")
snippet_folders :: proc(w: ^wb.Workbench) -> []Snippet_Folder {
	out := make([dynamic]Snippet_Folder, context.temp_allocator)
	append(&out, Snippet_Folder{user_snippets_folder(), .User})
	for f in w.workspace.folders do if f.uri.scheme == base.SCHEMAS_FILE do append(&out, Snippet_Folder{joined(base.uri_fs_path(f.uri, context.temp_allocator), "/.vscode"), .Workspace})
	return out[:]
}

@(private = "file")
reload_soon :: proc(s: ^Snippets) {
	wb.sh_clear_timer(&s.timer)
	s.timer = base.set_timeout(200, s, proc(data: rawptr) {
		s := (^Snippets)(data)
		s.timer = 0
		load(s)
	})
}

@(private = "file")
load :: proc(s: ^Snippets) {
	w := wb.application_get_window(s.window)
	if w == nil do return
	s.generation += 1
	Load :: struct {
		window, generation: int,
	}
	list := snippet_folders(w)
	Places :: struct {
		folders:    []Snippet_Folder,
		extensions: []wb.Extension_Snippets,
	}
	places := new(Places, heap())
	places.folders = make([]Snippet_Folder, len(list), heap())
	for f, i in list do places.folders[i] = {strings.clone(f.path, heap()), f.source}
	places.extensions = wb.application_extension_contributions().snippets
	p := base.promise_from_job(places, proc(data: rawptr, _: ^base.Job) -> (^Raw_Snippets, base.Error) {
		places := (^Places)(data)
		_ = os.make_directory(places.folders[0].path) // only the folder of the user, so that it can be watched
		return raw_snippets_read(places.folders, places.extensions), nil
	}, proc(data: rawptr) {
		places := (^Places)(data)
		for f in places.folders do delete(f.path, heap())
		delete(places.folders, heap())
		free(places, heap())
	})
	defer base.promise_release(p)
	_ = base.promise_then(p, new_clone(Load{s.window, s.generation}, heap()), proc(data: rawptr, raw: ^Raw_Snippets, _: base.Error) {
		l := (^Load)(data)
		defer free(l, heap())
		if raw == nil do return
		s := snippets_of(l.window)
		if s == nil || s.generation != l.generation {
			raw_snippets_destroy(raw)
			return
		}
		old := s.set
		s.set = snippet_set_create(raw)
		snippet_set_release(old)
		window := wb.application_get_window(l.window)
		if window != nil && !s.is_watching {
			s.is_watching = true
			base.store_add(&s.store, platform.file_service_watch(window.services.files, base.uri_file(user_snippets_folder(), context.temp_allocator)))
		}
		base.fire(&s.on_did_change, struct{}{})
	}, proc(data: rawptr) {free(data, heap())})
}

// ---------------------------------------------------------------------------------------------------------------------
// Queries

@(private)
Snippet_Query :: struct {
	resource:       Maybe(base.Uri), // checks include and exclude
	with_no_prefix: bool,
	templates:      Maybe(bool), // only snippets for whole files, or none of them
	not_by_use:     bool, // sort by name, not by the time of the last use
}

// "" = all languages. Temporary list; the snippets live as long as the set.
@(private)
snippets_find :: proc(s: ^Snippets, language: string, query := Snippet_Query{}) -> []^Snippet {
	out := make([dynamic]^Snippet, context.temp_allocator)
	if s == nil || s.set == nil do return nil
	fits :: proc(scopes: []string, language: string) -> bool {
		if len(scopes) == 0 || language == "" do return true
		// "a.b" also takes the snippets of "a"
		for l := language; true; {
			if slice.contains(scopes, l) do return true
			dot := strings.last_index_byte(l, '.')
			if dot < 0 do return false
			l = l[:dot]
		}
		return false
	}
	for &file in s.set.files do for &x in file.snippets {
		if !(fits(x.scopes, language) if file.is_global else language == "" || file.language == language) do continue
		if len(x.prefix) == 0 && !query.with_no_prefix do continue
		if templates, ok := query.templates.?; ok && templates != x.is_file_template do continue
		if resource, ok := query.resource.?; ok && !snippet_is_for_file(&x, resource) do continue
		append(&out, &x)
	}
	used: map[string]f64
	used.allocator = context.temp_allocator
	if w := wb.application_get_window(s.window); w != nil && !query.not_by_use {
		if o, ok := platform.storage_service_get_object(w.services.storage, USED_KEY, .Profile, context.temp_allocator).(^base.Js_Object); ok {
			cursor: base.Js_Map_Cursor
			for id, time in base.js_map_next(&o.props, &cursor) do used[id] = time.(f64) or_else 0
		}
	}
	Sorted :: struct {
		snippet: ^Snippet,
		used:    f64,
	}
	list := make([]Sorted, len(out), context.temp_allocator)
	for x, i in out do list[i] = {x, used[x.id] or_else -1}
	slice.stable_sort_by(list, proc(a, b: Sorted) -> bool {
		if a.used != b.used do return a.used > b.used
		if a.snippet.source != b.snippet.source do return a.snippet.source < b.snippet.source
		if a.snippet.source_name != b.snippet.source_name do return a.snippet.source_name < b.snippet.source_name
		return a.snippet.name < b.snippet.name
	})
	for x, i in list do out[i] = x.snippet
	return out[:]
}

@(private)
snippet_mark_used :: proc(w: ^wb.Workbench, id: string) {
	if id == "" do return
	o, ok := platform.storage_service_get_object(w.services.storage, USED_KEY, .Profile, context.temp_allocator).(^base.Js_Object)
	if !ok do o = base.js_object_create(context.temp_allocator)
	base.js_object_set(o, id, f64(time.to_unix_nanoseconds(time.now()) / 1e6))
	for base.js_map_len(&o.props) > MAX_USED {
		oldest, time := "", max(f64)
		cursor: base.Js_Map_Cursor
		for key, value in base.js_map_next(&o.props, &cursor) do if t := value.(f64) or_else 0; t < time do oldest, time = key, t
		if oldest == "" do break
		base.js_object_delete(o, oldest)
	}
	platform.storage_service_store(w.services.storage, USED_KEY, o, .Profile, .User)
}

// A language with a name, else that of the document: snippets belong to languages that the user knows.
@(private)
snippet_language_at :: proc(w: ^wb.Workbench, model: ^ec.Text_Model, position: ec.Position) -> string {
	ec.tokenization_text_model_part_tokenize_if_cheap(model.tokenization, position.line_number)
	id := ec.text_model_get_language_id_at_position(model, position.line_number, position.column)
	return id if ec.language_service_get_language_name(w.editor_services.languages, id) != "" else ec.text_model_get_language_id(model)
}

@(private = "file")
window_of_model :: proc(model: ^ec.Text_Model) -> (^Snippets, ^wb.Workbench) {
	for s in services do if w := wb.application_get_window(s.window); w != nil && ec.model_service_get_model(w.editor_services.models, model.uri) == model do return s, w
	return nil, nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Suggestions

@(private = "file")
is_space :: proc(c: u16) -> bool {return base.text_is_white_space(u32(c))}

@(private = "file")
Found :: struct {
	snippet:         ^Snippet,
	insert, replace: ec.Range,
}

@(private = "file")
provide_snippets :: proc(_: rawptr, model: ^ec.Text_Model, position: ec.Position, completion_context: ec.Completion_Context, _: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Completion_List)) {
	s, w := window_of_model(model)
	arena := answer_arena_create()
	if s == nil do return completion_answer(arena, nil)
	if s.set == nil do return completion_answer(arena, nil, incomplete = true) // still loading: ask again

	language := snippet_language_at(w, model, position)
	line := base.text_to_lower_case(ec.text_model_get_line_content(model, position.line_number), context.temp_allocator)
	word := ec.text_model_get_word_at_position(model, position) or_else ec.Word_At_Position{start_column = position.column, end_column = position.column}
	offset := position.column - 1
	word_end := min(word.end_column, len(line) + 1)
	trigger := base.text_to_lower_case(completion_context.trigger_character, context.temp_allocator)

	// From where on the text in front of the cursor can be the start of the prefix
	Candidate :: struct {
		snippet: ^Snippet,
		column:  int,
		taken:   bool,
	}
	candidates := make([dynamic]Candidate, context.temp_allocator)
	first := word_end
	for x in snippets_find(s, language, {resource = model.uri}) {
		if completion_context.trigger_kind == .Trigger_Character && !starts_with(x.prefix_low, trigger) do continue
		column := word_end
		for i := len(x.prefix_low) - 1; i >= 0 && column > 1; i -= 1 do if line[column - 2] == x.prefix_low[i] do column -= 1
		append(&candidates, Candidate{snippet = x, column = column})
		first = min(first, column)
	}
	found := make([dynamic]Found, context.temp_allocator)
	anchors := anchors_of(model, position.line_number, line, word, first) if len(candidates) > 0 else nil
	closing := ec.resolved_language_configuration_get_auto_closing_pairs(ec.language_configuration_service_get_language_configuration(w.editor_services.language_configurations, language))
	for &c in candidates {
		start := 0
		for anchor in anchors do if anchor >= c.column && (anchor >= word_end || !is_space(line[anchor - 1]) || is_space(c.snippet.prefix_low[0])) {
			start = anchor
			break
		}
		if start == 0 do continue
		c.taken = true
		at := start - 1
		prefix := c.snippet.prefix_low
		typed := clamp(offset - at, 0, len(prefix))
		rest := prefix[typed:]
		end := position.column
		if len(rest) > 0 && starts_with(line[min(offset, len(line)):], rest) do end += len(rest)
		if offset < len(line) {
			// The bracket that was closed by itself goes away, if the snippet has it too
			original := c.snippet.prefix
			pairs := closing.auto_closing_pairs_close_single_char[line[offset:offset + 1]] // copied: see find_contained_auto_closing_pair
			for pair in pairs {
				if at < len(line) && pair.open == line[at:at + 1] && starts_with(original, pair.open) && original[len(original) - 1:] == pair.close {
					end += 1
					break
				}
			}
		}
		append(&found, Found{c.snippet, {position.line_number, start, position.line_number, position.column}, {position.line_number, start, position.line_number, max(end, position.column)}})
	}
	// The others too when nothing is typed yet
	if trigger == "" && (len(line) == 0 || offset > 0 && offset <= len(line) && is_space(line[offset - 1])) {
		for c in candidates do if !c.taken {
			end := position.column
			if starts_with(line[min(offset, len(line)):], c.snippet.prefix_low) do end += len(c.snippet.prefix_low)
			append(&found, Found{c.snippet, {position.line_number, position.column, position.line_number, position.column}, {position.line_number, position.column, position.line_number, end}})
		}
	}
	return completion_answer(arena, snippet_items(found[:], answer_arena_allocator(arena)))
}

@(private = "file")
starts_with :: proc(text, start: string16) -> bool {return len(text) >= len(start) && text[:len(start)] == start}

// Columns where a prefix may start: the ends of words and what is between them, from `first` on.
@(private = "file")
anchors_of :: proc(model: ^ec.Text_Model, line_number: int, line: string16, word: ec.Word_At_Position, first: int) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	// The walk can begin behind any blank, as words have none
	column := min(first, word.start_column)
	for column > 1 && !is_space(line[column - 2]) do column -= 1
	for ; column < word.start_column; column += 1 {
		if column >= first do append(&out, column)
		if x, ok := ec.text_model_get_word_at_position(model, {line_number, column}); ok {
			column = max(x.end_column, column)
			if column >= first do append(&out, column)
		}
	}
	if len(word.word) > 0 || word.start_column == 1 do append(&out, word.start_column)
	return out[:]
}

@(private = "file")
snippet_items :: proc(found: []Found, a := context.allocator) -> []ec.Completion_Item {
	slice.stable_sort_by(found, proc(x, y: Found) -> bool {return x.snippet.prefix < y.snippet.prefix})
	items := make([]ec.Completion_Item, len(found), a)
	for f, i in found {
		x := f.snippet
		snippet_look_into(x)
		label := base.text_clone(x.prefix, a)
		is_double := i > 0 && found[i - 1].snippet.prefix == x.prefix || i + 1 < len(found) && found[i + 1].snippet.prefix == x.prefix
		item := ec.Completion_Item {
			label = {label = base.string_to_utf16(joined(to8(x.prefix), ", ", x.name), a) if is_double else label, description = base.string_to_utf16(x.name, a)},
			detail = strings.concatenate({x.description if x.description != "" else x.name, " (", x.source_name, ")"}, a), filter_text = label if is_double else "",
			insert_text = base.text_clone(x.code, a), insert_text_rules = {.Insert_As_Snippet}, sort_text = base.string_to_utf16(joined("a-", to8(x.prefix)), a),
			kind = .Snippet, range = {insert = f.insert, replace = f.replace},
		}
		m: base.Markdown_String
		base.markdown_string_init(&m, "", {}, a)
		base.markdown_string_append_codeblock(&m, "", to8(contrib.snippet_parser_as_insert_text(x.code, context.temp_allocator)))
		item.documentation = m
		arguments := make([]base.Js_Value, 1, a)
		arguments[0] = strings.clone(x.id, a)
		item.command = ec.Command{id = MARK_USED_COMMAND, arguments = arguments}
		items[i] = item
	}
	return items
}

// ---------------------------------------------------------------------------------------------------------------------
// Tab completion: the setting editor.tabCompletion = "onlySnippets"

@(private)
HAS_SNIPPET_COMPLETIONS := platform.Raw_Context_Key{key = "hasSnippetCompletions", default_value = nil, description = "Whether Tab would insert a snippet"}

@(private = "file")
Tab_Completion :: struct {
	editor:    ^eb.Code_Editor,
	has:       platform.Context_Key,
	set:       ^Snippet_Set, // keeps `active`
	active:    [dynamic]^Snippet,
	provider:  ec.Completion_Item_Provider,
	enabled:   bool,
	listener:  base.Disposable,
	settings:  base.Disposable,
}

@(private)
register_tab_completion :: proc() {
	platform.register_raw_context_keys(&HAS_SNIPPET_COMPLETIONS)
	eb.register_editor_contribution(TAB_COMPLETION_ID, proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
		c := new(Tab_Completion, heap())
		c.editor = editor
		c.active.allocator = heap()
		c.has = platform.raw_context_key_bind_to(HAS_SNIPPET_COMPLETIONS, editor.context_key_service)
		c.provider = {data = c, debug_display_name = "tabCompletion", provide_completion_items = provide_active}
		c.settings = base.subscribe(&editor.on_did_change_configuration, c, proc(data: rawptr, _: ec.Configuration_Changed_Event) {update_enabled((^Tab_Completion)(data))})
		update_enabled(c)
		return {data = c, dispose = proc(data: rawptr) {
			c := (^Tab_Completion)(data)
			base.dispose(&c.settings)
			base.dispose(&c.listener)
			snippet_set_release(c.set)
			delete(c.active)
			free(c, heap())
		}}
	}, .Eager)
	keys := [?]eb.Command_Keybinding_Options{{
		keys = {primary = u32(base.Key_Code.Tab)}, weight = int(platform.Keybinding_Weight.Editor_Contrib),
		kb_expr = platform.context_key_expr_and(platform.context_key_expr_has("editorTextFocus"), platform.context_key_expr_not("editorTabMovesFocus"), platform.context_key_expr_not("inSnippetMode")),
	}}
	eb.register_editor_command({id = "insertSnippet", precondition = platform.context_key_expr_has("hasSnippetCompletions"), kb_opts = keys[:]}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		c := (^Tab_Completion)(eb.code_editor_get_contribution(editor, TAB_COMPLETION_ID))
		if c == nil || !eb.code_editor_has_model(editor) do return nil
		if len(c.active) == 1 do snippet_insert(editor, c.active[0], len(c.active[0].prefix))
		else if len(c.active) > 1 do contrib.show_simple_suggestions(editor, &c.provider)
		return nil
	})
}

@(private = "file")
update_enabled :: proc(c: ^Tab_Completion) {
	enabled := eb.code_editor_get_options(c.editor).tab_completion == .Only_Snippets
	if enabled == c.enabled do return
	c.enabled = enabled
	if !enabled {
		base.dispose(&c.listener)
		clear(&c.active)
		platform.context_key_set(c.has, false)
		return
	}
	c.listener = base.subscribe(&c.editor.on_did_change_cursor_selection, c, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {update_active((^Tab_Completion)(data))})
	update_active(c)
}

@(private = "file")
update_active :: proc(c: ^Tab_Completion) {
	clear(&c.active)
	snippet_set_release(c.set)
	c.set = nil
	defer platform.context_key_set(c.has, len(c.active) > 0)
	model := eb.code_editor_get_model(c.editor)
	selection, ok := eb.code_editor_get_selection(c.editor).?
	if model == nil || !ok do return
	s, w := window_of_model(model)
	if s == nil || s.set == nil do return
	c.set = snippet_set_retain(s.set)
	position := ec.selection_get_position(selection)
	list := snippets_find(s, snippet_language_at(w, model, position), {resource = model.uri, not_by_use = true})
	range := ec.range_from_positions(ec.Position{selection.start_line_number, selection.start_column}, ec.Position{selection.end_line_number, selection.end_column})
	if ec.range_is_empty(range) {
		// The text without blanks in front of the cursor
		line := ec.text_model_get_line_content(model, position.line_number)
		line = line[:min(position.column - 1, len(line))]
		start := len(line)
		for start > 0 && len(line) - start < 100 && !is_space(line[start - 1]) do start -= 1
		if start > 0 && !is_space(line[start - 1]) do return // too long
		prefix := line[start:]
		if len(prefix) > 0 do for x in list do if len(x.prefix) <= len(prefix) && prefix[len(prefix) - len(x.prefix):] == x.prefix do append(&c.active, x)
	} else if !ec.range_spans_multiple_lines(range) && range.end_column - range.start_column <= 100 {
		selected := ec.text_model_get_value_in_range(model, range, allocator = context.temp_allocator)
		for x in list do if selected == x.prefix do append(&c.active, x)
	}
}

@(private = "file")
provide_active :: proc(data: rawptr, _: ^ec.Text_Model, position: ec.Position, _: ec.Completion_Context, _: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Completion_List)) {
	c := (^Tab_Completion)(data)
	arena := answer_arena_create()
	found := make([]Found, len(c.active), context.temp_allocator)
	for x, i in c.active {
		range := ec.Range{position.line_number, max(position.column - len(x.prefix), 1), position.line_number, position.column}
		found[i] = {x, range, range}
	}
	return completion_answer(arena, snippet_items(found, answer_arena_allocator(arena)))
}

// At every cursor, instead of `before` characters in front of it.
@(private)
snippet_insert :: proc(editor: ^eb.Code_Editor, x: ^Snippet, before := 0) {
	controller := contrib.snippet_controller2_get(editor)
	if controller == nil do return
	// Inserting moves the cursor, and with it the list that may hold the last reference
	set := snippet_set_retain(x.set)
	defer snippet_set_release(set)
	snippet_look_into(x)
	options := contrib.SNIPPET_INSERT_DEFAULT_OPTIONS
	options.overwrite_before = before
	if x.needs_clipboard do options.clipboard_text = platform.clipboard_service_read_text(editor.services.clipboard, allocator = context.temp_allocator)
	w := wb.workbench_of(editor.services)
	contrib.snippet_controller2_insert(controller, x.code, options)
	if w != nil do snippet_mark_used(w, x.id)
}

// ---------------------------------------------------------------------------------------------------------------------
// Code actions: "Surround With" for a selection, "Start with" for an empty file

@(private = "file")
ANY_FILE := [?]ec.Language_Selector_Item{"*"}

@(private = "file")
update_actions :: proc(s: ^Snippets) {
	w := wb.application_get_window(s.window)
	if w == nil do return
	on := wb.sh_bool(w, SNIPPET_ACTIONS_SETTING, true)
	if on == s.has_actions do return
	s.has_actions = on
	if on do s.registered = ec.language_feature_registry_register(&w.editor_services.language_features.code_action_provider, ANY_FILE[:], &s.actions)
	else do base.dispose(&s.registered)
}

// The snippets that take the selected text.
@(private)
snippets_around :: proc(s: ^Snippets, w: ^wb.Workbench, model: ^ec.Text_Model, position: ec.Position) -> []^Snippet {
	out := make([dynamic]^Snippet, context.temp_allocator)
	for x in snippets_find(s, snippet_language_at(w, model, position), {resource = model.uri, with_no_prefix = true}) {
		snippet_look_into(x)
		if x.uses_selection do append(&out, x)
	}
	return out[:]
}

@(private = "file")
provide_snippet_actions :: proc(data: rawptr, model: ^ec.Text_Model, selection: ec.Selection, action_context: ec.Code_Action_Context, _: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Code_Action_List)) {
	MAX_ACTIONS :: 4
	nothing :: proc() -> ^base.Promise(Maybe(ec.Code_Action_List)) {return base.promise_resolved(Maybe(ec.Code_Action_List)(nil))}
	s := (^Snippets)(data)
	w := wb.application_get_window(s.window)
	if w == nil || s.set == nil do return nothing()
	position := ec.selection_get_position(selection)
	range := ec.range_from_positions(ec.Position{selection.start_line_number, selection.start_column}, ec.Position{selection.end_line_number, selection.end_column})
	is_template := ec.text_model_get_value_length(model) == 0
	if !is_template && ec.range_is_empty(range) do return nothing()
	list: []^Snippet
	if is_template do list = snippets_find(s, ec.text_model_get_language_id(model), {resource = model.uri, with_no_prefix = true, templates = true})
	else do list = snippets_around(s, w, model, position)
	if len(list) == 0 do return nothing()

	arena := answer_arena_create()
	a := answer_arena_allocator(arena)
	actions := make([dynamic]ec.Code_Action, a)
	for x in list {
		if len(actions) >= MAX_ACTIONS {
			more := ec.Command{id = "workbench.action.populateFileFromSnippet" if is_template else "editor.action.surroundWithSnippet", title = "Snippets"}
			append(&actions, ec.Code_Action{title = "Start with Snippet..." if is_template else "More...", kind = contrib.CODE_ACTION_KIND_SURROUND_WITH.value, command = more})
			break
		}
		snippet_look_into(x)
		entry := ec.Workspace_Text_Edit{resource = base.uri_clone(model.uri, a), insert_as_snippet = true, version_id = ec.text_model_get_version_id(model)}
		entry.text_edit = {range = range, text = base.text_clone(x.code, a)}
		edit := new(ec.Workspace_Edit, a)
		edit.edits = make([]ec.Workspace_Edit_Entry, 1, a)
		edit.edits[0] = entry
		append(&actions, ec.Code_Action{title = strings.concatenate({"Start with: " if is_template else "", x.name}, a), kind = contrib.CODE_ACTION_KIND_SURROUND_WITH.value, edit = edit})
	}
	answer := ec.Code_Action_List{actions = actions[:], disposer = {arena, nil}} // see completion_answer
	return base.promise_resolved(Maybe(ec.Code_Action_List)(answer), proc(value: Maybe(ec.Code_Action_List)) {
		if l, ok := value.?; ok do answer_arena_destroy(l.disposer.data)
	})
}
