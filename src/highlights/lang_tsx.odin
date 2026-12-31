// Ported from pierre/packages/highlights/src/langs/tsx.wat (Apache-2.0)
#+private
package highlights

// Kept between chunks and in every live line state.
Tsx_Stream :: struct #packed {
	// Static import/export clauses can continue after a completed stream line.
	ecma_import: bool,
}

// One feature-gated pipeline composes JS, JSX, TS, and TSX.
// emit one classified token, splitting the multi-part kinds
emit_cur :: proc(h: ^Lexer, t, lhs, rhs, next: u32) {
	// a TSRX `@{` statement container - the scanner's two-byte l_brace -
	// splits into its directive `@` and an ordinary `{`; the classifier
	// still steps the parameter machine for the brace
	if t == LEX_L_BRACE && rhs - lhs == 2 {
		classify(h, h.prev_tok, t, next, lhs, rhs)
		tsrx_emit_container_open(h, lhs, rhs)
		return
	}
	// every single-span kind classifies through the table; only the
	// multi-part kinds (sentinel 253) take the chain below
	if lex_hl_of(t) != 253 {
		emit(h, classify(h, h.prev_tok, t, next, lhs, rhs), lhs, rhs)
		return
	}
	if t == LEX_STRING_LITERAL {
		emit_escaped(h, TOKEN_STRING, lhs, rhs)
		return
	}
	if t == LEX_BACKTICK {
		emit_template(h, lhs, rhs, false, true, 1)
		return
	}
	if t == LEX_DOLLAR_BRACE {
		emit_template(h, lhs, rhs, true, true, 0)
		return
	}
	if t == LEX_COMMENT || t == LEX_HASH_BANG {
		emit(h, TOKEN_COMMENT, lhs, rhs)
		return
	}
	if t == LEX_MULTILINE_COMMENT {
		// `/** ... */` but not `/**/` is a doc comment with JSDoc tags. Judge
		// the token's own bytes: the stream mode may already describe the
		// lookahead token, which is cut at the chunk end
		if is_doc_comment(h, lhs, rhs) {
			emit_doc_comment(h, lhs, rhs)
		} else {
			emit(h, TOKEN_COMMENT, lhs, rhs)
		}
		return
	}
	if t == LEX_INVALID {
		// unterminated literals keep their color, judged by the first byte
		c := byte_at(h, lhs)
		if c == '"' || c == '\'' {
			emit_escaped(h, TOKEN_STRING, lhs, rhs)
			return
		}
		if c == '`' || c == '}' {
			emit_template(h, lhs, rhs, false, true, 0)
			return
		}
		if c == '/' {
			emit(h, TOKEN_STRING_REGEX, lhs, rhs)
			return
		}
		emit(h, TOKEN_NONE, lhs, rhs)
		return
	}
	// eof never reaches the emitter; nothing else is left
	emit(h, TOKEN_NONE, lhs, rhs)
}

tsx_finish_stream_token :: proc(h: ^Lexer, t: u32) {
	h.prev_lto = h.lto
	h.lto = t
	h.prev_tok = t
}

// Continue a token that reached the previous chunk boundary. Returns 1 when
// it still consumes the whole new chunk.
tsx_resume :: proc(h: ^Lexer) -> bool {
	t: u32
	mode := h.tsx_stream_mode
	if mode == 0 {
		return false
	}
	from := h.ptr
	// modes 4-7 resume a quoted body; even modes are double-quoted
	quote: u32 = 34 if (mode & 1) == 0 else 39
	cut: {
		done: {
			// the resumed token completes as kind `t`
			finish: {
				// template body
				if mode == 1 {
					t = scan_template_body(h)
					// the continuation is template text from its first byte: a leading
					// `}` here is a character, not a substitution close
					emit_template(h, from, h.ptr, t == LEX_DOLLAR_BRACE, false, u32(t == LEX_BACKTICK))
					if t == LEX_INVALID {
						break cut
					}
					break finish
				}
				// block or doc comment
				if mode <= 3 {
					scan_block_comment_end(h)
					if mode == 3 {
						emit_doc_comment_range(h, from, h.ptr, 0)
					} else {
						emit(h, TOKEN_COMMENT, from, h.ptr)
					}
					if h.ptr - from < 2 || !match_at(h, h.ptr - 2, "*/") {
						break cut
					}
					break done
				}
				// JavaScript string after a backslash line continuation
				if mode <= 5 {
					t = scan_string_body(h, quote)
					emit_escaped(h, TOKEN_STRING, from, h.ptr)
					if t == LEX_INVALID && h.ptr == h.end {
						break cut
					}
					t = LEX_STRING_LITERAL
					break finish
				}
				// quoted JSX attribute value: hop to the closing quote 16 bytes per step,
				// as `jsx_tag_step` does for the opening chunk
				h.ptr = scan_find3(h, h.ptr, quote, quote, quote)
				c := h.ptr < h.end
				if c {
					h.ptr += 1
				}
				emit(h, TOKEN_STRING, from, h.ptr)
				if !c {
					break cut
				}
				break done
			}
			tsx_finish_stream_token(h, t)
		}
		h.tsx_stream_mode = 0
		return false
	}
	return true
}

// Clear the ECMAScript machine: token history, bracket, template, and jsx
// stacks, stream modes, and parameter registers. A new run starts here.
// Hosts also call it after an embedded body ends: the next body starts
// fresh, and leftover state would keep live line states from matching.
ecma_reset :: proc(h: ^Lexer) {
	h.lto = LEX_EOF
	h.prev_lto = LEX_EOF
	h.prev_tok = LEX_EOF
	h.ecma_import = false
	h.nl_before = false
	h.brace_depth = 0
	h.js_template_lex_sp = 0
	h.js_template_emit_sp = 0
	h.js_template_state = 0
	h.js_template_marker = 0
	h.brk_sp = 0
	h.rx_closer = false
	h.ternary_top = 0
	h.jsx_sp = 0
	h.tsx_stream_mode = 0
	h.tsx_stream_nl = false
	sig_reset(h)
}

// Saved when the main loop stops inside a long line.
Ecma_Impl_Locals :: struct #packed {
	nxt_t, nxt_lhs, nxt_rhs, done, expr_close: u32,
	have_next, jsx: bool,
}

// the lexer: a one-token-lookahead pipeline over `next_token`, with the
// jsx byte modes layered on top (see the mode stack above)
hl_ecma_impl :: proc(h: ^Lexer, reset: bool) {
	nxt_t, nxt_lhs, nxt_rhs: u32
	have_next: bool
	done: u32
	jsx: bool
	expr_close: u32
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Ecma_Impl_Locals)^
		nxt_t = saved.nxt_t
		nxt_lhs = saved.nxt_lhs
		nxt_rhs = saved.nxt_rhs
		have_next = saved.have_next
		done = saved.done
		jsx = saved.jsx
		expr_close = saved.expr_close
	} else {
		lex_emit_leading_continuation(h)
		if reset {
			h.source_start = h.ptr
			ecma_reset(h)
		} else {
			// A later chunk cannot contain the source-level hashbang.
			h.source_start = 0
		}
		if tsx_resume(h) {
			h.ptr = h.end
			return
		}
		done = h.ptr
		// feature and embedding flags are fixed for the whole run
		jsx = ecma_has_jsx(h) || ecma_has_glimmer(h)
		expr_close = h.tsx_stream_expression_close
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Ecma_Impl_Locals)^ = {nxt_t = nxt_t, nxt_lhs = nxt_lhs, nxt_rhs = nxt_rhs,
				have_next = have_next, done = done, jsx = jsx, expr_close = expr_close}
			h.live_suspended = true
			return
		}
		// jsx TAG/CONTENT modes scan bytes, not tokens. An `if`, not a
		// select: select is eager and would pay the stack loads per token
		// even for plain JS/TS.
		m: u32 = 0
		if jsx {
			m = jsx_top_mode(h)
		}
		if jsx_byte_mode(m) {
			if h.ptr >= h.end {
				break
			}
			jsx_run_bytes(h, m)
			done = h.ptr
			continue
		}
		cur_t: u32
		cur_lhs: u32
		cur_rhs: u32
		// pull the current token (the previous iteration's lookahead, if any)
		if have_next {
			cur_t = nxt_t
			cur_lhs = nxt_lhs
			cur_rhs = nxt_rhs
			have_next = false
		} else {
			cur_t = next_token(h)
			cur_lhs = h.lhs
			cur_rhs = h.rhs
		}
		emit_gap(h, done, cur_lhs)
		done = cur_lhs
		// a TSRX `<script>` body ends where the scanner reported `</script`
		// as eof before the input end: emit the close tag and pop
		if cur_t == LEX_EOF && m == 5 && h.ptr < h.end {
			h.ptr = cur_lhs + 2
			emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, cur_lhs, h.ptr)
			jsx_emit_name(h)
			jsx_close_tail_step(h)
			done = h.ptr
			continue
		}
		if cur_t == LEX_EOF {
			break
		}
		// Stop before an embedded framework expression's outer delimiter so
		// its parent lexer can emit the punctuation and resume its own scan.
		// A `}` inside a jsx element is never that delimiter: the `{` of a
		// jsx expression container is pulled by `jsx_open_container` and skips
		// the depth count, so `<li>{i}</li>` in a streamed `{...}` used to
		// close the expression at the container's `}`.
		if expr_close != 0 {
			if cur_t == LEX_R_BRACE && h.tsx_stream_expression_depth == 0 && h.jsx_sp == 0 {
				if expr_close == 1 || cur_lhs + 2 <= h.end && match_at(h, cur_lhs, "}}") {
					h.ptr = cur_lhs
					h.tsx_stream_expression_closed = true
					break
				}
			}
			if cur_t == LEX_L_BRACE {
				h.tsx_stream_expression_depth += 1
			}
			if cur_t == LEX_R_BRACE && h.tsx_stream_expression_depth > 0 {
				h.tsx_stream_expression_depth -= 1
			}
		}
		// a `}` that closes a jsx expression container - or a TSRX directive
		// block - resumes the tag/content
		if m != 0 && cur_t == LEX_R_BRACE && (m == 3 || m == 4) {
			if i32(h.brace_depth) <= i32(h.jsx_stack[jsx_top_slot(h) + 1]) {
				emit(h, TOKEN_PUNCTUATION_BRACKET, cur_lhs, cur_rhs)
				done = cur_rhs
				jsx_pop(h)
				continue
			}
		}
		// a `<` in operand position with a tag-like shape opens JSX; without
		// the shape it falls through and stays a comparison operator. A
		// Glimmer `<template>` may also start a line after a class field
		// without a semicolon
		if jsx && cur_t == LEX_L_ANGLE && (jsx_can_start(h, h.prev_tok) || ecma_has_glimmer(h) && h.nl_before) {
			// Glimmer has no JSX: `<template>` ends the run before its `<`
			// for `hl_glimmer_impl`, and any other `<` stays an operator
			if ecma_has_glimmer(h) {
				if cur_rhs + 9 <= h.end && match_at(h, cur_rhs, "template") && byte_at(h, cur_rhs + 8) == '>' {
					h.ptr = cur_lhs
					h.tsx_stream_expression_closed = true
					break
				}
			} else if jsx_validate(h, cur_rhs) {
				emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, cur_lhs, cur_rhs)
				h.js_template_marker = 0
				jsx_push(h, 1, jsx_emit_name(h))
				done = h.ptr
				continue
			}
		}
		// lookahead, then emit the current token. A nonzero stream mode
		// before the lookahead means the current token itself was cut at the
		// chunk end; read it now, because the lookahead sets the mode for the
		// NEXT token when that one is the cut one
		cut := h.tsx_stream_mode
		nxt_t = next_token(h)
		nxt_lhs = h.lhs
		nxt_rhs = h.rhs
		have_next = true
		if cur_t == LEX_KEYWORD_IMPORT || cur_t == LEX_KEYWORD_EXPORT {
			h.ecma_import = true
		} else if h.ecma_import {
			if cur_t == LEX_STRING_LITERAL || cur_t == LEX_SEMICOLON || cur_t == LEX_L_PAREN || cur_t == LEX_EQUAL ||
				lex_hl_of(cur_t) == TOKEN_KEYWORD_DECLARATION {
				h.ecma_import = false
			}
		}
		metadata_marker: u32 = 0
		marker_lhs: u32
		marker_rhs: u32
		if (h.prev_tok == LEX_EOF || h.prev_tok == LEX_L_BRACE ||
			h.prev_tok == LEX_COMMA) && (cur_t == LEX_IDENTIFIER || cur_t == LEX_STRING_LITERAL) {
			marker_lhs = cur_lhs
			marker_rhs = cur_rhs
			if cur_t == LEX_STRING_LITERAL {
				marker_lhs += 1
				marker_rhs -= 1
			}
			if marker_rhs - marker_lhs == 8 && match_at(h, marker_lhs, "template") {
				metadata_marker = 0xc0000001
			}
			if marker_rhs - marker_lhs == 6 && match_at(h, marker_lhs, "styles") {
				metadata_marker = 0x40000104
			}
		}
		if metadata_marker != 0 && cur_t == LEX_IDENTIFIER && (nxt_t == LEX_COLON || h.nl_before || nxt_t == LEX_EOF ||
			lex_is(nxt_t, .Comment)) {
			emit(h, TOKEN_PROPERTY, cur_lhs, cur_rhs)
		} else {
			emit_cur(h, cur_t, cur_lhs, cur_rhs, nxt_t)
		}
		marker_before := h.js_template_marker
		h.js_template_marker = 0
		// Tagged identifiers and exact comment markers select embedded languages.
		// The token scanner already excludes whitespace.
		marker_lhs = cur_lhs
		marker_rhs = cur_rhs
		if cur_t == LEX_MULTILINE_COMMENT {
			marker_lhs += 2
			marker_rhs -= 2
			for marker_lhs < marker_rhs {
				if byte_at(h, marker_lhs) > ' ' {
					break
				}
				marker_lhs += 1
			}
			for marker_lhs < marker_rhs {
				if byte_at(h, marker_rhs - 1) > ' ' {
					break
				}
				marker_rhs -= 1
			}
		}
		// a 3- or 4-byte tag identifier, or a whole comment (not one cut at
		// a chunk end): the tag word is exact, while a marker comment ignores
		// ASCII case, so its word loads with each byte's lowercase bit set
		marker_len := marker_rhs - marker_lhs
		if marker_len - 3 <= 1 && (cur_t == LEX_IDENTIFIER || cut == 0 && cur_t == LEX_MULTILINE_COMMENT) {
			marker_word := load32(h, marker_lhs) | (0x20202020 if cur_t == LEX_MULTILINE_COMMENT else 0)
			// Vue Vine's `vine` tag holds an HTML template too
			if marker_len == 4 {
				h.js_template_marker = u32(marker_word == pack32("html") || marker_word == pack32("vine"))
			} else if (marker_word & 0xffffff) == pack32("css") {
				h.js_template_marker = 260
			}
		}
		// Component metadata keys select the language after their colon.
		// Bit 30 marks a key awaiting its colon; comments preserve that decision.
		if cur_t == LEX_COLON && (marker_before & 0x40000000) != 0 {
			h.js_template_marker = marker_before & 0xbfffffff
		}
		if lex_is(cur_t, .Comment) && h.js_template_marker == 0 {
			h.js_template_marker = marker_before
		}
		if metadata_marker != 0 {
			h.js_template_marker = metadata_marker
		}
		done = cur_rhs
		// comments are transparent to prev; a cut token's kind is recorded by
		// the resume instead
		if !lex_is(cur_t, .Comment) && cut == 0 {
			h.prev_tok = cur_t
		}
	}
	if !h.tsx_stream_expression_closed {
		h.ptr = h.end
	}
}

hl_ecma :: proc(h: ^Lexer, features: u32) {
	h.ecma_features = features
	h.tsx_stream_expression_close = 0
	h.tsx_streaming = false
	hl_ecma_impl(h, true)
}

hl_ecma_stream :: proc(h: ^Lexer, features: u32, reset: bool) {
	h.ecma_features = features
	h.tsx_stream_expression_close = 0
	h.tsx_streaming = true
	hl_ecma_impl(h, reset)
}

hl_tsx :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TSX)
	hl_ecma(h, 3)
}

hl_tsx_stream :: proc(h: ^Lexer, reset: bool) {
	language_scope(h, LANGUAGE_TSX)
	hl_ecma_stream(h, 3, reset)
}

// Highlight an embedded expression body until its outer `}` or `}}`.
// Returns one with `h.ptr` left at the closing delimiter, zero at chunk end.
hl_tsx_expression_stream :: proc(h: ^Lexer, reset: bool, close_len: u32) -> bool {
	language_scope(h, LANGUAGE_TSX)
	h.ecma_features = 3
	h.tsx_streaming = true
	h.tsx_stream_expression_close = close_len
	h.tsx_stream_expression_closed = false
	if reset {
		h.tsx_stream_expression_depth = 0
	}
	hl_ecma_impl(h, reset)
	return h.tsx_stream_expression_closed
}

// Highlight an expression from `h.ptr`, stopping before its outer `}` or `}}`.
// With `open` set, consume the opening `{` as TSX. Start brace depth at -1
// so that opener brings it to zero and object keys stay keys.
// Return 1 on the closing delimiter, or 0 at `h.end`.
// Streams retain ECMAScript state. An unfinished body saves region `region`
// and `tag` in `h.stream_a` for `hl_tsx_expression_stream`. `tag` holds the enclosing
// start tag's state, or 0.
hl_tsx_expression :: proc(h: ^Lexer, close_len, open, region, tag: u32) -> bool {
	h.ecma_features = 3
	h.tsx_streaming = h.streaming
	h.tsx_stream_expression_close = close_len
	h.tsx_stream_expression_closed = false
	h.tsx_stream_expression_depth = 0 - open
	hl_ecma_impl(h, true)
	closed := h.tsx_stream_expression_closed
	h.tsx_stream_expression_close = 0
	h.tsx_stream_expression_closed = false
	if !closed && h.streaming && h.ptr == h.eof {
		stream_set_region(h, region)
		h.stream_a = tag
		h.stream_region_started = 1
	}
	return closed
}
