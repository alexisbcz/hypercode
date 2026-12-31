// Ported from pierre/packages/highlights/src/languages.wat (Apache-2.0)
#+private
package highlights

// 1 for the ECMAScript family, whose stream entries keep their own
// resumable machine instead of checkpointed lexer locals.
is_ecma_lang :: proc(lang: u32) -> bool {
	return lang == LANGUAGE_JAVASCRIPT || lang == LANGUAGE_JSX || lang == LANGUAGE_TYPESCRIPT ||
		lang == LANGUAGE_TSX || lang == LANGUAGE_TSRX
}

// Stream a chunk of an ECMAScript-family language through its resumable
// entry and return 1; return 0 without lexing for any other language.
ecma_stream_lang :: proc(h: ^Lexer, lang: u32, reset: bool) -> bool {
	if lang == LANGUAGE_JAVASCRIPT {
		hl_js_stream(h, reset)
		return true
	}
	if lang == LANGUAGE_JSX {
		hl_jsx_stream(h, reset)
		return true
	}
	if lang == LANGUAGE_TYPESCRIPT {
		hl_ts_stream(h, reset)
		return true
	}
	if lang == LANGUAGE_TSX {
		hl_tsx_stream(h, reset)
		return true
	}
	if lang == LANGUAGE_TSRX {
		hl_tsrx_stream(h, reset)
		return true
	}
	return false
}

// Resume a construct `lang`'s lexer left open at the previous chunk end:
// start tags and embedded regions first, then the modes owned by one
// language. Returns 1 when the construct consumed the whole range. Shared
// by the top-level stream and markdown fence bodies.
stream_resume_lang :: proc(h: ^Lexer, lang: u32) -> bool {
	// an HTTP or Hurl body bounds the regions and modes of its own lexer
	if (u32(h.stream_region_kind == 29) & (h.stream_region_started >> 3)) != 0 {
		return hurl_stream_resume(h)
	}
	if h.stream_region_kind == 29 {
		return http_stream_resume(h)
	}
	// a ShaderLab HLSL or GLSL body
	if h.stream_region_kind - 38 <= 1 {
		return shaderlab_stream_resume(h)
	}
	if lang == LANGUAGE_ERB && h.stream_region_kind - 26 <= 1 {
		return erb_stream_resume(h)
	}
	if h.stream_region_kind == 28 && (lang == LANGUAGE_HAML || lang == LANGUAGE_PUG) {
		return indent_stream_resume(h)
	}
	// Blade, Razor, Glimmer, Marko, and templ resume an open
	// script or style body in their own lexer: the body's end clears every
	// checkpoint, so they load state first
	if h.stream_region_kind != 0 && (lang == LANGUAGE_BLADE || lang == LANGUAGE_RAZOR || lang == LANGUAGE_GLIMMER_JS ||
		lang == LANGUAGE_GLIMMER_TS || lang == LANGUAGE_MARKO || lang == LANGUAGE_TEMPL) {
		highlight_lang(h, lang)
		return true
	}
	// Org (region kind 92) and Wikitext (93) resume an open source
	// block in their own lexer, which restores the body's own region kind first
	if lang == LANGUAGE_ORG && h.stream_region_kind == 92 || lang == LANGUAGE_WIKITEXT && h.stream_region_kind == 93 {
		highlight_lang(h, lang)
		return true
	}
	// PHP: an open HTML tag or body ends at the next `<?php`/`<?=`, and a Vue
	// HTML range at the next Vue construct, as in a whole buffer
	if lang == LANGUAGE_PHP && h.stream_region_kind != 0 || lang == LANGUAGE_VUE && h.stream_region_kind == 9 {
		open := php_find_open(h, h.ptr) if lang == LANGUAGE_PHP else vue_range_end(h, h.ptr)
		if open < h.end {
			save_end := h.end
			h.end = open
			open = u32(stream_resume_any_region(h))
			h.end = save_end
			if open != 0 {
				h.stream_region_kind = 0
				stream_clear_embedded(h)
			}
			return false
		}
	}
	// an open start-tag (kinds 9-13) or embedded region
	if h.stream_region_kind != 0 {
		return stream_resume_any_region(h)
	}
	if lang == LANGUAGE_PYTHON || lang == LANGUAGE_MOJO {
		return py_stream_resume(h)
	}
	if lang == LANGUAGE_PHP {
		return php_stream_resume(h)
	}
	if lang == LANGUAGE_HACK {
		return hack_stream_resume(h)
	}
	if lang == LANGUAGE_MARKDOWN || lang == LANGUAGE_MDX {
		return markdown_stream_resume(h)
	}
	if lang == LANGUAGE_YAML && h.stream_mode == 11 {
		return yaml_stream_resume(h)
	}
	if lang == LANGUAGE_SHELLSCRIPT && h.stream_mode == 12 {
		return bash_stream_resume(h)
	}
	if lang == LANGUAGE_TOML && h.stream_mode == 13 {
		return toml_stream_resume(h)
	}
	if lang == LANGUAGE_ODIN && h.stream_mode == 23 {
		return odin_stream_resume_triple(h)
	}
	if lang == LANGUAGE_GROQ && h.stream_mode == 16 {
		return groq_stream_resume(h)
	}
	return false
}
