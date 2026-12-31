// Ported from pierre/packages/highlights/src/langs/groq.wat (Apache-2.0)
#+private
package highlights

// Token in the low byte; the high byte names the capture of the next
// identifier (1: the function a `fn` declaration defines). The word
// operators are contextual: `in`, `match`, `asc`, and `desc` follow an
// operand, so after `{`, `,`, or `.` the same spelling is an attribute.
groq_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_OPERATOR, "in match asc desc"},
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
groq_words_init :: proc "contextless" () {
	keyword_table_init(&groq_words)
}

groq_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// The end of the escape at backslash `p`: `\uHHHH`, `\u{H..}`, or one
// character, which keeps UTF-8 characters whole and takes LF after an
// escaped CR.
groq_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	if groq_byte(h, p + 1) == 'u' {
		q := p + 2
		if groq_byte(h, q) != '{' {
			return scan_hex_run(h, q, 4)
		}
		q = scan_hex_run(h, q + 1, 8)
		return q + 1 if groq_byte(h, q) == '}' else q
	}
	return lex_escape_end(h, p)
}

// Scan a string body from `h.ptr` to its closing `quote`, which may be on a
// later line. Bytes from `seg` are not yet emitted. Returns 1 after the
// closing quote, 0 at `h.end`.
groq_string_body :: proc(h: ^Lexer, quote, hl, seg: u32) -> bool {
	seg := seg
	status: bool
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, false)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			status = true
			break
		}
		if c != '\\' {
			break
		}
		emit(h, hl, seg, h.ptr)
		e := groq_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = h.ptr
	}
	emit(h, hl, seg, h.ptr)
	return status
}

// The string whose opening `quote` sits at `h.ptr`. An unterminated string at
// the end of a stream chunk continues in the next one (mode 16).
groq_string :: proc(h: ^Lexer, quote: u32) {
	lhs := h.ptr
	h.ptr += 1
	if !groq_string_body(h, quote, TOKEN_STRING, lhs) && h.streaming && h.ptr == h.eof {
		h.stream_mode = 16
		h.stream_a = quote
		h.stream_hl = TOKEN_STRING
	}
}

// Resume a string left open at the previous chunk end. Returns 1 when
// the string consumed the whole chunk, 0 after its closing quote.
groq_stream_resume :: proc(h: ^Lexer) -> bool {
	if !groq_string_body(h, h.stream_a, h.stream_hl, h.ptr) && h.ptr == h.end {
		return true
	}
	h.stream_mode = 0
	return false
}

// `*` is the Everything selector unless an operand precedes it on the
// same line, where it is always multiplication - even when the RHS wraps
// past a line break or a `//` comment, e.g. `price *\n  taxRate`. When the
// star instead starts a fresh line, a same-line operand only ended the
// previous query, so it is the selector again unless `[`, `{`, `|`, a
// `//` comment, or the line end follows, so a query that starts on a new
// line after a projection still begins with the selector.
groq_star_is_everything :: proc(h: ^Lexer, p: u32, operand, line_start: bool) -> bool {
	p := p
	if !operand {
		return true
	}
	if !line_start {
		return false
	}
	p = lex_skip_space_at(h, p)
	c := groq_byte(h, p)
	return c == '[' || c == '{' || c == '/' && groq_byte(h, p + 1) == '/' || in_set(c, {'\n', '\r', '|'}) || c == 0
}

// Saved when a chunk ends and loaded when the next one starts.
Groq_Carry :: struct #packed {
	operand, member, line_start: bool,
	expect: u32,
}

// Saved when the main loop stops inside a long line.
Groq_Locals :: struct #packed {
	operand, member, line_start, stream_root: bool,
	expect: u32,
}

// `operand` is 1 after a token that can end an operand - an attribute,
// literal, parameter, `@`, `^`, `*`, or a closing bracket - and decides
// whether `*` selects everything or multiplies, whether `-` signs a
// number, and whether a word operator is an attribute. `member` is 1
// after `.` or `->`, where every word is an attribute. `expect` is 1
// after `fn`, naming the function it defines. `line_start` is 1 once the
// gap since the last token has crossed a line break - it stays 1 across a
// streamed chunk boundary that splits that gap, so a star resumed on its
// own chunk still sees the break that happened before it. All are
// checkpointed.
hl_groq :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GROQ)
	lhs, hl: u32
	operand, member: bool
	expect: u32
	line_start, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Groq_Locals)^
		operand = saved.operand
		member = saved.member
		expect = saved.expect
		line_start = saved.line_start
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.groq
			operand = saved.operand
			member = saved.member
			expect = saved.expect
			line_start = saved.line_start
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Groq_Locals)^ = {operand = operand, member = member, expect = expect,
				line_start = line_start, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails: `value_tok` and `op_tok` set `operand`, `tok` clears
		// `member`, and `emit` emits [`lhs`,`h.ptr`) as `hl`
		emit_block: {
			tok: {
				value_tok: {
					gap := h.ptr
					scan_whitespace(h)
					if lex_gap_has_break(h, gap, h.ptr) {
						line_start = true
					}
					emit_gap(h, gap, h.ptr)
					if h.ptr >= h.end {
						break
					}
					lhs = h.ptr
					c := byte_at(h, h.ptr)
					c2 := groq_byte(h, h.ptr + 1)
					c3 := groq_byte(h, h.ptr + 2)
					// this token consumes the line-start state; the next token's gap
					// starts the search for a break over again
					fresh_line := line_start
					line_start = false
					if c == '/' && c2 == '/' {
						lex_line_comment(h, 2, TOKEN_COMMENT)
						continue
					}
					if c == '"' || c == '\'' {
						groq_string(h, c)
						operand = true
						member = false
						continue
					}
					// `param`: the name starts with a letter or `_`, never another `$`
					if c == '$' && is_ident_start(c2) && c2 != '$' {
						h.ptr += 1
						scan_ident_run(h, '_')
						hl = TOKEN_VARIABLE
						break value_tok
					}
					// `@` is the current value; a `^` run names an enclosing scope
					if c == '@' || c == '^' {
						h.ptr += 1
						if c == '^' {
							for groq_byte(h, h.ptr) == '^' {
								h.ptr += 1
							}
						}
						hl = TOKEN_VARIABLE_SPECIAL
						break value_tok
					}
					if is_ident_start(c) && c != '$' {
						scan_ident_run(h, '_')
						rhs := h.ptr
						p := lex_skip_space_at(h, rhs)
						// the byte after the name and its blanks
						c3 = groq_byte(h, p)
						hl = TOKEN_PROPERTY
						if c3 == ':' && groq_byte(h, p + 1) == ':' {
							// `pt::text(`: the namespace keeps a pending `fn` capture
							hl = TOKEN_NAMESPACE
						} else if !member {
							g := keyword_value(h, &groq_words, lhs, rhs)
							// a word operator needs an operand before it
							if (g & 255) == TOKEN_KEYWORD_OPERATOR && !operand {
								g = NONE
							}
							if i32(g) >= 0 {
								hl = g & 255
								expect = g >> 8
							} else if expect != 0 {
								hl = TOKEN_FUNCTION_DEFINITION
								expect = 0
							} else if c3 == '(' {
								hl = TOKEN_FUNCTION
							}
						}
						emit(h, hl, lhs, rhs)
						// attributes and literals end an operand; keywords, namespaces,
						// and function names do not
						operand = hl == TOKEN_PROPERTY || hl == TOKEN_BOOLEAN || hl == TOKEN_CONSTANT_BUILTIN
						member = false
						continue
					}
					// a number, or `-` signing one where no operand precedes it
					if is_digit(c) || c == '-' && is_digit(c2) && !operand {
						if !is_digit(c) {
							h.ptr += 1
						}
						lex_scan_number(h)
						emit(h, TOKEN_NUMBER, lhs, h.ptr)
						operand = true
						member = false
						continue
					}
					if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
						h.ptr += 1
						// a closer ends an operand; an opener starts a new expression
						operand = in_set(c, {')', ']', '}'})
						expect = 0
						member = false
						emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
						continue
					}
					// `...` spreads or ends an exclusive range, `..` an inclusive one,
					// and `.` accesses an attribute
					if c == '.' {
						operand = false
						if c2 == '.' {
							h.ptr += (3 if c3 == '.' else 2)
							hl = TOKEN_OPERATOR
						} else {
							h.ptr += 1
							hl = TOKEN_PUNCTUATION_DELIMITER
							member = true
						}
						break emit_block
					}
					// `::`, `,`, `:`, and `;`
					if in_set(c, {',', ':', ';'}) {
						h.ptr += u32(c == ':' && c2 == ':') + 1
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						operand = false
						member = false
						continue
					}
					// `->` dereferences, and names an attribute when one follows
					if c == '-' && c2 == '>' {
						h.ptr += 2
						operand = false
						member = true
						hl = TOKEN_OPERATOR
						break emit_block
					}
					if c == '*' {
						if c2 != '*' && groq_star_is_everything(h, h.ptr + 1, operand, fresh_line) {
							h.ptr += 1
							hl = TOKEN_VARIABLE_SPECIAL
							break value_tok
						}
					}
					// `**`, `=>`, `==`, `!=`, `<=`, `>=`, `&&`, `||`, then the single
					// byte operators
					if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '|'}) {
						h.ptr += u32(c2 == '=' && in_set(c, {'!', '<', '=', '>'}) || c2 == '>' && c == '=' ||
							c == c2 && in_set(c, {'&', '*', '|'})) + 1
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						operand = false
						member = false
						continue
					}
					h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
					hl = TOKEN_NONE
					break emit_block
				}
				operand = true
				break tok
			}
			member = false
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.groq,
			Groq_Carry{operand = operand, member = member, expect = expect, line_start = line_start})
		h.stream_depth = false
	}
}
