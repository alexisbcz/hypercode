// Ported from pierre/packages/highlights/src/langs/fish.wat (Apache-2.0)
#+private
package highlights

// Keywords count only where a command may start. The high byte of a value
// says what follows: 1 a command, 2 a function name, 3 a variable name
// after options, 4 a loop variable and then `in`.
fish_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL + 256, "if while and or not else begin"},
	{TOKEN_KEYWORD_CONTROL, "switch case end return break continue exit"},
	{TOKEN_KEYWORD_CONTROL + 1024, "for"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function"},
	{TOKEN_KEYWORD_DECLARATION + 768, "set"},
	{TOKEN_KEYWORD + 256, "time"},
	{TOKEN_FUNCTION + 256, "command builtin exec"},
}}

@(init, private = "file")
fish_words_init :: proc "contextless" () {
	keyword_table_init(&fish_words)
}

// Emit the expansion at `$`: `name`, `$`name`, and an index such as
// `name`[1..-1]` or `name`[`i`]`. Without a name the `$` run is literal:
// return 0 with `h.ptr` past it, so the caller emits it once.
fish_variable :: proc(h: ^Lexer) -> bool {
	c: u32
	lhs := h.ptr
	for {
		h.ptr += 1
		c = byte_in_range(h, h.ptr)
		if c != '$' {
			break
		}
	}
	if !is_ident_start(c) {
		return false
	}
	scan_ident_run(h, '_')
	if byte_in_range(h, h.ptr) == '[' {
		p := h.ptr
		for {
			p += 1
			c = byte_in_range(h, p)
			// names, digits, `$`, `-`, and `.`
			if !is_ident_continue(c) && c - '-' > 1 {
				break
			}
		}
		if c == ']' {
			h.ptr = p + 1
		}
	}
	emit(h, TOKEN_VARIABLE, lhs, h.ptr)
	return true
}

// Scan a quoted body from `h.ptr`; `seg` is the first byte not yet emitted.
// Single quotes escape only `\'` and `\\`; double quotes also escape `\$`
// and a line break, and expand variables. Returns 0 past the closing
// quote, 1 at a `$(` inside double quotes, 2 at `h.end`.
fish_string_body :: proc(h: ^Lexer, q, seg: u32) -> u32 {
	seg := seg
	for {
		p := scan_find3(h, h.ptr, '"', '\\', '$') if q == 34 else lex_find_either(h, h.ptr, '\'', '\\')
		h.ptr = p
		if p >= h.end {
			break
		}
		c := byte_at(h, p)
		if c == q {
			h.ptr = p + 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return 0
		}
		if c == '\\' {
			c = byte_in_range(h, p + 1)
			h.ptr = p + 1
			if c != '\\' && c != q && (q != 34 || c != '$' && !in_set(c, {'\n', '\r'})) {
				continue
			}
			emit(h, TOKEN_STRING, seg, p)
			h.ptr = lex_escape_end(h, p)
			emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
			seg = h.ptr
			continue
		}
		emit(h, TOKEN_STRING, seg, p)
		if byte_in_range(h, p + 1) == '(' {
			return 1
		}
		seg = p
		if fish_variable(h) {
			seg = h.ptr
		}
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return 2
}

// Saved when a chunk ends and loaded when the next one starts.
Fish_Carry :: struct #packed {
	cmd: bool,
	expect, str, bits: u32,
}

// Saved when the main loop stops inside a long line.
Fish_Locals :: struct #packed {
	cmd, stream_root: bool,
	expect, str, bits: u32,
}

// `cmd` is 1 where a command may start, and `expect` is what a keyword
// awaits (see `fish_words`), or 5 for the `in` of a `for` loop. `str` is the
// quote of a string that continues from an earlier line or after a `$(`
// closes. `bits` holds one bit per open parenthesis, set for a `$(` inside
// double quotes so its `)` returns to the string.
hl_fish :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_FISH)
	cmd: bool
	expect, str, bits: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Fish_Locals)^
		cmd = saved.cmd
		expect = saved.expect
		str = saved.str
		bits = saved.bits
		stream_root = saved.stream_root
	} else {
		cmd = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.fish
			cmd = saved.cmd
			expect = saved.expect
			str = saved.str
			bits = saved.bits
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Fish_Locals)^ = {cmd = cmd, expect = expect, str = str, bits = bits,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs: u32
		v: u32
		if str != 0 {
			v = fish_string_body(h, str, h.ptr)
			if v == 2 {
				break
			}
			str = 0
			if v != 0 {
				lhs = h.ptr
				h.ptr = lhs + 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				bits = (bits << 1) | 1
				cmd = true
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			cmd = true
			expect = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		// `#` comments only at the start of a word; `a#b` is one word
		if c == '#' && (cmd || lhs == h.src_base || is_space(byte_at(h, lhs - 1))) {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '"' || c == '\'' {
			h.ptr = lhs + 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			str = c
			cmd = false
			expect = 0
			continue
		}
		if c == '$' {
			expect = 0
			if c2 == '(' {
				h.ptr = lhs + 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				bits = bits << 1
				cmd = true
				continue
			}
			cmd = false
			if fish_variable(h) {
				continue
			}
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		hl: u32
		if c == '\\' {
			v = lex_escape_end(h, lhs)
			// `\` before a line break joins the next line to this command
			if in_set(c2, {'\n', '\r'}) {
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				emit_gap(h, h.ptr, v)
				h.ptr = v
				continue
			}
			// the most hex digits after `\x`, `\u`, or `\U`
			hl = 2 if (c2 | ' ') == 'x' else (4 if c2 == 'u' else u32(c2 == 'U') << 3)
			if hl != 0 {
				v = scan_hex_run(h, lhs + 2, hl)
			}
			h.ptr = v
			emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
			cmd = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr = lhs + 1
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == '(' {
				bits = bits << 1
			}
			if c == ')' {
				if (bits & 1) != 0 {
					str = 34
					hl = TOKEN_PUNCTUATION_SPECIAL
				}
				bits = bits >> 1
			}
			cmd = c == '('
			expect = 0
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if in_set(c, {'&', ';', '<', '>', '|'}) {
			for {
				h.ptr += 1
				v = byte_in_range(h, h.ptr)
				if !in_set(v, {'&', ';', '<', '>', '|'}) {
					break
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			// `;`, pipes, `&&`, and `&` start a command; redirections do not
			v = byte_at(h, h.ptr - 1)
			cmd = c == ';' || v == '|' || v == '&' && c == '&'
			expect = 0
			continue
		}
		if cmd && c == '!' {
			h.ptr = lhs + 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		// a word runs to a blank, quote, `$`, `\`, bracket, or operator
		scan_ident_run(h, '-')
		rhs := h.ptr
		for h.ptr < h.end {
			v = byte_at(h, h.ptr)
			if in_set(v,
				{'\t', '\n', '', '', '\r', ' ', '"', '$', '&', '\'', '(', ')', ';', '<', '>', '[', '\\', ']', '{', '|', '}'}) {
				break
			}
			h.ptr += 1
			scan_ident_run(h, '-')
		}
		head := cmd
		cmd = false
		// `NAME=value cmd` sets a variable for one command
		if head && rhs > lhs && byte_in_range(h, rhs) == '=' {
			emit(h, TOKEN_VARIABLE, lhs, rhs)
			lhs = rhs + 1
			emit(h, TOKEN_OPERATOR, rhs, lhs)
			emit(h, TOKEN_NONE, lhs, h.ptr)
			cmd = true
			continue
		}
		rhs = h.ptr
		v = expect
		expect = 0
		hl = TOKEN_NONE
		classified: {
			if c == '-' && rhs - lhs > 1 {
				hl = TOKEN_VARIABLE_PARAMETER
				// options come before the name a keyword awaits
				expect = v
				cmd = head
				break classified
			}
			if v == 5 {
				if rhs - lhs == 2 && match_at(h, lhs, "in") {
					hl = TOKEN_KEYWORD_CONTROL
				}
				break classified
			}
			if v != 0 {
				hl = TOKEN_FUNCTION_DEFINITION if v == 2 else TOKEN_VARIABLE
				expect = 5 if v == 4 else 0
				break classified
			}
			if head {
				hl = TOKEN_FUNCTION
				v = keyword_value(h, &fish_words, lhs, rhs)
				if i32(v) >= 0 {
					hl = v & 255
					v = v >> 8
					cmd = v == 1
					expect = v if v >= 2 else 0
				}
				break classified
			}
			if is_digit(c) {
				h.ptr = lhs
				lex_scan_number(h)
				if h.ptr == rhs {
					hl = TOKEN_NUMBER
				}
				h.ptr = rhs
			}
		}
		emit(h, hl, lhs, rhs)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.fish, Fish_Carry{cmd = cmd, expect = expect, str = str, bits = bits})
		h.stream_depth = false
	}
}
