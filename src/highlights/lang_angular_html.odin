// Ported from pierre/packages/highlights/src/langs/angular-html.wat (Apache-2.0)
#+private
package highlights

angular_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if else for empty switch case default defer placeholder loading error"},
	{TOKEN_KEYWORD_DECLARATION, "let"},
	{TOKEN_KEYWORD, "as of track on when prefetch hydrate never"},
	{TOKEN_KEYWORD_OPERATOR, "typeof void in instanceof"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null undefined"},
	{TOKEN_VARIABLE_SPECIAL, "this $event $index $count $first $last $even $odd $implicit"},
}}

@(init, private = "file")
angular_words_init :: proc "contextless" () {
	keyword_table_init(&angular_words)
}

// Block names and expression words share an exact keyword lookup.
angular_keyword :: proc(h: ^Lexer, from, to: u32) -> u32 {
	hl := keyword_value(h, &angular_words, from, to)
	return hl if i32(hl) >= 0 else TOKEN_VARIABLE
}

// Expression kinds in bits 7..9: 1 interpolation, 2 binding, 3 block header,
// 4 @let assignment, 5 awaiting a block header. Bits 10..16 store a string
// quote, 17..28 bracket depth, and 29..30 member/pipe context. Keeping these
// local avoids resetting a surrounding JavaScript lexer during inline emission.
angular_expression :: proc(h: ^Lexer, state: u32) -> u32 {
	mode := state & 63
	expr := (state >> 7) & 7
	quote := (state >> 10) & 127
	depth := (state >> 17) & 4095
	member := state >> 29
	for h.ptr < h.end {
		p := h.ptr
		c := byte_at(h, p)
		q: u32
		if quote != 0 {
			// a string in an attribute value stops at its quote, which html reads first
			q = h.end
			if expr - 1 <= 1 && (mode == 34 || mode == 39) {
				h.end = lex_find_byte(h, p, mode)
			}
			c = lex_string_body(h, quote, u32(quote == '`'), TOKEN_STRING, p)
			h.end = q
			// still open only after an escaped line break or at the input end
			if c == 1 || h.ptr < q {
				quote = 0
			}
			continue
		}
		if expr - 1 <= 1 {
			// mode 1 (text) is an interpolation outside any attribute
			if c == mode && mode != 1 {
				h.ptr = p + 1
				emit(h, TOKEN_STRING, p, h.ptr)
				return 3
			}
			if mode == 5 && (is_space(c) || c == '>') {
				return 3
			}
		}
		if is_space(c) {
			scan_whitespace(h)
			emit_gap(h, p, h.ptr)
			continue
		}
		if expr == 5 {
			if is_ident_start(c) {
				lex_scan_ident(h)
				emit(h, angular_keyword(h, p, h.ptr), p, h.ptr)
				continue
			}
			if c == '(' {
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
				expr = 3
				continue
			}
			if c == ';' {
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
			}
			return 1
		}
		if depth == 0 {
			if expr == 1 && c == '}' && tsx_byte(h, p + 1) == '}' {
				h.ptr = p + 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
				return mode
			}
			if expr == 3 && c == ')' || expr == 4 && c == ';' {
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET if expr == 3 else TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
				return 1
			}
		}
		if in_set(c, {'"', '\'', '`'}) {
			quote = c
			member = 0
			h.ptr = p + 1
			emit(h, TOKEN_STRING, p, h.ptr)
			continue
		}
		hl: u32
		if is_ident_start(c) {
			lex_scan_ident(h)
			q = lex_skip_space_at(h, h.ptr)
			hl = angular_keyword(h, p, h.ptr)
			if hl == TOKEN_KEYWORD_CONTROL {
				hl = TOKEN_VARIABLE
			}
			if member != 0 {
				hl = TOKEN_PROPERTY if member == 1 else TOKEN_FUNCTION
			}
			if member != 2 && tsx_byte(h, q) == '(' {
				hl = TOKEN_FUNCTION_METHOD if member != 0 else TOKEN_FUNCTION
			}
			emit(h, hl, p, h.ptr)
			member = 0
			continue
		}
		member = 0
		if is_digit(c) || c == '.' && is_digit(tsx_byte(h, p + 1)) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, p, h.ptr)
			continue
		}
		h.ptr = p + 1
		hl = TOKEN_OPERATOR
		if in_set(c, {'(', '[', '{'}) {
			depth += u32(depth < 4095)
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if in_set(c, {')', ']', '}'}) {
			depth -= u32(depth != 0)
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if in_set(c, {',', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if c == '.' {
			hl = TOKEN_PUNCTUATION_DELIMITER
			member = 1
		}
		if c == '|' {
			if tsx_byte(h, h.ptr) == '|' {
				h.ptr += 1
			} else {
				member = 2
			}
		}
		emit(h, hl, p, h.ptr)
	}
	return mode | ((expr << 7) | ((quote << 10) | ((depth << 17) | (member << 29))))
}

hl_angular_html :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ANGULAR_HTML)
	h.live_entering = false
	lex_emit_leading_continuation(h)
	state: u32 = 1
	if h.streaming && !h.stream_reset {
		state = h.stream_a
	}
	state = hl_template_markup(h, state, true)
	if h.streaming {
		h.stream_a = state
	}
}

// HTML and Angular share the markup modes: 1 text, 2 tag name, 3 attributes,
// 4 value, 5 unquoted value, 6 comment, 7 declaration, 8 PI, 34/39 quoted value.
// Angular adds a directive flag in bit 6 and expression state above bit 7.
// All state is returned to the caller so embedded templates leave JavaScript intact.
hl_template_markup :: proc(h: ^Lexer, state: u32, angular: bool) -> u32 {
	state := state
	from := h.ptr
	// a value that a template's `${}` just filled: the next blank ends it
	if state == 4 && h.ptr > h.src_base {
		if byte_at(h, h.ptr - 1) == '}' {
			state = 5
		}
	}
	for h.ptr < h.end {
		p := h.ptr
		c := byte_at(h, p)
		if angular && (state & 896) != 0 {
			state = angular_expression(h, state)
			continue
		}
		mode := state & 63
		if mode == 34 || mode == 39 {
			if angular {
				h.ptr = lex_find_either(h, h.ptr, mode, '{')
				if tsx_byte(h, h.ptr) == '{' {
					emit_escaped(h, TOKEN_STRING, p, h.ptr)
					if tsx_byte(h, h.ptr + 1) == '{' {
						state = mode | 128
						p = h.ptr
						h.ptr += 2
						emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
					} else {
						p = h.ptr
						h.ptr += 1
						emit(h, TOKEN_STRING, p, h.ptr)
					}
					continue
				}
			} else {
				h.ptr = lex_find_byte(h, h.ptr, mode)
			}
			if h.ptr < h.end {
				h.ptr += 1
				state = 3
			}
			emit_escaped(h, TOKEN_STRING, p, h.ptr)
			continue
		}
		if mode >= 6 {
			for {
				h.ptr = lex_find_byte(h, h.ptr, '>')
				if h.ptr >= h.end {
					break
				}
				if mode == 7 || mode == 6 && h.ptr - from >= 2 && match_at(h, h.ptr - 2, "--") ||
					mode == 8 && h.ptr > from && byte_at(h, h.ptr - 1) == '?' {
					state = 1
				}
				h.ptr += 1
				if state == 1 {
					break
				}
			}
			emit(h, TOKEN_TAG_DOCTYPE if mode == 7 else TOKEN_COMMENT, p, h.ptr)
			continue
		}
		hl: u32
		if mode == 1 {
			if angular {
				if c == '{' && tsx_byte(h, p + 1) == '{' {
					h.ptr = p + 2
					emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
					state = 129
					continue
				}
				if c == '@' {
					h.ptr = p + 1
					lex_scan_ident(h)
					hl = angular_keyword(h, p + 1, h.ptr)
					if hl == TOKEN_KEYWORD_CONTROL || hl == TOKEN_KEYWORD_DECLARATION {
						emit(h, hl, p, h.ptr)
						state = 513 if hl == TOKEN_KEYWORD_DECLARATION else 641
						continue
					}
					h.ptr = p
				}
				if c == '{' || c == '}' {
					h.ptr = p + 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
					continue
				}
			}
			if c == '&' {
				if html_entity(h) {
					continue
				}
			}
			if c == '<' {
				c = tsx_byte(h, p + 1)
				if c == '!' || c == '?' {
					state = 8 if c == '?' else 7
					if p + 4 <= h.end && match_at(h, p, "<!--") {
						state = 6
					}
					continue
				}
				if c == '/' || xml_name_start(c) {
					h.ptr = p + (2 if c == '/' else 1)
					emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p, h.ptr)
					state = 2
					continue
				}
			}
			if angular {
				h.ptr = p + 1
				for h.ptr < h.end {
					c = byte_at(h, h.ptr)
					if in_set(c, {'&', '<', '@', '{', '}'}) {
						break
					}
					h.ptr += 1
				}
			} else {
				h.ptr = lex_find_either(h, p + 1, '<', '&')
			}
			emit_escaped(h, TOKEN_NONE, p, h.ptr)
			continue
		}
		if is_space(c) {
			scan_whitespace(h)
			emit_gap(h, p, h.ptr)
			if mode == 5 {
				state = 3
			}
			continue
		}
		h.ptr = p + 1
		hl = TOKEN_PUNCTUATION_BRACKET_HTML
		if c == '>' {
			state = 1
		} else {
			if c == '<' {
				h.ptr = p
				state = 1
				continue
			}
			if c == '"' || c == '\'' {
				state = c | (256 if (state & 64) != 0 else 0)
				emit(h, TOKEN_STRING, p, h.ptr)
				continue
			}
			if mode == 4 || mode == 5 {
				if (state & 64) != 0 {
					h.ptr = p
					state = 261
					continue
				}
				h.ptr = html_value_end(h, p)
				state = 5
				emit_escaped(h, TOKEN_STRING, p, h.ptr)
				continue
			}
			if c == '=' {
				state = 4 | (state & 64)
				hl = TOKEN_PUNCTUATION_DELIMITER_HTML
			} else if c != '/' {
				h.ptr = html_name_end(h, p)
				hl = TOKEN_TAG if mode == 2 else TOKEN_ATTRIBUTE
				state = 3 | (64 if angular && mode != 2 && in_set(c, {'(', '*', '['}) else 0)
			}
		}
		emit(h, hl, p, h.ptr)
	}
	return state
}
