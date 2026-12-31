// Ported from pierre/packages/highlights/src/langs/glimmer.wat (Apache-2.0)
#+private
package highlights

// Resume a script or style body that a template left open at the previous
// chunk end. Its end resets the ECMAScript machine (see
// `stream_clear_embedded`), but the module around the template still needs
// that state, so its scalars are restored. The stacks stay in memory.
// Returns 1 when the body runs to `h.end`.
glimmer_resume_region :: proc(h: ^Lexer) -> bool {
	brace_depth := h.brace_depth
	brk_sp := h.brk_sp
	rx_closer := h.rx_closer
	ternary_top := h.ternary_top
	prev_lto := h.prev_lto
	nl_before := h.nl_before
	lex_sp := h.js_template_lex_sp
	emit_sp := h.js_template_emit_sp
	state := h.js_template_state
	r := stream_resume_any_region(h)
	h.brace_depth = brace_depth
	h.brk_sp = brk_sp
	h.rx_closer = rx_closer
	h.ternary_top = ternary_top
	h.prev_lto = prev_lto
	h.nl_before = nl_before
	h.js_template_lex_sp = lex_sp
	h.js_template_emit_sp = emit_sp
	h.js_template_state = state
	return r
}

// Saved when a chunk ends and loaded when the next one starts.
Glimmer_Impl_Carry :: struct #packed {
	tpl: bool,
}

// Saved when the main loop stops inside a long line.
Glimmer_Impl_Locals :: struct #packed {
	features, save_end: u32,
	tpl, reset, stream_root: bool,
}

// `features`: 8 JavaScript, 9 TypeScript. The ECMAScript machine stops
// before a `<template>` in operand or class-member position (see
// `hl_ecma_impl`), and its state waits in globals while the Handlebars lexer
// runs the body to the first `</template>`. `tpl` is 1 inside a body. A
// streamed body runs Handlebars as its own stream root, so its tag state
// lives in the Jinja checkpoint. Region 96 marks a body open at a chunk
// end: `stream_resume_lang` then calls this lexer before any shared comment
// mode resumes, so the mode stops at `</template>` as in whole input.
hl_glimmer_impl :: proc(h: ^Lexer, features: u32) {
	features := features
	tpl, reset: bool
	save_end: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Glimmer_Impl_Locals)^
		features = saved.features
		tpl = saved.tpl
		reset = saved.reset
		save_end = saved.save_end
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.glimmer_impl
			tpl = saved.tpl
		}
		reset = !h.streaming || h.stream_reset
		save_end = h.end
		if h.stream_region_kind == 96 {
			h.stream_region_kind = 0
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Glimmer_Impl_Locals)^ = {features = features, tpl = tpl, reset = reset, save_end = save_end,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= save_end {
			break
		}
		p: u32
		if !tpl {
			h.ecma_features = features
			h.tsx_stream_expression_close = 0
			h.tsx_stream_expression_closed = false
			h.tsx_streaming = h.streaming
			h.stream_depth = false
			hl_ecma_impl(h, reset)
			reset = false
			if !h.tsx_stream_expression_closed {
				break
			}
			h.tsx_stream_expression_closed = false
			p = h.ptr
			h.ptr = p + 10
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p, p + 1)
			emit(h, TOKEN_TAG, p + 1, p + 9)
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p + 9, h.ptr)
			tpl = true
			continue
		}
		// the body ends at the first `</template>`; wide loads stay inside
		// the input slack
		p = h.ptr
		for {
			p = lex_find_byte(h, p, '<')
			if p >= save_end {
				break
			}
			if p + 11 <= save_end && match_at(h, p, "</template>") {
				break
			}
			p += 1
		}
		h.end = p
		// a body or comment that the previous chunk left open; where whole
		// input stops it at `</template>`, the stream drops it there too
		if h.stream_region_kind != 0 {
			if glimmer_resume_region(h) && p < save_end {
				h.stream_region_kind = 0
				h.stream_mode = 0
			}
		}
		if h.stream_mode != 0 {
			if stream_resume_common(h) && p < save_end {
				h.stream_mode = 0
			}
		}
		h.stream_depth = false
		hl_jinja_impl(h, 3)
		h.end = save_end
		if p < save_end {
			h.ptr = p + 11
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p, p + 2)
			emit(h, TOKEN_TAG, p + 2, p + 10)
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, p + 10, h.ptr)
			// the template is a complete expression or class member
			h.lto = LEX_IDENTIFIER
			h.prev_tok = LEX_IDENTIFIER
			// the next body starts with a fresh Handlebars state
			if h.streaming {
				stream_clear_checkpoints(h)
			}
			tpl = false
		}
	}
	if tpl && h.stream_region_kind == 0 {
		stream_set_region(h, 96)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.glimmer_impl, Glimmer_Impl_Carry{tpl = tpl})
		h.stream_depth = false
	}
}

hl_glimmer_js :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GLIMMER_JS)
	hl_glimmer_impl(h, 8)
}

hl_glimmer_ts :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GLIMMER_TS)
	hl_glimmer_impl(h, 9)
}
