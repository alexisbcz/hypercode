// Ported from pierre/packages/highlights/src/langs/diff.wat (Apache-2.0)
#+private
package highlights

// Git metadata lines are blank-separated fields, so each helper advances `p`
// over one run - blanks or decimal digits - bounded by the end of the
// current line (`scan_hex_run` covers hex digits).
diff_skip_space :: proc(h: ^Lexer, p, line_end: u32) -> u32 {
	p := p
	for p < line_end {
		if !is_space(byte_at(h, p)) {
			break
		}
		p += 1
	}
	return p
}

diff_skip_digits :: proc(h: ^Lexer, p, line_end: u32) -> u32 {
	p := p
	for p < line_end {
		if !is_digit(byte_at(h, p)) {
			break
		}
		p += 1
	}
	return p
}

// Saved when a chunk ends and loaded when the next one starts.
Diff_Carry :: struct #packed {
	mode: u32,
}

// Saved when the main loop stops inside a long line.
Diff_Locals :: struct #packed {
	mode: u32,
	stream_root: bool,
}

hl_diff :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_DIFF)
	c, lhs, p, hl: u32
	// `mode` bits: 1 a line was seen, 2 the first line was prose and the chunk
	// ended before the next line, 4 a commit message (`+`/`-` lines are prose),
	// 8 normal diff, 16 context diff, 32 the old part of a context hunk; bits 8+
	// the marker columns of a combined hunk. Hot paths test it against 1.
	mode: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Diff_Locals)^
		mode = saved.mode
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.diff
			mode = saved.mode
		}
		// Once per call, before the loop: a live resume skips it, and no line pays for it.
		if h.ptr < h.end {
			c = byte_at(h, h.ptr)
			if (mode & 2) != 0 {
				mode = (mode & ~u32(2)) | (u32(is_newline(c)) << 2)
			}
			if mode == 0 {
				mode = 1
				lhs = h.ptr
				if !in_set(c, {' ', '+', '-'}) && (lhs + 2 > h.end || !match_at(h, lhs, "@@")) && (lhs + 5 > h.end ||
					!match_at(h, lhs, "diff ")) && (lhs + 4 > h.end || !match_at(h, lhs, "*** ")) && (lhs + 7 > h.end ||
					!match_at(h, lhs, "Index: ")) {
					scan_to_line_end(h)
					p = h.ptr
					h.ptr = lhs
					if p < h.end && byte_at(h, p) == '\r' {
						p += 1
					}
					if p < h.end && byte_at(h, p) == '\n' {
						p += 1
					}
					// at `h.end` a line-fed stream decides on the next chunk
					mode = 3
					if p < h.end {
						c = byte_at(h, p)
						mode = 5 if is_newline(c) else 1
					}
				}
			}
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Diff_Locals)^ = {mode = mode, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c = byte_at(h, h.ptr)
		scan_to_line_end(h)
		line_end := h.ptr
		length := line_end - lhs
		// Payload and hunk lines are the bulk of a patch, so they are decided
		// by their first byte before any of the packed metadata compares.
		emit_done: {
			tok: u32
			combined: {
				// Addition/deletion markers are punctuation; only their payload is
				// diff-colored. A `+++ `/`--- ` file header marks just its three
				// bytes, so the path keeps the diff color.
				if c == '+' || c == '-' {
					if mode != 1 {
						if mode >= 256 {
							break combined
						}
						hl = u32(length >= 4 && (load32(h, lhs) & 0xffffff) == c * 0x010101 &&
							is_space(byte_at(h, lhs + 3)))
						if (mode & 4) != 0 {
							if hl == 0 {
								emit(h, TOKEN_NONE, lhs, line_end)
								break emit_done
							}
							mode &= ~u32(4)
						}
						if ((hl & u32(c == '-')) & u32((mode & 16) != 0 && length >= 9 &&
							is_digit(byte_at(h, lhs + 4)) && match_at(h, line_end - 4, "----"))) != 0 {
							mode &= ~u32(32)
							emit(h, TOKEN_ATTRIBUTE, lhs, line_end)
							break emit_done
						}
					}
					p = lhs + 3
					if length < 4 || (load32(h, lhs) & 0xffffff) != c * 0x010101 || !is_space(byte_at(h, lhs + 3)) {
						p = lhs + 1
						for p < line_end {
							if byte_at(h, p) != c {
								break
							}
							p += 1
						}
					}
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, p)
					emit(h, TOKEN_DIFF_PLUS if c == '+' else TOKEN_DIFF_MINUS, p, line_end)
					break emit_done
				}
				// Each remaining line ends with the run [`p`, `line_end`) in the token
				// it leaves `rest` with. `p` stays at `lhs` unless a branch moves it.
				p = lhs
				rest: {
					if c == ' ' {
						if mode >= 256 {
							break combined
						}
						emit(h, TOKEN_NONE, lhs, line_end)
						break emit_done
					}
					if length >= 2 && match_at(h, lhs, "@@") {
						tok = lhs + 2
						for tok < line_end {
							if byte_at(h, tok) != '@' {
								break
							}
							tok += 1
						}
						tok -= lhs
						mode = ((tok - 1) << 8) | 1 if tok > 2 else 1
						hl = TOKEN_ATTRIBUTE
						break rest
					}
					if c == '#' {
						hl = TOKEN_COMMENT
						break rest
					}
					// Every remaining form is git metadata, and each one starts with B,
					// c, d, i, n, o, r, or s. Context lines and payload that reached here
					// fail this compare set and skip the packed word compares entirely.
					meta_done: {
						if c != 'B' && c - 'c' > 1 && c != 'i' && c - 'n' > 1 && c - 'r' > 1 {
							break meta_done
						}
						// `diff` is a function, its first argument a parameter, and paths plain.
						if length >= 4 && match_at(h, lhs, "diff") && (lhs + 4 == line_end ||
							is_space(byte_at(h, lhs + 4))) {
							mode = 1
							emit(h, TOKEN_FUNCTION, lhs, lhs + 4)
							p = lhs + 4
							tok = p
							p = diff_skip_space(h, p, line_end)
							emit_gap(h, tok, p)
							tok = p
							for p < line_end {
								if is_space(byte_at(h, p)) {
									break
								}
								p += 1
							}
							emit(h, TOKEN_VARIABLE_PARAMETER, tok, p)
							hl = TOKEN_NONE
							break rest
						}
						// Split an index line into its keyword, commits, separator, and mode.
						if length >= 5 && match_at(h, lhs, "index") && (lhs + 5 == line_end ||
							is_space(byte_at(h, lhs + 5))) {
							emit(h, TOKEN_KEYWORD, lhs, lhs + 5)
							p = lhs + 5
							tok = p
							p = diff_skip_space(h, p, line_end)
							emit_gap(h, tok, p)
							tok = p
							p = scan_hex_run(h, p, line_end - p)
							if p == tok {
								hl = TOKEN_NONE
								break rest
							}
							emit(h, TOKEN_CONSTANT, tok, p)
							if p + 2 > line_end || !match_at(h, p, "..") {
								hl = TOKEN_NONE
								break rest
							}
							emit(h, TOKEN_PUNCTUATION_SPECIAL, p, p + 2)
							p += 2
							tok = p
							p = scan_hex_run(h, p, line_end - p)
							if p == tok {
								hl = TOKEN_NONE
								break rest
							}
							emit(h, TOKEN_CONSTANT, tok, p)
							tok = p
							p = diff_skip_space(h, p, line_end)
							emit_gap(h, tok, p)
							tok = p
							p = diff_skip_digits(h, p, line_end)
							emit(h, TOKEN_NUMBER, tok, p)
							hl = TOKEN_NONE
							break rest
						}
						// Similarity metadata is a label, with its score and percent numeric.
						if length >= 16 && match_at(h, lhs, "similarity index") {
							p = lhs + 16
							tok = p
							p = diff_skip_space(h, p, line_end)
							emit(h, TOKEN_LABEL, lhs, p)
							tok = p
							p = diff_skip_digits(h, p, line_end)
							emit(h, TOKEN_NUMBER, tok, p)
							if p < line_end && byte_at(h, p) == '%' {
								emit(h, TOKEN_NUMBER, p, p + 1)
								p += 1
							}
							hl = TOKEN_LABEL
							break rest
						}
						// File-mode changes are labels with a numeric mode override.
						tok = 0
						if length >= 13 && match_at(h, lhs, "new file mode") {
							tok = lhs + 13
						}
						if length >= 17 && match_at(h, lhs, "deleted file mod") && byte_at(h, lhs + 16) == 'e' {
							tok = lhs + 17
						}
						if length >= 8 && (match_at(h, lhs, "new mode") || match_at(h, lhs, "old mode")) {
							tok = lhs + 8
						}
						if tok != 0 {
							p = diff_skip_space(h, tok, line_end)
							emit(h, TOKEN_LABEL, lhs, p)
							tok = p
							p = diff_skip_digits(h, p, line_end)
							emit(h, TOKEN_NUMBER, tok, p)
							hl = TOKEN_LABEL
							break rest
						}
						// Rename/copy and binary-change metadata are labels.
						if length >= 11 && match_at(h, lhs, "rename from") ||
							length >= 9 && match_at(h, lhs, "rename t") && byte_at(h, lhs + 8) == 'o' ||
							length >= 9 && match_at(h, lhs, "copy fro") && byte_at(h, lhs + 8) == 'm' ||
							length >= 7 && match_at(h, lhs, "copy to") {
							hl = TOKEN_LABEL
							break rest
						}
						if length >= 12 && match_at(h, lhs, "Binary files") {
							hl = TOKEN_LABEL
							break rest
						}
					}
					if is_digit(c) {
						cmd_done: {
							tok = diff_skip_digits(h, lhs, line_end)
							if tok >= line_end {
								break cmd_done
							}
							if byte_at(h, tok) == ',' {
								p = tok + 1
								tok = diff_skip_digits(h, p, line_end)
								if tok == p {
									break cmd_done
								}
								if tok >= line_end {
									break cmd_done
								}
							}
							hl = byte_at(h, tok)
							if hl != 'a' && hl - 'c' > 1 {
								break cmd_done
							}
							p = tok + 1
							tok = diff_skip_digits(h, p, line_end)
							if tok == p {
								break cmd_done
							}
							if tok < line_end && byte_at(h, tok) == ',' {
								p = tok + 1
								tok = diff_skip_digits(h, p, line_end)
								if tok == p {
									break cmd_done
								}
							}
							if tok != line_end {
								break cmd_done
							}
							mode |= 8
							p = lhs
							hl = TOKEN_ATTRIBUTE
							break rest
						}
					}
					if c == '*' && length >= 9 && match_at(h, lhs, "*** ") && is_digit(byte_at(h, lhs + 4)) &&
						match_at(h, line_end - 4, "****") {
						mode |= 48
						hl = TOKEN_ATTRIBUTE
						break rest
					}
					hl = 0
					if (c | 2) == '>' && (mode & 8) != 0 {
						hl = TOKEN_DIFF_MINUS if c == '<' else TOKEN_DIFF_PLUS
					}
					if c == '!' && (mode & 16) != 0 {
						hl = TOKEN_DIFF_MINUS if (mode & 32) != 0 else TOKEN_DIFF_PLUS
					}
					if hl != 0 {
						if length == 1 || byte_at(h, lhs + 1) == ' ' {
							p = lhs + 1
							emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, p)
							hl = hl
							break rest
						}
					}
					emit(h, TOKEN_NONE, lhs, line_end)
					break emit_done
				}
				emit(h, hl, p, line_end)
				break emit_done
			}
			p = lhs + (mode >> 8)
			if p > line_end {
				p = line_end
			}
			hl = 0
			tok = lhs
			for tok < p {
				c = byte_at(h, tok)
				hl |= (u32(c == '+') | (u32(c == '-') << 1))
				tok += 1
			}
			if hl == 0 {
				emit(h, TOKEN_NONE, lhs, line_end)
				break emit_done
			}
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, p)
			emit(h, TOKEN_DIFF_MINUS if (hl & 2) != 0 else TOKEN_DIFF_PLUS, p, line_end)
		}
		lhs = h.ptr
		for h.ptr < h.end {
			c = byte_at(h, h.ptr)
			if !is_newline(c) {
				break
			}
			h.ptr += 1
		}
		emit_gap(h, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.diff, Diff_Carry{mode = mode})
		h.stream_depth = false
	}
}
