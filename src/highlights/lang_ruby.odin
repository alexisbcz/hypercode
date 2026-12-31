// Ported from pierre/packages/highlights/src/langs/ruby.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `ruby_word_hl` below. The `attr_*`
// family and the `__FILE__` family are prefix checks there: their members
// share hash features the table cannot separate.
ruby_words := Keyword_Table{groups = {
	// 1: control
	{0,
		"if do in END end for case else next redo then when BEGIN begin break elsif raise retry " +
		"until while yield ensure rescue return unless"},
	// 2: declaration, next name is a method
	{0, "def"},
	// 3: declaration, next name is a constant
	{0, "class module"},
	// 4: declaration
	{0, "alias"},
	// 5: word operators
	{0, "or and not"},
	// 6: booleans
	{0, "true false"},
	// 7: built-in constant
	{0, "nil"},
	// 8: special variables
	{0, "self super"},
	// 9: methods that read as keywords
	{0,
		"pp loop proc puts catch print throw using extend freeze lambda public include prepend " +
		"private require protected alias_method define_method module_function require_relative"},
}}

@(init, private = "file")
ruby_words_init :: proc "contextless" () {
	keyword_table_init(&ruby_words)
}

ruby_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// The token for a bare word, or -1 for an ordinary identifier. Bit 8 marks
// `def`, bit 9 `class`/`module`, whose next name is a definition.
ruby_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	g := keyword_group(h, &ruby_words, lhs, rhs)
	if g == 0 {
		n := rhs - lhs
		// the wide loads stay inside the input slack
		if n >= 6 && match_at(h, lhs, "attr_") {
			return TOKEN_FUNCTION
		}
		if n >= 5 && match_at(h, lhs, "__") && match_at(h, rhs - 2, "__") {
			return TOKEN_VARIABLE_SPECIAL
		}
		return NONE
	}
	if g == 1 {
		return TOKEN_KEYWORD_CONTROL
	}
	if g == 2 {
		return TOKEN_KEYWORD_DECLARATION | 256
	}
	if g == 3 {
		return TOKEN_KEYWORD_DECLARATION | 512
	}
	if g == 4 {
		return TOKEN_KEYWORD_DECLARATION
	}
	if g == 5 {
		return TOKEN_KEYWORD_OPERATOR
	}
	if g == 6 {
		return TOKEN_BOOLEAN
	}
	if g == 7 {
		return TOKEN_CONSTANT_BUILTIN
	}
	if g == 8 {
		return TOKEN_VARIABLE_SPECIAL
	}
	return TOKEN_FUNCTION
}

// The closing delimiter for a literal opened with `open`: the matching
// bracket, or the byte itself.
ruby_closer :: proc(open: u32) -> u32 {
	if open == '(' {
		return ')'
	}
	if open == '[' {
		return ']'
	}
	if open == '{' {
		return '}'
	}
	if open == '<' {
		return '>'
	}
	return open
}

// Scan a literal body from `h.ptr` with the bytes since `seg` still
// unemitted: up to the `close` byte at nesting depth zero, where `open` is
// the byte that nests - zero when none - and `depth` the nesting already
// open. `flags` bit 0 enables escapes and `#{}` interpolation, bit 1
// colors the body as a regex, bit 2 as a symbol, bit 3 keeps the body
// on one line, and bit 4 skips a backslash and the next character as
// text (`'...'`, `%q`). `nested` is nonzero inside an interpolation,
// where a nested literal keeps `#{` plain. Returns the status in the low
// two bits - 1 past the closer, 2 past a `#{` that opens an
// interpolation, emitted as punctuation.special, 0 at `h.end` or at the line
// break of a one-line body - and the nesting depth still open in the bits
// above.
ruby_literal_body :: proc(h: ^Lexer, close, open, depth, flags, nested, seg: u32) -> u32 {
	depth := depth
	seg := seg
	status: bool
	hl := TOKEN_STRING_REGEX if (flags & 2) != 0 else (TOKEN_STRING_SPECIAL_SYMBOL if (flags & 4) != 0 else TOKEN_STRING)
	stop := h.ptr
	hash := h.ptr
	for {
		// the next closer, backslash, or - for a one-line body - line break
		// and the next opener or `#` before it are each found with one SIMD
		// hop and rescanned only once `h.ptr` passes them
		if h.ptr >= stop {
			if h.ptr >= hash {
				hash = lex_find_either(h, h.ptr, '#' if (flags & 1) != 0 else close, open if open != 0 else close)
			}
			// the special-byte hop stops at the next `#` or opener, so a
			// body re-entered after each `#{...}` never rescans to its closer
			stop = scan_find_special(h, h.ptr, hash, close, (flags & 17) != 0, (flags & 8) != 0)
		}
		h.ptr = stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == close {
			if depth != 0 {
				depth -= 1
				h.ptr += 1
				continue
			}
			h.ptr += 1
			// a regex carries its flag letters
			if (flags & 2) != 0 {
				lex_scan_ident(h)
			}
			status = true
			break
		}
		if open != 0 && c == open {
			depth += 1
			h.ptr += 1
			continue
		}
		if is_newline(c) {
			break
		}
		if c == '\\' {
			e := lex_escape_end(h, h.ptr)
			if (flags & 16) != 0 {
				h.ptr = e
				continue
			}
			emit(h, hl, seg, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = h.ptr
			continue
		}
		// `#{` opens an interpolation; `#@x` and `#`x` interpolate too but
		// stay plain here
		if ruby_byte(h, h.ptr + 1) == '{' && nested == 0 {
			emit(h, hl, seg, h.ptr)
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr - 2, h.ptr)
			return 2 | (depth << 2)
		}
		h.ptr += 1
	}
	emit(h, hl, seg, h.ptr)
	return u32(status) | (depth << 2)
}

ruby_range_eq :: proc(h: ^Lexer, a, b, n: u32) -> bool {
	i: u32
	for i < n {
		if byte_at(h, a + i) != byte_at(h, b + i) {
			return false
		}
		i += 1
	}
	return true
}

// Consume lines from `h.ptr` through the one holding the `n`-byte delimiter
// at `delim` as one `hl` token. `mode` bit 1 allows indentation before the
// delimiter (`<<~`, `<<-`); bit 4 makes it a word closer that may be
// followed by a blank and more text (`=end # done`; see
// `line_delimiter_ends`). An unterminated body runs to `h.end` and, in
// streaming, checkpoints the delimiter so the next chunk keeps looking
// for it. Shared by heredocs and `=begin`.
ruby_line_delimited :: proc(h: ^Lexer, delim, n, mode, hl: u32) {
	body := h.ptr
	for h.ptr < h.end {
		line := h.ptr
		if (mode & 1) != 0 {
			line = lex_skip_space_at(h, line)
		}
		if line + n <= h.end && ruby_range_eq(h, line, delim, n) && line_delimiter_ends(h, line + n, mode) {
			emit(h, hl, body, h.ptr)
			lhs := h.ptr
			scan_to_line_end(h)
			if h.ptr < h.end {
				h.ptr += 1
			}
			emit(h, hl, lhs, h.ptr)
			return
		}
		scan_to_line_end(h)
		if h.ptr < h.end {
			h.ptr += 1
		}
	}
	emit(h, hl, body, h.ptr)
	stream_set_line(h, delim, n, ((mode & 1) << 1) | (mode & 12), hl)
}

// the `%` literal kind letter at `p`: 1 for the interpolating kinds - `Q`,
// `W`, `I`, `r`, `x` - 2 for `q`, `w`, `i`, `s`, and 0 for no letter
ruby_percent_kind :: proc(c: u32) -> u32 {
	if in_set(c, {'I', 'Q', 'W', 'r', 'x'}) {
		return 1
	}
	if in_set(c, {'i', 'q', 's', 'w'}) {
		return 2
	}
	return 0
}

ruby_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Ruby_Carry :: struct #packed {
	operand, decl, member, seg, interp, s_close, s_open, s_depth, s_flags, i_close, i_open, i_depth, i_flags, hd_len,
		hd_delim: u32,
	line_head, s_active, hd_strip, data: bool,
}

// Saved when the main loop stops inside a long line.
Ruby_Locals :: struct #packed {
	operand, decl, member, seg, interp, s_close, s_open, s_depth, s_flags, i_close, i_open, i_depth, i_flags, hd_len,
		hd_delim: u32,
	line_head, s_active, hd_strip, data, stream_root: bool,
}

// An open literal body is described by `s_close`, `s_open`, `s_depth`, and
// `s_flags` - see `ruby_literal_body` - with `s_active` 1 while it is being
// scanned and `seg` the start of its bytes not yet emitted; the `i`*
// copies hold the literal suspended by a `#{` interpolation whose braces
// `interp` counts. `operand` is 1 where a value may start - so `/`, `%`,
// and `<<` open literals - 2 right after a plain name, which also
// takes a heredoc argument, and 3 after a `puts`-style word, which takes
// both (`/` and `%` test bit 0). `decl` is 1 after `def` and 2 after `class`
// or `module`; `member` is 1 after `.`, `&.`, or `::`. `line_head` is 1
// until the first token of a line, where `=begin` and `__END__` count.
// A heredoc opener leaves `hd_len`, `hd_delim`, and `hd_strip` pending until
// the line break. `data` is 1 after `__END__`. All are checkpointed.
hl_ruby :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_RUBY)
	lhs, hl, operand, decl, member: u32
	line_head: bool
	seg, interp: u32
	s_active: bool
	s_close, s_open, s_depth, s_flags, i_close, i_open, i_depth, i_flags: u32
	hd_len, hd_delim: u32
	hd_strip, data, stream_root, value3: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Ruby_Locals)^
		operand = saved.operand
		decl = saved.decl
		member = saved.member
		line_head = saved.line_head
		seg = saved.seg
		interp = saved.interp
		s_active = saved.s_active
		s_close = saved.s_close
		s_open = saved.s_open
		s_depth = saved.s_depth
		s_flags = saved.s_flags
		i_close = saved.i_close
		i_open = saved.i_open
		i_depth = saved.i_depth
		i_flags = saved.i_flags
		hd_len = saved.hd_len
		hd_delim = saved.hd_delim
		hd_strip = saved.hd_strip
		data = saved.data
		stream_root = saved.stream_root
	} else {
		line_head = true
		operand = 1
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.ruby
			operand = saved.operand
			decl = saved.decl
			member = saved.member
			line_head = saved.line_head
			seg = saved.seg
			interp = saved.interp
			s_active = saved.s_active
			s_close = saved.s_close
			s_open = saved.s_open
			s_depth = saved.s_depth
			s_flags = saved.s_flags
			i_close = saved.i_close
			i_open = saved.i_open
			i_depth = saved.i_depth
			i_flags = saved.i_flags
			hd_len = saved.hd_len
			hd_delim = saved.hd_delim
			hd_strip = saved.hd_strip
			data = saved.data
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Ruby_Locals)^ = {operand = operand, decl = decl, member = member, line_head = line_head,
				seg = seg, interp = interp, s_active = s_active, s_close = s_close, s_open = s_open, s_depth = s_depth,
				s_flags = s_flags, i_close = i_close, i_open = i_open, i_depth = i_depth, i_flags = i_flags,
				hd_len = hd_len, hd_delim = hd_delim, hd_strip = hd_strip, data = data, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails, innermost first: `literal` opens a literal body,
		// `value_tok` and `op_tok` set what may follow, and `tok` emits
		// [`lhs`,`h.ptr`) as `hl` and clears `member`
		tok: {
			op_tok: {
				value_tok: {
					literal: {
						gap := h.ptr
						// everything after `__END__` is data
						if data {
							if h.ptr >= h.end {
								break
							}
							h.ptr = h.end
							emit(h, TOKEN_COMMENT, gap, h.ptr)
							break
						}
						c: u32
						if hd_len != 0 {
							if !s_active {
								// the pending heredoc body starts after this line's break, so
								// skip blanks only and consume just the LF or CRLF
								h.ptr = lex_skip_space_at(h, h.ptr)
								c = ruby_byte(h, h.ptr)
								if is_newline(c) {
									h.ptr += 1
									if c == '\r' && ruby_byte(h, h.ptr) == '\n' {
										h.ptr += 1
									}
									emit_gap(h, gap, h.ptr)
									ruby_line_delimited(h, hd_delim, hd_len, u32(hd_strip), TOKEN_STRING)
									hd_len = 0
									line_head = true
									operand = 1
									continue
								}
							}
						}
						// an open literal body; `seg` is zero across a chunk boundary, where
						// the body resumes at the chunk start
						if s_active {
							if h.ptr >= h.end {
								seg = 0
								break
							}
							if seg == 0 {
								seg = h.ptr
							}
							status := ruby_literal_body(h, s_close, s_open, s_depth, s_flags, interp, seg)
							s_depth = status >> 2
							status &= 3
							seg = h.ptr
							if status == 2 {
								// `#{` opened an interpolation: code until the matching `}`
								i_close = s_close
								i_open = s_open
								i_depth = s_depth
								i_flags = s_flags
								interp = 1
								s_active = false
								seg = 0
								operand = 1
							} else {
								// closed, or a one-line body cut by a line break; other
								// bodies, and a one-line body whose escaped line break ends
								// the chunk, stay open for the next chunk
								if status == 1 ||
									((s_flags >> 3) & u32(h.ptr < h.end || byte_at(h, h.ptr - 1) - 10 > 3)) != 0 {
									s_active = false
									seg = 0
									operand = 0
								}
							}
							continue
						}
						scan_whitespace(h)
						if lex_gap_has_break(h, gap, h.ptr) {
							line_head = true
							operand = 1
							decl = 0
							// a line break without a body - the opener was the final line
							// of a bounded range - drops the pending heredoc
							hd_len = 0
						}
						emit_gap(h, gap, h.ptr)
						if h.ptr >= h.end {
							break
						}
						lhs = h.ptr
						c = byte_at(h, h.ptr)
						c2 := ruby_byte(h, h.ptr + 1)
						c3 := ruby_byte(h, h.ptr + 2)
						at_head := line_head
						line_head = false
						if c == '#' {
							lex_line_comment(h, 1, TOKEN_COMMENT)
							continue
						}
						// `=begin` ... `=end` and `__END__` at a line start
						if at_head && c == '=' {
							if match_at(h, lhs, "=begi") {
								scan_to_line_end(h)
								if h.ptr < h.end {
									h.ptr += 1
								}
								emit(h, TOKEN_COMMENT, lhs, h.ptr)
								// the closer lives in the delimiter region, which only the
								// checkpoint helper reads
								store32(h, DELIMITER, pack32("=end"))
								ruby_line_delimited(h, DELIMITER, 4, 4, TOKEN_COMMENT)
								line_head = true
								continue
							}
						}
						if at_head && c == '_' && match_at(h, lhs, "__END__") &&
							!is_ident_continue(ruby_byte(h, lhs + 7)) {
							data = true
							continue
						}
						p: u32
						kind: u32
						// heredoc openers: `<<~ID`, `<<-ID`, `<<ID` with an uppercase name or
						// a quoted one, taken in operand position or as a command argument
						// glued to `<<` after a blank (`stderr`.puts <<EOS`); a digit before
						// the blank keeps `1 <<BITS` a shift
						if c == '<' && c2 == '<' {
							p = h.ptr + 2
							hd_strip = c3 == '~' || c3 == '-'
							if hd_strip {
								p += 1
							}
							kind = ruby_byte(h, p)
							if (u32(kind == '"' || kind == '\'' || is_upper(kind) ||
								hd_strip &&
									is_ident_start(kind)) & ((operand | u32(hd_strip)) | (u32(lex_heredoc_argument(h, p)) if !at_head &&
										lhs > gap && !is_digit(byte_at(h, gap - 1)) else 0))) != 0 {
								if kind == '"' || kind == '\'' {
									hd_delim = p + 1
									h.ptr = scan_find_special(h, hd_delim, h.end, kind, false, true)
									hd_len = h.ptr - hd_delim
									if ruby_byte(h, h.ptr) == kind {
										h.ptr += 1
									}
								} else {
									hd_delim = p
									h.ptr = p
									lex_scan_ident(h)
									hd_len = h.ptr - hd_delim
								}
								// a stream checkpoint holds at most 32 delimiter bytes
								if hd_len > 32 {
									hd_len = 0
								}
								hl = TOKEN_STRING
								break value_tok
							}
						}
						// quoted literals; the body is scanned at the top of the loop
						if in_set(c, {'"', '\'', '`'}) {
							h.ptr += 1
							s_close = c
							s_open = 0
							s_flags = 1 if c != '\'' else 16
							break literal
						}
						// `/regex/` and `%w[...]` literals in operand position
						if (u32(c == '/') & operand) != 0 {
							h.ptr += 1
							s_close = '/'
							s_open = 0
							s_flags = 11
							break literal
						}
						if (u32(c == '%') & operand) != 0 {
							kind = ruby_percent_kind(c2)
							p = h.ptr + (2 if kind != 0 else 1)
							s_open = ruby_byte(h, p)
							if s_open > ' ' && s_open < 128 && !is_ident_continue(s_open) {
								h.ptr = p + 1
								s_close = ruby_closer(s_open)
								// only the bracket kinds nest
								if s_close == s_open {
									s_open = 0
								}
								s_flags = 1 if kind != 2 else 16
								if c2 == 'r' {
									s_flags = 3
								}
								if c2 == 's' || c2 == 'i' {
									s_flags |= 4
								}
								if c2 == 'I' {
									s_flags = 5
								}
								break literal
							}
						}
						// `:symbol`, `:"symbol"`, and `:+`; `::` is a scope delimiter
						if c == ':' && c2 != ':' {
							if c2 == '"' || c2 == '\'' {
								h.ptr += 2
								s_close = c2
								s_open = 0
								s_flags = 13 if c2 != '\'' else 28
								break literal
							}
							if is_ident_start(c2) {
								h.ptr += 1
								lex_scan_ident(h)
								c3 = ruby_byte(h, h.ptr)
								if in_set(c3, {'!', '=', '?'}) {
									h.ptr += 1
								}
								hl = TOKEN_STRING_SPECIAL_SYMBOL
								break value_tok
							}
							if (u32(ruby_is_op(c2)) & operand) != 0 {
								h.ptr += 1
								for ruby_is_op(ruby_byte(h, h.ptr)) {
									h.ptr += 1
								}
								hl = TOKEN_STRING_SPECIAL_SYMBOL
								break value_tok
							}
						}
						// `@ivar`, `@@cvar`, `global`
						if c == '@' && (is_ident_start(c2) || c2 == '@' && is_ident_start(c3)) || c == '$' && c2 > ' ' {
							h.ptr += 1
							if c2 == '@' && c == '@' {
								h.ptr += 1
							}
							if is_ident_continue(ruby_byte(h, h.ptr)) {
								lex_scan_ident(h)
							} else {
								h.ptr += 1
							}
							hl = TOKEN_VARIABLE_SPECIAL
							break value_tok
						}
						if is_ident_start(c) && c != '$' {
							lex_scan_ident(h)
							// a method name may end in `?` or `!`, but not before `=`; `c3`
							// holds the byte at `rhs`
							c3 = ruby_byte(h, h.ptr)
							kind = ruby_byte(h, h.ptr + 1)
							if (c3 == '?' || c3 == '!') && kind != '=' {
								h.ptr += 1
								// the keyword-table words cannot hold `?`
								if member == 0 && match_at(h, lhs, "defined?") {
									hl = TOKEN_KEYWORD_OPERATOR
									break op_tok
								}
								c3 = kind
							}
							rhs := h.ptr
							p = lex_skip_space_at(h, rhs)
							// `key:` is a symbol key, unless it is `key::Scope`
							if c3 == ':' && ruby_byte(h, rhs + 1) != ':' && member == 0 {
								h.ptr = rhs + 1
								emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
								operand = 1
								decl = 0
								continue
							}
							kind = NONE if (member & u32(decl == 0)) != 0 else ruby_word_hl(h, lhs, rhs)
							if i32(kind) >= 0 {
								hl = kind & 255
								decl = kind >> 8
								// `def self.name` keeps the head open through `self`
								if hl == TOKEN_VARIABLE_SPECIAL && c3 == '.' {
									decl = 1
								}
								// keywords and word operators expect a value next; values
								// and method-like words do not
								operand = u32(hl == TOKEN_KEYWORD_CONTROL || hl == TOKEN_KEYWORD_DECLARATION ||
									hl == TOKEN_KEYWORD_OPERATOR)
								// `puts`-style methods take a heredoc or literal argument
								if hl == TOKEN_FUNCTION {
									operand = 3
								}
							} else if decl != 0 {
								hl = TOKEN_FUNCTION_DEFINITION if decl == 1 else TOKEN_TYPE
								// `class Foo::Bar` keeps the head open through the scope
								if c3 != ':' || ruby_byte(h, rhs + 1) != ':' {
									decl = 0
								}
								operand = 0
							} else if member != 0 {
								hl = TOKEN_FUNCTION_METHOD
								// `Foo::Bar` is a constant
								if member == 2 && is_upper(byte_at(h, lhs)) {
									hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_TYPE
								}
								operand = 0
							} else if lex_is_const_case(h, lhs, rhs) {
								hl = TOKEN_CONSTANT
								operand = 0
							} else if is_upper(byte_at(h, lhs)) {
								hl = TOKEN_TYPE
								operand = 0
							} else {
								// a name before `(` or before an argument on
								// the same line - a literal, a symbol, an
								// instance variable, or a non-keyword name -
								// is a method call; anything else is a
								// variable and may take a heredoc
								hl = TOKEN_VARIABLE
								operand = 2
								c2 = ruby_byte(h, p)
								value: bool
								// lazy: the argument-word scan and its keyword
								// lookup run only for a name followed by blanks
								// and an identifier
								if c3 == '(' {
									value = true
								} else if p > rhs {
									if in_set(c2, {'"', '\'', '@'}) ||
										c2 == ':' && is_ident_start(ruby_byte(h, p + 1)) {
										value = true
									} else if is_ident_start(c2) {
										value = ruby_arg_word(h, p)
									} else {
										value2 := c2 == '/'
										c2 = ruby_byte(h, p + 1)
										value = value2 & (c2 > ' ' && c2 != '=')
									}
								} else {
									value = false
								}
								if value {
									hl = TOKEN_FUNCTION
									operand = 1
								}
							}
							break tok
						}
						if is_digit(c) || c == '.' && is_digit(c2) {
							lex_scan_number(h)
							hl = TOKEN_NUMBER
							break value_tok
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
										// the brace matching `#{` returns to the literal body
										emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
										s_close = i_close
										s_open = i_open
										s_depth = i_depth
										s_flags = i_flags
										s_active = true
										seg = h.ptr
										member = 0
										decl = 0
										continue
									}
								}
							}
							// a closer ends a value; an opener starts one
							operand = u32(in_set(c, {'(', '[', '{'}))
							decl = 0
							hl = TOKEN_PUNCTUATION_BRACKET
							break tok
						}
						if c == ',' || c == ';' {
							h.ptr += 1
							decl = 0
							hl = TOKEN_PUNCTUATION_DELIMITER
							break op_tok
						}
						// `.`, `&.`, and `::` name a member; `..` and `...` are ranges
						if c == '.' && c2 != '.' || c == '&' && c2 == '.' || c == ':' && c2 == ':' {
							h.ptr += (1 if c == '.' else 2)
							emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
							member = 2 if c == ':' else 1
							operand = 0
							continue
						}
						if c == ':' {
							h.ptr += 1
							hl = TOKEN_PUNCTUATION_DELIMITER
							break op_tok
						}
						// `?a`, `?"`, `?\n` character literals where a value must start (a
						// name before `?` makes it a ternary); like Ruby, `?ab` is not one
						if c == '?' && operand == 1 {
							p = h.ptr + (2 if c2 == '\\' else 1)
							c3 = ruby_byte(h, p)
							if c3 > ' ' {
								kind = utf8_span_end(h, p + 1, h.end)
								if c2 == '\\' || !is_ident_continue(c3) || !is_ident_continue(ruby_byte(h, kind)) {
									h.ptr = kind
									hl = TOKEN_STRING
									break value_tok
								}
							}
						}
						if ruby_is_op(c) || c == '.' {
							for {
								c2 = ruby_byte(h, h.ptr)
								if !ruby_is_op(c2) && c2 != '.' {
									break
								}
								h.ptr += 1
							}
							// `def ==(other)` names an operator method
							if decl == 1 {
								decl = 0
							}
							hl = TOKEN_OPERATOR
							break op_tok
						}
						h.ptr += 1
						hl = TOKEN_NONE
						break op_tok
					}
					// a literal opener, colored by the body kind in `s_flags`; the body
					// is scanned at the top of the loop
					hl = TOKEN_STRING_REGEX if (s_flags & 2) != 0 else (TOKEN_STRING_SPECIAL_SYMBOL if (s_flags & 4) != 0 else TOKEN_STRING)
					s_active = true
					s_depth = 0
					seg = h.ptr
					break tok
				}
				// a value token: a `/`, `%`, or `<<` next is an operator
				operand = 0
				break tok
			}
			// a punctuation or operator token: a value may start next
			operand = 1
		}
		// emit [`lhs`,`h.ptr`) as `hl`; a member access ends with any token
		emit(h, hl, lhs, h.ptr)
		member = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.ruby,
			Ruby_Carry{operand = operand, decl = decl, member = member, line_head = line_head, seg = seg, interp = interp, s_active = s_active, s_close = s_close, s_open = s_open, s_depth = s_depth, s_flags = s_flags, i_close = i_close, i_open = i_open, i_depth = i_depth, i_flags = i_flags, hd_len = hd_len, hd_delim = hd_delim, hd_strip = hd_strip, data = data})
		h.stream_depth = false
	}
}

// Whether the word at `p` can be a bare argument: 1 for a name that is not
// a keyword, 0 for a keyword such as the `if` of a trailing modifier.
ruby_arg_word :: proc(h: ^Lexer, p: u32) -> bool {
	e := p
	for e < h.end {
		if !is_ident_continue(byte_at(h, e)) {
			break
		}
		e += 1
	}
	return keyword_group(h, &ruby_words, p, e) == 0
}
