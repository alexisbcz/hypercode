// Ported from pierre/packages/highlights/src/langs/jsonnet.wat (Apache-2.0)
#+private
package highlights

// The high byte primes the next name: 1 a `local` binding, 2 a
// parameter list after `function`.
jsonnet_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "local"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function"},
	{TOKEN_KEYWORD_CONTROL, "if then else for in assert error"},
	{TOKEN_KEYWORD_IMPORT, "import importstr importbin"},
	{TOKEN_KEYWORD, "tailstrict"},
	{TOKEN_VARIABLE_SPECIAL, "self super"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
jsonnet_words_init :: proc "contextless" () {
	keyword_table_init(&jsonnet_words)
}

// Advance `h.ptr` through a `|||` text block to just past the `|||` that
// starts a line after blanks, or to `h.end`. Return 1 while it stays open.
jsonnet_block :: proc(h: ^Lexer) -> bool {
	first := lex_line_byte_before(h, h.ptr) == 0
	open := true
	for {
		p: u32
		if first {
			p = lex_skip_space_at(h, h.ptr)
			if p + 3 <= h.end && match_at(h, p, "||") && byte_at(h, p + 2) == '|' {
				h.ptr = p + 3
				open = false
				break
			}
		}
		scan_to_line_end(h)
		if h.ptr >= h.end {
			break
		}
		// one line break; CRLF counts once
		p = byte_at(h, h.ptr)
		h.ptr += 1
		if p == '\r' && byte_in_range(h, h.ptr) == '\n' {
			h.ptr += 1
		}
		first = true
	}
	return open
}

// Saved when a chunk ends and loaded when the next one starts.
Jsonnet_Carry :: struct #packed {
	stack: u64,
	key, expect, block: u32,
}

// Saved when the main loop stops inside a long line.
Jsonnet_Locals :: struct #packed {
	stack: u64,
	key, expect, block: u32,
	stream_root: bool,
}

// `stack` holds two bits per open bracket: 1 an object, 2 a parameter
// list, 0 anything else. `key` is 1 where a field or parameter name may
// follow, `expect` the pending name primed by the keyword table or a
// defined name, and `block` 1 inside a text block. All are checkpointed.
hl_jsonnet :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JSONNET)
	stack: u64
	key, expect, block: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Jsonnet_Locals)^
		stack = saved.stack
		key = saved.key
		expect = saved.expect
		block = saved.block
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.jsonnet
			stack = saved.stack
			key = saved.key
			expect = saved.expect
			block = saved.block
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Jsonnet_Locals)^ = {stack = stack, key = key, expect = expect, block = block,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		c: u32
		lhs: u32
		hl: u32
		if block != 0 {
			lhs = h.ptr
			hl = TOKEN_STRING
			if block == 1 {
				block = u32(jsonnet_block(h))
			} else {
				// a verbatim string body: `block` holds the quote, its style above
				hl = block >> 8
				c = block & 255
				for {
					h.ptr = scan_find_special(h, h.ptr, h.end, c, false, false)
					if h.ptr < h.end {
						h.ptr += 1
						block = 0
						if byte_in_range(h, h.ptr) == c {
							h.ptr += 1
							block = 1
							continue
						}
					}
					break
				}
				if block != 0 {
					block = c | (hl << 8)
				}
			}
			emit(h, hl, lhs, h.ptr)
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c = byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '#' || c == '/' && c2 == '/' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		// a string in a field-name position names the field
		hl = TOKEN_PROPERTY if key != 0 else TOKEN_STRING
		if c == '"' || c == '\'' {
			lex_string(h, c, true, hl)
			key = 0
			expect = 0
			continue
		}
		// verbatim `@"..."`, where a doubled quote escapes it
		if c == '@' && (c2 == '"' || c2 == '\'') {
			h.ptr = lhs + 2
			emit(h, hl, lhs, h.ptr)
			block = c2 | (hl << 8)
			key = 0
			expect = 0
			continue
		}
		// `|||` or `|||-` opens a text block
		if c == '|' && c2 == '|' && byte_in_range(h, lhs + 2) == '|' {
			h.ptr = lhs + 3
			if byte_in_range(h, h.ptr) == '-' {
				h.ptr += 1
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			block = 1
			key = 0
			expect = 0
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			key = 0
			expect = 0
			continue
		}
		kind: u32
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			kind = keyword_value(h, &jsonnet_words, lhs, rhs)
			// the next byte on the line: `(` makes a call or a definition
			c2 = u32(byte_in_range(h, lex_skip_space_at(h, rhs)) == '(')
			hl = TOKEN_VARIABLE
			classified: {
				if i32(kind) >= 0 {
					hl = kind & 255
					expect = kind >> 8
					key = 0
					break classified
				}
				// `.name` and `.name(...)` members
				if lex_line_byte_before(h, lhs) == '.' {
					hl = TOKEN_FUNCTION if c2 != 0 else TOKEN_PROPERTY
					break classified
				}
				if key != 0 {
					key = 0
					if u32(stack & 3) == 2 {
						hl = TOKEN_VARIABLE_PARAMETER
						break classified
					}
					// `name(params):: body` defines a method field
					hl = TOKEN_FUNCTION_DEFINITION if c2 != 0 else TOKEN_PROPERTY
					expect = c2 << 1
					break classified
				}
				if expect == 1 {
					hl = TOKEN_FUNCTION_DEFINITION if c2 != 0 else TOKEN_VARIABLE
					expect = c2 << 1
					break classified
				}
				expect = 0
				if c2 != 0 {
					hl = TOKEN_FUNCTION
					break classified
				}
				// the `std` library object
				if rhs - lhs == 3 && match_at(h, lhs, "std") {
					hl = TOKEN_NAMESPACE
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
		}
		if c == '$' {
			hl = TOKEN_VARIABLE_SPECIAL
		}
		if in_set(c, {'(', '[', '{'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			kind = 1 if c == '{' else u32(c == '(' && expect == 2) << 1
			stack = (stack << 2) | u64(kind)
			key = u32(kind != 0)
		}
		if in_set(c, {')', ']', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			stack = stack >> 2
			key = 0
		}
		if c == ',' {
			hl = TOKEN_PUNCTUATION_DELIMITER
			key = u32(stack & 3)
		}
		// `.`, `;`, and the field visibility marks `:`, `::`, `:::`
		if in_set(c, {',', '.', ':', ';'}) {
			if c != ',' {
				hl = TOKEN_PUNCTUATION_DELIMITER
				key = 0
			}
			if c == ':' {
				marks: {
					if byte_in_range(h, h.ptr) != ':' {
						break marks
					}
					h.ptr += 1
					if byte_in_range(h, h.ptr) != ':' {
						break marks
					}
					h.ptr += 1
				}
			}
		}
		if hl == TOKEN_NONE {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		expect = 0
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.jsonnet,
			Jsonnet_Carry{stack = stack, key = key, expect = expect, block = block})
		h.stream_depth = false
	}
}
