// Ported from vscode/src/vs/editor/common/languages/autoIndent.ts (MIT)
//
// Returned texts are in the temporary allocator or borrowed from the model until its next edit.
package editor_common

import "hc:base"

// `IVirtualModel`: a model of which some lines may be replaced. Build it with virtual_model_from_text_model and override
// procedures as needed.
Virtual_Model :: struct {
	data:                         rawptr,
	get_line_tokens:              proc(data: rawptr, line_number: int) -> View_Line_Tokens,
	get_language_id:              proc(data: rawptr) -> string,
	get_language_id_at_position:  proc(data: rawptr, line_number, column: int) -> string,
	force_tokenization:           proc(data: rawptr, line_number: int), // may be nil
	get_line_content:             proc(data: rawptr, line_number: int) -> string16, // borrowed
}

Indent_Converter :: struct {
	data:                  rawptr,
	shift_indent:          proc(data: rawptr, indentation: string16) -> string16, // the result is temporary
	unshift_indent:        proc(data: rawptr, indentation: string16) -> string16,
	normalize_indentation: proc(data: rawptr, indentation: string16) -> string16, // may be nil
}

virtual_model_from_text_model :: proc(model: ^Text_Model) -> Virtual_Model {
	return {
		data = model,
		get_line_tokens = proc(data: rawptr, line_number: int) -> View_Line_Tokens {
			model := cast(^Text_Model)data
			return line_tokens_inflate(tokenization_text_model_part_get_line_tokens(model.tokenization, line_number))
		},
		get_language_id = proc(data: rawptr) -> string {return text_model_get_language_id(cast(^Text_Model)data)},
		get_language_id_at_position = proc(data: rawptr, line_number, column: int) -> string {
			return text_model_get_language_id_at_position(cast(^Text_Model)data, line_number, column)
		},
		force_tokenization = proc(data: rawptr, line_number: int) {
			model := cast(^Text_Model)data
			tokenization_text_model_part_force_tokenization(model.tokenization, line_number)
		},
		get_line_content = proc(data: rawptr, line_number: int) -> string16 {
			return text_model_get_line_content(cast(^Text_Model)data, line_number)
		},
	}
}

@(private = "file")
content_of :: proc(model: Virtual_Model, line_number: int) -> string16 {return model.get_line_content(model.data, line_number)}

@(private = "file")
indentation_of :: proc(model: Virtual_Model, line_number: int) -> string16 {return base.get_leading_whitespace(content_of(model, line_number))}

@(private = "file")
is_blank :: proc(text: string16) -> bool {return len(base.text_trim_start(text)) == 0}

// The nearest line above that is not blank and not ignored by the rules, or
// -1: the border of an embedded language, 0: all lines above are blank or ignored.
@(private = "file")
get_preceding_valid_line :: proc(model: Virtual_Model, line_number: int, rules: ^Processed_Indent_Rules_Support) -> int {
	language_id := model.get_language_id_at_position(model.data, line_number, 0)
	result := -1
	for last := line_number - 1; last >= 1; last -= 1 {
		if model.get_language_id_at_position(model.data, last, 0) != language_id do return result
		if processed_indent_rules_support_should_ignore(rules, last) || is_blank(content_of(model, last)) {
			result = last
			continue
		}
		return last
	}
	return -1
}

Inherited_Indent :: struct {
	indentation: string16,
	indent:      bool, // `action: IndentAction.Indent`: one level deeper than `indentation`
	line:        int, // the line it comes from; 0 = none
}

// The indentation that a line gets from the lines above it. It considers the indentation rules, not the text of the line:
// 1. A line that increases the indentation, or that indents the next line: its indentation, one deeper.
// 2. A line that decreases it: its indentation.
// 3. Otherwise the line itself, if honor_intentional_indent, or the nearest line above that sets the indentation.
get_inherit_indent_for_line :: proc(
	auto_indent: Editor_Auto_Indent_Strategy,
	model: Virtual_Model,
	line_number: int,
	service: ^Language_Configuration_Service,
	honor_intentional_indent := true,
) -> (
	result: Inherited_Indent,
	ok: bool,
) {
	if auto_indent < .Full do return
	support := language_configuration_service_get_language_configuration(service, model.get_language_id(model.data)).indent_rules_support
	if support == nil do return
	rules := Processed_Indent_Rules_Support{model, support, service}

	if line_number <= 1 do return {}, true
	// Use no indent if this is the first non-blank line
	for prior := line_number - 1; prior > 0; prior -= 1 {
		if len(content_of(model, prior)) > 0 do break
		if prior == 1 do return {}, true
	}

	preceding := get_preceding_valid_line(model, line_number, &rules)
	if preceding < 0 do return
	if preceding < 1 do return {}, true

	if processed_indent_rules_support_should_increase(&rules, preceding) || processed_indent_rules_support_should_indent_next_line(&rules, preceding) {
		return {indentation_of(model, preceding), true, preceding}, true
	}
	if processed_indent_rules_support_should_decrease(&rules, preceding) do return {indentation_of(model, preceding), false, preceding}, true

	// `preceding` is not ignored and changes neither the lines after it nor the next one, so it does not affect this line.
	// The correct indentation comes from further up.
	if preceding == 1 do return {indentation_of(model, 1), false, 1}, true

	// The line after the last one above `from` that does not indent its next line.
	start_of_indented_run :: proc(rules: ^Processed_Indent_Rules_Support, from: int) -> int {
		for i := from; i > 0; i -= 1 do if !processed_indent_rules_support_should_indent_next_line(rules, i) do return i + 1
		return 1
	}

	previous := preceding - 1
	metadata := indent_rules_support_get_indent_metadata(support, content_of(model, previous))
	if metadata & {.Increase, .Decrease} == {} && .Indent_Next_Line in metadata {
		line := start_of_indented_run(&rules, previous - 1)
		return {indentation_of(model, line), false, line}, true
	}

	if honor_intentional_indent do return {indentation_of(model, preceding), false, preceding}, true

	// search from `preceding` until we find one whose indent is not temporary
	for i := preceding; i > 0; i -= 1 {
		if processed_indent_rules_support_should_increase(&rules, i) do return {indentation_of(model, i), true, i}, true
		if processed_indent_rules_support_should_indent_next_line(&rules, i) {
			line := start_of_indented_run(&rules, i - 1)
			return {indentation_of(model, line), false, line}, true
		}
		if processed_indent_rules_support_should_decrease(&rules, i) do return {indentation_of(model, i), false, i}, true
	}
	return {indentation_of(model, 1), false, 1}, true
}

// The indentation that `line_number` should have, from the indentation rules and the on-enter rules.
get_good_indent_for_line :: proc(
	auto_indent: Editor_Auto_Indent_Strategy,
	model: Virtual_Model,
	language_id: string,
	line_number: int,
	converter: Indent_Converter,
	service: ^Language_Configuration_Service,
) -> (
	indentation: string16,
	ok: bool,
) {
	if auto_indent < .Full do return
	config := language_configuration_service_get_language_configuration(service, language_id)
	if config.indent_rules_support == nil do return
	rules := Processed_Indent_Rules_Support{model, config.indent_rules_support, service}
	indent := get_inherit_indent_for_line(auto_indent, model, line_number, service) or_return

	if indent.line > 0 {
		// Apply the enter action as long as there are only whitespace lines between inherited line and this line.
		only_blank := true
		for i in indent.line ..< line_number - 1 do if !is_blank(content_of(model, i)) {
			only_blank = false
			break
		}
		if only_blank {
			if enter, has_enter := resolved_language_configuration_on_enter(config, auto_indent, "", content_of(model, indent.line), ""); has_enter {
				indentation = indentation_of(model, indent.line)
				indentation = indentation[:clamp(len(indentation) - enter.remove_text, 0, len(indentation))]
				#partial switch enter.indent_action {
				case .Indent, .Indent_Outdent: indentation = converter.shift_indent(converter.data, indentation)
				case .Outdent: indentation = converter.unshift_indent(converter.data, indentation)
				}
				if processed_indent_rules_support_should_decrease(&rules, line_number) do indentation = converter.unshift_indent(converter.data, indentation)
				if len(enter.append_text) > 0 do indentation = base.text_join([]string16{indentation, enter.append_text}, "", context.temp_allocator)
				return base.get_leading_whitespace(indentation), true
			}
		}
	}

	if processed_indent_rules_support_should_decrease(&rules, line_number) {
		return indent.indentation if indent.indent else converter.unshift_indent(converter.data, indent.indentation), true
	}
	return converter.shift_indent(converter.data, indent.indentation) if indent.indent else indent.indentation, true
}

Indent_For_Enter :: struct {
	before_enter: string16,
	after_enter:  string16,
}

get_indent_for_enter :: proc(
	auto_indent: Editor_Auto_Indent_Strategy,
	model: ^Text_Model,
	range: Range,
	converter: Indent_Converter,
	service: ^Language_Configuration_Service,
) -> (
	result: Indent_For_Enter,
	ok: bool,
) {
	if auto_indent < .Full do return
	language_id := text_model_get_language_id_at_position(model, range.start_line_number, range.start_column)
	support := language_configuration_service_get_language_configuration(service, language_id).indent_rules_support
	if support == nil do return

	around := indentation_context_processor_get_processed_token_context_around_range(model, service, range)
	before_enter_indent := base.get_leading_whitespace(view_line_tokens_get_line_content(around.before_range_processed_tokens))
	modified := Modified_Line_Model{virtual_model_from_text_model(model), range.start_line_number, around.before_range_processed_tokens}
	language_differs := is_language_different_from_line_start(model, {range.start_line_number, range.start_column})
	current_line_indent := base.get_leading_whitespace(text_model_get_line_content(model, range.start_line_number))

	before := current_line_indent if language_differs else before_enter_indent
	action, has_action := get_inherit_indent_for_line(auto_indent, modified_line_model(&modified), range.start_line_number + 1, service)
	if !has_action do return {before, before}, true

	after := current_line_indent if language_differs else action.indentation
	if action.indent do after = converter.shift_indent(converter.data, after)
	if indent_rules_support_should_decrease(support, view_line_tokens_get_line_content(around.after_range_processed_tokens)) {
		after = converter.unshift_indent(converter.data, after)
	}
	return {before, after}, true
}

// The new indentation of the line when typing `ch` at `range`, if typing it makes the line match the decrease pattern.
// Intentional indentation stays: if the line does not match afterwards, or did before, there is no result.
get_indent_action_for_type :: proc(
	cursor_config: ^Cursor_Configuration,
	model: ^Text_Model,
	range: Range,
	ch: string16,
	converter: Indent_Converter,
	service: ^Language_Configuration_Service,
) -> (
	indentation: string16,
	ok: bool,
) {
	auto_indent := cursor_config.auto_indent
	if auto_indent < .Full do return
	// the rules do not work on a line with mixed languages
	if is_language_different_from_line_start(model, {range.start_line_number, range.start_column}) do return
	language_id := text_model_get_language_id_at_position(model, range.start_line_number, range.start_column)
	support := language_configuration_service_get_language_configuration(service, language_id).indent_rules_support
	if support == nil do return

	around := indentation_context_processor_get_processed_token_context_around_range(model, service, range)
	before_text := view_line_tokens_get_line_content(around.before_range_processed_tokens)
	after_text := view_line_tokens_get_line_content(around.after_range_processed_tokens)
	text := base.text_join([]string16{before_text, after_text}, "", context.temp_allocator)
	text_with_character := base.text_join([]string16{before_text, ch, after_text}, "", context.temp_allocator)
	virtual_model := virtual_model_from_text_model(model)

	if !indent_rules_support_should_decrease(support, text) && indent_rules_support_should_decrease(support, text_with_character) {
		// after typing `ch`, the content matches the decrease pattern: adjust the indentation
		r := get_inherit_indent_for_line(auto_indent, virtual_model, range.start_line_number, service, false) or_return
		return r.indentation if r.indent else converter.unshift_indent(converter.data, r.indentation), true
	}

	previous_line_number := range.start_line_number - 1
	if !range_is_empty(range) || previous_line_number <= 0 do return
	previous_line := text_model_get_line_content(model, previous_line_number)
	if !indent_rules_support_should_indent_next_line(support, previous_line) || !indent_rules_support_should_increase(support, text_with_character) do return
	inherited := get_inherit_indent_for_line(auto_indent, virtual_model, range.start_line_number, service, false) or_return
	// If the indentation is not the inferred one, it was changed intentionally: keep it
	actual := base.get_leading_whitespace(text_model_get_line_content(model, range.start_line_number))
	if converter.shift_indent(converter.data, inherited.indentation) != actual || !is_blank(text) do return
	pairs := cursor_config.auto_closing_pairs.auto_closing_pairs_open_by_end[ch]
	if len(pairs) == 0 do return
	return inherited.indentation, true
}

// ok is false without indentation rules or for a line that does not exist.
get_indent_metadata :: proc(model: ^Text_Model, line_number: int, service: ^Language_Configuration_Service) -> (metadata: Indent_Metadata, ok: bool) {
	support := language_configuration_service_get_language_configuration(service, text_model_get_language_id(model)).indent_rules_support
	if support == nil || line_number < 1 || line_number > text_model_get_line_count(model) do return
	return indent_rules_support_get_indent_metadata(support, text_model_get_line_content(model, line_number)), true
}

// A model with other tokens on one line.
@(private = "file")
Modified_Line_Model :: struct {
	base:                 Virtual_Model,
	modified_line_number: int,
	modified_tokens:      View_Line_Tokens,
}

@(private = "file")
modified_line_model :: proc(m: ^Modified_Line_Model) -> Virtual_Model {
	return {
		data = m,
		get_line_tokens = proc(data: rawptr, line_number: int) -> View_Line_Tokens {
			m := cast(^Modified_Line_Model)data
			return m.modified_tokens if line_number == m.modified_line_number else m.base.get_line_tokens(m.base.data, line_number)
		},
		get_language_id = proc(data: rawptr) -> string {
			m := cast(^Modified_Line_Model)data
			return m.base.get_language_id(m.base.data)
		},
		get_language_id_at_position = proc(data: rawptr, line_number, column: int) -> string {
			m := cast(^Modified_Line_Model)data
			return m.base.get_language_id_at_position(m.base.data, line_number, column)
		},
		get_line_content = proc(data: rawptr, line_number: int) -> string16 {
			m := cast(^Modified_Line_Model)data
			if line_number == m.modified_line_number do return view_line_tokens_get_line_content(m.modified_tokens)
			return m.base.get_line_content(m.base.data, line_number)
		},
	}
}
