// Ported from pierre/packages/highlights/src/langs/sas.wat (Apache-2.0)
#+private
package highlights

// Lowercase words. Bits above the token: 256 a statement whose `name=`
// pairs are options, 512 a word that is a function before a glued `(`,
// 1024 a macro statement that needs its `%`, 2048 a keyword only where it
// starts a statement (`weight` is also a common column), 4096 the next
// name is a procedure or macro reference, 8192 the next name defines a
// macro, 16384 a statement that starts data lines. `while` and `return` share their
// hash features with `where` and `retain` and are matched directly.
sas_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if then else do end to until select when otherwise leave continue stop abort goto link"},
	{TOKEN_KEYWORD + 256, "set merge update modify output ods options libname filename infile file"},
	{TOKEN_KEYWORD,
		"by where call title footnote create from as group order having distinct into join on " +
		"inner outer full union insert values calculated desc descending delete"},
	{TOKEN_KEYWORD + 2048,
		"keep drop retain rename format informat label attrib class var model tables table id freq " +
		"weight array"},
	{TOKEN_KEYWORD + 512, "input put left right"},
	{TOKEN_KEYWORD + 2560, "length sum"},
	{TOKEN_KEYWORD_OPERATOR, "and or not in eq ne gt lt ge le like between is"},
	{TOKEN_KEYWORD_OPERATOR + 512, "missing"},
	{TOKEN_KEYWORD_DECLARATION + 4352, "proc"},
	{TOKEN_KEYWORD_DECLARATION + 256, "data"},
	{TOKEN_KEYWORD_DECLARATION, "run quit"},
	{TOKEN_KEYWORD_DECLARATION + 9216, "macro"},
	{TOKEN_KEYWORD_DECLARATION + 5120, "mend"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "let global local"},
	{TOKEN_KEYWORD_IMPORT, "include"},
	{TOKEN_KEYWORD + 16384, "datalines cards datalines4 cards4"},
}}

@(init, private = "file")
sas_words_init :: proc "contextless" () {
	keyword_table_init(&sas_words)
}

// The table value of the word [lhs,rhs) compared case-insensitively, or -1.
sas_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	v := keyword_value(h, &sas_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
	if i32(v) >= 0 {
		return v
	}
	w := load64(h, LOWER_SCRATCH)
	if n == 5 && (w & 0xffffffffff) == pack64("while") || n == 6 && (w & 0xffffffffffff) == pack64("return") {
		return TOKEN_KEYWORD_CONTROL
	}
	// `title2` and `footnote3` number their lines
	m := n
	for m != 0 {
		if !is_digit(byte_at(h, LOWER_SCRATCH - 1 + m)) {
			break
		}
		m -= 1
	}
	if m < n && (m == 5 && (w & 0xffffffffff) == pack64("title") || m == 8 && w == pack64("footnote")) {
		return TOKEN_KEYWORD
	}
	return NONE
}

// The end of a format's `.` at `p` and its decimal digits, as in `comma10.2`.
sas_format_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	p += 1
	for is_digit(byte_in_range(h, p)) {
		p += 1
	}
	return p
}

// Data lines after DATALINES; or CARDS; run until a line that holds `;`
// (`;;;;` for DATALINES4). Return `mode` while the lines continue past
// `h.end`, or 0 at the closing line, which the caller lexes as code.
sas_cards :: proc(h: ^Lexer, mode: u32) -> u32 {
	for {
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			return mode
		}
		lhs = h.ptr
		p := scan_find_special(h, lhs, h.end, ';', false, true)
		h.ptr = p
		if byte_in_range(h, p) == ';' {
			if mode != 4 || p + 4 <= h.end && match_at(h, p, ";;;;") {
				h.ptr = lhs
				return 0
			}
			scan_to_line_end(h)
		}
		emit(h, TOKEN_STRING, lhs, h.ptr)
	}
	unreachable()
}

// Saved when a chunk ends and loaded when the next one starts.
Sas_Carry :: struct #packed {
	stmt, opts: bool,
	paren, expect, cards: u32,
}

// Saved when the main loop stops inside a long line.
Sas_Locals :: struct #packed {
	stmt, opts, stream_root: bool,
	paren, expect, cards: u32,
}

// `stmt` is 1 at a statement start, where `*` opens a comment and data
// lines can begin. `opts` is 1 in a statement whose `name=` pairs are
// options when `paren`, the open parentheses, is 0 or 1. `expect` is 1 when
// the next name is a procedure or macro reference and 2 when it defines a
// macro. `cards` is the data lines mode of `sas_cards`. All are checkpointed.
hl_sas :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SAS)
	stmt, opts: bool
	paren, expect, cards: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Sas_Locals)^
		stmt = saved.stmt
		opts = saved.opts
		paren = saved.paren
		expect = saved.expect
		cards = saved.cards
		stream_root = saved.stream_root
	} else {
		stmt = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.sas
			stmt = saved.stmt
			opts = saved.opts
			paren = saved.paren
			expect = saved.expect
			cards = saved.cards
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Sas_Locals)^ = {stmt = stmt, opts = opts, paren = paren, expect = expect, cards = cards,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if cards != 0 {
			cards = sas_cards(h, cards)
		}
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		at_stmt := stmt
		stmt = false
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			stmt = at_stmt
			continue
		}
		// `* text;` and `%* text;` are comment statements
		if at_stmt && (c == '*' || c == '%' && c2 == '*') {
			h.ptr = lex_find_byte(h, lhs, ';')
			if h.ptr < h.end {
				h.ptr += 1
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
			} else {
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				stream_set_fixed32(h, ';', 1, TOKEN_COMMENT)
			}
			stmt = true
			continue
		}
		// a doubled quote closes and reopens, so `'It''s'` stays one span
		if c == '"' || c == '\'' {
			lex_raw_string(h, c, true, TOKEN_STRING)
			continue
		}
		p: u32
		// `&name`, `&&name`, and `&name.` macro variables
		if c == '&' {
			p = lhs
			for {
				p += 1
				if byte_in_range(h, p) != '&' {
					break
				}
			}
			c2 = byte_in_range(h, p)
			if is_ident_start(c2) && c2 != '$' {
				h.ptr = p
				scan_ident_run(h, '_')
				if byte_in_range(h, h.ptr) == '.' {
					h.ptr += 1
				}
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
				continue
			}
			// one token for a run of `&`, so no `&` rescans it
			if p > lhs + 1 {
				h.ptr = p
				emit(h, TOKEN_OPERATOR, lhs, p)
				continue
			}
		}
		// `$`, `$20`, and `char10`.` character formats
		if c == '$' {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			if byte_in_range(h, h.ptr) == '.' {
				h.ptr = sas_format_end(h, h.ptr)
			}
			emit(h, TOKEN_TYPE, lhs, h.ptr)
			continue
		}
		pct := c == '%' && is_ident_start(c2) && c2 != '$'
		hl: u32
		if pct || is_ident_start(c) && c != '$' {
			h.ptr = lhs + u32(pct)
			scan_ident_run(h, '_')
			rhs := h.ptr
			c2 = byte_in_range(h, rhs)
			v: u32
			if c2 == '.' && !pct {
				p = rhs + 1
				c2 = byte_in_range(h, p)
				// `date9.` and `best.` are formats
				if !is_ident_start(c2) || c2 == '$' {
					h.ptr = sas_format_end(h, rhs)
					emit(h, TOKEN_TYPE, lhs, h.ptr)
					continue
				}
				// `first.id` and `last.id` flag BY groups; `lib.member` names a data set
				v = load32(h, lhs) | 0x20202020
				hl = TOKEN_NAMESPACE
				if rhs == lhs + 4 && v == pack32("last") ||
					rhs == lhs + 5 && v == pack32("firs") && (byte_at(h, lhs + 4) | ' ') == 't' {
					hl = TOKEN_VARIABLE_SPECIAL
				}
				emit(h, hl, lhs, rhs)
				emit(h, TOKEN_PUNCTUATION_DELIMITER, rhs, p)
				h.ptr = p
				scan_ident_run(h, '_')
				emit(h, TOKEN_VARIABLE, p, h.ptr)
				expect = 0
				continue
			}
			// the `d`, `dt`, `t`, `x`, `b`, or `n` suffix of `'01jan2020'd`
			if lhs > h.src_base && (byte_at(h, lhs - 1) == '"' || byte_at(h, lhs - 1) == '\'') {
				p = rhs - lhs
				if p == 1 && in_set(c, {'B', 'D', 'N', 'T', 'X', 'b', 'd', 'n', 't', 'x'}) ||
					p == 2 && (load16(h, lhs) | 0x2020) == pack32("dt") {
					emit(h, TOKEN_STRING_SPECIAL, lhs, rhs)
					continue
				}
			}
			v = sas_word_hl(h, lhs + u32(pct), rhs)
			if (v & 1024) != 0 && !pct || (v & 2048) != 0 && !at_stmt {
				v = NONE
			}
			p = lex_skip_space_at(h, rhs)
			// the byte after the name and its blanks
			after := byte_in_range(h, p)
			if at_stmt && i32(v) >= 16384 && after == ';' {
				emit(h, TOKEN_KEYWORD, lhs, rhs)
				emit_gap(h, rhs, p)
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
				p = h.ptr
				scan_to_line_end(h)
				emit(h, TOKEN_NONE, p, h.ptr)
				cards = 4 if byte_at(h, rhs - 1) == '4' else 1
				stmt = true
				opts = false
				paren = 0
				expect = 0
				continue
			}
			hl = TOKEN_FUNCTION if pct else TOKEN_VARIABLE
			if i32(v) >= 0 {
				hl = v & 255
			}
			eq := after == '=' && byte_in_range(h, p + 1) != '='
			if expect != 0 {
				hl = TOKEN_FUNCTION_DEFINITION if expect == 2 else TOKEN_FUNCTION
				expect = 0
			} else {
				// `file = 1;` assigns a variable that shares a statement's name
				if at_stmt && eq && !pct {
					hl = TOKEN_VARIABLE
					v = NONE
				}
				if i32(v) >= 0 {
					expect = (v >> 12) & 3
					if at_stmt && (v & 256) != 0 {
						opts = true
					}
				}
				if opts && paren <= 1 && eq {
					hl = TOKEN_VARIABLE_PARAMETER
				} else {
					// in an option statement `a(keep=x)` is a data set with options
					if c2 == '(' && (!opts || paren != 0) && (i32(v) < 0 || (v & 512) != 0) {
						hl = TOKEN_FUNCTION
					} else {
						// `_n_`, `_error_`, and `_null_` are automatic names
						if i32(v) < 0 && !pct && c == '_' && rhs - lhs > 2 && byte_at(h, rhs - 1) == '_' {
							hl = TOKEN_VARIABLE_SPECIAL
						}
					}
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			// `8.` is a numeric format of width 8
			if byte_in_range(h, h.ptr) == '.' {
				h.ptr += 1
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// `.` is a missing value; `.A` through `.Z` and `._` are special ones
		if c == '.' {
			h.ptr = lhs + 1
			if is_ident_start(c2) && c2 < 0x80 && c2 != '$' && !is_ident_continue(byte_in_range(h, lhs + 2)) {
				h.ptr = lhs + 2
			}
			emit(h, TOKEN_CONSTANT_BUILTIN, lhs, h.ptr)
			continue
		}
		if in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
			h.ptr = lhs + 1
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
					break
				}
				// `=&name` and `=%name` start macro text; `/*` a comment
				if c == '&' || c == '%' || c == '/' && byte_in_range(h, h.ptr + 1) == '*' {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if c == ';' {
			hl = TOKEN_PUNCTUATION_DELIMITER
			stmt = true
			opts = false
			paren = 0
			expect = 0
		}
		if c == ',' {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == '(' {
				paren += 1
			}
			if c == ')' && paren != 0 {
				paren -= 1
			}
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.sas,
			Sas_Carry{stmt = stmt, opts = opts, paren = paren, expect = expect, cards = cards})
		h.stream_depth = false
	}
}
