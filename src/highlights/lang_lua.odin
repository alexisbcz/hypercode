// Ported from pierre/packages/highlights/src/langs/lua.wat (Apache-2.0)
#+private
package highlights

// Each value is the word's token; `function` adds 256 to mark that the
// next name is a function definition. A miss is an ordinary name, which
// `hl_lua` may still promote to a call or a property.
lua_words := Keyword_Table{groups = {
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nil"},
	{TOKEN_KEYWORD_OPERATOR, "and not in or"},
	{TOKEN_KEYWORD_CONTROL, "do if end for else then break until while repeat elseif"},
	{TOKEN_KEYWORD_DECLARATION, "local"},
	{TOKEN_KEYWORD_DECLARATION + 256, "function"},
	{TOKEN_KEYWORD, "goto return"},
}}

@(init, private = "file")
lua_words_init :: proc "contextless" () {
	keyword_table_init(&lua_words)
}

lua_long :: proc(h: ^Lexer, prefix, hl: u32) -> u32 {
	eq: u32
	lhs := h.ptr
	bracket := h.ptr + prefix
	if bracket >= h.end {
		return 0
	}
	if byte_at(h, bracket) != '[' {
		return 0
	}
	p := bracket + 1
	for p < h.end {
		c := byte_at(h, p)
		if c != '=' {
			break
		}
		eq += 1
		p += 1
	}
	if p >= h.end || byte_at(h, p) != '[' {
		return 0
	}
	h.ptr = p + 1
	return lua_long_body(h, lhs, eq, hl)
}

lua_long_body :: proc(h: ^Lexer, lhs, eq, hl: u32) -> u32 {
	closed: bool
	for {
		h.ptr = lex_find_byte(h, h.ptr, ']')
		if h.ptr >= h.end {
			break
		}
		p := h.ptr + 1
		i: u32 = 0
		for i < eq {
			if p >= h.end {
				break
			}
			if byte_at(h, p) != '=' {
				break
			}
			i += 1
			p += 1
		}
		if i == eq && p < h.end && byte_at(h, p) == ']' {
			h.ptr = p + 1
			closed = true
			break
		}
		h.ptr += 1
	}
	emit(h, hl, lhs, h.ptr)
	return 0 if closed else eq + 1
}

// `skip` 1 resumes inside `\z` blanks, 2 after an escaped line break. Returns
// the quote while the string runs past `h.end` (plus 256 inside `\z` blanks), else 0.
lua_string_tail :: proc(h: ^Lexer, quote, skip, seg: u32) -> u32 {
	skip := skip
	seg := seg
	for {
		c: u32
		p: u32
		if skip == 0 {
			if h.ptr >= h.end {
				// take over the shared escaped-line-break resume so `\z` works after it
				if h.stream_mode == 2 {
					h.stream_mode = 0
					return quote
				}
				return 0
			}
			c = byte_at(h, h.ptr)
			if !is_newline(c) {
				return 0
			}
			p = h.ptr
			for p > seg {
				c = byte_at(h, p - 1)
				if !is_space(c) {
					break
				}
				p -= 1
			}
			if p - seg < 2 || !match_at(h, p - 2, "\\z") {
				return 0
			}
			p -= 2
			n: u32 = 0
			for p > seg {
				if byte_at(h, p - 1) != '\\' {
					break
				}
				n = n ~ 1
				p -= 1
			}
			if n != 0 {
				return 0
			}
		}
		if skip < 2 {
			p = h.ptr
			scan_whitespace(h)
			emit(h, TOKEN_STRING, p, h.ptr)
			if h.ptr >= h.end {
				return quote | 256
			}
		}
		seg = h.ptr
		c = lex_string_body(h, quote, 0, TOKEN_STRING, h.ptr)
		if c == 1 {
			return 0
		}
		if c == 2 {
			return quote
		}
		skip = 0
	}
	return 0
}

// Saved when a chunk ends and loaded when the next one starts.
Lua_Carry :: struct #packed {
	decl, member: bool,
	zq, long, long_hl: u32,
}

// Saved when the main loop stops inside a long line.
Lua_Locals :: struct #packed {
	decl, member, stream_root: bool,
	zq, long, long_hl: u32,
}

hl_lua :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_LUA)
	decl, member: bool
	// quote of a string left open after `\z` at a chunk end
	zq: u32
	long, long_hl: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Lua_Locals)^
		decl = saved.decl
		member = saved.member
		zq = saved.zq
		long = saved.long
		long_hl = saved.long_hl
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.lua
			decl = saved.decl
			member = saved.member
			zq = saved.zq
			long = saved.long
			long_hl = saved.long_hl
		}
		if long != 0 {
			long = lua_long_body(h, h.ptr, long - 1, long_hl)
		}
		if zq != 0 {
			zq = lua_string_tail(h, zq & 255, 2 - (zq >> 8), h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Lua_Locals)^ = {decl = decl, member = member, zq = zq, long = long, long_hl = long_hl,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, h.ptr)
		next := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		if c == '-' && next == '-' {
			long_hl = TOKEN_COMMENT
			long = lua_long(h, 2, long_hl)
			if h.ptr != lhs {
				continue
			}
			lex_line_comment(h, 2, TOKEN_COMMENT_DOC if h.ptr + 2 < h.end &&
				byte_at(h, h.ptr + 2) == '-' else TOKEN_COMMENT)
			continue
		}
		// a `#!` shebang line: Lua skips a first line starting with `#`, and
		// `#!` is never code anywhere else (`#` is length, and there is no
		// `!` operator), so no first-line tracking is needed
		if c == '#' && next == '!' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '"' || c == '\'' {
			lex_string(h, c, false, TOKEN_STRING)
			if byte_at(h, h.ptr - 1) != c {
				zq = lua_string_tail(h, c, 0, lhs)
			}
			decl = false
			member = false
			continue
		}
		if c == '[' {
			long_hl = TOKEN_STRING
			long = lua_long(h, 0, long_hl)
			if h.ptr != lhs {
				decl = false
				member = false
				continue
			}
		}
		if is_digit(c) || c == '.' && is_digit(next) {
			lex_scan_hex_number(h, false)
			lex_decimal_exponent_after_dot(h, lhs)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			decl = false
			member = false
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			group := keyword_value(h, &lua_words, lhs, h.ptr)
			hl := TOKEN_VARIABLE if i32(group) < 0 else group & 255
			if decl {
				hl = TOKEN_FUNCTION_DEFINITION
				decl = false
			} else {
				p: u32
				if member {
					p = lex_skip_space_at(h, h.ptr)
					hl = TOKEN_FUNCTION_METHOD if p < h.end && byte_at(h, p) == '(' else TOKEN_PROPERTY
					member = false
				} else if hl == TOKEN_VARIABLE {
					p = lex_skip_space_at(h, h.ptr)
					if p < h.end && byte_at(h, p) == '(' {
						hl = TOKEN_FUNCTION
					}
				}
			}
			// `function` opens a definition; the token test keeps a `function`
			// that was itself captured as a definition from opening another one
			if hl == TOKEN_KEYWORD_DECLARATION && i32(group) > 255 {
				decl = true
			}
			if lex_is_const_case(h, lhs, h.ptr) {
				if hl == TOKEN_VARIABLE {
					hl = TOKEN_CONSTANT
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if c == '.' || c == ':' {
			h.ptr += 1
			if h.ptr < h.end && byte_at(h, h.ptr) == c {
				h.ptr += 1
				if c == '.' && h.ptr < h.end && byte_at(h, h.ptr) == '.' {
					h.ptr += 1
				}
				emit(h, TOKEN_OPERATOR if c == '.' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = false
			} else {
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = true
			}
			decl = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			decl = false
			member = false
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			decl = false
			member = false
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_OPERATOR, lhs, h.ptr)
		decl = false
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.lua,
			Lua_Carry{decl = decl, member = member, zq = zq, long = long, long_hl = long_hl})
		h.stream_depth = false
	}
}
