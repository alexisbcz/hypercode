// Ported from vscode/src/vs/editor/common/cursor/cursorTypeEditOperations.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"
import "core:time"
import "hc:base"

// All results and their commands belong to the caller. ok = false means that the operation does not apply.

@(private = "file")
concat :: proc(parts: ..string16) -> string16 {
	return base.text_join(parts, "", context.temp_allocator)
}

@(private = "file")
char_at :: proc(s: string16, index: int) -> string16 {
	return index >= 0 && index < len(s) ? s[index:index + 1] : ""
}

@(private = "file")
substring :: proc(s: string16, start, end: int) -> string16 {
	from, to := clamp(start, 0, len(s)), clamp(end, 0, len(s))
	return s[min(from, to):max(from, to)]
}

@(private = "file")
normalize :: proc(config: ^Cursor_Configuration, indentation: string16) -> string16 {
	return cursor_configuration_normalize_indentation(config, indentation, context.temp_allocator)
}

@(private = "file")
is_overtype :: proc(config: ^Cursor_Configuration) -> bool {
	return cursor_configuration_input_mode(config) == .Overtype
}

@(private = "file")
indent_converter :: proc(config: ^Cursor_Configuration) -> Indent_Converter {
	return {
		data = config,
		shift_indent = proc(data: rawptr, indentation: string16) -> string16 {
			return shift_indent((^Cursor_Configuration)(data), indentation, 1, context.temp_allocator)
		},
		unshift_indent = proc(data: rawptr, indentation: string16) -> string16 {
			return unshift_indent((^Cursor_Configuration)(data), indentation, 1, context.temp_allocator)
		},
		normalize_indentation = proc(data: rawptr, indentation: string16) -> string16 {
			return normalize((^Cursor_Configuration)(data), indentation)
		},
	}
}

// ---------------------------------------------------------------------------------------------------------------------

auto_indent_operation_get_edits :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	ch: string16,
	is_doing_composition: bool,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if is_doing_composition || config.auto_indent < .Full do return
	for s in selections {
		if !tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, s.end_line_number) do return
	}

	indentations := make([]string16, len(selections), context.temp_allocator)
	for s, i in selections do indentations[i] = find_actual_indentation_for_selection(config, model, s, ch) or_return
	pair, has_pair := auto_closing_open_char_type_operation_get_auto_closing_pair(config, model, selections, ch, false)
	auto_close_with_undo_stop := has_pair && len(pair.open) > len(ch)

	commands := make([]I_Command, len(selections))
	for s, i in selections {
		if has_pair && !auto_close_with_undo_stop {
			// Apply both auto closing pair edits and auto indentation edits
			range, text := edit_from_indentation_and_selection(config, model, indentations[i], s, "")
			commands[i] = type_with_indentation_and_auto_closing_command_create(range, text, s, ch, pair.close)
		} else {
			// Apply only auto indentation edits
			range, text := edit_from_indentation_and_selection(config, model, indentations[i], s, ch)
			commands[i] = type_command(range, text, false)
		}
	}
	if auto_close_with_undo_stop {
		return auto_closing_open_char_type_operation_type_and_auto_close_with_undo_stop(model, commands, ch, pair.close), true
	}
	return {type = .Typing_Other, commands = commands, should_push_stack_element_before = true}, true
}

@(private = "file")
find_actual_indentation_for_selection :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selection: Selection,
	ch: string16,
) -> (
	indentation: string16,
	ok: bool,
) {
	indentation = get_indent_action_for_type(
		config,
		model,
		selection,
		ch,
		indent_converter(config),
		config.language_configuration_service,
	) or_return
	current := get_indentation_at_position(model, selection.start_line_number, selection.start_column)
	return indentation, indentation != normalize(config, current)
}

@(private = "file")
edit_from_indentation_and_selection :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	indentation: string16,
	selection: Selection,
	ch: string16,
) -> (
	range: Range,
	text: string16,
) {
	line_number := selection.start_line_number
	first_column := text_model_get_line_first_non_whitespace_column(model, line_number)
	before: string16
	if first_column != 0 {
		before = substring(text_model_get_line_content(model, line_number), first_column - 1, selection.start_column - 1)
	}
	return {line_number, 1, selection.end_line_number, selection.end_column}, concat(normalize(config, indentation), before, ch)
}

// ---------------------------------------------------------------------------------------------------------------------

// Types over a closing character.
auto_closing_overtype_operation_get_edits :: proc(
	prev_edit_operation_type: Edit_Operation_Type,
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	auto_closed_characters: []Range,
	ch: string16,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if !is_auto_closing_overtype(config, model, selections, auto_closed_characters, ch) do return
	result.type = .Typing_Other
	result.commands = replace_next_character(selections, ch)
	result.should_push_stack_element_before = should_push_stack_element_between(prev_edit_operation_type, .Typing_Other)
	return result, true
}

@(private = "file")
replace_next_character :: proc(selections: []Selection, text: string16) -> []I_Command {
	commands := make([]I_Command, len(selections))
	for s, i in selections {
		p := selection_get_position(s)
		commands[i] = replace_command_create({p.line_number, p.column, p.line_number, p.column + 1}, text)
	}
	return commands
}

// For the end of a composition.
auto_closing_overtype_with_interceptors_operation_get_edits :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	auto_closed_characters: []Range,
	ch: string16,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if !is_auto_closing_overtype(config, model, selections, auto_closed_characters, ch) do return
	// Unfortunately, the close character is at this point "doubled", so we need to delete it...
	return {type = .Typing_Other, commands = replace_next_character(selections, ""), should_push_stack_element_before = true}, true
}

// ---------------------------------------------------------------------------------------------------------------------

// Texts are borrowed from the language configuration.
Auto_Closing_Open_Close :: struct {
	open:  string16,
	close: string16,
}

auto_closing_open_char_type_operation_get_edits :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	ch: string16,
	ch_is_already_typed, is_doing_composition: bool,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if is_doing_composition do return
	pair := auto_closing_open_char_type_operation_get_auto_closing_pair(config, model, selections, ch, ch_is_already_typed) or_return
	commands := make([]I_Command, len(selections))
	if !ch_is_already_typed && len(pair.open) > len(ch) {
		for s, i in selections do commands[i] = type_command(s, ch, false)
		return auto_closing_open_char_type_operation_type_and_auto_close_with_undo_stop(model, commands, ch, pair.close), true
	}
	for s, i in selections do commands[i] = type_with_auto_closing_command_create(s, ch, !ch_is_already_typed, pair.close)
	return {type = .Typing_Other, commands = commands, should_push_stack_element_before = true}, true
}

// Executes `type_commands`, which type `ch`, and then inserts `auto_closing_pair_close` after `ch` with an undo stop in between.
// This way, undo first removes only the auto-closed characters and keeps a typed multi-character opening pair (e.g. `begin`).
// The result has to be executed right away: the data of its follow_up is in the temp allocator.
auto_closing_open_char_type_operation_type_and_auto_close_with_undo_stop :: proc(
	model: ^Text_Model,
	type_commands: []I_Command,
	ch, auto_closing_pair_close: string16,
) -> Edit_Operation_Result {
	Data :: struct {
		model:               ^Text_Model,
		expected_version_id: int,
		count:               int,
		ch:                  string16,
		close:               string16,
	}
	data := new(Data, context.temp_allocator)
	data^ = {
		model               = model,
		expected_version_id = text_model_get_version_id(model) + 1,
		count               = len(type_commands),
		ch                  = base.text_clone(ch, context.temp_allocator),
		close               = base.text_clone(auto_closing_pair_close, context.temp_allocator),
	}
	return {
		type = .Typing_Other,
		commands = type_commands,
		should_push_stack_element_before = true,
		should_push_stack_element_after = true,
		follow_up = {data, proc(data: rawptr, selections: []Selection) -> (result: Edit_Operation_Result, ok: bool) {
			d := (^Data)(data)
			if text_model_get_version_id(d.model) != d.expected_version_id || len(selections) != d.count do return
			for s in selections {
				if !range_is_empty(s) || s.position_column <= len(d.ch) do return
				line := text_model_get_line_content(d.model, s.position_line_number)
				if substring(line, s.position_column - len(d.ch) - 1, s.position_column - 1) != d.ch do return
			}
			commands := make([]I_Command, len(selections))
			for s, i in selections do commands[i] = type_with_auto_closing_command_create(s, d.ch, false, d.close)
			return {type = .Typing_Other, commands = commands}, true
		}},
	}
}

// Returns the auto-closing pair whose opening ends with `ch`, together with the closing characters to insert.
auto_closing_open_char_type_operation_get_auto_closing_pair :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	ch: string16,
	ch_is_already_typed: bool,
) -> (
	result: Auto_Closing_Open_Close,
	ok: bool,
) {
	for s in selections do if !range_is_empty(s) do return

	// This is called both when typing (regularly) and when composition ends. This means that we need to work with a text buffer
	// where sometimes `ch` is not there (it is being typed right now) or with a text buffer where `ch` has already been typed.
	//
	// In order to avoid adding checks for `ch_is_already_typed` in all places, we will work with two conceptual positions, the
	// position before `ch` and the position after `ch`.
	typed_length := ch_is_already_typed ? len(ch) : 0

	// Find the longest auto-closing open pair in case of multiple ending in `ch`
	// e.g. when having [f","] and [","], it picks [f","] if the character before is f
	pair := find_auto_closing_pair_open(config, model, selections, typed_length, ch)
	if pair == nil do return

	auto_close_config: Editor_Auto_Closing_Strategy
	auto_close_before: Should_Auto_Close
	should_check_bracket_balance := false
	if is_quote(ch) {
		auto_close_config = config.auto_closing_quotes
		auto_close_before = config.should_auto_close_before.quote
	} else if len(config.block_comment_start_token) > 0 && base.text_includes(pair.open, config.block_comment_start_token) {
		auto_close_config = config.auto_closing_comments
		auto_close_before = config.should_auto_close_before.comment
	} else {
		auto_close_config = config.auto_closing_brackets
		auto_close_before = config.should_auto_close_before.bracket
		should_check_bracket_balance = true
	}
	if auto_close_config == .Never do return

	// Sometimes, it is possible to have two auto-closing pairs that have a containment relationship
	// e.g. when having [(,)] and [(*,*)]
	// - when typing (, the resulting state is (|)
	// - when typing *, the desired resulting state is (*|*), not (*|*))
	contained_pair := find_contained_auto_closing_pair(config, pair)
	contained_pair_close: string16 = contained_pair != nil ? contained_pair.close : ""
	is_contained_pair_present := true

	for s in selections {
		line_number := s.position_line_number
		after_column := s.position_column
		before_column := after_column - typed_length
		line_text := text_model_get_line_content(model, line_number)
		line_before := substring(line_text, 0, before_column - 1)
		line_after := substring(line_text, after_column - 1, len(line_text))

		if !base.text_starts_with(line_after, contained_pair_close) do is_contained_pair_present = false

		// Only consider auto closing the pair if an allowed character follows or if another autoclosed pair closing brace follows
		if len(line_after) > 0 && !is_before_closing_brace(config, line_after) && !should_auto_close(auto_close_before, line_after[:1]) {
			return
		}
		if should_check_bracket_balance &&
		   auto_close_config != .Always && // When 'always', always insert the closing bracket
		   !ch_is_already_typed && // Need to check character is not already typed so brackets are still imbalanced
		   bracket_pairs_text_model_part_has_unmatched_closing_bracket_after(
			   model.bracket_pairs,
			   {line_number, before_column},
			   pair.open,
		   ) {
			return
		}
		// Do not auto-close ' or " after a word character
		if len(pair.open) == 1 && (ch == "'" || ch == "\"") && auto_close_config != .Always && len(line_before) > 0 {
			separators := get_map_for_word_separators(config.word_separators, nil)
			before := base.text_char_code_at(line_before, len(line_before) - 1)
			if character_classifier_get(&separators.classifier, before) == .Regular do return
		}
		// Do not force tokenization
		if !tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, line_number) do return
		tokenization_text_model_part_force_tokenization(model.tokenization, line_number)
		line_tokens := tokenization_text_model_part_get_line_tokens(model.tokenization, line_number)
		scoped := create_scoped_line_tokens(line_tokens, before_column - 1)
		if !standard_auto_closing_pair_conditional_should_auto_close(pair, scoped, before_column - scoped.first_char_offset) do return

		// Typing for example a quote could either start a new string, in which case auto-closing is desirable or it could end a
		// previously started string, in which case auto-closing is not desirable.
		//
		// In certain cases, it is really not possible to look at the previous token to determine what would happen. That's why we do
		// something really unusual, we pretend to type a different character and ask the tokenizer what the outcome of doing that
		// is: after typing a neutral character, are we in a string (i.e. the quote would most likely end a string) or not?
		if neutral, found := standard_auto_closing_pair_conditional_find_neutral_character(pair); found {
			token_type := tokenization_text_model_part_get_token_type_if_inserting_character(
				model.tokenization,
				line_number,
				before_column,
				neutral,
			)
			if !standard_auto_closing_pair_conditional_is_ok(pair, token_type) do return
		}
	}

	close := pair.close
	if is_contained_pair_present do close = close[:len(close) - len(contained_pair_close)]
	return {pair.open, close}, true
}

// Find another auto-closing pair that is contained by the one passed in.
//
// e.g. when having [(,)] and [(*,*)] as auto-closing pairs this will find [(,)] as a containment pair for [(*,*)]
@(private = "file")
find_contained_auto_closing_pair :: proc(
	config: ^Cursor_Configuration,
	pair: ^Standard_Auto_Closing_Pair_Conditional,
) -> (
	result: ^Standard_Auto_Closing_Pair_Conditional,
) {
	if len(pair.open) <= 1 do return
	// get candidates with the same last character as close
	// Odin dev-2026-09 crashes when a loop goes directly over a missing entry of a map of dynamic arrays; so always copy first
	candidates := config.auto_closing_pairs.auto_closing_pairs_close_by_end[char_at(pair.close, len(pair.close) - 1)]
	for candidate in candidates {
		if candidate.open == pair.open do continue
		if !base.text_includes(pair.open, candidate.open) || !base.text_ends_with(pair.close, candidate.close) do continue
		if result == nil || len(candidate.open) > len(result.open) do result = candidate
	}
	return
}

// Determine if typing `ch` at all positions in the `model` results in an auto closing open sequence being typed. The positions are
// `typed_length` before the cursors.
//
// Auto closing open sequences can consist of multiple characters, which can lead to ambiguities. In such a case, the longest
// auto-closing open sequence is returned.
@(private = "file")
find_auto_closing_pair_open :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	typed_length: int,
	ch: string16,
) -> (
	result: ^Standard_Auto_Closing_Pair_Conditional,
) {
	candidates := config.auto_closing_pairs.auto_closing_pairs_open_by_end[ch]
	next_candidate: for candidate in candidates {
		if result != nil && len(candidate.open) <= len(result.open) do continue
		for s in selections {
			line := text_model_get_line_content(model, s.position_line_number)
			prefix := substring(line, 0, s.position_column - typed_length - 1)
			before := candidate.open[:len(candidate.open) - len(ch)]
			if !base.text_ends_with(prefix, before) do continue next_candidate
			if candidate.before_text != nil &&
			   !standard_auto_closing_pair_conditional_should_auto_close_before(candidate, concat(prefix, ch)) {
				continue next_candidate
			}
		}
		result = candidate
	}
	return
}

@(private = "file")
is_before_closing_brace :: proc(config: ^Cursor_Configuration, line_after: string16) -> bool {
	// If the start of line_after can be interpretted as both a starting or ending brace, default to returning false
	next_char := line_after[:1]
	opening, closing := config.auto_closing_pairs.auto_closing_pairs_open_by_start[next_char], config.auto_closing_pairs.auto_closing_pairs_close_by_start[next_char]
	for x in opening {
		if base.text_starts_with(line_after, x.open) do return false
	}
	for x in closing {
		if base.text_starts_with(line_after, x.close) do return true
	}
	return false
}

// ---------------------------------------------------------------------------------------------------------------------

composition_end_overtype_operation_get_edits :: proc(
	config: ^Cursor_Configuration,
	compositions: []Composition_Outcome,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if !is_overtype(config) do return
	commands := make([]I_Command, len(compositions))
	for c, i in compositions do commands[i] = replace_overtype_command_on_composition_end_create(c.inserted_text_range)
	return {type = .Typing_Other, commands = commands, should_push_stack_element_before = true}, true
}

// ---------------------------------------------------------------------------------------------------------------------

surround_selection_operation_get_edits :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	ch: string16,
	is_doing_composition: bool,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if is_doing_composition || !should_surround_char(config, ch) do return
	close_character := config.surrounding_pairs[ch] or_return
	for s in selections do if !can_surround(model, s, is_quote(ch)) do return
	commands := make([]I_Command, len(selections))
	for s, i in selections do commands[i] = surround_selection_command_create(s, ch, close_character)
	return {
			type = .Other,
			commands = commands,
			should_push_stack_element_before = true,
			should_push_stack_element_after = true,
		},
		true
}

@(private = "file")
can_surround :: proc(model: ^Text_Model, s: Selection, is_typing_a_quote_character: bool) -> bool {
	if range_is_empty(s) do return false
	contains_only_whitespace := true
	search: for line_number in s.start_line_number ..= s.end_line_number {
		line := text_model_get_line_content(model, line_number)
		start := line_number == s.start_line_number ? s.start_column - 1 : 0
		end := line_number == s.end_line_number ? s.end_column - 1 : len(line)
		for unit in base.text_units(substring(line, start, end)) {
			if unit == ' ' || unit == '\t' do continue
			// this selected text contains something other than whitespace
			contains_only_whitespace = false
			break search
		}
	}
	if contains_only_whitespace do return false
	// Typing a quote character on top of another quote character
	// => disable surround selection type
	if is_typing_a_quote_character && s.start_line_number == s.end_line_number && s.start_column + 1 == s.end_column {
		if is_quote(char_at(text_model_get_line_content(model, s.start_line_number), s.start_column - 1)) do return false
	}
	return true
}

// ---------------------------------------------------------------------------------------------------------------------

// Electric characters make sense only when dealing with a single cursor, as multiple cursors typing brackets for example would
// interfere with bracket matching
interceptor_electric_char_operation_get_edits :: proc(
	prev_edit_operation_type: Edit_Operation_Type,
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	ch: string16,
	is_doing_composition: bool,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if is_doing_composition || config.auto_indent < .Brackets || len(selections) != 1 do return
	selection := selections[0]
	if !tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, selection.end_line_number) do return
	if !range_is_empty(selection) || !cursor_configuration_is_electric_char(config, ch) do return

	position := selection_get_position(selection)
	tokenization_text_model_part_force_tokenization(model.tokenization, position.line_number)
	line_tokens := tokenization_text_model_part_get_line_tokens(model.tokenization, position.line_number)
	action := cursor_configuration_on_electric_character(config, ch, line_tokens, position.column) or_return
	if len(action.match_open_bracket) == 0 do return

	typed_line := concat(line_tokens_get_line_content(line_tokens), ch)
	match := bracket_pairs_text_model_part_find_matching_bracket_up(
		model.bracket_pairs,
		action.match_open_bracket,
		{position.line_number, base.text_last_index_of(typed_line, action.match_open_bracket) + 1},
		500 * time.Millisecond, // give at most 500ms to compute
	) or_return
	// matched something on the same line => no change in indentation
	if match.start_line_number == position.line_number do return

	new_indentation := normalize(config, base.get_leading_whitespace(text_model_get_line_content(model, match.start_line_number)))
	line_text := text_model_get_line_content(model, position.line_number)
	first_column := text_model_get_line_first_non_whitespace_column(model, position.line_number)
	if first_column == 0 do first_column = position.column
	type_text := concat(new_indentation, substring(line_text, first_column - 1, position.column - 1), ch)
	commands := make([]I_Command, 1)
	commands[0] = replace_command_create({position.line_number, 1, position.line_number, position.column}, type_text)
	return {
			type = get_typing_operation(type_text, prev_edit_operation_type),
			commands = commands,
			should_push_stack_element_after = true,
		},
		true
}

// ---------------------------------------------------------------------------------------------------------------------

simple_character_type_operation_get_edits :: proc(
	config: ^Cursor_Configuration,
	prev_edit_operation_type: Edit_Operation_Type,
	selections: []Selection,
	ch: string16,
	is_doing_composition: bool,
) -> Edit_Operation_Result {
	// A simple character type
	return type_everywhere(prev_edit_operation_type, selections, ch, is_overtype(config) && !is_doing_composition)
}

@(private = "file")
type_everywhere :: proc(prev: Edit_Operation_Type, selections: []Selection, text: string16, overtype: bool) -> Edit_Operation_Result {
	type := get_typing_operation(text, prev)
	return {
		type = type,
		commands = replace_everywhere(selections, text, overtype),
		should_push_stack_element_before = should_push_stack_element_between(prev, type),
	}
}

@(private = "file")
replace_everywhere :: proc(selections: []Selection, text: string16, overtype: bool) -> []I_Command {
	create := overtype ? replace_overtype_command_create : replace_command_create
	commands := make([]I_Command, len(selections))
	for s, i in selections do commands[i] = create(s, text, false)
	return commands
}

// ---------------------------------------------------------------------------------------------------------------------

enter_operation_get_edits :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	ch: string16,
	is_doing_composition: bool,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if is_doing_composition || ch != "\n" do return
	commands := make([]I_Command, len(selections))
	for s, i in selections do commands[i] = enter(config, model, false, s)
	return {type = .Typing_Other, commands = commands, should_push_stack_element_before = true}, true
}

@(private = "file")
enter :: proc(config: ^Cursor_Configuration, model: ^Text_Model, keep_position: bool, range: Range) -> I_Command {
	if config.auto_indent == .None do return type_command(range, "\n", keep_position)

	line_text := text_model_get_line_content(model, range.start_line_number)
	line_indentation := substring(base.get_leading_whitespace(line_text), 0, range.start_column - 1)
	if config.auto_indent == .Keep || !tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, range.start_line_number) {
		return type_command(range, concat("\n", normalize(config, line_indentation)), keep_position)
	}

	if r, ok := get_enter_action(config.auto_indent, model, range, config.language_configuration_service); ok {
		switch r.indent_action {
		case .None, .Indent: // Nothing special, or indent once
			return type_command(range, concat("\n", normalize(config, concat(r.indentation, r.append_text))), keep_position)
		case .Indent_Outdent: // Ultra special
			normal_indent := normalize(config, r.indentation)
			increased_indent := normalize(config, concat(r.indentation, r.append_text))
			type_text := concat("\n", increased_indent, "\n", normal_indent)
			if keep_position do return replace_command_without_changing_position_create(range, type_text, true)
			return replace_command_with_offset_cursor_state_create(
				range,
				type_text,
				-1,
				len(increased_indent) - len(normal_indent),
				true,
			)
		case .Outdent:
			actual := unshift_indent(config, r.indentation, 1, context.temp_allocator)
			return type_command(range, concat("\n", normalize(config, concat(actual, r.append_text))), keep_position)
		}
	}

	if config.auto_indent >= .Full {
		service := config.language_configuration_service
		if ir, ok := get_indent_for_enter(config.auto_indent, model, range, indent_converter(config), service); ok {
			end := range_get_end_position(range)
			simple_model := text_model_as_cursor_simple_model(model)
			old_end_view_column := cursor_configuration_visible_column_from_column(config, simple_model, end)
			first := base.first_non_whitespace_index(text_model_get_line_content(model, end.line_number))
			new_end := first >= 0 ? max(end.column, first + 1) : text_model_get_line_max_column(model, end.line_number)
			new_range := range_set_end_position(range, end.line_number, new_end)
			after_enter := normalize(config, ir.after_enter)
			text := concat("\n", after_enter)
			if keep_position do return replace_command_without_changing_position_create(new_range, text, true)
			offset := 0
			if end.column <= first + 1 {
				if !config.insert_spaces {
					old_end_view_column = (old_end_view_column + config.indent_size - 1) / config.indent_size
				}
				offset = min(old_end_view_column + 1 - len(after_enter) - 1, 0)
			}
			return replace_command_with_offset_cursor_state_create(new_range, text, 0, offset, true)
		}
	}
	return type_command(range, concat("\n", normalize(config, line_indentation)), keep_position)
}

enter_operation_line_insert_before :: proc(config: ^Cursor_Configuration, model: ^Text_Model, selections: []Selection) -> []I_Command {
	if model == nil do return nil
	commands := make([]I_Command, len(selections))
	for s, i in selections {
		if s.position_line_number == 1 {
			commands[i] = replace_command_without_changing_position_create({1, 1, 1, 1}, "\n")
			continue
		}
		line_number := s.position_line_number - 1
		end := Position{line_number, text_model_get_line_max_column(model, line_number)}
		commands[i] = enter(config, model, false, range_from_positions(end))
	}
	return commands
}

enter_operation_line_insert_after :: proc(config: ^Cursor_Configuration, model: ^Text_Model, selections: []Selection) -> []I_Command {
	if model == nil do return nil
	commands := make([]I_Command, len(selections))
	for s, i in selections {
		end := Position{s.position_line_number, text_model_get_line_max_column(model, s.position_line_number)}
		commands[i] = enter(config, model, false, range_from_positions(end))
	}
	return commands
}

enter_operation_line_break_insert :: proc(config: ^Cursor_Configuration, model: ^Text_Model, selections: []Selection) -> []I_Command {
	commands := make([]I_Command, len(selections))
	for s, i in selections do commands[i] = enter(config, model, true, s)
	return commands
}

// ---------------------------------------------------------------------------------------------------------------------

paste_operation_get_edits :: proc(
	config: ^Cursor_Configuration,
	selections: []Selection,
	text: string16,
	paste_on_new_line: bool,
	multicursor_text: []string16,
	is_block := false,
) -> Edit_Operation_Result {
	overtype := config.overtype_on_paste && is_overtype(config)
	commands: []I_Command
	if is_block && config.multi_cursor_paste == .Spread && len(selections) == 1 {
		commands = make([]I_Command, 1)
		lines := base.split_lines(text, context.temp_allocator)
		commands[0] = column_selection_paste_command_create(selections[0], lines, config.tab_size, overtype)
	} else if texts, ok := distribute_paste_to_cursors(config, selections, text, paste_on_new_line, multicursor_text); ok {
		sorted := slice.clone(selections, context.temp_allocator)
		slice.stable_sort_by(sorted, proc(a, b: Selection) -> bool {return range_compare_ranges_using_starts(a, b) < 0})
		commands = make([]I_Command, len(selections))
		create := overtype ? replace_overtype_command_create : replace_command_create
		for s, i in sorted do commands[i] = create(s, texts[i], false)
	} else {
		commands = simple_paste(selections, text, paste_on_new_line, overtype)
	}
	return {
		type = .Other,
		commands = commands,
		should_push_stack_element_before = true,
		should_push_stack_element_after = true,
	}
}

// One text per cursor.
@(private = "file")
distribute_paste_to_cursors :: proc(
	config: ^Cursor_Configuration,
	selections: []Selection,
	text: string16,
	paste_on_new_line: bool,
	multicursor_text: []string16,
) -> (
	texts: []string16,
	ok: bool,
) {
	if len(selections) == 1 do return
	if len(multicursor_text) > 0 && len(multicursor_text) == len(selections) do return multicursor_text, true
	if paste_on_new_line || config.multi_cursor_paste != .Spread do return

	// Try to spread the pasted text in case the line count matches the cursor count. Remove trailing \n and \r if present
	rest := text
	if base.text_ends_with(rest, "\n") do rest = rest[:len(rest) - 1]
	if base.text_ends_with(rest, "\r") do rest = rest[:len(rest) - 1]
	lines := base.split_lines(rest, context.temp_allocator)
	return lines, len(lines) == len(selections)
}

@(private = "file")
simple_paste :: proc(selections: []Selection, text: string16, paste_on_new_line, overtype: bool) -> []I_Command {
	on_new_line := paste_on_new_line && base.text_index_of(text, "\n") == len(text) - 1
	commands := make([]I_Command, len(selections))
	create := overtype ? replace_overtype_command_create : replace_command_create
	for s, i in selections {
		if !range_is_empty(s) do on_new_line = false
		if on_new_line {
			// Paste entire line at the beginning of line
			start := range_from_positions({s.position_line_number, 1})
			commands[i] = replace_command_that_preserves_selection_create(start, text, s, true)
		} else {
			commands[i] = create(s, text, false)
		}
	}
	return commands
}

// ---------------------------------------------------------------------------------------------------------------------

composition_operation_get_edits :: proc(
	prev_edit_operation_type: Edit_Operation_Type,
	model: ^Text_Model,
	selections: []Selection,
	text: string16,
	replace_prev_char_cnt, replace_next_char_cnt, position_delta: int,
) -> Edit_Operation_Result {
	commands := make([]I_Command, len(selections))
	for s, i in selections {
		// looks like https://github.com/microsoft/vscode/issues/2773
		// where a cursor operation occurred before a canceled composition
		// => ignore composition
		if !range_is_empty(s) do continue
		pos := selection_get_position(s)
		start_column := max(1, pos.column - replace_prev_char_cnt)
		end_column := min(text_model_get_line_max_column(model, pos.line_number), pos.column + replace_next_char_cnt)
		range := range_create(pos.line_number, start_column, pos.line_number, end_column)
		commands[i] = replace_command_with_offset_cursor_state_create(range, text, 0, position_delta)
	}
	return {
		type = .Typing_Other,
		commands = commands,
		should_push_stack_element_before = should_push_stack_element_between(prev_edit_operation_type, .Typing_Other),
	}
}

type_without_interceptors_operation_get_edits :: proc(
	prev_edit_operation_type: Edit_Operation_Type,
	selections: []Selection,
	str: string16,
) -> Edit_Operation_Result {
	return type_everywhere(prev_edit_operation_type, selections, str, false)
}

// ---------------------------------------------------------------------------------------------------------------------

tab_operation_get_commands :: proc(config: ^Cursor_Configuration, model: ^Text_Model, selections: []Selection) -> []I_Command {
	commands := make([]I_Command, len(selections))
	for s, i in selections do commands[i] = tab_command(config, model, s)
	return commands
}

@(private = "file")
tab_command :: proc(config: ^Cursor_Configuration, model: ^Text_Model, s: Selection) -> I_Command {
	line_number := s.start_line_number
	if range_is_empty(s) {
		line_text := text_model_get_line_content(model, line_number)
		is_blank := len(base.text_trim_start(line_text)) == 0
		if is_blank && tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, line_number) {
			line_end_column := len(line_text) + 1
			good_indent := good_indent_for_line(config, model, line_number)
			possible_type_text := normalize(config, len(good_indent) > 0 ? good_indent : "\t")
			if !base.text_starts_with(text_model_get_line_content(model, line_number), possible_type_text) {
				return replace_command_create({line_number, 1, line_number, line_end_column}, possible_type_text, true)
			}
		}
		return replace_jump_to_next_indent(config, model, s, true)
	}
	if line_number == s.end_line_number &&
	   (s.start_column != 1 || s.end_column != text_model_get_line_max_column(model, line_number)) {
		// This is a single line selection that is not the entire line
		return replace_jump_to_next_indent(config, model, s, false)
	}
	return shift_command_for_configuration(config, s, false)
}

// The command to indent or outdent the lines of a selection.
shift_command_for_configuration :: proc(config: ^Cursor_Configuration, selection: Selection, is_unshift: bool) -> I_Command {
	return shift_command_create(
		selection,
		{
			is_unshift = is_unshift,
			tab_size = config.tab_size,
			indent_size = config.indent_size,
			insert_spaces = config.insert_spaces,
			use_tab_stops = config.use_tab_stops,
			auto_indent = config.auto_indent,
		},
		config.language_configuration_service,
	)
}

// "" = none.
@(private = "file")
good_indent_for_line :: proc(config: ^Cursor_Configuration, model: ^Text_Model, line_number: int) -> string16 {
	service := config.language_configuration_service
	virtual_model := virtual_model_from_text_model(model)
	if inherited, ok := get_inherit_indent_for_line(config.auto_indent, virtual_model, line_number, service, false); ok {
		if !inherited.indent do return inherited.indentation
		return normalize(config, shift_indent(config, inherited.indentation, 1, context.temp_allocator))
	}
	last_line_number := line_number - 1
	for last_line_number >= 1 && text_model_get_line_last_non_whitespace_column(model, last_line_number) == 0 do last_line_number -= 1
	if last_line_number < 1 do return "" // No previous line with content found
	end := Position{last_line_number, text_model_get_line_max_column(model, last_line_number)}
	action, ok := get_enter_action(config.auto_indent, model, range_from_positions(end), service)
	return ok ? concat(action.indentation, action.append_text) : ""
}

@(private = "file")
replace_jump_to_next_indent :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selection: Selection,
	inserts_auto_whitespace: bool,
) -> I_Command {
	if !config.insert_spaces do return replace_command_create(selection, "\t", inserts_auto_whitespace)
	start := range_get_start_position(selection)
	visible_column := cursor_configuration_visible_column_from_column(config, text_model_as_cursor_simple_model(model), start)
	spaces := make([]u16, config.indent_size - visible_column % config.indent_size, context.temp_allocator)
	for &unit in spaces do unit = ' '
	return replace_command_create(selection, string16(spaces), inserts_auto_whitespace)
}

// ---------------------------------------------------------------------------------------------------------------------

// `BaseTypeWithAutoClosingCommand` and its subclasses. For the ranges see type_with_auto_closing_command_get_ranges.
@(private = "file")
Auto_Closing_Command :: struct {
	range:                 Range,
	text:                  string16, // owned
	column_delta:          int,
	open_length:           int,
	close_length:          int,
	has_indentation:       bool,
	indentation_range:     Range,
	indentation_text:      string16, // owned
	has_ranges:            bool, // after the command ran
	close_character_range: Range,
	enclosing_range:       Range,
	allocator:             runtime.Allocator,
}

@(private = "file")
type_with_auto_closing_command_create :: proc(
	range: Range,
	open_character: string16,
	insert_open_character: bool,
	close_character: string16,
) -> I_Command {
	c := new(Auto_Closing_Command)
	c^ = {
		range        = range,
		text         = base.text_join([]string16{insert_open_character ? open_character : "", close_character}, ""),
		column_delta = -len(close_character),
		open_length  = len(open_character),
		close_length = len(close_character),
		allocator    = context.allocator,
	}
	return auto_closing_command(c)
}

@(private = "file")
type_with_indentation_and_auto_closing_command_create :: proc(
	indentation_range: Range,
	indentation_text: string16,
	range: Range,
	open_character, close_character: string16,
) -> I_Command {
	c := new(Auto_Closing_Command)
	c^ = {
		range             = range,
		text              = base.text_join([]string16{open_character, close_character}, ""),
		column_delta      = len(open_character),
		open_length       = len(open_character),
		close_length      = len(close_character),
		has_indentation   = true,
		indentation_range = indentation_range,
		indentation_text  = base.text_clone(indentation_text),
		allocator         = context.allocator,
	}
	return auto_closing_command(c)
}

@(private = "file")
auto_closing_command :: proc(c: ^Auto_Closing_Command) -> I_Command {
	return {
		data = c,
		get_edit_operations = proc(data: rawptr, model: ^Text_Model, builder: Edit_Operation_Builder) {
			c := (^Auto_Closing_Command)(data)
			if c.has_indentation do builder.add_tracked_edit_operation(builder.data, c.indentation_range, c.indentation_text, false)
			builder.add_tracked_edit_operation(builder.data, c.range, c.text, false)
		},
		compute_cursor_state = auto_closing_command_compute_cursor_state,
		destroy = proc(data: rawptr) {
			c := (^Auto_Closing_Command)(data)
			base.text_delete_utf16(c.text, c.allocator)
			base.text_delete_utf16(c.indentation_text, c.allocator)
			free(c, c.allocator)
		},
	}
}

@(private = "file")
auto_closing_command_compute_cursor_state :: proc(data: rawptr, model: ^Text_Model, helper: Cursor_State_Computer_Data) -> Selection {
	c := (^Auto_Closing_Command)(data)
	inverse := helper.get_inverse_edit_operations(helper.data)
	range := inverse[0].range
	if c.has_indentation {
		assert(len(inverse) == 2, "There should be two inverse edit operations!")
		range = range_plus_range(range, inverse[1].range)
	}
	c.close_character_range = range_create(range.start_line_number, range.end_column - c.close_length, range.end_line_number, range.end_column)
	c.enclosing_range = range_create(
		range.start_line_number,
		range.end_column - c.open_length - c.close_length,
		range.end_line_number,
		range.end_column,
	)
	c.has_ranges = true
	return selection_from_positions(position_delta(range_get_end_position(inverse[0].range), 0, c.column_delta))
}

// ok only if the command is one that closed a bracket or quote, and it was executed.
type_with_auto_closing_command_get_ranges :: proc(command: I_Command) -> (close_character_range, enclosing_range: Range, ok: bool) {
	if command.data == nil || command.compute_cursor_state != auto_closing_command_compute_cursor_state do return
	c := (^Auto_Closing_Command)(command.data)
	return c.close_character_range, c.enclosing_range, c.has_ranges
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
get_typing_operation :: proc(typed_text: string16, previous: Edit_Operation_Type) -> Edit_Operation_Type {
	if typed_text != " " do return .Typing_Other
	return previous == .Typing_First_Space || previous == .Typing_Consecutive_Space ? .Typing_Consecutive_Space : .Typing_First_Space
}

@(private = "file")
should_push_stack_element_between :: proc(previous, typing: Edit_Operation_Type) -> bool {
	is_typing :: proc(type: Edit_Operation_Type) -> bool {
		return type == .Typing_Other || type == .Typing_First_Space || type == .Typing_Consecutive_Space
	}
	// Always set an undo stop before non-type operations
	if is_typing(previous) && !is_typing(typing) do return true
	// `abc |d`: No undo stop
	// `abc  |d`: Undo stop
	if previous == .Typing_First_Space do return false
	// Insert undo stop between different operation types
	normalized :: proc(type: Edit_Operation_Type) -> Edit_Operation_Type {
		return type == .Typing_Consecutive_Space ? .Typing_First_Space : type
	}
	return normalized(previous) != normalized(typing)
}

@(private = "file")
is_auto_closing_overtype :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	auto_closed_characters: []Range,
	ch: string16,
) -> bool {
	if config.auto_closing_overtype == .Never do return false
	if ch not_in config.auto_closing_pairs.auto_closing_pairs_close_single_char do return false
	for s in selections {
		if !range_is_empty(s) do return false
		position := selection_get_position(s)
		line_text := text_model_get_line_content(model, position.line_number)
		if char_at(line_text, position.column - 1) != ch do return false
		// Do not over-type quotes after a backslash
		if position.column > 2 && base.text_char_code_at(line_text, position.column - 2) == '\\' && is_quote(ch) do return false
		// Must over-type a closing character typed by the editor
		if config.auto_closing_overtype == .Auto {
			found := false
			for r in auto_closed_characters do if range_get_start_position(r) == position do found = true
			if !found do return false
		}
	}
	return true
}

@(private = "file")
type_command :: proc(range: Range, text: string16, keep_position: bool) -> I_Command {
	if keep_position do return replace_command_without_changing_position_create(range, text, true)
	return replace_command_create(range, text, true)
}

// The indentation one level deeper. Owned by the caller.
shift_indent :: proc(config: ^Cursor_Configuration, indentation: string16, count := 1, allocator := context.allocator) -> string16 {
	column := len(indentation) + (count == 0 ? 1 : count)
	return shift_command_shift_indent(indentation, column, config.tab_size, config.indent_size, config.insert_spaces, allocator)
}

// The indentation one level up. Owned by the caller.
unshift_indent :: proc(config: ^Cursor_Configuration, indentation: string16, count := 1, allocator := context.allocator) -> string16 {
	column := len(indentation) + (count == 0 ? 1 : count)
	return shift_command_unshift_indent(indentation, column, config.tab_size, config.indent_size, config.insert_spaces, allocator)
}

should_surround_char :: proc(config: ^Cursor_Configuration, ch: string16) -> bool {
	if config.auto_surround == .Language_Defined do return true
	return config.auto_surround == (is_quote(ch) ? .Quotes : .Brackets)
}
