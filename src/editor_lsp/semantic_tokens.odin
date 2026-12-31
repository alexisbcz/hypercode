// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspSemanticTokensFeature.ts (MIT)
package editor_lsp

import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private = "file")
Semantic_Tokens_Extra :: struct {
	legend:    ec.Semantic_Tokens_Legend,
	has_delta: bool,
}

@(private)
register_semantic_tokens :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_SEMANTIC_TOKENS_FULL, true, f, proc(data: rawptr, options: ^lsp.Semantic_Tokens_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		allocator := registration_allocator(r)
		extra := new(Semantic_Tokens_Extra, allocator)
		// Token numbers index these names, which the theme knows by the same names as the protocol.
		extra.legend = {clone_strings(options.legend.token_types, allocator), clone_strings(options.legend.token_modifiers, allocator)}
		r.extra = extra
		context.allocator = heap()
		base.store_add(&r.owned, base.subscribe(&self.on_refresh_semantic_tokens, r, proc(data: rawptr, _: struct{}) {
			base.fire(&(cast(^Registration)data).on_did_change, struct{}{})
		}))

		has_full := false
		switch full in options.full {
		case bool: has_full = full
		case lsp.Semantic_Tokens_Options_Full_Options:
			has_full = true
			extra.has_delta = full.delta.? or_else false
		}
		if has_full do enroll(r, &self.features.document_semantic_tokens_provider, ec.Document_Semantic_Tokens_Provider {
			data = r,
			on_did_change = base.emitter_event(&r.on_did_change),
			get_legend = get_legend,
			provide_document_semantic_tokens = provide_document_semantic_tokens,
			release_document_semantic_tokens = proc(data: rawptr, result_id: string) {}, // the protocol has no message for it
		})
		has_range := false
		switch range in options.range {
		case bool: has_range = range
		case lsp.Semantic_Tokens_Options_Range_Options: has_range = true
		}
		if has_range do enroll(r, &self.features.document_range_semantic_tokens_provider, ec.Document_Range_Semantic_Tokens_Provider {
			data = r,
			on_did_change = base.emitter_event(&r.on_did_change),
			get_legend = get_legend,
			provide_document_range_semantic_tokens = provide_document_range_semantic_tokens,
		})
		return registration_disposable(r)
	}))
}

@(private = "file")
get_legend :: proc(data: rawptr) -> ec.Semantic_Tokens_Legend {
	return (cast(^Semantic_Tokens_Extra)(cast(^Registration)data).extra).legend
}

@(private = "file")
provide_document_semantic_tokens :: proc(data: rawptr, model: ^ec.Text_Model, last_result_id: string, token: base.Cancellation_Token) -> ^base.Promise(ec.Semantic_Tokens_Or_Edits) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	// Deltas count numbers instead of tokens. The conversion to UTF-16 changes some numbers, so that the edits of a server with
	// another encoding would not fit: such a server is always asked for everything.
	if last_result_id != "" && (cast(^Semantic_Tokens_Extra)q.registration.extra).has_delta && q.encoding == .Utf16 {
		params := lsp.Semantic_Tokens_Delta_Params{text_document = {q.uri}, previous_result_id = strings.clone(last_result_id, q.allocator)}
		return query_send(q, lsp.TEXT_DOCUMENT_SEMANTIC_TOKENS_FULL_DELTA, params, ec.Semantic_Tokens_Or_Edits, proc(q: ^Query, answer: lsp.Semantic_Tokens_Delta_Result) -> ec.Semantic_Tokens_Or_Edits {
			switch v in answer {
			case lsp.Semantic_Tokens: return tokens_from_lsp(q, v)
			case lsp.Semantic_Tokens_Delta:
				edits := make([]ec.Semantic_Tokens_Edit, len(v.edits), q.allocator)
				for edit, i in v.edits do edits[i] = {int(edit.start), int(edit.delete_count), edit.data.? or_else nil}
				return ec.Semantic_Tokens_Edits{v.result_id.? or_else "", edits}
			}
			return nil
		}, .Cancel_If_Modified)
	}
	return ask_for_all(q)
}

@(private = "file")
ask_for_all :: proc(q: ^Query) -> ^base.Promise(ec.Semantic_Tokens_Or_Edits) {
	return query_send(q, lsp.TEXT_DOCUMENT_SEMANTIC_TOKENS_FULL, lsp.Semantic_Tokens_Params{text_document = {q.uri}}, ec.Semantic_Tokens_Or_Edits, proc(q: ^Query, answer: Maybe(lsp.Semantic_Tokens)) -> ec.Semantic_Tokens_Or_Edits {
		tokens, ok := answer.?
		if !ok do return nil
		return tokens_from_lsp(q, tokens)
	}, .Cancel_If_Modified)
}

@(private = "file")
provide_document_range_semantic_tokens :: proc(data: rawptr, model: ^ec.Text_Model, range: ec.Range, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Semantic_Tokens)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	params := lsp.Semantic_Tokens_Range_Params{text_document = {q.uri}, range = lsp.document_translate_range(query_document(q), range_to_text(range))}
	return query_send(q, lsp.TEXT_DOCUMENT_SEMANTIC_TOKENS_RANGE, params, Maybe(ec.Semantic_Tokens), proc(q: ^Query, answer: Maybe(lsp.Semantic_Tokens)) -> Maybe(ec.Semantic_Tokens) {
		tokens, ok := answer.?
		if !ok do return nil
		return tokens_from_lsp(q, tokens)
	}, .Cancel_If_Modified)
}

// Both sides use the same five numbers per token: line delta, start delta, length, type, modifiers. Starts and lengths are in the
// units of the server and must be converted if those are not UTF-16.
@(private = "file")
tokens_from_lsp :: proc(q: ^Query, tokens: lsp.Semantic_Tokens) -> ec.Semantic_Tokens {
	result := ec.Semantic_Tokens{tokens.result_id.? or_else "", tokens.data}
	model := query_model(q)
	if q.encoding == .Utf16 || model == nil do return result

	data := make([]u32, len(tokens.data) / 5 * 5, q.allocator)
	line, start, previous_start := 0, 0, 0
	content: string16
	loaded := false
	line_count := ec.text_model_get_line_count(model)
	for i := 0; i < len(data); i += 5 {
		token := tokens.data[i:][:5]
		if token[0] > 0 {
			line += int(token[0])
			start, previous_start, loaded = 0, 0, false
		}
		if !loaded {
			content = ec.text_model_get_line_content(model, line + 1) if line < line_count else ""
			loaded = true
		}
		start += int(token[1])
		from := lsp.character_to_utf16_offset(content, start, q.encoding)
		to := lsp.character_to_utf16_offset(content, start + int(token[2]), q.encoding)
		copy(data[i:], []u32{token[0], u32(from - previous_start), u32(max(to - from, 0)), token[3], token[4]})
		previous_start = from
	}
	result.data = data
	return result
}
