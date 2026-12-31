// Ported from pierre/packages/highlights/src/langs/perl.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `perl_word_hl` below. The quote-like
// operators - `q`, `qq`, `qw`, `qr`, `m`, `s`, `tr`, `y` - are matched
// in `perl_quote_kind`, the `__FILE__` family by a prefix check, and the
// one-letter repetition operator `x` and `undef` directly: `reverse`
// shares its hash features with `require` and stays out, and `undef` and
// `splice` share slot bits with `not` and `return` in every geometry that
// fits the range.
perl_words := Keyword_Table{groups = {
	// 1: control
	{0, "do if for else last next redo goto until elsif while unless return foreach"},
	// 2: declaration, next name is a function
	{0, "sub"},
	// 3: declaration, next name is a namespace
	{0, "package"},
	// 4: declaration
	{0, "my our local state"},
	// 5: import
	{0, "no use require"},
	// 6: word operators
	{0, "eq ge gt le lt ne or and cmp not xor"},
	// 7: built-in functions
	{0,
		"lc uc die map pop ref chop each eval exit grep join keys open push sort warn bless chomp " +
		"close defined delete exists index print shift split length printf scalar substr values " +
		"unshift sprintf"},
	// 8: special blocks
	{0, "BEGIN END"},
	// 9: say, its own group so the table hash stays sparse
	{0, "say"},
	{0, "time wantarray"},
}}

@(init, private = "file")
perl_words_init :: proc "contextless" () {
	keyword_table_init(&perl_words)
}

perl_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// The token for a bare word, or -1 for an ordinary identifier. Bit 8 marks
// `sub` and bit 9 `package`, whose next name is a definition; bit 10 a
// built-in without arguments, after which `/` divides.
perl_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	g := keyword_group(h, &perl_words, lhs, rhs)
	if g == 0 {
		n := rhs - lhs
		if n == 1 && byte_at(h, lhs) == 'x' {
			n = lex_skip_space_at(h, rhs)
			if n + 1 < h.end && match_at(h, n, "=>") || perl_byte(h, n) == '}' && byte_at(h, lhs - 1) == '{' {
				return NONE
			}
			return TOKEN_KEYWORD_OPERATOR
		}
		// the wide load stays inside the input slack
		if n == 5 && match_at(h, lhs, "undef") {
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
		return TOKEN_KEYWORD_IMPORT
	}
	if g == 6 {
		return TOKEN_KEYWORD_OPERATOR
	}
	if g == 8 {
		return TOKEN_KEYWORD
	}
	if g == 10 {
		return TOKEN_FUNCTION | 1024
	}
	return TOKEN_FUNCTION
}

// The quote-like operator spelled by the word [lhs,rhs): 1 for `q`/`qw`,
// 2 for `qq`, 3 for `m`/`qr`, 4 for `s`/`tr`/`y` - two bodies - or 0.
perl_quote_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := rhs - lhs
	w := load32(h, lhs) & 0xffff
	if n == 1 {
		w &= 255
		if w == 'q' {
			return 1
		}
		if w == 'm' {
			return 3
		}
		if w == 's' || w == 'y' {
			return 4
		}
		return 0
	}
	if n == 2 {
		if w == pack32("qw") {
			return 1
		}
		if w == pack32("qq") {
			return 2
		}
		if w == pack32("qr") {
			return 3
		}
		if w == pack32("tr") {
			return 4
		}
	}
	return 0
}

perl_closer :: proc(open: u32) -> u32 {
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

// Scan a quoted body from `h.ptr` with the bytes since `seg` still unemitted:
// up to the `close` byte at nesting depth zero, where `open` is the byte
// that nests - zero when none - and `depth` the nesting already open.
// `flags` bit 0 enables escapes and `name`/`@name` interpolation, bit 1
// colors the body as a regex, and bit 2 skips a backslash and the next
// character as text (`'...'`, `q`, `qw`). Returns 1 past the closer, 0
// at `h.end`, in the low bit, and the nesting depth still open in the bits
// above.
perl_quote_body :: proc(h: ^Lexer, close, open, depth, flags, seg: u32) -> u32 {
	depth := depth
	seg := seg
	status: bool
	hl := TOKEN_STRING_REGEX if (flags & 2) != 0 else TOKEN_STRING
	stop := h.ptr
	mark := h.ptr
	for {
		// the next closer or backslash and the next opener, `$`, or `@`
		// before it are each found with one SIMD hop and rescanned only
		// once `h.ptr` passes them
		if h.ptr >= stop || h.ptr > mark {
			mark = scan_find3(h, h.ptr, open if open != 0 else close, '$' if (flags & 1) != 0 else close,
				'@' if (flags & 1) != 0 else close)
		}
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, close, (flags & 5) != 0, false)
		}
		h.ptr = mark if mark < stop else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == close {
			h.ptr += 1
			if depth != 0 {
				depth -= 1
				continue
			}
			status = true
			break
		}
		if open != 0 && c == open {
			depth += 1
			h.ptr += 1
			continue
		}
		e: u32
		if c == '\\' {
			e = lex_escape_end(h, h.ptr)
			if (flags & 4) != 0 {
				h.ptr = e
				continue
			}
			emit(h, hl, seg, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = h.ptr
			continue
		}
		// `name`, `${name}`, `@name`: interpolated variables
		c2 := perl_byte(h, h.ptr + 1)
		if is_ident_start(c2) || c == '$' && c2 == '{' {
			emit(h, hl, seg, h.ptr)
			e = h.ptr
			h.ptr += 1
			if c2 == '{' {
				c2 = scan_find3(h, h.ptr + 1, '}', '{', '\n')
				if perl_byte(h, c2) == '}' {
					h.ptr = c2 + 1
				}
			} else {
				lex_scan_ident(h)
			}
			emit(h, TOKEN_VARIABLE, e, h.ptr)
			seg = h.ptr
			continue
		}
		h.ptr += 1
	}
	emit(h, hl, seg, h.ptr)
	return u32(status) | (depth << 1)
}

perl_range_eq :: proc(h: ^Lexer, a, b, n: u32) -> bool {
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
// delimiter (`<<~`); bit 8 makes it a word closer that any non-letter may
// follow (`=cut # end`; see `line_delimiter_ends`). An unterminated body
// runs to `h.end` and, in streaming, checkpoints the delimiter so the next
// chunk keeps looking for it. Shared by heredocs and POD.
perl_line_delimited :: proc(h: ^Lexer, delim, n, mode, hl: u32) {
	body := h.ptr
	for h.ptr < h.end {
		line := h.ptr
		if (mode & 1) != 0 {
			line = lex_skip_space_at(h, line)
		}
		if line + n <= h.end && perl_range_eq(h, line, delim, n) && line_delimiter_ends(h, line + n, mode) {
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

perl_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '.', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Perl_Carry :: struct #packed {
	operand, line_head, s_active, s_second, hd_strip, data: bool,
	decl, member, seg, s_close, s_open, s_depth, s_flags, hd_len, hd_delim: u32,
}

// Saved when the main loop stops inside a long line.
Perl_Locals :: struct #packed {
	operand, line_head, s_active, s_second, hd_strip, data, stream_root: bool,
	decl, member, seg, s_close, s_open, s_depth, s_flags, hd_len, hd_delim: u32,
}

// An open quoted body is described by `s_close`, `s_open`, `s_depth`, and
// `s_flags` - see `perl_quote_body` - with `s_active` 1 while it is being
// scanned, `seg` the start of its bytes not yet emitted, and `s_second` 1
// when a second body follows, as in `s/a/b/`. `operand` is 1 where a
// value may start, so `/` opens a match. `decl` is 1 after `sub` and 2
// after `package`; `member` is 1 after `->` or `::`. `line_head` is 1 until
// the first token of a line, where POD and `__END__` count. A heredoc
// opener leaves `hd_len`, `hd_delim`, and `hd_strip` pending until the line
// break. `data` is 1 after `__END__`. All are checkpointed.
hl_perl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PERL)
	lhs, hl: u32
	operand: bool
	decl, member: u32
	line_head: bool
	seg: u32
	s_active: bool
	s_close, s_open, s_depth, s_flags: u32
	s_second: bool
	hd_len, hd_delim: u32
	hd_strip, data, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Perl_Locals)^
		operand = saved.operand
		decl = saved.decl
		member = saved.member
		line_head = saved.line_head
		seg = saved.seg
		s_active = saved.s_active
		s_close = saved.s_close
		s_open = saved.s_open
		s_depth = saved.s_depth
		s_flags = saved.s_flags
		s_second = saved.s_second
		hd_len = saved.hd_len
		hd_delim = saved.hd_delim
		hd_strip = saved.hd_strip
		data = saved.data
		stream_root = saved.stream_root
	} else {
		line_head = true
		operand = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.perl
			operand = saved.operand
			decl = saved.decl
			member = saved.member
			line_head = saved.line_head
			seg = saved.seg
			s_active = saved.s_active
			s_close = saved.s_close
			s_open = saved.s_open
			s_depth = saved.s_depth
			s_flags = saved.s_flags
			s_second = saved.s_second
			hd_len = saved.hd_len
			hd_delim = saved.hd_delim
			hd_strip = saved.hd_strip
			data = saved.data
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Perl_Locals)^ = {operand = operand, decl = decl, member = member, line_head = line_head,
				seg = seg, s_active = s_active, s_close = s_close, s_open = s_open, s_depth = s_depth, s_flags = s_flags,
				s_second = s_second, hd_len = hd_len, hd_delim = hd_delim, hd_strip = hd_strip, data = data,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails, innermost first: `literal` opens a quoted body,
		// `value_tok` and `op_tok` set what may follow, and `tok` emits
		// [`lhs`,`h.ptr`) as `hl` and clears `member`
		tok: {
			op_tok: {
				value_tok: {
					literal: {
						gap := h.ptr
						// everything after `__END__` or `__DATA__` is data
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
								c = perl_byte(h, h.ptr)
								if is_newline(c) {
									h.ptr += 1
									if c == '\r' && perl_byte(h, h.ptr) == '\n' {
										h.ptr += 1
									}
									emit_gap(h, gap, h.ptr)
									perl_line_delimited(h, hd_delim, hd_len, u32(hd_strip), TOKEN_STRING)
									hd_len = 0
									line_head = true
									operand = true
									continue
								}
							}
						}
						// an open quoted body; `seg` is zero across a chunk boundary, where
						// the body resumes at the chunk start
						if s_active {
							if h.ptr >= h.end {
								seg = 0
								break
							}
							if seg == 0 {
								seg = h.ptr
							}
							status := perl_quote_body(h, s_close, s_open, s_depth, s_flags, seg)
							s_depth = status >> 1
							seg = h.ptr
							if (status & 1) != 0 {
								// `s{a}{b}` opens its second body with fresh brackets;
								// `s/a/b/` continues to the next closer
								if s_second {
									s_second = false
									if s_open != 0 {
										h.ptr = lex_skip_space_at(h, h.ptr)
										emit_gap(h, seg, h.ptr)
										seg = h.ptr
										s_open = perl_byte(h, h.ptr)
										s_close = perl_closer(s_open)
										if s_open == s_close || h.ptr >= h.end {
											s_active = false
											seg = 0
										} else {
											h.ptr += 1
											emit(h, TOKEN_STRING_REGEX, seg, h.ptr)
											seg = h.ptr
										}
									}
								} else {
									// a match or substitution carries its flag letters
									if (s_flags & 2) != 0 {
										lex_scan_ident(h)
										emit(h, TOKEN_STRING_REGEX, seg, h.ptr)
									}
									s_active = false
									seg = 0
									operand = false
								}
							}
							continue
						}
						scan_whitespace(h)
						if lex_gap_has_break(h, gap, h.ptr) {
							line_head = true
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
						c2 := perl_byte(h, h.ptr + 1)
						c3 := perl_byte(h, h.ptr + 2)
						at_head := line_head
						line_head = false
						if c == '#' {
							lex_line_comment(h, 1, TOKEN_COMMENT)
							continue
						}
						// POD: a `=word` line opens documentation that runs to `=cut`
						if at_head && c == '=' && is_letter(c2) {
							store32(h, DELIMITER, pack32("=cut"))
							perl_line_delimited(h, DELIMITER, 4, 8, TOKEN_COMMENT_DOC)
							line_head = true
							operand = true
							continue
						}
						if at_head && c == '_' && (match_at(h, lhs, "__END__") ||
							match_at(h, lhs, "__DATA__")) &&
								!is_ident_continue(perl_byte(h, lhs + (8 if c3 == 'D' else 7))) {
							data = true
							continue
						}
						p: u32
						kind: u32
						// heredoc openers: `<<EOF`, `<<"EOF"`, `<<'EOF'`, `<<~EOF`, where a
						// term may start, or glued to a name after a blank the way a print
						// filehandle takes one (`print STDERR <<EOF`, `print `fh` <<'SQL'`);
						// a digit before the blank keeps `1 <<BITS` a shift
						if c == '<' && c2 == '<' {
							p = h.ptr + 2
							hd_strip = c3 == '~'
							if hd_strip {
								p += 1
							}
							kind = perl_byte(h, p)
							if (kind == '"' || kind == '\'' || is_upper(kind)) && (operand || hd_strip ||
								!at_head && lhs > gap && !is_digit(byte_at(h, gap - 1)) && lex_heredoc_argument(h, p)) {
								if kind == '"' || kind == '\'' {
									hd_delim = p + 1
									h.ptr = scan_find_special(h, hd_delim, h.end, kind, false, true)
									hd_len = h.ptr - hd_delim
									if perl_byte(h, h.ptr) == kind {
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
						// quoted strings and backticks; the body is scanned at the top of
						// the loop
						if in_set(c, {'"', '\'', '`'}) {
							h.ptr += 1
							s_close = c
							s_open = 0
							s_flags = 1 if c != '\'' else 4
							s_second = false
							break literal
						}
						// `/regex/` in operand position
						if c == '/' && operand {
							h.ptr += 1
							s_close = '/'
							s_open = 0
							s_flags = 3
							s_second = false
							break literal
						}
						// sigils: `x`, `@x`, `%x`, `$#x`, `${x}`, `$_`, `$1`, `$$`, `&sub`
						if in_set(c, {'$', '%', '&', '@'}) {
							p = h.ptr + 1
							if c == '$' && c2 == '#' {
								p += 1
							}
							kind = perl_byte(h, p)
							if is_ident_start(kind) ||
								c == '$' && (is_digit(kind) || kind == '{' ||
									!is_space(kind) && kind != 0 && c2 != '#') {
								h.ptr = p
								if is_ident_continue(kind) {
									// `foo`::bar` keeps its package path
									for {
										lex_scan_ident(h)
										if perl_byte(h, h.ptr) != ':' || perl_byte(h, h.ptr + 1) != ':' ||
											!is_ident_start(perl_byte(h, h.ptr + 2)) {
											break
										}
										h.ptr += 2
									}
								} else if kind == '{' {
									p = scan_find3(h, h.ptr + 1, '}', '{', '\n')
									if perl_byte(h, p) == '}' {
										h.ptr = p + 1
									}
								} else {
									h.ptr += 1
								}
								hl = TOKEN_FUNCTION if c == '&' else (TOKEN_VARIABLE_SPECIAL if !is_ident_start(kind) else TOKEN_VARIABLE)
								break value_tok
							}
						}
						if is_ident_start(c) {
							lex_scan_ident(h)
							rhs := h.ptr
							p = lex_skip_space_at(h, rhs)
							// quote-like operators: `q{}`, `qw()`, `m//`, `s///`, `tr///`
							kind = 0 if member != 0 else perl_quote_kind(h, lhs, rhs)
							if kind != 0 {
								s_open = perl_byte(h, p)
								// the delimiter is any punctuation except `,`, `;`, `=`,
								// `)`, and `}`, which follow a name used as a word instead
								if s_open > ' ' && s_open < 128 && !is_ident_continue(s_open) && s_open != ',' && s_open != ';' && !in_set(s_open, {')', '=', '}'}) && (s_open != '#' ||
									p <= rhs) {
									h.ptr = p + 1
									s_close = perl_closer(s_open)
									if s_close == s_open {
										s_open = 0
									}
									s_flags = 4 if kind == 1 else (3 if kind >= 3 else 1)
									s_second = kind == 4
									break literal
								}
							}
							kind = NONE if member != 0 else perl_word_hl(h, lhs, rhs)
							if i32(kind) >= 0 {
								hl = kind & 255
								decl = (kind >> 8) & 3
								operand = hl != TOKEN_VARIABLE_SPECIAL && kind < 1024
							} else {
								pc := perl_byte(h, p)
								path := rhs + 1 < h.end && match_at(h, rhs, "::")
								operand = false
								if decl != 0 {
									hl = TOKEN_FUNCTION_DEFINITION if decl == 1 else TOKEN_NAMESPACE
									// a `::` path keeps the head open
									if !path {
										decl = 0
									}
								} else if member == 1 {
									hl = TOKEN_FUNCTION_METHOD if pc == '(' else TOKEN_PROPERTY
								} else {
									// `Foo::Bar` is a package, `Foo::bar(` a function
									if path {
										hl = TOKEN_NAMESPACE
									} else if pc == '(' {
										hl = TOKEN_FUNCTION
										operand = true
									} else if lex_is_const_case(h, lhs, rhs) {
										hl = TOKEN_CONSTANT
									} else if is_upper(byte_at(h, lhs)) {
										hl = TOKEN_NAMESPACE if member == 2 else TOKEN_TYPE
									} else {
										// a bare lowercase word before `=>` or alone
										// inside `{}` is a hash key; otherwise it
										// names a function
										hl = TOKEN_STRING_SPECIAL_SYMBOL if p + 1 < h.end && match_at(h, p, "=>") ||
											pc == '}' && byte_at(h, lhs - 1) == '{' else TOKEN_FUNCTION
										operand = true
									}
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
							operand = in_set(c, {'(', '[', '{'})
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
						// `->` and `::` name a member
						if c == '-' && c2 == '>' || c == ':' && c2 == ':' {
							h.ptr += 2
							emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
							member = 2 if c == ':' else 1
							operand = false
							continue
						}
						if c == ':' {
							h.ptr += 1
							hl = TOKEN_PUNCTUATION_DELIMITER
							break op_tok
						}
						if perl_is_op(c) {
							for perl_is_op(perl_byte(h, h.ptr)) {
								// a match opener ends the run, but `//` is defined-or
								if h.ptr > lhs && perl_byte(h, h.ptr) == '/' && (h.ptr != lhs + 1 || c != '/') {
									break
								}
								h.ptr += 1
							}
							hl = TOKEN_OPERATOR
							break op_tok
						}
						h.ptr += 1
						hl = TOKEN_NONE
						break op_tok
					}
					// a quoted-body opener, colored by the body kind in `s_flags`; the body
					// is scanned at the top of the loop
					hl = TOKEN_STRING_REGEX if (s_flags & 2) != 0 else TOKEN_STRING
					s_active = true
					s_depth = 0
					seg = h.ptr
					break tok
				}
				// a value token: a `/` next is an operator, not a match
				operand = false
				break tok
			}
			// a punctuation or operator token: a value may start next
			operand = true
		}
		// emit [`lhs`,`h.ptr`) as `hl`; a member access ends with any token
		emit(h, hl, lhs, h.ptr)
		member = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.perl,
			Perl_Carry{operand = operand, decl = decl, member = member, line_head = line_head, seg = seg, s_active = s_active, s_close = s_close, s_open = s_open, s_depth = s_depth, s_flags = s_flags, s_second = s_second, hd_len = hd_len, hd_delim = hd_delim, hd_strip = hd_strip, data = data})
		h.stream_depth = false
	}
}
