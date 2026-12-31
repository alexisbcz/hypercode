// Ported from pierre/packages/highlights/src/langs/makefile.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `hl_makefile`. Groups 1-4 are the
// directives that may head a line; group 5 holds the built-in functions
// looked up after `$(`. `endef` shares its hash features with `endif` and
// `addprefix` with `addsuffix`, so both are matched directly.
makefile_words := Keyword_Table{groups = {
	// 1: conditionals
	{0, "ifeq ifneq ifdef ifndef else endif"},
	// 2: includes
	{0, "include sinclude -include"},
	// 3: a multi-line variable
	{0, "define"},
	// 4: variable directives, the next word is the variable
	{0, "export unexport override private undefine vpath"},
	// 5: built-in functions
	{0,
		"subst patsubst strip findstring filter filter-out sort word wordlist words firstword " +
		"lastword dir notdir suffix basename addsuffix join wildcard realpath abspath error " +
		"warning info shell origin flavor foreach if or and call eval value file let"},
}}

@(init, private = "file")
makefile_words_init :: proc "contextless" () {
	keyword_table_init(&makefile_words)
}

// Whether [lhs,rhs) spells the 5-byte `endef`; the table cannot hold it
make_is_endef :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	return rhs - lhs == 5 && match_at(h, lhs, "ende") && byte_at(h, lhs + 4) == 'f'
}

// Whether `c` ends a word: blanks, line breaks (TAB through CR, as in
// `is_space`), and the punctuation that separates targets, variables, and
// values
make_is_word_end :: proc(c: u32) -> bool {
	return in_set(c,
		{'\x00', '\t', '\n', '', '', '\r', ' ', '"', '#', '$', '\'', '(', ')', ',', ':', ';', '=', '\\', '|'})
}

// Advance `h.ptr` over a word: any bytes until a word end, except that a
// `+`, `?`, or `!` right before `=` is the assignment operator's. Word
// ends are ASCII, so UTF-8 bytes step one at a time and stay in the word.
make_scan_word :: proc(h: ^Lexer) {
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if make_is_word_end(c) {
			break
		}
		if in_set(c, {'!', '+', '?'}) && byte_in_range(h, h.ptr + 1) == '=' {
			break
		}
		h.ptr += 1
	}
}

// Whether a target-specific assignment follows a rule's `:` at `p`:
// blanks, a variable name, blanks, and `=`, `:=`, `::=`, `+=`, `?=`, or
// `!=` (`debug: CFLAGS += -g`). Only the first word is examined, so
// ordinary prerequisite lists cost a few bytes and a substitution
// reference such as `$(SRCS:.c=.o)` never looks like one.
make_target_var :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	c: u32
	p = lex_skip_space_at(h, p)
	q := p
	for q < h.end {
		c = byte_at(h, q)
		if !is_ident_continue(c) && c != '-' && c != '.' {
			break
		}
		q += 1
	}
	if q == p {
		return false
	}
	q = lex_skip_space_at(h, q)
	c = byte_in_range(h, q)
	if in_set(c, {'!', '+', '?'}) {
		q += 1
	}
	if c == ':' {
		q += 1
		if byte_in_range(h, q) == ':' {
			q += 1
		}
	}
	return byte_in_range(h, q) == '='
}

// Classify the logical line starting at `p` by its first unbracketed
// separator: 1 for a rule - a `:` that is not `:=` or `::=` - 2 for an
// assignment, 3 for a rule whose prerequisite list is a target-specific
// assignment (see `make_target_var`), 0 for none. `$(...)` and `${...}`
// groups are skipped so a `:` inside a reference does not make a rule.
// The scan never crosses a line break or a comment.
make_line_kind :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	depth, open, close: u32
	for p < h.end {
		c := byte_at(h, p)
		if in_set(c, {'\n', '\r', '#'}) {
			break
		}
		if depth != 0 {
			if c == open {
				depth += 1
			}
			if c == close {
				depth -= 1
			}
			p += 1
			continue
		}
		if c == '$' {
			open = byte_in_range(h, p + 1)
			if open == '(' || open == '{' {
				close = ')' if open == '(' else '}'
				depth = 1
				p += 2
				continue
			}
		}
		if c == '=' {
			return 2
		}
		if c == ':' {
			p += 1
			c = byte_in_range(h, p)
			if c == ':' {
				p += 1
				c = byte_in_range(h, p)
			}
			if c == '=' {
				return 2
			}
			return 3 if make_target_var(h, p) else 1
		}
		p += 1
	}
	return 0
}

// Emit the reference or escape whose `$` sits at `h.ptr`. `$(name)` and
// `${name}` are references: the opener and closer are punctuation, a
// built-in function name is a function and any other head word a
// variable; the rest of the body is plain text with nested `$` forms and
// `,` argument separators, which recurses. `$@`, `$<`, and the other
// automatic variables - also `$(@D)` - are variable.special, `x` is a
// one-letter variable, and `$$` passes a dollar to the shell, so a name
// after it is a shell variable. A body never crosses a line break, so a
// whole-buffer run and a line-fed stream agree. `nest` counts the enclosing
// references: past 64 levels a nested `$` stays plain text, so a line of
// thousands of `$(` cannot exhaust the call stack.
make_dollar :: proc(h: ^Lexer, nest: u32) {
	hl, depth: u32
	lhs := h.ptr
	c := byte_in_range(h, h.ptr + 1)
	h.ptr = lhs + 2
	// a reference continues below; the other forms emit [`lhs`,`h.ptr`) as `hl`
	ref: {
		emit_block: {
			hl = TOKEN_VARIABLE
			if c == '$' {
				if is_name_start(byte_at(h, h.ptr)) {
					scan_ident_run(h, '_')
				}
				break emit_block
			}
			if c == '(' || c == '{' {
				break ref
			}
			if in_set(c, {'%', '*', '+', '<', '?', '@', '^', '|'}) {
				hl = TOKEN_VARIABLE_SPECIAL
				break emit_block
			}
			if is_name_start(c) {
				h.ptr = utf8_span_end(h, h.ptr, h.end)
			} else {
				h.ptr = lhs + 1
				hl = TOKEN_NONE
			}
		}
		emit(h, hl, lhs, h.ptr)
		return
	}
	open := c
	close: u32 = ')' if c == '(' else '}'
	emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
	lhs = h.ptr
	h.ptr = lex_skip_space_at(h, h.ptr)
	emit_gap(h, lhs, h.ptr)
	lhs = h.ptr
	c = byte_in_range(h, h.ptr)
	// the head: an automatic variable with its D/F modifier, or a word
	if in_set(c, {'%', '*', '+', '<', '?', '@', '^', '|'}) {
		h.ptr += 1
		// `D` and `F` differ only in bit 1
		if (byte_in_range(h, h.ptr) | 2) == 'F' {
			h.ptr += 1
		}
		emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
	} else {
		scan_ident_run(h, '-')
		rhs := h.ptr
		if rhs > lhs {
			p := lex_skip_space_at(h, rhs)
			// `addprefix` cannot sit in the table beside `addsuffix`
			if byte_in_range(h, p) != close && (keyword_group(h, &makefile_words, lhs, rhs) == 5 ||
				rhs - lhs == 9 && match_at(h, lhs, "addprefi") && byte_at(h, lhs + 8) == 'x') {
				emit(h, TOKEN_FUNCTION, lhs, rhs)
			} else {
				emit(h, TOKEN_VARIABLE, lhs, rhs)
			}
		}
	}
	// the body up to the balancing closer: nested references, argument
	// separators, and plain runs
	lhs = h.ptr
	for h.ptr < h.end {
		c = byte_at(h, h.ptr)
		if is_newline(c) {
			break
		}
		// a top-level `,` (punctuation.delimiter) or the closer (`hl`)
		mark: {
			if c == '$' && nest < 64 {
				emit(h, TOKEN_NONE, lhs, h.ptr)
				make_dollar(h, nest + 1)
				lhs = h.ptr
				continue
			}
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c == ',' && depth == 0 {
				break mark
			}
			if c == open {
				depth += 1
			}
			if c == close {
				hl = TOKEN_PUNCTUATION_SPECIAL
				if depth == 0 {
					break mark
				}
				depth -= 1
			}
			h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
			continue
		}
		emit(h, TOKEN_NONE, lhs, h.ptr)
		lhs = h.ptr
		h.ptr += 1
		emit(h, hl, lhs, h.ptr)
		lhs = h.ptr
		if hl == TOKEN_PUNCTUATION_DELIMITER {
			continue
		}
		return
	}
	emit(h, TOKEN_NONE, lhs, h.ptr)
}

// A double-quoted string in a recipe: `$` references keep their meaning
// inside it and `\` escapes the next byte. It ends at the quote or the
// line break. Returns 1 when an escaped line break ends at `h.end`: the
// string continues in the next chunk, resumed with `resume` (no quote).
make_quoted :: proc(h: ^Lexer, resume: bool) -> bool {
	status: bool
	seg := h.ptr
	h.ptr += u32(!resume)
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if is_newline(c) {
			break
		}
		if c == '"' {
			h.ptr += 1
			break
		}
		if c == '\\' {
			status = string_escape_at(h, seg)
			seg = h.ptr
			continue
		}
		if c == '$' {
			emit(h, TOKEN_STRING, seg, h.ptr)
			make_dollar(h, 0)
			seg = h.ptr
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status
}

make_is_shell_op :: proc(c: u32) -> bool {
	return in_set(c, {'&', ';', '<', '>', '|'})
}

// Saved when a chunk ends and loaded when the next one starts.
Makefile_Carry :: struct #packed {
	line_head, mode, prefix: u32,
	targets, expect_var, cmd_head, in_rule, define: bool,
}

// Saved when the main loop stops inside a long line.
Makefile_Locals :: struct #packed {
	line_head, mode, prefix: u32,
	targets, expect_var, cmd_head, in_rule, define, stream_root: bool,
}

// A makefile is line-oriented. `line_head` is 1 until the first token of a
// line, where the line is classified into `mode`: 1 a recipe (a TAB-led
// line under a rule, or the text after a rule's `;`), 2 an assignment, 3
// a rule, 4 a directive or other plain line, 5 a line of a `define`
// body, 6 a rule whose `:` leads into a target-specific assignment
// (mode 2 after the `:`). `targets` is 1 over the target words of a rule
// until its `:`, `expect_var` over the name of an assignment or variable
// directive, and `cmd_head` over the command word of a recipe. `in_rule` is 1
// after a rule line and its recipe, so a TAB still opens a recipe;
// `define` is 1 inside `define` ... `endef`. A `\` before the line break
// joins the next line, keeping the mode (7 inside a recipe string).
// `prefix` is the `.RECIPEPREFIX` byte xor TAB. All are checkpointed.
hl_makefile :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MAKE)
	lhs, hl, line_head, mode: u32
	targets, expect_var, cmd_head, in_rule, define: bool
	prefix: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Makefile_Locals)^
		line_head = saved.line_head
		mode = saved.mode
		targets = saved.targets
		expect_var = saved.expect_var
		cmd_head = saved.cmd_head
		in_rule = saved.in_rule
		define = saved.define
		prefix = saved.prefix
		stream_root = saved.stream_root
	} else {
		line_head = 1
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.makefile
			line_head = saved.line_head
			mode = saved.mode
			targets = saved.targets
			expect_var = saved.expect_var
			cmd_head = saved.cmd_head
			in_rule = saved.in_rule
			define = saved.define
			prefix = saved.prefix
		}
		if mode == 7 {
			mode = 1
			if make_quoted(h, true) {
				mode = 7
			}
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Makefile_Locals)^ = {line_head = line_head, mode = mode, targets = targets,
				expect_var = expect_var, cmd_head = cmd_head, in_rule = in_rule, define = define, prefix = prefix,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// a branch to `emit` emits [`lhs`,`h.ptr`) as `hl`
		emit_block: {
			gap := h.ptr
			scan_whitespace(h)
			// the gap crossed a line break when a CR or LF sits in it: `p` stops
			// after the last one - the line's first byte - or at `gap`. Gaps are
			// usually 0-1 bytes, so a scalar scan back from `h.ptr` beats a SIMD
			// search forward.
			p := h.ptr
			c: u32
			for p > gap {
				c = byte_at(h, p - 1)
				if is_newline(c) {
					break
				}
				p -= 1
			}
			if p > gap {
				line_head = 1
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c = byte_at(h, h.ptr)
			c2 := byte_in_range(h, h.ptr + 1)
			rhs: u32
			if line_head != 0 {
				// `gap` is free here: it keeps 2 when an `else` started the line
				gap = line_head
				line_head = 0
				mode = 4
				targets = false
				expect_var = false
				cmd_head = false
				if c == '#' {
					lex_line_comment(h, 1, TOKEN_COMMENT)
					continue
				}
				// the line's first byte: after the last break in the gap, or the
				// gap start when the chunk began this line (see the gap scan)
				rhs = p
				if c == (prefix ~ 9) if prefix != 0 else rhs < h.ptr && byte_at(h, rhs) == '\t' {
					// a TAB-led line is a recipe under a rule and a body line
					// inside a define
					if in_rule {
						mode = 1
						cmd_head = true
						if prefix != 0 {
							h.ptr += 1
							hl = TOKEN_NONE
							break emit_block
						}
					}
					if define {
						mode = 5
					}
				}
				if mode != 1 {
					kind := make_line_kind(h, h.ptr)
					if define {
						mode = 5
						make_scan_word(h)
						if make_is_endef(h, lhs, h.ptr) {
							emit(h, TOKEN_KEYWORD, lhs, h.ptr)
							define = false
						} else {
							h.ptr = lhs
						}
						if h.ptr > lhs {
							continue
						}
					} else {
						in_rule = kind == 1
						if kind == 1 {
							mode = 3
							targets = true
						}
						if kind == 3 {
							mode = 6
							targets = true
						}
						if kind == 2 {
							mode = 2
							expect_var = true
						}
						// a directive word heads the line
						if is_ident_start(c) || c == '-' {
							make_scan_word(h)
							g := keyword_group(h, &makefile_words, lhs, h.ptr)
							if g >= 1 && g <= 4 {
								hl = TOKEN_KEYWORD_CONTROL if g == 1 else (TOKEN_KEYWORD_IMPORT if g == 2 else TOKEN_KEYWORD)
								in_rule = false
								targets = false
								if g >= 3 {
									expect_var = true
									if mode != 2 {
										mode = 4
									}
								}
								if g == 3 {
									define = true
								}
								// `else ifeq (...)`: the next word heads the line,
								// once per line so `else else ...` stays linear
								if h.ptr - lhs == 4 && match_at(h, lhs, "else") {
									line_head = 0 if gap == 2 else 2
								}
								break emit_block
							}
							if make_is_endef(h, lhs, h.ptr) {
								hl = TOKEN_KEYWORD
								break emit_block
							}
							h.ptr = lhs
						}
					}
				}
			}
			// `\` before the line break continues the logical line; the break
			// is consumed here so the gap scan above does not start a new line
			if c == '\\' {
				if docker_line_join(h) {
					continue
				}
				// `\#` is a literal `#`, not a comment
				if c2 == '#' {
					h.ptr += 2
					hl = TOKEN_STRING_ESCAPE
					break emit_block
				}
				h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
				hl = TOKEN_NONE
				break emit_block
			}
			if c == '#' && (mode != 1 || h.ptr > gap) {
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			if c == '$' {
				make_dollar(h, 0)
				cmd_head = false
				expect_var = false
				continue
			}
			// the assignment operator: `=`, `:=`, `::=`, `?=`, `+=`, `!=`
			if mode == 2 {
				if c == '=' ||
					in_set(c, {'!', '+', ':', '?'}) && (c2 == '=' || c2 == ':' && byte_in_range(h, h.ptr + 2) == '=') {
					h.ptr += 1
					for byte_in_range(h, h.ptr) == ':' {
						h.ptr += 1
					}
					if byte_in_range(h, h.ptr) == '=' {
						h.ptr += 1
					}
					hl = TOKEN_OPERATOR
					expect_var = false
					break emit_block
				}
			}
			// a rule's separator, order-only bar, and inline recipe
			if mode == 3 || mode == 6 {
				if c == ':' || c == '&' {
					h.ptr += 1
					if byte_in_range(h, h.ptr) == ':' {
						h.ptr += 1
					}
					hl = TOKEN_PUNCTUATION_DELIMITER
					targets = false
					// a target-specific assignment follows its rule's `:`
					if mode == 6 {
						mode = 2
						expect_var = true
					}
					break emit_block
				}
				if c == '|' {
					h.ptr += 1
					hl = TOKEN_OPERATOR
					break emit_block
				}
				if c == ';' {
					h.ptr += 1
					hl = TOKEN_PUNCTUATION_DELIMITER
					mode = 1
					cmd_head = true
					break emit_block
				}
			}
			// recipe text is shell: strings, operators, and command words
			if mode == 1 {
				if in_set(c, {'+', '-', '@'}) && cmd_head {
					h.ptr += 1
					hl = TOKEN_OPERATOR
					break emit_block
				}
				if c == '\'' {
					lex_raw_string(h, '\'', false, TOKEN_STRING)
					cmd_head = false
					continue
				}
				if c == '"' {
					if make_quoted(h, false) {
						mode = 7
					}
					cmd_head = false
					continue
				}
				if make_is_shell_op(c) {
					for make_is_shell_op(byte_in_range(h, h.ptr)) {
						h.ptr += 1
					}
					hl = TOKEN_OPERATOR
					if in_set(c, {'&', ';', '|'}) {
						cmd_head = true
					}
					break emit_block
				}
				if in_set(c, {'(', ')'}) {
					h.ptr += 1
					hl = TOKEN_PUNCTUATION_BRACKET
					break emit_block
				}
			}
			if in_set(c, {'(', ')', ','}) {
				h.ptr += 1
				hl = TOKEN_PUNCTUATION_DELIMITER if c == ',' else TOKEN_PUNCTUATION_BRACKET
				break emit_block
			}
			// a word: target, variable name, command, or plain text
			if !make_is_word_end(c) {
				make_scan_word(h)
				if h.ptr == lhs {
					h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
				}
				rhs = h.ptr
				hl = TOKEN_NONE
				if expect_var {
					hl = TOKEN_VARIABLE
					expect_var = false
					if rhs - lhs == 13 && match_at(h, lhs, ".RECIPEPREFIX") {
						p = lex_skip_space_at(h, rhs)
						for {
							c2 = byte_in_range(h, p)
							if !in_set(c2, {'!', '+', ':', '?'}) {
								break
							}
							p += 1
						}
						if byte_in_range(h, p) == '=' {
							p += 1
						}
						p = byte_in_range(h, lex_skip_space_at(h, p))
						prefix = p ~ '\t' if p > ' ' else 0
					}
				} else if targets {
					// `.PHONY` and the other special targets
					hl = TOKEN_KEYWORD if c == '.' && is_upper(c2) else TOKEN_FUNCTION
				} else if mode == 1 && cmd_head {
					hl = TOKEN_FUNCTION
					cmd_head = false
				} else if mode == 1 && is_digit(c) && !is_ident_continue(byte_in_range(h, rhs)) {
					h.ptr = lhs
					lex_scan_number(h)
					if h.ptr == rhs {
						hl = TOKEN_NUMBER
					} else {
						h.ptr = rhs
					}
				}
				break emit_block
			}
			h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
			hl = TOKEN_NONE
			cmd_head = false
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.makefile,
			Makefile_Carry{line_head = line_head, mode = mode, targets = targets, expect_var = expect_var, cmd_head = cmd_head, in_rule = in_rule, define = define, prefix = prefix})
		h.stream_depth = false
	}
}
