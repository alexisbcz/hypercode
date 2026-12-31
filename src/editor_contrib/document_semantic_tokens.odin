// Ported from vscode/src/vs/editor/contrib/semanticTokens/browser/documentSemanticTokens.ts (MIT)
package editor_contrib

import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
REQUEST_MIN_DELAY :: 300
@(private = "file")
REQUEST_MAX_DELAY :: 2000

// Keeps the semantic tokens of every open document up to date. There is one for the application.
Document_Semantic_Tokens_Feature :: struct {
	services:           ^platform.Services,
	models:             ^ec.Model_Service,
	providers:          ^ec.Language_Feature_Registry(ec.Document_Semantic_Tokens_Provider),
	styling:            ^ec.Semantic_Tokens_Styling_Service,
	debounce:           ^ec.Feature_Debounce_Information,
	watchers:           [dynamic]^Model_Semantic_Coloring,
	provider_listeners: [dynamic]^Provider_Listener,
	store:              base.Disposable_Store,
}

@(private = "file")
Provider_Listener :: struct {
	f:        ^Document_Semantic_Tokens_Feature,
	provider: ^ec.Document_Semantic_Tokens_Provider,
	listener: base.Disposable,
}

// Needs ec.Model_Service, ec.Language_Features_Service, ec.Language_Feature_Debounce_Service and
// ec.Semantic_Tokens_Styling_Service.
document_semantic_tokens_feature_create :: proc(services: ^platform.Services) -> ^Document_Semantic_Tokens_Feature {
	f := new(Document_Semantic_Tokens_Feature, lf_heap())
	f.services = services
	f.models = platform.services_get(services, ec.Model_Service)
	f.styling = platform.services_get(services, ec.Semantic_Tokens_Styling_Service)
	assert(f.models != nil && f.styling != nil, "Create an ec.Model_Service and an ec.Semantic_Tokens_Styling_Service first")
	f.providers = &lf_features(services).document_semantic_tokens_provider
	f.debounce = ec.language_feature_debounce_service_for(platform.services_get(services, ec.Language_Feature_Debounce_Service), f.providers, "DocumentSemanticTokens", REQUEST_MIN_DELAY, REQUEST_MAX_DELAY)
	f.watchers.allocator, f.provider_listeners.allocator, f.store.items.allocator = lf_heap(), lf_heap(), lf_heap()

	for model in ec.model_service_get_models(f.models, context.temp_allocator) do if is_semantic_coloring_enabled(services, model) do watch(f, model)
	base.store_add(&f.store, base.subscribe(&f.models.on_model_added, f, proc(data: rawptr, model: ^ec.Text_Model) {
		f := cast(^Document_Semantic_Tokens_Feature)data
		if is_semantic_coloring_enabled(f.services, model) do watch(f, model)
	}))
	base.store_add(&f.store, base.subscribe(&f.models.on_model_removed, f, proc(data: rawptr, model: ^ec.Text_Model) {
		unwatch(cast(^Document_Semantic_Tokens_Feature)data, model)
	}))
	base.store_add(&f.store, base.subscribe(&services.configuration.on_did_change_configuration, f, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if platform.configuration_change_event_affects_configuration(e, SEMANTIC_HIGHLIGHTING_SETTING_ID) do handle_setting_or_theme_change(cast(^Document_Semantic_Tokens_Feature)data, false)
	}))
	base.store_add(&f.store, base.subscribe(&services.theme.on_did_color_theme_change, f, proc(data: rawptr, _: ^platform.Color_Theme) {
		handle_setting_or_theme_change(cast(^Document_Semantic_Tokens_Feature)data, true)
	}))
	bind_provider_listeners(f)
	base.store_add(&f.store, base.subscribe(&f.providers.on_did_change, f, proc(data: rawptr, _: int) {
		f := cast(^Document_Semantic_Tokens_Feature)data
		bind_provider_listeners(f)
		for c in f.watchers {
			// A provider that is gone cannot be asked to release its tokens.
			if c.response.provider != nil && !is_registered(f, c.response.provider) do response_drop(c)
			update_relevant_providers(c)
			schedule(c)
		}
	}))
	return f
}

document_semantic_tokens_feature_destroy :: proc(f: ^Document_Semantic_Tokens_Feature) {
	if f == nil do return
	base.store_destroy(&f.store)
	clear_provider_listeners(f)
	for len(f.watchers) > 0 do unwatch(f, f.watchers[len(f.watchers) - 1].model)
	delete(f.watchers)
	delete(f.provider_listeners)
	lf_free_later(f)
}

@(private = "file")
find_watcher :: proc(f: ^Document_Semantic_Tokens_Feature, model: ^ec.Text_Model) -> int {
	for c, i in f.watchers do if c.model == model do return i
	return -1
}

@(private = "file")
watch :: proc(f: ^Document_Semantic_Tokens_Feature, model: ^ec.Text_Model) {
	unwatch(f, model)
	append(&f.watchers, coloring_create(f, model))
}

@(private = "file")
unwatch :: proc(f: ^Document_Semantic_Tokens_Feature, model: ^ec.Text_Model) {
	i := find_watcher(f, model)
	if i < 0 do return
	c := f.watchers[i]
	ordered_remove(&f.watchers, i)
	coloring_destroy(c)
}

@(private = "file")
handle_setting_or_theme_change :: proc(f: ^Document_Semantic_Tokens_Feature, theme_changed: bool) {
	for model in ec.model_service_get_models(f.models, context.temp_allocator) {
		// Updating tokens can synchronously dispose another model in this snapshot.
		if !slice.contains(ec.model_service_get_models(f.models, context.temp_allocator), model) do continue
		i := find_watcher(f, model)
		if !is_semantic_coloring_enabled(f.services, model) {
			unwatch(f, model)
		} else if i < 0 {
			watch(f, model)
		} else if theme_changed {
			c := f.watchers[i]
			c.refs += 1
			clear_tokens(c)
			schedule(c)
			coloring_release(c)
		}
	}
}

@(private = "file")
is_registered :: proc(f: ^Document_Semantic_Tokens_Feature, provider: ^ec.Document_Semantic_Tokens_Provider) -> bool {
	return slice.contains(ec.language_feature_registry_all_no_model(f.providers, context.temp_allocator), provider)
}

@(private = "file")
clear_provider_listeners :: proc(f: ^Document_Semantic_Tokens_Feature) {
	for l in f.provider_listeners {
		base.dispose(&l.listener)
		lf_free_later(l)
	}
	clear(&f.provider_listeners)
}

@(private = "file")
bind_provider_listeners :: proc(f: ^Document_Semantic_Tokens_Feature) {
	clear_provider_listeners(f)
	for provider in ec.language_feature_registry_all_no_model(f.providers, context.temp_allocator) {
		if provider.on_did_change.subscribe == nil do continue
		l := new_clone(Provider_Listener{f = f, provider = provider}, lf_heap())
		l.listener = base.event_subscribe(provider.on_did_change, l, proc(data: rawptr, _: struct{}) {
			l := cast(^Provider_Listener)data
			for c in l.f.watchers {
				if !slice.contains(c.relevant_providers, l.provider) do continue
				if c.request_source != nil do c.providers_changed_during_request = true // there is already a request running
				else do base.run_once_scheduler_schedule(&c.fetch, 0)
			}
		})
		append(&f.provider_listeners, l)
	}
}

// One document --------------------------------------------------------------------------------------------------------

// The tokens that are set. The texts are owned.
@(private = "file")
Tokens_Response :: struct {
	provider:  ^ec.Document_Semantic_Tokens_Provider, // nil: there is no response
	result_id: string,
	data:      []u32,
}

// What tokens need to know about a change of the text
@(private = "file")
Pending_Edit :: struct {
	range:                              ec.Range,
	eol_count:                          int,
	first_line_length, last_line_length: int,
	first_unit:                         u16,
}

@(private = "file")
Model_Semantic_Coloring :: struct {
	f:                                ^Document_Semantic_Tokens_Feature,
	model:                            ^ec.Text_Model,
	refs:                             int, // the feature and pending work
	is_disposed:                      bool,
	fetch:                            base.Run_Once_Scheduler,
	response:                         Tokens_Response,
	request_source:                   ^base.Cancellation_Token_Source, // nil when no request runs
	request_id:                       int,
	request_started:                  time.Tick,
	pending_edits:                    [dynamic]Pending_Edit, // since the request started
	has_pending_changes:              bool,
	relevant_providers:               []^ec.Document_Semantic_Tokens_Provider,
	providers_changed_during_request: bool,
	store:                            base.Disposable_Store,
}

@(private = "file")
coloring_create :: proc(f: ^Document_Semantic_Tokens_Feature, model: ^ec.Text_Model) -> ^Model_Semantic_Coloring {
	c := new(Model_Semantic_Coloring, lf_heap())
	c.f, c.model, c.refs = f, model, 1
	c.pending_edits.allocator, c.store.items.allocator = lf_heap(), lf_heap()
	base.run_once_scheduler_init(&c.fetch, c, proc(data: rawptr) {fetch_now(cast(^Model_Semantic_Coloring)data)}, REQUEST_MIN_DELAY)
	update_relevant_providers(c)

	base.store_add(&c.store, base.subscribe(&model.on_did_change_content, c, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
		c := cast(^Model_Semantic_Coloring)data
		if c.request_source != nil {
			c.has_pending_changes = true
			for change in e.changes {
				units := base.text_units(change.text)
				p := Pending_Edit{range = change.range, first_unit = units[0] if len(units) > 0 else 0}
				p.eol_count, p.first_line_length, p.last_line_length, _ = ec.count_eol(change.text)
				append(&c.pending_edits, p)
			}
		}
		schedule_if_needed(c)
	}))
	base.store_add(&c.store, base.subscribe(&model.on_did_change_attached, c, proc(data: rawptr, _: struct{}) {schedule_if_needed(cast(^Model_Semantic_Coloring)data)}))
	base.store_add(&c.store, base.subscribe(&model.on_did_change_language, c, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		c := cast(^Model_Semantic_Coloring)data
		c.refs += 1
		defer coloring_release(c)
		// clear any outstanding state
		cancel_request(c)
		clear_tokens(c)
		if c.is_disposed do return
		update_relevant_providers(c)
		base.run_once_scheduler_schedule(&c.fetch, 0)
	}))
	base.run_once_scheduler_schedule(&c.fetch, 0)
	return c
}

// The model is still intact.
@(private = "file")
coloring_destroy :: proc(c: ^Model_Semantic_Coloring) {
	c.is_disposed = true
	base.store_destroy(&c.store)
	base.run_once_scheduler_destroy(&c.fetch)
	cancel_request(c)
	response_release(c)
	set_tokens(c, nil, false)
	c.model = nil
	coloring_release(c)
}

@(private = "file")
coloring_release :: proc(data: rawptr) {
	c := cast(^Model_Semantic_Coloring)data
	c.refs -= 1
	if c.refs > 0 do return
	delete(c.relevant_providers, lf_heap())
	delete(c.pending_edits)
	lf_free_later(c)
}

@(private = "file")
schedule :: proc(c: ^Model_Semantic_Coloring) {
	if !c.is_disposed do base.run_once_scheduler_schedule(&c.fetch, f64(ec.feature_debounce_information_get(c.f.debounce, c.model)))
}

@(private = "file")
schedule_if_needed :: proc(c: ^Model_Semantic_Coloring) {
	if !c.is_disposed && !base.run_once_scheduler_is_scheduled(&c.fetch) do schedule(c)
}

@(private = "file")
update_relevant_providers :: proc(c: ^Model_Semantic_Coloring) {
	delete(c.relevant_providers, lf_heap())
	c.relevant_providers = ec.language_feature_registry_all(c.f.providers, c.model, lf_heap())
}

@(private = "file")
cancel_request :: proc(c: ^Model_Semantic_Coloring) {
	if c.request_source != nil do base.cancellation_token_source_destroy(c.request_source, true)
	end_request(c)
}

@(private = "file")
end_request :: proc(c: ^Model_Semantic_Coloring) {
	c.request_source = nil
	c.request_id += 1
}

@(private = "file")
response_drop :: proc(c: ^Model_Semantic_Coloring) {
	lf_delete(c.response.result_id)
	delete(c.response.data, lf_heap())
	c.response = {}
}

@(private = "file")
provider_release :: proc(provider: ^ec.Document_Semantic_Tokens_Provider, result_id: string) {
	if provider.release_document_semantic_tokens != nil do provider.release_document_semantic_tokens(provider.data, result_id)
}

@(private = "file")
response_release :: proc(c: ^Model_Semantic_Coloring) {
	if c.response.provider != nil do provider_release(c.response.provider, c.response.result_id)
	response_drop(c)
}

@(private = "file")
set_tokens :: proc(c: ^Model_Semantic_Coloring, tokens: []ec.Sparse_Multiline_Tokens, is_complete: bool) {
	ec.tokenization_text_model_part_set_semantic_tokens(c.model.tokenization, tokens, is_complete)
}

@(private = "file")
clear_tokens :: proc(c: ^Model_Semantic_Coloring) {
	response_release(c)
	set_tokens(c, nil, false)
}

@(private = "file")
Tokens_Fetch :: struct {
	c:  ^Model_Semantic_Coloring, // a reference
	id: int,
}

@(private = "file")
fetch_drop :: proc(data: rawptr) {
	coloring_release((cast(^Tokens_Fetch)data).c)
	free(data, lf_heap())
}

@(private = "file")
fetch_now :: proc(c: ^Model_Semantic_Coloring) {
	if c.request_source != nil do return // there is already a request running, let it finish...
	if !has_document_semantic_tokens_provider(c.f.providers, c.model) {
		// there is no provider, but there may be semantic tokens set
		if c.response.provider != nil do set_tokens(c, nil, false)
		return
	}
	// this document is not visible, there is no need to fetch semantic tokens for it
	if !ec.text_model_is_attached_to_editor(c.model) do return

	c.request_source = base.cancellation_token_source_create()
	c.request_started = time.tick_now()
	c.providers_changed_during_request = false
	c.has_pending_changes = false
	clear(&c.pending_edits)
	fetch := new_clone(Tokens_Fetch{c, c.request_id}, lf_heap())
	c.refs += 1
	request := get_document_semantic_tokens(c.f.providers, c.model, c.response.provider, c.response.result_id, base.cancellation_token_source_token(c.request_source))
	base.promise_then(request, fetch, on_fetched, fetch_drop)
	base.promise_release(request)
}

@(private = "file")
on_fetched :: proc(data: rawptr, result: ^Document_Semantic_Tokens_Result, err: base.Error) {
	fetch := cast(^Tokens_Fetch)data
	defer fetch_drop(fetch)
	c := fetch.c
	if c.is_disposed || fetch.id != c.request_id {
		if err == nil && result != nil && result.tokens != nil && !c.is_disposed && is_registered(c.f, result.provider) do provider_release(result.provider, result_id_of(result.tokens))
		return
	}
	base.cancellation_token_source_destroy(c.request_source)
	end_request(c)

	if info, failed := err.?; failed {
		if !base.is_cancellation_error(err) && !strings.contains(info.message, "busy") do base.on_unexpected_error(err)
		// Semantic tokens eats up all errors and considers errors to mean that the result is temporarily not available
		// The API does not have a special error kind to express this...
		reschedule_if_needed(c) // More changes occurred while the request was running
		return
	}
	ec.feature_debounce_information_update(c.f.debounce, c.model, time.duration_milliseconds(time.tick_since(c.request_started)))
	if result == nil || !is_registered(c.f, result.provider) do clear_tokens(c)
	else do set_document_semantic_tokens(c, result.provider, result.tokens)
}

@(private = "file")
result_id_of :: proc(tokens: ec.Semantic_Tokens_Or_Edits) -> string {
	switch t in tokens {
	case ec.Semantic_Tokens: return t.result_id
	case ec.Semantic_Tokens_Edits: return t.result_id
	}
	return ""
}

@(private = "file")
reschedule_if_needed :: proc(c: ^Model_Semantic_Coloring) {
	if c.has_pending_changes || c.providers_changed_during_request do schedule_if_needed(c)
}

@(private = "file")
copy_tokens :: proc(src: []u32, src_offset: int, dest: []u32, dest_offset, count: int) {
	// protect against overflows
	length := min(count, len(dest) - dest_offset, len(src) - src_offset)
	for i in max(0, -dest_offset, -src_offset) ..< length do dest[dest_offset + i] = src[src_offset + i]
}

@(private = "file")
set_document_semantic_tokens :: proc(c: ^Model_Semantic_Coloring, provider: ^ec.Document_Semantic_Tokens_Provider, tokens: ec.Semantic_Tokens_Or_Edits) {
	styling := ec.semantic_tokens_styling_service_get_styling(c.f.styling, provider)
	old := c.response
	c.response = {}
	defer {
		lf_delete(old.result_id)
		delete(old.data, lf_heap())
	}
	if old.provider != nil do provider_release(old.provider, old.result_id)

	data: []u32 // owned
	result_id := result_id_of(tokens)
	switch t in tokens {
	case:
		set_tokens(c, nil, true)
		reschedule_if_needed(c)
		return
	case ec.Semantic_Tokens:
		data = slice.clone(t.data, lf_heap())
	case ec.Semantic_Tokens_Edits:
		request_full_refresh: bool
		data, request_full_refresh = apply_token_edits(old, t, styling)
		if data == nil {
			provider_release(provider, result_id)
			set_tokens(c, nil, true)
			if request_full_refresh && !c.is_disposed do base.run_once_scheduler_schedule(&c.fetch, 0)
			return
		}
	}

	c.response = {provider, lf_clone(result_id), data}
	pieces := ec.to_multiline_tokens2({result_id = result_id, data = data}, styling, ec.text_model_get_language_id(c.model), lf_heap())
	// Adjust incoming semantic tokens: more changes occurred while the request was running, and they are requested again
	for e in c.pending_edits do for &piece in pieces {
		ec.sparse_multiline_tokens_accept_edit(&piece, e.range, e.eol_count, e.first_line_length, e.last_line_length, e.first_unit)
	}
	set_tokens(c, pieces, true)
	delete(pieces, lf_heap())
	reschedule_if_needed(c)
}

// The new numbers, never nil if the edits are valid.
@(private = "file")
apply_token_edits :: proc(old: Tokens_Response, tokens: ec.Semantic_Tokens_Edits, styling: ^ec.Semantic_Tokens_Provider_Styling) -> (data: []u32, request_full_refresh: bool) {
	if old.provider == nil do return nil, false // not possible!
	delta_length := 0
	for edit in tokens.edits do delta_length += len(edit.data) - edit.delete_count
	src := old.data
	dest_length := len(src) + delta_length
	if dest_length < 0 {
		ec.semantic_tokens_provider_styling_warn_invalid_edit_delete_count(styling, old.result_id, tokens.result_id, len(src), delta_length)
		return nil, true
	}
	for edit, i in tokens.edits do if edit.start > len(src) || edit.start < 0 {
		ec.semantic_tokens_provider_styling_warn_invalid_edit_start(styling, old.result_id, tokens.result_id, i, edit.start, len(src))
		return nil, true
	}
	// One more, so that no tokens at all are not nil
	dest := make([]u32, dest_length + 1, lf_heap())[:dest_length]

	src_last_start, dest_last_start := len(src), dest_length
	#reverse for edit in tokens.edits {
		copy_count := src_last_start - (edit.start + edit.delete_count)
		if copy_count > 0 {
			copy_tokens(src, src_last_start - copy_count, dest, dest_last_start - copy_count, copy_count)
			dest_last_start -= copy_count
		}
		if len(edit.data) > 0 {
			copy_tokens(edit.data, 0, dest, dest_last_start - len(edit.data), len(edit.data))
			dest_last_start -= len(edit.data)
		}
		src_last_start = edit.start
	}
	if src_last_start > 0 do copy_tokens(src, 0, dest, 0, src_last_start)
	return dest, false
}

@(private)
register_semantic_tokens :: proc() {
	register_get_semantic_tokens()
	register_viewport_semantic_tokens()
	ec.register_editor_feature(proc(services: ^platform.Services) -> base.Disposable {
		return {data = document_semantic_tokens_feature_create(services), dispose = proc(data: rawptr, _: u64) {
			document_semantic_tokens_feature_destroy(cast(^Document_Semantic_Tokens_Feature)data)
		}}
	})
}
