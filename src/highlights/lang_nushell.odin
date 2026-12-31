// Ported from pierre/packages/highlights/src/langs/nushell.wat (Apache-2.0)
#+private
package highlights

// Each value is the word's token; the high byte says what follows: 1 a
// command, 2 a definition name, 3 a variable name.
nu_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 512, "def alias extern"},
	{TOKEN_KEYWORD_DECLARATION + 768, "let mut const"},
	{TOKEN_KEYWORD_CONTROL + 768, "for"},
	{TOKEN_KEYWORD_CONTROL, "if else match while loop break continue return try catch"},
	{TOKEN_KEYWORD_IMPORT + 256, "export export-env"},
	{TOKEN_KEYWORD_IMPORT, "use source source-env module overlay hide"},
	{TOKEN_KEYWORD_OPERATOR,
		"and or xor not in not-in has not-has like not-like mod bit-and bit-or bit-xor bit-shl " +
		"starts-with ends-with"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
nu_words_init :: proc "contextless" () {
	keyword_table_init(&nu_words)
}

// Scan a string body from `h.ptr`; [`seg`,`h.ptr`) is not yet emitted. The low
// byte of `kind` is the quote; only `"` has escapes, and kind 256 and up
// (`$"`, `$'`) opens an expression at `(`. Strings span lines. Returns 0
// past the closing quote, 1 at an expression's `(`, 2 at `h.end`.
nu_str_body :: proc(h: ^Lexer, kind, seg: u32) -> u32 {
	seg := seg
	q := kind & 255
	for {
		p := scan_find3(h, h.ptr, q, 92 if q == 34 else q, '(' if kind > 255 else q)
		emit(h, TOKEN_STRING, seg, p)
		h.ptr = p
		seg = p
		if p < h.end {
			c := byte_at(h, p)
			if c == '(' {
				return 1
			}
			h.ptr = p + 1
			if c == q {
				emit(h, TOKEN_STRING, p, h.ptr)
				return 0
			}
			h.ptr = lex_escape_end(h, p)
			emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
			seg = h.ptr
		} else {
			break
		}
	}
	return 2
}

// Saved when a chunk ends and loaded when the next one starts.
Nushell_Carry :: struct #packed {
	cmd: bool,
	expect, sig, params, bits, str: u32,
}

// Saved when the main loop stops inside a long line.
Nushell_Locals :: struct #packed {
	cmd, stream_root: bool,
	expect, sig, params, bits, str: u32,
}

// `cmd` is 1 where a command may start. `expect` is what the next word is:
// 2 a definition name, 3 a variable name, 4 a type, 5 the `[` of a
// signature, 6 a name that may take a `: type`. `sig` counts the brackets
// open in a signature, and `params` is 2 before the `|x|` of a closure and
// 1 inside it. `bits` holds two bits per open bracket: 0 for `(` and `{`,
// 3 for a list `[`, and 1 or 2 for the `(` of a `$"` or `$'` string, whose
// `)` resumes the string. `str` is the string kind to resume.
hl_nushell :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_NUSHELL)
	lhs, hl, kind: u32
	cmd: bool
	expect, sig, params, bits, str: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Nushell_Locals)^
		cmd = saved.cmd
		expect = saved.expect
		sig = saved.sig
		params = saved.params
		bits = saved.bits
		str = saved.str
		stream_root = saved.stream_root
	} else {
		cmd = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.nushell
			cmd = saved.cmd
			expect = saved.expect
			sig = saved.sig
			params = saved.params
			bits = saved.bits
			str = saved.str
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Nushell_Locals)^ = {cmd = cmd, expect = expect, sig = sig, params = params, bits = bits,
				str = str, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		v: u32
		string_block: {
			lhs = h.ptr
			kind = str
			if kind != 0 {
				if h.ptr >= h.end {
					break
				}
				str = 0
				break string_block
			}
			gap := h.ptr
			scan_whitespace(h)
			if lex_gap_has_break(h, gap, h.ptr) {
				cmd = (bits & 3) != 3
				if expect != 6 {
					expect = 0
				}
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			h.ptr = lhs + 1
			// `#` comments only at the start of a word
			v = byte_at(h, lhs - 1) if lhs > h.src_base else 32
			if c == '#' &&
				in_set(v,
					{'\t', '\n', '', '', '\r', ' ', '"', '\'', '(', ')', ',', ':', ';', '[', ']', '`', '{', '|', '}'}) {
				h.ptr = lhs
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			kind = c
			if c == '"' || c == '\'' {
				break string_block
			}
			if c == '`' {
				break string_block
			}
			emit_block: {
				p: u32
				if c == '$' {
					if c2 == '"' || c2 == '\'' {
						h.ptr = lhs + 2
						kind = c2 | 256
						break string_block
					}
					scan_ident_run(h, '_')
					p = h.ptr - lhs
					v = load32(h, lhs + 1)
					hl = TOKEN_VARIABLE
					if p == 3 && ((v & 0xffff) == pack32("in") || (v & 0xffff) == pack32("nu")) ||
						p == 4 && (v & 0xffffff) == pack32("env") {
						hl = TOKEN_VARIABLE_SPECIAL
					}
					emit(h, hl, lhs, h.ptr)
					// a cell path: `.name`, `.0`, each optional with `?`
					for {
						lhs = h.ptr
						if byte_in_range(h, lhs) != '.' {
							break
						}
						c = byte_in_range(h, lhs + 1)
						if !is_ident_continue(c) {
							break
						}
						h.ptr = lhs + 1
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						lhs = h.ptr
						scan_ident_run(h, '-')
						if byte_in_range(h, h.ptr) == '?' {
							h.ptr += 1
						}
						emit(h, TOKEN_PROPERTY, lhs, h.ptr)
					}
					cmd = false
					expect = 0
					continue
				}
				// raw strings `r#'...'#` with any number of `#`
				if c == 'r' && c2 == '#' {
					p = h.ptr
					for {
						p += 1
						if byte_in_range(h, p) != '#' {
							break
						}
					}
					if byte_in_range(h, p) == '\'' {
						kind = p - h.ptr
						h.ptr = p + 1
						for {
							h.ptr = lex_find_byte(h, h.ptr, '\'')
							if h.ptr >= h.end {
								break
							}
							h.ptr += 1
							p = 0
							for p < kind {
								if byte_in_range(h, h.ptr + p) != '#' {
									break
								}
								p += 1
							}
							if p < kind {
								continue
							}
							h.ptr += kind
							kind = 0
							break
						}
						emit(h, TOKEN_STRING, lhs, h.ptr)
						// the closer must fit the 32-byte delimiter region
						if kind != 0 && kind < 32 {
							store8(h, DELIMITER, 39)
							fill_bytes(h, DELIMITER + 1, '#', kind)
							stream_set_fixed(h, DELIMITER, kind + 1, TOKEN_STRING)
						}
						cmd = false
						expect = 0
						continue
					}
				}
				hl = TOKEN_PUNCTUATION_BRACKET
				if in_set(c, {'(', '[', '{'}) {
					cmd = c != '['
					v = u32(c == '[') * 3
					if c == '{' {
						params = u32(byte_in_range(h, lex_skip_space_at(h, h.ptr)) == '|') << 1
					}
					if c == '[' {
						if sig != 0 || expect == 5 {
							sig += 1
						}
					}
					bits = (bits << 2) | v
					expect = 0
					break emit_block
				}
				if in_set(c, {')', ']', '}'}) {
					v = bits & 3
					bits = bits >> 2
					cmd = false
					expect = 0
					if c == ')' && v - 1 <= 1 {
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						str = 290 if v == 1 else 295
						continue
					}
					if c == ']' && sig != 0 {
						sig -= 1
						if sig == 0 {
							expect = 6
						}
					}
					break emit_block
				}
				if c == '|' {
					cmd = true
					expect = 0
					if params != 0 {
						params -= 1
						cmd = params == 0
						break emit_block
					}
					hl = TOKEN_OPERATOR
					break emit_block
				}
				hl = TOKEN_PUNCTUATION_DELIMITER
				if c == ';' || c == ',' {
					cmd = c == ';'
					expect = 0
					break emit_block
				}
				if c == ':' {
					expect = u32(sig != 0 || expect == 6) << 2
					break emit_block
				}
				v = expect
				expect = 0
				// numbers with units, dates, and negative numbers
				if is_digit(c) || in_set(c, {'+', '-'}) && is_digit(c2) {
					lex_scan_number(h)
					if byte_in_range(h, h.ptr) == '-' && is_digit(byte_in_range(h, h.ptr + 1)) {
						for {
							h.ptr += 1
							c = byte_in_range(h, h.ptr)
							if !in_set(c, LETTERS | DIGITS | Byte_Set{'$', '+', '-', '.', ':', '_'}) {
								break
							}
						}
					}
					hl = TOKEN_NUMBER
					cmd = false
					break emit_block
				}
				// `->` names the output type of a signature
				if c == '-' && c2 == '>' {
					h.ptr = lhs + 2
					hl = TOKEN_OPERATOR
					expect = 4
					break emit_block
				}
				// `^git` runs an external command
				if c == '^' && is_name_start(c2) {
					scan_ident_run(h, '-')
					hl = TOKEN_FUNCTION
					cmd = false
					break emit_block
				}
				// operators, except a `-` that starts a flag and the start of a
				// path: `/usr`, `./x`, `../x`, `~/x`
				p = byte_in_range(h, lhs + 2)
				if in_set(c, {'!', '%', '&', '*', '+', '-', '.', '/', '<', '=', '>', '?', '^', '|', '~'}) && (c != '-' ||
					c2 != '-' && !is_name_start(c2)) && (c != '/' || !is_name_start(c2)) && (c != '.' && c != '~' ||
					c2 != '/' && (c2 != '.' || c != '.' || p != '/')) {
					for {
						c2 = byte_in_range(h, h.ptr)
						if c2 == '|' {
							break
						}
						if !in_set(c2, {'!', '%', '&', '*', '+', '-', '.', '/', '<', '=', '>', '?', '^', '|', '~'}) {
							break
						}
						h.ptr += 1
					}
					hl = TOKEN_OPERATOR
					// `let x = ls` runs a command
					cmd = c == '=' && h.ptr - lhs == 1
					break emit_block
				}
				// a bare word runs to a blank, quote, bracket, `|`, `,`, `:`, or `;`
				for {
					scan_ident_run(h, '-')
					c2 = byte_in_range(h, h.ptr)
					if h.ptr >= h.end {
						break
					}
					if in_set(c2,
						{'\t', '\n', '', '', '\r', ' ', '"', '\'', '(', ')', ',', ':', ';', '[', ']', '`', '{', '|', '}'}) {
						break
					}
					h.ptr += 1
				}
				hl = TOKEN_NONE
				classified: {
					if c == '-' {
						// flags come before the name a keyword awaits
						hl = TOKEN_VARIABLE_PARAMETER
						expect = v
						break classified
					}
					if v == 2 {
						hl = TOKEN_FUNCTION_DEFINITION
						expect = 5
						break classified
					}
					if v == 3 {
						hl = TOKEN_VARIABLE
						expect = 6
						break classified
					}
					if v == 4 {
						hl = TOKEN_TYPE
						break classified
					}
					if sig != 0 || params == 1 {
						hl = TOKEN_VARIABLE_PARAMETER
						break classified
					}
					p = keyword_value(h, &nu_words, lhs, h.ptr)
					if i32(p) >= 0 {
						hl = p & 255
						p = p >> 8
						cmd = p == 1
						expect = p if p >= 2 else 0
						break emit_block
					}
					// a record key
					if c2 == ':' {
						hl = TOKEN_PROPERTY
						break classified
					}
					// redirections: `o>`, `e>`, `out>`, `o+e>`
					if byte_at(h, h.ptr - 1) == '>' && (c == 'o' || c == 'e') {
						hl = TOKEN_OPERATOR
						cmd = false
						break emit_block
					}
					if cmd {
						hl = TOKEN_FUNCTION
					}
				}
				cmd = false
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		// a string of `kind` from `lhs`, or resumed at `h.ptr`
		if expect == 2 {
			expect = 5
		} else {
			expect = 0
		}
		cmd = false
		v = nu_str_body(h, kind, lhs)
		if v == 1 {
			lhs = h.ptr
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			bits = (bits << 2) | (1 if (kind & 255) == 34 else 2)
			cmd = true
		}
		if v == 2 {
			str = kind
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.nushell,
			Nushell_Carry{cmd = cmd, expect = expect, sig = sig, params = params, bits = bits, str = str})
		h.stream_depth = false
	}
}
