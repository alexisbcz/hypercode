// Ported from pierre/packages/highlights/src/langs/vue.wat (Apache-2.0)
#+private
package highlights

vue_html_range :: proc(h: ^Lexer, from, to: u32) {
	if from >= to {
		return
	}
	save := h.end
	h.end = to
	h.ptr = from
	hl_html(h)
	h.end = save
	h.ptr = to
}

vue_tsx_range :: proc(h: ^Lexer, from, to: u32) {
	if from >= to {
		return
	}
	save := h.end
	h.end = to
	h.ptr = from
	hl_tsx(h)
	h.end = save
	h.ptr = to
}

// Stream a directive expression [`from`,`to`) as TSX: `reset` starts a fresh
// expression, 0 continues one cut by the previous chunk end. Whole-buffer
// runs use `vue_tsx_range`; the stream entry keeps the JavaScript state
// across chunks so the pieces classify like the whole.
vue_tsx_stream :: proc(h: ^Lexer, from, to: u32, reset: bool) {
	save := h.end
	h.end = to
	h.ptr = from
	hl_tsx_stream(h, reset)
	h.end = save
	h.ptr = to
}

// Attributes of a Vue tag from `h.ptr` until `>` / `/>`. Directive values
// (`v-`, `:`, `@`, `#` attributes) are JavaScript expressions; other
// values remain strings. The loop is a small state machine so a tag cut by
// a chunk end resumes mid-attribute: `state` 0 expects a name, 1 sits
// after a name (an `=` may still follow), 2 sits after `=`, 3 sits inside
// a quoted value whose open quote is `quote`; `directive` marks the pending
// value as an expression. Returns, packed like `html_attrs`, 1 for `>`, 2
// for `/>`, 0 for a stray `<` (the next tag starts there) or input end,
// with the raw-text kind above (a style's `lang` may refine it). At a real
// chunk end the open tag becomes stream region 11 with `h.stream_a` = `kind`,
// `h.stream_b` = state | directive << 4, `h.stream_c` = quote, and a directive
// value continues as a TSX stream.
vue_attrs :: proc(h: ^Lexer, state, directive, quote, kind: u32) -> u32 {
	state := state
	directive := directive
	quote := quote
	kind := kind
	// the quoted value opened in this call, not a resumed one
	fresh: bool
	// a directive value already streaming continues the TSX stream
	tsx_open := u32(state == 3) & directive
	for {
		if h.ptr >= h.end {
			if h.streaming && h.ptr == h.eof {
				stream_set_region(h, 11)
				h.stream_a = kind
				h.stream_b = state | (directive << 4)
				h.stream_c = quote
			}
			return 0
		}
		lhs: u32
		if state == 3 {
			// the value body up to its closing quote
			lhs = h.ptr
			p := lex_find_byte(h, h.ptr, quote)
			if directive != 0 {
				if p < h.end {
					if tsx_open != 0 {
						vue_tsx_stream(h, lhs, p, false)
					} else {
						vue_tsx_range(h, lhs, p)
					}
					h.ptr = p + 1
					emit(h, TOKEN_STRING, p, h.ptr)
					state = 0
					tsx_open = 0
				} else {
					// unterminated: at a real chunk end the expression
					// continues in the next chunk, so stream it
					if h.streaming && h.end == h.eof {
						vue_tsx_stream(h, lhs, h.end, tsx_open == 0)
						tsx_open = 1
					} else {
						vue_tsx_range(h, lhs, h.end)
					}
					h.ptr = h.end
				}
			} else {
				if p < h.end {
					h.ptr = p + 1
					state = 0
				} else {
					h.ptr = h.end
				}
				emit(h, TOKEN_STRING, lhs, h.ptr)
				// a `lang` value counts only whole: one cut by a chunk end
				// spans a line break, which no dialect name holds
				if (kind & 64) != 0 {
					kind = html_lang_value(h, kind, lhs, p if fresh && state == 0 else lhs)
				}
			}
			fresh = false
			continue
		}
		lhs = h.ptr
		c := byte_at(h, h.ptr)
		// whitespace: every state survives it
		if is_space(c) {
			scan_whitespace(h)
			emit_gap(h, lhs, h.ptr)
			continue
		}
		if c == '>' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			return 1 | ((kind & 63) << 8)
		}
		if c == '<' {
			return 0
		}
		// after a name only `=` continues the attribute
		if state == 1 {
			state = 0
			if c == '=' {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER_HTML, lhs, h.ptr)
				state = 2
				continue
			}
		}
		// `/>` closes the tag in any state; a lone slash is a value byte
		// after `=`, else plain
		if c == '/' && h.ptr + 1 < h.end && byte_at(h, h.ptr + 1) == '>' {
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			return 2 | ((kind & 63) << 8)
		}
		// the value after `=`: quoted, or a lenient unquoted run
		if state == 2 {
			state = 0
			if c == '"' || c == '\'' {
				quote = c
				h.ptr += 1
				emit(h, TOKEN_STRING, lhs, h.ptr)
				state = 3
				fresh = true
				continue
			}
			h.ptr = html_value_end(h, h.ptr)
			if directive != 0 {
				vue_tsx_range(h, lhs, h.ptr)
			} else {
				emit(h, TOKEN_STRING, lhs, h.ptr)
			}
			if (kind & 64) != 0 {
				kind = html_lang_value(h, kind, lhs, h.ptr)
			}
			continue
		}
		// an attribute name; stray punctuation is plain
		if in_set(c, {'"', '\'', '/', '='}) {
			h.ptr += 1
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		directive = u32(in_set(c, {'#', ':', '@'}) || c == 'v' && h.ptr + 1 < h.end && byte_at(h, h.ptr + 1) == '-')
		// every byte `html_name_end` refuses was taken above, so the name is
		// never empty
		h.ptr = html_name_end(h, h.ptr)
		emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
		if kind != 0 {
			kind = html_lang_name(h, kind, lhs, h.ptr)
		}
		state = 1
	}
	unreachable()
}

// `<name ...>` or `</name ...>` at `h.ptr`. A raw-text body follows a
// completed script/style start tag, leaving `h.ptr` on its close tag's `<`.
vue_tag :: proc(h: ^Lexer) {
	close: bool
	kind: u32
	lhs := h.ptr
	h.ptr += 1
	if h.ptr < h.end && byte_at(h, h.ptr) == '/' {
		close = true
		h.ptr += 1
	}
	emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
	q := html_name_end(h, h.ptr)
	if !close {
		kind = raw_text_kind(h, h.ptr, q)
	}
	emit(h, TOKEN_TAG, h.ptr, q)
	h.ptr = q
	html_tag_end(h, vue_attrs(h, 0, 0, 0, kind))
}

// The first Vue construct at or after `p`: a tag, `<!`, `<?`, or `{{`, else
// `h.end`. Text before it is an HTML range. A streamed HTML range ends here
// too, so a quote left open in it ends as in a whole buffer.
vue_range_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		p = lex_find_either(h, p, '{', '<')
		if p >= h.end {
			break
		}
		q := byte_in_range(h, p + 1)
		if byte_at(h, p) == '<' {
			if q == '!' || q == '?' {
				break
			}
			// past the `/` of a close tag
			if q == '/' {
				q = byte_in_range(h, p + 2)
			}
			if q != 0 && is_ident_start(q) {
				break
			}
		} else if q == '{' {
			break
		}
		p += 1
	}
	return p
}

// Saved when the main loop stops inside a long line.
Vue_Locals :: struct #packed {
	from: u32,
	stream_root: bool,
}

hl_vue :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_VUE)
	from: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Vue_Locals)^
		from = saved.from
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		from = h.ptr
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Vue_Locals)^ = {from = from, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		p := vue_range_end(h, from)
		if p >= h.end {
			break
		}
		vue_html_range(h, from, p)
		h.ptr = p
		q := byte_at(h, p + 1)
		if byte_at(h, p) == '<' {
			// `<!` and `<?` run to their own close, whatever cut lies inside.
			// Tags are Vue's own: directive values are expressions, and a
			// script/style body is scanned once here.
			if q == '!' || q == '?' {
				html_bang(h, q)
			} else {
				vue_tag(h)
			}
		} else {
			// `{{`, one pass: the TSX lexer stops at the closing `}}` itself,
			// and an expression still open at a chunk end streams as region 6
			emit(h, TOKEN_PUNCTUATION_SPECIAL, p, p + 2)
			h.ptr = p + 2
			if hl_tsx_expression(h, 2, 0, 6, 0) {
				emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, h.ptr + 2)
				h.ptr += 2
			}
		}
		from = h.ptr
	}
	vue_html_range(h, from, h.end)
	h.ptr = h.end
	if stream_root {
		h.stream_depth = false
	}
}

// Resume stream region 11: a start tag whose attributes continue past
// the previous chunk end. Returns 1 when the region consumed the whole
// chunk, 0 when the language lexer should continue from `h.ptr`.
vue_stream_resume_tag :: proc(h: ^Lexer) -> bool {
	h.stream_depth = true
	r := vue_attrs(h, h.stream_b & 15, h.stream_b >> 4, h.stream_c, h.stream_a)
	return html_tag_resume_end(h, r & 3, r >> 8)
}
