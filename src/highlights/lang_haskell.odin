// Ported from pierre/packages/highlights/src/langs/haskell.wat (Apache-2.0)
#+private
package highlights

// Each group's value is its token; bit 8 marks `let` and `where`, which
// prime the next name as a definition.
hs_words := Keyword_Table{groups = {
	{TOKEN_BOOLEAN, "True False"},
	{TOKEN_KEYWORD_IMPORT, "module import qualified hiding"},
	{TOKEN_KEYWORD_DECLARATION, "data newtype type class instance"},
	{TOKEN_KEYWORD_CONTROL + 256, "let where"},
	// control keywords; the extension-only `rec` and `proc` are left out,
	// since both are common variable names
	{TOKEN_KEYWORD_CONTROL, "case of if then else do in deriving guard mdo"},
	// other keywords
	{TOKEN_KEYWORD, "as forall family role pattern foreign default infix infixl infixr"},
	// prelude functions
	{TOKEN_FUNCTION,
		"map fmap foldl foldr pure return print show read error undefined id const flip zip head " +
		"tail null length filter concat sequence traverse"},
}}

@(init, private = "file")
hs_words_init :: proc "contextless" () {
	keyword_table_init(&hs_words)
}

// A character literal starts at the tick `p` when a single character - an
// escape, or one code point - sits between it and a closing tick. Any other
// tick is a name quote: a promoted constructor like 'True or '[] under
// DataKinds, or a Template Haskell 'name / ''Type.
// A line break never sits inside one, so the test stays on the line - a
// stream chunk ends there.
hs_is_char_literal :: proc(h: ^Lexer, p: u32) -> bool {
	if p + 1 >= h.end {
		return false
	}
	c := byte_at(h, p + 1)
	if c == '\\' {
		return true
	}
	if is_newline(c) {
		return false
	}
	e := utf8_span_end(h, p + 2, h.end)
	return e < h.end && byte_at(h, e) == '\''
}

hs_is_symbol :: proc(c: u32) -> bool {
	return in_set(c,
		{'!', '#', '$', '%', '&', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '@', '\\', '^', '|', '~'})
}

hs_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	c := byte_in_range(h, p + 1)
	q := p + 2
	if c == 'x' {
		return scan_hex_run(h, q, 64)
	}
	if c == 'o' || is_digit(c) {
		for {
			if is_digit(byte_in_range(h, q)) {
				q += 1
			} else {
				break
			}
		}
		return q
	}
	if c == '^' && byte_in_range(h, q) - '@' <= 31 {
		return q + 1
	}
	if is_upper(c) {
		n: u32 = 2
		for {
			c = byte_in_range(h, q)
			if n != 0 && (is_upper(c) || is_digit(c)) {
				q += 1
				n -= 1
			} else {
				break
			}
		}
		return q
	}
	return lex_escape_end(h, p)
}

// `seg` starts the bytes not yet emitted as `hl`. Returns the quote when `h.end`
// follows an escaped line break (a string gap), else 0.
hs_string :: proc(h: ^Lexer, quote, hl, seg: u32) -> u32 {
	seg := seg
	status: u32
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, true)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			break
		}
		if c != '\\' {
			break
		}
		emit(h, hl, seg, h.ptr)
		seg = hs_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, seg)
		c = byte_in_range(h, h.ptr + 1)
		h.ptr = seg
		if is_space(c) {
			for {
				c = byte_in_range(h, h.ptr)
				if is_space(c) {
					h.ptr += 1
				} else {
					break
				}
			}
			status = quote if h.ptr >= h.end else 0
			if c == '\\' {
				emit(h, hl, seg, h.ptr)
				seg = h.ptr + 1
				emit(h, TOKEN_STRING_ESCAPE, h.ptr, seg)
				h.ptr = seg
			}
		}
	}
	emit(h, hl, seg, h.ptr)
	return status
}

// Returns 1 when open at `h.end`, 0 when closed, -1 with `h.ptr` unchanged when
// `h.ptr` opens none. Decided on the opener's line, so stream chunks agree.
// Keep two callers (opener and resume); inlined into `hl_haskell`
// it made JavaScriptCore 8% slower.
hs_quasi_quote :: proc(h: ^Lexer, resume: bool) -> u32 {
	p: u32
	bracket: bool
	if !resume {
		p = h.ptr
		q := p + 1
		c: u32
		for q < h.end {
			c = byte_at(h, q)
			if !is_ident_continue(c) && c != '.' && c != '\'' {
				break
			}
			q += 1
		}
		if byte_in_range(h, q) != '|' {
			return NONE
		}
		if q == p + 2 {
			c = byte_at(h, p + 1)
			if in_set(c, {'d', 'e', 'p', 't'}) {
				return NONE
			}
		}
		e := q + 1
		for {
			e = scan_find_special(h, e, h.end, ']', false, true)
			if byte_in_range(h, e) != ']' {
				break
			}
			if e > q + 1 && byte_at(h, e - 1) == '|' {
				break
			}
			bracket = true
			e += 1
		}
		if byte_in_range(h, e) != ']' {
			if bracket {
				return NONE
			}
			c = q + 1
			for {
				c = scan_find_special(h, c, e, '<', false, false)
				if c >= e {
					break
				}
				c += 1
				if byte_in_range(h, c) == '-' {
					return NONE
				}
			}
		}
		h.ptr = p + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
		emit(h, TOKEN_FUNCTION, h.ptr, q)
		h.ptr = q + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, q, h.ptr)
	}
	lhs := h.ptr
	p = h.ptr
	for {
		p = lex_find_byte(h, p, '|')
		if p >= h.end {
			break
		}
		if byte_in_range(h, p + 1) == ']' {
			emit(h, TOKEN_STRING, lhs, p)
			h.ptr = p + 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
			return 0
		}
		p += 1
	}
	h.ptr = h.end
	emit(h, TOKEN_STRING, lhs, h.ptr)
	return 1
}

// Saved when a chunk ends and loaded when the next one starts.
Haskell_Carry :: struct #packed {
	braces, open: u32,
	import_line, in_backtick, type_mode, want_function, want_type: bool,
}

// Saved when the main loop stops inside a long line.
Haskell_Locals :: struct #packed {
	braces, open: u32,
	import_line, in_backtick, line_head, type_mode, want_function, want_type, stream_root: bool,
}

hl_haskell :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HASKELL)
	braces, c, hl: u32
	import_line, in_backtick, line_head: bool
	p: u32
	type_mode, want_function, want_type: bool
	// the quote of a string continued by a gap, or 1 inside a quasi-quote
	open: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Haskell_Locals)^
		braces = saved.braces
		import_line = saved.import_line
		in_backtick = saved.in_backtick
		line_head = saved.line_head
		type_mode = saved.type_mode
		want_function = saved.want_function
		want_type = saved.want_type
		open = saved.open
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.haskell
			braces = saved.braces
			import_line = saved.import_line
			in_backtick = saved.in_backtick
			type_mode = saved.type_mode
			want_function = saved.want_function
			want_type = saved.want_type
			open = saved.open
		}
		line_head = true
		if open != 0 {
			if open == 1 {
				open = hs_quasi_quote(h, true)
			} else {
				hl = TOKEN_STRING_SPECIAL if open == 39 else TOKEN_STRING
				p = h.ptr
				for {
					c = byte_in_range(h, p)
					if is_space(c) {
						p += 1
					} else {
						break
					}
				}
				emit(h, hl, h.ptr, p)
				h.ptr = p
				if p < h.end {
					if c == '\\' {
						h.ptr = p + 1
						emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
					}
					open = hs_string(h, open, hl, h.ptr)
				}
			}
			line_head = false
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Haskell_Locals)^ = {braces = braces, import_line = import_line, in_backtick = in_backtick,
				line_head = line_head, type_mode = type_mode, want_function = want_function, want_type = want_type,
				open = open, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		// the gap crossed a line break when a CR/LF sits before the new `h.ptr`
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			line_head = true
			import_line = false
			type_mode = false
			want_function = false
			want_type = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		// every token but a comment clears the line head
		at_head := line_head
		line_head = false
		c = byte_at(h, h.ptr)
		c2 := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		if c == '{' && c2 == '-' {
			if h.ptr + 2 < h.end && byte_at(h, h.ptr + 2) == '#' {
				// a pragma closes with `#-}`, so the nested comment scan
				// finds its end and checkpoints a pragma that spans chunks
				lex_nested_block_comment(h, pack32("{-"), pack32("-}"), TOKEN_PREPROC)
			} else {
				hl = TOKEN_COMMENT
				if h.ptr + 2 < h.end && (byte_at(h, h.ptr + 2) == '|' || byte_at(h, h.ptr + 2) == '^') {
					hl = TOKEN_COMMENT_DOC
				}
				// Haskell block comments nest, unlike C-style comments.
				lex_nested_block_comment(h, pack32("{-"), pack32("-}"), hl)
			}
			line_head = at_head
			continue
		}
		not_comment: {
			if c == '-' && c2 == '-' {
				// A dash run only opens a comment when what follows is not a
				// symbol, so `-->` and `--|` stay operators while `---` does not.
				p = h.ptr
				for p < h.end {
					if byte_at(h, p) != '-' {
						break
					}
					p += 1
				}
				if p < h.end && hs_is_symbol(byte_at(h, p)) {
					break not_comment
				}
				hl = TOKEN_COMMENT
				if h.ptr + 2 < h.end {
					p = h.ptr + 2
					if p < h.end && byte_at(h, p) == ' ' {
						p += 1
					}
					if p < h.end && in_set(byte_at(h, p), {'$', '^', '|'}) {
						hl = TOKEN_COMMENT_DOC
					}
				}
				lex_line_comment(h, 2, hl)
				line_head = at_head
				continue
			}
		}
		if c == '"' {
			h.ptr += 1
			open = hs_string(h, '"', TOKEN_STRING, lhs)
			continue
		}
		if c == '\'' && hs_is_char_literal(h, h.ptr) {
			h.ptr += 1
			open = hs_string(h, '\'', TOKEN_STRING_SPECIAL, lhs)
			continue
		}
		// a name-quoting tick: the constructor or name after it lexes as usual
		if c == '\'' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		if c == '`' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			in_backtick = !in_backtick
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// `$` is an operator here, not an identifier byte as in the shared
		// predicate, so `f $ x` keeps its application operator
		if is_letter(c) || c == '_' || c >= 128 {
			// identifier bytes plus prime, which marks variants like foldl';
			// 16 bytes per step
			scan_ident_run(h, '\'')
			// the group value, or -1 for a name that is not a keyword
			g := keyword_value(h, &hs_words, lhs, h.ptr)
			hl = g & 255
			if i32(g) < 0 {
				if want_type || type_mode || import_line && is_upper(c) {
					hl = TOKEN_TYPE
				} else if is_upper(c) {
					hl = TOKEN_CONSTRUCTOR
				} else if in_backtick || at_head || want_function {
					hl = TOKEN_FUNCTION if in_backtick else TOKEN_FUNCTION_DEFINITION
				} else {
					p = lex_skip_space_at(h, h.ptr)
					hl = TOKEN_FUNCTION if p < h.end && byte_at(h, p) == '(' else TOKEN_VARIABLE
				}
			}
			emit(h, hl, lhs, h.ptr)
			if hl == TOKEN_KEYWORD_DECLARATION {
				want_type = true
			} else if hl == TOKEN_KEYWORD_IMPORT {
				import_line = true
			} else {
				want_type = false
			}
			want_function = i32(g) > 255
			continue
		}
		n: u32
		// `braces` is a stack of open brackets, one bit each with 1 for `{`,
		// so a `,` directly inside a record ends a field's type while one
		// inside a tuple type keeps it
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			if c == '[' {
				if is_ident_start(c2) {
					n = hs_quasi_quote(h, false)
					if i32(n) >= 0 {
						open = n
						continue
					}
				}
			}
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if in_set(c, {')', ']', '}'}) {
				braces = braces >> 1
			} else {
				braces = (braces << 1) | u32(c == '{')
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			if (braces & 1) != 0 {
				type_mode = false
			}
			continue
		}
		if hs_is_symbol(c) {
			for h.ptr < h.end {
				if !hs_is_symbol(byte_at(h, h.ptr)) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			n = h.ptr - lhs
			if n == 2 {
				p = load16(h, lhs)
				if p == pack32("::") {
					type_mode = true
				}
				if p == pack32("==") {
					type_mode = false
				}
			}
			if n == 1 && c == '=' {
				type_mode = false
				want_type = false
			}
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.haskell,
			Haskell_Carry{braces = braces, import_line = import_line, in_backtick = in_backtick, type_mode = type_mode, want_function = want_function, want_type = want_type, open = open})
		h.stream_depth = false
	}
}
