// Ported from vscode/src/vs/editor/common/model/textModelSearch.ts (MIT)
//
// `Searcher` is regex.Searcher. Multi-line searches read the pieces of the document through a regex.Chunk_Reader instead of
// a copy of the text; offsets of the LF view of a CRLF document are mapped back through the tree.
package editor_common

import "hc:base"
import "hc:regex"

@(private = "file")
LIMIT_FIND_COUNT :: 999

Search_Params :: struct {
	search_string:   string16,
	is_regex:        bool,
	match_case:      bool,
	word_separators: Maybe(string), // nil or "" = no whole word search
}

// ok is false for an empty search string or a bad regular expression. Free the result with search_data_destroy; it borrows
// the search string.
search_params_parse_search_request :: proc(p: Search_Params, allocator := context.allocator) -> (data: Search_Data, ok: bool) {
	if len(p.search_string) == 0 do return
	// Try to create a RegExp out of the params
	multiline := is_multiline_regex_source(p.search_string) if p.is_regex else base.text_index_of(p.search_string, string16("\n")) >= 0
	program, err := regex.create_reg_exp(
		p.search_string,
		p.is_regex,
		{match_case = p.match_case, multiline = multiline, global = true, unicode = true},
		allocator,
	)
	if err.kind != .None || program == nil do return

	can_use_simple_search := !p.is_regex && !multiline
	if can_use_simple_search && !p.match_case {
		lower := base.text_to_lower_case(p.search_string, allocator)
		upper := base.text_to_upper_case(p.search_string, allocator)
		// casing might make a difference
		if lower != upper do can_use_simple_search = false
		base.text_delete_utf16(lower, allocator)
		base.text_delete_utf16(upper, allocator)
	}
	data.regex = new(regex.Regex, allocator)
	data.regex.program = program
	data.regex.matcher = new(regex.Matcher, allocator)
	regex.matcher_init(data.regex.matcher, allocator)
	if separators := p.word_separators.? or_else ""; separators != "" do data.word_separators = get_map_for_word_separators(separators, nil)
	if can_use_simple_search do data.simple_search = p.search_string
	return data, true
}

search_data_destroy :: proc(data: Search_Data, allocator := context.allocator) {
	if data.regex == nil do return
	regex.program_destroy(data.regex.program)
	regex.matcher_destroy(data.regex.matcher)
	free(data.regex.matcher, allocator)
	free(data.regex, allocator)
}

is_multiline_regex_source :: proc(search_string: string16) -> bool {
	s := transmute([]u16)search_string
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\n' do return true
		if s[i] == '\\' {
			// move to next char
			i += 1
			if i >= len(s) do break // string ends with a \
			if s[i] == 'n' || s[i] == 'r' || s[i] == 'W' do return true
		}
	}
	return false
}

create_find_match :: proc(range: Range, text: regex.Input, match: regex.Match, capture_matches: bool, allocator := context.allocator) -> Find_Match {
	return {range, regex.match_strings(text, match, allocator) if capture_matches else nil}
}

find_matches_destroy :: proc(matches: []Find_Match, allocator := context.allocator) {
	for m in matches do find_match_destroy(m, allocator)
	delete(matches, allocator)
}

find_match_destroy :: proc(match: Find_Match, allocator := context.allocator) {
	if match.matches != nil do regex.match_strings_destroy(match.matches, allocator)
}

// A Searcher over the request, with its word filter. Must not move after line_searcher_init.
Line_Searcher :: struct {
	data:       Search_Data,
	searcher:   regex.Searcher,
	separators: regex.Word_Separators,
}

line_searcher_init :: proc(s: ^Line_Searcher, data: Search_Data) {
	s.data = data
	filter: regex.Match_Filter
	if data.word_separators != nil {
		s.separators = {data.word_separators, proc(classifier: rawptr, unit: u16) -> bool {
			return is_regular((^Word_Character_Classifier)(classifier), unit)
		}}
		filter = regex.word_separators_filter(&s.separators)
	}
	regex.searcher_init(&s.searcher, data.regex.program, data.regex.matcher, filter)
}

line_searcher_destroy :: proc(s: ^Line_Searcher) {
	s^ = {} // everything is borrowed from the request
}

@(private = "file")
is_regular :: proc(classifier: ^Word_Character_Classifier, unit: u16) -> bool {
	return word_character_classifier_get(classifier, int(unit)) == .Regular
}

@(private = "file")
is_word_boundary_unit :: proc(classifier: ^Word_Character_Classifier, unit: u16) -> bool {
	return !is_regular(classifier, unit) || unit == '\r' || unit == '\n'
}

// Whether both ends of the match are word boundaries.
is_valid_match :: proc(word_separators: ^Word_Character_Classifier, text: string16, match_start_index, match_length: int) -> bool {
	s := transmute([]u16)text
	end := match_start_index + match_length
	left :=
		match_start_index == 0 ||
		is_word_boundary_unit(word_separators, s[match_start_index - 1]) ||
		(match_length > 0 && !is_regular(word_separators, s[match_start_index]))
	if !left do return false
	return end == len(s) || is_word_boundary_unit(word_separators, s[end]) || (match_length > 0 && !is_regular(word_separators, s[end - 1]))
}

// Appends the matches in one line. delta_offset is the offset of text in the line.
find_matches_in_line :: proc(
	s: ^Line_Searcher,
	text: string16,
	line_number, delta_offset: int,
	result: ^[dynamic]Find_Match,
	capture_matches: bool,
	limit_result_count: int,
) {
	if !capture_matches && len(s.data.simple_search) > 0 {
		needle := s.data.simple_search
		at := 0
		for {
			index := base.text_index_of(text, needle, at)
			if index < 0 do return
			if s.data.word_separators == nil || is_valid_match(s.data.word_separators, text, index, len(needle)) {
				column := index + 1 + delta_offset
				append(result, Find_Match{range = {line_number, column, line_number, column + len(needle)}})
				if len(result) >= limit_result_count do return
			}
			at = index + len(needle)
		}
	}
	// Reset regex to search from the beginning
	regex.searcher_reset(&s.searcher, 0)
	for {
		m, status := regex.searcher_next(&s.searcher, regex.input(text))
		if status != .Match do return
		append(result, match_in_line(text, m, line_number, delta_offset, capture_matches, result.allocator))
		if len(result) >= limit_result_count do return
	}
}

@(private = "file")
match_in_line :: proc(text: string16, m: regex.Match, line_number, delta_offset: int, capture_matches: bool, allocator := context.allocator) -> Find_Match {
	c := m.captures[0]
	range := Range{line_number, c.start + 1 + delta_offset, line_number, c.end + 1 + delta_offset}
	return create_find_match(range, regex.input(text), m, capture_matches, allocator)
}

// #region Multi-line text

// A range of the document with LF line breaks, read piece by piece.
@(private = "file")
Search_Text :: struct {
	model:        ^Text_Model,
	tree:         ^Piece_Tree_Base,
	base:         int, // where the text starts, in LF offsets (`converts`) or in document offsets
	length:       int,
	converts:     bool, // CRLF document: chunks are converted on the way
	scratch:      [dynamic]u16, // the last converted chunk
	scratch_base: int, // its start in LF offsets, -1 = none
	// For a document with mixed line breaks: a copy, with its line starts.
	copy:         string16,
	line_starts:  [dynamic]u32,
	start:        Position,
}

@(private = "file")
search_text_init :: proc(t: ^Search_Text, model: ^Text_Model, range: Range) {
	t.model = model
	t.tree = &model.buffer.tree
	t.start = range_get_start_position(range)
	t.scratch_base = -1
	if !t.tree.eol_normalized {
		t.copy = piece_tree_base_get_value_in_range(t.tree, range, "\n")
		append(&t.line_starts, 0)
		append_line_starts(&t.line_starts, transmute([]u16)t.copy)
		t.length = len(t.copy)
		return
	}
	start := piece_tree_base_get_offset_at(t.tree, range.start_line_number, range.start_column)
	end := piece_tree_base_get_offset_at(t.tree, range.end_line_number, range.end_column)
	t.converts = len(t.tree.eol) == 2
	if t.converts {
		start -= range.start_line_number - 1
		end -= range.end_line_number - 1
	}
	t.base = start
	t.length = max(0, end - start)
}

@(private = "file")
search_text_destroy :: proc(t: ^Search_Text) {
	delete(t.scratch)
	delete(t.line_starts)
	base.text_delete_utf16(t.copy)
}

@(private = "file")
search_text_input :: proc(t: ^Search_Text) -> regex.Input {
	if t.line_starts != nil do return regex.input(t.copy)
	return regex.input(regex.Chunk_Reader{t, t.length, search_text_read})
}

@(private = "file")
search_text_read :: proc(data: rawptr, offset: int) -> (chunk: []u16, chunk_start: int) {
	t := (^Search_Text)(data)
	start: int
	at := t.base + offset
	if !t.converts {
		chunk, start = piece_tree_base_chunk_at(t.tree, at)
	} else {
		if t.scratch_base < 0 || at < t.scratch_base || at >= t.scratch_base + len(t.scratch) {
			raw: []u16
			raw, start = piece_tree_base_chunk_at_lf_offset(t.tree, at)
			clear(&t.scratch)
			prev_cr := false
			append_with_eol(&t.scratch, raw, "\n", &prev_cr)
			t.scratch_base = start
		}
		chunk, start = t.scratch[:], t.scratch_base
	}
	if len(chunk) == 0 do return nil, offset
	// Only the searched range may be seen.
	from := max(0, t.base - start)
	to := min(len(chunk), t.base + t.length - start)
	return chunk[from:to], start + from - t.base
}

@(private = "file")
search_text_position_at :: proc(t: ^Search_Text, offset: int) -> Position {
	if t.line_starts != nil {
		low, high := 0, len(t.line_starts) - 1
		for low < high {
			mid := (low + high + 1) / 2
			if int(t.line_starts[mid]) <= offset do low = mid
			else do high = mid - 1
		}
		column := offset - int(t.line_starts[low])
		return {t.start.line_number + low, column + (t.start.column if low == 0 else 1)}
	}
	at := t.base + offset
	if t.converts do at = piece_tree_base_offset_from_lf_offset(t.tree, at)
	return text_model_get_position_at(t.model, at)
}

// `matches[0]` keeps LF line breaks, like upstream.
@(private = "file")
search_text_match :: proc(t: ^Search_Text, m: regex.Match, capture_matches: bool, allocator := context.allocator) -> Find_Match {
	start := search_text_position_at(t, m.captures[0].start)
	end := search_text_position_at(t, m.captures[0].end)
	return create_find_match({start.line_number, start.column, end.line_number, end.column}, search_text_input(t), m, capture_matches, allocator)
}

// #endregion

@(private = "file")
is_multiline :: proc(data: Search_Data) -> bool {
	return .Multiline in data.regex.program.flags
}

@(private = "file")
Search :: struct {
	using line:      Line_Searcher,
	model:           ^Text_Model,
	capture_matches: bool,
}

@(private = "file")
search_begin :: proc(s: ^Search, model: ^Text_Model, params: Search_Params, capture_matches: bool) -> bool {
	data, ok := search_params_parse_search_request(params)
	if !ok do return false
	line_searcher_init(&s.line, data)
	s.model = model
	s.capture_matches = capture_matches
	return true
}

@(private = "file")
search_end :: proc(s: ^Search) {
	search_data_destroy(s.data)
	line_searcher_destroy(&s.line)
}

// The matches in search_range, at most limit_result_count. Owned by the caller; free it with find_matches_destroy.
text_model_search_find_matches :: proc(
	model: ^Text_Model,
	params: Search_Params,
	search_range: Range,
	capture_matches: bool,
	limit_result_count: int,
	allocator := context.allocator,
) -> []Find_Match {
	s: Search
	if !search_begin(&s, model, params, capture_matches) do return nil
	defer search_end(&s)
	result := make([dynamic]Find_Match, allocator)
	if is_multiline(s.data) do find_matches_multiline(&s, search_range, limit_result_count, &result)
	else do find_matches_line_by_line(&s, search_range, limit_result_count, &result)
	return result[:]
}

@(private = "file")
find_matches_multiline :: proc(s: ^Search, search_range: Range, limit_result_count: int, result: ^[dynamic]Find_Match) {
	// Searching always goes through a text with LF line breaks: \n in a search must match every line break.
	text: Search_Text
	search_text_init(&text, s.model, search_range)
	defer search_text_destroy(&text)
	regex.searcher_reset(&s.searcher, 0)
	for {
		m, status := regex.searcher_next(&s.searcher, search_text_input(&text))
		if status != .Match do return
		append(result, search_text_match(&text, m, s.capture_matches, result.allocator))
		if len(result) >= limit_result_count do return
	}
}

@(private = "file")
find_matches_line_by_line :: proc(s: ^Search, r: Range, limit_result_count: int, result: ^[dynamic]Find_Match) {
	for line_number := r.start_line_number; line_number <= r.end_line_number && len(result) < limit_result_count; line_number += 1 {
		text := text_model_get_line_content(s.model, line_number)
		if line_number == r.end_line_number do text = text[:min(r.end_column - 1, len(text))]
		delta := 0
		if line_number == r.start_line_number {
			delta = r.start_column - 1
			text = text[min(delta, len(text)):]
		}
		find_matches_in_line(&s.line, text, line_number, delta, result, s.capture_matches, limit_result_count)
	}
}

// The first match at or after search_start, else the first one of the document.
text_model_search_find_next_match :: proc(
	model: ^Text_Model,
	params: Search_Params,
	search_start: Position,
	capture_matches: bool,
	allocator := context.allocator,
) -> (match: Find_Match, ok: bool) #optional_ok {
	s: Search
	if !search_begin(&s, model, params, capture_matches) do return
	defer search_end(&s)
	if is_multiline(s.data) {
		if match, ok = find_next_match_multiline(&s, search_start, allocator); ok do return
		// Try again from the top
		if search_start != {1, 1} do return find_next_match_multiline(&s, {1, 1}, allocator)
		return
	}
	line_count := text_model_get_line_count(model)
	// Look in current line
	text := text_model_get_line_content(model, search_start.line_number)
	if match, ok = find_first_match_in_line(&s, text, search_start.line_number, search_start.column, allocator); ok do return
	for i in 1 ..= line_count {
		line_number := (search_start.line_number + i - 1) % line_count + 1
		text = text_model_get_line_content(model, line_number)
		if match, ok = find_first_match_in_line(&s, text, line_number, 1, allocator); ok do return
	}
	return
}

@(private = "file")
find_next_match_multiline :: proc(s: ^Search, search_start: Position, allocator := context.allocator) -> (match: Find_Match, ok: bool) {
	// Start at the beginning of the line, so that ^ and lookbehind see it.
	line_count := text_model_get_line_count(s.model)
	text: Search_Text
	search_text_init(&text, s.model, {search_start.line_number, 1, line_count, text_model_get_line_max_column(s.model, line_count)})
	defer search_text_destroy(&text)
	regex.searcher_reset(&s.searcher, search_start.column - 1)
	m, status := regex.searcher_next(&s.searcher, search_text_input(&text))
	if status != .Match do return
	return search_text_match(&text, m, s.capture_matches, allocator), true
}

@(private = "file")
find_first_match_in_line :: proc(s: ^Search, text: string16, line_number, from_column: int, allocator := context.allocator) -> (match: Find_Match, ok: bool) {
	// Set regex to search from column
	regex.searcher_reset(&s.searcher, from_column - 1)
	m, status := regex.searcher_next(&s.searcher, regex.input(text))
	if status != .Match do return
	return match_in_line(text, m, line_number, 0, s.capture_matches, allocator), true
}

// The last match before search_start, else the last one of the document.
text_model_search_find_previous_match :: proc(
	model: ^Text_Model,
	params: Search_Params,
	search_start: Position,
	capture_matches: bool,
	allocator := context.allocator,
) -> (match: Find_Match, ok: bool) #optional_ok {
	s: Search
	if !search_begin(&s, model, params, capture_matches) do return
	defer search_end(&s)
	line_count := text_model_get_line_count(model)
	if is_multiline(s.data) {
		if match, ok = find_previous_match_multiline(&s, search_start, allocator); ok do return
		// Try again from the bottom
		end := Position{line_count, text_model_get_line_max_column(model, line_count)}
		if search_start != end do return find_previous_match_multiline(&s, end, allocator)
		return
	}
	// Look in current line
	text := text_model_get_line_content(model, search_start.line_number)
	if match, ok = find_last_match_in_line(&s, text[:min(search_start.column - 1, len(text))], search_start.line_number, allocator); ok do return
	for i in 1 ..= line_count {
		line_number := (line_count + search_start.line_number - i - 1) % line_count + 1
		text = text_model_get_line_content(model, line_number)
		if match, ok = find_last_match_in_line(&s, text, line_number, allocator); ok do return
	}
	return
}

// Like upstream it gives up after 10 * LIMIT_FIND_COUNT matches and returns the last of those.
@(private = "file")
find_previous_match_multiline :: proc(s: ^Search, search_start: Position, allocator := context.allocator) -> (match: Find_Match, ok: bool) {
	text: Search_Text
	search_text_init(&text, s.model, {1, 1, search_start.line_number, search_start.column})
	defer search_text_destroy(&text)
	regex.searcher_reset(&s.searcher, 0)
	for _ in 0 ..< 10 * LIMIT_FIND_COUNT {
		m, status := regex.searcher_next(&s.searcher, search_text_input(&text))
		if status != .Match do return
		if ok do find_match_destroy(match, allocator)
		match, ok = search_text_match(&text, m, s.capture_matches, allocator), true
	}
	return
}

@(private = "file")
find_last_match_in_line :: proc(s: ^Search, text: string16, line_number: int, allocator := context.allocator) -> (match: Find_Match, ok: bool) {
	regex.searcher_reset(&s.searcher, 0)
	for {
		m, status := regex.searcher_next(&s.searcher, regex.input(text))
		if status != .Match do return
		if ok do find_match_destroy(match, allocator)
		match, ok = match_in_line(text, m, line_number, 0, s.capture_matches, allocator), true
	}
}
