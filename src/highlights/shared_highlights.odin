// Ported from pierre/packages/highlights/src/highlights.wat (Apache-2.0)
#+private
package highlights

// Lex one chunk of `lang` in streaming mode: resume any open multiline
// construct or embedded region, then continue with the language lexer.
// Shared by highlightStream and the live tokenizer's per-line runs.
stream_chunk :: proc(h: ^Lexer, lang: u32, reset: bool) {
	h.live_entering = true
	if ecma_stream_lang(h, lang, reset) {
		return
	}
	if h.live_suspended {
		highlight_lang(h, lang)
		return
	}
	h.live_entering = false
	// non-ecma lexers share the parameter-machine globals; the ecma stream
	// entries reset them in `hl_ecma_impl`
	if reset {
		sig_reset(h)
	}
	// An open Markdown fence resumes its body within the fence bounds.
	// `markdown_code_range` runs shared and language-specific resume hooks there.
	// Top-level hooks must not consume the body's saved mode.
	if (lang == LANGUAGE_MARKDOWN || lang == LANGUAGE_MDX) && markdown_fence_reg(h) != 0 {
		if markdown_stream_resume(h) {
			return
		}
		highlight_lang(h, lang)
		return
	}
	// Embedded regions bound their own open comments and strings before any
	// shared mode resumes, so a closer cannot be consumed by the body lexer.
	if h.stream_region_kind != 0 {
		if stream_resume_lang(h, lang) {
			return
		}
	}
	if stream_resume_common(h) {
		return
	}
	if stream_resume_lang(h, lang) {
		return
	}
	h.live_entering = true
	highlight_lang(h, lang)
}
