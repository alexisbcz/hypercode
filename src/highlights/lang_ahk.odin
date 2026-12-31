// Ported from pierre/packages/highlights/src/langs/ahk.wat (Apache-2.0)
#+private
package highlights

// Words are looked up lowercase. Bit 8: the statement goes on after the
// word (`else MsgBox`). Bit 9: the next word names a class. Bit 10: the
// next word may start a definition (`static Name() {`).
ahk_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL + 256, "else try finally"},
	{TOKEN_KEYWORD_CONTROL,
		"if while loop for in return break continue catch throw switch case default until goto " +
		"gosub exit exitapp as"},
	{TOKEN_KEYWORD_DECLARATION, "global local"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "static"},
	{TOKEN_KEYWORD_DECLARATION + 512, "class extends"},
	{TOKEN_KEYWORD_OPERATOR, "and or not is new"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_VARIABLE_SPECIAL, "this super"},
}}

@(init, private = "file")
ahk_words_init :: proc "contextless" () {
	keyword_table_init(&ahk_words)
}

// The end of the hotkey or hotstring label at `p`, past its `::`, or 0.
// A hotstring is `:options:abbreviation::`. A hotkey is modifiers, a key
// name or one character, an optional `& key` and ` Up`, then `::`.
ahk_hotkey_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	c: u32
	keys: bool
	if byte_at(h, p) == ':' {
		p = scan_find3(h, p + 1, ':', '\n', '\r')
		for {
			if byte_in_range(h, p) != ':' {
				return 0
			}
			p = scan_find3(h, p + 1, ':', '\n', '\r')
			if byte_in_range(h, p) != ':' {
				return 0
			}
			if byte_in_range(h, p + 1) == ':' {
				break
			}
		}
		return p + 2
	}
	for {
		c = byte_in_range(h, p)
		if !in_set(c, {'!', '#', '$', '*', '+', '<', '>', '^', '~'}) {
			break
		}
		p += 1
	}
	for {
		c = byte_in_range(h, p)
		if c <= ' ' {
			break
		}
		h.ptr = utf8_span_end(h, p + 1, h.end)
		if is_ident_continue(c) {
			scan_ident_run(h, '_')
		}
		p = lex_skip_space_at(h, h.ptr)
		c = byte_in_range(h, p)
		if c != '&' || keys {
			break
		}
		keys = true
		p = lex_skip_space_at(h, p + 1)
		p += u32(byte_in_range(h, p) == '~')
	}
	if (byte_in_range(h, p) | ' ') == 'u' {
		q := p + 1
		if (byte_in_range(h, q) | ' ') == 'p' {
			p = lex_skip_space_at(h, q + 1)
		}
	}
	return p + 2 if byte_in_range(h, p) == ':' && byte_in_range(h, p + 1) == ':' else 0
}

// A one-line string. The backtick escapes, and `""` is a v1 quote.
ahk_string :: proc(h: ^Lexer, q: u32) {
	seg := h.ptr
	h.ptr = seg + 1
	for {
		p := scan_find3(h, h.ptr, q, '`', '\n')
		h.ptr = p
		if p >= h.end {
			break
		}
		e := byte_at(h, p)
		if e == '\n' {
			h.ptr = p - u32(p > seg && byte_at(h, p - 1) == '\r')
			break
		}
		if e == q {
			h.ptr = p + 1
			if byte_in_range(h, h.ptr) != '"' {
				break
			}
			if q != 34 {
				break
			}
			e = p + 2
		} else {
			e = ahk_escape_end(h, p)
		}
		emit(h, TOKEN_STRING, seg, p)
		emit(h, TOKEN_STRING_ESCAPE, p, e)
		seg = e
		h.ptr = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
}

// The end of the backtick escape at `p`: one whole character, but never a
// line break.
ahk_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	c := byte_in_range(h, p + 1)
	if c == 0 || in_set(c, {'\n', '\r'}) {
		return p + 1
	}
	return utf8_span_end(h, p + 2, h.end)
}

// The end of a `%name%` deref at `p`, or `p` when there is none.
ahk_deref_end :: proc(h: ^Lexer, p: u32) -> u32 {
	h.ptr = p + 1
	scan_ident_run(h, '_')
	return h.ptr + 1 if h.ptr > p + 1 && byte_in_range(h, h.ptr) == '%' else p
}

// Saved when a chunk ends and loaded when the next one starts.
Ahk_Carry :: struct #packed {
	mid, pos, args, no_key, section, member: bool,
	expect: u32,
}

// Saved when the main loop stops inside a long line.
Ahk_Locals :: struct #packed {
	mid, pos, args, no_key, section, member, stream_root: bool,
	expect: u32,
}

// `mid` is 0 for the first token of a line and `pos` 0 at a statement start.
// `args` is set in the text arguments of a v1 command (`MsgBox, text`), and
// `section` inside a `(` ... `)` continuation section. `expect` is 1 when
// the next word names a class, `member` 1 after a `.`.
hl_ahk :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_AHK)
	mid, pos, args, no_key, section: bool
	expect: u32
	member, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Ahk_Locals)^
		mid = saved.mid
		pos = saved.pos
		args = saved.args
		no_key = saved.no_key
		section = saved.section
		expect = saved.expect
		member = saved.member
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.ahk
			mid = saved.mid
			pos = saved.pos
			args = saved.args
			no_key = saved.no_key
			section = saved.section
			expect = saved.expect
			member = saved.member
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Ahk_Locals)^ = {mid = mid, pos = pos, args = args, no_key = no_key, section = section,
				expect = expect, member = member, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			mid = false
			pos = false
			no_key = false
			args = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		first := !mid
		mid = true
		if section && first {
			if c == ')' {
				section = false
				pos = true
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			} else {
				lex_line_comment(h, 0, TOKEN_STRING)
			}
			continue
		}
		if c == ';' && (first || is_space(byte_at(h, lhs - 1))) {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		p: u32
		v: u32
		if first {
			if c == '/' && c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			p = ahk_hotkey_end(h, lhs)
			h.ptr = lhs
			if p != 0 {
				p -= 2
				h.ptr = p + 2
				if c == ':' {
					emit(h, TOKEN_STRING_SPECIAL, lhs, p)
					emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
					lhs = h.ptr
					scan_to_line_end(h)
					emit(h, TOKEN_STRING, lhs, h.ptr)
				} else {
					emit(h, TOKEN_FUNCTION_DEFINITION, lhs, p)
					emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
					pos = false
				}
				continue
			}
			// `(` without `)` on its line opens a continuation section
			if c == '(' {
				p = scan_find3(h, lhs, ')', '\n', '\r')
				if byte_in_range(h, p) != ')' {
					section = true
					h.ptr = lhs + 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					lex_line_comment(h, 0, TOKEN_ATTRIBUTE)
					continue
				}
			}
			if c == '#' && is_name_start(c2) {
				h.ptr = lhs + 1
				scan_ident_run(h, '_')
				emit(h, TOKEN_PREPROC, lhs, h.ptr)
				// `#If` and `#HotIf` take an expression, other directives text
				v = load32(h, lhs + 1) | 0x20202020
				args = (v & 0xffff) != pack32("if") && v != pack32("hoti")
				pos = true
				continue
			}
		}
		if c == '%' {
			h.ptr = ahk_deref_end(h, lhs)
			if h.ptr > lhs {
				emit(h, TOKEN_VARIABLE, lhs, h.ptr)
				continue
			}
			h.ptr = lhs + 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			// `% expr` forces an expression
			if is_space(c2) {
				args = false
			}
			continue
		}
		if c == '`' {
			h.ptr = ahk_escape_end(h, lhs)
			emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
			continue
		}
		if c == '{' {
			// a key name like `{Enter}` in command text
			if args && !no_key {
				h.ptr = scan_find3(h, lhs, '}', '\n', '\r')
				if byte_in_range(h, h.ptr) == '}' {
					h.ptr += 1
					emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
					continue
				}
				no_key = true
			}
		}
		if c == ',' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if args {
			h.ptr = lhs + 1
			for {
				c = byte_in_range(h, h.ptr)
				if in_set(c, {'\x00', '\n', '\r', '%', ',', ';', '`', '{'}) {
					break
				}
				h.ptr += 1
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		hl := u32(pos)
		pos = true
		if c == '"' || c == '\'' {
			ahk_string(h, c)
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_name_start(c) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			c = byte_in_range(h, h.ptr)
			v = lex_lower_copy(h, lhs, h.ptr, LOWER_SCRATCH)
			v = NONE if member else keyword_value(h, &ahk_words, LOWER_SCRATCH, LOWER_SCRATCH + v)
			c2 = byte_in_range(h, h.ptr + 1)
			kind: {
				if expect != 0 {
					expect = 0
					hl = TOKEN_TYPE
					break kind
				}
				if i32(v) >= 0 {
					if (v & 256) != 0 {
						pos = false
					}
					expect = v >> 9
					if expect > 1 {
						expect = 0
						mid = false
					}
					hl = v & 255
					break kind
				}
				if c == '(' {
					hl = TOKEN_FUNCTION
					if !first {
						break kind
					}
					// `Name(params) {` or `Name(params) =>` defines a function
					p = h.ptr
					v = 0
					for {
						c = byte_in_range(h, p)
						if c == 0 || in_set(c, {'\n', '\r'}) {
							break kind
						}
						p += 1
						v += (u32(c == '(') - u32(c == ')'))
						if v == 0 {
							break
						}
					}
					p = lex_skip_space_at(h, p)
					c = byte_in_range(h, p)
					if c == '{' || c == '=' && byte_in_range(h, p + 1) == '>' {
						hl = TOKEN_FUNCTION_DEFINITION
					}
					break kind
				}
				if member {
					hl = TOKEN_PROPERTY
					break kind
				}
				if (byte_at(h, lhs) | ' ') == 'a' && byte_at(h, lhs + 1) == '_' {
					hl = TOKEN_VARIABLE_SPECIAL
					break kind
				}
				// `name:` alone is a label
				if first && c == ':' && !in_set(c2, {':', '='}) {
					h.ptr += 1
					pos = false
					hl = TOKEN_LABEL
					break kind
				}
				if hl != 0 {
					hl = TOKEN_NONE
					break kind
				}
				// a command starts a statement, unless an assignment or
				// expression follows the word
				p = lex_skip_space_at(h, h.ptr)
				c2 = byte_in_range(h, p)
				hl = TOKEN_FUNCTION
				if in_set(c2, {'!', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) || c == '.' ||
					c == '[' {
					hl = TOKEN_NONE
				}
				if c2 == ',' || c2 == '{' && p > h.ptr {
					args = true
					if c2 == '{' {
						c = byte_in_range(h, lex_skip_space_at(h, p + 1))
						if c == 0 || in_set(c, {'\n', '\r'}) {
							args = false
							hl = TOKEN_PROPERTY
						}
					}
				}
			}
			member = false
			emit(h, hl, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_NONE
		member = false
		if c == '.' {
			hl = TOKEN_PUNCTUATION_DELIMITER
			member = is_name_start(c2)
			if c2 == '=' {
				hl = TOKEN_OPERATOR
				h.ptr = lhs + 2
			}
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == '{' || c == '}' {
				pos = false
			}
		}
		if in_set(c, {'!', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				h.ptr += 1
			}
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.ahk,
			Ahk_Carry{mid = mid, pos = pos, args = args, no_key = no_key, section = section, expect = expect, member = member})
		h.stream_depth = false
	}
}
