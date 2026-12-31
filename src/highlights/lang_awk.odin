// Ported from pierre/packages/highlights/src/langs/awk.wat (Apache-2.0)
#+private
package highlights

// Bit 8: an operand follows, so `/` opens a regex. Bit 9: `function`.
awk_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL + 256, "if else while for do return exit switch case default"},
	{TOKEN_KEYWORD_CONTROL, "break continue next nextfile"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function func"},
	{TOKEN_KEYWORD, "BEGIN END BEGINFILE ENDFILE"},
	{TOKEN_KEYWORD + 256, "getline print printf delete"},
	{TOKEN_KEYWORD_OPERATOR + 256, "in"},
	{TOKEN_VARIABLE_SPECIAL,
		"NR NF FS OFS RS ORS FNR FILENAME SUBSEP RSTART RLENGTH ENVIRON ARGV ARGC CONVFMT OFMT RT " +
		"IGNORECASE PROCINFO"},
	{TOKEN_FUNCTION, "length"},
}}

@(init, private = "file")
awk_words_init :: proc "contextless" () {
	keyword_table_init(&awk_words)
}

// A `[...]` bracket expression may hold a slash.
awk_regex :: proc(h: ^Lexer) {
	class: bool
	lhs := h.ptr
	h.ptr += 1
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if in_set(c, {'\n', '\r'}) {
			break
		}
		h.ptr += 1
		if c == '\\' {
			c = byte_in_range(h, h.ptr)
			if !in_set(c, {'\n', '\r'}) {
				h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
			}
			continue
		}
		if c == '[' {
			class = true
		}
		if c == ']' {
			class = false
		}
		if c == '/' && !class {
			break
		}
	}
	emit(h, TOKEN_STRING_REGEX, lhs, h.ptr)
}

// Saved when a chunk ends and loaded when the next one starts.
Awk_Carry :: struct #packed {
	div: bool,
	fn: u32,
}

// Saved when the main loop stops inside a long line.
Awk_Locals :: struct #packed {
	div, stream_root: bool,
	fn: u32,
}

// `div`: 1 where `/` divides, 0 where it opens a regex. `fn`: 1 after
// `function`, 2 after its name, 3 in its parameters.
hl_awk :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_AWK)
	div: bool
	fn: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Awk_Locals)^
		div = saved.div
		fn = saved.fn
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.awk
			div = saved.div
			fn = saved.fn
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Awk_Locals)^ = {div = div, fn = fn, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		// a line break ends the statement, so a pattern or regex may follow
		if lex_gap_has_break(h, gap, h.ptr) {
			div = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			lex_string(h, '"', false, TOKEN_STRING)
			div = true
			continue
		}
		if c == '/' && !div {
			awk_regex(h)
			div = true
			continue
		}
		h.ptr = lhs + 1
		c2 := byte_in_range(h, h.ptr)
		if c == '$' {
			scan_ident_run(h, '_')
			div = h.ptr > lhs + 1
			emit(h, TOKEN_VARIABLE_SPECIAL if div else TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		if c == '@' && is_ident_start(c2) {
			scan_ident_run(h, '_')
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			continue
		}
		v: u32
		if is_ident_start(c) {
			scan_ident_run(h, '_')
			v = keyword_value(h, &awk_words, lhs, h.ptr)
			div = true
			hl: u32
			if i32(v) >= 0 {
				hl = v & 255
				div = (v & 256) == 0
				if (v & 512) != 0 {
					fn = 1
				}
			} else {
				hl = TOKEN_FUNCTION if byte_in_range(h, h.ptr) == '(' else TOKEN_VARIABLE
				if fn == 3 {
					hl = TOKEN_VARIABLE_PARAMETER
				}
				if fn == 1 {
					hl = TOKEN_FUNCTION_DEFINITION
					fn = 2
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			h.ptr = lhs
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			div = true
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			div = c == ')' || c == ']'
			if c == '(' && fn == 2 {
				fn = 3
			}
			if c == '{' || c == ')' && fn == 3 {
				fn = 0
			}
			continue
		}
		if c == ',' || c == ';' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			div = false
			continue
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
			for {
				v = byte_in_range(h, h.ptr)
				if v == '/' {
					break
				}
				if !in_set(v, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			// `++` and `--` follow their operand
			div = h.ptr - lhs == 2 && byte_at(h, lhs + 1) == c && (c == '+' || c == '-')
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.awk, Awk_Carry{div = div, fn = fn})
		h.stream_depth = false
	}
}
