// Ported from pierre/packages/highlights/src/langs/shaderlab.wat (Apache-2.0)
#+private
package highlights

// ShaderLab ignores case, so words are looked up lowercased. Structure
// blocks are declarations, render-state and other commands keywords,
// property types built-in types, and command values built-in constants.
// `2D`, `3D`, and `2DArray` start with a digit and are matched as numbers.
// `shaderlab_word_hl` strips the `OneMinus` of blend factors and matches
// `FailBack`, which shares hash features with `Fallback`.
shaderlab_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION,
		"pass shader category fallback grabpass usepass subshader properties dependency " +
		"customeditor"},
	{TOKEN_KEYWORD,
		"lod fog ref cull comp fail name tags bind zfail zclip ztest blend zwrite offset blendop " +
		"combine stencil lighting material passback readmask compback alphatest colormask " +
		"passfront failfront compfront writemask zfailback settexture zfailfront alphatomask " +
		"conservative bindchannels"},
	{TOKEN_TYPE_BUILTIN, "any int cube color float range vector integer cubearray"},
	{TOKEN_CONSTANT_BUILTIN,
		"on add max min off one sub back keep less zero equal front never always invert revsub " +
		"gequal lequal decrsat greater incrsat replace decrwrap dstcolor dstalpha incrwrap " +
		"notequal srcalpha srccolor"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
shaderlab_words_init :: proc "contextless" () {
	keyword_table_init(&shaderlab_words)
}

// The lowercased word's token, or -1.
shaderlab_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	p := LOWER_SCRATCH
	if n == 8 {
		if match_at(h, p, "failback") {
			return TOKEN_KEYWORD
		}
	}
	if n > 8 && match_at(h, p, "oneminus") {
		p += 8
		n -= 8
	}
	return keyword_value(h, &shaderlab_words, p, p + n)
}

// 38 for `CGPROGRAM`, `CGINCLUDE`, `HLSLPROGRAM`, and `HLSLINCLUDE`, whose
// bodies are HLSL; 39 for `GLSLPROGRAM` and `GLSLINCLUDE`; 0 otherwise.
// Unlike ShaderLab words, these are uppercase only.
shaderlab_opener :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := rhs - lhs
	if n != 9 && n != 11 {
		return 0
	}
	tail := load64(h, rhs - 7) & 0x00ffffffffffffff
	if tail != pack64("PROGRAM") && tail != pack64("INCLUDE") {
		return 0
	}
	if n == 9 {
		return 38 if match_at(h, lhs, "CG") else 0
	}
	if match_at(h, lhs, "HLSL") {
		return 38
	}
	return 39 if match_at(h, lhs, "GLSL") else 0
}

// The first whole word `ENDCG`, `ENDHLSL`, or `ENDGLSL` at or after `p`, or
// `h.end`. Any of them closes a body, as the text search a reader does.
shaderlab_body_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		p = lex_find_byte(h, p, 'E')
		if p >= h.end {
			break
		}
		// the wide load stays inside the input slack
		w := load64(h, p) & 0x00ffffffffffffff
		n: u32 = 5 if (w & 0xffffffffff) == pack64("ENDCG") else (7 if w == pack64("ENDHLSL") ||
			w == pack64("ENDGLSL") else 0)
		if n != 0 && p + n <= h.end {
			if !is_ident_continue(byte_in_range(h, p + n)) && (p <= h.src_base ||
				!is_ident_continue(byte_at(h, p - 1))) {
				return p
			}
		}
		p += 1
	}
	return h.end
}

// Lex an embedded body from `h.ptr` to its closer with the HLSL (region 38)
// or GLSL (39) lexer, then emit the closer. The body lexer runs as a stream
// root, so its locals carry across chunks; a body still open at the chunk
// end saves its region, and `resume` continues it in the next chunk.
shaderlab_body :: proc(h: ^Lexer, kind: u32, resume: bool) {
	close := shaderlab_body_end(h, h.ptr)
	save := h.end
	depth := h.stream_depth
	reset := h.stream_reset
	h.end = close
	h.stream_depth = false
	h.stream_reset = !resume
	h.stream_region_kind = 0
	run: {
		if resume {
			if stream_resume_common(h) {
				break run
			}
		}
		if kind == 38 {
			hl_hlsl(h)
		} else {
			hl_glsl_impl(h, false)
		}
	}
	h.stream_depth = depth
	h.stream_reset = reset
	h.end = save
	h.ptr = close
	if close < h.end {
		scan_ident_run(h, '_')
		emit(h, TOKEN_KEYWORD, close, h.ptr)
		// WARNING: the finished body's mode and locals would keep live line
		// states after it apart; ShaderLab itself keeps no state
		if h.streaming {
			h.stream_mode = 0
			stream_clear_checkpoints(h)
		}
	} else {
		stream_set_region(h, kind)
	}
}

shaderlab_stream_resume :: proc(h: ^Lexer) -> bool {
	shaderlab_body(h, h.stream_region_kind, true)
	return h.ptr >= h.end
}

// Saved when the main loop stops inside a long line.
Shaderlab_Locals :: struct #packed {
	attr: u32,
	stream_root: bool,
}

// `attr`: 1 right after the `[` of an attribute list such as `[HideInInspector]`,
// 2 inside it, 3 right after its `]`, where another list may follow. A `[`
// elsewhere, as in `Cull [_Cull]`, references a property. It resets at line
// breaks, which every chunk starts after, so no state carries across chunks.
hl_shaderlab :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SHADERLAB)
	hl, attr: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Shaderlab_Locals)^
		attr = saved.attr
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		attr = 0
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Shaderlab_Locals)^ = {attr = attr, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			attr = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '[' {
			attr = u32(lex_line_byte_before(h, lhs) == 0 || attr == 3)
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if attr == 3 {
			attr = 0
		}
		if c == '/' {
			if c2 == '/' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			if c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT)
				continue
			}
		}
		if c == '"' {
			// ShaderLab strings have no escapes
			lex_raw_string(h, '"', false, TOKEN_STRING)
			continue
		}
		// numbers, and the `2D`, `3D`, and `2DArray` texture types
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_TYPE_BUILTIN if c - '2' <= 1 && (c2 | ' ') == 'd' else TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			n := shaderlab_opener(h, lhs, rhs)
			if n != 0 {
				emit(h, TOKEN_KEYWORD, lhs, rhs)
				shaderlab_body(h, n, false)
				continue
			}
			classified: {
				if attr == 1 {
					hl = TOKEN_ATTRIBUTE
					attr = 2
					break classified
				}
				hl = shaderlab_word_hl(h, lhs, rhs)
				if i32(hl) >= 0 {
					break classified
				}
				// `ColorMask` channels: one to four of R, G, B, and A
				hl = TOKEN_CONSTANT_BUILTIN
				if rhs - lhs <= 4 {
					n = lhs
					for {
						if n >= rhs {
							break classified
						}
						c = byte_at(h, n)
						if !in_set(c, {'A', 'B', 'G', 'R'}) {
							break
						}
						n += 1
					}
				}
				// a property declaration: `_MainTex ("Texture", 2D) = "white" {}`
				if byte_in_range(h, lex_skip_space_at(h, rhs)) == '(' {
					hl = TOKEN_PROPERTY
					break classified
				}
				hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == ']' {
				attr = 3 if attr != 0 else 0
			}
		}
		if in_set(c, {',', '.', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
		}
		if hl == 0 {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}
