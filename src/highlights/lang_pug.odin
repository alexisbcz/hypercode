// Ported from pierre/packages/highlights/src/langs/pug.wat (Apache-2.0)
#+private
package highlights

Pug_State :: struct {
	// WARNING: nested `#[tag]` and `tag: tag` depth. Past 8 the rest stays text, so
	// input cannot exhaust the call stack. Every caller restores it.
	pug_nest: u32,
	// The brackets `pug_value_end` leaves open at `stop`: a value that goes on.
	pug_depth: u32,
}

// Token in the low byte. Bit 8: `mixin`. Bit 9: `each`/`for`, names before
// `in`. Bit 10: the rest of the line is a path or block name. Others take a JS
// expression.
pug_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_IMPORT + 1024, "include extends"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "block append prepend"},
	{TOKEN_KEYWORD_DECLARATION + 256, "mixin"},
	{TOKEN_KEYWORD_CONTROL + 512, "each for"},
	{TOKEN_KEYWORD_CONTROL, "if case else when while yield unless default"},
	{TOKEN_TAG_DOCTYPE, "doctype"},
}}

@(init, private = "file")
pug_words_init :: proc "contextless" () {
	keyword_table_init(&pug_words)
}

pug_js :: proc(h: ^Lexer, stop: u32) {
	save := h.end
	h.end = stop
	hl_js(h)
	ecma_reset(h)
	h.end = save
	h.ptr = stop
}

// A `,` or `)` outside brackets and quotes, or a blank no operator joins.
// `depth`: the brackets still open from the line before.
pug_value_end :: proc(h: ^Lexer, p, stop, depth: u32) -> u32 {
	p := p
	depth := depth
	for p < stop {
		c := byte_at(h, p)
		q: u32
		if in_set(c, {'"', '\'', '`'}) {
			for {
				p += 1
				if p < stop {
					q = byte_at(h, p)
					if q == '\\' {
						p += 1
					}
					if q != c {
						continue
					}
				}
				break
			}
			p += 1
			continue
		}
		if in_set(c, {'(', '[', '{'}) {
			depth += 1
		}
		if in_set(c, {')', ']', '}'}) {
			if depth == 0 {
				break
			}
			depth -= 1
		}
		if depth == 0 {
			if c == ',' {
				break
			}
			if is_blank(c) {
				q = lex_skip_space_at(h, p)
				c = byte_in_range(h, q)
				if q >= stop {
					break
				}
				if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					c = byte_at(h, p - 1)
					if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
						break
					}
				}
				p = q
				continue
			}
		}
		p += 1
	}
	h.pug_depth = depth
	return stop if p > stop else p
}

// Returns 0 after the `)`, -1 when the list runs past `stop`.
pug_attrs :: proc(h: ^Lexer, stop: u32) -> u32 {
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
		if c == ',' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if c == '=' || c == '!' && byte_in_range(h, h.ptr) == '=' {
			h.ptr += u32(c == '!')
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			lhs = h.ptr
			h.ptr = lex_skip_space_at(h, h.ptr)
			emit_gap(h, lhs, h.ptr)
			pug_js(h, pug_value_end(h, h.ptr, stop, 0))
			if h.pug_depth != 0 {
				return NONE
			}
			continue
		}
		for h.ptr < stop {
			c = byte_at(h, h.ptr)
			if in_set(c,
				{'\x00', '\t', '\n', '', '', '\r', ' ', '"', '\'', '(', ')', ',', ';', '[', ']', '`', '{', '}'}) {
				break
			}
			if c == '=' {
				break
			}
			if c == '!' && byte_in_range(h, h.ptr + 1) == '=' {
				break
			}
			h.ptr += 1
		}
		h.ptr = utf8_span_end(h, h.ptr, stop)
		emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
	}
}

pug_text :: proc(h: ^Lexer, stop: u32) {
	save := h.end
	h.end = stop
	seg := h.ptr
	p := h.ptr
	for {
		p = lex_find_either(h, p, '#', '!')
		if p >= stop {
			break
		}
		c := byte_in_range(h, p + 1)
		if c != '{' && (c != '[' || byte_at(h, p) != '#' || h.pug_nest >= 8) || p > seg && byte_at(h, p - 1) == '\\' {
			p += 1
			continue
		}
		emit(h, TOKEN_NONE, seg, p)
		h.ptr = p + 2
		emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
		p = h.ptr
		close := haml_match(h, 1, c, stop)
		close = stop if close != 0 else h.ptr - 1
		h.ptr = p
		if c == '{' {
			pug_js(h, close)
		} else {
			h.pug_nest += 1
			pug_tag(h, close)
			h.pug_nest -= 1
			emit(h, TOKEN_NONE, h.ptr, close)
		}
		h.ptr = close
		if close < stop {
			h.ptr = close + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, close, h.ptr)
		}
		seg = h.ptr
		p = h.ptr
	}
	emit(h, TOKEN_NONE, seg, stop)
	h.end = save
	h.ptr = stop
}

// A `script` or `style` name gives its dotted block a language.
pug_tag :: proc(h: ^Lexer, stop: u32) -> u32 {
	c: u32
	lhs := h.ptr
	for h.ptr < stop {
		c = byte_at(h, h.ptr)
		if (!is_ident_continue(c) || c == '$') && c != '-' && (c != ':' ||
			!is_ident_start(byte_in_range(h, h.ptr + 1))) {
			break
		}
		h.ptr += 1
	}
	emit(h, TOKEN_TAG, lhs, h.ptr)
	c = indent_filter_kind(h, lhs, h.ptr)
	return pug_tail(h, stop, c if c <= 2 else 0)
}

// Returns 0x200 | `kind` when the attributes run past `stop`, 0x100 | `kind` for
// a dotted block, else 0.
pug_tail :: proc(h: ^Lexer, stop, kind: u32) -> u32 {
	c, lhs: u32
	for h.ptr < stop {
		lhs = h.ptr
		c = byte_at(h, lhs)
		hl := TOKEN_SELECTOR_CLASS if c == '.' else TOKEN_SELECTOR_ID
		if (c == '.' || c == '#') && (is_ident_start(byte_in_range(h, lhs + 1)) || byte_in_range(h, lhs + 1) == '-') {
			h.ptr = lhs + 1
			for {
				c = byte_in_range(h, h.ptr)
				if h.ptr >= stop {
					break
				}
				if (!is_ident_continue(c) || c == '$') && c != '-' {
					break
				}
				h.ptr += 1
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if c == '(' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if pug_attrs(h, stop) == 0 {
				continue
			}
			return 0x200 | kind
		}
		if c == '&' && lhs + 11 <= stop && match_at(h, lhs + 1, "attributes") {
			h.ptr = lhs + 11
			emit(h, TOKEN_KEYWORD, lhs, h.ptr)
			if byte_in_range(h, h.ptr) == '(' {
				lhs = h.ptr
				haml_match(h, 0, '(', stop)
				c = h.ptr
				h.ptr = lhs
				pug_js(h, c)
			}
			continue
		}
		break
	}
	lhs = h.ptr
	c = byte_in_range(h, lhs)
	if c == '.' && lex_skip_space_at(h, lhs + 1) >= stop {
		h.ptr = lhs + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		return 0x100 | kind
	}
	if c == ':' && byte_in_range(h, lhs + 1) == ' ' && h.pug_nest < 8 {
		h.ptr = lhs + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		lhs = h.ptr
		h.ptr = lex_skip_space_at(h, h.ptr)
		emit_gap(h, lhs, h.ptr)
		h.pug_nest += 1
		c = pug_line(h, stop)
		h.pug_nest -= 1
		return c
	}
	if c == '=' || c == '/' || c == '!' && byte_in_range(h, lhs + 1) == '=' {
		h.ptr = lhs + u32(c == '!') + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		pug_js(h, stop)
		return 0
	}
	pug_text(h, stop)
	return 0
}

// Returns what `pug_tail` returns, 0x400 | the language of a filter or code
// block, or 0x800 for a comment.
pug_line :: proc(h: ^Lexer, stop: u32) -> u32 {
	p, v: u32
	lhs := h.ptr
	c := byte_in_range(h, lhs)
	c2 := byte_in_range(h, lhs + 1)
	if c == '/' && c2 == '/' {
		h.ptr = stop
		emit(h, TOKEN_COMMENT, lhs, stop)
		return 0x800
	}
	if c == '|' {
		h.ptr = lhs + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		pug_text(h, stop)
		return 0
	}
	if c == '<' {
		h.ptr = stop
		emit(h, TOKEN_NONE, lhs, stop)
		return 0
	}
	if c == '-' {
		h.ptr = lhs + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
		if lex_skip_space_at(h, h.ptr) >= stop {
			return 0x401
		}
		pug_js(h, stop)
		return 0
	}
	if c == '=' || c == '!' && c2 == '=' {
		return pug_tail(h, stop, 0)
	}
	if c == '+' && is_ident_start(c2) {
		h.ptr = lhs + 1
		scan_ident_run(h, '-')
		emit(h, TOKEN_FUNCTION, lhs, h.ptr)
		if byte_in_range(h, h.ptr) == '(' {
			lhs = h.ptr
			haml_match(h, 0, '(', stop)
			p = h.ptr
			h.ptr = lhs
			pug_js(h, p)
		}
		return pug_tail(h, stop, 0)
	}
	if c == ':' && is_ident_start(c2) {
		h.ptr = lhs + 1
		scan_ident_run(h, '-')
		v = indent_filter_kind(h, lhs + 1, h.ptr)
		emit(h, TOKEN_KEYWORD, lhs, h.ptr)
		emit(h, TOKEN_NONE, h.ptr, stop)
		h.ptr = stop
		return 0x400 | (0 if v == 6 else v)
	}
	if !is_ident_start(c) {
		if c != '.' && c != '#' || !is_ident_start(c2) && c2 != '-' {
			pug_text(h, stop)
			return 0
		}
		return pug_tail(h, stop, 0)
	}
	scan_ident_run(h, '-')
	v = keyword_value(h, &pug_words, lhs, h.ptr)
	if v == NONE {
		h.ptr = lhs
		return pug_tag(h, stop)
	}
	emit(h, v & 255, lhs, h.ptr)
	if (v & 255) == TOKEN_TAG_DOCTYPE {
		emit(h, TOKEN_TAG_DOCTYPE, h.ptr, stop)
		h.ptr = stop
		return 0
	}
	if (v & 1024) != 0 {
		c = u32((v & 255) == TOKEN_KEYWORD_IMPORT)
		for {
			lhs = h.ptr
			h.ptr = lex_skip_space_at(h, h.ptr)
			emit_gap(h, lhs, h.ptr)
			if h.ptr >= stop {
				break
			}
			lhs = h.ptr
			if byte_at(h, lhs) == ':' {
				h.ptr = lhs + 1
				scan_ident_run(h, '-')
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				continue
			}
			if c != 0 {
				h.ptr = stop
				emit(h, TOKEN_STRING, lhs, stop)
				break
			}
			scan_ident_run(h, '-')
			h.ptr = utf8_span_end(h, h.ptr if h.ptr > lhs else lhs + 1, stop)
			emit(h, TOKEN_KEYWORD_DECLARATION if keyword_value(h, &pug_words, lhs, h.ptr) == (TOKEN_KEYWORD_DECLARATION |
				1024) else TOKEN_VARIABLE, lhs, h.ptr)
		}
		return 0
	}
	if (v & 256) != 0 {
		lhs = h.ptr
		h.ptr = lex_skip_space_at(h, h.ptr)
		emit_gap(h, lhs, h.ptr)
		lhs = h.ptr
		scan_ident_run(h, '-')
		emit(h, TOKEN_FUNCTION_DEFINITION, lhs, h.ptr)
		for h.ptr < stop {
			lhs = h.ptr
			c = byte_at(h, lhs)
			if is_ident_start(c) {
				lex_scan_ident(h)
				emit(h, TOKEN_VARIABLE_PARAMETER, lhs, h.ptr)
				continue
			}
			if c == '=' {
				h.ptr = lhs + 1
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				lhs = h.ptr
				h.ptr = lex_skip_space_at(h, h.ptr)
				emit_gap(h, lhs, h.ptr)
				pug_js(h, pug_value_end(h, h.ptr, stop, 0))
				continue
			}
			h.ptr = utf8_span_end(h, lhs + 1, stop)
			if is_space(c) {
				emit_gap(h, lhs, h.ptr)
			} else {
				emit(h,
					TOKEN_PUNCTUATION_BRACKET if in_set(c, {'(', ')', '[', ']', '{', '}'}) else (TOKEN_PUNCTUATION_DELIMITER if c == ',' else TOKEN_OPERATOR),
					lhs, h.ptr)
			}
		}
		return 0
	}
	if (v & 512) != 0 {
		for {
			lhs = h.ptr
			h.ptr = lex_skip_space_at(h, h.ptr)
			emit_gap(h, lhs, h.ptr)
			if h.ptr >= stop {
				break
			}
			lhs = h.ptr
			if byte_at(h, lhs) == ',' {
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				continue
			}
			if !is_ident_start(byte_at(h, lhs)) {
				break
			}
			lex_scan_ident(h)
			if h.ptr - lhs == 2 && match_at(h, lhs, "in") {
				emit(h, TOKEN_KEYWORD_CONTROL, lhs, h.ptr)
				break
			}
			emit(h, TOKEN_VARIABLE, lhs, h.ptr)
		}
	}
	if h.ptr - lhs == 4 && match_at(h, lhs, "when") || h.ptr - lhs == 7 && match_at(h, lhs, "default") {
		p = h.ptr
		for p < stop {
			c = byte_at(h, p)
			if c == '"' || c == '\'' {
				for {
					p += 1
					if p < stop {
						c2 = byte_at(h, p)
						if c2 == '\\' {
							p += 1
						}
						if c2 != c {
							continue
						}
					}
					break
				}
				p += 1
				continue
			}
			if c == ':' && byte_in_range(h, p + 1) == ' ' {
				break
			}
			p += 1
		}
		if p < stop {
			pug_js(h, p)
			return pug_tail(h, stop, 0)
		}
	}
	pug_js(h, stop)
	return 0
}

// Saved when a chunk ends and loaded when the next one starts.
Pug_Carry :: struct #packed {
	block, tag, head: u32,
}

// Saved when the main loop stops inside a long line.
Pug_Locals :: struct #packed {
	block, tag, head: u32,
	stream_root: bool,
}

// `block`: an indented comment or text block, 128 | 1 comment or 2 text | the
// head line's indentation << 8. `tag`: 0x200 | the block language of a tag whose
// attributes run past its line, | the brackets of a value still open << 16.
// Both are 0 while an embedded body is open.
hl_pug :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PUG)
	block, tag, head: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Pug_Locals)^
		block = saved.block
		tag = saved.tag
		head = saved.head
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.pug
			block = saved.block
			tag = saved.tag
			head = saved.head
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Pug_Locals)^ = {block = block, tag = tag, head = head, stream_root = stream_root}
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
					if (block & 1) != 0 {
						h.ptr = line_end
						emit(h, TOKEN_COMMENT, lhs, line_end)
					} else {
						pug_text(h, line_end)
					}
					break rest
				}
				block = 0
			}
			if tag != 0 {
				h.pug_depth = tag >> 16
				if h.pug_depth != 0 {
					pug_js(h, pug_value_end(h, h.ptr, line_end, h.pug_depth))
				}
				kind = NONE
				if h.pug_depth == 0 {
					kind = pug_attrs(h, line_end)
				}
				if kind != 0 {
					tag = (tag & 0xffff) | (h.pug_depth << 16)
					h.pug_depth = 0
					kind = 0
					break rest
				}
				kind = pug_tail(h, line_end, tag & 255)
				indent = head
				tag = 0
			} else {
				kind = pug_line(h, line_end)
			}
			if (kind & 0x200) != 0 {
				tag = kind | (h.pug_depth << 16)
				head = indent
				h.pug_depth = 0
				kind = 0
			}
		}
		emit(h, TOKEN_NONE, h.ptr, line_end)
		h.ptr = indent_after_break(h, line_end)
		emit_gap(h, line_end, h.ptr)
		if kind != 0 {
			if kind == 0x800 {
				block = 0x81 | (indent << 8)
			} else {
				kind &= 255
				if kind != 0 {
					indent_body(h, kind, indent, false)
				} else {
					block = 0x82 | (indent << 8)
				}
			}
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.pug, Pug_Carry{block = block, tag = tag, head = head})
		h.stream_depth = false
	}
}
