// Ported from pierre/packages/highlights/src/langs/asciidoc.wat (Apache-2.0)
#+private
package highlights

adoc_is_admonition :: proc(h: ^Lexer, p, stop: u32) -> bool {
	n := stop - p
	w := load64(h, p)
	return n == 3 && (u32(w) & 0xffffff) == pack32("TIP") || n == 4 && u32(w) == pack32("NOTE") ||
		n == 7 && ((w & 0xffffffffffffff) == pack64("WARNING") || (w & 0xffffffffffffff) == pack64("CAUTION")) ||
		n == 9 && w == pack64("IMPORTAN")
}

// Saved when a chunk ends and loaded when the next one starts.
Asciidoc_Carry :: struct #packed {
	delim, para: u32,
}

// Saved when the main loop stops inside a long line.
Asciidoc_Locals :: struct #packed {
	delim, para, line_end, br: u32,
	mid, stream_root: bool,
}

// `delim`: the byte and, from bit 8, the length of the delimiter line that
// closes an open block. `para`: 0 after a blank line, 1 in a paragraph, 2 in a
// literal (indented) paragraph.
hl_asciidoc :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ASCIIDOC)
	delim, para: u32
	mid: bool
	line_end, br: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Asciidoc_Locals)^
		delim = saved.delim
		para = saved.para
		mid = saved.mid
		line_end = saved.line_end
		br = saved.br
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.asciidoc
			delim = saved.delim
			para = saved.para
		}
		mid = false
		line_end = 0
		br = 0
	}
	next: for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Asciidoc_Locals)^ = {delim = delim, para = para, mid = mid, line_end = line_end, br = br,
				stream_root = stream_root}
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
				para = 0
			}
			mid = false
			continue
		}
		c2: u32
		rhs: u32
		p: u32
		q: u32
		n: u32
		if !mid {
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			p = h.ptr
			line_end = lex_find_either(h, p, '\n', '\r')
			// a blank line keeps `mid` 0 for its line break
			if p >= line_end {
				continue
			}
			mid = true
			h.rst_no_close = 0
			c = byte_at(h, p)
			c2 = byte_in_range(h, p + 1)
			rhs = rst_trim_end(h, p, line_end)
			n = rhs - p
			q = rst_is_rule(h, p, rhs)
			if delim != 0 {
				if p == lhs && q == 1 && delim == (c | (n << 8)) {
					delim = 0
					h.ptr = rhs
					emit(h, TOKEN_PUNCTUATION_MARKUP, p, h.ptr)
				} else {
					h.ptr = line_end
					emit(h, TOKEN_COMMENT if (delim & 255) == '/' else TOKEN_TEXT_LITERAL, p, h.ptr)
				}
				continue
			}
			marker: {
				if para == 0 {
					para = u32(p > lhs) + 1
					if para == 2 {
						break marker
					}
				}
				if para == 2 {
					h.ptr = line_end
					emit(h, TOKEN_TEXT_LITERAL, p, h.ptr)
					continue
				}
				if c == '`' && n >= 4 && match_at(h, p, "```") && byte_at(h, p + 3) != '`' {
					delim = 0x360
					h.ptr = p + 3
					emit(h, TOKEN_PUNCTUATION_MARKUP, p, h.ptr)
					q = lex_skip_space_at(h, h.ptr)
					emit_gap(h, h.ptr, q)
					h.ptr = rhs
					emit(h, TOKEN_LABEL, q, h.ptr)
					continue
				}
				if q == 1 || n == 2 && match_at(h, p, "--") || n == 1 && c == '+' || n >= 4 && match_at(h, p, "|===") {
					if q == 1 && (n >= 4 && in_set(c, {'+', '-', '.', '/'}) || c == '`') {
						delim = c | (n << 8)
					}
					h.ptr = rhs
					emit(h, TOKEN_PUNCTUATION_MARKUP, p, h.ptr)
					continue
				}
				if c == '=' {
					q = p
					for {
						q += 1
						if q >= line_end {
							break
						}
						if byte_at(h, q) != '=' {
							break
						}
					}
					if q - p <= 6 && q < line_end && is_space(byte_at(h, q)) {
						h.ptr = rhs
						emit(h, TOKEN_TITLE, p, h.ptr)
						continue
					}
				}
				if c == '/' && c2 == '/' {
					h.ptr = line_end
					emit(h, TOKEN_COMMENT, p, h.ptr)
					continue
				}
				if c == ':' && !is_space(c2) {
					q = scan_find_special(h, p + 2, line_end, ':', false, false)
					if q < line_end && scan_find_special(h, p, q, ' ', false, false) == q && (q + 1 >= line_end ||
						is_space(byte_at(h, q + 1))) {
						h.ptr = q + 1
						emit(h, TOKEN_PROPERTY, p, h.ptr)
						continue
					}
				}
				if c == '[' && byte_at(h, rhs - 1) == ']' {
					q = rhs - 1
					h.ptr = rhs
					emit(h, TOKEN_PUNCTUATION_BRACKET, p, p + 1)
					emit(h, TOKEN_ATTRIBUTE, p + 1, q)
					emit(h, TOKEN_PUNCTUATION_BRACKET, q, rhs)
					continue
				}
				if c == '.' && !is_space(c2) && c2 != '.' {
					h.ptr = rhs
					emit(h, TOKEN_LABEL, p, h.ptr)
					continue
				}
			}
			q = p
			if in_set(c, {'*', '-', '.'}) {
				for {
					q += 1
					if q >= line_end {
						break
					}
					if byte_at(h, q) != c {
						break
					}
				}
			}
			if rst_is_alnum(c) {
				q = p
				for {
					q += 1
					if q >= line_end {
						break
					}
					if !is_digit(byte_at(h, q)) {
						break
					}
				}
				q = q + 1 if byte_in_range(h, q) == '.' && (is_digit(c) || q == p + 1) else p
			}
			if c == '<' && is_digit(c2) {
				q = scan_find_special(h, p, line_end, '>', false, false)
				q = q + 1 if q < line_end else p
			}
			if q > p && q < line_end && is_space(byte_at(h, q)) {
				para = 1
				h.ptr = q
				emit(h, TOKEN_PUNCTUATION_LIST_MARKER, p, h.ptr)
				continue
			}
			if para == 2 {
				h.ptr = line_end
				emit(h, TOKEN_TEXT_LITERAL, p, h.ptr)
				continue
			}
			h.ptr = p
			scan_ident_run(h, '-')
			if byte_in_range(h, h.ptr) == ':' && adoc_is_admonition(h, p, h.ptr) {
				h.ptr += 1
				emit(h, TOKEN_KEYWORD, p, h.ptr)
				continue
			}
			h.ptr = p
			q = p
			for {
				q = scan_find_special(h, q, line_end, ':', false, false)
				if q >= line_end {
					break
				}
				n = q
				for {
					n += 1
					if n >= line_end {
						break
					}
					if byte_at(h, n) != ':' {
						break
					}
				}
				if q > p && n - q >= 2 && (n >= line_end || is_space(byte_at(h, n))) {
					emit(h, TOKEN_PROPERTY, p, q)
					h.ptr = n
					emit(h, TOKEN_PUNCTUATION_SPECIAL, q, h.ptr)
					continue next
				}
				q = n
			}
			lhs = p
		}
		c2 = byte_in_range(h, lhs + 1)
		if is_space(c) {
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			continue
		}
		if c == '\\' && lhs + 1 < line_end && c2 - 33 <= 93 && !rst_is_alnum(c2) {
			h.ptr = lhs + 2
			emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
			continue
		}
		// doubled markers pair anywhere; single ones only after a blank or punctuation
		// and before a letter or digit
		if in_set(c, {'#', '*', '_', '`'}) {
			n = u32(c2 == c) + 1
			h.ptr = lhs + n
			if !is_space(byte_in_range(h, h.ptr)) && (n != 1 || lhs <= h.src_base ||
				!rst_is_alnum(byte_at(h, lhs - 1))) {
				q = rst_close_end(h, h.ptr + 1, line_end, c, n, n == 1)
				if q != 0 {
					h.ptr = q
					emit(h,
						TOKEN_EMPHASIS_STRONG if c == '*' else (TOKEN_EMPHASIS if c == '_' else (TOKEN_TEXT_LITERAL if c == '`' else TOKEN_STRING_SPECIAL)),
						lhs, h.ptr)
					continue
				}
			}
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		if c == '{' && is_ident_continue(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '-')
			if byte_in_range(h, h.ptr) == '}' {
				h.ptr += 1
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
				continue
			}
			h.ptr = lhs + 1
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		if c == '<' && c2 == '<' {
			q = rst_close_end(h, lhs + 3, line_end, '>', 2, false)
			h.ptr = q if q != 0 else lhs + 2
			emit(h, TOKEN_LINK_TEXT if q != 0 else TOKEN_NONE, lhs, h.ptr)
			continue
		}
		if c == '|' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, h.ptr)
			continue
		}
		q = rst_plain_end(h, lhs + 1, line_end, '#', '{', '<')
		if byte_in_range(h, q) == ':' {
			rhs = q
			c = rst_word_start(h, lhs, rhs)
			p = rhs + 1
			n = 0
			if c < rhs {
				if match_at(h, p, "//") {
					q = scan_find_special(h, p, line_end, ' ', false, false)
					emit(h, TOKEN_NONE, lhs, c)
					h.ptr = scan_find_special(h, p, q, '[', false, false)
					emit(h, TOKEN_LINK_URI, c, h.ptr)
					n = 1
				} else {
					p += u32(byte_in_range(h, p) == ':')
					// `br`: first `[` or blank after an earlier `name:` on this line
					if p > br {
						br = scan_find3(h, p, '[', ' ', '\n')
						if br > line_end {
							br = line_end
						}
					}
					q = br
					if q < line_end && byte_at(h, q) == '[' {
						emit(h, TOKEN_NONE, lhs, c)
						emit(h, TOKEN_FUNCTION, c, p)
						h.ptr = q
						emit(h, TOKEN_LINK_URI, p, h.ptr)
						n = 1
					}
				}
			}
			if n != 0 {
				if byte_in_range(h, h.ptr) == '[' {
					q = scan_find_special(h, h.ptr, line_end, ']', false, false)
					if q < line_end {
						p = h.ptr
						h.ptr = q + 1
						emit(h, TOKEN_PUNCTUATION_BRACKET, p, p + 1)
						emit(h, TOKEN_STRING, p + 1, q)
						emit(h, TOKEN_PUNCTUATION_BRACKET, q, h.ptr)
					}
				}
				continue
			}
			q = rhs
		}
		h.ptr = q
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.asciidoc, Asciidoc_Carry{delim = delim, para = para})
		h.stream_depth = false
	}
}
