// What a window tells assistive technology, without anything of an operating system. The content of the window (package dom) answers the
// questions of an Accessible_Source; a backend translates them: accessibility_darwin.odin for NSAccessibility, later AT-SPI and UI Automation.
//
// Nothing is computed before a client asks. Nodes are named by ids that are never used again, so an object of the system that outlives its
// node only gets the answer "gone". A backend must provide:
//   window_set_accessible_source, window_accessible_event, window_accessible_gone, window_announce
//   screen_reader_is_running, screen_reader_subscribe, screen_reader_unsubscribe
package gfx

Accessible_Id :: distinct u64 // 0 = none

// The roles of WAI-ARIA. Text is a run of plain text.
Accessible_Role :: enum u8 {
	None, Generic, Alert, Alertdialog, Application, Article, Banner, Button, Cell, Checkbox, Code, Columnheader, Combobox, Complementary,
	Contentinfo, Dialog, Document, Form, Grid, Gridcell, Group, Heading, Img, Link, List, Listbox, Listitem, Log, Main, Menu, Menubar,
	Menuitem, Menuitemcheckbox, Menuitemradio, Navigation, Note, Option, Paragraph, Presentation, Progressbar, Radio, Radiogroup, Region, Row,
	Rowgroup, Rowheader, Scrollbar, Search, Searchbox, Separator, Slider, Spinbutton, Status, Switch, Tab, Table, Tablist, Tabpanel, Textbox,
	Timer, Toolbar, Tooltip, Tree, Treegrid, Treeitem, Text,
}

Tristate :: enum u8 { Undefined, False, True, Mixed }

Accessible_State :: enum u8 {
	Disabled, Focusable, Focused, Modal, Required, Invalid, Busy,
	Multiline, Read_Only, Password, // of text fields
	Has_Text,  // the text_* questions are answered
	Has_Value, // `value`, `minimum` and `maximum` are valid
	Has_Popup,
	Vertical,
	Pressable, // Press does something
}
Accessible_States :: bit_set[Accessible_State; u32]

Accessible :: struct {
	role:                    Accessible_Role,
	states:                  Accessible_States,
	expanded, selected, checked, pressed: Tristate,
	frame:                   Rect, // window coordinates; not clipped
	level:                   int, // headings and tree items, from 1
	pos_in_set, set_size:    int, // from 1; 0 = unknown. Lists only have elements for the rows near the visible ones
	row, column:             int, // of a cell, from 0; -1 = none
	row_count, column_count: int, // of a table; 0 = unknown
	value, minimum, maximum: f64,
}

Accessible_String :: enum u8 {
	Name,
	Description,
	Value,       // of anything but text fields, as text
	Placeholder,
	Role_Description,
	Keys,        // aria-keyshortcuts
	Identifier,
	Url,
}

Accessible_Relation :: enum u8 {
	Children,
	Rows,           // of a list, tree or table, in reading order
	Selected,       // items of a list, tree, table or tab list; the current suggestion of a text field
	Disclosed_Rows, // of an open tree item: one level below it
	Disclosing_Row, // the item one level above
	Cells,          // of a row
	Column_Headers,
}

Accessible_Action :: enum u8 { Press, Show_Menu, Increment, Decrement, Focus, Scroll_Into_View, Cancel }

// Offsets are UTF-16 units of the whole text, end exclusive. Lines are those on the screen, from 0; the range of a line includes its line break.
Accessible_Text_Info :: struct {
	length:          int,
	start, end:      int, // the selection; equal = the caret
	backward:        bool, // the caret is at `start`
	visible_start, visible_end: int,
}

// All callbacks are required and get `data`. They run on the main thread, outside of other callbacks. Slices and strings come from `allocator`.
Accessible_Source :: struct {
	data:           rawptr,
	root:           proc(data: rawptr, allocator := context.temp_allocator) -> []Accessible_Id, // the top elements
	describe:       proc(data: rawptr, id: Accessible_Id) -> (Accessible, bool), // false: the node is gone
	text_of:        proc(data: rawptr, id: Accessible_Id, what: Accessible_String, allocator := context.temp_allocator) -> string,
	parent:         proc(data: rawptr, id: Accessible_Id) -> Accessible_Id, // 0 = the window
	related:        proc(data: rawptr, id: Accessible_Id, relation: Accessible_Relation, allocator := context.temp_allocator) -> []Accessible_Id,
	hit:            proc(data: rawptr, pos: Vec2) -> Accessible_Id,
	focus:          proc(data: rawptr) -> Accessible_Id,
	act:            proc(data: rawptr, id: Accessible_Id, action: Accessible_Action) -> bool, // may only start it

	// For nodes with Has_Text
	text_info:      proc(data: rawptr, id: Accessible_Id) -> Accessible_Text_Info,
	text_slice:     proc(data: rawptr, id: Accessible_Id, start, end: int, allocator := context.temp_allocator) -> string16,
	text_line_at:   proc(data: rawptr, id: Accessible_Id, offset: int) -> int,
	text_line:      proc(data: rawptr, id: Accessible_Id, line: int) -> (start, end: int, ok: bool),
	text_bounds:    proc(data: rawptr, id: Accessible_Id, start, end: int) -> (Rect, bool), // false: not on the screen
	text_offset_at: proc(data: rawptr, id: Accessible_Id, pos: Vec2) -> (int, bool),
	text_select:    proc(data: rawptr, id: Accessible_Id, start, end: int) -> bool,
	text_replace:   proc(data: rawptr, id: Accessible_Id, text: string16, all: bool) -> bool, // the selection, or everything
}

Accessible_Event :: enum u8 {
	Focus,
	Name,
	Value,     // also the text of a text field
	Selection, // of the text
	Selected_Items,
	State,     // checked or pressed
	Expanded,
	Collapsed,
	Layout,    // children came or went
}
