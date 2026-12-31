// Ported from pierre/packages/highlights/src/langs/blood.wat (Apache-2.0)
#+private
package highlights

Blood_State :: struct {
	blood_stack: [128]u16,
}

blood_live_stack :: proc(h: ^Lexer) -> []u8 {
	return (([^]u8)(&h.blood_stack))[:size_of(h.blood_stack)]
}

// Low byte is the token; high byte encodes context:
// 1 = expect function definition (fn)
// 2 = expect type name (struct, enum, trait, type, service, layer, bundle)
// 3 = expect namespace name (namespace)
// 4 = contextual concurrency keyword before `{` (fork, all, race, race_ok)
// 5 = contextual concurrency keyword before `{` or `(` (scope)
// 6 = contextual concurrency keyword before `(` (with_timeout)
// 7 = contextual prelude type before `<` (simd, buf)
// `where` shares its hash features with `while`, so `blood_word_hl` matches it directly.
blood_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	{TOKEN_KEYWORD_DECLARATION + 512, "struct enum trait type service layer bundle"},
	{TOKEN_KEYWORD_DECLARATION + 768, "namespace"},
	{TOKEN_KEYWORD_DECLARATION, "let const impl test prop"},
	{TOKEN_KEYWORD,
		"pub priv mut move view linear shareable extern default dyn requires ensures needs fails " +
		"from is quote"},
	{TOKEN_KEYWORD_CONTROL,
		"if else match loop while for in continue return break try catch defer errdefer provide " +
		"assert fail"},
	{TOKEN_KEYWORD_CONTROL + 1024, "fork all race race_ok"},
	{TOKEN_KEYWORD_CONTROL + 1280, "scope"},
	{TOKEN_KEYWORD_CONTROL + 1536, "with_timeout"},
	{TOKEN_TYPE_BUILTIN + 1792, "simd buf"},
	{TOKEN_TYPE_BUILTIN, "bool str u8 u16 u32 u64 i8 i16 i32 i64 f16 f32 f64 Self"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_VARIABLE_SPECIAL, "self"},
}}

@(init, private = "file")
blood_words_init :: proc "contextless" () {
	keyword_table_init(&blood_words)
}

blood_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	hl := keyword_value(h, &blood_words, lhs, rhs)
	if hl == NONE {
		if rhs - lhs == 5 && match_at(h, lhs, "where") {
			return TOKEN_KEYWORD
		}
	}
	return hl
}

// Raw string opener at `h.ptr`: `r` followed by zero or more `#` and `"`.
// Emits the opener as string and returns hashes + 1, or 0 with `h.ptr` unmoved.
blood_raw_open :: proc(h: ^Lexer) -> u32 {
	p := h.ptr + 1
	for byte_in_range(h, p) == '#' {
		p += 1
	}
	if byte_in_range(h, p) != '"' {
		return 0
	}
	p += 1
	emit(h, TOKEN_STRING, h.ptr, p)
	p -= h.ptr
	h.ptr += p
	return p - 1
}

// Scan raw string body to its closing `"` + `hashes` `#` or `h.end`.
// Returns 1 when closed.
blood_raw_body :: proc(h: ^Lexer, hashes: u32) -> bool {
	for {
		h.ptr = lex_find_byte(h, h.ptr, '"')
		if h.ptr >= h.end {
			break
		}
		q := h.ptr + 1
		seen: u32 = 0
		for seen < hashes {
			if byte_in_range(h, q) != '#' {
				break
			}
			seen += 1
			q += 1
		}
		if seen == hashes {
			h.ptr = q
			return true
		}
		h.ptr += 1
	}
	return false
}

// Scan a `"` or `"""` string body in a single SIMD pass via `scan_find3`.
// Both ordinary and block strings in Blood span literal line breaks and
// support backslash escapes, `$$`, `name`, and `${expr}` interpolation.
// Returns 1 past closing quote, 2 past `${`, or 0 at `h.end`.
blood_string_body :: proc(h: ^Lexer, triple: bool, seg: u32, skip_braced: bool) -> u32 {
	seg := seg
	for {
		h.ptr = scan_find3(h, h.ptr, '"', '\\', '$')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == '"' {
			if !triple || byte_in_range(h, h.ptr + 1) == '"' && byte_in_range(h, h.ptr + 2) == '"' {
				h.ptr += (3 if triple else 1)
				emit(h, TOKEN_STRING, seg, h.ptr)
				return 1
			}
			h.ptr += 1
			continue
		}
		if c == '\\' {
			string_escape_at(h, seg)
			seg = h.ptr
			continue
		}
		seg = string_dollar_at(h, seg, 1, u32(skip_braced))
		if i32(seg) >= 0 {
			continue
		}
		return 2
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return 0
}

// Update `h.sig_angle` for `<` and `>` inside an active parameter list, ignoring
// `->` and `=>` arrows.
blood_sig_angles :: proc(h: ^Lexer, p, e: u32) {
	p := p
	prev: u32
	for p < e {
		c := byte_at(h, p)
		if c == '<' {
			h.sig_angle += 1
		} else if c == '>' && prev != '-' && prev != '=' {
			sig_angle_drop(h, 1)
		}
		prev = c
		p += 1
	}
}

blood_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Blood_Carry :: struct #packed {
	expect, raw_open, str_kind, seg, interp, interp_kind, stack_bytes: u32,
	member: bool,
}

// Saved when the main loop stops inside a long line.
Blood_Locals :: struct #packed {
	expect, raw_open, str_kind, seg, interp, interp_kind, stack_bytes: u32,
	member, stream_root: bool,
}

// Checkpointed state:
// - `expect`: 1=fn decl, 2=type decl, 3=namespace decl
// - `member`: 1 after `.`
// - `raw_open`: raw string hash count + 1
// - `str_kind`: 1=`"`, 2=`"""`, with `seg` holding unemitted start (0 across chunks)
// - `interp` / `interp_kind`: active `${...}` brace depth and enclosing string kind
// - `stack_bytes`: bytes used in `h.blood_stack`. Blood allows 128 active
// interpolations. The innermost stays in locals, leaving up to 127
// two-byte outer frames, each (kind << 14) | braceDepth.
hl_blood :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BLOOD)
	lhs, hl, expect: u32
	member: bool
	raw_open, str_kind, seg, interp, interp_kind, stack_bytes: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Blood_Locals)^
		expect = saved.expect
		member = saved.member
		raw_open = saved.raw_open
		str_kind = saved.str_kind
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		stack_bytes = saved.stack_bytes
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.blood
			expect = saved.expect
			member = saved.member
			raw_open = saved.raw_open
			str_kind = saved.str_kind
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
			stack_bytes = saved.stack_bytes
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Blood_Locals)^ = {expect = expect, member = member, raw_open = raw_open,
				str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, stack_bytes = stack_bytes,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// resume an open raw string body
		if raw_open != 0 && h.ptr < h.end {
			lhs = h.ptr
			if blood_raw_body(h, raw_open - 1) {
				raw_open = 0
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			continue
		}
		// resume an open `"` or `"""` string body (also flushes an opener at `h.end`)
		if str_kind != 0 {
			status := blood_string_body(h, str_kind == 2, seg if seg != 0 else h.ptr, stack_bytes >= 254 ||
				interp > 0x3fff)
			seg = 0
			if status == 2 {
				// push outer interpolation frame if already nested inside `${...}`
				if interp != 0 {
					h.blood_stack[stack_bytes / 2] = u16((interp_kind << 14) | interp)
					stack_bytes += 2
				}
				interp_kind = str_kind
				interp = 1
				str_kind = 0
			} else if status == 1 {
				str_kind = 0
			}
			if h.ptr >= h.end {
				break
			}
			continue
		}
		// shared tails: `op_tok` clears `h.sig_pattern`; `tok` emits [`lhs`,`h.ptr`) as `hl`
		// and clears `member` and `expect`.
		tok: {
			op_tok: {
				gap := h.ptr
				scan_whitespace(h)
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs = h.ptr
				c := byte_at(h, h.ptr)
				c2 := byte_in_range(h, h.ptr + 1)
				c3 := byte_in_range(h, h.ptr + 2)
				// shebang on first line of document
				if lhs == h.doc_start && c == '#' && c2 == '!' {
					lex_line_comment(h, 2, TOKEN_COMMENT)
					continue
				}
				// `//` line comments and `///` doc comments (no `/* */` in Blood)
				if c == '/' && c2 == '/' {
					lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' else TOKEN_COMMENT)
					continue
				}
				// attributes and pins: `@name`, `@#name`, `@a.b`
				if c == '@' && (is_ident_start(c2) || c2 == '#' && is_ident_start(c3)) {
					h.ptr += (2 if c2 == '#' else 1)
					for {
						scan_ident_run(h, '_')
						if byte_in_range(h, h.ptr) != '.' || !is_ident_start(byte_in_range(h, h.ptr + 1)) {
							break
						}
						h.ptr += 1
					}
					emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
					member = false
					continue
				}
				// quote holes and splices: `${`, `$(name)`, `name`
				if c == '$' {
					if c2 == '{' {
						h.ptr += 2
						hl = TOKEN_PUNCTUATION_SPECIAL
						break op_tok
					}
					if c2 == '(' && is_ident_start(c3) {
						h.ptr += 2
						scan_ident_run(h, '_')
						if byte_in_range(h, h.ptr) == ')' {
							h.ptr += 1
						}
						hl = TOKEN_STRING_SPECIAL_SYMBOL
						break op_tok
					}
					if is_ident_start(c2) && c2 != '$' {
						h.ptr += 1
						scan_ident_run(h, '_')
						hl = TOKEN_STRING_SPECIAL_SYMBOL
						break op_tok
					}
				}
				// raw strings `r"..."`, `r#"..."#`
				if c == 'r' && (c2 == '"' || c2 == '#') {
					raw_open = blood_raw_open(h)
					if raw_open != 0 {
						member = false
						expect = 0
						h.sig_pattern = false
						continue
					}
				}
				// bytes / c strings: `b"..."`, `c"..."` (no interpolation)
				if (c == 'b' || c == 'c') && c2 == '"' && (c3 != '"' || byte_in_range(h, h.ptr + 3) != '"') {
					h.ptr += 1
					emit(h, TOKEN_STRING, lhs, h.ptr)
					lex_string(h, '"', true, TOKEN_STRING)
					member = false
					expect = 0
					h.sig_pattern = false
					continue
				}
				// `"""` block strings and `"` strings
				if c == '"' {
					seg = lhs
					if c2 == '"' && c3 == '"' {
						h.ptr += 3
						str_kind = 2
					} else {
						h.ptr += 1
						str_kind = 1
					}
					member = false
					expect = 0
					h.sig_pattern = false
					continue
				}
				// char literals `'...'`
				if c == '\'' {
					lex_string(h, '\'', false, TOKEN_STRING)
					member = false
					expect = 0
					h.sig_pattern = false
					continue
				}
				// numbers: integer-only tuple index in member context (`t.0.0`), else full number
				if is_digit(c) {
					if member {
						for {
							h.ptr += 1
							if h.ptr >= h.end {
								break
							}
							if !is_digit(byte_at(h, h.ptr)) {
								break
							}
						}
					} else {
						lex_scan_number(h)
					}
					hl = TOKEN_NUMBER
					break op_tok
				}
				// identifiers, raw identifiers (`r#ident`), and keywords
				if is_ident_start(c) && c != '$' {
					kind: u32
					if c == 'r' && c2 == '#' && is_ident_start(c3) && c3 != '$' {
						h.ptr += 2
						scan_ident_run(h, '_')
						kind = NONE
					} else {
						scan_ident_run(h, '_')
						kind = NONE if member || expect != 0 else blood_word_hl(h, lhs, h.ptr)
					}
					rhs := h.ptr
					p := lex_skip_space_at(h, rhs)
					ctx: u32
					// validate contextual keywords (high byte 4..7)
					if i32(kind) >= 1024 {
						ctx = kind >> 8
						c2 = byte_in_range(h, p)
						if ctx == 4 {
							if c2 != '{' {
								kind = NONE
							}
						}
						if ctx == 5 {
							if c2 != '{' && c2 != '(' {
								kind = NONE
							}
						}
						if ctx == 6 {
							if c2 != '(' {
								kind = NONE
							}
						}
						if ctx == 7 {
							if c2 != '<' {
								kind = NONE
							}
						}
					}
					if i32(kind) >= 0 {
						hl = kind & 255
						ctx = kind >> 8
						if ctx <= 3 {
							expect = ctx
						}
						// keep `h.sig_pattern` across parameter modifiers like `mut`, `move`, `view`
						if sig_active(h) && hl != TOKEN_KEYWORD {
							h.sig_pattern = false
						}
					} else {
						if expect != 0 {
							// companion fn qualifier (`fn Line.total`) and dotted namespace (`namespace shop.cart`)
							// keep `expect` across the dot until the final segment
							if byte_in_range(h, p) == '.' && (expect == 1 || expect == 3) {
								hl = TOKEN_NAMESPACE if expect == 3 else (TOKEN_TYPE if is_upper(c) else TOKEN_NAMESPACE)
							} else {
								hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else (TOKEN_TYPE if expect == 2 else TOKEN_NAMESPACE)
								if expect == 1 {
									h.sig_fn_pend = true
									h.sig_fn_angle = 0
								}
								expect = 0
							}
						} else if member {
							if is_upper(c) {
								hl = TOKEN_CONSTRUCTOR
							} else {
								hl = TOKEN_FUNCTION_METHOD if byte_in_range(h, p) == '(' else TOKEN_PROPERTY
							}
						} else if sig_active(h) && h.sig_pattern && h.sig_obscure == 0 {
							hl = TOKEN_VARIABLE_PARAMETER
						} else if byte_in_range(h, p) == '(' {
							hl = TOKEN_CONSTRUCTOR if is_upper(c) else TOKEN_FUNCTION
						} else if lex_is_const_case(h, lhs, rhs) {
							hl = TOKEN_CONSTANT
						} else {
							hl = TOKEN_TYPE if is_upper(c) else TOKEN_VARIABLE
						}
						h.sig_pattern = false
					}
					emit(h, hl, lhs, rhs)
					member = false
					continue
				}
				// brackets, including `${...}` interpolation closing `}` and fn signature tracking
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					h.ptr += 1
					if interp != 0 {
						if c == '{' {
							interp += 1
						}
						if c == '}' {
							interp -= 1
							if interp == 0 {
								str_kind = interp_kind
								// pop outer interpolation frame if present
								if stack_bytes != 0 {
									stack_bytes -= 2
									frame := u32(h.blood_stack[stack_bytes / 2])
									interp_kind = frame >> 14
									interp = frame & 0x3fff
								} else {
									interp_kind = 0
								}
								seg = h.ptr
								hl = TOKEN_PUNCTUATION_SPECIAL
								break tok
							}
						}
					}
					if c == '(' {
						h.sig_parens += 1
						if h.sig_fn_angle == 0 {
							if h.sig_fn_pend {
								sig_mark(h)
							}
							h.sig_fn_pend = false
						}
						h.sig_pattern = true
					} else {
						h.sig_pattern = false
						if c == ')' {
							if sig_active(h) {
								sig_unmark(h)
							}
							if h.sig_parens > 0 {
								h.sig_parens -= 1
							}
						} else {
							if h.sig_fn_pend && h.sig_fn_angle == 0 {
								h.sig_fn_pend = false
							}
							if sig_active(h) {
								if in_set(c, {'[', '{'}) {
									h.sig_obscure += 1
								} else if h.sig_obscure > 0 {
									h.sig_obscure -= 1
								}
							}
						}
					}
					hl = TOKEN_PUNCTUATION_BRACKET
					break tok
				}
				// `..`, `..=`, `...` range operators vs `.` member access / dotted decl path
				if c == '.' {
					if c2 == '.' {
						h.ptr += (3 if c3 == '=' || c3 == '.' else 2)
						hl = TOKEN_OPERATOR
						break op_tok
					}
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					if expect == 1 || expect == 3 {
						member = false
					} else {
						member = true
						expect = 0
					}
					h.sig_pattern = false
					continue
				}
				// delimiters `,`, `;`, `:`, `::`
				if in_set(c, {',', ':', ';'}) {
					h.ptr += (2 if c == ':' && c2 == ':' else 1)
					h.sig_pattern = c == ',' && h.sig_obscure == 0 && h.sig_angle == 0
					if c == ';' && sig_active(h) && h.sig_obscure == 0 {
						sig_unmark(h)
					}
					hl = TOKEN_PUNCTUATION_DELIMITER
					break tok
				}
				// operators
				if blood_is_op(c) {
					for {
						h.ptr += 1
						if h.ptr >= h.end {
							break
						}
						c2 = byte_at(h, h.ptr)
						if !blood_is_op(c2) {
							break
						}
						// do not swallow a `//` comment after an operator
						if c2 == '/' && byte_in_range(h, h.ptr + 1) == '/' {
							break
						}
					}
					if h.sig_fn_pend {
						sig_angle_ops(h, lhs, h.ptr)
					}
					if sig_active(h) {
						blood_sig_angles(h, lhs, h.ptr)
					}
					hl = TOKEN_OPERATOR
					break op_tok
				}
				// fallback: advance one UTF-8 code point
				h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
				hl = TOKEN_NONE
			}
			h.sig_pattern = false
		}
		emit(h, hl, lhs, h.ptr)
		member = false
		expect = 0
	}
	live_stack_used(h, LANGUAGE_BLOOD, stack_bytes)
	if stream_root {
		checkpoint_save(h, &h.checkpoints.blood,
			Blood_Carry{expect = expect, member = member, raw_open = raw_open, str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, stack_bytes = stack_bytes})
		h.stream_depth = false
	}
}
