// Ported from vscode/src/vs/editor/common/viewModel/screenReaderSimpleModel.ts (MIT)
package editor_common

// What the text for a screen reader is read from (`ISimpleModel`). See view_model_as_screen_reader_simple_model.
Screen_Reader_Simple_Model :: struct {
	data:                      rawptr,
	// Owned by the caller.
	get_line_content:          proc(data: rawptr, line_number: int, allocator := context.allocator) -> string16,
	get_line_count:            proc(data: rawptr) -> int,
	get_line_max_column:       proc(data: rawptr, line_number: int) -> int,
	// Owned by the caller.
	get_value_in_range:        proc(data: rawptr, range: Range, eol: End_Of_Line_Preference, allocator := context.allocator) -> string16,
	get_value_length_in_range: proc(data: rawptr, range: Range, eol: End_Of_Line_Preference) -> int,
	modify_position:           proc(data: rawptr, position: Position, offset: int) -> Position,
}
