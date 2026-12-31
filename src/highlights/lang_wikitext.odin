// Ported from pierre/packages/highlights/src/langs/wikitext.wat (Apache-2.0)
#+private
package highlights

Wikitext_State :: struct {
	// The `lang` attribute value [from, to) that the last `wiki_attrs` saw.
	wiki_lang_from: u32,
	wiki_lang_to: u32,
}

// HTML attributes from `h.ptr` up to `>`, `/>`, or `stop`: names, `=`, and
// quoted or bare values. Returns 1 after `>`, 2 after `/>`, 0 otherwise.
wiki_attrs :: proc(h: ^Lexer, stop: u32) -> u32 {
	lang, value: bool
	h.wiki_lang_from = 0
	h.wiki_lang_to = 0
	for {
		lhs := h.ptr
		h.ptr = lex_skip_space_at(h, lhs)
		emit_gap(h, lhs, h.ptr)
		lhs = h.ptr
		if lhs >= stop {
			return 0
		}
		c := byte_at(h, lhs)
		if c == '<' {
			return 0
		}
		q := lhs + 1
		if c == '>' || c == '/' && q < stop && byte_at(h, q) == '>' {
			h.ptr = q + u32(c == '/')
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			return u32(c == '/') + 1
		}
		if c == '=' {
			h.ptr = q
			emit(h, TOKEN_PUNCTUATION_DELIMITER_HTML, lhs, q)
			value = true
			continue
		}
		if c == '"' || c == '\'' {
			q = scan_find_special(h, q, stop, c, false, false)
			if lang {
				h.wiki_lang_from = lhs + 1
				h.wiki_lang_to = q
			}
			h.ptr = q + 1 if q < stop else stop
			emit(h, TOKEN_STRING, lhs, h.ptr)
			value = false
			lang = false
			continue
		}
		for q < stop {
			c = byte_at(h, q)
			if in_set(c, {'\t', '\n', '', '', '\r', ' ', '"', '\'', '/', '<', '=', '>'}) {
				break
			}
			q += 1
		}
		if value && lang {
			h.wiki_lang_from = lhs
			h.wiki_lang_to = q
		}
		h.ptr = q
		emit(h, TOKEN_STRING if value else TOKEN_ATTRIBUTE, lhs, q)
		lang = !value && q - lhs == 4 && org_is(h, lhs, 4, pack64("lang"))
		value = false
	}
	unreachable()
}

// Length of the name of block tag `mode`: 2 nowiki, 3 pre, 4
// syntaxhighlight, 5 source.
wiki_tag_length :: proc(mode: u32) -> u32 {
	if mode == 3 {
		return 3
	}
	return 15 if mode == 4 else 6
}

// Whether the bytes at `p` name block tag `mode`, in any case.
wiki_is_tag :: proc(h: ^Lexer, p, mode: u32) -> bool {
	if mode == 2 {
		return org_is(h, p, 6, pack64("nowiki"))
	}
	if mode == 3 {
		return org_is(h, p, 3, pack64("pre"))
	}
	if mode == 5 {
		return org_is(h, p, 6, pack64("source"))
	}
	return org_is(h, p, 8, pack64("syntaxhi")) && org_is(h, p + 8, 7, pack64("ghlight"))
}

// The end tag of block `mode` at `p`, such as `</pre >`: the position after
// its `>`, or 0.
wiki_close_tag :: proc(h: ^Lexer, p, mode: u32) -> u32 {
	q := p + 2 + wiki_tag_length(mode)
	if q >= h.end || !match_at(h, p, "</") {
		return 0
	}
	if !wiki_is_tag(h, p + 2, mode) {
		return 0
	}
	q = lex_skip_space_at(h, q)
	return q + 1 if byte_in_range(h, q) == '>' else 0
}

// Emit the end tag [`p`, `q`) that `wiki_close_tag` found.
wiki_emit_close_tag :: proc(h: ^Lexer, p, q, mode: u32) {
	name := p + 2 + wiki_tag_length(mode)
	emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p, p + 2)
	emit(h, TOKEN_TAG, p + 2, name)
	emit_gap(h, name, q - 1)
	emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, q - 1, q)
	h.ptr = q
}

// Saved when a chunk ends and loaded when the next one starts.
Wikitext_Carry :: struct #packed {
	block, tpl: u32,
}

// Saved when the main loop stops inside a long line.
Wikitext_Locals :: struct #packed {
	line_end, block, tpl, link, head, cell, no_br: u32,
	bold, italic, line_start, stream_root: bool,
}

// MediaWiki markup. `block`: an open block. Bits 0-3: 1 an HTML comment,
// else the tag that closes it (see `wiki_tag_length`). Bit 4: the source
// lexer already ran in an earlier chunk. Bits 8-23: the language of a
// source block (custom lexers use IDs from 256), highlighted by
// `markdown_code_range`. Bits 24-31: the stream region
// the body left open while region 93 marks our open body for
// `stream_resume_lang`. `tpl`: open templates and parameters; bits 0-4 the
// depth, and bit 4 + depth set when the innermost is a `{{{parameter}}}`.
// Bold, italic, links, headings (`head`: where the closing `=` start), and
// table cells end with their line.
hl_wikitext :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_WIKITEXT)
	line_end, block, tpl: u32
	bold, italic: bool
	link, head, cell: u32
	line_start: bool
	no_br: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Wikitext_Locals)^
		line_end = saved.line_end
		block = saved.block
		tpl = saved.tpl
		bold = saved.bold
		italic = saved.italic
		link = saved.link
		head = saved.head
		cell = saved.cell
		line_start = saved.line_start
		no_br = saved.no_br
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.wikitext
			block = saved.block
			tpl = saved.tpl
		}
		if h.stream_region_kind == 93 {
			h.stream_region_kind = block >> 24
		}
		line_start = true
		bold = false
		italic = false
		link = 0
		head = 0
		cell = 0
		no_br = 0
		line_end = lex_find_either(h, h.ptr, '\n', '\r')
	}
	next: for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Wikitext_Locals)^ = {line_end = line_end, block = block, tpl = tpl, bold = bold,
				italic = italic, link = link, head = head, cell = cell, line_start = line_start, no_br = no_br,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c: u32
		p: u32
		q: u32
		if block != 0 {
			c = block & 15
			q = (block >> 8) & 0xffff
			line_start = false
			if q != 0 {
				p = lhs
				for {
					p = lex_find_byte(h, p, '<')
					if p >= h.end {
						break
					}
					if wiki_close_tag(h, p, c) != 0 {
						break
					}
					p += 1
				}
				markdown_code_range(h, q, lhs, p, ((block >> 4) & 1) != 0)
				if p >= h.end {
					block |= (u32(h.markdown_body_ran) << 4)
					if h.streaming && h.end == h.eof {
						block = (block & 0xffffff) | (h.stream_region_kind << 24)
						h.stream_region_kind = 93
					}
					continue
				}
				if h.streaming {
					markdown_clear_embedded_stream(h)
				}
				// a body that crossed a line break ends the line's markup, as
				// it does when each line is a chunk
				if lex_find_either(h, lhs, '\n', '\r') < p {
					bold = false
					italic = false
					link = 0
					head = 0
					cell = 0
				}
				line_end = lex_find_either(h, p, '\n', '\r')
				wiki_emit_close_tag(h, p, wiki_close_tag(h, p, c), c)
				block = 0
				continue
			}
			// comments and literal bodies, one line at a time
			if lhs < line_end {
				p = lhs
				q = 0
				for {
					p = scan_find_special(h, p, line_end, '>' if c == 1 else '<', false, false)
					if p >= line_end {
						break
					}
					if c == 1 {
						if p >= lhs + 2 && match_at(h, p - 2, "--") {
							p += 1
							q = p
							break
						}
					} else {
						q = wiki_close_tag(h, p, c)
						if q != 0 {
							break
						}
					}
					p += 1
				}
				if p > line_end {
					p = line_end
				}
				emit(h, TOKEN_COMMENT if c == 1 else TOKEN_TEXT_LITERAL, lhs, p)
				h.ptr = p
				if q != 0 {
					if c != 1 {
						wiki_emit_close_tag(h, p, q, c)
					}
					block = 0
				}
				continue
			}
		}
		// a line break ends the line's markup
		if lhs >= line_end {
			h.ptr = markdown_after_line(h, lhs)
			emit_gap(h, lhs, h.ptr)
			line_end = lex_find_either(h, h.ptr, '\n', '\r')
			line_start = true
			bold = false
			italic = false
			link = 0
			head = 0
			cell = 0
			continue
		}
		c = byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		stop: u32
		if line_start {
			line_start = false
			q = rst_trim_end(h, lhs, line_end)
			// `== Heading ==`
			if c == '=' {
				p = lhs
				for {
					p += 1
					if p >= q {
						break
					}
					if byte_at(h, p) != '=' {
						break
					}
				}
				stop = q
				for stop > p {
					if byte_at(h, stop - 1) != '=' {
						break
					}
					stop -= 1
				}
				if stop < q && stop > p {
					h.ptr = p
					emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, p)
					head = stop
					continue
				}
			}
			// `#REDIRECT [[Target]]`
			if lhs + 9 <= line_end && org_is(h, lhs, 8, pack64("#redirec")) && (byte_at(h, lhs + 8) | ' ') == 't' {
				h.ptr = lhs + 9
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				continue
			}
			// list markers `*`, `#`, `:`, `;`
			if in_set(c, {'#', '*', ':', ';'}) {
				p = lhs
				for {
					p += 1
					if p >= line_end {
						break
					}
					c = byte_at(h, p)
					if !in_set(c, {'#', '*', ':', ';'}) {
						break
					}
				}
				h.ptr = p
				emit(h, TOKEN_PUNCTUATION_LIST_MARKER, lhs, p)
				continue
			}
			// `----`
			if lhs + 4 <= line_end && match_at(h, lhs, "----") {
				p = lhs
				for {
					p += 1
					if p >= line_end {
						break
					}
					if byte_at(h, p) != '-' {
						break
					}
				}
				h.ptr = p
				emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, p)
				continue
			}
			// tables: `{|`, `|+`, `|-`, `|}`, `|` and `!` cells; inside a
			// template a leading `|` separates its arguments
			if c == '{' && c2 == '|' || (tpl & 31) == 0 && (c == '|' || c == '!') {
				q = u32(c == '{' || c == '|' && in_set(c2, {'+', '-', '}'}))
				p = lhs + 1 + q
				if (q & u32(c2 == '-')) != 0 {
					for p < line_end {
						if byte_at(h, p) != '-' {
							break
						}
						p += 1
					}
				}
				h.ptr = p
				emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, p)
				if c == '{' || (q & u32(c2 == '-')) != 0 {
					wiki_attrs(h, line_end)
					emit(h, TOKEN_NONE, h.ptr, line_end)
					h.ptr = line_end
					continue
				}
				if q == 0 {
					cell = c
				}
				continue
			}
		}
		stop = head if head != 0 else line_end
		// the closing `=` of a heading
		if head != 0 && lhs >= head {
			p = rst_trim_end(h, lhs, line_end)
			h.ptr = line_end
			emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, p)
			emit_gap(h, p, line_end)
			continue
		}
		plain_byte: {
			// `''italic''`, `'''bold'''`, `'''''both'''''`
			if c == '\'' {
				if c2 != '\'' {
					break plain_byte
				}
				p = lhs
				for {
					p += 1
					if p >= stop {
						break
					}
					if byte_at(h, p) != '\'' {
						break
					}
				}
				q = p - lhs
				// a run of 4 is an apostrophe and bold; past 5, the extra are text
				if q == 4 {
					q = 3
				}
				if q > 5 {
					q = 5
				}
				emit(h, TOKEN_EMPHASIS_STRONG if bold else (TOKEN_EMPHASIS if italic else TOKEN_NONE), lhs, p - q)
				h.ptr = p
				emit(h, TOKEN_PUNCTUATION_MARKUP, p - q, p)
				if q != 2 {
					bold = !bold
				}
				if q != 3 {
					italic = !italic
				}
				continue
			}
			if c == '[' {
				// `[[Page|text]]`: the text after `|` is link text until `]]`
				if c2 == '[' {
					p = lhs + 2
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, p)
					q = p
					for q < stop {
						c = byte_at(h, q)
						if in_set(c, {'\n', '\r', '<', '[', ']', '{', '|', '}'}) {
							break
						}
						q += 1
					}
					h.ptr = q
					emit(h, TOKEN_LINK_URI, p, q)
					link += 1
					continue
				}
				// `[https://example.org text]` and `[mailto:a@b.org text]`; `no_br` is
				// the `stop` of a range with no `]` after an earlier `[`
				if no_br == stop {
					break plain_byte
				}
				q = scan_find_special(h, lhs + 1, stop, ']', false, false)
				if q >= stop {
					no_br = stop
					break plain_byte
				}
				p = lhs + 1
				for p < q {
					if !is_letter(byte_at(h, p)) {
						break
					}
					p += 1
				}
				if (p <= lhs + 1 || byte_in_range(h, p) != ':') && (p != lhs + 1 || !match_at(h, p, "//")) {
					break plain_byte
				}
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, lhs + 1)
				p = scan_find_special(h, lhs + 1, q, ' ', false, false)
				emit(h, TOKEN_LINK_URI, lhs + 1, p)
				h.ptr = lex_skip_space_at(h, p)
				emit_gap(h, p, h.ptr)
				emit(h, TOKEN_LINK_TEXT, h.ptr, q)
				h.ptr = q + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, q, h.ptr)
				continue
			}
			if c == ']' && link != 0 {
				if c2 != ']' {
					break plain_byte
				}
				h.ptr = lhs + 2
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				link -= 1
				continue
			}
			// `{{template|...}}`, `{{#if:...}}`, `{{PAGENAME}}`, `{{{param|default}}}`
			if c == '{' {
				if c2 != '{' {
					break plain_byte
				}
				c2 = u32(lhs + 3 <= stop && byte_at(h, lhs + 2) == '{')
				p = lhs + 2 + c2
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, p)
				c = tpl & 31
				if c < 26 {
					tpl = (tpl + 1) | (c2 << ((c + 5) & 31))
				}
				h.ptr = lex_skip_space_at(h, p)
				emit_gap(h, p, h.ptr)
				p = h.ptr
				q = p
				for q < stop {
					c = byte_at(h, q)
					if in_set(c, {'\n', '\r', '<', '[', ']', '{', '|', '}'}) {
						break
					}
					if c == ':' {
						break
					}
					q += 1
				}
				q = rst_trim_end(h, p, q)
				h.ptr = q
				c = byte_in_range(h, q)
				emit(h, TOKEN_VARIABLE_PARAMETER if c2 != 0 else (TOKEN_KEYWORD_CONTROL if byte_in_range(h, p) == '#' else (TOKEN_CONSTANT_BUILTIN if c == ':' ||
					lex_is_const_case(h, p, q) else TOKEN_FUNCTION)), p, q)
				if c == ':' && q < stop {
					h.ptr = q + 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, q, h.ptr)
				}
				continue
			}
			if c == '}' {
				if c2 != '}' || (tpl & 31) == 0 {
					break plain_byte
				}
				// `}}}` closes a parameter, `}}` a template
				c = tpl & 31
				q = (tpl >> ((c + 4) & 31)) & u32(lhs + 2 < stop && byte_at(h, lhs + 2) == '}')
				h.ptr = lhs + 2 + q
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				tpl = (tpl & (NONE ~ (u32(1) << ((c + 4) & 31)))) - 1
				continue
			}
			if c == '|' {
				if link != 0 || (tpl & 31) != 0 {
					h.ptr = lhs + 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					if link != 0 {
						continue
					}
					// `| key = value`
					p = lex_skip_space_at(h, h.ptr)
					q = p
					for q < stop {
						c = byte_at(h, q)
						if in_set(c, {'\n', '\r', '<', '[', ']', '{', '|', '}'}) {
							break
						}
						if c == '=' {
							break
						}
						q += 1
					}
					if q < stop && byte_at(h, q) == '=' {
						emit_gap(h, h.ptr, p)
						c = rst_trim_end(h, p, q)
						emit(h, TOKEN_PROPERTY, p, c)
						emit_gap(h, c, q)
						h.ptr = q + 1
						emit(h, TOKEN_OPERATOR, q, h.ptr)
					}
					continue
				}
				if cell == 0 {
					break plain_byte
				}
				h.ptr = lhs + u32(c2 == '|') + 1
				emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, h.ptr)
				continue
			}
			if c == '!' {
				if cell != '!' || c2 != '!' {
					break plain_byte
				}
				h.ptr = lhs + 2
				emit(h, TOKEN_PUNCTUATION_MARKUP, lhs, h.ptr)
				continue
			}
			if c == '<' {
				// `<!-- comment -->`: the block scan continues the comment
				if lhs + 4 <= line_end && match_at(h, lhs, "<!--") {
					h.ptr = lhs + 4
					emit(h, TOKEN_COMMENT, lhs, h.ptr)
					block = 1
					continue
				}
				p = lhs + 1 + u32(c2 == '/')
				q = p
				for q < line_end {
					if !is_ident_continue(byte_at(h, q)) {
						break
					}
					q += 1
				}
				if q == p || !is_ident_start(byte_at(h, p)) {
					break plain_byte
				}
				emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, p)
				emit(h, TOKEN_TAG, p, q)
				h.ptr = q
				// the block tag this start tag opens: 2-5, or 6 for none
				c = 2
				for c <= 5 {
					if q - p == wiki_tag_length(c) && wiki_is_tag(h, p, c) {
						break
					}
					c += 1
				}
				if wiki_attrs(h, line_end) != 1 || c2 == '/' {
					c = 6
				}
				if c <= 5 {
					block = c
					if c >= 4 {
						c = language_by_name_at(h, h.wiki_lang_from, h.wiki_lang_to)
						// a Wikitext body would reuse our checkpoint window
						if c != LANGUAGE_WIKITEXT {
							block |= (c << 8)
						}
					}
				}
				continue
			}
			if c == '&' {
				h.ptr = lhs
				if xml_entity(h) {
					continue
				}
				break plain_byte
			}
			// `__TOC__`
			if c == '_' && c2 == '_' {
				p = lhs + 2
				for p < stop {
					if !is_upper(byte_at(h, p)) {
						break
					}
					p += 1
				}
				if p == lhs + 2 || p + 2 > stop || !match_at(h, p, "__") {
					break plain_byte
				}
				h.ptr = p + 2
				emit(h, TOKEN_CONSTANT_BUILTIN, lhs, h.ptr)
				continue
			}
			// signatures `~~~`, `~~~~`, `~~~~~`
			if c == '~' && c2 == '~' {
				p = lhs
				for {
					p += 1
					if p >= stop {
						break
					}
					if byte_at(h, p) != '~' {
						break
					}
				}
				if p - lhs < 3 {
					break plain_byte
				}
				h.ptr = p
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, p)
				continue
			}
			// plain text, and bare URLs: letters, `://`, then up to a blank or
			// a bracket
			p = lhs
			for {
				p += 1
				if p >= stop {
					break
				}
				c = byte_at(h, p)
				if !in_set(c, {'!', '&', '\'', ':', '<', '[', ']', '_', '{', '|', '}', '~'}) {
					continue
				}
				if c != ':' {
					break
				}
				if p + 3 > stop || !match_at(h, p + 1, "//") {
					continue
				}
				q = p
				for q > lhs {
					if !is_letter(byte_at(h, q - 1)) {
						break
					}
					q -= 1
				}
				if q == p {
					continue
				}
				h.ptr = q
				emit(h,
					TOKEN_EMPHASIS_STRONG if bold else (TOKEN_EMPHASIS if italic else (TOKEN_LINK_TEXT if link != 0 else (TOKEN_TITLE if head != 0 else TOKEN_NONE))),
					lhs, q)
				for {
					p += 1
					if p >= stop {
						break
					}
					c = byte_at(h, p)
					if in_set(c, {'\t', '\n', '', '', '\r', ' ', '"', '<', '[', ']', '{', '|', '}'}) {
						break
					}
				}
				// trailing punctuation ends the sentence, not the URL
				for {
					c = byte_at(h, p - 1)
					if !in_set(c, {',', '.', ':', ';'}) {
						break
					}
					p -= 1
				}
				h.ptr = p
				emit(h, TOKEN_LINK_URI, q, p)
				continue next
			}
			h.ptr = p
		}
		// plain text up to `h.ptr`, or the single byte at `lhs`
		if h.ptr <= lhs {
			h.ptr = lhs + 1
		}
		emit(h,
			TOKEN_EMPHASIS_STRONG if bold else (TOKEN_EMPHASIS if italic else (TOKEN_LINK_TEXT if link != 0 else (TOKEN_TITLE if head != 0 else TOKEN_NONE))),
			lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.wikitext, Wikitext_Carry{block = block, tpl = tpl})
		h.stream_depth = false
	}
}
