// Ported from vscode/src/vs/editor/common/core/cursorColumns.ts (MIT)
//
// A column is a 1-based UTF-16 position. A visible column is a 0-based cell: a tab reaches to the next tab stop, full-width
// characters and emojis take two cells.
package editor_common

import "hc:base"

@(private = "file")
next_visible_column :: proc(code_point, visible_column, tab_size: int) -> int {
	if code_point == '\t' do return cursor_columns_next_render_tab_stop(visible_column, tab_size)
	if base.is_full_width_character(code_point) || base.is_emoji_imprecise(code_point) do return visible_column + 2
	return visible_column + 1
}

cursor_columns_visible_column_from_column :: proc(line_content: string16, column, tab_size: int) -> int {
	text := line_content[:clamp(column - 1, 0, len(line_content))]
	it := base.grapheme_iterator_create(text)
	result := 0
	for !base.grapheme_iterator_eol(&it) {
		code_point := base.get_next_code_point(text, len(text), base.grapheme_iterator_offset(&it))
		base.grapheme_iterator_next_grapheme_length(&it)
		result = next_visible_column(code_point, result, tab_size)
	}
	return result
}

// The column in the status bar: 1-based, one per code point.
cursor_columns_to_statusbar_column :: proc(line_content: string16, column, tab_size: int) -> int {
	it := base.code_point_iterator_create(line_content[:clamp(column - 1, 0, len(line_content))])
	result := 0
	for !base.code_point_iterator_eol(&it) {
		if base.code_point_iterator_next_code_point(&it) == '\t' do result = cursor_columns_next_render_tab_stop(result, tab_size)
		else do result += 1
	}
	return result + 1
}

// The closest column.
cursor_columns_column_from_visible_column :: proc(line_content: string16, visible_column, tab_size: int) -> int {
	if visible_column <= 0 do return 1
	it := base.grapheme_iterator_create(line_content)
	before_visible_column, before_column := 0, 1
	for !base.grapheme_iterator_eol(&it) {
		code_point := base.get_next_code_point(line_content, len(line_content), base.grapheme_iterator_offset(&it))
		base.grapheme_iterator_next_grapheme_length(&it)
		after_visible_column := next_visible_column(code_point, before_visible_column, tab_size)
		after_column := base.grapheme_iterator_offset(&it) + 1
		if after_visible_column >= visible_column {
			before_delta := visible_column - before_visible_column
			after_delta := after_visible_column - visible_column
			return after_column if after_delta < before_delta else before_column
		}
		before_visible_column, before_column = after_visible_column, after_column
	}
	return len(line_content) + 1
}

// Attention: 0-based visible columns.
cursor_columns_next_render_tab_stop :: proc(visible_column, tab_size: int) -> int {
	return visible_column + tab_size - visible_column % tab_size
}

cursor_columns_next_indent_tab_stop :: proc(visible_column, indent_size: int) -> int {
	return cursor_columns_next_render_tab_stop(visible_column, indent_size)
}

cursor_columns_prev_render_tab_stop :: proc(column, tab_size: int) -> int {
	return max(0, column - 1 - (column - 1) % tab_size)
}

cursor_columns_prev_indent_tab_stop :: proc(column, indent_size: int) -> int {
	return cursor_columns_prev_render_tab_stop(column, indent_size)
}
