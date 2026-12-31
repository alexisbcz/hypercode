// Ported from pierre/packages/highlights/src/langs/hjson.wat (Apache-2.0)
#+private
package highlights

// Saved when a chunk ends and loaded when the next one starts.
Hjson_Carry :: struct #packed {
	arrays: u64,
	value: u32,
}

// Saved when the main loop stops inside a long line.
Hjson_Locals :: struct #packed {
	arrays: u64,
	value: u32,
	stream_root: bool,
}

// Hjson: JSON with `#`, `//`, and `/* */` comments, unquoted keys, optional
// commas, `'''` strings, and quoteless strings that run to the line end.
// A quoteless value that is only a number or literal, before a comma, a
// closing bracket, a comment, or the line end, is that literal.
// `arrays` keeps one bit per open container, set for an array, so a line
// break or `,` inside an object or at the root expects a key again.
// Containers deeper than 64 levels count as objects.
hl_hjson :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HJSON)
	arrays: u64
	// 1 where a key cannot start
	value: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Hjson_Locals)^
		arrays = saved.arrays
		value = saved.value
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.hjson
			arrays = saved.arrays
			value = saved.value
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Hjson_Locals)^ = {arrays = arrays, value = value, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			value = u32(arrays & 1)
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		p := byte_in_range(h, lhs + 1)
		if c == '#' || c == '/' && p == '/' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '/' && p == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			if c == '{' || c == '[' {
				value = u32(c == '[')
				arrays = (arrays << 1) | u64(value)
			} else {
				arrays = arrays >> 1
				value = 1
			}
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ',' || c == ':' {
			value = u32(c == ':') | u32(arrays & 1)
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if c == '"' || c == '\'' {
			if p == '\'' && byte_in_range(h, lhs + 2) == '\'' {
				// a `'''` string runs to the next `'''`, across lines
				p = lhs + 3
				for {
					p = lex_find_byte(h, p, '\'')
					if p + 3 > h.end {
						h.ptr = h.end
						emit(h, TOKEN_STRING, lhs, h.ptr)
						stream_set_fixed32(h, pack32("'''"), 3, TOKEN_STRING)
						break
					}
					p += 1
					if !match_at(h, p, "''") {
						continue
					}
					h.ptr = p + 2
					emit(h, TOKEN_STRING, lhs, h.ptr)
					break
				}
				value = 1
				continue
			}
			// a quoted string where a key can start is the key
			lex_string(h, c, false, TOKEN_STRING if value != 0 else TOKEN_PROPERTY_JSON_KEY)
			value = 1
			continue
		}
		if value == 0 {
			// an unquoted key ends at a blank or a JSON punctuation byte
			for {
				h.ptr += 1
				if h.ptr >= h.end {
					break
				}
				c = byte_at(h, h.ptr)
				if in_set(c, {'\t', '\n', '\r', ' ', ',', ':', '[', ']', '{', '}'}) {
					break
				}
			}
			emit(h, TOKEN_PROPERTY_JSON_KEY, lhs, h.ptr)
			value = 1
			continue
		}
		// a number or literal, else a quoteless string to the line end
		hl := TOKEN_NONE
		if is_letter(c) {
			scan_ident_run(h, 0)
			hl = json_word_hl(h, lhs, h.ptr, false)
		}
		if is_digit(c) || c == '-' && is_digit(p) {
			h.ptr = lhs + u32(c == '-')
			lex_scan_number(h)
			// `1.2.3` is text
			p = scan_find_special(h, lhs, h.ptr, '.', false, false)
			hl = TOKEN_NONE if scan_find_special(h, p + 1, h.ptr, '.', false, false) < h.ptr else TOKEN_NUMBER
		}
		p = lex_skip_space_at(h, h.ptr)
		c = byte_in_range(h, p)
		p = byte_in_range(h, p + 1)
		if hl != TOKEN_NONE && (in_set(c, {'\x00', '\n', '\r', '#', ',', ']', '}'}) ||
			c == '/' && (p == '/' || p == '*')) {
			emit(h, hl, lhs, h.ptr)
		} else {
			h.ptr = lhs
			scan_to_line_end(h)
			p = h.ptr
			p = ini_trim(h, lhs, p)
			h.ptr = p
			emit(h, TOKEN_STRING, lhs, p)
		}
		value = 1
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.hjson, Hjson_Carry{arrays = arrays, value = value})
		h.stream_depth = false
	}
}
