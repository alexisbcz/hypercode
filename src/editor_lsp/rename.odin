// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspRenameFeature.ts (MIT)
// and RenameAdapter of vscode/src/vs/workbench/api/common/extHostLanguageFeatures.ts (MIT)
package editor_lsp

import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private)
register_rename :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_RENAME, true, f, proc(data: rawptr, options: ^lsp.Rename_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.rename_provider, ec.Rename_Provider {
			data = r,
			provide_rename_edits = provide_rename_edits,
			resolve_rename_location = resolve_rename_location if options.prepare_provider.? or_else false else nil,
		})
		return registration_disposable(r)
	}))
}

// The editor shows a refusal next to the name instead of reporting an error. Takes over `asked`.
@(private = "file")
Refusal :: struct($T: typeid) {
	asked: ^base.Promise(T),
	out:   ^base.Promise(T),
}

@(private = "file")
refuse_errors :: proc(asked: ^base.Promise($T), refused: proc(reason: string) -> T) -> ^base.Promise(T) {
	State :: struct {
		using refusal: Refusal(T),
		refused:       proc(reason: string) -> T,
	}
	finish :: proc(s: ^State) {
		s.out.cancel = nil
		base.promise_release(s.asked)
		base.promise_release(s.out)
		free(s, heap())
	}
	s := new(State, heap())
	s.asked = asked
	s.out = base.promise_create(T)
	s.refused = refused
	s.out.cancel_data = asked
	s.out.cancel = proc(data: rawptr) {base.promise_cancel(cast(^base.Promise(T))data)}
	out := base.promise_retain(s.out)
	_ = base.promise_then(asked, s, proc(data: rawptr, value: T, err: base.Error) {
		self := cast(^State)data
		if err == nil {
			append(&self.out.sources, cast(^base.Promise_Header)base.promise_retain(self.asked))
			base.promise_resolve(self.out, value)
		} else if base.is_cancellation_error(err) {
			base.promise_reject(self.out, err)
		} else {
			// The message is borrowed from the promise that failed; without this source it would die first.
			append(&self.out.sources, cast(^base.Promise_Header)base.promise_retain(self.asked))
			base.promise_resolve(self.out, self.refused(base.get_error_message(self.asked.error)))
		}
		finish(self)
	}, proc(data: rawptr) {finish(cast(^State)data)})
	return out
}

@(private = "file")
provide_rename_edits :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, new_name: string16, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Rename_Edits)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	params := lsp.Rename_Params{text_document = document, position = at, new_name = base.utf16_to_string(new_name, q.allocator)}
	asked := query_send(q, lsp.TEXT_DOCUMENT_RENAME, params, Maybe(ec.Rename_Edits), proc(q: ^Query, answer: Maybe(lsp.Workspace_Edit)) -> Maybe(ec.Rename_Edits) {
		edit, ok := answer.?
		if !ok do return nil
		entries, valid := workspace_edit_from_lsp(q, edit)
		if !valid do return ec.Rename_Edits{reject_reason = MALFORMED_EDIT}
		return ec.Rename_Edits{edit = {entries}}
	})
	return refuse_errors(asked, proc(reason: string) -> Maybe(ec.Rename_Edits) {return ec.Rename_Edits{reject_reason = reason}})
}

@(private = "file")
resolve_rename_location :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Rename_Location)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	Asked :: struct {
		position: ec.Position,
		word:     Maybe(ec.Rename_Location), // where the server leaves it to the editor
	}
	state := new(Asked, q.allocator)
	state.position = position
	if word, ok := ec.text_model_get_word_at_position(model, position); ok {
		state.word = ec.Rename_Location {
			range = {position.line_number, word.start_column, position.line_number, word.end_column},
			text = base.text_clone(word.word, q.allocator),
		}
	}
	q.state = state
	document, at := lsp.document_translate(query_document(q), position_to_text(position))
	asked := query_send(q, lsp.TEXT_DOCUMENT_PREPARE_RENAME, lsp.Prepare_Rename_Params{text_document = document, position = at}, Maybe(ec.Rename_Location), proc(q: ^Query, answer: lsp.Prepare_Rename_Result) -> Maybe(ec.Rename_Location) {
		state := cast(^Asked)q.state
		refused := ec.Rename_Location{reject_reason = "The element can't be renamed."}
		out: ec.Rename_Location
		switch v in answer {
		case nil: return refused
		case lsp.Prepare_Rename_Default_Behavior: return state.word if state.word != nil else refused
		case lsp.Range:
			out.range = query_range(q, v)
			model := query_model(q)
			if model == nil do return nil
			out.text = ec.text_model_get_value_in_range(model, out.range, allocator = q.allocator)
		case lsp.Prepare_Rename_Placeholder:
			out.range = query_range(q, v.range)
			out.text = base.string_to_utf16(v.placeholder, q.allocator)
		}
		if out.text == "" || ec.range_is_empty(out.range) do return nil
		if state.position.line_number < out.range.start_line_number || state.position.line_number > out.range.end_line_number do return nil
		return out
	})
	return refuse_errors(asked, proc(reason: string) -> Maybe(ec.Rename_Location) {
		return ec.Rename_Location{reject_reason = strings.trim_space(reason)}
	})
}
