// Ported from pierre/packages/highlights/src/langs/http.wat (Apache-2.0)
#+private
package highlights

Http_State :: struct {
	// 1 in `hurl_body`, the copy of `http_body` that Hurl uses (see hurl.wat)
	http_hurl: bool,
}

// A Hurl body ends at the next line that starts with a capital letter or
// `#`, such as `HTTP 200`.
hurl_body_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		c := byte_at(h, p)
		if c == '#' || is_upper(c) {
			return p
		}
		p = lex_find_either(h, p, '\n', '\r') + 1
	}
	return h.end
}

// A body ends at a `###` line or at a `>`, `>>`, `<>` handler line. XML has a
// `>` in every tag, so its scan looks for `#` and the `%` of `> {%` only.
http_body_end :: proc(h: ^Lexer, p: u32, xml: bool) -> u32 {
	p := p
	for {
		p = lex_find_either(h, p, '#', '%') if xml else lex_find_either(h, p, '#', '>')
		if p + 2 > h.end {
			break
		}
		c := byte_at(h, p + 1)
		if byte_at(h, p) == '#' {
			if c == '#' && p + 3 <= h.end && byte_at(h, p + 2) == '#' {
				if lex_line_byte_before(h, p) == 0 {
					return p
				}
			}
		} else {
			if xml {
				q := p - 1
				if p > h.src_base && byte_at(h, q) == '{' {
					for q > h.src_base {
						q -= 1
						c = byte_at(h, q)
						if !is_blank(c) {
							break
						}
					}
					if byte_at(h, q) == '>' && lex_line_byte_before(h, q) == 0 {
						return q
					}
				}
				p += 1
				continue
			}
			if c == ' ' || c == '>' {
				c = lex_line_byte_before(h, p)
				if c == 0 {
					return p
				}
				if c == '<' && byte_at(h, p - 1) == '<' {
					if lex_line_byte_before(h, p - 1) == 0 {
						return p - 1
					}
				}
			}
		}
		p += 1
	}
	return h.end
}

http_text :: proc(h: ^Lexer, hl, stop: u32) {
	for h.ptr < stop {
		p := scan_find_special(h, h.ptr, stop, '{', false, false)
		if p + 1 < stop && byte_at(h, p + 1) == '{' {
			q := scan_find_special(h, p + 2, stop, '}', false, true)
			if q + 1 < stop && match_at(h, q, "}}") {
				emit(h, hl, h.ptr, p)
				h.ptr = p + 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
				emit(h, TOKEN_VARIABLE, h.ptr, q)
				h.ptr = q + 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, q, h.ptr)
				continue
			}
			emit(h, hl, h.ptr, q)
			h.ptr = q
			continue
		}
		p = p + 1 if p < stop else stop
		emit(h, hl, h.ptr, p)
		h.ptr = p
	}
}

http_skip_blanks :: proc(h: ^Lexer) {
	p := lex_skip_space_at(h, h.ptr)
	emit_gap(h, h.ptr, p)
	h.ptr = p
}

http_version :: proc(h: ^Lexer, rhs: u32) -> bool {
	if h.ptr + 5 > rhs || !match_at(h, h.ptr, "HTTP") || byte_at(h, h.ptr + 4) != '/' {
		return false
	}
	p := h.ptr + 4
	emit(h, TOKEN_KEYWORD, h.ptr, p)
	h.ptr = p + 1
	emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
	p = scan_find_special(h, h.ptr, rhs, ' ', false, false)
	emit(h, TOKEN_NUMBER, h.ptr, p)
	h.ptr = p
	return true
}

// JSON and XML bodies run their lexers as stream roots. An open body is region
// 29; `h.stream_region_started` keeps its kind, in bit 2 an open XML start tag,
// and in bit 3 a Hurl body.
http_body :: proc(h: ^Lexer, info: u32, resume: bool) {
	info := info
	kind := info & 3
	save := h.end
	stop := hurl_body_end(h, h.ptr) if h.http_hurl else http_body_end(h, h.ptr, kind == 3)
	depth := h.stream_depth
	reset := h.stream_reset
	h.end = stop
	h.stream_depth = false
	h.stream_reset = !resume
	h.stream_region_kind = 10 if (u32(resume) & (info >> 2)) != 0 else 0
	run: {
		if resume {
			if h.stream_region_kind != 0 {
				if xml_stream_resume_tag(h) {
					break run
				}
			}
			if stream_resume_common(h) {
				break run
			}
		}
		if kind == 2 {
			hl_json(h)
			break run
		}
		if kind == 3 {
			hl_xml(h)
			break run
		}
		http_text(h, TOKEN_NONE, stop)
	}
	h.stream_depth = depth
	h.stream_reset = reset
	h.end = save
	h.ptr = stop
	info = kind | ((u32(h.stream_region_kind == 10) << 2) | (u32(h.http_hurl) << 3))
	h.stream_region_kind = 0
	if h.streaming {
		if stop == save && stop == h.eof {
			h.stream_region_kind = 29
			h.stream_region_started = info
		} else {
			h.stream_mode = 0
		}
	}
}

http_stream_resume :: proc(h: ^Lexer) -> bool {
	http_body(h, h.stream_region_started, true)
	return h.ptr >= h.end
}

// Saved when a chunk ends and loaded when the next one starts.
Http_Carry :: struct #packed {
	state, type: u32,
}

// Saved when the main loop stops inside a long line.
Http_Locals :: struct #packed {
	state, type: u32,
	stream_root: bool,
}

// `state`: 0 before a start line, 1 in headers, 2 in the body, 3 in a
// `{% ... %}` response handler. `type`: the body kind from Content-Type.
hl_http :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HTTP)
	state, type: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Http_Locals)^
		state = saved.state
		type = saved.type
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.http
			state = saved.state
			type = saved.type
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Http_Locals)^ = {state = state, type = type, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		c: u32
		p: u32
		q: u32
		// A chunk starts at a line start, so its first gap counts one break more.
		if state == 1 {
			p = gap
			q = u32(gap == h.src_base)
			for p < h.ptr {
				c = byte_at(h, p)
				p += 1
				if c == '\n' || c == '\r' && byte_in_range(h, p) != '\n' {
					q += 1
				}
			}
			if q >= 2 {
				state = 2
			}
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c = byte_at(h, lhs)
		p = u32(lhs + 3 <= h.end && match_at(h, lhs + 1, "##"))
		if (u32(c == '#') & (p | u32(state != 2))) != 0 {
			if p != 0 {
				state = 0
				type = 0
			}
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if state != 2 && c == '/' && byte_in_range(h, lhs + 1) == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if state == 2 {
			p = type
			if p == 0 {
				p = 2 if c == '{' || c == '[' else (3 if c == '<' else 1)
			}
			http_body(h, p, false)
			state = 0
			type = 0
			continue
		}
		rhs: u32
		if state == 3 {
			scan_to_line_end(h)
			rhs = h.ptr
			p = lhs
			for {
				p = scan_find_special(h, p, rhs, '%', false, false)
				if p + 1 >= rhs {
					p = rhs
					break
				}
				if byte_at(h, p + 1) == '}' {
					break
				}
				p += 1
			}
			emit(h, TOKEN_NONE, lhs, p)
			h.ptr = p
			if p < rhs {
				h.ptr = p + 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
				state = 0
			}
			continue
		}
		// `c | 2` is `>` for `<` and `>`
		text: {
			if state < 2 && (c | 2) == '>' {
				p = lhs + 1
				q = byte_in_range(h, p)
				if c == '<' && q != '>' {
					break text
				}
				if q == '>' {
					p += 1
				}
				if byte_in_range(h, p) == '!' {
					p += 1
				}
				h.ptr = p
				emit(h, TOKEN_OPERATOR, lhs, p)
				http_skip_blanks(h)
				state = 0
				if byte_in_range(h, h.ptr) == '{' && byte_in_range(h, h.ptr + 1) == '%' {
					p = h.ptr + 2
					emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, p)
					h.ptr = p
					state = 3
					continue
				}
				p = h.ptr
				scan_to_line_end(h)
				emit(h, TOKEN_STRING, p, h.ptr)
				continue
			}
		}
		scan_to_line_end(h)
		rhs = h.ptr
		h.ptr = lhs
		if state != 0 {
			p = scan_find_special(h, lhs, rhs, ':', false, false)
			if p < rhs {
				emit(h, TOKEN_PROPERTY, lhs, p)
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
				if p - lhs == 12 && (load64(h, lhs) | 0x2020202020202020) == pack64("content-") &&
					(load32(h, lhs + 8) | 0x20202020) == pack32("type") {
					q = h.ptr
					for q + 3 <= rhs {
						c = load32(h, q) | 0x20202020
						if (c & 0xffffff) == pack32("xml") {
							type = 3
							break
						}
						if q + 4 <= rhs && c == pack32("json") {
							type = 2
							break
						}
						q += 1
					}
				}
				http_skip_blanks(h)
			}
			http_text(h, TOKEN_STRING, rhs)
			continue
		}
		if c == '@' {
			h.ptr = lhs + 1
			scan_ident_run(h, 0)
			emit(h, TOKEN_VARIABLE, lhs, h.ptr)
			http_skip_blanks(h)
			if byte_in_range(h, h.ptr) == '=' {
				h.ptr += 1
				emit(h, TOKEN_OPERATOR, h.ptr - 1, h.ptr)
				http_skip_blanks(h)
			}
			http_text(h, TOKEN_STRING, rhs)
			continue
		}
		state = 1
		if http_version(h, rhs) {
			http_skip_blanks(h)
			p = scan_find_special(h, h.ptr, rhs, ' ', false, false)
			emit(h, TOKEN_NUMBER, h.ptr, p)
			h.ptr = p
			http_skip_blanks(h)
			emit(h, TOKEN_STRING, h.ptr, rhs)
			h.ptr = rhs
			continue
		}
		p = scan_find_special(h, lhs, rhs, ' ', false, false)
		q = lhs
		for q < p {
			if !is_upper(byte_at(h, q)) {
				break
			}
			q += 1
		}
		if q == p {
			emit(h, TOKEN_KEYWORD, lhs, p)
			h.ptr = p
			http_skip_blanks(h)
			p = scan_find_special(h, h.ptr, rhs, ' ', false, false)
		}
		http_text(h, TOKEN_STRING, p)
		http_skip_blanks(h)
		http_version(h, rhs)
		emit(h, TOKEN_NONE, h.ptr, rhs)
		h.ptr = rhs
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.http, Http_Carry{state = state, type = type})
		h.stream_depth = false
	}
}
