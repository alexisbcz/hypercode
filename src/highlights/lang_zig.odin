// Ported from pierre/packages/highlights/src/langs/zig.wat (Apache-2.0)
#+private
package highlights

// Each group's value is its token with the group number in the high byte;
// the groups that also drive lexer context are checked by number in
// `hl_zig`. `comptime` is absent on purpose: the table hash sees only the
// first two bytes, the last byte, and the length, which are identical for
// `continue`, so the two words can never share a table and `comptime` is
// matched directly. The one-byte names `c` and `_` are below the table's
// minimum length and are matched directly too.
zig_words := Keyword_Table{groups = {
	// 1: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	// 2: declaration, next name is a variable
	{TOKEN_KEYWORD_DECLARATION + 512, "const var"},
	// 3: declaration
	{TOKEN_KEYWORD_DECLARATION + 768, "struct enum union opaque"},
	// 4: control, a payload paren may follow
	{TOKEN_KEYWORD_CONTROL + 1024, "if"},
	// 5: control, payload paren, label target
	{TOKEN_KEYWORD_CONTROL + 1280, "for while"},
	// 6: control, label target unless inline
	{TOKEN_KEYWORD_CONTROL + 1536, "switch"},
	// 7: control, a label may follow
	{TOKEN_KEYWORD_CONTROL + 1792, "break continue"},
	// 8: control, payload bars may follow
	{TOKEN_KEYWORD_CONTROL + 2048, "else catch errdefer"},
	// 9: control
	{TOKEN_KEYWORD_CONTROL + 2304, "return defer try suspend nosuspend resume"},
	// 10: import
	{TOKEN_KEYWORD_IMPORT, "export"},
	// 11: word operators
	{TOKEN_KEYWORD_OPERATOR, "and or orelse"},
	// 12: primitive types
	{TOKEN_TYPE_BUILTIN,
		"bool void noreturn type anyerror anyframe anytype comptime_int comptime_float anyopaque " +
		"isize usize f16 f32 f64 f80 f128 c_char c_short c_ushort c_int c_uint c_long c_ulong " +
		"c_longlong c_ulonglong c_longdouble"},
	// 13: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 14: builtin constants
	{TOKEN_CONSTANT_BUILTIN, "null unreachable undefined"},
	// 15: keyword, may prefix a labeled loop
	{TOKEN_KEYWORD + 3840, "inline"},
	// 16: keywords
	{TOKEN_KEYWORD + 4096,
		"asm test error pub noinline extern packed threadlocal volatile allowzero noalias " +
		"addrspace align callconv linksection"},
}}

@(init, private = "file")
zig_words_init :: proc "contextless" () {
	keyword_table_init(&zig_words)
}

zig_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

zig_is_ident_start :: proc(c: u32) -> bool {
	return is_letter(c) || c == '_'
}

// End of the ASCII identifier run [A-Za-z0-9_] starting at `p` - 16 bytes
// per step, clamped to `h.end`. Zig identifiers are ASCII, so unlike
// `scan_ident_run` this stops at bytes >= 0x80 instead of absorbing a UTF-8
// sequence into the name.
zig_ident_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		w := load128(h, p)
		mask := bitmask(vec_or(vec_le(vec_sub(vec_or(w, splat(' ')), splat('a')), splat(25)),
			vec_or(vec_le(vec_sub(w, splat('0')), splat('\t')), vec_eq(w, splat('_'))))) ~ 65535
		if mask != 0 {
			p += trailing_zeros(mask)
			break
		}
		p += 16
	}
	if p > h.end {
		p = h.end
	}
	return p
}

zig_is_digit_for_base :: proc(c, base: u32) -> bool {
	return is_hex(c) if base == 16 else c - '0' < base
}

// Zig separators occur only between two digits.
zig_scan_digits :: proc(h: ^Lexer, p, base: u32) -> u32 {
	p := p
	start := p
	for p < h.end {
		if zig_is_digit_for_base(byte_at(h, p), base) {
			p += 1
			continue
		}
		if p == start || byte_at(h, p) != '_' {
			break
		}
		if p + 1 >= h.end || !zig_is_digit_for_base(byte_at(h, p + 1), base) {
			break
		}
		p += 1
	}
	return p
}

// Single-line strings, code-point literals, and quoted identifiers share
// the same escape grammar.
zig_string :: proc(h: ^Lexer, quote, hl: u32) {
	seg := h.ptr
	h.ptr += 1
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, true)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			break
		}
		if is_newline(c) {
			break
		}
		// the scan stops only on the quote, a line break, or a backslash, so
		// the rest of the body is the escape case
		if c != '\\' {
			break
		}
		emit(h, hl, seg, h.ptr)
		e := h.ptr + 1
		if e < h.end {
			c = byte_at(h, e)
			if !is_newline(c) {
				e += 1
				if c == 'x' {
					e = scan_hex_run(h, e, 2)
				}
				// a code point escape holds at most six hex digits
				if c == 'u' && zig_byte(h, e) == '{' {
					e = scan_hex_run(h, e + 1, 6)
					if zig_byte(h, e) == '}' {
						e += 1
					}
				}
			}
		}
		e = utf8_span_end(h, e, h.end)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = h.ptr
	}
	emit(h, hl, seg, h.ptr)
}

// Classify the name [lhs,rhs): the token in the low byte and the table
// group in the high byte, or -1 for a plain name. Arbitrary-width `iN` and
// `uN` names are primitive types.
zig_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	width: u32
	g := keyword_value(h, &zig_words, lhs, rhs)
	if i32(g) < 0 {
		if rhs - lhs == 1 {
			if byte_at(h, lhs) == 'c' || byte_at(h, lhs) == '_' {
				// a member `std.c` is a plain name; `0..c` is a range
				if lhs > h.src_base && byte_at(h, lhs - 1) == '.' {
					if lhs - 1 == h.src_base || byte_at(h, lhs - 2) != '.' {
						return NONE
					}
				}
				return TOKEN_VARIABLE_SPECIAL
			}
			return NONE
		}
		// the one word the table cannot hold; the wide load stays inside the
		// input slack, as in the table's own compare
		if rhs - lhs == 8 && match_at(h, lhs, "comptime") {
			return TOKEN_KEYWORD
		}
		if byte_at(h, lhs) == 'i' || byte_at(h, lhs) == 'u' {
			p := lhs + 1
			for p < rhs {
				if !is_digit(byte_at(h, p)) {
					return NONE
				}
				if width > 6553 {
					return NONE
				}
				width = width * 10 + (byte_at(h, p) - '0')
				if width > 65535 {
					return NONE
				}
				p += 1
			}
			return TOKEN_TYPE_BUILTIN
		}
		return NONE
	}
	return g
}

zig_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Zig_Carry :: struct #packed {
	expect_func, expect_label, expect_type, expect_var, label_colon, payload, prev_dot, want_break_label,
		want_payload_paren: bool,
	paren_depth, payload_ready: u32,
	payload_parens: u64,
}

// Saved when the main loop stops inside a long line.
Zig_Locals :: struct #packed {
	expect_func, expect_label, expect_type, expect_var, label_colon, payload, prev_dot, want_break_label,
		want_payload_paren, stream_root: bool,
	paren_depth, payload_ready: u32,
	payload_parens: u64,
}

hl_zig :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ZIG)
	expect_func, expect_label, expect_type, expect_var: bool
	hl: u32
	label_colon: bool
	lhs, paren_depth: u32
	payload: bool
	payload_parens: u64
	payload_ready: u32
	prev_dot, want_break_label, want_payload_paren, stream_root, value2: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Zig_Locals)^
		expect_func = saved.expect_func
		expect_label = saved.expect_label
		expect_type = saved.expect_type
		expect_var = saved.expect_var
		label_colon = saved.label_colon
		paren_depth = saved.paren_depth
		payload = saved.payload
		payload_parens = saved.payload_parens
		payload_ready = saved.payload_ready
		prev_dot = saved.prev_dot
		want_break_label = saved.want_break_label
		want_payload_paren = saved.want_payload_paren
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.zig
			expect_func = saved.expect_func
			expect_label = saved.expect_label
			expect_type = saved.expect_type
			expect_var = saved.expect_var
			label_colon = saved.label_colon
			paren_depth = saved.paren_depth
			payload = saved.payload
			payload_parens = saved.payload_parens
			payload_ready = saved.payload_ready
			prev_dot = saved.prev_dot
			want_break_label = saved.want_break_label
			want_payload_paren = saved.want_payload_paren
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Zig_Locals)^ = {expect_func = expect_func, expect_label = expect_label,
				expect_type = expect_type, expect_var = expect_var, label_colon = label_colon, paren_depth = paren_depth,
				payload = payload, payload_parens = payload_parens, payload_ready = payload_ready, prev_dot = prev_dot,
				want_break_label = want_break_label, want_payload_paren = want_payload_paren, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails, innermost first: `tok_type` ends a type annotation,
		// and `tok` emits [`lhs`,`h.ptr`) as `hl` and ends a member access
		tok: {
			tok_type: {
				gap := h.ptr
				scan_whitespace(h)
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs = h.ptr
				c := byte_at(h, h.ptr)
				p := zig_byte(h, h.ptr + 1)
				q: u32
				// Zig has only line comments. `///` and `//!` are documentation;
				// `////` starts an ordinary line comment.
				if c == '/' && p == '/' {
					q = zig_byte(h, h.ptr + 2)
					hl = TOKEN_COMMENT_DOC if q == '!' || q == '/' && zig_byte(h, h.ptr + 3) != '/' else TOKEN_COMMENT
					lex_line_comment(h, 2, hl)
					continue
				}
				// Context may cross whitespace and comments, but not another token.
				if want_break_label && c != ':' {
					want_break_label = false
				}
				if label_colon && c != ':' {
					label_colon = false
				}
				if (expect_func || expect_label) && !zig_is_ident_start(c) && (c != '@' || p != '"') {
					expect_func = false
					expect_label = false
				}
				if want_payload_paren && c != '(' {
					want_payload_paren = false
				}
				// an armed fn head expects its parameter paren immediately
				if h.sig_fn_pend && c != '(' {
					h.sig_fn_pend = false
				}
				if (payload_ready & u32(c != '|' || p == '|' || p == '=')) != 0 {
					payload_ready = 0
				}
				// Each `\\` line is one segment of a raw multiline string.
				if c == '\\' && p == '\\' {
					lex_line_comment(h, 2, TOKEN_STRING)
					prev_dot = false
					continue
				}
				if c == '"' || c == '\'' {
					zig_string(h, c, TOKEN_STRING)
					prev_dot = false
					expect_type = false
					continue
				}
				// Quoted identifiers keep declaration, label, and member context.
				if c == '@' && p == '"' {
					hl = TOKEN_VARIABLE
					if expect_func {
						hl = TOKEN_FUNCTION_DEFINITION
						// a quoted fn name arms the parameter machine too
						h.sig_fn_pend = true
					}
					if expect_label {
						hl = TOKEN_LABEL
					}
					if expect_type {
						hl = TOKEN_TYPE
					}
					if prev_dot {
						hl = TOKEN_PROPERTY
					}
					h.ptr += 1
					emit(h, hl, lhs, h.ptr)
					zig_string(h, '"', hl)
					expect_func = false
					expect_label = false
					expect_type = false
					expect_var = false
					prev_dot = false
					continue
				}
				// Builtin identifiers are functions, except import primitives.
				if c == '@' && zig_is_ident_start(p) {
					h.ptr += 2
					h.ptr = zig_ident_end(h, h.ptr)
					hl = TOKEN_FUNCTION
					if h.ptr - lhs == 7 && match_at(h, lhs, "@import") ||
						h.ptr - lhs == 8 && match_at(h, lhs, "@cImport") {
						hl = TOKEN_KEYWORD_IMPORT
					}
					break tok_type
				}
				base: u32
				if is_digit(c) {
					base = 10
					if c == '0' {
						c = zig_byte(h, lhs + 1)
						if c == 'b' {
							base = 2
						}
						if c == 'o' {
							base = 8
						}
						if c == 'x' {
							base = 16
						}
					}
					if base != 10 && zig_is_digit_for_base(zig_byte(h, lhs + 2), base) {
						h.ptr = zig_scan_digits(h, lhs + 2, base)
					} else {
						base = 10
						h.ptr = zig_scan_digits(h, lhs, 10)
					}
					if (base == 10 ||
						base == 16) && zig_byte(h, h.ptr) == '.' &&
							zig_is_digit_for_base(zig_byte(h, h.ptr + 1), base) {
						h.ptr = zig_scan_digits(h, h.ptr + 1, base)
					}
					c = zig_byte(h, h.ptr) | ' '
					if base == 10 && c == 'e' || base == 16 && c == 'p' {
						p = h.ptr + 1
						q = zig_byte(h, p)
						if q == '+' || q == '-' {
							p += 1
						}
						if is_digit(zig_byte(h, p)) {
							h.ptr = zig_scan_digits(h, p, 10)
						}
					}
					hl = TOKEN_NUMBER
					break tok_type
				}
				if zig_is_ident_start(c) {
					h.ptr += 1
					h.ptr = zig_ident_end(h, h.ptr)
					hl = zig_word_hl(h, lhs, h.ptr)
					word: u32
					if i32(hl) >= 0 {
						// the table group rides in the high byte, see `zig_word_hl`
						word = hl >> 8
						hl &= 255
						if word == 1 {
							expect_func = true
						}
						if word == 2 {
							expect_var = true
						}
						if word == 4 || word == 5 {
							want_payload_paren = true
						}
						if word == 7 {
							want_break_label = true
						}
						if word == 8 {
							payload_ready = 1
						}
						if hl == TOKEN_TYPE_BUILTIN || hl == TOKEN_CONSTANT_BUILTIN {
							break tok_type
						}
						break tok
					}
					p = lex_skip_space_at(h, h.ptr)
					// the byte after the name's blanks
					q = zig_byte(h, p)
					hl = TOKEN_VARIABLE
					if expect_func {
						hl = TOKEN_FUNCTION_DEFINITION
						// an fn name arms the parameter machine for its paren
						h.sig_fn_pend = true
					}
					if expect_label {
						hl = TOKEN_LABEL
					}
					if expect_type {
						hl = TOKEN_TYPE
					}
					if prev_dot {
						hl = TOKEN_FUNCTION_METHOD if q == '(' else TOKEN_PROPERTY
					}
					if hl == TOKEN_VARIABLE && q == '(' {
						hl = TOKEN_FUNCTION
					}
					if hl == TOKEN_VARIABLE && is_upper(byte_at(h, lhs)) {
						hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, h.ptr) else TOKEN_TYPE
					}
					value: bool
					// Container fields are properties; block/loop prefixes are labels.
					// A `const` inside a preceding type (`[]const u8`) sets
					// `expect_var`, so a marked parameter list overrides that gate. A
					// name right after `..` or `[` is a slice or array sentinel
					// (`buf[0..n :0]`, `[N:0]u8`), neither field nor label.
					if (!expect_var || sig_active(h)) && q == ':' {
						q = lex_line_byte_before(h, lhs)
						value = q != '.' && q != '['
					} else {
						value = false
					}
					if value {
						q = lex_skip_space_at(h, p + 1)
						base = 0
						word = 0
						// only a top-level `name:` can be a label, so the lookahead
						// for its loop keyword is skipped inside parameter lists
						if paren_depth == 0 && zig_is_ident_start(zig_byte(h, q)) {
							p = zig_ident_end(h, q)
							word = keyword_group(h, &zig_words, q, p)
							if word == 15 {
								base = 1
								q = lex_skip_space_at(h, p)
								if zig_is_ident_start(zig_byte(h, q)) {
									p = zig_ident_end(h, q)
									word = keyword_group(h, &zig_words, q, p)
								}
							}
						}
						if paren_depth == 0 && (zig_byte(h, q) == '{' || word == 5 || base == 0 && word == 6) {
							hl = TOKEN_LABEL
							label_colon = true
						} else if paren_depth == 0 {
							hl = TOKEN_PROPERTY
						} else {
							// an annotated name at the top level of a marked fn
							// list is a parameter (Zed's parameter name capture)
							if sig_active(h) && h.sig_pattern && h.sig_obscure == 0 {
								hl = TOKEN_VARIABLE_PARAMETER
							}
						}
					}
					// ZON adds bare nan/inf values to Zig's literal syntax. Keep
					// declarations, members, calls, and labels in their name roles.
					if hl == TOKEN_VARIABLE && !expect_var && h.ptr - lhs == 3 && (match_at(h, lhs, "nan") ||
						match_at(h, lhs, "inf")) {
						hl = TOKEN_NUMBER
					}
					expect_func = false
					expect_label = false
					expect_var = false
					// a name consumes parameter position; keyword modifiers such as
					// `comptime` take the keyword path above and leave it alone
					h.sig_pattern = false
					break tok_type
				}
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					if c == '(' {
						paren_depth += 1
						if want_payload_paren {
							payload_parens |= (u64(1) << (u64(paren_depth) & 63))
						}
						want_payload_paren = false
						expect_func = false
						// parameter machine: the paren may open the armed fn list
						// and puts the next name in parameter position
						h.sig_parens += 1
						if h.sig_fn_pend {
							sig_mark(h)
						}
						h.sig_fn_pend = false
						h.sig_pattern = true
					}
					if c == ')' && paren_depth != 0 {
						payload_ready = u32((payload_parens >> (u64(paren_depth) & 63)) & 1)
						payload_parens &= ~(u64(1) << (u64(paren_depth) & 63))
						paren_depth -= 1
					}
					if c != '(' {
						h.sig_pattern = false
						if c == ')' {
							if sig_active(h) {
								sig_unmark(h)
							}
							if h.sig_parens > 0 {
								h.sig_parens -= 1
							}
						} else if sig_active(h) {
							if c == '[' || c == '{' {
								h.sig_obscure += 1
							} else if h.sig_obscure > 0 {
								h.sig_obscure -= 1
							}
						}
					}
					h.ptr += 1
					hl = TOKEN_PUNCTUATION_BRACKET
					break tok
				}
				// Arrows are delimiters in Zig's highlight query.
				if c == '=' && p == '>' || c == '-' && p == '>' {
					h.ptr += 2
					if c == '=' {
						payload_ready = 1
					}
					hl = TOKEN_PUNCTUATION_DELIMITER
					break tok
				}
				if c == '.' {
					// `zig_byte` reads as 0 at or past `h.end`, so matching a printable
					// byte there proves it is inside the range: both advances below
					// land at or before `h.end` and need no clamp.
					if p == '.' && zig_byte(h, h.ptr + 2) == '.' {
						h.ptr += 3
						hl = TOKEN_VARIABLE_SPECIAL
						break tok
					}
					if in_set(p, {'*', '.', '?'}) {
						h.ptr += 2
						hl = TOKEN_OPERATOR
						break tok
					}
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					prev_dot = true
					h.sig_pattern = false
					continue
				}
				if in_set(c, {',', ':', ';'}) {
					if c == ':' {
						if want_break_label {
							expect_label = true
							want_break_label = false
						} else {
							// `: (` opens a while loop's continue expression
							// (`while (i < n) : (i += 1)`), not a type annotation
							if !label_colon {
								if zig_byte(h, lex_skip_space_at(h, h.ptr + 1)) != '(' {
									expect_type = true
								}
							}
						}
					}
					label_colon = false
					h.ptr += 1
					// a comma returns to parameter position; a top-level `;` proves
					// the marked list was not a parameter list after all
					h.sig_pattern = c == ','
					if c == ';' && sig_active(h) && h.sig_obscure == 0 {
						sig_unmark(h)
					}
					hl = TOKEN_PUNCTUATION_DELIMITER
					break tok
				}
				// Payload captures use bracket-colored bars, unlike bitwise operators.
				if (u32(c == '|') & (u32(payload) | (payload_ready & u32(p != '|' && p != '=')))) != 0 {
					h.ptr += 1
					payload = !payload
					payload_ready = 0
					hl = TOKEN_PUNCTUATION_BRACKET
					break tok
				}
				if zig_is_op(c) {
					for {
						c = byte_at(h, h.ptr)
						p = zig_byte(h, h.ptr + 1)
						if (c == '-' || c == '=') && p == '>' || c == '/' && p == '/' {
							break
						}
						q = zig_byte(h, h.ptr + 2)
						// `c` is an operator byte, so `*`..`-` holds only `*`, `+`,
						// and `-`: `base` marks the wrapping and saturating `+%`,
						// `-|`, and `*%`, and `wide` marks `<<` and `>>`; both take
						// a trailing `=`
						base = u32(c - '*' <= 3 && (p == '%' || p == '|'))
						wide := p == c && (c | 2) == '>'
						h.ptr += ((base | u32(wide)) | u32(p == '=' && c != '?' && c != '~' ||
							p == c && (c - '*' <= 1 || c == '|'))) + 1 + ((base | u32(wide)) & u32(q == '='))
						// `<<|` saturates, with an optional `=`
						if wide && c == '<' && q == '|' {
							h.ptr += u32(zig_byte(h, h.ptr + 1) == '=') + 1
						}
						if h.ptr >= h.end || !zig_is_op(byte_at(h, h.ptr)) {
							break
						}
					}
					hl = TOKEN_OPERATOR
					break tok
				}
				// Invalid bytes remain lossless and always advance.
				h.ptr += 1
				hl = TOKEN_NONE
				break tok
			}
			expect_type = false
		}
		emit(h, hl, lhs, h.ptr)
		prev_dot = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.zig,
			Zig_Carry{expect_func = expect_func, expect_label = expect_label, expect_type = expect_type, expect_var = expect_var, label_colon = label_colon, paren_depth = paren_depth, payload = payload, payload_parens = payload_parens, payload_ready = payload_ready, prev_dot = prev_dot, want_break_label = want_break_label, want_payload_paren = want_payload_paren})
		h.stream_depth = false
	}
}
