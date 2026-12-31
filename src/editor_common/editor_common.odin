// Ported from vscode/src/vs/editor/common/editorCommon.ts (MIT)
//
// `ICommand` is `I_Command`, because `Command` is the type of languages.ts. `IEditor` has one implementation, the code editor
// widget of editor_browser; the diff editor types are not ported.
package editor_common

import "hc:base"

// Collects the edits of a command. Texts are copied. nil text upstream is "" here.
Edit_Operation_Builder :: struct {
	data:                       rawptr,
	add_edit_operation:         proc(data: rawptr, range: Range, text: string16, force_move_markers: bool),
	// Like add_edit_operation; the inverse edit is given to compute_cursor_state.
	add_tracked_edit_operation: proc(data: rawptr, range: Range, text: string16, force_move_markers: bool),
	// Returns an id for get_tracked_selection, valid until compute_cursor_state returns. If `track_previous_on_empty` is given,
	// an empty selection moves with the character before (true) or after (false) it.
	track_selection:            proc(data: rawptr, selection: Selection, track_previous_on_empty: Maybe(bool)) -> string,
}

Cursor_State_Computer_Data :: struct {
	data:                        rawptr,
	// Of this command only. Borrowed until compute_cursor_state returns.
	get_inverse_edit_operations: proc(data: rawptr) -> []Valid_Edit_Operation,
	get_tracked_selection:       proc(data: rawptr, id: string) -> Selection,
}

// A command that changes the text or the cursor. The zero value means "no command" (null upstream).
// Who runs a command destroys it.
I_Command :: struct {
	data:                    rawptr,
	inserts_auto_whitespace: bool, // the inserted text is whitespace that may be trimmed later
	get_edit_operations:     proc(data: rawptr, model: ^Text_Model, builder: Edit_Operation_Builder),
	compute_cursor_state:    proc(data: rawptr, model: ^Text_Model, helper: Cursor_State_Computer_Data) -> Selection,
	destroy:                 proc(data: rawptr), // may be nil
}

i_command_destroy :: proc(c: I_Command) {
	if c.destroy != nil do c.destroy(c.data)
}

// The editor shows another model.
Model_Changed_Event :: struct {
	old_model_url: Maybe(base.Uri),
	new_model_url: Maybe(base.Uri),
}

Scroll_Event :: struct {
	scroll_top:            f64,
	scroll_left:           f64,
	scroll_width:          f64,
	scroll_height:         f64,
	scroll_top_changed:    bool,
	scroll_left_changed:   bool,
	scroll_width_changed:  bool,
	scroll_height_changed: bool,
}

// See view_model_event_dispatcher.odin for the same event with its old size.
Content_Size_Changed_Event :: struct {
	old_content_width:      f64,
	old_content_height:     f64,
	content_width:          f64,
	content_height:         f64,
	content_width_changed:  bool,
	content_height_changed: bool,
}

// `payload` depends on the handler; the pointed-to value is borrowed for the duration of the call.
Trigger_Editor_Operation_Event :: struct {
	source:     string,
	handler_id: string,
	payload:    any,
}

New_Scroll_Position :: base.New_Scroll_Position

Cursor_State_View_State :: struct { // `ICursorState`
	in_selection_mode: bool,
	selection_start:   Position,
	position:          Position,
}

// A serialized view model state.
View_State :: struct {
	scroll_top:                    Maybe(f64), // written by old versions
	scroll_top_without_view_zones: Maybe(f64), // written by old versions
	scroll_left:                   f64,
	first_position:                Position,
	first_position_delta_top:      f64,
}

Contribution_State :: struct {
	id:    string,
	state: base.Js_Value,
}

// Free with code_editor_view_state_destroy.
Code_Editor_View_State :: struct {
	cursor_state:        []Cursor_State_View_State,
	view_state:          View_State,
	contributions_state: []Contribution_State,
}

code_editor_view_state_destroy :: proc(s: ^Code_Editor_View_State, allocator := context.allocator) {
	delete(s.cursor_state, allocator)
	for c in s.contributions_state {
		delete(c.id, allocator)
		base.js_value_destroy(c.state, allocator)
	}
	delete(s.contributions_state, allocator)
	s^ = {}
}

Scroll_Type :: enum u8 {
	Smooth    = 0,
	Immediate = 1,
}

// An editor feature that lives as long as its editor.
Editor_Contribution :: struct {
	data:               rawptr,
	dispose:            proc(data: rawptr),
	save_view_state:    proc(data: rawptr, allocator := context.allocator) -> base.Js_Value, // may be nil
	restore_view_state: proc(data: rawptr, state: base.Js_Value), // may be nil
}

Theme_Decoration_Render_Options :: struct {
	background_color:     Decoration_Color,
	outline:              string,
	outline_color:        Decoration_Color,
	outline_style:        string,
	outline_width:        string,
	border:               string,
	border_color:         Decoration_Color,
	border_radius:        string,
	border_spacing:       string,
	border_style:         string,
	border_width:         string,
	font_style:           string,
	font_weight:          string,
	font_family:          string,
	font_size:            string,
	line_height:          f64, // 0 = not given
	text_decoration:      string,
	cursor:               string,
	color:                Decoration_Color,
	opacity:              string,
	letter_spacing:       string,
	gutter_icon_path:     Maybe(base.Uri),
	gutter_icon_size:     string,
	overview_ruler_color: Decoration_Color,
	before:               ^Content_Decoration_Render_Options,
	after:                ^Content_Decoration_Render_Options,
	before_injected_text: ^Content_Decoration_Render_Options,
	after_injected_text:  ^Content_Decoration_Render_Options,
}

Content_Decoration_Render_Options :: struct {
	content_text:           Maybe(string), // "" is different from not given
	content_icon_path:      Maybe(base.Uri),
	border:                 string,
	border_color:           Decoration_Color,
	border_radius:          string,
	font_style:             string,
	font_weight:            string,
	font_size:              string,
	font_family:            string,
	text_decoration:        string,
	color:                  Decoration_Color,
	background_color:       Decoration_Color,
	opacity:                string,
	vertical_align:         string,
	margin:                 string,
	padding:                string,
	width:                  string,
	height:                 string,
	affects_letter_spacing: bool, // only for injected text
}

Decoration_Render_Options :: struct {
	using theme:         Theme_Decoration_Render_Options,
	is_whole_line:       bool,
	range_behavior:      Tracked_Range_Stickiness,
	overview_ruler_lane: Overview_Ruler_Lane,
	light:               ^Theme_Decoration_Render_Options, // overrides for light themes
	dark:                ^Theme_Decoration_Render_Options, // overrides for dark themes
}

Theme_Decoration_Instance_Render_Options :: struct {
	before: ^Content_Decoration_Render_Options,
	after:  ^Content_Decoration_Render_Options,
}

Decoration_Instance_Render_Options :: struct {
	using theme: Theme_Decoration_Instance_Render_Options,
	light:       ^Theme_Decoration_Instance_Render_Options,
	dark:        ^Theme_Decoration_Instance_Render_Options,
}

Decoration_Options :: struct {
	range:          Range,
	hover_message:  []base.Markdown_String,
	render_options: ^Decoration_Instance_Render_Options,
}

EDITOR_TYPE_CODE_EDITOR :: "vs.editor.ICodeEditor"

// Built-in commands of the text input.
HANDLER_COMPOSITION_START :: "compositionStart"
HANDLER_COMPOSITION_END :: "compositionEnd"
HANDLER_TYPE :: "type"
HANDLER_REPLACE_PREVIOUS_CHAR :: "replacePreviousChar"
HANDLER_COMPOSITION_TYPE :: "compositionType"
HANDLER_PASTE :: "paste"
HANDLER_CUT :: "cut"

Type_Payload :: struct {
	text: string16,
}

Replace_Previous_Char_Payload :: struct {
	text:             string16,
	replace_char_cnt: int,
}

Composition_Type_Payload :: struct {
	text:                  string16,
	replace_prev_char_cnt: int,
	replace_next_char_cnt: int,
	position_delta:        int,
}
