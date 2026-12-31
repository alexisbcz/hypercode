// Ported from pierre/packages/highlights/src/langs/coffee.wat (Apache-2.0)
#+private
package highlights

// Token in the low seven bits. Bits 7-8: a `/` after the word is 0 a regex, 1 a
// division, 2 a regex only when spaced. Bit 9: the next name is a class, bit 10
// a type.
coffee_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if do in of by for own try else then when loop while until break catch throw yield await " +
		"switch unless return finally continue"},
	{TOKEN_KEYWORD_DECLARATION + 512, "class"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "extends"},
	{TOKEN_KEYWORD_OPERATOR, "is or and not isnt delete typeof instanceof"},
	{TOKEN_KEYWORD + 512, "new"},
	{TOKEN_KEYWORD, "debugger"},
	{TOKEN_BOOLEAN + 128, "on no off yes true false"},
	{TOKEN_CONSTANT_BUILTIN + 128, "NaN null Infinity undefined"},
	{TOKEN_VARIABLE_SPECIAL + 256, "this super arguments"},
	{TOKEN_KEYWORD_IMPORT, "as from import export default"},
}}

@(init, private = "file")
coffee_words_init :: proc "contextless" () {
	keyword_table_init(&coffee_words)
}

// Whether `->` or `=>` follows `p` on its line, after an optional flat
// parameter list.
coffee_arrow_at :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	p = lex_skip_space_at(h, p)
	if byte_in_range(h, p) == '(' {
		for {
			p += 1
			c := byte_in_range(h, p)
			if c == ')' {
				break
			}
			if c == 0 || in_set(c, {'\n', '\r', '('}) {
				return false
			}
		}
		p = lex_skip_space_at(h, p + 1)
	}
	return (byte_in_range(h, p) == '-' || byte_in_range(h, p) == '=') && byte_in_range(h, p + 1) == '>'
}

// Returns 0 at the line break or `h.end`; an escape never carries it past the line.
coffee_regex :: proc(h: ^Lexer) -> bool {
	class: bool
	for {
		h.ptr += 1
		c := byte_in_range(h, h.ptr)
		if h.ptr >= h.end {
			break
		}
		if in_set(c, {'\n', '\r'}) {
			break
		}
		if c == '\\' {
			c = byte_in_range(h, h.ptr + 1)
			if in_set(c, {'\n', '\r'}) || h.ptr + 1 >= h.end {
				continue
			}
			h.ptr += 1
			continue
		}
		if c - '[' <= 2 {
			class = c == '['
		}
		if c != '/' || class {
			continue
		}
		h.ptr += 1
		lex_scan_ident(h)
		return true
	}
	return false
}

// `lq`: the quote byte, plus 256 for `'''`, `"""`, or `///`. `nested`: a literal
// inside an interpolation, which keeps `#{` as text. Returns 1 past the closer,
// 2 past `#{`, 0 at `h.end`.
coffee_literal :: proc(h: ^Lexer, lq, nested: u32) -> u32 {
	q := lq & 255
	triple := lq >> 8
	hl := TOKEN_STRING_REGEX if q == '/' else TOKEN_STRING
	seg := h.ptr
	for {
		h.ptr = scan_find3(h, h.ptr, q, '\\', q if q == 39 else '#')
		if h.ptr >= h.end {
			emit(h, hl, seg, h.ptr)
			return 0
		}
		c := byte_at(h, h.ptr)
		if c == '\\' {
			emit(h, hl, seg, h.ptr)
			e := lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = e
			continue
		}
		if c == '#' {
			if nested == 0 && byte_in_range(h, h.ptr + 1) == '{' {
				emit(h, hl, seg, h.ptr)
				seg = h.ptr
				h.ptr += 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, seg, h.ptr)
				return 2
			}
			// a chunk starts a line, so its first byte follows a line break
			if q == '/' && (h.ptr <= h.src_base || is_space(byte_at(h, h.ptr - 1))) {
				emit(h, hl, seg, h.ptr)
				lex_line_comment(h, 1, TOKEN_COMMENT)
				seg = h.ptr
				continue
			}
			h.ptr += 1
			continue
		}
		h.ptr += 1
		if triple != 0 {
			if byte_in_range(h, h.ptr) != q || byte_in_range(h, h.ptr + 1) != q {
				continue
			}
			h.ptr += 2
		}
		if q == '/' {
			lex_scan_ident(h)
		}
		emit(h, hl, seg, h.ptr)
		return 1
	}
}

// Each line is its own JavaScript range, so line-fed chunks match whole runs.
coffee_js :: proc(h: ^Lexer, triple: u32) -> u32 {
	for {
		p := h.ptr
		for {
			p = scan_find_special(h, p, h.end, '`', true, true)
			if p >= h.end {
				break
			}
			// an escape skips its byte, but never a line break
			if byte_at(h, p) == '\\' {
				c := byte_in_range(h, p + 1)
				p = p + 1 if is_newline(c) else lex_escape_end(h, p)
				continue
			}
			if byte_at(h, p) != '`' {
				break
			}
			if triple == 0 {
				break
			}
			if byte_in_range(h, p + 1) == '`' && byte_in_range(h, p + 2) == '`' {
				break
			}
			p += 1
		}
		if h.ptr < p {
			save := h.end
			h.end = p
			hl_js(h)
			ecma_reset(h)
			h.end = save
			h.ptr = p
		}
		if p >= h.end {
			return 0
		}
		if byte_at(h, p) == '`' {
			h.ptr = p + (3 if triple != 0 else 1)
			emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
			return 1
		}
		h.ptr = p + 1
		emit_gap(h, p, h.ptr)
	}
}

// Saved when a chunk ends and loaded when the next one starts.
Coffee_Carry :: struct #packed {
	lq, iq, depth, prev, decl: u32,
	member, params, param, divide: bool,
}

// Saved when the main loop stops inside a long line.
Coffee_Locals :: struct #packed {
	lq, iq, depth, prev, decl: u32,
	member, params, param, divide, stream_root: bool,
}

// `lq`: the open literal; `iq`: the literal an interpolation suspends; `depth`:
// braces inside it. `prev`: a `/` after the last token is 0 a regex, 1 a
// division, 2 a regex only when spaced (`f /x/` calls f). `divide`: a spaced
// `/` on this line was a division. A line break ends any expression for `/`.
hl_coffee :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_COFFEE)
	hl, lhs, lq, iq, depth, prev: u32
	member: bool
	decl: u32
	params, param, divide, stream_root, value, value3, value4: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Coffee_Locals)^
		lq = saved.lq
		iq = saved.iq
		depth = saved.depth
		prev = saved.prev
		member = saved.member
		decl = saved.decl
		params = saved.params
		param = saved.param
		divide = saved.divide
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.coffee
			lq = saved.lq
			iq = saved.iq
			depth = saved.depth
			prev = saved.prev
			member = saved.member
			decl = saved.decl
			params = saved.params
			param = saved.param
			divide = saved.divide
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Coffee_Locals)^ = {lq = lq, iq = iq, depth = depth, prev = prev, member = member,
				decl = decl, params = params, param = param, divide = divide, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		tok: {
			v: u32
			if lq != 0 {
				if h.ptr >= h.end {
					break
				}
				v = coffee_js(h, lq >> 8) if (lq & 255) == '`' else coffee_literal(h, lq, iq)
				if v == 0 {
					break
				}
				if v == 2 {
					iq = lq
					depth = 0
					prev = 0
				} else {
					prev = 1
				}
				lq = 0
				continue
			}
			gap := h.ptr
			scan_whitespace(h)
			if lex_gap_has_break(h, gap, h.ptr) {
				prev = 0
				divide = false
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			h.ptr = lhs + 1
			p: u32
			// comments leave all state as is
			if c == '#' {
				h.ptr = lhs
				if c2 == '#' && byte_in_range(h, lhs + 2) == '#' && byte_in_range(h, lhs + 3) != '#' {
					p = lhs + 3
					v = 0
					for {
						p = lex_find_byte(h, p, '#')
						if p >= h.end {
							break
						}
						if byte_in_range(h, p + 1) == '#' && byte_in_range(h, p + 2) == '#' {
							p += 3
							v = 1
							break
						}
						p += 1
					}
					h.ptr = p
					emit(h, TOKEN_COMMENT, lhs, h.ptr)
					if v == 0 {
						stream_set_fixed32(h, pack32("###"), 3, TOKEN_COMMENT)
					}
				} else {
					lex_line_comment(h, 1, TOKEN_COMMENT)
				}
				continue
			}
			if iq != 0 && c == '}' {
				if depth == 0 {
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					lq = iq
					iq = 0
					continue
				}
				depth -= 1
			}
			if in_set(c, {'"', '\'', '`'}) || c == '/' && c2 == '/' && byte_in_range(h, lhs + 2) == '/' {
				lq = c
				if c2 == c && byte_in_range(h, lhs + 2) == c {
					h.ptr = lhs + 3
					lq = c | 256
				}
				hl = TOKEN_STRING_REGEX if c == '/' else (TOKEN_PUNCTUATION_SPECIAL if c == '`' else TOKEN_STRING)
				break tok
			}
			if c == '/' && c2 != '/' {
				if prev == 0 ||
					prev == 2 && lhs > gap && !divide && !is_space(byte_in_range(h, lhs + u32(c2 == '=') + 1)) {
					// After a name a spaced `/` is a division, and so is every later one on the
					// line, so no line is rescanned.
					h.ptr = lhs
					if coffee_regex(h) || prev == 0 {
						hl = TOKEN_STRING_REGEX
						prev = 1
						break tok
					}
					divide = true
					h.ptr = lhs + 1
				}
			}
			if is_digit(c) || c == '.' && is_digit(c2) {
				h.ptr = lhs
				lex_scan_number(h)
				hl = TOKEN_NUMBER
				prev = 1
				break tok
			}
			if is_ident_start(c) || c == '@' {
				lex_scan_ident(h)
				prev = 2
				v = NONE
				if !member && c != '@' {
					v = keyword_value(h, &coffee_words, lhs, h.ptr)
				}
				if v != NONE {
					if byte_in_range(h, h.ptr) != ':' || byte_in_range(h, h.ptr + 1) == ':' {
						hl = v & 127
						prev = (v >> 7) & 3
						p = v >> 9
						member = false
						param = false
						decl = p
						break tok
					}
				}
				p = lex_skip_space_at(h, h.ptr)
				c2 = byte_in_range(h, p)
				hl = TOKEN_VARIABLE_SPECIAL if c == '@' else TOKEN_VARIABLE
				named: {
					if decl != 0 {
						hl = TOKEN_TYPE_CLASS if decl == 1 else TOKEN_TYPE
						break named
					}
					value2 := c2 == ':' && byte_in_range(h, p + 1) != ':'
					value = c2 == '='
					v = byte_in_range(h, p + 1)
					if value2 | (value & (v != '=' && v != '>')) {
						if coffee_arrow_at(h, p + 1) {
							hl = TOKEN_FUNCTION_DEFINITION
							break named
						}
					}
					if c == '@' {
						break named
					}
					if param {
						hl = TOKEN_VARIABLE_PARAMETER
						break named
					}
					if c2 == ':' && !member {
						if byte_in_range(h, p + 1) != ':' {
							hl = TOKEN_PROPERTY
							break named
						}
					}
					if byte_in_range(h, h.ptr) == '(' {
						hl = TOKEN_FUNCTION_METHOD if member else TOKEN_FUNCTION
						break named
					}
					if member {
						hl = TOKEN_PROPERTY
						break named
					}
					if lex_is_const_case(h, lhs, h.ptr) {
						hl = TOKEN_CONSTANT
						break named
					}
					if is_upper(c) {
						hl = TOKEN_TYPE
					}
				}
				decl = 0
				member = false
				param = false
				break tok
			}
			v = prev
			prev = 0
			hl = TOKEN_PUNCTUATION_BRACKET
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				if iq != 0 && c == '{' {
					depth += 1
				}
				if in_set(c, {')', ']', '}'}) {
					prev = 2
					params = false
				}
				if c == '(' && (v != 2 || lhs > gap) {
					params = coffee_arrow_at(h, lhs)
					param = params
				}
				member = false
				decl = 0
				break tok
			}
			param = false
			member = false
			decl = 0
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c == ',' || c == ';' {
				param = params
				break tok
			}
			if c == '.' {
				if c2 == '.' {
					h.ptr += u32(byte_in_range(h, lhs + 2) == '.') + 1
					param = params
					hl = TOKEN_OPERATOR
					break tok
				}
				member = true
				break tok
			}
			if c == ':' {
				if c2 == ':' {
					h.ptr += 1
					member = true
				}
				break tok
			}
			if (c == '=' || c == '-') && c2 == '>' {
				h.ptr += 1
				params = false
				hl = TOKEN_KEYWORD_DECLARATION
				break tok
			}
			if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
				for {
					c = byte_in_range(h, h.ptr)
					if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
						break
					}
					if (c == '=' || c == '-') && byte_in_range(h, h.ptr + 1) == '>' {
						break
					}
					h.ptr += 1
				}
				if byte_at(h, h.ptr - 1) == '?' {
					prev = v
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
		checkpoint_save(h, &h.checkpoints.coffee,
			Coffee_Carry{lq = lq, iq = iq, depth = depth, prev = prev, member = member, decl = decl, params = params, param = param, divide = divide})
		h.stream_depth = false
	}
}
