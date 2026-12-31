// Ported from pierre/packages/highlights/src/langs/verilog.wat (Apache-2.0)
#+private
package highlights

// High byte: capture the next name as 1 a type, 2 a function or task.
// `inout`, `endgenerate`, `coverpoint`, `priority`, and `endprimitive`
// collide and are matched in `verilog_word`.
verilog_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if else case casez casex endcase for while repeat forever do foreach return break " +
		"continue default wait fork join join_any join_none disable unique"},
	{TOKEN_KEYWORD_DECLARATION + 256, "module macromodule interface package program class extends implements primitive"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function task"},
	{TOKEN_KEYWORD_DECLARATION,
		"endmodule endinterface endpackage endprogram endclass endfunction endtask typedef enum " +
		"struct union packed modport clocking endclocking property endproperty sequence " +
		"endsequence covergroup endgroup bins constraint generate genvar parameter localparam " +
		"defparam virtual automatic static const extern local protected pure rand randc input " +
		"output ref table endtable specify endspecify timeunit timeprecision"},
	{TOKEN_KEYWORD_IMPORT, "import export"},
	{TOKEN_KEYWORD,
		"begin end assign deassign force release always always_ff always_comb always_latch initial " +
		"final posedge negedge edge iff inside dist with new assert assume cover type var let soft " +
		"solve before tagged throughout within or and not nand nor xor xnor buf bufif0 bufif1 " +
		"notif0 notif1"},
	{TOKEN_TYPE_BUILTIN,
		"wire reg logic bit byte shortint int longint integer real realtime shortreal time string " +
		"chandle event void tri wand wor supply0 supply1 signed unsigned uwire"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "this super"},
}}

@(init, private = "file")
verilog_words_init :: proc "contextless" () {
	keyword_table_init(&verilog_words)
}

verilog_word :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	// check the hash twins only after a table miss
	v := keyword_value(h, &verilog_words, lhs, rhs)
	if i32(v) >= 0 {
		return v
	}
	n := rhs - lhs
	if n == 5 && match_at(h, lhs, "inout") {
		return TOKEN_KEYWORD_DECLARATION
	}
	if n == 11 && match_at(h, lhs, "endgener") && match_at(h, rhs - 8, "generate") {
		return TOKEN_KEYWORD_DECLARATION
	}
	if n == 12 && match_at(h, lhs, "endprimi") && match_at(h, rhs - 8, "rimitive") {
		return TOKEN_KEYWORD_DECLARATION
	}
	if n == 10 && match_at(h, lhs, "coverpoi") && match_at(h, rhs - 8, "verpoint") {
		return TOKEN_KEYWORD_DECLARATION
	}
	if n == 8 && match_at(h, lhs, "priority") {
		return TOKEN_KEYWORD_CONTROL
	}
	return NONE
}

// Whether a user type name follows at `p`, as in `state_t next`.
verilog_name_follows :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	p = lex_skip_space_at(h, p)
	c := byte_in_range(h, p)
	if c == '#' {
		return byte_in_range(h, p + 1) == '('
	}
	// a name starts with a letter, `_`, or a UTF-8 byte
	if c < 0x80 && !is_letter(c) && c != '_' {
		return false
	}
	save := h.ptr
	h.ptr = p
	lex_scan_ident(h)
	rhs := h.ptr
	h.ptr = save
	return i32(verilog_word(h, p, rhs)) < 0
}

// Saved when a chunk ends and loaded when the next one starts.
Verilog_Carry :: struct #packed {
	expect, str_cont: u32,
}

// Saved when the main loop stops inside a long line.
Verilog_Locals :: struct #packed {
	expect, str_cont: u32,
	stream_root: bool,
}

// `expect`: the pending capture. `str_cont`: the quote of a string open at an
// escaped line break.
hl_verilog :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_VERILOG)
	expect, str_cont: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Verilog_Locals)^
		expect = saved.expect
		str_cont = saved.str_cont
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.verilog
			expect = saved.expect
			str_cont = saved.str_cont
		}
		str_cont = lex_c_string_resume(h, str_cont)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Verilog_Locals)^ = {expect = expect, str_cont = str_cont, stream_root = stream_root}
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
		if c == '/' {
			if c2 == '/' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			if c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT)
				continue
			}
		}
		if c == '"' {
			str_cont = lex_c_string(h, TOKEN_STRING)
			continue
		}
		h.ptr = lhs + 1
		if c == '`' {
			lex_scan_ident(h)
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			continue
		}
		if c == '$' {
			if is_ident_start(c2) {
				lex_scan_ident(h)
				emit(h, TOKEN_FUNCTION, lhs, h.ptr)
				continue
			}
		}
		if c == '\\' && c2 != 0 && !is_space(c2) {
			for h.ptr < h.end {
				if is_space(byte_at(h, h.ptr)) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_VARIABLE, lhs, h.ptr)
			continue
		}
		p: u32
		v: u32
		hl: u32
		if c >= 0x80 || is_letter(c) || c == '_' {
			lex_scan_ident(h)
			rhs := h.ptr
			c2 = byte_in_range(h, rhs)
			v = verilog_word(h, lhs, rhs)
			if i32(v) >= 0 {
				hl = v & 255
				if (v >> 8) != 0 {
					expect = v >> 8
				}
			} else {
				p = 0
				if lhs > h.src_base {
					p = byte_at(h, lhs - 1)
				}
				hl = TOKEN_FUNCTION
				if c2 != '(' {
					hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_VARIABLE
					if verilog_name_follows(h, rhs) {
						hl = TOKEN_TYPE
					}
				}
				if c2 == ':' && byte_in_range(h, rhs + 1) == ':' {
					hl = TOKEN_NAMESPACE
				}
				// a method when a name or `)` precedes the dot
				if p == '.' {
					p = lex_line_byte_before(h, lhs - 1)
					hl = TOKEN_FUNCTION_METHOD if c2 == '(' && (is_ident_continue(p) || p == ')') else TOKEN_PROPERTY
				}
				if expect == 2 {
					p = byte_in_range(h, lex_skip_space_at(h, rhs))
					if p == '(' || p == ';' {
						hl = TOKEN_FUNCTION_DEFINITION
						expect = 0
					}
				}
				if expect == 1 {
					hl = TOKEN_TYPE
					expect = 0
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		// a tick that starts no number is a cast or pattern
		if is_digit(c) || c == '\'' {
			hl = TOKEN_NUMBER
			// `p` is just past the tick, or 0 without one
			p = h.ptr
			if c != '\'' {
				h.ptr = lhs
				lex_scan_number(h)
				p = h.ptr + 1 if byte_in_range(h, h.ptr) == '\'' else 0
			}
			if p != 0 {
				c2 = byte_in_range(h, p)
				if (c2 | ' ') == 's' {
					p += 1
					c2 = byte_in_range(h, p)
				}
				v = c2 | ' '
				if in_set(v, {'b', 'd', 'h', 'o'}) {
					h.ptr = p + 1
					scan_ident_run(h, '?')
				} else if c == '\'' {
					hl = TOKEN_OPERATOR
					if (c2 - '0' <= 1 || v == 'x' || v == 'z') && !is_ident_continue(byte_in_range(h, lhs + 2)) {
						h.ptr = lhs + 2
						hl = TOKEN_NUMBER
					}
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		hl = TOKEN_NONE
		if in_set(c, {'"', '\'', '(', ')', ',', '.', ':', ';', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == '(' {
				expect = 0
				if c2 == '*' && byte_in_range(h, lhs + 2) != ')' {
					h.ptr = lhs
					lex_nested_block_comment(h, pack32("(*"), pack32("*)"), TOKEN_ATTRIBUTE)
					continue
				}
			}
		}
		if c == ';' {
			expect = 0
		}
		if c != ':' || in_set(c2, {'/', ':', '='}) {
			if in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
				hl = TOKEN_OPERATOR
				// the run ends before a comment opener
				for {
					v = byte_in_range(h, h.ptr)
					if !in_set(v,
						{'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
						break
					}
					p = byte_in_range(h, h.ptr + 1)
					if v == '/' && (p == '/' || p == '*') {
						break
					}
					h.ptr += 1
				}
			}
		}
		if hl == 0 {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.verilog, Verilog_Carry{expect = expect, str_cont = str_cont})
		h.stream_depth = false
	}
}
