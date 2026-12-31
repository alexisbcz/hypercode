// Ported from pierre/packages/highlights/src/langs/beancount.wat (Apache-2.0)
#+private
package highlights

// Whether a `YYYY-MM-DD` or `YYYY/MM/DD` date starts at `p`.
beancount_is_date :: proc(h: ^Lexer, p: u32) -> bool {
	i: u32
	if p + 10 > h.end {
		return false
	}
	no: {
		for {
			c := byte_at(h, p + i)
			if i == 4 || i == 7 {
				if c != '-' && c != '/' {
					break no
				}
			} else if !is_digit(c) {
				break no
			}
			i += 1
			if i >= 10 {
				break
			}
		}
		return !is_ident_continue(byte_in_range(h, p + 10))
	}
	return false
}

// Whether the word at `p` starts its line or follows the line's date, where
// directives and transaction or posting flags stand.
beancount_lead :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	c: u32
	for p > h.src_base {
		c = byte_at(h, p - 1)
		if !in_set(c, {'\t', ' '}) {
			break
		}
		p -= 1
	}
	return p <= h.src_base || in_set(c, {'\n', '\r'}) || p >= h.src_base + 10 && beancount_is_date(h, p - 10)
}

// Saved when the main loop stops inside a long line.
Beancount_Locals :: struct #packed {
	stream_root: bool,
}

// Beancount ledgers: dated directives (`2024-01-31 open Assets:Cash USD`),
// transactions with flags, payee and narration strings, and indented
// postings, undated `option`/`plugin`/`include`/`pushtag` lines, `;`
// comments, and org-mode `*` headings. Classified by shape, without
// keyword tables: a lowercase word at the line start or after a date is a
// directive, one before `:` is a metadata key, a capitalized word with `:`
// is an account, and other capitalized words are currencies.
hl_beancount :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BEANCOUNT)
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Beancount_Locals)^
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Beancount_Locals)^ = {stream_root = stream_root}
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
		hl := TOKEN_NONE
		emit_block: {
			if c == ';' {
				scan_to_line_end(h)
				hl = TOKEN_COMMENT
				break emit_block
			}
			if c == '"' {
				h.ptr = lhs
				lex_string(h, '"', true, TOKEN_STRING)
				continue
			}
			// an org-mode heading at the line start
			if c == '*' && (lhs == h.src_base || byte_at(h, lhs - 1) - 10 <= 3) {
				scan_to_line_end(h)
				hl = TOKEN_TITLE
				break emit_block
			}
			if is_digit(c) || (c == '-' || c == '+') && is_digit(byte_in_range(h, h.ptr)) {
				hl = TOKEN_NUMBER
				if beancount_is_date(h, lhs) {
					h.ptr = lhs + 10
					break emit_block
				}
				// digits with `,` thousands separators and a `.` fraction
				for {
					c = byte_in_range(h, h.ptr)
					if c == ',' || c == '.' {
						if !is_digit(byte_in_range(h, h.ptr + 1)) {
							break
						}
						c = '0'
					}
					if !is_digit(c) {
						break
					}
					h.ptr += 1
				}
				break emit_block
			}
			if is_upper(c) {
				// currencies may hold `'._-`; accounts are `:` paths
				hl = TOKEN_TYPE
				for {
					scan_ident_run(h, ':')
					c = byte_in_range(h, h.ptr)
					if !in_set(c, {'\'', '-', '.'}) {
						break
					}
					if !is_ident_continue(byte_in_range(h, h.ptr + 1)) {
						break
					}
					h.ptr += 2
				}
				if scan_find_special(h, lhs, h.ptr, ':', false, false) < h.ptr {
					hl = TOKEN_VARIABLE
				}
				p := h.ptr - lhs
				if p == 4 && match_at(h, lhs, "TRUE") ||
					p == 5 && match_at(h, lhs, "FALS") && byte_at(h, lhs + 4) == 'E' {
					hl = TOKEN_BOOLEAN
				}
				if p == 4 && match_at(h, lhs, "NULL") {
					hl = TOKEN_CONSTANT_BUILTIN
				}
				break emit_block
			}
			if is_lower(c) {
				scan_ident_run(h, '-')
				if byte_in_range(h, h.ptr) == ':' {
					emit(h, TOKEN_PROPERTY, lhs, h.ptr)
					lhs = h.ptr
					h.ptr = lhs + 1
					hl = TOKEN_PUNCTUATION_DELIMITER
					break emit_block
				}
				if beancount_lead(h, lhs) {
					hl = TOKEN_KEYWORD
				}
				break emit_block
			}
			// flags, tags, links, prices, costs, and arithmetic
			if (c == '*' || c == '!') && beancount_lead(h, lhs) {
				hl = TOKEN_KEYWORD
				break emit_block
			}
			if c == '#' || c == '^' {
				scan_ident_run(h, '-')
				hl = TOKEN_LABEL if c == '#' else TOKEN_STRING_SPECIAL
				break emit_block
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				hl = TOKEN_PUNCTUATION_BRACKET
				break emit_block
			}
			if c == ',' {
				hl = TOKEN_PUNCTUATION_DELIMITER
				break emit_block
			}
			if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
				hl = TOKEN_OPERATOR
				break emit_block
			}
			if c == '@' {
				h.ptr += u32(byte_in_range(h, h.ptr) == '@')
				hl = TOKEN_OPERATOR
				break emit_block
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}
