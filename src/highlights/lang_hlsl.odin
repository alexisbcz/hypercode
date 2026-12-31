// Ported from pierre/packages/highlights/src/langs/hlsl.wat (Apache-2.0)
#+private
package highlights

// Each group's value is its token, with the next-name capture of the
// declaration groups in the high byte (see `hlsl_word_hl`). The scalar
// families with open-ended suffixes - `float4x4`, `min16float2`,
// `sampler2D`, `int16_t` - are prefix checks in `hlsl_type_hl`: their members
// share hash features the table cannot separate. The capitalized resource
// types such as `Texture2D` fall to the capitalization rule.
hlsl_words := Keyword_Table{groups = {
	// 1: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 2: control
	{TOKEN_KEYWORD_CONTROL, "if do for case else break while return switch default discard continue"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 256, "class struct cbuffer tbuffer typedef interface"},
	// 4: declaration, next name is a namespace
	{TOKEN_KEYWORD_DECLARATION + 512, "namespace"},
	// 5: scalar and opaque built-in types
	{TOKEN_TYPE_BUILTIN,
		"int bool half uint void dword float double string vector matrix sampler sampler_state " +
		"float16_t"},
	// 6: storage, interpolation, and layout qualifiers
	{TOKEN_KEYWORD,
		"in out pass const inout snorm unorm export inline linear sample shared static extern " +
		"precise uniform centroid register volatile technique row_major packoffset groupshared " +
		"column_major noperspective nointerpolation globallycoherent"},
	{TOKEN_VARIABLE_SPECIAL, "this"},
}}

@(init, private = "file")
hlsl_words_init :: proc "contextless" () {
	keyword_table_init(&hlsl_words)
}

// The built-in type families the table cannot hold, for a name that
// missed it: `int16_t`-style widths, `sampler2D`, `min16float`, and the
// vector and matrix suffixes `2`..`4` and `2x2`..`4x4` on any scalar.
// Returns type.builtin or none.
hlsl_type_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	length := rhs - lhs
	if length < 4 {
		return TOKEN_NONE
	}
	// the wide loads stay inside the input slack
	if length >= 7 && match_at(h, lhs, "sampler") {
		return TOKEN_TYPE_BUILTIN
	}
	w := load32(h, rhs - 4)
	if (w == pack32("16_t") || w == pack32("32_t") ||
		w == pack32("64_t")) && (length == 7 && match_at(h, lhs, "int") || length == 8 && match_at(h, lhs, "uint")) {
		return TOKEN_TYPE_BUILTIN
	}
	// `min10float`, `min12int`, `min16uint`, and their vector forms
	if match_at(h, lhs, "min1") {
		return TOKEN_TYPE_BUILTIN
	}
	// strip a `2`..`4` or `2x2`..`4x4` suffix and look the scalar stem up
	stem := rhs
	if byte_at(h, rhs - 1) - '1' <= 3 {
		stem = rhs - 1
		if byte_at(h, rhs - 2) == 'x' && byte_at(h, rhs - 3) - '1' <= 3 {
			stem = rhs - 3
		}
	}
	if stem == rhs {
		return TOKEN_NONE
	}
	if keyword_value(h, &hlsl_words, lhs, stem) == TOKEN_TYPE_BUILTIN {
		return TOKEN_TYPE_BUILTIN
	}
	return TOKEN_NONE
}

// Token in the low byte; the high byte selects the next-name capture:
// 1=type, 2=namespace. -1 means an ordinary identifier.
hlsl_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	g := keyword_value(h, &hlsl_words, lhs, rhs)
	if i32(g) < 0 {
		g = hlsl_type_hl(h, lhs, rhs)
		return g if g != 0 else NONE
	}
	return g
}

hlsl_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Hlsl_Carry :: struct #packed {
	expect, str_cont: u32,
	member, after_type, attr, line_head, include: bool,
}

// Saved when the main loop stops inside a long line.
Hlsl_Locals :: struct #packed {
	expect, str_cont: u32,
	member, after_type, attr, line_head, include, stream_root: bool,
}

// `expect` is the pending next-name capture from `hlsl_word_hl`. `after_type`
// is 1 right after a type and rides through the `<`, `>`, `[`, `]`, and
// `,` of a template or array type, so the name before a `(` after it is a
// function definition rather than a call. `member` is 1 after `.`, `->`,
// or `::`. `attr` is 1 inside a `[...]` that opened a line - `[unroll]`,
// `[numthreads(8, 8, 1)]` - whose names are attributes, and `line_head` is
// 1 until the first token of a line. `include` is 1 after `#include`, so
// an angle-bracket path lexes as a string. All are checkpointed.
hl_hlsl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HLSL)
	expect: u32
	member, after_type, attr, line_head, include: bool
	// the quote of a string the previous chunk left open at an escaped line
	// break, or 0: it resumes with C escape rules (`lex_c_string_resume`)
	str_cont: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Hlsl_Locals)^
		expect = saved.expect
		member = saved.member
		after_type = saved.after_type
		attr = saved.attr
		line_head = saved.line_head
		include = saved.include
		str_cont = saved.str_cont
		stream_root = saved.stream_root
	} else {
		line_head = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.hlsl
			expect = saved.expect
			member = saved.member
			after_type = saved.after_type
			attr = saved.attr
			line_head = saved.line_head
			include = saved.include
			str_cont = saved.str_cont
		}
		str_cont = lex_c_string_resume(h, str_cont)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Hlsl_Locals)^ = {expect = expect, member = member, after_type = after_type, attr = attr,
				line_head = line_head, include = include, str_cont = str_cont, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			line_head = true
			attr = false
			include = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		c3 := byte_in_range(h, h.ptr + 2)
		at_head := line_head
		line_head = false
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' || c3 == '!' else TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '!' ||
				c3 == '*' && byte_in_range(h, h.ptr + 3) != '/' else TOKEN_COMMENT)
			continue
		}
		p: u32
		// `#directive`, with the blanks before its name, is one preproc token
		if c == '#' {
			h.ptr = lex_skip_space_at(h, h.ptr + 1)
			p = h.ptr
			lex_scan_ident(h)
			include = h.ptr - p == 7 && match_at(h, p, "include")
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			member = false
			after_type = false
			continue
		}
		// an angle-bracket include path is a string, not two operators
		if include && c == '<' {
			h.ptr += 1
			for h.ptr < h.end {
				c = byte_at(h, h.ptr)
				if is_newline(c) {
					break
				}
				h.ptr += 1
				if c == '>' {
					break
				}
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			include = false
			continue
		}
		if c == '"' || c == '\'' {
			str_cont = lex_c_string(h, TOKEN_STRING)
			member = false
			after_type = false
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			p = lex_skip_space_at(h, rhs)
			kind := NONE if member else hlsl_word_hl(h, lhs, rhs)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				expect = kind >> 8
				after_type = hl == TOKEN_TYPE_BUILTIN
			} else if attr {
				hl = TOKEN_ATTRIBUTE
				after_type = false
			} else if expect != 0 {
				hl = TOKEN_TYPE if expect == 1 else TOKEN_NAMESPACE
				after_type = expect == 1
				expect = 0
			} else {
				// `SV_Position` and its kin are system-value semantics
				if match_at(h, lhs, "SV_") {
					hl = TOKEN_VARIABLE_SPECIAL
					after_type = false
				} else if member {
					hl = TOKEN_FUNCTION_METHOD if byte_in_range(h, p) == '(' else TOKEN_PROPERTY
					after_type = false
				} else if byte_in_range(h, p) == '(' {
					// after a type, `name(` declares a function;
					// elsewhere it calls one
					hl = TOKEN_FUNCTION_DEFINITION if after_type else TOKEN_FUNCTION
					after_type = false
				} else if lex_is_const_case(h, lhs, rhs) {
					hl = TOKEN_CONSTANT
					after_type = false
				} else {
					// A capitalized name is a type, except the
					// declarator right after one (`float4x4
					// ViewProj;`, D3D's PascalCase fields); a
					// name opening or continuing a template
					// argument list (`StructuredBuffer<Light>`)
					// stays a type.
					hl = TOKEN_TYPE if is_upper(byte_at(h, lhs)) else TOKEN_VARIABLE
					if after_type && hl == TOKEN_TYPE {
						c = lex_line_byte_before(h, lhs)
						if c != '<' && c != ',' {
							hl = TOKEN_VARIABLE
						}
					}
					after_type = hl == TOKEN_TYPE
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			if byte_in_range(h, h.ptr) == '.' {
				c = byte_in_range(h, h.ptr + 1)
				if !is_ident_continue(c) || (c | ' ') - 'e' <= 1 || (c | ' ') == 'h' || (c | ' ') == 'l' {
					h.ptr += 1
					lex_scan_number_body(h, false)
				}
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			after_type = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			// a bracket opening a line starts an attribute list
			if c == '[' {
				attr = at_head
			}
			if c == ']' {
				attr = false
			}
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = false
			// array brackets keep a type pending; the others end it along
			// with any declaration head
			if c != '[' && c != ']' {
				after_type = false
				expect = 0
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			expect = 0
			if c == ';' {
				after_type = false
			}
			continue
		}
		if c == ':' {
			h.ptr += (2 if c2 == ':' else 1)
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = c2 == ':'
			after_type = false
			continue
		}
		if c == '.' || c == '-' && c2 == '>' {
			h.ptr += (2 if c == '-' else 1)
			emit(h, TOKEN_OPERATOR if c == '-' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = true
			after_type = false
			continue
		}
		if hlsl_is_op(c) {
			h.ptr += 1
			if c2 == '=' || c == c2 && in_set(c, {'&', '+', '-', '<', '>', '|'}) {
				h.ptr += 1
				if (c == '<' || c == '>') && byte_in_range(h, h.ptr) == '=' {
					h.ptr += 1
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			// the angles of a template type keep it pending; any other
			// operator ends it
			if !lex_is_type_glue(h, lhs, h.ptr) {
				after_type = false
			}
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
		after_type = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.hlsl,
			Hlsl_Carry{expect = expect, member = member, after_type = after_type, attr = attr, line_head = line_head, include = include, str_cont = str_cont})
		h.stream_depth = false
	}
}
