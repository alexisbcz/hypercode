// Ported from pierre/packages/highlights/src/langs/luau.wat (Apache-2.0)
#+private
package highlights

// Luau words that Lua lacks. +512: a keyword only before a name on the
// same line (`type Name`, `export type`), so `type(x)` stays a call; +1024:
// a builtin only inside a type, so `string.format` stays a library.
luau_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "continue"},
	{TOKEN_KEYWORD + 512, "export"},
	{TOKEN_KEYWORD_DECLARATION + 512, "type"},
	{TOKEN_TYPE_BUILTIN + 1024, "any never number string thread buffer vector boolean unknown"},
}}

@(init, private = "file")
luau_words_init :: proc "contextless" () {
	keyword_table_init(&luau_words)
}

// Scan the text of a Luau interpolated string from `h.ptr` (`seg`: its first
// unemitted byte) to the closing backtick or a `{` that opens an
// expression. Like a Lua string it stops at the line end. Returns 1 after
// a `{`.
luau_template :: proc(h: ^Lexer, seg, eol: u32) -> bool {
	seg := seg
	open: bool
	save_end := h.end
	h.end = eol
	for {
		h.ptr = scan_find3(h, h.ptr, '`', '\\', '{')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == '\\' {
			string_escape_at(h, seg)
			seg = h.ptr
			continue
		}
		open = c == '{'
		if open {
			emit(h, TOKEN_STRING, seg, h.ptr)
			seg = h.ptr
		}
		h.ptr += 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL if open else TOKEN_STRING, seg, h.ptr)
		seg = h.ptr
		break
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	h.end = save_end
	return open
}

// Saved when a chunk ends and loaded when the next one starts.
Luau_Carry :: struct #packed {
	decl, member: bool,
	type, interp, zq, long, long_hl: u32,
}

// Saved when the main loop stops inside a long line.
Luau_Locals :: struct #packed {
	decl, member, stream_root: bool,
	type, interp, zq, eol, long, long_hl: u32,
}

// Luau: the Lua loop plus types, interpolated strings, and attributes.
// WARNING: keep it apart from `hl_lua`; a shared dialect loop slowed Lua ~4%
// in V8. `type` is 0 outside a type annotation, else bit 0 is set, bit 1 marks a complete operand
// (`number`, `T>`), bit 2 a `type Name` alias that waits for its `=`, and
// bits 3+ count the brackets open inside the type. `interp` holds the brace
// depth of each open string interpolation, four bits per nesting level.
hl_luau :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_LUAU)
	decl, member: bool
	type, interp: u32
	// quote of a string left open after `\z` at a chunk end
	zq: u32
	// the line end that `luau_template` scans to, found once per line
	eol: u32
	long, long_hl: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Luau_Locals)^
		decl = saved.decl
		member = saved.member
		type = saved.type
		interp = saved.interp
		zq = saved.zq
		eol = saved.eol
		long = saved.long
		long_hl = saved.long_hl
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.luau
			decl = saved.decl
			member = saved.member
			type = saved.type
			interp = saved.interp
			zq = saved.zq
			long = saved.long
			long_hl = saved.long_hl
		}
		if long != 0 {
			long = lua_long_body(h, h.ptr, long - 1, long_hl)
		}
		eol = 0
		if zq != 0 {
			zq = lua_string_tail(h, zq & 255, 2 - (zq >> 8), h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Luau_Locals)^ = {decl = decl, member = member, type = type, interp = interp, zq = zq,
				eol = eol, long = long, long_hl = long_hl, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		// a line break after a complete type at depth 0 ends it
		if (type & ~u32(5)) == 2 {
			if lex_gap_has_break(h, lhs, h.ptr) {
				type = 0
			}
		}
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
			// a string singleton type completes an operand
			if type != 0 {
				type |= 2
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
		hl: u32
		p: u32
		if is_ident_start(c) {
			lex_scan_ident(h)
			group := keyword_value(h, &lua_words, lhs, h.ptr)
			if i32(group) < 0 {
				group = keyword_value(h, &luau_words, lhs, h.ptr)
				if i32(group) > 255 {
					if (u32(is_ident_start(byte_in_range(h,
						lex_skip_space_at(h, h.ptr)))) if (group & 512) != 0 else type) == 0 {
						group = NONE
					}
				}
			}
			hl = TOKEN_VARIABLE if i32(group) < 0 else group & 255
			// inside a type a name is a type, or a field or parameter before
			// `:`; any keyword but a literal ends the type
			if type != 0 {
				if i32(group) < 0 || hl == TOKEN_BOOLEAN || hl == TOKEN_CONSTANT_BUILTIN || hl == TOKEN_TYPE_BUILTIN {
					p = lex_skip_space_at(h, h.ptr)
					c = byte_in_range(h, p)
					if hl == TOKEN_VARIABLE {
						hl = TOKEN_FUNCTION if c == '(' else TOKEN_TYPE
						if c == ':' && byte_in_range(h, p + 1) != ':' {
							hl = TOKEN_PROPERTY
						}
					} else if hl == TOKEN_CONSTANT_BUILTIN {
						hl = TOKEN_TYPE_BUILTIN
					}
					emit(h, hl, lhs, h.ptr)
					type |= 2
					decl = false
					member = false
					continue
				}
				type = 0
			}
			if decl {
				hl = TOKEN_FUNCTION_DEFINITION
				decl = false
			} else if member {
				p = lex_skip_space_at(h, h.ptr)
				hl = TOKEN_FUNCTION_METHOD if p < h.end && byte_at(h, p) == '(' else TOKEN_PROPERTY
				member = false
			} else if hl == TOKEN_VARIABLE {
				p = lex_skip_space_at(h, h.ptr)
				if p < h.end && byte_at(h, p) == '(' {
					hl = TOKEN_FUNCTION
				}
			}
			// `function` opens a definition; the token test keeps a `function`
			// that was itself captured as a definition from opening another one
			if hl == TOKEN_KEYWORD_DECLARATION && (group & 256) != 0 {
				decl = true
			}
			if lex_is_const_case(h, lhs, h.ptr) {
				if hl == TOKEN_VARIABLE {
					hl = TOKEN_CONSTANT
				}
			}
			emit(h, hl, lhs, h.ptr)
			// `type Name` opens an alias and `function name<T>` a generic list
			if hl == TOKEN_KEYWORD_DECLARATION && (group & 512) != 0 {
				type = 5
			}
			if hl == TOKEN_FUNCTION_DEFINITION && byte_in_range(h, lex_skip_space_at(h, h.ptr)) == '<' {
				type = 3
			}
			continue
		}
		if c == '.' || c == ':' {
			h.ptr += 1
			if h.ptr < h.end && byte_at(h, h.ptr) == c {
				h.ptr += 1
				if c == '.' && h.ptr < h.end && byte_at(h, h.ptr) == '.' {
					h.ptr += 1
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				member = false
			} else {
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = true
			}
			// a `::` cast, or a `:` not followed by a method call
			// (`obj:name(`, `obj:name "s"`, `obj:name {`), starts a type
			if c == ':' {
				p = 0
				if member && is_ident_start(byte_in_range(h, h.ptr)) {
					lex_scan_ident(h)
					p = byte_in_range(h, lex_skip_space_at(h, h.ptr))
					h.ptr = lhs + 1
				}
				if !in_set(p, {'"', '\'', '{'}) && p != '(' {
					type |= 1
				}
			}
			if type != 0 {
				type &= ~u32(2)
				member = false
			}
			decl = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			// inside a type brackets nest; a closer at depth 0 ends the type,
			// and so does a call or parameter list after a complete type
			if type != 0 {
				if in_set(c, {'(', '[', '{'}) {
					type = 0 if c == '(' && (type & ~u32(5)) == 2 else (type + 8) & ~u32(2)
				} else {
					type = 0 if type < 8 else (type - 8) | 2
				}
			}
			// the `}` that closes an interpolation resumes its string
			if interp != 0 && type == 0 {
				if c == '{' {
					if (interp & 15) != 15 {
						interp += 1
					}
				}
				if c == '}' {
					interp -= 1
					if (interp & 15) == 0 {
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						interp = interp >> 4
						if h.ptr > eol {
							eol = lex_find_either(h, h.ptr, '\n', '\r')
						}
						if luau_template(h, h.ptr, eol) {
							interp = (interp << 4) | 1
						}
						decl = false
						member = false
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			decl = false
			member = false
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			if type != 0 {
				type = 0 if type < 8 else type & ~u32(2)
			}
			decl = false
			member = false
			continue
		}
		h.ptr += 1
		hl = TOKEN_OPERATOR
		if c == '`' {
			if h.ptr > eol {
				eol = lex_find_either(h, h.ptr, '\n', '\r')
			}
			if luau_template(h, lhs, eol) {
				interp = (interp << 4) | 1
			}
			decl = false
			member = false
			continue
		}
		if c == '@' && is_ident_start(next) {
			lex_scan_ident(h)
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			continue
		}
		if c == '-' && next == '>' {
			h.ptr += 1
		}
		// `|`, `&` and `->` only build types; `?` keeps one going; `<`, `>`
		// nest inside one; an alias `=` starts its body; anything else ends it
		if c == '|' || c == '&' || h.ptr - lhs > 1 {
			type = (type | 1) & ~u32(2)
		} else if type != 0 {
			if c == '<' {
				hl = TOKEN_PUNCTUATION_BRACKET
				type = (type + 8) & ~u32(2)
			} else if c == '>' && type >= 8 {
				hl = TOKEN_PUNCTUATION_BRACKET
				type = (type - 8) | 2
			} else if c == '=' {
				type = type & ~u32(6) if (type & 4) != 0 || type >= 8 else 0
			} else if c != '?' {
				type = 0
			}
		}
		emit(h, hl, lhs, h.ptr)
		decl = false
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.luau,
			Luau_Carry{decl = decl, member = member, type = type, interp = interp, zq = zq, long = long, long_hl = long_hl})
		h.stream_depth = false
	}
}
