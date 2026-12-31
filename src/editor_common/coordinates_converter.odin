// Ported from vscode/src/vs/editor/common/coordinatesConverter.ts (MIT)
package editor_common

// Converts between model and view positions. Implemented by the view model and by identity_coordinates_converter.
// Upstream's default for `affinity` is None.
Coordinates_Converter :: struct {
	data:                                    rawptr,
	convert_view_position_to_model_position: proc(data: rawptr, view_position: Position) -> Position,
	convert_view_range_to_model_range:       proc(data: rawptr, view_range: Range) -> Range,
	validate_view_position:                  proc(data: rawptr, view_position, expected_model_position: Position) -> Position,
	validate_view_range:                     proc(data: rawptr, view_range, expected_model_range: Range) -> Range,
	// With `allow_zero_line_number` a position above the first visible line gives line 0; with `below_hidden_ranges` a hidden
	// position goes to the next visible line instead of the previous one.
	convert_model_position_to_view_position: proc(data: rawptr, model_position: Position, affinity := Position_Affinity.None, allow_zero_line_number := false, below_hidden_ranges := false) -> Position,
	// `affinity` is only used for an empty range.
	convert_model_range_to_view_range:       proc(data: rawptr, model_range: Range, affinity := Position_Affinity.Left) -> Range,
	model_position_is_visible:               proc(data: rawptr, model_position: Position) -> bool,
	get_model_line_view_line_count:          proc(data: rawptr, model_line_number: int) -> int,
	get_view_line_number_of_model_position:  proc(data: rawptr, model_line_number, model_column: int) -> int,
}

// `IdentityCoordinatesConverter`: view and model positions are the same. Valid while the model lives.
identity_coordinates_converter :: proc(model: ^Text_Model) -> Coordinates_Converter {
	return {
		data = model,
		convert_view_position_to_model_position = proc(data: rawptr, view_position: Position) -> Position {
			return text_model_validate_position(cast(^Text_Model)data, view_position)
		},
		convert_view_range_to_model_range = proc(data: rawptr, view_range: Range) -> Range {
			return text_model_validate_range(cast(^Text_Model)data, view_range)
		},
		validate_view_position = proc(data: rawptr, _, expected_model_position: Position) -> Position {
			return text_model_validate_position(cast(^Text_Model)data, expected_model_position)
		},
		validate_view_range = proc(data: rawptr, _, expected_model_range: Range) -> Range {
			return text_model_validate_range(cast(^Text_Model)data, expected_model_range)
		},
		convert_model_position_to_view_position = proc(data: rawptr, model_position: Position, _: Position_Affinity, _, _: bool) -> Position {
			return text_model_validate_position(cast(^Text_Model)data, model_position)
		},
		convert_model_range_to_view_range = proc(data: rawptr, model_range: Range, _: Position_Affinity) -> Range {
			return text_model_validate_range(cast(^Text_Model)data, model_range)
		},
		model_position_is_visible = proc(data: rawptr, model_position: Position) -> bool {
			line := model_position.line_number
			return line >= 1 && line <= text_model_get_line_count(cast(^Text_Model)data)
		},
		get_model_line_view_line_count = proc(_: rawptr, _: int) -> int {return 1},
		get_view_line_number_of_model_position = proc(_: rawptr, model_line_number, _: int) -> int {return model_line_number},
	}
}
