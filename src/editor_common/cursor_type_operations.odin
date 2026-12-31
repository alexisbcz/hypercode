// Ported from vscode/src/vs/editor/common/cursor/cursorTypeOperations.ts (MIT)
package editor_common

import "hc:base"

// All results and their commands belong to the caller. ok = false means that there is nothing to do.

type_operations_indent :: proc(config: ^Cursor_Configuration, selections: []Selection) -> []I_Command {
	commands := make([]I_Command, len(selections))
	for s, i in selections do commands[i] = shift_command_for_configuration(config, s, false)
	return commands
}

type_operations_outdent :: proc(config: ^Cursor_Configuration, selections: []Selection) -> []I_Command {
	commands := make([]I_Command, len(selections))
	for s, i in selections do commands[i] = shift_command_for_configuration(config, s, true)
	return commands
}

type_operations_paste :: proc(
	config: ^Cursor_Configuration,
	selections: []Selection,
	text: string16,
	paste_on_new_line: bool,
	multicursor_text: []string16,
	is_block := false,
) -> Edit_Operation_Result {
	return paste_operation_get_edits(config, selections, text, paste_on_new_line, multicursor_text, is_block)
}

type_operations_tab :: proc(config: ^Cursor_Configuration, model: ^Text_Model, selections: []Selection) -> []I_Command {
	return tab_operation_get_commands(config, model, selections)
}

type_operations_composition_type :: proc(
	prev_edit_operation_type: Edit_Operation_Type,
	model: ^Text_Model,
	selections: []Selection,
	text: string16,
	replace_prev_char_cnt, replace_next_char_cnt, position_delta: int,
) -> Edit_Operation_Result {
	return composition_operation_get_edits(
		prev_edit_operation_type,
		model,
		selections,
		text,
		replace_prev_char_cnt,
		replace_next_char_cnt,
		position_delta,
	)
}

// This is very similar with typing, but the character is already in the text buffer! Without compositions, it could not be deduced
// what the composition did.
type_operations_composition_end_with_interceptors :: proc(
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	compositions: []Composition_Outcome,
	selections: []Selection,
	auto_closed_characters: []Range,
) -> (
	result: Edit_Operation_Result,
	ok: bool,
) {
	if len(compositions) == 0 do return
	ch := compositions[0].inserted_text
	has_deletion := false
	for c in compositions {
		if c.inserted_text != ch do return // not all selections agree on what was typed
		if len(c.deleted_text) != 0 do has_deletion = true
	}
	// we're only interested in the case where a single character was inserted
	if len(ch) != 1 do return composition_end_overtype_operation_get_edits(config, compositions)

	if has_deletion {
		// Check if this could have been a surround selection
		if !should_surround_char(config, ch) do return
		close_character := config.surrounding_pairs[ch] or_return
		for c in compositions {
			// more text was deleted than was selected, so this could not have been a surround selection
			if c.deleted_selection_start != 0 || c.deleted_selection_end != len(c.deleted_text) do return
			if is_only_blanks(c.deleted_text) do return // deleted text was only whitespace
			if is_quote(ch) && is_quote(c.deleted_text) do return // deleted text was a quote
		}
		for s in selections do if !range_is_empty(s) do return
		if len(selections) != len(compositions) do return

		commands := make([]I_Command, len(selections))
		for s, i in selections {
			commands[i] = composition_surround_selection_command_create(
				selection_get_position(s),
				compositions[i].deleted_text,
				close_character,
			)
		}
		return {type = .Typing_Other, commands = commands, should_push_stack_element_before = true}, true
	}

	result, ok = auto_closing_overtype_with_interceptors_operation_get_edits(config, model, selections, auto_closed_characters, ch)
	if ok do return
	result, ok = auto_closing_open_char_type_operation_get_edits(config, model, selections, ch, true, false)
	if ok do return
	return composition_end_overtype_operation_get_edits(config, compositions)
}

@(private = "file")
is_only_blanks :: proc(text: string16) -> bool {
	for unit in base.text_units(text) do if unit != ' ' && unit != '\t' do return false
	return len(text) > 0
}

type_operations_type_with_interceptors :: proc(
	is_doing_composition: bool,
	prev_edit_operation_type: Edit_Operation_Type,
	config: ^Cursor_Configuration,
	model: ^Text_Model,
	selections: []Selection,
	auto_closed_characters: []Range,
	ch: string16,
) -> Edit_Operation_Result {
	if r, ok := enter_operation_get_edits(config, model, selections, ch, is_doing_composition); ok do return r
	if r, ok := auto_indent_operation_get_edits(config, model, selections, ch, is_doing_composition); ok do return r
	if r, ok := auto_closing_overtype_operation_get_edits(prev_edit_operation_type, config, model, selections, auto_closed_characters, ch); ok {
		return r
	}
	if r, ok := auto_closing_open_char_type_operation_get_edits(config, model, selections, ch, false, is_doing_composition); ok do return r
	if r, ok := surround_selection_operation_get_edits(config, model, selections, ch, is_doing_composition); ok do return r
	if r, ok := interceptor_electric_char_operation_get_edits(prev_edit_operation_type, config, model, selections, ch, is_doing_composition); ok {
		return r
	}
	return simple_character_type_operation_get_edits(config, prev_edit_operation_type, selections, ch, is_doing_composition)
}

type_operations_type_without_interceptors :: proc(
	prev_edit_operation_type: Edit_Operation_Type,
	selections: []Selection,
	str: string16,
) -> Edit_Operation_Result {
	return type_without_interceptors_operation_get_edits(prev_edit_operation_type, selections, str)
}

// What a composition did to one line. Offsets are relative to the start of the changed text.
Composition_Outcome :: struct {
	deleted_text:             string16,
	deleted_selection_start:  int,
	deleted_selection_end:    int,
	inserted_text:            string16,
	inserted_selection_start: int,
	inserted_selection_end:   int,
	inserted_text_range:      Range,
}
