// Ported from pierre/packages/highlights/src/langs/dream-maker.wat (Apache-2.0)
#+private
package highlights

// Each value is the word's token; the high byte is the path state it
// starts (see `hl_dream_maker`): 2 `proc`/`verb`, 3 `var`, 4 the types
// after `as`.
dm_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 768, "var"},
	{TOKEN_KEYWORD_DECLARATION + 512, "proc verb"},
	{TOKEN_KEYWORD, "global static const tmp set new del"},
	{TOKEN_KEYWORD_CONTROL, "if else for while do switch break continue goto return spawn try catch throw"},
	{TOKEN_KEYWORD_OPERATOR, "in to step"},
	{TOKEN_KEYWORD_OPERATOR + 1024, "as"},
	{TOKEN_VARIABLE_SPECIAL, "src usr world args"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
dm_words_init :: proc "contextless" () {
	keyword_table_init(&dm_words)
}

// Scan a text body from `h.ptr`; [`seg`,`h.ptr`) is not yet emitted. `kind` is
// `"` for a string, which ends at a raw line break, or `{` for a `{"..."}`
// document. A `\` escapes one byte or names a text macro (`\the`,
// `\red`); `\n` is two bytes. Returns 0 past the closer, 1 at the `[` of
// an embedded expression, 2 at a line break or `h.end`.
dm_str_body :: proc(h: ^Lexer, kind, seg: u32) -> u32 {
	seg := seg
	for {
		p := scan_find3(h, h.ptr, '"', '\\', '[')
		if kind == 34 {
			p = scan_find_special(h, h.ptr, p, '\n', false, true)
		}
		emit(h, TOKEN_STRING, seg, p)
		h.ptr = p
		seg = p
		if p < h.end {
			c := byte_at(h, p)
			if c == '[' {
				return 1
			}
			if c == '"' {
				h.ptr = p + 1
				if kind == '{' {
					if byte_in_range(h, h.ptr) != '}' {
						continue
					}
					h.ptr += 1
				}
				emit(h, TOKEN_STRING, p, h.ptr)
				return 0
			}
			if c == '\\' {
				h.ptr = p + 1
				c = byte_in_range(h, h.ptr)
				if c != 'n' && is_letter(c) {
					for {
						h.ptr += 1
						c = byte_in_range(h, h.ptr)
						if !is_letter(c) {
							break
						}
					}
				} else {
					h.ptr = lex_escape_end(h, p)
				}
				emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
				seg = h.ptr
				continue
			}
		}
		break
	}
	return 2
}

// Saved when a chunk ends and loaded when the next one starts.
Dream_Maker_Carry :: struct #packed {
	str, fld, path, params, head, operand: u32,
}

// Saved when the main loop stops inside a long line.
Dream_Maker_Locals :: struct #packed {
	str, fld, path, params, head, operand: u32,
	stream_root: bool,
}

// `str` is the kind of a text body to resume: a document open at the
// chunk end, a string continued by `\` at a line break, or the body whose
// `[ ]` expression just closed. `fld` holds 10 bits per open `[` expression,
// innermost lowest: 1 in a `"` body or 2 in a `{"` one, plus 4 per nested
// `[`; a fourth level drops the outermost. `path` is
// 1 in a type path, 6 in one that starts its line, 2 after its `proc` or
// `verb`, 3 after its `var`, 4 in the types after `as`, and 5 after a proc name whose
// parameters follow. `params` counts
// the parentheses open in a parameter list. `head` is 1 before the first
// token of a line. `operand` is 1 where a value may start, so `/` opens a
// path there, and 2 after a member `.` or `:`.
hl_dream_maker :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_DREAM_MAKER)
	c, lhs, hl, str, fld, path, params, head: u32
	operand: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Dream_Maker_Locals)^
		str = saved.str
		fld = saved.fld
		path = saved.path
		params = saved.params
		head = saved.head
		operand = saved.operand
		stream_root = saved.stream_root
	} else {
		head = 1
		operand = 1
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.dream_maker
			str = saved.str
			fld = saved.fld
			path = saved.path
			params = saved.params
			head = saved.head
			operand = saved.operand
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Dream_Maker_Locals)^ = {str = str, fld = fld, path = path, params = params, head = head,
				operand = operand, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		v: u32
		kind: u32
		string_block: {
			lhs = h.ptr
			c = str
			if c != 0 {
				if h.ptr >= h.end {
					break
				}
				str = 0
				break string_block
			}
			gap := h.ptr
			scan_whitespace(h)
			if lex_gap_has_break(h, gap, h.ptr) {
				head = 1
				operand = 1
				path = 0
				if (fld & 3) == 1 {
					fld = 0
				}
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c = byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			h.ptr = lhs + 1
			v = head
			head = 0
			prev := path
			path = 0
			value: {
				emit_block: {
					if c == '/' {
						if c2 == '/' {
							h.ptr = lhs
							lex_line_comment(h, 2,
								TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '/' else TOKEN_COMMENT)
							head = v
							path = prev
							continue
						}
						if c2 == '*' {
							h.ptr = lhs
							lex_nested_block_comment(h, pack32("/*"), pack32("*/"),
								TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '*' else TOKEN_COMMENT)
							head = v
							path = prev
							continue
						}
						// a path: `/obj/item` where a value may start, or the next segment
						hl = TOKEN_PUNCTUATION_DELIMITER
						if ((operand | u32(prev != 0)) & u32(is_name_start(c2))) != 0 {
							path = prev if prev != 0 else (6 if v != 0 else 1)
							break emit_block
						}
					}
					// `.` and `:` start a relative path or name a member
					if (c == '.' || c == ':') && is_name_start(c2) {
						path = u32(operand == 1 && c == '.')
						operand = 2 - path
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						continue
					}
					p: u32
					// preprocessor lines; a macro's name is part of the directive
					if c == '#' && lex_line_byte_before(h, lhs) == 0 {
						scan_ident_run(h, '_')
						p = h.ptr - lhs
						hl = load32(h, lhs + 1)
						if p == 7 && (hl == pack32("defi") || hl == pack32("ifnd")) ||
							p == 6 && (hl == pack32("unde") || hl == pack32("ifde")) {
							h.ptr = lex_skip_space_at(h, h.ptr)
							scan_ident_run(h, '_')
						}
						hl = TOKEN_PREPROC
						break emit_block
					}
					if c == '"' {
						break string_block
					}
					if c == '{' && c2 == '"' {
						h.ptr = lhs + 2
						break string_block
					}
					if c == '\'' {
						h.ptr = lhs
						lex_string(h, '\'', false, TOKEN_STRING_SPECIAL)
						operand = 0
						continue
					}
					if is_digit(c) || c == '.' && is_digit(c2) {
						h.ptr = lhs
						lex_scan_number(h)
						hl = TOKEN_NUMBER
						break value
					}
					if is_name_start(c) {
						scan_ident_run(h, '_')
						p = lex_skip_space_at(h, h.ptr)
						c2 = byte_in_range(h, p)
						hl = keyword_value(h, &dm_words, lhs, h.ptr)
						// a name followed by `/name` is a path segment
						c = byte_in_range(h, h.ptr + 1)
						kind = u32(byte_in_range(h, h.ptr) == '/' && is_name_start(c))
						if ((kind & u32(prev == 0)) & ((v | params) | u32(i32(hl) >= 512))) != 0 {
							prev = 6 if v != 0 else 1
						}
						word: {
							if prev == 4 {
								path = 4
								hl = TOKEN_TYPE
								break word
							}
							if prev != 0 {
								path = prev
								if i32(hl) >= 512 {
									path = hl >> 8
									hl &= 255
									break word
								}
								if prev == 3 && hl == TOKEN_KEYWORD {
									break word
								}
								// a proc follows `proc/`, or ends a path that starts its line: `/mob/Login()`
								if prev == 2 || prev == 6 && kind == 0 && c2 == '(' {
									hl = TOKEN_FUNCTION_DEFINITION
									path = u32(c2 == '(') * 5
									break word
								}
								hl = TOKEN_TYPE
								if kind != 0 {
									break word
								}
								path = 0
								if prev == 3 {
									hl = TOKEN_VARIABLE
								}
								if params != 0 {
									hl = TOKEN_VARIABLE_PARAMETER
								}
								break word
							}
							if i32(hl) >= 0 {
								path = hl >> 8
								hl &= 255
								// `src`, `usr`, `world`, and `null` are values
								if hl == TOKEN_VARIABLE_SPECIAL || hl == TOKEN_CONSTANT_BUILTIN {
									break word
								}
								break emit_block
							}
							if operand == 2 {
								hl = TOKEN_FUNCTION_METHOD if c2 == '(' else TOKEN_PROPERTY
								break word
							}
							hl = TOKEN_FUNCTION
							if c2 == '(' {
								break word
							}
							hl = TOKEN_CONSTANT
							if lex_is_const_case(h, lhs, h.ptr) {
								break word
							}
							hl = TOKEN_VARIABLE
							// a parameter name before `,`, `)`, `=`, or `as`
							if params == 0 {
								break word
							}
							if !in_set(c2, {')', ',', '='}) && (c2 != 'a' || byte_in_range(h, p + 1) != 's') {
								break word
							}
							hl = TOKEN_VARIABLE_PARAMETER
						}
						break value
					}
					hl = TOKEN_PUNCTUATION_BRACKET
					if c == '(' {
						if params != 0 || prev == 5 {
							params += 1
						}
						break emit_block
					}
					if c == ')' {
						if params != 0 {
							params -= 1
						}
						break value
					}
					if c == '[' {
						if fld != 0 {
							fld += 4
						}
						break emit_block
					}
					if c == ']' {
						// the `]` of an embedded expression returns to its text
						if (fld & 0x3ff) - 1 < 2 {
							emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
							str = '{' if (fld & 2) != 0 else 34
							fld = fld >> 10
							continue
						}
						if fld != 0 {
							fld -= 4
						}
						break value
					}
					if c == '{' || c == '}' {
						break emit_block
					}
					hl = TOKEN_PUNCTUATION_DELIMITER
					if c == ',' || c == ';' {
						break emit_block
					}
					hl = TOKEN_OPERATOR
					// `|` keeps the types after `as`
					if c == '|' {
						path = u32(prev == 4) << 2
					}
				}
				// a token after which a value may start
				operand = 1
				emit(h, hl, lhs, h.ptr)
				continue
			}
			// a value token
			operand = 0
			emit(h, hl, lhs, h.ptr)
			continue
		}
		// a text body: `"` or `{"` from `lhs`, or resumed at `h.ptr`
		kind = '{' if c == '{' else 34
		v = dm_str_body(h, kind, lhs)
		operand = 0
		if v == 1 {
			lhs = h.ptr
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			fld = (fld << 10) | (u32(kind == '{') + 1)
			operand = 1
		}
		if v == 2 && h.ptr >= h.end {
			str = kind
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.dream_maker,
			Dream_Maker_Carry{str = str, fld = fld, path = path, params = params, head = head, operand = operand})
		h.stream_depth = false
	}
}
