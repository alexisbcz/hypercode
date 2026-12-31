// Ported from pierre/packages/highlights/src/langs/vhdl.wat (Apache-2.0)
#+private
package highlights

// Lowercase words. High byte: capture the next name as 1 a type or unit, 2 a
// subprogram, 3 library names up to `;`, 4 none (`attribute keep of cnt`), 8 none.
// Plain `keyword` words keep a pending capture; others drop it.
vhdl_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if then elsif else case when others for while loop exit next return wait until after " +
		"assert report severity generate select"},
	{TOKEN_KEYWORD_DECLARATION + 256, "entity architecture component package configuration type subtype"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function procedure"},
	{TOKEN_KEYWORD_DECLARATION,
		"signal variable constant port generic map process block alias file shared impure pure " +
		"record array range access units protected group label disconnect"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "attribute"},
	{TOKEN_KEYWORD,
		"begin end in out inout buffer body to downto with all open new transport inertial " +
		"postponed on unaffected force release linkage register bus guarded"},
	{TOKEN_KEYWORD + 256, "of"},
	{TOKEN_KEYWORD + 2048, "is"},
	{TOKEN_KEYWORD_IMPORT + 768, "library use context"},
	{TOKEN_KEYWORD_OPERATOR, "and or xor not nand nor xnor mod rem sll srl sla sra rol ror abs"},
	{TOKEN_TYPE_BUILTIN,
		"std_logic std_logic_vector std_ulogic std_ulogic_vector integer natural positive boolean " +
		"bit bit_vector unsigned signed real time character string line text"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_FUNCTION, "rising_edge falling_edge to_integer to_unsigned to_signed resize shift_left shift_right"},
}}

@(init, private = "file")
vhdl_words_init :: proc "contextless" () {
	keyword_table_init(&vhdl_words)
}

// A doubled quote escapes itself. Shared with viml.
vhdl_quoted :: proc(h: ^Lexer, q, hl: u32) {
	seg := h.ptr
	h.ptr += 1
	for {
		p := scan_find_special(h, h.ptr, h.end, q, false, true)
		h.ptr = p
		if p >= h.end {
			break
		}
		if byte_at(h, p) != q {
			break
		}
		h.ptr = p + 1
		if byte_in_range(h, h.ptr) != q {
			break
		}
		emit(h, hl, seg, p)
		h.ptr = p + 2
		emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
		seg = h.ptr
	}
	emit(h, hl, seg, h.ptr)
}

// Saved when a chunk ends and loaded when the next one starts.
Vhdl_Carry :: struct #packed {
	expect: u32,
}

// Saved when the main loop stops inside a long line.
Vhdl_Locals :: struct #packed {
	expect: u32,
	stream_root: bool,
}

// `expect`: the pending capture; a `:` also expects a type (1).
hl_vhdl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_VHDL)
	expect: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Vhdl_Locals)^
		expect = saved.expect
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.vhdl
			expect = saved.expect
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Vhdl_Locals)^ = {expect = expect, stream_root = stream_root}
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
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '-' && c2 == '-' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			vhdl_quoted(h, '"', TOKEN_STRING)
			expect = 0
			continue
		}
		h.ptr = lhs + 1
		p: u32
		v: u32
		hl: u32
		// after a name or `)` a tick is an attribute or qualifier, not a character
		if c == '\'' {
			v = 0
			if lhs > h.src_base {
				v = byte_at(h, lhs - 1)
			}
			hl = TOKEN_OPERATOR
			if is_ident_continue(v) || v == ')' {
				if is_ident_start(c2) {
					scan_ident_run(h, '_')
					hl = TOKEN_ATTRIBUTE
				}
			} else {
				p = utf8_span_end(h, lhs + 2, h.end)
				if byte_in_range(h, p) == '\'' && !in_set(c2, {'\n', '\r'}) {
					h.ptr = p + 1
					hl = TOKEN_STRING
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			c2 = byte_in_range(h, rhs)
			if c2 == '"' && rhs - lhs <= 2 {
				emit(h, TOKEN_NUMBER, lhs, rhs)
				vhdl_quoted(h, '"', TOKEN_NUMBER)
				continue
			}
			p = lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
			v = keyword_value(h, &vhdl_words, LOWER_SCRATCH, LOWER_SCRATCH + p)
			if i32(v) >= 0 {
				hl = v & 255
				if hl != TOKEN_KEYWORD {
					expect = 0
				}
				if (v >> 8) != 0 {
					expect = 0 if expect == 4 else v >> 8
				}
			} else {
				hl = TOKEN_VARIABLE
				if lex_is_const_case(h, lhs, rhs) {
					hl = TOKEN_CONSTANT
				}
				if (expect & 3) != 0 {
					hl = TOKEN_FUNCTION_DEFINITION if expect == 2 else TOKEN_TYPE
					if expect == 3 || c2 == '.' {
						hl = TOKEN_NAMESPACE
					} else {
						expect = 0
					}
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if is_digit(c) {
			h.ptr = lhs
			lex_scan_number(h)
			if byte_in_range(h, h.ptr) == '#' {
				h.ptr += 1
				scan_ident_run(h, '.')
				if byte_in_range(h, h.ptr) == '#' {
					h.ptr += 1
					if (byte_in_range(h, h.ptr) | ' ') == 'e' {
						lex_scan_number_body(h, false)
					}
				}
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			if byte_in_range(h, h.ptr) == '"' {
				vhdl_quoted(h, '"', TOKEN_NUMBER)
			}
			expect = 0
			continue
		}
		hl = TOKEN_NONE
		if c == '\\' {
			p = h.ptr
			for {
				p = scan_find_special(h, p, h.end, '\\', false, true)
				if byte_in_range(h, p) != '\\' {
					break
				}
				p += 1
				if byte_in_range(h, p) == '\\' {
					p += 1
					continue
				}
				h.ptr = p
				hl = TOKEN_VARIABLE
				break
			}
		}
		if in_set(c, {'"', '\'', '(', ')', ',', '.', ':', ';', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if c == ':' && c2 == '=' {
			h.ptr = lhs + 2
			hl = TOKEN_OPERATOR
		}
		// operators end before a comment opener: `a<=--`
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
			for {
				v = byte_in_range(h, h.ptr)
				if !in_set(v, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				p = byte_in_range(h, h.ptr + 1)
				if v == '-' && p == '-' || v == '/' && p == '*' {
					break
				}
				h.ptr += 1
			}
		}
		if hl == 0 {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
		if c != '.' && (c != ',' || expect != 3) {
			expect = 0
		}
		if c == ':' && hl == TOKEN_PUNCTUATION_DELIMITER {
			expect = 1
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.vhdl, Vhdl_Carry{expect = expect})
		h.stream_depth = false
	}
}
