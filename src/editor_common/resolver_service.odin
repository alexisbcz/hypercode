// Ported from vscode/src/vs/editor/common/services/resolverService.ts (MIT)
package editor_common

import "hc:base"

// A document that is kept open by references. `IResolvedTextEditorModel`.
Resolved_Text_Editor_Model :: struct {
	text_editor_model: ^Text_Model, // nil only after it was destroyed in spite of the references
	on_will_dispose:   base.Emitter(struct{}),
	readonly:          bool,
	readonly_message:  Maybe(base.Markdown_String), // why it cannot be edited
}

Text_Model_Content_Provider :: struct {
	data:                 rawptr,
	// The text model of a resource, which then belongs to the model service. A nil promise or model: not provided here.
	provide_text_content: proc(data: rawptr, resource: base.Uri) -> ^base.Promise(^Text_Model),
}

// Opens documents by uri: `ITextModelService`. A promise that it returns is the reference to the document: keep it as long as the
// document is needed, then give it up with promise_release. The value is borrowed from it.
Text_Model_Service :: struct {
	data:                                 rawptr,
	create_model_reference:               proc(data: rawptr, resource: base.Uri) -> ^base.Promise(^Resolved_Text_Editor_Model),
	// Creates a document in memory that lives as long as references to it exist, also those that are made through its uri.
	// nil selection: plain text.
	create_synthetic_document:            proc(data: rawptr, value: Text_Model_Source, language_selection: Language_Id_Or_Selection) -> ^base.Promise(^Resolved_Text_Editor_Model),
	register_text_model_content_provider: proc(data: rawptr, scheme: string, provider: Text_Model_Content_Provider) -> base.Disposable,
	can_handle_resource:                  proc(data: rawptr, resource: base.Uri) -> bool,
}
