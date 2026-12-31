// Ported from vscode/src/vs/editor/common/languages/supports/indentationLineProcessor.ts (MIT)
//
// Results are in the temporary allocator: they are only used while a command computes its edits.
package editor_common

import "hc:base"
import "hc:regex"

// Tests the indentation rules on lines without the brackets that are inside strings, comments and regular expressions.
Processed_Indent_Rules_Support :: struct {
	model:                          Virtual_Model,
	indent_rules_support:           ^Indent_Rules_Support,
	language_configuration_service: ^Language_Configuration_Service,
}

// With `new_indentation` the rules see the line with that indentation.
processed_indent_rules_support_should_increase :: proc(s: ^Processed_Indent_Rules_Support, line_number: int, new_indentation: Maybe(string16) = nil) -> bool {
	return indent_rules_support_should_increase(s.indent_rules_support, get_processed_line(s, line_number, new_indentation))
}

processed_indent_rules_support_should_decrease :: proc(s: ^Processed_Indent_Rules_Support, line_number: int, new_indentation: Maybe(string16) = nil) -> bool {
	return indent_rules_support_should_decrease(s.indent_rules_support, get_processed_line(s, line_number, new_indentation))
}

processed_indent_rules_support_should_ignore :: proc(s: ^Processed_Indent_Rules_Support, line_number: int, new_indentation: Maybe(string16) = nil) -> bool {
	return indent_rules_support_should_ignore(s.indent_rules_support, get_processed_line(s, line_number, new_indentation))
}

processed_indent_rules_support_should_indent_next_line :: proc(s: ^Processed_Indent_Rules_Support, line_number: int, new_indentation: Maybe(string16) = nil) -> bool {
	return indent_rules_support_should_indent_next_line(s.indent_rules_support, get_processed_line(s, line_number, new_indentation))
}

// The text around a range with the same brackets removed.
Processed_Token_Context :: struct {
	before_range_processed_tokens:  View_Line_Tokens, // before the range, on its first line
	after_range_processed_tokens:   View_Line_Tokens, // after the range, on its last line
	previous_line_processed_tokens: View_Line_Tokens, // the line above the range
}

indentation_context_processor_get_processed_token_context_around_range :: proc(
	model: ^Text_Model,
	service: ^Language_Configuration_Service,
	range: Range,
) -> Processed_Token_Context {
	return {
		before_range_processed_tokens = processed_tokens_before_range(model, service, range),
		after_range_processed_tokens = processed_tokens_after_range(model, service, range),
		previous_line_processed_tokens = processed_previous_line_tokens(model, service, range),
	}
}

@(private = "file")
line_tokens_of :: proc(model: ^Text_Model, line_number: int) -> Line_Tokens {
	tokenization_text_model_part_force_tokenization(model.tokenization, line_number)
	return tokenization_text_model_part_get_line_tokens(model.tokenization, line_number)
}

@(private = "file")
processed_tokens_before_range :: proc(model: ^Text_Model, service: ^Language_Configuration_Service, range: Range) -> View_Line_Tokens {
	tokens := line_tokens_of(model, range.start_line_number)
	start := 0
	if is_language_different_from_line_start(model, {range.start_line_number, range.start_column}) {
		start = create_scoped_line_tokens(tokens, range.start_column - 1).first_char_offset
	}
	return get_processed_tokens(line_tokens_slice_and_inflate(tokens, start, range.start_column - 1, 0), service)
}

@(private = "file")
processed_tokens_after_range :: proc(model: ^Text_Model, service: ^Language_Configuration_Service, range: Range) -> View_Line_Tokens {
	tokens := line_tokens_of(model, range.end_line_number)
	scoped := create_scoped_line_tokens(tokens, range.end_column - 1)
	return get_processed_tokens(line_tokens_slice_and_inflate(tokens, range.end_column - 1, scoped.last_char_offset, 0), service)
}

@(private = "file")
processed_previous_line_tokens :: proc(model: ^Text_Model, service: ^Language_Configuration_Service, range: Range) -> View_Line_Tokens {
	tokens := line_tokens_of(model, range.start_line_number)
	scoped := create_scoped_line_tokens(tokens, range.start_column - 1)
	empty: View_Line_Tokens
	previous_line_number := range.start_line_number - 1
	// Only if the language of the scope reaches back to the line above
	if previous_line_number == 0 || scoped.first_char_offset != 0 do return empty
	previous := line_tokens_of(model, previous_line_number)
	scoped_at_end := create_scoped_line_tokens(previous, text_model_get_line_max_column(model, previous_line_number) - 1)
	if scoped.language_id != scoped_at_end.language_id do return empty
	return get_processed_tokens(scoped_line_tokens_to_view_line_tokens(scoped_at_end), service)
}

@(private = "file")
get_processed_line :: proc(s: ^Processed_Indent_Rules_Support, line_number: int, new_indentation: Maybe(string16)) -> string16 {
	if s.model.force_tokenization != nil do s.model.force_tokenization(s.model.data, line_number)
	tokens := s.model.get_line_tokens(s.model.data, line_number)
	line := view_line_tokens_get_line_content(get_processed_tokens(tokens, s.language_configuration_service))
	indentation, ok := new_indentation.?
	if !ok do return line
	return base.text_join([]string16{indentation, line[len(base.get_leading_whitespace(line)):]}, "", context.temp_allocator)
}

// Removes the brackets of the language from strings, comments and regular expressions.
@(private = "file")
get_processed_tokens :: proc(tokens: View_Line_Tokens, service: ^Language_Configuration_Service) -> View_Line_Tokens {
	count := view_line_tokens_get_count(tokens)
	if count == 0 do return {}
	config := language_configuration_service_get_language_configuration(service, view_line_tokens_get_language_id(tokens, 0))
	pattern := language_brackets_configuration_get_bracket_reg_exp(config.brackets_new)

	text := make([dynamic]u16, context.temp_allocator)
	processed := tokens.source // the same language ids
	processed.tokens = make([]u32, 2 * count, context.temp_allocator)
	for i in 0 ..< count {
		part := view_line_tokens_get_token_text(tokens, i)
		if ignore_brackets_in_token(view_line_tokens_get_standard_token_type(tokens, i)) do part = remove_matches(part, pattern)
		append(&text, ..base.text_units(part))
		processed.tokens[2 * i] = u32(len(text))
		processed.tokens[2 * i + 1] = view_line_tokens_get_metadata(tokens, i)
	}
	processed.text = string16(text[:])
	return line_tokens_inflate(processed)
}

@(private = "file")
remove_matches :: proc(text: string16, pattern: ^Lazy_Reg_Exp) -> string16 {
	out: [dynamic]u16
	copied, start := 0, 0
	for start <= len(text) {
		match := lazy_reg_exp_exec(pattern, text, start) or_break
		c: regex.Capture = match.captures[0]
		if c.end == c.start {
			start = c.end + 1 // a language without brackets has a pattern that matches the empty text
			if len(match.captures) <= 2 do break
			continue
		}
		if out.allocator.procedure == nil do out = make([dynamic]u16, 0, len(text), context.temp_allocator)
		append(&out, ..base.text_units(text[copied:c.start]))
		copied, start = c.end, c.end
	}
	if copied == 0 do return text
	append(&out, ..base.text_units(text[copied:]))
	return string16(out[:])
}

is_language_different_from_line_start :: proc(model: ^Text_Model, position: Position) -> bool {
	tokens := line_tokens_of(model, position.line_number)
	if line_tokens_get_count(tokens) == 0 do return false
	scoped := create_scoped_line_tokens(tokens, position.column - 1)
	return scoped.first_char_offset != 0 && line_tokens_get_language_id(tokens, 0) != scoped.language_id
}
