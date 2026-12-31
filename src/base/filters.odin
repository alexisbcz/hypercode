// Ported from vscode/src/vs/base/common/filters.ts (MIT)
//
// All positions are UTF-16 code units. The filters return `ok = false` where upstream returns null; a match list can be
// empty with `ok = true`. Match lists and scores are owned by the caller.
package base

import "base:runtime"

Match :: struct {
	start, end: int,
}

// `word` is what the user typed.
Filter :: proc(word, word_to_match_against: string16, allocator: runtime.Allocator) -> (matches: []Match, ok: bool)

@(private = "file")
one_match :: proc(start, end: int, allocator: runtime.Allocator) -> ([]Match, bool) {
	result := make([]Match, 1, allocator)
	result[0] = {start, end}
	return result, true
}

// `emptyMatches`: the result for an empty query, one empty match at the start.
empty_matches :: proc(allocator := context.allocator) -> []Match {
	result, _ := one_match(0, 0, allocator)
	return result
}

// The result of the first filter that matches. Upstream's `or` returns the combination as a function.
filter_or :: proc(
	filters: []Filter,
	word, word_to_match_against: string16,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	for filter in filters {
		if matches, ok = filter(word, word_to_match_against, allocator); ok do return
	}
	return nil, false
}

// Prefix

// Ignores case.
matches_prefix :: proc(
	word, word_to_match_against: string16,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	if len(word_to_match_against) == 0 || len(word_to_match_against) < len(word) do return nil, false
	if !starts_with_ignore_case(word_to_match_against, word) do return nil, false
	if len(word) == 0 do return nil, true
	return one_match(0, len(word), allocator)
}

// Contiguous Substring

@(private = "file")
matches_contiguous_sub_string :: proc(
	word, word_to_match_against: string16,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	if len(word) == 0 do return empty_matches(allocator), true
	if len(word) > len(word_to_match_against) do return nil, false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	index := text_index_of(
		text_to_lower_case(word_to_match_against, context.temp_allocator),
		text_to_lower_case(word, context.temp_allocator),
	)
	if index == -1 do return nil, false
	return one_match(index, index + len(word), allocator)
}

// Ignores case and accents.
matches_base_contiguous_sub_string :: proc(
	word, word_to_match_against: string16,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	if len(word) == 0 do return empty_matches(allocator), true
	if len(word) > len(word_to_match_against) do return nil, false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	base_word := try_normalize_to_base(word, context.temp_allocator)
	index := text_index_of(try_normalize_to_base(word_to_match_against, context.temp_allocator), base_word)
	if index == -1 do return nil, false
	return one_match(index, index + len(base_word), allocator)
}

// Substring

@(private = "file")
matches_sub_string :: proc(
	word, word_to_match_against: string16,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	if len(word) > len(word_to_match_against) do return nil, false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	w := text_to_lower_case(word, context.temp_allocator)
	target := text_to_lower_case(word_to_match_against, context.temp_allocator)
	result := make([dynamic]Match, 0, 4, allocator)
	i := 0
	for j := 0; j < len(target) && i < len(w); j += 1 {
		if w[i] != target[j] do continue
		i += 1
		if n := len(result); n > 0 && result[n - 1].end == j do result[n - 1].end = j + 1
		else do append(&result, Match{j, j + 1})
	}
	if i < len(w) {
		delete(result)
		return nil, false
	}
	return result[:], true
}

// CamelCase

@(private = "file")
is_lower :: proc(code: int) -> bool {return 'a' <= code && code <= 'z'}

is_upper :: proc(code: int) -> bool {return 'A' <= code && code <= 'Z'}

@(private = "file")
is_number :: proc(code: int) -> bool {return '0' <= code && code <= '9'}

@(private = "file")
is_white_space_code :: proc(code: int) -> bool {return code == ' ' || code == '\t' || code == '\n' || code == '\r'}

// These are chosen as natural word separators based on written text.
// It is a subset of the word separators used by the monaco editor.
@(private = "file")
is_word_separator :: proc(code: int) -> bool {
	switch code {
	case ' ', '\t', '\n', '\r', '(', ')', '[', ']', '{', '}', '<', '>', '`', '\'', '"', '-', '/', ';', ':', ',', '.', '?', '!':
		return true
	}
	return false
}

@(private = "file")
characters_match :: proc(code_a, code_b: int) -> bool {
	return code_a == code_b || (is_word_separator(code_a) && is_word_separator(code_b))
}

@(private = "file")
is_alphanumeric :: proc(code: int) -> bool {return is_lower(code) || is_upper(code) || is_number(code)}

// Match lists are built back to front: the last element is the first match.
@(private = "file")
join_head :: proc(reversed: ^[dynamic]Match, head: Match) {
	if n := len(reversed); n > 0 && head.end == reversed[n - 1].start do reversed[n - 1].start = head.start
	else do append(reversed, head)
}

@(private = "file")
finish_reversed :: proc(reversed: [dynamic]Match, allocator: runtime.Allocator) -> []Match {
	result := make([]Match, len(reversed), allocator)
	for m, i in reversed do result[len(result) - 1 - i] = m
	return result
}

@(private = "file")
next_anchor :: proc(camel_case_word: string16, start: int) -> int {
	for i in start ..< len(camel_case_word) {
		c := int(camel_case_word[i])
		if is_upper(c) || is_number(c) || (i > 0 && !is_alphanumeric(int(camel_case_word[i - 1]))) do return i
	}
	return len(camel_case_word)
}

@(private = "file")
matches_camel_case_at :: proc(word, camel_case_word: string16, i, j: int, out: ^[dynamic]Match) -> bool {
	if i == len(word) do return true
	if j == len(camel_case_word) do return false
	// `camelCaseWord[j].toLowerCase()`; a lower case form of several units never equals one unit
	lower, n := unicode_case_map(u32(camel_case_word[j]), false)
	if n != 1 || lower[0] != u32(word[i]) do return false

	matched := matches_camel_case_at(word, camel_case_word, i + 1, j + 1, out)
	next_upper_index := j + 1
	for !matched {
		next_upper_index = next_anchor(camel_case_word, next_upper_index)
		if next_upper_index >= len(camel_case_word) do return false
		matched = matches_camel_case_at(word, camel_case_word, i + 1, next_upper_index, out)
		next_upper_index += 1
	}
	join_head(out, {j, j + 1})
	return true
}

// Heuristic to avoid computing camel case matcher for words that don't look like camelCaseWords.
@(private = "file")
Camel_Case_Kind :: enum u8 {
	Other,
	Camel_Case,
	Upper_Case,
}

@(private = "file")
analyze_camel_case_word :: proc(word: string16) -> Camel_Case_Kind {
	upper, lower, alpha, numeric := 0, 0, 0, 0
	for i in 0 ..< len(word) {
		code := int(word[i])
		if is_upper(code) do upper += 1
		if is_lower(code) do lower += 1
		if is_alphanumeric(code) do alpha += 1
		if is_number(code) do numeric += 1
	}
	n := f64(len(word))
	upper_percent, lower_percent := f64(upper) / n, f64(lower) / n
	if lower_percent > 0.2 && upper_percent < 0.8 && f64(alpha) / n > 0.6 && f64(numeric) / n < 0.2 do return .Camel_Case
	if lower_percent == 0 && upper_percent > 0.6 do return .Upper_Case
	return .Other
}

// Heuristic to avoid computing camel case matcher for words that don't look like camel case patterns.
@(private = "file")
is_camel_case_pattern :: proc(word: string16) -> bool {
	upper, lower, whitespace := 0, 0, 0
	for i in 0 ..< len(word) {
		code := int(word[i])
		if is_upper(code) do upper += 1
		if is_lower(code) do lower += 1
		if is_white_space_code(code) do whitespace += 1
	}
	if (upper == 0 || lower == 0) && whitespace == 0 do return len(word) <= 30
	return upper <= 5
}

@(private = "file")
matches_camel_case :: proc(
	word, camel_case_word: string16,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	target := text_trim(camel_case_word)
	if len(target) == 0 || !is_camel_case_pattern(word) do return nil, false
	if len(target) > 60 do target = target[:60]

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	switch analyze_camel_case_word(target) {
	case .Other: return nil, false
	case .Upper_Case: target = text_to_lower_case(target, context.temp_allocator)
	case .Camel_Case:
	}
	w := text_to_lower_case(word, context.temp_allocator)
	out := make([dynamic]Match, 0, 8, context.temp_allocator)
	for i := 0; i < len(target); i = next_anchor(target, i + 1) {
		if matches_camel_case_at(w, target, 0, i, &out) do return finish_reversed(out, allocator), true
	}
	return nil, false
}

// Matches beginning of words supporting non-ASCII languages.
// If `contiguous` is true then matches word with beginnings of the words in the target. E.g. "pul" will match "Git: Pull"
// Otherwise also matches sub string of the word with beginnings of the words in the target. E.g. "gp" or "g p" will match
// "Git: Pull". Useful in cases where the target is words (e.g. command labels).
matches_words_contiguous :: proc(
	word, target: string16,
	contiguous: bool,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	if len(target) == 0 do return nil, false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	w := try_normalize_to_base(word, context.temp_allocator)
	t := try_normalize_to_base(target, context.temp_allocator)
	if !can_match_words(w, t) do return nil, false

	// Positions that are known not to match. Because word separators are treated as an equivalence class by
	// characters_match, the recursion can otherwise explode exponentially for inputs like `editor.action`.
	failed := make(map[int]struct{}, context.temp_allocator)
	out := make([dynamic]Match, 0, 8, context.temp_allocator)
	for target_index := 0; target_index < len(t); target_index = next_word(t, target_index + 1) {
		if matches_words_at(w, t, 0, target_index, contiguous, &failed, &out) do return finish_reversed(out, allocator), true
	}
	return nil, false
}

// matches_words_contiguous with `contiguous = false`, usable as a Filter.
matches_words :: proc(word, target: string16, allocator := context.allocator) -> (matches: []Match, ok: bool) {
	return matches_words_contiguous(word, target, false, allocator)
}

// Cheap pre-check: returns false only for inputs that matches_words_at can't match either. Each ASCII lowercase letter
// and digit of `word` must appear in `target`, in order. Any other character (a word separator or a Korean character
// matched by its alternate codes) skips one target character, because every matched word character uses at least one.
@(private = "file")
can_match_words :: proc(word, target: string16) -> bool {
	if len(word) > len(target) do return false
	target_index := 0
	for i in 0 ..< len(word) {
		if code := int(word[i]); is_lower(code) || is_number(code) {
			for target_index < len(target) && target[target_index] != word[i] do target_index += 1
			if target_index >= len(target) do return false
		}
		target_index += 1
	}
	return true
}

@(private = "file")
matches_words_at :: proc(
	word, target: string16,
	word_index, target_index: int,
	contiguous: bool,
	failed: ^map[int]struct{},
	out: ^[dynamic]Match,
) -> bool {
	if word_index == len(word) do return true
	if target_index == len(target) do return false
	memo_key := word_index * (len(target) + 1) + target_index
	if memo_key in failed do return false

	code := int(word[word_index])
	extra := 0 // additional target characters of a match by alternate codes
	alt_chars: Korean_Alt_Chars
	exact := code == int(target[target_index])
	if !exact {
		// All of the alternate codes must match in order
		alt_chars = get_korean_alt_chars(code)
		alt_match, alt_exact := len(alt_chars) > 0, len(alt_chars) > 0
		for alt, k in alt_chars {
			c := text_char_code_at(target, target_index + k)
			if !characters_match(int(alt), c) do alt_match = false
			if int(alt) != c do alt_exact = false
		}
		if !characters_match(code, int(target[target_index])) {
			if !alt_match {
				failed[memo_key] = {}
				return false
			}
			extra = len(alt_chars) - 1
		}
		exact = alt_exact
	}

	next_word_index := target_index + extra + 1
	matched := matches_words_at(word, target, word_index + 1, next_word_index, contiguous, failed, out)
	if !contiguous {
		for !matched {
			next_word_index = next_word(target, next_word_index)
			if next_word_index >= len(target) do break
			matched = matches_words_at(word, target, word_index + 1, next_word_index, contiguous, failed, out)
			next_word_index += 1
		}
	}
	if !matched {
		failed[memo_key] = {}
		return false
	}
	// If the characters don't exactly match, then they must be word separators. We don't want to include this in the
	// matches but we don't want to throw the target out all together.
	if exact do join_head(out, {target_index, target_index + extra + 1})
	return true
}

@(private = "file")
next_word :: proc(word: string16, start: int) -> int {
	for i in start ..< len(word) {
		if is_word_separator(int(word[i])) || (i > 0 && is_word_separator(int(word[i - 1]))) do return i
	}
	return len(word)
}

// Fuzzy

// `new RegExp(convertSimple2RegExpPattern(word), 'i').exec(text)`: runs of `*` match any characters of a line, as many
// as possible; everything else is literal.
@(private = "file")
wildcard_search :: proc(word, text: string16) -> (match: Match, ok: bool) {
	match_from :: proc(word, text: string16, word_index, text_index: int) -> (end: int, ok: bool) {
		i, j := word_index, text_index
		for i < len(word) && word[i] != '*' {
			if j >= len(text) do return
			if word[i] != text[j] && js_canonicalize_unit(u32(word[i])) != js_canonicalize_unit(u32(text[j])) do return
			i += 1
			j += 1
		}
		if i == len(word) do return j, true
		for i < len(word) && word[i] == '*' do i += 1
		line_end := j
		for line_end < len(text) {
			c := text[line_end]
			if c == '\n' || c == '\r' || c == 0x2028 || c == 0x2029 do break
			line_end += 1
		}
		for k := line_end; k >= j; k -= 1 {
			if end, ok = match_from(word, text, i, k); ok do return
		}
		return 0, false
	}
	for start in 0 ..= len(text) {
		if end, found := match_from(word, text, 0, start); found do return {start, end}, true
	}
	return
}

matches_fuzzy :: proc(
	word, word_to_match_against: string16,
	enable_separate_substring_matching := false,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	if len(word) == 0 do return empty_matches(allocator), true
	// Wildcard Filter
	if match, found := wildcard_search(word, word_to_match_against); found do return one_match(match.start, match.end, allocator)
	// Default Filter
	if matches, ok = matches_prefix(word, word_to_match_against, allocator); ok do return
	if matches, ok = matches_camel_case(word, word_to_match_against, allocator); ok do return
	if enable_separate_substring_matching do return matches_sub_string(word, word_to_match_against, allocator)
	return matches_contiguous_sub_string(word, word_to_match_against, allocator)
}

// Match pattern against word in a fuzzy way. As in IntelliSense and faster and more powerful than `matches_fuzzy`.
matches_fuzzy2 :: proc(pattern, word: string16, allocator := context.allocator) -> (matches: []Match, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	temp := context.temp_allocator
	score := fuzzy_score(
		pattern,
		text_to_lower_case(pattern, temp),
		0,
		word,
		text_to_lower_case(word, temp),
		0,
		{first_match_can_be_weak = true, boost_full_match = true},
		temp,
	) or_return
	return create_matches(score, allocator), true
}

// Skips characters at the start of the pattern until it matches; else a score of 0 without matches.
any_score :: proc(
	pattern, low_pattern: string16,
	pattern_pos: int,
	word, low_word: string16,
	word_pos: int,
	allocator := context.allocator,
) -> Fuzzy_Score {
	for pos in pattern_pos ..< min(13, len(pattern)) {
		result, ok := fuzzy_score(
			pattern,
			low_pattern,
			pos,
			word,
			low_word,
			word_pos,
			{first_match_can_be_weak = true, boost_full_match = true},
			allocator,
		)
		if ok do return result
	}
	return {word_start = word_pos}
}

//#region --- fuzzyScore ---

// An owned value; free with fuzzy_score_destroy. Upstream's array [score, wordStart, ...matches].
Fuzzy_Score :: struct {
	score:      int,
	word_start: int, // the offset at which matching started
	matches:    []int, // positions relative to word_start, the last match first
}

FUZZY_SCORE_DEFAULT :: Fuzzy_Score{-100, 0, nil} // No matches and value `-100`

fuzzy_score_is_default :: proc(score: Fuzzy_Score) -> bool {
	return score.score == -100 && score.word_start == 0 && len(score.matches) == 0
}

fuzzy_score_destroy :: proc(score: Fuzzy_Score, allocator := context.allocator) {delete(score.matches, allocator)}

create_matches :: proc(score: Fuzzy_Score, allocator := context.allocator) -> []Match {
	result := make([dynamic]Match, 0, len(score.matches), allocator)
	#reverse for m in score.matches {
		pos := m + score.word_start
		if n := len(result); n > 0 && result[n - 1].end == pos do result[n - 1].end = pos + 1
		else do append(&result, Match{pos, pos + 1})
	}
	return result[:]
}

@(private = "file")
MAX_LEN :: 128

@(private = "file")
Arrow :: enum u8 {
	None,
	Diag,
	Left,
	Left_Left,
}

@(private = "file")
Table :: [MAX_LEN + 1][MAX_LEN + 1]int

// Scratch space, main thread only. Like upstream it is not cleared between calls.
@(private = "file")
min_word_match_pos: [2 * MAX_LEN + 1]int // min word position for a certain pattern position
@(private = "file")
max_word_match_pos: [2 * MAX_LEN + 1]int // max word position for a certain pattern position
@(private = "file")
diag: Table // the length of a contiguous diagonal match
@(private = "file")
table: Table
@(private = "file")
arrows: [MAX_LEN + 1][MAX_LEN + 1]Arrow

@(private = "file")
is_separator_at_pos :: proc(value: string16, index: int) -> bool {
	if index < 0 || index >= len(value) do return false
	code, _ := text_code_point_at(value, index)
	switch code {
	case '_', '-', '.', ' ', '/', '\\', '\'', '"', ':', '$', '<', '>', '(', ')', '[', ']', '{', '}': return true
	}
	return is_emoji_imprecise(int(code))
}

@(private = "file")
is_whitespace_at_pos :: proc(value: string16, index: int) -> bool {
	return index >= 0 && index < len(value) && (value[index] == ' ' || value[index] == '\t')
}

@(private = "file")
is_upper_case_at_pos :: proc(pos: int, word, word_low: string16) -> bool {
	return text_char_code_at(word, pos) != text_char_code_at(word_low, pos)
}

// Whether the characters of the pattern occur in order in the word. Remembers the min word positions.
@(private = "file")
is_pattern_in_word :: proc(
	pattern_low: string16,
	pattern_pos, pattern_len: int,
	word_low: string16,
	word_pos, word_len: int,
) -> bool {
	p, w := pattern_pos, word_pos
	for p < pattern_len && w < word_len {
		if text_char_code_at(pattern_low, p) == text_char_code_at(word_low, w) {
			min_word_match_pos[p] = w
			p += 1
		}
		w += 1
	}
	return p == pattern_len // pattern must be exhausted
}

Fuzzy_Score_Options :: struct {
	first_match_can_be_weak: bool,
	boost_full_match:        bool,
}

FUZZY_SCORE_OPTIONS_DEFAULT :: Fuzzy_Score_Options{boost_full_match = true}

// The signature of fuzzy_score and its graceful variant.
Fuzzy_Scorer :: proc(
	pattern, low_pattern: string16,
	pattern_pos: int,
	word, low_word: string16,
	word_pos: int,
	options: Fuzzy_Score_Options,
	allocator: runtime.Allocator,
) -> (
	score: Fuzzy_Score,
	ok: bool,
)

fuzzy_score :: proc(
	pattern, pattern_low: string16,
	pattern_start: int,
	word, word_low: string16,
	word_start: int,
	options := FUZZY_SCORE_OPTIONS_DEFAULT,
	allocator := context.allocator,
) -> (
	result: Fuzzy_Score,
	ok: bool,
) {
	pattern_len := min(len(pattern), MAX_LEN)
	word_len := min(len(word), MAX_LEN)
	if pattern_start >= pattern_len || word_start >= word_len || pattern_len - pattern_start > word_len - word_start do return

	// Run a simple check if the characters of pattern occur (in order) at all in word. If that isn't the case we stop
	// because no match will be possible
	if !is_pattern_in_word(pattern_low, pattern_start, pattern_len, word_low, word_start, word_len) do return

	// Find the max matching word position for each pattern position
	// NOTE: the min matching word position was filled in above, in the `is_pattern_in_word` call
	fill_in_max_word_match_pos(pattern_len, word_len, pattern_start, word_start, pattern_low, word_low)

	NO_SCORE :: min(int)
	row, column := 1, 1
	has_strong_first_match := false

	// There will be a match, fill in tables
	for pattern_pos := pattern_start; pattern_pos < pattern_len; pattern_pos += 1 {
		// Reduce search space to possible matching word positions and to possible access from next row
		min_pos := min_word_match_pos[pattern_pos]
		max_pos := max_word_match_pos[pattern_pos]
		next_max_pos := max_word_match_pos[pattern_pos + 1] if pattern_pos + 1 < pattern_len else word_len

		column = min_pos - word_start + 1
		for word_pos := min_pos; word_pos < next_max_pos; word_pos += 1 {
			score := NO_SCORE
			if word_pos <= max_pos {
				score = do_score(
					pattern, pattern_low, pattern_pos, pattern_start,
					word, word_low, word_pos, word_len, word_start,
					diag[row - 1][column - 1] == 0,
					&has_strong_first_match,
				)
			}
			can_come_diag := score != NO_SCORE
			diag_score := score + table[row - 1][column - 1] if can_come_diag else 0

			// penalty for a gap start
			can_come_left := word_pos > min_pos
			left_score := 0
			if can_come_left do left_score = table[row][column - 1] + (-5 if diag[row][column - 1] > 0 else 0)

			can_come_left_left := word_pos > min_pos + 1 && diag[row][column - 1] > 0
			left_left_score := 0
			if can_come_left_left do left_left_score = table[row][column - 2] + (-5 if diag[row][column - 2] > 0 else 0)

			if can_come_left_left && (!can_come_left || left_left_score >= left_score) && (!can_come_diag || left_left_score >= diag_score) {
				// always prefer choosing left left to jump over a diagonal because that means a match is earlier in the word
				table[row][column] = left_left_score
				arrows[row][column] = .Left_Left
				diag[row][column] = 0
			} else if can_come_left && (!can_come_diag || left_score >= diag_score) {
				// always prefer choosing left since that means a match is earlier in the word
				table[row][column] = left_score
				arrows[row][column] = .Left
				diag[row][column] = 0
			} else {
				assert(can_come_diag, "not possible")
				table[row][column] = diag_score
				arrows[row][column] = .Diag
				diag[row][column] = diag[row - 1][column - 1] + 1
			}
			column += 1
		}
		row += 1
	}

	if !has_strong_first_match && !options.first_match_can_be_weak do return

	row -= 1
	column -= 1
	result.score = table[row][column]
	result.word_start = word_start
	matches := make([]int, row, allocator)
	match_count := 0
	backwards_diag_length := 0
	max_match_column := 0

	for row >= 1 {
		// Find the column where we go diagonally up
		diag_column := column
		for {
			arrow := arrows[row][diag_column]
			if arrow == .Left_Left do diag_column -= 2
			else if arrow == .Left do diag_column -= 1
			else do break // found the diagonal
			if diag_column < 1 do break
		}

		// Overturn the "forwards" decision if keeping the "backwards" diagonal would give a better match
		if backwards_diag_length > 1 && // only if we would have a contiguous match of 3 characters
		   // only if we can do a contiguous match diagonally
		   text_char_code_at(pattern_low, pattern_start + row - 1) == text_char_code_at(word_low, word_start + column - 1) &&
		   // only if the forwards chose diagonal is not an uppercase
		   !is_upper_case_at_pos(diag_column + word_start - 1, word, word_low) &&
		   // only if our contiguous match would be longer than the "forwards" contiguous match
		   backwards_diag_length + 1 > diag[row][diag_column] {
			diag_column = column
		}

		if diag_column == column do backwards_diag_length += 1 // this is a contiguous match
		else do backwards_diag_length = 1

		// remember the last matched column
		if max_match_column == 0 do max_match_column = diag_column

		row -= 1
		column = diag_column - 1
		matches[match_count] = column
		match_count += 1
	}
	result.matches = matches

	// the word matches the pattern with all characters! giving the score a total match boost
	if word_len - word_start == pattern_len && options.boost_full_match do result.score += 2

	// Add 1 penalty for each skipped character in the word
	result.score -= max_match_column - pattern_len
	return result, true
}

@(private = "file")
fill_in_max_word_match_pos :: proc(pattern_len, word_len, pattern_start, word_start: int, pattern_low, word_low: string16) {
	pattern_pos, word_pos := pattern_len - 1, word_len - 1
	for pattern_pos >= pattern_start && word_pos >= word_start {
		if text_char_code_at(pattern_low, pattern_pos) == text_char_code_at(word_low, word_pos) {
			max_word_match_pos[pattern_pos] = word_pos
			pattern_pos -= 1
		}
		word_pos -= 1
	}
}

@(private = "file")
do_score :: proc(
	pattern, pattern_low: string16,
	pattern_pos, pattern_start: int,
	word, word_low: string16,
	word_pos, word_len, word_start: int,
	new_match_start: bool,
	out_first_match_strong: ^bool,
) -> int {
	if text_char_code_at(pattern_low, pattern_pos) != text_char_code_at(word_low, word_pos) do return min(int)

	score := 1
	is_gap_location := false
	if word_pos == pattern_pos - pattern_start {
		// common prefix: `foobar <-> foobaz`
		//                            ^^^^^
		score = 7 if pattern[pattern_pos] == word[word_pos] else 5
	} else if is_upper_case_at_pos(word_pos, word, word_low) && (word_pos == 0 || !is_upper_case_at_pos(word_pos - 1, word, word_low)) {
		// hitting upper-case: `foo <-> forOthers`
		//                              ^^ ^
		score = 7 if pattern[pattern_pos] == word[word_pos] else 5
		is_gap_location = true
	} else if is_separator_at_pos(word_low, word_pos) && (word_pos == 0 || !is_separator_at_pos(word_low, word_pos - 1)) {
		// hitting a separator: `. <-> foo.bar`
		//                                ^
		score = 5
	} else if is_separator_at_pos(word_low, word_pos - 1) || is_whitespace_at_pos(word_low, word_pos - 1) {
		// post separator: `foo <-> bar_foo`
		//                              ^^^
		score = 5
		is_gap_location = true
	}

	if score > 1 && pattern_pos == pattern_start do out_first_match_strong^ = true

	if !is_gap_location {
		is_gap_location =
			is_upper_case_at_pos(word_pos, word, word_low) ||
			is_separator_at_pos(word_low, word_pos - 1) ||
			is_whitespace_at_pos(word_low, word_pos - 1)
	}

	if pattern_pos == pattern_start { 	// first character in pattern
		if word_pos > word_start {
			// the first pattern character would match a word character that is not at the word start
			// so introduce a penalty to account for the gap preceding this match
			score -= 3 if is_gap_location else 5
		}
	} else if new_match_start {
		// this would be the beginning of a new match (i.e. there would be a gap before this location)
		score += 2 if is_gap_location else 0
	} else {
		// this is part of a contiguous match, so give it a slight bonus, but do so only if it would not be a preferred gap
		// location
		score += 0 if is_gap_location else 1
	}

	if word_pos + 1 == word_len {
		// we always penalize gaps, but this gives unfair advantages to a match that would match the last character in the
		// word so pretend there is a gap after the last character in the word to normalize things
		score -= 3 if is_gap_location else 5
	}
	return score
}

//#endregion

//#region --- graceful ---

// Also tries up to 7 permutations of the pattern that swap neighbouring characters, e.g. `cnoso` becomes `conso`, `cnsoo`
// and `cnoos`, and takes the best score, even if the original pattern matches.
fuzzy_score_graceful_aggressive :: proc(
	pattern, low_pattern: string16,
	pattern_pos: int,
	word, low_word: string16,
	word_pos: int,
	options := FUZZY_SCORE_OPTIONS_DEFAULT,
	allocator := context.allocator,
) -> (
	top: Fuzzy_Score,
	ok: bool,
) {
	top, ok = fuzzy_score(pattern, low_pattern, pattern_pos, word, low_word, word_pos, options, allocator)
	if len(pattern) < 3 do return

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	for moving_pos in pattern_pos + 1 ..< min(7, len(pattern) - 1) {
		if pattern[moving_pos] == pattern[moving_pos + 1] do continue
		new_pattern := text_clone_utf16(pattern, context.temp_allocator)
		units := text_units(new_pattern)
		units[moving_pos], units[moving_pos + 1] = units[moving_pos + 1], units[moving_pos]
		candidate := fuzzy_score(
			new_pattern,
			text_to_lower_case(new_pattern, context.temp_allocator),
			pattern_pos,
			word,
			low_word,
			word_pos,
			options,
			allocator,
		) or_continue
		candidate.score -= 3 // permutation penalty
		if !ok || candidate.score > top.score {
			fuzzy_score_destroy(top, allocator)
			top, ok = candidate, true
		} else {
			fuzzy_score_destroy(candidate, allocator)
		}
	}
	return
}

//#endregion
