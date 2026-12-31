// Ported from vscode/src/vs/editor/common/core/wordHelper.ts (MIT)
package editor_common

import "base:runtime"
import "core:time"
import "hc:base"
import "hc:regex"

USUAL_WORD_SEPARATORS :: "`~!@#$%^&*()-=+[{]}\\|;:'\",.<>/?"

Word_At_Position :: struct {
	word:         string16, // borrowed from the text it was found in
	start_column: int,
	end_column:   int,
}

// Numbers, or anything between the usual word separators.
DEFAULT_WORD_PATTERN :: `(-?\d*\.\d\w*)|([^\` + "`" + `\~\!\@\#\$\%\^\&\*\(\)\-\=\+\[\{\]\}\\\|\;\:\'\"\,\.\<\>\/\?\s]+)`

@(private = "file")
default_word: regex.Regex

// Lives forever. Main thread only.
default_word_regexp :: proc() -> ^regex.Regex {
	if default_word.program == nil {
		heap := runtime.heap_allocator()
		program, err := regex.compile(DEFAULT_WORD_PATTERN, regex.Flags{.Global}, heap)
		assert(err.kind == .None)
		matcher := new(regex.Matcher, heap)
		regex.matcher_init(matcher, heap)
		default_word = {program = program, matcher = matcher}
	}
	return &default_word
}

// nil gives the default. Unlike upstream, a pattern without the g flag needs no copy: get_word_at_text does not depend on it.
ensure_valid_word_definition :: proc(word_definition: ^regex.Regex) -> ^regex.Regex {
	return word_definition if word_definition != nil else default_word_regexp()
}

Get_Word_At_Text_Config :: struct {
	max_len:     int,
	window_size: int,
	time_budget: f64, // ms
}

@(private = "file")
Config_Entry :: struct {
	id:    int,
	value: Get_Word_At_Text_Config,
}

@(private = "file")
overrides: [dynamic]Config_Entry // the last one wins

@(private = "file")
last_override_id: int

@(private = "file")
default_config :: proc() -> Get_Word_At_Text_Config {
	if len(overrides) > 0 do return overrides[len(overrides) - 1].value
	return {max_len = 1000, window_size = 15, time_budget = 150}
}

// Dispose of the result to go back to the configuration before.
set_default_get_word_at_text_config :: proc(value: Get_Word_At_Text_Config) -> base.Disposable {
	if overrides.allocator.procedure == nil do overrides.allocator = runtime.heap_allocator()
	last_override_id += 1
	append(&overrides, Config_Entry{last_override_id, value})
	return {id = u64(last_override_id), dispose = proc(_: rawptr, id: u64) {
			for e, i in overrides do if u64(e.id) == id {
				ordered_remove(&overrides, i)
				return
			}
		}}
}

get_word_at_text_max_length :: proc() -> int {
	return default_config().max_len
}

// The word around `column` (1-based). `text` starts `text_offset` units into the line.
get_word_at_text :: proc(
	column: int,
	word_definition: ^regex.Regex,
	text: string16,
	text_offset: int,
	config: Maybe(Get_Word_At_Text_Config) = nil,
) -> Maybe(Word_At_Position) {
	definition := ensure_valid_word_definition(word_definition)
	cfg := config.? or_else default_config()

	if len(text) > cfg.max_len {
		// Don't search strings that are too long: only the part around the column.
		start := column - cfg.max_len / 2
		offset := text_offset
		if start < 0 do start = 0
		else do offset += start
		end := clamp(column + cfg.max_len / 2, 0, len(text))
		start = min(start, len(text))
		if start > end do start, end = end, start // like String.substring
		return get_word_at_text(column, definition, text[start:end], offset, cfg)
	}

	started := time.tick_now()
	pos := column - 1 - text_offset
	prev_regex_index := -1
	found: regex.Capture
	has_found := false

	for i := 1;; i += 1 {
		// Bail out when the time budget is exceeded.
		if time.duration_milliseconds(time.tick_since(started)) >= cfg.time_budget do break

		// Reset the index to the left of the current position and search from there, with a window that grows.
		regex_index := pos - cfg.window_size * i
		match, ok := find_match_enclosing_position(definition, text, max(0, regex_index), pos, prev_regex_index)
		if !ok && has_found do break // no match any more, the previous one is as good as it gets
		found, has_found = match, ok
		if regex_index <= 0 do break
		prev_regex_index = regex_index
	}

	if !has_found do return nil
	return Word_At_Position {
		word = text[found.start:found.end],
		start_column = text_offset + 1 + found.start,
		end_column = text_offset + 1 + found.end,
	}
}

@(private = "file")
find_match_enclosing_position :: proc(r: ^regex.Regex, text: string16, start, pos, stop_pos: int) -> (capture: regex.Capture, ok: bool) {
	sticky := .Sticky in r.program.flags
	last_index := start
	for {
		match, status := regex.exec(r.matcher, r.program, regex.input(text), last_index, sticky)
		if status != .Match do return {}, false
		c := match.captures[0]
		if c.start <= pos && c.end >= pos do return c, true
		if stop_pos > 0 && c.start > stop_pos do return {}, false
		// Upstream would search the same empty match for ever.
		last_index = c.end if c.end > c.start else c.end + 1
	}
}
