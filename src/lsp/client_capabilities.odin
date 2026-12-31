// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures (MIT)
// What the features of upstream announce to the server, in one place, plus what the native editor can do in addition.
package lsp

import "hc:base"

@(private = "file", rodata)
COMPLETION_ITEM_KINDS := [?]Completion_Item_Kind {
	.Text, .Method, .Function, .Constructor, .Field, .Variable, .Class, .Interface, .Module, .Property, .Unit, .Value, .Enum, .Keyword,
	.Snippet, .Color, .File, .Reference, .Folder, .Enum_Member, .Constant, .Struct, .Event, .Operator, .Type_Parameter,
}

@(private = "file", rodata)
SYMBOL_KINDS := [?]Symbol_Kind {
	.File, .Module, .Namespace, .Package, .Class, .Method, .Property, .Field, .Constructor, .Enum, .Interface, .Function, .Variable,
	.Constant, .String, .Number, .Boolean, .Array, .Object, .Key, .Null, .Enum_Member, .Struct, .Event, .Operator, .Type_Parameter,
}

@(private = "file", rodata)
CODE_ACTION_KINDS := [?]Code_Action_Kind {
	CODE_ACTION_KIND_EMPTY, CODE_ACTION_KIND_QUICK_FIX, CODE_ACTION_KIND_REFACTOR, CODE_ACTION_KIND_REFACTOR_EXTRACT,
	CODE_ACTION_KIND_REFACTOR_INLINE, CODE_ACTION_KIND_REFACTOR_REWRITE, CODE_ACTION_KIND_SOURCE,
	CODE_ACTION_KIND_SOURCE_ORGANIZE_IMPORTS, CODE_ACTION_KIND_SOURCE_FIX_ALL,
}

@(private = "file", rodata)
SEMANTIC_TOKEN_TYPES := [?]string {
	"namespace", "type", "class", "enum", "interface", "struct", "typeParameter", "parameter", "variable", "property", "enumMember",
	"event", "function", "method", "macro", "keyword", "modifier", "comment", "string", "number", "regexp", "operator", "decorator",
}

@(private = "file", rodata)
SEMANTIC_TOKEN_MODIFIERS := [?]string {
	"declaration", "definition", "readonly", "static", "deprecated", "abstract", "async", "modification", "documentation",
	"defaultLibrary",
}

@(private)
add_client_capabilities :: proc(r: ^Capabilities_Registry, encodings: []Position_Encoding) -> base.Disposable {
	markup := []Markup_Kind{.Markdown, .Plain_Text}
	encoding_kinds: [len(Position_Encoding)]Position_Encoding_Kind
	count := min(len(encodings), len(encoding_kinds))
	for encoding, i in encodings[:count] do encoding_kinds[i] = position_encoding_kind(encoding)

	return capabilities_registry_add_static_client_capabilities(r, Client_Capabilities {
		general = General_Client_Capabilities {
			position_encodings = encoding_kinds[:count] if count > 0 else []Position_Encoding_Kind{POSITION_ENCODING_KIND_UTF16},
			stale_request_support = General_Client_Capabilities_Stale_Request_Support{
				cancel = true,
				retry_on_content_modified = {TEXT_DOCUMENT_INLAY_HINT.method},
			},
			regular_expressions = Regular_Expressions_Client_Capabilities{engine = "ECMAScript", version = "ES2020"},
			markdown = Markdown_Client_Capabilities{parser = "words"},
		},
		window = Window_Client_Capabilities {
			work_done_progress = true,
			show_message = Show_Message_Request_Client_Capabilities{
				message_action_item = Show_Message_Request_Client_Capabilities_Message_Action_Item{additional_properties_support = false},
			},
			show_document = Show_Document_Client_Capabilities{support = true},
		},
		workspace = Workspace_Client_Capabilities {
			apply_edit = true,
			workspace_edit = Workspace_Edit_Client_Capabilities {
				document_changes = true,
				resource_operations = []Resource_Operation_Kind{.Create, .Rename, .Delete},
				failure_handling = .Text_Only_Transactional,
				normalizes_line_endings = true,
				change_annotation_support = Workspace_Edit_Client_Capabilities_Change_Annotation_Support{groups_on_label = true},
			},
			did_change_configuration = Did_Change_Configuration_Client_Capabilities{dynamic_registration = true},
			did_change_watched_files = Did_Change_Watched_Files_Client_Capabilities{dynamic_registration = true, relative_pattern_support = true},
			symbol = Workspace_Symbol_Client_Capabilities {
				dynamic_registration = true,
				symbol_kind = Workspace_Symbol_Client_Capabilities_Symbol_Kind{value_set = SYMBOL_KINDS[:]},
				tag_support = Workspace_Symbol_Client_Capabilities_Tag_Support{value_set = {.Deprecated}},
				resolve_support = Workspace_Symbol_Client_Capabilities_Resolve_Support{properties = {"location.range"}},
			},
			execute_command = Execute_Command_Client_Capabilities{dynamic_registration = true},
			workspace_folders = true,
			configuration = true,
			semantic_tokens = Semantic_Tokens_Workspace_Client_Capabilities{refresh_support = true},
			code_lens = Code_Lens_Workspace_Client_Capabilities{refresh_support = true},
			file_operations = File_Operation_Client_Capabilities {
				dynamic_registration = true,
				did_create = true,
				will_create = true,
				did_rename = true,
				will_rename = true,
				did_delete = true,
				will_delete = true,
			},
			inlay_hint = Inlay_Hint_Workspace_Client_Capabilities{refresh_support = true},
			diagnostics = Diagnostic_Workspace_Client_Capabilities{refresh_support = true},
			folding_range = Folding_Range_Workspace_Client_Capabilities{refresh_support = true},
		},
		text_document = Text_Document_Client_Capabilities {
			synchronization = Text_Document_Sync_Client_Capabilities{dynamic_registration = true, will_save = true, will_save_wait_until = true, did_save = true},
			completion = Completion_Client_Capabilities {
				dynamic_registration = true,
				context_support = true,
				insert_text_mode = .Adjust_Indentation,
				completion_item_kind = Completion_Client_Capabilities_Completion_Item_Kind{value_set = COMPLETION_ITEM_KINDS[:]},
				completion_item = Completion_Client_Capabilities_Completion_Item {
					snippet_support = true,
					commit_characters_support = true,
					documentation_format = markup,
					deprecated_support = true,
					preselect_support = true,
					tag_support = Completion_Client_Capabilities_Completion_Item_Tag_Support{value_set = {.Deprecated}},
					insert_replace_support = true,
					resolve_support = Completion_Client_Capabilities_Completion_Item_Resolve_Support{
						properties = {"documentation", "detail", "additionalTextEdits", "command"},
					},
					insert_text_mode_support = Completion_Client_Capabilities_Completion_Item_Insert_Text_Mode_Support{value_set = {.As_Is, .Adjust_Indentation}},
					label_details_support = true,
				},
				completion_list = Completion_Client_Capabilities_Completion_List{
					item_defaults = []string{"commitCharacters", "editRange", "insertTextFormat", "insertTextMode", "data"},
				},
			},
			hover = Hover_Client_Capabilities{dynamic_registration = true, content_format = markup},
			signature_help = Signature_Help_Client_Capabilities {
				dynamic_registration = true,
				context_support = true,
				signature_information = Signature_Help_Client_Capabilities_Signature_Information {
					documentation_format = markup,
					parameter_information = Signature_Help_Client_Capabilities_Signature_Information_Parameter_Information{label_offset_support = true},
					active_parameter_support = true,
				},
			},
			declaration = Declaration_Client_Capabilities{dynamic_registration = true, link_support = true},
			definition = Definition_Client_Capabilities{dynamic_registration = true, link_support = true},
			type_definition = Type_Definition_Client_Capabilities{dynamic_registration = true, link_support = true},
			implementation = Implementation_Client_Capabilities{dynamic_registration = true, link_support = true},
			references = Reference_Client_Capabilities{dynamic_registration = true},
			document_highlight = Document_Highlight_Client_Capabilities{dynamic_registration = true},
			document_symbol = Document_Symbol_Client_Capabilities {
				dynamic_registration = true,
				hierarchical_document_symbol_support = true,
				symbol_kind = Document_Symbol_Client_Capabilities_Symbol_Kind{value_set = SYMBOL_KINDS[:]},
				tag_support = Document_Symbol_Client_Capabilities_Tag_Support{value_set = {.Deprecated}},
				label_support = true,
			},
			code_action = Code_Action_Client_Capabilities {
				dynamic_registration = true,
				code_action_literal_support = Code_Action_Client_Capabilities_Code_Action_Literal_Support{code_action_kind = {value_set = CODE_ACTION_KINDS[:]}},
				is_preferred_support = true,
				disabled_support = true,
				data_support = true,
				resolve_support = Code_Action_Client_Capabilities_Resolve_Support{properties = {"edit"}},
				honors_change_annotations = true,
			},
			code_lens = Code_Lens_Client_Capabilities{dynamic_registration = true},
			document_link = Document_Link_Client_Capabilities{dynamic_registration = true, tooltip_support = true},
			color_provider = Document_Color_Client_Capabilities{dynamic_registration = true},
			formatting = Document_Formatting_Client_Capabilities{dynamic_registration = true},
			range_formatting = Document_Range_Formatting_Client_Capabilities{dynamic_registration = true, ranges_support = true},
			on_type_formatting = Document_On_Type_Formatting_Client_Capabilities{dynamic_registration = true},
			rename = Rename_Client_Capabilities {
				dynamic_registration = true,
				prepare_support = true,
				prepare_support_default_behavior = .Identifier,
				honors_change_annotations = true,
			},
			folding_range = Folding_Range_Client_Capabilities {
				dynamic_registration = true,
				range_limit = 5000,
				line_folding_only = false,
				folding_range_kind = Folding_Range_Client_Capabilities_Folding_Range_Kind{
					value_set = []Folding_Range_Kind{FOLDING_RANGE_KIND_COMMENT, FOLDING_RANGE_KIND_IMPORTS, FOLDING_RANGE_KIND_REGION},
				},
			},
			selection_range = Selection_Range_Client_Capabilities{dynamic_registration = true},
			publish_diagnostics = Publish_Diagnostics_Client_Capabilities {
				related_information = true,
				tag_support = Publish_Diagnostics_Client_Capabilities_Tag_Support{value_set = {.Unnecessary, .Deprecated}},
				version_support = true,
				code_description_support = true,
				data_support = true,
			},
			semantic_tokens = Semantic_Tokens_Client_Capabilities {
				dynamic_registration = true,
				requests = {range = true, full = Semantic_Tokens_Client_Capabilities_Requests_Full_Options{delta = true}},
				token_types = SEMANTIC_TOKEN_TYPES[:],
				token_modifiers = SEMANTIC_TOKEN_MODIFIERS[:],
				formats = {.Relative},
				overlapping_token_support = false,
				multiline_token_support = true,
				augments_syntax_tokens = true,
			},
			linked_editing_range = Linked_Editing_Range_Client_Capabilities{dynamic_registration = true},
			inlay_hint = Inlay_Hint_Client_Capabilities {
				dynamic_registration = true,
				resolve_support = Inlay_Hint_Client_Capabilities_Resolve_Support{
					properties = {"tooltip", "textEdits", "label.tooltip", "label.location", "label.command"},
				},
			},
			diagnostic = Diagnostic_Client_Capabilities{dynamic_registration = true, related_document_support = true},
		},
	})
}
