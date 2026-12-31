// Ported from pierre/packages/highlights/src/langs/lean.wat (Apache-2.0)
#+private
package highlights

// The high byte primes a declaration name: 1=value, 2=type, 3=namespace.
lean_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "def theorem lemma abbrev opaque axiom constant"},
	{TOKEN_KEYWORD_DECLARATION + 512, "structure class inductive"},
	{TOKEN_KEYWORD_IMPORT + 768, "import namespace section open export end"},
	{TOKEN_KEYWORD_DECLARATION,
		"instance example variable variables universe universes syntax macro macro_rules elab " +
		"elab_rules declare_syntax_cat notation infix infixl infixr prefix postfix attribute " +
		"deriving extends termination_by decreasing_by initialize builtin_initialize"},
	{TOKEN_KEYWORD,
		"private protected public noncomputable unsafe partial nonrec rec mutual scoped local " +
		"set_option include omit mut with at as using"},
	{TOKEN_KEYWORD_CONTROL,
		"by fun forall exists match nomatch if then else do return for in let have show suffices " +
		"obtain from calc try catch finally while unless break continue repeat first next case " +
		"all_goals any_goals exact apply intro intros refine simpa simp simp_all rw rfl cases " +
		"induction constructor assumption decide native_decide omega aesop grind contradiction " +
		"trivial change dsimp unfold rintro rcases ext linarith nlinarith norm_num ring specialize " +
		"clear subst rename_i done sorry admit"},
	{TOKEN_TYPE_BUILTIN, "Prop Type Sort Nat Int Bool String Char Float Unit List Array Option"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
lean_words_init :: proc "contextless" () {
	keyword_table_init(&lean_words)
}

lean_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Decode only within the current scan range. Cursor advancement always uses
// utf8SpanEnd, including on malformed or incomplete editor input.
lean_codepoint :: proc(h: ^Lexer, p: u32) -> u32 {
	c := lean_byte(h, p)
	if c < 0xc0 {
		return c
	}
	if c < 0xe0 {
		return ((c & 31) << 6) | (lean_byte(h, p + 1) & '?')
	}
	if c < 0xf0 {
		return (((c & 15) << 12) | ((lean_byte(h, p + 1) & '?') << 6)) | (lean_byte(h, p + 2) & '?')
	}
	return (((c & 7) << 18) | ((lean_byte(h, p + 1) & '?') << 12)) |
		(((lean_byte(h, p + 2) & '?') << 6) | (lean_byte(h, p + 3) & '?'))
}

// Lean distinguishes letter-like identifiers from mathematical notation.
// These ranges follow the lexical categories in Lean's language reference;
// lambda, capital Pi/Sigma, multiplication and division remain notation.
lean_is_letter :: proc(c: u32) -> bool {
	if is_letter(c) || c == '_' {
		return true
	}
	if c - 192 <= 191 && c != 215 && c != 247 {
		return true
	}
	if c - 913 <= 24 && c != 928 && c != 931 {
		return true
	}
	if c - 945 <= 24 && c != 955 {
		return true
	}
	if c - 970 <= 49 {
		return true
	}
	if c - 7936 <= 254 {
		return true
	}
	if c - 8448 <= 79 {
		return true
	}
	if c - 119964 <= 259 {
		return true
	}
	return false
}

lean_is_rest :: proc(c: u32) -> bool {
	return lean_is_letter(c) || is_digit(c) || in_set(c, {'!', '\'', '?'}) || c - 0x2080 <= 9 || c - 0x2090 <= 12 ||
		c - 0x1d62 <= 8 || c == 0x2c7c
}

// Match the few words whose first-two/last/length hashes collide with
// another Lean keyword, as other lexers do for the shared perfect hash.
lean_word_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	if rhs - lhs == 5 && match_at(h, lhs, "where") {
		return TOKEN_KEYWORD_DECLARATION
	}
	if rhs - lhs == 7 && match_at(h, lhs, "prelude") {
		return TOKEN_KEYWORD
	}
	if rhs - lhs == 6 && match_at(h, lhs, "revert") {
		return TOKEN_KEYWORD_CONTROL
	}
	return keyword_value(h, &lean_words, lhs, rhs)
}

lean_name_kind :: proc(expect: u32) -> u32 {
	if expect == 1 {
		return TOKEN_FUNCTION_DEFINITION
	}
	if expect == 2 {
		return TOKEN_TYPE
	}
	return TOKEN_NAMESPACE if expect == 3 else TOKEN_VARIABLE
}

// Raw strings use the same counted-hash delimiter strategy as Rust. The
// count stays in a checkpointed local, without a fixed delimiter-size limit.
lean_raw_open :: proc(h: ^Lexer, prefix: u32) -> u32 {
	prefix := prefix
	p := h.ptr + prefix
	for lean_byte(h, p) == '#' {
		p += 1
	}
	if lean_byte(h, p) != '"' {
		return 0
	}
	// the quote is below `h.end`, so the cursor lands at most on `h.end`
	p += 1
	emit(h, TOKEN_STRING, h.ptr, p)
	prefix = p - h.ptr - prefix
	h.ptr = p
	return prefix
}

// Advance `h.ptr` through a raw string body to just past its closing quote
// and `hashes` hashes, or to `h.end`: hop between quotes with SIMD and count
// hashes only at each candidate. Returns 1 when the body closed.
lean_raw_body :: proc(h: ^Lexer, hashes: u32) -> bool {
	for {
		h.ptr = lex_find_byte(h, h.ptr, '"')
		if h.ptr >= h.end {
			break
		}
		q := h.ptr + 1
		seen: u32 = 0
		for seen < hashes {
			if lean_byte(h, q) != '#' {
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

// Saved when a chunk ends and loaded when the next one starts.
Lean_Carry :: struct #packed {
	expect, raw_open, quoted, quoted_kind, interp: u32,
	attribute: bool,
}

// Saved when the main loop stops inside a long line.
Lean_Locals :: struct #packed {
	expect, raw_open, quoted, quoted_kind, interp: u32,
	attribute, stream_root: bool,
}

hl_lean :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_LEAN)
	expect, raw_open, quoted, quoted_kind: u32
	attribute: bool
	interp: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Lean_Locals)^
		expect = saved.expect
		raw_open = saved.raw_open
		quoted = saved.quoted
		quoted_kind = saved.quoted_kind
		attribute = saved.attribute
		interp = saved.interp
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.lean
			expect = saved.expect
			raw_open = saved.raw_open
			quoted = saved.quoted
			quoted_kind = saved.quoted_kind
			attribute = saved.attribute
			interp = saved.interp
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Lean_Locals)^ = {expect = expect, raw_open = raw_open, quoted = quoted,
				quoted_kind = quoted_kind, attribute = attribute, interp = interp, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs: u32
		if raw_open != 0 {
			lhs = h.ptr
			if lean_raw_body(h, raw_open - 1) {
				raw_open = 0
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			if h.ptr >= h.end {
				break
			}
		}
		c: u32
		cp: u32
		rhs: u32
		if quoted != 0 {
			lhs = h.ptr
			// `quoted` 2: the body of an `s!"..."` string, whose `{` opens a term
			if quoted == 2 {
				for {
					rhs = scan_find3(h, h.ptr, '"', '\\', '{')
					if rhs >= h.end {
						h.ptr = h.end
						break
					}
					c = byte_at(h, rhs)
					if c == '\\' {
						emit(h, TOKEN_STRING, lhs, rhs)
						lhs = lex_escape_end(h, rhs)
						emit(h, TOKEN_STRING_ESCAPE, rhs, lhs)
						h.ptr = lhs
						continue
					}
					h.ptr = rhs + 1
					quoted = 0
					if c == '{' {
						emit(h, TOKEN_STRING, lhs, rhs)
						emit(h, TOKEN_PUNCTUATION_SPECIAL, rhs, h.ptr)
						lhs = h.ptr
						interp = (interp << 8) | 1
					}
					break
				}
				emit(h, TOKEN_STRING, lhs, h.ptr)
				if h.ptr >= h.end {
					break
				}
				continue
			}
			for h.ptr < h.end {
				cp = lean_codepoint(h, h.ptr)
				h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
				if cp == 0xbb {
					quoted = 0
					break
				}
			}
			emit(h, quoted_kind, lhs, h.ptr)
			if h.ptr >= h.end {
				break
			}
		}
		gap := h.ptr
		scan_whitespace(h)
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			expect = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c = lean_byte(h, lhs)
		c2 := lean_byte(h, lhs + 1)
		cp = lean_codepoint(h, lhs)
		if c == '-' && c2 == '-' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '-' {
			c2 = lean_byte(h, lhs + 2)
			lex_nested_block_comment(h, pack32("/-"), pack32("-/"),
				TOKEN_COMMENT_DOC if in_set(c2, {'!', '-'}) else TOKEN_COMMENT)
			continue
		}
		if c == 'r' {
			raw_open = lean_raw_open(h, 1)
			if raw_open != 0 {
				continue
			}
		}
		// `s!"`, `m!"`, and `f!"` open an interpolated string; `interp` holds a
		// brace count per open term, a byte each, innermost lowest, four deep
		if c == '"' {
			if interp < 0x1000000 && lhs - h.src_base >= 2 && byte_at(h, lhs - 1) == '!' {
				c2 = byte_at(h, lhs - 2)
				if in_set(c2, {'f', 'm', 's'}) {
					h.ptr = lhs + 1
					emit(h, TOKEN_STRING, lhs, h.ptr)
					quoted = 2
					continue
				}
			}
		}
		if c == '"' || c == '\'' {
			lex_string(h, c, c == '"', TOKEN_STRING)
			continue
		}
		if cp == 0xab {
			quoted = 1
			quoted_kind = lean_name_kind(expect)
			expect = 0
			h.ptr = utf8_span_end(h, lhs + 1, h.end)
			emit(h, quoted_kind, lhs, h.ptr)
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if c == '#' && lean_is_letter(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			continue
		}
		hl: u32
		if lean_is_letter(cp) {
			for {
				h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
				if h.ptr >= h.end {
					break
				}
				if !lean_is_rest(lean_codepoint(h, h.ptr)) {
					break
				}
			}
			rhs = h.ptr
			// the byte after the name
			c2 = lean_byte(h, rhs)
			kind := lean_word_kind(h, lhs, rhs)
			hl = TOKEN_VARIABLE
			if attribute {
				hl = TOKEN_ATTRIBUTE
			} else {
				if expect != 0 {
					hl = lean_name_kind(expect)
					if c2 != '.' {
						expect = 0
					}
				} else if i32(kind) >= 0 {
					hl = kind & 255
					expect = kind >> 8
				}
				if c2 == '.' {
					hl = TOKEN_NAMESPACE
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_OPERATOR
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if interp != 0 {
				if c == '{' {
					interp += 1
				}
				if c == '}' {
					interp -= 1
					if (interp & 255) == 0 {
						interp = interp >> 8
						hl = TOKEN_PUNCTUATION_SPECIAL
						quoted = 2
					}
				}
			}
		}
		if in_set(c, {',', '.', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if cp == 0x27e8 || cp == 0x27e9 || cp == 0x2983 || cp == 0x2984 {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if cp == 0x2200 || cp == 0x2203 || cp == 0x3bb || cp == 0x3a0 || cp == 0x3a3 {
			hl = TOKEN_KEYWORD_OPERATOR
		}
		if c == '@' && c2 == '[' {
			attribute = true
		}
		if c == ']' {
			attribute = false
		}
		if c == ':' && c2 == '=' {
			hl = TOKEN_OPERATOR
			h.ptr = lhs + 2
		}
		if c != '.' && !attribute {
			expect = 0
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.lean,
			Lean_Carry{expect = expect, raw_open = raw_open, quoted = quoted, quoted_kind = quoted_kind, attribute = attribute, interp = interp})
		h.stream_depth = false
	}
}
