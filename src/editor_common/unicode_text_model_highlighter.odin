// Ported from vscode/src/vs/editor/common/services/unicodeTextModelHighlighter.ts (MIT)
package editor_common

import "core:slice"

import "hc:base"
import "hc:regex"

// `UnicodeHighlighterOptions`. Borrowed by the procedures below.
Unicode_Highlighter_Options :: struct {
	non_basic_ascii:      bool,
	ambiguous_characters: bool,
	invisible_characters: bool,
	include_comments:     bool, // for the caller: the highlighter does not know tokens
	include_strings:      bool,
	allowed_code_points:  []u32,
	allowed_locales:      []string,
}

Unicode_Highlights_Result :: struct {
	ranges:                         []Range,
	has_more:                       bool,
	ambiguous_character_count:      int,
	invisible_character_count:      int,
	non_basic_ascii_character_count: int,
}

unicode_highlights_result_destroy :: proc(r: Unicode_Highlights_Result, allocator := context.allocator) {
	delete(r.ranges, allocator)
}

Unicode_Highlighter_Reason_Kind :: enum u8 {
	Ambiguous,
	Invisible,
	Non_Basic_Ascii,
}

Unicode_Highlighter_Reason :: struct {
	kind:                     Unicode_Highlighter_Reason_Kind,
	confusable_with:          rune, // .Ambiguous
	not_ambiguous_in_locales: []string, // .Ambiguous; the slice is owned, the names are static
}

@(private = "file")
MAX_RESULT_LENGTH :: 1000

@(private = "file")
Simple_Highlight_Reason :: enum u8 {
	None,
	Non_Basic_Ascii,
	Invisible,
	Ambiguous,
}

// Any thread. `ambiguous` is ambiguous_characters_get_instance(options.allowed_locales) and `word_definition` the program of
// default_word_regexp(), both taken on the main thread. Free with unicode_highlights_result_destroy.
compute_unicode_highlights :: proc(
	model: ^Worker_Text_Model,
	options: Unicode_Highlighter_Options,
	ambiguous: ^base.Ambiguous_Characters,
	word_definition: ^regex.Program,
	range: Maybe(Range) = nil,
	job: ^base.Job = nil,
	allocator := context.allocator,
) -> (
	result: Unicode_Highlights_Result,
) {
	start_line, end_line := 1, worker_text_model_get_line_count(model)
	if r, ok := range.?; ok do start_line, end_line = r.start_line_number, r.end_line_number

	matcher: regex.Matcher
	regex.matcher_init(&matcher, context.allocator)
	defer regex.matcher_destroy(&matcher)
	if job != nil do matcher.cancel = &job.cancelled
	word_regexp := regex.Regex{program = word_definition, matcher = &matcher}

	ranges := make([dynamic]Range, allocator)
	defer result.ranges = ranges[:]

	for line_number in start_line ..= end_line {
		if job != nil && base.job_is_cancelled(job) do return
		line := worker_text_model_get_line_content(model, line_number)
		for start := 0; start < len(line); {
			code_point, width := base.text_code_point_at(line, start)
			index := start
			start += width
			if !is_candidate(code_point, options, ambiguous) do continue

			context_word: string16
			if word, ok := get_word_at_text(index + 1, &word_regexp, line, 0, Get_Word_At_Text_Config{max_len = 1000, window_size = 15, time_budget = 150}).?; ok && word.end_column > index + 1 {
				context_word = word.word // else the word does not include the problematic character
			}
			switch should_highlight(code_point, context_word, options, ambiguous) {
			case .None: continue
			case .Ambiguous: result.ambiguous_character_count += 1
			case .Invisible: result.invisible_character_count += 1
			case .Non_Basic_Ascii: result.non_basic_ascii_character_count += 1
			}
			if len(ranges) >= MAX_RESULT_LENGTH {
				result.has_more = true
				return
			}
			append(&ranges, Range{line_number, index + 1, line_number, index + width + 1})
		}
	}
	return
}

// Why the character is highlighted, nil if it is not. Main thread only.
compute_unicode_highlight_reason :: proc(character: rune, options: Unicode_Highlighter_Options, allocator := context.allocator) -> Maybe(Unicode_Highlighter_Reason) {
	ambiguous := base.ambiguous_characters_get_instance(options.allowed_locales)
	switch should_highlight(u32(character), "", options, ambiguous) {
	case .None:
	case .Invisible:
		return Unicode_Highlighter_Reason{kind = .Invisible}
	case .Non_Basic_Ascii:
		return Unicode_Highlighter_Reason{kind = .Non_Basic_Ascii}
	case .Ambiguous:
		confusable, _ := base.ambiguous_characters_get_primary_confusable(ambiguous, int(character))
		locales := make([dynamic]string, allocator)
		allowed := make([]string, len(options.allowed_locales) + 1, context.temp_allocator)
		copy(allowed, options.allowed_locales)
		for locale in base.ambiguous_characters_get_locales(context.temp_allocator) {
			allowed[len(allowed) - 1] = locale
			if !base.ambiguous_characters_is_ambiguous(base.ambiguous_characters_get_instance(allowed), int(character)) do append(&locales, locale)
		}
		return Unicode_Highlighter_Reason{.Ambiguous, rune(confusable), locales[:]}
	}
	return nil
}

// A cheap test before the word around the character is searched. Upstream makes a regular expression of all candidates.
@(private = "file")
is_candidate :: proc(code_point: u32, options: Unicode_Highlighter_Options, ambiguous: ^base.Ambiguous_Characters) -> bool {
	if options.non_basic_ascii do return !(code_point == '\t' || code_point == '\n' || code_point == '\r' || (code_point >= 0x20 && code_point <= 0x7E))
	if slice.contains(options.allowed_code_points, code_point) do return false
	if options.invisible_characters && !is_allowed_invisible_character(code_point) && base.invisible_characters_is_invisible_character(int(code_point)) do return true
	return options.ambiguous_characters && base.ambiguous_characters_is_ambiguous(ambiguous, int(code_point))
}

// `word_context` is "" if there is no word around the character.
@(private = "file")
should_highlight :: proc(
	code_point: u32,
	word_context: string16,
	options: Unicode_Highlighter_Options,
	ambiguous: ^base.Ambiguous_Characters,
) -> Simple_Highlight_Reason {
	if slice.contains(options.allowed_code_points, code_point) do return .None
	if options.non_basic_ascii do return .Non_Basic_Ascii

	has_basic_ascii, has_non_confusable_non_basic_ascii := false, false
	for i := 0; i < len(word_context); {
		c, width := base.text_code_point_at(word_context, i)
		if base.is_basic_ascii(word_context[i:i + width]) do has_basic_ascii = true
		else if !base.ambiguous_characters_is_ambiguous(ambiguous, int(c)) && !base.invisible_characters_is_invisible_character(int(c)) do has_non_confusable_non_basic_ascii = true
		i += width
	}
	// Don't allow mixing weird looking characters with ASCII. Is there an obviously weird looking character?
	if !has_basic_ascii && has_non_confusable_non_basic_ascii do return .None

	if options.invisible_characters && !is_allowed_invisible_character(code_point) && base.invisible_characters_is_invisible_character(int(code_point)) do return .Invisible
	if options.ambiguous_characters && base.ambiguous_characters_is_ambiguous(ambiguous, int(code_point)) do return .Ambiguous
	return .None
}

@(private = "file")
is_allowed_invisible_character :: proc(code_point: u32) -> bool {
	return code_point == ' ' || code_point == '\n' || code_point == '\t'
}
