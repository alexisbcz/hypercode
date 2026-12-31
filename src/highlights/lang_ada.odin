// Ported from pierre/packages/highlights/src/langs/ada.wat (Apache-2.0)
#+private
package highlights

// Lowercase words. Bits 8-10 capture the next name: 1 a routine, 2 a package,
// 3 a type, 4 `with`/`use` units. Bit 11 keeps a capture armed (`in out`).
// Bit 12: a tick after the word starts an attribute. `range` collides with
// `raise` and is matched directly.
ada_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if then elsif else case when loop while for exit return goto raise select accept abort " +
		"delay terminate reverse do until"},
	{TOKEN_KEYWORD_DECLARATION + 256, "procedure function entry"},
	{TOKEN_KEYWORD_DECLARATION + 512, "package"},
	{TOKEN_KEYWORD_DECLARATION + 768, "type subtype task protected"},
	{TOKEN_KEYWORD_IMPORT + 1024, "with use"},
	{TOKEN_KEYWORD_DECLARATION + 2048, "body constant aliased access"},
	{TOKEN_KEYWORD + 2048, "in out"},
	{TOKEN_KEYWORD_OPERATOR + 2048, "not"},
	{TOKEN_CONSTANT_BUILTIN + 2048, "null"},
	{TOKEN_KEYWORD + 6144, "all"},
	{TOKEN_KEYWORD_DECLARATION,
		"declare record array private limited tagged abstract interface overriding renames generic " +
		"separate synchronized exception pragma"},
	{TOKEN_KEYWORD, "is begin end of digits delta at others some"},
	{TOKEN_KEYWORD_OPERATOR, "and or xor mod rem abs new"},
	{TOKEN_TYPE_BUILTIN + 4096,
		"integer natural positive float long_float long_integer boolean character string " +
		"wide_character wide_string duration"},
	{TOKEN_BOOLEAN + 4096, "true false"},
}}

@(init, private = "file")
ada_words_init :: proc "contextless" () {
	keyword_table_init(&ada_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Ada_Carry :: struct #packed {
	expect, prev: u32,
}

// Saved when the main loop stops inside a long line.
Ada_Locals :: struct #packed {
	expect, prev: u32,
	stream_root: bool,
}

// `expect`: the pending capture, or 3 after `:`. `prev`, for a tick: 0 at a
// clause start, 1 after a name or `)` (attribute), 2 else (character).
hl_ada :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ADA)
	expect, prev: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Ada_Locals)^
		expect = saved.expect
		prev = saved.prev
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.ada
			expect = saved.expect
			prev = saved.prev
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Ada_Locals)^ = {expect = expect, prev = prev, stream_root = stream_root}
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
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		last := prev
		prev = 2
		if c == '-' && c2 == '-' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			prev = last
			continue
		}
		if c == '"' {
			lex_raw_string(h, '"', false, TOKEN_STRING)
			expect = 0
			continue
		}
		hl: u32
		if c == '\'' {
			h.ptr = lhs + 1
			if last == 1 {
				if is_ident_start(c2) {
					scan_ident_run(h, '_')
					prev = 1
					hl = TOKEN_ATTRIBUTE
				} else {
					hl = TOKEN_OPERATOR
				}
			} else {
				p := utf8_span_end(h, lhs + 2, h.end)
				hl = TOKEN_NONE
				if byte_in_range(h, p) == '\'' && !in_set(c2, {'\n', '\r'}) {
					h.ptr = p + 1
					hl = TOKEN_STRING
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			if byte_in_range(h, h.ptr) == '#' {
				based_done: {
					for {
						h.ptr += 1
						c = byte_in_range(h, h.ptr)
						if !is_hex(c) && c != '_' && c != '.' {
							break
						}
					}
					if c != '#' {
						break based_done
					}
					h.ptr += 1
					lex_scan_number_body(h, false)
				}
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// an identifier start other than `$`
		if c >= 0x80 || is_letter(c) || c == '_' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
			kind := keyword_value(h, &ada_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
			if n == 5 && match_at(h, LOWER_SCRATCH, "rang") && byte_at(h, LOWER_SCRATCH + 4) == 'e' {
				kind = TOKEN_KEYWORD
			}
			if i32(kind) >= 0 {
				hl = kind & 255
				if (kind & 2048) == 0 {
					expect = (kind >> 8) & 7
				}
				// `with` and `use` open a clause only at its start, not in `new T with record`
				if expect == 4 && last != 0 {
					expect = 0
					hl = TOKEN_KEYWORD
				}
				prev = 1 if (kind & 4096) != 0 else 2
			} else {
				c = byte_in_range(h, lex_skip_space_at(h, rhs))
				hl = TOKEN_FUNCTION if c == '(' else TOKEN_VARIABLE
				if expect != 0 {
					hl = TOKEN_NAMESPACE if c == '.' ||
						(expect & 1) == 0 else (TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE)
					if c != '.' && expect != 4 {
						expect = 0
					}
				}
				prev = 1
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if c == '<' && c2 == '<' {
			h.ptr = lhs + 2
			scan_ident_run(h, '_')
			if h.ptr > lhs + 2 && byte_in_range(h, h.ptr) == '>' && byte_in_range(h, h.ptr + 1) == '>' {
				h.ptr += 2
				emit(h, TOKEN_LABEL, lhs, h.ptr)
				continue
			}
			h.ptr = lhs
		}
		// punctuation ends a capture, except `,` and `.` in a `with` clause or name
		if expect != 4 || c == ';' {
			if c != '.' {
				expect = 0
			}
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if in_set(c, {'(', ')', '[', ']'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == ')' || c == ']' {
				prev = 1
			}
		}
		if in_set(c, {',', '.', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c == ';' {
				prev = 0
			}
			if c == ':' && c2 == '=' || c == '.' && c2 == '.' {
				h.ptr = lhs + 2
				hl = TOKEN_OPERATOR
			} else if c == ':' {
				expect = 3
			}
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '|'}) {
			hl = TOKEN_OPERATOR
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '|'}) {
					break
				}
				if c == '-' && byte_in_range(h, h.ptr + 1) == '-' {
					break
				}
				h.ptr += 1
			}
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.ada, Ada_Carry{expect = expect, prev = prev})
		h.stream_depth = false
	}
}
