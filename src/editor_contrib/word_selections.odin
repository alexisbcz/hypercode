// Ported from vscode/src/vs/editor/contrib/smartSelect/browser/wordSelections.ts (MIT)
package editor_contrib

import "hc:base"
import ec "hc:editor_common"

// The word at the position and its parts, a line with only whitespace, and the document.
word_selection_ranges :: proc(model: ^ec.Text_Model, position: ec.Position, select_subwords: bool, out: ^[dynamic]ec.Range) {
	line := position.line_number
	if word, ok := ec.text_model_get_word_at_position(model, position); ok {
		if select_subwords do add_in_word_ranges(word, position, out)
		append(out, ec.range_create(line, word.start_column, line, word.end_column))
	}
	if ec.text_model_get_line_length(model, line) > 0 &&
	   ec.text_model_get_line_first_non_whitespace_column(model, line) == 0 &&
	   ec.text_model_get_line_last_non_whitespace_column(model, line) == 0 {
		append(out, ec.range_create(line, 1, line, ec.text_model_get_line_max_column(model, line)))
	}
	append(out, ec.text_model_get_full_model_range(model))
}

@(private = "file")
add_in_word_ranges :: proc(word: ec.Word_At_Position, position: ec.Position, out: ^[dynamic]ec.Range) {
	offset := position.column - word.start_column
	start, end := offset, offset
	last_ch := 0

	// LEFT anchor (start)
	for ; start >= 0; start -= 1 {
		ch := base.text_char_code_at(word.word, start)
		if start != offset && (ch == '_' || ch == '-') do break // foo-bar OR foo_bar
		if base.is_lower_ascii_letter(ch) && base.is_upper_ascii_letter(last_ch) do break // fooBar
		last_ch = ch
	}
	start += 1

	// RIGHT anchor (end)
	for ; end < len(word.word); end += 1 {
		ch := base.text_char_code_at(word.word, end)
		if base.is_upper_ascii_letter(ch) && base.is_lower_ascii_letter(last_ch) do break // fooBar
		if ch == '_' || ch == '-' do break // foo-bar OR foo_bar
		last_ch = ch
	}

	if start < end do append(out, ec.range_create(position.line_number, word.start_column + start, position.line_number, word.start_column + end))
}
