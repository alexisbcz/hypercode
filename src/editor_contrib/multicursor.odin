// Ported from vscode/src/vs/editor/contrib/multicursor/browser/multicursor.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

MULTI_CURSOR_CONTROLLER_ID :: "editor.contrib.multiCursorController"
SELECTION_HIGHLIGHTER_ID :: "editor.contrib.selectionHighlighter"

@(private = "file")
announce_cursor_change :: proc(previous, present: []ec.Cursor_State) {
	b := strings.builder_make(context.temp_allocator)
	count := 0
	for state in present {
		is_known := false
		for old in previous do if ec.cursor_state_equals(old, state) {
			is_known = true
			break
		}
		if is_known do continue
		if count > 0 do strings.write_string(&b, ", ")
		fmt.sbprintf(&b, "line %d column %d", state.view_state.position.line_number, state.view_state.position.column)
		count += 1
	}
	if count == 1 do ui.aria_status(fmt.tprintf("Cursor added: %s", strings.to_string(b)))
	else if count > 1 do ui.aria_status(fmt.tprintf("Cursors added: %s", strings.to_string(b)))
}

// {source?: string, logicalLine?: boolean}
@(private = "file")
insert_cursor :: proc(editor: ^eb.Code_Editor, args: base.Js_Value, is_up: bool) {
	vm := eb.code_editor_get_view_model(editor)
	if vm == nil || vm.cursor_config.read_only do return
	use_logical_line := editing_args_bool(args, "logicalLine").? or_else true
	source := editing_args_string(args, "source")
	ec.text_model_push_stack_element(eb.code_editor_get_model(editor))
	previous := ec.view_model_get_cursor_states(vm, context.temp_allocator)
	if is_up {
		ec.view_model_set_cursor_states(vm, source, .Explicit, ec.cursor_move_commands_add_cursor_up(vm, previous, use_logical_line, context.temp_allocator))
		ec.view_model_reveal_top_most_cursor(vm, source)
	} else {
		ec.view_model_set_cursor_states(vm, source, .Explicit, ec.cursor_move_commands_add_cursor_down(vm, previous, use_logical_line, context.temp_allocator))
		ec.view_model_reveal_bottom_most_cursor(vm, source)
	}
	announce_cursor_change(previous, ec.view_model_get_cursor_states(vm, context.temp_allocator))
}

@(private = "file")
set_selections_and_announce :: proc(editor: ^eb.Code_Editor, selections: []ec.Selection) {
	vm := eb.code_editor_get_view_model(editor)
	previous := ec.view_model_get_cursor_states(vm, context.temp_allocator)
	if len(selections) > 0 do eb.code_editor_set_selections(editor, selections)
	vm = eb.code_editor_get_view_model(editor)
	if vm != nil do announce_cursor_change(previous, ec.view_model_get_cursor_states(vm, context.temp_allocator))
}

@(private = "file")
insert_cursor_at_end_of_each_line_selected :: proc(editor: ^eb.Code_Editor) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return
	result := make([dynamic]ec.Selection, context.temp_allocator)
	for s in eb.code_editor_get_selections(editor, context.temp_allocator) {
		if ec.range_is_empty(s.range) do continue
		for line in s.start_line_number ..< s.end_line_number {
			column := ec.text_model_get_line_max_column(model, line)
			append(&result, ec.selection_create(line, column, line, column))
		}
		if s.end_column > 1 do append(&result, ec.selection_create(s.end_line_number, s.end_column, s.end_line_number, s.end_column))
	}
	set_selections_and_announce(editor, result[:])
}

@(private = "file")
add_cursors_to_edge :: proc(editor: ^eb.Code_Editor, is_bottom: bool) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return
	first := eb.code_editor_get_selections(editor, context.temp_allocator)[0]
	last := ec.text_model_get_line_count(model) if is_bottom else 1
	count := abs(last - first.start_line_number) + 1
	result := make([]ec.Selection, count, context.temp_allocator)
	for &s, i in result {
		line := first.start_line_number + (i if is_bottom else -i)
		s = ec.selection_create(line, first.start_column, line, first.end_column)
	}
	set_selections_and_announce(editor, result)
}

// The next cursor, or the previous one, becomes the primary cursor.
@(private = "file")
focus_cursor :: proc(editor: ^eb.Code_Editor, args: base.Js_Value, is_next: bool) {
	vm := eb.code_editor_get_view_model(editor)
	if vm == nil || vm.cursor_config.read_only do return
	source := editing_args_string(args, "source")
	ec.text_model_push_stack_element(eb.code_editor_get_model(editor))
	previous := ec.view_model_get_cursor_states(vm, context.temp_allocator)
	if len(previous) == 0 do return
	if is_next do slice.rotate_left(previous, 1)
	else do slice.rotate_right(previous, 1)
	states := make([]ec.Partial_Cursor_State, len(previous), context.temp_allocator)
	for state, i in previous do states[i] = {state.model_state, state.view_state}
	ec.view_model_set_cursor_states(vm, source, .Explicit, states)
	ec.view_model_reveal_primary_cursor(vm, source, true)
	announce_cursor_change(previous, ec.view_model_get_cursor_states(vm, context.temp_allocator))
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Session :: struct {
	is_disconnected_from_find_controller: bool,
	uses_find_options:                    bool,
	search_text:                          string16,
	whole_word:                           bool,
	match_case:                           bool,
	current_match:                        Maybe(ec.Selection),
}

// Find widget owns entirely what we search for if:
//  - focus is not in the editor (i.e. it is in the find widget)
//  - and the search widget is visible
//  - and the search string is non-empty
@(private = "file")
is_find_widget_search :: proc(find: ^Find_Controller) -> bool {
	return !eb.code_editor_has_text_focus(find.editor) && find.state.is_revealed && len(find.state.search_string) > 0
}

@(private = "file")
selection_search_options :: proc(find: ^Find_Controller) -> (whole_word, match_case, uses_find_options: bool) {
	mode := eb.code_editor_get_options(find.editor).selected_text_match_mode
	if mode == .Find_Options do return find.state.whole_word, find.state.match_case, true
	return false, mode == .Case_Sensitive, false
}

// The search text is in the temporary allocator or borrowed from the find state.
@(private = "file")
session_create :: proc(find: ^Find_Controller) -> (session: Session, ok: bool) {
	editor := find.editor
	model := eb.code_editor_get_model(editor)
	if model == nil do return
	if is_find_widget_search(find) {
		// Find widget owns what is searched for
		return {uses_find_options = true, search_text = find.state.search_string, whole_word = find.state.whole_word, match_case = find.state.match_case}, true
	}
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	s := selections[0]
	if len(selections) == 1 && ec.range_is_empty(s.range) {
		session = {is_disconnected_from_find_controller = true, whole_word = true, match_case = true, uses_find_options = true}
	} else {
		session.whole_word, session.match_case, session.uses_find_options = selection_search_options(find)
	}
	// Selection owns what is searched for
	if ec.range_is_empty(s.range) {
		// selection is empty => expand to current word
		word := eb.code_editor_get_configured_word_at_position(editor, ec.range_get_start_position(s.range), context.temp_allocator).? or_return
		session.search_text = word.word
		session.current_match = ec.selection_create(s.start_line_number, word.start_column, s.start_line_number, word.end_column)
	} else {
		session.search_text = ec.text_model_get_value_in_range(model, s.range, .LF, context.temp_allocator)
	}
	return session, true
}

@(private = "file")
Multi_Cursor_Controller :: struct {
	editor:                  ^eb.Code_Editor,
	ignore_selection_change: bool,
	session:                 Session, // owns its search text; see has_session
	has_session:             bool,
	session_store:           base.Disposable_Store,
}

@(private = "file")
multi_cursor_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Multi_Cursor_Controller {
	return cast(^Multi_Cursor_Controller)eb.code_editor_get_contribution(editor, MULTI_CURSOR_CONTROLLER_ID)
}

@(private = "file")
create_controller :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Multi_Cursor_Controller, editing_heap())
	c.editor = editor
	c.session_store.items.allocator = editing_heap()
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Multi_Cursor_Controller)data
		base.store_destroy(&c.session_store) // the find controller, with the state that the session changed, may be gone
		if c.has_session do delete(c.session.search_text, editing_heap())
		free(c, editing_heap())
	}}
}

@(private = "file")
begin_session_if_needed :: proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller) {
	if c.has_session do return
	session, ok := session_create(find)
	if !ok do return
	session.search_text = string16(slice.clone(transmute([]u16)session.search_text, editing_heap()))
	c.session, c.has_session = session, true

	new_state := New_Find_Replace_State{search_string = session.search_text}
	if session.is_disconnected_from_find_controller {
		new_state.whole_word_override = .True
		new_state.match_case_override = .True
		new_state.is_regex_override = .False
	}
	find_state_change(&find.state, new_state, false)

	base.store_add(&c.session_store, base.subscribe(&c.editor.on_did_change_cursor_selection, c, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {
		c := cast(^Multi_Cursor_Controller)data
		if !c.ignore_selection_change do end_session(c)
	}))
	end_on_focus_change :: proc(data: rawptr, _: struct{}) {end_session(cast(^Multi_Cursor_Controller)data)}
	base.store_add(&c.session_store, base.subscribe(eb.code_editor_on_did_blur_editor_text(c.editor), c, end_on_focus_change))
	if eb.code_editor_get_options(c.editor).selected_text_match_mode != .Find_Options {
		base.store_add(&c.session_store, base.subscribe(eb.code_editor_on_did_focus_editor_text(c.editor), c, end_on_focus_change))
	}
	base.store_add(&c.session_store, base.subscribe(&c.editor.on_did_change_configuration, c, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Selected_Text_Match_Mode] do end_session(cast(^Multi_Cursor_Controller)data)
	}))
	base.store_add(&c.session_store, base.subscribe(&find.state.on_find_replace_state_change, c, proc(data: rawptr, e: Find_Replace_State_Changed_Event) {
		c := cast(^Multi_Cursor_Controller)data
		if c.session.uses_find_options && e.changed & {.Match_Case, .Whole_Word} != {} do end_session(c)
	}))
}

@(private = "file")
end_session :: proc(c: ^Multi_Cursor_Controller) {
	if !c.has_session do return
	c.has_session = false
	base.store_clear(&c.session_store)
	session := c.session
	c.session = {}
	delete(session.search_text, editing_heap())
	if session.is_disconnected_from_find_controller {
		if find := find_controller_get(c.editor); find != nil do find_state_change(&find.state, {}, false) // without overrides
	}
}

@(private = "file")
set_selections :: proc(c: ^Multi_Cursor_Controller, selections: []ec.Selection) {
	c.ignore_selection_change = true
	eb.code_editor_set_selections(c.editor, selections)
	c.ignore_selection_change = false
}

@(private = "file")
session_word_separators :: proc(c: ^Multi_Cursor_Controller) -> string {
	return eb.code_editor_get_options(c.editor).word_separators if c.session.whole_word else ""
}

@(private = "file")
get_match :: proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller, is_next: bool) -> (selection: ec.Selection, ok: bool) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return
	if match, is_word := c.session.current_match.?; is_word {
		c.session.current_match = nil
		return match, true
	}
	if c.session.uses_find_options do find_controller_highlight_find_options(find)
	last := slice.last(eb.code_editor_get_selections(c.editor, context.temp_allocator))
	match: ec.Find_Match
	if is_next {
		match = ec.text_model_find_next_match(
			model, c.session.search_text, ec.range_get_end_position(last.range), false, c.session.match_case, session_word_separators(c), false, context.temp_allocator,
		) or_return
	} else {
		match = ec.text_model_find_previous_match(
			model, c.session.search_text, ec.range_get_start_position(last.range), false, c.session.match_case, session_word_separators(c), false, context.temp_allocator,
		) or_return
	}
	return ec.selection_from_range(match.range, .LTR), true
}

@(private = "file")
Step :: enum u8 {
	Add_Next,
	Add_Previous,
	Move_Next,
	Move_Previous,
}

@(private = "file")
run_step :: proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller, step: Step) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return
	if step == .Add_Next && !c.has_session {
		// If there are multiple cursors, handle the case where they do not all select the same text.
		selections := eb.code_editor_get_selections(c.editor, context.temp_allocator)
		if len(selections) > 1 {
			match_case := find.state.match_case
			if !is_find_widget_search(find) do _, match_case, _ = selection_search_options(find)
			if !contain_same_text(model, selections, match_case) {
				for &s in selections {
					if !ec.range_is_empty(s.range) do continue
					word, ok := eb.code_editor_get_configured_word_at_position(c.editor, ec.range_get_start_position(s.range), context.temp_allocator).?
					if ok do s = ec.selection_create(s.start_line_number, word.start_column, s.start_line_number, word.end_column)
				}
				eb.code_editor_set_selections(c.editor, selections)
				return
			}
		}
	}
	begin_session_if_needed(c, find)
	if !c.has_session do return
	match, ok := get_match(c, find, step == .Add_Next || step == .Move_Next)
	if !ok do return
	selections := slice.clone_to_dynamic(eb.code_editor_get_selections(c.editor, context.temp_allocator), context.temp_allocator)
	if step == .Move_Next || step == .Move_Previous do pop(&selections)
	append(&selections, match)
	set_selections(c, selections[:])
	eb.code_editor_reveal_range_in_center_if_outside_viewport(c.editor, match.range, .Smooth)
}

@(private = "file")
select_all :: proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return
	state := &find.state
	// Special case: find widget owns entirely what we search for if:
	// - focus is not in the editor (i.e. it is in the find widget)
	// - and the search widget is visible
	// - and the search string is non-empty
	// - and we're searching for a regex
	allow_find_regex := eb.code_editor_get_options(c.editor).selected_text_match_mode == .Find_Options || !eb.code_editor_has_text_focus(c.editor)
	request: Find_Request
	if allow_find_regex && state.is_revealed && len(state.search_string) > 0 && state.is_regex {
		request = {
			search_string   = state.search_string,
			is_regex        = true,
			match_case      = state.match_case,
			word_separators = eb.code_editor_get_options(c.editor).word_separators if state.whole_word else "",
			scopes          = state.search_scope,
		}
	} else {
		begin_session_if_needed(c, find)
		if !c.has_session do return
		if c.session.uses_find_options do find_controller_highlight_find_options(find)
		if !c.has_session do return
		request = {
			search_string   = c.session.search_text,
			match_case      = c.session.match_case,
			word_separators = session_word_separators(c),
			scopes          = state.search_scope,
		}
	}
	result := find_search(model, request)
	defer find_result_destroy(result)
	if result.problem != .None {
		find_state_set_progress(state, false, result.problem) // the find widget tells why
		return
	}
	if len(result.matches) == 0 do return
	selections := make([]ec.Selection, len(result.matches), context.temp_allocator)
	for match, i in result.matches do selections[i] = ec.selection_from_range(match.range, .LTR)
	// Have the primary cursor remain the one where the action was invoked
	if present, ok := eb.code_editor_get_selection(c.editor).?; ok {
		for match, i in result.matches {
			if _, touches := ec.range_intersect_ranges(match.range, present.range); !touches do continue
			selections[0], selections[i] = selections[i], selections[0]
			break
		}
	}
	set_selections(c, selections)
}

// Replaces the selections without ending the session of "add selection to next find match".
@(private)
multi_cursor_select_all_using_selections :: proc(editor: ^eb.Code_Editor, selections: []ec.Selection) {
	if c := multi_cursor_controller_get(editor); c != nil && len(selections) > 0 do set_selections(c, selections)
}

@(private = "file")
contain_same_text :: proc(model: ^ec.Text_Model, selections: []ec.Selection, match_case: bool) -> bool {
	text_of :: proc(model: ^ec.Text_Model, range: ec.Range, match_case: bool) -> string16 {
		text := ec.text_model_get_value_in_range(model, range, allocator = context.temp_allocator)
		return text if match_case else base.text_to_lower_case(text, context.temp_allocator)
	}
	first := text_of(model, selections[0].range, match_case)
	for s in selections[1:] {
		if ec.range_is_empty(s.range) || text_of(model, s.range, match_case) != first do return false
	}
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// Highlights the other occurrences of the selected text.

@(private = "file")
Highlighter_State :: struct {
	model:            ^ec.Text_Model, // borrowed, only compared
	search_text:      string16, // owned
	match_case:       bool,
	word_separators:  string, // owned
	model_version_id: int,
	matches:          []ec.Range, // owned; see has_matches
	has_matches:      bool,
}

@(private = "file")
Selection_Highlighter :: struct {
	editor:      ^eb.Code_Editor,
	decorations: eb.Editor_Decorations_Collection,
	update_soon: base.Run_Once_Scheduler,
	state:       Highlighter_State,
	has_state:   bool,
	store:       base.Disposable_Store,
}

@(private = "file")
selection_highlight_options, selection_highlight_options_no_overview: ^ec.Model_Decoration_Options

@(private = "file")
create_highlighter :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	h := new(Selection_Highlighter, editing_heap())
	h.editor = editor
	h.decorations.editor = editor
	h.store.items.allocator = editing_heap()
	base.run_once_scheduler_init(&h.update_soon, h, proc(data: rawptr) {highlighter_update(cast(^Selection_Highlighter)data)}, 300)
	base.store_add(&h.store, base.subscribe(&editor.on_did_change_configuration, h, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Selected_Text_Match_Mode] do base.run_once_scheduler_schedule(&(cast(^Selection_Highlighter)data).update_soon, 0)
	}))
	base.store_add(&h.store, base.subscribe(&editor.on_did_change_cursor_selection, h, proc(data: rawptr, e: ec.Cursor_Selection_Changed_Event) {
		h := cast(^Selection_Highlighter)data
		if !eb.code_editor_get_options(h.editor).selection_highlight do return
		if !ec.range_is_empty(e.selection.range) {
			highlighter_update(h)
			return
		}
		highlighter_clear(h) // no longer valid
		if e.reason == .Explicit do base.run_once_scheduler_schedule(&h.update_soon)
	}))
	base.store_add(&h.store, base.subscribe(&editor.on_did_change_model, h, proc(data: rawptr, _: ec.Model_Changed_Event) {
		highlighter_clear(cast(^Selection_Highlighter)data)
	}))
	base.store_add(&h.store, base.subscribe(&editor.on_did_change_model_content, h, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		h := cast(^Selection_Highlighter)data
		if eb.code_editor_get_options(h.editor).selection_highlight do base.run_once_scheduler_schedule(&h.update_soon)
	}))
	if find := find_controller_get(editor); find != nil {
		base.store_add(&h.store, base.subscribe(&find.state.on_find_replace_state_change, h, proc(data: rawptr, _: Find_Replace_State_Changed_Event) {
			highlighter_update(cast(^Selection_Highlighter)data)
		}))
	}
	base.run_once_scheduler_schedule(&h.update_soon)
	return {data = h, dispose = proc(data: rawptr) {
		h := cast(^Selection_Highlighter)data
		base.store_destroy(&h.store)
		base.run_once_scheduler_destroy(&h.update_soon)
		highlighter_clear(h)
		eb.code_editor_decorations_collection_destroy(&h.decorations)
		free(h, editing_heap())
	}}
}

@(private = "file")
state_free :: proc(s: ^Highlighter_State) {
	delete(s.search_text, editing_heap())
	delete(s.word_separators, editing_heap())
	delete(s.matches, editing_heap())
	s^ = {}
}

@(private = "file")
highlighter_clear :: proc(h: ^Selection_Highlighter) {
	if h.has_state do state_free(&h.state)
	h.has_state = false
	eb.editor_decorations_collection_clear(&h.decorations)
}

// What to search for. Borrowed or in the temporary allocator.
@(private = "file")
highlighter_wanted_state :: proc(h: ^Selection_Highlighter) -> (state: Highlighter_State, ok: bool) {
	editor := h.editor
	options := eb.code_editor_get_options(editor)
	model := eb.code_editor_get_model(editor)
	if !options.selection_highlight || model == nil do return
	// multiline forbidden for perf reasons
	selection := eb.code_editor_get_selection(editor).? or_return
	if !options.selection_highlight_multiline && selection.start_line_number != selection.end_line_number do return
	multi := multi_cursor_controller_get(editor)
	find := find_controller_get(editor)
	if multi == nil || find == nil do return
	session := multi.session
	if !multi.has_session {
		selections := eb.code_editor_get_selections(editor, context.temp_allocator)
		if len(selections) > 1 && !contain_same_text(model, selections, find.state.match_case) do return
		session = session_create(find) or_return
	}
	// This is an empty selection
	// Do not interfere with semantic word highlighting in the no selection case
	if session.current_match != nil do return
	is_whitespace := len(session.search_text) > 0
	for unit in transmute([]u16)session.search_text do is_whitespace &&= unit == ' ' || unit == '\t'
	if is_whitespace do return
	// very long selection
	if options.selection_highlight_max_length > 0 && len(session.search_text) > options.selection_highlight_max_length do return

	// Return early if the find widget shows the exact same matches
	if find.state.is_revealed && session.match_case == find.state.match_case && session.whole_word == find.state.whole_word && !find.state.is_regex {
		is_same := session.search_text == find.state.search_string
		if !find.state.match_case {
			is_same = base.text_to_lower_case(session.search_text, context.temp_allocator) == base.text_to_lower_case(find.state.search_string, context.temp_allocator)
		}
		if is_same do return
	}
	return {
		model            = model,
		search_text      = session.search_text,
		match_case       = session.match_case,
		word_separators  = options.word_separators if session.whole_word else "",
		model_version_id = ec.text_model_get_version_id(model),
	}, true
}

@(private = "file")
highlighter_update :: proc(h: ^Selection_Highlighter) {
	wanted, ok := highlighter_wanted_state(h)
	if !ok {
		highlighter_clear(h)
		return
	}
	s := &h.state
	is_same := h.has_state && s.model == wanted.model && s.search_text == wanted.search_text && s.match_case == wanted.match_case &&
		s.word_separators == wanted.word_separators && s.model_version_id == wanted.model_version_id
	if !is_same {
		wanted.search_text = string16(slice.clone(transmute([]u16)wanted.search_text, editing_heap()))
		wanted.word_separators = strings.clone(wanted.word_separators, editing_heap())
		if h.has_state do state_free(s)
		s^ = wanted
		h.has_state = true
	}
	// the file is too large, so searching word under cursor in the whole document would be blocking the UI.
	if ec.text_model_is_too_large_for_tokenization(s.model) do return
	if !s.has_matches {
		found := ec.text_model_find_matches(s.model, s.search_text, nil, false, s.match_case, s.word_separators, false, allocator = context.temp_allocator)
		s.matches = make([]ec.Range, len(found), editing_heap()) // sorted already
		for match, i in found do s.matches[i] = match.range
		s.has_matches = true
	}

	selections := eb.code_editor_get_selections(h.editor, context.temp_allocator)
	slice.stable_sort_by(selections, proc(a, b: ec.Selection) -> bool {return ec.range_compare_ranges_using_starts(a.range, b.range) < 0})
	features := platform.services_get(h.editor.services, ec.Language_Features_Service)
	has_semantic_highlights := features != nil && ec.language_feature_registry_has(&features.document_highlight_provider, s.model) &&
		eb.code_editor_get_options(h.editor).occurrences_highlight != .Off
	options := selection_highlight_options_no_overview if has_semantic_highlights else selection_highlight_options
	// do not overlap with selection (issue #64 and #512)
	decorations := make([dynamic]ec.Model_Delta_Decoration, 0, len(s.matches), context.temp_allocator)
	j := 0
	for i := 0; i < len(s.matches); {
		match := s.matches[i]
		if j >= len(selections) {
			// finished all editor selections
			append(&decorations, ec.Model_Delta_Decoration{match, options})
			i += 1
			continue
		}
		order := ec.range_compare_ranges_using_starts(match, selections[j].range)
		switch {
		case order < 0: // match is before sel
			if ec.range_is_empty(selections[j].range) || !ec.range_are_intersecting(match, selections[j].range) {
				append(&decorations, ec.Model_Delta_Decoration{match, options})
			}
			i += 1
		case order > 0: j += 1 // sel is before match
		case: // sel is equal to match
			i += 1
			j += 1
		}
	}
	eb.editor_decorations_collection_set(&h.decorations, decorations[:])
}

// ---------------------------------------------------------------------------------------------------------------------

// `data` is the procedure that does the work.
@(private = "file")
Controller_Action :: proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller)

@(private = "file")
run_controller_action :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	c, find, vm := multi_cursor_controller_get(editor), find_controller_get(editor), eb.code_editor_get_view_model(editor)
	if c == nil || find == nil || vm == nil do return nil
	previous := ec.view_model_get_cursor_states(vm, context.temp_allocator)
	(transmute(Controller_Action)data)(c, find)
	vm = eb.code_editor_get_view_model(editor)
	if vm != nil do announce_cursor_change(previous, ec.view_model_get_cursor_states(vm, context.temp_allocator))
	return nil
}


@(private = "file")
focus_next_metadata := platform.Command_Metadata{description = "Focuses the next cursor"}
@(private = "file")
focus_previous_metadata := platform.Command_Metadata{description = "Focuses the previous cursor"}

register_multicursor :: proc() {
	selection_highlight_options = ec.model_decoration_options_register({
		description    = "selection-highlight-overview",
		stickiness     = .Never_Grows_When_Typing_At_Edges,
		class_name     = "selectionHighlight",
		overview_ruler = &ec.Model_Decoration_Overview_Ruler_Options {
			color    = platform.theme_color_from_id(platform.OVERVIEW_RULER_SELECTION_HIGHLIGHT_FOREGROUND),
			position = .Center,
		},
		minimap        = &ec.Model_Decoration_Minimap_Options {
			color    = platform.theme_color_from_id(platform.MINIMAP_SELECTION_OCCURRENCE_HIGHLIGHT),
			position = .Inline,
		},
	})
	selection_highlight_options_no_overview = ec.model_decoration_options_register({
		description = "selection-highlight",
		stickiness  = .Never_Grows_When_Typing_At_Edges,
		class_name  = "selectionHighlight",
	})
	eb.register_editor_contribution(MULTI_CURSOR_CONTROLLER_ID, create_controller, .Lazy)
	eb.register_editor_contribution(SELECTION_HIGHLIGHTER_ID, create_highlighter, .After_First_Render)

	focus := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_FOCUS)
	text_focus := editing_editor_text_focus()
	menu :: proc(title, mnemonic_title: string, order: f64) -> eb.Command_Menu_Options {
		return {menu_id = platform.MENU_MENUBAR_SELECTION_MENU, group = "3_multi", title = title, mnemonic_title = mnemonic_title, order = order}
	}
	eb.register_editor_action({
		id        = "editor.action.insertCursorAbove",
		label     = "Add Cursor Above",
		kb_opts   = {{
			kb_expr = text_focus,
			primary = editing_key({.Ctrl_Cmd, .Alt}, .Up_Arrow),
			linux   = platform.Platform_Keys{primary = editing_key({.Shift, .Alt}, .Up_Arrow), secondary = {editing_key({.Ctrl_Cmd, .Shift}, .Up_Arrow)}},
			weight  = EDITING_WEIGHT,
		}},
		menu_opts = {menu("Add Cursor Above", "&&Add Cursor Above", 2)},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		insert_cursor(editor, args, true)
		return nil
	})
	eb.register_editor_action({
		id        = "editor.action.insertCursorBelow",
		label     = "Add Cursor Below",
		kb_opts   = {{
			kb_expr = text_focus,
			primary = editing_key({.Ctrl_Cmd, .Alt}, .Down_Arrow),
			linux   = platform.Platform_Keys{primary = editing_key({.Shift, .Alt}, .Down_Arrow), secondary = {editing_key({.Ctrl_Cmd, .Shift}, .Down_Arrow)}},
			weight  = EDITING_WEIGHT,
		}},
		menu_opts = {menu("Add Cursor Below", "A&&dd Cursor Below", 3)},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		insert_cursor(editor, args, false)
		return nil
	})
	eb.register_editor_action({
		id        = "editor.action.insertCursorAtEndOfEachLineSelected",
		label     = "Add Cursors to Line Ends",
		kb_opts   = {{kb_expr = text_focus, primary = editing_key({.Shift, .Alt}, .Key_I), weight = EDITING_WEIGHT}},
		menu_opts = {menu("Add Cursors to Line Ends", "Add C&&ursors to Line Ends", 4)},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		insert_cursor_at_end_of_each_line_selected(editor)
		return nil
	})

	eb.register_editor_action({
		id        = "editor.action.addSelectionToNextFindMatch",
		label     = "Add Selection to Next Find Match",
		kb_opts   = {{kb_expr = focus, primary = editing_key({.Ctrl_Cmd}, .Key_D), weight = EDITING_WEIGHT}},
		menu_opts = {menu("Add Next Occurrence", "Add &&Next Occurrence", 5)},
	}, rawptr(Controller_Action(proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller) {run_step(c, find, .Add_Next)})), run_controller_action)
	eb.register_editor_action({
		id        = "editor.action.addSelectionToPreviousFindMatch",
		label     = "Add Selection to Previous Find Match",
		menu_opts = {menu("Add Previous Occurrence", "Add P&&revious Occurrence", 6)},
	}, rawptr(Controller_Action(proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller) {run_step(c, find, .Add_Previous)})), run_controller_action)
	eb.register_editor_action({
		id      = "editor.action.moveSelectionToNextFindMatch",
		label   = "Move Last Selection to Next Find Match",
		kb_opts = {{kb_expr = focus, primary = editing_chord_k(editing_key({.Ctrl_Cmd}, .Key_D)), weight = EDITING_WEIGHT}},
	}, rawptr(Controller_Action(proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller) {run_step(c, find, .Move_Next)})), run_controller_action)
	eb.register_editor_action({
		id    = "editor.action.moveSelectionToPreviousFindMatch",
		label = "Move Last Selection to Previous Find Match",
	}, rawptr(Controller_Action(proc(c: ^Multi_Cursor_Controller, find: ^Find_Controller) {run_step(c, find, .Move_Previous)})), run_controller_action)
	eb.register_editor_action({
		id        = "editor.action.selectHighlights",
		label     = "Select All Occurrences of Find Match",
		kb_opts   = {{kb_expr = focus, primary = editing_key({.Ctrl_Cmd, .Shift}, .Key_L), weight = EDITING_WEIGHT}},
		menu_opts = {menu("Select All Occurrences", "Select All &&Occurrences", 7)},
	}, rawptr(select_all), run_controller_action)
	eb.register_editor_action({
		id                = "editor.action.changeAll",
		label             = "Change All Occurrences",
		precondition      = platform.context_key_expr_and(ec.editor_context_writable(), text_focus),
		kb_opts           = {{kb_expr = text_focus, primary = editing_key({.Ctrl_Cmd}, .F2), weight = EDITING_WEIGHT}},
		context_menu_opts = {{group = "1_modification", order = 1.2}},
	}, rawptr(select_all), run_controller_action)

	eb.register_editor_action({id = "editor.action.addCursorsToBottom", label = "Add Cursors to Bottom"}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		add_cursors_to_edge(editor, true)
		return nil
	})
	eb.register_editor_action({id = "editor.action.addCursorsToTop", label = "Add Cursors to Top"}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		add_cursors_to_edge(editor, false)
		return nil
	})
	eb.register_editor_action({id = "editor.action.focusNextCursor", label = "Focus Next Cursor", metadata = &focus_next_metadata}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		focus_cursor(editor, args, true)
		return nil
	})
	eb.register_editor_action({id = "editor.action.focusPreviousCursor", label = "Focus Previous Cursor", metadata = &focus_previous_metadata}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		focus_cursor(editor, args, false)
		return nil
	})
}
