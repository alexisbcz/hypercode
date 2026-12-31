// Ported from pierre/packages/highlights/src/langs/kdl.wat (Apache-2.0)
#+private
package highlights

// Advance `h.ptr` over identifier bytes: any byte but blanks, controls, and
// `\/(){};[]="`. Numbers and `#` keywords use the same run.
kdl_ident_end :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '-')
		c := byte_in_range(h, h.ptr)
		if c <= ' ' {
			break
		}
		if in_set(c, {'"', '(', ')', '/', ';', '=', '[', '\\', ']', '{', '}'}) {
			break
		}
		h.ptr += 1
	}
}

// The number of `#` at `p` when a `"` follows them, or -1.
kdl_raw_hashes :: proc(h: ^Lexer, p: u32) -> u32 {
	q := p
	for byte_in_range(h, q) == '#' {
		q += 1
	}
	return q - p if byte_in_range(h, q) == '"' else NONE
}

// boolean for `true` and `false`, constant.builtin for `null`, else none
kdl_literal :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	w := load32(h, lhs)
	if rhs - lhs == 4 {
		if w == pack32("true") {
			return TOKEN_BOOLEAN
		}
		if w == pack32("null") {
			return TOKEN_CONSTANT_BUILTIN
		}
	}
	return TOKEN_BOOLEAN if rhs - lhs == 5 && w == pack32("fals") && byte_at(h, lhs + 4) == 'e' else TOKEN_NONE
}

// Scan a string body from `h.ptr` to its closing `"`, or `"""` if `triple`,
// across lines. Escapes are string.escape in a string, else part of `hl`.
// Returns 1 after the closing quote, 0 at `h.end`.
kdl_string_body :: proc(h: ^Lexer, triple: bool, hl: u32) -> bool {
	seg := h.ptr
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) == '"' {
			h.ptr += 1
			if triple {
				if byte_in_range(h, h.ptr) != '"' || byte_in_range(h, h.ptr + 1) != '"' {
					continue
				}
				h.ptr += 2
			}
			emit(h, hl, seg, h.ptr)
			return true
		}
		emit(h, hl, seg, h.ptr)
		e := groq_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE if hl == TOKEN_STRING else hl, h.ptr, e)
		h.ptr = e
		seg = e
	}
	emit(h, hl, seg, h.ptr)
	return false
}

// Saved when a chunk ends and loaded when the next one starts.
Kdl_Carry :: struct #packed {
	args, open, mute: u32,
	paren, join: bool,
}

// Saved when the main loop stops inside a long line.
Kdl_Locals :: struct #packed {
	args, open, mute: u32,
	paren, join, stream_root: bool,
}

// KDL v2 and v1 documents.
// `args`: 0 at a node name, 1 after it. `paren`: inside a `(type)`.
// `join`: a `\` continues the node on the next line.
// `open`: an unclosed string, 1 `"`, 2 `"""`, or 3 + n raw with n `#`.
// `mute`: what a `/-` comments out, 1 the next argument or property, 2 the
// node, 3 a children block, plus 4 per `{` open inside it.
// `after`: 1 when the token is a name or value, 2 when it ends `mute`.
hl_kdl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_KDL)
	lhs, hl, args: u32
	paren, join: bool
	open, mute: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Kdl_Locals)^
		args = saved.args
		paren = saved.paren
		join = saved.join
		open = saved.open
		mute = saved.mute
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.kdl
			args = saved.args
			paren = saved.paren
			join = saved.join
			open = saved.open
			mute = saved.mute
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Kdl_Locals)^ = {args = args, paren = paren, join = join, open = open, mute = mute,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		after: u32 = 0
		emit_block: {
			c: u32
			body: {
				lhs = h.ptr
				if open != 0 {
					break body
				}
				gap := h.ptr
				scan_whitespace(h)
				p: u32
				if lex_gap_has_break(h, gap, h.ptr) {
					c = 1
					// `\` joins one line break, so a blank line after it ends the node
					if join {
						p = lex_find_either(h, gap, '\n', '\r')
						p += u32(byte_at(h, p) == '\r' && byte_in_range(h, p + 1) == '\n') + 1
						c = u32(lex_gap_has_break(h, p, h.ptr))
						join = false
					}
					if c != 0 {
						if (u32(mute == 2) & args) != 0 {
							mute = 0
						}
						args = 0
						paren = false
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
				hl = TOKEN_PUNCTUATION_BRACKET
				if c == '/' {
					if c2 == '-' {
						if mute == 0 {
							mute = 2 - args
						}
						hl = TOKEN_COMMENT
						h.ptr = lhs + 2
						break emit_block
					}
					hl = TOKEN_NONE
					if c2 != '/' && c2 != '*' {
						break emit_block
					}
					h.ptr = lhs
					if c2 == '/' {
						lex_line_comment(h, 2, TOKEN_COMMENT)
					} else {
						lex_nested_block_comment(h, pack32("/*"), pack32("*/"), TOKEN_COMMENT)
					}
					continue
				}
				if c == '"' {
					open = 1
					if c2 == '"' && byte_in_range(h, lhs + 2) == '"' {
						open = 2
						h.ptr = lhs + 3
					}
					break body
				}
				// raw strings: v2 `#"…"#`, v1 `r"…"` and `r#"…"#`
				if c == '#' || c == 'r' && (c2 == '#' || c2 == '"') {
					p = lhs + u32(c == 'r')
					c2 = kdl_raw_hashes(h, p)
					if i32(c2) >= 0 {
						open = c2 + 3
						h.ptr = p + c2 + 1
						break body
					}
				}
				if c == '#' {
					kdl_ident_end(h)
					hl = TOKEN_BOOLEAN if kdl_literal(h, lhs + 1, h.ptr) == TOKEN_BOOLEAN else TOKEN_CONSTANT_BUILTIN
					after = 1
					break emit_block
				}
				if in_set(c, {'(', ')'}) {
					paren = c == '('
					break emit_block
				}
				if c == '{' {
					args = 0
					paren = false
					if mute != 0 {
						mute = 7 if mute == 1 else mute + 4
					}
					break emit_block
				}
				if c == '}' {
					args = 1
					paren = false
					// a `}` that closes the parent ends a muted node or argument
					if mute - 1 <= 1 {
						mute = 0
					}
					if mute >= 4 {
						mute -= 4
						after = u32(mute == 3) << 1
					}
					break emit_block
				}
				if c == ';' {
					args = 0
					paren = false
					hl = TOKEN_PUNCTUATION_DELIMITER
					after = u32(mute == 2) << 1
					break emit_block
				}
				if c == '=' {
					hl = TOKEN_OPERATOR
					break emit_block
				}
				if c == '\\' {
					join = true
					hl = TOKEN_PUNCTUATION_SPECIAL
					break emit_block
				}
				h.ptr = lhs
				kdl_ident_end(h)
				hl = TOKEN_NONE
				// a stray `[`, `]`, or control byte
				if h.ptr == lhs {
					h.ptr = lhs + 1
					break emit_block
				}
				after = 1
				hl = TOKEN_NUMBER
				if is_digit(c) || in_set(c, {'+', '-'}) && is_digit(c2) {
					break emit_block
				}
				hl = TOKEN_TYPE
				if paren {
					break emit_block
				}
				hl = TOKEN_TAG
				if args == 0 {
					break emit_block
				}
				hl = TOKEN_ATTRIBUTE
				if byte_in_range(h, lex_skip_space_at(h, h.ptr)) == '=' {
					break emit_block
				}
				// v1 keywords; v2 spells them `#true`, `#false`, `#null`
				hl = kdl_literal(h, lhs, h.ptr)
				if hl == 0 {
					hl = TOKEN_STRING
				}
				break emit_block
			}
			// a string from its opener at `lhs`, or from `h.ptr` when resuming
			hl = TOKEN_COMMENT if mute != 0 else (TOKEN_TYPE if paren else (TOKEN_STRING if args != 0 else TOKEN_TAG))
			if open < 3 {
				emit(h, hl, lhs, h.ptr)
				c = u32(kdl_string_body(h, open == 2, hl))
				lhs = h.ptr
			} else {
				c = u32(rust_raw_body(h, open - 3))
			}
			if c == 0 {
				emit(h, hl, lhs, h.ptr)
				break
			}
			open = 0
			after = 1
		}
		emit(h, TOKEN_COMMENT if mute != 0 else hl, lhs, h.ptr)
		if after == 2 {
			mute = 0
		}
		// a name or value ends a muted argument unless `=` follows it
		if after == 1 && !paren {
			args = 1
			if mute == 1 && byte_in_range(h, lex_skip_space_at(h, h.ptr)) != '=' {
				mute = 0
			}
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.kdl,
			Kdl_Carry{args = args, paren = paren, join = join, open = open, mute = mute})
		h.stream_depth = false
	}
}
