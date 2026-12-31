// Ported from vscode/src/vs/editor/browser/editorBrowser.ts (MIT)
//
// `ICodeEditor`, `IActiveCodeEditor` and `CodeEditorWidget` are one concrete struct: `^Code_Editor` (code_editor_widget.odin), its
// methods are `code_editor_*`. A model is there when `code_editor_get_model(e) != nil`. `IDiffEditor` is not ported (package
// `diffs`). `^dom.Element` stands for HTMLElement and FastDomNode.
//
// Widgets and view zones are structs that their owner embeds or allocates; the editor keeps the pointer, which is their identity, so
// they must not move while they are added. Callbacks get `data`; those marked "may be nil" are optional.
package editor_browser

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

// ---------------------------------------------------------------------------------------------------------------------
// View zones and widgets

// A full horizontal rectangle that pushes text down. `dom_node` and `margin_dom_node` stay owned by whoever made the zone: the view
// only detaches them (retain them with dom.node_retain, or destroy them after removing the zone).
View_Zone :: struct {
	data:                   rawptr,
	after_line_number:      int, // 0 = before the first line
	after_column:           Maybe(int), // nil: at the end of the line
	after_column_affinity:  Maybe(ec.Position_Affinity), // if several view positions belong to after_column
	show_in_hidden_areas:   bool,
	ordinal:                Maybe(int), // order of zones after the same line; nil: after_column, or 10000
	suppress_mouse_down:    bool, // call prevent_default on mouse down events that hit the zone
	height_in_lines:        Maybe(f64), // used without height_in_px; default 1
	height_in_px:           Maybe(f64),
	min_width_in_px:        Maybe(f64), // the editor makes the scroll width at least this
	dom_node:               ^dom.Element,
	margin_dom_node:        ^dom.Element, // may be nil
	on_dom_node_top:        proc(data: rawptr, top: f64), // may be nil
	on_computed_height:     proc(data: rawptr, height: f64), // may be nil
}

// Only valid inside the callback of code_editor_change_view_zones. Ids are borrowed until the zone is removed.
View_Zone_Change_Accessor :: struct {
	data:        rawptr,
	add_zone:    proc(data: rawptr, zone: ^View_Zone) -> string,
	remove_zone: proc(data: rawptr, id: string),
	layout_zone: proc(data: rawptr, id: string), // reads after_line_number, after_column and the height again
}

View_Zone_Change_Callback :: proc(data: rawptr, accessor: View_Zone_Change_Accessor)

Content_Widget_Position_Preference :: enum u8 {
	Exact,
	Above,
	Below,
}

// `preference` is borrowed: keep it alive as long as the widget or make it a constant slice.
Content_Widget_Position :: struct {
	position:           Maybe(ec.Position), // the anchor; the widget always touches it
	secondary_position: Maybe(ec.Position), // on the same line; if possible the widget touches it too
	preference:         []Content_Widget_Position_Preference, // in order of preference
	position_affinity:  Maybe(ec.Position_Affinity), // if several view positions belong to the position (injected text)
}

Content_Widget_Rendered_Coordinate :: struct {
	top:  f64, // relative to the editor content
	left: f64,
}

// Renders inline with the text. The view detaches `get_dom_node` when the widget is removed; its owner destroys it.
Content_Widget :: struct {
	data:                  rawptr,
	allow_editor_overflow: bool, // may leave the editor's node
	use_display_none:      bool, // has no visual representation
	suppress_mouse_down:   bool,
	get_id:                proc(data: rawptr) -> string, // borrowed, unique and constant
	get_dom_node:          proc(data: rawptr) -> ^dom.Element,
	get_position:          proc(data: rawptr) -> Maybe(Content_Widget_Position), // nil: off screen
	before_render:         proc(data: rawptr) -> Maybe(ec.Dimension), // may be nil
	after_render:          proc(data: rawptr, position: Maybe(Content_Widget_Position_Preference), coordinate: Maybe(Content_Widget_Rendered_Coordinate)), // may be nil
}

Overlay_Widget_Position_Preference :: enum u8 {
	Top_Right_Corner,
	Bottom_Right_Corner,
	Top_Center,
}

Overlay_Widget_Position_Coordinates :: struct {
	top:  f64, // relative to the editor
	left: f64,
}

// nil: the widget places itself.
Overlay_Widget_Placement :: union {
	Overlay_Widget_Position_Preference,
	Overlay_Widget_Position_Coordinates,
}

Overlay_Widget_Position :: struct {
	preference:    Overlay_Widget_Placement,
	stack_ordinal: Maybe(int), // stacks with other widgets of the same preference, in this order
}

// Renders on top of the text.
Overlay_Widget :: struct {
	data:                         rawptr,
	allow_editor_overflow:        bool,
	on_did_layout:                ^base.Emitter(struct{}), // may be nil; the widget's layout changed
	get_id:                       proc(data: rawptr) -> string, // borrowed, unique and constant
	get_dom_node:                 proc(data: rawptr) -> ^dom.Element,
	get_position:                 proc(data: rawptr) -> Maybe(Overlay_Widget_Position), // nil: the widget places itself
	get_min_content_width_in_px:  proc(data: rawptr) -> f64, // may be nil
}

Glyph_Margin_Widget_Position :: struct {
	lane:    ec.Glyph_Margin_Lane,
	z_index: int, // decides which widget to show when there are several
	range:   ec.Range,
}

Glyph_Margin_Widget :: struct {
	data:         rawptr,
	get_id:       proc(data: rawptr) -> string, // borrowed, unique and constant
	get_dom_node: proc(data: rawptr) -> ^dom.Element,
	get_position: proc(data: rawptr) -> Glyph_Margin_Widget_Position,
}

// ---------------------------------------------------------------------------------------------------------------------
// Mouse

Mouse_Target_Type :: enum u8 {
	Unknown,
	Textarea,
	Gutter_Glyph_Margin,
	Gutter_Line_Numbers,
	Gutter_Line_Decorations,
	Gutter_View_Zone,
	Content_Text,
	Content_Empty, // after the text of a line, or below the last line
	Content_View_Zone,
	Content_Widget,
	Overview_Ruler,
	Scrollbar,
	Overlay_Widget,
	Outside_Editor,
}

Mouse_Target_Margin_Data :: struct {
	is_after_lines:     bool,
	glyph_margin_left:  f64,
	glyph_margin_width: f64,
	glyph_margin_lane:  Maybe(ec.Glyph_Margin_Lane),
	line_numbers_width: f64,
	offset_x:           f64,
}

Mouse_Target_View_Zone_Data :: struct {
	view_zone_id:      string, // borrowed until the zone is removed
	position_before:   Maybe(ec.Position),
	position_after:    Maybe(ec.Position),
	position:          ec.Position,
	after_line_number: int,
}

Mouse_Target_Content_Text_Data :: struct {
	might_be_foreign_element: bool,
	injected_text:            Maybe(ec.Injected_Text),
}

Mouse_Target_Content_Empty_Data :: struct {
	is_after_lines:              bool,
	horizontal_distance_to_text: Maybe(f64),
}

Mouse_Target_Widget_Id :: distinct string // borrowed until the widget is removed

Mouse_Target_Outside_Position :: enum u8 {Above, Below, Left, Right}

Mouse_Target_Outside_Data :: struct {
	outside_position: Mouse_Target_Outside_Position,
	outside_distance: f64,
}

// Which one a target has follows from its type: Gutter_Glyph_Margin, _Line_Numbers and _Line_Decorations have Margin_Data, the view
// zones View_Zone_Data, the widgets a Widget_Id, the others nil or the data with their name.
Mouse_Target_Detail :: union {
	Mouse_Target_Margin_Data,
	Mouse_Target_View_Zone_Data,
	Mouse_Target_Content_Text_Data,
	Mouse_Target_Content_Empty_Data,
	Mouse_Target_Widget_Id,
	Mouse_Target_Outside_Data,
}

// `IMouseTarget`. A plain value. `element` is valid during the event only.
Mouse_Target :: struct {
	type:         Mouse_Target_Type,
	element:      ^dom.Element, // may be nil
	position:     Maybe(ec.Position),
	mouse_column: int, // the wanted column, also behind the end of the line
	range:        Maybe(ec.Range),
	detail:       Mouse_Target_Detail,
}

// `event` is borrowed for the duration of the call.
Editor_Mouse_Event :: struct { // `IEditorMouseEvent`; `EditorMouseEvent` of editorDom.ts is Editor_Dom_Mouse_Event
	event:  ^ui.Standard_Mouse_Event,
	target: Mouse_Target,
}

Partial_Editor_Mouse_Event :: struct {
	event:  ^ui.Standard_Mouse_Event,
	target: Maybe(Mouse_Target),
}

// ---------------------------------------------------------------------------------------------------------------------
// Clipboard

// `clipboard_event` may be nil. Everything is borrowed for the duration of the call.
Paste_Event :: struct {
	range:           ec.Range,
	language_id:     string, // "" = unknown
	clipboard_event: ^Clipboard_Paste_Event,
}

// The payload of the command HANDLER_PASTE.
Paste_Payload :: struct {
	text:              string16,
	paste_on_new_line: bool,
	multicursor_text:  []string16, // nil = none
	mode:              string, // "" = unknown
	is_block:          bool,
	clipboard_event:   ^Clipboard_Paste_Event, // may be nil
}

// From controller/editContext/clipboardUtils.ts, whose procedures are in clipboard_utils.odin.
Clipboard_Data_To_Copy :: struct {
	is_from_empty_selection: bool,
	is_block:                bool,
	source_ranges:           []ec.Range,
	multicursor_text:        []string16, // nil = none
	text:                    string16,
	html:                    string, // "" = none
	mode:                    string, // "" = unknown
}

Clipboard_Stored_Metadata :: struct {
	id:                      string,
	is_from_empty_selection: bool,
	is_block:                bool,
	multicursor_text:        []string16, // nil = none
	mode:                    string,
}

// Pointers to this and to Clipboard_Paste_Event are borrowed for the duration of the event; handlers call
// clipboard_copy_event_set_handled to skip the default processing. Write with dom.transfer_set_data(e.transfer, ...).
Clipboard_Copy_Event :: struct {
	is_cut:                            bool,
	transfer:                          ^dom.Data_Transfer,
	data_to_copy:                      Clipboard_Data_To_Copy,
	is_handled:                        bool,
	data:                              rawptr,
	ensure_clipboard_gets_editor_data: proc(e: ^Clipboard_Copy_Event),
}

Clipboard_Paste_Event :: struct {
	transfer:      ^dom.Data_Transfer, // `clipboardData`
	metadata:      Maybe(Clipboard_Stored_Metadata),
	text:          string16,
	browser_event: ^dom.Event, // may be nil
	is_handled:    bool,
}

// ---------------------------------------------------------------------------------------------------------------------
// Others

Editor_Aria_Options :: struct {
	active_descendant: string, // "" = none
	role:              string, // "" = the default
}

// A listener that inserts the content itself sets `is_handled^` during the call; otherwise the editor inserts the text or the paths.
Drop_Into_Editor_Event :: struct {
	position:   ec.Position,
	event:      ^dom.Event, // borrowed for the duration of the call
	is_handled: ^bool,
}

// `getScrolledVisiblePosition`
Scrolled_Visible_Position :: struct {
	top:    f64,
	left:   f64,
	height: f64,
}
