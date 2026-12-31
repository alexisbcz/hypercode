// Ported from pierre/packages/highlights/src/langs/templ.wat (Apache-2.0)
#+private
package highlights

Templ_State :: struct {
	// The brace depth `templ_expr_end` leaves for the next line.
	templ_braces: u32,
}

// Lex [`h.ptr`, `to`), one line at most, as Go. `mode` is -1 for a piece that
// does not go on, else what the line before left, 0 at the start: bit 24
// marks an open run of Go lines, the low bits a comment or string still
// open (its stream mode, token in bits 8-15, quote in bits 16-23). Returns
// the state for the next line. Each line runs like a stream chunk ending
// at `to` with Go as the stream root, so Go's locals carry on and whole and
// line-fed runs match. A host lexer gets the lines as one Go stream.
templ_go :: proc(h: ^Lexer, to, mode: u32) -> u32 {
	mode := mode
	piece := i32(mode) < 0
	mode = 0 if piece else mode
	save_depth := h.stream_depth
	save_end := h.end
	save_eof := h.eof
	save_reset := h.stream_reset
	save_streaming := h.streaming
	h.end = to
	h.eof = to
	h.streaming = true
	// a piece runs below the root, so it starts fresh
	h.stream_depth = piece
	h.stream_reset = mode == 0
	h.stream_mode = mode & 255
	h.stream_hl = (mode >> 8) & 255
	h.stream_a = (mode >> 16) & 255
	h.stream_b = u32(h.stream_mode == 3)
	done: {
		if stream_resume_common(h) {
			break done
		}
		hl_go(h)
	}
	mode = 0x1000000 | (h.stream_mode | ((h.stream_hl << 8) | (h.stream_a << 16)) if h.stream_mode != 0 else 0)
	h.stream_mode = 0
	h.stream_depth = save_depth
	h.stream_reset = save_reset
	h.end = save_end
	h.eof = save_eof
	h.streaming = save_streaming
	return mode
}

// The `}` that closes a Go expression from `p` before `to`, or `to`, skipping
// strings and runes. `depth` counts the braces still open from earlier lines;
// `h.templ_braces` gets the count at `to`.
templ_expr_end :: proc(h: ^Lexer, p, to, depth: u32) -> u32 {
	p := p
	depth := depth
	save := h.end
	h.end = to
	for {
		p = tmpl_find4(h, p, '{', '}', '"', '`')
		if p >= to {
			break
		}
		c := byte_at(h, p)
		if byte_at(h, p - 1) == '\'' && byte_in_range(h, p + 1) == '\'' {
			p += 2
			continue
		}
		if c == '}' {
			if depth == 0 {
				break
			}
			depth -= 1
		} else if c == '{' {
			depth += 1
		} else {
			for {
				p = scan_find_special(h, p + 1, to, c, c != '`', true)
				if byte_in_range(h, p) == '\\' {
					p += 1
				} else {
					break
				}
			}
		}
		p += 1
	}
	h.end = save
	h.templ_braces = depth
	return p if p < to else to
}

// The `{` that ends the line from `start`, or 0.
templ_trailing_brace :: proc(h: ^Lexer, start: u32) -> u32 {
	p := lex_find_byte(h, start, '\n')
	for p > start {
		p -= 1
		if !is_space(byte_at(h, p)) {
			break
		}
	}
	return p if p < h.end && byte_at(h, p) == '{' else 0
}

// 1 when [`lhs`, `rhs`) is a statement keyword of a component body.
templ_is_statement :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	n := rhs - lhs
	if n - 2 > 5 {
		return false
	}
	w := load64(h, lhs) & ((u64(1) << (u64(n << 3) & 63)) - 1)
	return w == pack64("if") || w == pack64("for") || w == pack64("else") || w == pack64("case") ||
		w == pack64("switch") || w == pack64("default")
}

// Emit the block brace at `p`, when nonzero, and move past it.
templ_bracket :: proc(h: ^Lexer, p: u32) {
	if p != 0 {
		h.ptr = p + 1
		emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
	}
}

// Saved when a chunk ends and loaded when the next one starts.
Templ_Carry :: struct #packed {
	sec, depth, go, expr, css, markup: u32,
	skip: bool,
}

// Saved when the main loop stops inside a long line.
Templ_Locals :: struct #packed {
	sec, depth, go, expr, css, markup, line_end: u32,
	resumed, skip, stream_root: bool,
}

// `sec`: 0 Go, 1 a `templ` body, 2 a `css` body, 3 a `script` body. `depth`:
// the open blocks of a body. `go`: the Go mode the line before left open
// (see `templ_go`). `expr`: 1 + the inner brace depth of an open `{ }` Go
// expression. `css`: the packed CSS state of a `css` body. `markup`: the
// `tmpl_markup` state.
hl_templ :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TEMPL)
	sec, depth, go, expr, css, markup, line_end: u32
	resumed, skip, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Templ_Locals)^
		sec = saved.sec
		depth = saved.depth
		go = saved.go
		expr = saved.expr
		css = saved.css
		markup = saved.markup
		line_end = saved.line_end
		resumed = saved.resumed
		skip = saved.skip
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.templ
			sec = saved.sec
			depth = saved.depth
			go = saved.go
			expr = saved.expr
			css = saved.css
			markup = saved.markup
			skip = saved.skip
		}
		line_end = 0
		resumed = false
		if h.stream_region_kind != 0 {
			resumed = stream_resume_any_region(h)
		}
	}
	done: {
		if resumed {
			break done
		}
		for {
			if live_root && h.ptr >= h.live_limit {
				live_locals(h, Templ_Locals)^ = {sec = sec, depth = depth, go = go, expr = expr, css = css,
					markup = markup, line_end = line_end, resumed = resumed, skip = skip, stream_root = stream_root}
				h.live_suspended = true
				return
			}
			if h.ptr >= h.end {
				break
			}
			lhs := h.ptr
			// the line end, found once per line
			if lhs >= line_end {
				line_end = embed_line_end(h, lhs)
			}
			p: u32
			// an open `{ }` Go expression
			if expr != 0 {
				p = templ_expr_end(h, lhs, line_end, expr - 1)
				templ_go(h, p, NONE)
				expr = h.templ_braces + 1
				if p < line_end {
					h.ptr = p + 1
					emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
					expr = 0
				}
				continue
			}
			if sec == 3 {
				if !embed_js_line(h, line_end, false, true) {
					sec = 0
					templ_bracket(h, h.ptr)
				}
				continue
			}
			c: u32
			if sec == 2 {
				p = scan_find3(h, lhs, '{', '}', '\n')
				c = byte_in_range(h, p)
				css = embed_css_line(h, p + u32(c == '\n'), css)
				if c == '}' {
					h.ptr = p + 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
					sec = 0
				}
				if c == '{' {
					h.ptr = p + 1
					emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
					expr = 1
				}
				continue
			}
			r: u32
			if sec == 0 {
				// a `templ`, `css`, or `script` component starts its line
				go_block: {
					if (go & 255) != 0 {
						break go_block
					}
					if lhs != h.src_base && byte_at(h, lhs - 1) != '\n' {
						break go_block
					}
					if !is_ident_start(byte_at(h, lhs)) {
						break go_block
					}
					scan_ident_run(h, '_')
					q := h.ptr
					c = q - lhs
					r = 1 if c == 5 &&
						match_at(h, lhs, "templ") else (2 if c == 3 &&
							match_at(h, lhs, "css") else (3 if c == 6 && match_at(h, lhs, "script") else 0))
					h.ptr = lhs
					if r == 0 {
						break go_block
					}
					p = lex_skip_space_at(h, q)
					c = byte_in_range(h, p)
					if p == q || !is_ident_start(c) && c != '(' {
						break go_block
					}
					emit(h, TOKEN_KEYWORD_DECLARATION, lhs, q)
					emit_gap(h, q, p)
					h.ptr = p
					// a method's receiver
					if c == '(' {
						q = scan_find_special(h, p, line_end, ')', false, true)
						templ_go(h, q + u32(byte_in_range(h, q) == ')'), NONE)
						p = h.ptr
						h.ptr = lex_skip_space_at(h, p)
						emit_gap(h, p, h.ptr)
					}
					p = h.ptr
					scan_ident_run(h, '_')
					emit(h, TOKEN_FUNCTION_DEFINITION, p, h.ptr)
					p = templ_trailing_brace(h, h.ptr)
					templ_go(h, p if p != 0 else line_end, NONE)
					if p == 0 {
						continue
					}
					// CSS sees the `{`, so a child lexer also starts in a
					// declaration block
					if r == 2 {
						h.ptr = p
						css = embed_css_line(h, p + 1, 256)
					} else {
						templ_bracket(h, p)
					}
					// the Go lines' saved locals would keep live line states apart
					stream_clear_checkpoints(h)
					go = 0
					sec = r
					depth = 1
					markup = 0
					if r == 3 {
						// the first line of a `script` body
						if !embed_js_line(h, line_end, true, true) {
							sec = 0
							templ_bracket(h, h.ptr)
						}
					}
					continue
				}
				go = templ_go(h, line_end, go)
				continue
			}
			// a statement, a `}`, or a component call starts a body line
			if (markup & 7) == 0 && (lhs == h.src_base || byte_at(h, lhs - 1) == '\n') {
				h.ptr = lex_skip_space_at(h, lhs)
				emit_gap(h, lhs, h.ptr)
				lhs = h.ptr
				c = byte_in_range(h, lhs)
				if c == '}' {
					h.ptr = lhs + 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					depth -= 1
					if depth == 0 {
						sec = 0
						continue
					}
					lhs = lex_skip_space_at(h, h.ptr)
					emit_gap(h, h.ptr, lhs)
					h.ptr = lhs
					c = byte_in_range(h, lhs)
				}
				r = u32(c == '@')
				if is_ident_start(c) {
					scan_ident_run(h, '_')
					r = u32(templ_is_statement(h, lhs, h.ptr))
					if r != 0 {
						emit(h, TOKEN_KEYWORD_CONTROL, lhs, h.ptr)
					} else {
						h.ptr = lhs
					}
				}
				if r != 0 {
					if c == '@' {
						h.ptr = lhs + 1
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					}
					p = templ_trailing_brace(h, h.ptr)
					templ_go(h, p if p != 0 else line_end, NONE)
					templ_bracket(h, p)
					depth += u32(p != 0)
					continue
				}
				if h.ptr >= h.end {
					continue
				}
			}
			r = tmpl_markup_brace(h, markup, 0x0a01 | (u32(skip) << 4))
			markup = r & 0xffffff
			r = r >> 24
			skip = false
			if r != 1 {
				continue
			}
			lhs = h.ptr
			h.ptr = lhs + 1
			// a token, not a gap: a CR before it was text, so CRLF matches LF
			if byte_at(h, lhs) == '\n' {
				emit(h, TOKEN_NONE, lhs, h.ptr)
				continue
			}
			// a `{` inside a quoted value is text
			if (markup & 7) == 4 {
				h.ptr = lhs
				skip = true
				continue
			}
			if (markup & 7) == 3 {
				markup = markup ~ 2
			}
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			expr = 1
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.templ,
			Templ_Carry{sec = sec, depth = depth, go = go, expr = expr, css = css, markup = markup, skip = skip})
		h.stream_depth = false
	}
}
