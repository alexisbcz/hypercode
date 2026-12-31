// Ported from pierre/packages/highlights/src/langs/powerquery.wat (Apache-2.0)
#+private
package highlights

// Library names such as `Table.AddColumn` are dotted names, not keywords.
pq_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD, "let in each type meta nullable optional"},
	{TOKEN_KEYWORD_CONTROL, "if then else try otherwise error catch"},
	{TOKEN_KEYWORD_OPERATOR, "and or not as is"},
	{TOKEN_KEYWORD_DECLARATION, "section shared"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_TYPE_BUILTIN,
		"any anynonnull binary date datetime datetimezone duration function list logical none " +
		"number record table text time action"},
}}

@(init, private = "file")
pq_words_init :: proc "contextless" () {
	keyword_table_init(&pq_words)
}

// The body of a text literal from `h.ptr`, whose bytes from `seg` are not yet
// emitted. `""` and `#(cr,lf)` escapes split it. Returns 1 after the
// closing quote, or 0 at `h.end`.
pq_text :: proc(h: ^Lexer, seg: u32) -> u32 {
	seg := seg
	c: u32
	for {
		p := lex_find_either(h, h.ptr, '"', '#')
		if p >= h.end {
			h.ptr = h.end
			emit(h, TOKEN_STRING, seg, h.ptr)
			return 0
		}
		h.ptr = p + 1
		q: u32
		if byte_at(h, p) == '"' {
			if byte_in_range(h, h.ptr) != '"' {
				emit(h, TOKEN_STRING, seg, h.ptr)
				return 1
			}
			q = p + 2
		} else {
			// names, hex digits, `#`, and commas up to `)`
			q = h.ptr
			if byte_in_range(h, q) == '(' {
				for {
					q += 1
					c = byte_in_range(h, q)
					if (!is_ident_continue(c) || c >= 0x80) && c != ',' && c != '#' {
						break
					}
				}
				q = q + 1 if c == ')' else h.ptr
			}
		}
		if q > h.ptr {
			emit(h, TOKEN_STRING, seg, p)
			emit(h, TOKEN_STRING_ESCAPE, p, q)
			h.ptr = q
			seg = q
		}
	}
	unreachable()
}

// Saved when a chunk ends and loaded when the next one starts.
Powerquery_Carry :: struct #packed {
	text: bool,
	nest: u32,
}

// Saved when the main loop stops inside a long line.
Powerquery_Locals :: struct #packed {
	text, stream_root: bool,
	nest: u32,
}

// `text` is 1 while a text literal continues past the chunk. `nest` holds
// one bit per open bracket, 1 for `[`, so a name before `=` inside a
// record is a field. Both are checkpointed.
hl_powerquery :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_POWERQUERY)
	text: bool
	nest: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Powerquery_Locals)^
		text = saved.text
		nest = saved.nest
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.powerquery
			text = saved.text
			nest = saved.nest
		}
		if text {
			text = pq_text(h, h.ptr) == 0 && h.ptr == h.eof
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Powerquery_Locals)^ = {text = text, nest = nest, stream_root = stream_root}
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
		if c == '/' {
			if c2 == '/' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			if c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT)
				continue
			}
		}
		if c == '"' {
			h.ptr = lhs + 1
			text = pq_text(h, lhs) == 0 && h.ptr == h.eof
			continue
		}
		// `#date(...)` and `#table(...)` build values; `#infinity`, `#nan`,
		// and `#shared` are constants
		if c == '#' {
			if is_name_start(c2) {
				h.ptr = lhs + 1
				scan_ident_run(h, '_')
				emit(h, TOKEN_FUNCTION if byte_in_range(h, h.ptr) == '(' else TOKEN_CONSTANT_BUILTIN, lhs, h.ptr)
				continue
			}
		}
		p: u32
		hl: u32
		if is_name_start(c) || c == '#' && c2 == '"' {
			v := NONE
			dotted := false
			if c == '#' {
				// `#"quoted name"`, where `""` escapes a quote
				p = lhs + 2
				for {
					p = scan_find_special(h, p, h.end, '"', false, true)
					if byte_in_range(h, p) != '"' {
						break
					}
					p += 1
					if byte_in_range(h, p) != '"' {
						break
					}
					p += 1
				}
				h.ptr = p
			} else {
				// a dot joins name parts only before another name
				for {
					scan_ident_run(h, '_')
					c2 = byte_in_range(h, h.ptr + 1)
					if byte_in_range(h, h.ptr) == '.' && is_name_start(c2) {
						dotted = true
						h.ptr += 1
					} else {
						break
					}
				}
				if !dotted {
					v = keyword_value(h, &pq_words, lhs, h.ptr)
				}
			}
			rhs := h.ptr
			p = lex_skip_space_at(h, rhs)
			c2 = byte_in_range(h, p)
			hl = v
			if i32(v) < 0 {
				hl = TOKEN_VARIABLE
				// `[Name]` reads a field; `[a = 1]` defines one
				if lex_line_byte_before(h, lhs) == '[' ||
					(nest & 1) != 0 && c2 == '=' && byte_in_range(h, p + 1) != '>' {
					hl = TOKEN_PROPERTY
				} else if byte_in_range(h, rhs) == '(' {
					hl = TOKEN_FUNCTION
				} else {
					// `Int64.Type` is a type; `JoinKind.Inner` a library constant
					if dotted {
						hl = TOKEN_CONSTANT
						if rhs - lhs > 5 && byte_at(h, rhs - 5) == '.' && match_at(h, rhs - 4, "Type") {
							hl = TOKEN_TYPE_BUILTIN
						}
					} else if rhs == lhs + 1 {
						if c == '_' {
							hl = TOKEN_VARIABLE_SPECIAL
						}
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
		// `=>`, `<>`, `??`, `..`, and `...`; a run stops before a comment
		if in_set(c, {'!', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '|'}) || c == '.' {
			h.ptr = lhs + 1
			for {
				c2 = byte_in_range(h, h.ptr)
				if !(c2 == '.' if c == '.' else in_set(c2,
					{'!', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '|'})) {
					break
				}
				p = byte_in_range(h, h.ptr + 1)
				if c2 == '/' && (p == '*' || p == '/') {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if c == ',' || c == ';' {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'(', '[', '{'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			nest = (nest << 1) | u32(c == '[')
		}
		if in_set(c, {')', ']', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			nest = nest >> 1
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.powerquery, Powerquery_Carry{text = text, nest = nest})
		h.stream_depth = false
	}
}
