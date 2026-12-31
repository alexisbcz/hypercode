// Ported from vscode/src/vs/editor/common/modelLineProjectionData.ts (MIT)
package editor_common

import "core:fmt"

// How a model line with injected text is split into view lines. Offsets are 0-based UTF-16 units.
//
//	input:                 the model line
//	input with injections: the model line with injected text
//	output:                view lines, where all but the first start with the wrapped text indent
//
// Made by a Line_Breaks_Computer; free it with model_line_projection_data_destroy and the allocator it was made with.
Model_Line_Projection_Data :: struct {
	injection_offsets:            []int, // nil = no injected text
	injection_options:            []^Injected_Text_Options, // borrowed from the decorations; same length
	break_offsets:                []int, // ends of the output lines, in the input with injections
	break_offsets_visible_column: []f64, // wrong for lines with injected text, where nothing reads it
	wrapped_text_indent_length:   int,
}

model_line_projection_data_destroy :: proc(d: ^Model_Line_Projection_Data, allocator := context.allocator) {
	if d == nil do return
	delete(d.injection_offsets, allocator)
	delete(d.injection_options, allocator)
	delete(d.break_offsets, allocator)
	delete(d.break_offsets_visible_column, allocator)
	free(d, allocator)
}

model_line_projection_data_get_output_line_count :: proc(d: ^Model_Line_Projection_Data) -> int {
	return len(d.break_offsets)
}

model_line_projection_data_get_min_output_offset :: proc(d: ^Model_Line_Projection_Data, output_line_index: int) -> int {
	return d.wrapped_text_indent_length if output_line_index > 0 else 0
}

model_line_projection_data_get_line_length :: proc(d: ^Model_Line_Projection_Data, output_line_index: int) -> int {
	// These offsets are in the input with injections.
	start := d.break_offsets[output_line_index - 1] if output_line_index > 0 else 0
	length := d.break_offsets[output_line_index] - start
	if output_line_index > 0 do length += d.wrapped_text_indent_length
	return length
}

model_line_projection_data_get_max_output_offset :: proc(d: ^Model_Line_Projection_Data, output_line_index: int) -> int {
	return model_line_projection_data_get_line_length(d, output_line_index)
}

model_line_projection_data_translate_to_input_offset :: proc(d: ^Model_Line_Projection_Data, output_line_index, output_offset: int) -> int {
	offset := output_position_to_offset_with_injections(d, output_line_index, output_offset)
	for injection_offset, i in d.injection_offsets {
		if offset <= injection_offset do break
		length := len(d.injection_options[i].content)
		if offset < injection_offset + length {
			// Inside injected text.
			offset = injection_offset
		} else {
			offset -= length
		}
	}
	return offset
}

model_line_projection_data_translate_to_output_position :: proc(d: ^Model_Line_Projection_Data, input_offset: int, affinity := Position_Affinity.None) -> Output_Position {
	offset := input_offset
	for injection_offset, i in d.injection_offsets {
		if input_offset < injection_offset do break
		if affinity != .Right && input_offset == injection_offset do break
		offset += len(d.injection_options[i].content)
	}
	return offset_with_injections_to_output_position(d, offset, affinity)
}

@(private = "file")
offset_with_injections_to_output_position :: proc(d: ^Model_Line_Projection_Data, offset: int, affinity: Position_Affinity) -> Output_Position {
	low, high := 0, len(d.break_offsets) - 1
	mid, mid_start := 0, 0
	for low <= high {
		mid = low + (high - low) / 2
		mid_stop := d.break_offsets[mid]
		mid_start = d.break_offsets[mid - 1] if mid > 0 else 0
		if affinity == .Left {
			if offset <= mid_start do high = mid - 1
			else if offset > mid_stop do low = mid + 1
			else do break
		} else {
			if offset < mid_start do high = mid - 1
			else if offset >= mid_stop do low = mid + 1
			else do break
		}
	}
	output_offset := offset - mid_start
	if mid > 0 do output_offset += d.wrapped_text_indent_length
	return {mid, output_offset}
}

model_line_projection_data_normalize_output_position :: proc(
	d: ^Model_Line_Projection_Data,
	output_line_index, output_offset: int,
	affinity: Position_Affinity,
) -> Output_Position {
	if d.injection_offsets != nil {
		offset := output_position_to_offset_with_injections(d, output_line_index, output_offset)
		normalized := normalize_offset_around_injections(d, offset, affinity)
		// Only change the position if the injected text does.
		if normalized != offset do return offset_with_injections_to_output_position(d, normalized, affinity)
	}

	#partial switch affinity {
	case .Left:
		if output_line_index > 0 && output_offset == model_line_projection_data_get_min_output_offset(d, output_line_index) {
			return {output_line_index - 1, model_line_projection_data_get_max_output_offset(d, output_line_index - 1)}
		}
	case .Right:
		last := model_line_projection_data_get_output_line_count(d) - 1
		if output_line_index < last && output_offset == model_line_projection_data_get_max_output_offset(d, output_line_index) {
			return {output_line_index + 1, model_line_projection_data_get_min_output_offset(d, output_line_index + 1)}
		}
	}
	return {output_line_index, output_offset}
}

@(private = "file")
output_position_to_offset_with_injections :: proc(d: ^Model_Line_Projection_Data, output_line_index, output_offset: int) -> int {
	if output_line_index == 0 do return output_offset
	return d.break_offsets[output_line_index - 1] + max(0, output_offset - d.wrapped_text_indent_length)
}

@(private = "file")
normalize_offset_around_injections :: proc(d: ^Model_Line_Projection_Data, offset: int, affinity: Position_Affinity) -> int {
	injected, ok := get_injected_text_at_offset(d, offset)
	if !ok do return offset

	index := injected.index
	switch affinity {
	case .None:
		if offset == injected.offset + injected.length && has_right_cursor_stop(d.injection_options[index].cursor_stops) {
			return injected.offset + injected.length
		}
		result := injected.offset
		if has_left_cursor_stop(d.injection_options[index].cursor_stops) do return result
		// Look for the closest cursor stop to the left among the injected texts at the same place.
		for i := index - 1; i >= 0 && d.injection_offsets[i] == d.injection_offsets[index]; i -= 1 {
			if has_right_cursor_stop(d.injection_options[i].cursor_stops) do break
			result -= len(d.injection_options[i].content)
			if has_left_cursor_stop(d.injection_options[i].cursor_stops) do break
		}
		return result
	case .Right, .Right_Of_Injected_Text:
		result := injected.offset + injected.length
		for i := index; i + 1 < len(d.injection_offsets) && d.injection_offsets[i + 1] == d.injection_offsets[i]; i += 1 {
			result += len(d.injection_options[i + 1].content)
		}
		return result
	case .Left, .Left_Of_Injected_Text:
		result := injected.offset
		for i := index; i - 1 >= 0 && d.injection_offsets[i - 1] == d.injection_offsets[i]; i -= 1 {
			result -= len(d.injection_options[i - 1].content)
		}
		return result
	}
	unreachable()
}

Injected_Text :: struct {
	options: ^Injected_Text_Options, // borrowed from the decoration
}

model_line_projection_data_get_injected_text :: proc(d: ^Model_Line_Projection_Data, output_line_index, output_offset: int) -> Maybe(Injected_Text) {
	injected, ok := get_injected_text_at_offset(d, output_position_to_offset_with_injections(d, output_line_index, output_offset))
	if !ok do return nil
	return Injected_Text{d.injection_options[injected.index]}
}

@(private = "file")
Injected_At_Offset :: struct {
	index:  int,
	offset: int, // in the input with injections
	length: int,
}

@(private = "file")
get_injected_text_at_offset :: proc(d: ^Model_Line_Projection_Data, offset: int) -> (result: Injected_At_Offset, ok: bool) {
	total_length_before := 0
	for injection_offset, i in d.injection_offsets {
		length := len(d.injection_options[i].content)
		start := injection_offset + total_length_before
		if start > offset do break // all later ones have a larger offset
		if offset <= start + length do return {i, start, length}, true
		total_length_before += length
	}
	return
}

@(private = "file")
has_right_cursor_stop :: proc(stops: Injected_Text_Cursor_Stops) -> bool {return stops == .Right || stops == .Both}

@(private = "file")
has_left_cursor_stop :: proc(stops: Injected_Text_Cursor_Stops) -> bool {return stops == .Left || stops == .Both}

Output_Position :: struct {
	output_line_index: int,
	output_offset:     int,
}

output_position_to_string :: proc(p: Output_Position, allocator := context.allocator) -> string {
	return fmt.aprintf("%d:%d", p.output_line_index, p.output_offset, allocator = allocator)
}

output_position_to_position :: proc(p: Output_Position, base_line_number: int) -> Position {
	return {base_line_number + p.output_line_index, p.output_offset + 1}
}

// Where a computer reads the lines it was asked for. Results are borrowed until the next call.
Line_Breaks_Computer_Context :: struct {
	data:                   rawptr,
	get_line_content:       proc(data: rawptr, line_number: int) -> string16,
	get_line_injected_text: proc(data: rawptr, line_number: int) -> []Line_Injected_Text,
}

Line_Breaks_Computer_Factory :: struct {
	data:                        rawptr,
	create_line_breaks_computer: proc(
		data: rawptr,
		line_context: Line_Breaks_Computer_Context,
		font_info: Font_Info,
		tab_size, wrapping_column: int,
		wrapping_indent: Wrapping_Indent,
		word_break: Word_Break,
		wrap_on_escaped_line_feeds, use_two_cell_fullwidth_characters: bool,
	) -> Line_Breaks_Computer,
}

// Call add_request for every line, then finalize once, which also frees the computer.
Line_Breaks_Computer :: struct {
	data:        rawptr,
	// Takes over `previous_line_break_data` (nil if there is none), which may come back changed.
	add_request: proc(data: rawptr, line_number: int, previous_line_break_data: ^Model_Line_Projection_Data),
	// One result per request; nil for a line that is not wrapped and has no injected text. The slice comes from `allocator`,
	// the results from the allocator that was current when the computer was created.
	finalize:    proc(data: rawptr, allocator := context.allocator) -> []^Model_Line_Projection_Data,
}
