// Ported from pierre/packages/highlights/src/langs/js-inline-template.wat (Apache-2.0)
#+private
package highlights

// Kept between chunks and in every live line state.
Js_Inline_Template_Stream :: struct #packed {
	// Zero is an ordinary template, 1 starts HTML, bit 31 selects Angular,
	// and 260 starts CSS with its statement decision pending. Each interpolation
	// saves the body state.
	js_template_marker: u32,
	js_template_state: u32,
}

// Run the CSS lexer over one template part without touching its host's
// stream checkpoint. Its packed result fits in the interpolation stack.
emit_css_template_body :: proc(h: ^Lexer, from, to: u32) {
	language_scope(h, LANGUAGE_CSS)
	save_ptr := h.ptr
	save_end := h.end
	save_streaming := h.streaming
	save_dialect := h.css_dialect
	h.ptr = from
	h.end = to
	h.streaming = false
	h.css_dialect = 0
	h.js_template_state = hl_css_impl(h, h.js_template_state)
	h.css_dialect = save_dialect
	h.streaming = save_streaming
	h.ptr = save_ptr
	h.end = save_end
}

// Markup state fits in the interpolation stack; Angular uses the high bit.
emit_html_template_body :: proc(h: ^Lexer, from, to: u32) {
	language_scope(h, LANGUAGE_HTML)
	angular := h.js_template_state & 0x80000000
	save_ptr := h.ptr
	save_end := h.end
	h.ptr = from
	h.end = to
	h.js_template_state = angular | hl_template_markup(h, h.js_template_state & 0x7fffffff, angular != 0)
	h.ptr = save_ptr
	h.end = save_end
}
