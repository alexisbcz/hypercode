// Ported from pierre/packages/highlights/src/langs/ocaml.wat (Apache-2.0)
#+private
package highlights

// group order is the dispatch order in `ml_word_hl` below
ml_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL,
		"do if of to for try done else then when with begin match while downto assert function " +
		"lazy"},
	// 2: value bindings, next name may be a function
	{TOKEN_KEYWORD_DECLARATION + 256, "let and rec nonrec"},
	// 3: type declarations
	{TOKEN_KEYWORD_DECLARATION + 512, "type"},
	// 4: modules, next name is a module
	{TOKEN_KEYWORD_DECLARATION + 1024, "module functor sig struct open include"},
	// 5: other declarations
	{TOKEN_KEYWORD_DECLARATION,
		"in as val end fun new class object method mutable private virtual inherit external " +
		"exception constraint initializer"},
	// 6: word operators
	{TOKEN_KEYWORD_OPERATOR, "or mod asr lsl lsr lor land lxor"},
	// 7: built-in types
	{TOKEN_TYPE_BUILTIN, "int exn ref char bool list unit array bytes float option string"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
ml_words_init :: proc "contextless" () {
	keyword_table_init(&ml_words)
}

ml_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Token in the low byte; bit 8 marks a value binding whose next name may
// be a function, bit 9 a type declaration, bit 10 a module head. -1 means
// an ordinary identifier.
ml_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &ml_words, lhs, rhs)
}

// A character literal starts at the tick `p` when a single character - an
// escape, or one code point - sits between it and a closing tick. Any
// other tick begins a type variable such as 'a or ends a name like x'.
// A line break never sits inside one: a stream chunk ends there.
ml_is_char_literal :: proc(h: ^Lexer, p: u32) -> bool {
	if p + 1 >= h.end {
		return false
	}
	c := byte_at(h, p + 1)
	if c == '\\' {
		return true
	}
	e := utf8_span_end(h, p + 2, h.end)
	return e < h.end && byte_at(h, e) == '\'' && !is_newline(c)
}

ml_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	c := ml_byte(h, p + 1)
	q := p + 2
	if c == 'x' {
		return scan_hex_run(h, q, 2)
	}
	if c == 'U' {
		return scan_hex_run(h, q, 8)
	}
	if c == 'u' {
		if ml_byte(h, q) != '{' {
			return scan_hex_run(h, q, 4)
		}
		q = scan_hex_run(h, q + 1, 6)
		return q + u32(ml_byte(h, q) == '}')
	}
	n := u32(c == 'o') + 2
	if n == 3 || is_digit(c) {
		for {
			if n != 0 && is_digit(ml_byte(h, q)) {
				q += 1
				n -= 1
			} else {
				break
			}
		}
		return q
	}
	return lex_escape_end(h, p)
}

// Returns 1 when a `"` string, the only kind that spans lines, is open at `h.end`.
ml_string :: proc(h: ^Lexer, quote: u32, skip: bool) -> bool {
	seg := h.ptr
	h.ptr += u32(skip)
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, quote != '"')
		if h.ptr >= h.end {
			emit(h, TOKEN_STRING, seg, h.ptr)
			return quote == '"'
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			break
		}
		if c != '\\' {
			break
		}
		if quote != '"' {
			c = ml_byte(h, h.ptr + 1)
			if is_newline(c) {
				break
			}
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		seg = ml_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, seg)
		h.ptr = seg
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

// `s` is the depth times 4, plus 2 for a doc comment and 1 inside a string,
// shifted left by `shift`; returns it at `h.end`, or 0 once the comment closes.
// F# (`shift` 4) adds 0x1000000 in a verbatim string, 0x2000000 in `"""`.
ml_comment :: proc(h: ^Lexer, skip, s, shift: u32) -> u32 {
	s := s
	s = s >> (shift & 31)
	lhs := h.ptr
	hl := TOKEN_COMMENT_DOC if (s & 2) != 0 else TOKEN_COMMENT
	h.ptr += skip
	for {
		c: u32
		if (s & 1) != 0 {
			if (s & 0x3000000) != 0 {
				h.ptr = lex_find_byte(h, h.ptr, '"')
				if h.ptr >= h.end {
					break
				}
				c = ml_byte(h, h.ptr + 1)
				if (s & 0x2000000) != 0 {
					if c == '"' && ml_byte(h, h.ptr + 2) == '"' {
						h.ptr += 3
						s &= ~u32(33554433)
						continue
					}
				} else {
					if c == '"' {
						h.ptr += 2
						continue
					}
					s &= ~u32(16777217)
				}
				h.ptr += 1
				continue
			}
			h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
			if h.ptr >= h.end {
				break
			}
			c = u32(byte_at(h, h.ptr) == '"')
			h.ptr += (2 - c)
			if h.ptr > h.end {
				h.ptr = h.end
			}
			s = s ~ c
			continue
		}
		// wide loads may read the input slack past `h.end`
		for h.ptr < h.end {
			w := load128(h, h.ptr)
			w1 := load128(h, h.ptr + 1)
			mask := bitmask(vec_or(vec_or(vec_and(vec_eq(w, splat('(')), vec_eq(w1, splat('*'))), vec_and(vec_eq(w, splat('*')), vec_eq(w1, splat(')')))),
				vec_eq(w, splat('"'))))
			if mask != 0 {
				h.ptr += trailing_zeros(mask)
				break
			}
			h.ptr += 16
		}
		if h.ptr >= h.end {
			h.ptr = h.end
			break
		}
		c = byte_at(h, h.ptr)
		if c == '"' {
			if ml_byte(h, h.ptr + 1) == '\'' && h.ptr > h.src_base {
				c = byte_at(h, h.ptr - 1)
				if c == '\'' || c == '\\' && h.ptr - 1 > h.src_base && byte_at(h, h.ptr - 2) == '\'' {
					h.ptr += 2
					continue
				}
			}
			if shift != 0 {
				if ml_byte(h, h.ptr + 1) == '"' && ml_byte(h, h.ptr + 2) == '"' {
					h.ptr += 3
					s |= 0x2000001
					continue
				}
				if h.ptr > h.src_base && byte_at(h, h.ptr - 1) == '@' {
					s |= 0x1000000
				}
			}
			h.ptr += 1
			s |= 1
			continue
		}
		// a pair whose second byte is at or past `h.end` lies in the slack
		if h.ptr + 1 >= h.end {
			h.ptr = h.end
			break
		}
		h.ptr += 2
		s += (4 if c == '(' else ~u32(3))
		if s >= 4 {
			continue
		}
		s = 0
		break
	}
	emit(h, hl, lhs, h.ptr)
	return s << (shift & 31)
}

ml_is_symbol :: proc(c: u32) -> bool {
	return in_set(c, {'!', '$', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Ocaml_Carry :: struct #packed {
	expect, member, open: u32,
	type_mode, after_value, last_module: bool,
}

// Saved when the main loop stops inside a long line.
Ocaml_Locals :: struct #packed {
	expect, member, open: u32,
	type_mode, after_value, last_module, stream_root: bool,
}

// `expect` is the pending capture: 1 after `let`, `and`, or `rec` - the
// name is a function when arguments follow it - 2 after `type`, whose
// name follows any `'a` parameters, and 3 after a module keyword.
// `type_mode` is 1 inside a type annotation or constructor argument list,
// where lowercase names are types; `member` is 1 after `.` and 2 after a
// module's `.`; `after_value` is 1 after a value - a name, a literal, or
// a closer - so the head of an application can be told from its
// arguments; `open` is 1 inside a string and the `ml_comment` state inside
// a comment. All are checkpointed.
hl_ocaml :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_OCAML)
	lhs, hl, expect, member: u32
	type_mode, after_value, last_module: bool
	open: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Ocaml_Locals)^
		expect = saved.expect
		member = saved.member
		type_mode = saved.type_mode
		after_value = saved.after_value
		last_module = saved.last_module
		open = saved.open
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.ocaml
			expect = saved.expect
			member = saved.member
			type_mode = saved.type_mode
			after_value = saved.after_value
			last_module = saved.last_module
			open = saved.open
		}
		if open != 0 {
			open = u32(ml_string(h, '"', false)) if open == 1 else ml_comment(h, 0, open, 0)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Ocaml_Locals)^ = {expect = expect, member = member, type_mode = type_mode,
				after_value = after_value, last_module = last_module, open = open, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails: `value_tok` and `op_tok` set `after_value`, and `tok` emits
		// [`lhs`,`h.ptr`) as `hl` and clears `member`
		tok: {
			op_tok: {
				value_tok: {
					gap := h.ptr
					scan_whitespace(h)
					emit_gap(h, gap, h.ptr)
					if h.ptr >= h.end {
						break
					}
					lhs = h.ptr
					c := byte_at(h, h.ptr)
					c2 := ml_byte(h, h.ptr + 1)
					c3 := ml_byte(h, h.ptr + 2)
					n: u32
					// `(* ... *)` nests; `(** ... *)` documents
					if c == '(' && c2 == '*' {
						n = u32(c3 == '*' && ml_byte(h, h.ptr + 3) != ')')
						open = ml_comment(h, 2, 4 | (n << 1), 0)
						continue
					}
					// strings span lines; `{id|...|id}` is a quoted string with no escapes
					if c == '"' {
						open = u32(ml_string(h, '"', true))
						member = 0
						after_value = true
						continue
					}
					q: u32
					if c == '{' && (c2 == '|' || is_lower(c2) && ml_byte(h, ml_id_end(h, h.ptr + 1)) == '|') {
						q = h.ptr + 1
						ml_quoted(h, lhs, q, ml_id_end(h, q))
						member = 0
						after_value = true
						continue
					}
					rhs: u32
					p: u32
					// `{%ext|...|}` and `{%%ext id|...|id}` quoted extensions: the marker
					// and name as in `[%ext]`, then a quoted string keyed by the id
					if c == '{' && c2 == '%' {
						p = h.ptr + 2
						if ml_byte(h, p) == '%' {
							p += 1
						}
						h.ptr = p
						scan_ident_run(h, '.')
						rhs = h.ptr
						q = rhs
						if ml_byte(h, q) == ' ' {
							q += 1
						}
						n = ml_id_end(h, q)
						if rhs > p && ml_byte(h, n) == '|' {
							emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, p)
							emit(h, TOKEN_ATTRIBUTE, p, rhs)
							ml_quoted(h, rhs, q, n)
							member = 0
							after_value = true
							continue
						}
						h.ptr = lhs
					}
					if c == '\'' && ml_is_char_literal(h, h.ptr) {
						ml_string(h, '\'', true)
						member = 0
						after_value = true
						continue
					}
					// a name glued to a prefix byte
					if is_ident_start(c2) {
						// `'a` type variables
						if c == '\'' {
							h.ptr += 1
							scan_ident_run(h, '\'')
							hl = TOKEN_TYPE
							break tok
						}
						// ` `Variant ` polymorphic variants
						if c == '`' {
							h.ptr += 1
							lex_scan_ident(h)
							hl = TOKEN_VARIANT
							break tok
						}
						// `~label`, `~label:`, `?opt` argument labels. The `:` glued to a
						// label introduces its argument, not a type, and that argument is
						// one atom, so a name after it does not head an application.
						if c == '~' || c == '?' {
							h.ptr += 1
							lex_scan_ident(h)
							hl = TOKEN_VARIABLE_PARAMETER
							if ml_byte(h, h.ptr) != ':' || ml_byte(h, h.ptr + 1) == ':' {
								break tok
							}
							emit(h, hl, lhs, h.ptr)
							lhs = h.ptr
							h.ptr += 1
							hl = TOKEN_OPERATOR
							break value_tok
						}
					}
					// `[@attr]`, `[@@attr]`, `[@@@attr]`, `[%ext]`, `[%%ext]`
					if c == '[' && (c2 == '@' || c2 == '%') {
						h.ptr += 1
						for ml_byte(h, h.ptr) == c2 {
							h.ptr += 1
						}
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						lhs = h.ptr
						scan_ident_run(h, '.')
						hl = TOKEN_ATTRIBUTE
						break tok
					}
					if is_ident_start(c) && c != '$' {
						// primes continue a name: x', f''
						scan_ident_run(h, '\'')
						rhs = h.ptr
						p = lex_skip_space_at(h, rhs)
						kind := NONE if member != 0 else ml_word_hl(h, lhs, rhs)
						if i32(kind) >= 0 {
							hl = kind & 255
							expect = kind >> 8
							if expect == 4 {
								expect = 3
							}
							// `of` and `:` open a type; `in`, `=`, and the rest close it
							type_mode = rhs - lhs == 2 && match_at(h, lhs, "of")
						} else if is_upper(byte_at(h, lhs)) {
							// `Foo.bar` names a module, a bare `Foo` a constructor;
							// after `module type` the name is a module type
							last_module = ml_byte(h, rhs) == '.'
							hl = TOKEN_NAMESPACE if last_module || expect == 3 else TOKEN_CONSTRUCTOR
							if expect == 2 {
								hl = TOKEN_TYPE
							}
							if expect >= 2 {
								expect = 0
							}
						} else if expect == 1 {
							// `let f x =` defines a function, `let x =` a value;
							// `let open` and `let rec` keep the head open
							hl = TOKEN_FUNCTION_DEFINITION if is_ident_start(ml_byte(h, p)) ||
								in_set(ml_byte(h, p), {'(', '?', '~'}) else TOKEN_VARIABLE
							expect = 0
						} else if expect == 2 {
							hl = TOKEN_TYPE
							expect = 0
						} else if type_mode {
							hl = TOKEN_TYPE
						} else if member != 0 {
							hl = TOKEN_FUNCTION if member == 2 else TOKEN_PROPERTY
						} else {
							// the head of an application - a name
							// before an argument that no value
							// precedes - is the function applied
							hl = TOKEN_FUNCTION if !after_value && ml_is_arg_at(h, p) else TOKEN_VARIABLE
						}
						// WARNING: the hot name path keeps its own emit; sharing the `tok`
						// tail made JavaScriptCore up to 20% slower
						emit(h, hl, lhs, rhs)
						member = 0
						// a defined name counts too, so `let add x y` keeps `x` a value
						after_value = hl == TOKEN_VARIABLE || hl == TOKEN_FUNCTION ||
							hl == TOKEN_FUNCTION_DEFINITION || hl == TOKEN_CONSTRUCTOR || hl == TOKEN_PROPERTY
						continue
					}
					if is_digit(c) || c == '.' && is_digit(c2) {
						lex_scan_hex_number(h, true)
						ml_float_dot(h)
						hl = TOKEN_NUMBER
						break value_tok
					}
					if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
						h.ptr += 1
						hl = TOKEN_PUNCTUATION_BRACKET
						after_value = in_set(c, {')', ']', '}'})
						if c == ')' || c == ']' {
							type_mode = false
						}
						if c == '(' {
							expect = 0
						}
						break tok
					}
					if c == ',' || c == ';' {
						h.ptr += (2 if c == ';' && c2 == ';' else 1)
						type_mode = false
						expect = 0
						hl = TOKEN_PUNCTUATION_DELIMITER
						break op_tok
					}
					// `.` names a field, `.(` an array index, `Foo.` a module member
					if c == '.' && c2 != '.' {
						h.ptr += 1
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						// a member of a module is a function when an argument follows
						member = 2 if last_module else 1
						if member == 2 {
							p = lex_skip_space_at(h, ml_id_end(h, h.ptr))
							if !ml_is_arg_at(h, p) {
								member = 1
							}
						}
						after_value = false
						continue
					}
					if ml_is_symbol(c) {
						for h.ptr < h.end {
							if !ml_is_symbol(byte_at(h, h.ptr)) && byte_at(h, h.ptr) != '.' {
								break
							}
							// a comment opener ends the run
							if byte_at(h, h.ptr) == '(' && ml_byte(h, h.ptr + 1) == '*' {
								break
							}
							h.ptr += 1
						}
						n = h.ptr - lhs
						// `:` opens a type annotation, `->` keeps it, `=` and `|` end
						// it; `::` is the cons operator
						if n == 1 {
							if c == ':' {
								type_mode = true
							}
							if c == '=' || c == '|' {
								type_mode = false
								expect = 0
							}
						}
						if n == 2 && match_at(h, lhs, "::") {
							type_mode = false
						}
						hl = TOKEN_OPERATOR
						break op_tok
					}
					h.ptr += 1
					hl = TOKEN_NONE
					break tok
				}
				after_value = true
				break tok
			}
			after_value = false
		}
		emit(h, hl, lhs, h.ptr)
		member = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.ocaml,
			Ocaml_Carry{expect = expect, member = member, type_mode = type_mode, after_value = after_value, last_module = last_module, open = open})
		h.stream_depth = false
	}
}

// A number's trailing `.` belongs to it: `0.` and `1.` are floats, and a
// separate `.` would start member access. `..` stays a range and `.x`
// (with `1.e5` rare enough to ignore) stays an access.
ml_float_dot :: proc(h: ^Lexer) {
	if ml_byte(h, h.ptr) != '.' {
		return
	}
	c := ml_byte(h, h.ptr + 1)
	if c == '.' || is_ident_start(c) {
		return
	}
	h.ptr += 1
}

// whether `c` can begin an argument: a name, a literal, a paren, a label,
// a polymorphic variant, or a record
ml_is_arg_start :: proc(c: u32) -> bool {
	return is_ident_start(c) || is_digit(c) || in_set(c, {'"', '(', '?', '[', '`', '{', '~'})
}

// the end of the lowercase identifier run at `p`
ml_id_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		if !is_lower(byte_at(h, p)) && byte_at(h, p) != '_' {
			break
		}
		p += 1
	}
	return p
}

// Lex a quoted string from `lhs` whose key id is [`id_start`, `id_end`), with
// the opener's `|` at `id_end`: build the closer `|` + id + `}` in the
// delimiter region, where a chunk boundary can resume it, scan to it, and
// emit everything from `lhs` as one string. An id too long for the region
// is compared in place and cannot resume.
ml_quoted :: proc(h: ^Lexer, lhs, id_start, id_end: u32) {
	n := id_end - id_start
	src := id_start - 1
	if n <= 30 {
		src = DELIMITER
		store8(h, DELIMITER, '|')
		copy_bytes(h, DELIMITER + 1, id_start, n)
		store8(h, DELIMITER + 1 + n, '}')
	}
	h.ptr = id_end + 1
	ml_quoted_body(h, src, n + 2)
	emit(h, TOKEN_STRING, lhs, h.ptr)
	stream_set_fixed(h, DELIMITER, n + 2, TOKEN_STRING)
}

// Whether the bytes at `p` begin an argument of an application: a value
// start that is not a keyword, so `match x with` does not apply `x`.
// Keywords are all lowercase letters, so a run that continues with a
// digit, capital, or prime is a name; true and false are values.
ml_is_arg_at :: proc(h: ^Lexer, p: u32) -> bool {
	c := ml_byte(h, p)
	if !ml_is_arg_start(c) {
		return false
	}
	if !is_lower(c) {
		return true
	}
	e := ml_id_end(h, p)
	c = ml_byte(h, e)
	if is_ident_continue(c) || c == '\'' {
		return true
	}
	kind := ml_word_hl(h, p, e)
	return i32(kind) < 0 || (kind & 255) == TOKEN_BOOLEAN
}

// Advance `h.ptr` through a quoted string body to just past the `n`-byte
// closer at `src`, or to `h.end`.
ml_quoted_body :: proc(h: ^Lexer, src, n: u32) {
	for {
		h.ptr = lex_find_byte(h, h.ptr, '|')
		if h.ptr >= h.end {
			break
		}
		if h.ptr + n <= h.end {
			i: u32 = 1
			for i < n - 1 {
				if byte_at(h, h.ptr + i) != byte_at(h, src + i) {
					break
				}
				i += 1
			}
			if i == n - 1 && byte_at(h, h.ptr + i) == '}' {
				h.ptr += n
				return
			}
		}
		h.ptr += 1
	}
}
