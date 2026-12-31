// Ported from pierre/packages/highlights/src/langs/kotlin.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `kotlin_word_hl` below. "Short" is
// missing on purpose: it and "Byte" land in the same bucket and the same
// slot for every table size that fits in this range, which no displacement
// can undo, so `kotlin_word_hl` matches "Short" directly. "where" is missing
// for the same reason: the hash sees only the first two bytes, the last
// byte, and the length, which "while" shares.
kotlin_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL, "do if for try else when break catch throw while return finally continue"},
	// 2: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "fun"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "class object interface typealias"},
	// 4: declaration
	{TOKEN_KEYWORD_DECLARATION, "val var enum init constructor"},
	// 5: import
	{TOKEN_KEYWORD_IMPORT, "package import"},
	// 6: operator keywords
	{TOKEN_KEYWORD_OPERATOR, "in is as"},
	// 7: modifiers, contextual - see `kotlin_modifies`
	{TOKEN_KEYWORD + 1024,
		"by out open data const final infix inner inline public sealed vararg private reified " +
		"suspend abstract internal lateinit operator override companion protected"},
	// 8: built-in types
	{TOKEN_TYPE_BUILTIN, "Int Any Long Byte Char Unit Float Double String Boolean Nothing"},
	// 9: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 10: built-in constant
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "this super"},
}}

@(init, private = "file")
kotlin_words_init :: proc "contextless" () {
	keyword_table_init(&kotlin_words)
}

kotlin_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Whether a modifier word ending at `rhs` modifies something: another word
// follows on the line, as in `data class` or `by lazy`, and it is not
// `in`, `is`, or `as`. Otherwise the word is a name - `val data = …`,
// `show(data, open)`, `out.append(x)` - since the modifiers are soft
// keywords that Kotlin code uses freely as identifiers. The blank skip is
// local: another call site of a shared scan helper in `hl_kotlin` could
// stop the engine inlining the hot one.
kotlin_modifies :: proc(h: ^Lexer, rhs: u32) -> bool {
	w: u32
	p := rhs
	for {
		w = kotlin_byte(h, p)
		if !is_blank(w) {
			break
		}
		p += 1
	}
	if !is_ident_start(kotlin_byte(h, p)) {
		return false
	}
	if is_ident_continue(kotlin_byte(h, p + 2)) {
		return true
	}
	w = load16(h, p)
	return w != pack32("in") && w != pack32("is") && w != pack32("as")
}

// Token in the low byte; bits 8-9 select the next-name capture:
// 1=function, 2=type. Bit 10 flags a contextual modifier.
kotlin_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	hl := keyword_value(h, &kotlin_words, lhs, rhs)
	if hl == NONE {
		// the two words the table cannot hold - the wide load is safe because
		// the input buffer keeps slack past `h.end`, as the table probe assumes
		if rhs - lhs == 5 {
			if match_at(h, lhs, "Short") {
				return TOKEN_TYPE_BUILTIN
			}
			if match_at(h, lhs, "where") {
				return TOKEN_KEYWORD
			}
		}
	}
	return hl
}

// Scan a `"` or `"""` body from `h.ptr`, with the string's bytes since `seg`
// still unemitted, emitting plain runs, escapes, and `name` templates as
// it goes. Returns 1 past the closing quote, 2 past a `${` that opens an
// interpolation - emitted as punctuation.special, the caller lexes the
// expression - 3 when an escaped line break ends exactly at `h.end`, so a
// streaming caller keeps the string open, and 0 when the body stops at
// `h.end` or at a raw line break of a single-line string. `interp` is nonzero
// inside an interpolation, where a nested string keeps `${` as plain text
// so one brace depth suffices. The next stop byte - the quote, plus
// backslash and CR/LF in a single-line string - and the next `$` before it
// are each found with one SIMD hop and rescanned only once `h.ptr` passes
// them, so the scan stays linear whether `$` is dense, sparse, or absent.
kotlin_string_body :: proc(h: ^Lexer, triple: bool, interp, seg: u32) -> u32 {
	seg := seg
	dollar, status: u32
	stop := h.ptr
	for {
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, '"', !triple, !triple)
			// below `h.ptr`, so the `$` search runs for the new stop
			dollar = 0
		}
		if h.ptr > dollar {
			dollar = scan_find_special(h, h.ptr, stop, '$', false, false)
		}
		h.ptr = dollar if dollar < stop else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == '"' {
			if !triple || kotlin_byte(h, h.ptr + 1) == '"' && kotlin_byte(h, h.ptr + 2) == '"' {
				// both trailing quotes read below `h.end`, so this cannot overshoot
				h.ptr += (3 if triple else 1)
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
			if byte_at(h, h.ptr - 1) == 'u' {
				c = scan_hex_run(h, h.ptr, 4)
				emit(h, TOKEN_STRING_ESCAPE, h.ptr, c)
				h.ptr = c
			}
			seg = h.ptr
			continue
		}
		// `$`: a template opener when a brace or a name follows
		seg = string_dollar_at(h, seg, 0, interp)
		if i32(seg) >= 0 {
			continue
		}
		return 2
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status
}

kotlin_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|'})
}

// Saved when a chunk ends and loaded when the next one starts.
Kotlin_Carry :: struct #packed {
	expect, fn_angle, str_kind, seg, interp, interp_kind: u32,
	member: bool,
}

// Saved when the main loop stops inside a long line.
Kotlin_Locals :: struct #packed {
	expect, fn_angle, str_kind, seg, interp, interp_kind: u32,
	member, stream_root: bool,
}

// `str_kind` is 1 inside a `"` body and 2 inside `"""`, with `seg` the start
// of its bytes not yet emitted; `interp` counts braces inside a `${`
// interpolation and `interp_kind` remembers which body to return to. A
// pending declaration head - `expect` 1 for `fun`, 2 for a type keyword -
// rides its `<...>` type parameters through `fn_angle`. All of these are
// checkpointed between stream chunks.
hl_kotlin :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_KOTLIN)
	expect: u32
	member: bool
	fn_angle, str_kind, seg, interp, interp_kind: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Kotlin_Locals)^
		expect = saved.expect
		member = saved.member
		fn_angle = saved.fn_angle
		str_kind = saved.str_kind
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.kotlin
			expect = saved.expect
			member = saved.member
			fn_angle = saved.fn_angle
			str_kind = saved.str_kind
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Kotlin_Locals)^ = {expect = expect, member = member, fn_angle = fn_angle,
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
			status := kotlin_string_body(h, str_kind == 2, interp, seg)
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
				if status == 1 || str_kind == 1 && status == 0 {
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
		c2 := kotlin_byte(h, h.ptr + 1)
		c3 := kotlin_byte(h, h.ptr + 2)
		// a branch that leaves `tail_e` ends any pending declaration head and
		// clears `member`; one that leaves `tail_m` only clears `member`
		tail_m: {
			tail_e: {
				if c == '/' && c2 == '/' {
					lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' else TOKEN_COMMENT)
					continue
				}
				if c == '/' && c2 == '*' {
					lex_nested_block_comment(h, pack32("/*"), pack32("*/"),
						TOKEN_COMMENT_DOC if c3 == '*' else TOKEN_COMMENT)
					continue
				}
				// a string opener is emitted at once; its body is scanned at the top
				// of the loop, where it can also resume after a chunk boundary
				if c == '"' {
					str_kind = 1
					if c2 == '"' && c3 == '"' {
						str_kind = 2
						h.ptr += 2
					}
					h.ptr += 1
					emit(h, TOKEN_STRING, lhs, h.ptr)
					seg = h.ptr
					break tail_m
				}
				p: u32
				if c == '\'' {
					if c2 == '\\' && c3 == 'u' {
						p = scan_hex_run(h, lhs + 3, 4)
						if kotlin_byte(h, p) == '\'' {
							h.ptr = p + 1
							emit(h, TOKEN_STRING, lhs, lhs + 1)
							emit(h, TOKEN_STRING_ESCAPE, lhs + 1, p)
							emit(h, TOKEN_STRING, p, h.ptr)
							continue
						}
					}
					lex_string(h, '\'', false, TOKEN_STRING)
					continue
				}
				if c == '@' {
					h.ptr += 1
					lex_scan_ident(h)
					emit(h, TOKEN_LABEL if gap == lhs && lhs > h.src_base &&
						is_ident_continue(byte_at(h, lhs - 1)) else TOKEN_ATTRIBUTE, lhs, h.ptr)
					continue
				}
				if is_ident_start(c) {
					lex_scan_ident(h)
					rhs := h.ptr
					kind := kotlin_word_hl(h, lhs, rhs)
					if i32(kind) > 1023 {
						if !kotlin_modifies(h, rhs) {
							kind = NONE
						}
					}
					hl: u32
					if i32(kind) >= 0 {
						hl = kind & 255
						if (kind & 0x300) != 0 && !member {
							expect = (kind >> 8) & 3
							fn_angle = 0
						}
					} else {
						// the byte after the name and its blanks
						c2 = kotlin_byte(h, lex_skip_space_at(h, rhs))
						if expect != 0 {
							if fn_angle != 0 {
								// a type parameter of the pending head, or one of
								// its bounds; the head still expects its name
								hl = TOKEN_TYPE
							} else if expect == 1 && in_set(c2, {'.', '<', '?'}) {
								// `fun Receiver.name` or `fun List<T>.name`: the
								// receiver type; the head still expects its name
								hl = TOKEN_TYPE
							} else {
								hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE
								expect = 0
							}
						} else {
							// `f(` calls, and so does a trailing lambda: `items.forEach {`,
							// `launch {` - but a capitalized `Name {` is a type
							if c2 == '(' || c2 == '{' && (member || !is_upper(c)) {
								hl = TOKEN_FUNCTION_METHOD if member else TOKEN_FUNCTION
							} else if member {
								hl = TOKEN_PROPERTY
							} else if lex_is_const_case(h, lhs, rhs) {
								hl = TOKEN_CONSTANT
							} else if is_upper(c) {
								hl = TOKEN_TYPE
							} else {
								hl = TOKEN_VARIABLE
							}
						}
					}
					emit(h, hl, lhs, rhs)
					break tail_m
				}
				if is_digit(c) || c == '.' && is_digit(c2) {
					lex_scan_number(h)
					emit(h, TOKEN_NUMBER, lhs, h.ptr)
					break tail_m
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
								break tail_e
							}
						}
					}
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					// a bracket ends any pending declaration head
					break tail_e
				}
				if c == ',' || c == ';' {
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					// a comma separates type parameters of a pending head; anywhere
					// else it and `;` end the head
					if fn_angle == 0 || c == ';' {
						break tail_e
					}
					break tail_m
				}
				if c == ':' {
					h.ptr += (2 if c2 == ':' else 1)
					emit(h, TOKEN_OPERATOR if c2 == ':' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					member = c2 == ':'
					continue
				}
				if c == '.' {
					h.ptr += (2 if c2 == '.' else 1)
					emit(h, TOKEN_OPERATOR if c2 == '.' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					member = c2 != '.'
					continue
				}
				if c == '?' && c2 == '.' {
					h.ptr += 2
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					member = true
					continue
				}
				if kotlin_is_op(c) {
					for {
						c2 = kotlin_byte(h, h.ptr)
						if !kotlin_is_op(c2) {
							break
						}
						// a comment opener ends the run
						c3 = kotlin_byte(h, h.ptr + 1)
						if c2 == '/' && (c3 == '/' || c3 == '*') {
							break
						}
						h.ptr += 1
					}
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					// a pending declaration head rides its `<`/`>` type parameters
					if expect != 0 {
						p = lhs
						for p < h.ptr {
							if byte_at(h, p) == '<' {
								fn_angle += 1
							}
							if byte_at(h, p) == '>' && fn_angle > 0 {
								fn_angle -= 1
							}
							p += 1
						}
					}
					break tail_m
				}
				// no blank skip before `(`: a second call site of that helper would stop its inlining
				if c == '`' {
					p = h.ptr
					for {
						p += 1
						c2 = kotlin_byte(h, p)
						if in_set(c2, {'\x00', '\n', '\r', '`'}) {
							break
						}
					}
					if c2 == '`' {
						h.ptr = p + 1
						c2 = kotlin_byte(h, h.ptr)
						emit(h,
							(TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE) if expect != 0 else ((TOKEN_FUNCTION_METHOD if member else TOKEN_FUNCTION) if c2 == '(' else (TOKEN_PROPERTY if member else TOKEN_VARIABLE)),
							lhs, h.ptr)
						break tail_e
					}
				}
				h.ptr += 1
				emit(h, TOKEN_NONE, lhs, h.ptr)
			}
			expect = 0
			fn_angle = 0
		}
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.kotlin,
			Kotlin_Carry{expect = expect, member = member, fn_angle = fn_angle, str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind})
		h.stream_depth = false
	}
}
