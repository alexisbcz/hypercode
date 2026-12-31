// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/tokenizer.ts (MIT)
//
// Splits a document into brackets and the text between them. There are two ways:
// - .Text_Buffer looks at the tokens of `highlights`, so that brackets in comments, strings and regular expressions count as
//   text and embedded languages have their own brackets. Text is cut into pieces of about 1000 units.
// - .Fast ignores tokens. It is for the time before there are any.
// Upstream's .Fast reads a copy of the document; here both go through the lines of the model.
package editor_common

import "hc:base"
import "hc:highlights"

Bracket_Tokenizer_Kind :: enum u8 {
	Text_Buffer,
	Fast,
}

Bracket_Tokenizer :: struct {
	kind:           Bracket_Tokenizer_Kind,
	model:          ^Text_Model,
	brackets:       ^Language_Agnostic_Bracket_Tokens,
	store:          ^Ast_Store, // for the nodes of text tokens
	offset:         Length,
	did_peek:       bool,
	peeked:         Maybe(Bracket_Token),

	// The reader, which may be ahead of `offset` by one token.
	line_count:     int,
	last_line_length: int,
	line:           int, // 0-based
	column:         int,
	line_loaded:    bool,
	units:          []u16, // of the line, borrowed
	runs:           []highlights.Token_Run, // of the line, borrowed; empty = one run of the language of the document
	run:            int,
	stashed:        ^Bracket_Token, // the bracket that follows the last text token
	fast_tokens:    ^Bracket_Tokens,
}

bracket_tokenizer_create :: proc(kind: Bracket_Tokenizer_Kind, model: ^Text_Model, brackets: ^Language_Agnostic_Bracket_Tokens, store: ^Ast_Store) -> Bracket_Tokenizer {
	t := Bracket_Tokenizer{kind = kind, model = model, brackets = brackets, store = store}
	t.line_count = text_model_get_line_count(model)
	t.last_line_length = text_model_get_line_length(model, t.line_count)
	if kind == .Fast do t.fast_tokens = language_agnostic_bracket_tokens_get(brackets, text_model_get_language_id(model))
	return t
}

// Jumps over text without reading it. Only for .Text_Buffer.
bracket_tokenizer_skip :: proc(t: ^Bracket_Tokenizer, length: Length) {
	assert(t.kind == .Text_Buffer)
	t.did_peek = false
	t.peeked = nil
	t.stashed = nil
	t.offset = length_add(t.offset, length)
	at := length_to_obj(t.offset)
	if at.line_count != t.line {
		t.line = at.line_count
		t.line_loaded = false
	}
	t.column = at.column_count
	if t.line_loaded do t.run = find_run(t)
}

// ok is false at the end.
bracket_tokenizer_read :: proc(t: ^Bracket_Tokenizer) -> (token: Bracket_Token, ok: bool) {
	token, ok = bracket_tokenizer_peek(t)
	t.did_peek = false
	if ok do t.offset = length_add(t.offset, token.length)
	return
}

// Does not advance.
bracket_tokenizer_peek :: proc(t: ^Bracket_Tokenizer) -> (token: Bracket_Token, ok: bool) {
	if !t.did_peek {
		t.did_peek = true
		t.peeked = nil
		next: Bracket_Token
		found: bool
		if t.kind == .Fast do next, found = read_fast(t)
		else do next, found = read_text_buffer(t)
		if found do t.peeked = next
	}
	return t.peeked.?
}

@(private = "file")
text_token :: proc(t: ^Bracket_Tokenizer, start_line, start_column: int) -> Bracket_Token {
	length := length_diff(start_line, start_column, t.line, t.column)
	return {length = length, kind = .Text, bracket_id = -1, ast_node = ast_text_create(t.store, length)}
}

@(private = "file")
take_stashed :: proc(t: ^Bracket_Tokenizer) -> Bracket_Token {
	token := t.stashed^
	t.stashed = nil
	t.column += length_get_column_count_if_zero_line_count(token.length)
	return token
}

// The run at the column.
@(private = "file")
find_run :: proc(t: ^Bracket_Tokenizer) -> int {
	if t.column == 0 do return 0
	low, high := 0, max(0, len(t.runs) - 1)
	for low < high {
		mid := (low + high) / 2
		if int(t.runs[mid].end) > t.column do high = mid
		else do low = mid + 1
	}
	return low
}

@(private = "file")
load_line :: proc(t: ^Bracket_Tokenizer) {
	t.units = base.text_units(text_model_get_line_content(t.model, t.line + 1))
	t.runs = tokenization_text_model_part_get_token_runs(t.model.tokenization, t.line + 1)
	t.line_loaded = true
}

@(private = "file")
read_text_buffer :: proc(t: ^Bracket_Tokenizer) -> (token: Bracket_Token, ok: bool) {
	if t.stashed != nil do return take_stashed(t), true
	if t.line > t.line_count - 1 || (t.line == t.line_count - 1 && t.column >= t.last_line_length) do return // We are after the end
	if !t.line_loaded {
		load_line(t)
		t.run = find_run(t)
	}
	start_line, start_column := t.line, t.column

	// limits the length of text tokens.
	// If text tokens get too long, incremental updates will be slow
	length_heuristic := 0
	for {
		// An empty line has no runs in upstream's sense either: its one token ends at 0.
		run_count := max(1, len(t.runs))
		if t.run < run_count {
			end_offset := len(t.units)
			is_other := true
			language_id := ""
			if len(t.runs) > 0 {
				run := t.runs[t.run]
				class := highlights.token_class(run.type)
				// skip runs that mean the same
				for t.run + 1 < run_count && t.runs[t.run + 1].language == run.language && highlights.token_class(t.runs[t.run + 1].type) == class do t.run += 1
				end_offset = min(int(t.runs[t.run].end), len(t.units))
				is_other = class == .Other
				if is_other do language_id = tokenization_text_model_part_get_run_language(t.model.tokenization, run)
			} else {
				language_id = text_model_get_language_id(t.model)
			}

			bracket: ^Bracket_Token
			if is_other && t.column < end_offset {
				tokens := language_agnostic_bracket_tokens_get(t.brackets, language_id)
				index: int
				bracket, index = bracket_tokens_find(tokens, t.units[t.column:end_offset])
				if bracket != nil do t.column += index
			}
			length_heuristic += end_offset - t.column

			if bracket != nil {
				// Don't skip the entire token, as a single token could contain multiple brackets.
				t.stashed = bracket
				if start_line == t.line && start_column == t.column do return take_stashed(t), true
				// There is text before the bracket. Read it first.
				break
			}
			// Skip the entire token, as the token contains no brackets at all.
			t.run += 1
			t.column = end_offset
		} else {
			if t.line == t.line_count - 1 do break
			t.line += 1
			load_line(t)
			t.run = 0
			t.column = 0
			length_heuristic += 33 // max 1000/33 = 30 lines
			// This limits the amount of work to recompute min-indentation
			if length_heuristic > 1000 do break // only break (automatically) at the end of line.
		}
		if length_heuristic > 1500 {
			// Eventually break regardless of the line length so that
			// very long lines do not cause bad performance.
			// This effective limits max indentation to 500, as
			// indentation is not computed across multiple text nodes.
			break
		}
	}
	return text_token(t, start_line, start_column), true
}

@(private = "file")
read_fast :: proc(t: ^Bracket_Tokenizer) -> (token: Bracket_Token, ok: bool) {
	if t.stashed != nil do return take_stashed(t), true
	start_line, start_column := t.line, t.column
	for {
		if !t.line_loaded {
			t.units = base.text_units(text_model_get_line_content(t.model, t.line + 1))
			t.line_loaded = true
		}
		// The whole line decides about word boundaries, not only what is left of it.
		for from := t.column; true; {
			bracket, index := bracket_tokens_find(t.fast_tokens, t.units[from:])
			if bracket == nil do break
			at := from + index
			if index == 0 && from > 0 && base.text_is_word_char(u32(t.units[from - 1])) && base.text_is_word_char(u32(t.units[from])) {
				from += 1 // in the middle of a word
				continue
			}
			t.column = at
			t.stashed = bracket
			if start_line == t.line && start_column == at do return take_stashed(t), true
			return text_token(t, start_line, start_column), true
		}
		if t.line == t.line_count - 1 do break
		t.line += 1
		t.column = 0
		t.line_loaded = false
	}
	t.column = len(t.units)
	if start_line == t.line && start_column == t.column do return
	return text_token(t, start_line, start_column), true
}
