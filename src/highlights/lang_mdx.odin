// Ported from pierre/packages/highlights/src/langs/mdx.wat (Apache-2.0)
#+private
package highlights

mdx_markdown_range :: proc(h: ^Lexer, from, to: u32) {
	if from >= to {
		return
	}
	save := h.end
	h.end = to
	h.ptr = from
	hl_markdown(h)
	h.end = save
	h.ptr = to
}

mdx_tsx_range :: proc(h: ^Lexer, from, to: u32) {
	dotted: bool
	// A close tag is a complete MDX token even when this bounded range starts
	// at `</`; open tags and expressions delegate to the TSX lexer below.
	if from + 2 <= to && byte_at(h, from) == '<' && byte_at(h, from + 1) == '/' {
		emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, from, from + 2)
		p := from + 2
		h.ptr = p
		c: u32
		for h.ptr < to {
			c = byte_at(h, h.ptr)
			if !is_ident_continue(c) && !in_set(c, {'-', '.', ':'}) {
				break
			}
			if c == '.' {
				dotted = true
			}
			h.ptr += 1
		}
		emit(h, TOKEN_TAG_COMPONENT_JSX if dotted || p < h.ptr && is_upper(byte_at(h, p)) else TOKEN_TAG_JSX, p, h.ptr)
		for h.ptr < to {
			lhs := h.ptr
			c = byte_at(h, h.ptr)
			if is_space(c) {
				for h.ptr < to {
					if !is_space(byte_at(h, h.ptr)) {
						break
					}
					h.ptr += 1
				}
				emit_gap(h, lhs, h.ptr)
				continue
			}
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET_JSX if c == '>' else TOKEN_NONE, lhs, h.ptr)
		}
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

// Start of the line after the one at `p`, or `h.end`. A shared call keeps
// the CR/LF step out of each line walk below.
mdx_next_line :: proc(h: ^Lexer, p: u32) -> u32 {
	return markdown_after_line(h, markdown_line_end(h, p))
}

// The end of a `/* */` or `//` comment at the `/` at `p`, or `p` if no
// comment starts there. Both MDX tag scans skip comments between
// attributes, as the TSX tag steps do. An unclosed comment runs to `h.end`.
mdx_comment_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	if p + 1 >= h.end {
		return p
	}
	c := byte_at(h, p + 1)
	if c != '*' && c != '/' {
		return p
	}
	save := h.ptr
	h.ptr = p + 2
	if c == '*' {
		scan_block_comment_end(h)
	} else {
		scan_to_line_end(h)
	}
	p = h.ptr
	h.ptr = save
	return p
}

// One JSX open/close tag, including quoted and braced attribute values.
mdx_jsx_end :: proc(h: ^Lexer, lhs: u32) -> u32 {
	close: bool
	// 0 tag/name, 1 after `=`, 2 unquoted value
	value: u32
	p := lhs + 1
	if p >= h.end {
		return lhs + 1
	}
	c := byte_at(h, p)
	if c == '/' {
		close = true
		p += 1
		if p >= h.end {
			return lhs + 1
		}
		c = byte_at(h, p)
	}
	if !is_ident_start(c) && c != '>' {
		return lhs + 1
	}
	// a close tag has no attribute values: it ends at the first `>`; a `<`
	// before that starts another tag, so this one never closed
	if close {
		p = lex_find_either(h, p, '>', '<')
		if p < h.end && byte_at(h, p) == '>' {
			return p + 1
		}
		return lhs + 1
	}
	for p < h.end {
		c = byte_at(h, p)
		if c == '>' {
			return p + 1
		}
		// a stray `<` outside quotes and braces: the tag never closed, and
		// a line-fed lexer could not have joined it with the next line either
		if c == '<' {
			break
		}
		if value == 1 && !is_space(c) {
			if c == '"' || c == '\'' {
				// SIMD-find the closing quote; unterminated stops at `h.end`
				p = lex_find_byte(h, p + 1, c)
				if p < h.end {
					p += 1
				}
				value = 0
				continue
			}
			// a `{` value is an expression, as one between attributes
			if c != '{' {
				value = 2
			}
		}
		if value <= 1 && c == '{' {
			p = tsx_expression_end(h, p, p)
			value = 0
			continue
		}
		if value == 0 && c == '/' {
			to := mdx_comment_end(h, p)
			if to != p {
				p = to
				continue
			}
		}
		if value == 2 && is_space(c) {
			value = 0
		}
		if value == 0 && c == '=' {
			value = 1
		}
		p += 1
	}
	return lhs + 1
}

// Find the end of the fence opened by the line at `p`, or return 0.
// Markdown handles the body according to its info string. Braces and
// angle brackets there do not start MDX expressions or JSX.
// Use Markdown's container rules and closer scan to keep both lexers'
// fence bounds consistent.
mdx_fence_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	close, fence, q, quotes: u32
	has_list: bool
	indent_base := p
	// line prefix, as the markdown lexer keeps line-start meaning behind it:
	// spaces, `>` markers (counted), and list markers followed by a blank
	for p < h.end {
		fence = byte_at(h, p)
		q = p
		if fence == '>' {
			quotes += 1
			q += 1
			has_list = false
			indent_base = q + u32(q < h.end && byte_at(h, q) == ' ')
		} else if fence == ' ' {
			q += 1
		} else {
			q = markdown_list_marker_end(h, p)
			// a list marker counts only with a blank after it
			if q == p {
				break
			}
			if q >= h.end || !is_space(byte_at(h, q)) {
				break
			}
			has_list = true
		}
		p = q
	}
	if p >= h.end {
		return 0
	}
	if fence != '`' && fence != '~' {
		return 0
	}
	q = p
	for q < h.end {
		if byte_at(h, q) != fence {
			break
		}
		q += 1
	}
	length := q - p
	indent := markdown_encode_fence_indent(p - indent_base, has_list)
	if length < 3 {
		return 0
	}
	if fence == '`' {
		close = markdown_line_end(h, q)
		if scan_find_special(h, q, close, '`', false, false) < close {
			return 0
		}
	}
	close = markdown_fence_close(h, mdx_next_line(h, q), fence, length, quotes, indent)
	if h.markdown_fence_ended {
		return close
	}
	// unterminated: the block runs to the end, exactly as markdown treats it
	if close >= h.end {
		return h.end
	}
	return mdx_next_line(h, close)
}

// When the line at `p` opens an MDX ESM block - `import` or `export` at the
// very line start, then a blank, `{`, or `*` - return 1. Otherwise return 0.
mdx_esm_start :: proc(h: ^Lexer, p: u32) -> bool {
	if p + 7 > h.end {
		return false
	}
	word := load32(h, p)
	if (word != pack32("impo") || !match_at(h, p + 4, "rt")) && (word != pack32("expo") || !match_at(h, p + 4, "rt")) {
		return false
	}
	c := byte_at(h, p + 6)
	if !in_set(c, {'\t', ' ', '*', '{'}) {
		return false
	}
	return true
}

// Lex ESM line by line until a blank line outside an open JS construct.
// The TSX stream state owns strings, comments, regexes, and bracket depth;
// a second byte scanner would disagree about brackets inside literals.
mdx_esm_range :: proc(h: ^Lexer, from: u32, resume: bool) -> u32 {
	from := from
	resume := resume
	save_eof := h.eof
	save_streaming := h.streaming
	save_end := h.end
	h.streaming = true
	for from < h.end {
		line_end := markdown_line_end(h, from)
		p := lex_skip_space_at(h, from)
		if resume {
			if p == line_end && ((h.brk_sp | h.jsx_sp) | (h.tsx_stream_mode | h.js_template_lex_sp)) == 0 {
				break
			}
		}
		p = markdown_after_line(h, line_end)
		h.eof = p
		// A modular build has no `tsx` entry for `markdown_code_range`
		// to call, so it runs the TSX lexer here. Past the depth limit (see
		// `markdown_code_range`) the lines stay literal text.
		markdown_code_range(h, LANGUAGE_TSX, from, p, resume)
		resume = h.markdown_body_ran
		from = p
	}
	h.eof = save_eof
	h.streaming = save_streaming
	if save_streaming && from == h.end {
		markdown_fence_set(h, 1, 0, LANGUAGE_TSX | (u32(resume) << 15))
	} else {
		markdown_clear_embedded_stream(h)
	}
	h.ptr = from
	return from
}

// Resume the ESM block (pseudo fence byte 1) or JSX tag (byte 2) saved by
// `hl_mdx`; a blank line ends both unless the TSX lexer closes the tag first.
mdx_esm_resume :: proc(h: ^Lexer, fence, reg: u32) -> bool {
	if fence == 2 {
		p := h.ptr
		q: u32
		for p < h.end {
			q = lex_skip_space_at(h, p)
			if markdown_line_end(h, q) == q {
				break
			}
			p = mdx_next_line(h, p)
		}
		q = 1
		if h.ptr < p {
			q = mdx_jsx_lines(h, p, false)
		}
		if q == 1 {
			if p == h.end {
				return true
			}
			q = p
		}
		markdown_clear_embedded_stream(h)
		h.ptr = q
		markdown_fence_set(h, 0, 0, 0)
		return false
	}
	if mdx_esm_range(h, h.ptr, (reg & 0x8000) != 0) == h.end {
		return true
	}
	markdown_fence_set(h, 0, 0, 0)
	return false
}

// Lex the JSX tag at `h.ptr` up to `to` line by line as stream region 5, as a
// line-fed stream does. Return where TSX closed the tag, or 1 if still open.
mdx_jsx_lines :: proc(h: ^Lexer, to: u32, first: bool) -> u32 {
	first := first
	save := h.end
	save_eof := h.eof
	save_streaming := h.streaming
	h.streaming = true
	root: u32 = 1
	line := h.ptr
	for line < to {
		h.ptr = line
		h.end = save
		line = mdx_next_line(h, line)
		h.end = line
		h.eof = line
		if first {
			root = h.ptr
			h.ptr = line
			stream_set_region(h, 5)
			h.ptr = root
			h.jsx_root_end = 1
			hl_tsx_stream(h, true)
			root = h.jsx_root_end
			h.jsx_root_end = 0
			h.stream_region_started = 1
			first = false
		} else if !stream_resume_lang(h, LANGUAGE_MDX) {
			root = h.ptr
		}
		if root != 1 {
			break
		}
	}
	h.streaming = save_streaming
	h.eof = save_eof
	h.end = save
	return root
}

// Check whether `<` at `p` starts JSX that continues on the next line; `h.end`
// is the end of this line.
// Bytes after the name must be attributes: names, `=`, quoted values,
// expressions, comments, `/`, or blanks. Also require a component name,
// line-start position, or attribute assignment. This prevents incomplete
// prose such as `a <b c` from consuming later lines as attributes.
mdx_tag_start_continues :: proc(h: ^Lexer, p: u32) -> bool {
	c := byte_at(h, p + 1)
	evidence := is_upper(c)
	// flow position: only blanks between the line start and the `<`
	q := p
	for {
		if q <= h.src_base {
			evidence = true
			break
		}
		c = byte_at(h, q - 1)
		if is_newline(c) {
			evidence = true
			break
		}
		if !is_blank(c) {
			break
		}
		q -= 1
	}
	q = p + 1
	for q < h.end {
		c = byte_at(h, q)
		if c == '=' {
			evidence = true
		}
		if c == '"' || c == '\'' {
			q = lex_find_byte(h, q + 1, c)
			if q >= h.end {
				break
			}
			q += 1
			continue
		}
		if c == '{' {
			q = tsx_expression_end(h, q, q)
			continue
		}
		if c == '/' {
			to := mdx_comment_end(h, q)
			if to != q {
				q = to
				continue
			}
		}
		if !is_space(c) && !is_ident_continue(c) && !in_set(c, {'-', '.', '/', ':', '='}) {
			return false
		}
		q += 1
	}
	return evidence
}

// Saved when the main loop stops inside a long line.
Mdx_Locals :: struct #packed {
	fence_at, from, line_cache, line_start, tick, no_close, p: u32,
	stream_root: bool,
}

hl_mdx :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MDX)
	fence_at, from, line_cache, line_start, tick: u32
	// no `>` before this position on its line: a `<` before it skips its scan
	no_close: u32
	p, to: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Mdx_Locals)^
		fence_at = saved.fence_at
		from = saved.from
		line_cache = saved.line_cache
		line_start = saved.line_start
		tick = saved.tick
		no_close = saved.no_close
		p = saved.p
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		// the memo describes the previous chunk's bytes once restored; the scan
		// below restarts from `h.ptr`, so start every call without it
		no_close = 0
		line_cache = 0
		line_start = 0
		tick = 0
		// Keep inherited Markdown YAML front matter opaque to MDX braces/angles.
		// Streaming also demands the first chunk, as the markdown lexer does.
		p = front_matter_open(h)
		if p != 0 {
			to = front_matter_close(h, p)
			if to < h.end {
				to = mdx_next_line(h, to)
			}
			mdx_markdown_range(h, h.ptr, to)
		}
		from = h.ptr
		p = h.ptr
		fence_at = h.ptr
		// a stream region that closed mid-line leaves `h.ptr` inside a line, where no
		// fence or ESM block starts
		if h.ptr > h.src_base && !is_newline(byte_at(h, h.ptr - 1)) {
			fence_at = mdx_next_line(h, h.ptr)
		}
	}
	scan: for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Mdx_Locals)^ = {fence_at = fence_at, from = from, line_cache = line_cache,
				line_start = line_start, tick = tick, no_close = no_close, p = p, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		p = lex_find_either(h, p, '{', '<')
		// Walk whole lines up to the hit, or to the end when there is none,
		// skipping fenced blocks and lexing ESM blocks. `fence_at` only
		// moves forward, so each line is examined once across the scan, and
		// lines before `from`, which a JSX tag or expression range already
		// covered, are not examined at all: the walk resumes at the first
		// line that starts at or after `from`.
		in_fence := false
		if fence_at < from {
			fence_at = mdx_next_line(h, from - 1)
		}
		for fence_at <= p {
			if fence_at >= h.end {
				break
			}
			to = mdx_fence_end(h, fence_at)
			if to != 0 {
				fence_at = to
				if to > p {
					in_fence = true
					break
				}
			} else {
				// An `import`/`export` line is JavaScript up to a blank
				// line. A hit past the block stays valid, so the next search
				// starts there: restarting at the block end would rescan to
				// `h.end` after every block of a hit-free tail.
				if mdx_esm_start(h, fence_at) {
					mdx_markdown_range(h, from, fence_at)
					to = mdx_esm_range(h, fence_at, false)
					from = to
					if p < to {
						p = to
					}
					fence_at = to
					continue scan
				}
				line_start = fence_at
				fence_at = mdx_next_line(h, fence_at)
			}
		}
		if p >= h.end {
			break
		}
		if in_fence {
			p = fence_at
			continue
		}
		// `{` and `<` in a code span are text. Pair the backticks before the hit
		// on its line from `from` on, as the markdown range does; `tick` is where
		// the pairing reached, so no byte is paired twice.
		to = tick if tick > line_start else line_start
		if to < from {
			to = from
		}
		save: u32
		for {
			to = scan_find_special(h, to, p, '`', false, false)
			if to >= p {
				break
			}
			save = to
			for save > from {
				if byte_at(h, save - 1) != '\\' {
					break
				}
				save -= 1
			}
			if ((to - save) & 1) != 0 {
				to += 1
				continue
			}
			if p >= line_cache {
				line_cache = markdown_line_end(h, p)
			}
			save = markdown_code_span_end(h, to, line_cache)
			to = save if save != 0 else markdown_run_end(h, to, line_cache)
			if to <= p {
				continue
			}
			tick = to
			p = to
			continue scan
		}
		tick = p
		if byte_at(h, p) == '{' {
			// one pass, braces included: the TSX lexer stops at the outer
			// `}` itself, and an expression still open at a chunk end
			// streams as region 8
			mdx_markdown_range(h, from, p)
			h.ptr = p
			if hl_tsx_expression(h, 1, 1, 8, 0) {
				emit(h, TOKEN_PUNCTUATION_BRACKET, h.ptr, h.ptr + 1)
				h.ptr += 1
			}
			from = h.ptr
			p = h.ptr
			continue
		}
		if byte_at(h, p) == '<' {
			line_end: u32
			if p + 4 <= h.end && match_at(h, p, "<!--") {
				if p >= line_cache {
					line_cache = markdown_line_end(h, p)
				}
				to = markdown_html_end(h, p, line_cache)
				line_end = markdown_after_line(h, line_cache)
				// markdown may not open this comment (a heading, emphasis): lex its
				// line alone, as a line-fed stream does; an HTML range to the line
				// end is an open comment, here or at a later `<!--`
				if to > line_end {
					h.markdown_html_at = 0
					mdx_markdown_range(h, from, line_end)
					from = line_end
					if h.markdown_html_at == line_end {
						emit(h, TOKEN_COMMENT, line_end, to)
						h.ptr = to
						stream_set_fixed32(h, pack32("-->"), 3, TOKEN_COMMENT)
						from = to
					}
					p = from
					continue
				}
				mdx_markdown_range(h, from, to)
				from = to
				p = to
				continue
			}
			// A tag closes on its own line, or runs from a line that shows it is a tag
			// to its TSX close or a blank line, the same as a line-fed stream.
			save = h.end
			if p >= line_cache {
				line_cache = markdown_line_end(h, p)
			}
			line_end = markdown_after_line(h, line_cache)
			h.end = line_end
			to = p + 1
			if p >= no_close {
				to = mdx_jsx_end(h, p)
				if to <= p + 1 && lex_find_byte(h, p + 1, '>') >= line_end {
					no_close = line_end
				}
			}
			open := to <= p + 1 && p + 1 < line_end && is_ident_start(byte_at(h, p + 1)) &&
				mdx_tag_start_continues(h, p)
			h.end = save
			if to > p + 1 {
				mdx_markdown_range(h, from, p)
				mdx_tsx_range(h, p, to)
				from = to
				p = to
				continue
			}
			if open {
				to = line_end
				for to < h.end {
					line_end = lex_skip_space_at(h, to)
					if markdown_line_end(h, line_end) == line_end {
						break
					}
					to = mdx_next_line(h, to)
				}
				mdx_markdown_range(h, from, p)
				h.ptr = p
				line_end = mdx_jsx_lines(h, to, true)
				if line_end != 1 {
					to = line_end
				}
				if line_end == 1 && h.streaming && to == h.eof {
					markdown_fence_set(h, 2, 0, 0)
				} else {
					markdown_clear_embedded_stream(h)
				}
				h.ptr = to
				from = to
				p = to
				continue
			}
		}
		p += 1
	}
	mdx_markdown_range(h, from, h.end)
	h.ptr = h.end
	if stream_root {
		h.stream_depth = false
	}
}
