// Ported from pierre/packages/highlights/src/langs/fsharp.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `hl_fsharp`. The high byte of a
// declaration value names the pending capture: 1 a value binding whose
// name is a function when arguments follow, 2 a type, 3 a module or
// namespace line, 5 a member whose self identifier and name follow.
fsharp_words := Keyword_Table{groups = {
	// 1: control flow
	{TOKEN_KEYWORD_CONTROL,
		"if then elif else match with when for to downto while do done try finally raise failwith " +
		"yield return begin end function fun lazy assert in"},
	// 2: value bindings
	{TOKEN_KEYWORD_DECLARATION + 256, "let and rec use"},
	// 3: type declarations
	{TOKEN_KEYWORD_DECLARATION + 512, "type exception"},
	// 4: module names
	{TOKEN_KEYWORD_DECLARATION + 768, "module namespace open"},
	// 5: members
	{TOKEN_KEYWORD_DECLARATION + 1280, "member override abstract default"},
	// 6: other declarations and modifiers
	{TOKEN_KEYWORD_DECLARATION,
		"as val static mutable inline interface inherit new class struct delegate of internal " +
		"private public extern global upcast downcast base void fixed"},
	// 7: word operators
	{TOKEN_KEYWORD_OPERATOR, "or not mod land lor lxor lsl lsr asr"},
	// 8: built-in types
	{TOKEN_TYPE_BUILTIN,
		"int int8 int16 int32 int64 uint8 uint16 uint32 uint64 byte sbyte float float32 double " +
		"single decimal bigint bool char string unit obj exn list option seq array nativeint " +
		"unativeint byref inref outref"},
	// 9
	{TOKEN_BOOLEAN, "true false"},
	// 10
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "this __"},
}}

@(init, private = "file")
fsharp_words_init :: proc "contextless" () {
	keyword_table_init(&fsharp_words)
}

fs_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Token in the low byte and the capture in the high byte, or -1 for an
// ordinary identifier.
fs_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &fsharp_words, lhs, rhs)
}

// Scan a string body from `h.ptr` with the bytes since `seg` still unemitted.
// `kind` has bit 1 for `"""`, bit 2 for a verbatim `@"` body whose only
// escape is `""`, and bit 4 for an interpolated `$"` body with `{expr}`
// splices and `{{` `}}` escapes. Every form spans lines. Returns 1 past
// the closer, 2 past a `{` that opens a splice - emitted as
// punctuation.special, the caller lexes the expression - and 0 at `h.end`.
// `nested` is nonzero inside a splice, where a nested string keeps `{`
// plain.
fs_string_body :: proc(h: ^Lexer, kind, nested, seg: u32) -> u32 {
	seg := seg
	e, q: u32
	verbatim := (kind & 2) != 0
	interp := (kind & 4) != 0
	// `p` is the next special byte; one below `h.ptr` so the first pass searches,
	// and a `}` or `}}` handled before it keeps it valid
	p := h.ptr - 1
	for {
		// an escape [`q`,`e`) branches to the end of `escape`
		escape: {
			if h.ptr > p {
				if verbatim {
					if interp {
						p = lex_find_either(h, h.ptr, '"', '{')
					} else {
						p = lex_find_byte(h, h.ptr, '"')
					}
				} else if interp {
					p = scan_find3(h, h.ptr, '"', '\\', '{')
				} else {
					p = scan_find_special(h, h.ptr, h.end, '"', true, false)
				}
			}
			// an interpolated body also escapes `}}`, found inside the run
			if interp {
				q = scan_find_special(h, h.ptr, p, '}', false, false)
				if q < p {
					e = q + 2
					if fs_byte(h, q + 1) == '}' {
						break escape
					}
					h.ptr = q + 1
					continue
				}
			}
			if p >= h.end {
				h.ptr = h.end
				break
			}
			h.ptr = p
			q = p
			e = p + 2
			c := byte_at(h, p)
			c2 := fs_byte(h, p + 1)
			if c == '"' {
				if (kind & 1) != 0 {
					h.ptr = p + 1
					if c2 != '"' || fs_byte(h, e) != '"' {
						continue
					}
					h.ptr = p + 3
				} else {
					// a doubled quote escapes itself in a verbatim body
					if verbatim && c2 == '"' {
						break escape
					}
					h.ptr = p + 1
				}
				emit(h, TOKEN_STRING, seg, h.ptr)
				return 1
			}
			if c == '\\' {
				e = ml_escape_end(h, p)
				break escape
			}
			// `{`: an escaped brace or a splice
			if c2 == '{' {
				break escape
			}
			if nested == 0 {
				emit(h, TOKEN_STRING, seg, p)
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
				return 2
			}
			h.ptr = p + 1
			continue
		}
		emit(h, TOKEN_STRING, seg, q)
		emit(h, TOKEN_STRING_ESCAPE, q, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return 0
}

// the end of the identifier run at `p`, primes included
fs_id_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		if !is_ident_continue(byte_at(h, p)) && byte_at(h, p) != '\'' {
			break
		}
		p += 1
	}
	return p
}

// The end of a `double-backtick` identifier opening at `p` - just past
// its closing ` ` ` on the same line - or 0 when the line has none.
fs_tick_id_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	p += 2
	for p < h.end {
		c := byte_at(h, p)
		if is_newline(c) {
			break
		}
		if c == '`' && fs_byte(h, p + 1) == '`' {
			return p + 2
		}
		p += 1
	}
	return 0
}

// Whether the argument start `c` at `p` is not a keyword, so `match s with`
// does not apply `s`.
fs_is_arg_at :: proc(h: ^Lexer, p, c: u32) -> bool {
	if is_ident_start(c) && c != '$' {
		return i32(fs_word_hl(h, p, fs_id_end(h, p))) < 0
	}
	return true
}

// Saved when a chunk ends and loaded when the next one starts.
Fsharp_Carry :: struct #packed {
	str_kind, seg, interp, interp_kind, expect, member: u32,
	type_mode, after_value, last_module, attr: bool,
}

// Saved when the main loop stops inside a long line.
Fsharp_Locals :: struct #packed {
	str_kind, seg, interp, interp_kind, expect, member: u32,
	type_mode, after_value, last_module, attr, stream_root: bool,
}

// `str_kind` is one more than the body kind of `fs_string_body` while a string
// is open, with `seg` the start of the bytes not yet emitted, and the
// `ml_comment` state times 16 while a comment is open; `interp`
// counts braces inside a `{` splice and `interp_kind` remembers which body
// to return to. `expect` is the pending capture: 1 after `let`, `and`,
// `rec`, or `use` - the name is a function when arguments follow - 2
// after `type`, 3 on a module, namespace, or open line, 5 after `member`
// and its kin, whose self identifier precedes the `.name`. `type_mode` is 1
// inside a type annotation, where lowercase names are types; `member` is 1
// after `.` and 2 after a module's `.`; `after_value` is 1 after a value, so
// the head of an application can be told from its arguments; `attr` is 1
// inside `[< ... >]`. All are checkpointed.
hl_fsharp :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_FSHARP)
	str_kind, seg, interp, interp_kind, expect, member: u32
	type_mode, after_value, last_module, attr, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Fsharp_Locals)^
		str_kind = saved.str_kind
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		expect = saved.expect
		member = saved.member
		type_mode = saved.type_mode
		after_value = saved.after_value
		last_module = saved.last_module
		attr = saved.attr
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.fsharp
			str_kind = saved.str_kind
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
			expect = saved.expect
			member = saved.member
			type_mode = saved.type_mode
			after_value = saved.after_value
			last_module = saved.last_module
			attr = saved.attr
		}
		if str_kind >= 64 {
			str_kind = ml_comment(h, 0, str_kind, 4)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Fsharp_Locals)^ = {str_kind = str_kind, seg = seg, interp = interp,
				interp_kind = interp_kind, expect = expect, member = member, type_mode = type_mode,
				after_value = after_value, last_module = last_module, attr = attr, stream_root = stream_root}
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
			status := fs_string_body(h, str_kind - 1, interp, seg)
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
		// a line break ends a module, namespace, or open line, and starts
		// a new expression where the first name may head an application
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			after_value = false
			if expect == 3 {
				expect = 0
			}
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := fs_byte(h, h.ptr + 1)
		c3 := fs_byte(h, h.ptr + 2)
		// `//` comments, `///` documents; `(* ... *)` nests but `(*)` is an
		// operator
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' && fs_byte(h, h.ptr + 3) != '/' else TOKEN_COMMENT)
			continue
		}
		if c == '(' && c2 == '*' && c3 != ')' {
			str_kind = ml_comment(h, 2, 64, 4)
			continue
		}
		// `#if`, `#else`, `#endif`, `#r`, `#load`, `#nowarn` directives
		if c == '#' && is_ident_start(c2) {
			h.ptr += 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			continue
		}
		// string openers - `"`, `"""`, `@"`, `$"`, `$@"`, `@$"`, `$"""` - are
		// emitted at once; the body is scanned at the top of the loop, where
		// it can also resume after a chunk boundary
		n: u32 = 0
		p := h.ptr
		pc: u32
		for {
			pc = fs_byte(h, p)
			if pc == '@' {
				n |= 2
			} else if pc == '$' {
				n |= 4
			} else {
				break
			}
			p += 1
			if p > h.ptr + 2 {
				break
			}
		}
		if fs_byte(h, p) == '"' {
			if fs_byte(h, p + 1) == '"' && fs_byte(h, p + 2) == '"' {
				// a triple-quoted body has no escapes, as a verbatim one
				n |= 3
				p += 2
			}
			h.ptr = p + 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			str_kind = n + 1
			seg = h.ptr
			member = 0
			continue
		}
		if c == '\'' && ml_is_char_literal(h, h.ptr) {
			ml_string(h, '\'', true)
			member = 0
			after_value = true
			continue
		}
		// `'T` type parameters
		if c == '\'' && is_ident_start(c2) {
			h.ptr += 1
			scan_ident_run(h, '\'')
			emit(h, TOKEN_TYPE, lhs, h.ptr)
			member = 0
			continue
		}
		// `[< ... >]` attributes
		if c == '[' && c2 == '<' {
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			attr = true
			continue
		}
		if c == '>' && c2 == ']' && attr {
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			attr = false
			continue
		}
		// a `double-backtick name` is one identifier
		n = 0
		if c == '`' && c2 == '`' {
			n = fs_tick_id_end(h, h.ptr)
		}
		if n != 0 || is_ident_start(c) && c != '$' {
			// primes continue a name: x', f''
			if n != 0 {
				h.ptr = n
			} else {
				scan_ident_run(h, '\'')
			}
			rhs := h.ptr
			p = lex_skip_space_at(h, rhs)
			pc = fs_byte(h, p)
			kind := NONE if member != 0 || attr else fs_word_hl(h, lhs, rhs)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				// a capture keyword sets the pending name; a modifier such
				// as `mutable` or `inline` keeps it; anything else ends it
				if (kind >> 8) != 0 {
					expect = kind >> 8
				} else if hl != TOKEN_KEYWORD_DECLARATION {
					expect = 0
				}
				// `of` and `:` open a type; `in`, `=`, and the rest close it
				type_mode = rhs - lhs == 2 && match_at(h, lhs, "of")
				after_value = hl == TOKEN_BOOLEAN || hl == TOKEN_CONSTANT_BUILTIN || hl == TOKEN_VARIABLE_SPECIAL
			} else {
				arg := ml_is_arg_start(pc)
				if attr {
					hl = TOKEN_ATTRIBUTE
				} else if expect == 3 {
					hl = TOKEN_NAMESPACE
				} else if is_upper(byte_at(h, lhs)) {
					// `Foo.bar` names a module, a bare `Foo` a
					// constructor, and in a type position a type
					last_module = fs_byte(h, rhs) == '.'
					hl = TOKEN_CONSTRUCTOR
					if type_mode || expect == 2 {
						hl = TOKEN_TYPE
					}
					if last_module && member == 0 {
						hl = TOKEN_NAMESPACE
					}
					if member != 0 {
						hl = TOKEN_FUNCTION_METHOD if arg else TOKEN_PROPERTY
					}
					if expect == 2 {
						expect = 0
					}
				} else if expect == 1 {
					// `let f x =` defines a function, `let x =` a value
					hl = TOKEN_FUNCTION_DEFINITION if arg else TOKEN_VARIABLE
					expect = 0
				} else if expect == 2 {
					hl = TOKEN_TYPE
					expect = 0
				} else if expect == 5 {
					// `member this.Name`: the self identifier,
					// then the member
					if fs_byte(h, rhs) == '.' {
						hl = TOKEN_VARIABLE
					} else {
						hl = TOKEN_FUNCTION_METHOD if arg else TOKEN_PROPERTY
						expect = 0
					}
				} else if type_mode {
					hl = TOKEN_TYPE
				} else if member != 0 {
					hl = TOKEN_FUNCTION_METHOD if arg else TOKEN_PROPERTY
				} else {
					// the head of an application - a name
					// before an argument that no value
					// precedes - is the function applied
					hl = TOKEN_FUNCTION if arg && !after_value && fs_is_arg_at(h, p, pc) else TOKEN_VARIABLE
				}
				// defined and member names count too, so `let add x y` and
				// `obj.Add x y` keep `x` a value
				after_value = hl == TOKEN_VARIABLE || hl == TOKEN_FUNCTION || hl == TOKEN_FUNCTION_DEFINITION ||
					hl == TOKEN_FUNCTION_METHOD || hl == TOKEN_CONSTRUCTOR || hl == TOKEN_PROPERTY
			}
			emit(h, hl, lhs, rhs)
			member = 0
			continue
		}
		// `..` is a range, `.. ..` a stepped one
		if c == '.' && c2 == '.' {
			h.ptr += 2
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = 0
			after_value = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			ml_float_dot(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = 0
			after_value = true
			continue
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
						// the brace matching the splice returns to the string body
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						str_kind = interp_kind
						interp_kind = 0
						seg = h.ptr
						member = 0
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = 0
			after_value = in_set(c, {')', ']', '}'})
			if c == ')' || c == ']' {
				type_mode = false
			}
			if c == '(' {
				if expect != 3 {
					expect = 0
				}
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += (2 if c == ';' && c2 == ';' else 1)
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = 0
			after_value = false
			type_mode = false
			if expect != 3 {
				expect = 0
			}
			continue
		}
		// `.` names a member, `Foo.` a module member; `..` is a range
		if c == '.' && c2 != '.' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = 2 if last_module else 1
			after_value = false
			continue
		}
		if ml_is_symbol(c) {
			for h.ptr < h.end {
				if !ml_is_symbol(byte_at(h, h.ptr)) && byte_at(h, h.ptr) != '.' {
					break
				}
				// a comment opener or a closing `>]` ends the run
				if byte_at(h, h.ptr) == '/' && fs_byte(h, h.ptr + 1) == '/' {
					break
				}
				if h.ptr > lhs && byte_at(h, h.ptr) == '>' && fs_byte(h, h.ptr + 1) == ']' {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			n = h.ptr - lhs
			// `:` opens a type annotation, `->` keeps it, `=` and `|` end
			// it; `::` is the cons operator
			if n == 1 {
				if c == ':' {
					type_mode = true
				}
				if c == '=' || c == '|' {
					type_mode = false
					if expect != 3 {
						expect = 0
					}
				}
			}
			if n == 2 && match_at(h, lhs, "::") {
				type_mode = false
			}
			member = 0
			after_value = false
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.fsharp,
			Fsharp_Carry{str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, expect = expect, member = member, type_mode = type_mode, after_value = after_value, last_module = last_module, attr = attr})
		h.stream_depth = false
	}
}
