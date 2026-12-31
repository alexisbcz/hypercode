// Ported from vscode/src/vs/platform/quickinput/common/quickInput.ts (MIT)
package platform_ui

import "hc:base"
import "hc:dom"
import "hc:base_ui"

// #region Items

Quick_Item_Type :: enum u8 {
	Item,
	Separator, // uses label, description, aria_label, buttons and tooltip
}

Quick_Icon_Path :: struct {
	dark:  base.Uri,
	light: Maybe(base.Uri),
}

Quick_Item_Tooltip :: union {
	string,
	base.Markdown_String,
}

// Offsets in the texts of the item, icons included.
Quick_Pick_Highlights :: struct {
	label, description, detail: []base.Match,
}

// An entry of a quick pick, identified by its address. Everything is borrowed; see quick_pick_set_items for how long.
Quick_Pick_Item :: struct {
	type:           Quick_Item_Type,
	id:             string,
	label:          string16,
	aria_label:     string,
	description:    string16,
	detail:         string16, // the second line
	italic:         bool,
	strikethrough:  bool,
	icon_classes:   []string, // of the label
	icon_path:      Maybe(Quick_Icon_Path),
	icon_class:     string, // of the icon in front of the label
	draw_icon:      proc(item: ^Quick_Pick_Item, el: ^dom.Element), // instead: fills the empty element of 16 pixels in front of the label
	icon_color:     string, // id of a theme color for the icon of an item without the focus
	highlights:     Quick_Pick_Highlights, // until the list is filtered
	buttons:        []^Quick_Input_Button,
	disabled:       bool, // with check boxes: the check box is disabled
	ignore_icons:   bool, // shows `$(zap)` as text. Set it for texts that are not under your control, such as file names
	tooltip:        Quick_Item_Tooltip,
	keybinding:     Maybe(base.Resolved_Keybinding), // that runs the item without the picker
	picked:         bool, // checked when the picker opens
	always_show:    bool, // whatever the filter
	not_pickable:   bool, // with check boxes: has none
	resource:       Maybe(base.Uri), // for scoring by path
	data:           rawptr, // for the owner
}

Quick_Input_Button_Location :: enum u8 {
	Title,
	Inline, // to the right of the input box
	Input, // at the far end inside the input box
}

// Identified by its address. Borrowed as long as it is set.
Quick_Input_Button :: struct {
	icon_path:      Maybe(Quick_Icon_Path), // or icon_class
	icon_class:     string,
	tooltip:        string,
	always_visible: bool, // else only while the mouse is over the item
	location:       Quick_Input_Button_Location, // not used for buttons of items
	is_toggle:      bool,
	checked:        bool, // of a toggle; changes when the user clicks it
	label:          string, // shown in the overflow menu
	secondary:      bool, // in the overflow menu; not used for buttons inside the input box
	data:           rawptr, // for the owner
}

Quick_Pick_Item_Button_Event :: struct {
	button: ^Quick_Input_Button,
	item:   ^Quick_Pick_Item, // or the separator
}

// #endregion

Key_Mods :: struct {
	ctrl_cmd, alt, shift: bool,
}

is_key_modified :: proc(m: Key_Mods) -> bool {return m.ctrl_cmd || m.alt || m.shift}

// The keybindings that opened the picker: letting go of their modifier accepts the active item.
Quick_Navigate_Configuration :: struct {
	keybindings: []base.Resolved_Keybinding,
}

Quick_Input_Hide_Reason :: enum u8 {
	Other,
	Blur, // the focus moved away
	Gesture, // such as the Escape key
}

Quick_Input_Type :: enum u8 {
	Quick_Pick,
	Input_Box,
	Quick_Widget,
}

quick_input_type_to_string :: proc(type: Quick_Input_Type) -> string {
	switch type {
	case .Quick_Pick: return "quickPick"
	case .Input_Box: return "inputBox"
	case .Quick_Widget: return "quickWidget"
	}
	return ""
}

// Where the quick input is relative to its anchor. Overlay puts the input box on top of the anchor, which must be an element, and
// takes its width.
Quick_Input_Anchor_Position :: enum u8 {
	Above,
	Below,
	Overlay,
}

// Which item gets the focus when the items are set.
Item_Activation :: enum u8 {
	First,
	None,
	Second,
	Last,
}

Quick_Pick_Focus :: enum u8 {
	First,
	Second,
	Last,
	Next,
	Previous,
	Next_Page,
	Previous_Page,
	Next_Separator, // the first item of the next section
	Previous_Separator, // the first item of this section, or else of the previous one
}

Quick_Input_Ok_Button :: enum u8 {
	Default, // with check boxes
	Shown,
	Hidden,
}

Quick_Input_Alignment :: enum u8 {
	Top,
	Center,
	Custom,
}

Quick_Pick_Match_Mode :: enum u8 {
	Fuzzy,
	Contiguous,
}

// A set of items with what they need to live. The list keeps showing items while it closes, so they are counted.
@(private)
Quick_Item_Set :: struct {
	refs:   int,
	items:  []^Quick_Pick_Item, // owned slice
	data:   rawptr,
	drop:   proc(data: rawptr, items: []^Quick_Pick_Item),
}

@(private)
quick_item_set_create :: proc(items: []^Quick_Pick_Item, data: rawptr, drop: proc(data: rawptr, items: []^Quick_Pick_Item)) -> ^Quick_Item_Set {
	s := make_new(Quick_Item_Set)
	s.refs = 1
	s.items = make([]^Quick_Pick_Item, len(items), heap())
	copy(s.items, items)
	s.data, s.drop = data, drop
	return s
}

@(private)
quick_item_set_retain :: proc(s: ^Quick_Item_Set) -> ^Quick_Item_Set {
	if s != nil do s.refs += 1
	return s
}

// The items go in a later turn: a callback of one of them may be running.
@(private)
quick_item_set_release :: proc(s: ^Quick_Item_Set) {
	if s == nil do return
	s.refs -= 1
	if s.refs > 0 do return
	base.set_timeout(0, s, proc(data: rawptr) {
		s := (^Quick_Item_Set)(data)
		if s.drop != nil do s.drop(s.data, s.items)
		delete(s.items, heap())
		free(s, heap())
	})
}

// #region Fuzzy scorer

// The parts of an item for base's fuzzy scorer; temp allocator. "" = none.
quick_pick_item_path :: proc(item: ^Quick_Pick_Item) -> string {
	uri, ok := item.resource.?
	if !ok do return ""
	if uri.scheme == base.SCHEMAS_FILE do return base.uri_fs_path(uri, allocator = context.temp_allocator)
	return uri.path
}

// #endregion

// #region Styles

// CSS values, "" = none. Borrowed: they must outlive the quick input.
Quick_Input_Styles :: struct {
	quick_input_background:       string,
	quick_input_foreground:       string,
	quick_input_title_background: string,
	widget_border:                string,
	picker_group_border:          string,
	picker_group_foreground:      string,
	input_box:                    base_ui.Input_Box_Styles,
	toggle:                       base_ui.Toggle_Styles,
	count_badge:                  base_ui.Count_Badge_Styles,
	button:                       base_ui.Button_Styles,
	progress_bar:                 base_ui.Progress_Bar_Options,
	keybinding_label:             base_ui.Keybinding_Label_Styles,
	list:                         base_ui.List_Styles,
}

// #endregion
