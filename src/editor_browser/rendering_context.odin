// Ported from vscode/src/vs/editor/browser/view/renderingContext.ts (MIT)
//
// `IViewLines` has one implementation, `^View_Lines` (view_lines.odin); the GPU lines are not ported. Results are allocated with the
// given allocator, by default the temporary one: they are for the running frame.
package editor_browser

import "core:math"
import ec "hc:editor_common"

// Where the lines are. Passed by pointer to View_Part.render; a ^Rendering_Context can be passed too.
Restricted_Rendering_Context :: struct {
	viewport_data:     ^ec.Viewport_Data,
	scroll_width:      f64,
	scroll_height:     f64,
	visible_range:     ec.Range,
	big_numbers_delta: f64,
	scroll_top:        f64,
	scroll_left:       f64,
	viewport_width:    f64,
	viewport_height:   f64,
	view_layout:       ^ec.View_Layout,
}

// Can also measure text.
Rendering_Context :: struct {
	using restricted: Restricted_Rendering_Context,
	view_lines:       ^View_Lines,
}

Lines_Visible_Ranges_Request :: struct {
	range:             ec.Range,
	include_new_lines: bool,
}

rendering_context_create :: proc(view_layout: ^ec.View_Layout, viewport_data: ^ec.Viewport_Data, view_lines: ^View_Lines) -> Rendering_Context {
	info := ec.view_layout_get_current_viewport(view_layout)
	return {
		restricted = {
			viewport_data = viewport_data,
			scroll_width = ec.view_layout_get_scroll_width(view_layout),
			scroll_height = ec.view_layout_get_scroll_height(view_layout),
			visible_range = viewport_data.visible_range,
			big_numbers_delta = viewport_data.big_numbers_delta,
			scroll_top = info.top,
			scroll_left = info.left,
			viewport_width = info.width,
			viewport_height = info.height,
			view_layout = view_layout,
		},
		view_lines = view_lines,
	}
}

rendering_context_get_scrolled_top_from_absolute_top :: proc(c: ^Restricted_Rendering_Context, absolute_top: f64) -> f64 {
	return absolute_top - c.scroll_top
}

rendering_context_get_vertical_offset_for_line_number :: proc(c: ^Restricted_Rendering_Context, line_number: int, include_view_zones := false) -> f64 {
	return ec.view_layout_get_vertical_offset_for_line_number(c.view_layout, line_number, include_view_zones)
}

rendering_context_get_vertical_offset_after_line_number :: proc(c: ^Restricted_Rendering_Context, line_number: int, include_view_zones := false) -> f64 {
	return ec.view_layout_get_vertical_offset_after_line_number(c.view_layout, line_number, include_view_zones)
}

rendering_context_get_line_height_for_line_number :: proc(c: ^Restricted_Rendering_Context, line_number: int) -> f64 {
	return ec.view_layout_get_line_height_for_line_number(c.view_layout, line_number)
}

// Borrowed until the decorations or the viewport change.
rendering_context_get_decorations_in_viewport :: proc(c: ^Restricted_Rendering_Context) -> []ec.View_Model_Decoration {
	return ec.viewport_data_get_decorations_in_viewport(c.viewport_data)
}

// nil = nothing of the range is rendered.
rendering_context_lines_visible_ranges_for_range :: proc(
	c: ^Rendering_Context,
	range: ec.Range,
	include_new_lines: bool,
	allocator := context.temp_allocator,
) -> []Line_Visible_Ranges {
	return view_lines_lines_visible_ranges_for_range(c.view_lines, range, include_new_lines, allocator)
}

rendering_context_lines_visible_ranges_for_ranges :: proc(
	c: ^Rendering_Context,
	requests: []Lines_Visible_Ranges_Request,
	allocator := context.temp_allocator,
) -> [][]Line_Visible_Ranges {
	result := make([][]Line_Visible_Ranges, len(requests), allocator)
	for r, i in requests do result[i] = view_lines_lines_visible_ranges_for_range(c.view_lines, r.range, r.include_new_lines, allocator)
	return result
}

rendering_context_visible_range_for_position :: proc(c: ^Rendering_Context, position: ec.Position) -> Maybe(Horizontal_Position) {
	return view_lines_visible_range_for_position(c.view_lines, position)
}

Line_Visible_Ranges :: struct {
	outside_rendered_line:  bool,
	line_number:            int,
	ranges:                 []Horizontal_Range,
	continues_on_next_line: bool, // the requested range does not end in this line
}

// The one with the smallest line number.
line_visible_ranges_first_line :: proc(ranges: []Line_Visible_Ranges) -> Maybe(Line_Visible_Ranges) {
	if len(ranges) == 0 do return nil
	result := ranges[0]
	for r in ranges[1:] do if r.line_number < result.line_number do result = r
	return result
}

// The one with the largest line number.
line_visible_ranges_last_line :: proc(ranges: []Line_Visible_Ranges) -> Maybe(Line_Visible_Ranges) {
	if len(ranges) == 0 do return nil
	result := ranges[0]
	for r in ranges[1:] do if r.line_number > result.line_number do result = r
	return result
}

// Rounded to whole pixels.
Horizontal_Range :: struct {
	left:  f64,
	width: f64,
}

// Math.round: halves go up.
@(private = "file")
js_round :: proc(x: f64) -> f64 {return math.floor(x + 0.5)}

horizontal_range_create :: proc(left, width: f64) -> Horizontal_Range {return {js_round(left), js_round(width)}}

horizontal_range_from :: proc(ranges: []Float_Horizontal_Range, allocator := context.temp_allocator) -> []Horizontal_Range {
	result := make([]Horizontal_Range, len(ranges), allocator)
	for r, i in ranges do result[i] = horizontal_range_create(r.left, r.width)
	return result
}

Float_Horizontal_Range :: struct {
	left:  f64,
	width: f64,
}

float_horizontal_range_compare :: proc(a, b: Float_Horizontal_Range) -> f64 {return a.left - b.left}

Horizontal_Position :: struct {
	outside_rendered_line: bool,
	left:                  f64, // rounded
	original_left:         f64,
}

horizontal_position_create :: proc(outside_rendered_line: bool, left: f64) -> Horizontal_Position {
	return {outside_rendered_line, js_round(left), left}
}

Visible_Ranges :: struct {
	outside_rendered_line: bool,
	ranges:                []Float_Horizontal_Range,
}
