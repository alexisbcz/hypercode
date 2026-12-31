// Ported from pierre/packages/highlights/src/embed.wat (Apache-2.0)
#+private
package highlights

embed_region_language :: proc(kind: u32) -> u32 {
	if kind == 1 {
		return LANGUAGE_JAVASCRIPT
	}
	if kind == 2 {
		return LANGUAGE_CSS
	}
	if kind == 4 {
		return LANGUAGE_YAML
	}
	if kind == 14 {
		return LANGUAGE_LESS
	}
	if kind == 15 {
		return LANGUAGE_SCSS
	}
	if kind == 16 {
		return LANGUAGE_SASS
	}
	if kind == 42 {
		return LANGUAGE_STYLUS
	}
	if kind == 17 {
		return LANGUAGE_TYPESCRIPT
	}
	if kind == 18 {
		return LANGUAGE_PLAIN
	}
	return LANGUAGE_TSX
}

// Clear what an embedded body leaves behind once it ends: the ECMAScript
// machine, the stream registers, the saved delimiter, and saved locals.
// The next body starts fresh, so this changes no output. It lets live line
// states after the body match again when an edit inside it changed them.
// A comment or string mode can carry a body to its end without running the
// body lexer, so its saved locals are cleared here, not when it returns.
// WARNING: this clears every lexer's saved locals. Hosts of embedded
// bodies keep none, except Markdown's `list_start`: an address in the
// current line that every LF resets.
stream_clear_embedded :: proc(h: ^Lexer) {
	ecma_reset(h)
	h.tsx_stream_expression_close = 0
	h.tsx_stream_expression_closed = false
	h.tsx_stream_expression_depth = 0
	h.stream_mode = 0
	h.stream_a = 0
	h.stream_b = 0
	h.stream_c = 0
	h.stream_hl = 0
	fill_bytes(h, DELIMITER, 0, 32)
	stream_clear_checkpoints(h)
}

stream_embed_range :: proc(h: ^Lexer, kind, from, to: u32) {
	language_scope(h, embed_region_language(kind))
	reset := h.stream_region_started == 0
	save_depth := h.stream_depth
	save_end := h.end
	save_reset := h.stream_reset
	h.stream_depth = false
	h.stream_reset = reset
	h.end = to
	h.ptr = from
	body_done: {
		// CSS and YAML use the common comment/string modes. Resume them only
		// after the region end is installed; ECMAScript owns its own machine.
		// Style bodies are kind 2 or, in a preprocessor dialect, 14-16 and 42.
		if !reset && (kind == 2 || kind >= 14 || kind == 4) && kind - 17 > 1 {
			if stream_resume_common(h) {
				break body_done
			}
		}
		if kind == 1 {
			hl_js_stream(h, reset)
		} else {
			if kind == 17 {
				hl_ts_stream(h, reset)
				break body_done
			}
			if kind == 18 {
				emit(h, TOKEN_NONE, from, to)
				break body_done
			}
			if kind == 2 || kind >= 14 {
				html_style_body(h, kind)
			} else if kind == 4 {
				// a block scalar left open by the previous chunk is a
				// yaml-owned mode that the top-level resume only checks
				// for yaml documents; resume it inside the range first
				if !reset && h.stream_mode == 11 {
					yaml_stream_resume(h)
				}
				hl_yaml(h)
			} else {
				hl_tsx_stream(h, reset)
			}
		}
	}
	h.end = save_end
	h.ptr = to
	h.stream_reset = save_reset
	h.stream_depth = save_depth
	h.stream_region_started = 1
}

// Resume the open stream region (`h.stream_region_kind` nonzero): a markup
// lexer's start tag (kinds 9-13) or an embedded body. Shared by the
// top-level stream and markdown fences.
stream_resume_any_region :: proc(h: ^Lexer) -> bool {
	kind := h.stream_region_kind
	if kind == 9 {
		return html_stream_resume_tag(h)
	}
	if (kind & ~u32(1)) == 60 {
		h.stream_region_kind = 0
		html_rcdata(h, kind)
		return h.ptr >= h.end
	}
	if kind == 10 {
		return xml_stream_resume_tag(h)
	}
	if kind == 11 {
		return vue_stream_resume_tag(h)
	}
	if (kind & ~u32(1)) == 12 {
		return brace_stream_resume_tag(h, kind == 13)
	}
	return stream_resume_region(h)
}

stream_resume_region :: proc(h: ^Lexer) -> bool {
	after: u32
	found: bool
	kind := h.stream_region_kind
	close := h.end
	p := h.ptr
	// Framework expression bodies (kinds 6-8): Vue uses `}}`; Astro, MDX,
	// and Svelte use `}`. The TSX lexer stops before the outer delimiter.
	// A Svelte or Astro expression inside a start tag kept the tag's state
	// in `h.stream_a`: the tag continues after the closer.
	if kind - 6 <= 2 {
		tag := h.stream_a
		close_len: u32 = 2 if kind == 6 else 1
		if !hl_tsx_expression_stream(h, false, close_len) {
			return true
		}
		close = h.ptr
		after = close + close_len
		emit(h, TOKEN_PUNCTUATION_SPECIAL if kind <= 7 else TOKEN_PUNCTUATION_BRACKET, close, after)
		h.ptr = after
		h.stream_region_kind = 0
		stream_clear_embedded(h)
		if tag != 0 {
			brace_tag_rest(h, tag, kind != 7)
			return h.ptr >= h.end
		}
		return false
	}
	// An MDX JSX tag (kind 5) can hold `>` in quotes, braces, or `=>`. The
	// TSX state tracks those across chunks, so its markup steps report
	// where the root tag ends.
	if kind == 5 {
		h.jsx_root_end = 1
		if jsx_root_done(h, jsx_top_mode(h)) {
			h.jsx_root_end = p
		} else {
			stream_embed_range(h, kind, p, close)
		}
		close = h.jsx_root_end
		h.jsx_root_end = 0
		if close == 1 {
			return true
		}
		h.ptr = close
		h.stream_region_kind = 0
		stream_clear_embedded(h)
		return false
	}
	if kind <= 2 || kind >= 14 {
		for {
			p = lex_find_byte(h, p, '<')
			if p >= h.end {
				break
			}
			if is_raw_text_close(h, p, 1 if kind - 17 <= 1 else kind) {
				close = p
				found = true
				break
			}
			p += 1
		}
	} else {
		for p < h.end {
			line_end := markdown_line_end(h, p)
			if line_end - p == 3 && match_at(h, p, "---") {
				close = p
				found = true
				break
			}
			p = markdown_after_line(h, line_end)
		}
	}
	stream_embed_range(h, kind, h.ptr, close)
	if !found {
		return true
	}
	h.ptr = close
	h.stream_region_kind = 0
	stream_clear_embedded(h)
	// front matter (kinds 3 and 4) ends with its `---` line
	if kind - 3 <= 1 {
		after = markdown_after_line(h, markdown_line_end(h, h.ptr))
		emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, after)
		h.ptr = after
	}
	return false
}
