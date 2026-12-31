// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspDefinitionFeature.ts, LspDeclarationFeature.ts,
// LspTypeDefinitionFeature.ts, LspImplementationFeature.ts, LspReferencesFeature.ts and LspDocumentHighlightFeature.ts (MIT)
package editor_lsp

import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"
import "hc:regex"

@(private)
register_navigation :: proc(f: ^Features) {
	registry := f.client.capabilities
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_DEFINITION, true, f, proc(data: rawptr, options: ^lsp.Definition_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.definition_provider, ec.Definition_Provider{r, proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token) -> ^base.Promise(ec.Definition) {
			return go_to(data, model, position, token, lsp.TEXT_DOCUMENT_DEFINITION)
		}})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_DECLARATION, true, f, proc(data: rawptr, options: ^lsp.Declaration_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.declaration_provider, ec.Declaration_Provider{r, proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token) -> ^base.Promise(ec.Definition) {
			return go_to(data, model, position, token, lsp.TEXT_DOCUMENT_DECLARATION)
		}})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_TYPE_DEFINITION, true, f, proc(data: rawptr, options: ^lsp.Type_Definition_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.type_definition_provider, ec.Type_Definition_Provider{r, proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token) -> ^base.Promise(ec.Definition) {
			return go_to(data, model, position, token, lsp.TEXT_DOCUMENT_TYPE_DEFINITION)
		}})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_IMPLEMENTATION, true, f, proc(data: rawptr, options: ^lsp.Implementation_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.implementation_provider, ec.Implementation_Provider{r, proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token) -> ^base.Promise(ec.Definition) {
			return go_to(data, model, position, token, lsp.TEXT_DOCUMENT_IMPLEMENTATION)
		}})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_REFERENCES, true, f, proc(data: rawptr, options: ^lsp.Reference_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.reference_provider, ec.Reference_Provider{r, provide_references})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_DOCUMENT_HIGHLIGHT, true, f, proc(data: rawptr, options: ^lsp.Document_Highlight_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.document_highlight_provider, ec.Document_Highlight_Provider{r, provide_document_highlights})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(registry, lsp.CAPABILITY_TEXT_DOCUMENT_LINKED_EDITING_RANGE, true, f, proc(data: rawptr, options: ^lsp.Linked_Editing_Range_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.linked_editing_range_provider, ec.Linked_Editing_Range_Provider{r, provide_linked_editing_ranges})
		return registration_disposable(r)
	}))
}

@(private = "file")
go_to :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token, type: lsp.Request_Type($P, lsp.Definition_Result)) -> ^base.Promise(ec.Definition) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	return query_send(q, type, P{text_document = document, position = at}, ec.Definition, definition_from_lsp)
}

@(private = "file")
definition_from_lsp :: proc(q: ^Query, answer: lsp.Definition_Result) -> ec.Definition {
	result := make([dynamic]ec.Location_Link, q.allocator)
	switch v in answer {
	case lsp.Location: if l, ok := location_from_lsp(q, v); ok do append(&result, ec.location_link_from_location(l))
	case []lsp.Location: for item in v do if l, ok := location_from_lsp(q, item); ok do append(&result, ec.location_link_from_location(l))
	case []lsp.Location_Link:
		for link in v {
			uri := parse_uri(link.target_uri, q.allocator) or_continue
			out := ec.Location_Link {
				uri = uri,
				range = query_range_in(q, uri, link.target_range),
				target_selection_range = query_range_in(q, uri, link.target_selection_range),
			}
			// It is in the document of the request. (Upstream converts it with the target.)
			if origin, has := link.origin_selection_range.?; has do out.origin_selection_range = query_range(q, origin)
			append(&result, out)
		}
	}
	return result[:]
}

// ok is false for a malformed URI.
@(private)
location_from_lsp :: proc(q: ^Query, location: lsp.Location) -> (result: ec.Location, ok: bool) {
	uri := parse_uri(location.uri, q.allocator) or_return
	return {uri, query_range_in(q, uri, location.range)}, true
}

@(private = "file")
provide_references :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, reference_context: ec.Reference_Context, token: base.Cancellation_Token) -> ^base.Promise([]ec.Location) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	params := lsp.Reference_Params{text_document = document, position = at, context_ = {include_declaration = reference_context.include_declaration}}
	return query_send(q, lsp.TEXT_DOCUMENT_REFERENCES, params, []ec.Location, proc(q: ^Query, answer: Maybe([]lsp.Location)) -> []ec.Location {
		result := make([dynamic]ec.Location, q.allocator)
		for item in answer.? or_else nil do if l, ok := location_from_lsp(q, item); ok do append(&result, l)
		return result[:]
	})
}

@(private = "file")
provide_document_highlights :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token) -> ^base.Promise([]ec.Document_Highlight) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	return query_send(q, lsp.TEXT_DOCUMENT_DOCUMENT_HIGHLIGHT, lsp.Document_Highlight_Params{text_document = document, position = at}, []ec.Document_Highlight, proc(q: ^Query, answer: Maybe([]lsp.Document_Highlight)) -> []ec.Document_Highlight {
		list := answer.? or_else nil
		result := make([]ec.Document_Highlight, len(list), q.allocator)
		for item, i in list do result[i] = {query_range(q, item.range), document_highlight_kind_from_lsp(item.kind)}
		return result
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Linked editing

// Upstream's client has no adapter for it; vscode's is trivial.
@(private = "file")
provide_linked_editing_ranges :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Linked_Editing_Ranges)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	return query_send(q, lsp.TEXT_DOCUMENT_LINKED_EDITING_RANGE, lsp.Linked_Editing_Range_Params{text_document = document, position = at}, Maybe(ec.Linked_Editing_Ranges), proc(q: ^Query, answer: Maybe(lsp.Linked_Editing_Ranges)) -> Maybe(ec.Linked_Editing_Ranges) {
		found, ok := answer.?
		if !ok || len(found.ranges) == 0 do return nil
		out := ec.Linked_Editing_Ranges{ranges = make([]ec.Range, len(found.ranges), q.allocator)}
		for range, i in found.ranges do out.ranges[i] = query_range(q, range)
		// Everything in the arena of the query. A pattern that does not compile falls back to the words of the language.
		if pattern := found.word_pattern.? or_else ""; pattern != "" {
			if program, err := regex.compile_utf8(pattern, {}, q.allocator); err == {} && program != nil {
				matcher := new(regex.Matcher, q.allocator)
				regex.matcher_init(matcher, q.allocator)
				out.word_pattern = new_clone(regex.Regex{program = program, matcher = matcher}, q.allocator)
			}
		}
		return out
	})
}
