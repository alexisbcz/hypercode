// Ported from pierre/packages/highlights/src/langs/talonscript.wat (Apache-2.0)
#+private
package highlights

talon_words := Keyword_Table{groups = {
	// 1: header keys
	{0, "app os mode tag title language hostname"},
	// 2: header prefixes
	{0, "and not"},
	{0, "settings"},
}}

@(init, private = "file")
talon_words_init :: proc "contextless" () {
	keyword_table_init(&talon_words)
}

// Scan a string from `h.ptr`; [`seg`,`h.ptr`) holds string bytes not yet emitted,
// such as the opening quote. `q` closes it, three in a row when `triple`.
// Emit `\` escapes and `{name}` interpolations, where `{{` is an escaped
// brace. Interpolations stay on one line. A short string stops before a line
// break. Return `q` while a triple string is open at `h.end`, else 0.
talon_string :: proc(h: ^Lexer, q: u32, triple: bool, seg: u32) -> u32 {
	q := q
	seg := seg
	scan: for {
		e := scan_find_special(h, h.ptr, h.end, q, true, !triple)
		stop := h.end
		h.end = e
		b := lex_find_byte(h, h.ptr, '{')
		h.end = stop
		c: u32
		if b < e {
			h.ptr = b + 1
			if byte_in_range(h, h.ptr) == '{' {
				emit(h, TOKEN_STRING, seg, b)
				h.ptr = b + 2
				emit(h, TOKEN_STRING_ESCAPE, b, h.ptr)
				seg = h.ptr
				continue
			}
			p := h.ptr
			for {
				c = byte_in_range(h, p)
				if p >= e || in_set(c, {'\n', '\r'}) {
					continue scan
				}
				if c == '}' {
					break
				}
				p += 1
			}
			emit(h, TOKEN_STRING, seg, b)
			emit(h, TOKEN_PUNCTUATION_SPECIAL, b, h.ptr)
			emit(h, TOKEN_VARIABLE, h.ptr, p)
			h.ptr = p + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
			seg = h.ptr
			continue
		}
		h.ptr = e
		if e >= h.end {
			break
		}
		c = byte_at(h, e)
		h.ptr = e + 1
		if c == q {
			if triple {
				if byte_in_range(h, h.ptr) != q || byte_in_range(h, e + 2) != q {
					continue
				}
				h.ptr = e + 3
			}
			q = 0
			break
		}
		if c == '\\' {
			emit(h, TOKEN_STRING, seg, e)
			// a short string does not continue past a line break
			c = byte_in_range(h, h.ptr)
			if triple || !in_set(c, {'\n', '\r'}) {
				h.ptr = lex_escape_end(h, e)
			}
			emit(h, TOKEN_STRING_ESCAPE, e, h.ptr)
			seg = h.ptr
			continue
		}
		// a raw line break ends a short string, unconsumed
		h.ptr = e
		break
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return q * u32(triple)
}

// Saved when a chunk ends and loaded when the next one starts.
Talonscript_Carry :: struct #packed {
	bol, body, rule, raw, settings: bool,
	open: u32,
}

// Saved when the main loop stops inside a long line.
Talonscript_Locals :: struct #packed {
	bol, body, rule, raw, settings, stream_root: bool,
	open: u32,
}

// Talon voice command files: an optional context header (`app: vscode`,
// `and tag: user.x`, `title: /re/`) ended by a `-` line, then rules. A rule
// starts in column 0 with its spoken form and a `:`; its actions follow on
// the line or in an indented block.
// `bol`: 1 at a line start. `body`: 1 after the `-` line. `rule`: 1 in a
// spoken form. `raw`: 1 in the raw arguments of `key(...)` and of rule
// triggers such as `face(smile):`. `settings`: 1 in a `settings():` block,
// whose names are properties. `open`: the quote of an open `"""` string.
hl_talonscript :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TALONSCRIPT)
	hl: u32
	bol, body, rule, raw, settings: bool
	open: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Talonscript_Locals)^
		bol = saved.bol
		body = saved.body
		rule = saved.rule
		raw = saved.raw
		settings = saved.settings
		open = saved.open
		stream_root = saved.stream_root
	} else {
		bol = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.talonscript
			bol = saved.bol
			body = saved.body
			rule = saved.rule
			raw = saved.raw
			settings = saved.settings
			open = saved.open
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Talonscript_Locals)^ = {bol = bol, body = body, rule = rule, raw = raw, settings = settings,
				open = open, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if open != 0 {
			open = talon_string(h, open, true, h.ptr)
			if open != 0 {
				break
			}
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			bol = true
			rule = false
			raw = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		h.ptr = lhs + 1
		emit_block: {
			p: u32
			k: u32
			if raw {
				// a key name runs to a blank, control byte, or bracket
				p = lhs
				for {
					k = byte_in_range(h, p)
					if k <= ' ' {
						break
					}
					if in_set(k, {'(', ')', '[', ']', '{', '}'}) {
						break
					}
					p += 1
				}
				if p > lhs {
					h.ptr = p
					hl = TOKEN_CONSTANT
					break emit_block
				}
			}
			if c == '#' {
				h.ptr = lhs
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			rhs: u32
			// a line in column 0 holds a header entry or starts a rule
			if bol {
				bol = false
				p = 10 if gap == lhs else byte_at(h, lhs - 1)
				if !in_set(p, {'\t', ' '}) {
					if !body {
						if c == '-' && c2 <= ' ' {
							body = true
							hl = TOKEN_PUNCTUATION_SPECIAL
							break emit_block
						}
						// [`lhs`,`rhs`) holds `and` and `not` prefixes, [`k`,`p`) the key
						k = lhs
						rhs = lhs
						h.ptr = lhs
						scan_ident_run(h, '.')
						for {
							p = h.ptr
							if keyword_group(h, &talon_words, k, p) == 2 && byte_in_range(h, p) == ' ' {
								rhs = p
								k = lex_skip_space_at(h, p)
								h.ptr = k
								scan_ident_run(h, '.')
							} else {
								break
							}
						}
						g := keyword_group(h, &talon_words, k, p)
						// dotted keys such as `win.title` and `user.x` are context keys too
						h.ptr = k
						scan_ident_run(h, '_')
						if p > k && byte_in_range(h, p) == ':' && (g == 1 || h.ptr < p) {
							if k != lhs {
								emit(h, TOKEN_KEYWORD_OPERATOR, lhs, rhs)
								emit_gap(h, rhs, k)
							}
							emit(h, TOKEN_PROPERTY, k, p)
							h.ptr = p + 1
							emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
							lhs = lex_skip_space_at(h, h.ptr)
							emit_gap(h, h.ptr, lhs)
							h.ptr = lhs
							scan_to_line_end(h)
							emit(h, TOKEN_STRING_REGEX if byte_in_range(h, lhs) == '/' else TOKEN_STRING, lhs, h.ptr)
							continue
						}
						h.ptr = lhs + 1
					}
					rule = true
					settings = false
				}
			}
			if c == '"' || c == '\'' {
				if c2 == c && byte_in_range(h, lhs + 2) == c {
					h.ptr = lhs + 3
					open = talon_string(h, c, true, lhs)
				} else {
					talon_string(h, c, false, lhs)
				}
				continue
			}
			if is_name_start(c) {
				scan_ident_run(h, 39 if rule else '.')
				rhs = h.ptr
				p = lex_skip_space_at(h, rhs)
				if byte_in_range(h, rhs) == '(' {
					hl = TOKEN_FUNCTION
					if rule {
						// a trigger such as `key(ctrl-a):`, `face(smile):`, or `settings():`
						hl = TOKEN_KEYWORD
						raw = true
						settings = keyword_group(h, &talon_words, lhs, rhs) == 3
					}
					raw = raw || rhs - lhs == 3 && match_at(h, lhs, "key")
					break emit_block
				}
				hl = TOKEN_STRING_SPECIAL
				if rule {
					break emit_block
				}
				hl = TOKEN_VARIABLE
				if byte_in_range(h, p) == '=' && byte_in_range(h, p + 1) != '=' {
					hl = TOKEN_PROPERTY if settings else TOKEN_VARIABLE
				}
				break emit_block
			}
			if rule {
				hl = TOKEN_PUNCTUATION_DELIMITER
				if c == ':' {
					rule = false
					break emit_block
				}
				// `<user.text>` captures and `{user.list}` lists
				if c == '<' || c == '{' {
					scan_ident_run(h, '.')
					if byte_in_range(h, h.ptr) == c + 2 {
						h.ptr += 1
						hl = TOKEN_VARIABLE_PARAMETER if c == '<' else TOKEN_VARIABLE_SPECIAL
						break emit_block
					}
					h.ptr = lhs + 1
				}
				hl = TOKEN_OPERATOR
				if in_set(c, {'$', '^', '|'}) {
					break emit_block
				}
			}
			if is_digit(c) {
				h.ptr = lhs
				lex_scan_number(h)
				hl = TOKEN_NUMBER
				break emit_block
			}
			hl = TOKEN_PUNCTUATION_BRACKET
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				if c == ')' {
					raw = false
				}
				break emit_block
			}
			hl = TOKEN_PUNCTUATION_DELIMITER
			if in_set(c, {',', ':', ';'}) {
				break emit_block
			}
			hl = TOKEN_OPERATOR
			if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
				for {
					c = byte_in_range(h, h.ptr)
					if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
						break
					}
					h.ptr += 1
				}
				break emit_block
			}
			hl = TOKEN_NONE
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.talonscript,
			Talonscript_Carry{bol = bol, body = body, rule = rule, raw = raw, settings = settings, open = open})
		h.stream_depth = false
	}
}
