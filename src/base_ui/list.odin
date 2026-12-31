// Ported from vscode/src/vs/base/browser/ui/list/{list.ts,splice.ts,list.css} (MIT)
// List elements are `rawptr`: a pointer that the owner of the list keeps alive, or a number in pointer form. An index of -1 stands
// for "no element" (undefined upstream); `element` is then nil.
package base_ui

import "hc:base"
import "hc:dom"

LIST_CSS :: `
.monaco-list {
	position: relative;
	height: 100%;
	width: 100%;
	white-space: nowrap;
	overflow: hidden;
}

.monaco-list.mouse-support {
	user-select: none;
	-webkit-user-select: none;
}

.monaco-list > .monaco-scrollable-element {
	height: 100%;
}

.monaco-list-rows {
	position: relative;
	width: 100%;
	height: 100%;
}

.monaco-list.horizontal-scrolling .monaco-list-rows {
	width: auto;
	min-width: 100%;
}

.monaco-list-row {
	position: absolute;
	box-sizing: border-box;
	overflow: hidden;
	width: 100%;
}

.monaco-list.mouse-support .monaco-list-row {
	cursor: pointer;
	touch-action: none;
}

/* Make sure the scrollbar renders above overlays (sticky scroll) */
.monaco-list .monaco-scrollable-element > .scrollbar.vertical,
.monaco-pane-view > .monaco-split-view2.vertical > .monaco-scrollable-element > .scrollbar.vertical {
	z-index: 14;
}

/* for OS X ballistic scrolling */
.monaco-list-row.scrolling {
	display: none !important;
}

/* Focus */
.monaco-list.element-focused,
.monaco-list.selection-single,
.monaco-list.selection-multiple {
	outline: 0 !important;
}

/* Filter */

.monaco-list-type-filter-message {
	position: absolute;
	box-sizing: border-box;
	width: 100%;
	height: 100%;
	top: 0;
	left: 0;
	padding: 40px 1em 1em 1em;
	text-align: center;
	white-space: normal;
	opacity: 0.7;
	pointer-events: none;
}

.monaco-list-type-filter-message:empty {
	display: none;
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("list", LIST_CSS)}

List_Virtual_Delegate :: struct {
	data:               rawptr,
	get_height:         proc(data: rawptr, element: rawptr) -> f64,
	get_template_id:    proc(data: rawptr, element: rawptr) -> string,
	// optional, for the option support_dynamic_heights:
	has_dynamic_height: proc(data: rawptr, element: rawptr) -> bool,
	get_dynamic_height: proc(data: rawptr, element: rawptr) -> Maybe(f64), // nil: measure the row
	set_dynamic_height: proc(data: rawptr, element: rawptr, height: f64),
}

List_Element_Render_Details :: struct {
	height:    Maybe(f64),
	on_scroll: bool,
}

// `render_template` fills an empty row and returns the state for it. The row is then reused for many elements.
List_Renderer :: struct {
	data:             rawptr,
	template_id:      string, // borrowed: a constant
	render_template:  proc(data: rawptr, container: ^dom.Element) -> rawptr,
	render_element:   proc(data: rawptr, element: rawptr, index: int, template_data: rawptr, details: List_Element_Render_Details),
	dispose_element:  proc(data: rawptr, element: rawptr, index: int, template_data: rawptr, details: List_Element_Render_Details), // optional
	dispose_template: proc(data: rawptr, template_data: rawptr),
}

// Slices are borrowed for the duration of the callback. `browser_event` is nil when no event caused the change.
List_Event :: struct {
	elements:      []rawptr,
	indexes:       []int,
	browser_event: ^dom.Event,
}

List_Mouse_Event :: struct {
	browser_event: ^dom.Event,
	element:       rawptr,
	index:         int,
}

List_Context_Menu_Event :: struct {
	browser_event: ^dom.Event,
	element:       rawptr,
	index:         int,
	anchor:        Context_Menu_Anchor, // an element or a mouse event
}

// The group of an element: only elements of one group can be selected together.
List_Group_Id :: union {
	int,
	List_Not_Selectable,
}
List_Not_Selectable :: struct {}

List_Identity_Provider :: struct {
	data:         rawptr,
	get_id:       proc(data: rawptr, element: rawptr) -> string, // may be in the temp allocator
	get_group_id: proc(data: rawptr, element: rawptr) -> List_Group_Id, // optional
}

// The text that type navigation compares; `ok` false makes an element always match. May be in the temp allocator.
List_Keyboard_Navigation_Label_Provider :: struct {
	data:                          rawptr,
	get_keyboard_navigation_label: proc(data: rawptr, element: rawptr) -> (label: string, ok: bool),
}

List_Drag_Over_Effect_Type :: enum u8 {
	Move,
	Copy,
}

List_Drag_Over_Effect_Position :: enum u8 {
	Over,
	Before,
	After,
}

List_Drag_Over_Reaction :: struct {
	accept:   bool,
	effect:   List_Drag_Over_Effect_Type,
	position: List_Drag_Over_Effect_Position,
	feedback: []int, // copied; nil = the element under the pointer; -1 = the entire list
}

// Drop position relative to the top of the item
List_View_Target_Sector :: enum i8 {
	None = -1,
	Top, // [0%-25%)
	Center_Top, // [25%-50%)
	Center_Bottom, // [50%-75%)
	Bottom, // [75%-100%)
}

// All procedures but get_drag_uri, on_drag_over and drop are optional. `element` is nil with index -1 over the empty part of the list.
List_Drag_And_Drop :: struct {
	data:           rawptr,
	get_drag_uri:   proc(data: rawptr, element: rawptr) -> (uri: string, ok: bool), // `ok` false: cannot be dragged
	get_drag_label: proc(data: rawptr, elements: []rawptr, e: ^dom.Event) -> (label: string, ok: bool),
	on_drag_start:  proc(data: rawptr, drag: ^Drag_And_Drop_Data, e: ^dom.Event),
	on_drag_over:   proc(data: rawptr, drag: ^Drag_And_Drop_Data, element: rawptr, index: int, sector: List_View_Target_Sector, e: ^dom.Event) -> List_Drag_Over_Reaction,
	on_drag_leave:  proc(data: rawptr, drag: ^Drag_And_Drop_Data, element: rawptr, index: int, e: ^dom.Event),
	drop:           proc(data: rawptr, drag: ^Drag_And_Drop_Data, element: rawptr, index: int, sector: List_View_Target_Sector, e: ^dom.Event),
	on_drag_end:    proc(data: rawptr, e: ^dom.Event),
	destroy:        proc(data: rawptr), // called by list_view_destroy
}

// ElementsDragAndDropData and ExternalElementsDragAndDropData
Elements_Drag_And_Drop_Data :: struct {
	elements:     []rawptr,
	context_data: rawptr, // free for the drag and drop handler of the source list; not there for external data
}

// NativeDragAndDropData. Borrowed for the duration of the event.
Native_Drag_And_Drop_Data :: struct {
	types: []string,
	files: []string, // paths
}

Check_Box_Accessible_State :: enum u8 {
	Unchecked,
	Checked,
	Mixed,
}

// nil: the element is not a check box. With an event the row follows the value until it is recycled.
List_Checked :: union {
	Check_Box_Accessible_State,
	^base.Value_With_Change_Event(Check_Box_Accessible_State),
}

// All optional.
List_View_Accessibility_Provider :: struct {
	data:           rawptr,
	get_set_size:   proc(data: rawptr, element: rawptr, index, list_length: int) -> int,
	get_pos_in_set: proc(data: rawptr, element: rawptr, index: int) -> int,
	get_role:       proc(data: rawptr, element: rawptr) -> string, // "" = listitem
	is_checked:     proc(data: rawptr, element: rawptr) -> List_Checked,
}
