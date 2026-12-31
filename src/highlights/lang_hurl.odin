// Ported from pierre/packages/highlights/src/langs/hurl.wat (Apache-2.0)
#+private
package highlights

hurl_words := Keyword_Table{groups = {
	{0, "contains endsWith exists includes matches not startsWith"},
}}

@(init, private = "file")
hurl_words_init :: proc "contextless" () {
	keyword_table_init(&hurl_words)
}

// The length of a `base64,`, `hex,`, or `file,` prefix at `p` before `rhs`,
// or 0.
hurl_encoding :: proc(h: ^Lexer, p, rhs: u32) -> u32 {
	w := load64(h, p)
	n: u32 = 4 if u32(w) == pack32("hex,") else (5 if (w & 0xffffffffff) == pack64("file,") else (7 if (w & 0xffffffffffffff) == pack64("base64,") else 0))
	return n if p + n <= rhs else 0
}

// Text up to `rhs` with `{{name}}` templates as `hl`. A `#` after a blank
// starts a comment.
hurl_text :: proc(h: ^Lexer, hl, rhs: u32) {
	q: u32
	p := h.ptr
	for {
		p = scan_find_special(h, p, rhs, '#', false, false)
		if p >= rhs {
			break
		}
		q = byte_at(h, p - 1)
		if in_set(q, {'\t', ' '}) {
			break
		}
		p += 1
	}
	q = p
	q = ini_trim(h, h.ptr, q)
	http_text(h, hl, q)
	emit_gap(h, q, p)
	emit(h, TOKEN_COMMENT, p, rhs)
	h.ptr = rhs
}

// The tokens of a line up to `rhs`: strings, `/regex/`, templates, numbers,
// operators, and words. With `query`, as in asserts and captures, the first
// word is the query and later words are filters (function) or predicates
// (keyword.operator).
hurl_tokens :: proc(h: ^Lexer, rhs, query: u32) {
	query := query
	for {
		lhs := lex_skip_space_at(h, h.ptr)
		emit_gap(h, h.ptr, lhs)
		h.ptr = lhs
		if lhs >= rhs {
			break
		}
		c := byte_at(h, lhs)
		if c == '#' {
			emit(h, TOKEN_COMMENT, lhs, rhs)
			h.ptr = rhs
			break
		}
		if c == '"' || c == '`' || query != 0 && c == '/' {
			lex_string(h, c, false, TOKEN_STRING_REGEX if c == '/' else TOKEN_STRING)
			continue
		}
		p: u32
		if c == '{' && byte_in_range(h, lhs + 1) == '{' {
			p = scan_find_special(h, lhs, rhs, '}', false, false)
			p = p + 2 if p + 1 < rhs else rhs
			http_text(h, TOKEN_NONE, p)
			continue
		}
		p = hurl_encoding(h, lhs, rhs)
		if p != 0 {
			// `base64,`, `hex,`, or `file,` data up to `;`
			h.ptr = lhs + p
			emit(h, TOKEN_FUNCTION, lhs, h.ptr)
			p = scan_find_special(h, h.ptr, rhs, ';', false, false)
			http_text(h, TOKEN_STRING, p)
			if p < rhs {
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
			}
			continue
		}
		h.ptr = lhs + 1
		hl := TOKEN_NONE
		emit_block: {
			if is_digit(c) || c == '-' && is_digit(byte_in_range(h, h.ptr)) {
				h.ptr = lhs + u32(c == '-')
				lex_scan_number(h)
				hl = TOKEN_NUMBER
				break emit_block
			}
			if in_set(c, {'!', '<', '=', '>'}) {
				h.ptr += u32(byte_in_range(h, h.ptr) == '=')
				hl = TOKEN_OPERATOR
				break emit_block
			}
			if is_name_start(c) {
				scan_ident_run(h, 0)
				hl = json_word_hl(h, lhs, h.ptr, false)
				if query != 0 && hl == 0 {
					hl = TOKEN_KEYWORD_OPERATOR if keyword_group(h, &hurl_words, lhs, h.ptr) != 0 ||
						match_at(h, lhs, "is") && is_upper(byte_at(h, lhs + 2)) else TOKEN_FUNCTION
					if query == 1 {
						hl = TOKEN_FUNCTION
					}
					query = 2
				}
				break emit_block
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
}

hurl_stream_resume :: proc(h: ^Lexer) -> bool {
	hurl_body(h, h.stream_region_started, true)
	return h.ptr >= h.end
}

// Saved when a chunk ends and loaded when the next one starts.
Hurl_Carry :: struct #packed {
	section: u32,
}

// Saved when the main loop stops inside a long line.
Hurl_Locals :: struct #packed {
	section: u32,
	stream_root: bool,
}

// Hurl request files: entries of a request line (`GET url`), headers,
// `[Section]` blocks, a body, then an optional `HTTP 200` response with its
// own headers, `[Asserts]`, `[Captures]`, and body. JSON and XML bodies run
// their lexers through `http_body`. `section` is 1 in `[Asserts]` and 2 in
// `[Captures]`.
hl_hurl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HURL)
	section: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Hurl_Locals)^
		section = saved.section
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.hurl
			section = saved.section
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Hurl_Locals)^ = {section = section, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		p := byte_in_range(h, lhs + 1)
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		// a ` multiline string, with an optional language on its first line
		if c == '`' && p == '`' && byte_in_range(h, lhs + 2) == '`' {
			p = lhs + 3
			for {
				p = lex_find_byte(h, p, '`')
				if p + 3 > h.end {
					h.ptr = h.end
					emit(h, TOKEN_STRING, lhs, h.ptr)
					stream_set_fixed32(h, pack32("```"), 3, TOKEN_STRING)
					break
				}
				p += 1
				if !match_at(h, p, "``") {
					continue
				}
				h.ptr = p + 2
				emit(h, TOKEN_STRING, lhs, h.ptr)
				break
			}
			continue
		}
		// a JSON or XML body
		if c == '<' || c == '{' && p != '{' || c == '[' && !is_upper(p) {
			section = 0
			hurl_body(h, 3 if c == '<' else 2, false)
			continue
		}
		scan_to_line_end(h)
		rhs := h.ptr
		h.ptr = lhs
		if c == '[' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			lhs = h.ptr
			p = scan_find_special(h, lhs, rhs, ']', false, false)
			emit(h, TOKEN_TYPE, lhs, p)
			c = p - lhs
			section = 1 if c == 7 && match_at(h, lhs, "Asserts") else u32(c == 8 && match_at(h, lhs, "Captures")) << 1
			h.ptr = p
			if p < rhs {
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
			}
			hurl_tokens(h, rhs, 0)
			continue
		}
		// a request line `GET url` or a response line `HTTP/1.1 200`
		p = lhs
		for p < rhs {
			if !is_upper(byte_at(h, p)) {
				break
			}
			p += 1
		}
		c = byte_in_range(h, p)
		response := p - lhs == 4 && match_at(h, lhs, "HTTP")
		if p > lhs && (p >= rhs || in_set(c, {'\t', ' '}) || response && c == '/') {
			section = 0
			if !http_version(h, rhs) {
				emit(h, TOKEN_KEYWORD, lhs, p)
				h.ptr = p
			}
			http_skip_blanks(h)
			if response {
				hurl_tokens(h, rhs, 0)
			} else {
				hurl_text(h, TOKEN_STRING, rhs)
			}
			continue
		}
		if section == 1 {
			hurl_tokens(h, rhs, 1)
			continue
		}
		// `name: value` headers and section entries; other lines are values
		c = byte_at(h, lhs)
		p = scan_find_special(h, lhs, rhs, ':', false, false)
		if c == '"' || c == '`' || p >= rhs || hurl_encoding(h, lhs, rhs) != 0 {
			hurl_tokens(h, rhs, 0)
			continue
		}
		emit(h, TOKEN_PROPERTY, lhs, p)
		h.ptr = p + 1
		emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
		http_skip_blanks(h)
		c = byte_in_range(h, h.ptr)
		if section != 0 || hurl_encoding(h, h.ptr, rhs) != 0 || c == '"' || c == '`' {
			hurl_tokens(h, rhs, u32(section != 0))
		} else {
			hurl_text(h, TOKEN_STRING, rhs)
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.hurl, Hurl_Carry{section = section})
		h.stream_depth = false
	}
}

// Hurl bodies end at the response line, not at `###`.
hurl_body :: proc(h: ^Lexer, info: u32, resume: bool) {
	saved_http_hurl := h.http_hurl
	h.http_hurl = true
	defer h.http_hurl = saved_http_hurl
	http_body(h, info, resume)
}
