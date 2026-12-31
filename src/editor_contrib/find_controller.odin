// Ported from vscode/src/vs/editor/contrib/find/browser/findController.ts (MIT)
//
// The find text of the clipboard is read at once here, so that starting a search is synchronous.
package editor_contrib

import "core:fmt"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"
import "hc:regex"

FIND_CONTROLLER_ID :: "editor.contrib.findController"

@(private = "file")
SEARCH_STRING_MAX_LENGTH :: 524288

Find_Seed :: enum u8 {
	None,
	Single, // the selection, if it is in one line
	Multiple,
}

// The selected text or the word at the cursor. In the temporary allocator; "" = none.
find_get_selection_search_string :: proc(editor: ^eb.Code_Editor, seed := Find_Seed.Single, seed_from_non_empty_selection := false) -> string16 {
	model := eb.code_editor_get_model(editor)
	selection, ok := eb.code_editor_get_selection(editor).?
	if model == nil || !ok || seed == .None do return ""
	// if selection spans multiple lines, default search string to empty
	if seed == .Single && selection.start_line_number != selection.end_line_number do return ""
	if ec.range_is_empty(selection.range) {
		word, has_word := eb.code_editor_get_configured_word_at_position(editor, ec.range_get_start_position(selection.range)).?
		return word.word if has_word && !seed_from_non_empty_selection else ""
	}
	if ec.text_model_get_value_length_in_range(model, selection.range) >= SEARCH_STRING_MAX_LENGTH do return ""
	return ec.text_model_get_value_in_range(model, selection.range, allocator = context.temp_allocator)
}

Find_Start_Focus_Action :: enum u8 {
	No_Focus_Change,
	Focus_Find_Input,
	Focus_Replace_Input,
}

Find_Start_Options :: struct {
	force_reveal_replace:               bool,
	seed_search_string_from_selection:  Find_Seed,
	seed_from_non_empty_selection:      bool,
	seed_from_global_clipboard:         bool,
	should_focus:                       Find_Start_Focus_Action,
	update_search_scope:                bool,
	loop:                               bool,
}

Find_Controller :: struct {
	editor:              ^eb.Code_Editor,
	state:               Find_Replace_State, // read it freely, change it with find_state_change
	find_widget_visible: platform.Context_Key,
	model:               ^Find_Model, // while the widget is open
	widget:              ^Find_Widget, // nil before the first use
	options_widget:      ^Find_Options_Widget,
	store:               base.Disposable_Store,
	// A "next match" that waits for its search:
	late_selection:      Maybe(ec.Selection), // before
	late_was_visible:    bool,
}

find_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Find_Controller {
	return cast(^Find_Controller)eb.code_editor_get_contribution(editor, FIND_CONTROLLER_ID)
}

@(private = "file")
stored_options :: proc(c: ^Find_Controller) -> New_Find_Replace_State {
	storage, s := c.editor.services.storage, &c.state
	if storage == nil do return {}
	return {
		match_case    = platform.storage_service_get_boolean(storage, "editor.matchCase", .Workspace, s.match_case),
		whole_word    = platform.storage_service_get_boolean(storage, "editor.wholeWord", .Workspace, s.whole_word),
		is_regex      = platform.storage_service_get_boolean(storage, "editor.isRegex", .Workspace, s.is_regex),
		preserve_case = platform.storage_service_get_boolean(storage, "editor.preserveCase", .Workspace, s.preserve_case),
	}
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Find_Controller, editing_heap())
	c.editor = editor
	c.store.items.allocator = editing_heap()
	c.find_widget_visible = platform.raw_context_key_bind_to(CONTEXT_FIND_WIDGET_VISIBLE, editor.context_key_service)
	find_state_init(&c.state)
	find_state_change(&c.state, stored_options(c), false)
	base.store_add(&c.store, base.subscribe(&c.state.on_find_replace_state_change, c, on_state_changed))
	base.store_add(&c.store, base.subscribe(&editor.on_will_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		dispose_model(cast(^Find_Controller)data) // it has decorations in the old model
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		c := cast(^Find_Controller)data
		should_restart_find := editing_has_model(c.editor) && c.state.is_revealed
		dispose_model(c)
		change := stored_options(c)
		change.search_scope = ([]ec.Range)(nil)
		find_state_change(&c.state, change, false)
		if should_restart_find do find_controller_start(c, {loop = options_of(c.editor).loop})
	}))
	return {
		data = c,
		dispose = proc(data: rawptr) {
			c := cast(^Find_Controller)data
			dispose_model(c)
			base.store_destroy(&c.store)
			if c.widget != nil do find_widget_destroy(c.widget)
			if c.options_widget != nil do find_options_widget_destroy(c.options_widget)
			find_state_destroy(&c.state)
			free(c, editing_heap())
		},
		save_view_state = proc(data: rawptr, allocator := context.allocator) -> base.Js_Value {
			c := cast(^Find_Controller)data
			return find_widget_get_view_state(c.widget, allocator) if c.widget != nil else nil
		},
		restore_view_state = proc(data: rawptr, state: base.Js_Value) {
			c := cast(^Find_Controller)data
			if c.widget != nil do find_widget_set_view_state(c.widget, state)
		},
	}
}

@(private = "file")
options_of :: proc(editor: ^eb.Code_Editor) -> ^ec.Editor_Find_Options {return &eb.code_editor_get_options(editor).find}

@(private = "file")
dispose_model :: proc(c: ^Find_Controller) {
	if c.model == nil do return
	model := c.model
	c.model = nil
	find_model_destroy(model)
}

@(private = "file")
on_state_changed :: proc(data: rawptr, e: Find_Replace_State_Changed_Event) {
	c := cast(^Find_Controller)data
	if storage := c.editor.services.storage; storage != nil {
		if .Is_Regex in e.changed do platform.storage_service_store(storage, "editor.isRegex", c.state.actual_is_regex, .Workspace, .Machine)
		if .Whole_Word in e.changed do platform.storage_service_store(storage, "editor.wholeWord", c.state.actual_whole_word, .Workspace, .Machine)
		if .Match_Case in e.changed do platform.storage_service_store(storage, "editor.matchCase", c.state.actual_match_case, .Workspace, .Machine)
		if .Preserve_Case in e.changed do platform.storage_service_store(storage, "editor.preserveCase", c.state.actual_preserve_case, .Workspace, .Machine)
	}
	if .Is_Revealed in e.changed {
		if c.state.is_revealed {
			platform.context_key_set(c.find_widget_visible, true)
		} else {
			platform.context_key_reset(c.find_widget_visible)
			dispose_model(c)
		}
	}
	if .Search_String in e.changed do find_controller_set_global_buffer_term(c, c.state.search_string)
}

find_controller_is_find_input_focused :: proc(c: ^Find_Controller) -> bool {
	return !base.js_value_is_falsy(platform.raw_context_key_get_value(CONTEXT_FIND_INPUT_FOCUSED, c.editor.context_key_service))
}

// Whether the Replace input was the last focused input in the find widget.
find_controller_was_replace_input_last_focused :: proc(c: ^Find_Controller) -> bool {
	return c.widget != nil && c.widget.last_focused_input_was_replace
}

// Restores the focus to the exact element of the widget, also to a checkbox or button.
find_controller_focus_last_element :: proc(c: ^Find_Controller) {
	if c.widget != nil do find_widget_focus_last_element(c.widget)
}

find_controller_close_find_widget :: proc(c: ^Find_Controller) {
	find_state_change(&c.state, {is_revealed = false, search_scope = ([]ec.Range)(nil)}, false)
	eb.code_editor_focus(c.editor)
}

find_controller_toggle_case_sensitive :: proc(c: ^Find_Controller) {toggle_option(c, {match_case = !c.state.match_case})}
find_controller_toggle_whole_words :: proc(c: ^Find_Controller) {toggle_option(c, {whole_word = !c.state.whole_word})}
find_controller_toggle_regex :: proc(c: ^Find_Controller) {toggle_option(c, {is_regex = !c.state.is_regex})}
find_controller_toggle_preserve_case :: proc(c: ^Find_Controller) {toggle_option(c, {preserve_case = !c.state.preserve_case})}

@(private = "file")
toggle_option :: proc(c: ^Find_Controller, change: New_Find_Replace_State) {
	find_state_change(&c.state, change, false)
	if !c.state.is_revealed do find_controller_highlight_find_options(c)
}

find_controller_toggle_search_scope :: proc(c: ^Find_Controller) {
	if c.state.search_scope != nil {
		find_state_change(&c.state, {search_scope = ([]ec.Range)(nil)}, true)
	} else if scopes := find_scope_selections(c.editor); len(scopes) > 0 {
		find_state_change(&c.state, {search_scope = scopes}, true)
	}
}

// Plain text, also while the state searches for regular expressions.
find_controller_set_search_string :: proc(c: ^Find_Controller, search_string: string16) {
	text := search_string
	if c.state.is_regex do text = regex.escape_reg_exp_characters(text, context.temp_allocator)
	find_state_change(&c.state, {search_string = text}, false)
}

find_controller_highlight_find_options :: proc(c: ^Find_Controller, ignore_when_visible := false) {
	create_widgets(c)
	if c.state.is_revealed && !ignore_when_visible do find_widget_highlight_find_options(c.widget)
	else do find_options_widget_highlight_find_options(c.options_widget)
}

@(private = "file")
create_widgets :: proc(c: ^Find_Controller) {
	if c.widget != nil do return
	c.widget = find_widget_create(c.editor, {
		data = c,
		replace = proc(data: rawptr) {find_controller_replace(cast(^Find_Controller)data)},
		replace_all = proc(data: rawptr) {find_controller_replace_all(cast(^Find_Controller)data)},
		get_global_buffer_term = proc(data: rawptr) -> string16 {return find_controller_get_global_buffer_term(cast(^Find_Controller)data)},
	}, &c.state)
	c.options_widget = find_options_widget_create(c.editor, &c.state)
}

find_controller_start :: proc(c: ^Find_Controller, start_options: Find_Start_Options, new_state := New_Find_Replace_State{}) {
	opts := start_options
	create_widgets(c)
	switch options_of(c.editor).auto_find_in_selection {
	case .Always: opts.update_search_scope = true
	case .Never:
	case .Multiline:
		selection, ok := eb.code_editor_get_selection(c.editor).?
		if ok && selection.start_line_number != selection.end_line_number do opts.update_search_scope = true
	}

	dispose_model(c)
	if editing_has_model(c.editor) do start_model(c, opts, new_state)

	#partial switch opts.should_focus {
	case .Focus_Replace_Input: find_widget_focus_replace_input(c.widget)
	case .Focus_Find_Input: find_widget_focus_find_input(c.widget)
	}
}

@(private = "file")
start_model :: proc(c: ^Find_Controller, opts: Find_Start_Options, new_state: New_Find_Replace_State) {
	changes := new_state
	changes.is_revealed = true
	switch opts.seed_search_string_from_selection {
	case .None:
	case .Single:
		text := find_get_selection_search_string(c.editor, .Single, opts.seed_from_non_empty_selection)
		if text != "" do changes.search_string = regex.escape_reg_exp_characters(text, context.temp_allocator) if c.state.is_regex else text
	case .Multiple:
		if !opts.update_search_scope {
			if text := find_get_selection_search_string(c.editor, .Multiple); text != "" do changes.search_string = text
		}
	}
	if (changes.search_string.? or_else "") == "" && opts.seed_from_global_clipboard {
		if text := find_controller_get_global_buffer_term(c); text != "" do changes.search_string = text
	}

	// Overwrite isReplaceRevealed
	if opts.force_reveal_replace || (changes.is_replace_revealed.? or_else false) do changes.is_replace_revealed = true
	else if base.js_value_is_falsy(platform.context_key_get(c.find_widget_visible)) do changes.is_replace_revealed = false

	if opts.update_search_scope {
		selections := eb.code_editor_get_selections(c.editor, context.temp_allocator)
		scopes := make([]ec.Range, len(selections), context.temp_allocator)
		has_text := false
		for selection, i in selections {
			scopes[i] = selection.range
			has_text ||= !ec.range_is_empty(selection.range)
		}
		if has_text do changes.search_scope = scopes
	}
	changes.loop = opts.loop
	find_state_change(&c.state, changes, false)
	if c.model != nil do return
	c.model = find_model_create(c.editor, &c.state)
	c.model.late_move_data = c
	c.model.on_late_move = on_late_move
}

// False: there is no search.
find_controller_move_to_next_match :: proc(c: ^Find_Controller) -> bool {
	if c.model == nil do return false
	find_model_move_to_next_match(c.model)
	return true
}

find_controller_move_to_prev_match :: proc(c: ^Find_Controller) -> bool {
	if c.model == nil do return false
	find_model_move_to_prev_match(c.model)
	return true
}

// 0-based.
find_controller_go_to_match :: proc(c: ^Find_Controller, index: int) -> bool {
	if c.model == nil do return false
	find_model_move_to_match(c.model, index)
	return true
}

find_controller_replace :: proc(c: ^Find_Controller) -> bool {
	if c.model == nil do return false
	find_model_replace(c.model)
	return true
}

find_controller_replace_all :: proc(c: ^Find_Controller) -> bool {
	if c.model == nil do return false
	if model := eb.code_editor_get_model(c.editor); model != nil && ec.text_model_is_too_large_for_heap_operation(model) {
		platform.notification_service_warn(c.editor.services.notification, "The file is too large to perform a replace all operation.")
		return false
	}
	find_model_replace_all(c.model)
	return true
}

find_controller_select_all_matches :: proc(c: ^Find_Controller) -> bool {
	if c.model == nil do return false
	find_model_select_all_matches(c.model)
	eb.code_editor_focus(c.editor)
	return true
}

@(private = "file")
uses_global_clipboard :: proc(c: ^Find_Controller) -> bool {
	model := eb.code_editor_get_model(c.editor)
	return options_of(c.editor).global_find_clipboard && model != nil && !ec.text_model_is_too_large_for_syncing(model) && c.editor.services.clipboard != nil
}

// The find text that the applications of macOS share. In the temporary allocator.
find_controller_get_global_buffer_term :: proc(c: ^Find_Controller) -> string16 {
	return platform.clipboard_service_read_find_text(c.editor.services.clipboard, context.temp_allocator) if uses_global_clipboard(c) else ""
}

find_controller_set_global_buffer_term :: proc(c: ^Find_Controller, text: string16) {
	if uses_global_clipboard(c) do platform.clipboard_service_write_find_text(c.editor.services.clipboard, text)
}

// ---------------------------------------------------------------------------------------------------------------------
// Next and previous match

@(private = "file")
seed_of :: proc(editor: ^eb.Code_Editor, is_wanted := true) -> Find_Seed {
	return .Single if is_wanted && options_of(editor).seed_search_string_from_selection != .Never else .None
}

@(private = "file")
Landing :: enum u8 {
	No,
	Yes,
	Later, // the search still runs, see on_late_move
}

@(private = "file")
landed_on_match :: proc(c: ^Find_Controller, previous: Maybe(ec.Selection), was_find_widget_visible: bool) -> bool {
	current, has_current := eb.code_editor_get_selection(c.editor).?
	if !has_current do return false
	if before, ok := previous.?; ok && before == current do return false
	eb.code_editor_push_undo_stop(c.editor)
	if options_of(c.editor).close_on_result && was_find_widget_visible && find_controller_is_find_input_focused(c) do find_controller_close_find_widget(c)
	return true
}

// Re-announce "no results" for screen readers on explicit navigation (#301126)
@(private = "file")
announce_no_results :: proc(c: ^Find_Controller, was_find_widget_visible: bool) {
	if !was_find_widget_visible || c.state.matches_count != 0 || len(c.state.search_string) == 0 do return
	ui.aria_alert(fmt.tprintf("%s found for '%s'", FIND_NO_RESULTS, base.utf16_to_string(c.state.search_string, context.temp_allocator)))
}

@(private = "file")
on_late_move :: proc(data: rawptr) {
	c := cast(^Find_Controller)data
	if !landed_on_match(c, c.late_selection, c.late_was_visible) do announce_no_results(c, c.late_was_visible)
}

@(private = "file")
match_find_action :: proc(editor: ^eb.Code_Editor, next: bool) {
	c := find_controller_get(editor)
	if c == nil do return
	run_match :: proc(c: ^Find_Controller, next, was_visible: bool) -> Landing {
		previous := eb.code_editor_get_selection(c.editor)
		is_late := c.model != nil && find_model_is_searching(c.model)
		result := find_controller_move_to_next_match(c) if next else find_controller_move_to_prev_match(c)
		if !result do return .No
		if is_late {
			c.late_selection, c.late_was_visible = previous, was_visible
			return .Later
		}
		return .Yes if landed_on_match(c, previous, was_visible) else .No
	}
	was_find_widget_visible := c.state.is_revealed
	if run_match(c, next, was_find_widget_visible) != .No do return
	find_controller_start(c, {
		seed_search_string_from_selection = seed_of(editor, len(c.state.search_string) == 0),
		seed_from_non_empty_selection     = options_of(editor).seed_search_string_from_selection == .Selection,
		seed_from_global_clipboard        = true,
		loop                              = options_of(editor).loop,
	})
	if run_match(c, next, was_find_widget_visible) == .No do announce_no_results(c, was_find_widget_visible)
}

@(private = "file")
selection_match_find_action :: proc(editor: ^eb.Code_Editor, move: proc(c: ^Find_Controller) -> bool) {
	c := find_controller_get(editor)
	if c == nil do return
	if text := find_get_selection_search_string(editor); text != "" do find_controller_set_search_string(c, text)
	if move(c) do return
	find_controller_start(c, {loop = options_of(editor).loop})
	move(c)
}

// ---------------------------------------------------------------------------------------------------------------------
// Go to match

@(private = "file")
Go_To_Match_Session :: struct {
	editor:      ^eb.Code_Editor,
	input_box:   ^pui.Input_Box,
	decorations: eb.Editor_Decorations_Collection,
	store:       base.Disposable_Store,
}

@(private = "file")
range_highlight_options, range_highlight_overview_options: ^ec.Model_Decoration_Options

@(private = "file")
go_to_match :: proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	c := find_controller_get(editor)
	if c == nil do return nil
	if c.state.matches_count < 1 {
		platform.notification_service_warn(services.notification, "No matches. Try searching for something else.")
		return nil
	}
	quick_inputs := platform.services_get(services, pui.Quick_Input_Service)
	if quick_inputs == nil do return nil
	s := new(Go_To_Match_Session, editing_heap())
	s.editor = editor
	s.store.items.allocator = editing_heap()
	s.decorations.editor = editor
	s.input_box = pui.input_box_create(quick_inputs)
	s.input_box.placeholder = fmt.tprintf("Type a number to go to a specific match (between 1 and %d)", c.state.matches_count)

	set_validation :: proc(s: ^Go_To_Match_Session, message: string) {
		s.input_box.validation_message = message
		s.input_box.severity = .Error if message != "" else .Ignore
		pui.quick_input_update(s.input_box)
	}
	to_match_index :: proc(c: ^Find_Controller, value: string) -> (index: int, ok: bool) {
		text := value
		for len(text) > 0 && (text[0] == ' ' || text[0] == '\t') do text = text[1:]
		is_negative := len(text) > 0 && text[0] == '-'
		if len(text) > 0 && (text[0] == '-' || text[0] == '+') do text = text[1:]
		number, digits := 0, 0
		for digits < len(text) && text[digits] >= '0' && text[digits] <= '9' {
			number = min(number * 10 + int(text[digits] - '0'), 1 << 40)
			digits += 1
		}
		if digits == 0 || number < 1 || number > c.state.matches_count do return
		return c.state.matches_count - number if is_negative else number - 1, true
	}
	validation_message :: proc(c: ^Find_Controller) -> string {
		return fmt.tprintf("Please type a number between 1 and %d", c.state.matches_count)
	}
	base.store_add(&s.store, base.subscribe(&s.input_box.on_did_change_value, s, proc(data: rawptr, value: string) {
		s := cast(^Go_To_Match_Session)data
		c := find_controller_get(s.editor)
		if c == nil do return
		index, ok := to_match_index(c, value)
		if !ok {
			set_validation(s, validation_message(c))
			eb.editor_decorations_collection_clear(&s.decorations)
			return
		}
		set_validation(s, "")
		find_controller_go_to_match(c, index)
		if match, has_match := c.state.current_match.?; has_match {
			eb.editor_decorations_collection_set(&s.decorations, {{match, range_highlight_options}, {match, range_highlight_overview_options}})
		}
	}))
	base.store_add(&s.store, base.subscribe(&s.input_box.on_did_accept, s, proc(data: rawptr, _: struct{}) {
		s := cast(^Go_To_Match_Session)data
		c := find_controller_get(s.editor)
		if c == nil do return
		if index, ok := to_match_index(c, s.input_box.value); ok {
			find_controller_go_to_match(c, index)
			pui.quick_input_hide(s.input_box)
		} else {
			set_validation(s, validation_message(c))
		}
	}))
	base.store_add(&s.store, base.subscribe(&editor.on_did_dispose, s, proc(data: rawptr, _: struct{}) {
		pui.quick_input_hide((cast(^Go_To_Match_Session)data).input_box)
	}))
	base.store_add(&s.store, base.subscribe(&s.input_box.on_did_hide, s, proc(data: rawptr, _: pui.Quick_Input_Hide_Reason) {
		s := cast(^Go_To_Match_Session)data
		base.store_destroy(&s.store)
		eb.code_editor_decorations_collection_destroy(&s.decorations)
		pui.quick_input_destroy(s.input_box)
		free(s, editing_heap())
	}))
	pui.quick_input_show(s.input_box)
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
find_args := [?]platform.Command_Argument{{name = "Open a new In-Editor Find Widget args"}}
@(private = "file")
find_args_metadata := platform.Command_Metadata {
	description = "Open a new In-Editor Find Widget.",
	args        = find_args[:],
}

@(private = "file")
start_find :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
	c := find_controller_get(editor)
	if c == nil do return
	options := options_of(editor)
	find_controller_start(c, {
		seed_search_string_from_selection = seed_of(editor),
		seed_from_non_empty_selection     = options.seed_search_string_from_selection == .Selection,
		seed_from_global_clipboard        = options.global_find_clipboard,
		should_focus                      = .Focus_Find_Input,
		loop                              = options.loop,
	})
	return true, nil
}

@(private = "file")
start_find_with_args :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	c := find_controller_get(editor)
	if c == nil do return nil
	text_of :: proc(args: base.Js_Value, key: string) -> Maybe(string16) {
		object := editing_args_object(args)
		if object == nil do return nil
		text, ok := base.js_object_get(object, key).(string)
		if !ok do return nil
		return base.string_to_utf16(text, context.temp_allocator)
	}
	search_string := text_of(args, "searchString")
	new_state: New_Find_Replace_State
	if editing_args_object(args) != nil {
		replace_string := text_of(args, "replaceString")
		new_state = {
			search_string       = search_string,
			replace_string      = replace_string,
			is_replace_revealed = replace_string != nil,
			is_regex            = editing_args_bool(args, "isRegex"),
			whole_word          = editing_args_bool(args, "matchWholeWord"),
			match_case          = editing_args_bool(args, "isCaseSensitive"),
			preserve_case       = editing_args_bool(args, "preserveCase"),
		}
	}
	find_controller_start(c, {
		seed_search_string_from_selection = seed_of(editor, search_string == nil && len(c.state.search_string) == 0),
		seed_from_non_empty_selection     = options_of(editor).seed_search_string_from_selection == .Selection,
		seed_from_global_clipboard        = search_string == nil,
		should_focus                      = .Focus_Find_Input,
		update_search_scope               = editing_args_bool(args, "findInSelection").? or_else false,
		loop                              = options_of(editor).loop,
	}, new_state)
	find_controller_set_global_buffer_term(c, c.state.search_string)
	return nil
}

@(private = "file")
start_find_with_selection :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	c := find_controller_get(editor)
	if c == nil do return nil
	find_controller_start(c, {seed_search_string_from_selection = .Multiple, loop = options_of(editor).loop})
	find_controller_set_global_buffer_term(c, c.state.search_string)
	return nil
}

@(private = "file")
start_find_replace :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
	selection, ok := eb.code_editor_get_selection(editor).?
	if !editing_has_model(editor) || !ok || eb.code_editor_get_options(editor).read_only do return
	c := find_controller_get(editor)
	if c == nil do return
	options := options_of(editor)
	find_input_focused := find_controller_is_find_input_focused(c)
	// we only seed search string from selection when the current selection is single line and not empty,
	// + the find input is not focused
	should_seed := !ec.range_is_empty(selection.range) && selection.start_line_number == selection.end_line_number &&
		options.seed_search_string_from_selection != .Never && !find_input_focused
	// if the existing search string in find widget is empty and we don't seed search string from selection, it means the Find Input
	// is still empty, so we should focus the Find Input instead of Replace Input.
	find_controller_start(c, {
		force_reveal_replace              = true,
		seed_search_string_from_selection = .Single if should_seed else .None,
		seed_from_non_empty_selection     = options.seed_search_string_from_selection == .Selection,
		seed_from_global_clipboard        = options.seed_search_string_from_selection != .Never,
		should_focus                      = .Focus_Replace_Input if find_input_focused || should_seed else .Focus_Find_Input,
		loop                              = options.loop,
	})
	return true, nil
}

register_find :: proc() {
	find_widget_register()
	platform.register_raw_context_keys(&CONTEXT_FIND_WIDGET_VISIBLE, &CONTEXT_FIND_INPUT_FOCUSED, &CONTEXT_REPLACE_INPUT_FOCUSED, &CONTEXT_FIND_WIDGET_FOCUSED)
	range_highlight_options = ec.model_decoration_options_register({
		description   = "find-match-quick-access-range-highlight",
		class_name    = "rangeHighlight",
		is_whole_line = true,
	})
	range_highlight_overview_options = ec.model_decoration_options_register({
		description    = "find-match-quick-access-range-highlight-overview",
		overview_ruler = &ec.Model_Decoration_Overview_Ruler_Options {
			color    = platform.theme_color_from_id(ec.OVERVIEW_RULER_RANGE_HIGHLIGHT),
			position = .Full,
		},
	})
	find_args[0].schema = eb.command_argument_schema_create(`{"properties": {
		"searchString": {"type": "string"},
		"replaceString": {"type": "string"},
		"isRegex": {"type": "boolean"},
		"matchWholeWord": {"type": "boolean"},
		"isCaseSensitive": {"type": "boolean"},
		"preserveCase": {"type": "boolean"},
		"findInSelection": {"type": "boolean"}
	}}`)

	focus := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_FOCUS)
	is_visible := platform.raw_context_key_expr(CONTEXT_FIND_WIDGET_VISIBLE)
	in_find_input := platform.context_key_expr_and(focus, platform.raw_context_key_expr(CONTEXT_FIND_INPUT_FOCUSED))
	in_replace_input := platform.context_key_expr_and(focus, platform.raw_context_key_expr(CONTEXT_REPLACE_INPUT_FOCUSED))
	focus_or_open := platform.context_key_expr_or(focus, platform.context_key_expr_has("editorIsOpen"))

	// eager because it uses `save_view_state`/`restore_view_state`
	eb.register_editor_contribution(FIND_CONTROLLER_ID, create, .Eager)

	find := eb.register_multi_editor_action({
		id           = FIND_START_ACTION_ID,
		label        = "Find",
		precondition = focus_or_open,
		kb_opts      = {{primary = editing_key({.Ctrl_Cmd}, .Key_F), weight = EDITING_WEIGHT}},
		menu_opts    = {{menu_id = platform.MENU_MENUBAR_EDIT_MENU, group = "3_find", title = "Find", mnemonic_title = "&&Find", order = 1}},
	})
	eb.multi_editor_action_add_implementation(find, 0, nil, start_find)
	eb.register_editor_action({id = FIND_START_WITH_ARGS_ID, label = "Find with Arguments", metadata = &find_args_metadata}, nil, start_find_with_args)
	eb.register_editor_action({
		id      = FIND_START_WITH_SELECTION_ID,
		label   = "Find with Selection",
		kb_opts = {{mac = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd}, .Key_E)}, weight = EDITING_WEIGHT}},
	}, nil, start_find_with_selection)

	next := eb.register_multi_editor_action({
		id      = FIND_NEXT_MATCH_ID,
		label   = "Find Next",
		kb_opts = {
			{
				kb_expr = focus,
				primary = editing_key({}, .F3),
				mac     = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd}, .Key_G), secondary = {editing_key({}, .F3)}},
				weight  = EDITING_WEIGHT,
			},
			{kb_expr = in_find_input, primary = editing_key({}, .Enter), weight = EDITING_WEIGHT},
		},
	})
	eb.multi_editor_action_add_implementation(next, 0, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> (bool, ^base.Promise(struct{})) {
		match_find_action(editor, true)
		return true, nil
	})
	previous := eb.register_multi_editor_action({
		id      = FIND_PREVIOUS_MATCH_ID,
		label   = "Find Previous",
		kb_opts = {
			{
				kb_expr = focus,
				primary = editing_key({.Shift}, .F3),
				mac     = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd, .Shift}, .Key_G), secondary = {editing_key({.Shift}, .F3)}},
				weight  = EDITING_WEIGHT,
			},
			{kb_expr = in_find_input, primary = editing_key({.Shift}, .Enter), weight = EDITING_WEIGHT},
		},
	})
	eb.multi_editor_action_add_implementation(previous, 0, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> (bool, ^base.Promise(struct{})) {
		match_find_action(editor, false)
		return true, nil
	})
	eb.register_editor_action({id = FIND_GO_TO_MATCH_ID, label = "Go to Match...", precondition = is_visible}, nil, go_to_match)
	eb.register_editor_action({
		id      = FIND_NEXT_SELECTION_MATCH_ID,
		label   = "Find Next Selection",
		kb_opts = {{kb_expr = focus, primary = editing_key({.Ctrl_Cmd}, .F3), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		selection_match_find_action(editor, find_controller_move_to_next_match)
		return nil
	})
	eb.register_editor_action({
		id      = FIND_PREVIOUS_SELECTION_MATCH_ID,
		label   = "Find Previous Selection",
		kb_opts = {{kb_expr = focus, primary = editing_key({.Ctrl_Cmd, .Shift}, .F3), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		selection_match_find_action(editor, find_controller_move_to_prev_match)
		return nil
	})
	replace := eb.register_multi_editor_action({
		id           = FIND_START_REPLACE_ID,
		label        = "Replace",
		precondition = focus_or_open,
		kb_opts      = {{
			primary = editing_key({.Ctrl_Cmd}, .Key_H),
			mac     = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd, .Alt}, .Key_F)},
			weight  = EDITING_WEIGHT,
		}},
		menu_opts    = {{menu_id = platform.MENU_MENUBAR_EDIT_MENU, group = "3_find", title = "Replace", mnemonic_title = "&&Replace", order = 2}},
	})
	eb.multi_editor_action_add_implementation(replace, 0, nil, start_find_replace)

	WEIGHT :: EDITING_WEIGHT + 5
	command :: proc(id: string, precondition: ^platform.Context_Key_Expression, handler: proc(c: ^Find_Controller), kb_opts: []eb.Command_Keybinding_Options) {
		eb.register_editor_command({id = id, precondition = precondition, kb_opts = kb_opts}, rawptr(handler), proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
			if c := find_controller_get(editor); c != nil do (transmute(proc(c: ^Find_Controller))data)(c)
			return nil
		})
	}
	toggle_keys :: proc(focus: ^platform.Context_Key_Expression, code: base.Key_Code) -> eb.Command_Keybinding_Options {
		return {
			kb_expr = focus,
			primary = editing_key({.Alt}, code),
			mac     = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd, .Alt}, code)},
			weight  = WEIGHT,
		}
	}
	command(FIND_CLOSE_WIDGET_ID, is_visible, find_controller_close_find_widget, {
		{kb_expr = focus, primary = editing_key({}, .Escape), secondary = {editing_key({.Shift}, .Escape)}, weight = WEIGHT},
	})
	command(FIND_TOGGLE_CASE_SENSITIVE_ID, nil, find_controller_toggle_case_sensitive, {toggle_keys(focus, .Key_C)})
	command(FIND_TOGGLE_WHOLE_WORD_ID, nil, find_controller_toggle_whole_words, {toggle_keys(focus, .Key_W)})
	command(FIND_TOGGLE_REGEX_ID, nil, find_controller_toggle_regex, {toggle_keys(focus, .Key_R)})
	command(FIND_TOGGLE_SEARCH_SCOPE_ID, nil, find_controller_toggle_search_scope, {toggle_keys(focus, .Key_L)})
	command(FIND_TOGGLE_PRESERVE_CASE_ID, nil, find_controller_toggle_preserve_case, {toggle_keys(focus, .Key_P)})
	command(FIND_REPLACE_ONE_ID, is_visible, proc(c: ^Find_Controller) {find_controller_replace(c)}, {
		{kb_expr = focus, primary = editing_key({.Ctrl_Cmd, .Shift}, .Digit1), weight = WEIGHT},
		{kb_expr = in_replace_input, primary = editing_key({}, .Enter), weight = WEIGHT},
	})
	command(FIND_REPLACE_ALL_ID, is_visible, proc(c: ^Find_Controller) {find_controller_replace_all(c)}, {
		{kb_expr = focus, primary = editing_key({.Ctrl_Cmd, .Alt}, .Enter), weight = WEIGHT},
		{kb_expr = in_replace_input, mac = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd}, .Enter)}, weight = WEIGHT},
	})
	command(FIND_SELECT_ALL_MATCHES_ID, is_visible, proc(c: ^Find_Controller) {find_controller_select_all_matches(c)}, {
		{kb_expr = focus, primary = editing_key({.Alt}, .Enter), weight = WEIGHT},
	})
}
