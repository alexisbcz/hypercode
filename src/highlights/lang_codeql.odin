// Ported from pierre/packages/highlights/src/langs/codeql.wat (Apache-2.0)
#+private
package highlights

// Bits 8 and up: the name a declaration keyword expects next, 1 a module,
// 2 a type, 3 a predicate definition.
codeql_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_IMPORT + 256, "import"},
	{TOKEN_KEYWORD_DECLARATION + 256, "module"},
	{TOKEN_KEYWORD_DECLARATION + 512, "class newtype"},
	{TOKEN_KEYWORD_DECLARATION + 768, "predicate"},
	{TOKEN_KEYWORD_DECLARATION, "signature"},
	{TOKEN_KEYWORD_CONTROL, "from where select exists forall forex if then else"},
	{TOKEN_KEYWORD_OPERATOR, "and or not implies instanceof in"},
	{TOKEN_KEYWORD,
		"extends implements as order by asc desc abstract cached external final library override " +
		"private query transient deprecated additional default count sum min max avg concat rank " +
		"strictcount strictsum strictconcat unique any none"},
	{TOKEN_VARIABLE_SPECIAL, "this result super"},
	{TOKEN_TYPE_BUILTIN, "int string boolean float date"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_ATTRIBUTE, "pragma bindingset language"},
}}

@(init, private = "file")
codeql_words_init :: proc "contextless" () {
	keyword_table_init(&codeql_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Codeql_Carry :: struct #packed {
	expect: u32,
}

// Saved when the main loop stops inside a long line.
Codeql_Locals :: struct #packed {
	expect: u32,
	stream_root: bool,
}

// `expect` names the next name: 1 a module (kept along `a.b.c`), 2 a type,
// 3 a predicate definition, 4 a name after a type, which defines a
// predicate when `(` follows: `string getName()`. It is checkpointed.
hl_codeql :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CODEQL)
	hl, expect: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Codeql_Locals)^
		expect = saved.expect
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.codeql
			expect = saved.expect
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Codeql_Locals)^ = {expect = expect, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		// `/** ... */` is QLDoc, but `/**/` is empty
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '*' &&
				byte_in_range(h, lhs + 3) != '/' else TOKEN_COMMENT)
			continue
		}
		was := expect
		expect = 0
		if c == '"' {
			lex_string(h, '"', false, TOKEN_STRING)
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// `@expr`: a database type
		if c == '@' && is_ident_start(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_TYPE, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			// `p` and `c2`: the two bytes after the name and its blanks
			g := lex_skip_space_at(h, rhs)
			p := byte_in_range(h, g)
			c2 = byte_in_range(h, g + 1)
			g = keyword_value(h, &codeql_words, lhs, rhs)
			classified: {
				if i32(g) >= 0 {
					hl = g & 255
					expect = g >> 8
					if hl == TOKEN_TYPE_BUILTIN {
						expect = 4
					}
					// `pragma[inline]` and `bindingset[x, y]` are one annotation
					if hl == TOKEN_ATTRIBUTE && byte_in_range(h, rhs) == '[' {
						p = scan_find_special(h, rhs, h.end, ']', false, true)
						if byte_in_range(h, p) == ']' {
							rhs = p + 1
						}
					}
					break classified
				}
				// `DataFlow::Node`
				hl = TOKEN_NAMESPACE
				if p == ':' && c2 == ':' {
					break classified
				}
				if was == 1 {
					expect = u32(p == '.')
					break classified
				}
				hl = TOKEN_FUNCTION_DEFINITION
				if was == 3 {
					break classified
				}
				if was == 2 || is_upper(c) {
					hl = TOKEN_TYPE
					expect = 4
					break classified
				}
				if p == '(' {
					if was == 4 {
						break classified
					}
					hl = TOKEN_FUNCTION
					break classified
				}
				// `x.getName()` is a call above; a bare member is a field
				hl = TOKEN_PROPERTY if lhs > h.src_base && byte_at(h, lhs - 1) == '.' else TOKEN_VARIABLE
				if hl == TOKEN_PROPERTY && c2 == '(' {
					if p == '+' || p == '*' {
						hl = TOKEN_FUNCTION
					}
				}
			}
			emit(h, hl, lhs, rhs)
			h.ptr = rhs
			continue
		}
		h.ptr = lhs + 1
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == '.' && c2 == '.' {
			h.ptr = lhs + 2
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', '.', ':', ';'}) {
			h.ptr += u32(c == ':' && c2 == ':')
			// a module path continues through `.` and `::`
			if was == 1 && c != ',' {
				expect = 1
			}
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '|'}) {
			h.ptr += u32(c2 == '=')
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.codeql, Codeql_Carry{expect = expect})
		h.stream_depth = false
	}
}
