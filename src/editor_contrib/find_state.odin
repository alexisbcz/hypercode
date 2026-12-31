// Ported from vscode/src/vs/editor/contrib/find/browser/findState.ts (MIT)
//
// The event is a set of fields. `filters` is missing: only the notebook's find widget has them. `problem` is new: why the last
// search has no complete result.
package editor_contrib

import "core:slice"
import "hc:base"
import ec "hc:editor_common"

FIND_MATCHES_LIMIT :: 19999

Find_State_Field :: enum u8 {
	Search_String,
	Replace_String,
	Is_Revealed,
	Is_Replace_Revealed,
	Is_Regex,
	Whole_Word,
	Match_Case,
	Preserve_Case,
	Search_Scope,
	Matches_Position,
	Matches_Count,
	Current_Match,
	Loop,
	Is_Searching,
	Problem,
}

Find_Replace_State_Changed_Event :: struct {
	changed:        bit_set[Find_State_Field;u32],
	move_cursor:    bool,
	update_history: bool,
}

Find_Option_Override :: enum u8 {
	Not_Set,
	True,
	False,
}

Find_Problem :: enum u8 {
	None,
	Budget_Exceeded, // a pattern that backtracks without end
	Out_Of_Memory,
}

// nil = unchanged. Everything is borrowed for the call.
New_Find_Replace_State :: struct {
	search_string:          Maybe(string16),
	replace_string:         Maybe(string16),
	is_revealed:            Maybe(bool),
	is_replace_revealed:    Maybe(bool),
	is_regex:               Maybe(bool),
	is_regex_override:      Find_Option_Override,
	whole_word:             Maybe(bool),
	whole_word_override:    Find_Option_Override,
	match_case:             Maybe(bool),
	match_case_override:    Find_Option_Override,
	preserve_case:          Maybe(bool),
	preserve_case_override: Find_Option_Override,
	search_scope:           Maybe([]ec.Range), // a nil slice = the whole document
	loop:                   Maybe(bool),
	is_searching:           Maybe(bool),
}

// Read the fields; change them with the procedures only.
Find_Replace_State :: struct {
	on_find_replace_state_change: base.Emitter(Find_Replace_State_Changed_Event),
	search_string:                string16, // owned
	replace_string:               string16, // owned
	is_revealed:                  bool,
	is_replace_revealed:          bool,
	is_regex:                     bool, // the effective values, with the overrides
	whole_word:                   bool,
	match_case:                   bool,
	preserve_case:                bool,
	actual_is_regex:              bool,
	actual_whole_word:            bool,
	actual_match_case:            bool,
	actual_preserve_case:         bool,
	search_scope:                 []ec.Range, // owned; nil = the whole document
	matches_position:             int,
	matches_count:                int,
	current_match:                Maybe(ec.Range),
	loop:                         bool,
	is_searching:                 bool,
	problem:                      Find_Problem,
}

find_state_init :: proc(s: ^Find_Replace_State) {
	s^ = {loop = true}
}

find_state_destroy :: proc(s: ^Find_Replace_State) {
	base.emitter_destroy(&s.on_find_replace_state_change)
	base.text_delete_utf16(s.search_string, editing_heap())
	base.text_delete_utf16(s.replace_string, editing_heap())
	delete(s.search_scope, editing_heap())
}

// Without `current_match` that one stays as it is.
find_state_change_match_info :: proc(s: ^Find_Replace_State, matches_position, matches_count: int, current_match: Maybe(ec.Range) = nil) {
	e: Find_Replace_State_Changed_Event
	position := 0 if matches_count == 0 else min(matches_position, matches_count)
	if s.matches_position != position {
		s.matches_position = position
		e.changed += {.Matches_Position}
	}
	if s.matches_count != matches_count {
		s.matches_count = matches_count
		e.changed += {.Matches_Count}
	}
	if match, ok := current_match.?; ok && !ec.range_equals_range(s.current_match, current_match) {
		s.current_match = match
		e.changed += {.Current_Match}
	}
	if e.changed != {} do base.fire(&s.on_find_replace_state_change, e)
}

// Unlike find_state_change this keeps the overrides.
find_state_set_progress :: proc(s: ^Find_Replace_State, is_searching: bool, problem: Find_Problem) {
	e: Find_Replace_State_Changed_Event
	if s.is_searching != is_searching {
		s.is_searching = is_searching
		e.changed += {.Is_Searching}
	}
	if s.problem != problem {
		s.problem = problem
		e.changed += {.Problem}
	}
	if e.changed != {} do base.fire(&s.on_find_replace_state_change, e)
}

find_state_change :: proc(s: ^Find_Replace_State, new_state: New_Find_Replace_State, move_cursor: bool, update_history := true) {
	e := Find_Replace_State_Changed_Event{move_cursor = move_cursor, update_history = update_history}

	change_text :: proc(e: ^Find_Replace_State_Changed_Event, text: ^string16, value: Maybe(string16), field: Find_State_Field) {
		new_text, ok := value.?
		if !ok || text^ == new_text do return
		old := text^
		text^ = base.text_clone(new_text, editing_heap())
		base.text_delete_utf16(old, editing_heap())
		e.changed += {field}
	}
	change_flag :: proc(e: ^Find_Replace_State_Changed_Event, flag: ^bool, value: Maybe(bool), field: Find_State_Field) {
		new_flag, ok := value.?
		if !ok || flag^ == new_flag do return
		flag^ = new_flag
		e.changed += {field}
	}
	change_text(&e, &s.search_string, new_state.search_string, .Search_String)
	change_text(&e, &s.replace_string, new_state.replace_string, .Replace_String)
	change_flag(&e, &s.is_revealed, new_state.is_revealed, .Is_Revealed)
	change_flag(&e, &s.is_replace_revealed, new_state.is_replace_revealed, .Is_Replace_Revealed)
	s.actual_is_regex = new_state.is_regex.? or_else s.actual_is_regex
	s.actual_whole_word = new_state.whole_word.? or_else s.actual_whole_word
	s.actual_match_case = new_state.match_case.? or_else s.actual_match_case
	s.actual_preserve_case = new_state.preserve_case.? or_else s.actual_preserve_case
	if scope, ok := new_state.search_scope.?; ok && is_scope_change(s.search_scope, scope) {
		old := s.search_scope
		s.search_scope = slice.clone(scope, editing_heap()) if len(scope) > 0 else nil
		delete(old, editing_heap())
		e.changed += {.Search_Scope}
	}
	change_flag(&e, &s.loop, new_state.loop, .Loop)
	change_flag(&e, &s.is_searching, new_state.is_searching, .Is_Searching)

	// Overrides get set when they explicitly come in and get reset anytime something else changes
	change_option :: proc(e: ^Find_Replace_State_Changed_Event, option: ^bool, actual: bool, override: Find_Option_Override, field: Find_State_Field) {
		value := actual if override == .Not_Set else override == .True
		if option^ == value do return
		option^ = value
		e.changed += {field}
	}
	change_option(&e, &s.is_regex, s.actual_is_regex, new_state.is_regex_override, .Is_Regex)
	change_option(&e, &s.whole_word, s.actual_whole_word, new_state.whole_word_override, .Whole_Word)
	change_option(&e, &s.match_case, s.actual_match_case, new_state.match_case_override, .Match_Case)
	change_option(&e, &s.preserve_case, s.actual_preserve_case, new_state.preserve_case_override, .Preserve_Case)

	if e.changed != {} do base.fire(&s.on_find_replace_state_change, e)
}

// Upstream's condition: unchanged if every new range differs from some existing one.
@(private = "file")
is_scope_change :: proc(existing, new_scope: []ec.Range) -> bool {
	if new_scope == nil do return true
	for range in new_scope {
		differs := false
		for r in existing do if r != range do differs = true
		if !differs do return true
	}
	return false
}

@(private = "file")
can_navigate_in_loop :: proc(s: ^Find_Replace_State) -> bool {return s.loop || s.matches_count >= FIND_MATCHES_LIMIT}

find_state_can_navigate_back :: proc(s: ^Find_Replace_State) -> bool {
	return can_navigate_in_loop(s) || s.matches_position != 1
}

find_state_can_navigate_forward :: proc(s: ^Find_Replace_State) -> bool {
	return can_navigate_in_loop(s) || s.matches_position < s.matches_count
}
