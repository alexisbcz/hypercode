// Ported from pierre/packages/highlights/src/langs/astro.wat (Apache-2.0)
#+private
package highlights

// first CR or LF at or after `p`, or `h.end` - one SIMD compare per 16 bytes
astro_line_end :: proc(h: ^Lexer, p: u32) -> u32 {
	return lex_find_either(h, p, '\n', '\r')
}

astro_after_line :: proc(h: ^Lexer, p: u32) -> u32 {
	if p < h.end {
		if byte_at(h, p) == '\r' && p + 1 < h.end && byte_at(h, p + 1) == '\n' {
			return p + 2
		}
		return p + 1
	}
	return p
}

// Front matter between standalone `---` lines, shared by astro, markdown,
// and mdx. Only the document start (`h.doc_start`) opens it, which includes a
// fenced body's first line. Returns the offset after the opener's line
// break, or 0 when `h.ptr` does not open front matter.
front_matter_open :: proc(h: ^Lexer) -> u32 {
	if h.ptr == h.doc_start && h.ptr + 3 <= h.end && match_at(h, h.ptr, "---") {
		if astro_line_end(h, h.ptr) == h.ptr + 3 {
			return astro_after_line(h, h.ptr + 3)
		}
	}
	return 0
}

// Start of the first line at or after `p` that is exactly `---` (the front
// matter closer), or `h.end` when there is none.
front_matter_close :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		line_end := astro_line_end(h, p)
		if line_end - p == 3 && match_at(h, p, "---") {
			return p
		}
		p = astro_after_line(h, line_end)
	}
	return h.end
}

// Emit the front-matter closer line at `close` - when the scan found one
// before `h.end` - through its line break, and move `h.ptr` past it.
front_matter_closer :: proc(h: ^Lexer, close: u32) {
	if close < h.end {
		h.ptr = close
		after := astro_after_line(h, astro_line_end(h, close))
		emit(h, TOKEN_PUNCTUATION_SPECIAL, close, after)
		h.ptr = after
	}
}

astro_tsx_range :: proc(h: ^Lexer, from, to: u32) {
	// skip empty ranges, but still land `h.ptr` at `to`: the front-matter caller
	// relies on it when an unterminated `---` opener leaves body == close
	if from >= to {
		h.ptr = to
		return
	}
	save := h.end
	h.end = to
	h.ptr = from
	hl_tsx(h)
	h.end = save
	h.ptr = to
}

hl_astro :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ASTRO)
	stream_root: bool
	h.live_entering = false
	lex_emit_leading_continuation(h)
	stream_root = checkpoint_begin(h)
	// Astro's TypeScript front matter between standalone `---` lines.
	body := front_matter_open(h)
	if body != 0 {
		emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, body)
		close := front_matter_close(h, body)
		if h.streaming && close == h.end {
			h.ptr = h.end
			stream_set_region(h, 3)
			h.ptr = body
			line_end := h.end
			h.end = close
			hl_tsx_stream(h, true)
			h.end = line_end
			h.ptr = close
			h.stream_region_started = 1
		} else {
			astro_tsx_range(h, body, close)
		}
		front_matter_closer(h, close)
	}
	brace_markup(h, true)
	if stream_root {
		h.stream_depth = false
	}
}
