// Ported from pierre/packages/highlights/src/langs/bsl.wat (Apache-2.0)
#+private
package highlights

@(rodata)
BSL_FOLD := "ABVGDE@ZIJKLMNOPRSTUFHCQWX$Y!#.-"

// Folded words. Token in the low byte; the high byte captures the next
// name: 1 a routine, 2 a type. `КонецПопытки` (KONECPOPYTKI) and
// `except` share their hashes with `КонецФункции` and `export` and are
// matched directly.
bsl_words := Keyword_Table{groups = {
	// Функция
	{TOKEN_KEYWORD_DECLARATION + 256, "PROCEDURA procedure FUNKCI- function"},
	// Новый
	{TOKEN_KEYWORD + 512, "NOVYJ new"},
	// Экспорт
	{TOKEN_KEYWORD_DECLARATION, "KONECPROCEDURY endprocedure KONECFUNKCII endfunction PEREM var ZNAQ val #KSPORT export"},
	// Перейти
	{TOKEN_KEYWORD_CONTROL,
		"ESLI if TOGDA then INAQEESLI elsif INAQE else KONECESLI endif DL- for KA@DOGO each IZ in " +
		"PO to CIKL do KONECCIKLA enddo POKA while POPYTKA try ISKL.QENIE endtry VOZVRAT return " +
		"PRODOL@IT! continue PRERVAT! break VYZVAT!ISKL.QENIE raise PEREJTI goto"},
	// Выполнить
	{TOKEN_KEYWORD, "ASINH async @DAT! await VYPOLNIT! execute"},
	// НЕ
	{TOKEN_KEYWORD_OPERATOR, "ILI or NE not and"},
	// Ложь
	{TOKEN_BOOLEAN, "ISTINA true LO@! false"},
	// Неопределено
	{TOKEN_CONSTANT_BUILTIN, "NEOPREDELENO undefined null"},
}}

@(init, private = "file")
bsl_words_init :: proc "contextless" () {
	keyword_table_init(&bsl_words)
}

// Folded query words. Token in the low byte; bits 8-9 are 3 when a table
// path follows; bit 10 marks a word that starts query text.
sdbl_words := Keyword_Table{groups = {
	// ВЫБРАТЬ
	{TOKEN_KEYWORD + 1024, "VYBRAT! select"},
	// УНИЧТОЖИТЬ
	{TOKEN_KEYWORD + 1792, "UNIQTO@IT! drop"},
	// ПОМЕСТИТЬ
	{TOKEN_KEYWORD + 768, "IZ from SOEDINENIE join POMESTIT! into"},
	// УБЫВ
	{TOKEN_KEYWORD,
		"RAZREWENNYE allowed RAZLIQNYE distinct PERVYE top GDE where KAK as LEVOE left PRAVOE " +
		"right VNUTRENNEE inner POLNOE full VNEWNEE outer PO by on SGRUPPIROVAT! group UPOR-DOQIT! " +
		"order IME.XIE having OB$EDINIT! union VSE all ITOGI totals VOZR asc UBYV desc"},
	// КОНЕЦ
	{TOKEN_KEYWORD_CONTROL, "VYBOR case KOGDA when TOGDA then INAQE else KONEC end"},
	// ЕСТЬ
	{TOKEN_KEYWORD_OPERATOR, "ILI or NE not ME@DU between PODOBNO like EST! is and in"},
	// ЛОЖЬ
	{TOKEN_BOOLEAN, "ISTINA true LO@! false"},
	// НЕОПРЕДЕЛЕНО
	{TOKEN_CONSTANT_BUILTIN, "NEOPREDELENO undefined null"},
}}

@(init, private = "file")
sdbl_words_init :: proc "contextless" () {
	keyword_table_init(&sdbl_words)
}

// Copy the word [lhs,rhs) to `LOWER_SCRATCH` for a keyword lookup,
// folded as the `BSL_FOLD` comment says. Return the folded length, or
// 0 when the word holds another non-ASCII character.
bsl_fold :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	lhs := lhs
	n: u32
	if rhs - lhs > 62 {
		return 0
	}
	for lhs < rhs {
		c := byte_at(h, lhs)
		lhs += 1
		if c >= 0x80 {
			// D0 90..BF and D1 80..8F give 0..3F; the low five bits index а..я
			d := byte_at(h, lhs)
			v := (((c & 1) << 6) | (d & 0x3f)) - 0x10
			if (c | 1) != 0xd1 || v >= 0x40 || (d & 0xc0) != 0x80 || lhs >= rhs {
				return 0
			}
			c = u32(BSL_FOLD[v & 31])
			lhs += 1
		} else {
			c |= (u32(c - 'A' < 26) << 5)
		}
		store8(h, LOWER_SCRATCH + n, c)
		n += 1
	}
	return n
}

// Whether the first word at `p`, after blanks, starts query text
// (`ВЫБРАТЬ`, `УНИЧТОЖИТЬ`), so a BSL string from there is a query.
bsl_query_at :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	p = lex_skip_space_at(h, p)
	if !is_name_start(byte_in_range(h, p)) {
		return false
	}
	save := h.ptr
	h.ptr = p
	scan_ident_run(h, '_')
	n := bsl_fold(h, p, h.ptr)
	h.ptr = save
	return (keyword_value(h, &sdbl_words, LOWER_SCRATCH, LOWER_SCRATCH + n) & 0x8400) == 0x400
}

// A string body from `h.ptr` through the closing quote, or to the line end.
// `""` is an escaped quote. Emit from `seg`; return 1 when closed.
bsl_string :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	closed: bool
	for {
		p := scan_find_special(h, h.ptr, h.end, '"', false, true)
		h.ptr = p
		if p >= h.end {
			break
		}
		if byte_at(h, p) != '"' {
			break
		}
		h.ptr = p + 1
		closed = byte_in_range(h, h.ptr) != '"'
		if closed {
			break
		}
		emit(h, TOKEN_STRING, seg, p)
		h.ptr = p + 2
		emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
		seg = h.ptr
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return closed
}

// Query text in a BSL string ends at a lone `"`. Advance `h.ptr` from `p` to
// that quote, the line end, or past the first `""` when `pair` is set.
bsl_query_find :: proc(h: ^Lexer, p: u32, pair: bool) {
	p := p
	for {
		p = scan_find_special(h, p, h.end, '"', false, true)
		if byte_in_range(h, p) != '"' {
			break
		}
		if byte_in_range(h, p + 1) != '"' {
			break
		}
		p += 2
		if pair {
			break
		}
	}
	h.ptr = p
}

hl_bsl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BSL)
	hl_bsl_impl(h, false)
}

hl_sdbl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SDBL)
	hl_bsl_impl(h, true)
}

// Saved when a chunk ends and loaded when the next one starts.
Bsl_Impl_Carry :: struct #packed {
	str, expect: u32,
	params, member: bool,
}

// Saved when the main loop stops inside a long line.
Bsl_Impl_Locals :: struct #packed {
	sdbl, params, member, stream_root: bool,
	str, expect: u32,
}

// `sdbl` selects the query language. In BSL, `str` is 1 inside a string
// that continues on `|` lines (3 while its first line is blank), and 2
// inside a string of query text. `expect` is the pending capture: 1 a
// routine name, 2 a type, 3 a table path, 4 the `(` of a routine.
// `params` is 1 in a parameter list and `member` 1 after `.`.
hl_bsl_impl :: proc(h: ^Lexer, sdbl: bool) {
	sdbl := sdbl
	str, expect: u32
	params, member, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Bsl_Impl_Locals)^
		sdbl = saved.sdbl
		str = saved.str
		expect = saved.expect
		params = saved.params
		member = saved.member
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.bsl_impl
			str = saved.str
			expect = saved.expect
			params = saved.params
			member = saved.member
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Bsl_Impl_Locals)^ = {sdbl = sdbl, str = str, expect = expect, params = params,
				member = member, stream_root = stream_root}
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
		// The first token of a line inside a string: `|` continues it, a
		// comment line keeps it open, anything else ends it.
		if str != 0 && (str != 2 || lex_line_byte_before(h, lhs) == 0) {
			if c == '|' {
				h.ptr = lhs + 1
				if (str == 3) & bsl_query_at(h, h.ptr) {
					str = 2
				}
				if str == 2 {
					emit(h, TOKEN_STRING, lhs, h.ptr)
					continue
				}
				str = u32(!bsl_string(h, lhs))
				continue
			}
			if c == '/' && c2 == '/' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			str = 0
			expect = 0
		}
		q := sdbl || str == 2
		if c == '/' && c2 == '/' {
			if str == 2 {
				bsl_query_find(h, lhs, false)
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
			} else {
				lex_line_comment(h, 2, TOKEN_COMMENT)
			}
			continue
		}
		// every token but a name or `.` ends a capture and a member access
		if !is_name_start(c) {
			if c != '.' {
				member = false
				if c == '(' && expect == 4 {
					params = true
				}
				expect = 0
			}
		}
		if c == '"' {
			h.ptr = lhs + 1
			if str == 2 {
				// `""` delimits a query string; a lone `"` ends the BSL string
				if c2 == '"' {
					bsl_query_find(h, lhs + 2, true)
				} else {
					str = 0
				}
				emit(h, TOKEN_STRING, lhs, h.ptr)
				continue
			}
			if !sdbl & bsl_query_at(h, h.ptr) {
				emit(h, TOKEN_STRING, lhs, h.ptr)
				str = 2
				continue
			}
			// an unclosed BSL string continues on `|` lines
			if !bsl_string(h, lhs) && !sdbl {
				str = 3 if lex_skip_space_at(h, lhs + 1) == h.ptr else 1
			}
			continue
		}
		// `'20240131'` dates
		if c == '\'' && !q {
			h.ptr = scan_find_special(h, lhs + 1, h.end, '\'', false, true)
			if byte_in_range(h, h.ptr) == '\'' {
				h.ptr += 1
			}
			emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
			continue
		}
		// `&НаСервере` annotations, `&Параметр` query parameters, `~Метка` labels
		if (c == '&' || c == '~') && is_name_start(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_LABEL if c == '~' else (TOKEN_VARIABLE_PARAMETER if q else TOKEN_ATTRIBUTE), lhs, h.ptr)
			continue
		}
		// `#Область`, `#Если Сервер Тогда` preprocessor lines
		if c == '#' && !q && lex_line_byte_before(h, lhs) == 0 {
			lex_line_comment(h, 1, TOKEN_PREPROC)
			continue
		}
		hl: u32
		if is_name_start(c) {
			scan_ident_run(h, '_')
			rhs := h.ptr
			c2 = byte_in_range(h, lex_skip_space_at(h, rhs))
			v := NONE
			if !member {
				n := bsl_fold(h, lhs, rhs)
				v = keyword_value(h, &sdbl_words, LOWER_SCRATCH, LOWER_SCRATCH + n) if q else keyword_value(h,
					&bsl_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
				if !q && (n == 12 && match_at(h, LOWER_SCRATCH, "KONECPOP") && match_at(h, LOWER_SCRATCH + 8, "YTKI") ||
					n == 6 && match_at(h, LOWER_SCRATCH, "except")) {
					v = TOKEN_KEYWORD_CONTROL
				}
				// one-letter `И`, and `В` in queries
				if n == 1 {
					n = byte_at(h, LOWER_SCRATCH)
					if n == 'I' || q && n == 'V' {
						v = TOKEN_KEYWORD_OPERATOR
					}
				}
			}
			if i32(v) >= 0 {
				hl = v & 255
				expect = (v >> 8) & 3
			} else {
				hl = TOKEN_VARIABLE
				if params {
					hl = TOKEN_VARIABLE_PARAMETER
				}
				if c2 == '(' {
					hl = TOKEN_FUNCTION
				}
				if member {
					hl = TOKEN_FUNCTION_METHOD if c2 == '(' else TOKEN_PROPERTY
				}
				if expect == 1 {
					hl = TOKEN_FUNCTION_DEFINITION
					expect = 4
				}
				if expect == 2 {
					hl = TOKEN_TYPE
					expect = 0
				}
				// `Справочник.Товары`: namespaces up to the table name
				if expect == 3 {
					hl = TOKEN_TYPE
					if byte_in_range(h, rhs) == '.' {
						hl = TOKEN_NAMESPACE
					} else {
						expect = 0
					}
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if in_set(c, {'(', ')', '[', ']'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == ')' {
				params = false
			}
		}
		if in_set(c, {',', '.', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if c == '.' {
			member = true
		}
		if in_set(c, {'%', '&', '*', '+', '-', '/', '<', '=', '>'}) || c == '?' {
			hl = TOKEN_OPERATOR
			// `<=`, `>=`, `<>`
			if (c == '<' || c == '>') && (c2 == '=' || c2 == '>') {
				h.ptr = lhs + 2
			}
		}
		if hl == 0 {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.bsl_impl,
			Bsl_Impl_Carry{str = str, expect = expect, params = params, member = member})
		h.stream_depth = false
	}
}
