// Ported from pierre/packages/highlights/src/langs/blade.wat (Apache-2.0)
#+private
package highlights

// An `@end...` name takes the class of the name it closes, so those stay out.
blade_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if elseif else unless isset empty switch case break default for foreach forelse while " +
		"continue auth guest can cannot env production error once"},
	{TOKEN_KEYWORD_IMPORT, "extends include includeif includewhen each"},
	{TOKEN_KEYWORD,
		"section yield show stop append parent hassection push pushonce prepend stack component " +
		"slot props aware csrf method inject lang json js dd dump class style checked selected " +
		"disabled readonly required vite livewire livewirestyles livewirescripts use"},
	{TOKEN_KEYWORD + 256, "php"},
	{TOKEN_KEYWORD + 512, "verbatim"},
}}

@(init, private = "file")
blade_words_init :: proc "contextless" () {
	keyword_table_init(&blade_words)
}

// Token, plus 256 for `@php` and 512 for `@verbatim`, or -1 when unknown.
blade_directive :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	hl := keyword_value(h, &blade_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
	if i32(hl) < 0 && n > 3 && match_at(h, LOWER_SCRATCH, "end") {
		hl = keyword_value(h, &blade_words, LOWER_SCRATCH + 3, LOWER_SCRATCH + n)
		if i32(hl) >= 0 {
			hl &= 255
		}
	}
	return hl
}

blade_verbatim_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		p = tmpl_find_word(h, p, pack64("@endverb"), 8)
		if p >= h.end {
			break
		}
		if p + 12 <= h.end && match_at(h, p + 8, "atim") {
			break
		}
		p += 1
	}
	return p if p < h.end else h.end
}

// Saved when a chunk ends and loaded when the next one starts.
Blade_Carry :: struct #packed {
	markup, php, php_mode: u32,
	verbatim: bool,
}

// Saved when the main loop stops inside a long line.
Blade_Locals :: struct #packed {
	markup, php, php_mode: u32,
	verbatim, resumed, stream_root: bool,
}

// `markup`: the `tmpl_markup` state. `php`: the open PHP region, kind in bits 0-3
// (1 `{{`, 2 `{!!`, 3 directive arguments, 4 `@php`, 5 an attribute value, 6
// `<?php`), a quote in bits 8-15, argument depth from bit 16. As in Blade's
// compiler, a region ends at the first `}}`, `!!}`, `@endphp`, quote, or `?>`,
// or at the `)` that balances the arguments. `php_mode`: a PHP comment or string
// mode open at a chunk end, resumed only within the region's bound.
hl_blade :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BLADE)
	markup, php, php_mode: u32
	verbatim, resumed: bool
	save_end: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Blade_Locals)^
		markup = saved.markup
		php = saved.php
		php_mode = saved.php_mode
		verbatim = saved.verbatim
		resumed = saved.resumed
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.blade
			markup = saved.markup
			php = saved.php
			php_mode = saved.php_mode
			verbatim = saved.verbatim
		}
		resumed = false
		if h.stream_region_kind != 0 {
			save_end = h.end
			if verbatim {
				h.end = blade_verbatim_end(h, h.ptr)
			}
			resumed = stream_resume_any_region(h)
			if resumed && h.end < save_end {
				tmpl_cut(h)
				resumed = false
			}
			h.end = save_end
		}
	}
	done: {
		if resumed {
			break done
		}
		next: for {
			if live_root && h.ptr >= h.live_limit {
				live_locals(h, Blade_Locals)^ = {markup = markup, php = php, php_mode = php_mode, verbatim = verbatim,
					resumed = resumed, stream_root = stream_root}
				h.live_suspended = true
				return
			}
			if h.ptr >= h.end {
				break
			}
			lhs := h.ptr
			c: u32
			hl: u32
			n: u32
			p: u32
			q: u32
			if php != 0 {
				kind := php & 15
				hl = TOKEN_PUNCTUATION_BRACKET
				n = 1
				word: u64 = 0
				if kind == 3 {
					q = (php >> 8) & 255
					depth := php >> 16
					p = lhs
					for {
						if q != 0 {
							p = scan_find_special(h, p, h.end, q, true, false)
							if p >= h.end {
								break
							}
							if byte_at(h, p) == q {
								q = 0
							} else {
								p += 1
							}
							p += 1
							continue
						}
						p = tmpl_find4(h, p, '(', ')', '"', 39)
						if p >= h.end {
							break
						}
						c = byte_at(h, p)
						if c == ')' {
							if depth == 0 {
								break
							}
							depth -= 1
						} else if c == '(' {
							depth += 1
						} else {
							q = c
						}
						p += 1
					}
					if p > h.end {
						p = h.end
					}
					php = 3 | ((q << 8) | (depth << 16))
				} else {
					switch kind {
					case 1:
						word = pack64("}}")
						n = 2
						hl = TOKEN_PUNCTUATION_SPECIAL
					case 2:
						word = pack64("!!}")
						n = 3
						hl = TOKEN_PUNCTUATION_SPECIAL
					case 4:
						word = pack64("@endphp")
						n = 7
						hl = TOKEN_KEYWORD
					case 5:
						word = u64(php >> 8)
						hl = TOKEN_STRING
					case 6:
						word = pack64("?>")
						n = 2
						hl = TOKEN_PREPROC
					}
					p = tmpl_find_word(h, lhs, word, n)
				}
				save_end = h.end
				h.end = p
				if php_mode != 0 {
					h.stream_mode = php_mode
					php_mode = 0
					if h.stream_mode == 14 {
						php_heredoc_resume(h)
					} else if h.stream_mode == 15 {
						if php_single_body(h, h.ptr) {
							h.stream_mode = 0
						}
					} else {
						stream_resume_common(h)
					}
				}
				for {
					php_code(h, true)
					if h.ptr >= h.end {
						break
					}
					// `?>` only ends a `<?php` block; the code after it starts afresh in streams too
					q = h.ptr
					h.ptr = q + 2
					emit(h, TOKEN_OPERATOR, q, h.ptr)
					h.php_stream_decl = 0
					h.php_stream_member = 0
				}
				h.end = save_end
				if p < h.end {
					h.stream_mode = 0
					h.php_stream_decl = 0
					h.php_stream_member = 0
					h.ptr = p + n
					emit(h, hl, p, h.ptr)
					if kind == 5 {
						markup = (markup & 0xffff00e8) | 1
					}
					php = 0
				} else {
					// WARNING: the shared resume would run PHP's mode past the closer, so the
					// region keeps it until its bound is known
					if h.streaming && h.ptr == h.eof {
						php_mode = h.stream_mode
						h.stream_mode = 0
					}
				}
				continue
			}
			save_end = h.end
			if verbatim {
				h.end = blade_verbatim_end(h, lhs)
				if php_mode != 0 {
					h.stream_mode = php_mode
					php_mode = 0
					stream_resume_common(h)
				}
			}
			skip := false
			for {
				r := tmpl_body(h, markup, u32(skip) << 4) if (markup & 7) == 5 else tmpl_markup(h, markup, (u32(verbatim) << 2) |
					(u32(skip) << 4))
				h.end = save_end
				markup = r & 0xffffff
				r = r >> 24
				if verbatim {
					if h.ptr < h.end {
						tmpl_cut(h)
						lhs = h.ptr
						h.ptr = lhs + 12
						emit(h, TOKEN_KEYWORD, lhs, h.ptr)
						verbatim = false
						markup = 0
					} else {
						// WARNING: the shared resume would run a comment past `@endverbatim`; the block
						// resumes it within its bound
						if h.streaming && h.ptr == h.eof && h.stream_region_kind == 0 {
							php_mode = h.stream_mode
							h.stream_mode = 0
						}
					}
					continue next
				}
				if r == 0 {
					continue next
				}
				lhs = h.ptr
				plain: {
					construct: {
						if r == 2 {
							php = 5 | (markup & 0xff00)
							break construct
						}
						c = byte_at(h, lhs)
						q = byte_in_range(h, lhs + 1)
						if c == '<' {
							h.ptr = lhs + (3 if byte_at(h, lhs + 2) == '=' else 5)
							emit(h, TOKEN_PREPROC, lhs, h.ptr)
							php = 6
							break construct
						}
						p = byte_in_range(h, lhs + 2)
						if c == '{' {
							if q == '!' {
								if p != '!' {
									break plain
								}
								php = 2
								n = 3
							} else {
								if q != '{' {
									break plain
								}
								if p == '-' && byte_in_range(h, lhs + 3) == '-' {
									tmpl_comment(h, 4, pack32("--}}"), 4)
									break construct
								}
								php = 1
								n = 2
							}
							h.ptr = lhs + n
							emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
							break construct
						}
						if q == '@' || q == '{' && p == '{' {
							h.ptr = lhs + (3 if q == '{' else 2)
							emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
							break construct
						}
						// `@name` only after a byte that cannot end a word (not an email)
						if !is_letter(q) && q != '_' {
							break plain
						}
						if lhs > h.src_base && is_ident_continue(byte_at(h, lhs - 1)) {
							break plain
						}
						h.ptr = lhs + 1
						scan_ident_run(h, '_')
						q = h.ptr
						hl = blade_directive(h, lhs + 1, q)
						// an unknown name is a custom directive only with arguments
						p = lex_skip_space_at(h, q)
						c = u32(byte_in_range(h, p) == '(')
						if i32(hl) < 0 {
							h.ptr = lhs
							if c == 0 {
								break plain
							}
							hl = TOKEN_FUNCTION
						}
						emit(h, hl & 255, lhs, q)
						h.ptr = q
						if c != 0 {
							emit_gap(h, q, p)
							h.ptr = p + 1
							emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
							php = 3
							break construct
						}
						if (hl >> 8) == 1 {
							php = 4
						}
						verbatim = (hl >> 8) == 2
					}
					// a construct right after `=` is the attribute's whole value
					if (markup & 7) == 3 {
						markup = markup ~ 2
					}
					if php != 0 {
						h.php_stream_decl = 0
						h.php_stream_member = 0
					}
					continue next
				}
				skip = true
			}
			break
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.blade,
			Blade_Carry{markup = markup, php = php, php_mode = php_mode, verbatim = verbatim})
		h.stream_depth = false
	}
}
