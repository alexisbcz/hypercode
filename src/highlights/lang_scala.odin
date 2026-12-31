// Ported from pierre/packages/highlights/src/langs/scala.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `scala_word_hl` below.
scala_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL, "if else then match case do while for yield return throw try catch finally end"},
	// 2: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "def"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "class trait object type enum"},
	// 4: declaration
	{TOKEN_KEYWORD_DECLARATION, "val var lazy given extension"},
	// 5: import
	{TOKEN_KEYWORD_IMPORT, "import export package"},
	// 6: modifiers and other keywords
	{TOKEN_KEYWORD,
		"abstract final sealed implicit override private protected inline opaque open transparent " +
		"infix using extends with derives new forSome macro"},
	// 7: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 8: built-in constant
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "this super"},
}}

@(init, private = "file")
scala_words_init :: proc "contextless" () {
	keyword_table_init(&scala_words)
}

// Token in the low byte; the high byte selects the next-name capture:
// 1=function, 2=type. -1 for an ordinary name.
scala_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &scala_words, lhs, rhs)
}

// Scan a `"` or `"""` body from `h.ptr`. Bytes from `seg` are not yet emitted.
// Only non-raw, single-quoted bodies process backslash escapes.
// `expand` enables `name`, `${...}`, and `$$` for interpolated strings.
// Return 1 after the quote, 2 after `${`, 3 after an escaped line break
// at `h.end`, or 0 at `h.end` or a single-line string's raw line break.
// Emit `${` as punctuation.special. `nested` keeps `${` literal inside
// a string nested in an interpolation.
scala_string_body :: proc(h: ^Lexer, triple, expand, raw: bool, nested: u32) -> u32 {
	dollar, status: u32
	seg := h.ptr
	stop := h.ptr
	for {
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, '"', !triple, !triple)
			// a plain body has no `$` stop; zero, below `h.ptr`, makes an
			// interpolated one search for the next
			dollar = 0 if expand else stop
		}
		if h.ptr > dollar {
			dollar = scan_find_special(h, h.ptr, stop, '$', false, false)
		}
		h.ptr = dollar if dollar < stop else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == '"' {
			if !triple || byte_in_range(h, h.ptr + 1) == '"' && byte_in_range(h, h.ptr + 2) == '"' {
				// both trailing quotes read below `h.end`, so this cannot overshoot
				h.ptr += (3 if triple else 1)
				status = 1
				break
			}
			h.ptr += 1
			continue
		}
		// a raw line break ends a single-line string, unconsumed
		if is_newline(c) {
			break
		}
		if c == '\\' {
			if raw {
				c2 := byte_in_range(h, h.ptr + 1)
				h.ptr += (2 if in_set(c2, {'"', '\\'}) else 1)
				continue
			}
			if string_escape_at(h, seg) {
				status = 3
			}
			seg = h.ptr
			continue
		}
		// `$`: a splice, an escaped dollar, or a name
		seg = string_dollar_at(h, seg, 8, nested)
		if i32(seg) >= 0 {
			continue
		}
		return 2
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status
}

scala_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Scala_Carry :: struct #packed {
	expect, str_kind, interp, interp_kind: u32,
	member, import_ctx: bool,
}

// Saved when the main loop stops inside a long line.
Scala_Locals :: struct #packed {
	expect, str_kind, interp, interp_kind: u32,
	member, import_ctx, stream_root: bool,
}

// `str_kind` is 1 inside a `"` body, 2 inside `"""`, and 3 or 4 for their
// interpolated forms, 5 or 6 for `raw`, its body resuming at `h.ptr`;
// `interp` counts braces inside a `${` splice and `interp_kind` remembers
// which body to return to. `expect` is 1 after `def` and 2 after a type
// keyword; `member` is 1 after `.`; `import_ctx` is 1 on an import or
// package line, where dotted names are namespaces. All are
// checkpointed.
hl_scala :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SCALA)
	expect: u32
	member, import_ctx: bool
	str_kind, interp, interp_kind: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Scala_Locals)^
		expect = saved.expect
		member = saved.member
		import_ctx = saved.import_ctx
		str_kind = saved.str_kind
		interp = saved.interp
		interp_kind = saved.interp_kind
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.scala
			expect = saved.expect
			member = saved.member
			import_ctx = saved.import_ctx
			str_kind = saved.str_kind
			interp = saved.interp
			interp_kind = saved.interp_kind
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Scala_Locals)^ = {expect = expect, member = member, import_ctx = import_ctx,
				str_kind = str_kind, interp = interp, interp_kind = interp_kind, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// an open string body; every path here leaves its unemitted bytes
		// starting at `h.ptr`, as does a chunk boundary
		if str_kind != 0 {
			if h.ptr >= h.end {
				break
			}
			status := scala_string_body(h, (str_kind & 1) == 0, str_kind >= 3, str_kind >= 5, interp)
			if status == 2 {
				// `${` opened a splice: code until the matching `}`
				interp_kind = str_kind
				interp = 1
				str_kind = 0
			} else {
				// closed, or a single-line body cut by a raw line break; a
				// triple body, or a single-line one continued by an escaped
				// line break at `h.end`, stays open for the next chunk
				if status == 1 || (str_kind & 1) != 0 && status == 0 {
					str_kind = 0
				}
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		// an import line ends at its line break
		if import_ctx {
			if lex_gap_has_break(h, gap, h.ptr) {
				import_ctx = false
			}
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		c3 := byte_in_range(h, h.ptr + 2)
		// only `.` sets `member`, and comments and annotations keep it;
		// every other token clears it
		was_member := member
		member = false
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			member = was_member
			continue
		}
		if c == '/' && c2 == '*' {
			lex_nested_block_comment(h, pack32("/*"), pack32("*/"), TOKEN_COMMENT_DOC if c3 == '*' else TOKEN_COMMENT)
			member = was_member
			continue
		}
		// a string opener is emitted at once; its body is scanned at the top
		// of the loop, where it can also resume after a chunk boundary
		if c == '"' {
			str_kind = 1
			if c2 == '"' && c3 == '"' {
				str_kind = 2
				h.ptr += 2
			}
			h.ptr += 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			continue
		}
		e: u32
		// `'c'` and `'\n'` character literals, `'name` symbols
		if c == '\'' {
			if c2 == '\\' {
				e = lex_escape_end(h, h.ptr + 1)
				if c3 == 'u' {
					for {
						c3 = byte_in_range(h, e)
						if c3 != 'u' && !is_hex(c3) {
							break
						}
						e += 1
					}
				}
			} else {
				e = utf8_span_end(h, h.ptr + 2, h.end)
			}
			if c2 > 0 && !is_newline(c2) && byte_in_range(h, e) == '\'' {
				h.ptr = e + 1
				emit(h, TOKEN_STRING, lhs, h.ptr)
			} else if is_letter(c2) || c2 == '_' || c2 >= 128 {
				h.ptr += 1
				lex_scan_ident(h)
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
			} else {
				h.ptr += 1
				emit(h, TOKEN_NONE, lhs, h.ptr)
			}
			continue
		}
		if c == '`' {
			lex_raw_string(h, 96, false, TOKEN_VARIABLE)
			continue
		}
		if c == '@' && (is_letter(c2) || c2 == '_' || c2 >= 128) {
			h.ptr += 1
			scan_ident_run(h, '.')
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			member = was_member
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			// `s"..."`: an interpolator prefix, then the string opener
			if byte_in_range(h, rhs) == '"' {
				emit(h, TOKEN_FUNCTION, lhs, rhs)
				str_kind = 3
				if byte_in_range(h, rhs + 1) == '"' && byte_in_range(h, rhs + 2) == '"' {
					str_kind = 4
					h.ptr += 2
				}
				if rhs - lhs == 3 {
					if match_at(h, lhs, "raw") {
						str_kind += 2
					}
				}
				h.ptr += 1
				emit(h, TOKEN_STRING, rhs, h.ptr)
				expect = 0
				continue
			}
			// `package object util`: `object` ends the package line
			if import_ctx {
				if rhs - lhs == 6 && match_at(h, lhs, "object") {
					import_ctx = false
				}
			}
			kind := NONE
			if !was_member && !import_ctx {
				kind = scala_word_hl(h, lhs, rhs)
			}
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				if (kind >> 8) != 0 {
					expect = kind >> 8
				}
				if hl == TOKEN_KEYWORD_IMPORT {
					import_ctx = true
				}
			} else {
				p := lex_skip_space_at(h, rhs)
				if import_ctx {
					hl = TOKEN_NAMESPACE
				} else if expect != 0 {
					hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE
					expect = 0
				} else {
					// a block argument calls too: `xs.foreach { … }`
					c2 = byte_in_range(h, p)
					e = u32(c2 == '(' || c2 == '{')
					if was_member {
						hl = TOKEN_PROPERTY
						if is_upper(c) {
							hl = TOKEN_TYPE
						}
						if e != 0 {
							hl = TOKEN_FUNCTION_METHOD
						}
					} else if lex_is_const_case(h, lhs, rhs) {
						hl = TOKEN_CONSTANT
					} else if is_upper(c) {
						hl = TOKEN_TYPE
					} else {
						hl = TOKEN_FUNCTION if e != 0 else TOKEN_VARIABLE
					}
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			if interp != 0 {
				if c == '{' {
					interp += 1
				}
				if c == '}' {
					interp -= 1
					if interp == 0 {
						// the brace matching `${` returns to the string body
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						str_kind = interp_kind
						interp_kind = 0
						expect = 0
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			// `def foo[T]` rides its type parameters; any other bracket
			// ends a pending head
			if c != '[' && c != ']' {
				expect = 0
			}
			if c == '{' {
				import_ctx = false
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			if c == ';' {
				expect = 0
				import_ctx = false
			}
			continue
		}
		if c == '.' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = true
			continue
		}
		// a lone `:` ascribes a type; with more symbols it is an operator
		if c == ':' && !scala_is_op(c2) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if scala_is_op(c) {
			for {
				c2 = byte_in_range(h, h.ptr)
				if !scala_is_op(c2) {
					break
				}
				// a comment opener ends the run
				if c2 == '/' {
					c2 = byte_in_range(h, h.ptr + 1)
					if c2 == '/' || c2 == '*' {
						break
					}
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			expect = 0
			if c == '=' {
				import_ctx = false
			}
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.scala,
			Scala_Carry{expect = expect, member = member, import_ctx = import_ctx, str_kind = str_kind, interp = interp, interp_kind = interp_kind})
		h.stream_depth = false
	}
}
