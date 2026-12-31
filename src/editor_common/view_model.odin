// Ported from vscode/src/vs/editor/common/viewModel.ts (MIT)
//
// The interfaces `IViewModel` and `IViewLayout` have one implementation each and are used directly: `^View_Model`
// (view_model_impl.odin) and `^View_Layout` (view_layout.odin).
package editor_common

import "core:math"
import "core:slice"
import "core:strings"
import "hc:base"

Editor_Whitespace :: struct {
	id:                string, // borrowed from the layout
	after_line_number: int,
	height:            f64,
}

// Only valid inside the callback of view_layout_change_whitespace.
Whitespace_Change_Accessor :: struct {
	data:                  rawptr,
	// Returns an id that is borrowed until the whitespace is removed.
	insert_whitespace:     proc(data: rawptr, after_line_number, ordinal: int, height_in_px, min_width: f64) -> string,
	change_one_whitespace: proc(data: rawptr, id: string, new_after_line_number: int, new_height: f64),
	remove_whitespace:     proc(data: rawptr, id: string),
}

Line_Height_Change_Accessor :: struct {
	data:                                rawptr,
	insert_or_change_custom_line_height: proc(data: rawptr, decoration_id: string, start_line_number, end_line_number: int, line_height: f64),
	remove_custom_line_height:           proc(data: rawptr, decoration_id: string),
}

Partial_View_Lines_Viewport_Data :: struct {
	big_numbers_delta:                    f64, // subtract it from the offsets below to get real positions
	start_line_number:                    int,
	end_line_number:                      int,
	relative_vertical_offset:             []f64, // [i] is the top of line start_line_number + i
	centered_line_number:                 int,
	completely_visible_start_line_number: int,
	completely_visible_end_line_number:   int,
	line_height:                          f64,
}

View_Whitespace_Viewport_Data :: struct {
	id:                string, // borrowed from the layout
	after_line_number: int,
	vertical_offset:   f64,
	height:            f64,
}

Viewport :: struct {
	top:    f64,
	left:   f64,
	width:  f64,
	height: f64,
}

// Cuts off fractions.
viewport_create :: proc(top, left, width, height: f64) -> Viewport {
	return {math.trunc(top), math.trunc(left), math.trunc(width), math.trunc(height)}
}

Minimap_Lines_Rendering_Data :: struct {
	tab_size: int,
	data:     []Maybe(View_Line_Data), // nil for lines that were not needed
}

View_Line_Data :: struct {
	content:                     string16,
	continues_with_wrapped_line: bool, // the next view line belongs to the same model line
	min_column:                  int,
	max_column:                  int,
	start_visible_column:        int, // of the first character, for tabs in wrapped lines
	tokens:                      View_Line_Tokens,
	inline_decorations:          []Inline_Decoration, // injected text; nil = none
}

View_Line_Rendering_Data :: struct {
	min_column:                  int,
	max_column:                  int,
	content:                     string16,
	continues_with_wrapped_line: bool,
	contains_rtl:                bool,
	is_basic_ascii:              bool, // only U+0020 to U+007E and tabs
	tokens:                      View_Line_Tokens,
	inline_decorations:          []Inline_Decoration,
	tab_size:                    int,
	start_visible_column:        int,
	text_direction:              Text_Direction,
	has_variable_fonts:          bool,
}

view_line_rendering_data_create :: proc(
	min_column, max_column: int,
	content: string16,
	continues_with_wrapped_line, might_contain_rtl, might_contain_non_basic_ascii: bool,
	tokens: View_Line_Tokens,
	inline_decorations: []Inline_Decoration,
	tab_size, start_visible_column: int,
	text_direction: Text_Direction,
	has_variable_fonts: bool,
) -> View_Line_Rendering_Data {
	is_basic_ascii := view_line_rendering_data_is_basic_ascii(content, might_contain_non_basic_ascii)
	return {
		min_column = min_column,
		max_column = max_column,
		content = content,
		continues_with_wrapped_line = continues_with_wrapped_line,
		is_basic_ascii = is_basic_ascii,
		contains_rtl = view_line_rendering_data_contains_rtl(content, is_basic_ascii, might_contain_rtl),
		tokens = tokens,
		inline_decorations = inline_decorations,
		tab_size = tab_size,
		start_visible_column = start_visible_column,
		text_direction = text_direction,
		has_variable_fonts = has_variable_fonts,
	}
}

view_line_rendering_data_is_basic_ascii :: proc(line_content: string16, might_contain_non_basic_ascii: bool) -> bool {
	return !might_contain_non_basic_ascii || base.is_basic_ascii(line_content)
}

view_line_rendering_data_contains_rtl :: proc(line_content: string16, is_basic_ascii, might_contain_rtl: bool) -> bool {
	return !is_basic_ascii && might_contain_rtl && base.contains_rtl(line_content)
}

View_Model_Decoration :: struct {
	range:   Range, // in view coordinates
	options: ^Model_Decoration_Options,
}

Overview_Ruler_Decorations_Group :: struct {
	color:   string,
	z_index: int,
	data:    [dynamic]int, // triples of lane, start line number, end line number
}

overview_ruler_decorations_group_compare_by_rendering_props :: proc(a, b: Overview_Ruler_Decorations_Group) -> int {
	if a.z_index != b.z_index do return a.z_index - b.z_index
	return strings.compare(a.color, b.color)
}

overview_ruler_decorations_group_equals :: proc(a, b: Overview_Ruler_Decorations_Group) -> bool {
	return a.color == b.color && a.z_index == b.z_index && slice.equal(a.data[:], b.data[:])
}

overview_ruler_decorations_group_equals_arr :: proc(a, b: []Overview_Ruler_Decorations_Group) -> bool {
	if len(a) != len(b) do return false
	for g, i in a do if !overview_ruler_decorations_group_equals(g, b[i]) do return false
	return true
}
