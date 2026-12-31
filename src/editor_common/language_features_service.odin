// Ported from vscode/src/vs/editor/common/services/languageFeaturesService.ts and languageFeatures.ts (MIT)
package editor_common

import "hc:base"

// The providers of every language feature. Must not move after its init.
Language_Features_Service :: struct {
	reference_provider:                      Language_Feature_Registry(Reference_Provider),
	rename_provider:                         Language_Feature_Registry(Rename_Provider),
	new_symbol_names_provider:               Language_Feature_Registry(New_Symbol_Names_Provider),
	code_action_provider:                    Language_Feature_Registry(Code_Action_Provider),
	definition_provider:                     Language_Feature_Registry(Definition_Provider),
	type_definition_provider:                Language_Feature_Registry(Type_Definition_Provider),
	declaration_provider:                    Language_Feature_Registry(Declaration_Provider),
	implementation_provider:                 Language_Feature_Registry(Implementation_Provider),
	document_symbol_provider:                Language_Feature_Registry(Document_Symbol_Provider),
	structural_diff_provider:                Language_Feature_Registry(Structural_Diff_Provider),
	inlay_hints_provider:                    Language_Feature_Registry(Inlay_Hints_Provider),
	color_provider:                          Language_Feature_Registry(Document_Color_Provider),
	code_lens_provider:                      Language_Feature_Registry(Code_Lens_Provider),
	document_formatting_edit_provider:       Language_Feature_Registry(Document_Formatting_Edit_Provider),
	document_range_formatting_edit_provider: Language_Feature_Registry(Document_Range_Formatting_Edit_Provider),
	on_type_formatting_edit_provider:        Language_Feature_Registry(On_Type_Formatting_Edit_Provider),
	signature_help_provider:                 Language_Feature_Registry(Signature_Help_Provider),
	hover_provider:                          Language_Feature_Registry(Hover_Provider),
	document_highlight_provider:             Language_Feature_Registry(Document_Highlight_Provider),
	multi_document_highlight_provider:       Language_Feature_Registry(Multi_Document_Highlight_Provider),
	selection_range_provider:                Language_Feature_Registry(Selection_Range_Provider),
	folding_range_provider:                  Language_Feature_Registry(Folding_Range_Provider),
	link_provider:                           Language_Feature_Registry(Link_Provider),
	completion_provider:                     Language_Feature_Registry(Completion_Item_Provider),
	linked_editing_range_provider:           Language_Feature_Registry(Linked_Editing_Range_Provider),
	document_range_semantic_tokens_provider: Language_Feature_Registry(Document_Range_Semantic_Tokens_Provider),
	document_semantic_tokens_provider:       Language_Feature_Registry(Document_Semantic_Tokens_Provider),
	document_drop_edit_provider:             Language_Feature_Registry(Document_Drop_Edit_Provider),
	document_paste_edit_provider:            Language_Feature_Registry(Document_Paste_Edit_Provider),
	notebook_type_resolver: Notebook_Info_Resolver,
}

language_features_service_init :: proc(s: ^Language_Features_Service, allocator := context.allocator) {
	resolver := Notebook_Info_Resolver{s, proc(data: rawptr, uri: base.Uri) -> Maybe(Notebook_Info) {
		s := cast(^Language_Features_Service)data
		return s.notebook_type_resolver.call(s.notebook_type_resolver.data, uri) if s.notebook_type_resolver.call != nil else nil
	}}
	language_feature_registry_init(&s.reference_provider, resolver, allocator)
	language_feature_registry_init(&s.rename_provider, resolver, allocator)
	language_feature_registry_init(&s.new_symbol_names_provider, resolver, allocator)
	language_feature_registry_init(&s.code_action_provider, resolver, allocator)
	language_feature_registry_init(&s.definition_provider, resolver, allocator)
	language_feature_registry_init(&s.type_definition_provider, resolver, allocator)
	language_feature_registry_init(&s.declaration_provider, resolver, allocator)
	language_feature_registry_init(&s.implementation_provider, resolver, allocator)
	language_feature_registry_init(&s.document_symbol_provider, resolver, allocator)
	language_feature_registry_init(&s.structural_diff_provider, resolver, allocator)
	language_feature_registry_init(&s.inlay_hints_provider, resolver, allocator)
	language_feature_registry_init(&s.color_provider, resolver, allocator)
	language_feature_registry_init(&s.code_lens_provider, resolver, allocator)
	language_feature_registry_init(&s.document_formatting_edit_provider, resolver, allocator)
	language_feature_registry_init(&s.document_range_formatting_edit_provider, resolver, allocator)
	language_feature_registry_init(&s.on_type_formatting_edit_provider, resolver, allocator)
	language_feature_registry_init(&s.signature_help_provider, resolver, allocator)
	language_feature_registry_init(&s.hover_provider, resolver, allocator)
	language_feature_registry_init(&s.document_highlight_provider, resolver, allocator)
	language_feature_registry_init(&s.multi_document_highlight_provider, resolver, allocator)
	language_feature_registry_init(&s.selection_range_provider, resolver, allocator)
	language_feature_registry_init(&s.folding_range_provider, resolver, allocator)
	language_feature_registry_init(&s.link_provider, resolver, allocator)
	language_feature_registry_init(&s.completion_provider, resolver, allocator)
	language_feature_registry_init(&s.linked_editing_range_provider, resolver, allocator)
	language_feature_registry_init(&s.document_range_semantic_tokens_provider, resolver, allocator)
	language_feature_registry_init(&s.document_semantic_tokens_provider, resolver, allocator)
	language_feature_registry_init(&s.document_drop_edit_provider, resolver, allocator)
	language_feature_registry_init(&s.document_paste_edit_provider, resolver, allocator)
}

// Every registration must have been disposed or be forgotten.
language_features_service_destroy :: proc(s: ^Language_Features_Service) {
	language_feature_registry_destroy(&s.reference_provider)
	language_feature_registry_destroy(&s.rename_provider)
	language_feature_registry_destroy(&s.new_symbol_names_provider)
	language_feature_registry_destroy(&s.code_action_provider)
	language_feature_registry_destroy(&s.definition_provider)
	language_feature_registry_destroy(&s.type_definition_provider)
	language_feature_registry_destroy(&s.declaration_provider)
	language_feature_registry_destroy(&s.implementation_provider)
	language_feature_registry_destroy(&s.document_symbol_provider)
	language_feature_registry_destroy(&s.structural_diff_provider)
	language_feature_registry_destroy(&s.inlay_hints_provider)
	language_feature_registry_destroy(&s.color_provider)
	language_feature_registry_destroy(&s.code_lens_provider)
	language_feature_registry_destroy(&s.document_formatting_edit_provider)
	language_feature_registry_destroy(&s.document_range_formatting_edit_provider)
	language_feature_registry_destroy(&s.on_type_formatting_edit_provider)
	language_feature_registry_destroy(&s.signature_help_provider)
	language_feature_registry_destroy(&s.hover_provider)
	language_feature_registry_destroy(&s.document_highlight_provider)
	language_feature_registry_destroy(&s.multi_document_highlight_provider)
	language_feature_registry_destroy(&s.selection_range_provider)
	language_feature_registry_destroy(&s.folding_range_provider)
	language_feature_registry_destroy(&s.link_provider)
	language_feature_registry_destroy(&s.completion_provider)
	language_feature_registry_destroy(&s.linked_editing_range_provider)
	language_feature_registry_destroy(&s.document_range_semantic_tokens_provider)
	language_feature_registry_destroy(&s.document_semantic_tokens_provider)
	language_feature_registry_destroy(&s.document_drop_edit_provider)
	language_feature_registry_destroy(&s.document_paste_edit_provider)
	s.notebook_type_resolver = {}
}

// The zero value removes the resolver.
language_features_service_set_notebook_type_resolver :: proc(s: ^Language_Features_Service, resolver: Notebook_Info_Resolver) {
	s.notebook_type_resolver = resolver
}
