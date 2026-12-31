// Ported from pierre/packages/highlights/src/langs/marko.wat (Apache-2.0)
#+private
package highlights

Marko_State :: struct {
	// The value state `marko_value_end` leaves for the next line.
	marko_value_state: u32,
}

// Where a JavaScript attribute value from `p` ends within the line ending at
// `to`: at bracket depth 0, a blank, `,`, `>`, or `/>`, unless an operator
// joins the next term or a `) {` method body follows. `state`: the bracket
// depth, and bit 16 inside a template literal; `h.marko_value_state` gets it
// back, nonzero when the value goes on to the next line.
marko_value_end :: proc(h: ^Lexer, p, to, state: u32) -> u32 {
	p := p
	state := state
	for p < to {
		c := byte_at(h, p)
		if (state & 0x10000) != 0 {
			p = scan_find_special(h, p, to, '`', true, false)
			if p >= to {
				break
			}
			if byte_at(h, p) == '`' {
				state = state ~ 0x10000
			} else {
				p += 1
			}
			p += 1
			continue
		}
		byte: {
			if in_set(c, {'(', '[', '{'}) {
				state += 1
				break byte
			}
			if in_set(c, {')', ']', '}'}) {
				if (state & 0xffff) == 0 {
					break
				}
				state -= 1
				break byte
			}
			if c == '`' {
				state |= 0x10000
				break byte
			}
			if c == '"' || c == '\'' {
				for {
					p = scan_find_special(h, p + 1, to, c, true, true)
					if byte_in_range(h, p) == '\\' {
						p += 1
					} else {
						break
					}
				}
				if byte_in_range(h, p) != c {
					break
				}
				break byte
			}
			if (state & 0xffff) != 0 {
				break byte
			}
			n := byte_in_range(h, p + 1)
			if c == ',' || c == '<' {
				break
			}
			if c == '/' && n == '>' {
				break
			}
			if c == '>' {
				if byte_in_range(h, p - 1) != '=' {
					break
				}
			}
			if !is_space(c) {
				break byte
			}
			if in_set(c, {'\n', '\r'}) {
				break
			}
			// a blank: the value goes on after an operator or before one
			q := lex_skip_space_at(h, p)
			c = byte_at(h, p - 1)
			n = byte_in_range(h, q)
			if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) && (n != '{' ||
				c != ')') {
				if !in_set(n, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				if n == '<' || n == '>' {
					break
				}
				c = byte_in_range(h, q + 1)
				if n == '/' && in_set(c, {'*', '/', '>'}) {
					break
				}
				if n == '=' && c != '=' && c != '>' {
					break
				}
			}
			p = q
			continue
		}
		p += 1
	}
	h.marko_value_state = state if p >= to else 0
	return p if p < to else to
}

// A quoted attribute value at `h.ptr`, within the line ending at `to`: a string
// with escapes and `${}` placeholders lexed as JavaScript.
marko_string :: proc(h: ^Lexer, to: u32) {
	q := byte_at(h, h.ptr)
	seg := h.ptr
	p := seg + 1
	for {
		save := h.end
		h.end = to
		p = tmpl_find4(h, p, q, '$', '\\', 10)
		h.end = save
		if p >= to {
			break
		}
		c := byte_at(h, p)
		if c == '\n' {
			break
		}
		if c == q {
			p += 1
			break
		}
		if c == '$' && byte_in_range(h, p + 1) != '{' {
			p += 1
			continue
		}
		emit(h, TOKEN_STRING, seg, p)
		h.ptr = p + 1
		c = byte_in_range(h, h.ptr)
		if byte_at(h, p) == '\\' {
			if !in_set(c, {'\n', '\r'}) {
				h.ptr = utf8_span_end(h, p + 2, to)
			}
			emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
		} else {
			h.ptr = p + 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
			// a placeholder left open ends the value with the line
			if embed_js_line(h, to, true, true) {
				break
			}
			p = h.ptr
			h.ptr = p + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
		}
		seg = h.ptr
		p = h.ptr
	}
	if h.ptr < p {
		emit(h, TOKEN_STRING, seg, p)
		h.ptr = p
	}
}

// A tag name [`lhs`, `rhs`): control-flow tags are keywords.
marko_tag_name :: proc(h: ^Lexer, lhs, rhs: u32) {
	n := rhs - lhs
	w := load64(h, lhs) & ((u64(1) << (u64(n << 3) & 63)) - 1)
	emit(h, TOKEN_KEYWORD_CONTROL if n <= 7 && (w == pack64("if") || w == pack64("for") || w == pack64("else") ||
		w == pack64("else-if") || w == pack64("while") || w == pack64("await")) else TOKEN_TAG, lhs, rhs)
}

// Saved when a chunk ends and loaded when the next one starts.
Marko_Carry :: struct #packed {
	mode, value, css: u32,
}

// Saved when the main loop stops inside a long line.
Marko_Locals :: struct #packed {
	mode, value, css, line_end: u32,
	resumed, stream_root: bool,
}

// `mode`: 0 text, 1 inside a tag, 2 an attribute value that goes on, 3 a
// `${}` placeholder (+256 inside a tag name, +512 on its first line), 4 a
// JavaScript statement, 5 a `style {}` block; bits 16+ the raw-text kind
// of a `<script>` or `<style>` tag. `value`: the `marko_value_end` state.
// `css`: the packed CSS state of a style block.
hl_marko :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MARKO)
	mode, value, css, line_end: u32
	resumed, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Marko_Locals)^
		mode = saved.mode
		value = saved.value
		css = saved.css
		line_end = saved.line_end
		resumed = saved.resumed
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.marko
			mode = saved.mode
			value = saved.value
			css = saved.css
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
				live_locals(h, Marko_Locals)^ = {mode = mode, value = value, css = css, line_end = line_end,
					resumed = resumed, stream_root = stream_root}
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
			c := mode & 255
			p: u32
			value_block: {
				if c == 2 {
					h.ptr = lex_skip_space_at(h, lhs)
					emit_gap(h, lhs, h.ptr)
					break value_block
				}
				if c == 3 {
					if !embed_js_line(h, line_end, (mode & 512) != 0, true) {
						p = h.ptr
						h.ptr = p + 1
						emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
						mode = (mode & 256) >> 8
						continue
					}
					mode &= ~u32(512)
					continue
				}
				if c == 4 {
					if !embed_js_line(h, line_end, false, false) {
						mode = 0
					}
					continue
				}
				if c == 5 {
					css = embed_css_line(h, line_end, css)
					if (css & 0x0ffffe00) == 0 {
						mode = 0
					}
					continue
				}
				c2: u32
				q: u32
				if c == 1 {
					scan_whitespace(h)
					emit_gap(h, lhs, h.ptr)
					if h.ptr >= h.end {
						break
					}
					lhs = h.ptr
					if lhs >= line_end {
						line_end = embed_line_end(h, lhs)
					}
					c = byte_at(h, lhs)
					c2 = byte_in_range(h, lhs + 1)
					h.ptr = lhs + 1
					if c == '>' {
						emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
						c = mode >> 16
						mode = 0
						if c != 0 {
							html_raw_text(h, c)
						}
						continue
					}
					if c == '/' {
						if c2 == '>' {
							h.ptr = lhs + 2
							emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
							mode = 0
							continue
						}
						h.ptr = lhs
						if c2 == '/' {
							lex_line_comment(h, 2, TOKEN_COMMENT)
							continue
						}
						if c2 == '*' {
							lex_block_comment(h, 2, TOKEN_COMMENT)
							continue
						}
						// a tag variable: `/name` or a destructuring pattern
						h.ptr = lhs + 1
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						if c2 == '{' || c2 == '[' {
							break value_block
						}
						if !is_ident_start(c2) {
							continue
						}
						p = h.ptr
						lex_scan_ident(h)
						emit(h, TOKEN_VARIABLE, p, h.ptr)
						continue
					}
					// shorthand `.class` and `#id`
					if (c == '.' || c == '#') && is_ident_start(c2) {
						scan_ident_run(h, '-')
						emit(h, TOKEN_SELECTOR_CLASS if c == '.' else TOKEN_SELECTOR_ID, lhs, h.ptr)
						continue
					}
					// tag parameters `|item, i|`
					if c == '|' {
						emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
						q = scan_find_special(h, h.ptr, line_end, '|', false, true)
						for {
							p = h.ptr
							if p >= q {
								break
							}
							c = byte_at(h, p)
							h.ptr = p + 1
							if is_ident_start(c) {
								lex_scan_ident(h)
								if h.ptr > q {
									h.ptr = q
								}
								emit(h, TOKEN_VARIABLE_PARAMETER, p, h.ptr)
								continue
							}
							h.ptr = utf8_span_end(h, h.ptr, q)
							emit(h, TOKEN_PUNCTUATION_DELIMITER if c == ',' else TOKEN_NONE, p, h.ptr)
						}
						if byte_in_range(h, q) == '|' {
							h.ptr = q + 1
							emit(h, TOKEN_PUNCTUATION_BRACKET, q, h.ptr)
						}
						continue
					}
					// a tag variable's value `<let/x=1>`
					if c == '=' {
						emit(h, TOKEN_PUNCTUATION_DELIMITER_HTML, lhs, h.ptr)
						if is_space(c2) {
							continue
						}
						break value_block
					}
					if c == ',' {
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						continue
					}
					if c == '<' {
						h.ptr = lhs
						mode = 0
						continue
					}
					// arguments `(args)` and a spread `...value`
					if c == '(' {
						h.ptr = lhs
						break value_block
					}
					if c == '.' && c2 == '.' && byte_in_range(h, lhs + 2) == '.' {
						h.ptr = lhs + 3
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						break value_block
					}
					if c == '"' || c == '\'' {
						h.ptr = lhs
						marko_string(h, line_end)
						continue
					}
					if is_ident_start(c) || c == '@' || c == ':' {
						for {
							scan_ident_run(h, '-')
							c = byte_in_range(h, h.ptr)
							if c != ':' && c != '@' {
								break
							}
							if byte_in_range(h, h.ptr + 1) == '=' {
								break
							}
							h.ptr += 1
						}
						emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
						p = h.ptr
						c = byte_in_range(h, p)
						if c == '(' {
							break value_block
						}
						p += u32(c == ':')
						if byte_in_range(h, p) != '=' {
							continue
						}
						q = h.ptr
						h.ptr = p + 1
						emit(h, TOKEN_PUNCTUATION_DELIMITER_HTML, q, h.ptr)
						c = byte_in_range(h, h.ptr)
						if c == 0 || is_space(c) {
							continue
						}
						if c == '"' || c == '\'' {
							marko_string(h, line_end)
							continue
						}
						break value_block
					}
					h.ptr = utf8_span_end(h, h.ptr, h.end)
					emit(h, TOKEN_NONE, lhs, h.ptr)
					continue
				}
				// text: a statement may start the line
				if lhs == h.src_base || byte_at(h, lhs - 1) == '\n' {
					h.ptr = lex_skip_space_at(h, lhs)
					emit_gap(h, lhs, h.ptr)
					p = h.ptr
					c = byte_in_range(h, p)
					// `$ code` scriptlets
					if c == '$' && is_space(byte_in_range(h, p + 1)) {
						h.ptr = p + 1
						emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
						mode = u32(embed_js_line(h, line_end, true, false)) << 2
						continue
					}
					// `import`, `export`, `static`, `class`, `server`, `client`, and
					// `style {}` at the root
					if p == lhs && is_ident_start(c) {
						scan_ident_run(h, '_')
						q = h.ptr
						c2 = byte_in_range(h, q)
						// the word, when it has at most six bytes
						w := load64(h, p) & ((u64(1) << (u64((q - p) << 3) & 63)) - 1) if q - p <= 6 else 0
						if w == pack64("style") {
							c = 0
							if c2 == '.' {
								h.ptr = q + 1
								scan_ident_run(h, '-')
								if h.ptr - q == 5 {
									c = load32(h, q + 1)
									c = u32(c == pack32("less")) | (u32(c == pack32("scss")) << 1)
								}
							}
							c2 = lex_skip_space_at(h, h.ptr)
							if byte_in_range(h, c2) == '{' {
								emit(h, TOKEN_KEYWORD, p, q)
								emit(h, TOKEN_ATTRIBUTE, q, h.ptr)
								emit_gap(h, h.ptr, c2)
								h.ptr = c2
								// CSS sees the `{`, so its depth ends the block
								css = embed_css_line(h, line_end, 256 | (c << 28))
								mode = 5 if (css & 0x0ffffe00) != 0 else 0
								continue
							}
						}
						h.ptr = p
						if (is_space(c2) || c2 == '{') && (w == pack64("import") || w == pack64("export") ||
							w == pack64("static") || w == pack64("class") || w == pack64("server") ||
							w == pack64("client")) {
							mode = u32(embed_js_line(h, line_end, true, false)) << 2
							continue
						}
					}
				}
				lhs = h.ptr
				p = tmpl_find4(h, lhs, '<', '&', '$', 10)
				emit(h, TOKEN_NONE, lhs, p)
				h.ptr = p
				if p >= h.end {
					break
				}
				c = byte_at(h, p)
				c2 = byte_in_range(h, p + 1)
				h.ptr = p + 1
				// a token, not a gap: a CR before it was text, so CRLF matches LF
				if c == '\n' {
					emit(h, TOKEN_NONE, p, h.ptr)
					continue
				}
				if c == '&' {
					h.ptr = p
					if !html_entity(h) {
						h.ptr = p + 1
						emit(h, TOKEN_NONE, p, h.ptr)
					}
					continue
				}
				// `${` and `$!{` placeholders
				if c == '$' {
					q = p + (2 if c2 == '{' else 3)
					if c2 == '{' || c2 == '!' && byte_in_range(h, p + 2) == '{' {
						h.ptr = q
						emit(h, TOKEN_PUNCTUATION_SPECIAL, p, q)
						mode = 515
						continue
					}
					emit(h, TOKEN_NONE, p, h.ptr)
					continue
				}
				// `<`: a comment, declaration, close tag, or start tag
				if c2 == '!' {
					if p + 4 <= h.end && match_at(h, p, "<!--") {
						html_comment(h, p)
					} else {
						html_decl(h, p, false, TOKEN_TAG_DOCTYPE)
					}
					continue
				}
				if c2 == '?' {
					html_decl(h, p, true, TOKEN_COMMENT)
					continue
				}
				q = p + 1
				if c2 == '/' {
					q += 1
					emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p, q)
					h.ptr = q + u32(byte_in_range(h, q) == '@')
					scan_ident_run(h, '-')
					marko_tag_name(h, q, h.ptr)
					q = lex_skip_space_at(h, h.ptr)
					if byte_in_range(h, q) == '>' {
						emit_gap(h, h.ptr, q)
						h.ptr = q + 1
						emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, q, h.ptr)
					}
					continue
				}
				if is_ident_start(c2) || c2 == '@' || c2 == '$' {
					emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p, q)
					// a dynamic tag `<${expr}>`
					if c2 == '$' && byte_in_range(h, q + 1) == '{' {
						h.ptr = q + 2
						emit(h, TOKEN_PUNCTUATION_SPECIAL, q, h.ptr)
						mode = 771
						continue
					}
					h.ptr = q + u32(c2 == '@')
					scan_ident_run(h, '-')
					marko_tag_name(h, q, h.ptr)
					mode = 1 | (raw_text_kind(h, q, h.ptr) << 16)
					continue
				}
				emit(h, TOKEN_NONE, p, h.ptr)
				continue
			}
			// a JavaScript value at `h.ptr`, ending on this line or going on
			lhs = h.ptr
			p = marko_value_end(h, lhs, line_end, value if (mode & 255) == 2 else 0)
			embed_js_line(h, p, (mode & 255) != 2, false)
			value = h.marko_value_state
			mode = (mode & ~u32(255)) | (2 if value != 0 else 1)
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.marko, Marko_Carry{mode = mode, value = value, css = css})
		h.stream_depth = false
	}
}
