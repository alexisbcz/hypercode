// Ported from pierre/packages/highlights/src/langs/groovy.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `hl_groovy`. The high byte of a
// declaration value names the next name's capture: 1 after `def`, where
// the name is a function when `(` follows, 2 a type.
groovy_words := Keyword_Table{groups = {
	// 1: control flow
	{TOKEN_KEYWORD_CONTROL,
		"if else for while do switch case default break continue return throw throws try catch " +
		"finally assert yield"},
	// 2: next name is a function or variable
	{TOKEN_KEYWORD_DECLARATION + 256, "def"},
	// 3: next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "class interface trait enum record"},
	// 4: modifiers and other declarations
	{TOKEN_KEYWORD_DECLARATION,
		"var final static abstract synchronized transient volatile native strictfp public private " +
		"protected extends implements"},
	// 5
	{TOKEN_KEYWORD_IMPORT, "import package"},
	// 6
	{TOKEN_KEYWORD, "new"},
	// 7
	{TOKEN_KEYWORD_OPERATOR, "in as instanceof"},
	// 8: primitive types
	{TOKEN_TYPE_BUILTIN, "boolean byte char short int long float double void"},
	// 9
	{TOKEN_BOOLEAN, "true false"},
	// 10
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "this super it"},
}}

@(init, private = "file")
groovy_words_init :: proc "contextless" () {
	keyword_table_init(&groovy_words)
}

// Token in the low byte and the next-name capture in the high byte, or -1
// for an ordinary name.
groovy_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &groovy_words, lhs, rhs)
}

// Scan a string body from `h.ptr` with the bytes since `seg` still unemitted.
// `q` is the quote byte and `triple` selects the three-quote form; a
// double-quoted body (`expand`) is a GString with `name`.path` values and
// `${` splices. Backslash escapes are emitted separately. Returns 1 past
// the closer, 2 past a `${` that opens a splice - emitted as
// punctuation.special, the caller lexes the expression - 3 when an
// escaped line break ends exactly at `h.end`, and 0 when the body stops at
// `h.end` or at the raw line break of a single-line string. `nested` is
// nonzero inside a splice, where a nested string keeps `${` plain.
groovy_string_body :: proc(h: ^Lexer, q, triple: u32, expand: bool, nested, seg: u32) -> u32 {
	seg := seg
	dollar, status: u32
	stop := h.ptr
	for {
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, q, true, triple == 0)
			// a plain body has no `$` stop; zero, below `h.ptr`, makes a
			// GString search for the next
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
		if c == q {
			if triple == 0 ||
				(byte_in_range(h, h.ptr + 1) == '$' if triple == 2 else byte_in_range(h, h.ptr + 1) == q &&
					byte_in_range(h, h.ptr + 2) == q) {
				h.ptr += (3 if triple == 1 else (triple >> 1) + 1)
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
			if (u32(q == '/') & (triple | u32(byte_in_range(h, h.ptr + 1) != '/'))) != 0 {
				h.ptr += 1
				continue
			}
			if string_escape_at(h, seg) {
				status = 3
			}
			seg = h.ptr
			continue
		}
		if triple == 2 {
			c = byte_in_range(h, h.ptr + 1)
			if c == '/' || c == '$' {
				emit(h, TOKEN_STRING, seg, h.ptr)
				seg = h.ptr
				h.ptr += 2
				emit(h, TOKEN_STRING_ESCAPE, seg, h.ptr)
				seg = h.ptr
				continue
			}
		}
		// `$`: a splice or a dotted value path
		seg = string_dollar_at(h, seg, 16, nested)
		if i32(seg) >= 0 {
			continue
		}
		return 2
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status
}

groovy_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Groovy_Carry :: struct #packed {
	str_kind, seg, interp, interp_kind, expect: u32,
	member, import_ctx, prev_type, stmt_head: bool,
}

// Saved when the main loop stops inside a long line.
Groovy_Locals :: struct #packed {
	str_kind, seg, interp, interp_kind, expect: u32,
	member, import_ctx, prev_type, stmt_head, stream_root: bool,
}

// `str_kind` is 1 inside a `'` body, 2 inside `'''`, 3 inside a `"`
// GString, 4 inside `"""`, 5 inside a slashy `/re/`, and 6 inside a
// dollar-slashy `$/ /$`, with `seg` the start of the bytes not yet
// emitted; `interp` counts braces inside a `${` splice and `interp_kind`
// remembers which body to return to. `expect` is 1 after `def` and 2
// after a type keyword; `member` is 1 after `.`; `import_ctx` is 1 on an
// import or package line; `prev_type` is 1 after a type name, so the name
// before `(` is a method definition; `stmt_head` is 1 before the first
// token of a statement, where a bare word followed by an argument is a
// command call such as `println "x"` or `dependencies {`. All are
// checkpointed.
hl_groovy :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GROOVY)
	str_kind, seg, interp, interp_kind, expect: u32
	member, import_ctx, prev_type, stmt_head, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Groovy_Locals)^
		str_kind = saved.str_kind
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		expect = saved.expect
		member = saved.member
		import_ctx = saved.import_ctx
		prev_type = saved.prev_type
		stmt_head = saved.stmt_head
		stream_root = saved.stream_root
	} else {
		stmt_head = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.groovy
			str_kind = saved.str_kind
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
			expect = saved.expect
			member = saved.member
			import_ctx = saved.import_ctx
			prev_type = saved.prev_type
			stmt_head = saved.stmt_head
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Groovy_Locals)^ = {str_kind = str_kind, seg = seg, interp = interp,
				interp_kind = interp_kind, expect = expect, member = member, import_ctx = import_ctx,
				prev_type = prev_type, stmt_head = stmt_head, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// an open string body; `seg` is zero across a chunk boundary, where
		// the body resumes at the chunk start
		if str_kind != 0 {
			if h.ptr >= h.end {
				seg = 0
				break
			}
			if seg == 0 {
				seg = h.ptr
			}
			status := groovy_string_body(h, '/' if str_kind >= 5 else (34 if str_kind >= 3 else 39),
				2 if str_kind == 6 else u32((str_kind & 1) == 0), str_kind >= 3, interp, seg)
			seg = h.ptr
			if status == 2 {
				interp_kind = str_kind
				interp = 1
				str_kind = 0
				seg = 0
			} else {
				// closed, or a single-line body cut by a raw line break; a
				// triple body, or a single-line one continued by an escaped
				// line break at `h.end`, stays open for the next chunk
				if status == 1 || (str_kind & 1) != 0 && status == 0 {
					str_kind = 0
					seg = 0
				}
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		// a line break ends an import line and starts a statement
		if lex_gap_has_break(h, gap, h.ptr) {
			import_ctx = false
			stmt_head = true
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
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '*' &&
				byte_in_range(h, h.ptr + 3) != '/' else TOKEN_COMMENT)
			continue
		}
		// a `#!` line opens a script
		if lhs == h.doc_start && c == '#' && c2 == '!' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		// string openers are emitted at once; the body is scanned at the top
		// of the loop, where it can also resume after a chunk boundary
		if c == '"' || c == '\'' {
			str_kind = 3 if c == '"' else 1
			if c2 == c && c3 == c {
				str_kind += 1
				h.ptr += 2
			}
			h.ptr += 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			seg = h.ptr
			member = false
			prev_type = false
			stmt_head = false
			continue
		}
		if c == '@' && (c2 >= 0x80 || is_letter(c2) || c2 == '_') {
			h.ptr += 1
			scan_ident_run(h, '.')
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			stmt_head = false
			continue
		}
		p: u32
		pc: u32
		if is_ident_start(c) {
			if c2 == '/' {
				if c == '$' {
					h.ptr = lhs + 2
					emit(h, TOKEN_STRING, lhs, h.ptr)
					str_kind = 6
					seg = h.ptr
					member = false
					prev_type = false
					stmt_head = false
					continue
				}
			}
			lex_scan_ident(h)
			rhs := h.ptr
			p = lex_skip_space_at(h, rhs)
			pc = byte_in_range(h, p)
			kind := NONE if member || import_ctx else groovy_word_hl(h, lhs, rhs)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				if (kind >> 8) != 0 {
					expect = kind >> 8
				}
				if hl == TOKEN_KEYWORD_IMPORT {
					import_ctx = true
				}
				prev_type = hl == TOKEN_TYPE_BUILTIN
			} else {
				if import_ctx {
					hl = TOKEN_NAMESPACE
					if rhs - lhs == 6 && match_at(h, lhs, "static") {
						hl = TOKEN_KEYWORD_DECLARATION
					}
				} else if expect != 0 {
					// `def name(` defines a method, `def name =` a variable
					hl = TOKEN_TYPE
					if expect == 1 {
						hl = TOKEN_FUNCTION_DEFINITION if pc == '(' else TOKEN_VARIABLE
					}
					expect = 0
				} else if member {
					hl = TOKEN_PROPERTY
					if is_upper(c) {
						hl = TOKEN_TYPE
					}
					if pc == '(' || pc == '{' {
						hl = TOKEN_FUNCTION_METHOD
					}
				} else if lex_is_const_case(h, lhs, rhs) {
					hl = TOKEN_CONSTANT
				} else if is_upper(c) {
					hl = TOKEN_TYPE
				} else if pc == '(' {
					hl = TOKEN_FUNCTION_DEFINITION if prev_type else TOKEN_FUNCTION
				} else {
					// `key:` names an argument or map entry;
					// a command call heads its statement
					if byte_in_range(h, rhs) == ':' && byte_in_range(h, rhs + 1) != ':' {
						hl = TOKEN_PROPERTY
					} else {
						hl = TOKEN_FUNCTION if stmt_head && !prev_type && (is_ident_start(pc) || is_digit(pc) ||
							in_set(pc, {'"', '\'', '{'})) else TOKEN_VARIABLE
					}
				}
				prev_type = hl == TOKEN_TYPE
			}
			emit(h, hl, lhs, rhs)
			member = false
			stmt_head = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			prev_type = false
			stmt_head = false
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
						seg = h.ptr
						member = false
						expect = 0
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = false
			// `List<T>[]` rides its brackets; a brace starts a statement
			if c != '[' && c != ']' {
				expect = 0
				prev_type = false
			}
			stmt_head = c == '{' || c == '}'
			if c == '{' {
				import_ctx = false
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			if c == ';' {
				expect = 0
				import_ctx = false
				prev_type = false
				stmt_head = true
			}
			continue
		}
		if c == '.' && c2 != '.' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = true
			stmt_head = false
			continue
		}
		if groovy_is_op(c) || c == '.' {
			if c == '/' {
				p = lhs
				pc = 0
				for p > h.src_base {
					p -= 1
					pc = byte_at(h, p)
					if !is_blank(pc) {
						break
					}
				}
				if pc == 'n' || pc == 'e' {
					p -= (5 if pc == 'n' else 3)
					if p >= h.src_base && (match_at(h, p, "return") if pc == 'n' else match_at(h, p, "case")) && (p == h.src_base ||
						!is_ident_continue(byte_at(h, p - 1))) {
						pc = 0
					}
				}
				if (pc == '+' || pc == '-') && p > h.src_base {
					if byte_at(h, p - 1) == pc {
						pc = ')'
					}
				}
				if stmt_head || pc <= ' ' ||
					in_set(pc,
						{'!', '%', '&', '(', '*', '+', ',', '-', ':', ';', '<', '=', '>', '?', '[', '{', '|', '~'}) {
					h.ptr = lhs + 1
					emit(h, TOKEN_STRING, lhs, h.ptr)
					str_kind = 5
					seg = h.ptr
					member = false
					prev_type = false
					stmt_head = false
					continue
				}
			}
			for {
				c3 = byte_in_range(h, h.ptr)
				if !groovy_is_op(c3) && c3 != '.' {
					break
				}
				// `/` only starts an operator run: `=~/re/`, `=//`
				if c3 == '/' && h.ptr != lhs {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = h.ptr - lhs == 2 && (match_at(h, lhs, "?.") || match_at(h, lhs, "*."))
			// a lone `:` ends a case label, so a statement follows it
			stmt_head = c == ':' && h.ptr - lhs == 1
			// `<`, `>`, and `?` glue a generic or nullable type together
			if !lex_is_type_glue(h, lhs, h.ptr) {
				expect = 0
				prev_type = false
			}
			if c == '=' {
				import_ctx = false
			}
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
		stmt_head = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.groovy,
			Groovy_Carry{str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, expect = expect, member = member, import_ctx = import_ctx, prev_type = prev_type, stmt_head = stmt_head})
		h.stream_depth = false
	}
}
