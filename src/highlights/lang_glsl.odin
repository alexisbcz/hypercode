// Ported from pierre/packages/highlights/src/langs/glsl.wat (Apache-2.0)
#+private
package highlights

// Exact keyword words live in a shared perfect-hash table; the families with
// open-ended dimensional suffixes stay as prefix checks below, and the few
// words the table hash cannot separate get direct compares in `glsl_word_hl`.
// Group order is the dispatch order in `glsl_word_hl`.
glsl_words := Keyword_Table{groups = {
	// 1: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 2: control flow, including the ray-tracing control statements
	{TOKEN_KEYWORD_CONTROL,
		"break case continue default do else for if return switch while discard demote " +
		"terminateInvocation terminateRayNV ignoreIntersectionEXT ignoreIntersectionNV"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION, "struct"},
	// 4: scalar, extension scalar and opaque built-in types
	{TOKEN_TYPE_BUILTIN,
		"void bool int uint float double atomic_uint int8_t uint8_t subpassInput isubpassInput " +
		"usubpassInput accelerationStructureEXT rayQueryEXT"},
	// 5: storage, interpolation, precision and extension qualifiers
	{TOKEN_KEYWORD,
		"const in out inout uniform shared attribute varying buffer coherent volatile restrict " +
		"readonly writeonly layout centroid flat smooth noperspective patch sample invariant " +
		"precise highp mediump lowp precision subroutine rayPayloadEXT rayPayloadInEXT " +
		"hitAttributeEXT callableDataEXT callableDataInEXT shaderRecordEXT rayPayloadNV " +
		"rayPayloadInNV hitAttributeNV callableDataNV callableDataInNV shaderRecordNV require " +
		"enable warn disable typedef enum union"},
}}

@(init, private = "file")
glsl_words_init :: proc "contextless" () {
	keyword_table_init(&glsl_words)
}

// Keep mode names out of this table: `sky` and `fog` also name functions.
// The +256 flag starts a mode list in `hl_glsl_impl`.
gd_shader_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD + 256, "shader_type render_mode"},
	{TOKEN_KEYWORD,
		"group_uniforms global instance const in out inout uniform varying flat smooth lowp " +
		"mediump highp"},
	{TOKEN_ATTRIBUTE,
		"source_color hint_range hint_enum hint_normal hint_default_white hint_default_black " +
		"hint_default_transparent hint_anisotropy hint_roughness_r hint_roughness_g " +
		"hint_roughness_b hint_roughness_a hint_roughness_normal hint_screen_texture " +
		"hint_normal_roughness_texture filter_nearest filter_linear filter_nearest_mipmap " +
		"filter_linear_mipmap repeat_enable repeat_disable"},
	{TOKEN_VARIABLE_SPECIAL,
		"TIME VIEWPORT_SIZE FRAGCOORD VERTEX NORMAL TANGENT BINORMAL POSITION UV UV2 COLOR " +
		"POINT_SIZE POINT_COORD INSTANCE_ID INSTANCE_CUSTOM MODEL_MATRIX VIEW_MATRIX " +
		"PROJECTION_MATRIX INV_VIEW_MATRIX INV_PROJECTION_MATRIX MODELVIEW_MATRIX " +
		"MODEL_NORMAL_MATRIX ALBEDO ALPHA METALLIC ROUGHNESS SPECULAR EMISSION NORMAL_MAP " +
		"NORMAL_MAP_DEPTH AO DEPTH SCREEN_UV TEXTURE TEXTURE_PIXEL_SIZE SCREEN_PIXEL_SIZE LIGHT " +
		"LIGHT_COLOR LIGHT_ENERGY ATTENUATION DIFFUSE_LIGHT SPECULAR_LIGHT VELOCITY ACTIVE RESTART " +
		"CUSTOM TRANSFORM LIFETIME DELTA NUMBER INDEX EYEDIR SKY_COORDS DENSITY"},
	{TOKEN_CONSTANT_BUILTIN, "PI TAU"},
}}

@(init, private = "file")
gd_shader_words_init :: proc "contextless" () {
	keyword_table_init(&gd_shader_words)
}

glsl_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	w: u32
	g := keyword_value(h, &glsl_words, lhs, rhs)
	if g != NONE {
		return g
	}
	length := rhs - lhs
	// The table hash mixes only the first two bytes, last byte and length, so
	// intN_t/uintN_t/floatN_t collide within each family for N of 16/32/64;
	// match the width tail plus the length-keyed stem exactly instead.
	if length >= 7 {
		w = load32(h, rhs - 4)
		if (w == pack32("16_t") || w == pack32("32_t") ||
			w == pack32("64_t")) && (length == 7 && match_at(h, lhs, "int") ||
				length == 8 && match_at(h, lhs, "uint") ||
			length == 9 && match_at(h, lhs, "float")) {
			return TOKEN_TYPE_BUILTIN
		}
	}
	// terminateRayEXT shares its low hash bits with layout, so no table
	// geometry can hold both; keep the rare one as a direct compare.
	if length == 15 && match_at(h, lhs, "terminateRayEXT") {
		return TOKEN_KEYWORD_CONTROL
	}
	// vecN/matN, their typed forms, and rectangular matrices.
	last := byte_at(h, rhs - 1)
	if last - '2' <= 2 {
		if length == 4 {
			w = load32(h, lhs) & 0xffffff
			if w == pack32("vec") || w == pack32("mat") {
				return TOKEN_TYPE_BUILTIN
			}
		}
		if length == 5 {
			w = load32(h, lhs)
			if w == pack32("bvec") || w == pack32("ivec") || w == pack32("uvec") || w == pack32("dvec") ||
				w == pack32("dmat") {
				return TOKEN_TYPE_BUILTIN
			}
		}
		if length == 6 && match_at(h, lhs, "mat") && byte_at(h, lhs + 3) - '2' <= 2 && byte_at(h, lhs + 4) == 'x' {
			return TOKEN_TYPE_BUILTIN
		}
		if length == 7 && match_at(h, lhs, "dmat") && byte_at(h, lhs + 4) - '2' <= 2 && byte_at(h, lhs + 5) == 'x' {
			return TOKEN_TYPE_BUILTIN
		}
	}
	// Opaque sampler/image/texture families have many dimensional suffixes,
	// and all but coopmat an optional `i`/`u` element prefix: `w` is that
	// prefix's length and `x` the next seven bytes. Bare `texture` is a
	// function, so that family needs a suffix byte whatever the prefix.
	w = u32(byte_at(h, lhs) == 'i' || byte_at(h, lhs) == 'u')
	x := load64(h, lhs + w) & 0x00ffffffffffffff
	if length - w >= 7 && (x == pack64("sampler") || w == 0 && x == pack64("coopmat")) ||
		length >= 8 && x == pack64("texture") ||
		(w & u32(length >= 5 && match_at(h, lhs, "image") ||
			length >= 6 && (x & 0x000000ffffffffff) == pack64("image"))) != 0 {
		return TOKEN_TYPE_BUILTIN
	}
	return TOKEN_NONE
}

hl_glsl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GLSL)
	hl_glsl_impl(h, false)
}

// Saved when a chunk ends and loaded when the next one starts.
Glsl_Impl_Carry :: struct #packed {
	after_dot, want_type, include: bool,
	modes, str_cont: u32,
}

// Saved when the main loop stops inside a long line.
Glsl_Impl_Locals :: struct #packed {
	godot, after_dot, want_type, include, stream_root: bool,
	modes, str_cont: u32,
}

hl_glsl_impl :: proc(h: ^Lexer, godot: bool) {
	godot := godot
	after_dot, want_type, include: bool
	modes: u32
	// the quote of a string the previous chunk left open at an escaped line
	// break, or 0: it resumes with C escape rules (`lex_c_string_resume`)
	str_cont: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Glsl_Impl_Locals)^
		godot = saved.godot
		after_dot = saved.after_dot
		want_type = saved.want_type
		include = saved.include
		modes = saved.modes
		str_cont = saved.str_cont
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.glsl_impl
			after_dot = saved.after_dot
			want_type = saved.want_type
			include = saved.include
			modes = saved.modes
			str_cont = saved.str_cont
		}
		str_cont = lex_c_string_resume(h, str_cont)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Glsl_Impl_Locals)^ = {godot = godot, after_dot = after_dot, want_type = want_type,
				include = include, modes = modes, str_cont = str_cont, stream_root = stream_root}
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
		// `#directive`, with the whitespace before its name, is one preproc token.
		if c == '#' {
			h.ptr += 1
			for h.ptr < h.end {
				c = byte_at(h, h.ptr)
				if !is_blank(c) {
					break
				}
				h.ptr += 1
			}
			word := h.ptr
			lex_scan_ident(h)
			include = h.ptr - word == 7 && match_at(h, word, "include")
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			after_dot = false
			want_type = false
			modes = 0
			continue
		}
		// Angle-bracket include paths are strings, not comparison operators.
		if include && c == '<' {
			h.ptr += 1
			for h.ptr < h.end {
				c = byte_at(h, h.ptr)
				if c == '>' {
					h.ptr += 1
					break
				}
				if is_newline(c) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			include = false
			after_dot = false
			want_type = false
			continue
		}
		n: u32
		hl: u32
		// Comments; Doxygen `///`, `//!`, `/**` and `/*!` are doc comments.
		if c == '/' {
			n = byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
			if n == '/' {
				hl = TOKEN_COMMENT
				if h.ptr + 2 < h.end {
					n = byte_at(h, h.ptr + 2)
					if n == '/' || n == '!' {
						hl = TOKEN_COMMENT_DOC
					}
				}
				lex_line_comment(h, 2, hl)
				continue
			}
			if n == '*' {
				hl = TOKEN_COMMENT
				if h.ptr + 2 < h.end {
					n = byte_at(h, h.ptr + 2)
					if n == '*' || n == '!' {
						hl = TOKEN_COMMENT_DOC
					}
				}
				lex_block_comment(h, 2, hl)
				continue
			}
		}
		if modes != 0 {
			modes = u32(is_ident_start(c) || c == ',')
		}
		if c == '"' || c == '\'' {
			str_cont = lex_c_string(h, TOKEN_STRING)
			include = false
			after_dot = false
			want_type = false
			continue
		}
		// A dot begins a number only when a bounded lookahead sees a digit.
		if is_digit(c) || c == '.' && h.ptr + 1 < h.end && is_digit(byte_at(h, h.ptr + 1)) {
			lex_scan_hex_number(h, false)
			if byte_in_range(h, h.ptr) == '.' {
				c = byte_in_range(h, h.ptr + 1)
				if !is_ident_continue(c) || (c | ' ') - 'e' <= 1 || (c | ' ') == 'h' || (c | ' ') == 'l' {
					h.ptr += 1
					lex_scan_number_body(h, false)
				}
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			include = false
			after_dot = false
			want_type = false
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			hl = TOKEN_NONE
			p: u32
			if godot {
				if modes != 0 {
					hl = TOKEN_KEYWORD
				} else {
					p = keyword_value(h, &gd_shader_words, lhs, h.ptr)
					if i32(p) >= 0 {
						hl = p & 255
						modes = p >> 8
					} else {
						// The keyword table only supports lengths 2 through 31.
						length := h.ptr - lhs
						if length == 1 {
							if c == 'E' {
								hl = TOKEN_CONSTANT_BUILTIN
							}
						}
						if length == 18 {
							if match_at(h, lhs, "hint_depth_texture") {
								hl = TOKEN_ATTRIBUTE
							}
						}
						if length - 32 <= 1 {
							if match_at(h, h.ptr - 12, "_anisotropic") {
								if keyword_value(h, &gd_shader_words, lhs, h.ptr - 12) == TOKEN_ATTRIBUTE {
									hl = TOKEN_ATTRIBUTE
								}
							}
						}
					}
				}
			}
			if hl == TOKEN_NONE {
				hl = glsl_word_hl(h, lhs, h.ptr)
			}
			if hl == TOKEN_NONE {
				if want_type {
					hl = TOKEN_TYPE
				} else if h.ptr - lhs >= 3 && match_at(h, lhs, "gl_") {
					hl = TOKEN_VARIABLE_SPECIAL
				} else {
					p = lex_skip_space_at(h, h.ptr)
					if p < h.end && byte_at(h, p) == '(' {
						hl = TOKEN_FUNCTION_METHOD if after_dot else TOKEN_FUNCTION
					} else if after_dot {
						hl = TOKEN_PROPERTY
					} else if lex_is_const_case(h, lhs, h.ptr) {
						hl = TOKEN_CONSTANT
					} else if is_upper(byte_at(h, lhs)) {
						hl = TOKEN_TYPE
					} else {
						hl = TOKEN_VARIABLE
					}
				}
			}
			emit(h, hl, lhs, h.ptr)
			want_type = hl == TOKEN_KEYWORD_DECLARATION
			after_dot = false
			include = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			include = false
			after_dot = false
			want_type = false
			continue
		}
		if in_set(c, {',', '.', ':', ';'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			include = false
			after_dot = c == '.'
			want_type = false
			continue
		}
		// Longest useful GLSL/C operator (one to three bytes).
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '\\', '^', '|', '~'}) {
			h.ptr += 1
			if h.ptr < h.end {
				n = byte_at(h, h.ptr)
				if n == '=' || n == c && in_set(c, {'&', '+', '-', '<', '>', '|'}) {
					h.ptr += 1
					if (c == '<' || c == '>') && h.ptr < h.end && byte_at(h, h.ptr) == '=' {
						h.ptr += 1
					}
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			include = false
			after_dot = false
			want_type = false
			continue
		}
		// Invalid control bytes are rare; batch them instead of emitting bytewise.
		h.ptr += 1
		for h.ptr < h.end {
			c = byte_at(h, h.ptr)
			if c >= ' ' || c - 9 <= 4 {
				break
			}
			h.ptr += 1
		}
		emit(h, TOKEN_NONE, lhs, h.ptr)
		include = false
		after_dot = false
		want_type = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.glsl_impl,
			Glsl_Impl_Carry{after_dot = after_dot, want_type = want_type, include = include, modes = modes, str_cont = str_cont})
		h.stream_depth = false
	}
}
