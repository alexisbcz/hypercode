// Ported from pierre/packages/highlights/src/langs/go.wat (Apache-2.0)
#+private
package highlights

// group order is the dispatch order in `go_word_hl` below
go_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL, "go else goto break defer range return select case default continue fallthrough"},
	// 2: control with a block
	{TOKEN_KEYWORD_CONTROL + 1536, "if for switch"},
	// 3: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "func"},
	// 4: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "type"},
	// 5: declaration, next name is a namespace
	{TOKEN_KEYWORD_DECLARATION + 768, "package"},
	// 6: declaration, next `{` opens a struct body
	{TOKEN_KEYWORD_DECLARATION + 1280, "struct"},
	// 7: declaration
	{TOKEN_KEYWORD_DECLARATION, "var const map chan interface"},
	// 8: import
	{TOKEN_KEYWORD_IMPORT, "import"},
	// 9: built-in types and constraints
	{TOKEN_TYPE_BUILTIN,
		"int bool byte rune uint error string uintptr int8 int16 int32 int64 uint8 uint16 uint32 " +
		"uint64 float32 float64 complex64 complex128 any comparable"},
	// 10: booleans
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nil iota"},
}}

@(init, private = "file")
go_words_init :: proc "contextless" () {
	keyword_table_init(&go_words)
}

go_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Token in the low byte; the high byte selects keyword context:
// 1=function, 2=type, 3=namespace, 5=struct body pending, 6=control header.
go_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &go_words, lhs, rhs)
}

go_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '^', '|'})
}

// Saved when a chunk ends and loaded when the next one starts.
Go_Carry :: struct #packed {
	expect, type_group, literal: u32,
	member, recv: bool,
	stack: u64,
}

// Saved when the main loop stops inside a long line.
Go_Locals :: struct #packed {
	expect, type_group, literal: u32,
	member, recv, stream_root: bool,
	stack: u64,
}

// `expect` is the pending next-name capture from `go_word_hl`, 4 for the name
// after a receiver's closing paren (a method definition only when `(`
// follows), or 5 between `struct` and its `{`. `recv` is 1 inside the paren
// that directly follows `func`. `type_group` is the bracket depth inside a
// grouped `type ( ... )` declaration, 0 outside one: at depth 1 each line
// starts a new type spec, so a line break re-arms the type capture. `stack`
// holds two bits per open bracket: 0 for blocks, parens and brackets,
// 1 for literals, 2 for `struct {`, and 3 for a pending statement block.
// `literal` allows a literal after a type or where Go can omit the type.
// 3 marks a closing bracket and 2 the element type after it. Only the
// latter can start a composite literal inside a pending control header.
hl_go :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GO)
	expect: u32
	member, recv: bool
	type_group: u32
	stack: u64
	literal: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Go_Locals)^
		expect = saved.expect
		member = saved.member
		recv = saved.recv
		type_group = saved.type_group
		stack = saved.stack
		literal = saved.literal
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.go
			expect = saved.expect
			member = saved.member
			recv = saved.recv
			type_group = saved.type_group
			stack = saved.stack
			literal = saved.literal
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Go_Locals)^ = {expect = expect, member = member, recv = recv, type_group = type_group,
				stack = stack, literal = literal, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if type_group == 1 {
			if lex_gap_has_break(h, gap, h.ptr) {
				expect = 2
			}
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := go_byte(h, h.ptr + 1)
		c3 := go_byte(h, h.ptr + 2)
		// a branch that leaves `tail0` clears `member`
		tail0: {
			p: u32
			hl: u32
			// `//` and `/*` comments; `///`, `//!`, `/**`, and `/*!` are doc
			// comments, but banners `////`, `/***`, and `/**/` are not
			if c == '/' && (c2 == '/' || c2 == '*') {
				p = go_byte(h, h.ptr + 3)
				hl = TOKEN_COMMENT_DOC if c3 == c2 && p != c2 && p != '/' || c3 == '!' else TOKEN_COMMENT
				if c2 == '/' {
					lex_line_comment(h, 2, hl)
				} else {
					lex_block_comment(h, 2, hl)
				}
				continue
			}
			if c == '"' || c == '\'' {
				lex_string(h, c, false, TOKEN_STRING)
				break tail0
			}
			if c == '`' {
				lex_raw_string(h, '`', true, TOKEN_STRING)
				break tail0
			}
			kind: u32
			if is_ident_start(c) {
				element := literal == 3
				lex_scan_ident(h)
				rhs := h.ptr
				kind = go_word_hl(h, lhs, rhs)
				if i32(kind) >= 0 {
					hl = kind & 255
					kind = kind >> 8
					// a keyword clears a pending post-receiver (4) or struct (5) state
					if expect >= 4 {
						expect = 0
					}
					if kind == 6 {
						stack |= 3
					} else if kind != 0 {
						expect = kind
					}
					literal = u32(hl == TOKEN_TYPE_BUILTIN)
				} else {
					literal = u32(expect != 4)
					// the position and byte after the name and its horizontal blanks
					after := lex_skip_space_at(h, rhs)
					field: {
						if (stack & 3) - 1 > 1 {
							break field
						}
						comments: for after + 2 <= h.end {
							if !match_at(h, after, "/*") {
								break
							}
							after += 2
							for {
								after = scan_find_special(h, after, h.end, '*', false, true)
								if go_byte(h, after) != '*' {
									break comments
								}
								after += 1
								if go_byte(h, after) == '/' {
									break
								}
							}
							after = lex_skip_space_at(h, after + 1)
						}
					}
					p = go_byte(h, after)
					// after a receiver, only a name with its own parameter list is
					// the method being defined; a name after `struct` is not `{`
					if expect == 5 || expect == 4 && p != '(' {
						expect = 0
					}
					if expect != 0 {
						hl = TOKEN_FUNCTION_DEFINITION if expect == 1 ||
							expect == 4 else (TOKEN_NAMESPACE if expect == 3 else TOKEN_TYPE)
						if hl == TOKEN_FUNCTION_DEFINITION {
							stack |= 3
						}
						expect = 0
					} else if p == '(' {
						hl = TOKEN_FUNCTION_METHOD if member else TOKEN_FUNCTION
					} else {
						kind = u32(stack & 3)
						if member || kind == 1 && p == ':' && go_byte(h, after + 1) != '=' ||
							kind == 2 && (in_set(p, {'*', ',', '<'}) || is_ident_start(p) || p == '[' && after > rhs) {
							hl = TOKEN_PROPERTY
						} else if lex_is_const_case(h, lhs, rhs) {
							hl = TOKEN_CONSTANT
						} else if is_upper(c) {
							hl = TOKEN_TYPE
						} else {
							hl = TOKEN_VARIABLE
						}
					}
				}
				if (u32(element) & literal) != 0 {
					literal = 2
				}
				emit(h, hl, lhs, rhs)
				member = false
				continue
			}
			if is_digit(c) || c == '.' && is_digit(c2) {
				lex_scan_hex_number(h, true)
				lex_decimal_exponent_after_dot(h, lhs)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				break tail0
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				// A paren right after `func` opens a receiver or a literal's
				// parameter list and ends the plain next-name capture; its close
				// re-arms the conditional one when a name follows on the same
				// line - a line break ends the statement instead. Braces end
				// any pending capture.
				kind = u32(stack & 3)
				if in_set(c, {')', ']', '}'}) {
					literal = 3 if c == ']' else u32(kind == 2)
					stack = stack >> 2
					if type_group != 0 {
						type_group -= 1
						// the group's own `)` must not leave a capture armed by
						// the line break before it
						if type_group == 0 {
							expect = 0
						}
					}
					if c == ')' && recv {
						recv = false
						if is_ident_start(go_byte(h, lex_skip_space_at(h, h.ptr))) {
							expect = 4
						}
					}
					if c == '}' {
						recv = false
						expect = 0
					}
				} else {
					if c == '{' {
						if expect == 5 {
							kind = 2
						} else if kind == 3 && literal != 2 {
							stack &= ~u64(3)
							kind = 0
						} else {
							kind = u32(literal != 0)
						}
					} else {
						kind = 0
					}
					literal = u32(kind == 1)
					stack = (stack << 2) | u64(kind)
					if type_group != 0 {
						type_group += 1
					}
					if c == '(' {
						if expect == 2 && type_group == 0 {
							type_group = 1
						}
						recv = expect == 1
						expect = 0
					}
					if c == '{' {
						recv = false
						expect = 0
					}
				}
				member = false
				continue
			}
			// `.` puts the next name in member position
			if in_set(c, {',', '.', ':', ';'}) {
				if c == ':' && c2 == '=' {
					h.ptr += 2
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					break tail0
				}
				if c == '.' && c2 == '.' && c3 == '.' {
					h.ptr += 3
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					break tail0
				}
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = c == '.'
				literal = u32(in_set(c, {',', ':'}) && (stack & 3) == 1)
				if c == ';' {
					recv = false
					expect = 0
				}
				continue
			}
			if go_is_op(c) {
				h.ptr += 1
				if c2 == '=' || c == c2 && in_set(c, {'&', '+', '-', '<', '>', '|'}) {
					h.ptr += 1
					if (c == '<' || c == '>') && c3 == '=' {
						h.ptr += 1
					}
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				break tail0
			}
			h.ptr += 1
			emit(h, TOKEN_NONE, lhs, h.ptr)
		}
		literal = 0
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.go,
			Go_Carry{expect = expect, member = member, recv = recv, type_group = type_group, stack = stack, literal = literal})
		h.stream_depth = false
	}
}
