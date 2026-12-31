// Ported from pierre/packages/highlights/src/langs/elm.wat (Apache-2.0)
#+private
package highlights

elm_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if then else case of let in"},
	{TOKEN_KEYWORD_IMPORT + 256, "module import"},
	{TOKEN_KEYWORD_IMPORT, "exposing as"},
	{TOKEN_KEYWORD_DECLARATION + 512, "type"},
	{TOKEN_KEYWORD_DECLARATION, "alias port infix left right non"},
	{TOKEN_BOOLEAN, "True False"},
	{TOKEN_TYPE_BUILTIN, "Int Float Bool Char String List Maybe Result Never"},
}}

@(init, private = "file")
elm_words_init :: proc "contextless" () {
	keyword_table_init(&elm_words)
}

elm_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Saved when a chunk ends and loaded when the next one starts.
Elm_Carry :: struct #packed {
	expect, quote: u32,
	import_, member, mid_line, triple: bool,
}

// Saved when the main loop stops inside a long line.
Elm_Locals :: struct #packed {
	expect, quote: u32,
	import_, member, mid_line, triple, stream_root: bool,
}

// Strings carry their quote and mode in the lexer checkpoint; nested comments
// use the shared delimiter stack. Both stop at the enclosing scan boundary.
hl_elm :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ELM)
	expect: u32
	import_, member, mid_line: bool
	quote: u32
	triple, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Elm_Locals)^
		expect = saved.expect
		import_ = saved.import_
		member = saved.member
		mid_line = saved.mid_line
		quote = saved.quote
		triple = saved.triple
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.elm
			expect = saved.expect
			import_ = saved.import_
			member = saved.member
			mid_line = saved.mid_line
			quote = saved.quote
			triple = saved.triple
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Elm_Locals)^ = {expect = expect, import_ = import_, member = member, mid_line = mid_line,
				quote = quote, triple = triple, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		c: u32
		lhs: u32
		rhs: u32
		if quote != 0 {
			lhs = h.ptr
			for {
				h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, !triple)
				if h.ptr >= h.end {
					break
				}
				c = byte_at(h, h.ptr)
				if !triple && in_set(c, {'\n', '\r'}) {
					quote = 0
					break
				}
				if byte_at(h, h.ptr) == '\\' {
					emit(h, TOKEN_STRING, lhs, h.ptr)
					lhs = h.ptr
					h.ptr = lex_escape_end(h, h.ptr)
					// Elm Unicode escapes include the braced hex code point.
					if elm_byte(h, lhs + 1) == 'u' && elm_byte(h, lhs + 2) == '{' {
						rhs = scan_hex_run(h, lhs + 3, 6)
						if rhs > lhs + 3 && elm_byte(h, rhs) == '}' {
							h.ptr = rhs + 1
						}
					}
					emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
					lhs = h.ptr
				} else {
					if !triple || elm_byte(h, h.ptr + 1) == '"' && elm_byte(h, h.ptr + 2) == '"' {
						h.ptr += (3 if triple else 1)
						quote = 0
						triple = false
						break
					}
					h.ptr += 1
				}
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			if h.ptr >= h.end {
				break
			}
		}
		gap := h.ptr
		scan_whitespace(h)
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			mid_line = false
			member = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c = byte_at(h, lhs)
		c2 := elm_byte(h, lhs + 1)
		if c == '-' && c2 == '-' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '{' && c2 == '-' {
			lex_nested_block_comment(h, pack32("{-"), pack32("-}"),
				TOKEN_COMMENT_DOC if elm_byte(h, lhs + 2) == '|' else TOKEN_COMMENT)
			continue
		}
		if c == '"' || c == '\'' {
			mid_line = true
			quote = c
			if c == '"' && c2 == '"' && elm_byte(h, lhs + 2) == '"' {
				h.ptr = lhs + 3
				emit(h, TOKEN_STRING, lhs, h.ptr)
				triple = true
			} else {
				h.ptr = lhs + 1
				emit(h, TOKEN_STRING, lhs, h.ptr)
			}
			continue
		}
		hl: u32
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '_')
			rhs = h.ptr
			kind := keyword_value(h, &elm_words, lhs, rhs)
			// Module and declared type names can also name builtin types.
			if (expect & u32(is_upper(c))) != 0 {
				kind = NONE
			}
			if kind == TOKEN_KEYWORD_IMPORT + 256 {
				import_ = true
			} else if import_ && rhs - lhs == 2 && match_at(h, lhs, "as") {
				expect = 1
			} else if i32(kind) >= 0 || !is_upper(c) {
				import_ = false
			}
			hl = TOKEN_VARIABLE
			if i32(kind) >= 0 {
				hl = kind & 255
				if hl == TOKEN_TYPE_BUILTIN && elm_byte(h, rhs) == '.' {
					hl = TOKEN_NAMESPACE
				}
				if (kind >> 8) != 0 {
					expect = kind >> 8
				}
			} else if expect != 0 {
				hl = TOKEN_NAMESPACE if expect == 1 else TOKEN_TYPE
				if elm_byte(h, rhs) != '.' {
					expect = 0
				}
			} else if is_upper(c) {
				hl = TOKEN_NAMESPACE if elm_byte(h, rhs) == '.' else TOKEN_TYPE
			} else if member {
				hl = TOKEN_PROPERTY
			} else if !mid_line {
				kind = u32(lhs <= h.src_base)
				if kind == 0 {
					c2 = byte_at(h, lhs - 1)
					kind = u32(is_newline(c2))
				}
				if kind == 0 {
					h.ptr = rhs
					for {
						h.ptr = lex_skip_space_at(h, h.ptr)
						c2 = elm_byte(h, h.ptr)
						if !is_ident_start(c2) || c2 == '$' {
							break
						}
						scan_ident_run(h, '_')
					}
					kind = u32(c2 == '=' && elm_byte(h, h.ptr + 1) != '=' ||
						c2 == ':' && h.ptr == lex_skip_space_at(h, rhs))
					h.ptr = rhs
				}
				if kind != 0 {
					hl = TOKEN_FUNCTION_DEFINITION
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			mid_line = true
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			mid_line = true
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_NONE
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if in_set(c, {',', '.', ':'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '\\', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
		}
		member = c == '.'
		mid_line = true
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.elm,
			Elm_Carry{expect = expect, import_ = import_, member = member, mid_line = mid_line, quote = quote, triple = triple})
		h.stream_depth = false
	}
}
