// Ported from pierre/packages/highlights/src/langs/dockerfile.wat (Apache-2.0)
#+private
package highlights

// Instructions are case-insensitive, so the table holds lowercase words
// and `docker_word_group` probes it with a lowercased copy of the input word.
// Group order is the dispatch order in `hl_dockerfile`: shell-form
// instructions, other instructions, the `AS` of a stage name, and the
// instructions that wrap another one after their options.
dockerfile_words := Keyword_Table{groups = {
	// 1: shell command follows
	{0, "run cmd entrypoint shell"},
	// 2: other instructions
	{0, "from add arg env copy user label expose volume workdir stopsignal maintainer"},
	// 3: stage alias
	{0, "as"},
	{0, "onbuild healthcheck"},
}}

@(init, private = "file")
dockerfile_words_init :: proc "contextless" () {
	keyword_table_init(&dockerfile_words)
}

// The table group of the word [lhs,rhs) compared case-insensitively
docker_word_group :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	return keyword_group(h, &dockerfile_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
}

// A heredoc body after its opener's line, shared with other lexers: skip
// the blanks left on that line and, at its LF or CRLF, emit the break as a
// gap from `gap` and consume the body through the line holding the `n`-byte
// delimiter at `delim`; `strip` permits leading blanks on that line
// (`<<-`). Returns 0, with `h.ptr` after the blanks, when more text follows
// on the opener's line or the input ends there. An unterminated body runs
// to `h.end` and, in streaming, checkpoints the delimiter so the next chunk
// keeps looking for it.
docker_heredoc :: proc(h: ^Lexer, gap, delim, n: u32, strip: bool) -> bool {
	same: bool
	h.ptr = lex_skip_space_at(h, h.ptr)
	if h.ptr >= h.end {
		return false
	}
	body := byte_at(h, h.ptr)
	if !is_newline(body) {
		return false
	}
	h.ptr += 1
	if body == '\r' && byte_in_range(h, h.ptr) == '\n' {
		h.ptr += 1
	}
	emit_gap(h, gap, h.ptr)
	body = h.ptr
	for h.ptr < h.end {
		line := h.ptr
		if strip {
			line = lex_skip_space_at(h, line)
		}
		same = line + n <= h.end
		i: u32 = 0
		for same {
			if i >= n {
				break
			}
			same = byte_at(h, line + i) == byte_at(h, delim + i)
			i += 1
		}
		// the delimiter must fill its line, then the line and one break
		// byte join the body
		if same {
			same = line_delimiter_ends(h, line + n, 0)
		}
		scan_to_line_end(h)
		if h.ptr < h.end {
			h.ptr += 1
		}
		if same {
			break
		}
	}
	emit(h, TOKEN_STRING, body, h.ptr)
	if !same {
		stream_set_line(h, delim, n, u32(strip) << 1, TOKEN_STRING)
	}
	return true
}

// A `\` at `h.ptr` followed by blanks and a line break (or `h.end`) joins the
// next line, shared with makefile.wat: emit it as punctuation.special,
// consume the blanks and the LF or CRLF as a gap here so the caller's gap
// scan does not see a new line, and return 1. Returns 0, consuming
// nothing, before any other byte.
docker_line_join :: proc(h: ^Lexer) -> bool {
	p := lex_skip_space_at(h, h.ptr + 1)
	if p < h.end {
		c := byte_at(h, p)
		if !is_newline(c) {
			return false
		}
		p += 1
		if c == '\r' && byte_in_range(h, p) == '\n' {
			p += 1
		}
	}
	h.ptr += 1
	emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr - 1, h.ptr)
	emit_gap(h, h.ptr, p)
	h.ptr = p
	return true
}

// Advance `h.ptr` over the `${...}` or `name` reference whose `$` sits at
// `h.ptr`, given the byte after it; 0, consuming nothing, when neither opens.
// A `${` reference ends at the first `}` or line break.
docker_var :: proc(h: ^Lexer, c2: u32) -> bool {
	if c2 == '{' {
		h.ptr = scan_find_special(h, h.ptr + 2, h.end, '}', false, true)
		if byte_in_range(h, h.ptr) == '}' {
			h.ptr += 1
		}
		return true
	}
	if !is_ident_start(c2) {
		return false
	}
	h.ptr += 1
	scan_ident_run(h, '_')
	return true
}

docker_is_shell_op :: proc(c: u32) -> bool {
	return in_set(c, {'&', ';', '<', '=', '>', '|'})
}

// Saved when a chunk ends and loaded when the next one starts.
Dockerfile_Carry :: struct #packed {
	line_head, inst, hd_len, hd_delim, esc: u32,
	cmd_head: bool,
}

// Saved when the main loop stops inside a long line.
Dockerfile_Locals :: struct #packed {
	line_head, inst, hd_len, hd_delim, esc: u32,
	cmd_head, stream_root: bool,
}

// A Dockerfile is line-oriented: `line_head` is 1 until the first token of
// a logical line, where the instruction word sits and a `#` opens a
// comment. `inst` is 1 after `FROM` - its `AS` is a keyword - 2 after a
// shell-form instruction, whose command words `cmd_head` marks after the
// instruction and each `&&`, `||`, `|`, or `;`, 3 after any other
// instruction, and 4 after `HEALTHCHECK` or `ONBUILD`, where the next
// word is the wrapped instruction; heredocs open after any of them. A `\`
// before the line break joins the next line, so the line-head state
// survives it, and `line_head` is 2 at the start of the joined line: a `#`
// there is a comment line that BuildKit drops, and the instruction
// continues after it. A heredoc opener leaves `hd_len` (the delimiter length
// times 2, plus 1 for `<<-`) and `hd_delim` pending until the line break,
// after which its body runs to the delimiter line. `esc` is the escape
// byte xor `\`, set by a `# escape=` ` directive. All are checkpointed.
hl_dockerfile :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_DOCKER)
	lhs, hl, line_head, inst: u32
	cmd_head: bool
	hd_len, hd_delim, esc: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Dockerfile_Locals)^
		line_head = saved.line_head
		inst = saved.inst
		cmd_head = saved.cmd_head
		hd_len = saved.hd_len
		hd_delim = saved.hd_delim
		esc = saved.esc
		stream_root = saved.stream_root
	} else {
		line_head = 1
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.dockerfile
			line_head = saved.line_head
			inst = saved.inst
			cmd_head = saved.cmd_head
			hd_len = saved.hd_len
			hd_delim = saved.hd_delim
			esc = saved.esc
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Dockerfile_Locals)^ = {line_head = line_head, inst = inst, cmd_head = cmd_head,
				hd_len = hd_len, hd_delim = hd_delim, esc = esc, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails: `tok` ends a command word position; a branch to `emit`
		// emits [`lhs`,`h.ptr`) as `hl`
		emit_block: {
			tok: {
				gap := h.ptr
				// the pending heredoc body starts after this line's break; an
				// opener on the final line of the input has no body
				if hd_len != 0 {
					if docker_heredoc(h, gap, hd_delim, hd_len >> 1, (hd_len & 1) != 0) {
						hd_len = 0
						line_head = 1
						inst = 0
						break tok
					}
					if h.ptr >= h.end {
						hd_len = 0
					}
				}
				scan_whitespace(h)
				// the gap crossed a line break when a CR/LF sits before the new `h.ptr`
				if lex_gap_has_break(h, gap, h.ptr) {
					// a comment or empty line inside a continuation keeps it
					if line_head != 2 {
						line_head = 1
						inst = 0
						cmd_head = false
					}
					// a line break without a body - the opener was the final line
					// of a bounded range - drops the pending heredoc
					hd_len = 0
				}
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs = h.ptr
				c := byte_at(h, h.ptr)
				c2 := byte_in_range(h, h.ptr + 1)
				name := is_ident_start(c)
				p: u32
				g: u32
				// comments and parser directives only start a line, or a line
				// joined by `\`
				if line_head != 0 && c == '#' {
					lex_line_comment(h, 1, TOKEN_COMMENT)
					p = lex_skip_space_at(h, lhs + 1)
					if p + 6 < h.ptr && (load32(h, p) | 0x20202020) == pack32("esca") &&
						(load16(h, p + 4) | 0x2020) == pack32("pe") {
						p = lex_skip_space_at(h, p + 6)
						if byte_in_range(h, p) == '=' {
							g = byte_in_range(h, lex_skip_space_at(h, p + 1))
							if g == '`' || g == '\\' {
								esc = g ~ '\\'
							}
						}
					}
					continue
				}
				// the instruction word, or the one `HEALTHCHECK`/`ONBUILD` wraps
				if (line_head == 1 || inst == 4) && name {
					line_head = 0
					lex_scan_ident(h)
					g = docker_word_group(h, lhs, h.ptr)
					if g != 0 && g != 3 {
						emit(h, TOKEN_KEYWORD, lhs, h.ptr)
						inst = 2 if g == 1 else 3
						if g == 4 {
							inst = 4
						}
						if h.ptr - lhs == 4 && (load32(h, lhs) | 0x20202020) == pack32("from") {
							inst = 1
						}
						cmd_head = inst == 2
					} else {
						emit(h, TOKEN_NONE, lhs, h.ptr)
						// `HEALTHCHECK NONE` wraps nothing
						if inst == 4 {
							inst = 3
						}
					}
					continue
				}
				line_head = 0
				// `\` before the line break continues the logical line; elsewhere
				// it escapes the next byte
				if c == (esc ~ 92) {
					if docker_line_join(h) {
						line_head = 2
						// a join that ends the chunk keeps a pending heredoc, and its
						// delimiter (up to 32 bytes) where the next chunk can read it
						if h.ptr >= h.end {
							if hd_len <= 65 {
								copy_bytes(h, DELIMITER, hd_delim, hd_len >> 1)
								hd_delim = DELIMITER
							}
							break
						}
						continue
					}
					h.ptr = lex_escape_end(h, h.ptr)
					hl = TOKEN_STRING_ESCAPE
					break emit_block
				}
				if c == '"' {
					lex_string(h, '"', false, TOKEN_STRING)
					break tok
				}
				if c == '\'' {
					lex_raw_string(h, '\'', false, TOKEN_STRING)
					break tok
				}
				// `name` and `${name:-default}` build arguments
				if c == '$' {
					if docker_var(h, c2) {
						emit(h, TOKEN_VARIABLE, lhs, h.ptr)
						break tok
					}
				}
				// `--flag=value` instruction options
				if c == '-' && c2 == '-' && is_ident_start(byte_in_range(h, h.ptr + 2)) {
					h.ptr += 2
					scan_ident_run(h, '-')
					emit(h, TOKEN_VARIABLE_PARAMETER, lhs, h.ptr)
					// the `=value` belongs to the option, so a shell-form command
					// still starts at the word after it: `RUN --mount=type=cache pip`.
					// `name` and `${name}` inside it stay variables.
					if (cmd_head || inst != 2) && byte_in_range(h, h.ptr) == '=' {
						lhs = h.ptr
						h.ptr += 1
						for h.ptr < h.end {
							c = byte_at(h, h.ptr)
							if is_space(c) {
								break
							}
							if c == '$' {
								p = h.ptr
								if docker_var(h, byte_in_range(h, h.ptr + 1)) {
									emit(h, TOKEN_NONE, lhs, p)
									emit(h, TOKEN_VARIABLE, p, h.ptr)
									lhs = h.ptr
									continue
								}
							}
							h.ptr += 1
						}
						emit(h, TOKEN_NONE, lhs, h.ptr)
					}
					continue
				}
				// `<<EOF`, `<<-EOF`, `<<"EOF"`: a heredoc whose body follows the line
				if c == '<' && c2 == '<' && inst != 0 {
					// `p`: the delimiter word, `rhs`: its opening quote byte or 0
					hd_strip := byte_in_range(h, h.ptr + 2) == '-'
					rhs := h.ptr + 2 + u32(hd_strip)
					p = rhs
					g = byte_in_range(h, p)
					if g == '"' || g == '\'' {
						p += 1
					} else {
						g = 0
					}
					if is_ident_start(byte_in_range(h, p)) {
						emit(h, TOKEN_OPERATOR, lhs, rhs)
						h.ptr = p
						hd_delim = p
						lex_scan_ident(h)
						hd_len = ((h.ptr - hd_delim) << 1) | u32(hd_strip)
						if g != 0 && byte_in_range(h, h.ptr) == g {
							h.ptr += 1
						}
						emit(h, TOKEN_STRING_SPECIAL, rhs, h.ptr)
						break tok
					}
				}
				if name && c != '$' {
					scan_ident_run(h, '-')
					if (inst == 1) & (docker_word_group(h, lhs, h.ptr) == 3) {
						emit(h, TOKEN_KEYWORD, lhs, h.ptr)
					} else {
						emit(h, TOKEN_FUNCTION if cmd_head else TOKEN_NONE, lhs, h.ptr)
					}
					break tok
				}
				// a number stands alone after blanks; digits inside `ubuntu:22.04`
				// stay plain
				if is_digit(c) && lhs > gap && is_blank(byte_at(h, lhs - 1)) {
					lex_scan_number(h)
					emit(h, TOKEN_NUMBER, lhs, h.ptr)
					break tok
				}
				if c == '[' || c == ']' {
					h.ptr += 1
					hl = TOKEN_PUNCTUATION_BRACKET
					break emit_block
				}
				if c == ',' {
					h.ptr += 1
					hl = TOKEN_PUNCTUATION_DELIMITER
					break emit_block
				}
				if docker_is_shell_op(c) {
					for docker_is_shell_op(byte_in_range(h, h.ptr)) {
						h.ptr += 1
					}
					hl = TOKEN_OPERATOR
					// a shell command follows a pipeline or list operator
					if inst == 2 && in_set(c, {'&', ';', '|'}) {
						cmd_head = true
					}
					break emit_block
				}
				h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
				hl = TOKEN_NONE
				break emit_block
			}
			cmd_head = false
			continue
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.dockerfile,
			Dockerfile_Carry{line_head = line_head, inst = inst, cmd_head = cmd_head, hd_len = hd_len, hd_delim = hd_delim, esc = esc})
		h.stream_depth = false
	}
}
