// Ported from pierre/packages/highlights/src/langs/ini.wat (Apache-2.0)
#+private
package highlights

// The OR with 0x20 maps only letters onto letters; the mask drops bytes past `rhs`.
ini_is_boolean :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	n := rhs - lhs
	if n - 2 > 3 {
		return false
	}
	w := (load64(h, lhs) | 0x2020202020202020) & ((u64(1) << (u64(n << 3) & 63)) - 1)
	return w == pack64("true") || w == pack64("false") || w == pack64("yes") || w == pack64("no") ||
		w == pack64("on") || w == pack64("off")
}

// At most one dot, so versions and addresses stay text.
ini_is_number :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	lhs := lhs
	dot, digit: bool
	c := byte_at(h, lhs)
	lhs += u32(in_set(c, {'+', '-'}))
	for lhs < rhs {
		c = byte_at(h, lhs)
		lhs += 1
		if is_digit(c) {
			digit = true
			if lhs < rhs {
				continue
			}
			return true
		}
		if c != '.' || dot {
			break
		}
		if !digit {
			break
		}
		dot = true
		digit = false
	}
	return false
}

// The first line break, a stop byte of set `stops` (1 `=:`, 2 blanks, 3 `]"`), or `h.end`.
ini_find :: proc(h: ^Lexer, p, stops: u32) -> u32 {
	p := p
	for p < h.end {
		c := byte_at(h, p)
		if in_set(c, {'\n', '\r'}) {
			break
		}
		if stops == 1 {
			if in_set(c, {':', '='}) {
				break
			}
		}
		if stops == 2 {
			if in_set(c, {'\t', ' '}) {
				break
			}
		}
		if stops == 3 {
			if in_set(c, {'"', ']'}) {
				break
			}
		}
		p += 1
	}
	return p
}

ini_trim :: proc(h: ^Lexer, lhs, p: u32) -> u32 {
	p := p
	for p > lhs {
		c := byte_at(h, p - 1)
		if !in_set(c, {'\t', ' '}) {
			break
		}
		p -= 1
	}
	return p
}

// Returns 1 when an odd run of backslashes continues the value on the next line.
ini_value :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	scan_to_line_end(h)
	rhs := ini_trim(h, lhs, h.ptr)
	p := rhs
	for p > lhs {
		if byte_at(h, p - 1) != '\\' {
			break
		}
		p -= 1
	}
	slashes := rhs - p
	h.ptr = lhs
	c := byte_at(h, lhs)
	if ini_is_boolean(h, lhs, rhs) {
		h.ptr = rhs
		emit(h, TOKEN_BOOLEAN, lhs, rhs)
	}
	if ini_is_number(h, lhs, rhs) {
		h.ptr = rhs
		emit(h, TOKEN_NUMBER, lhs, rhs)
	}
	if c == '\'' && h.ptr == lhs {
		lex_string(h, '\'', false, TOKEN_STRING)
	}
	for h.ptr < rhs {
		p = h.ptr
		for p < rhs {
			if byte_at(h, p) == '"' {
				break
			}
			p += 1
		}
		emit(h, TOKEN_NONE, h.ptr, p)
		h.ptr = p
		if p >= rhs {
			break
		}
		lex_string(h, '"', false, TOKEN_STRING)
	}
	return (slashes & 1) != 0
}

// Lex a section header after its `[` up to `]` or the line end. Returns
// 3 when a `\` line break left a string open at the chunk end, else 2.
ini_header :: proc(h: ^Lexer) -> u32 {
	for h.ptr < h.end {
		lhs := h.ptr
		c := byte_at(h, lhs)
		if in_set(c, {'\n', '\r'}) {
			break
		}
		if c == ']' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			break
		}
		if c == '"' {
			lex_string(h, '"', false, TOKEN_STRING)
			if h.stream_mode == 2 {
				return 3
			}
			continue
		}
		h.ptr = ini_find(h, lhs + 1, 3)
		emit(h, TOKEN_TYPE, lhs, h.ptr)
	}
	return 2
}

// Saved when a chunk ends and loaded when the next one starts.
Ini_Carry :: struct #packed {
	line: u32,
	cont: bool,
}

// Saved when the main loop stops inside a long line.
Ini_Locals :: struct #packed {
	line: u32,
	cont, stream_root: bool,
}

// `line`: 0 at a line start, 1 in a value, 2 after a section header, 3 in
// a section header string that continues in the next chunk.
hl_ini :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_INI)
	c, line: u32
	cont, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Ini_Locals)^
		line = saved.line
		cont = saved.cont
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.ini
			line = saved.line
			cont = saved.cont
		}
		if line == 3 {
			line = ini_header(h)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Ini_Locals)^ = {line = line, cont = cont, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		p: u32
		if lex_gap_has_break(h, gap, h.ptr) {
			line = u32(cont)
			// a blank line ends a `\` continuation, as a line-fed stream sees it
			if cont {
				p = gap
				for {
					c = byte_at(h, p)
					p += 1
					if in_set(c, {'\n', '\r'}) {
						break
					}
				}
				if c == '\r' && byte_in_range(h, p) == '\n' {
					p += 1
				}
				if lex_gap_has_break(h, p, h.ptr) {
					line = 0
				}
			}
			cont = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c = byte_at(h, lhs)
		if line == 1 {
			cont = ini_value(h)
			continue
		}
		if line != 0 {
			if in_set(c, {'#', ';'}) {
				lex_line_comment(h, 1, TOKEN_COMMENT)
			} else {
				scan_to_line_end(h)
				emit(h, TOKEN_NONE, lhs, h.ptr)
			}
			continue
		}
		if in_set(c, {'!', '#', ';'}) {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '[' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			line = ini_header(h)
			continue
		}
		// Without `=` or `:`, a key ends at a blank, as in properties `key value`.
		p = ini_find(h, lhs, 1)
		c = byte_in_range(h, p)
		if p < h.end && in_set(c, {':', '='}) {
			h.ptr = p
			p = ini_trim(h, lhs, p)
			emit(h, TOKEN_PROPERTY, lhs, p)
			emit_gap(h, p, h.ptr)
			lhs = h.ptr
			h.ptr = lhs + 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
		} else {
			h.ptr = ini_find(h, lhs + 1, 2)
			emit(h, TOKEN_PROPERTY, lhs, h.ptr)
		}
		line = 1
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.ini, Ini_Carry{line = line, cont = cont})
		h.stream_depth = false
	}
}
