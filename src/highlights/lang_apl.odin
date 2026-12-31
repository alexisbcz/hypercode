// Ported from pierre/packages/highlights/src/langs/apl.wat (Apache-2.0)
#+private
package highlights

// The code point at `p`, bounded by `h.end`. Four-byte characters return
// 0x10000: APL glyphs are all in the Basic Multilingual Plane.
apl_codepoint :: proc(h: ^Lexer, p: u32) -> u32 {
	c := byte_in_range(h, p)
	if c < 0xc0 {
		return c
	}
	if c >= 0xf0 {
		return 0x10000
	}
	if c < 0xe0 {
		return ((c & 31) << 6) | (byte_in_range(h, p + 1) & '?')
	}
	return (((c & 15) << 12) | ((byte_in_range(h, p + 1) & '?') << 6)) | (byte_in_range(h, p + 2) & '?')
}

// Name characters: ASCII letters, `_`, `∆`, `⍙`, and letters below the
// glyph blocks (U+00C0 to U+1FFF) except `×` and `÷`.
apl_is_letter :: proc(cp: u32) -> bool {
	return is_letter(cp) || cp == '_' || cp == 0x2206 || cp == 0x2359 || cp - 0xc0 <= 0x1f3f && cp != 0xd7 && cp != 0xf7
}

// Advance `h.ptr` over name characters and digits.
apl_scan_name :: proc(h: ^Lexer) {
	for {
		c := byte_in_range(h, h.ptr)
		if c < 0x80 {
			if !is_digit(c) && !apl_is_letter(c) {
				break
			}
			h.ptr += 1
			continue
		}
		if !apl_is_letter(apl_codepoint(h, h.ptr)) {
			break
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
	}
}

// Whether `p` starts `¯` (C2 AF).
apl_is_high :: proc(h: ^Lexer, p: u32) -> bool {
	return byte_in_range(h, p) == 0xc2 && byte_in_range(h, p + 1) == 0xaf
}

// Saved when a chunk ends and loaded when the next one starts.
Apl_Carry :: struct #packed {
	mid: bool,
}

// Saved when the main loop stops inside a long line.
Apl_Locals :: struct #packed {
	mid, stream_root: bool,
}

// `mid` is 0 at a statement start: a line start, or after `⋄` or a label.
hl_apl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_APL)
	mid, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Apl_Locals)^
		mid = saved.mid
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.apl
			mid = saved.mid
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Apl_Locals)^ = {mid = mid, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			mid = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		cp := apl_codepoint(h, lhs)
		first := !mid
		mid = true
		if cp == 0x235d {
			lex_line_comment(h, 3, TOKEN_COMMENT)
			continue
		}
		if c == '\'' || c == '"' {
			lex_raw_string(h, c, false, TOKEN_STRING)
			continue
		}
		p: u32
		// a number: digits, `.`, `¯` signs, and `E` or `J` before a digit or `¯`
		if is_digit(c) ||
			(c == '.' || apl_is_high(h, lhs)) && is_digit(byte_in_range(h, lhs + (1 if c == '.' else 2))) {
			p = lhs
			for {
				c = byte_in_range(h, p)
				if is_digit(c) || c == '.' {
					p += 1
					continue
				}
				if apl_is_high(h, p) {
					p += 2
					continue
				}
				if (c | ' ') != 'e' && (c | ' ') != 'j' {
					break
				}
				p += 1
				if is_digit(byte_in_range(h, p)) || apl_is_high(h, p) {
					continue
				}
				p -= 1
				break
			}
			h.ptr = p
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		hl: u32
		if apl_is_letter(cp) {
			apl_scan_name(h)
			hl = TOKEN_NONE
			p = lex_skip_space_at(h, h.ptr)
			if first && byte_in_range(h, h.ptr) == ':' {
				h.ptr += 1
				hl = TOKEN_LABEL
				mid = false
			}
			// `name ← {` defines a dfn
			if apl_codepoint(h, p) == 0x2190 {
				if byte_in_range(h, lex_skip_space_at(h, p + 3)) == '{' {
					hl = TOKEN_FUNCTION_DEFINITION
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_NONE
		// `:If` and other control words follow a blank or start a statement
		if c == ':' {
			hl = TOKEN_KEYWORD_CONTROL
			if first || is_space(byte_at(h, lhs - 1)) {
				if is_letter(byte_in_range(h, h.ptr)) {
					apl_scan_name(h)
				}
			}
		}
		if cp == 0x2395 {
			hl = TOKEN_CONSTANT_BUILTIN
			if apl_is_letter(byte_in_range(h, h.ptr)) {
				apl_scan_name(h)
			}
		}
		if cp == 0x235e || cp == 0x236c {
			hl = TOKEN_CONSTANT_BUILTIN
		}
		if cp == 0x237a || cp == 0x2375 || cp == 0x2207 {
			hl = TOKEN_VARIABLE_SPECIAL
		}
		if hl == 0 {
			if cp - 0x2190 <= 0xa6f || cp == 0xd7 || cp == 0xf7 {
				hl = TOKEN_OPERATOR
			}
			if in_set(c, {'!', '%', '&', '*', '+', ',', '-', '.', '/', '<', '=', '>', '?', '^', '|', '~'}) {
				hl = TOKEN_OPERATOR
			}
			if cp == 0x2190 {
				hl = TOKEN_KEYWORD
			}
			if cp == 0x2192 {
				hl = TOKEN_KEYWORD_CONTROL
			}
			// operators that take functions: `¨ ⍨ ∘ ⍣ ⍤ ⍥ ⌸ ⌺ @ & / \ ⌿ ⍀`
			if cp == 0xa8 || cp == 0x2218 || cp - 0x2363 <= 2 || cp == 0x2368 || (cp & ~u32(2)) == 0x2338 ||
				cp - 0x233f <= 1 || in_set(c, {'&', '/', '@', '\\'}) {
				hl = TOKEN_KEYWORD_OPERATOR
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				hl = TOKEN_PUNCTUATION_BRACKET
			}
			if c == ';' || cp == 0x22c4 {
				hl = TOKEN_PUNCTUATION_DELIMITER
			}
			if cp == 0x22c4 {
				mid = false
			}
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.apl, Apl_Carry{mid = mid})
		h.stream_depth = false
	}
}
