// Ported from pierre/packages/highlights/src/langs/d.wat (Apache-2.0)
#+private
package highlights

// Each group's value is its token; the high byte marks what follows:
// 1 the next name is a type, 2 names are module path parts until `;` or
// `:`, 3 the word acts as a type, so `name(` after it defines a function.
// `__FILE__` and the other special tokens share hash features, so
// `d_word_kind` matches them by shape instead.
d_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if do for try case else goto with break catch throw while return switch default finally " +
		"foreach continue foreach_reverse"},
	{TOKEN_KEYWORD_DECLARATION + 256, "enum class union struct template interface"},
	{TOKEN_KEYWORD_DECLARATION, "alias mixin function delegate"},
	{TOKEN_KEYWORD_IMPORT + 512, "import module"},
	{TOKEN_TYPE_BUILTIN + 768,
		"int bool byte cent char long real uint void ubyte ucent dchar float ireal creal short " +
		"ulong wchar double ushort ifloat cfloat string size_t idouble cdouble dstring wstring " +
		"noreturn ptrdiff_t"},
	{TOKEN_KEYWORD + 768, "auto"},
	{TOKEN_KEYWORD,
		"in is asm new out ref body cast lazy pure align const debug final inout scope assert " +
		"delete export extern public pragma shared static typeid typeof nothrow package private " +
		"version abstract override unittest __traits __vector immutable invariant protected " +
		"__gshared deprecated synchronized __parameters"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "this super"},
}}

@(init, private = "file")
d_words_init :: proc "contextless" () {
	keyword_table_init(&d_words)
}

d_word_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	if match_at(h, lhs, "__") {
		if lex_is_const_case(h, lhs, rhs) {
			return TOKEN_CONSTANT_BUILTIN
		}
	}
	return keyword_value(h, &d_words, lhs, rhs)
}

// Scan a `"` string body from `h.ptr`; bytes from `seg` are not yet emitted.
// D strings span lines and use C escapes. Returns 1 while the string is
// still open at `h.end`, so the caller resumes it in the next chunk.
d_string_body :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) == '"' {
			h.ptr += 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return false
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		e := lex_c_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return true
}

// Bits 16+ of `depth`: 1 an open `"` string, 2 a backtick string, 3 a `/*`
// comment, 4+n a `/+` comment nested n deep. Returns the depth still open at `h.end`, or 0.
d_token_string :: proc(h: ^Lexer, depth: u32) -> u32 {
	depth := depth
	stop: u32
	lhs := h.ptr
	scan: for {
		k := depth >> 16
		c: u32
		if k != 0 {
			closed: {
				if k == 1 {
					for {
						h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
						if h.ptr >= h.end {
							break scan
						}
						h.ptr += 1
						if byte_at(h, h.ptr - 1) == '"' {
							break closed
						}
						h.ptr += u32(h.ptr < h.end)
					}
				}
				if k == 2 {
					h.ptr = lex_find_byte(h, h.ptr, '`')
					if h.ptr >= h.end {
						break
					}
					h.ptr += 1
					break closed
				}
				if k == 3 {
					c = h.ptr
					scan_block_comment_end(h)
					if h.ptr >= c + 2 && match_at(h, h.ptr - 2, "*/") {
						break closed
					}
					break
				}
				for {
					if h.ptr >= h.end {
						break scan
					}
					c = byte_at(h, h.ptr)
					h.ptr += 1
					k = byte_in_range(h, h.ptr)
					if c == '+' && k == '/' {
						h.ptr += 1
						depth -= 0x10000
						if depth < 0x50000 {
							break
						}
					}
					if c == '/' && k == '+' {
						h.ptr += 1
						depth += 0x10000
					}
				}
			}
			depth &= 0xffff
		}
		// the next brace or `"` is searched once per pass over it, so `/` and
		// `'` stops in a long token string stay linear
		if h.ptr > stop {
			stop = scan_find3(h, h.ptr, '{', '}', '"')
		}
		k = h.end
		h.end = stop
		h.ptr = scan_find3(h, h.ptr, '\'', '`', '/')
		h.end = k
		if h.ptr >= h.end {
			break
		}
		c = byte_at(h, h.ptr)
		h.ptr += 1
		if c == '/' {
			k = byte_in_range(h, h.ptr)
			if k == '/' {
				scan_to_line_end(h)
			}
			if k == '*' || k == '+' {
				h.ptr += 1
				depth += (0x30000 if k == '*' else 0x50000)
			}
			continue
		}
		if c == '\'' {
			for {
				h.ptr = scan_find_special(h, h.ptr, h.end, '\'', true, true)
				if h.ptr >= h.end {
					continue scan
				}
				c = byte_at(h, h.ptr)
				if is_newline(c) {
					continue scan
				}
				h.ptr += 1
				if c == '\'' {
					continue scan
				}
				c = byte_in_range(h, h.ptr)
				h.ptr += u32(h.ptr < h.end && !is_newline(c))
			}
		}
		depth += (0x10000 if c == '"' else (0x20000 if c == '`' else (1 if c == '{' else NONE)))
		if depth == 0 {
			break
		}
	}
	emit(h, TOKEN_STRING, lhs, h.ptr)
	return depth
}

// `q"` and a delimiter: a bracket closes with its partner and `"`, other
// punctuation with itself and `"`. A heredoc name (`q"EOS ... EOS"`) falls
// back to a raw string up to the next quote, which ends it in practice.
d_delimited_string :: proc(h: ^Lexer) {
	lhs := h.ptr
	close := byte_in_range(h, lhs + 2)
	if is_ident_continue(close) || close <= 32 {
		h.ptr = lhs + 1
		emit(h, TOKEN_STRING, lhs, h.ptr)
		lex_raw_string(h, '"', true, TOKEN_STRING)
		return
	}
	// `(` `[` `{` `<` pair with the byte one or two above them
	if close == '(' {
		close = ')'
	} else if in_set(close, {'[', '{'}) {
		close += 2
	} else if close == '<' {
		close = '>'
	}
	p := lhs + 3
	for {
		p = lex_find_byte(h, p, close)
		if p >= h.end {
			break
		}
		if byte_in_range(h, p + 1) == '"' {
			h.ptr = p + 2
			emit(h, TOKEN_STRING, lhs, h.ptr)
			return
		}
		p += 1
	}
	h.ptr = h.end
	emit(h, TOKEN_STRING, lhs, h.ptr)
	stream_set_fixed32(h, close | 0x2200, 2, TOKEN_STRING)
}

// Saved when a chunk ends and loaded when the next one starts.
D_Carry :: struct #packed {
	expect, q_depth: u32,
	dq, after_type, member: bool,
}

// Saved when the main loop stops inside a long line.
D_Locals :: struct #packed {
	expect, q_depth: u32,
	dq, after_type, member, stream_root: bool,
}

// `expect`: 1 the next name is a type, 2 names are module path parts until
// `;` or `:`. `dq` is 1 while a `"` string is open and `q_depth` the brace
// depth of an open `q{...}`; all three carry across chunks. `after_type` (a
// type came last, so `name(` defines a function) and `member` (after `.`)
// reset on line breaks outside comments.
hl_d :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_D)
	hl, expect: u32
	dq: bool
	q_depth: u32
	after_type, member, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, D_Locals)^
		expect = saved.expect
		dq = saved.dq
		q_depth = saved.q_depth
		after_type = saved.after_type
		member = saved.member
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.d
			expect = saved.expect
			dq = saved.dq
			q_depth = saved.q_depth
			after_type = saved.after_type
			member = saved.member
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, D_Locals)^ = {expect = expect, dq = dq, q_depth = q_depth, after_type = after_type,
				member = member, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if dq {
			dq = d_string_body(h, h.ptr)
			if h.ptr >= h.end {
				break
			}
		}
		if q_depth != 0 {
			q_depth = d_token_string(h, q_depth)
			if h.ptr >= h.end {
				break
			}
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			after_type = false
			member = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		c3 := byte_in_range(h, lhs + 2)
		// `//`, `/* */`, and nesting `/+ +/`; `///`, `/**`, and `/++` are docs
		if c == '/' {
			hl = TOKEN_COMMENT_DOC if c3 == c2 && byte_in_range(h, lhs + 3) != '/' else TOKEN_COMMENT
			if c2 == '/' {
				lex_line_comment(h, 2, hl)
				continue
			}
			if c2 == '*' {
				lex_block_comment(h, 2, hl)
				continue
			}
			if c2 == '+' {
				lex_nested_block_comment(h, pack32("/+"), pack32("+/"), hl)
				continue
			}
		}
		// `#line` directives, and the `#!` script line that opens a file
		if c == '#' && lex_line_byte_before(h, lhs) == 0 {
			scan_to_line_end(h)
			emit(h, TOKEN_COMMENT if lhs == h.doc_start && c2 == '!' else TOKEN_PREPROC, lhs, h.ptr)
			continue
		}
		if c == '"' {
			h.ptr = lhs + 1
			dq = d_string_body(h, lhs)
			after_type = false
			member = false
			continue
		}
		if c == '`' {
			lex_raw_string(h, '`', true, TOKEN_STRING)
			continue
		}
		if c == '\'' {
			lex_string(h, '\'', false, TOKEN_STRING)
			continue
		}
		// WYSIWYG `r"..."` and hex `x"..."` strings have no escapes
		if c2 == '"' && (c == 'r' || c == 'x') {
			h.ptr = lhs + 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			lex_raw_string(h, '"', true, TOKEN_STRING)
			continue
		}
		if c == 'q' {
			if c2 == '"' {
				d_delimited_string(h)
				continue
			}
			if c2 == '{' {
				h.ptr = lhs + 2
				emit(h, TOKEN_STRING, lhs, h.ptr)
				q_depth = d_token_string(h, 1)
				continue
			}
		}
		if c >= 0x80 || is_letter(c) || c == '_' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			// a `c`, `w`, or `d` right after a closing quote is the string's suffix
			if rhs == lhs + 1 && lhs > h.src_base {
				c3 = byte_at(h, lhs - 1)
				if (c3 == '"' || c3 == '`') && in_set(c, {'c', 'd', 'w'}) {
					emit(h, TOKEN_STRING, lhs, rhs)
					continue
				}
			}
			// the next byte on the line, after blanks
			c2 = byte_in_range(h, lex_skip_space_at(h, rhs))
			// `to!string(x)` instantiates a template; `a != b` does not
			c3 = u32(c2 == '(' || byte_in_range(h, rhs) == '!' && byte_in_range(h, rhs + 1) != '=')
			kind := NONE
			classified: {
				if expect == 2 {
					hl = TOKEN_NAMESPACE
					break classified
				}
				if member {
					hl = TOKEN_FUNCTION_METHOD if c3 != 0 else TOKEN_PROPERTY
					break classified
				}
				kind = d_word_kind(h, lhs, rhs)
				if i32(kind) >= 0 {
					hl = kind & 255
					if (kind >> 8) - 1 < 2 {
						expect = kind >> 8
					}
					break classified
				}
				// `enum x = 1;` declares a constant, not a type
				if expect != 0 {
					hl = TOKEN_VARIABLE if c2 == '=' else TOKEN_TYPE
					expect = 0
					break classified
				}
				if c3 != 0 {
					hl = TOKEN_FUNCTION_DEFINITION if after_type else (TOKEN_TYPE if is_upper(c) else TOKEN_FUNCTION)
					break classified
				}
				if lex_is_const_case(h, lhs, rhs) {
					hl = TOKEN_CONSTANT
					break classified
				}
				hl = TOKEN_TYPE if is_upper(c) else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			after_type = hl == TOKEN_TYPE || (kind >> 8) == 3
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_hex_number(h, true)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			after_type = false
			continue
		}
		// `@safe`, `@nogc`, `@property`, and `@(...)` user attributes
		if c == '@' {
			h.ptr = lhs + 1
			if c2 >= 0x80 || is_letter(c2) || c2 == '_' {
				scan_ident_run(h, '_')
			}
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			after_type = false
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		member = false
		if c == '.' {
			// `..` slices and `...` variadics; a lone `.` reaches a member
			if c2 == '.' {
				h.ptr = lhs + (3 if c3 == '.' else 2)
				hl = TOKEN_OPERATOR
			} else {
				hl = TOKEN_PUNCTUATION_DELIMITER
				member = true
			}
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			expect = 0
		}
		if in_set(c, {',', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c != ',' {
				expect = 0
			}
		}
		if c == '$' {
			hl = TOKEN_VARIABLE_SPECIAL
		}
		// one run of operator bytes, stopping before a comment opener
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
			for h.ptr < h.end {
				c3 = byte_at(h, h.ptr)
				if !in_set(c3, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				if c3 == '/' {
					c3 = byte_in_range(h, h.ptr + 1)
					if in_set(c3, {'*', '+', '/'}) {
						break
					}
				}
				h.ptr += 1
			}
		}
		if hl == 0 {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
		// pointer and array types keep a pending definition name; `| 6` maps
		// only `[`, `]`, `Y`, and `_` onto `_`, and names never reach here
		after_type = after_type && h.ptr == lhs + 1 && (c == '*' || (c | 6) == '_')
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.d,
			D_Carry{expect = expect, dq = dq, q_depth = q_depth, after_type = after_type, member = member})
		h.stream_depth = false
	}
}
