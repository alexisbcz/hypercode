// Ported from pierre/packages/highlights/src/langs/erlang.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `erl_word_hl` below. Groups 1-5 are
// reserved words and well-known atoms; groups 6-10 are module attribute
// names, looked up only after the `-` that starts a form, where the
// group also says what the name after it is.
erlang_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL, "after begin case catch cond end if of receive try maybe else"},
	// 2: anonymous function
	{TOKEN_KEYWORD, "fun"},
	// 3: word operators
	{TOKEN_KEYWORD_OPERATOR, "and andalso band bnot bor bsl bsr bxor div not or orelse rem xor when"},
	// 4: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 5: built-in constant
	{TOKEN_CONSTANT_BUILTIN, "undefined"},
	// 6: import attributes
	{NONE, "include include_lib import"},
	// 7: next name is the module
	{NONE, "module"},
	// 8: next name is a type
	{NONE, "record type opaque"},
	// 9: next name is a macro
	{NONE, "define"},
	{NONE, "spec callback"},
}}

@(init, private = "file")
erlang_words_init :: proc "contextless" () {
	keyword_table_init(&erlang_words)
}

// The token for a bare atom that is a reserved word or a well-known
// constant, or -1 for an ordinary atom.
erl_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &erlang_words, lhs, rhs)
}

// A numeric literal from `h.ptr`: the shared scan, then a `base#digits`
// radix body such as `16#FF` or `2#1010`.
erl_scan_number :: proc(h: ^Lexer) {
	lex_scan_number(h)
	if byte_in_range(h, h.ptr) == '#' && is_ident_continue(byte_in_range(h, h.ptr + 1)) {
		h.ptr += 1
		scan_ident_run(h, '_')
	}
}

erl_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	e: u32
	c := byte_in_range(h, p + 1)
	if c - '0' <= 7 {
		e = p + 2
		for e < p + 4 {
			if byte_in_range(h, e) - '0' > 7 {
				break
			}
			e += 1
		}
		return e
	}
	if c == 'x' {
		if byte_in_range(h, p + 2) == '{' {
			e = scan_hex_run(h, p + 3, 8)
			return e + u32(byte_in_range(h, e) == '}')
		}
		return scan_hex_run(h, p + 2, 2)
	}
	if c == '^' && byte_in_range(h, p + 2) - 33 <= 93 {
		return p + 3
	}
	return lex_escape_end(h, p)
}

// `kind` is 1 for `"`; 2 plus the quote count times 256 for `"""` (no
// escapes; `h.ptr` at a line start or break); 3 for a sigil, plus its closer
// times 256, plus 0x10000 when it has escapes. Returns `kind` while open
// at `h.end`, 0 after the closer.
erl_string_body :: proc(h: ^Lexer, seg, kind: u32) -> u32 {
	seg := seg
	kind := kind
	done: {
		p: u32
		if kind != 1 {
			if (kind & 255) == 3 {
				for {
					h.ptr = scan_find_special(h, h.ptr, h.end, (kind >> 8) & 255, (kind >> 16) != 0, false)
					if h.ptr >= h.end {
						break done
					}
					if byte_at(h, h.ptr) != '\\' {
						h.ptr += 1
						kind = 0
						break done
					}
					emit(h, TOKEN_STRING, seg, h.ptr)
					seg = erl_escape_end(h, h.ptr)
					emit(h, TOKEN_STRING_ESCAPE, h.ptr, seg)
					h.ptr = seg
				}
			}
			for {
				if h.ptr >= h.end {
					break done
				}
				p = lex_skip_space_at(h, h.ptr)
				q := p
				for {
					if byte_in_range(h, q) == '"' {
						q += 1
					} else {
						break
					}
				}
				if q - p == (kind >> 8) {
					h.ptr = q
					kind = 0
					break done
				}
				h.ptr = p
				scan_to_line_end(h)
				if h.ptr < h.end {
					h.ptr += (2 if match_at(h, h.ptr, "\r\n") else 1)
					if h.ptr > h.end {
						h.ptr = h.end
					}
				}
			}
		}
		for {
			h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
			if h.ptr >= h.end {
				break
			}
			if byte_at(h, h.ptr) == '"' {
				h.ptr += 1
				kind = 0
				break
			}
			emit(h, TOKEN_STRING, seg, h.ptr)
			p = erl_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, p)
			h.ptr = p
			seg = p
		}
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return kind
}

erl_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '*', '+', '-', '/', '<', '=', '>', '|'})
}

// Saved when a chunk ends and loaded when the next one starts.
Erlang_Carry :: struct #packed {
	col0: bool,
	attr, str: u32,
}

// Saved when the main loop stops inside a long line.
Erlang_Locals :: struct #packed {
	col0, stream_root: bool,
	attr, str: u32,
}

// `col0` is 1 while the next token would start in column zero, where an
// atom before `(` heads a function clause and a `-` opens a module
// attribute. `attr` names the capture of the next atom after such an
// attribute or a `#` record prefix: 1 module, 2 type, 3 function,
// 4 macro. `str` is the `erl_string_body` kind of a string still open at a
// chunk end. All are checkpointed.
hl_erlang :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ERLANG)
	lhs, tok: u32
	col0: bool
	attr, str: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Erlang_Locals)^
		col0 = saved.col0
		attr = saved.attr
		str = saved.str
		stream_root = saved.stream_root
	} else {
		col0 = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.erlang
			col0 = saved.col0
			attr = saved.attr
			str = saved.str
		}
		if str != 0 {
			str = erl_string_body(h, h.ptr, str)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Erlang_Locals)^ = {col0 = col0, attr = attr, str = str, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		emit_block: {
			gap := h.ptr
			scan_whitespace(h)
			c: u32
			// a gap that ends with a line break puts the next token in column
			// zero
			if h.ptr > gap {
				c = byte_at(h, h.ptr - 1)
				col0 = is_newline(c)
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			at_col0 := col0
			col0 = false
			c = byte_at(h, h.ptr)
			c2 := byte_in_range(h, h.ptr + 1)
			c3 := byte_in_range(h, h.ptr + 2)
			if c == '%' {
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			p: u32
			g: u32
			if c == '"' {
				h.ptr = lhs + 1
				str = 1
				if c2 == '"' && c3 == '"' {
					p = lhs + 3
					for {
						c = byte_in_range(h, p)
						if c == '"' {
							p += 1
						} else {
							break
						}
					}
					g = 2 | ((p - lhs) << 8)
					p = lex_skip_space_at(h, p)
					c = byte_in_range(h, p)
					if p >= h.end || is_newline(c) {
						h.ptr = p
						str = g
					}
				}
				str = erl_string_body(h, lhs, str)
				attr = 0
				continue
			}
			if c == '\'' {
				lex_string(h, '\'', false, TOKEN_STRING_SPECIAL_SYMBOL)
				attr = 0
				continue
			}
			// `c`, `$ ` (the space character), and `$\n` character literals
			if c == '$' && c2 >= ' ' {
				if c2 == '\\' {
					h.ptr = erl_escape_end(h, h.ptr + 1)
				} else {
					h.ptr = utf8_span_end(h, h.ptr + 2, h.end)
				}
				tok = TOKEN_STRING_SPECIAL
				break emit_block
			}
			// `?MACRO` and `??Stringify`
			if c == '?' && (is_ident_start(c2) || c2 == '?' && is_ident_start(c3)) {
				h.ptr += 1
				if c2 == '?' {
					h.ptr += 1
				}
				scan_ident_run(h, '@')
				tok = TOKEN_CONSTANT
				break emit_block
			}
			// `#name{}` records, `#{}` maps
			if c == '#' {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				if is_ident_start(c2) {
					attr = 2
				}
				continue
			}
			// `-module(...)` and other attributes open a form in column zero
			if c == '-' && at_col0 && is_lower(c2) {
				h.ptr += 1
				scan_ident_run(h, '_')
				g = keyword_group(h, &erlang_words, lhs + 1, h.ptr)
				emit(h, TOKEN_KEYWORD_IMPORT if g == 6 else TOKEN_KEYWORD, lhs, h.ptr)
				attr = 0
				if g == 7 {
					attr = 1
				}
				if g == 8 {
					attr = 2
				}
				if g == 9 {
					attr = 4
				}
				if g == 10 {
					attr = 3
				}
				continue
			}
			if c >= 0x80 || is_letter(c) || c == '_' {
				scan_ident_run(h, '@')
				rhs := h.ptr
				// variables start with an uppercase letter or an underscore
				if is_upper(c) || c == '_' {
					emit(h, TOKEN_CONSTANT if attr == 4 else TOKEN_VARIABLE, lhs, rhs)
					attr = 0
					continue
				}
				p = lex_skip_space_at(h, rhs)
				hl: u32
				if attr != 0 {
					hl = TOKEN_NAMESPACE
					if attr == 2 {
						hl = TOKEN_TYPE
					}
					if attr == 3 {
						hl = TOKEN_FUNCTION
					}
					if attr == 4 {
						hl = TOKEN_CONSTANT
					}
					attr = 0
				} else {
					hl = erl_word_hl(h, lhs, rhs)
					if i32(hl) < 0 {
						hl = TOKEN_STRING_SPECIAL_SYMBOL
						// `name(` calls, `name/2` references, `mod:` qualifiers
						if byte_in_range(h, p) == '(' {
							hl = TOKEN_FUNCTION_DEFINITION if at_col0 else TOKEN_FUNCTION
						} else {
							c2 = byte_in_range(h, rhs)
							c3 = byte_in_range(h, rhs + 1)
							if c2 == '/' && is_digit(c3) {
								hl = TOKEN_FUNCTION
							} else if c2 == ':' && (c3 == '\'' || c3 >= 0x80 || is_letter(c3) || c3 == '_') {
								hl = TOKEN_NAMESPACE
							}
						}
					}
				}
				emit(h, hl, lhs, rhs)
				continue
			}
			if is_digit(c) {
				erl_scan_number(h)
				tok = TOKEN_NUMBER
				break emit_block
			}
			// `<<` and `>>` delimit binaries
			if c == '<' && c2 == '<' || c == '>' && c2 == '>' {
				h.ptr += 2
				tok = TOKEN_PUNCTUATION_BRACKET
				break emit_block
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				// the `(` of `-module(name)` keeps the pending name
				if c != '(' {
					attr = 0
				}
				continue
			}
			if c == ',' || c == ';' || c == '.' && c2 != '.' {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				attr = 0
				continue
			}
			if c == ':' {
				h.ptr += (2 if c2 == ':' else 1)
				tok = TOKEN_OPERATOR if c2 == ':' else TOKEN_PUNCTUATION_DELIMITER
				break emit_block
			}
			if erl_is_op(c) || c == '.' {
				for {
					// `:` joins a run such as `=:=`; a run never starts with it
					p = byte_in_range(h, h.ptr)
					if !erl_is_op(p) && p != '.' && p != ':' {
						break
					}
					// a binary delimiter ends the run
					if h.ptr > lhs && (match_at(h, h.ptr, "<<") || match_at(h, h.ptr, ">>")) {
						break
					}
					h.ptr += 1
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				attr = 0
				continue
			}
			// an OTP 27 sigil; only a lowercase type (`~b`, `~s`) has escapes
			if c == '~' {
				g = u32((c2 | ' ') == 'b' || (c2 | ' ') == 's')
				p = lhs + g + 1
				c = c3 if g != 0 else c2
				g &= u32(c2 >= 'a')
				if in_set(c, {'"', '#', '\'', '(', '/', '<', '[', '`', '{', '|'}) {
					if c == '"' && byte_in_range(h, p + 1) == '"' && byte_in_range(h, p + 2) == '"' {
						c2 = p
						for {
							if byte_in_range(h, p) == '"' {
								p += 1
							} else {
								break
							}
						}
						str = 2 | ((p - c2) << 8)
						h.ptr = lex_skip_space_at(h, p)
						c = byte_in_range(h, h.ptr)
						if h.ptr < h.end && !is_newline(c) {
							h.ptr = p
							str = 0x2203
						}
					} else {
						h.ptr = p + 1
						str = (3 | (g << 16)) | (c + (1 if c == '(' else (2 if in_set(c, {'<', '[', '{'}) else 0))) << 8
					}
					str = erl_string_body(h, lhs, str)
					attr = 0
					continue
				}
			}
			h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
			tok = TOKEN_NONE
		}
		emit(h, tok, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.erlang, Erlang_Carry{col0 = col0, attr = attr, str = str})
		h.stream_depth = false
	}
}
