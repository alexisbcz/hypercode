// Ported from vscode/src/vs/editor/common/languages.ts (MIT)
//
// The types that language features exchange with their providers.
//
// Providers: a provider is a struct of procedures and `data`, registered by pointer (see language_features.odin). Procedures
// marked "optional" may be nil. A provider returns a promise (one reference for the caller), or nil for "nothing". A
// Maybe(T) or slice inside is nil for the same reason. Results are borrowed from their promise: the provider sets
// destroy_value on the promise if it allocates them. Where upstream results have dispose(), the struct has `dispose` data; the
// receiver calls it once, before it releases the promise. Arguments are borrowed until the promise has settled.
// Optional strings are "" when not given.
package editor_common

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:regex"

// A result with nothing to dispose of leaves this zero.
Result_Disposer :: struct {
	data: rawptr,
	call: proc(data: rawptr),
}

result_dispose :: proc(d: Result_Disposer) {
	if d.call != nil do d.call(d.data)
}

// `string | IMarkdownString`
Documentation :: union {
	string,
	base.Markdown_String,
}

// `string | { snippet: string }`
Insert_Text :: struct {
	text:       string16,
	is_snippet: bool,
}

// ---------------------------------------------------------------------------------------------------------------------
// Hover

Hover :: struct {
	contents:               []base.Markdown_String,
	range:                  Maybe(Range), // nil: the word at the position
	can_increase_verbosity: bool,
	can_decrease_verbosity: bool,
}

Hover_Provider :: struct {
	data:          rawptr,
	provide_hover: proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token, hover_context: Hover_Context) -> ^base.Promise(Maybe(Hover)),
}

Hover_Context :: struct {
	verbosity_request: Maybe(Hover_Verbosity_Request),
}

Hover_Verbosity_Request :: struct {
	verbosity_delta: int, // how much to increase or decrease the verbosity
	previous_hover:  ^Hover,
}

Hover_Verbosity_Action :: enum u8 {
	Increase,
	Decrease,
}

// ---------------------------------------------------------------------------------------------------------------------
// Completion

Completion_Item_Kind :: enum u8 {
	Method,
	Function,
	Constructor,
	Field,
	Variable,
	Class,
	Struct,
	Interface,
	Module,
	Property,
	Event,
	Operator,
	Unit,
	Value,
	Constant,
	Enum,
	Enum_Member,
	Keyword,
	Text,
	Color,
	File,
	Reference,
	Customcolor,
	Folder,
	Type_Parameter,
	User,
	Issue,
	Tool,
	Snippet, // the highest value; used for comparing
}

completion_item_kind_to_icon :: proc(kind: Completion_Item_Kind) -> base.Theme_Icon {
	switch kind {
	case .Method: return base.CODICON_SYMBOL_METHOD
	case .Function: return base.CODICON_SYMBOL_FUNCTION
	case .Constructor: return base.CODICON_SYMBOL_CONSTRUCTOR
	case .Field: return base.CODICON_SYMBOL_FIELD
	case .Variable: return base.CODICON_SYMBOL_VARIABLE
	case .Class: return base.CODICON_SYMBOL_CLASS
	case .Struct: return base.CODICON_SYMBOL_STRUCT
	case .Interface: return base.CODICON_SYMBOL_INTERFACE
	case .Module: return base.CODICON_SYMBOL_MODULE
	case .Property: return base.CODICON_SYMBOL_PROPERTY
	case .Event: return base.CODICON_SYMBOL_EVENT
	case .Operator: return base.CODICON_SYMBOL_OPERATOR
	case .Unit: return base.CODICON_SYMBOL_UNIT
	case .Value: return base.CODICON_SYMBOL_VALUE
	case .Enum: return base.CODICON_SYMBOL_ENUM
	case .Constant: return base.CODICON_SYMBOL_CONSTANT
	case .Enum_Member: return base.CODICON_SYMBOL_ENUM_MEMBER
	case .Keyword: return base.CODICON_SYMBOL_KEYWORD
	case .Snippet: return base.CODICON_SYMBOL_SNIPPET
	case .Text: return base.CODICON_SYMBOL_TEXT
	case .Color: return base.CODICON_SYMBOL_COLOR
	case .File: return base.CODICON_SYMBOL_FILE
	case .Reference: return base.CODICON_SYMBOL_REFERENCE
	case .Customcolor: return base.CODICON_SYMBOL_CUSTOM_COLOR
	case .Folder: return base.CODICON_SYMBOL_FOLDER
	case .Type_Parameter: return base.CODICON_SYMBOL_TYPE_PARAMETER
	case .User: return base.CODICON_ACCOUNT
	case .Issue: return base.CODICON_ISSUES
	case .Tool: return base.CODICON_TOOLS
	}
	return base.CODICON_SYMBOL_PROPERTY
}

completion_item_kind_to_label :: proc(kind: Completion_Item_Kind) -> string {
	switch kind {
	case .Method: return "Method"
	case .Function: return "Function"
	case .Constructor: return "Constructor"
	case .Field: return "Field"
	case .Variable: return "Variable"
	case .Class: return "Class"
	case .Struct: return "Struct"
	case .Interface: return "Interface"
	case .Module: return "Module"
	case .Property: return "Property"
	case .Event: return "Event"
	case .Operator: return "Operator"
	case .Unit: return "Unit"
	case .Value: return "Value"
	case .Constant: return "Constant"
	case .Enum: return "Enum"
	case .Enum_Member: return "Enum Member"
	case .Keyword: return "Keyword"
	case .Text: return "Text"
	case .Color: return "Color"
	case .File: return "File"
	case .Reference: return "Reference"
	case .Customcolor: return "Custom Color"
	case .Folder: return "Folder"
	case .Type_Parameter: return "Type Parameter"
	case .User: return "User"
	case .Issue: return "Issue"
	case .Tool: return "Tool"
	case .Snippet: return "Snippet"
	}
	return ""
}

// Unknown names give .Property and ok = false (upstream's `strict`).
completion_item_kind_from_string :: proc(value: string) -> (kind: Completion_Item_Kind, ok: bool) #optional_ok {
	switch value {
	case "method": return .Method, true
	case "function": return .Function, true
	case "constructor": return .Constructor, true
	case "field": return .Field, true
	case "variable": return .Variable, true
	case "class": return .Class, true
	case "struct": return .Struct, true
	case "interface": return .Interface, true
	case "module": return .Module, true
	case "property": return .Property, true
	case "event": return .Event, true
	case "operator": return .Operator, true
	case "unit": return .Unit, true
	case "value": return .Value, true
	case "constant": return .Constant, true
	case "enum": return .Enum, true
	case "enum-member", "enumMember": return .Enum_Member, true
	case "keyword": return .Keyword, true
	case "snippet": return .Snippet, true
	case "text": return .Text, true
	case "color": return .Color, true
	case "file": return .File, true
	case "reference": return .Reference, true
	case "customcolor": return .Customcolor, true
	case "folder": return .Folder, true
	case "type-parameter", "typeParameter": return .Type_Parameter, true
	case "account": return .User, true
	case "issue": return .Issue, true
	case "tool": return .Tool, true
	}
	return .Property, false
}

// Both `string` and `CompletionItemLabel`.
Completion_Item_Label :: struct {
	label:       string16,
	detail:      string16,
	description: string16,
}

Completion_Item_Tag :: enum u8 {
	Deprecated = 1,
}
Completion_Item_Tags :: bit_set[Completion_Item_Tag; u8]

Completion_Item_Insert_Text_Rule :: enum u8 {
	Keep_Whitespace   = 0, // do not adjust the whitespace of multiline text to the cursor's line
	Insert_As_Snippet = 2,
}
Completion_Item_Insert_Text_Rules :: bit_set[Completion_Item_Insert_Text_Rule; u8]

// A single range upstream is the same range twice.
Completion_Item_Ranges :: struct {
	insert:  Range,
	replace: Range,
}

Completion_Item :: struct {
	label:                 Completion_Item_Label,
	kind:                  Completion_Item_Kind,
	tags:                  Completion_Item_Tags,
	detail:                string,
	documentation:         Documentation,
	sort_text:             string16, // "" = the label
	filter_text:           string16, // "" = the label
	preselect:             bool,
	insert_text:           string16,
	insert_text_rules:     Completion_Item_Insert_Text_Rules,
	range:                 Completion_Item_Ranges, // on one line, containing the requested position
	commit_characters:     []string16, // of length 1; others are ignored
	additional_text_edits: []Single_Edit_Operation, // must not overlap the main edit or each other
	command:               Maybe(Command),
	action:                Maybe(Command),
	extension_id:          string,
	item_id:               Maybe([2]int), // `_id`
	data:                  rawptr, // for the provider, which may have added fields of its own upstream
}

Completion_List :: struct {
	suggestions: []Completion_Item,
	incomplete:  bool,
	disposer:    Result_Disposer,
	duration:    f64, // ms; 0 = not measured
}

Completion_Trigger_Kind :: enum u8 {
	Invoke                             = 0,
	Trigger_Character                  = 1,
	Trigger_For_Incomplete_Completions = 2,
}

Completion_Context :: struct {
	trigger_kind:      Completion_Trigger_Kind,
	trigger_character: string16, // "" = not triggered by one
}

Completion_Item_Provider :: struct {
	data:                     rawptr,
	debug_display_name:       string,
	trigger_characters:       []string16,
	provide_completion_items: proc(data: rawptr, model: ^Text_Model, position: Position, completion_context: Completion_Context, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Completion_List)),
	// Optional. Fills in more details; insert text, sort text, filter text and range should not change.
	resolve_completion_item:  proc(data: rawptr, item: ^Completion_Item, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Completion_Item)),
}

// Where text came from, for the edit source and "yields to" rules.
Provider_Id :: struct {
	extension_id:      string,
	extension_version: string,
	provider_id:       string,
}

provider_id_from_extension_id :: proc(extension_id: string) -> Provider_Id {
	return {extension_id = extension_id}
}

provider_id_to_string :: proc(p: Provider_Id, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	if p.extension_id != "" do strings.write_string(&b, p.extension_id)
	if p.extension_version != "" do fmt.sbprintf(&b, "@%s", p.extension_version)
	if p.provider_id != "" do fmt.sbprintf(&b, ":%s", p.provider_id)
	if len(b.buf) == 0 do strings.write_string(&b, "unknown")
	return strings.to_string(b)
}

provider_id_to_string_without_version :: proc(p: Provider_Id, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	if p.extension_id != "" do strings.write_string(&b, p.extension_id)
	if p.provider_id != "" do fmt.sbprintf(&b, ":%s", p.provider_id)
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------------------------------------------
// Code actions

Code_Action :: struct {
	title:        string,
	command:      Maybe(Command),
	edit:         ^Workspace_Edit, // nil = none
	diagnostics:  []platform.Marker_Data,
	kind:         string,
	is_preferred: bool,
	is_ai:        bool,
	disabled:     string, // why it cannot run; "" = enabled
	ranges:       []Range,
	data:         rawptr, // for the provider
}

Code_Action_Trigger_Type :: enum u8 {
	Invoke = 1,
	Auto   = 2,
}

Code_Action_Context :: struct {
	only:    string, // a kind; "" = all
	trigger: Code_Action_Trigger_Type,
}

Code_Action_List :: struct {
	actions:  []Code_Action,
	disposer: Result_Disposer,
}

Code_Action_Documentation :: struct {
	kind:    string,
	command: Command,
}

Code_Action_Provider :: struct {
	data:                       rawptr,
	display_name:               string,
	extension_id:               string,
	// `selection` keeps its direction if the request was for the user's selection.
	provide_code_actions:       proc(data: rawptr, model: ^Text_Model, selection: Selection, action_context: Code_Action_Context, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Code_Action_List)),
	resolve_code_action:        proc(data: rawptr, action: ^Code_Action, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Code_Action)), // optional
	provided_code_action_kinds: []string,
	documentation:              []Code_Action_Documentation,
	// Optional. Extra commands for the menu; the result is owned by the caller, its contents by the provider.
	get_additional_menu_items:  proc(data: rawptr, action_context: Code_Action_Context, actions: []Code_Action, allocator := context.allocator) -> []Command,
}

// ---------------------------------------------------------------------------------------------------------------------
// Paste and drop

// `{ kind } | { mimeType }`
Drop_Yield_To :: union {
	base.Hierarchical_Kind,
	string, // a mime type
}

Document_Paste_Edit :: struct {
	title:             string,
	kind:              base.Hierarchical_Kind,
	handled_mime_type: string,
	yield_to:          []Drop_Yield_To,
	insert_text:       Insert_Text,
	additional_edit:   ^Workspace_Edit,
	data:              rawptr, // for the provider
}

Document_Paste_Trigger_Kind :: enum u8 {
	Automatic = 0,
	Paste_As  = 1,
}

Document_Paste_Context :: struct {
	only:         Maybe(base.Hierarchical_Kind),
	trigger_kind: Document_Paste_Trigger_Kind,
}

Document_Paste_Edits_Session :: struct {
	edits:    []Document_Paste_Edit,
	disposer: Result_Disposer,
}

Document_Paste_Edit_Provider :: struct {
	data:                         rawptr,
	id:                           string,
	copy_mime_types:              []string,
	paste_mime_types:             []string,
	provided_paste_edit_kinds:    []base.Hierarchical_Kind,
	// Optional. The promise owns the data transfer.
	prepare_document_paste:       proc(data: rawptr, model: ^Text_Model, ranges: []Range, data_transfer: ^base.VS_Data_Transfer, token: base.Cancellation_Token) -> ^base.Promise(^base.VS_Data_Transfer),
	provide_document_paste_edits: proc(data: rawptr, model: ^Text_Model, ranges: []Range, data_transfer: ^base.VS_Data_Transfer, paste_context: Document_Paste_Context, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Document_Paste_Edits_Session)), // optional
	resolve_document_paste_edit:  proc(data: rawptr, edit: ^Document_Paste_Edit, token: base.Cancellation_Token) -> ^base.Promise(Document_Paste_Edit), // optional
}

Document_Drop_Edit :: struct {
	title:             string,
	kind:              Maybe(base.Hierarchical_Kind),
	handled_mime_type: string,
	yield_to:          []Drop_Yield_To,
	insert_text:       Insert_Text,
	additional_edit:   ^Workspace_Edit,
	data:              rawptr, // for the provider
}

Document_Drop_Edits_Session :: struct {
	edits:    []Document_Drop_Edit,
	disposer: Result_Disposer,
}

Document_Drop_Edit_Provider :: struct {
	data:                        rawptr,
	id:                          string,
	drop_mime_types:             []string, // nil = any
	provided_drop_edit_kinds:    []base.Hierarchical_Kind,
	provide_document_drop_edits: proc(data: rawptr, model: ^Text_Model, position: Position, data_transfer: ^base.VS_Data_Transfer, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Document_Drop_Edits_Session)),
	resolve_document_drop_edit:  proc(data: rawptr, edit: ^Document_Drop_Edit, token: base.Cancellation_Token) -> ^base.Promise(Document_Drop_Edit), // optional
}

// ---------------------------------------------------------------------------------------------------------------------
// Parameter hints

// Text, or UTF-16 offsets into the label of the signature.
Parameter_Label :: union {
	string16,
	[2]int,
}

Parameter_Information :: struct {
	label:         Parameter_Label,
	documentation: Documentation,
}

Signature_Information :: struct {
	label:            string16,
	documentation:    Documentation,
	parameters:       []Parameter_Information,
	active_parameter: Maybe(int), // overrides the one of Signature_Help
}

Signature_Help :: struct {
	signatures:       []Signature_Information,
	active_signature: int,
	active_parameter: int,
}

Signature_Help_Result :: struct {
	value:    Signature_Help,
	disposer: Result_Disposer,
}

Signature_Help_Trigger_Kind :: enum u8 {
	Invoke            = 1,
	Trigger_Character = 2,
	Content_Change    = 3,
}

Signature_Help_Context :: struct {
	trigger_kind:          Signature_Help_Trigger_Kind,
	trigger_character:     string16,
	is_retrigger:          bool,
	active_signature_help: ^Signature_Help, // nil = none is shown
}

Signature_Help_Provider :: struct {
	data:                              rawptr,
	signature_help_trigger_characters: []string16,
	signature_help_retrigger_characters: []string16,
	provide_signature_help:            proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token, help_context: Signature_Help_Context) -> ^base.Promise(Maybe(Signature_Help_Result)),
}

// ---------------------------------------------------------------------------------------------------------------------
// Highlights, linked editing

Document_Highlight_Kind :: enum u8 {
	Text,
	Read,
	Write,
}

Document_Highlight :: struct {
	range: Range,
	kind:  Document_Highlight_Kind,
}

Multi_Document_Highlight :: struct {
	uri:        base.Uri,
	highlights: []Document_Highlight,
}

Document_Highlight_Provider :: struct {
	data:                        rawptr,
	provide_document_highlights: proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token) -> ^base.Promise([]Document_Highlight),
}

Multi_Document_Highlight_Provider :: struct {
	data:                              rawptr,
	selector:                          Language_Selector,
	// One entry per document.
	provide_multi_document_highlights: proc(data: rawptr, primary_model: ^Text_Model, position: Position, other_models: []^Text_Model, token: base.Cancellation_Token) -> ^base.Promise([]Multi_Document_Highlight),
}

Linked_Editing_Range_Provider :: struct {
	data:                          rawptr,
	provide_linked_editing_ranges: proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Linked_Editing_Ranges)),
}

Linked_Editing_Ranges :: struct {
	ranges:       []Range, // same length and text, no overlaps
	word_pattern: ^regex.Regex, // nil = the word definition of the language
}

// ---------------------------------------------------------------------------------------------------------------------
// References and definitions

Reference_Context :: struct {
	include_declaration: bool,
}

Reference_Provider :: struct {
	data:               rawptr,
	provide_references: proc(data: rawptr, model: ^Text_Model, position: Position, reference_context: Reference_Context, token: base.Cancellation_Token) -> ^base.Promise([]Location),
}

Location :: struct {
	uri:   base.Uri,
	range: Range,
}

Location_Link :: struct {
	origin_selection_range: Maybe(Range), // what to underline; nil = the word at the position
	uri:                    base.Uri,
	range:                  Range,
	target_selection_range: Maybe(Range), // what to select; must be inside `range`
}

location_link_from_location :: proc(l: Location) -> Location_Link {
	return {uri = l.uri, range = l.range}
}

// `isLocationLink`: a link without its own ranges is a plain location.
location_link_has_ranges :: proc(l: Location_Link) -> bool {
	return l.origin_selection_range != nil || l.target_selection_range != nil
}

// `Definition | LocationLink[]`: a single location is a slice of one.
Definition :: []Location_Link

Definition_Provider :: struct {
	data:               rawptr,
	provide_definition: proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token) -> ^base.Promise(Definition),
}

Declaration_Provider :: struct {
	data:                rawptr,
	provide_declaration: proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token) -> ^base.Promise(Definition),
}

Implementation_Provider :: struct {
	data:                   rawptr,
	provide_implementation: proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token) -> ^base.Promise(Definition),
}

Type_Definition_Provider :: struct {
	data:                    rawptr,
	provide_type_definition: proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token) -> ^base.Promise(Definition),
}

// ---------------------------------------------------------------------------------------------------------------------
// Symbols

Symbol_Kind :: enum u8 {
	File           = 0,
	Module         = 1,
	Namespace      = 2,
	Package        = 3,
	Class          = 4,
	Method         = 5,
	Property       = 6,
	Field          = 7,
	Constructor    = 8,
	Enum           = 9,
	Interface      = 10,
	Function       = 11,
	Variable       = 12,
	Constant       = 13,
	String         = 14,
	Number         = 15,
	Boolean        = 16,
	Array          = 17,
	Object         = 18,
	Key            = 19,
	Null           = 20,
	Enum_Member    = 21,
	Struct         = 22,
	Event          = 23,
	Operator       = 24,
	Type_Parameter = 25,
}

// Lowercase, for labels.
symbol_kind_name :: proc(kind: Symbol_Kind) -> string {
	switch kind {
	case .Array: return "array"
	case .Boolean: return "boolean"
	case .Class: return "class"
	case .Constant: return "constant"
	case .Constructor: return "constructor"
	case .Enum: return "enumeration"
	case .Enum_Member: return "enumeration member"
	case .Event: return "event"
	case .Field: return "field"
	case .File: return "file"
	case .Function: return "function"
	case .Interface: return "interface"
	case .Key: return "key"
	case .Method: return "method"
	case .Module: return "module"
	case .Namespace: return "namespace"
	case .Null: return "null"
	case .Number: return "number"
	case .Object: return "object"
	case .Operator: return "operator"
	case .Package: return "package"
	case .Property: return "property"
	case .String: return "string"
	case .Struct: return "struct"
	case .Type_Parameter: return "type parameter"
	case .Variable: return "variable"
	}
	return ""
}

get_aria_label_for_symbol :: proc(symbol_name: string, kind: Symbol_Kind, allocator := context.allocator) -> string {
	return fmt.aprintf("%s (%s)", symbol_name, symbol_kind_name(kind), allocator = allocator)
}

Symbol_Tag :: enum u8 {
	Deprecated = 1,
}
Symbol_Tags :: bit_set[Symbol_Tag; u8]

symbol_kind_to_icon :: proc(kind: Symbol_Kind) -> base.Theme_Icon {
	switch kind {
	case .File: return base.CODICON_SYMBOL_FILE
	case .Module: return base.CODICON_SYMBOL_MODULE
	case .Namespace: return base.CODICON_SYMBOL_NAMESPACE
	case .Package: return base.CODICON_SYMBOL_PACKAGE
	case .Class: return base.CODICON_SYMBOL_CLASS
	case .Method: return base.CODICON_SYMBOL_METHOD
	case .Property: return base.CODICON_SYMBOL_PROPERTY
	case .Field: return base.CODICON_SYMBOL_FIELD
	case .Constructor: return base.CODICON_SYMBOL_CONSTRUCTOR
	case .Enum: return base.CODICON_SYMBOL_ENUM
	case .Interface: return base.CODICON_SYMBOL_INTERFACE
	case .Function: return base.CODICON_SYMBOL_FUNCTION
	case .Variable: return base.CODICON_SYMBOL_VARIABLE
	case .Constant: return base.CODICON_SYMBOL_CONSTANT
	case .String: return base.CODICON_SYMBOL_STRING
	case .Number: return base.CODICON_SYMBOL_NUMBER
	case .Boolean: return base.CODICON_SYMBOL_BOOLEAN
	case .Array: return base.CODICON_SYMBOL_ARRAY
	case .Object: return base.CODICON_SYMBOL_OBJECT
	case .Key: return base.CODICON_SYMBOL_KEY
	case .Null: return base.CODICON_SYMBOL_NULL
	case .Enum_Member: return base.CODICON_SYMBOL_ENUM_MEMBER
	case .Struct: return base.CODICON_SYMBOL_STRUCT
	case .Event: return base.CODICON_SYMBOL_EVENT
	case .Operator: return base.CODICON_SYMBOL_OPERATOR
	case .Type_Parameter: return base.CODICON_SYMBOL_TYPE_PARAMETER
	}
	return base.CODICON_SYMBOL_PROPERTY
}

symbol_kind_to_completion_kind :: proc(kind: Symbol_Kind) -> Completion_Item_Kind {
	switch kind {
	case .File: return .File
	case .Module, .Namespace, .Package: return .Module
	case .Class: return .Class
	case .Method: return .Method
	case .Property: return .Property
	case .Field: return .Field
	case .Constructor: return .Constructor
	case .Enum: return .Enum
	case .Interface: return .Interface
	case .Function: return .Function
	case .Variable: return .Variable
	case .Constant: return .Constant
	case .String: return .Text
	case .Number, .Boolean, .Array, .Object, .Null: return .Value
	case .Key: return .Keyword
	case .Enum_Member: return .Enum_Member
	case .Struct: return .Struct
	case .Event: return .Event
	case .Operator: return .Operator
	case .Type_Parameter: return .Type_Parameter
	}
	return .File
}

Document_Symbol :: struct {
	name:            string,
	detail:          string,
	kind:            Symbol_Kind,
	tags:            Symbol_Tags,
	container_name:  string,
	range:           Range,
	selection_range: Range,
	children:        []Document_Symbol,
}

Document_Symbol_Provider :: struct {
	data:                     rawptr,
	display_name:             string,
	provide_document_symbols: proc(data: rawptr, model: ^Text_Model, token: base.Cancellation_Token) -> ^base.Promise([]Document_Symbol),
}

// ---------------------------------------------------------------------------------------------------------------------
// Structural diffs

Diff_Text_Change :: struct {
	original_range: Range,
	modified_range: Range,
}

Structural_Diff_Context :: struct {
	changes: []Diff_Text_Change,
}

Structural_Diff_Item :: struct {
	name:            string,
	detail:          string,
	kind:            Symbol_Kind,
	range:           Range,
	selection_range: Maybe(Range),
}

Structural_Diff_Classification :: enum u8 {
	Declaration    = 1,
	Header         = 2,
	Implementation = 3,
	Dependency     = 4,
	Other          = 5,
}

Structural_Diff_Tag :: enum u8 {
	Test = 1,
}
Structural_Diff_Tags :: bit_set[Structural_Diff_Tag; u8]

Structural_Diff_Coverage :: struct {
	text_change_index: int, // into Structural_Diff_Context.changes
	range:             Range,
	classification:    Structural_Diff_Classification,
	tags:              Structural_Diff_Tags,
}

Structural_Diff_Node :: struct {
	id:               string,
	original_item:    Maybe(Structural_Diff_Item),
	modified_item:    Maybe(Structural_Diff_Item),
	original_changes: []Structural_Diff_Coverage,
	modified_changes: []Structural_Diff_Coverage,
	children:         []Structural_Diff_Node,
}

Structural_Diff :: struct {
	root:          Structural_Diff_Node,
	is_incomplete: bool,
}

Structural_Diff_Result :: struct {
	using diff:   Structural_Diff,
	diff_context: Structural_Diff_Context,
}

Structural_Diff_Provider :: struct {
	data:                    rawptr,
	provide_structural_diff: proc(data: rawptr, original_model, modified_model: ^Text_Model, diff_context: Structural_Diff_Context, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Structural_Diff)),
}

// ---------------------------------------------------------------------------------------------------------------------
// Text edits and formatting

// `languages.TextEdit`. Text_Edit is the type of core/edits/textEdit.ts.
Languages_Text_Edit :: struct {
	range: Range,
	text:  string16,
	eol:   Maybe(End_Of_Line_Sequence),
}

languages_text_edit_as_edit_operation :: proc(edit: Languages_Text_Edit) -> Single_Edit_Operation {
	range := range_lift(edit.range)
	if range_is_empty(range) do return edit_operation_insert(range_get_start_position(range), edit.text) // moves markers
	return edit_operation_replace(range, edit.text)
}

Formatting_Options :: struct {
	tab_size:      int,
	insert_spaces: bool,
}

Document_Formatting_Edit_Provider :: struct {
	data:                              rawptr,
	extension_id:                      string,
	display_name:                      string,
	provide_document_formatting_edits: proc(data: rawptr, model: ^Text_Model, options: Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]Languages_Text_Edit),
}

Document_Range_Formatting_Edit_Provider :: struct {
	data:                                     rawptr,
	extension_id:                             string,
	display_name:                             string,
	provide_document_range_formatting_edits:  proc(data: rawptr, model: ^Text_Model, range: Range, options: Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]Languages_Text_Edit),
	provide_document_ranges_formatting_edits: proc(data: rawptr, model: ^Text_Model, ranges: []Range, options: Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]Languages_Text_Edit), // optional
}

On_Type_Formatting_Edit_Provider :: struct {
	data:                             rawptr,
	extension_id:                     string,
	auto_format_trigger_characters:   []string16,
	// Runs after `ch` was typed; `position` is behind it.
	provide_on_type_formatting_edits: proc(data: rawptr, model: ^Text_Model, position: Position, ch: string16, options: Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]Languages_Text_Edit),
}

Inplace_Replace_Support_Result :: struct {
	value: string16,
	range: Range,
}

// ---------------------------------------------------------------------------------------------------------------------
// Links

Link_Target :: union {
	base.Uri,
	string,
}

Link :: struct {
	range:   Range,
	url:     Link_Target, // nil = not resolved yet
	tooltip: string,
	data:    rawptr, // for the provider
}

Links_List :: struct {
	links:    []Link,
	disposer: Result_Disposer,
}

Link_Provider :: struct {
	data:          rawptr,
	provide_links: proc(data: rawptr, model: ^Text_Model, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Links_List)),
	resolve_link:  proc(data: rawptr, link: ^Link, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Link)), // optional
}

// ---------------------------------------------------------------------------------------------------------------------
// Colors

// `IColor`: components from 0 to 1.
Languages_Color :: struct {
	red:   f64,
	green: f64,
	blue:  f64,
	alpha: f64,
}

Color_Presentation :: struct {
	label:                 string16,
	text_edit:             Maybe(Languages_Text_Edit), // nil: insert the label
	additional_text_edits: []Languages_Text_Edit,
}

Color_Information :: struct {
	range: Range,
	color: Languages_Color,
}

Document_Color_Provider :: struct {
	data:                        rawptr,
	provide_document_colors:     proc(data: rawptr, model: ^Text_Model, token: base.Cancellation_Token) -> ^base.Promise([]Color_Information),
	provide_color_presentations: proc(data: rawptr, model: ^Text_Model, color_info: Color_Information, token: base.Cancellation_Token) -> ^base.Promise([]Color_Presentation),
}

// ---------------------------------------------------------------------------------------------------------------------
// Selection ranges and folding

// `SelectionRange[][]`: one list per position, from the innermost range outwards.
Selection_Range_Provider :: struct {
	data:                     rawptr,
	provide_selection_ranges: proc(data: rawptr, model: ^Text_Model, positions: []Position, token: base.Cancellation_Token) -> ^base.Promise([][]Range),
}

Folding_Context :: struct {}

Folding_Range_Provider :: struct {
	data:                   rawptr,
	id:                     string,
	on_did_change:          base.Event(^Folding_Range_Provider), // optional
	provide_folding_ranges: proc(data: rawptr, model: ^Text_Model, folding_context: Folding_Context, token: base.Cancellation_Token) -> ^base.Promise([]Folding_Range),
}

// Lines are 1-based and inclusive. The folded area goes from the end of the first to the end of the last line.
Folding_Range :: struct {
	start: int,
	end:   int,
	kind:  Maybe(Folding_Range_Kind),
}

// Compared by value.
Folding_Range_Kind :: struct {
	value: string,
}

FOLDING_RANGE_KIND_COMMENT :: Folding_Range_Kind{"comment"}
FOLDING_RANGE_KIND_IMPORTS :: Folding_Range_Kind{"imports"}
FOLDING_RANGE_KIND_REGION :: Folding_Range_Kind{"region"}

// ---------------------------------------------------------------------------------------------------------------------
// Workspace edits and rename

Icon_Uri_Pair :: struct {
	light: base.Uri,
	dark:  base.Uri,
}

Workspace_Edit_Icon :: union {
	base.Theme_Icon,
	base.Uri,
	Icon_Uri_Pair,
}

Workspace_Edit_Metadata :: struct {
	needs_confirmation: bool,
	label:              string,
	description:        string,
	icon_path:          Workspace_Edit_Icon,
}

Workspace_File_Edit_Options :: struct {
	overwrite:            bool,
	ignore_if_not_exists: bool,
	ignore_if_exists:     bool,
	recursive:            bool,
	copy:                 bool,
	folder:               bool,
	skip_trash_bin:       bool,
	max_size:             Maybe(int),
	contents:             ^base.Promise([]byte), // nil = none
}

Workspace_File_Edit :: struct {
	old_resource: Maybe(base.Uri),
	new_resource: Maybe(base.Uri),
	options:      Maybe(Workspace_File_Edit_Options),
	metadata:     Maybe(Workspace_Edit_Metadata),
}

Workspace_Text_Edit :: struct {
	resource:          base.Uri,
	text_edit:         Languages_Text_Edit,
	insert_as_snippet: bool,
	keep_whitespace:   Maybe(bool),
	version_id:        Maybe(int), // the model must still have this version
	metadata:          Maybe(Workspace_Edit_Metadata),
}

// Runs through the undo service. nil promises mean "done".
Custom_Edit :: struct {
	data:     rawptr,
	resource: base.Uri,
	metadata: Maybe(Workspace_Edit_Metadata),
	undo:     proc(data: rawptr) -> ^base.Promise(struct{}),
	redo:     proc(data: rawptr) -> ^base.Promise(struct{}),
}

Workspace_Edit_Entry :: union {
	Workspace_Text_Edit,
	Workspace_File_Edit,
	Custom_Edit,
}

Workspace_Edit :: struct {
	edits: []Workspace_Edit_Entry,
}

// `WorkspaceEdit & Rejection`
Rename_Edits :: struct {
	using edit:    Workspace_Edit,
	reject_reason: string, // "" = accepted
}

// `RenameLocation & Rejection`
Rename_Location :: struct {
	range:         Range,
	text:          string16,
	reject_reason: string,
}

Rename_Provider :: struct {
	data:                    rawptr,
	provide_rename_edits:    proc(data: rawptr, model: ^Text_Model, position: Position, new_name: string16, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Rename_Edits)),
	resolve_rename_location: proc(data: rawptr, model: ^Text_Model, position: Position, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Rename_Location)), // optional
}

New_Symbol_Name_Tag :: enum u8 {
	AI_Generated = 1,
}
New_Symbol_Name_Tags :: bit_set[New_Symbol_Name_Tag; u8]

New_Symbol_Name_Trigger_Kind :: enum u8 {
	Invoke    = 0,
	Automatic = 1,
}

New_Symbol_Name :: struct {
	new_symbol_name: string16,
	tags:            New_Symbol_Name_Tags,
}

New_Symbol_Names_Provider :: struct {
	data:                                             rawptr,
	supports_automatic_new_symbol_names_trigger_kind: ^base.Promise(bool), // nil = no
	provide_new_symbol_names:                         proc(data: rawptr, model: ^Text_Model, range: Range, trigger_kind: New_Symbol_Name_Trigger_Kind, token: base.Cancellation_Token) -> ^base.Promise([]New_Symbol_Name),
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands, code lenses, inlay hints

Command :: struct {
	id:        string,
	title:     string,
	tooltip:   string,
	arguments: []base.Js_Value,
}

command_clone :: proc(c: Command, allocator := context.allocator) -> Command {
	result := Command {
		id      = strings.clone(c.id, allocator),
		title   = strings.clone(c.title, allocator),
		tooltip = strings.clone(c.tooltip, allocator),
	}
	if c.arguments != nil {
		result.arguments = make([]base.Js_Value, len(c.arguments), allocator)
		for a, i in c.arguments do result.arguments[i] = base.js_value_clone(a, allocator)
	}
	return result
}

command_destroy :: proc(c: Command, allocator := context.allocator) {
	delete(c.id, allocator)
	delete(c.title, allocator)
	delete(c.tooltip, allocator)
	for a in c.arguments do base.js_value_destroy(a, allocator)
	delete(c.arguments, allocator)
}

Code_Lens :: struct {
	range:   Range,
	id:      string,
	command: Maybe(Command), // nil = not resolved yet
	data:    rawptr, // for the provider
}

Code_Lens_List :: struct {
	lenses:   []Code_Lens,
	disposer: Result_Disposer,
}

Code_Lens_Provider :: struct {
	data:                rawptr,
	on_did_change:       base.Event(^Code_Lens_Provider), // optional
	provide_code_lenses: proc(data: rawptr, model: ^Text_Model, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Code_Lens_List)),
	resolve_code_lens:   proc(data: rawptr, model: ^Text_Model, code_lens: ^Code_Lens, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Code_Lens)), // optional
}

Inlay_Hint_Kind :: enum u8 {
	Unknown   = 0, // undefined upstream
	Type      = 1,
	Parameter = 2,
}

Inlay_Hint_Label_Part :: struct {
	label:    string16,
	tooltip:  Documentation,
	command:  Maybe(Command),
	location: Maybe(Location),
}

Inlay_Hint_Label :: union {
	string16,
	[]Inlay_Hint_Label_Part,
}

Inlay_Hint :: struct {
	label:         Inlay_Hint_Label,
	tooltip:       Documentation,
	text_edits:    []Languages_Text_Edit,
	position:      Position,
	kind:          Inlay_Hint_Kind,
	padding_left:  bool,
	padding_right: bool,
	data:          rawptr, // for the provider
}

Inlay_Hint_List :: struct {
	hints:    []Inlay_Hint,
	disposer: Result_Disposer,
}

Inlay_Hints_Provider :: struct {
	data:                      rawptr,
	display_name:              string,
	on_did_change_inlay_hints: base.Event(struct{}), // optional
	provide_inlay_hints:       proc(data: rawptr, model: ^Text_Model, range: Range, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Inlay_Hint_List)),
	resolve_inlay_hint:        proc(data: rawptr, hint: ^Inlay_Hint, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Inlay_Hint)), // optional
}

// ---------------------------------------------------------------------------------------------------------------------
// Semantic tokens

Semantic_Tokens_Legend :: struct {
	token_types:     []string,
	token_modifiers: []string,
}

Semantic_Tokens :: struct {
	result_id: string,
	data:      []u32,
}

Semantic_Tokens_Edit :: struct {
	start:        int,
	delete_count: int,
	data:         []u32,
}

Semantic_Tokens_Edits :: struct {
	result_id: string,
	edits:     []Semantic_Tokens_Edit,
}

Semantic_Tokens_Or_Edits :: union {
	Semantic_Tokens,
	Semantic_Tokens_Edits,
}

Document_Semantic_Tokens_Provider :: struct {
	data:                             rawptr,
	on_did_change:                    base.Event(struct{}), // optional
	get_legend:                       proc(data: rawptr) -> Semantic_Tokens_Legend, // borrowed from the provider
	provide_document_semantic_tokens: proc(data: rawptr, model: ^Text_Model, last_result_id: string, token: base.Cancellation_Token) -> ^base.Promise(Semantic_Tokens_Or_Edits),
	release_document_semantic_tokens: proc(data: rawptr, result_id: string),
}

Document_Range_Semantic_Tokens_Provider :: struct {
	data:                                   rawptr,
	on_did_change:                          base.Event(struct{}), // optional
	get_legend:                             proc(data: rawptr) -> Semantic_Tokens_Legend, // borrowed from the provider
	provide_document_range_semantic_tokens: proc(data: rawptr, model: ^Text_Model, range: Range, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Semantic_Tokens)),
}
