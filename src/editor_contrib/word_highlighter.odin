// Ported from vscode/src/vs/editor/contrib/wordHighlighter/browser/wordHighlighter.ts (MIT)
//
// Highlights the occurrences of the symbol at the cursor, in this editor or in all visible ones. The word that is looked for is shared by
// all editors: the one with the focus sets it.
package editor_contrib

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

WORD_HIGHLIGHTER_CONTRIBUTION_ID :: "editor.contrib.wordHighlighter"

HAS_WORD_HIGHLIGHTS := platform.Raw_Context_Key{key = "hasWordHighlights", default_value = false}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// ---------------------------------------------------------------------------------------------------------------------
// Asking the providers

@(private = "file")
Highlights :: []ec.Document_Highlight
@(private = "file")
Multi_Highlights :: []ec.Multi_Document_Highlight

// All providers but the textual one, together, without the ranges that are there already.
@(private = "file")
merge_occurrences :: proc(providers: []^ec.Document_Highlight_Provider, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token) -> ^base.Promise(Highlights) {
	Merge :: struct {
		out:      ^base.Promise(Highlights),
		promises: []^base.Promise(Highlights), // nil = no answer
		pending:  int,
	}
	settle :: proc(m: ^Merge) {
		m.pending -= 1
		if m.pending > 0 do return
		merged := make([dynamic]ec.Document_Highlight, heap())
		seen: map[ec.Range]struct{}
		seen.allocator = context.temp_allocator
		for promise in m.promises {
			if promise != nil do for highlight in promise.value {
				if highlight.range in seen do continue
				seen[highlight.range] = {}
				append(&merged, highlight)
			}
			base.promise_release(promise)
		}
		base.promise_resolve(m.out, merged[:])
		base.promise_release(m.out)
		delete(m.promises, heap())
		free(m, heap())
	}
	m := new(Merge, heap())
	m.out = base.promise_create(Highlights, proc(value: Highlights) {delete(value, heap())})
	out := base.promise_retain(m.out)
	m.promises = make([]^base.Promise(Highlights), len(providers), heap())
	m.pending = 1
	for provider, i in providers {
		promise := provider.provide_document_highlights(provider.data, model, position, token)
		m.promises[i] = promise
		if promise == nil do continue
		m.pending += 1
		base.promise_then(promise, m, proc(data: rawptr, _: Highlights, err: base.Error) {
			if err != nil do base.on_unexpected_external_error(err)
			settle(cast(^Merge)data)
		}, proc(data: rawptr) {settle(cast(^Merge)data)})
	}
	settle(m)
	return out
}

// Empty when no provider has an answer. An answer without highlights is an answer: other providers are not asked then.
get_occurrences_at_position :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Document_Highlight_Provider),
	model: ^ec.Text_Model,
	position: ec.Position,
	token: base.Cancellation_Token,
	merge_providers: bool,
) -> ^base.Promise([]ec.Document_Highlight) {
	if merge_providers {
		all := ec.language_feature_registry_ordered(registry, model, allocator = context.temp_allocator)
		providers := make([dynamic]^ec.Document_Highlight_Provider, context.temp_allocator)
		for provider in all do if !is_textual_highlight_provider(provider) do append(&providers, provider)
		return merge_occurrences(providers[:] if len(providers) > 0 else all, model, position, token)
	}
	return ask_providers_in_order(registry, model, token, new_clone(position, heap()), proc(data: rawptr, provider: ^ec.Document_Highlight_Provider, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise([]ec.Document_Highlight) {
		return provider.provide_document_highlights(provider.data, model, (cast(^ec.Position)data)^, token)
	}, proc(value: []ec.Document_Highlight) -> bool {return value != nil}, proc(data: rawptr) {free(data, heap())})
}

// `other_models` is copied. Models that close in the meantime are left out.
get_occurrences_across_multiple_models :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Multi_Document_Highlight_Provider),
	models: ^ec.Model_Service,
	model: ^ec.Text_Model,
	position: ec.Position,
	token: base.Cancellation_Token,
	other_models: []^ec.Text_Model,
) -> ^base.Promise([]ec.Multi_Document_Highlight) {
	Ask :: struct {
		models:   ^ec.Model_Service,
		position: ec.Position,
		others:   []^ec.Text_Model,
	}
	a := new(Ask, heap())
	a^ = {models, position, slice.clone(other_models, heap())}
	return ask_providers_in_order(registry, model, token, a, proc(data: rawptr, provider: ^ec.Multi_Document_Highlight_Provider, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise([]ec.Multi_Document_Highlight) {
		a := cast(^Ask)data
		open := ec.model_service_get_models(a.models, context.temp_allocator)
		filtered := make([dynamic]^ec.Text_Model, context.temp_allocator)
		for other in a.others {
			if !slice.contains(open, other) || !ec.should_synchronize_model(other) do continue
			if ec.language_selector_score(provider.selector, other.uri, ec.text_model_get_language_id(other), true) > 0 do append(&filtered, other)
		}
		return provider.provide_multi_document_highlights(provider.data, model, a.position, filtered[:], token)
	}, proc(value: []ec.Multi_Document_Highlight) -> bool {return value != nil}, proc(data: rawptr) {
		a := cast(^Ask)data
		delete(a.others, heap())
		free(a, heap())
	})
}

@(private = "file")
execute_document_highlights :: proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, _: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
	features := platform.services_get(services, ec.Language_Features_Service)
	if features == nil do return base.promise_rejected(base.Js_Value, base.error_create("There are no language features"))
	overrides := platform.Configuration_Overrides{resource = model.uri, override_identifier = ec.text_model_get_language_id(model)}
	merge := platform.configuration_service_get_bool(services.configuration, "editor.occurrencesHighlightFromAllProviders", false, overrides)
	textual_highlight_feature_ensure(services)
	source := get_occurrences_at_position(&features.document_highlight_provider, model, position, nil, merge)
	defer base.promise_release(source)

	out := platform.command_result_create()
	base.promise_then(source, base.promise_retain(out), proc(data: rawptr, highlights: Highlights, err: base.Error) {
		out := cast(^base.Promise(base.Js_Value))data
		defer base.promise_release(out)
		if err != nil {
			base.promise_reject(out, err)
			return
		}
		allocator := platform.command_result_allocator()
		list := base.js_array_create(allocator)
		for highlight in highlights {
			range := base.js_object_create(allocator)
			base.js_object_set(range, "startLineNumber", f64(highlight.range.start_line_number))
			base.js_object_set(range, "startColumn", f64(highlight.range.start_column))
			base.js_object_set(range, "endLineNumber", f64(highlight.range.end_line_number))
			base.js_object_set(range, "endColumn", f64(highlight.range.end_column))
			entry := base.js_object_create(allocator)
			base.js_object_set(entry, "range", range)
			base.js_object_set(entry, "kind", f64(highlight.kind))
			append(&list.items, entry)
		}
		base.promise_resolve(out, list)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(base.Js_Value))data)})
	return out
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Request :: struct {
	owner:     ^Word_Highlighter,
	delay:     Maybe(f64),
	selection: ec.Selection,
	others:    []^ec.Text_Model, // owned
	source:    ^base.Cancellation_Token_Source,
	reference: ^base.Promise(^ec.Resolved_Text_Editor_Model), // until the providers are asked
	uri:       base.Uri, // of `single`; owned
	single:    ^base.Promise(Highlights),
	multi:     ^base.Promise(Multi_Highlights),
	waiting:   base.Disposable,
}

@(private = "file")
Query :: struct {
	exists:         bool,
	has_model_info: bool,
	uri:            base.Uri, // owned
	selection:      ec.Selection,
}

@(private = "file")
query: Query

// Decorations by the uri of their document. Everything is owned; the ids are copies.
@(private = "file")
stored_decoration_ids: map[string][]string

Word_Highlighter :: struct {
	editor:                       ^eb.Code_Editor,
	features:                     ^ec.Language_Features_Service,
	editors:                      ^eb.Code_Editor_Service,
	models:                       ^ec.Model_Service,
	documents:                    ^ec.Text_Model_Service,
	configuration:                ^platform.Configuration_Service,
	model:                        ^ec.Text_Model, // only compared unless the editor still has it
	uri:                          base.Uri, // of model; owned
	decorations:                  eb.Editor_Decorations_Collection,
	disposables:                  base.Disposable_Store,
	occurrences_highlight:        ec.Occurrences_Highlight,
	from_all_providers:           bool,
	occurrences_highlight_delay:  f64,
	request:                      ^Request, // also while its result waits to be rendered
	last_position_change:         base.Stop_Watch,
	render_timer:                 base.Timer,
	has_word_highlights:          platform.Context_Key,
	ignore_position_change_event: bool,
	run_delayer:                  base.Delayer(struct{}),
	restore_delay:                f64,
	last_change_source_is_api:    bool,
	last_change_reason:           ec.Cursor_Change_Reason,
}

Word_Highlighter_Contribution :: struct {
	editor:           ^eb.Code_Editor,
	word_highlighter: ^Word_Highlighter, // nil: the editor shows nothing, or something too large
	listener:         base.Disposable,
}

word_highlighter_contribution_get :: proc(editor: ^eb.Code_Editor) -> ^Word_Highlighter_Contribution {
	return cast(^Word_Highlighter_Contribution)eb.code_editor_get_contribution(editor, WORD_HIGHLIGHTER_CONTRIBUTION_ID)
}

@(private = "file")
query_clear :: proc() {
	if query.has_model_info do base.uri_destroy(query.uri, heap())
	query = {}
}

@(private = "file")
key_of :: proc(uri: base.Uri) -> string {return base.uri_to_string(uri, allocator = context.temp_allocator)}

@(private = "file")
stored_ids_delete :: proc(uri: base.Uri) {
	key, ids := delete_key(&stored_decoration_ids, key_of(uri))
	if key == "" do return
	for id in ids do delete(id, heap())
	delete(ids, heap())
	delete(key, heap())
}

@(private = "file")
stored_ids_set :: proc(uri: base.Uri, ids: []string) {
	stored_ids_delete(uri)
	if stored_decoration_ids.allocator.procedure == nil do stored_decoration_ids.allocator = heap()
	copies := make([]string, len(ids), heap())
	for id, i in ids do copies[i] = strings.clone(id, heap())
	stored_decoration_ids[strings.clone(key_of(uri), heap())] = copies
}

@(private = "file")
word_highlighter_create :: proc(editor: ^eb.Code_Editor) -> ^Word_Highlighter {
	h := new(Word_Highlighter, heap())
	services := editor.services
	h.editor = editor
	h.features = platform.services_get(services, ec.Language_Features_Service)
	h.editors = platform.services_get(services, eb.Code_Editor_Service)
	h.models = platform.services_get(services, ec.Model_Service)
	h.documents = platform.services_get(services, ec.Text_Model_Service)
	h.configuration = services.configuration
	h.model = eb.code_editor_get_model(editor)
	h.uri = base.uri_clone(h.model.uri, heap())
	h.decorations = {editor = editor}
	h.disposables.items.allocator = heap()
	h.has_word_highlights = platform.raw_context_key_bind_to(HAS_WORD_HIGHLIGHTS, editor.context_key_service)
	options := eb.code_editor_get_options(editor)
	h.occurrences_highlight = options.occurrences_highlight
	h.from_all_providers = options.occurrences_highlight_from_all_providers
	base.delayer_init(&h.run_delayer, 50)
	update_delay(h)
	add :: proc(h: ^Word_Highlighter, d: base.Disposable) {base.store_add(&h.disposables, d)}

	add(h, base.subscribe(&editor.on_did_change_cursor_position, h, proc(data: rawptr, e: ec.Cursor_Position_Changed_Event) {
		h := cast(^Word_Highlighter)data
		// We are changing the position => ignore this event
		if h.ignore_position_change_event || h.occurrences_highlight == .Off do return
		h.last_change_source_is_api = e.source == "api"
		h.last_change_reason = e.reason
		base.delayer_run(&h.run_delayer, h, proc(data: rawptr) {on_position_changed(cast(^Word_Highlighter)data)})
	}))
	add(h, base.subscribe(eb.code_editor_on_did_focus_editor_text(editor), h, proc(data: rawptr, _: struct{}) {
		h := cast(^Word_Highlighter)data
		if h.occurrences_highlight == .Off || h.request != nil do return
		base.delayer_run(&h.run_delayer, h, proc(data: rawptr) {run(cast(^Word_Highlighter)data)})
	}))
	add(h, base.subscribe(&editor.on_did_change_model_content, h, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		h := cast(^Word_Highlighter)data
		if h.uri.scheme != "output" do stop_all(h)
	}))
	add(h, base.subscribe(&editor.on_did_change_model, h, proc(data: rawptr, e: ec.Model_Changed_Event) {
		h := cast(^Word_Highlighter)data
		if e.new_model_url == nil && e.old_model_url != nil do stop_singular(h)
		else if query.exists do run(h)
	}))
	add(h, base.subscribe(&editor.on_did_change_configuration, h, on_configuration))
	add(h, base.subscribe(&h.configuration.on_did_change_configuration, h, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if platform.configuration_change_event_affects_configuration(e, "editor.occurrencesHighlightDelay") do update_delay(cast(^Word_Highlighter)data)
	}))
	add(h, base.subscribe(eb.code_editor_on_did_blur_editor_widget(editor), h, proc(data: rawptr, _: struct{}) {
		h := cast(^Word_Highlighter)data
		is_cell :: proc(editor: ^eb.Code_Editor) -> bool {
			model := eb.code_editor_get_model(editor)
			return model != nil && model.uri.scheme == base.SCHEMAS_VSCODE_NOTEBOOK_CELL
		}
		// Going from one cell of a notebook to another keeps the highlights.
		active := eb.code_editor_service_get_focused_code_editor(h.editors)
		if active == nil || is_cell(active) && !is_cell(h.editor) do stop_all(h)
	}))

	// if there is a query already, highlight off that query
	if query.exists do run(h)
	return h
}

@(private = "file")
word_highlighter_destroy :: proc(h: ^Word_Highlighter) {
	stop_singular(h)
	base.store_destroy(&h.disposables)
	base.delayer_destroy(&h.run_delayer)
	eb.code_editor_decorations_collection_destroy(&h.decorations)
	base.uri_destroy(h.uri, heap())
	free(h, heap())
}

@(private = "file")
update_delay :: proc(h: ^Word_Highlighter) {
	#partial switch value in platform.configuration_service_get_value(h.configuration, "editor.occurrencesHighlightDelay") {
	case f64: h.occurrences_highlight_delay = value
	case: h.occurrences_highlight_delay = 0
	}
}

@(private = "file")
on_configuration :: proc(data: rawptr, e: ec.Configuration_Changed_Event) {
	h := cast(^Word_Highlighter)data
	options := eb.code_editor_get_options(h.editor)
	if h.occurrences_highlight != options.occurrences_highlight {
		h.occurrences_highlight = options.occurrences_highlight
		switch h.occurrences_highlight {
		case .Off: stop_all(h)
		case .Single_File: stop_all(h, query.uri if query.has_model_info else nil)
		case .Multi_File: if query.exists do run(h, true)
		}
	}
	if e.values[.Occurrences_Highlight_From_All_Providers] {
		h.from_all_providers = options.occurrences_highlight_from_all_providers
		stop_all(h)
		if h.occurrences_highlight != .Off do run(h)
	}
}

word_highlighter_has_decorations :: proc(h: ^Word_Highlighter) -> bool {return eb.editor_decorations_collection_length(&h.decorations) > 0}

word_highlighter_restore :: proc(h: ^Word_Highlighter, delay: f64) {
	if h.occurrences_highlight == .Off do return
	h.restore_delay = delay
	base.delayer_run(&h.run_delayer, h, proc(data: rawptr) {
		h := cast(^Word_Highlighter)data
		run(h, false, h.restore_delay)
	})
}

word_highlighter_trigger :: proc(h: ^Word_Highlighter) {
	base.delayer_cancel(&h.run_delayer)
	run(h, false, 0) // immediate rendering (delay = 0)
}

word_highlighter_stop :: proc(h: ^Word_Highlighter) {
	if h.occurrences_highlight != .Off do stop_all(h)
}

@(private = "file")
word_highlighter_move :: proc(h: ^Word_Highlighter, forward: bool) {
	position, has_position := eb.code_editor_get_position(h.editor).?
	highlights := eb.editor_decorations_collection_get_ranges(&h.decorations, context.temp_allocator)
	if !has_position || len(highlights) == 0 do return
	slice.stable_sort_by(highlights, proc(a, b: ec.Range) -> bool {return ec.range_compare_ranges_using_starts(a, b) < 0})
	index := -1
	for range, i in highlights do if ec.range_contains_position(range, position) {
		index = i
		break
	}
	n := len(highlights)
	new_index := (index + 1) % n if forward else (index - 1 + n) %% n
	dest := highlights[new_index]

	h.ignore_position_change_event = true
	defer h.ignore_position_change_event = false
	eb.code_editor_set_position(h.editor, ec.range_get_start_position(dest))
	eb.code_editor_reveal_range_in_center_if_outside_viewport(h.editor, dest)
	if word, ok := get_word(h); ok {
		line := base.utf16_to_string(ec.text_model_get_line_content(h.model, dest.start_line_number), context.temp_allocator)
		ui.aria_alert(fmt.tprintf("%s, %d of %d for '%s'", line, new_index + 1, n, base.utf16_to_string(word.word, context.temp_allocator)))
	}
}

@(private = "file")
remove_single_decorations :: proc(h: ^Word_Highlighter) {
	if eb.code_editor_get_model(h.editor) != h.model {
		for editor in eb.code_editor_service_list_code_editors(h.editors) {
			model := eb.code_editor_get_model(editor)
			if model == nil || !base.resources_is_equal(model.uri, h.uri) do continue
			if c := word_highlighter_contribution_get(editor); c != nil && c.word_highlighter != nil do return // has another highlighter
		}
		stored_ids_delete(h.uri)
		return
	}
	ids, ok := stored_decoration_ids[key_of(h.uri)]
	if !ok do return
	eb.code_editor_remove_decorations(h.editor, ids)
	stored_ids_delete(h.uri)
	if word_highlighter_has_decorations(h) {
		eb.editor_decorations_collection_clear(&h.decorations)
		platform.context_key_set(h.has_word_highlights, false)
	}
}

@(private = "file")
remove_all_decorations :: proc(h: ^Word_Highlighter, preserved_model: Maybe(base.Uri)) {
	delete_uris := make([dynamic]base.Uri, context.temp_allocator)
	for editor in slice.clone(eb.code_editor_service_list_code_editors(h.editors), context.temp_allocator) {
		model := eb.code_editor_get_model(editor)
		if model == nil do continue
		if preserved, ok := preserved_model.?; ok && base.resources_is_equal(model.uri, preserved) do continue
		ids, has_ids := stored_decoration_ids[key_of(model.uri)]
		if !has_ids do continue
		append(&delete_uris, base.uri_clone(model.uri, context.temp_allocator))
		eb.code_editor_remove_decorations(editor, ids)

		c := word_highlighter_contribution_get(editor)
		if c == nil || c.word_highlighter == nil do continue
		other := c.word_highlighter
		if word_highlighter_has_decorations(other) {
			eb.editor_decorations_collection_clear(&other.decorations)
			cancel_request(other)
			platform.context_key_set(other.has_word_highlights, false)
		}
	}
	for uri in delete_uris do stored_ids_delete(uri)
}

@(private = "file")
request_free :: proc(r: ^Request) {
	base.dispose(&r.waiting)
	base.cancellation_token_source_destroy(r.source)
	base.promise_release(r.reference)
	base.promise_release(r.single)
	base.promise_release(r.multi)
	base.uri_destroy(r.uri, heap())
	delete(r.others, heap())
	free(r, heap())
}

// Cancels any request and the rendering of its result.
@(private = "file")
cancel_request :: proc(h: ^Word_Highlighter) {
	base.clear_timeout(h.render_timer)
	h.render_timer = 0
	r := h.request
	if r == nil do return
	h.request = nil
	base.dispose(&r.waiting)
	base.cancellation_token_source_cancel(r.source)
	request_free(r)
}

@(private = "file")
stop_singular :: proc(h: ^Word_Highlighter) {
	// Remove any existing decorations + a possible query, and re-run to update decorations
	remove_single_decorations(h)
	if eb.code_editor_has_text_focus(h.editor) {
		model := eb.code_editor_get_model(h.editor)
		model_is_cell := model != nil && model.uri.scheme == base.SCHEMAS_VSCODE_NOTEBOOK_CELL
		query_is_cell := query.has_model_info && query.uri.scheme == base.SCHEMAS_VSCODE_NOTEBOOK_CELL
		if !model_is_cell && !query_is_cell { 	// clear query if focused non-nb editor
			query_clear()
			run(h)
		} else if query.has_model_info { 	// remove model info to account for nb cell being disposed
			query_clear()
			query.exists = true
		}
	}
	cancel_request(h)
}

@(private = "file")
stop_all :: proc(h: ^Word_Highlighter, preserved_model: Maybe(base.Uri) = nil) {
	remove_all_decorations(h, preserved_model)
	cancel_request(h)
}

@(private = "file")
on_position_changed :: proc(h: ^Word_Highlighter) {
	// disabled, typing & other
	if h.occurrences_highlight == .Off || !h.last_change_source_is_api && h.last_change_reason != .Explicit {
		stop_all(h)
		return
	}
	run(h)
}

@(private = "file")
get_word :: proc(h: ^Word_Highlighter) -> (word: ec.Word_At_Position, ok: bool) {
	selection := eb.code_editor_get_selection(h.editor).? or_return
	if eb.code_editor_get_model(h.editor) != h.model do return // the model may be gone
	return ec.text_model_get_word_at_position(h.model, {selection.start_line_number, selection.start_column})
}

// In the temp allocator. Upstream looks for diff editors in the list of code editors first, where they never are.
@(private = "file")
get_other_models_to_highlight :: proc(h: ^Word_Highlighter, model: ^ec.Text_Model) -> []^ec.Text_Model {
	is_notebook := model.uri.scheme == base.SCHEMAS_VSCODE_NOTEBOOK_CELL
	if !is_notebook && h.occurrences_highlight == .Single_File do return nil // multi-doc OFF
	out := make([dynamic]^ec.Text_Model, context.temp_allocator)
	for editor in eb.code_editor_service_list_code_editors(h.editors) {
		other := eb.code_editor_get_model(editor)
		if other == nil || other == model || is_notebook && other.uri.scheme != base.SCHEMAS_VSCODE_NOTEBOOK_CELL do continue
		append(&out, other)
	}
	return out[:]
}

@(private = "file")
run :: proc(h: ^Word_Highlighter, multi_file_config_change := false, delay: Maybe(f64) = nil) {
	if !eb.code_editor_has_text_focus(h.editor) { 	// new nb cell scrolled in, the model changed
		if !query.exists { 	// no previous query, nothing to highlight off of
			stop_all(h)
			return
		}
	} else {
		selection, has_selection := eb.code_editor_get_selection(h.editor).?
		word, has_word := get_word(h)
		// ignore multiline selection; the selection must be inside a word or surround one word at most
		if !has_selection || selection.start_line_number != selection.end_line_number || !has_word || word.start_column > selection.start_column || word.end_column < selection.end_column {
			query_clear()
			stop_all(h)
			return
		}
		query_clear()
		query = {exists = true, has_model_info = true, uri = base.uri_clone(h.uri, heap()), selection = selection}
	}

	h.last_position_change = base.stop_watch_create()
	model := eb.code_editor_get_model(h.editor)
	if model == nil do return

	others: []^ec.Text_Model
	if query.has_model_info && base.resources_is_equal(model.uri, query.uri) {
		// only trigger new worker requests from the primary model that initiated the query

		// check if the new queried word is contained in the range of a stored decoration for this model
		if !multi_file_config_change do if position, ok := eb.code_editor_get_position(h.editor).?; ok {
			for range in eb.editor_decorations_collection_get_ranges(&h.decorations, context.temp_allocator) {
				if ec.range_contains_position(range, position) do return
			}
		}

		// stop all previous actions if new word is highlighted
		// if we trigger the run off a setting change -> multifile highlighting, we do not want to remove decorations from this model
		stop_all(h, h.uri if multi_file_config_change else nil)
		if !query.has_model_info do return
		others = get_other_models_to_highlight(h, model)
	} else if h.uri.scheme == base.SCHEMAS_VSCODE_NOTEBOOK_CELL {
		// new highlighter coming from a different model, NOT the query model, need to create a text model reference
		if !query.has_model_info do return
		cancel_request(h)
		others = make([]^ec.Text_Model, 1, context.temp_allocator)
		others[0] = model
	} else {
		return
	}

	r := new(Request, heap())
	r.owner = h
	r.delay = delay
	r.selection = query.selection
	r.uri = base.uri_clone(query.uri, heap())
	r.others = slice.clone(others, heap())
	r.source = base.cancellation_token_source_create()
	h.request = r
	if h.documents == nil {
		compute(r, model)
		return
	}
	r.reference = h.documents.create_model_reference(h.documents.data, r.uri)
	r.waiting = base.promise_then(r.reference, r, proc(data: rawptr, resolved: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
		r := cast(^Request)data
		r.waiting = {}
		if err != nil || resolved.text_editor_model == nil {
			if err != nil do base.on_unexpected_error(err)
			cancel_request(r.owner)
			return
		}
		compute(r, resolved.text_editor_model)
		base.promise_release(r.reference)
		r.reference = nil
	})
}

@(private = "file")
compute :: proc(r: ^Request, model: ^ec.Text_Model) {
	h := r.owner
	position := ec.selection_get_position(r.selection)
	token := base.cancellation_token_source_token(r.source)
	if len(r.others) == 0 {
		r.single = get_occurrences_at_position(&h.features.document_highlight_provider, model, position, token, h.from_all_providers)
		r.waiting = base.promise_then(r.single, r, proc(data: rawptr, _: Highlights, err: base.Error) {on_highlights(cast(^Request)data, err)})
	} else {
		r.multi = get_occurrences_across_multiple_models(&h.features.multi_document_highlight_provider, h.models, model, position, token, r.others)
		r.waiting = base.promise_then(r.multi, r, proc(data: rawptr, _: Multi_Highlights, err: base.Error) {on_highlights(cast(^Request)data, err)})
	}
}

@(private = "file")
on_highlights :: proc(r: ^Request, err: base.Error) {
	r.waiting = {}
	h := r.owner
	if err != nil {
		base.on_unexpected_error(err)
		cancel_request(h)
		return
	}
	remaining := (r.delay.? or_else h.occurrences_highlight_delay) - base.stop_watch_elapsed(h.last_position_change)
	if remaining <= 0 {
		render_decorations(h)
		return
	}
	h.render_timer = base.set_timeout(remaining, h, proc(data: rawptr) {render_decorations(cast(^Word_Highlighter)data)})
}

// Sets the decorations of all editors whose document has highlights.
@(private = "file")
render_decorations :: proc(h: ^Word_Highlighter) {
	h.render_timer = 0
	r := h.request
	if r == nil do return
	h.request = nil // the events below may start another one
	defer request_free(r)

	Change :: struct {
		old: []string,
		new: []ec.Model_Delta_Decoration,
		ids: []string,
	}
	single := [1]ec.Multi_Document_Highlight{{uri = r.uri}}
	results := single[:]
	if r.multi != nil do results = r.multi.value
	else do single[0].highlights = r.single.value

	for editor in slice.clone(eb.code_editor_service_list_code_editors(h.editors), context.temp_allocator) {
		c := word_highlighter_contribution_get(editor)
		model := eb.code_editor_get_model(editor)
		if c == nil || model == nil do continue
		for result in results {
			if !base.resources_is_equal(result.uri, model.uri) do continue
			change: Change
			change.old = stored_decoration_ids[key_of(model.uri)]
			change.new = make([]ec.Model_Delta_Decoration, len(result.highlights), context.temp_allocator)
			for highlight, i in result.highlights do change.new[i] = {range = highlight.range, options = get_highlight_decoration_options(highlight.kind)}
			eb.code_editor_change_decorations(editor, &change, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
				change := cast(^Change)data
				context.allocator = context.temp_allocator
				change.ids = accessor.delta_decorations(accessor.data, change.old, change.new)
			})
			stored_ids_set(model.uri, change.ids)
			if len(change.new) > 0 && c.word_highlighter != nil {
				eb.editor_decorations_collection_set(&c.word_highlighter.decorations, change.new)
				platform.context_key_set(c.word_highlighter.has_word_highlights, true)
			}
			break
		}
	}
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
create_word_highlighter_if_possible :: proc(c: ^Word_Highlighter_Contribution) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil || ec.text_model_is_too_large_for_tokenization(model) || model.uri.scheme == base.SCHEMAS_ACCESSIBLE_VIEW do return
	c.word_highlighter = word_highlighter_create(c.editor)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	textual_highlight_feature_ensure(editor.services)
	c := new(Word_Highlighter_Contribution, heap())
	c.editor = editor
	c.listener = base.subscribe(&editor.on_did_change_model, c, proc(data: rawptr, e: ec.Model_Changed_Event) {
		c := cast(^Word_Highlighter_Contribution)data
		if h := c.word_highlighter; h != nil {
			// happens when switching tabs to a notebook that has focus in the cell list, no new model URI
			old, has_old := e.old_model_url.?
			if e.new_model_url == nil && !(has_old && old.scheme == base.SCHEMAS_VSCODE_NOTEBOOK_CELL) do word_highlighter_stop(h)
			word_highlighter_destroy(h)
			c.word_highlighter = nil
		}
		create_word_highlighter_if_possible(c)
	})
	create_word_highlighter_if_possible(c)
	return {
		data = c,
		dispose = proc(data: rawptr) {
			c := cast(^Word_Highlighter_Contribution)data
			base.dispose(&c.listener)
			if h := c.word_highlighter; h != nil {
				word_highlighter_destroy(h)
				c.word_highlighter = nil
			}
			free(c, heap())
		},
		save_view_state = proc(data: rawptr, _: runtime.Allocator) -> base.Js_Value {
			h := (cast(^Word_Highlighter_Contribution)data).word_highlighter
			return h != nil && word_highlighter_has_decorations(h)
		},
		restore_view_state = proc(data: rawptr, state: base.Js_Value) {
			if state.(bool) or_else false do restore_view_state(cast(^Word_Highlighter_Contribution)data)
		},
	}
}

@(private = "file")
restore_view_state :: proc(c: ^Word_Highlighter_Contribution) {
	if c.word_highlighter != nil do word_highlighter_restore(c.word_highlighter, 250)
}

word_highlighter_contribution_move_next :: proc(c: ^Word_Highlighter_Contribution) {
	if c.word_highlighter != nil do word_highlighter_move(c.word_highlighter, true)
}
word_highlighter_contribution_move_back :: proc(c: ^Word_Highlighter_Contribution) {
	if c.word_highlighter != nil do word_highlighter_move(c.word_highlighter, false)
}
word_highlighter_contribution_stop_highlighting :: proc(c: ^Word_Highlighter_Contribution) {
	if c.word_highlighter != nil do word_highlighter_stop(c.word_highlighter)
}

register_word_highlighter :: proc() {
	highlight_decorations_register()
	platform.register_raw_context_keys(&HAS_WORD_HIGHLIGHTS)
	_ = eb.register_model_and_position_command("_executeDocumentHighlights", execute_document_highlights)
	eb.register_editor_contribution(WORD_HIGHLIGHTER_CONTRIBUTION_ID, create, .Eager) // eager because it saves and restores view state
	ec.register_editor_feature(proc(services: ^platform.Services) -> base.Disposable {
		return {data = services, dispose = proc(data: rawptr, _: u64) {textual_highlight_feature_destroy(cast(^platform.Services)data)}}
	})

	register :: proc(id, label: string, precondition: ^platform.Context_Key_Expression, primary: u32, handler: proc(c: ^Word_Highlighter_Contribution)) {
		eb.register_editor_action({
			id           = id,
			label        = label,
			precondition = precondition,
			kb_opts      = {{kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS), primary = primary, weight = int(platform.Keybinding_Weight.Editor_Contrib)}},
		}, rawptr(handler), proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
			if c := word_highlighter_contribution_get(editor); c != nil do (cast(proc(c: ^Word_Highlighter_Contribution))data)(c)
			return nil
		})
	}
	has_highlights := platform.raw_context_key_expr(HAS_WORD_HIGHLIGHTS)
	register("editor.action.wordHighlight.next", "Go to Next Symbol Highlight", has_highlights, u32(base.Key_Code.F7), word_highlighter_contribution_move_next)
	register("editor.action.wordHighlight.prev", "Go to Previous Symbol Highlight", has_highlights, base.KEY_MOD_SHIFT | u32(base.Key_Code.F7), word_highlighter_contribution_move_back)
	register("editor.action.wordHighlight.trigger", "Trigger Symbol Highlight", nil, 0, restore_view_state)
}
