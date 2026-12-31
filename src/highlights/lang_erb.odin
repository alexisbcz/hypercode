// Ported from pierre/packages/highlights/src/langs/erb.wat (Apache-2.0)
#+private
package highlights

// Html is lexed in ranges between ERB tags, like Svelte's `{...}`: a start tag
// an ERB tag interrupts keeps its state in `h.html_open_tag`. Stream region 26 is a
// start tag cut by a chunk end, 27 an open ERB tag with its start tag in
// `h.stream_c`; bit 30 of `h.stream_c` marks a `<%#` comment.
// Comments, declarations, and script/style bodies are lexed whole, so ERB tags
// inside them stay text.
erb_next_cut :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		p = lex_find_byte(h, p, '<')
		if p >= h.end {
			break
		}
		c := byte_in_range(h, p + 1)
		// `erb_is_open` with the byte after `<` already read
		if c == '%' && byte_in_range(h, p + 2) != '%' {
			break
		}
		if c == '!' || c == '?' {
			break
		}
		if erb_raw_kind(h, p) != 0 {
			break
		}
		p += 1
	}
	return p
}

erb_raw_kind :: proc(h: ^Lexer, p: u32) -> u32 {
	return raw_text_kind(h, p + 1, html_name_end(h, p + 1))
}

erb_is_open :: proc(h: ^Lexer, p: u32) -> bool {
	return byte_in_range(h, p + 1) == '%' && byte_in_range(h, p + 2) != '%'
}

erb_find_close :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		p = lex_find_byte(h, p, '%')
		if p >= h.end {
			break
		}
		if byte_in_range(h, p + 1) == '>' {
			break
		}
		p += 1
	}
	return p
}

// Returns 1 after the closer, 0 at `h.end`. An open body saves region 27; its Ruby
// runs as a stream root so its locals carry on.
erb_body :: proc(h: ^Lexer, state: u32) -> bool {
	code: u32
	close := erb_find_close(h, h.ptr)
	open := close >= h.end
	if (state & 0x40000000) != 0 {
		code = h.ptr
		h.ptr = h.end if open else close + 2
		emit(h, TOKEN_COMMENT, code, h.ptr)
	} else {
		code = close
		if !open && close > h.ptr && byte_at(h, close - 1) == '-' {
			code = close - 1
		}
		save := h.end
		save_depth := h.stream_depth
		save_reset := h.stream_reset
		h.end = code
		if h.streaming && open && code == h.eof {
			h.stream_depth = false
			h.stream_reset = save_reset || h.stream_region_kind != 27
		}
		ruby: {
			if h.streaming && !h.stream_depth {
				if !h.stream_reset {
					if stream_resume_common(h) {
						break ruby
					}
				}
			}
			hl_ruby(h)
		}
		h.end = save
		h.stream_depth = save_depth
		h.stream_reset = save_reset
		h.ptr = h.end if open else close + 2
		emit(h, TOKEN_PUNCTUATION_SPECIAL, code, h.ptr)
	}
	if open && h.streaming {
		if h.ptr == h.eof {
			stream_set_region(h, 27)
			h.stream_c = state
		}
	}
	return !open
}

erb_tag :: proc(h: ^Lexer, tag: u32) -> bool {
	lhs := h.ptr
	h.ptr = lhs + 2
	c := byte_in_range(h, h.ptr)
	if c == '#' {
		h.ptr = lhs
		return erb_body(h, tag | 0x40000000)
	}
	if c == '=' || c == '-' {
		h.ptr += 1
		if c == '=' && byte_in_range(h, h.ptr) == '=' {
			h.ptr += 1
		}
	}
	emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
	return erb_body(h, tag)
}

erb_tag_rest :: proc(h: ^Lexer, tag: u32) {
	tag := tag
	for {
		save := h.end
		h.end = erb_next_cut(h, h.ptr)
		h.html_open_tag = 0
		r := html_attrs(h, 0, (tag >> 8) & 255, tag >> 16, 26)
		h.end = save
		html_tag_end(h, r)
		tag = h.html_open_tag
		h.html_open_tag = 0
		if tag == 0 {
			break
		}
		if h.ptr >= h.end {
			break
		}
		if !erb_is_open(h, h.ptr) {
			break
		}
		if !erb_tag(h, tag) {
			break
		}
	}
}

// Saved when the main loop stops inside a long line.
Erb_Locals :: struct #packed {
	from: u32,
	stream_root: bool,
}

hl_erb :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ERB)
	from: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Erb_Locals)^
		from = saved.from
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		from = h.ptr
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Erb_Locals)^ = {from = from, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		p := erb_next_cut(h, from)
		h.html_open_tag = 0
		if from < p {
			save := h.end
			h.end = p
			h.ptr = from
			html_lex(h, 26)
			h.end = save
		}
		h.ptr = p
		tag := h.html_open_tag
		h.html_open_tag = 0
		if p >= h.end {
			break
		}
		if erb_is_open(h, p) {
			if erb_tag(h, tag) {
				if tag != 0 {
					erb_tag_rest(h, tag)
				}
			}
		} else if erb_raw_kind(h, p) != 0 {
			html_tag(h, 26)
		} else if p + 4 <= h.end && match_at(h, p, "<!--") {
			html_comment(h, p)
		} else {
			html_decl(h, p, byte_at(h, p + 1) == '?', TOKEN_COMMENT if byte_at(h, p + 1) == '?' else TOKEN_TAG_DOCTYPE)
		}
		from = h.ptr
	}
	h.ptr = h.end
	if stream_root {
		h.stream_depth = false
	}
}

// Region 26 stops a resumed start tag where the html range would have been cut,
// unless it is a script or style tag (`h.stream_a` set).
erb_stream_resume :: proc(h: ^Lexer) -> bool {
	tag: u32
	if h.stream_region_kind == 27 {
		tag = h.stream_c
		if !erb_body(h, tag) {
			return true
		}
		h.stream_region_kind = 0
		h.stream_mode = 0
		h.stream_c = 0
		// WARNING: the finished body's Ruby locals would keep live line states apart
		stream_clear_checkpoints(h)
		tag &= 0x3fffffff
		if tag != 0 {
			h.stream_depth = true
			erb_tag_rest(h, tag)
			h.stream_depth = false
		}
		return h.ptr >= h.end
	}
	save := h.end
	if h.stream_a == 0 {
		h.end = erb_next_cut(h, h.ptr)
	}
	h.html_open_tag = 0
	r := html_tag_resume(h, 26)
	h.end = save
	tag = h.html_open_tag
	h.html_open_tag = 0
	if tag != 0 && h.ptr < h.end && erb_is_open(h, h.ptr) {
		h.stream_depth = true
		if erb_tag(h, tag) {
			erb_tag_rest(h, tag)
		}
		h.stream_depth = false
		r = h.ptr >= h.end
	}
	return r
}
