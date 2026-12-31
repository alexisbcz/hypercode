// Ported from pierre/packages/highlights/src/langs/r.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `hl_r`. `NA_complex_` is missing on
// purpose: it shares its hash features with `NA_integer_`.
r_words := Keyword_Table{groups = {
	// 1: control
	{0, "if else repeat while for next break return"},
	// 2: declaration
	{0, "function"},
	// 3: booleans
	{0, "TRUE FALSE"},
	// 4: built-in constants
	{0, "NULL NA NA_integer_ NA_real_ NA_character_ Inf NaN"},
	{0, "in"},
}}

@(init, private = "file")
r_words_init :: proc "contextless" () {
	keyword_table_init(&r_words)
}

r_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Whether the name whose trailing blanks end at `p` is assigned a
// function: `<-`, `<<-`, or a single `=` follows on the same line, then
// `function` or a `\(` lambda.
r_defined_ahead :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	if r_byte(h, p) == '<' {
		p += 1
		if r_byte(h, p) == '<' {
			p += 1
		}
		if r_byte(h, p) != '-' {
			return false
		}
		p += 1
	} else {
		if r_byte(h, p) != '=' || r_byte(h, p + 1) == '=' {
			return false
		}
		p += 1
	}
	p = lex_skip_space_at(h, p)
	if r_byte(h, p) == '\\' && r_byte(h, p + 1) == '(' {
		return true
	}
	if p + 8 > h.end {
		return false
	}
	c := r_byte(h, p + 8)
	return match_at(h, p, "function") && !is_ident_continue(c) && c != '.'
}

// A raw string `r"(...)"`, `R'[...]'`, or `r"---(...)---"` whose prefix
// sits at `h.ptr`. The closer - the matching bracket, the same dashes, and
// the quote - is built in the stream delimiter slot and found with the
// shared fixed-delimiter scan, which also checkpoints an unterminated
// body. Returns 0, consuming nothing, when the bytes are not a raw
// string opener.
r_raw_string :: proc(h: ^Lexer) -> bool {
	n: u32
	lhs := h.ptr
	q := r_byte(h, h.ptr + 1)
	p := h.ptr + 2
	for r_byte(h, p) == '-' {
		p += 1
		n += 1
	}
	if n > 30 {
		return false
	}
	close := r_byte(h, p)
	if close == '(' {
		close = ')'
	}
	if close == '[' {
		close = ']'
	}
	if close == '{' {
		close = '}'
	}
	if !in_set(close, {')', ']', '}'}) {
		return false
	}
	store8(h, DELIMITER, close)
	fill_bytes(h, DELIMITER + 1, '-', n)
	store8(h, DELIMITER + 1 + n, q)
	h.ptr = p + 1
	emit(h, TOKEN_STRING, lhs, h.ptr)
	h.stream_a = n + 2
	h.stream_hl = TOKEN_STRING
	if stream_resume_fixed(h) {
		stream_set_fixed(h, DELIMITER, n + 2, TOKEN_STRING)
	} else {
		h.stream_a = 0
		h.stream_hl = 0
	}
	return true
}

r_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
R_Carry :: struct #packed {
	member, fn_head: bool,
	paren, fn_depth: u32,
}

// Saved when the main loop stops inside a long line.
R_Locals :: struct #packed {
	member, fn_head, stream_root: bool,
	paren, fn_depth: u32,
}

// `paren` counts open parens, and `fn_depth` is the depth of the formals of
// a `function(` or `\(` head that `fn_head` announced, where bare names are
// parameters. `member` is 1 after `$` or `@`. All are checkpointed.
hl_r :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_R)
	member: bool
	paren: u32
	fn_head: bool
	fn_depth: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, R_Locals)^
		member = saved.member
		paren = saved.paren
		fn_head = saved.fn_head
		fn_depth = saved.fn_depth
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.r
			member = saved.member
			paren = saved.paren
			fn_head = saved.fn_head
			fn_depth = saved.fn_depth
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, R_Locals)^ = {member = member, paren = paren, fn_head = fn_head, fn_depth = fn_depth,
				stream_root = stream_root}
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
		c := byte_at(h, h.ptr)
		c2 := r_byte(h, h.ptr + 1)
		c3 := r_byte(h, h.ptr + 2)
		at_fn := fn_head
		fn_head = false
		// `#'` roxygen comments document the next object
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT_DOC if c2 == '\'' else TOKEN_COMMENT)
			continue
		}
		if c == '"' || c == '\'' {
			lex_string(h, c, true, TOKEN_STRING)
			member = false
			continue
		}
		if c == '`' {
			lex_raw_string(h, 96, false, TOKEN_VARIABLE)
			member = false
			continue
		}
		if (c | ' ') == 'r' && (c2 == '"' || c2 == '\'') && in_set(c3, {'(', '-', '[', '{'}) {
			if r_raw_string(h) {
				member = false
				continue
			}
		}
		p: u32
		// `%in%`, `%>%`, and other user operators
		if c == '%' {
			p = scan_find_special(h, h.ptr + 1, h.end, '%', false, true)
			if p < h.end && byte_at(h, p) == '%' {
				h.ptr = p + 1
			} else {
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			continue
		}
		// `\(x)` lambda
		if c == '\\' && c2 == '(' {
			h.ptr += 1
			emit(h, TOKEN_KEYWORD_DECLARATION, lhs, h.ptr)
			fn_head = true
			continue
		}
		// `...` and `..1`
		if c == '.' && c2 == '.' {
			h.ptr += 2
			scan_ident_run(h, '.')
			emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
			member = false
			continue
		}
		// names may contain and start with `.`
		if is_ident_start(c) && c != '$' || c == '.' && is_ident_start(c2) && c2 != '$' {
			scan_ident_run(h, '.')
			rhs := h.ptr
			p = lex_skip_space_at(h, rhs)
			// the byte after the name's blanks
			c2 = r_byte(h, p)
			g := 0 if member else keyword_group(h, &r_words, lhs, rhs)
			hl: u32
			if g != 0 {
				hl = TOKEN_KEYWORD_CONTROL
				if g == 2 {
					hl = TOKEN_KEYWORD_DECLARATION
					fn_head = true
				}
				if g == 3 {
					hl = TOKEN_BOOLEAN
				}
				if g == 4 {
					hl = TOKEN_CONSTANT_BUILTIN
				}
				if g == 5 {
					hl = TOKEN_KEYWORD_OPERATOR
				}
			} else if member {
				hl = TOKEN_FUNCTION_METHOD if c2 == '(' else TOKEN_PROPERTY
			} else if r_byte(h, rhs) == ':' && r_byte(h, rhs + 1) == ':' {
				hl = TOKEN_NAMESPACE
			} else if r_defined_ahead(h, p) {
				hl = TOKEN_FUNCTION_DEFINITION
			} else if c2 == '(' {
				hl = TOKEN_FUNCTION
			} else {
				// formals, and `name =` arguments of a call
				if fn_depth != 0 && paren == fn_depth || paren != 0 && c2 == '=' && r_byte(h, p + 1) != '=' {
					hl = TOKEN_VARIABLE_PARAMETER
				} else {
					hl = TOKEN_VARIABLE
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_hex_number(h, false)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if c == '(' {
				paren += 1
				if at_fn {
					fn_depth = paren
				}
			}
			if c == ')' {
				if paren == fn_depth {
					fn_depth = 0
				}
				if paren != 0 {
					paren -= 1
				}
			}
			member = false
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			continue
		}
		// `$` and `@` reach into lists and slots
		if c == '$' || c == '@' {
			h.ptr += 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = true
			continue
		}
		if r_is_op(c) {
			for r_is_op(r_byte(h, h.ptr)) {
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.r,
			R_Carry{member = member, paren = paren, fn_head = fn_head, fn_depth = fn_depth})
		h.stream_depth = false
	}
}
