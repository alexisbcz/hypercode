// Ported from pierre/packages/highlights/src/langs/org.wat (Apache-2.0)
#+private
package highlights

Org_State :: struct {
	// Bit (marker & 31) is set for each emphasis marker with no closer later
	// on the current line, so a line of unpaired markers stays linear. Bits
	// 0-5 do the same for `]]`, `\)`, `\]`, `}}`, `]`, and `>`. Reset at each
	// line start.
	org_no_close: u32,
	// a `}}` not followed by `}` before the stop: every `{{{` that finds it first fails
	org_macro_fail: u32,
}

// Whether the `n` (1..8) bytes at `p` equal `w` after `| 0x20` on each byte:
// ASCII letters compare without case, and `_` reads as `\7f`.
org_is :: proc(h: ^Lexer, p, n: u32, w: u64) -> bool {
	return ((load64(h, p) | 0x2020202020202020) & (~u64(0) >> (u64((8 - n) << 3) & 63))) == w
}

// End of the name at `p`: identifier bytes and `-`, bounded by `stop`.
org_name_end :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	p := p
	for p < stop {
		c := byte_at(h, p)
		if !is_ident_continue(c) && c != '-' {
			break
		}
		p += 1
	}
	return p
}

// First pair of bytes `w` (source order) in [`p`,`stop`), or `stop`.
org_find2 :: proc(h: ^Lexer, p, stop, w: u32) -> u32 {
	p := p
	for {
		p = scan_find_special(h, p, stop, w & 255, false, false)
		if p + 1 >= stop {
			break
		}
		if load16(h, p) == w {
			break
		}
		p += 1
	}
	return p if p + 1 < stop else stop
}

// The block name [`p`,`q`): 1 src, 2 example, 3 export, 4 comment, 0 another.
org_block_name :: proc(h: ^Lexer, p, q: u32) -> u32 {
	n := q - p
	if n == 3 {
		return u32(org_is(h, p, 3, pack64("src")))
	}
	if n == 6 {
		return u32(org_is(h, p, 6, pack64("export"))) * 3
	}
	if n == 7 {
		if org_is(h, p, 7, pack64("example")) {
			return 2
		}
		return u32(org_is(h, p, 7, pack64("comment"))) << 2
	}
	return 0
}

// Whether the line at `p` is `#+end_` and block name `code`, in any case.
org_is_end :: proc(h: ^Lexer, p, code: u32) -> bool {
	p := p
	stop := lex_find_either(h, p, '\n', '\r')
	p = lex_skip_space_at(h, p)
	if p + 6 > stop {
		return false
	}
	return org_is(h, p, 6, pack64("#+end\x7f")) && org_block_name(h, p + 6, org_name_end(h, p + 6, stop)) == code
}

// End of `SCHEDULED:`, `DEADLINE:`, or `CLOSED:` at `p`, before `stop`, or 0.
org_planning :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	n := stop - p
	if i32(n) >= 10 && match_at(h, p, "SCHEDULED:") {
		return p + 10
	}
	if i32(n) >= 9 && match_at(h, p, "DEADLINE") && byte_at(h, p + 8) == ':' {
		return p + 9
	}
	if i32(n) >= 7 && match_at(h, p, "CLOSED:") {
		return p + 7
	}
	return 0
}

// Whether [`p`,`q`) is a TODO keyword of a headline.
org_is_todo :: proc(h: ^Lexer, p, q: u32) -> bool {
	n := q - p
	w := load32(h, p)
	if n == 4 {
		return w == pack32("TODO") || w == pack32("DONE") || w == pack32("NEXT") || w == pack32("WAIT") ||
			w == pack32("HOLD")
	}
	if n == 7 {
		return match_at(h, p, "WAITING")
	}
	return (n == 8 || n == 9) && match_at(h, p, "CANCELLE")
}

// A timestamp `<2024-01-31 Wed 10:00>` or `[2024-01-31]` at `p`: its end
// after the closing bracket, or 0.
org_timestamp :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	if p + 7 > stop {
		return 0
	}
	if byte_at(h, p + 5) != '-' || !is_digit(byte_at(h, p + 1)) || !is_digit(byte_at(h, p + 2)) ||
		!is_digit(byte_at(h, p + 3)) || !is_digit(byte_at(h, p + 4)) {
		return 0
	}
	bit: u32 = 16 if byte_at(h, p) == '[' else 32
	if (h.org_no_close & bit) != 0 {
		return 0
	}
	q := scan_find_special(h, p, stop, byte_at(h, p) + 2, false, false)
	if q >= stop {
		h.org_no_close |= bit
		return 0
	}
	return q + 1
}

// Inline markup from `h.ptr` to `stop`: emphasis, links, footnotes,
// timestamps, LaTeX, entities, and macros. Other text gets `base`. In a
// table row (`table`), `|` separates cells.
org_inline :: proc(h: ^Lexer, stop, base: u32, table: bool) {
	for h.ptr < stop {
		lhs := h.ptr
		c := byte_at(h, lhs)
		p: u32
		q: u32
		if !in_set(c, {'$', '*', '+', '/', '<', '=', '[', '\\', '_', '{', '|', '~'}) {
			p = lhs
			for {
				p += 1
				if p >= stop {
					break
				}
				c = byte_at(h, p)
				if in_set(c, {'$', '*', '+', '/', '<', '=', '[', '\\', '_', '{', '|', '~'}) {
					break
				}
			}
			if c == '/' && p + 1 < stop && match_at(h, p - 1, "://") {
				q = rst_word_start(h, lhs, p - 1)
				if q < p - 1 {
					emit(h, base, lhs, q)
					h.ptr = scan_find_special(h, p, stop, ' ', false, false)
					emit(h, TOKEN_LINK_URI, q, h.ptr)
					continue
				}
			}
			h.ptr = p
			emit(h, base, lhs, p)
			continue
		}
		h.ptr = lhs + 1
		c2 := byte_at(h, h.ptr) if h.ptr < stop else 0
		plain_byte: {
			if c == '|' {
				if !table {
					break plain_byte
				}
				emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, h.ptr)
				continue
			}
			// `[[target]]`, `[[target][text]]`, `[fn:x]`, `[2024-01-31]`
			if c == '[' {
				if c2 == '[' {
					if (h.org_no_close & 1) != 0 {
						break plain_byte
					}
					q = org_find2(h, lhs + 2, stop, pack32("]]"))
					if q >= stop {
						h.org_no_close |= 1
						break plain_byte
					}
					p = org_find2(h, lhs + 2, q, pack32("]["))
					h.ptr = lhs + 2
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					emit(h, TOKEN_LINK_URI, h.ptr, p)
					if p < q {
						emit(h, TOKEN_PUNCTUATION_BRACKET, p, p + 2)
						emit(h, TOKEN_LINK_TEXT, p + 2, q)
					}
					h.ptr = q + 2
					emit(h, TOKEN_PUNCTUATION_BRACKET, q, h.ptr)
					continue
				}
				q = org_timestamp(h, lhs, stop)
				if q != 0 {
					h.ptr = q
					emit(h, TOKEN_CONSTANT, lhs, q)
					continue
				}
				if lhs + 4 > stop || !match_at(h, lhs + 1, "fn:") {
					break plain_byte
				}
				if (h.org_no_close & 16) != 0 {
					break plain_byte
				}
				q = scan_find_special(h, lhs, stop, ']', false, false)
				if q >= stop {
					h.org_no_close |= 16
					break plain_byte
				}
				h.ptr = q + 1
				emit(h, TOKEN_LABEL, lhs, h.ptr)
				continue
			}
			// an active timestamp, then perhaps the next planning keyword
			if c == '<' {
				q = org_timestamp(h, lhs, stop)
				if q == 0 {
					break plain_byte
				}
				h.ptr = q
				emit(h, TOKEN_CONSTANT, lhs, q)
				h.ptr = lex_skip_space_at(h, q)
				emit_gap(h, q, h.ptr)
				q = org_planning(h, h.ptr, stop)
				if q != 0 {
					emit(h, TOKEN_KEYWORD, h.ptr, q)
					h.ptr = q
				}
				continue
			}
			// `math`$`
			if c == '$' {
				if c2 == 0 || is_space(c2) {
					break plain_byte
				}
				q = scan_find_special(h, h.ptr, stop, '$', false, false)
				if q >= stop || is_space(byte_at(h, q - 1)) {
					break plain_byte
				}
				h.ptr = q + 1
				emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
				continue
			}
			bit: u32
			// `\(math\)`, `\[math\]`, and entities such as `\alpha`
			if c == '\\' {
				if c2 == '(' || c2 == '[' {
					bit = 4 if c2 == '[' else 2
					if (h.org_no_close & bit) != 0 {
						break plain_byte
					}
					q = org_find2(h, lhs + 2, stop, 92 | (c2 + (2 if c2 == '[' else 1)) << 8)
					if q >= stop {
						h.org_no_close |= bit
						break plain_byte
					}
					h.ptr = q + 2
					emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
					continue
				}
				if !is_letter(c2) {
					break plain_byte
				}
				scan_ident_run(h, 0)
				if h.ptr > stop {
					h.ptr = stop
				}
				emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
				continue
			}
			// `{{{macro(args)}}}`
			if c == '{' {
				if lhs + 3 > stop || !match_at(h, lhs + 1, "{{") {
					break plain_byte
				}
				if (h.org_no_close & 8) != 0 {
					break plain_byte
				}
				if lhs + 3 <= h.org_macro_fail {
					break plain_byte
				}
				q = org_find2(h, lhs + 3, stop, pack32("}}"))
				if q >= stop {
					h.org_no_close |= 8
					break plain_byte
				}
				if q + 2 >= stop || byte_at(h, q + 2) != '}' {
					h.org_macro_fail = q
					break plain_byte
				}
				h.ptr = q + 3
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
				continue
			}
			// emphasis `*b*`, `/i/`, `_u_`, `=v=`, `~c~`, `+s+`: the opener
			// follows no word byte and precedes a non-blank; the closer follows a
			// non-blank and precedes no word byte
			bit = u32(1) << ((c & 31) & 31)
			if (h.org_no_close & bit) != 0 || c2 == 0 || is_space(c2) ||
				lhs > h.src_base && is_ident_continue(byte_at(h, lhs - 1)) {
				break plain_byte
			}
			q = lhs + 1
			for {
				q = scan_find_special(h, q + 1, stop, c, false, false)
				if q >= stop {
					h.org_no_close |= bit
					break plain_byte
				}
				if is_space(byte_at(h, q - 1)) {
					continue
				}
				if q + 1 >= stop {
					break
				}
				if !is_ident_continue(byte_at(h, q + 1)) {
					break
				}
			}
			h.ptr = q + 1
			emit(h, TOKEN_EMPHASIS_STRONG if c == '*' else (TOKEN_EMPHASIS if c == '/' ||
				c == '_' else (TOKEN_COMMENT if c == '+' else (TOKEN_STRING if c == '=' else TOKEN_TEXT_LITERAL))),
					lhs, h.ptr)
			continue
		}
		emit(h, base, lhs, h.ptr)
	}
}

// Saved when a chunk ends and loaded when the next one starts.
Org_Carry :: struct #packed {
	block: u32,
}

// Saved when the main loop stops inside a long line.
Org_Locals :: struct #packed {
	block: u32,
	stream_root: bool,
}

// Org mode, line by line. `block`: an open block body. Bits 0-3: the block
// name that closes it (see `org_block_name`). Bit 4: the source lexer
// already ran in an earlier chunk. Bits 8-23: the language of a source
// block (custom lexers use IDs from 256), highlighted by
// `markdown_code_range`. Bits 24-31: the stream region the body left open
// while region 92 marks our open body for `stream_resume_lang`.
hl_org :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ORG)
	block: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Org_Locals)^
		block = saved.block
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.org
			block = saved.block
		}
		h.org_macro_fail = 0
		if h.stream_region_kind == 92 {
			h.stream_region_kind = block >> 24
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Org_Locals)^ = {block = block, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		h.org_no_close = 0
		line: {
			c: u32
			p: u32
			q: u32
			if block != 0 {
				c = block & 15
				q = (block >> 8) & 0xffff
				if q != 0 {
					p = lhs
					for p < h.end {
						if org_is_end(h, p, c) {
							break
						}
						p = markdown_after_line(h, lex_find_either(h, p, '\n', '\r'))
					}
					markdown_code_range(h, q, lhs, p, ((block >> 4) & 1) != 0)
					if p >= h.end {
						block |= (u32(h.markdown_body_ran) << 4)
						if h.streaming && h.end == h.eof {
							block = (block & 0xffffff) | (h.stream_region_kind << 24)
							h.stream_region_kind = 92
						}
						continue
					}
					if h.streaming {
						markdown_clear_embedded_stream(h)
					}
					lhs = p
				} else if !org_is_end(h, lhs, c) {
					h.ptr = lex_find_either(h, lhs, '\n', '\r')
					emit(h, TOKEN_COMMENT if c == 4 else TOKEN_TEXT_LITERAL, lhs, h.ptr)
					break line
				}
				block = 0
			}
			line_end := lex_find_either(h, lhs, '\n', '\r')
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			p = h.ptr
			if p >= line_end {
				break line
			}
			rhs := rst_trim_end(h, p, line_end)
			c = byte_at(h, p)
			c2 := byte_at(h, p + 1) if p + 1 < line_end else 32
			// headline: stars, TODO keyword, priority, title, tags
			if c == '*' && p == lhs {
				q = p
				for {
					q += 1
					if q >= line_end {
						break
					}
					if byte_at(h, q) != '*' {
						break
					}
				}
				if q >= line_end || is_space(byte_at(h, q)) {
					emit(h, TOKEN_PUNCTUATION_MARKUP, p, q)
					h.ptr = lex_skip_space_at(h, q)
					emit_gap(h, q, h.ptr)
					p = h.ptr
					q = org_name_end(h, p, rhs)
					if org_is_todo(h, p, q) {
						emit(h, TOKEN_KEYWORD, p, q)
						h.ptr = lex_skip_space_at(h, q)
						emit_gap(h, q, h.ptr)
						p = h.ptr
					}
					if p + 4 <= rhs && match_at(h, p, "[#") && byte_at(h, p + 3) == ']' {
						q = p + 4
						emit(h, TOKEN_CONSTANT, p, q)
						h.ptr = lex_skip_space_at(h, q)
						emit_gap(h, q, h.ptr)
					}
					// trailing `:tag1:tag2:` after a blank
					q = rhs
					if byte_at(h, rhs - 1) == ':' {
						for {
							q -= 1
							if q <= h.ptr {
								q = rhs
								break
							}
							c = byte_at(h, q - 1)
							if is_space(c) {
								break
							}
							if is_ident_continue(c) || c == ':' || c == '@' {
								continue
							}
							q = rhs
							break
						}
						if byte_at(h, q) != ':' {
							q = rhs
						}
					}
					org_inline(h, q, TOKEN_TITLE, false)
					emit(h, TOKEN_LABEL, q, rhs)
					if h.ptr < rhs {
						h.ptr = rhs
					}
					break line
				}
			}
			if c == '#' {
				// `# comment`
				if is_space(c2) {
					h.ptr = line_end
					emit(h, TOKEN_COMMENT, p, line_end)
					break line
				}
				if c2 == '+' {
					q = org_name_end(h, p + 2, line_end)
					if q >= p + 8 && org_is(h, p, 8, pack64("#+begin\x7f")) {
						c = org_block_name(h, p + 8, q)
						emit(h, TOKEN_KEYWORD, p, q)
						h.ptr = lex_skip_space_at(h, q)
						emit_gap(h, q, h.ptr)
						p = h.ptr
						block = c
						// the language of a source block
						if c != 0 {
							q = scan_find_special(h, p, rhs, ' ', false, false)
							emit(h, TOKEN_LABEL, p, q)
							if c == 1 {
								c = language_by_name_at(h, p, q)
								// an Org body would reuse our checkpoint window
								if c != LANGUAGE_ORG {
									block |= (c << 8)
								}
							}
							h.ptr = lex_skip_space_at(h, q)
							emit_gap(h, q, h.ptr)
						}
						emit(h, TOKEN_ATTRIBUTE, h.ptr, rhs)
						if h.ptr < rhs {
							h.ptr = rhs
						}
						break line
					}
					// `#+TITLE: value`, `#+end_src`
					if byte_in_range(h, q) == ':' {
						q += 1
					}
					emit(h, TOKEN_KEYWORD, p, q)
					c = TOKEN_TITLE if q - p == 8 && org_is(h, p, 8, pack64("#+title:")) else TOKEN_NONE
					h.ptr = lex_skip_space_at(h, q)
					emit_gap(h, q, h.ptr)
					org_inline(h, rhs, c, false)
					break line
				}
			}
			if c == ':' {
				// `: fixed-width text`
				if is_space(c2) {
					h.ptr = line_end
					emit(h, TOKEN_TEXT_LITERAL, p, line_end)
					break line
				}
				// `:PROPERTIES:` and `:END:` alone; `:key: value` inside drawers
				q = org_name_end(h, p + 1, rhs)
				if byte_in_range(h, q) == '+' {
					q += 1
				}
				if q < rhs && byte_at(h, q) == ':' {
					q += 1
					emit(h, TOKEN_KEYWORD if q == rhs else TOKEN_PROPERTY, p, q)
					h.ptr = lex_skip_space_at(h, q)
					emit_gap(h, q, h.ptr)
					org_inline(h, rhs, TOKEN_NONE, false)
					break line
				}
			}
			// `-----` rule
			if c == '-' && rhs - p >= 5 {
				q = p
				for {
					q += 1
					if q >= rhs {
						break
					}
					if byte_at(h, q) != '-' {
						break
					}
				}
				if q == rhs {
					h.ptr = rhs
					emit(h, TOKEN_PUNCTUATION_MARKUP, p, rhs)
					break line
				}
			}
			// table rows and `|---+---|` rules
			if c == '|' {
				if c2 == '-' {
					h.ptr = rhs
					emit(h, TOKEN_PUNCTUATION_MARKUP, p, rhs)
					break line
				}
				org_inline(h, rhs, TOKEN_NONE, true)
				break line
			}
			// planning: `SCHEDULED: <2024-01-31 Wed>`
			q = org_planning(h, p, rhs)
			if q != 0 {
				emit(h, TOKEN_KEYWORD, p, q)
				h.ptr = q
				org_inline(h, rhs, TOKEN_NONE, false)
				break line
			}
			// list items: `-`, `+`, `*` (indented), `1.`, `1)`, `a.`; then a
			// checkbox and a `term ::` of a description list
			q = p + 1
			if c != '-' && c != '+' && (c != '*' || p <= lhs) {
				q = p
				if is_digit(c) {
					for {
						q += 1
						if q >= rhs {
							break
						}
						if !is_digit(byte_at(h, q)) {
							break
						}
					}
				}
				if is_letter(c) {
					q = p + 1
				}
				c = byte_in_range(h, q)
				q = q + 1 if q > p && (c == '.' || c == ')') else p
			}
			if q > p && (q >= rhs || is_space(byte_at(h, q))) {
				emit(h, TOKEN_PUNCTUATION_LIST_MARKER, p, q)
				h.ptr = lex_skip_space_at(h, q)
				emit_gap(h, q, h.ptr)
				p = h.ptr
				if p + 3 <= rhs && byte_at(h, p) == '[' && byte_at(h, p + 2) == ']' {
					c = byte_at(h, p + 1)
					if c == ' ' || c == '-' || (c | ' ') == 'x' {
						q = p + 3
						emit(h, TOKEN_PUNCTUATION_SPECIAL, p, q)
						h.ptr = lex_skip_space_at(h, q)
						emit_gap(h, q, h.ptr)
						p = h.ptr
					}
				}
				q = p
				for {
					q = org_find2(h, q, rhs, pack32("::"))
					if q >= rhs {
						break
					}
					if q > p && is_space(byte_at(h, q - 1)) && (q + 2 >= rhs || is_space(byte_at(h, q + 2))) {
						org_inline(h, q, TOKEN_PROPERTY, false)
						// the term ends before the line end: its failed searches no longer hold
						h.org_no_close = 0
						h.ptr = q + 2
						emit(h, TOKEN_PUNCTUATION_SPECIAL, q, h.ptr)
						break
					}
					q += 1
				}
			}
			org_inline(h, rhs, TOKEN_NONE, false)
		}
		// the line break, and blanks before it
		lhs = h.ptr
		h.ptr = markdown_after_line(h, lex_find_either(h, lhs, '\n', '\r'))
		emit_gap(h, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.org, Org_Carry{block = block})
		h.stream_depth = false
	}
}
