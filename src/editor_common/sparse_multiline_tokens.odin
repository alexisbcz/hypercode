// Ported from vscode/src/vs/editor/common/tokens/sparseMultilineTokens.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"

// A semantic token, 16 bytes.
Sparse_Token :: struct {
	delta_line:      u32, // from the start line of the block
	start_character: u32,
	end_character:   u32,
	metadata:        u32,
}

// Semantic tokens of consecutive lines. They need not cover all of the text.
Sparse_Multiline_Tokens :: struct {
	start_line_number: int,
	end_line_number:   int, // (inclusive) smaller than the start if there are no tokens
	tokens:            []Sparse_Token, // the memory is `len(tokens) + spare` long
	spare:             int,
	allocator:         runtime.Allocator,
}

// Takes over the tokens, which must be sorted. Also accepts them as one []u32 with four numbers per token.
sparse_multiline_tokens_create :: proc {
	sparse_multiline_tokens_create_from_tokens,
	sparse_multiline_tokens_create_from_numbers,
}

sparse_multiline_tokens_create_from_numbers :: proc(start_line_number: int, tokens: []u32, allocator := context.allocator) -> Sparse_Multiline_Tokens {
	return sparse_multiline_tokens_create_from_tokens(start_line_number, slice.reinterpret([]Sparse_Token, tokens), allocator)
}

sparse_multiline_tokens_create_from_tokens :: proc(start_line_number: int, tokens: []Sparse_Token, allocator := context.allocator) -> Sparse_Multiline_Tokens {
	p := Sparse_Multiline_Tokens{start_line_number = start_line_number, tokens = tokens, allocator = allocator}
	update_end_line_number(&p)
	return p
}

sparse_multiline_tokens_destroy :: proc(p: ^Sparse_Multiline_Tokens) {
	delete(raw_data(p.tokens)[:len(p.tokens) + p.spare], p.allocator)
	p^ = {}
}

@(private = "file")
max_delta_line :: proc(p: ^Sparse_Multiline_Tokens) -> int {
	return int(p.tokens[len(p.tokens) - 1].delta_line) if len(p.tokens) > 0 else -1
}

@(private = "file")
update_end_line_number :: proc(p: ^Sparse_Multiline_Tokens) {
	p.end_line_number = p.start_line_number + max_delta_line(p)
}

@(private = "file")
set_count :: proc(p: ^Sparse_Multiline_Tokens, count: int) {
	p.spare += len(p.tokens) - count
	p.tokens = p.tokens[:count]
}

sparse_multiline_tokens_is_empty :: proc(p: ^Sparse_Multiline_Tokens) -> bool {return len(p.tokens) == 0}

// The tokens of a line, borrowed until the next change.
sparse_multiline_tokens_get_line_tokens :: proc(p: ^Sparse_Multiline_Tokens, line_number: int) -> []Sparse_Token {
	if line_number < p.start_line_number || line_number > p.end_line_number do return nil
	delta := u32(line_number - p.start_line_number)
	lower_bound :: proc(tokens: []Sparse_Token, delta: u32) -> int {
		low, high := 0, len(tokens)
		for low < high {
			mid := (low + high) / 2
			if tokens[mid].delta_line < delta do low = mid + 1
			else do high = mid
		}
		return low
	}
	first := lower_bound(p.tokens, delta)
	return p.tokens[first:first + lower_bound(p.tokens[first:], delta + 1)]
}

sparse_multiline_tokens_get_range :: proc(p: ^Sparse_Multiline_Tokens) -> (range: Range, ok: bool) {
	if len(p.tokens) == 0 do return
	last := p.tokens[len(p.tokens) - 1]
	return {p.start_line_number, int(p.tokens[0].start_character) + 1, p.start_line_number + int(last.delta_line), int(last.end_character) + 1}, true
}

// A range relative to the block. Lines may be negative.
@(private = "file")
Delta_Range :: struct {
	start_line, start_character: int,
	end_line, end_character:     int,
}

@(private = "file")
to_delta :: proc(p: ^Sparse_Multiline_Tokens, range: Range) -> Delta_Range {
	return {range.start_line_number - p.start_line_number, range.start_column - 1, range.end_line_number - p.start_line_number, range.end_column - 1}
}

@(private = "file")
ends_before :: proc(t: Sparse_Token, r: Delta_Range) -> bool {
	line := int(t.delta_line)
	return line < r.start_line || (line == r.start_line && int(t.end_character) < r.start_character)
}

@(private = "file")
starts_after :: proc(t: Sparse_Token, r: Delta_Range) -> bool {
	line := int(t.delta_line)
	return line > r.end_line || (line == r.end_line && int(t.start_character) > r.end_character)
}

// Removes the tokens that intersect or touch a range.
sparse_multiline_tokens_remove_tokens :: proc(p: ^Sparse_Multiline_Tokens, range: Range) {
	r := to_delta(p, range)
	count := 0
	first_delta_line: u32 = 0
	for t in p.tokens {
		if !ends_before(t, r) && !starts_after(t, r) do continue
		if count == 0 do first_delta_line = t.delta_line
		p.tokens[count] = t
		p.tokens[count].delta_line -= first_delta_line
		count += 1
	}
	set_count(p, count)
	p.start_line_number += int(first_delta_line)
	update_end_line_number(p)
}

// The tokens before and the tokens after a range, owned by the caller.
sparse_multiline_tokens_split :: proc(p: ^Sparse_Multiline_Tokens, range: Range) -> (a, b: Sparse_Multiline_Tokens) {
	r := to_delta(p, range)
	first_after := len(p.tokens)
	before := make([dynamic]Sparse_Token, p.allocator)
	after := make([dynamic]Sparse_Token, p.allocator)
	b_delta_line: u32 = 0
	for t, i in p.tokens {
		if first_after == len(p.tokens) && ends_before(t, r) {
			append(&before, t)
		} else if starts_after(t, r) || first_after < i {
			if first_after == len(p.tokens) {
				first_after = i
				b_delta_line = t.delta_line
			}
			moved := t
			moved.delta_line -= b_delta_line
			append(&after, moved)
		}
	}
	shrink(&before)
	shrink(&after)
	return sparse_multiline_tokens_create(p.start_line_number, before[:], p.allocator),
	       sparse_multiline_tokens_create(p.start_line_number + int(b_delta_line), after[:], p.allocator)
}

// Moves the tokens with an edit. first_unit is the first unit of the new text, 0 if it is empty.
sparse_multiline_tokens_accept_edit :: proc(p: ^Sparse_Multiline_Tokens, range: Range, eol_count, first_line_length, last_line_length: int, first_unit: u16) {
	accept_delete_range(p, range)
	accept_insert_text(p, range_get_start_position(range), eol_count, first_line_length, last_line_length, first_unit)
	update_end_line_number(p)
}

@(private = "file")
accept_delete_range :: proc(p: ^Sparse_Multiline_Tokens, range: Range) {
	if range_is_empty(range) do return // Nothing to delete
	r := to_delta(p, range)
	if r.end_line < 0 {
		// this deletion occurs entirely before this block, so we only need to adjust line numbers
		p.start_line_number -= r.end_line - r.start_line
		return
	}
	last := max_delta_line(p)
	if r.start_line >= last + 1 do return // this deletion occurs entirely after this block, so there is nothing to do
	if r.start_line < 0 && r.end_line >= last + 1 {
		// this deletion completely encompasses this block
		p.start_line_number = 0
		set_count(p, 0)
		return
	}
	shift := 0
	if r.start_line < 0 {
		p.start_line_number += r.start_line
		shift = r.start_character
		r.start_line, r.start_character = 0, 0
	}
	delete_range(p, shift, r)
}

// horizontal_shift is for the tokens of the first line, if text of a line before the block now stands in front of them.
@(private = "file")
delete_range :: proc(p: ^Sparse_Multiline_Tokens, horizontal_shift: int, r: Delta_Range) {
	// This is a bit complex, here are the cases I used to think about this:
	//
	// 1. The token starts before the deletion range
	// 1a. The token is completely before the deletion range
	// 1b. The token starts before, the deletion range ends after the token
	// 1c. The token starts before, the deletion range ends inside the token (or precisely with it)
	//
	// 2. The token starts at the same position with the deletion range
	// 3. The token starts inside the deletion range
	// 4. The token starts after the deletion range
	deleted_line_count := r.end_line - r.start_line
	count := 0
	has_deleted_tokens := false
	loop: for t in p.tokens {
		line, start, end := int(t.delta_line), int(t.start_character), int(t.end_character)
		if line < r.start_line || (line == r.start_line && end <= r.start_character) {
			// 1a. The token is completely before the deletion range
			count += 1
			continue
		} else if line == r.start_line && start < r.start_character {
			// 1b, 1c
			// => the token survives, but it needs to shrink
			if line == r.end_line && end > r.end_character do end -= r.end_character - r.start_character
			else do end = r.start_character
		} else if line == r.start_line && start == r.start_character {
			// 2. The token starts at the same position with the deletion range
			if line == r.end_line && end > r.end_character {
				end -= r.end_character - r.start_character
			} else {
				has_deleted_tokens = true
				continue
			}
		} else if line < r.end_line || (line == r.end_line && start < r.end_character) {
			// 3. The token starts inside the deletion range
			if line == r.end_line && end > r.end_character {
				// 3c. The token starts inside the deletion range, and ends after the deletion range
				// => the token survives, but it moves to the left
				line = r.start_line
				start, end = r.start_character, r.start_character + (end - r.end_character)
			} else {
				has_deleted_tokens = true
				continue
			}
		} else if line > r.end_line {
			// 4. (partial) The token starts after the deletion range, on a line below...
			if deleted_line_count == 0 && !has_deleted_tokens {
				// early stop, there is no need to walk all the tokens and do nothing...
				count = len(p.tokens)
				break loop
			}
			line -= deleted_line_count
		} else {
			// 4. (continued) The token starts after the deletion range, on the last line where a deletion occurs
			if horizontal_shift != 0 && line == 0 {
				start += horizontal_shift
				end += horizontal_shift
			}
			line -= deleted_line_count
			start -= r.end_character - r.start_character
			end -= r.end_character - r.start_character
		}
		p.tokens[count] = {u32(line), u32(start), u32(end), t.metadata}
		count += 1
	}
	set_count(p, count)
}

@(private = "file")
accept_insert_text :: proc(p: ^Sparse_Multiline_Tokens, position: Position, eol_count, first_line_length, last_line_length: int, first_unit: u16) {
	if eol_count == 0 && first_line_length == 0 do return // Nothing to insert
	delta_line := position.line_number - p.start_line_number
	if delta_line < 0 {
		// this insertion occurs before this block, so we only need to adjust line numbers
		p.start_line_number += eol_count
		return
	}
	if delta_line >= max_delta_line(p) + 1 do return // this insertion occurs after this block, so there is nothing to do
	character := position.column - 1

	is_word_character := false
	switch first_unit {
	case '0' ..= '9', 'A' ..= 'Z', 'a' ..= 'z': is_word_character = eol_count == 0 && first_line_length == 1
	}
	// Skip the lines before: they do not change.
	low, high := 0, len(p.tokens)
	for low < high {
		mid := (low + high) / 2
		if int(p.tokens[mid].delta_line) < delta_line do low = mid + 1
		else do high = mid
	}
	for &t in p.tokens[low:] {
		line, start, end := int(t.delta_line), int(t.start_character), int(t.end_character)
		if line > delta_line {
			if eol_count == 0 do return
			t.delta_line = u32(line + eol_count)
			continue
		}
		if end < character do continue // The token is completely before the insertion point
		if end == character {
			// The insertion point is at the end of the token: a word character extends it
			if is_word_character do t.end_character += 1
			continue
		}
		if start < character {
			// The insertion point is inside the token: grow it, or cut it at the line break
			t.end_character = u32(end + first_line_length if eol_count == 0 else character)
			continue
		}
		// => the token must move and keep its size constant
		if start == character && is_word_character do continue // upstream leaves the token as it is
		if eol_count == 0 {
			start += first_line_length
			end += first_line_length
		} else {
			length := end - start
			start = last_line_length + (start - character)
			end = start + length
		}
		t.delta_line = u32(line + eol_count)
		t.start_character = u32(start)
		t.end_character = u32(end)
	}
}

// Whether all tokens lie in the text. Upstream logs a message, at most ten times per minute, if they do not.
sparse_multiline_tokens_is_valid :: proc(p: ^Sparse_Multiline_Tokens, model: ^Text_Model) -> bool {
	if len(p.tokens) == 0 do return true
	if p.start_line_number < 1 || p.end_line_number > text_model_get_line_count(model) do return false
	for t in p.tokens do if int(t.end_character) > text_model_get_line_length(model, p.start_line_number + int(t.delta_line)) do return false
	return true
}

sparse_multiline_tokens_clone :: proc(p: Sparse_Multiline_Tokens, allocator := context.allocator) -> Sparse_Multiline_Tokens {
	return sparse_multiline_tokens_create(p.start_line_number, slice.clone(p.tokens, allocator), allocator)
}
