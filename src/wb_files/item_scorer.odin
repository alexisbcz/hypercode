// Ported from vscode/src/vs/base/common/fuzzyScorer.ts, regions "Fuzzy scorer", "Item (label, description, path) scorer" and "Comparers"
// (MIT)
package wb_files

import "base:runtime"
import "core:math"
import "core:slice"
import "hc:base"

PATH_IDENTITY_SCORE :: 1 << 18
LABEL_PREFIX_SCORE_THRESHOLD :: 1 << 17
LABEL_SCORE_THRESHOLD :: 1 << 16

// What the scorer sees of an item. Empty = it has none.
Scorable :: struct {
	label:       string16,
	description: string16,
	path:        string16, // for a file
}

Item_Score :: struct {
	score:             int, // 0 = no match
	label_match:       []base.Match,
	description_match: []base.Match,
}

// Buffers that are used again for the next item. The zero value is ready; for one thread at a time.
Item_Scorer :: struct {
	scores:    [dynamic]i32,
	matches:   [dynamic]i32,
	lower:     [dynamic]u16,
	joined:    [dynamic]u16,
	positions: [dynamic]int,
}

item_scorer_init :: proc(s: ^Item_Scorer, allocator := context.allocator) {
	s.scores.allocator, s.matches.allocator, s.lower.allocator, s.joined.allocator, s.positions.allocator = allocator, allocator, allocator, allocator, allocator
}

item_scorer_destroy :: proc(s: ^Item_Scorer) {
	delete(s.scores)
	delete(s.matches)
	delete(s.lower)
	delete(s.joined)
	delete(s.positions)
	s^ = {}
}

@(private = "file")
is_separator :: proc "contextless" (c: u16) -> bool {return c == '/' || c == '\\'}

@(private = "file")
units :: proc "contextless" (s: string16) -> []u16 {return transmute([]u16)s}

// `s.positions` has the units of the target that match, in ascending order.
@(private = "file")
score_fuzzy :: proc(s: ^Item_Scorer, target_text, query_text, query_lower_text: string16, allow_non_contiguous: bool) -> int {
	target, query, query_lower := units(target_text), units(query_text), units(query_lower_text)
	n, m := len(target), len(query)
	if n == 0 || m == 0 || n < m || len(query_lower) < m do return 0

	resize(&s.lower, n)
	lower := s.lower[:]
	ascii := true
	for c, i in target {
		lower[i] = c + 32 if c >= 'A' && c <= 'Z' else c
		ascii &&= c < 0x80
	}
	if !ascii {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		// Longer when lower case expands a character: what does not fit is not compared
		copy(lower, units(base.text_to_lower_case(target_text, context.temp_allocator)))
	}

	q := 0
	for i := 0; i < n && q < m; i += 1 do if query_lower[q] == lower[i] || is_separator(query_lower[q]) && is_separator(lower[i]) do q += 1
	if q < m do return 0

	resize(&s.scores, n * m)
	resize(&s.matches, n * m)
	scores, matches := s.scores[:], s.matches[:]
	for qi in 0 ..< m {
		row := qi * n
		c := query_lower[qi]
		separator := is_separator(c)
		for ti in 0 ..< n {
			left := scores[row + ti - 1] if ti > 0 else 0
			scores[row + ti] = left
			matches[row + ti] = 0
			if c != lower[ti] && !(separator && is_separator(lower[ti])) do continue
			diagonal, sequence: i32
			if qi > 0 {
				if ti > 0 do diagonal, sequence = scores[row - n + ti - 1], matches[row - n + ti - 1]
				if diagonal == 0 do continue // the characters before must have matched
			}
			score := diagonal + char_score(query[qi], target, ti, sequence)
			if score < left do continue
			// An index above 0 only has a score when the match is contiguous so far
			if allow_non_contiguous || qi > 0 || n - ti >= m && slice.equal(lower[ti:][:m], query_lower[:m]) {
				matches[row + ti] = sequence + 1
				scores[row + ti] = score
			}
		}
	}

	clear(&s.positions)
	for qi, ti := m - 1, n - 1; qi >= 0 && ti >= 0; ti -= 1 {
		if matches[qi * n + ti] == 0 do continue
		append(&s.positions, ti)
		qi -= 1
	}
	slice.reverse(s.positions[:])
	return int(scores[n * m - 1])
}

@(private = "file")
char_score :: proc "contextless" (query_char: u16, target: []u16, index: int, sequence: i32) -> i32 {
	score := i32(1)
	// Up to 3 in sequence get the full bonus, the others half of it
	if sequence > 0 do score += min(sequence, 3) * 6 + max(0, sequence - 3) * 3
	if query_char == target[index] do score += 1
	if index == 0 do return score + 8
	switch target[index - 1] {
	case '/', '\\': score += 5
	case '_', '-', '.', ' ', '\'', '"', ':': score += 4
	case: if sequence == 0 && target[index] >= 'A' && target[index] <= 'Z' do score += 2
	}
	return score
}

// Matches are in the allocator.
score_item_fuzzy :: proc(s: ^Item_Scorer, item: Scorable, query: ^base.Prepared_Query, allow_non_contiguous: bool, allocator := context.allocator) -> Item_Score {
	if len(query.normalized) == 0 || len(item.label) == 0 do return {}
	prefer_label := len(item.path) == 0 || !query.contains_path_separator

	// Identity matches on the full path are highest
	if len(item.path) > 0 && equals_ignore_case(query.path_normalized, item.path) {
		result := Item_Score{score = PATH_IDENTITY_SCORE, label_match = make([]base.Match, 1, allocator)}
		result.label_match[0] = {0, len(item.label)}
		if len(item.description) > 0 {
			result.description_match = make([]base.Match, 1, allocator)
			result.description_match[0] = {0, len(item.description)}
		}
		return result
	}
	if len(query.values) <= 1 do return score_single(s, item, &query.piece, prefer_label, allow_non_contiguous, allocator)

	// All pieces have to match
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	total := 0
	label := make([dynamic]base.Match, context.temp_allocator)
	description := make([dynamic]base.Match, context.temp_allocator)
	for &piece in query.values {
		one := score_single(s, item, &piece, prefer_label, allow_non_contiguous, context.temp_allocator)
		if one.score == 0 do return {}
		total += one.score
		append(&label, ..one.label_match)
		append(&description, ..one.description_match)
	}
	return {total, normalize_matches(label[:], allocator), normalize_matches(description[:], allocator)}
}

@(private = "file")
equals_ignore_case :: proc(a, b: string16) -> bool {
	when ODIN_OS == .Linux do return a == b
	x, y := units(a), units(b)
	if len(x) != len(y) do return false
	ascii := true
	for i in 0 ..< len(x) {
		if x[i] >= 0x80 || y[i] >= 0x80 {
			ascii = false
			break
		}
		if (x[i] + 32 if x[i] >= 'A' && x[i] <= 'Z' else x[i]) != (y[i] + 32 if y[i] >= 'A' && y[i] <= 'Z' else y[i]) do return false
	}
	if ascii do return true
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return base.text_to_lower_case(a, context.temp_allocator) == base.text_to_lower_case(b, context.temp_allocator)
}

@(private = "file")
score_single :: proc(s: ^Item_Scorer, item: Scorable, query: ^base.Prepared_Query_Piece, prefer_label, allow_non_contiguous: bool, allocator: runtime.Allocator) -> Item_Score {
	non_contiguous := allow_non_contiguous && !query.expect_contiguous_match
	if prefer_label || len(item.description) == 0 {
		if score := score_fuzzy(s, item.label, query.normalized, query.normalized_lowercase, non_contiguous); score != 0 {
			// A match at the start of the label wins over all others, and the more so the more of the label it covers
			size := len(query.normalized)
			if len(item.label) >= size && equals_ignore_case(query.normalized, item.label[:size]) {
				match := make([]base.Match, 1, allocator)
				match[0] = {0, size}
				boost := int(math.floor(f64(size) / f64(len(item.label)) * 100 + 0.5))
				return {score = LABEL_PREFIX_SCORE_THRESHOLD + boost + score, label_match = match}
			}
			return {score = LABEL_SCORE_THRESHOLD + score, label_match = create_matches(s.positions[:], allocator)}
		}
	}
	if len(item.description) == 0 do return {}

	clear(&s.joined)
	append(&s.joined, ..units(item.description))
	if len(item.path) > 0 do append(&s.joined, '/')
	prefix := len(s.joined)
	append(&s.joined, ..units(item.label))
	score := score_fuzzy(s, string16(s.joined[:]), query.normalized, query.normalized_lowercase, non_contiguous)
	if score == 0 do return {}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	label := make([dynamic]base.Match, allocator)
	description := make([dynamic]base.Match, allocator)
	for h in create_matches(s.positions[:], context.temp_allocator) {
		switch {
		case h.start < prefix && h.end > prefix:
			append(&label, base.Match{0, h.end - prefix})
			append(&description, base.Match{h.start, prefix})
		case h.start >= prefix: append(&label, base.Match{h.start - prefix, h.end - prefix})
		case: append(&description, h)
		}
	}
	return {score, label[:], description[:]}
}

@(private = "file")
create_matches :: proc(offsets: []int, allocator: runtime.Allocator) -> []base.Match {
	out := make([dynamic]base.Match, allocator)
	for at in offsets {
		if len(out) > 0 && out[len(out) - 1].end == at do out[len(out) - 1].end += 1
		else do append(&out, base.Match{at, at + 1})
	}
	return out[:]
}

@(private = "file")
normalize_matches :: proc(matches: []base.Match, allocator: runtime.Allocator) -> []base.Match {
	slice.stable_sort_by(matches, proc(a, b: base.Match) -> bool {return a.start < b.start})
	out := make([dynamic]base.Match, allocator)
	for m in matches {
		if len(out) > 0 && out[len(out) - 1].end >= m.start do out[len(out) - 1].end = max(out[len(out) - 1].end, m.end)
		else do append(&out, m)
	}
	return out[:]
}

// All that decides about the order of two items but their texts, so that the matches need not be kept.
Item_Rank :: struct {
	score:         i32,
	label_match:   i32, // from the first to the last match in the label
	label_length:  i32,
	has_label:     bool, // matches in it
	distance:      i32, // from the first match to the last one in description and label
	label_and_description: i32,
	path_length:   i32,
}

item_rank :: proc(item: Scorable, score: Item_Score) -> Item_Rank {
	r := Item_Rank {
		score = i32(score.score), label_length = i32(len(item.label)), has_label = len(score.label_match) > 0,
		label_and_description = i32(len(item.label) + len(item.description)), path_length = i32(len(item.path)),
	}
	l, d := score.label_match, score.description_match
	if len(l) > 0 do r.label_match = i32(l[len(l) - 1].end - l[0].start)
	start, end := -1, -1
	if len(d) > 0 do start = d[0].start
	else if len(l) > 0 do start = l[0].start
	if len(l) > 0 do end = l[len(l) - 1].end + (len(item.description) if len(d) > 0 else 0)
	else if len(d) > 0 do end = d[len(d) - 1].end
	r.distance = i32(end - start)
	return r
}

// < 0 when `a` comes first. 0: the texts decide, see compare_scorables. Any thread.
compare_item_ranks :: proc "contextless" (a, b: Item_Rank) -> int {
	if a.score != b.score do return -1 if a.score > b.score else 1 // identity, prefix, label, others: in this order by their value
	if a.score > LABEL_SCORE_THRESHOLD && a.score != PATH_IDENTITY_SCORE {
		if a.score < LABEL_PREFIX_SCORE_THRESHOLD && a.has_label && b.has_label && a.label_match != b.label_match {
			return int(a.label_match - b.label_match)
		}
	}
	if a.score > LABEL_SCORE_THRESHOLD && a.label_length != b.label_length do return int(a.label_length - b.label_length)
	if a.has_label != b.has_label do return -1 if a.has_label else 1
	if a.distance != 0 && b.distance != 0 && a.distance != b.distance do return int(a.distance - b.distance)
	if a.label_and_description != b.label_and_description do return int(a.label_and_description - b.label_and_description)
	if a.path_length != 0 && b.path_length != 0 && a.path_length != b.path_length do return int(a.path_length - b.path_length)
	return 0
}

// The rest of the order when the ranks are equal. Main thread, because of the collation.
compare_scorables :: proc(a, b: Scorable, query: ^base.Prepared_Query) -> int {
	x, y := a.label, b.label
	if x == y do x, y = a.description, b.description
	if len(x) == 0 || len(y) == 0 || x == y do x, y = a.path, b.path
	if len(x) == 0 || len(y) == 0 || x == y do return 0
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	t := context.temp_allocator
	return base.compare_anything(base.utf16_to_string(x, t), base.utf16_to_string(y, t), base.utf16_to_string(query.normalized, t))
}
