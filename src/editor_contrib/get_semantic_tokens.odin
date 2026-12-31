// Ported from vscode/src/vs/editor/contrib/semanticTokens/common/getSemanticTokens.ts (MIT)
package editor_contrib

import "core:log"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// The answer of one provider. Reference counted.
Document_Semantic_Tokens_Result :: struct {
	refs:     int,
	provider: ^ec.Document_Semantic_Tokens_Provider,
	tokens:   ec.Semantic_Tokens_Or_Edits, // borrowed from `answer`; nil = none
	answer:   ^base.Promise(ec.Semantic_Tokens_Or_Edits), // or nil
}

document_semantic_tokens_result_release :: proc(r: ^Document_Semantic_Tokens_Result) {
	if r == nil do return
	r.refs -= 1
	if r.refs > 0 do return
	if r.answer != nil do base.promise_release(r.answer)
	free(r, lf_heap())
}

Document_Range_Semantic_Tokens_Result :: struct {
	refs:     int,
	provider: ^ec.Document_Range_Semantic_Tokens_Provider,
	tokens:   Maybe(ec.Semantic_Tokens), // borrowed from `answer`
	answer:   ^base.Promise(Maybe(ec.Semantic_Tokens)), // or nil
}

document_range_semantic_tokens_result_release :: proc(r: ^Document_Range_Semantic_Tokens_Result) {
	if r == nil do return
	r.refs -= 1
	if r.refs > 0 do return
	if r.answer != nil do base.promise_release(r.answer)
	free(r, lf_heap())
}

// The best providers, which all have the same score. Temp allocator.
@(private = "file")
highest_group :: proc(registry: ^ec.Language_Feature_Registry($T), model: ^ec.Text_Model) -> []^T {
	groups := ec.language_feature_registry_ordered_groups(registry, model, context.temp_allocator)
	return groups[0] if len(groups) > 0 else nil
}

// Asks the best providers at the same time, P with answers of type R, and waits for all of them.
@(private = "file")
Tokens_Request :: struct($P, $R, $Result: typeid) {
	providers: []^P,
	answers:   []^base.Promise(R), // nil when there is none
	pending:   int,
	out:       ^base.Promise(^Result),
	// Resolves or rejects `out`; takes over the answers that it sets to nil.
	settle:    proc(r: ^Tokens_Request(P, R, Result)),
}

@(private = "file")
request_create :: proc($P, $R, $Result: typeid, providers: []^P, destroy: proc(result: ^Result), settle: proc(r: ^Tokens_Request(P, R, Result))) -> ^Tokens_Request(P, R, Result) {
	r := new(Tokens_Request(P, R, Result), lf_heap())
	r.providers = make([]^P, len(providers), lf_heap())
	copy(r.providers, providers)
	r.answers = make([]^base.Promise(R), len(providers), lf_heap())
	r.pending = 1
	r.settle = settle
	r.out = base.promise_create(^Result, destroy)
	return r
}

@(private = "file")
request_done :: proc(r: ^Tokens_Request($P, $R, $Result)) {
	r.pending -= 1
	if r.pending > 0 do return
	r.settle(r)
	for answer in r.answers do if answer != nil do base.promise_release(answer)
	delete(r.answers, lf_heap())
	delete(r.providers, lf_heap())
	base.promise_release(r.out)
	free(r, lf_heap())
}

// `p` may be nil and is taken over.
@(private = "file")
request_listen :: proc(r: ^Tokens_Request($P, $R, $Result), index: int, p: ^base.Promise(R)) {
	if p == nil do return
	r.answers[index] = p
	r.pending += 1
	base.promise_finally(p, r, proc(data: rawptr) {request_done(cast(^Tokens_Request(P, R, Result))data)}, proc(data: rawptr) {
		request_done(cast(^Tokens_Request(P, R, Result))data)
	})
}

has_document_semantic_tokens_provider :: proc(registry: ^ec.Language_Feature_Registry(ec.Document_Semantic_Tokens_Provider), model: ^ec.Text_Model) -> bool {
	return ec.language_feature_registry_has(registry, model)
}

// Resolves to nil without providers. `last_result_id` is that of `last_provider`, "" = none. The caller owns the promise.
get_document_semantic_tokens :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Document_Semantic_Tokens_Provider),
	model: ^ec.Text_Model,
	last_provider: ^ec.Document_Semantic_Tokens_Provider,
	last_result_id: string,
	token: base.Cancellation_Token,
) -> ^base.Promise(^Document_Semantic_Tokens_Result) {
	Provider :: ec.Document_Semantic_Tokens_Provider
	Request :: Tokens_Request(Provider, ec.Semantic_Tokens_Or_Edits, Document_Semantic_Tokens_Result)
	r := request_create(Provider, ec.Semantic_Tokens_Or_Edits, Document_Semantic_Tokens_Result, highest_group(registry, model), document_semantic_tokens_result_release, proc(r: ^Request) {
		if len(r.providers) == 0 {
			base.promise_resolve(r.out, (^Document_Semantic_Tokens_Result)(nil))
			return
		}
		// Try to return the first result with actual tokens or the first result which threw an error (!!)
		chosen := 0 // the first result, even if it doesn't have tokens
		for answer, i in r.answers {
			if answer == nil do continue
			if answer.status == .Rejected {
				base.promise_reject(r.out, answer.error)
				return
			}
			if answer.value != nil {
				chosen = i
				break
			}
		}
		result := new(Document_Semantic_Tokens_Result, lf_heap())
		result.refs, result.provider, result.answer = 1, r.providers[chosen], r.answers[chosen]
		r.answers[chosen] = nil
		if result.answer != nil do result.tokens = result.answer.value
		base.promise_resolve(r.out, result)
	})
	out := base.promise_retain(r.out)
	for provider, i in r.providers {
		request_listen(r, i, provider.provide_document_semantic_tokens(provider.data, model, last_result_id if provider == last_provider else "", token))
	}
	request_done(r)
	return out
}

has_document_range_semantic_tokens_provider :: proc(registry: ^ec.Language_Feature_Registry(ec.Document_Range_Semantic_Tokens_Provider), model: ^ec.Text_Model) -> bool {
	return ec.language_feature_registry_has(registry, model)
}

// Resolves to nil without providers. The caller owns the promise.
get_document_range_semantic_tokens :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Document_Range_Semantic_Tokens_Provider),
	model: ^ec.Text_Model,
	range: ec.Range,
	token: base.Cancellation_Token,
) -> ^base.Promise(^Document_Range_Semantic_Tokens_Result) {
	Provider :: ec.Document_Range_Semantic_Tokens_Provider
	Request :: Tokens_Request(Provider, Maybe(ec.Semantic_Tokens), Document_Range_Semantic_Tokens_Result)
	r := request_create(Provider, Maybe(ec.Semantic_Tokens), Document_Range_Semantic_Tokens_Result, highest_group(registry, model), document_range_semantic_tokens_result_release, proc(r: ^Request) {
		if len(r.providers) == 0 {
			base.promise_resolve(r.out, (^Document_Range_Semantic_Tokens_Result)(nil))
			return
		}
		// Try to return the first result with actual tokens, or else the first result
		chosen := 0
		found := false
		for answer, i in r.answers {
			if answer == nil do continue
			if answer.status == .Rejected do base.on_unexpected_external_error(answer.error)
			else if answer.value != nil && !found do chosen, found = i, true
		}
		result := new(Document_Range_Semantic_Tokens_Result, lf_heap())
		result.refs, result.provider = 1, r.providers[chosen]
		if found {
			result.answer = r.answers[chosen]
			result.tokens = result.answer.value
			r.answers[chosen] = nil
		}
		base.promise_resolve(r.out, result)
	})
	out := base.promise_retain(r.out)
	for provider, i in r.providers do request_listen(r, i, provider.provide_document_range_semantic_tokens(provider.data, model, range, token))
	request_done(r)
	return out
}

// Commands -------------------------------------------------------------------------------------------------------------

@(private = "file")
command_model :: proc(services: ^platform.Services, args: []any) -> (model: ^ec.Text_Model, ok: bool) {
	uri := lf_arg_uri(args, 0) or_return
	return ec.model_service_get_model(platform.services_get(services, ec.Model_Service), uri), true
}

@(private = "file")
js_legend :: proc(legend: ec.Semantic_Tokens_Legend) -> base.Js_Value {
	o := lf_js_object()
	names :: proc(list: []string) -> ^base.Js_Array {
		out := base.js_array_create()
		for name in list do append(&out.items, base.Js_Value(base.js_string(name)))
		return out
	}
	base.js_object_set(o, "tokenTypes", names(legend.token_types))
	base.js_object_set(o, "tokenModifiers", names(legend.token_modifiers))
	return o
}

@(private = "file")
legend_result :: proc(legend: ec.Semantic_Tokens_Legend) -> ^base.Promise(base.Js_Value) {
	context.allocator = lf_heap()
	p := platform.command_result_create()
	base.promise_resolve(p, js_legend(legend))
	return p
}

// Upstream packs the numbers for the extension host.
@(private = "file")
js_tokens :: proc(tokens: ec.Semantic_Tokens) -> base.Js_Value {
	data := base.js_array_create()
	for n in tokens.data do append(&data.items, base.Js_Value(f64(n)))
	o := lf_js_object()
	base.js_object_set(o, "type", base.js_string("full"))
	base.js_object_set(o, "data", data)
	return o
}

@(private = "file")
range_legend :: proc(services: ^platform.Services, model: ^ec.Text_Model, range: Maybe(ec.Range)) -> ^base.Promise(base.Js_Value) {
	registry := &lf_features(services).document_range_semantic_tokens_provider
	providers := highest_group(registry, model)
	if len(providers) == 0 do return nil
	where_, has_range := range.?
	if len(providers) == 1 || !has_range {
		// if no range is provided, we cannot support multiple providers as we cannot fall back to the one which would give results
		// => return the first legend for backwards compatibility and print a warning
		if len(providers) > 1 do log.warn("provideDocumentRangeSemanticTokensLegend might be out-of-sync with provideDocumentRangeSemanticTokens unless a range argument is passed in")
		return legend_result(providers[0].get_legend(providers[0].data))
	}
	return lf_command_map(get_document_range_semantic_tokens(registry, model, where_, nil), proc(r: ^Document_Range_Semantic_Tokens_Result) -> base.Js_Value {
		return js_legend(r.provider.get_legend(r.provider.data)) if r != nil else nil
	})
}

@(private = "file")
range_tokens :: proc(services: ^platform.Services, model: ^ec.Text_Model, range: ec.Range) -> ^base.Promise(base.Js_Value) {
	return lf_command_map(get_document_range_semantic_tokens(&lf_features(services).document_range_semantic_tokens_provider, model, range, nil), proc(r: ^Document_Range_Semantic_Tokens_Result) -> base.Js_Value {
		if r == nil do return nil
		tokens, ok := r.tokens.?
		return js_tokens(tokens) if ok else nil
	})
}

@(private)
register_get_semantic_tokens :: proc() {
	platform.commands_registry_register_command("_provideDocumentSemanticTokensLegend", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		model, ok := command_model(services, args)
		if !ok do return lf_command_error("Unexpected type")
		if model == nil do return nil
		providers := highest_group(&lf_features(services).document_semantic_tokens_provider, model)
		// there is no provider => fall back to a document range semantic tokens provider
		if len(providers) == 0 do return range_legend(services, model, nil)
		return legend_result(providers[0].get_legend(providers[0].data))
	})
	platform.commands_registry_register_command("_provideDocumentSemanticTokens", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		model, ok := command_model(services, args)
		if !ok do return lf_command_error("Unexpected type")
		if model == nil do return nil
		registry := &lf_features(services).document_semantic_tokens_provider
		// there is no provider => fall back to a document range semantic tokens provider
		if !has_document_semantic_tokens_provider(registry, model) do return range_tokens(services, model, ec.text_model_get_full_model_range(model))
		return lf_command_map(get_document_semantic_tokens(registry, model, nil, "", nil), proc(r: ^Document_Semantic_Tokens_Result) -> base.Js_Value {
			if r == nil do return nil
			tokens, is_full := r.tokens.(ec.Semantic_Tokens)
			if !is_full do return nil
			result := js_tokens(tokens)
			if tokens.result_id != "" && r.provider.release_document_semantic_tokens != nil do r.provider.release_document_semantic_tokens(r.provider.data, tokens.result_id)
			return result
		})
	})
	platform.commands_registry_register_command("_provideDocumentRangeSemanticTokensLegend", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		model, ok := command_model(services, args)
		if !ok do return lf_command_error("Unexpected type")
		if model == nil do return nil
		range: Maybe(ec.Range)
		if r, has_range := lf_arg_range(args, 1); has_range do range = r
		return range_legend(services, model, range)
	})
	platform.commands_registry_register_command("_provideDocumentRangeSemanticTokens", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		model, ok := command_model(services, args)
		range, has_range := lf_arg_range(args, 1)
		if !ok || !has_range do return lf_command_error("Unexpected type")
		if model == nil do return nil
		return range_tokens(services, model, range)
	})
}
