// Ported from pierre/packages/highlights/src/langs/gdresource.wat (Apache-2.0)
#+private
package highlights

gd_resource_words := Keyword_Table{groups = {
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null nil inf nan"},
	{TOKEN_FUNCTION, "ExtResource SubResource Resource"},
	{TOKEN_TAG, "gd_scene gd_resource ext_resource sub_resource node connection editable resource"},
}}

@(init, private = "file")
gd_resource_words_init :: proc "contextless" () {
	keyword_table_init(&gd_resource_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Gdresource_Carry :: struct #packed {
	header: bool,
	quote: u32,
}

// Saved when the main loop stops inside a long line.
Gdresource_Locals :: struct #packed {
	header, stream_root: bool,
	quote: u32,
}

hl_gdresource :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GDRESOURCE)
	header: bool
	quote: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Gdresource_Locals)^
		header = saved.header
		quote = saved.quote
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.gdresource
			header = saved.header
			quote = saved.quote
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Gdresource_Locals)^ = {header = header, quote = quote, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		string_block: {
			if quote != 0 {
				break string_block
			}
			scan_whitespace(h)
			emit_gap(h, lhs, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, h.ptr)
			n := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
			if c == ';' {
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			if c == '&' && n == '"' {
				h.ptr += 1
				c = n
			}
			if c == '"' {
				quote = c
				h.ptr += 1
				break string_block
			}
			p: u32
			// TileSet keys such as `0:0/0/terrain = 1` must be checked before numbers.
			if is_digit(c) {
				if lex_line_byte_before(h, lhs) == 0 {
					for {
						lex_scan_ident(h)
						if h.ptr >= h.end {
							break
						}
						p = byte_at(h, h.ptr)
						if p != '/' && p != ':' {
							break
						}
						h.ptr += 1
					}
					p = lex_skip_space_at(h, h.ptr)
					if p < h.end && byte_at(h, p) == '=' {
						emit(h, TOKEN_PROPERTY, lhs, h.ptr)
						header = false
						continue
					}
					h.ptr = lhs
				}
			}
			if is_digit(c) || c == '.' && is_digit(n) {
				lex_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				header = false
				continue
			}
			hl: u32
			if is_ident_start(c) {
				lex_scan_ident(h)
				for h.ptr < h.end {
					if byte_at(h, h.ptr) != '/' {
						break
					}
					h.ptr += 1
					lex_scan_ident(h)
				}
				p = lex_skip_space_at(h, h.ptr)
				hl = keyword_value(h, &gd_resource_words, lhs, h.ptr)
				if hl == TOKEN_TAG && !header {
					hl = NONE
				}
				if i32(hl) < 0 {
					hl = gd_type_hl(h, lhs, h.ptr)
				}
				if i32(hl) < 0 {
					hl = TOKEN_TYPE if is_upper(c) else TOKEN_VARIABLE
				}
				if p < h.end && byte_at(h, p) == '=' {
					hl = TOKEN_PROPERTY
				}
				emit(h, hl, lhs, h.ptr)
				header = false
				continue
			}
			// Brackets inside values must not open section headers.
			header = false
			if c == '[' {
				header = lex_line_byte_before(h, lhs) == 0
			}
			hl = TOKEN_OPERATOR
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				hl = TOKEN_PUNCTUATION_BRACKET
			}
			if in_set(c, {',', '.', ':'}) {
				hl = TOKEN_PUNCTUATION_DELIMITER
			}
			h.ptr += 1
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if py_string_body(h, quote, false, 0, 0, 1, 6, lhs, 0) == 1 {
			quote = 0
		}
		header = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.gdresource, Gdresource_Carry{header = header, quote = quote})
		h.stream_depth = false
	}
}
