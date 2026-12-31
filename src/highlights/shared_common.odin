// Ported from pierre/packages/wat-tools/wat/common.wat (Apache-2.0)
#+private
package highlights

// the default identifier run: `$` is an identifier byte in every language
// that uses it
lex_scan_ident :: proc(h: ^Lexer) {
	scan_ident_run(h, '$')
}

// Scan a number with radix digits, separators, exponents, and type suffixes.
// Include `.` only when a digit follows it. Start after any sign, at the
// first digit or dot, so hex `e` digits cannot consume a following sign.
lex_scan_number :: proc(h: ^Lexer) {
	lex_scan_number_body(h, h.ptr + 1 < h.end && (load16(h, h.ptr) | 0x2000) == pack32("0x"))
}

// Keep the radix when resuming after the dot of a hexadecimal fraction.
lex_scan_number_body :: proc(h: ^Lexer, hex: bool) {
	prev: u32
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if is_ident_continue(c) {
			prev = c
			h.ptr += 1
			continue
		}
		if c == '.' {
			next := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
			if !is_digit(next) {
				break
			}
			prev = c
			h.ptr += 1
			continue
		}
		if (c == '+' || c == '-') && (!hex && (prev | 32) == 'e' || (prev | 32) == 'p') {
			prev = c
			h.ptr += 1
			continue
		}
		break
	}
}

lex_decimal_exponent_after_dot :: proc(h: ^Lexer, lhs: u32) {
	lhs := lhs
	if h.ptr + 3 > h.end {
		return
	}
	if (load16(h, h.ptr) | 0x2000) != pack32(".e") {
		return
	}
	p := h.ptr + 2
	c := byte_at(h, p)
	if in_set(c, {'+', '-'}) {
		p += 1
		if p >= h.end {
			return
		}
	}
	if !is_digit(byte_at(h, p)) {
		return
	}
	for {
		c = byte_at(h, lhs)
		if !is_digit(c) && c != '_' {
			return
		}
		lhs += 1
		if lhs >= h.ptr {
			break
		}
	}
	h.ptr = p
	lex_scan_number_body(h, false)
}

// Extend the shared numeric run for hexadecimal floats, whose fractional
// part may begin with an a-f digit (`0x1.fp+3`) or be empty (`0x1.p2`).
// Requiring an exponent preserves members such as Swift's `0xff.distance`.
lex_scan_hex_number :: proc(h: ^Lexer, require_exponent: bool) {
	lhs := h.ptr
	lex_scan_number(h)
	if lhs + 1 < h.end && byte_at(h, lhs) == '0' && (byte_at(h, lhs + 1) | ' ') == 'x' {
		if h.ptr < h.end {
			next := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
			if byte_at(h, h.ptr) == '.' && (is_hex(next) || (next | 32) == 'p') {
				if require_exponent || (next | 32) == 'p' {
					p := h.ptr + 1
					c: u32
					for p < h.end {
						c = byte_at(h, p)
						if !is_hex(c) && c != '_' {
							break
						}
						p += 1
					}
					if p >= h.end || (byte_at(h, p) | ' ') != 'p' {
						return
					}
					p += 1
					if p < h.end {
						c = byte_at(h, p)
						if c == '+' || c == '-' {
							p += 1
						}
					}
					if p >= h.end || !is_digit(byte_at(h, p)) {
						return
					}
				}
				h.ptr += 1
				lex_scan_number_body(h, true)
			}
		}
	}
}

// Find the end of the escape at backslash `p`, bounded by `h.end`.
// Keep an escaped UTF-8 character whole. Include LF after an escaped CR
// so a backslash before CRLF continues the line.
lex_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	e := utf8_span_end(h, p + 2, h.end)
	if e == p + 2 && byte_at(h, p + 1) == '\r' && e < h.end && byte_at(h, e) == '\n' {
		e += 1
	}
	return e
}

// Scan a quoted literal body. `seg` includes the opening quote for a new
// token and starts at `h.ptr` when resuming a stream chunk. Returns 1 after a
// closing quote, 2 after an escaped newline at EOF, or 0 otherwise.
lex_string_body :: proc(h: ^Lexer, quote, multiline, hl, seg: u32) -> u32 {
	seg := seg
	status: u32
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, multiline == 0)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			status = 1
			break
		}
		// a raw line break: unterminated, left unconsumed
		if c != '\\' {
			break
		}
		emit(h, hl, seg, h.ptr)
		e := lex_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		if h.ptr == h.end && h.ptr > seg && is_newline(byte_at(h, h.ptr - 1)) {
			status = 2
		}
		seg = h.ptr
	}
	emit(h, hl, seg, h.ptr)
	return status
}

// Scan the quoted literal at `h.ptr` and emit escapes separately.
// Keep UTF-8 characters whole, including malformed escapes.
// Checkpoint only at `h.eof`. An embedded region's earlier `h.end` must not
// continue into the next chunk.
lex_string :: proc(h: ^Lexer, quote: u32, multiline: bool, hl: u32) {
	lhs := h.ptr
	h.ptr += 1
	status := lex_string_body(h, quote, u32(multiline), hl, lhs)
	if h.streaming && h.ptr == h.eof && status != 1 && (multiline || status == 2) {
		h.stream_mode = 2
		h.stream_a = quote
		h.stream_b = u32(multiline)
		h.stream_hl = hl
	}
}

lex_raw_string_body :: proc(h: ^Lexer, quote, multiline, hl, lhs: u32) -> bool {
	h.ptr = scan_find_special(h, h.ptr, h.end, quote, false, multiline == 0)
	// the closing quote is consumed; a raw line break is left unconsumed
	if h.ptr < h.end && byte_at(h, h.ptr) == quote {
		h.ptr += 1
		emit(h, hl, lhs, h.ptr)
		return true
	}
	emit(h, hl, lhs, h.ptr)
	return false
}

lex_raw_string :: proc(h: ^Lexer, quote: u32, multiline: bool, hl: u32) {
	lhs := h.ptr
	h.ptr += 1
	closed := lex_raw_string_body(h, quote, u32(multiline), hl, lhs)
	if h.streaming && multiline && !closed && h.ptr == h.eof {
		h.stream_mode = 3
		h.stream_a = quote
		h.stream_b = u32(multiline)
		h.stream_hl = hl
	}
}

// Find the end of the C escape at backslash `p`, bounded by `h.end`.
// Accept `\uXXXX`, `\UXXXXXXXX`, `\x` with at most 64 hex digits,
// up to three octal digits, or `\N{...}`. Stop a named escape at `}`,
// a quote, backslash, or line break. Otherwise use `lex_escape_end` for
// one escaped character or line continuation. Keep UTF-8 characters whole.
lex_c_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	c := byte_at(h, p + 1) if p + 1 < h.end else 0
	e := p + 2
	done: {
		if c == 'u' {
			e = scan_hex_run(h, e, 4)
			break done
		}
		if c == 'U' {
			e = scan_hex_run(h, e, 8)
			break done
		}
		if c == 'x' {
			e = scan_hex_run(h, e, 64)
			break done
		}
		if c == 'N' && e < h.end && byte_at(h, e) == '{' {
			e += 1
			for {
				if e >= h.end {
					break done
				}
				c = byte_at(h, e)
				if in_set(c, {'\n', '\r', '"', '\'', '\\'}) {
					break done
				}
				e += 1
				if c == '}' {
					break done
				}
			}
		}
		if c - '0' <= 7 {
			// the first digit is already in; take up to two more
			for {
				if e >= h.end || e - p >= 4 {
					break done
				}
				if byte_at(h, e) - '0' > 7 {
					break done
				}
				e += 1
			}
		}
		e = lex_escape_end(h, p)
	}
	return utf8_span_end(h, e, h.end)
}

// Scan a C-family literal body from `h.ptr`. Bytes from `seg` are not yet
// emitted. Emit the body as `hl` and C escapes as string.escape.
// A backslash before a line break continues the literal.
// If `suffix` is set, include a C++ identifier suffix after the quote.
//
// Return 1 after the closing quote, or 0 at a raw line break or `h.end`.
// Return 2 if `h.end` follows an escaped line break. The caller must save
// this state and resume with `lex_c_string_body` to preserve C escape rules.
lex_c_string_body :: proc(h: ^Lexer, q, hl, seg: u32, suffix: bool) -> u32 {
	seg := seg
	status: u32
	for {
		// hop to the next quote, backslash, or line break, 16 bytes per step
		h.ptr = scan_find_special(h, h.ptr, h.end, q, true, true)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == q {
			h.ptr += 1
			if suffix {
				if h.ptr < h.end && is_ident_start(byte_at(h, h.ptr)) {
					lex_scan_ident(h)
				}
			}
			status = 1
			break
		}
		// a raw line break: unterminated, left unconsumed
		if c != '\\' {
			break
		}
		emit(h, hl, seg, h.ptr)
		e := lex_c_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
		// an escaped line break that ends the chunk leaves the literal open
		if h.ptr == h.end && is_newline(byte_at(h, h.ptr - 1)) {
			status = 2
			break
		}
	}
	emit(h, hl, seg, h.ptr)
	return status
}

// Scan a C-family literal from the opening quote at `h.ptr`, without a suffix.
// Any prefix is already emitted. Return the quote byte if the chunk ends
// after an escaped line break, or 0 otherwise. The caller saves the quote
// in a checkpointed local and resumes with `lex_c_string_body`.
lex_c_string :: proc(h: ^Lexer, hl: u32) -> u32 {
	lhs := h.ptr
	q := byte_at(h, lhs)
	h.ptr = lhs + 1
	return q if lex_c_string_body(h, q, hl, lhs, false) == 2 else 0
}

// Find the nearest byte before `p` that is not a space or tab.
// Stop at a line break or `h.src_base`. Return 0 if none is found.
// This keeps lookbehind consistent between whole-buffer and line chunks.
lex_line_byte_before :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p > h.src_base {
		p -= 1
		c := byte_at(h, p)
		if is_newline(c) {
			break
		}
		if is_blank(c) {
			continue
		}
		return c
	}
	return 0
}

// Resume at `h.ptr` the string literal `lex_c_string` left open with quote `q`
// (0: nothing open). Returns the quote again when this chunk also ends
// right after an escaped line break inside it, and 0 otherwise.
lex_c_string_resume :: proc(h: ^Lexer, q: u32) -> u32 {
	return (q if lex_c_string_body(h, q, TOKEN_STRING, h.ptr, false) == 2 else 0) if q != 0 else 0
}

lex_line_comment :: proc(h: ^Lexer, skip, hl: u32) {
	lhs := h.ptr
	h.ptr += skip
	if h.ptr > h.end {
		h.ptr = h.end
	}
	scan_to_line_end(h)
	emit(h, hl, lhs, h.ptr)
}

lex_block_comment :: proc(h: ^Lexer, skip, hl: u32) {
	lhs := h.ptr
	h.ptr += skip
	if h.ptr > h.end {
		h.ptr = h.end
	}
	scan_block_comment_end(h)
	emit(h, hl, lhs, h.ptr)
	if h.streaming && h.ptr == h.eof && (h.ptr - lhs < 2 || !match_at(h, h.ptr - 2, "*/")) {
		h.stream_mode = 1
		h.stream_hl = hl
	}
}

// Save a delimiter for a multiline token with one highlight and no nesting.
// The delimiter region holds 32 bytes. Longer delimiters would overwrite
// lexer checkpoints, so those tokens end at the chunk boundary.
// `h.stream_b` starts at 0; a lexer can then set it to a byte that escapes the
// delimiter right before it (see `stream_resume_fixed`).
stream_set_fixed :: proc(h: ^Lexer, delimiter, length, hl: u32) {
	if h.streaming && length <= 32 && h.ptr == h.eof {
		copy_bytes(h, DELIMITER, delimiter, length)
		h.stream_mode = 20
		h.stream_a = length
		h.stream_b = 0
		h.stream_hl = hl
	}
}

stream_set_fixed32 :: proc(h: ^Lexer, delimiter, length, hl: u32) {
	store32(h, DELIMITER, delimiter)
	stream_set_fixed(h, DELIMITER, length, hl)
}

// Save a two-byte nested delimiter pair. Packed constants use source byte
// order, for example `/*` and `*/`.
stream_set_nested :: proc(h: ^Lexer, depth, open, close, hl: u32) {
	if h.streaming && depth != 0 && h.ptr == h.eof {
		h.stream_mode = 21
		h.stream_a = depth
		h.stream_b = open
		h.stream_c = close
		h.stream_hl = hl
	}
}

// Perl and Ruby accept a bare heredoc argument after a filehandle or
// method. An operator following its name instead makes `<<BITS | 1` a shift.
lex_heredoc_argument :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	c := byte_at(h, p)
	if c == '"' || c == '\'' {
		return true
	}
	for p < h.end {
		if !is_ident_continue(byte_at(h, p)) {
			break
		}
		p += 1
	}
	p = lex_skip_space_at(h, p)
	if p >= h.end {
		return true
	}
	c = byte_at(h, p)
	return in_set(c, {'\n', '\r', '#', ')', ',', '.', ';'})
}

// Check whether the delimiter ending at `p` closes the body.
// Heredoc terminators require LF, CR, or `h.end` after them.
// For word closers, `trim` bit 4 accepts a following blank (`=end # done`)
// and bit 8 accepts any non-letter (`=cut`).
line_delimiter_ends :: proc(h: ^Lexer, p, trim: u32) -> bool {
	if p >= h.end {
		return true
	}
	c := byte_at(h, p)
	if is_newline(c) {
		return true
	}
	if (trim & 4) != 0 {
		// space, or \t \n \v \f \r
		return is_space(c)
	}
	if (trim & 8) != 0 {
		return !is_letter(c)
	}
	return false
}

// WARNING: the checkpoint has only 32 bytes. Long labels keep their
// first 24 bytes and a 64-bit FNV-1a hash of the rest.
line_delimiter_hash :: proc(h: ^Lexer, p, n: u32) -> u64 {
	p := p
	stop := p + n
	p += 24
	h_: u64 = 0xcbf29ce484222325
	for {
		h_ = (h_ ~ u64(byte_at(h, p))) * 0x100000001b3
		p += 1
		if p >= stop {
			break
		}
	}
	return h_
}

stream_save_line_delimiter :: proc(h: ^Lexer, p, n: u32) {
	n := n
	if p == DELIMITER {
		return
	}
	if n > 32 {
		store64(h, DELIMITER + 24, line_delimiter_hash(h, p, n))
		n = 24
	}
	copy_bytes(h, DELIMITER, p, n)
}

// do the `n` bytes at `a` equal those at `b`? The whole run must fit before
// `h.end`; the masked wide loads may pass it into the input slack.
line_delimiter_eq :: proc(h: ^Lexer, a, b, n: u32) -> bool {
	a := a
	b := b
	n := n
	if a + n > h.end {
		return false
	}
	if b == DELIMITER && n > 32 {
		if load64(h, a) != load64(h, b) {
			return false
		}
		// WARNING: do not hash across lines when a long label has a common prefix.
		if scan_find_special(h, a, a + n, '\n', false, true) < a + n {
			return false
		}
		if line_delimiter_hash(h, a, n) != load64(h, b + 24) {
			return false
		}
		n = 24
	}
	if n == 0 {
		return true
	}
	for {
		if n < 8 {
			mask := ~u64(0) >> (u64((8 - n) << 3) & 63)
			if (load64(h, a) & mask) != (load64(h, b) & mask) {
				return false
			}
			break
		}
		if load64(h, a) != load64(h, b) {
			return false
		}
		a += 8
		b += 8
		n -= 8
		if n == 0 {
			break
		}
	}
	return true
}

// Save a whole-line delimiter for Bash or Terraform heredocs.
// `trim` 1 permits leading tabs, 2 also permits spaces. Bits 4 and 8
// mark word closers (see `line_delimiter_ends`).
stream_set_line :: proc(h: ^Lexer, delimiter, length, trim, hl: u32) {
	if h.streaming && h.ptr == h.eof {
		stream_save_line_delimiter(h, delimiter, length)
		h.stream_mode = 22
		h.stream_a = length
		h.stream_b = trim
		h.stream_hl = hl
	}
}

// Save the kind of embedded region that continues in the next chunk:
// 1 script, 2 style, 3 TSX front matter, 4 YAML front matter, 5 MDX JSX,
// 6-8 framework expressions, 9-13 unfinished HTML/XML/Vue/Svelte/Astro
// start tags, 23 a Jinja-family start tag cut by a template tag, 26-27 an
// ERB start tag or ERB tag, 28 a Haml or Pug body, 29 an HTTP or Hurl body,
// 14-16 a CSS preprocessor style body, 17-18 a TypeScript or plain-text
// script, 38-39 a ShaderLab HLSL or GLSL body, 42 a Stylus style body,
// 60-61 HTML textarea/title, 92-93 an Org or Wikitext source block, 96 a Glimmer template. The owning
// lexer resumes start tags through `stream_resume_lang`.
stream_set_region :: proc(h: ^Lexer, kind: u32) {
	if h.streaming && h.ptr == h.eof {
		h.stream_region_kind = kind
		h.stream_region_started = 0
	}
}

// Resume a fixed-delimiter body: hop to each occurrence of the delimiter's
// first byte with SIMD, then verify the rest.
stream_resume_fixed :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	p := h.ptr
	for {
		p = lex_find_byte(h, p, byte_at(h, DELIMITER))
		if p + h.stream_a > h.end {
			break
		}
		i: u32 = 1
		matched := true
		for i < h.stream_a {
			if byte_at(h, p + i) != byte_at(h, DELIMITER + i) {
				matched = false
				break
			}
			i += 1
		}
		// the escape byte in `h.stream_b` cancels a delimiter, as `\"""` in GraphQL
		if h.stream_b != 0 && p > lhs && byte_at(h, p - 1) == h.stream_b {
			matched = false
		}
		if matched {
			h.ptr = p + h.stream_a
			emit(h, h.stream_hl, lhs, h.ptr)
			h.stream_mode = 0
			return false
		}
		p += 1
	}
	h.ptr = h.end
	emit(h, h.stream_hl, lhs, h.ptr)
	return true
}

// A nested block comment whose opening delimiter sits at `h.ptr`. Consumes
// through the balancing close (or to `h.end`), emits `hl`, and checkpoints the
// remaining depth for streaming.
lex_nested_block_comment :: proc(h: ^Lexer, open, close, hl: u32) {
	lhs := h.ptr
	h.ptr += 2
	if h.ptr > h.end {
		h.ptr = h.end
	}
	depth := lex_nested_scan(h, 1, open, close)
	emit(h, hl, lhs, h.ptr)
	stream_set_nested(h, depth, open, close, hl)
}

stream_resume_nested :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	h.stream_a = lex_nested_scan(h, h.stream_a, h.stream_b, h.stream_c)
	emit(h, h.stream_hl, lhs, h.ptr)
	if h.stream_a == 0 {
		h.stream_mode = 0
		return false
	}
	return true
}

stream_resume_line :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	p := h.ptr
	for p < h.end {
		candidate := p
		c: u32
		if (h.stream_b & 3) != 0 {
			for candidate < h.end {
				c = byte_at(h, candidate)
				if c != '\t' && (c != ' ' || (h.stream_b & 3) != 2) {
					break
				}
				candidate += 1
			}
		}
		matched := line_delimiter_eq(h, candidate, DELIMITER, h.stream_a)
		if matched {
			h.ptr = candidate + h.stream_a
			// the delimiter must occupy the whole line, or start it for a
			// word closer; consume the line and its LF/CRLF
			if !line_delimiter_ends(h, h.ptr, h.stream_b) {
				matched = false
			}
			if matched {
				if (h.stream_b & 12) != 0 {
					scan_to_line_end(h)
				}
				if h.ptr < h.end {
					c = byte_at(h, h.ptr)
					h.ptr += 1
					if c == '\r' && h.ptr < h.end && byte_at(h, h.ptr) == '\n' {
						h.ptr += 1
					}
				}
				emit(h, h.stream_hl, lhs, h.ptr)
				h.stream_mode = 0
				return false
			}
		}
		// Skip to the next line. Treat lone CR as a terminator and CRLF as one
		// terminator, as in whole-file scans and the live line table.
		// Stopping only at LF would skip a closer after a lone CR.
		for p < h.end {
			c = byte_at(h, p)
			p += 1
			if c == '\n' {
				break
			}
			if c == '\r' {
				if p < h.end && byte_at(h, p) == '\n' {
					p += 1
				}
				break
			}
		}
	}
	h.ptr = h.end
	emit(h, h.stream_hl, lhs, h.ptr)
	return true
}

// Resume a shared comment/string mode. Returns 1 when the mode consumes the
// whole chunk and the language driver should not run yet.
stream_resume_common :: proc(h: ^Lexer) -> bool {
	status: u32
	lhs := h.ptr
	if h.stream_mode == 1 {
		scan_block_comment_end(h)
		emit(h, h.stream_hl, lhs, h.ptr)
		if h.ptr - lhs < 2 || !match_at(h, h.ptr - 2, "*/") {
			return true
		}
		h.stream_mode = 0
		return false
	}
	if h.stream_mode == 2 {
		status = lex_string_body(h, h.stream_a, h.stream_b, h.stream_hl, lhs)
		if h.ptr == h.end && status != 1 {
			return true
		}
		h.stream_mode = 0
		return false
	}
	if h.stream_mode == 3 {
		status = u32(lex_raw_string_body(h, h.stream_a, h.stream_b, h.stream_hl, lhs))
		if status == 0 {
			return true
		}
		h.stream_mode = 0
	}
	if h.stream_mode == 20 {
		return stream_resume_fixed(h)
	}
	if h.stream_mode == 21 {
		return stream_resume_nested(h)
	}
	if h.stream_mode == 22 {
		return stream_resume_line(h)
	}
	return false
}

// Skip spaces and tabs on the current line. Stop at line breaks so
// whole-buffer and line-fed scans classify `foo\n(` the same way.
lex_skip_space_at :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		c := byte_at(h, p)
		if !is_blank(c) {
			break
		}
		p += 1
	}
	return p
}

// Split a C-family `#include` or `#import` directive already bounded by
// [lhs,rhs). Return one after emitting a quoted or angle-bracket header,
// zero when the directive uses a macro or has another name.
lex_emit_include_directive :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	close: u32
	p := lhs + 1
	for p < rhs {
		if !is_blank(byte_at(h, p)) {
			break
		}
		p += 1
	}
	word := p
	if word + 6 > rhs {
		return false
	}
	// the wide loads stay inside the input slack
	if match_at(h, word, "include") {
		p = word + 7
	} else {
		if !match_at(h, word, "import") {
			return false
		}
		p = word + 6
	}
	if p > rhs {
		return false
	}
	if p < rhs && is_ident_continue(byte_at(h, p)) {
		return false
	}
	for p < rhs {
		if !is_blank(byte_at(h, p)) {
			break
		}
		p += 1
	}
	if p >= rhs {
		return false
	}
	if byte_at(h, p) == '<' {
		close = '>'
	} else {
		if byte_at(h, p) != '"' {
			return false
		}
		close = 34
	}
	header := p
	p += 1
	for p < rhs {
		if byte_at(h, p) == close {
			p += 1
			break
		}
		p += 1
	}
	emit(h, TOKEN_PREPROC, lhs, header)
	emit(h, TOKEN_STRING, header, p)
	emit(h, TOKEN_PREPROC, p, rhs)
	return true
}

// Whether the operator [lhs,rhs) is made only of `<`, `>`, and `?` - the
// bytes that glue a generic or nullable type together - so a C-family
// lexer can keep a type pending across `List<Map<K, V>>` and `String?`.
lex_is_type_glue :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	lhs := lhs
	for lhs < rhs {
		c := byte_at(h, lhs)
		if !in_set(c, {'<', '>', '?'}) {
			return false
		}
		lhs += 1
	}
	return true
}

// Whether the gap [p, stop) between two tokens holds a CR or LF. A scalar
// walk: gaps are short and usually break on their first byte, so this is
// cheaper per token than a SIMD scan.
lex_gap_has_break :: proc(h: ^Lexer, p, stop: u32) -> bool {
	p := p
	for p < stop {
		c := byte_at(h, p)
		if is_newline(c) {
			return true
		}
		p += 1
	}
	return false
}

// SCREAMING_CASE test for a name: at least one uppercase letter and only
// [A-Z0-9_]. Single letters are excluded - `T` is a type parameter, not a
// constant.
lex_is_const_case :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	lhs := lhs
	upper: bool
	if rhs - lhs < 2 {
		return false
	}
	for lhs < rhs {
		c := byte_at(h, lhs)
		if is_upper(c) {
			upper = true
		} else if !is_digit(c) && c != '_' {
			return false
		}
		lhs += 1
	}
	return upper
}

// Emit [`seg`,`h.ptr`), then the backslash escape at `h.ptr`. Advance past it.
// Return 1 if the escape ends at `h.end` with a line break, so the string
// continues in the next chunk. Return 0 otherwise.
string_escape_at :: proc(h: ^Lexer, seg: u32) -> bool {
	emit(h, TOKEN_STRING, seg, h.ptr)
	e := lex_escape_end(h, h.ptr)
	emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
	h.ptr = e
	return h.ptr == h.end && is_newline(byte_at(h, h.ptr - 1))
}

// Handle `$` in a template whose bytes from `seg` are not yet emitted.
// Recognize `${`, `name`, or a plain `$`. Inside a nested string
// (`nested`), keep `${` as text.
// `dialect` 8 escapes `$$` (Scala). Bit 16 allows `.name` segments
// (Groovy). No dialect permits `$` in names: Kotlin and Dart (dialect 0)
// end `a`b` at the second `$`.
// Return -1 after emitting `${` as punctuation.special. Otherwise return
// the start of the body's bytes that are not yet emitted.
string_dollar_at :: proc(h: ^Lexer, seg, dialect, nested: u32) -> u32 {
	at := h.ptr
	c2 := byte_in_range(h, h.ptr + 1)
	if c2 == '{' && nested == 0 {
		emit(h, TOKEN_STRING, seg, h.ptr)
		// the `{` was read below `h.end`, so this cannot overshoot
		h.ptr += 2
		emit(h, TOKEN_PUNCTUATION_SPECIAL, at, h.ptr)
		return NONE
	}
	if c2 == '$' && dialect != 0 {
		if dialect == 16 {
			h.ptr += 1
			return seg
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		h.ptr += 2
		emit(h, TOKEN_STRING_ESCAPE, at, h.ptr)
		return h.ptr
	}
	if is_ident_start(c2) && c2 != '$' {
		emit(h, TOKEN_STRING, seg, h.ptr)
		h.ptr += 1
		for {
			scan_ident_run(h, '_')
			if dialect != 16 || byte_in_range(h, h.ptr) != '.' || !is_ident_start(byte_in_range(h, h.ptr + 1)) ||
				byte_in_range(h, h.ptr + 1) == '$' {
				break
			}
			h.ptr += 1
		}
		emit(h, TOKEN_VARIABLE, at, h.ptr)
		return h.ptr
	}
	h.ptr += 1
	return seg
}
