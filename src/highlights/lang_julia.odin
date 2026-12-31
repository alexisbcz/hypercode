// Ported from pierre/packages/highlights/src/langs/julia.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `hl_julia`. The high byte of a
// declaration value names the next name's capture: 1 a function, 2 a
// type, 3 a module. `where` shares its hash features with `while` and is
// matched directly.
julia_words := Keyword_Table{groups = {
	// 1: control flow and blocks
	{TOKEN_KEYWORD_CONTROL, "if elseif else for while break continue return try catch finally do begin end let quote"},
	// 2: next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "function macro"},
	// 3: next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "struct type"},
	// 4: next name is a module
	{TOKEN_KEYWORD_DECLARATION + 768, "module baremodule"},
	// 5: other declarations
	{TOKEN_KEYWORD_DECLARATION, "const local global mutable abstract primitive outer"},
	// 6
	{TOKEN_KEYWORD_IMPORT, "using import export public"},
	// 7
	{TOKEN_KEYWORD_OPERATOR, "in isa"},
	// 8
	{TOKEN_BOOLEAN, "true false"},
	// 9
	{TOKEN_CONSTANT_BUILTIN, "nothing missing undef Inf NaN pi im"},
}}

@(init, private = "file")
julia_words_init :: proc "contextless" () {
	keyword_table_init(&julia_words)
}

jl_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Whether the UTF-8 character at `p` is an operator: U+2190-21FF, U+2208-22FF
// but `∏ ∐ ∑ ∞ ∫`-`∳`, U+2A00-2AFF, `± ¬ × ÷`. Two rare paths share it.
jl_is_uni_op :: proc(h: ^Lexer, p: u32) -> bool {
	e := ((jl_byte(h, p) << 16) | (jl_byte(h, p + 1) << 8)) | jl_byte(h, p + 2)
	return e - 0xe28690 <= 0x12f || e - 0xe2a880 <= 0x33f ||
		e - 0xe28888 <= 0x337 && e - 0xe2888f > 2 && e != 0xe2889e && e - 0xe288ab > 8 || (e >> 8) == 0xc2b1 ||
		(e >> 8) == 0xc2ac || ((e >> 8) | 0x20) == 0xc3b7
}

// Token in the low byte and the next-name capture in the high byte, or -1
// for an ordinary name.
jl_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	v := keyword_value(h, &julia_words, lhs, rhs)
	if i32(v) >= 0 {
		return v
	}
	if rhs - lhs == 5 && match_at(h, lhs, "wher") && byte_at(h, lhs + 4) == 'e' {
		return TOKEN_KEYWORD_OPERATOR
	}
	return NONE
}

// Whether the parenthesised list opening at `p` closes on the same line
// and is followed by a single `=`: the short function definition
// `f(x) = x + 1`.
jl_defined_ahead :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	depth: u32
	for p < h.end {
		c := byte_at(h, p)
		if is_newline(c) {
			break
		}
		p += 1
		if c == '(' {
			depth += 1
		}
		if c == ')' {
			depth -= 1
			if depth == 0 {
				p = lex_skip_space_at(h, p)
				return jl_byte(h, p) == '=' && jl_byte(h, p + 1) != '='
			}
		}
	}
	return false
}

// Scan a string or command body from `h.ptr` with the bytes since `seg` still
// unemitted. `q` is the quote byte, `triple` selects the three-quote form,
// and `hl` the body's token. An interpolating body (`expand`) carries
// `name` variables and `$(` splices. Every form spans lines. Returns 1
// past the closer, 2 past a `$(` that opens a splice - emitted as
// punctuation.special, the caller lexes the expression - and 0 at `h.end`.
// `nested` is nonzero inside a splice, where a nested string keeps `$(`
// plain.
jl_string_body :: proc(h: ^Lexer, q: u32, triple, expand, raw: bool, nested, hl, seg: u32) -> u32 {
	seg := seg
	stop := h.ptr
	dollar := h.ptr
	for {
		// a new quote/backslash stop also forces a new `$` search below;
		// without interpolation a `$` never stops the scan
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, q, true, false)
			dollar = 0 if expand else stop
		}
		if expand && h.ptr > dollar {
			dollar = scan_find_special(h, h.ptr, stop, '$', false, false)
		}
		h.ptr = dollar if dollar < stop else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == q {
			if !triple || jl_byte(h, h.ptr + 1) == q && jl_byte(h, h.ptr + 2) == q {
				h.ptr += (3 if triple else 1)
				emit(h, hl, seg, h.ptr)
				return 1
			}
			h.ptr += 1
			continue
		}
		// a backslash or `$`: flush the body so far - a `$` that starts
		// nothing just rejoins the next flush, which merges with this one
		emit(h, hl, seg, h.ptr)
		seg = h.ptr
		c2: u32
		if c == '\\' {
			if raw {
				c2 = jl_byte(h, h.ptr + 1)
				h.ptr += (2 if in_set(c2, {'"', '\\'}) else 1)
				continue
			}
			e := lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = h.ptr
			continue
		}
		// `$`: a splice or a name
		c2 = jl_byte(h, h.ptr + 1)
		if c2 == '(' && nested == 0 {
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, seg, h.ptr)
			return 2
		}
		if is_ident_start(c2) && c2 != '$' {
			h.ptr += 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_VARIABLE, seg, h.ptr)
			seg = h.ptr
			continue
		}
		h.ptr += 1
	}
	emit(h, hl, seg, h.ptr)
	return 0
}

jl_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '$', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '\\', '^', '|', '~'})
}

// SCREAMING_CASE with an underscore: `MAX_ITER` is a constant, while
// `IO` and `PI` are types by Julia convention
jl_is_const_name :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	if !lex_is_const_case(h, lhs, rhs) {
		return false
	}
	p := lhs
	for p < rhs {
		if byte_at(h, p) == '_' {
			return true
		}
		p += 1
	}
	return false
}

// Saved when a chunk ends and loaded when the next one starts.
Julia_Carry :: struct #packed {
	str_kind, str_hl, seg, interp, interp_kind, expect, depth: u32,
	member, import_ctx, stmt_head, after_value: bool,
}

// Saved when the main loop stops inside a long line.
Julia_Locals :: struct #packed {
	str_kind, str_hl, seg, interp, interp_kind, expect, depth: u32,
	member, import_ctx, stmt_head, after_value, stream_root: bool,
}

// `str_kind` is 1 inside a `"` body, 2 inside `"""`, 3 and 4 for
// non-interpolating prefixes, 7 and 8 for `raw`, and 5 inside a backtick
// command, with `str_hl` the body's token and `seg` the start of the bytes
// not yet emitted; `interp` counts parentheses inside a `$(` splice and
// `interp_kind` remembers which body to return to. `expect` is the pending
// capture after a declaration keyword: 1 a function, 2 a type, 3 a
// module. `member` is 1 after `.`, `import_ctx` 1 on a using/import line,
// `stmt_head` 1 before the first token of a statement - where `f(x) = ...`
// defines `f` - and `after_value` 1 after a value, where `'` is the adjoint
// operator rather than a character literal. `depth` counts open brackets
// outside `$(` splices: a `;` inside them separates keyword arguments or
// matrix rows, not statements, so only a top-level `;` starts one. That
// also keeps `;f(` chains from rescanning the rest of the line for every
// call. All are checkpointed.
hl_julia :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JULIA)
	str_kind, str_hl, seg, interp, interp_kind, expect: u32
	member, import_ctx, stmt_head, after_value: bool
	depth: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Julia_Locals)^
		str_kind = saved.str_kind
		str_hl = saved.str_hl
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		expect = saved.expect
		member = saved.member
		import_ctx = saved.import_ctx
		stmt_head = saved.stmt_head
		after_value = saved.after_value
		depth = saved.depth
		stream_root = saved.stream_root
	} else {
		stmt_head = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.julia
			str_kind = saved.str_kind
			str_hl = saved.str_hl
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
			expect = saved.expect
			member = saved.member
			import_ctx = saved.import_ctx
			stmt_head = saved.stmt_head
			after_value = saved.after_value
			depth = saved.depth
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Julia_Locals)^ = {str_kind = str_kind, str_hl = str_hl, seg = seg, interp = interp,
				interp_kind = interp_kind, expect = expect, member = member, import_ctx = import_ctx,
				stmt_head = stmt_head, after_value = after_value, depth = depth, stream_root = stream_root}
			h.live_suspended = true
			return
		}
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
			status := jl_string_body(h, 96 if str_kind == 5 else 34, (str_kind & 1) == 0, str_kind <= 2 ||
				str_kind == 5, str_kind >= 7, interp, str_hl, seg)
			seg = h.ptr
			if status == 2 {
				interp_kind = str_kind
				interp = 1
				str_kind = 0
				seg = 0
				after_value = false
			} else if status == 1 {
				str_kind = 0
				seg = 0
				after_value = true
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		// a line break ends an import line and starts a statement
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			import_ctx = false
			stmt_head = true
			after_value = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := jl_byte(h, h.ptr + 1)
		c3 := jl_byte(h, h.ptr + 2)
		// `#= ... =#` nests
		if c == '#' {
			if c2 == '=' {
				lex_nested_block_comment(h, pack32("#="), pack32("=#"), TOKEN_COMMENT)
			} else {
				lex_line_comment(h, 1, TOKEN_COMMENT)
			}
			continue
		}
		// string and command openers are emitted at once; the body is
		// scanned at the top of the loop, where it can also resume after a
		// chunk boundary
		if c == '"' || c == '`' {
			str_kind = 5 if c == '`' else 1
			str_hl = TOKEN_STRING_SPECIAL if c == '`' else TOKEN_STRING
			if c == '"' && c2 == '"' && c3 == '"' {
				str_kind = 2
				h.ptr += 2
			}
			h.ptr += 1
			emit(h, str_hl, lhs, h.ptr)
			seg = h.ptr
			member = false
			continue
		}
		// `'`: the adjoint of a value, else a character literal
		if c == '\'' {
			if after_value && gap == lhs {
				h.ptr += 1
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				continue
			}
			e: u32
			if c2 == '\\' {
				e = lex_escape_end(h, h.ptr + 1)
			} else {
				e = utf8_span_end(h, h.ptr + 2, h.end)
			}
			// `'é'` carries hex digits after the escape
			for e < h.ptr + 12 {
				if !is_hex(jl_byte(h, e)) {
					break
				}
				e += 1
			}
			if c2 > ' ' && jl_byte(h, e) == '\'' {
				h.ptr = e + 1
				emit(h, TOKEN_STRING, lhs, h.ptr)
				after_value = true
			} else {
				h.ptr += 1
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				after_value = false
			}
			member = false
			continue
		}
		// `@macro` and `@.`
		if c == '@' && (is_ident_start(c2) || c2 == '.') {
			h.ptr += 2
			scan_ident_run(h, '!')
			emit(h, TOKEN_FUNCTION, lhs, h.ptr)
			after_value = false
			member = false
			continue
		}
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '_')
			// one SIMD test keeps ASCII names on the fast path; names over 16
			// bytes or with UTF-8 bytes look for an operator such as `∈ ≤ ÷ →`
			p := h.ptr - lhs
			if p > 16 || (bitmask(load128(h, lhs)) & ((u32(1) << (p & 31)) - 1)) != 0 {
				p = lhs
				for {
					mask := bitmask(load128(h, p))
					if mask == 0 {
						p += 16
						if p < h.ptr {
							continue
						}
						break
					}
					p += trailing_zeros(mask)
					if p >= h.ptr {
						break
					}
					if jl_is_uni_op(h, p) {
						h.ptr = p
						break
					}
					p = utf8_span_end(h, p + 1, h.end)
					if p >= h.ptr {
						break
					}
				}
				if h.ptr == lhs {
					h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					member = false
					after_value = false
					stmt_head = false
					continue
				}
			}
			// `push!` and other mutating names end in `!`
			if jl_byte(h, h.ptr) == '!' && jl_byte(h, h.ptr + 1) != '=' {
				h.ptr += 1
			}
			rhs := h.ptr
			p = lex_skip_space_at(h, rhs)
			// the byte right after the name, and the one after its blanks
			c2 = jl_byte(h, rhs)
			c3 = jl_byte(h, p)
			// `r"..."`, `raw"..."`, `b"..."`: a prefix, then a raw string body
			if c2 == '"' {
				emit(h, TOKEN_FUNCTION, lhs, rhs)
				str_hl = TOKEN_STRING_REGEX if rhs - lhs == 1 && c == 'r' else TOKEN_STRING
				str_kind = 3
				if jl_byte(h, rhs + 1) == '"' && jl_byte(h, rhs + 2) == '"' {
					str_kind = 4
					h.ptr += 2
				}
				if rhs - lhs == 3 {
					if match_at(h, lhs, "raw") {
						str_kind += 4
					}
				}
				h.ptr += 1
				emit(h, str_hl, rhs, h.ptr)
				seg = h.ptr
				member = false
				continue
			}
			kind := NONE if member || import_ctx else jl_word_hl(h, lhs, rhs)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				if (kind >> 8) != 0 {
					expect = kind >> 8
				}
				if hl == TOKEN_KEYWORD_IMPORT {
					import_ctx = true
				}
				// `end` closes an index or a block and stands as a value, as
				// does `begin` in `x[begin:end]`; a block `begin` ends its
				// line, whose break clears the flag again
				after_value = hl == TOKEN_BOOLEAN || hl == TOKEN_CONSTANT_BUILTIN ||
					rhs - lhs == 3 && match_at(h, lhs, "end") || rhs - lhs == 5 && match_at(h, lhs, "begin")
			} else {
				after_value = true
				if import_ctx {
					hl = TOKEN_NAMESPACE
				} else if expect != 0 {
					// `function Base.show(` qualifies the name; the
					// module part keeps the capture open
					if c2 == '.' {
						hl = TOKEN_NAMESPACE
					} else {
						hl = TOKEN_FUNCTION_DEFINITION
						if expect == 2 {
							hl = TOKEN_TYPE
						}
						if expect == 3 {
							hl = TOKEN_NAMESPACE
						}
						expect = 0
					}
				} else if member {
					hl = TOKEN_FUNCTION_METHOD if c3 == '(' else TOKEN_PROPERTY
				} else if jl_is_const_name(h, lhs, rhs) {
					hl = TOKEN_CONSTANT
				} else if is_upper(c) {
					hl = TOKEN_TYPE
				} else if c3 == '(' {
					// `f(x) = ...` at a statement head defines
					// f; the line scan runs only there
					hl = TOKEN_FUNCTION
					if stmt_head {
						if jl_defined_ahead(h, p) {
							hl = TOKEN_FUNCTION_DEFINITION
						}
					}
				} else {
					hl = TOKEN_VARIABLE
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			stmt_head = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			after_value = true
			stmt_head = false
			continue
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
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						str_kind = interp_kind
						interp_kind = 0
						seg = h.ptr
						member = false
						continue
					}
				}
			}
			if in_set(c, {')', ']', '}'}) {
				if depth != 0 {
					depth -= 1
				}
			} else {
				depth += 1
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			after_value = in_set(c, {')', ']', '}'})
			member = false
			stmt_head = false
			if c == '(' {
				expect = 0
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			after_value = false
			if c == ';' {
				stmt_head = depth == 0
				expect = 0
				import_ctx = false
			}
			continue
		}
		// `.name` selects a field; `.+` and `...` are operators
		if c == '.' && !jl_is_op(c2) {
			if c2 >= 0x80 && jl_is_uni_op(h, lhs + 1) {
				h.ptr = utf8_span_end(h, h.ptr + 2, h.end)
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				member = false
				after_value = false
				stmt_head = false
				continue
			}
			if c2 == '.' {
				h.ptr += 2
				if c3 == '.' {
					h.ptr += 1
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				after_value = false
			} else {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = true
				after_value = false
			}
			stmt_head = false
			continue
		}
		// `:sym` quotes a symbol; a `:` after a value is a range
		if c == ':' && !after_value && is_ident_start(c2) && c2 != '$' {
			h.ptr += 1
			scan_ident_run(h, '!')
			emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
			after_value = true
			stmt_head = false
			continue
		}
		if jl_is_op(c) || c == '.' {
			for {
				// a `#` comment opener is not an operator byte, so it ends the run
				c = jl_byte(h, h.ptr)
				if !jl_is_op(c) && c != '.' {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			after_value = false
			stmt_head = false
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
		stmt_head = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.julia,
			Julia_Carry{str_kind = str_kind, str_hl = str_hl, seg = seg, interp = interp, interp_kind = interp_kind, expect = expect, member = member, import_ctx = import_ctx, stmt_head = stmt_head, after_value = after_value, depth = depth})
		h.stream_depth = false
	}
}
