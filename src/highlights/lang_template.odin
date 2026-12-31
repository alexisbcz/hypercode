// Ported from pierre/packages/highlights/src/langs/template.wat (Apache-2.0)
#+private
package highlights

Template_State :: struct {
	// 1 only in `tmpl_markup_brace`, the build's copy of `tmpl_markup` for the brace
	// dialects, so Blade and Razor keep their code as it was.
	tmpl_brace: bool,
}

// Markup shared by Blade and Razor. Unlike `html_lex`, the whole markup state is
// one value the caller keeps, so a template construct can cut a tag anywhere
// and the tag resumes after it.
tmpl_find4 :: proc(h: ^Lexer, p, a, b, c, d: u32) -> u32 {
	p := p
	if p >= h.end {
		return h.end
	}
	for {
		w := load128(h, p)
		mask := bitmask(vec_or(vec_or(vec_eq(w, splat(a)), vec_eq(w, splat(b))),
			vec_or(vec_eq(w, splat(c)), vec_eq(w, splat(d)))))
		if mask != 0 {
			p += trailing_zeros(mask)
			break
		}
		p += 16
		if p >= h.end {
			break
		}
	}
	return p if p < h.end else h.end
}

// `word`: at most 8 bytes, source byte order.
tmpl_find_word :: proc(h: ^Lexer, p: u32, word: u64, n: u32) -> u32 {
	p := p
	mask := ~u64(0) >> (u64((8 - n) << 3) & 63)
	for {
		p = lex_find_byte(h, p, u32(word & 255))
		if p + n > h.end {
			break
		}
		if (load64(h, p) & mask) == word {
			break
		}
		p += 1
	}
	return p if p + n <= h.end else h.end
}

// One still open at a chunk end resumes as a fixed-delimiter stream mode.
tmpl_comment :: proc(h: ^Lexer, open, close, n: u32) {
	lhs := h.ptr
	p := tmpl_find_word(h, lhs + open, u64(close), n)
	h.ptr = p + n if p < h.end else h.end
	emit(h, TOKEN_COMMENT, lhs, h.ptr)
	if p >= h.end {
		stream_set_fixed32(h, close, n, TOKEN_COMMENT)
	}
}

// Drop the mode still open where a bounded range ended, as a whole-input scan
// stops it at the same bound.
tmpl_cut :: proc(h: ^Lexer) {
	h.stream_region_kind = 0
	stream_clear_embedded(h)
}

tmpl_is_void :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	n := rhs - lhs
	if n - 2 > 4 {
		return false
	}
	w := (load64(h, lhs) | 0x202020202020) & ((u64(1) << (u64(n << 3) & 63)) - 1)
	return w == pack64("br") || w == pack64("hr") || w == pack64("img") || w == pack64("col") || w == pack64("wbr") ||
		w == pack64("area") || w == pack64("base") || w == pack64("link") || w == pack64("meta") ||
			w == pack64("embed") ||
		w == pack64("input") || w == pack64("param") || w == pack64("track") || w == pack64("source")
}

// A script or style body (mode 5). Returns as `tmpl_markup` does; state 0 at the close tag.
tmpl_body :: proc(h: ^Lexer, state, dialect: u32) -> u32 {
	state := state
	razor := (dialect & 1) != 0
	at: u32 = '@'
	cut: u32 = '@' if razor else '{'
	skip := h.ptr if (dialect & 16) != 0 else NONE
	for h.ptr < h.end {
		lhs := h.ptr
		kind := (state >> 16) & 3
		q := embed_line_end(h, lhs)
		save_end := h.end
		h.end = q
		p := lhs
		c: u32
		for {
			p = tmpl_find4(h, p, '<', cut, at, '<')
			if p >= q {
				break
			}
			c = byte_in_range(h, p + 1)
			if byte_at(h, p) == '<' {
				if is_raw_text_close(h, p, kind) {
					break
				}
			} else if p != skip && (c == '{' ||
				c == '!' if byte_at(h, p) == '{' else (razor || kind == 1) && (is_ident_start(c) ||
					in_set(c, {'(', '*', '@', '{'})) && (p <= h.src_base || !is_ident_continue(byte_at(h, p - 1)))) {
				break
			}
			p += 1
		}
		h.end = save_end
		p = q if p > q else p
		c = (state >> 3) & 0x1fff
		if kind == 1 {
			embed_js_line(h, p, c == 0, false)
			c = 1
		} else {
			// 260: CSS at a statement start outside any block
			c = embed_css_line(h, p, c if c != 0 else 260)
		}
		state = (state & 0xffff0007) | ((c & 0x1fff) << 3)
		if p >= q {
			continue
		}
		if byte_at(h, p) == '<' {
			state = 0
			if kind == 1 {
				ecma_reset(h)
			}
			return 0
		}
		return state | 0x1000000
	}
	return state
}

// Returns the new state with the stop reason in bits 24-31: 0 the range end, 1
// a cut byte at `h.ptr`, 2 a quoted expression value at `h.ptr`, and with `dialect`
// bit 8 the end of a tag: 3 an opening start tag, 4 a void or self-closing
// one, 5 a close tag.
// State: bits 0-2 the mode (0 text, 1 before an attribute, 2 after a name, 3
// after `=`, 4 a quoted value with its quote in bits 8-15, 5 a script or
// style body); bit 3 a close tag; bit 4 an expression value; bit 5 a Blade
// component; bit 6 a void element; bits 16-17 the raw-text kind of a script
// or style tag. In a body, bits 3-15 hold 0 before its first piece, then 1
// for JavaScript or the packed CSS state (`embed_css_line`).
// `dialect`: bit 1 Razor, 2 a Razor section body, 4 no constructs (verbatim), 16
// the cut at `h.ptr` is plain markup. In `tmpl_markup_brace` (templ), a tag or
// value cuts at `{`, and text at `{` and the byte in `dialect` bits 8-15.
tmpl_markup :: proc(h: ^Lexer, state, dialect: u32) -> u32 {
	state := state
	razor := (dialect & 1) != 0
	at: u32 = '@'
	cut: u32 = '@' if razor else '{'
	cut2: u32 = '}' if (dialect & 2) != 0 else '@'
	// with no constructs, `<` stands in for the cut bytes
	if (dialect & 4) != 0 {
		at = '<'
		cut = '<'
		cut2 = '<'
	}
	if h.tmpl_brace {
		at = '{'
		cut = '{'
		cut2 = dialect >> 8
	}
	skip := h.ptr if (dialect & 16) != 0 else NONE
	for h.ptr < h.end {
		lhs := h.ptr
		mode := state & 7
		c: u32
		p: u32
		q: u32
		if mode == 0 {
			p = tmpl_find4(h, lhs, '<', '&', cut, cut2)
			if p == skip {
				p = tmpl_find4(h, p + 1, '<', '&', cut, cut2)
			}
			emit(h, TOKEN_NONE, lhs, p)
			h.ptr = p
			if p >= h.end {
				break
			}
			c = byte_at(h, p)
			if c == '&' {
				if !html_entity(h) {
					h.ptr = p + 1
					emit(h, TOKEN_NONE, p, h.ptr)
				}
				continue
			}
			if c != '<' {
				return state | 0x1000000
			}
			c = byte_in_range(h, p + 1)
			if c == '!' {
				if p + 4 <= h.end && match_at(h, p, "<!--") {
					html_comment(h, p)
				} else {
					html_decl(h, p, false, TOKEN_TAG_DOCTYPE)
				}
				continue
			}
			if c == '?' {
				if (dialect & 5) == 0 && php_is_open(h, p) {
					return state | 0x1000000
				}
				html_decl(h, p, true, TOKEN_COMMENT)
				continue
			}
			q = p + 1
			if c == '/' {
				q += 1
				c = byte_in_range(h, q)
			}
			if is_letter(c) || c == '_' || c >= 128 {
				emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p, q)
				h.ptr = html_name_end(h, q)
				emit(h, TOKEN_TAG, q, h.ptr)
				if q - p == 2 {
					state = 9
				} else {
					state = (1 | (raw_text_kind(h, q, h.ptr) << 16)) | (u32(tmpl_is_void(h, q, h.ptr)) << 6 if razor else u32((dialect & 5) == 0 &&
						h.ptr - q >= 2 && match_at(h, q, "x-")) << 5)
				}
				continue
			}
			h.ptr = p + 1
			emit(h, TOKEN_NONE, p, h.ptr)
			continue
		}
		c = byte_at(h, lhs)
		kind: u32
		if mode == 4 {
			q = (state >> 8) & 255
			// with no constructs, the quote stands in for the cut bytes
			kind = q if (dialect & 4) != 0 else cut
			c = q if (dialect & 4) != 0 else at
			p = scan_find3(h, lhs, q, kind, c)
			if p == skip {
				p = scan_find3(h, p + 1, q, kind, c)
			}
			if p < h.end && byte_at(h, p) == q {
				p += 1
				state = (state & 0xffff00e8) | 1
			}
			emit(h, TOKEN_STRING, lhs, p)
			h.ptr = p
			if (state & 7) != 4 || p >= h.end {
				continue
			}
			return state | 0x1000000
		}
		if is_space(c) {
			scan_whitespace(h)
			emit_gap(h, lhs, h.ptr)
			continue
		}
		p = lhs + 1
		if c == '>' || c == '/' && byte_in_range(h, p) == '>' {
			p += u32(c == '/')
			h.ptr = p
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, p)
			kind = 5 if (state & 8) != 0 else (4 if c == '/' || (state & 64) != 0 else 3)
			c = state >> 16
			state = 0
			if kind != 5 && c != 0 {
				if h.tmpl_brace || (dialect & 4) != 0 {
					html_raw_text(h, c)
				} else {
					state = 5 | (c << 16)
					if (dialect & 8) == 0 {
						break
					}
				}
			}
			if (dialect & 8) == 0 {
				continue
			}
			return state | (kind << 24)
		}
		// a stray `<` ends the tag; the text mode reads it again
		if c == '<' {
			state = 0
			continue
		}
		if lhs != skip && (c == cut || c == at) {
			return state | 0x1000000
		}
		if c == '"' || c == '\'' {
			h.ptr = p
			emit(h, TOKEN_STRING, lhs, p)
			if mode != 3 {
				state &= ~u32(16)
			}
			state = (state & 0xffff00f8) | (4 | (c << 8))
			if (state & 16) == 0 {
				continue
			}
			return state | 0x2000000
		}
		if mode == 3 {
			h.ptr = html_value_end(h, lhs)
			emit(h, TOKEN_STRING, lhs, h.ptr)
			state = (state & ~u32(23)) | 1
			continue
		}
		if c == '=' {
			h.ptr = p
			emit(h, TOKEN_PUNCTUATION_DELIMITER_HTML, lhs, p)
			state = (state & ~u32(7)) | 3
			continue
		}
		if c == '/' {
			h.ptr = p
			emit(h, TOKEN_NONE, lhs, p)
			continue
		}
		// Razor's `@name` and a Blade component's `:name` (not `::name`) take an
		// expression value
		h.ptr = html_name_end(h, lhs)
		emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
		state = ((state & ~u32(23)) | 2) | ((u32(c == '@') if razor else u32((state & 32) != 0 && c == ':' &&
			byte_in_range(h, p) != ':')) << 4)
	}
	return state
}

tmpl_markup_brace :: proc(h: ^Lexer, state, dialect: u32) -> u32 {
	saved_tmpl_brace := h.tmpl_brace
	h.tmpl_brace = true
	defer h.tmpl_brace = saved_tmpl_brace
	return tmpl_markup(h, state, dialect)
}
