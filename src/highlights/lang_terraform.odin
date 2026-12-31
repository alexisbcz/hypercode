// Ported from pierre/packages/highlights/src/langs/terraform.wat (Apache-2.0)
#+private
package highlights

// group order is the dispatch order in `hl_terraform`'s identifier branch
tf_words := Keyword_Table{groups = {
	// 1: template and for-expression keywords
	{0, "if in for else endif endfor"},
	// 2: booleans
	{0, "true false"},
	// 3: built-in constant
	{0, "null"},
	// 4: type constructors
	{0, "any map set bool list tuple number object string optional"},
	// 5: the roots of the built-in references, `var.x` and friends
	{0, "var data each path self count local module terraform"},
}}

@(init, private = "file")
tf_words_init :: proc "contextless" () {
	keyword_table_init(&tf_words)
}

// Scan a quoted template body from `h.ptr` with the string's bytes since
// `seg` still unemitted. Returns 1 past the closing quote, 2 past a `${`
// or `%{` that opens an interpolation or directive - emitted as
// punctuation.special, the caller lexes the expression - 3 when an
// escaped line break ends exactly at `h.end`, and 0 at `h.end` or at a raw line
// break. `$${` and `%%{` are literal. `nested` is nonzero inside an
// interpolation, where a nested string keeps its markers plain so one
// brace depth suffices.
tf_string_body :: proc(h: ^Lexer, nested, seg: u32) -> u32 {
	seg := seg
	status: u32
	stop := h.ptr
	mark := h.ptr
	for {
		// the next quote, backslash, or line break and the next `$` or `%`
		// before it are each found with one SIMD hop and rescanned only
		// once `h.ptr` passes them
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, '"', true, true)
			mark = 0
		}
		c: u32
		// the `$`/`%` search stops at `stop`, so each byte is scanned once
		if h.ptr > mark {
			c = h.end
			h.end = stop
			mark = lex_find_either(h, h.ptr, '$', '%')
			h.end = c
		}
		h.ptr = mark if mark < stop else stop
		if h.ptr >= h.end {
			break
		}
		c = byte_at(h, h.ptr)
		if c == '"' {
			h.ptr += 1
			status = 1
			break
		}
		if is_newline(c) {
			break
		}
		if c == '\\' {
			if string_escape_at(h, seg) {
				status = 3
			}
			seg = h.ptr
			continue
		}
		// `$` or `%`: doubled before a brace it is literal, otherwise a
		// brace opens an interpolation
		if byte_in_range(h, h.ptr + 1) == c && byte_in_range(h, h.ptr + 2) == '{' {
			h.ptr += 3
			continue
		}
		if byte_in_range(h, h.ptr + 1) == '{' && nested == 0 {
			emit(h, TOKEN_STRING, seg, h.ptr)
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr - 2, h.ptr)
			return 2
		}
		h.ptr += 1
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status
}

// Returns 4 when a pending opener's line has more than blanks, 0 past the
// delimiter, 1 past a `${` or `%{` (the caller lexes it), and at `h.end` 2 at
// a line start or 3 inside a line. Kept out of `hl_terraform` for its speed.
tf_heredoc :: proc(h: ^Lexer, hd_len, delim: u32) -> u32 {
	hd_len := hd_len
	p, c: u32
	if (hd_len & 2) == 0 {
		p = lex_skip_space_at(h, h.ptr)
		c = byte_in_range(h, p)
		if !is_newline(c) {
			return 4
		}
		p += 1
		if c == '\r' && byte_in_range(h, p) == '\n' {
			p += 1
		}
		emit_gap(h, h.ptr, p)
		h.ptr = p
		hd_len |= 2
	}
	lhs := h.ptr
	for h.ptr < h.end {
		rhs: u32
		if (hd_len & 4) == 0 {
			p = h.ptr
			if (hd_len & 1) != 0 {
				p = lex_skip_space_at(h, p)
			}
			rhs = p + (hd_len >> 3)
			if rhs <= h.end {
				q := delim
				for p < rhs {
					if byte_at(h, p) != byte_at(h, q) {
						break
					}
					p += 1
					q += 1
				}
				if p == rhs && line_delimiter_ends(h, rhs, 0) {
					h.ptr = rhs
					emit(h, TOKEN_STRING, lhs, h.ptr)
					return 0
				}
			}
			hd_len |= 4
		}
		p = h.ptr
		scan_to_line_end(h)
		rhs = h.ptr
		h.ptr = p
		for {
			e := h.end
			h.end = rhs
			h.ptr = lex_find_either(h, h.ptr, '$', '%')
			h.end = e
			if h.ptr >= rhs {
				break
			}
			c = byte_at(h, h.ptr)
			c2 := byte_in_range(h, h.ptr + 1)
			if c2 == c && byte_in_range(h, h.ptr + 2) == '{' {
				h.ptr += 3
				continue
			}
			if c2 == '{' {
				emit(h, TOKEN_STRING, lhs, h.ptr)
				h.ptr += 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr - 2, h.ptr)
				return 1
			}
			h.ptr += 1
		}
		h.ptr = rhs
		if h.ptr >= h.end {
			break
		}
		c = byte_at(h, h.ptr)
		h.ptr += 1
		if c == '\r' && byte_in_range(h, h.ptr) == '\n' {
			h.ptr += 1
		}
		hd_len &= ~u32(4)
	}
	emit(h, TOKEN_STRING, lhs, h.ptr)
	return ((hd_len >> 2) & 1) + 2
}

tf_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Terraform_Carry :: struct #packed {
	member, line_head: bool,
	seg, interp, hd_len, hd_delim: u32,
}

// Saved when the main loop stops inside a long line.
Terraform_Locals :: struct #packed {
	member, line_head, stream_root: bool,
	seg, interp, hd_len, hd_delim: u32,
}

// `seg` is nonzero while a quoted template body is open: the start of its
// bytes not yet emitted, or 1 across a chunk boundary, where the body
// resumes at the chunk start. `interp` counts braces inside a `${` or
// `%{`. A heredoc opener leaves `hd_len` (the delimiter length times 8, plus
// 1 for `<<-`, 2 in the body, 4 past a body line start) and `hd_delim`, in
// `DELIMITER` so the body can span chunks.
// `line_head` is 1 until the first token of a line: a name there is a block
// type unless `=` follows. `member` is 1 after `.`. All are checkpointed.
hl_terraform :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TERRAFORM)
	lhs, hl: u32
	member, line_head: bool
	seg, interp, hd_len, hd_delim: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Terraform_Locals)^
		member = saved.member
		line_head = saved.line_head
		seg = saved.seg
		interp = saved.interp
		hd_len = saved.hd_len
		hd_delim = saved.hd_delim
		stream_root = saved.stream_root
	} else {
		line_head = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.terraform
			member = saved.member
			line_head = saved.line_head
			seg = saved.seg
			interp = saved.interp
			hd_len = saved.hd_len
			hd_delim = saved.hd_delim
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Terraform_Locals)^ = {member = member, line_head = line_head, seg = seg, interp = interp,
				hd_len = hd_len, hd_delim = hd_delim, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails: `tok` ends a member access, then `emit` emits
		// [`lhs`,`h.ptr`) as `hl`
		emit_block: {
			tok: {
				gap := h.ptr
				status: u32
				if hd_len != 0 {
					// a quote left open on the opener's line ends at its break first
					if (seg | interp) == 0 {
						status = tf_heredoc(h, hd_len, hd_delim)
						if status != 4 {
							if status == 0 {
								hd_len = 0
								continue
							}
							hd_len = ((hd_len & ~u32(4)) | 2) | ((status & 1) << 2)
							if status == 1 {
								interp = 1
								continue
							}
							break
						}
					}
				}
				// an open quoted template
				if seg != 0 {
					if h.ptr >= h.end {
						seg = 1
						break
					}
					if seg == 1 {
						seg = h.ptr
					}
					status = tf_string_body(h, interp, seg)
					if status == 2 {
						interp = 1
					}
					// closed, opened an interpolation, or cut by a raw line break;
					// only an escaped line break at `h.end` keeps the body open for the
					// next chunk
					seg = h.ptr if status == 3 else 0
					continue
				}
				scan_whitespace(h)
				if lex_gap_has_break(h, gap, h.ptr) {
					line_head = true
					// a line break without a body - the opener was the final line
					// of a bounded range - drops the pending heredoc
					if (hd_len & 2) == 0 {
						hd_len = 0
					}
				}
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs = h.ptr
				c := byte_at(h, h.ptr)
				c2 := byte_in_range(h, h.ptr + 1)
				c3 := byte_in_range(h, h.ptr + 2)
				at_head := line_head
				line_head = false
				if c == '#' || c == '/' && c2 == '/' {
					lex_line_comment(h, 1, TOKEN_COMMENT)
					continue
				}
				if c == '/' && c2 == '*' {
					lex_block_comment(h, 2, TOKEN_COMMENT)
					continue
				}
				// a quoted template opener; its body is scanned at the top of the loop
				if c == '"' {
					h.ptr += 1
					hl = TOKEN_STRING
					seg = h.ptr
					break tok
				}
				// `<<EOF` / `<<-EOF`: the opener is a string and the body follows
				// the line break
				if c == '<' && c2 == '<' {
					hd_strip := c3 == '-'
					if interp == 0 && is_ident_start(byte_in_range(h, h.ptr + 3) if hd_strip else c3) {
						h.ptr += u32(hd_strip) + 2
						hd_delim = h.ptr
						lex_scan_ident(h)
						hd_len = ((h.ptr - hd_delim) << 3) | u32(hd_strip)
						// only a delimiter of up to 32 bytes survives a chunk break
						if hd_len <= 263 {
							copy_bytes(h, DELIMITER, hd_delim, hd_len >> 3)
							hd_delim = DELIMITER
						}
						hl = TOKEN_STRING
						break tok
					}
				}
				// `$` is not an identifier byte here: a stray one is plain text
				if c >= 0x80 || is_letter(c) || c == '_' {
					scan_ident_run(h, '-')
					rhs := h.ptr
					p := lex_skip_space_at(h, rhs)
					pc := byte_in_range(h, p)
					g := 0 if member else keyword_group(h, &tf_words, lhs, rhs)
					if g == 1 {
						hl = TOKEN_KEYWORD_CONTROL
					} else if g == 2 {
						hl = TOKEN_BOOLEAN
					} else if g == 3 {
						hl = TOKEN_CONSTANT_BUILTIN
					} else if g == 4 && pc != '=' {
						hl = TOKEN_TYPE_BUILTIN
					} else if g == 5 && pc == '.' {
						hl = TOKEN_VARIABLE_SPECIAL
					} else if member {
						hl = TOKEN_PROPERTY
					} else if pc == '=' && byte_in_range(h, p + 1) != '=' {
						hl = TOKEN_PROPERTY
					} else if pc == '(' {
						hl = TOKEN_FUNCTION
					} else {
						// a name opening a line before a label,
						// a brace, or another name is a block type
						hl = TOKEN_VARIABLE
						if at_head {
							if pc == '"' || pc == '{' || is_ident_start(pc) {
								hl = TOKEN_KEYWORD_DECLARATION
							}
						}
					}
					break tok
				}
				if is_digit(c) || c == '.' && is_digit(c2) {
					lex_scan_number(h)
					hl = TOKEN_NUMBER
					break tok
				}
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					h.ptr += 1
					if interp != 0 {
						if c == '{' {
							interp += 1
						}
						if c == '}' {
							interp -= 1
							if interp == 0 {
								// the brace matching `${` returns to the template body
								hl = TOKEN_PUNCTUATION_SPECIAL
								if (hd_len & 2) == 0 {
									seg = h.ptr
								}
								break tok
							}
						}
					}
					hl = TOKEN_PUNCTUATION_BRACKET
					break tok
				}
				if in_set(c, {',', ':', ';'}) {
					h.ptr += 1
					hl = TOKEN_PUNCTUATION_DELIMITER
					break tok
				}
				if c == '.' {
					h.ptr += (3 if c2 == '.' && c3 == '.' else 1)
					hl = TOKEN_OPERATOR if c2 == '.' else TOKEN_PUNCTUATION_DELIMITER
					member = c2 != '.'
					break emit_block
				}
				if tf_is_op(c) {
					h.ptr += 1
					if c2 == '=' || c == '=' && c2 == '>' || c == c2 && (c == '&' || c == '|') {
						h.ptr += 1
					}
					hl = TOKEN_OPERATOR
					break tok
				}
				h.ptr += 1
				hl = TOKEN_NONE
			}
			member = false
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.terraform,
			Terraform_Carry{member = member, line_head = line_head, seg = seg, interp = interp, hd_len = hd_len, hd_delim = hd_delim})
		h.stream_depth = false
	}
}
