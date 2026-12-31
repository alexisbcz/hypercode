// Ported from pierre/packages/highlights/src/langs/bibtex.wat (Apache-2.0)
#+private
package highlights

// The next `{`, `}`, `"`, or backslash at or after `p`, or `h.end` - one SIMD
// step per 16 bytes, so long abstracts cost no per-byte branches.
bib_find :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		w := load128(h, p)
		mask := bitmask(vec_or(vec_or(vec_eq(w, splat('{')), vec_eq(w, splat('}'))),
			vec_or(vec_eq(w, splat('"')), vec_eq(w, splat('\\')))))
		if mask != 0 {
			p += trailing_zeros(mask)
			break
		}
		p += 16
	}
	return p if p < h.end else h.end
}

// Scan a braced or quoted field value from `h.ptr` as one string, with LaTeX
// commands (`\"o`, `\LaTeX`) as escapes. Bytes from `seg` are not yet
// emitted. `open` is the brace depth times two, plus one inside quotes.
// Returns the state still open at `h.end`, or 0 once the value closed.
// WARNING: braces count even after a backslash, as BibTeX counts them,
// and `\"` is an escape only inside braces, where a quote cannot close.
bib_value :: proc(h: ^Lexer, seg, open: u32) -> u32 {
	seg := seg
	open := open
	for {
		p := bib_find(h, h.ptr)
		h.ptr = p
		if p >= h.end {
			break
		}
		c := byte_at(h, p)
		h.ptr = p + 1
		if c == '\\' {
			emit(h, TOKEN_STRING, seg, p)
			c = byte_in_range(h, h.ptr)
			if is_letter(c) {
				for {
					h.ptr += 1
					if !is_letter(byte_in_range(h, h.ptr)) {
						break
					}
				}
			} else if c > ' ' && (c != '"' || open != 1) && c != '{' && c != '}' {
				h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
			}
			emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
			seg = h.ptr
			continue
		}
		if c == '{' {
			open += 2
			continue
		}
		if c == '}' {
			// a stray closer inside quotes is text
			if open < 2 {
				continue
			}
			open -= 2
			if open == 0 {
				break
			}
			continue
		}
		// a quote closes only a quoted value outside braces
		if open != 1 {
			continue
		}
		open = 0
		break
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return open
}

// Saved when a chunk ends and loaded when the next one starts.
Bibtex_Carry :: struct #packed {
	state, kind, close, open: u32,
}

// Saved when the main loop stops inside a long line.
Bibtex_Locals :: struct #packed {
	state, kind, close, open: u32,
	stream_root: bool,
}

// `state`: 0 outside entries, where text is a comment; 1 after `@type`;
// 2 before the citation key; 3 before a field name; 4 in a field value.
// `kind`: 1 in `@string`, 2 in `@preamble`. `close`: the entry's closing
// byte. `open`: a field value left open at the chunk end (see `bib_value`).
hl_bibtex :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BIBTEX)
	state, kind, close, open: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Bibtex_Locals)^
		state = saved.state
		kind = saved.kind
		close = saved.close
		open = saved.open
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.bibtex
			state = saved.state
			kind = saved.kind
			close = saved.close
			open = saved.open
		}
		if open != 0 {
			open = bib_value(h, h.ptr, open)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Bibtex_Locals)^ = {state = state, kind = kind, close = close, open = open,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		h.ptr = lhs + 1
		if state == 0 {
			if c == '@' && is_letter(byte_in_range(h, h.ptr)) {
				scan_ident_run(h, '-')
				// entry types ignore case; `@comment` stays comment text
				length := h.ptr - lhs
				w := load64(h, lhs + 1) | 0x2020202020202020
				kind = u32(length == 7 &&
					(w & 0xffffffffffff) == pack64("string")) | (u32(length == 9 && w == pack64("preamble")) << 1)
				if length == 8 && (w & 0xffffffffffffff) == pack64("comment") {
					emit(h, TOKEN_COMMENT, lhs, h.ptr)
					continue
				}
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				state = 1
				continue
			}
			h.ptr = scan_find3(h, h.ptr, '@', '\n', '\r')
			emit(h, TOKEN_COMMENT, lhs, h.ptr)
			continue
		}
		if state == 1 {
			state = 0
			h.ptr = lhs
			if c != '{' && c != '(' {
				continue
			}
			h.ptr = lhs + 1
			close = '}' if c == '{' else ')'
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			state = 4 if kind == 2 else (3 if kind != 0 else 2)
			continue
		}
		// an `@` between fields starts the next entry of a truncated one
		if c == '@' {
			state = 0
			h.ptr = lhs
			continue
		}
		if c == close {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			state = 0
			continue
		}
		if c == ',' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			state = 4 if kind == 2 else 3
			continue
		}
		// biber reads `%` line comments between fields
		if c == '%' {
			h.ptr = lhs
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if state == 2 {
			for h.ptr < h.end {
				c = byte_at(h, h.ptr)
				if c <= ' ' || c == ',' || c == close {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_CONSTANT, lhs, h.ptr)
			state = 3
			continue
		}
		if c == '=' || c == '#' {
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			state = 4
			continue
		}
		if c == '{' || c == '"' {
			open = bib_value(h, lhs, 2 if c == '{' else 1)
			continue
		}
		if is_ident_continue(c) {
			scan_ident_run(h, '-')
			emit(h,
				(TOKEN_NUMBER if is_digit(c) else TOKEN_VARIABLE) if state == 4 else (TOKEN_VARIABLE if kind != 0 else TOKEN_PROPERTY),
				lhs, h.ptr)
			continue
		}
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.bibtex, Bibtex_Carry{state = state, kind = kind, close = close, open = open})
		h.stream_depth = false
	}
}
