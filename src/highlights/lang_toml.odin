// Ported from pierre/packages/highlights/src/langs/toml.wat (Apache-2.0)
#+private
package highlights

Toml_State :: struct {
	toml_stack: [1024]bool,
}

toml_live_stack :: proc(h: ^Lexer) -> []u8 {
	return (([^]u8)(&h.toml_stack))[:size_of(h.toml_stack)]
}

// The container stack holds one kind byte per nesting level.
toml_is_bare_key :: proc(c: u32) -> bool {
	return is_digit(c) || is_letter(c) || c == '_' || c == '-'
}

// End of the bare-key run [A-Za-z0-9_-] starting at `p` - 16 bytes per
// step, clamped to `h.end`. Bare keys are ASCII, so unlike `scan_ident_run` this
// stops at bytes >= 0x80 instead of absorbing a UTF-8 sequence.
toml_bare_key_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		w := load128(h, p)
		mask := bitmask(vec_or(vec_or(vec_le(vec_sub(vec_or(w, splat(' ')), splat('a')), splat(25)), vec_le(vec_sub(w, splat('0')), splat('\t'))),
			vec_or(vec_eq(w, splat('_')), vec_eq(w, splat('-'))))) ~ 65535
		if mask != 0 {
			p += trailing_zeros(mask)
			break
		}
		p += 16
	}
	if p > h.end {
		p = h.end
	}
	return p
}

// TOML digits may contain underscores only between digits. `base` is 2, 8,
// 10, or 16; the caller checks that at least one digit was consumed.
// Returns the end of the last digit: `q` trails `p` by an underscore that
// has no digit after it yet.
toml_scan_digits :: proc(h: ^Lexer, p, base: u32) -> u32 {
	p := p
	q := p
	start := p
	for p < h.end {
		c := byte_at(h, p)
		p += 1
		if is_hex(c) if base == 16 else c - '0' < base {
			q = p
			continue
		}
		// one `_` may follow a digit
		if c != '_' || q != p - 1 || q <= start {
			break
		}
	}
	return q
}

toml_is_value_end :: proc(h: ^Lexer, p: u32) -> bool {
	if p >= h.end {
		return true
	}
	c := byte_at(h, p)
	return in_set(c, {'\t', '\n', '\r', ' ', '#', ',', ']', '}'})
}

// The two-digit decimal number at `p`, or -1 unless both bytes are digits
// before `h.end`. Both loads stay inside the input slack.
toml_two_digit_value :: proc(h: ^Lexer, p: u32) -> u32 {
	hi := byte_at(h, p) - '0'
	lo := byte_at(h, p + 1) - '0'
	return hi * 10 + lo if p + 2 <= h.end && hi <= 9 && lo <= 9 else NONE
}

// Whether two digits at `p` read a number in [`min_`, `max_`]. The unsigned
// compare sends a missing number (-1) out of range.
toml_two_digits :: proc(h: ^Lexer, p, min_, max_: u32) -> bool {
	return toml_two_digit_value(h, p) - min_ <= max_ - min_
}

// Whether `p` starts an `HH:MM` hour and minute. The colon is tested first:
// most values are not times.
toml_hour_minute :: proc(h: ^Lexer, p: u32) -> bool {
	return byte_in_range(h, p + 2) == ':' && toml_two_digits(h, p, 0, 23) && toml_two_digits(h, p + 3, 0, 59)
}

// End of the whitespace a line-ending backslash trims: spaces, tabs, LFs,
// and CRLFs from `q`, clamped to `h.end`.
toml_trim_end :: proc(h: ^Lexer, q: u32) -> u32 {
	q := q
	for q < h.end {
		c := byte_at(h, q)
		if in_set(c, {'\t', '\n', ' '}) {
			q += 1
			continue
		}
		if c != '\r' {
			break
		}
		if q + 1 >= h.end {
			break
		}
		if byte_at(h, q + 1) != '\n' {
			break
		}
		q += 2
	}
	return q
}

// Scan a basic string body from `h.ptr` with TOML's escape productions and
// the three-to-five-quote close. `seg` starts the pending string token;
// `trim` is one when the previous chunk ended inside the whitespace a
// line-ending backslash trims, so the leading whitespace here is still
// escape text. Returns 1 after the closing quote(s), 2 when the body
// reached `h.end` inside such a trim run, and 0 when it reached `h.end` - or,
// single-line, an unconsumed raw line break - otherwise.
toml_basic_string_body :: proc(h: ^Lexer, multiline: bool, hl, seg, trim: u32) -> u32 {
	seg := seg
	trim := trim
	closed: bool
	e: u32
	if trim != 0 {
		e = toml_trim_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
		if h.ptr >= h.end {
			return 2
		}
		trim = 0
	}
	for h.ptr < h.end {
		// One pass stops on the closing quote, an escape, and - for a
		// single-line string - the raw line break that leaves it unterminated.
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, !multiline)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		// a raw line break: unterminated, left unconsumed
		if c != '"' && c != '\\' {
			break
		}
		if c == '"' {
			if !multiline {
				h.ptr += 1
				closed = true
				break
			}
			quotes: u32 = 0
			for quotes < 5 {
				if h.ptr >= h.end {
					break
				}
				if byte_at(h, h.ptr) != '"' {
					break
				}
				quotes += 1
				h.ptr += 1
			}
			if quotes >= 3 {
				closed = true
				break
			}
			continue
		}
		// Only TOML escape productions receive the escape capture.
		emit(h, hl, seg, h.ptr)
		e = h.ptr + 1
		escape := false
		line := false
		trim = 0
		if h.ptr + 1 < h.end {
			c = byte_at(h, h.ptr + 1)
			if in_set(c, {'"', '\\', 'b', 'e', 'f', 'n', 'r', 't'}) {
				e = h.ptr + 2
				escape = true
			}
			// `\xHH`, `\uHHHH`, and `\UHHHHHHHH` need all their hex digits
			digits: u32 = 2 if c == 'x' else (4 if c == 'u' else (8 if c == 'U' else 0))
			q: u32
			if digits != 0 {
				q = scan_hex_run(h, h.ptr + 2, digits)
				if q == h.ptr + digits + 2 {
					e = q
					escape = true
				}
			}
			// a line-ending backslash: the escape spans the line break and
			// every blank line and indentation up to the next content
			if multiline {
				q = h.ptr + 1
				for q < h.end {
					c = byte_at(h, q)
					if !is_blank(c) {
						break
					}
					q += 1
				}
				if q < h.end {
					c = byte_at(h, q)
					if c == '\n' {
						q += 1
						line = true
					}
					if c == '\r' && q + 1 < h.end && byte_at(h, q + 1) == '\n' {
						q += 2
						line = true
					}
				}
				if line {
					e = toml_trim_end(h, q)
					escape = true
					// a trim run cut off by the chunk end continues in the
					// next chunk
					trim = u32(e == h.end)
				}
			}
		}
		emit(h, TOKEN_STRING_ESCAPE if escape else hl, h.ptr, e)
		h.ptr = e
		seg = h.ptr
	}
	emit(h, hl, seg, h.ptr)
	return 1 if closed else (2 if trim != 0 else 0)
}

// Checkpoint a multi-line string left open at the chunk end as toml stream
// mode 13: the quote byte in `h.stream_a` and, in `h.stream_b`, whether a
// line-ending backslash is still trimming leading whitespace. The shared
// fixed-delimiter mode cannot resume these bodies: it knows nothing about
// escapes or the two extra quotes a closing delimiter may absorb.
toml_stream_open :: proc(h: ^Lexer, quote: u32, trim: bool, hl: u32) {
	if h.streaming && h.ptr == h.end {
		h.stream_mode = 13
		h.stream_a = quote
		h.stream_b = u32(trim)
		h.stream_hl = hl
	}
}

// A `"""` multi-line basic string at `h.ptr`. The caller checked that its
// three quotes end before `h.end`.
toml_basic_string :: proc(h: ^Lexer, hl: u32) {
	seg := h.ptr
	h.ptr += 3
	status := toml_basic_string_body(h, true, hl, seg, 0)
	if status != 1 {
		toml_stream_open(h, '"', status == 2, hl)
	}
}

// Scan a multi-line literal string body from `h.ptr`: hop between quotes with
// SIMD and stop after a run of three to five, since up to two quotes may
// precede the closing delimiter. `lhs` starts the pending token. Returns 1
// when the string closed, 0 when it ran to `h.end`.
toml_literal_string_body :: proc(h: ^Lexer, hl, lhs: u32) -> bool {
	closed: bool
	for {
		h.ptr = lex_find_byte(h, h.ptr, '\'')
		if h.ptr >= h.end {
			break
		}
		quotes: u32 = 0
		for quotes < 5 {
			if h.ptr >= h.end {
				break
			}
			if byte_at(h, h.ptr) != '\'' {
				break
			}
			quotes += 1
			h.ptr += 1
		}
		if quotes >= 3 {
			closed = true
			break
		}
	}
	emit(h, hl, lhs, h.ptr)
	return closed
}

// A `'''` multi-line literal string at `h.ptr`. The caller checked that its
// three quotes end before `h.end`.
toml_literal_string :: proc(h: ^Lexer, hl: u32) {
	lhs := h.ptr
	h.ptr += 3
	if !toml_literal_string_body(h, hl, lhs) {
		toml_stream_open(h, '\'', false, hl)
	}
}

// Saved when a chunk ends and loaded when the next one starts.
Toml_Carry :: struct #packed {
	depth: u32,
	header, key: bool,
}

// Saved when the main loop stops inside a long line.
Toml_Locals :: struct #packed {
	depth: u32,
	header, key, stream_root: bool,
}

hl_toml :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TOML)
	depth: u32
	header, key, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Toml_Locals)^
		depth = saved.depth
		header = saved.header
		key = saved.key
		stream_root = saved.stream_root
	} else {
		key = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.toml
			depth = saved.depth
			header = saved.header
			key = saved.key
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Toml_Locals)^ = {depth = depth, header = header, key = key, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// TOML whitespace is space/tab; records are separated by LF or CRLF.
		gap := h.ptr
		saw_newline := false
		c: u32
		for h.ptr < h.end {
			c = byte_at(h, h.ptr)
			if !in_set(c, {'\t', '\n', '\r', ' '}) {
				break
			}
			if c == '\n' {
				saw_newline = true
			}
			h.ptr += 1
		}
		emit_gap(h, gap, h.ptr)
		if saw_newline {
			header = false
			if depth == 0 {
				key = true
			}
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c = byte_at(h, h.ptr)
		// Comments always run to the bounded line end.
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		// Quoted keys use property color, while values use string color.
		if c == '"' || c == '\'' {
			hl := TOKEN_PROPERTY if key || header else TOKEN_STRING
			if !key && !header && h.ptr + 3 <= h.end && byte_at(h, h.ptr + 1) == c && byte_at(h, h.ptr + 2) == c {
				if c == '"' {
					toml_basic_string(h, hl)
				} else {
					toml_literal_string(h, hl)
				}
			} else if c == '"' {
				h.ptr += 1
				toml_basic_string_body(h, false, hl, lhs, 0)
			} else {
				lex_raw_string(h, '\'', false, hl)
			}
			continue
		}
		// A bare key can consist entirely of digits, so key context wins.
		if (key || header) && toml_is_bare_key(c) {
			h.ptr = toml_bare_key_end(h, h.ptr)
			emit(h, TOKEN_PROPERTY, lhs, h.ptr)
			continue
		}
		// Assignment enters value context.
		if c == '=' {
			key = false
			h.ptr += 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		// A bracket in key context opens a table header; otherwise an array.
		if c == '[' {
			if key && depth == 0 {
				header = true
			} else {
				if depth < 1024 {
					h.toml_stack[depth] = false
				}
				depth += 1
				key = false
			}
			h.ptr += 1
			if header && byte_in_range(h, h.ptr) == '[' {
				h.ptr += 1
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ']' {
			h.ptr += 1
			if header && byte_in_range(h, h.ptr) == ']' {
				h.ptr += 1
			}
			if header {
				header = false
				key = false
			} else if depth != 0 {
				depth -= 1
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		// A low-bit container stack distinguishes arrays from inline tables.
		if c == '{' {
			if depth < 1024 {
				h.toml_stack[depth] = true
			}
			depth += 1
			key = true
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == '}' {
			if depth != 0 {
				depth -= 1
			}
			key = false
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == '.' || c == ',' {
			if c == ',' {
				key = false
				if depth != 0 && depth <= 1024 {
					key = h.toml_stack[depth - 1]
				}
			}
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// Booleans and special floats are exact, case-sensitive TOML atoms.
		p := lhs + 4
		if p <= h.end && match_at(h, lhs, "true") && toml_is_value_end(h, p) {
			h.ptr = p
			emit(h, TOKEN_CONSTANT, lhs, h.ptr)
			continue
		}
		p = lhs + 5
		if p <= h.end && match_at(h, lhs, "false") && toml_is_value_end(h, p) {
			h.ptr = p
			emit(h, TOKEN_CONSTANT, lhs, h.ptr)
			continue
		}
		// `s` skips an optional sign, for special and decimal floats; `lhs` is
		// before `h.end` here
		s := lhs + u32(c == '+' || c == '-')
		q := s + 3
		if q <= h.end && (match_at(h, s, "inf") || match_at(h, s, "nan")) && toml_is_value_end(h, q) {
			h.ptr = q
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// Date/time recognition follows the fixed-width RFC 3339 grammar.
		// A space delimiter remains part of the date-time token. Anything
		// that is not a full date tries a bare time from `lhs`.
		date := false
		time := true
		q = lhs
		r: u32
		if lhs + 10 <= h.end && byte_at(h, lhs + 4) == '-' && byte_at(h, lhs + 7) == '-' {
			// the year's two-digit halves and the month, -1 where not digits
			year := toml_two_digit_value(h, lhs)
			r = toml_two_digit_value(h, lhs + 2)
			n := toml_two_digit_value(h, lhs + 5)
			if i32(year | r) >= 0 && n - 1 <= 11 {
				// days in the month: 28 plus the month's two bits of
				// 0x3bbeecc, plus one in a leap February. A year is a
				// multiple of 4 when its low half is, or, for a year ending
				// in 00, its century half; that also covers the 400 rule.
				limit := ((u32(0x3bbeecc) >> ((n << 1) & 31)) & 3) + 28 + u32(n == 2 &&
					((r if r != 0 else year) & 3) == 0)
				if toml_two_digits(h, lhs + 8, 1, limit) {
					p = lhs + 10
					c = byte_in_range(h, p)
					if (c | ' ') == 't' || c == ' ' && toml_hour_minute(h, p + 1) {
						date = true
						q = p + 1
					} else {
						time = false
						if toml_is_value_end(h, p) {
							h.ptr = p
							emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
							continue
						}
					}
				}
			}
		}
		if time && toml_hour_minute(h, q) {
			p = q + 5
			r = 0
			if byte_in_range(h, p) == ':' && toml_two_digits(h, p + 1, 0, 60) {
				p += 3
				r = 1
			}
			if (r & u32(p + 1 < h.end && byte_at(h, p) == '.' && is_digit(byte_at(h, p + 1)))) != 0 {
				p += 1
				for p < h.end {
					if !is_digit(byte_at(h, p)) {
						break
					}
					p += 1
				}
			}
			if date {
				c = byte_in_range(h, p)
				if (c | ' ') == 'z' {
					p += 1
				} else if (c == '+' || c == '-') && toml_hour_minute(h, p + 1) {
					p += 6
				}
			}
			if toml_is_value_end(h, p) {
				h.ptr = p
				emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
				continue
			}
		}
		// Radix integers are unsigned and require at least one base digit.
		base: u32 = 0
		if lhs + 1 < h.end && byte_at(h, lhs) == '0' {
			c = byte_at(h, lhs + 1)
			if c == 'x' {
				base = 16
			}
			if c == 'o' {
				base = 8
			}
			if c == 'b' {
				base = 2
			}
		}
		if base != 0 {
			q = lhs + 2
			p = toml_scan_digits(h, q, base)
			if p > q {
				h.ptr = p
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				continue
			}
		}
		// Decimal integers and floats reject leading zeroes, trailing
		// underscores, incomplete fractions, and incomplete exponents.
		p = s
		if p < h.end && is_digit(byte_at(h, p)) {
			if byte_at(h, p) == '0' {
				p += 1
			} else {
				p = toml_scan_digits(h, p, 10)
			}
			if p + 1 < h.end && byte_at(h, p) == '.' && is_digit(byte_at(h, p + 1)) {
				p = toml_scan_digits(h, p + 1, 10)
			}
			c = byte_in_range(h, p)
			if (c | ' ') == 'e' {
				q = p + 1
				c = byte_in_range(h, q)
				if c == '+' || c == '-' {
					q += 1
				}
				r = toml_scan_digits(h, q, 10)
				if r > q {
					p = r
				}
			}
			h.ptr = p
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// Malformed atoms remain plain and stop before TOML punctuation.
		h.ptr = lhs
		// the shared terminators cover `h.end`, whitespace, `#`, `,`, `]`,
		// and `}`; a plain atom also stops before the remaining punctuation
		for h.ptr < h.end {
			c = byte_at(h, h.ptr)
			if in_set(c, {'\t', '\n', '\r', ' ', '"', '#', '\'', ',', '.', '=', '[', ']', '{', '}'}) {
				break
			}
			h.ptr += 1
		}
		if h.ptr == lhs {
			h.ptr += 1
		}
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	// publish the active stack prefix for live state capture
	live_stack_used(h, LANGUAGE_TOML, depth)
	if stream_root {
		checkpoint_save(h, &h.checkpoints.toml, Toml_Carry{depth = depth, header = header, key = key})
		h.stream_depth = false
	}
}

// Resume toml stream mode 13: a multi-line string body left open at the
// previous chunk end, literal when `h.stream_a` is the single quote and basic
// otherwise. Returns 1 when the body consumed the whole chunk, 0 when the
// language lexer should continue from `h.ptr`. When the whole chunk is string
// body `hl_toml` does not run, so `h.live_stack_bytes` keeps the depth restored
// for this line, which is still the live stack prefix.
toml_stream_resume :: proc(h: ^Lexer) -> bool {
	status: u32
	if h.stream_a == 39 {
		status = u32(toml_literal_string_body(h, h.stream_hl, h.ptr))
	} else {
		status = toml_basic_string_body(h, true, h.stream_hl, h.ptr, h.stream_b)
	}
	if status != 1 && h.ptr == h.end {
		h.stream_b = u32(status == 2)
		return true
	}
	h.stream_mode = 0
	return false
}
