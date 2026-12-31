// Ported from vscode/src/vs/editor/common/cursorCommon.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"
import "hc:base"

Column_Select_Data :: struct {
	is_real:                 bool,
	from_view_line_number:   int,
	from_view_visual_column: int,
	to_view_line_number:     int,
	to_view_visual_column:   int,
}

// What the last edit was. The undo stack is split when it changes.
Edit_Operation_Type :: enum u8 {
	Other                    = 0,
	Deleting_Left            = 2,
	Deleting_Right           = 3,
	Typing_Other             = 4,
	Typing_First_Space       = 5,
	Typing_Consecutive_Space = 6,
}

Character_Map :: map[string16]string16

// Decides from the character after the cursor whether a bracket or quote is closed automatically.
Should_Auto_Close :: struct {
	strategy: Editor_Auto_Closing_Strategy,
	set:      string16, // for .Language_Defined; borrowed from the language configuration
}

should_auto_close :: proc(s: Should_Auto_Close, ch: string16) -> bool {
	switch s.strategy {
	case .Before_Whitespace: return ch == " " || ch == "\t"
	case .Language_Defined: return base.text_index_of(s.set, ch) != -1
	case .Always: return true
	case .Never: return false
	}
	return false
}

Should_Auto_Close_Before :: struct {
	quote:   Should_Auto_Close,
	bracket: Should_Auto_Close,
	comment: Should_Auto_Close,
}

// The options that cursor operations need. Strings are borrowed from the editor options and the language configuration;
// create a new one when cursor_configuration_should_recreate says so, or when the language or its configuration changes.
Cursor_Configuration :: struct {
	language_configuration_service:    ^Language_Configuration_Service,
	read_only:                         bool,
	tab_size:                          int,
	indent_size:                       int,
	insert_spaces:                     bool,
	sticky_tab_stops:                  bool,
	page_size:                         int, // lines
	line_height:                       int,
	typical_halfwidth_character_width: f64,
	use_tab_stops:                     bool,
	trim_whitespace_on_delete:         bool,
	word_separators:                   string,
	empty_selection_clipboard:         bool,
	copy_with_syntax_highlighting:     bool,
	multi_cursor_merge_overlapping:    bool,
	multi_cursor_paste:                Multi_Cursor_Paste,
	multi_cursor_limit:                int,
	auto_closing_brackets:             Editor_Auto_Closing_Strategy,
	auto_closing_comments:             Editor_Auto_Closing_Strategy,
	auto_closing_quotes:               Editor_Auto_Closing_Strategy,
	auto_closing_delete:               Editor_Auto_Closing_Edit_Strategy,
	auto_closing_overtype:             Editor_Auto_Closing_Edit_Strategy,
	auto_surround:                     Editor_Auto_Surround_Strategy,
	auto_indent:                       Editor_Auto_Indent_Strategy,
	auto_closing_pairs:                ^Auto_Closing_Pairs,
	surrounding_pairs:                 Character_Map, // the map is owned, its texts are not
	block_comment_start_token:         string16, // "" = none
	should_auto_close_before:          Should_Auto_Close_Before,
	word_segmenter_locales:            []string,
	overtype_on_paste:                 bool,
	language_id:                       string,
	electric_chars:                    []string16, // owned; see cursor_configuration_is_electric_char
	electric_chars_computed:           bool,
	allocator:                         runtime.Allocator,
}

cursor_configuration_should_recreate :: proc(e: ^Configuration_Changed_Event) -> bool {
	options := [?]Editor_Option {
		.Layout_Info,
		.Word_Separators,
		.Empty_Selection_Clipboard,
		.Multi_Cursor_Merge_Overlapping,
		.Multi_Cursor_Paste,
		.Multi_Cursor_Limit,
		.Auto_Closing_Brackets,
		.Auto_Closing_Comments,
		.Auto_Closing_Quotes,
		.Auto_Closing_Delete,
		.Auto_Closing_Overtype,
		.Auto_Surround,
		.Auto_Indent,
		.Use_Tab_Stops,
		.Trim_Whitespace_On_Delete,
		.Font_Info,
		.Read_Only,
		.Word_Segmenter_Locales,
		.Overtype_On_Paste,
	}
	for o in options do if configuration_changed_event_has_changed(e, o) do return true
	return false
}

// Everything but two small containers is borrowed. Free with cursor_configuration_destroy.
cursor_configuration_create :: proc(
	language_id: string,
	model_options: Text_Model_Resolved_Options,
	options: ^Computed_Editor_Options,
	language_configuration_service: ^Language_Configuration_Service,
	allocator := context.allocator,
) -> Cursor_Configuration {
	language := language_configuration_service_get_language_configuration(language_configuration_service, language_id)
	line_height := options.font_info.line_height
	c := Cursor_Configuration {
		language_configuration_service    = language_configuration_service,
		language_id                       = language_id,
		read_only                         = options.read_only,
		tab_size                          = model_options.tab_size,
		indent_size                       = model_options.indent_size,
		insert_spaces                     = model_options.insert_spaces,
		sticky_tab_stops                  = options.sticky_tab_stops,
		line_height                       = line_height,
		typical_halfwidth_character_width = options.font_info.typical_halfwidth_character_width,
		page_size                         = max(1, options.layout_info.height / max(1, line_height) - 2),
		use_tab_stops                     = options.use_tab_stops,
		trim_whitespace_on_delete         = options.trim_whitespace_on_delete,
		word_separators                   = options.word_separators,
		empty_selection_clipboard         = options.empty_selection_clipboard,
		copy_with_syntax_highlighting     = options.copy_with_syntax_highlighting,
		multi_cursor_merge_overlapping    = options.multi_cursor_merge_overlapping,
		multi_cursor_paste                = options.multi_cursor_paste,
		multi_cursor_limit                = options.multi_cursor_limit,
		auto_closing_brackets             = options.auto_closing_brackets,
		auto_closing_comments             = options.auto_closing_comments,
		auto_closing_quotes               = options.auto_closing_quotes,
		auto_closing_delete               = options.auto_closing_delete,
		auto_closing_overtype             = options.auto_closing_overtype,
		auto_surround                     = options.auto_surround,
		auto_indent                       = options.auto_indent,
		word_segmenter_locales            = options.word_segmenter_locales,
		overtype_on_paste                 = options.overtype_on_paste,
		auto_closing_pairs                = resolved_language_configuration_get_auto_closing_pairs(language),
		allocator                         = allocator,
	}
	quotes := resolved_language_configuration_get_auto_close_before_set(language, true)
	others := resolved_language_configuration_get_auto_close_before_set(language, false)
	c.should_auto_close_before = {
		quote   = {c.auto_closing_quotes, quotes},
		comment = {c.auto_closing_comments, others},
		bracket = {c.auto_closing_brackets, others},
	}
	c.surrounding_pairs.allocator = allocator
	for pair in resolved_language_configuration_get_surrounding_pairs(language) do c.surrounding_pairs[pair.open] = pair.close
	if comments, ok := language.comments.?; ok do c.block_comment_start_token = comments.block_comment_start_token
	return c
}

cursor_configuration_destroy :: proc(c: ^Cursor_Configuration) {
	delete(c.surrounding_pairs)
	delete(c.electric_chars, c.allocator)
	c^ = {}
}

// `electricChars`: whether typing `ch` may indent the line again.
cursor_configuration_is_electric_char :: proc(c: ^Cursor_Configuration, ch: string16) -> bool {
	if !c.electric_chars_computed {
		c.electric_chars_computed = true
		language := language_configuration_service_get_language_configuration(c.language_configuration_service, c.language_id)
		c.electric_chars = resolved_language_configuration_get_electric_characters(language, c.allocator)
	}
	return slice.contains(c.electric_chars, ch)
}

cursor_configuration_input_mode :: proc(_: ^Cursor_Configuration) -> Input_Mode {return input_mode_get()}

// `character` was typed at `column` of the line with these tokens.
cursor_configuration_on_electric_character :: proc(
	c: ^Cursor_Configuration,
	character: string16,
	line_tokens: Line_Tokens,
	column: int,
) -> (
	action: Electric_Action,
	ok: bool,
) {
	scoped := create_scoped_line_tokens(line_tokens, column - 1)
	language := language_configuration_service_get_language_configuration(c.language_configuration_service, scoped.language_id)
	return resolved_language_configuration_on_electric_character(language, character, scoped, column - scoped.first_char_offset)
}

// Owned by the caller.
cursor_configuration_normalize_indentation :: proc(c: ^Cursor_Configuration, str: string16, allocator := context.allocator) -> string16 {
	return normalize_indentation(str, c.indent_size, c.insert_spaces, allocator)
}

// The 0-based visible column of a position.
cursor_configuration_visible_column_from_column :: proc(c: ^Cursor_Configuration, model: Cursor_Simple_Model, position: Position) -> int {
	content := model.get_line_content(model.data, position.line_number, context.temp_allocator)
	return cursor_columns_visible_column_from_column(content, position.column, c.tab_size)
}

cursor_configuration_column_from_visible_column :: proc(c: ^Cursor_Configuration, model: Cursor_Simple_Model, line_number, visible_column: int) -> int {
	content := model.get_line_content(model.data, line_number, context.temp_allocator)
	result := cursor_columns_column_from_visible_column(content, visible_column, c.tab_size)
	min_column := model.get_line_min_column(model.data, line_number)
	if result < min_column do return min_column
	return min(result, model.get_line_max_column(model.data, line_number))
}

// What cursor operations need to know about a model or a view model.
Cursor_Simple_Model :: struct {
	data:                                  rawptr,
	get_line_count:                        proc(data: rawptr) -> int,
	// Always owned by the caller; most callers pass context.temp_allocator.
	get_line_content:                      proc(data: rawptr, line_number: int, allocator := context.allocator) -> string16,
	get_line_min_column:                   proc(data: rawptr, line_number: int) -> int,
	get_line_max_column:                   proc(data: rawptr, line_number: int) -> int,
	get_line_first_non_whitespace_column:  proc(data: rawptr, line_number: int) -> int,
	get_line_last_non_whitespace_column:   proc(data: rawptr, line_number: int) -> int,
	normalize_position:                    proc(data: rawptr, position: Position, affinity: Position_Affinity) -> Position,
	// The column at which the indentation of the line stops.
	get_line_indent_column:                proc(data: rawptr, line_number: int) -> int,
}

// Valid while the model lives. view_model_as_cursor_simple_model is next to View_Model.
text_model_as_cursor_simple_model :: proc(model: ^Text_Model) -> Cursor_Simple_Model {
	return {
		data = model,
		get_line_count = proc(data: rawptr) -> int {return text_model_get_line_count(cast(^Text_Model)data)},
		get_line_content = proc(data: rawptr, line_number: int, allocator := context.allocator) -> string16 {
			return base.text_clone(text_model_get_line_content(cast(^Text_Model)data, line_number), allocator)
		},
		get_line_min_column = proc(data: rawptr, line_number: int) -> int {return text_model_get_line_min_column(cast(^Text_Model)data, line_number)},
		get_line_max_column = proc(data: rawptr, line_number: int) -> int {return text_model_get_line_max_column(cast(^Text_Model)data, line_number)},
		get_line_first_non_whitespace_column = proc(data: rawptr, line_number: int) -> int {
			return text_model_get_line_first_non_whitespace_column(cast(^Text_Model)data, line_number)
		},
		get_line_last_non_whitespace_column = proc(data: rawptr, line_number: int) -> int {
			return text_model_get_line_last_non_whitespace_column(cast(^Text_Model)data, line_number)
		},
		normalize_position = proc(data: rawptr, position: Position, affinity: Position_Affinity) -> Position {
			return text_model_normalize_position(cast(^Text_Model)data, position, affinity)
		},
		get_line_indent_column = proc(data: rawptr, line_number: int) -> int {return text_model_get_line_indent_column(cast(^Text_Model)data, line_number)},
	}
}

// `CursorState`, `PartialModelCursorState` and `PartialViewCursorState`: at least one of the states is set.
Partial_Cursor_State :: struct {
	model_state: Maybe(Single_Cursor_State),
	view_state:  Maybe(Single_Cursor_State),
}

Cursor_State :: struct {
	model_state: Single_Cursor_State,
	view_state:  Single_Cursor_State,
}

Selection_Start_Kind :: enum u8 {
	Simple,
	Word,
	Line,
}

// One cursor in model or in view coordinates. Build it with single_cursor_state_create.
Single_Cursor_State :: struct {
	selection_start:                          Range, // the word or line that the selection started with, or an empty range
	selection_start_kind:                     Selection_Start_Kind,
	selection_start_leftover_visible_columns: int,
	position:                                 Position,
	leftover_visible_columns:                 int,
	selection:                                Selection, // computed
}

// Runs after the edit with the new selections. The zero value means "none".
Edit_Operation_Follow_Up :: struct {
	data: rawptr,
	call: proc(data: rawptr, selections: []Selection) -> (result: Edit_Operation_Result, ok: bool),
}

// `commands` has one entry per cursor; a zero I_Command does nothing. The slice and the commands belong to whoever executes
// the result.
Edit_Operation_Result :: struct {
	type:                             Edit_Operation_Type,
	commands:                         []I_Command,
	should_push_stack_element_before: bool,
	should_push_stack_element_after:  bool,
	follow_up:                        Edit_Operation_Follow_Up,
}

cursor_state_equals :: proc(a, b: Cursor_State) -> bool {
	return single_cursor_state_equals(a.view_state, b.view_state) && single_cursor_state_equals(a.model_state, b.model_state)
}

cursor_state_to_partial :: proc(s: Cursor_State) -> Partial_Cursor_State {
	return {s.model_state, s.view_state}
}

cursor_state_from_model_state :: proc(model_state: Single_Cursor_State) -> Partial_Cursor_State {
	return {model_state = model_state}
}

cursor_state_from_view_state :: proc(view_state: Single_Cursor_State) -> Partial_Cursor_State {
	return {view_state = view_state}
}

cursor_state_from_model_selection :: proc(model_selection: Selection) -> Partial_Cursor_State {
	start := range_from_positions(selection_get_selection_start(model_selection))
	return {model_state = single_cursor_state_create(start, .Simple, 0, selection_get_position(model_selection), 0)}
}

// Owned by the caller.
cursor_state_from_model_selections :: proc(model_selections: []Selection, allocator := context.allocator) -> []Partial_Cursor_State {
	states := make([]Partial_Cursor_State, len(model_selections), allocator)
	for s, i in model_selections do states[i] = cursor_state_from_model_selection(s)
	return states
}

single_cursor_state_create :: proc(
	selection_start: Range,
	selection_start_kind: Selection_Start_Kind,
	selection_start_leftover_visible_columns: int,
	position: Position,
	leftover_visible_columns: int,
) -> Single_Cursor_State {
	start := range_get_start_position(selection_start)
	anchor := start
	if !range_is_empty(selection_start) && position_is_before_or_equal(position, start) do anchor = range_get_end_position(selection_start)
	return {
		selection_start = selection_start,
		selection_start_kind = selection_start_kind,
		selection_start_leftover_visible_columns = selection_start_leftover_visible_columns,
		position = position,
		leftover_visible_columns = leftover_visible_columns,
		selection = selection_from_positions(anchor, position),
	}
}

single_cursor_state_equals :: proc(a, b: Single_Cursor_State) -> bool {
	return a.selection_start_leftover_visible_columns == b.selection_start_leftover_visible_columns &&
	       a.leftover_visible_columns == b.leftover_visible_columns &&
	       a.selection_start_kind == b.selection_start_kind &&
	       a.position == b.position &&
	       a.selection_start == b.selection_start
}

single_cursor_state_has_selection :: proc(s: Single_Cursor_State) -> bool {
	return !range_is_empty(s.selection) || !range_is_empty(s.selection_start)
}

single_cursor_state_move :: proc(s: Single_Cursor_State, in_selection_mode: bool, line_number, column, leftover_visible_columns: int) -> Single_Cursor_State {
	position := Position{line_number, column}
	if in_selection_mode {
		return single_cursor_state_create(s.selection_start, s.selection_start_kind, s.selection_start_leftover_visible_columns, position, leftover_visible_columns)
	}
	return single_cursor_state_create(range_from_positions(position), .Simple, leftover_visible_columns, position, leftover_visible_columns)
}

is_quote :: proc(ch: string16) -> bool {
	return ch == "'" || ch == "\"" || ch == "`"
}
