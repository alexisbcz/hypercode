// Ported from vscode/src/vs/editor/common/viewLayout/viewLinesViewportData.ts (MIT)
package editor_common

import "core:math"

// Contains all data needed to render at a specific viewport. Slices are borrowed from the arguments of viewport_data_create.
Viewport_Data :: struct {
	selections:               []Selection,
	start_line_number:        int, // the line number at which to start rendering (inclusive)
	end_line_number:          int, // the line number at which to end rendering (inclusive)
	relative_vertical_offset: []f64, // [i] is the `top` position for line at `i` + `start_line_number`
	visible_range:            Range, // (start_line_number,1) -> (end_line_number,max_column(end_line_number))
	big_numbers_delta:        f64, // value to be subtracted from `scroll_top` (in order to vertical offset numbers < 1MM)
	whitespace_viewport_data: []View_Whitespace_Viewport_Data, // positioning information about gaps whitespace
	line_height:              f64,
	model:                    ^View_Model,
}

viewport_data_create :: proc(
	selections: []Selection,
	partial_data: Partial_View_Lines_Viewport_Data,
	whitespace_viewport_data: []View_Whitespace_Viewport_Data,
	model: ^View_Model,
) -> Viewport_Data {
	return {
		selections = selections,
		start_line_number = partial_data.start_line_number,
		end_line_number = partial_data.end_line_number,
		relative_vertical_offset = partial_data.relative_vertical_offset,
		big_numbers_delta = math.trunc(partial_data.big_numbers_delta),
		line_height = math.trunc(partial_data.line_height),
		whitespace_viewport_data = whitespace_viewport_data,
		model = model,
		visible_range = range_create(
			partial_data.start_line_number,
			view_model_get_line_min_column(model, partial_data.start_line_number),
			partial_data.end_line_number,
			view_model_get_line_max_column(model, partial_data.end_line_number),
		),
	}
}

// See view_model_get_viewport_view_line_rendering_data about the lifetime.
viewport_data_get_view_line_rendering_data :: proc(
	d: ^Viewport_Data,
	line_number: int,
	allocator := context.allocator,
) -> View_Line_Rendering_Data {
	return view_model_get_viewport_view_line_rendering_data(d.model, d.visible_range, line_number, allocator)
}

viewport_data_get_view_line_continues_with_wrapped_line :: proc(d: ^Viewport_Data, line_number: int) -> bool {
	return view_model_get_view_line_continues_with_wrapped_line(d.model, line_number)
}

// Borrowed until the decorations or the viewport change.
viewport_data_get_decorations_in_viewport :: proc(d: ^Viewport_Data) -> []View_Model_Decoration {
	return view_model_get_decorations_in_viewport(d.model, d.visible_range)
}
