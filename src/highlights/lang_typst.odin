// Ported from pierre/packages/highlights/src/langs/typst.wat (Apache-2.0)
#+private
package highlights

// +256: after `#`, the word starts a statement that runs to the line end.
typst_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "let"},
	{TOKEN_KEYWORD + 256, "set show context"},
	{TOKEN_KEYWORD_IMPORT + 256, "import include"},
	{TOKEN_KEYWORD_CONTROL + 256, "if for while return"},
	{TOKEN_KEYWORD_CONTROL, "else break continue"},
	{TOKEN_KEYWORD_OPERATOR, "in not and or"},
	{TOKEN_KEYWORD, "as"},
	{TOKEN_CONSTANT_BUILTIN, "none auto"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
typst_words_init :: proc "contextless" () {
	keyword_table_init(&typst_words)
}

// The next markup byte that may start syntax at or after `p`, or `h.end`:
// `#$*/<@`, `[\]^_` and the backtick, and line breaks. One SIMD step per
// 16 bytes; `^` and VT/FF only split a text run.
typst_text_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		w := load128(h, p)
		mask := bitmask(vec_or(vec_or(vec_le(vec_sub(w, splat('#')), splat(1)), vec_le(vec_sub(w, splat('[')), splat(5))),
			vec_or(vec_or(vec_eq(w, splat('*')), vec_eq(w, splat('/'))), vec_or(vec_or(vec_eq(w, splat('<')), vec_eq(w, splat('@'))), vec_le(vec_sub(w, splat('\n')), splat(3))))))
		if mask != 0 {
			p += trailing_zeros(mask)
			break
		}
		p += 16
	}
	return p if p < h.end else h.end
}

// Advance `h.ptr` over a label name: identifier runs joined by `.` or `:`
// (`fig:plot`), so a trailing `.` ends a sentence instead.
typst_label_name :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '-')
		c := byte_in_range(h, h.ptr)
		if (c == '.' || c == ':') && is_ident_continue(byte_in_range(h, h.ptr + 1)) {
			h.ptr += 1
		} else {
			break
		}
	}
}

// Scan raw text from `h.ptr` to the first run of `n` backticks, or to `h.end`.
// Bytes from `seg` are not yet emitted. Returns `n` while the raw text is
// open, or 0 once it closed.
typst_raw :: proc(h: ^Lexer, seg, n: u32) -> u32 {
	n := n
	for {
		h.ptr = lex_find_byte(h, h.ptr, '`')
		if h.ptr >= h.end {
			break
		}
		p := h.ptr
		for {
			h.ptr += 1
			if byte_in_range(h, h.ptr) != '`' {
				break
			}
		}
		if h.ptr - p < n {
			continue
		}
		h.ptr = p + n
		n = 0
		break
	}
	emit(h, TOKEN_TEXT_LITERAL, seg, h.ptr)
	return n
}

// Bytes from `seg` are not yet emitted. Returns 1 while the string is open at `h.end`.
typst_string :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
		if h.ptr >= h.end {
			break
		}
		p := h.ptr
		if byte_at(h, p) == '"' {
			h.ptr = p + 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return false
		}
		emit(h, TOKEN_STRING, seg, p)
		e := lex_escape_end(h, p)
		if byte_in_range(h, p + 1) == 'u' && byte_in_range(h, p + 2) == '{' {
			seg = scan_hex_run(h, p + 3, 6)
			if byte_in_range(h, seg) == '}' {
				e = seg + 1
			}
		}
		emit(h, TOKEN_STRING_ESCAPE, p, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return true
}

// Saved when a chunk ends and loaded when the next one starts.
Typst_Carry :: struct #packed {
	stack: u64,
	flags, raw, over: u32,
	mid, str: bool,
}

// Saved when the main loop stops inside a long line.
Typst_Locals :: struct #packed {
	stack: u64,
	flags, raw, over: u32,
	mid, str, stream_root: bool,
}

// Typst switches between markup, code, and math. `stack` holds the open
// modes, three bits each, top in the low bits: 0 the document's markup,
// 1 a `[...]` content block, 2 a `{...}` code block, 3 `(...)` in code,
// 4 `$...$` math, 5 a `#` expression after an atom, 6 a `#` expression
// before its first atom, 7 a `#let`-like statement that ends with the
// line. A blank ends a `#` expression unless a call, content block, or
// field follows its atom. `flags`: 1 strong, 2 emphasis, 4 heading, all
// ended by the line. `mid`: a token precedes on this line. `raw`: the
// backtick count of open raw text. `str`: a string is open. `over`: brackets
// opened on a full stack (21 frames), counted but not pushed.
hl_typst :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TYPST)
	lhs, tok: u32
	stack: u64
	flags: u32
	mid: bool
	raw: u32
	str: bool
	over: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Typst_Locals)^
		stack = saved.stack
		flags = saved.flags
		mid = saved.mid
		raw = saved.raw
		str = saved.str
		over = saved.over
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.typst
			stack = saved.stack
			flags = saved.flags
			mid = saved.mid
			raw = saved.raw
			str = saved.str
			over = saved.over
		}
		if raw != 0 {
			raw = typst_raw(h, h.ptr, raw)
		}
		if str {
			str = typst_string(h, h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Typst_Locals)^ = {stack = stack, flags = flags, mid = mid, raw = raw, str = str,
				over = over, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		emit_block: {
			gap := h.ptr
			scan_whitespace(h)
			v := u32(lex_gap_has_break(h, gap, h.ptr))
			if v != 0 {
				mid = false
				flags = 0
			}
			top: u32
			// a blank ends `#` expressions; a line break also ends statements
			if h.ptr > gap {
				for {
					top = u32(stack & 7)
					if top - 5 <= 1 || (u32(top == 7) & v) != 0 {
						stack = stack >> 3
					} else {
						break
					}
				}
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			h.ptr = lhs + 1
			first := !mid
			mid = true
			top = u32(stack & 7)
			atom := false
			// after its atom, a `#` expression continues only with a call,
			// a content block, or a field
			if top == 5 {
				if c != '(' && c != '[' && !(c2 >= 0x80 || is_letter(c2) ||
					c2 == '_' if c == '.' else byte_at(h, lhs - 1) == '.') {
					stack = stack >> 3
					h.ptr = lhs
					mid = !first
					continue
				}
			}
			// the first atom of a `#` expression takes the `#` into its token
			if top == 6 {
				stack = stack ~ 3
				top = 5
				atom = true
				lhs -= 1
			}
			// shared by every mode: comments, raw text, and `#` expressions
			if c == '/' {
				if c2 == '/' {
					h.ptr = lhs
					lex_line_comment(h, 2, TOKEN_COMMENT)
					mid = !first
					continue
				}
				if c2 == '*' {
					h.ptr = lhs
					lex_nested_block_comment(h, pack32("/*"), pack32("*/"), TOKEN_COMMENT)
					continue
				}
			}
			if c == '`' && top != 4 {
				for {
					if byte_in_range(h, h.ptr) == '`' {
						h.ptr += 1
					} else {
						break
					}
				}
				v = h.ptr - lhs
				if v == 2 {
					tok = TOKEN_TEXT_LITERAL
					break emit_block
				}
				raw = typst_raw(h, lhs, v)
				continue
			}
			if c == '#' && (top <= 1 || top == 4) {
				if (c2 >= 0x80 || is_letter(c2) || c2 == '_' ||
					in_set(c2, {'"', '(', '[', '{'})) && stack < 0x1000000000000000 {
					stack = (stack << 3) | 6
					mid = !first
					continue
				}
			}
			p: u32
			q: u32
			// ---- markup ----
			if top <= 1 {
				text: {
					if first {
						// `= Heading`
						if c == '=' {
							for {
								if byte_in_range(h, h.ptr) == '=' {
									h.ptr += 1
								} else {
									break
								}
							}
							v = byte_in_range(h, h.ptr)
							if is_blank(v) {
								flags = 4
								tok = TOKEN_TITLE
								break emit_block
							}
							h.ptr = lhs + 1
						}
						// `- item`, `+ item`, `1. item`, and `/ Term: text`
						p = h.ptr
						if is_digit(c) {
							for {
								if is_digit(byte_in_range(h, p)) {
									p += 1
								} else {
									break
								}
							}
							if byte_in_range(h, p) == '.' {
								p += 1
							}
						}
						v = byte_in_range(h, p)
						if (byte_at(h, p - 1) == '.' if is_digit(c) else in_set(c, {'+', '-', '/'})) && is_blank(v) {
							h.ptr = p
							emit(h, TOKEN_PUNCTUATION_LIST_MARKER, lhs, p)
							if c == '/' {
								p = lex_skip_space_at(h, h.ptr)
								q = lex_find_either(h, p, ':', '\n')
								if byte_in_range(h, q) == ':' {
									emit_gap(h, h.ptr, p)
									emit(h, TOKEN_PROPERTY, p, q)
									h.ptr = q
								}
							}
							continue
						}
					}
					switch c {
					case '\\':
						// `\#`, `\u{1F600}`, or a forced line break
						if c2 == 'u' && byte_in_range(h, lhs + 2) == '{' {
							p = scan_hex_run(h, lhs + 3, 6)
							if byte_in_range(h, p) == '}' {
								h.ptr = p + 1
							}
						}
						if h.ptr == lhs + 1 && c2 > '\r' {
							h.ptr = utf8_span_end(h, lhs + 2, h.end)
						}
						tok = TOKEN_STRING_ESCAPE
						break emit_block
					case '$':
						if stack >= 0x1000000000000000 {
							over += 1
						} else {
							stack = (stack << 3) | 4
						}
						tok = TOKEN_PUNCTUATION_BRACKET
						break emit_block
					case '[':
						if stack >= 0x1000000000000000 {
							over += 1
						} else {
							stack = (stack << 3) | 1
						}
						tok = TOKEN_NONE
						break emit_block
					case ']':
						if top == 0 {
							break text
						}
						if over != 0 {
							over -= 1
						} else {
							stack = stack >> 3
						}
						v = u32(stack & 7)
						tok = TOKEN_NONE if v <= 1 else TOKEN_PUNCTUATION_BRACKET
						break emit_block
					case '*', '_':
						// a delimiter between two word characters is text
						if is_ident_continue(c2) && lhs > h.src_base && is_ident_continue(byte_at(h, lhs - 1)) {
							break text
						}
						v = 1 if c == '*' else 2
						flags = flags ~ v
						tok = TOKEN_TITLE if (flags & 4) != 0 else (TOKEN_EMPHASIS_STRONG if v == 1 else TOKEN_EMPHASIS)
						break emit_block
					case '<', '@':
						// `<label>` and `@reference`
						typst_label_name(h)
						if h.ptr == lhs + 1 {
							break text
						}
						if c == '<' {
							if byte_in_range(h, h.ptr) != '>' {
								h.ptr = lhs + 1
								break text
							}
							h.ptr += 1
						}
						tok = TOKEN_LABEL
						break emit_block
					}
				}
				// a text run; an `http://` or `https://` link ends it
				p = typst_text_end(h, h.ptr)
				q = p
				if p - lhs >= 5 && byte_at(h, p - 1) == ':' && byte_in_range(h, p) == '/' &&
					byte_in_range(h, p + 1) == '/' {
					q = p - 5
					if q > lhs && byte_at(h, p - 2) == 's' {
						q -= 1
					}
					if !match_at(h, q, "http") {
						q = p
					}
				}
				emit(h,
					TOKEN_TITLE if (flags & 4) != 0 else (TOKEN_EMPHASIS_STRONG if (flags & 1) != 0 else (TOKEN_EMPHASIS if (flags & 2) != 0 else TOKEN_NONE)),
					lhs, q)
				h.ptr = p
				if q < p {
					for {
						v = byte_in_range(h, h.ptr)
						if v <= ' ' || in_set(v, {'(', ')', '<', '>', '[', ']', '{', '}'}) || v == '"' {
							break
						}
						h.ptr += 1
					}
					// a sentence's closing punctuation is not part of the link
					for {
						v = byte_at(h, h.ptr - 1)
						if in_set(v, {',', '.', ':', ';'}) {
							h.ptr -= 1
						} else {
							break
						}
					}
					emit(h, TOKEN_LINK_URI, q, h.ptr)
				}
				continue
			}
			// ---- math ----
			if top == 4 {
				if c == '$' {
					if over != 0 {
						over -= 1
					} else {
						stack = stack >> 3
					}
					tok = TOKEN_PUNCTUATION_BRACKET
					break emit_block
				}
				if c == '\\' {
					if c2 > '\r' {
						h.ptr = utf8_span_end(h, lhs + 2, h.end)
					}
					tok = TOKEN_STRING_ESCAPE
					break emit_block
				}
				if c == '"' {
					str = typst_string(h, lhs)
					continue
				}
				// letters make names (`x`, `alpha`, `arrow.r`, `sqrt(x)`); `_`
				// and digits stay apart, as in `x_1` and `2x`
				v = c | ' '
				if c >= 0x80 || is_lower(v) {
					h.ptr = lhs
					for {
						h.ptr += 1
						v = byte_in_range(h, h.ptr)
						if v == '.' {
							v = byte_in_range(h, h.ptr + 1)
							if is_letter(v) {
								continue
							}
							v = '.'
						}
						if v < 0x80 && !is_letter(v) {
							break
						}
					}
					// a single letter before `(` is a product, not a call
					tok = TOKEN_VARIABLE if h.ptr == lhs + 1 else (TOKEN_FUNCTION if v == '(' else TOKEN_CONSTANT)
					break emit_block
				}
				if is_digit(c) {
					for {
						v = byte_in_range(h, h.ptr)
						if is_digit(v) || v == '.' && is_digit(byte_in_range(h, h.ptr + 1)) {
							h.ptr += 1
						} else {
							break
						}
					}
					tok = TOKEN_NUMBER
					break emit_block
				}
				tok = TOKEN_PUNCTUATION_BRACKET if in_set(c, {'(', ')', '[', ']', '{', '}'}) else (TOKEN_PUNCTUATION_DELIMITER if c == ',' ||
					c == ';' else TOKEN_OPERATOR)
				break emit_block
			}
			// ---- code ----
			switch c {
			case '"':
				if atom {
					lhs += 1
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs - 1, lhs)
				}
				h.ptr = lhs + 1
				str = typst_string(h, lhs)
				continue
			case '{', '(', '[', '$':
				tok = TOKEN_PUNCTUATION_BRACKET
				if stack >= 0x1000000000000000 {
					over += 1
					break emit_block
				}
				stack = (stack << 3) | u64(2 if c == '{' else (3 if c == '(' else (1 if c == '[' else 4)))
				break emit_block
			case '}', ')', ']':
				tok = TOKEN_PUNCTUATION_BRACKET
				if over != 0 {
					over -= 1
					break emit_block
				}
				// a closer ends the statements and `#` expressions inside it
				for {
					top = u32(stack & 7)
					if top >= 5 {
						stack = stack >> 3
					} else {
						break
					}
				}
				if top == (2 if c == '}' else (3 if c == ')' else 1)) {
					stack = stack >> 3
				}
				break emit_block
			case ';':
				if top == 7 {
					stack = stack >> 3
				}
				tok = TOKEN_PUNCTUATION_DELIMITER
				break emit_block
			case ',', ':':
				tok = TOKEN_PUNCTUATION_DELIMITER
				break emit_block
			case '.':
				// `..` spreads, `.5` is a number, `.` reads a field
				if !is_digit(c2) {
					if c2 == '.' {
						h.ptr = lhs + 2
					}
					tok = TOKEN_PUNCTUATION_DELIMITER if c2 != '.' else TOKEN_OPERATOR
					break emit_block
				}
			}
			if c >= 0x80 || is_letter(c) || c == '_' {
				p = h.ptr - 1
				q = byte_at(h, p - 1) if p > h.src_base else 0
				scan_ident_run(h, '-')
				v = keyword_value(h, &typst_words, p, h.ptr)
				if i32(v) >= 0 {
					emit(h, v & 255, lhs, h.ptr)
					if atom && v >= 256 {
						stack |= 7
					}
					continue
				}
				c2 = byte_in_range(h, h.ptr)
				tok = (TOKEN_FUNCTION_METHOD if q == '.' else TOKEN_FUNCTION) if c2 == '(' ||
					c2 == '[' else (TOKEN_PROPERTY if c2 == ':' else (TOKEN_PROPERTY if q == '.' else TOKEN_VARIABLE))
				break emit_block
			}
			if is_digit(c) || c == '.' {
				h.ptr = lhs
				lex_scan_number(h)
				if byte_in_range(h, h.ptr) == '%' {
					h.ptr += 1
				}
				tok = TOKEN_NUMBER
				break emit_block
			}
			tok = TOKEN_OPERATOR if in_set(c,
				{'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) else TOKEN_NONE
		}
		emit(h, tok, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.typst,
			Typst_Carry{stack = stack, flags = flags, mid = mid, raw = raw, str = str, over = over})
		h.stream_depth = false
	}
}
