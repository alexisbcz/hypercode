// Ported from pierre/packages/highlights/src/langs/haml.wat (Apache-2.0)
#+private
package highlights

// Haml and Pug share these indented blocks. A body kind is 1 JavaScript, 2-5
// CSS dialects (2 + the css.wat dialect), 6 Ruby, 7 CoffeeScript. A body cut by
// a chunk end is stream region 28 with `indent | kind << 16` in `h.stream_c`.
indent_line_end :: proc(h: ^Lexer, p: u32) -> u32 {
	return scan_find_special(h, p, h.end, '\n', false, true)
}

indent_after_break :: proc(h: ^Lexer, p: u32) -> u32 {
	if p >= h.end {
		return p
	}
	if byte_at(h, p) == '\r' && byte_in_range(h, p + 1) == '\n' {
		return p + 2
	}
	return p + 1
}

// The first line at or after `p` that is not blank and is indented `indent`
// bytes or less, or `h.end`.
indent_block_end :: proc(h: ^Lexer, p, indent: u32) -> u32 {
	p := p
	for p < h.end {
		q := lex_skip_space_at(h, p)
		c := byte_in_range(h, q)
		if q - p <= indent && q < h.end && !in_set(c, {'\n', '\r'}) {
			break
		}
		p = indent_after_break(h, indent_line_end(h, q))
	}
	return p
}

indent_filter_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := rhs - lhs
	if n - 2 > 11 {
		return 0
	}
	// the wide loads stay inside the input slack; the mask drops bytes past `rhs`
	w := load64(h, lhs) & (~u64(0) if n >= 8 else (u64(1) << (u64(n << 3) & 63)) - 1)
	if w == pack64("js") || w == pack64("script") || n == 10 && w == pack64("javascri") {
		return 1
	}
	if w == pack64("css") || w == pack64("style") {
		return 2
	}
	if w == pack64("less") {
		return 3
	}
	if w == pack64("scss") {
		return 4
	}
	if w == pack64("sass") {
		return 5
	}
	if w == pack64("ruby") {
		return 6
	}
	if w == pack64("coffee") || n == 12 && w == pack64("coffeesc") || n == 13 && w == pack64("coffee-s") {
		return 7
	}
	return 0
}

// Returns 1 when the body runs to the chunk end and saved region 28.
indent_body :: proc(h: ^Lexer, kind, indent: u32, resume: bool) -> bool {
	to := indent_block_end(h, h.ptr, indent)
	open := h.streaming && to == h.eof
	root := h.streaming && (open || resume)
	save := h.end
	save_depth := h.stream_depth
	save_reset := h.stream_reset
	h.end = to
	if root {
		h.stream_depth = false
		h.stream_reset = !resume
	}
	body: {
		// a resumed body first finishes the comment or string its lexer left
		if resume && kind != 1 {
			if stream_resume_common(h) {
				break body
			}
		}
		if kind == 1 {
			if root {
				hl_js_stream(h, !resume)
			} else {
				hl_js(h)
			}
			break body
		}
		if kind == 6 {
			hl_ruby(h)
			break body
		}
		if kind == 7 {
			hl_coffee(h)
			break body
		}
		h.css_dialect = kind - 2
		hl_css_impl(h, 0)
	}
	h.end = save
	h.stream_depth = save_depth
	h.stream_reset = save_reset
	h.ptr = to
	if kind == 1 && !open {
		ecma_reset(h)
	}
	if open {
		stream_set_region(h, 28)
		h.stream_c = indent | (kind << 16)
	}
	return open
}

indent_stream_resume :: proc(h: ^Lexer) -> bool {
	if indent_body(h, h.stream_c >> 16, h.stream_c & 0xffff, true) {
		return true
	}
	h.stream_region_kind = 0
	h.stream_mode = 0
	h.stream_c = 0
	stream_clear_checkpoints(h)
	return h.ptr >= h.end
}

haml_ruby :: proc(h: ^Lexer, stop: u32) {
	save := h.end
	h.end = stop
	hl_ruby(h)
	h.end = save
	h.ptr = stop
}

// Returns the depth still open at `stop`.
haml_match :: proc(h: ^Lexer, depth, open, stop: u32) -> u32 {
	depth := depth
	// `)` follows `(`; `]` and `}` sit two after `[` and `{`
	close := open + u32(open != '(') + 1
	for h.ptr < stop {
		c := byte_at(h, h.ptr)
		h.ptr += 1
		if c == open {
			depth += 1
		}
		if c == close {
			depth -= 1
			if depth == 0 {
				break
			}
		}
		if c == '"' || c == '\'' {
			for h.ptr < stop {
				b := byte_at(h, h.ptr)
				h.ptr += 1
				if b == c {
					break
				}
				if b == '\\' {
					h.ptr = stop if h.ptr >= stop else h.ptr + 1
				}
			}
		}
	}
	return depth
}

haml_text :: proc(h: ^Lexer, stop: u32) {
	save := h.end
	h.end = stop
	lhs := h.ptr
	p := h.ptr
	for {
		p = lex_find_byte(h, p, '#')
		if p >= stop {
			break
		}
		p += 1
		if byte_in_range(h, p) != '{' {
			continue
		}
		if p > lhs + 1 && byte_at(h, p - 2) == '\\' {
			continue
		}
		emit(h, TOKEN_NONE, h.ptr, p - 1)
		h.ptr = p + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, p - 1, h.ptr)
		p = h.ptr
		if haml_match(h, 1, '{', stop) == 0 {
			lhs = h.ptr
			h.ptr = p
			haml_ruby(h, lhs - 1)
			emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, lhs)
			h.ptr = lhs
			p = lhs
			continue
		}
		h.ptr = p
		haml_ruby(h, stop)
		p = stop
		break
	}
	emit(h, TOKEN_NONE, h.ptr, stop)
	h.end = save
	h.ptr = stop
}

// Returns 1 when the last visible byte is a `,`, which continues the code.
haml_ruby_line :: proc(h: ^Lexer, stop: u32) -> bool {
	haml_ruby(h, stop)
	return lex_line_byte_before(h, stop) == ','
}

// Returns 0 after the `)`, -1 when the list runs past `stop`.
haml_paren :: proc(h: ^Lexer, stop: u32) -> u32 {
	for {
		lhs := h.ptr
		h.ptr = lex_skip_space_at(h, h.ptr)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= stop {
			return NONE
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		h.ptr = lhs + 1
		if c == ')' {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			return 0
		}
		if c == '=' {
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		if c == '"' || c == '\'' {
			// an escaped line break must not carry the string past `stop`
			h.ptr = lhs
			lhs = h.end
			h.end = stop
			lex_string(h, c, false, TOKEN_STRING)
			h.end = lhs
			continue
		}
		for {
			c = byte_in_range(h, h.ptr)
			if h.ptr >= stop {
				break
			}
			if in_set(c, {'\t', ' ', ')', '='}) {
				break
			}
			h.ptr += 1
		}
		if lex_line_byte_before(h, lhs) == '=' {
			c = h.ptr
			h.ptr = lhs
			haml_ruby(h, c)
		} else {
			h.ptr = utf8_span_end(h, h.ptr, stop)
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
		}
	}
}

// Returns the depth of a `{` hash open at `stop`, -1 for an open `(` list, or
// 1 << 30 when Ruby content ends with a `,`.
haml_tag :: proc(h: ^Lexer, stop: u32) -> u32 {
	for h.ptr < stop {
		lhs := h.ptr
		c := byte_at(h, lhs)
		hl := TOKEN_TAG
		if c == '.' {
			hl = TOKEN_SELECTOR_CLASS
		}
		if c == '#' && byte_in_range(h, lhs + 1) != '{' {
			hl = TOKEN_SELECTOR_ID
		}
		if hl != TOKEN_TAG || c == '%' {
			h.ptr = lhs + 1
			for {
				c = byte_in_range(h, h.ptr)
				if h.ptr >= stop {
					break
				}
				if (!is_ident_continue(c) || c == '$') && c != '-' && (c != ':' || hl != TOKEN_TAG) {
					break
				}
				h.ptr += 1
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if c == '{' || c == '[' {
			depth := haml_match(h, 0, c, stop)
			c = h.ptr
			h.ptr = lhs
			haml_ruby(h, c)
			if depth != 0 {
				return depth
			}
			continue
		}
		if c == '(' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if haml_paren(h, stop) == 0 {
				continue
			}
			return NONE
		}
		if c != '/' && (c | 2) != '>' {
			break
		}
		h.ptr = lhs + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
	}
	return haml_content(h, stop)
}

// Returns 1 << 30 when the Ruby ends with a `,`.
haml_content :: proc(h: ^Lexer, stop: u32) -> u32 {
	lhs := h.ptr
	c := byte_in_range(h, lhs)
	if c == '!' || c == '&' {
		if byte_in_range(h, lhs + 1) == '=' {
			h.ptr = lhs + 1
		}
	}
	c = byte_in_range(h, h.ptr)
	if c == '=' || c == '~' {
		h.ptr += 1
		if byte_in_range(h, h.ptr) == '=' {
			h.ptr += 1
		}
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		return u32(haml_ruby_line(h, stop)) << 30
	}
	h.ptr = lhs
	haml_text(h, stop)
	return 0
}

// Saved when a chunk ends and loaded when the next one starts.
Haml_Carry :: struct #packed {
	block, tag, cont: u32,
}

// Saved when the main loop stops inside a long line.
Haml_Locals :: struct #packed {
	block, tag, cont: u32,
	stream_root: bool,
}

// `block`: an indented comment or text block, 128 | its token | the head line's
// indentation << 8. `tag`: an open `{` hash depth or `(` list (-1). `cont`: 1
// after Ruby that ends with `,`. All are 0 while a filter body is open.
hl_haml :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HAML)
	block, tag, cont: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Haml_Locals)^
		block = saved.block
		tag = saved.tag
		cont = saved.cont
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.haml
			block = saved.block
			tag = saved.tag
			cont = saved.cont
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Haml_Locals)^ = {block = block, tag = tag, cont = cont, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		h.ptr = lex_skip_space_at(h, lhs)
		emit_gap(h, lhs, h.ptr)
		indent := h.ptr - lhs
		lhs = h.ptr
		line_end := indent_line_end(h, lhs)
		kind: u32 = 0
		rest: {
			if lhs == line_end {
				break rest
			}
			if block != 0 {
				if indent > (block >> 8) {
					h.ptr = line_end
					emit(h, block & 127, lhs, line_end)
					break rest
				}
				block = 0
			}
			if cont != 0 {
				cont = u32(haml_ruby_line(h, line_end))
				break rest
			}
			p: u32
			if tag != 0 {
				if i32(tag) > 0 {
					tag = haml_match(h, tag, '{', line_end)
					p = h.ptr
					h.ptr = lhs
					haml_ruby(h, p)
				} else {
					tag = haml_paren(h, line_end)
				}
				if tag != 0 {
					break rest
				}
				tag = haml_tag(h, line_end)
				cont = u32(tag == 0x40000000)
				tag = 0 if cont != 0 else tag
				break rest
			}
			c := byte_at(h, lhs)
			p = byte_in_range(h, lhs + 1)
			if c == '!' && p == '!' && byte_in_range(h, lhs + 2) == '!' {
				h.ptr = line_end
				emit(h, TOKEN_TAG_DOCTYPE, lhs, line_end)
				break rest
			}
			if c == '/' || c == '-' && p == '#' {
				h.ptr = line_end
				emit(h, TOKEN_COMMENT, lhs, line_end)
				block = (0x80 | TOKEN_COMMENT) | (indent << 8)
				break rest
			}
			if c == '-' {
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				cont = u32(haml_ruby_line(h, line_end))
				break rest
			}
			if c == ':' && is_ident_start(p) {
				h.ptr = lhs + 1
				lex_scan_ident(h)
				kind = 0x80 | indent_filter_kind(h, lhs + 1, h.ptr)
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				emit(h, TOKEN_NONE, h.ptr, line_end)
				h.ptr = line_end
				break rest
			}
			if c == '\\' {
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				haml_text(h, line_end)
				break rest
			}
			if c == '%' || (c == '.' || c == '#') && (is_ident_continue(p) || p == '-') {
				tag = haml_tag(h, line_end)
				cont = u32(tag == 0x40000000)
				tag = 0 if cont != 0 else tag
				break rest
			}
			cont = haml_content(h, line_end) >> 30
		}
		emit(h, TOKEN_NONE, h.ptr, line_end)
		h.ptr = indent_after_break(h, line_end)
		emit_gap(h, line_end, h.ptr)
		if kind != 0 {
			kind &= 127
			if kind != 0 {
				indent_body(h, kind, indent, false)
			} else {
				block = 0x80 | (indent << 8)
			}
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.haml, Haml_Carry{block = block, tag = tag, cont = cont})
		h.stream_depth = false
	}
}
