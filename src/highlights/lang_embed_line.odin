// Ported from pierre/packages/highlights/src/langs/embed-line.wat (Apache-2.0)
#+private
package highlights

// Just past the LF that ends the line at `p`, or `h.end`. Stream chunks end at
// an LF, so a range up to here is the same in whole and line-fed runs.
embed_line_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	p = lex_find_byte(h, p, '\n')
	return p + 1 if p < h.end else h.end
}

// Lex [`h.ptr`, `to`), at most one line, as a JavaScript body that a template
// embeds (Marko and templ scripts). Each call ends where the JS lexer stops
// by itself, so line-fed runs match whole ones, as in `qml_js`. `reset` starts
// a new body. With `close`, the body ends at its outer `}`, left at `h.ptr`.
// Returns 1 while the body goes on: a `}` still due, or without `close` an
// open bracket, comment, string, or template.
// An open body lives in the host's checkpointed locals, not a
// stream region: closing a region clears every lexer's saved locals.
embed_js_line :: proc(h: ^Lexer, to: u32, reset, close: bool) -> bool {
	save := h.end
	h.end = to
	h.ecma_features = 0
	h.tsx_streaming = true
	h.tsx_stream_expression_close = u32(close)
	h.tsx_stream_expression_closed = false
	if reset {
		h.tsx_stream_expression_depth = 0
	}
	hl_ecma_impl(h, reset)
	h.end = save
	return !h.tsx_stream_expression_closed if close else ((h.brk_sp | h.tsx_stream_mode) | h.js_template_lex_sp) != 0
}

// Lex [`h.ptr`, `to`), at most one line, as CSS that a template embeds: `state`
// is the packed CSS state (`hl_css_impl`, block depth from bit 9), 256 starts a
// body that opens with its own `{`. Bits 28+ select the dialect: 0 css,
// 1 less, 2 scss. Returns the state for the next line, as
// `emit_css_template_body` does.
embed_css_line :: proc(h: ^Lexer, to, state: u32) -> u32 {
	state := state
	dialect := state >> 28
	state &= 0x0fffffff
	save_end := h.end
	h.end = to
	save_streaming := h.streaming
	save_dialect := h.css_dialect
	h.streaming = false
	h.css_dialect = dialect
	state = hl_css_impl(h, state)
	h.css_dialect = save_dialect
	h.streaming = save_streaming
	h.end = save_end
	return state | (dialect << 28)
}
