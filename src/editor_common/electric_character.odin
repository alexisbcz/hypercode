// Ported from vscode/src/vs/editor/common/languages/supports/electricCharacter.ts (MIT)
package editor_common

import "core:slice"

import "hc:base"

// The line is indented like the line that holds the bracket which `match_open_bracket` closes.
Electric_Action :: struct {
	match_open_bracket: string16, // the closing bracket, borrowed from the language configuration
}

// The last characters of all closing brackets, without duplicates. `brackets` may be nil. The caller frees the slice only.
bracket_electric_character_support_get_electric_characters :: proc(brackets: ^Rich_Edit_Brackets, allocator := context.allocator) -> []string16 {
	result := make([dynamic]string16, allocator)
	if brackets != nil do for bracket in brackets.brackets do for close in bracket.close {
		last := close[max(0, len(close) - 1):]
		if !slice.contains(result[:], last) do append(&result, last)
	}
	return result[:]
}

// `character` was typed at `column` (1-based, inside `tokens`).
bracket_electric_character_support_on_electric_character :: proc(
	brackets: ^Rich_Edit_Brackets,
	character: string16,
	tokens: Scoped_Line_Tokens,
	column: int,
) -> (
	action: Electric_Action,
	ok: bool,
) {
	if brackets == nil || len(brackets.brackets) == 0 do return
	token_index := scoped_line_tokens_find_token_index_at_offset(tokens, column - 1)
	if ignore_brackets_in_token(scoped_line_tokens_get_standard_token_type(tokens, token_index)) do return

	content := scoped_line_tokens_get_line_content(tokens)
	text := base.text_join([]string16{content[:clamp(column - 1, 0, len(content))], character}, "", context.temp_allocator)
	range := brackets_utils_find_prev_bracket_in_range(brackets.reversed_regex, 1, text, 0, len(text)) or_return
	bracket_text := base.text_to_lower_case(text[range.start_column - 1:range.end_column - 1], context.temp_allocator)
	if brackets.text_is_open_bracket[bracket_text] do return

	before := scoped_line_tokens_get_actual_line_content_before(tokens, range.start_column - 1)
	if len(base.text_trim(before)) > 0 do return // there is other text on the line before the bracket
	for key in brackets.text_is_open_bracket do if key == bracket_text do return {key}, true
	return {base.text_clone(bracket_text, context.temp_allocator)}, true
}
