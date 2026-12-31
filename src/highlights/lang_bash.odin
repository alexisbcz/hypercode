// Ported from pierre/packages/highlights/src/langs/bash.wat (Apache-2.0)
#+private
package highlights

// Kept between chunks and in every live line state.
Bash_Stream :: struct #packed {
	// open `$((` arithmetic expansions: inside one, `<<` is a left shift and
	// must not be mistaken for a heredoc opener
	bash_arith: u32,
}

// group order is the dispatch order in `bash_word_hl` below; the control
// groups differ only in what may follow them (see `hl_bash`)
bash_words := Keyword_Table{groups = {
	// 1: control, a command follows
	{0, "do if elif else then until while"},
	// 2: control, arguments follow
	{0, "fi done break return continue"},
	// 3: control, the only keyword among case patterns
	{0, "esac"},
	// 4: control after `for NAME` or `case WORD` only
	{0, "in"},
	// 5: control, a name then `in` follow
	{0, "for select"},
	// 6: control, a word, `in`, then patterns
	{0, "case"},
	// 7: declaration, names follow
	{0, "local export declare readonly typeset"},
	// 8: declaration, next name is a function
	{0, "function"},
	{0, "time coproc"},
}}

@(init, private = "file")
bash_words_init :: proc "contextless" () {
	keyword_table_init(&bash_words)
}

// the byte at `p`, or 0 at or past `h.end`
bash_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Map a `bash_words` group index to its token. Group 0 - a table miss - is an
// ordinary word, which `hl_bash` may still promote to a command or a name.
bash_word_hl :: proc(group: u32) -> u32 {
	if group == 0 {
		return TOKEN_VARIABLE
	}
	if group <= 6 {
		return TOKEN_KEYWORD_CONTROL
	}
	if group <= 8 {
		return TOKEN_KEYWORD_DECLARATION
	}
	return TOKEN_KEYWORD
}

// Besides identifier bytes, a word starts at the punctuation `c` - one of
// `-`, `.`, `/`, `~` - that opens the flag, path, and home forms `-x`,
// `--flag`, `./run.sh`, `/usr/bin`, and `~/src` when `c2` continues it; a
// lone `-`, `.`, `/`, or `~` stays an operator or none.
bash_is_punct_word_start :: proc(c, c2: u32) -> bool {
	return is_ident_start(c2) && c2 != '$' || (c2 == '-' if c == '-' else c2 - '.' <= 1)
}

// `$@`, `$*`, `$#`, `$?`, `$!`, `$-` and `$1`..`$9`. A `$` before anything
// else - a quote, a space, end of input - is a literal dollar sign.
bash_is_special_param :: proc(c: u32) -> bool {
	return is_digit(c) || in_set(c, {'!', '#', '*', '-', '?', '@'})
}

// Keep `-`, `/`, and `.` inside words, such as `apt-get` and `./run.sh`.
// `$` ends a word: `abc`def` becomes `abc` followed by the expansion.
// SIMD scans include `-` directly. `/` and `.` restart the scan.
bash_scan_word :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '-')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c != '/' && c != '.' {
			break
		}
		h.ptr += 1
	}
}

// Scan the body of a quoted `$(`/`$((` substitution from `h.ptr` with `depth`
// parens open, emitting it as string.special and the closing paren as
// punctuation. Only the parentheses move `depth`, so hop straight to the
// next one or to a quote. Returns 0 when the substitution closed, else the
// depth still open at `h.end`, plus the open quote byte << 8 when `h.end` came
// inside a quote; that value as `depth` resumes the scan.
bash_subst_scan :: proc(h: ^Lexer, depth: u32) -> u32 {
	depth := depth
	stop: u32
	seg := h.ptr
	c := depth >> 8
	depth &= 255
	sub: for {
		if c == 0 {
			// reuse the `(`/`)`/`"` hit until `h.ptr` passes it: `'` quotes must not rescan
			if stop < h.ptr {
				stop = scan_find3(h, h.ptr, '(', ')', '"')
			}
			h.ptr = scan_find_special(h, h.ptr, stop, '\'', false, false)
			if h.ptr >= h.end {
				break
			}
			c = byte_at(h, h.ptr)
			if c == '(' {
				depth += 1
			}
			if c == ')' {
				depth -= 1
				if depth == 0 {
					break
				}
			}
			h.ptr += 1
		}
		if c < '(' {
			for {
				h.ptr = scan_find_special(h, h.ptr, h.end, c, c == '"', false)
				if h.ptr >= h.end {
					depth |= (c << 8)
					break sub
				}
				h.ptr += 1
				if byte_at(h, h.ptr - 1) == '\\' {
					h.ptr += u32(h.ptr < h.end)
				} else {
					break
				}
			}
		}
		c = 0
	}
	emit(h, TOKEN_STRING_SPECIAL, seg, h.ptr)
	if h.ptr < h.end {
		seg = h.ptr
		h.ptr += 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, seg, h.ptr)
	}
	return depth
}

// Scan the inside of a `${` expansion from `h.ptr` up to its `}`, emitting the
// name as a variable and the brace as punctuation. The name ends at the
// brace or at the line break: an expansion cut by a line break is over
// without its brace, so a whole-buffer run and a line-fed stream agree.
// Returns 1 when the expansion ended (brace found or line break reached),
// 0 when `h.end` arrived first.
bash_brace_scan :: proc(h: ^Lexer) -> bool {
	seg := h.ptr
	h.ptr = scan_find3(h, h.ptr, '}', '\n', '\r')
	emit(h, TOKEN_VARIABLE, seg, h.ptr)
	if h.ptr >= h.end {
		return false
	}
	if byte_at(h, h.ptr) != '}' {
		return true
	}
	seg = h.ptr
	h.ptr += 1
	emit(h, TOKEN_PUNCTUATION_SPECIAL, seg, h.ptr)
	return true
}

// Emit the expansion at `$`. Keep quoted command substitutions together
// so the outer lexer retains its quote. Unquoted substitutions stop
// after the opener. Return 0 when complete, the open parenthesis depth
// for unfinished quoted `$(`, or -1 for unfinished `${`.
// The string lexer saves this result to resume in the next chunk.
// `quoted` is 2 in a string, 1 unquoted at a command position, where `$ `
// before a word is a console prompt (bash would run a command named `$`):
// returns 1 there.
bash_dollar :: proc(h: ^Lexer, quoted: u32) -> u32 {
	lhs := h.ptr
	h.ptr += 1
	if h.ptr >= h.end {
		emit(h, TOKEN_VARIABLE, lhs, h.ptr)
		return 0
	}
	c := byte_at(h, h.ptr)
	if c == '{' {
		h.ptr += 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		if bash_brace_scan(h) {
			return 0
		}
		return NONE
	}
	if c == '(' {
		close: u32 = 1
		h.ptr += 1
		if bash_byte(h, h.ptr) == '(' {
			close = 2
			h.ptr += 1
		}
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		if quoted != 2 {
			if close == 2 {
				h.bash_arith += 1
			}
			return 0
		}
		return bash_subst_scan(h, close)
	}
	if is_ident_start(c) && c != '$' {
		scan_ident_run(h, 0)
	} else {
		if c == ' ' && quoted == 1 && bash_byte(h, h.ptr + 1) > ' ' {
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			return 1
		}
		if c == '$' || bash_is_special_param(c) {
			h.ptr += 1
		}
	}
	emit(h, TOKEN_VARIABLE, lhs, h.ptr)
	return 0
}

// Scan a double-quoted body from `h.ptr`. `seg` includes a new opening quote,
// or starts at `h.ptr` when resuming. Find the next quote or backslash with
// SIMD, then search for `$` before that position.
// Keep the quote/backslash result until `h.ptr` passes it. Searching again
// after every `$` would make long strings quadratic.
// Return 1 after the closing quote. Otherwise return 0 and save any open
// expansion in `h.stream_a` (parenthesis depth) or `h.stream_b` (inside `${`).
bash_double_body :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	open, stop: u32
	for {
		// an expansion such as `$(...)` may consume past the old hit
		if stop == 0 || h.ptr > stop {
			stop = scan_find_special(h, h.ptr, h.end, '"', true, false)
		}
		h.ptr = scan_find_special(h, h.ptr, stop, '$', false, false)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == '"' {
			h.ptr += 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return true
		}
		if c == '\\' {
			c2 := bash_byte(h, h.ptr + 1)
			if !in_set(c2, {'\n', '"', '$', '\\', '`'}) {
				h.ptr += 1
				continue
			}
			emit(h, TOKEN_STRING, seg, h.ptr)
			e := utf8_span_end(h, h.ptr + 2, h.end)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = h.ptr
			continue
		}
		if c == '$' {
			emit(h, TOKEN_STRING, seg, h.ptr)
			open = bash_dollar(h, 2)
			seg = h.ptr
			continue
		}
		h.ptr += 1
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	// `open` is only nonzero when the last expansion ran into `h.end`
	h.stream_a = open if i32(open) > 0 else 0
	h.stream_b = u32(open == NONE)
	return false
}

// A double-quoted string beginning at `h.ptr`. An unclosed body at a chunk end
// becomes bash-owned stream mode 12, resumed by `bash_stream_resume`.
bash_double :: proc(h: ^Lexer) {
	lhs := h.ptr
	h.ptr += 1
	if !bash_double_body(h, lhs) && h.streaming && h.ptr == h.end {
		h.stream_mode = 12
		h.stream_hl = TOKEN_STRING
	}
}

// compares from the end: under 50 bytes, it counts as small for V8's inlining budget
bash_range_eq :: proc(h: ^Lexer, a, b, n: u32) -> bool {
	n := n
	for n != 0 {
		n -= 1
		if byte_at(h, a + n) == byte_at(h, b + n) {
			continue
		}
		return false
	}
	return true
}

// A bare heredoc delimiter is a word: bash ends it at whitespace or at a
// metacharacter, so `<<EOF|tr` and `<<EOF;echo` take `EOF` alone.
bash_is_word_end :: proc(c: u32) -> bool {
	return is_space(c) || in_set(c, {'&', '(', ')', ';', '<', '>', '|'})
}

// Consume the body of a here-document from `h.ptr`, the start of the line
// after its opener, through the line holding the `n`-byte delimiter at
// `delim`; `strip` permits leading tabs on that line. An unterminated body
// runs to `h.end` and, in streaming, checkpoints the delimiter so the next
// chunk keeps looking for it. A second heredoc waits in `LOWER_SCRATCH`
// (delimiter, count, strip). Returns 0, or when the first body runs into the
// next chunk, -(count | first count << 8 | strip << 16) of the second one,
// whose delimiter then follows the first in `DELIMITER`; that value
// as `n` resumes the second body. Two callers keep it out of `hl_bash`, whose
// V8 inlining budget is nearly used.
bash_heredoc_body :: proc(h: ^Lexer, delim, n, strip: u32) -> u32 {
	delim := delim
	n := n
	strip := strip
	n2: u32
	if i32(n) < 0 {
		n2 = 0 - n
		store32(h, LOWER_SCRATCH + 4, 0)
		delim = DELIMITER + ((n2 >> 8) & 255)
		n = n2 & 255
		strip = n2 >> 16
	}
	// a stream carries a second delimiter only when both fit in `DELIMITER`
	if n + load32(h, LOWER_SCRATCH + 4) > 32 {
		store32(h, LOWER_SCRATCH + 4, 0)
	}
	body := h.ptr
	for h.ptr < h.end {
		line := h.ptr
		if strip != 0 {
			for line < h.end {
				if byte_at(h, line) != '\t' {
					break
				}
				line += 1
			}
		}
		if line + n <= h.end && line_delimiter_eq(h, line, delim, n) && (line + n == h.end ||
			is_newline(byte_at(h, line + n))) {
			emit(h, TOKEN_STRING, body, h.ptr)
			lhs := h.ptr
			scan_to_line_end(h)
			if h.ptr < h.end {
				h.ptr += 1
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			n2 = load32(h, LOWER_SCRATCH + 4)
			if n2 == 0 {
				return 0
			}
			store32(h, LOWER_SCRATCH + 4, 0)
			delim = load32(h, LOWER_SCRATCH)
			n = n2
			strip = load32(h, LOWER_SCRATCH + 8)
			body = h.ptr
			continue
		}
		scan_to_line_end(h)
		if h.ptr < h.end {
			h.ptr += 1
		}
	}
	emit(h, TOKEN_STRING, body, h.ptr)
	stream_set_line(h, delim, n, strip, TOKEN_STRING)
	n2 = load32(h, LOWER_SCRATCH + 4)
	store32(h, LOWER_SCRATCH + 4, 0)
	if n2 != 0 && h.stream_mode == 22 {
		copy_bytes(h, DELIMITER + n, load32(h, LOWER_SCRATCH), n2)
		return 0 - ((n2 | (n << 8)) | (load32(h, LOWER_SCRATCH + 8) << 16))
	}
	return 0
}

bash_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '&', ';', '<', '=', '>', '|', '~'})
}

// Does the `(` at `p` open an array, `NAME=(`, `NAME+=(`, or `a[i]=(`,
// outside arithmetic? Its lines then hold elements, not commands.
bash_is_array_open :: proc(h: ^Lexer, p: u32) -> bool {
	if h.bash_arith != 0 || p < h.src_base + 2 {
		return false
	}
	if byte_at(h, p - 1) != '=' {
		return false
	}
	c := byte_at(h, p - 2)
	return is_ident_continue(c) || c == '+' || c == ']'
}

// Saved when a chunk ends and loaded when the next one starts.
Bash_Carry :: struct #packed {
	cmd, flow, array_open, hd_delim, hd_len, hd_strip, joined: u32,
	decl: bool,
}

// Saved when the main loop stops inside a long line.
Bash_Locals :: struct #packed {
	cmd, flow, array_open, hd_delim, hd_len, hd_strip, joined: u32,
	decl, stream_root: bool,
}

// `cmd` marks command positions: line starts, command separators, command-list
// keywords, substitutions, subshells, groups, case arms, and assignment prefixes.
// Keywords apply only there, except a pending `in`. A `\` before a line
// break joins the next line, so the command continues there. `joined` is 1
// from a join that followed a blank or a command position until the next
// token other than another join, so a `#` heading the joined line still
// starts a comment.
// `flow` stores statement state across chunks:
// - Bits 0-1: 1 after `case`, 2 in a pattern (only `esac` is a keyword),
// 3 in an arm body.
// - Bit 2: waiting for `in` after `for NAME` or `case WORD`.
// - Bit 3: assignment prefix waiting for the blank before its command.
// - Bit 4: inside a `[[ ]]` test on the current line.
// - Bits 5 up: outer `case` arms waiting for the inner `esac`.
// `array_open` counts parentheses in a `NAME=(` array. Its lines hold elements.
hl_bash :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SHELLSCRIPT)
	c, cmd, flow, array_open: u32
	decl: bool
	// a here-document opened on the current line: its delimiter bytes, their
	// count, and whether `<<-` allows leading tabs; the body is consumed at
	// the line break. A chunk that ends before the body moves the delimiter
	// to `DELIMITER` (see the end). A negative `hd_len`
	// carries a second heredoc into the next chunk (see `bash_heredoc_body`).
	hd_delim: u32
	hd_len, hd_strip, joined: u32
	stream_root, value2: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Bash_Locals)^
		cmd = saved.cmd
		flow = saved.flow
		array_open = saved.array_open
		decl = saved.decl
		hd_delim = saved.hd_delim
		hd_len = saved.hd_len
		hd_strip = saved.hd_strip
		joined = saved.joined
		stream_root = saved.stream_root
	} else {
		// a whole-buffer run, a stream reset, or an embedded range starts outside
		// any `$((`; a continued stream chunk keeps the count from the last one
		if !h.streaming || h.stream_reset || h.stream_depth {
			h.bash_arith = 0
		}
		// command position holds at a line start; a chunk that resumes after a
		// string closed mid-line - `"a\n"# c` - continues that line instead.
		// Set before the checkpoint so a streamed chunk restores the position
		// the previous chunk ended in: not a command after a `\` line join or
		// inside an array, where the line break above kept `cmd` at 0.
		cmd = 1
		// an embedded body starts its own document at `h.doc_start`, after the host's `>`
		if h.ptr > h.src_base && h.ptr != h.doc_start {
			c = byte_at(h, h.ptr - 1)
			cmd = u32(is_newline(c))
		}
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.bash
			cmd = saved.cmd
			flow = saved.flow
			array_open = saved.array_open
			decl = saved.decl
			hd_delim = saved.hd_delim
			hd_len = saved.hd_len
			hd_strip = saved.hd_strip
			joined = saved.joined
		}
		// WARNING: another lexer can use `LOWER_SCRATCH` between chunks, so
		// a second heredoc on a line that crossed a chunk end is dropped
		if i32(hd_len) > 0 {
			store32(h, LOWER_SCRATCH + 4, 0)
		}
		if i32(hd_len) < 0 {
			hd_len = bash_heredoc_body(h, 0, hd_len, 0)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Bash_Locals)^ = {cmd = cmd, flow = flow, array_open = array_open, decl = decl,
				hd_delim = hd_delim, hd_len = hd_len, hd_strip = hd_strip, joined = joined, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		if hd_len != 0 {
			// the pending heredoc body starts after this line's break, so
			// skip blanks only and consume just the LF or CRLF
			h.ptr = lex_skip_space_at(h, h.ptr)
			if h.ptr < h.end && hd_delim + hd_len <= h.ptr && is_newline(byte_at(h, h.ptr)) {
				c = byte_at(h, h.ptr)
				h.ptr += 1
				h.ptr += u32(c == '\r' && bash_byte(h, h.ptr) == '\n')
				emit_gap(h, gap, h.ptr)
				hd_len = bash_heredoc_body(h, hd_delim, hd_len, hd_strip)
				cmd = 1
				continue
			}
		}
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if lex_gap_has_break(h, gap, h.ptr) {
			cmd = u32(array_open == 0)
			joined = 0
			// `case WORD` and `for NAME` may put `in` on the next line
			flow &= ~u32(24)
			// a line break without a body - the opener was the final line
			// of a bounded range - drops the pending heredoc
			hd_len = 0
		} else {
			// the blank after `VAR=x` starts the command it prefixes (bit 3
			// of `flow`)
			if (flow & 8) != 0 {
				if gap < h.ptr {
					cmd = 1
					flow &= ~u32(8)
				}
			}
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c = byte_at(h, h.ptr)
		c2 := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		if (u32(c == '#') & ((cmd | joined) | u32(gap < h.ptr))) != 0 {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		// any token but another join - a `\` before a line break or at the
		// range end - ends the join; a run of joins such as `a \` + `\` +
		// `# c` keeps the `#` a comment
		joined &= u32(c == '\\' && (h.ptr + 1 >= h.end || is_newline(c2)))
		// a branch that leaves `arg` clears `cmd`: arguments follow
		arg: {
			if c == '\'' {
				lex_raw_string(h, '\'', true, TOKEN_STRING)
				break arg
			}
			if c == '"' {
				bash_double(h)
				break arg
			}
			if c == '`' {
				lex_string(h, '`', true, TOKEN_STRING_SPECIAL)
				break arg
			}
			p: u32
			if c == '$' {
				if c2 == '\'' {
					h.ptr += 1
					emit(h, TOKEN_STRING, lhs, h.ptr)
					lex_string(h, '\'', true, TOKEN_STRING)
					break arg
				}
				p = h.bash_arith
				// an unquoted `$(` opens a command; `$((` (which counted itself
				// into `h.bash_arith`) opens arithmetic
				cmd = bash_dollar(h, cmd) | u32(c2 == '(' && h.bash_arith == p)
				if c2 == '(' {
					flow &= ~u32(8)
					// both parens of `$((` close separately
					if array_open != 0 {
						array_open += (2 - cmd)
					}
				}
				continue
			}
			// An unquoted `\` before a line break, or as the last byte of the
			// range, joins the next line: emit it as punctuation.special and
			// consume the LF or CRLF as a gap here, so the gap scan above does
			// not see a new line and `cmd` carries over.
			// Bash joins lines before it finds a heredoc body, so after `<<EOF \`
			// the body really starts after the joined line. The delimiter
			// pointer only lives within this chunk (see `hd_delim`), so the break
			// is left for the loop head and the body starts one line early.
			// Before a letter the `\` starts a word (see below); before any
			// other byte it escapes that character.
			if c == '\\' && (!is_ident_start(c2) || c2 == '$') {
				if h.ptr + 1 >= h.end || is_newline(c2) {
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					if hd_len == 0 {
						p = lex_escape_end(h, lhs)
						emit_gap(h, h.ptr, p)
						h.ptr = p
						// `a\` + `#b` joins into the word `a#b`: only a `\` after
						// a blank or at a command position leaves a `#` that
						// comments
						joined |= (cmd | u32(gap < lhs))
					}
					continue
				}
				h.ptr = lex_escape_end(h, h.ptr)
				emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
				break arg
			}
			group: u32
			rhs: u32
			// `<<` opens a heredoc only as a redirection: `<<<` is a here-string and
			// a `<<` inside `$(( ))` is a left shift, and both fall through to the
			// operator path instead. The opener emits `<<`, blanks, and the
			// delimiter word; the rest of the line lexes normally and the body
			// is consumed at the line break (see `hd_len` above).
			if c == '<' && c2 == '<' && h.bash_arith == 0 && (h.ptr + 2 >= h.end || byte_at(h, h.ptr + 2) != '<') {
				h.ptr += 2
				p = u32(bash_byte(h, h.ptr) == '-')
				h.ptr += p
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				gap = h.ptr
				h.ptr = lex_skip_space_at(h, h.ptr)
				emit_gap(h, gap, h.ptr)
				cmd = 0
				if h.ptr >= h.end {
					continue
				}
				lhs = h.ptr
				quote := byte_at(h, h.ptr)
				if quote == '"' || quote == '\'' {
					h.ptr += 1
					rhs = h.ptr
					h.ptr = scan_find_special(h, h.ptr, h.end, quote, false, true)
					group = h.ptr - rhs
					if bash_byte(h, h.ptr) == quote {
						h.ptr += 1
					}
				} else {
					rhs = h.ptr
					for h.ptr < h.end {
						if bash_is_word_end(byte_at(h, h.ptr)) {
							break
						}
						h.ptr += 1
					}
					group = h.ptr - rhs
				}
				emit(h, TOKEN_STRING, lhs, h.ptr)
				// a third heredoc replaces the second; an empty delimiter opens none
				if hd_len != 0 {
					store32(h, LOWER_SCRATCH, rhs)
					store32(h, LOWER_SCRATCH + 4, group)
					store32(h, LOWER_SCRATCH + 8, p)
				} else {
					hd_delim = rhs
					hd_len = group
					hd_strip = p
					store32(h, LOWER_SCRATCH + 4, 0)
				}
				continue
			}
			if is_digit(c) || c == '.' && is_digit(c2) {
				lex_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				break arg
			}
			value: bool
			// a word; `$` never reaches here. A `\` reaches here only before a
			// letter: `\rm` bypasses an alias and still runs `rm`, so the word
			// keeps its `\`. The quoting also stops `\if` from being a keyword,
			// which the keyword table gets for free since `\if` misses it.
			if is_ident_start(c) {
				value = true
			} else {
				// `-`, `.`, `/` (45-47), or `~`
				value = bash_is_punct_word_start(c, c2) if c - '-' <= 2 || c == '~' else c == '\\'
			}
			if value {
				if c == '~' || c == '\\' {
					h.ptr += 1
				}
				bash_scan_word(h)
				rhs = h.ptr
				// keywords only where a command may start, or the awaited `in`;
				// among case patterns only `esac`
				group = 0
				if cmd != 0 || (flow & 4) != 0 {
					group = keyword_group(h, &bash_words, lhs, rhs)
					if group != 0 {
						if (group == 4) != ((flow & 4) != 0) || (flow & 3) == 2 && group != 3 {
							group = 0
						}
					}
				}
				hl := bash_word_hl(group)
				if decl {
					hl = TOKEN_FUNCTION_DEFINITION
					decl = false
				} else if hl == TOKEN_VARIABLE {
					p = lex_skip_space_at(h, rhs)
					if p + 1 < h.end && match_at(h, p, "()") {
						hl = TOKEN_FUNCTION_DEFINITION
					} else if cmd != 0 {
						// `\VAR=x` is quoted, so it runs as a command
						p = bash_byte(h, h.ptr)
						if p == '+' {
							p = bash_byte(h, h.ptr + 1)
						}
						if p == '=' && c != '\\' {
							flow |= 8
						} else {
							// a case pattern is never a command
							if (flow & 3) != 2 {
								hl = TOKEN_FUNCTION
							}
						}
					}
				}
				emit(h, hl, lhs, rhs)
				// what may follow: arguments after a plain word or most keywords,
				// a command after a command-list keyword (bits 1 and 9 of 0x202)
				cmd = (u32(0x202) >> (group & 31)) & 1
				if group >= 3 {
					// `esac` closes the case
					if group == 3 {
						flow &= ~u32(3)
						if flow >= 32 {
							flow -= 29
						}
					}
					// `in` arrives; after `case WORD`, patterns follow
					if group == 4 {
						flow &= ~u32(4)
						if (flow & 3) == 1 {
							flow += 1
						}
					}
					if group >= 5 {
						// `for`, `select`, and `case` await an `in`
						flow = (flow & ~u32(4)) | (4 if group <= 6 else 0)
						if group == 6 {
							if (flow & 3) == 3 {
								flow += 32
							}
							flow = (flow & ~u32(3)) | 1
						}
						// `function` names the next word; the token test keeps a
						// `function` captured as a definition from opening another
						if hl == TOKEN_KEYWORD_DECLARATION && group == 8 {
							decl = true
						}
					}
				}
				continue
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				h.ptr += 1
				p = cmd
				cmd = 0
				if c > ')' {
					// `[[`/`]]` double only when the second bracket is inside the
					// range: a bounded scan must never emit a byte the host still
					// owns
					if c2 == c {
						if c <= ']' {
							h.ptr += 1
							flow = (flow & ~u32(16)) | u32(c == '[') & p << 4
						}
					}
					// a `{` group holds commands; `{a,b}` is a brace expansion
					if c == '{' {
						cmd = u32(h.ptr >= h.end || is_space(byte_at(h, h.ptr)))
					}
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					continue
				}
				// `))` closes the innermost counted `$((` or `((`
				if h.bash_arith != 0 && c == ')' && c2 == ')' {
					h.bash_arith -= 1
				}
				if c == '(' {
					flow &= ~u32(8)
					if ((p | u32((flow & 4) != 0)) & u32(c2 == '(')) != 0 {
						// `((` at command position, or the C-style header of a
						// `for ((`, is arithmetic, where `<<` is a shift and not
						// a heredoc and `;` separates expressions
						h.ptr += 1
						h.bash_arith += 1
						flow &= ~u32(4)
						p = 0
					}
					if bash_is_array_open(h, lhs) {
						array_open = 1
					} else {
						if array_open != 0 {
							array_open += (h.ptr - lhs)
						}
						// a subshell, or the command of a `<(`/`>(` substitution
						cmd = p | u32(lhs > h.src_base && (byte_at(h, lhs - 1) | 2) == '>')
					}
				}
				if c == ')' {
					if array_open != 0 {
						array_open -= 1
					}
					// a case pattern's `)` opens its arm
					if (flow & 3) == 2 {
						flow += 1
						cmd = 1
					}
				}
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				continue
			}
			if bash_is_op(c) {
				h.ptr += 1
				// `&>`, `&>>`, `>&`, `>|` redirect: `c` becomes `>`, so no command follows
				if c == '&' && c2 == '>' || c == '>' && (c2 == '&' || c2 == '|') {
					c = '>'
					c2 = '>'
				}
				// `c2` is 0 at `h.end`, which matches neither
				if c2 == '=' || c == c2 {
					h.ptr += 1
					if bash_byte(h, h.ptr) == c {
						h.ptr += 1
					}
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				// separators start a command, except inside `(( ))`/`$(( ))`
				if (h.bash_arith | (flow & 16)) == 0 && in_set(c, {'&', ';', '|'}) {
					cmd = 1
					flow &= ~u32(28)
					// `;;`, `;&`, and `;;&` end a case arm: a pattern follows
					if (flow & 3) == 3 {
						if c == ';' && (c2 == ';' || c2 == '&') {
							flow -= 1
						}
					}
				}
				continue
			}
			h.ptr += 1
			emit(h, TOKEN_NONE, lhs, h.ptr)
		}
		cmd = 0
	}
	// a quoted word can end the chunk before a pending heredoc body starts:
	// keep its delimiter where the next chunk can read it
	if h.streaming && i32(hd_len) > 0 {
		stream_save_line_delimiter(h, hd_delim, hd_len)
		hd_delim = DELIMITER
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.bash,
			Bash_Carry{cmd = cmd, flow = flow, array_open = array_open, decl = decl, hd_delim = hd_delim, hd_len = hd_len, hd_strip = hd_strip, joined = joined})
		h.stream_depth = false
	}
}

// Resume bash-owned stream mode 12: a double-quoted string body left open
// at the previous chunk end. An expansion the chunk ended inside - a `$(`
// with `h.stream_a` parens open or a `${` waiting for its brace (`h.stream_b`) -
// finishes first, then the body continues from `h.ptr` so later `$`
// expansions still highlight. Returns 1 when the mode consumed the whole
// chunk, 0 when the language lexer should continue from `h.ptr`.
bash_stream_resume :: proc(h: ^Lexer) -> bool {
	if h.stream_a != 0 {
		h.stream_a = bash_subst_scan(h, h.stream_a)
		if h.stream_a != 0 {
			return true
		}
	}
	if h.stream_b != 0 {
		if !bash_brace_scan(h) {
			return true
		}
		h.stream_b = 0
	}
	if bash_double_body(h, h.ptr) {
		h.stream_mode = 0
		return false
	}
	return true
}
