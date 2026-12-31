// Ported from pierre/packages/highlights/src/langs/codeowners.wat (Apache-2.0)
#+private
package highlights

// Emit the run of non-blank bytes at `h.ptr` as `hl`. In a path (`hl`
// string.special), `\` escapes the next byte, as in `\#` or `\ `, but
// never a line break.
codeowners_run :: proc(h: ^Lexer, hl: u32) {
	seg := h.ptr
	for {
		scan_ident_run(h, '/')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if is_space(c) {
			break
		}
		e := h.ptr + 1
		if c == '\\' && hl == TOKEN_STRING_SPECIAL {
			c = byte_in_range(h, e)
			if e < h.end && !in_set(c, {'\n', '\r'}) {
				emit(h, hl, seg, h.ptr)
				e = utf8_span_end(h, e + 1, h.end)
				emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
				seg = e
			}
		}
		h.ptr = e
	}
	emit(h, hl, seg, h.ptr)
}

// Saved when a chunk ends and loaded when the next one starts.
Codeowners_Carry :: struct #packed {
	col: bool,
}

// Saved when the main loop stops inside a long line.
Codeowners_Locals :: struct #packed {
	col, stream_root: bool,
}

// GitHub and GitLab CODEOWNERS: a path pattern, then owners (`@user`,
// `@org/team`, or an email). GitLab adds `[Section]`, `^[Optional]`, and
// `[Section][2]` headers with default owners, and `!path` exclusions.
// `col` is 0 at a line start, 1 after the path or header.
hl_codeowners :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CODEOWNERS)
	col, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Codeowners_Locals)^
		col = saved.col
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.codeowners
			col = saved.col
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Codeowners_Locals)^ = {col = col, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			col = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if col {
			codeowners_run(h, TOKEN_ATTRIBUTE)
			continue
		}
		col = true
		if c == '!' || c == '^' && byte_in_range(h, lhs + 1) == '[' {
			h.ptr = lhs + 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			lhs = h.ptr
			c = byte_in_range(h, lhs)
		}
		if c == '[' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			lhs = h.ptr
			h.ptr = scan_find_special(h, h.ptr, h.end, ']', false, true)
			emit(h, TOKEN_TYPE, lhs, h.ptr)
			// `]`, then an optional `[2]` approval count
			for byte_in_range(h, h.ptr) == ']' {
				lhs = h.ptr
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				if byte_in_range(h, h.ptr) != '[' {
					break
				}
				lhs = h.ptr
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				lhs = h.ptr
				lex_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
			}
			continue
		}
		codeowners_run(h, TOKEN_STRING_SPECIAL)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.codeowners, Codeowners_Carry{col = col})
		h.stream_depth = false
	}
}
