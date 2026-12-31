// Ported from pierre/packages/highlights/src/langs/batch.wat (Apache-2.0)
#+private
package highlights

batch_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if else for in do goto call exit not exist defined errorlevel"},
	{TOKEN_KEYWORD_OPERATOR, "equ neq lss leq gtr geq"},
	{TOKEN_KEYWORD_DECLARATION, "set setlocal endlocal"},
	{TOKEN_FUNCTION,
		"echo cd chdir cls copy del dir erase md mkdir move path pause popd pushd rd ren rename " +
		"rmdir shift start title type ver verify vol assoc ftype color prompt mklink choice"},
	{TOKEN_COMMENT, "rem"},
}}

@(init, private = "file")
batch_words_init :: proc "contextless" () {
	keyword_table_init(&batch_words)
}

batch_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Percent arguments and FOR variables have no closing delimiter; environment
// and delayed expansions do. This endpoint is shared by quoted and bare text.
batch_variable_end :: proc(h: ^Lexer, lhs: u32, variables: u64) -> u32 {
	c: u32
	for_: bool
	variable_end: u32
	mark := byte_at(h, lhs)
	p := lhs + 1
	if mark == '%' {
		c = batch_byte(h, p)
		if is_digit(c) || c == '*' {
			return p + 1
		}
		if c == '%' || c == '~' {
			if c == '%' {
				for_ = true
				p += 1
			}
			if batch_byte(h, p) == '~' {
				p += 1
				for {
					c = batch_byte(h, p)
					// A search-path modifier ends at `:`, followed by one variable.
					if c == '$' {
						variable_end = 0
						p += 1
						for is_ident_continue(batch_byte(h, p)) {
							p += 1
						}
						if batch_byte(h, p) == ':' {
							p += 1
							if is_ident_continue(batch_byte(h, p)) {
								p = utf8_span_end(h, p + 1, h.end)
							}
						}
						break
					}
					if !is_digit(c) && !is_letter(c) {
						break
					}
					p += 1
					if is_digit(c) {
						break
					}
					// Prefer the last known name in a modifier run: %%~ff
					// is the full-path modifier followed by the variable f.
					if for_ && (variables & (u64(1) << (u64(c - 'A') & 63))) != 0 {
						variable_end = p
					}
					c |= ' '
					if !in_set(c, {'a', 'd', 'f', 'n', 'p', 's', 't', 'x', 'z'}) {
						break
					}
				}
			} else if is_ident_continue(batch_byte(h, p)) {
				p = utf8_span_end(h, p + 1, h.end)
			}
			return variable_end if variable_end != 0 else p
		}
	}
	for p < h.end {
		c = byte_at(h, p)
		if is_newline(c) {
			break
		}
		if c == mark {
			return p + 1
		}
		p += 1
	}
	return lhs
}

// Saved when a chunk ends and loaded when the next one starts.
Batch_Carry :: struct #packed {
	argument: u32,
	quote, label: bool,
	variables: u64,
}

// Saved when the main loop stops inside a long line.
Batch_Locals :: struct #packed {
	argument: u32,
	quote, label, stream_root: bool,
	variables: u64,
}

// Command position distinguishes REM comments and labels from echo arguments.
// A caret-newline keeps that position; an ordinary newline resets it.
hl_batch :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BAT)
	argument: u32
	quote, label: bool
	// case-sensitive FOR names seen in unmodified %%A references
	variables: u64
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Batch_Locals)^
		argument = saved.argument
		quote = saved.quote
		label = saved.label
		variables = saved.variables
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.batch
			argument = saved.argument
			quote = saved.quote
			label = saved.label
			variables = saved.variables
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Batch_Locals)^ = {argument = argument, quote = quote, label = label, variables = variables,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		if is_newline(c) {
			h.ptr = lhs + 1
			emit_gap(h, lhs, h.ptr)
			argument = 0
			quote = false
			label = false
			continue
		}
		if c == '"' {
			h.ptr = lhs + 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			quote = !quote
			argument |= 1
			continue
		}
		p: u32
		n: u32
		if c == '%' || c == '!' {
			p = batch_variable_end(h, lhs, variables)
			if p > lhs {
				if p - lhs == 3 && match_at(h, lhs, "%%") {
					n = byte_at(h, lhs + 2)
					if is_letter(n) {
						variables |= (u64(1) << (u64(n - 'A') & 63))
					}
				}
				h.ptr = p
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
				continue
			}
		}
		if quote {
			h.ptr = lhs + 1
			for h.ptr < h.end {
				p = byte_at(h, h.ptr)
				if in_set(p, {'\n', '\r', '!', '"', '%'}) {
					break
				}
				h.ptr += 1
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
			emit(h, TOKEN_STRING, lhs, h.ptr)
			continue
		}
		if is_space(c) {
			h.ptr = lex_skip_space_at(h, lhs)
			if h.ptr == lhs {
				h.ptr = lhs + 1
			}
			emit_gap(h, lhs, h.ptr)
			continue
		}
		if c == '^' {
			h.ptr = lex_escape_end(h, lhs)
			emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
			continue
		}
		if argument == 0 && c == ':' {
			lex_line_comment(h, 1, TOKEN_COMMENT if batch_byte(h, lhs + 1) == ':' else TOKEN_LABEL)
			continue
		}
		hl: u32
		if is_ident_start(c) || label && c == ':' {
			h.ptr = lhs + 1
			lex_scan_ident(h)
			// `echo` text (`argument` 3) holds no keywords
			n = 0
			hl = NONE
			if argument < 2 {
				n = lex_lower_copy(h, lhs, h.ptr, LOWER_SCRATCH)
				hl = keyword_value(h, &batch_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
			}
			if hl == TOKEN_COMMENT && argument == 0 {
				scan_to_line_end(h)
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				continue
			}
			if i32(hl) < 0 || hl == TOKEN_COMMENT {
				hl = TOKEN_VARIABLE
			}
			if label {
				hl = TOKEN_LABEL
			}
			// a four-letter word, or 0: `goto`, `call`, and `else` compare whole
			p = load32(h, LOWER_SCRATCH) if n == 4 else 0
			label = p == pack32("goto")
			argument = 3 if p == pack32("echo") else argument | 1
			if hl == TOKEN_KEYWORD_CONTROL {
				if n == 2 && match_at(h, LOWER_SCRATCH, "do") || p == pack32("call") || p == pack32("else") {
					argument = 0
				}
			}
			// CALL's :label is one argument, unlike a line-start label.
			if p == pack32("call") {
				if batch_byte(h, lex_skip_space_at(h, h.ptr)) == ':' {
					label = true
					argument = 1
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_NONE
		if in_set(c, {'(', ')'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '@', '|'}) {
			hl = TOKEN_OPERATOR
		}
		if in_set(c, {',', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'&', '(', ')', '|'}) {
			argument = 0
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.batch,
			Batch_Carry{argument = argument, quote = quote, label = label, variables = variables})
		h.stream_depth = false
	}
}
