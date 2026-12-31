// Ported from vscode/src/vs/editor/browser/services/editorWorkerService.ts (MIT)
//
// The providers that the service registers: links in any text, and completions from the words of the open documents. The computations
// are the ec.editor_worker_* procedures, which run on the thread pool with a copy of the text. So there is no worker to start, stop or
// synchronize, and nothing to call through this service.
package editor_browser

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

Editor_Worker_Service :: struct {
	models:             ^ec.Model_Service,
	configuration:      ^ec.Text_Resource_Configuration_Service,
	link_provider:      ec.Link_Provider,
	word_provider:      ec.Completion_Item_Provider,
	link_registration:  base.Disposable,
	words_registration: base.Disposable,
}

// Needs ec.Model_Service and ec.Language_Features_Service in `services`; `configuration` is borrowed.
editor_worker_service_create :: proc(services: ^platform.Services, configuration: ^ec.Text_Resource_Configuration_Service) -> ^Editor_Worker_Service {
	features := platform.services_get(services, ec.Language_Features_Service)
	models := platform.services_get(services, ec.Model_Service)
	assert(features != nil && models != nil, "Create an ec.Model_Service and an ec.Language_Features_Service first")
	s := new(Editor_Worker_Service, runtime.heap_allocator())
	s.models = models
	s.configuration = configuration
	s.link_provider = {data = s, provide_links = provide_links}
	s.word_provider = {data = s, debug_display_name = "wordbasedCompletions", provide_completion_items = provide_word_completions}
	s.link_registration = ec.language_feature_registry_register(&features.link_provider, ec.Language_Filter{language = "*", has_access_to_all_models = true}, &s.link_provider)
	s.words_registration = ec.language_feature_registry_register(&features.completion_provider, "*", &s.word_provider)
	return s
}

editor_worker_service_destroy :: proc(s: ^Editor_Worker_Service) {
	if s == nil do return
	base.dispose(&s.link_registration)
	base.dispose(&s.words_registration)
	free(s, runtime.heap_allocator())
}

@(private = "file")
provide_links :: proc(_: rawptr, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Links_List)) {
	Result :: Maybe(ec.Links_List)
	if !ec.editor_worker_can_compute(model) do return base.promise_resolved(Result(ec.Links_List{})) // File too large
	Request :: struct {
		out: ^base.Promise(Result),
		job: ^base.Promise([]ec.Link),
	}
	request_free :: proc(data: rawptr) {
		r := cast(^Request)data
		base.promise_release(r.job)
		base.promise_release(r.out)
		free(r, runtime.heap_allocator())
	}
	r := new(Request, runtime.heap_allocator())
	r.out = base.promise_create(Result)
	r.job = ec.editor_worker_compute_links(model, token)
	out := base.promise_retain(r.out)
	_ = base.promise_then(r.job, r, proc(data: rawptr, links: []ec.Link, err: base.Error) {
		r := cast(^Request)data
		defer request_free(r)
		if err != nil {
			base.promise_reject(r.out, err)
			return
		}
		// The list keeps the promise that owns the links.
		base.promise_resolve(r.out, Result(ec.Links_List{links = links, disposer = {base.promise_retain(r.job), proc(data: rawptr) {
			base.promise_release(cast(^base.Promise([]ec.Link))data)
		}}}))
	}, request_free)
	return out
}

@(private = "file")
provide_word_completions :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, _: ec.Completion_Context, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Completion_List)) {
	Result :: Maybe(ec.Completion_List)
	s := cast(^Editor_Worker_Service)data
	// "offWithInlineSuggestions" also needs Copilot's setting to be on, so here it is the same as "matchingDocuments".
	mode := ec.text_resource_configuration_service_get_value(s.configuration, model.uri, "editor.wordBasedSuggestions", position).(string) or_else ""
	if mode == "off" do return base.promise_resolved(Result(nil))

	models := make([dynamic]^ec.Text_Model, context.temp_allocator)
	if mode == "currentDocument" {
		// only current file and only if not too large
		if ec.editor_worker_can_compute(model) do append(&models, model)
	} else {
		// either all files or files of same language
		for candidate in ec.model_service_get_models(s.models, context.temp_allocator) {
			if !ec.editor_worker_can_compute(candidate) do continue
			if candidate == model do inject_at(&models, 0, candidate)
			else if mode == "allDocuments" || ec.text_model_get_language_id(candidate) == ec.text_model_get_language_id(model) do append(&models, candidate)
		}
	}
	if len(models) == 0 do return base.promise_resolved(Result(nil)) // File too large, no other files

	configuration := ec.language_configuration_service_get_language_configuration(s.models.services.language_configuration, ec.text_model_get_language_id(model))
	word, has_word := ec.text_model_get_word_at_position(model, position)
	replace := ec.range_from_positions(position)
	if has_word do replace = ec.range_create(position.line_number, word.start_column, position.line_number, word.end_column)

	Request :: struct {
		out:             ^base.Promise(Result),
		job:             ^base.Promise([]string16),
		insert, replace: ec.Range,
		time:            base.Stop_Watch,
	}
	List :: struct {
		job:   ^base.Promise([]string16), // owns the words
		items: []ec.Completion_Item,
	}
	request_free :: proc(data: rawptr) {
		r := cast(^Request)data
		base.promise_release(r.job)
		base.promise_release(r.out)
		free(r, runtime.heap_allocator())
	}
	r := new(Request, runtime.heap_allocator())
	r.replace = replace
	r.insert = ec.range_set_end_position(replace, position.line_number, position.column)
	r.time = base.stop_watch_create()
	r.out = base.promise_create(Result)
	r.job = ec.editor_worker_textual_suggest(models[:], word.word if has_word else "", ec.resolved_language_configuration_get_word_definition(configuration), token)
	out := base.promise_retain(r.out)
	_ = base.promise_then(r.job, r, proc(data: rawptr, words: []string16, err: base.Error) {
		r := cast(^Request)data
		defer request_free(r)
		if err != nil {
			base.promise_reject(r.out, err)
			return
		}
		list := new(List, runtime.heap_allocator())
		list.job = base.promise_retain(r.job)
		list.items = make([]ec.Completion_Item, len(words), runtime.heap_allocator())
		for w, i in words do list.items[i] = {kind = .Text, label = {label = w}, insert_text = w, range = {r.insert, r.replace}}
		base.promise_resolve(r.out, Result(ec.Completion_List {
			suggestions = list.items,
			duration    = base.stop_watch_elapsed(r.time),
			disposer    = {list, proc(data: rawptr) {
				list := cast(^List)data
				delete(list.items, runtime.heap_allocator())
				base.promise_release(list.job)
				free(list, runtime.heap_allocator())
			}},
		}))
	}, request_free)
	return out
}
