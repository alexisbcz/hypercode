// Ported from pierre/packages/highlights/src/langs/applescript.wat (Apache-2.0)
#+private
package highlights

// AppleScript ignores case, so the table holds lowercase words and the
// lookup uses a lowercased copy. The high byte of a value: 1 at a line
// start names a handler next, as in `on run`, `to greet(who)`, and
// `end greet`; 2 the next name is a variable; 3 the word takes the next
// one, as in `missing value` and `shell script`; 4 the rest of the line
// names variables; 5 `with` then names a loop variable.
applescript_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL + 256, "end"},
	{TOKEN_KEYWORD_DECLARATION + 256, "on to"},
	{TOKEN_KEYWORD_CONTROL + 1280, "repeat"},
	{TOKEN_KEYWORD_CONTROL,
		"if then else while until times try error return exit tell considering ignoring continue " +
		"timeout transaction using"},
	{TOKEN_KEYWORD_DECLARATION + 512, "set property prop"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "local global"},
	{TOKEN_KEYWORD_DECLARATION, "script copy"},
	{TOKEN_KEYWORD_IMPORT, "use"},
	{TOKEN_KEYWORD_OPERATOR,
		"and or not is equal equals contains contain as div mod greater less does starts ends " +
		"begins comes before after in"},
	{TOKEN_KEYWORD,
		"of the every some first last front named thru through from by at into for with without " +
		"terms but"},
	{TOKEN_BOOLEAN, "true false yes no"},
	{TOKEN_CONSTANT_BUILTIN + 768, "missing"},
	{TOKEN_CONSTANT_BUILTIN, "null pi tab space linefeed quote seconds minutes hours days weeks"},
	{TOKEN_VARIABLE_SPECIAL, "me my it its applescript"},
	{TOKEN_TYPE_BUILTIN,
		"application app text string integer real number list record boolean date file folder " +
		"alias class item items character characters word words paragraph paragraphs window " +
		"document"},
	{TOKEN_FUNCTION + 768, "shell"},
	{TOKEN_FUNCTION,
		"activate display dialog alert notification log delay say beep run launch quit open close " +
		"count make delete duplicate exists move choose do keystroke click get"},
}}

@(init, private = "file")
applescript_words_init :: proc "contextless" () {
	keyword_table_init(&applescript_words)
}

// The words that share a hash with a table word, or hold an apostrophe,
// matched in the lowercased copy of `n` bytes: their token, or -1.
applescript_word :: proc(h: ^Lexer, n: u32) -> u32 {
	if n > 7 {
		return NONE
	}
	w := load64(h, LOWER_SCRATCH) & ((u64(1) << (u64(n << 3) & 63)) - 1)
	if w == pack64("where") || w == pack64("whose") {
		return TOKEN_KEYWORD
	}
	if w == pack64("than") || w == pack64("isn't") || w == pack64("doesn't") {
		return TOKEN_KEYWORD_OPERATOR
	}
	return TOKEN_VARIABLE_SPECIAL if w == pack64("result") else NONE
}

// Saved when a chunk ends and loaded when the next one starts.
Applescript_Carry :: struct #packed {
	line_start: bool,
	expect: u32,
}

// Saved when the main loop stops inside a long line.
Applescript_Locals :: struct #packed {
	line_start, stream_root: bool,
	expect: u32,
}

// `line_start` is 1 before the first token of a line; a `¬` joins the next
// line to the statement instead. `expect` is what a keyword awaits (see
// `applescript_words`), or 3 for the rest of a handler's first line, whose
// names are parameters.
hl_applescript :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_APPLESCRIPT)
	lhs, hl: u32
	line_start: bool
	expect: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Applescript_Locals)^
		line_start = saved.line_start
		expect = saved.expect
		stream_root = saved.stream_root
	} else {
		line_start = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.applescript
			line_start = saved.line_start
			expect = saved.expect
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Applescript_Locals)^ = {line_start = line_start, expect = expect, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// `tok` emits [`lhs`,`h.ptr`) as `hl`
		tok: {
			gap := h.ptr
			scan_whitespace(h)
			if lex_gap_has_break(h, gap, h.ptr) {
				line_start = true
				expect = 0
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			head := line_start
			line_start = false
			if c == '#' || c == '-' && c2 == '-' {
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			if c == '(' && c2 == '*' {
				lex_nested_block_comment(h, pack32("(*"), pack32("*)"), TOKEN_COMMENT)
				continue
			}
			if c == '"' {
				lex_string(h, '"', true, TOKEN_STRING)
				continue
			}
			if is_digit(c) {
				lex_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				continue
			}
			p: u32
			v: u32
			// `«class pnam»` raw codes, `¬`, and the operators `÷ ≠ ≤ ≥`
			if c >= 0xc2 && lhs + 2 <= h.end {
				v = load16(h, lhs)
				if v == 0xabc2 {
					p = lhs + 2
					for {
						p = scan_find_special(h, p, h.end, 0xbb, false, true)
						if byte_in_range(h, p) != 0xbb {
							break
						}
						p += 1
						if byte_at(h, p - 2) == 0xc2 {
							break
						}
					}
					h.ptr = p
					hl = TOKEN_CONSTANT
					break tok
				}
				if v == 0xacc2 {
					h.ptr = lhs + 2
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					// consume the line break so the next line continues this one
					p = lex_skip_space_at(h, h.ptr)
					v = byte_in_range(h, p)
					if p < h.end && in_set(v, {'\n', '\r'}) {
						p += 1
						if v == '\r' && byte_in_range(h, p) == '\n' {
							p += 1
						}
						emit_gap(h, h.ptr, p)
						h.ptr = p
					}
					continue
				}
				p = lhs
				if v == 0xb7c3 {
					p = lhs + 2
				}
				if lhs + 3 <= h.end {
					v = load32(h, lhs) & 0xffffff
					if v == 0xa089e2 || v == 0xa489e2 || v == 0xa589e2 {
						p = lhs + 3
					}
				}
				if p > lhs {
					h.ptr = p
					hl = TOKEN_OPERATOR
					break tok
				}
			}
			// `|name with spaces|`
			if c == '|' {
				p = scan_find_special(h, lhs + 1, h.end, '|', false, true)
				hl = TOKEN_NONE
				h.ptr = lhs + 1
				if byte_in_range(h, p) == '|' {
					hl = TOKEN_VARIABLE
					h.ptr = p + 1
					if expect == 2 {
						expect = 0
					}
				}
				break tok
			}
			// the possessive `'s`, as in `window's name`
			if c == '\'' {
				hl = TOKEN_NONE
				h.ptr = lhs + 1
				if (c2 | ' ') == 's' && !is_ident_continue(byte_in_range(h, lhs + 2)) {
					hl = TOKEN_KEYWORD_OPERATOR
					h.ptr = lhs + 2
				}
				break tok
			}
			if is_ident_start(c) && c != '$' {
				scan_ident_run(h, '_')
				// `isn't` and `doesn't`
				if byte_in_range(h, h.ptr) == '\'' && (byte_in_range(h, h.ptr + 1) | ' ') == 't' &&
					!is_ident_continue(byte_in_range(h, h.ptr + 2)) {
					h.ptr += 2
				}
				rhs := h.ptr
				n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
				v = keyword_value(h, &applescript_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
				if i32(v) < 0 {
					v = applescript_word(h, n)
				}
				p = lex_skip_space_at(h, rhs)
				c2 = byte_in_range(h, p)
				classified: {
					if i32(v) >= 0 {
						hl = v & 255
						v = v >> 8
						// `repeat with i`
						if expect == 5 {
							expect = 2 if n == 4 && match_at(h, LOWER_SCRATCH, "with") else 0
						}
						// `on run` and `on open` name handlers; `on error` and
						// `end tell` keep their keywords
						if expect == 1 {
							if hl == TOKEN_FUNCTION {
								hl = TOKEN_FUNCTION_DEFINITION
							}
							expect = 3
						}
						if v == 1 {
							if head {
								expect = 1
							} else {
								hl = TOKEN_KEYWORD
							}
							break classified
						}
						if v == 3 {
							// `missing value` and `shell script` are one term
							n = 5 if n == 7 else 6
							if p + n <= h.end &&
								((load64(h, p) |
									0x2020202020202020) & ((u64(1) << (u64(n << 3) & 63)) - 1)) == (pack64("value") if n == 5 else pack64("script")) &&
								!is_ident_continue(byte_in_range(h, p + n)) {
								rhs = p + n
							}
							break classified
						}
						if v != 0 {
							expect = v
						}
						break classified
					}
					if expect == 1 {
						hl = TOKEN_FUNCTION_DEFINITION
						expect = 3
						break classified
					}
					v = expect
					if v == 2 || v == 5 {
						expect = 0
					}
					// `name of x` and record keys such as `{name: x}`
					hl = TOKEN_PROPERTY
					if c2 == ':' ||
						p + 2 <= h.end && (load16(h, p) | 0x2020) == pack32("of") &&
							!is_ident_continue(byte_in_range(h, p + 2)) {
						break classified
					}
					hl = TOKEN_FUNCTION
					if c2 == '(' {
						break classified
					}
					hl = TOKEN_NONE
					if v == 3 {
						hl = TOKEN_VARIABLE_PARAMETER
					}
					if v == 2 || v == 4 {
						hl = TOKEN_VARIABLE
					}
				}
				h.ptr = rhs
				emit(h, hl, lhs, rhs)
				continue
			}
			h.ptr = lhs + 1
			// WARNING: frequent tokens keep their own emits; sending them to the
			// `tok` tail made JavaScriptCore up to 30% slower
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				continue
			}
			if in_set(c, {',', ':', ';'}) {
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				continue
			}
			if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
				// `<=`, `>=`, and `<>`
				if (c | 2) == '>' && (c2 == '=' || c2 == '>') {
					h.ptr = lhs + 2
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				continue
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
			hl = TOKEN_NONE
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.applescript, Applescript_Carry{line_start = line_start, expect = expect})
		h.stream_depth = false
	}
}
