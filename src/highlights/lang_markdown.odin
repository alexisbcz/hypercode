// Ported from pierre/packages/highlights/src/langs/markdown.wat (Apache-2.0)
#+private
package highlights

// Kept between chunks and in every live line state.
Markdown_Stream :: struct #packed {
	// A fence can name `markdown` (or `mdx`, which re-enters markdown), so the
	// nesting depth is chosen by the input. The counter is raised and lowered
	// around each delegation and so returns to zero on its own; never reset it
	// in `hl_markdown`, which is itself one of the recursive entry points.
	markdown_depth: u32,
	// Save an open fence's byte, length, block-quote depth, and body language
	// for the next chunk. Globals hold the document's outer fence.
	// Nested Markdown/MDX fences use per-depth `h.markdown_fence_stack` records
	// so inner and outer fences survive together. The live tokenizer captures
	// both. `stream_reset_globals` clears both. MDX also uses fence byte 1 for
	// an open ESM block (see `mdx_esm_range`).
	markdown_stream_fence: u32,
	markdown_stream_fence_len: u32,
	markdown_stream_lang: u32,
	markdown_fence_stack: [24]u32,
}

Markdown_State :: struct {
	// Transient: did the last `markdown_code_range` call run a body lexer? The
	// caller folds it into the fence registers (bit 15 of the language slot) so
	// a later chunk knows whether the body's lexer already checkpointed state
	// for this fence.
	markdown_body_ran: bool,
	markdown_fence_ended: bool,
	// Remember delimiter widths with no closer on this line so repeated
	// unmatched openers only scan to the end once. A cached miss holds only
	// for scans that start in [`h.markdown_no_close_from`, `h.markdown_no_close_tick`]:
	// a backtick between two scan starts can pair into a different code span,
	// which may hide or reveal a closer.
	markdown_no_close_line: u32,
	markdown_no_close_mask: u32,
	markdown_no_close_from: u32,
	markdown_no_close_tick: u32,
	markdown_html_at: u32,
}

// Address of the 12-byte fence register record for nesting depth `depth`
// (1..8); depth 0 lives in the globals above.
markdown_fence_slot :: proc(depth: u32) -> u32 {
	return (depth - 1) * 3
}

// Fence byte of the fence left open at the current depth, 0 when none.
markdown_fence_reg :: proc(h: ^Lexer) -> u32 {
	if h.markdown_depth == 0 {
		return h.markdown_stream_fence
	}
	return h.markdown_fence_stack[markdown_fence_slot(h.markdown_depth)]
}

// Record the fence left open at the current depth; a zero `fence` clears it.
markdown_fence_set :: proc(h: ^Lexer, fence, length, lang: u32) {
	if h.markdown_depth == 0 {
		h.markdown_stream_fence = fence
		h.markdown_stream_fence_len = length
		h.markdown_stream_lang = lang
		return
	}
	slot := markdown_fence_slot(h.markdown_depth)
	h.markdown_fence_stack[slot] = fence
	h.markdown_fence_stack[slot + 1] = length
	h.markdown_fence_stack[slot + 2] = lang
}

// Forget the fences recorded by bodies nested below the current depth.
// Once the fence at this depth closes, whatever its body left open is
// text of a finished block and must not resume in a later chunk.
markdown_fence_clear_deeper :: proc(h: ^Lexer) {
	from := markdown_fence_slot(h.markdown_depth + 1)
	if from < 24 {
		mem_zero(h.markdown_fence_stack[from:][:24 - from])
	}
}

// Highlight fence body [`from`,`to`) as `lang`. Start a fresh lexer for
// whole-buffer input or the first streamed chunk.
// For `resume`, run shared modes and language resume hooks first, bounded
// by the fence closer. Checkpoint lexers use stream depth 0 to save locals.
// Nested Markdown/MDX bodies stay bounded one level deeper and store
// their state in per-depth fence registers.
markdown_code_range :: proc(h: ^Lexer, lang, from, to: u32, resume: bool) {
	language_scope(h, lang) // the body's own language, for its runs
	h.markdown_body_ran = false
	if from >= to {
		h.ptr = to
		return
	}
	// Past the limit the body stays literal text rather than growing the stack:
	// the contract says a lexer is total, and a trap would break that.
	// In a modular build each nested body has its own module
	// instance, so `h.markdown_depth` stays 0. The host writes the depth of the
	// instance to control byte 14.
	if h.markdown_depth >= 8 {
		emit(h, TOKEN_TEXT_LITERAL, from, to)
		h.ptr = to
		return
	}
	h.markdown_body_ran = true
	h.markdown_depth += 1
	save := h.end
	h.end = to
	h.ptr = from
	// the body is a document of its own, starting here unless it resumes
	save_doc := h.doc_start
	h.doc_start = from if !h.streaming || !resume else 0
	code_done: {
		if lang == LANGUAGE_MARKDOWN || lang == LANGUAGE_MDX {
			// A `markdown` or `mdx` body first resumes the fence its previous
			// chunk left open at this depth, as the document does at top level;
			// the lexer then continues after the closer, or the range is spent.
			if h.streaming {
				if markdown_fence_reg(h) != 0 {
					if markdown_stream_resume(h) {
						break code_done
					}
				} else if resume {
					if h.stream_region_kind != 0 {
						if stream_resume_lang(h, lang) {
							break code_done
						}
					}
					if stream_resume_common(h) {
						break code_done
					}
				}
				if h.ptr >= h.end {
					break code_done
				}
			}
			if lang == LANGUAGE_MARKDOWN {
				hl_markdown(h)
			} else {
				hl_mdx(h)
			}
			break code_done
		}
		// a fresh body is a fresh sub-document for the shared parameter-machine
		// globals; a resumed one keeps them
		if !h.streaming || !resume {
			sig_reset(h)
		}
		save_depth := h.stream_depth
		save_reset := h.stream_reset
		if h.streaming {
			h.stream_depth = false
			h.stream_reset = !resume
		}
		body_done: {
			// the ECMAScript family keeps its own resumable machine
			if h.streaming && resume && !is_ecma_lang(lang) {
				if h.stream_region_kind != 0 {
					if stream_resume_lang(h, lang) {
						break body_done
					}
				}
				if stream_resume_common(h) {
					break body_done
				}
				if stream_resume_lang(h, lang) {
					break body_done
				}
			}
			markdown_fence_lexer(h, lang, resume)
		}
		if h.streaming {
			h.stream_depth = save_depth
			h.stream_reset = save_reset
		}
	}
	h.markdown_depth -= 1
	h.doc_start = save_doc
	h.end = save
	h.ptr = to
}

// Emit the block-quote prefix of the line at `p` - up to `quotes` levels of
// at most three spaces, `>`, and one optional blank, as the fence closer
// scan accepts them - and return where the line's content starts. A lazy
// line that lacks some of the markers keeps the rest as content.
markdown_quote_prefix :: proc(h: ^Lexer, p, line_end, quotes: u32) -> u32 {
	p := p
	quotes := quotes
	for quotes != 0 {
		q := markdown_skip_indent(h, p, line_end)
		if q >= line_end {
			break
		}
		if byte_at(h, q) != '>' {
			break
		}
		emit_gap(h, p, q)
		p = q + 1
		emit(h, TOKEN_PUNCTUATION_MARKUP, q, p)
		if p < line_end && byte_at(h, p) == ' ' {
			p += 1
			emit_gap(h, p - 1, p)
		}
		quotes -= 1
	}
	return p
}

// Highlight the fence body [`from`,`to`): line by line behind block-quote
// markers, else with its language's lexer, else as literal text.
markdown_fence_body :: proc(h: ^Lexer, lang, from, to, quotes: u32, resume: bool) {
	if markdown_quoted_lines(quotes, lang) {
		markdown_quoted_body(h, lang, from, to, quotes, resume)
		return
	}
	if lang != 0 {
		markdown_code_range(h, lang, from, to, resume)
		return
	}
	emit(h, TOKEN_TEXT_LITERAL, from, to)
}

// Emit the closing fence line at `h.ptr` - its block-quote prefix as markup,
// then the fence through the line break - and move `h.ptr` past it.
markdown_fence_closer :: proc(h: ^Lexer, quotes: u32) {
	line_end := markdown_line_end(h, h.ptr)
	after := markdown_after_line(h, line_end)
	emit(h, TOKEN_PUNCTUATION_DELIMITER, markdown_quote_prefix(h, h.ptr, line_end, quotes), after)
	h.ptr = after
}

// Is the body of a fence opened behind `quotes` block-quote markers lexed
// line by line (`markdown_quoted_body`)? Not for nested markdown and MDX,
// which read the `>` prefixes as their own block quotes.
markdown_quoted_lines :: proc(quotes, lang: u32) -> bool {
	return quotes != 0 && lang != LANGUAGE_MARKDOWN && lang != LANGUAGE_MDX
}

// Highlight the body [`from`,`to`) of a fence opened behind `quotes`
// block-quote markers. Each line's `>` prefix is markup, not code, so the
// body lexer runs on each line's content through its stream entry, even
// for whole input. Keep its state across lines and actual stream chunks.
markdown_quoted_body :: proc(h: ^Lexer, lang, from, to, quotes: u32, resume: bool) {
	from := from
	resume := resume
	save_eof := h.eof
	save_streaming := h.streaming
	h.streaming = true
	for from < to {
		line_end := markdown_line_end(h, from)
		if line_end > to {
			line_end = to
		}
		p := markdown_quote_prefix(h, from, line_end, quotes)
		after := markdown_after_line(h, line_end)
		if after > to {
			after = to
		}
		if lang != 0 {
			h.eof = after
			markdown_code_range(h, lang, p, after, resume)
			resume = resume || h.markdown_body_ran
		} else {
			emit(h, TOKEN_TEXT_LITERAL, p, after)
		}
		from = after
	}
	h.eof = save_eof
	h.streaming = save_streaming
	if !save_streaming {
		markdown_clear_embedded_stream(h)
	}
	h.markdown_body_ran = resume
	h.ptr = to
}

// Dispatch a fence body to its language's lexer; `h.ptr`, `h.end`, and the
// stream globals are already set up by `markdown_code_range`. While
// streaming, the ECMAScript family runs its resumable entry so an open
// template or comment carries to the next chunk of the fence.
markdown_fence_lexer :: proc(h: ^Lexer, lang: u32, resume: bool) {
	if h.streaming {
		if ecma_stream_lang(h, lang, !resume) {
			return
		}
	}
	highlight_lang(h, lang)
}

// First CR or LF at or after `p`, or `h.end` - one SIMD compare per 16 bytes.
// Every caller passes `p` <= `h.end`, so the shared finder's clamp to `h.end`
// matches the old scalar walk exactly.
markdown_line_end :: proc(h: ^Lexer, p: u32) -> u32 {
	return lex_find_either(h, p, '\n', '\r')
}

// ASCII letter or digit, or any byte of a non-ASCII code point: the
// "alphanumeric" of CommonMark's flanking rules, approximated per byte.
markdown_is_alnum :: proc(c: u32) -> bool {
	return c >= 0x80 || in_set(c, LETTERS | DIGITS)
}

// ASCII punctuation, the only bytes a backslash may escape.
markdown_is_punct :: proc(c: u32) -> bool {
	return c - '!' <= 14 || c - ':' <= 6 || c - '[' <= 5 || c - '{' <= 3
}

// End of the code span whose opening backtick run starts at `lhs`: just
// past the first later run of exactly the same length before `line_end`, or
// 0 when the line has none. `hl_markdown`'s inline-code branch pairs spans
// with it, and the emphasis closer scan uses it so it never pairs a marker
// inside a code span.
markdown_code_span_end :: proc(h: ^Lexer, lhs, line_end: u32) -> u32 {
	p := markdown_run_end(h, lhs, line_end)
	count := p - lhs
	for {
		// hop backtick to backtick with SIMD, bounded to the line
		p = scan_find_special(h, p, line_end, '`', false, false)
		if p >= line_end {
			break
		}
		q := markdown_run_end(h, p, line_end)
		if q - p == count {
			return q
		}
		p = q
	}
	return 0
}

// End of the delimiter run starting at `p`, bounded by `stop`.
markdown_run_end :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	p := p
	marker := byte_at(h, p)
	for {
		p += 1
		if p >= stop || byte_at(h, p) != marker {
			break
		}
	}
	return p
}

markdown_after_line :: proc(h: ^Lexer, p: u32) -> u32 {
	if p < h.end {
		if byte_at(h, p) == '\r' && p + 1 < h.end && byte_at(h, p + 1) == '\n' {
			return p + 2
		}
		return p + 1
	}
	return p
}

// End of a list marker at `p` (below `h.end`) - `-`, `+`, `*`, or digits then
// `.` or `)` - or `p` when none starts there. The blank that must follow
// is the caller's check. Shared with the MDX fence pre-scan so both read
// list items alike.
markdown_list_marker_end :: proc(h: ^Lexer, p: u32) -> u32 {
	c := byte_at(h, p)
	if in_set(c, {'*', '+', '-'}) {
		return p + 1
	}
	q := p
	for q < h.end {
		if !is_digit(byte_at(h, q)) {
			break
		}
		q += 1
	}
	if q > p && q < h.end && (byte_at(h, q) == '.' || byte_at(h, q) == ')') {
		return q + 1
	}
	return p
}

// Skip up to three spaces from `p`, bounded by `stop`: the indentation a
// block construct may carry without becoming indented code.
markdown_skip_indent :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	p := p
	n: u32
	for n < 3 {
		if p >= stop {
			break
		}
		if byte_at(h, p) != ' ' {
			break
		}
		p += 1
		n += 1
	}
	return p
}

// Encode a fence's indentation for `markdown_fence_close` and the stream
// register's upper half. Same-line list markers (`has_list` != 0) record a
// strict container indent so a less-indented line ends the block; standalone
// fences indented 4+ columns set bit 15 to allow closers up to indent+3
// without ending the block on less-indented body lines. 0..3 spaces keep 0
// so four-space indented code never closes a top-level fence.
markdown_encode_fence_indent :: proc(cols: u32, has_list: bool) -> u32 {
	cols := cols
	if cols > 0x7fff {
		cols = 0x7fff
	}
	if has_list {
		return cols
	}
	if cols >= 4 {
		return cols | 0x8000
	}
	return 0
}

// Find the first fence closer line at or after `p`. Require `quotes` quote
// markers, at most three spaces, at least `length` `fence` bytes, then blanks.
// Match the opener's container prefixes. Return `h.end` if no closer exists.
// A missing container prefix ends the body before that line and sets
// `h.markdown_fence_ended`. MDX shares this scan to use the same body bounds.
markdown_fence_close :: proc(h: ^Lexer, p, fence, length, quotes, indent: u32) -> u32 {
	p := p
	h.markdown_fence_ended = false
	max_indent := (indent & 0x7fff) + 3
	for p < h.end {
		line_end := markdown_line_end(h, p)
		q := p
		skip: {
			// each block-quote level: up to three spaces, `>`, one optional blank
			n := quotes
			for n != 0 {
				q = markdown_skip_indent(h, q, line_end)
				if q >= line_end || byte_at(h, q) != '>' {
					h.markdown_fence_ended = true
					return p
				}
				q += 1
				if q < line_end && byte_at(h, q) == ' ' {
					q += 1
				}
				n -= 1
			}
			c: u32
			if (indent & 0x8000) != 0 {
				// Standalone indented fence: accept closers up to opener indent + 3
				// columns without ending the block on less-indented body lines.
				n = 0
				for q < line_end {
					c = byte_at(h, q)
					if !in_set(c, {'\t', ' '}) {
						break
					}
					n += (4 - (n & 3) if c == '\t' else 1)
					if n > max_indent {
						break skip
					}
					q += 1
				}
			} else {
				n = 0
				for n < indent {
					if q >= line_end {
						break skip
					}
					c = byte_at(h, q)
					if !in_set(c, {'\t', ' '}) {
						h.markdown_fence_ended = true
						return p
					}
					n += (4 - (n & 3) if c == '\t' else 1)
					q += 1
				}
				q = markdown_skip_indent(h, q, line_end)
			}
			n = q
			for q < line_end {
				if byte_at(h, q) != fence {
					break
				}
				q += 1
			}
			if q - n < length {
				break skip
			}
			for q < line_end {
				c = byte_at(h, q)
				if !is_blank(c) {
					break
				}
				q += 1
			}
			if q == line_end {
				return p
			}
		}
		p = markdown_after_line(h, line_end)
	}
	return h.end
}

// Clear embedded lexer state when its range ends within this chunk.
// Fence bodies and inline HTML temporarily replace `h.end`. An embedded
// lexer can save an unfinished mode there as if the chunk had ended.
// Keep that state only if the range continues in the next chunk.
// Otherwise it must not affect the Markdown that follows.
// A finished body's leftovers would also keep live line states after it
// from matching, so clear every body lexer's state too.
markdown_clear_embedded_stream :: proc(h: ^Lexer) {
	h.stream_region_kind = 0
	h.stream_region_started = 0
	stream_clear_embedded(h)
	h.php_streaming_code = 0
	h.php_stream_decl = 0
	h.php_stream_member = 0
	h.bash_arith = 0
	live_stack_used(h, 0, 0)
}

// Resume an open fence. Return 1 if its body consumes the whole chunk.
// The length register stores block-quote depth in its upper half.
// The language register stores list indentation in its upper half and
// uses bit 15 to mark a lexer that has run and needs resuming.
// `stream_chunk` resumes the outer fence. `markdown_code_range` resumes nested
// fences from the next depth's registers.
markdown_stream_resume :: proc(h: ^Lexer) -> bool {
	fence, length, reg: u32
	if h.markdown_depth != 0 {
		reg = markdown_fence_slot(h.markdown_depth)
		fence = h.markdown_fence_stack[reg]
		length = h.markdown_fence_stack[reg + 1]
		reg = h.markdown_fence_stack[reg + 2]
	} else {
		fence = h.markdown_stream_fence
		length = h.markdown_stream_fence_len
		reg = h.markdown_stream_lang
	}
	if fence == 0 {
		return false
	}
	// pseudo fence bytes 1 and 2: an MDX ESM block or JSX tag, which a
	// blank line ends
	if fence < 3 {
		return mdx_esm_resume(h, fence, reg)
	}
	lang := reg & 0x7fff
	quotes := length >> 16
	close := markdown_fence_close(h, h.ptr, fence, length & 0xffff, quotes, reg >> 16)
	ended := h.markdown_fence_ended
	markdown_fence_body(h, lang, h.ptr, close, quotes, (reg & 0x8000) != 0)
	if close == h.end {
		// still open: the body's stream state stays live for the next chunk
		if lang != 0 && h.markdown_body_ran {
			markdown_fence_set(h, fence, length, reg | 0x8000)
		}
		return true
	}
	// closed in this chunk: whatever the body left open is finished text
	markdown_clear_embedded_stream(h)
	h.ptr = close
	if !ended {
		markdown_fence_closer(h, quotes)
	}
	// a nested body records its own fences one depth down, so the registers
	// at this depth still describe the fence being closed
	markdown_fence_set(h, 0, 0, 0)
	markdown_fence_clear_deeper(h)
	return false
}

markdown_plain_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	mask: u32
	for h.end - p >= 16 {
		w := load128(h, p)
		hits := vec_or(vec_eq(w, splat('\n')), vec_eq(w, splat('\r')))
		hits = vec_or(hits, vec_or(vec_eq(w, splat('<')), vec_eq(w, splat('['))))
		hits = vec_or(hits, vec_or(vec_eq(w, splat('`')), vec_eq(w, splat('\\'))))
		hits = vec_or(hits, vec_or(vec_eq(w, splat('*')), vec_eq(w, splat('_'))))
		hits = vec_or(hits, vec_or(vec_eq(w, splat('|')), vec_eq(w, splat('~'))))
		mask = bitmask(hits)
		if mask != 0 {
			return p + trailing_zeros(mask)
		}
		p += 16
	}
	for p < h.end {
		mask = byte_at(h, p)
		if in_set(mask, {'\n', '\r', '*', '<', '[', '\\', '_', '`', '|', '~'}) {
			break
		}
		p += 1
	}
	return p
}

// Find the end of inline HTML starting at `lhs` on a line ending at `line_end`.
// Return lhs+1 if the next byte rules out a tag. Return 0 if a tag could
// start but has no closer on this line. The caller then skips later `<`
// bytes without rescanning, keeping repeated failures linear.
// Bound quoted attributes to the line. Extend script/style tags through
// their closing tag or `h.end` so the HTML lexer receives the raw-text body.
markdown_html_end :: proc(h: ^Lexer, lhs, line_end: u32) -> u32 {
	p := lhs + 1
	if p >= h.end {
		return p
	}
	c := byte_at(h, p)
	if c != '/' && c != '!' && c != '?' && !is_ident_start(c) && c != ':' {
		return p
	}
	// HTML comments need their real terminator, not the first `>`.
	if lhs + 4 <= h.end && match_at(h, lhs, "<!--") {
		p = lhs + 4
		if p < h.end && byte_at(h, p) == '>' {
			return p + 1
		}
		if p + 1 < h.end && match_at(h, p, "->") {
			return p + 2
		}
		// hop dash to dash with SIMD; a terminator must start with `-`
		for {
			p = lex_find_byte(h, p, '-')
			if p >= h.end {
				break
			}
			if p + 3 <= h.end && match_at(h, p, "-->") {
				return p + 3
			}
			p += 1
		}
		return h.end
	}
	// no `>` left on the line: nothing at or after `p` can close a tag
	if scan_find_special(h, p, line_end, '>', false, false) >= line_end {
		return 0
	}
	for {
		if p >= line_end {
			return 0
		}
		c = byte_at(h, p)
		p += 1
		if c == '>' {
			break
		}
		if c == '"' || c == '\'' {
			// hop to the closing quote with SIMD, bounded to the line
			p = scan_find_special(h, p, line_end, c, false, false)
			if p >= line_end {
				return 0
			}
			p += 1
		}
	}
	// raw-text elements: run through the close tag the HTML lexer will stop at
	if is_ident_start(byte_at(h, lhs + 1)) {
		kind := raw_text_kind(h, lhs + 1, html_name_end(h, lhs + 1))
		if kind != 0 {
			q := p
			for {
				q = lex_find_byte(h, q, '<')
				if q >= h.end {
					break
				}
				if is_raw_text_close(h, q, kind) {
					q = lex_find_byte(h, q, '>')
					if q < h.end {
						return q + 1
					}
					return h.end
				}
				q += 1
			}
			return h.end
		}
	}
	return p
}

// End (just past `>`) of a CommonMark autolink opening at the `<` at `lhs`,
// or 0. A URI autolink is a scheme - a letter, then 1-31 letters, digits,
// `+`, `.`, or `-` - a colon, and bytes other than blanks, controls, `<`,
// and `>`; an email autolink is `local@domain`, approximated with the
// usual address bytes. Both stay on one line, and both take precedence
// over inline HTML, which cannot name a tag with `:` or `@`.
markdown_autolink_end :: proc(h: ^Lexer, lhs, line_end: u32) -> u32 {
	c: u32
	p := lhs + 1
	// the scheme, or an email's local part: ASCII letters, the range `+`
	// through `9` (digits, `+`, `-`, `.`, and also `,` and `/`), `_`, and
	// non-ASCII bytes - one range test instead of four compares. A tag name
	// ends this loop within a few bytes, at a blank or `>`.
	for p < line_end {
		c = byte_at(h, p)
		if !is_letter(c) && c - '+' > 14 && c != '_' && c < 0x80 {
			break
		}
		p += 1
	}
	if p >= line_end {
		return 0
	}
	c = byte_at(h, p)
	if c == ':' && p - lhs - 3 <= 30 && is_letter(byte_at(h, lhs + 1)) {
		for {
			p += 1
			if p >= line_end {
				break
			}
			c = byte_at(h, p)
			if c == '>' {
				return p + 1
			}
			if c <= ' ' || c == '<' || c == 127 {
				break
			}
		}
		return 0
	}
	// email: a non-empty local part, `@`, a non-empty domain, then `>`
	if c != '@' || p == lhs + 1 {
		return 0
	}
	c = p
	for {
		p += 1
		if p >= line_end {
			break
		}
		if !markdown_is_alnum(byte_at(h, p)) && byte_at(h, p) != '.' && byte_at(h, p) != '-' {
			break
		}
	}
	if p > c + 1 && p < line_end && byte_at(h, p) == '>' {
		return p + 1
	}
	return 0
}

// Match an image inside a link: `[![alt](src)](href)`.
// Check this before generic links. If the whole construct fits on the
// line, emit the image inside the link and return the end after `)`.
// Otherwise emit nothing and return 0.
markdown_image_link :: proc(h: ^Lexer, lhs, line_end, alt: u32) -> u32 {
	if lhs + 3 >= line_end || !match_at(h, lhs + 1, "![") {
		return 0
	}
	// each of `](`, `)](`, and `)` must follow on the line
	if scan_find_special(h, lhs + 3, alt, '[', false, false) < alt {
		return 0
	}
	if alt + 1 >= line_end || byte_at(h, alt + 1) != '(' {
		return 0
	}
	src := scan_find_special(h, alt + 2, line_end, ')', false, false)
	if src + 2 >= line_end || !match_at(h, src + 1, "](") {
		return 0
	}
	href := scan_find_special(h, src + 3, line_end, ')', false, false)
	if href >= line_end {
		return 0
	}
	emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, lhs + 1)
	emit(h, TOKEN_NONE, lhs + 1, lhs + 2)
	markdown_link(h, lhs + 2, alt, src)
	markdown_link_tail(h, src + 1, href)
	return href + 1
}

// Emit the link `[text](uri)` whose `[` is at `lhs`, `]` at `close`, and
// `)` at `rhs`.
markdown_link :: proc(h: ^Lexer, lhs, close, rhs: u32) {
	emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, lhs + 1)
	emit(h, TOKEN_LINK_TEXT, lhs + 1, close)
	markdown_link_tail(h, close, rhs)
}

// Emit a link's `](uri)`: `]` at `close`, `)` at `rhs`.
markdown_link_tail :: proc(h: ^Lexer, close, rhs: u32) {
	emit(h, TOKEN_PUNCTUATION_BRACKET, close, close + 2)
	emit(h, TOKEN_LINK_URI, close + 2, rhs)
	emit(h, TOKEN_PUNCTUATION_BRACKET, rhs, rhs + 1)
}

// The next `c` or backtick in [`p`,`stop`), or `stop` - one SIMD comparison
// pair per 16 bytes. Wide loads may pass `stop` into the buffer slack;
// matches there are clamped away.
markdown_find_either :: proc(h: ^Lexer, p, stop, c: u32) -> u32 {
	p := p
	if p >= stop {
		return stop
	}
	for {
		w := load128(h, p)
		mask := bitmask(vec_or(vec_eq(w, splat(c)), vec_eq(w, splat('`'))))
		if mask != 0 {
			p += trailing_zeros(mask)
			break
		}
		p += 16
		if p >= stop {
			break
		}
	}
	return p if p < stop else stop
}

// End of the emphasis opened at `lhs` by `count` (1 to 3) `c` markers
// (`*`, `_` or `~`) and closed by a run of at least `count` markers (exactly
// `count` for `~`) on the line [.., `line_end`), or 0. `open` is the end of the
// opener run, which may be longer than `count`. A marker inside a code span
// never closes, a run never opens before a blank nor closes after one, and
// a `_` run neither opens glued to a preceding alphanumeric byte nor closes
// before one.
markdown_emphasis_end :: proc(h: ^Lexer, lhs, c, count, open, line_end: u32) -> u32 {
	p := open
	if p >= line_end || is_space(byte_at(h, p)) {
		return 0
	}
	if c == '_' {
		// `_` opens only when not glued to a preceding alphanumeric byte, so
		// `snake_case_name` stays plain. The byte before the chunk start is
		// a line break, which never flanks.
		if lhs > h.src_base && markdown_is_alnum(byte_at(h, lhs - 1)) {
			return 0
		}
	}
	mask := u32(1) << ((count + (3 if c == '_' else (6 if c == '~' else 0))) & 31)
	if h.markdown_no_close_line != line_end || p < h.markdown_no_close_from || p > h.markdown_no_close_tick {
		h.markdown_no_close_line = line_end
		h.markdown_no_close_mask = 0
		h.markdown_no_close_from = p
		h.markdown_no_close_tick = line_end
	}
	if (h.markdown_no_close_mask & mask) != 0 {
		return 0
	}
	tick := line_end
	for {
		// hop to the next marker or backtick with SIMD, bounded to the line
		p = markdown_find_either(h, p, line_end, c)
		if p >= line_end {
			h.markdown_no_close_mask |= mask
			h.markdown_no_close_from = open
			if tick < h.markdown_no_close_tick {
				h.markdown_no_close_tick = tick
			}
			return 0
		}
		q: u32
		// A code span hides the markers inside it: resume after the span, or
		// after an unmatched backtick run, which is literal text.
		if byte_at(h, p) == '`' {
			if tick == line_end {
				tick = p
			}
			q = markdown_code_span_end(h, p, line_end)
			p = q if q != 0 else markdown_run_end(h, p, line_end)
			continue
		}
		run := markdown_run_end(h, p, line_end)
		slashes := p
		for {
			if byte_at(h, slashes - 1) == '\\' {
				slashes -= 1
			} else {
				break
			}
		}
		p += ((p - slashes) & 1)
		q = p + count
		if q > run || c == '~' && q != run || is_space(byte_at(h, p - 1)) {
			p = run
			continue
		}
		// `_` cannot close right before an ASCII letter or digit, so
		// `_private_method` stays plain. A non-ASCII byte after it is taken as
		// punctuation: `_word_—` and `_word_’s` are far more common than a
		// non-ASCII letter glued to the closer.
		if c != '_' || q >= line_end || byte_at(h, q) >= 0x80 || !markdown_is_alnum(byte_at(h, q)) {
			return q
		}
		p = run
	}
	return 0
}

markdown_html_range :: proc(h: ^Lexer, from, to: u32) {
	h.markdown_html_at = to
	save := h.end
	h.end = to
	h.ptr = from
	hl_html(h)
	h.end = save
	h.ptr = to
}

markdown_yaml_range :: proc(h: ^Lexer, from, to: u32) {
	save := h.end
	h.end = to
	h.ptr = from
	hl_yaml(h)
	h.end = save
	h.ptr = to
}

// Saved when a chunk ends and loaded when the next one starts.
Markdown_Carry :: struct #packed {
	has_list: bool,
}

// Saved when the main loop stops inside a long line.
Markdown_Locals :: struct #packed {
	has_list, line_start, stream_root: bool,
	indent_base, line_cache, html_no_close, link_no_close, link_close, quotes: u32,
}

hl_markdown :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MARKDOWN)
	body, close: u32
	has_list: bool
	indent_base: u32
	// End of the line the cursor is on, computed lazily. Valid only while
	// `h.ptr` stays below it; every user re-derives it once `h.ptr` reaches or
	// passes it. Within one call `h.ptr` only moves forward and `h.end` is restored
	// around embedded ranges, so a value below the cache never crosses CR/LF.
	line_cache: u32
	line_start: bool
	// Cache failed scans on this line. No tag closes before `html_no_close`.
	// No link starting before `link_no_close` can complete.
	// These bounds expire as the cursor advances and prevent repeated scans
	// to the line end for sequences of `<` or `[`.
	html_no_close: u32
	link_no_close, link_close: u32
	// block-quote markers seen on the current line; a fence opened behind
	// them closes only behind the same prefix
	quotes: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Markdown_Locals)^
		has_list = saved.has_list
		indent_base = saved.indent_base
		line_cache = saved.line_cache
		line_start = saved.line_start
		html_no_close = saved.html_no_close
		link_no_close = saved.link_no_close
		link_close = saved.link_close
		quotes = saved.quotes
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.markdown
			has_list = saved.has_list
		}
		// Each stream chunk is rewritten at the same base address, so a line-end
		// cache restored from an earlier chunk points into unrelated bytes and
		// may exceed the new `h.end`. Start every call with the cache invalid.
		line_cache = 0
		html_no_close = 0
		link_no_close = 0
		link_close = 0
		h.markdown_no_close_line = 0
		quotes = 0
		// YAML front matter is recognized only at the beginning of the source and
		// only when the opener occupies its own line. Every stream chunk starts
		// at `h.src_base`, so streaming also demands the first chunk: otherwise a
		// thematic break `---` mid-document would open front matter.
		body = front_matter_open(h)
		if body != 0 {
			emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, body)
			close = front_matter_close(h, body)
			markdown_yaml_range(h, body, close)
			if h.streaming && close == h.end {
				stream_set_region(h, 4)
				h.stream_region_started = 1
			} else if h.streaming {
				markdown_clear_embedded_stream(h)
			}
			front_matter_closer(h, close)
		}
		line_start = h.ptr == h.src_base || h.ptr > h.src_base && is_newline(byte_at(h, h.ptr - 1))
		indent_base = h.ptr
	}
	next: for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Markdown_Locals)^ = {has_list = has_list, indent_base = indent_base,
				line_cache = line_cache, line_start = line_start, html_no_close = html_no_close,
				link_no_close = link_no_close, link_close = link_close, quotes = quotes, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		// Newline bytes are gaps and reset block-prefix recognition.
		if is_newline(c) {
			h.ptr = lhs + 1
			if c == '\r' && byte_in_range(h, h.ptr) == '\n' {
				h.ptr += 1
			}
			emit_gap(h, lhs, h.ptr)
			line_start = true
			quotes = 0
			has_list = false
			indent_base = h.ptr
			continue
		}
		count: u32
		p: u32
		q: u32
		if line_start {
			// Up to three leading spaces retain line-start meaning.
			if c == ' ' {
				count = 0
				for h.ptr < h.end {
					if byte_at(h, h.ptr) != ' ' {
						break
					}
					if count >= 3 {
						break
					}
					h.ptr += 1
					count += 1
				}
				emit_gap(h, lhs, h.ptr)
				continue
			}
			// Block quote marker. Keeping line-start state accepts nested `>
			// >`.
			if c == '>' {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, h.ptr)
				quotes += 1
				has_list = false
				indent_base = h.ptr + u32(h.ptr < h.end && byte_at(h, h.ptr) == ' ')
				continue
			}
			line_end: u32
			// ATX heading.
			if c == '#' {
				p = h.ptr
				for p < h.end {
					if byte_at(h, p) != '#' {
						break
					}
					p += 1
				}
				if p - h.ptr <= 6 && p < h.end && is_space(byte_at(h, p)) {
					emit(h, TOKEN_TITLE, h.ptr, p)
					h.ptr = p
					line_end = markdown_line_end(h, h.ptr)
					// The blanks after the marker are line-bounded: an empty
					// heading must not eat the newline and take the next line
					// as its title.
					p = h.ptr
					for h.ptr < line_end {
						if !is_space(byte_at(h, h.ptr)) {
							break
						}
						h.ptr += 1
					}
					emit_gap(h, p, h.ptr)
					emit(h, TOKEN_TITLE, h.ptr, line_end)
					h.ptr = line_end
					line_start = false
					continue
				}
			}
			// Fenced code block. A supported info-string language delegates the
			// bounded body to its lexer; unknown languages remain text.literal.
			// A closing fence starts a line and is at least the opener's
			// length.
			if c == '`' || c == '~' {
				fence := c
				p = h.ptr
				for p < h.end {
					if byte_at(h, p) != fence {
						break
					}
					p += 1
				}
				fence_len := p - h.ptr
				fence_open: {
					if fence_len >= 3 {
						line_end = markdown_line_end(h, h.ptr)
						if fence == '`' {
							if scan_find_special(h, p, line_end, '`', false, false) < line_end {
								break fence_open
							}
						}
						q = p
						for q < line_end {
							if !is_space(byte_at(h, q)) {
								break
							}
							q += 1
						}
						// Pandoc and Quarto brace the language: `{python}`,
						// `{.rust}`, `{r, echo=FALSE}`.
						if q < line_end && byte_at(h, q) == '{' {
							q += 1
							if q < line_end && byte_at(h, q) == '.' {
								q += 1
							}
						}
						info := q
						// The language word also ends at attributes glued to it:
						// rustdoc `rust,ignore`, VitePress `js{4}` and
						// `ts:line-numbers`. No alias contains these bytes.
						for q < line_end {
							c = byte_at(h, q)
							if is_space(c) {
								break
							}
							if in_set(c, {',', ':', '{', '}'}) {
								break
							}
							q += 1
						}
						lang := language_by_name_at(h, info, q)
						indent := markdown_encode_fence_indent(h.ptr - indent_base, has_list)
						body = markdown_after_line(h, line_end)
						emit(h, TOKEN_PUNCTUATION_DELIMITER, h.ptr, body)
						close = markdown_fence_close(h, body, fence, fence_len, quotes, indent)
						ended := h.markdown_fence_ended
						markdown_fence_body(h, lang, body, close, quotes, false)
						if h.streaming {
							if close == h.eof {
								// the body continues in the next chunk: whatever
								// its lexer left open stays live, and the registers
								// record the fence - run length in the low half,
								// block-quote depth above, and bit 15 of the
								// language once the body's lexer has run
								markdown_fence_set(h, fence, (0xffff if fence_len > 0xffff else fence_len) | ((0x7fff if quotes > 0x7fff else quotes) << 16), (lang | (indent << 16)) | (0x8000 if lang != 0 &&
									h.markdown_body_ran else 0))
							} else {
								// the block closed in this chunk: a construct its
								// body left open, and fences left open at deeper
								// depths, are finished text
								markdown_clear_embedded_stream(h)
								markdown_fence_clear_deeper(h)
							}
						}
						h.ptr = close
						if !ended && close < h.end {
							markdown_fence_closer(h, quotes)
						}
						// the closer consumed its line break: the next line starts
						// outside the block quote until it shows its own `>`
						line_start = true
						quotes = 0
						has_list = false
						indent_base = h.ptr
						continue
					}
				}
			}
			// Unordered and ordered list markers.
			p = markdown_list_marker_end(h, h.ptr)
			if p > h.ptr && p < h.end && is_space(byte_at(h, p)) {
				has_list = true
				h.ptr = p
				emit(h, TOKEN_PUNCTUATION_LIST_MARKER, lhs, h.ptr)
				// the item content keeps line-start meaning: `- `js` opens
				// a fence and `- # title` is a heading
				continue
			}
			line_start = false
		}
		// Pipe-table punctuation. A lightweight lexer also accepts a lone pipe
		// as markup rather than buffering table state.
		if c == '|' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, h.ptr)
			continue
		}
		// `<`, a backtick, `[`, `*`, `_`, `~`, or `\`: the checks above took line
		// breaks and `|`. These constructs stop at the line end; find it once.
		if in_set(c, {'\n', '\r', '*', '<', '[', '\\', '_', '`', '|', '~'}) {
			if h.ptr >= line_cache {
				line_cache = markdown_line_end(h, h.ptr)
			}
			// Autolinks, else inline HTML: give exactly one bounded construct
			// to the HTML lexer.
			if c == '<' {
				q = markdown_autolink_end(h, h.ptr, line_cache)
				if q != 0 {
					p = q - 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, h.ptr, h.ptr + 1)
					emit(h, TOKEN_LINK_URI, h.ptr + 1, p)
					emit(h, TOKEN_PUNCTUATION_BRACKET, p, q)
					h.ptr = q
					continue
				}
				if h.ptr >= html_no_close {
					html_end := markdown_html_end(h, h.ptr, line_cache)
					if html_end == 0 {
						html_no_close = line_cache
					}
					if html_end > h.ptr + 1 {
						markdown_html_range(h, h.ptr, html_end)
						// the HTML lexer checkpoints an open script/style body
						// at its range end; that is only the chunk end when the
						// range reaches `h.eof`, otherwise markdown continues here
						if h.streaming && html_end != h.eof {
							markdown_clear_embedded_stream(h)
						}
						continue
					}
				}
			}
			// Inline code run. A run without a closer on the line is literal text.
			if c == '`' {
				q = markdown_code_span_end(h, h.ptr, line_cache)
				if q != 0 {
					h.ptr = q
					emit(h, TOKEN_TEXT_LITERAL, lhs, h.ptr)
				} else {
					h.ptr = markdown_run_end(h, h.ptr, line_cache)
					emit(h, TOKEN_NONE, lhs, h.ptr)
				}
				// WARNING: extend the cached miss only across the same code span the closer scan skipped.
				if lhs == h.markdown_no_close_tick {
					h.markdown_no_close_tick = scan_find_special(h, h.ptr, line_cache, '`', false, false)
				}
				continue
			}
			// `[label](uri)` links. A `[` whose `]` scan would start at or
			// before a memoised failure finds the same `]` again, or none: skip
			// it.
			if c == '[' {
				if h.ptr + 1 > link_no_close {
					if h.ptr >= link_close {
						link_close = scan_find_special(h, h.ptr + 1, line_cache, ']', false, false)
					}
					p = link_close
					q = markdown_image_link(h, h.ptr, line_cache, p)
					if q != 0 {
						h.ptr = q
						continue
					}
					q = h.ptr + 1
					for {
						q = scan_find_special(h, q, p, '[', true, false)
						if q >= p {
							break
						}
						if byte_at(h, q) == '[' {
							break
						}
						q += 2
					}
					if q < p {
						h.ptr = q
						emit(h, TOKEN_NONE, lhs, h.ptr)
						continue
					}
					if p + 1 < line_cache && byte_at(h, p) == ']' && byte_at(h, p + 1) == '(' {
						// a `(` before the `)` nests: destinations take balanced parentheses
						q = scan_find3(h, p + 2, '(', ')', '\n')
						if q >= line_cache {
							q = line_cache
						}
						if q < line_cache && byte_at(h, q) == '(' {
							count = 0
							for q < line_cache {
								if count != 0 && byte_at(h, q) <= ' ' {
									break
								}
								if byte_at(h, q) == '(' {
									count += 1
								}
								if byte_at(h, q) == ')' {
									if count == 0 {
										break
									}
									count -= 1
								}
								q += 1
							}
						}
						if q < line_cache && byte_at(h, q) == ')' {
							markdown_link(h, h.ptr, p, q)
							h.ptr = q + 1
							continue
						}
						// a blank inside an unbalanced `(` ends the destination at `q`; a
						// later `[` before `q` is not retried, which keeps the line linear
						link_no_close = q
					} else {
						// `]` missing, or not followed by `(`: later `[` up to
						// that `]` would find the same one
						link_no_close = line_cache if p >= line_cache else p
					}
				}
			}
			// Delimiters share the style of the enclosed Markdown text.
			if in_set(c, {'*', '_', '~'}) {
				p = markdown_run_end(h, lhs, line_cache)
				count = p - lhs
				// `~` pairs one or two tildes of equal width. A `*`/`_` run
				// tries widths 3, 2, 1 so one part of a mixed run such as
				// `***a** b*` still pairs.
				count = (count if count <= 2 else 0) if c == '~' else (3 if count > 3 else count)
				for count != 0 {
					close = markdown_emphasis_end(h, lhs, c, count, p, line_cache)
					if close == 0 {
						count = count - 1 if c != '~' else 0
						continue
					}
					emit(h,
						TOKEN_MARKUP_STRIKETHROUGH if c == '~' else (TOKEN_EMPHASIS_STRONG_ITALIC if count == 3 else (TOKEN_EMPHASIS_STRONG if count == 2 else TOKEN_EMPHASIS)),
						lhs, close)
					h.ptr = close
					continue next
				}
				h.ptr = p
				emit(h, TOKEN_NONE, lhs, h.ptr)
				continue
			}
			// Backslash escape: only ASCII punctuation can be escaped. Any
			// other byte stays outside the token, so `\` before a line break is
			// a hard break and the next line keeps its line-start meaning.
			if c == '\\' {
				h.ptr += 1
				if h.ptr < h.end && markdown_is_punct(byte_at(h, h.ptr)) {
					h.ptr += 1
					emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
				} else {
					emit(h, TOKEN_NONE, lhs, h.ptr)
				}
				continue
			}
		}
		// Batch ordinary text up to the next potentially meaningful byte.
		h.ptr += 1
		h.ptr = markdown_plain_end(h, h.ptr)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.markdown, Markdown_Carry{has_list = has_list})
		h.stream_depth = false
	}
}
