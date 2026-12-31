// Ported from pierre/packages/highlights/src/langs/gleam.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `gleam_word_hl` below.
gleam_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL, "case if else panic todo assert echo use"},
	// 2: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "type"},
	// 4: declaration
	{TOKEN_KEYWORD_DECLARATION, "let const pub opaque auto delegate derive implement macro test"},
	// 5: import
	{TOKEN_KEYWORD_IMPORT, "import as"},
	// 6: booleans
	{TOKEN_BOOLEAN, "True False"},
	{TOKEN_CONSTANT_BUILTIN, "Nil"},
}}

@(init, private = "file")
gleam_words_init :: proc "contextless" () {
	keyword_table_init(&gleam_words)
}

// Token in the low byte; the high byte selects the next-name capture:
// 1=function, 2=type. -1 for an ordinary name.
gleam_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &gleam_words, lhs, rhs)
}

// Returns 1 while the body is open at `h.end`, 0 past the closing quote.
gleam_string_body :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) == '"' {
			h.ptr += 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return false
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		e := lex_escape_end(h, h.ptr)
		if byte_in_range(h, h.ptr + 1) == 'u' && byte_in_range(h, h.ptr + 2) == '{' {
			e = scan_hex_run(h, h.ptr + 3, 6)
			e += u32(byte_in_range(h, e) == '}')
		}
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return true
}

gleam_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '|'})
}

// Saved when a chunk ends and loaded when the next one starts.
Gleam_Carry :: struct #packed {
	expect: u32,
	member, import_ctx, type_ctx, fn_head, str: bool,
}

// Saved when the main loop stops inside a long line.
Gleam_Locals :: struct #packed {
	expect: u32,
	member, import_ctx, type_ctx, fn_head, str, stream_root: bool,
}

// `expect` is 1 after `fn` and 2 after `type`, naming the next capture.
// `import_ctx` is 1 on an `import` line, where names are module paths.
// `type_ctx` is 1 after a `:` annotation or a return `->`, where an
// uppercase name before `(` is a type rather than a constructor; `fn_head`
// is 1 between `fn` and its body, where `->` opens the return type
// rather than a case clause. `member` is 1 after `.`. All are
// checkpointed, as is `str`, 1 while a string is open at a chunk end.
hl_gleam :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GLEAM)
	expect: u32
	member, import_ctx, type_ctx, fn_head, str, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Gleam_Locals)^
		expect = saved.expect
		member = saved.member
		import_ctx = saved.import_ctx
		type_ctx = saved.type_ctx
		fn_head = saved.fn_head
		str = saved.str
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.gleam
			expect = saved.expect
			member = saved.member
			import_ctx = saved.import_ctx
			type_ctx = saved.type_ctx
			fn_head = saved.fn_head
			str = saved.str
		}
		if str {
			str = gleam_string_body(h, h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Gleam_Locals)^ = {expect = expect, member = member, import_ctx = import_ctx,
				type_ctx = type_ctx, fn_head = fn_head, str = str, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		// an import line ends at its line break
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			import_ctx = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		c3 := byte_in_range(h, h.ptr + 2)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' else TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			h.ptr = lhs + 1
			str = gleam_string_body(h, lhs)
			member = false
			continue
		}
		if c == '@' && is_ident_start(c2) {
			h.ptr += 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			continue
		}
		// an identifier start other than `$`
		if c >= 0x80 || is_letter(c) || c == '_' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			p := lex_skip_space_at(h, rhs)
			kind := NONE if member || import_ctx else gleam_word_hl(h, lhs, rhs)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				expect = kind >> 8
				if expect == 1 {
					fn_head = true
				}
				if expect == 2 {
					type_ctx = true
				}
				// `import` starts a module path
				if hl == TOKEN_KEYWORD_IMPORT && rhs - lhs == 6 {
					import_ctx = true
				}
			} else if import_ctx {
				hl = TOKEN_KEYWORD_IMPORT if rhs - lhs == 2 && match_at(h, lhs, "as") else TOKEN_NAMESPACE
			} else if expect != 0 {
				hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE
				expect = 0
			} else if is_upper(c) {
				// a constructor applies outside type context
				hl = TOKEN_CONSTRUCTOR if byte_in_range(h, rhs) == '(' && !type_ctx else TOKEN_TYPE
			} else if member {
				hl = TOKEN_FUNCTION_METHOD if byte_in_range(h, p) == '(' else TOKEN_PROPERTY
			} else if byte_in_range(h, rhs) == '(' {
				hl = TOKEN_FUNCTION
			} else {
				// `name:` labels arguments and fields
				if byte_in_range(h, p) == ':' && byte_in_range(h, p + 1) != ':' {
					hl = TOKEN_VARIABLE_PARAMETER
				} else {
					hl = TOKEN_VARIABLE
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = false
			// a bracket ends a pending head; braces, closers, and `]` leave
			// type context
			expect = 0
			if c != '(' {
				type_ctx = false
			}
			if c == '{' || c == '}' {
				fn_head = false
				import_ctx = false
			}
			continue
		}
		if c == ',' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			type_ctx = false
			continue
		}
		if c == ':' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			type_ctx = true
			continue
		}
		if c == '.' {
			if c2 == '.' {
				h.ptr += 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			} else {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = is_ident_start(c2)
				import_ctx = false
			}
			continue
		}
		if c == '#' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		// `/` separates module path segments on an import line
		if c == '/' && import_ctx {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if gleam_is_op(c) {
			// `.` joins a float operator such as `+.` or `<=.`
			for gleam_is_op(byte_in_range(h, h.ptr)) || byte_in_range(h, h.ptr) == '.' {
				if byte_in_range(h, h.ptr) == '/' && byte_in_range(h, h.ptr + 1) == '/' {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			expect = 0
			// `->` after a parameter list opens the return type; `=` starts
			// a value
			if h.ptr - lhs == 2 {
				if match_at(h, lhs, "->") {
					type_ctx = fn_head
				}
			}
			if c == '=' {
				type_ctx = false
			}
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.gleam,
			Gleam_Carry{expect = expect, member = member, import_ctx = import_ctx, type_ctx = type_ctx, fn_head = fn_head, str = str})
		h.stream_depth = false
	}
}
