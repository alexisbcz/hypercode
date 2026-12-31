// Ported from vscode/src/vs/editor/contrib/find/browser/{findModel.ts,replaceAllCommand.ts} (MIT)
//
// Upstream searches synchronously. Here a search may continue on a pool thread (see find_search.odin); until it is done the old
// matches stay, and commands such as "next match" wait for the result.
package editor_contrib

import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:regex"

CONTEXT_FIND_WIDGET_VISIBLE := platform.Raw_Context_Key{key = "findWidgetVisible", default_value = false}
// Keep ContextKey use of 'Focussed' to not break when clauses
CONTEXT_FIND_INPUT_FOCUSED := platform.Raw_Context_Key{key = "findInputFocussed", default_value = false}
CONTEXT_REPLACE_INPUT_FOCUSED := platform.Raw_Context_Key{key = "replaceInputFocussed", default_value = false}
// True if any element of the find widget has the focus.
CONTEXT_FIND_WIDGET_FOCUSED := platform.Raw_Context_Key{key = "findWidgetFocused", default_value = false}

FIND_START_ACTION_ID :: "actions.find"
FIND_START_WITH_SELECTION_ID :: "actions.findWithSelection"
FIND_START_WITH_ARGS_ID :: "editor.actions.findWithArgs"
FIND_NEXT_MATCH_ID :: "editor.action.nextMatchFindAction"
FIND_PREVIOUS_MATCH_ID :: "editor.action.previousMatchFindAction"
FIND_GO_TO_MATCH_ID :: "editor.action.goToMatchFindAction"
FIND_NEXT_SELECTION_MATCH_ID :: "editor.action.nextSelectionMatchFindAction"
FIND_PREVIOUS_SELECTION_MATCH_ID :: "editor.action.previousSelectionMatchFindAction"
FIND_START_REPLACE_ID :: "editor.action.startFindReplaceAction"
FIND_CLOSE_WIDGET_ID :: "closeFindWidget"
FIND_TOGGLE_CASE_SENSITIVE_ID :: "toggleFindCaseSensitive"
FIND_TOGGLE_WHOLE_WORD_ID :: "toggleFindWholeWord"
FIND_TOGGLE_REGEX_ID :: "toggleFindRegex"
FIND_TOGGLE_SEARCH_SCOPE_ID :: "toggleFindInSelection"
FIND_TOGGLE_PRESERVE_CASE_ID :: "togglePreserveCase"
FIND_REPLACE_ONE_ID :: "editor.action.replaceOne"
FIND_REPLACE_ALL_ID :: "editor.action.replaceAll"
FIND_SELECT_ALL_MATCHES_ID :: "editor.action.selectAllMatches"

@(private = "file")
RESEARCH_DELAY :: 240

@(private = "file")
Action_Kind :: enum u8 {
	None,
	Next,
	Previous,
	Go_To,
	Replace,
	Replace_All,
	Select_All,
}

// The search that has not delivered yet. `is_active` stays true if an edit makes its result useless; the next search takes it over.
@(private = "file")
Pending :: struct {
	is_active:    bool,
	scopes:       []ec.Range, // owned
	move_cursor:  bool,
	action:       Action_Kind,
	action_index: int,
	promise:      ^base.Promise(^Find_Result),
	on_result:    base.Disposable,
}

@(private)
Find_Model :: struct {
	editor:                        ^eb.Code_Editor,
	state:                         ^Find_Replace_State,
	decorations:                   Find_Decorations,
	ignore_model_content_changed:  bool,
	start_searching_timer:         base.Timeout_Timer,
	timer_move_cursor:             bool,
	timer_uses_scope:              bool,
	update_decorations_scheduler:  base.Run_Once_Scheduler,
	pending:                       Pending,
	// Optional: a "next match" or "previous match" that had to wait for the search is done. May destroy the model.
	late_move_data:                rawptr,
	on_late_move:                  proc(data: rawptr),
	store:                         base.Disposable_Store,
}

// The editor must have a model.
@(private)
find_model_create :: proc(editor: ^eb.Code_Editor, state: ^Find_Replace_State) -> ^Find_Model {
	m := new(Find_Model, editing_heap())
	m.editor, m.state = editor, state
	m.store.items.allocator = editing_heap()
	find_decorations_init(&m.decorations, editor)
	base.run_once_scheduler_init(&m.update_decorations_scheduler, m, proc(data: rawptr) {
		m := cast(^Find_Model)data
		if editing_has_model(m.editor) do research(m, false)
	}, 100)
	base.store_add(&m.store, base.subscribe(&editor.on_did_change_cursor_position, m, proc(data: rawptr, e: ec.Cursor_Position_Changed_Event) {
		m := cast(^Find_Model)data
		if e.reason == .Explicit || e.reason == .Undo || e.reason == .Redo do start_at_cursor(m)
	}))
	base.store_add(&m.store, base.subscribe(&editor.on_did_change_model_content, m, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
		m := cast(^Find_Model)data
		if e.is_flush {
			// a model.setValue() was called
			find_decorations_reset(&m.decorations)
		}
		if m.ignore_model_content_changed do return
		stop_job(m) // it searches an old text
		start_at_cursor(m)
		base.run_once_scheduler_schedule(&m.update_decorations_scheduler)
	}))
	base.store_add(&m.store, base.subscribe(&state.on_find_replace_state_change, m, on_state_changed))
	research(m, false, true)
	return m
}

@(private)
find_model_destroy :: proc(m: ^Find_Model) {
	base.timeout_timer_destroy(&m.start_searching_timer)
	base.store_destroy(&m.store)
	base.run_once_scheduler_destroy(&m.update_decorations_scheduler)
	stop_job(m)
	delete(m.pending.scopes, editing_heap())
	find_decorations_destroy(&m.decorations)
	state := m.state
	free(m, editing_heap())
	find_state_set_progress(state, false, .None)
}

@(private = "file")
start_at_cursor :: proc(m: ^Find_Model) {
	if position, ok := eb.code_editor_get_position(m.editor).?; ok do find_decorations_set_start_position(&m.decorations, position)
}

@(private = "file")
stop_job :: proc(m: ^Find_Model) {
	if m.pending.promise == nil do return
	base.dispose(&m.pending.on_result)
	base.promise_cancel(m.pending.promise)
	base.promise_release(m.pending.promise)
	m.pending.promise = nil
}

@(private = "file")
on_state_changed :: proc(data: rawptr, e: Find_Replace_State_Changed_Event) {
	m := cast(^Find_Model)data
	model := eb.code_editor_get_model(m.editor)
	if model == nil do return // The find model will be disposed momentarily
	if e.changed & {.Search_String, .Is_Replace_Revealed, .Is_Regex, .Whole_Word, .Match_Case, .Search_Scope} == {} do return
	uses_scope := .Search_Scope in e.changed
	if !ec.text_model_is_too_large_for_syncing(model) {
		research(m, e.move_cursor, uses_scope)
		return
	}
	m.timer_move_cursor = e.move_cursor
	m.timer_uses_scope ||= uses_scope
	base.timeout_timer_cancel_and_set(&m.start_searching_timer, m, proc(data: rawptr) {
		m := cast(^Find_Model)data
		uses_scope := m.timer_uses_scope
		m.timer_uses_scope = false
		if editing_has_model(m.editor) do research(m, m.timer_move_cursor, uses_scope)
	}, RESEARCH_DELAY)
}

@(private = "file")
word_separators :: proc(m: ^Find_Model) -> string {
	return eb.code_editor_get_options(m.editor).word_separators if m.state.whole_word else ""
}

@(private = "file")
request_of :: proc(m: ^Find_Model, scopes: []ec.Range, capture_matches: bool, limit: int) -> Find_Request {
	return {m.state.search_string, m.state.is_regex, m.state.match_case, word_separators(m), scopes, capture_matches, limit}
}

// Searches again: in the scope of the state or, without `uses_state_scope`, in the present one.
@(private = "file")
research :: proc(m: ^Find_Model, move_cursor: bool, uses_state_scope := false) {
	model := eb.code_editor_get_model(m.editor)
	scopes: []ec.Range
	if uses_state_scope do scopes = m.state.search_scope
	else if m.pending.is_active do scopes = m.pending.scopes
	else do scopes = find_decorations_get_find_scopes(&m.decorations)
	new_scopes := slice.clone(scopes, editing_heap()) if scopes != nil else nil
	for &scope in new_scopes {
		scope = ec.text_model_validate_range(model, scope)
		if scope.start_line_number == scope.end_line_number do continue
		end := scope.end_line_number - 1 if scope.end_column == 1 else scope.end_line_number
		scope = {scope.start_line_number, 1, end, ec.text_model_get_line_max_column(model, end)}
	}
	stop_job(m)
	delete(m.pending.scopes, editing_heap())
	m.pending.scopes = new_scopes
	m.pending.move_cursor ||= move_cursor
	m.pending.is_active = true

	request := request_of(m, new_scopes, false, FIND_MATCHES_LIMIT)
	if result := find_search_immediately(model, request); result != nil {
		defer find_result_destroy(result)
		apply(m, result)
		return
	}
	m.pending.promise = find_search_in_background(model, request)
	m.pending.on_result = base.promise_then(m.pending.promise, m, proc(data: rawptr, result: ^Find_Result, err: base.Error) {
		m := cast(^Find_Model)data
		promise := m.pending.promise
		m.pending.promise = nil
		m.pending.on_result = {}
		defer base.promise_release(promise)
		if err != nil {
			base.on_unexpected_error(err)
			find_state_set_progress(m.state, false, .None)
			return
		}
		if result == nil || !editing_has_model(m.editor) do return
		apply(m, result)
	})
	find_state_set_progress(m.state, true, .None)
}

@(private = "file")
apply :: proc(m: ^Find_Model, result: ^Find_Result) {
	pending := m.pending
	m.pending = {}
	defer delete(pending.scopes, editing_heap())
	matches := result.matches
	if result.problem != .None do matches = nil // a part of the matches would look like all of them
	find_decorations_set(&m.decorations, matches, pending.scopes)

	selection := eb.code_editor_get_selection(m.editor).? or_else {}
	position := find_decorations_get_current_matches_position(&m.decorations, selection)
	if position == 0 && len(matches) > 0 {
		// current selection is not on top of a match
		// try to find its nearest result from the top of the document
		low, high := 0, len(matches)
		for low < high {
			middle := (low + high) / 2
			if ec.range_compare_ranges_using_starts(matches[middle].range, selection.range) >= 0 do high = middle
			else do low = middle + 1
		}
		position = low
	}
	find_state_change_match_info(m.state, position, find_decorations_get_count(&m.decorations))
	find_state_set_progress(m.state, false, result.problem)
	if pending.move_cursor && eb.code_editor_get_options(m.editor).find.cursor_move_on_type {
		move_to_next(m, m.decorations.start_position)
	}
	switch pending.action {
	case .None:
	case .Next: find_model_move_to_next_match(m)
	case .Previous: find_model_move_to_prev_match(m)
	case .Go_To: find_model_move_to_match(m, pending.action_index)
	case .Replace: find_model_replace(m)
	case .Replace_All: find_model_replace_all(m)
	case .Select_All: find_model_select_all_matches(m)
	}
	if (pending.action == .Next || pending.action == .Previous) && m.on_late_move != nil do m.on_late_move(m.late_move_data)
}

// Commands wait until the present search is done.
@(private)
find_model_is_searching :: proc(m: ^Find_Model) -> bool {return m.pending.is_active}

// true: the action runs when the search is done.
@(private = "file")
is_postponed :: proc(m: ^Find_Model, action: Action_Kind, index := 0) -> bool {
	if !m.pending.is_active do return false
	m.pending.action, m.pending.action_index = action, index
	return true
}

@(private = "file")
search_range_of :: proc(m: ^Find_Model) -> ec.Range {
	// If we have set now or before a find scope, use it for computing the search range
	return find_decorations_get_find_scope(&m.decorations).? or_else ec.text_model_get_full_model_range(eb.code_editor_get_model(m.editor))
}

@(private = "file")
cannot_find :: proc(m: ^Find_Model) -> bool {
	if m.state.matches_count > 0 do return false
	if scope, ok := find_decorations_get_find_scope(&m.decorations).?; ok {
		// Reveal the selection so user is reminded that 'selection find' is on.
		eb.code_editor_reveal_range_in_center_if_outside_viewport(m.editor, scope, .Smooth)
	}
	return true
}

@(private = "file")
set_current_find_match :: proc(m: ^Find_Model, match: ec.Range) {
	position := find_decorations_set_current_find_match(&m.decorations, match)
	find_state_change_match_info(m.state, position, find_decorations_get_count(&m.decorations), match)
	eb.code_editor_set_selection(m.editor, match)
	eb.code_editor_reveal_range_in_center_if_outside_viewport(m.editor, match, .Smooth)
}

@(private = "file")
is_using_line_stops :: proc(m: ^Find_Model) -> bool {
	return m.state.is_regex && (base.text_index_of(m.state.search_string, "^") >= 0 || base.text_index_of(m.state.search_string, "$") >= 0)
}

@(private = "file")
is_empty_at :: proc(range: Maybe(ec.Range), position: ec.Position) -> bool {
	r, ok := range.?
	return ok && ec.range_is_empty(r) && ec.range_get_start_position(r) == position
}

@(private = "file")
prev_search_position :: proc(m: ^Find_Model, before: ec.Position) -> ec.Position {
	model := eb.code_editor_get_model(m.editor)
	if !is_using_line_stops(m) && before.column != 1 do return {before.line_number, before.column - 1}
	line_number := ec.text_model_get_line_count(model) if before.line_number == 1 else before.line_number - 1
	return {line_number, ec.text_model_get_line_max_column(model, line_number)}
}

@(private = "file")
next_search_position :: proc(m: ^Find_Model, after: ec.Position) -> ec.Position {
	model := eb.code_editor_get_model(m.editor)
	if !is_using_line_stops(m) && after.column != ec.text_model_get_line_max_column(model, after.line_number) do return {after.line_number, after.column + 1}
	return {1 if after.line_number == ec.text_model_get_line_count(model) else after.line_number + 1, 1}
}

@(private = "file")
find_previous :: proc(m: ^Find_Model, position: ec.Position) -> Maybe(ec.Range) {
	match, ok := ec.text_model_find_previous_match(
		eb.code_editor_get_model(m.editor), m.state.search_string, position, m.state.is_regex, m.state.match_case, word_separators(m), false, context.temp_allocator,
	)
	return match.range if ok else nil
}

@(private = "file")
move_to_prev :: proc(m: ^Find_Model, start: ec.Position, is_recursed := false) {
	before := start
	if !find_state_can_navigate_back(m.state) {
		// we are beyond the first matched find result
		// instead of doing nothing, we should refocus the first item
		if match, ok := find_decorations_match_after_position(&m.decorations, before).?; ok do set_current_find_match(m, match)
		return
	}
	if find_decorations_get_count(&m.decorations) < FIND_MATCHES_LIMIT {
		match := find_decorations_match_before_position(&m.decorations, before)
		if is_empty_at(match, before) do match = find_decorations_match_before_position(&m.decorations, prev_search_position(m, before))
		if range, ok := match.?; ok do set_current_find_match(m, range)
		return
	}
	if cannot_find(m) do return
	search_range := search_range_of(m)
	range_start, range_end := ec.range_get_start_position(search_range), ec.range_get_end_position(search_range)
	// ...(----)...|...
	if ec.position_is_before(range_end, before) do before = range_end
	// ...|...(----)...
	if ec.position_is_before(before, range_start) do before = range_end
	match := find_previous(m, before)
	// Looks like we're stuck at this position, unacceptable!
	if is_empty_at(match, before) do match = find_previous(m, prev_search_position(m, before))
	range, ok := match.?
	if !ok do return // there is precisely one match and selection is on top of it
	if !is_recursed && !ec.range_contains_range(search_range, range) {
		move_to_prev(m, ec.range_get_start_position(range), true)
		return
	}
	set_current_find_match(m, range)
}

@(private)
find_model_move_to_prev_match :: proc(m: ^Find_Model) {
	if is_postponed(m, .Previous) do return
	if s, ok := eb.code_editor_get_selection(m.editor).?; ok do move_to_prev(m, ec.range_get_start_position(s))
}

@(private = "file")
move_to_next :: proc(m: ^Find_Model, after: ec.Position) {
	if !find_state_can_navigate_forward(m.state) {
		// we are beyond the last matched find result
		// instead of doing nothing, we should refocus the last item
		if match, ok := find_decorations_match_before_position(&m.decorations, after).?; ok do set_current_find_match(m, match)
		return
	}
	if find_decorations_get_count(&m.decorations) < FIND_MATCHES_LIMIT {
		match := find_decorations_match_after_position(&m.decorations, after)
		// Looks like we're stuck at this position, unacceptable!
		if is_empty_at(match, after) do match = find_decorations_match_after_position(&m.decorations, next_search_position(m, after))
		if range, ok := match.?; ok do set_current_find_match(m, range)
		return
	}
	if match, ok := get_next_match(m, after, false, true); ok do set_current_find_match(m, match.range)
}

// In the temporary allocator.
@(private = "file")
get_next_match :: proc(m: ^Find_Model, start: ec.Position, capture_matches, force_move: bool, is_recursed := false) -> (match: ec.Find_Match, ok: bool) {
	if cannot_find(m) do return
	find_next :: proc(m: ^Find_Model, position: ec.Position, capture_matches: bool) -> (ec.Find_Match, bool) {
		return ec.text_model_find_next_match(
			eb.code_editor_get_model(m.editor), m.state.search_string, position, m.state.is_regex, m.state.match_case, word_separators(m), capture_matches, context.temp_allocator,
		)
	}
	after := start
	search_range := search_range_of(m)
	range_start, range_end := ec.range_get_start_position(search_range), ec.range_get_end_position(search_range)
	// ...(----)...|...
	if ec.position_is_before(range_end, after) do after = range_start
	// ...|...(----)...
	if ec.position_is_before(after, range_start) do after = range_start
	match, ok = find_next(m, after, capture_matches)
	if force_move && ok && is_empty_at(match.range, after) {
		// Looks like we're stuck at this position, unacceptable!
		match, ok = find_next(m, next_search_position(m, after), capture_matches)
	}
	if !ok do return // there is precisely one match and selection is on top of it
	if !is_recursed && !ec.range_contains_range(search_range, match.range) {
		return get_next_match(m, ec.range_get_end_position(match.range), capture_matches, force_move, true)
	}
	return
}

@(private)
find_model_move_to_next_match :: proc(m: ^Find_Model) {
	if is_postponed(m, .Next) do return
	if s, ok := eb.code_editor_get_selection(m.editor).?; ok do move_to_next(m, ec.range_get_end_position(s))
}

// 0-based.
@(private)
find_model_move_to_match :: proc(m: ^Find_Model, index: int) {
	if is_postponed(m, .Go_To, index) do return
	if range, ok := find_decorations_get_decoration_range_at(&m.decorations, index).?; ok do set_current_find_match(m, range)
}

// In the temporary allocator.
@(private = "file")
get_replace_pattern :: proc(m: ^Find_Model) -> regex.Replace_Pattern {
	if m.state.is_regex do return regex.parse_replace_string(m.state.replace_string, nil, context.temp_allocator)
	return regex.replace_pattern_from_static_value(m.state.replace_string, context.temp_allocator)
}

@(private)
find_model_replace :: proc(m: ^Find_Model) {
	if is_postponed(m, .Replace) do return
	if m.state.matches_count <= 0 do return
	selection, ok := eb.code_editor_get_selection(m.editor).?
	if !ok do return
	match, found := get_next_match(m, ec.range_get_start_position(selection), true, false)
	if !found do return
	if selection.range == match.range {
		// selection sits on a find match => replace it!
		text := regex.build_replace_string(get_replace_pattern(m), match.matches, m.state.preserve_case, context.temp_allocator)
		execute_editor_command(m, "replace", ec.replace_command_create(selection.range, text))
		find_decorations_set_start_position(&m.decorations, {selection.start_line_number, selection.start_column + len(text)})
		research(m, true)
	} else {
		start_at_cursor(m)
		set_current_find_match(m, match.range)
	}
}

// Everything that matches, also beyond the limit. nil, and the widget tells why, if the search fails.
@(private = "file")
find_all :: proc(m: ^Find_Model, capture_matches: bool) -> ^Find_Result {
	scopes := find_decorations_get_find_scopes(&m.decorations)
	result := find_search(eb.code_editor_get_model(m.editor), request_of(m, scopes, capture_matches, 0))
	if result.problem == .None do return result
	find_state_set_progress(m.state, false, result.problem)
	find_result_destroy(result)
	return nil
}

@(private)
find_model_replace_all :: proc(m: ^Find_Model) {
	if is_postponed(m, .Replace_All) do return
	selection, ok := eb.code_editor_get_selection(m.editor).?
	if !ok || m.state.matches_count <= 0 do return
	pattern := get_replace_pattern(m)
	preserve_case := m.state.preserve_case
	is_large := find_decorations_get_find_scopes(&m.decorations) == nil && m.state.matches_count >= FIND_MATCHES_LIMIT
	result := find_all(m, regex.replace_pattern_has_replacement_patterns(pattern) || preserve_case)
	if result == nil do return
	defer find_result_destroy(result)
	if is_large {
		// Doing a replace on the entire file that is over the limit of matches: one edit
		text := make([dynamic]u16, 0, len(result.text), editing_heap())
		defer delete(text)
		units := transmute([]u16)result.text
		last := 0
		for match, i in result.matches {
			append(&text, ..units[last:result.offsets[i][0]])
			regex.append_replace_string(&text, pattern, match.matches, preserve_case)
			last = result.offsets[i][1]
		}
		append(&text, ..units[last:])
		range := ec.text_model_get_full_model_range(eb.code_editor_get_model(m.editor))
		execute_editor_command(m, "replaceAll", ec.replace_command_that_preserves_selection_create(range, string16(text[:]), selection))
	} else {
		ranges := make([]ec.Range, len(result.matches), context.temp_allocator)
		texts := make([]string16, len(result.matches), context.temp_allocator)
		for match, i in result.matches {
			ranges[i] = match.range
			texts[i] = regex.build_replace_string(pattern, match.matches, preserve_case, context.temp_allocator)
		}
		execute_editor_command(m, "replaceAll", find_replace_all_command_create(selection, ranges, texts))
	}
	research(m, false)
}

@(private)
find_model_select_all_matches :: proc(m: ^Find_Model) {
	if is_postponed(m, .Select_All) do return
	editor_selection, ok := eb.code_editor_get_selection(m.editor).?
	if !ok || m.state.matches_count <= 0 do return
	result := find_all(m, false)
	if result == nil do return
	defer find_result_destroy(result)
	if len(result.matches) == 0 do return
	selections := make([dynamic]ec.Selection, 0, len(result.matches), context.temp_allocator)
	for match in result.matches do append(&selections, ec.selection_from_range(match.range, .LTR))
	// If one of the ranges is the editor selection, then maintain it as primary
	for s, i in selections {
		if s.range != editor_selection.range do continue
		ordered_remove(&selections, i)
		inject_at(&selections, 0, editor_selection)
		break
	}
	eb.code_editor_set_selections(m.editor, selections[:])
}

@(private = "file")
execute_editor_command :: proc(m: ^Find_Model, source: string, command: ec.I_Command) {
	m.ignore_model_content_changed = true
	eb.code_editor_push_undo_stop(m.editor)
	eb.code_editor_execute_command(m.editor, source, command)
	eb.code_editor_push_undo_stop(m.editor)
	m.ignore_model_content_changed = false
}

@(private = "file")
Replace_All_Command :: struct {
	editor_selection:            ec.Selection,
	tracked_editor_selection_id: string, // borrowed from the builder
	ranges:                      []ec.Range, // owned
	replace_strings:             []string16, // owned
}

// Copies everything.
find_replace_all_command_create :: proc(editor_selection: ec.Selection, ranges: []ec.Range, replace_strings: []string16) -> ec.I_Command {
	c := new(Replace_All_Command, editing_heap())
	c.editor_selection = editor_selection
	c.ranges = slice.clone(ranges, editing_heap())
	c.replace_strings = make([]string16, len(replace_strings), editing_heap())
	for s, i in replace_strings do c.replace_strings[i] = base.text_clone(s, editing_heap())
	return {
		data = c,
		get_edit_operations = replace_all_edits,
		compute_cursor_state = proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
			return helper.get_tracked_selection(helper.data, (cast(^Replace_All_Command)data).tracked_editor_selection_id)
		},
		destroy = proc(data: rawptr) {
			c := cast(^Replace_All_Command)data
			for s in c.replace_strings do base.text_delete_utf16(s, editing_heap())
			delete(c.replace_strings, editing_heap())
			delete(c.ranges, editing_heap())
			free(c, editing_heap())
		},
	}
}

@(private = "file")
replace_all_edits :: proc(data: rawptr, _: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
	c := cast(^Replace_All_Command)data
	// Collect all edit operations
	Operation :: struct {
		range: ec.Range,
		text:  string16,
	}
	ops := make([]Operation, len(c.ranges), context.temp_allocator)
	for range, i in c.ranges do ops[i] = {range, c.replace_strings[i]}
	// Sort them in ascending order by range starts
	slice.stable_sort_by(ops, proc(a, b: Operation) -> bool {return ec.range_compare_ranges_using_starts(a.range, b.range) < 0})
	// Merge operations that touch each other
	for i := 0; i < len(ops); {
		range := ops[i].range
		end := i + 1
		for end < len(ops) && ops[end].range.start_line_number == range.end_line_number && ops[end].range.start_column == range.end_column {
			range = ec.range_plus_range(range, ops[end].range)
			end += 1
		}
		text := ops[i].text
		if end > i + 1 {
			parts := make([dynamic]string16, 0, end - i, context.temp_allocator)
			for op in ops[i:end] do append(&parts, op.text)
			text = editing_concat(..parts[:])
		}
		builder.add_edit_operation(builder.data, range, text, false)
		i = end
	}
	c.tracked_editor_selection_id = builder.track_selection(builder.data, c.editor_selection, nil)
}
