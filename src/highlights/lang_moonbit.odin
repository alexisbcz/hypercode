// Ported from pierre/packages/highlights/src/langs/moonbit.wat (Apache-2.0)
#+private
package highlights

// Token in the low byte; the high byte holds what a word arms in
// `hl_moonbit`: 1 a function name, 2 a type name, 4 a `pub(...)` visibility
// word.
moonbit_words := Keyword_Table{groups = {
	// 1: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	// 2: impl method, next name is a function
	{TOKEN_KEYWORD + 256, "with"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "type enum trait struct suberror typealias traitalias"},
	// 4: visibility, `pub(all)` names a modifier
	{TOKEN_KEYWORD + 1024, "pub"},
	// 5: declaration
	{TOKEN_KEYWORD_DECLARATION, "let impl test const fnalias"},
	// 6: modifiers
	{TOKEN_KEYWORD, "mut priv async derive extern noraise"},
	// 7: import
	{TOKEN_KEYWORD_IMPORT, "using import"},
	// 8: control
	{TOKEN_KEYWORD_CONTROL, "if for try else loop break catch defer guard match raise while return continue"},
	// 9: word operators
	{TOKEN_KEYWORD_OPERATOR, "as in is"},
	// 10: built-in types
	{TOKEN_TYPE_BUILTIN,
		"Int Map Bool Byte Char Json Self Unit UInt Array Bytes Error Float Int16 Int64 BigInt " +
		"Double Option Result String UInt16 UInt64 FixedArray"},
	// 11: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 12: the receiver
	{TOKEN_VARIABLE_SPECIAL, "self"},
	{TOKEN_CONSTRUCTOR, "None"},
}}

@(init, private = "file")
moonbit_words_init :: proc "contextless" () {
	keyword_table_init(&moonbit_words)
}

// Scan a string body from `h.ptr` whose bytes from `seg` are not yet emitted.
// Stop after the closing `quote`, before a line break, or at `h.end`. With
// `interp` set, a `\{` opens an interpolation: emit it as
// punctuation.special and return 1. Return 0 otherwise. A `$|` line passes
// the backslash as `quote`, so only its line break ends it.
moonbit_string :: proc(h: ^Lexer, quote: u32, interp: bool, seg: u32) -> bool {
	seg := seg
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, true)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if in_set(c, {'\n', '\r'}) {
			break
		}
		if c != '\\' {
			h.ptr += 1
			break
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		e := h.ptr + 1
		c = byte_in_range(h, e)
		if interp && c == '{' {
			// the `{` was read below `h.end`, so this cannot overshoot
			e += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, e)
			h.ptr = e
			return true
		}
		// `\x41`, `\o101`, `兔`, `\u{1F600}`, or one character; a
		// backslash before a line break stays alone, as strings end there
		if !in_set(c, {'\n', '\r'}) {
			e += 1
			if c == 'x' {
				e = scan_hex_run(h, e, 2)
			}
			if c == 'o' {
				e = scan_hex_run(h, e, 3)
			}
			if c == 'u' {
				if byte_in_range(h, e) == '{' {
					e = scan_hex_run(h, e + 1, 6)
					if byte_in_range(h, e) == '}' {
						e += 1
					}
				} else {
					e = scan_hex_run(h, e, 4)
				}
			}
		}
		e = utf8_span_end(h, e, h.end)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

// Saved when a chunk ends and loaded when the next one starts.
Moonbit_Carry :: struct #packed {
	expect, member, str: u32,
}

// Saved when the main loop stops inside a long line.
Moonbit_Locals :: struct #packed {
	expect, member, str: u32,
	stream_root: bool,
}

// `expect` is 1 after `fn` or `with` and 2 after a type declaration
// keyword: it names the next name. `fn[T] name` keeps it through the
// type parameters, whose depth `h.sig_fn_angle` counts while `fn` arms the
// parameter machine. `member` is 1 after `.`, 2 after `::` or a package's
// `.`, and 3 after a `..` cascade or spread. `str` is the quote of the
// string that an open `\{` interpolation returns to (a backslash for a
// `$|` line); a line break ends both. All are checkpointed.
hl_moonbit :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MOONBIT)
	expect, member, str: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Moonbit_Locals)^
		expect = saved.expect
		member = saved.member
		str = saved.str
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.moonbit
			expect = saved.expect
			member = saved.member
			str = saved.str
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Moonbit_Locals)^ = {expect = expect, member = member, str = str, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails: `sig` leaves parameter position, then `tok` ends a
		// member access
		tok: {
			sig: {
				gap := h.ptr
				scan_whitespace(h)
				if str != 0 {
					if lex_gap_has_break(h, gap, h.ptr) {
						str = 0
					}
				}
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs := h.ptr
				c := byte_at(h, lhs)
				c2 := byte_in_range(h, lhs + 1)
				// `//` comments; `///` and the `///|` block separator are doc comments
				if c == '/' && c2 == '/' {
					lex_line_comment(h, 2, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '/' else TOKEN_COMMENT)
					continue
				}
				// a pending name survives only names, `fn[T]` brackets, and `::`
				if expect != 0 && h.sig_fn_angle == 0 {
					if !is_ident_start(c) && c != '[' && (c != ':' || c2 != ':') {
						expect = 0
					}
				}
				// `b"..."` bytes and `b'x'` bytes share the string scan
				if c == 'b' && (c2 == '"' || c2 == '\'') {
					c = c2
					h.ptr += 1
				}
				if c == '"' || c == '\'' {
					h.ptr += 1
					// a string inside an interpolation keeps `\{` as an escape
					if moonbit_string(h, c, c == '"' && str == 0, lhs) {
						str = c
					}
					break tok
				}
				// multi-line strings: each `#|` line is raw, each `$|` line escapes
				// and interpolates
				if c2 == '|' {
					if c == '#' {
						lex_line_comment(h, 2, TOKEN_STRING)
						break tok
					}
					if c == '$' {
						h.ptr += 2
						if moonbit_string(h, '\\', str == 0, lhs) {
							str = 92
						}
						break tok
					}
				}
				// `#deprecated`, `#borrow(x)`, `#coverage.skip`; `@pkg` and
				// `@author/pkg/sub` packages, whose `.` opens a path
				if (c == '#' || c == '@') && is_ident_start(c2) {
					h.ptr += 1
					if c == '#' {
						scan_ident_run(h, '.')
						emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
						continue
					}
					for {
						scan_ident_run(h, '_')
						if byte_in_range(h, h.ptr) != '/' {
							break
						}
						if !is_ident_start(byte_in_range(h, h.ptr + 1)) {
							break
						}
						h.ptr += 1
					}
					emit(h, TOKEN_NAMESPACE, lhs, h.ptr)
					member = 0
					if byte_in_range(h, h.ptr) == '.' {
						lhs = h.ptr
						h.ptr = lhs + 1
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						member = 2
					}
					continue
				}
				path: bool
				// a name starts with a letter, `_`, or a UTF-8 byte
				if c >= 0x80 || is_letter(c) || c == '_' {
					// a pending fn head outside its type parameters expects only
					// the opening paren; another name here is stale context
					if h.sig_fn_pend && h.sig_fn_angle == 0 {
						h.sig_fn_pend = false
					}
					scan_ident_run(h, '_')
					rhs := h.ptr
					c2 = byte_in_range(h, rhs)
					// `Type::` keeps a pending function name, as in `fn Type::name`
					path = c2 == ':' && byte_in_range(h, rhs + 1) == ':'
					kind := NONE if member != 0 else keyword_value(h, &moonbit_words, lhs, rhs)
					hl: u32
					if i32(kind) >= 0 {
						hl = kind & 255
						kind = kind >> 8
						if (u32(path) | h.sig_fn_angle) == 0 {
							expect = kind & 3
						}
						// `fn` also arms the parameter machine for a lambda's list
						if kind == 1 {
							h.sig_fn_pend = true
							h.sig_fn_angle = 0
						}
						// `pub(all)`, `pub(open)`, `pub(readonly)`
						if kind == 4 && c2 == '(' {
							h.ptr = rhs + 1
							scan_ident_run(h, '_')
							if h.ptr > rhs + 1 && byte_in_range(h, h.ptr) == ')' {
								emit(h, hl, lhs, rhs)
								lhs = rhs + 1
								emit(h, TOKEN_PUNCTUATION_BRACKET, rhs, lhs)
								emit(h, hl, lhs, h.ptr)
								lhs = h.ptr
								h.ptr = lhs + 1
								emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
								continue
							}
							h.ptr = rhs
						}
					} else if expect != 0 && (u32(path) | h.sig_fn_angle) == 0 {
						if expect == 1 {
							hl = TOKEN_FUNCTION_DEFINITION
							// the name arms the parameter machine for its paren
							// after optional `[T]` type parameters
							h.sig_fn_pend = true
							h.sig_fn_angle = 0
						} else {
							hl = TOKEN_TYPE
						}
						expect = 0
					} else {
						hl = TOKEN_VARIABLE
						if is_upper(c) {
							// capitals name types, constructors when applied, and
							// SCREAMING_CASE constants
							hl = TOKEN_CONSTRUCTOR if c2 == '(' else (TOKEN_CONSTANT if lex_is_const_case(h, lhs,
								rhs) else TOKEN_TYPE)
						} else if c2 == '(' || (c2 == '!' || c2 == '?') && byte_in_range(h, rhs + 1) == '(' {
							hl = TOKEN_FUNCTION_METHOD if (member & 1) != 0 else TOKEN_FUNCTION
						} else if member == 1 {
							hl = TOKEN_PROPERTY
						} else {
							// `label~` arguments, and names at the top level
							// of a `fn` parameter list before an annotation,
							// `?`, `,`, or `)`
							if c2 == '~' {
								hl = TOKEN_VARIABLE_PARAMETER
							} else if sig_active(h) && h.sig_pattern && h.sig_obscure == 0 {
								c2 = byte_in_range(h, lex_skip_space_at(h, rhs))
								if in_set(c2, {')', ',', ':', ';', '=', ']', '}'}) || c2 == '?' {
									hl = TOKEN_VARIABLE_PARAMETER
								}
							}
						}
					}
					emit(h, hl, lhs, rhs)
					break sig
				}
				if is_digit(c) {
					if member == 1 {
						// a tuple index `t.0.1` is only digits
						for {
							h.ptr += 1
							if !is_digit(byte_in_range(h, h.ptr)) {
								break
							}
						}
					} else {
						lex_scan_number(h)
					}
					emit(h, TOKEN_NUMBER, lhs, h.ptr)
					break sig
				}
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					h.ptr += 1
					member = 0
					// the `}` of an open interpolation returns to its string
					if c == '}' && str != 0 {
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						if !moonbit_string(h, str, true, h.ptr) {
							str = 0
						}
						continue
					}
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					// parameter machine: a paren may open the armed fn list and puts
					// the next name in parameter position; square brackets of a
					// pending head hold its type parameters
					if c == '(' {
						h.sig_parens += 1
						if h.sig_fn_angle == 0 {
							if h.sig_fn_pend {
								sig_mark(h)
							}
							h.sig_fn_pend = false
						}
						h.sig_pattern = true
						continue
					}
					h.sig_pattern = false
					if c == ')' {
						if sig_active(h) {
							sig_unmark(h)
						}
						if h.sig_parens != 0 {
							h.sig_parens -= 1
						}
						continue
					}
					if c == '[' {
						h.sig_fn_angle += u32(h.sig_fn_pend)
					}
					if c == ']' && h.sig_fn_angle != 0 {
						h.sig_fn_angle -= 1
					}
					// outside type parameters, only the `]` closing them keeps a
					// pending head
					if h.sig_fn_angle == 0 {
						h.sig_fn_pend = h.sig_fn_pend && c == ']'
					}
					if sig_active(h) {
						if in_set(c, {'[', '{'}) {
							h.sig_obscure += 1
						} else if h.sig_obscure != 0 {
							h.sig_obscure -= 1
						}
					}
					continue
				}
				if c == ':' {
					path = c2 == ':'
					h.ptr += 1 + u32(path)
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					member = u32(path) << 1
					h.sig_pattern = false
					continue
				}
				if c == ',' || c == ';' {
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					// a comma returns to parameter position
					h.sig_pattern = c == ','
					break tok
				}
				if c == '.' {
					if c2 == '.' {
						// `..` cascades and spreads, `..<` and `..=` ranges
						h.ptr += 2
						c = byte_in_range(h, h.ptr)
						if c == '<' || c == '=' {
							h.ptr += 1
						}
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						member = 3 if h.ptr - lhs == 2 else 0
					} else {
						h.ptr += 1
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						member = 1
					}
					h.sig_pattern = false
					continue
				}
				if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					for {
						h.ptr += 1
						c = byte_in_range(h, h.ptr)
						if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
							break
						}
						if c != '/' {
							continue
						}
						if byte_in_range(h, h.ptr + 1) == '/' {
							break
						}
					}
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					if h.sig_fn_angle == 0 {
						h.sig_fn_pend = false
					}
					break sig
				}
				h.ptr += 1
				emit(h, TOKEN_NONE, lhs, h.ptr)
				break tok
			}
			h.sig_pattern = false
		}
		member = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.moonbit, Moonbit_Carry{expect = expect, member = member, str = str})
		h.stream_depth = false
	}
}
