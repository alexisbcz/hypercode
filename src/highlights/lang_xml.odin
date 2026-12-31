// Ported from pierre/packages/highlights/src/langs/xml.wat (Apache-2.0)
#+private
package highlights

xml_name_start :: proc(c: u32) -> bool {
	return c >= 0x80 || is_letter(c) || c == '_' || c == ':'
}

// advance `h.ptr` over an XML name: the shared 16-byte identifier scan takes
// letters, digits, `_`, non-ASCII, and `-`; the rarer `.` and `:` restart
// it
xml_scan_name :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '-')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c != '.' && c != ':' {
			break
		}
		h.ptr += 1
	}
}

// the rest of a quoted attribute value: scan from `h.ptr` to the closing
// `quote` and emit [`lhs`, after the quote) as one string. Returns `quote`
// when the value is still open at `h.end`, 0 once it closed.
xml_quoted_body :: proc(h: ^Lexer, quote, lhs: u32) -> u32 {
	quote := quote
	p := lex_find_byte(h, h.ptr, quote)
	if p < h.end {
		h.ptr = p + 1
		quote = 0
	} else {
		h.ptr = h.end
	}
	emit(h, TOKEN_STRING, lhs, h.ptr)
	return quote
}

// Scan a comment, CDATA section, or processing instruction. `kind` is
// 1=`-->`, 2=`]]>`, 3=`?>`; the opener has already been recognized.
xml_section :: proc(h: ^Lexer, lhs, skip, kind, hl: u32) {
	closed: bool
	close_mask, close_off, close_word: u32
	// hoist the packed close delimiter: each `>` candidate then costs one
	// masked load and compare, whatever the kind
	if kind == 3 {
		close_word = pack32("?>")
		close_mask = 0xffff
		close_off = 1
	} else {
		close_word = pack32("-->") if kind == 1 else pack32("]]>")
		close_mask = 0xffffff
		close_off = 2
	}
	h.ptr += skip
	if h.ptr > h.end {
		h.ptr = h.end
	}
	wide: for {
		if h.ptr >= h.end {
			h.ptr = h.end
			break
		}
		rem := h.end - h.ptr
		w := load128(h, h.ptr)
		mask := bitmask(vec_eq(w, splat('>')))
		if rem < 16 {
			mask &= ((u32(1) << (rem & 31)) - 1)
		}
		for mask != 0 {
			hit := h.ptr + trailing_zeros(mask)
			if (load32(h, hit - close_off) & close_mask) == close_word {
				h.ptr = hit + 1
				closed = true
				break wide
			}
			mask &= (mask - 1)
		}
		if rem <= 16 {
			h.ptr = h.end
			break
		}
		h.ptr += 16
	}
	emit(h, hl, lhs, h.ptr)
	if !closed {
		stream_set_fixed32(h, close_word, close_off + 1, hl)
	}
}

// XML declarations may contain an internal subset. Only a `>` outside
// quotes and square brackets ends the declaration. Scans from `h.ptr` with
// the bracket `depth` and open `quote` of a declaration cut by a chunk end
// (both 0 for a fresh one), emitting [`lhs`, cursor) as one doctype token,
// and returns 1 once the declaration closed. At a real chunk end an open
// declaration is checkpointed as stream region 10 with `h.stream_c` = 1,
// `h.stream_a` = depth, `h.stream_b` = quote; `xml_stream_resume_tag` continues it.
// Hops between the bytes that matter with the 16-byte finders. Each
// finder's last hit stays valid until the cursor passes it, so a subset
// with many declarations and no quotes scans for a quote once, not once
// per `[`/`]`/`>` stop.
xml_doctype_body :: proc(h: ^Lexer, lhs, depth, quote: u32) -> bool {
	depth := depth
	quote := quote
	closed: bool
	next_quote, next_stop: u32
	p := h.ptr
	open := p
	for p < h.end {
		if quote != 0 {
			// `quote` `-` is a comment, `?` a processing instruction: each
			// ends at the first `-->` or `?>` past its opener (`open`)
			p = lex_find_byte(h, p, quote if quote < '(' else '>')
			if p >= h.end {
				break
			}
			p += 1
			if quote >= '(' && (p < open + (3 if quote == '-' else 2) || byte_at(h, p - 2) != quote ||
				quote == '-' && byte_at(h, p - 3) != '-') {
				continue
			}
			quote = 0
			continue
		}
		if next_stop < p {
			next_stop = scan_find3(h, p, '[', ']', '>')
		}
		if next_quote < p {
			next_quote = scan_find3(h, p, '"', '\'', '<')
		}
		p = next_stop if next_stop < next_quote else next_quote
		if p >= h.end {
			break
		}
		c := byte_at(h, p)
		p += 1
		if c == '"' || c == '\'' {
			quote = c
			continue
		}
		if c == '<' {
			c = byte_in_range(h, p)
			if c == '?' {
				quote = c
				p += 1
				open = p
			}
			if p + 3 <= h.end && match_at(h, p - 1, "<!--") {
				quote = '-'
				p += 3
				open = p
			}
			continue
		}
		if c == '[' {
			depth += 1
			continue
		}
		if c == ']' {
			if depth > 0 {
				depth -= 1
			}
			continue
		}
		// `>` closes only outside the internal subset
		if depth == 0 {
			closed = true
			break
		}
	}
	h.ptr = p if p < h.end else h.end
	emit(h, TOKEN_TAG_DOCTYPE, lhs, h.ptr)
	if !closed && h.streaming && h.ptr == h.eof {
		stream_set_region(h, 10)
		h.stream_a = depth
		h.stream_b = quote
		h.stream_c = 1
	}
	return closed
}

xml_doctype :: proc(h: ^Lexer, lhs: u32) {
	h.ptr += 2
	xml_doctype_body(h, lhs, 0, 0)
}

xml_entity :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	h.ptr += 1
	for h.ptr < h.end {
		if h.ptr - lhs > 32 {
			break
		}
		c := byte_at(h, h.ptr)
		if c == ';' {
			if h.ptr == lhs + 1 {
				break
			}
			h.ptr += 1
			emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
			return true
		}
		if !is_ident_continue(c) && c != '#' {
			break
		}
		h.ptr += 1
	}
	h.ptr = lhs
	return false
}

// Attributes after a tag name until `>` / `/>`. Returns 1 when the tag was
// closed by a plain `>`, 2 for `/>`, 0 for a stray `<` (the caller
// reparses it as markup) or input end. `quote` is the open quote of a
// value left unterminated by the previous chunk, so the loop resumes
// inside it. At a real chunk end the open tag is checkpointed as stream
// region 10 with `h.stream_b` = open quote and `h.stream_c` = 0 (a tag, not a
// doctype); `xml_stream_resume_tag` calls back in with them.
xml_attrs :: proc(h: ^Lexer, quote: u32) -> u32 {
	quote := quote
	if quote != 0 {
		quote = xml_quoted_body(h, quote, h.ptr)
	}
	for {
		if h.ptr >= h.end {
			if h.streaming && h.ptr == h.eof {
				stream_set_region(h, 10)
				h.stream_a = 0
				h.stream_b = quote
				h.stream_c = 0
			}
			return 0
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		if is_space(c) {
			scan_whitespace(h)
			emit_gap(h, lhs, h.ptr)
			continue
		}
		if c == '>' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			return 1
		}
		if c == '/' && h.ptr + 1 < h.end && byte_at(h, h.ptr + 1) == '>' {
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			return 2
		}
		if c == '=' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER_HTML, lhs, h.ptr)
			continue
		}
		if c == '"' || c == '\'' {
			h.ptr += 1
			quote = xml_quoted_body(h, c, lhs)
			continue
		}
		if xml_name_start(c) {
			xml_scan_name(h)
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			continue
		}
		// a stray `<` starts the next tag: a tag that never closed ends here
		if c == '<' {
			return 0
		}
		// Malformed unquoted attribute value or stray punctuation.
		h.ptr += 1
		for h.ptr < h.end {
			c = byte_at(h, h.ptr)
			if is_space(c) {
				break
			}
			if c == '>' || c == '<' {
				break
			}
			h.ptr += 1
		}
		emit(h, TOKEN_STRING, lhs, h.ptr)
	}
	unreachable()
}

// Saved when the main loop stops inside a long line.
Xml_Locals :: struct #packed {
	stream_root: bool,
}

hl_xml :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_XML)
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Xml_Locals)^
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Xml_Locals)^ = {stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		h.ptr = lex_find_either(h, h.ptr, '<', '&')
		emit(h, TOKEN_NONE, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, h.ptr)
		if c == '&' {
			if !xml_entity(h) {
				h.ptr += 1
				emit(h, TOKEN_NONE, lhs, h.ptr)
			}
			continue
		}
		// Exact, case-sensitive XML openers, told apart by the byte after `<`.
		c = byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		if c == '!' {
			if h.ptr + 4 <= h.end && match_at(h, h.ptr, "<!--") {
				xml_section(h, lhs, 4, 1, TOKEN_COMMENT)
				continue
			}
			if h.ptr + 9 <= h.end {
				if match_at(h, h.ptr, "<![CDATA") && byte_at(h, h.ptr + 8) == '[' {
					xml_section(h, lhs, 9, 2, TOKEN_TEXT_LITERAL)
					continue
				}
				if match_at(h, h.ptr, "<!DOCTYP") && byte_at(h, h.ptr + 8) == 'E' {
					xml_doctype(h, lhs)
					continue
				}
			}
		}
		if c == '?' {
			xml_section(h, lhs, 2, 3, TOKEN_PREPROC)
			continue
		}
		// Ordinary tags. XML names are emitted verbatim and compared nowhere,
		// so `<Foo>` and `<foo>` remain distinct and raw-text HTML rules never apply.
		h.ptr += 1
		if c == '/' {
			h.ptr += 1
		}
		name := h.ptr
		if h.ptr < h.end && xml_name_start(byte_at(h, h.ptr)) {
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, name)
			xml_scan_name(h)
			emit(h, TOKEN_TAG, name, h.ptr)
			xml_attrs(h, 0)
			continue
		}
		h.ptr = lhs + 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}

// Resume stream region 10: a start tag whose attributes continue past
// the previous chunk end, or (`h.stream_c` = 1) a doctype whose internal
// subset does. Returns 1 when the region consumed the whole chunk, 0 when
// the language lexer should continue from `h.ptr`. A tag ending at the chunk
// end checkpoints itself again; one abandoned at a stray `<` hands the
// `<` back to the lexer.
xml_stream_resume_tag :: proc(h: ^Lexer) -> bool {
	status: u32
	if h.stream_c != 0 {
		status = u32(xml_doctype_body(h, h.ptr, h.stream_a, h.stream_b))
	} else {
		status = xml_attrs(h, h.stream_b)
	}
	if status == 0 && h.ptr == h.eof {
		return true
	}
	h.stream_region_kind = 0
	h.stream_mode = 0
	return false
}
