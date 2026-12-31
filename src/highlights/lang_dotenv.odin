// Ported from pierre/packages/highlights/src/langs/dotenv.wat (Apache-2.0)
#+private
package highlights

// Shared with nginx. `miss` is the last failed `}` search (the previous return
// value): a `${` before it skips the search, so a line is scanned once.
env_dollar :: proc(h: ^Lexer, stop, hl, miss: u32) -> u32 {
	lhs := h.ptr
	h.ptr = lhs + 1
	if h.ptr < stop && byte_at(h, h.ptr) == '{' {
		h.ptr += 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		p := miss if h.ptr < miss else scan_find_special(h, h.ptr, stop, '}', false, true)
		if p < stop && byte_at(h, p) == '}' {
			emit(h, TOKEN_VARIABLE, h.ptr, p)
			h.ptr = p + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
		}
		return p
	}
	if h.ptr < stop {
		scan_ident_run(h, 0)
	}
	if h.ptr > stop {
		h.ptr = stop
	}
	emit(h, TOKEN_VARIABLE if h.ptr > lhs + 1 else hl, lhs, h.ptr)
	return miss
}

// Returns 1 after the closing quote, 0 at `h.end`. Shared with nginx.
env_quoted :: proc(h: ^Lexer, quote: u32, vars: bool, seg: u32) -> bool {
	seg := seg
	stop, miss: u32
	for {
		// Reuse the found stop until `h.ptr` passes it, so many `$` do not rescan.
		if stop <= h.ptr {
			stop = scan_find_special(h, h.ptr, h.end, quote, vars, false)
		}
		h.ptr = scan_find_special(h, h.ptr, stop, '$', false, false) if vars else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return true
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		if c == '\\' {
			e := lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
		} else {
			miss = env_dollar(h, stop, TOKEN_STRING, miss)
		}
		seg = h.ptr
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

// Saved when a chunk ends and loaded when the next one starts.
Dotenv_Carry :: struct #packed {
	line, open: u32,
}

// Saved when the main loop stops inside a long line.
Dotenv_Locals :: struct #packed {
	line, open, miss: u32,
	stream_root: bool,
}

// `line`: 0 at a line start, 1 after `=`, 2 after a value. `open`: the quote of
// a value still open at the chunk end.
hl_dotenv :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_DOTENV)
	line, open, miss: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Dotenv_Locals)^
		line = saved.line
		open = saved.open
		miss = saved.miss
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.dotenv
			line = saved.line
			open = saved.open
		}
		miss = 0
		if open != 0 {
			if env_quoted(h, open, open == 34, h.ptr) {
				open = 0
			}
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Dotenv_Locals)^ = {line = line, open = open, miss = miss, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			line = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		// a blank before `#` starts a comment
		if c == '#' && (line != 1 || gap < lhs) {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		p: u32
		if line == 0 {
			line = 2
			if lhs + 7 <= h.end && match_at(h, lhs, "export") && is_blank(byte_at(h, lhs + 6)) {
				h.ptr = lhs + 6
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				line = 0
				continue
			}
			if is_ident_start(c) && c != '$' {
				h.ptr = lhs + 1
				for {
					scan_ident_run(h, '.')
					if byte_in_range(h, h.ptr) != '-' {
						break
					}
					h.ptr += 1
				}
				emit(h, TOKEN_VARIABLE, lhs, h.ptr)
				p = lex_skip_space_at(h, h.ptr)
				if byte_in_range(h, p) == '=' {
					emit_gap(h, h.ptr, p)
					h.ptr = p + 1
					emit(h, TOKEN_OPERATOR, p, h.ptr)
					line = 1
				}
				continue
			}
		}
		if line == 1 && in_set(c, {'"', '\'', '`'}) {
			line = 2
			h.ptr = lhs + 1
			open = 0 if env_quoted(h, c, c == '"', lhs) else c
			continue
		}
		p = lhs
		for {
			p = scan_find_special(h, p, h.end, '#', false, true)
			if p >= h.end {
				break
			}
			if byte_at(h, p) != '#' {
				break
			}
			c = byte_at(h, p - 1)
			if p > lhs && in_set(c, {'\t', ' '}) {
				break
			}
			p += 1
		}
		rhs := ini_trim(h, lhs, p)
		p = scan_find_special(h, lhs, rhs, '$', false, false)
		if line == 1 && p == rhs {
			if ini_is_number(h, lhs, rhs) {
				h.ptr = rhs
				emit(h, TOKEN_NUMBER, lhs, rhs)
			}
			if ini_is_boolean(h, lhs, rhs) {
				h.ptr = rhs
				emit(h, TOKEN_BOOLEAN, lhs, rhs)
			}
		}
		line = 2
		for h.ptr < rhs {
			p = scan_find_special(h, h.ptr, rhs, '$', false, false)
			emit(h, TOKEN_NONE, h.ptr, p)
			h.ptr = p
			if p >= rhs {
				break
			}
			miss = env_dollar(h, rhs, TOKEN_NONE, miss)
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.dotenv, Dotenv_Carry{line = line, open = open})
		h.stream_depth = false
	}
}
