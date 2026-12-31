// Ported from vscode/src/vs/editor/common/tokens/sparseTokensStore.ts (MIT)
package editor_common

import "base:runtime"
import "core:time"
import "hc:base"

// The semantic tokens of a text model.
Sparse_Tokens_Store :: struct {
	pieces:      [dynamic]Sparse_Multiline_Tokens, // owned, sorted
	is_complete: bool,
	last_report: time.Tick,
	reported:    bool,
}

sparse_tokens_store_init :: proc(s: ^Sparse_Tokens_Store, allocator := context.allocator) {
	s^ = {}
	s.pieces.allocator = allocator
}

sparse_tokens_store_destroy :: proc(s: ^Sparse_Tokens_Store) {
	sparse_tokens_store_flush(s)
	delete(s.pieces)
}

sparse_tokens_store_flush :: proc(s: ^Sparse_Tokens_Store) {
	for &p in s.pieces do sparse_multiline_tokens_destroy(&p)
	clear(&s.pieces)
	s.is_complete = false
}

sparse_tokens_store_is_empty :: proc(s: ^Sparse_Tokens_Store) -> bool {return len(s.pieces) == 0}

@(private = "file")
report_if_invalid :: proc(s: ^Sparse_Tokens_Store, p: ^Sparse_Multiline_Tokens, model: ^Text_Model) {
	if sparse_multiline_tokens_is_valid(p, model) do return
	now := time.tick_now()
	if s.reported && time.tick_diff(s.last_report, now) < 6 * time.Second do return // 10 times per minute
	s.reported = true
	s.last_report = now
	base.on_unexpected_error(base.error_create("Invalid semantic tokens: they lie outside of the text"))
}

// Takes over the pieces, but not the slice.
sparse_tokens_store_set :: proc(s: ^Sparse_Tokens_Store, pieces: []Sparse_Multiline_Tokens, is_complete: bool, model: ^Text_Model) {
	sparse_tokens_store_flush(s)
	append(&s.pieces, ..pieces)
	s.is_complete = is_complete
	for &p in s.pieces do report_if_invalid(s, &p, model)
}

// Replaces the tokens in a range. Takes over the pieces, but not the slice. Returns the range that changed.
sparse_tokens_store_set_partial :: proc(s: ^Sparse_Tokens_Store, raw_range: Range, pieces: []Sparse_Multiline_Tokens) -> Range {
	range := raw_range
	if len(pieces) > 0 {
		first, first_ok := sparse_multiline_tokens_get_range(&pieces[0])
		last, last_ok := sparse_multiline_tokens_get_range(&pieces[len(pieces) - 1])
		if !first_ok || !last_ok {
			for &p in pieces do sparse_multiline_tokens_destroy(&p)
			return raw_range
		}
		range = range_plus_range(range_plus_range(raw_range, first), last)
	}

	insert_position := -1
	mark :: proc(insert_position: ^int, index: int) {
		if insert_position^ < 0 do insert_position^ = index
	}
	for i := 0; i < len(s.pieces); i += 1 {
		p := &s.pieces[i]
		if p.end_line_number < range.start_line_number do continue // this piece is before the range
		if p.start_line_number > range.end_line_number {
			// this piece is after the range, so mark the spot before this piece
			// as a good insertion position and stop looping
			mark(&insert_position, i)
			break
		}
		// this piece might intersect with the range
		sparse_multiline_tokens_remove_tokens(p, range)
		if len(p.tokens) == 0 {
			// remove the piece if it became empty
			sparse_multiline_tokens_destroy(p)
			ordered_remove(&s.pieces, i)
			i -= 1
			continue
		}
		if p.end_line_number < range.start_line_number do continue // after removal, this piece is before the range
		if p.start_line_number > range.end_line_number {
			mark(&insert_position, i) // after removal, this piece is after the range
			continue
		}
		// after removal, this piece contains the range
		a, b := sparse_multiline_tokens_split(p, range)
		if len(a.tokens) == 0 || len(b.tokens) == 0 {
			// this piece is actually after the range, or before it
			if len(a.tokens) == 0 do mark(&insert_position, i)
			sparse_multiline_tokens_destroy(&a)
			sparse_multiline_tokens_destroy(&b)
			continue
		}
		sparse_multiline_tokens_destroy(p)
		s.pieces[i] = a
		i += 1
		inject_at(&s.pieces, i, b)
		mark(&insert_position, i)
	}
	if insert_position < 0 do insert_position = len(s.pieces)
	if len(pieces) > 0 do inject_at(&s.pieces, insert_position, ..pieces)
	return range
}

@(private = "file")
find_first_piece_with_line :: proc(pieces: []Sparse_Multiline_Tokens, line_number: int) -> int {
	low, high := 0, len(pieces) - 1
	for low < high {
		mid := low + (high - low) / 2
		if pieces[mid].end_line_number < line_number {
			low = mid + 1
		} else if pieces[mid].start_line_number > line_number {
			high = mid - 1
		} else {
			for mid > low && pieces[mid - 1].start_line_number <= line_number && line_number <= pieces[mid - 1].end_line_number do mid -= 1
			return mid
		}
	}
	return low
}

@(private = "file")
Sparse_Emitter :: struct {
	tokens:          [dynamic]u32,
	last_end_offset: int,
}

// Puts the semantic tokens of a line over its other tokens. Returns a_tokens itself if there are none, else new tokens.
sparse_tokens_store_add_sparse_tokens :: proc(s: ^Sparse_Tokens_Store, line_number: int, a_tokens: Line_Tokens, allocator := context.allocator) -> Line_Tokens {
	text_length := len(a_tokens.text)
	if text_length == 0 || len(s.pieces) == 0 do return a_tokens
	piece := &s.pieces[find_first_piece_with_line(s.pieces[:], line_number)]
	b_tokens := sparse_multiline_tokens_get_line_tokens(piece, line_number)
	if len(b_tokens) == 0 do return a_tokens

	a_len := line_tokens_get_count(a_tokens)
	a := 0
	e: Sparse_Emitter
	e.tokens = make([dynamic]u32, 0, 2 * (a_len + 2 * len(b_tokens)), allocator)
	emit :: proc(e: ^Sparse_Emitter, end_offset: int, metadata: u32) {
		if end_offset <= e.last_end_offset do return
		e.last_end_offset = end_offset
		append(&e.tokens, u32(end_offset), metadata)
	}

	for b in b_tokens {
		// bTokens is not validated yet, but aTokens is. We want to make sure that the LineTokens we return
		// are valid, so we clamp the ranges to ensure that.
		b_start := min(int(b.start_character), text_length)
		b_end := min(int(b.end_character), text_length)
		b_mask: u32
		if b.metadata & METADATA_SEMANTIC_USE_ITALIC != 0 do b_mask |= METADATA_ITALIC_MASK
		if b.metadata & METADATA_SEMANTIC_USE_BOLD != 0 do b_mask |= METADATA_BOLD_MASK
		if b.metadata & METADATA_SEMANTIC_USE_UNDERLINE != 0 do b_mask |= METADATA_UNDERLINE_MASK
		if b.metadata & METADATA_SEMANTIC_USE_STRIKETHROUGH != 0 do b_mask |= METADATA_STRIKETHROUGH_MASK
		if b.metadata & METADATA_SEMANTIC_USE_FOREGROUND != 0 do b_mask |= METADATA_FOREGROUND_MASK
		if b.metadata & METADATA_SEMANTIC_USE_BACKGROUND != 0 do b_mask |= METADATA_BACKGROUND_MASK
		merge :: proc(a_metadata: u32, b_metadata: u32, b_mask: u32) -> u32 {
			return (a_metadata &~ b_mask) | (b_metadata & b_mask)
		}

		// push any token from `a` that is before `b`
		for a < a_len && line_tokens_get_end_offset(a_tokens, a) <= b_start {
			emit(&e, line_tokens_get_end_offset(a_tokens, a), line_tokens_get_metadata(a_tokens, a))
			a += 1
		}
		// push the token from `a` if it intersects the token from `b`
		if a < a_len && line_tokens_get_start_offset(a_tokens, a) < b_start do emit(&e, b_start, line_tokens_get_metadata(a_tokens, a))
		// skip any tokens from `a` that are contained inside `b`
		for a < a_len && line_tokens_get_end_offset(a_tokens, a) < b_end {
			emit(&e, line_tokens_get_end_offset(a_tokens, a), merge(line_tokens_get_metadata(a_tokens, a), b.metadata, b_mask))
			a += 1
		}
		if a < a_len {
			emit(&e, b_end, merge(line_tokens_get_metadata(a_tokens, a), b.metadata, b_mask))
			if line_tokens_get_end_offset(a_tokens, a) == b_end do a += 1 // `a` ends exactly at the same spot as `b`!
		} else {
			// push the token from `b`
			emit(&e, b_end, merge(line_tokens_get_metadata(a_tokens, min(max(0, a - 1), a_len - 1)), b.metadata, b_mask))
		}
	}
	// push the remaining tokens from `a`
	for a < a_len {
		emit(&e, line_tokens_get_end_offset(a_tokens, a), line_tokens_get_metadata(a_tokens, a))
		a += 1
	}
	return line_tokens_create(e.tokens[:], a_tokens.text, a_tokens.language_id_codec)
}

sparse_tokens_store_accept_edit :: proc(s: ^Sparse_Tokens_Store, range: Range, eol_count, first_line_length, last_line_length: int, first_unit: u16) {
	count := 0
	for &p in s.pieces {
		sparse_multiline_tokens_accept_edit(&p, range, eol_count, first_line_length, last_line_length, first_unit)
		if len(p.tokens) == 0 {
			sparse_multiline_tokens_destroy(&p) // Remove empty pieces
			continue
		}
		s.pieces[count] = p
		count += 1
	}
	resize(&s.pieces, count)
}
