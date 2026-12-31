// Ported from pierre/packages/highlights/src/langs/fluent.wat (Apache-2.0)
#+private
package highlights

// Emit a variant key at `h.ptr`: an optional `*` default marker, then
// `[key]` on one line. The key is a number or a name.
fluent_variant_key :: proc(h: ^Lexer) {
	lhs := h.ptr
	if byte_at(h, lhs) == '*' {
		h.ptr = lhs + 1
		emit(h, TOKEN_OPERATOR, lhs, h.ptr)
		lhs = h.ptr
	}
	h.ptr = lhs + 1
	emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
	lhs = lex_skip_space_at(h, h.ptr)
	emit_gap(h, h.ptr, lhs)
	p := scan_find_special(h, lhs, h.end, ']', false, true)
	h.ptr = p
	p = ini_trim(h, lhs, p)
	emit(h, TOKEN_NUMBER if is_digit(byte_in_range(h, lhs)) else TOKEN_LABEL, lhs, p)
	emit_gap(h, p, h.ptr)
	if byte_in_range(h, h.ptr) == ']' {
		lhs = h.ptr
		h.ptr = lhs + 1
		emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
	}
}

// Saved when a chunk ends and loaded when the next one starts.
Fluent_Carry :: struct #packed {
	depth, variants: u32,
}

// Saved when the main loop stops inside a long line.
Fluent_Locals :: struct #packed {
	depth, variants: u32,
	stream_root: bool,
}

// Fluent (FTL) localization files. A line that starts at column 0 with a
// letter, `-`, or `#` starts a message, a term, or a comment; indented lines
// continue the value or hold `.attr =` attributes. Values are text with
// `{ }` placeables. `depth` counts open placeables; bit d - 1 of `variants`
// is set while placeable d holds the variants of a `->` selector, whose
// values are text again.
hl_fluent :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_FLUENT)
	depth, variants: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Fluent_Locals)^
		depth = saved.depth
		variants = saved.variants
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.fluent
			depth = saved.depth
			variants = saved.variants
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Fluent_Locals)^ = {depth = depth, variants = variants, stream_root = stream_root}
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
		c := byte_at(h, lhs)
		first := lex_line_byte_before(h, lhs) == 0
		// column 0: a comment, message, or term starts a new entry
		if first && (lhs == h.src_base || byte_at(h, lhs - 1) - 10 <= 3) && (is_letter(c) || c == '-' || c == '#') {
			depth = 0
			variants = 0
			if c == '#' {
				lex_line_comment(h, 1, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 1) == '#' else TOKEN_COMMENT)
				continue
			}
			h.ptr = lhs + 1
			scan_ident_run(h, '-')
			emit(h, TOKEN_CONSTANT if c == '-' else TOKEN_PROPERTY, lhs, h.ptr)
			continue
		}
		if c == '=' {
			h.ptr = lhs + 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		p: u32
		if depth == 0 || ((variants >> ((depth - 1) & 31)) & 1) != 0 {
			// text: attributes and variant keys start a line; `{` opens a
			// placeable, and `}` closes the selector that holds the variants
			if first && depth == 0 {
				if c == '.' {
					h.ptr = lhs + 1
					scan_ident_run(h, '-')
					emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
					continue
				}
			}
			if depth != 0 && (first && c == '[' || c == '*' && byte_in_range(h, lhs + 1) == '[') {
				fluent_variant_key(h)
				continue
			}
			if c == '{' {
				variants &= rotate_left(~u32(1), depth)
				depth += 1
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				continue
			}
			if c == '}' && depth != 0 {
				depth -= 1
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				continue
			}
			p = scan_find_special(h, lhs, h.end, '{', false, true)
			if depth != 0 {
				p = scan_find_special(h, lhs, p, '}', false, false)
				// `*[` starts the default variant
				gap = lhs
				for {
					gap = scan_find_special(h, gap + 1, p, '*', false, false)
					if gap >= p {
						break
					}
					if byte_in_range(h, gap + 1) != '[' {
						continue
					}
					p = gap
					break
				}
			}
			// trailing blanks stay a gap
			p = ini_trim(h, lhs, p)
			h.ptr = p
			emit(h, TOKEN_STRING, lhs, p)
			continue
		}
		// inside a placeable
		h.ptr = lhs + 1
		if c == '{' {
			variants &= rotate_left(~u32(1), depth)
			depth += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		if c == '}' {
			depth -= 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		if c == '"' {
			gap = lhs
			for {
				p = scan_find_special(h, h.ptr, h.end, '"', true, true)
				h.ptr = p
				if p >= h.end {
					break
				}
				c = byte_at(h, p)
				if c == '"' {
					h.ptr = p + 1
					break
				}
				if c != '\\' {
					break
				}
				emit(h, TOKEN_STRING, gap, p)
				c = byte_in_range(h, p + 1)
				gap = scan_hex_run(h, p + 2, 6 if c == 'U' else 4) if (c | ' ') == 'u' else (p + 1 if c == 0 ||
					in_set(c, {'\n', '\r'}) else lex_escape_end(h, p))
				emit(h, TOKEN_STRING_ESCAPE, p, gap)
				h.ptr = gap
			}
			emit(h, TOKEN_STRING, gap, h.ptr)
			continue
		}
		p = byte_in_range(h, h.ptr)
		if c == '-' && p == '>' {
			h.ptr += 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			variants |= (u32(1) << ((depth - 1) & 31))
			// a variant can follow `->` on the same line
			p = lex_skip_space_at(h, h.ptr)
			emit_gap(h, h.ptr, p)
			h.ptr = p
			c = byte_in_range(h, h.ptr)
			if c == '[' || c == '*' && byte_in_range(h, h.ptr + 1) == '[' {
				fluent_variant_key(h)
			}
			continue
		}
		if is_digit(c) || c == '-' && is_digit(p) {
			h.ptr = lhs + u32(c == '-')
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'$', '-', '.'}) && is_name_start(p) {
			scan_ident_run(h, '-')
			emit(h, TOKEN_VARIABLE if c == '$' else (TOKEN_CONSTANT if c == '-' else TOKEN_ATTRIBUTE), lhs, h.ptr)
			continue
		}
		if is_name_start(c) {
			// FUNC( is a call, name: a named argument, else a message
			scan_ident_run(h, '-')
			p = byte_in_range(h, lex_skip_space_at(h, h.ptr))
			emit(h, TOKEN_FUNCTION if p == '(' else (TOKEN_VARIABLE_PARAMETER if p == ':' else TOKEN_PROPERTY), lhs,
				h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ',' || c == ':' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.fluent, Fluent_Carry{depth = depth, variants = variants})
		h.stream_depth = false
	}
}
