// Ported from pierre/packages/diffs/src/{rows/lineDiffRanges.ts,utils/computeLineDiffRanges.ts,utils/parseDiffDecorations.ts} (Apache-2.0)
// The word diff of a changed line and its partner, as ranges of changed text. Main thread only.
package diffs

import "base:runtime"
import "core:log"
import "hc:base"
import "hc:patches"
import "hc:regex"

Line_Diff_Ranges :: struct {
	deletion: []Line_Diff_Range,
	addition: []Line_Diff_Range,
}

@(private = "file")
Cached_Pair :: struct {
	addition_index: int,
	ranges:         Line_Diff_Ranges,
	id:             u64,
}

// The ranges of each line pair, remembered by old line index, so asking again for a line costs nothing. Lines of a diff
// never change, so entries stay valid until the diff or the options do.
Line_Diff_Range_Cache :: struct {
	type:       Line_Diff_Types,
	max_length: int,
	model_id:   u64, // the Diff_Model the entries are for
	pairs:      map[int]Cached_Pair,
	arena:      runtime.Arena,
}

@(private = "file")
next_ranges_id: u64

line_diff_range_cache_destroy :: proc(c: ^Line_Diff_Range_Cache) {
	delete(c.pairs)
	runtime.arena_destroy(&c.arena)
	c^ = {}
}

// Drops the entries when they are for something else.
line_diff_range_cache_prepare :: proc(c: ^Line_Diff_Range_Cache, model: ^Diff_Model, type: Line_Diff_Types, max_length: int) {
	if c.model_id == model.id && c.type == type && c.max_length == max_length do return
	line_diff_range_cache_destroy(c)
	c.model_id, c.type, c.max_length = model.id, type, max_length
	c.pairs.allocator = runtime.heap_allocator()
	c.arena.backing_allocator = runtime.heap_allocator()
}

// lineDiffRangesFor: the marks of one side of a changed line, none when the line has no partner. `id` is equal only for the
// same marks; 0 = none. Borrowed from the cache.
line_diff_ranges_for :: proc(c: ^Line_Diff_Range_Cache, model: ^Diff_Model, side: Selection_Side, line_index: int) -> (ranges: []Line_Diff_Range, id: u64) {
	partner, paired := diff_model_pair_for(model, side, line_index)
	if !paired do return
	deletion_index, addition_index := line_index, partner
	if side == .Additions do deletion_index, addition_index = partner, line_index
	pair, found := c.pairs[deletion_index]
	if !found || pair.addition_index != addition_index {
		next_ranges_id += 1
		pair = {
			addition_index = addition_index,
			id             = next_ranges_id,
			ranges         = compute_line_diff_ranges(
				model.diff.deletion_lines[deletion_index],
				model.diff.addition_lines[addition_index],
				c.type,
				c.max_length,
				runtime.arena_allocator(&c.arena),
			),
		}
		c.pairs[deletion_index] = pair
	}
	ranges = pair.ranges.deletion if side == .Deletions else pair.ranges.addition
	return ranges, pair.id if len(ranges) > 0 else 0
}

// Which parts of an old line and of its new version changed. No ranges for .None and when either line is longer than
// `max_line_diff_length`.
compute_line_diff_ranges :: proc(
	deletion_line, addition_line: string16,
	type: Line_Diff_Types,
	max_line_diff_length: int,
	allocator := context.allocator,
) -> (
	ranges: Line_Diff_Ranges,
) {
	if type == .None do return
	// Lines are shown without their line break, so it takes no part in the comparison.
	old_text, new_text := clean_last_newline(deletion_line), clean_last_newline(addition_line)
	// Comparing very long lines is slow.
	if len(old_text) > max_line_diff_length || len(new_text) > max_line_diff_length do return

	changes: []patches.Change
	err: patches.Error
	if type == .Char {
		changes, err = patches.diff_chars(old_text, new_text, context.temp_allocator)
	} else if has_non_latin_word(old_text) || has_non_latin_word(new_text) {
		changes, err = diff_unicode_words(old_text, new_text)
	} else {
		changes, err = patches.diff_words_with_space(old_text, new_text, context.temp_allocator)
	}
	if err != .None {
		log.errorf("line diff failed: %v", err)
		return
	}
	if type == .Word_Line do return word_line_ranges(changes, allocator)

	deletions := span_list_make()
	additions := span_list_make()
	join := type == .Word_Alt
	for change, i in changes {
		is_last := i == len(changes) - 1
		if !change.added do push_or_join_span(&deletions, len(change.value), !change.removed, join, is_last)
		if !change.removed do push_or_join_span(&additions, len(change.value), !change.added, join, is_last)
	}
	return {span_ranges(deletions[:], allocator), span_ranges(additions[:], allocator)}
}

// A stretch of text and whether it changed.
@(private = "file")
Span :: struct {
	changed: bool,
	length:  int,
}

@(private = "file")
span_list_make :: proc() -> [dynamic]Span {
	return make([dynamic]Span, context.temp_allocator)
}

// With `join`, a single unchanged character between two changes becomes part of one longer change.
@(private = "file")
push_or_join_span :: proc(spans: ^[dynamic]Span, length: int, neutral, join, is_last: bool) {
	if len(spans) == 0 || is_last || !join {
		append(spans, Span{!neutral, length})
		return
	}
	last := &spans[len(spans) - 1]
	if neutral == !last.changed || neutral && length == 1 && last.changed {
		last.length += length
		return
	}
	append(spans, Span{!neutral, length})
}

@(private = "file")
span_ranges :: proc(spans: []Span, allocator: runtime.Allocator) -> []Line_Diff_Range {
	count := 0
	for span in spans do if span.changed do count += 1
	if count == 0 do return nil
	ranges := make([]Line_Diff_Range, count, allocator)
	at, n := 0, 0
	for span in spans {
		if span.changed {
			ranges[n] = {at, at + span.length}
			n += 1
		}
		at += span.length
	}
	return ranges
}

// One range for each side, from the first change to the last.
@(private = "file")
word_line_ranges :: proc(changes: []patches.Change, allocator: runtime.Allocator) -> (ranges: Line_Diff_Ranges) {
	deletion, addition := Line_Diff_Range{start = -1}, Line_Diff_Range{start = -1}
	deletion_at, addition_at := 0, 0
	for change in changes {
		length := len(change.value)
		if change.removed {
			if deletion.start < 0 do deletion.start = deletion_at
			deletion_at += length
			deletion.end = deletion_at
		} else if change.added {
			if addition.start < 0 do addition.start = addition_at
			addition_at += length
			addition.end = addition_at
		} else {
			deletion_at += length
			addition_at += length
		}
	}
	if deletion.start >= 0 {
		ranges.deletion = make([]Line_Diff_Range, 1, allocator)
		ranges.deletion[0] = deletion
	}
	if addition.start >= 0 {
		ranges.addition = make([]Line_Diff_Range, 1, allocator)
		ranges.addition[0] = addition
	}
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Words of other scripts
//
// The diff library counts only Latin letters as parts of a word, so every Cyrillic or Hindi letter would be a word of its
// own, and a Hindi vowel sign could be marked without its letter. Lines with such letters are split into Unicode words here
// and compared as lists.

// The word characters of the diff library, which are those of jsdiff 9.
@(private = "file")
LATIN_WORD_CHARS :: `a-zA-Z0-9_\u{AD}\u{C0}-\u{D6}\u{D8}-\u{F6}\u{F8}-\u{2C6}\u{2C8}-\u{2D7}\u{2DE}-\u{2FF}\u{1E00}-\u{1EFF}`
@(private = "file")
UNICODE_WORD_CHARS :: LATIN_WORD_CHARS + `\p{L}\p{M}\p{N}`
@(private = "file")
NON_LATIN_WORD_CHAR :: `(?![` + LATIN_WORD_CHARS + `])[\p{L}\p{M}\p{N}]`
// A run of letters in these scripts can be a whole sentence, so each character is matched alone, with its marks.
@(private = "file")
UNSPACED_CHAR :: `[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Thai}\p{Script=Lao}\p{Script=Khmer}\p{Script=Myanmar}]`
@(private = "file")
UNICODE_WORD :: `(?:(?!` + UNSPACED_CHAR + `)[` + UNICODE_WORD_CHARS + `])+`
@(private = "file")
UNICODE_WORD_TOKEN :: `\r?\n|` + UNSPACED_CHAR + `\p{M}*|` + UNICODE_WORD + `|[^\S\n\r]+|[\s\S]`

@(private = "file")
non_latin_program, word_token_program: ^regex.Program
@(private = "file")
word_matcher: regex.Matcher

@(private = "file")
compile_word_pattern :: proc(program: ^^regex.Program, pattern: string) -> ^regex.Program {
	if program^ == nil {
		context.allocator = runtime.heap_allocator()
		compiled, err := regex.compile(pattern, {.Unicode})
		assert(err.kind == .None, "a built-in word pattern does not compile")
		program^ = compiled
	}
	return program^
}

@(private = "file")
is_latin_word_unit :: proc(unit: u16) -> bool {
	switch unit {
	case 0xAD, 0xC0 ..= 0xD6, 0xD8 ..= 0xF6, 0xF8 ..= 0x2C6, 0x2C8 ..= 0x2D7, 0x2DE ..= 0x2FF, 0x1E00 ..= 0x1EFF: return true
	}
	return false
}

// Whether the text has a letter, mark or number that the diff library would take for punctuation.
@(private = "file")
has_non_latin_word :: proc(text: string16) -> bool {
	for unit in base.text_units(text) {
		if unit < 0x80 || is_latin_word_unit(unit) do continue
		program := compile_word_pattern(&non_latin_program, NON_LATIN_WORD_CHAR)
		return regex.test(&word_matcher, program, regex.input(base.text_units(text)))
	}
	return false
}

@(private = "file")
unicode_word_tokens :: proc(text: string16) -> []string16 {
	program := compile_word_pattern(&word_token_program, UNICODE_WORD_TOKEN)
	tokens := make([dynamic]string16, context.temp_allocator)
	input := regex.input(base.text_units(text))
	at := 0
	for at < len(text) {
		match, status := regex.exec(&word_matcher, program, input, at, true)
		end := at + 1
		if status == .Match do end = max(match.captures[0].end, at + 1)
		append(&tokens, text[at:end])
		at = end
	}
	return tokens[:]
}

@(private = "file")
diff_unicode_words :: proc(old_text, new_text: string16) -> (changes: []patches.Change, err: patches.Error) {
	old_tokens, new_tokens := unicode_word_tokens(old_text), unicode_word_tokens(new_text)
	parts := patches.diff_arrays(old_tokens, new_tokens, context.temp_allocator) or_return
	changes = make([]patches.Change, len(parts), context.temp_allocator)
	for part, i in parts {
		length := 0
		for token in part.value do length += len(token)
		// Neighboring tokens are neighbors in the text, so the joined value is one part of it.
		start := raw_data(part.value[0]) if len(part.value) > 0 else nil
		changes[i] = {
			value   = string16(start[:length]) if start != nil else "",
			count   = part.count,
			added   = part.added,
			removed = part.removed,
		}
	}
	return
}
