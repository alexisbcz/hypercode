// Ported from pierre/packages/highlights/src/langs/graphql.wat (Apache-2.0)
#+private
package highlights

// Each value is the token in the low byte and, above it, the `expect`
// capture the word primes for the next name. The keyword groups are
// contextual: `type`, `on`, or `input` is also an ordinary field name,
// so they count as keywords only when a name, brace, directive, paren,
// or `&` follows on the same line.
graphql_words := Keyword_Table{groups = {
	// definitions, next name is a type
	{TOKEN_KEYWORD + 256, "type interface union enum input scalar on implements"},
	// operations, next name is an operation or fragment
	{TOKEN_KEYWORD + 512, "query mutation subscription fragment"},
	{TOKEN_KEYWORD, "extend schema directive repeatable"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_TYPE_BUILTIN, "Int Float String Boolean ID"},
}}

@(init, private = "file")
graphql_words_init :: proc "contextless" () {
	keyword_table_init(&graphql_words)
}

// Scan a `"""` block string whose opener sits at `h.ptr`; `\"""` does not
// close it. Streaming keeps looking for the closer in the next chunk.
gql_block_string :: proc(h: ^Lexer) {
	closed: bool
	lhs := h.ptr
	p := h.ptr + 3
	for {
		p = lex_find_byte(h, p, '"')
		if p >= h.end {
			h.ptr = h.end
			break
		}
		if byte_in_range(h, p + 1) == '"' && byte_in_range(h, p + 2) == '"' && byte_at(h, p - 1) != '\\' {
			// both trailing quotes read below `h.end`, so this cannot overshoot
			h.ptr = p + 3
			closed = true
			break
		}
		p += 1
	}
	emit(h, TOKEN_STRING, lhs, h.ptr)
	if !closed {
		stream_set_fixed32(h, 0x222222, 3, TOKEN_STRING)
		// `\"""` stays escaped in the next chunk too
		if h.stream_mode == 20 {
			h.stream_b = 92
		}
	}
}

// Saved when a chunk ends and loaded when the next one starts.
Graphql_Carry :: struct #packed {
	expect, paren: u32,
}

// Saved when the main loop stops inside a long line.
Graphql_Locals :: struct #packed {
	expect, paren: u32,
	stream_root: bool,
}

// `expect` names the capture of the next name: 1 type, 2 operation or
// fragment definition, 3 fragment spread. `paren` counts open parens, where
// `name:` is an argument rather than a field, in its low 16 bits and open
// braces above them. Both are checkpointed.
hl_graphql :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GRAPHQL)
	expect, paren: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Graphql_Locals)^
		expect = saved.expect
		paren = saved.paren
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.graphql
			expect = saved.expect
			paren = saved.paren
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Graphql_Locals)^ = {expect = expect, paren = paren, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		c3 := byte_in_range(h, h.ptr + 2)
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			if c2 == '"' && c3 == '"' {
				gql_block_string(h)
			} else {
				lex_string(h, '"', false, TOKEN_STRING)
			}
			continue
		}
		// `variable` and `@directive`
		if c == '$' || c == '@' {
			if is_ident_start(c2) {
				h.ptr += 1
				scan_ident_run(h, '_')
				emit(h, TOKEN_ATTRIBUTE if c == '@' else TOKEN_VARIABLE, lhs, h.ptr)
				continue
			}
		}
		// `...Fragment` and `... on Type`
		if c == '.' && c2 == '.' && c3 == '.' {
			h.ptr += 3
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			expect = 3
			continue
		}
		if c >= 0x80 || is_letter(c) || c == '_' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			p := lex_skip_space_at(h, rhs)
			// the byte after the name and its blanks
			c3 = byte_in_range(h, p)
			g := keyword_value(h, &graphql_words, lhs, rhs)
			// the contextual keywords need a name, brace, directive, paren,
			// or `&` after them on the same line
			if (g & 255) == TOKEN_KEYWORD {
				if !is_ident_start(c3) && c3 != '{' && !in_set(c3, {'&', '(', '@'}) {
					g = NONE
				}
				if paren > 0xffff && rhs - lhs != 2 {
					g = NONE
				}
			}
			hl: u32
			if i32(g) >= 0 {
				hl = g & 255
				expect = g >> 8
			} else if expect != 0 {
				// `on FIELD_DEFINITION` names a directive location
				hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_TYPE
				if expect == 2 {
					hl = TOKEN_FUNCTION_DEFINITION
				}
				if expect == 3 {
					hl = TOKEN_FUNCTION
				}
				expect = 0
			} else if is_upper(c) {
				hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_TYPE
			} else {
				// `name:` is an argument inside parens and a field
				// elsewhere; `name(` a field with arguments
				hl = TOKEN_PROPERTY
				if c3 == ':' {
					if (paren & 0xffff) != 0 {
						hl = TOKEN_VARIABLE_PARAMETER
					}
				} else if c3 == '(' {
					hl = TOKEN_FUNCTION
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if is_digit(c) || c == '-' && is_digit(c2) {
			if !is_digit(c) {
				h.ptr += 1
			}
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if c == '(' && (paren & 0xffff) != 0xffff {
				paren += 1
			}
			if (u32(c == ')') & (paren & 0xffff)) != 0 {
				paren -= 1
			}
			if c == '{' {
				paren += 0x10000
			}
			if c == '}' && paren > 0xffff {
				paren -= 0x10000
			}
			expect = 0
			continue
		}
		if c == ',' || c == ':' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'!', '&', '=', '|'}) {
			h.ptr += 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.graphql, Graphql_Carry{expect = expect, paren = paren})
		h.stream_depth = false
	}
}
