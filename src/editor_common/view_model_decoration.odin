// Ported from vscode/src/vs/editor/common/viewModel/viewModelDecoration.ts (MIT)
// The type View_Model_Decoration is in view_model.odin.
package editor_common

is_model_decoration_visible :: proc(model: ^Text_Model, decoration: Model_Decoration) -> bool {
	if decoration.options.hide_in_comment_tokens && is_model_decoration_in_comment(model, decoration) do return false
	if decoration.options.hide_in_string_tokens && is_model_decoration_in_string(model, decoration) do return false
	return true
}

is_model_decoration_in_comment :: proc(model: ^Text_Model, decoration: Model_Decoration) -> bool {
	return all_tokens_in_range_are(model, decoration.range, .Comment)
}

is_model_decoration_in_string :: proc(model: ^Text_Model, decoration: Model_Decoration) -> bool {
	return all_tokens_in_range_are(model, decoration.range, .String)
}

// Whether every token that intersects the range has the given type.
@(private = "file")
all_tokens_in_range_are :: proc(model: ^Text_Model, range: Range, type: Standard_Token_Type) -> bool {
	for line_number in range.start_line_number ..= range.end_line_number {
		line_tokens := tokenization_text_model_part_get_line_tokens(model.tokenization, line_number)
		token_index := 0
		if line_number == range.start_line_number {
			token_index = line_tokens_find_token_index_at_offset(line_tokens, range.start_column - 1)
		}
		for ; token_index < line_tokens_get_count(line_tokens); token_index += 1 {
			if line_number == range.end_line_number {
				if line_tokens_get_start_offset(line_tokens, token_index) > range.end_column - 1 do break
			}
			if line_tokens_get_standard_token_type(line_tokens, token_index) != type do return false
		}
	}
	return true
}
