// Ported from vscode/src/vs/base/common/strings.ts and vscode/src/vs/editor/common/model/textModelSearch.ts (MIT)
//
// Searches that keep state: RegExp.prototype.exec with lastIndex, and the Searcher that find uses for whole words and
// for stepping over empty matches.
package hc_regex

import "base:runtime"

// A JavaScript RegExp object: a shared program, the matcher of the thread, and lastIndex. Owns neither pointer.
Regex :: struct {
	program:    ^Program,
	matcher:    ^Matcher,
	last_index: int,
}

// RegExp.prototype.exec: with g or y it starts at last_index and moves it, otherwise it starts at 0 and leaves it alone.
regex_exec :: proc(r: ^Regex, text: Input) -> (match: Match, status: Status) {
	sticky := .Sticky in r.program.flags
	stateful := sticky || .Global in r.program.flags
	start := r.last_index if stateful else 0
	match, status = exec(r.matcher, r.program, text, start, sticky)
	if stateful {
		r.last_index = match.captures[0].end if status == .Match else 0
	}
	return
}

// The indices of the groups called name, first the one that took part in the match. ok is false for an unknown name;
// the capture is {-1, -1} when no such group took part.
match_named :: proc(p: ^Program, match: Match, name: string16) -> (capture: Capture, ok: bool) {
	capture = {-1, -1}
	for n in p.names {
		if n.name == name {
			ok = true
			if match.captures[n.index].start >= 0 {
				return match.captures[n.index], true
			}
		}
	}
	return
}

// Copies the matched strings, like the array RegExp.prototype.exec returns; groups that took no part are empty.
// Free with match_strings_destroy.
match_strings :: proc(text: Input, match: Match, allocator := context.allocator) -> []string16 {
	out := make([]string16, len(match.captures), allocator)
	for c, i in match.captures {
		if c.start >= 0 && c.end > c.start {
			units := make([]u16, c.end - c.start, allocator)
			input_copy(text, c.start, units)
			out[i] = transmute(string16)units
		}
	}
	return out
}

match_strings_destroy :: proc(strings: []string16, allocator := context.allocator) {
	for s in strings {
		delete(transmute([]u16)s, allocator)
	}
	delete(strings, allocator)
}

// Copies len(out) units that start at offset.
input_copy :: proc(text: Input, offset: int, out: []u16) {
	if text.reader.read == nil {
		copy(out, text.units[offset:][:len(out)])
		return
	}
	for done := 0; done < len(out); {
		chunk, start := text.reader.read(text.reader.data, offset + done)
		n := copy(out[done:], chunk[offset + done - start:])
		assert(n > 0, "regex: the reader returned a chunk without the requested offset")
		done += n
	}
}

// Accepts or rejects a match of a Searcher, for example to match whole words only. unit_at reads the text.
Match_Filter :: struct {
	data:     rawptr,
	is_valid: proc(data: rawptr, m: ^Matcher, text_length, match_start, match_length: int) -> bool,
}

// What isValidMatch asks of a WordCharacterClassifier: is_regular is false for word separators and white space.
Word_Separators :: struct {
	data:       rawptr,
	is_regular: proc(data: rawptr, unit: u16) -> bool,
}

// The whole-word filter of the editor. Borrows separators.
word_separators_filter :: proc(separators: ^Word_Separators) -> Match_Filter {
	return {
		separators,
		proc(data: rawptr, m: ^Matcher, text_length, match_start, match_length: int) -> bool {
			return is_valid_match((^Word_Separators)(data)^, m, text_length, match_start, match_length)
		},
	}
}

// Whether both ends of a match in the current text of the matcher are word boundaries.
is_valid_match :: proc(s: Word_Separators, m: ^Matcher, text_length, match_start, match_length: int) -> bool {
	ends_word :: proc(s: Word_Separators, unit: u16) -> bool {
		return !s.is_regular(s.data, unit) || unit == '\r' || unit == '\n'
	}
	match_end := match_start + match_length
	left :=
		match_start == 0 ||
		ends_word(s, unit_at(m, match_start - 1)) ||
		(match_length > 0 && !s.is_regular(s.data, unit_at(m, match_start)))
	if !left {
		return false
	}
	return(
		match_end == text_length ||
		ends_word(s, unit_at(m, match_end)) ||
		(match_length > 0 && !s.is_regular(s.data, unit_at(m, match_end - 1))) \
	)
}

// Steps through the matches of a text. The program needs the g flag: without it last_index never moves.
Searcher :: struct {
	regex:             Regex,
	filter:            Match_Filter, // is_valid may be nil
	prev_match_start:  int,
	prev_match_length: int,
}

searcher_init :: proc(s: ^Searcher, program: ^Program, matcher: ^Matcher, filter := Match_Filter{}) {
	assert(.Global in program.flags, "regex: a Searcher needs the g flag")
	s^ = {
		regex = {program = program, matcher = matcher},
		filter = filter,
	}
	searcher_reset(s, 0)
}

searcher_reset :: proc(s: ^Searcher, last_index: int) {
	s.regex.last_index = last_index
	s.prev_match_start = -1
	s.prev_match_length = 0
}

// The next match that the filter accepts. Any status but .Match ends the search.
searcher_next :: proc(s: ^Searcher, text: Input) -> (match: Match, status: Status) {
	length := input_length(text)
	for {
		if s.prev_match_start + s.prev_match_length == length {
			return {}, .No_Match // reached the end of the text
		}
		match, status = regex_exec(&s.regex, text)
		if status != .Match {
			return {}, status
		}
		start := match.captures[0].start
		match_length := match.captures[0].end - start
		if start == s.prev_match_start && match_length == s.prev_match_length {
			if match_length != 0 {
				return {}, .No_Match // the same range twice
			}
			// An empty match doesn't advance last_index: step over one code point.
			s.regex.last_index += 1
			if inside_pair(s.regex.matcher, s.regex.last_index) {
				s.regex.last_index += 1
			}
			continue
		}
		s.prev_match_start = start
		s.prev_match_length = match_length
		if s.filter.is_valid == nil || s.filter.is_valid(s.filter.data, s.regex.matcher, length, start, match_length) {
			return
		}
	}
}

Reg_Exp_Options :: struct {
	match_case: bool,
	whole_word: bool,
	multiline:  bool,
	global:     bool,
	unicode:    bool,
}

// createRegExp: compiles what the user typed in a find box. Error offsets refer to search_string.
create_reg_exp :: proc(
	search_string: string16,
	is_regex: bool,
	options := Reg_Exp_Options{},
	allocator := context.allocator,
) -> (
	program: ^Program,
	err: Error,
) {
	typed := transmute([]u16)search_string
	if len(typed) == 0 {
		return nil, {.Empty_Pattern, 0, 0}
	}
	source := make([dynamic]u16, 0, len(typed) + 8, allocator)
	defer delete(source)
	prefix := 0
	if options.whole_word && is_word_unit(typed[0], false) {
		append(&source, '\\', 'b')
		prefix = 2
	}
	if is_regex {
		append(&source, ..typed)
	} else {
		append_escaped(&source, typed)
	}
	if options.whole_word && is_word_unit(typed[len(typed) - 1], false) {
		append(&source, '\\', 'b')
	}
	flags: Flags
	if options.global {flags += {.Global}}
	if !options.match_case {flags += {.Ignore_Case}}
	if options.multiline {flags += {.Multiline}}
	if options.unicode {flags += {.Unicode}}
	program, err = compile_units(source[:], flags, allocator)
	if err.kind != .None {
		err.offset = clamp(err.offset - prefix, 0, len(typed))
		err.length = min(err.length, len(typed) - err.offset)
	}
	return
}

// escapeRegExpCharacters. The caller owns the result.
escape_reg_exp_characters :: proc(value: string16, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, len(value), allocator)
	append_escaped(&out, transmute([]u16)value)
	return transmute(string16)out[:]
}

@(private = "file")
append_escaped :: proc(out: ^[dynamic]u16, value: []u16) {
	for u in value {
		switch u {
		case '\\', '{', '}', '*', '+', '?', '|', '^', '$', '.', '[', ']', '(', ')':
			append(out, '\\')
		}
		append(out, u)
	}
}

// regExpLeadsToEndlessLoop: whether stepping through the matches of the program could stop advancing.
reg_exp_leads_to_endless_loop :: proc(p: ^Program, m: ^Matcher) -> bool {
	for special in ([?]string16{"^", "^$", "$", "^\\s*$"}) {
		if p.source == special {
			return false
		}
	}
	_, status := exec(m, p, Input{}, 0, .Sticky in p.flags)
	return status == .Match
}

@(private)
delete_units :: proc(s: string16, allocator: runtime.Allocator) {delete(transmute([]u16)s, allocator)}
