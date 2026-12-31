// Ported from pierre/packages/diffs/src/search/{lineSearch.ts,index.ts} (Apache-2.0)
// Matching of one query in one line, and the state a search panel shows.
package diffs

import "hc:regex"

@(private = "file")
WORD_SEPARATORS :: "`~!@#$%^&*()-=+[{]}\\|;:'\",.<>/?"

MAX_SEARCH_MATCHES :: 900_001

// The text is borrowed; keepers copy it (search_params_clone).
Search_Params :: struct {
	text:           string16,
	replace_text:   string16,
	case_sensitive: bool,
	whole_word:     bool,
	regex:          bool,
}

Search_Panel_Mode :: enum u8 {
	Find,
	Replace,
}

// Matching options a host can preset for a fresh panel.
Search_Option_Defaults :: struct {
	case_sensitive: bool,
	whole_word:     bool,
	regex:          bool,
}

// Fields that a panel can change. The panel shows .Find whenever replacement is unavailable.
Search_Panel_Inputs :: struct {
	using params: Search_Params,
	mode:         Search_Panel_Mode,
}

// Search state reported after every change while a panel is open.
Search_Panel_State :: struct {
	using inputs:        Search_Panel_Inputs,
	can_replace:         bool, // the host bound replacement for the current scope
	searching:           bool, // the search still runs and more matches may arrive
	match_count:         int,
	current_match_index: Maybe(int), // 0-based
}

search_params_clone :: proc(p: Search_Params, allocator := context.allocator) -> Search_Params {
	out := p
	out.text = clone_text16(p.text, allocator)
	out.replace_text = clone_text16(p.replace_text, allocator)
	return out
}

search_params_destroy :: proc(p: ^Search_Params, allocator := context.allocator) {
	delete(transmute([]u16)p.text, allocator)
	delete(transmute([]u16)p.replace_text, allocator)
	p^ = {}
}

search_params_equal :: proc(a, b: Search_Params) -> bool {
	return a.text == b.text && a.replace_text == b.replace_text && a.case_sensitive == b.case_sensitive &&
		a.whole_word == b.whole_word && a.regex == b.regex
}

// A compiled query with the scratch memory of its searches. The zero value matches nothing.
Search_Pattern :: struct {
	program: ^regex.Program,
	matcher: regex.Matcher,
}

// Compiles a query once. `ok` is false for an empty, invalid or newline-spanning query, which matches nothing.
compile_search_query :: proc(params: Search_Params, allocator := context.allocator) -> (pattern: Search_Pattern, ok: bool) {
	if len(params.text) == 0 || is_newline_spanning(params.text, params.regex) do return
	body := params.text
	if !params.regex do body = regex.escape_reg_exp_characters(body, context.temp_allocator)
	flags := regex.Flags{.Global}
	if !params.case_sensitive do flags += {.Ignore_Case}
	if params.regex do flags += {.Multiline, .Unicode}
	program, err := regex.compile(body, flags, allocator)
	if err.kind != .None || program == nil do return
	pattern.program = program
	regex.matcher_init(&pattern.matcher, allocator)
	return pattern, true
}

search_pattern_destroy :: proc(p: ^Search_Pattern) {
	if p.program == nil do return
	regex.program_destroy(p.program)
	regex.matcher_destroy(&p.matcher)
	p^ = {}
}

// Returns true to stop.
Search_Match_Visitor :: proc(data: rawptr, start_character, end_character: int) -> bool

// Visits the nonempty ranges in a line's text, which may still have its line ending when the pattern is plain text. Returns
// whether the visitor stopped it.
match_search_line :: proc(p: ^Search_Pattern, line_text: string16, whole_word: bool, data: rawptr, visit: Search_Match_Visitor) -> bool {
	text := transmute([]u16)line_text
	r := regex.Regex{program = p.program, matcher = &p.matcher}
	for r.last_index <= len(text) {
		match, status := regex.regex_exec(&r, regex.input(text))
		if status != .Match do break
		start, end := match.captures[0].start, match.captures[0].end
		if start == end {
			r.last_index = advance_past_empty_match(text, start)
			continue
		}
		if (!whole_word || is_whole_word(text, start, end)) && visit(data, start, end) do return true
	}
	return false
}

// Matches stay within one line, so literal or escaped line breaks are rejected.
@(private = "file")
is_newline_spanning :: proc(text: string16, is_regex: bool) -> bool {
	units := transmute([]u16)text
	for u in units do if u == '\n' || u == '\r' do return true
	if !is_regex do return false
	for i := 0; i + 1 < len(units); i += 1 do if units[i] == '\\' {
		// Two backslashes are a literal one, so only an unpaired one escapes n or r.
		if units[i + 1] == 'n' || units[i + 1] == 'r' do return true
		if units[i + 1] == '\\' do i += 1
	}
	return false
}

@(private = "file")
is_word_separator :: proc(u: u16) -> bool {
	if u <= 32 || u == 127 do return true
	if u < 127 {
		for c in transmute([]u8)string(WORD_SEPARATORS) do if u16(c) == u do return true
		return false
	}
	switch u { // what \s matches above ASCII
	case 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff: return true
	}
	return false
}

@(private = "file")
is_whole_word :: proc(text: []u16, start, end: int) -> bool {
	return (start == 0 || is_word_separator(text[start - 1])) && (end == len(text) || is_word_separator(text[end]))
}

// Does not stop between the halves of a surrogate pair.
@(private = "file")
advance_past_empty_match :: proc(text: []u16, index: int) -> int {
	if index + 1 < len(text) && text[index] & 0xfc00 == 0xd800 && text[index + 1] & 0xfc00 == 0xdc00 do return index + 2
	return index + 1
}
