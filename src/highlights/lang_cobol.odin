// Ported from pierre/packages/highlights/src/langs/cobol.wat (Apache-2.0)
#+private
package highlights

// Lowercase words. Bits 8-9 capture the next word: 1 a paragraph after
// PERFORM, THRU, or GO TO, 3 a PIC string. Bit 10 (IS, TO) keeps a capture
// armed. `than`, `indexed`, and `returning` collide and are matched directly.
cobol_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if else evaluate when other until varying stop run exit goback continue next sentence " +
		"call then invalid"},
	{TOKEN_KEYWORD_CONTROL + 256, "perform thru through go"},
	{TOKEN_KEYWORD_DECLARATION + 256, "function"},
	{TOKEN_KEYWORD_DECLARATION + 768, "pic picture"},
	{TOKEN_KEYWORD_DECLARATION,
		"identification id environment data procedure division section configuration input-output " +
		"file-control working-storage local-storage linkage file fd sd screen program-id author " +
		"date-written source-computer object-computer special-names select assign organization " +
		"access record key status copy filler redefines occurs depending value values usage " +
		"external global ascending descending program sequential random dynamic"},
	{TOKEN_KEYWORD,
		"exec move add subtract multiply divide compute display accept open close read write " +
		"rewrite delete start return sort merge string unstring inspect initialize set search " +
		"tallying replacing converting delimited by size pointer into from giving remainder " +
		"rounded on error overflow exception using reference content input output extend i-o with " +
		"no advancing after before page upon counting initial characters for of in are equal " +
		"greater less line lines end corresponding times leading trailing"},
	{TOKEN_KEYWORD + 1024, "is to"},
	{TOKEN_KEYWORD_OPERATOR, "and or not"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN,
		"zero zeros zeroes space spaces high-value high-values low-value low-values quote quotes " +
		"null nulls all"},
	{TOKEN_TYPE_BUILTIN, "binary comp comp-3 comp-5 computational packed-decimal index"},
}}

@(init, private = "file")
cobol_words_init :: proc "contextless" () {
	keyword_table_init(&cobol_words)
}

cobol_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	v := keyword_value(h, &cobol_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
	if i32(v) >= 0 {
		return v
	}
	w := load64(h, LOWER_SCRATCH)
	// `END-OF-FILE` is a name
	if n > 4 && u32(w) == pack32("end-") {
		v = keyword_value(h, &cobol_words, LOWER_SCRATCH + 4, LOWER_SCRATCH + n) & 255
		if v == TOKEN_KEYWORD || v == TOKEN_KEYWORD_CONTROL {
			return TOKEN_KEYWORD_CONTROL
		}
		return NONE
	}
	if n == 4 && u32(w) == pack32("than") || n == 9 && w == pack64("returnin") && byte_at(h, LOWER_SCRATCH + 8) == 'g' {
		return TOKEN_KEYWORD
	}
	if n == 7 && (w & 0xffffffffffffff) == pack64("indexed") {
		return TOKEN_KEYWORD_DECLARATION
	}
	return NONE
}

// The free-format flag after the line at `p`: 1 for a word in columns 1-6,
// 1 or 0 for `>>SOURCE ... FREE` or `FIXED`, else `free`.
cobol_source_format :: proc(h: ^Lexer, p: u32, free: bool) -> bool {
	p := p
	w := lex_skip_space_at(h, p) - p
	p += w
	eol := byte_in_range(h, p)
	if w < 6 && is_letter(eol) {
		return true
	}
	if eol != '>' {
		return free
	}
	eol = lex_find_either(h, p, '\n', '\r')
	if p + 8 > eol || ((load64(h, p) | 0x2020202020202020) & 0xffffffffffffffff) != pack64(">>source") {
		return free
	}
	for {
		p += 1
		if p + 4 > eol {
			break
		}
		w = load32(h, p) | 0x20202020
		if w == pack32("free") {
			return true
		}
		if w == pack32("fixe") {
			return false
		}
	}
	return free
}

// Saved when a chunk ends and loaded when the next one starts.
Cobol_Carry :: struct #packed {
	col, area, expect: u32,
	free_form: bool,
}

// Saved when the main loop stops inside a long line.
Cobol_Locals :: struct #packed {
	col, area, expect: u32,
	free_form, stream_root: bool,
}

// A line is fixed format when columns 1-6 hold digits or blanks and column 7
// an indicator; then columns 1-6 and 73+ are comments. `col`: 0 at a line
// start, 1 before a first token in area A, 2 else. `area`: the end of the
// fixed-format code area, or 0. `free_form`: 1 when no line is fixed format.
hl_cobol :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_COBOL)
	col, area, expect: u32
	free_form, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Cobol_Locals)^
		col = saved.col
		area = saved.area
		expect = saved.expect
		free_form = saved.free_form
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.cobol
			col = saved.col
			area = saved.area
			expect = saved.expect
			free_form = saved.free_form
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Cobol_Locals)^ = {col = col, area = area, expect = expect, free_form = free_form,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs: u32
		if area != 0 && h.ptr >= area {
			lhs = h.ptr
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			lex_line_comment(h, 0, TOKEN_COMMENT)
			area = 0
		}
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		if in_set(c, {'\n', '\r'}) {
			h.ptr = lhs + 1
			emit_gap(h, lhs, h.ptr)
			col = 0
			area = 0
			continue
		}
		c2: u32
		p: u32
		n: bool
		if col == 0 {
			p = lhs
			n = false
			free: {
				if free_form {
					break free
				}
				for {
					c2 = byte_in_range(h, p)
					if c2 != ' ' && !is_digit(c2) {
						break free
					}
					n = n || c2 != ' '
					p += 1
					if p >= lhs + 6 {
						break
					}
				}
				c2 = byte_in_range(h, p)
				if !in_set(c2, {' ', '*', '-', '/', 'D', 'd'}) {
					break free
				}
				if (c2 | ' ') == 'd' && byte_in_range(h, p + 1) != ' ' {
					break free
				}
				if n {
					emit(h, TOKEN_COMMENT, lhs, p)
				} else {
					emit_gap(h, lhs, p)
				}
				h.ptr = p
				if c2 == '*' || c2 == '/' {
					lex_line_comment(h, 0, TOKEN_COMMENT)
					col = 2
					continue
				}
				area = utf8_span_end(h, lhs + 72, h.end)
				if c2 != ' ' {
					h.ptr = p + 1
					emit(h, TOKEN_OPERATOR if c2 == '-' else TOKEN_PREPROC, p, h.ptr)
				}
				// a continuation line has no area A
				col = 1 if c2 != '-' && lex_skip_space_at(h, h.ptr) - lhs <= 10 else 2
				continue
			}
			free_form = cobol_source_format(h, lhs, free_form)
			col = 1 if lex_skip_space_at(h, lhs) - lhs <= 3 else 2
		}
		if is_space(c) {
			h.ptr = lex_skip_space_at(h, lhs)
			if h.ptr == lhs {
				h.ptr = lhs + 1
			}
			emit_gap(h, lhs, h.ptr)
			continue
		}
		c2 = byte_in_range(h, lhs + 1)
		lim := area if area != 0 else h.end
		first := col == 1
		col = 2
		want := expect
		expect = 0
		if c == '*' && c2 == '>' || c == '>' && c2 == '>' {
			lex_line_comment(h, 2, TOKEN_COMMENT if c == '*' else TOKEN_PREPROC)
			expect = want
			if c == '>' {
				free_form = cobol_source_format(h, lhs, free_form)
			}
			continue
		}
		// a period, comma, or semicolon after a PIC string is a separator
		if want == 3 && ((c | ' ') != 'i' || (c2 | ' ') != 's' || !is_space(byte_in_range(h, lhs + 2))) {
			for {
				h.ptr += 1
				if h.ptr >= lim {
					break
				}
				if is_space(byte_at(h, h.ptr)) {
					break
				}
			}
			c = byte_at(h, h.ptr - 1)
			if h.ptr > lhs + 1 && in_set(c, {',', '.', ':', ';'}) {
				h.ptr -= 1
			}
			emit(h, TOKEN_TYPE, lhs, h.ptr)
			continue
		}
		outer: u32
		if c == '"' || c == '\'' {
			outer = h.end
			h.end = lim
			lex_raw_string(h, c, false, TOKEN_STRING)
			h.end = outer
			continue
		}
		// a hyphen joins a digit run to a name; not after a leading `.`, or the name
		// scan would not advance
		n = is_ident_start(c) && c != '$'
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			n = is_digit(c) && byte_in_range(h, h.ptr) == '-' && is_ident_continue(byte_in_range(h, h.ptr + 1))
			if !n {
				h.ptr = lim if h.ptr > lim else h.ptr
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				continue
			}
		}
		hl: u32
		if n {
			h.ptr = lhs
			scan_ident_run(h, '-')
			h.ptr = lim if h.ptr > lim else h.ptr
			// a name never ends with a hyphen: `A -` is a subtraction
			for h.ptr > lhs + 1 {
				if byte_at(h, h.ptr - 1) != '-' {
					break
				}
				h.ptr -= 1
			}
			rhs := h.ptr
			c2 = byte_in_range(h, rhs)
			if rhs == lhs + 1 && (c2 == '"' || c2 == '\'') {
				emit(h, TOKEN_STRING, lhs, rhs)
				outer = h.end
				h.end = lim
				lex_raw_string(h, c2, false, TOKEN_STRING)
				h.end = outer
				continue
			}
			kind := cobol_word_hl(h, lhs, rhs)
			if i32(kind) >= 0 {
				hl = kind & 255
				expect = want if (kind & 1024) != 0 else (kind >> 8) & 3
			} else {
				hl = TOKEN_VARIABLE
				if want != 0 {
					hl = TOKEN_FUNCTION
				}
				if first {
					p = lex_skip_space_at(h, rhs)
					if c2 == '.' ||
						p + 7 <= lim && ((load64(h, p) | 0x2020202020202020) & 0xffffffffffffff) == pack64("section") {
						hl = TOKEN_FUNCTION_DEFINITION
					}
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if in_set(c, {'(', ')', '[', ']'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if in_set(c, {',', '.', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'%', '&', '*', '+', '-', '/', '<', '=', '>'}) {
			hl = TOKEN_OPERATOR
			// never the start of a `*>` comment
			p = byte_in_range(h, lhs + 2)
			if in_set(c2, {'%', '&', '*', '+', '-', '/', '<', '=', '>'}) && (c2 != '*' || p != '>') {
				h.ptr = lhs + 2
			}
		}
		h.ptr = utf8_span_end(h, h.ptr, lim)
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.cobol,
			Cobol_Carry{col = col, area = area, expect = expect, free_form = free_form})
		h.stream_depth = false
	}
}
