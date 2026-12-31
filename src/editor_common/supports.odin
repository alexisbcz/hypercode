// Ported from vscode/src/vs/editor/common/languages/supports.ts (MIT)
package editor_common

import "hc:regex"

// A part of a line that has one language, for word lookups.
Line_Word_Scope :: struct {
	offset:          int, // where `text` starts in the line
	text:            string16,
	word_definition: ^regex.Regex,
}

// The word at `column`, if it also touches `original_column`. At a language boundary the word on the right is preferred, then
// the language on the left is tried.
get_word_at_column :: proc(column, original_column: int, data: rawptr, get_scope: proc(data: rawptr, offset: int) -> Line_Word_Scope) -> Maybe(Word_At_Position) {
	lookup :: proc(scope: Line_Word_Scope, column, original_column: int) -> (result: Maybe(Word_At_Position)) {
		word, ok := get_word_at_text(column, scope.word_definition, scope.text, scope.offset).?
		if ok && word.start_column <= original_column && original_column <= word.end_column do result = word
		return
	}
	right := get_scope(data, column - 1)
	if word := lookup(right, column, original_column); word != nil do return word
	if right.offset > 0 && right.offset == column - 1 do return lookup(get_scope(data, right.offset - 1), column, original_column)
	return nil
}

// The tokens around an offset that share its language. A value that borrows the line.
Scoped_Line_Tokens :: struct {
	actual:            Line_Tokens,
	language_id:       string,
	first_token_index: int,
	last_token_index:  int, // exclusive
	first_char_offset: int,
	last_char_offset:  int, // exclusive
}

create_scoped_line_tokens :: proc(tokens: Line_Tokens, offset: int) -> Scoped_Line_Tokens {
	count := line_tokens_get_count(tokens)
	index := line_tokens_find_token_index_at_offset(tokens, offset)
	language_id := line_tokens_get_language_id(tokens, index)
	last := index
	for last + 1 < count && line_tokens_get_language_id(tokens, last + 1) == language_id do last += 1
	first := index
	for first > 0 && line_tokens_get_language_id(tokens, first - 1) == language_id do first -= 1
	return {
		actual = tokens,
		language_id = language_id,
		first_token_index = first,
		last_token_index = last + 1,
		first_char_offset = line_tokens_get_start_offset(tokens, first),
		last_char_offset = line_tokens_get_end_offset(tokens, last),
	}
}

scoped_line_tokens_get_line_content :: proc(t: Scoped_Line_Tokens) -> string16 {
	return line_tokens_get_line_content(t.actual)[t.first_char_offset:t.last_char_offset]
}

scoped_line_tokens_get_word_scope :: proc(t: Scoped_Line_Tokens, service: ^Language_Configuration_Service) -> Line_Word_Scope {
	config := language_configuration_service_get_language_configuration(service, t.language_id)
	return {
		offset = t.first_char_offset,
		text = scoped_line_tokens_get_line_content(t),
		word_definition = resolved_language_configuration_get_word_definition(config),
	}
}

scoped_line_tokens_get_line_length :: proc(t: Scoped_Line_Tokens) -> int {return t.last_char_offset - t.first_char_offset}

// `offset` counts from the start of the scope; the text before the scope is included.
scoped_line_tokens_get_actual_line_content_before :: proc(t: Scoped_Line_Tokens, offset: int) -> string16 {
	content := line_tokens_get_line_content(t.actual)
	return content[:clamp(t.first_char_offset + offset, 0, len(content))]
}

scoped_line_tokens_get_token_count :: proc(t: Scoped_Line_Tokens) -> int {return t.last_token_index - t.first_token_index}

scoped_line_tokens_find_token_index_at_offset :: proc(t: Scoped_Line_Tokens, offset: int) -> int {
	return line_tokens_find_token_index_at_offset(t.actual, offset + t.first_char_offset) - t.first_token_index
}

scoped_line_tokens_get_standard_token_type :: proc(t: Scoped_Line_Tokens, token_index: int) -> Standard_Token_Type {
	return line_tokens_get_standard_token_type(t.actual, token_index + t.first_token_index)
}

scoped_line_tokens_to_view_line_tokens :: proc(t: Scoped_Line_Tokens) -> View_Line_Tokens {
	return line_tokens_slice_and_inflate(t.actual, t.first_char_offset, t.last_char_offset, 0)
}

ignore_brackets_in_token :: proc "contextless" (type: Standard_Token_Type) -> bool {
	return type != .Other
}
