// Ported from vscode/src/vs/base/common/fuzzyScorer.ts (MIT)
// The scorer for symbols and the query normalizer.
package base

import "base:runtime"
import "core:slice"

// Upstream's [score, matches]. A missing match is `ok = false`. Matches are owned by the caller.
Fuzzy_Score2 :: struct {
	score:   int,
	matches: []Match,
}

// Scores a target against all pieces of a query. All pieces have to match.
score_fuzzy2_query :: proc(
	target: string16,
	query: ^Prepared_Query,
	pattern_start := 0,
	word_start := 0,
	allocator := context.allocator,
) -> (
	result: Fuzzy_Score2,
	ok: bool,
) {
	// Score: single input
	if len(query.values) <= 1 do return score_fuzzy2_piece(target, &query.piece, pattern_start, word_start, allocator)

	// Score: multiple inputs
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	total_matches := make([dynamic]Match, 0, 16, context.temp_allocator)
	total_score := 0
	for &piece in query.values {
		score := score_fuzzy2_piece(target, &piece, pattern_start, word_start, context.temp_allocator) or_return
		total_score += score.score
		append(&total_matches, ..score.matches)
	}
	// if we have a score, ensure that the positions are sorted in ascending order and distinct
	return {total_score, normalize_matches(total_matches[:], allocator)}, true
}

score_fuzzy2_piece :: proc(
	target: string16,
	query: ^Prepared_Query_Piece,
	pattern_start := 0,
	word_start := 0,
	allocator := context.allocator,
) -> (
	result: Fuzzy_Score2,
	ok: bool,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	score := fuzzy_score(
		query.normalized,
		query.normalized_lowercase,
		pattern_start,
		target,
		text_to_lower_case(target, context.temp_allocator),
		word_start,
		{first_match_can_be_weak = true, boost_full_match = true},
		context.temp_allocator,
	) or_return
	return {score.score, create_matches(score, allocator)}, true
}

score_fuzzy2 :: proc {
	score_fuzzy2_query,
	score_fuzzy2_piece,
}

@(private = "file")
normalize_matches :: proc(matches: []Match, allocator: runtime.Allocator) -> []Match {
	// sort matches by start to be able to normalize
	slice.stable_sort_by(matches, proc(a, b: Match) -> bool {return a.start < b.start})
	// merge matches that overlap or touch
	result := make([dynamic]Match, 0, len(matches), allocator)
	for m in matches {
		if n := len(result); n > 0 && result[n - 1].end >= m.start do result[n - 1].end = max(result[n - 1].end, m.end)
		else do append(&result, m)
	}
	return result[:]
}

Prepared_Query_Piece :: struct {
	// The original query as provided as input.
	original, original_lowercase:     string16,
	// Original normalized to platform separators: `\` on Windows, `/` elsewhere
	path_normalized:                  string16,
	// In addition to the normalized path, has whitespace, wildcards, quotes, ellipsis, and trailing hash characters
	// removed.
	normalized, normalized_lowercase: string16,
	// The query is wrapped in quotes which means this query must be a substring of the input. In other words, no fuzzy
	// matching is used.
	expect_contiguous_match:          bool,
}

// Owns all of its strings; free with prepared_query_destroy.
Prepared_Query :: struct {
	using piece:             Prepared_Query_Piece,
	values:                  []Prepared_Query_Piece, // query split by spaces into pieces
	contains_path_separator: bool,
}

@(private = "file")
prepare_piece :: proc(original: string16, allocator: runtime.Allocator) -> (piece: Prepared_Query_Piece) {
	other_separator: u16 = '/' when ODIN_OS == .Windows else '\\'
	piece.original = text_clone_utf16(original, allocator)
	piece.original_lowercase = text_to_lower_case(original, allocator)
	// Help users to search for paths with the separator of the other platform
	piece.path_normalized = text_clone_utf16(original, allocator)
	for &u in text_units(piece.path_normalized) do if u == other_separator do u = u16(PATH_SEP[0])

	// remove certain characters that help find better results:
	// - quotes: are used for exact match search
	// - wildcards: are used for fuzzy matching
	// - whitespace: are used to separate queries
	// - ellipsis: sometimes used to indicate any path segments
	// - trailing hash: used by some language servers (e.g. rust-analyzer) as query modifiers
	buf := text_buffer(u16, len(original), allocator)
	for u in text_units(piece.path_normalized) {
		if u != '*' && u != 0x2026 && u != '"' && !text_is_white_space(u32(u)) do append(&buf, u)
	}
	if n := len(buf); n > 1 && buf[n - 1] == '#' do pop(&buf)
	piece.normalized = text_finish(buf)
	piece.normalized_lowercase = text_to_lower_case(piece.normalized, allocator)
	// If a query is wrapped in quotes, the user does not want to use fuzzy search for this query.
	piece.expect_contiguous_match = len(original) > 0 && original[0] == '"' && original[len(original) - 1] == '"'
	return
}

@(private = "file")
piece_destroy :: proc(piece: Prepared_Query_Piece, allocator: runtime.Allocator) {
	text_delete_utf16(piece.original, allocator)
	text_delete_utf16(piece.original_lowercase, allocator)
	text_delete_utf16(piece.path_normalized, allocator)
	text_delete_utf16(piece.normalized, allocator)
	text_delete_utf16(piece.normalized_lowercase, allocator)
}

// Prepares a search value for scoring by removing unwanted characters and allowing to score on multiple pieces separated
// by whitespace character.
prepare_query :: proc(original: string16, allocator := context.allocator) -> (query: Prepared_Query) {
	query.piece = prepare_piece(original, allocator)
	query.contains_path_separator = text_index_of(query.path_normalized, string16(PATH_SEP)) >= 0

	parts := text_split(original, string16(" "))
	defer delete(parts)
	if len(parts) > 1 {
		values := make([dynamic]Prepared_Query_Piece, 0, len(parts), allocator)
		for part in parts {
			piece := prepare_piece(part, allocator)
			if len(piece.normalized) > 0 do append(&values, piece)
			else do piece_destroy(piece, allocator)
		}
		query.values = values[:]
	}
	return
}

prepared_query_destroy :: proc(query: ^Prepared_Query, allocator := context.allocator) {
	piece_destroy(query.piece, allocator)
	for v in query.values do piece_destroy(v, allocator)
	delete(query.values, allocator)
	query^ = {}
}

piece_to_query_single :: proc(piece: Prepared_Query_Piece, allocator := context.allocator) -> Prepared_Query {
	return prepare_query(piece.original, allocator)
}
piece_to_query_many :: proc(pieces: []Prepared_Query_Piece, allocator := context.allocator) -> Prepared_Query {
	originals := make([]string16, len(pieces))
	defer delete(originals)
	for p, i in pieces do originals[i] = p.original
	joined := text_join_utf16(originals, " ")
	defer text_delete_utf16(joined)
	return prepare_query(joined, allocator)
}
piece_to_query :: proc {
	piece_to_query_single,
	piece_to_query_many,
}
