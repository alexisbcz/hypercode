// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspFormattingFeature.ts, LspRangeFormattingFeature.ts and
// LspOnTypeFormattingFeature.ts (MIT)
package editor_lsp

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private)
register_formatting :: proc(f: ^Features) {
	registry := f.client.capabilities
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_FORMATTING, true, f, proc(data: rawptr, options: ^lsp.Document_Formatting_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		name := strings.clone(self.client.options.name, registration_allocator(r))
		enroll(r, &self.features.document_formatting_edit_provider, ec.Document_Formatting_Edit_Provider{r, name, name, provide_document_formatting_edits})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_RANGE_FORMATTING, true, f, proc(data: rawptr, options: ^lsp.Document_Range_Formatting_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		name := strings.clone(self.client.options.name, registration_allocator(r))
		enroll(r, &self.features.document_range_formatting_edit_provider, ec.Document_Range_Formatting_Edit_Provider {
			data = r,
			extension_id = name,
			display_name = name,
			provide_document_range_formatting_edits = provide_document_range_formatting_edits,
			provide_document_ranges_formatting_edits = provide_document_ranges_formatting_edits if options.ranges_support.? or_else false else nil,
		})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_ON_TYPE_FORMATTING, true, f, proc(data: rawptr, options: ^lsp.Document_On_Type_Formatting_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		allocator := registration_allocator(r)
		more := options.more_trigger_character.? or_else nil
		characters := make([]string16, len(more) + 1, allocator)
		characters[0] = base.string_to_utf16(options.first_trigger_character, allocator)
		for character, i in more do characters[i + 1] = base.string_to_utf16(character, allocator)
		enroll(r, &self.features.on_type_formatting_edit_provider, ec.On_Type_Formatting_Edit_Provider {
			data = r,
			extension_id = strings.clone(self.client.options.name, allocator),
			auto_format_trigger_characters = characters,
			provide_on_type_formatting_edits = provide_on_type_formatting_edits,
		})
		return registration_disposable(r)
	}))
}

// The settings about the ends of lines are applied by the editor when it saves.
@(private = "file")
formatting_options :: proc(options: ec.Formatting_Options) -> lsp.Formatting_Options {
	return {tab_size = auto_cast options.tab_size, insert_spaces = options.insert_spaces}
}

@(private = "file")
formatting_edits :: proc(q: ^Query, answer: Maybe([]lsp.Text_Edit)) -> []ec.Languages_Text_Edit {
	return text_edits_from_lsp(q, answer)
}

@(private = "file")
provide_document_formatting_edits :: proc(data: rawptr, model: ^ec.Text_Model, options: ec.Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]ec.Languages_Text_Edit) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	return query_send(q, lsp.TEXT_DOCUMENT_FORMATTING, lsp.Document_Formatting_Params{text_document = {q.uri}, options = formatting_options(options)}, []ec.Languages_Text_Edit, formatting_edits)
}

@(private = "file")
provide_document_range_formatting_edits :: proc(data: rawptr, model: ^ec.Text_Model, range: ec.Range, options: ec.Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]ec.Languages_Text_Edit) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	params := lsp.Document_Range_Formatting_Params {
		text_document = {q.uri},
		range = lsp.document_translate_range(query_document(q), range_to_text(range)),
		options = formatting_options(options),
	}
	return query_send(q, lsp.TEXT_DOCUMENT_RANGE_FORMATTING, params, []ec.Languages_Text_Edit, formatting_edits)
}

@(private = "file")
provide_document_ranges_formatting_edits :: proc(data: rawptr, model: ^ec.Text_Model, ranges: []ec.Range, options: ec.Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]ec.Languages_Text_Edit) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	document := query_document(q)
	converted := make([]lsp.Range, len(ranges), context.temp_allocator)
	for range, i in ranges do converted[i] = lsp.document_translate_range(document, range_to_text(range))
	params := lsp.Document_Ranges_Formatting_Params{text_document = {q.uri}, ranges = converted, options = formatting_options(options)}
	return query_send(q, lsp.TEXT_DOCUMENT_RANGES_FORMATTING, params, []ec.Languages_Text_Edit, formatting_edits)
}

@(private = "file")
provide_on_type_formatting_edits :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, ch: string16, options: ec.Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]ec.Languages_Text_Edit) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	params := lsp.Document_On_Type_Formatting_Params{text_document = document, position = at, ch = base.utf16_to_string(ch, q.allocator), options = formatting_options(options)}
	return query_send(q, lsp.TEXT_DOCUMENT_ON_TYPE_FORMATTING, params, []ec.Languages_Text_Edit, formatting_edits)
}
