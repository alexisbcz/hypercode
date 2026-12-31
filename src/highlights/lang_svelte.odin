// Ported from pierre/packages/highlights/src/langs/svelte.wat (Apache-2.0)
#+private
package highlights

// Svelte: html with `{...}` expressions and `{#if}`-style blocks (see
// `brace_markup` in html.wat, dialect 0).
hl_svelte :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SVELTE)
	stream_root: bool
	h.live_entering = false
	lex_emit_leading_continuation(h)
	stream_root = checkpoint_begin(h)
	brace_markup(h, false)
	if stream_root {
		h.stream_depth = false
	}
}
