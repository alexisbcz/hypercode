// Ported from vscode/src/vs/editor/common/model/indentationGuesser.ts (MIT)
package editor_common

import "hc:base"

@(private = "file")
Spaces_Diff_Result :: struct {
	spaces_diff:          int,
	looks_like_alignment: bool,
}

// Compute the diff in spaces between two line's indentation.
@(private = "file")
spaces_diff :: proc(a: []u16, a_length: int, b: []u16, b_length: int) -> (result: Spaces_Diff_Result) {
	// This can go both ways (e.g.):
	//  - a: "\t"
	//  - b: "\t    "
	//  => This should count 1 tab and 4 spaces
	i := 0
	for i < a_length && i < b_length && a[i] == b[i] do i += 1
	count :: proc(units: []u16) -> (spaces, tabs: int) {
		for u in units {
			if u == ' ' do spaces += 1
			else do tabs += 1
		}
		return
	}
	a_spaces, a_tabs := count(a[min(i, a_length):a_length])
	b_spaces, b_tabs := count(b[min(i, b_length):b_length])
	if a_spaces > 0 && a_tabs > 0 do return
	if b_spaces > 0 && b_tabs > 0 do return

	tabs_diff := abs(a_tabs - b_tabs)
	diff := abs(a_spaces - b_spaces)
	if tabs_diff == 0 {
		// check if the indentation difference might be caused by alignment reasons
		// sometime folks like to align their code, but this should not be used as a hint
		result.spaces_diff = diff
		if diff > 0 && 0 <= b_spaces - 1 && b_spaces - 1 < len(a) && b_spaces < len(b) {
			if b[b_spaces] != ' ' && a[b_spaces - 1] == ' ' && a[len(a) - 1] == ',' {
				// This looks like an alignment desire: e.g.
				// const a = b + c,
				//       d = b - c;
				result.looks_like_alignment = true
			}
		}
		return
	}
	if diff % tabs_diff == 0 do result.spaces_diff = diff / tabs_diff
	return
}

Guessed_Indentation :: struct {
	tab_size:      int, // if indentation is based on spaces, this is the number of spaces
	insert_spaces: bool,
}

guess_indentation :: proc(source: ^Piece_Tree_Text_Buffer, default_tab_size: int, default_insert_spaces: bool) -> Guessed_Indentation {
	// Look at most at the first 10k lines
	lines_count := min(piece_tree_text_buffer_get_line_count(source), 10000)

	lines_indented_with_tabs := 0 // number of lines that contain at least one tab in indentation
	lines_indented_with_spaces := 0 // number of lines that contain only spaces in indentation
	previous_line: [dynamic]u16 // content of latest line that contained non-whitespace chars
	defer delete(previous_line)
	previous_line_indentation := 0 // index at which latest line contained the first non-whitespace char

	ALLOWED_TAB_SIZE_GUESSES :: [?]int{2, 4, 6, 8, 3, 5, 7} // prefer even guesses for `tab_size`, limit to [2, 8].
	MAX_ALLOWED_TAB_SIZE_GUESS :: 8
	spaces_diff_count: [MAX_ALLOWED_TAB_SIZE_GUESS + 1]int // `tab_size` scores

	for line_number in 1 ..= lines_count {
		line := base.text_units(piece_tree_text_buffer_get_line_content(source, line_number))
		indentation, spaces, tabs := -1, 0, 0
		indent: for u, i in line {
			switch u {
			case '\t': tabs += 1
			case ' ': spaces += 1
			case:
				indentation = i
				break indent
			}
		}
		// Ignore empty or only whitespace lines
		if indentation < 0 do continue
		if tabs > 0 do lines_indented_with_tabs += 1
		else if spaces > 1 do lines_indented_with_spaces += 1

		diff := spaces_diff(previous_line[:], previous_line_indentation, line, indentation)
		if diff.looks_like_alignment {
			// if defaultInsertSpaces === true && the spaces count == tabSize, we may want to count it as valid indentation
			//
			// - item1
			//   - item2
			//
			// otherwise skip this line entirely
			//
			// const a = 1,
			//       b = 2;
			if !(default_insert_spaces && default_tab_size == diff.spaces_diff) do continue
		}
		if diff.spaces_diff <= MAX_ALLOWED_TAB_SIZE_GUESS do spaces_diff_count[diff.spaces_diff] += 1
		// Only the indentation, the units at the end of the other line's indentation and the last unit are looked at, so a
		// long line is cut.
		clear(&previous_line)
		if len(line) > 65536 {
			append(&previous_line, ..line[:max(65535, indentation)])
			append(&previous_line, line[len(line) - 1])
		} else {
			append(&previous_line, ..line)
		}
		previous_line_indentation = indentation
	}

	insert_spaces := default_insert_spaces
	if lines_indented_with_tabs != lines_indented_with_spaces do insert_spaces = lines_indented_with_tabs < lines_indented_with_spaces

	tab_size := default_tab_size
	// Guess tabSize only if inserting spaces...
	if insert_spaces {
		tab_size_score := 0
		for possible in ALLOWED_TAB_SIZE_GUESSES {
			if score := spaces_diff_count[possible]; score > tab_size_score {
				tab_size_score = score
				tab_size = possible
			}
		}
		// Let a tabSize of 2 win even if it is not the maximum
		// (only in case 4 was guessed)
		if tab_size == 4 && spaces_diff_count[4] > 0 && spaces_diff_count[2] > 0 && 3 * spaces_diff_count[2] >= 2 * spaces_diff_count[4] {
			tab_size = 2
		}
	}
	return {tab_size, insert_spaces}
}
