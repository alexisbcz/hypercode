// Ported from pierre/packages/highlights/src/langs/nsis.wat (Apache-2.0)
#+private
package highlights

// Words are looked up lowercase. The high byte names the kind of the next
// word: 1 a function definition, 2 a function, 3 a label, 4 a variable,
// 5 a define. Preprocessor words count only after `!`, and LogicLib words
// (6) only inside `${...}`.
nsis_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION, "section sectionend sectiongroup sectiongroupend functionend pageex pageexend"},
	{TOKEN_KEYWORD_DECLARATION + 256, "function"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "var"},
	{TOKEN_KEYWORD_CONTROL + 768, "goto"},
	{TOKEN_KEYWORD_CONTROL + 512, "call"},
	{TOKEN_KEYWORD_CONTROL, "return abort quit"},
	{TOKEN_KEYWORD_CONTROL + 1536,
		"if elseif else endif unless andif orif while endwhile do loop loopuntil loopwhile dowhile " +
		"dountil for foreach next exitfor exitdo exitwhile break continue select case caseelse " +
		"endselect switch default endswitch"},
	{TOKEN_PREPROC + 1280, "define undef ifdef ifndef"},
	{TOKEN_PREPROC + 256, "macro"},
	{TOKEN_PREPROC + 512, "insertmacro"},
}}

@(init, private = "file")
nsis_words_init :: proc "contextless" () {
	keyword_table_init(&nsis_words)
}

nsis_lookup :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	return keyword_value(h, &nsis_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
}

// The end of the `$` form at `p`: `$\n` and `$$` escapes, `${define}`,
// `$(langstring)`, or `name`. A lone `$` ends at `p` + 1.
nsis_dollar_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	c := byte_in_range(h, p + 1)
	if c == '{' || c == '(' {
		// the closing byte: `{` + 2 is `}`, `(` + 1 is `)`
		c += (2 if c == '{' else 1)
		p = scan_find3(h, p + 2, c, '\n', '\r')
		return p + u32(byte_in_range(h, p) == c)
	}
	if c == '$' {
		return p + 2
	}
	if c == '\\' {
		c = byte_in_range(h, p + 2)
		return p + (3 if in_set(c, {'"', '\'', '`', 'n', 'r', 't'}) else 1)
	}
	h.ptr = p + 1
	scan_ident_run(h, '_')
	return h.ptr
}

// The kind of the `$` form [`p`,`e`) outside `${...}` names.
nsis_dollar_kind :: proc(h: ^Lexer, p: u32) -> u32 {
	c := byte_at(h, p + 1)
	if c == '\\' || c == '$' {
		return TOKEN_STRING_ESCAPE
	}
	return TOKEN_CONSTANT if c == '(' else TOKEN_VARIABLE
}

// A one-line string in any of the three quotes, with `$` forms inside.
nsis_string :: proc(h: ^Lexer) {
	seg := h.ptr
	q := byte_at(h, seg)
	h.ptr = seg + 1
	for {
		p := scan_find3(h, h.ptr, q, '$', '\n')
		h.ptr = p
		if p >= h.end {
			break
		}
		if byte_at(h, p) == q {
			h.ptr = p + 1
			break
		}
		if byte_at(h, p) == '\n' {
			// leave the CR of a CRLF out of the string
			h.ptr = p - u32(p > seg && byte_at(h, p - 1) == '\r')
			break
		}
		e := nsis_dollar_end(h, p)
		if e > p + 1 {
			emit(h, TOKEN_STRING, seg, p)
			emit(h, TOKEN_CONSTANT if byte_at(h, p + 1) == '{' else nsis_dollar_kind(h, p), p, e)
			seg = e
		}
		h.ptr = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
}

// Saved when a chunk ends and loaded when the next one starts.
Nsis_Carry :: struct #packed {
	pos: bool,
	expect: u32,
}

// Saved when the main loop stops inside a long line.
Nsis_Locals :: struct #packed {
	pos, stream_root: bool,
	expect: u32,
}

// `pos` is 0 at a statement start. `expect` holds the kind code of the next
// word (see `nsis_words`). A `\` before a line break consumes the break, so
// the next line continues the statement.
hl_nsis :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_NSIS)
	pos: bool
	expect: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Nsis_Locals)^
		pos = saved.pos
		expect = saved.expect
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.nsis
			pos = saved.pos
			expect = saved.expect
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Nsis_Locals)^ = {pos = pos, expect = expect, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			pos = false
			expect = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if in_set(c, {'#', ';'}) {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '\\' && in_set(c2, {'\n', '\r'}) {
			h.ptr = lex_escape_end(h, lhs)
			emit(h, TOKEN_OPERATOR, lhs, lhs + 1)
			emit_gap(h, lhs + 1, h.ptr)
			continue
		}
		hl := u32(pos)
		pos = true
		if in_set(c, {'"', '\'', '`'}) {
			nsis_string(h)
			continue
		}
		v: u32
		if c == '$' {
			h.ptr = nsis_dollar_end(h, lhs)
			if c2 == '{' {
				v = nsis_lookup(h, lhs + 2, h.ptr - u32(byte_at(h, h.ptr - 1) == '}'))
				hl = TOKEN_KEYWORD_CONTROL if (v & 255) == TOKEN_KEYWORD_CONTROL else (TOKEN_CONSTANT if hl != 0 else TOKEN_FUNCTION)
			} else {
				hl = nsis_dollar_kind(h, lhs) if h.ptr > lhs + 1 else TOKEN_NONE
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if c == '/' && is_name_start(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_VARIABLE_PARAMETER, lhs, h.ptr)
			continue
		}
		if c == '!' && is_name_start(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			v = nsis_lookup(h, lhs + 1, h.ptr)
			if (v & 255) == TOKEN_PREPROC {
				expect = v >> 8
			}
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_name_start(c) || c == '.' && is_name_start(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '.')
			if expect != 0 {
				hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else (TOKEN_FUNCTION if expect == 2 else (TOKEN_LABEL if expect == 3 else (TOKEN_VARIABLE if expect == 4 else TOKEN_CONSTANT)))
				expect = 0
			} else if hl != 0 {
				hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, h.ptr) else TOKEN_NONE
			} else {
				hl = TOKEN_FUNCTION
				c2 = byte_in_range(h, h.ptr + 1)
				if byte_in_range(h, h.ptr) == ':' {
					h.ptr += 1
					// a plug-in call `nsExec::Exec`, or a label
					if c2 == ':' {
						h.ptr += 1
						scan_ident_run(h, '_')
					} else {
						hl = TOKEN_LABEL
						pos = false
					}
				} else {
					v = nsis_lookup(h, lhs, h.ptr)
					if i32(v) >= 0 && (v & 255) != TOKEN_PREPROC && v < 1536 {
						hl = v & 255
						expect = v >> 8
					}
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_NONE
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				if c == '/' {
					break
				}
				h.ptr += 1
			}
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.nsis, Nsis_Carry{pos = pos, expect = expect})
		h.stream_depth = false
	}
}
