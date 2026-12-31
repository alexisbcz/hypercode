// Ported from vscode/src/vs/editor/common/core/text/textLength.ts (MIT)
package editor_common

import "hc:base"

// A non-negative length of text in lines and columns.
Text_Length :: struct {
	line_count:   int,
	column_count: int, // of the last line
}

// Zero if `end` is before `start`.
text_length_length_diff_non_negative :: proc(start, end: Text_Length) -> Text_Length {
	if text_length_is_less_than(end, start) do return {}
	if start.line_count == end.line_count do return {0, end.column_count - start.column_count}
	return {end.line_count - start.line_count, end.column_count}
}

text_length_between_positions :: proc(a, b: Position) -> Text_Length {
	if a.line_number == b.line_number do return {0, b.column - a.column}
	return {b.line_number - a.line_number, b.column - 1}
}

text_length_from_position :: proc(p: Position) -> Text_Length {return {p.line_number - 1, p.column - 1}}

text_length_of_range :: proc(range: Range) -> Text_Length {
	return text_length_between_positions(range_get_start_position(range), range_get_end_position(range))
}

// Only \n counts as a line break.
text_length_of_text :: proc(text: string16) -> (length: Text_Length) {
	for u in base.text_units(text) {
		if u == '\n' {
			length.line_count += 1
			length.column_count = 0
		} else {
			length.column_count += 1
		}
	}
	return
}

text_length_is_zero :: proc(l: Text_Length) -> bool {return l == {}}

text_length_compare :: proc(a, b: Text_Length) -> int {
	if a.line_count != b.line_count do return a.line_count - b.line_count
	return a.column_count - b.column_count
}

text_length_is_less_than :: proc(a, b: Text_Length) -> bool {return text_length_compare(a, b) < 0}

text_length_is_greater_than :: proc(a, b: Text_Length) -> bool {return text_length_compare(a, b) > 0}

text_length_is_greater_than_or_equal_to :: proc(a, b: Text_Length) -> bool {return text_length_compare(a, b) >= 0}

text_length_equals :: proc(a, b: Text_Length) -> bool {return a == b}

text_length_add :: proc(a, b: Text_Length) -> Text_Length {
	if b.line_count == 0 do return {a.line_count, a.column_count + b.column_count}
	return {a.line_count + b.line_count, b.column_count}
}

text_length_create_range :: proc(l: Text_Length, start_position: Position) -> Range {
	return range_from_positions(start_position, text_length_add_to_position(l, start_position))
}

text_length_to_range :: proc(l: Text_Length) -> Range {return {1, 1, l.line_count + 1, l.column_count + 1}}

text_length_to_line_range :: proc(l: Text_Length) -> Line_Range {return line_range_of_length(1, l.line_count + 1)}

text_length_add_to_position :: proc(l: Text_Length, p: Position) -> Position {
	if l.line_count == 0 do return {p.line_number, p.column + l.column_count}
	return {p.line_number + l.line_count, l.column_count + 1}
}

text_length_add_to_range :: proc(l: Text_Length, range: Range) -> Range {
	return range_from_positions(
		text_length_add_to_position(l, range_get_start_position(range)),
		text_length_add_to_position(l, range_get_end_position(range)),
	)
}
