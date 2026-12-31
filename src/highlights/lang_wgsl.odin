// Ported from pierre/packages/highlights/src/langs/wgsl.wat (Apache-2.0)
#+private
package highlights

// Each group's value is its token, with the next-name capture of the
// declaration groups in the high byte (see `wgsl_word_hl`). The vector,
// matrix, and texture families are prefix checks in `wgsl_type_hl`: `mat2x2`
// and `mat3x2` share every hash feature the table can use.
wgsl_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL, "if for case else loop break while return switch default discard continue continuing"},
	// 2: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "alias struct"},
	// 4: declaration
	{TOKEN_KEYWORD_DECLARATION, "let var const enable override requires diagnostic const_assert"},
	// 5: address spaces and access modes
	{TOKEN_KEYWORD, "read write private storage uniform function workgroup read_write"},
	// 6: built-in types without a family suffix
	{TOKEN_TYPE_BUILTIN, "ptr f16 f32 i32 u32 bool array atomic sampler sampler_comparison"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
wgsl_words_init :: proc "contextless" () {
	keyword_table_init(&wgsl_words)
}

wgsl_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// The built-in type families the table cannot hold: `vec2`..`vec4` with
// an optional `f`/`i`/`u`/`h` suffix, `mat2x2`..`mat4x4` with an optional
// `f`/`h` suffix, and every `texture_` type. Returns type.builtin or none.
wgsl_type_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	rhs := rhs
	length := rhs - lhs
	if length < 4 {
		return TOKEN_NONE
	}
	// the wide loads stay inside the input slack
	if length >= 9 && match_at(h, lhs, "texture_") {
		return TOKEN_TYPE_BUILTIN
	}
	w := load32(h, lhs) & 0xffffff
	c := byte_at(h, rhs - 1)
	// an element suffix letter is dropped before the digit check
	if c == 'f' || c == 'h' || w == pack32("vec") && (c == 'i' || c == 'u') {
		rhs -= 1
		length -= 1
	}
	if byte_at(h, rhs - 1) - '2' > 2 {
		return TOKEN_NONE
	}
	if length == 4 && w == pack32("vec") {
		return TOKEN_TYPE_BUILTIN
	}
	if length == 6 && w == pack32("mat") && byte_at(h, lhs + 3) - '2' <= 2 && byte_at(h, lhs + 4) == 'x' {
		return TOKEN_TYPE_BUILTIN
	}
	return TOKEN_NONE
}

// Token in the low byte; the high byte selects the next-name capture:
// 1=function, 2=type. -1 means an ordinary identifier.
wgsl_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	g := keyword_value(h, &wgsl_words, lhs, rhs)
	if i32(g) < 0 {
		g = wgsl_type_hl(h, lhs, rhs)
		return g if g != 0 else NONE
	}
	return g
}

wgsl_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Wgsl_Carry :: struct #packed {
	expect: u32,
	member: bool,
}

// Saved when the main loop stops inside a long line.
Wgsl_Locals :: struct #packed {
	expect: u32,
	member, stream_root: bool,
}

// `expect` is the pending next-name capture from `wgsl_word_hl` and `member`
// is 1 after `.`. WGSL has no string literals, so the loop needs no body
// state beyond these.
hl_wgsl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_WGSL)
	expect: u32
	member, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Wgsl_Locals)^
		expect = saved.expect
		member = saved.member
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.wgsl
			expect = saved.expect
			member = saved.member
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Wgsl_Locals)^ = {expect = expect, member = member, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := wgsl_byte(h, h.ptr + 1)
		c3 := wgsl_byte(h, h.ptr + 2)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' || c3 == '!' else TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			// WGSL block comments nest
			lex_nested_block_comment(h, pack32("/*"), pack32("*/"), TOKEN_COMMENT_DOC if c3 == '*' ||
				c3 == '!' else TOKEN_COMMENT)
			continue
		}
		// `@vertex`, `@location(0)`: the attribute name; its arguments are code
		if c == '@' && is_ident_start(c2) {
			h.ptr += 1
			lex_scan_ident(h)
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			member = false
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			kind := wgsl_word_hl(h, lhs, rhs)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				expect = kind >> 8
			} else {
				p := lex_skip_space_at(h, rhs)
				if expect != 0 {
					hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE
					expect = 0
				} else if wgsl_byte(h, p) == '(' {
					// `Foo(` constructs a struct; `.length(` calls a method
					if member {
						hl = TOKEN_FUNCTION_METHOD
					} else {
						hl = TOKEN_TYPE if is_upper(byte_at(h, lhs)) else TOKEN_FUNCTION
					}
				} else if member {
					hl = TOKEN_PROPERTY
				} else if lex_is_const_case(h, lhs, rhs) {
					hl = TOKEN_CONSTANT
				} else {
					hl = TOKEN_TYPE if is_upper(byte_at(h, lhs)) else TOKEN_VARIABLE
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_hex_number(h, false)
			if byte_in_range(h, h.ptr) == '.' {
				c = byte_in_range(h, h.ptr + 1)
				if !is_ident_continue(c) || (c | ' ') - 'e' <= 1 || (c | ' ') == 'h' || (c | ' ') == 'l' {
					h.ptr += 1
					lex_scan_number_body(h, false)
				}
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = false
			expect = 0
			continue
		}
		if in_set(c, {',', ':', ';'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			expect = 0
			continue
		}
		if c == '.' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = true
			continue
		}
		if wgsl_is_op(c) {
			h.ptr += 1
			if c == '-' && c2 == '>' {
				h.ptr += 1
			} else if c2 == '=' || c == c2 && in_set(c, {'&', '+', '-', '<', '>', '|'}) {
				h.ptr += 1
				if (c == '<' || c == '>') && wgsl_byte(h, h.ptr) == '=' {
					h.ptr += 1
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.wgsl, Wgsl_Carry{expect = expect, member = member})
		h.stream_depth = false
	}
}
