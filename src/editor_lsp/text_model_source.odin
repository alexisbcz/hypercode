// Ported from monaco-editor/monaco-lsp-client/src/adapters/TextModelSynchronizer.ts (MIT)
// The documents of the editor as a language server client sees them. Main thread only.
package editor_lsp

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

// One per model, shared by all clients. Its address is the `data` of the Text_Source.
Model_Source :: struct {
	model:                  ^ec.Text_Model, // nil once the model is disposed of
	subscriptions:          base.Disposable_Store,
	on_did_change_content:  base.Emitter(lsp.Text_Change_Event),
	on_did_change_language: base.Emitter(struct{}),
	on_will_dispose:        base.Emitter(struct{}),
}

// Owned by the caller; remove the document from every client before model_source_destroy.
model_source_create :: proc(model: ^ec.Text_Model) -> ^Model_Source {
	s := new(Model_Source, heap())
	s.model = model
	base.store_add(&s.subscriptions, base.subscribe(&model.on_did_change_content, s, on_did_change_content))
	base.store_add(&s.subscriptions, base.subscribe(&model.on_did_change_language, s, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		base.fire(&(cast(^Model_Source)data).on_did_change_language, struct{}{})
	}))
	base.store_add(&s.subscriptions, base.subscribe(&model.on_will_dispose, s, proc(data: rawptr, _: struct{}) {
		self := cast(^Model_Source)data
		base.fire(&self.on_will_dispose, struct{}{})
		self.model = nil
	}))
	return s
}

model_source_destroy :: proc(s: ^Model_Source) {
	if s == nil do return
	base.store_destroy(&s.subscriptions)
	base.emitter_destroy(&s.on_did_change_content)
	base.emitter_destroy(&s.on_did_change_language)
	base.emitter_destroy(&s.on_will_dispose)
	free(s, heap())
}

// For lsp.client_add_document. Valid until model_source_destroy.
model_source_text_source :: proc(s: ^Model_Source) -> lsp.Text_Source {
	return {
		data                   = s,
		uri                    = s.model.uri,
		get_language_id        = source_get_language_id,
		get_version_id         = source_get_version_id,
		get_line_count         = source_get_line_count,
		get_line_content       = source_get_line_content,
		get_value              = source_get_value,
		on_did_change_content  = base.emitter_event(&s.on_did_change_content),
		on_did_change_language = base.emitter_event(&s.on_did_change_language),
		on_will_dispose        = base.emitter_event(&s.on_will_dispose),
	}
}

// A borrowed view for converting positions only: it has no events.
text_source_of_model :: proc(model: ^ec.Text_Model) -> lsp.Text_Source {
	return {
		data = model,
		uri = model.uri,
		get_line_count = proc(data: rawptr) -> int {return ec.text_model_get_line_count(cast(^ec.Text_Model)data)},
		get_line_content = proc(data: rawptr, line_number: int, _: runtime.Allocator) -> string16 {
			return ec.text_model_get_line_content(cast(^ec.Text_Model)data, line_number)
		},
	}
}

// The document of a model, if this client has opened it on its server.
find_document :: proc(client: ^lsp.Client, model: ^ec.Text_Model) -> ^lsp.Document {
	if client == nil || client.state != .Running do return nil
	for document in client.synchronizer.documents {
		if document_model(document) == model do return document if document.is_open else nil
	}
	return nil
}

// nil for a document that did not come from a Model_Source.
document_model :: proc(document: ^lsp.Document) -> ^ec.Text_Model {
	if document == nil || document.source.get_value != source_get_value do return nil
	return (cast(^Model_Source)document.source.data).model
}

@(private = "file")
source_get_language_id :: proc(data: rawptr) -> string {
	model := (cast(^Model_Source)data).model
	return ec.text_model_get_language_id(model) if model != nil else ""
}

@(private = "file")
source_get_version_id :: proc(data: rawptr) -> int {
	model := (cast(^Model_Source)data).model
	return ec.text_model_get_version_id(model) if model != nil else 0
}

@(private = "file")
source_get_line_count :: proc(data: rawptr) -> int {
	model := (cast(^Model_Source)data).model
	return ec.text_model_get_line_count(model) if model != nil else 0
}

@(private = "file")
source_get_line_content :: proc(data: rawptr, line_number: int, allocator: runtime.Allocator) -> string16 {
	return ec.text_model_get_line_content((cast(^Model_Source)data).model, line_number)
}

@(private = "file")
source_get_value :: proc(data: rawptr, allocator: runtime.Allocator) -> string16 {
	model := (cast(^Model_Source)data).model
	return ec.text_model_get_value(model, allocator = allocator) if model != nil else ""
}

// A new text (is_flush) and new line endings (is_eol_change) come as one change of the whole document, whose text the model
// leaves out of the event. It is read here, and may already be newer than the event: the later events are then not needed.
@(private = "file")
on_did_change_content :: proc(data: rawptr, event: ec.Model_Content_Changed_Event) {
	s := cast(^Model_Source)data
	if s.model == nil do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	changes := make([]lsp.Text_Change, len(event.changes), context.temp_allocator)
	for change, i in event.changes do changes[i] = {range_to_text(change.range), change.range_length, change.text}
	version := event.version_id
	if (event.is_flush || event.is_eol_change) && len(changes) == 1 {
		changes[0].text = ec.text_model_get_value(s.model, allocator = context.temp_allocator)
		version = ec.text_model_get_version_id(s.model)
	}
	base.fire(&s.on_did_change_content, lsp.Text_Change_Event{changes, version})
}
