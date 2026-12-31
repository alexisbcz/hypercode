// Ported from pierre/packages/highlights/src/langs/abap.wat (Apache-2.0)
#+private
package highlights

// Lowercase words. Bits 8-10 capture the next name: 1 a method or form
// definition, 2 a type, 3 nothing (`CALL METHOD x` calls rather than
// defines), 4 a called form. Bit 11 keeps a pending capture (`TYPE REF TO
// x`), and bit 12 makes the word a builtin type where a type is expected
// (`TYPE REF TO data`). `like`, `where`, and `ascending` collide and are
// matched directly.
abap_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION,
		"constants field-symbols field-symbol class-data statics parameters select-options tables " +
		"endclass endmethod endform endfunction endinterface report program aliases events " +
		"definition implementation deferred include type-pools"},
	{TOKEN_KEYWORD_DECLARATION + 4096, "data"},
	{TOKEN_KEYWORD_DECLARATION + 256, "method methods class-methods form function"},
	{TOKEN_KEYWORD_DECLARATION + 512, "class interface interfaces types"},
	{TOKEN_KEYWORD + 512, "type new value conv cast inheriting"},
	{TOKEN_KEYWORD_CONTROL + 512, "catch"},
	{TOKEN_KEYWORD + 2048, "ref to table of standard sorted hashed line begin from"},
	{TOKEN_KEYWORD + 768, "call"},
	{TOKEN_KEYWORD_CONTROL + 1024, "perform"},
	{TOKEN_KEYWORD_CONTROL,
		"if elseif else endif case when endcase do enddo while endwhile loop endloop try cleanup " +
		"endtry check exit continue return raise endat endselect leave stop retry then switch cond " +
		"others"},
	{TOKEN_KEYWORD,
		"read append insert modify delete clear free refresh sort collect move move-corresponding " +
		"assign unassign write message concatenate split replace translate shift find into order " +
		"by group having up rows single distinct inner join left outer on as descending using for " +
		"all entries transporting assigning binary search index components corresponding appending " +
		"separated respecting blanks occurrences first last with key unique non-unique empty " +
		"default initial importing exporting changing returning raising exceptions optional " +
		"reference public private protected section final abstract create read-only exact reduce " +
		"filter let next init base commit rollback work authority-check set get field parameter " +
		"testing risk level harmless duration start-of-selection end-of-selection initialization " +
		"selection-screen describe handler add subtract multiply divide select update fields at " +
		"end exception skip uline format"},
	{TOKEN_KEYWORD + 4096, "object"},
	{TOKEN_KEYWORD_OPERATOR,
		"and or not eq ne lt gt le ge is in bound assigned supplied between div mod cs cp co cn ca " +
		"na ns np instance"},
	{TOKEN_TYPE_BUILTIN,
		"string xstring abap_bool any int8 decfloat16 decfloat34 utclong clike csequence numeric " +
		"xsequence"},
	{TOKEN_BOOLEAN, "abap_true abap_false"},
	{TOKEN_CONSTANT_BUILTIN, "space abap_undefined null"},
	{TOKEN_VARIABLE_SPECIAL, "me super"},
}}

@(init, private = "file")
abap_words_init :: proc "contextless" () {
	keyword_table_init(&abap_words)
}

// A '...' text field or `...` string literal; it ends at the line end, and
// a doubled quote inside is an escape. Shared with matlab.
abap_quoted :: proc(h: ^Lexer, q: u32) {
	seg := h.ptr
	h.ptr += 1
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, q, false, true)
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) != q {
			break
		}
		if byte_in_range(h, h.ptr + 1) == q {
			emit(h, TOKEN_STRING, seg, h.ptr)
			seg = h.ptr + 2
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, seg)
			h.ptr = seg
			continue
		}
		h.ptr += 1
		break
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
}

// Scan string template text from `h.ptr` (`seg`: its first unemitted byte)
// to `|`, an embedded `{`, or `h.end`; the text may span lines. Returns 1
// after an opening `{`, 2 after the closing `|`, and 0 at `h.end`.
abap_template :: proc(h: ^Lexer, seg: u32) -> u32 {
	seg := seg
	r: u32
	for {
		h.ptr = scan_find3(h, h.ptr, '|', '{', '\\')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == '\\' {
			string_escape_at(h, seg)
			seg = h.ptr
			continue
		}
		r = 1 if c == '{' else 2
		if r == 1 {
			emit(h, TOKEN_STRING, seg, h.ptr)
			seg = h.ptr
		}
		h.ptr += 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL if r == 1 else TOKEN_STRING, seg, h.ptr)
		seg = h.ptr
		break
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return r
}

// Saved when a chunk ends and loaded when the next one starts.
Abap_Carry :: struct #packed {
	expect, tpl: u32,
	member: bool,
}

// Saved when the main loop stops inside a long line.
Abap_Locals :: struct #packed {
	expect, tpl: u32,
	member, stream_root: bool,
}

// `tpl` counts open string templates: 2n while the innermost of n is in its
// text, 2n+1 inside its `{ }` expression (outer ones always are). `expect`
// is the capture a keyword armed for the next name (see `abap_words`);
// `member` is 1 after a component selector (`-`, `->`, `=>`, `~`).
hl_abap :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ABAP)
	expect: u32
	member: bool
	tpl: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Abap_Locals)^
		expect = saved.expect
		member = saved.member
		tpl = saved.tpl
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.abap
			expect = saved.expect
			member = saved.member
			tpl = saved.tpl
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Abap_Locals)^ = {expect = expect, member = member, tpl = tpl, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		v: u32
		if tpl != 0 && (tpl & 1) == 0 {
			v = abap_template(h, h.ptr)
			if v == 1 {
				tpl += 1
			}
			if v == 2 {
				tpl = 0 if tpl == 2 else tpl - 1
			}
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
		want := expect
		expect = 0
		sel := member
		member = false
		// `*` in column 1 comments out its line, `"` the rest of one; `"!` is
		// ABAP Doc. `p` keeps the byte before the token for the `-` selector below.
		p := byte_at(h, lhs - 1) if lhs > h.src_base else 10
		if c == '"' || c == '*' && in_set(p, {'\n', '\r'}) {
			lex_line_comment(h, 1, TOKEN_COMMENT_DOC if c == '"' && c2 == '!' else TOKEN_COMMENT)
			expect = want
			continue
		}
		if c == '\'' || c == '`' {
			abap_quoted(h, c)
			continue
		}
		if c == '|' {
			h.ptr = lhs + 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			tpl = (tpl | 1) + 1
			continue
		}
		if c == '}' && (tpl & 1) != 0 {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			tpl -= 1
			continue
		}
		hl: u32
		// an identifier start other than `$`
		if c >= 0x80 || is_letter(c) || c == '_' {
			// the first word, then any hyphenated run (`field-symbols`, `ls_row-field`)
			scan_ident_run(h, '_')
			p = h.ptr
			c2 = byte_in_range(h, p + 1)
			hyphen := byte_in_range(h, p) == '-' && (is_name_start(c2) || is_digit(c2))
			v = NONE
			if !sel {
				if hyphen {
					scan_ident_run(h, '-')
				}
				v = lex_lower_copy(h, lhs, h.ptr, LOWER_SCRATCH)
				c = v
				v = keyword_value(h, &abap_words, LOWER_SCRATCH, LOWER_SCRATCH + c)
				if i32(v) < 0 {
					w := load64(h, LOWER_SCRATCH)
					if c == 4 && u32(w) == pack32("like") {
						v = TOKEN_KEYWORD | 512
					}
					if c == 5 && (w & 0xffffffffff) == pack64("where") ||
						c == '\t' && w == pack64("ascendin") && byte_at(h, LOWER_SCRATCH + 8) == 'g' {
						v = TOKEN_KEYWORD
					}
				}
			}
			if i32(v) >= 0 && want != 1 {
				hl = v & 255
				if (v & 4096) != 0 && want == 2 {
					hl = TOKEN_TYPE_BUILTIN
				}
				expect = want if (v & 2048) != 0 else (v >> 8) & 7
				// `CALL METHOD` and `CALL FUNCTION` call; they define nothing
				if want == 3 {
					expect = 0
				}
				emit(h, hl, lhs, h.ptr)
				continue
			}
			// a name ends at its first hyphen, a component selector
			h.ptr = p
			c = byte_in_range(h, p)
			hl = TOKEN_FUNCTION if c == '(' else TOKEN_VARIABLE
			if sel {
				hl = TOKEN_FUNCTION_METHOD if c == '(' else TOKEN_PROPERTY
			} else {
				if want == 1 {
					hl = TOKEN_FUNCTION_DEFINITION
				}
				if want == 2 {
					hl = TOKEN_TYPE
				}
				if want == 4 {
					hl = TOKEN_FUNCTION
				}
			}
			emit(h, hl, lhs, p)
			if hyphen {
				h.ptr = p + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
				member = true
			}
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// a field symbol, `<fs>`
		if c == '<' && is_ident_start(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			if byte_in_range(h, h.ptr) == '>' {
				h.ptr += 1
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
				continue
			}
		}
		// pragmas, `##NEEDED`
		if c == '#' && c2 == '#' {
			h.ptr = lhs + 2
			scan_ident_run(h, '_')
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			expect = want
			continue
		}
		// `->`, `=>`, `~`, and the `-` after `<fs>`, `)`, or `]` select a component
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if c == '~' || c2 == '>' && (c == '-' || c == '=') {
			h.ptr += u32(c != '~')
			hl = TOKEN_OPERATOR
			member = true
		}
		if c == '-' && is_ident_start(c2) && (p == '>' || in_set(p, {')', ']'})) {
			hl = TOKEN_PUNCTUATION_DELIMITER
			member = true
		}
		if hl == 0 {
			if in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
				hl = TOKEN_OPERATOR
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				hl = TOKEN_PUNCTUATION_BRACKET
			}
			if in_set(c, {',', '.', ':'}) {
				hl = TOKEN_PUNCTUATION_DELIMITER
				// a chain colon keeps the capture: `TYPES: ty_id TYPE i.`
				if c == ':' {
					expect = want
				}
			}
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.abap, Abap_Carry{expect = expect, member = member, tpl = tpl})
		h.stream_depth = false
	}
}
