// Ported from vscode/src/vs/editor/common/core/text/positionToOffsetImpl.ts (MIT)
package editor_common

import "hc:base"

// Converts between offsets and positions of a text. Lines end with \n or \r\n.
Position_Offset_Transformer :: struct {
	text:                        string16, // borrowed
	line_start_offset_by_line:   [dynamic]int,
	line_end_offset_by_line:     [dynamic]int, // without the line break
}

// `text` must outlive the transformer. Free with position_offset_transformer_destroy.
position_offset_transformer_init :: proc(t: ^Position_Offset_Transformer, text: string16, allocator := context.allocator) {
	t^ = {text = text}
	t.line_start_offset_by_line.allocator = allocator
	t.line_end_offset_by_line.allocator = allocator
	append(&t.line_start_offset_by_line, 0)
	units := base.text_units(text)
	for u, i in units {
		if u != '\n' do continue
		append(&t.line_start_offset_by_line, i + 1)
		append(&t.line_end_offset_by_line, i - 1 if i > 0 && units[i - 1] == '\r' else i)
	}
	append(&t.line_end_offset_by_line, len(text))
}

position_offset_transformer_destroy :: proc(t: ^Position_Offset_Transformer) {
	delete(t.line_start_offset_by_line)
	delete(t.line_end_offset_by_line)
	t^ = {}
}

// Positions outside of the text are moved to the closest one inside.
position_offset_transformer_get_offset :: proc(t: ^Position_Offset_Transformer, position: Position) -> int {
	p := validate_position(t, position)
	return t.line_start_offset_by_line[p.line_number - 1] + p.column - 1
}

@(private = "file")
validate_position :: proc(t: ^Position_Offset_Transformer, position: Position) -> Position {
	if position.line_number < 1 do return {1, 1}
	line_count := len(t.line_start_offset_by_line)
	if position.line_number > line_count do return {line_count, position_offset_transformer_get_line_length(t, line_count) + 1}
	if position.column < 1 do return {position.line_number, 1}
	line_length := position_offset_transformer_get_line_length(t, position.line_number)
	if position.column - 1 > line_length do return {position.line_number, line_length + 1}
	return position
}

position_offset_transformer_get_offset_range :: proc(t: ^Position_Offset_Transformer, range: Range) -> Offset_Range {
	return offset_range_create(
		position_offset_transformer_get_offset(t, range_get_start_position(range)),
		position_offset_transformer_get_offset(t, range_get_end_position(range)),
	)
}

// `offset` must not be negative.
position_offset_transformer_get_position :: proc(t: ^Position_Offset_Transformer, offset: int) -> Position {
	low, high := 0, len(t.line_start_offset_by_line) // the last line that starts at or before the offset
	for high - low > 1 {
		mid := low + (high - low) / 2
		if t.line_start_offset_by_line[mid] <= offset do low = mid
		else do high = mid
	}
	return {low + 1, offset - t.line_start_offset_by_line[low] + 1}
}

position_offset_transformer_get_range :: proc(t: ^Position_Offset_Transformer, r: Offset_Range) -> Range {
	return range_from_positions(position_offset_transformer_get_position(t, r.start), position_offset_transformer_get_position(t, r.end_exclusive))
}

position_offset_transformer_get_text_length :: proc(t: ^Position_Offset_Transformer, r: Offset_Range) -> Text_Length {
	return text_length_of_range(position_offset_transformer_get_range(t, r))
}

// `textLength`
position_offset_transformer_text_length :: proc(t: ^Position_Offset_Transformer) -> Text_Length {
	last := len(t.line_start_offset_by_line) - 1
	return {last, len(t.text) - t.line_start_offset_by_line[last]}
}

position_offset_transformer_get_line_length :: proc(t: ^Position_Offset_Transformer, line_number: int) -> int {
	return t.line_end_offset_by_line[line_number - 1] - t.line_start_offset_by_line[line_number - 1]
}
