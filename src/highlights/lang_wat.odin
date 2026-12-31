// Ported from pierre/packages/highlights/src/langs/wat.wat (Apache-2.0)
#+private
package highlights

// group order is the dispatch order in `wat_word_hl` below
wat_words := Keyword_Table{groups = {
	// 1: value types
	{0, "i32 i64 f32 f64 v128"},
	// 2: control; longer words are matched in `wat_word_hl`
	{0, "if br end call else loop then block br_if return"},
	// 3: module fields and declarations
	{0,
		"mut nop data elem func type start local param table global memory export import module " +
		"result"},
}}

@(init, private = "file")
wat_words_init :: proc "contextless" () {
	keyword_table_init(&wat_words)
}

// Highlight for the bare word [`lhs`,`rhs`). Every table word is at most six
// bytes, so the lookup's length check rejects the dotted instructions that
// dominate real wat in one compare; a miss falls back to the dot scan, which
// makes `local.get` and friends functions and everything else a keyword.
wat_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	// Numeric atoms include their sign, trailing dot, and NaN payload.
	p := lhs
	c := byte_at(h, p)
	if c == '+' || c == '-' {
		p += 1
	}
	if p < rhs && is_digit(byte_at(h, p)) {
		return TOKEN_NUMBER
	}
	c = load32(h, p) & 0xffffff
	if rhs - p == 3 && (c == pack32("inf") || c == pack32("nan")) {
		return TOKEN_NUMBER
	}
	if rhs - p > 6 && match_at(h, p, "nan:0x") {
		p += 6
		for is_hex(byte_at(h, p)) {
			p += 1
			if p == rhs {
				return TOKEN_NUMBER
			}
			if byte_at(h, p) == '_' {
				p += 1
			}
			if p >= rhs {
				break
			}
		}
	}
	g := keyword_group(h, &wat_words, lhs, rhs)
	if g == 1 {
		return TOKEN_TYPE_BUILTIN
	}
	if g == 2 {
		return TOKEN_KEYWORD_CONTROL
	}
	if g != 0 {
		return TOKEN_KEYWORD
	}
	p = lhs
	for p < rhs {
		c = byte_at(h, p)
		if c == '.' {
			return TOKEN_FUNCTION
		}
		p += 1
	}
	// kept out of line so this function stays small enough to inline
	return wat_long_word_hl(h, lhs, rhs)
}

// words longer than every table word: control for `br_table` and friends, else keyword
wat_long_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	p := rhs - lhs
	if p == 8 && match_at(h, lhs, "br_table") ||
		p == 11 && (match_at(h, lhs, "unreachable") || match_at(h, lhs, "return_call")) ||
		p == 13 && match_at(h, lhs, "call_indirect") {
		return TOKEN_KEYWORD_CONTROL
	}
	return TOKEN_KEYWORD
}

wat_block_comment :: proc(h: ^Lexer) {
	lhs := h.ptr
	depth: u32 = 1
	h.ptr += 2
	for {
		h.ptr = lex_find_either(h, h.ptr, '(', ';')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		next := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		if c == '(' && next == ';' {
			depth += 1
			h.ptr += 2
			continue
		}
		if c == ';' && next == ')' {
			depth -= 1
			h.ptr += 2
			if depth == 0 {
				break
			}
			continue
		}
		h.ptr += 1
	}
	emit(h, TOKEN_COMMENT, lhs, h.ptr)
	stream_set_nested(h, depth, pack32("(;"), pack32(";)"), TOKEN_COMMENT)
}

// Advance `h.ptr` over a wat name or bare word: any byte up to whitespace, a
// quote, a paren, or `;`. Names are mostly identifier bytes - dotted
// instructions also pass `.` as `extra` - so a SIMD identifier run covers
// each token in one step, and only the rarer punctuation inside a name
// (`a`-b`, `!`, `+`) takes the per-byte path before restarting the run.
wat_scan_name :: proc(h: ^Lexer, extra: u32) {
	for {
		scan_ident_run(h, extra)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if is_space(c) || in_set(c, {'"', '(', ')', ';'}) {
			break
		}
		h.ptr += 1
	}
}

// a backslash before a line break is a lone escape: WAT strings are one line
wat_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	e := scan_hex_run(h, p + 1, 2)
	if e == p + 3 {
		return e
	}
	c := byte_in_range(h, p + 1)
	if is_newline(c) {
		return p + 1
	}
	if c == 'u' && byte_in_range(h, p + 2) == '{' {
		e = scan_hex_run(h, p + 3, 6)
		if e > p + 3 && byte_in_range(h, e) == '}' {
			return e + 1
		}
	}
	return utf8_span_end(h, p + 2, h.end)
}

// Saved when the main loop stops inside a long line.
Wat_Locals :: struct #packed {
	stream_root: bool,
}

hl_wat :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_WASM)
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Wat_Locals)^
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Wat_Locals)^ = {stream_root = stream_root}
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
		if c == ';' && next == ';' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '(' && next == ';' {
			wat_block_comment(h)
			continue
		}
		if c == '"' {
			wat_string(h, '"', false, TOKEN_STRING)
			continue
		}
		if c == '$' {
			h.ptr += 1
			wat_scan_name(h, 0)
			emit(h, TOKEN_VARIABLE, lhs, h.ptr)
			continue
		}
		if c == '(' || c == ')' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		wat_scan_name(h, '.')
		// the word run always advances: whitespace, quotes, parens and `;` are
		// the only stop bytes, and each is consumed by a branch above
		emit(h, wat_word_hl(h, lhs, h.ptr), lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}

wat_string_body :: proc(h: ^Lexer, quote: u32, multiline: bool, hl, seg: u32) -> u32 {
	seg := seg
	status: u32
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, !multiline)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			status = 1
			break
		}
		// a raw line break: unterminated, left unconsumed
		if c != '\\' {
			break
		}
		emit(h, hl, seg, h.ptr)
		e := wat_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		if h.ptr == h.end && h.ptr > seg && is_newline(byte_at(h, h.ptr - 1)) {
			status = 2
		}
		seg = h.ptr
	}
	emit(h, hl, seg, h.ptr)
	return status
}

wat_string :: proc(h: ^Lexer, quote: u32, multiline: bool, hl: u32) {
	lhs := h.ptr
	h.ptr += 1
	status := wat_string_body(h, quote, multiline, hl, lhs)
	if h.streaming && h.ptr == h.eof && status != 1 && (multiline || status == 2) {
		h.stream_mode = 2
		h.stream_a = quote
		h.stream_b = u32(multiline)
		h.stream_hl = hl
	}
}
