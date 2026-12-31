// Ported from pierre/packages/highlights/src/langs/latex.wat (Apache-2.0)
#+private
package highlights

// Each group value is a token plus a kind in bits 8 and up. Kinds 0-3 are
// commands highlighted as function, keyword, keyword.import, or
// punctuation.list_marker; the token is then the highlight of their next
// `{...}` argument. Kind 4 is `\begin`/`\end`, 5 is `\verb`. Kinds 6 and up
// name environments: 6 math, 7-11 verbatim-like, whose token highlights
// the body.
latex_words := Keyword_Table{groups = {
	{TOKEN_TITLE + 256, "part chapter section subsection subsubsection paragraph subparagraph title author"},
	{TOKEN_STRING + 512,
		"documentclass usepackage RequirePackage LoadClass input include includeonly " +
		"includegraphics bibliography addbibresource"},
	{TOKEN_CONSTANT,
		"label ref eqref pageref autoref cref Cref nameref cite citep citet nocite parencite " +
		"textcite"},
	{TOKEN_LINK_URI, "url href"},
	{TOKEN_EMPHASIS_STRONG, "textbf"},
	{TOKEN_EMPHASIS, "emph textit"},
	{TOKEN_FUNCTION,
		"newcommand renewcommand providecommand def let newenvironment renewenvironment " +
		"DeclareMathOperator"},
	{TOKEN_NONE + 768, "item"},
	{TOKEN_TYPE + 1024, "begin end"},
	{TOKEN_NONE + 1280, "verb"},
	{TOKEN_NONE + 1536, "equation align gather multline flalign alignat eqnarray math displaymath"},
	{TOKEN_TEXT_LITERAL + 1792, "verbatim"},
	{TOKEN_TEXT_LITERAL + 2048, "Verbatim"},
	{TOKEN_TEXT_LITERAL + 2304, "lstlisting"},
	{TOKEN_TEXT_LITERAL + 2560, "minted"},
	{TOKEN_COMMENT + 2816, "comment"},
}}

@(init, private = "file")
latex_words_init :: proc "contextless" () {
	keyword_table_init(&latex_words)
}

// The end of an environment name at `p`: its `}`, or the first byte that
// cannot be part of a name on this line.
latex_env_name_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		c := byte_at(h, p)
		if in_set(c, {'\n', '\r', '$', '%', '\\', '{', '}'}) {
			break
		}
		p += 1
	}
	return p
}

// The keyword value of the environment name [`lhs`,`rhs`), plus 4096 when
// it ends with `*`, or -1 for an unknown name.
latex_env_key :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	star := u32(rhs > lhs && byte_at(h, rhs - 1) == '*')
	return keyword_value(h, &latex_words, lhs, rhs - star) | (star << 12)
}

// Saved when a chunk ends and loaded when the next one starts.
Latex_Carry :: struct #packed {
	math, raw, depth, pend, arg_hl, arg_depth, outer_hl, outer_depth: u32,
	pend_opt, line_empty: bool,
}

// Saved when the main loop stops inside a long line.
Latex_Locals :: struct #packed {
	math, raw, depth, pend, arg_hl, arg_depth, outer_hl, outer_depth: u32,
	pend_opt, line_empty, stream_root: bool,
}

// `math`: 0 text, 1 `$`, 2 `$$`, 3 `\(`, 4 `\[`, 5 a math environment.
// `raw`: the key of an open verbatim or comment environment; its body runs
// to the `\end` with the same key.
// `pend`: the token for the next `{...}` argument of a command such as
// `\section`; an optional `[...]` may come first (`pend_opt`).
// `arg_hl` and `arg_depth`: the token and brace depth of the open argument,
// plus 256 when it opened inside math, where it wins over the math token;
// `outer_hl` and `outer_depth`: the argument it interrupted.
// `line_empty`: no token since the last LF. A blank line ends math and
// arguments, as in TeX, so a stray `$` or `{` cannot color the rest.
// All are checkpointed.
hl_latex :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_LATEX)
	math, raw, depth, pend: u32
	pend_opt: bool
	arg_hl, arg_depth, outer_hl, outer_depth: u32
	line_empty, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Latex_Locals)^
		math = saved.math
		raw = saved.raw
		depth = saved.depth
		pend = saved.pend
		pend_opt = saved.pend_opt
		arg_hl = saved.arg_hl
		arg_depth = saved.arg_depth
		outer_hl = saved.outer_hl
		outer_depth = saved.outer_depth
		line_empty = saved.line_empty
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.latex
			math = saved.math
			raw = saved.raw
			depth = saved.depth
			pend = saved.pend
			pend_opt = saved.pend_opt
			arg_hl = saved.arg_hl
			arg_depth = saved.arg_depth
			outer_hl = saved.outer_hl
			outer_depth = saved.outer_depth
			line_empty = saved.line_empty
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Latex_Locals)^ = {math = math, raw = raw, depth = depth, pend = pend, pend_opt = pend_opt,
				arg_hl = arg_hl, arg_depth = arg_depth, outer_hl = outer_hl, outer_depth = outer_depth,
				line_empty = line_empty, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		p: u32
		q: u32
		// a verbatim or comment body, also resumed at a chunk start
		if raw != 0 {
			p = h.ptr
			for {
				p = lex_find_byte(h, p, '\\')
				if p >= h.end {
					break
				}
				if p + 5 <= h.end && match_at(h, p, "\\end") && byte_at(h, p + 4) == '{' {
					q = latex_env_name_end(h, p + 5)
					if q < h.end && byte_at(h, q) == '}' && latex_env_key(h, p + 5, q) == raw {
						break
					}
				}
				p += 1
			}
			emit(h, raw & 255, h.ptr, p)
			h.ptr = p
			if p >= h.end {
				break
			}
			raw = 0
		}
		lhs := h.ptr
		scan_whitespace(h)
		p = lhs
		for p < h.ptr {
			if byte_at(h, p) == '\n' {
				if line_empty {
					math = 0
					pend = 0
					pend_opt = false
					arg_hl = 0
					arg_depth = 0
					outer_hl = 0
					outer_depth = 0
					depth = 0
				}
				line_empty = true
			}
			p += 1
		}
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		line_empty = false
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_at(h, lhs + 1) if lhs + 1 < h.end else 0
		bracket: {
			hl: u32
			switch c {
			case '%':
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			case '$':
				pend = pend * u32(pend_opt)
				q = 1
				if math == 0 {
					q = u32(c2 == '$') + 1
					math = q
				} else {
					if math == 1 {
						math = 0
					}
					// display math closes only with `$$`
					if math == 2 && c2 == '$' {
						q = 2
						math = 0
					}
				}
				h.ptr = lhs + q
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				continue
			case '{':
				depth += 1
				if pend != 0 && !pend_opt {
					outer_hl = arg_hl
					outer_depth = arg_depth
					arg_hl = pend | (256 if math != 0 else 0)
					arg_depth = depth
					pend = 0
				}
				break bracket
			case '}':
				if arg_depth != 0 && depth == arg_depth {
					arg_hl = outer_hl
					arg_depth = outer_depth
					outer_hl = 0
					outer_depth = 0
				}
				if depth != 0 {
					depth -= 1
				}
				// a group inside a pending command's `[...]` keeps it pending
				pend = pend * u32(pend_opt)
				break bracket
			case '[':
				pend_opt = pend != 0
				break bracket
			case ']':
				pend_opt = false
				break bracket
			case '&':
				pend = pend * u32(pend_opt)
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				continue
			case '#':
				pend = pend * u32(pend_opt)
				if c2 - '1' <= 8 {
					h.ptr = lhs + 2
					emit(h, TOKEN_VARIABLE_PARAMETER, lhs, h.ptr)
					continue
				}
			case '^', '_', '=':
				if math != 0 {
					h.ptr = lhs + 1
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					continue
				}
			case '\\':
				// a command inside a pending command's `[...]` keeps it pending
				pend = pend * u32(pend_opt)
				p = lhs + 1
				// a control symbol: `\\`, `\%`, or the math delimiters `\(`
				// `\)` `\[` `\]`; a backslash before a line break stays alone
				if !is_letter(c2) && c2 != '@' {
					hl = TOKEN_FUNCTION
					if c2 == '(' || c2 == '[' {
						if math == 0 {
							math = 3 if c2 == '(' else 4
						}
						hl = TOKEN_PUNCTUATION_BRACKET
					}
					if c2 == ')' || c2 == ']' {
						if math == (3 if c2 == ')' else 4) {
							math = 0
						}
						hl = TOKEN_PUNCTUATION_BRACKET
					}
					if p < h.end && !is_newline(c2) {
						p = utf8_span_end(h, p + 1, h.end)
					}
					h.ptr = p
					emit(h, hl, lhs, p)
					continue
				}
				// a control word: letters and `@`, then an optional `*`
				q = p
				for {
					q += 1
					if q >= h.end {
						break
					}
					c = byte_at(h, q)
					if !is_letter(c) && c != '@' {
						break
					}
				}
				v := keyword_value(h, &latex_words, p, q)
				kind := u32(i32(v) >> 8)
				if q < h.end && byte_at(h, q) == '*' {
					q += 1
				}
				h.ptr = q
				hl = TOKEN_FUNCTION
				if kind <= 3 {
					if !pend_opt {
						pend = v & 255
					}
					hl = TOKEN_KEYWORD if kind == 1 else (TOKEN_KEYWORD_IMPORT if kind == 2 else (TOKEN_PUNCTUATION_LIST_MARKER if kind == 3 else TOKEN_FUNCTION))
				}
				if kind == 4 {
					hl = TOKEN_KEYWORD
				}
				emit(h, hl, lhs, h.ptr)
				// `\verb|...|`: the body ends at the delimiter or the line
				if kind == 5 {
					c = byte_at(h, h.ptr) if h.ptr < h.end else 0
					if c - 33 <= 93 && !is_letter(c) {
						p = lex_find_either(h, h.ptr + 1, c, '\n')
						if p < h.end && byte_at(h, p) == c {
							p += 1
						}
						emit(h, TOKEN_TEXT_LITERAL, h.ptr, p)
						h.ptr = p
					}
				}
				// `\begin{name}` and `\end{name}` on one line; without a closed
				// name on this line, the next group still names it
				if kind == 4 {
					// `\end` is the four-byte command
					c2 = u32(h.ptr - lhs == 4)
					p = lex_skip_space_at(h, h.ptr)
					q = p
					if p < h.end && byte_at(h, p) == '{' {
						q = latex_env_name_end(h, p + 1)
					}
					if q == p || q >= h.end || byte_at(h, q) != '}' {
						pend = TOKEN_TYPE
						continue
					}
					emit_gap(h, h.ptr, p)
					emit(h, TOKEN_PUNCTUATION_BRACKET, p, p + 1)
					emit(h, TOKEN_TYPE, p + 1, q)
					h.ptr = q + 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, q, h.ptr)
					v = latex_env_key(h, p + 1, q)
					kind = (v & 4095) >> 8 if i32(v) >= 0 else NONE
					if c2 != 0 {
						if kind == 6 && math == 5 {
							math = 0
						}
						continue
					}
					if kind == 6 && math == 0 {
						math = 5
					}
					if i32(kind) >= 7 {
						raw = v
						// Verbatim, lstlisting, and minted options and minted's
						// language, on the `\begin` line, precede the body
						for i32(kind) >= 8 && i32(kind) <= 10 {
							if h.ptr >= h.end {
								break
							}
							c = byte_at(h, h.ptr)
							if c != '[' && c != '{' {
								break
							}
							p = lex_find_either(h, h.ptr + 1, c + 2, '\n')
							if p >= h.end || byte_at(h, p) == '\n' {
								break
							}
							emit(h, TOKEN_PUNCTUATION_BRACKET, h.ptr, h.ptr + 1)
							emit(h, TOKEN_NONE, h.ptr + 1, p)
							h.ptr = p + 1
							emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
						}
					}
				}
				continue
			}
			// plain text up to the next special byte or line break; it ends a
			// pending argument unless it sits in that command's `[...]`
			pend = pend * u32(pend_opt)
			range := splat(4 if math != 0 else 2)
			extra := splat('=' if math != 0 else 10)
			p = lhs + 1
			for p < h.end {
				w := load128(h, p)
				// `#$%&`, `[\]` (`[\]^_` in math), `{`, `}`, LF, and `=` in math
				mask := bitmask(vec_or(vec_or(vec_le(vec_sub(w, splat('#')), splat(3)), vec_le(vec_sub(w, splat('[')), range)),
					vec_or(vec_or(vec_eq(w, splat('{')), vec_eq(w, splat('}'))), vec_or(vec_eq(w, splat('\n')), vec_eq(w, extra)))))
				if mask != 0 {
					p += trailing_zeros(mask)
					break
				}
				p += 16
			}
			if p > h.end {
				p = h.end
			}
			h.ptr = p
			hl = TOKEN_NUMBER if math != 0 else TOKEN_NONE
			if arg_depth != 0 && (arg_hl >= 256 || math == 0) {
				hl = arg_hl & 255
			}
			emit(h, hl, lhs, p)
			continue
		}
		h.ptr = lhs + 1
		emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.latex,
			Latex_Carry{math = math, raw = raw, depth = depth, pend = pend, pend_opt = pend_opt, arg_hl = arg_hl, arg_depth = arg_depth, outer_hl = outer_hl, outer_depth = outer_depth, line_empty = line_empty})
		h.stream_depth = false
	}
}
