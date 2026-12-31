// Ported from pierre/packages/highlights/src/langs/odin.wat (Apache-2.0)
#+private
package highlights

// Group values carry a declaration kind in the high byte so the `::`
// lookahead can tell a proc definition from a type construction or a
// constant: 1 = proc, 2 = type constructor, 3 = package/import namespace.
odin_words := Keyword_Table{groups = {
	// 1: control flow
	{TOKEN_KEYWORD_CONTROL,
		"if else for in do when switch case break continue fallthrough defer return not_in or_else " +
		"or_return or_break or_continue"},
	// 2: procedure definition
	{TOKEN_KEYWORD_DECLARATION + 256, "proc"},
	// 3: type constructors
	{TOKEN_KEYWORD_DECLARATION + 512, "struct union enum bit_set bit_field map matrix distinct"},
	// 4: next name is a package
	{TOKEN_KEYWORD_DECLARATION + 768, "package"},
	// 5: next name is an import alias
	{TOKEN_KEYWORD_IMPORT + 768, "import"},
	// 6: declarations
	{TOKEN_KEYWORD_DECLARATION, "foreign where using dynamic"},
	// 7: built-in types
	{TOKEN_TYPE_BUILTIN,
		"bool b8 b16 b32 b64 byte i8 u8 i16 u16 i32 u32 i64 u64 i128 u128 int uint uintptr rune " +
		"f16 f32 f64 complex32 complex64 complex128 quaternion64 quaternion128 quaternion256 " +
		"rawptr string cstring string16 cstring16 any typeid"},
	// 8: operators and special values
	{TOKEN_KEYWORD, "cast transmute auto_cast asm context"},
	// 9: booleans
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nil"},
}}

@(init, private = "file")
odin_words_init :: proc "contextless" () {
	keyword_table_init(&odin_words)
}

odin_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Endian-specific numeric types, such as `i32le` and `f64be`. They cannot
// share the keyword table because `i16le` and `i16be` hash alike.
odin_endian_type :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	width: u32
	if rhs - lhs < 5 {
		return false
	}
	c := load16(h, rhs - 2)
	if c != pack32("le") && c != pack32("be") {
		return false
	}
	c = byte_at(h, lhs)
	if !in_set(c, {'f', 'i', 'u'}) {
		return false
	}
	p := lhs + 1
	for p < rhs - 2 {
		c = byte_at(h, p)
		if !is_digit(c) {
			return false
		}
		width = width * 10 + (c - '0')
		p += 1
	}
	if width == 16 {
		return true
	}
	if width == 32 {
		return true
	}
	if width == 64 {
		return true
	}
	if width == 128 && byte_at(h, lhs) != 'f' {
		return true
	}
	return false
}

// Classify the word after a `::`. Skip one leading directive such as
// `#force_inline`, so `x :: #force_inline proc()` reads as a function.
// `#type` marks the value as a type. Return 1 for proc, 2 for a type or
// type constructor, 3 otherwise.
odin_decl_kind :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	q, v: u32
	save := h.ptr
	p = lex_skip_space_at(h, p)
	if odin_byte(h, p) == '#' {
		p += 1
		p = lex_skip_space_at(h, p)
		if is_ident_start(odin_byte(h, p)) {
			h.ptr = p
			lex_scan_ident(h)
			q = h.ptr
			if q - p == 4 && match_at(h, p, "type") {
				h.ptr = save
				return 2
			}
			p = q
		}
	}
	p = lex_skip_space_at(h, p)
	if !is_ident_start(odin_byte(h, p)) {
		h.ptr = save
		v = odin_byte(h, p)
		if v == '^' {
			return 2
		}
		if v == '[' {
			return 3 if odin_byte(h, scan_find_special(h, p, h.end, '{', false, true)) == '{' else 2
		}
		return 3
	}
	h.ptr = p
	lex_scan_ident(h)
	q = h.ptr
	h.ptr = save
	if odin_endian_type(h, p, q) {
		return 2
	}
	v = keyword_value(h, &odin_words, p, q)
	if i32(v) < 0 {
		return 3
	}
	if (v & 255) == TOKEN_TYPE_BUILTIN {
		return 2
	}
	v = (v & 0xffff) >> 8
	if v == 1 {
		return 1
	}
	if v == 2 {
		return 2
	}
	return 3
}

// Length of the operator starting at `c`: one to three bytes.
odin_op_len :: proc(c, c2, c3: u32) -> u32 {
	n: u32 = 1
	if c2 == '=' {
		n = 2
	}
	if (c == '&' || c == '|') && c2 == c || c == '-' && c2 == '>' || (c == '+' || c == '-') && c2 == c {
		n = 2
	}
	if c == '*' && c2 == '*' {
		n = 2
	}
	if c == '&' && c2 == '~' {
		n = 2
	}
	if c == '%' && c2 == '%' {
		n = 2
	}
	if c == '<' && c2 == '<' || c == '>' && c2 == '>' {
		n = 2
	}
	// three-byte assignments: &&= ||= &~= %%= <<= >>=
	if c3 == '=' && ((c == '&' || c == '|') && c2 == c || c == '&' && c2 == '~' || c == '%' && c2 == '%' ||
		(c == '<' || c == '>') && c2 == c) {
		n = 3
	}
	return n
}

// Scan a multi-line string body at `h.ptr` for a closing triple quote.
// Return 1 when closed, 0 when the scan reaches `h.end`. `seg` starts the
// pending string token and `raw` skips escape handling for raw strings.
odin_triple_body :: proc(h: ^Lexer, quote, raw, seg: u32) -> bool {
	seg := seg
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if h.ptr + 2 < h.end && c == quote && byte_at(h, h.ptr + 1) == quote && byte_at(h, h.ptr + 2) == quote {
			h.ptr += 3
			emit(h, TOKEN_STRING, seg, h.ptr)
			return true
		}
		if raw == 0 && c == '\\' {
			emit(h, TOKEN_STRING, seg, h.ptr)
			e := lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = h.ptr
			continue
		}
		h.ptr += 1
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

// Triple-quoted strings span lines and can be processed (`"""`) or raw
// (three backticks). Checkpoint an unfinished one for the next stream chunk.
odin_triple_string :: proc(h: ^Lexer, quote: u32) {
	lhs := h.ptr
	h.ptr += 3
	closed := odin_triple_body(h, quote, u32(quote == '`'), lhs)
	if h.streaming && !closed && h.ptr == h.eof {
		h.stream_mode = 23
		h.stream_a = quote
		h.stream_b = u32(quote == '`')
	}
}

// Resume the unfinished triple-quoted string stored in the stream globals.
odin_stream_resume_triple :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	if !odin_triple_body(h, h.stream_a, h.stream_b, lhs) {
		return true
	}
	h.stream_mode = 0
	return false
}

// Saved when a chunk ends and loaded when the next one starts.
Odin_Carry :: struct #packed {
	expect, attr_depth: u32,
	member: bool,
}

// Saved when the main loop stops inside a long line.
Odin_Locals :: struct #packed {
	expect, attr_depth: u32,
	member, stream_root: bool,
}

// `expect` holds a pending namespace capture (3 after package/import).
// `member` is 1 after `.`. `attr_depth` counts open attribute parentheses.
// All three are checkpointed for streaming.
hl_odin :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ODIN)
	lhs, hl, expect: u32
	member: bool
	attr_depth: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Odin_Locals)^
		expect = saved.expect
		member = saved.member
		attr_depth = saved.attr_depth
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.odin
			expect = saved.expect
			member = saved.member
			attr_depth = saved.attr_depth
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Odin_Locals)^ = {expect = expect, member = member, attr_depth = attr_depth,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails, innermost first: `clear` ends the member and
		// namespace context, `tok_clear` emits [`lhs`,`h.ptr`) as `hl` and ends
		// both, and `tok` emits it and ends the member context only
		tok: {
			tok_clear: {
				clear: {
					gap := h.ptr
					scan_whitespace(h)
					emit_gap(h, gap, h.ptr)
					if h.ptr >= h.end {
						break
					}
					lhs = h.ptr
					c := byte_at(h, h.ptr)
					c2 := odin_byte(h, h.ptr + 1)
					c3 := odin_byte(h, h.ptr + 2)
					// `//` comments and `#!` shebangs run to the line end
					if c == '/' && c2 == '/' || c == '#' && c2 == '!' {
						lex_line_comment(h, 2, TOKEN_COMMENT)
						break clear
					}
					if c == '/' && c2 == '*' {
						// Odin block comments nest
						lex_nested_block_comment(h, pack32("/*"), pack32("*/"), TOKEN_COMMENT)
						continue
					}
					if c == '"' {
						if c2 == '"' && c3 == '"' {
							odin_triple_string(h, '"')
						} else {
							lex_string(h, '"', false, TOKEN_STRING)
						}
						break clear
					}
					if c == '\'' {
						lex_string(h, '\'', false, TOKEN_STRING)
						break clear
					}
					if c == '`' {
						if c2 == '`' && c3 == '`' {
							odin_triple_string(h, 96)
						} else {
							lex_raw_string(h, '`', true, TOKEN_STRING)
						}
						break clear
					}
					// `@private` and `@(private="file")`
					if c == '@' {
						h.ptr = lhs + 1
						if is_ident_start(c2) {
							lex_scan_ident(h)
							hl = TOKEN_ATTRIBUTE
							break tok
						}
						hl = TOKEN_PUNCTUATION_SPECIAL
						if c2 == '(' {
							emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
							lhs = h.ptr
							h.ptr = lhs + 1
							hl = TOKEN_PUNCTUATION_BRACKET
							attr_depth += 1
						}
						break tok
					}
					p: u32
					if c == '#' {
						hl = TOKEN_ATTRIBUTE
						if c2 == '+' {
							// file tags such as `#+build linux, windows` run to the line
							// end or a comment, as in the Odin tokenizer
							h.ptr = scan_find3(h, lhs + 2, '\n', '\r', '/')
							break tok
						}
						h.ptr = lhs + 1
						p = lex_skip_space_at(h, h.ptr)
						if is_ident_start(odin_byte(h, p)) {
							h.ptr = p
							lex_scan_ident(h)
							break tok
						}
						hl = TOKEN_PUNCTUATION_SPECIAL
						break tok
					}
					// `t` polymorphic parameter
					if c == '$' {
						h.ptr = lhs + 1
						hl = TOKEN_PUNCTUATION_SPECIAL
						if is_ident_start(c2) {
							lex_scan_ident(h)
							hl = TOKEN_VARIABLE_SPECIAL
						}
						break tok
					}
					// `---` uninitialized value
					if c == '-' && c2 == '-' && c3 == '-' {
						h.ptr = lhs + 3
						hl = TOKEN_KEYWORD
						break tok
					}
					if is_ident_start(c) {
						lex_scan_ident(h)
						rhs := h.ptr
						// attribute-list names read as attributes, not variables
						hl = TOKEN_ATTRIBUTE
						if attr_depth != 0 {
							break tok
						}
						p = lex_skip_space_at(h, rhs)
						c2 = odin_byte(h, p)
						c3 = odin_byte(h, p + 1)
						kind := keyword_value(h, &odin_words, lhs, rhs)
						if i32(kind) < 0 && odin_endian_type(h, lhs, rhs) {
							kind = TOKEN_TYPE_BUILTIN
						}
						decl: u32 = 0
						if c2 == ':' && c3 == ':' {
							decl = odin_decl_kind(h, p + 2)
						}
						if i32(kind) >= 0 {
							hl = kind & 255
							expect = (kind & 0xffff) >> 8
							// only package/import arm a namespace capture
							if expect != 3 {
								expect = 0
							}
						} else {
							// Ordinary identifiers: declaration target, member, namespace,
							// type, constant, call, variable, in that precedence order.
							hl = 0
							if decl != 0 {
								if decl == 1 {
									hl = TOKEN_FUNCTION_DEFINITION
								}
								if decl == 2 {
									hl = TOKEN_TYPE
								}
								if decl == 3 {
									hl = TOKEN_CONSTANT
								}
							}
							if hl == 0 && member {
								hl = TOKEN_FUNCTION_METHOD if c2 == '(' else TOKEN_PROPERTY
							}
							if hl == 0 && !member && expect == 3 {
								hl = TOKEN_NAMESPACE
								expect = 0
							}
							if hl == 0 && lex_is_const_case(h, lhs, rhs) {
								hl = TOKEN_CONSTANT
							}
							if hl == 0 && is_upper(byte_at(h, lhs)) {
								hl = TOKEN_TYPE
							}
							if hl == 0 && c2 == '(' {
								hl = TOKEN_FUNCTION
							}
							if hl == 0 {
								hl = TOKEN_VARIABLE
							}
						}
						break tok
					}
					if is_digit(c) || c == '.' && is_digit(c2) {
						lex_scan_number(h)
						// a trailing `.` is part of a float unless it opens a range
						if odin_byte(h, h.ptr) == '.' && odin_byte(h, h.ptr + 1) != '.' {
							h.ptr += 1
							// `1.e3` is also a float: the dot may be followed by an exponent
							if (odin_byte(h, h.ptr) | ' ') == 'e' {
								h.ptr += 1
								c = odin_byte(h, h.ptr)
								if c == '+' || c == '-' {
									h.ptr += 1
								}
								for is_digit(odin_byte(h, h.ptr)) {
									h.ptr += 1
								}
							}
						}
						hl = TOKEN_NUMBER
						break tok_clear
					}
					h.ptr = lhs + 1
					if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
						if c == '(' && attr_depth > 0 {
							attr_depth += 1
						}
						if c == ')' {
							if attr_depth > 0 {
								attr_depth -= 1
							}
						}
						hl = TOKEN_PUNCTUATION_BRACKET
						break tok
					}
					hl = TOKEN_PUNCTUATION_DELIMITER
					if c == ',' || c == ';' {
						break tok_clear
					}
					if c == ':' {
						if c2 == ':' {
							h.ptr = lhs + 2
						}
						if c2 == '=' {
							h.ptr = lhs + 2
							hl = TOKEN_OPERATOR
						}
						break tok
					}
					if c == '.' {
						if c2 == '.' {
							h.ptr = lhs + (3 if c3 == '<' || c3 == '=' else 2)
							hl = TOKEN_OPERATOR
							break tok
						}
						emit(h, hl, lhs, h.ptr)
						member = true
						continue
					}
					hl = TOKEN_PUNCTUATION_SPECIAL
					if c == '\\' {
						break tok
					}
					hl = TOKEN_NONE
					if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
						h.ptr = lhs + odin_op_len(c, c2, c3)
						hl = TOKEN_OPERATOR
					}
					break tok
				}
				member = false
				expect = 0
				continue
			}
			expect = 0
		}
		emit(h, hl, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.odin, Odin_Carry{expect = expect, member = member, attr_depth = attr_depth})
		h.stream_depth = false
	}
}
