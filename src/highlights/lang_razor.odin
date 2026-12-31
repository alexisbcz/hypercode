// Ported from pierre/packages/highlights/src/langs/razor.wat (Apache-2.0)
#+private
package highlights

Razor_State :: struct {
	// The bracket depth `razor_expr_end` leaves at its stop.
	razor_depth: u32,
}

// 1 a statement whose header runs to its `{`, 2 `using` (a statement before
// `(`, else a directive), 3 a `@code` block, 4 `@section`, 5 a directive that
// takes the rest of its line.
razor_words := Keyword_Table{groups = {
	{0, "if for foreach while switch lock try do"},
	{0, "using"},
	{0, "code functions"},
	{0, "section"},
	{0,
		"model inject page layout inherits implements namespace attribute typeparam rendermode " +
		"preservewhitespace addTagHelper removeTagHelper tagHelperPrefix"},
}}

@(init, private = "file")
razor_words_init :: proc "contextless" () {
	keyword_table_init(&razor_words)
}

// Each piece starts fresh, so the C# lexer drops a comment or string mode open
// at a chunk end; `hl_razor` continues those itself (`xline`).
razor_cs :: proc(h: ^Lexer, to: u32) {
	save := h.end
	h.end = to
	hl_csharp(h)
	h.end = save
	h.ptr = to
	h.stream_mode = 0
}

// A stack 30 deep stays as it is.
razor_push :: proc(stack: u64, kind: u32) -> u64 {
	if stack >= 0x1000000000000000 {
		return stack
	}
	return ((stack if stack != 0 else 1) << 2) | u64(kind)
}

razor_pop :: proc(stack: u64) -> u64 {
	stack := stack
	stack = stack >> 2
	return stack if stack > 1 else 0
}

// Just past the bracket that balances the `(` or `[` at `p`, or for a
// statement header (`header`) at its first `{`; else the line end. `depth`:
// the brackets still open from the line before.
razor_expr_end :: proc(h: ^Lexer, p: u32, header: bool, depth: u32) -> u32 {
	p := p
	depth := depth
	for p < h.end {
		c := byte_at(h, p)
		if is_newline(c) {
			break
		}
		if header && depth == 0 && c == '{' {
			break
		}
		p += 1
		if c == '"' || c == '\'' {
			for {
				p = scan_find_special(h, p, h.end, c, true, true)
				if byte_in_range(h, p) == '\\' {
					p += 1
					c2 := byte_in_range(h, p)
					p += u32(!in_set(c2, {'\n', '\r'}))
				} else {
					break
				}
			}
			p += u32(byte_in_range(h, p) == c)
			continue
		}
		if in_set(c, {'(', '['}) {
			depth += 1
		}
		if in_set(c, {')', ']'}) {
			depth -= u32(depth != 0)
			if (u32(header) | depth) == 0 {
				break
			}
		}
	}
	h.razor_depth = depth
	return p if p < h.end else h.end
}

// The closing quote of a verbatim string body from `p`, or `h.end`; a doubled
// quote is an escaped one.
razor_verbatim_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		p = lex_find_byte(h, p, '"')
		if byte_in_range(h, p + 1) == '"' {
			p += 2
		} else {
			break
		}
	}
	return p
}

razor_implicit_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	c: u32
	save := h.ptr
	for {
		h.ptr = p
		scan_ident_run(h, '_')
		p = h.ptr
		for {
			c = byte_in_range(h, p)
			if c == '(' || c == '[' {
				p = razor_expr_end(h, p, false, 0)
			} else {
				break
			}
		}
		c = p + u32(c == '?' && byte_in_range(h, p + 1) == '.')
		if byte_in_range(h, c) != '.' {
			break
		}
		if !is_ident_start(byte_in_range(h, c + 1)) {
			break
		}
		p = c + 1
	}
	h.ptr = save
	return p
}

// Saved when a chunk ends and loaded when the next one starts.
Razor_Carry :: struct #packed {
	stack: u64,
	markup, await, xline: u32,
	stmt, enter, line_markup: bool,
}

// Saved when the main loop stops inside a long line.
Razor_Locals :: struct #packed {
	stack: u64,
	markup, await, xline, markup_end: u32,
	stmt, enter, line_markup, resumed, stream_root: bool,
}

// `stack`: open blocks and elements, two bits each above a 1 bit: 0 a C# brace,
// 1 a code block, 2 an element in a code block, 3 a section body. `markup`: the
// `tmpl_markup` state. `enter`: the one tag a statement starts; `line_markup`: an
// `@:` line. `await`: waiting for the `{` of a code block (1) or section (2),
// or for `else`, `catch`, `finally`, `while` (3), or 3 + the open brackets
// of an `@( )` that goes on. `xline`: a C# block comment
// (1), verbatim string (2), or raw string (3) open at a line end. `stmt`: a C#
// statement may start.
hl_razor :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_RAZOR)
	stack: u64
	markup, await, xline: u32
	stmt, enter, line_markup: bool
	markup_end, p, q: u32
	resumed, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Razor_Locals)^
		stack = saved.stack
		markup = saved.markup
		await = saved.await
		xline = saved.xline
		stmt = saved.stmt
		enter = saved.enter
		line_markup = saved.line_markup
		markup_end = saved.markup_end
		resumed = saved.resumed
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.razor
			stack = saved.stack
			markup = saved.markup
			await = saved.await
			xline = saved.xline
			stmt = saved.stmt
			enter = saved.enter
			line_markup = saved.line_markup
		}
		markup_end = 0
		resumed = false
		if h.stream_region_kind != 0 {
			resumed = stream_resume_any_region(h)
		}
	}
	done: {
		if resumed {
			break done
		}
		next: for {
			if live_root && h.ptr >= h.live_limit {
				live_locals(h, Razor_Locals)^ = {stack = stack, markup = markup, await = await, xline = xline,
					stmt = stmt, enter = enter, line_markup = line_markup, markup_end = markup_end, resumed = resumed,
					stream_root = stream_root}
				h.live_suspended = true
				return
			}
			if h.ptr >= h.end {
				break
			}
			lhs := h.ptr
			top := u32(stack & 3) if stack > 1 else 4
			open_brace: {
				close_brace: {
					header: {
						c: u32
						if await != 0 {
							if await >= 4 {
								p = razor_expr_end(h, lhs, false, await - 3)
								await = 0
								if h.razor_depth != 0 {
									p = markdown_after_line(h, p)
									await = h.razor_depth + 3
								}
								razor_cs(h, p)
								continue
							}
							scan_whitespace(h)
							emit_gap(h, lhs, h.ptr)
							if h.ptr >= h.end {
								continue
							}
							lhs = h.ptr
							c = await
							await = 0
							if c < 3 {
								if byte_at(h, lhs) == '{' {
									p = lhs
									q = 1 if c == 1 else 3
									break open_brace
								}
								continue
							}
							scan_ident_run(h, '_')
							p = h.ptr - lhs
							h.ptr = lhs
							if p == 4 && match_at(h, lhs, "else") || p == 7 && match_at(h, lhs, "finally") ||
								p == 5 && (match_at(h, lhs, "catch") || match_at(h, lhs, "while")) {
								break header
							}
							continue
						}
						if (markup & 0x17) == 0x14 {
							q = (markup >> 8) & 255
							p = scan_find_special(h, lhs, h.end, q, false, true)
							if byte_in_range(h, p) == q {
								razor_cs(h, p)
								h.ptr = p + 1
								emit(h, TOKEN_STRING, p, h.ptr)
								markup = (markup & 0xffff00e8) | 1
							} else {
								razor_cs(h, markdown_after_line(h, p))
							}
							continue
						}
						ev: u32
						line_end: u32
						r: u32
						save_end: u32
						if top <= 1 && (u32(enter || line_markup) | markup) == 0 {
							if xline != 0 {
								r = TOKEN_COMMENT if xline == 1 else TOKEN_STRING
								if xline == 2 {
									p = razor_verbatim_end(h, lhs)
									q = 1
								} else {
									q = 2 if xline == 1 else 3
									p = tmpl_find_word(h, lhs, pack64("*/") if xline == 1 else 0x222222, q)
								}
								if p < h.end {
									p += q
									xline = 0
								} else {
									p = h.end
								}
								h.ptr = p
								emit(h, r, lhs, p)
								continue
							}
							line_end = markdown_line_end(h, lhs)
							save_end = h.end
							h.end = line_end
							p = lhs
							parens: u32 = 0
							ev = 0
							scan: for p < h.end {
								c = byte_at(h, p)
								q = byte_in_range(h, p + 1)
								switch c {
								case '\t', ' ':
									h.ptr = p
									scan_whitespace(h)
									p = h.ptr
									continue
								case '/':
									if q == '/' {
										p = h.end
										continue
									}
									if q == '*' {
										p = tmpl_find_word(h, p + 2, pack64("*/"), 2)
										xline = u32(p >= h.end)
										p += 2
										continue
									}
								case '"':
									stmt = false
									if q == '"' && byte_in_range(h, p + 2) == '"' {
										p = tmpl_find_word(h, p + 3, 0x222222, 3)
										if p >= h.end {
											xline = 3
										}
										p += 3
										continue
									}
									q = byte_at(h, p - 1)
									if p > lhs && (q == '@' || q == '$' && p - 1 > lhs && byte_at(h, p - 2) == '@') {
										p = razor_verbatim_end(h, p + 1)
										if p >= h.end {
											xline = 2
										}
										p += 1
										continue
									}
									// `r`: the open holes of an interpolated string
									if p > lhs && q == '$' {
										r = 0
										for {
											p = tmpl_find4(h, p + 1, '"', '\\', '{', '}')
											c = byte_in_range(h, p)
											if c == '\\' {
												p += 1
												continue
											}
											if c == '{' {
												if r != 0 || byte_in_range(h, p + 1) != '{' {
													r += 1
												} else {
													p += 1
												}
												continue
											}
											if c == '}' {
												r -= u32(r != 0)
												continue
											}
											if c == '"' && r != 0 {
												for {
													p = scan_find_special(h, p + 1, h.end, '"', true, false)
													if byte_in_range(h, p) == '\\' {
														p += 1
													} else {
														break
													}
												}
											} else {
												break
											}
										}
										p += 1
										continue
									}
									for {
										p = scan_find_special(h, p + 1, h.end, '"', true, false)
										if byte_in_range(h, p) == '\\' {
											p += 1
										} else {
											break
										}
									}
									p += 1
									continue
								case '\'':
									stmt = false
									q = p + (3 if q == '\\' else 2)
									p = q + 1 if byte_in_range(h, q) == '\'' else p + 1
									continue
								case '{':
									stack = razor_push(stack, 0)
									stmt = true
									p += 1
									continue
								case '}':
									if (stack & 3) == 1 {
										ev = 1
										break scan
									}
									stack = razor_pop(stack)
									stmt = true
									p += 1
									continue
								case ';', ':':
									stmt = parens == 0 && q != ':'
									p += 1
									continue
								case '(':
									parens += 1
								case ')':
									parens -= u32(parens != 0)
								case '<':
									if q == '/' {
										q = byte_in_range(h, p + 2)
									}
									if stmt && parens == 0 && (is_letter(q) || q == '_' || q >= 128) {
										ev = 2
										break scan
									}
								case '@':
									if q == '*' {
										ev = 4
										break scan
									}
									if q == ':' && stmt {
										ev = 3
										break scan
									}
								}
								stmt = false
								h.ptr = p + 1
								scan_ident_run(h, '_')
								p = h.ptr
							}
							h.end = save_end
							h.ptr = lhs
							if p > line_end {
								p = line_end
							}
							if ev == 0 {
								p = markdown_after_line(h, p)
							}
							razor_cs(h, p)
							if ev == 1 {
								await = 3
								break close_brace
							}
							if ev == 2 {
								enter = true
							}
							if ev == 3 {
								h.ptr = p + 2
								emit(h, TOKEN_KEYWORD_CONTROL, p, h.ptr)
								line_markup = true
							}
							if ev == 4 {
								tmpl_comment(h, 2, pack32("*@"), 2)
							}
							continue
						}
						save_end = h.end
						if lhs >= markup_end {
							markup_end = markdown_after_line(h, markdown_line_end(h, lhs))
						}
						line_end = markup_end
						skip := false
						for {
							if line_markup {
								h.end = line_end
							}
							r = tmpl_body(h, markup, 1 | (u32(skip) << 4)) if (markup & 7) == 5 else tmpl_markup(h, markup, (1 | (u32(top == 3 && !enter) << 1)) | ((u32(enter ||
								top == 2) << 3) | (u32(skip) << 4)))
							h.end = save_end
							markup = r & 0xffffff
							ev = r >> 24
							if line_markup && h.ptr >= line_end {
								tmpl_cut(h)
								line_markup = false
								markup = 0
							}
							if ev == 0 {
								continue next
							}
							if ev >= 3 {
								if ev == 3 {
									stack = razor_push(stack, 2)
								}
								if ev == 5 && !enter {
									stack = razor_pop(stack)
								}
								enter = false
								stmt = true
								continue next
							}
							if ev == 2 {
								continue next
							}
							lhs = h.ptr
							if byte_at(h, lhs) == '}' {
								p = lhs
								break close_brace
							}
							c = byte_in_range(h, lhs + 1)
							plain: {
								// an `@` after a letter or digit is part of an address
								if lhs > h.src_base && markdown_is_alnum(byte_at(h, lhs - 1)) {
									break plain
								}
								if c == '@' {
									// in a script or style body the second `@` starts the embedded code (`@@media`)
									if (markup & 7) == 5 {
										h.ptr = lhs + 1
										emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
										skip = true
										continue
									}
									h.ptr = lhs + 2
									emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
									continue next
								}
								if c == '*' {
									tmpl_comment(h, 2, pack32("*@"), 2)
									continue next
								}
								// before an attribute, `@name` is a Blazor directive attribute
								if (markup & 7) - 1 <= 1 {
									break plain
								}
								if c == '{' && markup == 0 {
									h.ptr = lhs + 1
									emit(h, TOKEN_KEYWORD_CONTROL, lhs, h.ptr)
									break
								}
								if c != '(' && !is_letter(c) && c != '_' && c < 128 {
									break plain
								}
								h.ptr = lhs + 1
								emit(h, TOKEN_KEYWORD_CONTROL, lhs, h.ptr)
								if c == '(' {
									p = razor_expr_end(h, h.ptr, false, 0)
									if h.razor_depth != 0 {
										p = markdown_after_line(h, p)
										await = h.razor_depth + 3
									}
								} else {
									scan_ident_run(h, '_')
									p = h.ptr
									h.ptr = lhs + 1
									r = keyword_group(h, &razor_words, h.ptr, p) if markup == 0 else 0
									if r == 1 {
										break
									}
									if r == 2 {
										if byte_in_range(h, lex_skip_space_at(h, p)) == '(' {
											break
										}
										razor_cs(h, markdown_line_end(h, p))
										continue next
									}
									if r != 0 {
										emit(h, TOKEN_KEYWORD, h.ptr, p)
										h.ptr = p
										if r == 5 {
											razor_cs(h, markdown_line_end(h, p))
											continue next
										}
										await = 1 if r == 3 else 2
										if r == 4 {
											q = lex_skip_space_at(h, p)
											emit_gap(h, p, q)
											h.ptr = q
											scan_ident_run(h, '_')
											emit(h, TOKEN_VARIABLE, q, h.ptr)
										}
										continue next
									}
									q = lex_skip_space_at(h, p)
									if p - h.ptr == 5 && match_at(h, h.ptr, "await") &&
										is_ident_start(byte_in_range(h, q)) {
										p = q
									} else {
										p = h.ptr
									}
									p = razor_implicit_end(h, p)
								}
								razor_cs(h, p)
								// an expression right after `=` is the attribute's whole value
								if (markup & 7) == 3 {
									markup = markup ~ 2
								}
								continue next
							}
							skip = true
						}
					}
					p = razor_expr_end(h, h.ptr, true, 0)
					razor_cs(h, p)
					q = 1
					if byte_in_range(h, p) == '{' {
						break open_brace
					}
					await = 1
					continue
				}
				// the `}` at `p` closes the innermost block
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
				stack = razor_pop(stack)
				continue
			}
			// the `{` at `p` opens a block of kind `q`
			h.ptr = p + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
			stack = razor_push(stack, q)
			stmt = true
			line_markup = false
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.razor,
			Razor_Carry{stack = stack, markup = markup, await = await, xline = xline, stmt = stmt, enter = enter, line_markup = line_markup})
		h.stream_depth = false
	}
}
