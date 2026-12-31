// Ported from pierre/packages/highlights/src/langs/c.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `c_word_hl` below; the C11 and C23
// spellings sit alongside the classic keywords. `continue` is absent on
// purpose: it shares every hash feature the table can use - first two
// bytes, last byte, and length - with `alignof`, so `c_word_hl` matches it
// with one exact eight-byte compare instead.
c_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL, "do if for case else goto break while return switch default"},
	// 2: declaration
	{TOKEN_KEYWORD_DECLARATION, "auto extern inline static typedef register _Noreturn thread_local _Thread_local"},
	// 3: built-in types
	{TOKEN_TYPE_BUILTIN,
		"int bool char enum long void float short union _Bool double signed struct unsigned " +
		"_Complex _Imaginary"},
	// 4: qualifiers and operators
	{TOKEN_KEYWORD,
		"const sizeof typeof alignas alignof restrict volatile _Atomic _Alignas _Alignof _Generic " +
		"constexpr static_assert typeof_unqual _Static_assert"},
	// 5: booleans
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nullptr"},
}}

@(init, private = "file")
c_words_init :: proc "contextless" () {
	keyword_table_init(&c_words)
}

c_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	// the input sentinel slack keeps the unaligned i64 load safe
	if rhs - lhs == 8 && match_at(h, lhs, "continue") {
		return TOKEN_KEYWORD_CONTROL
	}
	g := keyword_value(h, &c_words, lhs, rhs)
	if g != NONE {
		return g
	}
	if lex_is_const_case(h, lhs, rhs) {
		return TOKEN_CONSTANT
	}
	if rhs - lhs >= 3 && match_at(h, rhs - 2, "_t") {
		return TOKEN_TYPE
	}
	p := lex_skip_space_at(h, rhs)
	if p < h.end && byte_at(h, p) == '(' {
		return TOKEN_FUNCTION
	}
	if is_upper(byte_at(h, lhs)) {
		return TOKEN_TYPE
	}
	return TOKEN_VARIABLE
}

// `#` counts as an operator only after the directive check in `hl_c`
c_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Return 1 with `h.ptr` at a `/*` that the directive bytes [p,`h.ptr`) leave open, 2 at a `//`.
c_directive_comment :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	r: u32
	rhs := h.ptr
	end := h.end
	h.end = rhs
	for {
		p = lex_find_either(h, p, '/', '"')
		if p >= rhs {
			break
		}
		c := byte_at(h, p + 1) if p + 1 < rhs else 0
		if byte_at(h, p) == '"' {
			p = lex_find_byte(h, p + 1, '"') + 1
			continue
		}
		r = u32(c == '/') << 1
		if r != 0 {
			break
		}
		p += 1
		if c != '*' {
			continue
		}
		h.ptr = p + 1
		scan_block_comment_end(h)
		if h.ptr < p + 3 || !match_at(h, h.ptr - 2, "*/") {
			h.end = end
			h.ptr = p - 1
			return 1
		}
		p = h.ptr
	}
	h.end = end
	h.ptr = rhs
	return r
}

// `skip` is 0 at a chunk start that resumes a splice. Returns `hl`+256 when the chunk ends in a splice.
c_line_comment :: proc(h: ^Lexer, lhs, hl: u32, skip: bool) -> u32 {
	skip := skip
	for {
		if skip {
			if h.ptr < h.end {
				h.ptr += u32(byte_at(h, h.ptr) == '\r')
				h.ptr += u32(h.ptr < h.end && byte_at(h, h.ptr) == '\n')
			}
			if h.ptr >= h.end {
				emit(h, hl, lhs, h.ptr)
				return hl | 256
			}
		}
		skip = true
		scan_to_line_end(h)
		if h.ptr <= lhs || byte_at(h, h.ptr - 1) != '\\' {
			break
		}
	}
	emit(h, hl, lhs, h.ptr)
	return 0
}

c_line_comment_from :: proc(h: ^Lexer, hl: u32) -> u32 {
	lex_line_comment(h, 2, hl)
	return c_line_comment(h, h.ptr, hl, true) if byte_at(h, h.ptr - 1) == '\\' else 0
}

c_directive :: proc(h: ^Lexer, lhs: u32) {
	h.ptr = lhs + 1
	scan_to_line_end(h)
	open := c_directive_comment(h, lhs)
	if !lex_emit_include_directive(h, lhs, h.ptr) {
		emit(h, TOKEN_PREPROC, lhs, h.ptr)
	}
	if open == 1 {
		lex_block_comment(h, 2, TOKEN_COMMENT)
	}
}

c_number :: proc(h: ^Lexer) {
	lex_scan_hex_number(h, false)
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if c == '\'' {
			if !is_ident_continue(byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0) {
				break
			}
		} else if c != '.' {
			break
		}
		h.ptr += 1
		lex_scan_number_body(h, false)
	}
}

// Saved when a chunk ends and loaded when the next one starts.
C_Carry :: struct #packed {
	str_cont: u32,
}

// Saved when the main loop stops inside a long line.
C_Locals :: struct #packed {
	str_cont: u32,
	stream_root: bool,
}

hl_c :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_C)
	// the quote of a string the previous chunk left open at an escaped line
	// break, or 0: it resumes with C escape rules (`lex_c_string_resume`)
	str_cont: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, C_Locals)^
		str_cont = saved.str_cont
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.c
			str_cont = saved.str_cont
		}
		// 256 + token: a `//` comment spliced onto this line
		str_cont = c_line_comment(h, h.ptr, str_cont & 255, false) if str_cont >= 256 else lex_c_string_resume(h,
			str_cont)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, C_Locals)^ = {str_cont = str_cont, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// whitespace gaps
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		c3 := byte_at(h, h.ptr + 2) if h.ptr + 2 < h.end else 0
		// comments
		if c == '/' && c2 == '/' {
			str_cont = c_line_comment_from(h, TOKEN_COMMENT_DOC if c3 == '/' || c3 == '!' else TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '*' || c3 == '!' else TOKEN_COMMENT)
			continue
		}
		// A `#` that opens its line starts a directive, which occupies the
		// physical line. Anywhere else - `#` stringify and `##` paste on a
		// macro's continuation lines - it is an operator (see `c_is_op`).
		if c == '#' {
			if lex_line_byte_before(h, lhs) == 0 {
				c_directive(h, lhs)
				continue
			}
		}
		// strings and character literals
		if c == '"' || c == '\'' {
			str_cont = lex_c_string(h, TOKEN_STRING)
			continue
		}
		// identifiers, including C literal prefixes
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			// the byte after the name; the input slack keeps the read safe
			c2 = byte_at(h, h.ptr)
			if h.ptr < h.end && (rhs - lhs == 1 && in_set(c, {'L', 'U', 'u'}) ||
				rhs - lhs == 2 && match_at(h, lhs, "u8")) && (c2 == '"' || c2 == '\'') {
				emit(h, TOKEN_STRING, lhs, rhs)
				str_cont = lex_c_string(h, TOKEN_STRING)
				continue
			}
			hl := c_word_hl(h, lhs, rhs)
			emit(h, hl, lhs, rhs)
			continue
		}
		// numeric preprocessing tokens
		if is_digit(c) || c == '.' && is_digit(c2) {
			c_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// brackets and delimiters
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', '.', ':', ';'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// operators: consume at most one compound operator so a following
		// slash remains available to open a comment.
		if c_is_op(c) {
			h.ptr += 1
			// `c2` and `c3` are 0 past `h.end`, which no test below matches
			if c2 == '=' || c == c2 && in_set(c, {'&', '+', '-', '<', '>', '|'}) || c == '-' && c2 == '>' {
				h.ptr += 1
				if (c == '<' || c == '>') && c3 == '=' {
					h.ptr += 1
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		// Unknown bytes are plain, but batch a run until the next byte class.
		h.ptr += 1
		for h.ptr < h.end {
			c = byte_at(h, h.ptr)
			if is_ident_start(c) || is_digit(c) || c_is_op(c) || c == '"' || c == '\'' || is_space(c) {
				break
			}
			h.ptr += 1
		}
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.c, C_Carry{str_cont = str_cont})
		h.stream_depth = false
	}
}
