// Ported from pierre/packages/highlights/src/langs/po.wat (Apache-2.0)
#+private
package highlights

// Whether `c` is a set bit of `mask`, counted from `base`.
po_in_mask :: proc(c, base: u32, mask: u64) -> u32 {
	c := c
	c -= base
	return u32(c < '@') & u32((mask >> (u64(c) & 63)) & 1)
}

// printf, Python `%(name)s`, Qt `%1`, and brace `{name}` placeholders.
po_placeholder_end :: proc(h: ^Lexer, p, stop: u32) -> u32 {
	c: u32
	other: bool
	q := p + 1
	if byte_at(h, p) == '{' {
		for q < stop {
			c = byte_at(h, q)
			if !is_ident_continue(c) && c != '.' {
				break
			}
			q += 1
		}
		if q < stop && byte_at(h, q) == '}' {
			return q + 1
		}
		return p
	}
	if q >= stop {
		return p
	}
	c = byte_at(h, q)
	if c == '%' {
		return q + 1
	}
	if c == '(' {
		q = scan_find_special(h, q, stop, ')', false, true)
		if q >= stop || byte_at(h, q) != ')' {
			return p
		}
		q += 1
		other = true
	}
	flags := q
	for q < stop {
		c = byte_at(h, q)
		if po_in_mask(c, 32, 0x3ff6c98) == 0 {
			break
		}
		other = other || !is_digit(c)
		q += 1
	}
	limit := q + 2
	digits := q
	for q < stop {
		c = byte_at(h, q)
		if po_in_mask(c, 64, 0x129c2fa010000e2) != 0 {
			return q + 1
		}
		if po_in_mask(c, 64, 0x412150000001000) == 0 {
			break
		}
		q += 1
		if q > limit {
			break
		}
	}
	return digits if !other && digits > flags else p
}

// po strings never span lines.
po_string :: proc(h: ^Lexer) {
	seg := h.ptr
	h.ptr += 1
	for {
		stop := scan_find_special(h, h.ptr, h.end, '"', true, true)
		save := h.end
		h.end = stop
		for {
			p := lex_find_either(h, h.ptr, '%', '{')
			if p >= stop {
				break
			}
			q := po_placeholder_end(h, p, stop)
			if q > p {
				emit(h, TOKEN_STRING, seg, p)
				emit(h, TOKEN_STRING_SPECIAL, p, q)
				seg = q
			} else {
				q = p + 1 + u32(match_at(h, p, "{{"))
			}
			h.ptr = q
		}
		h.end = save
		h.ptr = stop
		if stop >= h.end {
			break
		}
		c := byte_at(h, stop)
		if c == '"' {
			h.ptr = stop + 1
			break
		}
		if c != '\\' {
			break
		}
		c = byte_in_range(h, stop + 1)
		if is_newline(c) {
			h.ptr = stop + 1
			continue
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		e := lex_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
}

// Saved when the main loop stops inside a long line.
Po_Locals :: struct #packed {
	stream_root: bool,
}

hl_po :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PO)
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Po_Locals)^
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Po_Locals)^ = {stream_root = stream_root}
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
		n: u32
		if c == '#' {
			c = byte_in_range(h, lhs + 1)
			if c == ',' {
				h.ptr = lhs + 2
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				lhs = h.ptr
				scan_to_line_end(h)
				n = h.ptr
				h.ptr = lhs
				for h.ptr < n {
					p := scan_find_special(h, h.ptr, n, ',', false, false)
					emit(h, TOKEN_TYPE, h.ptr, p)
					h.ptr = p
					if p >= n {
						break
					}
					h.ptr = p + 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
				}
				continue
			}
			lex_line_comment(h, 1, TOKEN_COMMENT_DOC if c == '.' else TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			po_string(h)
			continue
		}
		h.ptr = lhs + 1
		if is_digit(c) {
			h.ptr = lhs
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) {
			scan_ident_run(h, 0)
			n = h.ptr - lhs
			w := load64(h, lhs)
			emit(h, TOKEN_KEYWORD if n == 5 && (w & 0xffffffffff) == pack64("msgid") ||
				n == 6 && (w & 0xffffffffffff) == pack64("msgstr") ||
				n == 7 && (w & 0xffffffffffffff) == pack64("msgctxt") ||
				n == 12 && w == pack64("msgid_pl") && match_at(h, lhs + 8, "ural") else TOKEN_NONE, lhs, h.ptr)
			continue
		}
		emit(h, TOKEN_PUNCTUATION_BRACKET if c == '[' || c == ']' else TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}
