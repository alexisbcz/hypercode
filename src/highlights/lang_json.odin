// Ported from pierre/packages/highlights/src/langs/json.wat (Apache-2.0)
#+private
package highlights

Json_State :: struct {
	json_stack: [1024]bool,
}

json_live_stack :: proc(h: ^Lexer) -> []u8 {
	return (([^]u8)(&h.json_stack))[:size_of(h.json_stack)]
}

hl_json :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JSON)
	hl_json_impl(h, 0)
}

hl_json5 :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JSON5)
	hl_json_impl(h, 1)
}

hl_jsonl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JSONL)
	hl_json_impl(h, 2)
}

// Saved when a chunk ends and loaded when the next one starts.
Json_Impl_Carry :: struct #packed {
	depth, open: u32,
	expect_key: bool,
}

// Saved when the main loop stops inside a long line.
Json_Impl_Locals :: struct #packed {
	dialect, depth, limit, line_end, open: u32,
	expect_key, json5, stream_root: bool,
}

// `dialect`: 0 JSON (with JSONC comments), 1 JSON5, 2 JSONL.
// JSON5 adds single-quoted strings, identifier keys, hex numbers, numbers
// with `+` or a leading dot, and Infinity/NaN. JSONL starts a new value on
// every line, so an unbalanced record cannot affect the lines after it.
hl_json_impl :: proc(h: ^Lexer, dialect: u32) {
	dialect := dialect
	depth: u32
	expect_key, json5: bool
	limit, line_end: u32
	// a string still open at the chunk end: quote | hl << 8
	open: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Json_Impl_Locals)^
		dialect = saved.dialect
		depth = saved.depth
		expect_key = saved.expect_key
		json5 = saved.json5
		limit = saved.limit
		line_end = saved.line_end
		open = saved.open
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.json_impl
			depth = saved.depth
			expect_key = saved.expect_key
			open = saved.open
		}
		limit = h.end
		line_end = 0
		json5 = dialect == 1
		if open != 0 {
			open = json_string(h, open >> 8, open & 0xff, dialect, h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Json_Impl_Locals)^ = {dialect = dialect, depth = depth, expect_key = expect_key,
				json5 = json5, limit = limit, line_end = line_end, open = open, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// whitespace gap
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if dialect == 2 {
			for gap < h.ptr {
				if byte_at(h, gap) == '\n' {
					depth = 0
					expect_key = false
					break
				}
				gap += 1
			}
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		// string (object key or value)
		if c == '"' {
			h.ptr += 1
			open = json_string(h, TOKEN_PROPERTY_JSON_KEY if expect_key else TOKEN_STRING, c, dialect, lhs)
			expect_key = false
			continue
		}
		// number
		if is_digit(c) || c == '-' {
			if json5 {
				emit(h, json5_number(h), lhs, h.ptr)
			} else {
				h.ptr += 1
				json_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
			}
			continue
		}
		// containers and separators
		if c == '{' || c == '[' {
			if depth < 1024 {
				h.json_stack[depth] = c == '{'
			}
			depth += 1
			expect_key = c == '{'
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == '}' || c == ']' {
			if depth != 0 {
				depth -= 1
			}
			expect_key = false
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ',' {
			// the next string is a key again iff the current container is an object
			expect_key = false
			if depth > 0 && depth <= 1024 {
				expect_key = h.json_stack[depth - 1]
			}
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if c == ':' {
			expect_key = false
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// JSONC comments
		if c == '/' {
			c = byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
			if c == '/' {
				h.ptr += 2
				scan_to_line_end(h)
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				continue
			}
			if c == '*' {
				if dialect == 2 {
					if line_end <= h.ptr {
						line_end = lex_find_byte(h, h.ptr, '\n')
					}
					h.end = line_end
				}
				lex_block_comment(h, 2, TOKEN_COMMENT)
				h.end = limit
				continue
			}
			h.ptr += 1
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		// words: true/false -> boolean, null -> constant.builtin, else plain.
		// JSON5 names follow JavaScript identifiers, `\uXXXX` escapes
		// included, and can be object keys.
		if is_letter(c) || json5 && (is_ident_start(c) || c == '\\' && byte_in_range(h, h.ptr + 1) == 'u') {
			if json5 {
				for {
					scan_ident_run(h, '$')
					if byte_in_range(h, h.ptr) == '\\' && byte_in_range(h, h.ptr + 1) == 'u' {
						h.ptr = scan_hex_run(h, h.ptr + 2, 4)
					} else {
						break
					}
				}
			} else {
				for {
					h.ptr += 1
					if h.ptr >= h.end {
						break
					}
					if !is_letter(byte_at(h, h.ptr)) {
						break
					}
				}
			}
			emit(h, TOKEN_PROPERTY_JSON_KEY if json5 && expect_key else json_word_hl(h, lhs, h.ptr, json5), lhs, h.ptr)
			continue
		}
		// JSON5: single-quoted strings, and numbers that start with `+` or `.`
		if json5 {
			if c == '\'' {
				h.ptr += 1
				open = json_string(h, TOKEN_PROPERTY_JSON_KEY if expect_key else TOKEN_STRING, c, 1, lhs)
				expect_key = false
				continue
			}
			if c == '+' || c == '.' && h.ptr + 1 < h.end && is_digit(byte_at(h, h.ptr + 1)) {
				emit(h, json5_number(h), lhs, h.ptr)
				continue
			}
		}
		// anything else: one plain byte
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	// publish the active stack prefix for live state capture
	live_stack_used(h, LANGUAGE_JSON, depth)
	if stream_root {
		checkpoint_save(h, &h.checkpoints.json_impl,
			Json_Impl_Carry{depth = depth, expect_key = expect_key, open = open})
		h.stream_depth = false
	}
}

json_word_hl :: proc(h: ^Lexer, lhs, rhs: u32, json5: bool) -> u32 {
	length := rhs - lhs
	if length == 4 {
		if match_at(h, lhs, "true") {
			return TOKEN_BOOLEAN
		}
		if match_at(h, lhs, "null") {
			return TOKEN_CONSTANT_BUILTIN
		}
	}
	if length == 5 && match_at(h, lhs, "fals") {
		if byte_at(h, lhs + 4) == 'e' {
			return TOKEN_BOOLEAN
		}
	}
	if json5 && (length == 8 && match_at(h, lhs, "Infinity") || length == 3 && match_at(h, lhs, "NaN")) {
		return TOKEN_CONSTANT_BUILTIN
	}
	return TOKEN_NONE
}

// Scan a string body from `h.ptr`, after the opening `quote`, and emit it
// from `seg`. `\u` and, in JSON5, `\x` escapes span the hex digits
// present. Returns `quote` | `hl` << 8` when an escaped line break leaves
// the string open at the end of a streamed chunk, else 0. The lexer keeps
// that value and resumes here, so continued lines lex escapes alike.
json_string :: proc(h: ^Lexer, hl, quote, dialect, seg: u32) -> u32 {
	seg := seg
	for {
		// hop to the next quote, backslash, or line break, 16 bytes per step
		// constant quotes keep the scan's splat out of the loop
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, true) if quote == '"' else scan_find_special(h, h.ptr,
			h.end, '\'', true, true)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			break
		}
		// a raw line break terminates the (invalid) string leniently
		if c != '\\' {
			break
		}
		emit(h, hl, seg, h.ptr)
		// Hex escapes cover only the digits present, so a short escape cannot
		// swallow the closing quote. Any other escaped byte stays whole with
		// its UTF-8 tail, and a `\` before LF or CRLF continues the string.
		c = byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		e: u32
		if c == 'u' || dialect == 1 && c == 'x' {
			e = utf8_span_end(h, scan_hex_run(h, h.ptr + 2, 4 if c == 'u' else 2), h.end)
		} else {
			e = lex_escape_end(h, h.ptr)
			if dialect == 2 {
				if in_set(c, {'\n', '\r'}) {
					e = h.ptr + 1
				}
			}
		}
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = h.ptr
		if h.streaming && h.ptr == h.end && is_newline(byte_at(h, h.ptr - 1)) {
			return quote | (hl << 8)
		}
	}
	emit(h, hl, seg, h.ptr)
	return 0
}

// A JSON5 number at `h.ptr`: an optional sign, then `0x` hex digits,
// Infinity or NaN, or a decimal with an optional leading or trailing dot.
// Returns its token; a sign before another word takes that word's token.
json5_number :: proc(h: ^Lexer) -> u32 {
	c := byte_at(h, h.ptr)
	if c == '+' || c == '-' {
		h.ptr += 1
		c = byte_at(h, h.ptr) if h.ptr < h.end else 0
	}
	lhs := h.ptr
	if is_letter(c) {
		scan_ident_run(h, '$')
		return json_word_hl(h, lhs, h.ptr, true)
	}
	if c == '0' && h.ptr + 1 < h.end && (byte_at(h, h.ptr + 1) | ' ') == 'x' {
		h.ptr = scan_hex_run(h, h.ptr + 2, h.end - h.ptr)
		return TOKEN_NUMBER
	}
	json_number(h)
	return TOKEN_NUMBER
}

// loose number tail: digits, dot, exponent
json_number :: proc(h: ^Lexer) {
	prev: u32
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		consume: {
			if is_digit(c) {
				break consume
			}
			if c == '.' {
				break consume
			}
			if (c | ' ') == 'e' {
				break consume
			}
			if (c == '+' || c == '-') && (prev | 32) == 'e' {
				break consume
			}
			break
		}
		prev = c
		h.ptr += 1
	}
}
