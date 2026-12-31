// Ported from pierre/packages/highlights/src/langs/rosmsg.wat (Apache-2.0)
#+private
package highlights

// Group value 256 marks the string types, whose constants run to the line end.
rosmsg_words := Keyword_Table{groups = {
	{TOKEN_TYPE_BUILTIN,
		"bool byte char float32 float64 int8 uint8 int16 uint16 int32 uint32 int64 uint64 time " +
		"duration Header"},
	{TOKEN_TYPE_BUILTIN + 256, "string wstring"},
}}

@(init, private = "file")
rosmsg_words_init :: proc "contextless" () {
	keyword_table_init(&rosmsg_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Rosmsg_Carry :: struct #packed {
	col: u32,
	str: bool,
}

// Saved when the main loop stops inside a long line.
Rosmsg_Locals :: struct #packed {
	col: u32,
	str, stream_root: bool,
}

// ROS .msg, .srv, and .action files. A line holds a field `type name` with
// an optional ROS 2 default value, a constant `type NAME=value`, a `---`
// separator, or a `#` comment. `col`: 0 at a line start, 1 after the type,
// 2 after a constant name, 3 in a value. `str`: the type is a string.
hl_rosmsg :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ROSMSG)
	hl, col: u32
	str, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Rosmsg_Locals)^
		col = saved.col
		str = saved.str
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.rosmsg
			col = saved.col
			str = saved.str
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Rosmsg_Locals)^ = {col = col, str = str, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			col = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '"' || c == '\'' {
			lex_string(h, c, false, TOKEN_STRING)
			continue
		}
		h.ptr = lhs + 1
		emit_block: {
			// `---` between request, response, and feedback; `===` and `MSG:`
			// head each definition in a message with its dependencies
			hl = TOKEN_PUNCTUATION_SPECIAL
			if col == 0 && c == c2 && (c == '-' || c == '=') {
				for {
					if byte_in_range(h, h.ptr) == c {
						h.ptr += 1
					} else {
						break
					}
				}
				col = 3
				break emit_block
			}
			hl = TOKEN_NUMBER
			if is_digit(c) || (in_set(c, {'+', '-'}) || c == '.') && is_digit(c2) {
				h.ptr = lhs + u32(in_set(c, {'+', '-'}))
				lex_scan_number(h)
				break emit_block
			}
			hl = TOKEN_ATTRIBUTE
			if c == '@' {
				scan_ident_run(h, '_')
				break emit_block
			}
			hl = TOKEN_OPERATOR
			if c == '=' {
				if col == 2 {
					col = 3
					// a string constant's value is the rest of the line, `#` included
					if str {
						emit(h, hl, lhs, h.ptr)
						lhs = lex_skip_space_at(h, h.ptr)
						emit_gap(h, h.ptr, lhs)
						h.ptr = lhs
						scan_to_line_end(h)
						hl = TOKEN_STRING
					}
				}
				break emit_block
			}
			if c == '<' || c == '>' {
				break emit_block
			}
			hl = TOKEN_PUNCTUATION_BRACKET
			if in_set(c, {'(', ')', '[', ']'}) {
				break emit_block
			}
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c == ',' {
				break emit_block
			}
			hl = TOKEN_NONE
			h.ptr = lhs
			scan_ident_run(h, '/')
			n := h.ptr - lhs
			if n == 0 {
				h.ptr = lhs + 1
				break emit_block
			}
			if col == 0 {
				if n == 3 && byte_in_range(h, h.ptr) == ':' && match_at(h, lhs, "MSG") {
					h.ptr += 1
					hl = TOKEN_KEYWORD
					break emit_block
				}
				g := keyword_value(h, &rosmsg_words, lhs, h.ptr)
				str = i32(g) >= 256
				hl = TOKEN_TYPE_BUILTIN if i32(g) >= 0 else TOKEN_TYPE
				col = 1
				break emit_block
			}
			if col == 1 {
				col = 3
				hl = TOKEN_PROPERTY
				if byte_in_range(h, lex_skip_space_at(h, h.ptr)) == '=' {
					col = 2
					hl = TOKEN_CONSTANT
				}
				break emit_block
			}
			// ROS 2 reads `true`, `True`, and `TRUE` alike
			if n - 4 > 1 {
				break emit_block
			}
			w := (load64(h, lhs) | 0x2020202020) & ((u64(1) << (u64(n << 3) & 63)) - 1)
			if w == pack64("true") || w == pack64("false") {
				hl = TOKEN_BOOLEAN
			}
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.rosmsg, Rosmsg_Carry{col = col, str = str})
		h.stream_depth = false
	}
}
