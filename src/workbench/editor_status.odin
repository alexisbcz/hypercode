// The entries of the status bar about the active editor, with their pickers: position, indentation, encoding, end of line, language.
// Behaviour follows vscode/src/vs/workbench/browser/parts/editor/editorStatus.ts (MIT).
package workbench

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:platform_ui"

@(private = "file")
Entry_Kind :: enum u8 {
	Tab_Moves_Focus,
	Position,
	Indentation,
	Encoding,
	Eol,
	Language,
}

Editor_Status :: struct {
	s:       ^Editors,
	items:   [Entry_Kind]^Status_Bar_Item,
	texts:   [Entry_Kind]string, // owned; what the items show
	editor:  ^eb.Code_Editor, // the one with the listeners
	watch:   base.Disposable_Store,
	store:   base.Disposable_Store,
	timer:   base.Timer,
	created: bool,
}

@(private)
editor_status_create :: proc(s: ^Editors) {
	t := &s.status
	if t.created do return
	t.s, t.created = s, true
	t.watch.items.allocator, t.store.items.allocator = sh_heap(), sh_heap()
	base.store_add(&t.store, base.subscribe(&s.files.on_did_change_state, t, proc(data: rawptr, _: ^Text_File) {schedule(cast(^Editor_Status)data)}))
	base.store_add(&t.store, base.subscribe(&eb.tab_focus_on_did_change, t, proc(data: rawptr, _: bool) {schedule(cast(^Editor_Status)data)}))
	schedule(t)
}

@(private)
editor_status_destroy :: proc(t: ^Editor_Status) {
	if !t.created do return
	sh_clear_timer(&t.timer)
	base.store_destroy(&t.watch)
	base.store_destroy(&t.store)
	for item, kind in t.items {
		if item != nil do status_bar_remove_entry(item)
		sh_drop(t.texts[kind])
	}
	t^ = {}
}

// Another editor is active, or its state changed.
@(private)
editor_status_update :: proc(s: ^Editors) {
	t := &s.status
	if !t.created do return
	if editor := group_code_editor(s.active); editor != t.editor {
		base.store_destroy(&t.watch)
		t.watch = {}
		t.watch.items.allocator = sh_heap()
		t.editor = editor
		if editor != nil {
			base.store_add(&t.watch, base.subscribe(&editor.on_did_change_cursor_position, t, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {schedule(cast(^Editor_Status)data)}))
			base.store_add(&t.watch, base.subscribe(&editor.on_did_change_cursor_selection, t, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {schedule(cast(^Editor_Status)data)}))
			base.store_add(&t.watch, base.subscribe(&editor.on_did_change_model, t, proc(data: rawptr, _: ec.Model_Changed_Event) {schedule(cast(^Editor_Status)data)}))
			base.store_add(&t.watch, base.subscribe(&editor.on_did_change_model_content, t, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {schedule(cast(^Editor_Status)data)}))
			base.store_add(&t.watch, base.subscribe(&editor.on_did_change_model_language, t, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {schedule(cast(^Editor_Status)data)}))
			base.store_add(&t.watch, base.subscribe(&editor.on_did_change_model_options, t, proc(data: rawptr, _: ec.Model_Options_Changed_Event) {schedule(cast(^Editor_Status)data)}))
			base.store_add(&t.watch, base.subscribe(&editor.on_did_dispose, t, proc(data: rawptr, _: struct{}) {(cast(^Editor_Status)data).editor = nil}))
		}
	}
	schedule(t)
}

@(private = "file")
schedule :: proc(t: ^Editor_Status) {
	if t.timer != 0 do return
	t.timer = base.set_timeout(0, t, proc(data: rawptr) {
		t := cast(^Editor_Status)data
		t.timer = 0
		render(t)
	})
}

// The document that the entries are about: that of the code editor, or the right side of a diff.
@(private)
active_text_file :: proc(s: ^Editors) -> ^Text_File {
	if s.active == nil || s.active.active == nil do return nil
	f := text_file_of_input(s.active.active.input)
	return f if f != nil && f.model != nil else nil
}

@(private = "file")
render :: proc(t: ^Editor_Status) {
	a := context.temp_allocator
	texts: [Entry_Kind]string
	if t.editor != nil && eb.tab_focus_get_mode() do texts[.Tab_Moves_Focus] = "Tab Moves Focus"
	if t.editor != nil do texts[.Position] = position_text(t.editor)
	if f := active_text_file(t.s); f != nil {
		if t.editor != nil {
			o := ec.text_model_get_options(f.model)
			if !o.insert_spaces do texts[.Indentation] = fmt.aprintf("Tab Size: %d", o.tab_size, allocator = a)
			else do texts[.Indentation] = fmt.aprintf("Spaces: %d", o.indent_size, allocator = a)
		}
		if f.kind != .Virtual do texts[.Encoding] = ec.TEXT_FILE_ENCODING_LABELS[f.encoding]
		texts[.Eol] = "CRLF" if ec.text_model_get_end_of_line_sequence(f.model) == .CRLF else "LF"
		id := ec.text_model_get_language_id(f.model)
		texts[.Language] = ec.language_service_get_language_name(t.s.w.editor_services.languages, id)
		if texts[.Language] == "" do texts[.Language] = id
	}
	Info :: struct {
		id, name, tooltip, command: string,
		priority:                   f64,
	}
	@(static, rodata)
	infos := [Entry_Kind]Info {
		.Tab_Moves_Focus = {"status.editor.tabFocusMode", "Accessibility Mode", "Disable Accessibility Mode", "editor.action.toggleTabFocusMode", 100.7},
		.Position = {"status.editor.selection", "Editor Selection", "Go to Line/Column", "workbench.action.gotoLine", 100.5},
		.Indentation = {"status.editor.indentation", "Editor Indentation", "Select Indentation", "changeEditorIndentation", 100.4},
		.Encoding = {"status.editor.encoding", "Editor Encoding", "Select Encoding", "workbench.action.editor.changeEncoding", 100.3},
		.Eol = {"status.editor.eol", "Editor End of Line", "Select End of Line Sequence", "workbench.action.editor.changeEOL", 100.2},
		.Language = {"status.editor.mode", "Editor Language", "Select Language Mode", "workbench.action.editor.changeLanguageMode", 100.1},
	}
	for text, kind in texts {
		if text == t.texts[kind] do continue
		sh_assign(&t.texts[kind], text)
		if text == "" {
			if t.items[kind] != nil do status_bar_remove_entry(t.items[kind])
			t.items[kind] = nil
			continue
		}
		info := infos[kind]
		// Names of languages come from settings: `$(` must not become an icon
		shown, _ := strings.replace_all(text, "$(", "$ (", a)
		entry := Status_Bar_Entry{name = info.name, text = shown, aria_label = text, tooltip = info.tooltip, command = info.command}
		if t.items[kind] == nil do t.items[kind] = status_bar_add_entry(t.s.w, entry, info.id, .Right, info.priority)
		else do status_bar_update_entry(t.items[kind], entry)
	}
}

// Counting the characters of a huge selection on every movement of the cursor would be slow.
@(private = "file")
COUNT_LIMIT :: 20_000_000

@(private = "file")
position_text :: proc(e: ^eb.Code_Editor) -> string {
	a := context.temp_allocator
	model := eb.code_editor_get_model(e)
	position, ok := eb.code_editor_get_position(e).?
	if model == nil || !ok do return ""
	selections := eb.code_editor_get_selections(e, a)
	count, length := 0, 0
	for s in selections {
		range := ec.Range{s.start_line_number, s.start_column, s.end_line_number, s.end_column}
		if length < COUNT_LIMIT do length += ec.text_model_get_value_length_in_range(model, range)
	}
	if length > 0 && length < COUNT_LIMIT do for s in selections {
		count += ec.text_model_get_character_count_in_range(model, {s.start_line_number, s.start_column, s.end_line_number, s.end_column})
	}
	if len(selections) > 1 {
		if count > 0 do return fmt.aprintf("%d selections (%d characters selected)", len(selections), count, allocator = a)
		return fmt.aprintf("%d selections", len(selections), allocator = a)
	}
	column := eb.code_editor_get_statusbar_column(e, position)
	if count > 0 do return fmt.aprintf("Ln %d, Col %d (%d selected)", position.line_number, column, count, allocator = a)
	return fmt.aprintf("Ln %d, Col %d", position.line_number, column, allocator = a)
}

// ---------------------------------------------------------------------------------------------------------------------
// Pickers

@(private)
Pick_Entry :: struct {
	label:       string,
	description: string,
	detail:      string,
	icon_class:  string,
	separator:   bool, // a title between the entries; it counts for the index
}

// Lets the user choose one of the entries, which are borrowed for the call. `done` runs once, later: -1 = cancelled.
// `navigate`: the command whose keys move through the list while they are held, and choose when they are released.
@(private)
ed_pick :: proc(w: ^Workbench, entries: []Pick_Entry, placeholder: string, active: int, data: rawptr, done: proc(data: rawptr, index: int), navigate := "", context_key := "") {
	h := sh_heap()
	items := make([]^platform_ui.Quick_Pick_Item, len(entries), h)
	for e, i in entries {
		item := sh_new(platform_ui.Quick_Pick_Item)
		item.type = .Separator if e.separator else .Item
		item.label = base.string_to_utf16(e.label, h)
		item.description = base.string_to_utf16(e.description, h)
		item.detail = base.string_to_utf16(e.detail, h)
		item.icon_class = sh_clone(e.icon_class)
		item.ignore_icons = true
		item.data = rawptr(uintptr(i))
		items[i] = item
	}
	picks := base.promise_create([]^platform_ui.Quick_Pick_Item, proc(items: []^platform_ui.Quick_Pick_Item) {
		h := sh_heap()
		for item in items {
			base.text_delete_utf16(item.label, h)
			base.text_delete_utf16(item.description, h)
			base.text_delete_utf16(item.detail, h)
			sh_drop(item.icon_class)
			free(item, h)
		}
		delete(items, h)
	})
	base.promise_resolve(picks, items)
	options := platform_ui.Quick_Pick_Options{placeholder = placeholder, match_on_description = true, sort_by_label = false, context_key = context_key}
	keys := platform.keybinding_service_lookup_keybindings(w.services.keybindings, navigate, h) if navigate != "" else nil // borrowed by the picker
	if navigate != "" do options.quick_navigate = platform_ui.Quick_Navigate_Configuration{keys}
	if active >= 0 && active < len(items) do options.active_item = base.promise_resolved(items[active])
	defer if options.active_item != nil do base.promise_release(options.active_item)
	State :: struct {
		data:  rawptr,
		done:  proc(data: rawptr, index: int),
		picks: ^base.Promise([]^platform_ui.Quick_Pick_Item), // keeps the items
		keys:  []base.Resolved_Keybinding,
	}
	state := sh_new(State)
	state^ = {data, done, picks, keys}
	end :: proc(state: ^State, index: int) {
		state.done(state.data, index)
		base.promise_release(state.picks)
		delete(state.keys, sh_heap())
		free(state, sh_heap())
	}
	result := platform_ui.quick_input_service_pick(w.ui.quick_input, picks, options)
	defer base.promise_release(result)
	_ = base.promise_then(result, state, proc(data: rawptr, r: platform_ui.Quick_Pick_Result, err: base.Error) {
		end(cast(^State)data, int(uintptr(r.items[0].data)) if err == nil && r.accepted && len(r.items) > 0 else -1)
	}, proc(data: rawptr) {end(cast(^State)data, -1)})
}

// A picker about a document, which lives at least as long as the picker.
@(private = "file")
File_Choice :: struct {
	s:       ^Editors,
	file:    ^Text_File, // a reference
	window:  int,
	ids:     [dynamic]string, // owned
	reopen:  bool,
	pattern: string, // owned
}

@(private = "file")
choice_create :: proc(s: ^Editors) -> ^File_Choice {
	f := active_text_file(s)
	if f == nil do return nil
	c := sh_new(File_Choice)
	c.s, c.file, c.window = s, text_file_retain(f), s.w.id
	c.ids.allocator = sh_heap()
	return c
}

@(private = "file")
choice_free :: proc(c: ^File_Choice) {
	text_file_release(c.file)
	for id in c.ids do sh_drop(id)
	delete(c.ids)
	sh_drop(c.pattern)
	free(c, sh_heap())
}

// Still there, and may be changed?
@(private = "file")
choice_model :: proc(c: ^File_Choice, index: int, edits := true) -> ^ec.Text_Model {
	if index < 0 || application_get_window(c.window) == nil do return nil
	if edits && text_file_is_readonly(c.file) {
		sh_report(c.s.w, base.error_create("The active code editor is read-only."))
		return nil
	}
	return c.file.model
}

@(private)
pick_eol :: proc(s: ^Editors) {
	c := choice_create(s)
	if c == nil do return
	current := ec.text_model_get_end_of_line_sequence(c.file.model)
	ed_pick(s.w, {{label = "LF"}, {label = "CRLF"}}, "Select End of Line Sequence", 1 if current == .CRLF else 0, c, proc(data: rawptr, index: int) {
		c := cast(^File_Choice)data
		defer choice_free(c)
		model := choice_model(c, index)
		if model == nil do return
		eol := ec.End_Of_Line_Sequence.CRLF if index == 1 else .LF
		if ec.text_model_get_end_of_line_sequence(model) == eol do return
		ec.text_model_push_stack_element(model)
		ec.text_model_push_eol(model, eol)
		ec.text_model_push_stack_element(model)
	})
}

@(private)
pick_encoding :: proc(s: ^Editors) {
	c := choice_create(s)
	if c == nil do return
	if c.file.kind == .Virtual {
		choice_free(c)
		return
	}
	if c.file.kind != .File {
		pick_encoding_id(c)
		return
	}
	ed_pick(s.w, {{label = "Reopen with Encoding"}, {label = "Save with Encoding"}}, "Select Action", 0, c, proc(data: rawptr, index: int) {
		c := cast(^File_Choice)data
		if choice_model(c, index, index == 1) == nil {
			choice_free(c)
			return
		}
		c.reopen = index == 0
		pick_encoding_id(c)
	})
}

@(private = "file")
pick_encoding_id :: proc(c: ^File_Choice) {
	entries: [len(ec.Text_File_Encoding)]Pick_Entry
	for label, encoding in ec.TEXT_FILE_ENCODING_LABELS do entries[int(encoding)] = {label = label, description = ec.TEXT_FILE_ENCODING_IDS[encoding]}
	ed_pick(c.s.w, entries[:], "Select File Encoding to Reopen File" if c.reopen else "Select File Encoding to Save with", int(c.file.encoding), c, proc(data: rawptr, index: int) {
		c := cast(^File_Choice)data
		defer choice_free(c)
		if choice_model(c, index, !c.reopen) == nil do return
		encoding := ec.Text_File_Encoding(index)
		if c.reopen {
			text_file_reopen_with_encoding(c.file, encoding)
			return
		}
		text_file_set_encoding(c.file, encoding)
		if c.file.kind == .File do base.promise_release(text_file_save(c.file, {force = true}))
	})
}

@(private = "file")
INDENTATION_ACTIONS := [?][2]string {
	{"Indent Using Spaces", "editor.action.indentUsingSpaces"},
	{"Indent Using Tabs", "editor.action.indentUsingTabs"},
	{"Change Tab Display Size", "editor.action.changeTabDisplaySize"},
	{"Detect Indentation from Content", "editor.action.detectIndentation"},
	{"Convert Indentation to Spaces", "editor.action.indentationToSpaces"},
	{"Convert Indentation to Tabs", "editor.action.indentationToTabs"},
	{"Trim Trailing Whitespace", "editor.action.trimTrailingWhitespace"},
}

@(private)
pick_indentation :: proc(s: ^Editors) {
	editor := group_code_editor(s.active)
	c := choice_create(s)
	if c == nil do return
	if editor == nil || text_file_is_readonly(c.file) {
		sh_report(s.w, base.error_create("No text editor is active that can be changed."))
		choice_free(c)
		return
	}
	entries: [len(INDENTATION_ACTIONS) + 2]Pick_Entry
	entries[0] = {label = "change view", separator = true}
	for action, i in INDENTATION_ACTIONS[:4] do entries[i + 1] = {label = action[0]}
	entries[5] = {label = "convert file", separator = true}
	for action, i in INDENTATION_ACTIONS[4:] do entries[i + 6] = {label = action[0]}
	ed_pick(s.w, entries[:], "Select Action", 1, c, proc(data: rawptr, index: int) {
		c := cast(^File_Choice)data
		defer choice_free(c)
		if choice_model(c, index) == nil do return
		editor := group_code_editor(c.s.active)
		if editor == nil || eb.code_editor_get_model(editor) != c.file.model do return
		eb.code_editor_focus(editor)
		eb.code_editor_trigger(editor, "status", INDENTATION_ACTIONS[index - 1 if index < 5 else index - 2][1])
	})
}

@(private)
pick_language :: proc(s: ^Editors) {
	c := choice_create(s)
	if c == nil do return
	languages := s.w.editor_services.languages
	entries := make([dynamic]Pick_Entry, context.temp_allocator)
	add :: proc(c: ^File_Choice, entries: ^[dynamic]Pick_Entry, e: Pick_Entry, id: string) {
		append(entries, e)
		append(&c.ids, sh_clone(id))
	}
	current := ec.text_model_get_language_id(c.file.model)
	if c.file.kind != .Virtual {
		add(c, &entries, {label = "Auto Detect"}, "?auto")
		if c.file.kind == .File {
			// Files with an extension by extension, others by name
			name := text_file_name(c.file)
			dot := strings.last_index_byte(name, '.')
			c.pattern = strings.concatenate({"*", name[dot:]}, sh_heap()) if dot > 0 else sh_clone(name)
			add(c, &entries, {label = fmt.tprintf("Configure File Association for '%s'...", c.pattern)}, "?associate")
		}
	}
	add(c, &entries, {label = "languages (identifier)", separator = true}, "")
	names := ec.language_service_get_sorted_registered_language_names(languages, context.temp_allocator)
	active := 0
	for l in names {
		if l.language_id == current do active = len(entries)
		add(c, &entries, {label = l.language_name, description = fmt.tprintf("(%s)", l.language_id)}, l.language_id)
	}
	ed_pick(s.w, entries[:], "Select Language Mode", active, c, proc(data: rawptr, index: int) {
		c := cast(^File_Choice)data
		if choice_model(c, index, false) == nil {
			choice_free(c)
			return
		}
		id := c.ids[index]
		if id == "?associate" {
			pick_association(c)
			return
		}
		defer choice_free(c)
		if id == "?auto" {
			id = ec.language_service_guess_language_id_by_filepath_or_first_line(c.s.w.editor_services.languages, c.file.resource, ec.text_model_get_line_content(c.file.model, 1))
			if id == "" do id = ec.PLAINTEXT_LANGUAGE_ID
			text_file_set_language(c.file, id)
			c.file.language_is_explicit = false
			return
		}
		text_file_set_language(c.file, id)
	})
}

@(private = "file")
pick_association :: proc(c: ^File_Choice) {
	entries := make([dynamic]Pick_Entry, context.temp_allocator)
	for id in c.ids do sh_drop(id)
	clear(&c.ids)
	current := ec.text_model_get_language_id(c.file.model)
	active := 0
	for l in ec.language_service_get_sorted_registered_language_names(c.s.w.editor_services.languages, context.temp_allocator) {
		if l.language_id == current do active = len(entries)
		append(&entries, Pick_Entry{label = l.language_name, description = fmt.tprintf("(%s)", l.language_id)})
		append(&c.ids, sh_clone(l.language_id))
	}
	ed_pick(c.s.w, entries[:], fmt.tprintf("Select Language Mode to Associate with '%s'", c.pattern), active, c, proc(data: rawptr, index: int) {
		c := cast(^File_Choice)data
		defer choice_free(c)
		if choice_model(c, index, false) == nil do return
		text_file_set_language(c.file, c.ids[index])
		update_setting_entry(c.s.w, "files.associations", c.pattern, c.ids[index])
	})
}

// Changes one member of an object setting of the user.
@(private)
update_setting_entry :: proc(w: ^Workbench, key, member, value: string) {
	a := context.temp_allocator
	object := base.js_object_create(a)
	inspected := platform.configuration_service_inspect(w.services.configuration, key)
	if old, ok := inspected.targets[.User].value.(^base.Js_Object); ok do object = base.js_value_clone(old, a).(^base.Js_Object)
	base.js_object_set(object, member, base.js_string(value, a))
	setting_update(w, key, object, .User)
}
