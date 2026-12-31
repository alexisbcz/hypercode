// Ported from pierre/packages/highlights/src/langs/viml.wat (Apache-2.0)
#+private
package highlights

// Positions where a word counts: 256 at a command start, 512 after an operand,
// 1024 where an operand is expected. From bit 11, the next state: 0-5 a `st`
// value, 6 a function header, 7 a command with several expressions, 8 a
// `catch` that may take a `/pattern/`.
viml_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL + 2304, "if elseif while for return throw"},
	{TOKEN_KEYWORD_CONTROL + 4352, "else endif endfor endwhile try finally endtry break continue"},
	{TOKEN_KEYWORD_CONTROL + 16640, "catch"},
	{TOKEN_KEYWORD_DECLARATION + 12544, "function func fun def"},
	{TOKEN_KEYWORD_DECLARATION + 4352, "endfunction endfunc endf enddef"},
	{TOKEN_KEYWORD_DECLARATION + 2304, "let const var final unlet"},
	{TOKEN_KEYWORD + 2304, "call eval"},
	{TOKEN_KEYWORD + 14592, "echo echom echomsg echoerr echon execute exe"},
	{TOKEN_KEYWORD + 8448, "set setlocal setglobal setl"},
	{TOKEN_KEYWORD + 6400,
		"map nmap vmap xmap imap cmap omap noremap nnoremap vnoremap xnoremap inoremap cnoremap " +
		"onoremap tnoremap unmap nunmap normal norm"},
	{TOKEN_KEYWORD + 10496, "autocmd au augroup aug command com syntax syn highlight hi colorscheme filetype"},
	{TOKEN_KEYWORD_IMPORT + 10496, "source runtime packadd import export"},
	{TOKEN_KEYWORD_IMPORT + 4352, "vim9script finish"},
	{TOKEN_KEYWORD + 256, "silent noautocmd keepjumps vertical botright"},
	{TOKEN_KEYWORD_OPERATOR + 2560, "is isnot in"},
	{TOKEN_KEYWORD + 4608, "abort range closure"},
	{TOKEN_KEYWORD + 5632, "dict"},
	{TOKEN_TYPE + 1024, "list"},
	{TOKEN_BOOLEAN + 1024, "true false"},
	{TOKEN_CONSTANT_BUILTIN + 1024, "null"},
}}

@(init, private = "file")
viml_words_init :: proc "contextless" () {
	keyword_table_init(&viml_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Viml_Carry :: struct #packed {
	st, fn: u32,
	bol, multi: bool,
}

// Saved when the main loop stops inside a long line.
Viml_Locals :: struct #packed {
	st, fn: u32,
	bol, multi, stream_root: bool,
}

// `st`: 0 at a command start, 1 before an operand, 2 after an operand, 3 in
// mapping keys, 4 among `set` options, 5 among command words. A `"` opens a
// string before an operand or in a `multi` command, else a comment. `bol`: a `\`
// before a line's first token continues the line. `fn`: 1 after `function`, 2
// in its parameters.
hl_viml :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_VIML)
	lhs, hl, st: u32
	bol: bool
	fn: u32
	multi, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Viml_Locals)^
		st = saved.st
		bol = saved.bol
		fn = saved.fn
		multi = saved.multi
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.viml
			st = saved.st
			bol = saved.bol
			fn = saved.fn
			multi = saved.multi
		}
	}
	next: for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Viml_Locals)^ = {st = st, bol = bol, fn = fn, multi = multi, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails: `value_tok` leaves an operand, `op_tok` expects one, and
		// `tok` emits [`lhs`,`h.ptr`) as `hl`
		tok: {
			op_tok: {
				value_tok: {
					gap := h.ptr
					scan_whitespace(h)
					if lex_gap_has_break(h, gap, h.ptr) {
						bol = true
					}
					emit_gap(h, gap, h.ptr)
					if h.ptr >= h.end {
						break
					}
					lhs = h.ptr
					c := byte_at(h, lhs)
					c2 := byte_in_range(h, lhs + 1)
					if bol {
						bol = false
						// a line-start `"` is a comment, also between continuation lines
						if c == '"' {
							lex_line_comment(h, 1, TOKEN_COMMENT)
							continue
						}
						if c == '\\' {
							h.ptr = lhs + 1
							hl = TOKEN_PUNCTUATION_SPECIAL
							break tok
						}
						st = 0
						fn = 0
						multi = false
					}
					if c == '"' {
						if st == 1 || multi {
							lex_string(h, '"', false, TOKEN_STRING)
							st = 2
							continue
						}
						if st != 3 {
							lex_line_comment(h, 1, TOKEN_COMMENT)
							continue
						}
					}
					// a Vim9 `#` comment starts a token where no operand is expected
					if c == '#' && st != 1 && st != 3 {
						lex_line_comment(h, 1, TOKEN_COMMENT)
						continue
					}
					h.ptr = lhs + 1
					if c == '|' && c2 != '|' {
						st = 0
						multi = false
						hl = TOKEN_PUNCTUATION_DELIMITER
						break tok
					}
					v: u32
					if c == '<' {
						scan_ident_run(h, '-')
						if h.ptr > lhs + 1 && byte_in_range(h, h.ptr) == '>' {
							h.ptr += 1
							hl = TOKEN_CONSTANT_BUILTIN
							if lhs >= h.src_base + 4 {
								v = load32(h, lhs - 4)
								if (v == pack32("list") || v == pack32("dict")) && (lhs == h.src_base + 4 ||
									!is_ident_continue(byte_at(h, lhs - 5))) {
									hl = TOKEN_TYPE
								}
							}
							break tok
						}
						h.ptr = lhs + 1
					}
					if st == 3 {
						for {
							v = byte_in_range(h, h.ptr)
							if v == 0 || is_space(v) {
								break
							}
							if v == '<' || v == '|' {
								break
							}
							h.ptr += 1
						}
						hl = TOKEN_NONE
						break tok
					}
					if c == '\'' {
						h.ptr = lhs
						vhdl_quoted(h, '\'', TOKEN_STRING)
						if st < 3 {
							st = 2
						}
						continue
					}
					hl = TOKEN_NONE
					v = u32(is_ident_start(c2))
					if st != 2 {
						if (u32(c == '&') & v) != 0 {
							scan_ident_run(h, ':')
							hl = TOKEN_PROPERTY
						}
						if c == '@' && c2 != 0 && !is_space(c2) {
							h.ptr = utf8_span_end(h, lhs + 2, h.end)
							hl = TOKEN_VARIABLE_SPECIAL
						}
					}
					if (u32(c == '$') & v) != 0 {
						scan_ident_run(h, '_')
						hl = TOKEN_VARIABLE_SPECIAL
					}
					if hl != 0 {
						break value_tok
					}
					if is_ident_start(c) && c != '$' {
						// bit n of the mask is the scope letter `a` + n
						v = NONE
						if c2 == ':' && is_lower(c) && ((u32(0x006c0843) >> ((c - 'a') & 31)) & 1) != 0 {
							if is_ident_continue(byte_in_range(h, lhs + 2)) {
								h.ptr = lhs + 2
								v = ~u32(1)
							}
						}
						scan_ident_run(h, '#')
						c2 = byte_in_range(h, h.ptr)
						hl = TOKEN_VARIABLE
						if v == ~u32(1) {
							if c == 'a' {
								hl = TOKEN_VARIABLE_PARAMETER
							}
							if c == 'v' {
								hl = TOKEN_VARIABLE_SPECIAL
							}
						} else {
							v = keyword_value(h, &viml_words, lhs, h.ptr)
							if (v & (256 if st == 0 ||
								st == 5 else (512 if st == 2 else (1024 if st == 1 else 0)))) == 0 {
								v = NONE
							}
						}
						if i32(v) >= 0 {
							hl = v & 255
							v = v >> 11
							if st == 1 {
								v = 2
								if c == 'l' || c == 'd' {
									hl = TOKEN_TYPE
									if c2 != '<' {
										hl = TOKEN_FUNCTION if c2 == '(' else TOKEN_VARIABLE
										if fn == 2 {
											hl = TOKEN_VARIABLE_PARAMETER
										}
										if fn == 1 {
											hl = TOKEN_FUNCTION_DEFINITION
											fn = 2
										}
									}
								}
							}
							if st == 0 || st == 5 {
								if c2 == '!' {
									h.ptr += 1
								}
								multi = v == 7
								fn = u32(v == 6)
								if v >= 6 {
									if v == 8 {
										gap = lex_skip_space_at(h, h.ptr)
										if byte_in_range(h, gap) == '/' {
											emit(h, hl, lhs, h.ptr)
											emit_gap(h, h.ptr, gap)
											h.ptr = gap
											lex_string(h, '/', false, TOKEN_STRING_REGEX)
											st = 5
											continue
										}
									}
									v = 5 if v == 8 else 1
								}
							}
							st = v
						} else {
							if c2 == '(' {
								hl = TOKEN_FUNCTION
							}
							if st == 0 {
								v = byte_in_range(h, lex_skip_space_at(h, h.ptr))
								if !in_set(v, {'.', '=', '['}) {
									hl = TOKEN_FUNCTION
								}
							}
							if st == 4 {
								hl = TOKEN_PROPERTY
							}
							if st == 5 {
								hl = TOKEN_NONE
							}
							if fn == 2 {
								hl = TOKEN_TYPE if lex_line_byte_before(h, lhs) == ':' else TOKEN_VARIABLE_PARAMETER
							}
							if fn == 1 {
								hl = TOKEN_FUNCTION_DEFINITION
								fn = 2
							}
							if st < 3 {
								st = 1 if st == 0 && hl == TOKEN_FUNCTION else 2
							}
						}
						emit(h, hl, lhs, h.ptr)
						continue
					}
					if is_digit(c) {
						h.ptr = lhs
						lex_scan_number(h)
						if st - 1 < 2 {
							st = 2
						}
						hl = TOKEN_NUMBER
						break tok
					}
					if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
						hl = TOKEN_PUNCTUATION_BRACKET
						if st < 3 {
							st = 2 if in_set(c, {')', ']'}) else 1
						}
						if c == ')' && fn == 2 {
							fn = 0
						}
						break tok
					}
					if c == ',' {
						hl = TOKEN_PUNCTUATION_DELIMITER
						break op_tok
					}
					// an option value runs to the next blank that no backslash escapes
					if st == 4 && (c == '=' || c2 == '=' && in_set(c, {'+', '-'})) {
						if c != '=' {
							h.ptr = lhs + 2
						}
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						lhs = h.ptr
						for {
							v = byte_in_range(h, h.ptr)
							if v == 0 || is_space(v) {
								break
							}
							if v == '|' {
								break
							}
							h.ptr += 1
							if v == '\\' {
								v = byte_in_range(h, h.ptr)
								if v != 0 && !in_set(v, {'\n', '\r'}) {
									h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
								}
							}
						}
						hl = TOKEN_NUMBER if is_digit(byte_in_range(h, lhs)) else TOKEN_NONE
						break tok
					}
					if c == '.' ||
						in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) &&
							c != '@' {
						for {
							v = byte_in_range(h, h.ptr)
							if v != '.' && (!in_set(v, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) ||
								v == '@') {
								break
							}
							h.ptr += 1
						}
						// `=<< END` text is scanned the way a stream chunk resumes it
						if h.ptr - lhs == 3 {
							if match_at(h, lhs, "=<<") {
								emit(h, TOKEN_OPERATOR, lhs, h.ptr)
								hl = 0
								for {
									gap = lex_skip_space_at(h, h.ptr)
									emit_gap(h, h.ptr, gap)
									h.ptr = gap
									for byte_in_range(h, h.ptr) > ' ' {
										h.ptr += 1
									}
									c2 = h.ptr - gap
									if c2 == 0 {
										continue next
									}
									v = load32(h, gap)
									if c2 == 4 && (v == pack32("trim") || v == pack32("eval")) {
										hl |= (u32(v == pack32("trim")) << 1)
										emit(h, TOKEN_KEYWORD, gap, h.ptr)
									} else {
										break
									}
								}
								emit(h, TOKEN_STRING, gap, h.ptr)
								if c2 > ' ' {
									continue
								}
								lhs = h.ptr
								scan_to_line_end(h)
								emit(h, TOKEN_NONE, lhs, h.ptr)
								lhs = h.ptr
								if h.ptr < h.end {
									h.ptr += u32(byte_at(h, h.ptr) == '\r' && byte_in_range(h, h.ptr + 1) == '\n') + 1
								}
								emit_gap(h, lhs, h.ptr)
								copy_bytes(h, DELIMITER, gap, c2)
								h.stream_a = c2
								h.stream_b = hl
								h.stream_hl = TOKEN_STRING
								if stream_resume_line(h) && h.streaming && h.ptr == h.eof {
									h.stream_mode = 22
								} else {
									h.stream_a = 0
									h.stream_b = 0
									h.stream_hl = 0
								}
								bol = true
								continue
							}
						}
						hl = TOKEN_OPERATOR
						break op_tok
					}
					h.ptr = utf8_span_end(h, h.ptr, h.end)
					hl = TOKEN_NONE
					break tok
				}
				if st < 3 {
					st = 2
				}
				break tok
			}
			if st - 1 < 2 {
				st = 1
			}
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.viml, Viml_Carry{st = st, bol = bol, fn = fn, multi = multi})
		h.stream_depth = false
	}
}
