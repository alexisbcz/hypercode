// Ported from pierre/packages/highlights/src/langs/rst.wat (Apache-2.0)
#+private
package highlights

Rst_State :: struct {
	// Bit (`c` & 15) * 2 + `n` - 1: `rst_close_end` found no closer for that marker on
	// this line. Callers reset it at each line start.
	rst_no_close: u32,
}

// Any byte of a non-ASCII code point counts, so `日本*語*` is no markup.
rst_is_alnum :: proc(c: u32) -> bool {
	return c >= 0x80 || in_set(c, LETTERS | DIGITS)
}

// End of the run of `n` `c` bytes that closes markup in [`p`,`stop`), after a
// non-blank byte and, with `tight`, before no letter or digit; 0 when none.
rst_close_end :: proc(h: ^Lexer, p, stop, c, n: u32, tight: bool) -> u32 {
	p := p
	bit := u32(1) << ((((c & 15) << 1) + (n - 1)) & 31)
	if (h.rst_no_close & bit) != 0 {
		return 0
	}
	for {
		p = scan_find_special(h, p, stop, c, false, false)
		if p >= stop {
			h.rst_no_close |= bit
			return 0
		}
		q := p + n
		if q <= stop && (n == 1 || byte_at(h, p + 1) == c) && !is_space(byte_at(h, p - 1)) && (!tight || q >= stop ||
			!rst_is_alnum(byte_at(h, q))) {
			return q
		}
		p += 1
	}
	return 0
}

rst_trim_end :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	stop := stop
	for stop > p {
		if !is_space(byte_at(h, stop - 1)) {
			break
		}
		stop -= 1
	}
	return stop
}

// 1 for a section adornment or transition, 2 for a simple table border.
rst_is_rule :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	gaps: bool
	c := byte_at(h, p)
	if stop - p < 3 || c - 33 > 93 || rst_is_alnum(c) {
		return 0
	}
	q := p + 1
	for q < stop {
		if byte_at(h, q) != c {
			if !is_space(byte_at(h, q)) || c != '=' && c != '-' {
				break
			}
			gaps = true
		}
		q += 1
	}
	return u32(gaps) + 1 if q == stop else 0
}

rst_link_suffix :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	n: u32
	for p + n < stop {
		if byte_at(h, p + n) != '_' {
			break
		}
		n += 1
		if n >= 2 {
			break
		}
	}
	return n
}

// One SIMD pass per 16 bytes keeps plain prose one token.
rst_plain_end :: proc(h: ^Lexer, p, stop, a, b, c: u32) -> u32 {
	p := p
	if p >= stop {
		return stop
	}
	va := splat(a)
	vb := splat(b)
	vc := splat(c)
	for {
		w := load128(h, p)
		mask := bitmask(vec_or(vec_or(vec_or(vec_eq(w, splat('*')), vec_eq(w, splat('`'))), vec_or(vec_eq(w, splat('|')), vec_eq(w, splat('\\')))),
			vec_or(vec_or(vec_eq(w, splat(':')), vec_eq(w, splat('_'))), vec_or(vec_eq(w, va), vec_or(vec_eq(w, vb), vec_eq(w, vc))))))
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

rst_word_start :: proc(h: ^Lexer, lhs, p: u32) -> u32 {
	p := p
	for p > lhs {
		c := byte_at(h, p - 1)
		if (!is_ident_continue(c) || c == '$') && c != '-' {
			break
		}
		p -= 1
	}
	return p
}

// Saved when a chunk ends and loaded when the next one starts.
Rst_Carry :: struct #packed {
	prev, block, indent: u32,
}

// Saved when the main loop stops inside a long line.
Rst_Locals :: struct #packed {
	prev, block, indent, line_end, line_indent, br, role_end: u32,
	mid, stream_root: bool,
}

// A line-fed lexer cannot see the next line, so only a title after an
// overline is a title. `prev`: 0 after a blank line, 1 after text, 2 after an
// opening overline. `block`: 1 a comment, 2 a literal block, 3 `::` waiting for
// one, 4 after a code directive; `indent`: the indentation it must exceed.
hl_rst :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_RST)
	prev, block, indent: u32
	mid: bool
	line_end, line_indent, br, role_end: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Rst_Locals)^
		prev = saved.prev
		block = saved.block
		indent = saved.indent
		mid = saved.mid
		line_end = saved.line_end
		line_indent = saved.line_indent
		br = saved.br
		role_end = saved.role_end
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.rst
			prev = saved.prev
			block = saved.block
			indent = saved.indent
		}
		mid = false
		line_end = 0
		line_indent = 0
		br = 0
		role_end = 0
	}
	next: for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Rst_Locals)^ = {prev = prev, block = block, indent = indent, mid = mid, line_end = line_end,
				line_indent = line_indent, br = br, role_end = role_end, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		if in_set(c, {'\n', '\r'}) {
			h.ptr = lhs + 1
			if c == '\r' && byte_in_range(h, h.ptr) == '\n' {
				h.ptr += 1
			}
			emit_gap(h, lhs, h.ptr)
			if !mid {
				prev = 0
			}
			mid = false
			continue
		}
		c2: u32
		rhs: u32
		p: u32
		q: u32
		if !mid {
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			line_indent = h.ptr - lhs
			lhs = h.ptr
			line_end = lex_find_either(h, lhs, '\n', '\r')
			// a blank line keeps `mid` 0 for its line break
			if lhs >= line_end {
				continue
			}
			mid = true
			h.rst_no_close = 0
			c = byte_at(h, lhs)
			c2 = byte_in_range(h, lhs + 1)
			rhs = rst_trim_end(h, lhs, line_end)
			if block != 0 {
				if line_indent > indent {
					if block <= 2 || block == 3 || c != ':' {
						block = 1 if block == 1 else 2
						prev = 1
						h.ptr = line_end
						emit(h, TOKEN_COMMENT if block == 1 else TOKEN_TEXT_LITERAL, lhs, h.ptr)
						continue
					}
				} else {
					block = 0
				}
			}
			q = rst_is_rule(h, lhs, rhs)
			if q != 0 {
				prev = 2 if q == 1 && prev != 1 else 1
				h.ptr = rhs
				emit(h, TOKEN_TITLE if q == 1 else TOKEN_PUNCTUATION_MARKUP, lhs, h.ptr)
				continue
			}
			if prev == 2 {
				prev = 1
				h.ptr = rhs
				emit(h, TOKEN_TITLE, lhs, h.ptr)
				continue
			}
			prev = 1
			if c == '.' && c2 == '.' && (lhs + 2 >= line_end || is_space(byte_at(h, lhs + 2))) {
				p = lex_skip_space_at(h, lhs + 2)
				c2 = byte_in_range(h, p)
				rhs = 0
				q = 0
				if c2 == '_' {
					q = p
					for {
						q = scan_find_special(h, q + 1, line_end, ':', false, false)
						if q >= line_end {
							break
						}
						if q + 1 >= line_end || is_space(byte_at(h, q + 1)) {
							break
						}
					}
					if q < line_end {
						q += 1
						rhs = TOKEN_LINK_TEXT
					} else {
						q = 0
					}
				}
				if c2 == '[' {
					q = scan_find_special(h, p, line_end, ']', false, false)
					q = q + 1 if q < line_end else 0
					rhs = TOKEN_LABEL
				}
				if c2 == '|' {
					q = rst_close_end(h, p + 2, line_end, '|', 1, true)
					rhs = TOKEN_VARIABLE_SPECIAL
				}
				h.ptr = p
				if q != 0 {
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, lhs + 2)
					emit_gap(h, lhs + 2, p)
					h.ptr = q
					emit(h, rhs, p, h.ptr)
					p = lex_skip_space_at(h, h.ptr)
					emit_gap(h, h.ptr, p)
					h.ptr = p
					if rhs == TOKEN_LINK_TEXT {
						h.ptr = rst_trim_end(h, p, line_end)
						emit(h, TOKEN_LINK_URI, p, h.ptr)
						continue
					}
					c2 = byte_in_range(h, p)
				} else {
					rhs = 0
				}
				q = 0
				if c2 >= 0x80 || is_letter(c2) || c2 == '_' {
					for {
						scan_ident_run(h, '-')
						if byte_in_range(h, h.ptr) != ':' {
							break
						}
						c2 = byte_in_range(h, h.ptr + 1)
						if c2 == ':' {
							q = h.ptr
							break
						}
						if !rst_is_alnum(c2) {
							break
						}
						h.ptr += 1
					}
				}
				if q != 0 {
					if rhs == 0 {
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, lhs + 2)
						emit_gap(h, lhs + 2, p)
					}
					emit(h, TOKEN_KEYWORD, p, q)
					h.ptr = q + 2
					emit(h, TOKEN_PUNCTUATION_SPECIAL, q, h.ptr)
					c = q - p
					c2 = load32(h, p)
					if c >= 4 && c2 == pack32("code") || c == '\n' && match_at(h, p, "sourceco") ||
						c == 4 && c2 == pack32("math") || c == 3 && (c2 & 0xffffff) == pack32("raw") {
						block = 4
						indent = line_indent
					}
					continue
				}
				h.ptr = p
				if rhs != 0 {
					continue
				}
				block = 1
				indent = line_indent
				h.ptr = line_end
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				continue
			}
			if c == ':' && !is_space(c2) {
				q = scan_find_special(h, lhs + 2, line_end, ':', false, false)
				if q < line_end && (q + 1 >= line_end || is_space(byte_at(h, q + 1))) {
					h.ptr = q + 1
					emit(h, TOKEN_PROPERTY, lhs, h.ptr)
					continue
				}
			}
			p = lhs + 1
			if !in_set(c, {'*', '+', '-', '|'}) {
				p = lhs + u32(c == '(')
				q = p
				for p < line_end {
					if !is_digit(byte_at(h, p)) {
						break
					}
					p += 1
				}
				c2 = byte_in_range(h, p)
				if p == q && (c2 == '#' || rst_is_alnum(c2)) {
					p += 1
					c2 = byte_in_range(h, p)
				}
				p = p + 1 if p > q && (c2 == ')' || c2 == '.' && c != '(') else lhs
			}
			if p > lhs && (p >= line_end || is_space(byte_at(h, p))) {
				h.ptr = p
				emit(h, TOKEN_PUNCTUATION_MARKUP if c == '|' else TOKEN_PUNCTUATION_LIST_MARKER, lhs, h.ptr)
				continue
			}
			if c == '+' && (c2 == '-' || c2 == '=') {
				h.ptr = rhs
				emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, h.ptr)
				continue
			}
			if match_at(h, lhs, ">>>") && line_end >= lhs + 3 {
				h.ptr = line_end
				emit(h, TOKEN_TEXT_LITERAL, lhs, h.ptr)
				continue
			}
		}
		c2 = byte_in_range(h, lhs + 1)
		if is_space(c) {
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			continue
		}
		if c == ':' && c2 == ':' && lex_skip_space_at(h, lhs + 2) >= line_end {
			h.ptr = lhs + 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			if block == 0 {
				block = 3
				indent = line_indent
			}
			continue
		}
		if c == '\\' && lhs + 1 < line_end {
			h.ptr = utf8_span_end(h, lhs + 2, line_end)
			emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
			continue
		}
		// an inline markup start follows a blank or punctuation and comes before a
		// non-blank byte
		if !is_space(c2) && (lhs <= h.src_base || !rst_is_alnum(byte_at(h, lhs - 1))) {
			if c == '`' {
				if c2 == '`' {
					h.ptr = rst_close_end(h, lhs + 3, line_end, '`', 2, true)
					if h.ptr != 0 {
						emit(h, TOKEN_TEXT_LITERAL, lhs, h.ptr)
					} else {
						// an unclosed run stays text as a whole
						h.ptr = lhs + 2
						emit(h, TOKEN_NONE, lhs, h.ptr)
					}
					continue
				}
				q = rst_close_end(h, lhs + 2, line_end, '`', 1, true)
				if q != 0 {
					rhs = rst_link_suffix(h, q, line_end)
					h.ptr = q
					if rhs == 0 {
						emit(h, TOKEN_STRING, lhs, h.ptr)
						continue
					}
					p = lhs
					if byte_at(h, q - 2) == '>' {
						p = scan_find_special(h, lhs, q, '<', false, false)
						if p < q - 2 {
							emit(h, TOKEN_LINK_TEXT, lhs, p)
							emit(h, TOKEN_LINK_URI, p, q - 1)
							p = q - 1
						} else {
							p = lhs
						}
					}
					h.ptr = q + rhs
					emit(h, TOKEN_LINK_TEXT, p, h.ptr)
					continue
				}
			}
			if c == '*' {
				q = u32(c2 == '*') + 1
				h.ptr = lhs + q
				if !is_space(byte_in_range(h, h.ptr)) {
					p = rst_close_end(h, h.ptr + 1, line_end, '*', q, true)
					if p != 0 {
						h.ptr = p
						emit(h, TOKEN_EMPHASIS_STRONG if q == 2 else TOKEN_EMPHASIS, lhs, h.ptr)
						continue
					}
				}
				emit(h, TOKEN_NONE, lhs, h.ptr)
				continue
			}
			if c == '|' {
				p = rst_close_end(h, lhs + 2, line_end, '|', 1, true)
				if p != 0 {
					h.ptr = p + rst_link_suffix(h, p, line_end)
					emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
					continue
				}
			}
			if c == '[' {
				// `br`: first `]` or blank after an earlier `[` on this line
				if lhs >= br {
					br = scan_find3(h, lhs + 1, ']', ' ', '\n')
					if br > line_end {
						br = line_end
					}
				}
				p = br
				if p < line_end && byte_at(h, p) == ']' && byte_in_range(h, p + 1) == '_' {
					h.ptr = p + 2
					emit(h, TOKEN_LINK_TEXT, lhs, h.ptr)
					continue
				}
			}
		}
		// a colon before `role_end` lies in a `a:b:c` chain that has no role
		if c == ':' && rst_is_alnum(c2) && lhs >= role_end {
			h.ptr = lhs + 1
			for {
				scan_ident_run(h, '-')
				if byte_in_range(h, h.ptr) != ':' {
					break
				}
				h.ptr += 1
				c2 = byte_in_range(h, h.ptr)
				if c2 == '`' {
					emit(h, TOKEN_FUNCTION, lhs, h.ptr)
					continue next
				}
				if !rst_is_alnum(c2) {
					break
				}
			}
			role_end = h.ptr
		}
		q = rst_plain_end(h, lhs + 1, line_end, '[', '[', '[')
		c = byte_in_range(h, q)
		if c == ':' && match_at(h, q + 1, "//") {
			p = rst_word_start(h, lhs, q)
			if p < q {
				emit(h, TOKEN_NONE, lhs, p)
				h.ptr = scan_find_special(h, q, line_end, ' ', false, false)
				emit(h, TOKEN_LINK_URI, p, h.ptr)
				continue
			}
		}
		if c == '_' {
			p = rst_word_start(h, lhs, q)
			h.ptr = q
			scan_ident_run(h, '-')
			q = h.ptr
			rhs = q - 1
			if byte_at(h, rhs) == '_' {
				rhs -= u32(byte_at(h, rhs - 1) == '_')
				if rhs > p && rst_is_alnum(byte_at(h, p)) && rst_is_alnum(byte_at(h, rhs - 1)) {
					emit(h, TOKEN_NONE, lhs, p)
					emit(h, TOKEN_LINK_TEXT, p, q)
					continue
				}
			}
		}
		h.ptr = q
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.rst, Rst_Carry{prev = prev, block = block, indent = indent})
		h.stream_depth = false
	}
}
