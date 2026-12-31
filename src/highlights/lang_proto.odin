// Ported from pierre/packages/highlights/src/langs/proto.wat (Apache-2.0)
#+private
package highlights

// Each value is the token in the low byte and the next-name capture
// above it: 1 type, 2 function, 3 namespace. `required` and `reserved`
// are absent on purpose: the table hash sees only the first two bytes,
// the last byte, and the length, which `repeated` shares, so
// `proto_word_hl` matches both directly.
proto_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "enum extend message service"},
	{TOKEN_KEYWORD_DECLARATION + 512, "rpc"},
	{TOKEN_KEYWORD_DECLARATION + 768, "package"},
	{TOKEN_KEYWORD_IMPORT, "import"},
	{TOKEN_KEYWORD,
		"to map max weak group oneof syntax option public stream edition returns optional repeated " +
		"extensions"},
	{TOKEN_TYPE_BUILTIN,
		"bool bytes float int32 int64 double string sint32 sint64 uint32 uint64 fixed32 fixed64 " +
		"sfixed32 sfixed64"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
proto_words_init :: proc "contextless" () {
	keyword_table_init(&proto_words)
}

// The table value of [lhs,rhs), or -1 for an ordinary identifier.
proto_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	g := keyword_value(h, &proto_words, lhs, rhs)
	if i32(g) < 0 {
		// the two words the table cannot hold; the wide load stays inside
		// the input slack, as in the table's own compare
		if rhs - lhs == 8 {
			w := load64(h, lhs)
			if w == pack64("required") || w == pack64("reserved") {
				return TOKEN_KEYWORD
			}
		}
	}
	return g
}

// Saved when a chunk ends and loaded when the next one starts.
Proto_Carry :: struct #packed {
	expect, member: u32,
}

// Saved when the main loop stops inside a long line.
Proto_Locals :: struct #packed {
	expect, member: u32,
	stream_root: bool,
}

// `expect` is the pending next-name capture from `proto_word_hl` and `member`
// is 1 after `.`, where a lowercase name is a package segment and a
// capitalized one a message type. Above its low byte, `member` holds the
// quote of a string that an escaped line break continues in the next
// chunk. A name before `=` is a field or option name, one in
// SCREAMING_CASE an enum value.
hl_proto :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PROTO)
	expect, member: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Proto_Locals)^
		expect = saved.expect
		member = saved.member
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.proto
			expect = saved.expect
			member = saved.member
		}
		if member > 255 {
			member = lex_c_string_resume(h, member >> 8) << 8
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Proto_Locals)^ = {expect = expect, member = member, stream_root = stream_root}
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
		c2 := byte_in_range(h, h.ptr + 1)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '"' || c == '\'' {
			member = lex_c_string(h, TOKEN_STRING) << 8
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			p := lex_skip_space_at(h, rhs)
			// the byte after the name and its blanks
			c2 = byte_in_range(h, p)
			kind := NONE if member != 0 else proto_word_hl(h, lhs, rhs)
			if c2 == '=' && i32(kind) >= 0 {
				p = byte_in_range(h, lex_skip_space_at(h, p + 1))
				if is_digit(p) || !match_at(h, lhs, "sy") && !match_at(h, lhs, "ed") {
					kind = NONE
				}
			}
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				expect = kind >> 8
			} else if expect != 0 {
				hl = TOKEN_TYPE if expect == 1 else (TOKEN_FUNCTION_DEFINITION if expect == 2 else TOKEN_NAMESPACE)
				// a dotted package keeps its capture
				if c2 == '.' {
					if expect == 1 {
						hl = TOKEN_NAMESPACE
					}
				} else {
					expect = 0
				}
				if expect == 2 {
					expect = 0
				}
			} else if lex_is_const_case(h, lhs, rhs) {
				hl = TOKEN_CONSTANT
			} else if c2 == '=' {
				hl = TOKEN_PROPERTY
			} else if is_upper(c) {
				hl = TOKEN_TYPE
			} else {
				hl = TOKEN_NAMESPACE if member != 0 || c2 == '.' else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			member = 0
			continue
		}
		if is_digit(c) || (c == '-' || c == '+') && is_digit(c2) {
			if !is_digit(c) {
				h.ptr += 1
			}
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = 0
			continue
		}
		if in_set(c, {'(', ')', '<', '>', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = 0
			expect = 0
			continue
		}
		if in_set(c, {',', ':', ';'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = 0
			expect = 0
			continue
		}
		if c == '.' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = 1
			continue
		}
		if c == '=' {
			h.ptr += 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = 0
			expect = 0
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.proto, Proto_Carry{expect = expect, member = member})
		h.stream_depth = false
	}
}
