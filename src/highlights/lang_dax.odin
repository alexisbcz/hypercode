// Ported from pierre/packages/highlights/src/langs/dax.wat (Apache-2.0)
#+private
package highlights

// Lowercase words. Functions such as CALCULATE are names before `(`.
dax_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION, "var define measure column table function"},
	{TOKEN_KEYWORD_CONTROL, "return"},
	{TOKEN_KEYWORD, "evaluate order by asc desc start at"},
	{TOKEN_KEYWORD_OPERATOR, "in not"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
dax_words_init :: proc "contextless" () {
	keyword_table_init(&dax_words)
}

// Saved when the main loop stops inside a long line.
Dax_Locals :: struct #packed {
	stream_root: bool,
}

// Tables are `Sales` before `[` or quoted as `'Sales Data'`; `[Column]`
// and `[Measure]` are properties. No state carries between lines.
hl_dax :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_DAX)
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Dax_Locals)^
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Dax_Locals)^ = {stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '/' && c2 == '/' || c == '-' && c2 == '-' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		// a doubled quote closes and reopens, so `"a ""b"""` stays one span
		if c == '"' {
			lex_raw_string(h, '"', true, TOKEN_STRING)
			continue
		}
		if c == '\'' {
			lex_raw_string(h, '\'', false, TOKEN_TYPE)
			continue
		}
		// `]]` escapes a bracket in a column name
		if c == '[' {
			p := lhs + 1
			for {
				p = scan_find_special(h, p, h.end, ']', false, true)
				if byte_in_range(h, p) != ']' {
					break
				}
				p += 1
				if byte_in_range(h, p) != ']' {
					break
				}
				p += 1
			}
			h.ptr = p
			emit(h, TOKEN_PROPERTY, lhs, h.ptr)
			continue
		}
		hl: u32
		// a name starts with an identifier byte other than `$`; dotted names
		// such as `STDEV.S` are functions
		if c >= 0x80 || is_letter(c) || c == '_' {
			scan_ident_run(h, '.')
			rhs := h.ptr
			n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
			v := keyword_value(h, &dax_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
			hl = TOKEN_VARIABLE
			if i32(v) >= 0 {
				hl = v
			}
			if i32(v) < 0 && byte_in_range(h, lex_skip_space_at(h, rhs)) == '(' {
				hl = TOKEN_FUNCTION
			}
			if byte_in_range(h, rhs) == '[' {
				hl = TOKEN_TYPE
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// `&&`, `||`, `<>`, `==`, and `:=`; a run stops before a comment
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
			h.ptr = lhs + 1
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				c2 = byte_in_range(h, h.ptr + 1)
				if c == '/' && (c2 == '/' || c2 == '*') || c == '-' && c2 == '-' {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if c == ',' || c == ';' {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}
