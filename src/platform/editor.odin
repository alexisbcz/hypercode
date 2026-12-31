// Ported from vscode/src/vs/platform/editor/common/editor.ts (MIT)
package platform

import "hc:base"

Resolvable_Editor_Model :: struct {
	data:        rawptr,
	resolve:     proc(data: rawptr) -> ^base.Promise(struct{}), // the reference goes to the caller
	is_resolved: proc(data: rawptr) -> bool,
	dispose:     proc(data: rawptr),
}

// Upstream's hierarchy of untyped editor inputs. nil and "" mean "not given".
Untyped_Editor_Input :: struct {
	resource:       Maybe(base.Uri), // nil: an untitled editor
	options:        Text_Editor_Options,
	label:          string,
	description:    string,
	force_untitled: bool, // treat the resource as untitled even if it could be opened as a file
	contents:       Maybe(string), // initial text
	encoding:       string,
	language_id:    string,
}

Resource_Editor_Input_Identifier :: struct {
	type_id:   string,
	editor_id: string, // "" when absent
	resource:  base.Uri,
}

Editor_Activation :: enum u8 {
	Default, // decided by preserve_focus
	Activate, // activate the group even if focus is preserved
	Restore, // only restore the group if it is minimized
	Preserve, // do not change the active group
}

Editor_Override :: union {
	string, // the id of the editor to use
	Editor_Resolution,
}

Editor_Resolution :: enum u8 {
	Exclusive_Only = 1, // only editors with exclusive priority
}

Editor_Open_Source :: enum u8 {
	Api,
	User,
}

View_Column :: enum i8 {
	Active = -1,
	Beside = -2,
	One    = 1,
	Two    = 2,
	Three  = 3,
	Four   = 4,
	Five   = 5,
	Six    = 6,
	Seven  = 7,
	Eight  = 8,
	Nine   = 9,
}

Editor_Initial_Mode :: enum u8 {
	Read,
	Edit,
}

Auxiliary_Editor_Bounds :: struct {
	x, y, width, height: Maybe(f64),
}

// Opens the editor in its own window.
Auxiliary_Editor_Options :: struct {
	bounds:               Auxiliary_Editor_Bounds,
	compact:              bool,
	compact_allows_split: bool,
	always_on_top:        bool,
}

Editor_Options :: struct {
	preserve_focus:    bool, // do not move the focus to the editor
	initial_mode:      Maybe(Editor_Initial_Mode),
	activation:        Editor_Activation,
	force_reload:      bool, // ignore the cached model
	reveal_if_visible: bool, // reveal the editor if any visible group shows it
	reveal_if_opened:  bool, // reveal the editor if any group has it open
	pinned:            Maybe(bool), // nil: decided by the setting for preview editors
	sticky:            bool,
	index:             Maybe(int), // position in the group
	inactive:          bool, // open in the background
	ignore_error:      bool, // do not show an editor with the error
	override:          Editor_Override,
	source:            Maybe(Editor_Open_Source),
	is_explicit:       bool, // the user asked for exactly this editor
	view_state:        rawptr, // editor-specific, borrowed for the call
	transient:         bool, // not added to the history until it is used
	auxiliary:         Maybe(Auxiliary_Editor_Options),
	modal:             Maybe(Modal_Editor_Part_Options),
}

Modal_Editor_Part_Options :: struct {
	window_id:  Maybe(int),
	maximized:  bool,
	size:       Maybe([2]f64), // width, height
	position:   Maybe([2]f64), // left, top
	navigation: Maybe(Modal_Editor_Navigation),
	sidebar:    Maybe(Modal_Editor_Sidebar),
}

Modal_Editor_Options :: struct {
	compact_header:          bool,
	can_move_to_editor_area: Maybe(bool), // nil: yes
	always_modal:            bool,
	can_maximize:            Maybe(bool),
	can_resize:              Maybe(bool),
	fit_to_content:          bool,
	show_editors_in_header:  Maybe(bool),
}

// Implemented by editor inputs that restrict how they show in a modal editor.
Modal_Editor_Options_Provider :: struct {
	data:                                rawptr,
	get_modal_editor_options:            proc(data: rawptr) -> Maybe(Modal_Editor_Options),
	on_did_change_modal_editor_options: ^base.Emitter(struct{}), // optional
}

// Accepts nil.
resolve_modal_editor_options :: proc(p: ^Modal_Editor_Options_Provider) -> Maybe(Modal_Editor_Options) {
	if p == nil || p.get_modal_editor_options == nil do return nil
	return p.get_modal_editor_options(p.data)
}

can_move_modal_editor_to_editor_area :: proc(p: ^Modal_Editor_Options_Provider) -> bool {
	options := resolve_modal_editor_options(p).? or_else {}
	return options.can_move_to_editor_area.? or_else true
}

Modal_Editor_Sidebar :: struct {
	sidebar_width:  Maybe(f64),
	sidebar_hidden: bool,
	data:           rawptr,
	// `container` is the ^dom.Node to fill. `on_did_layout` reports {width, height}.
	render:         proc(data: rawptr, container: rawptr, on_did_layout: base.Event([2]f64), context_keys: ^Context_Key_Service) -> base.Disposable,
}

Modal_Editor_Navigation :: struct {
	total:    int,
	current:  int,
	data:     rawptr,
	navigate: proc(data: rawptr, index: int),
}

// 1-based. Without an end it is a cursor position.
Text_Editor_Selection :: struct {
	start_line_number: int,
	start_column:      int,
	end_line_number:   Maybe(int),
	end_column:        Maybe(int),
}

Text_Editor_Selection_Reveal_Type :: enum u8 {
	Center,
	Center_If_Outside_Viewport,
	Near_Top,
	Near_Top_If_Outside_Viewport,
}

// Values of Text_Editor_Options.selection_source; other strings are allowed.
TEXT_EDITOR_SELECTION_SOURCE_PROGRAMMATIC :: "api"
TEXT_EDITOR_SELECTION_SOURCE_NAVIGATION :: "code.navigation"
TEXT_EDITOR_SELECTION_SOURCE_JUMP :: "code.jump"

Text_Editor_Options :: struct {
	using editor:          Editor_Options,
	selection:             Maybe(Text_Editor_Selection),
	selection_reveal_type: Text_Editor_Selection_Reveal_Type,
	selection_source:      string,
}

// Line numbers of the original and the modified text; the ends are exclusive.
Text_Editor_Change :: struct {
	original_start_line_number:         int,
	original_end_line_number_exclusive: int,
	modified_start_line_number:         int,
	modified_end_line_number_exclusive: int,
}

Text_Editor_Diff_Information :: struct {
	document_version: int,
	original:         Maybe(base.Uri),
	modified:         base.Uri,
	changes:          []Text_Editor_Change,
}

// Accepts nil.
is_text_editor_diff_information_equal :: proc(uri_identity: ^Uri_Identity_Service, a, b: ^Text_Editor_Diff_Information) -> bool {
	if a == nil || b == nil do return a == b
	if a.document_version != b.document_version || len(a.changes) != len(b.changes) do return false
	original_a, has_a := a.original.?
	original_b, has_b := b.original.?
	if has_a != has_b do return false
	if has_a && !base.ext_uri_is_equal(uri_identity.ext_uri, original_a, original_b) do return false
	if !base.ext_uri_is_equal(uri_identity.ext_uri, a.modified, b.modified) do return false
	for change, i in a.changes do if change != b.changes[i] do return false
	return true
}
