// Ported from pierre/packages/highlights/src/langs/qml.wat (Apache-2.0)
#+private
package highlights

// Groups 1-7 double as `decl` values. Value types (group 11) count only where
// a type is expected, so `color: "red"` stays a binding.
qml_words := Keyword_Table{groups = {
	// 1: a type and a name follow
	{0, "property"},
	// 2: modifiers, a name may follow
	{0, "readonly required default"},
	// 3: next name is a signal
	{0, "signal"},
	// 4: next name is a function
	{0, "function"},
	// 5: next name is a component type
	{0, "component"},
	// 6: next name is an enum type
	{0, "enum"},
	// 7: an import line
	{0, "import"},
	// 8: other keywords
	{0, "pragma on"},
	// 9: property alias
	{0, "alias"},
	// 10: import qualifier
	{0, "as"},
	// 11: value types
	{0, "int bool real double string url var list color date point rect size font variant"},
}}

@(init, private = "file")
qml_words_init :: proc "contextless" () {
	keyword_table_init(&qml_words)
}

// The `;` that ends a value on this line outside brackets, quotes, and
// comments, or 0.
qml_value_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	depth: u32
	scan: for p < h.end {
		c := byte_at(h, p)
		p += 1
		if !in_set(c, {'\n', '\r', '"', '\'', '(', ')', '/', ';', '[', ']', '`', '{', '}'}) {
			continue
		}
		if in_set(c, {'\n', '\r'}) {
			break
		}
		if in_set(c, {'(', '[', '{'}) {
			depth += 1
			continue
		}
		if in_set(c, {')', ']', '}'}) {
			if depth == 0 {
				break
			}
			depth -= 1
			continue
		}
		if c == ';' {
			if depth != 0 {
				continue
			}
			return p - 1
		}
		if c == '/' {
			c = byte_in_range(h, p)
			if c == '/' || c == '*' {
				break
			}
			continue
		}
		for {
			p = scan_find_special(h, p, h.end, c, true, true)
			b := byte_in_range(h, p)
			if b == 0 || in_set(b, {'\n', '\r'}) {
				break scan
			}
			p += 1
			if b == c {
				continue scan
			}
			b = byte_in_range(h, p)
			if b == 0 || in_set(b, {'\n', '\r'}) {
				break scan
			}
			p += 1
		}
		break
	}
	return 0
}

// Returns 2 when the value goes on to the next line, else 0. Each range ends
// where the JS lexer stops by itself, so line-fed runs match whole ones.
// WARNING: an open value lives in `hl_qml`'s checkpointed `js`, not a stream
// region: closing a region clears every lexer's saved locals.
qml_js :: proc(h: ^Lexer, to: u32, reset: bool) -> u32 {
	save := h.end
	h.end = to
	h.ecma_features = 0
	h.tsx_streaming = true
	h.tsx_stream_expression_close = 1
	h.tsx_stream_expression_closed = false
	if reset {
		h.tsx_stream_expression_depth = 0
	}
	hl_ecma_impl(h, reset)
	h.end = save
	return 0 if h.tsx_stream_expression_closed else u32(((h.brk_sp | h.tsx_stream_mode) |
		h.js_template_lex_sp) != 0) << 1
}

// Saved when a chunk ends and loaded when the next one starts.
Qml_Carry :: struct #packed {
	js, decl, params: u32,
	enum_, member, bind: bool,
}

// Saved when the main loop stops inside a long line.
Qml_Locals :: struct #packed {
	js, line_end, decl, params: u32,
	enum_, member, bind, stream_root: bool,
}

// `js`: 1 when a value starts at `h.ptr`, 2 while one goes on. `decl`: what comes
// next, 1-7 as the keyword groups, 8 a function body or result type, 9 a
// parameter type, 10 an enum body, 11-12 a signal or function parameter list.
// `bind`: 1 after a binding name.
hl_qml :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_QML)
	hl, js, line_end, decl, params: u32
	enum_, member, bind, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Qml_Locals)^
		js = saved.js
		line_end = saved.line_end
		decl = saved.decl
		params = saved.params
		enum_ = saved.enum_
		member = saved.member
		bind = saved.bind
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.qml
			js = saved.js
			decl = saved.decl
			params = saved.params
			enum_ = saved.enum_
			member = saved.member
			bind = saved.bind
		}
		line_end = 0
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Qml_Locals)^ = {js = js, line_end = line_end, decl = decl, params = params, enum_ = enum_,
				member = member, bind = bind, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		p: u32
		if js != 0 {
			if h.ptr >= h.end {
				break
			}
			p = 0
			if js == 1 {
				p = qml_value_end(h, h.ptr)
			}
			if p == 0 {
				if h.ptr >= line_end {
					line_end = lex_find_either(h, h.ptr, '\n', '\r')
				}
				p = line_end
				if byte_in_range(h, p) == '\r' {
					p += 1
				}
				if byte_in_range(h, p) == '\n' {
					p += 1
				}
			}
			js = qml_js(h, p, js == 1)
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		if decl == 7 {
			if lex_gap_has_break(h, gap, h.ptr) {
				decl = 0
			}
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '*' &&
				byte_in_range(h, lhs + 3) != '/' else TOKEN_COMMENT)
			continue
		}
		at_member := member
		member = false
		d := decl
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			n := byte_in_range(h, lex_skip_space_at(h, rhs))
			g: u32 = 0
			if !at_member {
				g = keyword_group(h, &qml_words, lhs, rhs)
			}
			upper := is_upper(c)
			decl = 0
			classified: {
				if d == 7 {
					hl = TOKEN_KEYWORD_IMPORT if g == 10 else TOKEN_NAMESPACE
					decl = 7
					break classified
				}
				if d == 1 || d - 8 <= 1 || params != 0 && is_ident_start(n) {
					hl = TOKEN_TYPE_BUILTIN if g == 11 else (TOKEN_KEYWORD_DECLARATION if g == 9 else TOKEN_TYPE)
					decl = d if n == '.' || n == '<' else (2 if d == 1 else (8 if d == 8 else 0))
					break classified
				}
				if params != 0 {
					hl = TOKEN_VARIABLE_PARAMETER
					break classified
				}
				if d == 2 && g != 1 {
					hl = TOKEN_PROPERTY
					bind = n == ':'
					break classified
				}
				if d - 3 <= 1 {
					hl = TOKEN_FUNCTION_DEFINITION
					decl = d + 8
					break classified
				}
				if d - 5 <= 1 {
					hl = TOKEN_TYPE
					decl = 10 if d == 6 else 0
					bind = n == ':'
					break classified
				}
				if enum_ {
					hl = TOKEN_CONSTANT
					break classified
				}
				if n == ':' {
					bind = true
					hl = TOKEN_PROPERTY
					if match_at(h, lhs, "on") && is_upper(byte_at(h, lhs + 2)) {
						hl = TOKEN_FUNCTION
					}
					if rhs - lhs == 2 && match_at(h, lhs, "id") {
						hl = TOKEN_KEYWORD
					}
					break classified
				}
				if g - 1 <= 7 {
					hl = TOKEN_KEYWORD if g == 8 else (TOKEN_KEYWORD_IMPORT if g == 7 else TOKEN_KEYWORD_DECLARATION)
					decl = 0 if g == 8 else g
					break classified
				}
				if n == '(' {
					hl = TOKEN_FUNCTION_METHOD if at_member else TOKEN_FUNCTION
					break classified
				}
				// `anchors {` and `anchors.` group properties; other capitalized names are types
				hl = TOKEN_TYPE if upper else (TOKEN_PROPERTY if at_member || n == '{' || n == '.' else TOKEN_VARIABLE)
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if in_set(c, {'"', '\'', '`'}) {
			lex_string(h, c, false, TOKEN_STRING)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		decl = 0
		if c == ':' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			if bind {
				bind = false
				p = lex_skip_space_at(h, h.ptr)
				c = byte_in_range(h, p)
				js = u32(c != 0 && c != '[' && !in_set(c, {'\n', '\r'}))
				if is_upper(c) {
					h.ptr = p
					scan_ident_run(h, '.')
					c = byte_in_range(h, lex_skip_space_at(h, h.ptr))
					h.ptr = lhs + 1
					if c == '{' {
						js = 0
					}
				}
				continue
			}
			if params != 0 {
				decl = 9
			}
			if d == 8 {
				decl = 8
			}
			continue
		}
		if c == '.' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = true
			decl = d
			continue
		}
		if c == '{' {
			if d == 8 {
				h.ptr = lhs
				js = 1
				continue
			}
			enum_ = d == 10
			params = 0
		}
		if c == '}' {
			enum_ = false
			params = 0
		}
		if c == '(' {
			if d >= 11 {
				params = d - 10
			}
		}
		if c == ')' {
			if params == 2 {
				decl = 8
			}
			params = 0
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ',' || c == ';' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// operators keep a pending type going through `list<Item>`
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			decl = d
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.qml,
			Qml_Carry{js = js, decl = decl, params = params, enum_ = enum_, member = member, bind = bind})
		h.stream_depth = false
	}
}
