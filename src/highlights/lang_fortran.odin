// Ported from pierre/packages/highlights/src/langs/fortran.wat (Apache-2.0)
#+private
package highlights

Fortran_State :: struct {
	// 1 while lexing the fixed-form dialect (`fortran-fixed-form`: .f, .for,
	// and .f77 sources), where any C or c in column one opens a comment line;
	// 0 for free-form source, where only a C set apart from its text does.
	// Every entry point sets it, so streamed chunks and fence bodies never
	// inherit another run's form.
	fortran_fixed: bool,
	// The real `h.end` while a fixed-form line is cut at column 72, else 0.
	// The line break or the cut point restores it.
	fortran_cut: u32,
}

fortran_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if then else elseif endif do enddo while concurrent select case endselect elsewhere " +
		"endwhere forall endforall cycle exit stop error return goto go to continue call associate " +
		"block default"},
	{TOKEN_KEYWORD_DECLARATION + 256, "function subroutine entry"},
	{TOKEN_KEYWORD_DECLARATION + 512, "program module submodule"},
	// capture 3 turns a pending `module` capture into a procedure name
	{TOKEN_KEYWORD_DECLARATION + 768, "procedure"},
	{TOKEN_KEYWORD_IMPORT + 512, "use"},
	{TOKEN_KEYWORD_IMPORT, "include import only"},
	{TOKEN_TYPE_BUILTIN, "integer real complex logical character double precision"},
	{TOKEN_KEYWORD_DECLARATION,
		"type class interface abstract extends generic enum enumerator implicit none parameter " +
		"dimension allocatable pointer target intent optional save external intrinsic public " +
		"private protected volatile asynchronous value common equivalence data namelist recursive " +
		"pure elemental impure contiguous bind result"},
	{TOKEN_KEYWORD,
		"end contains endfunction endsubroutine endprogram endmodule endtype endinterface endblock " +
		"in out inout kind len format"},
	{TOKEN_FUNCTION,
		"allocate deallocate nullify print read write open close flush rewind backspace wait sin " +
		"cos sqrt abs max min sum size shape allocated associated present trim reshape matmul"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_KEYWORD_OPERATOR, "and or not eq ne lt le gt ge eqv neqv"},
}}

@(init, private = "file")
fortran_words_init :: proc "contextless" () {
	keyword_table_init(&fortran_words)
}

// These words share the table hash's prefix, suffix, and length.
fortran_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	if rhs - lhs == 5 && match_at(h, lhs, "where") {
		return TOKEN_KEYWORD_CONTROL
	}
	if rhs - lhs == 7 && (match_at(h, lhs, "inquire") || match_at(h, lhs, "endfile")) {
		return TOKEN_FUNCTION
	}
	return keyword_value(h, &fortran_words, lhs, rhs)
}

// Classifies the fixed-form line at `p` when the previous line left a
// string open: 1 when columns one to five are blank and column six holds
// a continuation marker (any character but blank or 0), 2 for a comment
// line (C, c, * or ! in column one), 3 for a blank line, and 0 for an
// ordinary statement line (also for a blank line when no string is open),
// 4 for a `0` in column six, which starts a statement like a blank.
// It also cuts `h.end` at column 72 of the line at `base`.
fortran_fixed_line_kind :: proc(h: ^Lexer, p, base, open: u32) -> u32 {
	base := base
	base += 72
	if h.fortran_cut == 0 && base < h.end {
		h.fortran_cut = h.end
		if (byte_at(h, base) & 0xc0) == 0x80 {
			base = utf8_span_end(h, base, h.end)
		}
		h.end = base
	}
	c := byte_in_range(h, p)
	if in_set(c, {'!', '*', 'C', 'c'}) {
		return 2
	}
	if p + 5 < h.end && match_at(h, p, "     ") {
		c = byte_at(h, p + 5)
		if c == '0' {
			return 4
		}
		if c != 0 && !is_space(c) {
			return 1
		}
	}
	if open != 2 {
		return 0
	}
	c = byte_in_range(h, lex_skip_space_at(h, p))
	return 3 if c == 0 || is_newline(c) else 0
}

// Saved when a chunk ends and loaded when the next one starts.
Fortran_Impl_Carry :: struct #packed {
	column, expect, quote, continued: u32,
	member: bool,
}

// Saved when the main loop stops inside a long line.
Fortran_Impl_Locals :: struct #packed {
	col_base, expect, quote, continued: u32,
	member, stream_root: bool,
}

// Column position recognizes traditional fixed-form comments: column zero
// of the current line sits at `col_base`, and `column` carries the column
// across chunks. Quoted text
// carries only its quote and continuation flag, never an input pointer.
// The continuation flag is 1 after a free-form `&` inside a string and 2
// after a fixed-form line ended inside a string, where the next line's
// column six decides whether the string goes on; 3 at any other fixed-form
// line start, where column six may hold a continuation marker.
hl_fortran_impl :: proc(h: ^Lexer) {
	col_base, column, expect: u32
	member: bool
	quote, continued: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Fortran_Impl_Locals)^
		col_base = saved.col_base
		expect = saved.expect
		member = saved.member
		quote = saved.quote
		continued = saved.continued
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.fortran_impl
			column = saved.column
			expect = saved.expect
			member = saved.member
			quote = saved.quote
			continued = saved.continued
		}
		col_base = h.ptr - column
		if h.fortran_fixed && (column | continued) == 0 {
			continued = 3
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Fortran_Impl_Locals)^ = {col_base = col_base, expect = expect, member = member,
				quote = quote, continued = continued, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs: u32
		if h.ptr >= h.end {
			if h.fortran_cut == 0 {
				break
			}
			h.end = h.fortran_cut
			h.fortran_cut = 0
			lhs = h.ptr
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			lex_line_comment(h, 0, TOKEN_COMMENT)
			continue
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		n: u32
		// A fixed-form line after an unterminated string: a nonblank, non-zero
		// column six continues the statement, so the string resumes at column
		// seven. Comment and blank lines in between leave the question open;
		// any other line means the string ended with the previous one.
		if continued >= 2 {
			n = fortran_fixed_line_kind(h, lhs, col_base, continued)
			if n == 1 {
				h.ptr = lhs + 5
				emit_gap(h, lhs, h.ptr)
				lhs = h.ptr
				h.ptr = utf8_span_end(h, lhs + 1, h.end)
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				continued = 0
				continue
			}
			if n != 2 {
				expect = 0
			}
			if n == 4 {
				h.ptr = lhs + 5
				emit_gap(h, lhs, h.ptr)
				h.ptr = lhs + 6
				emit(h, TOKEN_NONE, lhs + 5, h.ptr)
				quote = 0
				continued = 0
				continue
			}
			if continued == 3 {
				continued = 0
				if n == 2 && c != '!' {
					lex_line_comment(h, 1, TOKEN_COMMENT)
					continue
				}
			} else {
				if n == 2 {
					lex_line_comment(h, 1, TOKEN_COMMENT)
					continue
				}
				if n == 0 {
					quote = 0
					continued = 0
				}
			}
		}
		if is_newline(c) {
			if h.fortran_cut != 0 {
				h.end = h.fortran_cut
				h.fortran_cut = 0
			}
			h.ptr = lhs + 1
			emit_gap(h, lhs, h.ptr)
			col_base = h.ptr
			member = false
			// A string or a capture still open at a fixed-form line end may resume
			// on a column-six continuation line; the next line start decides.
			if h.fortran_fixed {
				if continued == 0 {
					continued = 2 if quote != 0 else 3
				}
			} else {
				// bits 4-7 copy the capture after an `&`, so it survives the line break
				expect = expect >> 4
				if continued == 0 {
					quote = 0
				}
			}
			continue
		}
		if (u32(is_space(c)) & (u32(quote == 0) | continued)) != 0 {
			h.ptr = lex_skip_space_at(h, lhs)
			if h.ptr == lhs {
				h.ptr = lhs + 1
			}
			emit_gap(h, lhs, h.ptr)
			continue
		}
		if ((u32(quote == 0) | continued) & u32(c == '!')) != 0 {
			lex_line_comment(h, 1, TOKEN_PREPROC if c2 == '$' else TOKEN_COMMENT)
			continue
		}
		if (continued & u32(c == '&')) != 0 {
			h.ptr = lhs + 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continued = 0
			continue
		}
		p: u32
		if quote != 0 {
			continued = 0
			for h.ptr < h.end {
				c = byte_at(h, h.ptr)
				if is_newline(c) {
					break
				}
				if c == quote {
					h.ptr += 1
					if byte_in_range(h, h.ptr) == quote {
						h.ptr += 1
					} else {
						quote = 0
						break
					}
				} else {
					if c == '&' {
						p = lex_skip_space_at(h, h.ptr + 1)
						c2 = byte_in_range(h, p)
						if p >= h.end || in_set(c2, {'\n', '\r', '!'}) {
							emit(h, TOKEN_STRING, lhs, h.ptr)
							lhs = h.ptr
							h.ptr += 1
							emit(h, TOKEN_OPERATOR, lhs, h.ptr)
							lhs = h.ptr
							continued = 1
							break
						}
					}
					h.ptr += 1
				}
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			continue
		}
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_PREPROC)
			continue
		}
		if c == '"' || c == '\'' {
			quote = c
			h.ptr = lhs + 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			continue
		}
		// BOZ literals use a radix letter followed by either quote style.
		if in_set(c, {'B', 'O', 'Z', 'b', 'o', 'z'}) && (c2 == '"' || c2 == '\'') {
			h.ptr = lhs + 1
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			lex_raw_string(h, c2, false, TOKEN_NUMBER)
			continue
		}
		hl: u32
		if c == '.' && is_ident_start(c2) {
			p = lhs + 1
			h.ptr = p
			scan_ident_run(h, '_')
			n = lex_lower_copy(h, p, h.ptr, LOWER_SCRATCH)
			hl = fortran_word_hl(h, LOWER_SCRATCH, LOWER_SCRATCH + n)
			if hl != TOKEN_BOOLEAN {
				hl = TOKEN_KEYWORD_OPERATOR
			}
			if byte_in_range(h, h.ptr) == '.' {
				h.ptr += 1
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			// D exponents, kind suffixes, and a trailing decimal point are
			// Fortran numbers; a following .operator. stays separate.
			p = 0
			for h.ptr < h.end {
				c = byte_at(h, h.ptr)
				c2 = byte_in_range(h, h.ptr + 1)
				n = byte_in_range(h, h.ptr + 2)
				if !is_ident_continue(c) && (c != '.' ||
					is_ident_start(c2) && c2 != '_' && (!in_set(c2, {'D', 'E', 'Q', 'd', 'e', 'q'}) ||
						!is_digit(n) && !in_set(n, {'+', '-'}))) && (!in_set(c, {'+', '-'}) ||
					!in_set(p, {'D', 'E', 'Q', 'd', 'e', 'q'})) {
					break
				}
				p = c
				h.ptr += 1
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			n = lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
			kind := fortran_word_hl(h, LOWER_SCRATCH, LOWER_SCRATCH + n)
			hl = TOKEN_VARIABLE
			if member {
				hl = TOKEN_PROPERTY
			} else if i32(kind) >= 0 {
				hl = kind & 255
				kind = kind >> 8
				if kind != 0 {
					expect = u32(expect != 0) if kind == 3 else kind
				}
			} else if expect != 0 {
				hl = TOKEN_FUNCTION_DEFINITION if (expect & 15) == 1 else TOKEN_NAMESPACE
				expect = 0
			} else if byte_in_range(h, lex_skip_space_at(h, rhs)) == '(' {
				hl = TOKEN_FUNCTION
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_NONE
		if in_set(c, {'(', ')', '[', ']'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if in_set(c, {',', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'%', '&', '*', '+', '-', '/', '<', '=', '>'}) {
			hl = TOKEN_OPERATOR
			if c == '&' {
				expect = (expect & 15) * 17
			}
		}
		member = c == '%'
		emit(h, hl, lhs, h.ptr)
	}
	column = h.ptr - col_base
	if stream_root {
		checkpoint_save(h, &h.checkpoints.fortran_impl,
			Fortran_Impl_Carry{column = column, expect = expect, member = member, quote = quote, continued = continued})
		h.stream_depth = false
	}
}

// The entry points: free-form Fortran, and the fixed-form dialect that
// shares its lexer but accepts column-one comment markers without a
// following blank.
hl_fortran :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_FORTRAN_FREE_FORM)
	h.fortran_fixed = false
	h.fortran_cut = 0
	hl_fortran_impl(h)
}

hl_fortran_fixed :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_FORTRAN_FIXED_FORM)
	h.fortran_fixed = true
	h.fortran_cut = 0
	hl_fortran_impl(h)
}
