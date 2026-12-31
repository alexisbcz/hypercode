// Ported from pierre/packages/highlights/src/langs/just.wat (Apache-2.0)
#+private
package highlights

// Values above 255 mark the keywords that start a line; their high byte
// names what the next name is (see `just_expect_hl`).
just_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD + 768, "set"},
	{TOKEN_KEYWORD_DECLARATION + 256, "export unexport"},
	{TOKEN_KEYWORD_DECLARATION + 512, "alias"},
	{TOKEN_KEYWORD_IMPORT + 1024, "mod"},
	{TOKEN_KEYWORD_IMPORT + 256, "import"},
	{TOKEN_KEYWORD_CONTROL, "if else"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
just_words_init :: proc "contextless" () {
	keyword_table_init(&just_words)
}

// The token of the name a line-start keyword awaits: 1 a variable, 2 an
// alias, 3 a setting, 4 a module, 5 the recipe an alias names.
just_expect_hl :: proc(e: u32) -> u32 {
	if e == 2 {
		return TOKEN_FUNCTION_DEFINITION
	}
	if e == 3 {
		return TOKEN_PROPERTY
	}
	if e == 4 {
		return TOKEN_NAMESPACE
	}
	return TOKEN_FUNCTION if e == 5 else TOKEN_VARIABLE
}

// Scan an expression string from `h.ptr` to its closing delimiter or `h.end`.
// `kind` is the quote byte, plus 256 for `'''`, `"""`, or ` strings.
// Double quotes take escapes such as `\n` and `\u{1F600}`; backticks run
// a command. Returns 1 after the closing delimiter.
just_string_body :: proc(h: ^Lexer, kind: u32) -> bool {
	q := kind & 255
	hl := TOKEN_STRING_SPECIAL if q == '`' else TOKEN_STRING
	seg := h.ptr
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, q, q == 34, false)
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) == '\\' {
			emit(h, hl, seg, h.ptr)
			e := lex_escape_end(h, h.ptr)
			if byte_in_range(h, h.ptr + 1) == 'u' && byte_in_range(h, h.ptr + 2) == '{' {
				e = scan_hex_run(h, h.ptr + 3, 6)
				if byte_in_range(h, e) == '}' {
					e += 1
				}
			}
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = e
			continue
		}
		h.ptr += 1
		if kind >= 256 {
			if byte_in_range(h, h.ptr) != q {
				continue
			}
			if byte_in_range(h, h.ptr + 1) != q {
				continue
			}
			h.ptr += 2
		}
		emit(h, hl, seg, h.ptr)
		return true
	}
	emit(h, hl, seg, h.ptr)
	return false
}

// Scan a quoted shell word of a recipe line from `h.ptr`; `seg` is the first
// byte not yet emitted. It ends at its quote or the line break. Returns 1
// after emitting a `{{` that opens an interpolation inside it, 0 otherwise.
// The quote/break search is kept until `h.ptr` passes it, so `{` hops do
// not rescan the line.
just_body_string :: proc(h: ^Lexer, q, seg: u32) -> bool {
	seg := seg
	stop := h.ptr
	for {
		if stop <= h.ptr {
			stop = scan_find_special(h, h.ptr, h.end, q, q == 34, true)
		}
		p := scan_find_special(h, h.ptr, stop, '{', false, false)
		if p < stop {
			h.ptr = p + 1
			if byte_in_range(h, h.ptr) != '{' {
				continue
			}
			emit(h, TOKEN_STRING, seg, p)
			h.ptr = p + 2
			seg = h.ptr
			// `{{{{` writes a literal `{{`
			if byte_in_range(h, h.ptr) == '{' && byte_in_range(h, h.ptr + 1) == '{' {
				h.ptr = p + 4
				emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
				seg = h.ptr
				continue
			}
			emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
			return true
		}
		h.ptr = stop
		if stop >= h.end {
			break
		}
		p = byte_at(h, stop)
		if p == q {
			h.ptr = stop + 1
			break
		}
		if p != '\\' {
			break
		}
		// a backslash escapes the next byte, but never the line break
		h.ptr = stop + 1
		p = byte_in_range(h, h.ptr)
		if in_set(p, {'\n', '\r'}) {
			continue
		}
		emit(h, TOKEN_STRING, seg, stop)
		h.ptr = utf8_span_end(h, stop + 2, h.end)
		emit(h, TOKEN_STRING_ESCAPE, stop, h.ptr)
		seg = h.ptr
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

// Saved when a chunk ends and loaded when the next one starts.
Just_Carry :: struct #packed {
	line_head, in_recipe, cmd_head: bool,
	mode, depth, interp, expect, str: u32,
}

// Saved when the main loop stops inside a long line.
Just_Locals :: struct #packed {
	line_head, in_recipe, cmd_head, stream_root: bool,
	mode, depth, interp, expect, str: u32,
}

// A justfile is line-oriented. The first token of an unindented line
// (`line_head`) classifies it: a recipe header (mode 2, then 3 for its
// dependencies after `:`), an assignment or setting (mode 0, an
// expression), or an attribute (mode 4). Indented lines under a recipe
// are its body (mode 1): shell text with `{{ }}` interpolations, where
// `interp` is 1, or the quote of the body string the `{{` opened in.
// `cmd_head` marks a body command name. `depth` counts open brackets, so an
// indented line inside them continues the expression. `expect` is the name
// a line-start keyword awaits (see `just_expect_hl`). `str` is a string that
// continues on the next line (see `just_string_body`).
hl_just :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JUST)
	hl: u32
	line_head, in_recipe: bool
	mode, depth, interp: u32
	cmd_head: bool
	expect, str: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Just_Locals)^
		line_head = saved.line_head
		in_recipe = saved.in_recipe
		mode = saved.mode
		depth = saved.depth
		interp = saved.interp
		cmd_head = saved.cmd_head
		expect = saved.expect
		str = saved.str
		stream_root = saved.stream_root
	} else {
		line_head = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.just
			line_head = saved.line_head
			in_recipe = saved.in_recipe
			mode = saved.mode
			depth = saved.depth
			interp = saved.interp
			cmd_head = saved.cmd_head
			expect = saved.expect
			str = saved.str
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Just_Locals)^ = {line_head = line_head, in_recipe = in_recipe, mode = mode, depth = depth,
				interp = interp, cmd_head = cmd_head, expect = expect, str = str, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if str != 0 {
			if just_string_body(h, str) {
				str = 0
			}
			if h.ptr >= h.end {
				break
			}
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			line_head = true
			interp = 0
			expect = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		rhs: u32
		p: u32
		v: u32
		if line_head {
			line_head = false
			v = byte_at(h, lhs - 1)
			if lhs > h.src_base && in_set(v, {'\t', ' '}) {
				// an indented line: a recipe body line, or more of an
				// expression inside brackets
				if in_recipe && (depth == 0 || mode == 1) {
					mode = 1
					cmd_head = true
					depth = 0
				} else if depth == 0 {
					mode = 0
				}
			} else {
				in_recipe = false
				depth = 0
				mode = 4 if c == '[' else 0
				// `@` before a recipe name makes it quiet
				if c == '@' {
					h.ptr = lhs + 1
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					line_head = true
					continue
				}
				if is_ident_start(c) && c != '$' {
					scan_ident_run(h, '-')
					rhs = h.ptr
					p = lex_skip_space_at(h, rhs)
					c2 = byte_in_range(h, p)
					hl = TOKEN_VARIABLE
					classified: {
						// `name :=` assigns
						if c2 == ':' && byte_in_range(h, p + 1) == '=' {
							break classified
						}
						// `set x`, `export x :=`, `import 'f'`; before a `:` the
						// same word names a recipe
						if c2 != ':' {
							v = keyword_value(h, &just_words, lhs, rhs)
							if i32(v) >= 256 {
								hl = v & 255
								expect = v >> 8
								break classified
							}
						}
						hl = TOKEN_FUNCTION_DEFINITION
						mode = 2
						in_recipe = true
					}
					emit(h, hl, lhs, rhs)
					continue
				}
			}
		}
		// a recipe body line is shell text
		if mode == 1 && interp == 0 {
			if c == '{' && c2 == '{' {
				h.ptr = lhs + 2
				hl = TOKEN_PUNCTUATION_SPECIAL
				interp = 1
				depth = 0
				// `{{{{` writes a literal `{{`
				if byte_in_range(h, h.ptr) == '{' && byte_in_range(h, h.ptr + 1) == '{' {
					h.ptr = lhs + 4
					hl = TOKEN_STRING_ESCAPE
					interp = 0
				}
				emit(h, hl, lhs, h.ptr)
				cmd_head = false
				continue
			}
			if c == '#' && (cmd_head || is_space(byte_at(h, lhs - 1))) {
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			// `@` quiets a line and `-` ignores its failure
			if cmd_head && (c == '@' || c == '-') {
				for {
					h.ptr += 1
					v = byte_in_range(h, h.ptr)
					if v != '@' && v != '-' {
						break
					}
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				continue
			}
			p = u32(cmd_head)
			cmd_head = false
			if c == '"' || c == '\'' {
				h.ptr = lhs + 1
				interp = c if just_body_string(h, c, lhs) else 0
				continue
			}
			// `name` and `${NAME}` are shell variables; in `${{x}}` the
			// `{{` interpolates first
			if c == '$' {
				h.ptr = lhs + 1
				if c2 == '{' {
					if byte_in_range(h, lhs + 2) != '{' {
						h.ptr = scan_find3(h, h.ptr, '}', '\n', '\r')
						if byte_in_range(h, h.ptr) == '}' {
							h.ptr += 1
						}
					}
				} else {
					scan_ident_run(h, '_')
				}
				emit(h, TOKEN_VARIABLE if h.ptr > lhs + 1 else TOKEN_NONE, lhs, h.ptr)
				continue
			}
			if in_set(c, {'&', ';', '<', '>', '|'}) {
				for {
					h.ptr += 1
					v = byte_in_range(h, h.ptr)
					if !in_set(v, {'&', ';', '<', '>', '|'}) {
						break
					}
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				// `;`, pipes, `&&`, and `&` start a command; redirections do not
				v = byte_at(h, h.ptr - 1)
				cmd_head = c == ';' || v == '|' || v == '&' && c == '&'
				continue
			}
			// a word up to a blank, quote, `$`, operator, or bracket; the first
			// byte always belongs to it, so a lone `{` or `(` is text
			h.ptr = utf8_span_end(h, lhs + 1, h.end)
			for {
				scan_ident_run(h, '-')
				if h.ptr >= h.end {
					break
				}
				v = byte_at(h, h.ptr)
				if in_set(v,
					{'\t', '\n', '', '', '\r', ' ', '"', '$', '&', '\'', '(', ')', ';', '<', '>', '[', '\\', ']', '{', '|', '}'}) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_FUNCTION if p != 0 else TOKEN_NONE, lhs, h.ptr)
			continue
		}
		// expressions: assignments, settings, recipe headers, attributes,
		// and interpolations
		if interp != 0 && depth == 0 && c == '}' && c2 == '}' {
			h.ptr = lhs + 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			// a body string the `{{` interrupted goes on
			if interp > 1 {
				interp = interp if just_body_string(h, interp, h.ptr) else 0
			} else {
				interp = 0
			}
			continue
		}
		if c == '#' && interp == 0 {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if in_set(c, {'"', '\'', '`'}) {
			v = c
			h.ptr = lhs + 1
			if c2 == c && byte_in_range(h, lhs + 2) == c {
				v = c | 256
				h.ptr = lhs + 3
			}
			emit(h, TOKEN_STRING_SPECIAL if c == '`' else TOKEN_STRING, lhs, h.ptr)
			if !just_string_body(h, v) {
				str = v
			}
			continue
		}
		if c == ':' {
			h.ptr = lhs + 1
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c2 == '=' {
				h.ptr = lhs + 2
				hl = TOKEN_OPERATOR
			} else if mode == 2 {
				mode = 3
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr = lhs + 1
			if in_set(c, {'(', '[', '{'}) {
				depth += 1
			} else if depth != 0 {
				depth -= 1
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ',' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '-')
			rhs = h.ptr
			v = byte_in_range(h, rhs)
			// `x'...'` and `f"..."` prefix a string
			if rhs - lhs == 1 && (c == 'x' || c == 'f') && (v == '"' || v == '\'') {
				emit(h, TOKEN_STRING, lhs, rhs)
				continue
			}
			classified2: {
				if expect != 0 {
					hl = just_expect_hl(expect)
					expect = 5 if expect == 2 else 0
					break classified2
				}
				// recipe parameters, and a variable as a default after `=`
				if mode == 2 {
					hl = TOKEN_VARIABLE if lex_line_byte_before(h, lhs) == '=' else TOKEN_VARIABLE_PARAMETER
					break classified2
				}
				// dependencies, and the arguments of `(dep arg)`
				if mode == 3 {
					hl = TOKEN_FUNCTION if depth == 0 || lex_line_byte_before(h, lhs) == '(' else TOKEN_VARIABLE
					break classified2
				}
				hl = TOKEN_ATTRIBUTE
				if mode == 4 {
					break classified2
				}
				hl = keyword_value(h, &just_words, lhs, rhs)
				if hl < 256 {
					break classified2
				}
				hl = TOKEN_FUNCTION if v == '(' else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if in_set(c, {'!', '$', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
			for {
				h.ptr += 1
				v = byte_in_range(h, h.ptr)
				if !in_set(v, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.just,
			Just_Carry{line_head = line_head, in_recipe = in_recipe, mode = mode, depth = depth, interp = interp, cmd_head = cmd_head, expect = expect, str = str})
		h.stream_depth = false
	}
}
