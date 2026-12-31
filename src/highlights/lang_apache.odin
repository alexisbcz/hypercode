// Ported from pierre/packages/highlights/src/langs/apache.wat (Apache-2.0)
#+private
package highlights

// A one-digit back reference cannot run into another digit, so `%20` stays text.
apache_text :: proc(h: ^Lexer, rhs: u32) {
	seg := h.ptr
	for h.ptr < rhs {
		p := h.ptr
		c := byte_at(h, p)
		h.ptr = p + 1
		if c != '%' && c != '$' {
			continue
		}
		c = byte_at(h, h.ptr)
		if h.ptr < rhs && c == '{' {
			h.ptr = scan_find_special(h, h.ptr, rhs, '}', false, false)
			if h.ptr >= rhs {
				continue
			}
			h.ptr += 1
		} else {
			if h.ptr >= rhs || !is_digit(c) {
				continue
			}
			h.ptr += 1
			if h.ptr < rhs && is_digit(byte_at(h, h.ptr)) {
				continue
			}
		}
		emit(h, TOKEN_NONE, seg, p)
		emit(h, TOKEN_VARIABLE, p, h.ptr)
		seg = h.ptr
	}
	emit(h, TOKEN_NONE, seg, h.ptr)
}

// Saved when a chunk ends and loaded when the next one starts.
Apache_Carry :: struct #packed {
	line: u32,
}

// Saved when the main loop stops inside a long line.
Apache_Locals :: struct #packed {
	line: u32,
	stream_root: bool,
}

// `line`: 0 at a line start, 1 in arguments, 2 in a section tag.
hl_apache :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_APACHE)
	line: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Apache_Locals)^
		line = saved.line
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.apache
			line = saved.line
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Apache_Locals)^ = {line = line, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		c: u32
		p: u32
		// a `\` before a break joins lines; a blank line ends the join
		if lex_gap_has_break(h, gap, h.ptr) {
			p = gap
			if gap > h.src_base && byte_at(h, gap - 1) == '\\' {
				c = byte_at(h, gap)
				if is_newline(c) {
					p = gap + 1
					if c == '\r' && byte_in_range(h, p) == '\n' {
						p += 1
					}
				}
			}
			if lex_gap_has_break(h, p, h.ptr) {
				line = 0
			}
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c = byte_at(h, lhs)
		h.ptr = lhs + 1
		if line == 0 {
			line = 1
			if c == '#' {
				h.ptr = lhs
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			if c == '<' {
				h.ptr += u32(byte_in_range(h, h.ptr) == '/')
				emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
				lhs = h.ptr
				scan_ident_run(h, 0)
				emit(h, TOKEN_TAG, lhs, h.ptr)
				line = 2
				continue
			}
			if is_ident_start(c) && c != '$' {
				scan_ident_run(h, 0)
				emit(h, TOKEN_KEYWORD_IMPORT if h.ptr - lhs >= 7 &&
					((load64(h, lhs) |
						0x20202020202020) & 0xffffffffffffff) == pack64("include") else TOKEN_KEYWORD, lhs, h.ptr)
				continue
			}
		}
		if line == 2 && c == '>' {
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			line = 1
			continue
		}
		if c == '"' || c == '\'' {
			h.ptr = lhs
			lex_string(h, c, false, TOKEN_STRING)
			continue
		}
		p = byte_in_range(h, h.ptr)
		if c == '\\' && (h.ptr >= h.end || is_newline(p)) {
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		if c == '[' {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			for {
				lhs = h.ptr
				c = byte_in_range(h, lhs)
				if c <= ' ' {
					break
				}
				h.ptr = lhs + 1
				if c == ']' {
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					break
				}
				if c == ',' || c == '=' {
					emit(h, TOKEN_PUNCTUATION_DELIMITER if c == ',' else TOKEN_OPERATOR, lhs, h.ptr)
					continue
				}
				for {
					p = byte_in_range(h, h.ptr)
					if p <= ' ' {
						break
					}
					if in_set(p, {',', '=', ']'}) {
						break
					}
					h.ptr += 1
				}
				emit(h,
					TOKEN_NUMBER if ini_is_number(h, lhs, h.ptr) else (TOKEN_NONE if byte_in_range(h, lhs - 1) == '=' else TOKEN_CONSTANT),
					lhs, h.ptr)
			}
			continue
		}
		for h.ptr < h.end {
			p = byte_at(h, h.ptr)
			if p <= ' ' {
				break
			}
			if line == 2 && p == '>' {
				break
			}
			h.ptr += 1
		}
		// a `\` at the line end joins lines; it is not part of the argument
		p = byte_in_range(h, h.ptr)
		if byte_at(h, h.ptr - 1) == '\\' && (h.ptr >= h.end || is_newline(p)) {
			h.ptr -= 1
		}
		if c == '!' && h.ptr > lhs + 1 {
			if byte_at(h, lhs + 1) == '^' {
				emit(h, TOKEN_OPERATOR, lhs, lhs + 1)
				lhs += 1
				c = '^'
			}
		}
		if c == '^' || h.ptr - lhs > 1 && byte_at(h, h.ptr - 1) == '$' {
			emit(h, TOKEN_STRING_REGEX, lhs, h.ptr)
			continue
		}
		if ini_is_number(h, lhs, h.ptr) {
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if ini_is_boolean(h, lhs, h.ptr) {
			emit(h, TOKEN_BOOLEAN, lhs, h.ptr)
			continue
		}
		p = h.ptr
		h.ptr = lhs
		apache_text(h, p)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.apache, Apache_Carry{line = line})
		h.stream_depth = false
	}
}
