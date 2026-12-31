// Ported from vscode/src/vs/editor/contrib/wordHighlighter/browser/textualHighlightProvider.ts (MIT)
//
// Highlights every occurrence of the word at the cursor, for languages without a better provider.
package editor_contrib

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// One per window, stored in its services.
Textual_Multi_Document_Highlight_Feature :: struct {
	provider:           ec.Document_Highlight_Provider,
	multi_provider:     ec.Multi_Document_Highlight_Provider,
	registration:       base.Disposable,
	multi_registration: base.Disposable,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// Registers the providers the first time that it is called for a window.
textual_highlight_feature_ensure :: proc(services: ^platform.Services) {
	if platform.services_get(services, Textual_Multi_Document_Highlight_Feature) != nil do return
	features := platform.services_get(services, ec.Language_Features_Service)
	f := new(Textual_Multi_Document_Highlight_Feature, heap())
	f.provider = {provide_document_highlights = provide_document_highlights}
	f.multi_provider = {selector = ec.Language_Filter{language = "*"}, provide_multi_document_highlights = provide_multi_document_highlights}
	f.registration = ec.language_feature_registry_register(&features.document_highlight_provider, "*", &f.provider)
	f.multi_registration = ec.language_feature_registry_register(&features.multi_document_highlight_provider, "*", &f.multi_provider)
	platform.services_set(services, f)
}

textual_highlight_feature_destroy :: proc(services: ^platform.Services) {
	f := platform.services_get(services, Textual_Multi_Document_Highlight_Feature)
	if f == nil do return
	platform.services_set(services, (^Textual_Multi_Document_Highlight_Feature)(nil))
	base.dispose(&f.registration)
	base.dispose(&f.multi_registration)
	free(f, heap())
}

is_textual_highlight_provider :: proc(provider: ^ec.Document_Highlight_Provider) -> bool {
	return provider.provide_document_highlights == provide_document_highlights
}

// Never nil: nil means that there is no answer.
@(private = "file")
find :: proc(model: ^ec.Text_Model, word: string16) -> []ec.Document_Highlight {
	matches := ec.text_model_find_matches(model, word, nil, false, true, ec.USUAL_WORD_SEPARATORS, false, allocator = context.temp_allocator)
	out := make([]ec.Document_Highlight, max(len(matches), 1), heap())
	for match, i in matches do out[i] = {range = match.range, kind = .Text}
	return out[:len(matches)]
}

@(private = "file")
provide_document_highlights :: proc(_: rawptr, model: ^ec.Text_Model, position: ec.Position, _: base.Cancellation_Token) -> ^base.Promise([]ec.Document_Highlight) {
	if ec.text_model_is_disposed(model) do return nil
	word, ok := ec.text_model_get_word_at_position(model, position)
	highlights := find(model, base.text_clone(word.word, context.temp_allocator)) if ok else make([]ec.Document_Highlight, 1, heap())[:0]
	return base.promise_resolved(highlights, proc(value: []ec.Document_Highlight) {free(raw_data(value), heap())})
}

@(private = "file")
provide_multi_document_highlights :: proc(
	_: rawptr,
	primary_model: ^ec.Text_Model,
	position: ec.Position,
	other_models: []^ec.Text_Model,
	_: base.Cancellation_Token,
) -> ^base.Promise([]ec.Multi_Document_Highlight) {
	if ec.text_model_is_disposed(primary_model) do return nil
	out := make([]ec.Multi_Document_Highlight, 1 + len(other_models), heap())
	count := 0
	if word, ok := ec.text_model_get_word_at_position(primary_model, position); ok {
		text := base.text_clone(word.word, context.temp_allocator)
		for i in 0 ..= len(other_models) {
			model := primary_model if i == 0 else other_models[i - 1]
			if ec.text_model_is_disposed(model) do continue
			out[count] = {uri = base.uri_clone(model.uri, heap()), highlights = find(model, text)}
			count += 1
		}
	}
	return base.promise_resolved(out[:count], proc(value: []ec.Multi_Document_Highlight) {
		for entry in value {
			base.uri_destroy(entry.uri, heap())
			free(raw_data(entry.highlights), heap())
		}
		free(raw_data(value), heap())
	})
}
