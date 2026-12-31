// Ported from vscode/src/vs/editor/common/cursor/cursorWordOperations.ts (MIT)
package editor_common

import "core:slice"
import "hc:base"

@(private = "file")
Word_Type :: enum u8 {
	None      = 0,
	Regular   = 1,
	Separator = 2,
}

@(private = "file")
Find_Word_Result :: struct {
	start:           int, // The index where the word starts.
	end:             int, // The index where the word ends.
	word_type:       Word_Type,
	next_char_class: Word_Character_Class, // The reason the word ended.
}

Word_Navigation_Type :: enum u8 {
	Word_Start         = 0,
	Word_Start_Fast    = 1,
	Word_End           = 2,
	Word_Accessibility = 3, // Respect chrome definition of a word
}

Delete_Word_Context :: struct {
	word_separators:        ^Word_Character_Classifier,
	model:                  Cursor_Simple_Model,
	selection:              Selection,
	whitespace_heuristics:  bool,
	auto_closing_delete:    Editor_Auto_Closing_Edit_Strategy,
	auto_closing_brackets:  Editor_Auto_Closing_Strategy,
	auto_closing_quotes:    Editor_Auto_Closing_Strategy,
	auto_closing_pairs:     ^Auto_Closing_Pairs,
	auto_closed_characters: []Range,
}

@(private = "file")
line_content :: proc(model: Cursor_Simple_Model, line_number: int) -> string16 {
	return model.get_line_content(model.data, line_number, context.temp_allocator)
}

@(private = "file")
class_at :: #force_inline proc(separators: ^Word_Character_Classifier, line: string16, index: int) -> Word_Character_Class {
	return character_classifier_get(&separators.classifier, base.text_char_code_at(line, index))
}

@(private = "file")
type_of :: proc(class: Word_Character_Class) -> Word_Type {
	switch class {
	case .Regular: return .Regular
	case .Word_Separator: return .Separator
	case .Whitespace:
	}
	return .None
}

@(private = "file")
find_previous_word_on_line :: proc(
	separators: ^Word_Character_Classifier,
	model: Cursor_Simple_Model,
	position: Position,
) -> Maybe(Find_Word_Result) {
	line := line_content(model, position.line_number)
	word_type := Word_Type.None
	intl_word, has_intl_word := word_character_classifier_find_prev_intl_word_before_or_at_offset(separators, line, position.column - 2)
	for index := position.column - 2; index >= 0; index -= 1 {
		class := class_at(separators, line, index)
		if has_intl_word && index == intl_word.index {
			return Find_Word_Result{index, index + len(intl_word.segment), .Regular, class}
		}
		type := type_of(class)
		if word_type != .None && type != word_type {
			return Find_Word_Result{index + 1, find_end_of_word(line, separators, word_type, index + 1), word_type, class}
		}
		word_type = type
	}
	if word_type == .None do return nil
	return Find_Word_Result{0, find_end_of_word(line, separators, word_type, 0), word_type, .Whitespace}
}

@(private = "file")
find_end_of_word :: proc(line: string16, separators: ^Word_Character_Classifier, word_type: Word_Type, start_index: int) -> int {
	intl_word, has_intl_word := word_character_classifier_find_next_intl_word_at_or_after_offset(separators, line, start_index)
	for index in start_index ..< len(line) {
		if has_intl_word && index == intl_word.index + len(intl_word.segment) do return index
		if type_of(class_at(separators, line, index)) != word_type do return index
	}
	return len(line)
}

@(private = "file")
find_next_word_on_line :: proc(
	separators: ^Word_Character_Classifier,
	model: Cursor_Simple_Model,
	position: Position,
) -> Maybe(Find_Word_Result) {
	line := line_content(model, position.line_number)
	word_type := Word_Type.None
	intl_word, has_intl_word := word_character_classifier_find_next_intl_word_at_or_after_offset(separators, line, position.column - 1)
	for index := position.column - 1; index < len(line); index += 1 {
		class := class_at(separators, line, index)
		if has_intl_word && index == intl_word.index {
			return Find_Word_Result{index, index + len(intl_word.segment), .Regular, class}
		}
		type := type_of(class)
		if word_type != .None && type != word_type {
			return Find_Word_Result{find_start_of_word(line, separators, word_type, index - 1), index, word_type, class}
		}
		word_type = type
	}
	if word_type == .None do return nil
	return Find_Word_Result{find_start_of_word(line, separators, word_type, len(line) - 1), len(line), word_type, .Whitespace}
}

@(private = "file")
find_start_of_word :: proc(line: string16, separators: ^Word_Character_Classifier, word_type: Word_Type, start_index: int) -> int {
	intl_word, has_intl_word := word_character_classifier_find_prev_intl_word_before_or_at_offset(separators, line, start_index)
	for index := start_index; index >= 0; index -= 1 {
		if has_intl_word && index == intl_word.index do return index
		if type_of(class_at(separators, line, index)) != word_type do return index + 1
	}
	return 0
}

word_operations_move_word_left :: proc(
	separators: ^Word_Character_Classifier,
	model: Cursor_Simple_Model,
	position: Position,
	word_navigation_type: Word_Navigation_Type,
	has_multicursor: bool,
) -> Position {
	from := position
	if from.column == 1 && from.line_number > 1 {
		from.line_number -= 1
		from.column = model.get_line_max_column(model.data, from.line_number)
	}
	word, ok := find_previous_word_on_line(separators, model, from).?

	switch word_navigation_type {
	case .Word_Start:
	case .Word_Start_Fast:
		// avoid having multiple cursors stop at different locations when doing word start
		if !has_multicursor && ok && word.word_type == .Separator && word.end - word.start == 1 && word.next_char_class == .Regular {
			// Skip over a word made up of one single separator and followed by a regular character
			word, ok = find_previous_word_on_line(separators, model, {from.line_number, word.start + 1}).?
		}
	case .Word_Accessibility:
		for ok && word.word_type == .Separator {
			// Skip over words made up of only separators
			word, ok = find_previous_word_on_line(separators, model, {from.line_number, word.start + 1}).?
		}
	case .Word_End:
		// We are stopping at the ending of words
		if ok && from.column <= word.end + 1 {
			word, ok = find_previous_word_on_line(separators, model, {from.line_number, word.start + 1}).?
		}
		return {from.line_number, ok ? word.end + 1 : 1}
	}
	return {from.line_number, ok ? word.start + 1 : 1}
}

@(private = "file")
is_lower_or_digit :: proc(char_code: int) -> bool {
	return base.is_lower_ascii_letter(char_code) || base.is_ascii_digit(char_code)
}

// Whether a camelCase word starts at the column.
@(private = "file")
is_camel_case_boundary :: proc(line: string16, column, max_column: int) -> bool {
	left := base.text_char_code_at(line, column - 2)
	right := base.text_char_code_at(line, column - 1)
	if !base.is_upper_ascii_letter(right) do return false
	if is_lower_or_digit(left) do return true // camelCaseVariables
	// thisIsACamelCaseWithOneLetterWords
	return base.is_upper_ascii_letter(left) && column + 1 < max_column && is_lower_or_digit(base.text_char_code_at(line, column))
}

@(private = "file")
move_word_part_left :: proc(model: Cursor_Simple_Model, position: Position) -> Position {
	line_number := position.line_number
	if position.column == 1 {
		return line_number > 1 ? {line_number - 1, model.get_line_max_column(model.data, line_number - 1)} : position
	}
	max_column := model.get_line_max_column(model.data, line_number)
	line := line_content(model, line_number)
	for column := position.column - 1; column > 1; column -= 1 {
		left := base.text_char_code_at(line, column - 2)
		right := base.text_char_code_at(line, column - 1)
		if left == '_' && right != '_' do return {line_number, column} // snake_case_variables
		if left == '-' && right != '-' do return {line_number, column} // kebab-case-variables
		if is_camel_case_boundary(line, column, max_column) do return {line_number, column}
	}
	return {line_number, 1}
}

word_operations_move_word_right :: proc(
	separators: ^Word_Character_Classifier,
	model: Cursor_Simple_Model,
	position: Position,
	word_navigation_type: Word_Navigation_Type,
) -> Position {
	line_number, column := position.line_number, position.column
	moved_down := false
	if column == model.get_line_max_column(model.data, line_number) && line_number < model.get_line_count(model.data) {
		moved_down = true
		line_number += 1
		column = 1
	}
	word, ok := find_next_word_on_line(separators, model, {line_number, column}).?

	switch word_navigation_type {
	case .Word_End:
		if ok && word.word_type == .Separator && word.end - word.start == 1 && word.next_char_class == .Regular {
			// Skip over a word made up of one single separator and followed by a regular character
			word, ok = find_next_word_on_line(separators, model, {line_number, word.end + 1}).?
		}
		return {line_number, ok ? word.end + 1 : model.get_line_max_column(model.data, line_number)}
	case .Word_Accessibility:
		// If we move to the next line, pretend that the cursor is right before the first character. This is needed when the first
		// word starts right at the first character - and in order not to miss it, we need to start before.
		if moved_down do column = 0
		for ok && (word.word_type == .Separator || word.start + 1 <= column) {
			// Skip over a word made up of one single separator. Also skip over word if it begins before current cursor position to
			// ascertain we're moving forward at least 1 character.
			word, ok = find_next_word_on_line(separators, model, {line_number, word.end + 1}).?
		}
	case .Word_Start, .Word_Start_Fast:
		if ok && !moved_down && column >= word.start + 1 {
			word, ok = find_next_word_on_line(separators, model, {line_number, word.end + 1}).?
		}
	}
	return {line_number, ok ? word.start + 1 : model.get_line_max_column(model.data, line_number)}
}

@(private = "file")
move_word_part_right :: proc(model: Cursor_Simple_Model, position: Position) -> Position {
	line_number := position.line_number
	max_column := model.get_line_max_column(model.data, line_number)
	if position.column == max_column {
		return line_number < model.get_line_count(model.data) ? {line_number + 1, 1} : position
	}
	line := line_content(model, line_number)
	for column in position.column + 1 ..< max_column {
		left := base.text_char_code_at(line, column - 2)
		right := base.text_char_code_at(line, column - 1)
		if left != '_' && right == '_' do return {line_number, column} // snake_case_variables
		if left != '-' && right == '-' do return {line_number, column} // kebab-case-variables
		if is_camel_case_boundary(line, column, max_column) do return {line_number, column}
	}
	return {line_number, max_column}
}

@(private = "file")
delete_word_left_whitespace :: proc(model: Cursor_Simple_Model, position: Position) -> Maybe(Range) {
	start_index := position.column - 2
	last := start_index < 0 ? -1 : base.last_non_whitespace_index(line_content(model, position.line_number), start_index)
	if last + 1 < start_index do return Range{position.line_number, last + 2, position.line_number, position.column}
	return nil
}

// nil = nothing to delete.
word_operations_delete_word_left :: proc(ctx: Delete_Word_Context, word_navigation_type: Word_Navigation_Type) -> Maybe(Range) {
	if !range_is_empty(ctx.selection) do return ctx.selection.range

	model := ctx.model
	position := selection_get_position(ctx.selection)
	selections := [1]Selection{ctx.selection}
	if delete_operations_is_auto_closing_pair_delete(
		ctx.auto_closing_delete,
		ctx.auto_closing_brackets,
		ctx.auto_closing_quotes,
		ctx.auto_closing_pairs.auto_closing_pairs_open_by_end,
		model,
		selections[:],
		ctx.auto_closed_characters,
	) {
		return Range{position.line_number, position.column - 1, position.line_number, position.column + 1}
	}

	// Ignore deleting at beginning of file
	if position.line_number == 1 && position.column == 1 do return nil
	if ctx.whitespace_heuristics {
		if r, ok := delete_word_left_whitespace(model, position).?; ok do return r
	}

	word, ok := find_previous_word_on_line(ctx.word_separators, model, position).?
	to := position
	if word_navigation_type != .Word_Start && ok && position.column <= word.end + 1 {
		word, ok = find_previous_word_on_line(ctx.word_separators, model, {position.line_number, word.start + 1}).?
	}
	if ok {
		to.column = (word_navigation_type == .Word_Start ? word.start : word.end) + 1
	} else if position.column > 1 {
		to.column = 1
	} else {
		to.line_number -= 1
		to.column = model.get_line_max_column(model.data, to.line_number)
	}
	return range_from_positions(to, position)
}

word_operations_delete_inside_word :: proc(
	separators: ^Word_Character_Classifier,
	model: Cursor_Simple_Model,
	selection: Selection,
	only_word := false,
) -> Range {
	if !range_is_empty(selection) do return selection
	position := selection_get_position(selection)
	if r, ok := delete_inside_word_whitespace(model, position).?; ok do return r
	return delete_inside_word_determine_delete_range(separators, model, position, only_word)
}

@(private = "file")
char_at_is_whitespace :: proc(str: string16, index: int) -> bool {
	char_code := base.text_char_code_at(str, index)
	return char_code == ' ' || char_code == '\t'
}

@(private = "file")
delete_inside_word_whitespace :: proc(model: Cursor_Simple_Model, position: Position) -> Maybe(Range) {
	line := line_content(model, position.line_number)
	if len(line) == 0 do return nil
	left := max(position.column - 2, 0)
	right := min(position.column - 1, len(line) - 1)
	// touches a non-whitespace character to the left or right
	if !char_at_is_whitespace(line, left) || !char_at_is_whitespace(line, right) do return nil
	// walk over whitespace to the left and to the right
	for left > 0 && char_at_is_whitespace(line, left - 1) do left -= 1
	for right + 1 < len(line) && char_at_is_whitespace(line, right + 1) do right += 1
	return Range{position.line_number, left + 1, position.line_number, right + 2}
}

@(private = "file")
delete_inside_word_determine_delete_range :: proc(
	separators: ^Word_Character_Classifier,
	model: Cursor_Simple_Model,
	position: Position,
	only_word: bool,
) -> Range {
	line := line_content(model, position.line_number)
	if len(line) == 0 {
		if position.line_number > 1 {
			previous := position.line_number - 1
			return {previous, model.get_line_max_column(model.data, previous), position.line_number, 1}
		}
		if position.line_number < model.get_line_count(model.data) do return {position.line_number, 1, position.line_number + 1, 1}
		return {position.line_number, 1, position.line_number, 1} // empty model
	}

	touches_word :: proc(word: Find_Word_Result, position: Position) -> bool {
		return word.start + 1 <= position.column && position.column <= word.end + 1
	}
	create_range_with_position :: proc(position: Position, start_column, end_column: int) -> Range {
		return {position.line_number, min(start_column, position.column), position.line_number, max(end_column, position.column)}
	}
	delete_word_and_adjacent_whitespace :: proc(line: string16, position: Position, word: Find_Word_Result, only_word: bool) -> Range {
		start_column, end_column := word.start + 1, word.end + 1
		if !only_word {
			expanded_to_the_right := false
			for end_column - 1 < len(line) && char_at_is_whitespace(line, end_column - 1) {
				expanded_to_the_right = true
				end_column += 1
			}
			if !expanded_to_the_right {
				for start_column > 1 && char_at_is_whitespace(line, start_column - 2) do start_column -= 1
			}
		}
		return create_range_with_position(position, start_column, end_column)
	}

	prev, has_prev := find_previous_word_on_line(separators, model, position).?
	if has_prev && touches_word(prev, position) do return delete_word_and_adjacent_whitespace(line, position, prev, only_word)
	next, has_next := find_next_word_on_line(separators, model, position).?
	if has_next && touches_word(next, position) do return delete_word_and_adjacent_whitespace(line, position, next, only_word)
	if has_prev && has_next do return create_range_with_position(position, prev.end + 1, next.start + 1)
	if has_prev do return create_range_with_position(position, prev.start + 1, prev.end + 1)
	if has_next do return create_range_with_position(position, next.start + 1, next.end + 1)
	return create_range_with_position(position, 1, len(line) + 1)
}

@(private = "file")
delete_word_part :: proc(
	model: Cursor_Simple_Model,
	selection: Selection,
	move: proc(model: Cursor_Simple_Model, position: Position) -> Position,
) -> Range {
	if !range_is_empty(selection) do return selection
	position := selection_get_position(selection)
	to := move(model, position)
	return range_create(position.line_number, position.column, to.line_number, to.column)
}

@(private = "file")
delete_word_right_whitespace :: proc(model: Cursor_Simple_Model, position: Position) -> Maybe(Range) {
	line := line_content(model, position.line_number)
	start_index := position.column - 1
	first := start_index
	for first < len(line) && char_at_is_whitespace(line, first) do first += 1
	if start_index < first do return Range{position.line_number, position.column, position.line_number, first + 1}
	return nil
}

// nil = nothing to delete.
word_operations_delete_word_right :: proc(ctx: Delete_Word_Context, word_navigation_type: Word_Navigation_Type) -> Maybe(Range) {
	if !range_is_empty(ctx.selection) do return ctx.selection.range

	model := ctx.model
	position := selection_get_position(ctx.selection)
	line_count := model.get_line_count(model.data)
	max_column := model.get_line_max_column(model.data, position.line_number)
	// Ignore deleting at end of file
	if position.line_number == line_count && position.column == max_column do return nil
	if ctx.whitespace_heuristics {
		if r, ok := delete_word_right_whitespace(model, position).?; ok do return r
	}

	word, ok := find_next_word_on_line(ctx.word_separators, model, position).?
	to := position
	if word_navigation_type != .Word_End && ok && position.column >= word.start + 1 {
		word, ok = find_next_word_on_line(ctx.word_separators, model, {position.line_number, word.end + 1}).?
	}
	if ok {
		to.column = (word_navigation_type == .Word_End ? word.end : word.start) + 1
	} else if position.column < max_column || position.line_number == line_count {
		to.column = max_column
	} else {
		to.line_number += 1
		word, ok = find_next_word_on_line(ctx.word_separators, model, {to.line_number, 1}).?
		to.column = ok ? word.start + 1 : model.get_line_max_column(model.data, to.line_number)
	}
	return range_from_positions(to, position)
}

// The word is owned by the caller.
word_operations_get_word_at_position :: proc(
	model: ^Text_Model,
	word_separators: string,
	intl_segmenter_locales: []string,
	position: Position,
	allocator := context.allocator,
) -> Maybe(Word_At_Position) {
	separators := get_map_for_word_separators(word_separators, intl_segmenter_locales)
	simple_model := text_model_as_cursor_simple_model(model)
	word, ok := find_previous_word_on_line(separators, simple_model, position).?
	if !ok || word.word_type != .Regular || !touches(word, position) {
		word, ok = find_next_word_on_line(separators, simple_model, position).?
		if !ok || word.word_type != .Regular || !touches(word, position) do return nil
	}
	line := line_content(simple_model, position.line_number)
	return Word_At_Position{base.text_clone(line[word.start:word.end], allocator), word.start + 1, word.end + 1}
}

@(private = "file")
touches :: proc(word: Find_Word_Result, position: Position) -> bool {
	return word.start <= position.column - 1 && position.column - 1 <= word.end
}

word_operations_word :: proc(
	config: ^Cursor_Configuration,
	model: Cursor_Simple_Model,
	cursor: Single_Cursor_State,
	in_selection_mode: bool,
	position: Position,
) -> Single_Cursor_State {
	separators := get_map_for_word_separators(config.word_separators, config.word_segmenter_locales)
	prev, has_prev := find_previous_word_on_line(separators, model, position).?
	next, has_next := find_next_word_on_line(separators, model, position).?
	line_number := position.line_number
	offset := position.column - 1

	if !in_selection_mode {
		// Entering word selection for the first time
		is_touching :: proc(word: Find_Word_Result, offset: int) -> bool {
			if word.start > offset do return false
			// The check for separators is stricter and does not include the end boundary
			return word.word_type == .Regular ? offset <= word.end : offset < word.end
		}
		start_column := has_prev ? prev.end + 1 : 1
		end_column := has_next ? next.start + 1 : model.get_line_max_column(model.data, line_number)
		if has_prev && is_touching(prev, offset) {
			start_column, end_column = prev.start + 1, prev.end + 1
		} else if has_next && is_touching(next, offset) {
			start_column, end_column = next.start + 1, next.end + 1
		}
		start := range_create(line_number, start_column, line_number, end_column)
		return single_cursor_state_create(start, .Word, 0, {line_number, end_column}, 0)
	}

	start_column, end_column := position.column, position.column
	if has_prev && prev.word_type == .Regular && prev.start < offset && offset < prev.end { // inside the previous word
		start_column, end_column = prev.start + 1, prev.end + 1
	} else if has_next && next.word_type == .Regular && next.start < offset && offset < next.end { // inside the next word
		start_column, end_column = next.start + 1, next.end + 1
	}

	selection_start := cursor.selection_start
	column: int
	if range_contains_position(selection_start, position) {
		column = selection_start.end_column
	} else if position_is_before_or_equal(position, range_get_start_position(selection_start)) {
		column = start_column
		if range_contains_position(selection_start, Position{line_number, column}) do column = selection_start.end_column
	} else {
		column = end_column
		if range_contains_position(selection_start, Position{line_number, column}) do column = selection_start.start_column
	}
	return single_cursor_state_move(cursor, true, line_number, column, 0)
}

// nil = nothing to delete.
word_part_operations_delete_word_part_left :: proc(ctx: Delete_Word_Context) -> Maybe(Range) {
	a, has_a := word_operations_delete_word_left(ctx, .Word_Start).?
	b, has_b := word_operations_delete_word_left(ctx, .Word_End).?
	if !has_a || !has_b do return nil // Upstream has too few candidates then
	candidates := [3]Range{a, b, delete_word_part(ctx.model, ctx.selection, move_word_part_left)}
	slice.stable_sort_by(candidates[:], proc(a, b: Range) -> bool {return range_compare_ranges_using_ends(a, b) < 0})
	return candidates[2]
}

// nil = nothing to delete.
word_part_operations_delete_word_part_right :: proc(ctx: Delete_Word_Context) -> Maybe(Range) {
	result := delete_word_part(ctx.model, ctx.selection, move_word_part_right)
	for type in ([2]Word_Navigation_Type{.Word_End, .Word_Start}) {
		r, ok := word_operations_delete_word_right(ctx, type).?
		if ok && range_compare_ranges_using_starts(r, result) <= 0 do result = r
	}
	return result
}

word_part_operations_move_word_part_left :: proc(
	separators: ^Word_Character_Classifier,
	model: Cursor_Simple_Model,
	position: Position,
	has_multicursor: bool,
) -> Position {
	result := move_word_part_left(model, position)
	for type in ([2]Word_Navigation_Type{.Word_Start, .Word_End}) {
		p := word_operations_move_word_left(separators, model, position, type, has_multicursor)
		if position_is_before(result, p) do result = p
	}
	return result
}

word_part_operations_move_word_part_right :: proc(
	separators: ^Word_Character_Classifier,
	model: Cursor_Simple_Model,
	position: Position,
) -> Position {
	result := move_word_part_right(model, position)
	for type in ([2]Word_Navigation_Type{.Word_Start, .Word_End}) {
		p := word_operations_move_word_right(separators, model, position, type)
		if position_is_before(p, result) do result = p
	}
	return result
}
