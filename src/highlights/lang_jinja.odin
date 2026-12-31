// Ported from pierre/packages/highlights/src/langs/jinja.wat (Apache-2.0)
#+private
package highlights

// Token in the low byte; 256 a tag name that is a plain word elsewhere
// (Liquid's `section`); 512 * the raw block its tag opens; 2048 * the context
// it gives the next word (9 starts Liquid line mode).
twig_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if elseif else endif for endfor"},
	{TOKEN_KEYWORD_IMPORT, "extends include import from use embed"},
	{TOKEN_KEYWORD_OPERATOR, "and or not in matches starts ends"},
	{TOKEN_KEYWORD_OPERATOR + 8192, "is"},
	{TOKEN_KEYWORD, "as with only ignore missing"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null none"},
	{TOKEN_VARIABLE_SPECIAL, "loop _self _context"},
	{TOKEN_KEYWORD + 10496, "macro"},
	{TOKEN_KEYWORD + 1280, "verbatim"},
}}

@(init, private = "file")
twig_words_init :: proc "contextless" () {
	keyword_table_init(&twig_words)
}

jinja_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if elif else endif for endfor break continue"},
	{TOKEN_KEYWORD_IMPORT, "extends include import from"},
	{TOKEN_KEYWORD_OPERATOR, "and or not in"},
	{TOKEN_KEYWORD_OPERATOR + 8192, "is"},
	{TOKEN_KEYWORD, "as with without context recursive ignore missing scoped"},
	{TOKEN_BOOLEAN, "true false True False"},
	{TOKEN_CONSTANT_BUILTIN, "none None"},
	{TOKEN_VARIABLE_SPECIAL, "loop self super varargs kwargs caller"},
	{TOKEN_KEYWORD + 10496, "macro"},
	{TOKEN_KEYWORD + 768, "raw"},
}}

@(init, private = "file")
jinja_words_init :: proc "contextless" () {
	keyword_table_init(&jinja_words)
}

liquid_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if elsif else endif unless endunless case when endcase for endfor break continue tablerow " +
		"endtablerow"},
	{TOKEN_KEYWORD_IMPORT + 256, "include render section sections layout"},
	{TOKEN_KEYWORD_OPERATOR, "and or contains in"},
	{TOKEN_KEYWORD, "reversed with as by"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nil null blank empty"},
	{TOKEN_VARIABLE_SPECIAL, "forloop tablerowloop"},
	{TOKEN_KEYWORD + 768, "raw"},
	{TOKEN_KEYWORD + 1792, "comment"},
	{TOKEN_KEYWORD + 18688, "liquid"},
}}

@(init, private = "file")
liquid_words_init :: proc "contextless" () {
	keyword_table_init(&liquid_words)
}

handlebars_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "else if unless"},
	{TOKEN_KEYWORD, "as"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null undefined"},
	{TOKEN_VARIABLE_SPECIAL, "this"},
}}

@(init, private = "file")
handlebars_words_init :: proc "contextless" () {
	keyword_table_init(&handlebars_words)
}

jinja_trim :: proc(c, dialect, kind: u32) -> bool {
	return c == '-' && dialect != 3 || c == '~' && (dialect & 1) != 0 || c == '+' && (dialect | (kind ~ 2)) == 0
}

// While a `{` is open (`braces`) a `}}` closes it instead: `{{ {'a': {'b': 1}} }}`.
jinja_closer :: proc(h: ^Lexer, p, kind, dialect, braces: u32) -> u32 {
	p := p
	p += u32(jinja_trim(byte_in_range(h, p), dialect, kind))
	if kind != 2 && braces != 0 || byte_in_range(h, p) != ('%' if kind == 2 else '}') ||
		byte_in_range(h, p + 1) != '}' {
		return 0
	}
	p += 2
	if kind == 3 {
		if byte_in_range(h, p) != '}' {
			return 0
		}
		p += 1
	}
	return p
}

jinja_opens :: proc(h: ^Lexer, p, dialect: u32) -> bool {
	if dialect == 3 {
		if p > h.src_base && byte_at(h, p - 1) == '\\' {
			return false
		}
	}
	c := byte_in_range(h, p + 1)
	return byte_in_range(h, p) == '{' && (c == '{' || c == '%' && dialect != 3 || c == '#' && dialect < 2)
}

// Comments, declarations, and script/style start tags are scanned whole, so
// template tags inside them stay text. Inside a start tag the range also stops
// after the next `>`, so no scan runs far past the tag.
jinja_next_cut :: proc(h: ^Lexer, p, dialect: u32, in_tag: bool) -> u32 {
	p := p
	for {
		p = lex_find_either(h, p, '{', '>' if in_tag else '<')
		if p >= h.end {
			break
		}
		if byte_at(h, p) == '{' {
			if jinja_opens(h, p, dialect) {
				break
			}
		} else {
			if in_tag {
				return p + 1
			}
			c := byte_in_range(h, p + 1)
			if c == '!' || c == '?' {
				break
			}
			if (c | ' ') == 's' {
				if raw_text_kind(h, p + 1, html_name_end(h, p + 1)) != 0 {
					break
				}
			}
		}
		p += 1
	}
	return p
}

// Returns 2 for a raw block open tag `{{{{name}}}}`, 1 for a close tag, else 0.
jinja_raw_tag :: proc(h: ^Lexer, lhs: u32) -> u32 {
	save := h.ptr
	p := lhs + 4
	q := p + u32(byte_in_range(h, p) == '/')
	h.ptr = q
	scan_ident_run(h, '-')
	if h.ptr <= q || h.ptr + 4 > h.end || !match_at(h, h.ptr, "}}}}") {
		h.ptr = save
		return 0
	}
	emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, p)
	emit(h, TOKEN_KEYWORD_CONTROL, p, h.ptr)
	p = h.ptr
	h.ptr = p + 4
	emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
	return u32(q == lhs + 4) + 1
}

// Returns the tag's state (see `hl_jinja_impl`).
jinja_open :: proc(h: ^Lexer, dialect: u32) -> u32 {
	lhs := h.ptr
	c := byte_at(h, lhs + 1)
	h.ptr = lhs + 2
	if c == '#' {
		emit(h, TOKEN_COMMENT, lhs, h.ptr)
		return 4
	}
	kind: u32 = 2 if c == '%' else 1
	h.ptr += u32(jinja_trim(byte_in_range(h, h.ptr), dialect, kind))
	if dialect == 3 {
		c = byte_in_range(h, h.ptr)
		if c == '!' {
			kind = 5
			if byte_in_range(h, h.ptr + 1) == '-' && byte_in_range(h, h.ptr + 2) == '-' {
				kind = 6
				h.ptr += 2
			}
			h.ptr += 1
			emit(h, TOKEN_COMMENT, lhs, h.ptr)
			return kind
		}
		kind = 0x61
		if c == '{' && byte_in_range(h, h.ptr + 1) == '{' {
			c = jinja_raw_tag(h, lhs)
			if c != 0 {
				return 0x1000000 if c == 2 else 0
			}
			c = '{'
		}
		if c == '{' {
			kind = 0x63
			h.ptr += 1
		}
		if c == '&' {
			h.ptr += 1
		}
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		lhs = h.ptr
		if c == '>' {
			h.ptr += 1
			emit(h, TOKEN_KEYWORD_IMPORT, lhs, h.ptr)
			return 0x31
		}
		if in_set(c, {'#', '/', '^'}) {
			h.ptr += 1
			c = byte_in_range(h, h.ptr)
			if c == '>' || c == '*' {
				h.ptr += 1
			}
			scan_ident_run(h, '-')
			emit(h, TOKEN_KEYWORD_CONTROL, lhs, h.ptr)
			return 1
		}
		return kind
	}
	emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
	return 0x12 if kind == 2 else 1
}

// Bits 26-31 of `state`: the `{` count of an open `#{` hole; a string in a hole
// has none. Returns the new state.
jinja_twig_string :: proc(h: ^Lexer, state, lhs, p: u32) -> u32 {
	state := state
	n: u32
	h.ptr = p
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, true)
		n = byte_in_range(h, h.ptr + 1)
		if byte_in_range(h, h.ptr) == '\\' && !is_newline(n) {
			h.ptr += 2
		} else {
			break
		}
	}
	n = h.ptr
	save := h.end
	h.end = n
	c := n if state >= 0x4000000 else p
	for {
		c = lex_find_byte(h, c, '#')
		if c >= n {
			break
		}
		if byte_in_range(h, c + 1) == '{' && byte_at(h, c - 1) != '\\' {
			break
		}
		c += 1
	}
	h.end = c if c < n else save
	h.ptr = p
	status := lex_string_body(h, '"', 0, TOKEN_STRING, lhs)
	h.end = save
	if c < n {
		h.ptr = c + 2
		emit(h, TOKEN_PUNCTUATION_SPECIAL, c, h.ptr)
		c = ((state >> 8) & 255) + 1
		if c < '@' {
			state = (state + 0x100) | (c << 26)
		}
		return state
	}
	// as `lex_string` leaves an escaped line break at a chunk end
	if h.streaming && status == 2 && h.ptr == h.eof {
		h.stream_mode = 2
		h.stream_a = 34
		h.stream_b = 0
		h.stream_hl = TOKEN_STRING
	}
	return state
}

// Returns the state to resume with. Context, what the next word is: 1 a tag
// name, 2 a member, 3 a filter or partial, 4 a test, 5 a macro name, 6 a
// Handlebars first path (a helper when arguments follow), 7 just after a word,
// 8 a Handlebars block param.
jinja_tag :: proc(h: ^Lexer, state, dialect: u32) -> u32 {
	state := state
	hl: u32
	kind := state & 7
	ctx := (state >> 4) & 15
	state &= ~u32(247)
	lhs := h.ptr
	done: {
		c: u32
		p: u32
		if kind >= 4 {
			p = h.ptr
			h.ptr = h.end
			for {
				p = lex_find_byte(h, p, '#' if kind == 4 else '}')
				if p + 1 >= h.end {
					break
				}
				if byte_at(h, p + 1) == '}' {
					c = p
					if kind == 6 {
						c -= u32(c > lhs && byte_at(h, c - 1) == '~')
						c = c if c - 2 >= lhs && match_at(h, c - 2, "--") else 0
					}
					if c != 0 {
						h.ptr = p + 2
						kind = 0
						break
					}
				}
				p += 1
			}
			emit(h, TOKEN_COMMENT, lhs, h.ptr)
			break done
		}
		for {
			gap := h.ptr
			scan_whitespace(h)
			if (state & 8) != 0 {
				if lex_gap_has_break(h, gap, h.ptr) {
					ctx = 1
				}
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c = byte_at(h, lhs)
			p = jinja_closer(h, lhs, kind, dialect, state & 0xff00)
			if p != 0 {
				h.ptr = p
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, p)
				kind = 0
				ctx = 0
				state &= 0x3000000
				break
			}
			emit_block: {
				n: u32
				save: u32
				if is_ident_start(c) || c == '@' && dialect == 3 {
					h.ptr = lhs + 1
					scan_ident_run(h, '-' if dialect >= 2 else '_')
					if c == '@' {
						hl = TOKEN_VARIABLE_SPECIAL
						ctx = 7
						break emit_block
					}
					if dialect == 2 {
						if byte_in_range(h, h.ptr) == '?' {
							h.ptr += 1
						}
						// in `x-}}` the dash belongs to the closer
						if byte_at(h, h.ptr - 1) == '-' {
							if jinja_closer(h, h.ptr - 1, kind, dialect, 0) != 0 {
								h.ptr -= 1
							}
						}
					}
					v := NONE
					if dialect == 0 {
						v = keyword_value(h, &jinja_words, lhs, h.ptr)
					}
					if dialect == 1 {
						v = keyword_value(h, &twig_words, lhs, h.ptr)
					}
					if dialect == 2 {
						v = keyword_value(h, &liquid_words, lhs, h.ptr)
					}
					if dialect == 3 {
						v = keyword_value(h, &handlebars_words, lhs, h.ptr)
					}
					p = lex_skip_space_at(h, h.ptr)
					n = byte_in_range(h, p)
					if ctx == 1 {
						hl = TOKEN_KEYWORD
						ctx = 0
						if i32(v) >= 0 {
							hl = v & 255
							if (state & 8) == 0 {
								state |= (((v >> 9) & 3) << 24)
							}
							ctx = v >> 11
							if ctx == 9 {
								state |= 8
								ctx = 1
							}
						}
						break emit_block
					}
					if ctx == 2 {
						hl = TOKEN_FUNCTION_METHOD if n == '(' && dialect != 3 else TOKEN_PROPERTY
						ctx = 7
						break emit_block
					}
					if ctx == 4 {
						// `is not defined` keeps waiting for the test
						if (v & 255) == TOKEN_KEYWORD_OPERATOR {
							hl = TOKEN_KEYWORD_OPERATOR
							break emit_block
						}
						ctx = 3
					}
					if ctx == 3 {
						hl = TOKEN_FUNCTION
						ctx = 7
						break emit_block
					}
					if ctx == 5 {
						hl = TOKEN_FUNCTION_DEFINITION
						ctx = 7
						break emit_block
					}
					if ctx == 8 {
						hl = TOKEN_VARIABLE_PARAMETER
						break emit_block
					}
					save = ctx
					ctx = 7
					hl = TOKEN_FUNCTION
					if dialect < 2 && n == '(' && (v & 255) != TOKEN_KEYWORD_OPERATOR {
						break emit_block
					}
					hl = TOKEN_VARIABLE_PARAMETER
					c = byte_in_range(h, p + 1)
					if n == '=' && c != '=' && c != '>' && (dialect == 3 || dialect < 2 && (state & 0xff0000) != 0) {
						break emit_block
					}
					if byte_in_range(h, h.ptr) == ':' && byte_in_range(h, h.ptr + 1) != ':' {
						if dialect == 2 {
							break emit_block
						}
						hl = TOKEN_PROPERTY
						if dialect == 1 {
							break emit_block
						}
					}
					if i32(v) >= 0 && (v & 256) == 0 {
						hl = v & 255
						ctx = v >> 11 if v >= 2048 else 7
						break emit_block
					}
					hl = TOKEN_FUNCTION
					if save == 6 && p > h.ptr && n > ' ' && !in_set(n, {')', '}', '~'}) {
						break emit_block
					}
					hl = TOKEN_VARIABLE
					break emit_block
				}
				if c == '"' || c == '\'' {
					if dialect == 1 && c == '"' {
						state = jinja_twig_string(h, state, lhs, lhs + 1)
						ctx = 0
						continue
					}
					if dialect == 2 {
						lex_raw_string(h, c, false, TOKEN_STRING)
					} else {
						lex_string(h, c, false, TOKEN_STRING)
					}
					ctx = 0
					continue
				}
				if is_digit(c) {
					lex_scan_number(h)
					hl = TOKEN_NUMBER
					ctx = 0
					break emit_block
				}
				h.ptr = lhs + 1
				if c == '.' {
					if byte_in_range(h, h.ptr) == '.' {
						h.ptr += 1
						hl = TOKEN_VARIABLE_SPECIAL if dialect == 3 else TOKEN_OPERATOR
						ctx = 7
						break emit_block
					}
					if dialect == 3 && ctx != 7 {
						hl = TOKEN_VARIABLE_SPECIAL
						ctx = 7
						break emit_block
					}
					hl = TOKEN_PUNCTUATION_DELIMITER
					ctx = 2
					break emit_block
				}
				if c == '/' && dialect == 3 && ctx == 7 {
					hl = TOKEN_PUNCTUATION_DELIMITER
					ctx = 2
					break emit_block
				}
				if c == '|' {
					if dialect == 3 {
						hl = TOKEN_PUNCTUATION_BRACKET
						ctx = 0 if ctx == 8 else 8
						break emit_block
					}
					hl = TOKEN_OPERATOR
					ctx = 3
					break emit_block
				}
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					hl = TOKEN_PUNCTUATION_BRACKET
					ctx = 7
					if in_set(c, {'(', '[', '{'}) {
						ctx = 0
						if c == '{' {
							if dialect < 2 && (state & 0xff00) < 0xff00 {
								state += 0x100
							}
						} else {
							if (state & 0xff0000) < 0xff0000 {
								state += 0x10000
							}
							if dialect == 3 {
								ctx = 6
							}
						}
					} else if c == '}' {
						if (state >> 26) != 0 && (state >> 26) == ((state >> 8) & 255) {
							state = (state & 0x3ffffff) - 0x100
							emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
							state = jinja_twig_string(h, state, h.ptr, h.ptr)
							ctx = 0
							continue
						}
						if (state & 0xff00) != 0 {
							state -= 0x100
						}
					} else if (state & 0xff0000) != 0 {
						state -= 0x10000
					}
					break emit_block
				}
				if in_set(c, {',', ':', ';'}) {
					hl = TOKEN_PUNCTUATION_DELIMITER
					ctx = 0
					break emit_block
				}
				if c == '#' && dialect == 2 && ctx == 1 {
					save = h.end
					scan_to_line_end(h)
					n = h.ptr
					h.end = n
					p = lhs + 1
					for {
						p = lex_find_byte(h, p, '%')
						if p >= n {
							break
						}
						if byte_in_range(h, p + 1) == '}' {
							break
						}
						p += 1
					}
					h.end = save
					if p < n && byte_at(h, p - 1) == '-' {
						p -= 1
					}
					h.ptr = p
					state |= 8
					hl = TOKEN_COMMENT
					ctx = 0
					break emit_block
				}
				hl = TOKEN_OPERATOR
				ctx = 0
				// an operator run stops at the closer and before `|`
				if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					for {
						n = byte_in_range(h, h.ptr)
						if !in_set(n, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
							break
						}
						if n == '|' {
							break
						}
						if jinja_closer(h, h.ptr, kind, dialect, state & 0xff00) != 0 {
							break
						}
						h.ptr += 1
					}
					break emit_block
				}
				hl = TOKEN_NONE
			}
			emit(h, hl, lhs, h.ptr)
		}
	}
	return (state | kind) | (ctx << 4)
}

// Raw kinds: 1 `raw` text, 2 Twig `verbatim`, 3 Liquid `comment`. The end tag
// counts only on one line, so a chunk end cannot split it.
jinja_raw :: proc(h: ^Lexer, state, dialect: u32) -> u32 {
	kind := state >> 24
	hl := TOKEN_COMMENT if kind == 3 else TOKEN_TEXT_LITERAL
	length: u32 = 6 if kind == 1 else (11 if kind == 2 else 10)
	lhs := h.ptr
	p := h.ptr
	for {
		p = lex_find_byte(h, p, '{')
		if p >= h.end {
			break
		}
		if dialect == 3 {
			if p + 4 < h.end && match_at(h, p, "{{{{") && byte_at(h, p + 4) == '/' {
				emit(h, hl, lhs, p)
				lhs = p
				if jinja_raw_tag(h, p) != 0 {
					return 0
				}
			}
			p += 1
			continue
		}
		if byte_in_range(h, p + 1) == '%' {
			q := p + 2
			q = lex_skip_space_at(h, q + u32(jinja_trim(byte_in_range(h, q), dialect, 2)))
			// wide loads stay inside the input slack
			w := load64(h, q)
			if q + length <= h.end && !is_ident_continue(byte_in_range(h, q + length)) &&
				((w & 0xffffffffffff) == pack64("endraw") if kind == 1 else (w == pack64("endverba") &&
					match_at(h, q + 8, "tim") if kind == 2 else w == pack64("endcomme") && match_at(h, q + 8, "nt"))) {
				emit(h, hl, lhs, p)
				h.ptr = p
				return 0
			}
		}
		p += 1
	}
	h.ptr = h.end
	emit(h, hl, lhs, h.ptr)
	return state
}

// Saved when a chunk ends and loaded when the next one starts.
Jinja_Impl_Carry :: struct #packed {
	state, tag: u32,
}

// Saved when the main loop stops inside a long line.
Jinja_Impl_Locals :: struct #packed {
	dialect, state, tag: u32,
	stream_root: bool,
}

// `dialect`: 0 Jinja, 1 Twig, 2 Liquid, 3 Handlebars. A template tag inside a
// start tag pauses it; `tag` keeps its attribute state like `h.html_open_tag`. An
// open template tag or raw block lives in `state`:
// bits 0-2   tag kind: 1 `}}`, 2 `%}`, 3 `}}}`, 4 `#}`, 5 `}}` comment,
// 6 `--}}` comment; 0 outside a tag
// bit 3      Liquid line mode
// bits 4-7   next-word context (see `jinja_tag`)
// bits 8-15  open `{` count
// bits 16-23 open `(` and `[` count
// bits 24-25 the raw block after the tag (see `jinja_raw`)
// A start tag cut by a chunk end is stream region 23, folded back into `tag` at
// the end of each run.
hl_jinja_impl :: proc(h: ^Lexer, dialect: u32) {
	dialect := dialect
	state, tag: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Jinja_Impl_Locals)^
		dialect = saved.dialect
		state = saved.state
		tag = saved.tag
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.jinja_impl
			state = saved.state
			tag = saved.tag
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Jinja_Impl_Locals)^ = {dialect = dialect, state = state, tag = tag,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		if (state & 7) != 0 {
			state = jinja_tag(h, state, dialect)
			continue
		}
		if state != 0 {
			state = jinja_raw(h, state, dialect)
			continue
		}
		save := h.end
		h.html_open_tag = 0
		p: u32
		if tag != 0 {
			p = jinja_next_cut(h, h.ptr, dialect, true)
			h.end = p
			r := html_attrs(h, (tag >> 1) & 1, (tag >> 8) & 255, tag >> 16, 23)
			h.end = save
			tag = h.html_open_tag
			h.html_open_tag = 0
			// a script or style body is opaque to template tags
			html_tag_end(h, r)
			if tag == 0 || h.ptr != p || !jinja_opens(h, h.ptr, dialect) {
				continue
			}
		} else {
			p = jinja_next_cut(h, h.ptr, dialect, false)
			h.end = p
			html_lex(h, 23)
			h.end = save
			tag = h.html_open_tag
			h.html_open_tag = 0
		}
		if h.ptr >= h.end {
			break
		}
		if jinja_opens(h, h.ptr, dialect) {
			tag &= ~u32(2)
			state = jinja_open(h, dialect)
			continue
		}
		if tag != 0 {
			continue
		}
		c := byte_at(h, h.ptr + 1)
		if c == '!' {
			if h.ptr + 4 <= h.end && match_at(h, h.ptr, "<!--") {
				html_comment(h, h.ptr)
			} else {
				html_decl(h, h.ptr, false, TOKEN_TAG_DOCTYPE)
			}
			continue
		}
		if c == '?' {
			html_decl(h, h.ptr, true, TOKEN_COMMENT)
			continue
		}
		p = h.ptr + 1
		emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, h.ptr, p)
		h.ptr = html_name_end(h, p)
		emit(h, TOKEN_TAG, p, h.ptr)
		tag = 1 | (raw_text_kind(h, p, h.ptr) << 16)
	}
	if h.stream_region_kind == 23 {
		tag = (1 | (h.stream_b << 1)) | ((h.stream_c << 8) | (h.stream_a << 16))
		h.stream_region_kind = 0
		h.stream_a = 0
		h.stream_b = 0
		h.stream_c = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.jinja_impl, Jinja_Impl_Carry{state = state, tag = tag})
		h.stream_depth = false
	}
}

hl_jinja :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JINJA)
	hl_jinja_impl(h, 0)
}
