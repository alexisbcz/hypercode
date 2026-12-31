// Ported from pierre/packages/highlights/src/langs/gdscript.wat (Apache-2.0)
#+private
package highlights

gd_types := Keyword_Table{groups = {
	{TOKEN_TYPE_BUILTIN,
		"void bool int float String StringName NodePath Vector2 Vector3 Vector4 Rect2 Rect2i " +
		"Transform2D Plane Quaternion AABB Basis Projection Color RID Object Callable Signal " +
		"Dictionary Array Variant"},
}}

@(init, private = "file")
gd_types_init :: proc "contextless" () {
	keyword_table_init(&gd_types)
}

gd_packed_words := Keyword_Table{groups = {
	{TOKEN_TYPE_BUILTIN, "Byte Int32 Int64 Float32 Float64 String Vector2 Vector3 Vector4 Color"},
}}

@(init, private = "file")
gd_packed_words_init :: proc "contextless" () {
	keyword_table_init(&gd_packed_words)
}

gd_words := Keyword_Table{groups = {
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null PI TAU INF NAN"},
	{TOKEN_VARIABLE_SPECIAL, "self super"},
	{TOKEN_KEYWORD_OPERATOR, "and or not in is as"},
	{TOKEN_KEYWORD_CONTROL, "if elif else for while match when break continue pass return await yield breakpoint"},
	{TOKEN_KEYWORD_DECLARATION, "var const"},
	{TOKEN_KEYWORD_DECLARATION + 256, "func signal"},
	{TOKEN_KEYWORD_DECLARATION + 512, "class class_name enum"},
	{TOKEN_KEYWORD, "extends static"},
	{TOKEN_FUNCTION, "preload assert"},
}}

@(init, private = "file")
gd_words_init :: proc "contextless" () {
	keyword_table_init(&gd_words)
}

// Match the type families whose equal-length names collide in the keyword hash.
gd_type_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	rhs := rhs
	length := rhs - lhs
	if length == 8 && match_at(h, lhs, "Vector") && byte_at(h, lhs + 7) == 'i' {
		rhs -= 1
	}
	if length == 11 && match_at(h, lhs, "Transform3D") {
		return TOKEN_TYPE_BUILTIN
	}
	if length >= 15 && match_at(h, lhs, "Packed") && match_at(h, rhs - 5, "Array") {
		return keyword_value(h, &gd_packed_words, lhs + 6, rhs - 5)
	}
	return keyword_value(h, &gd_types, lhs, rhs)
}

// Saved when a chunk ends and loaded when the next one starts.
Gdscript_Carry :: struct #packed {
	decl, quote: u32,
	member, operand: bool,
}

// Saved when the main loop stops inside a long line.
Gdscript_Locals :: struct #packed {
	decl, quote: u32,
	member, operand, stream_root: bool,
}

hl_gdscript :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GDSCRIPT)
	decl: u32
	member, operand: bool
	quote: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Gdscript_Locals)^
		decl = saved.decl
		member = saved.member
		operand = saved.operand
		quote = saved.quote
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.gdscript
			decl = saved.decl
			member = saved.member
			operand = saved.operand
			quote = saved.quote
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Gdscript_Locals)^ = {decl = decl, member = member, operand = operand, quote = quote,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		triple: u32
		string_block: {
			if quote != 0 {
				break string_block
			}
			scan_whitespace(h)
			if lex_gap_has_break(h, lhs, h.ptr) {
				operand = false
				decl = 0
			}
			emit_gap(h, lhs, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, h.ptr)
			n := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
			if c == '#' {
				lex_line_comment(h, 1, TOKEN_COMMENT_DOC if n == '#' else TOKEN_COMMENT)
				continue
			}
			raw := c == 'r'
			if (n == '"' || n == '\'') && (in_set(c, {'$', '&', '^', 'r'}) || !operand && c == '%') {
				h.ptr += 1
				c = n
			}
			if c == '"' || c == '\'' {
				triple = u32(h.ptr + 2 < h.end && byte_at(h, h.ptr + 1) == c && byte_at(h, h.ptr + 2) == c)
				// the open string: its quote, bit 8 raw, bit 9 triple-quoted
				quote = c | ((u32(raw) << 8) | (triple << 9))
				h.ptr += (3 if triple != 0 else 1)
				break string_block
			}
			if c == '@' {
				h.ptr += 1
				lex_scan_ident(h)
				emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
				continue
			}
			if !operand && is_ident_start(n) if c == '%' else c == '$' {
				h.ptr += 1
				lex_scan_ident(h)
				for h.ptr < h.end {
					if byte_at(h, h.ptr) != '/' {
						break
					}
					h.ptr += 1
					lex_scan_ident(h)
				}
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
				operand = true
				member = false
				continue
			}
			if is_digit(c) || c == '.' && is_digit(n) {
				lex_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				operand = true
				member = false
				continue
			}
			hl: u32
			// `$` took the node path above
			if c >= 0x80 || is_letter(c) || c == '_' {
				lex_scan_ident(h)
				p := lex_skip_space_at(h, h.ptr)
				n = u32(p < h.end && byte_at(h, p) == '(')
				group := keyword_value(h, &gd_words, lhs, h.ptr)
				hl = group & 255
				if i32(group) < 0 {
					hl = gd_type_hl(h, lhs, h.ptr)
					if i32(hl) < 0 {
						hl = TOKEN_VARIABLE
						if lex_is_const_case(h, lhs, h.ptr) {
							hl = TOKEN_CONSTANT
						} else if is_upper(c) {
							hl = TOKEN_TYPE
						} else if n != 0 {
							hl = TOKEN_FUNCTION
						}
					}
				}
				if decl != 0 {
					hl = TOKEN_FUNCTION_DEFINITION if decl == 1 else TOKEN_TYPE
				}
				if member {
					hl = TOKEN_FUNCTION_METHOD if n != 0 else TOKEN_PROPERTY
				}
				emit(h, hl, lhs, h.ptr)
				decl = group >> 8 if hl == TOKEN_KEYWORD_DECLARATION else 0
				member = false
				operand = hl != TOKEN_KEYWORD_OPERATOR && hl != TOKEN_KEYWORD_CONTROL && hl != TOKEN_KEYWORD_DECLARATION
				continue
			}
			h.ptr += 1
			hl = TOKEN_OPERATOR
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				hl = TOKEN_PUNCTUATION_BRACKET
			} else if in_set(c, {',', '.', ':', ';'}) {
				hl = TOKEN_PUNCTUATION_DELIMITER
			}
			if c == ':' && n == '=' {
				h.ptr += 1
				hl = TOKEN_OPERATOR
			}
			emit(h, hl, lhs, h.ptr)
			operand = in_set(c, {')', ']', '}'})
			member = c == '.'
			decl = 0
			continue
		}
		triple = quote >> 9
		status := py_string_body(h, quote & 255, ((quote >> 8) & 1) != 0, 0, triple, triple, 6, lhs, 0)
		if status == 1 || triple == 0 && status != 2 {
			quote = 0
		}
		operand = true
		member = false
		decl = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.gdscript,
			Gdscript_Carry{decl = decl, member = member, operand = operand, quote = quote})
		h.stream_depth = false
	}
}
