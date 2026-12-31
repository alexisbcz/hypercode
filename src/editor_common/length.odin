// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/length.ts (MIT)
package editor_common

import "hc:base"

// A non-negative number of lines and, on the last of them, columns, in one integer that compares as expected. Upstream has room
// for a million columns, here there are 2^32.
Length :: distinct i64

LENGTH_ZERO :: Length(0)

@(private = "file")
FACTOR :: Length(1) << 32

to_length :: #force_inline proc "contextless" (line_count, column_count: int) -> Length {
	return Length(line_count) * FACTOR + Length(column_count)
}

// The end must be behind the start or equal to it.
length_diff :: proc "contextless" (start_line_count, start_column_count, end_line_count, end_column_count: int) -> Length {
	if start_line_count != end_line_count do return to_length(end_line_count - start_line_count, end_column_count)
	return to_length(0, end_column_count - start_column_count)
}

length_is_zero :: #force_inline proc "contextless" (length: Length) -> bool {return length == 0}

length_to_obj :: #force_inline proc "contextless" (length: Length) -> Text_Length {
	return {length_get_line_count(length), int(length & (FACTOR - 1))}
}

length_get_line_count :: #force_inline proc "contextless" (length: Length) -> int {return int(length >> 32)}

length_get_column_count_if_zero_line_count :: #force_inline proc "contextless" (length: Length) -> int {return int(length)}

length_add :: #force_inline proc "contextless" (l1, l2: Length) -> Length {
	if l2 >= FACTOR do return (l1 &~ (FACTOR - 1)) + l2
	return l1 + l2
}

// The length of the text between length1 and length2; zero if length2 is before length1.
length_diff_non_negative :: proc "contextless" (length1, length2: Length) -> Length {
	if length2 <= length1 do return LENGTH_ZERO
	a, b := length_to_obj(length1), length_to_obj(length2)
	return length_diff(a.line_count, a.column_count, b.line_count, b.column_count)
}

length_to_position :: proc "contextless" (length: Length) -> Position {
	l := length_to_obj(length)
	return {l.line_count + 1, l.column_count + 1}
}

position_to_length :: proc "contextless" (position: Position) -> Length {
	return to_length(position.line_number - 1, position.column - 1)
}

lengths_to_range :: proc "contextless" (length_start, length_end: Length) -> Range {
	s, e := length_to_obj(length_start), length_to_obj(length_end)
	return {s.line_count + 1, s.column_count + 1, e.line_count + 1, e.column_count + 1}
}

// The line breaks are "\r\n", "\n" and "\r".
length_of_string :: proc(str: string16) -> Length {
	units := base.text_units(str)
	lines, line_start := 0, 0
	for i := 0; i < len(units); i += 1 {
		switch units[i] {
		case '\r':
			if i + 1 < len(units) && units[i + 1] == '\n' do i += 1
		case '\n':
		case: continue
		}
		lines += 1
		line_start = i + 1
	}
	return to_length(lines, len(units) - line_start)
}
