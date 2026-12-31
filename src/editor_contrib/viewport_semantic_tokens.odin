// Ported from vscode/src/vs/editor/contrib/semanticTokens/browser/viewportSemanticTokens.ts (MIT)
package editor_contrib

import "core:time"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

VIEWPORT_SEMANTIC_TOKENS_ID :: "editor.contrib.viewportSemanticTokens"

// Asks for the semantic tokens around the visible text while those of the whole document are not there.
Viewport_Semantic_Tokens :: struct {
	editor:              ^eb.Code_Editor,
	services:            ^platform.Services,
	refs:                int, // the editor and pending requests
	is_disposed:         bool,
	providers:           ^ec.Language_Feature_Registry(ec.Document_Range_Semantic_Tokens_Provider),
	debounce:            ^ec.Feature_Debounce_Information,
	tokenize:            base.Run_Once_Scheduler,
	requests:            [dynamic]^Range_Request,
	provider_listeners:  [dynamic]base.Disposable,
	store:               base.Disposable_Store,
}

@(private = "file")
Range_Request :: struct {
	v:          ^Viewport_Semantic_Tokens, // a reference
	source:     ^base.Cancellation_Token_Source, // nil once it is cancelled
	model:      ^ec.Text_Model, // open as long as the request is not cancelled
	range:      ec.Range,
	version_id: int,
	started:    time.Tick,
}

viewport_semantic_tokens_get :: proc(editor: ^eb.Code_Editor) -> ^Viewport_Semantic_Tokens {
	return cast(^Viewport_Semantic_Tokens)eb.code_editor_get_contribution(editor, VIEWPORT_SEMANTIC_TOKENS_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	v := new(Viewport_Semantic_Tokens, lf_heap())
	v.editor, v.services, v.refs = editor, editor.services, 1
	v.requests.allocator, v.provider_listeners.allocator, v.store.items.allocator = lf_heap(), lf_heap(), lf_heap()
	v.providers = &lf_features(v.services).document_range_semantic_tokens_provider
	v.debounce = ec.language_feature_debounce_service_for(platform.services_get(v.services, ec.Language_Feature_Debounce_Service), v.providers, "DocumentRangeSemanticTokens", 100, 500)
	base.run_once_scheduler_init(&v.tokenize, v, proc(data: rawptr) {tokenize_now(cast(^Viewport_Semantic_Tokens)data)}, 100)

	base.store_add(&v.store, base.subscribe(&editor.on_did_scroll_change, v, proc(data: rawptr, _: ec.Scroll_Event) {schedule(cast(^Viewport_Semantic_Tokens)data)}))
	base.store_add(&v.store, base.subscribe(&editor.on_did_change_model, v, proc(data: rawptr, _: ec.Model_Changed_Event) {rebind(cast(^Viewport_Semantic_Tokens)data)}))
	// The cleanup of the model's semantic tokens happens in the Document_Semantic_Tokens_Feature
	base.store_add(&v.store, base.subscribe(&editor.on_did_change_model_language, v, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {rebind(cast(^Viewport_Semantic_Tokens)data)}))
	base.store_add(&v.store, base.subscribe(&editor.on_did_change_model_content, v, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {restart(cast(^Viewport_Semantic_Tokens)data)}))
	base.store_add(&v.store, base.subscribe(&v.providers.on_did_change, v, proc(data: rawptr, _: int) {rebind(cast(^Viewport_Semantic_Tokens)data)}))
	base.store_add(&v.store, base.subscribe(&v.services.configuration.on_did_change_configuration, v, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if platform.configuration_change_event_affects_configuration(e, SEMANTIC_HIGHLIGHTING_SETTING_ID) do restart(cast(^Viewport_Semantic_Tokens)data)
	}))
	base.store_add(&v.store, base.subscribe(&v.services.theme.on_did_color_theme_change, v, proc(data: rawptr, _: ^platform.Color_Theme) {restart(cast(^Viewport_Semantic_Tokens)data)}))
	rebind(v)

	return {data = v, dispose = proc(data: rawptr) {
		v := cast(^Viewport_Semantic_Tokens)data
		v.is_disposed = true
		base.store_destroy(&v.store)
		clear_provider_listeners(v)
		cancel_all(v)
		base.run_once_scheduler_destroy(&v.tokenize)
		release(v)
	}}
}

@(private = "file")
release :: proc(v: ^Viewport_Semantic_Tokens) {
	v.refs -= 1
	if v.refs > 0 do return
	delete(v.requests)
	delete(v.provider_listeners)
	lf_free_later(v)
}

@(private = "file")
schedule :: proc(v: ^Viewport_Semantic_Tokens) {
	if model := eb.code_editor_get_model(v.editor); model != nil {
		base.run_once_scheduler_schedule(&v.tokenize, f64(ec.feature_debounce_information_get(v.debounce, model)))
	}
}

@(private = "file")
restart :: proc(v: ^Viewport_Semantic_Tokens) {
	cancel_all(v)
	schedule(v)
}

@(private = "file")
clear_provider_listeners :: proc(v: ^Viewport_Semantic_Tokens) {
	for &d in v.provider_listeners do base.dispose(&d)
	clear(&v.provider_listeners)
}

@(private = "file")
rebind :: proc(v: ^Viewport_Semantic_Tokens) {
	clear_provider_listeners(v)
	if model := eb.code_editor_get_model(v.editor); model != nil {
		for provider in ec.language_feature_registry_all(v.providers, model, context.temp_allocator) {
			if provider.on_did_change.subscribe == nil do continue
			append(&v.provider_listeners, base.event_subscribe(provider.on_did_change, v, proc(data: rawptr, _: struct{}) {restart(cast(^Viewport_Semantic_Tokens)data)}))
		}
	}
	restart(v)
}

// The answers, which still come, free the requests.
@(private = "file")
cancel_all :: proc(v: ^Viewport_Semantic_Tokens) {
	for len(v.requests) > 0 {
		r := pop(&v.requests)
		source := r.source
		r.source = nil
		base.cancellation_token_source_destroy(source, true)
	}
}

@(private = "file")
tokenize_now :: proc(v: ^Viewport_Semantic_Tokens) {
	model := eb.code_editor_get_model(v.editor)
	if model == nil do return
	tokenization := model.tokenization
	if ec.tokenization_text_model_part_has_complete_semantic_tokens(tokenization) do return
	if !is_semantic_coloring_enabled(v.services, model) || !has_document_range_semantic_tokens_provider(v.providers, model) {
		if ec.tokenization_text_model_part_has_some_semantic_tokens(tokenization) do ec.tokenization_text_model_part_set_semantic_tokens(tokenization, nil, false)
		return
	}
	for range in eb.code_editor_get_visible_ranges_plus_viewport_above_below(v.editor, context.temp_allocator) do request_range(v, model, range)
}

@(private = "file")
request_drop :: proc(data: rawptr) {
	r := cast(^Range_Request)data
	if r.source != nil {
		for other, i in r.v.requests do if other == r {
			ordered_remove(&r.v.requests, i)
			break
		}
		base.cancellation_token_source_destroy(r.source)
	}
	release(r.v)
	free(r, lf_heap())
}

@(private = "file")
request_range :: proc(v: ^Viewport_Semantic_Tokens, model: ^ec.Text_Model, range: ec.Range) {
	r := new(Range_Request, lf_heap())
	r^ = {v, base.cancellation_token_source_create(), model, range, ec.text_model_get_version_id(model), time.tick_now()}
	v.refs += 1
	append(&v.requests, r)
	tokens := get_document_range_semantic_tokens(v.providers, model, range, base.cancellation_token_source_token(r.source))
	base.promise_then(tokens, r, proc(data: rawptr, result: ^Document_Range_Semantic_Tokens_Result, err: base.Error) {
		r := cast(^Range_Request)data
		defer request_drop(r)
		if r.source == nil || err != nil do return
		v := r.v
		ec.feature_debounce_information_update(v.debounce, r.model, time.duration_milliseconds(time.tick_since(r.started)))
		if result == nil || ec.text_model_get_version_id(r.model) != r.version_id do return
		tokens, ok := result.tokens.?
		styling_service := platform.services_get(v.services, ec.Semantic_Tokens_Styling_Service)
		if !ok || styling_service == nil do return
		styling := ec.semantic_tokens_styling_service_get_styling(styling_service, result.provider)
		pieces := ec.to_multiline_tokens2(tokens, styling, ec.text_model_get_language_id(r.model), lf_heap())
		ec.tokenization_text_model_part_set_partial_semantic_tokens(r.model.tokenization, r.range, pieces)
		delete(pieces, lf_heap())
	}, request_drop)
	base.promise_release(tokens)
}

@(private)
register_viewport_semantic_tokens :: proc() {
	eb.register_editor_contribution(VIEWPORT_SEMANTIC_TOKENS_ID, create, .After_First_Render)
}
