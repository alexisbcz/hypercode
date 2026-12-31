// Ported from pierre/packages/highlights/src/langs/powershell.wat (Apache-2.0)
#+private
package highlights

// PowerShell is case-insensitive, so the table holds lowercase words and
// `ps_word_group` probes it with a lowercased copy of the input word. Group
// order is the dispatch order in `hl_powershell`. Group 6 holds the
// operators spelled `-eq`, `-and`, `-match`, and so on, looked up after
// a `-`; any other `-Name` is a parameter. Groups 7-9 are looked up
// after a `$`.
powershell_words := Keyword_Table{groups = {
	// 1: control
	{0,
		"if else elseif switch for foreach while do until break continue return exit throw try " +
		"catch finally trap begin process end dynamicparam default clean"},
	// 2: declaration, next name is a function
	{0, "function filter workflow configuration"},
	// 3: declaration, next name is a type
	{0, "class enum"},
	// 4: declaration
	{0, "param hidden static data define var inlinescript parallel sequence"},
	// 5: import
	{0, "using"},
	// 6: dash operators, and the `in` of foreach
	{0,
		"eq ne gt ge lt le like notlike match notmatch contains notcontains in notin replace " +
		"creplace ireplace split join and or not xor band bor bxor bnot shl shr is isnot as ceq " +
		"cne clike cmatch ieq ine ilike imatch"},
	// 7: booleans, after `$`
	{0, "true false"},
	// 8: built-in constant, after `$`
	{0, "null"},
	// 9: automatic variables, after `$`
	{0,
		"this args input psitem pscmdlet psboundparameters matches error host pid pwd home " +
		"psversiontable"},
}}

@(init, private = "file")
powershell_words_init :: proc "contextless" () {
	keyword_table_init(&powershell_words)
}

// The table group of the word [lhs,rhs) compared case-insensitively
ps_word_group :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	return keyword_group(h, &powershell_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
}

// End of the variable whose `$` sits at `p`: the name, then any
// `scope:name` tail such as `env`:PATH`.
ps_var_end :: proc(h: ^Lexer, p: u32) -> u32 {
	e := p + 1
	for e < h.end {
		c := byte_at(h, e)
		if is_ident_continue(c) && c != '$' {
			e += 1
			continue
		}
		if c != ':' {
			break
		}
		c = byte_in_range(h, e + 1)
		if !is_name_start(c) {
			break
		}
		e += 1
	}
	return e
}

// Scan a string body from `h.ptr` with the bytes since `seg` still unemitted.
// `kind` is 1 for `"`, 2 for `'`, 3 for a `@"` here-string, and 4 for
// `@'`; every kind may span lines. Double-quoted bodies expand backtick
// escapes, `name` variables, and `$(...)` subexpressions, and a here-
// string closes only with `"@` at the start of a line. Returns 1 past
// the closer, 2 past a `$(` that opens a subexpression - emitted as
// punctuation.special, the caller lexes the code - and 0 at `h.end`.
ps_string_body :: proc(h: ^Lexer, kind, seg: u32) -> u32 {
	seg := seg
	e, hl: u32
	status: bool
	q: u32 = 39 if (kind & 1) == 0 else 34
	expand := (kind & 1) != 0
	for {
		p: u32
		if expand {
			p = scan_find3(h, h.ptr, q, 96, '$')
		} else {
			p = lex_find_byte(h, h.ptr, q)
		}
		if p >= h.end {
			h.ptr = h.end
			break
		}
		h.ptr = p
		c := byte_at(h, p)
		// a part [`p`,`e`) of kind `hl`: emit the body before it, then the part
		part: {
			hl = TOKEN_STRING_ESCAPE
			if c == q {
				if kind >= 3 {
					// `"@` closes a here-string only at the start of a line
					if byte_in_range(h, p + 1) == '@' && (p == h.src_base || is_newline(byte_at(h, p - 1))) {
						h.ptr = p + 2
						status = true
						break
					}
					h.ptr = p + 1
					continue
				}
				// a doubled quote escapes itself
				e = p + 2
				if byte_in_range(h, p + 1) == q {
					break part
				}
				h.ptr = p + 1
				status = true
				break
			}
			if c == '`' {
				e = utf8_span_end(h, p + 2, h.end)
				// a backtick before CRLF continues the line like one before LF
				if e == p + 2 && byte_at(h, p + 1) == '\r' && byte_in_range(h, e) == '\n' {
					e += 1
				}
				break part
			}
			// `$`
			c = byte_in_range(h, p + 1)
			if c == '(' {
				emit(h, TOKEN_STRING, seg, p)
				h.ptr = p + 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
				return 2
			}
			hl = TOKEN_VARIABLE
			if c == '{' {
				e = scan_find_special(h, p + 2, h.end, '}', false, true)
				if e < h.end && byte_at(h, e) == '}' {
					e += 1
				}
				break part
			}
			if is_name_start(c) {
				e = ps_var_end(h, p)
				break part
			}
			hl = TOKEN_VARIABLE_SPECIAL
			e = p + 2
			if in_set(c, {'$', '?', '^'}) {
				break part
			}
			h.ptr = p + 1
			continue
		}
		emit(h, TOKEN_STRING, seg, p)
		emit(h, hl, p, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return u32(status)
}

ps_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '|'})
}

// Whether the bare word ending at `p` is a key: blanks on the same line,
// then `=` that isn't `==`. A PowerShell command is never followed by a
// lone `=`, so this is a hashtable, splat, DSC, or enum-member key.
ps_is_key :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	c: u32
	for {
		c = byte_in_range(h, p)
		if !is_blank(c) {
			break
		}
		p += 1
	}
	return c == '=' && byte_in_range(h, p + 1) != '='
}

// Saved when a chunk ends and loaded when the next one starts.
Powershell_Carry :: struct #packed {
	expect, str_kind, seg, interp, interp_kind, enum_: u32,
	member, cmd_pos: bool,
}

// Saved when the main loop stops inside a long line.
Powershell_Locals :: struct #packed {
	expect, str_kind, seg, interp, interp_kind, enum_: u32,
	member, cmd_pos, stream_root: bool,
}

// `str_kind` is the open string body - see `ps_string_body` - with `seg` the
// start of its bytes not yet emitted; `interp` counts parens inside a
// `$(` subexpression and `interp_kind` remembers which body to return to:
// low byte its kind, each higher byte an outer one (kind | parens << 3).
// `enum_` is 1 after `enum`, 2 inside its braces.
// `cmd_pos` is 1 where a bare word is a command name: at the start of a
// statement, after a pipe, and after an assignment. `expect` is 1 after
// `function`, 2 after `class` or a class name's `:`, and 3 after a class
// name; it lasts one token (`want` holds it for the current one). `member`
// is 1 after `.` or `::`. All are checkpointed.
hl_powershell :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_POWERSHELL)
	lhs, hl, expect: u32
	member, cmd_pos: bool
	str_kind, seg, interp, interp_kind, enum_: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Powershell_Locals)^
		expect = saved.expect
		member = saved.member
		cmd_pos = saved.cmd_pos
		str_kind = saved.str_kind
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		enum_ = saved.enum_
		stream_root = saved.stream_root
	} else {
		cmd_pos = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.powershell
			expect = saved.expect
			member = saved.member
			cmd_pos = saved.cmd_pos
			str_kind = saved.str_kind
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
			enum_ = saved.enum_
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Powershell_Locals)^ = {expect = expect, member = member, cmd_pos = cmd_pos,
				str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, enum_ = enum_,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails: `value_tok` clears `member` and `cmd_pos`, then `tok`
		// emits [`lhs`,`h.ptr`) as `hl`
		tok: {
			value_tok: {
				// an open string body; `seg` is zero across a chunk boundary, where
				// the body resumes at the chunk start
				if str_kind != 0 {
					if h.ptr >= h.end {
						seg = 0
						break
					}
					if seg == 0 {
						seg = h.ptr
					}
					status := ps_string_body(h, str_kind, seg)
					seg = h.ptr
					if status == 2 {
						// `$(` opened a subexpression: code until the matching `)`
						interp_kind = (((interp_kind & ~u32(248)) | ((interp << 3) & 248)) << 8) |
							str_kind if interp != 0 else str_kind
						interp = 1
						str_kind = 0
						seg = 0
						cmd_pos = true
					} else if status == 1 {
						str_kind = 0
						seg = 0
					}
					continue
				}
				gap := h.ptr
				scan_whitespace(h)
				// a line break starts a statement
				if lex_gap_has_break(h, gap, h.ptr) {
					cmd_pos = true
					member = false
				}
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs = h.ptr
				c := byte_at(h, h.ptr)
				c2 := byte_in_range(h, h.ptr + 1)
				// `function`/`class` name only the next token; anything else ends
				// the wait (a keyword-named key must not leak into the next word)
				want := expect
				expect = 0
				if c == '#' {
					if h.ptr > gap || h.ptr <= h.src_base || !is_ident_continue(byte_at(h, h.ptr - 1)) {
						lex_line_comment(h, 1, TOKEN_COMMENT)
						continue
					}
				}
				if c == '<' && c2 == '#' {
					p := h.ptr + 2
					closed := false
					for {
						p = lex_find_byte(h, p, '#')
						if p >= h.end {
							break
						}
						if byte_in_range(h, p + 1) == '>' {
							closed = true
							break
						}
						p += 1
					}
					h.ptr = p + 2 if closed else h.end
					emit(h, TOKEN_COMMENT, lhs, h.ptr)
					if !closed {
						stream_set_fixed32(h, pack32("#>"), 2, TOKEN_COMMENT)
					}
					continue
				}
				// string openers are emitted at once; the body is scanned at the top
				// of the loop, where it can also resume after a chunk boundary
				if c == '"' || c == '\'' {
					h.ptr += 1
					str_kind = 1 if c == '"' else 2
					seg = h.ptr
					hl = TOKEN_STRING
					break value_tok
				}
				if c == '@' && (c2 == '"' || c2 == '\'') {
					h.ptr += 2
					str_kind = 3 if c2 == '"' else 4
					seg = h.ptr
					hl = TOKEN_STRING
					break value_tok
				}
				// `@(...)` arrays, `@{...}` hashtables, `@args` splatting
				if c == '@' {
					if c2 == '(' || c2 == '{' {
						h.ptr += 1
						cmd_pos = false
						hl = TOKEN_PUNCTUATION_SPECIAL
						break tok
					}
					if is_name_start(c2) {
						h.ptr = ps_var_end(h, h.ptr)
						cmd_pos = false
						hl = TOKEN_VARIABLE
						break tok
					}
				}
				g: u32
				if c == '$' {
					member = false
					cmd_pos = false
					if c2 == '(' {
						h.ptr += 2
						if interp != 0 {
							interp += 1
						}
						cmd_pos = true
						hl = TOKEN_PUNCTUATION_SPECIAL
						break tok
					}
					if c2 == '{' {
						h.ptr = scan_find_special(h, h.ptr + 2, h.end, '}', false, true)
						if h.ptr < h.end && byte_at(h, h.ptr) == '}' {
							h.ptr += 1
						}
						hl = TOKEN_VARIABLE
						break tok
					}
					if in_set(c2, {'$', '?', '^'}) {
						h.ptr += 2
						hl = TOKEN_VARIABLE_SPECIAL
						break tok
					}
					if is_name_start(c2) {
						h.ptr = ps_var_end(h, h.ptr)
						g = ps_word_group(h, lhs + 1, h.ptr)
						hl = TOKEN_VARIABLE
						if g == 7 {
							hl = TOKEN_BOOLEAN
						}
						if g == 8 {
							hl = TOKEN_CONSTANT_BUILTIN
						}
						if g == 9 || c2 == '_' && h.ptr - lhs == 2 {
							hl = TOKEN_VARIABLE_SPECIAL
						}
						break tok
					}
					h.ptr += 1
					hl = TOKEN_NONE
					break tok
				}
				// `[type]` literals and `[Attribute(...)]`
				if c == '[' {
					if is_name_start(c2) {
						h.ptr += 1
						emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
						lhs = h.ptr
						scan_ident_run(h, '.')
						if byte_in_range(h, h.ptr) == '(' {
							// the attribute's arguments are values, not commands
							emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
							lhs = h.ptr
							h.ptr += 1
							emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
						} else {
							emit(h, TOKEN_TYPE, lhs, h.ptr)
						}
						member = false
						cmd_pos = false
						continue
					}
				}
				// `-eq` operators and `-Name` parameters
				if c == '-' && is_letter(c2) {
					h.ptr += 1
					scan_ident_run(h, '_')
					g = ps_word_group(h, lhs + 1, h.ptr)
					hl = TOKEN_KEYWORD_OPERATOR if g == 6 ||
						h.ptr - lhs == 2 && (c2 | ' ') == 'f' else TOKEN_VARIABLE_PARAMETER
					cmd_pos = false
					break tok
				}
				// a backtick escapes the next byte, or joins the next line
				if c == '`' {
					h.ptr = utf8_span_end(h, h.ptr + 2, h.end)
					if c2 == '\r' && byte_in_range(h, h.ptr) == '\n' {
						h.ptr += 1
					}
					hl = TOKEN_STRING_ESCAPE
					break tok
				}
				if is_name_start(c) {
					scan_ident_run(h, '-')
					rhs := h.ptr
					// a name awaited by `function` or `class`; 3 (a `:` may follow the
					// class name) names nothing itself
					g = want if want < 3 else 0
					if ps_is_key(h, rhs) {
						// a hashtable, splat, or DSC key: never a command or keyword
						hl = TOKEN_PROPERTY
						break value_tok
					}
					// the dash search stays inside the word: a search to `h.end` made
					// every dash-free stretch quadratic
					if scan_find_special(h, lhs, rhs, '-', false, false) < rhs {
						// a `Verb-Noun` cmdlet name
						hl = TOKEN_FUNCTION_DEFINITION if g == 1 else TOKEN_FUNCTION
					} else if member {
						hl = TOKEN_FUNCTION_METHOD if byte_in_range(h, rhs) == '(' else TOKEN_PROPERTY
					} else if g != 0 {
						hl = TOKEN_FUNCTION_DEFINITION if g == 1 else TOKEN_TYPE
						// `class C : Base` - a `:` next names the base type
						if g == 2 {
							expect = 3
						}
					} else {
						g = ps_word_group(h, lhs, rhs)
						hl = TOKEN_NONE
						if g == 1 {
							hl = TOKEN_KEYWORD_CONTROL
						}
						if g == 2 {
							hl = TOKEN_KEYWORD_DECLARATION
							expect = 1
						}
						if g == 3 {
							hl = TOKEN_KEYWORD_DECLARATION
							expect = 2
							enum_ = u32(rhs - lhs == 4)
						}
						if g == 4 {
							hl = TOKEN_KEYWORD_DECLARATION
						}
						if g == 5 {
							hl = TOKEN_KEYWORD_IMPORT
						}
						// `in` is the only dash operator that also stands bare
						if g == 6 && rhs - lhs == 2 {
							hl = TOKEN_KEYWORD_OPERATOR
						}
						if hl == TOKEN_NONE && (cmd_pos || byte_in_range(h, rhs) == '(') {
							hl = TOKEN_PROPERTY if enum_ == 2 else TOKEN_FUNCTION
						}
					}
					break value_tok
				}
				if is_digit(c) || c == '.' && is_digit(c2) {
					lex_scan_number(h)
					hl = TOKEN_NUMBER
					break value_tok
				}
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					h.ptr += 1
					if interp != 0 {
						if c == '(' {
							interp += 1
						}
						if c == ')' {
							interp -= 1
							if interp == 0 {
								// the paren matching `$(` returns to the string body
								str_kind = interp_kind & 7
								interp_kind = interp_kind >> 8
								interp = (interp_kind >> 3) & 31
								interp_kind &= ~u32(248)
								seg = h.ptr
								member = false
								expect = 0
								hl = TOKEN_PUNCTUATION_SPECIAL
								break tok
							}
						}
					}
					if enum_ != 0 {
						if c == '{' {
							enum_ = 2
						}
						if c == '}' {
							enum_ = 0
						}
					}
					member = false
					expect = 0
					cmd_pos = c == '(' || c == '{'
					hl = TOKEN_PUNCTUATION_BRACKET
					break tok
				}
				if c == ',' || c == ';' {
					h.ptr += 1
					member = false
					cmd_pos = c == ';'
					hl = TOKEN_PUNCTUATION_DELIMITER
					break tok
				}
				if c == ':' && c2 == ':' {
					h.ptr += 2
					member = true
					hl = TOKEN_OPERATOR
					break tok
				}
				if c == '.' {
					if c2 == '.' {
						h.ptr += 2
						hl = TOKEN_OPERATOR
						member = false
					} else {
						h.ptr += 1
						hl = TOKEN_PUNCTUATION_DELIMITER
						member = is_name_start(c2)
					}
					cmd_pos = false
					break tok
				}
				if ps_is_op(c) {
					for ps_is_op(byte_in_range(h, h.ptr)) {
						h.ptr += 1
					}
					member = false
					// a pipeline, a call operator, and an assignment start a command
					cmd_pos = in_set(c, {'&', '=', '|'})
					hl = TOKEN_OPERATOR
					break tok
				}
				h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
				// the `:` after a class name: the base type follows
				if c == ':' && want == 3 {
					expect = 2
				}
				hl = TOKEN_NONE
			}
			// a value or name token ends a member access and a command position
			member = false
			cmd_pos = false
		}
		// emit [`lhs`,`h.ptr`) as `hl`
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.powershell,
			Powershell_Carry{expect = expect, member = member, cmd_pos = cmd_pos, str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, enum_ = enum_})
		h.stream_depth = false
	}
}
