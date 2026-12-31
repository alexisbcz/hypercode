// Ported from pierre/packages/highlights/src/langs/dart.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `dart_word_hl` below. `get` and `set`
// are contextual: `hl_dart` keeps them in group 3 only when a name follows,
// so `Set<int>` stays a type and `set(x)` a call.
dart_words := Keyword_Table{groups = {
	// 1: control
	{0,
		"if do for try case else await break catch throw while yield assert return switch default " +
		"finally rethrow continue"},
	// 2: declaration, next name is a type
	{0, "enum class mixin typedef extension"},
	// 3: accessor, next name is a function
	{0, "get set"},
	// 4: import
	{0, "export import library deferred"},
	// 5: declaration and modifiers
	{0,
		"var base late with async const final static sealed extends factory abstract external " +
		"operator required covariant interface implements"},
	// 6: built-in types
	{0,
		"int num Map Set Null List Type bool void Never Future Object Stream String Symbol double " +
		"dynamic Function Iterable"},
	// 7: booleans
	{0, "true false"},
	// 8: built-in constant
	{0, "null"},
	// 9: special variables
	{0, "this super"},
	// 10: word operators
	{0, "in is as new sync"},
	// 11: import combinators and `part`, contextual
	{0, "hide part show"},
	{0, "on when"},
}}

@(init, private = "file")
dart_words_init :: proc "contextless" () {
	keyword_table_init(&dart_words)
}

// Token in the low byte; the high byte selects the next-name capture:
// 1=type, 2=function. -1 means an ordinary identifier; groups 3, 11, and
// 12 are left to the caller, which knows what follows the word.
dart_word_hl :: proc(g: u32) -> u32 {
	if g == 0 {
		return NONE
	}
	if g == 1 {
		return TOKEN_KEYWORD_CONTROL
	}
	if g == 11 {
		return TOKEN_KEYWORD_IMPORT
	}
	if g == 12 {
		return TOKEN_KEYWORD_CONTROL
	}
	if g <= 3 {
		return TOKEN_KEYWORD_DECLARATION | ((g - 1) << 8)
	}
	if g == 4 {
		return TOKEN_KEYWORD_IMPORT
	}
	if g == 5 {
		return TOKEN_KEYWORD_DECLARATION
	}
	if g == 6 {
		return TOKEN_TYPE_BUILTIN
	}
	if g == 7 {
		return TOKEN_BOOLEAN
	}
	if g == 8 {
		return TOKEN_CONSTANT_BUILTIN
	}
	if g == 9 {
		return TOKEN_VARIABLE_SPECIAL
	}
	return TOKEN_KEYWORD_OPERATOR
}

// Scan a string body from `h.ptr` with the string's bytes since `seg` still
// unemitted, emitting plain runs, escapes, and `name` interpolations as
// it goes. `quote` is the quote byte, `triple` selects a `'''`/`"""` body,
// and `raw` an `r` literal that keeps backslashes and dollars plain.
// Returns 1 past the closing quote, 2 past a `${` that opens an
// interpolation - emitted as punctuation.special, the caller lexes the
// expression - 3 when an escaped line break ends exactly at `h.end`, so a
// streaming caller keeps the string open, and 0 when the body stops at
// `h.end` or at a raw line break of a single-line string. `interp` is
// nonzero inside an interpolation, where a nested string keeps `${` as
// plain text so one brace depth suffices.
dart_string_body :: proc(h: ^Lexer, quote, triple, raw, interp, seg: u32) -> u32 {
	seg := seg
	dollar, status: u32
	stop := h.ptr
	for {
		// the next stop byte - the quote, plus backslash and CR/LF in a
		// single-line string - and the next `$` before it are each found
		// with one SIMD hop and rescanned only once `h.ptr` passes them; a raw
		// literal has no `$` stop, and zero, below `h.ptr`, forces the search
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, quote, raw == 0, triple == 0)
			dollar = stop if raw != 0 else 0
		}
		if h.ptr > dollar {
			dollar = scan_find_special(h, h.ptr, stop, '$', false, false)
		}
		h.ptr = dollar if dollar < stop else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			if triple == 0 || byte_in_range(h, h.ptr + 1) == quote && byte_in_range(h, h.ptr + 2) == quote {
				// both trailing quotes read below `h.end`, so this cannot overshoot
				h.ptr += (3 if triple != 0 else 1)
				status = 1
				break
			}
			h.ptr += 1
			continue
		}
		// a raw line break ends a single-line string, unconsumed
		if is_newline(c) {
			break
		}
		if c == '\\' {
			if string_escape_at(h, seg) {
				status = 3
			}
			seg = h.ptr
			continue
		}
		// `$`: an interpolation when a brace or a name follows
		seg = string_dollar_at(h, seg, 0, interp)
		if i32(seg) >= 0 {
			continue
		}
		return 2
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status
}

dart_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Dart_Carry :: struct #packed {
	expect, angles, str_kind, seg, interp, interp_kind: u32,
	member, after_type: bool,
}

// Saved when the main loop stops inside a long line.
Dart_Locals :: struct #packed {
	expect, angles, str_kind, seg, interp, interp_kind: u32,
	member, after_type, stream_root: bool,
}

// `str_kind` packs an open string body: the quote byte, bit 8 for a triple
// body, bit 9 for a raw literal; `seg` is the start of its bytes not yet
// emitted. `interp` counts braces inside a `${` interpolation and
// `interp_kind` remembers which body to return to. `expect` is the pending
// next-name capture, `after_type` is 1 right after a type - riding through
// the `<`, `>`, `?`, `,`, `[`, `]`, and `.` of a generic, nullable, or
// qualified type - so the name before a `(` after it is a definition, and
// `member` is 1 after `.`, `?.`, or a cascade. All are checkpointed.
hl_dart :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_DART)
	expect: u32
	member, after_type: bool
	angles, str_kind, seg, interp, interp_kind: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Dart_Locals)^
		expect = saved.expect
		member = saved.member
		after_type = saved.after_type
		angles = saved.angles
		str_kind = saved.str_kind
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.dart
			expect = saved.expect
			member = saved.member
			after_type = saved.after_type
			angles = saved.angles
			str_kind = saved.str_kind
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Dart_Locals)^ = {expect = expect, member = member, after_type = after_type, angles = angles,
				str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, stream_root = stream_root}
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
			status := dart_string_body(h, str_kind & 255, str_kind & 256, str_kind & 512, interp, seg)
			seg = h.ptr
			if status == 2 {
				// `${` opened an interpolation: code until the matching `}`
				interp_kind = str_kind
				interp = 1
				str_kind = 0
				seg = 0
			} else {
				// closed, or a single-line body cut by a raw line break; a
				// triple body, or a single-line one continued by an escaped
				// line break at `h.end`, stays open for the next chunk
				if status == 1 || (str_kind & 256) == 0 && status == 0 {
					str_kind = 0
					seg = 0
				}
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
		c2 := byte_in_range(h, h.ptr + 1)
		c3 := byte_in_range(h, h.ptr + 2)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' else TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			// Dart block comments nest
			lex_nested_block_comment(h, pack32("/*"), pack32("*/"), TOKEN_COMMENT_DOC if c3 == '*' &&
				byte_in_range(h, h.ptr + 3) != '/' else TOKEN_COMMENT)
			continue
		}
		// a string opener - with an optional `r` raw prefix - is emitted at
		// once; its body is scanned at the top of the loop, where it can
		// also resume after a chunk boundary
		if c == '"' || c == '\'' || c == 'r' && (c2 == '"' || c2 == '\'') {
			str_kind = 0
			if c == 'r' {
				str_kind = 512
				h.ptr += 1
				c = c2
				c2 = c3
				c3 = byte_in_range(h, h.ptr + 2)
			}
			str_kind |= c
			if c2 == c && c3 == c {
				str_kind |= 256
				h.ptr += 3
			} else {
				h.ptr += 1
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			seg = h.ptr
			member = false
			after_type = false
			continue
		}
		// annotations
		if c == '@' && is_ident_start(c2) {
			h.ptr += 1
			lex_scan_ident(h)
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			member = false
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			p := lex_skip_space_at(h, rhs)
			g := keyword_group(h, &dart_words, lhs, rhs)
			// `get`/`set`, `on`/`when`, and `show`/`hide`/`part` are keywords only
			// before a name - or, for `part`, its quoted path - so `var show
			// = true` and `hide(show)` keep them as names
			if g == 3 || g >= 11 {
				if !is_ident_start(byte_in_range(h, p)) && (g != 11 ||
					byte_in_range(h, p) != '"' && byte_in_range(h, p) != '\'') {
					g = 0
				}
			}
			kind := dart_word_hl(g)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				// a bare keyword either arms the next-name capture or ends
				// it; `x.new` names nothing
				if !member {
					expect = kind >> 8
				}
				after_type = hl == TOKEN_TYPE_BUILTIN
			} else if expect != 0 {
				hl = TOKEN_TYPE if expect == 1 else TOKEN_FUNCTION_DEFINITION
				after_type = expect == 1
				expect = 0
			} else if member {
				// `Foo.bar(` is a method, `Foo.Bar` a nested or
				// prefixed type, `obj.field` a field
				if byte_in_range(h, p) == '(' {
					hl = TOKEN_FUNCTION_METHOD
					after_type = false
				} else {
					after_type = is_upper(c)
					hl = TOKEN_TYPE if after_type else TOKEN_PROPERTY
				}
			} else if byte_in_range(h, p) == '(' {
				// `Foo(` is a constructor; a lowercase name after
				// a type is the function being declared
				if is_upper(c) {
					hl = TOKEN_TYPE
				} else {
					hl = TOKEN_FUNCTION_DEFINITION if after_type else TOKEN_FUNCTION
				}
				after_type = false
			} else if lex_is_const_case(h, lhs, rhs) {
				hl = TOKEN_CONSTANT
				after_type = false
			} else {
				after_type = is_upper(c)
				hl = TOKEN_TYPE if after_type else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			after_type = false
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
						// the brace matching `${` returns to the string body
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						str_kind = interp_kind
						interp_kind = 0
						seg = h.ptr
						member = false
						expect = 0
						after_type = false
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = false
			// list brackets keep a type pending; the others end it along
			// with any declaration head
			if c != '[' && c != ']' {
				after_type = false
				expect = 0
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			expect = 0
			if c == ';' {
				angles = 0
				after_type = false
			}
			continue
		}
		if c == ':' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			after_type = false
			continue
		}
		// `.` member access, `..` cascade, `...` spread, and `?.`
		if c == '.' || c == '?' && c2 == '.' {
			if c == '?' {
				h.ptr += 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				member = true
			} else {
				h.ptr += 1
				if c2 == '.' {
					h.ptr += 1
					if c3 == '.' {
						h.ptr += 1
					}
				}
				emit(h, TOKEN_OPERATOR if c2 == '.' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				// a cascade names a member too; a spread does not
				member = c3 != '.'
			}
			if c2 == '.' {
				after_type = false
			}
			continue
		}
		if dart_is_op(c) {
			h.ptr += 1
			if c == '=' && c2 == '>' || c == '~' && c2 == '/' {
				h.ptr += 1
				if c == '~' && c3 == '=' {
					h.ptr += 1
				}
			} else if c2 == '=' || c == c2 && in_set(c, {'&', '+', '-', '<', '>', '?', '|'}) {
				// two bytes in, so the third is `c3`
				h.ptr += 1
				if (c == '>' || c == '?') && (c3 == '>' || c3 == '=') {
					h.ptr += 1
					if c == '>' && byte_in_range(h, h.ptr) == '=' {
						h.ptr += 1
					}
				}
				if c == '<' && c3 == '=' {
					h.ptr += 1
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			// the angles of a generic - `>>` closes two - and a nullable
			// `?` keep the type pending; any other operator ends it
			if lex_is_type_glue(h, lhs, h.ptr) {
				if angles != 0 && c == '>' {
					angles -= (h.ptr - lhs)
					if i32(angles) < 0 {
						angles = 0
					}
				} else {
					if gap != lhs {
						after_type = false
					}
					if after_type && c == '<' {
						angles += 1
					}
				}
			} else {
				angles = 0
				after_type = false
			}
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
		after_type = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.dart,
			Dart_Carry{expect = expect, member = member, after_type = after_type, angles = angles, str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind})
		h.stream_depth = false
	}
}
