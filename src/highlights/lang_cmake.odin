// Ported from pierre/packages/highlights/src/langs/cmake.wat (Apache-2.0)
#+private
package highlights

// Commands are case-insensitive, so groups 1-3 hold lowercase command
// names that `cmake_command_group` probes with a lowercased copy of the word.
// Groups 4 and 5 are uppercase argument words matched exactly: the
// operators of a condition and the boolean constants. Group order is the
// dispatch order in `hl_cmake`.
cmake_words := Keyword_Table{groups = {
	// 1: flow control
	{0,
		"if elseif else endif foreach endforeach while endwhile break continue return function " +
		"endfunction macro endmacro block endblock"},
	// 2: bringing in modules, packages, and directories
	{0,
		"include find_package add_subdirectory include_directories find_library find_program " +
		"find_path find_file include_guard"},
	// 3: the first argument names a variable
	{0, "set unset option"},
	// 4: condition operators
	{0,
		"AND OR NOT EQUAL LESS GREATER LESS_EQUAL GREATER_EQUAL STREQUAL STRLESS STRGREATER " +
		"VERSION_LESS VERSION_GREATER VERSION_EQUAL VERSION_LESS_EQUAL VERSION_GREATER_EQUAL " +
		"MATCHES DEFINED EXISTS COMMAND POLICY TARGET TEST IS_DIRECTORY IS_ABSOLUTE IS_SYMLINK " +
		"IS_NEWER_THAN IN_LIST PATH_EQUAL"},
	// 5: boolean constants
	{0, "ON OFF TRUE FALSE YES NO IGNORE NOTFOUND"},
}}

@(init, private = "file")
cmake_words_init :: proc "contextless" () {
	keyword_table_init(&cmake_words)
}

cmake_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// The table group of the command word [lhs,rhs) compared
// case-insensitively; the lowercase copy stays in the scratch slot for
// `cmake_is_condition`.
cmake_command_group :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	return keyword_group(h, &cmake_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
}

// Whether the `n`-byte lowercased command in the scratch slot is one of
// the condition commands - if, elseif, while - whose arguments carry the
// operator words.
cmake_is_condition :: proc(h: ^Lexer, n: u32) -> bool {
	if n == 2 {
		return match_at(h, LOWER_SCRATCH, "if")
	}
	if n == 5 {
		return match_at(h, LOWER_SCRATCH, "whil") && byte_at(h, LOWER_SCRATCH + 4) == 'e'
	}
	if n == 6 {
		return match_at(h, LOWER_SCRATCH, "else") && match_at(h, LOWER_SCRATCH + 4, "if")
	}
	return false
}

// The number of `=` between the brackets of a `[=*[` opener at `p`, or -1
// when the bytes there do not open a bracket comment or argument.
cmake_bracket_equals :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	n: u32
	p += 1
	for cmake_byte(h, p) == '=' {
		p += 1
		n += 1
	}
	if cmake_byte(h, p) != '[' || n > 30 {
		return NONE
	}
	return n
}

// Emit the bracket body whose `[=*[` opener with `n` equals signs sits at
// `h.ptr` as `hl`. The closer `]=*]` is built in the stream delimiter slot and
// found with the shared fixed-delimiter scan, which also checkpoints an
// unterminated body so the next chunk keeps looking for it.
cmake_bracket_body :: proc(h: ^Lexer, n, hl: u32) {
	lhs := h.ptr
	h.ptr += n + 2
	emit(h, hl, lhs, h.ptr)
	store8(h, DELIMITER, ']')
	fill_bytes(h, DELIMITER + 1, '=', n)
	store8(h, DELIMITER + 1 + n, ']')
	h.stream_a = n + 2
	h.stream_hl = hl
	if stream_resume_fixed(h) {
		stream_set_fixed(h, DELIMITER, n + 2, hl)
	} else {
		h.stream_a = 0
		h.stream_hl = 0
	}
}

// Whether the `$` at `p` opens a `${name}`, `env`{name}`, or `cache`{name}`
// reference or a `$<...>` generator expression.
cmake_is_ref_open :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	c: u32
	p += 1
	for {
		c = cmake_byte(h, p)
		if !is_upper(c) {
			break
		}
		p += 1
	}
	return c == '{' || c == '<'
}

// Emit the reference opening at `h.ptr`: `${name}`, `env`{name}`, and
// `cache`{name}` as one variable through the brace balancing the opener,
// a `$<...>` generator expression as string.special through the
// balancing `>`. Neither crosses a line break, so a whole-buffer run and a
// line-fed stream agree; an unbalanced reference ends at the break.
cmake_reference :: proc(h: ^Lexer) {
	depth: u32
	lhs := h.ptr
	h.ptr += 1
	for is_upper(cmake_byte(h, h.ptr)) {
		h.ptr += 1
	}
	open := cmake_byte(h, h.ptr)
	close: u32 = '>' if open == '<' else '}'
	hl := TOKEN_STRING_SPECIAL if open == '<' else TOKEN_VARIABLE
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if is_newline(c) {
			break
		}
		h.ptr += 1
		if c == open {
			depth += 1
		}
		if c == close {
			depth -= 1
			if depth == 0 {
				break
			}
		}
	}
	emit(h, hl, lhs, h.ptr)
}

// Scan a quoted argument body from `h.ptr` with the bytes since `seg` still
// unemitted. Backslash escapes and `${...}` references are emitted
// separately, and the body may span lines. Returns 1 past the closing
// quote and 0 when the body stops at `h.end`.
cmake_quoted_body :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	for {
		p := scan_find3(h, h.ptr, '"', '\\', '$')
		if p >= h.end {
			h.ptr = h.end
			break
		}
		h.ptr = p
		c := byte_at(h, p)
		if c == '"' {
			h.ptr = p + 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return true
		}
		if c == '\\' {
			emit(h, TOKEN_STRING, seg, p)
			e := lex_escape_end(h, p)
			emit(h, TOKEN_STRING_ESCAPE, p, e)
			h.ptr = e
			seg = e
			continue
		}
		if cmake_is_ref_open(h, p) {
			emit(h, TOKEN_STRING, seg, p)
			cmake_reference(h)
			seg = h.ptr
			continue
		}
		h.ptr = p + 1
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

// An unquoted argument or command word runs over identifier bytes and the
// path and target punctuation `+`, `-`, `.`, `/`, and `:`. A `$` ends it
// so a glued reference lexes on its own.
cmake_is_word_byte :: proc(c: u32) -> bool {
	return c != '$' && (is_ident_continue(c) || in_set(c, {'+', '-', '.', '/', ':'}))
}

cmake_scan_word :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '-')
		if h.ptr >= h.end {
			break
		}
		if !cmake_is_word_byte(byte_at(h, h.ptr)) {
			break
		}
		h.ptr += 1
	}
}

// Saved when a chunk ends and loaded when the next one starts.
Cmake_Carry :: struct #packed {
	depth: u32,
	cond, set_var, str_open: bool,
}

// Saved when the main loop stops inside a long line.
Cmake_Locals :: struct #packed {
	depth: u32,
	cond, set_var, str_open, stream_root: bool,
}

// `depth` counts open parentheses: a word at depth zero is a command, a
// deeper one an argument. `cond` is 1 inside the arguments of if, elseif,
// or while, where the uppercase operator words apply; `set_var` is 1 right
// after `set(`, `unset(`, or `option(`, whose first argument names a
// variable. `str_open` is 1 while a quoted argument continues past a chunk
// boundary. All are checkpointed.
hl_cmake :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CMAKE)
	depth: u32
	cond, set_var, str_open, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Cmake_Locals)^
		depth = saved.depth
		cond = saved.cond
		set_var = saved.set_var
		str_open = saved.str_open
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.cmake
			depth = saved.depth
			cond = saved.cond
			set_var = saved.set_var
			str_open = saved.str_open
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Cmake_Locals)^ = {depth = depth, cond = cond, set_var = set_var, str_open = str_open,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// a quoted argument left open by the previous chunk
		if str_open {
			if h.ptr >= h.end {
				break
			}
			if cmake_quoted_body(h, h.ptr) {
				str_open = false
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := cmake_byte(h, h.ptr + 1)
		n: u32
		// `#[[ ... ]]` bracket comments span lines; any other `#` comments
		// out the rest of the line
		if c == '#' {
			n = NONE
			if c2 == '[' {
				n = cmake_bracket_equals(h, h.ptr + 1)
			}
			if i32(n) >= 0 {
				h.ptr += 1
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				cmake_bracket_body(h, n, TOKEN_COMMENT)
			} else {
				lex_line_comment(h, 1, TOKEN_COMMENT)
			}
			continue
		}
		// `[[ ... ]]` bracket arguments are verbatim strings
		if c == '[' {
			n = cmake_bracket_equals(h, h.ptr)
			if i32(n) >= 0 {
				cmake_bracket_body(h, n, TOKEN_STRING)
				set_var = false
				continue
			}
		}
		if c == '"' {
			h.ptr += 1
			if !cmake_quoted_body(h, lhs) {
				str_open = true
			}
			set_var = false
			continue
		}
		if c == '$' && cmake_is_ref_open(h, h.ptr) {
			cmake_reference(h)
			set_var = false
			continue
		}
		// unquoted arguments take escapes too: `-DNAME=\"v\"` must not open
		// a quoted argument at the escaped quote
		if c == '\\' {
			h.ptr = lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
			continue
		}
		if c == '(' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			depth += 1
			continue
		}
		if c == ')' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if depth != 0 {
				depth -= 1
			}
			if depth == 0 {
				cond = false
				set_var = false
			}
			continue
		}
		if c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// a number stands alone: `3.16`, `17`; digits that lead into a name
		// such as `2d.cpp` belong to the word
		if is_digit(c) {
			lex_scan_number(h)
			if !cmake_is_word_byte(cmake_byte(h, h.ptr)) {
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				set_var = false
				continue
			}
			h.ptr = lhs
		}
		if cmake_is_word_byte(c) {
			cmake_scan_word(h)
			rhs := h.ptr
			g: u32
			hl: u32
			if depth == 0 {
				g = cmake_command_group(h, lhs, rhs)
				cond = cmake_is_condition(h, rhs - lhs)
				set_var = g == 3
				hl = TOKEN_KEYWORD_CONTROL if g == 1 else (TOKEN_KEYWORD_IMPORT if g == 2 else TOKEN_FUNCTION)
			} else {
				if cmake_byte(h, rhs) == '{' && (rhs - lhs == 3 && match_at(h, lhs, "ENV") ||
					rhs - lhs == 5 && match_at(h, lhs, "CACH") && byte_at(h, lhs + 4) == 'E') {
					h.ptr = lhs
					cmake_reference(h)
					set_var = false
					continue
				}
				g = keyword_group(h, &cmake_words, lhs, rhs)
				hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_NONE
				if set_var {
					hl = TOKEN_VARIABLE
				}
				if g == 4 && cond {
					hl = TOKEN_KEYWORD_OPERATOR
				}
				if g == 5 {
					hl = TOKEN_BOOLEAN
				}
				set_var = false
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.cmake,
			Cmake_Carry{depth = depth, cond = cond, set_var = set_var, str_open = str_open})
		h.stream_depth = false
	}
}
