// Ported from vscode/src/vs/editor/common/languages/enterAction.ts (MIT)
package editor_common

import "hc:base"

// What Enter does at `range`. The texts are in the temporary allocator or borrowed from the model and the configuration.
get_enter_action :: proc(
	auto_indent: Editor_Auto_Indent_Strategy,
	model: ^Text_Model,
	range: Range,
	service: ^Language_Configuration_Service,
) -> (
	result: Complete_Enter_Action,
	ok: bool,
) {
	tokenization_text_model_part_force_tokenization(model.tokenization, range.start_line_number)
	language_id := text_model_get_language_id_at_position(model, range.start_line_number, range.start_column)
	config := language_configuration_service_get_language_configuration(service, language_id)
	around := indentation_context_processor_get_processed_token_context_around_range(model, service, range)
	action := resolved_language_configuration_on_enter(
		config,
		auto_indent,
		view_line_tokens_get_line_content(around.previous_line_processed_tokens),
		view_line_tokens_get_line_content(around.before_range_processed_tokens),
		view_line_tokens_get_line_content(around.after_range_processed_tokens),
	) or_return

	append_text := action.append_text
	// `\t` comes first because append_text and remove_text are also used to change the indentation.
	if len(append_text) == 0 {
		if action.indent_action == .Indent || action.indent_action == .Indent_Outdent do append_text = "\t"
	} else if action.indent_action == .Indent {
		append_text = base.text_join([]string16{"\t", append_text}, "", context.temp_allocator)
	}
	indentation := get_indentation_at_position(model, range.start_line_number, range.start_column)
	return {
		indent_action = action.indent_action,
		append_text = append_text,
		remove_text = action.remove_text,
		indentation = indentation[:clamp(len(indentation) - action.remove_text, 0, len(indentation))],
	}, true
}
