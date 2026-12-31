// Ported from pierre/packages/highlights/src/langs/bicep.wat (Apache-2.0)
#+private
package highlights

// Bits 8 and up queue the next declaration words, four bits each: 1 a name, 2
// a type, 3 a resource type string, 4 a type name, 5 a function name.
bicep_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 8448, "param output"},
	{TOKEN_KEYWORD_DECLARATION + 12544, "resource module"},
	{TOKEN_KEYWORD_DECLARATION + 256, "var metadata"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "type"},
	{TOKEN_KEYWORD_DECLARATION + 1280, "func"},
	{TOKEN_KEYWORD_IMPORT, "import using extension extends from"},
	{TOKEN_KEYWORD_CONTROL, "for in if"},
	{TOKEN_KEYWORD, "existing targetScope assert with as"},
	{TOKEN_TYPE_BUILTIN, "string int bool object array any"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
bicep_words_init :: proc "contextless" () {
	keyword_table_init(&bicep_words)
}

// Returns 1 past the closing quote, 2 past a `${`, 0 at a line break or `h.end`.
// `nested` keeps `${` plain, so one depth suffices. Shared with gherkin.
bicep_string_body :: proc(h: ^Lexer, q, seg, hl, nested: u32) -> u32 {
	seg := seg
	status: bool
	for {
		stop := scan_find_special(h, h.ptr, h.end, q, true, true)
		h.ptr = scan_find_special(h, h.ptr, stop, '$', false, false)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == q {
			h.ptr += 1
			status = true
			break
		}
		if c == '\\' {
			// a backslash before a line break stays in the string, which ends there
			c = byte_in_range(h, h.ptr + 1)
			if in_set(c, {'\n', '\r'}) {
				h.ptr += 1
				break
			}
			emit(h, hl, seg, h.ptr)
			seg = lex_escape_end(h, h.ptr)
			if c == 'u' && byte_in_range(h, h.ptr + 2) == '{' {
				seg = scan_hex_run(h, h.ptr + 3, 6)
				if byte_in_range(h, seg) == '}' {
					seg += 1
				}
			}
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, seg)
			h.ptr = seg
			continue
		}
		if c != '$' {
			break
		}
		if nested == 0 && byte_in_range(h, h.ptr + 1) == '{' {
			emit(h, hl, seg, h.ptr)
			seg = h.ptr
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, seg, h.ptr)
			return 2
		}
		h.ptr += 1
	}
	emit(h, hl, seg, h.ptr)
	return u32(status)
}

// Saved when a chunk ends and loaded when the next one starts.
Bicep_Carry :: struct #packed {
	interp, expect: u32,
	head, member: bool,
}

// Saved when the main loop stops inside a long line.
Bicep_Locals :: struct #packed {
	interp, expect: u32,
	head, member, stream_root: bool,
}

// `interp`: braces open inside a `${`. `expect`: queued declaration words.
// `head`: 1 at a line start or after `{` or `,`, where `name:` is a key.
hl_bicep :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BICEP)
	interp, expect: u32
	head, member, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Bicep_Locals)^
		interp = saved.interp
		expect = saved.expect
		head = saved.head
		member = saved.member
		stream_root = saved.stream_root
	} else {
		head = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.bicep
			interp = saved.interp
			expect = saved.expect
			head = saved.head
			member = saved.member
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Bicep_Locals)^ = {interp = interp, expect = expect, head = head, member = member,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			head = true
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		at_head := head
		head = false
		if c == '/' {
			if c2 == '/' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			if c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT)
				continue
			}
		}
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_PREPROC)
			continue
		}
		g: u32
		hl: u32
		if c == '\'' {
			h.ptr = lhs + 1
			if c2 == '\'' && byte_in_range(h, lhs + 2) == '\'' {
				h.ptr = lhs + 3
				g = 0
				for {
					h.ptr = lex_find_byte(h, h.ptr, '\'')
					if h.ptr >= h.end {
						break
					}
					h.ptr += 1
					if byte_in_range(h, h.ptr) != '\'' {
						continue
					}
					if byte_in_range(h, h.ptr + 1) != '\'' {
						continue
					}
					h.ptr += 2
					g = 1
					break
				}
				emit(h, TOKEN_STRING, lhs, h.ptr)
				if g == 0 {
					stream_set_fixed32(h, 0x272727, 3, TOKEN_STRING)
				}
				expect = 0
				continue
			}
			hl = TOKEN_STRING_SPECIAL if (expect & 15) == 3 else TOKEN_STRING
			expect = expect >> 4
			if bicep_string_body(h, '\'', lhs, hl, interp) == 2 {
				interp = 1
			}
			continue
		}
		if c == '@' {
			h.ptr = lhs + 1
			scan_ident_run(h, '.')
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			pc := byte_in_range(h, lex_skip_space_at(h, rhs))
			g = expect & 15
			expect = expect >> 4
			hl = TOKEN_FUNCTION_DEFINITION if g == 5 else (TOKEN_TYPE if g == 2 ||
				g == 4 else (TOKEN_PROPERTY if member else TOKEN_VARIABLE))
			if at_head && pc == ':' {
				hl = TOKEN_PROPERTY
			} else if !member {
				g = keyword_value(h, &bicep_words, lhs, rhs)
				if i32(g) >= 0 {
					hl = g & 255
					if g > 255 {
						expect = g >> 8
					}
				}
			}
			// not `if (...)` or a declared function's name
			if pc == '(' && hl != TOKEN_KEYWORD_CONTROL && hl != TOKEN_FUNCTION_DEFINITION {
				hl = TOKEN_FUNCTION
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		member = false
		expect = 0
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			head = c == '{'
			if interp != 0 {
				if c == '{' {
					interp += 1
				}
				if c == '}' {
					interp -= 1
					if interp == 0 {
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						interp = u32(bicep_string_body(h, '\'', h.ptr, TOKEN_STRING, 0) == 2)
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ',' || c == ':' {
			head = c == ','
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if c == '.' {
			member = true
			if c2 == '?' {
				h.ptr = lhs + 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				continue
			}
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '|', '~'}) {
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '|', '~'}) {
					break
				}
				if c == '/' {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.bicep,
			Bicep_Carry{interp = interp, expect = expect, head = head, member = member})
		h.stream_depth = false
	}
}
