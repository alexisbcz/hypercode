// Ported from pierre/packages/highlights/src/langs/haxe.wat (Apache-2.0)
#+private
package highlights

// High byte: capture the next name as 1 a type, 2 a function, 3 a module path
// up to `;`, 4 a variable (no call before `(`).
haxe_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if else for while do switch case default break continue return try catch throw"},
	{TOKEN_KEYWORD_DECLARATION + 256, "class interface enum abstract typedef extends implements"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function"},
	{TOKEN_KEYWORD_IMPORT + 768, "package import using"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "var final"},
	{TOKEN_KEYWORD_DECLARATION, "static public private inline override dynamic extern overload operator"},
	{TOKEN_KEYWORD, "macro never"},
	{TOKEN_TYPE_BUILTIN, "Int Float Bool String Void Dynamic Array Map Null Any UInt Class"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "this super"},
	{TOKEN_KEYWORD_OPERATOR, "in is new cast untyped"},
}}

@(init, private = "file")
haxe_words_init :: proc "contextless" () {
	keyword_table_init(&haxe_words)
}

// Returns 1 past the closing quote, 2 past a `${`, 0 at `h.end`. `interp` keeps a
// nested `${` as text, so one brace depth suffices.
hx_string_body :: proc(h: ^Lexer, quote, interp: u32) -> u32 {
	seg := h.ptr
	for {
		h.ptr = scan_find3(h, h.ptr, quote, '\\', '$' if quote == '\'' else quote)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return 1
		}
		if c == '\\' {
			emit(h, TOKEN_STRING, seg, h.ptr)
			e := lex_c_escape_end(h, h.ptr)
			if e == h.ptr + 2 && byte_at(h, h.ptr + 1) == 'u' && byte_in_range(h, e) == '{' {
				e = scan_hex_run(h, e + 1, 6)
				if byte_in_range(h, e) == '}' {
					e += 1
				}
			}
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = e
			continue
		}
		seg = string_dollar_at(h, seg, 8, interp)
		if i32(seg) >= 0 {
			continue
		}
		return 2
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return 0
}

hx_cond_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	depth: u32
	p = lex_skip_space_at(h, p)
	if byte_in_range(h, p) == '!' {
		p += 1
	}
	for {
		c := byte_in_range(h, p)
		if c == 0 || in_set(c, {'\n', '\r'}) {
			break
		}
		if c == '(' {
			depth += 1
		} else if c == ')' {
			if depth == 0 {
				break
			}
			depth -= 1
		} else if depth == 0 && !is_ident_continue(c) && c != '.' {
			break
		}
		p += 1
		if depth != 0 {
			continue
		}
		if c == ')' {
			break
		}
	}
	return p
}

// Saved when a chunk ends and loaded when the next one starts.
Haxe_Carry :: struct #packed {
	expect, str_kind, interp, interp_kind: u32,
	member: bool,
}

// Saved when the main loop stops inside a long line.
Haxe_Locals :: struct #packed {
	expect, str_kind, interp, interp_kind: u32,
	member, stream_root: bool,
}

// `str_kind`: the quote of an open string. `interp`: braces inside a `${`;
// `interp_kind`: the quote to return to. `expect`: the pending capture.
hl_haxe :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HAXE)
	c2_ident: bool
	lhs, hl, expect: u32
	member: bool
	str_kind, interp, interp_kind: u32
	stream_root, value2: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Haxe_Locals)^
		expect = saved.expect
		member = saved.member
		str_kind = saved.str_kind
		interp = saved.interp
		interp_kind = saved.interp_kind
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.haxe
			expect = saved.expect
			member = saved.member
			str_kind = saved.str_kind
			interp = saved.interp
			interp_kind = saved.interp_kind
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Haxe_Locals)^ = {expect = expect, member = member, str_kind = str_kind, interp = interp,
				interp_kind = interp_kind, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if str_kind != 0 {
			if h.ptr >= h.end {
				break
			}
			status := hx_string_body(h, str_kind, interp)
			if status == 2 {
				interp_kind = str_kind
				interp = 1
				str_kind = 0
			}
			if status == 1 {
				str_kind = 0
			}
			continue
		}
		// `tok` emits [`lhs`,`h.ptr`) as `hl`
		tok: {
			gap := h.ptr
			scan_whitespace(h)
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, h.ptr)
			c2 := byte_in_range(h, h.ptr + 1)
			c3 := byte_in_range(h, h.ptr + 2)
			if c == '/' && c2 == '/' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			if c == '/' && c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '*' &&
					byte_in_range(h, h.ptr + 3) != '/' else TOKEN_COMMENT)
				continue
			}
			at_member := member
			member = false
			// the body is scanned at the top of the loop, where it also resumes a chunk
			if c == '"' || c == '\'' {
				h.ptr += 1
				str_kind = c
				hl = TOKEN_STRING
				break tok
			}
			if c == '~' && c2 == '/' {
				h.ptr += 2
				for {
					h.ptr = scan_find_special(h, h.ptr, h.end, '/', true, true)
					if h.ptr >= h.end {
						break
					}
					c = byte_at(h, h.ptr)
					if c == '/' {
						h.ptr += 1
						scan_ident_run(h, '_')
						break
					}
					if c != '\\' {
						break
					}
					// an escaped line break would hide the line end from a line-fed chunk
					c = byte_in_range(h, h.ptr + 1)
					if c == 0 || in_set(c, {'\n', '\r'}) {
						break
					}
					h.ptr = utf8_span_end(h, h.ptr + 2, h.end)
				}
				hl = TOKEN_STRING_REGEX
				break tok
			}
			value := c == '#'
			c2_ident = is_ident_start(c2)
			rhs: u32
			if value & c2_ident {
				h.ptr += 1
				scan_ident_run(h, '_')
				rhs = h.ptr - lhs
				if rhs == 3 && match_at(h, lhs + 1, "if") || rhs == 7 && match_at(h, lhs + 1, "elseif") {
					h.ptr = hx_cond_end(h, h.ptr)
				}
				hl = TOKEN_PREPROC
				break tok
			}
			if c == '@' && (c2 == ':' || c2_ident) {
				h.ptr += (2 if c2 == ':' else 1)
				lex_scan_ident(h)
				hl = TOKEN_ATTRIBUTE
				break tok
			}
			if is_ident_start(c) {
				lex_scan_ident(h)
				rhs = h.ptr
				c2 = byte_in_range(h, lex_skip_space_at(h, rhs))
				hl = NONE
				if !at_member {
					hl = keyword_value(h, &haxe_words, lhs, rhs)
				}
				classified: {
					if expect == 2 {
						hl = TOKEN_FUNCTION_DEFINITION
						expect = 0
						break classified
					}
					if i32(hl) >= 0 {
						expect = hl >> 8
						hl &= 255
						break classified
					}
					upper := is_upper(c)
					if expect == 1 {
						hl = TOKEN_TYPE
						expect = 0
						break classified
					}
					if expect == 3 {
						hl = TOKEN_TYPE if upper else TOKEN_NAMESPACE
						break classified
					}
					// `var name(get, set)` declares a property, not a call
					is_var := expect == 4
					expect = 0
					if c2 == '(' && !is_var {
						hl = TOKEN_TYPE if upper else (TOKEN_FUNCTION_METHOD if at_member else TOKEN_FUNCTION)
						break classified
					}
					if lex_is_const_case(h, lhs, rhs) {
						hl = TOKEN_CONSTANT
						break classified
					}
					hl = TOKEN_TYPE if upper else (TOKEN_PROPERTY if at_member else TOKEN_VARIABLE)
				}
				emit(h, hl, lhs, rhs)
				continue
			}
			if is_digit(c) || c == '.' && is_digit(c2) {
				lex_scan_number(h)
				hl = TOKEN_NUMBER
				break tok
			}
			h.ptr += 1
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				expect = 0
				if interp != 0 {
					if c == '{' {
						interp += 1
					}
					if c == '}' {
						interp -= 1
						if interp == 0 {
							emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
							str_kind = interp_kind
							interp_kind = 0
							continue
						}
					}
				}
				hl = TOKEN_PUNCTUATION_BRACKET
				break tok
			}
			if in_set(c, {',', ':', ';'}) {
				if c != ':' {
					expect = 0
				}
				hl = TOKEN_PUNCTUATION_DELIMITER
				break tok
			}
			if c == '.' {
				if c2 == '.' && c3 == '.' {
					h.ptr += 2
					hl = TOKEN_OPERATOR
					break tok
				}
				member = true
				hl = TOKEN_PUNCTUATION_DELIMITER
				break tok
			}
			if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
				for {
					c = byte_in_range(h, h.ptr)
					if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
						break
					}
					if c == '/' {
						c = byte_in_range(h, h.ptr + 1)
						if c == '/' || c == '*' {
							break
						}
					}
					h.ptr += 1
				}
				hl = TOKEN_OPERATOR
				break tok
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
			hl = TOKEN_NONE
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.haxe,
			Haxe_Carry{expect = expect, member = member, str_kind = str_kind, interp = interp, interp_kind = interp_kind})
		h.stream_depth = false
	}
}
