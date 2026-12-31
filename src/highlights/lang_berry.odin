// Ported from pierre/packages/highlights/src/langs/berry.wat (Apache-2.0)
#+private
package highlights

// Each value is the word's token; the high byte says what the next name
// is: 1 a function after `def`, 2 a type after `class`.
berry_words := Keyword_Table{groups = {
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nil"},
	{TOKEN_VARIABLE_SPECIAL, "self super"},
	{TOKEN_KEYWORD_CONTROL, "if elif else end for while do break continue return try except raise"},
	{TOKEN_KEYWORD_DECLARATION, "var static"},
	{TOKEN_KEYWORD_DECLARATION + 256, "def"},
	{TOKEN_KEYWORD_DECLARATION + 512, "class"},
	{TOKEN_KEYWORD_IMPORT, "import"},
	{TOKEN_KEYWORD, "as"},
}}

@(init, private = "file")
berry_words_init :: proc "contextless" () {
	keyword_table_init(&berry_words)
}

// Scan a string body from `h.ptr`; [`seg`,`h.ptr`) is not yet emitted. In an
// f-string (`f`) a `{` opens a field and `{{` is a literal brace. Strings
// end at a line break, and a `\` before one does not continue them.
// Returns 0 past the closing quote, 1 at a field's `{`, 2 at a line break
// or `h.end`.
berry_str_body :: proc(h: ^Lexer, q, f, seg: u32) -> u32 {
	seg := seg
	for {
		stop := scan_find_special(h, h.ptr, h.end, q, true, true)
		if f != 0 {
			p := h.ptr
			for p < stop {
				if byte_at(h, p) == '{' {
					break
				}
				p += 1
			}
			if p < stop {
				emit(h, TOKEN_STRING, seg, p)
				h.ptr = p
				if byte_in_range(h, p + 1) != '{' {
					return 1
				}
				h.ptr = p + 2
				emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
				seg = h.ptr
				continue
			}
		}
		h.ptr = stop
		if h.ptr < h.end {
			c := byte_at(h, h.ptr)
			if c == q {
				h.ptr += 1
				emit(h, TOKEN_STRING, seg, h.ptr)
				return 0
			}
			if c == '\\' {
				emit(h, TOKEN_STRING, seg, h.ptr)
				c = byte_in_range(h, h.ptr + 1)
				e := h.ptr + 1 if in_set(c, {'\n', '\r'}) else lex_c_escape_end(h, h.ptr)
				emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
				h.ptr = e
				seg = e
				continue
			}
		}
		break
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return 2
}

// Saved when a chunk ends and loaded when the next one starts.
Berry_Carry :: struct #packed {
	str, decl: u32,
	member, lambda: bool,
}

// Saved when the main loop stops inside a long line.
Berry_Locals :: struct #packed {
	str, decl: u32,
	member, lambda, stream_root: bool,
}

// `str` is the quote of the f-string whose field is open, so its `}`
// returns to the string. `decl` is 1 after `def` and 2 after `class` or a
// class name followed by `:`. `member` is 1 after `.`, and `lambda` 1 in
// the parameters of `/ a, b -> ...`.
hl_berry :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BERRY)
	c, lhs, v, hl, str, decl: u32
	member, lambda, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Berry_Locals)^
		str = saved.str
		decl = saved.decl
		member = saved.member
		lambda = saved.lambda
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.berry
			str = saved.str
			decl = saved.decl
			member = saved.member
			lambda = saved.lambda
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Berry_Locals)^ = {str = str, decl = decl, member = member, lambda = lambda,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		string_block: {
			gap := h.ptr
			scan_whitespace(h)
			if lex_gap_has_break(h, gap, h.ptr) {
				str = 0
				lambda = false
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c = byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			h.ptr = lhs + 1
			if c == '#' {
				h.ptr = lhs
				if c2 != '-' {
					lex_line_comment(h, 1, TOKEN_COMMENT)
					continue
				}
				// `#- ... -#`; the `-` of the opener cannot close it
				h.ptr = lhs + 2
				v = 0
				for {
					h.ptr = lex_find_byte(h, h.ptr, '#')
					if h.ptr >= h.end {
						break
					}
					h.ptr += 1
					v = u32(h.ptr > lhs + 3 && byte_at(h, h.ptr - 2) == '-')
					if v != 0 {
						break
					}
				}
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				if v == 0 {
					stream_set_fixed32(h, pack32("-#"), 2, TOKEN_COMMENT)
				}
				continue
			}
			v = 0
			if c == '"' || c == '\'' {
				break string_block
			}
			if c == 'f' && (c2 == '"' || c2 == '\'') {
				h.ptr = lhs + 2
				c = c2
				v = 1
				break string_block
			}
			if c == '}' && str != 0 {
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				lhs = h.ptr
				c = str
				str = 0
				v = 1
				break string_block
			}
			if is_digit(c) || c == '.' && is_digit(c2) {
				h.ptr = lhs
				lex_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				decl = 0
				member = false
				continue
			}
			p: u32
			if is_name_start(c) {
				scan_ident_run(h, '_')
				p = lex_skip_space_at(h, h.ptr)
				c2 = byte_in_range(h, p)
				v = keyword_value(h, &berry_words, lhs, h.ptr)
				classified: {
					if member {
						hl = TOKEN_FUNCTION_METHOD if c2 == '(' else TOKEN_PROPERTY
						break classified
					}
					if decl == 1 {
						hl = TOKEN_FUNCTION_DEFINITION
						break classified
					}
					if decl != 0 {
						hl = TOKEN_TYPE
						decl = u32(c2 == ':') << 1
						break classified
					}
					if lambda {
						hl = TOKEN_VARIABLE_PARAMETER
						break classified
					}
					if i32(v) >= 0 {
						hl = v & 255
						decl = v >> 8
						break classified
					}
					hl = TOKEN_VARIABLE
					if lex_is_const_case(h, lhs, h.ptr) {
						hl = TOKEN_CONSTANT
					}
					if c2 == '(' {
						hl = TOKEN_FUNCTION
					}
				}
				if hl != TOKEN_TYPE {
					if i32(v) < 256 {
						decl = 0
					}
				}
				member = false
				emit(h, hl, lhs, h.ptr)
				continue
			}
			hl = TOKEN_PUNCTUATION_BRACKET
			member = false
			emit_block: {
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					break emit_block
				}
				hl = TOKEN_PUNCTUATION_DELIMITER
				if c == ',' || c == ';' {
					break emit_block
				}
				if c == '.' {
					member = c2 != '.'
					if member {
						break emit_block
					}
					h.ptr = lhs + 2
				}
				hl = TOKEN_OPERATOR
				lambda = false
				// `/ a, b ->` opens a lambda whose names are parameters
				if c == '/' {
					p = h.ptr
					for {
						p = lex_skip_space_at(h, p)
						c2 = byte_in_range(h, p)
						if c2 == '-' {
							lambda = byte_in_range(h, p + 1) == '>'
							break
						}
						if !is_ident_continue(c2) && c2 != ',' {
							break
						}
						p += 1
					}
				}
				// a class name keeps its `:` base clause
				if c == ':' {
					break emit_block
				}
				decl = 0
			}
			if hl != TOKEN_OPERATOR {
				decl = 0
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		// a string from `lhs`, its quote in `c`, `v` set for an f-string
		if berry_str_body(h, c, v, lhs) == 1 {
			lhs = h.ptr
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			str = c
		}
		decl = 0
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.berry, Berry_Carry{str = str, decl = decl, member = member, lambda = lambda})
		h.stream_depth = false
	}
}
