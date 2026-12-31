// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspHoverFeature.ts and LspSignatureHelpFeature.ts (MIT)
package editor_lsp

import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private)
register_hover :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_HOVER, true, f, proc(data: rawptr, options: ^lsp.Hover_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.hover_provider, ec.Hover_Provider{r, provide_hover})
		return registration_disposable(r)
	}))
}

@(private = "file")
provide_hover :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token, _: ec.Hover_Context) -> ^base.Promise(Maybe(ec.Hover)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	return query_send(q, lsp.TEXT_DOCUMENT_HOVER, lsp.Hover_Params{text_document = document, position = at}, Maybe(ec.Hover), proc(q: ^Query, answer: Maybe(lsp.Hover)) -> Maybe(ec.Hover) {
		hover, ok := answer.?
		if !ok do return nil
		out := ec.Hover{contents = hover_contents_from_lsp(hover.contents, q.allocator)}
		if len(out.contents) == 0 do return nil
		if range, has := hover.range.?; has do out.range = query_range(q, range)
		return out
	})
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
register_signature_help :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_SIGNATURE_HELP, true, f, proc(data: rawptr, options: ^lsp.Signature_Help_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		allocator := registration_allocator(r)
		enroll(r, &self.features.signature_help_provider, ec.Signature_Help_Provider {
			data = r,
			signature_help_trigger_characters = to_utf16_list(options.trigger_characters, allocator),
			signature_help_retrigger_characters = to_utf16_list(options.retrigger_characters, allocator),
			provide_signature_help = provide_signature_help,
		})
		return registration_disposable(r)
	}))
}

@(private = "file")
provide_signature_help :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token, help_context: ec.Signature_Help_Context) -> ^base.Promise(Maybe(ec.Signature_Help_Result)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	how := lsp.Signature_Help_Context{is_retrigger = help_context.is_retrigger}
	switch help_context.trigger_kind {
	case .Invoke: how.trigger_kind = .Invoked
	case .Trigger_Character: how.trigger_kind = .Trigger_Character
	case .Content_Change: how.trigger_kind = .Content_Change
	}
	if help_context.trigger_character != "" do how.trigger_character = base.utf16_to_string(help_context.trigger_character, q.allocator)
	if active := help_context.active_signature_help; active != nil do how.active_signature_help = signature_help_to_lsp(q, active)
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	params := lsp.Signature_Help_Params{text_document = document, position = at, context_ = how}

	return query_send(q, lsp.TEXT_DOCUMENT_SIGNATURE_HELP, params, Maybe(ec.Signature_Help_Result), proc(q: ^Query, answer: Maybe(lsp.Signature_Help)) -> Maybe(ec.Signature_Help_Result) {
		help, ok := answer.?
		if !ok || len(help.signatures) == 0 do return nil
		out: ec.Signature_Help
		out.active_signature = clamp(help.active_signature.? or_else 0, 0, len(help.signatures) - 1)
		out.active_parameter = max(help.active_parameter.? or_else 0, 0)
		out.signatures = make([]ec.Signature_Information, len(help.signatures), q.allocator)
		for signature, i in help.signatures {
			parameters := signature.parameters.? or_else nil
			info := ec.Signature_Information {
				label = base.string_to_utf16(signature.label, q.allocator),
				documentation = documentation_from_lsp(signature.documentation),
				parameters = make([]ec.Parameter_Information, len(parameters), q.allocator),
			}
			if active, has := signature.active_parameter.?; has do info.active_parameter = active
			for parameter, k in parameters {
				info.parameters[k].documentation = documentation_from_lsp(parameter.documentation)
				switch label in parameter.label {
				case string: info.parameters[k].label = base.string_to_utf16(label, q.allocator)
				case [2]int:
					// Offsets are UTF-16 whatever the encoding of positions is.
					start := clamp(label[0], 0, len(info.label))
					info.parameters[k].label = [2]int{start, clamp(label[1], start, len(info.label))}
				}
			}
			out.signatures[i] = info
		}
		return ec.Signature_Help_Result{value = out}
	})
}

@(private = "file")
signature_help_to_lsp :: proc(q: ^Query, help: ^ec.Signature_Help) -> lsp.Signature_Help {
	documentation :: proc(d: ec.Documentation) -> lsp.String_Or_Markup_Content {
		switch v in d {
		case string: return v
		case base.Markdown_String: return lsp.Markup_Content{.Markdown, v.value}
		}
		return nil
	}
	signatures := make([]lsp.Signature_Information, len(help.signatures), q.allocator)
	for signature, i in help.signatures {
		parameters := make([]lsp.Parameter_Information, len(signature.parameters), q.allocator)
		for parameter, k in signature.parameters {
			parameters[k].documentation = documentation(parameter.documentation)
			switch label in parameter.label {
			case string16: parameters[k].label = base.utf16_to_string(label, q.allocator)
			case [2]int: parameters[k].label = label
			}
		}
		signatures[i] = {
			label = base.utf16_to_string(signature.label, q.allocator),
			documentation = documentation(signature.documentation),
			parameters = parameters,
			active_parameter = signature.active_parameter,
		}
	}
	return {signatures = signatures, active_signature = help.active_signature, active_parameter = help.active_parameter}
}
